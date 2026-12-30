; posixproc.asm - the process primitives: fork, wait and signal
;
; fork and PEP 3143's fork hooks, _exit, kill, setsid, and waitpid with the W*
; status helpers.  exec is posixexec.asm's, posix_spawn posixspawn.asm's, and
; subprocess's fork_exec() posixsubprocess.asm's.

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "posix.inc"
%include "attach.inc"
%include "value.inc"
%include "syscall.inc"
%include "errno.inc"
%include "audit.inc"

extern posix_uint_arg
extern posix_pid_arg
extern posix_off_arg
extern obj_as_index
extern audit_emit_cstr0
extern audit_emit_typed

extern sys_exit_now
extern sys_kill
extern sys_setsid
extern sys_close_range
extern sys_pidfd_open
extern sys_wait4
extern tuple_new
extern bool_true
extern bool_false
extern posix_int_arg
extern posix_path_arg
extern posix_set_missing
extern set_oserror
extern list_append
extern str_data_cmp
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_RuntimeError_type
extern exc_DeprecationWarning_type
extern interp_finalizing
extern obj_decref
extern set_exception
extern snprintf
extern sys_emit_warning
extern rt_is_multithreaded

global posix_fork
global posix_warn_fork_threads
global posix_fork_hooked
global posix_run_fork_hooks
global posix_exit_now
global posix_abort
global posix_kill
global posix_setsid
global posix_close_range
global posix_pidfd_open
; The W* readers are exported by the macro that defines them, below.
global posix_wait
global posix_waitpid
global posix_waitstatus_to_exitcode
global posix_register_at_fork

section .text

;; ============================================================================
;; posix_warn_fork_threads(rdi = fork fn name cstr) -> nothing
;; Emit CPython 3.12's multi-threaded fork DeprecationWarning in the parent
;; after fork()/forkpty(). Clears any exception if warnings are errors so the
;; parent still returns the child's pid.
;; ============================================================================
PWF_NAME  equ 8
PWF_BUF   equ 176               ; 160-byte formatted message buffer
PWF_FRAME equ 176               ; + 0 pushes = 176, 16-aligned
DEF_FUNC posix_warn_fork_threads, PWF_FRAME
    mov [rbp - PWF_NAME], rdi
    call rt_is_multithreaded
    test eax, eax
    jz .pwf_done

    mov eax, SYS_getpid
    syscall
    mov ecx, eax
    lea rdi, [rbp - PWF_BUF]
    mov esi, 160
    lea rdx, [rel pm_fork_warn_fmt]
    mov r8, [rbp - PWF_NAME]
    xor eax, eax
    call snprintf

    lea rdi, [rbp - PWF_BUF]
    lea rsi, [rel exc_DeprecationWarning_type]
    call sys_emit_warning       ; err: cleared below if warning raised
    test rax, rax
    jns .pwf_done
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .pwf_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.pwf_done:
    leave
    ret
END_FUNC posix_warn_fork_threads

section .rodata
pm_fork_warn_fmt: db "This process (pid=%d) is multi-threaded, use of %s() may lead to deadlocks in the child.", 0
section .text

;; ============================================================================
;; posix_fork(rdi = args, rsi = nargs) -> rax = 0 in the child, the child's pid
;;   in the parent; os.fork()
;; Fails: 0
;; ============================================================================
PFK_PID   equ 8
PFK_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC posix_fork, PFK_FRAME
    cmp qword [rel interp_finalizing], 0
    jne .finalizing
    INTERP_GET rax, flags
    test rax, ISF_ISOLATED
    jnz .isolated
    CSTRING rdi, "os.fork"
    call audit_emit_cstr0
    ERR_M1 .fail
    call posix_fork_hooked
    POSIX_CHECK_RET rax, 0, .fail
    test rax, rax
    jz .ret_pid
    mov [rbp - PFK_PID], rax
    CSTRING rdi, "fork"
    call posix_warn_fork_threads
    mov rax, [rbp - PFK_PID]
.ret_pid:
    V_PACK_I64 rax, rdx
    leave
    ret
.isolated:
    SET_EXC exc_RuntimeError_type, "fork not supported for isolated subinterpreters"
    jmp .fail
.finalizing:
    SET_EXC exc_RuntimeError_type, "can't fork at interpreter shutdown"
.fail:
    RET_NULL
    leave
    ret
END_FUNC posix_fork

;; ============================================================================
;; posix_fork_hooked() -> rax = 0 in the child, the child's pid in the parent,
;;   or -errno
;;
;; A fork that Python code goes on running after: the os.register_at_fork()
;; hooks run around it, `before` in reverse order of registration, and the
;; child's import lock, signals and event loop start afresh.
;; ============================================================================
PFH_PID   equ 8
PFH_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC posix_fork_hooked, PFH_FRAME
    INTERP_GET rdi, atfork_before
    mov esi, 1
    call posix_run_fork_hooks
    extern imp_fork_before, imp_fork_after_parent, imp_fork_after_child
    call imp_fork_before
    extern rt_fork
    call rt_fork                ; glibc's fork, and the runtime reset in the child
    mov [rbp - PFH_PID], rax
    test rax, rax
    jz .child
    call imp_fork_after_parent
    INTERP_GET rdi, atfork_parent
    jmp .after
.child:
    call imp_fork_after_child
    extern signal_after_fork_child
    call signal_after_fork_child
    extern native_asyncio_clear_running_loop
    call native_asyncio_clear_running_loop
    INTERP_GET rdi, atfork_child
.after:
    xor esi, esi
    call posix_run_fork_hooks
    mov rax, [rbp - PFH_PID]
    leave
    ret
END_FUNC posix_fork_hooked

