; modules/posixfd.asm - the two descriptor calls that are neither a read nor a
; write: fcntl and flock
;
; Follows the same boundary as posix.ioctl: the raw syscalls live in assembly
; and the CONSTANTS -- F_GETFL, LOCK_EX and the hundred-odd names CPython's
; fcntl module publishes -- live in Python, so lib/fcntl.py is written against
; these two the way lib/select.py is written against _socketcore.
;
; Both take the same shape as posix.ioctl, and for the same reason: a bytes
; argument is a STRUCT the kernel writes through, so it is copied into a
; buffer, handed over, and given back as bytes.  `struct flock` is 32 bytes
; and F_GETLK is the call that needs it; CPython's buffer is 1024, and so is
; this one, because that is the size its ValueError names.

%include "macros.inc"
%include "object.inc"
%include "attach.inc"
%include "value.inc"
%include "posixpath.inc"

section .text

extern posix_path_fd_arg
extern posix_off_arg
extern posix_int_arg
extern posix_path_arg
extern int_is_integer
extern obj_decref
extern set_oserror_owned
extern structseq_new
extern structseq_set
extern structseq_dealloc
extern structseq_repr
extern structseq_getattr
extern type_type
extern statvfs
extern fstatvfs
extern __errno_location
extern sys_fcntl
extern sys_flock
extern sys_ioctl
extern sys_dup2
extern sys_dup3
extern str_data_cmp
extern bytes_from_data
extern bytes_type
extern bytearray_type
extern ap_memcpy
extern set_oserror
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_OverflowError_type
extern bool_false
extern bool_true

;; ============================================================================
;; posix.fcntl(fd, cmd, arg=0) -> int, or bytes when arg was bytes-like
;; Fails: 0
;;
;; CPython's fcntl.fcntl, minus the constants.  An integer argument is passed
;; by value and the call's own result comes back; a bytes-like one is a struct
;; the kernel reads and writes through -- F_GETLK fills in a `struct flock` --
;; so it is copied into a buffer of this frame, passed by address, and the
;; buffer is handed back as a new bytes of the same length.
;;
;; The buffer is 1024 bytes because that is the size CPython's message names,
;; and a longer argument is refused rather than truncated: truncating one
;; would hand the kernel a struct with a missing tail.
;; ============================================================================
PFC_BUF   equ 1032          ; the 1024-byte buffer, ending here
PFC_FD    equ 1040          ; below it, so neither can grow into the other
PFC_LEN   equ 1048
PFC_CMD   equ 1056
PFC_ARG   equ 1064
PFC_FRAME equ 1072          ; + 2 pushes = 1088, 16-aligned
PFC_MAX   equ 1024

global posix_fcntl
DEF_FUNC posix_fcntl, PFC_FRAME
    cmp rsi, 2
    jb .pfc_argerr
    cmp rsi, 3
    ja .pfc_argerr
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pfc_fail
    mov [rbp - PFC_FD], rax         ; the fd, across the next conversion
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .pfc_fail
    mov [rbp - PFC_CMD], rax        ; the command (preserved across calls)

    cmp r12, 3
    jb .pfc_int_arg
    mov rdi, [rbx + 16]
    V_TEST_PTR rdi, rax
    ja .pfc_int_arg                 ; an immediate: an integer argument
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    je .pfc_bytes
    lea rcx, [rel bytearray_type]
    cmp rax, rcx
    jne .pfc_int_arg
    mov rsi, [rdi + PyByteArrayObject.ob_bytes]
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    jmp .pfc_have_buf
.pfc_bytes:
    lea rsi, [rdi + PyBytesObject.data]
    mov rdx, [rdi + PyBytesObject.ob_size]
.pfc_have_buf:
    cmp rdx, PFC_MAX
    ja .pfc_too_big
    mov [rbp - PFC_LEN], rdx
    lea rdi, [rbp - PFC_BUF]
    call ap_memcpy

