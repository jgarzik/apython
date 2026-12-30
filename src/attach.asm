; gil.asm - Free-threaded thread-state lifecycle, eval_breaker dispatch,
; STW-coordinated blocking-call detach/reattach, and fork safety.
;
; There is NO global interpreter lock (sys._is_gil_enabled() == False):
; multiple threads execute Python bytecode in parallel on separate CPU cores.
; All shared runtime state is protected by per-object/subsystem leaf futex
; locks (src/sync.asm) and biased reference counting (BRC).
;
; ALLOW_THREADS_BEGIN/END (rt_detach_if_threaded/rt_attach_if_threaded) and BLOCKING_CALL
; (rt_blocking_call) mark threads as TS_STATE_DETACHED around blocking
; syscalls and long native C calls so Stop-The-World (STW) GC, fork(), and
; interpreter shutdown never wait on a blocked thread.
;
; Until a second thread or foreign callback closure is admitted (rt_threaded ==
; 0), detach/reattach are immediate single-branch no-ops.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"


extern pause
extern mallopt
extern pthread_self
extern pthread_key_create
extern pthread_setspecific
extern rt_tstate_key
extern fork
extern __errno_location
extern thread_running_reset
extern signal_run_pending
extern rt_threaded
extern rt_mutex_lock
extern rt_mutex_unlock
extern rt_detach
extern rt_reattach
extern stw_safepoint
extern stw_stop_world
extern stw_start_world
extern stw_notify_unlink
extern stw_reset_after_fork
extern brc_register_thread
extern brc_reset_after_fork
extern alloc_fork_prepare
extern alloc_fork_done
extern alloc_reset_after_fork
extern tracemalloc_fork_prepare
extern tracemalloc_fork_done
extern faultdump_thread_exit, faultdump_after_fork, faulthandler_after_fork
extern faulthandler_install_altstack
extern systrace_after_fork_child
extern perf_after_fork_child
extern perf_active
extern weakref_reset_after_fork
extern gc_reset_after_fork
extern gc_fork_collect_peers
extern subclass_reset_after_fork
extern type_lock
extern ap_exited_live

section .data
align 64
; The dispatch loop's checkpoints test this one word against zero.  Bits are
; EB_* (attach.inc): EB_SIGNAL, EB_STOP_WORLD, EB_BRC_MERGE.  Isolated on its own
; 64-byte cache line so signal/STW/BRC writes never false-share read-mostly
; interpreter globals or tstate_list_head.
global eval_breaker
eval_breaker:       dq 0
                    times 56 db 0

align 8

; Kept for sys.getswitchinterval / sys.setswitchinterval API compatibility.
global rt_switch_interval_ns
rt_switch_interval_ns:    dq 5000000

global rt_finalizing
rt_finalizing:     dq 0        ; the main thread is shutting down

; The thread whose tstate handles signals and owns shutdown.  Updated on fork.
global tstate_main_ptr
tstate_main_ptr:    dq 0

; Every live ThreadState, newest first, linked through ts_next / ts_prev.
; Protected by tstate_list_lock (32-bit futex).
global tstate_list_head
tstate_list_head:   dq 0
global tstate_list_lock
tstate_list_lock:   dd 0
                    dd 0
; Thread-count and startup/foreign-pin counters (protected by tstate_list_lock).
; When tstate_count drops back to 1 with zero threads starting and zero foreign
; callback pins, tstate_unlink raises EB_UNLATCH_THREADING so the sole thread
; clears rt_threaded at its next eval safepoint.
tstate_count:         dq 1
rt_thread_starting:   dq 0
rt_foreign_pin_count: dq 0

; Monotonic fork generation counter (incremented in every forked child) and a
; futex serializing lazy post-fork reinit of internal stand-in locks.
global rt_fork_gen
rt_fork_gen:        dq 0
global rt_fork_reinit_lock
rt_fork_reinit_lock: dd 0
                    dd 0

section .text

