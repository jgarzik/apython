; monitoring.asm - PEP 669 sys.monitoring implementation
;
; Low-impact monitoring API (sys.monitoring) gated through eval_hook_mask bit 4
; (EVAL_HOOK_MONITOR). When neither global nor per-code local monitoring events
; are active, eval_hook_mask bit 4 stays 0 and the VM pays zero hot-path cost.
;
; Lock order: mon_lock -> systrace_lock (via eval_hooks_set). Never reversed.
; Never hold mon_lock across Python callbacks or DECREF that may hit zero.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
%include "methodinit.inc"

extern ap_malloc
extern ap_free
extern ap_memset
extern ap_memcpy
extern obj_decref
extern obj_dealloc
extern obj_is_true
extern obj_as_index
extern obj_call_n
extern bool_true
extern bool_false
extern str_from_cstr_heap
extern str_type
extern code_type
extern object_type
extern dict_new
extern dict_set_str
extern module_new
extern namespace_new
extern add_method_to_dict_checked
extern none_singleton
extern set_exception
extern exc_ValueError_type
extern exc_TypeError_type
extern exc_StopIteration_type
extern func_type
extern method_type
extern gen_type
extern coro_type
extern coro_wrapper_type
extern super_type
extern super_construct
extern exc_fetch
extern exc_restore
extern eval_hooks_set
extern code_addr2line_strict
extern audit_emit_cstr1

section .text

;; ============================================================================
;; mon_parse_tool_id(rdi = Value) -> rax = tool_id (0..5), or -1 on error
;; Fails: -1
;; ============================================================================
MPT_FRAME equ 16
DEF_FUNC_LOCAL mon_parse_tool_id, MPT_FRAME
    call obj_as_index
    ERR_M1 .mpt_fail
    test rax, rax
    js .mpt_bad
    cmp rax, MON_NUM_TOOLS
    jge .mpt_bad
    leave
    ret
.mpt_bad:
    SET_EXC exc_ValueError_type, "invalid tool (must be between 0 and 5)"
.mpt_fail:
    mov rax, -1
    leave
    ret
END_FUNC mon_parse_tool_id

;; ============================================================================
;; mon_update_hook_locked() -> void (caller holds mon_lock)
;; Recomputes mon_global_any / mon_exc_active and toggles EVAL_HOOK_MONITOR.
;; ============================================================================
DEF_FUNC_LOCAL mon_update_hook_locked
    lea rsi, [rel mon_global_tools]
    xor eax, eax
    xor ecx, ecx
.muhl_all:
    movzx edx, byte [rsi + rcx]
    or eax, edx
    inc ecx
    cmp ecx, MON_NUM_UNGROUPED_EVENTS
    jb .muhl_all
    mov [rel mon_global_any], rax

    xor edx, edx
    mov ecx, MON_NUM_LOCAL_EVENTS
.muhl_exc:
    movzx r8d, byte [rsi + rcx]
    or edx, r8d
    inc ecx
    cmp ecx, MON_NUM_UNGROUPED_EVENTS
    jb .muhl_exc
    mov [rel mon_exc_active], rdx

    or rax, [rel mon_local_active_count]
    xor esi, esi
    test rax, rax
    setnz sil
    mov edi, EVAL_HOOK_MONITOR_BIT
    call eval_hooks_set
    leave
    ret
END_FUNC mon_update_hook_locked

;; ============================================================================
;; mon_seed_active_frames() -> void
;; Seeds PyFrame.mon_last_line/mon_last_off on executing frames of this thread
;; so enabling LINE mid-line does not re-fire the current line.
;; ============================================================================
DEF_FUNC_LOCAL mon_seed_active_frames, 8        ; + 1 push = 16-aligned
    push rbx
    mov rbx, [gs:ThreadState.eval_saved_r12]
.msaf_loop:
    test rbx, rbx
    jz .msaf_done
    cmp dword [rbx + PyFrame.mon_last_line], -1
    jne .msaf_next
    mov rdi, [rbx + PyFrame.code]
    test rdi, rdi
    jz .msaf_next
    mov rsi, [rbx + PyFrame.disp_ip]
    test rsi, rsi
    jz .msaf_next
    lea rdx, [rdi + PyCodeObject.co_code]
    sub rsi, rdx
    jl .msaf_next
    mov eax, [rdi + PyCodeObject.co_code_len]
    cmp rsi, rax
    jae .msaf_next
    mov [rbx + PyFrame.mon_last_off], esi
    shr rsi, 1
    call code_addr2line_strict
    test eax, eax
    js .msaf_next
    mov [rbx + PyFrame.mon_last_line], eax
.msaf_next:
    mov rbx, [rbx + PyFrame.prev_frame]
    jmp .msaf_loop
.msaf_done:
    pop rbx
    leave
    ret
END_FUNC mon_seed_active_frames

;; ============================================================================
;; mon_clear_stale_locked(rdi = PyCodeMonitoring*) -> void
;; Caller holds mon_lock. Resets disabled bitmaps if mon_restart_gen advanced.
;; ============================================================================
DEF_FUNC_LOCAL mon_clear_stale_locked, 8        ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rel mon_restart_gen]
    cmp [rbx + PyCodeMonitoring.restart_gen], rax
    je .mcsl_done
    mov [rbx + PyCodeMonitoring.restart_gen], rax
    mov edx, [rbx + PyCodeMonitoring.dis_len]
    test edx, edx
    jz .mcsl_done
    mov rdi, [rbx + PyCodeMonitoring.dis_line]
    test rdi, rdi
    jz .mcsl_no_line
    xor esi, esi
    mov edx, [rbx + PyCodeMonitoring.dis_len]
    call ap_memset
.mcsl_no_line:
    mov rdi, [rbx + PyCodeMonitoring.dis_instr]
    test rdi, rdi
    jz .mcsl_no_instr
    xor esi, esi
    mov edx, [rbx + PyCodeMonitoring.dis_len]
    call ap_memset
.mcsl_no_instr:
    mov rdi, [rbx + PyCodeMonitoring.dis_other]
    test rdi, rdi
    jz .mcsl_done
    xor esi, esi
    mov edx, [rbx + PyCodeMonitoring.dis_len]
    call ap_memset
.mcsl_done:
    pop rbx
    leave
    ret
END_FUNC mon_clear_stale_locked

;; ============================================================================
;; mon_ensure_code_locked(rdi = PyCodeObject*) -> rax = PyCodeMonitoring*
;; Caller holds mon_lock. Allocates PyCodeMonitoring lazily on first use.
;; ============================================================================
DEF_FUNC_LOCAL mon_ensure_code_locked, 0        ; + 2 pushes = 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov rax, [rbx + PyCodeObject.co_monitoring]
    test rax, rax
    jnz .mecl_done
    mov edi, PyCodeMonitoring_size
    call ap_malloc
    mov r12, rax
    mov rdi, r12
    xor esi, esi
    mov edx, PyCodeMonitoring_size
    call ap_memset
    mov rax, [rel mon_restart_gen]
    mov [r12 + PyCodeMonitoring.restart_gen], rax
    mov eax, [rbx + PyCodeObject.co_code_len]
    shr eax, 1
    mov [r12 + PyCodeMonitoring.dis_len], eax
    mov [rbx + PyCodeObject.co_monitoring], r12
    mov rax, r12
.mecl_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_ensure_code_locked

;; ============================================================================
;; mon_disable_at(rdi = PyCodeObject*, esi = event_id, edx = instr_idx,
;;                ecx = tool_id) -> void
;; Records DISABLE for (tool_id, event_id, instr_idx) on code.
;; ============================================================================
MDA_EV    equ 8
MDA_IDX   equ 16
MDA_TOOL  equ 24
MDA_FRAME equ 24                ; + 2 pushes = 40? Wait: 24 + 16 = 40 (8 mod 16) -> use 32!
MDA_FSIZE equ 32                ; + 2 pushes = 48 (16-aligned)
DEF_FUNC_LOCAL mon_disable_at, MDA_FSIZE
    push rbx
    push r12
    mov [rbp - MDA_EV], rsi
    mov [rbp - MDA_IDX], rdx
    mov [rbp - MDA_TOOL], rcx
    mov rbx, rdi

    RT_LOCK mon_lock
    mov rdi, rbx
    call mon_ensure_code_locked
    mov r12, rax
    mov rdi, r12
    call mon_clear_stale_locked

    mov rax, [rbp - MDA_IDX]
    mov ecx, [r12 + PyCodeMonitoring.dis_len]
    cmp rax, rcx
    jae .mda_unlock

    ; Pick dis_line / dis_instr / dis_other slot offset
    mov rdx, [rbp - MDA_EV]
    cmp edx, MON_EV_LINE
    je .mda_slot_line
    cmp edx, MON_EV_INSTRUCTION
    je .mda_slot_instr
    lea rbx, [r12 + PyCodeMonitoring.dis_other]
    jmp .mda_have_slot
.mda_slot_line:
    lea rbx, [r12 + PyCodeMonitoring.dis_line]
    jmp .mda_have_slot
.mda_slot_instr:
    lea rbx, [r12 + PyCodeMonitoring.dis_instr]
