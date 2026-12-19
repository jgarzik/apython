; opcodes/arith_spec.asm - the specialized arithmetic and comparison opcodes
;
; The superinstructions op_binary_op and op_compare_op rewrite themselves into
; once they have seen what their operands actually are.  Each guards the shape
; it was specialized for, does the work in registers, and on a guard failure
; writes the generic opcode back and re-dispatches.
;
;   211/212/221/222/226/227/228/229  int add, subtract, multiply, floor divide,
;                                    and, or, xor, remainder
;   217/218/219/220                  float add, subtract, multiply, divide
;   209/215/216                      int compare, and the two fused with the
;                                    jump that follows
;   223/224/225                      the same three for floats
;
; Companion to arith.asm (which owns the generic protocol and error messages).
; Nothing here calls into arith.asm's file-local helpers: deopts write the
; generic opcode byte back and re-dispatch rather than jumping to a label.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
%include "ic_guards.inc"
extern mem_fits
section .text.hot

extern opcode_table
extern opcode_table_s1
extern bool_true
extern bool_false
extern str_type
extern ap_realloc
extern ap_memcpy
extern int_type
extern int_add
extern int_sub
extern int_mul
extern eval_exception_unwind

section .text.hot

;; ============================================================================
;; op_binary_op_add_int (7) -> nothing; pushes the sum and dispatches
;;
;; Guard: both TOS and TOS1 must be SmallInt (tag-based).
;; On guard failure: deopt back to BINARY_OP (122).
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
DEF_FUNC_BARE op_binary_op_add_int
    INT_PAIR_OR_DEOPT op_binop_add_int_heap
    ; vl + vr - bias = (l + r) - bias, the biased sum.  The same
    ; `>= V_INT_LO` test that classified the operands now classifies the
    ; answer, and a sum outside +-2^50 fails it in either direction.
    add rax, rdx
    sub rax, [rel v_int_bias]
    cmp rax, [rel v_int_lo]
    jb .add_int_box
    VREPLACE2 rax
    DISPATCH_SKIP 1
.add_int_box:
    ; Two SmallInts whose sum overflows 51 bits always fit signed int64; box
    ; inline instead of deoptimizing back to BINARY_OP (122).
    PUBLISH_FRAME
    sub rax, [rel v_int_bias]
    mov rdi, rax
    extern val_from_i64
    call val_from_i64
    VREPLACE2 rax
    DISPATCH_SKIP 1
global op_binop_add_int_heap
op_binop_add_int_heap:
    mov rdi, [r13 - 16]
    mov rsi, [r13 - 8]
    V_IS_INT rdi, rcx
    jae .aih_l_ok
    V_TEST_PTR rdi, rcx
    ja .aih_deopt
    IS_OBJ_TYPE rdi, int_type
    jne .aih_deopt
.aih_l_ok:
    V_IS_INT rsi, rcx
    jae .aih_r_ok
    V_TEST_PTR rsi, rcx
    ja .aih_deopt
    IS_OBJ_TYPE rsi, int_type
    jne .aih_deopt
.aih_r_ok:
    PUBLISH_FRAME
    call int_add
    ERR_NULL_JUMP
    mov r14, rax
    VPOP rdi
    DECREF_V_VM rdi, rcx
    VPOP rdi
    DECREF_V_VM rdi, rcx
    DISPATCH_S1_SKIP 1
.aih_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_add_int

;; ============================================================================
;; op_binary_op_subtract_int (18) -> nothing; pushes the difference and dispatches
;;
;; Guard: both TOS and TOS1 must be SmallInt (or exact int_type on slow arm).
;; On guard failure: deopt back to BINARY_OP (122).
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
DEF_FUNC_BARE op_binary_op_subtract_int
    INT_PAIR_OR_DEOPT op_binop_sub_int_heap
    sub rdx, rax
    add rdx, [rel v_int_bias]
    cmp rdx, [rel v_int_lo]
    jb .sub_int_box
    VREPLACE2 rdx
    DISPATCH_SKIP 1
.sub_int_box:
    ; Two SmallInts whose difference overflows 51 bits always fit signed int64;
    ; box inline instead of deoptimizing back to BINARY_OP (122).
    PUBLISH_FRAME rax
    sub rdx, [rel v_int_bias]
    mov rdi, rdx
    call val_from_i64
    VREPLACE2 rax
    DISPATCH_SKIP 1
global op_binop_sub_int_heap
op_binop_sub_int_heap:
    mov rdi, [r13 - 16]
    mov rsi, [r13 - 8]
    V_IS_INT rdi, rcx
    jae .sih_l_ok
    V_TEST_PTR rdi, rcx
    ja .sih_deopt
    IS_OBJ_TYPE rdi, int_type
    jne .sih_deopt
