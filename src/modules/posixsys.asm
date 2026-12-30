;; ============================================================================
;; posixsys.asm -- PTY, wait3/4/id, random/eventfd/memfd/pipe2, file advice/
;; locking/nodes/devices, fchown/lchown/chroot, confstr/fpathconf.
;; ============================================================================

%include "src/include/object.inc"
%include "src/include/macros.inc"
%include "interpstate.inc"
%include "attach.inc"
%include "src/include/threadstate.inc"
%include "src/include/value.inc"
%include "posixpath.inc"
%include "errno.inc"
%include "audit.inc"

extern posix_uint_arg
extern posix_pid_arg
extern posix_path_fd_arg
extern posix_off_arg
extern posix_int_arg
extern posix_dev_arg
extern audit_emit_cstr0
extern audit_emit_typed
extern audit_posix_path_val

extern dict_set_str
extern dict_new
extern tuple_new
extern str_from_cstr_heap
extern bytes_new
extern builtin_func_new
extern obj_decref
extern obj_as_index
extern int_from_sm2
extern set_oserror
extern set_exception
extern set_type_error_counted
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_OverflowError_type
extern str_data_cmp
extern ap_malloc
extern ap_free
extern posix_path_arg
extern structseq_init_type
extern structseq_new
extern structseq_set
extern structseq_dealloc
extern structseq_repr
extern structseq_getattr
extern type_type
extern str_type
extern signal_run_pending
extern __errno_location

extern openpty
extern forkpty
extern login_tty
extern fcntl
extern system
extern sys_pipe2
extern getrandom
extern eventfd
extern eventfd_read
extern eventfd_write
extern memfd_create
extern wait3
extern wait4
extern waitid
extern posix_fadvise
extern posix_fallocate
extern lockf
extern mkfifoat
extern mknodat
extern fchown
extern lchown
extern chroot
extern confstr
extern int_to_i64
extern int_is_integer
extern fpathconf
extern posix_fildes_arg
extern pathconf
extern fdatasync
extern sync
extern killpg
extern nice
extern getloadavg
extern getlogin
extern ctermid
extern ttyname
extern tcgetpgrp

PS_F_SETFD         equ 2
PS_FD_CLOEXEC      equ 1
PS_AT_FDCWD        equ -100
PS_O_FSYNC         equ 0x101000
PS_PIDFD_NONBLOCK  equ 0x800
PS_EFD_SEMAPHORE   equ 1
PS_EFD_CLOEXEC     equ 0o2000000
PS_EFD_NONBLOCK    equ 0o4000
PS_MFD_CLOEXEC     equ 1
PS_MFD_ALLOW_SEAL  equ 2
PS_MFD_HUGETLB     equ 4
PS_MFD_HUGE_SHIFT  equ 26
PS_MFD_HUGE_MASK   equ 0x3f
PS_MFD_HUGE_64KB   equ (16 << 26)
PS_MFD_HUGE_512KB  equ (19 << 26)
PS_MFD_HUGE_1MB    equ (20 << 26)
PS_MFD_HUGE_2MB    equ (21 << 26)
PS_MFD_HUGE_8MB    equ (23 << 26)
PS_MFD_HUGE_16MB   equ (24 << 26)
PS_MFD_HUGE_32MB   equ (25 << 26)
PS_MFD_HUGE_256MB  equ (28 << 26)
PS_MFD_HUGE_512MB  equ (29 << 26)
PS_MFD_HUGE_1GB    equ (30 << 26)
PS_MFD_HUGE_2GB    equ (31 << 26)
PS_MFD_HUGE_16GB   equ (34 << 26)
PS_F_ULOCK         equ 0
PS_F_LOCK          equ 1
PS_F_TLOCK         equ 2
PS_F_TEST          equ 3

section .text

;; Helper: set_oserror(errno, 0) -> 0
DEF_FUNC_LOCAL psys_ret_errno, 16
    call __errno_location
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    xor eax, eax
    leave
    ret
END_FUNC psys_ret_errno

;; Helper: build 16-tuple from struct rusage (rdi = struct rusage *) -> tuple or 0
;; Same field order as posix_getrusage (2 floats + 14 ints).
PRU_BUF   equ 8
PRU_TUP   equ 16
PRU_FRAME equ 32            ; + 2 pushes = 48
DEF_FUNC_LOCAL psys_rusage_tuple, PRU_FRAME
    push rbx
    push r12
    mov [rbp - PRU_BUF], rdi
    mov edi, 16
    call tuple_new
    test rax, rax
    jz .pru_fail
    mov [rbp - PRU_TUP], rax
    mov rbx, [rbp - PRU_BUF]

    ; [0] ru_utime = tv_sec + tv_usec / 1e6
    cvtsi2sd xmm0, qword [rbx]
    cvtsi2sd xmm1, qword [rbx + 8]
    divsd xmm1, [rel psys_1e6]
    addsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rcx
    mov rdx, [rbp - PRU_TUP]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [rdx], rax

    ; [1] ru_stime
    cvtsi2sd xmm0, qword [rbx + 16]
    cvtsi2sd xmm1, qword [rbx + 24]
    divsd xmm1, [rel psys_1e6]
    addsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rcx
    mov rdx, [rbp - PRU_TUP]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [rdx + 8], rax

    ; [2..15] 14 long fields starting at rbx + 32
    mov r12d, 2
.pru_loop:
    cmp r12d, 16
    jge .pru_done
    mov rdi, [rbx + r12*8 + 16]
    call val_from_i64
    mov rdx, [rbp - PRU_TUP]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [rdx + r12*8], rax
    inc r12d
    jmp .pru_loop
.pru_done:
    mov rax, [rbp - PRU_TUP]
    pop r12
    pop rbx
    leave
    ret
.pru_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_rusage_tuple

