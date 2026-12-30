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
; handle that is its address.  The fast path is sem_trywait; the slow path
; detaches from safepoints, waits, and reattaches.  Signals are temporarily
; masked across pthread_create and restored to the parent's mask in
; thread_entry once ThreadState (gs) and altstack are installed; Python
; signal handlers always run on the main thread.

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "methodinit.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"
%include "syscall.inc"
%include "errno.inc"


extern type_add_slots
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
extern type_call
extern type_is_subtype
extern tuple_type
extern tuple_new
extern get_iterator
extern call_iternext
extern descr_alloc
extern gc_track
extern gc_untrack
extern gc_dealloc
extern dict_add_new
extern builtin_func_new
extern obj_as_index
extern set_exception
extern exc_new
extern exc_install
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_OverflowError_type
extern obj_is_true
extern math_to_double
extern str_data_cmp
extern snprintf
extern builtin_func_new_checked
extern interp_finalizing
extern rt_finalizing
extern add_method_to_dict_checked
extern add_method_to_dict_checked_kw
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
extern lock_hold
extern lock_drop
extern lock_forget
extern tstate_list_lock
extern thread_local_init_type
extern thread_local_type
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
LOCK_HOLDER             equ SEM_SIZE + 4 ; holder word (lock_hold, lock_drop)
LOCK_ALLOC_SIZE         equ SEM_SIZE + 8 ; sem_t, 32-bit release guard, holder
TSTATE_ALLOC            equ (ThreadState_size + 63) & ~63

; What start() hands the new thread.
struc ThreadStart
    .tstate:    resq 1      ; its ThreadState, zeroed
    .interp:    resq 1      ; the parent's InterpState, inherited
    .bootstrap: resq 1      ; _thread._bootstrap
    .argv:      resq 3      ; function, args, kwargs: the bootstrap's arguments
    .sigmask:   resb 128    ; parent's sigset_t, restored once gs/altstack are live
endstruc

; Non-reentrant owner-tracked context-manager lock for buffered I/O.
; Acquire+owner store and owner clear+release execute atomically in native
; code so no Python signal handler can run between them or inside __enter__.
struc PyOwnedLockObject
    OB_HEAD
    .sem:           resb 32 ; +24
    .guard:         resd 1  ; +56
    .holder:        resd 1  ; +60: owner tid while held (lock_hold)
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
    .holder:        resd 1  ; +60: owner tid while held (lock_hold)
    .fork_gen:      resq 1  ; +64
endstruc

; Native _thread.lock object: POSIX semaphore + release guard futex, with C
; tp_dealloc (no Python __del__ that could run during frame teardown and
; swallow a pending KeyboardInterrupt from _thread.interrupt_main()).
struc PyThreadLockObject
    OB_HEAD
    .sem:           resb 32 ; +24
    .guard:         resd 1  ; +56
    .holder:        resd 1  ; +60: owner tid while held (lock_hold)
endstruc
%if PyThreadLockObject.holder != LOCK_OBJ_HOLDER
  %error PyThreadLockObject.holder moved: update LOCK_OBJ_HOLDER
%endif

; Native _thread.RLock object: reentrant lock with POSIX semaphore, owner
; pthread_t, and recursion count. Subclassable, GC-tracked, weakrefable.
struc PyThreadRLockObject
    OB_HEAD
    .sem:           resb 32 ; +24
    .guard:         resd 1  ; +56
    .sem_init:      resd 1  ; +60
    .owner:         resq 1  ; +64
    .count:         resq 1  ; +72
    .holder:        resd 1  ; +80: owner tid while held (lock_hold)
    .pad:           resd 1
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
    mov rax, [rbx + ThreadStart.interp]
    mov [gs:ThreadState.interp], rax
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

    ; Restore the parent thread's signal mask now that gs, altstack, and
    ; ThreadState registration are complete (matches CPython / POSIX).
    mov edi, SIG_SETMASK
    lea rsi, [rbx + ThreadStart.sigmask]
    xor edx, edx
    call pthread_sigmask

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

    mov edi, 1
    call thread_worker_exit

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
;; thread_worker_exit(edi = dec_tc_running) -> void
;;
;; Tear down the calling worker thread's ThreadState, flush BRC/GC/QSBR/pool
;; state, unlink from the STW thread list, recycle its tid, release all
;; per-thread libc buffers and altstack, and free the ThreadState allocation.
;; ============================================================================
TWE_VAL   equ 8
TWE_DEC   equ 16
TWE_FRAME equ 24                ; + 5 pushes = 64, 16-aligned
DEF_FUNC thread_worker_exit, TWE_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - TWE_DEC], edi

    ; Release Python state while the thread still owns the GIL.
    extern native_asyncio_clear_running_loop
    call native_asyncio_clear_running_loop
    extern sre_cpcache_clear_thread
    call sre_cpcache_clear_thread
    xor edi, edi
    xchg rdi, [gs:ThreadState.ts_context]
    inc qword [gs:ThreadState.ts_context_ver]   ; what was read from it is stale
    test rdi, rdi
    jz .te_no_context
    call obj_decref
.te_no_context:
    mov rdi, [gs:ThreadState.ts_import_ns_portions]
    test rdi, rdi
    jz .te_no_ns_portions
    mov qword [gs:ThreadState.ts_import_ns_portions], 0
    call obj_decref
.te_no_ns_portions:
    xor r13d, r13d                      ; saved sentinels list (or 0)
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov r12, [gs:ThreadState.ts_dict]
    mov qword [gs:ThreadState.ts_dict], 0
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    test r12, r12
    jz .te_no_dict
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
    IS_OBJ_TYPE r13, list_type
    jne .te_sentinels_drop
    xor r14d, r14d
.te_sent_loop:
    cmp r14, [r13 + PyListObject.ob_size]
    jae .te_sentinels_drop
    mov rax, [r13 + PyListObject.ob_item]
    mov r15, [rax + r14*8]              ; PyThreadLockObject* sentinel
    inc r14
    V_TEST_PTR r15, rax
    ja .te_sent_loop
    IS_OBJ_TYPE r15, thread_lock_type
    jne .te_sent_loop
    lea r15, [r15 + PyThreadLockObject.sem]
    lea rdi, [r15 + SEM_SIZE]
    call rt_mutex_lock
    mov rdi, r15
    lea rsi, [rbp - TWE_VAL]
    call sem_getvalue
    cmp dword [rbp - TWE_VAL], 0
    jg .te_sent_unlock
    mov rdi, r15
    call sem_post
.te_sent_unlock:
    lea rdi, [r15 + SEM_SIZE]
    call rt_mutex_unlock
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
    extern gc_thread_flush
    call gc_thread_flush
    mov rdi, [gs:ThreadState.ts_self]
    extern brc_unregister_thread
    call brc_unregister_thread
    mov rdi, [gs:ThreadState.ts_self]
    call brc_drain_thread
    call gc_thread_flush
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
    cmp dword [rbp - TWE_DEC], 0
    je .te_skip_tc_dec
    lock dec qword [rel tc_running]
    mov rax, [r12 + ThreadState.interp]
    test rax, rax
    jz .te_skip_tc_dec
    lock dec qword [rax + InterpState.thread_count]
