; cmath.asm - the `cmath` module: the math functions over complex numbers.
;
; The same shape as src/modules/math.asm, which is the file to read first: one
; funnel that turns an argument into two doubles, one that turns the result
; back, and a macro for the functions of one complex number.  The numeric work
; is cmathfun.asm's, which reports an error in eax.

%include "macros.inc"
%include "object.inc"
%include "cmathfun.inc"
%include "clinic.inc"

extern cf_acos
extern cf_acosh
extern cf_asin
extern cf_asinh
extern cf_atan
extern cf_atanh
extern cf_cos
extern cf_cosh
extern cf_exp
extern cf_log
extern cf_log10
extern cf_rect
extern cf_sin
extern cf_sinh
extern cf_sqrt
extern cf_tan
extern cf_tanh
extern clinic_bind
extern dict_new
extern dict_set
extern module_new
extern obj_decref
extern str_from_cstr_heap
extern builtin_func_new
extern complex_from_doubles
extern complex_to_parts
extern complex_type
extern float_from_f64
extern bool_true
extern bool_false
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_OverflowError_type
extern exc_format
extern math_to_double

section .text

CM1_PARTS equ 16            ; the two doubles, ascending
CM1_ARG   equ 24            ; the argument, for the message
CM1_OK    equ 32            ; complex_to_parts' verdict, across the release
CM1_TMP   equ 40            ; whatever __complex__ answered, owned
CM1_FRAME equ 48            ; + 0 pushes = 48, 16-aligned

;; ============================================================================
;; cm_to_parts(rdi = a Value, rsi = two doubles out)
;;   -> rax = 1 on success, 0 when it is not a number at all
;; Fails: -1
;;
;; complex_to_parts widened by the protocol CPython's cmath uses: __complex__
;; first, then __float__ or __index__, which is what lets it take a Decimal or
;; a Fraction.  Three answers, not two: 0 leaves the wording to the caller,
;; which knows the function's name, and -1 is an exception already pending --
;; a __complex__, __float__ or __index__ that raised, or a __complex__ that
;; answered something other than a complex, which CPython reports by name.
;; ============================================================================
DEF_FUNC_LOCAL cm_to_parts, CM1_FRAME
    mov [rbp - CM1_ARG], rdi
    mov [rbp - CM1_OK], rsi
    call complex_to_parts
    test eax, eax
    jnz .ctp_done

    mov rdi, [rbp - CM1_ARG]
    CSTRING rsi, "__complex__"
    extern dunder_call_1
    call dunder_call_1          ; err: 0, absent or raised, goes to .ctp_try_real
    test rax, rax
    jz .ctp_try_real
    mov [rbp - CM1_TMP], rax
    V_TEST_PTR rax, rcx
    ja .ctp_bad_complex
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel complex_type]
    cmp rcx, rdx
    je .ctp_is_complex
    mov rdi, rcx
    mov rsi, rdx
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .ctp_bad_complex
.ctp_is_complex:
    mov rdi, [rbp - CM1_TMP]
    mov rsi, [rbp - CM1_OK]
    call complex_to_parts
    test eax, eax
    jz .ctp_bad_complex                 ; it names the type, so before the release
    mov rdi, [rbp - CM1_TMP]
    DECREF_V rdi, rcx
    mov eax, 1
    jmp .ctp_done

.ctp_try_real:
    ; __complex__ is absent -- or it raised, and 0 is the answer to both.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .ctp_fail
    ; math_to_double is the real-number funnel: __float__, then __index__.
    mov rdi, [rbp - CM1_ARG]
    call math_to_double
    ERR_M1 .ctp_fail
    test eax, eax
    jz .ctp_no
    mov rcx, [rbp - CM1_OK]
    movsd [rcx], xmm0
    xorpd xmm0, xmm0
    movsd [rcx + 8], xmm0
    mov eax, 1
.ctp_done:
    leave
    ret
.ctp_no:
    xor eax, eax
    leave
    ret

.ctp_bad_complex:
    ; CPython names what came back, not what went in.
    mov rsi, [rbp - CM1_TMP]
    CSTRING rdi, `__complex__ returned non-complex (type \x01)`
    extern set_type_error_with_name
    call set_type_error_with_name
    mov rdi, [rbp - CM1_TMP]
    DECREF_V rdi, rcx
