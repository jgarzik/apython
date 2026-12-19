; gc.asm - Cycle-collecting garbage collector for apython
; CPython 3.12 compatible generational GC with 8-shard tracking and
; 2-phase Stop-The-World (STW) collection.
;
; Three generations: gen0 (young), gen1, gen2 (old).
; Tracking lists are sharded across 8 cache-line-padded shards (selected by
; ts_tid & 7).  Every GC-allocated PyGC_Head is at least 8-byte aligned (note:
; ap_malloc size class 40 is 8-byte aligned, NOT 16-byte aligned), so the low
; 3 bits of PyGC_Head.gc_next store the owning shard index (0..7).
;
; gc_collect_gen uses a 2-phase STW protocol:
;   - STW Phase A: drain all threads' BRC queues, merge gen 0..gen across all
;     8 shards, run reachability (Phases 1-4), promote reachable objects to
;     shard 0's target generation, snapshot unreachable objects (taking a temp
;     +1 ref, unlinking them while preserving GC_PREV_MASK_FINALIZED, and
;     detaching weakrefs via weakref_detach_for), then resume the world.
;   - Unlocked: DECREF deferred BRC dead objects, invoke weakref callbacks,
;     and run PEP 442 finalizers.
;   - STW Phase B (only if any finalizer ran): drain BRC queues, re-check
;     reachability (accounting for our temp +1 ref), promote resurrected
;     objects, resume the world, and drop temp refs on resurrected objects.
;   - Unlocked Phase 5: run tp_clear on remaining unreachable objects, re-track
;     any survivors (refcount > 1) under shard 0's lock, and drop temp +1 refs.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"
%include "attach.inc"

extern ap_malloc
extern ap_free
extern malloc
extern realloc
extern free
extern fatal_error
extern obj_decref
extern obj_get_refcount
extern obj_call_finalizer
extern sys_write
extern list_append
extern dict_new
extern dict_set_str
extern str_from_cstr_heap
extern val_from_i64
extern obj_call_n
extern traceback_print_unraisable
extern exc_fetch
extern async_gen_type
extern gen_type
extern coro_type
extern gen_gc_finalize
extern weakref_live
extern weakref_detach_for_gc
extern weakref_trash_clear
extern weakref_run_callbacks
extern rt_threaded
extern rt_mutex_lock
extern rt_mutex_unlock
extern stw_stop_world
extern stw_start_world
extern brc_drain_all_stw
extern tstate_list_head
extern tstate_list_lock

GC_NSHARDS      equ 4
GC_SHARD_MASK   equ 3
GC_TAG_LOCAL    equ 7
GC_SHARD_STRIDE equ 64
GC_NEXT_MASK    equ ~7

; Offsets within each 64-byte cache-line-padded shard in gc_shards[8]
GCS_GEN0        equ 0           ; 16B PyGC_Head sentinel
GCS_GEN1        equ 16          ; 16B PyGC_Head sentinel
GCS_GEN2        equ 32          ; 16B PyGC_Head sentinel
GCS_LOCK        equ 48          ; 4B futex lock (+ 4B pad)
GCS_COUNT       equ 56          ; 8B gen0 allocation count

;; ============================================================================
;; GC data (DATA)
;; ============================================================================
section .data

; 8 cache-line-padded GC tracking shards.  gc_shards is 64-byte aligned, so
; every sentinel address has low 3 bits == 0; adding +s encodes shard tag s
; in the low 3 bits of gc_next identically to bitwise OR.
align 64
gc_shards:
%assign _s 0
%rep GC_NSHARDS
    ; gen0 sentinel
    dq gc_shards + _s * GC_SHARD_STRIDE + GCS_GEN0 + _s
    dq gc_shards + _s * GC_SHARD_STRIDE + GCS_GEN0
    ; gen1 sentinel
    dq gc_shards + _s * GC_SHARD_STRIDE + GCS_GEN1 + _s
    dq gc_shards + _s * GC_SHARD_STRIDE + GCS_GEN1
    ; gen2 sentinel
    dq gc_shards + _s * GC_SHARD_STRIDE + GCS_GEN2 + _s
    dq gc_shards + _s * GC_SHARD_STRIDE + GCS_GEN2
    ; futex lock + pad + gen0_count
    dd 0
    dd 0
    dq 0
%assign _s _s + 1
%endrep

align 8
global gc_gen0_threshold
gc_gen0_threshold: dq 700
global gc_gen1_threshold
gc_gen1_threshold: dq 10
global gc_gen1_collections
gc_gen1_collections: dq 0
global gc_gen2_threshold
gc_gen2_threshold: dq 10
global gc_gen2_collections
gc_gen2_collections: dq 0

; GC state
global gc_enabled
gc_enabled:     dq 1

; The gc.set_debug() flags, and the gc.garbage list the SAVEALL one needs.
global gc_debug
gc_debug:       dq 0
global gc_garbage_list
gc_garbage_list: dq 0
global gc_callbacks_list
gc_callbacks_list: dq 0
; Three counters per generation -- collections, collected, uncollectable --
; which is what gc.get_stats() answers with.
global gc_stat_counters
gc_stat_counters: times 9 dq 0

global gc_collecting        ; reentrancy + mutual-exclusion guard for collection
gc_collecting:  dq 0

gc_reachable_sentinel: dq 0 ; set by gc_collect_gen before phase 4 / res4

; Permanent generation list (gc.freeze() / gc.unfreeze() / gc.get_freeze_count()).
; Tag 0, owned by gc_shards[0].GCS_LOCK so gc_untrack() on a frozen object
; unlinks it under shard 0's lock automatically.
align 16
gc_permanent_head:
    dq gc_permanent_head
    dq gc_permanent_head

section .text

;; ============================================================================
;; gc_get_gen0_count() -> rax = total gen0 count across shared shards and threads
;; ============================================================================
global gc_get_gen0_count
DEF_FUNC gc_get_gen0_count
    push rbx
    sub rsp, 8                          ; + 1 push = 16, 16-aligned
    lea rcx, [rel gc_shards]
    xor ebx, ebx
    xor edx, edx
.ggc_loop:
%ifdef HELGRIND
    lea r8, [rcx + GCS_COUNT]
    HG_DISABLE_CHECKING r8, 8
%endif
    add rbx, [rcx + GCS_COUNT]
    add rcx, GC_SHARD_STRIDE
    inc edx
    cmp edx, GC_NSHARDS
    jb .ggc_loop

    cmp byte [rel rt_threaded], 0
    jne .ggc_mt
    add rbx, [gs:ThreadState.ts_gen0_count]
    jmp .ggc_ret
.ggc_mt:
    RT_LOCK_GATED tstate_list_lock
    mov rcx, [rel tstate_list_head]
.ggc_ts_loop:
    test rcx, rcx
    jz .ggc_ts_done
%ifdef HELGRIND
    lea r8, [rcx + ThreadState.ts_gen0_count]
    HG_DISABLE_CHECKING r8, 8
%endif
    add rbx, [rcx + ThreadState.ts_gen0_count]
    mov rcx, [rcx + ThreadState.ts_next]
    jmp .ggc_ts_loop
.ggc_ts_done:
    RT_UNLOCK_GATED tstate_list_lock
.ggc_ret:
    mov rax, rbx
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC gc_get_gen0_count

;; ============================================================================
;; gc_splice_local_to_shard0(rdi = ThreadState* ts) -> nothing
;; Caller holds gc_shards[0].GCS_LOCK (or STW / fork child).
;; Moves all nodes from ts->ts_gen0 into gc_shards[0].GCS_GEN0, retagging each
;; node's gc_next from GC_TAG_LOCAL (7) to tag 0, and folds ts_gen0_count into
;; gc_shards[0].GCS_COUNT.
;; ============================================================================
DEF_FUNC_BARE_LOCAL gc_splice_local_to_shard0
    lea rax, [rdi + ThreadState.ts_gen0]
    mov r8, [rax + PyGC_Head.gc_next]
    and r8, GC_NEXT_MASK
    cmp r8, rax
    je .gsl_cnt

    ; Retag every node in ts->ts_gen0 to tag 0 before splicing into shard 0.
    mov r9, r8
.gsl_retag:
    mov r10, [r9 + PyGC_Head.gc_next]
    and r10, GC_NEXT_MASK
    cmp r10, rax
    je .gsl_retag_tail
    mov [r9 + PyGC_Head.gc_next], r10
    mov r9, r10
    jmp .gsl_retag
.gsl_retag_tail:
    ; r8 = first node, r9 = last node
    lea rsi, [rel gc_shards + GCS_GEN0]
    mov rcx, [rsi + PyGC_Head.gc_prev]
    and rcx, GC_PREV_MASK               ; old_tail of shard0 gen0
    mov [rcx + PyGC_Head.gc_next], r8   ; old_tail->gc_next = first (tag 0)
    mov r10, [r8 + PyGC_Head.gc_prev]
    and r10, GC_PREV_MASK_FINALIZED
    or rcx, r10
    mov [r8 + PyGC_Head.gc_prev], rcx   ; first->gc_prev = old_tail | fin
    mov [r9 + PyGC_Head.gc_next], rsi   ; last->gc_next = sentinel (tag 0)
    mov [rsi + PyGC_Head.gc_prev], r9   ; sentinel->gc_prev = last

    ; Reset ts->ts_gen0 to empty (tagged GC_TAG_LOCAL)
    lea rcx, [rax + GC_TAG_LOCAL]
    mov [rax + PyGC_Head.gc_next], rcx
    mov [rax + PyGC_Head.gc_prev], rax
.gsl_cnt:
    mov rcx, [rdi + ThreadState.ts_gen0_count]
    test rcx, rcx
    jz .gsl_done
    mov qword [rdi + ThreadState.ts_gen0_count], 0
    add [rel gc_shards + GCS_COUNT], rcx
.gsl_done:
    ret
END_FUNC gc_splice_local_to_shard0

;; ============================================================================
;; gc_thread_flush() -> nothing
;; Called on thread exit (before tstate_unlink / brc_unregister_thread): moves
;; any surviving objects from this thread's private ts_gen0 into shard 0.
;; ============================================================================
global gc_thread_flush
DEF_FUNC gc_thread_flush
    mov rdi, [gs:ThreadState.ts_self]
    lea rax, [rdi + ThreadState.ts_gen0]
    mov rcx, [rax + PyGC_Head.gc_next]
    and rcx, GC_NEXT_MASK
    cmp rcx, rax
    jne .gtf_do
    cmp qword [rdi + ThreadState.ts_gen0_count], 0
    je .gtf_done
.gtf_do:
    lea rdi, [rel gc_shards + GCS_LOCK]
    call rt_mutex_lock
    mov rdi, [gs:ThreadState.ts_self]
    call gc_splice_local_to_shard0
    lea rdi, [rel gc_shards + GCS_LOCK]
    call rt_mutex_unlock
.gtf_done:
    leave
    ret
END_FUNC gc_thread_flush

;; ============================================================================
;; gc_fork_collect_peers(rdi = self ThreadState*) -> nothing
;; Called in a forked child BEFORE tstate_list_head is collapsed to self:
;; splices dead parent peer threads' ts_gen0 lists into gc_shards[0].gen0.
;; ============================================================================
global gc_fork_collect_peers
DEF_FUNC gc_fork_collect_peers          ; 0 frame + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov r12, rdi
    mov rbx, [rel tstate_list_head]
.gfcp_loop:
    test rbx, rbx
    jz .gfcp_done
    cmp rbx, r12
    je .gfcp_next
    mov rdi, rbx
    call gc_splice_local_to_shard0
.gfcp_next:
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .gfcp_loop
.gfcp_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_fork_collect_peers

;; ============================================================================
;; gc_promote_local(rdi = PyObject* obj) -> nothing
;; Called on the OWNER thread right before transitioning ob_tid away from
;; owner_tid (e.g. to REF_TID_MERGED): if obj is in this thread's private
;; ts_gen0 (GC_TAG_LOCAL), move it to gc_shards[0].gen0 so future remote
;; untracks synchronize through shard 0's lock.
;; ============================================================================
global gc_promote_local
DEF_FUNC_BARE gc_promote_local
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .gpl_ret
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .gpl_ret
    lea rax, [rdi - GC_HEAD_SIZE]
    mov rcx, [rax + PyGC_Head.gc_next]
    and ecx, 7
    cmp ecx, GC_TAG_LOCAL
    jne .gpl_ret
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 8                          ; + 1 push = 16, 16-aligned
    mov rbx, rax
    mov rdi, rbx
    call gc_list_remove                 ; unlink from THIS thread's ts_gen0 (unlocked)
    lea rdi, [rel gc_shards + GCS_LOCK]
    call rt_mutex_lock
    mov rdi, rbx
    lea rsi, [rel gc_shards + GCS_GEN0]
    call gc_list_append                 ; append to shard 0 (tag 0)
    lea rdi, [rel gc_shards + GCS_LOCK]
    call rt_mutex_unlock
    add rsp, 8
    pop rbx
    leave