;; ============================================================================
;; posix_run_fork_hooks(rdi = a list or 0, esi = 1 to walk it backwards)
;;   -> nothing.  A hook that raises is reported as unraisable and the
;;      exception is dropped, as CPython's run_at_forkers does: fork() itself
;;      still answers, and in the child there is nobody else to tell.  It used
;;      to stay pending behind a fork() that returned a pid, and surfaced at
;;      whatever asked next whether anything had failed.
;; ============================================================================
PRH_LIST  equ 8
PRH_I     equ 16
PRH_REV   equ 24
PRH_FN    equ 32            ; the hook being called, for the report
PRH_FRAME equ 32            ; + 1 push = 40... one more word to land right
DEF_FUNC posix_run_fork_hooks, 40 ; + 1 push = 48, 16-aligned
    push rbx
    mov [rbp - PRH_REV], rsi
    test rdi, rdi
    jz .prh_done_nocopy
    mov rax, [rdi + PyListObject.ob_size]
    test rax, rax
    jz .prh_done_nocopy
    extern list_copy
    call list_copy
    test rax, rax
    jz .prh_done_nocopy
    mov [rbp - PRH_LIST], rax
    mov qword [rbp - PRH_I], 0
.prh_loop:
    mov rcx, [rbp - PRH_I]
    mov rbx, [rbp - PRH_LIST]
    cmp rcx, [rbx + PyListObject.ob_size]
    jge .prh_done
    cmp qword [rbp - PRH_REV], 0
    je .prh_forward
    mov rax, [rbx + PyListObject.ob_size]
    sub rax, rcx
    dec rax
    mov rcx, rax
.prh_forward:
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + rcx*8]
    V_TEST_PTR rdi, rax
    ja .prh_next
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jz .prh_next
    INCREF rdi
    mov [rbp - PRH_FN], rdi
    xor esi, esi
    xor edx, edx
    call rax
    test rax, rax
    jz .prh_raised
    DECREF_V rax, rcx
    mov rdi, [rbp - PRH_FN]
    call obj_decref
    jmp .prh_next
.prh_raised:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .prh_drop_fn
    mov rsi, [rbp - PRH_FN]
    extern traceback_print_unraisable
    call traceback_print_unraisable
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .prh_drop_fn
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.prh_drop_fn:
    mov rdi, [rbp - PRH_FN]
    call obj_decref
.prh_next:
    inc qword [rbp - PRH_I]
    jmp .prh_loop
.prh_done:
    mov rdi, [rbp - PRH_LIST]
    call obj_decref
.prh_done_nocopy:
    pop rbx
    leave
    ret
END_FUNC posix_run_fork_hooks

;; ============================================================================
;; posix.register_at_fork(*, before=None, after_in_parent=None,
;;                        after_in_child=None) -> None
;;
;; Keyword-only, as CPython's is, and at least one of the three is required.
;; ============================================================================
PRF_I     equ 8
PRF_NAMES equ 16
PRF_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC posix_register_at_fork, PRF_FRAME
    push rbx
    push r12
    ; Everything arrives as a keyword: the positional count must be zero, and
    ; kw_names_pending names each one.
    mov rbx, rdi
    mov r12, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test r12, r12
    jz .prf_none
    cmp rsi, [r12 + PyTupleObject.ob_size]
    jne .prf_positional

    mov qword [rbp - PRF_I], 0
.prf_loop:
    mov rcx, [rbp - PRF_I]
    cmp rcx, [r12 + PyTupleObject.ob_size]
    jge .prf_ok
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]              ; the keyword's name
    add rdi, PyStrObject.data
    CSTRING rsi, "before"
    call str_data_cmp
    mov rcx, [rbp - PRF_I]
    test eax, eax
    jz .prf_before

    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "after_in_parent"
    call str_data_cmp
    mov rcx, [rbp - PRF_I]
    test eax, eax
    jz .prf_parent

    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "after_in_child"
    call str_data_cmp
    mov rcx, [rbp - PRF_I]
    test eax, eax
    jnz .prf_unexpected
    INTERP_GET rdi, atfork_child
    test rdi, rdi
    jnz .prf_append
    xor edi, edi
    extern list_new
    call list_new
    INTERP_SET atfork_child, rax, rdx
    mov rdi, rax
    mov rcx, [rbp - PRF_I]
    jmp .prf_append
.prf_before:
    INTERP_GET rdi, atfork_before
    test rdi, rdi
    jnz .prf_append
    xor edi, edi
    call list_new
    INTERP_SET atfork_before, rax, rdx
    mov rdi, rax
    mov rcx, [rbp - PRF_I]
    jmp .prf_append
.prf_parent:
    INTERP_GET rdi, atfork_parent
    test rdi, rdi
    jnz .prf_append
    xor edi, edi
    call list_new
    INTERP_SET atfork_parent, rax, rdx
    mov rdi, rax
    mov rcx, [rbp - PRF_I]
.prf_append:
    mov rsi, [rbx + rcx*8]              ; the callable
    V_TEST_PTR rsi, rax
    ja .prf_not_call
    mov rax, [rsi + PyObject.ob_type]
    cmp qword [rax + PyTypeObject.tp_call], 0
    je .prf_not_call
    call list_append          ; err: the three fork-hook lists are private to this module
.prf_next:
    inc qword [rbp - PRF_I]
    jmp .prf_loop

.prf_ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.prf_not_call:
    FAIL exc_TypeError_type, "callable must be callable", .prf_fail
.prf_none:
    FAIL exc_TypeError_type, "At least one argument is required.", .prf_fail
.prf_positional:
    FAIL exc_TypeError_type, \
        "register_at_fork() takes no positional arguments", .prf_fail
.prf_unexpected:
    SET_EXC exc_TypeError_type, \
        "register_at_fork() got an unexpected keyword argument"
.prf_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_register_at_fork


;; ============================================================================
;; posix._exit(code) -> does not return
;;
;; The bare exit: no flush, no atexit handlers.  A forked child that failed to
;; exec has to call this rather than unwind, or it would run the parent's
;; cleanup a second time -- including flushing buffers the parent still owns.
;; ============================================================================
DEF_FUNC posix_exit_now
    test rsi, rsi
    jz .pen_zero
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pen_fail
    mov rdi, rax
    jmp .pen_go
