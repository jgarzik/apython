; fileobj.asm - File-like object type for sys.stdout/stderr/stdin
; Provides write/flush/fileno/isatty/readable/writable/seekable/close methods

%include "macros.inc"
%include "object.inc"
%include "gil.inc"
%include "threadstate.inc"
extern ap_malloc
extern ap_free
extern obj_decref
extern obj_dealloc
extern str_from_cstr
extern str_from_cstr_heap
extern str_type
extern int_from_i64
extern none_singleton
extern bool_true
extern bool_false
extern type_type
extern sys_write
extern sys_close
extern ap_memcpy
extern builtin_func_new

;; ============================================================================
;; fileobj_new(int fd, const char *name_cstr, const char *mode_cstr) -> PyFileObject*
;; ============================================================================
DEF_FUNC fileobj_new, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi                ; fd
    mov r12, rsi                ; name_cstr
    mov r13, rdx                ; mode_cstr

    ; Allocate PyFileObject
    mov edi, PyFileObject_size
    call ap_malloc
    mov rdi, rax
    push rdi                    ; save obj

    ; Fill header
    INIT_OBJ_RC rdi
    lea rax, [rel file_type]
    mov [rdi + PyObject.ob_type], rax
    mov [rdi + PyFileObject.file_fd], rbx
    mov qword [rdi + PyFileObject.file_len], 0
    mov qword [rdi + PyFileObject.file_binary], 0
    mov qword [rdi + PyFileObject.file_closed], 0

    ; Block-buffered when it is not a terminal, which is CPython's rule and
    ; the only one that is observable: a terminal wants each line as it is
    ; produced, and a pipe or a file wants whole blocks.  stderr is never
    ; buffered -- CPython's is line-buffered and everything written to it is
    ; already a whole line -- so the interleaving a program sees through a
    ; pipe is stderr first and stdout at the end, which is what CPython
    ; shows and what this did not.
    mov qword [rdi + PyFileObject.file_buffered], 0
    cmp rbx, 1
    jne .fn_unbuffered
    push rdi
    mov rdi, rbx
    call fileobj_fd_isatty
    pop rdi
    test eax, eax
    jnz .fn_unbuffered
    mov qword [rdi + PyFileObject.file_buffered], 1
.fn_unbuffered:

    ; Create name string (heap — stored in single-qword struct field)
    mov rdi, r12
    call str_from_cstr_heap
    mov rdi, [rsp]
    mov [rdi + PyFileObject.file_name], rax

    ; Create mode string (heap — stored in single-qword struct field)
    mov rdi, r13
    call str_from_cstr_heap
    mov rdi, [rsp]
    mov [rdi + PyFileObject.file_mode], rax

    pop rax                     ; return obj
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fileobj_new

