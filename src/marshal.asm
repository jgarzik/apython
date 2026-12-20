; marshal.asm - Read Python marshal format from buffer
; Implements the marshal deserialization protocol for .pyc files

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "marshal.inc"
%include "opcodes.inc"

;; ============================================================================
;; The marshal type codes and .pyc header constants
;; (was include/marshal.inc)
;; ============================================================================

; Marshal type codes (from CPython Python/marshal.c)
MARSHAL_TYPE_NULL             equ 0x30  ; '0'
MARSHAL_TYPE_NONE             equ 0x4e  ; 'N'
MARSHAL_TYPE_FALSE            equ 0x46  ; 'F'
MARSHAL_TYPE_TRUE             equ 0x54  ; 'T'
MARSHAL_TYPE_STOPITER         equ 0x53  ; 'S'
MARSHAL_TYPE_ELLIPSIS         equ 0x2e  ; '.'
MARSHAL_TYPE_INT              equ 0x69  ; 'i'
MARSHAL_TYPE_INT64            equ 0x49  ; 'I'
MARSHAL_TYPE_FLOAT            equ 0x66  ; 'f'
MARSHAL_TYPE_BINARY_FLOAT     equ 0x67  ; 'g'
MARSHAL_TYPE_COMPLEX          equ 0x78  ; 'x'
MARSHAL_TYPE_BINARY_COMPLEX   equ 0x79  ; 'y'
MARSHAL_TYPE_LONG             equ 0x6c  ; 'l'
MARSHAL_TYPE_STRING           equ 0x73  ; 's'
MARSHAL_TYPE_INTERNED         equ 0x74  ; 't'
MARSHAL_TYPE_REF              equ 0x72  ; 'r'
MARSHAL_TYPE_TUPLE            equ 0x28  ; '('
MARSHAL_TYPE_CODE             equ 0x63  ; 'c'
; The most slots a frame will be built for.  frame_new adds co_nlocalsplus and
; co_stacksize in 32 bits, so a crafted pair near 2^31 wrapped to a small
; total and the frame came out far too short; the value stack then ran off the
; end of it.  No compiler produces a million of either.
MARSHAL_MAX_SLOTS             equ 1000000
MARSHAL_TYPE_UNICODE          equ 0x75  ; 'u'
MARSHAL_TYPE_SET              equ 0x3c  ; '<'
; Mutable container types (used by the marshal module, not .pyc constants).
MARSHAL_TYPE_LIST             equ 0x5b  ; '['
MARSHAL_TYPE_DICT             equ 0x7b  ; '{'
MARSHAL_TYPE_FROZENSET        equ 0x3e  ; '>'
MARSHAL_TYPE_ASCII            equ 0x61  ; 'a'
MARSHAL_TYPE_ASCII_INTERNED   equ 0x41  ; 'A'
MARSHAL_TYPE_SMALL_TUPLE      equ 0x29  ; ')'
MARSHAL_TYPE_SHORT_ASCII      equ 0x7a  ; 'z'
MARSHAL_TYPE_SHORT_ASCII_INTERNED equ 0x5a ; 'Z'

; Flag to indicate object should be added to reference list
MARSHAL_FLAG_REF              equ 0x80

; .pyc file header
PYC_MAGIC_3_12    equ 0x0a0d0dcb  ; 3531 in little-endian with \r\n
PYC_HEADER_SIZE   equ 16          ; magic(4) + flags(4) + timestamp/size(8)
extern mem_fits
extern mem_fits_values
extern bytes_utf8_check
extern ul_text
extern strtod_strict
extern ap_strlen
extern exc_format
extern __gmpz_import
extern int_shrink
extern float_from_f64
extern complex_from_doubles
extern exc_SystemError_type
extern dict_set_str
extern str_intern_bytes
extern bool_true
extern bool_false
extern str_new_heap
extern tuple_new
extern bytes_from_data
extern ap_malloc
extern ap_free
extern str_type
extern bytes_type
extern tuple_type
extern ap_realloc
extern __gmpz_init
extern int_type
extern exc_RuntimeError_type
extern ap_memcpy
extern code_type
extern obj_decref
extern obj_incref

; Initial capacity for the reference list
MARSHAL_REFS_INIT_CAP equ 64

; What marshal_error holds: 0, or the number of a row of marshal_errors.
MARSHAL_ERR_NONE  equ 0
MARSHAL_ERR_EXC   equ 1         ; whatever exception is pending
MARSHAL_ERR_EOF   equ 2
MARSHAL_ERR_BYTE  equ 3         ; it ended where one byte was due, or in a file
MARSHAL_ERR_OBJ   equ 4         ; it ended where an object was due
MARSHAL_ERR_TYPE  equ 5
MARSHAL_ERR_REF   equ 6
MARSHAL_ERR_DIGIT equ 7
MARSHAL_ERR_NORM  equ 8
MARSHAL_ERR_LONG  equ 9
MARSHAL_ERR_STR   equ 10
MARSHAL_ERR_BYTES equ 11
MARSHAL_ERR_TUPLE equ 12
MARSHAL_ERR_LIST  equ 13
MARSHAL_ERR_SET   equ 14
MARSHAL_ERR_DEEP  equ 15
MARSHAL_ERR_NULL  equ 16        ; a NULL, which only a dict has a use for
MARSHAL_ERR_NTUP  equ 17
MARSHAL_ERR_NLIST equ 18
MARSHAL_ERR_NSET  equ 19
MARSHAL_ERR_NCODE equ 20
MARSHAL_ERR_FIELD equ 21        ; a code object no compiler made
MARSHAL_ERR_NAMES equ 22
MARSHAL_ERR_ODD   equ 23
MARSHAL_ERR_VARS  equ 24
MARSHAL_ERR_SLOTS equ 25
MARSHAL_ERRORS    equ 26

; How much machine stack a nested read is allowed to reach down into.  The
; reader recurses once per level of nesting and a stream can nest as deeply as
; it likes, so `marshal.loads(b"(\x01\x00\x00\x00" * 200000)` walked the C
; stack off its end.  Measuring rsp against a floor set by the entry point
; costs one compare per object and needs no counter to keep balanced across
; the handlers' several exits.
MARSHAL_STACK_ROOM equ 1024 * 1024

;; ============================================================================
;; marshal_fail(edi = MARSHAL_ERR_*) -> rax = 0
;;
;; The first failure is the one kept: everything after it is the reader
;; reading zeros on its way out.
;; ============================================================================
DEF_FUNC_LOCAL marshal_fail
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .mf_done
    mov edi, edi
    mov [r11 + MarshalState.marshal_error], rdi
.mf_done:
    xor eax, eax
    leave
    ret
END_FUNC marshal_fail

;; marshal_raise(rdi = MARSHAL_ERR_*) -> rax = 0, with its exception pending
DEF_FUNC_LOCAL marshal_raise
    cmp edi, MARSHAL_ERR_EXC
    je .pending
    lea rax, [rel marshal_errors]
    shl edi, 4
    mov rsi, [rax + rdi + 8]
    mov rdi, [rax + rdi]
    call set_exception
.pending:
    xor eax, eax
    leave
    ret
END_FUNC marshal_raise

;; ============================================================================
;; marshal_stream_fill(rdi = dst_ptr, rsi = n) -> eax = 1 ok, 0 failed
;;
;; Incremental stream reader for marshal.load(file).  Prefers file.readinto
;; (matching CPython's r_string) and falls back to file.read(n).
;; Records MARSHAL_ERR_EOF on short read or MARSHAL_ERR_EXC when Python raised
;; or read/readinto returned invalid/excess data.
;; ============================================================================
MSF_DST   equ 8
MSF_N     equ 16
MSF_ARG   equ 24
MSF_RES   equ 32
MSF_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL marshal_stream_fill, MSF_FRAME
    push rbx
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .msf_fail
    test rsi, rsi
    jz .msf_ok
    mov [rbp - MSF_DST], rdi
    mov [rbp - MSF_N], rsi

    mov r11, [gs:ThreadState.ts_marshal]
    mov rbx, [r11 + MarshalState.marshal_readinto]
    test rbx, rbx
    jz .msf_use_read

    ; Allocate bytearray(n) and call file.readinto(ba)
    mov rdi, rsi
    extern val_from_i64
    call val_from_i64
    mov [rbp - MSF_ARG], rax
    extern bytearray_type, bytearray_type_call
    lea rdi, [rel bytearray_type]
    lea rsi, [rbp - MSF_ARG]
    mov edx, 1
    call bytearray_type_call    ; err: checked below after releasing n Value
    mov [rbp - MSF_RES], rax
    mov rdi, [rbp - MSF_ARG]
    DECREF_V rdi, rcx
    mov rax, [rbp - MSF_RES]
    test rax, rax
    jz .msf_exc
    mov [rbp - MSF_ARG], rax    ; own bytearray across readinto

    mov rdi, rbx
    lea rsi, [rbp - MSF_ARG]
    mov edx, 1
    extern obj_call_n
    call obj_call_n             ; err: 0 checked below after releasing ba
    ERR_NULL .msf_ri_exc
    mov [rbp - MSF_RES], rax
    mov rdi, rax
    extern obj_as_index
    call obj_as_index           ; err: -1 with exception checked below
    mov rbx, rax
    mov rdi, [rbp - MSF_RES]
    DECREF_V rdi, rcx
    cmp rbx, -1
    jne .msf_ri_have_len
    cmp qword [gs:ThreadState.current_exception], 0
    jne .msf_ri_exc
.msf_ri_have_len:
    test rbx, rbx
    js .msf_ri_too_much
    cmp rbx, [rbp - MSF_N]
    jg .msf_ri_too_much
    jl .msf_ri_eof

    ; Copy n bytes out of bytearray into dst_ptr
    mov rax, [rbp - MSF_ARG]
    mov rsi, [rax + PyByteArrayObject.ob_bytes]
    mov rdi, [rbp - MSF_DST]
    mov rdx, [rbp - MSF_N]
    call ap_memcpy
    mov rdi, [rbp - MSF_ARG]
    call obj_decref
    jmp .msf_ok

.msf_ri_too_much:
    mov rdi, [rbp - MSF_ARG]
    call obj_decref
    jmp .msf_too_much
.msf_ri_eof:
    mov rdi, [rbp - MSF_ARG]
    call obj_decref
    mov edi, MARSHAL_ERR_BYTE
    call marshal_fail
    jmp .msf_fail
.msf_ri_exc:
    mov rdi, [rbp - MSF_ARG]
    call obj_decref
    jmp .msf_exc

.msf_use_read:
    mov r11, [gs:ThreadState.ts_marshal]
    mov rbx, [r11 + MarshalState.marshal_read]
    mov rdi, [rbp - MSF_N]
    call val_from_i64
    mov [rbp - MSF_ARG], rax
    mov rdi, rbx
    lea rsi, [rbp - MSF_ARG]
    mov edx, 1
    call obj_call_n             ; err: checked below after releasing n Value
    mov [rbp - MSF_RES], rax
    mov rdi, [rbp - MSF_ARG]
    DECREF_V rdi, rcx
    mov rdi, [rbp - MSF_RES]
    test rdi, rdi
    jz .msf_exc
    extern bytes_like_ptr_len
    call bytes_like_ptr_len
    test ecx, ecx
    jz .msf_rd_bad_type
    cmp r10, [rbp - MSF_N]
    jg .msf_rd_too_much
    jl .msf_rd_eof
    mov rsi, rax
    mov rdi, [rbp - MSF_DST]
    mov rdx, [rbp - MSF_N]
    call ap_memcpy
    mov rdi, [rbp - MSF_RES]
    DECREF_V rdi, rcx
.msf_ok:
    mov eax, 1
    pop rbx
    leave
    ret
.msf_rd_bad_type:
    mov rdi, [rbp - MSF_RES]
    DECREF_V rdi, rcx
    SET_EXC exc_TypeError_type, "read() didn't return bytes"
    jmp .msf_exc
.msf_rd_too_much:
    mov rbx, r10
    mov rdi, [rbp - MSF_RES]
    DECREF_V rdi, rcx
.msf_too_much:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "read() returned too much data: %d bytes requested, %d returned"
    mov rdx, [rbp - MSF_N]
    mov rcx, rbx
    call exc_format
    jmp .msf_exc
.msf_rd_eof:
    mov rdi, [rbp - MSF_RES]
    DECREF_V rdi, rcx
    mov edi, MARSHAL_ERR_BYTE
    call marshal_fail
    jmp .msf_fail
.msf_exc:
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .msf_fail
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_EXC
.msf_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC marshal_stream_fill

;; ============================================================================
;; marshal_read_byte() -> byte in al
;; Read one byte from marshal_buf[marshal_pos], increment marshal_pos.
;; ============================================================================
MR_TMP equ 8
DEF_FUNC_LOCAL marshal_read_byte, 16
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_readinto]
    mov r11, [gs:ThreadState.ts_marshal]
    or rax, [r11 + MarshalState.marshal_read]
    jnz .mrb_stream

    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_pos]
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rax, [r11 + MarshalState.marshal_len]
    jge .mrb_eof

    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.marshal_buf]
    movzx eax, byte [rcx + rax]
    mov r11, [gs:ThreadState.ts_marshal]
    inc qword [r11 + MarshalState.marshal_pos]

    leave
    ret