;; ============================================================================
;; rt_init() -> nothing
;;
;; Called once by main after tstate_install: registers the main thread with
;; ts_tid = 1, ts_state = TS_STATE_ATTACHED, and bounds glibc malloc arenas
;; to 8 so high thread counts stay within virtual-memory limits while still
;; allowing parallel libc allocations.
;; ============================================================================
M_ARENA_MAX equ -8
DEF_FUNC rt_init
    mov edi, M_ARENA_MAX
    mov esi, 8
    call mallopt
    call pthread_self
    mov [gs:ThreadState.ts_ident], rax
    mov eax, SYS_gettid
    syscall
    mov [gs:ThreadState.ts_native_id], rax
    mov rax, [gs:ThreadState.ts_self]
    mov dword [rax + ThreadState.ts_tid], 1
    mov dword [rax + ThreadState.ts_state], TS_STATE_ATTACHED
    mov [rel tstate_main_ptr], rax
    mov [rel tstate_list_head], rax
    mov rdi, rax
    call brc_register_thread
    lea rdi, [rel rt_tstate_key]
    xor esi, esi
    call pthread_key_create
    mov edi, [rel rt_tstate_key]
    mov rsi, [gs:ThreadState.ts_self]
    call pthread_setspecific
    call faulthandler_install_altstack
    leave
    ret
END_FUNC rt_init

;; ============================================================================
;; rt_begin_thread_start() -> nothing
;;
;; Mark a thread startup in progress and enable threading under tstate_list_lock
;; so concurrent unlatching cannot clear rt_threaded before tstate_link_started.
;; ============================================================================
global rt_begin_thread_start
DEF_FUNC rt_begin_thread_start
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    inc qword [rel rt_thread_starting]
    extern rt_enable_threading
    call rt_enable_threading
    lock and qword [rel eval_breaker], ~EB_UNLATCH_THREADING
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    leave
    ret
END_FUNC rt_begin_thread_start

;; ============================================================================
;; rt_cancel_thread_start() -> nothing
;;
;; Undo rt_begin_thread_start when pthread_create fails, raising
;; EB_UNLATCH_THREADING if this thread is again the sole thread.
;; ============================================================================
global rt_cancel_thread_start
DEF_FUNC rt_cancel_thread_start
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    dec qword [rel rt_thread_starting]
    cmp qword [rel tstate_count], 1
    jne .rcts_unlock
    cmp qword [rel rt_thread_starting], 0
    jne .rcts_unlock
    cmp qword [rel rt_foreign_pin_count], 0
    jne .rcts_unlock
    cmp byte [rel rt_threaded], 0
    je .rcts_unlock
    lock or qword [rel eval_breaker], EB_UNLATCH_THREADING
.rcts_unlock:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    leave
    ret
END_FUNC rt_cancel_thread_start

;; ============================================================================
;; rt_pin_threading() -> nothing
;;
;; Permanently enable concurrent mode when a ctypes callback closure is exposed
;; to native C code that may invoke it from a foreign pthread at any time.
;; ============================================================================
global rt_pin_threading
DEF_FUNC rt_pin_threading
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    inc qword [rel rt_foreign_pin_count]
    call rt_enable_threading
    lock and qword [rel eval_breaker], ~EB_UNLATCH_THREADING
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    leave
    ret
END_FUNC rt_pin_threading

;; ============================================================================
;; tstate_link() -> nothing
;;
;; Put the calling thread's ThreadState at the head of tstate_list_head.
;; ============================================================================
DEF_FUNC tstate_link
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov rax, [gs:ThreadState.ts_self]
    mov rcx, [rel tstate_list_head]
    mov [rax + ThreadState.ts_next], rcx
    mov qword [rax + ThreadState.ts_prev], 0
    test rcx, rcx
    jz .tl_head
    mov [rcx + ThreadState.ts_prev], rax
.tl_head:
    mov [rel tstate_list_head], rax
    movzx ecx, byte [rel perf_active]
    or [rax + ThreadState.systrace_any], rcx
    mov ecx, [rax + ThreadState.ts_tid]
    cmp ecx, RT_TID_REVOKED_CAP
    jae .tl_no_rev
    extern rt_tid_revoked
    lea rdx, [rel rt_tid_revoked]
    mov byte [rdx + rcx], 0
.tl_no_rev:
    inc qword [rel tstate_count]
    lock and qword [rel eval_breaker], ~EB_UNLATCH_THREADING
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    leave
    ret
END_FUNC tstate_link

