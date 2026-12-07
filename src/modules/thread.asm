; thread.asm - the `_threadcore` module: OS threads and the lock they wait on.
;
; The split src/modules/zlib.asm sets out.  What has to be machine work lives
; here -- pthread_create and the entry point a new thread starts at, a
; ThreadState for it, and a lock that gives the GIL up while it waits -- and
; everything a Python program sees is lib/_thread.py: the lock CLASS, the
; argument checking, the excepthook, the sentinels Thread.join waits on.
; Every function here takes fixed positional arguments.
;
; A thread is a pthread, not a raw clone: glibc's malloc arenas, errno,
; OpenSSL's error queue and libffi all live in the thread descriptor glibc
; keeps on fs.  The interpreter's own per-thread state is the ThreadState on
; gs (src/include/threadstate.inc), allocated here and installed as the first
; thing the new thread does -- a clone inherits its creator's gs base, so
; until then it is looking at someone else's.
;
; The new thread ALWAYS runs a Python function at the bottom of its stack:
; `_thread._bootstrap(function, args, kwargs)`.  That is not for tidiness.
; A raise with no interpreter frame beneath it is fatal_error -- the unwinder
; has nowhere to land -- and a builtin called directly would raise exactly
; there.  With a Python frame underneath, an exception reaches eval_return
; and the call comes back here with NULL, which is the property
; src/modules/pyexpat_cb.asm records and rests on.
;
; A lock is a POSIX semaphore, as CPython's is on Linux, addressed by a
; handle that is its address.  The fast path is sem_trywait under the GIL;
; the slow path gives the GIL up, waits, and takes it back.  A signal
; interrupts the wait only on the main thread -- every other thread is
; created with all signals blocked -- and the handler runs between retries.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"
%include "syscall.inc"
%include "errno.inc"


extern bool_true
extern bool_false
extern ap_malloc
extern ap_free
extern dict_new
extern module_new
extern obj_decref
extern obj_incref
extern obj_call_n
extern str_from_cstr_heap
extern str_concat
extern str_type
extern type_type
extern builtin_func_new
extern obj_as_index
extern set_exception
extern exc_new
extern exc_install
extern exc_RuntimeError_type
extern exc_TypeError_type
extern interp_finalizing
extern rt_finalizing
extern add_method_to_dict_checked
extern type_stamp_methods
extern write
extern _exit
extern tstate_install
extern tstate_unlink
extern rt_attach
extern rt_fork_gen
extern rt_fork_reinit_lock
extern rt_mutex_lock
extern rt_mutex_unlock
extern signal_run_pending
extern signal_mark_pending
extern systrace_install
extern sysprofile_install

extern pthread_create
extern pthread_self
extern pthread_setspecific
extern rt_tstate_key
extern pthread_attr_init
extern pthread_attr_destroy
extern pthread_attr_setdetachstate
extern pthread_attr_setstacksize
extern pthread_sigmask
extern sigfillset
extern aligned_alloc
extern free
extern sem_init
extern sem_destroy
extern sem_trywait
extern sem_wait
extern sem_clockwait
extern sem_post
extern sem_getvalue
extern clock_gettime
extern confstr
extern rt_switch_interval_ns
extern __errno_location

PTHREAD_CREATE_DETACHED equ 1
SIG_SETMASK             equ 2
CLOCK_MONOTONIC         equ 1
NS_PER_SEC              equ 1000000000
SEM_SIZE                equ 32          ; sizeof(sem_t) on x86-64 glibc
LOCK_ALLOC_SIZE         equ SEM_SIZE + 8 ; sem_t + 32-bit release guard futex
TSTATE_ALLOC            equ (ThreadState_size + 63) & ~63

; What start() hands the new thread.
struc ThreadStart
    .tstate:    resq 1      ; its ThreadState, zeroed
    .bootstrap: resq 1      ; _thread._bootstrap
    .argv:      resq 3      ; function, args, kwargs: the bootstrap's arguments
endstruc

; Non-reentrant owner-tracked context-manager lock for buffered I/O.
; Acquire+owner store and owner clear+release execute atomically in native
; code so no Python signal handler can run between them or inside __enter__.
struc PyOwnedLockObject
    OB_HEAD
    .sem:           resb 32 ; +24
    .guard:         resd 1  ; +56
    .pad:           resd 1  ; +60
    .owner:         resq 1  ; +64
    .label:         resq 1  ; +72
    .fork_gen:      resq 1  ; +80
endstruc

; Fork-safe internal context-manager lock for lib/ C-extension stand-ins
; (collections.deque, _thread._local, itertools.tee, _bz2). Automatically
; reinitializes after os.fork() so a thread parked at a safepoint inside a
; stand-in method never deadlocks a forked child.
struc PyInternalLockObject
    OB_HEAD
    .sem:           resb 32 ; +24
    .guard:         resd 1  ; +56
    .pad:           resd 1  ; +60
    .fork_gen:      resq 1  ; +64
endstruc

section .data
align 8
tc_running:    dq 0         ; threads started here and not yet finished
tc_stack_size: dq 0         ; bytes, or 0 for the platform's default

section .text

;; ============================================================================
;; tc_int_arg(rdi = args, rsi = index) -> rax = that argument as an int64
;;
;; TypeError for anything that is not an integer.
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL tc_int_arg
    mov rdi, [rdi + rsi*8]
    call obj_as_index           ; err: its -1 and its exception are ours
    leave
    ret
END_FUNC tc_int_arg

