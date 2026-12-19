; pyo/int_conv.asm - integer conversions on limb arrays: decimal text, double, bytes
;
; Each reads or writes limb arrays directly without intermediate objects or
; mutating published integers.

%include "macros.inc"
%include "object.inc"

extern mem_fits
extern ap_malloc
extern ap_free
extern ap_memcpy
extern ap_memset
extern str_from_cstr
extern bytes_new
extern int_view
extern int_alloc_cap
extern int_finish
extern int_from_sm2
extern set_exception
extern set_type_error_with_name
extern exc_OverflowError_type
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

;; ============================================================================
;; int_to_bytes_native(rdi = self Value, rsi = length (>= 0),
;;                     rdx = order (+1 big, -1 little), rcx = signed (0/1))
;;   -> rax = PyBytesObject*, or 0 with OverflowError pending
;; Fails: 0
;; Converts any integer directly from its sign-magnitude 64-bit limbs without
;; GMP mpz_export or temporary bignum allocations.
;; ============================================================================
ITBN_LEN   equ 8
ITBN_ORD   equ 16
ITBN_SGN   equ 24
ITBN_SLOT  equ 32
ITBN_OUT   equ 40
ITBN_FRAME equ 48                   ; + 4 pushes = 80, 16-aligned
global int_to_bytes_native
DEF_FUNC int_to_bytes_native, ITBN_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - ITBN_LEN], rsi
    mov [rbp - ITBN_ORD], rdx
    mov [rbp - ITBN_SGN], rcx
    mov [rbp - ITBN_OUT], rdi       ; save self Value in case of TypeError

    lea r8, [rbp - ITBN_SLOT]
    call int_view                   ; rax = limbs, rdx = signed count
    test rax, rax
    jz .itbn_type_err
    mov rbx, rax                    ; ap
    mov r12, rdx                    ; an (signed)

    test r12, r12
    jz .itbn_zero

    mov r13d, 0                     ; lint: flags -- preserve SF from test r12, r12
    jns .itbn_pos_sign
    cmp qword [rbp - ITBN_SGN], 0
    je .itbn_neg_err
    mov r13d, 1
    neg r12                         ; r12 = nlimbs (> 0)
.itbn_pos_sign:
    ; Compute bitlen = (nlimbs - 1) * 64 + bsr(top) + 1
    mov rax, [rbx + r12*8 - 8]      ; top limb (guaranteed non-zero)
    bsr rcx, rax
    lea r14, [r12 - 1]
    shl r14, 6
    add r14, rcx
    inc r14                         ; r14 = bitlen (> 0)

    mov rsi, [rbp - ITBN_LEN]       ; requested byte length
    cmp qword [rbp - ITBN_SGN], 0
    jne .itbn_chk_signed
    ; Unsigned: fits iff mag_bytes = (bitlen + 7) >> 3 <= length
    lea rdx, [r14 + 7]
    shr rdx, 3
    cmp rdx, rsi
    ja .itbn_overflow
    jmp .itbn_fits

.itbn_chk_signed:
    ; Signed: fits if req_bytes = (bitlen + 8) >> 3 <= length
    lea rdx, [r14 + 8]
    shr rdx, 3
    cmp rdx, rsi
    jbe .itbn_fits
    ; One extra value fits when negative: -2**(8*length - 1), i.e. bitlen == 8*length
    ; and |self| is an exact power of two.
    test r13d, r13d
    jz .itbn_overflow
    test r14, 7
    jnz .itbn_overflow
    mov rdx, r14
    shr rdx, 3
    cmp rdx, rsi
    jne .itbn_overflow
    lea rcx, [rax - 1]
    test rax, rcx                   ; top limb must have exactly 1 bit set
    jnz .itbn_overflow
    ; All lower limbs ap[0 .. nlimbs-2] must be 0
    lea rcx, [r12 - 1]
    xor edx, edx
.itbn_pow2_chk:
    cmp rdx, rcx
    jae .itbn_fits
    cmp qword [rbx + rdx*8], 0
    jne .itbn_overflow
    inc rdx
    jmp .itbn_pow2_chk

