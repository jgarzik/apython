; blake2.asm - the _blake2 module: BLAKE2b and BLAKE2s, RFC 7693.
;
; CPython's Modules/_blake2.  hashlib sends both names here even when OpenSSL
; has them, because OpenSSL's take neither a key nor the tree parameters.
;
; One object serves both types; whether it is a blake2b is asked of its type.
; Its buffer keeps the last block back, full or not: that block is compressed
; with a flag of its own, and until more data comes any block may be the last.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"
%include "methodinit.inc"
%include "clinic.inc"
%include "hashlib.inc"

extern ap_free
extern ap_malloc
extern ap_memcpy
extern ap_memset
extern bytes_from_data
extern clinic_bind
extern core_publish
extern core_publish_str
extern dict_add_getset
extern dict_add_new
extern dict_new
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern hc_hex
extern hc_lock
extern hc_unlock
extern hc_view
extern hc_view_release
extern int_is_integer
extern int_view
extern module_new
extern obj_as_c_long
extern obj_as_index_object
extern obj_decref
extern obj_is_true
extern PyObject_GetBuffer
extern slot_method_new
extern str_from_cstr_heap
extern type_stamp_methods
extern type_type

B2B_BLOCK       equ 128
B2B_SALT        equ 16          ; and as many for person
B2B_OUT         equ 64          ; the longest digest, and the longest key
B2S_BLOCK       equ 64
B2S_SALT        equ 8
B2S_OUT         equ 32

struc PyBlake2
    OB_HEAD
    .digest_size: resq 1
    .lock:        resq 1        ; where hc_lock looks for it
    .count:       resq 2        ; bytes compressed
    .buflen:      resq 1        ; bytes in buf
    .last_node:   resq 1        ; 0 or -1
    .h:           resb 64       ; eight words; a blake2s has 32 bytes of them
    .buf:         resb B2B_BLOCK
endstruc
%if PyBlake2.lock != PyHashObject.lock
    %error "hc_lock expects the lock where PyHashObject has it"
%endif

; The parameter block, which is what .h starts as.  BLAKE2s gives node_offset
; six bytes, so the fields after it move.
struc B2Param
    .digest_size: resb 1
    .key_size:    resb 1
    .fanout:      resb 1
    .depth:       resb 1
    .leaf_size:   resd 1
    .node_offset: resq 1
    .b_node_depth: resb 1
    .b_inner_size: resb 1
endstruc
B2PS_NODE_DEPTH equ 14
B2PS_INNER_SIZE equ 15
B2PB_SALT       equ 32
B2PB_PERSON     equ 48
B2PS_SALT       equ 16
B2PS_PERSON     equ 24

; B2_EACH_ROUND m -- m(the sixteen message words, in the order they are used),
; once for each of the ten orders.
%macro B2_EACH_ROUND 1
    %1 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    %1 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3
    %1 11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4
    %1 7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8
    %1 9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13
    %1 2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9
    %1 12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11
    %1 13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10
    %1 6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5
    %1 10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0
%endmacro

section .rodata
align 16
b2b_iv:     dq 0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1
            dq 0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179
b2s_iv:     dd 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
            dd 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
b2b_ror24:  db 3, 4, 5, 6, 7, 0, 1, 2, 11, 12, 13, 14, 15, 8, 9, 10
b2b_ror16:  db 2, 3, 4, 5, 6, 7, 0, 1, 10, 11, 12, 13, 14, 15, 8, 9
b2s_ror16:  db 2, 3, 0, 1, 6, 7, 4, 5, 10, 11, 8, 9, 14, 15, 12, 13
b2s_ror8:   db 1, 2, 3, 0, 5, 6, 7, 4, 9, 10, 11, 8, 13, 14, 15, 12

; digest_size, key, salt, person and the tree parameters, after data
%define B2_KEYWORDS "digest_size", "key", "salt", "person", "fanout", "depth", "leaf_size", "node_offset", "node_depth", "inner_size", "last_node", "usedforsecurity"
CLINIC_SPEC b2b_spec, "blake2b", 1, 0, 1, 1, B2_KEYWORDS
CLINIC_SPEC b2s_spec, "blake2s", 1, 0, 1, 1, B2_KEYWORDS

section .text

;; ############################################################################
;;                       COMPRESSION
;; ############################################################################
;;
;; The sixteen words are four rows of four: a in xmm0-1, b in xmm2-3, c in
;; xmm4-5, d in xmm6-7 for blake2b, and one register each for blake2s.  A round
;; mixes the columns, turns rows b, c and d so that the diagonals are columns,
;; mixes those, and turns the rows back.

%macro B2B_LOAD 3               ; register, the words for its two halves
    movq %1, [rsi + 8*%2]
    movhps %1, [rsi + 8*%3]