;; ============================================================================
;; thread_entry(rdi = ThreadStart*) -> rax = NULL
;;
;; Where a new pthread begins.  Called by glibc, so the SysV ABI holds and
;; nothing about the interpreter's registers can be assumed.  gs is installed
;; before anything else: every later line reads through it.
;; ============================================================================
TE_VAL   equ 8                  ; sem_getvalue output for sentinel release
TE_FRAME equ 24                 ; + 5 pushes = 64, 16-aligned
DEF_FUNC_LOCAL thread_entry, TE_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi

    mov rdi, [rbx + ThreadStart.tstate]
    call tstate_install
    extern faulthandler_install_altstack
    call faulthandler_install_altstack
    mov edi, [rel rt_tstate_key]
    mov rsi, [gs:ThreadState.ts_self]
    call pthread_setspecific
    extern rt_tid_alloc
    call rt_tid_alloc
    mov [gs:ThreadState.ts_tid], eax
    mov dword [gs:ThreadState.ts_state], TS_STATE_DETACHED
    mov rdi, [gs:ThreadState.ts_self]
    extern brc_register_thread
    call brc_register_thread
    call pthread_self
    mov [gs:ThreadState.ts_ident], rax
    mov eax, SYS_gettid
    syscall
    mov [gs:ThreadState.ts_native_id], rax

    ; Link while DETACHED, then attach via rt_attach (waits out any active STW
    ; or parks permanently if shutdown already began).
    extern tstate_link_started
    call tstate_link_started
    call rt_attach
    lock inc qword [rel tc_running]

    mov rdi, [rbx + ThreadStart.bootstrap]
    lea rsi, [rbx + ThreadStart.argv]
    mov edx, 3
    call obj_call_n
    ERR_NULL .te_raised
    DECREF_V rax, rcx
    jmp .te_finished
.te_raised:
    ; The bootstrap lets nothing out.  If something got past it anyway there
    ; is nobody to hand it to; it must not stay set on a dying thread.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .te_finished
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.te_finished:
    ; The references start() took.
    mov rdi, [rbx + ThreadStart.bootstrap]
    DECREF_V rdi, rcx
    mov rdi, [rbx + ThreadStart.argv]
    DECREF_V rdi, rcx
    mov rdi, [rbx + ThreadStart.argv + 8]
    DECREF_V rdi, rcx
    mov rdi, [rbx + ThreadStart.argv + 16]
    DECREF_V rdi, rcx
    mov rdi, rbx
    call ap_free

    ; Release Python state while the thread still owns the GIL.
    extern native_asyncio_clear_running_loop
    call native_asyncio_clear_running_loop
    extern sre_cpcache_clear_thread
    call sre_cpcache_clear_thread
    mov rdi, [gs:ThreadState.ts_import_ns_portions]
    test rdi, rdi
    jz .te_no_ns_portions
    mov qword [gs:ThreadState.ts_import_ns_portions], 0
    call obj_decref
.te_no_ns_portions:
    xor r13d, r13d                      ; saved sentinels list (or 0)
    mov r12, [gs:ThreadState.ts_dict]
    test r12, r12
    jz .te_no_dict
    mov qword [gs:ThreadState.ts_dict], 0
    ; Pop "sentinels" BEFORE dropping ts_dict so _thread._local values are
    ; destroyed before t.join() wakes, while sentinels stay alive until below.
    lea rdi, [rel tc_n_sentinels]
    call str_from_cstr_heap
    mov r14, rax
    mov rdi, r12
    mov rsi, r14
    extern dict_pop_key
    call dict_pop_key
    test rdx, rdx
    js .te_no_sentinels
    mov r13, rax
.te_no_sentinels:
    mov rdi, r14
    call obj_decref
    mov rdi, r12
    call obj_decref
.te_no_dict:
    ; Flush deferred QSBR retirements and BRC queue BEFORE releasing join
    ; sentinels so __del__ finalizers run with a live datastack and complete
    ; before t.join() returns in the caller.
    extern ic_qsbr_flush
    call ic_qsbr_flush
    mov rdi, [gs:ThreadState.ts_self]
    extern brc_drain_thread
    call brc_drain_thread
    ; Release all sentinel locks now that function/args/kwargs, frame, and
    ; thread-local state have all been released (CPython _PyThreadState_Clear).
    test r13, r13
    jz .te_sentinels_done
    V_TEST_PTR r13, rax
    ja .te_sentinels_drop
    extern list_type
    lea rax, [rel list_type]
    cmp [r13 + PyObject.ob_type], rax
    jne .te_sentinels_drop
    xor r14d, r14d
.te_sent_loop:
    cmp r14, [r13 + PyListObject.ob_size]
    jae .te_sentinels_drop
    mov rax, [r13 + PyListObject.ob_item]
    mov r15, [rax + r14*8]              ; (sentinel_lock, handle) tuple
    inc r14
    V_TEST_PTR r15, rax
    ja .te_sent_loop
    extern tuple_type
    lea rax, [rel tuple_type]
    cmp [r15 + PyObject.ob_type], rax
    jne .te_sent_loop
    cmp qword [r15 + PyTupleObject.ob_size], 2
    jne .te_sent_loop
    mov rax, [r15 + PyTupleObject.ob_item]
    mov rdi, [rax + 8]                  ; handle Value
    extern int_to_i64
    call int_to_i64
    cmp qword [gs:ThreadState.current_exception], 0
    jne .te_sent_clear_exc
    test rax, rax
    jz .te_sent_loop
    mov r15, rax                        ; sem_t* handle
    lea rdi, [r15 + SEM_SIZE]
    call rt_mutex_lock
    mov rdi, r15
    lea rsi, [rbp - TE_VAL]
    call sem_getvalue
    cmp dword [rbp - TE_VAL], 0
    jg .te_sent_unlock
    mov rdi, r15
    call sem_post
.te_sent_unlock:
    lea rdi, [r15 + SEM_SIZE]
    call rt_mutex_unlock
    jmp .te_sent_loop
.te_sent_clear_exc:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .te_sent_loop
.te_sentinels_drop:
    mov rdi, r13
    DECREF_V rdi, rcx
.te_sentinels_done:
    mov rdi, [gs:ThreadState.frame_datastack_base]
    test rdi, rdi
    jz .te_no_stack
    mov qword [gs:ThreadState.frame_datastack_base], 0
    mov qword [gs:ThreadState.frame_datastack_top], 0
    mov qword [gs:ThreadState.frame_datastack_end], 0
    call ap_free