.mda_have_slot:
    mov rax, [rbx]
    test rax, rax
    jnz .mda_mark
    mov edi, [r12 + PyCodeMonitoring.dis_len]
    call ap_malloc
    mov [rbx], rax
    mov rdi, rax
    xor esi, esi
    mov edx, [r12 + PyCodeMonitoring.dis_len]
    call ap_memset
    mov rax, [rbx]
.mda_mark:
    mov rdx, [rbp - MDA_IDX]
    mov rcx, [rbp - MDA_TOOL]
    mov esi, 1
    shl esi, cl
    or byte [rax + rdx], sil
.mda_unlock:
    RT_UNLOCK mon_lock
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_disable_at

;; ============================================================================
;; mon_get_active_tools(rdi = PyCodeObject*, esi = event_id, edx = instr_idx)
;;   -> eax = uint8 bitmask of active tools (bits 0..5)
;; ============================================================================
MGAT_CODE  equ 8
MGAT_EV    equ 16
MGAT_IDX   equ 24
MGAT_FRAME equ 32               ; + 2 pushes = 48 (16-aligned)
global mon_get_active_tools
DEF_FUNC mon_get_active_tools, MGAT_FRAME
    push rbx
    push r12
    mov [rbp - MGAT_CODE], rdi
    mov [rbp - MGAT_EV], rsi
    mov [rbp - MGAT_IDX], rdx

    ; C_RETURN and C_RAISE are controlled by CALL
    cmp esi, MON_NUM_UNGROUPED_EVENTS
    jb .mgat_ev_ok
    mov esi, MON_EV_CALL
    mov [rbp - MGAT_EV], rsi
.mgat_ev_ok:
    RT_LOCK mon_lock
    mov rsi, [rbp - MGAT_EV]
    lea rax, [rel mon_global_tools]
    movzx ebx, byte [rax + rsi]

    cmp esi, MON_NUM_LOCAL_EVENTS
    jae .mgat_unlock
    mov rax, [rbp - MGAT_CODE]
    mov r12, [rax + PyCodeObject.co_monitoring]
    test r12, r12
    jz .mgat_unlock

    mov rdi, r12
    call mon_clear_stale_locked

    mov rsi, [rbp - MGAT_EV]
    movzx eax, byte [r12 + PyCodeMonitoring.local_tools + rsi]
    or ebx, eax
    test ebx, ebx
    jz .mgat_unlock

    ; Mask out per-offset disabled tools
    mov rdx, [rbp - MGAT_IDX]
    mov ecx, [r12 + PyCodeMonitoring.dis_len]
    cmp rdx, rcx
    jae .mgat_unlock
    cmp esi, MON_EV_LINE
    je .mgat_dis_line
    cmp esi, MON_EV_INSTRUCTION
    je .mgat_dis_instr
    mov rax, [r12 + PyCodeMonitoring.dis_other]
    jmp .mgat_dis_apply
.mgat_dis_line:
    mov rax, [r12 + PyCodeMonitoring.dis_line]
    jmp .mgat_dis_apply
.mgat_dis_instr:
    mov rax, [r12 + PyCodeMonitoring.dis_instr]
.mgat_dis_apply:
    test rax, rax
    jz .mgat_unlock
    movzx ecx, byte [rax + rdx]
    not ecx
    and ebx, ecx
.mgat_unlock:
    RT_UNLOCK mon_lock
    mov eax, ebx
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_get_active_tools

;; ============================================================================
;; mon_set_cannot_disable_err(edi = event_id) -> void
;; Sets ValueError("Cannot disable <EVENT> events. Callback removed.").
;; ============================================================================
MSCD_BUF   equ 80
MSCD_FRAME equ 80               ; + 0 pushes = 80 (16-aligned)
DEF_FUNC_LOCAL mon_set_cannot_disable_err, MSCD_FRAME
    mov eax, edi                ; eax = event_id
    lea rdi, [rbp - MSCD_BUF]
    lea rsi, [rel mon_err_dis_prefix]
.mscd_p1:
    mov cl, [rsi]
    test cl, cl
    jz .mscd_evname
    mov [rdi], cl
    inc rdi
    inc rsi
    jmp .mscd_p1
.mscd_evname:
    lea rdx, [rel mon_event_names]
    mov rsi, [rdx + rax*8]
.mscd_p2:
    mov cl, [rsi]
    test cl, cl
    jz .mscd_suffix
    mov [rdi], cl
    inc rdi
    inc rsi
    jmp .mscd_p2
.mscd_suffix:
    lea rsi, [rel mon_err_dis_suffix]
.mscd_p3:
    mov cl, [rsi]
    mov [rdi], cl
    test cl, cl
    jz .mscd_raise
    inc rdi
    inc rsi
    jmp .mscd_p3
.mscd_raise:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rbp - MSCD_BUF]
    call set_exception
    leave
    ret
END_FUNC mon_set_cannot_disable_err

;; ============================================================================
;; mon_dispatch_tools(rdi = PyCodeObject*, esi = event_id, edx = instr_idx,
;;                    rcx = Value *args_buf, r8d = nargs) -> eax = 0 or -1
;; Fails: -1
;; Shared callback loop for mon_fire_event and mon_fire_line.
;; ============================================================================
MDT_CODE  equ 8
MDT_EV    equ 16
MDT_IDX   equ 24
MDT_ARGS  equ 32
MDT_NARGS equ 40
MDT_TOOLS equ 48
MDT_CB    equ 56
MDT_KW    equ 64
MDT_FRAME equ 64                ; + 2 pushes = 80 (16-aligned)
DEF_FUNC_LOCAL mon_dispatch_tools, MDT_FRAME
    push rbx
    push r12
    cmp qword [gs:ThreadState.tracing_depth], 0
    jne .mdt_ok

    mov [rbp - MDT_CODE], rdi
    mov [rbp - MDT_EV], rsi
    mov [rbp - MDT_IDX], rdx
    mov [rbp - MDT_ARGS], rcx
    mov [rbp - MDT_NARGS], r8

    call mon_get_active_tools
    test eax, eax
    jz .mdt_ok
    mov [rbp - MDT_TOOLS], rax

.mdt_loop:
    mov rax, [rbp - MDT_TOOLS]
    test eax, eax
    jz .mdt_ok
    bsr ebx, eax                ; highest active tool first (CPython order)
    btr eax, ebx
    mov [rbp - MDT_TOOLS], rax

    ; Fetch callback under lock and INCREF
    RT_LOCK mon_lock
    imul eax, ebx, MON_NUM_EVENTS
    add eax, [rbp - MDT_EV]
    lea rcx, [rel mon_callbacks]
    mov r12, [rcx + rax*8]
    test r12, r12
    jz .mdt_no_cb_unlock
    INCREF_V r12, rdx
    RT_UNLOCK mon_lock

    ; Save/clear kw_names_pending so a preceding KW_NAMES opcode does not leak
    ; keyword names into the monitoring callback invocation.
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - MDT_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    inc qword [gs:ThreadState.tracing_depth]
    mov rdi, r12
    mov rsi, [rbp - MDT_ARGS]
    mov rdx, [rbp - MDT_NARGS]
    call obj_call_n             ; err: 0 checked below after tracing_depth dec
    dec qword [gs:ThreadState.tracing_depth]

    mov rcx, [rbp - MDT_KW]
    mov [gs:ThreadState.kw_names_pending], rcx

    mov [rbp - MDT_CB], rax     ; result (or 0 on raise)
    mov rdi, r12
    DECREF_V rdi, rdx

    mov rax, [rbp - MDT_CB]
    test rax, rax
    jz .mdt_fail

    lea rdx, [rel mon_disable_obj]
    cmp rax, rdx
    je .mdt_disable
    DECREF_V rax, rdx
    jmp .mdt_loop

.mdt_no_cb_unlock:
    RT_UNLOCK mon_lock
    jmp .mdt_loop

.mdt_disable:
    mov rsi, [rbp - MDT_EV]
    cmp esi, MON_NUM_LOCAL_EVENTS
    jae .mdt_illegal_disable
    mov rdi, [rbp - MDT_CODE]
    mov rdx, [rbp - MDT_IDX]
    mov ecx, ebx
    call mon_disable_at
    jmp .mdt_loop

.mdt_illegal_disable:
    ; Clear callback to prevent infinite loop, release outside lock, raise ValueError
    RT_LOCK mon_lock
    imul eax, ebx, MON_NUM_EVENTS
    add eax, [rbp - MDT_EV]
    lea rcx, [rel mon_callbacks]
    mov r12, [rcx + rax*8]
    mov qword [rcx + rax*8], 0
    RT_UNLOCK mon_lock
    test r12, r12
    jz .mdt_ill_err
    DECREF_V r12, rdx
.mdt_ill_err:
    mov edi, [rbp - MDT_EV]
    call mon_set_cannot_disable_err
.mdt_fail:
    mov eax, -1
    pop r12
    pop rbx
    leave
    ret
.mdt_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_dispatch_tools