%endmacro
%macro B2B_ADD 4                ; a half step up to d's rotation
    B2B_LOAD xmm8, %1, %2
    B2B_LOAD xmm9, %3, %4
    paddq xmm0, xmm8
    paddq xmm1, xmm9
    paddq xmm0, xmm2
    paddq xmm1, xmm3
    pxor xmm6, xmm0
    pxor xmm7, xmm1
%endmacro
%macro B2B_MIX 8                ; the first words of the four, then the second
    B2B_ADD %1, %2, %3, %4
    pshufd xmm6, xmm6, 0xb1     ; right by 32
    pshufd xmm7, xmm7, 0xb1
    paddq xmm4, xmm6
    paddq xmm5, xmm7
    pxor xmm2, xmm4
    pxor xmm3, xmm5
    pshufb xmm2, xmm12          ; by 24
    pshufb xmm3, xmm12
    B2B_ADD %5, %6, %7, %8
    pshufb xmm6, xmm13          ; by 16
    pshufb xmm7, xmm13
    paddq xmm4, xmm6
    paddq xmm5, xmm7
    pxor xmm2, xmm4
    pxor xmm3, xmm5
    movaps xmm8, xmm2           ; by 63
    movaps xmm9, xmm3
    psrlq xmm8, 63
    psrlq xmm9, 63
    paddq xmm2, xmm2
    paddq xmm3, xmm3
    pxor xmm2, xmm8
    pxor xmm3, xmm9
%endmacro
%macro B2_SWAP 2
    movaps xmm8, %1
    movaps %1, %2
    movaps %2, xmm8
%endmacro
%macro B2B_TURN_UP 2            ; a row of four, one word to the left
    movaps xmm8, %2
    palignr xmm8, %1, 8
    palignr %1, %2, 8
    movaps %2, %1
    movaps %1, xmm8
%endmacro
%macro B2B_TURN_DOWN 2          ; and one to the right
    movaps xmm8, %1
    palignr %1, %2, 8
    palignr %2, xmm8, 8
%endmacro
%macro B2B_ROUND 16
    B2B_MIX %1, %3, %5, %7, %2, %4, %6, %8
    B2B_TURN_UP xmm2, xmm3
    B2_SWAP xmm4, xmm5
    B2B_TURN_DOWN xmm6, xmm7
    B2B_MIX %9, %11, %13, %15, %10, %12, %14, %16
    B2B_TURN_DOWN xmm2, xmm3
    B2_SWAP xmm4, xmm5
    B2B_TURN_UP xmm6, xmm7
%endmacro