.te_no_stack:
    mov rdi, [gs:ThreadState.repr_stack]
    test rdi, rdi
    jz .te_no_repr
    call ap_free
.te_no_repr:
    ; Its trace and profile functions go back, and with the last tracing
    ; thread the dispatch table goes back to the plain one.
    mov rdi, [gs:ThreadState.ts_self]
    xor esi, esi
    call systrace_install
    mov rdi, [gs:ThreadState.ts_self]
    xor esi, esi
    call sysprofile_install
    call ic_qsbr_flush
    mov rdi, [gs:ThreadState.ts_self]
    call brc_drain_thread
    mov rdi, [gs:ThreadState.ts_self]
    extern brc_unregister_thread
    call brc_unregister_thread
    mov rdi, [gs:ThreadState.ts_self]
    call brc_drain_thread
    extern sharded_rc_thread_exit
    call sharded_rc_thread_exit
    extern alloc_thread_flush
    call alloc_thread_flush
    mov r12, [gs:ThreadState.ts_self]
    ; tstate_unlink atomically detaches (notifying STW if waiting) and unlinks.
    call tstate_unlink
    mov edi, [r12 + ThreadState.ts_tid]
    extern rt_tid_free
    call rt_tid_free
    lock dec qword [rel tc_running]

    ; Past this line the thread is detached/unlinked and touches no Python state.
    mov rdi, [r12 + ThreadState.trash_buf]
    test rdi, rdi
    jz .te_no_trash_buf
    call free
.te_no_trash_buf:
    mov rdi, [r12 + ThreadState.ssl_pw_buf]
    test rdi, rdi
    jz .te_no_ssl_pw
    call free
.te_no_ssl_pw:
    mov rdi, [r12 + ThreadState.ts_path_scratch]
    test rdi, rdi
    jz .te_no_path_scratch
    call free
.te_no_path_scratch:
    mov rdi, [r12 + ThreadState.ts_err_dyn]
    test rdi, rdi
    jz .te_no_err_dyn
    call free
.te_no_err_dyn:
    mov rdi, [r12 + ThreadState.ts_qsbr_buf]
    test rdi, rdi
    jz .te_no_qsbr
    call free
.te_no_qsbr:
    mov rdi, [r12 + ThreadState.ts_marshal]
    test rdi, rdi
    jz .te_no_marshal
    call free
.te_no_marshal:
    mov rdi, [r12 + ThreadState.ts_eventloop]
    test rdi, rdi
    jz .te_no_eventloop
    call free
.te_no_eventloop:
    mov rdi, r12
    extern faulthandler_free_altstack
    call faulthandler_free_altstack
    mov rdi, r12
    call free

    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC thread_entry

;; ============================================================================
;; _threadcore.start(bootstrap, function, args, kwargs) -> the thread's ident
;; Fails: 0
;;
;; Start a pthread that calls bootstrap(function, args, kwargs).  The thread
;; is detached -- nothing joins it at the pthread level; Thread.join waits on
;; a lock the bootstrap releases -- and is created with every signal blocked,
;; so the kernel delivers signals to the main thread, where handlers run.
;; ============================================================================
TS_TID    equ 8                 ; pthread_t
TS_ATTR   equ 72                ; pthread_attr_t, 56 bytes, in 64
TS_NEWSET equ 200               ; sigset_t, 128 bytes: everything
TS_OLDSET equ 328               ; sigset_t: the mask to put back
TS_RC     equ 336               ; what pthread_create answered
TS_FRAME  equ 336               ; + 2 pushes = 352, 16-aligned
DEF_FUNC_LOCAL tc_start, TS_FRAME
    push rbx
    push r12
    mov r12, rdi                ; args
    cmp qword [rel interp_finalizing], 0
    jne .ts_finalizing
    cmp qword [rel rt_finalizing], 0
    jne .ts_finalizing

    mov edi, ThreadStart_size
    call ap_malloc
    mov rbx, rax
    mov rax, [r12]
    INCREF_V rax, rcx
    mov [rbx + ThreadStart.bootstrap], rax
    mov rax, [r12 + 8]
    INCREF_V rax, rcx
    mov [rbx + ThreadStart.argv], rax
    mov rax, [r12 + 16]
    INCREF_V rax, rcx
    mov [rbx + ThreadStart.argv + 8], rax
    mov rax, [r12 + 24]
    INCREF_V rax, rcx
    mov [rbx + ThreadStart.argv + 16], rax

    ; The ThreadState: zeroed, and line-aligned as main_tstate is.
    mov edi, 64
    mov esi, TSTATE_ALLOC
    call aligned_alloc
    mov [rbx + ThreadStart.tstate], rax
    test rax, rax
    jz .ts_failed
    mov rdi, rax
    mov ecx, TSTATE_ALLOC / 8
    xor eax, eax
    rep stosq

    ; Enable free-threaded synchronization BEFORE spawning the worker,
    ; serialized against unlatching via rt_thread_starting.
    extern rt_begin_thread_start
    call rt_begin_thread_start

    lea rdi, [rbp - TS_ATTR]
    call pthread_attr_init
    lea rdi, [rbp - TS_ATTR]
    mov esi, PTHREAD_CREATE_DETACHED
    call pthread_attr_setdetachstate
    mov rsi, [rel tc_stack_size]
    test rsi, rsi
    jz .ts_default_stack
    lea rdi, [rbp - TS_ATTR]
    call pthread_attr_setstacksize
.ts_default_stack:

    lea rdi, [rbp - TS_NEWSET]
    call sigfillset
    mov edi, SIG_SETMASK
    lea rsi, [rbp - TS_NEWSET]
    lea rdx, [rbp - TS_OLDSET]
    call pthread_sigmask

    lea rdi, [rbp - TS_TID]
    lea rsi, [rbp - TS_ATTR]
    lea rdx, [rel thread_entry]
    mov rcx, rbx
    call pthread_create
    mov [rbp - TS_RC], rax

    mov edi, SIG_SETMASK
    lea rsi, [rbp - TS_OLDSET]
    xor edx, edx
    call pthread_sigmask
    lea rdi, [rbp - TS_ATTR]
    call pthread_attr_destroy

    cmp dword [rbp - TS_RC], 0
    jne .ts_create_failed

    mov rdi, [rbp - TS_TID]
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret

.ts_create_failed:
    extern rt_cancel_thread_start
    call rt_cancel_thread_start
.ts_failed:
    ; Nothing started: give back what the thread would have released.
    mov rdi, [rbx + ThreadStart.tstate]
    call free                   ; free(NULL) is defined
    mov rdi, [rbx + ThreadStart.bootstrap]
    DECREF_V rdi, rcx
    mov rdi, [rbx + ThreadStart.argv]
    DECREF_V rdi, rcx
    mov rdi, [rbx + ThreadStart.argv + 8]
    DECREF_V rdi, rcx
    mov rdi, [rbx + ThreadStart.argv + 16]
    DECREF_V rdi, rcx
    mov rdi, rbx
    call ap_free
    SET_EXC exc_RuntimeError_type, "can't start new thread"
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.ts_finalizing:
    SET_EXC exc_RuntimeError_type, "can't create new thread at interpreter shutdown"
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tc_start

;; ============================================================================
;; thread_running_reset() -> nothing
;;
;; The child of a fork has no threads but the one that forked.
;; ============================================================================
global thread_running_reset
DEF_FUNC_BARE thread_running_reset
    HG_DISABLE_CHECKING_SYM tc_running, 8
    mov qword [rel tc_running], 0
    ret
END_FUNC thread_running_reset

;; ============================================================================
;; _threadcore.get_ident() -> pthread_self() as an int
;; ============================================================================
DEF_FUNC_LOCAL tc_get_ident
    call pthread_self
    mov rdi, rax
    call val_from_i64
    leave
    ret
END_FUNC tc_get_ident

;; ============================================================================
;; _threadcore.get_native_id() -> gettid() as an int
;; ============================================================================
DEF_FUNC_LOCAL tc_get_native_id
    mov eax, SYS_gettid
    syscall
    mov rdi, rax
    call val_from_i64
    leave
    ret
END_FUNC tc_get_native_id

;; ============================================================================
;; _threadcore.count() -> how many threads started here are still running
;; ============================================================================
DEF_FUNC_LOCAL tc_count
    mov rdi, [rel tc_running]
    call val_from_i64
    leave
    ret
END_FUNC tc_count

;; ============================================================================
;; _threadcore.set_stack_size(bytes) -> the previous setting
;;
;; 0 means the platform's default.  Validation is lib/_thread.py's.
;; ============================================================================
SSS_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tc_set_stack_size, SSS_FRAME
    xor esi, esi
    call tc_int_arg
    ERR_M1 .fail
    mov rdi, [rel tc_stack_size]
    mov [rel tc_stack_size], rax
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tc_set_stack_size

;; ============================================================================
;; _threadcore.thread_dict() -> this thread's own dict, made on first use
;;
;; What _thread._local keeps its per-thread namespaces in.  Released when the
;; thread ends.
;; ============================================================================
DEF_FUNC_LOCAL tc_thread_dict
    mov rax, [gs:ThreadState.ts_dict]
    test rax, rax
    jnz .ttd_have
    call dict_new
    mov [gs:ThreadState.ts_dict], rax
.ttd_have:
    INCREF rax
    leave
    ret
END_FUNC tc_thread_dict

;; ============================================================================
;; _threadcore.interrupt_main(signum) -> None
;;
;; Mark a signal as arrived for the main thread, without sending one.
;; ============================================================================
DEF_FUNC_LOCAL tc_interrupt_main
    xor esi, esi
    call tc_int_arg
    ERR_M1 .fail
    mov rdi, rax
    call signal_mark_pending
    RET_NONE
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tc_interrupt_main

;; ============================================================================
;; _threadcore.lock_new() -> a handle: the address of an unlocked semaphore
;; ============================================================================
LN_FRAME equ 8                  ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tc_lock_new, LN_FRAME
    push rbx
    mov edi, LOCK_ALLOC_SIZE
    call ap_malloc
    mov rbx, rax
    mov dword [rbx + SEM_SIZE], 0       ; release guard futex = unlocked
    mov rdi, rax
    xor esi, esi                ; not shared between processes
    mov edx, 1                  ; one holder at a time
    call sem_init
    mov rdi, rbx
    call val_from_i64
    pop rbx
    leave
    ret
END_FUNC tc_lock_new

;; ============================================================================
;; _threadcore.lock_free(handle) -> None
;; ============================================================================
LF_FRAME equ 8                  ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tc_lock_free, LF_FRAME
    push rbx
    xor esi, esi
    call tc_int_arg
    ERR_M1 .fail
    mov rbx, rax
    mov rdi, rax
    call sem_destroy
    mov rdi, rbx
    call ap_free
    RET_NONE
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC tc_lock_free

;; ============================================================================
;; _threadcore.lock_reinit(handle) -> None
;;
;; Back to unlocked, whatever it was: _at_fork_reinit, for the child of a
;; fork that inherited a lock some vanished thread held.
;; ============================================================================
DEF_FUNC_LOCAL tc_lock_reinit
    xor esi, esi
    call tc_int_arg
    ERR_M1 .fail
    mov dword [rax + SEM_SIZE], 0
    mov rdi, rax
    xor esi, esi
    mov edx, 1
    call sem_init
    RET_NONE
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tc_lock_reinit

