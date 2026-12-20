; exc_format.asm - Growable UTF-8-safe string/exception message builder.
;
; Builds exception messages directly into a PyStrObject* (or per-thread
; growable C-string buffer for legacy C-string callers) with no fixed buffer
; cap and no bytewise truncation that can split multi-byte UTF-8 sequences.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"


extern ap_malloc
extern ap_realloc
extern ap_free
extern ap_memcpy
extern ap_strlen
extern realloc
extern str_alloc_bytes
extern str_set_length
extern none_type
extern value_type
extern obj_repr
extern obj_decref
extern exc_new
extern exc_install
extern fatal_error

; Stack-backed growable byte buffer (32 bytes):
;   +0  ptr        (current byte buffer; initially inline_ptr)
;   +8  len        (bytes written)
;   +16 cap        (allocated byte capacity)
;   +24 inline_ptr (original stack buffer, never freed)
struc StrBuf
    .ptr:        resq 1
    .len:        resq 1
    .cap:        resq 1
    .inline_ptr: resq 1
endstruc

section .rodata
ef_unknown: db "unknown", 0
ef_none:    db "None", 0

section .text

;; ============================================================================
;; sb_init(rdi = StrBuf*, rsi = inline_buf, rdx = inline_cap) -> nothing
;; ============================================================================
global sb_init
DEF_FUNC_BARE sb_init
    mov [rdi + StrBuf.ptr], rsi
    mov qword [rdi + StrBuf.len], 0
    mov [rdi + StrBuf.cap], rdx
    mov [rdi + StrBuf.inline_ptr], rsi
    ret
END_FUNC sb_init

;; ============================================================================
;; sb_free(rdi = StrBuf*) -> nothing
;; Release any heap spill buffer without building a string.
;; ============================================================================
DEF_FUNC_LOCAL sb_free
    mov rax, [rdi + StrBuf.ptr]
    cmp rax, [rdi + StrBuf.inline_ptr]
    je .sbf_done
    mov rdi, rax
    call ap_free
.sbf_done:
    leave
    ret
END_FUNC sb_free

;; ============================================================================
;; sb_append_bytes(rdi = StrBuf*, rsi = const char *src, rdx = size_t n) -> nothing
;;
;; Appends n raw bytes to StrBuf, spilling from the inline stack buffer to an
;; ap_malloc/ap_realloc heap buffer whenever len + n + 1 > cap.
;; ============================================================================
SBA_SB   equ 8
SBA_SRC  equ 16
SBA_N    equ 24
SBA_NCAP equ 32
SBA_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sb_append_bytes, SBA_FRAME
    test rdx, rdx
    jz .sba_done
    mov rax, [rdi + StrBuf.len]
    lea rcx, [rax + rdx + 1]
    cmp rcx, [rdi + StrBuf.cap]
    jbe .sba_copy

    mov [rbp - SBA_SB], rdi
    mov [rbp - SBA_SRC], rsi
    mov [rbp - SBA_N], rdx

    mov r8, [rdi + StrBuf.cap]
    shl r8, 1
    cmp r8, rcx
    jae .sba_cap_ok
    lea r8, [rcx + 64]
.sba_cap_ok:
    mov [rbp - SBA_NCAP], r8
    mov rax, [rdi + StrBuf.ptr]
    cmp rax, [rdi + StrBuf.inline_ptr]
    je .sba_spill

    mov rdi, rax
    mov rsi, r8
    call ap_realloc
    jmp .sba_store_buf

.sba_spill:
    mov rdi, r8
    call ap_malloc
    mov rdx, [rbp - SBA_SB]
    mov rcx, [rdx + StrBuf.len]
    test rcx, rcx
    jz .sba_store_buf
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rsi, [rdx + StrBuf.inline_ptr]
    mov rdx, rcx
    call ap_memcpy
    add rsp, 8
    pop rax

.sba_store_buf:
    mov rdi, [rbp - SBA_SB]
    mov [rdi + StrBuf.ptr], rax
    mov r8, [rbp - SBA_NCAP]
    mov [rdi + StrBuf.cap], r8
    mov rsi, [rbp - SBA_SRC]
    mov rdx, [rbp - SBA_N]

