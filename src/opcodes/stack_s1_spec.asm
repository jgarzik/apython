; opcodes/stack_s1_spec.asm - State-1 specialized arithmetic, compare, subscript,
; and attribute IC handlers (TOS cached in r14).
;
; Companion to stack_s1.asm.  Every handler enters with r14 = cached TOS and
; [r13 - 8] = TOS1 (or deeper slots).  Any deopt, overflow boxing call, or cold
; refcount-zero dealloc spills r14 onto [r13] first so GC, unwinding, and
; generic handlers always run in canonical State 0.
;
; Register convention (callee-saved, preserved across handlers):
;   rbx = bytecode instruction pointer (current position in co_code[])
;   r12 = current frame pointer (PyFrame*)
;   r13 = value stack pointer below cached TOS (Value[])
;   r14 = cached TOS Value (owned reference)
;   r15 = current ThreadState* (pinned across eval loop; enforced by lint.py)
;
; ecx = opcode argument on entry (set by DISPATCH_S1)
; rbx has already been advanced past the 2-byte instruction word.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern opcode_dispatch_table
extern opcode_dispatch_table_s1
extern int_cmp_result
extern bool_true
extern bool_false
extern list_type
extern tuple_type
extern op_load_attr

section .text

; Check that left=[r13 - 8] (rdx) and right=r14 (rax) are both SmallInts.
%macro INT_PAIR_S1_OR_DEOPT 1
    mov rdx, [r13 - 8]
    mov rax, r14
    mov r8, rdx
    and r8, rax
    cmp r8, [rel v_int_lo]
    jb %1
%endmacro

; Check that left=[r13 - 8] and right=r14 are (float,float), (SmallInt,float),
; or (float,SmallInt), decoding into xmm0 (left) and xmm1 (right) — matching
; FLOAT_PAIR_OR_DEOPT_M so mixed int/float sites never thrash specialize/deopt.
; Leaves r14 untouched on deopt.
%macro FLOAT_PAIR_S1_OR_DEOPT 1
    mov rdi, [r13 - 8]
    mov rsi, r14
    V_IS_FLOAT rdi, rax
    jb %%left_float
    cmp rdi, [rel v_int_lo]
    jb %1
    V_IS_FLOAT rsi, rax
    jae %1
    V_TO_I64 rdi
    cvtsi2sd xmm0, rdi
    V_TO_F64 rsi
    movq xmm1, rsi
    jmp %%ready
%%left_float:
    V_TO_F64 rdi
    movq xmm0, rdi
    V_IS_FLOAT rsi, rax
    jb %%right_float
    cmp rsi, [rel v_int_lo]
    jb %1
    V_TO_I64 rsi
    cvtsi2sd xmm1, rsi
    jmp %%ready
%%right_float:
    V_TO_F64 rsi
    movq xmm1, rsi
%%ready:
%endmacro

;; ============================================================================
;; op_binary_op_add_int_s1 (7) -> DISPATCH_S1 (left=[r13-8], right=r14 -> r14)
;; ============================================================================
DEF_FUNC_BARE op_binary_op_add_int_s1
    INT_PAIR_S1_OR_DEOPT .add_int_s1_deopt
    add rax, rdx
    sub rax, [rel v_int_bias]
    cmp rax, [rel v_int_lo]
    jb .add_int_s1_box
    sub r13, 8
    mov r14, rax
    add rbx, 2
    DISPATCH_S1
.add_int_s1_box:
    VPUSH r14
    PUBLISH_FRAME
    sub rax, [rel v_int_bias]
    mov rdi, rax
    extern val_from_i64
    call val_from_i64
    VREPLACE2 rax
    add rbx, 2
    DISPATCH
.add_int_s1_deopt:
    VPUSH r14
    extern op_binop_add_int_heap
    jmp op_binop_add_int_heap
END_FUNC op_binary_op_add_int_s1

;; ============================================================================
;; op_binary_op_subtract_int_s1 (18) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_subtract_int_s1
    INT_PAIR_S1_OR_DEOPT .sub_int_s1_deopt
    sub rdx, rax
    add rdx, [rel v_int_bias]
    cmp rdx, [rel v_int_lo]
    jb .sub_int_s1_box
    sub r13, 8
    mov r14, rdx
    add rbx, 2
    DISPATCH_S1