.gpl_ret:
    ret
END_FUNC gc_promote_local

;; ============================================================================
;; gc_promote_local_stw(rdi = PyObject* obj) -> nothing
;; STW variant of gc_promote_local (no lock needed while world is stopped).
;; ============================================================================
global gc_promote_local_stw
DEF_FUNC_BARE gc_promote_local_stw
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .gpls_ret
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .gpls_ret
    lea rax, [rdi - GC_HEAD_SIZE]
    mov rcx, [rax + PyGC_Head.gc_next]
    and ecx, 7
    cmp ecx, GC_TAG_LOCAL
    jne .gpls_ret
    push rbx                            ; align rsp for calls
    mov rbx, rax
    mov rdi, rbx
    call gc_list_remove
    mov rdi, rbx
    lea rsi, [rel gc_shards + GCS_GEN0]
    call gc_list_append
    pop rbx
.gpls_ret:
    ret
END_FUNC gc_promote_local_stw

;; ============================================================================
;; gc_reset_after_fork() -> nothing
;; Zero all 8 shard futex locks and gc_collecting in a forked child.
;; ============================================================================
global gc_reset_after_fork
DEF_FUNC_BARE gc_reset_after_fork
    lea rcx, [rel gc_shards]
    xor edx, edx
.graf_loop:
    mov dword [rcx + GCS_LOCK], 0
    add rcx, GC_SHARD_STRIDE
    inc edx
    cmp edx, GC_NSHARDS
    jb .graf_loop
    mov qword [rel gc_collecting], 0
    lock and qword [gs:ThreadState.ts_eval_breaker], ~EB_GC_COLLECT
    ret
END_FUNC gc_reset_after_fork

;; ============================================================================
;; gc_list_append_shard(rdi=node, rsi=list_sentinel, rdx=shard_tag) -> nothing
;; Insert node at the tail of list (before sentinel), tagging gc_next with
;; shard_tag (0..7).
;; ============================================================================
DEF_FUNC_BARE gc_list_append_shard
    ; node->gc_next = sentinel | shard_tag
    mov rax, rsi
    or rax, rdx
    mov [rdi + PyGC_Head.gc_next], rax
    ; old_tail = sentinel->gc_prev & GC_PREV_MASK
    mov rax, [rsi + PyGC_Head.gc_prev]
    and rax, GC_PREV_MASK
    mov rcx, [rdi + PyGC_Head.gc_prev]
    and rcx, GC_PREV_MASK_FINALIZED
    or rcx, rax
    mov [rdi + PyGC_Head.gc_prev], rcx
    ; old_tail->gc_next = node | shard_tag
    mov rcx, rdi
    or rcx, rdx
    mov [rax + PyGC_Head.gc_next], rcx
    ; sentinel->gc_prev = node
    mov [rsi + PyGC_Head.gc_prev], rdi
    ret
END_FUNC gc_list_append_shard

;; ============================================================================
;; gc_list_append(rdi=node, rsi=list_sentinel) -> nothing
;; Insert node at the tail of a tag-0 list (STW young/unreach or shard 0).
;; ============================================================================
DEF_FUNC_BARE gc_list_append
    mov [rdi + PyGC_Head.gc_next], rsi
    mov rax, [rsi + PyGC_Head.gc_prev]
    and rax, GC_PREV_MASK
    mov rcx, [rdi + PyGC_Head.gc_prev]
    and rcx, GC_PREV_MASK_FINALIZED
    or rcx, rax
    mov [rdi + PyGC_Head.gc_prev], rcx
    mov [rax + PyGC_Head.gc_next], rdi
    mov [rsi + PyGC_Head.gc_prev], rdi
    ret
END_FUNC gc_list_append

;; ============================================================================
;; gc_list_remove(rdi=node)
;; Remove node from its doubly-linked list, preserving any shard tag in the
;; low 3 bits of gc_next and state bits in the low 2 bits of next->gc_prev.
;; ============================================================================
DEF_FUNC_BARE gc_list_remove
    mov rax, [rdi + PyGC_Head.gc_prev]
    and rax, GC_PREV_MASK          ; prev ptr (clear state bits)
    mov rcx, [rdi + PyGC_Head.gc_next]  ; tagged next ptr
    ; prev->gc_next = node->gc_next (preserves shard tag)
    mov [rax + PyGC_Head.gc_next], rcx
    and rcx, GC_NEXT_MASK          ; untagged next ptr
    ; next->gc_prev = prev | (next->gc_prev & ~GC_PREV_MASK)
    mov rdx, [rcx + PyGC_Head.gc_prev]
    and rdx, ~GC_PREV_MASK
    or rax, rdx
    mov [rcx + PyGC_Head.gc_prev], rax
    ret
END_FUNC gc_list_remove

;; ============================================================================
;; gc_list_merge_from_shard(rdi=from_sentinel, rsi=to_sentinel, rdx=from_tag) -> nothing
;; Move all nodes from 'from' list to end of tag-0 'to' list and reset 'from'
;; to empty with its shard tag.  Preserves from_head's GC_PREV_MASK_FINALIZED.
;; NOTE: interior nodes keep their shard tag in gc_next until Phase 1 strips
;; them (or if from_tag == 0, they are already tag-0).
;; ============================================================================
DEF_FUNC_BARE gc_list_merge_from_shard
    mov rax, [rdi + PyGC_Head.gc_next]
    and rax, GC_NEXT_MASK          ; from_head (untagged)
    cmp rax, rdi
    je .empty

    mov r8, [rdi + PyGC_Head.gc_prev]
    and r8, GC_PREV_MASK           ; r8 = from_tail
    mov r9, [rsi + PyGC_Head.gc_prev]
    and r9, GC_PREV_MASK           ; r9 = to_tail

    ; to_tail->gc_next = from_head (tag 0)
    mov [r9 + PyGC_Head.gc_next], rax
    ; from_head->gc_prev = to_tail | (from_head->gc_prev & GC_PREV_MASK_FINALIZED)
    mov r10, [rax + PyGC_Head.gc_prev]
    and r10, GC_PREV_MASK_FINALIZED
    or r9, r10
    mov [rax + PyGC_Head.gc_prev], r9
    ; from_tail->gc_next = to_sentinel (tag 0)
    mov [r8 + PyGC_Head.gc_next], rsi
    ; to_sentinel->gc_prev = from_tail
    mov [rsi + PyGC_Head.gc_prev], r8

    ; Empty 'from' sentinel with its shard tag restored
    mov rax, rdi
    or rax, rdx
    mov [rdi + PyGC_Head.gc_next], rax
    mov [rdi + PyGC_Head.gc_prev], rdi
.empty:
    ret
END_FUNC gc_list_merge_from_shard

;; ============================================================================
;; gc_alloc(rdi=size, rsi=type) -> PyObject*
;; Allocate a GC-tracked object. Prepends PyGC_Head, returns obj pointer.
;; ============================================================================
DEF_FUNC gc_alloc
    push rbx
    push r12

    mov rbx, rdi               ; size
    mov r12, rsi               ; type

    lea rdi, [rbx + GC_HEAD_SIZE]
    call ap_malloc

    mov qword [rax + PyGC_Head.gc_next], 0
    mov qword [rax + PyGC_Head.gc_prev], 0
    HG_DISABLE_CHECKING rax, 8

    lea rbx, [rax + GC_HEAD_SIZE]

    INIT_OBJ_RC rbx
    mov [rbx + PyObject.ob_type], r12
%ifdef HELGRIND
    lea rax, [rbx + PyObject.ob_mutex]
    HG_MUTEX_INIT_POST rax
%endif

    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_alloc

;; ============================================================================
;; gc_track(rdi=obj) -> nothing
;; Add object to current thread's shard gen0 tracking list. May trigger GC.
;; Fast bare leaf path when rt_threaded == 0 (no frame, no callee-saved pushes,
;; no nested call; shard 1 is fixed for single-threaded main, except post-fork
;; where ts_tid may differ — still read ts_tid into edx once without frame).
;; ============================================================================
DEF_FUNC_BARE gc_track
    lea rax, [rdi - GC_HEAD_SIZE]
    cmp byte [rel rt_threaded], 0
    je .gt_local

    ; Threaded fast path: if obj is owned by this thread and has never been
    ; referenced remotely (ob_ref_shared == 0), link into our private ts_gen0
    ; with zero locks and zero atomics.
    mov ecx, [rdi + PyObject.ob_tid]
    cmp ecx, [gs:ThreadState.ts_tid]
    jne .gt_threaded
    cmp dword [rdi + PyObject.ob_ref_shared], 0
    jne .gt_threaded

.gt_local:
    cmp qword [rax + PyGC_Head.gc_next], 0
    jne .gt_fast_ret

    mov rsi, [gs:ThreadState.ts_self]
    lea rsi, [rsi + ThreadState.ts_gen0]

    ; Inline append to this thread's ts_gen0 with GC_TAG_LOCAL (7).
    lea r8, [rsi + GC_TAG_LOCAL]
    mov [rax + PyGC_Head.gc_next], r8
    mov r9, [rsi + PyGC_Head.gc_prev]
    and r9, GC_PREV_MASK
    mov r8, [rax + PyGC_Head.gc_prev]
    and r8, GC_PREV_MASK_FINALIZED
    or r8, r9
    mov [rax + PyGC_Head.gc_prev], r8
    lea r8, [rax + GC_TAG_LOCAL]
    mov [r9 + PyGC_Head.gc_next], r8
    mov [rsi + PyGC_Head.gc_prev], rax

    mov rax, [gs:ThreadState.ts_gen0_count]
    inc rax
    mov [gs:ThreadState.ts_gen0_count], rax
    cmp rax, [rel gc_gen0_threshold]
    jg .gt_fast_trigger
    cmp byte [rel rt_threaded], 0
    je .gt_fast_ret
    test eax, 63
    jnz .gt_fast_ret
    jmp .gt_local_check_sum
.gt_fast_ret:
    xor edx, edx                        ; preserve 0 expectation
    ret

.gt_local_check_sum:
    cmp qword [rel gc_enabled], 0
    je .gt_fast_ret
    cmp qword [rel gc_collecting], 0
    jne .gt_fast_ret
    test qword [gs:ThreadState.ts_eval_breaker], EB_GC_COLLECT
    jnz .gt_fast_ret
    push rbp
    mov rbp, rsp
    call gc_get_gen0_count
    cmp rax, [rel gc_gen0_threshold]
    jle .gt_local_sum_done
%ifdef HELGRIND
    mov rax, [gs:ThreadState.ts_self]
    lea rax, [rax + ThreadState.ts_eval_breaker]
    HG_DISABLE_CHECKING rax, 8
%endif
    lock or qword [gs:ThreadState.ts_eval_breaker], EB_GC_COLLECT
.gt_local_sum_done:
    xor edx, edx
    leave
    ret

.gt_fast_trigger:
    cmp qword [rel gc_enabled], 0
    je .gt_fast_ret
    cmp qword [rel gc_collecting], 0
    jne .gt_fast_ret
    cmp byte [rel rt_threaded], 0
    jne .gt_local_defer
    push rbp
    mov rbp, rsp
    xor edi, edi
    call gc_collect_gen
    xor edx, edx
    leave
    ret
.gt_local_defer:
    test qword [gs:ThreadState.ts_eval_breaker], EB_GC_COLLECT
    jnz .gt_fast_ret
%ifdef HELGRIND
    mov rax, [gs:ThreadState.ts_self]
    lea rax, [rax + ThreadState.ts_eval_breaker]
    HG_DISABLE_CHECKING rax, 8
%endif
    lock or qword [gs:ThreadState.ts_eval_breaker], EB_GC_COLLECT
    xor edx, edx
    ret

.gt_threaded:
    push rbp
    mov rbp, rsp
    sub rsp, 8                          ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rax
    mov r13d, [gs:ThreadState.ts_tid]
    and r13d, GC_SHARD_MASK
    mov eax, r13d
    shl eax, 6
    lea r12, [rel gc_shards]
    add r12, rax

    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_lock

    ; Atomically claim gc_next from 0 -> (sentinel | shard) across all shards
    ; so concurrent lazy gc_track() calls (e.g. dict_maybe_track on a shared
    ; empty dict) on different shards cannot double-link the same object.
    lea rsi, [r12 + GCS_GEN0]
    mov r8, rsi
    or r8, r13
    xor eax, eax
    lock cmpxchg [rbx + PyGC_Head.gc_next], r8
    jnz .gt_unlock_already

    mov rdi, rbx
    mov rdx, r13
    call gc_list_append_shard

    inc qword [r12 + GCS_COUNT]
    mov rbx, [r12 + GCS_COUNT]

    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock

    ; Trigger when this shard exceeds threshold, or every 64th alloc check sum.
    mov rax, rbx
    cmp rax, [rel gc_gen0_threshold]
    jg .gt_maybe_collect
    test eax, 63
    jnz .gt_done
    call gc_get_gen0_count
    cmp rax, [rel gc_gen0_threshold]
    jle .gt_done