;; psys_openpty() -> (master_fd, slave_fd)
;; Fails: 0
OPT_M     equ 4
OPT_S     equ 8
OPT_TUP   equ 16
OPT_FRAME equ 32
DEF_FUNC_LOCAL psys_openpty, OPT_FRAME
    test rsi, rsi
    jnz .opt_argerr
    lea rdi, [rbp - OPT_M]
    lea rsi, [rbp - OPT_S]
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    call openpty
    test eax, eax
    js .opt_err
    ; PEP 446: mark both descriptors non-inheritable
    mov edi, [rbp - OPT_M]
    mov esi, PS_F_SETFD
    mov edx, PS_FD_CLOEXEC
    xor eax, eax
    call fcntl
    mov edi, [rbp - OPT_S]
    mov esi, PS_F_SETFD
    mov edx, PS_FD_CLOEXEC
    xor eax, eax
    call fcntl
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .opt_fail
    mov [rbp - OPT_TUP], rax
    movsxd rdi, dword [rbp - OPT_M]
    call val_from_i64
    mov rcx, [rbp - OPT_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    movsxd rdi, dword [rbp - OPT_S]
    call val_from_i64
    mov rcx, [rbp - OPT_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, [rbp - OPT_TUP]
    leave
    ret
.opt_err:
    call psys_ret_errno
    leave
    ret
.opt_argerr:
    CSTRING rdi, "openpty() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.opt_fail:
    RET_NULL
    leave
    ret
END_FUNC psys_openpty

;; psys_forkpty() -> (pid, master_fd)
;; Uses openpty + rt_fork + login_tty so STW, allocator/runtime locks, and
;; os.register_at_fork hooks stay consistent across threaded forkpty().
;; Fails: 0
FPT_M     equ 4
FPT_S     equ 8
FPT_PID   equ 12
FPT_ERR   equ 16
FPT_TUP   equ 24
FPT_FRAME equ 32
DEF_FUNC_LOCAL psys_forkpty, FPT_FRAME
    test rsi, rsi
    jnz .fpt_argerr
    extern interp_finalizing
    cmp qword [rel interp_finalizing], 0
    jne .fpt_finalizing
    INTERP_GET rax, id
    test rax, rax
    jnz .fpt_subinterp
    CSTRING rdi, "os.forkpty"
    call audit_emit_cstr0
    ERR_M1 .fpt_fail
    mov dword [rbp - FPT_M], -1
    mov dword [rbp - FPT_S], -1
    lea rdi, [rbp - FPT_M]
    lea rsi, [rbp - FPT_S]
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    call openpty
    test eax, eax
    js .fpt_err
    extern pm_atfork_before, pm_atfork_parent, pm_atfork_child
    extern posix_run_fork_hooks
    mov rdi, [rel pm_atfork_before]
    mov esi, 1
    call posix_run_fork_hooks
    extern imp_fork_before, imp_fork_after_parent, imp_fork_after_child
    call imp_fork_before
    extern rt_fork
    call rt_fork
    test rax, rax
    jl .fpt_fork_err_unlock
    mov [rbp - FPT_PID], eax
    test eax, eax
    jz .fpt_child
    call imp_fork_after_parent
    ; Parent: close slave fd, set FD_CLOEXEC on master fd, run parent hooks.
    mov edi, [rbp - FPT_S]
    extern close
    call close
    mov edi, [rbp - FPT_M]
    mov esi, PS_F_SETFD
    mov edx, PS_FD_CLOEXEC
    xor eax, eax
    call fcntl
    mov rdi, [rel pm_atfork_parent]
    xor esi, esi
    call posix_run_fork_hooks
    extern posix_warn_fork_threads
    CSTRING rdi, "forkpty"
    call posix_warn_fork_threads
    jmp .fpt_make
.fpt_fork_err_unlock:
    push rax
    sub rsp, 8
    call imp_fork_after_parent
    add rsp, 8
    pop rax
    jmp .fpt_fork_err
.fpt_child:
    call imp_fork_after_child
    mov edi, [rbp - FPT_M]
    call close
    mov dword [rbp - FPT_M], -1
    mov edi, [rbp - FPT_S]
    call login_tty
    extern signal_after_fork_child
    call signal_after_fork_child
    extern native_asyncio_clear_running_loop
    call native_asyncio_clear_running_loop
    mov rdi, [rel pm_atfork_child]
    xor esi, esi
    call posix_run_fork_hooks
.fpt_make:
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fpt_fail
    mov [rbp - FPT_TUP], rax
    movsxd rdi, dword [rbp - FPT_PID]
    call val_from_i64
    mov rcx, [rbp - FPT_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    movsxd rdi, dword [rbp - FPT_M]
    call val_from_i64
    mov rcx, [rbp - FPT_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, [rbp - FPT_TUP]
    leave
    ret
.fpt_fork_err:
    neg rax
    mov [rbp - FPT_ERR], eax
    mov edi, [rbp - FPT_M]
    call close
    mov edi, [rbp - FPT_S]
    call close
    mov edi, [rbp - FPT_ERR]
    xor esi, esi
    call set_oserror
    jmp .fpt_fail
.fpt_err:
    call psys_ret_errno
    leave
    ret
.fpt_subinterp:
    extern exc_RuntimeError_type
    SET_EXC exc_RuntimeError_type, "fork not supported for subinterpreters"
    jmp .fpt_fail
.fpt_finalizing:
    SET_EXC exc_RuntimeError_type, "can't fork at interpreter shutdown"
    jmp .fpt_fail
.fpt_argerr:
    CSTRING rdi, "forkpty() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.fpt_fail:
    RET_NULL
    leave
    ret
END_FUNC psys_forkpty

;; psys_login_tty(fd) -> None
;; Fails: 0
DEF_FUNC_LOCAL psys_login_tty, 16
    cmp rsi, 1
    jne .lt_argerr
    mov rdi, [rdi]
    call posix_fildes_arg
    ERR_M1 .lt_fail
    mov edi, eax
    call login_tty
    test eax, eax
    js .lt_err
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.lt_err:
    call psys_ret_errno
    leave
    ret
.lt_argerr:
    CSTRING rdi, "login_tty() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.lt_fail:
    RET_NULL
    leave
    ret
END_FUNC psys_login_tty

;; ============================================================================
;; system(command) -> int exit status
;; Fails: 0
;; ============================================================================
PSYSTEM_CMD   equ 8
PSYSTEM_OWN   equ 16
PSYSTEM_FRAME equ 16            ; + 2 pushes = 32
DEF_FUNC_LOCAL psys_system, PSYSTEM_FRAME
    push rbx
    push r12
    mov qword [rbp - PSYSTEM_OWN], 0
    cmp rsi, 1
    jne .sy_argerr
    mov rdi, [rdi]
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .sy_fail
    mov [rbp - PSYSTEM_CMD], rax
    mov [rbp - PSYSTEM_OWN], rdx

    CSTRING rdi, "os.system"
    mov esi, AUDIT_D1(AUDIT_T_BYTES)
    mov rdx, rax
    call audit_emit_typed       ; err: tested below before releasing PSYSTEM_OWN
    test rax, rax
    jns .sy_run
    mov rdi, [rbp - PSYSTEM_OWN]
    test rdi, rdi
    jz .sy_fail
    call obj_decref
    jmp .sy_fail
.sy_run:
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - PSYSTEM_CMD]
    call system
    mov ebx, eax
    ALLOW_THREADS_END

    mov rdi, [rbp - PSYSTEM_OWN]
    test rdi, rdi
    jz .sy_no_own
    call obj_decref
.sy_no_own:
    movsxd rdi, ebx
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.sy_argerr:
    CSTRING rdi, "system() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.sy_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_system

;; ============================================================================
;; pipe2(flags) -> (rfd, wfd)
;; Fails: 0
;; ============================================================================
P2_FDS   equ 8
P2_TUP   equ 16
P2_FRAME equ 32
DEF_FUNC_LOCAL psys_pipe2, P2_FRAME
    cmp rsi, 1
    jne .p2_argerr
    mov rdi, [rdi]
    call posix_int_arg           ; err: checked via current_exception (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .p2_fail
    cmp rax, 0x7FFFFFFF
    jg .p2_overflow
    mov rcx, -0x80000000
    cmp rax, rcx
    jl .p2_overflow
    lea rdi, [rbp - P2_FDS]
    mov esi, eax
    call sys_pipe2
    test rax, rax
    js .p2_oserr
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .p2_fail
    mov [rbp - P2_TUP], rax
    movsxd rdi, dword [rbp - P2_FDS]
    call val_from_i64
    mov rcx, [rbp - P2_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    movsxd rdi, dword [rbp - P2_FDS + 4]
    call val_from_i64
    mov rcx, [rbp - P2_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, [rbp - P2_TUP]
    leave
    ret
.p2_oserr:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .p2_fail
.p2_overflow:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C int"
    jmp .p2_fail
.p2_argerr:
    CSTRING rdi, "pipe2() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.p2_fail:
    RET_NULL
    leave
    ret
END_FUNC psys_pipe2

;; ============================================================================
;; getrandom(size, flags=0) -> bytes
;; Fails: 0
;; ============================================================================
GR_SIZE  equ 8
GR_FLAGS equ 16
GR_BUF   equ 24
GR_FRAME equ 32             ; + 2 pushes = 48
DEF_FUNC_LOCAL psys_getrandom, GR_FRAME
    push rbx
    push r12
    mov qword [rbp - GR_FLAGS], 0
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rax, rax
    jz .gr_pos
    ; Support flags= keyword
    mov rcx, [rax + PyTupleObject.ob_size]
    cmp rcx, 1
    jne .gr_argerr
    cmp rsi, 2
    jne .gr_argerr
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdx, [rdx]
    push rdi
    push rsi
    lea rdi, [rdx + PyStrObject.data]
    CSTRING rsi, "flags"
    call str_data_cmp
    pop rsi
    pop rdi
    test eax, eax
    jnz .gr_argerr
.gr_pos:
    cmp rsi, 1
    jl .gr_argerr
    cmp rsi, 2
    jg .gr_argerr
    mov rbx, rdi
    mov r12, rsi
    mov rdi, [rbx]
    call obj_as_index
    ERR_M1 .gr_fail
    test rax, rax
    jl .gr_neg
    mov [rbp - GR_SIZE], rax
    cmp r12, 2
    jl .gr_alloc
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .gr_fail
    mov [rbp - GR_FLAGS], rax
.gr_alloc:
    mov rdi, [rbp - GR_SIZE]
    test rdi, rdi
    jnz .gr_do_alloc
    mov edi, 1
.gr_do_alloc:
    call ap_malloc
    test rax, rax
    jz .gr_fail
    mov [rbp - GR_BUF], rax
.gr_retry:
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - GR_BUF]
    mov rsi, [rbp - GR_SIZE]
    mov edx, [rbp - GR_FLAGS]
    call getrandom
    mov r12, rax
    xor ebx, ebx
    test rax, rax
    jns .gr_no_err
    call __errno_location
    mov ebx, [rax]
.gr_no_err:
    ALLOW_THREADS_END

    test r12, r12
    jns .gr_ok
    cmp ebx, EINTR
    jne .gr_oserr
    call signal_run_pending     ; err: checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .gr_free_fail
    jmp .gr_retry

.gr_ok:
    mov rdi, r12
    call bytes_new
    mov rbx, rax
    test rbx, rbx
    jz .gr_free_fail
    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - GR_BUF]
    mov rcx, r12
    rep movsb
    mov rdi, [rbp - GR_BUF]
    call ap_free
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.gr_oserr:
    mov rdi, [rbp - GR_BUF]
    call ap_free
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .gr_fail
.gr_free_fail:
    mov rdi, [rbp - GR_BUF]
    call ap_free
    jmp .gr_fail
.gr_neg:
    mov edi, EINVAL
    xor esi, esi
    call set_oserror
    jmp .gr_fail
.gr_argerr:
    SET_EXC exc_TypeError_type, "getrandom() expected 1 or 2 arguments"
.gr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_getrandom

;; ============================================================================
;; psys_eventfd(initval, flags=EFD_CLOEXEC) -> fd
;; Fails: 0
;; ============================================================================
EFD_INIT  equ 8
EFD_FLAGS equ 16
EFD_KW1   equ 24                ; out[1] = flags
EFD_KW0   equ 32                ; out[0] = initval (base for math_bind_kw_named)
EFD_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL psys_eventfd, EFD_FRAME
    push rbx
    push r12
    mov qword [rbp - EFD_FLAGS], PS_EFD_CLOEXEC
    mov qword [rbp - EFD_KW0], 0
    mov qword [rbp - EFD_KW1], 0
    mov rbx, rdi
    lea rdx, [rel efd_kwnames]
    lea rcx, [rbp - EFD_KW0]
    lea r8, [rel psys_n_eventfd]
    extern math_bind_kw_named
    call math_bind_kw_named
    ERR_M1 .efd_fail
    ; rax = positional count; merge positionals into EFD_KW0 / EFD_KW1
    cmp rax, 2
    ja .efd_argerr
    test rax, rax
    jz .efd_check_init
    cmp qword [rbp - EFD_KW0], 0
    jne .efd_dup_kw
    mov rcx, [rbx]
    mov [rbp - EFD_KW0], rcx
    cmp rax, 2
    jb .efd_check_init
    cmp qword [rbp - EFD_KW1], 0
    jne .efd_dup_kw
    mov rcx, [rbx + 8]
    mov [rbp - EFD_KW1], rcx
.efd_check_init:
    mov rdi, [rbp - EFD_KW0]
    test rdi, rdi
    jz .efd_argerr
    call posix_uint_arg
    ERR_M1 .efd_fail
    test rax, rax
    jl .efd_neg
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    ja .efd_ovf
    mov [rbp - EFD_INIT], rax
    mov rdi, [rbp - EFD_KW1]
    test rdi, rdi
    jz .efd_do
    call posix_int_arg
    ERR_M1 .efd_fail
    mov [rbp - EFD_FLAGS], rax
.efd_do:
    mov edi, [rbp - EFD_INIT]
    mov esi, [rbp - EFD_FLAGS]
    call eventfd
    test eax, eax
    js .efd_err
    movsxd rdi, eax
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.efd_err:
    call psys_ret_errno
    pop r12
    pop rbx
    leave
    ret
.efd_dup_kw:
    SET_EXC exc_TypeError_type, "eventfd() got multiple values for argument"
    jmp .efd_fail
.efd_neg:
    SET_EXC exc_ValueError_type, "eventfd initval must be non-negative"
    jmp .efd_fail
.efd_ovf:
    SET_EXC exc_OverflowError_type, "eventfd initval out of range"
    jmp .efd_fail
.efd_argerr:
    SET_EXC exc_TypeError_type, "eventfd() takes 1 or 2 arguments"
.efd_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_eventfd

section .rodata
efd_kw_initval: db "initval", 0
efd_kw_flags:   db "flags", 0
align 8
efd_kwnames:    dq efd_kw_initval, efd_kw_flags, 0
section .text

;; psys_eventfd_read(fd) -> int
;; Fails: 0
EFR_VAL   equ 8
EFR_FRAME equ 16            ; + 2 pushes = 32
DEF_FUNC_LOCAL psys_eventfd_read, EFR_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .efr_argerr
    mov rdi, [rdi]
    call posix_fildes_arg
    ERR_M1 .efr_fail
    mov r12d, eax
.efr_retry:
    ALLOW_THREADS_BEGIN
    mov edi, r12d
    lea rsi, [rbp - EFR_VAL]
    call eventfd_read
    mov ebx, eax
    xor r12d, r12d
    test eax, eax
    jns .efr_no_err
    call __errno_location
    mov r12d, [rax]
.efr_no_err:
    ALLOW_THREADS_END
    test ebx, ebx
    jns .efr_ok
    mov edi, r12d
    xor esi, esi
    call set_oserror
    jmp .efr_fail
.efr_ok:
    mov rdi, [rbp - EFR_VAL]
    xor esi, esi
    xor edx, edx
    call int_from_sm2
    pop r12
    pop rbx
    leave
    ret
.efr_argerr:
    CSTRING rdi, "eventfd_read() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.efr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_eventfd_read

;; psys_eventfd_write(fd, val) -> None (val is unsigned 64-bit integer)
;; Fails: 0
EFW_FD    equ 8
EFW_VAL   equ 16
EFW_LIMB  equ 24
EFW_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL psys_eventfd_write, EFW_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .efw_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_fildes_arg
    ERR_M1 .efw_fail
    mov [rbp - EFW_FD], rax
    mov rdi, [rbx + 8]
    ; Convert val to uint64 via __index__ + int_view (accepts 0 .. 2**64 - 1).
    V_IS_INT rdi, rax
    jae .efw_imm
    extern obj_as_index_object
    call obj_as_index_object
    ERR_NULL .efw_fail
    mov r12, rax
    V_IS_INT r12, rax
    jae .efw_imm_r12
    mov rdi, r12
    lea r8, [rbp - EFW_LIMB]
    extern int_view
    call int_view               ; rax = limbs*, rdx = signed count
    test rdx, rdx
    jl .efw_neg_decref
    jz .efw_zero_decref
    cmp rdx, 1
    jg .efw_ovf_decref
    mov rax, [rax]
    mov [rbp - EFW_VAL], rax
    mov rdi, r12
    call obj_decref
    jmp .efw_do_write
.efw_zero_decref:
    mov qword [rbp - EFW_VAL], 0
    mov rdi, r12
    call obj_decref
    jmp .efw_do_write
.efw_neg_decref:
    mov rdi, r12
    call obj_decref
    jmp .efw_neg
.efw_ovf_decref:
    mov rdi, r12
    call obj_decref
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C unsigned long long"
    jmp .efw_fail
.efw_imm_r12:
    mov rdi, r12
.efw_imm:
    V_TO_I64 rdi
    test rdi, rdi
    jl .efw_neg
    mov [rbp - EFW_VAL], rdi
.efw_do_write:

    ALLOW_THREADS_BEGIN
    mov edi, [rbp - EFW_FD]
    mov rsi, [rbp - EFW_VAL]
    call eventfd_write
    mov ebx, eax
    xor r12d, r12d
    test eax, eax
    jns .efw_no_err
    call __errno_location
    mov r12d, [rax]
.efw_no_err:
    ALLOW_THREADS_END
    test ebx, ebx
    jns .efw_ok
    mov edi, r12d
    xor esi, esi
    call set_oserror
    jmp .efw_fail
.efw_ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.efw_neg:
    SET_EXC exc_ValueError_type, "eventfd value must be non-negative"
    jmp .efw_fail
.efw_argerr:
    CSTRING rdi, "eventfd_write() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.efw_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_eventfd_write

;; ============================================================================
;; memfd_create(name, flags=MFD_CLOEXEC) -> fd
;; Fails: 0
;; ============================================================================
MFC_NAME  equ 8
MFC_OWN   equ 16
MFC_FLAGS equ 24
MFC_FRAME equ 32            ; + 2 pushes = 48
DEF_FUNC_LOCAL psys_memfd_create, MFC_FRAME
    push rbx
    push r12
    mov qword [rbp - MFC_OWN], 0
    mov qword [rbp - MFC_FLAGS], PS_MFD_CLOEXEC
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp rsi, 1
    jl .mfc_argerr
    cmp rsi, 2
    jg .mfc_argerr
    mov rbx, rdi
    mov r12, rsi
    mov rdi, [rbx]
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .mfc_fail
    mov [rbp - MFC_NAME], rax
    mov [rbp - MFC_OWN], rdx
    cmp r12, 2
    jl .mfc_do
    mov rdi, [rbx + 8]
    call obj_as_index_object
    ERR_NULL .mfc_fail_own
    push rax
    push rax
    mov rdi, rax
    call int_to_i64             ; truncates, as the "I" format does
    mov [rbp - MFC_FLAGS], rax
    pop rdi
    pop rax
    DECREF_V rdi, rax
.mfc_do:
    mov rdi, [rbp - MFC_NAME]
    mov esi, [rbp - MFC_FLAGS]
    call memfd_create
    mov ebx, eax
    mov rdi, [rbp - MFC_OWN]
    test rdi, rdi
    jz .mfc_no_own
    call obj_decref
.mfc_no_own:
    test ebx, ebx
    js .mfc_err
    movsxd rdi, ebx
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.mfc_err:
    call psys_ret_errno
    pop r12
    pop rbx
    leave
    ret
.mfc_fail_own:
    mov rdi, [rbp - MFC_OWN]
    test rdi, rdi
    jz .mfc_fail
    call obj_decref
    jmp .mfc_fail
.mfc_argerr:
    SET_EXC exc_TypeError_type, "memfd_create() takes 1 or 2 arguments"
.mfc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_memfd_create

;; ============================================================================
;; wait3(options) and wait4(pid, options) -> (pid, status, rusage)
;; Fails: 0
;; ============================================================================
W34_PID   equ 8
W34_OPT   equ 16
W34_ST    equ 24
W34_RES   equ 32
W34_TUP   equ 40
W34_RU    equ 192           ; 144-byte struct rusage at [rbp-192..-48]
W34_FRAME equ 208           ; + 2 pushes = 224
DEF_FUNC_LOCAL psys_wait3, W34_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .w3_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .w3_fail
    mov [rbp - W34_OPT], rax
    mov qword [rbp - W34_PID], -1
    jmp psys_wait34_common
.w3_argerr:
    CSTRING rdi, "wait3() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.w3_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_wait3

;; psys_wait4(pid, options) -> (pid, status, rusage)
;; Fails: 0
DEF_FUNC_LOCAL psys_wait4, W34_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .w4_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_pid_arg
    ERR_M1 .w4_fail
    mov [rbp - W34_PID], rax
    mov rdi, [rbx + 8]
    call posix_pid_arg
    ERR_M1 .w4_fail
    mov [rbp - W34_OPT], rax
    jmp psys_wait34_common
.w4_argerr:
    CSTRING rdi, "wait4() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.w4_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

;; psys_wait34_common: the wait itself and the (pid, status, rusage) answer,
;; once W34_PID and W34_OPT are filled in.  psys_wait3 jumps here too: its
;; frame is W34_FRAME with rbx and r12 pushed, the same as this function's,
;; so every exit below is right for either.
psys_wait34_common:
    mov dword [rbp - W34_ST], 0
    ; Zero struct rusage before wait4 so WNOHANG returning pid 0 reports zeros
    ; rather than uninitialized stack bytes.
    lea rdi, [rbp - W34_RU]
    xor esi, esi
    mov edx, 144
    extern ap_memset
    call ap_memset
.w34_retry:
    ALLOW_THREADS_BEGIN
    mov edi, [rbp - W34_PID]
    lea rsi, [rbp - W34_ST]
    mov edx, [rbp - W34_OPT]
    lea rcx, [rbp - W34_RU]
    call wait4
    mov r12d, eax
    xor ebx, ebx
    test eax, eax
    jns .w34_no_err
    call __errno_location
    mov ebx, [rax]
.w34_no_err:
    ALLOW_THREADS_END

    test r12d, r12d
    jns .w34_ok
    cmp ebx, EINTR
    jne .w34_oserr
    call signal_run_pending     ; err: checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .w34_fail
    jmp .w34_retry

.w34_ok:
    mov [rbp - W34_RES], r12d
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .w34_fail
    mov [rbp - W34_TUP], rax
    movsxd rdi, dword [rbp - W34_RES]
    call val_from_i64
    mov rcx, [rbp - W34_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    movsxd rdi, dword [rbp - W34_ST]
    call val_from_i64
    mov rcx, [rbp - W34_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    lea rdi, [rbp - W34_RU]
    call psys_rusage_tuple
    test rax, rax
    jz .w34_fail_tup
    mov rcx, [rbp - W34_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 16], rax
    mov rax, [rbp - W34_TUP]
    pop r12
    pop rbx
    leave
    ret
.w34_fail_tup:
    mov rdi, [rbp - W34_TUP]
    call obj_decref
    jmp .w34_fail
.w34_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
.w34_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_wait4

;; ============================================================================
;; waitid(idtype, id, options) -> waitid_result or None
;; Fails: 0
;; ============================================================================
WID_TYPE  equ 8
WID_ID    equ 16
WID_OPT   equ 24
WID_OBJ   equ 32
WID_INFO  equ 160           ; 128-byte siginfo_t
WID_FRAME equ 176           ; + 2 pushes = 192
DEF_FUNC_LOCAL psys_waitid, WID_FRAME
    push rbx
    push r12
    cmp rsi, 3
    jne .wid_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_pid_arg
    ERR_M1 .wid_fail
    mov [rbp - WID_TYPE], rax
    mov rdi, [rbx + 8]
    call posix_pid_arg
    ERR_M1 .wid_fail
    mov [rbp - WID_ID], rax
    mov rdi, [rbx + 16]
    call posix_pid_arg
    ERR_M1 .wid_fail
    mov [rbp - WID_OPT], rax

.wid_retry:
    ; Zero siginfo_t so si_pid == 0 cleanly detects WNOHANG no-child
    xor eax, eax
    mov ecx, 16
    lea rdx, [rbp - WID_INFO]
.wid_z:
    mov [rdx], rax
    add rdx, 8
    dec ecx
    jnz .wid_z

    ALLOW_THREADS_BEGIN
    mov edi, [rbp - WID_TYPE]
    mov esi, [rbp - WID_ID]
    lea rdx, [rbp - WID_INFO]
    mov ecx, [rbp - WID_OPT]
    call waitid
    mov r12d, eax
    xor ebx, ebx
    test eax, eax
    jns .wid_no_err
    call __errno_location
    mov ebx, [rax]
.wid_no_err:
    ALLOW_THREADS_END

    test r12d, r12d
    jns .wid_ok
    cmp ebx, EINTR
    jne .wid_oserr
    call signal_run_pending     ; err: checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .wid_fail
    jmp .wid_retry

.wid_ok:
    ; If WNOHANG returned with no child ready, si_pid == 0 -> return None
    cmp dword [rbp - WID_INFO + 16], 0
    je .wid_none

    lea rdi, [rel waitid_result_type]
    call structseq_new
    test rax, rax
    jz .wid_fail
    mov [rbp - WID_OBJ], rax
    mov r12, rax
    ; 0: si_pid (+16, int32)
    movsxd rdi, dword [rbp - WID_INFO + 16]
    call val_from_i64
    mov rdi, r12
    xor esi, esi
    mov rdx, rax
    call structseq_set
    ; 1: si_uid (+20, uint32)
    mov edi, dword [rbp - WID_INFO + 20]
    call val_from_i64
    mov rdi, r12
    mov esi, 1
    mov rdx, rax
    call structseq_set
    ; 2: si_signo (+0, int32)
    movsxd rdi, dword [rbp - WID_INFO + 0]
    call val_from_i64
    mov rdi, r12
    mov esi, 2
    mov rdx, rax
    call structseq_set
    ; 3: si_status (+24, int32)
    movsxd rdi, dword [rbp - WID_INFO + 24]
    call val_from_i64
    mov rdi, r12
    mov esi, 3
    mov rdx, rax
    call structseq_set
    ; 4: si_code (+8, int32)
    movsxd rdi, dword [rbp - WID_INFO + 8]
    call val_from_i64
    mov rdi, r12
    mov esi, 4
    mov rdx, rax
    call structseq_set
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.wid_none:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.wid_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .wid_fail
.wid_argerr:
    CSTRING rdi, "waitid() takes exactly 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.wid_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_waitid

;; ============================================================================
;; posix_fadvise(fd, offset, length, advice) -> None
;; posix_fallocate(fd, offset, length) -> None
;; lockf(fd, cmd, length) -> None
;; Fails: 0
;; ============================================================================
PF_FD    equ 8
PF_OFF   equ 16
PF_LEN   equ 24
PF_FRAME equ 32             ; + 2 pushes = 48
DEF_FUNC_LOCAL psys_posix_fadvise, PF_FRAME
    push rbx
    push r12
    cmp rsi, 4
    jne .pfa_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pfa_fail
    mov [rbp - PF_FD], rax
    mov rdi, [rbx + 8]
    call posix_off_arg
    ERR_M1 .pfa_fail
    mov [rbp - PF_OFF], rax
    mov rdi, [rbx + 16]
    call posix_off_arg
    ERR_M1 .pfa_fail
    mov [rbp - PF_LEN], rax
    mov rdi, [rbx + 24]
    call posix_int_arg
    ERR_M1 .pfa_fail
    mov edi, [rbp - PF_FD]
    mov rsi, [rbp - PF_OFF]
    mov rdx, [rbp - PF_LEN]
    mov ecx, eax
    call posix_fadvise
    test eax, eax
    jnz .pfa_oserr
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pfa_oserr:
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .pfa_fail
.pfa_argerr:
    CSTRING rdi, "posix_fadvise() takes exactly 4 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.pfa_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_posix_fadvise

;; psys_posix_fallocate(fd, offset, length) -> None
;; Fails: 0
DEF_FUNC_LOCAL psys_posix_fallocate, PF_FRAME
    push rbx
    push r12
    cmp rsi, 3
    jne .pfo_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pfo_fail
    mov [rbp - PF_FD], rax
    mov rdi, [rbx + 8]
    call posix_off_arg
    ERR_M1 .pfo_fail
    mov [rbp - PF_OFF], rax
    mov rdi, [rbx + 16]
    call posix_off_arg
    ERR_M1 .pfo_fail
    mov [rbp - PF_LEN], rax
    ALLOW_THREADS_BEGIN
    mov edi, [rbp - PF_FD]
    mov rsi, [rbp - PF_OFF]
    mov rdx, [rbp - PF_LEN]
    call posix_fallocate
    mov ebx, eax
    ALLOW_THREADS_END
    test ebx, ebx
    jnz .pfo_oserr
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pfo_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .pfo_fail
.pfo_argerr:
    CSTRING rdi, "posix_fallocate() takes exactly 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.pfo_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_posix_fallocate

;; psys_lockf(fd, cmd, length) -> None
;; Fails: 0
DEF_FUNC_LOCAL psys_lockf, PF_FRAME
    push rbx
    push r12
    cmp rsi, 3
    jne .lf_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .lf_fail
    mov [rbp - PF_FD], rax
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .lf_fail
    mov [rbp - PF_OFF], rax
    mov rdi, [rbx + 16]
    call posix_off_arg
    ERR_M1 .lf_fail
    mov [rbp - PF_LEN], rax
    CSTRING rdi, "os.lockf"
    mov esi, AUDIT_D3(AUDIT_T_INT, AUDIT_T_INT, AUDIT_T_INT)
    movsxd rdx, dword [rbp - PF_FD]
    movsxd rcx, dword [rbp - PF_OFF]
    mov r8, rax
    call audit_emit_typed
    ERR_M1 .lf_fail
.lf_retry:
    ALLOW_THREADS_BEGIN
    mov edi, [rbp - PF_FD]
    mov esi, [rbp - PF_OFF]
    mov rdx, [rbp - PF_LEN]
    call lockf
    mov r12d, eax
    xor ebx, ebx
    test eax, eax
    jns .lf_no_err
    call __errno_location
    mov ebx, [rax]
.lf_no_err:
    ALLOW_THREADS_END
    test r12d, r12d
    jns .lf_ok
    cmp ebx, EINTR
    jne .lf_oserr
    call signal_run_pending     ; err: checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .lf_fail
    jmp .lf_retry
.lf_ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.lf_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .lf_fail
.lf_argerr:
    CSTRING rdi, "lockf() takes exactly 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.lf_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_lockf

;; psys_makedev(major, minor) -> int
;; Fails: 0
DEF_FUNC_LOCAL psys_makedev, 16
    push rbx
    push r12
    NO_KEYWORDS_RET "makedev() takes no keyword arguments", .md_fail
    cmp rsi, 2
    jne .md_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_dev_arg
    ERR_M1 .md_fail
    cmp rax, -1
    je .md_maj_ok
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    ja .md_ovf
.md_maj_ok:
    mov r12d, eax               ; major zero-extended to uint32 in r12
    mov rdi, [rbx + 8]
    call posix_dev_arg
    ERR_M1 .md_fail
    cmp rax, -1
    je .md_min_ok
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    ja .md_ovf
.md_min_ok:
    mov eax, eax                ; minor zero-extended to uint32 in rax
    ; Linux dev_t = (min & 0xff) | ((maj & 0xfff) << 8) | ((min & ~0xff) << 12) | ((maj & ~0xfff) << 32)
    mov rcx, rax
    and rcx, 0xFF
    mov rdx, r12
    and rdx, 0xFFF
    shl rdx, 8
    or rcx, rdx
    mov edx, eax
    and edx, 0xFFFFFF00
    shl rdx, 12
    or rcx, rdx
    mov edx, r12d
    and edx, 0xFFFFF000
    shl rdx, 32
    or rcx, rdx
    cmp rcx, -1
    je .md_i64
    test rcx, rcx
    jns .md_i64
    mov rdi, rcx
    xor esi, esi
    xor edx, edx
    call int_from_sm2
    pop r12
    pop rbx
    leave
    ret
.md_i64:
    mov rdi, rcx
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.md_ovf:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C unsigned int"
    jmp .md_fail
.md_argerr:
    CSTRING rdi, "makedev() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.md_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_makedev

;; psys_major(device) -> int
;; Fails: 0
DEF_FUNC_LOCAL psys_major, 16
    cmp rsi, 1
    jne .maj_argerr
    mov rdi, [rdi]
    call posix_dev_arg
    ERR_M1 .maj_fail
    cmp rax, -1
    je .maj_nodev
    mov rcx, rax
    shr rcx, 8
    and rcx, 0xFFF
    shr rax, 32
    and rax, ~0xFFF
    or rcx, rax
    mov rdi, rcx
    call val_from_i64
    leave
    ret
.maj_nodev:
    mov rdi, -1
    call val_from_i64
    leave
    ret
.maj_argerr:
    CSTRING rdi, "major() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.maj_fail:
    RET_NULL
    leave
    ret
END_FUNC psys_major

;; psys_minor(device) -> int
;; Fails: 0
DEF_FUNC_LOCAL psys_minor, 16
    cmp rsi, 1
    jne .min_argerr
    mov rdi, [rdi]
    call posix_dev_arg
    ERR_M1 .min_fail
    cmp rax, -1
    je .min_nodev
    mov rcx, rax
    and rcx, 0xFF
    shr rax, 12
    and rax, ~0xFF
    or rcx, rax
    mov rdi, rcx
    call val_from_i64
    leave
    ret
.min_nodev:
    mov rdi, -1
    call val_from_i64
    leave
    ret
.min_argerr:
    CSTRING rdi, "minor() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.min_fail:
    RET_NULL
    leave
    ret
END_FUNC psys_minor

;; psys_mkfifo(path, mode=0o666, *, dir_fd=None) -> None
;; Fails: 0
MK_PATH  equ 8
MK_OWN   equ 16
MK_MODE  equ 24
MK_DEV   equ 32
MK_DFD   equ 40
MK_ARGS  equ 48
MK_NPOS  equ 56
MK_PVAL  equ 64
MK_FRAME equ 80             ; + 2 pushes = 96
DEF_FUNC_LOCAL psys_mkfifo, MK_FRAME
    push rbx
    push r12
    mov [rbp - MK_ARGS], rdi
    mov qword [rbp - MK_OWN], 0
    mov qword [rbp - MK_MODE], 0o666
    mov qword [rbp - MK_DFD], PS_AT_FDCWD
    mov qword [rbp - MK_PVAL], 0

    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdx, rsi
    test rax, rax
    jz .mf_kw_done
    sub rdx, [rax + PyTupleObject.ob_size]
    mov [rbp - MK_NPOS], rdx
    mov r12, [rax + PyTupleObject.ob_size]
    xor ebx, ebx
.mf_kw_loop:
    cmp rbx, r12
    jge .mf_kw_done_rdx
    mov rcx, [rax + PyTupleObject.ob_item]
    mov r8, [rcx + rbx*8]
    mov r9, [rbp - MK_NPOS]
    add r9, rbx
    mov r10, [rbp - MK_ARGS]
    mov r9, [r10 + r9*8]
    push rax
    push r9
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "dir_fd"
    call str_data_cmp
    mov ecx, eax
    pop r9
    pop rax
    test ecx, ecx
    jnz .mf_kw_mode
    LOAD_NONE rcx
    cmp r9, rcx
    je .mf_kw_next
    push rax
    sub rsp, 8
    mov rdi, r9
    call posix_path_fd_arg           ; err: checked via current_exception after pop
    mov rcx, rax
    add rsp, 8
    pop rax
    cmp rcx, -1
    jne .mf_dfd_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mf_fail
.mf_dfd_ok:
    mov [rbp - MK_DFD], rcx
    jmp .mf_kw_next
.mf_kw_mode:
    push rax
    push r9
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "mode"
    call str_data_cmp
    mov ecx, eax
    pop r9
    pop rax
    test ecx, ecx
    jnz .mf_kw_path
    push rax
    sub rsp, 8
    mov rdi, r9
    call posix_int_arg           ; err: checked via current_exception after pop
    mov rcx, rax
    add rsp, 8
    pop rax
    cmp rcx, -1
    jne .mf_mode_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mf_fail
.mf_mode_ok:
    mov [rbp - MK_MODE], rcx
    jmp .mf_kw_next
.mf_kw_path:
    push rax
    push r9
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "path"
    call str_data_cmp
    mov ecx, eax
    pop r9
    pop rax
    test ecx, ecx
    jnz .mf_badkw
    mov [rbp - MK_PVAL], r9
.mf_kw_next:
    inc rbx
    jmp .mf_kw_loop
.mf_kw_done_rdx:
    mov rdx, [rbp - MK_NPOS]
.mf_kw_done:
    mov [rbp - MK_NPOS], rdx
    mov rbx, [rbp - MK_ARGS]
    cmp rdx, 1
    jl .mf_use_kw_path
    cmp rdx, 2
    jg .mf_argerr
    mov rdi, [rbx]
    mov [rbp - MK_PVAL], rdi
    jmp .mf_have_path
.mf_use_kw_path:
    mov rdi, [rbp - MK_PVAL]
    test rdi, rdi
    jz .mf_argerr
.mf_have_path:
    CSTRING rsi, "mkfifo: path"
    xor edx, edx
    call posix_path_arg
    ERR_NULL .mf_fail
    mov [rbp - MK_PATH], rax
    mov [rbp - MK_OWN], rdx
    cmp qword [rbp - MK_NPOS], 2
    jl .mf_do
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .mf_fail_own
    mov [rbp - MK_MODE], rax
.mf_do:
    mov edi, [rbp - MK_DFD]
    mov rsi, [rbp - MK_PATH]
    mov edx, [rbp - MK_MODE]
    call mkfifoat
    mov ebx, eax
    mov rdi, [rbp - MK_OWN]
    test rdi, rdi
    jz .mf_no_own
    call obj_decref
.mf_no_own:
    test ebx, ebx
    js .mf_err
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.mf_err:
    call __errno_location
    mov edi, [rax]
    mov rsi, [rbp - MK_PVAL]
    call set_oserror
    jmp .mf_fail
.mf_fail_own:
    mov rdi, [rbp - MK_OWN]
    test rdi, rdi
    jz .mf_fail
    call obj_decref
    jmp .mf_fail
.mf_badkw:
    SET_EXC exc_TypeError_type, "mkfifo() got an unexpected keyword argument"
    jmp .mf_fail
.mf_argerr:
    SET_EXC exc_TypeError_type, "mkfifo() takes 1 or 2 positional arguments"
.mf_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_mkfifo

;; psys_mknod(path, mode=0o600, device=0, *, dir_fd=None) -> None
;; Fails: 0
DEF_FUNC_LOCAL psys_mknod, MK_FRAME
    push rbx
    push r12
    mov [rbp - MK_ARGS], rdi
    mov qword [rbp - MK_OWN], 0
    mov qword [rbp - MK_MODE], 0o600
    mov qword [rbp - MK_DEV], 0
    mov qword [rbp - MK_DFD], PS_AT_FDCWD
    mov qword [rbp - MK_PVAL], 0

    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdx, rsi
    test rax, rax
    jz .mn_kw_done
    sub rdx, [rax + PyTupleObject.ob_size]
    mov [rbp - MK_NPOS], rdx
    mov r12, [rax + PyTupleObject.ob_size]
    xor ebx, ebx
.mn_kw_loop:
    cmp rbx, r12
    jge .mn_kw_done_rdx
    mov rcx, [rax + PyTupleObject.ob_item]
    mov r8, [rcx + rbx*8]
    mov r9, [rbp - MK_NPOS]
    add r9, rbx
    mov r10, [rbp - MK_ARGS]
    mov r9, [r10 + r9*8]
    push rax
    push r9
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "dir_fd"
    call str_data_cmp
    mov ecx, eax
    pop r9
    pop rax
    test ecx, ecx
    jnz .mn_kw_mode
    LOAD_NONE rcx
    cmp r9, rcx
    je .mn_kw_next
    push rax
    sub rsp, 8
    mov rdi, r9
    call posix_path_fd_arg           ; err: checked via current_exception after pop
    mov rcx, rax
    add rsp, 8
    pop rax
    cmp rcx, -1
    jne .mn_dfd_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mn_fail
.mn_dfd_ok:
    mov [rbp - MK_DFD], rcx
    jmp .mn_kw_next
.mn_kw_mode:
    push rax
    push r9
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "mode"
    call str_data_cmp
    mov ecx, eax
    pop r9
    pop rax
    test ecx, ecx
    jnz .mn_kw_dev
    push rax
    sub rsp, 8
    mov rdi, r9
    call posix_int_arg           ; err: checked via current_exception after pop
    mov rcx, rax
    add rsp, 8
    pop rax
    cmp rcx, -1
    jne .mn_mode_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mn_fail
.mn_mode_ok:
    mov [rbp - MK_MODE], rcx
    jmp .mn_kw_next
.mn_kw_dev:
    push rax
    push r9
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "device"
    call str_data_cmp
    mov ecx, eax
    pop r9
    pop rax
    test ecx, ecx
    jnz .mn_kw_path
    push rax
    sub rsp, 8
    mov rdi, r9
    call posix_dev_arg           ; err: checked via current_exception after pop
    mov rcx, rax
    add rsp, 8
    pop rax
    cmp rcx, -1
    jne .mn_dev_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mn_fail
.mn_dev_ok:
    mov [rbp - MK_DEV], rcx
    jmp .mn_kw_next
.mn_kw_path:
    push rax
    push r9
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "path"
    call str_data_cmp
    mov ecx, eax
    pop r9
    pop rax
    test ecx, ecx
    jnz .mn_badkw
    mov [rbp - MK_PVAL], r9
.mn_kw_next:
    inc rbx
    jmp .mn_kw_loop
.mn_kw_done_rdx:
    mov rdx, [rbp - MK_NPOS]
.mn_kw_done:
    mov [rbp - MK_NPOS], rdx
    mov rbx, [rbp - MK_ARGS]
    cmp rdx, 1
    jl .mn_use_kw_path
    cmp rdx, 3
    jg .mn_argerr
    mov rdi, [rbx]
    mov [rbp - MK_PVAL], rdi
    jmp .mn_have_path
.mn_use_kw_path:
    mov rdi, [rbp - MK_PVAL]
    test rdi, rdi
    jz .mn_argerr
.mn_have_path:
    CSTRING rsi, "mknod: path"
    xor edx, edx
    call posix_path_arg
    ERR_NULL .mn_fail
    mov [rbp - MK_PATH], rax
    mov [rbp - MK_OWN], rdx
    cmp qword [rbp - MK_NPOS], 2
    jl .mn_do
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .mn_fail_own
    mov [rbp - MK_MODE], rax
    cmp qword [rbp - MK_NPOS], 3
    jl .mn_do
    mov rdi, [rbx + 16]
    call posix_dev_arg
    ERR_M1 .mn_fail_own
    mov [rbp - MK_DEV], rax
.mn_do:
    mov edi, [rbp - MK_DFD]
    mov rsi, [rbp - MK_PATH]
    mov edx, [rbp - MK_MODE]
    mov rcx, [rbp - MK_DEV]
    call mknodat
    mov ebx, eax
    mov rdi, [rbp - MK_OWN]
    test rdi, rdi
    jz .mn_no_own
    call obj_decref
.mn_no_own:
    test ebx, ebx
    js .mn_err
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.mn_err:
    call __errno_location
    mov edi, [rax]
    xor esi, esi                ; CPython names no file here
    call set_oserror
    jmp .mn_fail
.mn_fail_own:
    mov rdi, [rbp - MK_OWN]
    test rdi, rdi
    jz .mn_fail
    call obj_decref
    jmp .mn_fail
.mn_badkw:
    SET_EXC exc_TypeError_type, "mknod() got an unexpected keyword argument"
    jmp .mn_fail
.mn_argerr:
    SET_EXC exc_TypeError_type, "mknod() takes 1 to 3 positional arguments"
.mn_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_mknod

;; psys_fchown(fd, uid, gid) -> None
;; Fails: 0
FC_FD    equ 8
FC_FRAME equ 32
DEF_FUNC_LOCAL psys_fchown, FC_FRAME
    push rbx
    push r12
    cmp rsi, 3
    jne .fc_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .fc_fail
    mov [rbp - FC_FD], rax
    mov rdi, [rbx + 8]
    ID_ARG "uid", .fc_fail
    mov r12, rax
    mov rdi, [rbx + 16]
    ID_ARG "gid", .fc_fail
    mov rbx, rax
    CSTRING rdi, "os.chown"
    mov esi, AUDIT_D4(AUDIT_T_INT, AUDIT_T_INT, AUDIT_T_INT, AUDIT_T_INT)
    movsxd rdx, dword [rbp - FC_FD]
    mov ecx, r12d               ; zero-extend uint32 ("I")
    mov r8d, ebx                ; zero-extend uint32 ("I")
    mov r9, -1
    call audit_emit_typed
    ERR_M1 .fc_fail
    mov edi, [rbp - FC_FD]
    mov esi, r12d
    mov edx, ebx
    call fchown
    test eax, eax
    js .fc_err
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.fc_err:
    call psys_ret_errno
    pop r12
    pop rbx
    leave
    ret
.fc_argerr:
    CSTRING rdi, "fchown() takes exactly 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.fc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_fchown

;; psys_lchown(path, uid, gid) -> None
;; Fails: 0
LC_PATH  equ 8
LC_OWN   equ 16
LC_FRAME equ 48
DEF_FUNC_LOCAL psys_lchown, LC_FRAME
    push rbx
    push r12
    mov qword [rbp - LC_OWN], 0
    cmp rsi, 3
    jne .lc_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    CSTRING rsi, "lchown: path"
    xor edx, edx
    call posix_path_arg
    ERR_NULL .lc_fail
    mov [rbp - LC_PATH], rax
    mov [rbp - LC_OWN], rdx
    mov rdi, [rbx + 8]
    ID_ARG "uid", .lc_fail_own
    mov r12, rax
    mov rdi, [rbx + 16]
    ID_ARG "gid", .lc_fail_own
    push rax
    sub rsp, 8
    mov rdi, [rbx]
    mov rsi, [rbp - LC_OWN]
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "os.chown"
    mov esi, AUDIT_D4(AUDIT_T_OBJ, AUDIT_T_INT, AUDIT_T_INT, AUDIT_T_INT)
    mov ecx, r12d               ; zero-extend uint32 ("I")
    mov r8d, [rsp + 8]          ; zero-extend uint32 ("I")
    mov r9, -1
    call audit_emit_typed       ; err: tested below after pop
    mov rcx, rax
    add rsp, 8
    pop rax
    test rcx, rcx
    js .lc_fail_own
    mov rdi, [rbp - LC_PATH]
    mov esi, r12d
    mov edx, eax
    call lchown
    mov r12d, eax
    mov rdi, [rbp - LC_OWN]
    test rdi, rdi
    jz .lc_no_own
    call obj_decref
.lc_no_own:
    test r12d, r12d
    js .lc_err
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.lc_err:
    call __errno_location
    mov edi, [rax]
    mov rsi, [rbx]
    call set_oserror
    jmp .lc_fail
.lc_fail_own:
    mov rdi, [rbp - LC_OWN]
    test rdi, rdi
    jz .lc_fail
    call obj_decref
    jmp .lc_fail
.lc_argerr:
    CSTRING rdi, "lchown() takes exactly 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.lc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_lchown

;; psys_chroot(path) -> None
;; Fails: 0
CH_PATH  equ 8
CH_OWN   equ 16
CH_FRAME equ 32
DEF_FUNC_LOCAL psys_chroot, CH_FRAME
    push rbx
    push r12
    mov qword [rbp - CH_OWN], 0
    cmp rsi, 1
    jne .ch_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    CSTRING rsi, "chroot: path"
    xor edx, edx
    call posix_path_arg
    ERR_NULL .ch_fail
    mov [rbp - CH_PATH], rax
    mov [rbp - CH_OWN], rdx
    mov rdi, rax
    call chroot
    mov r12d, eax
    mov rdi, [rbp - CH_OWN]
    test rdi, rdi
    jz .ch_no_own
    call obj_decref
.ch_no_own:
    test r12d, r12d
    js .ch_err
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.ch_err:
    call __errno_location
    mov edi, [rax]
    mov rsi, [rbx]
    call set_oserror
    jmp .ch_fail
.ch_argerr:
    CSTRING rdi, "chroot() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.ch_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_chroot

;; ============================================================================
;; Helper: psys_lookup_name(rdi = Value name_or_int, rsi = name_table) -> rax=code, rdx=0/-1
;; Fails: -1 (via rdx=-1)
;; ============================================================================
DEF_FUNC psys_lookup_name, 16
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    V_TEST_PTR rbx, rax
    ja .pln_int
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .pln_int
.pln_loop:
    mov rsi, [r12]
    test rsi, rsi
    jz .pln_unrec
    lea rdi, [rbx + PyStrObject.data]
    call str_data_cmp
    test eax, eax
    jz .pln_hit
    add r12, 16
    jmp .pln_loop
.pln_hit:
    mov rax, [r12 + 8]
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
.pln_unrec:
    SET_EXC exc_ValueError_type, "unrecognized configuration name"
    mov rdx, -1
    pop r12
    pop rbx
    leave
    ret
.pln_int:
    mov rdi, rbx
    call int_is_integer         ; no index will do here
    test eax, eax
    jz .pln_bad_type
    mov rdi, rbx
    call posix_int_arg
    ERR_M1 .pln_err
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
.pln_bad_type:
    SET_EXC exc_TypeError_type, "configuration names must be strings or integers"
.pln_err:
    mov rdx, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_lookup_name

;; psys_confstr(name) -> str or None
;; Fails: 0
CS_BUF   equ 8
CS_FRAME equ 32
DEF_FUNC_LOCAL psys_confstr, CS_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .cs_argerr
    mov rdi, [rdi]
    lea rsi, [rel psys_confstr_table]
    call psys_lookup_name       ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .cs_fail
    mov r12d, eax

    ; Clear errno before confstr(name, NULL, 0)
    call __errno_location
    mov dword [rax], 0
    mov edi, r12d
    xor esi, esi
    xor edx, edx
    call confstr
    test rax, rax
    jz .cs_zero
    mov rbx, rax                ; needed length including NUL
    mov rdi, rbx
    call ap_malloc
    test rax, rax
    jz .cs_fail
    mov [rbp - CS_BUF], rax
    mov edi, r12d
    mov rsi, rax
    mov rdx, rbx
    call confstr
    test rax, rax
    jz .cs_free_none
    mov rdi, [rbp - CS_BUF]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - CS_BUF]
    call ap_free
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.cs_free_none:
    mov rdi, [rbp - CS_BUF]
    call ap_free
.cs_zero:
    call __errno_location
    mov edi, [rax]
    test edi, edi
    jnz .cs_oserr
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.cs_oserr:
    xor esi, esi
    call set_oserror
    jmp .cs_fail
.cs_argerr:
    CSTRING rdi, "confstr() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.cs_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_confstr

;; psys_fpathconf(fd, name) -> int
;; Fails: 0
DEF_FUNC_LOCAL psys_fpathconf, 16
    push rbx
    push r12
    cmp rsi, 2
    jne .fpc_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_fildes_arg
    ERR_M1 .fpc_fail
    mov r12d, eax
    mov rdi, [rbx + 8]
    lea rsi, [rel psys_pathconf_table]
    call psys_lookup_name       ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .fpc_fail
    mov ebx, eax
    call __errno_location
    mov dword [rax], 0
    mov edi, r12d
    mov esi, ebx
    call fpathconf
    cmp rax, -1
    jne .fpc_ok
    call __errno_location
    mov edi, [rax]
    test edi, edi
    jnz .fpc_oserr
    mov rax, -1
.fpc_ok:
    mov rdi, rax
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.fpc_oserr:
    xor esi, esi
    call set_oserror
    jmp .fpc_fail
.fpc_argerr:
    CSTRING rdi, "fpathconf() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.fpc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_fpathconf

;; psys_pathconf(path, name) -> int (accepts path or integer fd)
;; Fails: 0
PPC_PATH  equ 8
PPC_OWN   equ 16
PPC_ISFD  equ 24
PPC_ORIG  equ 32
PPC_FRAME equ 48            ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL psys_pathconf, PPC_FRAME
    push rbx
    push r12
    mov qword [rbp - PPC_OWN], 0
    mov qword [rbp - PPC_ISFD], 0
    cmp rsi, 2
    jne .ppc_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    mov [rbp - PPC_ORIG], rdi
    V_IS_INT rdi, rax
    jae .ppc_as_fd
    V_TEST_PTR rdi, rax
    ja .ppc_as_path
    mov rax, [rdi + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz .ppc_as_path
.ppc_as_fd:
    call posix_path_fd_arg
    ERR_M1 .ppc_fail
    mov [rbp - PPC_PATH], rax
    mov qword [rbp - PPC_ISFD], 1
    jmp .ppc_lookup
.ppc_as_path:
    CSTRING rsi, "pathconf: path"
    mov edx, POSIX_PATH_KIND_FD
    call posix_path_arg
    ERR_NULL .ppc_fail
    mov [rbp - PPC_PATH], rax
    mov [rbp - PPC_OWN], rdx
.ppc_lookup:
    mov rdi, [rbx + 8]
    lea rsi, [rel psys_pathconf_table]
    call psys_lookup_name       ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .ppc_fail
    mov r12d, eax
    call __errno_location
    mov dword [rax], 0
    cmp qword [rbp - PPC_ISFD], 0
    jne .ppc_call_f
    mov rdi, [rbp - PPC_PATH]
    mov esi, r12d
    call pathconf
    jmp .ppc_res
.ppc_call_f:
    mov edi, [rbp - PPC_PATH]
    mov esi, r12d
    call fpathconf
.ppc_res:
    mov rbx, rax
    mov rdi, [rbp - PPC_OWN]
    test rdi, rdi
    jz .ppc_chk
    mov qword [rbp - PPC_OWN], 0
    call obj_decref
.ppc_chk:
    cmp rbx, -1
    jne .ppc_ok
    call __errno_location
    mov edi, [rax]
    test edi, edi
    jnz .ppc_oserr
.ppc_ok:
    mov rdi, rbx
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.ppc_oserr:
    xor esi, esi
    cmp qword [rbp - PPC_ISFD], 0
    jne .ppc_oserr_call
    mov rsi, [rbp - PPC_ORIG]
.ppc_oserr_call:
    call set_oserror
    jmp .ppc_fail
.ppc_argerr:
    CSTRING rdi, "pathconf() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.ppc_fail:
    mov rdi, [rbp - PPC_OWN]
    test rdi, rdi
    jz .ppc_ret0
    call obj_decref
.ppc_ret0:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_pathconf

;; ============================================================================
;; psys_add_dict_table(rdi = mod_dict, rsi = dict_attr_name, rdx = table) -> void
PADT_MOD  equ 8
PADT_NAME equ 16
PADT_DICT equ 24
PADT_ENT  equ 32
PADT_KEY  equ 40
PADT_FRAME equ 48           ; + 2 pushes = 64
DEF_FUNC_LOCAL psys_add_dict_table, PADT_FRAME
    push rbx
    push r12
    mov [rbp - PADT_MOD], rdi
    mov [rbp - PADT_NAME], rsi
    mov rbx, rdx
    call dict_new
    test rax, rax
    jz .padt_done
    mov [rbp - PADT_DICT], rax
    mov r12, rax
.padt_loop:
    mov rax, [rbx]
    test rax, rax
    jz .padt_store
    mov rdi, [rbx + 8]
    V_PACK_I64 rdi, rcx
    mov [rbp - PADT_ENT], rdi
    mov rdi, [rbx]
    call str_from_cstr_heap
    test rax, rax
    jz .padt_next
    mov [rbp - PADT_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PADT_ENT]
    call dict_set_str
    mov rax, [rbp - PADT_ENT]
    DECREF_V rax, rcx
    mov rdi, [rbp - PADT_KEY]
    call obj_decref
.padt_next:
    add rbx, 16
    jmp .padt_loop
.padt_store:
    mov rdi, [rbp - PADT_NAME]
    call str_from_cstr_heap
    mov [rbp - PADT_KEY], rax
    mov rdi, [rbp - PADT_MOD]
    mov rsi, rax
    mov rdx, [rbp - PADT_DICT]
    call dict_set_str
    mov rdi, [rbp - PADT_DICT]
    call obj_decref
    mov rdi, [rbp - PADT_KEY]
    call obj_decref
.padt_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC psys_add_dict_table

;; ============================================================================
;; fdatasync(fd) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL psys_fdatasync, 16 ; + 0 pushes = 16, 16-aligned
    NO_KEYWORDS_RET "fdatasync() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi + ARG0]
    call posix_fildes_arg
    ERR_M1 .fail
    mov edi, eax
    ALLOW_THREADS_BEGIN
    call fdatasync wrt ..plt
    ALLOW_THREADS_END
    test eax, eax
    js .oserr
    RET_NONE
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "fdatasync() takes exactly 1 argument"
    jmp .fail
.oserr:
    call psys_ret_errno
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_fdatasync

;; ============================================================================
;; sync() -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL psys_sync
    NO_KEYWORDS_RET "sync() takes no keyword arguments", .fail
    test rsi, rsi
    jnz .bad_arity
    ALLOW_THREADS_BEGIN
    call sync wrt ..plt
    ALLOW_THREADS_END
    RET_NONE
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "sync() takes no arguments"
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_sync

;; ============================================================================
;; killpg(pgid, signal) -> None
;; Fails: 0
;; ============================================================================
PKP_ARGS  equ 8
PKP_PGID  equ 16
PKP_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL psys_killpg, PKP_FRAME
    NO_KEYWORDS_RET "killpg() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad_arity
    mov [rbp - PKP_ARGS], rdi
    mov rdi, [rdi + ARG0]
    call posix_pid_arg
    ERR_M1 .fail
    mov [rbp - PKP_PGID], rax
    mov rax, [rbp - PKP_ARGS]
    mov rdi, [rax + ARG1]
    call posix_pid_arg
    ERR_M1 .fail
    push rax
    sub rsp, 8
    CSTRING rdi, "os.killpg"
    mov esi, AUDIT_D2(AUDIT_T_INT, AUDIT_T_INT)
    movsxd rdx, dword [rbp - PKP_PGID]
    movsxd rcx, eax
    call audit_emit_typed       ; err: tested below after pop
    mov rcx, rax
    add rsp, 8
    pop rax
    test rcx, rcx
    js .fail
    mov esi, eax
    mov edi, [rbp - PKP_PGID]
    call killpg wrt ..plt
    test eax, eax
    js .oserr
    RET_NONE
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "killpg() takes exactly 2 arguments"
    jmp .fail
.oserr:
    call psys_ret_errno
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_killpg

;; ============================================================================
;; nice(increment) -> int
;; Fails: 0
;; ============================================================================
PNI_INC   equ 8
PNI_RES   equ 16
PNI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL psys_nice, PNI_FRAME
    NO_KEYWORDS_RET "nice() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi + ARG0]
    call posix_int_arg
    ERR_M1 .fail
    mov [rbp - PNI_INC], rax
    call __errno_location
    mov dword [rax], 0
    mov edi, [rbp - PNI_INC]
    call nice wrt ..plt
    movsxd rax, eax
    mov [rbp - PNI_RES], rax
    cmp rax, -1
    jne .ok
    call __errno_location
    cmp dword [rax], 0
    jne .oserr
.ok:
    mov rax, [rbp - PNI_RES]
    V_PACK_I64 rax, rcx
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "nice() takes exactly 1 argument"
    jmp .fail
.oserr:
    call psys_ret_errno
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_nice

;; ============================================================================
;; getloadavg() -> (float, float, float)
;; Fails: 0
;; ============================================================================
GLA_ARR   equ 24                ; double[3] at -24..-1
GLA_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL psys_getloadavg, GLA_FRAME
    NO_KEYWORDS_RET "getloadavg() takes no keyword arguments", .fail
    test rsi, rsi
    jnz .bad_arity
    lea rdi, [rbp - GLA_ARR]
    mov esi, 3
    call getloadavg wrt ..plt
    cmp eax, 3
    jne .unavail
    mov edi, 3
    call tuple_new
    ERR_NULL .fail
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - GLA_ARR]
    V_FROM_F64 rdx, r8
    mov [rcx], rdx
    mov rdx, [rbp - GLA_ARR + 8]
    V_FROM_F64 rdx, r8
    mov [rcx + 8], rdx
    mov rdx, [rbp - GLA_ARR + 16]
    V_FROM_F64 rdx, r8
    mov [rcx + 16], rdx
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "getloadavg() takes no arguments"
    jmp .fail
.unavail:
    call psys_ret_errno
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_getloadavg

;; ============================================================================
;; getlogin() -> str
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL psys_getlogin
    NO_KEYWORDS_RET "getlogin() takes no keyword arguments", .fail
    test rsi, rsi
    jnz .bad_arity
    call getlogin wrt ..plt
    test rax, rax
    jz .oserr
    mov rdi, rax
    call str_from_cstr_heap
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "getlogin() takes no arguments"
    jmp .fail
.oserr:
    call psys_ret_errno
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_getlogin

;; ============================================================================
;; ctermid() -> str
;; Fails: 0
;; ============================================================================
CTM_BUF   equ 64
CTM_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL psys_ctermid, CTM_FRAME
    NO_KEYWORDS_RET "ctermid() takes no keyword arguments", .fail
    test rsi, rsi
    jnz .bad_arity
    lea rdi, [rbp - CTM_BUF]
    call ctermid wrt ..plt
    mov rdi, rax
    call str_from_cstr_heap
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "ctermid() takes no arguments"
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_ctermid

;; ============================================================================
;; ttyname(fd) -> str
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL psys_ttyname
    NO_KEYWORDS_RET "ttyname() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi + ARG0]
    call posix_int_arg
    ERR_M1 .fail
    mov edi, eax
    call ttyname wrt ..plt
    test rax, rax
    jz .oserr
    mov rdi, rax
    call str_from_cstr_heap
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "ttyname() takes exactly 1 argument"
    jmp .fail
.oserr:
    call psys_ret_errno
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_ttyname

;; ============================================================================
;; tcgetpgrp(fd) -> int
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL psys_tcgetpgrp
    NO_KEYWORDS_RET "tcgetpgrp() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi + ARG0]
    call posix_int_arg
    ERR_M1 .fail
    mov edi, eax
    call tcgetpgrp wrt ..plt
    test eax, eax
    js .oserr
    movsxd rax, eax
    V_PACK_I64 rax, rcx
    leave
    ret
.bad_arity:
    SET_EXC exc_TypeError_type, "tcgetpgrp() takes exactly 1 argument"
    jmp .fail
.oserr:
    call psys_ret_errno
.fail:
    RET_NULL
    leave
    ret
END_FUNC psys_tcgetpgrp

;; ============================================================================
;; posixsys_register(rdi = posix module dict) -> void
;; ============================================================================
PSYR_ENT   equ 8
PSYR_KEY   equ 16
PSYR_FRAME equ 16           ; + 2 pushes = 32
global posixsys_register
DEF_FUNC posixsys_register, PSYR_FRAME
    push r12
    push rbx
    mov r12, rdi

    MODULE_ADD_FUNC psys_openpty,         psys_n_openpty
    MODULE_ADD_FUNC psys_forkpty,         psys_n_forkpty
    MODULE_ADD_FUNC psys_login_tty,       psys_n_login_tty
    MODULE_ADD_FUNC psys_system,          psys_n_system
    MODULE_ADD_FUNC psys_pipe2,           psys_n_pipe2
    MODULE_ADD_FUNC_KW psys_getrandom,       psys_n_getrandom
    MODULE_ADD_FUNC_KW psys_eventfd,         psys_n_eventfd
    MODULE_ADD_FUNC psys_eventfd_read,    psys_n_eventfd_read
    MODULE_ADD_FUNC psys_eventfd_write,   psys_n_eventfd_write
    MODULE_ADD_FUNC_KW psys_memfd_create,    psys_n_memfd_create
    MODULE_ADD_FUNC psys_wait3,           psys_n_wait3
    MODULE_ADD_FUNC psys_wait4,           psys_n_wait4
    MODULE_ADD_FUNC psys_waitid,          psys_n_waitid
    MODULE_ADD_FUNC psys_posix_fadvise,   psys_n_posix_fadvise
    MODULE_ADD_FUNC psys_posix_fallocate, psys_n_posix_fallocate
    MODULE_ADD_FUNC psys_lockf,           psys_n_lockf
    MODULE_ADD_FUNC psys_makedev,         psys_n_makedev
    MODULE_ADD_FUNC psys_major,           psys_n_major
    MODULE_ADD_FUNC psys_minor,           psys_n_minor
    MODULE_ADD_FUNC_KW psys_mkfifo,          psys_n_mkfifo
    MODULE_ADD_FUNC_KW psys_mknod,           psys_n_mknod
    MODULE_ADD_FUNC psys_fchown,          psys_n_fchown
    MODULE_ADD_FUNC psys_lchown,          psys_n_lchown
    MODULE_ADD_FUNC psys_chroot,          psys_n_chroot
    MODULE_ADD_FUNC psys_confstr,         psys_n_confstr
    MODULE_ADD_FUNC psys_fpathconf,       psys_n_fpathconf
    MODULE_ADD_FUNC psys_pathconf,        psys_n_pathconf
    MODULE_ADD_FUNC psys_fdatasync,       psys_n_fdatasync
    MODULE_ADD_FUNC psys_sync,            psys_n_sync
    MODULE_ADD_FUNC psys_killpg,          psys_n_killpg
    MODULE_ADD_FUNC psys_nice,            psys_n_nice
    MODULE_ADD_FUNC psys_getloadavg,      psys_n_getloadavg
    MODULE_ADD_FUNC psys_getlogin,        psys_n_getlogin
    MODULE_ADD_FUNC psys_ctermid,         psys_n_ctermid
    MODULE_ADD_FUNC psys_ttyname,         psys_n_ttyname
    MODULE_ADD_FUNC psys_tcgetpgrp,       psys_n_tcgetpgrp

    ; waitid_result structseq
    lea rdi, [rel waitid_result_type]
    call structseq_init_type
    lea rdi, [rel psys_n_waitid_result]
    call str_from_cstr_heap
    mov [rbp - PSYR_KEY], rax
    lea rdx, [rel waitid_result_type]
    INCREF rdx
    mov rdi, r12
    mov rsi, rax
    call dict_set_str
    mov rdi, [rbp - PSYR_KEY]
    call obj_decref

    ; confstr_names and pathconf_names dicts
    mov rdi, r12
    lea rsi, [rel psys_n_confstr_names]
    lea rdx, [rel psys_confstr_table]
    call psys_add_dict_table

    mov rdi, r12
    lea rsi, [rel psys_n_pathconf_names]
    lea rdx, [rel psys_pathconf_table]
    call psys_add_dict_table

    ; Constants
    lea rbx, [rel psys_consts]
.psyr_loop:
    mov rax, [rbx]
    test rax, rax
    jz .psyr_done
    mov rdi, [rbx + 8]
    V_PACK_I64 rdi, rcx
    mov [rbp - PSYR_ENT], rdi
    mov rdi, [rbx]
    call str_from_cstr_heap
    test rax, rax
    jz .psyr_next
    mov [rbp - PSYR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PSYR_ENT]
    call dict_set_str
    mov rax, [rbp - PSYR_ENT]
    DECREF_V rax, rcx
    mov rdi, [rbp - PSYR_KEY]
    call obj_decref
.psyr_next:
    add rbx, 16
    jmp .psyr_loop
.psyr_done:
    pop rbx
    pop r12
    leave
    ret
END_FUNC posixsys_register

section .rodata
wr_f0: db "si_pid", 0
wr_f1: db "si_uid", 0
wr_f2: db "si_signo", 0
wr_f3: db "si_status", 0
wr_f4: db "si_code", 0
section .data
align 8
wr_fields:
    dq wr_f0, 0
    dq wr_f1, 1
    dq wr_f2, 2
    dq wr_f3, 3
    dq wr_f4, 4
    dq 0, 0
wr_desc:
    dq 5
    dq 5
    dq wr_fields
section .rodata
wr_type_name: db "posix.waitid_result", 0

section .data
align 8
global waitid_result_type
waitid_result_type:
    dq 0x00000000FFFFFFFF
    dq 0
    dq type_type
    dq wr_type_name
    dq PyTupleObject_size
    dq structseq_dealloc
    dq structseq_repr
    dq structseq_repr
    dq 0
    dq 0
    dq structseq_getattr
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_TUPLE_SUBCLASS
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq wr_desc                  ; STRUCTSEQ_DESC, one qword past the type

section .rodata
align 8
psys_1e6: dq 1000000.0

psys_n_openpty:         db "openpty", 0
psys_n_forkpty:         db "forkpty", 0
psys_n_login_tty:       db "login_tty", 0
psys_n_system:          db "system", 0
psys_n_pipe2:           db "pipe2", 0
psys_n_getrandom:       db "getrandom", 0
psys_n_eventfd:         db "eventfd", 0
psys_n_eventfd_read:    db "eventfd_read", 0
psys_n_eventfd_write:   db "eventfd_write", 0
psys_n_memfd_create:    db "memfd_create", 0
psys_n_wait3:           db "wait3", 0
psys_n_wait4:           db "wait4", 0
psys_n_waitid:          db "waitid", 0
psys_n_waitid_result:   db "waitid_result", 0
psys_n_posix_fadvise:   db "posix_fadvise", 0
psys_n_posix_fallocate: db "posix_fallocate", 0
psys_n_lockf:           db "lockf", 0
psys_n_makedev:         db "makedev", 0
psys_n_major:           db "major", 0
psys_n_minor:           db "minor", 0
psys_n_mkfifo:          db "mkfifo", 0
psys_n_mknod:           db "mknod", 0
psys_n_fchown:          db "fchown", 0
psys_n_lchown:          db "lchown", 0
psys_n_chroot:          db "chroot", 0
psys_n_confstr:         db "confstr", 0
psys_n_confstr_names:   db "confstr_names", 0
psys_n_fpathconf:       db "fpathconf", 0
psys_n_pathconf:        db "pathconf", 0
psys_n_pathconf_names:  db "pathconf_names", 0
psys_n_fdatasync:       db "fdatasync", 0
psys_n_sync:            db "sync", 0
psys_n_killpg:          db "killpg", 0
psys_n_nice:            db "nice", 0
psys_n_getloadavg:      db "getloadavg", 0
psys_n_getlogin:        db "getlogin", 0
psys_n_ctermid:         db "ctermid", 0
psys_n_ttyname:         db "ttyname", 0
psys_n_tcgetpgrp:       db "tcgetpgrp", 0

%macro PSCONST 2
    section .rodata
    %%n: db %1, 0
    section .rodata
    align 8
    ; emitted inline via helper macro below
%endmacro

%macro PS_ROW 2
    dq %1, %2
%endmacro

ps_c_O_FSYNC:           db "O_FSYNC", 0
ps_c_PIDFD_NONBLOCK:    db "PIDFD_NONBLOCK", 0
ps_c_EFD_SEMAPHORE:     db "EFD_SEMAPHORE", 0
ps_c_EFD_CLOEXEC:       db "EFD_CLOEXEC", 0
ps_c_EFD_NONBLOCK:      db "EFD_NONBLOCK", 0
ps_c_MFD_CLOEXEC:       db "MFD_CLOEXEC", 0
ps_c_MFD_ALLOW_SEAL:    db "MFD_ALLOW_SEALING", 0
ps_c_MFD_HUGETLB:       db "MFD_HUGETLB", 0
ps_c_MFD_HUGE_SHIFT:    db "MFD_HUGE_SHIFT", 0
ps_c_MFD_HUGE_MASK:     db "MFD_HUGE_MASK", 0
ps_c_MFD_HUGE_64KB:     db "MFD_HUGE_64KB", 0
ps_c_MFD_HUGE_512KB:    db "MFD_HUGE_512KB", 0
ps_c_MFD_HUGE_1MB:      db "MFD_HUGE_1MB", 0
ps_c_MFD_HUGE_2MB:      db "MFD_HUGE_2MB", 0
ps_c_MFD_HUGE_8MB:      db "MFD_HUGE_8MB", 0
ps_c_MFD_HUGE_16MB:     db "MFD_HUGE_16MB", 0
ps_c_MFD_HUGE_32MB:     db "MFD_HUGE_32MB", 0
ps_c_MFD_HUGE_256MB:    db "MFD_HUGE_256MB", 0
ps_c_MFD_HUGE_512MB:    db "MFD_HUGE_512MB", 0
ps_c_MFD_HUGE_1GB:      db "MFD_HUGE_1GB", 0
ps_c_MFD_HUGE_2GB:      db "MFD_HUGE_2GB", 0
ps_c_MFD_HUGE_16GB:     db "MFD_HUGE_16GB", 0
ps_c_F_ULOCK:           db "F_ULOCK", 0
ps_c_F_LOCK:            db "F_LOCK", 0
ps_c_F_TLOCK:           db "F_TLOCK", 0
ps_c_F_TEST:            db "F_TEST", 0

align 8
psys_consts:
    dq ps_c_O_FSYNC,        PS_O_FSYNC
    dq ps_c_PIDFD_NONBLOCK, PS_PIDFD_NONBLOCK
    dq ps_c_EFD_SEMAPHORE,  PS_EFD_SEMAPHORE
    dq ps_c_EFD_CLOEXEC,    PS_EFD_CLOEXEC
    dq ps_c_EFD_NONBLOCK,   PS_EFD_NONBLOCK
    dq ps_c_MFD_CLOEXEC,    PS_MFD_CLOEXEC
    dq ps_c_MFD_ALLOW_SEAL, PS_MFD_ALLOW_SEAL
    dq ps_c_MFD_HUGETLB,    PS_MFD_HUGETLB
    dq ps_c_MFD_HUGE_SHIFT, PS_MFD_HUGE_SHIFT
    dq ps_c_MFD_HUGE_MASK,  PS_MFD_HUGE_MASK
    dq ps_c_MFD_HUGE_64KB,  PS_MFD_HUGE_64KB
    dq ps_c_MFD_HUGE_512KB, PS_MFD_HUGE_512KB
    dq ps_c_MFD_HUGE_1MB,   PS_MFD_HUGE_1MB
    dq ps_c_MFD_HUGE_2MB,   PS_MFD_HUGE_2MB
    dq ps_c_MFD_HUGE_8MB,   PS_MFD_HUGE_8MB
    dq ps_c_MFD_HUGE_16MB,  PS_MFD_HUGE_16MB
    dq ps_c_MFD_HUGE_32MB,  PS_MFD_HUGE_32MB
    dq ps_c_MFD_HUGE_256MB, PS_MFD_HUGE_256MB
    dq ps_c_MFD_HUGE_512MB, PS_MFD_HUGE_512MB
    dq ps_c_MFD_HUGE_1GB,   PS_MFD_HUGE_1GB
    dq ps_c_MFD_HUGE_2GB,   PS_MFD_HUGE_2GB
    dq ps_c_MFD_HUGE_16GB,  PS_MFD_HUGE_16GB
    dq ps_c_F_ULOCK,        PS_F_ULOCK
    dq ps_c_F_LOCK,         PS_F_LOCK
    dq ps_c_F_TLOCK,        PS_F_TLOCK
    dq ps_c_F_TEST,         PS_F_TEST
    dq 0, 0

cs_PATH:                db "CS_PATH", 0
cs_GNU_LIBC:            db "CS_GNU_LIBC_VERSION", 0
cs_GNU_LIBPTH:          db "CS_GNU_LIBPTHREAD_VERSION", 0
cs_LFS_CFLAGS:          db "CS_LFS_CFLAGS", 0
cs_LFS_LDFLAGS:         db "CS_LFS_LDFLAGS", 0
cs_LFS_LIBS:            db "CS_LFS_LIBS", 0
cs_LFS_LINT:            db "CS_LFS_LINTFLAGS", 0
cs_LFS64_CFLAGS:        db "CS_LFS64_CFLAGS", 0
cs_LFS64_LDFLAGS:       db "CS_LFS64_LDFLAGS", 0
cs_LFS64_LIBS:          db "CS_LFS64_LIBS", 0
cs_LFS64_LINT:          db "CS_LFS64_LINTFLAGS", 0
align 8
psys_confstr_table:
    dq cs_PATH,         0
    dq cs_GNU_LIBC,     2
    dq cs_GNU_LIBPTH,   3
    dq cs_LFS_CFLAGS,   1000
    dq cs_LFS_LDFLAGS,  1001
    dq cs_LFS_LIBS,     1002
    dq cs_LFS_LINT,     1003
    dq cs_LFS64_CFLAGS, 1004
    dq cs_LFS64_LDFLAGS, 1005
    dq cs_LFS64_LIBS,   1006
    dq cs_LFS64_LINT,   1007
    dq 0, 0

pc_LINK_MAX:            db "PC_LINK_MAX", 0
pc_MAX_CANON:           db "PC_MAX_CANON", 0
pc_MAX_INPUT:           db "PC_MAX_INPUT", 0
pc_NAME_MAX:            db "PC_NAME_MAX", 0
pc_PATH_MAX:            db "PC_PATH_MAX", 0
pc_PIPE_BUF:            db "PC_PIPE_BUF", 0
pc_CHOWN_RESTRICTED:    db "PC_CHOWN_RESTRICTED", 0
pc_NO_TRUNC:            db "PC_NO_TRUNC", 0
pc_VDISABLE:            db "PC_VDISABLE", 0
pc_SYNC_IO:             db "PC_SYNC_IO", 0
pc_ASYNC_IO:            db "PC_ASYNC_IO", 0
pc_PRIO_IO:             db "PC_PRIO_IO", 0
pc_SOCK_MAXBUF:         db "PC_SOCK_MAXBUF", 0
pc_FILESIZEBITS:        db "PC_FILESIZEBITS", 0
pc_REC_INCR:            db "PC_REC_INCR_XFER_SIZE", 0
pc_REC_MAX:             db "PC_REC_MAX_XFER_SIZE", 0
pc_REC_MIN:             db "PC_REC_MIN_XFER_SIZE", 0
pc_REC_ALIGN:           db "PC_REC_XFER_ALIGN", 0
pc_ALLOC_MIN:           db "PC_ALLOC_SIZE_MIN", 0
pc_SYMLINK_MAX:         db "PC_SYMLINK_MAX", 0
align 8
psys_pathconf_table:
    dq pc_LINK_MAX,         0
    dq pc_MAX_CANON,        1
    dq pc_MAX_INPUT,        2
    dq pc_NAME_MAX,         3
    dq pc_PATH_MAX,         4
    dq pc_PIPE_BUF,         5
    dq pc_CHOWN_RESTRICTED, 6
    dq pc_NO_TRUNC,         7
    dq pc_VDISABLE,         8
    dq pc_SYNC_IO,          9
    dq pc_ASYNC_IO,         10
    dq pc_PRIO_IO,          11
    dq pc_SOCK_MAXBUF,      12
    dq pc_FILESIZEBITS,     13
    dq pc_REC_INCR,         14
    dq pc_REC_MAX,          15
    dq pc_REC_MIN,          16
    dq pc_REC_ALIGN,        17
    dq pc_ALLOC_MIN,        18
    dq pc_SYMLINK_MAX,      19
    dq 0, 0
