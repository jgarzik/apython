; pyo/int_truediv.asm - int / int, rounded once
;
; Companion to int.asm (which references int_true_divide as an extern in its
; number table); calls only int_binop_unpack and GMP entry points.
;
; Implements CPython's long_true_divide with single IEEE 754 rounding (avoiding
; the triple rounding of converting both operands to double before dividing).

%include "macros.inc"
%include "object.inc"

ASM_INIT

extern int_binop_unpack
extern exc_ZeroDivisionError_type
extern exc_OverflowError_type
extern __gmpz_init
extern __gmpz_clear
extern __gmpz_set
extern __gmpz_set_si
extern __gmpz_neg
extern __gmpz_cmp
extern __gmpz_cmp_si
extern __gmpz_sizeinbase
extern __gmpz_mul_2exp
extern __gmpz_fdiv_q_2exp
extern __gmpz_fdiv_r_2exp
extern __gmpz_tdiv_qr
extern __gmpz_setbit
extern __gmpz_tstbit
extern __gmpz_add_ui
extern __gmpz_get_d
extern ldexp

section .text

;; ============================================================================
;; True divide: int_true_divide(PyObject *a, PyObject *b) -> rax = Value (float)
;; int / int always returns float in Python, and the float is CORRECTLY
;; ROUNDED: the exact rational quotient rounded once, half to even, which is
;; what CPython's long_true_divide computes.
;; Fails: 0
;; ============================================================================
ITD_LTAG   equ 8
ITD_SIGN   equ 16
ITD_SHIFT  equ 24
ITD_DROP   equ 32
ITD_RESULT equ 40
ITD_A      equ 64              ; mpz_t, 16 bytes each
ITD_B      equ 80
ITD_Q      equ 96
ITD_R      equ 112
ITD_FRAME  equ 136             ; + 3 pushes = 160, 16-aligned
DEF_FUNC int_true_divide, ITD_FRAME
    ; This one never called int_unwrap at all, so an int subclass or a compact
    ; heap int on either side took the GMP path unnecessarily; routing through
    ; int_binop_unpack fixes that as well as rejecting foreign operands.
    push rbx
    push r12
    push r13
    call int_binop_unpack       ; rdi/edx = left, rsi/ecx = right, both ints
    test eax, eax
    jnz .itd_operands_ok
    xor eax, eax                ; NULL Value = NotImplemented
    pop r13
    pop r12
    pop rbx
    leave
    ret

.itd_operands_ok:
    ; ---- register tier: |a| < 2^128, 0 < |b| < 2^64, a != 0 ------------------
    ; CPython's long_true_divide in registers.  The dividend is shifted so the
    ; quotient has 55 or 56 bits, one `div` produces it, and the two or three
    ; extra bits round it half-to-even with the remainder as the sticky bit.
    ; Nothing here can overflow or go subnormal: the exponent is within +-128.
    ; rdi, rsi, edx and ecx stay untouched until the tier is committed to.
    cmp ecx, INT_KIND_I64
    jne .itd_t_b_heap
    mov r9, rsi
    mov r11, rsi
    sar r11, 63                 ; b's sign mask
    xor r9, r11
    sub r9, r11                 ; |b|
    jmp .itd_t_have_b
.itd_t_b_heap:
    movsxd rax, dword [rsi + PyIntObject.size]
    mov r11, rax
    sar r11, 63
    xor rax, r11
    sub rax, r11
    cmp rax, 1
    jne .itd_general
    INT_OBJ_LIMBS r9, rsi
    mov r9, [r9]
.itd_t_have_b:
    test r9, r9
    jz .itd_general             ; division by zero is reported below
    cmp edx, INT_KIND_I64
    jne .itd_t_a_heap
    mov rax, rdi
    mov r10, rdi
    sar r10, 63                 ; a's sign mask
    xor rax, r10
    sub rax, r10                ; |a|
    xor r8d, r8d
    jmp .itd_t_have_a
