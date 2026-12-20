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
%include "ic_guards.inc"
section .text.hot

extern module_type
extern opcode_table
extern opcode_table_s1
extern bool_true
extern bool_false
extern str_type
extern list_type
extern tuple_type
extern op_load_attr

section .text.hot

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
    DISPATCH_S1_SKIP 1
.add_int_s1_box:
    VPUSH r14
    PUBLISH_FRAME
    sub rax, [rel v_int_bias]
    mov rdi, rax
    extern val_from_i64
    call val_from_i64
    VREPLACE2 rax
    DISPATCH_SKIP 1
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
    DISPATCH_S1_SKIP 1
.sub_int_s1_box:
    VPUSH r14
    PUBLISH_FRAME rax
    sub rdx, [rel v_int_bias]
    mov rdi, rdx
    call val_from_i64
    VREPLACE2 rax
    DISPATCH_SKIP 1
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
    DISPATCH_S1_SKIP 1
.mul_int_s1_box:
    VPUSH r14
    PUBLISH_FRAME
    mov rdi, rax
    call val_from_i64
    VREPLACE2 rax
    DISPATCH_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    DISPATCH_S1_SKIP 1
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
    INT_PAIR_S1_OR_DEOPT .cmp_int_s1_deopt
    cmp rdx, rax
    INT_CMP_BIT                 ; eax = 2 less, 4 greater, 8 equal
    test eax, ecx               ; the oparg carries the mask of true outcomes
    lea r14, [rel bool_false]
    lea rax, [rel bool_true]
    cmovne r14, rax
    sub r13, 8
    DISPATCH_S1_SKIP 1
.cmp_int_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_int_s1

;; ============================================================================
;; Per-opcode fused int compare-and-branch handlers (State 1 -> State 0).
;; ============================================================================
%macro CMP_INT_JUMP_S1 2        ; %1 = handler name, %2 = jcc to take jump
DEF_FUNC_BARE %1
    mov rdx, [r13 - 8]
    mov r8, rdx
    and r8, r14
    cmp r8, [rel v_int_lo]
    jb %%deopt
    sub r13, 8
    cmp rdx, r14
    %2 %%take
    DISPATCH_SKIP 2
%%take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DISPATCH
%%deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC %1
%endmacro

CMP_INT_JUMP_S1 op_compare_op_int_jump_ae_s1, jae
CMP_INT_JUMP_S1 op_compare_op_int_jump_a_s1,  ja
CMP_INT_JUMP_S1 op_compare_op_int_jump_ne_s1, jne
CMP_INT_JUMP_S1 op_compare_op_int_jump_e_s1,  je
CMP_INT_JUMP_S1 op_compare_op_int_jump_be_s1, jbe
CMP_INT_JUMP_S1 op_compare_op_int_jump_b_s1,  jb

;; ============================================================================
;; op_compare_op_float_s1 (57) -> DISPATCH_S1 (result bool in r14)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float_s1
    FLOAT_PAIR_S1_OR_DEOPT .cf_s1_deopt
    ucomisd xmm0, xmm1
    FLOAT_CMP_BIT               ; eax = 1 unordered, 2 less, 4 greater, 8 equal
    test eax, ecx               ; the oparg carries the mask of true outcomes
    lea r14, [rel bool_false]
    lea rax, [rel bool_true]
    cmovne r14, rax
    sub r13, 8
    DISPATCH_S1_SKIP 1
.cf_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float_s1

;; ============================================================================
;; Per-opcode fused float compare-and-branch handlers (State 1 -> State 0).
;; ============================================================================
%macro CMP_FLOAT_ORD_JUMP_S1 4  ; %1 = name, %2 = lhs xmm, %3 = rhs xmm, %4 = jcc
DEF_FUNC_BARE %1
    FLOAT_PAIR_S1_OR_DEOPT %%deopt
    sub r13, 8
    ucomisd %2, %3
    %4 %%take
    DISPATCH_SKIP 2
%%take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DISPATCH
%%deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC %1
%endmacro