.pfc_bytes_retry:
    mov rdi, [rbp - PFC_FD]
    mov rsi, [rbp - PFC_CMD]
    lea rdx, [rbp - PFC_BUF]
    BLOCKING_CALL sys_fcntl
    cmp rax, -4                 ; -EINTR
    jne .pfc_bytes_done
    extern eval_breaker, signal_run_pending
    test qword [rel eval_breaker], EB_SIGNAL
    jz .pfc_bytes_retry
    call signal_run_pending
    test eax, eax
    jz .pfc_bytes_retry
    jmp .pfc_fail
.pfc_bytes_done:
    test rax, rax
    js .pfc_failed
    lea rdi, [rbp - PFC_BUF]
    mov rsi, [rbp - PFC_LEN]
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret

.pfc_int_arg:
    xor edx, edx
    cmp r12, 3
    jb .pfc_call
    mov rdi, [rbx + 16]
    call posix_off_arg
    ERR_M1 .pfc_fail
    mov rdx, rax
.pfc_call:
    mov [rbp - PFC_ARG], rdx
.pfc_int_retry:
    mov rdi, [rbp - PFC_FD]
    mov rsi, [rbp - PFC_CMD]
    mov rdx, [rbp - PFC_ARG]
    BLOCKING_CALL sys_fcntl
    cmp rax, -4                 ; -EINTR
    jne .pfc_int_done
    test qword [rel eval_breaker], EB_SIGNAL
    jz .pfc_int_retry
    call signal_run_pending
    test eax, eax
    jz .pfc_int_retry
    jmp .pfc_fail
.pfc_int_done:
    test rax, rax
    js .pfc_failed
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.pfc_failed:
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
.pfc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.pfc_too_big:
    FAIL exc_ValueError_type, "fcntl string arg too long", .pfc_fail
.pfc_argerr:
    SET_EXC exc_TypeError_type, "fcntl() takes 2 or 3 arguments"
    leave                           ; nothing pushed yet; rax = 0
    ret
END_FUNC posix_fcntl

;; posix_int32_arg(rdi = a Value) -> signed C int
;; Fails: -1
DEF_FUNC posix_int32_arg
    extern obj_as_index_clamped
    call obj_as_index_clamped
    ERR_M1 .fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .overflow
    leave
    ret
.overflow:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C int"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC posix_int32_arg

;; posix.set_blocking(fd, blocking) -> None
;; Fails: 0
PSB_ARGS     equ 8
PSB_FD       equ 16
PSB_NONBLOCK equ 24
PSB_FRAME    equ 32
FIONBIO      equ 0x5421
DEF_FUNC posix_set_blocking, PSB_FRAME
    cmp rsi, 2
    jne .args
    mov [rbp - PSB_ARGS], rdi
    mov rdi, [rdi]
    call posix_int32_arg
    ERR_M1 .fail
    mov [rbp - PSB_FD], rax
    mov rdi, [rbp - PSB_ARGS]
    mov rdi, [rdi + 8]
    extern obj_is_true
    call obj_is_true
    ERR_M1 .fail
    xor eax, 1
    mov [rbp - PSB_NONBLOCK], eax
    mov rdi, [rbp - PSB_FD]
    mov esi, FIONBIO
    lea rdx, [rbp - PSB_NONBLOCK]
    call sys_ioctl
    test rax, rax
    js .oserror
    LOAD_NONE rax
    leave
    ret
.args:
    SET_EXC exc_TypeError_type, "set_blocking() takes exactly 2 arguments"
    jmp .fail
.oserror:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
.fail:
    RET_NULL
    leave
    ret
END_FUNC posix_set_blocking

