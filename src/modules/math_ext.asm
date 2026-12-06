; math_ext.asm - Additional math module functions split out from math.asm
; (math_pow, math_nextafter with steps=1, math_ldexp).

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "threadstate.inc"

ASM_INIT

extern pow
extern ldexp
extern __gmpz_cmp_si
extern __gmpz_fits_ulong_p
extern __gmpz_get_ui
extern __gmpz_fits_slong_p
extern __gmpz_get_si

extern math_to_double
extern math_ret_1
extern math_ret_2
extern math_set_arity2
extern float_from_f64
extern obj_as_index_object
extern int_unwrap
extern obj_decref
extern set_type_error_with_name
extern set_exception
extern ap_strcmp
extern none_singleton
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_OverflowError_type
extern mm_absmask
extern mm_signbit
extern mm_inf
extern mm_n_pow
extern mm_n_nextafter
extern mm_n_ldexp

;; ============================================================================
;; math_pow(x, y) -> x**y (float).  Pole at x == 0, finite y < 0 is ValueError.
;; Fails: 0
;; ============================================================================
MPW_X     equ 8
MPW_Y     equ 16
MPW_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
global math_pow
DEF_FUNC math_pow, MPW_FRAME
    NO_KEYWORDS_RET "math.pow() takes no keyword arguments", .mpw_fail
    cmp rsi, 2
    jne .mpw_args
    push rdi
    sub rsp, 8
    mov rdi, [rdi]
    call math_to_double
    ERR_M1 .mpw_fail
    test eax, eax
    jz .mpw_type0
    movsd [rbp - MPW_X], xmm0
    mov rdi, [rsp + 8]
    mov rdi, [rdi + 8]
    call math_to_double
    ERR_M1 .mpw_fail
    test eax, eax
    jz .mpw_type1
    add rsp, 16
    movsd [rbp - MPW_Y], xmm0
    movsd xmm1, [rbp - MPW_X]
    pxor xmm2, xmm2
    ucomisd xmm1, xmm2
    jp .mpw_call
    jne .mpw_call
    ucomisd xmm0, xmm2
    jp .mpw_call
    jae .mpw_call
    movapd xmm2, xmm0
    andpd xmm2, [rel mm_absmask]
    ucomisd xmm2, [rel mm_inf]
    je .mpw_call
    SET_EXC exc_ValueError_type, "math domain error"
    xor eax, eax
    leave
    ret
.mpw_call:
    movsd xmm0, [rbp - MPW_X]
    movsd xmm1, [rbp - MPW_Y]
    and rsp, -16
    call pow wrt ..plt
    movsd xmm1, [rbp - MPW_X]
    movsd xmm2, [rbp - MPW_Y]
    call math_ret_2             ; err: tail-propagates return value (0 on error)
    leave
    ret
.mpw_type0:
    mov rsi, [rsp + 8]
    mov rsi, [rsi]
    jmp .mpw_type
.mpw_type1:
    mov rsi, [rsp + 8]
    mov rsi, [rsi + 8]
.mpw_type:
    CSTRING rdi, `must be real number, not \x01`
    call set_type_error_with_name
    jmp .mpw_fail
.mpw_args:
    lea rdi, [rel mm_n_pow]
    call math_set_arity2
.mpw_fail:
    xor eax, eax
    leave
    ret
END_FUNC math_pow

;; ============================================================================
;; math_nextafter(x, y, *, steps=None) -> IEEE-754 float stepped toward y
;; Fails: 0
;; ============================================================================
MNA_X     equ 8
MNA_Y     equ 16
MNA_STEPS equ 24
MNA_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global math_nextafter
DEF_FUNC math_nextafter, MNA_FRAME
    mov qword [rbp - MNA_STEPS], 0
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .mna_no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp qword [rax + PyTupleObject.ob_size], 1
    jne .mna_bad_kw
    cmp rsi, 3
    jne .mna_args
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rcx, [rcx]
    push rdi
    push rsi
    lea rdi, [rcx + PyStrObject.data]
    CSTRING rsi, "steps"
    call ap_strcmp
    pop rsi
    pop rdi
    test eax, eax
    jnz .mna_bad_kw
    mov rcx, [rdi + 16]
    mov [rbp - MNA_STEPS], rcx
    jmp .mna_parse_xy