.ctp_fail:
    mov rax, -1
    leave
    ret
END_FUNC cm_to_parts

;; ============================================================================
;; cm_arg1(rdi = args, rsi = nargs, rdx = the name for the message)
;;   -> xmm0 = the real part, xmm1 = the imaginary part, rax = 0
;; Fails: -1
;;
;; The wrong arity and an argument that is not a number are both refused here.
;; ============================================================================
DEF_FUNC_LOCAL cm_arg1, CM1_FRAME
    cmp rsi, 1
    jne .cm1_arity
    mov rdi, [rdi]
    mov [rbp - CM1_ARG], rdi
    lea rsi, [rbp - CM1_PARTS]
    call cm_to_parts
    ERR_M1 .cm1_fail
    test eax, eax
    jz .cm1_type
    movsd xmm0, [rbp - CM1_PARTS]
    movsd xmm1, [rbp - CM1_PARTS + 8]
    xor eax, eax
    leave
    ret
.cm1_type:
    ; The same sentence math.asm raises, and CPython's cmath raises it too.
    mov rsi, [rbp - CM1_ARG]
    CSTRING rdi, `must be real number, not \x01`
    call set_type_error_with_name
    jmp .cm1_fail
.cm1_arity:
    CSTRING rdi, "cmath function takes exactly one argument ("
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
.cm1_fail:
    mov rax, -1
    leave
    ret
END_FUNC cm_arg1

;; ============================================================================
;; cm_result(xmm0, xmm1 = a result, eax = CF_E*) -> rax = it as a complex Value
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL cm_result
    test eax, eax
    jnz .error
    call complex_from_doubles
    leave
    ret
.error:
    cmp eax, CF_ERANGE
    je .range
    FAIL exc_ValueError_type, "math domain error", .fail
.range:
    SET_EXC exc_OverflowError_type, "math range error"
.fail:
    RET_NULL
    leave
    ret
END_FUNC cm_result

; CMATH_UNARY name -- cmath.name(z) over cf_name
%macro CMATH_UNARY 1
DEF_FUNC cmath_%1
    lea rdx, [rel cm_n_%1]
    call cm_arg1
    ERR_M1 %%fail
    call cf_%1
    call cm_result              ; err: its 0 is this function's 0
    leave
    ret
%%fail:
    xor eax, eax
    leave
    ret
END_FUNC cmath_%1
%endmacro

CMATH_UNARY sqrt
CMATH_UNARY exp
CMATH_UNARY log10
CMATH_UNARY acos
CMATH_UNARY asin
CMATH_UNARY atan
CMATH_UNARY cos
CMATH_UNARY sin
CMATH_UNARY tan
CMATH_UNARY acosh
CMATH_UNARY asinh
CMATH_UNARY atanh
CMATH_UNARY cosh
CMATH_UNARY sinh
CMATH_UNARY tanh

;; ============================================================================
;; cmath_log(rdi = args, rsi = nargs) -> rax = cmath.log(z[, base]), a Value
;; Fails: 0
;;
;; With a base, the quotient of two logarithms.  An error in the first is then
;; forgotten, which is what CPython's reset of errno comes to: log(0, 2) is an
;; infinity.
;; ============================================================================
CML_Z     equ 16
CML_B     equ 32
CML_ARGS  equ 40
CML_N     equ 48
CML_CODE  equ 56
CML_FRAME equ 64            ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL cmath_log, CML_FRAME
    lea rax, [rsi - 1]
    cmp rax, 1
    ja .arity
    mov [rbp - CML_ARGS], rdi
    mov [rbp - CML_N], rsi
    mov esi, 1
    lea rdx, [rel cm_n_log]
    call cm_arg1
    ERR_M1 .fail
    call cf_log
    cmp qword [rbp - CML_N], 2
    jne .have
    movsd [rbp - CML_Z], xmm0
    movsd [rbp - CML_Z + 8], xmm1

    mov rdi, [rbp - CML_ARGS]
    mov rdi, [rdi + ARG1]
    lea rsi, [rbp - CML_B]
    call cm_to_parts
    ERR_M1 .fail
    test eax, eax
    jz .type
    movsd xmm0, [rbp - CML_B]
    movsd xmm1, [rbp - CML_B + 8]
    call cf_log
    movapd xmm2, xmm0
    movapd xmm3, xmm1
    movsd xmm0, [rbp - CML_Z]
    movsd xmm1, [rbp - CML_Z + 8]
    movq rcx, xmm2              ; a divisor of zero is an error of its own
    movq rdx, xmm3
    or rcx, rdx
    add rcx, rcx
    jz .domain
    mov [rbp - CML_CODE], rax
    call cm_div
    mov rax, [rbp - CML_CODE]