;; ============================================================================
;; tstate_link_started() -> nothing
;;
;; Same as tstate_link, atomically transferring one count from
;; rt_thread_starting to tstate_count under tstate_list_lock.
;; ============================================================================
global tstate_link_started
DEF_FUNC tstate_link_started
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov rax, [gs:ThreadState.ts_self]
    mov rcx, [rel tstate_list_head]
    mov [rax + ThreadState.ts_next], rcx
    mov qword [rax + ThreadState.ts_prev], 0
    test rcx, rcx
    jz .tls_head
    mov [rcx + ThreadState.ts_prev], rax
.tls_head:
    mov [rel tstate_list_head], rax
    movzx ecx, byte [rel perf_active]
    or [rax + ThreadState.systrace_any], rcx
    mov ecx, [rax + ThreadState.ts_tid]
    cmp ecx, RT_TID_REVOKED_CAP
    jae .tls_no_rev
    lea rdx, [rel rt_tid_revoked]
    mov byte [rdx + rcx], 0
.tls_no_rev:
    inc qword [rel tstate_count]
    dec qword [rel rt_thread_starting]
    lock and qword [rel eval_breaker], ~EB_UNLATCH_THREADING
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    leave
    ret
END_FUNC tstate_link_started

;; ============================================================================
;; tstate_unlink() -> nothing
;;
;; Remove calling thread's ThreadState, fold residual ts_alloc_live delta into
;; ap_exited_live, and notify any waiting STW coordinator under tstate_list_lock.
;; ============================================================================
DEF_FUNC tstate_unlink
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov rdi, [gs:ThreadState.ts_self]
    call faultdump_thread_exit
    mov rax, [gs:ThreadState.ts_self]
    mov rcx, [rax + ThreadState.ts_next]
    mov rdx, [rax + ThreadState.ts_prev]
    test rdx, rdx
    jz .tu_was_head
    mov [rdx + ThreadState.ts_next], rcx
    jmp .tu_next
.tu_was_head:
    mov [rel tstate_list_head], rcx
.tu_next:
    test rcx, rcx
    jz .tu_done
    mov [rcx + ThreadState.ts_prev], rdx
.tu_done:
    mov qword [rax + ThreadState.ts_next], 0
    mov qword [rax + ThreadState.ts_prev], 0
    mov rdx, [rax + ThreadState.ts_alloc_live]
    mov qword [rax + ThreadState.ts_alloc_live], 0
    add [rel ap_exited_live], rdx
    mov rdi, rax
    call stw_notify_unlink
    dec qword [rel tstate_count]
    cmp qword [rel tstate_count], 1
    jne .tu_unlock
    cmp qword [rel rt_thread_starting], 0
    jne .tu_unlock
    cmp qword [rel rt_foreign_pin_count], 0
    jne .tu_unlock
    cmp byte [rel rt_threaded], 0
    je .tu_unlock
    lock or qword [rel eval_breaker], EB_UNLATCH_THREADING
.tu_unlock:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    leave
    ret
END_FUNC tstate_unlink

;; ============================================================================
;; rt_try_unlatch_threading() -> nothing
;;
;; Called at a VM eval safepoint (zero leaf locks or IC read locks held) when
;; EB_UNLATCH_THREADING is raised.  Flushes any remaining QSBR/BRC queues, then
;; rechecks under tstate_list_lock that this thread is the sole thread with no
;; threads starting or foreign callbacks pinned, and clears rt_threaded = 0.
;; ============================================================================
DEF_FUNC_LOCAL rt_try_unlatch_threading, 16 ; + 2 pushes (rbx, r12) = 32, 16-aligned
    push rbx
    push r12
.rtut_retry:
    lock and qword [rel eval_breaker], ~EB_UNLATCH_THREADING
    extern ic_qsbr_flush
    call ic_qsbr_flush
    ; Unlatching needs the queue empty, and merging waits for this thread's
    ; Python locks; releasing the last one raises the bit again.
    call brc_drain_if_safe
    cmp qword [gs:ThreadState.ts_brc_len], 0
    je .rtut_drained
    extern brc_locks_held
    call brc_locks_held
    test rax, rax
    jg .rtut_done
