;; ============================================================================
;; posixio.asm -- scatter/gather I/O (readv/writev/preadv/pwritev), zero-copy
;; (splice/copy_file_range), and extended attributes (getxattr/setxattr/
;; removexattr/listxattr).
;; ============================================================================

%include "src/include/object.inc"
%include "src/include/macros.inc"
%include "attach.inc"
%include "posixpath.inc"
%include "src/include/threadstate.inc"
%include "src/include/interpstate.inc"
%include "src/include/value.inc"
%include "errno.inc"
%include "audit.inc"

extern posix_uint_arg
extern posix_path_fd_arg
extern posix_off_arg
extern posix_int_arg
extern audit_emit_typed
extern audit_posix_path_val
extern ap_memcpy

extern dict_set_str
extern list_new
extern list_append
extern str_from_cstr_heap
extern bytes_new
extern builtin_func_new
extern obj_decref
extern obj_as_index
extern obj_is_true
extern set_oserror
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type
extern str_data_cmp
extern ap_malloc
extern ap_free
extern posix_path_arg
extern get_iterator
extern call_iternext
extern bytes_like_ptr_len
extern fileio_writable_buffer
extern signal_run_pending
extern __errno_location

extern readv
extern writev
extern preadv2
extern pwritev2
extern splice
extern copy_file_range
extern getxattr
extern lgetxattr
extern fgetxattr
extern setxattr
extern lsetxattr
extern fsetxattr
extern removexattr
extern lremovexattr
extern fremovexattr
extern listxattr
extern llistxattr
extern flistxattr

PIO_IOV_MAX        equ 1024
PIO_SPLICE_MOVE    equ 1
PIO_SPLICE_NONBLK  equ 2
PIO_SPLICE_MORE    equ 4
PIO_XATTR_CREATE   equ 1
PIO_XATTR_REPLACE  equ 2
PIO_XATTR_SIZE_MAX equ 65536

section .text

;; ============================================================================
;; pio_iov_common(rdi = args, rsi = nargs, edx = mode) -> int or 0
;; mode: 0 = readv(fd, bufs)
;;       1 = writev(fd, bufs)
;;       2 = preadv(fd, bufs, offset, flags=0)
;;       3 = pwritev(fd, bufs, offset, flags=0)
;; Fails: 0
;; ============================================================================
IOV_MODE  equ 8
IOV_FD    equ 16
IOV_OFF   equ 24
IOV_FLAGS equ 32
IOV_ITER  equ 40
IOV_ARR   equ 48            ; struct iovec[cap] (16 bytes each)
IOV_REFS  equ 56            ; Value[cap] (owned buffer refs kept alive across syscall)
IOV_CNT   equ 64
IOV_CAP   equ 72
IOV_ARGS  equ 80
IOV_NARGS equ 88
IOV_FRAME equ 96            ; + 2 pushes = 112
DEF_FUNC_LOCAL pio_iov_common, IOV_FRAME
    push rbx
    push r12
    mov [rbp - IOV_MODE], rdx
    mov [rbp - IOV_ARGS], rdi
    mov [rbp - IOV_NARGS], rsi
    mov qword [rbp - IOV_OFF], 0
    mov qword [rbp - IOV_FLAGS], 0
    mov qword [rbp - IOV_ITER], 0
    mov qword [rbp - IOV_ARR], 0
    mov qword [rbp - IOV_REFS], 0
    mov qword [rbp - IOV_CNT], 0
    mov qword [rbp - IOV_CAP], 16

    ; Arity check
    test edx, 2
    jnz .iov_chk_p
    cmp rsi, 2
    jne .iov_argerr
    jmp .iov_parse_fd
.iov_chk_p:
    cmp rsi, 3
    jl .iov_argerr
    cmp rsi, 4
    jg .iov_argerr

.iov_parse_fd:
    mov rax, [rbp - IOV_ARGS]
    mov rdi, [rax]
    call posix_int_arg
    ERR_M1 .iov_fail
    mov [rbp - IOV_FD], rax

    ; If preadv/pwritev, parse offset and optional flags
    test qword [rbp - IOV_MODE], 2
    jz .iov_alloc
    mov rax, [rbp - IOV_ARGS]
    mov rdi, [rax + ARG2]
    call posix_off_arg
    ERR_M1 .iov_fail
    mov [rbp - IOV_OFF], rax
    cmp qword [rbp - IOV_NARGS], 4
    jl .iov_alloc
    mov rax, [rbp - IOV_ARGS]
    mov rdi, [rax + ARG3]
    call posix_int_arg
    ERR_M1 .iov_fail
    mov [rbp - IOV_FLAGS], rax

.iov_alloc:
    mov edi, 16 * 16
    call ap_malloc
    test rax, rax
    jz .iov_fail
    mov [rbp - IOV_ARR], rax
    mov edi, 16 * Py_buffer_size
    call ap_malloc
    test rax, rax
    jz .iov_fail
    mov [rbp - IOV_REFS], rax

    mov rax, [rbp - IOV_ARGS]
    mov rdi, [rax + ARG1]          ; buffers iterable
    call get_iterator
    ERR_NULL .iov_fail
    mov [rbp - IOV_ITER], rax
    mov r12, rax

.iov_loop:
    mov rdi, r12
    call call_iternext          ; err: checked at .iov_iter_done
    test rax, rax
    jz .iov_iter_done
    mov rbx, rax                ; owned buffer Value

    ; Grow arrays if needed (cap <= PIO_IOV_MAX)
    mov rcx, [rbp - IOV_CNT]
    cmp rcx, PIO_IOV_MAX
    jge .iov_too_many
    cmp rcx, [rbp - IOV_CAP]
    jl .iov_extract
    ; Double cap
    mov rax, [rbp - IOV_CAP]
    shl rax, 1
    cmp rax, PIO_IOV_MAX
    jle .iov_cap_ok
    mov rax, PIO_IOV_MAX
