; modules/posixpath.asm - how an argument becomes a path, and how a bad one
; is refused
;
; Shared path-conversion helpers for posix and _io.FileIO: posix_path_arg
; turns str, str subclasses, bytes, bytes subclasses, or one __fspath__ step
; into a NUL-terminated C string while rejecting embedded NULs before reaching
; the kernel.
;
; The message builders it calls -- posix_typename_of, posix_copy_bounded,
; posix_set_typename -- and the buffer they write into stay in posix.asm,
; where a dozen other refusals share them.

%include "macros.inc"
%include "object.inc"
%include "posixpath.inc"

extern ap_strlen
extern ap_malloc
extern ap_free
extern bytes_new
extern bytes_from_data
extern str_new_heap
extern exc_TypeError_type
extern exc_ValueError_type
extern obj_decref
extern set_exception
extern str_type
extern bytes_type
extern co_raise_surrogate_err
extern dunder_call_1
extern exc_format

global posix_path_type_err

section .rodata
pp_kind_plain:   db " or os.PathLike", 0
pp_kind_fd:      db ", os.PathLike or integer", 0
pp_kind_fd_none: db ", os.PathLike, integer or None", 0

section .text


PPA_VAL   equ 8
PPA_OWNED equ 16
PPA_PTR   equ 24
PPA_EXC   equ 32            ; current_exception before __fspath__ ran
PPA_ORIG  equ 40            ; the argument as given, for the message
PPA_WHO   equ 48            ; "<func>: <arg>", for the message, or 0
PPA_KINDS equ 56            ; which kinds this caller accepts
; Whether the path RESOLVED to a bytes -- after __fspath__, which may answer
; either kind.  CPython gives a bytes path bytes results, and this function
; threw the distinction away: .ppa_str and .ppa_bytes converged and every
; caller built str.  os.scandir(b'.'), os.listdir(b'.') and os.readlink on a
; bytes path were all str here.
PPA_ISBYTES equ 64
PPA_FRAME equ 80            ; + 0 pushes = 80, 16-aligned

;; ============================================================================
;; posix_embedded_nul(rdi = a pointer to the characters, rsi = the declared
;;                    length in bytes)
;;   -> eax = 1 when there is a NUL before the end, 0 when the string is
;;      clean
;;
;; A C string ends at the first NUL and a Python str does not, so handing one
;; straight to a syscall acts on a PREFIX of what the caller asked for --
;; silently, which is how a checked path becomes a different path.  CPython
;; refuses rather than truncating, and so does everything here.
;;
;; The test is the declared length against the C length.  It is safe to run
;; ap_strlen past the characters because every PyStrObject and every
;; PyBytesObject is NUL-terminated; src/pyo/bytes.asm's header records that
;; this comparison is the reason.
;;
;; Its callers are posix_path_arg below, the three string vectors in
;; posixproc.asm, and FileIO's own open path in modules/io.asm.  The last
;; four had no check at all: os.execv(p, ["sh", "-c", "x\0y"]) passed "x",
;; and open("a\0b") opened "a".
;; ============================================================================
PNUL_LEN equ 8
PNUL_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC posix_embedded_nul, PNUL_FRAME
    mov [rbp - PNUL_LEN], rsi
    call ap_strlen
    cmp rax, [rbp - PNUL_LEN]
    jne .pnul_yes
    xor eax, eax
    leave
    ret
.pnul_yes:
    mov eax, 1
    leave
    ret
END_FUNC posix_embedded_nul