.te_skip_tc_dec:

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

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC thread_worker_exit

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
TC_STACK_ROOM equ 16 << 20      ; the usual stack of 8 MiB, and what goes with it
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
    mov rax, [gs:ThreadState.interp]
    mov [rbx + ThreadStart.interp], rax
    test rax, rax
    jz .ts_no_icnt
    lock inc qword [rax + InterpState.thread_count]
.ts_no_icnt:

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

    ; Copy parent's sigmask into ThreadStart before spawning (worker owns rbx
    ; once pthread_create returns).
    lea rsi, [rbp - TS_OLDSET]
    lea rdi, [rbx + ThreadStart.sigmask]
    mov ecx, 16
    rep movsq

    lea rdi, [rbp - TS_TID]
    lea rsi, [rbp - TS_ATTR]
    lea rdx, [rel thread_entry]
    mov rcx, rbx
    call pthread_create
    mov [rbp - TS_RC], rax
.ts_answered:
    cmp eax, 11                 ; EAGAIN: perhaps no address space for the stack
    jne .ts_created
    mov rdi, [rel tc_stack_size]
    add rdi, TC_STACK_ROOM
    extern ap_span_give
    call ap_span_give
    test eax, eax
    jz .ts_created              ; there is none to give, so the answer stands
    lea rdi, [rbp - TS_TID]
    lea rsi, [rbp - TS_ATTR]
    lea rdx, [rel thread_entry]
    mov rcx, rbx
    call pthread_create
    mov [rbp - TS_RC], rax
    jmp .ts_answered
.ts_created:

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
    mov rax, [rbx + ThreadStart.interp]
    test rax, rax
    jz .ts_failed
    lock dec qword [rax + InterpState.thread_count]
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
    mov rax, [gs:ThreadState.interp]
    test rax, rax
    jz .done
    mov qword [rax + InterpState.thread_count], 0
.done:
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
DEF_FUNC_LOCAL tc_thread_dict, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rax, [gs:ThreadState.ts_dict]
    test rax, rax
    jnz .ttd_have
    call dict_new
    mov rbx, rax
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov [gs:ThreadState.ts_dict], rbx
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    mov rax, rbx
.ttd_have:
    INCREF rax
    pop rbx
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
    mov dword [rbx + LOCK_HOLDER], 0
%ifdef HELGRIND
    lea rcx, [rbx + LOCK_HOLDER]           ; ordered by the semaphore
    HG_DISABLE_CHECKING rcx, 4
%endif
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
    lea rdi, [rax + LOCK_HOLDER]
    call lock_drop
    mov rdi, rbx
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
    push rax
    sub rsp, 8
    lea rdi, [rax + LOCK_HOLDER]
    call lock_drop
    add rsp, 8
    pop rax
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
;; sem_acquire_ns(rdi = sem_t*, rsi = timeout_ns) -> rax = bool_true/false or 0
;; Fails: 0
;; timeout_ns < 0 waits forever, 0 is non-blocking, > 0 waits up to timeout_ns.
;; ============================================================================
SAN_TMO   equ 8
SAN_TS    equ 24                ; struct timespec: tv_sec, tv_nsec above it
SAN_ERR   equ 32                ; errno from the wait, read before the GIL
SAN_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL sem_acquire_ns, SAN_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - SAN_TMO], rsi

    mov rdi, rbx
    call sem_trywait
    test eax, eax
    jz .san_taken
    cmp qword [rbp - SAN_TMO], 0
    je .san_not_taken
    jl .san_wait                ; forever: no deadline to compute

    ; deadline = now + timeout, on CLOCK_MONOTONIC
    mov edi, CLOCK_MONOTONIC
    lea rsi, [rbp - SAN_TS]
    call clock_gettime
    mov rax, [rbp - SAN_TMO]
    xor edx, edx
    mov ecx, NS_PER_SEC
    div rcx                     ; rax = seconds, rdx = nanoseconds
    add [rbp - SAN_TS], rax
    add rdx, [rbp - SAN_TS + 8]
    cmp rdx, NS_PER_SEC
    jb .san_deadline
    sub rdx, NS_PER_SEC
    inc qword [rbp - SAN_TS]
.san_deadline:
    mov [rbp - SAN_TS + 8], rdx

.san_wait:
    ALLOW_THREADS_BEGIN_WAIT
    cmp qword [rbp - SAN_TMO], 0
    jl .san_forever
    mov rdi, rbx
    mov esi, CLOCK_MONOTONIC
    lea rdx, [rbp - SAN_TS]
    call sem_clockwait
    jmp .san_waited
.san_forever:
    mov rdi, rbx
    call sem_wait
.san_waited:
    mov dword [rbp - SAN_ERR], 0
    test eax, eax
    jz .san_back
    call __errno_location
    mov eax, [rax]
    mov [rbp - SAN_ERR], eax
    mov eax, -1
.san_back:
    ALLOW_THREADS_END           ; rax survives
    test eax, eax
    jz .san_taken
    cmp dword [rbp - SAN_ERR], EINTR
    jne .san_not_taken          ; ETIMEDOUT
    call signal_run_pending
    test eax, eax
    jz .san_wait
    RET_NULL
    pop rbx
    leave
    ret
.san_taken:
    lea rax, [rel bool_true]
    INCREF rax
    pop rbx
    leave
    ret
.san_not_taken:
    lea rax, [rel bool_false]
    INCREF rax
    pop rbx
    leave
    ret
END_FUNC sem_acquire_ns

;; lock_acquire_ns(rdi = sem_t* of a Lock, rsi = timeout_ns) -> as sem_acquire_ns
;; Fails: 0
LAN_NS    equ 8
LAN_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL lock_acquire_ns, LAN_FRAME
    push rbx
    mov rbx, rdi
    test rsi, rsi
    jz .lan_acquire
    mov eax, [gs:ThreadState.ts_tid]
    cmp [rbx + LOCK_HOLDER], eax
    jne .lan_acquire
    ; Blocking on a lock this thread holds: only another thread can end that,
    ; so it is a signal.
    mov [rbp - LAN_NS], rsi
    lea rdi, [rbx + LOCK_HOLDER]
    call lock_forget
    mov rsi, [rbp - LAN_NS]
.lan_acquire:
    mov rdi, rbx
    call sem_acquire_ns         ; err: 0 is not bool_true, returned below
    CMP_SYM rax, bool_true
    jne .lan_ret
    lea rdi, [rbx + LOCK_HOLDER]
    call lock_hold
    lea rax, [rel bool_true]    ; immortal
.lan_ret:
    pop rbx
    leave
    ret
END_FUNC lock_acquire_ns

;; ============================================================================
;; _threadcore.lock_acquire(handle, timeout_ns) -> True if taken, else False
;; Fails: 0
;; ============================================================================
LA_TMO   equ 8
LA_FRAME equ 8                  ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tc_lock_acquire, LA_FRAME
    push rbx
    mov rbx, rdi                ; args
    mov esi, 1
    call tc_int_arg
    ERR_M1 .la_fail
    mov [rbp - LA_TMO], rax
    mov rdi, rbx
    xor esi, esi
    call tc_int_arg
    ERR_M1 .la_fail
    mov rdi, rax
    mov rsi, [rbp - LA_TMO]
    call lock_acquire_ns        ; err: 0 propagated directly
    pop rbx
    leave
    ret