.itbn_fits:
    ; Allocate output bytes(length); r14 = mag_bytes = (bitlen + 7) >> 3 <= length.
    add r14, 7
    shr r14, 3                      ; r14 = mag_bytes
    mov rdi, [rbp - ITBN_LEN]
    call mem_fits
    ERR_NULL .itbn_fail
    call bytes_new
    mov [rbp - ITBN_OUT], rax
    lea r12, [rax + PyBytesObject.data]

    test r13d, r13d
    jnz .itbn_emit_neg

    ; ---- Non-negative emission ----
    mov rdx, [rbp - ITBN_LEN]
    sub rdx, r14                    ; padding bytes (>= 0)
    cmp qword [rbp - ITBN_ORD], 0
    jl .itbn_pos_le

    ; Big-endian non-negative: zero [0..pad), reverse-copy mag_bytes into [pad..len)
    test rdx, rdx
    jz .itbn_pos_be_copy
    mov rdi, r12
    xor esi, esi
    call ap_memset
.itbn_pos_be_copy:
    ; Write from dst_end = r12 + length downwards as src advances upwards from rbx
    mov rdi, r12
    add rdi, [rbp - ITBN_LEN]       ; dst_end
    mov rsi, rbx                    ; src (little-endian limbs)
    mov rcx, r14                    ; remaining bytes
    cmp rcx, 8
    jb .itbn_pos_be_tail
.itbn_pos_be_q:
    mov rax, [rsi]
    bswap rax
    sub rdi, 8
    mov [rdi], rax
    add rsi, 8
    sub rcx, 8
    cmp rcx, 8
    jae .itbn_pos_be_q
.itbn_pos_be_tail:
    test rcx, rcx
    jz .itbn_ret
.itbn_pos_be_b:
    mov al, [rsi]
    dec rdi
    mov [rdi], al
    inc rsi
    dec rcx
    jnz .itbn_pos_be_b
    jmp .itbn_ret

.itbn_pos_le:
    ; Little-endian non-negative: copy mag_bytes directly, zero trailing pad
    mov rdi, r12
    mov rsi, rbx
    mov rdx, r14
    call ap_memcpy
    mov rdx, [rbp - ITBN_LEN]
    sub rdx, r14
    jz .itbn_ret
    lea rdi, [r12 + r14]
    xor esi, esi
    call ap_memset
    jmp .itbn_ret

    ; ---- Negative signed emission (~|self| + 1, 0xFF sign-extension) ----
.itbn_emit_neg:
    cmp qword [rbp - ITBN_ORD], 0
    jl .itbn_neg_le

    ; Big-endian negative: 0xFF pad [0..len-mag_bytes), two's-complement mag_bytes
    mov rdx, [rbp - ITBN_LEN]
    sub rdx, r14
    jz .itbn_neg_be_copy
    mov rdi, r12
    mov esi, 0xFF
    call ap_memset
.itbn_neg_be_copy:
    mov rdi, r12
    add rdi, [rbp - ITBN_LEN]       ; dst_end
    mov rsi, rbx                    ; src
    mov rcx, r14                    ; remaining bytes
    mov r8d, 1                      ; carry = 1
    cmp rcx, 8
    jb .itbn_neg_be_tail
.itbn_neg_be_q:
    mov rax, [rsi]
    not rax
    add rax, r8
    setc r8b
    movzx r8d, r8b
    bswap rax
    sub rdi, 8
    mov [rdi], rax
    add rsi, 8
    sub rcx, 8
    cmp rcx, 8
    jae .itbn_neg_be_q
.itbn_neg_be_tail:
    test rcx, rcx
    jz .itbn_ret
.itbn_neg_be_b:
    movzx eax, byte [rsi]
    not al
    add al, r8b
    setc r8b
    dec rdi
    mov [rdi], al
    inc rsi
    dec rcx
    jnz .itbn_neg_be_b
    jmp .itbn_ret

.itbn_neg_le:
    ; Little-endian negative: two's-complement mag_bytes, then 0xFF trailing pad
    mov rdi, r12
    mov rsi, rbx
    mov rcx, r14
    mov r8d, 1                      ; carry = 1
    cmp rcx, 8
    jb .itbn_neg_le_tail