;; posix.get_blocking(fd) -> bool
;; Fails: 0
F_GETFL equ 3
DEF_FUNC posix_get_blocking
    cmp rsi, 1
    jne .args
    mov rdi, [rdi]
    call posix_int32_arg
    ERR_M1 .fail
    mov rdi, rax
    mov esi, F_GETFL
    xor edx, edx
    call sys_fcntl
    test rax, rax
    js .oserror
    test eax, O_NONBLOCK
    lea rax, [rel bool_true]
    lea rcx, [rel bool_false]
    cmovne rax, rcx
    leave
    ret
.args:
    SET_EXC exc_TypeError_type, "get_blocking() takes exactly 1 argument"
    jmp .fail
.oserror:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
.fail:
    RET_NULL
    leave
    ret
END_FUNC posix_get_blocking

;; ============================================================================
;; posix.flock(fd, operation) -> None
;; Fails: 0
;;
;; BSD advisory locking, which is a syscall of its own rather than an fcntl
;; command: the two lock families do not see each other, and a program that
;; uses one has to keep using it.  lockf() is the fcntl family and is built on
;; posix.fcntl in lib/fcntl.py, where `struct flock` can be packed.
;; ============================================================================
PFL_OP    equ 16            ; flock operation across EINTR retries
PFL_S1    equ 24            ; spill slots, by nesting depth
PFL_FRAME equ 32            ; 16 + 8 slots + 8 pad, + 0 pushes = 32, 16-aligned
global posix_flock
DEF_FUNC posix_flock, PFL_FRAME
    cmp rsi, 2
    jne .pfl_argerr
    mov [rbp - PFL_S1], rdi
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pfl_fail
    mov rdi, [rbp - PFL_S1]
    mov [rbp - PFL_S1], rax
    mov rdi, [rdi + 8]
    call posix_int_arg
    ERR_M1 .pfl_fail
    mov [rbp - PFL_OP], rax
.pfl_retry:
    mov rdi, [rbp - PFL_S1]
    mov rsi, [rbp - PFL_OP]
    BLOCKING_CALL sys_flock
    cmp rax, -4                 ; -EINTR
    jne .pfl_done
    test qword [rel eval_breaker], EB_SIGNAL
    jz .pfl_retry
    call signal_run_pending
    test eax, eax
    jz .pfl_retry
    jmp .pfl_fail
.pfl_done:
    test rax, rax
    js .pfl_failed
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.pfl_failed:
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .pfl_fail
.pfl_argerr:
    SET_EXC exc_TypeError_type, "flock() takes exactly 2 arguments"
.pfl_fail:
    RET_NULL    ; leave drops whatever was pushed
    leave
    ret
END_FUNC posix_flock

%macro STATVFS_FIELD 2                  ; %1 = field idx, %2 = struct offset
    mov rbx, [rbp - PSVR_BUF]
    mov rdi, [rbx + %2]
    call val_from_i64
    mov rdx, rax
    mov rdi, [rbp - PSVR_OBJ]
    mov esi, %1
    call structseq_set
%endmacro

;; ============================================================================
;; posix_statvfs_result(rdi = struct statvfs *) -> rax = os.statvfs_result or 0
;;
;; Linux x86-64 struct statvfs (112 bytes):
;;   +0  f_bsize    +8  f_frsize   +16 f_blocks   +24 f_bfree    +32 f_bavail
;;   +40 f_files    +48 f_ffree    +56 f_favail   +64 f_fsid     +72 f_flag
;;   +80 f_namemax
;; Sequence order matches CPython's os.statvfs_result (10 sequence fields,
;; plus f_fsid as the 11th named-only field).
;; ============================================================================
PSVR_BUF   equ 8
PSVR_OBJ   equ 16
PSVR_FRAME equ 24                       ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL posix_statvfs_result, PSVR_FRAME
    push rbx
    mov [rbp - PSVR_BUF], rdi
    lea rdi, [rel statvfs_result_type]
    call structseq_new
    test rax, rax
    jz .psvr_out
    mov [rbp - PSVR_OBJ], rax

    STATVFS_FIELD 0,  0                 ; f_bsize
    STATVFS_FIELD 1,  8                 ; f_frsize
    STATVFS_FIELD 2,  16                ; f_blocks
    STATVFS_FIELD 3,  24                ; f_bfree
    STATVFS_FIELD 4,  32                ; f_bavail
    STATVFS_FIELD 5,  40                ; f_files
    STATVFS_FIELD 6,  48                ; f_ffree
    STATVFS_FIELD 7,  56                ; f_favail
    STATVFS_FIELD 8,  72                ; f_flag
    STATVFS_FIELD 9,  80                ; f_namemax
    STATVFS_FIELD 10, 64                ; f_fsid (named-only tail)

    mov rax, [rbp - PSVR_OBJ]