.sih_l_ok:
    V_IS_INT rsi, rcx
    jae .sih_r_ok
    V_TEST_PTR rsi, rcx
    ja .sih_deopt
    IS_OBJ_TYPE rsi, int_type
    jne .sih_deopt
.sih_r_ok:
    PUBLISH_FRAME
    call int_sub
    ERR_NULL_JUMP
    mov r14, rax
    VPOP rdi
    DECREF_V_VM rdi, rcx
    VPOP rdi
    DECREF_V_VM rdi, rcx
    DISPATCH_S1_SKIP 1
.sih_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_subtract_int

;; ============================================================================
;; op_binary_op_add_float (6) -> nothing; pushes the sum and dispatches
;;
;; Guard: both TOS and TOS1 must be float immediate.
;; On guard failure: deopt back to BINARY_OP (122).
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
DEF_FUNC_BARE op_binary_op_add_float
    FLOAT_PAIR_OR_DEOPT_M .add_float_deopt
    addsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    VREPLACE2 rax
    DISPATCH_SKIP 1
.add_float_deopt:
    ; Nothing was popped, so there is nothing to put back.
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_add_float

;; ============================================================================
;; op_binary_op_subtract_float (16) -> nothing; pushes the difference and dispatches
;; ============================================================================
DEF_FUNC_BARE op_binary_op_subtract_float
    FLOAT_PAIR_OR_DEOPT_M .sub_float_deopt
    subsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    VREPLACE2 rax
    DISPATCH_SKIP 1
.sub_float_deopt:
    ; Nothing was popped, so there is nothing to put back.
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_subtract_float

;; ============================================================================
;; op_binary_op_multiply_float (13) -> nothing; pushes the product and dispatches
;; ============================================================================
DEF_FUNC_BARE op_binary_op_multiply_float
    FLOAT_PAIR_OR_DEOPT_M .mul_float_deopt
    mulsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    VREPLACE2 rax
    DISPATCH_SKIP 1
.mul_float_deopt:
    ; Nothing was popped, so there is nothing to put back.
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_multiply_float

;; ============================================================================
;; op_binary_op_truediv_float (200) -> nothing; pushes the quotient and dispatches
;; ============================================================================
DEF_FUNC_BARE op_binary_op_truediv_float
    FLOAT_PAIR_OR_DEOPT_M .truediv_float_deopt
    ; A zero divisor has to raise on the generic path.  ucomisd sets ZF for
    ; unordered (NaN) as well, so check parity first so a NaN divisor stays
    ; on the float fast path instead of deopting.
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    jp .truediv_float_nonzero
    je .truediv_float_deopt
.truediv_float_nonzero:
    divsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    VREPLACE2 rax
    DISPATCH_SKIP 1
.truediv_float_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_truediv_float

;; ============================================================================
;; op_binary_op_multiply_int (14) -> nothing; pushes the product and dispatches
;;
;; Guard: both TOS and TOS1 must be SmallInt.
;; On guard failure: deopt back to BINARY_OP (122).
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
DEF_FUNC_BARE op_binary_op_multiply_int
    INT_PAIR_OR_DEOPT op_binop_mul_int_heap
    ; Multiply is the first of these that has to decode: the product of two
    ; biased Values is not the biased product.  One `sub` a side.
    sub rax, [rel v_int_bias]
    sub rdx, [rel v_int_bias]
    imul rax, rdx
    jo op_binop_mul_int_heap
    ; CPython needs no overflow check here at all -- 30 + 30 fits an int64.
    ; +-2^50 does not, so both the `jo` and the range test are real work.
    ; When the product fits signed int64 but overflows 51-bit SmallInt (e.g.
    ; LCG s * 1103515245), box inline via val_from_i64 instead of deoptimizing
    ; back to BINARY_OP (122), which would immediately re-specialize on the
    ; next iteration and ping-pong on every loop step.
    V_FROM_I64 rax, rdx, .mul_int_box
    VREPLACE2 rax
    DISPATCH_SKIP 1
.mul_int_box:
    PUBLISH_FRAME
    mov rdi, rax
    call val_from_i64
    VREPLACE2 rax
    DISPATCH_SKIP 1
global op_binop_mul_int_heap
op_binop_mul_int_heap:
    mov rdi, [r13 - 16]
    mov rsi, [r13 - 8]
    V_IS_INT rdi, rcx
    jae .mih_l_ok
    V_TEST_PTR rdi, rcx
    ja .mih_deopt
    IS_OBJ_TYPE rdi, int_type
    jne .mih_deopt
.mih_l_ok:
    V_IS_INT rsi, rcx
    jae .mih_r_ok
    V_TEST_PTR rsi, rcx
    ja .mih_deopt
    IS_OBJ_TYPE rsi, int_type
    jne .mih_deopt
