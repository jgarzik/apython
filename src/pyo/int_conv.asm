; pyo/int_conv.asm - integer conversions on limb arrays: decimal text, double
;
; Both read an integer's limbs directly.  Neither builds an intermediate
; object, and neither touches the integer being converted.

%include "macros.inc"
%include "object.inc"

extern ap_malloc
extern ap_free
extern str_from_cstr
extern lmb_divrem_1
extern lmb_to_f64

IC_CHUNK      equ 10000000000000000000      ; 10^19, the largest power of ten in a limb
IC_CHUNK_DIGS equ 19
IC_TENTH      equ 0xCCCCCCCCCCCCCCCD        ; ceil(2^67 / 10)
IC_STACK_MAX  equ 8                         ; limbs converted without a heap buffer

section .text

;; ============================================================================
;; int_obj_to_f64(rdi = PyIntObject*) -> xmm0 = the nearest double
;; Ties go to even; a magnitude past the largest double is an infinity.
;; ============================================================================
DEF_FUNC_BARE int_obj_to_f64
    movsxd rsi, dword [rdi + PyIntObject.size]
    INT_OBJ_LIMBS rdi, rdi
    test rsi, rsi
    jz .zero
    js .negative
    jmp lmb_to_f64
.negative:
    neg rsi
    sub rsp, 8
    call lmb_to_f64
    add rsp, 8
    movq rax, xmm0
    btc rax, 63
    movq xmm0, rax
    ret
.zero:
    xorpd xmm0, xmm0
    ret
END_FUNC int_obj_to_f64

;; ============================================================================
;; int_limbs_to_str(rdi = limbs, rsi = signed count) -> rax = str, decimal
;;
;; Divides a working copy by 10^19 until nothing is left, writing each
;; remainder's nineteen digits from the end of the buffer backwards.  One
;; `div` per limb per chunk, so quadratic in the length; the digits within a
;; chunk come from a multiply by the reciprocal of ten, not a division.
;; ============================================================================
LS_WORK   equ 64                ; IC_STACK_MAX limbs: the working copy
LS_DIGITS equ 240               ; 176 bytes: the digits of IC_STACK_MAX limbs
LS_HEAP   equ 248               ; the heap buffer, or 0
LS_SIGN   equ 256
LS_FRAME  equ 256
DEF_FUNC int_limbs_to_str, LS_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rax, rsi
    sar rax, 63
    mov [rbp - LS_SIGN], rax
    xor rsi, rax
    sub rsi, rax
    mov r13, rsi                ; the count
    mov rbx, rdi
    mov qword [rbp - LS_HEAP], 0
    lea r12, [rbp - LS_WORK]
    lea r14, [rbp - LS_DIGITS + 175]
    cmp r13, IC_STACK_MAX
    jbe .have_buffers
    ; n limbs of work, and 20 digits a limb with room for a sign and a NUL
    imul rdi, r13, 28
    add rdi, 16
    call ap_malloc
    mov [rbp - LS_HEAP], rax
    mov r12, rax
    imul rcx, r13, 28
    lea r14, [rax + rcx + 15]
.have_buffers:
    mov byte [r14], 0
    test r13, r13
    jnz .copy
    dec r14
    mov byte [r14], '0'
    jmp .make
.copy:
    xor ecx, ecx
.copy_loop:
    mov rax, [rbx + rcx*8]
    mov [r12 + rcx*8], rax
    inc rcx
    cmp rcx, r13
    jb .copy_loop
.chunk:
    mov rdi, r12
    mov rsi, r12
    mov rdx, r13
    mov rcx, IC_CHUNK
    call lmb_divrem_1           ; rax = this chunk
    cmp qword [r12 + r13*8 - 8], 0
    jne .emit
    dec r13
.emit:
    mov rsi, IC_TENTH
    mov ecx, IC_CHUNK_DIGS
    mov r8, rax
.digit:
    mov rax, r8
    mul rsi
    shr rdx, 3                  ; the chunk over ten
    lea rax, [rdx + rdx*4]
    add rax, rax
    sub r8, rax                 ; the digit
    add r8b, '0'
    dec r14
    mov [r14], r8b
    mov r8, rdx
    test r13, r13
    jnz .more                   ; an inner chunk: all nineteen, zeros and all
    test r8, r8
    jz .signed                  ; the leading chunk stops at its last digit
    jmp .digit
.more:
    dec ecx
    jnz .digit
    jmp .chunk
.signed:
    cmp qword [rbp - LS_SIGN], 0
    je .make
    dec r14
    mov byte [r14], '-'
.make:
    mov rdi, r14
    call str_from_cstr
    mov rbx, rax
    mov rdi, [rbp - LS_HEAP]
    test rdi, rdi
    jz .ret
    call ap_free
.ret:
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC int_limbs_to_str