.iov_cap_ok:
    push rax
    sub rsp, 8
    mov rdi, rax
    shl rdi, 4                  ; * 16
    call ap_malloc
    test rax, rax
    jz .iov_grow_fail1
    mov rdi, rax
    mov rsi, [rbp - IOV_ARR]
    mov rcx, [rbp - IOV_CNT]
    shl rcx, 1                  ; qwords
    rep movsq
    push rax
    sub rsp, 8
    mov rdi, [rbp - IOV_ARR]
    call ap_free
    add rsp, 8
    pop rax
    mov [rbp - IOV_ARR], rax

    mov rdi, [rsp + 8]          ; new cap
    imul rdi, Py_buffer_size
    call ap_malloc
    test rax, rax
    jz .iov_grow_fail1
    mov rdi, rax
    mov rsi, [rbp - IOV_REFS]
    mov rcx, [rbp - IOV_CNT]
    imul rcx, Py_buffer_size / 8
    rep movsq
    push rax
    sub rsp, 8
    mov rdi, [rbp - IOV_REFS]
    call ap_free
    add rsp, 8
    pop rax
    mov [rbp - IOV_REFS], rax
    add rsp, 8
    pop rax
    mov [rbp - IOV_CAP], rax

.iov_extract:
    ; Compute &bufs[cnt] in rsi
    mov rcx, [rbp - IOV_CNT]
    imul rcx, Py_buffer_size
    mov rsi, [rbp - IOV_REFS]
    add rsi, rcx
    ; Acquire Py_buffer: writable for readv/preadv, PyBUF_SIMPLE for writev/pwritev
    test qword [rbp - IOV_MODE], 1
    jnz .iov_readable
    mov rdi, rbx
    call fileio_writable_buffer
    ERR_M1 .iov_item_fail
    jmp .iov_store
.iov_readable:
    mov rdi, rbx
    xor edx, edx                ; PyBUF_SIMPLE
    extern PyObject_GetBuffer
    call PyObject_GetBuffer
    ERR_M1 .iov_item_fail
.iov_store:
    mov rcx, [rbp - IOV_CNT]
    mov r8, rcx
    imul r8, Py_buffer_size
    add r8, [rbp - IOV_REFS]
    mov rax, [r8 + Py_buffer.buf]
    mov r10, [r8 + Py_buffer.len]
    shl rcx, 4
    mov rdx, [rbp - IOV_ARR]
    mov [rdx + rcx], rax
    mov [rdx + rcx + 8], r10
    inc qword [rbp - IOV_CNT]
    ; Py_buffer now owns a ref to the exporter; drop the iterator's ref
    mov rdi, rbx
    DECREF_V rdi, rcx
    jmp .iov_loop

.iov_grow_fail1:
    add rsp, 16
    jmp .iov_item_fail
.iov_too_many:
    SET_EXC exc_ValueError_type, "too many buffers"
.iov_item_fail:
    mov rdi, rbx
    DECREF_V rdi, rcx
    jmp .iov_fail

.iov_iter_done:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .iov_fail
    mov rdi, r12
    call obj_decref
    mov qword [rbp - IOV_ITER], 0

    ; Execute the I/O syscall with threads released (retry on EINTR)
.iov_retry:
    ALLOW_THREADS_BEGIN
    mov rax, [rbp - IOV_MODE]
    mov edi, [rbp - IOV_FD]
    mov rsi, [rbp - IOV_ARR]
    mov edx, [rbp - IOV_CNT]
    test rax, rax
    je .iov_call_r
    cmp rax, 1
    je .iov_call_w
    mov rcx, [rbp - IOV_OFF]
    mov r8d, [rbp - IOV_FLAGS]
    cmp rax, 2
    je .iov_call_pr
    call pwritev2
    jmp .iov_called
.iov_call_r:
    call readv
    jmp .iov_called
.iov_call_w:
    call writev
    jmp .iov_called
.iov_call_pr:
    call preadv2
.iov_called:
    mov r12, rax
    xor ebx, ebx
    test rax, rax
    jns .iov_no_err
    call __errno_location
    mov ebx, [rax]
.iov_no_err:
    ALLOW_THREADS_END

    test r12, r12
    jns .iov_ok
    cmp ebx, EINTR
    jne .iov_oserr
    call signal_run_pending     ; err: checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .iov_fail
    jmp .iov_retry

.iov_ok:
    call .iov_cleanup
    mov rdi, r12
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.iov_oserr:
    call .iov_cleanup
    mov edi, ebx
    xor esi, esi
    call set_oserror
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.iov_argerr:
    SET_EXC exc_TypeError_type, "invalid number of arguments"
.iov_fail:
    call .iov_cleanup
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.iov_cleanup:
    push rbx
    push r12
    sub rsp, 8
    mov rdi, [rbp - IOV_ITER]
    test rdi, rdi
    jz .ic_no_it
    call obj_decref
    mov qword [rbp - IOV_ITER], 0
.ic_no_it:
    mov rbx, [rbp - IOV_REFS]
    test rbx, rbx
    jz .ic_no_refs
    xor r12d, r12d
.ic_ref_loop:
    cmp r12, [rbp - IOV_CNT]
    jge .ic_free_refs
    mov rdi, r12
    imul rdi, Py_buffer_size
    add rdi, rbx
    extern PyBuffer_Release
    call PyBuffer_Release
    inc r12
    jmp .ic_ref_loop
.ic_free_refs:
    mov rdi, rbx
    call ap_free
    mov qword [rbp - IOV_REFS], 0
