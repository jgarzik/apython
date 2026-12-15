; audit.asm - sys.audit / sys.addaudithook, PYTHONBREAKPOINT breakpointhook,
;             sys.stdlib_module_names, sys._current_exceptions, BytesWarning.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "value.inc"
%include "audit.inc"


extern ap_malloc
extern ap_realloc
extern ap_free
extern ap_memcpy
extern ap_strlen
extern getenv
extern obj_decref
extern obj_incref
extern obj_call_n
extern obj_getattr_opt
extern obj_is_true
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern tuple_new
extern bytes_new
extern val_from_i64
extern dict_new
extern dict_set_str
extern set_new_of_type
extern set_reserve
extern set_add
extern frozenset_type
extern set_exception
extern exc_TypeError_type
extern exc_Exception_type
extern exc_ImportError_type
extern exc_AttributeError_type
extern exc_RuntimeWarning_type
extern exc_BytesWarning_type
extern exc_isinstance
extern import_module
extern main_sysflags
extern tstate_list_head
extern stdlib_module_names_count
extern stdlib_module_names_table

section .data
align 64
audit_lock: dd 0

section .bss
alignb 8
global audit_hook_count
audit_hook_count: resq 1
audit_hook_cap:   resq 1
audit_hooks:      resq 1        ; raw C array of PyObject* (NOT a Python list, invisible to gc)

section .text

;; ============================================================================
;; audit_emit(rdi = event_str, rsi = args_tuple) -> rax = 0 ok, -1 error
;; Fails: -1
;;
;; Dispatches (event_str, args_tuple) to all registered audit hooks in order.
;; Snapshots the hook array under audit_lock so hooks may safely register new
;; hooks or run arbitrary Python without holding audit_lock.
;; Disables tracing during each hook call unless hook.__cantrace__ is truthy.
;; ============================================================================
AE_EV     equ 8
AE_ARGS   equ 16
AE_SNAP   equ 24
AE_CNT    equ 32
AE_I      equ 40
AE_KW     equ 48
AE_CALLA  equ 64                ; 2 qwords at -64, -56
AE_CTRACE equ 72
AE_FRAME  equ 80                ; + 2 pushes = 96, 16-aligned
global audit_emit
DEF_FUNC audit_emit, AE_FRAME
    push rbx
    push r12
    cmp qword [rel audit_hook_count], 0
    je .ae_fast_ok

    mov [rbp - AE_EV], rdi
    mov [rbp - AE_ARGS], rsi

    RT_LOCK_GATED audit_lock
    mov rbx, [rel audit_hook_count]
    test rbx, rbx
    jz .ae_unlock_ok
    mov [rbp - AE_CNT], rbx
    mov rdi, rbx
    shl rdi, 3
    call ap_malloc
    mov [rbp - AE_SNAP], rax
    mov rsi, [rel audit_hooks]
    xor ecx, ecx
.ae_copy:
    cmp rcx, rbx
    jge .ae_copy_done
    mov rdx, [rsi + rcx*8]
    INCREF rdx
    mov [rax + rcx*8], rdx
    inc rcx
    jmp .ae_copy
.ae_copy_done:
    RT_UNLOCK_GATED audit_lock

    mov qword [rbp - AE_I], 0
.ae_loop:
    mov rcx, [rbp - AE_I]
    cmp rcx, [rbp - AE_CNT]
    jge .ae_done_ok
    mov rax, [rbp - AE_SNAP]
    mov rbx, [rax + rcx*8]      ; hook callable

    ; Check hook.__cantrace__ (suppress tracing unless truthy)
    mov qword [rbp - AE_CTRACE], 0
    cmp qword [gs:ThreadState.tracing_depth], 0
    jne .ae_call_hook
    CSTRING rdi, "__cantrace__"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below if absent/raised
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ae_ct_chk
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ae_ct_chk:
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .ae_suppress_trace
    push rdi
    sub rsp, 8
    call obj_is_true            ; err: cleared below if raised
    mov r12, rax
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ae_ct_res
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    xor r12d, r12d
.ae_ct_res:
    test r12, r12
    jg .ae_call_hook            ; __cantrace__ is truthy: allow tracing
.ae_suppress_trace:
    inc qword [gs:ThreadState.tracing_depth]
    mov qword [rbp - AE_CTRACE], 1

