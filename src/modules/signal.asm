; signalmod.asm - the `_signalcore` module (lib/_signal.py is the rest of `_signal`), and delivering a signal to Python code
;
; A signal arrives at a moment the interpreter cannot run Python in: the
; handler is a C frame on some other stack, with no frame, no value stack and
; no idea what half-finished operation it interrupted.  So the C handler here
; records that signal N arrived and optionally writes a wakeup byte.
; The eval loop runs the Python handler at a point of its
; own choosing.  That is CPython's design, and the point it chooses is the
; same one: a backward jump, which is the top of every loop, so a program that
; is computing rather than blocking still notices.
;
; `signal.signal` is the whole reason six stdlib modules could not be imported
; -- doctest, pdb, unittest, asyncio, multiprocessing and signal itself.
;
; What is NOT here, because signal.py guards each with `if 'x' in _globals`:
; pthread_sigmask, sigpending, sigwait, sigtimedwait, sigwaitinfo and
; valid_signals.  They are about a thread's mask, and this interpreter has one
; thread.

%include "macros.inc"
%include "object.inc"
%include "attach.inc"
%include "threadstate.inc"
%include "value.inc"
%include "syscall.inc"
%include "audit.inc"

extern posix_int_arg
extern audit_emit_typed
%include "errno.inc"


extern dict_set_str
extern dict_new
extern module_new
extern str_from_cstr_heap
extern str_from_cstr
extern obj_decref
extern obj_as_index
extern builtin_func_new
extern obj_call_n
extern set_exception
extern set_oserror
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_KeyboardInterrupt_type
extern sigaction
extern sys_alarm
extern sys_pause
extern strsignal
extern pthread_sigmask
extern pthread_kill
extern sigpending
extern sigwait
extern sigwaitinfo
extern sigtimedwait
extern __errno_location
extern clock_gettime
extern get_iterator
extern call_iternext
extern set_new
extern set_add
extern structseq_init_type
extern structseq_new
extern structseq_set
extern structseq_dealloc
extern structseq_repr
extern structseq_getattr
extern type_type

SIG_BLOCK     equ 0
SIG_UNBLOCK   equ 1
SIG_SETMASK   equ 2
SIG_RTMIN     equ 34
SIG_RTMAX     equ 64
SIG_CLOCK_MONOTONIC equ 1

;; The kernel signal numbers run 1..NSIG-1; glibc's NSIG is 65 here.
SIG_NSIG      equ 65
SIG_SA_SIZE   equ 152          ; sizeof(struct sigaction) on x86-64 glibc
SIG_SA_MASK   equ 8            ; sa_mask, 128 bytes
SIG_SA_FLAGS  equ 136
SIG_SA_RESTART equ 0x10000000
SIG_WAKEUP_ERRORS equ 16
SIG_WAKEUP_WARN equ 1
SIG_F_GETFL equ 3

section .bss
;; The Python handler for each signal, as a Value, or 0 for "not ours" --
;; which means SIG_DFL, SIG_IGN or something installed outside this module.
;; Owned; nothing ever releases one, because a handler lives as long as the
;; interpreter does.
global signal_handlers
signal_handlers: resq SIG_NSIG
signal_default_handler: resq 1   ; owned for the life of the interpreter

;; One byte per signal, set by the C handler and cleared when the Python one
;; runs.  A byte rather than a counter: a signal that arrives twice before the
;; handler runs is delivered once, as CPython's is.
signal_pending: resb SIG_NSIG
signal_finalized: resb 1
    alignb 4
signal_wakeup_errors: resd SIG_WAKEUP_ERRORS
    alignb 8

;; Scratch for building a `struct sigaction`.  Only ever touched with signals
;; that are about to be reinstalled, so a handler cannot see it half-written.

section .data
align 8
; One atomic snapshot. The low dword is a signed descriptor, the high
; dword controls whether an EAGAIN write is reported.
signal_wakeup_config: dq (SIG_WAKEUP_WARN << 32) | 0xffffffff

;; "At least one signal is waiting to be delivered" is the EB_SIGNAL bit of
;; eval_breaker (src/attach.asm), the one word the eval loop's checkpoints test,
;; so the check it pays on every backward jump is one load and one branch.
extern eval_breaker
extern tstate_main_ptr

section .text

;; ============================================================================
;; signal_trampoline(rdi = the signal number) -> void
;;
;; The C-level handler.  Everything it does has to be safe to do from a signal:
;; stores and a raw nonblocking write, with no allocation, lock or libc.
;; ============================================================================
ST_BYTE   equ 8
ST_CONFIG equ 16
ST_FRAME  equ 16
DEF_FUNC_LOCAL signal_trampoline, ST_FRAME
    cmp rdi, SIG_NSIG
    jae .st_out
    lea rax, [rel signal_pending]
    mov byte [rax + rdi], 1
    lock or qword [rel eval_breaker], EB_SIGNAL

    mov rax, [rel signal_wakeup_config]
    cmp eax, -1
    je .st_out
    mov [rbp - ST_CONFIG], rax
    mov [rbp - ST_BYTE], dil
    mov edi, eax
    lea rsi, [rbp - ST_BYTE]
    mov edx, 1
    extern sys_write
    call sys_write
    test eax, eax
    jns .st_out
    cmp eax, -EAGAIN
    jne .st_record
    cmp dword [rbp - ST_CONFIG + 4], 0
    je .st_out
.st_record:
    mov edx, eax
    neg edx
    lea rsi, [rel signal_wakeup_errors]
    mov ecx, SIG_WAKEUP_ERRORS
.st_slot:
    xor eax, eax
    lock cmpxchg [rsi], edx
    je .st_error_pending
    add rsi, 4
    dec ecx
    jnz .st_slot
.st_error_pending:
    ; The main thread may have consumed the signal flag before the error
    ; was published by a worker's interrupt_main.
    lock or qword [rel eval_breaker], EB_SIGNAL
.st_out:
    leave
    ret
END_FUNC signal_trampoline

;; ============================================================================
;; signal_mark_pending(rdi = the signal number) -> void
;;
;; Record a signal as arrived without the kernel having delivered one: what
;; _thread.interrupt_main does.  The handler runs at the main thread's next
;; checkpoint, exactly as for a real one.
;; ============================================================================
global signal_mark_pending
DEF_FUNC signal_mark_pending
    test rdi, rdi
    jz .smp_done
    cmp rdi, SIG_NSIG
    jae .smp_done
    cmp byte [rel signal_finalized], 0
    jne .smp_trip
    lea rax, [rel signal_handlers]
    mov rax, [rax + rdi*8]
    test rax, rax
    jz .smp_done
    V_TEST_PTR rax, rcx
    ja .smp_done
.smp_trip:
    call signal_trampoline
.smp_done:
    leave
    ret
END_FUNC signal_mark_pending

;; ============================================================================
;; signal_fini() -> void
;; Restore default handlers and release Python handler refs at shutdown,
;; before GC and module teardown.
;; ============================================================================
global signal_fini
DEF_FUNC signal_fini, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov byte [rel signal_finalized], 1
    mov ebx, 1
.sf_loop:
    cmp rbx, SIG_NSIG
    jae .sf_done
    lea rax, [rel signal_pending]
    mov byte [rax + rbx], 0
    lea rcx, [rel signal_handlers]
    mov rax, [rcx + rbx*8]
    mov qword [rcx + rbx*8], 0
    test rax, rax
    jz .sf_next
    V_TEST_PTR rax, rdx
    ja .sf_next
    push rax
    sub rsp, 8
    mov rdi, rbx
    xor esi, esi                ; SIG_DFL
    call signal_install
    add rsp, 8
    pop rdi
    call obj_decref
.sf_next:
    inc rbx
    jmp .sf_loop
.sf_done:
    lock and qword [rel eval_breaker], ~EB_SIGNAL
    pop rbx
    leave
    ret
END_FUNC signal_fini

;; ============================================================================
;; signal_report_race_error(rdi = signum) -> void
;; Report an unraisable OSError when a pending signal has no Python handler.
;; ============================================================================
SRE_SAVED equ 8
SRE_MSG   equ 16
SRE_EXC   equ 24
SRE_BUF   equ 88                ; 64-byte scratch buffer [rbp-88..rbp-25]
SRE_FRAME equ 96                ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL signal_report_race_error, SRE_FRAME
    push rdi
    sub rsp, 8
    call exc_fetch
    mov [rbp - SRE_SAVED], rax
    add rsp, 8
    pop rcx                     ; signum
    lea rdi, [rbp - SRE_BUF]
    mov esi, 64
    CSTRING rdx, "Signal %d ignored due to race condition"
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SRE_BUF]
    call str_from_cstr_heap
    test rax, rax
    jz .sre_restore
    mov [rbp - SRE_MSG], rax
    extern exc_OSError_type
    extern exc_new
    lea rdi, [rel exc_OSError_type]
    mov rsi, rax
    xor edx, edx
    call exc_new
    mov [rbp - SRE_EXC], rax
    mov rdi, [rbp - SRE_MSG]
    call obj_decref
    mov rdi, [rbp - SRE_EXC]
    test rdi, rdi
    jz .sre_restore
    xor esi, esi
    extern traceback_print_unraisable
    call traceback_print_unraisable
    mov rdi, [rbp - SRE_EXC]
    call obj_decref