.have:
    call cm_result              ; err: its 0 is this function's 0
    leave
    ret
.domain:
    FAIL exc_ValueError_type, "math domain error", .fail
.type:
    mov rdi, [rbp - CML_ARGS]
    mov rsi, [rdi + ARG1]
    CSTRING rdi, `must be real number, not \x01`
    call set_type_error_with_name
    jmp .fail
.arity:
    mov rcx, rsi
    lea rdx, [rel cm_log_few]
    test rsi, rsi
    jz .raise
    lea rdx, [rel cm_log_many]
.raise:
    mov rsi, rdx
    mov rdx, rcx
    lea rdi, [rel exc_TypeError_type]
    call exc_format
.fail:
    RET_NULL
    leave
    ret
END_FUNC cmath_log

;; ============================================================================
;; cm_div(xmm0/xmm1 = the numerator, xmm2/xmm3 = the denominator)
;;   -> xmm0/xmm1 = the quotient (Smith's formula, matching CPython _Py_c_quot)
;; ============================================================================
DEF_FUNC_BARE_LOCAL cm_div
    movq rax, xmm2
    btr rax, 63
    movq rcx, xmm3
    btr rcx, 63
    cmp rax, rcx
    jb .cmd_d_larger
    ; |c| >= |d|
    movsd xmm4, xmm3
    divsd xmm4, xmm2            ; r = d / c
    movsd xmm5, xmm3
    mulsd xmm5, xmm4
    addsd xmm5, xmm2            ; denom = c + d * r
    movsd xmm6, xmm1
    mulsd xmm6, xmm4
    addsd xmm6, xmm0            ; a + b * r
    divsd xmm6, xmm5
    movsd xmm7, xmm0
    mulsd xmm7, xmm4
    movsd xmm4, xmm1
    subsd xmm4, xmm7            ; b - a * r
    divsd xmm4, xmm5
    movsd xmm0, xmm6
    movsd xmm1, xmm4
    ret
.cmd_d_larger:
    ; |d| > |c|
    movsd xmm4, xmm2
    divsd xmm4, xmm3            ; r = c / d
    movsd xmm5, xmm2
    mulsd xmm5, xmm4
    addsd xmm5, xmm3            ; denom = d + c * r
    movsd xmm6, xmm0
    mulsd xmm6, xmm4
    addsd xmm6, xmm1            ; a * r + b
    divsd xmm6, xmm5
    movsd xmm7, xmm1
    mulsd xmm7, xmm4
    subsd xmm7, xmm0            ; b * r - a
    divsd xmm7, xmm5
    movsd xmm0, xmm6
    movsd xmm1, xmm7
    ret
END_FUNC cm_div

;; cm_float(xmm0 = a double) -> rax = it as a Value; a NaN is CPython's Py_NAN
;; whatever its sign was
DEF_FUNC_BARE_LOCAL cm_float
    ucomisd xmm0, xmm0
    jnp .cf_number
    mov rax, V_CANON_NAN
    movq xmm0, rax
.cf_number:
    jmp float_from_f64
END_FUNC cm_float

;; ============================================================================
;; cmath.phase(z) -> the argument, in radians: atan2(imag, real)
;;
;; One that underflows to zero is out of range, as glibc's errno makes it for
;; CPython; polar() does not look.
;; ============================================================================
CPH_X     equ 8
CPH_Y     equ 16
CPH_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cmath_phase, CPH_FRAME
    lea rdx, [rel cm_n_phase]
    call cm_arg1
    ERR_M1 .fail
    movsd [rbp - CPH_X], xmm0
    movsd [rbp - CPH_Y], xmm1
    movapd xmm2, xmm0
    movapd xmm0, xmm1
    movapd xmm1, xmm2
    extern atan2
    call atan2 wrt ..plt
    pxor xmm1, xmm1
    ucomisd xmm0, xmm1
    jne .have
    jp .have
    mov rax, [rbp - CPH_Y]
    add rax, rax
    jz .have
    mov rax, [rbp - CPH_X]
    btr rax, 63
    mov rcx, 0x7ff0000000000000
    cmp rax, rcx
    jae .have
    FAIL exc_OverflowError_type, "math range error", .fail
.have:
    call cm_float
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cmath_phase

;; ============================================================================
;; cmath.polar(z) -> (abs(z), phase(z))
;; ============================================================================
CMP_R     equ 16
CMP_TUP   equ 24
CMP_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL cmath_polar, CMP_FRAME
    lea rdx, [rel cm_n_polar]
    call cm_arg1
    ERR_M1 .cmp_fail
    movsd [rbp - CMP_R], xmm0
    movsd [rbp - CMP_R + 8], xmm1
    and rsp, -16
    extern hypot
    call hypot wrt ..plt
    ; Finite inputs whose hypot overflows to +inf raise OverflowError.
    mov rcx, 0x7ff0000000000000
    movq rax, xmm0
    btr rax, 63
    cmp rax, rcx
    jne .cmp_hypot_ok
    mov rax, [rbp - CMP_R]
    btr rax, 63
    cmp rax, rcx
    jae .cmp_hypot_ok
    mov rax, [rbp - CMP_R + 8]
    btr rax, 63
    cmp rax, rcx
    jae .cmp_hypot_ok
    SET_EXC exc_OverflowError_type, "math range error"
    jmp .cmp_fail
.cmp_hypot_ok:
    call cm_float
    mov [rbp - CMP_TUP], rax

    movsd xmm0, [rbp - CMP_R + 8]
    movsd xmm1, [rbp - CMP_R]
    and rsp, -16
    call atan2 wrt ..plt
    call cm_float
    mov [rbp - CMP_R], rax

    mov edi, 2
    extern tuple_new
    call tuple_new
    test rax, rax
    jz .cmp_fail
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - CMP_TUP]
    mov [rcx], rdx
    mov rdx, [rbp - CMP_R]
    mov [rcx + 8], rdx
    leave
    ret
