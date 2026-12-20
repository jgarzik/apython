; cmathfun.asm - the numeric functions behind cmath.
;
; CPython computes these itself, from real functions and tables of what each
; answers for an infinity, a NaN or a zero.  These take the same steps in the
; same order, so that they round as it does: libm's complex functions are as
; good, but differ in the last place, in the sign of a NaN, and in what they
; call an error.
;
; A complex is passed and returned in xmm0 and xmm1, its two parts.  What
; CPython leaves in errno is returned in eax, as one of the CF_E* codes.
;
; asin, atan, sin and tan of z are -i times the hyperbolic function of iz, and
; cos z is cosh iz.

%include "macros.inc"
%include "object.inc"
%include "cmathfun.inc"

extern asinh
extern atan2
extern cos
extern cosh
extern exp
extern hypot
extern log
extern log1p
extern sin
extern sinh
extern tan
extern tanh

CF_INF    equ 0x7ff0000000000000
CF_NINF   equ 0xfff0000000000000
CF_NAN    equ 0x7ff8000000000000
CF_NZERO  equ 0x8000000000000000
CF_ONE    equ 0x3ff0000000000000
CF_NONE   equ 0xbff0000000000000
CF_PI     equ 0x400921fb54442d18
CF_NPI    equ 0xc00921fb54442d18
CF_PI2    equ 0x3ff921fb54442d18
CF_NPI2   equ 0xbff921fb54442d18
CF_PI4    equ 0x3fe921fb54442d18
CF_NPI4   equ 0xbfe921fb54442d18
CF_3PI4   equ 0x4002d97c7f3321d2
CF_N3PI4  equ 0xc002d97c7f3321d2

section .rodata
align 16
cf_absmask:  dq 0x7fffffffffffffff, 0x7fffffffffffffff
cf_signmask: dq 0x8000000000000000, 0x8000000000000000
cf_inf:      dq CF_INF
cf_large:      dq 0x7fcfffffffffffff      ; DBL_MAX / 4
cf_sqrt_large: dq 0x5fdfffffffffffff      ; its root
cf_log_large:  dq 0x4086232bdd7abcd2      ; and its log
cf_sqrt_min:   dq 0x2000000000000000      ; the root of DBL_MIN
cf_dbl_min:    dq 0x0010000000000000      ; DBL_MIN
cf_ln2:        dq 0x3fe62e42fefa39ef      ; ln 2
cf_2ln2:       dq 0x3ff62e42fefa39ef      ; 2 ln 2
cf_53ln2:      dq 0x40425e4f7b2737fa      ; 53 ln 2
cf_ln10:       dq 0x40026bb1bbb55516      ; ln 10
cf_e:          dq 0x4005bf0a8b145769      ; e
cf_pi2:        dq 0x3ff921fb54442d18      ; pi / 2
cf_two53:      dq 0x4340000000000000      ; 2**53
cf_2m27:       dq 0x3e40000000000000      ; 2**-27
cf_1_73:       dq 0x3ffbae147ae147ae      ; 1.73
cf_0_71:       dq 0x3fe6b851eb851eb8      ; 0.71
cf_m2:         dq 0xc000000000000000      ; -2.0
cf_eighth:     dq 0x3fc0000000000000      ; 0.125
cf_quarter:    dq 0x3fd0000000000000      ; 0.25
cf_half:       dq 0x3fe0000000000000      ; 0.5
cf_one:        dq 0x3ff0000000000000      ; 1.0
cf_two:        dq 0x4000000000000000      ; 2.0
cf_four:       dq 0x4010000000000000      ; 4.0

; What each function answers when a part is not finite.  A row is a kind of
; real part and a column a kind of imaginary part, in the order of cf_kind;
; a 0, 0 between finite numbers is never read.
cf_acos_special:
    dq CF_3PI4, CF_INF, CF_PI, CF_INF, CF_PI, CF_INF, CF_PI, CF_NINF, CF_PI, CF_NINF, CF_3PI4, CF_NINF, CF_NAN, CF_INF
    dq CF_PI2, CF_INF, 0, 0, 0, 0, 0, 0, 0, 0, CF_PI2, CF_NINF, CF_NAN, CF_NAN
    dq CF_PI2, CF_INF, 0, 0, CF_PI2, 0, CF_PI2, CF_NZERO, 0, 0, CF_PI2, CF_NINF, CF_PI2, CF_NAN
    dq CF_PI2, CF_INF, 0, 0, CF_PI2, 0, CF_PI2, CF_NZERO, 0, 0, CF_PI2, CF_NINF, CF_PI2, CF_NAN
    dq CF_PI2, CF_INF, 0, 0, 0, 0, 0, 0, 0, 0, CF_PI2, CF_NINF, CF_NAN, CF_NAN
    dq CF_PI4, CF_INF, 0, CF_INF, 0, CF_INF, 0, CF_NINF, 0, CF_NINF, CF_PI4, CF_NINF, CF_NAN, CF_INF
    dq CF_NAN, CF_INF, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NINF, CF_NAN, CF_NAN
cf_acosh_special:
    dq CF_INF, CF_N3PI4, CF_INF, CF_NPI, CF_INF, CF_NPI, CF_INF, CF_PI, CF_INF, CF_PI, CF_INF, CF_3PI4, CF_INF, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, 0, 0, 0, 0, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, 0, CF_NPI2, 0, CF_PI2, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, 0, CF_NPI2, 0, CF_PI2, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, 0, 0, 0, 0, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI4, CF_INF, CF_NZERO, CF_INF, CF_NZERO, CF_INF, 0, CF_INF, 0, CF_INF, CF_PI4, CF_INF, CF_NAN
    dq CF_INF, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_INF, CF_NAN, CF_NAN, CF_NAN