.sre_restore:
    mov rdi, [rbp - SRE_SAVED]
    call exc_restore
    leave
    ret
END_FUNC signal_report_race_error

;; signal_after_fork_child() -> void
;; Pending work belongs to the parent. The child's fork hooks may reset its
;; inherited descriptor independently of the signal state.
DEF_FUNC_BARE signal_after_fork_child
    xor eax, eax
    lea rdi, [rel signal_pending]
    mov ecx, SIG_NSIG
    rep stosb
    lea rdi, [rel signal_wakeup_errors]
    mov ecx, SIG_WAKEUP_ERRORS
    rep stosd
    lock and qword [rel eval_breaker], ~EB_SIGNAL
    ret
END_FUNC signal_after_fork_child

;; signal_report_wakeup_error(rdi = errno) -> void
;; Runs under the GIL with the original exception out of the way.
SWE_ERR   equ 8
SWE_SAVED equ 16
SWE_EXC   equ 24
SWE_MSG   equ 32
SWE_FRAME equ 32
DEF_FUNC_LOCAL signal_report_wakeup_error, SWE_FRAME
    mov [rbp - SWE_ERR], rdi
    extern exc_fetch
    call exc_fetch
    mov [rbp - SWE_SAVED], rax
    mov rdi, [rbp - SWE_ERR]
    xor esi, esi
    xor edx, edx
    extern oserror_build
    call oserror_build
    test rax, rax
    jz .swe_restore
    mov [rbp - SWE_EXC], rax
    CSTRING rdi, "Exception ignored when trying to write to the signal wakeup fd"
    call str_from_cstr_heap
    mov [rbp - SWE_MSG], rax
    mov rdi, [rbp - SWE_EXC]
    xor esi, esi
    mov rdx, rax
    extern traceback_print_unraisable_msg
    call traceback_print_unraisable_msg
    mov rdi, [rbp - SWE_MSG]
    call obj_decref
    mov rdi, [rbp - SWE_EXC]
    call obj_decref
.swe_restore:
    mov rdi, [rbp - SWE_SAVED]
    extern exc_restore
    call exc_restore
    leave
    ret
END_FUNC signal_report_wakeup_error