.rtut_drained:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    cmp qword [rel tstate_count], 1
    jne .rtut_unlock
    cmp qword [rel rt_thread_starting], 0
    jne .rtut_unlock
    cmp qword [rel rt_foreign_pin_count], 0
    jne .rtut_unlock
    cmp byte [rel rt_threaded], 0
    je .rtut_unlock
    ; If a __del__ during flush retired or queued more objects, drain once more.
    cmp qword [gs:ThreadState.ts_qsbr_len], 0
    jne .rtut_redrain
    cmp qword [gs:ThreadState.ts_brc_len], 0
    jne .rtut_redrain
    ; Demote all sharded-RC objects back to owner-local RC and clear
    ; rt_threaded = 0 BEFORE releasing tstate_list_lock and dropping drained
    ; rc_promote_buf refs, so foreign-owned callables cannot re-enqueue.
    extern sharded_rc_demote_all_single
    call sharded_rc_demote_all_single
    mov rbx, rax
    mov r12, rdx
    mov eax, [gs:ThreadState.ts_tid]
    mov [gs:ThreadState.ts_bias_match], rax
    mov dword [gs:ThreadState.ts_mutex_init], 0
    mov dword [gs:ThreadState.ts_revoke_count], 0
    cmp eax, RT_TID_REVOKED_CAP
    jae .rtut_no_rev
    lea rdx, [rel rt_tid_revoked]
    mov byte [rdx + rax], 0
.rtut_no_rev:
    xor eax, eax
    xchg [rel rt_threaded], al
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    test r12, r12
    jz .rtut_done
    mov rdi, rbx
    mov rsi, r12
    extern ic_qsbr_decref_buf
    call ic_qsbr_decref_buf
.rtut_done:
    pop r12
    pop rbx
    leave
    ret
.rtut_unlock:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    pop r12
    pop rbx
    leave
    ret
.rtut_redrain:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    jmp .rtut_retry
END_FUNC rt_try_unlatch_threading

;; ============================================================================
;; rt_attach() -> nothing
;;
;; Attach the calling thread to the free-threaded runtime (blocking if a STW
;; pause is active, or parking permanently if shutdown is in progress).
;; ============================================================================
DEF_FUNC_BARE rt_attach
    cmp qword [rel rt_finalizing], 0
    je rt_reattach
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    je rt_reattach
    sub rsp, 8                  ; DEF_FUNC_BARE enters at 8 mod 16; align pause@plt
.gt_park:
    call pause
    jmp .gt_park
END_FUNC rt_attach

;; ============================================================================
;; rt_detach_if_threaded() -> nothing
;;
;; ALLOW_THREADS_BEGIN: detach before a blocking call so STW pauses do not
;; wait for this thread.  No-op while rt_threaded == 0 or main is shutting down.
;; ============================================================================
DEF_FUNC_BARE rt_detach_if_threaded
    cmp byte [rel rt_threaded], 0
    je .gr_out
    cmp qword [rel rt_finalizing], 0
    je rt_detach
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne rt_detach
.gr_out:
    ret
END_FUNC rt_detach_if_threaded

;; ============================================================================
;; rt_attach_if_threaded() -> nothing; rax and rdx are preserved
;;
;; ALLOW_THREADS_END: reattach after a blocking call (waiting out any active
;; STW pause, or parking permanently if shutdown began while detached).
;; ============================================================================
GA_RAX   equ 8
GA_RDX   equ 16
GA_FRAME equ 16                 ; + 0 pushes = 16, 16-aligned
DEF_FUNC rt_attach_if_threaded, GA_FRAME
    cmp qword [rel rt_finalizing], 0
    je .ga_not_fin
    mov rcx, [gs:ThreadState.ts_self]
    cmp rcx, [rel tstate_main_ptr]
    je .ga_out
.ga_park:
    call pause
    jmp .ga_park
.ga_not_fin:
    cmp byte [rel rt_threaded], 0
    je .ga_out
.ga_attach:
    mov [rbp - GA_RAX], rax
    mov [rbp - GA_RDX], rdx
    call rt_reattach
    mov rax, [rbp - GA_RAX]
    mov rdx, [rbp - GA_RDX]
.ga_out:
    leave
    ret
END_FUNC rt_attach_if_threaded