.sub_int_s1_box:
    VPUSH r14
    PUBLISH_FRAME rax
    sub rdx, [rel v_int_bias]
    mov rdi, rdx
    extern val_from_i64
    call val_from_i64
    VREPLACE2 rax
    add rbx, 2
    DISPATCH
.sub_int_s1_deopt:
    VPUSH r14
    extern op_binop_sub_int_heap
    jmp op_binop_sub_int_heap
END_FUNC op_binary_op_subtract_int_s1

;; ============================================================================
;; op_binary_op_multiply_int_s1 (14) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_multiply_int_s1
    INT_PAIR_S1_OR_DEOPT .mul_int_s1_deopt
    sub rax, [rel v_int_bias]
    sub rdx, [rel v_int_bias]
    imul rax, rdx
    jo .mul_int_s1_deopt
    V_FROM_I64 rax, rdx, .mul_int_s1_box
    sub r13, 8
    mov r14, rax
    add rbx, 2
    DISPATCH_S1
.mul_int_s1_box:
    VPUSH r14
    PUBLISH_FRAME
    mov rdi, rax
    extern val_from_i64
    call val_from_i64
    VREPLACE2 rax
    add rbx, 2
    DISPATCH
.mul_int_s1_deopt:
    VPUSH r14
    extern op_binop_mul_int_heap
    jmp op_binop_mul_int_heap
END_FUNC op_binary_op_multiply_int_s1

;; ============================================================================
;; op_binary_op_floordiv_int_s1 (201) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_floordiv_int_s1
    INT_PAIR_S1_OR_DEOPT .fdiv_int_s1_deopt
    sub rax, [rel v_int_bias]
    jz .fdiv_int_s1_deopt
    sub rdx, [rel v_int_bias]
    mov rcx, rax
    mov rax, rdx
    cqo
    idiv rcx
    test rdx, rdx
    jz .fdiv_int_s1_exact
    xor rdx, rcx
    jns .fdiv_int_s1_exact
    dec rax
.fdiv_int_s1_exact:
    V_FROM_I64 rax, rdx, .fdiv_int_s1_deopt
    sub r13, 8
    mov r14, rax
    add rbx, 2
    DISPATCH_S1
.fdiv_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_floordiv_int_s1

;; ============================================================================
;; op_binary_op_and_int_s1 (202) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_and_int_s1
    INT_PAIR_S1_OR_DEOPT .and_int_s1_deopt
    mov rcx, [rel v_int_bias]
    sub rax, rcx
    sub rdx, rcx
    and rax, rdx
    add rax, rcx
    sub r13, 8
    mov r14, rax
    add rbx, 2
    DISPATCH_S1
.and_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_and_int_s1

;; ============================================================================
;; op_binary_op_or_int_s1 (203) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_or_int_s1
    INT_PAIR_S1_OR_DEOPT .or_int_s1_deopt
    mov rcx, [rel v_int_bias]
    sub rax, rcx
    sub rdx, rcx
    or rax, rdx
    add rax, rcx
    sub r13, 8
    mov r14, rax
    add rbx, 2
    DISPATCH_S1
.or_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_or_int_s1

;; ============================================================================
;; op_binary_op_xor_int_s1 (204) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_xor_int_s1
    INT_PAIR_S1_OR_DEOPT .xor_int_s1_deopt
    xor rax, rdx
    xor rax, [rel v_int_bias]
    sub r13, 8
    mov r14, rax
    add rbx, 2
    DISPATCH_S1
.xor_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_xor_int_s1

;; ============================================================================
;; op_binary_op_remainder_int_s1 (205) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_remainder_int_s1
    INT_PAIR_S1_OR_DEOPT .mod_int_s1_deopt
    sub rax, [rel v_int_bias]
    jz .mod_int_s1_deopt
    sub rdx, [rel v_int_bias]
    mov rcx, rax
    mov rax, rdx
    cqo
    idiv rcx
    test rdx, rdx
    jz .mod_int_s1_done
    mov rsi, rdx
    xor rsi, rcx
    jns .mod_int_s1_done
    add rdx, rcx
.mod_int_s1_done:
    add rdx, [rel v_int_bias]
    sub r13, 8
    mov r14, rdx
    add rbx, 2
    DISPATCH_S1
.mod_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_remainder_int_s1