;; b2b_compress(rdi = PyBlake2*, rsi = blocks, rdx = how many, at least one,
;;   rcx = how far each moves the count, r8 = -1 for the last block, r9 = -1
;;   for the last node's) -> nothing
;; ABI: leaf
DEF_FUNC_BARE_LOCAL b2b_compress
    movdqu xmm12, [rel b2b_ror24]
    movdqu xmm13, [rel b2b_ror16]
    movq xmm14, r8
    pinsrq xmm14, r9, 1
.block:
    add [rdi + PyBlake2.count], rcx
    adc qword [rdi + PyBlake2.count + 8], 0
    movdqu xmm0, [rdi + PyBlake2.h]
    movdqu xmm1, [rdi + PyBlake2.h + 16]
    movdqu xmm2, [rdi + PyBlake2.h + 32]
    movdqu xmm3, [rdi + PyBlake2.h + 48]
    movdqu xmm4, [rel b2b_iv]
    movdqu xmm5, [rel b2b_iv + 16]
    movdqu xmm6, [rel b2b_iv + 32]
    movdqu xmm7, [rel b2b_iv + 48]
    movdqu xmm8, [rdi + PyBlake2.count]
    pxor xmm6, xmm8
    pxor xmm7, xmm14
    B2_EACH_ROUND B2B_ROUND
    B2B_ROUND 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    B2B_ROUND 14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3
    pxor xmm0, xmm4
    pxor xmm1, xmm5
    pxor xmm2, xmm6
    pxor xmm3, xmm7
%assign B2I 0
%rep 4
    movdqu xmm8, [rdi + PyBlake2.h + 16*B2I]
    pxor xmm %+ B2I, xmm8
    movdqu [rdi + PyBlake2.h + 16*B2I], xmm %+ B2I
%assign B2I B2I + 1
%endrep
    add rsi, B2B_BLOCK
    dec rdx
    jnz .block
    ret
END_FUNC b2b_compress

%macro B2S_ADD 4                ; a half step up to d's rotation
    movd xmm4, [rsi + 4*%1]
    pinsrd xmm4, [rsi + 4*%2], 1
    pinsrd xmm4, [rsi + 4*%3], 2
    pinsrd xmm4, [rsi + 4*%4], 3
    paddd xmm0, xmm4
    paddd xmm0, xmm1
    pxor xmm3, xmm0
%endmacro
%macro B2S_ROR_B 1              ; b ^= c, turned right by %1
    pxor xmm1, xmm2
    movaps xmm5, xmm1
    psrld xmm5, %1
    pslld xmm1, 32 - %1
    pxor xmm1, xmm5
%endmacro
%macro B2S_MIX 8                ; the first words of the four, then the second
    B2S_ADD %1, %2, %3, %4
    pshufb xmm3, xmm12          ; right by 16
    paddd xmm2, xmm3
    B2S_ROR_B 12
    B2S_ADD %5, %6, %7, %8
    pshufb xmm3, xmm13          ; by 8
    paddd xmm2, xmm3
    B2S_ROR_B 7
%endmacro
%macro B2S_ROUND 16
    B2S_MIX %1, %3, %5, %7, %2, %4, %6, %8
    pshufd xmm1, xmm1, 0x39
    pshufd xmm2, xmm2, 0x4e
    pshufd xmm3, xmm3, 0x93
    B2S_MIX %9, %11, %13, %15, %10, %12, %14, %16
    pshufd xmm1, xmm1, 0x93
    pshufd xmm2, xmm2, 0x4e
    pshufd xmm3, xmm3, 0x39
%endmacro

;; b2s_compress(as b2b_compress) -> nothing
;; ABI: leaf
DEF_FUNC_BARE_LOCAL b2s_compress
    movdqu xmm12, [rel b2s_ror16]
    movdqu xmm13, [rel b2s_ror8]
.block:
    add [rdi + PyBlake2.count], rcx     ; its two words are one count of 64 bits
    movdqu xmm0, [rdi + PyBlake2.h]
    movdqu xmm1, [rdi + PyBlake2.h + 16]
    movdqu xmm2, [rel b2s_iv]
    movdqu xmm3, [rel b2s_iv + 16]
    movq xmm6, [rdi + PyBlake2.count]
    pinsrd xmm6, r8d, 2
    pinsrd xmm6, r9d, 3
    pxor xmm3, xmm6
    B2_EACH_ROUND B2S_ROUND
    pxor xmm0, xmm2
    pxor xmm1, xmm3
    movdqu xmm4, [rdi + PyBlake2.h]
    movdqu xmm5, [rdi + PyBlake2.h + 16]
    pxor xmm0, xmm4
    pxor xmm1, xmm5
    movdqu [rdi + PyBlake2.h], xmm0
    movdqu [rdi + PyBlake2.h + 16], xmm1
    add rsi, B2S_BLOCK
    dec rdx
    jnz .block
    ret
END_FUNC b2s_compress

;; b2_compress(as b2b_compress) -> nothing, by the object's type
;; ABI: leaf
DEF_FUNC_BARE_LOCAL b2_compress
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, blake2b_type
    je b2b_compress
    jmp b2s_compress
END_FUNC b2_compress

;; b2_block_size(rdi = PyBlake2*) -> rax = the bytes in a block; rdi as it was
;; ABI: leaf
DEF_FUNC_BARE_LOCAL b2_block_size
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, blake2b_type
    mov eax, B2S_BLOCK
    mov ecx, B2B_BLOCK
    cmove eax, ecx
    ret
END_FUNC b2_block_size

;; ============================================================================
;; b2_absorb(rdi = PyBlake2*, rsi = data, rdx = its length) -> nothing
;; ============================================================================
B2A_ROOM  equ 8                 ; what the buffer can still take
B2A_FRAME equ 16                ; + 4 pushes = 48, 16-aligned
DEF_FUNC_LOCAL b2_absorb, B2A_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test rdx, rdx
    jz .out
    call b2_block_size
    mov r14, rax
    sub rax, [rbx + PyBlake2.buflen]
    mov [rbp - B2A_ROOM], rax
    cmp r13, rax
    jbe .keep                   ; nothing more is known of the last block
    cmp rax, r14
    je .whole                   ; an empty buffer stays out of it
    mov rdx, rax
    call .store
    mov qword [rbx + PyBlake2.buflen], 0
    lea rsi, [rbx + PyBlake2.buf]
    mov edx, 1
    call .compress
.whole:
    lea rax, [r13 - 1]
    xor edx, edx
    div r14
    test rax, rax
    jz .keep
    mov rsi, r12
    mov rdx, rax
    imul rax, r14
    add r12, rax
    sub r13, rax
    call .compress
.keep:
    mov rdx, r13
    call .store
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

; The next rdx bytes of the data into the buffer.
.store:
    sub rsp, 8
    mov rdi, [rbx + PyBlake2.buflen]
    add [rbx + PyBlake2.buflen], rdx
    lea rdi, [rbx + rdi + PyBlake2.buf]
    mov rsi, r12
    add r12, rdx
    sub r13, rdx
    call ap_memcpy
    add rsp, 8
    ret

; rdx whole blocks at rsi, none of them the last.
.compress:
    sub rsp, 8
    mov rdi, rbx
    mov rcx, r14
    xor r8d, r8d
    xor r9d, r9d
    call b2_compress
    add rsp, 8
    ret
END_FUNC b2_absorb

;; ============================================================================
;; b2_feed(rdi = PyBlake2*, rsi = data Value) -> rax = 0
;; Fails: -1
;; ============================================================================
B2F_VIEW  equ Py_buffer_size
B2F_FRAME equ Py_buffer_size + 8    ; + 1 push = 112, 16-aligned
DEF_FUNC_LOCAL b2_feed, B2F_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    lea rsi, [rbp - B2F_VIEW]
    call hc_view
    ERR_M1 .out
    mov rdi, rbx
    call hc_lock
    cmp qword [rbp - B2F_VIEW + Py_buffer.len], HC_DETACH_FROM
    jb .hash
    ALLOW_THREADS_BEGIN
.hash:
    mov rdi, rbx
    mov rsi, [rbp - B2F_VIEW + Py_buffer.buf]
    mov rdx, [rbp - B2F_VIEW + Py_buffer.len]
    call b2_absorb
    cmp qword [rbp - B2F_VIEW + Py_buffer.len], HC_DETACH_FROM
    jb .hashed
    ALLOW_THREADS_END
.hashed:
    mov rdi, rbx
    call hc_unlock
    lea rdi, [rbp - B2F_VIEW]
    call hc_view_release
    xor eax, eax
.out:
    pop rbx
    leave
    ret
END_FUNC b2_feed

;; ############################################################################
;;                       THE CONSTRUCTOR
;; ############################################################################

;; b2_object_new(rdi = blake2b or blake2s) -> rax = one with everything zero
DEF_FUNC_LOCAL b2_object_new, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov edi, PyBlake2_size
    call ap_malloc
    xchg rbx, rax
    INIT_OBJ_RC rbx
    mov [rbx + PyObject.ob_type], rax
    lea rdi, [rbx + PyBlake2.digest_size]
    xor esi, esi
    mov edx, PyBlake2_size - PyBlake2.digest_size
    call ap_memset
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC b2_object_new

;; b2_dealloc(rdi = PyBlake2*) -> nothing; leaves no state in memory
DEF_FUNC_LOCAL b2_dealloc, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rdi, [rdi + PyBlake2.digest_size]
    xor esi, esi
    mov edx, PyBlake2_size - PyBlake2.digest_size
    call ap_memset
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC b2_dealloc

;; b2_int_arg(rdi = Value) -> rax = it as a C int, rdx = 0
;; Fails: rdx = -1
DEF_FUNC_LOCAL b2_int_arg
    call obj_as_c_long          ; err: rdx says
    test rdx, rdx
    jnz .not_long
    movsxd rcx, eax
    cmp rcx, rax
    jne .too_large
    leave
    ret
.not_long:
    mov rax, [gs:ThreadState.current_exception]
    mov rax, [rax + PyObject.ob_type]
    IS_TYPE rax, exc_OverflowError_type
    jne .fail
.too_large:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C int"
.fail:
    mov rdx, -1
    leave
    ret
END_FUNC b2_int_arg

;; b2_unsigned_arg(rdi = Value, rsi = what to say when it is over 64 bits, C
;;   string) -> rax = it as an unsigned 64-bit number, rdx = 0
;; Fails: rdx = -1
B2U_LARGE equ 8
B2U_LIMB  equ 16
B2U_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL b2_unsigned_arg, B2U_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - B2U_LARGE], rsi
    call int_is_integer
    test eax, eax
    jz .not_int
    mov rdi, rbx
    call obj_as_index_object    ; err: it is an int
    mov rbx, rax
    mov rdi, rax
    lea r8, [rbp - B2U_LIMB]
    call int_view
    xor ecx, ecx
    test rdx, rdx
    js .negative
    jz .have
    cmp rdx, 1
    ja .large
    mov rcx, [rax]