.mrb_stream:
    lea rdi, [rbp - MR_TMP]
    mov esi, 1
    call marshal_stream_fill
    test eax, eax
    jz .mrb_sfail
    movzx eax, byte [rbp - MR_TMP]
    leave
    ret
.mrb_sfail:
    xor eax, eax
    leave
    ret
.mrb_eof:
    mov edi, MARSHAL_ERR_BYTE
    call marshal_fail
    xor eax, eax
    leave
    ret
END_FUNC marshal_read_byte

;; ============================================================================
;; marshal_read_long() -> int32 in eax
;; Read 4 bytes little-endian from buffer.
;; ============================================================================
DEF_FUNC_LOCAL marshal_read_long, 16
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_readinto]
    mov r11, [gs:ThreadState.ts_marshal]
    or rax, [r11 + MarshalState.marshal_read]
    jnz .mrl_stream

    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_pos]
    lea rcx, [rax + 4]
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rcx, [r11 + MarshalState.marshal_len]
    jg .mrl_eof

    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.marshal_buf]
    mov eax, [rcx + rax]       ; little-endian read (x86 native)
    mov r11, [gs:ThreadState.ts_marshal]
    add qword [r11 + MarshalState.marshal_pos], 4

    leave
    ret
.mrl_stream:
    lea rdi, [rbp - MR_TMP]
    mov esi, 4
    call marshal_stream_fill
    test eax, eax
    jz .mrl_sfail
    mov eax, [rbp - MR_TMP]
    leave
    ret
.mrl_sfail:
    xor eax, eax
    leave
    ret
.mrl_eof:
    mov edi, MARSHAL_ERR_EOF
    call marshal_fail
    xor eax, eax
    leave
    ret
END_FUNC marshal_read_long

;; ============================================================================
;; marshal_read_long64() -> int64 in rax
;; Read 8 bytes little-endian from buffer.
;; ============================================================================
DEF_FUNC_LOCAL marshal_read_long64, 16
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_readinto]
    mov r11, [gs:ThreadState.ts_marshal]
    or rax, [r11 + MarshalState.marshal_read]
    jnz .mrl64_stream

    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_pos]
    lea rcx, [rax + 8]
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rcx, [r11 + MarshalState.marshal_len]
    jg .mrl64_eof

    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.marshal_buf]
    mov rax, [rcx + rax]       ; little-endian read (x86 native)
    mov r11, [gs:ThreadState.ts_marshal]
    add qword [r11 + MarshalState.marshal_pos], 8

    leave
    ret
.mrl64_stream:
    lea rdi, [rbp - MR_TMP]
    mov esi, 8
    call marshal_stream_fill
    test eax, eax
    jz .mrl64_sfail
    mov rax, [rbp - MR_TMP]
    leave
    ret
.mrl64_sfail:
    xor eax, eax
    leave
    ret
.mrl64_eof:
    mov edi, MARSHAL_ERR_EOF
    call marshal_fail
    xor eax, eax
    leave
    ret
END_FUNC marshal_read_long64

;; ============================================================================
;; marshal_read_bytes(int64_t n) -> pointer to bytes in buffer (rax)
;; Returns pointer to current position in buffer, advances pos by n.
;; ============================================================================
DEF_FUNC_LOCAL marshal_read_bytes, 16
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_readinto]
    mov r11, [gs:ThreadState.ts_marshal]
    or rax, [r11 + MarshalState.marshal_read]
    jnz .mrbs_stream

    mov rsi, rdi               ; rsi = n
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_pos]
    lea rcx, [rax + rsi]
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rcx, [r11 + MarshalState.marshal_len]
    jg .mrbs_eof

    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.marshal_buf]
    lea rax, [rcx + rax]       ; rax = &buf[pos]
    mov r11, [gs:ThreadState.ts_marshal]
    add [r11 + MarshalState.marshal_pos], rsi

    leave
    ret
.mrbs_stream:
    test rdi, rdi
    jz .mrbs_empty
    js .mrbs_eof
    mov [rbp - MR_TMP], rdi
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rdi, [r11 + MarshalState.marshal_tmpcap]
    jbe .mrbs_have_buf
    call mem_fits
    ERR_NULL .mrbs_sfail
    mov rsi, rdi
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.marshal_tmpbuf]
    call ap_realloc
    test rax, rax
    jz .mrbs_sfail
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_tmpbuf], rax
    mov rcx, [rbp - MR_TMP]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_tmpcap], rcx
.mrbs_have_buf:
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.marshal_tmpbuf]
    mov rsi, [rbp - MR_TMP]
    call marshal_stream_fill
    test eax, eax
    jz .mrbs_sfail
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_tmpbuf]
    leave
    ret
.mrbs_empty:
    lea rax, [rel marshal_empty_buf]
    leave
    ret
.mrbs_sfail:
    xor eax, eax
    leave
    ret
.mrbs_eof:
    mov edi, MARSHAL_ERR_EOF
    call marshal_fail
    xor eax, eax
    leave
    ret
END_FUNC marshal_read_bytes

section .rodata
marshal_empty_buf: db 0
section .text

;; ============================================================================
;; marshal_alloc_state() -> rax = MarshalState*
;; Lazily allocates per-thread MarshalState via libc calloc (freed on thread
;; exit).  Preserves all six argument registers (rdi, rsi, rdx, rcx, r8, r9).
;; ============================================================================
global marshal_alloc_state
DEF_FUNC marshal_alloc_state
    push rdi
    push rsi
    push rdx
    push rcx
    push r8
    push r9
    mov edi, 1
    mov esi, MarshalState_size
    extern calloc
    call calloc
    mov [gs:ThreadState.ts_marshal], rax
    pop r9
    pop r8
    pop rcx
    pop rdx
    pop rsi
    pop rdi
    leave
    ret
END_FUNC marshal_alloc_state

;; ============================================================================
;; marshal_init_refs() -> nothing - Initialize the reference list
;; ============================================================================
DEF_FUNC_LOCAL marshal_init_refs
    ENSURE_MARSHAL

    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_count], 0

    ; Check if already allocated with sufficient capacity
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_ref_cap], 0
    jne .already_allocated

    ; Allocate the initial ref array (one Value per entry)
    mov rdi, MARSHAL_REFS_INIT_CAP * 8
    call ap_malloc
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_refs], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_cap], MARSHAL_REFS_INIT_CAP

.already_allocated:
    leave
    ret
END_FUNC marshal_init_refs

;; ============================================================================
;; marshal_add_ref(rdi=Value) -> nothing - Add Value to reference list
;; ============================================================================
DEF_FUNC_LOCAL marshal_add_ref, 8
    push rbx

    mov rbx, rdi               ; rbx = Value

    ; Check if we need to grow
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_count]
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rax, [r11 + MarshalState.marshal_ref_cap]
    jl .store

    ; Grow: double the capacity
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.marshal_refs]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_cap]
    shl rax, 1                 ; new_cap = old_cap * 2
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_cap], rax
    mov rsi, rax
    shl rsi, 3                 ; new_cap * 8
    call ap_realloc
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_refs], rax

.store:
    ; The refs array takes ownership — INCREF and store
    INCREF_V rbx, rcx
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_count]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.marshal_refs]
    mov [rcx + rax*8], rbx
    inc rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_count], rax

    pop rbx
    leave
    ret
END_FUNC marshal_add_ref

;; ============================================================================
;; marshal_cleanup_refs() -> nothing - DECREF all refs and reset count
;; Called after marshal_read_object completes to release refs array ownership.
;; ============================================================================
DEF_FUNC_LOCAL marshal_cleanup_refs, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    push r12
    push r13
    ENSURE_MARSHAL

    mov r11, [gs:ThreadState.ts_marshal]
    mov r13, [r11 + MarshalState.marshal_ref_count]
    test r13, r13
    jz .cleanup_done

    mov r11, [gs:ThreadState.ts_marshal]
    mov rbx, [r11 + MarshalState.marshal_refs]
    xor r12d, r12d             ; index
.cleanup_loop:
    cmp r12, r13
    jge .cleanup_done
    mov rdi, [rbx + r12*8]
    DECREF_V rdi, rsi
    inc r12
    jmp .cleanup_loop
.cleanup_done:
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_count], 0
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC marshal_cleanup_refs

;; ============================================================================
;; marshal_count_ok(rdi = a container's element count) -> rax = how many to
;;   make room for and read, or 0 with a refusal recorded
;;
;; Every object in the stream is at least one byte, so reading one more than
;; there are bytes left is bound to fail, and says how: room for a count of
;; 0x7fffffff is never asked for.
;; ============================================================================
DEF_FUNC_LOCAL marshal_count_ok
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_readinto]
    or rax, [r11 + MarshalState.marshal_read]
    jnz .mco_stream
    mov rax, [r11 + MarshalState.marshal_len]
    sub rax, [r11 + MarshalState.marshal_pos]
    inc rax
    cmp rdi, rax
    cmovb rax, rdi
    leave
    ret