.psvr_out:
    pop rbx
    leave
    ret
END_FUNC posix_statvfs_result

;; ============================================================================
;; posix_statvfs(rdi = args, rsi = nargs) -> os.statvfs_result, or 0 on error
;; Accepts path (str/bytes/PathLike) or integer file descriptor.
;; ============================================================================
PSV_PATH  equ 8
PSV_OWNED equ 16
PSV_ERR   equ 24
PSV_BUF   equ 144                       ; 112-byte struct statvfs at [rbp-144..-33]
PSV_FRAME equ 144                       ; + 0 pushes = 144, 16-aligned
global posix_statvfs
DEF_FUNC posix_statvfs, PSV_FRAME
    NO_KEYWORDS_RET "statvfs() takes no keyword arguments", .psv_fail
    cmp rsi, 1
    jne .psv_argerr
    mov rdi, [rdi]
    mov [rbp - PSV_PATH], rdi

    call int_is_integer
    test eax, eax
    jnz .psv_fd

    mov rdi, [rbp - PSV_PATH]
    CSTRING rsi, "statvfs: path"
    mov edx, POSIX_PATH_KIND_FD
    call posix_path_arg
    ERR_NULL .psv_fail
    mov [rbp - PSV_OWNED], rdx
    mov rdi, rax
    lea rsi, [rbp - PSV_BUF]
    call statvfs wrt ..plt
    test eax, eax
    js .psv_path_err
    mov rdi, [rbp - PSV_OWNED]
    test rdi, rdi
    jz .psv_build
    call obj_decref
.psv_build:
    lea rdi, [rbp - PSV_BUF]
    call posix_statvfs_result
    leave
    ret

.psv_path_err:
    call __errno_location wrt ..plt
    mov edi, [rax]
    mov rsi, [rbp - PSV_PATH]
    mov rdx, [rbp - PSV_OWNED]
    call set_oserror_owned
    jmp .psv_fail

.psv_fd:
    mov rdi, [rbp - PSV_PATH]
    call posix_path_fd_arg
    ERR_M1 .psv_fail
    mov edi, eax
    lea rsi, [rbp - PSV_BUF]
    call fstatvfs wrt ..plt
    test eax, eax
    js .psv_fd_err
    lea rdi, [rbp - PSV_BUF]
    call posix_statvfs_result
    leave
    ret

.psv_fd_err:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .psv_fail

.psv_argerr:
    FAIL exc_TypeError_type, "statvfs() takes exactly 1 argument", .psv_fail
.psv_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_statvfs

;; ============================================================================
;; posix_fstatvfs(rdi = args, rsi = nargs) -> os.statvfs_result, or 0 on error
;; ============================================================================
PFSV_BUF   equ 112                      ; 112-byte struct statvfs
PFSV_FRAME equ 112                      ; + 0 pushes = 112, 16-aligned
global posix_fstatvfs
DEF_FUNC posix_fstatvfs, PFSV_FRAME
    NO_KEYWORDS_RET "fstatvfs() takes no keyword arguments", .pfsv_fail
    cmp rsi, 1
    jne .pfsv_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pfsv_fail
    mov edi, eax
    lea rsi, [rbp - PFSV_BUF]
    call fstatvfs wrt ..plt
    test eax, eax
    js .pfsv_err
    lea rdi, [rbp - PFSV_BUF]
    call posix_statvfs_result
    leave
    ret
