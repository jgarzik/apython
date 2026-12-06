; pyo/int_limb.asm - limb-array kernels for the native integer representation
;
; A magnitude is an array of 64-bit limbs, least significant first.  These are
; the primitive loops over such arrays: no objects, no signs, no allocation.
; Each is a leaf that touches only caller-saved registers, so the arithmetic in
; int_arith.asm can call them from any stack parity.
;
; The carry flag is the whole design.  add/adc and sub/sbb carry a limb's
; overflow into the next for free; `mul` hands back both halves of a product;
; `div` takes a two-limb dividend.  A portable C implementation needs 30-bit
; digits to leave room for those; this does not.

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lmb_add_n(rdi = rp, rsi = ap, rdx = bp, rcx = n) -> rax = carry out (0/1)
;; rp[0..n) = ap[0..n) + bp[0..n).  n > 0.  rp may alias either operand.
;;
;; Four limbs a turn: the loop control (lea, dec) leaves the carry flag alone,
;; so the chain runs unbroken from the first limb to the last.
;; ============================================================================
DEF_FUNC_BARE lmb_add_n
    mov r8, rcx
    shr r8, 2                   ; turns of four
    and ecx, 3                  ; and the odd limbs, done first; CF = 0
    jz .four_test
.odd:
    mov rax, [rsi]
    adc rax, [rdx]
    mov [rdi], rax
    lea rsi, [rsi + 8]
    lea rdx, [rdx + 8]
    lea rdi, [rdi + 8]
    dec ecx
    jnz .odd
.four_test:
    inc r8                      ; inc and dec leave CF alone; test would not
    dec r8
    jz .done
.four:
    mov rax, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    adc rax, [rdx]
    adc r9, [rdx + 8]
    adc r10, [rdx + 16]
    adc r11, [rdx + 24]
    mov [rdi], rax
    mov [rdi + 8], r9
    mov [rdi + 16], r10
    mov [rdi + 24], r11
    lea rsi, [rsi + 32]
    lea rdx, [rdx + 32]
    lea rdi, [rdi + 32]
    dec r8
    jnz .four
.done:
    setc al
    movzx eax, al
    ret
END_FUNC lmb_add_n

;; ============================================================================
;; lmb_sub_n(rdi = rp, rsi = ap, rdx = bp, rcx = n) -> rax = borrow out (0/1)
;; rp[0..n) = ap[0..n) - bp[0..n).  n > 0.  rp may alias either operand.
;;
;; Four limbs a turn: the loop control (lea, dec) leaves the carry flag alone,
;; so the chain runs unbroken from the first limb to the last.
;; ============================================================================
DEF_FUNC_BARE lmb_sub_n
    mov r8, rcx
    shr r8, 2                   ; turns of four
    and ecx, 3                  ; and the odd limbs, done first; CF = 0
    jz .four_test
.odd:
    mov rax, [rsi]
    sbb rax, [rdx]
    mov [rdi], rax
    lea rsi, [rsi + 8]
    lea rdx, [rdx + 8]
    lea rdi, [rdi + 8]
    dec ecx
    jnz .odd
.four_test:
    inc r8                      ; inc and dec leave CF alone; test would not
    dec r8
    jz .done
.four:
    mov rax, [rsi]
    mov r9, [rsi + 8]
    mov r10, [rsi + 16]
    mov r11, [rsi + 24]
    sbb rax, [rdx]
    sbb r9, [rdx + 8]
    sbb r10, [rdx + 16]
    sbb r11, [rdx + 24]
    mov [rdi], rax
    mov [rdi + 8], r9
    mov [rdi + 16], r10
    mov [rdi + 24], r11
    lea rsi, [rsi + 32]
    lea rdx, [rdx + 32]
    lea rdi, [rdi + 32]
    dec r8
    jnz .four
.done:
    setc al
    movzx eax, al
    ret
END_FUNC lmb_sub_n

;; ============================================================================
;; lmb_add_1(rdi = rp, rsi = ap, rdx = n, rcx = b) -> rax = carry out (0/1)
;; rp[0..n) = ap[0..n) + b.  n > 0.  rp may be ap.
;; ============================================================================
DEF_FUNC_BARE lmb_add_1
    xor r8d, r8d
.loop:
    mov rax, [rsi + r8*8]
    add rax, rcx
    mov [rdi + r8*8], rax
    lea r8, [r8 + 1]
    jnc .settled                ; no carry: the limbs above are unchanged
    mov ecx, 1
    cmp r8, rdx
    jb .loop
    mov eax, 1
    ret
.settled:
    xor eax, eax
    cmp rdi, rsi
    je .ret                     ; in place: nothing left to do
    mov rcx, rdx
    sub rcx, r8
    jbe .ret
    cmp rcx, 12
    jae .block
.copy:
    mov r9, [rsi + r8*8]
    mov [rdi + r8*8], r9
    inc r8
    cmp r8, rdx
    jb .copy