;; posix_path_arg(rdi = the argument Value, rsi = a "<func>: <arg>" prefix or
;;                0, edx = the accepted kinds)
;;   -> rax = a NUL-terminated C string, rdx = an object to release or 0,
;;      rcx = 1 when the path resolved to a BYTES, 0 when it was a str
;;
;; rcx is a real return value, not leftover scratch: a caller that builds a
;; name or a path out of what it finds has to build it of the argument's own
;; kind.  Callers that only pass the string to a syscall ignore it.
;;
;; Every refusal -- a bad type, an embedded NUL, a surrogate that stands for
;; no byte, a __fspath__ that raised or answered something that is not a path
;; -- is 0 with the exception pending.  With a prefix the wording is that of
;; CPython's path_t converter, which names the function, the argument and the
;; kinds it takes; without one it is PyUnicode_FSConverter's.
;; Fails: 0
global posix_path_arg
DEF_FUNC posix_path_arg, PPA_FRAME
    mov [rbp - PPA_WHO], rsi
    mov [rbp - PPA_KINDS], rdx
    mov [rbp - PPA_VAL], rdi
    mov [rbp - PPA_ORIG], rdi   ; kept: the message names the class whose
                                ; __fspath__ answered wrongly, not the answer
    mov qword [rbp - PPA_OWNED], 0
    mov qword [rbp - PPA_EXC], 0

.ppa_classify:
    mov rdi, [rbp - PPA_VAL]
    V_TEST_PTR rdi, rax
    ja .ppa_bad                 ; an immediate is never a path
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .ppa_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .ppa_str
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .ppa_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .ppa_bytes

    ; os.PathLike: one __fspath__ call, whose result must itself be a str or
    ; bytes.  Looping would let a __fspath__ returning another PathLike go
    ; round for ever; CPython allows exactly one step too.
    cmp qword [rbp - PPA_OWNED], 0
    jne .ppa_bad                ; already followed one
    CSTRING rsi, "__fspath__"
    DUNDER_EXC_SAVE [rbp - PPA_EXC]
    call dunder_call_1          ; err: 0, absent or raised, falls through `jnz .ppa_got_fspath`
    test rax, rax               ; dunder_call_1 answers with a Value; 0 is absent-or-raised
    jnz .ppa_got_fspath
    ; NULL means either "no __fspath__" or "__fspath__ raised", and reporting
    ; the second as a bad path type buries the real exception.
    DUNDER_RAISED [rbp - PPA_EXC], .ppa_propagate
    jmp .ppa_bad
.ppa_got_fspath:
    mov [rbp - PPA_VAL], rax
    ; Only a POINTER is recorded as owned.  __fspath__ can return anything --
    ; `def __fspath__(self): return 5` is a TypeError, but the release runs
    ; before the message is built, and obj_decref on an int immediate writes
    ; through the number.
    V_TEST_PTR rax, rcx
    ja .ppa_classify
    mov [rbp - PPA_OWNED], rax  ; the object itself, so the raise paths and
                                ; the caller release the same thing
    jmp .ppa_classify

.ppa_str:
    mov qword [rbp - PPA_ISBYTES], 0
    mov rcx, [rdi + PyStrObject.ob_size]
    lea rax, [rdi + PyStrObject.data]
    ; Fast scan for WTF-8 surrogates (0xED followed by 0xA0..0xBF).
    xor r8d, r8d
.ppa_surr_scan:
    cmp r8, rcx
    jae .ppa_checked
    cmp byte [rax + r8], 0xED
    jne .ppa_surr_next
    lea r9, [r8 + 2]
    cmp r9, rcx
    jae .ppa_checked
    movzx edx, byte [rax + r8 + 1]
    cmp edx, 0xA0
    jb .ppa_surr_next
    cmp edx, 0xBF
    jbe .ppa_surr_decode
.ppa_surr_next:
    inc r8
    jmp .ppa_surr_scan

.ppa_surr_decode:
    ; Slow path: PEP 383 surrogateescape decode U+DC80..U+DCFF -> 0x80..0xFF.
    ; Reject any other lone surrogate with UnicodeEncodeError.
    push rdi
    push rcx
    mov rdi, rcx
    call bytes_new              ; rax = PyBytesObject* (cap >= ob_size)
    pop rcx                     ; orig byte len
    pop rdi                     ; orig PyStrObject*
    test rax, rax
    jz .ppa_propagate
    lea r8, [rdi + PyStrObject.data]
    lea r9, [rax + PyBytesObject.data]
    xor r10d, r10d              ; src index
    xor r11d, r11d              ; dst index
