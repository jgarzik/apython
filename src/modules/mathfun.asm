; mathfun.asm - the numeric functions math does not leave to libm.
;
; CPython computes gamma, lgamma and the norm behind hypot and dist itself, and
; its answers differ from libm's in the last place.  These take the same steps
; in the same order, so they round as it does.

%include "macros.inc"
%include "object.inc"

extern exp
extern fmod
extern log
extern pow
extern sin
extern cos

section .rodata
align 16
; The coefficients of the Lanczos sum, numerator and denominator side by side.
mf_lanczos:
    dq 23531376880.41076, 0.0
    dq 42919803642.6491, 39916800.0
    dq 35711959237.35567, 120543840.0
    dq 17921034426.03721, 150917976.0
    dq 6039542586.352028, 105258076.0
    dq 1439720407.3117216, 45995730.0
    dq 248874557.86205417, 13339535.0
    dq 31426415.585400194, 2637558.0
    dq 2876370.6289353725, 357423.0
    dq 186056.26539522348, 32670.0
    dq 8071.672002365816, 1925.0
    dq 210.82427775157936, 66.0
    dq 2.5066282746310002, 1.0
mf_lanczos_end:
mf_absmask:     dq 0x7fffffffffffffff, 0x7fffffffffffffff
mf_signmask:    dq 0x8000000000000000, 0x8000000000000000
mf_gamma_int:                   ; gamma(1) to gamma(23)
    dq 1.0, 1.0, 2.0, 6.0
    dq 24.0, 120.0, 720.0, 5040.0
    dq 40320.0, 362880.0, 3628800.0, 39916800.0
    dq 479001600.0, 6227020800.0, 87178291200.0, 1307674368000.0
    dq 20922789888000.0, 355687428096000.0, 6402373705728000.0, 1.21645100408832e+17
    dq 2.43290200817664e+18, 5.109094217170944e+19, 1.1240007277776077e+21
MF_GAMMA_INT    equ ($ - mf_gamma_int) / 8
mf_g:           dq 6.024680040776729583740234375
mf_g_minus_half: dq 5.524680040776729583740234375
mf_pi:          dq 3.141592653589793238462643383279502884197
mf_minus_pi:    dq -3.141592653589793238462643383279502884197
mf_logpi:       dq 1.144729885849400174143427351353058711647
mf_nan:         dq 0x7ff8000000000000
mf_inf:         dq 0x7ff0000000000000
mf_dbl_min:     dq 0x0010000000000000
mf_two54:       dq 18014398509481984.0
mf_split:       dq 134217729.0  ; 2**27 + 1, Veltkamp's constant
mf_tiny:        dq 1e-20
mf_quarter:     dq 0.25
mf_half:        dq 0.5
mf_one:         dq 1.0
mf_1_5:         dq 1.5
mf_two:         dq 2.0
mf_five:        dq 5.0
mf_140:         dq 140.0
mf_200:         dq 200.0

section .text

;; ============================================================================
;; mf_sinpi(xmm0 = x, finite) -> xmm0 = sin(pi*x)
;; ============================================================================
MSP_X     equ 8
MSP_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL mf_sinpi, MSP_FRAME
    movsd [rbp - MSP_X], xmm0
    andpd xmm0, [rel mf_absmask]
    movsd xmm1, [rel mf_two]
    call fmod wrt ..plt         ; y, in [0, 2)
    movapd xmm1, xmm0
    addsd xmm1, xmm1
    cvttsd2si eax, xmm1         ; n, 2y to the nearest, a half away from zero
    cvtsi2sd xmm2, eax
    subsd xmm1, xmm2
    xor ecx, ecx
    ucomisd xmm1, [rel mf_half]
    setae cl
    add eax, ecx
    cmp eax, 1
    jb .sine
    je .one
    cmp eax, 3
    jb .two
    je .three
    subsd xmm0, [rel mf_two]
.sine:
    mulsd xmm0, [rel mf_pi]
    call sin wrt ..plt
    jmp .signed
.one:
    subsd xmm0, [rel mf_half]
    mulsd xmm0, [rel mf_pi]
    call cos wrt ..plt
    jmp .signed
.two:
    movsd xmm1, [rel mf_one]    ; not sin(pi*(y-1)) turned over: y = 1 is 0.0
    subsd xmm1, xmm0
    movapd xmm0, xmm1
    jmp .sine
.three:
    subsd xmm0, [rel mf_1_5]
    mulsd xmm0, [rel mf_pi]
    call cos wrt ..plt
    xorpd xmm0, [rel mf_signmask]