;; ============================================================================
;; signal_install(rdi = signum, rsi = the C handler to install) -> rax = 0 ok
;;
;; sigaction(2) with sa_flags = 0, which is what CPython's PyOS_setsig passes.
;;
;; Deliberately omits SA_RESTART: PEP 475 requires software retry, not kernel
;; restart.  With SA_RESTART a blocked read never returns until completion, so
;; a Python signal handler cannot run to unblock it (e.g. `signal.alarm(1)`
;; during `f.read(6)`, tested by CPython's test_io.check_interrupted_read_retry).
;;
;; The restart PEP 475 promises is done in software instead: the syscall
;; funnels in runtime.asm retry EINTR themselves, and the ones with a Python
;; frame to run a handler on run signal_run_pending in between.
;; ============================================================================
SI_NUM   equ 8
SI_ACT   equ 16 + SIG_SA_SIZE
SI_OLD   equ SI_ACT + SIG_SA_SIZE
SI_FRAME equ (SI_OLD + 15) & ~15
DEF_FUNC_LOCAL signal_install, SI_FRAME
    mov [rbp - SI_NUM], rdi
    lea rax, [rbp - SI_ACT]
    mov [rax], rsi                          ; sa_handler
    mov dword [rax + SIG_SA_FLAGS], 0
    ; An empty sa_mask: only the signal being delivered is blocked, which is
    ; sigaction's own default and what CPython asks for.
    lea rdi, [rax + SIG_SA_MASK]
    xor eax, eax
    mov ecx, 128 / 8
    rep stosq
    mov rdi, [rbp - SI_NUM]
    lea rsi, [rbp - SI_ACT]
    lea rdx, [rbp - SI_OLD]
    call sigaction
    leave
    ret
END_FUNC signal_install

;; ============================================================================
;; signal_run_pending() -> rax = 0 when every handler ran, 1 when one raised
;;
;; Called from the eval loop with a live frame, so a handler that raises can
;; be unwound the ordinary way.  The flag is cleared FIRST: a signal that
;; arrives while a handler is running sets it again and is delivered on the
;; next pass rather than being lost.
;; ============================================================================
SRP_I     equ 8
SRP_FN    equ 16            ; the handler being called
; The two-Value argument array.  A slot names its LOWEST address and the
; array grows UPWARD toward rbp, so args[0] is [rbp - SRP_ARGS] and args[1]
; is eight bytes above it -- and nothing else may live in either.  Putting
; the callable at SRP_ARGS+8 made it args[1]: every handler was called with
; itself as the frame, and the None meant for the frame went one word past
; the array.
SRP_ARGS  equ 32
SRP_S1    equ 48            ; spill slots, by nesting depth
SRP_FRAME equ 56            ; 40 + 8 slots + 8 pad, + 1 push = 64, 16-aligned
global signal_run_pending
DEF_FUNC signal_run_pending, SRP_FRAME
    push rbx
    ; Handlers run on the main thread and nowhere else.  Another thread that
    ; gets here -- an interrupted syscall of its own -- leaves the flag set
    ; for the main thread's next checkpoint.
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .srp_not_main
    lock and qword [rel eval_breaker], ~EB_SIGNAL
    xor ebx, ebx
.srp_wakeup_errors:
    lea rdx, [rel signal_wakeup_errors]
    cmp dword [rdx + rbx*4], 0
    je .srp_wakeup_next
    xor edi, edi
    xchg [rdx + rbx*4], edi
    test edi, edi
    jz .srp_wakeup_next
    call signal_report_wakeup_error
.srp_wakeup_next:
    inc ebx
    cmp ebx, SIG_WAKEUP_ERRORS
    jb .srp_wakeup_errors
    mov ebx, 1
.srp_loop:
    cmp rbx, SIG_NSIG
    jae .srp_done
    lea rax, [rel signal_pending]
    cmp byte [rax + rbx], 0
    je .srp_next
    mov byte [rax + rbx], 0
    lea rax, [rel signal_handlers]
    mov rax, [rax + rbx*8]
    test rax, rax
    jz .srp_no_handler
    ; SIG_DFL and SIG_IGN live in the table as the ints 0 and 1; neither is
    ; something to call.  If a handler was removed or finalized after the
    ; signal tripped, report the unraisable OSError as CPython does.
    V_TEST_PTR rax, rcx
    ja .srp_no_handler
    LOAD_NONE rcx
    cmp rax, rcx
    jne .srp_have_handler
.srp_no_handler:
    mov rdi, rbx
    call signal_report_race_error
    jmp .srp_next
.srp_have_handler:
    INCREF rax
    mov [rbp - SRP_FN], rax                 ; keep strong ref to handler
    mov rdi, rbx
    call val_from_i64
    mov [rbp - SRP_ARGS], rax               ; args[0] = the signal number

    ; args[1] is the interrupted frame, and it has to be a real one: pdb's
    ; sigint_handler stores it, and traceback.print_stack(frame) walks it.
    ; It is the frame this loop is running in, which is what eval_saved_r12
    ; holds -- the same one sys._getframe() answers with.
    mov rdi, [gs:ThreadState.eval_saved_r12]
    test rdi, rdi
    jz .srp_no_frame
    extern frameobj_for
    call frameobj_for
    test rax, rax
    jnz .srp_have_frame
.srp_no_frame:
    LOAD_NONE rax
    INCREF rax
.srp_have_frame:
    mov [rbp - SRP_ARGS + 8], rax           ; args[1]

    mov rdi, [rbp - SRP_FN]
    lea rsi, [rbp - SRP_ARGS]
    mov edx, 2
    call obj_call_n             ; err: .srp_raised, below
    mov [rbp - SRP_S1], rax
    mov rax, [rbp - SRP_ARGS]
    DECREF_V rax, rcx
    mov rdi, [rbp - SRP_ARGS + 8]
    call obj_decref
    mov rdi, [rbp - SRP_FN]
    call obj_decref
    mov rax, [rbp - SRP_S1]
    test rax, rax
    jz .srp_raised
    DECREF_V rax, rcx
.srp_next:
    inc rbx
    jmp .srp_loop
.srp_done:
.srp_not_main:
    xor eax, eax
    pop rbx
    leave
    ret
.srp_raised:
    lock or qword [rel eval_breaker], EB_SIGNAL
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC signal_run_pending

;; ============================================================================
;; signal_arg(rdi = a Value) -> rax = the signal number
;; Fails: 0
;;
;; Every entry point takes one, and every one of them has to refuse a number
;; outside 1..NSIG-1 rather than index the tables with it.
;; ============================================================================
DEF_FUNC_LOCAL signal_arg
    ; obj_as_index takes an unpacked (payload, tag) pair rather than a Value.
    mov rax, rdi
    mov rdi, rax
    call posix_int_arg
    ERR_M1 .sa_fail
    test rax, rax
    js .sa_range
    cmp rax, SIG_NSIG
    jae .sa_range
    test rax, rax
    je .sa_range
    leave
    ret
.sa_range:
    SET_EXC exc_ValueError_type, "signal number out of range"
.sa_fail:
    RET_NULL
    leave
    ret
END_FUNC signal_arg

;; ============================================================================
;; signal_method_signal(args, nargs) -> the handler that was installed before
;;
;; signal(signum, handler).  `handler` is SIG_DFL (0), SIG_IGN (1) or a
;; callable; anything else is a TypeError, as CPython has it.
;; Fails: 0
;; ============================================================================
SS_NUM   equ 8
SS_OLD   equ 16
SS_FRAME equ 32             ; + 1 push = 40... pad to land right
SMS_S1    equ 32            ; spill slots, by nesting depth
SMS_FRAME equ 40            ; 24 + 8 slots + 8 pad, + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL signal_method_signal, SMS_FRAME
    push rbx
    cmp rsi, 2
    jne .ss_argerr
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .ss_thread
    mov rbx, rdi
    mov rdi, [rbx]
    call signal_arg
    ERR_NULL .ss_fail
    mov [rbp - SS_NUM], rax

    ; What was there before, so it can be handed back.
    lea rcx, [rel signal_handlers]
    mov rax, [rcx + rax*8]
    test rax, rax
    jnz .ss_have_old
    ; Not ours: report SIG_DFL, which is what it will be unless someone
    ; outside this interpreter installed something.
    xor edi, edi
    call val_from_i64
    jmp .ss_old_ready
.ss_have_old:
    INCREF_V rax, rcx
.ss_old_ready:
    mov [rbp - SS_OLD], rax

    ; The new one.  SIG_DFL and SIG_IGN arrive as the ints 0 and 1.
    mov rdi, [rbx + ARG1]
    test rdi, rdi
    jz .ss_typeerr
    V_TEST_PTR rdi, rax
    ja .ss_maybe_sentinel
    ; A pointer is only a handler if it is callable; CPython's check is the
    ; same one, tp_call being non-NULL, and a str got that far here.
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .ss_typeerr
    cmp qword [rax + PyTypeObject.tp_call], 0
    jne .ss_callable
    jmp .ss_typeerr
.ss_maybe_sentinel:
    V_IS_INT rdi, rax
    jb .ss_typeerr
    mov rax, rdi
    sub rax, [rel v_int_bias]
    test rax, rax
    je .ss_dfl
    cmp rax, 1
    je .ss_ign
    jmp .ss_typeerr

.ss_dfl:
    mov rdi, [rbp - SS_NUM]
    xor esi, esi                            ; SIG_DFL
    jmp .ss_install
.ss_ign:
    mov rdi, [rbp - SS_NUM]
    mov esi, 1                              ; SIG_IGN
    jmp .ss_install

.ss_callable:
    ; A callable of any kind: the C handler goes in, and the object is kept
    ; here for signal_run_pending to call.
    mov rdi, [rbp - SS_NUM]
    lea rsi, [rel signal_trampoline]
.ss_install:
    mov [rbp - SMS_S1], rdi
    call signal_install
    mov rdi, [rbp - SMS_S1]
    test eax, eax
    js .ss_oserror

    ; Record it only once the kernel has accepted it, so a refused signal --
    ; SIGKILL, SIGSTOP -- leaves the table as it was.
    ; The table holds whatever was installed, sentinel or callable, so that
    ; getsignal can tell SIG_IGN from SIG_DFL -- they are the ints 1 and 0,
    ; and an entry of 0 means "never set", which reads as SIG_DFL too.
    mov rcx, [rbp - SS_NUM]
    lea rdx, [rel signal_handlers]
    mov rax, [rbx + ARG1]
    INCREF_V rax, rsi
    mov [rdx + rcx*8], rax
.ss_return:
    mov rax, [rbp - SS_OLD]
    pop rbx
    leave
    ret

.ss_oserror:
    ; sigaction refuses SIGKILL and SIGSTOP, and EINVAL is the only way it can
    ; fail once the number has been range-checked -- which is the OSError
    ; CPython reports for those two.
    mov rax, [rbp - SS_OLD]
    DECREF_V rax, rcx
    mov edi, EINVAL
    xor esi, esi
    call set_oserror
.ss_fail:
    RET_NULL
    pop rbx
    leave
    ret
.ss_typeerr:
    mov rax, [rbp - SS_OLD]
    DECREF_V rax, rcx
    FAIL exc_TypeError_type, "signal handler must be signal.SIG_IGN, signal.SIG_DFL, or a callable object", .ss_fail
.ss_argerr:
    FAIL exc_TypeError_type, "signal() takes exactly 2 arguments", .ss_fail
.ss_thread:
    FAIL exc_ValueError_type, \
        "signal only works in main thread of the main interpreter", .ss_fail
END_FUNC signal_method_signal

;; ============================================================================
;; signal_method_getsignal(args, nargs) -> the current handler
;;
;; The object that was installed, or the ints SIG_DFL / SIG_IGN.  CPython
;; answers None for a handler installed outside Python; this cannot tell that
;; apart from SIG_DFL and says SIG_DFL, which is what it was before anything
;; touched it.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL signal_method_getsignal, 16
    cmp rsi, 1
    jne .sg_argerr
    mov rdi, [rdi]
    call signal_arg
    ERR_NULL .sg_fail
    lea rcx, [rel signal_handlers]
    mov rax, [rcx + rax*8]
    test rax, rax
    jz .sg_default
    INCREF_V rax, rcx
    leave
    ret
.sg_default:
    xor edi, edi
    call val_from_i64
    leave
    ret
.sg_argerr:
    SET_EXC exc_TypeError_type, "getsignal() takes exactly 1 argument"
.sg_fail:
    RET_NULL
    leave
    ret
END_FUNC signal_method_getsignal

;; _signalcore.set_wakeup_fd(fd, warn_on_full_buffer) -> previous fd
;; Fails: 0
;; The Python wrapper supplies the default and accepts the keyword.
SWF_ARGS  equ 8
SWF_FD    equ 16
SWF_WARN  equ 24
SWF_MSG   equ 80
SWF_FRAME equ 80
DEF_FUNC_LOCAL signal_set_wakeup_fd, SWF_FRAME
    cmp rsi, 2
    jne .swf_args
    mov [rbp - SWF_ARGS], rdi
    mov rdi, [rdi]
    extern posix_int32_arg
    call posix_int32_arg
    ERR_M1 .swf_fail
    mov [rbp - SWF_FD], rax
    mov rdi, [rbp - SWF_ARGS]
    mov rdi, [rdi + 8]
    extern obj_is_true
    call obj_is_true
    ERR_M1 .swf_fail
    mov [rbp - SWF_WARN], rax

    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .swf_thread
    mov rdi, [rbp - SWF_FD]
    cmp edi, -1
    je .swf_publish
    mov esi, SIG_F_GETFL
    xor edx, edx
    extern sys_fcntl
    call sys_fcntl
    test rax, rax
    js .swf_oserror
    test eax, O_NONBLOCK
    jz .swf_blocking

.swf_publish:
    mov rax, [rel signal_wakeup_config]
    mov rcx, [rbp - SWF_WARN]
    shl rcx, 32
    mov edx, [rbp - SWF_FD]
    or rcx, rdx
    mov [rel signal_wakeup_config], rcx
    movsxd rax, eax
    V_PACK_I64 rax, rcx
    leave
    ret
.swf_oserror:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .swf_fail
.swf_args:
    FAIL exc_TypeError_type, "set_wakeup_fd() takes exactly 2 arguments", .swf_fail
.swf_thread:
    FAIL exc_ValueError_type, \
        "set_wakeup_fd only works in main thread of the main interpreter", .swf_fail
.swf_blocking:
    lea rdi, [rbp - SWF_MSG]
    mov esi, SWF_MSG - SWF_WARN
    CSTRING rdx, "the fd %i must be in non-blocking mode"
    mov ecx, [rbp - SWF_FD]
    xor eax, eax
    extern snprintf
    call snprintf wrt ..plt
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rbp - SWF_MSG]
    call set_exception
.swf_fail:
    RET_NULL
    leave
    ret
END_FUNC signal_set_wakeup_fd

;; signal.siginterrupt(signum, flag) -> None
;; Fails: 0
;; Change only SA_RESTART in the action already installed for this signal.
SIR_NUM    equ 8
SIR_FLAG   equ 16
SIR_ACTION equ 176
SIR_FRAME  equ 176
DEF_FUNC_LOCAL signal_method_siginterrupt, SIR_FRAME
    cmp rsi, 2
    jne .sir_args
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .sir_thread
    mov [rbp - SIR_FLAG], rdi          ; argument array until flag conversion
    mov rdi, [rdi]
    call posix_int32_arg
    ERR_M1 .sir_fail
    mov [rbp - SIR_NUM], rax
    mov rdi, [rbp - SIR_FLAG]
    mov rdi, [rdi + ARG1]
    call posix_int32_arg
    ERR_M1 .sir_fail
    mov [rbp - SIR_FLAG], rax
    mov rdi, [rbp - SIR_NUM]
    test edi, edi
    jz .sir_range
    cmp edi, SIG_NSIG
    jae .sir_range
    xor esi, esi
    lea rdx, [rbp - SIR_ACTION]
    call sigaction
    test eax, eax
    js .sir_oserror

    lea rsi, [rbp - SIR_ACTION]
    mov ecx, [rsi + SIG_SA_FLAGS]
    mov eax, ecx
    and ecx, ~SIG_SA_RESTART
    or eax, SIG_SA_RESTART
    cmp qword [rbp - SIR_FLAG], 0
    cmove ecx, eax
    mov [rsi + SIG_SA_FLAGS], ecx
    mov rdi, [rbp - SIR_NUM]
    xor edx, edx
    call sigaction
    test eax, eax
    js .sir_oserror
    LOAD_NONE rax
    leave
    ret