.itd_t_a_heap:
    movsxd rax, dword [rdi + PyIntObject.size]
    mov r10, rax
    sar r10, 63
    xor rax, r10
    sub rax, r10
    jz .itd_general
    cmp rax, 2
    ja .itd_general
    INT_OBJ_LIMBS r8, rdi
    cmp rax, 2
    mov rax, [r8]
    jne .itd_t_a_one
    mov r8, [r8 + 8]
    jmp .itd_t_have_a
.itd_t_a_one:
    xor r8d, r8d
.itd_t_have_a:
    test rax, rax
    jnz .itd_t_go
    test r8, r8
    jz .itd_general             ; 0 / b keeps the divisor's sign: below
.itd_t_go:
    xor r10, r11                ; the quotient's sign mask
    test r8, r8
    jz .itd_t_bits_lo
    bsr rcx, r8
    add ecx, 65
    jmp .itd_t_bits
.itd_t_bits_lo:
    bsr rcx, rax
    inc ecx
.itd_t_bits:
    bsr rdx, r9
    inc edx
    sub ecx, edx
    sub ecx, 55                 ; shift = bits(a) - bits(b) - 55, in [-118, 72]
    mov esi, ecx
    xor edi, edi                ; inexact
    test ecx, ecx
    jg .itd_t_right
    neg ecx
    cmp ecx, 64
    jb .itd_t_left_small
    mov r8, rax                 ; 64 or more: a had no high limb
    shl r8, cl
    xor eax, eax
    jmp .itd_t_div
.itd_t_left_small:
    shld r8, rax, cl
    shl rax, cl
    jmp .itd_t_div
.itd_t_right:
    cmp ecx, 64
    jb .itd_t_right_small
    test rax, rax
    setnz dil
    mov rax, r8
    shr rax, cl
    mov rdx, rax
    shl rdx, cl
    cmp rdx, r8
    setne dl
    or dil, dl
    xor r8d, r8d
    jmp .itd_t_div
.itd_t_right_small:
    mov edx, 1
    shl rdx, cl
    dec rdx
    test rax, rdx
    setnz dil
    shrd rax, r8, cl
    shr r8, cl
.itd_t_div:
    mov rdx, r8
    div r9                      ; the quotient is below 2^56, so this cannot trap
    test rdx, rdx
    setnz dl
    or dil, dl
    bsr rcx, rax
    sub ecx, 53                 ; extra bits - 1: 1 or 2
    mov edx, 1
    shl rdx, cl                 ; mask, the half bit
    or rax, rdi
    test rax, rdx
    jz .itd_t_rounded
    lea rcx, [rdx + rdx*2 - 1]
    test rax, rcx
    jz .itd_t_rounded
    add rax, rdx
.itd_t_rounded:
    lea rcx, [rdx + rdx - 1]
    not rcx
    and rax, rcx
    cvtsi2sd xmm0, rax
    add esi, 1023
    shl rsi, 52
    movq xmm1, rsi              ; 2^shift
    mulsd xmm0, xmm1
    movq rax, xmm0
    shl r10, 63
    xor rax, r10
    V_FROM_F64 rax, rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.itd_general:
    mov rbx, rdi                ; left
    mov r12, rsi                ; right
    mov r13d, ecx               ; right tag
    mov [rbp - ITD_LTAG], rdx

    ; --- both operands into mpz_t, whatever they arrived as -------------
    lea rdi, [rbp - ITD_A]
    call __gmpz_init wrt ..plt
    lea rdi, [rbp - ITD_B]
    call __gmpz_init wrt ..plt
    lea rdi, [rbp - ITD_Q]
    call __gmpz_init wrt ..plt
    lea rdi, [rbp - ITD_R]
    call __gmpz_init wrt ..plt

    cmp qword [rbp - ITD_LTAG], INT_KIND_I64
    jne .itd_a_heap
    lea rdi, [rbp - ITD_A]
    mov rsi, rbx
    call __gmpz_set_si wrt ..plt
    jmp .itd_have_a
.itd_a_heap:
    lea rdi, [rbp - ITD_A]
    lea rsi, [rbx + PyIntObject.mpz]
    call __gmpz_set wrt ..plt
.itd_have_a:
    cmp r13d, INT_KIND_I64
    jne .itd_b_heap
    lea rdi, [rbp - ITD_B]
    mov rsi, r12
    call __gmpz_set_si wrt ..plt
    jmp .itd_have_b