.mco_stream:
    call mem_fits_values
    ERR_NULL .mco_nomem
    mov rax, rdi
    leave
    ret
.mco_nomem:
    call marshal_note_exc
    xor eax, eax
    leave
    ret
END_FUNC marshal_count_ok

;; marshal_read_size(edi = MARSHAL_ERR_* for one out of range) -> rax = a size,
;;   or 0 with a refusal recorded
MRS_ERR   equ 8
MRS_FRAME equ 16                ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL marshal_read_size, MRS_FRAME
    mov [rbp - MRS_ERR], rdi
    call marshal_read_long
    mov eax, eax
    test eax, eax
    jns .out
    mov rdi, [rbp - MRS_ERR]
    call marshal_fail           ; rax = 0
.out:
    leave
    ret
END_FUNC marshal_read_size

;; ============================================================================
;; marshal_text(rdi = bytes, rsi = how many, ebx = their type code)
;;   -> rax = the str, owned, interned where the code says so
;; Fails: 0, with a refusal recorded
;;
;; What calls itself ASCII is one byte to a character, which only a stream
;; that marshal did not write can tell from UTF-8.
;; ============================================================================
MTX_DATA  equ 8
MTX_LEN   equ 16
MTX_AT    equ 24
MTX_BUF   equ 32                ; a UTF-8 copy, or 0
MTX_FRAME equ 32                ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL marshal_text, MTX_FRAME
    mov [rbp - MTX_DATA], rdi
    mov [rbp - MTX_LEN], rsi
    mov qword [rbp - MTX_AT], 0
    mov qword [rbp - MTX_BUF], 0
.check:
    mov rdi, [rbp - MTX_DATA]
    add rdi, [rbp - MTX_AT]
    mov rsi, [rbp - MTX_LEN]
    sub rsi, [rbp - MTX_AT]
    call bytes_utf8_check
    cmp ebx, MARSHAL_TYPE_UNICODE
    je .utf8
    cmp ebx, MARSHAL_TYPE_INTERNED
    jne .latin1
.utf8:
    cmp rax, -1
    je .make
    ; A surrogate is a str's own business.
    add rax, [rbp - MTX_AT]
    mov rdi, [rbp - MTX_DATA]
    lea rcx, [rax + 3]
    cmp rcx, [rbp - MTX_LEN]
    ja .undecodable
    cmp byte [rdi + rax], 0xed
    jne .undecodable
    mov dl, [rdi + rax + 1]
    and dl, 0xe0
    cmp dl, 0xa0
    jne .undecodable
    mov dl, [rdi + rax + 2]
    and dl, 0xc0
    cmp dl, 0x80
    jne .undecodable
    mov [rbp - MTX_AT], rcx
    jmp .check
.undecodable:
    mov rsi, [rbp - MTX_LEN]
    CSTRING rdx, "surrogatepass"
    call ul_text                ; err: it raises for what got here
    jmp .raised

.latin1:
    mov rdi, [rbp - MTX_DATA]
    mov rsi, [rbp - MTX_LEN]
    xor eax, eax
    xor edx, edx                ; whether one is past 0x7f
    jmp .scan_next
.scan:
    or dl, [rdi + rax]
    inc rax
.scan_next:
    cmp rax, rsi
    jb .scan
    test dl, 0x80
    jz .make
    lea rdi, [rsi*2]
    call ap_malloc
    mov [rbp - MTX_BUF], rax
    mov rsi, [rbp - MTX_DATA]
    mov rdx, [rbp - MTX_LEN]
    add rdx, rsi
    mov rdi, rax
.widen:
    movzx eax, byte [rsi]
    inc rsi
    test al, al
    jns .narrow
    mov ecx, eax
    shr ecx, 6
    or ecx, 0xc0
    mov [rdi], cl
    inc rdi
    and eax, 0x3f
    or eax, 0x80
.narrow:
    mov [rdi], al
    inc rdi
    cmp rsi, rdx
    jb .widen
    mov rax, [rbp - MTX_BUF]
    mov [rbp - MTX_DATA], rax
    sub rdi, rax
    mov [rbp - MTX_LEN], rdi

.make:
    ; Taking CPython's word for what it interned makes two modules' `self` and
    ; `append` one object, which is what the LOAD_ATTR cache guard compares.
    mov rdi, [rbp - MTX_DATA]
    mov rsi, [rbp - MTX_LEN]
    cmp ebx, MARSHAL_TYPE_INTERNED
    je .intern
    cmp ebx, MARSHAL_TYPE_ASCII_INTERNED
    je .intern
    cmp ebx, MARSHAL_TYPE_SHORT_ASCII_INTERNED
    je .intern
    call str_new_heap           ; always heap: co_names readers expect that
    jmp .made
.intern:
    call str_intern_bytes
.made:
    mov [rbp - MTX_AT], rax
    mov rdi, [rbp - MTX_BUF]
    test rdi, rdi
    jz .no_copy
    call ap_free
.no_copy:
    mov rax, [rbp - MTX_AT]
    leave
    ret
.raised:
    call marshal_note_exc
    xor eax, eax
    leave
    ret
END_FUNC marshal_text

;; ============================================================================
;; marshal_read_float_text() -> rax = 1, xmm0 = a float written in decimal,
;;   after a byte that says how long
;; Fails: 0, with a refusal recorded
;; ============================================================================
MFT_END   equ 8
MFT_LEN   equ 16
MFT_BUF   equ 272               ; 255 bytes and a NUL
MFT_FRAME equ 272               ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL marshal_read_float_text, MFT_FRAME
    call marshal_read_byte
    movzx eax, al
    mov [rbp - MFT_LEN], rax
    mov rdi, rax
    call marshal_read_bytes
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .fail
    ERR_NULL .fail
    lea rdi, [rbp - MFT_BUF]
    mov rsi, rax
    mov rdx, [rbp - MFT_LEN]
    mov byte [rdi + rdx], 0
    call ap_memcpy
    movzx eax, byte [rbp - MFT_BUF]
    cmp eax, ' '
    je .bad
    lea ecx, [rax - 9]
    cmp ecx, 13 - 9             ; the other spaces, which strtod skips
    jbe .bad
    lea rdi, [rbp - MFT_BUF]
    lea rsi, [rbp - MFT_END]
    call strtod_strict
    mov rcx, [rbp - MFT_END]
    lea rdx, [rbp - MFT_BUF]
    cmp rcx, rdx
    je .bad
    cmp byte [rcx], 0
    jne .bad
    mov eax, 1
    leave
    ret
.bad:
    mov byte [rbp - MFT_BUF + 200], 0   ; as much as CPython shows
    lea rdi, [rbp - MFT_BUF]
    call ap_strlen
    lea rdi, [rbp - MFT_BUF]
    mov rsi, rax
    CSTRING rdx, "replace"
    call ul_text
    ERR_NULL .raised
    mov [rbp - MFT_LEN], rax
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "could not convert string to float: '%S'"
    mov rdx, rax
    call exc_format
    mov rdi, [rbp - MFT_LEN]
    call obj_decref
.raised:
    call marshal_note_exc
.fail:
    xor eax, eax
    leave
    ret
END_FUNC marshal_read_float_text

;; marshal_is_exact(rdi = a Value, rsi = a type) -> eax = 1 if it is one, else 0
;; ABI: leaf
DEF_FUNC_BARE_LOCAL marshal_is_exact
    V_TEST_PTR rdi, rax
    ja .no
    cmp [rdi + PyObject.ob_type], rsi
    jne .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC marshal_is_exact

;; marshal_is_names(rdi = a tuple) -> eax = 1 if it has nothing but str, else 0
DEF_FUNC_LOCAL marshal_is_names, 8      ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, [rdi + PyTupleObject.ob_item]
    mov r12, [rdi + PyTupleObject.ob_size]
    xor r13d, r13d
.next:
    cmp r13, r12
    jae .yes
    mov rdi, [rbx + r13*8]
    lea rsi, [rel str_type]
    call marshal_is_exact
    test eax, eax
    jz .out
    inc r13
    jmp .next
.yes:
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC marshal_is_names

;; ============================================================================
;; marshal_note_exc() -> nothing
;; A container arm's insert failed (an unhashable key or element, or no
;; memory) and left a Python exception pending.  Record MARSHAL_ERR_EXC unless
;; an earlier refusal is already recorded, so the loops stop reading and the
;; caller hands back that exception instead of the object.
;; Touches only r11 and the flags.
;; ============================================================================
DEF_FUNC_BARE_LOCAL marshal_note_exc
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .mne_done
    mov qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_EXC
.mne_done:
    ret
END_FUNC marshal_note_exc

;; ============================================================================
;; marshal_read_object() -> rax = Value
;; Main marshal deserialization dispatcher.
;;
;; Register convention within this function and its handlers:
;; rbx = type code (without FLAG_REF)
;; r12 = FLAG_REF indicator (0 or 1)
;; Both are callee-saved and pushed in the prologue.
;; ============================================================================
MRO_TMP   equ 8             ; a temporary held across a call
MRO_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL marshal_read_object, MRO_FRAME
    push rbx
    push r12

    ; A failure already recorded: unwind without reading anything more.  The
    ; handlers below go on calling this for their children, and they have to
    ; get an answer rather than a second refusal.
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne mdo_soft_fail

    ; And the machine stack, which nesting is what spends.  The floor is set
    ; by whichever entry point is reading; zero, meaning nobody set one, is
    ; below every real rsp and so never fires.
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rsp, [r11 + MarshalState.marshal_rsp_floor]
    jb mdo_too_deep

    ; Read type byte.  Nothing was recorded before this read -- the guard
    ; above saw to that -- so if something is now, this read is what stopped,
    ; and CPython words that one case differently.
    call marshal_read_byte
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_BYTE
    je mdo_eof_at_object
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne mdo_soft_fail
    movzx eax, al
    mov ebx, eax               ; ebx = full type byte

    ; Check FLAG_REF
    xor r12d, r12d             ; r12 = 0 means no FLAG_REF
    test ebx, MARSHAL_FLAG_REF
    jz .no_flag_ref
    mov r12d, 1                ; r12 = 1 means FLAG_REF set
    and ebx, ~MARSHAL_FLAG_REF ; strip the flag bit