.have:
    mov [rbp - B2U_LIMB], rcx
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - B2U_LIMB]
    xor edx, edx
    pop rbx
    leave
    ret
.not_int:
    FAIL exc_TypeError_type, "an integer is required", .fail
.negative:
    SET_EXC exc_ValueError_type, "value must be positive"
    jmp .release
.large:
    lea rdi, [rel exc_OverflowError_type]
    mov rsi, [rbp - B2U_LARGE]
    call exc_format
.release:
    mov rdi, rbx
    DECREF_V rdi, rcx
.fail:
    mov rdx, -1
    pop rbx
    leave
    ret
END_FUNC b2_unsigned_arg

; The arguments, in the order of the specs; a number replaces its Value.
B2I_DATA        equ 0
B2I_DIGEST_SIZE equ 1
B2I_KEY         equ 2
B2I_SALT        equ 3
B2I_PERSON      equ 4
B2I_FANOUT      equ 5
B2I_DEPTH       equ 6
B2I_LEAF_SIZE   equ 7
B2I_NODE_OFFSET equ 8
B2I_NODE_DEPTH  equ 9
B2I_INNER_SIZE  equ 10
B2I_LAST_NODE   equ 11
B2I_SECURITY    equ 12
B2I_COUNT       equ 13
B2N_ARGS  equ 8*B2I_COUNT
B2N_VIEWS equ B2N_ARGS + 3*Py_buffer_size   ; key, salt, person
B2N_OUT   equ B2N_VIEWS + 8     ; the longest digest
B2N_FRAME equ B2N_VIEWS + 8     ; + 2 pushes = 416, 16-aligned
%define B2N_ARG(i) rbp - B2N_ARGS + 8*(i)
%define B2N_VIEW(i) rbp - B2N_VIEWS + Py_buffer_size*((i) - B2I_KEY)
%macro B2_INT_ARG 2             ; which, and what it is when not given
    mov rdi, [B2N_ARG(%1)]
    mov eax, %2
    test rdi, rdi
    jz %%have
    call b2_int_arg             ; err: rdx says
    test rdx, rdx
    jnz .fail