.sir_oserror:
    call __errno_location
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .sir_fail
.sir_args:
    FAIL exc_TypeError_type, "siginterrupt expected 2 arguments", .sir_fail
.sir_range:
    FAIL exc_ValueError_type, "signal number out of range", .sir_fail
.sir_thread:
    FAIL exc_ValueError_type, \
        "signal only works in main thread of the main interpreter", .sir_fail
.sir_fail:
    RET_NULL
    leave
    ret
END_FUNC signal_method_siginterrupt

;; ============================================================================
;; signal_method_default_int_handler(args, nargs) -> rax = 0, always
;; Fails: 0
;; The handler SIGINT starts with: KeyboardInterrupt, pending.
;; ============================================================================
DEF_FUNC_LOCAL signal_method_default_int_handler
    SET_EXC exc_KeyboardInterrupt_type, ""
    leave
    ret
END_FUNC signal_method_default_int_handler

;; ============================================================================
;; signal_method_raise_signal(args, nargs) -> None
;; raise_signal(signum): send the signal to this process.
;; Fails: 0
;; ============================================================================
SMRS_S1   equ 24            ; spill slots, by nesting depth
SMRS_FRAME equ 32           ; 16 + 8 slots + 8 pad, + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL signal_method_raise_signal, SMRS_FRAME
    cmp rsi, 1
    jne .sr_argerr
    mov rdi, [rdi]
    call signal_arg
    ERR_NULL .sr_fail
    mov [rbp - SMRS_S1], rax
    extern sys_getpid
    call sys_getpid
    mov rsi, [rbp - SMRS_S1]
    mov rdi, rax
    extern sys_kill
    call sys_kill
    test rax, rax
    js .sr_oserror
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.sr_oserror:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .sr_fail
.sr_argerr:
    SET_EXC exc_TypeError_type, "raise_signal() takes exactly 1 argument"
.sr_fail:
    RET_NULL
    leave
    ret
END_FUNC signal_method_raise_signal

;; ============================================================================
;; signal_method_alarm(args, nargs) -> the seconds left on the previous alarm
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL signal_method_alarm, 16
    cmp rsi, 1
    jne .sal_argerr
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .sal_thread
    mov rax, [rdi]
    mov rdi, rax
    call posix_int_arg
    ERR_M1 .idx_fail
    mov rdi, rax
    call sys_alarm
    mov rdi, rax
    call val_from_i64
    leave
    ret
.sal_argerr:
    SET_EXC exc_TypeError_type, "alarm() takes exactly 1 argument"
    RET_NULL
    leave
    ret
.sal_thread:
    SET_EXC exc_ValueError_type, \
        "signal only works in main thread of the main interpreter"
    RET_NULL
    leave
    ret
.idx_fail:                      ; not an index: the exception is pending
    RET_NULL
    leave
    ret
END_FUNC signal_method_alarm

;; ============================================================================
;; signal_method_pause(args, nargs) -> None
;; Blocks until a signal arrives.  Its handler runs at the next backward jump,
;; like any other, so a KeyboardInterrupt out of pause() surfaces there.
;; ============================================================================
DEF_FUNC_LOCAL signal_method_pause, 16
    BLOCKING_CALL sys_pause
    LOAD_NONE rax
    INCREF rax
    leave
    ret
END_FUNC signal_method_pause

;; ============================================================================
;; signal_method_strsignal(args, nargs) -> the platform's description, or None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL signal_method_strsignal, 16
    cmp rsi, 1
    jne .sts_argerr
    mov rax, [rdi]
    mov rdi, rax
    call posix_int_arg
    ERR_M1 .idx_fail
    test rax, rax
    jle .sts_range
    cmp rax, SIG_NSIG
    jae .sts_range
    mov rdi, rax
    call strsignal
    test rax, rax
    jz .sts_none
    mov rdi, rax
    call str_from_cstr
    leave
    ret
.sts_range:
    SET_EXC exc_ValueError_type, "signal number out of range"
    RET_NULL
    leave
    ret
.sts_none:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.sts_argerr:
    SET_EXC exc_TypeError_type, "strsignal() takes exactly 1 argument"
    leave
    ret
.idx_fail:                      ; not an index: the exception is pending
    RET_NULL
    leave
    ret
END_FUNC signal_method_strsignal

;; ============================================================================
;; signal_default_handler_get() -> borrowed default SIGINT handler
;;
;; Import initialization can build _signalcore before installing SIGINT.
;; Both paths share this object, regardless of which gets to it first.
;; ============================================================================
DEF_FUNC_LOCAL signal_default_handler_get
    mov rax, [rel signal_default_handler]
    test rax, rax
    jnz .done
    lea rdi, [rel signal_method_default_int_handler]
    lea rsi, [rel signal_s_default_int_handler]
    call builtin_func_new
    mov [rel signal_default_handler], rax
.done:
    leave
    ret
END_FUNC signal_default_handler_get

;; ============================================================================
;; signal_default_init() -> void
;;
;; Called once at start-up: SIGINT gets default_int_handler, so Ctrl-C raises
;; KeyboardInterrupt at the next backward jump instead of killing the process
;; where it stands.  That is what CPython does, and what every `except
;; KeyboardInterrupt` in the stdlib is written against.
;;
;; CPython also ignores SIGPIPE and SIGXFSZ so a closed pipe or file-size
;; limit is reported as a catchable write error.
;; ============================================================================
SDI_FRAME equ 16            ; + 0 pushes = 16
global signal_default_init
DEF_FUNC signal_default_init, SDI_FRAME
    call signal_default_handler_get
    test rax, rax
    jz .sdi_ignore
    INCREF rax   ; the SIGINT table owns a reference too
    lea rcx, [rel signal_handlers]
    mov [rcx + 2*8], rax                    ; SIGINT
    mov edi, 2
    lea rsi, [rel signal_trampoline]
    call signal_install
.sdi_ignore:
    mov edi, 13                             ; SIGPIPE
    call signal_default_ignore
    mov edi, 25                             ; SIGXFSZ
    call signal_default_ignore
    leave
    ret
END_FUNC signal_default_init

;; signal_default_ignore(rdi = signum) -> void
;; Publish SIG_IGN to getsignal only if the kernel accepted it.
SDIGN_SIGNUM equ 8
SDIGN_FRAME  equ 16
DEF_FUNC_LOCAL signal_default_ignore, SDIGN_FRAME
    mov [rbp - SDIGN_SIGNUM], rdi
    mov esi, 1                              ; SIG_IGN
    call signal_install
    test eax, eax
    js .out
    mov rdi, [rbp - SDIGN_SIGNUM]
    mov rax, V_INT(1)
    lea rcx, [rel signal_handlers]
    mov [rcx + rdi*8], rax
.out:
    leave
    ret
END_FUNC signal_default_ignore

;; ============================================================================
;; signal_module_create() -> PyObject*
;; The module: the numbers, the two sentinels, and the seven functions.
;; ============================================================================
SM_DICT  equ 8
SM_ENT   equ 16
SM_NAME  equ 24
SM_S1     equ 40            ; spill slots, by nesting depth
SM_FRAME  equ 48            ; 32 + 8 slots + 8 pad, + 2 pushes = 64, 16-aligned
global signal_module_create
DEF_FUNC signal_module_create, SM_FRAME
    push rbx
    push r12
    call dict_new
    mov r12, rax
    mov [rbp - SM_DICT], rax

    lea rbx, [rel sig_name_table]
.sm_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .sm_consts
    mov rdi, [rbx + 8]
    call sm_add_int_named
    add rbx, 16
    jmp .sm_loop

.sm_consts:
    lea rbx, [rel sig_const_table]
.sm_const_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .sm_funcs
    mov rdi, [rbx + 8]
    call sm_add_int_named
    add rbx, 16
    jmp .sm_const_loop

