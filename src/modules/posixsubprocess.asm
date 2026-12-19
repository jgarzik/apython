; posixsubprocess.asm - the _posixsubprocess module: fork_exec().
;
; CPython's Modules/_posixsubprocess.c.  Everything that can fail in Python is
; done in the parent, into a table of plain words (the PS_* slots), and the
; child works from that table with system calls alone.  So the child may be a
; vfork(): it shares the parent's memory and stack until it execs, and it must
; not touch an object, a lock, errno or anything else through the thread
; pointer.  Only a preexec_fn, or an id to change to, makes it a real fork.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "posix.inc"
%include "posixpath.inc"
%include "syscall.inc"
%include "errno.inc"
%include "methodinit.inc"
%include "clinic.inc"

extern ap_free
extern ap_malloc
extern clinic_bind
extern core_publish_str
extern dict_new
extern environ
extern exc_OverflowError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_fetch
extern exc_format
extern gc_enabled
extern int_is_integer
extern interp_finalizing
extern list_from_iterable
extern list_type
extern module_new
extern obj_as_index_clamped
extern obj_call_n
extern obj_decref
extern obj_is_true
extern posix_fork_hooked
extern posix_int_arg
extern posix_path_arg
extern rt_fork
extern set_oserror
extern str_from_cstr_heap
extern sys_close
extern sys_close_range
extern sys_dup
extern sys_dup2
extern sys_execve
extern sys_exit_now
extern sys_fcntl
extern sys_setsid
extern sys_umask
extern sys_write
extern value_type
extern xv_args
extern xv_bytes
extern xv_free

global posixsubprocess_module_create

; The table: one slot for each argument, in order, as fork_exec() gets them,
; then what the parent makes of them.
PS_ARGS        equ 0 * 8            ; a vector, or 0
PS_EXECS       equ 1 * 8            ; a vector
PS_CLOSE_FDS   equ 2 * 8
PS_PASS_FDS    equ 3 * 8            ; int[], sorted
PS_CWD         equ 4 * 8            ; a C string, or 0
PS_ENV         equ 5 * 8            ; a vector, or 0 for this process's own
PS_P2CREAD     equ 6 * 8
PS_P2CWRITE    equ 7 * 8
PS_C2PREAD     equ 8 * 8
PS_C2PWRITE    equ 9 * 8
PS_ERRREAD     equ 10 * 8
PS_ERRWRITE    equ 11 * 8
PS_ERRPIPE_R   equ 12 * 8
PS_ERRPIPE_W   equ 13 * 8
PS_RESTORE     equ 14 * 8
PS_SETSID      equ 15 * 8
PS_PGID        equ 16 * 8
PS_GID         equ 17 * 8           ; PS_NO_ID when it is not to change
PS_GROUPS      equ 18 * 8           ; uint32[]
PS_UID         equ 19 * 8
PS_UMASK       equ 20 * 8
PS_PREEXEC     equ 21 * 8           ; a borrowed Value, or 0
PS_VFORK       equ 22 * 8
PS_NARGS       equ 23
PS_NPASS       equ 23 * 8           ; how many pass_fds
PS_NGROUPS     equ 24 * 8           ; how many groups, or PS_NO_GROUPS
PS_SIGMASK     equ 25 * 8           ; the mask to go back to, when PS_VFORK
PS_CWD_OWNED   equ 26 * 8           ; what posix_path_arg asked us to release
PS_SIZE        equ 27 * 8

PS_NO_ID       equ 0xFFFFFFFF
PS_NO_GROUPS   equ -2
PS_MAX_GROUPS  equ 65536

SIG_IGN_       equ 1
NSIG           equ 64
SIGKILL_       equ 9
SIGPIPE_       equ 13
SIGSTOP_       equ 19
SIGXFSZ_       equ 25
F_SETFD_       equ 2
FD_CLOEXEC_    equ 1

section .text