.no_flag_ref:

    ; Dispatch on type code (ebx = type without FLAG_REF)
    cmp ebx, MARSHAL_TYPE_NONE
    je mdo_none
    cmp ebx, MARSHAL_TYPE_TRUE
    je mdo_true
    cmp ebx, MARSHAL_TYPE_FALSE
    je mdo_false
    cmp ebx, MARSHAL_TYPE_INT
    je mdo_int
    cmp ebx, MARSHAL_TYPE_INT64
    je mdo_int64
    cmp ebx, MARSHAL_TYPE_LONG
    je mdo_long
    cmp ebx, MARSHAL_TYPE_BINARY_FLOAT
    je mdo_binary_float
    cmp ebx, MARSHAL_TYPE_BINARY_COMPLEX
    je mdo_binary_complex
    cmp ebx, MARSHAL_TYPE_FLOAT
    je mdo_float_text
    cmp ebx, MARSHAL_TYPE_COMPLEX
    je mdo_complex_text
    cmp ebx, MARSHAL_TYPE_SHORT_ASCII
    je mdo_short_ascii
    cmp ebx, MARSHAL_TYPE_SHORT_ASCII_INTERNED
    je mdo_short_ascii
    cmp ebx, MARSHAL_TYPE_ASCII
    je mdo_ascii
    cmp ebx, MARSHAL_TYPE_ASCII_INTERNED
    je mdo_ascii
    cmp ebx, MARSHAL_TYPE_UNICODE
    je mdo_unicode
    cmp ebx, MARSHAL_TYPE_STRING
    je mdo_bytes
    ; TYPE_INTERNED is a *str* that happened to be interned when it was
    ; written, not a byte string -- CPython's reader falls it through to
    ; TYPE_UNICODE.  It was decoded as bytes here, so every non-ASCII
    ; identifier came out of a .pyc as bytes.  Which strings are interned
    ; varies between CPython patch releases, so the same source could work
    ; on one machine and not another.
    cmp ebx, MARSHAL_TYPE_INTERNED
    je mdo_unicode
    cmp ebx, MARSHAL_TYPE_SMALL_TUPLE
    je mdo_small_tuple
    cmp ebx, MARSHAL_TYPE_TUPLE
    je mdo_tuple
    cmp ebx, MARSHAL_TYPE_REF
    je mdo_ref
    cmp ebx, MARSHAL_TYPE_CODE
    je mdo_code
    cmp ebx, MARSHAL_TYPE_STOPITER
    je mdo_stopiter
    cmp ebx, MARSHAL_TYPE_ELLIPSIS
    je mdo_ellipsis
    cmp ebx, MARSHAL_TYPE_NULL
    je mdo_null
    cmp ebx, MARSHAL_TYPE_FROZENSET
    je mdo_frozenset
    cmp ebx, MARSHAL_TYPE_SET
    je mdo_set
    cmp ebx, MARSHAL_TYPE_LIST
    je mdo_list
    cmp ebx, MARSHAL_TYPE_DICT
    je mdo_dict

    mov edi, MARSHAL_ERR_TYPE
    call marshal_fail

;--------------------------------------------------------------------------
; mfinish: common epilogue for marshal_read_object
; rax = the result Value, r12 = FLAG_REF flag
;--------------------------------------------------------------------------
; The way out for a refusal that has already been recorded: no result, and
; nothing of this object's to release, because nothing of it was built.
mdo_soft_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

mdo_eof_at_object:
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_OBJ
    jmp mdo_soft_fail

mdo_too_deep:
    mov edi, MARSHAL_ERR_DEEP
    call marshal_fail
    jmp mdo_soft_fail

mfinish:
    ; If FLAG_REF was set, add to reference list
    test r12d, r12d
    jz mdo_have_ref
    push rax                   ; save Value
    sub rsp, 8                 ; 16-align rsp before call
    mov rdi, rax               ; Value
    call marshal_add_ref
    add rsp, 8
    pop rax
mdo_have_ref:                   ; an object that is in the ref array already
    pop r12
    pop rbx
    leave
    ret

;--------------------------------------------------------------------------
; TYPE_NONE handler
;--------------------------------------------------------------------------
mdo_none:
    LOAD_NONE rax
    jmp mfinish

mdo_stopiter:
    extern exc_StopIteration_type
    lea rax, [rel exc_StopIteration_type]
    INCREF rax
    jmp mfinish

;--------------------------------------------------------------------------
; TYPE_ELLIPSIS handler
;--------------------------------------------------------------------------
mdo_ellipsis:
    extern ellipsis_singleton
    lea rax, [rel ellipsis_singleton]
    INCREF rax
    jmp mfinish

;--------------------------------------------------------------------------
; TYPE_TRUE handler
;--------------------------------------------------------------------------
mdo_true:
    lea rax, [rel bool_true]
    jmp mfinish

;--------------------------------------------------------------------------
; TYPE_FALSE handler
;--------------------------------------------------------------------------
mdo_false:
    lea rax, [rel bool_false]
    jmp mfinish

;--------------------------------------------------------------------------
; TYPE_NULL handler - return NULL pointer
;--------------------------------------------------------------------------
mdo_null:
    xor eax, eax
    jmp mfinish

;--------------------------------------------------------------------------
; TYPE_INT handler: read 4-byte signed int, create int object
;--------------------------------------------------------------------------
mdo_int:
    call marshal_read_long
    movsx rdi, eax             ; sign-extend to 64-bit
    call val_from_i64
    jmp mfinish

;--------------------------------------------------------------------------
; TYPE_INT64 handler: read 8-byte signed int, create int object
;--------------------------------------------------------------------------
mdo_int64:
    call marshal_read_long64
    mov rdi, rax
    call val_from_i64
    jmp mfinish

;--------------------------------------------------------------------------
; TYPE_LONG: a signed count, then that many 15-bit digits in two bytes each,
; the least significant first.  The sign of the count is the number's.
;--------------------------------------------------------------------------
mdo_long:
    push r13
    push r14
    push r15
    sub rsp, 8
    call marshal_read_long
    movsxd r13, eax
    mov edi, MARSHAL_ERR_LONG
    cmp eax, 0x80000000
    je .long_bad
    mov r14, r13
    neg r14
    cmovs r14, r13              ; how many digits
    ; The ones that are there are looked at before their number is.
    mov rdi, r14
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_readinto]
    or rax, [r11 + MarshalState.marshal_read]
    jnz .long_read
    mov rax, [r11 + MarshalState.marshal_len]
    sub rax, [r11 + MarshalState.marshal_pos]
    shr rax, 1
    cmp rdi, rax
    cmova rdi, rax
.long_read:
    mov [rsp], rdi
    add rdi, rdi
    call marshal_read_bytes
    test rax, rax
    jz .long_fail
    mov r15, rax
    mov rcx, [rsp]
    xor edx, edx
    xor eax, eax                ; the last digit
    jmp .long_next
.long_look:
    movzx eax, word [r15 + rdx*2]
    test eax, 0x8000
    jnz .long_bad_digit
    inc rdx
.long_next:
    cmp rdx, rcx
    jb .long_look
    mov edi, MARSHAL_ERR_EOF
    cmp rcx, r14
    jb .long_bad
    test r14, r14
    jz .long_small              ; no digits: zero
    mov edi, MARSHAL_ERR_NORM
    test eax, eax
    jz .long_bad

    cmp r14, 4                  ; sixty bits
    ja .long_gmp
.long_small:
    xor edi, edi
.long_digit:
    dec r14
    js .long_have
    movzx eax, word [r15 + r14*2]
    shl rdi, 15
    or rdi, rax
    jmp .long_digit
.long_have:
    mov rax, rdi
    neg rax
    test r13, r13
    cmovs rdi, rax
    call val_from_i64
    jmp .long_done

.long_gmp:
    mov edi, PyIntObject_size
    call ap_malloc
    mov rbx, rax                ; the type code has been used
    INIT_OBJ_RC rbx
    lea rax, [rel int_type]
    mov [rbx + PyObject.ob_type], rax
    lea rdi, [rbx + PyIntObject.mpz]
    call __gmpz_init wrt ..plt
    lea rdi, [rbx + PyIntObject.mpz]
    mov rsi, r14
    mov rdx, -1                 ; the least significant first
    mov ecx, 2                  ; bytes to a digit
    mov r8, -1                  ; and the low one first
    mov r9d, 1                  ; the top bit of each is not part of it
    push r15
    push r15
    call __gmpz_import wrt ..plt
    add rsp, 16
    test r13, r13
    jns .long_shrink
    neg dword [rbx + PyIntObject.mpz + 4]       ; _mp_size has the sign
.long_shrink:
    mov rdi, rbx
    call int_shrink             ; an immediate or an inline int
.long_done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp mfinish
.long_bad_digit:
    mov edi, MARSHAL_ERR_DIGIT
.long_bad:
    call marshal_fail
.long_fail:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp mdo_soft_fail

;--------------------------------------------------------------------------
; TYPE_BINARY_FLOAT handler: read 8 bytes as double
;--------------------------------------------------------------------------
mdo_binary_float:
    call marshal_read_long64   ; rax = 8 bytes (IEEE 754 double bits)
    movq xmm0, rax            ; move int64 bits to xmm0 as double
    call float_from_f64
    jmp mfinish

;--------------------------------------------------------------------------
; TYPE_BINARY_COMPLEX handler: two IEEE 754 doubles, real then imaginary.
;
; No r_ref_reserve/r_ref_insert dance.  That protocol exists for containers,
; which can hold a reference back to themselves, so their ref slot has to be
; claimed before their children are read.  A complex has no children -- nothing
; recurses into marshal_read_object between the type byte and the value -- so
; mfinish handling FLAG_REF afterwards is correct, exactly as for a float.
;--------------------------------------------------------------------------
mdo_binary_complex:
    call marshal_read_long64   ; real part, raw bits
    mov [rbp - MRO_TMP], rax
    call marshal_read_long64   ; imaginary part
    movq xmm1, rax
    mov rax, [rbp - MRO_TMP]
    movq xmm0, rax
    call complex_from_doubles
    jmp mfinish                ; a complex is a heap object; the pointer is its own Value

;--------------------------------------------------------------------------
; TYPE_FLOAT and TYPE_COMPLEX, as versions 0 and 1 wrote them: in decimal
;--------------------------------------------------------------------------
mdo_float_text:
    call marshal_read_float_text
    ERR_NULL mdo_soft_fail
    call float_from_f64
    jmp mfinish

mdo_complex_text:
    call marshal_read_float_text
    ERR_NULL mdo_soft_fail
    movsd [rbp - MRO_TMP], xmm0
    call marshal_read_float_text
    ERR_NULL mdo_soft_fail
    movapd xmm1, xmm0
    movsd xmm0, [rbp - MRO_TMP]
    call complex_from_doubles
    jmp mfinish

;--------------------------------------------------------------------------
; The strings: a length of one byte or four, then the text.  ebx says how it
; is encoded and whether it was interned.
;--------------------------------------------------------------------------
mdo_short_ascii:
    call marshal_read_byte
    movzx eax, al
    jmp mdo_text
mdo_ascii:
mdo_unicode:
    mov edi, MARSHAL_ERR_STR
    call marshal_read_size
mdo_text:
    mov [rbp - MRO_TMP], rax
    mov rdi, rax
    call marshal_read_bytes
    test rax, rax
    jz mdo_soft_fail
    mov rdi, rax
    mov rsi, [rbp - MRO_TMP]
    call marshal_text
    ERR_NULL mdo_soft_fail
    jmp mfinish

mdo_bytes:
    mov edi, MARSHAL_ERR_BYTES
    call marshal_read_size
    mov [rbp - MRO_TMP], rax
    mov rdi, rax
    call marshal_read_bytes
    test rax, rax
    jz mdo_soft_fail
    mov rdi, rax
    mov rsi, [rbp - MRO_TMP]
    call bytes_from_data
    jmp mfinish

;--------------------------------------------------------------------------
; The tuples, whose count is one byte or four.
;
; An element can be a reference to the tuple itself, by way of a list in it,
; so the tuple is in the ref array before its elements are read; what looks
; at one that is not finished finds None where there is nothing yet.
;--------------------------------------------------------------------------
mdo_small_tuple:
    call marshal_read_byte
    movzx eax, al
    jmp mdo_tuple_items