.pfsv_err:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .pfsv_fail
.pfsv_argerr:
    FAIL exc_TypeError_type, "fstatvfs() takes exactly 1 argument", .pfsv_fail
.pfsv_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_fstatvfs

;; ============================================================================
;; posix.dup(fd, /) -> int fd (non-inheritable per PEP 446)
;; Fails: 0
;; ============================================================================
F_DUPFD_CLOEXEC equ 1030

global posix_dup
DEF_FUNC posix_dup, 16
    cmp rsi, 1
    jne .pdp_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pdp_fail
    mov rdi, rax
    mov esi, F_DUPFD_CLOEXEC
    xor edx, edx
    call sys_fcntl
    test rax, rax
    jns .pdp_ok
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .pdp_fail
.pdp_ok:
    mov rdi, rax
    call val_from_i64
    leave
    ret
.pdp_argerr:
    FAIL exc_TypeError_type, "dup() takes exactly one argument", .pdp_fail
.pdp_fail:
    RET_NULL
    leave
    ret
END_FUNC posix_dup

;; ============================================================================
;; posix.dup2(fd, fd2, inheritable=True) -> fd2
;; Fails: 0
;; ============================================================================
PD2_FD    equ 8
PD2_FD2   equ 16
PD2_INH   equ 24
PD2_HAVE  equ 32
PD2_NPOS  equ 40
PD2_ARGS  equ 48
PD2_I     equ 56
PD2_FD_I  equ 64
PD2_FRAME equ 64            ; + 2 pushes (rbx, r12) = 80, 16-aligned
global posix_dup2
DEF_FUNC posix_dup2, PD2_FRAME
    push rbx
    push r12
    mov [rbp - PD2_ARGS], rdi
    mov [rbp - PD2_NPOS], rsi
    mov qword [rbp - PD2_HAVE], 0
    mov qword [rbp - PD2_INH], 0

    mov r12, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test r12, r12
    jz .pd2_pos
    mov rax, [r12 + PyTupleObject.ob_size]
    sub [rbp - PD2_NPOS], rax

.pd2_pos:
    mov rax, [rbp - PD2_NPOS]
    cmp rax, 3
    ja .pd2_toomany
    mov rbx, [rbp - PD2_ARGS]
    test rax, rax
    jz .pd2_kw
    mov rcx, [rbx]
    mov [rbp - PD2_FD], rcx
    or qword [rbp - PD2_HAVE], 1
    cmp rax, 2
    jb .pd2_kw
    mov rcx, [rbx + 8]
    mov [rbp - PD2_FD2], rcx
    or qword [rbp - PD2_HAVE], 2
    cmp rax, 3
    jb .pd2_kw
    mov rcx, [rbx + 16]
    mov [rbp - PD2_INH], rcx
    or qword [rbp - PD2_HAVE], 4

.pd2_kw:
    test r12, r12
    jz .pd2_parse
    mov qword [rbp - PD2_I], 0
.pd2_kw_loop:
    mov rcx, [rbp - PD2_I]
    cmp rcx, [r12 + PyTupleObject.ob_size]
    jae .pd2_parse
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "inheritable"
    call str_data_cmp
    mov rcx, [rbp - PD2_I]
    test eax, eax
    jz .pd2_kw_inh
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "fd"
    call str_data_cmp
    mov rcx, [rbp - PD2_I]
    test eax, eax
    jz .pd2_kw_fd
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "fd2"
    call str_data_cmp
    mov rcx, [rbp - PD2_I]
    test eax, eax
    jnz .pd2_badkw
    test qword [rbp - PD2_HAVE], 2
    jnz .pd2_dup
    mov rdx, [rbp - PD2_NPOS]
    add rdx, rcx
    mov rbx, [rbp - PD2_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - PD2_FD2], rax
    or qword [rbp - PD2_HAVE], 2
    jmp .pd2_kw_next