;; ============================================================================
;; fileobj_dealloc(rdi = PyFileObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL fileobj_dealloc, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF name
    mov rdi, [rbx + PyFileObject.file_name]
    test rdi, rdi
    jz .no_name
    call obj_decref
.no_name:
    ; DECREF mode
    mov rdi, [rbx + PyFileObject.file_mode]
    test rdi, rdi
    jz .no_mode
    call obj_decref
.no_mode:
    mov rdi, rbx
    call ap_free

    pop rbx
    leave
    ret
END_FUNC fileobj_dealloc

;; ============================================================================
;; fileobj_repr(PyObject *self) -> PyObject*
;; Returns "<_io.TextIOWrapper name='<stdout>' mode='w' encoding='utf-8'>"
;; Simplified: just return the name
;; ============================================================================
DEF_FUNC_LOCAL fileobj_repr
    mov rax, [rdi + PyFileObject.file_name]
    test rax, rax
    jz .fallback
    INCREF rax
    leave
    ret
.fallback:
    lea rdi, [rel fileobj_repr_str]
    call str_from_cstr
    leave
    ret
END_FUNC fileobj_repr

;; ============================================================================
;; fileobj_write(PyObject **args, int64_t nargs) -> rax = Value
;; write(str) -> int (char count)
;; args[0] = self (file obj), args[1] = str to write
;; Called as a builtin method via tp_dict dispatch
;; ============================================================================
DEF_FUNC fileobj_write
    cmp rsi, 2
    jl .write_error
    push rdi
    push rsi
    mov rdi, [rdi]
    call fileobj_check_open
    ERR_M1 .closed
    pop rsi
    pop rdi

    ; rdi = args array, rsi = nargs
    ; args[0] = self (file obj), args[1] = string to write
    mov rax, rdi                ; rax = args
    mov rdi, [rax]              ; rdi = self (file obj)
    mov rsi, [rax + 8]        ; rsi = the string argument Value
    V_UNPACK rsi, r9       ; args[1]

    ; The data pointer is taken below, so the argument has to be a str: an
    ; immediate's payload is not an address, and nothing else carries its
    ; text at PyStrObject.data.  write(5) read and emitted wild memory.
    cmp r9d, TAG_PTR
    jne .write_type_error
    mov rcx, [rsi + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .write_type_error

    ; Heap string: get data + length
    lea rdx, [rsi + PyStrObject.data]
    mov r8, [rsi + PyStrObject.ob_size]

    push r8                     ; save length for return
    mov rsi, rdx                ; buf
    mov rdx, r8                 ; len
    call fileobj_emit           ; rdi = self, rsi = buf, rdx = len
    pop rdi                     ; length
    test rax, rax
    js .write_failed

    ; Return char count as int
    call int_from_i64
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret

.write_failed:
    ; CPython's sys.stdout.write raises when the underlying write actually
    ; happens, and answers the count when the text only reached the buffer --
    ; which is exactly what propagating fileobj_emit gives, since a buffered
    ; write reports 0.
    neg eax
    mov edi, eax
    xor esi, esi
    extern set_oserror
    call set_oserror
    RET_NULL
    leave
    ret

.write_error:
    extern exc_TypeError_type
    SET_EXC exc_TypeError_type, "write() takes exactly 1 argument"
    leave
    ret

.write_type_error:
    SET_EXC exc_TypeError_type, "write() argument must be str"
.closed:                        ; the ValueError is pending
    xor eax, eax
    leave
    ret
END_FUNC fileobj_write

;; ============================================================================
;; fileobj_write_all(rdi = fd, rsi = buf, rdx = length) -> rax = 0, or -errno
;;
;; write(2) is entitled to write less than it was asked, and the three writers
;; below each discarded the count: a short write dropped the tail in silence.
;; EINTR is already retried inside sys_write; this loops over progress.
;;
;; A zero-byte return for a non-zero length cannot happen on a blocking
;; descriptor, and would spin for ever if it did, so it is reported as EIO.
;; ============================================================================
EIO equ 5
FWA_FD    equ 8
FWA_BUF   equ 16
FWA_LEN   equ 24
FWA_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL fileobj_write_all, FWA_FRAME
    mov [rbp - FWA_FD], rdi
    mov [rbp - FWA_BUF], rsi
    mov [rbp - FWA_LEN], rdx
.fwa_loop:
    cmp qword [rbp - FWA_LEN], 0
    jle .fwa_done
    mov rdi, [rbp - FWA_FD]
    mov rsi, [rbp - FWA_BUF]
    mov rdx, [rbp - FWA_LEN]
    BLOCKING_CALL sys_write
    test rax, rax
    js .fwa_out                 ; rax is already -errno
    jz .fwa_stalled
    add [rbp - FWA_BUF], rax
    sub [rbp - FWA_LEN], rax
    jmp .fwa_loop
.fwa_done:
    xor eax, eax
.fwa_out:
    leave
    ret
.fwa_stalled:
    mov eax, -EIO
    leave
    ret
END_FUNC fileobj_write_all

;; ============================================================================
;; fileobj_emit(rdi = self, rsi = data, rdx = length) -> rax = 0, or -errno
;;
;; Returns 0 on success or -errno on write failure so callers detect errors
;; such as EPIPE.
;;
;; One write, or a buffered one.  Anything longer than the buffer goes
;; straight out behind whatever is already waiting, which keeps the order
;; right without growing the buffer for a single large write.
;; ============================================================================
FE_SELF   equ 8
FE_DATA   equ 16
FE_LEN    equ 24
FE_FD     equ 32
FE_DLEN   equ 40
FE_DIRECT equ 48
FE_DBUF   equ 48 + FILE_BUFSZ
FE_FRAME  equ FE_DBUF           ; 8240, 16-aligned
DEF_FUNC fileobj_emit, FE_FRAME
    mov [rbp - FE_SELF], rdi
    mov [rbp - FE_DATA], rsi
    mov [rbp - FE_LEN], rdx

    cmp qword [rdi + PyFileObject.file_buffered], 0
    je .fe_direct

    OBJ_LOCK rdi
    ; Would it fit without draining?
    mov rax, [rdi + PyFileObject.file_len]
    add rax, rdx
    cmp rax, FILE_BUFSZ
    jbe .fe_append

    ; Snapshot pending buffered bytes onto the stack, then unlock BEFORE
    ; calling BLOCKING_CALL sys_write (leaf OBJ_LOCK must never be held across
    ; a detached blocking syscall).
    mov rax, [rdi + PyFileObject.file_len]
    mov [rbp - FE_DLEN], rax
    mov rcx, [rdi + PyFileObject.file_fd]
    mov [rbp - FE_FD], rcx
    mov qword [rdi + PyFileObject.file_len], 0
    test rax, rax
    jz .fe_no_copy
    lea rdi, [rbp - FE_DBUF]
    mov rsi, [rbp - FE_SELF]
    lea rsi, [rsi + PyFileObject.file_buf]
    mov rdx, rax
    call ap_memcpy
.fe_no_copy:
    ; If the incoming write fits into the now-empty buffer, stage it under the
    ; same lock acquisition; otherwise write it directly after the drained head.
    mov rdx, [rbp - FE_LEN]
    cmp rdx, FILE_BUFSZ
    ja .fe_mark_direct
    mov qword [rbp - FE_DIRECT], 0
    mov rdi, [rbp - FE_SELF]
    lea rdi, [rdi + PyFileObject.file_buf]
    mov rsi, [rbp - FE_DATA]
    call ap_memcpy
    mov rdi, [rbp - FE_SELF]
    mov rax, [rbp - FE_LEN]
    mov [rdi + PyFileObject.file_len], rax
    jmp .fe_unlock_flush
.fe_mark_direct:
    mov qword [rbp - FE_DIRECT], 1
    mov rdi, [rbp - FE_SELF]
.fe_unlock_flush:
    OBJ_UNLOCK rdi
    mov rdx, [rbp - FE_DLEN]
    test rdx, rdx
    jz .fe_after_drain
    mov rdi, [rbp - FE_FD]
    lea rsi, [rbp - FE_DBUF]
    call fileobj_write_all
    test rax, rax
    js .fe_out
.fe_after_drain:
    cmp qword [rbp - FE_DIRECT], 0
    jne .fe_direct
    xor eax, eax
    leave
    ret

.fe_append:
    mov rdi, [rbp - FE_SELF]
    mov rax, [rdi + PyFileObject.file_len]
    lea rdi, [rdi + PyFileObject.file_buf]
    add rdi, rax
    mov rsi, [rbp - FE_DATA]
    mov rdx, [rbp - FE_LEN]
    call ap_memcpy
    mov rdi, [rbp - FE_SELF]
    mov rax, [rbp - FE_LEN]
    add [rdi + PyFileObject.file_len], rax
    xor eax, eax
.fe_unlock_out:
    mov rdi, [rbp - FE_SELF]
    OBJ_UNLOCK rdi
.fe_out:
    leave
    ret

.fe_direct:
    mov rdi, [rbp - FE_SELF]
    mov rdi, [rdi + PyFileObject.file_fd]
    mov rsi, [rbp - FE_DATA]
    mov rdx, [rbp - FE_LEN]
    call fileobj_write_all
    leave
    ret
END_FUNC fileobj_emit

;; ============================================================================
;; fileobj_drain(rdi = self) -> rax = 0, or -errno
;;
;; Write out whatever is waiting.  Safe on an unbuffered file, where there never
;; is any.  Snapshots the buffer under OBJ_LOCK and unlocks before sys_write so
;; the leaf lock is never held across a detached blocking syscall.
;; ============================================================================
FD_FD    equ 8
FD_LEN   equ 16
FD_DBUF  equ 16 + FILE_BUFSZ
FD_FRAME equ FD_DBUF + 8        ; + 1 push (rbx) = 8224, 16-aligned
global fileobj_drain
DEF_FUNC fileobj_drain, FD_FRAME
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    mov rdx, [rbx + PyFileObject.file_len]
    test rdx, rdx
    jz .fd_unlock_empty
    mov [rbp - FD_LEN], rdx
    mov rax, [rbx + PyFileObject.file_fd]
    mov [rbp - FD_FD], rax
    mov qword [rbx + PyFileObject.file_len], 0
    lea rdi, [rbp - FD_DBUF]
    lea rsi, [rbx + PyFileObject.file_buf]
    call ap_memcpy
    OBJ_UNLOCK rbx
    mov rdi, [rbp - FD_FD]
    lea rsi, [rbp - FD_DBUF]
    mov rdx, [rbp - FD_LEN]
    call fileobj_write_all
    pop rbx
    leave
    ret
.fd_unlock_empty:
    OBJ_UNLOCK rbx
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC fileobj_drain

;; ============================================================================
;; fileobj_write_fd(rdi = fd, rsi = data, rdx = length) -> rax = 0, or -errno
;;
;; What print() writes through.  print assembles a line in a stack buffer and
;; hands it to a descriptor rather than to a file object -- the `file=`
;; keyword is read as an fd -- so this is where the two meet: a write to the
;; descriptor sys.stdout owns goes through its buffer, and anything else goes
;; straight out.  Without it print bypassed the buffer entirely and the
;; interleaving was unchanged.
;; ============================================================================
WFD_FD   equ 8
WFD_BUF  equ 16
WFD_LEN  equ 24
WFD_FRAME equ 32            ; 24 used + 8 pad = 32, 16-aligned
global fileobj_write_fd
DEF_FUNC fileobj_write_fd, WFD_FRAME
    mov [rbp - WFD_FD], rdi
    mov [rbp - WFD_BUF], rsi
    mov [rbp - WFD_LEN], rdx

    extern sys_stdout_obj
    mov rax, [rel sys_stdout_obj]
    test rax, rax
    jz .wfd_direct
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel file_type]
    cmp rcx, rdx
    jne .wfd_direct             ; sys.stdout was replaced by a Python object
    cmp qword [rax + PyFileObject.file_buffered], 0
    je .wfd_direct
    cmp rdi, [rax + PyFileObject.file_fd]
    jne .wfd_direct

    mov rdi, rax
    mov rsi, [rbp - WFD_BUF]
    mov rdx, [rbp - WFD_LEN]
    call fileobj_emit
    leave
    ret

.wfd_direct:
    mov rdi, [rbp - WFD_FD]
    mov rsi, [rbp - WFD_BUF]
    mov rdx, [rbp - WFD_LEN]
    call fileobj_write_all
    leave
    ret
END_FUNC fileobj_write_fd

;; ============================================================================
;; fileobj_flush_std() -> rax = 0, or -errno, which every caller ignores
;;
;; Drain sys.stdout, wherever the interpreter is about to write somewhere else
;; or stop.  Called at exit, and before anything is read from stdin -- so it
;; must NOT raise: two of its callers are inside the traceback printer and two
;; more run past interp_finalizing.  A failure is recorded instead, and main
;; reports it the way CPython's unraisable hook does.
;; ============================================================================
section .bss
; The errno of the FIRST flush of stdout that no Python could see, or 0.
;
; Set only here -- a write that failed while the program was running is reported
; to the program as a BrokenPipeError and must not be reported a second time at
; exit.  CPython draws the line in the same place: `for i in range(N): print(i)`
; down a closed pipe exits 1 with one traceback, while `print("x")`, whose bytes
; never left the buffer, gets the "Exception ignored" report and exit 120.
global stdout_flush_errno
stdout_flush_errno: resq 1
global stdout_flush_exc
stdout_flush_exc: resq 1
global stdout_flush_stream
stdout_flush_stream: resq 1
section .text

;; ============================================================================
;; fileobj_flush_one(rdi = stream Value, esi = record_err_flag) -> rax = 0 or <0
;; Flushes a single stream (either legacy file_type or any Python TextIOWrapper).
;; Caller must have saved/cleared current_exception.
;; ============================================================================
FFO_OBJ   equ 8
FFO_REC   equ 16
FFO_NAME  equ 24
FFO_METH  equ 32
FFO_KW    equ 40
FFO_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL fileobj_flush_one, FFO_FRAME
    test rdi, rdi
    jz .ffo_ok
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .ffo_ok
    V_TEST_PTR rdi, rax
    ja .ffo_ok
    mov [rbp - FFO_OBJ], rdi
    mov [rbp - FFO_REC], rsi

    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel file_type]
    cmp rax, rcx
    jne .ffo_py
    call fileobj_drain
    test rax, rax
    jns .ffo_ret
    cmp qword [rbp - FFO_REC], 0
    je .ffo_ret
    cmp qword [rel stdout_flush_errno], 0
    jne .ffo_ret
    cmp qword [rel stdout_flush_exc], 0
    jne .ffo_ret
    mov rcx, rax
    neg rcx
    mov [rel stdout_flush_errno], rcx
    jmp .ffo_ret