;; ============================================================================
;; mon_fire_event(rdi = PyCodeObject*, esi = event_id, edx = byte_offset,
;;                rcx = arg0, r8 = arg1, r9d = nargs_extra (0..2)) -> eax = 0/-1
;; Fails: -1
;; Fires (code, byte_offset[, arg0[, arg1]]) to all active tools.
;; ============================================================================
MFE_A0    equ 32
MFE_A1    equ 24
MFE_A2    equ 16
MFE_A3    equ 8
MFE_FRAME equ 32                ; + 0 pushes = 32 (16-aligned)
global mon_fire_event
DEF_FUNC mon_fire_event, MFE_FRAME
    mov [rbp - MFE_A0], rdi
    mov eax, edx
    V_PACK_I64 rax, r10
    mov [rbp - MFE_A1], rax
    mov [rbp - MFE_A2], rcx
    mov [rbp - MFE_A3], r8
    shr edx, 1                  ; instr_idx = byte_offset >> 1
    lea rcx, [rbp - MFE_A0]
    lea r8d, [r9d + 2]
    call mon_dispatch_tools     ; err: propagated directly to caller
    leave
    ret
END_FUNC mon_fire_event

;; ============================================================================
;; mon_fire_line(rdi = PyCodeObject*, esi = instr_idx, edx = line_number)
;;   -> eax = 0 or -1
;; Fails: -1
;; Fires LINE(code, line_number) to all active tools at instr_idx.
;; ============================================================================
MFL_A0    equ 16
MFL_A1    equ 8
MFL_FRAME equ 16                ; + 0 pushes = 16 (16-aligned)
global mon_fire_line
DEF_FUNC mon_fire_line, MFL_FRAME
    mov [rbp - MFL_A0], rdi
    mov eax, edx
    V_PACK_I64 rax, r10
    mov [rbp - MFL_A1], rax
    mov edx, esi                ; instr_idx
    mov esi, MON_EV_LINE
    lea rcx, [rbp - MFL_A0]
    mov r8d, 2
    call mon_dispatch_tools     ; err: propagated directly to caller
    leave
    ret
END_FUNC mon_fire_line

;; ============================================================================
;; mon_fire_exc_event(rdi = PyCodeObject*, esi = event_id, edx = byte_offset,
;;                    rcx = arg0, r8 = arg1, r9d = nargs_extra) -> void
;; Protected variant for exception paths where current_exception is pending.
;; Restores original exception unless a callback raises a new one.
;; ============================================================================
MFEE_EXC   equ 8
MFEE_FRAME equ 16               ; + 0 pushes = 16 (16-aligned)
global mon_fire_exc_event
DEF_FUNC mon_fire_exc_event, MFEE_FRAME
    push rdi
    push rsi
    push rdx
    push rcx
    push r8
    push r9
    call exc_fetch
    mov [rbp - MFEE_EXC], rax
    pop r9
    pop r8
    pop rcx
    pop rdx
    pop rsi
    pop rdi
    call mon_fire_event         ; err: checked below via test eax, eax
    test eax, eax
    js .mfee_cb_raised
    mov rdi, [rbp - MFEE_EXC]
    call exc_restore
    leave
    ret
.mfee_cb_raised:
    mov rdi, [rbp - MFEE_EXC]
    test rdi, rdi
    jz .mfee_done
    call obj_decref
.mfee_done:
    leave
    ret
END_FUNC mon_fire_exc_event

;; ============================================================================
;; mon_on_pre_opcode(edi = op, esi = arg, rdx = post_ip, rcx = PyFrame*,
;;                   r8 = sp) -> eax = 0 (normal), 1 (branch wrapper), -1 (err)
;; Fails: -1
;; Called from eval_hook_thunk when EVAL_HOOK_MONITOR is set.
;; Fires LINE, INSTRUCTION, PY_START/PY_RESUME, PY_RETURN, PY_YIELD, JUMP,
;; and flags POP_JUMP_IF_* for mon_op_branch_handler when BRANCH is active.
;; ============================================================================
MOPO_OP     equ 8
MOPO_ARG    equ 16
MOPO_FRAME  equ 24
MOPO_SP     equ 32
MOPO_CODE   equ 40
MOPO_BOFF   equ 48
MOPO_IDX    equ 56
MOPO_FSIZE  equ 64              ; + 2 pushes = 80 (16-aligned)
global mon_on_pre_opcode
DEF_FUNC mon_on_pre_opcode, MOPO_FSIZE
    push rbx
    push r12
    cmp qword [gs:ThreadState.tracing_depth], 0
    jne .mopo_ok

    mov [rbp - MOPO_OP], rdi
    mov [rbp - MOPO_ARG], rsi
    mov [rbp - MOPO_FRAME], rcx
    mov [rbp - MOPO_SP], r8

    mov rbx, [rcx + PyFrame.code]
    mov [rbp - MOPO_CODE], rbx
    lea rax, [rbx + PyCodeObject.co_code]
    sub rdx, 2                  ; pre-advance IP
    sub rdx, rax                ; byte offset
    mov [rbp - MOPO_BOFF], rdx
    shr rdx, 1                  ; instruction index (halfwords)
    mov [rbp - MOPO_IDX], rdx

    ; --- 1. LINE event (fires BEFORE INSTRUCTION) ---
    mov eax, [rbp - MOPO_OP]
    cmp eax, OP_RESUME
    je .mopo_after_line
    cmp eax, OP_CACHE
    je .mopo_after_line
    cmp eax, OP_EXTENDED_ARG
    je .mopo_after_line

    ; Fast check: is LINE enabled globally or locally on this code object?
    cmp byte [rel mon_global_tools + MON_EV_LINE], 0
    jne .mopo_do_line
    mov rax, [rbx + PyCodeObject.co_monitoring]
    test rax, rax
    jz .mopo_after_line
    cmp byte [rax + PyCodeMonitoring.local_tools + MON_EV_LINE], 0
    je .mopo_after_line

.mopo_do_line:
    mov rdi, rbx
    mov rsi, [rbp - MOPO_IDX]
    call code_addr2line_strict
    test eax, eax
    js .mopo_after_line         ; NO_LINE (code 15) never fires LINE

    mov r12, [rbp - MOPO_FRAME]
    mov ecx, [r12 + PyFrame.mon_last_line]
    mov edx, [r12 + PyFrame.mon_last_off]
    mov [r12 + PyFrame.mon_last_line], eax
    mov esi, [rbp - MOPO_BOFF]
    mov [r12 + PyFrame.mon_last_off], esi

    cmp ecx, -1
    je .mopo_fire_line          ; first line after frame entry / RESUME
    cmp eax, ecx
    jne .mopo_fire_line         ; line number changed
    cmp esi, edx
    ja .mopo_after_line         ; forward within same line: do not fire
.mopo_fire_line:
    mov rdi, rbx
    mov rsi, [rbp - MOPO_IDX]
    mov edx, eax
    call mon_fire_line
    ERR_M1 .mopo_fail

.mopo_after_line:
    ; --- 2. INSTRUCTION event (re-checks active tools after LINE) ---
    mov eax, [rbp - MOPO_OP]
    cmp eax, OP_RESUME
    je .mopo_op_resume
    cmp eax, OP_END_FOR
    je .mopo_ok
    cmp eax, OP_EXTENDED_ARG
    je .mopo_ok
    cmp eax, OP_CACHE
    je .mopo_ok

    mov rdi, rbx
    mov esi, MON_EV_INSTRUCTION
    mov edx, [rbp - MOPO_BOFF]
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call mon_fire_event
    ERR_M1 .mopo_fail

    ; --- 3. Opcode-specific pre-events ---
    mov eax, [rbp - MOPO_OP]
    cmp eax, OP_RETURN_VALUE
    je .mopo_op_ret_val
    cmp eax, OP_RETURN_CONST
    je .mopo_op_ret_const
    cmp eax, OP_YIELD_VALUE
    je .mopo_op_yield
    cmp eax, OP_JUMP_FORWARD
    je .mopo_op_jump_fwd
    cmp eax, OP_JUMP_BACKWARD
    je .mopo_op_jump_bwd
    cmp eax, OP_JUMP_BACKWARD_NO_INTERRUPT
    je .mopo_op_jump_bwd
    cmp eax, OP_POP_JUMP_IF_FALSE
    je .mopo_op_branch
    cmp eax, OP_POP_JUMP_IF_TRUE
    je .mopo_op_branch
    cmp eax, OP_POP_JUMP_IF_NOT_NONE
    je .mopo_op_branch
    cmp eax, OP_POP_JUMP_IF_NONE
    je .mopo_op_branch
    jmp .mopo_ok

.mopo_op_resume:
    ; Reset frame line tracking so first instruction after RESUME fires LINE.
    mov r12, [rbp - MOPO_FRAME]
    mov dword [r12 + PyFrame.mon_last_line], -1
    mov dword [r12 + PyFrame.mon_last_off], -1
    mov esi, MON_EV_PY_START
    test dword [rbp - MOPO_ARG], 3
    jz .mopo_resume_fire
    mov esi, MON_EV_PY_RESUME
.mopo_resume_fire:
    mov rdi, rbx
    mov edx, [rbp - MOPO_BOFF]
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call mon_fire_event
    ERR_M1 .mopo_fail
    jmp .mopo_ok