.mna_no_kw:
    cmp rsi, 2
    jne .mna_args
.mna_parse_xy:
    push rdi
    sub rsp, 8
    mov rdi, [rdi]
    call math_to_double
    ERR_M1 .mna_fail
    test eax, eax
    jz .mna_type0
    movsd [rbp - MNA_X], xmm0
    mov rdi, [rsp + 8]
    mov rdi, [rdi + 8]
    call math_to_double
    ERR_M1 .mna_fail
    test eax, eax
    jz .mna_type1
    add rsp, 16
    movsd [rbp - MNA_Y], xmm0

    mov rdi, [rbp - MNA_STEPS]
    test rdi, rdi
    jz .mna_steps_one
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .mna_steps_one
    call obj_as_index_object
    ERR_NULL .mna_fail
    V_IS_INT rax, rcx
    jae .mna_steps_small
    mov [rbp - MNA_STEPS], rax
    lea rdi, [rax + PyIntObject.mpz]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    js .mna_steps_neg_drop
    jz .mna_steps_zero_drop
    mov rdi, [rbp - MNA_STEPS]
    lea rdi, [rdi + PyIntObject.mpz]
    call __gmpz_fits_ulong_p wrt ..plt
    test eax, eax
    jz .mna_steps_huge_drop
    mov rdi, [rbp - MNA_STEPS]
    lea rdi, [rdi + PyIntObject.mpz]
    call __gmpz_get_ui wrt ..plt
    push rax
    sub rsp, 8
    mov rdi, [rbp - MNA_STEPS]
    call obj_decref
    add rsp, 8
    pop r8
    jmp .mna_have_steps
.mna_steps_huge_drop:
    mov rdi, [rbp - MNA_STEPS]
    call obj_decref
    mov r8, -1
    jmp .mna_have_steps
.mna_steps_zero_drop:
    mov rdi, [rbp - MNA_STEPS]
    call obj_decref
    xor r8d, r8d
    jmp .mna_have_steps
.mna_steps_neg_drop:
    mov rdi, [rbp - MNA_STEPS]
    call obj_decref
    jmp .mna_steps_neg
.mna_steps_small:
    V_TO_I64 rax
    test rax, rax
    js .mna_steps_neg
    mov r8, rax
    jmp .mna_have_steps
.mna_steps_one:
    mov r8d, 1
.mna_have_steps:
    movsd xmm0, [rbp - MNA_X]
    movsd xmm1, [rbp - MNA_Y]
    test r8, r8
    jz .mna_ret_x
    ucomisd xmm0, xmm1
    jp .mna_ret_nan
    je .mna_ret_y
    movq rax, xmm0
    mov rcx, 0x7FFFFFFFFFFFFFFF
    mov rdx, rax
    and rdx, rcx
    test rax, rax
    jns .mna_ix_ok
    neg rdx
.mna_ix_ok:
    mov r9, rdx
    movq rax, xmm1
    mov rdx, rax
    and rdx, rcx
    test rax, rax
    jns .mna_iy_ok
    neg rdx
.mna_iy_ok:
    mov r10, rdx
    cmp r10, r9
    jg .mna_step_up
    mov rax, r9
    sub rax, r10
    cmp r8, rax
    ja .mna_ret_y
    sub r9, r8
    test r9, r9
    jg .mna_emit_pos
    jl .mna_emit_neg
    xor eax, eax
    jmp .mna_emit_bits
.mna_step_up:
    mov rax, r10
    sub rax, r9
    cmp r8, rax
    ja .mna_ret_y
    add r9, r8
    test r9, r9
    jg .mna_emit_pos
    jl .mna_emit_neg
    mov rax, 0x8000000000000000
    jmp .mna_emit_bits
.mna_emit_pos:
    mov rax, r9
    jmp .mna_emit_bits
.mna_emit_neg:
    mov rax, r9
    neg rax
    mov rcx, 0x8000000000000000
    or rax, rcx
.mna_emit_bits:
    movq xmm0, rax
    call float_from_f64
    leave
    ret
.mna_ret_nan:
    addsd xmm0, xmm1
    call float_from_f64
    leave
    ret
.mna_ret_y:
    movsd xmm0, xmm1