mdo_tuple:
    mov edi, MARSHAL_ERR_TUPLE
    call marshal_read_size
mdo_tuple_items:
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rdi, rax
    call marshal_count_ok
    mov r13, rax
    mov rdi, rax
    call tuple_new
    mov r14, rax
    mov rdi, [r14 + PyTupleObject.ob_item]
    LOAD_NONE rax
    mov rcx, r13
    rep stosq
    test r12d, r12d
    jz .tuple_start
    mov rdi, r14
    call marshal_add_ref
.tuple_start:
    xor r15d, r15d
.tuple_next:
    cmp r15, r13
    jae .tuple_done
    call marshal_read_object
    test rax, rax
    jz .tuple_null
    mov rcx, [r14 + PyTupleObject.ob_item]
    mov [rcx + r15*8], rax
    inc r15
    ; What was refused can come back as something.
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    je .tuple_next
    jmp .tuple_done
.tuple_null:
    mov edi, MARSHAL_ERR_NTUP   ; unless a refusal is why
    call marshal_fail
.tuple_done:
    mov rax, r14
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp mdo_have_ref

;--------------------------------------------------------------------------
; TYPE_REF handler: read 4-byte index, return refs[index]
;--------------------------------------------------------------------------
mdo_ref:
    call marshal_read_long     ; eax = index
    mov edi, eax               ; zero-extend to rdi (index is unsigned)
    ; Bounds check
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rdi, [r11 + MarshalState.marshal_ref_count]
    jae mdo_ref_oob
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.marshal_refs]
    mov rax, [rcx + rdi*8]
    test rax, rax
    jz mdo_ref_oob              ; a frozenset or a code object still being read
    INCREF_V rax, rdx
    jmp mdo_have_ref            ; FLAG_REF means nothing here

mdo_ref_oob:
    mov edi, MARSHAL_ERR_REF
    call marshal_fail
    jmp mdo_soft_fail

;--------------------------------------------------------------------------
; TYPE_CODE handler: read all code object fields
;
; This handler manages its own FLAG_REF handling: if FLAG_REF was set,
; it adds a NULL placeholder to the ref list before reading sub-objects
; (to handle self-referential structures), then fixes it up at the end.
; It returns directly rather than going through mfinish.
;
; Python 3.12 marshal order for code objects:
;   5 x long: argcount, posonlyargcount, kwonlyargcount, stacksize, flags
;   10 x object: co_code, co_consts, co_names, co_localsplusnames,
;                co_localspluskinds, co_filename, co_name, co_qualname,
;                co_linetable, co_exceptiontable
;   1 x long: co_firstlineno (between co_qualname and co_linetable)
;
; Stack frame layout (relative to rsp after sub rsp, 136):
;   [rsp +  0] co_argcount (4 bytes)
;   [rsp +  4] co_kwonlyargcount (4 bytes)
;   [rsp +  8] co_stacksize (4 bytes)
;   [rsp + 12] co_flags (4 bytes)
;   [rsp + 16] co_code_obj ptr (8 bytes)
;   [rsp + 24] co_consts ptr (8 bytes)
;   [rsp + 32] co_names ptr (8 bytes)
;   [rsp + 40] co_localsplusnames ptr (8 bytes)
;   [rsp + 48] co_localspluskinds ptr (8 bytes)
;   [rsp + 56] co_filename ptr (8 bytes)
;   [rsp + 64] co_name ptr (8 bytes)
;   [rsp + 72] co_qualname ptr (8 bytes)
;   [rsp + 80] co_lnotab ptr (8 bytes)
;   [rsp + 88] co_exceptiontable ptr (8 bytes)
;   [rsp + 96] saved FLAG_REF (8 bytes)
;   [rsp +104] ref index placeholder (8 bytes, used only if FLAG_REF)
;   [rsp +112] co_posonlyargcount (4 bytes)
;   [rsp +116] co_firstlineno (4 bytes)
;   [rsp +120] the failure path's cursor over the ten object slots
; Total: 128 bytes needed, using 136 so rsp is 16-aligned at the arm's calls.
;--------------------------------------------------------------------------
mdo_code:
    push r13                   ; r13 = code object pointer (after alloc)
    push r14                   ; r14 = bytecode length
    push r15                   ; r15 = scratch
    ; 136 bytes (not 120): with three pushes this keeps rsp 16-byte aligned
    ; across gc_alloc, ap_memcpy, and nested marshal_read_object calls.
    sub rsp, 136               ; local storage

    ; The ten object slots, before anything can leave the arm early: the
    ; failure path releases every one that is set, and an unread slot holds
    ; whatever the last call left on the stack.
    xor eax, eax
    mov [rsp + 16], rax
    mov [rsp + 24], rax
    mov [rsp + 32], rax
    mov [rsp + 40], rax
    mov [rsp + 48], rax
    mov [rsp + 56], rax
    mov [rsp + 64], rax
    mov [rsp + 72], rax
    mov [rsp + 80], rax
    mov [rsp + 88], rax

    ; Save FLAG_REF (r12) in our local frame
    mov [rsp + 96], r12

    ; If FLAG_REF was set, add a NULL placeholder to the ref list
    test r12d, r12d
    jz .code_no_placeholder
    xor edi, edi               ; NULL placeholder
    call marshal_add_ref
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_count]
    dec rax
    mov [rsp + 104], rax       ; save ref index
.code_no_placeholder:

    ; Read fields in marshal order
    call marshal_read_long     ; co_argcount
    mov [rsp + 0], eax

    call marshal_read_long     ; co_posonlyargcount
    mov [rsp + 112], eax       ; save for later

    call marshal_read_long     ; co_kwonlyargcount
    mov [rsp + 4], eax

    call marshal_read_long     ; co_stacksize
    mov [rsp + 8], eax

    call marshal_read_long     ; co_flags
    mov [rsp + 12], eax

%macro READ_FIELD 1
    call marshal_read_object
    test rax, rax
    jz .code_null
    mov [rsp + %1], rax
%endmacro
    READ_FIELD 16               ; co_code
    READ_FIELD 24               ; co_consts
    READ_FIELD 32               ; co_names
    READ_FIELD 40               ; co_localsplusnames
    READ_FIELD 48               ; co_localspluskinds
    READ_FIELD 56               ; co_filename
    READ_FIELD 64               ; co_name
    READ_FIELD 72               ; co_qualname
    call marshal_read_long      ; co_firstlineno
    mov [rsp + 116], eax
    READ_FIELD 80               ; co_linetable
    READ_FIELD 88               ; co_exceptiontable
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .code_soft_fail

    ; A .pyc is a file, and often not one the program running it wrote.  The
    ; interpreter reads these without asking what they are.
%macro CHECK_FIELD 2
    mov rdi, [rsp + %1]
    lea rsi, [rel %2]
    call marshal_is_exact
    test eax, eax
    jz .code_bad_field
%endmacro
    CHECK_FIELD 16, bytes_type
    CHECK_FIELD 24, tuple_type  ; whose items can be anything
    CHECK_FIELD 32, tuple_type
    CHECK_FIELD 40, tuple_type
    CHECK_FIELD 48, bytes_type
    CHECK_FIELD 56, str_type
    CHECK_FIELD 64, str_type
    CHECK_FIELD 72, str_type
    CHECK_FIELD 80, bytes_type
    CHECK_FIELD 88, bytes_type
    mov eax, [rsp + 0]          ; co_argcount
    cmp eax, [rsp + 112]        ; co_posonlyargcount
    jl .code_bad_field
    mov eax, [rsp + 112]
    or eax, [rsp + 4]           ; co_kwonlyargcount
    or eax, [rsp + 8]           ; co_stacksize
    or eax, [rsp + 12]          ; co_flags
    js .code_bad_field
    mov rax, [rsp + 40]
    mov rax, [rax + PyTupleObject.ob_size]
    mov rcx, [rsp + 48]
    cmp rax, [rcx + PyBytesObject.ob_size]
    jne .code_bad_field
    mov edi, MARSHAL_ERR_ODD
    mov rax, [rsp + 16]
    test byte [rax + PyBytesObject.ob_size], 1
    jnz .code_refuse

    ; co_varnames has to have the arguments in it.
    xor eax, eax
    xor edx, edx
    mov r8, [rcx + PyBytesObject.ob_size]
    jmp .code_kinds_next
.code_kinds:
    test byte [rcx + PyBytesObject.data + rdx], CO_FAST_LOCAL
    setnz r9b
    movzx r9d, r9b
    add rax, r9
    inc rdx
.code_kinds_next:
    cmp rdx, r8
    jb .code_kinds
    mov ecx, [rsp + 0]
    sub rax, rcx
    mov ecx, [rsp + 4]
    sub rax, rcx
    mov ecx, [rsp + 12]
    shr ecx, 2                  ; CO_VARARGS, 4
    and ecx, 1
    sub rax, rcx
    mov ecx, [rsp + 12]
    shr ecx, 3                  ; CO_VARKEYWORDS, 8
    and ecx, 1
    sub rax, rcx
    mov edi, MARSHAL_ERR_VARS
    js .code_refuse
    mov rdi, [rsp + 32]
    call marshal_is_names
    test eax, eax
    jz .code_bad_names
    mov rdi, [rsp + 40]
    call marshal_is_names
    test eax, eax
    jz .code_bad_names

    ; And the two counts the frame allocator multiplies out.  frame_new adds
    ; them in 32 bits, so a pair near 2^31 wrapped to a small total and the
    ; frame was allocated far too short; the value stack then ran off the end
    ; of it.  A code object with more than a million slots is not one a
    ; compiler produced.
    mov eax, [rsp + 8]          ; co_stacksize
    cmp eax, MARSHAL_MAX_SLOTS
    ja .code_bad_slots

    ; Compute bytecode length from the co_code bytes object
    mov rax, [rsp + 16]        ; co_code bytes object
    test rax, rax
    jz .code_zero_len
    mov r14, [rax + PyBytesObject.ob_size]  ; r14 = bytecode length
    jmp .code_have_len
.code_zero_len:
    xor r14d, r14d
    jmp .code_have_len
.code_bad_slots:
    mov edi, MARSHAL_ERR_SLOTS
    jmp .code_refuse
.code_bad_names:
    mov edi, MARSHAL_ERR_NAMES
    jmp .code_refuse
.code_null:
    mov edi, MARSHAL_ERR_NCODE  ; unless a refusal is why
    jmp .code_refuse
.code_bad_field:
    mov edi, MARSHAL_ERR_FIELD
.code_refuse:
    call marshal_fail
    ; fall through

    ; Give back the fields read so far.  Each is a counted reference of this
    ; arm's own -- marshal_add_ref takes its own where FLAG_REF asked for one
    ; -- so this is the same release the finished code object's fields get,
    ; only without the code object.  The ref placeholder stays NULL, which
    ; marshal_cleanup_refs already skips.
.code_soft_fail:
    mov qword [rsp + 120], 16   ; the cursor, in a spare slot: a push here