.signed:
    movsd xmm1, [rbp - MSP_X]
    andpd xmm1, [rel mf_signmask]
    xorpd xmm0, xmm1
    leave
    ret
END_FUNC mf_sinpi

;; mf_lanczos_sum(xmm0 = x, positive) -> xmm0 = the Lanczos sum at x
;;
;; From 5 up as a function of 1/x, which cannot overflow.
;; ABI: leaf
DEF_FUNC_BARE_LOCAL mf_lanczos_sum
    ucomisd xmm0, [rel mf_five]
    unpcklpd xmm0, xmm0
    pxor xmm1, xmm1             ; the numerator and the denominator
    lea rax, [rel mf_lanczos]
    lea rcx, [rel mf_lanczos_end]
    jae .large
.small:
    sub rcx, 16
    mulpd xmm1, xmm0
    addpd xmm1, [rcx]
    cmp rcx, rax
    ja .small
    jmp .ratio
.large:
    divpd xmm1, xmm0
    addpd xmm1, [rax]
    add rax, 16
    cmp rax, rcx
    jb .large
.ratio:
    movapd xmm0, xmm1
    unpckhpd xmm1, xmm1
    divsd xmm0, xmm1
    ret
END_FUNC mf_lanczos_sum

;; ============================================================================
;; m_tgamma(xmm0 = x, no pole) -> xmm0 = gamma(x); infinite when it overflows,
;;   and a NaN for -inf
;; ============================================================================
MTG_X     equ 8
MTG_ABS   equ 16
MTG_Y     equ 24                ; |x| + g - 0.5, as it rounds
MTG_Z     equ 32                ; what the rounding did, scaled for use on R
MTG_R     equ 40
MTG_POW   equ 48
MTG_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC m_tgamma, MTG_FRAME
    movsd [rbp - MTG_X], xmm0
    movapd xmm1, xmm0
    andpd xmm1, [rel mf_absmask]
    movsd [rbp - MTG_ABS], xmm1
    ucomisd xmm1, [rel mf_inf]
    jp .out
    je .infinite
    roundsd xmm2, xmm0, 9       ; the floor
    ucomisd xmm2, xmm0
    jne .fraction
    cvttsd2si rax, xmm0         ; a positive integer: the others are poles
    cmp rax, MF_GAMMA_INT
    ja .fraction                ; too large, or no i64 at all
    lea rcx, [rel mf_gamma_int - 8]
    movsd xmm0, [rcx + rax*8]
    leave
    ret
.infinite:
    pxor xmm2, xmm2
    ucomisd xmm0, xmm2
    ja .out
    movsd xmm0, [rel mf_nan]
    leave
    ret

.fraction:
    movsd xmm2, [rel mf_tiny]
    ucomisd xmm2, xmm1
    jbe .not_tiny
    movsd xmm1, [rel mf_one]
    divsd xmm1, xmm0
    movapd xmm0, xmm1
    leave
    ret
.not_tiny:
    ucomisd xmm1, [rel mf_200]
    jbe .sized
    ucomisd xmm0, [rel mf_200]
    ja .overflow
    call mf_sinpi               ; below -200 only a zero is left, and its sign
    pxor xmm1, xmm1
    divsd xmm1, xmm0
    movapd xmm0, xmm1
    leave
    ret
.overflow:
    movsd xmm0, [rel mf_inf]
.out:
    leave
    ret

.sized:
    movsd xmm2, [rel mf_g_minus_half]
    movapd xmm3, xmm1
    addsd xmm3, xmm2            ; y
    movsd [rbp - MTG_Y], xmm3
    ; Take the larger away first: what is left then is the rounding.
    movapd xmm4, xmm3
    ucomisd xmm1, xmm2
    ja .abs_first
    subsd xmm4, xmm2
    subsd xmm4, xmm1
    jmp .have_error
.abs_first:
    subsd xmm4, xmm1
    subsd xmm4, xmm2
.have_error:
    mulsd xmm4, [rel mf_g]
    divsd xmm4, xmm3
    movsd [rbp - MTG_Z], xmm4
    pxor xmm2, xmm2
    ucomisd xmm0, xmm2
    ja .positive

    ; The reflection formula, over what the positive side multiplies by.
    movapd xmm0, xmm1
    call mf_sinpi
    movsd xmm1, [rel mf_minus_pi]
    divsd xmm1, xmm0
    divsd xmm1, [rbp - MTG_ABS]
    movsd [rbp - MTG_R], xmm1
    movsd xmm0, [rbp - MTG_Y]
    call exp wrt ..plt
    mulsd xmm0, [rbp - MTG_R]
    movsd [rbp - MTG_R], xmm0
    movsd xmm0, [rbp - MTG_ABS]
    call mf_lanczos_sum
    movsd xmm1, [rbp - MTG_R]
    divsd xmm1, xmm0
    movsd xmm0, [rbp - MTG_Z]
    mulsd xmm0, xmm1
    subsd xmm1, xmm0
    movsd [rbp - MTG_R], xmm1
    call .power
    movsd xmm1, [rbp - MTG_R]
    divsd xmm1, xmm0
    test eax, eax
    jz .negative_done
    divsd xmm1, xmm0