;; ============================================================================
;; _threadcore.lock_acquire(handle, timeout_ns) -> True if taken, else False
;;
;; timeout_ns < 0 waits for ever, 0 does not wait, anything else is how long.
;; The GIL is given up for the wait.  A signal that interrupts it runs its
;; Python handler here, on the main thread, and the wait resumes with the
;; ORIGINAL deadline; a handler that raises ends it, and the answer is NULL
;; with that exception pending.
;; ============================================================================
LA_TMO   equ 8
LA_TS    equ 24                 ; struct timespec: tv_sec, tv_nsec above it
LA_ERR   equ 32                 ; errno from the wait, read before the GIL
LA_FRAME equ 40                 ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL tc_lock_acquire, LA_FRAME
    push rbx
    mov rbx, rdi                ; args, for the moment
    mov esi, 1
    call tc_int_arg
    ERR_M1 .la_fail
    mov [rbp - LA_TMO], rax
    mov rdi, rbx
    xor esi, esi
    call tc_int_arg
    ERR_M1 .la_fail
    mov rbx, rax                ; the semaphore

    mov rdi, rbx
    call sem_trywait
    test eax, eax
    jz .la_taken
    cmp qword [rbp - LA_TMO], 0
    je .la_not_taken
    jl .la_wait                 ; for ever: no deadline to work out

    ; deadline = now + timeout, on the clock sem_clockwait is told to use
    mov edi, CLOCK_MONOTONIC
    lea rsi, [rbp - LA_TS]
    call clock_gettime
    mov rax, [rbp - LA_TMO]
    xor edx, edx
    mov ecx, NS_PER_SEC
    div rcx                     ; rax = seconds, rdx = nanoseconds
    add [rbp - LA_TS], rax
    add rdx, [rbp - LA_TS + 8]
    cmp rdx, NS_PER_SEC
    jb .la_deadline
    sub rdx, NS_PER_SEC
    inc qword [rbp - LA_TS]
.la_deadline:
    mov [rbp - LA_TS + 8], rdx

.la_wait:
    ALLOW_THREADS_BEGIN
    cmp qword [rbp - LA_TMO], 0
    jl .la_forever
    mov rdi, rbx
    mov esi, CLOCK_MONOTONIC
    lea rdx, [rbp - LA_TS]
    call sem_clockwait
    jmp .la_waited
.la_forever:
    mov rdi, rbx
    call sem_wait
.la_waited:
    mov dword [rbp - LA_ERR], 0
    test eax, eax
    jz .la_back
    call __errno_location       ; this thread's errno, before anything else runs
    mov eax, [rax]
    mov [rbp - LA_ERR], eax
    mov eax, -1
.la_back:
    ALLOW_THREADS_END           ; rax survives
    test eax, eax
    jz .la_taken
    cmp dword [rbp - LA_ERR], EINTR
    jne .la_not_taken           ; ETIMEDOUT
    call signal_run_pending
    test eax, eax
    jz .la_wait
    xor eax, eax                ; the handler raised: NULL, exception pending
    pop rbx
    leave
    ret

.la_taken:
    cmp qword [gs:ThreadState.ts_brc_len], 0
    je .la_taken_ret
    mov rdi, [gs:ThreadState.ts_self]
    call brc_drain_thread
.la_taken_ret:
    lea rax, [rel bool_true]
    INCREF rax
    pop rbx
    leave
    ret
.la_not_taken:
    lea rax, [rel bool_false]
    INCREF rax
    pop rbx
    leave
    ret
.la_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC tc_lock_acquire

;; ============================================================================
;; _threadcore.lock_release(handle) -> None
;;
;; Raises RuntimeError for a lock nobody holds.  Any thread may release it;
;; that is what makes it usable as a signal between threads.
;; ============================================================================
LR_VAL   equ 8                  ; sem_getvalue's int
LR_FRAME equ 8                  ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tc_lock_release, LR_FRAME
    push rbx
    xor esi, esi
    call tc_int_arg
    ERR_M1 .fail
    mov rbx, rax
    ; Serialize sem_getvalue + sem_post against concurrent double-release.
    lea rdi, [rbx + SEM_SIZE]
    call rt_mutex_lock
    mov rdi, rbx
    lea rsi, [rbp - LR_VAL]
    call sem_getvalue
    cmp dword [rbp - LR_VAL], 0
    jg .lr_unlocked
    mov rdi, rbx
    call sem_post
    lea rdi, [rbx + SEM_SIZE]
    call rt_mutex_unlock
    RET_NONE
    pop rbx
    leave
    ret
.lr_unlocked:
    lea rdi, [rbx + SEM_SIZE]
    call rt_mutex_unlock
    SET_EXC exc_RuntimeError_type, "release unlocked lock"
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC tc_lock_release

;; ============================================================================
;; _threadcore.lock_locked(handle) -> True while some thread holds it
;; ============================================================================
LL_VAL   equ 8
LL_FRAME equ 16                 ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tc_lock_locked, LL_FRAME
    xor esi, esi
    call tc_int_arg
    ERR_M1 .fail
    mov rdi, rax
    lea rsi, [rbp - LL_VAL]
    call sem_getvalue
    lea rax, [rel bool_true]
    cmp dword [rbp - LL_VAL], 0
    jle .ll_have
    lea rax, [rel bool_false]
.ll_have:
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tc_lock_locked

;; ============================================================================
;; thread_info_version() -> rax = a new str such as "NPTL 2.39", or None
;;
;; sys.thread_info.version: the thread library's own name for itself.
;; ============================================================================
CS_GNU_LIBPTHREAD_VERSION equ 3
TIV_BUF   equ 64
TIV_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
global thread_info_version
DEF_FUNC thread_info_version, TIV_FRAME
    mov edi, CS_GNU_LIBPTHREAD_VERSION
    lea rsi, [rbp - TIV_BUF]
    mov edx, TIV_BUF
    call confstr
    test rax, rax
    jz .tiv_none
    cmp rax, TIV_BUF
    ja .tiv_none                ; longer than anything it has ever been
    lea rdi, [rbp - TIV_BUF]
    call str_from_cstr_heap
    leave
    ret
.tiv_none:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
END_FUNC thread_info_version

;; ============================================================================
;; _threadcore.get_interval() -> the GIL switch interval, in nanoseconds
;; ============================================================================
DEF_FUNC_LOCAL tc_get_interval
    mov rdi, [rel rt_switch_interval_ns]
    call val_from_i64
    leave
    ret