%%have:
    mov [B2N_ARG(%1)], rax
%endmacro
%macro B2_UNSIGNED_ARG 2        ; which, and the words for one that is too large
    mov rdi, [B2N_ARG(%1)]
    test rdi, rdi
    jz %%have                   ; whose 0 is the number too
    CSTRING rsi, %2
    call b2_unsigned_arg        ; err: rdx says
    test rdx, rdx
    jnz .fail
    mov [B2N_ARG(%1)], rax
%%have:
%endmacro
%macro B2_BYTES_ARG 1
    mov rdi, [B2N_ARG(%1)]
    test rdi, rdi
    jz %%have
    lea rsi, [B2N_VIEW(%1)]
    mov edx, PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: its -1 is looked at below
    test eax, eax
    jns %%have
    mov qword [B2N_VIEW(%1) + Py_buffer.obj], 0
    jmp .fail
%%have:
%endmacro
%macro B2_BYTE_FIELD 4          ; which, its least, its message, where it goes
    mov rax, [B2N_ARG(%1)]
    lea rcx, [rax - %2]
    CSTRING rsi, %3
    cmp rcx, 255 - %2
    ja .bad_value
    mov [rbx + PyBlake2.h + %4], al
%endmacro

;; ============================================================================
;; b2_new(rdi = blake2b or blake2s, rsi = args, rdx = nargs) -> rax = one
;; Fails: 0
;;
;; Every argument is converted before any is looked at, as CPython's argument
;; parser has it, so the first refusal is the same one.
;; ============================================================================
DEF_FUNC_LOCAL b2_new, B2N_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    xor eax, eax
%assign B2I 0
%rep 3
    mov [B2N_VIEW(B2I_KEY + B2I) + Py_buffer.obj], rax
    mov [B2N_VIEW(B2I_KEY + B2I) + Py_buffer.len], rax
%assign B2I B2I + 1
%endrep
    xor r12d, r12d
    lea rdx, [rel b2s_spec]
    mov qword [rbp - B2N_OUT], B2S_OUT
    IS_TYPE rbx, blake2b_type
    jne .bind
    mov r12d, 1                 ; a blake2b
    lea rdx, [rel b2b_spec]
    mov qword [rbp - B2N_OUT], B2B_OUT
.bind:
    lea rcx, [B2N_ARG(0)]
    call clinic_bind
    ERR_M1 .refused
    B2_INT_ARG B2I_DIGEST_SIZE, [rbp - B2N_OUT]
    B2_BYTES_ARG B2I_KEY
    B2_BYTES_ARG B2I_SALT
    B2_BYTES_ARG B2I_PERSON
    B2_INT_ARG B2I_FANOUT, 1
    B2_INT_ARG B2I_DEPTH, 1
    B2_UNSIGNED_ARG B2I_LEAF_SIZE, "Python int too large to convert to C unsigned long"
    B2_UNSIGNED_ARG B2I_NODE_OFFSET, "int too big to convert"
    B2_INT_ARG B2I_NODE_DEPTH, 0
    B2_INT_ARG B2I_INNER_SIZE, 0
%assign B2I B2I_LAST_NODE
%rep 2
    mov rdi, [B2N_ARG(B2I)]
    test rdi, rdi
    jz .flag_ %+ B2I
    call obj_is_true
    ERR_M1 .fail
    movsxd rax, eax
    mov [B2N_ARG(B2I)], rax