.negative_done:
    movapd xmm0, xmm1
    leave
    ret

.positive:
    movsd xmm0, [rbp - MTG_Y]
    call exp wrt ..plt
    movsd [rbp - MTG_R], xmm0
    movsd xmm0, [rbp - MTG_ABS]
    call mf_lanczos_sum
    divsd xmm0, [rbp - MTG_R]
    movsd xmm1, [rbp - MTG_Z]
    mulsd xmm1, xmm0
    addsd xmm0, xmm1
    movsd [rbp - MTG_R], xmm0
    call .power
    movsd xmm1, [rbp - MTG_R]
    mulsd xmm1, xmm0
    test eax, eax
    jz .positive_done
    mulsd xmm1, xmm0
.positive_done:
    movapd xmm0, xmm1
    leave
    ret

; xmm0 = y ** (|x| - 0.5) and eax = 0, or from 140 up, where that could
; overflow on the way to a result that does not, its square root and eax = 1.
.power:
    sub rsp, 8
    movsd xmm1, [rbp - MTG_ABS]
    ucomisd xmm1, [rel mf_140]
    jae .root
    subsd xmm1, [rel mf_half]
    movsd xmm0, [rbp - MTG_Y]
    call pow wrt ..plt
    xor eax, eax
    add rsp, 8
    ret
.root:
    mulsd xmm1, [rel mf_half]
    subsd xmm1, [rel mf_quarter]
    movsd xmm0, [rbp - MTG_Y]
    call pow wrt ..plt
    mov eax, 1
    add rsp, 8
    ret
END_FUNC m_tgamma

;; ============================================================================
;; m_lgamma(xmm0 = x, no pole) -> xmm0 = the log of |gamma(x)|
;; ============================================================================
MLY_X     equ 8
MLY_ABS   equ 16
MLY_R     equ 24
MLY_SIN   equ 32
MLY_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC m_lgamma, MLY_FRAME
    movsd [rbp - MLY_X], xmm0
    movapd xmm1, xmm0
    andpd xmm1, [rel mf_absmask]
    movsd [rbp - MLY_ABS], xmm1
    ucomisd xmm1, [rel mf_inf]
    jp .out
    je .infinite
    ucomisd xmm0, [rel mf_one]
    je .zero
    ucomisd xmm0, [rel mf_two]
    je .zero
    movsd xmm2, [rel mf_tiny]
    ucomisd xmm2, xmm1
    jbe .sum
    movapd xmm0, xmm1
    call log wrt ..plt
    xorpd xmm0, [rel mf_signmask]
    leave
    ret
.infinite:
    movapd xmm0, xmm1
.out:
    leave
    ret
.zero:
    pxor xmm0, xmm0
    leave
    ret
.sum:
    movapd xmm0, xmm1
    call mf_lanczos_sum
    call log wrt ..plt
    subsd xmm0, [rel mf_g]
    movsd [rbp - MLY_R], xmm0
    movsd xmm0, [rbp - MLY_ABS]
    addsd xmm0, [rel mf_g]
    subsd xmm0, [rel mf_half]
    call log wrt ..plt
    subsd xmm0, [rel mf_one]
    movsd xmm1, [rbp - MLY_ABS]
    subsd xmm1, [rel mf_half]
    mulsd xmm0, xmm1
    addsd xmm0, [rbp - MLY_R]
    pxor xmm1, xmm1
    ucomisd xmm1, [rbp - MLY_X]
    jbe .out
    ; The reflection formula.
    movsd [rbp - MLY_R], xmm0
    movsd xmm0, [rbp - MLY_ABS]
    call mf_sinpi
    andpd xmm0, [rel mf_absmask]
    call log wrt ..plt
    movsd xmm1, [rel mf_logpi]
    subsd xmm1, xmm0
    movsd [rbp - MLY_SIN], xmm1
    movsd xmm0, [rbp - MLY_ABS]
    call log wrt ..plt
    movsd xmm1, [rbp - MLY_SIN]
    subsd xmm1, xmm0
    subsd xmm1, [rbp - MLY_R]
    movapd xmm0, xmm1
    leave
    ret