.itd_b_heap:
    lea rdi, [rbp - ITD_B]
    lea rsi, [r12 + PyIntObject.mpz]
    call __gmpz_set wrt ..plt
.itd_have_b:

    ; --- zero divisor, and a zero dividend ------------------------------
    lea rdi, [rbp - ITD_B]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    jz .itd_divzero

    ; The sign of the answer, and then both operands made positive: the
    ; rounding below is about magnitudes.  The divisor's sign is taken first,
    ; because a zero dividend still carries it: 0 / -1 is -0.0.
    xor r13d, r13d              ; 0 = positive
    lea rdi, [rbp - ITD_B]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    jns .itd_b_pos
    mov r13d, 1
    lea rdi, [rbp - ITD_B]
    lea rsi, [rbp - ITD_B]
    call __gmpz_neg wrt ..plt
.itd_b_pos:
    lea rdi, [rbp - ITD_A]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    js .itd_a_neg
    mov [rbp - ITD_SIGN], r13
    jnz .itd_a_pos
    jmp .itd_zero
.itd_a_neg:
    xor r13d, 1
    mov [rbp - ITD_SIGN], r13
    lea rdi, [rbp - ITD_A]
    lea rsi, [rbp - ITD_A]
    call __gmpz_neg wrt ..plt
.itd_a_pos:

    ; --- one rounding, and it is here -----------------------------------
    ;
    ; CPython's long_true_divide computes the quotient of the two exact
    ; integers to a few bits more than a mantissa and rounds once (avoiding
    ; the triple rounding of two __gmpz_get_d truncations plus a double divide):
    ; shift the numerator until the quotient has 55 bits, divide exactly, fold
    ; the remainder into the low bit as a sticky bit, and round half to even.
    lea rdi, [rbp - ITD_A]
    mov esi, 2
    call __gmpz_sizeinbase wrt ..plt
    mov rbx, rax                ; bits in a
    lea rdi, [rbp - ITD_B]
    mov esi, 2
    call __gmpz_sizeinbase wrt ..plt
    mov r12, rax                ; bits in b

    ; shift = 55 - (abits - bbits)
    mov rax, rbx
    sub rax, r12
    mov ecx, 55
    sub rcx, rax
    mov [rbp - ITD_SHIFT], rcx
    test rcx, rcx
    jle .itd_shift_den

    lea rdi, [rbp - ITD_A]
    lea rsi, [rbp - ITD_A]
    mov rdx, rcx
    call __gmpz_mul_2exp wrt ..plt
    jmp .itd_divide
.itd_shift_den:
    neg rcx
    lea rdi, [rbp - ITD_B]
    lea rsi, [rbp - ITD_B]
    mov rdx, rcx
    call __gmpz_mul_2exp wrt ..plt
.itd_divide:
    lea rdi, [rbp - ITD_Q]
    lea rsi, [rbp - ITD_R]
    lea rdx, [rbp - ITD_A]
    lea rcx, [rbp - ITD_B]
    call __gmpz_tdiv_qr wrt ..plt

    ; A non-zero remainder is everything below the last bit of the quotient,
    ; and the low bit of a 55-bit quotient is two places below the mantissa,
    ; so setting it is a sticky that cannot change a representable answer.
    lea rdi, [rbp - ITD_R]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    jz .itd_exact
    ; mpz_setbit takes the number and a BIT INDEX, not a destination and a
    ; source: passing three arguments made the source pointer the index.
    lea rdi, [rbp - ITD_Q]
    xor esi, esi
    call __gmpz_setbit wrt ..plt