.cmp_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC cmath_polar

;; ============================================================================
;; cmath.rect(r, phi) -> r * (cos(phi) + sin(phi)j)
;; ============================================================================
CRT_R     equ 8
CRT_ARGS  equ 16
CRT_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cmath_rect, CRT_FRAME
    cmp rsi, 2
    jne .arity
    mov [rbp - CRT_ARGS], rdi
    mov rdi, [rdi]
    call math_to_double
    ERR_M1 .fail
    test eax, eax
    jz .type_r
    movsd [rbp - CRT_R], xmm0
    mov rdi, [rbp - CRT_ARGS]
    mov rdi, [rdi + ARG1]
    call math_to_double
    ERR_M1 .fail
    test eax, eax
    jz .type_phi
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CRT_R]
    call cf_rect
    call cm_result              ; err: its 0 is this function's 0
    leave
    ret
.type_phi:
    add qword [rbp - CRT_ARGS], 8
.type_r:
    mov rsi, [rbp - CRT_ARGS]
    mov rsi, [rsi]
    CSTRING rdi, `must be real number, not \x01`
    call set_type_error_with_name
    jmp .fail
.arity:
    mov rdx, rsi
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel cm_rect_args]
    call exc_format
.fail:
    xor eax, eax
    leave
    ret
END_FUNC cmath_rect

;; ============================================================================
;; The three predicates, which read the parts rather than calling libm.
;; isnan is true when EITHER part is, isinf when either is, and isfinite only
;; when both are -- which is not the same as "not isinf", because a nan is
;; neither.
;; ============================================================================
%macro CMATH_PRED 2             ; %1 = python name, %2 = the test label
DEF_FUNC cmath_%1
    lea rdx, [rel cm_n_%1]
    call cm_arg1
    ERR_M1 %%fail
    call cm_%2
    leave
    ret
%%fail:
    xor eax, eax
    leave
    ret
END_FUNC cmath_%1
%endmacro

CMATH_PRED isnan, isnan_test
CMATH_PRED isinf, isinf_test
CMATH_PRED isfinite, isfinite_test

;; ============================================================================
;; cm_isnan_test(xmm0 = real, xmm1 = imag) -> rax = True or False, as a Value
;;
;; A complex is a nan when EITHER part is.
;; ============================================================================
DEF_FUNC_BARE_LOCAL cm_isnan_test
    ucomisd xmm0, xmm0
    jp .cint_yes
    ucomisd xmm1, xmm1
    jp .cint_yes
    RET_FALSE
    ret