;; ============================================================================
;; ps_int(rdi = a Value) -> rax = it as a C int
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL ps_int
    call posix_int_arg
    ERR_M1 .fail
    movsxd rcx, eax
    cmp rcx, rax
    jne .range
    leave
    ret
.range:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C int"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ps_int

;; ============================================================================
;; ps_replace_exc(rdi = an exception type, rsi = a message) -> nothing
;; Raise this in place of what is pending.
;; ============================================================================
DEF_FUNC_LOCAL ps_replace_exc
    push rdi
    push rsi
    call exc_fetch
    mov rdi, rax
    test rdi, rdi
    jz .none
    call obj_decref
.none:
    pop rsi
    pop rdi
    extern set_exception
    call set_exception
    leave
    ret
END_FUNC ps_replace_exc

;; ============================================================================
;; ps_pass_fds(rdi = the tuple, rsi = the table) -> rax = 0, PS_PASS_FDS and
;;   PS_NPASS filled in
;; Fails: -1
;; The child looks for gaps between them, so they must be in order.
;; ============================================================================
PPF_TAB   equ 8
PPF_PREV  equ 16
PPF_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ps_pass_fds, PPF_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - PPF_TAB], rsi
    mov qword [rbp - PPF_PREV], -1
    mov rdi, [rbx + PyTupleObject.ob_size]
    mov [rsi + PS_NPASS], rdi
    lea rdi, [rdi*4 + 4]
    call ap_malloc
    mov rcx, [rbp - PPF_TAB]
    mov [rcx + PS_PASS_FDS], rax
    xor r12d, r12d
.each:
    cmp r12, [rbx + PyTupleObject.ob_size]
    jae .done
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + r12*8]
    call int_is_integer
    test eax, eax
    jz .bad
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + r12*8]
    call obj_as_index_clamped
    ERR_M1 .fail
    cmp rax, [rbp - PPF_PREV]   ; -1 at first: a negative one is not above it
    jle .bad
    cmp rax, 0x7FFFFFFF
    jg .bad
    mov [rbp - PPF_PREV], rax
    mov rcx, [rbp - PPF_TAB]
    mov rcx, [rcx + PS_PASS_FDS]
    mov [rcx + r12*4], eax
    inc r12
    jmp .each
.done:
    xor eax, eax
    jmp .out
.bad:
    SET_EXC exc_ValueError_type, "bad value(s) in fds_to_keep"
.fail:
    mov rax, -1
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC ps_pass_fds

;; ============================================================================
;; ps_groups(rdi = extra_groups, rsi = the table) -> rax = 0, PS_GROUPS and
;;   PS_NGROUPS filled in
;; Fails: -1
;; ============================================================================
PGR_TAB   equ 8
PGR_LIST  equ 16
PGR_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ps_groups, PGR_FRAME
    push rbx
    push r12
    mov [rbp - PGR_TAB], rsi
    mov qword [rbp - PGR_LIST], 0
    V_TEST_PTR rdi, rax
    ja .not_list
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, list_type
    je .is_list
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS
    jz .not_list
.is_list:
    call list_from_iterable     ; our own: __index__ below may run Python
    ERR_NULL .fail
    mov [rbp - PGR_LIST], rax
    mov rdi, [rax + PyListObject.ob_size]
    cmp rdi, PS_MAX_GROUPS
    ja .many
    mov rcx, [rbp - PGR_TAB]
    mov [rcx + PS_NGROUPS], rdi
    lea rdi, [rdi*4 + 4]
    call ap_malloc
    mov rcx, [rbp - PGR_TAB]
    mov [rcx + PS_GROUPS], rax
    xor r12d, r12d