.mopo_op_ret_val:
    mov rax, [rbp - MOPO_SP]
    mov rcx, [rax - 8]          ; peek TOS (borrowed across callback)
    mov rdi, rbx
    mov esi, MON_EV_PY_RETURN
    mov edx, [rbp - MOPO_BOFF]
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_event
    ERR_M1 .mopo_fail
    jmp .mopo_ok

.mopo_op_ret_const:
    mov rax, [rbx + PyCodeObject.co_consts]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - MOPO_ARG]
    mov rcx, [rax + rcx*8]
    mov rdi, rbx
    mov esi, MON_EV_PY_RETURN
    mov edx, [rbp - MOPO_BOFF]
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_event
    ERR_M1 .mopo_fail
    jmp .mopo_ok

.mopo_op_yield:
    mov rax, [rbp - MOPO_SP]
    mov rcx, [rax - 8]          ; peek TOS
    mov rdi, rbx
    mov esi, MON_EV_PY_YIELD
    mov edx, [rbp - MOPO_BOFF]
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_event
    ERR_M1 .mopo_fail
    jmp .mopo_ok

.mopo_op_jump_fwd:
    mov rax, [rbp - MOPO_ARG]
    shl rax, 1
    add rax, [rbp - MOPO_BOFF]
    add rax, 2
    V_PACK_I64 rax, r10
    mov rcx, rax
    mov rdi, rbx
    mov esi, MON_EV_JUMP
    mov edx, [rbp - MOPO_BOFF]
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_event
    ERR_M1 .mopo_fail
    jmp .mopo_ok

.mopo_op_jump_bwd:
    mov rax, [rbp - MOPO_BOFF]
    add rax, 2
    mov rdx, [rbp - MOPO_ARG]
    shl rdx, 1
    sub rax, rdx
    V_PACK_I64 rax, r10
    mov rcx, rax
    mov rdi, rbx
    mov esi, MON_EV_JUMP
    mov edx, [rbp - MOPO_BOFF]
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_event
    ERR_M1 .mopo_fail
    jmp .mopo_ok

.mopo_op_branch:
    mov rdi, rbx
    mov esi, MON_EV_BRANCH
    mov edx, [rbp - MOPO_IDX]
    call mon_get_active_tools
    test eax, eax
    jz .mopo_ok
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret

.mopo_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.mopo_fail:
    mov eax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_on_pre_opcode

;; ============================================================================
;; mon_eval_branch(edi = op, esi = arg, rdx = post_ip, rcx = PyFrame*,
;;                 r8 = sp) -> rax = new_ip (0 on error), rdx = new_sp
;; Fails: 0
;; Evaluates POP_JUMP_IF_{FALSE,TRUE,NONE,NOT_NONE} and fires PEP 669 BRANCH.
;; Keeps the four fast-path handlers in src/opcodes/flow.asm completely untouched.
;; ============================================================================
MEB_OP    equ 8
MEB_ARG   equ 16
MEB_IP    equ 24
MEB_FRAME equ 32
MEB_NEWSP equ 40
MEB_VAL   equ 48
MEB_NEWIP equ 56
MEB_TAKEN equ 64
MEB_FSIZE equ 64                ; + 2 pushes = 80 (16-aligned)
global mon_eval_branch
DEF_FUNC mon_eval_branch, MEB_FSIZE
    push rbx
    push r12
    mov [rbp - MEB_OP], rdi
    mov [rbp - MEB_ARG], rsi
    mov [rbp - MEB_IP], rdx
    mov [rbp - MEB_FRAME], rcx
    lea r12, [r8 - 8]           ; new_sp after popping condition
    mov [rbp - MEB_NEWSP], r12
    mov rbx, [r12]              ; popped condition Value (not published yet)
    mov [rbp - MEB_VAL], rbx

    cmp edi, OP_POP_JUMP_IF_NONE
    je .meb_none
    cmp edi, OP_POP_JUMP_IF_NOT_NONE
    je .meb_not_none

    ; POP_JUMP_IF_FALSE (114) / POP_JUMP_IF_TRUE (115)
    lea rax, [rel bool_true]
    cmp rbx, rax
    je .meb_is_true
    lea rax, [rel bool_false]
    cmp rbx, rax
    je .meb_is_false
    mov rdi, rbx
    call obj_is_true
    ERR_M1 .meb_fail            ; unwinder frees condition via pre-pop disp_sp
    mov [rbp - MEB_TAKEN], rax
    mov rcx, [rbp - MEB_FRAME]
    mov [rcx + PyFrame.disp_sp], r12
    mov rdi, rbx
    DECREF_V rdi, rsi
    mov rax, [rbp - MEB_TAKEN]
    jmp .meb_truth_done
.meb_is_true:
    mov rcx, [rbp - MEB_FRAME]
    mov [rcx + PyFrame.disp_sp], r12
    mov eax, 1
    jmp .meb_truth_done
.meb_is_false:
    mov rcx, [rbp - MEB_FRAME]
    mov [rcx + PyFrame.disp_sp], r12
    xor eax, eax
.meb_truth_done:
    cmp qword [rbp - MEB_OP], OP_POP_JUMP_IF_FALSE
    jne .meb_have_taken
    xor eax, 1
    jmp .meb_have_taken

.meb_none:
    mov rcx, [rbp - MEB_FRAME]
    mov [rcx + PyFrame.disp_sp], r12
    lea rax, [rel none_singleton]
    xor edx, edx
    cmp rbx, rax
    sete dl
    mov [rbp - MEB_TAKEN], rdx
    mov rdi, rbx
    DECREF_V rdi, rsi
    mov rax, [rbp - MEB_TAKEN]
    jmp .meb_have_taken

.meb_not_none:
    mov rcx, [rbp - MEB_FRAME]
    mov [rcx + PyFrame.disp_sp], r12
    lea rax, [rel none_singleton]
    xor edx, edx
    cmp rbx, rax
    setne dl
    mov [rbp - MEB_TAKEN], rdx
    mov rdi, rbx
    DECREF_V rdi, rsi
    mov rax, [rbp - MEB_TAKEN]

.meb_have_taken:
    mov rcx, [rbp - MEB_ARG]
    mov rdx, [rbp - MEB_IP]
    test eax, eax
    jz .meb_set_target
    lea rdx, [rdx + rcx*2]
.meb_set_target:
    mov [rbp - MEB_NEWIP], rdx

    ; Fire BRANCH(code, from_off, to_off)
    mov rcx, [rbp - MEB_FRAME]
    mov rdi, [rcx + PyFrame.code]
    lea r10, [rdi + PyCodeObject.co_code]
    mov rax, rdx
    sub rax, r10                ; to_off
    V_PACK_I64 rax, r11
    mov rcx, rax                ; arg0 = to_off
    mov rdx, [rbp - MEB_IP]
    sub rdx, 2
    sub rdx, r10                ; from_off
    mov esi, MON_EV_BRANCH
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_event
    ERR_M1 .meb_fail

    mov rax, [rbp - MEB_NEWIP]
    mov rdx, [rbp - MEB_NEWSP]
    pop r12
    pop rbx
    leave
    ret
.meb_fail:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_eval_branch

;; ============================================================================
;; mon_on_call(rdi = PyFrame*, rsi = post_ip, rdx = callable, rcx = arg0)
;;   -> eax = 1 (CALL was active), 0 (CALL was not active), or -1 (error)
;; Fails: -1
;; Fires PEP 669 CALL(code, byte_offset, callable, arg0). Returns 1 only when
;; CALL was active at this site before the call, so C_RETURN/C_RAISE does not
;; fire for a call to set_events() that turned CALL on mid-call.
;; ============================================================================
MOC_CODE  equ 8
MOC_BOFF  equ 16
MOC_FN    equ 24
MOC_ARG0  equ 32
MOC_FSIZE equ 32                ; + 2 pushes = 48 (16-aligned)
global mon_on_call
DEF_FUNC mon_on_call, MOC_FSIZE
    push rbx
    push r12
    mov rbx, [rdi + PyFrame.code]
    lea rax, [rbx + PyCodeObject.co_code]
    sub rsi, 2
    sub rsi, rax                ; byte_offset
    mov [rbp - MOC_CODE], rbx
    mov [rbp - MOC_BOFF], rsi
    mov [rbp - MOC_FN], rdx
    mov [rbp - MOC_ARG0], rcx

    mov rdi, rbx
    mov edx, esi
    shr edx, 1
    mov esi, MON_EV_CALL
    call mon_get_active_tools
    test eax, eax
    jz .moc_inactive

    mov rdi, [rbp - MOC_CODE]
    mov esi, MON_EV_CALL
    mov edx, [rbp - MOC_BOFF]
    mov rcx, [rbp - MOC_FN]
    mov r8, [rbp - MOC_ARG0]
    mov r9d, 2
    call mon_fire_event
    ERR_M1 .moc_fail
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.moc_inactive:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.moc_fail:
    mov eax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_on_call