.sba_copy:
    mov rcx, [rdi + StrBuf.len]
    lea r8, [rcx + rdx]
    mov [rdi + StrBuf.len], r8
    mov rdi, [rdi + StrBuf.ptr]
    add rdi, rcx
    call ap_memcpy
.sba_done:
    leave
    ret
END_FUNC sb_append_bytes

;; ============================================================================
;; sb_append_cstr(rdi = StrBuf*, rsi = const char *cstr) -> nothing
;; ============================================================================
global sb_append_cstr
DEF_FUNC sb_append_cstr
    test rsi, rsi
    jz .sbc_done
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call ap_strlen
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call sb_append_bytes
    pop r12
    pop rbx
.sbc_done:
    leave
    ret
END_FUNC sb_append_cstr

;; ============================================================================
;; sb_append_i64(rdi = StrBuf*, rsi = int64_t val, edx = unsigned_flag) -> nothing
;; ============================================================================
SBI_SB    equ 8
SBI_END   equ 16                ; end of 32-byte digit scratch
SBI_BUF   equ 48                ; 32 bytes scratch at [rbp-48 .. rbp-17]
SBI_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sb_append_i64, SBI_FRAME
    mov [rbp - SBI_SB], rdi
    lea rcx, [rbp - SBI_END]
    mov rax, rsi
    xor r9d, r9d                ; sign flag
    test edx, edx
    jnz .sbi_digits
    test rax, rax
    jns .sbi_digits
    mov r9d, 1
    neg rax                     ; works even for INT64_MIN (0x8000... as unsigned)
.sbi_digits:
    test rax, rax
    jnz .sbi_loop
    dec rcx
    mov byte [rcx], '0'
    jmp .sbi_sign
.sbi_loop:
    test rax, rax
    jz .sbi_sign
    xor edx, edx
    mov r8d, 10
    div r8
    add dl, '0'
    dec rcx
    mov [rcx], dl
    jmp .sbi_loop
.sbi_sign:
    test r9d, r9d
    jz .sbi_emit
    dec rcx
    mov byte [rcx], '-'
.sbi_emit:
    lea rdx, [rbp - SBI_END]
    sub rdx, rcx
    mov rdi, [rbp - SBI_SB]
    mov rsi, rcx
    call sb_append_bytes
    leave
    ret
END_FUNC sb_append_i64

;; ============================================================================
;; sb_append_hex(rdi = StrBuf*, rsi = a number) -> nothing
;; Lowercase hex with no leading zeros.
;; ============================================================================
SAH_END   equ 8
SAH_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sb_append_hex, SAH_FRAME
    lea rcx, [rbp - SAH_END]
.digit:
    mov eax, esi
    and eax, 15
    lea edx, [rax + 'a' - 10]
    add eax, '0'
    cmp eax, '9'
    cmova eax, edx
    dec rcx
    mov [rcx], al
    shr rsi, 4
    jnz .digit
    lea rdx, [rbp - SAH_END]
    sub rdx, rcx
    mov rsi, rcx
    call sb_append_bytes
    leave
    ret
END_FUNC sb_append_hex

;; ============================================================================
;; sb_finish_str(rdi = StrBuf*) -> rax = owned PyStrObject*
;; Releases any spilled buffer in StrBuf.
;; ============================================================================
DEF_FUNC_LOCAL sb_finish_str
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, [rbx + StrBuf.len]
    xor esi, esi
    call str_alloc_bytes
    mov r12, rax
    mov rdx, [rbx + StrBuf.len]
    test rdx, rdx
    jz .sfs_len
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, [rbx + StrBuf.ptr]
    call ap_memcpy
.sfs_len:
    mov rdi, r12
    call str_set_length
    mov rdi, rbx
    call sb_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC sb_finish_str