.sm_funcs:
    MODULE_ADD_FUNC signal_method_signal,   signal_s_signal
    MODULE_ADD_FUNC signal_method_getsignal, signal_s_getsignal
    MODULE_ADD_FUNC signal_set_wakeup_fd, signal_s_set_wakeup_fd
    MODULE_ADD_FUNC signal_method_siginterrupt, signal_s_siginterrupt

    ; Runner checks whether the installed SIGINT handler is this exact
    ; builtin before replacing it with its task cancellation handler.
    lea rdi, [rel signal_s_default_int_handler]
    call str_from_cstr_heap
    mov rbx, rax
    call signal_default_handler_get
    mov rdx, rax
    mov rdi, r12
    mov rsi, rbx
    call dict_set_str
    mov rdi, rbx
    call obj_decref

    MODULE_ADD_FUNC signal_method_raise_signal, signal_s_raise_signal
    MODULE_ADD_FUNC signal_method_alarm,    signal_s_alarm
    MODULE_ADD_FUNC signal_method_pause,    signal_s_pause
    MODULE_ADD_FUNC signal_method_strsignal, signal_s_strsignal
    MODULE_ADD_FUNC signal_method_setitimer, signal_s_setitimer
    MODULE_ADD_FUNC signal_method_getitimer, signal_s_getitimer
    MODULE_ADD_FUNC signal_method_pthread_sigmask, signal_s_pthread_sigmask
    MODULE_ADD_FUNC signal_method_pthread_kill, signal_s_pthread_kill
    MODULE_ADD_FUNC signal_method_sigpending, signal_s_sigpending
    MODULE_ADD_FUNC signal_method_sigwait, signal_s_sigwait
    MODULE_ADD_FUNC signal_method_sigwaitinfo, signal_s_sigwaitinfo
    MODULE_ADD_FUNC signal_method_sigtimedwait, signal_s_sigtimedwait
    MODULE_ADD_FUNC signal_method_pidfd_send_signal, signal_s_pidfd_send_signal

    lea rdi, [rel struct_siginfo_type]
    call structseq_init_type
    lea rdi, [rel signal_s_struct_siginfo]
    call str_from_cstr_heap
    mov rbx, rax
    lea rdx, [rel struct_siginfo_type]
    INCREF rdx
    mov rdi, r12
    mov rsi, rbx
    call dict_set_str
    mov rdi, rbx
    call obj_decref

    lea rdi, [rel signal_s_name]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rbx
    mov rsi, [rbp - SM_DICT]
    call module_new
    mov [rbp - SM_S1], rax
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - SM_S1]
    pop r12
    pop rbx
    leave
    ret
END_FUNC signal_module_create


;; ============================================================================
;; sig_seconds_to_timeval(rdi = a Value in seconds, rsi = where the timeval
;;                        goes) -> rax = 0
;; Fails: -1
;;
;; The whole seconds and the microseconds, as setitimer wants them.  A
;; negative or non-numeric value is CPython's ValueError/TypeError.
;; ============================================================================
STV_PTR   equ 8
STV_ARG   equ 16            ; the argument itself, for the message
STV_FRAME equ 32            ; + 0 pushes = 32
DEF_FUNC_LOCAL sig_seconds_to_timeval, STV_FRAME
    mov [rbp - STV_PTR], rsi
    mov [rbp - STV_ARG], rdi
    push rdi
    push rdi
    extern float_binop_accepts
    call float_binop_accepts
    pop rdi
    pop rdi
    test eax, eax
    jz .stv_type
    extern float_to_f64
    call float_to_f64           ; seconds, as a double

    ; NaN is not a delay; a NEGATIVE one is left to the kernel, which refuses
    ; it with EINVAL -- CPython does the same, and the ItimerError that comes
    ; back is not the ValueError a check here would give.
    ucomisd xmm0, xmm0
    jp .stv_value

    roundsd xmm1, xmm0, 1       ; floor
    subsd xmm0, xmm1
    cvttsd2si rax, xmm1
    mov rcx, [rbp - STV_PTR]
    mov [rcx], rax              ; tv_sec
    mulsd xmm0, [rel sig_1e6]
    cvttsd2si rax, xmm0
    mov [rcx + 8], rax          ; tv_usec
    xor eax, eax
    leave
    ret
.stv_type:
    ; CPython's wording, from the same conversion an index goes through.
    mov rsi, [rbp - STV_ARG]
    CSTRING rdi, `'\x01' object cannot be interpreted as an integer`
    extern set_type_error_with_name
    call set_type_error_with_name
    jmp .stv_fail
.stv_value:
    SET_EXC exc_ValueError_type, "Invalid value NaN (not a number)"
.stv_fail:
    mov rax, -1
    leave
    ret
END_FUNC sig_seconds_to_timeval

