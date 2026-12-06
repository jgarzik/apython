; opcodes/stack_s1.asm - State-1 opcode handlers (TOS cached in r14)
;
; Two-state operand stack caching (Ertl):
;   State 0 (opcode_table):    full value stack in memory at [stack_base .. r13)
;   State 1 (opcode_table_s1): TOS held live in r14; deeper slots in [stack_base .. r13)
;
; Invariant: any path that calls out, raises, runs CHECK_EVAL_SIGNALS, deopts,
; or executes a cold refcount-zero dealloc while r14 holds an unspilled live
; Value MUST materialize r14 onto [r13] first (`VPUSH r14`) and enter State 0.
; That keeps GC root scanning, exception unwinding, tracebacks, sys.settrace,
; and faulthandler completely unchanged on canonical State-0 stacks.
;
; Register convention (callee-saved, preserved across handlers):
;   rbx = bytecode instruction pointer (current position in co_code[])
;   r12 = current frame pointer (PyFrame*)
;   r13 = value stack pointer below cached TOS (Value[])
;   r14 = cached TOS Value (owned reference)
;   r15 = current ThreadState* (pinned across eval loop; enforced by lint.py)
;
; co_names / co_consts are read from ThreadState through r15 (LOAD_CO_NAMES /
; [r15 + ThreadState.eval_co_consts]); use *_VM refcount macros in handlers.
; ecx = opcode argument on entry (set by DISPATCH_S1)
; rbx has already been advanced past the 2-byte instruction word.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern opcode_dispatch_table
extern opcode_dispatch_table_s1
extern eval_return
extern bool_true
extern bool_false
extern none_singleton
extern op_load_fast_check
extern op_pop_jump_if_false
extern op_pop_jump_if_true
extern op_unary_negative
extern op_unary_not
extern op_unary_invert
extern op_load_global

section .text

;; ============================================================================
;; op_cache_s1 (0) / op_nop_s1 (9) -> DISPATCH_S1 (preserves r14 = TOS)
;; ============================================================================
DEF_FUNC_BARE op_cache_s1
    DISPATCH_S1
END_FUNC op_cache_s1

;; ============================================================================
;; op_nop_s1 (9) -> DISPATCH_S1 (preserves r14 = TOS)
;; ============================================================================
DEF_FUNC_BARE op_nop_s1
    DISPATCH_S1
END_FUNC op_nop_s1