.ic_no_refs:
    mov rdi, [rbp - IOV_ARR]
    test rdi, rdi
    jz .ic_done
    call ap_free
    mov qword [rbp - IOV_ARR], 0
.ic_done:
    add rsp, 8
    pop r12
    pop rbx
    ret
END_FUNC pio_iov_common

;; pio_readv(rdi = args, rsi = nargs) -> int
DEF_FUNC_BARE_LOCAL pio_readv
    xor edx, edx
    jmp pio_iov_common
END_FUNC pio_readv

;; pio_writev(rdi = args, rsi = nargs) -> int
DEF_FUNC_BARE_LOCAL pio_writev
    mov edx, 1
    jmp pio_iov_common
END_FUNC pio_writev

;; pio_preadv(rdi = args, rsi = nargs) -> int
DEF_FUNC_BARE_LOCAL pio_preadv
    mov edx, 2
    jmp pio_iov_common
END_FUNC pio_preadv

;; pio_pwritev(rdi = args, rsi = nargs) -> int
DEF_FUNC_BARE_LOCAL pio_pwritev
    mov edx, 3
    jmp pio_iov_common
END_FUNC pio_pwritev

;; ============================================================================
;; pio_zerocopy_common(rdi = args, rsi = nargs, edx = is_cfr) -> int or 0
;; splice(src, dst, count, offset_src=None, offset_dst=None, flags=0)
;; copy_file_range(src, dst, count, offset_src=None, offset_dst=None)
;; Shared helper with edx = 0 (splice) or 1 (copy_file_range).
;; Fails: 0
;; ============================================================================
ZC_IS_CFR equ 8
ZC_ARGS   equ 16
ZC_NPOS   equ 24
ZC_KW     equ 32
ZC_SRC    equ 40
ZC_DST    equ 48
ZC_CNT    equ 56
ZC_OSRC_V equ 64            ; Value for offset_src (0 or None = NULL)
ZC_ODST_V equ 72            ; Value for offset_dst
ZC_FLG_V  equ 80            ; Value for flags
ZC_OSRC   equ 88            ; int64 off_in
ZC_ODST   equ 96            ; int64 off_out
ZC_OSRC_P equ 104           ; ptr or NULL
ZC_ODST_P equ 112           ; ptr or NULL
ZC_FLAGS  equ 120
ZC_FRAME  equ 128           ; + 2 pushes = 144
DEF_FUNC_LOCAL pio_zerocopy_common, ZC_FRAME
    push rbx
    push r12
    mov [rbp - ZC_IS_CFR], rdx
    mov [rbp - ZC_ARGS], rdi
    mov qword [rbp - ZC_OSRC_V], 0
    mov qword [rbp - ZC_ODST_V], 0
    mov qword [rbp - ZC_FLG_V], 0
    mov qword [rbp - ZC_OSRC_P], 0
    mov qword [rbp - ZC_ODST_P], 0
    mov qword [rbp - ZC_FLAGS], 0

    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - ZC_KW], rax
    mov rdx, rsi
    test rax, rax
    jz .zc_pos_check
    sub rdx, [rax + PyTupleObject.ob_size]
.zc_pos_check:
    mov [rbp - ZC_NPOS], rdx
    cmp rdx, 3
    jl .zc_argerr
    cmp qword [rbp - ZC_IS_CFR], 0
    jne .zc_max5
    cmp rdx, 6
    jg .zc_argerr
    jmp .zc_pos_opt
.zc_max5:
    cmp rdx, 5
    jg .zc_argerr

.zc_pos_opt:
    mov rax, [rbp - ZC_ARGS]
    cmp rdx, 4
    jl .zc_parse_kw
    mov rcx, [rax + ARG3]
    mov [rbp - ZC_OSRC_V], rcx
    cmp rdx, 5
    jl .zc_parse_kw
    mov rcx, [rax + ARG4]
    mov [rbp - ZC_ODST_V], rcx
    cmp rdx, 6
    jl .zc_parse_kw
    mov rcx, [rax + ARG5]
    mov [rbp - ZC_FLG_V], rcx

.zc_parse_kw:
    mov rax, [rbp - ZC_KW]
    test rax, rax
    jz .zc_convert
    mov r12, [rax + PyTupleObject.ob_size]
    xor ebx, ebx
.zc_kw_loop:
    cmp rbx, r12
    jge .zc_convert
    mov rax, [rbp - ZC_KW]
    mov rcx, [rax + PyTupleObject.ob_item]
    mov r8, [rcx + rbx*8]
    mov r9, [rbp - ZC_NPOS]
    add r9, rbx
    mov rax, [rbp - ZC_ARGS]
    mov r9, [rax + r9*8]

    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "offset_src"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .zc_k1
    mov [rbp - ZC_OSRC_V], r9
    jmp .zc_kw_next
.zc_k1:
    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "offset_dst"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .zc_k2
    mov [rbp - ZC_ODST_V], r9
    jmp .zc_kw_next
.zc_k2:
    cmp qword [rbp - ZC_IS_CFR], 0
    jne .zc_badkw
    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "flags"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .zc_badkw
    mov [rbp - ZC_FLG_V], r9
.zc_kw_next:
    inc rbx
    jmp .zc_kw_loop

.zc_convert:
    mov rax, [rbp - ZC_ARGS]
    mov rdi, [rax]
    call posix_int_arg
    ERR_M1 .zc_fail
    mov [rbp - ZC_SRC], rax

    mov rax, [rbp - ZC_ARGS]
    mov rdi, [rax + ARG1]
    call posix_int_arg
    ERR_M1 .zc_fail
    mov [rbp - ZC_DST], rax

    mov rax, [rbp - ZC_ARGS]
    mov rdi, [rax + ARG2]
    call obj_as_index
    ERR_M1 .zc_fail
    test rax, rax
    jl .zc_neg
    mov [rbp - ZC_CNT], rax

    mov rdi, [rbp - ZC_OSRC_V]
    test rdi, rdi
    jz .zc_no_osrc
    LOAD_NONE rax
    cmp rdi, rax
    je .zc_no_osrc
    call posix_off_arg
    ERR_M1 .zc_fail
    mov [rbp - ZC_OSRC], rax
    lea rax, [rbp - ZC_OSRC]
    mov [rbp - ZC_OSRC_P], rax