cf_asinh_special:
    dq CF_NINF, CF_NPI4, CF_NINF, CF_NZERO, CF_NINF, CF_NZERO, CF_NINF, 0, CF_NINF, 0, CF_NINF, CF_PI4, CF_NINF, CF_NAN
    dq CF_NINF, CF_NPI2, 0, 0, 0, 0, 0, 0, 0, 0, CF_NINF, CF_PI2, CF_NAN, CF_NAN
    dq CF_NINF, CF_NPI2, 0, 0, CF_NZERO, CF_NZERO, CF_NZERO, 0, 0, 0, CF_NINF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, 0, CF_NZERO, 0, 0, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, 0, 0, 0, 0, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI4, CF_INF, CF_NZERO, CF_INF, CF_NZERO, CF_INF, 0, CF_INF, 0, CF_INF, CF_PI4, CF_INF, CF_NAN
    dq CF_INF, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NZERO, CF_NAN, 0, CF_NAN, CF_NAN, CF_INF, CF_NAN, CF_NAN, CF_NAN
cf_atanh_special:
    dq CF_NZERO, CF_NPI2, CF_NZERO, CF_NPI2, CF_NZERO, CF_NPI2, CF_NZERO, CF_PI2, CF_NZERO, CF_PI2, CF_NZERO, CF_PI2, CF_NZERO, CF_NAN
    dq CF_NZERO, CF_NPI2, 0, 0, 0, 0, 0, 0, 0, 0, CF_NZERO, CF_PI2, CF_NAN, CF_NAN
    dq CF_NZERO, CF_NPI2, 0, 0, CF_NZERO, CF_NZERO, CF_NZERO, 0, 0, 0, CF_NZERO, CF_PI2, CF_NZERO, CF_NAN
    dq 0, CF_NPI2, 0, 0, 0, CF_NZERO, 0, 0, 0, 0, 0, CF_PI2, 0, CF_NAN
    dq 0, CF_NPI2, 0, 0, 0, 0, 0, 0, 0, 0, 0, CF_PI2, CF_NAN, CF_NAN
    dq 0, CF_NPI2, 0, CF_NPI2, 0, CF_NPI2, 0, CF_PI2, 0, CF_PI2, 0, CF_PI2, 0, CF_NAN
    dq 0, CF_NPI2, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, 0, CF_PI2, CF_NAN, CF_NAN
cf_cosh_special:
    dq CF_INF, CF_NAN, 0, 0, CF_INF, 0, CF_INF, CF_NZERO, 0, 0, CF_INF, CF_NAN, CF_INF, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_NAN, 0, 0, 0, CF_ONE, 0, CF_ONE, CF_NZERO, 0, 0, CF_NAN, 0, CF_NAN, 0
    dq CF_NAN, 0, 0, 0, CF_ONE, CF_NZERO, CF_ONE, 0, 0, 0, CF_NAN, 0, CF_NAN, 0
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_INF, CF_NAN, 0, 0, CF_INF, CF_NZERO, CF_INF, 0, 0, 0, CF_INF, CF_NAN, CF_INF, CF_NAN
    dq CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, 0, CF_NAN, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN
cf_exp_special:
    dq 0, 0, 0, 0, 0, CF_NZERO, 0, 0, 0, 0, 0, 0, 0, 0
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, CF_ONE, CF_NZERO, CF_ONE, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, CF_ONE, CF_NZERO, CF_ONE, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_INF, CF_NAN, 0, 0, CF_INF, CF_NZERO, CF_INF, 0, 0, 0, CF_INF, CF_NAN, CF_INF, CF_NAN
    dq CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NZERO, CF_NAN, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN
cf_log_special:
    dq CF_INF, CF_N3PI4, CF_INF, CF_NPI, CF_INF, CF_NPI, CF_INF, CF_PI, CF_INF, CF_PI, CF_INF, CF_3PI4, CF_INF, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, 0, 0, 0, 0, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, CF_NINF, CF_NPI, CF_NINF, CF_PI, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, CF_NINF, CF_NZERO, CF_NINF, 0, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI2, 0, 0, 0, 0, 0, 0, 0, 0, CF_INF, CF_PI2, CF_NAN, CF_NAN
    dq CF_INF, CF_NPI4, CF_INF, CF_NZERO, CF_INF, CF_NZERO, CF_INF, 0, CF_INF, 0, CF_INF, CF_PI4, CF_INF, CF_NAN
    dq CF_INF, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_INF, CF_NAN, CF_NAN, CF_NAN
cf_sinh_special:
    dq CF_INF, CF_NAN, 0, 0, CF_NINF, CF_NZERO, CF_NINF, 0, 0, 0, CF_INF, CF_NAN, CF_INF, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq 0, CF_NAN, 0, 0, CF_NZERO, CF_NZERO, CF_NZERO, 0, 0, 0, 0, CF_NAN, 0, CF_NAN
    dq 0, CF_NAN, 0, 0, 0, CF_NZERO, 0, 0, 0, 0, 0, CF_NAN, 0, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_INF, CF_NAN, 0, 0, CF_INF, CF_NZERO, CF_INF, 0, 0, 0, CF_INF, CF_NAN, CF_INF, CF_NAN
    dq CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NZERO, CF_NAN, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN
cf_sqrt_special:
    dq CF_INF, CF_NINF, 0, CF_NINF, 0, CF_NINF, 0, CF_INF, 0, CF_INF, CF_INF, CF_INF, CF_NAN, CF_INF
    dq CF_INF, CF_NINF, 0, 0, 0, 0, 0, 0, 0, 0, CF_INF, CF_INF, CF_NAN, CF_NAN
    dq CF_INF, CF_NINF, 0, 0, 0, CF_NZERO, 0, 0, 0, 0, CF_INF, CF_INF, CF_NAN, CF_NAN
    dq CF_INF, CF_NINF, 0, 0, 0, CF_NZERO, 0, 0, 0, 0, CF_INF, CF_INF, CF_NAN, CF_NAN
    dq CF_INF, CF_NINF, 0, 0, 0, 0, 0, 0, 0, 0, CF_INF, CF_INF, CF_NAN, CF_NAN
    dq CF_INF, CF_NINF, CF_INF, CF_NZERO, CF_INF, CF_NZERO, CF_INF, 0, CF_INF, 0, CF_INF, CF_INF, CF_INF, CF_NAN
    dq CF_INF, CF_NINF, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_INF, CF_INF, CF_NAN, CF_NAN
cf_tanh_special:
    dq CF_NONE, 0, 0, 0, CF_NONE, CF_NZERO, CF_NONE, 0, 0, 0, CF_NONE, 0, CF_NONE, 0
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, CF_NZERO, CF_NZERO, CF_NZERO, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, 0, CF_NZERO, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_ONE, 0, 0, 0, CF_ONE, CF_NZERO, CF_ONE, 0, 0, 0, CF_ONE, 0, CF_ONE, 0
    dq CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NZERO, CF_NAN, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN
cf_rect_special:
    dq CF_INF, CF_NAN, 0, 0, CF_NINF, 0, CF_NINF, CF_NZERO, 0, 0, CF_INF, CF_NAN, CF_INF, CF_NAN
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq 0, 0, 0, 0, CF_NZERO, 0, CF_NZERO, CF_NZERO, 0, 0, 0, 0, 0, 0
    dq 0, 0, 0, 0, 0, CF_NZERO, 0, 0, 0, 0, 0, 0, 0, 0
    dq CF_NAN, CF_NAN, 0, 0, 0, 0, 0, 0, 0, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN
    dq CF_INF, CF_NAN, 0, 0, CF_INF, CF_NZERO, CF_INF, 0, 0, 0, CF_INF, CF_NAN, CF_INF, CF_NAN
    dq CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, 0, CF_NAN, 0, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN, CF_NAN

section .text

; CF_COPYSIGN x, y -- the magnitude of x with the sign of y; clobbers xmm7
%macro CF_COPYSIGN 2
    movapd xmm7, %2
    andpd xmm7, [rel cf_signmask]
    andpd %1, [rel cf_absmask]
    orpd %1, xmm7
%endmacro

; CF_TO_I_Z -- z becomes iz; clobbers xmm2
%macro CF_TO_I_Z 0
    movapd xmm2, xmm0
    movapd xmm0, xmm1
    xorpd xmm0, [rel cf_signmask]
    movapd xmm1, xmm2
%endmacro

; CF_TIMES_MINUS_I -- z becomes -iz; clobbers xmm2
%macro CF_TIMES_MINUS_I 0
    movapd xmm2, xmm0
    movapd xmm0, xmm1
    xorpd xmm2, [rel cf_signmask]
    movapd xmm1, xmm2
%endmacro

; CF_IF_SPECIAL table, label -- to label, with rsi the table, when a part of z
; is not finite; clobbers rax and rcx
%macro CF_IF_SPECIAL 2
    lea rsi, [rel %1]
    mov rcx, 0xffe0000000000000
    movq rax, xmm0
    add rax, rax
    cmp rax, rcx
    jae %2
    movq rax, xmm1
    add rax, rax
    cmp rax, rcx
    jae %2
%endmacro

; CF_IF_LARGE label -- to label when a part of z is over DBL_MAX / 4;
; clobbers xmm2
%macro CF_IF_LARGE 1
    movapd xmm2, xmm0
    andpd xmm2, [rel cf_absmask]
    ucomisd xmm2, [rel cf_large]
    ja %1
    movapd xmm2, xmm1
    andpd xmm2, [rel cf_absmask]
    ucomisd xmm2, [rel cf_large]
    ja %1
%endmacro

;; cf_kind(rax = the bits of a double) -> eax = 0 for -inf, 1 negative, 2 -0.0,
;;   3 0.0, 4 positive, 5 inf, 6 a NaN; loses rcx, rdx and r8
;; ABI: leaf
DEF_FUNC_BARE_LOCAL cf_kind
    mov r8, rax
    mov rcx, rax
    mov rdx, 0xffe0000000000000
    add rcx, rcx
    mov eax, 2
    jz .signed
    mov eax, 1
    cmp rcx, rdx
    jb .signed
    mov eax, 6
    ja .out
    xor eax, eax
.signed:
    test r8, r8
    js .out
    neg eax                     ; the positive kinds mirror the negative
    add eax, 5
.out:
    ret
END_FUNC cf_kind

;; cf_special(xmm0, xmm1 = z, rsi = a table) -> xmm0, xmm1 = its answer, eax = 0
DEF_FUNC_LOCAL cf_special
    movq rax, xmm0
    call cf_kind
    imul edi, eax, 7
    movq rax, xmm1
    call cf_kind
    add eax, edi
    shl eax, 4
    movsd xmm0, [rsi + rax]
    movsd xmm1, [rsi + rax + 8]
    xor eax, eax
    leave
    ret
END_FUNC cf_special

;; cf_cos_sin(xmm0 = y) -> xmm0 = cos(y), xmm1 = sin(y)
CCS_Y     equ 8
CCS_COS   equ 16
CCS_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL cf_cos_sin, CCS_FRAME
    movsd [rbp - CCS_Y], xmm0
    call cos wrt ..plt
    movsd [rbp - CCS_COS], xmm0
    movsd xmm0, [rbp - CCS_Y]
    call sin wrt ..plt
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CCS_COS]
    leave
    ret
END_FUNC cf_cos_sin

;; cf_infinite(xmm0, xmm1 = z) -> eax = 1 when the real part is an infinity and
;;   the imaginary part finite and not a zero: the answer then takes its signs
;;   from the cosine and the sine of y
;; ABI: leaf
DEF_FUNC_BARE_LOCAL cf_infinite
    mov rcx, 0xffe0000000000000
    movq rax, xmm0
    add rax, rax
    cmp rax, rcx
    jne .no
    movq rax, xmm1
    add rax, rax
    jz .no
    cmp rax, rcx
    jae .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC cf_infinite

; CF_PARTS_INFINITE label -- to label when either part of the result is;
; clobbers xmm2
%macro CF_PARTS_INFINITE 1
    movapd xmm2, xmm0
    andpd xmm2, [rel cf_absmask]
    ucomisd xmm2, [rel cf_inf]
    je %1
    movapd xmm2, xmm1
    andpd xmm2, [rel cf_absmask]
    ucomisd xmm2, [rel cf_inf]
    je %1
%endmacro