.la_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tc_lock_acquire

;; ============================================================================
;; sem_release_raw(rdi = sem_t* followed by 32-bit guard futex, rsi = holder
;; word*) -> None or 0
;; Fails: 0
;; ============================================================================
SRR_VAL   equ 8
SRR_HOLD  equ 16
SRR_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sem_release_raw, SRR_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - SRR_HOLD], rsi
    lea rdi, [rbx + SEM_SIZE]
    call rt_mutex_lock
    mov rdi, rbx
    lea rsi, [rbp - SRR_VAL]
    call sem_getvalue
    cmp dword [rbp - SRR_VAL], 0
    jg .srr_unlocked
    mov rdi, [rbp - SRR_HOLD]
    call lock_drop              ; before the post: the next holder writes it
    mov rdi, rbx
    call sem_post
    lea rdi, [rbx + SEM_SIZE]
    call rt_mutex_unlock
    RET_NONE
    pop rbx
    leave
    ret
.srr_unlocked:
    lea rdi, [rbx + SEM_SIZE]
    call rt_mutex_unlock
    SET_EXC exc_RuntimeError_type, "release unlocked lock"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC sem_release_raw

;; ============================================================================
;; _threadcore.lock_release(handle) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tc_lock_release
    xor esi, esi
    call tc_int_arg
    ERR_M1 .fail
    mov rdi, rax
    lea rsi, [rax + LOCK_HOLDER]
    call sem_release_raw        ; err: 0 propagated directly
    leave
    ret
.fail:
    RET_NULL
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
;; tc_is_main_interp(args, nargs) -> rax = owned bool
;; Return True iff the current interpreter is the main interpreter (id == 0).
;; ============================================================================
DEF_FUNC_LOCAL tc_is_main_interp
    INTERP_GET rax, id
    test rax, rax
    jz .main
    RET_FALSE
    leave
    ret
.main:
    RET_TRUE
    leave
    ret
END_FUNC tc_is_main_interp

;; ============================================================================
;; tc_daemon_allowed(args, nargs) -> rax = owned bool
;; Return False in isolated subinterpreters, True otherwise.
;; ============================================================================
DEF_FUNC_LOCAL tc_daemon_allowed
    INTERP_GET rax, flags
    test rax, ISF_ISOLATED
    jnz .denied
    RET_TRUE
    leave
    ret
.denied:
    RET_FALSE
    leave
    ret
END_FUNC tc_daemon_allowed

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
    IS_TYPE rax, str_type
    jne .oln_bad_arg

    mov edi, PyOwnedLockObject_size
    call ap_malloc
    mov rbx, rax
    INIT_OBJ_RC rbx
    lea rax, [rel owned_lock_type]
    mov [rbx + PyObject.ob_type], rax
    mov dword [rbx + PyOwnedLockObject.guard], 0
    mov dword [rbx + PyOwnedLockObject.holder], 0
%ifdef HELGRIND
    lea rcx, [rbx + PyOwnedLockObject.holder]           ; ordered by the semaphore
    HG_DISABLE_CHECKING rcx, 4
%endif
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
    lea rdi, [rbx + PyOwnedLockObject.holder]
    call lock_hold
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
    lea rdi, [rbx + PyOwnedLockObject.holder]
    call lock_drop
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
    mov dword [rbx + PyInternalLockObject.holder], 0
%ifdef HELGRIND
    lea rcx, [rbx + PyInternalLockObject.holder]           ; ordered by the semaphore
    HG_DISABLE_CHECKING rcx, 4
%endif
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
    lea rdi, [rbx + PyInternalLockObject.holder]
    call lock_hold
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
    lea rdi, [rbx + PyInternalLockObject.holder]
    call lock_drop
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
;; Native _thread.lock (PyThreadLockObject)
;; ============================================================================

;; tl_dealloc(rdi = PyThreadLockObject*) -> void
TLD_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tl_dealloc, TLD_FRAME
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + PyThreadLockObject.holder]
    call lock_drop              ; Condition.wait abandons held waiters
    lea rdi, [rbx + PyThreadLockObject.sem]
    call sem_destroy
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC tl_dealloc

;; tl_repr(rdi = PyThreadLockObject*) -> rax = PyStrObject*
;; Fails: 0
TLR_VAL   equ 8
TLR_BUF   equ 88                ; 80-byte buffer at -88..-8
TLR_FRAME equ 88                ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL tl_repr, TLR_FRAME
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + PyThreadLockObject.sem]
    lea rsi, [rbp - TLR_VAL]
    call sem_getvalue
    lea rdx, [rel tl_fmt_locked]
    cmp dword [rbp - TLR_VAL], 0
    jle .tlr_fmt
    lea rdx, [rel tl_fmt_unlocked]
.tlr_fmt:
    lea rdi, [rbp - TLR_BUF]
    mov esi, 80
    mov rcx, rbx
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - TLR_BUF]
    call str_from_cstr_heap
    pop rbx
    leave
    ret
END_FUNC tl_repr

;; tc_allocate_lock(rdi = args, rsi = nargs) -> rax = PyThreadLockObject* or 0
;; Fails: 0
TAL_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tc_allocate_lock, TAL_FRAME
    push rbx
    NO_KEYWORDS_RET "allocate_lock() takes no keyword arguments", .tal_fail
    test rsi, rsi
    jnz .tal_bad_arg
    mov edi, PyThreadLockObject_size
    call ap_malloc
    mov rbx, rax
    INIT_OBJ_RC rbx
    lea rax, [rel thread_lock_type]
    mov [rbx + PyObject.ob_type], rax
    mov dword [rbx + PyThreadLockObject.guard], 0
    mov dword [rbx + PyThreadLockObject.holder], 0
%ifdef HELGRIND
    lea rcx, [rbx + PyThreadLockObject.holder]           ; ordered by the semaphore
    HG_DISABLE_CHECKING rcx, 4
%endif
    lea rdi, [rbx + PyThreadLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    mov rax, rbx
    pop rbx
    leave
    ret
.tal_bad_arg:
    SET_EXC exc_TypeError_type, "allocate_lock() takes no arguments"
.tal_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tc_allocate_lock

;; tc_sentinel_lock(rdi = args, rsi = nargs) -> rax = PyThreadLockObject* or 0
;; Fails: 0
;;
;; The lock a thread holds until it exits.  It defers no merge (lock_hold).
DEF_FUNC_LOCAL tc_sentinel_lock
    call tc_allocate_lock
    ERR_NULL .tsl_ret
    mov dword [rax + PyThreadLockObject.holder], LOCK_UNTRACKED
.tsl_ret:
    leave
    ret
END_FUNC tc_sentinel_lock

;; tl_parse_acquire_args(rdi = args, rsi = nargs, rdx = out_ns_ptr) -> eax = 1 ok, 0 err
;; Parses acquire(self, blocking=True, timeout=-1) for both lock and RLock.
;; Writes timeout_ns into [out_ns_ptr]: -1 forever, 0 non-blocking, >=0 timed.
;; Fails: 0
TLA_ARGS    equ 8
TLA_OUT     equ 16
TLA_NPOS    equ 24
TLA_KW      equ 32
TLA_NKW     equ 40
TLA_BLK_V   equ 48
TLA_TMO_V   equ 56
TLA_BLK     equ 64
TLA_HAS_BLK equ 72
TLA_HAS_TMO equ 80
TLA_FRAME   equ 88              ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL tl_parse_acquire_args, TLA_FRAME
    push rbx
    mov [rbp - TLA_ARGS], rdi
    mov [rbp - TLA_OUT], rdx
    mov qword [rbp - TLA_HAS_BLK], 0
    mov qword [rbp - TLA_HAS_TMO], 0
    mov qword [rbp - TLA_BLK], 1

    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - TLA_KW], rax
    xor ecx, ecx
    test rax, rax
    jz .tla_no_kw
    mov rcx, [rax + PyTupleObject.ob_size]