;; ============================================================================
;; op_pop_top_s1 (1) -> DISPATCH (drops cached TOS in r14; S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_pop_top_s1
    DECREF_V_LEAF r14, rdx
    DISPATCH
END_FUNC op_pop_top_s1

;; ============================================================================
;; op_return_value_s1 (83) -> eval_return (returns cached TOS in r14)
;; ============================================================================
DEF_FUNC_BARE op_return_value_s1
    mov rax, r14
    mov qword [r12 + PyFrame.instr_ptr], 0
    jmp eval_return
END_FUNC op_return_value_s1

;; ============================================================================
;; op_load_const_s1 (100) -> DISPATCH_S1 (spills r14, loads const into r14)
;; ============================================================================
DEF_FUNC_BARE op_load_const_s1
    VPUSH r14
    mov r14, [r15 + ThreadState.eval_co_consts]
    mov r14, [r14 + rcx * 8]
    INCREF_V_VM r14, rdx
    DISPATCH_S1
END_FUNC op_load_const_s1

;; ============================================================================
;; op_load_fast_s1 (124) -> DISPATCH_S1 (spills r14, loads local into r14)
;; ============================================================================
DEF_FUNC_BARE op_load_fast_s1
    VPUSH r14
    mov r14, [r12 + PyFrame.localsplus + rcx * 8]
    INCREF_V_VM r14, rdx
    DISPATCH_S1
END_FUNC op_load_fast_s1

;; ============================================================================
;; op_load_fast_check_s1 (127) -> DISPATCH_S1 (checks bound, loads into r14)
;; ============================================================================
DEF_FUNC_BARE op_load_fast_check_s1
    mov rax, [r12 + PyFrame.localsplus + rcx * 8]
    test rax, rax
    jz .lfc_s1_unbound
    VPUSH r14
    mov r14, rax
    INCREF_V_VM r14, rdx
    DISPATCH_S1
.lfc_s1_unbound:
    VPUSH r14
    jmp op_load_fast_check
END_FUNC op_load_fast_check_s1

;; ============================================================================
;; op_store_fast_s1 (125) -> DISPATCH (stores r14 into local; S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_store_fast_s1
    mov rdi, [r12 + PyFrame.localsplus + rcx * 8]
    mov [r12 + PyFrame.localsplus + rcx * 8], r14
    DECREF_V_LEAF rdi, r9
    DISPATCH
END_FUNC op_store_fast_s1

;; ============================================================================
;; op_load_fast_load_fast_s1 (214) -> DISPATCH_S1 (spills r14 + first, 2nd -> r14)
;; ============================================================================
DEF_FUNC_BARE op_load_fast_load_fast_s1
    mov rax, [r12 + PyFrame.localsplus + rcx * 8]
    movzx edx, byte [rbx + 1]
    mov [r13], r14
    mov r14, [r12 + PyFrame.localsplus + rdx * 8]
    INCREF_V_VM rax, r8
    INCREF_V_VM r14, r8
    mov [r13 + 8], rax
    add r13, 16
    add rbx, 2
    DISPATCH_S1
END_FUNC op_load_fast_load_fast_s1

;; ============================================================================
;; op_load_fast_load_const_s1 (216) -> DISPATCH_S1 (spills r14 + local, const -> r14)
;; ============================================================================
DEF_FUNC_BARE op_load_fast_load_const_s1
    mov rax, [r12 + PyFrame.localsplus + rcx * 8]
    movzx edx, byte [rbx + 1]
    mov [r13], r14
    mov r14, [r15 + ThreadState.eval_co_consts]
    mov r14, [r14 + rdx * 8]
    INCREF_V_VM rax, r8
    INCREF_V_VM r14, r8
    mov [r13 + 8], rax
    add r13, 16
    add rbx, 2
    DISPATCH_S1
END_FUNC op_load_fast_load_const_s1

;; ============================================================================
;; op_store_fast_load_fast_s1 (215) -> DISPATCH_S1 (stores r14, loads next -> r14)
;; Zero value-stack memory traffic: r14 -> locals[ecx], locals[next] -> r14.
;; ============================================================================
DEF_FUNC_BARE op_store_fast_load_fast_s1
    mov rdi, [r12 + PyFrame.localsplus + rcx * 8]
    mov [r12 + PyFrame.localsplus + rcx * 8], r14
    ; Stack is in canonical State 0 during DECREF_V_LEAF (r14 already stored).
    DECREF_V_LEAF rdi, r9
    movzx edx, byte [rbx + 1]
    mov r14, [r12 + PyFrame.localsplus + rdx * 8]
    INCREF_V_VM r14, r9
    add rbx, 2
    DISPATCH_S1
END_FUNC op_store_fast_load_fast_s1

;; ============================================================================
;; op_store_fast_jump_backward_s1 (217) -> DISPATCH (stores r14, jumps; S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_store_fast_jump_backward_s1
    mov rdi, [r12 + PyFrame.localsplus + rcx * 8]
    mov [r12 + PyFrame.localsplus + rcx * 8], r14
    DECREF_V_LEAF rdi, r9
    movzx ecx, byte [rbx + 1]
    add rbx, 2
    shl ecx, 1
    sub rbx, rcx
    CHECK_EVAL_SIGNALS
    DISPATCH
END_FUNC op_store_fast_jump_backward_s1

;; ============================================================================
;; op_jump_forward_s1 (110) -> DISPATCH_S1 (preserves r14 = TOS across jump)
;; ============================================================================
DEF_FUNC_BARE op_jump_forward_s1
    lea rbx, [rbx + rcx * 2]
    DISPATCH_S1
END_FUNC op_jump_forward_s1

;; ============================================================================
;; op_pop_jump_if_false_s1 (114) -> DISPATCH (tests r14 directly; S1 -> S0)
;; Fast paths for bool singletons and SmallInts (0 vs non-zero) without touching
;; memory stack; arbitrary objects spill r14 and jump to generic handler.
;; ============================================================================
DEF_FUNC_BARE op_pop_jump_if_false_s1
    lea rax, [rel bool_false]
    cmp r14, rax
    je .pjif_s1_jump
    lea rax, [rel bool_true]
    cmp r14, rax
    je .pjif_s1_stay
    cmp r14, [rel v_int_lo]
    jb .pjif_s1_slow
    mov rax, V_INT(0)
    cmp r14, rax
    je .pjif_s1_jump
.pjif_s1_stay:
    DISPATCH
.pjif_s1_jump:
    lea rbx, [rbx + rcx * 2]
    DISPATCH
.pjif_s1_slow:
    VPUSH r14
    jmp op_pop_jump_if_false
END_FUNC op_pop_jump_if_false_s1

;; ============================================================================
;; op_pop_jump_if_true_s1 (115) -> DISPATCH (tests r14 directly; S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_pop_jump_if_true_s1
    lea rax, [rel bool_true]
    cmp r14, rax
    je .pjit_s1_jump
    lea rax, [rel bool_false]
    cmp r14, rax
    je .pjit_s1_stay
    cmp r14, [rel v_int_lo]
    jb .pjit_s1_slow
    mov rax, V_INT(0)
    cmp r14, rax
    jne .pjit_s1_jump
.pjit_s1_stay:
    DISPATCH
.pjit_s1_jump:
    lea rbx, [rbx + rcx * 2]
    DISPATCH
.pjit_s1_slow:
    VPUSH r14
    jmp op_pop_jump_if_true
END_FUNC op_pop_jump_if_true_s1

;; ============================================================================
;; op_pop_jump_if_none_s1 (129) -> DISPATCH (tests r14 == None; S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_pop_jump_if_none_s1
    lea rax, [rel none_singleton]
    cmp r14, rax
    je .pjin_s1_jump
    DECREF_V_LEAF r14, rdx
    DISPATCH
.pjin_s1_jump:
    lea rbx, [rbx + rcx * 2]
    DISPATCH
END_FUNC op_pop_jump_if_none_s1

;; ============================================================================
;; op_pop_jump_if_not_none_s1 (128) -> DISPATCH (tests r14 != None; S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_pop_jump_if_not_none_s1
    lea rax, [rel none_singleton]
    cmp r14, rax
    je .pjinn_s1_stay
    mov rdi, r14
    push rcx
    sub rsp, 8
    DECREF_V_LEAF rdi, rdx
    add rsp, 8
    pop rcx
    lea rbx, [rbx + rcx * 2]
    DISPATCH
.pjinn_s1_stay:
    DISPATCH
END_FUNC op_pop_jump_if_not_none_s1

;; ============================================================================
;; op_copy_s1 (120) -> DISPATCH_S1 (fast path for COPY 1 = duplicate r14)
;; ============================================================================
DEF_FUNC_BARE op_copy_s1
    cmp ecx, 1
    jne .copy_s1_generic
    VPUSH r14
    INCREF_V_VM r14, rdx
    DISPATCH_S1
.copy_s1_generic:
    VPUSH r14
    jmp op_copy
END_FUNC op_copy_s1

;; ============================================================================
;; op_swap_s1 (99) -> DISPATCH_S1 (fast path for SWAP 2 = swap r14 and [r13-8])
;; ============================================================================
DEF_FUNC_BARE op_swap_s1
    cmp ecx, 2
    jne .swap_s1_generic
    mov rax, [r13 - 8]
    mov [r13 - 8], r14
    mov r14, rax
    DISPATCH_S1
.swap_s1_generic:
    VPUSH r14
    jmp op_swap
END_FUNC op_swap_s1

;; ============================================================================
;; op_unary_negative_s1 (11) -> DISPATCH_S1 (in-place negate on r14)
;; ============================================================================
DEF_FUNC_BARE op_unary_negative_s1
    cmp r14, [rel v_int_lo]
    ja .uneg_s1_int
    V_IS_FLOAT r14, rax
    jb .uneg_s1_float
    VPUSH r14
    jmp op_unary_negative
.uneg_s1_int:
    mov rax, [rel v_int_lo]
    sub rax, r14
    mov r14, rax
    DISPATCH_S1
.uneg_s1_float:
    V_TO_F64 r14
    btc r14, 63
    V_FROM_F64 r14, rdx
    DISPATCH_S1
END_FUNC op_unary_negative_s1

;; ============================================================================
;; op_unary_not_s1 (12) -> DISPATCH_S1 (in-place logical not on r14)
;; ============================================================================
DEF_FUNC_BARE op_unary_not_s1
    lea rax, [rel bool_true]
    cmp r14, rax
    je .unot_s1_false
    lea rax, [rel bool_false]
    cmp r14, rax
    je .unot_s1_true
    cmp r14, [rel v_int_lo]
    jb .unot_s1_slow
    mov rax, V_INT(0)
    cmp r14, rax
    je .unot_s1_true
.unot_s1_false:
    lea r14, [rel bool_false]
    DISPATCH_S1
.unot_s1_true:
    lea r14, [rel bool_true]
    DISPATCH_S1
.unot_s1_slow:
    VPUSH r14
    jmp op_unary_not
END_FUNC op_unary_not_s1

;; ============================================================================
;; op_unary_invert_s1 (15) -> DISPATCH_S1 (in-place ~ on SmallInt in r14)
;; ============================================================================
DEF_FUNC_BARE op_unary_invert_s1
    cmp r14, [rel v_int_lo]
    jb .uinv_s1_slow
    xor r14, [rel v_int_invert_mask]
    DISPATCH_S1
.uinv_s1_slow:
    VPUSH r14
    jmp op_unary_invert
END_FUNC op_unary_invert_s1

;; ============================================================================
;; op_load_global_module_s1 (112) -> DISPATCH_S1 (spills r14, loads global -> r14)
;; ============================================================================
DEF_FUNC_BARE op_load_global_module_s1
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .lgm_s1_deopt_mt
%else
    jne .lgm_s1_mt
%endif
    mov rdi, [r12 + PyFrame.globals]
    extern dict_type
    lea rsi, [rel dict_type]
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgm_s1_deopt
    movzx eax, word [rbx + 2]
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae .lgm_s1_deopt
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax
    mov edx, ecx
    shr edx, 1
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx * 8]
    cmp [rdi + DictEntry.key], rsi
    jne .lgm_s1_deopt
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz .lgm_s1_deopt

    VPUSH r14
    test ecx, 1
    jz .lgm_s1_no_null
    VPUSH_NULL
.lgm_s1_no_null:
    mov r14, rax
    INCREF_V_VM r14, rdx
    add rbx, 8
    DISPATCH_S1

%ifndef NO_THREADED_IC
.lgm_s1_mt:
    IC_READ_LOCK_VM
    mov rdi, [r12 + PyFrame.globals]
    lea rsi, [rel dict_type]
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgm_s1_mt_deopt
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .lgm_s1_mt_deopt
%ifdef HELGRIND
    HG_HAPPENS_AFTER rdi
    lea rax, [rdi + PyDictObject.dk_nentries]
    HG_DISABLE_CHECKING rax, 16
%endif
    movzx eax, word [rbx + 2]
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae .lgm_s1_mt_deopt
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax
    mov edx, ecx
    shr edx, 1
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx * 8]
    cmp [rdi + DictEntry.key], rsi
    jne .lgm_s1_mt_deopt
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz .lgm_s1_mt_deopt
    INCREF_V_VM rax, rdx
    IC_READ_UNLOCK_VM
    VPUSH r14
    test ecx, 1
    jz .lgm_s1_mt_no_null
    VPUSH_NULL
.lgm_s1_mt_no_null:
    mov r14, rax
    add rbx, 8
    DISPATCH_S1
.lgm_s1_mt_deopt:
    IC_READ_UNLOCK_VM
    jmp .lgm_s1_deopt_mt
%endif

.lgm_s1_deopt:
    mov word [rbx], 0
.lgm_s1_deopt_mt:
    VPUSH r14
    mov byte [rbx - 2], 116
    jmp op_load_global
END_FUNC op_load_global_module_s1

;; ============================================================================
;; op_load_global_builtin_s1 (111) -> DISPATCH_S1 (spills r14, loads builtin -> r14)
;; ============================================================================
DEF_FUNC_BARE op_load_global_builtin_s1
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .lgb_s1_deopt_mt
%else
    jne .lgb_s1_mt
%endif
    mov rdi, [r12 + PyFrame.globals]
    lea rsi, [rel dict_type]
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgb_s1_deopt
    mov rax, [rdi + PyDictObject.dk_version]
    cmp eax, dword [rbx + 4]
    jne .lgb_s1_deopt
    shr rax, 32
    or ax, 0x8000
    cmp ax, word [rbx]
    jne .lgb_s1_deopt

    mov rdi, [r12 + PyFrame.builtins]
    V_TEST_PTR rdi, rax
    ja .lgb_s1_deopt
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgb_s1_deopt
    movzx eax, word [rbx + 2]
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae .lgb_s1_deopt
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax
    mov edx, ecx
    shr edx, 1
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx * 8]
    cmp [rdi + DictEntry.key], rsi
    jne .lgb_s1_deopt
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz .lgb_s1_deopt

    VPUSH r14
    test ecx, 1
    jz .lgb_s1_no_null
    VPUSH_NULL
.lgb_s1_no_null:
    mov r14, rax
    INCREF_V_VM r14, rdx
    add rbx, 8
    DISPATCH_S1

%ifndef NO_THREADED_IC
.lgb_s1_mt:
    IC_READ_LOCK_VM
    mov rdi, [r12 + PyFrame.globals]
    lea rsi, [rel dict_type]
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgb_s1_mt_deopt
    mov rax, [rdi + PyDictObject.dk_version]
    cmp eax, dword [rbx + 4]
    jne .lgb_s1_mt_deopt
    shr rax, 32
    or ax, 0x8000
    cmp ax, word [rbx]
    jne .lgb_s1_mt_deopt

    mov rdi, [r12 + PyFrame.builtins]
    V_TEST_PTR rdi, rax
    ja .lgb_s1_mt_deopt
    cmp [rdi + PyObject.ob_type], rsi
    jne .lgb_s1_mt_deopt
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .lgb_s1_mt_deopt
%ifdef HELGRIND
    HG_HAPPENS_AFTER rdi
    lea rax, [rdi + PyDictObject.dk_nentries]
    HG_DISABLE_CHECKING rax, 16
%endif
    movzx eax, word [rbx + 2]
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae .lgb_s1_mt_deopt
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax
    mov edx, ecx
    shr edx, 1
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx * 8]
    cmp [rdi + DictEntry.key], rsi
    jne .lgb_s1_mt_deopt
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz .lgb_s1_mt_deopt
    INCREF_V_VM rax, rdx
    IC_READ_UNLOCK_VM
    VPUSH r14
    test ecx, 1
    jz .lgb_s1_mt_no_null
    VPUSH_NULL
.lgb_s1_mt_no_null:
    mov r14, rax
    add rbx, 8
    DISPATCH_S1
.lgb_s1_mt_deopt:
    IC_READ_UNLOCK_VM
    jmp .lgb_s1_deopt_mt
%endif

.lgb_s1_deopt:
    mov word [rbx], 0
.lgb_s1_deopt_mt:
    VPUSH r14
    mov byte [rbx - 2], 116
    jmp op_load_global
END_FUNC op_load_global_builtin_s1

;; ============================================================================
;; Pure stack shuffle opcodes (moved from load.asm along existing seam).
;; ============================================================================

;; op_pop_top(stack: val ->) -> DISPATCH - Pop, discard, DECREF TOS
DEF_FUNC_BARE op_pop_top
    VPOP rax
    DECREF_V_LEAF rax, rdx
    DISPATCH
END_FUNC op_pop_top

;; op_push_null(stack: -> NULL) -> DISPATCH - Push NULL (0) sentinel
DEF_FUNC_BARE op_push_null
    VPUSH_NULL
    DISPATCH
END_FUNC op_push_null

;; op_copy(ecx = pos, stack: -> copy of TOS[pos-1]) -> DISPATCH
DEF_FUNC_BARE op_copy
    mov rax, rcx
    mov rdx, r13
    shl rax, 3
    sub rdx, rax               ; slot i
    mov rax, [rdx]             ; peek the Value at position i
    INCREF_V_VM rax, rsi
    mov [r13], rax
    add r13, 8
    DISPATCH
END_FUNC op_copy

;; op_swap(ecx = pos, stack: swap TOS and TOS[pos-1]) -> DISPATCH
DEF_FUNC_BARE op_swap
    mov rax, rcx
    mov rdx, r13
    shl rax, 3
    sub rdx, rax               ; slot i
    mov r9, [rdx]
    mov r10, [r13 - 8]
    mov [rdx], r10
    mov [r13 - 8], r9
    DISPATCH
END_FUNC op_swap