.ffo_py:
    ; Check .closed attribute first so we don't call .flush() on a closed stream.
    extern obj_getattr_opt
    extern obj_is_true
    extern obj_call_n
    CSTRING rdi, "closed"
    call str_from_cstr_heap
    mov [rbp - FFO_NAME], rax
    mov rdi, [rbp - FFO_OBJ]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below if raised
    mov [rbp - FFO_METH], rax
    mov rdi, [rbp - FFO_NAME]
    call obj_decref
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ffo_chk_closed
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ffo_chk_closed:
    mov rax, [rbp - FFO_METH]
    test rax, rax
    jz .ffo_do_flush
    mov rdi, rax
    call obj_is_true            ; err: cleared below if raised
    mov rcx, rax
    mov rdi, [rbp - FFO_METH]
    push rcx
    sub rsp, 8
    DECREF_V rdi, rdx
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ffo_closed_res
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ffo_closed_res:
    add rsp, 8
    pop rcx
    test rcx, rcx
    jg .ffo_ok                  ; stream is closed

.ffo_do_flush:
    CSTRING rdi, "flush"
    call str_from_cstr_heap
    mov [rbp - FFO_NAME], rax
    mov rdi, [rbp - FFO_OBJ]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below if raised
    mov [rbp - FFO_METH], rax
    mov rdi, [rbp - FFO_NAME]
    call obj_decref
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ffo_have_flush
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ffo_have_flush:
    mov rdi, [rbp - FFO_METH]
    test rdi, rdi
    jz .ffo_ok
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - FFO_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: captured below
    mov rcx, [rbp - FFO_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    mov [rbp - FFO_NAME], rax   ; result or 0
    mov rdi, [rbp - FFO_METH]
    DECREF_V rdi, rcx
    mov rdi, [rbp - FFO_NAME]
    test rdi, rdi
    jz .ffo_flush_err
    DECREF_V rdi, rcx
    jmp .ffo_ok

.ffo_flush_err:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    test rdi, rdi
    jz .ffo_err_ret
    cmp qword [rbp - FFO_REC], 0
    je .ffo_drop_exc
    cmp qword [rel stdout_flush_exc], 0
    jne .ffo_drop_exc
    cmp qword [rel stdout_flush_errno], 0
    jne .ffo_drop_exc
    ; Strip internal _io.py traceback frames so shutdown flush errors match
    ; CPython's C _io.TextIOWrapper ("Exception ignored in: ...\nOSError: ...").
    mov rax, [rdi + PyExceptionObject.exc_tb]
    test rax, rax
    jz .ffo_store_exc
    mov qword [rdi + PyExceptionObject.exc_tb], 0
    push rdi
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rdi
.ffo_store_exc:
    mov [rel stdout_flush_exc], rdi
    mov rax, [rbp - FFO_OBJ]
    INCREF rax
    mov [rel stdout_flush_stream], rax
    jmp .ffo_err_ret
.ffo_drop_exc:
    call obj_decref
.ffo_err_ret:
    mov rax, -1
    jmp .ffo_ret
.ffo_ok:
    xor eax, eax
.ffo_ret:
    leave
    ret
END_FUNC fileobj_flush_one

;; ============================================================================
;; fileobj_flush_std() -> rax = 0 or negative
;; Drain sys.stdout and sys.stderr (whether legacy file_type or TextIOWrapper).
;; Preserves current_exception across the call.
;; ============================================================================
FFS_EXC   equ 8
FFS_DICT  equ 16
FFS_KEY   equ 24
FFS_OBJ   equ 32
FFS_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global fileobj_flush_std
DEF_FUNC fileobj_flush_std, FFS_FRAME
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - FFS_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0

    extern sys_module_obj
    extern dict_get_str
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .ffs_fallback
    mov rax, [rax + PyModuleObject.mod_dict]
    test rax, rax
    jz .ffs_fallback
    mov [rbp - FFS_DICT], rax

    ; Flush sys.stdout (record_err = 1)
    CSTRING rdi, "stdout"
    call str_from_cstr_heap
    mov [rbp - FFS_KEY], rax
    mov rdi, [rbp - FFS_DICT]
    mov rsi, rax
    call dict_get_str           ; err: cleared if raised
    mov [rbp - FFS_OBJ], rax
    mov rdi, [rbp - FFS_KEY]
    call obj_decref
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ffs_out_call
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ffs_out_call:
    mov rdi, [rbp - FFS_OBJ]
    test rdi, rdi
    jz .ffs_stderr
    mov esi, 1
    call fileobj_flush_one
    mov rdi, [rbp - FFS_OBJ]
    DECREF_V rdi, rcx

.ffs_stderr:
    ; Flush sys.stderr (record_err = 0)
    CSTRING rdi, "stderr"
    call str_from_cstr_heap
    mov [rbp - FFS_KEY], rax
    mov rdi, [rbp - FFS_DICT]
    mov rsi, rax
    call dict_get_str           ; err: cleared if raised
    mov [rbp - FFS_OBJ], rax
    mov rdi, [rbp - FFS_KEY]
    call obj_decref
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ffs_err_call
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ffs_err_call:
    mov rdi, [rbp - FFS_OBJ]
    test rdi, rdi
    jz .ffs_done
    xor esi, esi
    call fileobj_flush_one
    mov rdi, [rbp - FFS_OBJ]
    DECREF_V rdi, rcx
    jmp .ffs_done

.ffs_fallback:
    extern sys_stdout_obj
    mov rdi, [rel sys_stdout_obj]
    test rdi, rdi
    jz .ffs_done
    mov esi, 1
    call fileobj_flush_one

.ffs_done:
    mov rax, [rbp - FFS_EXC]
    mov [gs:ThreadState.current_exception], rax
    xor eax, eax
    leave
    ret
END_FUNC fileobj_flush_std

;; ============================================================================
;; fileobj_flush(PyObject **args, int64_t nargs) -> rax = Value
;; ============================================================================
DEF_FUNC fileobj_flush
    mov rdi, [rdi]              ; self
    push rdi
    sub rsp, 8
    call fileobj_check_open
    ERR_M1 .closed
    add rsp, 8
    pop rdi
    call fileobj_drain
    test rax, rax
    js .flush_failed
    RET_NONE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
.flush_failed:
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
    RET_NULL
    leave
    ret
.closed:                        ; the ValueError is pending
    xor eax, eax
    leave
    ret
END_FUNC fileobj_flush

;; ============================================================================
;; fileobj_fileno(PyObject **args, int64_t nargs) -> rax = Value
;; ============================================================================
DEF_FUNC fileobj_fileno
    mov rax, [rdi]              ; self
    push rax
    sub rsp, 8
    mov rdi, rax
    call fileobj_check_open
    ERR_M1 .closed
    add rsp, 8
    pop rax
    mov rdi, [rax + PyFileObject.file_fd]
    call int_from_i64
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret
.closed:                        ; the ValueError is pending
    xor eax, eax
    leave
    ret
END_FUNC fileobj_fileno

;; ============================================================================
;; fileobj_isatty(PyObject **args, int64_t nargs) -> rax = Value
;; Asks the kernel.  Assuming fd <= 2 is a terminal answered True for a
;; redirected stdout, which is exactly when a program checks.
;; ============================================================================
IAT_BUF   equ 72          ; struct termios is 60 bytes
IAT_FRAME equ 80            ; + 0 pushes = 80

;; fileobj_fd_isatty(rdi = fd) -> eax = 1 when it is a terminal.  The same
;; question fileobj_new asks to decide whether to buffer.
DEF_FUNC fileobj_fd_isatty, IAT_FRAME
    mov esi, 0x5401             ; TCGETS
    lea rdx, [rbp - IAT_BUF]
    extern sys_ioctl
    call sys_ioctl
    test rax, rax
    js .fdi_no
    mov eax, 1
    leave
    ret
.fdi_no:
    xor eax, eax
    leave
    ret
END_FUNC fileobj_fd_isatty

;; ============================================================================
;; fileobj_isatty(rdi = args, rsi = nargs) -> rax = Value (bool)
;; ============================================================================
DEF_FUNC fileobj_isatty, IAT_FRAME
    mov rax, [rdi]              ; self
    mov rdi, [rax + PyFileObject.file_fd]
    call fileobj_fd_isatty
    test eax, eax
    jnz .is_tty
    RET_FALSE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
.is_tty:
    RET_TRUE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
END_FUNC fileobj_isatty

;; ============================================================================
;; fileobj_writable(PyObject **args, int64_t nargs) -> rax = Value
;; ============================================================================
DEF_FUNC fileobj_writable
    mov rax, [rdi]              ; self
    mov rdi, [rax + PyFileObject.file_mode]
    ; Check if mode contains 'w'
    cmp byte [rdi + PyStrObject.data], 'w'
    je .yes
    RET_FALSE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
.yes:
    RET_TRUE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
END_FUNC fileobj_writable

;; ============================================================================
;; fileobj_readable(PyObject **args, int64_t nargs) -> rax = Value
;; ============================================================================
DEF_FUNC fileobj_readable
    mov rax, [rdi]              ; self
    mov rdi, [rax + PyFileObject.file_mode]
    cmp byte [rdi + PyStrObject.data], 'r'
    je .yes
    RET_FALSE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
.yes:
    RET_TRUE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
END_FUNC fileobj_readable

;; ============================================================================
;; fileobj_seekable(PyObject **args, int64_t nargs) -> rax = Value
;; ============================================================================
DEF_FUNC fileobj_seekable
    RET_FALSE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
END_FUNC fileobj_seekable

;; ============================================================================
;; ============================================================================
;; fileobj_enter(args, nargs) -> the file itself
;; ============================================================================
DEF_FUNC fileobj_enter
    mov rax, [rdi]
    INCREF rax
    mov edx, TAG_PTR
    leave
    V_PACK rax, rdx
    ret
END_FUNC fileobj_enter

;; ============================================================================
;; fileobj_exit(args, nargs) -> False, after closing
;; ============================================================================
DEF_FUNC fileobj_exit
    call fileobj_close_method
    ; The result is None; __exit__ answers False so an exception propagates.
    V_UNPACK rax, rdx
    push rax
    push rdx
    mov rdi, rax
    call obj_decref
    add rsp, 16
    extern bool_false
    RET_FALSE
    leave
    V_PACK rax, rdx
    ret
END_FUNC fileobj_exit

;; ============================================================================
;; fileobj_check_open(rdi = the file object) -> rax = 0 when it is open
;; Fails: -1
;;   with ValueError pending when it has been closed
;;
;; CPython's "I/O operation on closed file." -- the same sentence _io's
;; fileio_check raises, because it is the same question.  Every entry point
;; that touches the descriptor asks it: without one, close() shut the fd and
;; left the object looking open, so the next write went to a dead descriptor
;; and the failure surfaced at exit rather than at the call.
;; ============================================================================
extern exc_ValueError_type
extern set_exception
DEF_FUNC fileobj_check_open
    cmp qword [rdi + PyFileObject.file_closed], 0
    jne .fco_closed
    xor eax, eax
    leave
    ret
.fco_closed:
    SET_EXC exc_ValueError_type, "I/O operation on closed file."
    mov rax, -1
    leave
    ret
END_FUNC fileobj_check_open

;; ============================================================================
;; fileobj_close_method(rdi = args, rsi = nargs) -> rax = Value (None)
;; ============================================================================
DEF_FUNC fileobj_close_method, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, [rdi]              ; self
    cmp qword [rbx + PyFileObject.file_closed], 0
    jne .fcm_done               ; close() is idempotent, as CPython's is
    ; Drain first: the buffered bytes belong to the stream, and closing the
    ; descriptor under them threw them away.
    mov rdi, rbx
    call fileobj_drain
    mov qword [rbx + PyFileObject.file_closed], 1
    mov rdi, [rbx + PyFileObject.file_fd]
    call sys_close
.fcm_done:
    pop rbx
    RET_NONE
    leave                       ; then read it as an int tag and biased the
    V_PACK rax, rdx             ; singleton pointer into a large integer
    ret
END_FUNC fileobj_close_method

;; ============================================================================
;; fileobj_read(PyObject **args, int64_t nargs) -> str
;; Read all content from file (or up to size bytes if arg given)
;; args[0] = self (fileobj)
;; ============================================================================
extern sys_read

FR_FRAME equ 8208  ; 8192 buf + 16 overhead
DEF_FUNC fileobj_read, FR_FRAME
    push rdi
    push rsi
    mov rdi, [rdi]
    call fileobj_check_open
    ERR_M1 .closed
    pop rsi
    pop rdi
    ; Anything waiting on stdout goes out before anything is read: a prompt
    ; written with print() and then read against has to be visible first,
    ; which is why CPython flushes stdout at the same point.
    push rdi
    push rsi
    call fileobj_flush_std
    pop rsi
    pop rdi
    push rbx
    push r12

    mov rbx, [rdi]              ; self (fileobj)
    mov r12, [rbx + PyFileObject.file_fd]  ; fd

    ; Read into stack buffer
    lea rsi, [rbp - FR_FRAME]
    mov edx, 8192
    mov edi, r12d
    BLOCKING_CALL sys_read
    ; rax = bytes read
    test rax, rax
    jle .fr_empty

    ; Null-terminate and create string
    mov rbx, rax                ; save length
    lea rdi, [rbp - FR_FRAME]
    mov byte [rdi + rbx], 0
    call str_from_cstr

    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret

.fr_empty:
    CSTRING rdi, ""
    call str_from_cstr
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret
.closed:                        ; the ValueError is pending
    xor eax, eax
    leave
    ret
END_FUNC fileobj_read

;; ============================================================================
;; fileobj_readline(PyObject **args, int64_t nargs) -> str
;; Read one line from file
;; ============================================================================
FRL_FRAME equ 8208          ; + 2 pushes at entry = 8224, 16-aligned
DEF_FUNC fileobj_readline, FRL_FRAME
    push rdi
    push rsi
    mov rdi, [rdi]
    call fileobj_check_open
    ERR_M1 .closed
    pop rsi
    pop rdi
    ; Anything waiting on stdout goes out before anything is read: a prompt
    ; written with print() and then read against has to be visible first,
    ; which is why CPython flushes stdout at the same point.
    push rdi
    push rsi
    call fileobj_flush_std
    pop rsi
    pop rdi
    push rbx
    push r12
    push r13

    mov rbx, [rdi]              ; self
    mov r12, [rbx + PyFileObject.file_fd]  ; fd
    xor r13d, r13d              ; bytes read so far

.frl_loop:
    cmp r13, 8190
    jge .frl_done               ; buffer full

    ; Read one byte at a time
    lea rsi, [rbp - FRL_FRAME]
    add rsi, r13
    mov edx, 1
    mov edi, r12d
    BLOCKING_CALL sys_read
    test rax, rax
    jle .frl_done               ; EOF or error

    ; Check for newline
    lea rdi, [rbp - FRL_FRAME]
    cmp byte [rdi + r13], 10    ; '\n'
    je .frl_got_newline

    inc r13
    jmp .frl_loop

.frl_got_newline:
    inc r13                     ; include the newline

.frl_done:
    ; Create string from buffer
    lea rdi, [rbp - FRL_FRAME]
    mov byte [rdi + r13], 0     ; null-terminate
    call str_from_cstr
    pop r13
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; builtins return one Value
    ret
.closed:                        ; the ValueError is pending
    xor eax, eax
    leave
    ret
END_FUNC fileobj_readline

;; ============================================================================
;; fileobj_writelines(rdi = args Value[], rsi = nargs) -> rax = None
;;
;; write() for each item of an iterable, which is all CPython's writelines is
;; -- it adds no separator.  Its absence is what stopped test_audit: anything
;; handed a list of lines calls this rather than joining them itself.
;; ============================================================================
FWL_SELF  equ 8
FWL_ITER  equ 16
FWL_ARGS  equ 24
FWL_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC fileobj_writelines, FWL_FRAME
    push rbx
    cmp rsi, 2
    jl .fwl_args
    mov rbx, [rdi]              ; the file
    push rdi
    push rsi
    mov rdi, rbx
    call fileobj_check_open
    pop rsi
    pop rdi
    ERR_M1 .fwl_raised
    mov [rbp - FWL_SELF], rbx
    mov rdi, [rdi + 8]          ; the iterable
    ; get_iterator_opt takes an unpacked (payload, tag) pair; unpack the Value
    ; so non-pointer immediates (e.g. writelines(42)) are rejected cleanly.
    V_UNPACK rdi, rsi
    extern get_iterator_opt
    call get_iterator_opt
    ERR_PENDING .fwl_raised
    test rax, rax
    jz .fwl_not_iterable
    V_UNPACK rax, rdx
    mov [rbp - FWL_ITER], rax

.fwl_loop:
    mov rdi, [rbp - FWL_ITER]
    extern call_iternext
    call call_iternext
    test rax, rax
    jz .fwl_done                ; exhausted, or it raised
    mov [rbp - FWL_ARGS], rax
    sub rsp, 16
    mov rcx, [rbp - FWL_SELF]
    mov [rsp], rcx
    mov rcx, [rbp - FWL_ARGS]
    mov [rsp + 8], rcx
    mov rdi, rsp
    mov esi, 2
    call fileobj_write
    add rsp, 16
    push rax
    push rax
    mov rdi, [rbp - FWL_ARGS]
    DECREF_V rdi, rcx
    pop rax
    pop rax
    test rax, rax
    jz .fwl_failed
    DECREF_V rax, rcx
    jmp .fwl_loop

.fwl_done:
    mov rdi, [rbp - FWL_ITER]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fwl_raised
    lea rax, [rel none_singleton]
    INCREF rax
    mov edx, TAG_PTR
    pop rbx
    leave
    V_PACK rax, rdx
    ret

.fwl_failed:
    mov rdi, [rbp - FWL_ITER]
    call obj_decref
.fwl_raised:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret

.fwl_not_iterable:
    FAIL exc_TypeError_type, "writelines() argument must be iterable", .fwl_raised
.fwl_args:
    FAIL exc_TypeError_type, "writelines() takes exactly one argument", .fwl_raised
END_FUNC fileobj_writelines

;; ============================================================================
;; fileobj_buffer(rdi = the file) -> rax = its binary half, or 0 raising
;;
;; `sys.stdout.buffer`.  This object is a text layer with no separate binary
;; one underneath -- it writes to the descriptor itself -- so the buffer is an
;; _io.FileIO over the same fd, built on first ask and kept.  Built lazily
;; because building it eagerly means importing _io at start-up, and that is
;; 1.1 ms -> 2.9 ms on EVERY run of the interpreter.
;;
;; Whatever is waiting in the text buffer is written out first, and the text
;; half stops buffering from then on: the two halves write to one descriptor,
;; and a program that mixes them expects to see its output in the order it
;; wrote it.  CPython needs no such rule, because its text layer sits on its
;; binary one and both go through the same BufferedWriter.
;; ============================================================================
FBF_SELF  equ 8
FBF_MOD   equ 16
FBF_NAME  equ 24            ; the attribute name, in a slot rather than pushed:
                            ; a lone push before a call misaligns it, and rsp
                            ; alignment is what lint cannot see past a prologue
FBF_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC fileobj_buffer, FBF_FRAME
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyFileObject.file_binary]
    test rax, rax
    jnz .fbf_have

    mov [rbp - FBF_SELF], rbx
    call fileobj_drain              ; ordering: the text half goes out first
    test rax, rax
    js .fbf_drain_failed            ; handing out the binary half over bytes
                                    ; that never went is the wrong order
    mov rdi, rbx

    ; _io.FileIO(fd, mode, closefd=False) -- and closefd matters: this fd
    ; belongs to the process, not to the wrapper.
    CSTRING rdi, "_io"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov [rbp - FBF_NAME], rax
    mov rdi, rax
    xor esi, esi                    ; no fromlist
    xor edx, edx                    ; absolute
    extern import_module
    call import_module          ; err: its 0 is tested below, once the name is released
    mov [rbp - FBF_MOD], rax
    mov rdi, [rbp - FBF_NAME]
    call obj_decref
    cmp qword [rbp - FBF_MOD], 0
    je .fbf_fail
    CSTRING rdi, "FileIO"
    call str_from_cstr_heap
    mov [rbp - FBF_NAME], rax
    mov rdi, [rbp - FBF_MOD]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt
    mov rbx, rax                ; a Value: _io.FileIO, whatever it is
    mov rdi, [rbp - FBF_NAME]
    call obj_decref             ; the name, which is always a str
    test rbx, rbx
    jz .fbf_fail

    sub rsp, 32
    mov rcx, [rbp - FBF_SELF]
    mov rcx, [rcx + PyFileObject.file_fd]
    V_PACK_I64 rcx, rdx
    mov [rsp], rcx
    mov rcx, [rbp - FBF_SELF]
    mov rcx, [rcx + PyFileObject.file_mode]
    mov [rsp + 8], rcx
    extern bool_false
    lea rcx, [rel bool_false]
    mov [rsp + 16], rcx
    mov rdi, rbx
    mov rsi, rsp
    mov edx, 3
    extern obj_call_n
    call obj_call_n             ; err: .fbf_fail, below
    add rsp, 32
    push rax
    push rax
    mov rdi, rbx
    DECREF_V rdi, rcx               ; the FileIO class, released as a Value
    pop rax
    pop rax
    test rax, rax
    jz .fbf_fail
    mov rbx, [rbp - FBF_SELF]
    mov [rbx + PyFileObject.file_binary], rax   ; kept, owned
    ; The two halves write to ONE descriptor and this one keeps its own buffer,
    ; so a program that mixes them would see its print() output arrive after
    ; raw writes made later.  CPython has no such split -- its text layer sits
    ; ON its binary one, and both go through the same BufferedWriter -- so the
    ; ordering is kept here by giving the buffering up: once the binary half is
    ; out in the open, the text half writes straight through.
    mov qword [rbx + PyFileObject.file_buffered], 0
