; statistics.asm - native `_statistics` module (CPython Modules/_statisticsmodule.c).
;
; Implements `_statistics._normal_dist_inv_cdf(p, mu, sigma)` in SSE2 double
; precision using Wichura's Algorithm AS241 rational approximation.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern builtin_func_new_checked
extern dict_new
extern dict_set_str
extern exc_TypeError_type
extern exc_ValueError_type
extern float_from_f64
extern log
extern math_to_double
extern module_new
extern obj_decref
extern set_exception
extern str_from_cstr_heap

section .text

;; ============================================================================
;; stat_horner(xmm0 = r, rdi = coeffs double*, ecx = count) -> xmm0 = poly(r)
;; Evaluates Horner polynomial of length `count` (descending degree).
;; ============================================================================
DEF_FUNC_BARE stat_horner
    movsd xmm1, [rdi]
    add rdi, 8
    dec ecx
.loop:
    mulsd xmm1, xmm0
    addsd xmm1, [rdi]
    add rdi, 8
    dec ecx
    jnz .loop
    movapd xmm0, xmm1
    ret
END_FUNC stat_horner

;; ============================================================================
;; stat_normal_inv_cdf_fn(rdi = args, rsi = nargs) -> float Value or 0
;; _statistics._normal_dist_inv_cdf(p, mu, sigma)
;; ============================================================================
NIC_ARGS  equ 8
NIC_P     equ 16
NIC_MU    equ 24
NIC_SIG   equ 32
NIC_Q     equ 40
NIC_R     equ 48
NIC_NUM   equ 56
NIC_FRAME equ 64                        ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL stat_normal_inv_cdf_fn, NIC_FRAME
    NO_KEYWORDS_RET "_normal_dist_inv_cdf() takes no keyword arguments", .fail
    mov [rbp - NIC_ARGS], rdi

    ; Convert p, mu, sigma to double
    mov rdi, [rdi]
    call math_to_double
    ERR_M1 .fail
    movsd [rbp - NIC_P], xmm0

    mov rdi, [rbp - NIC_ARGS]
    mov rdi, [rdi + 8]
    call math_to_double
    ERR_M1 .fail
    movsd [rbp - NIC_MU], xmm0

    mov rdi, [rbp - NIC_ARGS]
    mov rdi, [rdi + 16]
    call math_to_double
    ERR_M1 .fail
    movsd [rbp - NIC_SIG], xmm0

    ; Validate 0.0 < p < 1.0 (in C IEEE 754, NaN does NOT trigger <= 0 or >= 1
    ; and instead propagates NaN to the result)
    movsd xmm0, [rbp - NIC_P]
    ucomisd xmm0, xmm0
    jp .ret_nan
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .domain
    ucomisd xmm0, [rel st_c_one]
    jae .domain

    ; q = p - 0.5
    subsd xmm0, [rel st_c_half]
    movsd [rbp - NIC_Q], xmm0

    ; fabs(q) <= 0.425 ?
    movapd xmm1, xmm0
    andpd xmm1, [rel st_c_absmask]
    ucomisd xmm1, [rel st_c_0425]
    ja .tail_branch

    ; Central region: r = 0.180625 - q*q
    movapd xmm2, xmm0
    mulsd xmm2, xmm2
    movsd xmm0, [rel st_c_0180625]
    subsd xmm0, xmm2
    movsd [rbp - NIC_R], xmm0

    lea rdi, [rel st_num_a]
    mov ecx, 8
    call stat_horner
    mulsd xmm0, [rbp - NIC_Q]
    movsd [rbp - NIC_NUM], xmm0

    movsd xmm0, [rbp - NIC_R]
    lea rdi, [rel st_den_a]
    mov ecx, 8
    call stat_horner
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .domain
    movsd xmm1, [rbp - NIC_NUM]
    divsd xmm1, xmm0
    movapd xmm0, xmm1
    jmp .finish

.tail_branch:
    ; r = (q <= 0.0) ? p : (1.0 - p)
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .r_is_p
    movsd xmm0, [rel st_c_one]
    subsd xmm0, [rbp - NIC_P]
    jmp .check_r
.r_is_p:
    movsd xmm0, [rbp - NIC_P]
.check_r:
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp .domain
    jbe .domain
    ucomisd xmm0, [rel st_c_one]
    jae .domain

    ; r = sqrt(-log(r))
    call log
    xorpd xmm0, [rel st_c_negmask]
    sqrtsd xmm0, xmm0
    ucomisd xmm0, [rel st_c_5]
    ja .far_tail

    ; Intermediate tail: r = r - 1.6
    subsd xmm0, [rel st_c_1_6]
    movsd [rbp - NIC_R], xmm0
    lea rdi, [rel st_num_b]
    mov ecx, 8
    call stat_horner
    movsd [rbp - NIC_NUM], xmm0

    movsd xmm0, [rbp - NIC_R]
    lea rdi, [rel st_den_b]
    mov ecx, 8
    call stat_horner
    jmp .tail_div