;; ============================================================================
;; mon_on_call_done(rdi = PyFrame*, rsi = post_ip, rdx = callable, rcx = arg0,
;;                  r8 = retval_or_0) -> eax = 0 or -1
;; Fails: -1
;; Fires C_RETURN (when retval != 0) or protected C_RAISE (when retval == 0)
;; for non-Python callables (types other than func_type / method_type).
;; ============================================================================
global mon_on_call_done
DEF_FUNC mon_on_call_done
    ; Python functions and bound methods do not fire C_RETURN / C_RAISE.
    V_TEST_PTR rdx, rax
    ja .mocd_not_py
    mov rax, [rdx + PyObject.ob_type]
    lea r9, [rel func_type]
    cmp rax, r9
    je .mocd_ok
    lea r9, [rel method_type]
    cmp rax, r9
    je .mocd_ok
.mocd_not_py:
    mov rdi, [rdi + PyFrame.code]
    lea r9, [rdi + PyCodeObject.co_code]
    sub rsi, 2
    sub rsi, r9                 ; byte_offset
    mov r9, r8                  ; retval_or_0
    mov r8, rcx                 ; arg0
    mov rcx, rdx                ; callable
    mov edx, esi                ; byte_offset
    test r9, r9
    jz .mocd_c_raise
    mov esi, MON_EV_C_RETURN
    mov r9d, 2
    call mon_fire_event         ; err: propagated directly to caller
    leave
    ret
.mocd_c_raise:
    mov esi, MON_EV_C_RAISE
    mov r9d, 2
    call mon_fire_exc_event
.mocd_ok:
    xor eax, eax
    leave
    ret
END_FUNC mon_on_call_done

;; ============================================================================
;; mon_on_stop_iteration(rdi = PyFrame*, esi = end_byte_off, rdx = iter_obj)
;;   -> eax = 0 or -1
;; Fails: -1
;; Fires STOP_ITERATION(code, end_byte_off, StopIteration(retval)) when a
;; generator or coroutine exhausts implicitly in FOR_ITER or SEND.
;; ============================================================================
MSI_CODE  equ 8
MSI_OFF   equ 16
MSI_RET   equ 24
MSI_EXC   equ 32
MSI_FSIZE equ 32                ; + 2 pushes = 48 (16-aligned)
global mon_on_stop_iteration
DEF_FUNC mon_on_stop_iteration, MSI_FSIZE
    push rbx
    push r12
    ; Only generators / coroutines produce implicit StopIteration.
    V_TEST_PTR rdx, rax
    ja .msi_ok
    mov rax, [rdx + PyObject.ob_type]
    lea rcx, [rel gen_type]
    cmp rax, rcx
    je .msi_is_gen
    lea rcx, [rel coro_type]
    cmp rax, rcx
    je .msi_is_gen
    lea rcx, [rel coro_wrapper_type]
    cmp rax, rcx
    jne .msi_ok
    mov rdx, [rdx + PyCoroWrapperObject.cw_coro]
    test rdx, rdx
    jz .msi_ok
.msi_is_gen:
    mov rbx, [rdi + PyFrame.code]
    mov [rbp - MSI_CODE], rbx
    mov [rbp - MSI_OFF], rsi
    mov r12, [rdx + PyGenObject.gi_return_value]
    mov [rbp - MSI_RET], r12

    ; Fast exit if STOP_ITERATION is not active here (avoid allocating exc)
    mov rdi, rbx
    mov edx, esi
    shr edx, 1
    mov esi, MON_EV_STOP_ITERATION
    call mon_get_active_tools
    test eax, eax
    jz .msi_ok

    ; Build StopIteration(gi_return_value) or StopIteration()
    lea rdi, [rel exc_StopIteration_type]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    lea rsi, [rbp - MSI_RET]
    xor edx, edx
    cmp qword [rbp - MSI_RET], 0
    je .msi_call_ctor
    mov edx, 1
.msi_call_ctor:
    call rax                    ; err: 0 checked below
    test rax, rax
    jz .msi_fail
    mov [rbp - MSI_EXC], rax

    mov rdi, [rbp - MSI_CODE]
    mov esi, MON_EV_STOP_ITERATION
    mov edx, [rbp - MSI_OFF]
    mov rcx, rax
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_event         ; err: saved in ebx across decref
    mov ebx, eax
    mov rdi, [rbp - MSI_EXC]
    call obj_decref
    mov eax, ebx
    pop r12
    pop rbx
    leave
    ret
.msi_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.msi_fail:
    mov eax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_on_stop_iteration

;; ============================================================================
;; mon_load_super_obj(rdi = PyFrame*, rsi = post_ip, rdx = global_super,
;;                    rcx = cls, r8 = self, r9d = has2) -> rax = super_obj or 0
;; Fails: 0
;; Runs PEP 669 CALL + super construction + C_RETURN/C_RAISE for LOAD_SUPER_ATTR.
;; ============================================================================
MLSO_FRAME  equ 8
MLSO_IP     equ 16
MLSO_SUPER  equ 24
MLSO_ARG0   equ 32
MLSO_HAS2   equ 40
MLSO_ARGS   equ 56              ; 2-element Value array [cls, self]
MLSO_OBJ    equ 64
MLSO_FSIZE  equ 64              ; + 2 pushes = 80 (16-aligned)
global mon_load_super_obj
DEF_FUNC mon_load_super_obj, MLSO_FSIZE
    push rbx
    push r12
    mov [rbp - MLSO_FRAME], rdi
    mov [rbp - MLSO_IP], rsi
    mov [rbp - MLSO_SUPER], rdx
    mov [rbp - MLSO_HAS2], r9
    mov [rbp - MLSO_ARGS], rcx
    mov [rbp - MLSO_ARGS + 8], r8

    mov rax, rcx
    test r9d, r9d
    jnz .mlso_arg_ok
    lea rax, [rel mon_missing_obj]
.mlso_arg_ok:
    mov [rbp - MLSO_ARG0], rax
    mov rcx, rax
    call mon_on_call
    ERR_M1 .mlso_fail
    mov r12d, eax               ; 1 if CALL was active before super()

    mov rdi, [rbp - MLSO_SUPER]
    lea rax, [rel super_type]
    cmp rdi, rax
    jne .mlso_custom
    lea rsi, [rbp - MLSO_ARGS]
    mov edx, 2
    call super_construct        ; err: 0 handled via mon_on_call_done below
    jmp .mlso_after
.mlso_custom:
    lea rsi, [rbp - MLSO_ARGS]
    mov rdx, [rbp - MLSO_HAS2]
    call obj_call_n             ; err: 0 handled via mon_on_call_done below
.mlso_after:
    mov [rbp - MLSO_OBJ], rax
    test r12d, r12d
    jz .mlso_skip_done
    mov rdi, [rbp - MLSO_FRAME]
    mov rsi, [rbp - MLSO_IP]
    mov rdx, [rbp - MLSO_SUPER]
    mov rcx, [rbp - MLSO_ARG0]
    mov r8, rax
    call mon_on_call_done       ; err: -1 checked below
    jmp .mlso_check_res
.mlso_skip_done:
    xor eax, eax
.mlso_check_res:
    mov rbx, [rbp - MLSO_OBJ]
    test rbx, rbx
    jz .mlso_fail
    test eax, eax
    jns .mlso_ok
    mov rdi, rbx
    call obj_decref
.mlso_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.mlso_ok:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_load_super_obj

;; ============================================================================
;; mon_on_throw(rdi = PyFrame*, rsi = disp_ip) -> void
;; Fires protected PY_THROW(code, byte_offset, exc) on gen.throw resume.
;; ============================================================================
global mon_on_throw
DEF_FUNC mon_on_throw
    mov rcx, [gs:ThreadState.current_exception]
    test rcx, rcx
    jz .mot_done
    mov rdi, [rdi + PyFrame.code]
    lea rdx, [rdi + PyCodeObject.co_code]
    sub rsi, rdx                ; byte_offset (disp_ip already pre-advance)
    mov edx, esi
    mov esi, MON_EV_PY_THROW
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_exc_event
.mot_done:
    leave
    ret
END_FUNC mon_on_throw

;; ============================================================================
;; mon_on_exc_raise(rdi = PyFrame*, rsi = disp_ip, edx = is_reraise) -> void
;; Fires protected RAISE or RERAISE(code, byte_offset, exc) in eval_exception_unwind.
;; ============================================================================
global mon_on_exc_raise
DEF_FUNC mon_on_exc_raise
    mov rcx, [gs:ThreadState.current_exception]
    test rcx, rcx
    jz .moer_done
    mov rdi, [rdi + PyFrame.code]
    lea r8, [rdi + PyCodeObject.co_code]
    sub rsi, r8                 ; byte_offset
    mov r8d, edx                ; is_reraise
    mov edx, esi                ; byte_offset
    mov esi, MON_EV_RAISE
    test r8d, r8d
    jz .moer_fire
    mov esi, MON_EV_RERAISE
.moer_fire:
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_exc_event
.moer_done:
    leave
    ret
END_FUNC mon_on_exc_raise

;; ============================================================================
;; mon_on_exc_handled(rdi = PyFrame*, esi = target_byte_off) -> void
;; Fires protected EXCEPTION_HANDLED(code, target_byte_off, exc).
;; ============================================================================
global mon_on_exc_handled
DEF_FUNC mon_on_exc_handled
    mov rcx, [gs:ThreadState.current_exception]
    test rcx, rcx
    jz .moeh_done
    mov rdi, [rdi + PyFrame.code]
    mov edx, esi                ; target_byte_off
    mov esi, MON_EV_EXCEPTION_HANDLED
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_exc_event
.moeh_done:
    leave
    ret