CMP_FLOAT_ORD_JUMP_S1 op_compare_op_float_lt_jf_s1, xmm1, xmm0, jbe
CMP_FLOAT_ORD_JUMP_S1 op_compare_op_float_le_jf_s1, xmm1, xmm0, jb
CMP_FLOAT_ORD_JUMP_S1 op_compare_op_float_gt_jf_s1, xmm0, xmm1, jbe
CMP_FLOAT_ORD_JUMP_S1 op_compare_op_float_ge_jf_s1, xmm0, xmm1, jb
CMP_FLOAT_ORD_JUMP_S1 op_compare_op_float_lt_jt_s1, xmm1, xmm0, ja
CMP_FLOAT_ORD_JUMP_S1 op_compare_op_float_le_jt_s1, xmm1, xmm0, jae
CMP_FLOAT_ORD_JUMP_S1 op_compare_op_float_gt_jt_s1, xmm0, xmm1, ja
CMP_FLOAT_ORD_JUMP_S1 op_compare_op_float_ge_jt_s1, xmm0, xmm1, jae

;; ============================================================================
;; op_compare_op_float_ne_jt_s1 (233) -> DISPATCH (S1 -> S0; NaN jumps)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float_ne_jt_s1
    FLOAT_PAIR_S1_OR_DEOPT .cfne_s1_deopt
    sub r13, 8
    ucomisd xmm0, xmm1
    jp .cfne_s1_take
    jne .cfne_s1_take
    DISPATCH_SKIP 2
.cfne_s1_take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DISPATCH
.cfne_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float_ne_jt_s1

;; ============================================================================
;; op_compare_op_float_eq_jt_s1 (234) -> DISPATCH (S1 -> S0; NaN falls through)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float_eq_jt_s1
    FLOAT_PAIR_S1_OR_DEOPT .cfeq_s1_deopt
    sub r13, 8
    ucomisd xmm0, xmm1
    jp .cfeq_s1_fall
    je .cfeq_s1_take
.cfeq_s1_fall:
    DISPATCH_SKIP 2
.cfeq_s1_take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DISPATCH
.cfeq_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float_eq_jt_s1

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
    DISPATCH_S1_SKIP 1
%%cold_zero:
    VPUSH r14
    PUBLISH_FRAME r11
    extern obj_decref_local_zero
    call obj_decref_local_zero
    DISPATCH_SKIP 1
%%cold_nonlocal:
    test edx, edx
    jz %%immortal
    VPUSH r14
    PUBLISH_FRAME r11
    extern obj_decref_shared_p
    call obj_decref_shared_p
    DISPATCH_SKIP 1
%%immortal:
    DISPATCH_S1_SKIP 1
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
    IS_OBJ_TYPE rdi, list_type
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
    DISPATCH_SKIP 1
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
    mov edx, [rax + PyTypeObject.tp_version]
    cmp edx, dword [rbx]
    jne .lai_s1_deopt

    LOAD_INST_WORD rsi, rdi, .lai_s1_deopt
    test rsi, rsi
    jz .lai_s1_deopt
    test esi, INST_VALUES_TAG
    jz .lai_s1_dict
    IC_GUARD_INST_VALUE .lai_s1_deopt
    jmp .lai_s1_hit
.lai_s1_dict:
    IC_GUARD_INST_DICT_ENTRY 1, .lai_s1_deopt
.lai_s1_hit:

    CLEAR_ATTR_ERROR_PENDING_VM
    INCREF_V_VM rax, rdx
.lai_s1_finish:
    mov r14, rax                    ; attr -> cached TOS
    mov edx, [rdi + PyObject.ob_tid]
    cmp edx, [r15 + ThreadState.ts_tid]
    jne .lai_s1_nonlocal
    dec dword [rdi + PyObject.ob_ref_local]
    jz .lai_s1_zero
    DISPATCH_S1_SKIP 9