.itbn_neg_le_q:
    mov rax, [rsi]
    not rax
    add rax, r8
    setc r8b
    movzx r8d, r8b
    mov [rdi], rax
    add rsi, 8
    add rdi, 8
    sub rcx, 8
    cmp rcx, 8
    jae .itbn_neg_le_q
.itbn_neg_le_tail:
    test rcx, rcx
    jz .itbn_neg_le_pad
.itbn_neg_le_b:
    movzx eax, byte [rsi]
    not al
    add al, r8b
    setc r8b
    mov [rdi], al
    inc rsi
    inc rdi
    dec rcx
    jnz .itbn_neg_le_b
.itbn_neg_le_pad:
    mov rdx, [rbp - ITBN_LEN]
    sub rdx, r14
    jz .itbn_ret
    lea rdi, [r12 + r14]
    mov esi, 0xFF
    call ap_memset
    jmp .itbn_ret

.itbn_zero:
    mov rdi, [rbp - ITBN_LEN]
    call mem_fits
    ERR_NULL .itbn_fail
    call bytes_new
    mov [rbp - ITBN_OUT], rax
    mov rdx, [rbp - ITBN_LEN]
    test rdx, rdx
    jz .itbn_ret
    lea rdi, [rax + PyBytesObject.data]
    xor esi, esi
    call ap_memset

.itbn_ret:
    mov rax, [rbp - ITBN_OUT]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.itbn_neg_err:
    SET_EXC exc_OverflowError_type, "can't convert negative int to unsigned"
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.itbn_type_err:
    mov rsi, [rbp - ITBN_OUT]
    CSTRING rdi, `descriptor for 'int' objects doesn't apply to a '\x01' object`
    call set_type_error_with_name
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.itbn_overflow:
    SET_EXC exc_OverflowError_type, "int too big to convert"
.itbn_fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC int_to_bytes_native

;; ============================================================================
;; int_from_bytes_native(rdi = const uint8_t *buf, rsi = len,
;;                       rdx = order (+1 big, -1 little), rcx = signed (0/1))
;;   -> rax = canonical int Value
;; Converts raw bytes directly into canonical immediate or variable-limb
;; PyIntObject without GMP mpz_import or temporary bignum allocations.
;; ============================================================================
IFBN_OBJ   equ 8
IFBN_ORD   equ 16
IFBN_FRAME equ 16                   ; + 4 pushes = 48, 16-aligned
global int_from_bytes_native
DEF_FUNC int_from_bytes_native, IFBN_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                    ; src
    mov r12, rsi                    ; len
    mov [rbp - IFBN_ORD], rdx       ; +1 big, -1 little

    test r12, r12
    jz .ifbn_zero

    ; Check if negative (signed != 0 and MSB bit 7 set)
    test rcx, rcx
    jz .ifbn_pos
    test rdx, rdx
    js .ifbn_chk_neg_le
    test byte [rbx], 0x80
    jnz .ifbn_neg
    jmp .ifbn_pos
.ifbn_chk_neg_le:
    test byte [rbx + r12 - 1], 0x80
    jnz .ifbn_neg

    ; ---- Non-negative path ----
.ifbn_pos:
    test rdx, rdx
    js .ifbn_pos_trim_le
    ; Trim leading 0x00 bytes (big-endian)
.ifbn_pos_trim_be:
    cmp byte [rbx], 0
    jne .ifbn_pos_trimmed
    inc rbx
    dec r12
    jnz .ifbn_pos_trim_be
    jmp .ifbn_zero
.ifbn_pos_trim_le:
    cmp byte [rbx + r12 - 1], 0
    jne .ifbn_pos_trimmed
    dec r12
    jnz .ifbn_pos_trim_le
    jmp .ifbn_zero

.ifbn_pos_trimmed:
    ; rbx = significant bytes, r12 = rem (> 0), rdx = order
    cmp r12, 8
    ja .ifbn_pos_gt8
    ; Fast 1..8 bytes -> u64 -> int_from_sm2
    xor eax, eax
    test rdx, rdx
    js .ifbn_pos_le8
    xor ecx, ecx