.each:
    mov rax, [rbp - PGR_LIST]
    cmp r12, [rax + PyListObject.ob_size]
    jae .done
    mov rax, [rax + PyListObject.ob_item]
    mov rbx, [rax + r12*8]
    mov rdi, rbx
    call int_is_integer
    test eax, eax
    jz .not_int
    mov rdi, rbx
    CSTRING rsi, "gid"
    extern posix_id_arg
    call posix_id_arg           ; err: -2 checked below
    cmp rax, -2
    je .bad_id
    mov rcx, [rbp - PGR_TAB]
    mov rcx, [rcx + PS_GROUPS]
    mov [rcx + r12*4], eax
    inc r12
    jmp .each
.done:
    xor ebx, ebx
    jmp .out
.not_list:
    FAIL exc_TypeError_type, "setgroups argument must be a list", .fail
.many:
    FAIL exc_ValueError_type, "too many extra_groups", .fail
.not_int:
    FAIL exc_TypeError_type, "extra_groups must be integers", .fail
.bad_id:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "invalid group id"
    call ps_replace_exc
.fail:
    mov rbx, -1
.out:
    mov rdi, [rbp - PGR_LIST]
    test rdi, rdi
    jz .no_list
    call obj_decref
.no_list:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC ps_groups

;; ============================================================================
;; ps_argv(rdi = args) -> rax = the vector
;; Fails: 0
;; ============================================================================
PAV_SEQ   equ 8
PAV_N     equ 16
PAV_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ps_argv, PAV_FRAME
    push rbx
    mov [rbp - PAV_SEQ], rdi
    mov qword [rbp - PAV_N], -1
    V_TEST_PTR rdi, rax
    ja .convert
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, list_type
    jne .convert
    mov rax, [rdi + PyListObject.ob_size]
    mov [rbp - PAV_N], rax
.convert:
    call list_from_iterable
    ERR_NULL .not_iterable
    mov rbx, rax
    mov rdi, rax
    call xv_args                ; err: tested once the list is released
    push rax
    push rax
    mov rdi, rbx
    call obj_decref
    pop rax
    pop rbx
    test rbx, rbx
    jz .fail
    ; An __fspath__ may have changed the list it was found in.
    mov rax, [rbp - PAV_N]
    cmp rax, -1
    je .out
    mov rcx, [rbp - PAV_SEQ]
    cmp rax, [rcx + PyListObject.ob_size]
    je .out
    mov rdi, rbx
    call xv_free
    FAIL exc_RuntimeError_type, "args changed during iteration", .fail