.tla_no_kw:
    mov [rbp - TLA_NKW], rcx
    mov rax, rsi
    sub rax, rcx                ; rax = npos (including self)
    mov [rbp - TLA_NPOS], rax
    cmp rax, 3
    jg .tla_too_many
    cmp rax, 2
    jl .tla_parse_kw
    mov rdx, [rdi + ARG1]
    mov [rbp - TLA_BLK_V], rdx
    mov qword [rbp - TLA_HAS_BLK], 1
    cmp rax, 3
    jl .tla_parse_kw
    mov rdx, [rdi + ARG2]
    mov [rbp - TLA_TMO_V], rdx
    mov qword [rbp - TLA_HAS_TMO], 1

.tla_parse_kw:
    xor ebx, ebx
.tla_kw_loop:
    cmp rbx, [rbp - TLA_NKW]
    jae .tla_eval_args
    mov rax, [rbp - TLA_KW]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [rel tl_kw_blocking]
    call str_data_cmp
    test eax, eax
    jz .tla_kw_is_blk
    mov rax, [rbp - TLA_KW]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [rel tl_kw_timeout]
    call str_data_cmp
    test eax, eax
    jz .tla_kw_is_tmo
    SET_EXC exc_TypeError_type, "acquire() got an unexpected keyword argument"
    jmp .tla_fail
.tla_kw_is_blk:
    cmp qword [rbp - TLA_HAS_BLK], 0
    jne .tla_dup_blk
    mov rax, [rbp - TLA_NPOS]
    add rax, rbx
    mov rcx, [rbp - TLA_ARGS]
    mov rdx, [rcx + rax*8]
    mov [rbp - TLA_BLK_V], rdx
    mov qword [rbp - TLA_HAS_BLK], 1
    inc rbx
    jmp .tla_kw_loop
.tla_kw_is_tmo:
    cmp qword [rbp - TLA_HAS_TMO], 0
    jne .tla_dup_tmo
    mov rax, [rbp - TLA_NPOS]
    add rax, rbx
    mov rcx, [rbp - TLA_ARGS]
    mov rdx, [rcx + rax*8]
    mov [rbp - TLA_TMO_V], rdx
    mov qword [rbp - TLA_HAS_TMO], 1
    inc rbx
    jmp .tla_kw_loop

.tla_eval_args:
    cmp qword [rbp - TLA_HAS_BLK], 0
    je .tla_eval_tmo
    mov rdi, [rbp - TLA_BLK_V]
    call obj_is_true
    ERR_M1 .tla_fail
    mov [rbp - TLA_BLK], rax

.tla_eval_tmo:
    cmp qword [rbp - TLA_HAS_TMO], 0
    je .tla_default_tmo
    mov rdi, [rbp - TLA_TMO_V]
    call math_to_double         ; 1 ok (xmm0), 0 not real, -1 exc pending
    ERR_M1 .tla_fail
    test eax, eax
    jz .tla_bad_tmo_type
    ucomisd xmm0, xmm0
    jp .tla_nan
    ucomisd xmm0, [rel tl_neg_one]
    je .tla_default_tmo
    cmp qword [rbp - TLA_BLK], 0
    je .tla_nonblock_tmo
    ucomisd xmm0, [rel tl_timeout_max]
    ja .tla_tmo_ovf
    ucomisd xmm0, [rel tl_neg_tmo_max]
    jb .tla_tmo_ovf
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .tla_neg_tmo
    mulsd xmm0, [rel tl_1e9]
    cvttsd2si rsi, xmm0
    jmp .tla_ok

.tla_default_tmo:
    xor esi, esi
    cmp qword [rbp - TLA_BLK], 0
    je .tla_ok
    mov rsi, -1
.tla_ok:
    mov rax, [rbp - TLA_OUT]
    mov [rax], rsi
    mov eax, 1
    pop rbx
    leave
    ret
.tla_too_many:
    SET_EXC exc_TypeError_type, "acquire() takes at most 2 arguments"
    jmp .tla_fail
.tla_dup_blk:
    SET_EXC exc_TypeError_type, "argument for acquire() given by name ('blocking') and position (1)"
    jmp .tla_fail
.tla_dup_tmo:
    SET_EXC exc_TypeError_type, "argument for acquire() given by name ('timeout') and position (2)"
    jmp .tla_fail
.tla_bad_tmo_type:
    SET_EXC exc_TypeError_type, "must be real number"
    jmp .tla_fail
.tla_nan:
    SET_EXC exc_ValueError_type, "Invalid value NaN (not a number)"
    jmp .tla_fail
.tla_nonblock_tmo:
    SET_EXC exc_ValueError_type, "can't specify a timeout for a non-blocking call"
    jmp .tla_fail
.tla_neg_tmo:
    SET_EXC exc_ValueError_type, "timeout value must be positive"
    jmp .tla_fail
.tla_tmo_ovf:
    SET_EXC exc_OverflowError_type, "timestamp out of range for platform time_t"
.tla_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tl_parse_acquire_args

;; tl_acquire(rdi = args, rsi = nargs) -> rax = bool or 0
;; Signature: acquire(blocking=True, timeout=-1)
;; Fails: 0
TLAQ_SELF  equ 8
TLAQ_NS    equ 16
TLAQ_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tl_acquire, TLAQ_FRAME
    mov rax, [rdi + ARG0]
    mov [rbp - TLAQ_SELF], rax
    lea rdx, [rbp - TLAQ_NS]
    call tl_parse_acquire_args
    ERR_NULL .tlaq_fail
    mov rdi, [rbp - TLAQ_SELF]
    lea rdi, [rdi + PyThreadLockObject.sem]
    mov rsi, [rbp - TLAQ_NS]
    call lock_acquire_ns        ; err: 0 propagated directly
    leave
    ret
.tlaq_fail:
    RET_NULL
    leave
    ret
END_FUNC tl_acquire