.fbf_have:
    push rax
    push rax
    mov rdi, rax
    extern obj_incref
    call obj_incref
    pop rax
    pop rax
    pop rbx
    leave
    ret
.fbf_drain_failed:
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
.fbf_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC fileobj_buffer


;; ============================================================================
;; fileobj_getattr(PyObject *self, PyObject *name_str) -> rax = Value
;; Attribute access for file objects: encoding, errors, name, mode, methods
;; ============================================================================
DEF_FUNC fileobj_getattr
    push rbx
    push r12
    mov rbx, rdi                ; self
    mov r12, rsi                ; name_str

    ; Compare name against known attributes
    lea rdi, [r12 + PyStrObject.data]

    ; Check "write"
    lea rsi, [rel fa_write]
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    jz .ret_write

    ; Check "flush"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_flush]
    call ap_strcmp
    test eax, eax
    jz .ret_flush

    ; Check "fileno"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_fileno]
    call ap_strcmp
    test eax, eax
    jz .ret_fileno

    ; Check "isatty"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_isatty]
    call ap_strcmp
    test eax, eax
    jz .ret_isatty

    ; Check "writable"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_writable]
    call ap_strcmp
    test eax, eax
    jz .ret_writable

    ; Check "readable"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_readable]
    call ap_strcmp
    test eax, eax
    jz .ret_readable

    ; Check "seekable"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_seekable]
    call ap_strcmp
    test eax, eax
    jz .ret_seekable

    ; Check "close"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_close]
    call ap_strcmp
    test eax, eax
    jz .ret_close

    ; A file is a context manager: `with open(...) as f` is the ordinary way
    ; to use one, and it raised TypeError because neither dunder existed.
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_enter]
    call ap_strcmp
    test eax, eax
    jz .ret_enter

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_exit]
    call ap_strcmp
    test eax, eax
    jz .ret_exit

    ; Check "read"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "read"
    call ap_strcmp
    test eax, eax
    jz .ret_read

    ; Check "readline"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "readline"
    call ap_strcmp
    test eax, eax
    jz .ret_readline

    ; Check "encoding"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_encoding]
    call ap_strcmp
    test eax, eax
    jz .ret_encoding

    ; Check "errors"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_errors]
    call ap_strcmp
    test eax, eax
    jz .ret_errors

    ; Check "name"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_name]
    call ap_strcmp
    test eax, eax
    jz .ret_name

    ; Check "mode"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_mode]
    call ap_strcmp
    test eax, eax
    jz .ret_mode

    ; Check "closed"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_closed]
    call ap_strcmp
    test eax, eax
    jz .ret_closed

    ; Check "newlines"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_newlines]
    call ap_strcmp
    test eax, eax
    jz .ret_newlines

    ; Check "line_buffering"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_line_buffering]
    call ap_strcmp
    test eax, eax
    jz .ret_line_buffering

    ; Check "writelines"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_writelines]
    call ap_strcmp
    test eax, eax
    jz .ret_writelines

    ; Check "buffer"
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel fa_buffer]
    call ap_strcmp
    test eax, eax
    jz .ret_buffer

    ; Unknown attribute
    RET_NULL
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