%ifndef NO_THREADED_IC
.lai_s1_mt:
    mov rdi, r14
    V_TEST_PTR rdi, rax
    ja .lai_s1_deopt_mt

    OBJ_LOCK_MT_VM rdi, rax
    mov rax, [rdi + PyObject.ob_type]
    mov edx, [rax + PyTypeObject.tp_version]
    cmp edx, dword [rbx]
    jne .lai_s1_mt_unlock_inst_deopt

    LOAD_INST_DICT rsi, rdi, .lai_s1_mt_unlock_inst_deopt
    test rsi, rsi
    jz .lai_s1_mt_unlock_inst_deopt
    extern dict_type
    lea rax, [rel dict_type]
    cmp [rsi + PyObject.ob_type], rax
    jne .lai_s1_mt_unlock_inst_deopt

    OBJ_LOCK_MT_VM_S1 rsi, rax
    IC_GUARD_INST_DICT_ENTRY 1, .lai_s1_mt_unlock_both_deopt

    INCREF_V_VM rax, rdx
    OBJ_UNLOCK_MT_VM_S1 rsi
    OBJ_UNLOCK_MT_VM rdi
    CLEAR_ATTR_ERROR_PENDING_VM
    jmp .lai_s1_finish

.lai_s1_mt_unlock_both_deopt:
    OBJ_UNLOCK_MT_VM_S1 rsi
.lai_s1_mt_unlock_inst_deopt:
    OBJ_UNLOCK_MT_VM rdi
    jmp .lai_s1_deopt_mt
%endif

.lai_s1_zero:
    VPUSH r14
    PUBLISH_FRAME r11
    extern obj_decref_local_zero
    call obj_decref_local_zero
    DISPATCH_SKIP 9
.lai_s1_nonlocal:
    test edx, edx
    jz .lai_s1_immortal
    VPUSH r14
    PUBLISH_FRAME r11
    extern obj_decref_shared_p
    call obj_decref_shared_p
    DISPATCH_SKIP 9
.lai_s1_immortal:
    DISPATCH_S1_SKIP 9
.lai_s1_deopt:
    mov dword [rbx], 0
.lai_s1_deopt_mt:
    VPUSH r14
    mov byte [rbx - 2], 106
    jmp op_load_attr
END_FUNC op_load_attr_instance_value_s1

;; ============================================================================
;; op_load_attr_slot_s1 (76) -> DISPATCH_S1 (obj in r14 -> slot val in r14)
;; ============================================================================
DEF_FUNC_BARE op_load_attr_slot_s1
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .las_s1_deopt_mt
%else
    jne .las_s1_mt
%endif
    mov rdi, r14
    V_TEST_PTR rdi, rax
    ja .las_s1_deopt

    mov rax, [rdi + PyObject.ob_type]
    mov edx, [rax + PyTypeObject.tp_version]
    cmp edx, dword [rbx]
    jne .las_s1_deopt

    mov rdx, [rbx + 4]
    SLOT_ADDR rsi, rdi, rdx
    mov rax, [rsi]
    test rax, rax
    jz .las_s1_deopt

    CLEAR_ATTR_ERROR_PENDING_VM
    INCREF_V_VM rax, rdx
.las_s1_finish:
    mov r14, rax
    mov edx, [rdi + PyObject.ob_tid]
    cmp edx, [r15 + ThreadState.ts_tid]
    jne .las_s1_nonlocal
    dec dword [rdi + PyObject.ob_ref_local]
    jz .las_s1_zero
    DISPATCH_S1_SKIP 9
%ifndef NO_THREADED_IC
.las_s1_mt:
    mov rdi, r14
    V_TEST_PTR rdi, rax
    ja .las_s1_deopt_mt

    OBJ_LOCK_MT_VM rdi, rax
    mov rax, [rdi + PyObject.ob_type]
    mov edx, [rax + PyTypeObject.tp_version]
    cmp edx, dword [rbx]
    jne .las_s1_mt_unlock_deopt

    mov rdx, [rbx + 4]
    SLOT_ADDR rsi, rdi, rdx
    mov rax, [rsi]
    test rax, rax
    jz .las_s1_mt_unlock_deopt

    INCREF_V_VM rax, rdx
    OBJ_UNLOCK_MT_VM rdi
    CLEAR_ATTR_ERROR_PENDING_VM
    jmp .las_s1_finish