;; ============================================================================
;; cf_sqrt(xmm0, xmm1 = z) -> xmm0, xmm1 = its square root, eax = 0
;;
;; s = 2 sqrt(x/8 + |z/8|), which cannot overflow, is one part and y/2s the
;; other.  Two subnormal parts are scaled up first.
;; ============================================================================
CSQ_X     equ 8
CSQ_Y     equ 16
CSQ_AX    equ 24
CSQ_AY    equ 32
CSQ_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC cf_sqrt, CSQ_FRAME
    CF_IF_SPECIAL cf_sqrt_special, .special
    movq rax, xmm0
    movq rcx, xmm1
    or rax, rcx
    add rax, rax
    jz .zero
    movsd [rbp - CSQ_X], xmm0
    movsd [rbp - CSQ_Y], xmm1
    andpd xmm0, [rel cf_absmask]
    andpd xmm1, [rel cf_absmask]
    movsd [rbp - CSQ_AY], xmm1
    movsd xmm2, [rel cf_dbl_min]
    ucomisd xmm2, xmm0
    jbe .normal
    ucomisd xmm2, xmm1
    jbe .normal
    mulsd xmm0, [rel cf_two53]
    mulsd xmm1, [rel cf_two53]
    movsd [rbp - CSQ_AX], xmm0
    call hypot wrt ..plt
    addsd xmm0, [rbp - CSQ_AX]
    sqrtsd xmm0, xmm0
    mulsd xmm0, [rel cf_2m27]
    jmp .have
.normal:
    mulsd xmm0, [rel cf_eighth]
    mulsd xmm1, [rel cf_eighth]
    movsd [rbp - CSQ_AX], xmm0
    call hypot wrt ..plt
    addsd xmm0, [rbp - CSQ_AX]
    sqrtsd xmm0, xmm0
    addsd xmm0, xmm0
.have:
    movsd xmm1, [rbp - CSQ_AY]
    movapd xmm2, xmm0
    addsd xmm2, xmm2
    divsd xmm1, xmm2            ; d
    movsd xmm3, [rbp - CSQ_Y]
    movsd xmm4, [rbp - CSQ_X]
    xor eax, eax
    pxor xmm2, xmm2
    ucomisd xmm4, xmm2
    jae .signed
    movapd xmm2, xmm0
    movapd xmm0, xmm1
    movapd xmm1, xmm2
.signed:
    CF_COPYSIGN xmm1, xmm3
    leave
    ret
.zero:
    pxor xmm0, xmm0
    leave
    ret
.special:
    call cf_special
    leave
    ret
END_FUNC cf_sqrt

;; cf_log_big(xmm0, xmm1 = z) -> xmm0 = log |z| + ln 2 without overflow
DEF_FUNC_LOCAL cf_log_big
    mulsd xmm0, [rel cf_half]
    mulsd xmm1, [rel cf_half]
    call hypot wrt ..plt
    call log wrt ..plt
    addsd xmm0, [rel cf_2ln2]
    leave
    ret
END_FUNC cf_log_big

; The frame of the inverse functions: z and two square roots.
CIV_X     equ 8
CIV_Y     equ 16
CIV_AR    equ 24
CIV_AI    equ 32
CIV_BR    equ 40
CIV_BI    equ 48
CIV_R     equ 56
CIV_FRAME equ 64                ; + 0 pushes = 64, 16-aligned

; CIV_ROOTS -- the roots of the two numbers in xmm0, xmm1 and CIV_BR, CIV_BI
; into CIV_A* and CIV_B*
%macro CIV_ROOTS 0
    call cf_sqrt
    movsd [rbp - CIV_AR], xmm0
    movsd [rbp - CIV_AI], xmm1
    movsd xmm0, [rbp - CIV_BR]
    movsd xmm1, [rbp - CIV_BI]
    call cf_sqrt
    movsd [rbp - CIV_BR], xmm0
    movsd [rbp - CIV_BI], xmm1
%endmacro

;; ============================================================================
;; cf_acos(xmm0, xmm1 = z) -> xmm0, xmm1 = its arc cosine, eax = 0
;; ============================================================================
DEF_FUNC cf_acos, CIV_FRAME
    CF_IF_SPECIAL cf_acos_special, .special
    movsd [rbp - CIV_X], xmm0
    movsd [rbp - CIV_Y], xmm1
    CF_IF_LARGE .large
    movsd xmm2, [rel cf_one]
    addsd xmm2, xmm0
    movsd [rbp - CIV_BR], xmm2
    movsd [rbp - CIV_BI], xmm1
    movsd xmm2, [rel cf_one]
    subsd xmm2, xmm0
    movapd xmm0, xmm2
    xorpd xmm1, [rel cf_signmask]
    CIV_ROOTS                   ; of 1 - z and 1 + z
    movsd xmm1, [rbp - CIV_BR]
    movsd xmm0, [rbp - CIV_AR]
    call atan2 wrt ..plt
    addsd xmm0, xmm0
    movsd [rbp - CIV_R], xmm0
    movsd xmm0, [rbp - CIV_BR]
    mulsd xmm0, [rbp - CIV_AI]
    movsd xmm1, [rbp - CIV_BI]
    mulsd xmm1, [rbp - CIV_AR]
    subsd xmm0, xmm1
    call asinh wrt ..plt
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CIV_R]
    xor eax, eax
    leave
    ret
.large:
    movsd xmm2, [rbp - CIV_X]
    movapd xmm0, xmm1
    andpd xmm0, [rel cf_absmask]
    movapd xmm1, xmm2
    call atan2 wrt ..plt
    movsd [rbp - CIV_R], xmm0
    movsd xmm0, [rbp - CIV_X]
    movsd xmm1, [rbp - CIV_Y]
    call cf_log_big
    movsd xmm2, [rbp - CIV_Y]
    xorpd xmm2, [rel cf_signmask]
    CF_COPYSIGN xmm0, xmm2
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CIV_R]
    xor eax, eax
    leave
    ret
.special:
    call cf_special
    leave
    ret
END_FUNC cf_acos

;; ============================================================================
;; cf_acosh(xmm0, xmm1 = z) -> xmm0, xmm1 = its inverse hyperbolic cosine,
;;   eax = 0
;; ============================================================================
DEF_FUNC cf_acosh, CIV_FRAME
    CF_IF_SPECIAL cf_acosh_special, .special
    movsd [rbp - CIV_X], xmm0
    movsd [rbp - CIV_Y], xmm1
    CF_IF_LARGE .large
    movapd xmm2, xmm0
    addsd xmm2, [rel cf_one]
    movsd [rbp - CIV_BR], xmm2
    movsd [rbp - CIV_BI], xmm1
    subsd xmm0, [rel cf_one]
    CIV_ROOTS                   ; of z - 1 and z + 1
    movsd xmm0, [rbp - CIV_AI]
    movsd xmm1, [rbp - CIV_BR]
    call atan2 wrt ..plt
    addsd xmm0, xmm0
    movsd [rbp - CIV_R], xmm0
    movsd xmm0, [rbp - CIV_AR]
    mulsd xmm0, [rbp - CIV_BR]
    movsd xmm1, [rbp - CIV_AI]
    mulsd xmm1, [rbp - CIV_BI]
    addsd xmm0, xmm1
    call asinh wrt ..plt
    jmp .have