.ret_writelines:
    lea rdi, [rel fileobj_writelines]
    lea rsi, [rel fa_writelines]
    call builtin_func_new
    jmp .bind_method

.ret_buffer:
    ; Not a method: the binary stream itself.
    mov rdi, rbx
    call fileobj_buffer
    test rax, rax
    jz .fg_buffer_failed
    mov edx, TAG_PTR
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx
    ret
.fg_buffer_failed:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret

.ret_write:
    lea rdi, [rel fileobj_write]
    lea rsi, [rel fa_write]
    call builtin_func_new
    jmp .bind_method

.ret_flush:
    lea rdi, [rel fileobj_flush]
    lea rsi, [rel fa_flush]
    call builtin_func_new
    jmp .bind_method

.ret_fileno:
    lea rdi, [rel fileobj_fileno]
    lea rsi, [rel fa_fileno]
    call builtin_func_new
    jmp .bind_method

.ret_isatty:
    lea rdi, [rel fileobj_isatty]
    lea rsi, [rel fa_isatty]
    call builtin_func_new
    jmp .bind_method

.ret_writable:
    lea rdi, [rel fileobj_writable]
    lea rsi, [rel fa_writable]
    call builtin_func_new
    jmp .bind_method

.ret_readable:
    lea rdi, [rel fileobj_readable]
    lea rsi, [rel fa_readable]
    call builtin_func_new
    jmp .bind_method