END_FUNC mon_on_exc_handled

;; ============================================================================
;; mon_on_exc_unwind(rdi = PyFrame*, rsi = disp_ip) -> void
;; Fires protected PY_UNWIND(code, byte_offset, exc) on unhandled frame exit.
;; ============================================================================
global mon_on_exc_unwind
DEF_FUNC mon_on_exc_unwind
    mov rcx, [gs:ThreadState.current_exception]
    test rcx, rcx
    jz .moeu_done
    mov rdi, [rdi + PyFrame.code]
    lea rdx, [rdi + PyCodeObject.co_code]
    sub rsi, rdx                ; byte_offset
    mov edx, esi
    mov esi, MON_EV_PY_UNWIND
    xor r8d, r8d
    mov r9d, 1
    call mon_fire_exc_event
.moeu_done:
    leave
    ret
END_FUNC mon_on_exc_unwind

;; ============================================================================
;; monitoring_code_dealloc(rdi = PyCodeObject*) -> void
;; Releases PyCodeMonitoring attached to code on code_dealloc.
;; ============================================================================
global monitoring_code_dealloc
DEF_FUNC monitoring_code_dealloc, 8     ; + 1 push = 16-aligned
    push rbx
    mov rbx, [rdi + PyCodeObject.co_monitoring]
    mov qword [rdi + PyCodeObject.co_monitoring], 0
    test rbx, rbx
    jz .mcd_done
    cmp dword [rbx + PyCodeMonitoring.local_active], 0
    je .mcd_free
    RT_LOCK mon_lock
    dec qword [rel mon_local_active_count]
    call mon_update_hook_locked
    RT_UNLOCK mon_lock
.mcd_free:
    mov rdi, [rbx + PyCodeMonitoring.dis_line]
    test rdi, rdi
    jz .mcd_f2
    call ap_free
.mcd_f2:
    mov rdi, [rbx + PyCodeMonitoring.dis_instr]
    test rdi, rdi
    jz .mcd_f3
    call ap_free
.mcd_f3:
    mov rdi, [rbx + PyCodeMonitoring.dis_other]
    test rdi, rdi
    jz .mcd_f4
    call ap_free
.mcd_f4:
    mov rdi, rbx
    call ap_free
.mcd_done:
    pop rbx
    leave
    ret
END_FUNC monitoring_code_dealloc

;; ============================================================================
;; monitoring_after_fork_child() -> void
;; Resets mon_lock in forked child process.
;; ============================================================================
global monitoring_after_fork_child
DEF_FUNC_BARE monitoring_after_fork_child
    mov dword [rel mon_lock], 0
    ret
END_FUNC monitoring_after_fork_child

;; ============================================================================
;; Python API: sys.monitoring.use_tool_id(tool_id, name, /) -> None
;; Fails: 0
;; ============================================================================
MUTI_NAME  equ 8
MUTI_FRAME equ 16               ; + 2 pushes = 32 (16-aligned)
global mon_use_tool_id_fn
DEF_FUNC mon_use_tool_id_fn, MUTI_FRAME
    push rbx
    push r12
    mov rbx, rdi                ; args
    mov rdi, [rbx]
    call mon_parse_tool_id
    ERR_M1 .muti_fail
    mov r12, rax                ; tool_id

    mov rax, [rbx + 8]          ; name
    mov [rbp - MUTI_NAME], rax
    V_TEST_PTR rax, rcx
    ja .muti_not_str
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    je .muti_str_ok
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .muti_not_str
.muti_str_ok:
    RT_LOCK mon_lock
    lea rcx, [rel mon_tool_names]
    cmp qword [rcx + r12*8], 0
    jne .muti_in_use
    mov rax, [rbp - MUTI_NAME]
    INCREF_V rax, rdx
    mov [rcx + r12*8], rax
    RT_UNLOCK mon_lock
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.muti_in_use:
    RT_UNLOCK mon_lock
    SET_EXC exc_ValueError_type, "tool is already in use"
    jmp .muti_fail
.muti_not_str:
    SET_EXC exc_ValueError_type, "tool name must be a str"
.muti_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_use_tool_id_fn

;; ============================================================================
;; Python API: sys.monitoring.free_tool_id(tool_id, /) -> None
;; Fails: 0
;; ============================================================================
global mon_free_tool_id_fn
DEF_FUNC mon_free_tool_id_fn, 8         ; + 1 push = 16-aligned
    push rbx
    mov rdi, [rdi]
    call mon_parse_tool_id
    ERR_M1 .mfti_fail
    RT_LOCK mon_lock
    lea rcx, [rel mon_tool_names]
    mov rbx, [rcx + rax*8]
    mov qword [rcx + rax*8], 0
    RT_UNLOCK mon_lock
    test rbx, rbx
    jz .mfti_none
    mov rdi, rbx
    call obj_decref
.mfti_none:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.mfti_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC mon_free_tool_id_fn

;; ============================================================================
;; Python API: sys.monitoring.get_tool(tool_id, /) -> str | None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL mon_get_tool_fn, 8       ; + 1 push = 16-aligned
    push rbx
    mov rdi, [rdi]
    call mon_parse_tool_id
    ERR_M1 .mgt_fail
    RT_LOCK mon_lock
    lea rcx, [rel mon_tool_names]
    mov rbx, [rcx + rax*8]
    test rbx, rbx
    jz .mgt_none
    INCREF rbx
    RT_UNLOCK mon_lock
    mov rax, rbx
    pop rbx
    leave
    ret
.mgt_none:
    RT_UNLOCK mon_lock
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.mgt_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC mon_get_tool_fn

;; ============================================================================
;; Python API: sys.monitoring.register_callback(tool_id, event, func, /) -> old
;; Fails: 0
;; ============================================================================
MRC_TOOL  equ 8
MRC_EV    equ 16
MRC_FUNC  equ 24
MRC_FRAME equ 32                ; + 2 pushes = 48 (16-aligned)
global mon_register_callback_fn
DEF_FUNC mon_register_callback_fn, MRC_FRAME
    push rbx
    push r12
    mov rbx, rdi                ; args
    mov rdi, [rbx]
    call mon_parse_tool_id
    ERR_M1 .mrc_fail
    mov [rbp - MRC_TOOL], rax

    mov rdi, [rbx + 8]          ; event
    call obj_as_index
    ERR_M1 .mrc_fail
    ; Require exactly one bit set and 0 <= bit < MON_NUM_EVENTS
    test rax, rax
    jle .mrc_bad_count
    lea rcx, [rax - 1]
    test rax, rcx
    jnz .mrc_bad_count
    bsr rcx, rax
    cmp rcx, MON_NUM_EVENTS
    jae .mrc_bad_event
    mov [rbp - MRC_EV], rcx

    mov rax, [rbx + 16]         ; func
    mov [rbp - MRC_FUNC], rax
    CSTRING rdi, "sys.monitoring.register_callback"
    mov rsi, rax
    call audit_emit_cstr1
    ERR_M1 .mrc_fail

    mov r12, [rbp - MRC_FUNC]
    lea rax, [rel none_singleton]
    cmp r12, rax
    jne .mrc_have_cb
    xor r12d, r12d
    jmp .mrc_swap
.mrc_have_cb:
    INCREF_V r12, rdx
.mrc_swap:
    RT_LOCK mon_lock
    mov rax, [rbp - MRC_TOOL]
    imul eax, eax, MON_NUM_EVENTS
    add rax, [rbp - MRC_EV]
    lea rcx, [rel mon_callbacks]
    mov rbx, [rcx + rax*8]
    mov [rcx + rax*8], r12
    RT_UNLOCK mon_lock

    test rbx, rbx
    jnz .mrc_ret_old
    lea rbx, [rel none_singleton]
    INCREF rbx
.mrc_ret_old:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.mrc_bad_count:
    SET_EXC exc_ValueError_type, "The callback can only be set for one event at a time"
    jmp .mrc_fail
.mrc_bad_event:
    SET_EXC exc_ValueError_type, "invalid event"
.mrc_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_register_callback_fn

;; ============================================================================
;; Python API: sys.monitoring.get_events(tool_id, /) -> int
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL mon_get_events_fn, 8     ; + 1 push = 16-aligned
    push rbx
    mov rdi, [rdi]
    call mon_parse_tool_id
    ERR_M1 .mge_fail
    mov ebx, eax
    RT_LOCK mon_lock
    lea rsi, [rel mon_global_tools]
    xor eax, eax
    xor edx, edx
    mov ecx, ebx
.mge_loop:
    movzx r8d, byte [rsi + rdx]
    bt r8d, ecx
    jnc .mge_next
    bts eax, edx
.mge_next:
    inc edx
    cmp edx, MON_NUM_UNGROUPED_EVENTS
    jb .mge_loop
    RT_UNLOCK mon_lock
    V_PACK_I64 rax, rcx
    pop rbx
    leave
    ret
.mge_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC mon_get_events_fn