.las_s1_mt_unlock_deopt:
    OBJ_UNLOCK_MT_VM rdi
    jmp .las_s1_deopt_mt
%endif

.las_s1_zero:
    VPUSH r14
    PUBLISH_FRAME r11
    call obj_decref_local_zero
    DISPATCH_SKIP 9
.las_s1_nonlocal:
    test edx, edx
    jz .las_s1_immortal
    VPUSH r14
    PUBLISH_FRAME r11
    call obj_decref_shared_p
    DISPATCH_SKIP 9
.las_s1_immortal:
    DISPATCH_S1_SKIP 9
.las_s1_deopt:
    mov dword [rbx], 0
.las_s1_deopt_mt:
    VPUSH r14
    mov byte [rbx - 2], OP_LOAD_ATTR
    jmp op_load_attr
END_FUNC op_load_attr_slot_s1

; Load the entry the CACHE names into rax, or go to %2.  The module is in r14.
; Uses rdx, rsi and rdi.  %1 = 1 with threads, whose dict has to be one that
; its writers hold back for.
%macro IC_GUARD_MODULE_ENTRY 2
    mov rdi, [r14 + PyModuleObject.mod_dict]
    test rdi, rdi
    jz %2
%if %1
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    jz %2
%ifdef HELGRIND
    HG_HAPPENS_AFTER rdi
    lea rax, [rdi + PyDictObject.dk_nentries]
    HG_DISABLE_CHECKING rax, 16
%endif
%endif
    mov eax, [rbx]
    dec rax
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jae %2
    mov rdi, [rdi + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rdi, rax
    mov edx, ecx
    shr edx, 1
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rdx * 8]
    cmp [rdi + DictEntry.key], rsi
    jne %2
    mov rax, [rdi + DictEntry.value]
    test rax, rax
    jz %2
%endmacro

;; ============================================================================
;; op_load_attr_module_s1 (78) -> DISPATCH_S1 (a module in r14 -> its value in
;;   r14, with a NULL below for the form that is called)
;;
;; See op_load_attr_module.
;; ============================================================================
DEF_FUNC_BARE op_load_attr_module_s1
    V_TEST_PTR r14, rax
    ja .deopt
    IS_OBJ_TYPE r14, module_type
    jne .deopt
    cmp byte [rel rt_threaded], 0
%ifdef NO_THREADED_IC
    jne .deopt
%else
    jne .threaded
%endif
    IC_GUARD_MODULE_ENTRY 0, .deopt
    INCREF_V_VM rax, rdx
.answer:
    CLEAR_ATTR_ERROR_PENDING_VM
    mov rdi, r14
    mov r14, rax
    test ecx, 1
    jz .no_null
    VPUSH_NULL
.no_null:
    mov edx, [rdi + PyObject.ob_tid]
    cmp edx, [r15 + ThreadState.ts_tid]
    jne .nonlocal
    dec dword [rdi + PyObject.ob_ref_local]
    jz .zero
.released:
    DISPATCH_S1_SKIP 9
.nonlocal:
    test edx, edx
    jz .released                ; immortal
    VPUSH r14
    PUBLISH_FRAME r11
    call obj_decref_shared_p
    DISPATCH_SKIP 9
.zero:
    VPUSH r14
    PUBLISH_FRAME r11
    call obj_decref_local_zero
    DISPATCH_SKIP 9
%ifndef NO_THREADED_IC
.threaded:
    IC_READ_LOCK_VM
    IC_GUARD_MODULE_ENTRY 1, .threaded_deopt
    INCREF_V_VM rax, rdx
    IC_READ_UNLOCK_VM
    jmp .answer
.threaded_deopt:
    IC_READ_UNLOCK_VM
%endif
.deopt:
    cmp byte [rel rt_threaded], 0
    jne .keep_cache             ; a site is written once while threads run
    mov dword [rbx], 0