END_FUNC m_lgamma

; MF_SQUARE hi, lo, x -- hi + lo = x*x exactly, by Dekker's splitting.
; Clobbers xmm7 and x.
%macro MF_SQUARE 3
    movapd xmm7, %3
    mulsd xmm7, [rel mf_split]
    movapd %2, xmm7
    subsd %2, %3
    subsd xmm7, %2              ; the high half
    subsd %3, xmm7              ; the low half
    movapd %2, xmm7
    mulsd %2, %3
    addsd %2, %2                ; q, the cross product twice
    mulsd xmm7, xmm7            ; p
    mulsd %3, %3
    movapd %1, xmm7
    addsd %1, %2
    subsd xmm7, %1
    addsd %2, xmm7
    addsd %2, %3
%endmacro

;; ============================================================================
;; m_vector_norm(rdi = doubles, none negative, rsi = how many, xmm0 = the
;;   largest, which is finite) -> xmm0 = the root of the sum of their squares;
;;   the doubles may be scaled where they are
;; ABI: leaf
;;
;; Everything is scaled by a power of two to bring the largest into [0.5, 1).
;; The squares are exact, in two parts, and are summed from 1.0, which is then
;; always the larger of what is added, with what each addition drops kept
;; aside.  One step of Newton's method makes up for the root.
;; ============================================================================
DEF_FUNC_BARE m_vector_norm
    pxor xmm1, xmm1
    ucomisd xmm0, xmm1
    je .as_it_is
    cmp rsi, 1
    jbe .as_it_is
    movsd xmm6, [rel mf_one]    ; what the answer is scaled by at the end
    movq rax, xmm0
    shr rax, 52
    jnz .normal
    ; Below 2**-1024 the scale itself would overflow.
    movq rax, xmm0
    shr rax, 50
    jnz .subnormal
    movsd xmm6, [rel mf_dbl_min]
    xor ecx, ecx
.rescale:
    movsd xmm1, [rdi + rcx*8]
    divsd xmm1, xmm6
    movsd [rdi + rcx*8], xmm1
    inc rcx
    cmp rcx, rsi
    jb .rescale
    divsd xmm0, xmm6
    movq rax, xmm0
    shr rax, 52
    jmp .normal
.subnormal:
    mulsd xmm0, [rel mf_two54]
    movq rax, xmm0
    shr rax, 52
    sub rax, 54
.normal:
    ; The scale is 2 ** -(E - 1022), of biased exponent 2045 - E.
    mov ecx, 2045
    sub rcx, rax
    jle .small_scale
    shl rcx, 52
    jmp .have_scale
.small_scale:
    add ecx, 51                 ; 2**-1023 and 2**-1024 are subnormal
    mov eax, 1
    shl rax, cl
    mov rcx, rax
.have_scale:
    movq xmm5, rcx
    movsd xmm0, [rel mf_one]    ; the sum
    pxor xmm1, xmm1             ; the low parts of the squares
    pxor xmm2, xmm2             ; and of the additions
    xor ecx, ecx
.add:
    movsd xmm3, [rdi + rcx*8]
    mulsd xmm3, xmm5
    MF_SQUARE xmm4, xmm8, xmm3
    addsd xmm1, xmm8
    movapd xmm3, xmm0
    addsd xmm0, xmm4
    subsd xmm3, xmm0
    addsd xmm3, xmm4
    addsd xmm2, xmm3
    inc rcx
    cmp rcx, rsi
    jb .add

    movapd xmm3, xmm0
    subsd xmm3, [rel mf_one]
    movapd xmm4, xmm1
    addsd xmm4, xmm2
    addsd xmm3, xmm4
    sqrtsd xmm9, xmm3           ; h
    movapd xmm3, xmm9
    MF_SQUARE xmm4, xmm8, xmm3
    subsd xmm1, xmm8
    movapd xmm3, xmm0
    subsd xmm0, xmm4
    subsd xmm3, xmm0
    subsd xmm3, xmm4
    addsd xmm2, xmm3
    subsd xmm0, [rel mf_one]
    addsd xmm1, xmm2
    addsd xmm0, xmm1
    movapd xmm1, xmm9
    addsd xmm1, xmm1
    divsd xmm0, xmm1
    addsd xmm0, xmm9
    divsd xmm0, xmm5
    mulsd xmm0, xmm6
.as_it_is:
    ret
END_FUNC m_vector_norm