;; ============================================================================
;; mon_validate_c_events(rax = event_set) -> rax = stripped event_set, or -1
;; Fails: -1
;; ============================================================================
MON_C_RETURN_EVENTS equ (1 << MON_EV_C_RETURN) | (1 << MON_EV_C_RAISE)
MON_C_CALL_EVENTS   equ MON_C_RETURN_EVENTS | (1 << MON_EV_CALL)

DEF_FUNC_LOCAL mon_validate_c_events
    test rax, MON_C_RETURN_EVENTS
    jz .mvce_ok
    mov rcx, rax
    and rcx, MON_C_CALL_EVENTS
    cmp rcx, MON_C_CALL_EVENTS
    jne .mvce_err
    and rax, ~MON_C_RETURN_EVENTS
.mvce_ok:
    leave
    ret
.mvce_err:
    SET_EXC exc_ValueError_type, "cannot set C_RETURN or C_RAISE events independently"
    mov rax, -1
    leave
    ret
END_FUNC mon_validate_c_events

;; ============================================================================
;; Python API: sys.monitoring.set_events(tool_id, event_set, /) -> None
;; Fails: 0
;; ============================================================================
MSE_TOOL  equ 8
MSE_EV    equ 16
MSE_FRAME equ 16                ; + 2 pushes = 32 (16-aligned)
global mon_set_events_fn
DEF_FUNC mon_set_events_fn, MSE_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, [rbx]
    call mon_parse_tool_id
    ERR_M1 .mse_fail
    mov [rbp - MSE_TOOL], rax

    mov rdi, [rbx + 8]
    call obj_as_index
    ERR_M1 .mse_fail
    test rax, rax
    js .mse_bad_set
    cmp rax, (1 << MON_NUM_EVENTS)
    jge .mse_bad_set
    call mon_validate_c_events
    ERR_M1 .mse_fail
    mov [rbp - MSE_EV], rax

    ; Seed executing frames before enabling LINE
    test rax, (1 << MON_EV_LINE)
    jz .mse_no_seed
    call mon_seed_active_frames
.mse_no_seed:
    RT_LOCK mon_lock
    mov r12, [rbp - MSE_TOOL]
    lea rcx, [rel mon_tool_names]
    cmp qword [rcx + r12*8], 0
    je .mse_not_in_use

    mov rax, [rbp - MSE_EV]
    lea rsi, [rel mon_global_tools]
    mov ecx, r12d
    mov r8d, 1
    shl r8d, cl
    mov r9d, r8d
    not r9d
    xor edx, edx
.mse_loop:
    movzx r10d, byte [rsi + rdx]
    and r10d, r9d
    bt rax, rdx
    jnc .mse_store
    or r10d, r8d
.mse_store:
    mov byte [rsi + rdx], r10b
    inc edx
    cmp edx, MON_NUM_UNGROUPED_EVENTS
    jb .mse_loop

    call mon_update_hook_locked
    RT_UNLOCK mon_lock

    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.mse_not_in_use:
    RT_UNLOCK mon_lock
    SET_EXC exc_ValueError_type, "tool is not in use"
    jmp .mse_fail
.mse_bad_set:
    SET_EXC exc_ValueError_type, "invalid event set"
.mse_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_set_events_fn

;; ============================================================================
;; Python API: sys.monitoring.get_local_events(tool_id, code, /) -> int
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL mon_get_local_events_fn, 0   ; + 2 pushes = 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    ; Check code is a code object first (matches CPython order)
    mov r12, [rbx + 8]
    V_TEST_PTR r12, rax
    ja .mgle_not_code
    lea rax, [rel code_type]
    cmp [r12 + PyObject.ob_type], rax
    jne .mgle_not_code

    mov rdi, [rbx]
    call mon_parse_tool_id
    ERR_M1 .mgle_fail
    mov ebx, eax

    RT_LOCK mon_lock
    xor eax, eax
    mov rsi, [r12 + PyCodeObject.co_monitoring]
    test rsi, rsi
    jz .mgle_unlock
    xor edx, edx
    mov ecx, ebx
.mgle_loop:
    movzx r8d, byte [rsi + PyCodeMonitoring.local_tools + rdx]
    bt r8d, ecx
    jnc .mgle_next
    bts eax, edx
.mgle_next:
    inc edx
    cmp edx, MON_NUM_LOCAL_EVENTS
    jb .mgle_loop
.mgle_unlock:
    RT_UNLOCK mon_lock
    V_PACK_I64 rax, rcx
    pop r12
    pop rbx
    leave
    ret
.mgle_not_code:
    SET_EXC exc_TypeError_type, "code must be a code object"
.mgle_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_get_local_events_fn

;; ============================================================================
;; Python API: sys.monitoring.set_local_events(tool_id, code, event_set, /) -> None
;; Fails: 0
;; ============================================================================
MSLE_TOOL  equ 8
MSLE_CODE  equ 16
MSLE_EV    equ 24
MSLE_FRAME equ 32               ; + 2 pushes = 48 (16-aligned)
DEF_FUNC_LOCAL mon_set_local_events_fn, MSLE_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + 8]          ; code
    V_TEST_PTR r12, rax
    ja .msle_not_code
    lea rax, [rel code_type]
    cmp [r12 + PyObject.ob_type], rax
    jne .msle_not_code
    mov [rbp - MSLE_CODE], r12

    mov rdi, [rbx]              ; tool_id
    call mon_parse_tool_id
    ERR_M1 .msle_fail
    mov [rbp - MSLE_TOOL], rax

    mov rdi, [rbx + 16]         ; event_set
    call obj_as_index
    ERR_M1 .msle_fail
    call mon_validate_c_events
    ERR_M1 .msle_fail
    test rax, rax
    js .msle_bad_set
    cmp rax, (1 << MON_NUM_LOCAL_EVENTS)
    jge .msle_bad_set
    mov [rbp - MSLE_EV], rax

    test rax, (1 << MON_EV_LINE)
    jz .msle_no_seed
    call mon_seed_active_frames
.msle_no_seed:
    RT_LOCK mon_lock
    mov rax, [rbp - MSLE_TOOL]
    lea rcx, [rel mon_tool_names]
    cmp qword [rcx + rax*8], 0
    je .msle_not_in_use

    mov rdi, [rbp - MSLE_CODE]
    call mon_ensure_code_locked
    mov r12, rax                ; PyCodeMonitoring*

    mov rax, [rbp - MSLE_EV]
    mov rcx, [rbp - MSLE_TOOL]
    mov r8d, 1
    shl r8d, cl
    mov r9d, r8d
    not r9d
    xor edx, edx
    xor ebx, ebx                ; OR of all local_tools[0..9]
.msle_loop:
    movzx r10d, byte [r12 + PyCodeMonitoring.local_tools + rdx]
    and r10d, r9d
    bt rax, rdx
    jnc .msle_store
    or r10d, r8d
.msle_store:
    mov byte [r12 + PyCodeMonitoring.local_tools + rdx], r10b
    or ebx, r10d
    inc edx
    cmp edx, MON_NUM_LOCAL_EVENTS
    jb .msle_loop

    ; Maintain mon_local_active_count transitions (0->1 / 1->0)
    xor eax, eax
    test ebx, ebx
    setnz al
    mov ecx, [r12 + PyCodeMonitoring.local_active]
    cmp eax, ecx
    je .msle_unlock
    mov [r12 + PyCodeMonitoring.local_active], eax
    test eax, eax
    jz .msle_dec
    inc qword [rel mon_local_active_count]
    jmp .msle_upd
.msle_dec:
    dec qword [rel mon_local_active_count]
.msle_upd:
    call mon_update_hook_locked
.msle_unlock:
    RT_UNLOCK mon_lock
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.msle_not_in_use:
    RT_UNLOCK mon_lock
    SET_EXC exc_ValueError_type, "tool is not in use"
    jmp .msle_fail
.msle_not_code:
    SET_EXC exc_TypeError_type, "code must be a code object"
    jmp .msle_fail
.msle_bad_set:
    SET_EXC exc_ValueError_type, "invalid local event set"
.msle_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_set_local_events_fn

;; ============================================================================
;; Python API: sys.monitoring.restart_events() -> None
;; ============================================================================
DEF_FUNC_LOCAL mon_restart_events_fn
    RT_LOCK mon_lock
    inc qword [rel mon_restart_gen]
    RT_UNLOCK mon_lock
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
END_FUNC mon_restart_events_fn

;; ============================================================================
;; Python API: sys.monitoring._all_events() -> dict[str, int]
;; Fails: 0
;; ============================================================================
MAE_DICT  equ 8
MAE_SNAP  equ 24                ; 16 bytes snapshot of mon_global_tools
MAE_FRAME equ 32                ; + 2 pushes = 48 (16-aligned)
DEF_FUNC_LOCAL mon_all_events_fn, MAE_FRAME
    push rbx
    push r12
    RT_LOCK mon_lock
    lea rsi, [rel mon_global_tools]
    mov rax, [rsi]
    mov rdx, [rsi + 8]
    mov [rbp - MAE_SNAP], rax
    mov [rbp - MAE_SNAP + 8], rdx
    RT_UNLOCK mon_lock

    call dict_new
    mov [rbp - MAE_DICT], rax
    xor ebx, ebx