.pen_fail:                      ; a code that is not an int: nothing exits
    xor eax, eax
    leave
    ret
.pen_zero:
    xor edi, edi
.pen_go:
    and edi, 0xff
    call sys_exit_now
    ud2
END_FUNC posix_exit_now

;; ============================================================================
;; posix.abort() -> does not return (terminates process with SIGABRT)
;; Fails: 0
;; Flush C stdio streams and call libc abort().
;; ============================================================================
DEF_FUNC posix_abort
    test rsi, rsi
    jnz .pab_argerr
    xor edi, edi
    extern fflush
    call fflush
    extern abort
    call abort
    ud2
.pab_argerr:
    SET_EXC exc_TypeError_type, "abort() takes no arguments"
    RET_NULL
    leave
    ret
END_FUNC posix_abort


;; ============================================================================
;; posix.kill(pid, sig) -> None
;; ============================================================================
PK_ARG    equ 8             ; the first argument, across the second's conversion
PK_FRAME  equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC posix_kill, PK_FRAME
    push rbx
    cmp rsi, 2
    jl .pk_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_pid_arg
    ERR_M1 .pk_fail
    mov [rbp - PK_ARG], rax
    mov rdi, [rbx + 8]
    call obj_as_index
    ERR_M1 .pk_fail
    mov rbx, rax
    CSTRING rdi, "os.kill"
    mov esi, AUDIT_D2(AUDIT_T_INT, AUDIT_T_INT)
    movsxd rdx, dword [rbp - PK_ARG]
    mov rcx, rbx
    call audit_emit_typed
    ERR_M1 .pk_fail
    mov rsi, rbx
    mov rdi, [rbp - PK_ARG]
    call sys_kill
    POSIX_CHECK_RET rax, 0, .pk_fail
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.pk_argerr:
    PM_MISSING "kill", "sig", 2, .pk_fail
.pk_fail:
    pop rbx
    xor eax, eax
    leave
    ret
END_FUNC posix_kill


;; ============================================================================
;; posix.closerange(fd_low, fd_high) -> None
;;
;; Shuts every descriptor in [fd_low, fd_high), which is CPython's half-open
;; span -- the close_range syscall's is inclusive, so the top is stepped down
;; by one.  A forked child cannot safely walk /proc to find what it inherited,
;; and `subprocess` asks for close_fds by DEFAULT, so without this every open
;; file, socket and pipe in the parent leaks into the child.
;;
;; Errors are swallowed, as CPython's is: closing a descriptor that was never
;; open is the ordinary case, not a failure.
;; ============================================================================
PCR_ARG   equ 8             ; the first argument, across the second's conversion
PCR_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC posix_close_range, PCR_FRAME
    push rbx
    cmp rsi, 2
    jl .pcr_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pcr_fail
    mov [rbp - PCR_ARG], rax
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .pcr_fail
    mov rsi, rax
    mov rdi, [rbp - PCR_ARG]
    dec rsi                             ; CPython's top is exclusive
    cmp rsi, rdi
    jl .pcr_empty
    xor edx, edx
    call sys_close_range
.pcr_empty:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.pcr_argerr:
    PM_MISSING "closerange", "fd_high", 2, .pcr_fail
.pcr_fail:
    pop rbx
    xor eax, eax
    leave
    ret
END_FUNC posix_close_range

;; ============================================================================
;; posix.setsid() -> the new session id
;; ============================================================================
DEF_FUNC posix_setsid
    call sys_setsid
    POSIX_CHECK_RET rax, 0, .pss_fail
    V_PACK_I64 rax, rdx
    leave
    ret
.pss_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_setsid

section .text

;; ============================================================================
;; posix.putenv(name, value) -> None   /   posix.unsetenv(name) -> None
;;
;; os.environ.__setitem__ calls the first and __delitem__ the second, so
;; without them `os.environ["X"] = "1"` is a NameError -- which is what the
;; setUp of CPython's test_argparse does on every one of its four hundred
;; tests, and what os_helper.EnvironmentVarGuard is built on.
;;
;; They go through libc rather than a syscall because there is no syscall:
;; the environment is a process-image thing, and glibc's `environ` is what
;; execve is handed here, so setenv keeps the child's view in step with this
;; one's for free.
;;
;; The two refusals are CPython's.  A name with '=' in it is a ValueError
;; because it could not be read back; an empty one is what setenv itself
;; refuses, with EINVAL.
;;
;;   posix_putenv(rdi = args, rsi = nargs) -> rax = Value (None), or 0 raising
;;   posix_unsetenv(rdi = args, rsi = nargs) -> rax = Value (None), or 0 raising
;; ============================================================================
%macro PXE_PATH_DONE 1          ; %1 = a frame slot holding what rdx returned
    mov rdi, %1
    test rdi, rdi
    jz %%none
    mov qword %1, 0
    call obj_decref
%%none:
%endmacro

extern setenv
extern unsetenv
extern builtin_func_new

;; posix_putenv(rdi = args, rsi = nargs) -> rax = Value (None)
;; Fails: 0
PPE_NAME  equ 8             ; the C string
PPE_VALUE equ 16
PPE_ON    equ 24            ; the object holding the name's bytes
PPE_OV    equ 32            ; and the value's
PPE_RC    equ 40            ; setenv's answer, across the releases
PPE_FRAME equ 56            ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL posix_putenv, PPE_FRAME
    push rbx
    mov qword [rbp - PPE_ON], 0
    mov qword [rbp - PPE_OV], 0
    cmp rsi, 2
    jne .ppe_argerr
    mov rbx, rdi

    mov rdi, [rbx]
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .ppe_fail
    mov [rbp - PPE_NAME], rax
    mov [rbp - PPE_ON], rdx

    mov rdi, [rbx + ARG1]
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .ppe_fail
    mov [rbp - PPE_VALUE], rax
    mov [rbp - PPE_OV], rdx

    ; A name carrying '=' could never be read back, and CPython says so.
    mov rdi, [rbp - PPE_NAME]