.ppa_sd_loop:
    cmp r10, rcx
    jae .ppa_sd_done
    movzx edx, byte [r8 + r10]
    cmp edx, 0xED
    jne .ppa_sd_copy1
    lea rsi, [r10 + 2]
    cmp rsi, rcx
    jae .ppa_sd_copy1
    movzx esi, byte [r8 + r10 + 1]
    cmp esi, 0xA0
    jb .ppa_sd_copy1
    cmp esi, 0xBF
    ja .ppa_sd_copy1
    ; Surrogate: only U+DC80..U+DCFF (0xED 0xB2..0xB3 0x80..0xBF) is valid.
    cmp esi, 0xB2
    jb .ppa_sd_bad_surr
    cmp esi, 0xB3
    ja .ppa_sd_bad_surr
    movzx edx, byte [r8 + r10 + 2]
    mov ecx, edx
    and ecx, 0xC0
    cmp ecx, 0x80
    jne .ppa_sd_bad_surr
    and esi, 0x03
    shl esi, 6
    and edx, 0x3F
    or edx, esi
    mov [r9 + r11], dl
    inc r11
    add r10, 3
    mov rcx, [rdi + PyStrObject.ob_size]
    jmp .ppa_sd_loop
.ppa_sd_copy1:
    mov [r9 + r11], dl
    inc r11
    inc r10
    jmp .ppa_sd_loop
.ppa_sd_bad_surr:
    ; The error names the characters by position: a byte that starts one is
    ; any that is not 10xxxxxx.
    mov [rbp - PPA_PTR], rax
    xor esi, esi                ; code points before the surrogate
    xor ecx, ecx
.ppa_sd_count:
    cmp rcx, r10
    jae .ppa_sd_raise
    mov dl, [r8 + rcx]
    and dl, 0xC0
    cmp dl, 0x80
    setne dl
    movzx edx, dl
    add rsi, rdx
    inc rcx
    jmp .ppa_sd_count
.ppa_sd_raise:
    call co_raise_surrogate_err ; err: it always raises
    mov rdi, [rbp - PPA_PTR]
    call obj_decref
    jmp .ppa_propagate
.ppa_sd_done:
    mov byte [r9 + r11], 0
    mov [rax + PyBytesObject.ob_size], r11
    ; Replace PPA_OWNED with our new bytes buffer (releasing any __fspath__ str).
    push rax
    push r11
    POSIX_PATH_DONE [rbp - PPA_OWNED]
    pop rcx                     ; decoded byte len
    pop rax                     ; PyBytesObject*
    mov [rbp - PPA_OWNED], rax
    lea rax, [rax + PyBytesObject.data]
    jmp .ppa_checked
.ppa_bytes:
    mov qword [rbp - PPA_ISBYTES], 1
    mov rcx, [rdi + PyBytesObject.ob_size]
    lea rax, [rdi + PyBytesObject.data]

.ppa_checked:
    ; The declared length and the C length must agree, or there is a NUL in
    ; the middle and the syscall would act on a prefix.
    mov [rbp - PPA_PTR], rax
    mov rdi, rax
    mov rsi, rcx                        ; the declared length
    call posix_embedded_nul
    test eax, eax
    jnz .ppa_embedded_nul
    mov rax, [rbp - PPA_PTR]
    mov rdx, [rbp - PPA_OWNED]  ; the __fspath__ result, now the caller's
    mov rcx, [rbp - PPA_ISBYTES]
    leave
    ret

;; Every refusal ends here: returns 0 with the exception already pending
;; (never raising directly), so callers that hold an already-resolved first
;; path (rename, symlink, link, putenv) always run their cleanup on refusal of
;; the second.
.ppa_fail_out:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    leave
    ret

.ppa_propagate:
    ; __fspath__ raised: the exception is already the right one.
    POSIX_PATH_DONE [rbp - PPA_OWNED]
    jmp .ppa_fail_out

.ppa_embedded_nul:
    mov rdi, [rbp - PPA_WHO]
    call posix_path_nul_err
    jmp .ppa_propagate

.ppa_bad:
    mov rdi, [rbp - PPA_WHO]
    mov rsi, [rbp - PPA_KINDS]
    mov rdx, [rbp - PPA_ORIG]
    mov rcx, [rbp - PPA_VAL]
    call posix_path_type_err
    jmp .ppa_propagate