.mae_loop:
    movzx r12d, byte [rbp - MAE_SNAP + rbx]
    test r12d, r12d
    jz .mae_next
    lea rcx, [rel mon_event_names]
    mov rdi, [rcx + rbx*8]
    call str_from_cstr_heap
    mov rsi, rax
    mov rdi, [rbp - MAE_DICT]
    mov rdx, r12
    V_PACK_I64 rdx, rcx
    push rsi
    push rsi
    call dict_set_str
    pop rdi
    pop rdi
    call obj_decref
.mae_next:
    inc ebx
    cmp ebx, MON_NUM_UNGROUPED_EVENTS
    jb .mae_loop
    mov rax, [rbp - MAE_DICT]
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_all_events_fn

;; ============================================================================
;; mon_set_dict_owned(rdi = dict, rsi = name_cstr, rdx = Value) -> void
;; Inserts name -> val into a runtime-owned dict; does NOT steal val.
;; ============================================================================
DEF_FUNC_LOCAL mon_set_dict_val, 8      ; + 3 pushes = 32 (16-aligned)
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov r13, rax
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r12
    call dict_set_str
    mov rdi, r13
    call obj_decref
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC mon_set_dict_val

;; ============================================================================
;; monitoring_module_init() -> rax = PyModuleObject* ("sys.monitoring")
;; ============================================================================
global monitoring_module_init
DEF_FUNC monitoring_module_init, 8      ; + 3 pushes = 32 (16-aligned)
    push rbx
    push r12
    push r13

    mov qword [rel mon_restart_gen], 1

    call dict_new
    mov rbx, rax                ; module dict

    ; Standard module attributes matching CPython
    lea rsi, [rel mon_n_doc]
    lea rdx, [rel none_singleton]
    mov rdi, rbx
    call mon_set_dict_val
    lea rsi, [rel mon_n_package]
    lea rdx, [rel none_singleton]
    mov rdi, rbx
    call mon_set_dict_val
    lea rsi, [rel mon_n_loader]
    lea rdx, [rel none_singleton]
    mov rdi, rbx
    call mon_set_dict_val
    lea rsi, [rel mon_n_spec]
    lea rdx, [rel none_singleton]
    mov rdi, rbx
    call mon_set_dict_val

    ; Singletons: DISABLE, MISSING
    lea rsi, [rel mon_n_DISABLE]
    lea rdx, [rel mon_disable_obj]
    mov rdi, rbx
    call mon_set_dict_val
    lea rsi, [rel mon_n_MISSING]
    lea rdx, [rel mon_missing_obj]
    mov rdi, rbx
    call mon_set_dict_val

    ; Tool ID constants
    lea rsi, [rel mon_n_DEBUGGER_ID]
    mov rdx, V_INT(0)
    mov rdi, rbx
    call mon_set_dict_val
    lea rsi, [rel mon_n_COVERAGE_ID]
    mov rdx, V_INT(1)
    mov rdi, rbx
    call mon_set_dict_val
    lea rsi, [rel mon_n_PROFILER_ID]
    mov rdx, V_INT(2)
    mov rdi, rbx
    call mon_set_dict_val
    lea rsi, [rel mon_n_OPTIMIZER_ID]
    mov rdx, V_INT(5)
    mov rdi, rbx
    call mon_set_dict_val

    ; events = SimpleNamespace(NO_EVENTS=0, PY_START=1, ..., C_RAISE=65536)
    call namespace_new
    mov r12, rax
    mov r13, [r12 + PySimpleNamespaceObject.ns_dict]
    lea rsi, [rel mon_n_NO_EVENTS]
    mov rdx, V_INT(0)
    mov rdi, r13
    call mon_set_dict_val

    xor ecx, ecx
.mmi_ev_loop:
    push rcx
    push rcx
    lea rax, [rel mon_event_names]
    mov rsi, [rax + rcx*8]
    mov edx, 1
    shl rdx, cl
    V_PACK_I64 rdx, r8
    mov rdi, r13
    call mon_set_dict_val
    pop rcx
    pop rcx
    inc ecx
    cmp ecx, MON_NUM_EVENTS
    jb .mmi_ev_loop

    lea rsi, [rel mon_n_events]
    mov rdx, r12
    mov rdi, rbx
    call mon_set_dict_val
    mov rdi, r12
    call obj_decref

    ; Functions (positional-only, exact arities matching CPython Clinic)
    ADD_FN_N mon_n_use_tool_id,       mon_use_tool_id_fn,       2, 2
    ADD_FN_N mon_n_free_tool_id,      mon_free_tool_id_fn,      1, 1
    ADD_FN_N mon_n_get_tool,          mon_get_tool_fn,          1, 1
    ADD_FN_N mon_n_register_callback, mon_register_callback_fn, 3, 3
    ADD_FN_N mon_n_get_events,        mon_get_events_fn,        1, 1
    ADD_FN_N mon_n_set_events,        mon_set_events_fn,        2, 2
    ADD_FN_N mon_n_get_local_events,  mon_get_local_events_fn,  2, 2
    ADD_FN_N mon_n_set_local_events,  mon_set_local_events_fn,  3, 3
    ADD_FN_N mon_n_restart_events,    mon_restart_events_fn,    0, 0
    ADD_FN_N mon_n_all_events,        mon_all_events_fn,        0, 0

    ; Build PyModuleObject("sys.monitoring", dict)
    lea rdi, [rel mon_n_modname]
    call str_from_cstr_heap
    mov r13, rax
    mov rdi, r13                ; name (module_new INCREFs)
    mov rsi, rbx                ; dict (module_new INCREFs)
    call module_new
    mov r12, rax
    mov rdi, r13
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC monitoring_module_init

section .data

align 8
global mon_disable_obj
mon_disable_obj:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq object_type              ; ob_type

align 8
global mon_missing_obj
mon_missing_obj:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq object_type              ; ob_type

align 64
mon_lock: dd 0

section .bss
alignb 8
mon_tool_names:         resq MON_NUM_TOOLS
mon_callbacks:          resq MON_NUM_TOOLS * MON_NUM_EVENTS
mon_global_tools:       resb 16
global mon_global_any
mon_global_any:         resq 1
global mon_exc_active
mon_exc_active:         resq 1
mon_local_active_count: resq 1
mon_restart_gen:        resq 1

section .rodata
mon_n_modname:           db "sys.monitoring", 0
mon_n_doc:               db "__doc__", 0
mon_n_package:           db "__package__", 0
mon_n_loader:            db "__loader__", 0
mon_n_spec:              db "__spec__", 0
mon_n_DISABLE:           db "DISABLE", 0
mon_n_MISSING:           db "MISSING", 0
mon_n_events:            db "events", 0
mon_n_NO_EVENTS:         db "NO_EVENTS", 0
mon_n_DEBUGGER_ID:       db "DEBUGGER_ID", 0
mon_n_COVERAGE_ID:       db "COVERAGE_ID", 0
mon_n_PROFILER_ID:       db "PROFILER_ID", 0
mon_n_OPTIMIZER_ID:      db "OPTIMIZER_ID", 0
mon_n_use_tool_id:       db "use_tool_id", 0
mon_n_free_tool_id:      db "free_tool_id", 0
mon_n_get_tool:          db "get_tool", 0
mon_n_register_callback: db "register_callback", 0
mon_n_get_events:        db "get_events", 0
mon_n_set_events:        db "set_events", 0
mon_n_get_local_events:  db "get_local_events", 0
mon_n_set_local_events:  db "set_local_events", 0
mon_n_restart_events:    db "restart_events", 0
mon_n_all_events:        db "_all_events", 0

mon_ev_s0:  db "PY_START", 0
mon_ev_s1:  db "PY_RESUME", 0
mon_ev_s2:  db "PY_RETURN", 0
mon_ev_s3:  db "PY_YIELD", 0
mon_ev_s4:  db "CALL", 0
mon_ev_s5:  db "LINE", 0
mon_ev_s6:  db "INSTRUCTION", 0
mon_ev_s7:  db "JUMP", 0
mon_ev_s8:  db "BRANCH", 0
mon_ev_s9:  db "STOP_ITERATION", 0
mon_ev_s10: db "RAISE", 0
mon_ev_s11: db "EXCEPTION_HANDLED", 0
mon_ev_s12: db "PY_UNWIND", 0
mon_ev_s13: db "PY_THROW", 0
mon_ev_s14: db "RERAISE", 0
mon_ev_s15: db "C_RETURN", 0
mon_ev_s16: db "C_RAISE", 0

align 8
mon_event_names:
    dq mon_ev_s0, mon_ev_s1, mon_ev_s2, mon_ev_s3, mon_ev_s4
    dq mon_ev_s5, mon_ev_s6, mon_ev_s7, mon_ev_s8, mon_ev_s9
    dq mon_ev_s10, mon_ev_s11, mon_ev_s12, mon_ev_s13, mon_ev_s14
    dq mon_ev_s15, mon_ev_s16

mon_err_dis_prefix: db "Cannot disable ", 0
mon_err_dis_prefix_len equ $ - mon_err_dis_prefix - 1
mon_err_dis_suffix: db " events. Callback removed.", 0