.ppe_scan:
    movzx eax, byte [rdi]
    test al, al
    jz .ppe_name_ok
    cmp al, '='
    je .ppe_badname
    inc rdi
    jmp .ppe_scan
.ppe_name_ok:
    CSTRING rdi, "os.putenv"
    mov esi, AUDIT_D2(AUDIT_T_BYTES, AUDIT_T_BYTES)
    mov rdx, [rbp - PPE_NAME]
    mov rcx, [rbp - PPE_VALUE]
    call audit_emit_typed
    ERR_M1 .ppe_fail

    mov rdi, [rbp - PPE_NAME]
    mov rsi, [rbp - PPE_VALUE]
    mov edx, 1                      ; overwrite
    call setenv wrt ..plt
    mov [rbp - PPE_RC], eax
    PXE_PATH_DONE [rbp - PPE_OV]
    PXE_PATH_DONE [rbp - PPE_ON]
    cmp dword [rbp - PPE_RC], 0
    jne .ppe_failed_set

    RET_NONE
    pop rbx
    leave
    ret

.ppe_failed_set:
    ; setenv refuses an empty name with EINVAL, and has nothing else to fail
    ; on once the name has been checked.
    mov edi, EINVAL
    xor esi, esi
    call set_oserror
    jmp .ppe_fail

.ppe_badname:
    SET_EXC exc_ValueError_type, "illegal environment variable name"

.ppe_fail:
    PXE_PATH_DONE [rbp - PPE_OV]
    PXE_PATH_DONE [rbp - PPE_ON]
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret

.ppe_argerr:
    FAIL exc_TypeError_type, "putenv expected 2 arguments", .ppe_fail
END_FUNC posix_putenv

;; posix_unsetenv(rdi = args, rsi = nargs) -> rax = Value (None)
;; Fails: 0
PUE_NAME  equ 8
PUE_ON    equ 16
PUE_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL posix_unsetenv, PUE_FRAME
    push rbx
    mov qword [rbp - PUE_ON], 0
    cmp rsi, 1
    jne .pue_argerr
    mov rbx, rdi

    mov rdi, [rbx]
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .pue_fail
    mov [rbp - PUE_NAME], rax
    mov [rbp - PUE_ON], rdx

    CSTRING rdi, "os.unsetenv"
    mov esi, AUDIT_D1(AUDIT_T_BYTES)
    mov rdx, rax
    call audit_emit_typed
    ERR_M1 .pue_fail

    mov rdi, [rbp - PUE_NAME]
    call unsetenv wrt ..plt
    mov rbx, rax
    PXE_PATH_DONE [rbp - PUE_ON]
    test ebx, ebx
    jns .pue_ok
    call __errno_location
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .pue_fail
.pue_ok:
    RET_NONE
    pop rbx
    leave
    ret

.pue_fail:
    PXE_PATH_DONE [rbp - PUE_ON]
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret

.pue_argerr:
    FAIL exc_TypeError_type, "unsetenv expected 1 argument", .pue_fail
END_FUNC posix_unsetenv

;; ============================================================================
;; posixproc_register_env(rdi = the posix module dict) -> void
;; Registers posix.putenv and posix.unsetenv in the posix module dict.
;; ============================================================================
PRE_FRAME equ 16            ; + 1 push = 24 ... padded below
DEF_FUNC posixproc_register_env, PRE_FRAME
    push r12
    sub rsp, 8                  ; pad: 16 + 8 + 8 = 32, so the calls are aligned
    mov r12, rdi
    MODULE_ADD_FUNC posix_putenv, pxe_n_putenv
    MODULE_ADD_FUNC posix_unsetenv, pxe_n_unsetenv
    add rsp, 8
    pop r12
    leave
    ret
END_FUNC posixproc_register_env

section .rodata
pxe_n_putenv:   db "putenv", 0
pxe_n_unsetenv: db "unsetenv", 0
section .text