.ifbn_pos_be8_l:
    shl rax, 8
    movzx r8d, byte [rbx + rcx]
    or rax, r8
    inc rcx
    cmp rcx, r12
    jb .ifbn_pos_be8_l
    jmp .ifbn_pos_ret1
.ifbn_pos_le8:
    mov rcx, r12
.ifbn_pos_le8_l:
    shl rax, 8
    movzx r8d, byte [rbx + rcx - 1]
    or rax, r8
    dec rcx
    jnz .ifbn_pos_le8_l
.ifbn_pos_ret1:
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call int_from_sm2
    jmp .ifbn_ret

.ifbn_pos_gt8:
    ; nlimbs = (rem + 7) >> 3 (>= 2); top limb guaranteed non-zero after trim.
    lea r13, [r12 + 7]
    shr r13, 3                      ; r13 = nlimbs
    mov rdi, r13
    call int_alloc_cap              ; rax = obj, rdx = dst limbs
    mov [rbp - IFBN_OBJ], rax
    mov r14, rdx
    mov qword [r14 + r13*8 - 8], 0  ; zero partial top limb

    cmp qword [rbp - IFBN_ORD], 0
    jl .ifbn_pos_copy_le
    ; Big-endian copy: read from end of src downwards in 8B chunks + tail
    lea rsi, [rbx + r12]            ; src_end
    mov rdi, r14                    ; dst
    mov rcx, r12                    ; rem
.ifbn_pos_be_q:
    cmp rcx, 8
    jb .ifbn_pos_be_tail
    sub rsi, 8
    mov rax, [rsi]
    bswap rax
    mov [rdi], rax
    add rdi, 8
    sub rcx, 8
    jmp .ifbn_pos_be_q
.ifbn_pos_be_tail:
    test rcx, rcx
    jz .ifbn_pos_finish
.ifbn_pos_be_b:
    dec rsi
    mov al, [rsi]
    mov [rdi], al
    inc rdi
    dec rcx
    jnz .ifbn_pos_be_b
    jmp .ifbn_pos_finish

.ifbn_pos_copy_le:
    mov rdi, r14
    mov rsi, rbx
    mov rdx, r12
    call ap_memcpy

.ifbn_pos_finish:
    ; Top limb is guaranteed non-zero and nlimbs >= 2 -> exact canonical size!
    mov rax, [rbp - IFBN_OBJ]
    mov rcx, r13
    shl rcx, 32
    mov [rax + PyIntObject.alloc], rcx      ; alloc = 0, size = +nlimbs
    jmp .ifbn_ret

    ; ---- Negative signed path ----
.ifbn_neg:
    test rdx, rdx
    js .ifbn_neg_trim_le
.ifbn_neg_trim_be:
    cmp byte [rbx], 0xFF
    jne .ifbn_neg_trimmed
    inc rbx
    dec r12
    jnz .ifbn_neg_trim_be
    jmp .ifbn_neg_one
.ifbn_neg_trim_le:
    cmp byte [rbx + r12 - 1], 0xFF
    jne .ifbn_neg_trimmed
    dec r12
    jnz .ifbn_neg_trim_le
    jmp .ifbn_neg_one

.ifbn_neg_trimmed:
    ; rbx = significant bytes, r12 = rem (> 0)
    cmp r12, 8
    ja .ifbn_neg_gt8
    ; Fast 1..8 bytes negative
    xor eax, eax
    test rdx, rdx
    js .ifbn_neg_le8
    xor ecx, ecx
.ifbn_neg_be8_l:
    shl rax, 8
    movzx r8d, byte [rbx + rcx]
    or rax, r8
    inc rcx
    cmp rcx, r12
    jb .ifbn_neg_be8_l
    jmp .ifbn_neg_pack8
.ifbn_neg_le8:
    mov rcx, r12
.ifbn_neg_le8_l:
    shl rax, 8
    movzx r8d, byte [rbx + rcx - 1]
    or rax, r8
    dec rcx
    jnz .ifbn_neg_le8_l