END_FUNC posix_path_arg

;; ============================================================================
;; posix_path_type_err(rdi = "<func>: <arg>" or 0, rsi = the accepted kinds,
;;                     rdx = the argument, rcx = the argument, or what its
;;                     __fspath__ answered) -> rax = 0
;; The TypeError for an argument that is not a path.
;; ============================================================================
DEF_FUNC posix_path_type_err
    cmp rdx, rcx
    jne .bad_result
    test rdi, rdi
    jz .no_name
    mov r8, rdx
    mov rdx, rdi
    lea rcx, [rel pp_kind_plain]
    cmp rsi, POSIX_PATH_KIND_FD
    jne .not_fd
    lea rcx, [rel pp_kind_fd]
.not_fd:
    cmp rsi, POSIX_PATH_KIND_FD_NONE
    jne .have_kind
    lea rcx, [rel pp_kind_fd_none]
.have_kind:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s should be string, bytes%s, not %T"
    call exc_format
    leave
    ret
.no_name:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "expected str, bytes or os.PathLike object, not %T"
    call exc_format
    leave
    ret
.bad_result:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "expected %T.__fspath__() to return str or bytes, not %T"
    call exc_format
    leave
    ret
END_FUNC posix_path_type_err

;; ============================================================================
;; posix_path_nul_err(rdi = "<func>: <arg>" or 0) -> rax = 0
;; The ValueError for a path with a NUL in it.
;; ============================================================================
PNE_FUNC  equ 48            ; the function's name, cut from the prefix
PNE_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL posix_path_nul_err, PNE_FRAME
    test rdi, rdi
    jz .no_name
    lea rdx, [rbp - PNE_FUNC]
    xor eax, eax
.copy:
    mov cl, [rdi + rax]
    cmp cl, ':'
    je .copied
    mov [rdx + rax], cl
    inc eax
    cmp eax, PNE_FUNC - 1
    jb .copy
.copied:
    mov byte [rdx + rax], 0
    lea rcx, [rdi + rax + 2]
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "%s: embedded null character in %s"
    call exc_format
    leave
    ret
.no_name:
    SET_EXC exc_ValueError_type, "embedded null byte"
    xor eax, eax
    leave
    ret
END_FUNC posix_path_nul_err

;; ============================================================================
;; posix_fs_decode_bytes(rdi = const uint8_t *data, rsi = size_t len)
;;   -> rax = owned PyStrObject* decoded via UTF-8 + PEP 383 surrogateescape
;;
;; Fast path: valid non-surrogate UTF-8 goes straight to str_new_heap with zero
;; extra allocation.  Any invalid byte 0x80..0xFF is mapped to WTF-8
;; U+DC80..U+DCFF (0xED, 0xB0|(b>>6), 0x80|(b&0x3F)).
;; Fails: 0
;; ============================================================================
PFD_DATA  equ 8
PFD_LEN   equ 16
PFD_BUF   equ 24
PFD_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
global posix_fs_decode_bytes
DEF_FUNC posix_fs_decode_bytes, PFD_FRAME
    push rbx
    push r12
    mov [rbp - PFD_DATA], rdi
    mov [rbp - PFD_LEN], rsi
    mov qword [rbp - PFD_BUF], 0

    xor ecx, ecx
.pfd_chk:
    cmp rcx, rsi
    jae .pfd_clean
    movzx eax, byte [rdi + rcx]
    cmp eax, 0x80
    jb .pfd_c1
    cmp eax, 0xC2
    jb .pfd_slow
    cmp eax, 0xDF
    jbe .pfd_c2
    cmp eax, 0xEF
    jbe .pfd_c3
    cmp eax, 0xF4
    ja .pfd_slow
    lea rdx, [rcx + 3]
    cmp rdx, rsi
    jae .pfd_slow
    movzx r8d, byte [rdi + rcx + 1]
    movzx r9d, byte [rdi + rcx + 2]
    movzx r10d, byte [rdi + rcx + 3]
    mov r11d, r8d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_slow
    mov r11d, r9d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_slow
    mov r11d, r10d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_slow
    cmp eax, 0xF0
    jne .pfd_c4_hi
    cmp r8d, 0x90
    jb .pfd_slow