.cint_yes:
    RET_TRUE
    ret
END_FUNC cm_isnan_test

;; ============================================================================
;; cm_isinf_test(xmm0 = real, xmm1 = imag) -> rax = True or False, as a Value
;;
;; Infinite when either part is, whatever the other one holds.
;; ============================================================================
DEF_FUNC_BARE_LOCAL cm_isinf_test
    movq rax, xmm0
    btr rax, 63                 ; drop the sign
    mov rcx, 0x7ff0000000000000
    cmp rax, rcx
    je .ciit_yes
    movq rax, xmm1
    btr rax, 63
    cmp rax, rcx
    je .ciit_yes
    RET_FALSE
    ret
.ciit_yes:
    RET_TRUE
    ret
END_FUNC cm_isinf_test

;; ============================================================================
;; cm_isfinite_test(xmm0 = real, xmm1 = imag) -> rax = True or False, as a Value
;;
;; Finite only when BOTH parts are, which is not "not isinf": a nan is
;; neither infinite nor finite.
;; ============================================================================
DEF_FUNC_BARE_LOCAL cm_isfinite_test
    movq rax, xmm0
    btr rax, 63
    mov rcx, 0x7ff0000000000000
    cmp rax, rcx
    jae .cift_no                ; an infinity or a nan
    movq rax, xmm1
    btr rax, 63
    cmp rax, rcx
    jae .cift_no
    RET_TRUE
    ret
.cift_no:
    RET_FALSE
    ret
END_FUNC cm_isfinite_test

;; ============================================================================
;; cmath.isclose(a, b, *, rel_tol=1e-09, abs_tol=0.0) -> True or False
;;
;; math.isclose over the complex magnitude.  The rule is CPython's, and so is the ORDER it applies it in: both tolerances are converted and
;; range-checked before anything is decided, so isclose(1, 1, rel_tol="x") is
;; a TypeError and not True, and a negative tolerance is a ValueError even
;; when the two values are equal.
;;
;; Equal is close, which also settles two identical infinities; an infinity
;; against anything else never is, because the difference is then a nan and a
;; nan compares false against every tolerance.
;; ============================================================================
CIC_A     equ 16            ; a's two doubles
CIC_B     equ 32            ; b's
CIC_REL   equ 40
CIC_ABS   equ 48
CIC_OUT   equ 80            ; a, b, rel_tol and abs_tol, ascending
CIC_DIFF  equ 88
CIC_ARG   equ 96            ; what is being converted, for the message
CIC_FRAME equ 96            ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL cmath_isclose, CIC_FRAME
    lea rdx, [rel cic_spec]
    lea rcx, [rbp - CIC_OUT]
    call clinic_bind
    ERR_M1 .cic_fail
    mov rdi, [rbp - CIC_OUT]
    mov [rbp - CIC_ARG], rdi
    lea rsi, [rbp - CIC_A]
    call cm_to_parts
    ERR_M1 .cic_fail
    test eax, eax
    jz .cic_type
    mov rdi, [rbp - CIC_OUT + 8]
    mov [rbp - CIC_ARG], rdi
    lea rsi, [rbp - CIC_B]
    call cm_to_parts
    ERR_M1 .cic_fail
    test eax, eax
    jz .cic_type

    mov rdi, [rbp - CIC_OUT + 16]
    test rdi, rdi
    jz .cic_default_rel
    mov [rbp - CIC_ARG], rdi
    call math_to_double
    ERR_M1 .cic_fail
    test eax, eax
    jz .cic_type
    jmp .cic_have_rel
.cic_default_rel:
    movsd xmm0, [rel cm_default_rel_tol]
.cic_have_rel:
    movsd [rbp - CIC_REL], xmm0

    mov rdi, [rbp - CIC_OUT + 24]
    test rdi, rdi
    jz .cic_default_abs
    mov [rbp - CIC_ARG], rdi
    call math_to_double
    ERR_M1 .cic_fail
    test eax, eax
    jz .cic_type
    jmp .cic_have_abs
.cic_default_abs:
    xorpd xmm0, xmm0