;; ============================================================================
;; posix.wait() -> (pid, status)
;; Fails: 0
;; Wait for completion of any child process (wait4(-1, &status, 0, NULL)).
;; ============================================================================
PW_STATUS equ 8
PW_PID    equ 16
PW_TUP    equ 24
PW_FRAME  equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC posix_wait, PW_FRAME
    test rsi, rsi
    jnz .pw_argerr
    mov rdi, -1
    lea rsi, [rbp - PW_STATUS]
    mov qword [rbp - PW_STATUS], 0
    xor edx, edx
    xor ecx, ecx
    BLOCKING_WAIT_CALL sys_wait4
    POSIX_CHECK_RET rax, 0, .pw_fail
    mov [rbp - PW_PID], rax
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .pw_fail
    mov [rbp - PW_TUP], rax
    mov rdi, [rbp - PW_PID]
    call val_from_i64
    mov rcx, [rbp - PW_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    movsxd rdi, dword [rbp - PW_STATUS]
    call val_from_i64
    mov rcx, [rbp - PW_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, [rbp - PW_TUP]
    leave
    ret
.pw_argerr:
    SET_EXC exc_TypeError_type, "wait() takes no arguments"
.pw_fail:
    RET_NULL
    leave
    ret
END_FUNC posix_wait

;; ============================================================================
;; posix.waitpid(pid, options) -> (pid, status), and the W* status readers.
;;
;; The status word's encoding, which subprocess and multiprocessing decode by
;; hand through these:
;;   low 7 bits == 0x7f  -> stopped, and (status >> 8) & 0xff is the signal
;;   low 7 bits == 0     -> exited,  and (status >> 8) & 0xff is the code
;;   otherwise           -> signalled, and the low 7 bits are the signal
;;   bit 7 within a signalled status is the core-dump flag
;; ============================================================================
PWP_STATUS equ 8
PWP_TUP    equ 16
PWP_PID    equ 24           ; the pid, across a conversion and tuple_new
PWP_FRAME  equ 24           ; + 1 push = 32, 16-aligned

DEF_FUNC posix_waitpid, PWP_FRAME
    push rbx
    cmp rsi, 2
    jl .pwp_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_pid_arg
    ERR_M1 .pwp_fail
    mov [rbp - PWP_PID], rax
    mov rdi, [rbx + 8]
    call posix_pid_arg
    ERR_M1 .pwp_fail
    mov rdx, rax                    ; options
    mov rdi, [rbp - PWP_PID]        ; pid
    lea rsi, [rbp - PWP_STATUS]
    mov qword [rbp - PWP_STATUS], 0
    xor ecx, ecx                    ; no rusage
    BLOCKING_WAIT_CALL sys_wait4
    POSIX_CHECK_RET rax, 0, .pwp_fail
    mov [rbp - PWP_PID], rax
    mov edi, 2
    call tuple_new
    mov rdi, [rbp - PWP_PID]        ; the pid wait4 reported
    test rax, rax
    jz .pwp_fail
    mov [rbp - PWP_TUP], rax
    call val_from_i64
    mov rcx, [rbp - PWP_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov edi, [rbp - PWP_STATUS]
    movsxd rdi, edi
    call val_from_i64
    mov rcx, [rbp - PWP_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, [rbp - PWP_TUP]
    pop rbx
    leave
    ret
.pwp_fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.pwp_argerr:
    SET_EXC exc_TypeError_type, "waitpid() takes exactly 2 arguments"
    pop rbx
    leave
    ret
END_FUNC posix_waitpid

;; The status readers.  Each takes the status word and answers an int or a
;; bool; every one of them is pure bit arithmetic on it.
%macro POSIX_WSTATUS 3          ; %1 = name, %2 = the body label, %3 = message
DEF_FUNC %1, 16
    test rsi, rsi
    jz %%argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 %%fail
    jmp %2
%%argerr:
    SET_EXC exc_TypeError_type, %3
%%fail:
    xor eax, eax
    leave
    ret
END_FUNC %1
%endmacro

;; ============================================================================
;; pw_status_exits -- the status readers' two shared exits:
;;   pw_ret_int(rax = int64) -> rax = int Value to the jumper's caller, or 0
;;   pw_ret_bool(eax = 0 or nonzero) -> rax = bool Value to the jumper's caller
;; Fails: 0
;;
;; The status readers' bodies below and posix_waitstatus_to_exitcode are
;; JUMPED here, never call: a POSIX_WSTATUS wrapper sets up its DEF_FUNC frame
;; (nothing pushed), converts the argument and jumps to its body with the
;; status in rax; the body jumps to one of these entries, whose `leave` pops
;; the jumper's frame and whose `ret` answers the jumper's caller.  Bare: a
;; prologue would push a second rbp that nothing ever pops.
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_status_exits ; lint: aligned-entry (jumped from framed POSIX_WSTATUS)
pw_ret_int:
    mov rdi, rax
    call val_from_i64
    leave
    ret

pw_ret_bool:
    test eax, eax
    jz .prb_false
    lea rax, [rel bool_true]
    jmp .prb_out
.prb_false:
    lea rax, [rel bool_false]
.prb_out:
    INCREF rax
    leave
    ret
END_FUNC pw_status_exits

;; ============================================================================
;; pw_exitstatus(rax = status) -> WEXITSTATUS, via pw_ret_int
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_exitstatus
    shr rax, 8
    and rax, 0xff
    jmp pw_ret_int
END_FUNC pw_exitstatus

;; ============================================================================
;; pw_termsig(rax = status) -> WTERMSIG, via pw_ret_int
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_termsig
    and rax, 0x7f
    jmp pw_ret_int
END_FUNC pw_termsig

;; ============================================================================
;; pw_stopsig(rax = status) -> WSTOPSIG, via pw_ret_int
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_stopsig
    shr rax, 8
    and rax, 0xff
    jmp pw_ret_int
END_FUNC pw_stopsig

;; ============================================================================
;; pw_ifexited(rax = status) -> WIFEXITED, via pw_ret_bool
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_ifexited
    and eax, 0x7f
    test eax, eax
    setz al
    movzx eax, al
    jmp pw_ret_bool
END_FUNC pw_ifexited

;; ============================================================================
;; pw_ifstopped(rax = status) -> WIFSTOPPED, via pw_ret_bool
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_ifstopped
    and eax, 0xff
    cmp eax, 0x7f
    sete al
    movzx eax, al
    jmp pw_ret_bool
END_FUNC pw_ifstopped

;; ============================================================================
;; pw_ifsignaled(rax = status) -> WIFSIGNALED, via pw_ret_bool
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_ifsignaled
    ; glibc: ((signed char) (((status) & 0x7f) + 1) >> 1) > 0
    ;
    ; The signed-char cast is the whole macro.  0x7f + 1 is 128, which as a
    ; signed byte is -128 and shifts to -64 -- not greater than zero, which is
    ; how a STOPPED status (low byte 0x7f) and a CONTINUED one (0xffff) are
    ; excluded.  Without the cast both answered "signalled".
    mov ecx, eax
    and ecx, 0x7f
    inc ecx
    movsx ecx, cl
    sar ecx, 1
    xor eax, eax
    test ecx, ecx
    setg al                     ; signed, not setnz
    jmp pw_ret_bool
END_FUNC pw_ifsignaled

;; ============================================================================
;; pw_ifcontinued(rax = status) -> WIFCONTINUED, via pw_ret_bool
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_ifcontinued
    cmp eax, 0xffff
    sete al
    movzx eax, al
    jmp pw_ret_bool
END_FUNC pw_ifcontinued

;; ============================================================================
;; pw_coredump(rax = status) -> WCOREDUMP, via pw_ret_bool
;; ============================================================================
DEF_FUNC_BARE_LOCAL pw_coredump
    and eax, 0x80
    jmp pw_ret_bool
END_FUNC pw_coredump

POSIX_WSTATUS posix_wexitstatus, pw_exitstatus, "WEXITSTATUS() takes exactly 1 argument"
POSIX_WSTATUS posix_wtermsig,    pw_termsig,    "WTERMSIG() takes exactly 1 argument"
POSIX_WSTATUS posix_wstopsig,    pw_stopsig,    "WSTOPSIG() takes exactly 1 argument"
POSIX_WSTATUS posix_wifexited,   pw_ifexited,   "WIFEXITED() takes exactly 1 argument"
POSIX_WSTATUS posix_wifstopped,  pw_ifstopped,  "WIFSTOPPED() takes exactly 1 argument"
POSIX_WSTATUS posix_wifsignaled, pw_ifsignaled, "WIFSIGNALED() takes exactly 1 argument"
POSIX_WSTATUS posix_wifcontinued, pw_ifcontinued, "WIFCONTINUED() takes exactly 1 argument"
POSIX_WSTATUS posix_wcoredump,   pw_coredump,   "WCOREDUMP() takes exactly 1 argument"

;; posix.waitstatus_to_exitcode(status) -> int
;; Exited: the code.  Signalled: minus the signal.  Anything else: ValueError.
DEF_FUNC posix_waitstatus_to_exitcode, 16
    test rsi, rsi
    jz .pwe_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pwe_fail
    mov ecx, eax
    and ecx, 0x7f
    test ecx, ecx
    jnz .pwe_signalled
    shr rax, 8
    and rax, 0xff
    jmp pw_ret_int
.pwe_signalled:
    ; The same signed-char test: a stopped or continued status is neither an
    ; exit nor a signal, and CPython raises for it.
    mov ecx, eax
    and ecx, 0x7f
    inc ecx
    movsx ecx, cl
    sar ecx, 1
    test ecx, ecx
    jle .pwe_bad
    and eax, 0x7f
    neg rax
    jmp pw_ret_int
.pwe_bad:
    mov edx, eax
    CSTRING rsi, "invalid wait status: %d"
    cmp al, 0x7f
    jne .pwe_raise
    movzx edx, ah
    CSTRING rsi, "process stopped by delivery of signal %d"
.pwe_raise:
    movsxd rdx, edx
    lea rdi, [rel exc_ValueError_type]
    extern exc_format
    call exc_format
    xor eax, eax
    leave
    ret
.pwe_argerr:
    SET_EXC exc_TypeError_type, "waitstatus_to_exitcode() takes exactly 1 argument"
.pwe_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_waitstatus_to_exitcode

section .text

;; ============================================================================
;; posix.prlimit(pid, resource, soft=None, hard=None) -> (soft, hard)
;;
;; getrlimit, setrlimit and prlimit in one entry point, because they are one
;; syscall: `new` is NULL for a read and `old` is always asked for, so a set
;; answers what the limit WAS, which is what CPython's prlimit returns.  pid 0
;; is this process, and lib/resource.py builds getrlimit and setrlimit on it.
;;
;; RLIM_INFINITY is (unsigned)-1 to the kernel and CPython reports it as -1, so
;; the two values are handed across as SIGNED 64-bit and converted at the
;; boundary rather than in Python.
;; ============================================================================
PRL_NEW  equ 16             ; struct rlimit64 new: two u64
PRL_OLD  equ 32             ; struct rlimit64 old
PRL_PID  equ 40
PRL_RES  equ 48
PRL_FRAME equ 64            ; + 1 push = 72... padded below
global posix_prlimit
DEF_FUNC posix_prlimit, PRL_FRAME
    push rbx
    push r12
    ; Accept exactly 2 or exactly 4 arguments so 3 arguments raise TypeError
    ; rather than falling through to the read-only path below.
    cmp rsi, 2
    je .prl_have_argc
    cmp rsi, 4
    jne .prl_argerr
.prl_have_argc:
    mov rbx, rdi
    mov r12, rsi

    mov rdi, [rbx]
    call posix_pid_arg
    ERR_M1 .prl_failed_nomem
    mov [rbp - PRL_PID], rax
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .prl_failed_nomem
    mov [rbp - PRL_RES], rax

    xor edx, edx                        ; no `new` unless both limits are given
    cmp r12, 4
    jb .prl_call
    mov rax, [rbx + 16]
    LOAD_NONE rcx
    cmp rax, rcx
    je .prl_call
    mov rdi, rax
    call posix_off_arg
    ERR_M1 .prl_failed_nomem
    mov [rbp - PRL_NEW], rax
    mov rdi, [rbx + 24]
    call posix_off_arg
    ERR_M1 .prl_failed_nomem
    mov [rbp - PRL_NEW + 8], rax
    lea rdx, [rbp - PRL_NEW]

.prl_call:
    mov rdi, [rbp - PRL_PID]
    mov rsi, [rbp - PRL_RES]
    lea rcx, [rbp - PRL_OLD]
    extern sys_prlimit64
    call sys_prlimit64
    test rax, rax
    js .prl_failed
    cmp qword [rbp - PRL_RES], 9        ; RLIMIT_AS
    jne .prl_answer
    extern ap_limit_changed
    call ap_limit_changed
.prl_answer:

    mov edi, 2
    call tuple_new
    test rax, rax
    jz .prl_failed_nomem
    mov rbx, rax
    mov rdi, [rbp - PRL_OLD]
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rdi, [rbp - PRL_OLD + 8]
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.prl_failed:
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
.prl_failed_nomem:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
.prl_argerr:
    FAIL exc_TypeError_type, "prlimit() takes exactly 2 or 4 arguments", .prl_failed_nomem
END_FUNC posix_prlimit

;; ============================================================================
;; posix.getrusage(who) -> a 16-tuple of the fields CPython's struct_rusage
;;   carries, in its order
;;
;; struct rusage is two timevals and fourteen longs.  The two times come back
;; as FLOATS of seconds, which is what CPython reports; everything after them
;; is an integer, and the fields Linux does not maintain are 0 there too.
;; lib/resource.py names them.
;; ============================================================================
GRU_BUF   equ 160           ; struct rusage is 144 bytes
GRU_TUP   equ 168
GRU_FRAME equ 176           ; + 1 push = 184... padded below
global posix_getrusage
DEF_FUNC posix_getrusage, GRU_FRAME
    push rbx
    push r12
    test rsi, rsi
    jz .gru_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .gru_nomem
    mov rdi, rax
    lea rsi, [rbp - GRU_BUF]
    extern sys_getrusage
    call sys_getrusage
    test rax, rax
    js .gru_failed

    mov edi, 16
    call tuple_new
    test rax, rax
    jz .gru_nomem
    mov [rbp - GRU_TUP], rax

    ; ru_utime and ru_stime, each a struct timeval at +0 and +16.
    xor r12d, r12d
.gru_time_loop:
    mov rax, r12
    shl rax, 4                          ; 0 then 16
    lea rcx, [rbp - GRU_BUF]
    cvtsi2sd xmm0, qword [rcx + rax]    ; tv_sec
    cvtsi2sd xmm1, qword [rcx + rax + 8]; tv_usec
    mov edi, 1000000
    cvtsi2sd xmm2, rdi
    divsd xmm1, xmm2
    addsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rcx
    mov rcx, [rbp - GRU_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + r12*8], rax
    inc r12
    cmp r12, 2
    jb .gru_time_loop

    ; The fourteen longs that follow, at +32 upwards.
.gru_long_loop:
    lea rcx, [rbp - GRU_BUF]
    mov rdi, [rcx + r12*8 + 16]         ; field i sits at 32 + (i-2)*8
    call val_from_i64
    mov rcx, [rbp - GRU_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + r12*8], rax
    inc r12
    cmp r12, 16
    jb .gru_long_loop

    mov rax, [rbp - GRU_TUP]
    pop r12
    pop rbx
    leave
    ret

.gru_failed:
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
.gru_nomem:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
.gru_argerr:
    FAIL exc_TypeError_type, "getrusage() takes exactly 1 argument", .gru_nomem
END_FUNC posix_getrusage

;; ============================================================================
;; posix.pidfd_open(pid, flags=0) -> int fd
;;
;; Opens a Linux pidfd for `pid` via SYS_pidfd_open (434).  The kernel sets
;; O_CLOEXEC automatically.  Accepts positional or keyword pid=/flags=.
;; ============================================================================
PFO_PID   equ 8
PFO_FLAGS equ 16
PFO_HAVE  equ 24
PFO_NPOS  equ 32
PFO_ARGS  equ 40
PFO_I     equ 48
PFO_FRAME equ 48            ; + 2 pushes = 64, 16-aligned
DEF_FUNC posix_pidfd_open, PFO_FRAME
    push rbx
    push r12
    mov [rbp - PFO_ARGS], rdi
    mov [rbp - PFO_NPOS], rsi
    mov qword [rbp - PFO_PID], 0
    mov qword [rbp - PFO_FLAGS], 0
    mov qword [rbp - PFO_HAVE], 0

    mov r12, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test r12, r12
    jz .pfo_pos
    mov rax, [r12 + PyTupleObject.ob_size]
    sub [rbp - PFO_NPOS], rax

.pfo_pos:
    mov rax, [rbp - PFO_NPOS]
    cmp rax, 2
    ja .pfo_toomany
    test rax, rax
    jz .pfo_kw
    mov rbx, [rbp - PFO_ARGS]
    mov rax, [rbx]
    mov [rbp - PFO_PID], rax
    or qword [rbp - PFO_HAVE], 1
    cmp qword [rbp - PFO_NPOS], 2
    jb .pfo_kw
    mov rax, [rbx + 8]
    mov [rbp - PFO_FLAGS], rax
    or qword [rbp - PFO_HAVE], 2

.pfo_kw:
    test r12, r12
    jz .pfo_parse
    mov qword [rbp - PFO_I], 0
.pfo_kw_loop:
    mov rcx, [rbp - PFO_I]
    cmp rcx, [r12 + PyTupleObject.ob_size]
    jae .pfo_parse
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "pid"
    call str_data_cmp
    mov rcx, [rbp - PFO_I]
    test eax, eax
    jz .pfo_kw_pid
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "flags"
    call str_data_cmp
    mov rcx, [rbp - PFO_I]
    test eax, eax
    jnz .pfo_badkw
    test qword [rbp - PFO_HAVE], 2
    jnz .pfo_dup
    mov rdx, [rbp - PFO_NPOS]
    add rdx, rcx
    mov rbx, [rbp - PFO_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - PFO_FLAGS], rax
    or qword [rbp - PFO_HAVE], 2
    jmp .pfo_kw_next
.pfo_kw_pid:
    test qword [rbp - PFO_HAVE], 1
    jnz .pfo_dup
    mov rdx, [rbp - PFO_NPOS]
    add rdx, rcx
    mov rbx, [rbp - PFO_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - PFO_PID], rax
    or qword [rbp - PFO_HAVE], 1
.pfo_kw_next:
    inc qword [rbp - PFO_I]
    jmp .pfo_kw_loop

.pfo_parse:
    test qword [rbp - PFO_HAVE], 1
    jz .pfo_missing
    mov rdi, [rbp - PFO_PID]
    call posix_pid_arg
    ERR_M1 .pfo_fail
    mov rbx, rax                    ; rbx = pid
    xor r12d, r12d                  ; r12 = flags (default 0)
    test qword [rbp - PFO_HAVE], 2
    jz .pfo_call
    mov rdi, [rbp - PFO_FLAGS]
    call posix_uint_arg
    ERR_M1 .pfo_fail
    test rax, rax
    js .pfo_neg_flags
    mov r12, rax

.pfo_call:
    mov rdi, rbx
    mov rsi, r12
    call sys_pidfd_open
    POSIX_CHECK_RET rax, 0, .pfo_fail
    mov rdi, rax
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.pfo_neg_flags:
    FAIL exc_ValueError_type, "value must be positive", .pfo_fail
.pfo_missing:
    PM_MISSING "pidfd_open", "pid", 1, .pfo_fail
.pfo_toomany:
    FAIL exc_TypeError_type, "pidfd_open() takes at most 2 arguments", .pfo_fail
.pfo_badkw:
    FAIL exc_TypeError_type, "pidfd_open() got an unexpected keyword argument", .pfo_fail
.pfo_dup:
    FAIL exc_TypeError_type, "pidfd_open() got multiple values for argument", .pfo_fail
.pfo_fail:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_pidfd_open

;; ============================================================================
;; posix.getpriority(which, who) -> int
;; Linux SYS_getpriority (140) returns (20 - nice) in 1..40 on success.
;; Fails: 0
;; ============================================================================
global posix_getpriority
PGP_WHICH equ 8
PGP_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC posix_getpriority, PGP_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "getpriority() takes no keyword arguments", .pgp_fail
    cmp rsi, 2
    jne .pgp_arity
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pgp_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .pgp_ovf
    mov [rbp - PGP_WHICH], rax
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .pgp_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .pgp_ovf
    mov rsi, rax
    mov rdi, [rbp - PGP_WHICH]
    mov eax, SYS_getpriority
    syscall
    POSIX_CHECK_RET rax, 0, .pgp_fail
    mov edi, 20
    sub rdi, rax
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.pgp_ovf:
    extern exc_OverflowError_type
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .pgp_fail
.pgp_arity:
    FAIL exc_TypeError_type, "getpriority() takes exactly 2 arguments", .pgp_fail
.pgp_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_getpriority

;; ============================================================================
;; posix.setpriority(which, who, priority) -> None
;; Linux SYS_setpriority (141)
;; Fails: 0
;; ============================================================================
global posix_setpriority
PSP2_WHICH equ 8
PSP2_WHO   equ 16
PSP2_FRAME equ 16               ; + 2 pushes = 32, 16-aligned
DEF_FUNC posix_setpriority, PSP2_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "setpriority() takes no keyword arguments", .psp2_fail
    cmp rsi, 3
    jne .psp2_arity
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .psp2_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .psp2_ovf
    mov [rbp - PSP2_WHICH], rax
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .psp2_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .psp2_ovf
    mov [rbp - PSP2_WHO], rax
    mov rdi, [rbx + 16]
    call posix_int_arg
    ERR_M1 .psp2_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .psp2_ovf
    mov rdx, rax
    mov rdi, [rbp - PSP2_WHICH]
    mov rsi, [rbp - PSP2_WHO]
    mov eax, SYS_setpriority
    syscall
    POSIX_CHECK_RET rax, 0, .psp2_fail
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.psp2_ovf:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .psp2_fail
.psp2_arity:
    FAIL exc_TypeError_type, "setpriority() takes exactly 3 arguments", .psp2_fail
.psp2_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_setpriority

;; ============================================================================
;; posix.unshare(flags) -> None
;; Linux SYS_unshare (272)
;; Fails: 0
;; ============================================================================
global posix_unshare
DEF_FUNC posix_unshare, 16
    NO_KEYWORDS_RET "unshare() takes no keyword arguments", .punsh_fail
    cmp rsi, 1
    jne .punsh_arity
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .punsh_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .punsh_ovf
    mov rdi, rax
    mov eax, SYS_unshare
    syscall
    POSIX_CHECK_RET rax, 0, .punsh_fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.punsh_ovf:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .punsh_fail
.punsh_arity:
    FAIL exc_TypeError_type, "unshare() takes exactly 1 argument", .punsh_fail
.punsh_fail:
    RET_NULL
    leave
    ret
END_FUNC posix_unshare

;; ============================================================================
;; posix.tcsetpgrp(fd, pgid) -> None
;; Fails: 0
;; ============================================================================
global posix_tcsetpgrp
PTS_FD    equ 8
PTS_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC posix_tcsetpgrp, PTS_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "tcsetpgrp() takes no keyword arguments", .pts_fail
    cmp rsi, 2
    jne .pts_arity
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_pid_arg
    ERR_M1 .pts_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .pts_ovf
    mov [rbp - PTS_FD], rax
    mov rdi, [rbx + 8]
    call posix_pid_arg
    ERR_M1 .pts_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .pts_ovf
    mov esi, eax
    mov edi, [rbp - PTS_FD]
    extern tcsetpgrp
    call tcsetpgrp wrt ..plt
    test eax, eax
    js .pts_errno
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pts_errno:
    extern __errno_location
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .pts_fail
.pts_ovf:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .pts_fail
.pts_arity:
    FAIL exc_TypeError_type, "tcsetpgrp() takes exactly 2 arguments", .pts_fail
.pts_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_tcsetpgrp

;; ============================================================================
;; posix.setns(fd, nstype=0) -> None
;; Linux SYS_setns (308)
;; Fails: 0
;; ============================================================================
global posix_setns
PSNS_FD    equ 8
PSNS_FRAME equ 16               ; + 2 pushes = 32, 16-aligned
DEF_FUNC posix_setns, PSNS_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "setns() takes no keyword arguments", .psns_fail
    cmp rsi, 1
    jb .psns_arity
    cmp rsi, 2
    ja .psns_arity
    mov rbx, rdi
    mov r12, rsi
    mov rdi, [rbx]
    extern posix_fildes_arg
    call posix_fildes_arg
    ERR_M1 .psns_fail
    mov [rbp - PSNS_FD], rax
    xor esi, esi
    cmp r12, 2
    jb .psns_call
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .psns_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .psns_ovf
    mov rsi, rax
.psns_call:
    mov rdi, [rbp - PSNS_FD]
    mov eax, SYS_setns
    syscall
    POSIX_CHECK_RET rax, 0, .psns_fail
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.psns_ovf:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .psns_fail
.psns_arity:
    FAIL exc_TypeError_type, "setns() takes 1 or 2 arguments", .psns_fail
.psns_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_setns