.keep_cache:
    VPUSH r14
    mov byte [rbx - 2], OP_LOAD_ATTR
    jmp op_load_attr
END_FUNC op_load_attr_module_s1

;; ============================================================================
;; op_load_attr_method_no_dict_s1 (81) -> DISPATCH (obj in r14 -> [method, self])
;; Materializes [method, self] directly onto memory stack ready for CALL.
;; ============================================================================
DEF_FUNC_BARE op_load_attr_method_no_dict_s1
    V_TEST_PTR r14, rax
    ja .lamnd_s1_deopt
    mov rax, [r14 + PyObject.ob_type]
    mov edx, [rax + PyTypeObject.tp_version]
    cmp edx, [rbx]
    jne .lamnd_s1_deopt

    mov rax, [rbx + 6]
    INCREF_OBJ_VM rax, rdx
    mov [r13], rax                  ; method (deeper)
    mov [r13 + 8], r14              ; self (TOS)
    add r13, 16
    DISPATCH_SKIP 9
.lamnd_s1_deopt:
    VPUSH r14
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

;; ============================================================================
;; op_compare_op_str_eq_s1 (235) -> DISPATCH_S1 (exact-str == / !=, S1 -> S1)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_str_eq_s1
    mov rdx, [r13 - 8]              ; left (r14 = right)
    V_TEST_PTR rdx, rax
    ja .cse_s1_deopt
    V_TEST_PTR r14, rax
    ja .cse_s1_deopt
    IS_OBJ_TYPE rdx, str_type
    jne .cse_s1_deopt
    IS_OBJ_TYPE r14, str_type
    jne .cse_s1_deopt
    sub r13, 8
    mov r9d, ecx
    STR_EQ_CHECK rdx, r14, .cse_s1_eq, .cse_s1_ne
.cse_s1_eq:
    test r9b, 8
    jz .cse_s1_ret_false
.cse_s1_ret_true:
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    lea r14, [rel bool_true]
    DISPATCH_S1_SKIP 1
.cse_s1_ne:
    test r9b, 8
    jz .cse_s1_ret_true
.cse_s1_ret_false:
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    lea r14, [rel bool_false]
    DISPATCH_S1_SKIP 1
.cse_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_str_eq_s1

;; ============================================================================
;; op_compare_op_str_ne_jt_s1 (236) -> DISPATCH (exact-str EQ+JF / NE+JT, S1->S0)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_str_ne_jt_s1
    mov rdx, [r13 - 8]              ; left (r14 = right)
    V_TEST_PTR rdx, rax
    ja .csne_s1_deopt
    V_TEST_PTR r14, rax
    ja .csne_s1_deopt
    IS_OBJ_TYPE rdx, str_type
    jne .csne_s1_deopt
    IS_OBJ_TYPE r14, str_type
    jne .csne_s1_deopt
    sub r13, 8
    STR_EQ_CHECK rdx, r14, .csne_s1_fall, .csne_s1_take
.csne_s1_fall:
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    DISPATCH_SKIP 2
.csne_s1_take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    DISPATCH
.csne_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_str_ne_jt_s1

;; ============================================================================
;; op_compare_op_str_eq_jt_s1 (237) -> DISPATCH (exact-str EQ+JT / NE+JF, S1->S0)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_str_eq_jt_s1
    mov rdx, [r13 - 8]              ; left (r14 = right)
    V_TEST_PTR rdx, rax
    ja .cseq_s1_deopt
    V_TEST_PTR r14, rax
    ja .cseq_s1_deopt
    IS_OBJ_TYPE rdx, str_type
    jne .cseq_s1_deopt
    IS_OBJ_TYPE r14, str_type
    jne .cseq_s1_deopt
    sub r13, 8
    STR_EQ_CHECK rdx, r14, .cseq_s1_take, .cseq_s1_fall
.cseq_s1_fall:
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    DISPATCH_SKIP 2
.cseq_s1_take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    DISPATCH
.cseq_s1_deopt:
    VPUSH r14
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_str_eq_jt_s1