.pfd_c4_hi:
    cmp eax, 0xF4
    jne .pfd_c4_ok
    cmp r8d, 0x8F
    ja .pfd_slow
.pfd_c4_ok:
    add rcx, 4
    jmp .pfd_chk
.pfd_c3:
    lea rdx, [rcx + 2]
    cmp rdx, rsi
    jae .pfd_slow
    movzx r8d, byte [rdi + rcx + 1]
    movzx r9d, byte [rdi + rcx + 2]
    mov r11d, r8d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_slow
    mov r11d, r9d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_slow
    cmp eax, 0xE0
    jne .pfd_c3_surr
    cmp r8d, 0xA0
    jb .pfd_slow
.pfd_c3_surr:
    cmp eax, 0xED
    jne .pfd_c3_ok
    cmp r8d, 0xA0
    jae .pfd_slow
.pfd_c3_ok:
    add rcx, 3
    jmp .pfd_chk
.pfd_c2:
    lea rdx, [rcx + 1]
    cmp rdx, rsi
    jae .pfd_slow
    movzx r8d, byte [rdi + rcx + 1]
    and r8d, 0xC0
    cmp r8d, 0x80
    jne .pfd_slow
    add rcx, 2
    jmp .pfd_chk
.pfd_c1:
    inc rcx
    jmp .pfd_chk

.pfd_clean:
    call str_new_heap
    pop r12
    pop rbx
    leave
    ret

.pfd_slow:
    lea rdi, [rsi + rsi*2 + 1]
    call ap_malloc
    mov [rbp - PFD_BUF], rax
    mov rbx, rax
    mov rdi, [rbp - PFD_DATA]
    mov rsi, [rbp - PFD_LEN]
    xor ecx, ecx
    xor r12d, r12d
.pfd_loop:
    cmp rcx, rsi
    jae .pfd_make
    movzx eax, byte [rdi + rcx]
    cmp eax, 0x80
    jb .pfd_emit1
    cmp eax, 0xC2
    jb .pfd_escape
    cmp eax, 0xDF
    jbe .pfd_try2
    cmp eax, 0xEF
    jbe .pfd_try3
    cmp eax, 0xF4
    ja .pfd_escape
    lea rdx, [rcx + 3]
    cmp rdx, rsi
    jae .pfd_escape
    movzx r8d, byte [rdi + rcx + 1]
    movzx r9d, byte [rdi + rcx + 2]
    movzx r10d, byte [rdi + rcx + 3]
    mov r11d, r8d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_escape
    mov r11d, r9d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_escape
    mov r11d, r10d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_escape
    cmp eax, 0xF0
    jne .pfd_t4_hi
    cmp r8d, 0x90
    jb .pfd_escape
.pfd_t4_hi:
    cmp eax, 0xF4
    jne .pfd_t4_ok
    cmp r8d, 0x8F
    ja .pfd_escape
.pfd_t4_ok:
    mov [rbx + r12], al
    mov [rbx + r12 + 1], r8b
    mov [rbx + r12 + 2], r9b
    mov [rbx + r12 + 3], r10b
    add r12, 4
    add rcx, 4
    jmp .pfd_loop
.pfd_try3:
    lea rdx, [rcx + 2]
    cmp rdx, rsi
    jae .pfd_escape
    movzx r8d, byte [rdi + rcx + 1]
    movzx r9d, byte [rdi + rcx + 2]
    mov r11d, r8d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_escape
    mov r11d, r9d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_escape
    cmp eax, 0xE0
    jne .pfd_t3_surr
    cmp r8d, 0xA0
    jb .pfd_escape
.pfd_t3_surr:
    cmp eax, 0xED
    jne .pfd_t3_ok
    cmp r8d, 0xA0
    jae .pfd_escape
.pfd_t3_ok:
    mov [rbx + r12], al
    mov [rbx + r12 + 1], r8b
    mov [rbx + r12 + 2], r9b
    add r12, 3
    add rcx, 3
    jmp .pfd_loop