.ret:
    ret
.block:
    mov r9, rdi
    mov r10, rsi
    lea rsi, [rsi + r8*8]
    lea rdi, [rdi + r8*8]
    rep movsq
    mov rdi, r9
    mov rsi, r10
    ret
END_FUNC lmb_add_1

;; ============================================================================
;; lmb_sub_1(rdi = rp, rsi = ap, rdx = n, rcx = b) -> rax = borrow out (0/1)
;; rp[0..n) = ap[0..n) - b.  n > 0.  rp may be ap.
;; ============================================================================
DEF_FUNC_BARE lmb_sub_1
    xor r8d, r8d
.loop:
    mov rax, [rsi + r8*8]
    sub rax, rcx
    mov [rdi + r8*8], rax
    lea r8, [r8 + 1]
    jnc .settled                ; no borrow: the limbs above are unchanged
    mov ecx, 1
    cmp r8, rdx
    jb .loop
    mov eax, 1
    ret
.settled:
    xor eax, eax
    cmp rdi, rsi
    je .ret                     ; in place: nothing left to do
    mov rcx, rdx
    sub rcx, r8
    jbe .ret
    cmp rcx, 12
    jae .block
.copy:
    mov r9, [rsi + r8*8]
    mov [rdi + r8*8], r9
    inc r8
    cmp r8, rdx
    jb .copy
.ret:
    ret
.block:
    mov r9, rdi
    mov r10, rsi
    lea rsi, [rsi + r8*8]
    lea rdi, [rdi + r8*8]
    rep movsq
    mov rdi, r9
    mov rsi, r10
    ret
END_FUNC lmb_sub_1

;; ============================================================================
;; lmb_cmp(rdi = ap, rsi = bp, rdx = n) -> eax = -1, 0 or 1
;; Compares two magnitudes of the same length, most significant limb first.
;; ============================================================================
DEF_FUNC_BARE lmb_cmp
.loop:
    test rdx, rdx
    jz .equal
    mov rax, [rdi + rdx*8 - 8]
    cmp rax, [rsi + rdx*8 - 8]
    jne .differ
    dec rdx
    jmp .loop
.differ:
    mov eax, 1
    mov ecx, -1
    cmovb eax, ecx
    ret
.equal:
    xor eax, eax
    ret
END_FUNC lmb_cmp

;; ============================================================================
;; lmb_mul_1(rdi = rp, rsi = ap, rdx = n, rcx = b) -> rax = the high limb
;; rp[0..n) = low limbs of ap[0..n) * b.  n > 0.
;; ============================================================================
DEF_FUNC_BARE_LOCAL lmb_mul_1
    mov r8, rdx
    xor r9d, r9d                ; carry limb
    xor r10d, r10d
.loop:
    mov rax, [rsi + r10*8]
    mul rcx
    add rax, r9
    adc rdx, 0
    mov [rdi + r10*8], rax
    mov r9, rdx
    inc r10
    cmp r10, r8
    jb .loop
    mov rax, r9
    ret
END_FUNC lmb_mul_1

;; ============================================================================
;; lmb_addmul_1(rdi = rp, rsi = ap, rdx = n, rcx = b) -> rax = the carry limb
;; rp[0..n) += ap[0..n) * b.  n > 0.
;; ============================================================================
DEF_FUNC_BARE_LOCAL lmb_addmul_1
    mov r8, rdx
    xor r9d, r9d
    xor r10d, r10d
.loop:
    mov rax, [rsi + r10*8]
    mul rcx
    add rax, r9
    adc rdx, 0
    add [rdi + r10*8], rax
    adc rdx, 0
    mov r9, rdx
    inc r10
    cmp r10, r8
    jb .loop
    mov rax, r9
    ret
END_FUNC lmb_addmul_1


;; ============================================================================
;; lmb_mul_basecase(rdi = rp, rsi = ap, rdx = an, rcx = bp, r8 = bn) -> nothing
;; rp[0..an+bn) = ap[0..an) * bp[0..bn), schoolbook.  an, bn > 0; rp must not
;; overlap either operand.
;; ============================================================================
DEF_FUNC lmb_mul_basecase
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi                ; rp
    mov r12, rsi                ; ap
    mov r13, rdx                ; an
    mov r14, rcx                ; bp
    push r8                     ; bn, counted down
    sub rsp, 8
    mov rcx, [r14]
    call lmb_mul_1
    mov [rbx + r13*8], rax
.row:
    dec qword [rsp + 8]
    jz .done
    add rbx, 8
    add r14, 8
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [r14]
    call lmb_addmul_1
    mov [rbx + r13*8], rax
    jmp .row
.done:
    add rsp, 16
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC lmb_mul_basecase