.ret_seekable:
    lea rdi, [rel fileobj_seekable]
    lea rsi, [rel fa_seekable]
    call builtin_func_new
    jmp .bind_method

.ret_close:
    lea rdi, [rel fileobj_close_method]
    lea rsi, [rel fa_close]
    call builtin_func_new
    jmp .bind_method

.ret_enter:
    lea rdi, [rel fileobj_enter]
    lea rsi, [rel fa_enter]
    call builtin_func_new
    jmp .bind_method

.ret_exit:
    lea rdi, [rel fileobj_exit]
    lea rsi, [rel fa_exit]
    call builtin_func_new
    jmp .bind_method

.ret_read:
    lea rdi, [rel fileobj_read]
    CSTRING rsi, "read"
    call builtin_func_new
    jmp .bind_method

.ret_readline:
    lea rdi, [rel fileobj_readline]
    CSTRING rsi, "readline"
    call builtin_func_new
    jmp .bind_method

.bind_method:
    ; Create bound method: method_new(func, self)
    push rax                    ; save func
    extern method_new
    mov rdi, rax                ; func
    mov rsi, rbx                ; self
    call method_new
    ; DECREF the unbound func
    push rax
    mov rdi, [rsp + 8]
    call obj_decref
    pop rax
    add rsp, 8
    mov edx, TAG_PTR
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