.pfd_try2:
    lea rdx, [rcx + 1]
    cmp rdx, rsi
    jae .pfd_escape
    movzx r8d, byte [rdi + rcx + 1]
    mov r11d, r8d
    and r11d, 0xC0
    cmp r11d, 0x80
    jne .pfd_escape
    mov [rbx + r12], al
    mov [rbx + r12 + 1], r8b
    add r12, 2
    add rcx, 2
    jmp .pfd_loop
.pfd_emit1:
    mov [rbx + r12], al
    inc r12
    inc rcx
    jmp .pfd_loop
.pfd_escape:
    mov byte [rbx + r12], 0xED
    mov r8d, eax
    shr r8d, 6
    or r8d, 0xB0
    mov [rbx + r12 + 1], r8b
    and eax, 0x3F
    or eax, 0x80
    mov [rbx + r12 + 2], al
    add r12, 3
    inc rcx
    jmp .pfd_loop

.pfd_make:
    mov rdi, rbx
    mov rsi, r12
    call str_new_heap
    mov rbx, rax
    mov rdi, [rbp - PFD_BUF]
    call ap_free
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_fs_decode_bytes

;; ============================================================================
;; posix_fs_decode_ascii_bytes(rdi = const uint8_t *data, rsi = size_t len)
;;   -> rax = owned PyStrObject* decoded via ASCII + PEP 383 surrogateescape
;;
;; Fast path: pure ASCII goes straight to str_new_heap.
;; Slow path: bytes 0x80..0xFF map to WTF-8 U+DC80..U+DCFF.
;; Fails: 0
;; ============================================================================
PFDA_DATA  equ 8
PFDA_LEN   equ 16
PFDA_BUF   equ 24
PFDA_FRAME equ 32               ; + 2 pushes = 48, 16-aligned
global posix_fs_decode_ascii_bytes
DEF_FUNC posix_fs_decode_ascii_bytes, PFDA_FRAME
    push rbx
    push r12
    mov [rbp - PFDA_DATA], rdi
    mov [rbp - PFDA_LEN], rsi
    mov qword [rbp - PFDA_BUF], 0

    xor ecx, ecx
.pfda_chk:
    cmp rcx, rsi
    jae .pfda_clean
    test byte [rdi + rcx], 0x80
    jnz .pfda_slow
    inc rcx
    jmp .pfda_chk
.pfda_clean:
    call str_new_heap
    pop r12
    pop rbx
    leave
    ret

.pfda_slow:
    mov rax, rsi
    imul rax, rax, 3
    inc rax
    mov rdi, rax
    call ap_malloc
    test rax, rax
    jz .pfda_oom
    mov [rbp - PFDA_BUF], rax
    mov rbx, rax                ; out buf
    xor r12d, r12d              ; out len
    mov r9, [rbp - PFDA_DATA]
    mov r10, [rbp - PFDA_LEN]
    xor ecx, ecx
.pfda_loop:
    cmp rcx, r10
    jae .pfda_make
    movzx eax, byte [r9 + rcx]
    test al, 0x80
    jnz .pfda_escape
    mov [rbx + r12], al
    inc r12
    inc rcx
    jmp .pfda_loop
.pfda_escape:
    mov byte [rbx + r12], 0xED
    mov r8d, eax
    shr r8d, 6
    or r8d, 0xB0
    mov [rbx + r12 + 1], r8b
    and eax, 0x3F
    or eax, 0x80
    mov [rbx + r12 + 2], al
    add r12, 3
    inc rcx
    jmp .pfda_loop
.pfda_make:
    mov rdi, rbx
    mov rsi, r12
    call str_new_heap
    mov rbx, rax
    mov rdi, [rbp - PFDA_BUF]
    call ap_free
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.pfda_oom:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_fs_decode_ascii_bytes