.cic_have_abs:
    movsd [rbp - CIC_ABS], xmm0

    xorpd xmm1, xmm1
    ucomisd xmm1, [rbp - CIC_REL]
    ja .cic_negative
    ucomisd xmm1, [rbp - CIC_ABS]
    ja .cic_negative

    ; Equal in both parts is close.
    movsd xmm0, [rbp - CIC_A]
    ucomisd xmm0, [rbp - CIC_B]
    jp .cic_measure
    jne .cic_measure
    movsd xmm0, [rbp - CIC_A + 8]
    ucomisd xmm0, [rbp - CIC_B + 8]
    jp .cic_measure
    je .cic_true

.cic_measure:
    ; An infinity that is not equal to the other value is never close, and the
    ; arithmetic below cannot say so: inf - 1 is inf, and inf <= inf*rel_tol
    ; is True.  math.isclose carries the same explicit test for the same
    ; reason.
    mov rcx, 0x7ff0000000000000
    mov rax, [rbp - CIC_A]
    btr rax, 63
    cmp rax, rcx
    je .cic_false
    mov rax, [rbp - CIC_A + 8]
    btr rax, 63
    cmp rax, rcx
    je .cic_false
    mov rax, [rbp - CIC_B]
    btr rax, 63
    cmp rax, rcx
    je .cic_false
    mov rax, [rbp - CIC_B + 8]
    btr rax, 63
    cmp rax, rcx
    je .cic_false

    movsd xmm0, [rbp - CIC_A]
    subsd xmm0, [rbp - CIC_B]
    movsd xmm1, [rbp - CIC_A + 8]
    subsd xmm1, [rbp - CIC_B + 8]
    and rsp, -16
    call hypot wrt ..plt
    movsd [rbp - CIC_DIFF], xmm0

    movsd xmm0, [rbp - CIC_A]
    movsd xmm1, [rbp - CIC_A + 8]
    and rsp, -16
    call hypot wrt ..plt
    movsd [rbp - CIC_A], xmm0

    movsd xmm0, [rbp - CIC_B]
    movsd xmm1, [rbp - CIC_B + 8]
    and rsp, -16
    call hypot wrt ..plt

    maxsd xmm0, [rbp - CIC_A]       ; max(|a|, |b|)
    mulsd xmm0, [rbp - CIC_REL]
    maxsd xmm0, [rbp - CIC_ABS]
    movsd xmm1, [rbp - CIC_DIFF]
    ucomisd xmm1, xmm0
    jp .cic_false                   ; a nan difference: an infinity is in play
    jbe .cic_true
.cic_false:
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.cic_true:
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret

.cic_negative:
    SET_EXC exc_ValueError_type, "tolerances must be non-negative"
    jmp .cic_fail
.cic_type:
    mov rsi, [rbp - CIC_ARG]
    CSTRING rdi, `must be real number, not \x01`
    call set_type_error_with_name
.cic_fail:
    xor eax, eax
    leave
    ret
END_FUNC cmath_isclose

;; ============================================================================
;; cmath_module_create() -> rax = the module object
;; ============================================================================

;; CM_ADD_FLOAT name_cstr, the raw bits.  r12 = the dict, as MODULE_ADD_FUNC
;; wants it.
%macro CM_ADD_FLOAT 2
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov rbx, rax
    mov rax, %2
    V_FROM_F64 rax, rcx
    push rax                    ; cmath.nan is an object: dict_set takes its own
    sub rsp, 8
    mov rdi, r12
    mov rsi, rbx
    mov rdx, rax
    call dict_set
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx
    mov rdi, rbx
    call obj_decref
%endmacro

;; CM_ADD_COMPLEX name_cstr, the imaginary part's raw bits.
%macro CM_ADD_COMPLEX 2
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov rbx, rax
    xorpd xmm0, xmm0
    mov rax, %2
    movq xmm1, rax
    call complex_from_doubles
    mov r13, rax
    mov rdi, r12
    mov rsi, rbx
    mov rdx, rax
    call dict_set
    mov rdi, r13
    call obj_decref
    mov rdi, rbx
    call obj_decref
%endmacro