;; ============================================================================
;; eval_breaker_slow() -> eax = 1 when a signal handler raised or memory ran
;;   out, else 0
;;
;; Where CHECK_EVAL_SIGNALS lands when eval_breaker is non-zero:
;;   1. EB_STOP_WORLD: park at STW safepoint (GC / fork / shutdown).
;;      EB_NO_MEMORY: raise the MemoryError that ap_malloc could not.
;;   2. EB_SIGNAL: run pending signal handlers on the main thread only
;;      (worker threads never yield or block for signals).
;;   3. EB_BRC_MERGE: drain this thread's remote BRC merge queue.
;;   4. EB_GC_COLLECT: collect garbage, with zero leaf locks held.
;; ============================================================================
DEF_FUNC eval_breaker_slow
    test qword [rel eval_breaker], EB_STOP_WORLD
    jz .ebs_signals
    call stw_safepoint
.ebs_signals:
    test qword [gs:ThreadState.ts_eval_breaker], EB_NO_MEMORY
    jnz .ebs_no_memory
    test qword [gs:ThreadState.ts_eval_breaker], EB_LOW_MEMORY
    jz .ebs_memory_ok
    extern ap_reserve_poll
    call ap_reserve_poll
.ebs_memory_ok:
    test qword [rel eval_breaker], EB_SIGNAL
    jz .ebs_brc
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .ebs_brc
    leave
    jmp signal_run_pending
.ebs_brc:
    test qword [gs:ThreadState.ts_eval_breaker], EB_BRC_MERGE
    jz .ebs_gc
    extern brc_drain_if_safe
    call brc_drain_if_safe
.ebs_gc:
    test qword [gs:ThreadState.ts_eval_breaker], EB_GC_COLLECT
    jz .ebs_unlatch
    lock and qword [gs:ThreadState.ts_eval_breaker], ~EB_GC_COLLECT
    extern gc_collect_auto
    call gc_collect_auto
.ebs_unlatch:
    test qword [rel eval_breaker], EB_RC_PROMOTE
    jz .ebs_check_unlatch
    extern rc_promote_pending_stw
    call rc_promote_pending_stw
.ebs_check_unlatch:
    test qword [rel eval_breaker], EB_UNLATCH_THREADING
    jz .ebs_none
    call rt_try_unlatch_threading
.ebs_none:
    xor eax, eax
    leave
    ret
.ebs_no_memory:
    lock and qword [gs:ThreadState.ts_eval_breaker], ~EB_NO_MEMORY
    extern exc_MemoryError_type
    SET_EXC exc_MemoryError_type, ""
    mov eax, 1
    leave
    ret
END_FUNC eval_breaker_slow

;; ============================================================================
;; rt_fork() -> rax = the child's pid, 0 in the child, or -errno
;;
;; When threaded, pauses all other Python threads via stw_stop_world() before
;; calling glibc fork() so no runtime leaf futex is held across fork().
;; Resumes the world in the parent; resets single-threaded runtime state in
;; the child.
;; ============================================================================
GF_PID   equ 8
GF_STW   equ 16                 ; 1 if we called stw_stop_world before fork
GF_ERR   equ 24                 ; saved -errno on fork failure
GF_SBUF  equ 32                 ; sharded_rc_sync_stw dead buf
GF_SLEN  equ 40                 ; sharded_rc_sync_stw dead len
GF_FRAME equ 48                 ; + 0 pushes = 48, 16-aligned
DEF_FUNC rt_fork, GF_FRAME
    mov qword [rbp - GF_STW], 0
    mov qword [rbp - GF_SBUF], 0
    mov qword [rbp - GF_SLEN], 0
    cmp byte [rel rt_threaded], 0
    je .gf_do_fork
    call stw_stop_world
    mov qword [rbp - GF_STW], 1
    extern sharded_rc_sync_stw
    call sharded_rc_sync_stw
    mov [rbp - GF_SBUF], rax
    mov [rbp - GF_SLEN], rdx