.mih_r_ok:
    PUBLISH_FRAME
    call int_mul
    ERR_NULL_JUMP               ; two exact ints: 0 is "too large to represent"
    mov r14, rax
    VPOP rdi
    DECREF_V_VM rdi, rcx
    VPOP rdi
    DECREF_V_VM rdi, rcx
    DISPATCH_S1_SKIP 1
.mih_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_multiply_int

;; ============================================================================
;; op_binary_op_floordiv_int (201) -> nothing; pushes the quotient and dispatches
;;
;; Guard: both TOS and TOS1 must be SmallInt, right != 0.
;; On guard failure: deopt back to BINARY_OP (122).
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
DEF_FUNC_BARE op_binary_op_floordiv_int
    INT_PAIR_OR_DEOPT .fdiv_int_deopt
    sub rax, [rel v_int_bias]
    jz .fdiv_int_deopt          ; zero divisor: let the generic path raise
    sub rdx, [rel v_int_bias]
    mov rcx, rax                ; divisor
    mov rax, rdx                ; dividend
    cqo
    idiv rcx                    ; rax = quotient, rdx = remainder
    ; Floor: the remainder carries the DIVIDEND's sign, so a remainder that
    ; disagrees with the divisor means truncation rounded the wrong way.
    test rdx, rdx
    jz .fdiv_int_exact
    xor rdx, rcx
    jns .fdiv_int_exact         ; same sign -> truncation == floor
    dec rax
.fdiv_int_exact:
    ; -2^50 // -1 is 2^50, one past the immediate range: still range-checked.
    V_FROM_I64 rax, rdx, .fdiv_int_deopt
    VREPLACE2 rax
    DISPATCH_SKIP 1
.fdiv_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_floordiv_int

;; ============================================================================
;; op_compare_op_int (58) -> nothing; pushes the bool and dispatches
;;
;; Guard: both TOS and TOS1 must be SmallInt (tag-based).
;; On guard failure: deopt back to COMPARE_OP (107).
;; ecx = arg, (op << 4) | mask of true outcomes
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================