.ifbn_neg_pack8:
    cmp r12, 8
    je .ifbn_neg_exact8
    ; rem in 1..7: invert low (8*rem) bits and add 1 -> fits in u64 (<= 2^56)
    mov ecx, r12d
    shl ecx, 3
    mov r8d, 1
    shl r8, cl
    dec r8                          ; mask = (1 << (8*rem)) - 1
    xor rax, r8
    inc rax
    mov rdi, rax
    xor esi, esi
    mov rdx, -1
    call int_from_sm2
    jmp .ifbn_ret
.ifbn_neg_exact8:
    not rax
    add rax, 1
    setc dl
    movzx edx, dl
    mov rdi, rax
    mov rsi, rdx
    mov rdx, -1
    call int_from_sm2
    jmp .ifbn_ret

.ifbn_neg_gt8:
    ; Allocate cap = (rem >> 3) + 1 (room for carry out of rem bytes).
    mov r13, r12
    shr r13, 3
    inc r13                         ; cap = qwords + 1
    mov rdi, r13
    call int_alloc_cap              ; rax = obj, rdx = dst limbs
    mov [rbp - IFBN_OBJ], rax
    mov r14, rdx

    mov r8d, 1                      ; carry = 1
    mov r9, r12
    shr r9, 3                       ; qwords
    mov r10, r12
    and r10, 7                      ; tail (0..7)
    mov rdi, r14                    ; dst

    cmp qword [rbp - IFBN_ORD], 0
    jl .ifbn_neg_le_loop

    ; Big-endian negative: read qwords from end of src downwards
    lea rsi, [rbx + r12]
    mov rcx, r9
.ifbn_neg_be_q:
    sub rsi, 8
    mov rax, [rsi]
    bswap rax
    not rax
    add rax, r8
    setc r8b
    movzx r8d, r8b
    mov [rdi], rax
    add rdi, 8
    dec rcx
    jnz .ifbn_neg_be_q
    test r10, r10
    jz .ifbn_neg_tail0
    ; Load remaining r10 bytes [rbx .. rbx + r10) big-endian into rax
    xor eax, eax
    xor ecx, ecx
.ifbn_neg_be_tb:
    shl rax, 8
    movzx r11d, byte [rbx + rcx]
    or rax, r11
    inc rcx
    cmp rcx, r10
    jb .ifbn_neg_be_tb
    jmp .ifbn_neg_apply_tail

.ifbn_neg_le_loop:
    mov rsi, rbx
    mov rcx, r9
.ifbn_neg_le_q:
    mov rax, [rsi]
    not rax
    add rax, r8
    setc r8b
    movzx r8d, r8b
    mov [rdi], rax
    add rsi, 8
    add rdi, 8
    dec rcx
    jnz .ifbn_neg_le_q
    test r10, r10
    jz .ifbn_neg_tail0
    ; Load remaining r10 bytes [rsi .. rsi + r10) little-endian into rax
    xor eax, eax
    mov rcx, r10
.ifbn_neg_le_tb:
    shl rax, 8
    movzx r11d, byte [rsi + rcx - 1]
    or rax, r11
    dec rcx
    jnz .ifbn_neg_le_tb

.ifbn_neg_apply_tail:
    ; Invert low (8*r10) bits of rax and add carry r8 (cannot overflow 64 bits)
    mov ecx, r10d
    shl ecx, 3
    mov r11d, 1
    shl r11, cl
    dec r11
    xor rax, r11
    add rax, r8
    mov [rdi], rax
    mov rsi, r13                    ; qwords + 1
    neg rsi
    mov rdi, [rbp - IFBN_OBJ]
    call int_finish
    jmp .ifbn_ret

.ifbn_neg_tail0:
    mov [rdi], r8                   ; final carry limb (0 or 1)
    lea rsi, [r9 + r8]
    neg rsi
    mov rdi, [rbp - IFBN_OBJ]
    call int_finish
    jmp .ifbn_ret

.ifbn_zero:
    mov rax, V_INT(0)
    jmp .ifbn_ret

.ifbn_neg_one:
    mov rax, V_INT(-1)

.ifbn_ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC int_from_bytes_native