.gt_maybe_collect:
    cmp qword [rel gc_enabled], 0
    je .gt_done
    cmp qword [rel gc_collecting], 0
    jne .gt_done
    test qword [gs:ThreadState.ts_eval_breaker], EB_GC_COLLECT
    jnz .gt_done

    ; Never run stw_stop_world() synchronously from gc_track() while threaded:
    ; the caller may hold a leaf OBJ_LOCK (e.g. list_copy, list_slice), which
    ; would ABBA-deadlock with an attached thread waiting on that same lock.
    ; Defer auto-GC to THIS thread's next VM safepoint via ts_eval_breaker.
%ifdef HELGRIND
    mov rax, [gs:ThreadState.ts_self]
    lea rax, [rax + ThreadState.ts_eval_breaker]
    HG_DISABLE_CHECKING rax, 8
%endif
    lock or qword [gs:ThreadState.ts_eval_breaker], EB_GC_COLLECT
    jmp .gt_done

.gt_unlock_already:
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock

.gt_done:
    xor edx, edx                ; preserve 0 expectation of callers
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_track

;; ============================================================================
;; gc_track_pooled(rdi=obj) -> nothing
;; Link a freelist-reused GC object (tuple/slice pool hit) back into current
;; thread's shard gen0 list WITHOUT incrementing GCS_COUNT or triggering GC
;; (matching CPython's freelist _PyObject_GC_TRACK semantics).
;; ============================================================================
global gc_track_pooled
DEF_FUNC_BARE gc_track_pooled
    lea rax, [rdi - GC_HEAD_SIZE]
    cmp byte [rel rt_threaded], 0
    je .gtp_local
    mov ecx, [rdi + PyObject.ob_tid]
    cmp ecx, [gs:ThreadState.ts_tid]
    jne .gtp_threaded
    cmp dword [rdi + PyObject.ob_ref_shared], 0
    jne .gtp_threaded

.gtp_local:
    cmp qword [rax + PyGC_Head.gc_next], 0
    jne .gtp_fast_ret

    mov rsi, [gs:ThreadState.ts_self]
    lea rsi, [rsi + ThreadState.ts_gen0]

    lea r8, [rsi + GC_TAG_LOCAL]
    mov [rax + PyGC_Head.gc_next], r8
    mov r9, [rsi + PyGC_Head.gc_prev]
    and r9, GC_PREV_MASK
    mov [rax + PyGC_Head.gc_prev], r9
    lea r8, [rax + GC_TAG_LOCAL]
    mov [r9 + PyGC_Head.gc_next], r8
    mov [rsi + PyGC_Head.gc_prev], rax
.gtp_fast_ret:
    xor edx, edx
    ret

.gtp_threaded:
    push rbp
    mov rbp, rsp
    sub rsp, 8                          ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rax
    mov r13d, [gs:ThreadState.ts_tid]
    and r13d, GC_SHARD_MASK
    mov eax, r13d
    shl eax, 6
    lea r12, [rel gc_shards]
    add r12, rax

    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_lock

    cmp qword [rbx + PyGC_Head.gc_next], 0
    jne .gtp_unlock

    mov rdi, rbx
    lea rsi, [r12 + GCS_GEN0]
    mov rdx, r13
    call gc_list_append_shard

.gtp_unlock:
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock

    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_track_pooled

;; ============================================================================
;; gc_untrack(rdi=obj) -> nothing
;; Remove object from its GC tracking shard list.
;; Fast bare leaf path when rt_threaded == 0 (no frame, no pushes, no calls).
;; ============================================================================
DEF_FUNC_BARE gc_untrack
    lea rdi, [rdi - GC_HEAD_SIZE]
    mov rcx, [rdi + PyGC_Head.gc_next]
    test rcx, rcx
    jz .gu_fast_ret

    ; Thread-private gen0 (GC_TAG_LOCAL=7) is strictly owned by this thread
    ; outside STW (BRC guarantees no peer can dealloc while ob_tid == owner,
    ; and merging promotes the node to shard 0 first).  Unlink lock-free!
    mov eax, ecx
    and eax, 7
    cmp eax, GC_TAG_LOCAL
    je .gu_unlink_fast
    cmp byte [rel rt_threaded], 0
    jne .gu_threaded

.gu_unlink_fast:
    ; Inline gc_list_remove(rdi)
    mov rax, [rdi + PyGC_Head.gc_prev]
    and rax, GC_PREV_MASK               ; prev ptr
    mov [rax + PyGC_Head.gc_next], rcx  ; prev->gc_next = tagged next
    mov r8, rcx
    and r8, GC_NEXT_MASK                ; untagged next ptr
    mov rdx, [r8 + PyGC_Head.gc_prev]
    and rdx, ~GC_PREV_MASK
    or rax, rdx
    mov [r8 + PyGC_Head.gc_prev], rax
    mov qword [rdi + PyGC_Head.gc_next], 0
    and qword [rdi + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
.gu_fast_ret:
    ret

.gu_threaded:
    push rbp
    mov rbp, rsp
    sub rsp, 8                          ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

.gu_retry:
    mov rax, [rbx + PyGC_Head.gc_next]
    test rax, rax
    jz .gu_done

    mov r13d, eax
    and r13d, GC_SHARD_MASK
    mov eax, r13d
    shl eax, 6
    lea r12, [rel gc_shards]
    add r12, rax

    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_lock

    ; Re-verify node is still tracked in this same shard (STW GC may have moved it)
    mov rax, [rbx + PyGC_Head.gc_next]
    test rax, rax
    jz .gu_unlock_done
    mov ecx, eax
    and ecx, 7
    cmp ecx, r13d
    jne .gu_unlock_retry

    mov rdi, rbx
    call gc_list_remove
    mov qword [rbx + PyGC_Head.gc_next], 0
    and qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED

.gu_unlock_done:
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock
    jmp .gu_done

.gu_unlock_retry:
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock
    jmp .gu_retry

.gu_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_untrack

;; ============================================================================
;; gc_mark_finalized(rdi = obj) -> eax (0 = newly marked, 1 = already finalized)
;;
;; Test and set GC_PREV_MASK_FINALIZED in PyGC_Head.gc_prev.  When threaded and
;; the object is currently linked into a GC shard (gc_next != 0), acquires that
;; shard's GCS_LOCK (re-verifying the shard tag against concurrent STW moves)
;; so the read-modify-write on gc_prev cannot race with a peer thread unlinking
;; our predecessor in gc_list_remove.
;; ============================================================================
global gc_mark_finalized
DEF_FUNC_BARE gc_mark_finalized
    lea rdi, [rdi - GC_HEAD_SIZE]
    cmp byte [rel rt_threaded], 0
    je .gmf_fast
    ; Fast path for thread-private gen0 owned by THIS thread (no lock needed).
    mov rax, [rdi + PyGC_Head.gc_next]
    and eax, 7
    cmp eax, GC_TAG_LOCAL
    jne .gmf_threaded
    mov eax, [rdi + GC_HEAD_SIZE + PyObject.ob_tid]
    cmp eax, [gs:ThreadState.ts_tid]
    jne .gmf_threaded
.gmf_fast:
    test qword [rdi + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    jnz .gmf_fast_already
    or qword [rdi + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    xor eax, eax
    ret
.gmf_fast_already:
    mov eax, 1
    ret

.gmf_threaded:
    push rbp
    mov rbp, rsp
    sub rsp, 8                          ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

.gmf_retry:
    mov rax, [rbx + PyGC_Head.gc_next]
    test rax, rax
    jz .gmf_untracked

    mov r13d, eax
    and r13d, 7
    cmp r13d, GC_TAG_LOCAL
    je .gmf_local_remote
    mov eax, r13d
    shl eax, 6
    lea r12, [rel gc_shards]
    add r12, rax

    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_lock

    ; Re-verify node is still tracked in this same shard
    mov rax, [rbx + PyGC_Head.gc_next]
    test rax, rax
    jz .gmf_unlock_untracked
    mov ecx, eax
    and ecx, 7
    cmp ecx, r13d
    jne .gmf_unlock_retry

    mov r13d, 1
    test qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    jnz .gmf_unlock_done
    or qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    xor r13d, r13d

.gmf_unlock_done:
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock
    mov eax, r13d
    jmp .gmf_done

.gmf_local_remote:
    ; Rare: a non-owner thread is marking an object still in its owner's
    ; private ts_gen0 (e.g. frame.clear() on another thread's coroutine).
    ; Park the world so gc_prev RMW cannot race with owner's ts_gen0 unlink.
    call stw_stop_world
    mov r13d, 1
    test qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    jnz .gmf_stw_done
    or qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    xor r13d, r13d
.gmf_stw_done:
    call stw_start_world
    mov eax, r13d
    jmp .gmf_done

.gmf_unlock_retry:
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock
    jmp .gmf_retry

.gmf_unlock_untracked:
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock

.gmf_untracked:
    mov eax, 1
    test qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    jnz .gmf_done
    or qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    xor eax, eax

.gmf_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_mark_finalized

;; ============================================================================
;; gc_dealloc(rdi=obj) -> nothing
;; Untrack and free a potentially GC-tracked object.
;; ============================================================================
DEF_FUNC gc_dealloc, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi

    mov rax, [rbx + PyObject.ob_type]
    test rax, rax
    jz .plain_free
    mov rax, [rax + PyTypeObject.tp_flags]
    test rax, TYPE_FLAG_HAVE_GC
    jz .plain_free

    lea rdi, [rbx - GC_HEAD_SIZE]
    cmp qword [rdi + PyGC_Head.gc_next], 0
    je .gc_free

    mov rdi, rbx
    call gc_untrack

.gc_free:
    ; Decrement this thread's gen0 allocation counter on actual GC object
    ; deallocation (matching CPython's PyObject_GC_Del semantics, lock-free).
    mov rax, [gs:ThreadState.ts_gen0_count]
    test rax, rax
    jz .gd_do_free
    dec rax
    mov [gs:ThreadState.ts_gen0_count], rax
.gd_do_free:
%ifdef HELGRIND
    lea rax, [rbx + PyObject.ob_mutex]
    HG_MUTEX_DESTROY_PRE rax
%endif
    lea rdi, [rbx - GC_HEAD_SIZE]
    call ap_free
    jmp .done

.plain_free:
    mov rdi, rbx
    call ap_free

.done:
    pop rbx
    leave
    ret
END_FUNC gc_dealloc

;; ============================================================================
;; gc_walk_generation(rdi=generation 0..2, rsi=list) -> nothing
;; Appends every object tracked in that generation across all 8 shards to list.
;; Snapshots under STW into a temporary libc buffer with INCREF'd pointers,
;; then appends and DECREFs outside STW.
;; ============================================================================
GWG_GEN   equ 8
GWG_LIST  equ 16
GWG_BUF   equ 24
GWG_CNT   equ 32
GWG_FRAME equ 40            ; + 5 pushes = 80, 16-aligned

global gc_walk_generation
DEF_FUNC gc_walk_generation, GWG_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [rbp - GWG_GEN], rdi
    mov [rbp - GWG_LIST], rsi
    mov qword [rbp - GWG_BUF], 0
    mov qword [rbp - GWG_CNT], 0

    call stw_stop_world

    ; Pass 1: count tracked objects in generation across all 8 shards
    xor r14d, r14d                      ; total count
    mov r15, [rbp - GWG_GEN]
    shl r15, 4                          ; gen * 16
    xor r13d, r13d                      ; shard s = 0..7
.gwg_cnt_shard:
    mov eax, r13d
    shl eax, 6
    lea r12, [rel gc_shards]
    add r12, rax
    add r12, r15                        ; r12 = &gc_shards[s].gen[gen]
    mov rbx, [r12 + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
.gwg_cnt_loop:
    cmp rbx, r12
    je .gwg_cnt_next_shard
    lea rax, [rbx + GC_HEAD_SIZE]
    cmp rax, [rbp - GWG_LIST]
    je .gwg_cnt_step
    inc r14
.gwg_cnt_step:
    mov rbx, [rbx + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
    jmp .gwg_cnt_loop
.gwg_cnt_next_shard:
    inc r13d
    cmp r13d, GC_NSHARDS
    jb .gwg_cnt_shard

    ; For gen 0, also count objects in every live thread's private ts_gen0.
    cmp qword [rbp - GWG_GEN], 0
    jne .gwg_cnt_done
    mov r13, [rel tstate_list_head]
.gwg_cnt_ts:
    test r13, r13
    jz .gwg_cnt_done
    lea r12, [r13 + ThreadState.ts_gen0]
    mov rbx, [r12 + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
.gwg_cnt_ts_loop:
    cmp rbx, r12
    je .gwg_cnt_ts_next
    lea rax, [rbx + GC_HEAD_SIZE]
    cmp rax, [rbp - GWG_LIST]
    je .gwg_cnt_ts_step
    inc r14
.gwg_cnt_ts_step:
    mov rbx, [rbx + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
    jmp .gwg_cnt_ts_loop
.gwg_cnt_ts_next:
    mov r13, [r13 + ThreadState.ts_next]
    jmp .gwg_cnt_ts
.gwg_cnt_done:

    test r14, r14
    jz .gwg_resume_empty

    ; Allocate temporary snapshot array via libc malloc
    mov [rbp - GWG_CNT], r14
    lea rdi, [r14 * 8]
    call malloc wrt ..plt
    test rax, rax
    jz .gwg_oom
    mov [rbp - GWG_BUF], rax

    ; Pass 2: snapshot + INCREF every object in generation across all 8 shards
    xor r14d, r14d                      ; index
    xor r13d, r13d                      ; shard s = 0..7
.gwg_cap_shard:
    mov eax, r13d
    shl eax, 6
    lea r12, [rel gc_shards]
    add r12, rax
    add r12, r15
    mov rbx, [r12 + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
.gwg_cap_loop:
    cmp rbx, r12
    je .gwg_cap_next_shard
    lea rax, [rbx + GC_HEAD_SIZE]
    cmp rax, [rbp - GWG_LIST]
    je .gwg_cap_step
    INCREF rax
    mov rcx, [rbp - GWG_BUF]
    mov [rcx + r14 * 8], rax
    inc r14
.gwg_cap_step:
    mov rbx, [rbx + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
    jmp .gwg_cap_loop
.gwg_cap_next_shard:
    inc r13d
    cmp r13d, GC_NSHARDS
    jb .gwg_cap_shard

    ; For gen 0, also snapshot objects in every live thread's private ts_gen0.
    cmp qword [rbp - GWG_GEN], 0
    jne .gwg_cap_done
    mov r13, [rel tstate_list_head]
.gwg_cap_ts:
    test r13, r13
    jz .gwg_cap_done
    lea r12, [r13 + ThreadState.ts_gen0]
    mov rbx, [r12 + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
.gwg_cap_ts_loop:
    cmp rbx, r12
    je .gwg_cap_ts_next
    lea rax, [rbx + GC_HEAD_SIZE]
    cmp rax, [rbp - GWG_LIST]
    je .gwg_cap_ts_step
    INCREF rax
    mov rcx, [rbp - GWG_BUF]
    mov [rcx + r14 * 8], rax
    inc r14
.gwg_cap_ts_step:
    mov rbx, [rbx + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
    jmp .gwg_cap_ts_loop
.gwg_cap_ts_next:
    mov r13, [r13 + ThreadState.ts_next]
    jmp .gwg_cap_ts
.gwg_cap_done:

    call stw_start_world

    ; Append all snapshotted objects outside STW, then drop our temp ref
    mov r12, [rbp - GWG_BUF]
    mov r13, [rbp - GWG_CNT]
    xor r14d, r14d
.gwg_app_loop:
    cmp r14, r13
    jae .gwg_free
    mov rbx, [r12 + r14 * 8]
    mov rdi, [rbp - GWG_LIST]
    mov rsi, rbx
    call list_append          ; err: gc.get_objects built this list for the walk
    mov rdi, rbx
    call obj_decref
    inc r14
    jmp .gwg_app_loop

.gwg_free:
    mov rdi, r12
    call free wrt ..plt
    jmp .gwg_done

.gwg_resume_empty:
    call stw_start_world

.gwg_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gwg_oom:
    call stw_start_world
    CSTRING rdi, "out of memory in gc_walk_generation"
    call fatal_error
END_FUNC gc_walk_generation

;; ============================================================================
;; gc_retrack_survivor(rdi = obj, esi = target_gen 0..2) -> nothing
;; Re-insert a surviving unreachable object into shard 0's target generation
;; under shard 0's lock, preserving GC_PREV_MASK_FINALIZED.
;; ============================================================================
DEF_FUNC_LOCAL gc_retrack_survivor      ; + 4 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    push r14

    lea rbx, [rdi - GC_HEAD_SIZE]
    mov r13d, esi
    shl r13d, 4
    lea r12, [rel gc_shards]            ; shard 0

    cmp byte [rel rt_threaded], 0
    je .grs_nolock
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_lock
.grs_nolock:
    cmp qword [rbx + PyGC_Head.gc_next], 0
    jne .grs_unlock
    mov r14, [rbx + PyGC_Head.gc_prev]
    and r14, GC_PREV_MASK_FINALIZED
    mov rdi, rbx
    lea rsi, [r12 + r13]
    call gc_list_append
    or [rbx + PyGC_Head.gc_prev], r14
.grs_unlock:
    cmp byte [rel rt_threaded], 0
    je .grs_done
    lea rdi, [r12 + GCS_LOCK]
    call rt_mutex_unlock
.grs_done:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_retrack_survivor

;; ============================================================================
;; gc_drain_obj_buf(rdi = PyObject** buf, rsi = count) -> nothing
;; DECREF every object in a libc-malloc'd array and free the array.
;; ============================================================================
DEF_FUNC_LOCAL gc_drain_obj_buf, 8      ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    test rdi, rdi
    jz .gdb_done
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
.gdb_loop:
    cmp r13, r12
    jae .gdb_free
    mov rdi, [rbx + r13 * 8]
    call obj_decref
    inc r13
    jmp .gdb_loop
.gdb_free:
    mov rdi, rbx
    call free wrt ..plt
.gdb_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_drain_obj_buf

;; gc_drain_brc_buf(rdi = PyObject** buf, rsi = count) -> rax = objects freed
;;
;; gc_drain_obj_buf for the dead objects brc_drain_all_stw returned.  A thread
;; that holds a Python lock takes them onto its own queue instead: their
;; finalizers may want that lock (brc_drain_if_safe).
GBB_N     equ 8
GBB_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL gc_drain_brc_buf, GBB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    extern brc_locks_held
    call brc_locks_held
    test rax, rax
    jg .gbb_requeue
    mov [rbp - GBB_N], r12
    mov rdi, rbx
    mov rsi, r12
    call gc_drain_obj_buf
    mov rax, [rbp - GBB_N]
    jmp .gbb_done
.gbb_requeue:
    xor r13d, r13d
.gbb_loop:
    cmp r13, r12
    jae .gbb_free
    mov rdi, [rbx + r13 * 8]
    extern brc_requeue_dead
    call brc_requeue_dead
    inc r13
    jmp .gbb_loop
.gbb_free:
    mov rdi, rbx
    call free wrt ..plt
    xor eax, eax
.gbb_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_drain_brc_buf

;; ============================================================================
;; The gc.set_debug() reporting.  Goes to stderr via sys_write without
;; allocating or calling into Python.
;; ============================================================================

;; gcd_puts(rdi = NUL-terminated string) -> nothing
DEF_FUNC_LOCAL gcd_puts, 8                          ; + 1 push = 16
    push rbx
    mov rbx, rdi
    xor ecx, ecx
.gcp_len:
    cmp byte [rbx + rcx], 0
    je .gcp_write
    inc rcx
    jmp .gcp_len
.gcp_write:
    mov edi, 2
    mov rsi, rbx
    mov rdx, rcx
    call sys_write
    pop rbx
    leave
    ret
END_FUNC gcd_puts

;; gcd_putu(rdi = unsigned) -> nothing -- decimal, right-to-left into the frame
GCU_END   equ 8
GCU_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL gcd_putu, GCU_FRAME
    mov rax, rdi
    lea rcx, [rbp - GCU_END]
    mov r8d, 10
.gcu_loop:
    xor edx, edx
    div r8
    dec rcx
    add dl, '0'
    mov [rcx], dl
    test rax, rax
    jnz .gcu_loop
    lea rdx, [rbp - GCU_END]
    sub rdx, rcx
    mov rsi, rcx
    mov edi, 2
    call sys_write
    leave
    ret
END_FUNC gcd_putu

;; gcd_putp(rdi = pointer) -> nothing -- "0x" and lowercase hex
GCP_END   equ 8
GCP_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL gcd_putp, GCP_FRAME
    mov rax, rdi
    lea rcx, [rbp - GCP_END]
.gcx_loop:
    mov rdx, rax
    and edx, 15
    cmp dl, 10
    jb .gcx_digit
    add dl, 'a' - 10 - '0'
.gcx_digit:
    add dl, '0'
    dec rcx
    mov [rcx], dl
    shr rax, 4
    jnz .gcx_loop
    push rcx
    sub rsp, 8
    lea rdi, [rel gcd_s_0x]
    call gcd_puts
    add rsp, 8
    pop rcx
    lea rdx, [rbp - GCP_END]
    sub rdx, rcx
    mov rsi, rcx
    mov edi, 2
    call sys_write
    leave
    ret
END_FUNC gcd_putp

;; gcd_report(rdi = obj, rsi = "collectable" or "unreachable" cstr) -> nothing
DEF_FUNC_LOCAL gcd_report, 16                        ; + 2 pushes = 32
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rel gcd_s_gc]
    call gcd_puts
    mov rdi, r12
    call gcd_puts
    lea rdi, [rel gcd_s_lt]
    call gcd_puts
    mov rdi, [rbx + PyObject.ob_type]
    mov rdi, [rdi + PyTypeObject.tp_name]
    call gcd_puts
    lea rdi, [rel gcd_s_sp]
    call gcd_puts
    mov rdi, rbx
    call gcd_putp
    lea rdi, [rel gcd_s_gtnl]
    call gcd_puts
    pop r12
    pop rbx
    leave
    ret
END_FUNC gcd_report

section .rodata
gcd_s_0x:     db "0x", 0
gcd_s_gc:     db "gc: ", 0
gcd_s_lt:     db " <", 0
gcd_s_sp:     db " ", 0
gcd_s_gtnl:   db ">", 10, 0
gcd_s_coll:   db "collectable", 0
gcd_s_start:  db "gc: collecting generation ", 0
gcd_s_dots:   db "...", 10, 0
gcd_s_done:   db "gc: done, ", 0
gcd_s_unre:   db " unreachable, 0 uncollectable", 10, 0
section .text

;; ============================================================================
;; gc_collect_gen(edi=generation) -> rax = unreachable objects cleared
;; Core 2-phase STW cycle collection algorithm.
;; ============================================================================
GCG_GEN     equ 8
GCG_TGEN    equ 16
GCG_YOUNG   equ 32    ; 16-byte PyGC_Head sentinel on stack
GCG_UNREACH equ 48    ; 16-byte PyGC_Head sentinel on stack
GCG_RANFIN  equ 56    ; did any finalizer actually run this pass?
GCG_FOUND   equ 64    ; unreachable object count
GCG_UNR_BUF equ 72    ; PyObject** of unreachable objects (temp +1 ref each)
GCG_UNR_LEN equ 80    ; count of unreachable objects
GCG_WR_BUF  equ 88    ; WC_LIST* array of detached weakref callbacks
GCG_WR_LEN  equ 96
GCG_WR_CAP  equ 104
GCG_BRC_BUF equ 112   ; PyObject** deferred BRC dead objects from STW
GCG_BRC_LEN equ 120
GCG_RES_BUF  equ 128   ; PyObject** resurrected objects from Phase B
GCG_RES_LEN  equ 136
GCG_QSBR_BUF equ 144   ; PyObject** deferred QSBR objects from STW
GCG_QSBR_LEN equ 152
GCG_SRC_BUF  equ 160   ; PyObject** deferred sharded-RC dead objects from STW
GCG_SRC_LEN  equ 168
GCG_FRAME    equ 184   ; + 5 pushes (40) = 224, 16-aligned

global gc_collect_gen
DEF_FUNC gc_collect_gen, GCG_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    ; Atomically claim gc_collecting (0 -> 1).  Reentrant calls from finalizers
    ; or concurrent callers return 0 immediately, matching CPython.
    HG_DISABLE_CHECKING_SYM gc_collecting, 8
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [rel gc_collecting], rcx
    jne .already_collecting
    HG_HAPPENS_AFTER_SYM gc_collecting

    mov [rbp - GCG_GEN], edi
    mov eax, edi
    cmp eax, 2
    jge .tgen_2
    inc eax
    jmp .tgen_set
.tgen_2:
    mov eax, 2
.tgen_set:
    mov [rbp - GCG_TGEN], eax

    mov qword [rbp - GCG_FOUND], 0
    mov qword [rbp - GCG_RANFIN], 0
    mov qword [rbp - GCG_UNR_BUF], 0
    mov qword [rbp - GCG_UNR_LEN], 0
    mov qword [rbp - GCG_WR_BUF], 0
    mov qword [rbp - GCG_WR_LEN], 0
    mov qword [rbp - GCG_WR_CAP], 0
    mov qword [rbp - GCG_BRC_BUF], 0
    mov qword [rbp - GCG_BRC_LEN], 0
    mov qword [rbp - GCG_RES_BUF], 0
    mov qword [rbp - GCG_RES_LEN], 0

    mov [gs:ThreadState.gc_collect_rsp], rsp

    test qword [rel gc_debug], GC_DEBUG_STATS
    jz .no_stats_start
    lea rdi, [rel gcd_s_start]
    call gcd_puts
    mov edi, [rbp - GCG_GEN]
    call gcd_putu
    lea rdi, [rel gcd_s_dots]
    call gcd_puts
.no_stats_start:
    cmp qword [rel gc_callbacks_list], 0
    je .no_cb_start
    lea rdi, [rel gc_cb_start]
    mov esi, [rbp - GCG_GEN]
    xor edx, edx
    xor ecx, ecx
    call gc_invoke_callbacks
.no_cb_start:

    extern ic_qsbr_flush
    call ic_qsbr_flush

    ;; ========================================================================
    ;; STW PHASE A: exact reachability, promote survivors, snapshot unreachable
    ;; ========================================================================
    call stw_stop_world

    call brc_drain_all_stw
    mov [rbp - GCG_BRC_BUF], rax
    mov [rbp - GCG_BRC_LEN], rdx
    extern sharded_rc_sync_stw
    call sharded_rc_sync_stw
    mov [rbp - GCG_SRC_BUF], rax
    mov [rbp - GCG_SRC_LEN], rdx
    extern ic_qsbr_collect_stw
    call ic_qsbr_collect_stw
    mov [rbp - GCG_QSBR_BUF], rax
    mov [rbp - GCG_QSBR_LEN], rdx

    ; Initialize young and unreachable sentinels on stack (tag 0)
    lea r12, [rbp - GCG_YOUNG]
    mov [r12 + PyGC_Head.gc_next], r12
    mov [r12 + PyGC_Head.gc_prev], r12
    lea r15, [rbp - GCG_UNREACH]
    mov [r15 + PyGC_Head.gc_next], r15
    mov [r15 + PyGC_Head.gc_prev], r15

    ; Merge gen 0..gen across all 8 shards into GCG_YOUNG, and zero gen0 counts
    xor r13d, r13d                      ; g = 0..gen
.merge_gen_loop:
    cmp r13d, [rbp - GCG_GEN]
    jg .merge_done
    mov r14d, r13d
    shl r14d, 4                         ; g * 16
    xor ebx, ebx                        ; shard s = 0..7
.merge_shard_loop:
    mov eax, ebx
    shl eax, 6
    lea rdi, [rel gc_shards]
    add rdi, rax
    test r13d, r13d
    jnz .merge_no_zero_cnt
    mov qword [rdi + GCS_COUNT], 0
.merge_no_zero_cnt:
    add rdi, r14                        ; &gc_shards[s].gen[g]
    mov rsi, r12                        ; &GCG_YOUNG
    mov rdx, rbx                        ; shard tag s
    call gc_list_merge_from_shard
    inc ebx
    cmp ebx, GC_NSHARDS
    jb .merge_shard_loop
    inc r13d
    jmp .merge_gen_loop
.merge_done:
    ; Also merge every live thread's private ts_gen0 into GCG_YOUNG and zero
    ; ts_gen0_count (safe inside STW; Phase 1 strips GC_TAG_LOCAL below).
    mov rbx, [rel tstate_list_head]
.merge_ts_loop:
    test rbx, rbx
    jz .merge_ts_done
    mov qword [rbx + ThreadState.ts_gen0_count], 0
    lea rdi, [rbx + ThreadState.ts_gen0]
    mov rsi, r12
    mov edx, GC_TAG_LOCAL
    call gc_list_merge_from_shard
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .merge_ts_loop
.merge_ts_done:

    ; ---- Phase 1: Strip shard tags & set gc_refs = total refcount in GCG_YOUNG ----
    mov rbx, [r12 + PyGC_Head.gc_next]
.phase1_loop:
    cmp rbx, r12
    je .phase1_done

    ; Strip low 3 shard-tag bits from gc_next so all STW lists are tag-0
    mov rax, [rbx + PyGC_Head.gc_next]
    and rax, GC_NEXT_MASK
    mov [rbx + PyGC_Head.gc_next], rax
    mov r13, rax                        ; save next

    lea rdi, [rbx + GC_HEAD_SIZE]
    call obj_get_refcount
    mov rcx, rax

    shl rcx, GC_PREV_SHIFT
    or rcx, GC_PREV_MASK_COLLECTING
    mov rdx, [rbx + PyGC_Head.gc_prev]
    and rdx, GC_PREV_MASK_FINALIZED
    or rcx, rdx
    mov [rbx + PyGC_Head.gc_prev], rcx

    mov rbx, r13
    jmp .phase1_loop
.phase1_done:

    ; ---- Phase 2: Traverse all objects, decrement gc_refs of targets ----
    mov rbx, [r12 + PyGC_Head.gc_next]
.phase2_loop:
    cmp rbx, r12
    je .phase2_done

    lea r13, [rbx + GC_HEAD_SIZE]
    mov rax, [r13 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_traverse]
    test rax, rax
    jz .phase2_next

    push rbx
    push rbx                            ; keep rsp 16-aligned
    mov rdi, r13
    lea r14, [rel gc_visit_decref]
    call rax
    pop rbx
    pop rbx

.phase2_next:
    mov rbx, [rbx + PyGC_Head.gc_next]
    jmp .phase2_loop
.phase2_done:

    ; ---- Phase 3: Partition into reachable (GCG_YOUNG) vs unreachable ----
    mov r14, r12                        ; prev (starts at young sentinel)
    mov rbx, [r12 + PyGC_Head.gc_next]
.phase3_loop:
    cmp rbx, r12
    je .phase3_done

    mov r13, [rbx + PyGC_Head.gc_next]

    mov rax, [rbx + PyGC_Head.gc_prev]
    mov rdx, rax
    and rdx, GC_PREV_MASK_FINALIZED
    shr rax, GC_PREV_SHIFT
    test rax, rax
    jnz .phase3_keep

    mov [r14 + PyGC_Head.gc_next], r13

    mov rdi, rbx
    mov rsi, r15
    call gc_list_append

    mov rax, [rbx + PyGC_Head.gc_prev]
    or rax, GC_PREV_MASK_COLLECTING
    or rax, rdx
    mov [rbx + PyGC_Head.gc_prev], rax
    jmp .phase3_next

.phase3_keep:
    mov rax, r14
    or rax, rdx
    mov [rbx + PyGC_Head.gc_prev], rax
    mov r14, rbx

.phase3_next:
    mov rbx, r13
    jmp .phase3_loop
.phase3_done:
    mov [r12 + PyGC_Head.gc_prev], r14

    ; ---- Phase 4: Traverse reachable roots, rescue transitively reachable ----
    mov [rel gc_reachable_sentinel], r12
    mov rbx, [r12 + PyGC_Head.gc_next]
.phase4_loop:
    cmp rbx, r12
    je .phase4_done

    lea r13, [rbx + GC_HEAD_SIZE]
    mov rax, [r13 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_traverse]
    test rax, rax
    jz .phase4_next

    push rbx
    push rbx
    mov rdi, r13
    lea r14, [rel gc_visit_reachable]
    call rax
    pop rbx
    pop rbx

.phase4_next:
    mov rbx, [rbx + PyGC_Head.gc_next]
    jmp .phase4_loop
.phase4_done:

    ; Untrack plain tuples in GCG_YOUNG whose elements are all non-GC or
    ; already-untracked plain tuples (CPython's untrack_tuples /
    ; _PyTuple_MaybeUntrack).  Walking forward in allocation order untracks
    ; nested tuple trees (e.g. binary trees) bottom-up in a single pass.
    extern tuple_type
    lea r8, [rel tuple_type]
    mov rbx, [r12 + PyGC_Head.gc_next]
.ut_loop:
    cmp rbx, r12
    je .ut_done
    mov r13, [rbx + PyGC_Head.gc_next]  ; save next before possible unlink
    lea rdi, [rbx + GC_HEAD_SIZE]
    cmp [rdi + PyObject.ob_type], r8
    jne .ut_next
    mov rcx, [rdi + PyTupleObject.ob_size]
    test rcx, rcx
    jz .ut_unlink
    mov rsi, [rdi + PyTupleObject.ob_item]
.ut_elem:
    dec rcx
    js .ut_unlink                       ; every element is atomic or untracked
    mov rax, [rsi + rcx * 8]
    test rax, rax
    jz .ut_next                         ; NULL = half-built tuple: keep tracked!
    V_TEST_PTR rax, rdx
    ja .ut_elem                         ; SmallInt / float immediate
    mov rdx, [rax + PyObject.ob_type]
    test qword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC | TYPE_FLAG_METATYPE
    jz .ut_elem                         ; atomic non-GC, non-type object
    cmp rdx, r8                         ; only trust untracked exact tuple_type
    jne .ut_next
    cmp qword [rax - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    je .ut_elem
    jmp .ut_next
.ut_unlink:
    mov rax, [rbx + PyGC_Head.gc_prev]
    and rax, GC_PREV_MASK
    mov [rax + PyGC_Head.gc_next], r13
    mov rdx, [r13 + PyGC_Head.gc_prev]
    and rdx, ~GC_PREV_MASK
    or rax, rdx
    mov [r13 + PyGC_Head.gc_prev], rax
    mov qword [rbx + PyGC_Head.gc_next], 0
    and qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
.ut_next:
    mov rbx, r13
    jmp .ut_loop
.ut_done:

    ; Promote reachable GCG_YOUNG immediately into shard 0's target generation
    mov eax, [rbp - GCG_TGEN]
    shl eax, 4
    lea rsi, [rel gc_shards]
    add rsi, rax                        ; &gc_shards[0].gen[target_gen]
    mov rdi, r12                        ; &GCG_YOUNG
    xor edx, edx                        ; tag 0
    call gc_list_merge_from_shard

    ; Snapshot GCG_UNREACH into unreach_arr, taking temp +1 ref, unlinking
    ; (preserving GC_PREV_MASK_FINALIZED), and detaching weakrefs inside STW.
    xor r13d, r13d                      ; count
    mov rbx, [r15 + PyGC_Head.gc_next]
.snap_cnt:
    cmp rbx, r15
    je .snap_cnt_done
    inc r13
    mov rbx, [rbx + PyGC_Head.gc_next]
    jmp .snap_cnt
.snap_cnt_done:
    test r13, r13
    jz .stw_a_done

    mov [rbp - GCG_UNR_LEN], r13
    lea rdi, [r13 * 8]
    call malloc wrt ..plt
    test rax, rax
    jz .stw_a_oom
    mov [rbp - GCG_UNR_BUF], rax

    ; Detach weakrefs for unreachable objects BEFORE unlinking clears
    ; GC_PREV_MASK_COLLECTING, so weakref_detach_for_gc can skip callbacks
    ; for weakrefs that are themselves part of the unreachable cycle.
    cmp qword [rel weakref_live], 0
    je .snap_wr_done
    mov rbx, [r15 + PyGC_Head.gc_next]
.snap_wr_loop:
    cmp rbx, r15
    je .snap_wr_done
    mov r13, [rbx + PyGC_Head.gc_next]
    lea rdi, [rbx + GC_HEAD_SIZE]
    call weakref_trash_clear
    lea rdi, [rbx + GC_HEAD_SIZE]
    call weakref_detach_for_gc
    test rax, rax
    jz .snap_wr_next
    mov rcx, [rbp - GCG_WR_LEN]
    cmp rcx, [rbp - GCG_WR_CAP]
    jb .wr_push
    mov rdx, [rbp - GCG_WR_CAP]
    test rdx, rdx
    jnz .wr_double
    mov edx, 16
    jmp .wr_grow
.wr_double:
    shl rdx, 1
.wr_grow:
    push rax
    push rdx
    mov rdi, [rbp - GCG_WR_BUF]
    lea rsi, [rdx * 8]
    call realloc wrt ..plt
    pop rdx
    pop rcx                             ; saved WC_LIST
    test rax, rax
    jz .stw_a_oom
    mov [rbp - GCG_WR_BUF], rax
    mov [rbp - GCG_WR_CAP], rdx
    mov rax, rcx
    mov rcx, [rbp - GCG_WR_LEN]
.wr_push:
    mov rdx, [rbp - GCG_WR_BUF]
    mov [rdx + rcx * 8], rax
    inc qword [rbp - GCG_WR_LEN]
.snap_wr_next:
    mov rbx, r13
    jmp .snap_wr_loop
.snap_wr_done:

    xor r14d, r14d                      ; index
    mov rbx, [r15 + PyGC_Head.gc_next]
.snap_loop:
    cmp rbx, r15
    je .snap_done
    mov r13, [rbx + PyGC_Head.gc_next]

    ; Unlink node while preserving GC_PREV_MASK_FINALIZED for obj_dealloc
    mov qword [rbx + PyGC_Head.gc_next], 0
    and qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED

    lea rdi, [rbx + GC_HEAD_SIZE]       ; obj
    extern sharded_rc_demote_obj_stw
    call sharded_rc_demote_obj_stw
    INCREF rdi
    mov rax, [rbp - GCG_UNR_BUF]
    mov [rax + r14 * 8], rdi
    inc r14

    mov rbx, r13
    jmp .snap_loop
.snap_done:
    mov [r15 + PyGC_Head.gc_next], r15
    mov [r15 + PyGC_Head.gc_prev], r15

.stw_a_done:
    call stw_start_world

    ;; ========================================================================
    ;; UNLOCKED PHASE: BRC deferred frees, weakref callbacks, PEP 442 finalizers
    ;; ========================================================================
    mov rax, [rbp - GCG_BRC_LEN]
    or rax, [rbp - GCG_QSBR_LEN]
    or rax, [rbp - GCG_SRC_LEN]
    push rax
    sub rsp, 8
    mov rdi, [rbp - GCG_BRC_BUF]
    mov rsi, [rbp - GCG_BRC_LEN]
    call gc_drain_brc_buf
    mov qword [rbp - GCG_BRC_BUF], 0
    mov qword [rbp - GCG_BRC_LEN], 0
    mov rdi, [rbp - GCG_QSBR_BUF]
    mov rsi, [rbp - GCG_QSBR_LEN]
    extern ic_qsbr_decref_buf
    call ic_qsbr_decref_buf
    mov qword [rbp - GCG_QSBR_BUF], 0
    mov qword [rbp - GCG_QSBR_LEN], 0
    mov rdi, [rbp - GCG_SRC_BUF]
    mov rsi, [rbp - GCG_SRC_LEN]
    call ic_qsbr_decref_buf
    mov qword [rbp - GCG_SRC_BUF], 0
    mov qword [rbp - GCG_SRC_LEN], 0
    add rsp, 8
    pop rax
    test rax, rax
    jz .stw_a_fixpoint_done
    call gc_drain_deferred_fixpoint
.stw_a_fixpoint_done:

    ; Invoke detached weakref callbacks outside STW
    mov r12, [rbp - GCG_WR_BUF]
    test r12, r12
    jz .wr_cb_done
    mov r13, [rbp - GCG_WR_LEN]
    xor r14d, r14d
.wr_cb_loop:
    cmp r14, r13
    jae .wr_cb_free
    mov rdi, [r12 + r14 * 8]
    call weakref_run_callbacks
    inc r14
    jmp .wr_cb_loop
.wr_cb_free:
    mov rdi, r12
    call free wrt ..plt
    mov qword [rbp - GCG_WR_BUF], 0
    mov qword [rbp - GCG_WR_LEN], 0
.wr_cb_done:

    ; Nothing unreachable? Skip finalizers and Phase 5.
    mov r13, [rbp - GCG_UNR_LEN]
    test r13, r13
    jz .phase5_done

    ; ---- Phase 4.5a: Run PEP 442 __del__ and asyncgen finalizers (FIFO) ----
    mov r12, [rbp - GCG_UNR_BUF]
    xor r14d, r14d
.fin_loop:
    cmp r14, r13
    jae .fin_gen_init
    mov rbx, [r12 + r14 * 8]            ; obj
    inc r14

    ; Already finalized in an earlier collection?
    test qword [rbx - GC_HEAD_SIZE + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    jnz .fin_loop

    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAS_DEL
    jnz .fin_call

    ; Check active async generator finalizer
    lea rcx, [rel async_gen_type]
    cmp rax, rcx
    jne .fin_loop
    cmp qword [rbx + PyGenObject.ag_finalizer], 0
    je .fin_loop
    mov rax, [rbx + PyGenObject.gi_frame]
    test rax, rax
    jz .fin_loop
    cmp qword [rax + PyFrame.instr_ptr], 0
    je .fin_loop

.fin_call:
    mov rdi, rbx
    call gc_mark_finalized
    test eax, eax
    jnz .fin_loop
    mov qword [rbp - GCG_RANFIN], 1
    mov rdi, rbx
    call obj_call_finalizer
    jmp .fin_loop

    ; ---- Phase 4.5b: Finalize suspended generators/coroutines (LIFO) ----
    ; Inner generators created inside an outer generator's frame live at higher
    ; indices; closing them in reverse order preserves Python's LIFO unwinding
    ; order even while unreach_arr holds temp +1 refs on all cycle members.
.fin_gen_init:
    mov r14, r13
.fin_gen_loop:
    test r14, r14
    jz .fin_done
    dec r14
    mov rbx, [r12 + r14 * 8]

    test qword [rbx - GC_HEAD_SIZE + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    jnz .fin_gen_loop

    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel gen_type]
    cmp rax, rcx
    je .fin_is_gen
    lea rcx, [rel coro_type]
    cmp rax, rcx
    jne .fin_gen_loop
.fin_is_gen:
    mov rdx, [rbx + PyGenObject.gi_frame]
    test rdx, rdx
    jz .fin_gen_loop
    cmp qword [rbx + PyGenObject.gi_started], 0
    jne .fin_gen_susp
    lea rcx, [rel coro_type]
    cmp rax, rcx
    jne .fin_gen_loop
    jmp .fin_call_gen
.fin_gen_susp:
    cmp qword [rdx + PyFrame.instr_ptr], 0
    je .fin_gen_loop
.fin_call_gen:
    mov rdi, rbx
    call gc_mark_finalized
    test eax, eax
    jnz .fin_gen_loop
    mov qword [rbp - GCG_RANFIN], 1
    mov rdi, rbx
    call gen_gc_finalize
    jmp .fin_gen_loop
.fin_done:

    ; If no finalizer ran, nothing could have been resurrected.
    cmp qword [rbp - GCG_RANFIN], 0
    je .resurrect_done

    ;; ========================================================================
    ;; STW PHASE B: resurrection recount over unreach_arr (subtract temp +1)
    ;; ========================================================================
    call stw_stop_world

    call brc_drain_all_stw
    mov [rbp - GCG_BRC_BUF], rax
    mov [rbp - GCG_BRC_LEN], rdx
    call sharded_rc_sync_stw
    mov [rbp - GCG_SRC_BUF], rax
    mov [rbp - GCG_SRC_LEN], rdx

    lea r12, [rbp - GCG_YOUNG]
    mov [r12 + PyGC_Head.gc_next], r12
    mov [r12 + PyGC_Head.gc_prev], r12
    lea r15, [rbp - GCG_UNREACH]
    mov [r15 + PyGC_Head.gc_next], r15
    mov [r15 + PyGC_Head.gc_prev], r15

    ; Re-link unreach_arr into GCG_UNREACH with gc_refs = refcount - 1
    mov r13, [rbp - GCG_UNR_BUF]
    mov r14, [rbp - GCG_UNR_LEN]
    xor ebx, ebx
.res_link_loop:
    cmp rbx, r14
    jae .res_link_done
    mov rdi, [r13 + rbx * 8]            ; obj
    inc rbx
    lea rcx, [rdi - GC_HEAD_SIZE]
    ; Safety: if already re-tracked somehow, unlink first
    cmp qword [rcx + PyGC_Head.gc_next], 0
    je .res_not_tracked
    push rdi
    push rcx
    mov rdi, rcx
    call gc_list_remove
    pop rcx
    pop rdi
.res_not_tracked:
    mov rdx, [rcx + PyGC_Head.gc_prev]
    and rdx, GC_PREV_MASK_FINALIZED
    push rdi
    push rcx
    push rdx
    push rdx                            ; 16-align
    mov rdi, rcx
    mov rsi, r15
    call gc_list_append
    pop rdx
    pop rdx
    pop rcx
    pop rdi
    or [rcx + PyGC_Head.gc_prev], rdx
    jmp .res_link_loop
.res_link_done:

    ; res1: gc_refs = obj_get_refcount(obj) - 1 (account for our temp +1 ref)
    mov rbx, [r15 + PyGC_Head.gc_next]
.res1_loop:
    cmp rbx, r15
    je .res1_done
    lea rdi, [rbx + GC_HEAD_SIZE]
    call obj_get_refcount
    dec rax
    jns .res1_nonneg
    xor eax, eax
.res1_nonneg:
    shl rax, GC_PREV_SHIFT
    or rax, GC_PREV_MASK_COLLECTING
    mov rdx, [rbx + PyGC_Head.gc_prev]
    and rdx, GC_PREV_MASK_FINALIZED
    or rax, rdx
    mov [rbx + PyGC_Head.gc_prev], rax
    mov rbx, [rbx + PyGC_Head.gc_next]
    jmp .res1_loop
.res1_done:

    ; res2: traverse unreachable set, decrementing internal references
    mov rbx, [r15 + PyGC_Head.gc_next]
.res2_loop:
    cmp rbx, r15
    je .res2_done
    lea r13, [rbx + GC_HEAD_SIZE]
    mov rax, [r13 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_traverse]
    test rax, rax
    jz .res2_next
    push rbx
    push rbx
    mov rdi, r13
    lea r14, [rel gc_visit_decref]
    call rax
    pop rbx
    pop rbx
.res2_next:
    mov rbx, [rbx + PyGC_Head.gc_next]
    jmp .res2_loop
.res2_done:

    ; res3: partition into still-unreachable (r15) vs resurrected (r12)
    mov rbx, [r15 + PyGC_Head.gc_next]
    mov [r15 + PyGC_Head.gc_next], r15
    mov [r15 + PyGC_Head.gc_prev], r15
.res3_loop:
    cmp rbx, r15
    je .res3_done
    mov r13, [rbx + PyGC_Head.gc_next]
    mov r14, [rbx + PyGC_Head.gc_prev]
    mov rax, r14
    shr rax, GC_PREV_SHIFT
    and r14, GC_PREV_MASK_FINALIZED
    test rax, rax
    jnz .res3_alive

    mov rdi, rbx
    mov rsi, r15
    call gc_list_append
    or r14, GC_PREV_MASK_COLLECTING
    or [rbx + PyGC_Head.gc_prev], r14
    jmp .res3_next

.res3_alive:
    mov rdi, rbx
    mov rsi, r12
    call gc_list_append
    or [rbx + PyGC_Head.gc_prev], r14

.res3_next:
    mov rbx, r13
    jmp .res3_loop
.res3_done:

    ; res4: transitive rescue from resurrected roots
    mov [rel gc_reachable_sentinel], r12
    mov rbx, [r12 + PyGC_Head.gc_next]
.res4_loop:
    cmp rbx, r12
    je .res4_done
    lea r13, [rbx + GC_HEAD_SIZE]
    mov rax, [r13 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_traverse]
    test rax, rax
    jz .res4_next
    push rbx
    push rbx
    mov rdi, r13
    lea r14, [rel gc_visit_reachable]
    call rax
    pop rbx
    pop rbx
.res4_next:
    mov rbx, [rbx + PyGC_Head.gc_next]
    jmp .res4_loop
.res4_done:

    ; Collect resurrected objects into GCG_RES_BUF so we drop temp +1 after STW
    xor r13d, r13d
    mov rbx, [r12 + PyGC_Head.gc_next]
.res_cnt_loop:
    cmp rbx, r12
    je .res_cnt_done
    inc r13
    mov rbx, [rbx + PyGC_Head.gc_next]
    jmp .res_cnt_loop
.res_cnt_done:
    test r13, r13
    jz .res_no_rescued

    mov [rbp - GCG_RES_LEN], r13
    lea rdi, [r13 * 8]
    call malloc wrt ..plt
    test rax, rax
    jz .stw_b_oom
    mov [rbp - GCG_RES_BUF], rax

    xor r14d, r14d
    mov rbx, [r12 + PyGC_Head.gc_next]
.res_cap_loop:
    cmp rbx, r12
    je .res_cap_done
    lea rax, [rbx + GC_HEAD_SIZE]
    mov rcx, [rbp - GCG_RES_BUF]
    mov [rcx + r14 * 8], rax
    inc r14
    mov rbx, [rbx + PyGC_Head.gc_next]
    jmp .res_cap_loop
.res_cap_done:

    ; Promote resurrected GCG_YOUNG into shard 0's target generation
    mov eax, [rbp - GCG_TGEN]
    shl eax, 4
    lea rsi, [rel gc_shards]
    add rsi, rax
    mov rdi, r12
    xor edx, edx
    call gc_list_merge_from_shard

.res_no_rescued:
    ; Rebuild unreach_arr in-place from remaining GCG_UNREACH (K <= N)
    xor r14d, r14d
    mov rbx, [r15 + PyGC_Head.gc_next]
.res_unr_loop:
    cmp rbx, r15
    je .res_unr_done
    mov r13, [rbx + PyGC_Head.gc_next]
    mov qword [rbx + PyGC_Head.gc_next], 0
    and qword [rbx + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    lea rax, [rbx + GC_HEAD_SIZE]
    mov rcx, [rbp - GCG_UNR_BUF]
    mov [rcx + r14 * 8], rax
    inc r14
    mov rbx, r13
    jmp .res_unr_loop
.res_unr_done:
    mov [rbp - GCG_UNR_LEN], r14
    mov [r15 + PyGC_Head.gc_next], r15
    mov [r15 + PyGC_Head.gc_prev], r15

    call stw_start_world

    ; Drop deferred BRC objects and temp +1 refs on resurrected objects unlocked
    mov rdi, [rbp - GCG_BRC_BUF]
    mov rsi, [rbp - GCG_BRC_LEN]
    call gc_drain_brc_buf
    mov qword [rbp - GCG_BRC_BUF], 0
    mov qword [rbp - GCG_BRC_LEN], 0
    mov rdi, [rbp - GCG_QSBR_BUF]
    mov rsi, [rbp - GCG_QSBR_LEN]
    call ic_qsbr_decref_buf
    mov qword [rbp - GCG_QSBR_BUF], 0
    mov qword [rbp - GCG_QSBR_LEN], 0
    mov rdi, [rbp - GCG_SRC_BUF]
    mov rsi, [rbp - GCG_SRC_LEN]
    call ic_qsbr_decref_buf
    mov qword [rbp - GCG_SRC_BUF], 0
    mov qword [rbp - GCG_SRC_LEN], 0

    mov rdi, [rbp - GCG_RES_BUF]
    mov rsi, [rbp - GCG_RES_LEN]
    call gc_drain_obj_buf
    mov qword [rbp - GCG_RES_BUF], 0
    mov qword [rbp - GCG_RES_LEN], 0

.resurrect_done:

    ; ---- Count remaining unreachable objects & report DEBUG_COLLECTABLE ----
    mov r13, [rbp - GCG_UNR_LEN]
    mov [rbp - GCG_FOUND], r13
    test r13, r13
    jz .phase5_done

    test qword [rel gc_debug], GC_DEBUG_COLLECTABLE
    jz .count_done
    mov r12, [rbp - GCG_UNR_BUF]
    xor r14d, r14d
.report_loop:
    cmp r14, r13
    jae .count_done
    mov rdi, [r12 + r14 * 8]
    lea rsi, [rel gcd_s_coll]
    call gcd_report
    inc r14
    jmp .report_loop
.count_done:

    ; ---- DEBUG_SAVEALL: append unreachable set to gc.garbage and re-track ----
    test qword [rel gc_debug], GC_DEBUG_SAVEALL
    jz .no_saveall
    cmp qword [rel gc_garbage_list], 0
    je .no_saveall

    mov r12, [rbp - GCG_UNR_BUF]
    mov r13, [rbp - GCG_UNR_LEN]
    xor r14d, r14d
.saveall_loop:
    cmp r14, r13
    jae .phase5_done
    mov rbx, [r12 + r14 * 8]
    inc r14

    mov rdi, [rel gc_garbage_list]
    mov rsi, rbx
    call list_append          ; err: cleared just below -- collector cannot fail
    cmp rax, -1
    jne .saveall_kept
    call exc_fetch
    mov rdi, rax
    XDECREF_V rdi, rax
.saveall_kept:
    mov rdi, rbx
    mov esi, [rbp - GCG_TGEN]
    call gc_retrack_survivor
    mov rdi, rbx
    call obj_decref
    jmp .saveall_loop

.no_saveall:

    ; ---- Phase 5: Clear unreachable objects unlocked, then drop temp refs ----
    ; Pass 5a: invoke tp_clear on every unreachable object while temp +1 refs
    ; keep all cycle members alive across peer tp_clear calls.
    mov r12, [rbp - GCG_UNR_BUF]
    mov r13, [rbp - GCG_UNR_LEN]
    xor r14d, r14d
.p5_clear_loop:
    cmp r14, r13
    jae .p5_drop_init
    mov rbx, [r12 + r14 * 8]
    inc r14
    mov rax, [rbx + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_clear]
    test rax, rax
    jz .p5_clear_loop
    mov rdi, rbx
    call rax
    jmp .p5_clear_loop

    ; Pass 5b: drop temp +1 refs on objects with no remaining peer refs first
    ; (so non-clearable containers like tuple subclasses free their refs while
    ; peer objects such as functions still retain their temp +1 ref), then
    ; re-track any genuine survivors and drop the remaining temp +1 refs.
.p5_drop_init:
    xor r14d, r14d
.p5_drop_leaf_loop:
    cmp r14, r13
    jae .p5_drop_rem_init
    mov rbx, [r12 + r14 * 8]
    mov rdi, rbx
    call obj_get_refcount
    cmp rax, 1
    jg .p5_drop_leaf_next
    mov qword [r12 + r14 * 8], 0
    mov rdi, rbx
    call obj_decref
.p5_drop_leaf_next:
    inc r14
    jmp .p5_drop_leaf_loop
.p5_drop_rem_init:
    xor r14d, r14d
.p5_drop_loop:
    cmp r14, r13
    jae .phase5_done
    mov rbx, [r12 + r14 * 8]
    inc r14
    test rbx, rbx
    jz .p5_drop_loop
    mov rdi, rbx
    call obj_get_refcount
    cmp rax, 1
    jle .p5_do_decref
    mov rdi, rbx
    mov esi, [rbp - GCG_TGEN]
    call gc_retrack_survivor
.p5_do_decref:
    mov rdi, rbx
    call obj_decref
    jmp .p5_drop_loop

.phase5_done:
    cmp qword [rbp - GCG_UNR_LEN], 0
    je .p5_no_fixpoint
    call gc_drain_deferred_fixpoint
.p5_no_fixpoint:
    mov rdi, [rbp - GCG_UNR_BUF]
    test rdi, rdi
    jz .no_free_unr
    call free wrt ..plt
    mov qword [rbp - GCG_UNR_BUF], 0
.no_free_unr:

    test qword [rel gc_debug], GC_DEBUG_STATS
    jz .no_stats_done
    lea rdi, [rel gcd_s_done]
    call gcd_puts
    mov rdi, [rbp - GCG_FOUND]
    call gcd_putu
    lea rdi, [rel gcd_s_unre]
    call gcd_puts
.no_stats_done:

    ; Record stats, reset gen0 allocation counters, and release gc_collecting
    ; BEFORE cascading to gen1/gen2.  Resetting GCS_COUNT here (at the end of
    ; collection, right before clearing gc_collecting) prevents allocations made
    ; while gc_collecting == 1 (e.g. during finalizers or by peer threads) from
    ; leaving a shard above threshold on the very next gc_track().
    mov rax, [rbp - GCG_FOUND]
    mov ecx, [rbp - GCG_GEN]
    imul rcx, rcx, 24
    lea rdx, [rel gc_stat_counters]
    inc qword [rdx + rcx]
    add [rdx + rcx + 8], rax

    cmp qword [rel gc_callbacks_list], 0
    je .no_cb_stop
    lea rdi, [rel gc_cb_stop]
    mov esi, [rbp - GCG_GEN]
    mov rdx, [rbp - GCG_FOUND]
    ; PEP 442 has no legacy tp_del uncollectables (matching gc_stat_counters
    ; and CPython 3.12, which also reports uncollectable=0 under DEBUG_SAVEALL).
    xor ecx, ecx
    call gc_invoke_callbacks
.no_cb_stop:

    cmp byte [rel rt_threaded], 0
    jne .gc_zero_cnts_mt
    mov qword [gs:ThreadState.ts_gen0_count], 0
    lea rcx, [rel gc_shards]
    xor edx, edx
.gc_zero_cnts:
    mov qword [rcx + GCS_COUNT], 0
    add rcx, GC_SHARD_STRIDE
    inc edx
    cmp edx, GC_NSHARDS
    jb .gc_zero_cnts
    jmp .gc_zero_done

.gc_zero_cnts_mt:
    mov qword [gs:ThreadState.ts_gen0_count], 0
    lea rbx, [rel gc_shards]
    xor r12d, r12d
.gc_zero_mt_loop:
    lea rdi, [rbx + GCS_LOCK]
    call rt_mutex_lock
    mov qword [rbx + GCS_COUNT], 0
    lea rdi, [rbx + GCS_LOCK]
    call rt_mutex_unlock
    add rbx, GC_SHARD_STRIDE
    inc r12d
    cmp r12d, GC_NSHARDS
    jb .gc_zero_mt_loop

.gc_zero_done:
    ; Update gen1/gen2 collection counters while gc_collecting is still held,
    ; recording any cascaded generation in ebx before releasing gc_collecting.
    xor ebx, ebx
    mov eax, [rbp - GCG_GEN]
    test eax, eax
    jz .check_gen1
    mov qword [rel gc_gen1_collections], 0
    cmp eax, 1
    je .inc_gen2_colls
    mov qword [rel gc_gen2_collections], 0
    jmp .release_collecting

.check_gen1:
    inc qword [rel gc_gen1_collections]
    mov rax, [rel gc_gen1_collections]
    cmp rax, [rel gc_gen1_threshold]
    jl .release_collecting
    mov qword [rel gc_gen1_collections], 0
    mov ebx, 1
    jmp .release_collecting

.inc_gen2_colls:
    inc qword [rel gc_gen2_collections]
    mov rax, [rel gc_gen2_collections]
    cmp rax, [rel gc_gen2_threshold]
    jl .release_collecting
    mov qword [rel gc_gen2_collections], 0
    mov ebx, 2

.release_collecting:
    mov qword [gs:ThreadState.gc_collect_rsp], 0
    HG_HAPPENS_BEFORE_SYM gc_collecting
    mov qword [rel gc_collecting], 0

    test ebx, ebx
    jz .collect_done
    mov edi, ebx
    call gc_collect_gen

.collect_done:
    mov rax, [rbp - GCG_FOUND]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.already_collecting:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.stw_a_oom:
.stw_b_oom:
    call stw_start_world
    CSTRING rdi, "out of memory in gc_collect_gen"
    call fatal_error
END_FUNC gc_collect_gen

;; ============================================================================
;; gc_invoke_callbacks(rdi = phase cstr, esi = generation, rdx = collected,
;;                     rcx = uncollectable) -> void
;;
;; Invoke every callable currently registered in gc.callbacks with
;; (phase, {"generation": gen, "collected": n, "uncollectable": u}).
;; Saves/restores any outer pending exception and kw_names_pending; errors
;; raised by callbacks are written via traceback_print_unraisable.
;; ============================================================================
GIC_PHASE_S equ 8
GIC_GEN     equ 16
GIC_COLL    equ 24
GIC_UNCOLL  equ 32
GIC_EXC     equ 40
GIC_KW      equ 48
GIC_ARGS    equ 64          ; 2 Values: phase str, info dict
GIC_I       equ 72
GIC_CB      equ 80
GIC_FRAME   equ 80          ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL gc_invoke_callbacks, GIC_FRAME
    push rbx
    push r12

    mov rbx, [rel gc_callbacks_list]
    test rbx, rbx
    jz .gic_ret
    cmp qword [rbx + PyListObject.ob_size], 0
    jle .gic_ret

    mov [rbp - GIC_PHASE_S], rdi
    movsxd rax, esi
    mov [rbp - GIC_GEN], rax
    mov [rbp - GIC_COLL], rdx
    mov [rbp - GIC_UNCOLL], rcx

    ; Protect any in-flight exception and pending kwarg names.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - GIC_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - GIC_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    ; Build phase str and info dict.
    mov rdi, [rbp - GIC_PHASE_S]
    call str_from_cstr_heap
    test rax, rax
    jz .gic_restore
    mov [rbp - GIC_ARGS], rax

    call dict_new
    test rax, rax
    jz .gic_drop_phase
    mov [rbp - GIC_ARGS + 8], rax
    mov r12, rax

    ; info["generation"] = gen
    mov rdi, [rbp - GIC_GEN]
    call val_from_i64
    push rax
    sub rsp, 8
    lea rdi, [rel gc_cb_k_gen]
    call str_from_cstr_heap
    mov rdx, [rsp + 8]
    mov rdi, r12
    mov rsi, rax
    push rax
    sub rsp, 8
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref
    add rsp, 8
    pop rax
    DECREF_V rax, rcx

    ; info["collected"] = collected
    mov rdi, [rbp - GIC_COLL]
    call val_from_i64
    push rax
    sub rsp, 8
    lea rdi, [rel gc_cb_k_coll]
    call str_from_cstr_heap
    mov rdx, [rsp + 8]
    mov rdi, r12
    mov rsi, rax
    push rax
    sub rsp, 8
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref
    add rsp, 8
    pop rax
    DECREF_V rax, rcx

    ; info["uncollectable"] = uncollectable
    mov rdi, [rbp - GIC_UNCOLL]
    call val_from_i64
    push rax
    sub rsp, 8
    lea rdi, [rel gc_cb_k_uncoll]
    call str_from_cstr_heap
    mov rdx, [rsp + 8]
    mov rdi, r12
    mov rsi, rax
    push rax
    sub rsp, 8
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref
    add rsp, 8
    pop rax
    DECREF_V rax, rcx

    mov qword [rbp - GIC_I], 0
.gic_loop:
    mov rbx, [rel gc_callbacks_list]
    test rbx, rbx
    jz .gic_drop_info
    OBJ_LOCK rbx
    mov rax, [rbp - GIC_I]
    cmp rax, [rbx + PyListObject.ob_size]
    jge .gic_unlock_drop
    mov rcx, [rbx + PyListObject.ob_item]
    test rcx, rcx
    jz .gic_unlock_drop
    mov rdi, [rcx + rax * 8]
    mov [rbp - GIC_CB], rdi
    INCREF_V rdi, rdx
    OBJ_UNLOCK rbx
    lea rsi, [rbp - GIC_ARGS]
    mov edx, 2
    call obj_call_n             ; err: 0 reported via traceback_print_unraisable
    ERR_NULL .gic_cb_err
    DECREF_V rax, rcx
    jmp .gic_cb_next
.gic_unlock_drop:
    OBJ_UNLOCK rbx
    jmp .gic_drop_info
.gic_cb_err:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .gic_cb_next
    mov qword [gs:ThreadState.current_exception], 0
    push rdi
    sub rsp, 8
    mov rsi, [rbp - GIC_CB]
    call traceback_print_unraisable
    add rsp, 8
    pop rdi
    call obj_decref
.gic_cb_next:
    mov rax, [rbp - GIC_CB]
    DECREF_V rax, rcx
    inc qword [rbp - GIC_I]
    jmp .gic_loop

.gic_drop_info:
    mov rdi, [rbp - GIC_ARGS + 8]
    call obj_decref
.gic_drop_phase:
    mov rdi, [rbp - GIC_ARGS]
    call obj_decref
.gic_restore:
    mov rax, [rbp - GIC_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rax, [rbp - GIC_EXC]
    mov [gs:ThreadState.current_exception], rax
.gic_ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_invoke_callbacks

section .rodata
gc_cb_start:    db "start", 0
gc_cb_stop:     db "stop", 0
gc_cb_k_gen:    db "generation", 0
gc_cb_k_coll:   db "collected", 0
gc_cb_k_uncoll: db "uncollectable", 0
section .text

;; ============================================================================
;; gc_visit_decref(rdi=obj) -> nothing
;; Visit callback for Phase 2 / res2: decrement gc_refs of visited object.
;; ============================================================================
DEF_FUNC_BARE gc_visit_decref
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .skip
    GC_SKIP_STATIC_TYPE rdi, rax, .skip
    lea rax, [rdi - GC_HEAD_SIZE]
    cmp qword [rax + PyGC_Head.gc_next], 0
    je .skip
    mov rcx, [rax + PyGC_Head.gc_prev]
    test rcx, GC_PREV_MASK_COLLECTING
    jz .skip
    mov rdx, rcx
    and rdx, ~GC_PREV_MASK
    shr rcx, GC_PREV_SHIFT
    dec rcx
    jns .store
    xor ecx, ecx
.store:
    shl rcx, GC_PREV_SHIFT
    or rcx, rdx
    mov [rax + PyGC_Head.gc_prev], rcx
.skip:
    ret
END_FUNC gc_visit_decref

;; ============================================================================
;; gc_visit_reachable(rdi=obj) -> nothing
;; Visit callback for Phase 4 / res4: move node from unreachable to reachable.
;; ============================================================================
GVR_FIN   equ 8
GVR_FRAME equ 24           ; + 1 push = 32, 16-aligned
DEF_FUNC gc_visit_reachable, GVR_FRAME
    push rbx

    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .done
    GC_SKIP_STATIC_TYPE rdi, rax, .done
    lea rbx, [rdi - GC_HEAD_SIZE]
    cmp qword [rbx + PyGC_Head.gc_next], 0
    je .done

    mov rax, [rbx + PyGC_Head.gc_prev]
    test rax, GC_PREV_MASK_COLLECTING
    jz .done

    and rax, GC_PREV_MASK_FINALIZED
    mov [rbp - GVR_FIN], rax

    mov rdi, rbx
    call gc_list_remove

    mov rdi, rbx
    mov rsi, [rel gc_reachable_sentinel]
    call gc_list_append
    mov rax, [rbp - GVR_FIN]
    or [rbx + PyGC_Head.gc_prev], rax

.done:
    pop rbx
    leave
    ret
END_FUNC gc_visit_reachable

;; ============================================================================
;; gc_freeze() -> nothing
;; Move all tracked objects from gen 0..2 across all 8 shards into the
;; permanent generation (gc_permanent_head, tag 0) so gc.collect() skips them.
;; ============================================================================
global gc_freeze
DEF_FUNC gc_freeze, 8                   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13

    ; Serialize against any concurrent collection before stopping the world.
.gf_try_lock:
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [rel gc_collecting], rcx
    jnz .gf_done

    call stw_stop_world

    lea r12, [rel gc_permanent_head]
    xor r13d, r13d                      ; g = 0..2
.gf_gen_loop:
    cmp r13d, 2
    jg .gf_strip_tags
    mov eax, r13d
    shl eax, 4                          ; g * 16
    push rax
    sub rsp, 8
    xor ebx, ebx                        ; shard s = 0..7
.gf_shard_loop:
    mov eax, ebx
    shl eax, 6
    lea rdi, [rel gc_shards]
    add rdi, rax
    test r13d, r13d
    jnz .gf_no_zero_cnt
    mov qword [rdi + GCS_COUNT], 0
.gf_no_zero_cnt:
    add rdi, [rsp + 8]                  ; &gc_shards[s].gen[g]
    mov rsi, r12                        ; &gc_permanent_head
    mov rdx, rbx                        ; shard tag s
    call gc_list_merge_from_shard
    inc ebx
    cmp ebx, GC_NSHARDS
    jb .gf_shard_loop
    add rsp, 16
    inc r13d
    jmp .gf_gen_loop

.gf_strip_tags:
    ; Also freeze every live thread's private ts_gen0 (all threads parked in STW).
    mov rbx, [rel tstate_list_head]
.gf_ts_loop:
    test rbx, rbx
    jz .gf_ts_done
    mov qword [rbx + ThreadState.ts_gen0_count], 0
    lea rdi, [rbx + ThreadState.ts_gen0]
    mov rsi, r12
    mov edx, GC_TAG_LOCAL
    call gc_list_merge_from_shard
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .gf_ts_loop
.gf_ts_done:
    ; Normalize every frozen node's gc_next to tag 0 so gc_untrack() uses
    ; gc_shards[0].GCS_LOCK when a frozen object is later deallocated.
    mov rbx, [r12 + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
    mov [r12 + PyGC_Head.gc_next], rbx
.gf_strip_loop:
    cmp rbx, r12
    je .gf_strip_done
    mov rax, [rbx + PyGC_Head.gc_next]
    and rax, GC_NEXT_MASK
    mov [rbx + PyGC_Head.gc_next], rax
    mov rbx, rax
    jmp .gf_strip_loop
.gf_strip_done:

    call stw_start_world
    mov qword [rel gc_collecting], 0

.gf_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_freeze

;; ============================================================================
;; gc_unfreeze() -> nothing
;; Move all objects in gc_permanent_head back into shard 0's gen 2.
;; ============================================================================
global gc_unfreeze
DEF_FUNC gc_unfreeze
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [rel gc_collecting], rcx
    jnz .guf_done

    call stw_stop_world
    lea rdi, [rel gc_permanent_head]
    lea rsi, [rel gc_shards + GCS_GEN2]
    xor edx, edx
    call gc_list_merge_from_shard
    call stw_start_world

    mov qword [rel gc_collecting], 0
.guf_done:
    leave
    ret
END_FUNC gc_unfreeze

;; ============================================================================
;; gc_get_freeze_count() -> rax = count of objects in gc_permanent_head
;; ============================================================================
global gc_get_freeze_count
DEF_FUNC gc_get_freeze_count, 8         ; + 1 push = 16, 16-aligned
    push rbx
    cmp byte [rel rt_threaded], 0
    je .gfc_count
    lea rdi, [rel gc_shards + GCS_LOCK]
    call rt_mutex_lock
.gfc_count:
    lea rdx, [rel gc_permanent_head]
    mov rbx, [rdx + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
    xor eax, eax
.gfc_loop:
    cmp rbx, rdx
    je .gfc_done
    inc rax
    mov rbx, [rbx + PyGC_Head.gc_next]
    and rbx, GC_NEXT_MASK
    jmp .gfc_loop
.gfc_done:
    cmp byte [rel rt_threaded], 0
    je .gfc_ret
    push rax
    sub rsp, 8
    lea rdi, [rel gc_shards + GCS_LOCK]
    call rt_mutex_unlock
    add rsp, 8
    pop rax
.gfc_ret:
    pop rbx
    leave
    ret
END_FUNC gc_get_freeze_count

;; ============================================================================
;; dict_materialize_private(rdi = PyDictObject*) -> nothing
;; Clear DICT_FLAG_INST_PRIVATE and GC-track the dict once exposed to Python
;; (via __dict__, vars(), or __getstate__).
;; ============================================================================
global dict_materialize_private
DEF_FUNC dict_materialize_private
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    jz .dmp_done
    lock and dword [rdi + PyDictObject.dk_flags], ~DICT_FLAG_INST_PRIVATE
    call gc_track
.dmp_done:
    leave
    ret
END_FUNC dict_materialize_private

;; ============================================================================
;; gc_visit_inst_dict(rdi = PyDictObject* or 0, r14 = visit callback) -> void
;; Visit an instance __dict__ slot: if private (untracked), traverse its entries
;; inline on behalf of the owning instance; otherwise visit the dict object.
;; ============================================================================
global gc_visit_inst_dict
DEF_FUNC gc_visit_inst_dict
    test rdi, rdi
    jz .gvid_done
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    jz .gvid_obj
    extern dict_traverse
    call dict_traverse
    jmp .gvid_done
.gvid_obj:
    call r14
.gvid_done:
    leave
    ret
END_FUNC gc_visit_inst_dict

;; ============================================================================
;; gc_visit_subclass(rdi = object, rsi = the size its static type gives it,
;;                   r14 = visit callback) -> nothing
;;
;; What a heap subclass adds to an instance of a static type: the reference to
;; the class, and every word past the static size -- __slots__ values, and a
;; __dict__ that may be private.  The tp_traverse of a static type that can be
;; subclassed ends with this; for an instance of the type itself it is a no-op.
;; ============================================================================
DEF_FUNC gc_visit_subclass, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, [rbx + PyObject.ob_type]
    test dword [r13 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR r13
.word:
    cmp r12, [r13 + PyTypeObject.tp_basicsize]
    jae .done
    mov rdi, [rbx + r12]
    cmp r12, [r13 + PyTypeObject.tp_dictoffset]
    je .dict
    VISIT_V rdi, rax
    jmp .next
.dict:
    call gc_visit_inst_dict
.next:
    add r12, 8
    jmp .word
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gc_visit_subclass

;; ============================================================================
;; gc_drain_deferred_fixpoint() -> void
;; Drain cascading cross-thread BRC / sharded-RC / QSBR deferred frees until
;; fixpoint (bounded at 16 passes) so one gc.collect() reclaims multi-level
;; object graphs dropped across worker threads.
;; ============================================================================
GDF_BRC_BUF  equ 8
GDF_BRC_LEN  equ 16
GDF_SRC_BUF  equ 24
GDF_SRC_LEN  equ 32
GDF_QSBR_BUF equ 40
GDF_QSBR_LEN equ 48
GDF_FRAME    equ 56             ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL gc_drain_deferred_fixpoint, GDF_FRAME
    push rbx
    cmp byte [rel rt_threaded], 0
    je .gdf_done
    mov ebx, 16
.gdf_loop:
    call ic_qsbr_flush
    call stw_stop_world
    call brc_drain_all_stw
    mov [rbp - GDF_BRC_BUF], rax
    mov [rbp - GDF_BRC_LEN], rdx
    call sharded_rc_sync_stw
    mov [rbp - GDF_SRC_BUF], rax
    mov [rbp - GDF_SRC_LEN], rdx
    call ic_qsbr_collect_stw
    mov [rbp - GDF_QSBR_BUF], rax
    mov [rbp - GDF_QSBR_LEN], rdx
    call stw_start_world

    mov rax, [rbp - GDF_BRC_LEN]
    or rax, [rbp - GDF_SRC_LEN]
    or rax, [rbp - GDF_QSBR_LEN]
    test rax, rax
    jz .gdf_done

    mov rdi, [rbp - GDF_BRC_BUF]
    mov rsi, [rbp - GDF_BRC_LEN]
    call gc_drain_brc_buf
    mov [rbp - GDF_BRC_LEN], rax
    mov rdi, [rbp - GDF_QSBR_BUF]
    mov rsi, [rbp - GDF_QSBR_LEN]
    call ic_qsbr_decref_buf
    mov rdi, [rbp - GDF_SRC_BUF]
    mov rsi, [rbp - GDF_SRC_LEN]
    call ic_qsbr_decref_buf

    ; Dead objects put back on this thread's queue are not progress.
    mov rax, [rbp - GDF_BRC_LEN]
    or rax, [rbp - GDF_SRC_LEN]
    or rax, [rbp - GDF_QSBR_LEN]
    jz .gdf_done
    dec ebx
    jnz .gdf_loop
.gdf_done:
    pop rbx
    leave
    ret
END_FUNC gc_drain_deferred_fixpoint