.large:
    movapd xmm2, xmm0
    movapd xmm0, xmm1
    movapd xmm1, xmm2
    call atan2 wrt ..plt
    movsd [rbp - CIV_R], xmm0
    movsd xmm0, [rbp - CIV_X]
    movsd xmm1, [rbp - CIV_Y]
    call cf_log_big
.have:
    movsd xmm1, [rbp - CIV_R]
    xor eax, eax
    leave
    ret
.special:
    call cf_special
    leave
    ret
END_FUNC cf_acosh

;; ============================================================================
;; cf_asinh(xmm0, xmm1 = z) -> xmm0, xmm1 = its inverse hyperbolic sine, eax = 0
;; ============================================================================
DEF_FUNC cf_asinh, CIV_FRAME
    CF_IF_SPECIAL cf_asinh_special, .special
    movsd [rbp - CIV_X], xmm0
    movsd [rbp - CIV_Y], xmm1
    CF_IF_LARGE .large
    movsd xmm2, [rel cf_one]
    subsd xmm2, xmm1
    movsd [rbp - CIV_BR], xmm2
    movsd [rbp - CIV_BI], xmm0
    movsd xmm2, [rel cf_one]
    addsd xmm2, xmm1
    movapd xmm1, xmm0
    xorpd xmm1, [rel cf_signmask]
    movapd xmm0, xmm2
    CIV_ROOTS                   ; of 1 - iz and 1 + iz
    movsd xmm0, [rbp - CIV_AR]
    mulsd xmm0, [rbp - CIV_BI]
    movsd xmm1, [rbp - CIV_BR]
    mulsd xmm1, [rbp - CIV_AI]
    subsd xmm0, xmm1
    call asinh wrt ..plt
    movsd [rbp - CIV_R], xmm0
    movsd xmm1, [rbp - CIV_AR]
    mulsd xmm1, [rbp - CIV_BR]
    movsd xmm2, [rbp - CIV_AI]
    mulsd xmm2, [rbp - CIV_BI]
    subsd xmm1, xmm2
    jmp .angle
.large:
    call cf_log_big
    movsd xmm2, [rbp - CIV_X]
    CF_COPYSIGN xmm0, xmm2
    movsd [rbp - CIV_R], xmm0
    movapd xmm1, xmm2
    andpd xmm1, [rel cf_absmask]
.angle:
    movsd xmm0, [rbp - CIV_Y]
    call atan2 wrt ..plt
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CIV_R]
    xor eax, eax
    leave
    ret
.special:
    call cf_special
    leave
    ret
END_FUNC cf_asinh

;; ============================================================================
;; cf_atanh(xmm0, xmm1 = z) -> xmm0, xmm1 = its inverse hyperbolic tangent,
;;   eax = CF_EDOM at 1 and -1
;; ============================================================================
CAT_NEG   equ CIV_AR            ; a sign to turn both parts over with, or 0
CAT_AY    equ CIV_AI
DEF_FUNC cf_atanh, CIV_FRAME
    CF_IF_SPECIAL cf_atanh_special, .special
    ; atanh(z) = -atanh(-z) leaves a real part that is not negative.
    pxor xmm3, xmm3
    ucomisd xmm0, xmm3
    jae .reduced
    movapd xmm3, [rel cf_signmask]
    xorpd xmm0, xmm3
    xorpd xmm1, xmm3
.reduced:
    movsd [rbp - CAT_NEG], xmm3
    movsd [rbp - CIV_X], xmm0
    movsd [rbp - CIV_Y], xmm1
    movapd xmm2, xmm1
    andpd xmm2, [rel cf_absmask]
    movsd [rbp - CAT_AY], xmm2
    ucomisd xmm0, [rel cf_sqrt_large]
    ja .large
    ucomisd xmm2, [rel cf_sqrt_large]
    ja .large
    ucomisd xmm0, [rel cf_one]
    jne .usual
    movsd xmm3, [rel cf_sqrt_min]
    ucomisd xmm3, xmm2
    ja .near_one

.usual:
    movsd xmm4, [rel cf_one]
    subsd xmm4, xmm0            ; 1 - x
    movapd xmm5, xmm0
    addsd xmm5, [rel cf_one]
    mulsd xmm5, xmm4
    movapd xmm3, xmm2
    mulsd xmm3, xmm2            ; ay ** 2
    subsd xmm5, xmm3
    movsd [rbp - CIV_R], xmm5
    mulsd xmm4, xmm4
    addsd xmm4, xmm3
    mulsd xmm0, [rel cf_four]
    divsd xmm0, xmm4
    call cf_log1p
    mulsd xmm0, [rel cf_quarter]
    movsd [rbp - CAT_AY], xmm0
    movsd xmm0, [rbp - CIV_Y]
    mulsd xmm0, [rel cf_m2]
    movsd xmm1, [rbp - CIV_R]
    call atan2 wrt ..plt
    xorpd xmm0, [rel cf_signmask]
    mulsd xmm0, [rel cf_half]
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CAT_AY]
    jmp .signed

.large:                         ; 1/z, and i pi/2 with the sign of y
    mulsd xmm0, [rel cf_half]
    mulsd xmm1, [rel cf_half]
    call hypot wrt ..plt
    movsd xmm2, [rbp - CIV_X]
    mulsd xmm2, [rel cf_quarter]
    divsd xmm2, xmm0
    divsd xmm2, xmm0
    movapd xmm0, xmm2
    movsd xmm1, [rel cf_pi2]
    movsd xmm2, [rbp - CIV_Y]
    CF_COPYSIGN xmm1, xmm2
    jmp .signed