.zc_no_osrc:

    mov rdi, [rbp - ZC_ODST_V]
    test rdi, rdi
    jz .zc_no_odst
    LOAD_NONE rax
    cmp rdi, rax
    je .zc_no_odst
    call posix_off_arg
    ERR_M1 .zc_fail
    mov [rbp - ZC_ODST], rax
    lea rax, [rbp - ZC_ODST]
    mov [rbp - ZC_ODST_P], rax
.zc_no_odst:

    mov rdi, [rbp - ZC_FLG_V]
    test rdi, rdi
    jz .zc_retry
    call posix_uint_arg
    ERR_M1 .zc_fail
    mov [rbp - ZC_FLAGS], rax

.zc_retry:
    ALLOW_THREADS_BEGIN
    mov edi, [rbp - ZC_SRC]
    mov rsi, [rbp - ZC_OSRC_P]
    mov edx, [rbp - ZC_DST]
    mov rcx, [rbp - ZC_ODST_P]
    mov r8, [rbp - ZC_CNT]
    mov r9d, [rbp - ZC_FLAGS]
    cmp qword [rbp - ZC_IS_CFR], 0
    jne .zc_call_cfr
    call splice
    jmp .zc_called
.zc_call_cfr:
    xor r9d, r9d
    call copy_file_range
.zc_called:
    mov r12, rax
    xor ebx, ebx
    test rax, rax
    jns .zc_no_err
    call __errno_location
    mov ebx, [rax]
.zc_no_err:
    ALLOW_THREADS_END

    test r12, r12
    jns .zc_ok
    cmp ebx, EINTR
    jne .zc_oserr
    call signal_run_pending     ; err: checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .zc_fail
    jmp .zc_retry

.zc_ok:
    mov rdi, r12
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.zc_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .zc_fail
.zc_neg:
    SET_EXC exc_ValueError_type, "negative value for 'count' not allowed"
    jmp .zc_fail
.zc_badkw:
    SET_EXC exc_TypeError_type, "unexpected keyword argument"
    jmp .zc_fail
.zc_argerr:
    SET_EXC exc_TypeError_type, "invalid number of arguments"
.zc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pio_zerocopy_common

;; pio_splice(rdi = args, rsi = nargs) -> int
DEF_FUNC_BARE_LOCAL pio_splice
    xor edx, edx
    jmp pio_zerocopy_common
END_FUNC pio_splice

;; pio_copy_file_range(rdi = args, rsi = nargs) -> int
DEF_FUNC_BARE_LOCAL pio_copy_file_range
    mov edx, 1
    jmp pio_zerocopy_common
END_FUNC pio_copy_file_range

;; ============================================================================
;; Extended attributes: getxattr, setxattr, removexattr, listxattr
;; All accept path as str/bytes/PathLike OR int fd, and follow_symlinks=True.
;; ============================================================================
;; pio_parse_follow_kw(rdi = args, rsi = nargs) -> rax = npos, edx = follow, rcx = 0/-1
;; Fails: -1
PFK_FLW   equ 8
PFK_NPOS  equ 16
PFK_FRAME equ 32
DEF_FUNC_LOCAL pio_parse_follow_kw, PFK_FRAME
    push rbx
    push r12
    mov qword [rbp - PFK_FLW], 1
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - PFK_NPOS], rsi
    test rax, rax
    jz .pfk_ok
    mov rcx, [rax + PyTupleObject.ob_size]
    sub [rbp - PFK_NPOS], rcx
    cmp rcx, 1
    jne .pfk_badkw
    mov rdx, [rax + PyTupleObject.ob_item]
    mov r8, [rdx]
    mov rbx, rdi
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "follow_symlinks"
    call str_data_cmp
    test eax, eax
    jnz .pfk_badkw
    mov rax, [rbp - PFK_NPOS]
    mov rdi, [rbx + rax*8]
    call obj_is_true
    ERR_M1 .pfk_err
    mov [rbp - PFK_FLW], rax
.pfk_ok:
    mov rax, [rbp - PFK_NPOS]
    mov edx, [rbp - PFK_FLW]
    xor ecx, ecx
    pop r12
    pop rbx
    leave
    ret
.pfk_badkw:
    SET_EXC exc_TypeError_type, "unexpected keyword argument"
.pfk_err:
    mov rcx, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC pio_parse_follow_kw

;; pio_path_or_fd(rdi = Value, rsi = is_fd_out*, rdx = own_out*,
;;                rcx = "<func>: path", r8 = the accepted kinds)
;;   -> rax = cstr_or_fd, r8 = 0/-1
;; Fails: -1
POF_ISFD  equ 8
POF_OWN   equ 16
POF_WHO   equ 24
POF_KINDS equ 32
POF_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL pio_path_or_fd, POF_FRAME
    push rbx
    push r12
    mov [rbp - POF_ISFD], rsi
    mov [rbp - POF_OWN], rdx
    mov [rbp - POF_WHO], rcx
    mov [rbp - POF_KINDS], r8
    mov qword [rsi], 0
    mov qword [rdx], 0
    ; Integer immediate or int subclass -> fd
    mov rbx, rdi
    V_IS_INT rbx, rax
    jae .pof_int
    V_TEST_PTR rbx, rax
    ja .pof_path
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .pof_int
.pof_path:
    mov rdi, rbx
    mov rsi, [rbp - POF_WHO]
    mov rdx, [rbp - POF_KINDS]
    call posix_path_arg
    ERR_NULL .pof_err
    mov rcx, [rbp - POF_OWN]
    mov [rcx], rdx
    xor r8d, r8d
    pop r12
    pop rbx
    leave
    ret