;; ============================================================================
;; sb_finish_thread_cstr(rdi = StrBuf*) -> rax = NUL-terminated C string in
;;   per-thread growable buffer ThreadState.ts_err_dyn (never truncated).
;; ============================================================================
global sb_finish_thread_cstr
DEF_FUNC sb_finish_thread_cstr
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + StrBuf.len]
    lea rcx, [r12 + 1]
    cmp rcx, [gs:ThreadState.ts_err_dyn_cap]
    jbe .sft_copy
    ; Grow per-thread libc buffer to at least 256 bytes or len + 65
    lea rsi, [r12 + 65]
    cmp rsi, 256
    jae .sft_grow
    mov esi, 256
.sft_grow:
    push rsi
    sub rsp, 8
    mov rdi, [gs:ThreadState.ts_err_dyn]
    call realloc wrt ..plt
    add rsp, 8
    pop rcx
    test rax, rax
    jnz .sft_stored
    CSTRING rdi, "out of memory growing error message buffer"
    call fatal_error
.sft_stored:
    mov [gs:ThreadState.ts_err_dyn], rax
    mov [gs:ThreadState.ts_err_dyn_cap], rcx
.sft_copy:
    mov rdi, [gs:ThreadState.ts_err_dyn]
    test r12, r12
    jz .sft_nul
    mov rsi, [rbx + StrBuf.ptr]
    mov rdx, r12
    call ap_memcpy
    mov rdi, [gs:ThreadState.ts_err_dyn]
.sft_nul:
    mov byte [rdi + r12], 0
    mov rdi, rbx
    call sb_free
    mov rax, [gs:ThreadState.ts_err_dyn]
    pop r12
    pop rbx
    leave
    ret
END_FUNC sb_finish_thread_cstr