;; ============================================================================
;; cmath_module_create() -> rax = the module object
;; ============================================================================
CMC_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC cmath_module_create, CMC_FRAME
    push rbx
    push r12
    push r13
    call dict_new
    mov r12, rax

    MODULE_ADD_FUNC cmath_sqrt,     cm_n_sqrt
    MODULE_ADD_FUNC cmath_exp,      cm_n_exp
    MODULE_ADD_FUNC cmath_log,      cm_n_log
    MODULE_ADD_FUNC cmath_log10,    cm_n_log10
    MODULE_ADD_FUNC cmath_acos,     cm_n_acos
    MODULE_ADD_FUNC cmath_asin,     cm_n_asin
    MODULE_ADD_FUNC cmath_atan,     cm_n_atan
    MODULE_ADD_FUNC cmath_cos,      cm_n_cos
    MODULE_ADD_FUNC cmath_sin,      cm_n_sin
    MODULE_ADD_FUNC cmath_tan,      cm_n_tan
    MODULE_ADD_FUNC cmath_acosh,    cm_n_acosh
    MODULE_ADD_FUNC cmath_asinh,    cm_n_asinh
    MODULE_ADD_FUNC cmath_atanh,    cm_n_atanh
    MODULE_ADD_FUNC cmath_cosh,     cm_n_cosh
    MODULE_ADD_FUNC cmath_sinh,     cm_n_sinh
    MODULE_ADD_FUNC cmath_tanh,     cm_n_tanh
    MODULE_ADD_FUNC cmath_phase,    cm_n_phase
    MODULE_ADD_FUNC cmath_polar,    cm_n_polar
    MODULE_ADD_FUNC cmath_rect,     cm_n_rect
    MODULE_ADD_FUNC cmath_isnan,    cm_n_isnan
    MODULE_ADD_FUNC cmath_isinf,    cm_n_isinf
    MODULE_ADD_FUNC cmath_isfinite, cm_n_isfinite
    MODULE_ADD_FUNC_KW cmath_isclose,  cm_n_isclose

    CM_ADD_FLOAT cm_n_pi,  0x400921FB54442D18
    CM_ADD_FLOAT cm_n_e,   0x4005BF0A8B145769
    CM_ADD_FLOAT cm_n_tau, 0x401921FB54442D18
    CM_ADD_FLOAT cm_n_inf, 0x7FF0000000000000
    CM_ADD_FLOAT cm_n_nan, 0x7FF8000000000000
    CM_ADD_COMPLEX cm_n_infj, 0x7FF0000000000000
    CM_ADD_COMPLEX cm_n_nanj, 0x7FF8000000000000

    lea rdi, [rel cm_name]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cmath_module_create

section .rodata
align 8
cm_name:       db "cmath", 0
cm_n_sqrt:     db "sqrt", 0
cm_n_exp:      db "exp", 0
cm_n_log:      db "log", 0
cm_n_log10:    db "log10", 0
cm_n_acos:     db "acos", 0
cm_n_asin:     db "asin", 0
cm_n_atan:     db "atan", 0
cm_n_cos:      db "cos", 0
cm_n_sin:      db "sin", 0
cm_n_tan:      db "tan", 0
cm_n_acosh:    db "acosh", 0
cm_n_asinh:    db "asinh", 0
cm_n_atanh:    db "atanh", 0
cm_n_cosh:     db "cosh", 0
cm_n_sinh:     db "sinh", 0
cm_n_tanh:     db "tanh", 0
cm_n_phase:    db "phase", 0
cm_log_few:    db "log expected at least 1 argument, got %d", 0
cm_log_many:   db "log expected at most 2 arguments, got %d", 0
cm_rect_args:  db "rect expected 2 arguments, got %d", 0
cm_n_polar:    db "polar", 0
cm_n_rect:     db "rect", 0
cm_n_isnan:    db "isnan", 0
cm_n_isinf:    db "isinf", 0
cm_n_isfinite: db "isfinite", 0
cm_n_isclose:  db "isclose", 0
CLINIC_SPEC cic_spec, "isclose", 0, 2, 2, 2, "a", "b", "rel_tol", "abs_tol"
align 8
cm_default_rel_tol: dq 0x3E112E0BE826D695      ; 1e-09
cm_n_pi:       db "pi", 0
cm_n_e:        db "e", 0
cm_n_tau:      db "tau", 0
cm_n_inf:      db "inf", 0
cm_n_nan:      db "nan", 0
cm_n_infj:     db "infj", 0
cm_n_nanj:     db "nanj", 0

section .text