.pof_int:
    mov rdi, rbx
    call posix_path_fd_arg
    ERR_M1 .pof_err
    mov rcx, [rbp - POF_ISFD]
    mov qword [rcx], 1
    xor r8d, r8d
    pop r12
    pop rbx
    leave
    ret
.pof_err:
    mov r8, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC pio_path_or_fd

;; getxattr(path, attribute, *, follow_symlinks=True) -> bytes
XA_PATH   equ 8
XA_ISFD   equ 16
XA_POWN   equ 24
XA_ATTR   equ 32
XA_AOWN   equ 40
XA_FLW    equ 48
XA_BUF    equ 56
XA_SZ     equ 64
XA_ARGS   equ 72
XA_VAL    equ 80
XA_VLEN   equ 88
XA_FLAGS  equ 96
XA_FRAME  equ 112           ; + 2 pushes = 128
DEF_FUNC_LOCAL pio_getxattr, XA_FRAME
    push rbx
    push r12
    mov [rbp - XA_ARGS], rdi
    mov qword [rbp - XA_POWN], 0
    mov qword [rbp - XA_AOWN], 0
    mov qword [rbp - XA_BUF], 0
    call pio_parse_follow_kw    ; err: rcx == -1 checked below
    test rcx, rcx
    jnz .gxa_fail
    cmp rax, 2
    jne .gxa_argerr
    mov [rbp - XA_FLW], rdx

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax]
    lea rsi, [rbp - XA_ISFD]
    lea rdx, [rbp - XA_POWN]
    CSTRING rcx, "getxattr: path"
    mov r8d, POSIX_PATH_KIND_FD
    call pio_path_or_fd         ; err: r8 == -1 checked below
    test r8, r8
    jnz .gxa_fail
    mov [rbp - XA_PATH], rax

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax + 8]
    CSTRING rsi, "getxattr: attribute"
    xor edx, edx
    call posix_path_arg
    ERR_NULL .gxa_fail
    mov [rbp - XA_ATTR], rax
    mov [rbp - XA_AOWN], rdx

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax]
    mov rsi, [rbp - XA_POWN]
    call audit_posix_path_val
    mov rbx, rax
    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax + 8]
    mov rsi, [rbp - XA_AOWN]
    call audit_posix_path_val
    mov rcx, rax
    mov rdx, rbx
    CSTRING rdi, "os.getxattr"
    mov esi, AUDIT_D2(AUDIT_T_OBJ, AUDIT_T_OBJ)
    call audit_emit_typed
    ERR_M1 .gxa_fail

    ; Query size first, then allocate and read (with ERANGE retry)
    mov qword [rbp - XA_SZ], 0
.gxa_query:
    mov rdi, [rbp - XA_PATH]
    mov rsi, [rbp - XA_ATTR]
    mov rdx, [rbp - XA_BUF]
    mov rcx, [rbp - XA_SZ]
    cmp qword [rbp - XA_ISFD], 0
    jne .gxa_call_f
    cmp qword [rbp - XA_FLW], 0
    je .gxa_call_l
    call getxattr
    jmp .gxa_res
.gxa_call_l:
    call lgetxattr
    jmp .gxa_res
.gxa_call_f:
    call fgetxattr
.gxa_res:
    test rax, rax
    js .gxa_err
    cmp qword [rbp - XA_BUF], 0
    jne .gxa_have
    ; Got needed size in rax
    mov [rbp - XA_SZ], rax
    mov rdi, rax
    test rdi, rdi
    jnz .gxa_alloc
    mov edi, 1
.gxa_alloc:
    call ap_malloc
    test rax, rax
    jz .gxa_fail
    mov [rbp - XA_BUF], rax
    jmp .gxa_query

.gxa_have:
    mov r12, rax
    mov rdi, r12
    call bytes_new
    mov rbx, rax
    test rbx, rbx
    jz .gxa_fail
    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - XA_BUF]
    mov rcx, r12
    rep movsb
    call .gxa_cleanup
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.gxa_err:
    call __errno_location
    mov ebx, [rax]
    cmp ebx, ERANGE
    jne .gxa_oserr
    cmp qword [rbp - XA_BUF], 0
    je .gxa_oserr
    mov rdi, [rbp - XA_BUF]
    call ap_free
    mov qword [rbp - XA_BUF], 0
    mov qword [rbp - XA_SZ], 0
    jmp .gxa_query
.gxa_oserr:
    call .gxa_cleanup
    mov edi, ebx
    mov rax, [rbp - XA_ARGS]
    mov rsi, [rax]
    call set_oserror
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.gxa_argerr:
    SET_EXC exc_TypeError_type, "getxattr() takes 2 positional arguments"
.gxa_fail:
    call .gxa_cleanup
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.gxa_cleanup:
    sub rsp, 8
    mov rdi, [rbp - XA_BUF]
    test rdi, rdi
    jz .gxac_1
    call ap_free
    mov qword [rbp - XA_BUF], 0
.gxac_1:
    mov rdi, [rbp - XA_POWN]
    test rdi, rdi
    jz .gxac_2
    call obj_decref
    mov qword [rbp - XA_POWN], 0
.gxac_2:
    mov rdi, [rbp - XA_AOWN]
    test rdi, rdi
    jz .gxac_done
    call obj_decref
    mov qword [rbp - XA_AOWN], 0