;; ============================================================================
;; lmb_divrem_1(rdi = qp, rsi = ap, rdx = n, rcx = d) -> rax = the remainder
;; qp[0..n) = ap[0..n) / d.  n > 0, d != 0.  qp may be ap.
;; ============================================================================
DEF_FUNC_BARE lmb_divrem_1
    mov r8, rdx
    xor edx, edx
.loop:
    mov rax, [rsi + r8*8 - 8]
    div rcx
    mov [rdi + r8*8 - 8], rax
    dec r8
    jnz .loop
    mov rax, rdx
    ret
END_FUNC lmb_divrem_1

;; ============================================================================
;; lmb_mod_1(rdi = ap, rsi = n, rdx = d) -> rax = ap[0..n) mod d
;; n > 0, d != 0.
;; ============================================================================
DEF_FUNC_BARE lmb_mod_1
    mov rcx, rdx
    xor edx, edx
.loop:
    mov rax, [rdi + rsi*8 - 8]
    div rcx
    dec rsi
    jnz .loop
    mov rax, rdx
    ret
END_FUNC lmb_mod_1

;; ============================================================================
;; lmb_lshift(rdi = rp, rsi = ap, rdx = n, rcx = count) -> rax = bits shifted
;;   out of the top limb
;; rp[0..n) = ap[0..n) << count, 1 <= count <= 63.  n > 0.  Runs from the top
;; down, so rp may be ap or anywhere above it.
;; ============================================================================
DEF_FUNC_BARE lmb_lshift
    mov r8, rdx
    mov r9, [rsi + r8*8 - 8]
    xor eax, eax
    shld rax, r9, cl
    dec r8
    jz .last
.loop:
    mov r10, [rsi + r8*8 - 8]
    shld r9, r10, cl
    mov [rdi + r8*8], r9
    mov r9, r10
    dec r8
    jnz .loop
.last:
    shl r9, cl
    mov [rdi], r9
    ret
END_FUNC lmb_lshift

;; ============================================================================
;; lmb_rshift(rdi = rp, rsi = ap, rdx = n, rcx = count) -> rax = bits shifted
;;   out of the bottom limb, left-justified
;; rp[0..n) = ap[0..n) >> count, 1 <= count <= 63.  n > 0.  Runs from the
;; bottom up, so rp may be ap or anywhere below it.
;; ============================================================================
DEF_FUNC_BARE lmb_rshift
    mov r9, [rsi]
    xor eax, eax
    shrd rax, r9, cl
    mov r8d, 1
    cmp r8, rdx
    jae .last
.loop:
    mov r10, [rsi + r8*8]
    shrd r9, r10, cl
    mov [rdi + r8*8 - 8], r9
    mov r9, r10
    inc r8
    cmp r8, rdx
    jb .loop
.last:
    shr r9, cl
    mov [rdi + rdx*8 - 8], r9
    ret
END_FUNC lmb_rshift

;; ============================================================================
;; lmb_to_f64(rdi = ap, rsi = n) -> xmm0 = the nearest double, ties to even;
;;   +inf when the magnitude is past the largest finite double
;; n > 0 and the top limb is non-zero.
;;
;; The top 64 significant bits are the window; everything beneath them is one
;; sticky bit.  53 bits of the window are the mantissa, bit 10 is the rounding
;; bit and the low ten join the sticky.
;; ============================================================================
DEF_FUNC_BARE lmb_to_f64
    mov rax, [rdi + rsi*8 - 8]  ; top limb
    bsr rcx, rax
    mov r9d, ecx                ; index of the top bit
    xor ecx, 63                 ; leading zeros
    xor edx, edx                ; sticky
    cmp rsi, 1
    je .window
    mov r10, [rdi + rsi*8 - 16]
    shld rax, r10, cl
    shl r10, cl
    mov rdx, r10                ; what the second limb left under the window
    lea r8, [rsi - 2]           ; limbs below the second
.scan:
    test r8, r8
    jz .round
    or rdx, [rdi + r8*8 - 8]
    dec r8
    jmp .scan
.window:
    shl rax, cl
.round:
    ; rax = window (top bit set), rdx = sticky, r9 = top bit's index in its limb
    lea rcx, [rsi - 1]
    shl rcx, 6
    lea rcx, [rcx + r9 + 1]     ; the bit length
    mov r10, rax
    shr r10, 11
    and eax, 0x7FF
    cmp eax, 0x400
    jb .rounded
    ja .up
    test rdx, rdx
    jnz .up
    test r10b, 1
    jz .rounded
.up:
    inc r10
    bt r10, 53
    jnc .rounded
    shr r10, 1
    inc rcx
.rounded:
    cmp rcx, 1024
    ja .inf
    lea rax, [rcx + 1022]       ; biased exponent of the top bit
    shl rax, 52
    btr r10, 52
    or rax, r10
    movq xmm0, rax
    ret
.inf:
    mov rax, 0x7FF0000000000000
    movq xmm0, rax
    ret
END_FUNC lmb_to_f64