.flag_ %+ B2I:
%assign B2I B2I + 1
%endrep

    mov rdi, rbx
    call b2_object_new
    mov rbx, rax
    mov rax, [B2N_ARG(B2I_DIGEST_SIZE)]
    mov rdx, [rbp - B2N_OUT]
    lea rcx, [rax - 1]
    CSTRING rsi, "digest_size must be between 1 and %d bytes"
    cmp rcx, rdx
    jae .bad_value
    mov [rbx + PyBlake2.digest_size], rax
    mov [rbx + PyBlake2.h + B2Param.digest_size], al

    mov edx, B2S_SALT
    mov ecx, B2B_SALT
    test r12d, r12d
    cmovnz edx, ecx
    CSTRING rsi, "maximum salt length is %d bytes"
    cmp [B2N_VIEW(B2I_SALT) + Py_buffer.len], rdx
    ja .bad_value
    CSTRING rsi, "maximum person length is %d bytes"
    cmp [B2N_VIEW(B2I_PERSON) + Py_buffer.len], rdx
    ja .bad_value
    B2_BYTE_FIELD B2I_FANOUT, 0, "fanout must be between 0 and 255", B2Param.fanout
    B2_BYTE_FIELD B2I_DEPTH, 1, "depth must be between 1 and 255", B2Param.depth
    mov rax, [B2N_ARG(B2I_LEAF_SIZE)]
    mov ecx, 0xffffffff
    CSTRING rsi, "leaf_size is too large"
    cmp rax, rcx
    ja .bad_size
    mov [rbx + PyBlake2.h + B2Param.leaf_size], eax
    mov rax, [B2N_ARG(B2I_NODE_OFFSET)]
    test r12d, r12d
    jnz .offset_fits
    mov rcx, rax
    shr rcx, 48
    CSTRING rsi, "node_offset is too large"
    jnz .bad_size
.offset_fits:
    mov [rbx + PyBlake2.h + B2Param.node_offset], rax
    B2_BYTE_FIELD B2I_NODE_DEPTH, 0, "node_depth must be between 0 and 255", B2PS_NODE_DEPTH
    mov rcx, [B2N_ARG(B2I_INNER_SIZE)]
    mov rdx, [rbp - B2N_OUT]
    CSTRING rsi, "inner_size must be between 0 and is %d"
    cmp rcx, rdx
    ja .bad_value
    CSTRING rsi, "maximum key length is %d bytes"
    cmp [B2N_VIEW(B2I_KEY) + Py_buffer.len], rdx
    ja .bad_value
    test r12d, r12d
    jz .small_fields
    ; node_offset took the two bytes those go to in a blake2s.
    mov rdx, [B2N_ARG(B2I_NODE_OFFSET)]
    mov [rbx + PyBlake2.h + B2Param.node_offset], rdx
    mov [rbx + PyBlake2.h + B2Param.b_node_depth], al
    mov [rbx + PyBlake2.h + B2Param.b_inner_size], cl
    lea r12, [rbx + PyBlake2.h + B2PB_PERSON]
    lea rdi, [rbx + PyBlake2.h + B2PB_SALT]
    jmp .salt
.small_fields:
    mov [rbx + PyBlake2.h + B2PS_INNER_SIZE], cl
    lea r12, [rbx + PyBlake2.h + B2PS_PERSON]
    lea rdi, [rbx + PyBlake2.h + B2PS_SALT]
.salt:
    mov rsi, [B2N_VIEW(B2I_SALT) + Py_buffer.buf]
    mov rdx, [B2N_VIEW(B2I_SALT) + Py_buffer.len]
    test rdx, rdx
    jz .person
    call ap_memcpy
.person:
    mov rdi, r12
    mov rsi, [B2N_VIEW(B2I_PERSON) + Py_buffer.buf]
    mov rdx, [B2N_VIEW(B2I_PERSON) + Py_buffer.len]
    test rdx, rdx
    jz .key
    call ap_memcpy
.key:
    mov rdx, [B2N_VIEW(B2I_KEY) + Py_buffer.len]
    test rdx, rdx
    jz .start
    mov [rbx + PyBlake2.h + B2Param.key_size], dl
    lea rdi, [rbx + PyBlake2.buf]       ; a block of it, filled up with zeros
    mov rsi, [B2N_VIEW(B2I_KEY) + Py_buffer.buf]
    call ap_memcpy
    mov rdi, rbx
    call b2_block_size
    mov [rbx + PyBlake2.buflen], rax
.start:
    mov rdi, rbx
    call b2_start
    mov rax, [B2N_ARG(B2I_LAST_NODE)]
    neg rax
    mov [rbx + PyBlake2.last_node], rax
    mov rsi, [B2N_ARG(B2I_DATA)]
    test rsi, rsi
    jz .made
    mov rdi, rbx
    call b2_feed
    ERR_M1 .drop