;; ============================================================================
;; str_vformat(rdi = fmt_cstr, rsi = uint64_t *args) -> rax = owned PyStrObject*
;; Fails: 0 (only if %R's obj_repr raises an exception)
;;
;; Supported format specifiers:
;;   %s  const char* (NUL-terminated UTF-8; NULL treated as empty)
;;   %S  PyStrObject* (full byte length; NULL treated as empty)
;;   %T  Value -> type name via value_type
;;   %N  PyTypeObject* -> tp_name
;;   %A  PyTypeObject* -> "None" if none_type, else tp_name
;;   %d  int64_t signed decimal
;;   %u  uint64_t unsigned decimal
;;   %R  Value -> repr(Value)
;;   %c  a code point, as the character it is
;;   %x  uint64_t lowercase hex; %p is the same after "0x"
;;   %%  literal '%'
;; ============================================================================
SVF_SB     equ 32
SVF_INLINE equ 288              ; 256-byte inline stack buffer [rbp-288..rbp-33]
SVF_FRAME  equ 288              ; + 4 pushes = 320, 16-aligned
global str_vformat
DEF_FUNC str_vformat, SVF_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi                ; fmt cursor
    mov r13, rsi                ; args cursor

    lea rdi, [rbp - SVF_SB]
    lea rsi, [rbp - SVF_INLINE]
    mov edx, 256
    call sb_init

.svf_loop:
    mov rbx, r12                ; start of literal run
.svf_scan:
    movzx eax, byte [r12]
    test al, al
    jz .svf_flush_end
    cmp al, '%'
    je .svf_flush_spec
    inc r12
    jmp .svf_scan

.svf_flush_spec:
    mov rdx, r12
    sub rdx, rbx
    jz .svf_spec
    lea rdi, [rbp - SVF_SB]
    mov rsi, rbx
    call sb_append_bytes

.svf_spec:
    inc r12                     ; skip '%'
    movzx eax, byte [r12]
    test al, al
    jz .svf_done
    inc r12
    cmp al, '%'
    je .svf_lit_pct
    cmp al, 's'
    je .svf_cstr
    cmp al, 'S'
    je .svf_pystr
    cmp al, 'T'
    je .svf_val_type
    cmp al, 'N'
    je .svf_type_ptr
    cmp al, 'A'
    je .svf_type_arg
    cmp al, 'd'
    je .svf_i64
    cmp al, 'u'
    je .svf_u64
    cmp al, 'p'
    je .svf_addr
    cmp al, 'x'
    je .svf_hex
    cmp al, 'c'
    je .svf_char
    cmp al, 'R'
    je .svf_repr
    ; Unknown specifier: emit literally
    lea rdi, [rbp - SVF_SB]
    lea rsi, [r12 - 1]
    mov edx, 1
    call sb_append_bytes
    jmp .svf_loop

.svf_lit_pct:
    lea rdi, [rbp - SVF_SB]
    lea rsi, [r12 - 1]
    mov edx, 1
    call sb_append_bytes
    jmp .svf_loop

.svf_cstr:
    mov rsi, [r13]
    add r13, 8
    lea rdi, [rbp - SVF_SB]
    call sb_append_cstr
    jmp .svf_loop

.svf_pystr:
    mov rax, [r13]
    add r13, 8
    test rax, rax
    jz .svf_loop
    lea rdi, [rbp - SVF_SB]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call sb_append_bytes
    jmp .svf_loop

.svf_val_type:
    mov rdi, [r13]
    add r13, 8
    call value_type
    test rax, rax
    jz .svf_unknown
    mov rsi, [rax + PyTypeObject.tp_name]
    test rsi, rsi
    jz .svf_unknown
    lea rdi, [rbp - SVF_SB]
    call sb_append_cstr
    jmp .svf_loop
.svf_unknown:
    lea rdi, [rbp - SVF_SB]
    lea rsi, [rel ef_unknown]
    call sb_append_cstr
    jmp .svf_loop

.svf_type_arg:
    mov rax, [r13]
    add r13, 8
    IS_TYPE rax, none_type
    jne .svf_type_emit
    lea rdi, [rbp - SVF_SB]
    lea rsi, [rel ef_none]
    call sb_append_cstr
    jmp .svf_loop

.svf_type_ptr:
    mov rax, [r13]
    add r13, 8
.svf_type_emit:
    test rax, rax
    jz .svf_unknown
    mov rsi, [rax + PyTypeObject.tp_name]
    test rsi, rsi
    jz .svf_unknown
    lea rdi, [rbp - SVF_SB]
    call sb_append_cstr
    jmp .svf_loop

.svf_i64:
    mov rsi, [r13]
    add r13, 8
    lea rdi, [rbp - SVF_SB]
    xor edx, edx
    call sb_append_i64
    jmp .svf_loop

.svf_u64:
    mov rsi, [r13]
    add r13, 8
    lea rdi, [rbp - SVF_SB]
    mov edx, 1
    call sb_append_i64
    jmp .svf_loop

.svf_char:
    mov eax, [r13]
    sub rsp, 16                 ; its bytes
    mov rdi, rsp
    extern ucase_utf8_put
    call ucase_utf8_put
    lea rdi, [rbp - SVF_SB]
    mov rsi, rsp
    mov edx, ecx
    call sb_append_bytes
    add rsp, 16
    add r13, 8
    jmp .svf_loop

.svf_addr:
    lea rdi, [rbp - SVF_SB]
    CSTRING rsi, "0x"
    call sb_append_cstr
.svf_hex:
    mov rsi, [r13]
    add r13, 8
    lea rdi, [rbp - SVF_SB]
    call sb_append_hex
    jmp .svf_loop

.svf_repr:
    mov rdi, [r13]
    add r13, 8
    call obj_repr               ; err: 0 checked below
    ERR_NULL .svf_fail
    mov r14, rax
    lea rdi, [rbp - SVF_SB]
    lea rsi, [r14 + PyStrObject.data]
    mov rdx, [r14 + PyStrObject.ob_size]
    call sb_append_bytes
    mov rdi, r14
    call obj_decref
    jmp .svf_loop

.svf_flush_end:
    mov rdx, r12
    sub rdx, rbx
    jz .svf_done
    lea rdi, [rbp - SVF_SB]
    mov rsi, rbx
    call sb_append_bytes

.svf_done:
    lea rdi, [rbp - SVF_SB]
    call sb_finish_str
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.svf_fail:
    lea rdi, [rbp - SVF_SB]
    call sb_free
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC str_vformat

;; ============================================================================
;; exc_format(rdi = exc_type, rsi = fmt_cstr, rdx = a0, rcx = a1,
;;            r8 = a2, r9 = a3) -> rax = 0, always, with exception installed
;; ============================================================================
EXF_TYPE  equ 8
EXF_ARGS  equ 40                ; 4 qwords [rbp-40 .. rbp-9]
EXF_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
global exc_format
DEF_FUNC exc_format, EXF_FRAME
    mov [rbp - EXF_TYPE], rdi
    mov [rbp - EXF_ARGS + 0], rdx
    mov [rbp - EXF_ARGS + 8], rcx
    mov [rbp - EXF_ARGS + 16], r8
    mov [rbp - EXF_ARGS + 24], r9
    mov rdi, rsi
    lea rsi, [rbp - EXF_ARGS]
    call str_vformat            ; err: 0 means %R raised, let it stand
    ERR_NULL .exf_done
    push rax
    sub rsp, 8
    mov rdi, [rbp - EXF_TYPE]
    mov rsi, rax
    call exc_new
    mov rdi, [rsp + 8]
    mov [rsp + 8], rax
    call obj_decref
    pop rcx                     ; pad
    pop rdi                     ; new exception
    call exc_install
.exf_done:
    xor eax, eax
    leave
    ret
END_FUNC exc_format

;; ============================================================================
;; format_template_type_name(rdi = template (\x01=tp_name, \x02=None/tp_name),
;;                           rsi = PyTypeObject*, edx = want_pystr)
;;   -> rax = owned PyStrObject* (if edx != 0) or per-thread C string (if edx == 0)
;; ============================================================================
FTN_SB     equ 32
FTN_INLINE equ 288
FTN_WANT   equ 296
FTN_FRAME  equ 304              ; + 2 pushes = 320, 16-aligned
global format_template_type_name
DEF_FUNC format_template_type_name, FTN_FRAME
    push rbx
    push r12
    mov rbx, rdi                ; template cursor
    mov r12, rsi                ; PyTypeObject*
    mov [rbp - FTN_WANT], edx

    lea rdi, [rbp - FTN_SB]
    lea rsi, [rbp - FTN_INLINE]
    mov edx, 256
    call sb_init

.ftn_loop:
    mov rcx, rbx
.ftn_scan:
    movzx eax, byte [rbx]
    test al, al
    jz .ftn_flush_end
    cmp al, 1
    je .ftn_flush_ins
    cmp al, 2
    je .ftn_flush_ins
    inc rbx
    jmp .ftn_scan

.ftn_flush_ins:
    push rax
    sub rsp, 8
    mov rdx, rbx
    sub rdx, rcx
    jz .ftn_do_ins
    lea rdi, [rbp - FTN_SB]
    mov rsi, rcx
    call sb_append_bytes
.ftn_do_ins:
    add rsp, 8
    pop rax
    inc rbx
    cmp al, 2
    jne .ftn_ins1
    IS_TYPE r12, none_type
    jne .ftn_ins1
    lea rdi, [rbp - FTN_SB]
    lea rsi, [rel ef_none]
    call sb_append_cstr
    jmp .ftn_loop
.ftn_ins1:
    test r12, r12
    jz .ftn_loop
    mov rsi, [r12 + PyTypeObject.tp_name]
    lea rdi, [rbp - FTN_SB]
    call sb_append_cstr
    jmp .ftn_loop

.ftn_flush_end:
    mov rdx, rbx
    sub rdx, rcx
    jz .ftn_finish
    lea rdi, [rbp - FTN_SB]
    mov rsi, rcx
    call sb_append_bytes

.ftn_finish:
    lea rdi, [rbp - FTN_SB]
    cmp dword [rbp - FTN_WANT], 0
    jne .ftn_ret_str
    call sb_finish_thread_cstr
    jmp .ftn_out
.ftn_ret_str:
    call sb_finish_str
.ftn_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC format_template_type_name