.pd2_kw_fd:
    test qword [rbp - PD2_HAVE], 1
    jnz .pd2_dup
    mov rdx, [rbp - PD2_NPOS]
    add rdx, rcx
    mov rbx, [rbp - PD2_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - PD2_FD], rax
    or qword [rbp - PD2_HAVE], 1
    jmp .pd2_kw_next
.pd2_kw_inh:
    test qword [rbp - PD2_HAVE], 4
    jnz .pd2_dup
    mov rdx, [rbp - PD2_NPOS]
    add rdx, rcx
    mov rbx, [rbp - PD2_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - PD2_INH], rax
    or qword [rbp - PD2_HAVE], 4
.pd2_kw_next:
    inc qword [rbp - PD2_I]
    jmp .pd2_kw_loop

.pd2_parse:
    test qword [rbp - PD2_HAVE], 1
    jz .pd2_missing
    test qword [rbp - PD2_HAVE], 2
    jz .pd2_missing
    mov rdi, [rbp - PD2_FD]
    call posix_int_arg
    ERR_M1 .pd2_fail
    mov [rbp - PD2_FD_I], rax
    mov rdi, [rbp - PD2_FD2]
    call posix_int_arg
    ERR_M1 .pd2_fail
    mov rbx, rax                ; fd2
    mov r12d, 1                 ; default inheritable=True
    test qword [rbp - PD2_HAVE], 4
    jz .pd2_call
    mov rdi, [rbp - PD2_INH]
    call obj_is_true
    ERR_M1 .pd2_fail
    mov r12d, eax

.pd2_call:
    mov rdi, [rbp - PD2_FD_I]
    mov rsi, rbx
    test r12d, r12d
    jz .pd2_cloexec
    call sys_dup2
    jmp .pd2_check
.pd2_cloexec:
    mov edx, O_CLOEXEC
    call sys_dup3
.pd2_check:
    test rax, rax
    jns .pd2_ok
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .pd2_fail
.pd2_ok:
    mov rdi, rax
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret

.pd2_toomany:
    FAIL exc_TypeError_type, "dup2() takes at most 3 arguments", .pd2_fail
.pd2_missing:
    FAIL exc_TypeError_type, "dup2() missing required argument", .pd2_fail
.pd2_badkw:
    FAIL exc_TypeError_type, "dup2() got an unexpected keyword argument", .pd2_fail
.pd2_dup:
    FAIL exc_TypeError_type, "dup2() got multiple values for argument", .pd2_fail
.pd2_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_dup2

section .rodata
sv_name: db "os.statvfs_result", 0
sv_f0:   db "f_bsize", 0
sv_f1:   db "f_frsize", 0
sv_f2:   db "f_blocks", 0
sv_f3:   db "f_bfree", 0
sv_f4:   db "f_bavail", 0
sv_f5:   db "f_files", 0
sv_f6:   db "f_ffree", 0
sv_f7:   db "f_favail", 0
sv_f8:   db "f_flag", 0
sv_f9:   db "f_namemax", 0
sv_f10:  db "f_fsid", 0

align 8
sv_fields:
    dq sv_f0,  0
    dq sv_f1,  1
    dq sv_f2,  2
    dq sv_f3,  3
    dq sv_f4,  4
    dq sv_f5,  5
    dq sv_f6,  6
    dq sv_f7,  7
    dq sv_f8,  8
    dq sv_f9,  9
    dq sv_f10, 10

align 8
sv_desc:
    dq 10
    dq 11
    dq sv_fields

section .data
align 8
global statvfs_result_type
statvfs_result_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq sv_name                  ; tp_name
    dq PyTupleObject_size + 1*8 ; tp_basicsize (10 sequence + 1 named-only tail)
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq structseq_getattr        ; tp_getattr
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
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq sv_desc                  ; STRUCTSEQ_DESC