.code_free_loop:                ; would put obj_decref 8 bytes out of true
    mov rax, [rsp + 120]
    mov rdi, [rsp + rax]
    test rdi, rdi
    jz .code_free_next
    mov qword [rsp + rax], 0
    DECREF_V rdi, rcx
.code_free_next:
    mov rax, [rsp + 120]
    add rax, 8
    mov [rsp + 120], rax
    cmp rax, 96
    jb .code_free_loop
    xor eax, eax
    add rsp, 136
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.code_have_len:

    ; Allocate PyCodeObject: fixed header + bytecode.
    lea rdi, [r14 + PyCodeObject.co_code]
    call ap_malloc
    mov r13, rax               ; r13 = code object

    ; Fill base header
    INIT_OBJ_RC r13
    lea rax, [rel code_type]
    mov [r13 + PyObject.ob_type], rax

    ; Fill integer fields
    mov eax, [rsp + 0]
    mov [r13 + PyCodeObject.co_argcount], eax

    mov eax, [rsp + 4]
    mov [r13 + PyCodeObject.co_kwonlyargcount], eax

    ; r15d = len(co_localsplusnames), which IS co_nlocalsplus and is used for
    ; it below.
    mov rax, [rsp + 40]        ; co_localsplusnames tuple
    test rax, rax
    jz .code_nlocals_zero
    mov rax, [rax + PyTupleObject.ob_size]  ; ob_size is qword
    mov r15d, eax              ; truncate to 32-bit count
    jmp .code_nlocals_set
.code_nlocals_zero:
    xor r15d, r15d
.code_nlocals_set:

    ; co_nlocals is NOT that: it is the number of CO_FAST_LOCAL slots, which
    ; is len(co_varnames), and CPython guarantees the two agree.  3.12's
    ; marshal does not store the count -- CPython derives it from the kinds
    ; too -- and storing nlocalsplus here reported a function's cells and free
    ; variables as locals.  code_new derives it the same way for our own
    ; compiler's output.
    xor eax, eax
    mov rdx, [rsp + 48]        ; co_localspluskinds bytes
    test rdx, rdx
    jz .code_nlocals_done
    mov rcx, [rdx + PyBytesObject.ob_size]
    xor esi, esi
.code_nlocals_scan:
    cmp rsi, rcx
    jae .code_nlocals_done
    test byte [rdx + PyBytesObject.data + rsi], CO_FAST_LOCAL
    jz .code_nlocals_next
    inc eax
.code_nlocals_next:
    inc rsi
    jmp .code_nlocals_scan
.code_nlocals_done:
    mov [r13 + PyCodeObject.co_nlocals], eax

    mov eax, [rsp + 8]
    mov [r13 + PyCodeObject.co_stacksize], eax

    mov eax, [rsp + 12]
    mov [r13 + PyCodeObject.co_flags], eax

    ; co_nlocalsplus = len(co_localsplusnames)
    ; r15d already has this from above
    mov [r13 + PyCodeObject.co_nlocalsplus], r15d

    ; co_consts is already a Value tuple — store directly
    mov rax, [rsp + 24]        ; co_consts tuple
    mov [r13 + PyCodeObject.co_consts], rax

    mov rax, [rsp + 32]        ; co_names
    mov [r13 + PyCodeObject.co_names], rax

    mov rax, [rsp + 40]        ; co_localsplusnames
    mov [r13 + PyCodeObject.co_localsplusnames], rax

    mov rax, [rsp + 48]        ; co_localspluskinds
    mov [r13 + PyCodeObject.co_localspluskinds], rax

    mov rax, [rsp + 56]        ; co_filename
    mov [r13 + PyCodeObject.co_filename], rax

    mov rax, [rsp + 64]        ; co_name
    mov [r13 + PyCodeObject.co_name], rax

    mov rax, [rsp + 72]        ; co_qualname
    mov [r13 + PyCodeObject.co_qualname], rax

    mov rax, [rsp + 88]        ; co_exceptiontable
    mov [r13 + PyCodeObject.co_exceptiontable], rax

    ; co_linetable and co_firstlineno are kept now: they are what turns a
    ; bytecode offset back into a source line for tracebacks.
    mov rax, [rsp + 80]        ; co_linetable bytes object (reference kept)
    mov [r13 + PyCodeObject.co_linetable], rax
    mov eax, [rsp + 116]
    mov [r13 + PyCodeObject.co_firstlineno], eax
    mov dword [r13 + PyCodeObject.co_quickened], 0
    mov qword [r13 + PyCodeObject.co_monitoring], 0
    mov qword [r13 + PyCodeObject.co_perf], 0

    ; Bytecode length and positional-only arg count
    mov dword [r13 + PyCodeObject.co_code_len], r14d
    mov eax, [rsp + 112]
    mov [r13 + PyCodeObject.co_posonlyargcount], eax

    ; Copy bytecode from co_code bytes object into inline area
    test r14, r14
    jz .code_no_bytecode
    lea rdi, [r13 + PyCodeObject.co_code]
    mov rax, [rsp + 16]        ; co_code bytes object
    lea rsi, [rax + PyBytesObject.data]
    mov rdx, r14
    call ap_memcpy
.code_no_bytecode:

    ; DECREF the co_code bytes object (its data was copied inline).
    ; Safe because marshal_add_ref now INCREFs, so refs array holds its own ref.
    mov rdi, [rsp + 16]        ; co_code bytes object
    test rdi, rdi
    jz .code_skip_decref_code
    call obj_decref
.code_skip_decref_code:

    ; Update ref placeholder if FLAG_REF was set
    mov r12, [rsp + 96]        ; restore FLAG_REF into r12
    test r12d, r12d
    jz .code_no_fixup
    mov rax, [rsp + 104]       ; ref index
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.marshal_refs]
    mov [rcx + rax*8], r13     ; a pointer is its own Value
    mov rdi, r13
    call obj_incref            ; refs array takes ownership of real object
.code_no_fixup:

    mov rax, r13               ; return code object

    add rsp, 136
    pop r15
    pop r14
    pop r13

    ; We handled FLAG_REF ourselves (placeholder + fixup), so skip mfinish.
    ; But r12 is restored and the marshal_read_object prologue pushed rbx, r12.
    ; We still need to pop those and return.
    pop r12
    pop rbx
    leave
    ret

;--------------------------------------------------------------------------
; TYPE_FROZENSET / TYPE_SET handler: 4-byte count, then N objects
; Deserialized as a set object (PyDictObject layout with set_type)
;--------------------------------------------------------------------------
extern set_new
extern set_add

;; A list: the same shape as a tuple, and like a set it has to reserve its
;; ref slot before its elements are read, or a list holding itself would name
;; a slot that is not there yet.
mdo_list:
    push r13
    push r14
    push r15
    sub rsp, 8
    mov edi, MARSHAL_ERR_LIST
    call marshal_read_size
    mov rdi, rax
    call marshal_count_ok
    mov r13, rax
    mov rdi, rax
    extern list_new
    call list_new
    mov r14, rax
    test r12d, r12d
    jz .mlist_start
    mov rdi, rax
    call marshal_add_ref        ; before its elements, as a list can hold itself
.mlist_start:
    xor r15d, r15d
.mlist_loop:
    ; A refusal already recorded means every read below returns nothing and
    ; consumes nothing, so this loop would never reach its end.
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .mlist_done
    cmp r15, r13
    jge .mlist_done
    call marshal_read_object
    test rax, rax
    jz .mlist_null
    push rax
    sub rsp, 8                 ; 16-align rsp across list_append & DECREF_V
    mov rdi, r14
    mov rsi, rax
    extern list_append
    call list_append
    ERR_M1 .mlist_append_failed
.mlist_appended:
    mov rdi, [rsp + 8]
    DECREF_V rdi, rsi          ; list_append took its own reference
    add rsp, 16
    inc r15
    jmp .mlist_loop
.mlist_append_failed:
    call marshal_note_exc
    jmp .mlist_appended

.mlist_null:
    mov edi, MARSHAL_ERR_NLIST  ; unless a refusal is why
    call marshal_fail
.mlist_done:
    mov rax, r14
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp mdo_have_ref

;; A dict: key/value pairs until a NULL type byte, which is how the format
;; ends one -- there is no count.
mdo_dict:
    push r13
    push r14
    push r15
    sub rsp, 8
    extern dict_new
    call dict_new
    mov r14, rax
    test r12d, r12d
    jz .mdict_loop
    mov rdi, rax
    call marshal_add_ref        ; before its items, as a dict can hold itself
.mdict_loop:
    ; A refusal already recorded means every read below returns nothing and
    ; consumes nothing, so this loop would never reach its end.
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .mdict_done
    ; A NULL type byte ends the dict; marshal_read_object returns 0 for it
    ; (and on any EOF/error), which works for both buffer and stream readers.
    push r13
    push r14
    call marshal_read_object
    test rax, rax
    jz .mdict_pair_end
    mov r15, rax               ; the key
    call marshal_read_object
    test rax, rax
    jz .mdict_pair_drop_key
    mov r13, rax               ; the value
    mov rdi, [rsp]             ; the dict
    mov rsi, r15
    mov rdx, r13
    extern dict_set
    call dict_set
    ERR_M1 .mdict_set_failed
.mdict_stored:
    mov rdi, r15
    DECREF_V rdi, rcx          ; dict_set took its own references
    mov rdi, r13
    DECREF_V rdi, rcx
    pop r14
    pop r13
    jmp .mdict_loop
.mdict_set_failed:
    call marshal_note_exc
    jmp .mdict_stored
.mdict_pair_drop_key:
    mov rdi, r15
    DECREF_V rdi, rcx
.mdict_pair_end:
    pop r14
    pop r13

.mdict_done:
    mov rax, r14
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp mdo_have_ref

;; The sets.  A set can be referred to from inside itself; a frozenset cannot,
;; as CPython has it, so its place in the ref array is empty until it is done.
mdo_set:
mdo_frozenset:
    push r13
    push r14
    push r15
    sub rsp, 8                  ; [rsp] = a frozenset's place
    mov edi, MARSHAL_ERR_SET
    call marshal_read_size
    mov rdi, rax
    call marshal_count_ok
    mov r13, rax
    call set_new
    mov r14, rax
    test r12d, r12d
    jz .set_start
    xor edi, edi
    cmp ebx, MARSHAL_TYPE_SET
    cmove rdi, rax
    call marshal_add_ref
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_count]
    dec rax
    mov [rsp], rax
.set_start:
    xor r15d, r15d
.set_next:
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    jne .set_done
    cmp r15, r13
    jae .set_done
    call marshal_read_object
    test rax, rax
    jz .set_null
    mov [rbp - MRO_TMP], rax
    mov rdi, r14
    mov rsi, rax
    call set_add                ; with a reference of its own
    ERR_M1 .set_add_failed
.set_added:
    mov rdi, [rbp - MRO_TMP]
    DECREF_V rdi, rsi
    inc r15
    jmp .set_next
.set_add_failed:
    call marshal_note_exc
    jmp .set_added
.set_null:
    mov edi, MARSHAL_ERR_NSET   ; unless a refusal is why
    call marshal_fail