;; tl_release(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL tl_release
    NO_KEYWORDS_RET "release() takes no keyword arguments", .tlrel_fail
    mov rdi, [rdi + ARG0]
    lea rsi, [rdi + PyThreadLockObject.holder]
    lea rdi, [rdi + PyThreadLockObject.sem]
    call sem_release_raw        ; err: 0 propagated directly
    leave
    ret
.tlrel_fail:
    RET_NULL
    leave
    ret
END_FUNC tl_release

;; tl_exit(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL tl_exit
    NO_KEYWORDS_RET "__exit__() takes no keyword arguments", .tlx_fail
    mov rdi, [rdi + ARG0]
    lea rsi, [rdi + PyThreadLockObject.holder]
    lea rdi, [rdi + PyThreadLockObject.sem]
    call sem_release_raw        ; err: 0 propagated directly
    leave
    ret
.tlx_fail:
    RET_NULL
    leave
    ret
END_FUNC tl_exit

;; tl_locked(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
TLL_VAL   equ 8
TLL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tl_locked, TLL_FRAME
    NO_KEYWORDS_RET "locked() takes no keyword arguments", .tll_fail
    mov rdi, [rdi + ARG0]
    lea rdi, [rdi + PyThreadLockObject.sem]
    lea rsi, [rbp - TLL_VAL]
    call sem_getvalue
    lea rax, [rel bool_true]
    cmp dword [rbp - TLL_VAL], 0
    jle .tll_have
    lea rax, [rel bool_false]
.tll_have:
    INCREF rax
    leave
    ret
.tll_fail:
    RET_NULL
    leave
    ret
END_FUNC tl_locked

;; tl_reinit(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL tl_reinit
    NO_KEYWORDS_RET "_at_fork_reinit() takes no keyword arguments", .tlri_fail
    mov rax, [rdi + ARG0]
    push rax
    sub rsp, 8
    lea rdi, [rax + PyThreadLockObject.holder]
    call lock_drop
    add rsp, 8
    pop rax
    mov dword [rax + PyThreadLockObject.guard], 0
    lea rdi, [rax + PyThreadLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    RET_NONE
    leave
    ret
.tlri_fail:
    RET_NULL
    leave
    ret
END_FUNC tl_reinit

;; ============================================================================
;; Native _thread.RLock (PyThreadRLockObject)
;; ============================================================================

;; rl_traverse(rdi = PyThreadRLockObject*) -> void
DEF_FUNC_LOCAL rl_traverse, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, rbx
    mov esi, PyThreadRLockObject_size
    extern gc_visit_subclass
    call gc_visit_subclass
    pop rbx
    leave
    ret
END_FUNC rl_traverse

;; rl_clear(rdi = PyThreadRLockObject*) -> eax = 0
;; Idempotent: called from rl_dealloc, GC, and descr_sub_dealloc.
RLC_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rl_clear, RLC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    cmp dword [rbx + PyThreadRLockObject.sem_init], 0
    je .rlc_tail
    mov dword [rbx + PyThreadRLockObject.sem_init], 0
    mov qword [rbx + PyThreadRLockObject.owner], 0
    mov qword [rbx + PyThreadRLockObject.count], 0
    lea rdi, [rbx + PyThreadRLockObject.sem]
    call sem_destroy
.rlc_tail:
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PyThreadRLockObject_size
.rlc_loop:
    cmp r13, r12
    jae .rlc_done
    mov rax, [rbx + r13]
    mov qword [rbx + r13], 0
    XDECREF_V rax, rcx
    add r13, 8
    jmp .rlc_loop
.rlc_done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_clear

;; rl_dealloc(rdi = PyThreadRLockObject*) -> void
RLD_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL rl_dealloc, RLD_FRAME
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + PyThreadRLockObject.holder]
    call lock_drop
    mov rdi, rbx
    call gc_untrack
    mov rdi, rbx
    call rl_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC rl_dealloc

;; rl_new(rdi = args, rsi = nargs) -> rax = PyThreadRLockObject* or 0
;; _thread.RLock.__new__(cls, *args, **kwargs)
;; Fails: 0
RLN_CLS   equ 8
RLN_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rl_new, RLN_FRAME
    push rbx
    push r12
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp rsi, 1
    jl .rln_no_cls
    mov rbx, [rdi + ARG0]
    V_TEST_PTR rbx, rax
    ja .rln_bad_cls
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .rln_bad_cls
    mov rdi, rbx
    lea rsi, [rel thread_rlock_type]
    call type_is_subtype
    test eax, eax
    jz .rln_not_sub

    mov [rbp - RLN_CLS], rbx
    mov rdi, rbx
    lea rsi, [rel thread_rlock_type]
    mov edx, PyThreadRLockObject_size
    call descr_alloc
    mov r12, rax
    mov dword [r12 + PyThreadRLockObject.guard], 0
    mov dword [r12 + PyThreadRLockObject.sem_init], 0
    mov qword [r12 + PyThreadRLockObject.owner], 0
    mov qword [r12 + PyThreadRLockObject.count], 0
    mov dword [r12 + PyThreadRLockObject.holder], 0
%ifdef HELGRIND
    lea rcx, [r12 + PyThreadRLockObject.holder]           ; ordered by the semaphore
    HG_DISABLE_CHECKING rcx, 4
%endif
    lea rdi, [r12 + PyThreadRLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    mov dword [r12 + PyThreadRLockObject.sem_init], 1
    lea rax, [r12 + PyThreadRLockObject.owner]
    HG_DISABLE_CHECKING rax, 16

    CMP_SYM qword [rbp - RLN_CLS], thread_rlock_type
    jne .rln_done
    mov rdi, r12
    call gc_track
.rln_done:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.rln_no_cls:
    SET_EXC exc_TypeError_type, "_thread.RLock.__new__(): not enough arguments"
    jmp .rln_fail
.rln_bad_cls:
    SET_EXC exc_TypeError_type, "_thread.RLock.__new__(X): X is not a type object"
    jmp .rln_fail
.rln_not_sub:
    SET_EXC exc_TypeError_type, "_thread.RLock.__new__(X): X is not a subtype of _thread.RLock"
.rln_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_new

;; rl_repr(rdi = PyThreadRLockObject*) -> rax = PyStrObject*
;; Fails: 0
RLR_BUF   equ 160
RLR_FRAME equ 168               ; + 1 push = 176, 16-aligned
DEF_FUNC_LOCAL rl_repr, RLR_FRAME
    push rbx
    mov rbx, rdi
    mov r9, [rbx + PyThreadRLockObject.count]
    mov r8, [rbx + PyThreadRLockObject.owner]
    lea rcx, [rel rl_s_unlocked]
    test r9, r9
    jz .rlr_have_state
    lea rcx, [rel rl_s_locked]
.rlr_have_state:
    mov rax, [rbx + PyObject.ob_type]
    mov r10, [rax + PyTypeObject.tp_name]
    ; snprintf(buf, 160, fmt, state, tp_name, owner, count, self)
    ; 7th arg (count) at [rsp+0], 8th arg (self) at [rsp+8]
    sub rsp, 16
    mov [rsp], r9
    mov [rsp + 8], rbx
    lea rdi, [rbp - RLR_BUF]
    mov esi, 160
    lea rdx, [rel rl_fmt_repr]
    mov r9, r8                  ; arg6 = owner
    mov r8, r10                 ; arg5 = tp_name
    xor eax, eax
    call snprintf wrt ..plt
    add rsp, 16
    lea rdi, [rbp - RLR_BUF]
    call str_from_cstr_heap
    pop rbx
    leave
    ret
END_FUNC rl_repr

;; rl_acquire(rdi = args, rsi = nargs) -> rax = bool or 0
;; Signature: acquire(blocking=True, timeout=-1)
;; Fails: 0
RLA_NS    equ 8
RLA_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rl_acquire, RLA_FRAME
    push rbx
    push r12
    mov rbx, [rdi + ARG0]
    lea rdx, [rbp - RLA_NS]
    call tl_parse_acquire_args
    ERR_NULL .rla_fail

    call pthread_self
    mov r12, rax
    cmp qword [rbx + PyThreadRLockObject.owner], r12
    jne .rla_take_sem
    mov rax, [rbx + PyThreadRLockObject.count]
    test rax, rax
    jz .rla_take_sem
    inc rax
    test rax, rax
    jle .rla_overflow
    mov [rbx + PyThreadRLockObject.count], rax
    lea rax, [rel bool_true]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.rla_take_sem:
    lea rdi, [rbx + PyThreadRLockObject.sem]
    mov rsi, [rbp - RLA_NS]
    call sem_acquire_ns
    ERR_NULL .rla_fail
    CMP_SYM rax, bool_true
    jne .rla_ret
    push rax
    sub rsp, 8
    lea rdi, [rbx + PyThreadRLockObject.holder]
    call lock_hold
    add rsp, 8
    pop rax
    mov [rbx + PyThreadRLockObject.owner], r12
    mov qword [rbx + PyThreadRLockObject.count], 1
.rla_ret:
    pop r12
    pop rbx
    leave
    ret
.rla_overflow:
    SET_EXC exc_OverflowError_type, "Internal lock count overflowed"
.rla_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_acquire

;; rl_release_impl(rdi = PyThreadRLockObject*) -> rax = None or 0
;; Fails: 0
RLRI_FRAME equ 8                ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL rl_release_impl, RLRI_FRAME
    push rbx
    mov rbx, rdi
    call pthread_self
    cmp qword [rbx + PyThreadRLockObject.count], 0
    je .rlr_unacq
    cmp [rbx + PyThreadRLockObject.owner], rax
    jne .rlr_unacq
    dec qword [rbx + PyThreadRLockObject.count]
    jnz .rlr_ok
    mov qword [rbx + PyThreadRLockObject.owner], 0
    lea rsi, [rbx + PyThreadRLockObject.holder]
    lea rdi, [rbx + PyThreadRLockObject.sem]
    call sem_release_raw        ; err: 0 propagated directly
    pop rbx
    leave
    ret
.rlr_ok:
    RET_NONE
    pop rbx
    leave
    ret
.rlr_unacq:
    SET_EXC exc_RuntimeError_type, "cannot release un-acquired lock"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC rl_release_impl

;; rl_release(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL rl_release
    NO_KEYWORDS_RET "release() takes no keyword arguments", .rlrel_fail
    mov rdi, [rdi + ARG0]
    call rl_release_impl        ; err: 0 propagated directly
    leave
    ret
.rlrel_fail:
    RET_NULL
    leave
    ret
END_FUNC rl_release

;; rl_exit(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL rl_exit
    NO_KEYWORDS_RET "__exit__() takes no keyword arguments", .rlx_fail
    mov rdi, [rdi + ARG0]
    call rl_release_impl        ; err: 0 propagated directly
    leave
    ret
.rlx_fail:
    RET_NULL
    leave
    ret
END_FUNC rl_exit

;; rl_release_save(rdi = args, rsi = nargs) -> rax = (count, owner) tuple or 0
;; Fails: 0
RLRS_FRAME equ 8                ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rl_release_save, RLRS_FRAME
    push rbx
    push r12
    push r13
    NO_KEYWORDS_RET "_release_save() takes no keyword arguments", .rlrs_fail
    mov rbx, [rdi + ARG0]
    mov r12, [rbx + PyThreadRLockObject.count]
    test r12, r12
    jz .rlrs_unacq
    mov r13, [rbx + PyThreadRLockObject.owner]
    mov qword [rbx + PyThreadRLockObject.count], 0
    mov qword [rbx + PyThreadRLockObject.owner], 0
    lea rsi, [rbx + PyThreadRLockObject.holder]
    lea rdi, [rbx + PyThreadRLockObject.sem]
    call sem_release_raw
    ERR_NULL .rlrs_fail
    DECREF_V rax, rcx

    mov edi, 2
    call tuple_new
    mov rbx, rax
    mov rdi, r12
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rdi, r13
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.rlrs_unacq:
    SET_EXC exc_RuntimeError_type, "cannot release un-acquired lock"
.rlrs_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_release_save

;; rl_acquire_restore(rdi = args, rsi = nargs) -> rax = None or 0
;; Signature: _acquire_restore(state) where state is a 2-sequence (count, owner).
;; Acquires underlying semaphore uninterruptibly (matching CPython's
;; PyThread_acquire_lock(lock, 1)) so Condition.wait()'s finally restores cleanly.
;; Fails: 0
RLAR_V0    equ 8
RLAR_V1    equ 16
RLAR_OWNED equ 24
RLAR_ITER  equ 32
RLAR_ERR   equ 40
RLAR_FRAME equ 40               ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL rl_acquire_restore, RLAR_FRAME
    push rbx
    push r12
    push r13
    NO_KEYWORDS_RET "_acquire_restore() takes no keyword arguments", .rlar_fail
    mov rbx, [rdi + ARG0]       ; self
    mov r12, [rdi + ARG1]       ; state
    mov qword [rbp - RLAR_OWNED], 0
    mov qword [rbp - RLAR_V0], 0
    mov qword [rbp - RLAR_V1], 0

    V_TEST_PTR r12, rax
    ja .rlar_bad_seq
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    jne .rlar_chk_list
    cmp qword [r12 + PyTupleObject.ob_size], 2
    jne .rlar_bad_len
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov rax, [rcx]
    mov [rbp - RLAR_V0], rax
    mov rax, [rcx + 8]
    mov [rbp - RLAR_V1], rax
    jmp .rlar_parse_ints

.rlar_chk_list:
    IS_TYPE rax, list_type
    jne .rlar_general_seq
    cmp qword [r12 + PyListObject.ob_size], 2
    jne .rlar_bad_len
    mov rcx, [r12 + PyListObject.ob_item]
    mov rax, [rcx]
    mov [rbp - RLAR_V0], rax
    mov rax, [rcx + 8]
    mov [rbp - RLAR_V1], rax
    jmp .rlar_parse_ints

.rlar_general_seq:
    mov rdi, r12
    call get_iterator
    ERR_NULL .rlar_bad_seq_clr
    mov [rbp - RLAR_ITER], rax
    mov qword [rbp - RLAR_OWNED], 1
    mov rdi, rax
    call call_iternext
    ERR_PENDING .rlar_cleanup_iter_fail
    test rax, rax
    jz .rlar_iter_short
    mov [rbp - RLAR_V0], rax
    mov rdi, [rbp - RLAR_ITER]
    call call_iternext
    ERR_PENDING .rlar_cleanup_iter_fail
    test rax, rax
    jz .rlar_iter_short
    mov [rbp - RLAR_V1], rax
    mov rdi, [rbp - RLAR_ITER]
    call call_iternext
    ERR_PENDING .rlar_cleanup_iter_fail
    test rax, rax
    jnz .rlar_iter_long
    mov rdi, [rbp - RLAR_ITER]
    call obj_decref
    mov qword [rbp - RLAR_ITER], 0
    jmp .rlar_parse_ints

.rlar_iter_long:
    DECREF_V rax, rcx
    mov rdi, [rbp - RLAR_ITER]
    call obj_decref
    mov qword [rbp - RLAR_ITER], 0
    jmp .rlar_cleanup_bad_len

.rlar_iter_short:
    mov rdi, [rbp - RLAR_ITER]
    call obj_decref
    mov qword [rbp - RLAR_ITER], 0
    jmp .rlar_cleanup_bad_len

.rlar_cleanup_iter_fail:
    mov rdi, [rbp - RLAR_ITER]
    call obj_decref
    jmp .rlar_cleanup_fail

.rlar_parse_ints:
    mov rdi, [rbp - RLAR_V0]
    call obj_as_index
    ERR_M1 .rlar_cleanup_fail
    mov r12, rax                ; count

    mov rdi, [rbp - RLAR_V1]
    call obj_as_index
    ERR_M1 .rlar_cleanup_fail
    mov r13, rax                ; owner

    ; Release owned items before blocking
    cmp qword [rbp - RLAR_OWNED], 0
    je .rlar_acquire
    mov rdi, [rbp - RLAR_V0]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - RLAR_V1]
    XDECREF_V rdi, rcx
    mov qword [rbp - RLAR_OWNED], 0

.rlar_acquire:
    lea rdi, [rbx + PyThreadRLockObject.sem]
    call sem_trywait
    test eax, eax
    jz .rlar_acquired
.rlar_wait:
    ALLOW_THREADS_BEGIN_WAIT
    lea rdi, [rbx + PyThreadRLockObject.sem]
    call sem_wait
    mov dword [rbp - RLAR_ERR], 0
    test eax, eax
    jz .rlar_back
    call __errno_location
    mov eax, [rax]
    mov [rbp - RLAR_ERR], eax
    mov eax, -1
.rlar_back:
    ALLOW_THREADS_END           ; rax survives
    test eax, eax
    jz .rlar_acquired
    cmp dword [rbp - RLAR_ERR], EINTR
    je .rlar_wait
    SET_EXC exc_RuntimeError_type, "couldn't acquire lock"
    jmp .rlar_fail

.rlar_acquired:
    lea rdi, [rbx + PyThreadRLockObject.holder]
    call lock_hold
    mov [rbx + PyThreadRLockObject.owner], r13
    mov [rbx + PyThreadRLockObject.count], r12
    RET_NONE
    pop r13
    pop r12
    pop rbx
    leave
    ret

.rlar_bad_seq_clr:
.rlar_bad_seq:
    SET_EXC exc_TypeError_type, "_acquire_restore() argument 1 must be 2-item sequence"
    jmp .rlar_fail
.rlar_cleanup_bad_len:
    mov rdi, [rbp - RLAR_V0]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - RLAR_V1]
    XDECREF_V rdi, rcx
.rlar_bad_len:
    SET_EXC exc_TypeError_type, "_acquire_restore() argument 1 must be sequence of length 2"
    jmp .rlar_fail
.rlar_cleanup_fail:
    cmp qword [rbp - RLAR_OWNED], 0
    je .rlar_fail
    mov rdi, [rbp - RLAR_V0]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - RLAR_V1]
    XDECREF_V rdi, rcx
.rlar_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_acquire_restore

;; rl_is_owned(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
RLIO_FRAME equ 8                ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL rl_is_owned, RLIO_FRAME
    push rbx
    NO_KEYWORDS_RET "_is_owned() takes no keyword arguments", .rlio_fail
    mov rbx, [rdi + ARG0]
    call pthread_self
    cmp qword [rbx + PyThreadRLockObject.count], 0
    je .rlio_false
    cmp [rbx + PyThreadRLockObject.owner], rax
    jne .rlio_false
    lea rax, [rel bool_true]
    INCREF rax
    pop rbx
    leave
    ret
.rlio_false:
    lea rax, [rel bool_false]
    INCREF rax
    pop rbx
    leave
    ret
.rlio_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC rl_is_owned

;; rl_recursion_count(rdi = args, rsi = nargs) -> rax = int or 0
;; Fails: 0
RLRC_FRAME equ 8                ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL rl_recursion_count, RLRC_FRAME
    push rbx
    NO_KEYWORDS_RET "_recursion_count() takes no keyword arguments", .rlrc_fail
    mov rbx, [rdi + ARG0]
    call pthread_self
    xor edi, edi
    cmp [rbx + PyThreadRLockObject.owner], rax
    jne .rlrc_conv
    mov rdi, [rbx + PyThreadRLockObject.count]
.rlrc_conv:
    call val_from_i64
    pop rbx
    leave
    ret
.rlrc_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC rl_recursion_count

;; rl_reinit(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL rl_reinit
    NO_KEYWORDS_RET "_at_fork_reinit() takes no keyword arguments", .rlrei_fail
    mov rax, [rdi + ARG0]
    push rax
    sub rsp, 8
    lea rdi, [rax + PyThreadRLockObject.holder]
    call lock_drop
    add rsp, 8
    pop rax
    mov dword [rax + PyThreadRLockObject.guard], 0
    mov dword [rax + PyThreadRLockObject.sem_init], 1
    mov qword [rax + PyThreadRLockObject.owner], 0
    mov qword [rax + PyThreadRLockObject.count], 0
    lea rdi, [rax + PyThreadRLockObject.sem]
    xor esi, esi
    mov edx, 1
    call sem_init
    RET_NONE
    leave
    ret
.rlrei_fail:
    RET_NULL
    leave
    ret
END_FUNC rl_reinit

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

    ; Initialize thread_lock_type (_thread.lock) tp_dict once
    lea rax, [rel thread_lock_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .tmc_tl_ready
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel tl_n_acquire]
    lea rdx, [rel tl_acquire]
    mov ecx, 1
    mov r8d, 3
    call add_method_to_dict_checked_kw
    mov rdi, rbx
    lea rsi, [rel tl_n_acquire_lock]
    lea rdx, [rel tl_acquire]
    mov ecx, 1
    mov r8d, 3
    call add_method_to_dict_checked_kw
    mov rdi, rbx
    lea rsi, [rel ol_n_enter]
    lea rdx, [rel tl_acquire]
    mov ecx, 1
    mov r8d, 3
    call add_method_to_dict_checked_kw
    mov rdi, rbx
    lea rsi, [rel tl_n_release]
    lea rdx, [rel tl_release]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel tl_n_release_lock]
    lea rdx, [rel tl_release]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel ol_n_exit]
    lea rdx, [rel tl_exit]
    mov ecx, 1
    mov r8d, 255
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel tl_n_locked]
    lea rdx, [rel tl_locked]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel tl_n_locked_lock]
    lea rdx, [rel tl_locked]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel ol_n_reinit]
    lea rdx, [rel tl_reinit]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    lea rdi, [rel tl_n_dunder_module]
    call str_intern_cstr
    push rax
    sub rsp, 8
    lea rdi, [rel tc_mod_thread]
    call str_from_cstr_heap
    mov rdx, rax
    add rsp, 8
    pop rsi
    mov rdi, rbx
    push rdx
    sub rsp, 8
    call dict_set_str           ; err: new type dict
    add rsp, 8
    pop rdi
    call obj_decref
    lea rax, [rel thread_lock_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    mov esi, SL_REPR
    call type_add_slots
.tmc_tl_ready:

    ; Initialize thread_rlock_type (_thread.RLock) tp_dict once
    lea rax, [rel thread_rlock_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .tmc_rl_ready
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel rl_new]
    call dict_add_new
    mov rdi, rbx
    lea rsi, [rel tl_n_acquire]
    lea rdx, [rel rl_acquire]
    mov ecx, 1
    mov r8d, 3
    call add_method_to_dict_checked_kw
    mov rdi, rbx
    lea rsi, [rel ol_n_enter]
    lea rdx, [rel rl_acquire]
    mov ecx, 1
    mov r8d, 3
    call add_method_to_dict_checked_kw
    mov rdi, rbx
    lea rsi, [rel tl_n_release]
    lea rdx, [rel rl_release]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel ol_n_exit]
    lea rdx, [rel rl_exit]
    mov ecx, 1
    mov r8d, 255
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel rl_n_is_owned]
    lea rdx, [rel rl_is_owned]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel rl_n_acquire_restore]
    lea rdx, [rel rl_acquire_restore]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel rl_n_release_save]
    lea rdx, [rel rl_release_save]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel rl_n_recursion_count]
    lea rdx, [rel rl_recursion_count]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel ol_n_reinit]
    lea rdx, [rel rl_reinit]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    lea rdi, [rel tl_n_dunder_module]
    call str_intern_cstr
    push rax
    sub rsp, 8
    lea rdi, [rel tc_mod_thread]
    call str_from_cstr_heap
    mov rdx, rax
    add rsp, 8
    pop rsi
    mov rdi, rbx
    push rdx
    sub rsp, 8
    call dict_set_str           ; err: new type dict
    add rsp, 8
    pop rdi
    call obj_decref
    lea rax, [rel thread_rlock_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    mov esi, SL_REPR
    call type_add_slots
.tmc_rl_ready:

    call thread_local_init_type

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
    MODULE_ADD_FUNC tc_sentinel_lock,  tc_n_sentinel_lock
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
    MODULE_ADD_FUNC tc_is_main_interp, tc_n_is_main_interp
    MODULE_ADD_FUNC tc_daemon_allowed, tc_n_daemon_allowed

    ; _thread.allocate_lock and its older name, and LockType
%macro ADD_ALLOCATE 1
    lea rdi, [rel tc_allocate_lock]
    lea rsi, [rel %1]
    xor edx, edx
    xor ecx, ecx
    call builtin_func_new_checked
    mov rbx, rax
    lea rdi, [rel tc_mod_thread]
    call str_from_cstr_heap
    mov [rbx + PyBuiltinObject.func_module], rax
    lea rdi, [rel %1]
    call str_intern_cstr
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str           ; err: new module dict
    mov rdi, rbx
    call obj_decref
%endmacro
    ADD_ALLOCATE tl_n_allocate_lock
    ADD_ALLOCATE tl_n_allocate

    lea rdi, [rel tl_n_LockType]
    call str_intern_cstr
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel thread_lock_type]
    call dict_set_str           ; err: new module dict

    lea rdi, [rel rl_n_RLock]
    call str_intern_cstr
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel thread_rlock_type]
    call dict_set_str           ; err: new module dict

    lea rdi, [rel tloc_n_local]
    call str_intern_cstr
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel thread_local_type]
    call dict_set_str           ; err: new module dict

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