;; ============================================================================
;; The integer comparison superinstructions (209, 215, 216)
;;
;; These decode nothing.  An integer immediate is `i - 2^50` modulo 2^64, and
;; over i in [-2^50, 2^50) that encoding is strictly increasing as an UNSIGNED
;; 64-bit number without wrapping -- so `cmp` on the two raw Values, read
;; unsigned, already IS the signed comparison of the integers they stand for,
;; with no tag unpacking needed.
;;
;; The answer is then taken branchlessly, after CPython's COMPARISON_BIT
;; (Include/internal/pycore_code.h).  The oparg's low nibble is a mask with
;; one bit per outcome the operator calls true -- 1 unordered, 2 less,
;; 4 greater, 8 equal -- so INT_CMP_BIT turns the flags into the outcome's bit
;; and `test eax, ecx` answers all six operators with no decode of the
;; operator, no table load, no branch, and no indirect-jump BTB entry.
;;
;; The bool is selected with cmov for the same reason: an `i < 1000` whose
;; answer changes once in a loop should not cost a mispredict where a cmov
;; costs nothing.
;; ============================================================================
section .rodata
align 16
;; The table form of the same answer, for the paths that hold the operator
;; index and not the oparg (generic COMPARE_OP, int's richcompare):
;; op*4 + (2*(x>=y) + (x<=y)).  Column 0 is the unordered case, which only a
;; NaN produces.
global int_cmp_result
int_cmp_result:
    db 0, 1, 0, 0               ; PY_LT = 0
    db 0, 1, 0, 1               ; PY_LE = 1
    db 0, 0, 0, 1               ; PY_EQ = 2
    db 1, 1, 1, 0               ; PY_NE = 3  -- 1 in the unordered column,
                                ;   because NaN != anything is the one
                                ;   comparison a NaN answers True
    db 0, 0, 1, 0               ; PY_GT = 4
    db 0, 0, 1, 1               ; PY_GE = 5
section .text.hot

;; ============================================================================
;; op_compare_op_int (58) -> nothing; replaces the pair with a bool
;;
;; ecx = arg, (op << 4) | mask of true outcomes.  Followed by 1 CACHE entry.
;; On guard failure: deopt back to COMPARE_OP (107).
;; ============================================================================
DEF_FUNC_BARE op_compare_op_int
    INT_PAIR_OR_DEOPT .cmp_int_deopt
    ; cmp on the biased Values, read unsigned, is the signed comparison
    cmp rdx, rax
    INT_CMP_BIT                 ; eax = 2 less, 4 greater, 8 equal
    and eax, ecx                ; the oparg carries the mask of true outcomes
    VREPLACE2_BOOL rax, rdx
    DISPATCH_SKIP 1
.cmp_int_deopt:
    ; Rewrite back to COMPARE_OP (107) and re-execute; the operands are
    ; untouched, because nothing was popped.
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_int

;; ============================================================================
;; op_binary_op_and_int (202) -> nothing; pushes the result and dispatches
;;
;; Guard: both operands int immediate.  There is no overflow arm -- see the
;; note on .binop_try_smallint_and above for why a bitwise op on two
;; immediates is always an immediate.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_and_int
    INT_PAIR_OR_DEOPT .and_int_deopt
    mov rcx, [rel v_int_bias]
    sub rax, rcx
    sub rdx, rcx
    and rax, rdx
    add rax, rcx
    VREPLACE2 rax
    DISPATCH_SKIP 1
.and_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_and_int

;; ============================================================================
;; op_binary_op_or_int (203) -> nothing; pushes the result and dispatches
;;
;; Guard: both operands int immediates.  There is no overflow arm -- see the
;; note on .binop_try_smallint_and above for why a bitwise op on two
;; immediates is always an immediate.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_or_int
    INT_PAIR_OR_DEOPT .or_int_deopt
    mov rcx, [rel v_int_bias]
    sub rax, rcx
    sub rdx, rcx
    or rax, rdx
    add rax, rcx
    VREPLACE2 rax
    DISPATCH_SKIP 1
.or_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_or_int

;; ============================================================================
;; op_binary_op_xor_int (204) -> nothing; pushes the result and dispatches
;;
;; Guard: both operands int immediates.  For any immediate v(i) = i + V_INT_BIAS,
;; bits 63..51 are 1, bit 50 is ~sign(i), and bits 49..0 are i[49:0], so
;; v(i) ^ v(j) ^ V_INT_BIAS == v(i ^ j) directly without decoding.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_xor_int
    INT_PAIR_OR_DEOPT .xor_int_deopt
    xor rax, rdx
    xor rax, [rel v_int_bias]
    VREPLACE2 rax
    DISPATCH_SKIP 1
.xor_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_xor_int

;; ============================================================================
;; op_binary_op_remainder_int (205) -> nothing; pushes the result and dispatches
;;
;; Guards: both operands int immediate, and a non-zero divisor -- a zero one
;; deopts so the generic path raises ZeroDivisionError.
;;
;; `idiv` gives C's remainder, which carries the DIVIDEND's sign; Python's
;; carries the DIVISOR's.  A remainder that disagrees with the divisor gets the
;; divisor added.  The magnitude stays below the divisor's, so the answer is
;; still an immediate.
;;
;; INT64_MIN / -1 would fault, but neither operand can be INT64_MIN: an
;; immediate is inside +-2^50.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_remainder_int
    INT_PAIR_OR_DEOPT .mod_int_deopt
    sub rax, [rel v_int_bias]
    jz .mod_int_deopt           ; zero divisor: let the generic path raise
    sub rdx, [rel v_int_bias]
    mov rcx, rax                ; divisor
    mov rax, rdx                ; dividend
    cqo
    idiv rcx
    test rdx, rdx
    jz .mod_int_done
    mov rsi, rdx
    xor rsi, rcx
    jns .mod_int_done
    add rdx, rcx
.mod_int_done:
    ; |result| < |divisor| <= 2^50, so the answer is always an immediate.
    add rdx, [rel v_int_bias]
    VREPLACE2 rdx
    DISPATCH_SKIP 1
.mod_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_remainder_int

;; ============================================================================
;; op_binary_op_lshift_int (206) -> nothing; pushes the result and dispatches
;;
;; Guards: both operands immediates, a shift count in [0, 51), and no bits
;; lost off the top.  A count of 51 or more cannot fit even a left operand of
;; 1, and a negative one raises, so both go to the generic path.
;;
;; The loss check shifts the answer arithmetically back and compares: bits
;; that fell off the top do not come back, and `sar` restores a negative left
;; operand correctly too.  A shift that survives it can still be outside
;; +-2^50, so the immediate range is checked after.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_lshift_int
    INT_PAIR_OR_DEOPT .lsh_int_deopt
    sub rax, [rel v_int_bias]   ; the shift count
    cmp rax, V_INT_SHIFT + 1
    jae .lsh_int_deopt
    sub rdx, [rel v_int_bias]   ; the left operand
    mov rcx, rax
    mov r8, rdx
    shl rdx, cl
    mov rsi, rdx
    sar rsi, cl
    cmp rsi, r8
    jne .lsh_int_deopt          ; bits fell off the top
    V_FROM_I64 rdx, rax, .lsh_int_deopt
    VREPLACE2 rdx
    DISPATCH_SKIP 1
.lsh_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_lshift_int

;; ============================================================================
;; op_binary_op_rshift_int (207) -> nothing; pushes the result and dispatches
;;
;; Guards: both operands immediates and a shift count in [0, 64).  `sar`
;; floors, which is what Python's `>>` does, and the result cannot leave the
;; immediate range because its magnitude never exceeds the left operand's.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_rshift_int
    INT_PAIR_OR_DEOPT .rsh_int_deopt
    sub rax, [rel v_int_bias]   ; the shift count
    cmp rax, 64
    jae .rsh_int_deopt          ; negative (which raises), or 64 and up
    sub rdx, [rel v_int_bias]
    mov rcx, rax
    sar rdx, cl
    add rdx, [rel v_int_bias]
    VREPLACE2 rdx
    DISPATCH_SKIP 1
.rsh_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_rshift_int

;; ============================================================================
;; op_binary_op_power_int (208) -> nothing; pushes the result and dispatches
;;
;; Guards: both operands immediates, a non-negative exponent below 64, and no
;; overflow in the squaring.  A negative exponent answers a float and belongs
;; to the generic path; CPython specializes `**` for nothing at all.
;;
;; The base is squared only while another exponent bit remains, so an overflow
;; in a squaring whose value would never have been used cannot send a result
;; that fitted to GMP.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_power_int
    INT_PAIR_OR_DEOPT .pow_int_deopt
    sub rax, [rel v_int_bias]   ; the exponent
    js .pow_int_deopt
    cmp rax, 64
    jae .pow_int_deopt
    sub rdx, [rel v_int_bias]   ; the base
    mov rsi, rdx                ; b, the running square
    mov rcx, rax                ; e, the remaining exponent
    mov eax, 1                      ; the running result
.pow_int_loop:
    test rcx, rcx
    jz .pow_int_fits
    test cl, 1
    jz .pow_int_square
    imul rax, rsi
    jo .pow_int_deopt
.pow_int_square:
    shr rcx, 1
    jz .pow_int_fits
    imul rsi, rsi
    jo .pow_int_deopt
    jmp .pow_int_loop
.pow_int_fits:
    V_FROM_I64 rax, rdx, .pow_int_deopt
    VREPLACE2 rax
    DISPATCH_SKIP 1
.pow_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_power_int

;; ============================================================================
;; op_binary_op_truediv_int (209) -> nothing; pushes the quotient, a float
;;
;; Guards: both operands immediates and a non-zero divisor.  Both are inside
;; +-2^50, so each converts to a double exactly, and IEEE division of two
;; exact doubles is correctly rounded -- the same answer CPython's
;; long_true_divide reaches by scaling and rounding by hand.  The quotient is
;; between 2^-50 and 2^50 in magnitude, so neither an overflow nor a
;; subnormal is reachable.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_truediv_int
    INT_PAIR_OR_DEOPT .tdiv_int_deopt
    sub rax, [rel v_int_bias]
    jz .tdiv_int_deopt          ; zero divisor: let the generic path raise
    sub rdx, [rel v_int_bias]
    cvtsi2sd xmm0, rdx
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    VREPLACE2 rax
    DISPATCH_SKIP 1
.tdiv_int_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_truediv_int

;; ============================================================================
;; op_compare_op_float (57) -> nothing; pushes the bool and dispatches
;;
;; The float comparison superinstructions (57, 212, 213).
;;
;; op_compare_op had a both-SmallInt arm and nothing else, so a pair of float
;; immediates fell through to the general protocol: float_binop_accepts, then
;; float_compare, which calls float_binop_accepts twice more, fc_wide_int
;; twice and float_to_f64 twice -- about nine calls and four pack/unpack round
;; trips to reach one ucomisd.  It was the only float operation not already
;; ahead of CPython.
;;
;; These read the two Values straight off the stack and guard on the raw
;; high16, so nothing is unpacked into a (payload, tag) pair and re-packed;
;; the deopt is therefore just a rewrite, with the operands still in place.
;;
;; NaN is the one thing the integer forms do not have to think about.
;; `ucomisd` reports unordered as ZF=1, PF=1, CF=1, which read as flags alone
;; is "below or equal".  FLOAT_CMP_BIT turns the flags into one outcome bit
;; and lets the parity flag override it with the unordered bit; the oparg's
;; mask has that bit set only for `!=`, so every other comparison with a NaN
;; is false.
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float
    FLOAT_PAIR_OR_DEOPT_M .cf_deopt
    ucomisd xmm0, xmm1
    FLOAT_CMP_BIT               ; eax = 1 unordered, 2 less, 4 greater, 8 equal
    and eax, ecx                ; the oparg carries the mask of true outcomes
    VREPLACE2_BOOL rax, rdx
    DISPATCH_SKIP 1
.cf_deopt:
    ; Nothing was popped, so there is nothing to put back.
    mov byte [rbx - 2], 107     ; COMPARE_OP
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float

;; ============================================================================
;; Per-opcode fused int compare-and-branch handlers (State 0).
;; Macro-fused cmp + jcc with fallthrough DISPATCH and dedicated taken DISPATCH.
;; ============================================================================
%macro CMP_INT_JUMP_S0 2        ; %1 = handler name, %2 = jcc to take jump
DEF_FUNC_BARE %1
    INT_PAIR_OR_DEOPT %%deopt
    VDROP 2
    cmp rdx, rax
    %2 %%take
    DISPATCH_SKIP 2
%%take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DISPATCH
%%deopt:
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC %1
%endmacro

CMP_INT_JUMP_S0 op_compare_op_int_jump_ae, jae
CMP_INT_JUMP_S0 op_compare_op_int_jump_a,  ja
CMP_INT_JUMP_S0 op_compare_op_int_jump_ne, jne
CMP_INT_JUMP_S0 op_compare_op_int_jump_e,  je
CMP_INT_JUMP_S0 op_compare_op_int_jump_be, jbe
CMP_INT_JUMP_S0 op_compare_op_int_jump_b,  jb

;; ============================================================================
;; Per-opcode fused float compare-and-branch handlers (State 0, NaN-safe).
;; Swapping ucomisd operands to (xmm1, xmm0) for < / <= makes ja/jae false on
;; NaN and jbe/jb true on NaN in a single branch.
;; ============================================================================
%macro CMP_FLOAT_ORD_JUMP_S0 4  ; %1 = name, %2 = lhs xmm, %3 = rhs xmm, %4 = jcc
DEF_FUNC_BARE %1
    FLOAT_PAIR_OR_DEOPT_M %%deopt
    VDROP 2
    ucomisd %2, %3
    %4 %%take
    DISPATCH_SKIP 2
%%take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DISPATCH
%%deopt:
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC %1
%endmacro

CMP_FLOAT_ORD_JUMP_S0 op_compare_op_float_lt_jf, xmm1, xmm0, jbe
CMP_FLOAT_ORD_JUMP_S0 op_compare_op_float_le_jf, xmm1, xmm0, jb
CMP_FLOAT_ORD_JUMP_S0 op_compare_op_float_gt_jf, xmm0, xmm1, jbe
CMP_FLOAT_ORD_JUMP_S0 op_compare_op_float_ge_jf, xmm0, xmm1, jb
CMP_FLOAT_ORD_JUMP_S0 op_compare_op_float_lt_jt, xmm1, xmm0, ja
CMP_FLOAT_ORD_JUMP_S0 op_compare_op_float_le_jt, xmm1, xmm0, jae
CMP_FLOAT_ORD_JUMP_S0 op_compare_op_float_gt_jt, xmm0, xmm1, ja
CMP_FLOAT_ORD_JUMP_S0 op_compare_op_float_ge_jt, xmm0, xmm1, jae

;; ============================================================================
;; op_compare_op_float_ne_jt (233) -> DISPATCH (EQ+JF / NE+JT; NaN jumps)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float_ne_jt
    FLOAT_PAIR_OR_DEOPT_M .cfne_deopt
    VDROP 2
    ucomisd xmm0, xmm1
    jp .cfne_take
    jne .cfne_take
    DISPATCH_SKIP 2
.cfne_take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DISPATCH
.cfne_deopt:
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float_ne_jt

;; ============================================================================
;; op_compare_op_float_eq_jt (234) -> DISPATCH (EQ+JT / NE+JF; NaN falls through)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_float_eq_jt
    FLOAT_PAIR_OR_DEOPT_M .cfeq_deopt
    VDROP 2
    ucomisd xmm0, xmm1
    jp .cfeq_fall
    je .cfeq_take
.cfeq_fall:
    DISPATCH_SKIP 2
.cfeq_take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DISPATCH
.cfeq_deopt:
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_float_eq_jt

;; ============================================================================
;; op_binary_op_inplace_add_unicode (10) -> nothing; appends and dispatches
;;
;; `s = s + t` and `s += t` where s is a local.  Building a new string each
;; time makes an accumulation loop quadratic; appending into the one the local
;; already holds makes it amortized linear, because realloc grows in place
;; when it can.  This is CPython's BINARY_OP_INPLACE_ADD_UNICODE.
;;
;; It swallows the STORE_FAST that follows it, which is what makes the whole
;; thing legal: the local is the only owner left after the stack reference is
;; dropped, so the object can be resized where it stands and the store the
;; STORE_FAST would have done has already happened.
;;
;; Guards, all of them load-bearing:
;;   - both operands are EXACT str.  A subclass may override __add__, and
;;     resizing one would not give it its own type back anyway.
;;   - the next instruction really is the STORE_FAST this was specialized
;;     for, and its local still holds the left operand.  The bytecode can be
;;     reached by a jump, and the specializer only ever saw one path to it.
;;   - refcount is exactly 2: this stack slot and that local, and nothing
;;     else.  `s += s` pushes s twice and so arrives at 3, which is the
;;     answer that keeps it correct.
;;   - ob_hash is -1.  A string that has ever been hashed may be sitting in
;;     some dict's bucket or some set, and the bucket describes bytes that
;;     are about to change.  This one is easy to leave out and impossible to
;;     find afterwards.
;;
;; Followed by 1 CACHE entry, then the 2-byte STORE_FAST: rbx advances by 4.
;; ============================================================================
DEF_FUNC_BARE op_binary_op_inplace_add_unicode
    mov rax, [r13 - 16]         ; left
    mov rdx, [r13 - 8]          ; right
    STR_PAIR_OR_DEOPT rax, rdx, .biau_deopt
    INPLACE_ADD_TARGET_OR_DEOPT rax, .biau_deopt

    ; --- append in place -----------------------------------------------
    ; The right operand has to survive both calls, and r14 is the free
    ; callee-saved handler scratch register.
    PUBLISH_FRAME r8
    mov r14, rdx
    mov rdi, rax
    mov rsi, [rax + PyStrObject.ob_size]
    add rsi, [rdx + PyStrObject.ob_size]
    add rsi, PyStrObject.data + 8       ; header, and the readers' padding
    ; Free any lazily built UTF-8 code-point index before ap_realloc modifies rdi.
    extern str_cp_index_free
    call str_cp_index_free              ; preserves rdi, rsi
    cmp rsi, MEM_ASK
    ja .sai_ask_memory                  ; small ones need not ask
.sai_grow:
    call ap_realloc

    ; realloc may have moved the object, and its header still describes the
    ; string as it was -- which is exactly what the copy offset needs.
    push rax
    push rax                            ; two slots: rsp stays 16-aligned
    mov rcx, [rax + PyStrObject.ob_size]
    lea rdi, [rax + PyStrObject.data + rcx]
    lea rsi, [r14 + PyStrObject.data]
    mov rdx, [r14 + PyStrObject.ob_size]
    call ap_memcpy
    pop rax
    pop rax

    ; Both lengths are additions.  Concatenating whole strings concatenates
    ; their code points, so nothing is rescanned.
    mov rcx, [r14 + PyStrObject.ob_size]
    add [rax + PyStrObject.ob_size], rcx
    mov rcx, [r14 + PyStrObject.ob_length]
    add [rax + PyStrObject.ob_length], rcx
    mov rcx, [rax + PyStrObject.ob_size]
    mov qword [rax + PyStrObject.data + rcx], 0
    ; ob_hash stays -1; the guard above is what says it already was.

    ; The local is the owner and the object may have moved, so it is the local
    ; that has to be rewritten -- which is the store the STORE_FAST would have
    ; made.  Its reference is the same one, relocated: no refcount change.
    movzx ecx, byte [rbx + 3]
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    ; The stack's own reference to the left operand goes away.  It was 2 and
    ; the local holds the other, so this can never reach zero.
    dec dword [rax + PyObject.ob_ref_local]

    sub r13, 16                 ; both operands leave the stack
    DECREF_V_VM r14, rcx
    DISPATCH_SKIP 2         ; the CACHE, and the STORE_FAST just performed

.biau_deopt:
    ; Rewrite to BINARY_OP (122) and re-execute.  Nothing has been popped and
    ; nothing has been written; the guards are all reads.  Rewinding rbx is
    ; safe here for the same reason it is for the int arms: a BINARY_OP
    ; argument is an operator index and is never preceded by EXTENDED_ARG.
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
.sai_ask_memory:
    mov r9, rdi
    mov rdi, rsi
    call mem_fits                       ; preserves all but rax and rcx
    ERR_NULL_JUMP                       ; the operands are the unwinder's to drop
    mov rdi, r9
    jmp .sai_grow
END_FUNC op_binary_op_inplace_add_unicode

;; ============================================================================
;; op_binary_op_add_int_store_fast (219) -> nothing; adds two SmallInts and
;; stores directly into local (skips VPUSH/VPOP and trailing STORE_FAST)
;; ============================================================================
DEF_FUNC_BARE op_binary_op_add_int_store_fast
    INT_PAIR_OR_DEOPT .aisf_deopt
    add rax, rdx
    sub rax, [rel v_int_bias]
    cmp rax, [rel v_int_lo]
    jb .aisf_box
    sub r13, 16
    movzx ecx, byte [rbx + 3]       ; STORE_FAST slot index (after 2B CACHE)
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    add rbx, 4                      ; skip CACHE(2) + STORE_FAST(2)
    DECREF_V_LEAF rdi, r9
    DISPATCH
.aisf_box:
    PUBLISH_FRAME
    sub rax, [rel v_int_bias]
    mov rdi, rax
    call val_from_i64
    sub r13, 16
    movzx ecx, byte [rbx + 3]
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    add rbx, 4
    DECREF_V_LEAF rdi, r9
    DISPATCH
.aisf_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_add_int_store_fast

;; ============================================================================
;; op_binary_op_subtract_int_store_fast (220) -> nothing; subtracts two
;; SmallInts and stores directly into local (skips VPUSH/VPOP + STORE_FAST)
;; ============================================================================
DEF_FUNC_BARE op_binary_op_subtract_int_store_fast
    INT_PAIR_OR_DEOPT .sisf_deopt
    sub rdx, rax
    add rdx, [rel v_int_bias]
    cmp rdx, [rel v_int_lo]
    jb .sisf_box
    sub r13, 16
    movzx ecx, byte [rbx + 3]       ; STORE_FAST slot index (after 2B CACHE)
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]
    mov [r12 + PyFrame.localsplus + rcx*8], rdx
    add rbx, 4                      ; skip CACHE(2) + STORE_FAST(2)
    DECREF_V_LEAF rdi, r9
    DISPATCH