.near_one:
    pxor xmm3, xmm3
    ucomisd xmm2, xmm3
    je .pole
    movapd xmm0, xmm2
    movsd xmm1, [rel cf_two]
    call hypot wrt ..plt
    sqrtsd xmm1, xmm0
    sqrtsd xmm0, [rbp - CAT_AY]
    divsd xmm0, xmm1
    call log wrt ..plt
    xorpd xmm0, [rel cf_signmask]
    movsd [rbp - CIV_R], xmm0
    movsd xmm0, [rel cf_two]
    movsd xmm1, [rbp - CAT_AY]
    xorpd xmm1, [rel cf_signmask]
    call atan2 wrt ..plt
    mulsd xmm0, [rel cf_half]
    movsd xmm2, [rbp - CIV_Y]
    CF_COPYSIGN xmm0, xmm2
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CIV_R]

.signed:
    movsd xmm3, [rbp - CAT_NEG]
    xorpd xmm0, xmm3
    xorpd xmm1, xmm3
    xor eax, eax
    leave
    ret
.pole:
    movsd xmm0, [rel cf_inf]
    mov eax, CF_EDOM
    leave
    ret
.special:
    call cf_special
    leave
    ret
END_FUNC cf_atanh

;; cf_log1p(xmm0 = x) -> xmm0 = log(1 + x), a zero with its own sign
DEF_FUNC_LOCAL cf_log1p
    pxor xmm1, xmm1
    ucomisd xmm0, xmm1
    je .out
    call log1p wrt ..plt
.out:
    leave
    ret
END_FUNC cf_log1p

; The frame of exp and the hyperbolic functions.
CHY_X     equ 8
CHY_Y     equ 16
CHY_COS   equ 24
CHY_SIN   equ 32
CHY_A     equ 40
CHY_B     equ 48
CHY_FRAME equ 48                ; + 0 pushes = 48, 16-aligned

;; ============================================================================
;; cf_hyperbolic(xmm0, xmm1 = z, rsi = the table of cosh or of sinh, edi = 0
;;   for cosh and 1 for sinh) -> xmm0, xmm1 = that of z, eax = CF_E*
;;
;; cosh z = cos y cosh x + i sin y sinh x, and sinh z has the two of x the other
;; way round.  They are taken at x - 1 and scaled by e where they would
;; overflow on the way to a result that does not.
;; ============================================================================
CHY_SINH  equ 56
CHY_TABLE equ 64
CHP_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL cf_hyperbolic, CHP_FRAME
    movsd [rbp - CHY_X], xmm0
    movsd [rbp - CHY_Y], xmm1
    mov [rbp - CHY_SINH], rdi
    mov [rbp - CHY_TABLE], rsi
    mov rcx, 0xffe0000000000000
    movq rax, xmm0
    add rax, rax
    cmp rax, rcx
    jae .special
    movq rax, xmm1
    add rax, rax
    cmp rax, rcx
    jae .special

    movapd xmm0, xmm1
    call cf_cos_sin
    movsd [rbp - CHY_COS], xmm0
    movsd [rbp - CHY_SIN], xmm1
    movsd xmm0, [rbp - CHY_X]
    movapd xmm1, xmm0
    andpd xmm1, [rel cf_absmask]
    ucomisd xmm1, [rel cf_log_large]
    ja .reduced
    call .pair
    jmp .multiplied
.reduced:
    movsd xmm1, [rel cf_one]
    CF_COPYSIGN xmm1, xmm0
    subsd xmm0, xmm1
    call .pair
    mulsd xmm0, [rel cf_e]
    mulsd xmm1, [rel cf_e]
.multiplied:
    CF_PARTS_INFINITE .range
    xor eax, eax
    leave
    ret
.range:
    mov eax, CF_ERANGE
    leave
    ret

; cos y and sin y times the hyperbolic functions of xmm0
.pair:
    sub rsp, 8
    movsd [rbp - CHY_A], xmm0
    call cosh wrt ..plt
    movsd [rbp - CHY_B], xmm0
    movsd xmm0, [rbp - CHY_A]
    call sinh wrt ..plt
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CHY_B]
    cmp qword [rbp - CHY_SINH], 0
    je .ordered
    movapd xmm0, xmm1
    movsd xmm1, [rbp - CHY_B]
.ordered:
    mulsd xmm0, [rbp - CHY_COS]
    mulsd xmm1, [rbp - CHY_SIN]
    add rsp, 8
    ret

.special:
    call cf_infinite
    test eax, eax
    jz .from_table
    movapd xmm0, xmm1
    call cf_cos_sin
    movsd xmm2, [rel cf_inf]
    CF_COPYSIGN xmm2, xmm0
    movsd xmm3, [rel cf_inf]
    CF_COPYSIGN xmm3, xmm1
    movapd xmm0, xmm2
    movapd xmm1, xmm3
    xor eax, eax
    cmp qword [rbp - CHY_X], 0
    jge .special_out
    cmp qword [rbp - CHY_SINH], 0
    jne .negate_real
    xorpd xmm1, [rel cf_signmask]
    leave
    ret
.negate_real:
    xorpd xmm0, [rel cf_signmask]
.special_out:
    leave
    ret
.from_table:
    mov rsi, [rbp - CHY_TABLE]
    call cf_special
    ; An error for an infinite y, unless x is a NaN.
    movsd xmm2, [rbp - CHY_X]
    ucomisd xmm2, xmm2
    jp .special_out
    movsd xmm2, [rbp - CHY_Y]
    andpd xmm2, [rel cf_absmask]
    ucomisd xmm2, [rel cf_inf]
    jp .special_out
    jne .special_out
    mov eax, CF_EDOM
    leave
    ret
END_FUNC cf_hyperbolic

;; cf_cosh(xmm0, xmm1 = z) -> xmm0, xmm1 = its hyperbolic cosine, eax = CF_E*
DEF_FUNC_BARE cf_cosh
    lea rsi, [rel cf_cosh_special]
    xor edi, edi
    jmp cf_hyperbolic
END_FUNC cf_cosh

;; cf_sinh(xmm0, xmm1 = z) -> xmm0, xmm1 = its hyperbolic sine, eax = CF_E*
DEF_FUNC_BARE cf_sinh
    lea rsi, [rel cf_sinh_special]
    mov edi, 1
    jmp cf_hyperbolic