END_FUNC tc_get_interval

;; ============================================================================
;; _threadcore.set_interval(nanoseconds) -> None
;;
;; How long a thread waits for the GIL before asking its holder to let go.
;; Validation is lib/_thread.py's; this only refuses to store less than one.
;; ============================================================================
DEF_FUNC_LOCAL tc_set_interval
    xor esi, esi
    call tc_int_arg
    ERR_M1 .fail
    mov ecx, 1
    cmp rax, 1
    cmovl rax, rcx
    mov [rel rt_switch_interval_ns], rax
    RET_NONE
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tc_set_interval

;; ============================================================================
;; OwnedLock: non-reentrant owner-tracked context-manager lock for _io.
;; ============================================================================

;; ol_dealloc(rdi = PyOwnedLockObject*) -> void
OLD_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ol_dealloc, OLD_FRAME
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + PyOwnedLockObject.sem]
    call sem_destroy
    mov rdi, [rbx + PyOwnedLockObject.label]
    test rdi, rdi
    jz .old_no_label
    call obj_decref
.old_no_label:
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC ol_dealloc

;; tc_owned_lock_new(rdi = args, rsi = nargs) -> Value (PyOwnedLockObject*)
;; Fails: 0
OLN_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL tc_owned_lock_new, OLN_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .oln_bad_arg
    mov r12, [rdi]
    V_TEST_PTR r12, rax
    ja .oln_bad_arg
    mov rax, [r12 + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .oln_bad_arg

    mov edi, PyOwnedLockObject_size
    call ap_malloc
    mov rbx, rax
    INIT_OBJ_RC rbx
    lea rax, [rel owned_lock_type]
    mov [rbx + PyObject.ob_type], rax
    mov dword [rbx + PyOwnedLockObject.guard], 0
    mov dword [rbx + PyOwnedLockObject.pad], 0
    mov qword [rbx + PyOwnedLockObject.owner], 0
    mov rax, [rel rt_fork_gen]
    mov [rbx + PyOwnedLockObject.fork_gen], rax
    mov [rbx + PyOwnedLockObject.label], r12
    mov rdi, r12
    call obj_incref
    lea rdi, [rbx + PyOwnedLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.oln_bad_arg:
    SET_EXC exc_TypeError_type, "owned_lock_new() expects one str argument"
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC tc_owned_lock_new

;; ol_enter(rdi = args, rsi = nargs) -> Value (None)
;; Fails: 0
OLE_ERR   equ 8
OLE_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ol_enter, OLE_FRAME
    push rbx
    push r12
    mov rbx, [rdi]              ; self
    mov rax, [rel rt_fork_gen]
    cmp [rbx + PyOwnedLockObject.fork_gen], rax
    je .ole_gen_ok
    RT_LOCK rt_fork_reinit_lock
    mov rax, [rel rt_fork_gen]
    cmp [rbx + PyOwnedLockObject.fork_gen], rax
    je .ole_reinit_done
    mov dword [rbx + PyOwnedLockObject.guard], 0
    mov qword [rbx + PyOwnedLockObject.owner], 0
    lea rdi, [rbx + PyOwnedLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    mov rax, [rel rt_fork_gen]
    mov [rbx + PyOwnedLockObject.fork_gen], rax
.ole_reinit_done:
    RT_UNLOCK rt_fork_reinit_lock
.ole_gen_ok:
    call pthread_self
    mov r12, rax                ; current thread ident

    lea rdi, [rbx + PyOwnedLockObject.sem]
    call sem_trywait
    test eax, eax
    jz .ole_acquired

    lea rdi, [rbx + PyOwnedLockObject.guard]
    call rt_mutex_lock
    mov rax, [rbx + PyOwnedLockObject.owner]
    push rax
    sub rsp, 8
    lea rdi, [rbx + PyOwnedLockObject.guard]
    call rt_mutex_unlock
    add rsp, 8
    pop rax
    cmp rax, r12
    je .ole_reentrant

    cmp qword [rel interp_finalizing], 0
    jne .ole_finalizing

.ole_wait:
    ALLOW_THREADS_BEGIN
    lea rdi, [rbx + PyOwnedLockObject.sem]
    call sem_wait
    mov dword [rbp - OLE_ERR], 0
    test eax, eax
    jz .ole_back
    call __errno_location
    mov eax, [rax]
    mov [rbp - OLE_ERR], eax
    mov eax, -1
.ole_back:
    ALLOW_THREADS_END
    test eax, eax
    jz .ole_acquired
    cmp dword [rbp - OLE_ERR], EINTR
    jne .ole_wait
    call signal_run_pending
    test eax, eax
    jz .ole_wait
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.ole_acquired:
    lea rdi, [rbx + PyOwnedLockObject.guard]
    call rt_mutex_lock
    mov [rbx + PyOwnedLockObject.owner], r12
    lea rdi, [rbx + PyOwnedLockObject.guard]
    call rt_mutex_unlock
    RET_NONE
    pop r12
    pop rbx
    leave
    ret

.ole_reentrant:
    lea rdi, [rel ol_reentrant_prefix]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, r12
    mov rsi, [rbx + PyOwnedLockObject.label]
    call str_concat
    ERR_NULL .ole_reent_fail
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    lea rdi, [rel exc_RuntimeError_type]
    mov rsi, rbx
    call exc_new
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call exc_install
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.ole_reent_fail:
    mov rdi, r12
    call obj_decref
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.ole_finalizing:
    mov edi, 2
    lea rsi, [rel ol_fatal_pre]
    mov edx, ol_fatal_pre_len
    call write
    mov rcx, [rbx + PyOwnedLockObject.label]
    mov edi, 2
    lea rsi, [rcx + PyStrObject.data]
    mov rdx, [rcx + PyStrObject.ob_size]
    call write
    mov edi, 2
    lea rsi, [rel ol_fatal_post]
    mov edx, ol_fatal_post_len
    call write
    mov edi, 1
    call _exit
END_FUNC ol_enter

;; ol_exit(rdi = args, rsi = nargs) -> Value (None)
;; Fails: 0
OLX_VAL   equ 8
OLX_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ol_exit, OLX_FRAME
    push rbx
    mov rbx, [rdi]              ; self
    lea rdi, [rbx + PyOwnedLockObject.guard]
    call rt_mutex_lock
    lea rdi, [rbx + PyOwnedLockObject.sem]
    lea rsi, [rbp - OLX_VAL]
    call sem_getvalue
    cmp dword [rbp - OLX_VAL], 0
    jg .olx_unlocked
    mov qword [rbx + PyOwnedLockObject.owner], 0
    lea rdi, [rbx + PyOwnedLockObject.sem]
    call sem_post
    lea rdi, [rbx + PyOwnedLockObject.guard]
    call rt_mutex_unlock
    RET_NONE
    pop rbx
    leave
    ret
.olx_unlocked:
    lea rdi, [rbx + PyOwnedLockObject.guard]
    call rt_mutex_unlock
    SET_EXC exc_RuntimeError_type, "release unlocked lock"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ol_exit

;; ol_reinit(rdi = args, rsi = nargs) -> Value (None)
;; Fails: 0
OLR_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ol_reinit, OLR_FRAME
    push rbx
    mov rbx, [rdi]
    mov dword [rbx + PyOwnedLockObject.guard], 0
    mov qword [rbx + PyOwnedLockObject.owner], 0
    mov rax, [rel rt_fork_gen]
    mov [rbx + PyOwnedLockObject.fork_gen], rax
    lea rdi, [rbx + PyOwnedLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC ol_reinit

;; ============================================================================
;; InternalLock: fork-safe context-manager lock for lib/ stand-ins.
;; ============================================================================

;; il_dealloc(rdi = PyInternalLockObject*) -> void
ILD_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL il_dealloc, ILD_FRAME
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + PyInternalLockObject.sem]
    call sem_destroy
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC il_dealloc

;; tc_internal_lock_new(rdi = args, rsi = nargs) -> Value (PyInternalLockObject*)
;; Fails: 0
ILN_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tc_internal_lock_new, ILN_FRAME
    push rbx
    test rsi, rsi
    jnz .iln_bad_arg
    mov edi, PyInternalLockObject_size
    call ap_malloc
    mov rbx, rax
    INIT_OBJ_RC rbx
    lea rax, [rel internal_lock_type]
    mov [rbx + PyObject.ob_type], rax
    mov dword [rbx + PyInternalLockObject.guard], 0
    mov dword [rbx + PyInternalLockObject.pad], 0
    mov rax, [rel rt_fork_gen]
    mov [rbx + PyInternalLockObject.fork_gen], rax
    lea rdi, [rbx + PyInternalLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    mov rax, rbx
    pop rbx
    leave
    ret
.iln_bad_arg:
    SET_EXC exc_TypeError_type, "internal_lock_new() takes no arguments"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tc_internal_lock_new

;; il_enter(rdi = args, rsi = nargs) -> Value (None)
;; Fails: 0
ILE_ERR   equ 8
ILE_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL il_enter, ILE_FRAME
    push rbx
    mov rbx, [rdi]              ; self
    mov rax, [rel rt_fork_gen]
    cmp [rbx + PyInternalLockObject.fork_gen], rax
    je .ile_gen_ok
    RT_LOCK rt_fork_reinit_lock
    mov rax, [rel rt_fork_gen]
    cmp [rbx + PyInternalLockObject.fork_gen], rax
    je .ile_reinit_done
    mov dword [rbx + PyInternalLockObject.guard], 0
    lea rdi, [rbx + PyInternalLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    mov rax, [rel rt_fork_gen]
    mov [rbx + PyInternalLockObject.fork_gen], rax
.ile_reinit_done:
    RT_UNLOCK rt_fork_reinit_lock
.ile_gen_ok:
    lea rdi, [rbx + PyInternalLockObject.sem]
    call sem_trywait
    test eax, eax
    jz .ile_acquired
.ile_wait:
    ALLOW_THREADS_BEGIN
    lea rdi, [rbx + PyInternalLockObject.sem]
    call sem_wait
    mov dword [rbp - ILE_ERR], 0
    test eax, eax
    jz .ile_back
    call __errno_location
    mov eax, [rax]
    mov [rbp - ILE_ERR], eax
    mov eax, -1
.ile_back:
    ALLOW_THREADS_END
    test eax, eax
    jz .ile_acquired
    cmp dword [rbp - ILE_ERR], EINTR
    jne .ile_wait
    call signal_run_pending
    test eax, eax
    jz .ile_wait
    RET_NULL
    pop rbx
    leave
    ret
.ile_acquired:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC il_enter

;; il_exit(rdi = args, rsi = nargs) -> Value (None)
;; Fails: 0
ILX_VAL   equ 8
ILX_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL il_exit, ILX_FRAME
    push rbx
    mov rbx, [rdi]              ; self
    lea rdi, [rbx + PyInternalLockObject.guard]
    call rt_mutex_lock
    lea rdi, [rbx + PyInternalLockObject.sem]
    lea rsi, [rbp - ILX_VAL]
    call sem_getvalue
    cmp dword [rbp - ILX_VAL], 0
    jg .ilx_unlocked
    lea rdi, [rbx + PyInternalLockObject.sem]
    call sem_post
    lea rdi, [rbx + PyInternalLockObject.guard]
    call rt_mutex_unlock
    RET_NONE
    pop rbx
    leave
    ret
.ilx_unlocked:
    lea rdi, [rbx + PyInternalLockObject.guard]
    call rt_mutex_unlock
    SET_EXC exc_RuntimeError_type, "release unlocked lock"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC il_exit

;; ============================================================================
;; thread_module_create() -> rax = the `_threadcore` module
;; ============================================================================
TMC_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
global thread_module_create
DEF_FUNC thread_module_create, TMC_FRAME
    push rbx
    push r12

    ; Initialize owned_lock_type.tp_dict once
    lea rax, [rel owned_lock_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .tmc_ol_ready
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel ol_n_enter]
    lea rdx, [rel ol_enter]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel ol_n_exit]
    lea rdx, [rel ol_exit]
    mov ecx, 1
    mov r8d, 4
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel ol_n_reinit]
    lea rdx, [rel ol_reinit]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    lea rax, [rel owned_lock_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods
.tmc_ol_ready:

    ; Initialize internal_lock_type.tp_dict once
    lea rax, [rel internal_lock_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .tmc_il_ready
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel ol_n_enter]
    lea rdx, [rel il_enter]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel ol_n_exit]
    lea rdx, [rel il_exit]
    mov ecx, 1
    mov r8d, 4
    call add_method_to_dict_checked
    lea rax, [rel internal_lock_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods
.tmc_il_ready:

    call dict_new
    mov r12, rax                ; MODULE_ADD_FUNC reads the dict from r12

    MODULE_ADD_FUNC tc_start,          tc_n_start
    MODULE_ADD_FUNC tc_get_ident,      tc_n_get_ident
    MODULE_ADD_FUNC tc_get_native_id,  tc_n_get_native_id
    ; Re-exported directly as _thread.get_ident / _thread.get_native_id, so
    ; stamp __module__ = "_thread" before module_new defaults it to _threadcore.
    lea rdi, [rel tc_mod_thread]
    call str_from_cstr_heap
    mov rbx, rax
    lea rdi, [rel tc_n_get_ident]
    call str_intern_cstr
    mov rdi, r12
    mov rsi, rax
    extern dict_get
    call dict_get               ; err: just inserted above
    mov [rax + PyBuiltinObject.func_module], rbx
    INCREF_V rbx, rcx
    mov rdi, rax
    call obj_decref
    lea rdi, [rel tc_n_get_native_id]
    call str_intern_cstr
    mov rdi, r12
    mov rsi, rax
    call dict_get               ; err: just inserted above
    mov [rax + PyBuiltinObject.func_module], rbx
    mov rdi, rax
    call obj_decref
    MODULE_ADD_FUNC tc_count,          tc_n_count
    MODULE_ADD_FUNC tc_set_stack_size, tc_n_set_stack_size
    MODULE_ADD_FUNC tc_thread_dict,    tc_n_thread_dict
    MODULE_ADD_FUNC tc_interrupt_main, tc_n_interrupt_main
    MODULE_ADD_FUNC tc_lock_new,       tc_n_lock_new
    MODULE_ADD_FUNC tc_lock_free,      tc_n_lock_free
    MODULE_ADD_FUNC tc_lock_reinit,    tc_n_lock_reinit
    MODULE_ADD_FUNC tc_lock_acquire,   tc_n_lock_acquire
    MODULE_ADD_FUNC tc_lock_release,   tc_n_lock_release
    MODULE_ADD_FUNC tc_lock_locked,    tc_n_lock_locked
    MODULE_ADD_FUNC tc_owned_lock_new,    tc_n_owned_lock_new
    MODULE_ADD_FUNC tc_internal_lock_new, tc_n_internal_lock_new
    MODULE_ADD_FUNC tc_get_interval,   tc_n_get_interval
    MODULE_ADD_FUNC tc_set_interval,   tc_n_set_interval

    lea rdi, [rel tc_name]
    call str_from_cstr_heap
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC thread_module_create

section .data
align 8
owned_lock_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq ol_tp_name                       ; tp_name
    dq PyOwnedLockObject_size           ; tp_basicsize
    dq ol_dealloc                       ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in thread_module_create)
    dq 0                                ; tp_mro
    dq 0                                ; tp_flags
    dq 0                                ; tp_bases
    dq 0                                ; tp_traverse
    dq 0                                ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
internal_lock_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq il_tp_name                       ; tp_name
    dq PyInternalLockObject_size        ; tp_basicsize
    dq il_dealloc                       ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in thread_module_create)
    dq 0                                ; tp_mro
    dq 0                                ; tp_flags
    dq 0                                ; tp_bases
    dq 0                                ; tp_traverse
    dq 0                                ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
tc_name:              db "_threadcore", 0
tc_mod_thread:        db "_thread", 0
tc_n_start:           db "start", 0
tc_n_get_ident:       db "get_ident", 0
tc_n_get_native_id:   db "get_native_id", 0
tc_n_count:           db "count", 0
tc_n_set_stack_size:  db "set_stack_size", 0
tc_n_thread_dict:     db "thread_dict", 0
tc_n_interrupt_main:  db "interrupt_main", 0
tc_n_lock_new:        db "lock_new", 0
tc_n_lock_free:       db "lock_free", 0
tc_n_lock_reinit:     db "lock_reinit", 0
tc_n_lock_acquire:    db "lock_acquire", 0
tc_n_lock_release:    db "lock_release", 0
tc_n_lock_locked:     db "lock_locked", 0
tc_n_owned_lock_new:    db "owned_lock_new", 0
tc_n_internal_lock_new: db "internal_lock_new", 0
tc_n_get_interval:      db "get_interval", 0
tc_n_set_interval:      db "set_interval", 0
tc_n_sentinels:         db "sentinels", 0
ol_tp_name:             db "_threadcore.OwnedLock", 0
il_tp_name:             db "_threadcore.InternalLock", 0
ol_n_enter:           db "__enter__", 0
ol_n_exit:            db "__exit__", 0
ol_n_reinit:          db "_at_fork_reinit", 0
ol_reentrant_prefix:  db "reentrant call inside ", 0
ol_fatal_pre:         db "Fatal Python error: _enter_buffered_busy: could not acquire lock for "
ol_fatal_pre_len      equ $ - ol_fatal_pre
ol_fatal_post:        db " at interpreter shutdown, possibly due to daemon threads", 10
ol_fatal_post_len     equ $ - ol_fatal_post