;; ============================================================================
;; posix_path_normpath(rdi = args, rsi = nargs) -> rax = str or bytes or 0
;; Fails: 0
;; POSIX path normalization matching CPython's posix._path_normpath:
;; accepts str, bytes, or os.PathLike; preserves embedded NULs and leading '//';
;; collapses '///+' to '/', removes '.' and resolves '..'.
;; ============================================================================
PNP_VAL     equ 8
PNP_OWNED   equ 16
PNP_EXC     equ 24
PNP_ISBYTES equ 32
PNP_SRC     equ 40
PNP_LEN     equ 48
PNP_OUT     equ 56
PNP_SLASHES equ 64
PNP_DEPTH   equ 72
PNP_ORIG    equ 80
PNP_FRAME   equ 88              ; + 3 pushes = 112, 16-aligned
global posix_path_normpath
DEF_FUNC posix_path_normpath, PNP_FRAME
    push rbx
    push r12
    push r13
    NO_KEYWORDS_RET "_path_normpath() takes no keyword arguments", .pnp_fail_early
    cmp rsi, 1
    jne .pnp_arity

    mov rax, [rdi + ARG0]
    mov [rbp - PNP_VAL], rax
    mov [rbp - PNP_ORIG], rax
    mov qword [rbp - PNP_OWNED], 0

.pnp_classify:
    mov rdi, [rbp - PNP_VAL]
    V_TEST_PTR rdi, rax
    ja .pnp_bad_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .pnp_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .pnp_str
    IS_TYPE rax, bytes_type
    je .pnp_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .pnp_bytes

    cmp qword [rbp - PNP_OWNED], 0
    jne .pnp_bad_type
    CSTRING rsi, "__fspath__"
    DUNDER_EXC_SAVE [rbp - PNP_EXC]
    call dunder_call_1          ; err: 0, absent or raised
    test rax, rax
    jnz .pnp_got_fspath
    DUNDER_RAISED [rbp - PNP_EXC], .pnp_fail
    jmp .pnp_bad_type
.pnp_got_fspath:
    mov [rbp - PNP_VAL], rax
    V_TEST_PTR rax, rcx
    ja .pnp_classify
    mov [rbp - PNP_OWNED], rax
    jmp .pnp_classify

.pnp_str:
    mov qword [rbp - PNP_ISBYTES], 0
    mov rax, [rdi + PyStrObject.ob_size]
    lea rcx, [rdi + PyStrObject.data]
    jmp .pnp_have_buf
.pnp_bytes:
    mov qword [rbp - PNP_ISBYTES], 1
    mov rax, [rdi + PyBytesObject.ob_size]
    lea rcx, [rdi + PyBytesObject.data]
.pnp_have_buf:
    mov [rbp - PNP_LEN], rax
    mov [rbp - PNP_SRC], rcx

    ; Allocate output buffer (len + 4 bytes; normalized path <= max(len, 1))
    lea rdi, [rax + 4]
    call ap_malloc
    mov [rbp - PNP_OUT], rax

    mov rbx, [rbp - PNP_SRC]    ; rbx = src ptr
    mov r12, [rbp - PNP_LEN]    ; r12 = src len
    mov r13, rax                ; r13 = out ptr

    ; Count leading '/'
    xor ecx, ecx                ; rcx = input cursor i
.pnp_lead:
    cmp rcx, r12
    jae .pnp_lead_done
    cmp byte [rbx + rcx], '/'
    jne .pnp_lead_done
    inc rcx
    jmp .pnp_lead
.pnp_lead_done:
    ; POSIX: 0 -> 0, 1 -> 1, 2 -> 2, >=3 -> 1
    mov rax, rcx
    cmp rax, 3
    jb .pnp_slashes_ok
    mov eax, 1
.pnp_slashes_ok:
    mov [rbp - PNP_SLASHES], rax
    xor edx, edx                ; rdx = out_pos
    test rax, rax
    jz .pnp_loop_init
    mov byte [r13], '/'
    inc rdx
    cmp rax, 2
    jb .pnp_loop_init
    mov byte [r13 + 1], '/'
    inc rdx
.pnp_loop_init:
    mov qword [rbp - PNP_DEPTH], 0

.pnp_loop:
    ; Skip slashes
    cmp rcx, r12
    jae .pnp_finish
    cmp byte [rbx + rcx], '/'
    jne .pnp_comp
    inc rcx
    jmp .pnp_loop