END_FUNC cf_sinh

;; ============================================================================
;; cf_tanh(xmm0, xmm1 = z) -> xmm0, xmm1 = its hyperbolic tangent, eax = CF_E*
;;
;; (tanh x (1 + tan(y)**2) + i tan y / cosh(x)**2) / (1 + (tan y tanh x)**2)
;; ============================================================================
DEF_FUNC cf_tanh, CHY_FRAME
    movsd [rbp - CHY_X], xmm0
    movsd [rbp - CHY_Y], xmm1
    CF_IF_SPECIAL cf_tanh_special, .special
    movapd xmm1, xmm0
    andpd xmm1, [rel cf_absmask]
    ucomisd xmm1, [rel cf_log_large]
    ja .large
    call tanh wrt ..plt
    movsd [rbp - CHY_A], xmm0   ; tx
    movsd xmm0, [rbp - CHY_Y]
    call tan wrt ..plt
    movsd [rbp - CHY_B], xmm0   ; ty
    movsd xmm0, [rbp - CHY_X]
    call cosh wrt ..plt
    movsd xmm2, [rel cf_one]
    divsd xmm2, xmm0            ; cx
    movsd xmm0, [rbp - CHY_A]
    movsd xmm1, [rbp - CHY_B]
    movapd xmm3, xmm0
    mulsd xmm3, xmm1
    mulsd xmm3, xmm3
    addsd xmm3, [rel cf_one]    ; the denominator
    movapd xmm4, xmm1
    mulsd xmm4, xmm1
    addsd xmm4, [rel cf_one]
    mulsd xmm0, xmm4
    divsd xmm0, xmm3
    divsd xmm1, xmm3
    mulsd xmm1, xmm2
    mulsd xmm1, xmm2
    xor eax, eax
    leave
    ret
.large:
    movapd xmm0, xmm1
    mulsd xmm0, [rel cf_m2]
    call exp wrt ..plt
    movsd [rbp - CHY_A], xmm0
    movsd xmm0, [rbp - CHY_Y]
    call cf_cos_sin
    mulsd xmm1, [rel cf_four]
    mulsd xmm1, xmm0
    mulsd xmm1, [rbp - CHY_A]
.unit:
    movsd xmm0, [rel cf_one]
    movsd xmm2, [rbp - CHY_X]
    CF_COPYSIGN xmm0, xmm2
    xor eax, eax
    leave
    ret
.special:
    call cf_infinite
    test eax, eax
    jz .from_table
    movapd xmm0, xmm1
    call cf_cos_sin
    addsd xmm1, xmm1
    mulsd xmm1, xmm0
    andpd xmm1, [rel cf_signmask]
    jmp .unit
.from_table:
    lea rsi, [rel cf_tanh_special]
    call cf_special
    ; An error for an infinite y and a finite x.
    movsd xmm2, [rbp - CHY_Y]
    andpd xmm2, [rel cf_absmask]
    ucomisd xmm2, [rel cf_inf]
    jp .special_out
    jne .special_out
    mov rdx, [rbp - CHY_X]
    add rdx, rdx
    mov rcx, 0xffe0000000000000
    cmp rdx, rcx
    jae .special_out
    mov eax, CF_EDOM
.special_out:
    leave
    ret
END_FUNC cf_tanh

;; ============================================================================
;; cf_exp(xmm0, xmm1 = z) -> xmm0, xmm1 = e to the z, eax = CF_E*
;; ============================================================================
DEF_FUNC cf_exp, CHY_FRAME
    movsd [rbp - CHY_X], xmm0
    movsd [rbp - CHY_Y], xmm1
    CF_IF_SPECIAL cf_exp_special, .special
    movsd xmm2, [rel cf_one]
    movsd [rbp - CHY_B], xmm2
    ucomisd xmm0, [rel cf_log_large]
    jbe .fits
    subsd xmm0, xmm2
    movsd xmm2, [rel cf_e]
    movsd [rbp - CHY_B], xmm2
.fits:
    call exp wrt ..plt
    movsd [rbp - CHY_A], xmm0
    movsd xmm0, [rbp - CHY_Y]
    call cf_cos_sin
    mulsd xmm0, [rbp - CHY_A]
    mulsd xmm1, [rbp - CHY_A]
    mulsd xmm0, [rbp - CHY_B]
    mulsd xmm1, [rbp - CHY_B]
    CF_PARTS_INFINITE .range
    xor eax, eax
    leave
    ret
.range:
    mov eax, CF_ERANGE
    leave
    ret
.special:
    call cf_infinite
    test eax, eax
    jz .from_table
    movapd xmm0, xmm1
    call cf_cos_sin
    pxor xmm2, xmm2
    cmp qword [rbp - CHY_X], 0
    jl .magnitude
    movsd xmm2, [rel cf_inf]
.magnitude:
    movapd xmm3, xmm2
    CF_COPYSIGN xmm2, xmm0
    CF_COPYSIGN xmm3, xmm1
    movapd xmm0, xmm2
    movapd xmm1, xmm3
    xor eax, eax
    leave
    ret
.from_table:
    lea rsi, [rel cf_exp_special]
    call cf_special
    ; An error for an infinite y, unless x is a NaN or -inf.
    movsd xmm2, [rbp - CHY_Y]
    andpd xmm2, [rel cf_absmask]
    ucomisd xmm2, [rel cf_inf]
    jp .special_out
    jne .special_out
    movsd xmm2, [rbp - CHY_X]
    ucomisd xmm2, xmm2
    jp .special_out
    mov rcx, CF_NINF
    cmp [rbp - CHY_X], rcx
    je .special_out
    mov eax, CF_EDOM
.special_out:
    leave
    ret
END_FUNC cf_exp