.sisf_box:
    PUBLISH_FRAME rax
    sub rdx, [rel v_int_bias]
    mov rdi, rdx
    call val_from_i64
    sub r13, 16
    movzx ecx, byte [rbx + 3]
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    add rbx, 4
    DECREF_V_LEAF rdi, r9
    DISPATCH
.sisf_deopt:
    mov byte [rbx - 2], 122
    sub rbx, 2
    DISPATCH
END_FUNC op_binary_op_subtract_int_store_fast

;; ============================================================================
;; op_compare_op_str_eq (235) -> DISPATCH_S1 (exact-str == / !=, S0 -> S1)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_str_eq
    mov rdx, [r13 - 16]             ; left
    mov r14, [r13 - 8]              ; right
    V_TEST_PTR rdx, rax
    ja .cse_deopt
    V_TEST_PTR r14, rax
    ja .cse_deopt
    IS_OBJ_TYPE rdx, str_type
    jne .cse_deopt
    IS_OBJ_TYPE r14, str_type
    jne .cse_deopt
    sub r13, 16
    mov r9d, ecx                    ; preserve oparg (bit 3: 1=EQ, 0=NE)
    STR_EQ_CHECK rdx, r14, .cse_eq, .cse_ne
.cse_eq:
    test r9b, 8
    jz .cse_ret_false