.ae_call_hook:
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - AE_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    mov rax, [rbp - AE_EV]
    mov [rbp - AE_CALLA], rax
    mov rax, [rbp - AE_ARGS]
    mov [rbp - AE_CALLA + 8], rax

    mov rdi, rbx
    lea rsi, [rbp - AE_CALLA]
    mov edx, 2
    call obj_call_n             ; err: tested below after restoring state

    mov rcx, [rbp - AE_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    cmp qword [rbp - AE_CTRACE], 0
    je .ae_no_untrace
    dec qword [gs:ThreadState.tracing_depth]
.ae_no_untrace:
    test rax, rax
    jz .ae_failed
    DECREF_V rax, rcx
    inc qword [rbp - AE_I]
    jmp .ae_loop

.ae_done_ok:
    xor ebx, ebx
    jmp .ae_cleanup
.ae_failed:
    mov rbx, -1
.ae_cleanup:
    mov r12, [rbp - AE_SNAP]
    xor ecx, ecx
.ae_drop_loop:
    cmp rcx, [rbp - AE_CNT]
    jge .ae_free_snap
    push rcx
    sub rsp, 8
    mov rdi, [r12 + rcx*8]
    call obj_decref
    add rsp, 8
    pop rcx
    inc rcx
    jmp .ae_drop_loop
.ae_free_snap:
    mov rdi, r12
    call ap_free
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.ae_unlock_ok:
    RT_UNLOCK_GATED audit_lock
.ae_fast_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC audit_emit

;; ============================================================================
;; audit_emit_cstr_n(rdi = event_cstr, rsi = vals_ptr, rdx = nvals) -> 0 / -1
;; Fails: -1
;; ============================================================================
AEC_EV    equ 8
AEC_TUP   equ 16
AEC_VALS  equ 24
AEC_N     equ 32
AEC_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
global audit_emit_cstr_n
DEF_FUNC audit_emit_cstr_n, AEC_FRAME
    push rbx
    push r12
    cmp qword [rel audit_hook_count], 0
    je .aecn_ok
    mov [rbp - AEC_VALS], rsi
    mov [rbp - AEC_N], rdx
    call str_from_cstr_heap
    mov [rbp - AEC_EV], rax
    mov rdi, [rbp - AEC_N]
    call tuple_new
    mov [rbp - AEC_TUP], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    mov r12, [rbp - AEC_VALS]
    xor ecx, ecx
.aecn_fill:
    cmp rcx, [rbp - AEC_N]
    jge .aecn_call
    mov rdx, [r12 + rcx*8]
    INCREF_V rdx, r8
    mov [rbx + rcx*8], rdx
    inc rcx
    jmp .aecn_fill
.aecn_call:
    mov rdi, [rbp - AEC_EV]
    mov rsi, [rbp - AEC_TUP]
    call audit_emit             ; err: returned to caller after cleanup
    mov rbx, rax
    mov rdi, [rbp - AEC_TUP]
    call obj_decref
    mov rdi, [rbp - AEC_EV]
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.aecn_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC audit_emit_cstr_n

;; audit_emit_cstr0(rdi = event_cstr) -> 0 / -1
;; Fails: -1
global audit_emit_cstr0
DEF_FUNC audit_emit_cstr0
    cmp qword [rel audit_hook_count], 0
    je .ok0
    xor esi, esi
    xor edx, edx
    call audit_emit_cstr_n      ; err: propagated directly to caller
    leave
    ret
.ok0:
    xor eax, eax
    leave
    ret
END_FUNC audit_emit_cstr0

;; audit_emit_cstr1(rdi = event_cstr, rsi = a0) -> 0 / -1
;; Fails: -1
AE1_A0    equ 8
AE1_FRAME equ 16
global audit_emit_cstr1
DEF_FUNC audit_emit_cstr1, AE1_FRAME
    cmp qword [rel audit_hook_count], 0
    je .ok1
    mov [rbp - AE1_A0], rsi
    lea rsi, [rbp - AE1_A0]
    mov edx, 1
    call audit_emit_cstr_n      ; err: propagated directly to caller
    leave
    ret
.ok1:
    xor eax, eax
    leave
    ret
END_FUNC audit_emit_cstr1

;; audit_emit_cstr2(rdi = event_cstr, rsi = a0, rdx = a1) -> 0 / -1
;; Fails: -1
AE2_A0    equ 16
AE2_A1    equ 8
AE2_FRAME equ 16
global audit_emit_cstr2
DEF_FUNC audit_emit_cstr2, AE2_FRAME
    cmp qword [rel audit_hook_count], 0
    je .ok2
    mov [rbp - AE2_A0], rsi
    mov [rbp - AE2_A1], rdx
    lea rsi, [rbp - AE2_A0]
    mov edx, 2
    call audit_emit_cstr_n      ; err: propagated directly to caller
    leave
    ret
.ok2:
    xor eax, eax
    leave
    ret
END_FUNC audit_emit_cstr2

;; audit_emit_cstr3(rdi = event_cstr, rsi = a0, rdx = a1, rcx = a2) -> 0 / -1
;; Fails: -1
AE3_A0    equ 24
AE3_A1    equ 16
AE3_A2    equ 8
AE3_FRAME equ 32
global audit_emit_cstr3
DEF_FUNC audit_emit_cstr3, AE3_FRAME
    cmp qword [rel audit_hook_count], 0
    je .ok3
    mov [rbp - AE3_A0], rsi
    mov [rbp - AE3_A1], rdx
    mov [rbp - AE3_A2], rcx
    lea rsi, [rbp - AE3_A0]
    mov edx, 3
    call audit_emit_cstr_n      ; err: propagated directly to caller
    leave
    ret
.ok3:
    xor eax, eax
    leave
    ret
END_FUNC audit_emit_cstr3

;; audit_emit_cstr4(rdi = event_cstr, rsi = a0, rdx = a1, rcx = a2, r8 = a3) -> 0 / -1
;; Fails: -1
AE4_A0    equ 32
AE4_A1    equ 24
AE4_A2    equ 16
AE4_A3    equ 8
AE4_FRAME equ 32
global audit_emit_cstr4
DEF_FUNC audit_emit_cstr4, AE4_FRAME
    cmp qword [rel audit_hook_count], 0
    je .ok4
    mov [rbp - AE4_A0], rsi
    mov [rbp - AE4_A1], rdx
    mov [rbp - AE4_A2], rcx
    mov [rbp - AE4_A3], r8
    lea rsi, [rbp - AE4_A0]
    mov edx, 4
    call audit_emit_cstr_n      ; err: propagated directly to caller
    leave
    ret
.ok4:
    xor eax, eax
    leave
    ret
END_FUNC audit_emit_cstr4

;; ============================================================================
;; audit_posix_path_val(rdi = raw_val, rsi = owned_from_posix_path_arg)
;;   -> rax = Value (borrowed)
;; Returns owned_from_posix_path_arg when raw_val was a PathLike (not str/bytes),
;; otherwise raw_val, matching CPython's path->object after path_converter.
;; ============================================================================
global audit_posix_path_val
DEF_FUNC audit_posix_path_val
    test rsi, rsi
    jz .appv_raw
    V_TEST_PTR rdi, rax
    ja .appv_raw
    mov rcx, [rdi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS | TYPE_FLAG_BYTES_SUBCLASS
    jnz .appv_raw
    mov rax, rsi
    leave
    ret
.appv_raw:
    mov rax, rdi
    leave
    ret
END_FUNC audit_posix_path_val

;; ============================================================================
;; audit_emit_typed(rdi = event_cstr, rsi = desc, rdx = a0, rcx = a1,
;;                  r8 = a2, r9 = a3) -> 0 / -1
;; Fails: -1
;; ============================================================================
AET_EV    equ 8
AET_DESC  equ 16
AET_N     equ 24
AET_I     equ 32
AET_RAW   equ 64                ; 4 raw args at -64, -56, -48, -40
AET_VALS  equ 96                ; 4 converted Values at -96, -88, -80, -72
AET_FRAME equ 96                ; + 2 pushes = 112, 16-aligned
global audit_emit_typed
DEF_FUNC audit_emit_typed, AET_FRAME
    push rbx
    push r12
    cmp qword [rel audit_hook_count], 0
    je .aet_fast_ok

    mov [rbp - AET_EV], rdi
    mov [rbp - AET_DESC], rsi
    mov [rbp - AET_RAW], rdx
    mov [rbp - AET_RAW + 8], rcx
    mov [rbp - AET_RAW + 16], r8
    mov [rbp - AET_RAW + 24], r9
    mov rax, rsi
    shr rax, 8
    and eax, 0xF
    mov [rbp - AET_N], rax

    xor ebx, ebx
.aet_conv:
    cmp rbx, [rbp - AET_N]
    jge .aet_emit
    mov [rbp - AET_I], rbx
    mov rcx, rbx
    shl ecx, 1
    mov rax, [rbp - AET_DESC]
    shr rax, cl
    and eax, 3
    lea r12, [rbp - AET_RAW]
    mov rdi, [r12 + rbx*8]
    test eax, eax
    jz .aet_store_val           ; AUDIT_T_OBJ: rdi is already a Value
    cmp eax, AUDIT_T_INT
    je .aet_do_int
    cmp eax, AUDIT_T_DIRFD
    je .aet_do_dirfd
    ; AUDIT_T_BYTES: rdi = NUL-terminated C string
    mov r12, rdi
    call ap_strlen
    mov rbx, rax                ; len
    mov rdi, rax
    call bytes_new
    push rax
    sub rsp, 8
    lea rdi, [rax + PyBytesObject.data]
    mov rsi, r12
    mov rdx, rbx
    call ap_memcpy
    add rsp, 8
    pop rdi                     ; bytes Value
    mov rbx, [rbp - AET_I]
    jmp .aet_store_val
.aet_do_dirfd:
    cmp rdi, -100               ; AT_FDCWD
    jne .aet_do_int
    mov rdi, -1
.aet_do_int:
    call val_from_i64
    mov rdi, rax
    mov rbx, [rbp - AET_I]
.aet_store_val:
    lea r12, [rbp - AET_VALS]
    mov [r12 + rbx*8], rdi
    inc rbx
    jmp .aet_conv

.aet_emit:
    mov rdi, [rbp - AET_EV]
    lea rsi, [rbp - AET_VALS]
    mov rdx, [rbp - AET_N]
    call audit_emit_cstr_n      ; err: returned to caller after releasing temp values
    mov r12, rax

    ; Decref any non-AUDIT_T_OBJ temporary Values.
    xor ebx, ebx
.aet_drop:
    cmp rbx, [rbp - AET_N]
    jge .aet_ret
    mov rcx, rbx
    shl ecx, 1
    mov rax, [rbp - AET_DESC]
    shr rax, cl
    and eax, 3
    test eax, eax
    jz .aet_drop_next
    lea rcx, [rbp - AET_VALS]
    mov rax, [rcx + rbx*8]
    DECREF_V rax, rdx
.aet_drop_next:
    inc rbx
    jmp .aet_drop
.aet_ret:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.aet_fast_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC audit_emit_typed

;; ============================================================================
;; sys_audit_fn(rdi = args, rsi = nargs) -> None or 0
;; sys.audit(event, *args)
;; Fails: 0
;; ============================================================================
SAF_ARGS  equ 8
SAF_N     equ 16
SAF_TUP   equ 24
SAF_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
global sys_audit_fn
DEF_FUNC sys_audit_fn, SAF_FRAME
    NO_KEYWORDS_RET "audit() takes no keyword arguments", .saf_fail
    cmp rsi, 1
    jl .saf_arity
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .saf_type
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .saf_type
    cmp qword [rel audit_hook_count], 0
    je .saf_ret_none

    mov [rbp - SAF_ARGS], rdi
    mov [rbp - SAF_N], rsi
    lea rdi, [rsi - 1]
    call tuple_new
    mov [rbp - SAF_TUP], rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rbp - SAF_ARGS]
    mov r10, [rbp - SAF_N]
    dec r10
    xor ecx, ecx
.saf_fill:
    cmp rcx, r10
    jge .saf_emit
    mov rdx, [r9 + rcx*8 + 8]
    INCREF_V rdx, r11
    mov [r8 + rcx*8], rdx
    inc rcx
    jmp .saf_fill
.saf_emit:
    mov rdi, [r9]               ; event str
    mov rsi, [rbp - SAF_TUP]
    call audit_emit             ; err: tested below after decref
    mov r8, rax
    mov rdi, [rbp - SAF_TUP]
    push r8
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop r8
    test r8, r8
    js .saf_fail
.saf_ret_none:
    RET_NONE
    leave
    ret
.saf_arity:
    SET_EXC exc_TypeError_type, "audit() missing required argument 'event' (pos 1)"
    jmp .saf_fail
.saf_type:
    SET_EXC exc_TypeError_type, "audit() argument 'event' must be str"
.saf_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_audit_fn

;; ============================================================================
;; sys_addaudithook_fn(rdi = args, rsi = nargs) -> None or 0
;; sys.addaudithook(hook)
;; Fails: 0
;; ============================================================================
SAA_HOOK  equ 8
SAA_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global sys_addaudithook_fn
DEF_FUNC sys_addaudithook_fn, SAA_FRAME
    NO_KEYWORDS_RET "addaudithook() takes no keyword arguments", .saa_fail
    cmp rsi, 1
    jne .saa_arity
    V_TEST_INT_M [rdi], r11
    jae .saa_not_call
    V_TEST_PTR_M [rdi], r11
    ja .saa_not_call
    mov rax, [rdi]
    mov rcx, [rax + PyObject.ob_type]
    cmp qword [rcx + PyTypeObject.tp_call], 0
    je .saa_not_call
    mov [rbp - SAA_HOOK], rax

    ; Fire sys.addaudithook first.
    ; If a hook raises Exception -> swallow & do not add.
    ; If a hook raises BaseException (non-Exception) -> propagate & do not add.
    CSTRING rdi, "sys.addaudithook"
    call audit_emit_cstr0       ; err: handled per PEP 578 immediately below
    test rax, rax
    jns .saa_append
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .saa_ret_none
    lea rsi, [rel exc_Exception_type]
    call exc_isinstance         ; err: static exception type never raises
    test eax, eax
    jz .saa_fail                ; BaseException (not Exception): propagate
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .saa_ret_none

.saa_append:
    RT_LOCK_GATED audit_lock
    mov rcx, [rel audit_hook_count]
    cmp rcx, [rel audit_hook_cap]
    jb .saa_store
    mov rdx, [rel audit_hook_cap]
    test rdx, rdx
    jnz .saa_grow
    mov edx, 8
    jmp .saa_alloc
.saa_grow:
    shl rdx, 1
.saa_alloc:
    mov [rel audit_hook_cap], rdx
    mov rdi, [rel audit_hooks]
    mov rsi, rdx
    shl rsi, 3
    call ap_realloc
    mov [rel audit_hooks], rax
.saa_store:
    mov rax, [rel audit_hooks]
    mov rcx, [rel audit_hook_count]
    mov rdx, [rbp - SAA_HOOK]
    INCREF_V rdx, r8
    mov [rax + rcx*8], rdx
    inc qword [rel audit_hook_count]
    RT_UNLOCK_GATED audit_lock

.saa_ret_none:
    RET_NONE
    leave
    ret
.saa_arity:
    SET_EXC exc_TypeError_type, "addaudithook() takes exactly one argument"
    jmp .saa_fail
.saa_not_call:
    SET_EXC exc_TypeError_type, "argument must be callable"
.saa_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_addaudithook_fn

;; ============================================================================
;; sys_emit_warning(rdi = msg_cstr, rsi = category_type) -> rax = 0 ok, -1 err
;; Imports warnings and calls warnings.warn(msg, category, stacklevel=1).
;; Fails: -1
;; ============================================================================
SEW_MSG   equ 8
SEW_CAT   equ 16
SEW_MOD   equ 24
SEW_FN    equ 32
SEW_KW    equ 40
SEW_ARGS  equ 64                ; 3 qwords at -64, -56, -48
SEW_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
global sys_emit_warning
DEF_FUNC sys_emit_warning, SEW_FRAME
    mov [rbp - SEW_MSG], rdi
    mov [rbp - SEW_CAT], rsi
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - SEW_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    CSTRING rdi, "warnings"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call import_module          ; err: tested below
    mov [rbp - SEW_MOD], rax
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, [rbp - SEW_MOD]
    test rdi, rdi
    jz .sew_err

    CSTRING rdi, "warn"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - SEW_MOD]
    mov rsi, rax
    call obj_getattr_opt        ; err: tested below
    mov [rbp - SEW_FN], rax
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, [rbp - SEW_MOD]
    call obj_decref
    mov rdi, [rbp - SEW_FN]
    test rdi, rdi
    jz .sew_err

    mov rdi, [rbp - SEW_MSG]
    call str_from_cstr_heap
    mov [rbp - SEW_ARGS], rax
    mov rax, [rbp - SEW_CAT]
    mov [rbp - SEW_ARGS + 8], rax
    mov rax, V_INT(1)
    mov [rbp - SEW_ARGS + 16], rax

    mov rdi, [rbp - SEW_FN]
    lea rsi, [rbp - SEW_ARGS]
    mov edx, 3
    call obj_call_n             ; err: tested below after cleanup
    push rax
    sub rsp, 8
    mov rdi, [rbp - SEW_ARGS]
    call obj_decref
    mov rdi, [rbp - SEW_FN]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    mov rcx, [rbp - SEW_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    test rax, rax
    jz .sew_fail
    DECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.sew_err:
    mov rcx, [rbp - SEW_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
.sew_fail:
    mov rax, -1
    leave
    ret
END_FUNC sys_emit_warning

;; ============================================================================
;; bytes_warning_emit(rdi = msg_cstr) -> rax = 0 ok, -1 error (BytesWarning raised)
;; Fast path: 0 when -b / -bb is not set.
;; Fails: -1
;; ============================================================================
global bytes_warning_emit
DEF_FUNC bytes_warning_emit
    cmp byte [rel main_sysflags + SF_BYTES_WARNING], 0
    je .bwe_ok
    lea rsi, [rel exc_BytesWarning_type]
    call sys_emit_warning       ; err: propagated directly to caller
    leave
    ret
.bwe_ok:
    xor eax, eax
    leave
    ret
END_FUNC bytes_warning_emit

;; ============================================================================
;; sys_breakpointhook_v2(rdi = args, rsi = nargs) -> result Value or 0
;; Implements CPython's $PYTHONBREAKPOINT handling and forwards *args, **kwargs.
;; Fails: 0
;; ============================================================================
SBH_ARGS  equ 8
SBH_N     equ 16
SBH_KW    equ 24
SBH_COPY  equ 32                ; strdup of PYTHONBREAKPOINT
SBH_MOD   equ 40
SBH_ATTR  equ 48                ; C string ptr inside SBH_COPY
SBH_MOBJ  equ 56
SBH_HOOK  equ 64
SBH_WARN  equ 320               ; 256-byte warning msg buffer
SBH_FRAME equ 320               ; + 2 pushes = 336, 16-aligned
global sys_breakpointhook_v2
DEF_FUNC sys_breakpointhook_v2, SBH_FRAME
    push rbx
    push r12
    mov [rbp - SBH_ARGS], rdi
    mov [rbp - SBH_N], rsi
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - SBH_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov qword [rbp - SBH_COPY], 0

    ; Respect -E / -I (Py_GETENV)
    xor eax, eax
    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .sbh_default
    CSTRING rdi, "PYTHONBREAKPOINT"
    call getenv
    test rax, rax
    jz .sbh_default
    cmp byte [rax], 0
    je .sbh_default
    ; "0" -> explicit no-op
    cmp byte [rax], '0'
    jne .sbh_have_env
    cmp byte [rax + 1], 0
    je .sbh_ret_none
    jmp .sbh_have_env
.sbh_default:
    CSTRING rax, "pdb.set_trace"
.sbh_have_env:
    ; Copy env string because import may invalidate getenv() buffer
    mov rbx, rax
    mov rdi, rax
    call ap_strlen
    mov r12, rax
    lea rdi, [rax + 1]
    call ap_malloc
    mov [rbp - SBH_COPY], rax
    mov rdi, rax
    mov rsi, rbx
    lea rdx, [r12 + 1]
    call ap_memcpy

    ; Find last '.' in [rbp - SBH_COPY]
    mov rbx, [rbp - SBH_COPY]
    xor r12d, r12d              ; last_dot ptr (0 if none)
    mov rcx, rbx
.sbh_scan:
    movzx eax, byte [rcx]
    test al, al
    jz .sbh_scan_done
    cmp al, '.'
    jne .sbh_scan_next
    mov r12, rcx
.sbh_scan_next:
    inc rcx
    jmp .sbh_scan
.sbh_scan_done:
    test r12, r12
    jnz .sbh_has_dot
    ; No dot -> builtins.<envar>
    CSTRING rdi, "builtins"
    call str_from_cstr_heap
    mov [rbp - SBH_MOD], rax
    mov [rbp - SBH_ATTR], rbx
    jmp .sbh_do_import
.sbh_has_dot:
    cmp r12, rbx
    je .sbh_warn                ; leading dot is invalid
    cmp byte [r12 + 1], 0
    je .sbh_warn                ; trailing dot is invalid
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    call str_new_heap
    mov [rbp - SBH_MOD], rax
    lea rax, [r12 + 1]
    mov [rbp - SBH_ATTR], rax

.sbh_do_import:
    ; Import [rbp - SBH_MOD]; if dotted, look up the leaf module in sys.modules
    ; (like CPython's PyImport_Import).
    mov rdi, [rbp - SBH_MOD]
    xor esi, esi
    xor edx, edx
    call import_module          ; err: checked below
    mov [rbp - SBH_MOBJ], rax
    test rax, rax
    jz .sbh_import_err_drop
    extern sys_modules_dict
    extern dict_get_str
    mov rdi, [rel sys_modules_dict]
    mov rsi, [rbp - SBH_MOD]
    call dict_get_str           ; err: str key on sys.modules
    test rax, rax
    jz .sbh_keep_mod
    mov rdi, [rbp - SBH_MOBJ]
    mov [rbp - SBH_MOBJ], rax
    call obj_decref
.sbh_keep_mod:
    mov rdi, [rbp - SBH_MOD]
    call obj_decref

    ; Get attr on module
    mov rdi, [rbp - SBH_ATTR]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rbp - SBH_MOBJ]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked below
    mov [rbp - SBH_HOOK], rax
    mov rdi, r12
    call obj_decref
    mov rdi, [rbp - SBH_MOBJ]
    call obj_decref
    mov rax, [rbp - SBH_HOOK]
    test rax, rax
    jz .sbh_attr_err

    ; Free env copy and invoke hook with original *args and **kwargs!
    mov rdi, [rbp - SBH_COPY]
    call ap_free
    mov qword [rbp - SBH_COPY], 0

    mov rax, [rbp - SBH_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, [rbp - SBH_HOOK]
    mov rsi, [rbp - SBH_ARGS]
    mov rdx, [rbp - SBH_N]
    call obj_call_n             ; err: returned to caller after hook decref
    mov rbx, rax
    mov rdi, [rbp - SBH_HOOK]
    DECREF_V rdi, rcx
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.sbh_import_err_drop:
    mov rdi, [rbp - SBH_MOD]
    call obj_decref
.sbh_import_err:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .sbh_warn
    lea rsi, [rel exc_ImportError_type]
    call exc_isinstance         ; err: static exception type never raises
    test eax, eax
    jnz .sbh_clear_warn
    jmp .sbh_prop_err
.sbh_attr_err:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .sbh_warn
    lea rsi, [rel exc_AttributeError_type]
    call exc_isinstance         ; err: static exception type never raises
    test eax, eax
    jnz .sbh_clear_warn
    jmp .sbh_prop_err
.sbh_clear_warn:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.sbh_warn:
    ; Emit RuntimeWarning("Ignoring unimportable $PYTHONBREAKPOINT: \"...\"")
    extern snprintf
    lea rdi, [rbp - SBH_WARN]
    mov esi, 250
    CSTRING rdx, 'Ignoring unimportable $PYTHONBREAKPOINT: "%s"'
    mov rcx, [rbp - SBH_COPY]
    xor eax, eax
    call snprintf
    lea rdi, [rbp - SBH_WARN]
    lea rsi, [rel exc_RuntimeWarning_type]
    call sys_emit_warning       ; err: tested below
    mov rbx, rax
    mov rdi, [rbp - SBH_COPY]
    test rdi, rdi
    jz .sbh_warn_chk
    call ap_free
.sbh_warn_chk:
    test rbx, rbx
    js .sbh_fail_ret
.sbh_ret_none:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.sbh_prop_err:
    mov rdi, [rbp - SBH_COPY]
    test rdi, rdi
    jz .sbh_fail_ret
    call ap_free
.sbh_fail_ret:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC sys_breakpointhook_v2

;; ============================================================================
;; sys_stdlib_module_names_build() -> rax = frozenset of CPython 3.12 stdlib names
;; ============================================================================
SSN_SET   equ 8
SSN_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
global sys_stdlib_module_names_build
DEF_FUNC sys_stdlib_module_names_build, SSN_FRAME
    push rbx
    push r12
    lea rdi, [rel frozenset_type]
    call set_new_of_type
    mov [rbp - SSN_SET], rax
    mov rdi, rax
    mov rsi, [rel stdlib_module_names_count]
    call set_reserve
    lea rbx, [rel stdlib_module_names_table]
.ssn_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .ssn_done
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rbp - SSN_SET]
    mov rsi, rax
    call set_add                ; err: str key into fresh frozenset cannot fail
    mov rdi, r12
    call obj_decref
    add rbx, 8
    jmp .ssn_loop
.ssn_done:
    mov rax, [rbp - SSN_SET]
    pop r12
    pop rbx
    leave
    ret
END_FUNC sys_stdlib_module_names_build

;; ============================================================================
;; sys_current_exceptions_fn(rdi = args, rsi = nargs) -> dict {tid: exc_or_None}
;; Snapshots (ts_ident, owned handled_exception) for all live threads under a
;; stop-the-world pause so neither tstate_list_head nor any worker's
;; handled_exception can be freed or replaced during traversal.
;; Fails: 0
;; ============================================================================
SCE_DICT  equ 8
SCE_KEY   equ 16
SCE_BUF   equ 24                ; raw ap_malloc buffer of (ident, owned exc) pairs
SCE_CNT   equ 32
SCE_IDX   equ 40
SCE_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
global sys_current_exceptions_fn
DEF_FUNC sys_current_exceptions_fn, SCE_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "_current_exceptions() takes no keyword arguments", .sce_fail
    test rsi, rsi
    jnz .sce_arity

    CSTRING rdi, "sys._current_exceptions"
    call audit_emit_cstr0
    ERR_M1 .sce_fail

    ; Pause all worker threads while snapshotting thread list + handled exceptions.
    extern stw_stop_world
    call stw_stop_world

    ; Count live ThreadStates.
    xor ecx, ecx
    mov rbx, [rel tstate_list_head]
.sce_cnt_loop:
    test rbx, rbx
    jz .sce_cnt_done
    inc rcx
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .sce_cnt_loop
.sce_cnt_done:
    mov [rbp - SCE_CNT], rcx
    mov qword [rbp - SCE_BUF], 0
    test rcx, rcx
    jz .sce_resume

    mov rdi, rcx
    shl rdi, 4                  ; 16 bytes per (ident, exc) entry
    call ap_malloc
    mov [rbp - SCE_BUF], rax
    mov r12, rax
    xor ecx, ecx
    mov rbx, [rel tstate_list_head]
.sce_snap_loop:
    test rbx, rbx
    jz .sce_resume
    cmp rcx, [rbp - SCE_CNT]
    jae .sce_resume
    mov rax, [rbx + ThreadState.ts_ident]
    mov [r12], rax
    mov rdi, [rbx + ThreadState.handled_exception]
    test rdi, rdi
    jnz .sce_have_exc
    LOAD_NONE rdi
.sce_have_exc:
    mov [r12 + 8], rdi
    push rcx
    sub rsp, 8
    call obj_incref
    add rsp, 8
    pop rcx
    add r12, 16
    inc rcx
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .sce_snap_loop

.sce_resume:
    extern stw_start_world
    call stw_start_world

    call dict_new
    test rax, rax
    jz .sce_drop_buf_fail
    mov [rbp - SCE_DICT], rax
    mov qword [rbp - SCE_IDX], 0
.sce_build_loop:
    mov rax, [rbp - SCE_IDX]
    cmp rax, [rbp - SCE_CNT]
    jae .sce_free_buf
    inc qword [rbp - SCE_IDX]
    shl rax, 4
    add rax, [rbp - SCE_BUF]
    mov r12, rax                ; entry ptr
    mov rdi, [r12]              ; ts_ident
    call val_from_i64
    mov [rbp - SCE_KEY], rax
    mov rdi, [rbp - SCE_DICT]
    mov rsi, [rbp - SCE_KEY]
    mov rdx, [r12 + 8]          ; owned exc_or_None
    call dict_set_str
    mov rax, [rbp - SCE_KEY]
    DECREF_V rax, rcx
    mov rdi, [r12 + 8]
    call obj_decref
    jmp .sce_build_loop

.sce_free_buf:
    mov rdi, [rbp - SCE_BUF]
    test rdi, rdi
    jz .sce_done
    call ap_free
.sce_done:
    mov rax, [rbp - SCE_DICT]
    pop r12
    pop rbx
    leave
    ret
.sce_drop_buf_fail:
    mov r12, [rbp - SCE_BUF]
    test r12, r12
    jz .sce_fail
    xor ebx, ebx
.sce_df_loop:
    cmp rbx, [rbp - SCE_CNT]
    jae .sce_df_free
    mov rdi, [r12 + 8]
    call obj_decref
    add r12, 16
    inc rbx
    jmp .sce_df_loop
.sce_df_free:
    mov rdi, [rbp - SCE_BUF]
    call ap_free
    jmp .sce_fail
.sce_arity:
    SET_EXC exc_TypeError_type, "_current_exceptions() takes no arguments"
.sce_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC sys_current_exceptions_fn