.gxac_done:
    add rsp, 8
    ret
END_FUNC pio_getxattr

;; setxattr(path, attribute, value, flags=0, *, follow_symlinks=True) -> None
DEF_FUNC_LOCAL pio_setxattr, XA_FRAME
    push rbx
    push r12
    mov [rbp - XA_ARGS], rdi
    mov qword [rbp - XA_POWN], 0
    mov qword [rbp - XA_AOWN], 0
    mov qword [rbp - XA_FLAGS], 0
    call pio_parse_follow_kw    ; err: rcx == -1 checked below
    test rcx, rcx
    jnz .sxa_fail
    cmp rax, 3
    jl .sxa_argerr
    cmp rax, 4
    jg .sxa_argerr
    mov r12, rax
    mov [rbp - XA_FLW], rdx

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax]
    lea rsi, [rbp - XA_ISFD]
    lea rdx, [rbp - XA_POWN]
    CSTRING rcx, "setxattr: path"
    mov r8d, POSIX_PATH_KIND_FD
    call pio_path_or_fd         ; err: r8 == -1 checked below
    test r8, r8
    jnz .sxa_fail
    mov [rbp - XA_PATH], rax

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax + 8]
    CSTRING rsi, "setxattr: attribute"
    xor edx, edx
    call posix_path_arg
    ERR_NULL .sxa_fail
    mov [rbp - XA_ATTR], rax
    mov [rbp - XA_AOWN], rdx

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax + 16]
    call bytes_like_ptr_len
    test ecx, ecx
    jz .sxa_badval
    mov [rbp - XA_VAL], rax
    mov [rbp - XA_VLEN], r10

    cmp r12, 4
    jl .sxa_do
    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax + 24]
    call posix_int_arg
    ERR_M1 .sxa_fail
    mov [rbp - XA_FLAGS], rax

.sxa_do:
    INTERP_GET rax, audit_count
    test rax, rax
    je .sxa_no_audit
    mov rdi, [rbp - XA_VLEN]
    call bytes_new
    push rax
    sub rsp, 8
    mov rdx, [rbp - XA_VLEN]
    test rdx, rdx
    jz .sxa_aud_copied
    lea rdi, [rax + PyBytesObject.data]
    mov rsi, [rbp - XA_VAL]
    call ap_memcpy
.sxa_aud_copied:
    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax]
    mov rsi, [rbp - XA_POWN]
    call audit_posix_path_val
    mov rbx, rax
    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax + 8]
    mov rsi, [rbp - XA_AOWN]
    call audit_posix_path_val
    mov rcx, rax
    mov rdx, rbx
    CSTRING rdi, "os.setxattr"
    mov esi, AUDIT_D4(AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_INT)
    mov r8, [rsp + 8]
    movsxd r9, dword [rbp - XA_FLAGS]
    call audit_emit_typed       ; err: tested below after decref
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref
    test rbx, rbx
    js .sxa_fail
.sxa_no_audit:
    mov rdi, [rbp - XA_PATH]
    mov rsi, [rbp - XA_ATTR]
    mov rdx, [rbp - XA_VAL]
    mov rcx, [rbp - XA_VLEN]
    mov r8d, [rbp - XA_FLAGS]
    cmp qword [rbp - XA_ISFD], 0
    jne .sxa_call_f
    cmp qword [rbp - XA_FLW], 0
    je .sxa_call_l
    call setxattr
    jmp .sxa_res
.sxa_call_l:
    call lsetxattr
    jmp .sxa_res
.sxa_call_f:
    call fsetxattr
.sxa_res:
    mov ebx, eax
    mov rdi, [rbp - XA_POWN]
    test rdi, rdi
    jz .sxa_c1
    call obj_decref
.sxa_c1:
    mov rdi, [rbp - XA_AOWN]
    test rdi, rdi
    jz .sxa_c2
    call obj_decref
.sxa_c2:
    test ebx, ebx
    js .sxa_err
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.sxa_err:
    call __errno_location
    mov edi, [rax]
    mov rax, [rbp - XA_ARGS]
    mov rsi, [rax]
    call set_oserror
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.sxa_badval:
    SET_EXC exc_TypeError_type, "a bytes-like object is required"
    jmp .sxa_fail
.sxa_argerr:
    SET_EXC exc_TypeError_type, "setxattr() takes 3 or 4 positional arguments"
.sxa_fail:
    mov rdi, [rbp - XA_POWN]
    test rdi, rdi
    jz .sxa_fc1
    call obj_decref
.sxa_fc1:
    mov rdi, [rbp - XA_AOWN]
    test rdi, rdi
    jz .sxa_fc2
    call obj_decref
.sxa_fc2:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC pio_setxattr

;; removexattr(path, attribute, *, follow_symlinks=True) -> None
DEF_FUNC_LOCAL pio_removexattr, XA_FRAME
    push rbx
    push r12
    mov [rbp - XA_ARGS], rdi
    mov qword [rbp - XA_POWN], 0
    mov qword [rbp - XA_AOWN], 0
    call pio_parse_follow_kw    ; err: rcx == -1 checked below
    test rcx, rcx
    jnz .rxa_fail
    cmp rax, 2
    jne .rxa_argerr
    mov [rbp - XA_FLW], rdx

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax]
    lea rsi, [rbp - XA_ISFD]
    lea rdx, [rbp - XA_POWN]
    CSTRING rcx, "removexattr: path"
    mov r8d, POSIX_PATH_KIND_FD
    call pio_path_or_fd         ; err: r8 == -1 checked below
    test r8, r8
    jnz .rxa_fail
    mov [rbp - XA_PATH], rax

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax + 8]
    CSTRING rsi, "removexattr: attribute"
    xor edx, edx
    call posix_path_arg
    ERR_NULL .rxa_fail
    mov [rbp - XA_ATTR], rax
    mov [rbp - XA_AOWN], rdx

    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax]
    mov rsi, [rbp - XA_POWN]
    call audit_posix_path_val
    mov rbx, rax
    mov rax, [rbp - XA_ARGS]
    mov rdi, [rax + 8]
    mov rsi, [rbp - XA_AOWN]
    call audit_posix_path_val
    mov rcx, rax
    mov rdx, rbx
    CSTRING rdi, "os.removexattr"
    mov esi, AUDIT_D2(AUDIT_T_OBJ, AUDIT_T_OBJ)
    call audit_emit_typed
    ERR_M1 .rxa_fail

    mov rdi, [rbp - XA_PATH]
    mov rsi, [rbp - XA_ATTR]
    cmp qword [rbp - XA_ISFD], 0
    jne .rxa_call_f
    cmp qword [rbp - XA_FLW], 0
    je .rxa_call_l
    call removexattr
    jmp .rxa_res