.gf_do_fork:
    call tracemalloc_fork_prepare
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    call alloc_fork_prepare
    call fork
    mov [rbp - GF_PID], rax
    test eax, eax
    jz .gf_child
    ; Parent (success or error): release fork-prepared locks in reverse order.
    call alloc_fork_done
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    call tracemalloc_fork_done
    mov rax, [rbp - GF_PID]
    test eax, eax
    jns .gf_parent_ok
    call __errno_location
    mov eax, [rax]
    neg rax
    mov [rbp - GF_ERR], rax
    cmp qword [rbp - GF_STW], 0
    je .gf_err_ret
    call stw_start_world
    mov rdi, [rbp - GF_SBUF]
    mov rsi, [rbp - GF_SLEN]
    call ic_qsbr_decref_buf
.gf_err_ret:
    mov rax, [rbp - GF_ERR]
    leave
    ret

.gf_parent_ok:
    cmp qword [rbp - GF_STW], 0
    je .gf_out
    call stw_start_world
    mov rdi, [rbp - GF_SBUF]
    mov rsi, [rbp - GF_SLEN]
    call ic_qsbr_decref_buf
.gf_out:
    mov rax, [rbp - GF_PID]
    leave
    ret

.gf_child:
    inc qword [rel rt_fork_gen]
    mov dword [rel rt_fork_reinit_lock], 0
    mov rdi, [gs:ThreadState.ts_self]
    call gc_fork_collect_peers
    mov rax, [gs:ThreadState.ts_self]
    mov dword [rax + ThreadState.ts_state], TS_STATE_ATTACHED
    mov [rel tstate_list_head], rax
    mov dword [rel tstate_list_lock], 0
    mov qword [rel tstate_count], 1
    mov qword [rel rt_thread_starting], 0
    mov qword [rel rt_foreign_pin_count], 0
    lock and qword [rel eval_breaker], ~EB_UNLATCH_THREADING
    mov qword [rax + ThreadState.ts_next], 0
    mov qword [rax + ThreadState.ts_prev], 0
    mov dword [rel type_lock], 0
    mov eax, SYS_gettid
    syscall
    mov [gs:ThreadState.ts_native_id], rax
    ; Run every registered post-fork subsystem reset in table order.
    push rbx
    sub rsp, 8
    lea rbx, [rel rt_fork_reset_table]
.gf_reset_loop:
    mov rax, [rbx]
    test rax, rax
    jz .gf_reset_done
    mov rdi, [gs:ThreadState.ts_self]
    call rax
    add rbx, 8
    jmp .gf_reset_loop
.gf_reset_done:
    add rsp, 8
    pop rbx

    ; The surviving thread becomes the child's main thread, preserving its
    ; signal mask as POSIX fork() specifies.
    mov rax, [gs:ThreadState.ts_self]
    mov [rel tstate_main_ptr], rax
.gf_child_done:
    xor eax, eax
    leave
    ret
END_FUNC rt_fork

section .rodata
align 8
extern monitoring_after_fork_child
extern sharded_rc_reset_after_fork
extern interp_reset_after_fork
extern xx_reset_after_fork
extern xxch_reset_after_fork
; Ordered table of post-fork child reset hooks.  Every hook receives
; rdi = surviving ThreadState* (ignored by zero-arg hooks).
rt_fork_reset_table:
    dq alloc_reset_after_fork
    dq tracemalloc_fork_done
    dq thread_running_reset
    dq systrace_after_fork_child
    dq perf_after_fork_child
    dq monitoring_after_fork_child
    dq brc_reset_after_fork
    dq sharded_rc_reset_after_fork
    dq weakref_reset_after_fork
    dq stw_reset_after_fork
    dq gc_reset_after_fork
    dq subclass_reset_after_fork
    dq interp_reset_after_fork
    dq xx_reset_after_fork
    dq xxch_reset_after_fork
    dq faultdump_after_fork
    dq faulthandler_after_fork
    dq 0

section .text

;; ============================================================================
;; rt_blocking_call(rax = function, rdi..r9 = args) -> rax, rdx
;;
;; BLOCKING_CALL (attach.inc): detach around a blocking native syscall wrapper
;; when rt_threaded != 0.  Single-threaded: one branch + tail jump.
;; ============================================================================
GBC_FN    equ 8
GBC_ARGS  equ 56                ; six words, rdi lowest
GBC_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_BARE rt_blocking_call
    cmp byte [rel rt_threaded], 0
    je .gbc_direct
    cmp qword [rel rt_finalizing], 0
    je .gbc_detach
    mov r10, [gs:ThreadState.ts_self]
    cmp r10, [rel tstate_main_ptr]
    je .gbc_direct