;; ============================================================================
;; op_binary_op_lshift_int_s1 (206) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_lshift_int_s1
    INT_PAIR_S1_OR_DEOPT .lsh_int_s1_deopt
    sub rax, [rel v_int_bias]
    cmp rax, V_INT_SHIFT + 1
    jae .lsh_int_s1_deopt
    sub rdx, [rel v_int_bias]
    mov rcx, rax
    mov r8, rdx
    shl rdx, cl
    mov rsi, rdx
    sar rsi, cl
    cmp rsi, r8
    jne .lsh_int_s1_deopt
    V_FROM_I64 rdx, rax, .lsh_int_s1_deopt
    sub r13, 8
    mov r14, rdx
    add rbx, 2
    DISPATCH_S1
.lsh_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_lshift_int_s1

;; ============================================================================
;; op_binary_op_rshift_int_s1 (207) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_rshift_int_s1
    INT_PAIR_S1_OR_DEOPT .rsh_int_s1_deopt
    sub rax, [rel v_int_bias]
    cmp rax, 64
    jae .rsh_int_s1_deopt
    sub rdx, [rel v_int_bias]
    mov rcx, rax
    sar rdx, cl
    add rdx, [rel v_int_bias]
    sub r13, 8
    mov r14, rdx
    add rbx, 2
    DISPATCH_S1
.rsh_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_rshift_int_s1

;; ============================================================================
;; op_binary_op_truediv_int_s1 (209) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_truediv_int_s1
    INT_PAIR_S1_OR_DEOPT .tdiv_int_s1_deopt
    sub rax, [rel v_int_bias]
    jz .tdiv_int_s1_deopt
    sub rdx, [rel v_int_bias]
    cvtsi2sd xmm0, rdx
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    movq r14, xmm0
    V_FROM_F64 r14, rdx
    sub r13, 8
    add rbx, 2
    DISPATCH_S1
.tdiv_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_truediv_int_s1