.rxa_call_l:
    call lremovexattr
    jmp .rxa_res
.rxa_call_f:
    call fremovexattr
.rxa_res:
    mov ebx, eax
    mov rdi, [rbp - XA_POWN]
    test rdi, rdi
    jz .rxa_c1
    call obj_decref
.rxa_c1:
    mov rdi, [rbp - XA_AOWN]
    test rdi, rdi
    jz .rxa_c2
    call obj_decref
.rxa_c2:
    test ebx, ebx
    js .rxa_err
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.rxa_err:
    call __errno_location
    mov edi, [rax]
    mov rax, [rbp - XA_ARGS]
    mov rsi, [rax]
    call set_oserror
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.rxa_argerr:
    SET_EXC exc_TypeError_type, "removexattr() takes 2 positional arguments"
.rxa_fail:
    mov rdi, [rbp - XA_POWN]
    test rdi, rdi
    jz .rxa_fc1
    call obj_decref
.rxa_fc1:
    mov rdi, [rbp - XA_AOWN]
    test rdi, rdi
    jz .rxa_fc2
    call obj_decref
.rxa_fc2:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC pio_removexattr

;; listxattr(path=None, *, follow_symlinks=True) -> list of str
DEF_FUNC_LOCAL pio_listxattr, XA_FRAME
    push rbx
    push r12
    mov [rbp - XA_ARGS], rdi
    mov qword [rbp - XA_POWN], 0
    mov qword [rbp - XA_BUF], 0
    mov qword [rbp - XA_ISFD], 0
    mov qword [rbp - XA_FLAGS], 0
    call pio_parse_follow_kw    ; err: rcx == -1 checked below
    test rcx, rcx
    jnz .lxa_fail
    cmp rax, 1
    jg .lxa_argerr
    mov [rbp - XA_FLW], rdx

    test rax, rax
    jz .lxa_dot
    mov rcx, [rbp - XA_ARGS]
    mov rdi, [rcx]
    LOAD_NONE r8
    cmp rdi, r8
    je .lxa_dot
    mov [rbp - XA_FLAGS], rdi
    lea rsi, [rbp - XA_ISFD]
    lea rdx, [rbp - XA_POWN]
    CSTRING rcx, "listxattr: path"
    mov r8d, POSIX_PATH_KIND_FD_NONE
    call pio_path_or_fd         ; err: r8 == -1 checked below
    test r8, r8
    jnz .lxa_fail
    mov [rbp - XA_PATH], rax
    jmp .lxa_query_init
.lxa_dot:
    CSTRING rax, "."
    mov [rbp - XA_PATH], rax

.lxa_query_init:
    mov rdi, [rbp - XA_FLAGS]
    test rdi, rdi
    jz .lxa_aud_none
    mov rsi, [rbp - XA_POWN]
    call audit_posix_path_val
    mov rdx, rax
    jmp .lxa_aud_go
.lxa_aud_none:
    LOAD_NONE rdx
.lxa_aud_go:
    CSTRING rdi, "os.listxattr"
    mov esi, AUDIT_D1(AUDIT_T_OBJ)
    call audit_emit_typed
    ERR_M1 .lxa_fail
    mov qword [rbp - XA_SZ], 0
.lxa_query:
    mov rdi, [rbp - XA_PATH]
    mov rsi, [rbp - XA_BUF]
    mov rdx, [rbp - XA_SZ]
    cmp qword [rbp - XA_ISFD], 0
    jne .lxa_call_f
    cmp qword [rbp - XA_FLW], 0
    je .lxa_call_l
    call listxattr
    jmp .lxa_res
.lxa_call_l:
    call llistxattr
    jmp .lxa_res
.lxa_call_f:
    call flistxattr
.lxa_res:
    test rax, rax
    js .lxa_err
    cmp qword [rbp - XA_BUF], 0
    jne .lxa_have
    mov [rbp - XA_SZ], rax
    test rax, rax
    jz .lxa_empty
    mov rdi, rax
    call ap_malloc
    test rax, rax
    jz .lxa_fail
    mov [rbp - XA_BUF], rax
    jmp .lxa_query

.lxa_empty:
    call .lxa_cleanup
    xor edi, edi
    call list_new
    pop r12
    pop rbx
    leave
    ret

.lxa_have:
    ; Parse NUL-separated names in [XA_BUF .. XA_BUF + rax) into Python list of str
    mov [rbp - XA_VLEN], rax
    xor edi, edi
    call list_new
    test rax, rax
    jz .lxa_fail
    mov [rbp - XA_VAL], rax
    mov rbx, [rbp - XA_BUF]
    mov r12, rbx
    add r12, [rbp - XA_VLEN]