.made:
    call .release_views
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.bad_size:
    lea rdi, [rel exc_OverflowError_type]
    jmp .raise
.bad_value:
    lea rdi, [rel exc_ValueError_type]
.raise:
    call exc_format
.drop:
    mov rdi, rbx
    call obj_decref
.fail:
    call .release_views
.refused:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.release_views:
    sub rsp, 8
    lea rdi, [B2N_VIEW(B2I_KEY)]
    call hc_view_release
    lea rdi, [B2N_VIEW(B2I_SALT)]
    call hc_view_release
    lea rdi, [B2N_VIEW(B2I_PERSON)]
    call hc_view_release
    add rsp, 8
    ret
END_FUNC b2_new

;; b2_start(rdi = PyBlake2*, its parameter block in .h) -> nothing, with .h
;;   ready for the first block
;; ABI: leaf
DEF_FUNC_BARE_LOCAL b2_start
    mov rax, [rdi + PyObject.ob_type]
    lea rsi, [rel b2b_iv]
    mov edx, 8
    IS_TYPE rax, blake2b_type
    je .word
    lea rsi, [rel b2s_iv]
    mov edx, 4
.word:
    dec edx
    mov rax, [rsi + rdx*8]
    xor [rdi + rdx*8 + PyBlake2.h], rax
    test edx, edx
    jnz .word
    ret
END_FUNC b2_start

;; ############################################################################
;;                       METHODS
;; ############################################################################

;; b2_method_update(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL b2_method_update
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call b2_feed
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC b2_method_update

;; b2_copy(rdi = PyBlake2*, rsi = PyBlake2*) -> nothing; the state of the
;;   second becomes the first's
B2C_TO    equ 8
B2C_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL b2_copy, B2C_FRAME
    push rbx
    mov rbx, rsi
    mov [rbp - B2C_TO], rdi
    mov rdi, rsi
    call hc_lock
    mov rdi, [rbp - B2C_TO]
    mov rax, [rbx + PyBlake2.digest_size]
    mov [rdi + PyBlake2.digest_size], rax
    add rdi, PyBlake2.count
    lea rsi, [rbx + PyBlake2.count]
    mov edx, PyBlake2_size - PyBlake2.count
    call ap_memcpy
    mov rdi, rbx
    call hc_unlock
    pop rbx
    leave
    ret
END_FUNC b2_copy

;; b2_method_copy(rdi = args) -> rax = another one with the same state
DEF_FUNC_LOCAL b2_method_copy
    push rbx
    push r12
    mov rbx, [rdi]
    mov rdi, [rbx + PyObject.ob_type]
    call b2_object_new
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call b2_copy
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC b2_method_copy

;; b2_method_digest(rdi = args) -> rax = the digest so far, a bytes
;;
;; The last block is compressed in a copy: more data may come.
B2D_STATE equ PyBlake2_size
B2D_FRAME equ PyBlake2_size + 8 ; + 2 pushes = 288, 16-aligned
DEF_FUNC_LOCAL b2_method_digest, B2D_FRAME
    push rbx
    push r12
    mov rsi, [rdi]
    lea rbx, [rbp - B2D_STATE]
    mov rax, [rsi + PyObject.ob_type]
    mov [rbx + PyObject.ob_type], rax
    mov rdi, rbx
    call b2_copy
    mov rdi, rbx
    call b2_block_size
    mov r12, [rbx + PyBlake2.buflen]
    lea rdi, [rbx + r12 + PyBlake2.buf]
    xor esi, esi
    mov rdx, rax
    sub rdx, r12
    call ap_memset
    mov rdi, rbx
    lea rsi, [rbx + PyBlake2.buf]
    mov edx, 1
    mov rcx, r12
    mov r8, -1
    mov r9, [rbx + PyBlake2.last_node]
    call b2_compress
    lea rdi, [rbx + PyBlake2.h]
    mov rsi, [rbx + PyBlake2.digest_size]
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret
END_FUNC b2_method_digest
%if (B2D_FRAME + 16) % 16
    %error "b2_method_digest misaligns the stack"
%endif

;; b2_method_hexdigest(rdi = args) -> rax = the digest so far in hex, a str
;; Fails: 0
DEF_FUNC_LOCAL b2_method_hexdigest
    call b2_method_digest
    mov rdi, rax
    call hc_hex                 ; err: its 0 is this one's too
    leave
    ret
END_FUNC b2_method_hexdigest

;; b2_get_digest_size(rdi = self) -> rax = an int Value
;; ABI: leaf
DEF_FUNC_BARE_LOCAL b2_get_digest_size
    mov rax, [rdi + PyBlake2.digest_size]
    add rax, [rel v_int_bias]
    ret
END_FUNC b2_get_digest_size

;; b2_get_block_size(rdi = self) -> rax = an int Value
DEF_FUNC_LOCAL b2_get_block_size
    call b2_block_size
    add rax, [rel v_int_bias]
    leave
    ret
END_FUNC b2_get_block_size

;; b2_get_name(rdi = self) -> rax = "blake2b" or "blake2s"
DEF_FUNC_LOCAL b2_get_name
    mov rax, [rdi + PyObject.ob_type]
    CSTRING rdi, "blake2s"
    IS_TYPE rax, blake2b_type
    jne .make
    CSTRING rdi, "blake2b"
.make:
    call str_from_cstr_heap
    leave
    ret
END_FUNC b2_get_name

;; ############################################################################
;;                       THE MODULE
;; ############################################################################

%macro B2_INT_ATTR 2            ; into the dict in rbx
    CSTRING rdi, %1
    mov rsi, V_INT(%2)
    mov rdx, rbx
    call core_publish
%endmacro
%macro B2_GETSET 2
    mov rdi, rbx
    CSTRING rsi, %1
    lea rdx, [rel %2]
    xor ecx, ecx
    call dict_add_getset
%endmacro
%macro B2_FILL_TYPE 2           ; type, its sizes' prefix
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel slot_method_new]
    call dict_add_new
    ADD_FN_N b2_n_update, b2_method_update, 2, 2
    ADD_FN_N b2_n_digest, b2_method_digest, 1, 1
    ADD_FN_N b2_n_hexdigest, b2_method_hexdigest, 1, 1
    ADD_FN_N b2_n_copy, b2_method_copy, 1, 1
    B2_GETSET "name", b2_get_name
    B2_GETSET "block_size", b2_get_block_size
    B2_GETSET "digest_size", b2_get_digest_size
    B2_INT_ATTR "SALT_SIZE", %2_SALT
    B2_INT_ATTR "PERSON_SIZE", %2_SALT
    B2_INT_ATTR "MAX_KEY_SIZE", %2_OUT
    B2_INT_ATTR "MAX_DIGEST_SIZE", %2_OUT
    CSTRING rdi, "__module__"
    CSTRING rsi, "_blake2"
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel %1]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
%endmacro