;; ============================================================================
;; op_binary_op_add_int_store_fast_s1 (219) -> DISPATCH (S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_binary_op_add_int_store_fast_s1
    INT_PAIR_S1_OR_DEOPT .aisf_s1_deopt
    add rax, rdx
    sub rax, [rel v_int_bias]
    cmp rax, [rel v_int_lo]
    jb .aisf_s1_box
    sub r13, 8
    movzx ecx, byte [rbx + 3]
    mov rdi, [r12 + PyFrame.localsplus + rcx * 8]
    mov [r12 + PyFrame.localsplus + rcx * 8], rax
    add rbx, 4
    DECREF_V_LEAF rdi, r9
    DISPATCH
.aisf_s1_box:
    VPUSH r14
    PUBLISH_FRAME
    sub rax, [rel v_int_bias]
    mov rdi, rax
    extern val_from_i64
    call val_from_i64
    sub r13, 16
    movzx ecx, byte [rbx + 3]
    mov rdi, [r12 + PyFrame.localsplus + rcx * 8]
    mov [r12 + PyFrame.localsplus + rcx * 8], rax
    add rbx, 4
    DECREF_V_LEAF rdi, r9
    DISPATCH
.aisf_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_add_int_store_fast_s1

;; ============================================================================
;; op_binary_op_subtract_int_store_fast_s1 (220) -> DISPATCH (S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_binary_op_subtract_int_store_fast_s1
    INT_PAIR_S1_OR_DEOPT .sisf_s1_deopt
    sub rdx, rax
    add rdx, [rel v_int_bias]
    cmp rdx, [rel v_int_lo]
    jb .sisf_s1_box
    sub r13, 8
    movzx ecx, byte [rbx + 3]
    mov rdi, [r12 + PyFrame.localsplus + rcx * 8]
    mov [r12 + PyFrame.localsplus + rcx * 8], rdx
    add rbx, 4
    DECREF_V_LEAF rdi, r9
    DISPATCH
.sisf_s1_box:
    VPUSH r14
    PUBLISH_FRAME rax
    sub rdx, [rel v_int_bias]
    mov rdi, rdx
    extern val_from_i64
    call val_from_i64
    sub r13, 16
    movzx ecx, byte [rbx + 3]
    mov rdi, [r12 + PyFrame.localsplus + rcx * 8]
    mov [r12 + PyFrame.localsplus + rcx * 8], rax
    add rbx, 4
    DECREF_V_LEAF rdi, r9
    DISPATCH
.sisf_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_subtract_int_store_fast_s1

;; ============================================================================
;; Float binary S1 handlers (6, 13, 16, 200) -> DISPATCH_S1
;; ============================================================================
%macro FLOAT_BINOP_S1 2         ; %1 = handler name, %2 = SSE2 scalar op
DEF_FUNC_BARE %1
    FLOAT_PAIR_S1_OR_DEOPT %%deopt
    %2 xmm0, xmm1
    movq r14, xmm0
    V_FROM_F64 r14, rdx
    sub r13, 8
    add rbx, 2
    DISPATCH_S1
%%deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC %1
%endmacro

FLOAT_BINOP_S1 op_binary_op_add_float_s1, addsd
FLOAT_BINOP_S1 op_binary_op_subtract_float_s1, subsd
FLOAT_BINOP_S1 op_binary_op_multiply_float_s1, mulsd

;; ============================================================================
;; op_binary_op_truediv_float_s1 (200) -> DISPATCH_S1
;; ============================================================================
DEF_FUNC_BARE op_binary_op_truediv_float_s1
    FLOAT_PAIR_S1_OR_DEOPT .tdiv_f_s1_deopt
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    jp .tdiv_f_s1_nz
    je .tdiv_f_s1_deopt
.tdiv_f_s1_nz:
    divsd xmm0, xmm1
    movq r14, xmm0
    V_FROM_F64 r14, rdx
    sub r13, 8
    add rbx, 2
    DISPATCH_S1
.tdiv_f_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_truediv_float_s1

;; ============================================================================
;; op_compare_op_int_s1 (58) -> DISPATCH_S1 (result bool in r14)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_int_s1
    shr ecx, 4
    INT_PAIR_S1_OR_DEOPT .cmp_int_s1_deopt
    cmp rdx, rax
    setae al
    setbe dl
    movzx eax, al
    movzx edx, dl
    lea eax, [rdx + rax * 2]
    lea eax, [rax + rcx * 4]
    lea rdx, [rel int_cmp_result]
    cmp byte [rdx + rax], 0
    lea r14, [rel bool_false]
    lea rax, [rel bool_true]
    cmovne r14, rax
    sub r13, 8
    add rbx, 2
    DISPATCH_S1
.cmp_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_int_s1

;; ============================================================================
;; op_compare_op_int_jump_false_s1 (210) -> DISPATCH (S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_int_jump_false_s1
    shr ecx, 4
    INT_PAIR_S1_OR_DEOPT .cijf_s1_deopt
    cmp rdx, rax
    setae al
    setbe dl
    movzx eax, al
    movzx edx, dl
    lea eax, [rdx + rax * 2]
    lea eax, [rax + rcx * 4]
    lea rdx, [rel int_cmp_result]
    movzx eax, byte [rdx + rax]
    movzx edx, byte [rbx + 3]
    add rbx, 4
    test al, al
    jnz .cijf_s1_no_jump
    lea rbx, [rbx + rdx * 2]
.cijf_s1_no_jump:
    sub r13, 8
    DISPATCH
.cijf_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_int_jump_false_s1

;; ============================================================================
;; op_compare_op_int_jump_true_s1 (211) -> DISPATCH (S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_int_jump_true_s1
    shr ecx, 4
    INT_PAIR_S1_OR_DEOPT .cijt_s1_deopt
    cmp rdx, rax
    setae al
    setbe dl
    movzx eax, al
    movzx edx, dl
    lea eax, [rdx + rax * 2]
    lea eax, [rax + rcx * 4]
    lea rdx, [rel int_cmp_result]
    movzx eax, byte [rdx + rax]
    movzx edx, byte [rbx + 3]
    add rbx, 4
    test al, al
    jz .cijt_s1_no_jump
    lea rbx, [rbx + rdx * 2]
.cijt_s1_no_jump:
    sub r13, 8
    DISPATCH
.cijt_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_int_jump_true_s1

;; ============================================================================
;; op_compare_op_float_s1 (57) -> DISPATCH_S1 (result bool in r14)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float_s1
    shr ecx, 4
    FLOAT_PAIR_S1_OR_DEOPT .cf_s1_deopt
    ucomisd xmm0, xmm1
    setae al
    setbe dl
    setnp r8b
    and dl, r8b
    movzx eax, al
    movzx edx, dl
    lea eax, [rdx + rax * 2]
    lea eax, [rax + rcx * 4]
    lea rdx, [rel int_cmp_result]
    cmp byte [rdx + rax], 0
    lea r14, [rel bool_false]
    lea rax, [rel bool_true]
    cmovne r14, rax
    sub r13, 8
    add rbx, 2
    DISPATCH_S1
.cf_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float_s1

;; ============================================================================
;; op_compare_op_float_jump_false_s1 (212) -> DISPATCH (S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float_jump_false_s1
    shr ecx, 4
    FLOAT_PAIR_S1_OR_DEOPT .cfjf_s1_deopt
    ucomisd xmm0, xmm1
    setae al
    setbe dl
    setnp r8b
    and dl, r8b
    movzx eax, al
    movzx edx, dl
    lea eax, [rdx + rax * 2]
    lea eax, [rax + rcx * 4]
    lea rdx, [rel int_cmp_result]
    movzx eax, byte [rdx + rax]
    movzx edx, byte [rbx + 3]
    add rbx, 4
    test al, al
    jnz .cfjf_s1_no_jump
    lea rbx, [rbx + rdx * 2]
.cfjf_s1_no_jump:
    sub r13, 8
    DISPATCH
.cfjf_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float_jump_false_s1

;; ============================================================================
;; op_compare_op_float_jump_true_s1 (213) -> DISPATCH (S1 -> S0)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float_jump_true_s1
    shr ecx, 4
    FLOAT_PAIR_S1_OR_DEOPT .cfjt_s1_deopt
    ucomisd xmm0, xmm1
    setae al
    setbe dl
    setnp r8b
    and dl, r8b
    movzx eax, al
    movzx edx, dl
    lea eax, [rdx + rax * 2]
    lea eax, [rax + rcx * 4]
    lea rdx, [rel int_cmp_result]
    movzx eax, byte [rdx + rax]
    movzx edx, byte [rbx + 3]
    add rbx, 4
    test al, al
    jz .cfjt_s1_no_jump
    lea rbx, [rbx + rdx * 2]
.cfjt_s1_no_jump:
    sub r13, 8
    DISPATCH
.cfjt_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float_jump_true_s1

;; ============================================================================
;; S1 subscript handlers (21, 22): key in r14, container at [r13 - 8].
;; Fast non-zero container decref stays in S1; cold zero/nonlocal decref spills
;; r14 onto [r13] first and finishes in canonical State 0.
;; ============================================================================
%macro BSUB_INT_S1_BODY 3       ; %1 = handler name, %2 = type symbol, %3 = lock
DEF_FUNC_BARE %1
    mov rax, r14                    ; key Value
    V_IS_INT rax, rdx
    jb %%deopt
    mov rdi, [r13 - 8]              ; container Value
    V_TEST_PTR rdi, rdx
    ja %%deopt
    lea rdx, [rel %2]
    cmp [rdi + PyObject.ob_type], rdx
    jne %%deopt

    V_TO_I64 rax
%if %3
    OBJ_LOCK rdi
%endif
    mov rdx, [rdi + PyListObject.ob_size]
    test rax, rax
    jns %%nonneg
    add rax, rdx
%%nonneg:
    cmp rax, rdx
    jae %%unlock_deopt

    mov rdx, [rdi + PyListObject.ob_item]
    mov rax, [rdx + rax * 8]
    INCREF_V_VM rax, rdx
%if %3
    OBJ_UNLOCK rdi
%endif

    sub r13, 8
    mov r14, rax                    ; fetched element -> cached TOS
    mov edx, [rdi + PyObject.ob_tid]
    cmp edx, [r15 + ThreadState.ts_tid]
    jne %%cold_nonlocal
    dec dword [rdi + PyObject.ob_ref_local]
    jz %%cold_zero
    add rbx, 2
    DISPATCH_S1

%%cold_zero:
    VPUSH r14
    PUBLISH_FRAME r11
    extern obj_decref_local_zero
    call obj_decref_local_zero
    add rbx, 2
    DISPATCH

%%cold_nonlocal:
    test edx, edx
    jz %%immortal
    VPUSH r14
    PUBLISH_FRAME r11
    extern obj_decref_shared_p
    call obj_decref_shared_p
    add rbx, 2
    DISPATCH

%%immortal:
    add rbx, 2
    DISPATCH_S1

%%unlock_deopt:
%if %3
    OBJ_UNLOCK rdi
%endif
%%deopt:
    VPUSH r14
    mov byte [rbx - 2], OP_BINARY_SUBSCR
    sub rbx, 2
    DISPATCH
END_FUNC %1
%endmacro

BSUB_INT_S1_BODY op_binary_subscr_list_int_s1, list_type, 1
BSUB_INT_S1_BODY op_binary_subscr_tuple_int_s1, tuple_type, 0

;; ============================================================================
;; op_store_subscr_list_int_s1 (160) -> DISPATCH (key=r14, lst=[r13-8], val=[r13-16])
;; ============================================================================
DEF_FUNC_BARE op_store_subscr_list_int_s1
    mov rax, r14
    V_IS_INT rax, rdx
    jb .ssl_s1_deopt
    mov rdi, [r13 - 8]
    V_TEST_PTR rdi, rdx
    ja .ssl_s1_deopt
    lea rdx, [rel list_type]
    cmp [rdi + PyObject.ob_type], rdx
    jne .ssl_s1_deopt

    V_TO_I64 rax
    OBJ_LOCK rdi
    mov rdx, [rdi + PyListObject.ob_size]
    test rax, rax
    jns .ssl_s1_nonneg
    add rax, rdx
.ssl_s1_nonneg:
    cmp rax, rdx
    jae .ssl_s1_unlock_deopt

    mov rdx, [rdi + PyListObject.ob_item]
    lea rcx, [rdx + rax * 8]
    mov rsi, [r13 - 16]             ; new value (owned by stack)
    mov rax, [rcx]                  ; previous occupant
    mov [rcx], rsi
    OBJ_UNLOCK rdi

    sub r13, 16                     ; val + container popped; r14 was SmallInt
    mov r14, rdi                    ; hold container in r14 across first decref
    DECREF_V_LEAF rax, rdx
    DECREF_OBJ_LEAF r14, rdx
    add rbx, 2
    DISPATCH

.ssl_s1_unlock_deopt:
    OBJ_UNLOCK rdi
.ssl_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], OP_STORE_SUBSCR
    sub rbx, 2
    DISPATCH
END_FUNC op_store_subscr_list_int_s1

;; ============================================================================
;; op_load_attr_instance_value_s1 (73) -> DISPATCH_S1 (obj in r14 -> attr in r14)
;; ============================================================================
DEF_FUNC_BARE op_load_attr_instance_value_s1
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .lai_s1_deopt_mt
%else
    jne .lai_s1_mt
%endif
    mov rdi, r14
    V_TEST_PTR rdi, rax
    ja .lai_s1_deopt

    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]
    jne .lai_s1_deopt

    LOAD_INST_DICT rsi, rdi, .lai_s1_deopt
    test rsi, rsi
    jz .lai_s1_deopt
    movzx r8d, word [rbx + 4]
    cmp r8, [rsi + PyDictObject.dk_nentries]
    jae .lai_s1_deopt

    mov rdx, [rsi + PyDictObject.entries]
    imul r8, r8, DICT_ENTRY_SIZE
    add rdx, r8
    mov r9d, ecx
    shr r9d, 1
    shl r9d, 3
    LOAD_CO_NAMES r10
    mov r9, [r10 + r9]
    cmp r9, [rdx + DictEntry.key]
    jne .lai_s1_deopt

    mov rax, [rdx + DictEntry.value]
    test rax, rax
    jz .lai_s1_deopt

    CLEAR_ATTR_ERROR_PENDING_VM
    INCREF_V_VM rax, rdx
.lai_s1_finish:
    mov r14, rax                    ; attr -> cached TOS
    mov edx, [rdi + PyObject.ob_tid]
    cmp edx, [r15 + ThreadState.ts_tid]
    jne .lai_s1_nonlocal
    dec dword [rdi + PyObject.ob_ref_local]
    jz .lai_s1_zero
    add rbx, 18
    DISPATCH_S1

%ifndef NO_THREADED_IC
.lai_s1_mt:
    mov rdi, r14
    V_TEST_PTR rdi, rax
    ja .lai_s1_deopt_mt

    OBJ_LOCK rdi
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, dword [rbx]
    jne .lai_s1_mt_unlock_inst_deopt

    LOAD_INST_DICT rsi, rdi, .lai_s1_mt_unlock_inst_deopt
    test rsi, rsi
    jz .lai_s1_mt_unlock_inst_deopt
    extern dict_type
    lea rax, [rel dict_type]
    cmp [rsi + PyObject.ob_type], rax
    jne .lai_s1_mt_unlock_inst_deopt

    OBJ_LOCK rsi
    movzx r8d, word [rbx + 4]
    cmp r8, [rsi + PyDictObject.dk_nentries]
    jae .lai_s1_mt_unlock_both_deopt
    mov rdx, [rsi + PyDictObject.entries]
    imul r8, r8, DICT_ENTRY_SIZE
    add rdx, r8
    mov r9d, ecx
    shr r9d, 1
    shl r9d, 3
    LOAD_CO_NAMES r10
    mov r9, [r10 + r9]
    cmp r9, [rdx + DictEntry.key]
    jne .lai_s1_mt_unlock_both_deopt
    mov rax, [rdx + DictEntry.value]
    test rax, rax
    jz .lai_s1_mt_unlock_both_deopt

    INCREF_V_VM rax, rdx
    OBJ_UNLOCK rsi
    OBJ_UNLOCK rdi
    CLEAR_ATTR_ERROR_PENDING_VM
    jmp .lai_s1_finish

.lai_s1_mt_unlock_both_deopt:
    OBJ_UNLOCK rsi
.lai_s1_mt_unlock_inst_deopt:
    OBJ_UNLOCK rdi
    jmp .lai_s1_deopt_mt
%endif

.lai_s1_zero:
    VPUSH r14
    PUBLISH_FRAME r11
    extern obj_decref_local_zero
    call obj_decref_local_zero
    add rbx, 18
    DISPATCH

.lai_s1_nonlocal:
    test edx, edx
    jz .lai_s1_immortal
    VPUSH r14
    PUBLISH_FRAME r11
    extern obj_decref_shared_p
    call obj_decref_shared_p
    add rbx, 18
    DISPATCH

.lai_s1_immortal:
    add rbx, 18
    DISPATCH_S1

.lai_s1_deopt:
    mov dword [rbx], 0
.lai_s1_deopt_mt:
    VPUSH r14
    mov byte [rbx - 2], 106
    jmp op_load_attr
END_FUNC op_load_attr_instance_value_s1

;; ============================================================================
;; op_load_attr_method_no_dict_s1 (81) -> DISPATCH (obj in r14 -> [method, self])
;; Materializes [method, self] directly onto memory stack ready for CALL.
;; ============================================================================
DEF_FUNC_BARE op_load_attr_method_no_dict_s1
    V_TEST_PTR r14, rax
    ja .lamnd_s1_deopt
    mov rax, [r14 + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    shr rdx, TYPE_VERSION_SHIFT
    cmp edx, [rbx]
    jne .lamnd_s1_deopt

    mov rax, [rbx + 6]
    INCREF_OBJ_VM rax, rdx
    mov [r13], rax                  ; method (deeper)
    mov [r13 + 8], r14              ; self (TOS)
    add r13, 16
    add rbx, 18
    DISPATCH

.lamnd_s1_deopt:
    VPUSH r14
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .lamnd_s1_deopt_mt
    mov dword [rbx], 0
.lamnd_s1_deopt_mt:
    mov byte [rbx - 2], OP_LOAD_ATTR
    jmp op_load_attr
END_FUNC op_load_attr_method_no_dict_s1

;; ============================================================================
;; op_is_op_s1 (117) -> DISPATCH_S1 (left=[r13-8], right=r14 -> bool in r14)
;; ============================================================================
DEF_FUNC_BARE op_is_op_s1
    mov rdi, [r13 - 8]              ; left
    sub r13, 8
    xor eax, eax
    cmp rdi, r14
    sete al
    xor eax, ecx                    ; apply invert flag (0=is, 1=is not)
    mov rsi, r14                    ; save right before loading immortal bool
    lea r14, [rel bool_false]
    lea rdx, [rel bool_true]
    test eax, eax
    cmovne r14, rdx
    ; Release left and right; r14 holds an immortal singleton (no GC/unwind risk).
    push rsi
    sub rsp, 8
    DECREF_V_LEAF rdi, rdx
    add rsp, 8
    pop rdi
    DECREF_V_LEAF rdi, rdx
    DISPATCH_S1
END_FUNC op_is_op_s1