.gbc_detach:
    push rbp
    mov rbp, rsp
    sub rsp, GBC_FRAME
    mov [rbp - GBC_FN], rax
    mov [rbp - GBC_ARGS], rdi
    mov [rbp - GBC_ARGS + 8], rsi
    mov [rbp - GBC_ARGS + 16], rdx
    mov [rbp - GBC_ARGS + 24], rcx
    mov [rbp - GBC_ARGS + 32], r8
    mov [rbp - GBC_ARGS + 40], r9
    call rt_detach
    mov rdi, [rbp - GBC_ARGS]
    mov rsi, [rbp - GBC_ARGS + 8]
    mov rdx, [rbp - GBC_ARGS + 16]
    mov rcx, [rbp - GBC_ARGS + 24]
    mov r8, [rbp - GBC_ARGS + 32]
    mov r9, [rbp - GBC_ARGS + 40]
    call [rbp - GBC_FN]
    mov [rbp - GBC_ARGS], rax
    mov [rbp - GBC_ARGS + 8], rdx
    call rt_attach
    mov rax, [rbp - GBC_ARGS]
    mov rdx, [rbp - GBC_ARGS + 8]
    leave
    ret
.gbc_direct:
    jmp rax
END_FUNC rt_blocking_call

;; ============================================================================
;; rt_blocking_wait_call(rax = fn, args as for fn) -> rax, rdx = fn's result
;;
;; rt_blocking_call for BLOCKING_WAIT_CALL: merges this thread's queued objects
;; before it detaches (brc_wait_detach).
;; ============================================================================
global rt_blocking_wait_call
DEF_FUNC_BARE rt_blocking_wait_call
    cmp byte [rel rt_threaded], 0
    je .gbw_direct
    cmp qword [rel rt_finalizing], 0
    je .gbw_detach
    mov r10, [gs:ThreadState.ts_self]
    cmp r10, [rel tstate_main_ptr]
    je .gbw_direct
.gbw_detach:
    push rbp
    mov rbp, rsp
    sub rsp, GBC_FRAME
    mov [rbp - GBC_FN], rax
    mov [rbp - GBC_ARGS], rdi
    mov [rbp - GBC_ARGS + 8], rsi
    mov [rbp - GBC_ARGS + 16], rdx
    mov [rbp - GBC_ARGS + 24], rcx
    mov [rbp - GBC_ARGS + 32], r8
    mov [rbp - GBC_ARGS + 40], r9
    extern brc_wait_detach
    call brc_wait_detach
    mov rdi, [rbp - GBC_ARGS]
    mov rsi, [rbp - GBC_ARGS + 8]
    mov rdx, [rbp - GBC_ARGS + 16]
    mov rcx, [rbp - GBC_ARGS + 24]
    mov r8, [rbp - GBC_ARGS + 32]
    mov r9, [rbp - GBC_ARGS + 40]
    call [rbp - GBC_FN]
    mov [rbp - GBC_ARGS], rax
    mov [rbp - GBC_ARGS + 8], rdx
    call rt_attach
    mov rax, [rbp - GBC_ARGS]
    mov rdx, [rbp - GBC_ARGS + 8]
    leave
    ret
.gbw_direct:
    jmp rax
END_FUNC rt_blocking_wait_call

;; ============================================================================
;; rt_is_multithreaded() -> eax = 1 if more than one thread exists or is
;;   starting, else 0.
;; ============================================================================
global rt_is_multithreaded
DEF_FUNC rt_is_multithreaded, 8         ; + 1 push = 16, 16-aligned
    push rbx
    cmp byte [rel rt_threaded], 0
    je .rim_single
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    xor ebx, ebx
    cmp qword [rel tstate_count], 1
    jg .rim_multi
    cmp qword [rel rt_thread_starting], 0
    jle .rim_unlock
.rim_multi:
    mov ebx, 1
.rim_unlock:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    mov eax, ebx
    pop rbx
    leave
    ret
.rim_single:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC rt_is_multithreaded