.pnp_comp:
    mov r8, rcx                 ; r8 = component start
.pnp_scan_comp:
    cmp rcx, r12
    jae .pnp_comp_end
    cmp byte [rbx + rcx], '/'
    je .pnp_comp_end
    inc rcx
    jmp .pnp_scan_comp
.pnp_comp_end:
    mov r9, rcx
    sub r9, r8                  ; r9 = component len (> 0)
    cmp r9, 1
    jne .pnp_chk_dotdot
    cmp byte [rbx + r8], '.'
    je .pnp_loop                ; skip "."
    jmp .pnp_push_normal

.pnp_chk_dotdot:
    cmp r9, 2
    jne .pnp_push_normal
    cmp byte [rbx + r8], '.'
    jne .pnp_push_normal
    cmp byte [rbx + r8 + 1], '.'
    jne .pnp_push_normal
    ; Handle ".."
    cmp qword [rbp - PNP_DEPTH], 0
    jg .pnp_pop_normal
    cmp qword [rbp - PNP_SLASHES], 0
    jne .pnp_loop               ; above root: ignore
    ; Relative path with no normal component above: emit ".."
    test rdx, rdx
    jz .pnp_emit_dd
    mov byte [r13 + rdx], '/'
    inc rdx
.pnp_emit_dd:
    mov byte [r13 + rdx], '.'
    mov byte [r13 + rdx + 1], '.'
    add rdx, 2
    jmp .pnp_loop

.pnp_pop_normal:
    ; Scan backwards in out past top component to previous '/' or slashes
    mov r10, [rbp - PNP_SLASHES]
.pnp_pop_scan:
    cmp rdx, r10
    jbe .pnp_pop_done
    dec rdx
    cmp byte [r13 + rdx], '/'
    jne .pnp_pop_scan
    ; Stopped on separator '/': rdx now points at '/' (already stripped)
.pnp_pop_done:
    dec qword [rbp - PNP_DEPTH]
    jmp .pnp_loop

.pnp_push_normal:
    cmp rdx, [rbp - PNP_SLASHES]
    jbe .pnp_copy_comp
    mov byte [r13 + rdx], '/'
    inc rdx
.pnp_copy_comp:
    ; Copy r9 bytes from [rbx + r8] to [r13 + rdx]
    lea rdi, [rbx + r8]
    lea rsi, [r13 + rdx]
    xor r10d, r10d
.pnp_copy_byte:
    cmp r10, r9
    jae .pnp_copy_done
    mov al, [rdi + r10]
    mov [rsi + r10], al
    inc r10
    jmp .pnp_copy_byte
.pnp_copy_done:
    add rdx, r9
    inc qword [rbp - PNP_DEPTH]
    jmp .pnp_loop

.pnp_finish:
    test rdx, rdx
    jnz .pnp_build
    mov byte [r13], '.'
    mov edx, 1
.pnp_build:
    mov rdi, r13
    mov rsi, rdx
    cmp qword [rbp - PNP_ISBYTES], 0
    jne .pnp_mk_bytes
    call str_new_heap
    jmp .pnp_done_free
.pnp_mk_bytes:
    call bytes_from_data
.pnp_done_free:
    mov rbx, rax
    mov rdi, [rbp - PNP_OUT]
    call ap_free
    mov rdi, [rbp - PNP_OWNED]
    test rdi, rdi
    jz .pnp_ret
    call obj_decref
.pnp_ret:
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.pnp_arity:
    SET_EXC exc_TypeError_type, "_path_normpath() takes exactly 1 argument"
    jmp .pnp_fail_early
.pnp_bad_type:
    CSTRING rdi, "_path_normpath: path"
    mov esi, POSIX_PATH_KIND_PLAIN
    mov rdx, [rbp - PNP_ORIG]
    mov rcx, [rbp - PNP_VAL]
    call posix_path_type_err
.pnp_fail:
    mov rdi, [rbp - PNP_OWNED]
    test rdi, rdi
    jz .pnp_fail_early
    call obj_decref
.pnp_fail_early:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_path_normpath