;; ============================================================================
;; cf_log(xmm0, xmm1 = z) -> xmm0, xmm1 = its logarithm, eax = CF_EDOM at zero
;;
;; log |z| loses accuracy where |z| is subnormal or near 1, and overflows where
;; |z| does though z does not.  Each has a way round it.
;; ============================================================================
CLG_X     equ 8
CLG_Y     equ 16
CLG_AX    equ 24
CLG_AY    equ 32
CLG_R     equ 40
CLG_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC cf_log, CLG_FRAME
    CF_IF_SPECIAL cf_log_special, .special
    movsd [rbp - CLG_X], xmm0
    movsd [rbp - CLG_Y], xmm1
    andpd xmm0, [rel cf_absmask]
    andpd xmm1, [rel cf_absmask]
    movsd [rbp - CLG_AX], xmm0
    movsd [rbp - CLG_AY], xmm1
    ucomisd xmm0, [rel cf_large]
    ja .large
    ucomisd xmm1, [rel cf_large]
    ja .large
    movsd xmm2, [rel cf_dbl_min]
    ucomisd xmm2, xmm0
    jbe .normal
    ucomisd xmm2, xmm1
    ja .subnormal
.normal:
    call hypot wrt ..plt
    ucomisd xmm0, [rel cf_0_71]
    jb .plain
    movsd xmm1, [rel cf_1_73]
    ucomisd xmm1, xmm0
    jb .plain
    ; log1p of |z|**2 - 1, put together from the larger part.
    movsd xmm1, [rbp - CLG_AX]
    movsd xmm2, [rbp - CLG_AY]
    ucomisd xmm1, xmm2
    ja .ordered
    movapd xmm2, xmm1
    movsd xmm1, [rbp - CLG_AY]
.ordered:
    movapd xmm0, xmm1
    subsd xmm0, [rel cf_one]
    addsd xmm1, [rel cf_one]
    mulsd xmm0, xmm1
    mulsd xmm2, xmm2
    addsd xmm0, xmm2
    call cf_log1p
    mulsd xmm0, [rel cf_half]
    jmp .have_real
.plain:
    call log wrt ..plt
    jmp .have_real
.large:
    mulsd xmm0, [rel cf_half]
    mulsd xmm1, [rel cf_half]
    call hypot wrt ..plt
    call log wrt ..plt
    addsd xmm0, [rel cf_ln2]
    jmp .have_real
.subnormal:
    mulsd xmm0, [rel cf_two53]
    mulsd xmm1, [rel cf_two53]
    call hypot wrt ..plt
    pxor xmm1, xmm1
    ucomisd xmm0, xmm1
    je .zero
    call log wrt ..plt
    subsd xmm0, [rel cf_53ln2]
.have_real:
    call .angle
    xor eax, eax
    leave
    ret
.zero:
    movsd xmm0, [rel cf_inf]
    xorpd xmm0, [rel cf_signmask]
    call .angle
    mov eax, CF_EDOM
    leave
    ret
.special:
    call cf_special
    leave
    ret

; The argument of z beside the real part in xmm0
.angle:
    sub rsp, 8
    movsd [rbp - CLG_R], xmm0
    movsd xmm0, [rbp - CLG_Y]
    movsd xmm1, [rbp - CLG_X]
    call atan2 wrt ..plt
    movapd xmm1, xmm0
    movsd xmm0, [rbp - CLG_R]
    add rsp, 8
    ret
END_FUNC cf_log

;; cf_log10(xmm0, xmm1 = z) -> xmm0, xmm1 = its logarithm to base 10, eax as
;;   cf_log
DEF_FUNC cf_log10
    call cf_log
    divsd xmm0, [rel cf_ln10]
    divsd xmm1, [rel cf_ln10]
    leave
    ret
END_FUNC cf_log10

; CF_ROTATED name, hyperbolic -- name of z is -i times hyperbolic of iz
%macro CF_ROTATED 2
DEF_FUNC cf_%1
    CF_TO_I_Z
    call cf_%2
    CF_TIMES_MINUS_I
    leave
    ret
END_FUNC cf_%1
%endmacro

;; cf_asin, cf_atan, cf_sin, cf_tan(xmm0, xmm1 = z) -> xmm0, xmm1 = that of z,
;;   eax = CF_E*
CF_ROTATED asin, asinh
CF_ROTATED atan, atanh
CF_ROTATED sin,  sinh
CF_ROTATED tan,  tanh

;; cf_cos(xmm0, xmm1 = z) -> xmm0, xmm1 = its cosine, eax = CF_E*
DEF_FUNC_BARE cf_cos
    CF_TO_I_Z
    jmp cf_cosh
END_FUNC cf_cos

;; ============================================================================
;; cf_rect(xmm0 = r, xmm1 = phi) -> xmm0, xmm1 = r e**(i phi), eax = CF_EDOM for
;;   an infinite phi and an r that is neither a zero nor a NaN
;; ============================================================================
DEF_FUNC cf_rect, CHY_FRAME
    movsd [rbp - CHY_X], xmm0
    movsd [rbp - CHY_Y], xmm1
    CF_IF_SPECIAL cf_rect_special, .special
    pxor xmm2, xmm2
    ucomisd xmm1, xmm2
    je .real
    movapd xmm0, xmm1
    call cf_cos_sin
    mulsd xmm0, [rbp - CHY_X]
    mulsd xmm1, [rbp - CHY_X]
    xor eax, eax
    leave
    ret
.real:
    mulsd xmm1, xmm0
    xor eax, eax
    leave
    ret
.special:
    call cf_infinite
    test eax, eax
    jz .from_table
    movapd xmm0, xmm1
    call cf_cos_sin
    movsd xmm2, [rbp - CHY_X]
    andpd xmm2, [rel cf_signmask]
    movsd xmm3, [rel cf_inf]
    CF_COPYSIGN xmm3, xmm0
    movsd xmm4, [rel cf_inf]
    CF_COPYSIGN xmm4, xmm1
    movapd xmm0, xmm3
    movapd xmm1, xmm4
    xorpd xmm0, xmm2
    xorpd xmm1, xmm2
    xor eax, eax
    leave
    ret
.from_table:
    call cf_special
    movsd xmm2, [rbp - CHY_Y]
    andpd xmm2, [rel cf_absmask]
    ucomisd xmm2, [rel cf_inf]
    jp .special_out
    jne .special_out
    movsd xmm2, [rbp - CHY_X]
    pxor xmm3, xmm3
    ucomisd xmm2, xmm3
    jp .special_out
    je .special_out
    mov eax, CF_EDOM
.special_out:
    leave
    ret
END_FUNC cf_rect