.far_tail:
    ; Far tail: r = r - 5.0
    subsd xmm0, [rel st_c_5]
    movsd [rbp - NIC_R], xmm0
    lea rdi, [rel st_num_c]
    mov ecx, 8
    call stat_horner
    movsd [rbp - NIC_NUM], xmm0

    movsd xmm0, [rbp - NIC_R]
    lea rdi, [rel st_den_c]
    mov ecx, 8
    call stat_horner

.tail_div:
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .domain
    movsd xmm1, [rbp - NIC_NUM]
    divsd xmm1, xmm0
    movapd xmm0, xmm1

    ; if (q < 0.0) x = -x
    movsd xmm2, [rbp - NIC_Q]
    xorpd xmm3, xmm3
    ucomisd xmm2, xmm3
    jae .finish
    xorpd xmm0, [rel st_c_negmask]

.finish:
    ; return mu + (x * sigma)
    mulsd xmm0, [rbp - NIC_SIG]
    addsd xmm0, [rbp - NIC_MU]
.ret_nan:
    call float_from_f64
    V_PACK rax, rdx
    leave
    ret

.domain:
    FAIL exc_ValueError_type, "inv_cdf undefined for these parameters", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC stat_normal_inv_cdf_fn

;; ============================================================================
;; statistics_module_create() -> PyModuleObject* (_statistics)
;; ============================================================================
STMC_KEY   equ 8
STMC_VAL   equ 16
STMC_FRAME equ 16                       ; + 2 pushes = 32, 16-aligned
global statistics_module_create
DEF_FUNC statistics_module_create, STMC_FRAME
    push rbx
    push r12

    call dict_new
    mov r12, rax

    lea rdi, [rel stat_normal_inv_cdf_fn]
    lea rsi, [rel st_n_inv_cdf]
    mov edx, 3
    mov ecx, 3
    call builtin_func_new_checked
    mov [rbp - STMC_VAL], rax
    lea rdi, [rel st_n_inv_cdf]
    call str_from_cstr_heap
    mov [rbp - STMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - STMC_VAL]
    call dict_set_str
    mov rdi, [rbp - STMC_KEY]
    call obj_decref
    mov rdi, [rbp - STMC_VAL]
    call obj_decref

    lea rdi, [rel st_n_module]
    call str_from_cstr_heap
    mov [rbp - STMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - STMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC statistics_module_create

section .rodata
align 16
st_c_absmask: dq 0x7FFFFFFFFFFFFFFF, 0
st_c_negmask: dq 0x8000000000000000, 0
st_c_one:     dq 1.0
st_c_half:    dq 0.5
st_c_0425:    dq 0.425
st_c_0180625: dq 0.180625
st_c_1_6:     dq 1.6
st_c_5:       dq 5.0

align 8
st_num_a:
    dq 2.5090809287301226727e+3
    dq 3.3430575583588128105e+4
    dq 6.7265770927008700853e+4
    dq 4.5921953931549871457e+4
    dq 1.3731693765509461125e+4
    dq 1.9715909503065514427e+3
    dq 1.3314166789178437745e+2
    dq 3.3871328727963666080e+0

st_den_a:
    dq 5.2264952788528545610e+3
    dq 2.8729085735721942674e+4
    dq 3.9307895800092710610e+4
    dq 2.1213794301586595867e+4
    dq 5.3941960214247511077e+3
    dq 6.8718700749205790830e+2
    dq 4.2313330701600911252e+1
    dq 1.0

st_num_b:
    dq 7.74545014278341407640e-4
    dq 2.27238449892691845833e-2
    dq 2.41780725177450611770e-1
    dq 1.27045825245236838258e+0
    dq 3.64784832476320460504e+0
    dq 5.76949722146069140550e+0
    dq 4.63033784615654529590e+0
    dq 1.42343711074968357734e+0

st_den_b:
    dq 1.05075007164441684324e-9
    dq 5.47593808499534494600e-4
    dq 1.51986665636164571966e-2
    dq 1.48103976427480074590e-1
    dq 6.89767334985100004550e-1
    dq 1.67638483018380384940e+0
    dq 2.05319162663775882187e+0
    dq 1.0

st_num_c:
    dq 2.01033439929228813265e-7
    dq 2.71155556874348757815e-5
    dq 1.24266094738807843860e-3
    dq 2.65321895265761230930e-2
    dq 2.96560571828504891230e-1
    dq 1.78482653991729133580e+0
    dq 5.46378491116411436990e+0
    dq 6.65790464350110377720e+0

st_den_c:
    dq 2.04426310338993978564e-15
    dq 1.42151175831644588870e-7
    dq 1.84631831751005468180e-5
    dq 7.86869131145613259100e-4
    dq 1.48753612908506148525e-2
    dq 1.36929880922735805310e-1
    dq 5.99832206555887937690e-1
    dq 1.0

st_n_module:  db "_statistics", 0
st_n_inv_cdf: db "_normal_dist_inv_cdf", 0