;; ============================================================================
;; sig_itimerval_tuple(rdi = a struct itimerval) -> rax = (delay, interval),
;;   both floats, or 0
;;
;; CPython's order is the VALUE first and the interval second, which is the
;; other way round from the struct's own.
;; ============================================================================
SIT_BUF   equ 8
SIT_TUP   equ 16
SIT_FRAME equ 32            ; + 0 pushes = 32
DEF_FUNC_LOCAL sig_itimerval_tuple, SIT_FRAME
    mov [rbp - SIT_BUF], rdi
    mov edi, 2
    extern tuple_new
    call tuple_new
    test rax, rax
    jz .sitt_fail
    mov [rbp - SIT_TUP], rax

    mov rcx, [rbp - SIT_BUF]
    lea rdi, [rcx + 16]         ; it_value
    call sig_timeval_seconds
    mov rcx, [rbp - SIT_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax

    mov rcx, [rbp - SIT_BUF]
    mov rdi, rcx                ; it_interval
    call sig_timeval_seconds
    mov rcx, [rbp - SIT_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax

    mov rax, [rbp - SIT_TUP]
.sitt_fail:
    leave
    ret
END_FUNC sig_itimerval_tuple

;; ============================================================================
;; sig_timeval_seconds(rdi = a struct timeval) -> rax = it, as a float Value
;; ============================================================================
DEF_FUNC_LOCAL sig_timeval_seconds
    cvtsi2sd xmm0, qword [rdi]
    cvtsi2sd xmm1, qword [rdi + 8]
    divsd xmm1, [rel sig_1e6]
    addsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rcx
    leave
    ret
END_FUNC sig_timeval_seconds

;; ============================================================================
;; signal_method_setitimer(args, nargs) -> the timer that was there before,
;;   as (delay, interval)
;;
;; signal.alarm takes whole seconds and nothing else, so a test that wants a
;; sub-second alarm -- which is most of the ones that test signal delivery at
;; all -- had nothing to reach for.
;; Fails: 0
;; ============================================================================
SSI_NEW   equ 32            ; struct itimerval: interval, then value
SSI_OLD   equ 64
SSI_FRAME equ 80            ; + 0 pushes = 80
DEF_FUNC_LOCAL signal_method_setitimer, SSI_FRAME
    cmp rsi, 2
    jl .ssi_argerr
    cmp rsi, 3
    jg .ssi_argerr
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .ssi_thread
    push rsi
    push rdi

    ; it_interval, args[2] when it is there
    xor eax, eax
    mov [rbp - SSI_NEW], rax
    mov [rbp - SSI_NEW + 8], rax
    cmp qword [rsp + 8], 3
    jl .ssi_have_interval
    mov rdi, [rsp]
    mov rdi, [rdi + 16]
    lea rsi, [rbp - SSI_NEW]
    call sig_seconds_to_timeval
    ERR_M1 .ssi_fail
.ssi_have_interval:

    ; it_value, args[1]
    mov rdi, [rsp]
    mov rdi, [rdi + 8]
    lea rsi, [rbp - SSI_NEW + 16]
    call sig_seconds_to_timeval
    ERR_M1 .ssi_fail

    mov rdi, [rsp]
    mov rdi, [rdi]              ; which
    call posix_int_arg
    ERR_M1 .ssi_fail
    mov rdi, rax
    add rsp, 16

    mov eax, SYS_setitimer
    lea rsi, [rbp - SSI_NEW]
    lea rdx, [rbp - SSI_OLD]
    syscall
    test rax, rax
    js .ssi_oserror

    lea rdi, [rbp - SSI_OLD]
    call sig_itimerval_tuple
    leave
    ret

.ssi_oserror:
    neg rax
    mov rdi, rax
    xor esi, esi                ; no filename: set_oserror reads one
    call set_oserror
.ssi_fail:
    RET_NULL    ; leave drops the two parked arguments
    leave
    ret
.ssi_argerr:
    ; CPython's two, which name the bound that was missed and the count.
    cmp rsi, 2
    jge .ssi_too_many
    extern set_type_error_counted
    CSTRING rdi, "setitimer expected at least 2 arguments, got "
    xor edx, edx
    call set_type_error_counted
    jmp .ssi_fail
.ssi_too_many:
    CSTRING rdi, "setitimer expected at most 3 arguments, got "
    xor edx, edx
    call set_type_error_counted
    jmp .ssi_fail
.ssi_thread:
    FAIL exc_ValueError_type, \
        "signal only works in main thread of the main interpreter", .ssi_fail
END_FUNC signal_method_setitimer

;; ============================================================================
;; signal_method_getitimer(args, nargs) -> (delay, interval) for one timer
;; Fails: 0
;; ============================================================================
SGI_CUR   equ 32
SGI_FRAME equ 48            ; + 0 pushes = 48
DEF_FUNC_LOCAL signal_method_getitimer, SGI_FRAME
    cmp rsi, 1
    jne .sgi_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .idx_fail
    mov rdi, rax
    mov eax, SYS_getitimer
    lea rsi, [rbp - SGI_CUR]
    syscall
    test rax, rax
    js .sgi_oserror
    lea rdi, [rbp - SGI_CUR]
    call sig_itimerval_tuple
    leave
    ret
.sgi_oserror:
    neg rax
    mov rdi, rax
    xor esi, esi                ; no filename: set_oserror reads one
    call set_oserror
    jmp .idx_fail
.sgi_argerr:
    CSTRING rdi, "_signal.getitimer() takes exactly one argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.idx_fail:                      ; not an index: the exception is pending
    RET_NULL
    leave
    ret
END_FUNC signal_method_getitimer

;; ============================================================================
;; sm_add_int_named(rdi = the value; rbx = the row) -> void
;; One `name = number` in the module dict, with the dict in r12 and the row's
;; name pointer at [rbx].
;; ============================================================================
SAN_ENT   equ 8
SAN_NAME  equ 16
SAN_FRAME equ 32            ; + 0 pushes = 32
DEF_FUNC_LOCAL sm_add_int_named, SAN_FRAME
    call val_from_i64
    mov [rbp - SAN_ENT], rax
    mov rdi, [rbx]
    call str_from_cstr_heap
    mov [rbp - SAN_NAME], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SAN_ENT]
    call dict_set_str
    mov rdi, [rbp - SAN_NAME]
    call obj_decref
    mov rax, [rbp - SAN_ENT]
    DECREF_V rax, rcx
    leave
    ret
END_FUNC sm_add_int_named

;; ============================================================================
;; sig_iterable_to_sigset(rdi = iterable Value, rsi = sigset_t *out) -> 0 / -1
;; Fails: -1
;;
;; Zeroes the 128-byte sigset_t and sets the bit for every signal number
;; yielded by the iterable.  Validates 1 <= sig < SIG_NSIG.  Global so
;; posixspawn.asm can share it for setsigmask/setsigdef.
;; ============================================================================
SITS_OUT   equ 8
SITS_ITER  equ 16
SITS_FRAME equ 32           ; + 2 pushes = 48, 16-aligned
global sig_iterable_to_sigset
DEF_FUNC sig_iterable_to_sigset, SITS_FRAME
    push rbx
    push r12
    mov [rbp - SITS_OUT], rsi

    ; Zero the 128-byte sigset_t (16 qwords)
    xor eax, eax
    mov ecx, 16
    mov rdx, rsi
.sits_zero:
    mov [rdx], rax
    add rdx, 8
    dec ecx
    jnz .sits_zero

    call get_iterator
    ERR_NULL .sits_fail
    mov [rbp - SITS_ITER], rax
    mov r12, rax

.sits_loop:
    mov rdi, r12
    call call_iternext          ; err: 0 with exc pending handled below
    test rax, rax
    jz .sits_end
    mov rbx, rax                ; owned Value
    mov rdi, rax
    extern obj_as_index_clamped
    call obj_as_index_clamped   ; err: checked via ERR_M1 after decref
    push rax
    push rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    pop rax
    pop rax
    ERR_M1 .sits_fail_iter
    cmp rax, 1
    jl .sits_range
    cmp rax, SIG_NSIG
    jge .sits_range
    cmp rax, 32
    je .sits_reserved
    cmp rax, 33
    je .sits_reserved
    dec rax                     ; 0-based bit index
    mov rcx, [rbp - SITS_OUT]
    bts [rcx], rax
    jmp .sits_loop

.sits_reserved:
    ; glibc keeps these two for itself; CPython warns and leaves them out.
    CSTRING rdi, "invalid signal number 32, please use valid_signals()"
    CSTRING rcx, "invalid signal number 33, please use valid_signals()"
    cmp rax, 33
    cmove rdi, rcx
    extern exc_RuntimeWarning_type
    lea rsi, [rel exc_RuntimeWarning_type]
    extern sys_emit_warning
    call sys_emit_warning
    ERR_M1 .sits_fail_iter
    jmp .sits_loop

.sits_end:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .sits_fail_iter
    mov rdi, r12
    call obj_decref
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.sits_range:
    ; One too big for a C long reads as -1 does there.
    mov rdx, -1
    mov rcx, 0x7FFFFFFFFFFFFFFF
    cmp rax, rcx
    cmove rax, rdx
    not rcx
    cmp rax, rcx
    cmove rax, rdx
    mov rdx, rax
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "signal number %d out of range [1; 64]"
    extern exc_format
    call exc_format
.sits_fail_iter:
    mov rdi, r12
    call obj_decref
.sits_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC sig_iterable_to_sigset

;; ============================================================================
;; sig_sigset_to_set(rdi = sigset_t *in) -> rax = PySetObject* or 0
;; Fails: 0
;; ============================================================================
SSTS_IN    equ 8
SSTS_SET   equ 16
SSTS_FRAME equ 32           ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sig_sigset_to_set, SSTS_FRAME
    push rbx
    push r12
    mov [rbp - SSTS_IN], rdi
    call set_new
    test rax, rax
    jz .ssts_fail
    mov [rbp - SSTS_SET], rax
    mov r12, rax
    mov ebx, 1
.ssts_loop:
    cmp ebx, SIG_NSIG
    jge .ssts_done
    mov rax, [rbp - SSTS_IN]
    lea ecx, [ebx - 1]
    bt [rax], rcx
    jnc .ssts_next
    mov edi, ebx
    call val_from_i64
    push rax
    push rax
    mov rdi, r12
    mov rsi, rax
    call set_add                ; err: -1 checked below after decref
    mov rcx, rax
    pop rdi
    pop rax
    push rcx
    sub rsp, 8
    DECREF_V rdi, rdx
    add rsp, 8
    pop rcx
    cmp rcx, -1
    je .ssts_err
.ssts_next:
    inc ebx
    jmp .ssts_loop
.ssts_done:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.ssts_err:
    mov rdi, r12
    call obj_decref
.ssts_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC sig_sigset_to_set

;; ============================================================================
;; sig_build_siginfo(rdi = siginfo_t *info) -> rax = struct_siginfo or 0
;; Fails: 0
;; ============================================================================
SBI_INFO  equ 8
SBI_OBJ   equ 16
SBI_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sig_build_siginfo, SBI_FRAME
    push rbx
    push r12
    mov [rbp - SBI_INFO], rdi
    lea rdi, [rel struct_siginfo_type]
    call structseq_new
    test rax, rax
    jz .sbi_fail
    mov [rbp - SBI_OBJ], rax
    mov r12, rax
    mov rbx, [rbp - SBI_INFO]

    ; 0: si_signo (int32 at +0)
    movsxd rdi, dword [rbx + 0]
    call val_from_i64
    mov rdi, r12
    xor esi, esi
    mov rdx, rax
    call structseq_set

    ; 1: si_code (int32 at +8)
    movsxd rdi, dword [rbx + 8]
    call val_from_i64
    mov rdi, r12
    mov esi, 1
    mov rdx, rax
    call structseq_set

    ; 2: si_errno (int32 at +4)
    movsxd rdi, dword [rbx + 4]
    call val_from_i64
    mov rdi, r12
    mov esi, 2
    mov rdx, rax
    call structseq_set

    ; 3: si_pid (int32 at +16)
    movsxd rdi, dword [rbx + 16]
    call val_from_i64
    mov rdi, r12
    mov esi, 3
    mov rdx, rax
    call structseq_set

    ; 4: si_uid (uint32 at +20)
    mov edi, dword [rbx + 20]
    call val_from_i64
    mov rdi, r12
    mov esi, 4
    mov rdx, rax
    call structseq_set

    ; 5: si_status (int32 at +24)
    movsxd rdi, dword [rbx + 24]
    call val_from_i64
    mov rdi, r12
    mov esi, 5
    mov rdx, rax
    call structseq_set

    ; 6: si_band (int64 at +16)
    mov rdi, [rbx + 16]
    call val_from_i64
    mov rdi, r12
    mov esi, 6
    mov rdx, rax
    call structseq_set

    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.sbi_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC sig_build_siginfo

;; ============================================================================
;; sig_seconds_to_timespec(rdi = Value seconds, rsi = struct timespec *out)
;;   -> 0 / -1 (raises ValueError on negative/NaN, TypeError on non-number)
;; Fails: -1
;; ============================================================================
STS_OUT   equ 8
STS_ARG   equ 16
STS_FRAME equ 32            ; + 0 pushes = 32
DEF_FUNC_LOCAL sig_seconds_to_timespec, STS_FRAME
    mov [rbp - STS_OUT], rsi
    mov [rbp - STS_ARG], rdi
    push rdi
    push rdi
    call float_binop_accepts
    pop rdi
    pop rdi
    test eax, eax
    jz .stts_type
    call float_to_f64
    ucomisd xmm0, xmm0
    jp .stts_nan
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jb .stts_neg
    roundsd xmm1, xmm0, 1       ; floor
    subsd xmm0, xmm1
    cvttsd2si rax, xmm1
    mov rcx, [rbp - STS_OUT]
    mov [rcx], rax              ; tv_sec
    mulsd xmm0, [rel sig_1e9]
    cvttsd2si rax, xmm0
    cmp rax, 1000000000
    jl .stts_ns_ok
    inc qword [rcx]
    sub rax, 1000000000
.stts_ns_ok:
    mov [rcx + 8], rax          ; tv_nsec
    xor eax, eax
    leave
    ret
.stts_type:
    mov rsi, [rbp - STS_ARG]
    CSTRING rdi, `'\x01' object cannot be interpreted as an integer`
    call set_type_error_with_name
    jmp .stts_fail
.stts_nan:
    SET_EXC exc_ValueError_type, "Invalid value NaN (not a number)"
    jmp .stts_fail
.stts_neg:
    SET_EXC exc_ValueError_type, "timeout must be non-negative"
.stts_fail:
    mov rax, -1
    leave
    ret
END_FUNC sig_seconds_to_timespec

;; ============================================================================
;; signal_method_pthread_sigmask(args, nargs) -> set of old blocked signals
;; Fails: 0
;; ============================================================================
PSM_HOW   equ 8
PSM_NEW   equ 144           ; 128 bytes at [rbp-144..-16]
PSM_OLD   equ 272           ; 128 bytes at [rbp-272..-144]
PSM_FRAME equ 288           ; + 2 pushes = 304, 16-aligned
DEF_FUNC_LOCAL signal_method_pthread_sigmask, PSM_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .psm_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .psm_fail
    mov [rbp - PSM_HOW], rax
    mov rdi, [rbx + ARG1]
    lea rsi, [rbp - PSM_NEW]
    call sig_iterable_to_sigset
    ERR_M1 .psm_fail

    mov edi, [rbp - PSM_HOW]
    lea rsi, [rbp - PSM_NEW]
    lea rdx, [rbp - PSM_OLD]
    call pthread_sigmask
    test eax, eax
    jnz .psm_oserr

    ; Unblocking signals may have delivered pending Python handlers
    call signal_run_pending     ; err: pending exc checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .psm_fail

    lea rdi, [rbp - PSM_OLD]
    call sig_sigset_to_set      ; err: 0 returned directly to caller
    pop r12
    pop rbx
    leave
    ret
.psm_oserr:
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .psm_fail
.psm_argerr:
    CSTRING rdi, "pthread_sigmask() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.psm_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC signal_method_pthread_sigmask

;; ============================================================================
;; signal_method_pthread_kill(args, nargs) -> None
;; Fails: 0
;; ============================================================================
PK_TID   equ 8
PK_FRAME equ 16             ; + 2 pushes = 32
DEF_FUNC_LOCAL signal_method_pthread_kill, PK_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .pk_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call obj_as_index
    ERR_M1 .pk_fail
    mov [rbp - PK_TID], rax
    mov rdi, [rbx + ARG1]
    call posix_int_arg
    ERR_M1 .pk_fail
    mov r12, rax
    CSTRING rdi, "signal.pthread_kill"
    mov esi, AUDIT_D2(AUDIT_T_INT, AUDIT_T_INT)
    mov rdx, [rbp - PK_TID]
    movsxd rcx, r12d
    call audit_emit_typed
    ERR_M1 .pk_fail
    mov rdi, [rbp - PK_TID]
    mov esi, r12d
    call pthread_kill
    test eax, eax
    jnz .pk_oserr

    call signal_run_pending     ; err: pending exc checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pk_fail

    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pk_oserr:
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .pk_fail
.pk_argerr:
    CSTRING rdi, "pthread_kill() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.pk_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC signal_method_pthread_kill

;; ============================================================================
;; signal_method_sigpending(args, nargs) -> set of pending signals
;; Fails: 0
;; ============================================================================
SP_SET   equ 128
SP_FRAME equ 144            ; + 0 pushes = 144
DEF_FUNC_LOCAL signal_method_sigpending, SP_FRAME
    test rsi, rsi
    jnz .sp_argerr
    lea rdi, [rbp - SP_SET]
    call sigpending
    test eax, eax
    js .sp_oserr
    lea rdi, [rbp - SP_SET]
    call sig_sigset_to_set      ; err: 0 returned directly to caller
    leave
    ret
.sp_oserr:
    call __errno_location
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    RET_NULL
    leave
    ret
.sp_argerr:
    CSTRING rdi, "sigpending() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    leave
    ret
END_FUNC signal_method_sigpending

;; ============================================================================
;; signal_method_sigwait(args, nargs) -> signal number (int)
;; Fails: 0
;; ============================================================================
SW_SIG   equ 8
SW_SET   equ 144            ; 128 bytes
SW_FRAME equ 160            ; + 2 pushes = 176, 16-aligned
DEF_FUNC_LOCAL signal_method_sigwait, SW_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .sw_argerr
    mov rdi, [rdi]
    lea rsi, [rbp - SW_SET]
    call sig_iterable_to_sigset
    ERR_M1 .sw_fail

    ALLOW_THREADS_BEGIN
    lea rdi, [rbp - SW_SET]
    lea rsi, [rbp - SW_SIG]
    call sigwait
    mov ebx, eax
    ALLOW_THREADS_END

    test ebx, ebx
    jnz .sw_oserr
    movsxd rdi, dword [rbp - SW_SIG]
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.sw_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .sw_fail
.sw_argerr:
    CSTRING rdi, "sigwait() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.sw_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC signal_method_sigwait

;; ============================================================================
;; signal_method_sigwaitinfo(args, nargs) -> struct_siginfo
;; Fails: 0
;; ============================================================================
SWI_SET   equ 128
SWI_INFO  equ 256
SWI_FRAME equ 272           ; + 2 pushes = 288, 16-aligned
DEF_FUNC_LOCAL signal_method_sigwaitinfo, SWI_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .swi_argerr
    mov rdi, [rdi]
    lea rsi, [rbp - SWI_SET]
    call sig_iterable_to_sigset
    ERR_M1 .swi_fail

.swi_retry:
    ALLOW_THREADS_BEGIN
    lea rdi, [rbp - SWI_SET]
    lea rsi, [rbp - SWI_INFO]
    call sigwaitinfo
    mov r12d, eax
    xor ebx, ebx
    test eax, eax
    jns .swi_no_err
    call __errno_location
    mov ebx, [rax]
.swi_no_err:
    ALLOW_THREADS_END

    test r12d, r12d
    jns .swi_ok
    cmp ebx, EINTR
    jne .swi_oserr
    call signal_run_pending     ; err: pending exc checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .swi_fail
    jmp .swi_retry

.swi_ok:
    lea rdi, [rbp - SWI_INFO]
    call sig_build_siginfo      ; err: 0 returned directly to caller
    pop r12
    pop rbx
    leave
    ret
.swi_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .swi_fail
.swi_argerr:
    CSTRING rdi, "sigwaitinfo() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.swi_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC signal_method_sigwaitinfo

;; ============================================================================
;; signal_method_sigtimedwait(args, nargs) -> struct_siginfo or None
;; Fails: 0
;; ============================================================================
STW_SET   equ 128
STW_INFO  equ 256
STW_TS    equ 272           ; struct timespec (16 bytes)
STW_DEAD  equ 288           ; deadline timespec (16 bytes)
STW_NOW   equ 304           ; current timespec (16 bytes)
STW_FRAME equ 320           ; + 2 pushes = 336, 16-aligned
DEF_FUNC_LOCAL signal_method_sigtimedwait, STW_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .stw_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    lea rsi, [rbp - STW_SET]
    call sig_iterable_to_sigset
    ERR_M1 .stw_fail
    mov rdi, [rbx + ARG1]
    lea rsi, [rbp - STW_TS]
    call sig_seconds_to_timespec
    ERR_M1 .stw_fail

    ; Compute monotonic deadline = now + timeout
    mov edi, SIG_CLOCK_MONOTONIC
    lea rsi, [rbp - STW_DEAD]
    call clock_gettime
    mov rax, [rbp - STW_DEAD]
    add rax, [rbp - STW_TS]
    mov rcx, [rbp - STW_DEAD + 8]
    add rcx, [rbp - STW_TS + 8]
    cmp rcx, 1000000000
    jl .stw_dead_ok
    inc rax
    sub rcx, 1000000000
.stw_dead_ok:
    mov [rbp - STW_DEAD], rax
    mov [rbp - STW_DEAD + 8], rcx

.stw_retry:
    ALLOW_THREADS_BEGIN
    lea rdi, [rbp - STW_SET]
    lea rsi, [rbp - STW_INFO]
    lea rdx, [rbp - STW_TS]
    call sigtimedwait
    mov r12d, eax
    xor ebx, ebx
    test eax, eax
    jns .stw_no_err
    call __errno_location
    mov ebx, [rax]
.stw_no_err:
    ALLOW_THREADS_END

    test r12d, r12d
    jns .stw_ok
    cmp ebx, EAGAIN
    je .stw_none
    cmp ebx, EINTR
    jne .stw_oserr
    call signal_run_pending     ; err: pending exc checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .stw_fail

    ; Recompute remaining timeout = deadline - now
    mov edi, SIG_CLOCK_MONOTONIC
    lea rsi, [rbp - STW_NOW]
    call clock_gettime
    mov rax, [rbp - STW_DEAD]
    sub rax, [rbp - STW_NOW]
    mov rcx, [rbp - STW_DEAD + 8]
    sub rcx, [rbp - STW_NOW + 8]
    jns .stw_rem_ns_ok
    dec rax
    add rcx, 1000000000
.stw_rem_ns_ok:
    test rax, rax
    js .stw_none
    mov [rbp - STW_TS], rax
    mov [rbp - STW_TS + 8], rcx
    jmp .stw_retry

.stw_ok:
    lea rdi, [rbp - STW_INFO]
    call sig_build_siginfo      ; err: 0 returned directly to caller
    pop r12
    pop rbx
    leave
    ret
.stw_none:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.stw_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .stw_fail
.stw_argerr:
    CSTRING rdi, "sigtimedwait() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.stw_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC signal_method_sigtimedwait

;; ============================================================================
;; signal_method_pidfd_send_signal(args, nargs) -> None
;; pidfd_send_signal(pidfd, sig, siginfo=None, flags=0)
;; Fails: 0
;; ============================================================================
PFS_PIDFD equ 8
PFS_SIG   equ 16
PFS_FLAGS equ 24
PFS_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL signal_method_pidfd_send_signal, PFS_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jl .pfs_argerr
    cmp rsi, 4
    jg .pfs_argerr
    mov rbx, rdi
    mov r12, rsi
    mov qword [rbp - PFS_FLAGS], 0

    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pfs_fail
    mov [rbp - PFS_PIDFD], rax

    mov rdi, [rbx + ARG1]
    call posix_int_arg
    ERR_M1 .pfs_fail
    mov [rbp - PFS_SIG], rax

    cmp r12, 3
    jl .pfs_do
    mov rax, [rbx + ARG2]
    LOAD_NONE rcx
    cmp rax, rcx
    jne .pfs_bad_info
    cmp r12, 4
    jl .pfs_do
    mov rdi, [rbx + ARG3]
    call posix_int_arg
    ERR_M1 .pfs_fail
    mov [rbp - PFS_FLAGS], rax

.pfs_do:
    mov eax, SYS_pidfd_send_signal
    mov rdi, [rbp - PFS_PIDFD]
    mov rsi, [rbp - PFS_SIG]
    xor edx, edx                ; siginfo = NULL
    mov r10, [rbp - PFS_FLAGS]
    syscall
    test rax, rax
    js .pfs_oserr
    call signal_run_pending     ; err: pending exc checked below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pfs_fail
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pfs_bad_info:
    SET_EXC exc_TypeError_type, "siginfo must be None"
    jmp .pfs_fail
.pfs_oserr:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .pfs_fail
.pfs_argerr:
    CSTRING rdi, "pidfd_send_signal expected 2 to 4 arguments, got "
    xor edx, edx
    call set_type_error_counted
.pfs_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC signal_method_pidfd_send_signal

section .rodata
align 8
siginfo_f0: db "si_signo", 0
siginfo_f1: db "si_code", 0
siginfo_f2: db "si_errno", 0
siginfo_f3: db "si_pid", 0
siginfo_f4: db "si_uid", 0
siginfo_f5: db "si_status", 0
siginfo_f6: db "si_band", 0
section .data
align 8
siginfo_fields:
    dq siginfo_f0, 0
    dq siginfo_f1, 1
    dq siginfo_f2, 2
    dq siginfo_f3, 3
    dq siginfo_f4, 4
    dq siginfo_f5, 5
    dq siginfo_f6, 6
    dq 0, 0
siginfo_desc:
    dq 7                        ; n_sequence
    dq 7                        ; n_fields
    dq siginfo_fields
section .rodata
siginfo_type_name: db "signal.struct_siginfo", 0

section .data
align 8
global struct_siginfo_type
struct_siginfo_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq siginfo_type_name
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
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq siginfo_desc             ; STRUCTSEQ_DESC

section .rodata
signal_s_name:      db "_signalcore", 0
signal_s_signal:    db "signal", 0
signal_s_getsignal: db "getsignal", 0
signal_s_set_wakeup_fd: db "set_wakeup_fd", 0
signal_s_siginterrupt: db "siginterrupt", 0
signal_s_default_int_handler: db "default_int_handler", 0
signal_s_raise_signal: db "raise_signal", 0
signal_s_alarm:     db "alarm", 0
signal_s_pause:     db "pause", 0
signal_s_strsignal: db "strsignal", 0
signal_s_setitimer: db "setitimer", 0
signal_s_getitimer: db "getitimer", 0
signal_s_pthread_sigmask: db "pthread_sigmask", 0
signal_s_pthread_kill: db "pthread_kill", 0
signal_s_sigpending: db "sigpending", 0
signal_s_sigwait:   db "sigwait", 0
signal_s_sigwaitinfo: db "sigwaitinfo", 0
signal_s_sigtimedwait: db "sigtimedwait", 0
signal_s_pidfd_send_signal: db "pidfd_send_signal", 0
signal_s_struct_siginfo: db "struct_siginfo", 0

align 8
sig_1e6: dq 1000000.0
sig_1e9: dq 1000000000.0

sig_c_SIG_DFL: db "SIG_DFL", 0
sig_c_SIG_IGN: db "SIG_IGN", 0
sig_c_NSIG:    db "NSIG", 0
sig_c_ITIMER_REAL: db "ITIMER_REAL", 0
sig_c_ITIMER_VIRTUAL: db "ITIMER_VIRTUAL", 0
sig_c_ITIMER_PROF: db "ITIMER_PROF", 0
sig_c_SIG_BLOCK: db "SIG_BLOCK", 0
sig_c_SIG_UNBLOCK: db "SIG_UNBLOCK", 0
sig_c_SIG_SETMASK: db "SIG_SETMASK", 0
sig_c_SIGRTMIN: db "SIGRTMIN", 0
sig_c_SIGRTMAX: db "SIGRTMAX", 0

align 8
sig_const_table:
    dq sig_c_SIG_DFL, 0
    dq sig_c_SIG_IGN, 1
    dq sig_c_NSIG, SIG_NSIG
    dq sig_c_ITIMER_REAL, 0
    dq sig_c_ITIMER_VIRTUAL, 1
    dq sig_c_ITIMER_PROF, 2
    dq sig_c_SIG_BLOCK, SIG_BLOCK
    dq sig_c_SIG_UNBLOCK, SIG_UNBLOCK
    dq sig_c_SIG_SETMASK, SIG_SETMASK
    dq sig_c_SIGRTMIN, SIG_RTMIN
    dq sig_c_SIGRTMAX, SIG_RTMAX
    dq 0, 0

; 34 signal names
sig_n_SIGHUP: db "SIGHUP", 0
sig_n_SIGINT: db "SIGINT", 0
sig_n_SIGQUIT: db "SIGQUIT", 0
sig_n_SIGILL: db "SIGILL", 0
sig_n_SIGTRAP: db "SIGTRAP", 0
sig_n_SIGABRT: db "SIGABRT", 0
sig_n_SIGIOT: db "SIGIOT", 0
sig_n_SIGBUS: db "SIGBUS", 0
sig_n_SIGFPE: db "SIGFPE", 0
sig_n_SIGKILL: db "SIGKILL", 0
sig_n_SIGUSR1: db "SIGUSR1", 0
sig_n_SIGSEGV: db "SIGSEGV", 0
sig_n_SIGUSR2: db "SIGUSR2", 0
sig_n_SIGPIPE: db "SIGPIPE", 0
sig_n_SIGALRM: db "SIGALRM", 0
sig_n_SIGTERM: db "SIGTERM", 0
sig_n_SIGSTKFLT: db "SIGSTKFLT", 0
sig_n_SIGCHLD: db "SIGCHLD", 0
sig_n_SIGCLD: db "SIGCLD", 0
sig_n_SIGCONT: db "SIGCONT", 0
sig_n_SIGSTOP: db "SIGSTOP", 0
sig_n_SIGTSTP: db "SIGTSTP", 0
sig_n_SIGTTIN: db "SIGTTIN", 0
sig_n_SIGTTOU: db "SIGTTOU", 0
sig_n_SIGURG: db "SIGURG", 0
sig_n_SIGXCPU: db "SIGXCPU", 0
sig_n_SIGXFSZ: db "SIGXFSZ", 0
sig_n_SIGVTALRM: db "SIGVTALRM", 0
sig_n_SIGPROF: db "SIGPROF", 0
sig_n_SIGWINCH: db "SIGWINCH", 0
sig_n_SIGIO: db "SIGIO", 0
sig_n_SIGPOLL: db "SIGPOLL", 0
sig_n_SIGPWR: db "SIGPWR", 0
sig_n_SIGSYS: db "SIGSYS", 0

align 8
sig_name_table:
    dq sig_n_SIGHUP, 1
    dq sig_n_SIGINT, 2
    dq sig_n_SIGQUIT, 3
    dq sig_n_SIGILL, 4
    dq sig_n_SIGTRAP, 5
    dq sig_n_SIGABRT, 6
    dq sig_n_SIGIOT, 6
    dq sig_n_SIGBUS, 7
    dq sig_n_SIGFPE, 8
    dq sig_n_SIGKILL, 9
    dq sig_n_SIGUSR1, 10
    dq sig_n_SIGSEGV, 11
    dq sig_n_SIGUSR2, 12
    dq sig_n_SIGPIPE, 13
    dq sig_n_SIGALRM, 14
    dq sig_n_SIGTERM, 15
    dq sig_n_SIGSTKFLT, 16
    dq sig_n_SIGCHLD, 17
    dq sig_n_SIGCLD, 17
    dq sig_n_SIGCONT, 18
    dq sig_n_SIGSTOP, 19
    dq sig_n_SIGTSTP, 20
    dq sig_n_SIGTTIN, 21
    dq sig_n_SIGTTOU, 22
    dq sig_n_SIGURG, 23
    dq sig_n_SIGXCPU, 24
    dq sig_n_SIGXFSZ, 25
    dq sig_n_SIGVTALRM, 26
    dq sig_n_SIGPROF, 27
    dq sig_n_SIGWINCH, 28
    dq sig_n_SIGIO, 29
    dq sig_n_SIGPOLL, 29
    dq sig_n_SIGPWR, 30
    dq sig_n_SIGSYS, 31
    dq 0, 0