.set_done:
    cmp ebx, MARSHAL_TYPE_SET
    je .set_out
    extern frozenset_type
    lea rax, [rel frozenset_type]
    mov [r14 + PyObject.ob_type], rax
    test r12d, r12d
    jz .set_out
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.marshal_refs]
    mov rax, [rsp]
    mov [rcx + rax*8], r14
    mov rdi, r14
    call obj_incref             ; the array's own
.set_out:
    mov rax, r14
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp mdo_have_ref
END_FUNC marshal_read_object

;--------------------------------------------------------------------------
; The reader's state (buffer, position, ref table, soft-refusal flag, and
; stack floor) is per-thread in ThreadState (marshal_buf and its neighbours),
; so concurrent unmarshalling or GC finalizers switching threads cannot
; clobber an in-progress read.
;--------------------------------------------------------------------------

;--------------------------------------------------------------------------
; Read-only data: error messages
;--------------------------------------------------------------------------
section .rodata
align 8
marshal_errors:                 ; by MARSHAL_ERR_*: the exception, its message
    dq 0, 0
    dq 0, 0
    dq exc_EOFError_type, .m2
    dq exc_EOFError_type, .m3
    dq exc_EOFError_type, .m4
    dq exc_ValueError_type, .m5
    dq exc_ValueError_type, .m6
    dq exc_ValueError_type, .m7
    dq exc_ValueError_type, .m8
    dq exc_ValueError_type, .m9
    dq exc_ValueError_type, .m10
    dq exc_ValueError_type, .m11
    dq exc_ValueError_type, .m12
    dq exc_ValueError_type, .m13
    dq exc_ValueError_type, .m14
    dq exc_ValueError_type, .m15
    dq exc_TypeError_type, .m16
    dq exc_TypeError_type, .m17
    dq exc_TypeError_type, .m18
    dq exc_TypeError_type, .m19
    dq exc_TypeError_type, .m20
    dq exc_SystemError_type, .m21
    dq exc_SystemError_type, .m22
    dq exc_ValueError_type, .m23
    dq exc_ValueError_type, .m24
    dq exc_ValueError_type, .m25
%if ($ - marshal_errors) / 16 != MARSHAL_ERRORS
%error marshal_errors and the MARSHAL_ERR_ numbers differ in length
%endif
.m2: db "marshal data too short", 0
.m3: db "EOF read where not expected", 0
.m4: db "EOF read where object expected", 0
.m5: db "bad marshal data (unknown type code)", 0
.m6: db "bad marshal data (invalid reference)", 0
.m7: db "bad marshal data (digit out of range in long)", 0
.m8: db "bad marshal data (unnormalized long data)", 0
.m9: db "bad marshal data (long size out of range)", 0
.m10: db "bad marshal data (string size out of range)", 0
.m11: db "bad marshal data (bytes object size out of range)", 0
.m12: db "bad marshal data (tuple size out of range)", 0
.m13: db "bad marshal data (list size out of range)", 0
.m14: db "bad marshal data (set size out of range)", 0
.m15: db "recursion limit exceeded", 0
.m16: db "NULL object in marshal data for object", 0
.m17: db "NULL object in marshal data for tuple", 0
.m18: db "NULL object in marshal data for list", 0
.m19: db "NULL object in marshal data for set", 0
.m20: db "NULL object in marshal data for code object", 0
.m21: db "bad argument to internal function", 0
.m22: db "non-string found in code slot", 0
.m23: db "code: co_code is malformed", 0
.m24: db "code: co_varnames is too small", 0
.m25: db "code: co_stacksize is too large", 0

;; ============================================================================
;; (was src/pyc.asm)
;; ============================================================================

section .text


extern sys_open
extern sys_close
extern sys_fstat
extern sys_read
; Global marshal state (defined in marshal.asm)
; struct stat offsets (x86-64 Linux)
STAT_SIZE       equ 144         ; sizeof(struct stat)
STAT_ST_SIZE    equ 48          ; offset of st_size

; open flags
O_RDONLY        equ 0

;; ============================================================================
;; pyc_read_file(rdi = const char *filename) -> rax = its PyCodeObject*, owned
;; Fails: 0?
;; With no exception pending, the file could not be opened and errno says why.
;; The reader's state is the caller's to keep, but for the two fields that are
;; about this reading alone.
;; ============================================================================
PRF_STAT  equ STAT_SIZE         ; struct stat
PRF_TOTAL equ STAT_SIZE + 8     ; read so far
PRF_ERROR equ STAT_SIZE + 16    ; the caller's marshal_error
PRF_FLOOR equ STAT_SIZE + 24    ; the caller's marshal_rsp_floor
PRF_FRAME equ STAT_SIZE + 24    ; + 3 pushes = 192, 16-aligned
DEF_FUNC pyc_read_file, PRF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi                ; the name, then the buffer
    ENSURE_MARSHAL

    mov rdi, rbx
    mov esi, O_RDONLY
    xor edx, edx
    call sys_open
    test rax, rax
    js .errno
    mov r12, rax                ; the fd

    mov rdi, r12
    lea rsi, [rbp - PRF_STAT]
    call sys_fstat
    test rax, rax
    js .errno_close
    mov r13, [rbp - PRF_STAT + STAT_ST_SIZE]

    lea rdi, [r13 + 1]          ; never 0
    call ap_malloc
    mov rbx, rax
    mov qword [rbp - PRF_TOTAL], 0
.read_loop:
    mov rdx, r13
    sub rdx, [rbp - PRF_TOTAL]
    jz .read_all
    mov rdi, r12
    mov rsi, rbx
    add rsi, [rbp - PRF_TOTAL]
    call sys_read
    test rax, rax
    jle .read_all               ; it can shrink; what there is decides
    add [rbp - PRF_TOTAL], rax
    jmp .read_loop
.read_all:
    mov rdi, r12
    call sys_close
    xor r12d, r12d
    mov r13, [rbp - PRF_TOTAL]

    cmp r13, 4
    jb .bad_magic
    cmp dword [rbx], PYC_MAGIC_3_12
    jne .bad_magic
    cmp r13, PYC_HEADER_SIZE
    jb .short

    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_error]
    mov [rbp - PRF_ERROR], rax
    mov rax, [r11 + MarshalState.marshal_rsp_floor]
    mov [rbp - PRF_FLOOR], rax
    mov qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    lea rax, [rsp - MARSHAL_STACK_ROOM]
    mov [r11 + MarshalState.marshal_rsp_floor], rax
    mov [r11 + MarshalState.marshal_buf], rbx
    mov qword [r11 + MarshalState.marshal_pos], PYC_HEADER_SIZE
    mov [r11 + MarshalState.marshal_len], r13
    mov qword [r11 + MarshalState.marshal_read], 0
    call marshal_init_refs
    call marshal_read_object
    mov r12, rax
    call marshal_cleanup_refs
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [rbp - PRF_FLOOR]
    mov [r11 + MarshalState.marshal_rsp_floor], rax
    mov rax, [rbp - PRF_ERROR]
    xchg rax, [r11 + MarshalState.marshal_error]
    cmp rax, MARSHAL_ERR_NONE
    jne .bad_code
    V_TEST_PTR r12, rax
    ja .bad_code                ; nor a NULL
    IS_OBJ_TYPE r12, code_type
    jne .bad_code
    mov rdi, rbx
    call ap_free
    mov rax, r12
    jmp .out

.bad_code:
    XDECREF_V r12, rax
    xor edi, edi
    xchg rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .bad_code_alone
    call obj_decref
.bad_code_alone:
    mov rdi, rbx
    call ap_free
    FAIL exc_RuntimeError_type, "Bad code object in .pyc file", .out
.bad_magic:
    mov rdi, rbx
    call ap_free
    FAIL exc_RuntimeError_type, "Bad magic number in .pyc file", .out
.short:
    mov rdi, rbx
    call ap_free
    FAIL exc_EOFError_type, "EOF read where not expected", .out

.errno_close:
    mov r13, rax
    mov rdi, r12
    call sys_close
    mov rax, r13
.errno:
    mov rbx, rax
    neg rbx
    extern __errno_location
    call __errno_location wrt ..plt
    mov [rax], ebx
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC pyc_read_file


;; ============================================================================
;; The `marshal` module: loads() over the reader above.
;;
;; The reader exists because a .pyc is marshalled, and importlib -- which
;; twenty-one modules of CPython's Lib/ reach for -- calls marshal.loads on
;; the bytes it read from one.  This is the same reader, driven from Python
;; rather than from the import system, with the globals saved and restored
;; around it the way import_from_file does: a marshalled stream can hold a
;; code object whose own constants marshal, and the reader is not reentrant.
;;
;; dumps() is not here.  Writing the format means writing every type CPython
;; can marshal, and the only caller that would want it is importlib's .pyc
;; WRITER -- which this interpreter never reaches, because it caches through
;; its own loader.
;; ============================================================================
extern set_exception
extern exc_ValueError_type
extern exc_EOFError_type
extern exc_TypeError_type
extern module_new
extern str_from_cstr_heap
extern builtin_func_new

;; ============================================================================
;; marshal_loads_fn(rdi = args, rsi = nargs) -> rax = the object the stream
;; names, as a Value
;; Fails: 0
;; ============================================================================
ML_DATA   equ 8
ML_LEN    equ 16
ML_SAVE   equ 128           ; the saved marshal globals, rbp-128 up to rbp-24
ML_FRAME  equ 136           ; + 1 push = 144, 16-aligned
MLW_ARGS  equ 8
MLW_NARGS equ 16
MLW_FRAME equ 16
DEF_FUNC_LOCAL marshal_loads_fn, MLW_FRAME
    cmp rsi, 1
    jne .ml_fwd
    mov [rbp - MLW_ARGS], rdi
    mov [rbp - MLW_NARGS], rsi
    extern audit_emit_cstr1
    mov rsi, [rdi]
    CSTRING rdi, "marshal.loads"
    call audit_emit_cstr1
    ERR_M1 .ml_audit_fail
    mov rdi, [rbp - MLW_ARGS]
    mov rsi, [rbp - MLW_NARGS]
.ml_fwd:
    call marshal_loads_noaudit  ; err: propagated directly to caller
    leave
    ret
.ml_audit_fail:
    RET_NULL
    leave
    ret
END_FUNC marshal_loads_fn

;; ============================================================================
;; marshal_loads_noaudit(rdi = args, rsi = nargs) -> rax = unmarshalled object or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL marshal_loads_noaudit
    cmp rsi, 1
    jne .mlna_arity
    mov rdi, [rdi]
    call bytes_like_ptr_len
    test ecx, ecx
    jz .mlna_type
    mov rdi, rax
    mov rsi, r10
    call marshal_loads_buf      ; err: propagated directly
    leave
    ret
.mlna_type:
    SET_EXC exc_TypeError_type, "a bytes-like object is required"
    RET_NULL
    leave
    ret
.mlna_arity:
    SET_EXC exc_TypeError_type, "loads() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC marshal_loads_noaudit