.ret_encoding:
    lea rdi, [rel fa_utf8]
    call str_from_cstr
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

.ret_errors:
    lea rdi, [rel fa_surrogateescape]
    call str_from_cstr
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

.ret_name:
    mov rax, [rbx + PyFileObject.file_name]
    INCREF rax
    mov edx, TAG_PTR
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

.ret_mode:
    mov rax, [rbx + PyFileObject.file_mode]
    INCREF rax
    mov edx, TAG_PTR
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

.ret_closed:
    cmp qword [rbx + PyFileObject.file_closed], 0
    jne .ret_closed_true
    RET_FALSE
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret
.ret_closed_true:
    RET_TRUE
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

.ret_newlines:
    RET_NONE
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

.ret_line_buffering:
    RET_FALSE
    pop r12
    pop rbx
    leave
    V_PACK rax, rdx             ; return one Value
    ret

END_FUNC fileobj_getattr

;; ============================================================================
;; Data
;; ============================================================================
section .rodata

fileobj_repr_str: db "<file object>", 0
fileobj_type_name: db "TextIOWrapper", 0

; Attribute names
fa_write:     db "write", 0
fa_writelines: db "writelines", 0
fa_buffer:    db "buffer", 0
fa_flush:     db "flush", 0
fa_fileno:    db "fileno", 0
fa_isatty:    db "isatty", 0
fa_writable:  db "writable", 0
fa_readable:  db "readable", 0
fa_seekable:  db "seekable", 0
fa_close:     db "close", 0
fa_enter:     db "__enter__", 0
fa_exit:      db "__exit__", 0
fa_encoding:  db "encoding", 0
fa_errors:    db "errors", 0
fa_name:      db "name", 0
fa_mode:      db "mode", 0
fa_closed:    db "closed", 0
fa_newlines:  db "newlines", 0
fa_line_buffering: db "line_buffering", 0
fa_utf8:      db "utf-8", 0
fa_surrogateescape: db "surrogateescape", 0

;; ============================================================================
;; file_type type object
;; ============================================================================
section .data
align 8
global file_type
file_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq fileobj_type_name        ; tp_name
    dq PyFileObject_size        ; tp_basicsize
    dq fileobj_dealloc          ; tp_dealloc
    dq fileobj_repr             ; tp_repr
    dq fileobj_repr             ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq fileobj_getattr          ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq 0                        ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