.cse_ret_true:
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    lea r14, [rel bool_true]
    DISPATCH_S1_SKIP 1
.cse_ne:
    test r9b, 8
    jz .cse_ret_true
.cse_ret_false:
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    lea r14, [rel bool_false]
    DISPATCH_S1_SKIP 1
.cse_deopt:
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_str_eq

;; ============================================================================
;; op_compare_op_str_ne_jt (236) -> DISPATCH (exact-str EQ+JF / NE+JT)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_str_ne_jt
    mov rdx, [r13 - 16]             ; left
    mov r14, [r13 - 8]              ; right
    V_TEST_PTR rdx, rax
    ja .csne_deopt
    V_TEST_PTR r14, rax
    ja .csne_deopt
    IS_OBJ_TYPE rdx, str_type
    jne .csne_deopt
    IS_OBJ_TYPE r14, str_type
    jne .csne_deopt
    sub r13, 16
    STR_EQ_CHECK rdx, r14, .csne_fall, .csne_take
.csne_fall:
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    DISPATCH_SKIP 2
.csne_take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    DISPATCH
.csne_deopt:
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_str_ne_jt

;; ============================================================================
;; op_compare_op_str_eq_jt (237) -> DISPATCH (exact-str EQ+JT / NE+JF)
;; ============================================================================
DEF_FUNC_BARE op_compare_op_str_eq_jt
    mov rdx, [r13 - 16]             ; left
    mov r14, [r13 - 8]              ; right
    V_TEST_PTR rdx, rax
    ja .cseq_deopt
    V_TEST_PTR r14, rax
    ja .cseq_deopt
    IS_OBJ_TYPE rdx, str_type
    jne .cseq_deopt
    IS_OBJ_TYPE r14, str_type
    jne .cseq_deopt
    sub r13, 16
    STR_EQ_CHECK rdx, r14, .cseq_take, .cseq_fall
.cseq_fall:
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    DISPATCH_SKIP 2
.cseq_take:
    movzx ecx, byte [rbx + 3]
    add rbx, 4
    lea rbx, [rbx + rcx * 2]
    DECREF_OBJ_LEAF rdx, rcx
    DECREF_OBJ_LEAF r14, rcx
    DISPATCH
.cseq_deopt:
    mov byte [rbx - 2], 107
    sub rbx, 2
    DISPATCH
END_FUNC op_compare_op_str_eq_jt