.lxa_split:
    cmp rbx, r12
    jge .lxa_split_done
    mov rdi, rbx
    call str_from_cstr_heap
    test rax, rax
    jz .lxa_list_fail
    push rax
    push rax
    mov rdi, [rbp - XA_VAL]
    mov rsi, rax
    call list_append            ; err: OOM-only on plain list
    pop rdi
    pop rax
    call obj_decref
.lxa_adv:
    cmp rbx, r12
    jge .lxa_split_done
    cmp byte [rbx], 0
    je .lxa_adv_nul
    inc rbx
    jmp .lxa_adv
.lxa_adv_nul:
    inc rbx
    jmp .lxa_split
.lxa_split_done:
    call .lxa_cleanup
    mov rax, [rbp - XA_VAL]
    pop r12
    pop rbx
    leave
    ret
.lxa_list_fail:
    mov rdi, [rbp - XA_VAL]
    call obj_decref
    jmp .lxa_fail
.lxa_err:
    call __errno_location
    mov ebx, [rax]
    cmp ebx, ERANGE
    jne .lxa_oserr
    cmp qword [rbp - XA_BUF], 0
    je .lxa_oserr
    mov rdi, [rbp - XA_BUF]
    call ap_free
    mov qword [rbp - XA_BUF], 0
    mov qword [rbp - XA_SZ], 0
    jmp .lxa_query
.lxa_oserr:
    call .lxa_cleanup
    mov edi, ebx
    mov rsi, [rbp - XA_FLAGS]
    call set_oserror
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.lxa_argerr:
    SET_EXC exc_TypeError_type, "listxattr() takes at most 1 positional argument"
.lxa_fail:
    call .lxa_cleanup
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.lxa_cleanup:
    sub rsp, 8
    mov rdi, [rbp - XA_BUF]
    test rdi, rdi
    jz .lxac_1
    call ap_free
    mov qword [rbp - XA_BUF], 0
.lxac_1:
    mov rdi, [rbp - XA_POWN]
    test rdi, rdi
    jz .lxac_done
    call obj_decref
    mov qword [rbp - XA_POWN], 0
.lxac_done:
    add rsp, 8
    ret
END_FUNC pio_listxattr

;; ============================================================================
;; posixio_register(rdi = posix module dict) -> void
;; ============================================================================
PIOR_ENT   equ 8
PIOR_KEY   equ 16
PIOR_FRAME equ 16           ; + 2 pushes = 32
global posixio_register
DEF_FUNC posixio_register, PIOR_FRAME
    push r12
    push rbx
    mov r12, rdi

    MODULE_ADD_FUNC pio_readv,           pio_n_readv
    MODULE_ADD_FUNC pio_writev,          pio_n_writev
    MODULE_ADD_FUNC pio_preadv,          pio_n_preadv
    MODULE_ADD_FUNC pio_pwritev,         pio_n_pwritev
    MODULE_ADD_FUNC_KW pio_splice,          pio_n_splice
    MODULE_ADD_FUNC_KW pio_copy_file_range, pio_n_copy_file_range
    MODULE_ADD_FUNC_KW pio_getxattr,        pio_n_getxattr
    MODULE_ADD_FUNC_KW pio_setxattr,        pio_n_setxattr
    MODULE_ADD_FUNC_KW pio_removexattr,     pio_n_removexattr
    MODULE_ADD_FUNC_KW pio_listxattr,       pio_n_listxattr

    lea rbx, [rel pio_consts]
.pior_loop:
    mov rax, [rbx]
    test rax, rax
    jz .pior_done
    mov rdi, [rbx + 8]
    V_PACK_I64 rdi, rcx
    mov [rbp - PIOR_ENT], rdi
    mov rdi, [rbx]
    call str_from_cstr_heap
    test rax, rax
    jz .pior_next
    mov [rbp - PIOR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PIOR_ENT]
    call dict_set_str
    mov rax, [rbp - PIOR_ENT]
    DECREF_V rax, rcx
    mov rdi, [rbp - PIOR_KEY]
    call obj_decref
.pior_next:
    add rbx, 16
    jmp .pior_loop
.pior_done:
    pop rbx
    pop r12
    leave
    ret
END_FUNC posixio_register

section .rodata
pio_n_readv:           db "readv", 0
pio_n_writev:          db "writev", 0
pio_n_preadv:          db "preadv", 0
pio_n_pwritev:         db "pwritev", 0
pio_n_splice:          db "splice", 0
pio_n_copy_file_range: db "copy_file_range", 0
pio_n_getxattr:        db "getxattr", 0
pio_n_setxattr:        db "setxattr", 0
pio_n_removexattr:     db "removexattr", 0
pio_n_listxattr:       db "listxattr", 0

pio_c_SPLICE_MOVE:     db "SPLICE_F_MOVE", 0
pio_c_SPLICE_NONBLK:   db "SPLICE_F_NONBLOCK", 0
pio_c_SPLICE_MORE:     db "SPLICE_F_MORE", 0
pio_c_XATTR_CREATE:    db "XATTR_CREATE", 0
pio_c_XATTR_REPLACE:   db "XATTR_REPLACE", 0
pio_c_XATTR_SIZE_MAX:  db "XATTR_SIZE_MAX", 0

align 8
pio_consts:
    dq pio_c_SPLICE_MOVE,    PIO_SPLICE_MOVE
    dq pio_c_SPLICE_NONBLK,  PIO_SPLICE_NONBLK
    dq pio_c_SPLICE_MORE,    PIO_SPLICE_MORE
    dq pio_c_XATTR_CREATE,   PIO_XATTR_CREATE
    dq pio_c_XATTR_REPLACE,  PIO_XATTR_REPLACE
    dq pio_c_XATTR_SIZE_MAX, PIO_XATTR_SIZE_MAX
    dq 0, 0