;; b2_types_init() -> nothing; fills the two type dictionaries
DEF_FUNC_LOCAL b2_types_init, 8 ; + 1 push = 16, 16-aligned
    push rbx
    B2_FILL_TYPE blake2b_type, B2B
    B2_FILL_TYPE blake2s_type, B2S
    pop rbx
    leave
    ret
END_FUNC b2_types_init

;; ============================================================================
;; blake2_module_create() -> rax = the _blake2 module
;; ============================================================================
DEF_FUNC blake2_module_create
    push rbx
    push r12
    cmp qword [rel blake2b_type + PyTypeObject.tp_dict], 0
    jne .types_ready
    call b2_types_init
.types_ready:
    call dict_new
    mov rbx, rax
    CSTRING rdi, "blake2b"
    lea rsi, [rel blake2b_type]
    mov rdx, rbx
    call core_publish
    B2_INT_ATTR "BLAKE2B_SALT_SIZE", B2B_SALT
    B2_INT_ATTR "BLAKE2B_PERSON_SIZE", B2B_SALT
    B2_INT_ATTR "BLAKE2B_MAX_KEY_SIZE", B2B_OUT
    B2_INT_ATTR "BLAKE2B_MAX_DIGEST_SIZE", B2B_OUT
    CSTRING rdi, "blake2s"
    lea rsi, [rel blake2s_type]
    mov rdx, rbx
    call core_publish
    B2_INT_ATTR "BLAKE2S_SALT_SIZE", B2S_SALT
    B2_INT_ATTR "BLAKE2S_PERSON_SIZE", B2S_SALT
    B2_INT_ATTR "BLAKE2S_MAX_KEY_SIZE", B2S_OUT
    B2_INT_ATTR "BLAKE2S_MAX_DIGEST_SIZE", B2S_OUT
    CSTRING rdi, "__doc__"
    CSTRING rsi, `_blake2b provides BLAKE2b for hashlib\n`
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "_blake2"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call module_new
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC blake2_module_create

section .rodata
b2_n_update:    db "update", 0
b2_n_digest:    db "digest", 0
b2_n_hexdigest: db "hexdigest", 0
b2_n_copy:      db "copy", 0

section .data
%macro B2_TYPE_OBJECT 2         ; label, name
align 8
%1:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq %%name                   ; tp_name
    dq PyBlake2_size            ; tp_basicsize
    dq b2_dealloc               ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq b2_new                   ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_FINAL          ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
[section .rodata]
%%name: db "_blake2.", %2, 0
__?SECT?__
%endmacro
B2_TYPE_OBJECT blake2b_type, "blake2b"
B2_TYPE_OBJECT blake2s_type, "blake2s"