.itd_exact:

    ; --- round the quotient to 53 bits, half to even --------------------
    lea rdi, [rbp - ITD_Q]
    mov esi, 2
    call __gmpz_sizeinbase wrt ..plt
    sub rax, 53
    mov [rbp - ITD_DROP], rax
    jle .itd_no_drop

    ; hi = q >> drop, and what is left decides the rounding.
    lea rdi, [rbp - ITD_R]
    lea rsi, [rbp - ITD_Q]
    mov rdx, [rbp - ITD_DROP]
    call __gmpz_fdiv_r_2exp wrt ..plt       ; the dropped bits
    lea rdi, [rbp - ITD_Q]
    lea rsi, [rbp - ITD_Q]
    mov rdx, [rbp - ITD_DROP]
    call __gmpz_fdiv_q_2exp wrt ..plt

    ; half = 1 << (drop - 1)
    lea rdi, [rbp - ITD_A]
    mov esi, 1
    call __gmpz_set_si wrt ..plt
    lea rdi, [rbp - ITD_A]
    lea rsi, [rbp - ITD_A]
    mov rdx, [rbp - ITD_DROP]
    dec rdx
    call __gmpz_mul_2exp wrt ..plt

    lea rdi, [rbp - ITD_R]
    lea rsi, [rbp - ITD_A]
    call __gmpz_cmp wrt ..plt
    test eax, eax
    js .itd_no_drop             ; below half: the quotient stands
    jnz .itd_round_up
    ; Exactly half: up only when that makes the last bit even.
    lea rdi, [rbp - ITD_Q]
    xor esi, esi
    call __gmpz_tstbit wrt ..plt
    test eax, eax
    jz .itd_no_drop
.itd_round_up:
    lea rdi, [rbp - ITD_Q]
    lea rsi, [rbp - ITD_Q]
    mov edx, 1
    call __gmpz_add_ui wrt ..plt
.itd_no_drop:

    ; --- assemble: q * 2 ** (drop - shift) ------------------------------
    lea rdi, [rbp - ITD_Q]
    call __gmpz_get_d wrt ..plt     ; exact: q has at most 54 bits by here
    mov rax, [rbp - ITD_DROP]
    test rax, rax
    jns .itd_have_drop
    xor eax, eax                    ; a negative drop meant no shift at all
.itd_have_drop:
    sub rax, [rbp - ITD_SHIFT]
    mov edi, eax
    extern ldexp
    call ldexp wrt ..plt
    movq rax, xmm0
    mov [rbp - ITD_RESULT], rax

    ; Infinity here is an overflow, not an answer: CPython raises rather than
    ; hand back a float that is not the quotient.
    mov rax, [rbp - ITD_RESULT]
    mov rcx, 0x7FFFFFFFFFFFFFFF
    and rax, rcx
    mov rcx, 0x7FF0000000000000
    cmp rax, rcx
    jae .itd_overflow

    mov rax, [rbp - ITD_SIGN]
    test rax, rax
    jz .itd_signed
    mov rax, [rbp - ITD_RESULT]
    btc rax, 63
    mov [rbp - ITD_RESULT], rax
.itd_signed:
    call itd_clear
    mov rax, [rbp - ITD_RESULT]
    V_FROM_F64 rax, rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.itd_zero:
    call itd_clear
    xor eax, eax
    cmp qword [rbp - ITD_SIGN], 0
    je .itd_zero_signed
    mov rax, 0x8000000000000000     ; -0.0, which 0 / -1 is
.itd_zero_signed:
    V_FROM_F64 rax, rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.itd_overflow:
    call itd_clear
    extern exc_OverflowError_type
    extern set_exception
    SET_EXC exc_OverflowError_type, "integer division result too large for a float"
    pop r13
    pop r12
    pop rbx
    leave
    ret

.itd_divzero:
    call itd_clear
    SET_EXC exc_ZeroDivisionError_type, "division by zero"
    pop r13
    pop r12
    pop rbx
    leave
    ret

;; The four mpz_t this frame owns.  A local rather than a function, because it
;; addresses the caller's frame.
itd_clear:
    push rax
    sub rsp, 8
    lea rdi, [rbp - ITD_A]
    call __gmpz_clear wrt ..plt
    lea rdi, [rbp - ITD_B]
    call __gmpz_clear wrt ..plt
    lea rdi, [rbp - ITD_Q]
    call __gmpz_clear wrt ..plt
    lea rdi, [rbp - ITD_R]
    call __gmpz_clear wrt ..plt
    add rsp, 8
    pop rax
    ret
END_FUNC int_true_divide