;; ============================================================================
;; marshal_loads_buf(rdi = bytes ptr, rsi = byte len) -> rax = object or 0
;; Fails: 0
;; Unmarshal a raw byte buffer while preserving any outer MarshalState.
;; ============================================================================
DEF_FUNC marshal_loads_buf, ML_FRAME
    push rbx
    mov [rbp - ML_DATA], rdi
    mov [rbp - ML_LEN], rsi
    ENSURE_MARSHAL

    ; Park the reader's state: a nested marshal is possible, and an import
    ; may already be using it.
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_buf]
    mov [rbp - ML_SAVE], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_pos]
    mov [rbp - ML_SAVE + 8], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_len]
    mov [rbp - ML_SAVE + 16], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_refs]
    mov [rbp - ML_SAVE + 24], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_count]
    mov [rbp - ML_SAVE + 32], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_cap]
    mov [rbp - ML_SAVE + 40], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_error]
    mov [rbp - ML_SAVE + 56], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_rsp_floor]
    mov [rbp - ML_SAVE + 64], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_read]
    mov [rbp - ML_SAVE + 72], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_readinto]
    mov [rbp - ML_SAVE + 80], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_tmpbuf]
    mov [rbp - ML_SAVE + 88], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_tmpcap]
    mov [rbp - ML_SAVE + 96], rax

    mov rax, [rbp - ML_DATA]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_buf], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_pos], 0
    mov rax, [rbp - ML_LEN]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_len], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_refs], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_count], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_cap], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_read], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_readinto], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_tmpbuf], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_tmpcap], 0

    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    mov rax, rsp
    sub rax, MARSHAL_STACK_ROOM
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_rsp_floor], rax
    call marshal_init_refs

    call marshal_read_object
    mov rbx, rax

    ; The refs array owns a reference to everything the stream named; give
    ; them back, then free the array, exactly as pyc_read_file does.
    call marshal_cleanup_refs
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.marshal_refs]
    test rdi, rdi
    jz .mlf_no_refs
    call ap_free
.mlf_no_refs:
    mov rax, [rbp - ML_SAVE]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_buf], rax
    mov rax, [rbp - ML_SAVE + 8]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_pos], rax
    mov rax, [rbp - ML_SAVE + 16]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_len], rax
    mov rax, [rbp - ML_SAVE + 24]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_refs], rax
    mov rax, [rbp - ML_SAVE + 32]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_count], rax
    mov rax, [rbp - ML_SAVE + 40]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_cap], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_error]
    mov [rbp - ML_DATA], rax    ; which refusal, before the caller's is back
    mov rax, [rbp - ML_SAVE + 56]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_error], rax
    mov rax, [rbp - ML_SAVE + 64]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_rsp_floor], rax
    mov rax, [rbp - ML_SAVE + 72]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_read], rax
    mov rax, [rbp - ML_SAVE + 80]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_readinto], rax
    mov rax, [rbp - ML_SAVE + 88]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_tmpbuf], rax
    mov rax, [rbp - ML_SAVE + 96]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_tmpcap], rax

    cmp qword [rbp - ML_DATA], MARSHAL_ERR_NONE
    jne .mlf_refused
    test rbx, rbx
    jz .mlf_bad
    mov rax, rbx
    pop rbx
    leave
    ret

.mlf_refused:
    ; A refusal does not always come back as nothing: a truncated `i` is a
    ; whole int as far as the arm that read it is concerned, and it is the
    ; recorded refusal, not the shape, that says the stream was no good.
    ; Whatever was built out of it goes back first.
    XDECREF_V rbx, rax

    mov rdi, [rbp - ML_DATA]
    call marshal_raise
    jmp .mlf_fail
.mlf_bad:
    mov edi, MARSHAL_ERR_NULL
    call marshal_raise
.mlf_fail:
    ; The reader's per-thread state is already the caller's again, and what
    ; it built has been released.
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC marshal_loads_buf

;; ============================================================================
;; marshal_load_stream(rdi = read_fn, rsi = readinto_fn or 0) -> rax = Value or 0
;; Fails: 0
;; Incremental stream entry point for marshal.load(file).  Saves/restores all
;; per-thread marshal state so nested loads inside callbacks are safe.
;; ============================================================================
global marshal_load_stream
DEF_FUNC marshal_load_stream, ML_FRAME
    push rbx
    ENSURE_MARSHAL
    mov [rbp - ML_DATA], rdi    ; read_fn
    mov [rbp - ML_LEN], rsi     ; readinto_fn

    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_buf]
    mov [rbp - ML_SAVE], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_pos]
    mov [rbp - ML_SAVE + 8], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_len]
    mov [rbp - ML_SAVE + 16], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_refs]
    mov [rbp - ML_SAVE + 24], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_count]
    mov [rbp - ML_SAVE + 32], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_cap]
    mov [rbp - ML_SAVE + 40], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_error]
    mov [rbp - ML_SAVE + 56], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_rsp_floor]
    mov [rbp - ML_SAVE + 64], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_read]
    mov [rbp - ML_SAVE + 72], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_readinto]
    mov [rbp - ML_SAVE + 80], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_tmpbuf]
    mov [rbp - ML_SAVE + 88], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_tmpcap]
    mov [rbp - ML_SAVE + 96], rax

    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_buf], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_pos], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_len], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_refs], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_count], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_cap], 0
    mov rax, [rbp - ML_DATA]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_read], rax
    mov rax, [rbp - ML_LEN]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_readinto], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_tmpbuf], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_tmpcap], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_error], MARSHAL_ERR_NONE
    mov rax, rsp
    sub rax, MARSHAL_STACK_ROOM
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_rsp_floor], rax
    call marshal_init_refs

    call marshal_read_object
    mov rbx, rax

    call marshal_cleanup_refs
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.marshal_refs]
    test rdi, rdi
    jz .mls_no_refs
    call ap_free
.mls_no_refs:
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.marshal_tmpbuf]
    test rdi, rdi
    jz .mls_no_tmp
    call ap_free
.mls_no_tmp:
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_error]
    mov [rbp - ML_DATA], rax

    mov rax, [rbp - ML_SAVE]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_buf], rax
    mov rax, [rbp - ML_SAVE + 8]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_pos], rax
    mov rax, [rbp - ML_SAVE + 16]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_len], rax
    mov rax, [rbp - ML_SAVE + 24]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_refs], rax
    mov rax, [rbp - ML_SAVE + 32]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_count], rax
    mov rax, [rbp - ML_SAVE + 40]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_cap], rax
    mov rax, [rbp - ML_SAVE + 56]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_error], rax
    mov rax, [rbp - ML_SAVE + 64]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_rsp_floor], rax
    mov rax, [rbp - ML_SAVE + 72]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_read], rax
    mov rax, [rbp - ML_SAVE + 80]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_readinto], rax
    mov rax, [rbp - ML_SAVE + 88]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_tmpbuf], rax
    mov rax, [rbp - ML_SAVE + 96]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_tmpcap], rax

    cmp qword [rbp - ML_DATA], MARSHAL_ERR_NONE
    jne .mls_refused
    test rbx, rbx
    jz .mls_bad
    mov rax, rbx
    pop rbx
    leave
    ret
.mls_refused:
    XDECREF_V rbx, rax
    mov rdi, [rbp - ML_DATA]
    call marshal_raise
    jmp .mls_fail
.mls_bad:
    mov edi, MARSHAL_ERR_NULL
    call marshal_raise
.mls_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC marshal_load_stream

;; ============================================================================
;; marshal_module_init() -> rax = the `marshal` module, owned, or 0
;; ============================================================================
MMI_MOD   equ 8
MMI_VAL   equ 16            ; the value being stored, held across the key's build
MMI_KEY   equ 24            ; its key str
MMI_FRAME equ 24            ; + 1 push = 32, 16-aligned
global marshal_module_init
DEF_FUNC marshal_module_init, MMI_FRAME
    push rbx
    ; module_new takes a name STRING and a dict, not a C string.
    CSTRING rdi, "marshal"
    call str_from_cstr_heap
    test rax, rax
    jz .mmi_fail
    mov [rbp - MMI_KEY], rax
    mov rdi, rax
    xor esi, esi                        ; module_new makes the dict
    call module_new
    mov rbx, rax
    mov rdi, [rbp - MMI_KEY]
    call obj_decref
    test rbx, rbx
    jz .mmi_fail
    mov [rbp - MMI_MOD], rbx

    extern marshal_load_fn
    lea rdi, [rel marshal_load_fn]
    CSTRING rsi, "load"
    call builtin_func_new
    test rax, rax
    jz .mmi_fail
    mov [rbp - MMI_VAL], rax
    CSTRING rdi, "load"
    call str_from_cstr_heap
    mov [rbp - MMI_KEY], rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    mov rdx, [rbp - MMI_VAL]
    call dict_set_str
    mov rdi, [rbp - MMI_KEY]
    call obj_decref
    mov rdi, [rbp - MMI_VAL]
    call obj_decref

    extern marshal_dump_fn
    lea rdi, [rel marshal_dump_fn]
    CSTRING rsi, "dump"
    call builtin_func_new
    test rax, rax
    jz .mmi_fail
    mov [rbp - MMI_VAL], rax
    CSTRING rdi, "dump"
    call str_from_cstr_heap
    mov [rbp - MMI_KEY], rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    mov rdx, [rbp - MMI_VAL]
    call dict_set_str
    mov rdi, [rbp - MMI_KEY]
    call obj_decref
    mov rdi, [rbp - MMI_VAL]
    call obj_decref

    extern marshal_dumps_fn
    lea rdi, [rel marshal_dumps_fn]
    CSTRING rsi, "dumps"
    call builtin_func_new
    test rax, rax
    jz .mmi_fail
    mov [rbp - MMI_VAL], rax
    CSTRING rdi, "dumps"
    call str_from_cstr_heap
    mov [rbp - MMI_KEY], rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    mov rdx, [rbp - MMI_VAL]
    call dict_set_str
    mov rdi, [rbp - MMI_KEY]
    call obj_decref
    mov rdi, [rbp - MMI_VAL]
    call obj_decref

    lea rdi, [rel marshal_loads_fn]
    CSTRING rsi, "loads"
    call builtin_func_new
    test rax, rax
    jz .mmi_fail
    mov [rbp - MMI_VAL], rax
    CSTRING rdi, "loads"
    call str_from_cstr_heap
    mov [rbp - MMI_KEY], rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    mov rdx, [rbp - MMI_VAL]
    call dict_set_str
    mov rdi, [rbp - MMI_KEY]
    call obj_decref
    mov rdi, [rbp - MMI_VAL]
    call obj_decref

    ; CPython's `version` is 4, and importlib compares against it.
    mov edi, 4
    call val_from_i64
    mov [rbp - MMI_VAL], rax
    CSTRING rdi, "version"
    call str_from_cstr_heap
    mov [rbp - MMI_KEY], rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    mov rdx, [rbp - MMI_VAL]
    call dict_set_str
    mov rdi, [rbp - MMI_KEY]
    call obj_decref
    mov rdi, [rbp - MMI_VAL]
    DECREF_V rdi, rcx

    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, [rbx + PyModuleObject.mod_name]
    xor edx, edx
    extern module_stamp_builtins
    call module_stamp_builtins

    mov rax, rbx
    pop rbx
    leave
    ret
.mmi_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC marshal_module_init