global thread_lock_type
align 8
thread_lock_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq tl_tp_name                       ; tp_name
    dq PyThreadLockObject_size          ; tp_basicsize
    dq tl_dealloc                       ; tp_dealloc
    dq tl_repr                          ; tp_repr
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
    dq TYPE_FLAG_WEAKREF | TYPE_FLAG_IMMUTABLETYPE | TYPE_FLAG_FINAL ; tp_flags
    dq 0                                ; tp_bases
    dq 0                                ; tp_traverse
    dq 0                                ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

global thread_rlock_type
align 8
thread_rlock_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq rl_tp_name                       ; tp_name
    dq PyThreadRLockObject_size         ; tp_basicsize
    dq rl_dealloc                       ; tp_dealloc
    dq rl_repr                          ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq type_call                        ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in thread_module_create)
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_WEAKREF | TYPE_FLAG_IMMUTABLETYPE ; tp_flags
    dq 0                                ; tp_bases
    dq rl_traverse                      ; tp_traverse
    dq rl_clear                         ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

section .rodata
align 8
tl_neg_one:     dq -1.0
tl_timeout_max: dq 9223372036.0
tl_neg_tmo_max: dq -9223372036.0
tl_1e9:         dq 1000000000.0
tl_tp_name:           db "_thread.lock", 0
tl_n_dunder_module:   db "__module__", 0
rl_tp_name:           db "_thread.RLock", 0
rl_n_RLock:           db "RLock", 0
tloc_n_local:         db "_local", 0
rl_n_is_owned:        db "_is_owned", 0
rl_n_acquire_restore: db "_acquire_restore", 0
rl_n_release_save:    db "_release_save", 0
rl_n_recursion_count: db "_recursion_count", 0
rl_s_locked:          db "locked", 0
rl_s_unlocked:        db "unlocked", 0
rl_fmt_repr:          db "<%s %s object owner=%ld count=%lu at 0x%lx>", 0
tl_n_allocate_lock:   db "allocate_lock", 0
tl_n_allocate:        db "allocate", 0
tl_n_LockType:        db "LockType", 0
tl_n_acquire:         db "acquire", 0
tl_n_acquire_lock:    db "acquire_lock", 0
tl_n_release:         db "release", 0
tl_n_release_lock:    db "release_lock", 0
tl_n_locked:          db "locked", 0
tl_n_locked_lock:     db "locked_lock", 0
tl_kw_blocking:       db "blocking", 0
tl_kw_timeout:        db "timeout", 0
tl_fmt_locked:        db "<locked _thread.lock object at 0x%lx>", 0
tl_fmt_unlocked:      db "<unlocked _thread.lock object at 0x%lx>", 0
tc_name:              db "_threadcore", 0
tc_mod_thread:        db "_thread", 0
tc_n_start:           db "start", 0
tc_n_get_ident:       db "get_ident", 0
tc_n_get_native_id:   db "get_native_id", 0
tc_n_count:           db "_count", 0
tc_n_set_stack_size:  db "set_stack_size", 0
tc_n_thread_dict:     db "thread_dict", 0
tc_n_sentinel_lock:   db "sentinel_lock", 0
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
tc_n_is_main_interp:    db "is_main_interpreter", 0
tc_n_daemon_allowed:    db "daemon_threads_allowed", 0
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