.mna_ret_x:
    call float_from_f64
    leave
    ret
.mna_steps_neg:
    SET_EXC exc_ValueError_type, "steps must be a non-negative integer"
    jmp .mna_fail
.mna_bad_kw:
    SET_EXC exc_TypeError_type, "nextafter() got an unexpected keyword argument"
    jmp .mna_fail
.mna_type0:
    mov rsi, [rsp + 8]
    mov rsi, [rsi]
    jmp .mna_type
.mna_type1:
    mov rsi, [rsp + 8]
    mov rsi, [rsi + 8]
.mna_type:
    CSTRING rdi, `must be real number, not \x01`
    call set_type_error_with_name
    jmp .mna_fail
.mna_args:
    lea rdi, [rel mm_n_nextafter]
    call math_set_arity2
.mna_fail:
    xor eax, eax
    leave
    ret
END_FUNC math_nextafter

;; ============================================================================
;; math_ldexp(x, i) -> x * 2**i.  The exponent is an integer, not a double.
;; Fails: 0
;; ============================================================================
MLD_X     equ 8
MLD_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
global math_ldexp
DEF_FUNC math_ldexp, MLD_FRAME
    NO_KEYWORDS_RET "math.ldexp() takes no keyword arguments", .mld_fail
    cmp rsi, 2
    jne .mld_args
    push rdi
    sub rsp, 8
    mov rdi, [rdi]
    call math_to_double
    ERR_M1 .mld_fail
    test eax, eax
    jz .mld_type
    movsd [rbp - MLD_X], xmm0
    add rsp, 8
    pop rdi
    mov rdi, [rdi + 8]
    call int_unwrap
    cmp edx, INT_KIND_NONE
    je .mld_exp_type
    movsd xmm0, [rbp - MLD_X]
    pxor xmm1, xmm1
    ucomisd xmm0, xmm1
    jp .mld_ret_x
    je .mld_ret_x
    movapd xmm1, xmm0
    andpd xmm1, [rel mm_absmask]
    ucomisd xmm1, [rel mm_inf]
    je .mld_ret_x

    cmp edx, INT_KIND_I64
    je .mld_have_exp
    ; INT_KIND_GMP: rdi = PyIntObject* (borrowed)
    push rdi
    sub rsp, 8
    lea rdi, [rdi + PyIntObject.mpz]
    call __gmpz_fits_slong_p wrt ..plt
    test eax, eax
    jz .mld_huge_heap_exp
    mov rdi, [rsp + 8]
    lea rdi, [rdi + PyIntObject.mpz]
    call __gmpz_get_si wrt ..plt
    add rsp, 16
    mov rdi, rax
    jmp .mld_have_exp
.mld_huge_heap_exp:
    mov rdi, [rsp + 8]
    lea rdi, [rdi + PyIntObject.mpz]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    add rsp, 16
    test eax, eax
    js .mld_underflow
    jmp .mld_overflow
.mld_ret_x:
    movsd xmm0, [rbp - MLD_X]
    call float_from_f64
    leave
    ret
.mld_have_exp:
    mov rsi, rdi
    cmp rsi, 2147483647
    jg .mld_overflow
    cmp rsi, -2147483648
    jl .mld_underflow
    movsd xmm0, [rbp - MLD_X]
    and rsp, -16
    call ldexp wrt ..plt
    movsd xmm1, [rbp - MLD_X]
    mov edi, 1
    call math_ret_1             ; err: tail-propagates return value (0 on error)
    leave
    ret

.mld_underflow:
    movsd xmm0, [rbp - MLD_X]
    andpd xmm0, [rel mm_signbit]
    call float_from_f64
    leave
    ret

.mld_exp_type:
    FAIL exc_TypeError_type, "Expected an int as second argument to ldexp.", .mld_fail
.mld_overflow:
    FAIL exc_OverflowError_type, "math range error", .mld_fail
.mld_type:
    mov rsi, [rsp + 8]
    mov rsi, [rsi]
    CSTRING rdi, `must be real number, not \x01`
    call set_type_error_with_name
    jmp .mld_fail
.mld_args:
    lea rdi, [rel mm_n_ldexp]
    call math_set_arity2
.mld_fail:
    xor eax, eax
    leave
    ret
END_FUNC math_ldexp