.not_iterable:
    ; A TypeError is reworded; anything else is the iterator's own.
    mov rax, [gs:ThreadState.current_exception]
    lea rcx, [rel exc_TypeError_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .fail
    mov rdi, rcx
    CSTRING rsi, "argv must be a tuple"
    call ps_replace_exc
.fail:
    xor ebx, ebx
.out:
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC ps_argv

;; ============================================================================
;; The child.  System calls, the table and this stack, from here on.
;; ============================================================================

; PS_TRY -- the system call just made, or on to .error with its errno.
%macro PS_TRY 0
    test rax, rax
    js .error
%endmacro

;; ps_set_cloexec(edi = a descriptor, esi = FD_CLOEXEC or 0) -> rax = 0 or -errno
DEF_FUNC_BARE_LOCAL ps_set_cloexec
    mov edx, esi
    mov esi, F_SETFD_
    jmp sys_fcntl
END_FUNC ps_set_cloexec

;; ============================================================================
;; ps_reset_signals(rdi = a sigset_t*) -> rax = 0 or -errno
;; Give every signal that has a handler its default action, then unblock: no
;; handler of the parent's may run in its memory on the child's behalf.
;; ============================================================================
PRS_SA    equ 32                ; the kernel's struct sigaction, 32 bytes
PRS_MASK  equ 40
PRS_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ps_reset_signals, PRS_FRAME
    push rbx
    mov [rbp - PRS_MASK], rdi
    mov ebx, 1
.each:
    cmp ebx, SIGKILL_
    je .next
    cmp ebx, SIGSTOP_
    je .next
    mov edi, ebx
    xor esi, esi
    lea rdx, [rbp - PRS_SA]
    call ps_sigaction
    test rax, rax
    js .next
    cmp qword [rbp - PRS_SA], SIG_IGN_
    jbe .next                   ; ignored, or the default already
    mov edi, ebx
    call ps_default_signal
.next:
    inc ebx
    cmp ebx, NSIG
    jbe .each
    mov edi, 2                  ; SIG_SETMASK
    mov rsi, [rbp - PRS_MASK]
    xor edx, edx
    mov r10d, 8
    mov eax, SYS_rt_sigprocmask
    syscall
    pop rbx
    leave
    ret
END_FUNC ps_reset_signals

;; ps_sigaction(edi = a signal, rsi = the new action, rdx = where the old goes)
;;   -> rax = 0 or -errno
DEF_FUNC_BARE_LOCAL ps_sigaction
    mov r10d, 8
    mov eax, SYS_rt_sigaction
    syscall
    ret
END_FUNC ps_sigaction

;; ps_default_signal(edi = a signal) -> rax = 0 or -errno
PDS_FRAME equ 32                ; a struct sigaction of zeroes is SIG_DFL
DEF_FUNC_LOCAL ps_default_signal, PDS_FRAME
    pxor xmm0, xmm0
    movups [rbp - PDS_FRAME], xmm0
    movups [rbp - PDS_FRAME + 16], xmm0
    lea rsi, [rbp - PDS_FRAME]
    xor edx, edx
    call ps_sigaction
    leave
    ret
END_FUNC ps_default_signal

;; ============================================================================
;; ps_child(rdi = the table) -> does not return
;;
;; child_exec().  What goes wrong is written to the error pipe in the form
;; subprocess.py takes apart: the exception, errno in hex, and a message.
;; ============================================================================
PCH_TEXT  equ 32                ; the report, up to its message
PCH_FRAME equ 40                ; + 5 pushes = 80, 16-aligned
DEF_FUNC_LOCAL ps_child, PCH_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    CSTRING r12, "noexec"       ; what the report says

    ; pass_fds are for the new program; the error pipe closes when it starts.
    xor r13d, r13d
.inherit:
    cmp r13, [rbx + PS_NPASS]
    jae .ends
    mov rax, [rbx + PS_PASS_FDS]
    mov edi, [rax + r13*4]
    inc r13
    cmp edi, [rbx + PS_ERRPIPE_W]
    je .inherit
    xor esi, esi
    call ps_set_cloexec
    PS_TRY
    jmp .inherit

.ends:
    ; The parent's ends of the pipes.
    mov edi, [rbx + PS_P2CWRITE]
    cmp edi, -1
    je .end1
    call sys_close
    PS_TRY
.end1:
    mov edi, [rbx + PS_C2PREAD]
    cmp edi, -1
    je .end2
    call sys_close
    PS_TRY
.end2:
    mov edi, [rbx + PS_ERRREAD]
    cmp edi, -1
    je .end3
    call sys_close
    PS_TRY
.end3:
    mov edi, [rbx + PS_ERRPIPE_R]
    call sys_close
    PS_TRY

    ; One that sits at 0 or 1 would be overwritten before its own turn below.
    mov r13d, [rbx + PS_C2PWRITE]
    test r13d, r13d
    jnz .move_err
    mov edi, r13d
    call ps_dup_cloexec
    PS_TRY
    mov [rbx + PS_C2PWRITE], rax
.move_err:
    mov r13d, [rbx + PS_ERRWRITE]
    cmp r13d, 1
    ja .standard
    mov edi, r13d
    call ps_dup_cloexec
    PS_TRY
    mov [rbx + PS_ERRWRITE], rax
    jmp .move_err

.standard:
    mov edi, [rbx + PS_P2CREAD]
    xor esi, esi
    call ps_become
    PS_TRY
    mov edi, [rbx + PS_C2PWRITE]
    mov esi, 1
    call ps_become
    PS_TRY
    mov edi, [rbx + PS_ERRWRITE]
    mov esi, 2
    call ps_become
    PS_TRY

    mov rdi, [rbx + PS_CWD]
    test rdi, rdi
    jz .umask
    CSTRING r12, "noexec:chdir"
    mov eax, SYS_chdir
    syscall
    PS_TRY
    CSTRING r12, "noexec"
.umask:
    mov edi, [rbx + PS_UMASK]
    test edi, edi
    js .signals
    call sys_umask
.signals:
    cmp qword [rbx + PS_RESTORE], 0
    je .mask
    mov edi, SIGPIPE_           ; the two this interpreter ignores
    call ps_default_signal
    mov edi, SIGXFSZ_
    call ps_default_signal
.mask:
    cmp qword [rbx + PS_VFORK], 0
    je .session
    lea rdi, [rbx + PS_SIGMASK]
    call ps_reset_signals
    PS_TRY
.session:
    cmp qword [rbx + PS_SETSID], 0
    je .group
    call sys_setsid
    PS_TRY
.group:
    mov esi, [rbx + PS_PGID]
    test esi, esi
    js .groups
    xor edi, edi
    mov eax, SYS_setpgid
    syscall
    PS_TRY
.groups:
    mov rdi, [rbx + PS_NGROUPS]
    test rdi, rdi
    js .gid
    mov rsi, [rbx + PS_GROUPS]
    mov eax, SYS_setgroups
    syscall
    PS_TRY
.gid:
    mov edi, [rbx + PS_GID]
    cmp edi, PS_NO_ID
    je .uid
    mov esi, edi
    mov eax, SYS_setregid
    syscall
    PS_TRY
.uid:
    mov edi, [rbx + PS_UID]
    cmp edi, PS_NO_ID
    je .preexec
    mov esi, edi
    mov eax, SYS_setreuid
    syscall
    PS_TRY

.preexec:
    CSTRING r12, ""
    mov rdi, [rbx + PS_PREEXEC]
    test rdi, rdi
    jz .close
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: any exception is reported, not raised
    test rax, rax
    jnz .close
    CSTRING r12, "Exception occurred in preexec_fn."
    jmp .error                  ; rax = 0: no errno to report
.close:
    ; Last, for preexec_fn may have opened some.
    cmp qword [rbx + PS_CLOSE_FDS], 0
    je .exec
    mov r14d, 3                 ; the first not looked at
    xor r13d, r13d
.gap:
    cmp r13, [rbx + PS_NPASS]
    jae .tail
    mov rax, [rbx + PS_PASS_FDS]
    mov r15d, [rax + r13*4]
    inc r13
    cmp r15d, r14d
    jl .gap
    je .skip
    mov edi, r14d
    lea esi, [r15 - 1]
    xor edx, edx
    call sys_close_range
.skip:
    lea r14d, [r15 + 1]
    jmp .gap
.tail:
    mov edi, r14d
    mov esi, 0x7FFFFFFF
    xor edx, edx
    call sys_close_range

.exec:
    ; os._execvpe()'s search: the first error that is not "no such file".
    mov r13, [rbx + PS_EXECS]
    xor r14d, r14d
    mov r15, [rbx + PS_ENV]
    test r15, r15
    cmovz r15, [rel environ]
    xor eax, eax
.try:
    mov rdi, [r13]
    test rdi, rdi
    jz .tried
    add r13, 8
    mov rsi, [rbx + PS_ARGS]
    mov rdx, r15
    call sys_execve
    cmp rax, -ENOENT
    je .try
    cmp rax, -ENOTDIR
    je .try
    test r14, r14
    cmovz r14, rax
    jmp .try
.tried:
    test r14, r14
    cmovnz rax, r14

.error:                         ; rax = -errno, or 0 for no OSError
    neg rax
    jz .no_errno
    ; "OSError:" errno ":", built from its end.
    lea rsi, [rbp - PCH_TEXT + 31]
    mov byte [rsi], ':'
.digit:
    mov ecx, eax
    and ecx, 15
    lea rdx, [rel ps_hexdigits]
    mov cl, [rdx + rcx]
    dec rsi
    mov [rsi], cl
    shr eax, 4
    jnz .digit
    sub rsi, 8
    mov rax, "OSError:"
    mov [rsi], rax
    lea rdx, [rbp - PCH_TEXT + 32]
    sub rdx, rsi
    jmp .report
.no_errno:
    CSTRING rsi, "SubprocessError:0:"
    mov edx, 18
.report:
    mov edi, [rbx + PS_ERRPIPE_W]
    call sys_write
    mov rsi, r12
    xor edx, edx
.length:
    cmp byte [rsi + rdx], 0
    je .message
    inc edx
    jmp .length
.message:
    mov edi, [rbx + PS_ERRPIPE_W]
    call sys_write
    mov edi, 255
    call sys_exit_now
    ud2
END_FUNC ps_child

;; ps_dup_cloexec(edi = a descriptor) -> rax = a copy that exec closes, or -errno
PDC_FD    equ 8
PDC_FRAME equ 16
DEF_FUNC_LOCAL ps_dup_cloexec, PDC_FRAME
    call sys_dup
    test rax, rax
    js .out
    mov [rbp - PDC_FD], rax
    mov edi, eax
    mov esi, FD_CLOEXEC_
    call ps_set_cloexec
    test rax, rax
    js .out
    mov rax, [rbp - PDC_FD]
.out:
    leave
    ret
END_FUNC ps_dup_cloexec

;; ps_become(edi = a descriptor or -1, esi = 0, 1 or 2) -> rax < 0 for -errno
;; dup2() clears FD_CLOEXEC, except on a descriptor that is there already.
DEF_FUNC_BARE_LOCAL ps_become
    xor eax, eax
    cmp edi, -1
    je .out
    cmp edi, esi
    jne sys_dup2
    xor esi, esi
    jmp ps_set_cloexec
.out:
    ret
END_FUNC ps_become

;; ============================================================================
;; ps_fork(rdi = the table) -> rax = the child's pid, or -errno
;; ============================================================================
PFO_ALL   equ 8                 ; every signal
PFO_PID   equ 16
PFO_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ps_fork, PFO_FRAME
    push rbx
    mov rbx, rdi
    cmp qword [rbx + PS_VFORK], 0
    jne .vfork
    cmp qword [rbx + PS_PREEXEC], 0
    jne .hooked
.fork:
    call rt_fork
    jmp .forked
.hooked:
    call posix_fork_hooked
.forked:
    test rax, rax
    jz .child
    jmp .out

.vfork:
    ; No handler may run in the child: it would run in this process's memory.
    mov qword [rbp - PFO_ALL], -1
    xor edi, edi                ; SIG_BLOCK
    lea rsi, [rbp - PFO_ALL]
    lea rdx, [rbx + PS_SIGMASK]
    mov r10d, 8
    mov eax, SYS_rt_sigprocmask
    syscall
    ; This thread stands still until the child execs; the others need not.
    ALLOW_THREADS_BEGIN
    mov eax, SYS_vfork
    syscall
    test rax, rax
    jz .child
    mov [rbp - PFO_PID], rax
    ALLOW_THREADS_END
    mov rax, [rbp - PFO_PID]
    test rax, rax
    jns .unblock
    call rt_fork                ; some sandboxes allow fork() alone
    test rax, rax
    jz .child
    mov [rbp - PFO_PID], rax
.unblock:
    mov edi, 2                  ; SIG_SETMASK
    lea rsi, [rbx + PS_SIGMASK]
    xor edx, edx
    mov r10d, 8
    mov eax, SYS_rt_sigprocmask
    syscall
    mov rax, [rbp - PFO_PID]
.out:
    pop rbx
    leave
    ret
.child:
    mov rdi, rbx
    call ps_child
    ud2
END_FUNC ps_fork

; PFE(slot) -- a word of the table ps_fork_exec() has in its frame.
%define PFE(x) rbp - PFE_TAB + (x)

;; ============================================================================
;; ps_fork_exec(rdi = args, rsi = nargs) -> rax = the child's pid
;; Fails: 0
;; ============================================================================
PFE_SLOTS equ PS_NARGS * 8                  ; the arguments
PFE_TAB   equ PFE_SLOTS + PS_SIZE           ; the table
PFE_GC    equ PFE_TAB + 8                   ; gc_enabled, to put back, or -1
PFE_I     equ PFE_GC + 8
PFE_FRAME equ ((PFE_I + 15) / 16) * 16      ; + 2 pushes = 16-aligned
DEF_FUNC_LOCAL ps_fork_exec, PFE_FRAME
    push rbx
    push r12
    lea rdx, [rel ps_spec]
    lea rcx, [rbp - PFE_SLOTS]
    call clinic_bind
    ERR_M1 .fail_early
    lea rdi, [rbp - PFE_TAB]
    mov ecx, PS_SIZE / 8
    xor eax, eax
    rep stosq
    mov qword [PFE(PS_NGROUPS)], PS_NO_GROUPS
    mov eax, PS_NO_ID
    mov [PFE(PS_GID)], rax
    mov [PFE(PS_UID)], rax
    mov qword [rbp - PFE_GC], -1

    ; The plain ones, in order.
    xor ebx, ebx
.plain:
    mov rdi, [rbp - PFE_SLOTS + rbx*8]
    lea rax, [rel ps_kinds]
    movzx eax, byte [rax + rbx]
    cmp al, 'i'
    je .int
    cmp al, 'b'
    je .bool
    cmp al, 't'
    jne .next
    V_TEST_PTR rdi, rax
    ja .not_tuple
    mov rax, [rdi + PyObject.ob_type]
    extern tuple_type
    IS_TYPE rax, tuple_type
    je .next
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jnz .next
.not_tuple:
    call value_type
    mov rdx, rax
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "fork_exec() argument 4 must be tuple, not %A"
    call exc_format
    jmp .fail
.bool:
    call obj_is_true
    ERR_M1 .fail
    jmp .store
.int:
    call ps_int
    ERR_M1 .fail
.store:
    mov [rbp - PFE_TAB + rbx*8], rax
.next:
    inc ebx
    cmp ebx, PS_NARGS
    jb .plain

    LOAD_NONE r12
    mov rax, [rbp - PFE_SLOTS + PS_PREEXEC]
    cmp rax, r12
    je .no_preexec
    mov [PFE(PS_PREEXEC)], rax
    cmp qword [rel interp_finalizing], 0
    jne .finalizing
.no_preexec:
    cmp qword [PFE(PS_CLOSE_FDS)], 0
    je .pass_fds
    cmp qword [PFE(PS_ERRPIPE_W)], 3
    jl .low_pipe
.pass_fds:
    mov rdi, [rbp - PFE_SLOTS + PS_PASS_FDS]
    lea rsi, [rbp - PFE_TAB]
    call ps_pass_fds
    ERR_M1 .fail
    ; preexec_fn runs where a collection could call back into anything.
    cmp qword [PFE(PS_PREEXEC)], 0
    je .execs
    xor eax, eax
    xchg rax, [rel gc_enabled]
    mov [rbp - PFE_GC], rax
.execs:
    mov rdi, [rbp - PFE_SLOTS + PS_EXECS]
    call xv_bytes
    ERR_NULL .fail
    mov [PFE(PS_EXECS)], rax
    mov rdi, [rbp - PFE_SLOTS + PS_ARGS]
    cmp rdi, r12
    je .env
    call ps_argv
    ERR_NULL .fail
    mov [PFE(PS_ARGS)], rax
.env:
    mov rdi, [rbp - PFE_SLOTS + PS_ENV]
    cmp rdi, r12
    je .cwd
    call xv_bytes
    ERR_NULL .fail
    mov [PFE(PS_ENV)], rax
.cwd:
    mov rdi, [rbp - PFE_SLOTS + PS_CWD]
    cmp rdi, r12
    je .groups
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .fail
    mov [PFE(PS_CWD)], rax
    mov [PFE(PS_CWD_OWNED)], rdx
.groups:
    mov rdi, [rbp - PFE_SLOTS + PS_GROUPS]
    cmp rdi, r12
    je .gid
    lea rsi, [rbp - PFE_TAB]
    call ps_groups
    ERR_M1 .fail
.gid:
    mov rdi, [rbp - PFE_SLOTS + PS_GID]
    cmp rdi, r12
    je .uid
    ID_ARG "gid", .fail
    mov [PFE(PS_GID)], rax
.uid:
    mov rdi, [rbp - PFE_SLOTS + PS_UID]
    cmp rdi, r12
    je .ready
    ID_ARG "uid", .fail
    mov [PFE(PS_UID)], rax
.ready:
    ; vfork() only for a child that does nothing to its credentials: glibc's
    ; rule for them is that every thread changes together.
    cmp qword [PFE(PS_VFORK)], 0
    je .go
    xor eax, eax
    cmp [PFE(PS_PREEXEC)], rax
    jne .full_fork
    cmp dword [PFE(PS_UID)], PS_NO_ID
    jne .full_fork
    cmp dword [PFE(PS_GID)], PS_NO_ID
    jne .full_fork
    cmp [PFE(PS_NGROUPS)], rax
    jl .go
.full_fork:
    mov qword [PFE(PS_VFORK)], 0
.go:
    lea rdi, [rbp - PFE_TAB]
    call ps_fork
    POSIX_CHECK_RET rax, 0, .fail
    mov rbx, rax
    V_PACK_I64 rbx, rcx
    jmp .cleanup

.finalizing:
    FAIL exc_RuntimeError_type, "preexec_fn not supported at interpreter shutdown", .fail
.low_pipe:
    SET_EXC exc_ValueError_type, "errpipe_write must be >= 3"
.fail:
    xor ebx, ebx
.cleanup:
    mov rdi, [PFE(PS_EXECS)]
    call xv_free
    mov rdi, [PFE(PS_ARGS)]
    call xv_free
    mov rdi, [PFE(PS_ENV)]
    call xv_free
    mov rdi, [PFE(PS_PASS_FDS)]
    call ap_free
    mov rdi, [PFE(PS_GROUPS)]
    call ap_free
    POSIX_PATH_DONE [PFE(PS_CWD_OWNED)]
    cmp qword [rbp - PFE_GC], 1
    jne .done
    mov qword [rel gc_enabled], 1
.done:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail_early:
    xor ebx, ebx
    jmp .done
END_FUNC ps_fork_exec

;; ============================================================================
;; posixsubprocess_module_create() -> rax = the _posixsubprocess module
;; ============================================================================
DEF_FUNC posixsubprocess_module_create
    push rbx
    push r12
    call dict_new
    mov rbx, rax
    ADD_FN_N ps_n_fork_exec, ps_fork_exec, PS_NARGS, PS_NARGS
    CSTRING rdi, "__doc__"
    CSTRING rsi, "A POSIX helper for the subprocess module."
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "_posixsubprocess"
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
END_FUNC posixsubprocess_module_create

section .rodata
ps_n_fork_exec: db "fork_exec", 0
ps_hexdigits:   db "0123456789abcdef"
; What each argument is: an object dealt with by name, a tuple, a truth value,
; or a C int.
ps_kinds:       db "oobtooiiiiiiiibbioooiob"
CLINIC_SPEC ps_spec, "fork_exec", PS_NARGS, PS_NARGS, PS_NARGS, PS_NARGS
