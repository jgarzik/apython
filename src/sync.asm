; sync.asm - 32-bit direct futex locks, monotonic thread IDs, and the 64-bucket
; Biased Reference Counting (BRC) thread registry and merge queue.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"
%include "syscall.inc"
%include "helgrind.inc"
%include "opcodes.inc"

extern str_type
extern bytes_type
extern int_type
extern tuple_type


extern dict_version_clock
extern eval_breaker
extern rt_finalizing
extern tstate_main_ptr
extern tstate_list_head
extern tstate_list_lock
extern tstate_install
extern tstate_unlink
extern malloc
extern realloc
extern aligned_alloc
extern free
extern pthread_self
extern pthread_getspecific
extern pthread_setspecific
extern pause
extern fatal_error
extern obj_dealloc
extern obj_decref
extern ap_free
extern alloc_thread_flush
extern gc_thread_flush
extern gc_promote_local
extern gc_promote_local_stw
extern sre_cpcache_clear_thread

ARCH_SET_GS     equ 0x1001
ARCH_GET_GS     equ 0x1004
TSTATE_ALLOC_SZ equ (ThreadState_size + 63) & ~63

extern rt_threaded

section .data
align 64
; Monotonic compact owner thread ID allocator.  Main thread starts at 1;
; 0 is reserved for immortal objects and 0xFFFFFFFF for merged objects.
global rt_next_tid
rt_next_tid:    dd 2
global rt_tstate_key
rt_tstate_key:  dd 0            ; pthread_key_t for ThreadState* (0 on foreign threads)
                times 56 db 0

; Stop-The-World (STW) coordinator state (cache-line isolated).
align 64
stw_mutex:      dd 0            ; serializes concurrent STW requesters
                dd 0
global stw_requested
stw_requested:  dd 0            ; 1 while STW active (futex for parked threads)
stw_remaining:  dd 0            ; attached threads still to park (futex for owner)
stw_owner_ts:   dq 0            ; ThreadState* of active STW owner, or 0
                times 40 db 0

section .bss
alignb 64
; 64 cache-line-padded BRC hash buckets.
; Each 64-byte entry:
;   +0  dword lock  (32-bit futex)
;   +4  dword pad
;   +8  qword head  (ThreadState* linked via ts_brc_hash_next)
;   +16..63 padding
global brc_buckets
brc_buckets:    resb (BRC_NBUCKETS * BRC_BUCKET_STRIDE)
; Releases of a Lock by a thread other than its holder, by holder tid.
brc_lock_credit: resd BRC_LOCK_TIDS
alignb 64
; Global leaf lock serializing cold IC installs and one-shot code_quicken.
global ic_spec_lock
ic_spec_lock:   resd 1
global ic_membarrier_ok
ic_membarrier_ok: resb 1
alignb 64
; Per-tid bulk-revocation flags (protected on write by tstate_list_lock).
; When rt_tid_revoked[tid] == 1, thread `tid` has ts_bias_match == -1 and has
; drained all ts_biased_objs slots after SYS_membarrier, so inflating any
; pre-existing object with ob_tid == tid needs zero syscalls or locks.
global rt_tid_revoked
rt_tid_revoked: resb RT_TID_REVOKED_CAP
alignb 64
; 64 cache-line-padded per-thread IC read locks (fallback if SYS_membarrier
; PRIVATE_EXPEDITED is unavailable).
global ic_read_locks
ic_read_locks:  resb (IC_READ_LOCK_CNT * IC_READ_LOCK_STRIDE)
alignb 64
; Thread ID recycling free list (protected by rt_tid_lock).
rt_tid_lock:     resd 1
                 resd 1
rt_tid_free_buf: resq 1
rt_tid_free_len: resq 1
rt_tid_free_cap: resq 1
alignb 64
; Slotted Sharded Reference Counting (REF_TID_SHARDED) state.
; Objects promoted during STW receive a slot in 0..SHARDED_RC_CAP-1 stored in
; ob_ref_local (read-only outside STW); every thread updates its private
; ThreadState.ts_sharded_rc[slot] with plain non-atomic inc/dec.
RC_PROMOTE_CAP   equ 32
sharded_rc_objs: resq SHARDED_RC_CAP
sharded_rc_free: resd SHARDED_RC_CAP
sharded_rc_free_len: resd 1
sharded_rc_hwm:  resd 1
sharded_rc_active: resd 1
rc_promote_lock: resd 1
rc_promote_len:  resd 1
                 resd 1
rc_promote_buf:  resq RC_PROMOTE_CAP

section .text

;; ============================================================================
;; rt_enable_threading() -> nothing
;;
;; Publish rt_threaded = 1 with full memory ordering so
;; every subsequently started thread and leaf lock observes concurrent mode.
;; ============================================================================
global rt_enable_threading
DEF_FUNC_BARE rt_enable_threading
    ; Register Linux PRIVATE_EXPEDITED membarrier once before threads start
    ; so IC_READ_LOCK_VM / IC_READ_UNLOCK_VM can use zero-atomic asymmetric RCU.
%ifdef HELGRIND
    ; Under Helgrind keep ic_membarrier_ok == 0 so IC readers use striped futex
    ; locks visible to Helgrind, and mark atomic control words untracked.
    HG_DISABLE_CHECKING_SYM rt_threaded, 1
    HG_DISABLE_CHECKING_SYM rt_finalizing, 8
    HG_DISABLE_CHECKING_SYM eval_breaker, 8
    HG_DISABLE_CHECKING_SYM stw_requested, 4
    HG_DISABLE_CHECKING_SYM stw_remaining, 4
    HG_DISABLE_CHECKING_SYM rt_next_tid, 4
    HG_DISABLE_CHECKING_SYM dict_version_clock, 8
    HG_DISABLE_CHECKING_SYM sharded_rc_active, 4
    HG_DISABLE_CHECKING_SYM sharded_rc_hwm, 4
    HG_DISABLE_CHECKING_SYM rc_promote_len, 4
    jmp .ret_mb_done
%endif
    cmp byte [rel ic_membarrier_ok], 0
    jne .ret_mb_done
    mov eax, SYS_membarrier
    mov edi, MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED
    xor esi, esi
    syscall
    test eax, eax
    jnz .ret_mb_fail
    mov byte [rel ic_membarrier_ok], 1
    jmp .ret_mb_done
.ret_mb_fail:
    ; Kernel lacks PRIVATE_EXPEDITED membarrier: disable biased OBJ_LOCK on the
    ; main thread (and future threads via brc_register_thread).
    mov dword [gs:ThreadState.ts_mutex_init], OBJ_MUTEX_INFLATED
    mov qword [gs:ThreadState.ts_bias_match], -1
.ret_mb_done:
    mov al, 1
    xchg [rel rt_threaded], al
    ret
END_FUNC rt_enable_threading

;; ============================================================================
;; rt_tid_alloc() -> eax = unique non-zero compact tid (1..0xFFFFFFFE)
;;
;; Reuses recycled tids from rt_tid_free_buf so live tids stay dense and
;; bounded by peak concurrency rather than monotonically exhausting 32 bits.
;; ============================================================================
global rt_tid_alloc
DEF_FUNC rt_tid_alloc, 8                ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    lea rdi, [rel rt_tid_lock]
    call rt_mutex_lock
    mov rcx, [rel rt_tid_free_len]
    test rcx, rcx
    jz .rta_fresh
    dec rcx
    mov [rel rt_tid_free_len], rcx
    mov rax, [rel rt_tid_free_buf]
    mov ebx, [rax + rcx*4]
    jmp .rta_unlock
.rta_fresh:
    mov ebx, [rel rt_next_tid]
    inc dword [rel rt_next_tid]
    test ebx, ebx
    jz .rta_fresh
    cmp ebx, REF_TID_SHARDED
    je .rta_fresh
    cmp ebx, REF_TID_MERGED
    je .rta_fresh
.rta_unlock:
    lea rdi, [rel rt_tid_lock]
    call rt_mutex_unlock
    mov eax, ebx
    pop rbx
    leave
    ret
END_FUNC rt_tid_alloc

;; ============================================================================
;; rt_tid_free(edi = uint32_t tid) -> nothing
;;
;; Return an exited thread's tid to the free list.  Must be called only after
;; brc_unregister_thread + brc_drain_thread + tstate_unlink so any racing
;; brc_enqueue has either seen the old thread or completed orphan-merge under
;; the bucket lock before a new thread can register the recycled tid.
;; ============================================================================
global rt_tid_free
DEF_FUNC rt_tid_free, 8                 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    cmp edi, 1
    jbe .rtf_ret
    cmp edi, REF_TID_SHARDED
    je .rtf_ret
    cmp edi, REF_TID_MERGED
    je .rtf_ret
    mov ebx, edi
    lea rdi, [rel rt_tid_lock]
    call rt_mutex_lock
    mov rcx, [rel rt_tid_free_len]
    cmp rcx, [rel rt_tid_free_cap]
    jb .rtf_push
    mov rax, [rel rt_tid_free_cap]
    test rax, rax
    jnz .rtf_double
    mov eax, 64
    jmp .rtf_grow
.rtf_double:
    shl rax, 1
.rtf_grow:
    push rax
    sub rsp, 8
    mov rdi, [rel rt_tid_free_buf]
    lea rsi, [rax * 4]
    call realloc wrt ..plt
    add rsp, 8
    pop rcx                             ; new cap
    test rax, rax
    jnz .rtf_grown
    CSTRING rdi, "out of memory growing tid free list"
    call fatal_error
.rtf_grown:
    mov [rel rt_tid_free_buf], rax
    mov [rel rt_tid_free_cap], rcx
    mov rcx, [rel rt_tid_free_len]
.rtf_push:
    mov rax, [rel rt_tid_free_buf]
    mov [rax + rcx*4], ebx
    inc qword [rel rt_tid_free_len]
    lea rdi, [rel rt_tid_lock]
    call rt_mutex_unlock
.rtf_ret:
    pop rbx
    leave
    ret
END_FUNC rt_tid_free

;; ============================================================================
;; rt_mutex_lock(rdi = uint32_t *mutex) -> nothing
;;
;; Direct 32-bit futex mutex (0=free, 1=locked, 2=contended), spin=0.
;; Clobbers rax, rcx, rdx, rsi, r8, r9, r10, r11 (SysV caller-saved).
;; ============================================================================
global rt_mutex_lock
DEF_FUNC_BARE rt_mutex_lock
    HG_MUTEX_LOCK_PRE rdi
    xor eax, eax
    mov edx, 1
    lock cmpxchg [rdi], edx
    jz .rml_done
.rml_slow:
    mov eax, 2
    xchg [rdi], eax
    test eax, eax
    jz .rml_done
.rml_wait:
    ; futex(rdi, FUTEX_WAIT_PRIVATE, 2, NULL, NULL, 0)
    mov eax, SYS_futex
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, 2
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    mov eax, 2
    xchg [rdi], eax
    test eax, eax
    jnz .rml_wait
.rml_done:
    HG_MUTEX_LOCK_POST rdi
    ret
END_FUNC rt_mutex_lock

;; ============================================================================
;; rt_mutex_unlock(rdi = uint32_t *mutex) -> nothing
;; ============================================================================
global rt_mutex_unlock
DEF_FUNC_BARE rt_mutex_unlock
    HG_MUTEX_UNLOCK_PRE rdi
    xor eax, eax
    xchg [rdi], eax
    cmp eax, 2
    jne .rmu_done
    ; futex(rdi, FUTEX_WAKE_PRIVATE, 1, NULL, NULL, 0)
    mov eax, SYS_futex
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
.rmu_done:
    HG_MUTEX_UNLOCK_POST rdi
    ret
END_FUNC rt_mutex_unlock

;; ============================================================================
;; rt_mutex_lock_p(rdi = uint32_t *mutex) -> nothing
;; ABI: preserve
;; Clobbers: none
;;
;; Register-preserving wrapper around rt_mutex_lock (preserves EVERY GPR,
;; clobbers only flags).  Fast uncontended path saves only rax and rdx.
;; ============================================================================
global rt_mutex_lock_p
DEF_FUNC_BARE rt_mutex_lock_p
    HG_MUTEX_LOCK_PRE rdi
    push rax
    push rdx
    xor eax, eax
    mov edx, 1
    lock cmpxchg [rdi], edx
    jnz .rmlp_slow
    pop rdx
    pop rax
    HG_MUTEX_LOCK_POST rdi
    ret
.rmlp_slow:
    push rcx
    push rsi
    push r8
    push r9
    push r10
    push r11
.rmlp_xchg:
    mov eax, 2
    xchg [rdi], eax
    test eax, eax
    jz .rmlp_done
    mov eax, SYS_futex
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, 2
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    jmp .rmlp_xchg
.rmlp_done:
    pop r11
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rcx
    pop rdx
    pop rax
    HG_MUTEX_LOCK_POST rdi
    ret
END_FUNC rt_mutex_lock_p

;; ============================================================================
;; rt_obj_lock_p(rdi = PyObject *obj) -> nothing
;; ABI: preserve
;; Clobbers: none
;;
;; Adaptive asymmetric biased per-object lock (OBJ_LOCK):
;; - Fast path (owner, ob_mutex == 0, <= 4 nested biased locks): stores obj in a
;;   fixed ThreadState.ts_biased_objs[0..3] slot and checks 64-bit
;;   [obj + ob_tid] == ts_bias_match (ob_tid == ts_tid && ob_mutex == 0).
;;   Zero atomics, zero fences (~0.4-1.2 ns).
;; - Inflated uncontended path: single lock cmpxchg OBJ_MUTEX_INFLATED -> | 1.
;; - First non-owner revocation (ob_mutex == 0): CASes 0 -> OBJ_MUTEX_INFLATED|1,
;;   issues SYS_membarrier(PRIVATE_EXPEDITED), increments owner's ts_revoke_count
;;   (pre-inflating future allocations via ts_mutex_init once >= BIAS_REVOKE_LIMIT),
;;   and drains any active biased CS on obj without holding tstate_list_lock
;;   across spins (deadlock-free).
;; ============================================================================
OBJ_TID_MUTEX equ PyObject.ob_tid ; paired 64-bit (ob_tid:32, ob_mutex:32) word

global rt_obj_lock_p
DEF_FUNC_BARE rt_obj_lock_p
    push rax
    cmp qword [gs:ThreadState.ts_biased_objs], 0
    jne .rol_slot1
    mov [gs:ThreadState.ts_biased_objs], rdi
    mov rax, [rdi + OBJ_TID_MUTEX]
    cmp rax, [gs:ThreadState.ts_bias_match]
    je .rol_ok
    mov qword [gs:ThreadState.ts_biased_objs], 0
    jmp .rol_slow
.rol_slot1:
    cmp qword [gs:ThreadState.ts_biased_objs + 8], 0
    jne .rol_slot2
    mov [gs:ThreadState.ts_biased_objs + 8], rdi
    mov rax, [rdi + OBJ_TID_MUTEX]
    cmp rax, [gs:ThreadState.ts_bias_match]
    je .rol_ok
    mov qword [gs:ThreadState.ts_biased_objs + 8], 0
    jmp .rol_slow
.rol_slot2:
    cmp qword [gs:ThreadState.ts_biased_objs + 16], 0
    jne .rol_slot3
    mov [gs:ThreadState.ts_biased_objs + 16], rdi
    mov rax, [rdi + OBJ_TID_MUTEX]
    cmp rax, [gs:ThreadState.ts_bias_match]
    je .rol_ok
    mov qword [gs:ThreadState.ts_biased_objs + 16], 0
    jmp .rol_slow
.rol_slot3:
    cmp qword [gs:ThreadState.ts_biased_objs + 24], 0
    jne .rol_slow
    mov [gs:ThreadState.ts_biased_objs + 24], rdi
    mov rax, [rdi + OBJ_TID_MUTEX]
    cmp rax, [gs:ThreadState.ts_bias_match]
    je .rol_ok
    mov qword [gs:ThreadState.ts_biased_objs + 24], 0
    jmp .rol_slow
.rol_ok:
    pop rax
    ret
.rol_slow:
    push rdx
    mov eax, OBJ_MUTEX_INFLATED
    mov edx, OBJ_MUTEX_INFLATED | 1
    lock cmpxchg [rdi + PyObject.ob_mutex], edx
    jz .rol_inflated_fast_ok
    push rdi
    push rcx
    push rsi
    push r8
    push r9
    push r10
    push r11
    push rbx
    push r12
    mov rbx, rdi
.rol_retry:
    test eax, eax
    js .rol_futex_loop
    ; ob_mutex == 0 (biased): snapshot owner tid and inflate atomically.
    mov r8d, [rbx + PyObject.ob_tid]
    xor eax, eax
    mov edx, OBJ_MUTEX_INFLATED | 1
    lock cmpxchg [rbx + PyObject.ob_mutex], edx
    jnz .rol_retry
    ; Inflation succeeded (we hold OBJ_MUTEX_INFLATED | 1).
    ; No peer can hold a biased CS if membarrier is disabled, object is
    ; immortal/sharded/merged, own object (depth >= 4), or owner tid was
    ; already bulk-revoked.
    cmp byte [rel ic_membarrier_ok], 0
    je .rol_done
    test r8d, r8d
    jz .rol_done
    cmp r8d, REF_TID_SHARDED
    jae .rol_done
    cmp r8d, [gs:ThreadState.ts_tid]
    je .rol_done
    cmp r8d, RT_TID_REVOKED_CAP
    jae .rol_do_mb
    lea rax, [rel rt_tid_revoked]
    cmp byte [rax + r8], 0
    jne .rol_done
.rol_do_mb:
    mov eax, SYS_membarrier
    mov edi, MEMBARRIER_CMD_PRIVATE_EXPEDITED
    xor esi, esi
    syscall
    mov r12, [gs:ThreadState.ts_self]
    xor r9d, r9d
    xor r10d, r10d                      ; r10 = owner_ts to bulk-revoke (or 0)
    xor r11d, r11d                      ; r11d = owner_tid to bulk-revoke
.rol_scan_retry:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock_p
    mov rax, [rel tstate_list_head]
.rol_ts_loop:
    test rax, rax
    jz .rol_scan_ok
    cmp rax, r12
    je .rol_ts_next
    cmp [rax + ThreadState.ts_biased_objs], rbx
    je .rol_scan_busy
    cmp [rax + ThreadState.ts_biased_objs + 8], rbx
    je .rol_scan_busy
    cmp [rax + ThreadState.ts_biased_objs + 16], rbx
    je .rol_scan_busy
    cmp [rax + ThreadState.ts_biased_objs + 24], rbx
    je .rol_scan_busy
    test r8d, r8d
    jz .rol_ts_next
    cmp [rax + ThreadState.ts_tid], r8d
    jne .rol_ts_next
    inc dword [rax + ThreadState.ts_revoke_count]
    cmp dword [rax + ThreadState.ts_revoke_count], BIAS_REVOKE_LIMIT
    jne .rol_counted
    ; Threshold hit once under tstate_list_lock: pre-inflate future allocations
    ; and disable owner biased locking so remaining pre-existing objects need
    ; zero membarriers once owner drains its current slots.
    mov dword [rax + ThreadState.ts_mutex_init], OBJ_MUTEX_INFLATED
    mov qword [rax + ThreadState.ts_bias_match], -1
    mov r10, rax
    mov r11d, r8d
.rol_counted:
    xor r8d, r8d
.rol_ts_next:
    mov rax, [rax + ThreadState.ts_next]
    jmp .rol_ts_loop
.rol_scan_busy:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock_p
    pause
    inc r9d
    test r9d, 15
    jnz .rol_scan_retry
    mov eax, SYS_sched_yield
    syscall
    jmp .rol_scan_retry
.rol_scan_ok:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock_p
    test r10, r10
    jz .rol_done
    ; Complete bulk revocation for owner_ts (r10, tid in r11d):
    ; 1. Issue SYS_membarrier so owner_ts observes ts_bias_match == -1.
    ; 2. Wait until owner_ts has drained all 4 biased slots (if still live).
    ; 3. Publish rt_tid_revoked[r11d] = 1 under tstate_list_lock.
    push r10
    push r11
    mov eax, SYS_membarrier
    mov edi, MEMBARRIER_CMD_PRIVATE_EXPEDITED
    xor esi, esi
    syscall
    pop r11
    pop r10
    xor r9d, r9d
.rol_bulk_retry:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock_p
    mov rax, [rel tstate_list_head]
.rol_bulk_find:
    test rax, rax
    jz .rol_bulk_unlock                 ; owner already exited: do not mark tid
    cmp rax, r10
    je .rol_bulk_found
    mov rax, [rax + ThreadState.ts_next]
    jmp .rol_bulk_find
.rol_bulk_found:
    mov rdx, [rax + ThreadState.ts_biased_objs]
    or rdx, [rax + ThreadState.ts_biased_objs + 8]
    or rdx, [rax + ThreadState.ts_biased_objs + 16]
    or rdx, [rax + ThreadState.ts_biased_objs + 24]
    test rdx, rdx
    jnz .rol_bulk_busy
    cmp r11d, RT_TID_REVOKED_CAP
    jae .rol_bulk_unlock
    lea rdx, [rel rt_tid_revoked]
    mov byte [rdx + r11], 1
.rol_bulk_unlock:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock_p
    jmp .rol_done
.rol_bulk_busy:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock_p
    pause
    inc r9d
    test r9d, 15
    jnz .rol_bulk_retry
    push r10
    push r11
    mov eax, SYS_sched_yield
    syscall
    pop r11
    pop r10
    jmp .rol_bulk_retry
.rol_futex_loop:
    mov eax, OBJ_MUTEX_INFLATED | 2
    xchg [rbx + PyObject.ob_mutex], eax
    cmp eax, OBJ_MUTEX_INFLATED
    je .rol_done
    lea rdi, [rbx + PyObject.ob_mutex]
    mov eax, SYS_futex
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, OBJ_MUTEX_INFLATED | 2
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    jmp .rol_futex_loop
.rol_done:
    pop r12
    pop rbx
    pop r11
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rcx
    pop rdi
.rol_inflated_fast_ok:
    pop rdx
    pop rax
    ret
END_FUNC rt_obj_lock_p

;; ============================================================================
;; rt_mutex_unlock_p(rdi = uint32_t *mutex) -> nothing
;; ABI: preserve
;; Clobbers: none
;;
;; Register-preserving wrapper around rt_mutex_unlock (preserves EVERY GPR,
;; clobbers only flags).
;; ============================================================================
global rt_mutex_unlock_p
DEF_FUNC_BARE rt_mutex_unlock_p
    HG_MUTEX_UNLOCK_PRE rdi
    push rax
    xor eax, eax
    xchg [rdi], eax
    cmp eax, 2
    je .rmup_wake
    pop rax
    HG_MUTEX_UNLOCK_POST rdi
    ret
.rmup_wake:
    push rcx
    push rdx
    push rsi
    push r8
    push r9
    push r10
    push r11
    mov eax, SYS_futex
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    pop r11
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rdx
    pop rcx
    pop rax
    HG_MUTEX_UNLOCK_POST rdi
    ret
END_FUNC rt_mutex_unlock_p

;; ============================================================================
;; rt_obj_unlock_p(rdi = PyObject *obj) -> nothing
;; ABI: preserve
;; Clobbers: none
;;
;; Release an adaptive asymmetric biased per-object lock (OBJ_UNLOCK).
;; Fast path clears matching ts_biased_objs[0..3] slot (0 atomics, 0 pushes);
;; inflated locks release via xchg to OBJ_MUTEX_INFLATED + wake if waiters.
;; ============================================================================
global rt_obj_unlock_p
DEF_FUNC_BARE rt_obj_unlock_p
    cmp [gs:ThreadState.ts_biased_objs], rdi
    je .rou_slot0
    cmp [gs:ThreadState.ts_biased_objs + 8], rdi
    je .rou_slot1
    cmp [gs:ThreadState.ts_biased_objs + 16], rdi
    je .rou_slot2
    cmp [gs:ThreadState.ts_biased_objs + 24], rdi
    je .rou_slot3
    push rax
    mov eax, OBJ_MUTEX_INFLATED
    xchg [rdi + PyObject.ob_mutex], eax
    cmp eax, OBJ_MUTEX_INFLATED | 2
    je .rou_wake
    pop rax
    ret
.rou_slot0:
    mov qword [gs:ThreadState.ts_biased_objs], 0
    ret
.rou_slot1:
    mov qword [gs:ThreadState.ts_biased_objs + 8], 0
    ret
.rou_slot2:
    mov qword [gs:ThreadState.ts_biased_objs + 16], 0
    ret
.rou_slot3:
    mov qword [gs:ThreadState.ts_biased_objs + 24], 0
    ret
.rou_wake:
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    lea rdi, [rdi + PyObject.ob_mutex]
    mov eax, SYS_futex
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret
END_FUNC rt_obj_unlock_p

;; ============================================================================
;; ic_read_lock_vm() -> nothing (r15 = ThreadState*)
;; ABI: preserve
;; Clobbers: none
;;
;; Acquire this thread's private cache-line-padded IC reader stripe
;; (ic_read_locks[ts_tid & 63]).  Preserves EVERY GPR (flags change).
;; ============================================================================
global ic_read_lock_vm
DEF_FUNC_BARE ic_read_lock_vm
    push rax
    push rdx
    push rdi
    mov edi, [gs:ThreadState.ts_tid]
    and edi, IC_READ_LOCK_MASK
    shl rdi, 6
    lea rax, [rel ic_read_locks]
    add rdi, rax
%ifdef HELGRIND
    call rt_mutex_lock_p
    pop rdi
    pop rdx
    pop rax
    ret
%endif
    xor eax, eax
    mov edx, 1
    lock cmpxchg [rdi], edx
    jnz .irl_slow
    pop rdi
    pop rdx
    pop rax
    ret
.irl_slow:
    call rt_mutex_lock_p
    pop rdi
    pop rdx
    pop rax
    ret
END_FUNC ic_read_lock_vm

;; ============================================================================
;; ic_read_unlock_vm() -> nothing (r15 = ThreadState*)
;; ABI: preserve
;; Clobbers: none
;;
;; Release this thread's private IC reader stripe.  Preserves EVERY GPR.
;; ============================================================================
global ic_read_unlock_vm
DEF_FUNC_BARE ic_read_unlock_vm
    push rax
    push rdi
    mov edi, [gs:ThreadState.ts_tid]
    and edi, IC_READ_LOCK_MASK
    shl rdi, 6
    lea rax, [rel ic_read_locks]
    add rdi, rax
%ifdef HELGRIND
    call rt_mutex_unlock_p
    pop rdi
    pop rax
    ret
%endif
    xor eax, eax
    xchg [rdi], eax
    cmp eax, 2
    je .iru_wake
    pop rdi
    pop rax
    ret
.iru_wake:
    push rcx
    push rdx
    push rsi
    push r8
    push r9
    push r10
    push r11
    mov eax, SYS_futex
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    pop r11
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rdx
    pop rcx
    pop rdi
    pop rax
    ret
END_FUNC ic_read_unlock_vm

;; ============================================================================
;; ic_read_quiesce() -> nothing
;;
;; Quiescence barrier for rare mutators of IC-shared dicts (globals, builtins)
;; and class attributes (type_setattr, __class__ reassignment): acquires and
;; releases every stripe of ic_read_locks[0..63] so every concurrent lock-free
;; IC reader has finished reading/INCREFing before old tables/values are freed.
;; ============================================================================
global ic_read_quiesce
DEF_FUNC ic_read_quiesce
    cmp byte [rel rt_threaded], 0
    je .irq_done
    push rbx
    push r12

    ; A detached thread is in no read section, and reattaching takes
    ; tstate_list_lock, after which it sees what the caller published.
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov r12, [gs:ThreadState.ts_self]
    mov rbx, [rel tstate_list_head]
.irq_att_loop:
    test rbx, rbx
    jz .irq_ts_done
    cmp rbx, r12
    je .irq_att_next
    cmp dword [rbx + ThreadState.ts_state], TS_STATE_DETACHED
    jne .irq_attached
.irq_att_next:
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .irq_att_loop
.irq_attached:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    cmp byte [rel ic_membarrier_ok], 0
    je .irq_fallback

    ; Asymmetric-RCU grace period:
    ; 1. PRIVATE_EXPEDITED membarrier issues a full barrier on every running CPU
    ;    in this process, ordering the mutator's prior publish against every
    ;    reader's ts_ic_active store.
    ; 2. Wait until every other thread observes ts_ic_active == 0 (each read
    ;    section is ~15 leaf instructions with no locks or syscalls).
    mov eax, SYS_membarrier
    mov edi, MEMBARRIER_CMD_PRIVATE_EXPEDITED
    xor esi, esi
    syscall
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov r12, [gs:ThreadState.ts_self]
    mov rbx, [rel tstate_list_head]
.irq_ts_loop:
    test rbx, rbx
    jz .irq_ts_done
    cmp rbx, r12
    je .irq_ts_next
    cmp dword [rbx + ThreadState.ts_ic_active], 0
    je .irq_ts_next
    mov ecx, 64
.irq_spin:
    pause
    cmp dword [rbx + ThreadState.ts_ic_active], 0
    je .irq_ts_next
    dec ecx
    jnz .irq_spin
    mov eax, SYS_sched_yield
    syscall
    cmp dword [rbx + ThreadState.ts_ic_active], 0
    je .irq_ts_next
    mov ecx, 64
    jmp .irq_spin
.irq_ts_next:
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .irq_ts_loop
.irq_ts_done:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    jmp .irq_out

.irq_fallback:
    lea rbx, [rel ic_read_locks]
    xor r12d, r12d
.irq_loop:
    cmp r12d, IC_READ_LOCK_CNT
    jae .irq_out
    mov rdi, rbx
    call rt_mutex_lock
    mov rdi, rbx
    call rt_mutex_unlock
    add rbx, IC_READ_LOCK_STRIDE
    inc r12d
    jmp .irq_loop
.irq_out:
    pop r12
    pop rbx
.irq_done:
    leave
    ret
END_FUNC ic_read_quiesce

;; ============================================================================
;; ic_qsbr_flush() -> nothing
;;
;; Detach the current thread's retired IC object batch, run a single
;; ic_read_quiesce() grace period for the whole batch, then decref every
;; retired object and free the batch buffer.  Safe across reentrant __del__
;; finalizers because ts_qsbr_buf/ts_qsbr_len are cleared before any decref.
;; ============================================================================
QSBR_BATCH_CAP equ 256
global ic_qsbr_flush
DEF_FUNC ic_qsbr_flush
    mov rcx, [gs:ThreadState.ts_qsbr_len]
    test rcx, rcx
    jz .iqf_done
    push rbx
    push r12
    push r13
    sub rsp, 8
    mov rbx, [gs:ThreadState.ts_qsbr_buf]
    mov r12, rcx
    mov qword [gs:ThreadState.ts_qsbr_buf], 0
    mov qword [gs:ThreadState.ts_qsbr_len], 0
    call ic_read_quiesce
    xor r13d, r13d
.iqf_loop:
    cmp r13, r12
    jae .iqf_free
    mov rdi, [rbx + r13*8]
    call obj_decref
    inc r13
    jmp .iqf_loop
.iqf_free:
    mov rdi, rbx
    call free wrt ..plt
    add rsp, 8
    pop r13
    pop r12
    pop rbx
.iqf_done:
    leave
    ret
END_FUNC ic_qsbr_flush

;; ============================================================================
;; ic_retire_val(rdi = Value) -> nothing
;;
;; Deferred reclamation for a displaced Value removed from a DICT_FLAG_IC_SHARED
;; dict (module globals / builtins).  Immediates and immortal objects return in
;; 4 instructions with zero sync; single-threaded mode decrefs immediately.
;; Threaded mode waits out readers (ic_read_quiesce) and decrefs, since the
;; object may have a finalizer, or a weakref callback, or hold one that does.
;; A str, bytes or int cannot: those batch up to QSBR_BATCH_CAP per quiesce.
;; ============================================================================
global ic_retire_val
DEF_FUNC_BARE ic_retire_val
    V_TEST_PTR rdi, rax
    ja .irv_ret                         ; immediate: nothing to free
    cmp dword [rdi + PyObject.ob_tid], REF_TID_IMMORTAL
    je .irv_ret                         ; immortal: never freed
    cmp byte [rel rt_threaded], 0
    je obj_decref                       ; single-threaded: direct tail decref
    mov rax, [rdi + PyObject.ob_type]
    CMP_SYM rax, str_type
    je .irv_batch
    CMP_SYM rax, bytes_type
    je .irv_batch
    CMP_SYM rax, int_type
    je .irv_batch
    push rdi
    call ic_read_quiesce
    pop rdi
    jmp obj_decref
.irv_batch:
    mov rax, [gs:ThreadState.ts_qsbr_buf]
    test rax, rax
    jz .irv_slow_alloc
    mov rcx, [gs:ThreadState.ts_qsbr_len]
    mov [rax + rcx*8], rdi
    inc rcx
    mov [gs:ThreadState.ts_qsbr_len], rcx
    cmp rcx, QSBR_BATCH_CAP
    jae ic_qsbr_flush
.irv_ret:
    ret
.irv_slow_alloc:
    push rdi
    mov edi, QSBR_BATCH_CAP * 8
    call malloc wrt ..plt
    pop rdi
    test rax, rax
    jz .irv_oom
    mov [gs:ThreadState.ts_qsbr_buf], rax
    mov [rax], rdi
    mov qword [gs:ThreadState.ts_qsbr_len], 1
    ret
.irv_oom:
    CSTRING rdi, "out of memory allocating QSBR retire buffer"
    sub rsp, 8
    call fatal_error
END_FUNC ic_retire_val

;; ============================================================================
;; ic_qsbr_collect_stw() -> (rax = PyObject** buf or 0, rdx = count)
;;
;; Called ONLY during Stop-The-World (no mutator is in an IC read section, so
;; STW itself is a full grace period).  Detaches every thread's pending
;; ts_qsbr_buf into one heap array for the caller to release via
;; ic_qsbr_decref_buf after stw_start_world.
;; ============================================================================
global ic_qsbr_collect_stw
DEF_FUNC ic_qsbr_collect_stw
    push rbx
    push r12
    push r13
    push r14
    ; Pass 1: sum ts_qsbr_len across all threads
    xor r12d, r12d
    mov rbx, [rel tstate_list_head]
.iqc_cnt:
    test rbx, rbx
    jz .iqc_alloc
    add r12, [rbx + ThreadState.ts_qsbr_len]
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .iqc_cnt
.iqc_alloc:
    test r12, r12
    jz .iqc_empty
    lea rdi, [r12 * 8]
    call malloc wrt ..plt
    test rax, rax
    jz .iqc_oom
    mov r13, rax                        ; combined out buffer
    xor r14d, r14d                      ; write cursor
    mov rbx, [rel tstate_list_head]
.iqc_copy:
    test rbx, rbx
    jz .iqc_done
    mov rcx, [rbx + ThreadState.ts_qsbr_len]
    test rcx, rcx
    jz .iqc_next
    mov rsi, [rbx + ThreadState.ts_qsbr_buf]
    mov qword [rbx + ThreadState.ts_qsbr_buf], 0
    mov qword [rbx + ThreadState.ts_qsbr_len], 0
    xor edx, edx
.iqc_inner:
    cmp rdx, rcx
    jae .iqc_free_one
    mov rax, [rsi + rdx*8]
    mov [r13 + r14*8], rax
    inc r14
    inc rdx
    jmp .iqc_inner
.iqc_free_one:
    mov rdi, rsi
    call free wrt ..plt
.iqc_next:
    mov rbx, [rbx + ThreadState.ts_next]
    jmp .iqc_copy
.iqc_done:
    mov rax, r13
    mov rdx, r14
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.iqc_empty:
    xor eax, eax
    xor edx, edx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.iqc_oom:
    CSTRING rdi, "out of memory in ic_qsbr_collect_stw"
    call fatal_error
END_FUNC ic_qsbr_collect_stw

;; ============================================================================
;; ic_qsbr_decref_buf(rdi = PyObject** buf, rsi = count) -> nothing
;; Decref every object in a buffer returned by ic_qsbr_collect_stw and free it.
;; ============================================================================
global ic_qsbr_decref_buf
DEF_FUNC ic_qsbr_decref_buf
    test rdi, rdi
    jz .iqd_done
    push rbx
    push r12
    push r13
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
.iqd_loop:
    cmp r13, r12
    jae .iqd_free
    mov rdi, [rbx + r13*8]
    call obj_decref
    inc r13
    jmp .iqd_loop
.iqd_free:
    mov rdi, rbx
    call free wrt ..plt
    add rsp, 8
    pop r13
    pop r12
    pop rbx
.iqd_done:
    leave
    ret
END_FUNC ic_qsbr_decref_buf

;; ============================================================================
;; rt_mutex_lock2_p(rdi = mutex1, rsi = mutex2) -> nothing
;; ABI: preserve
;; Clobbers: none
;;
;; Lock two futex words in ascending pointer order, avoiding deadlock and
;; handling mutex1 == mutex2 safely.  Preserves EVERY GPR.
;; ============================================================================
global rt_mutex_lock2_p
DEF_FUNC_BARE rt_mutex_lock2_p
    cmp rdi, rsi
    je .rl2_same
    jb .rl2_order
    ; Swap rdi and rsi (restore before returning)
    push rdi
    push rsi
    xchg rdi, rsi
    call rt_mutex_lock_p
    mov rdi, rsi
    call rt_mutex_lock_p
    pop rsi
    pop rdi
    ret
.rl2_order:
    call rt_mutex_lock_p
    push rdi
    mov rdi, rsi
    call rt_mutex_lock_p
    pop rdi
    ret
.rl2_same:
    jmp rt_mutex_lock_p
END_FUNC rt_mutex_lock2_p

;; ============================================================================
;; rt_mutex_unlock2_p(rdi = mutex1, rsi = mutex2) -> nothing
;; ABI: preserve
;; Clobbers: none
;;
;; Unlock two futex words (handling mutex1 == mutex2).  Preserves EVERY GPR.
;; ============================================================================
global rt_mutex_unlock2_p
DEF_FUNC_BARE rt_mutex_unlock2_p
    cmp rdi, rsi
    je .ru2_same
    call rt_mutex_unlock_p
    push rdi
    mov rdi, rsi
    call rt_mutex_unlock_p
    pop rdi
    ret
.ru2_same:
    jmp rt_mutex_unlock_p
END_FUNC rt_mutex_unlock2_p

;; ============================================================================
;; rt_obj_lock2_p(rdi = obj1, rsi = obj2) -> nothing
;; ABI: preserve
;; Clobbers: none
;;
;; Ordered two-object leaf lock via rt_obj_lock_p (ascending address order,
;; handles obj1 == obj2 safely).  Preserves EVERY GPR.
;; ============================================================================
global rt_obj_lock2_p
DEF_FUNC_BARE rt_obj_lock2_p
    cmp rdi, rsi
    je .rol2_same
    jb .rol2_order
    push rdi
    push rsi
    xchg rdi, rsi
    call rt_obj_lock_p
    mov rdi, rsi
    call rt_obj_lock_p
    pop rsi
    pop rdi
    ret
.rol2_order:
    call rt_obj_lock_p
    push rdi
    mov rdi, rsi
    call rt_obj_lock_p
    pop rdi
    ret
.rol2_same:
    jmp rt_obj_lock_p
END_FUNC rt_obj_lock2_p

;; ============================================================================
;; rt_obj_unlock2_p(rdi = obj1, rsi = obj2) -> nothing
;; ABI: preserve
;; Clobbers: none
;;
;; Release two objects locked by rt_obj_lock2_p (handles obj1 == obj2).
;; ============================================================================
global rt_obj_unlock2_p
DEF_FUNC_BARE rt_obj_unlock2_p
    cmp rdi, rsi
    je .rou2_same
    call rt_obj_unlock_p
    push rdi
    mov rdi, rsi
    call rt_obj_unlock_p
    pop rdi
    ret
.rou2_same:
    jmp rt_obj_unlock_p
END_FUNC rt_obj_unlock2_p

;; ============================================================================
;; brc_register_thread(rdi = ThreadState*) -> nothing
;;
;; Insert a live ThreadState into brc_buckets[ts_tid & 63].
;; ============================================================================
global brc_register_thread
DEF_FUNC brc_register_thread
    push rbx
    push r12
    mov rbx, rdi
%ifdef HELGRIND
    lea rax, [rbx + ThreadState.ts_brc_len]
    HG_DISABLE_CHECKING rax, 8
%endif
    mov eax, [rbx + ThreadState.ts_tid]
    mov qword [rbx + ThreadState.ts_biased_objs], 0
    mov qword [rbx + ThreadState.ts_biased_objs + 8], 0
    mov qword [rbx + ThreadState.ts_biased_objs + 16], 0
    mov qword [rbx + ThreadState.ts_biased_objs + 24], 0
    mov dword [rbx + ThreadState.ts_revoke_count], 0
    cmp eax, BRC_LOCK_TIDS
    jae .brt_no_credit
    lea rcx, [rel brc_lock_credit]
    mov dword [rcx + rax*4], 0          ; left by a recycled tid's last owner
.brt_no_credit:
%ifdef HELGRIND
    mov dword [rbx + ThreadState.ts_mutex_init], 0
    mov qword [rbx + ThreadState.ts_bias_match], -1
%else
    cmp byte [rel rt_threaded], 0
    je .brt_bias_ok
    cmp byte [rel ic_membarrier_ok], 0
    je .brt_bias_off
.brt_bias_ok:
    mov dword [rbx + ThreadState.ts_mutex_init], 0
    mov [rbx + ThreadState.ts_bias_match], rax
    jmp .brt_bias_done
.brt_bias_off:
    mov dword [rbx + ThreadState.ts_mutex_init], OBJ_MUTEX_INFLATED
    mov qword [rbx + ThreadState.ts_bias_match], -1
.brt_bias_done:
%endif
    and eax, BRC_BUCKET_MASK
    shl eax, 6                          ; * 64 (BRC_BUCKET_STRIDE)
    lea r12, [rel brc_buckets]
    add r12, rax

    mov rdi, r12
    call rt_mutex_lock
    mov rax, [r12 + 8]
    mov [rbx + ThreadState.ts_brc_hash_next], rax
    mov [r12 + 8], rbx
    mov rdi, r12
    call rt_mutex_unlock

    pop r12
    pop rbx
    leave
    ret
END_FUNC brc_register_thread

;; ============================================================================
;; brc_unregister_thread(rdi = ThreadState*) -> nothing
;;
;; Remove an exiting ThreadState from brc_buckets[ts_tid & 63].  Once the
;; bucket lock is released, any remote thread trying to enqueue onto this tid
;; sees it absent (orphaned) and merges ob_ref_local directly.
;; ============================================================================
global brc_unregister_thread
DEF_FUNC brc_unregister_thread
    push rbx
    push r12
    mov rbx, rdi
    mov eax, [rbx + ThreadState.ts_tid]
    and eax, BRC_BUCKET_MASK
    shl eax, 6
    lea r12, [rel brc_buckets]
    add r12, rax

    mov rdi, r12
    call rt_mutex_lock
    lea rcx, [r12 + 8]                  ; &prev_link
.bu_scan:
    mov rax, [rcx]
    test rax, rax
    jz .bu_done
    cmp rax, rbx
    je .bu_found
    lea rcx, [rax + ThreadState.ts_brc_hash_next]
    jmp .bu_scan
.bu_found:
    mov rdx, [rbx + ThreadState.ts_brc_hash_next]
    mov [rcx], rdx
    mov qword [rbx + ThreadState.ts_brc_hash_next], 0
.bu_done:
    mov rdi, r12
    call rt_mutex_unlock

    pop r12
    pop rbx
    leave
    ret
END_FUNC brc_unregister_thread

;; ============================================================================
;; brc_queue_push(rbx = ThreadState *owner, rsi = PyObject *obj) -> nothing
;;
;; Append obj to owner's merge queue and raise its EB_BRC_MERGE.  The caller
;; holds owner's bucket lock.
;; ============================================================================
BQP_OBJ   equ 8
BQP_CAP   equ 16
BQP_FRAME equ 16
DEF_FUNC_LOCAL brc_queue_push, BQP_FRAME
    mov [rbp - BQP_OBJ], rsi
    mov rcx, [rbx + ThreadState.ts_brc_len]
    cmp rcx, [rbx + ThreadState.ts_brc_cap]
    jb .bqp_store
    ; Grow the queue via libc realloc (starts at 64 entries).
    mov rcx, [rbx + ThreadState.ts_brc_cap]
    lea rax, [rcx * 2]
    mov ecx, 64
    test rax, rax
    cmovz rax, rcx
    mov [rbp - BQP_CAP], rax
    mov rdi, [rbx + ThreadState.ts_brc_buf]
    lea rsi, [rax * 8]
    call realloc wrt ..plt
    test rax, rax
    jz .bqp_oom
    mov [rbx + ThreadState.ts_brc_buf], rax
    mov rcx, [rbp - BQP_CAP]
    mov [rbx + ThreadState.ts_brc_cap], rcx
    mov rcx, [rbx + ThreadState.ts_brc_len]
.bqp_store:
    mov rax, [rbx + ThreadState.ts_brc_buf]
    mov rdx, [rbp - BQP_OBJ]
    mov [rax + rcx*8], rdx
    inc qword [rbx + ThreadState.ts_brc_len]
%ifdef HELGRIND
    lea rax, [rbx + ThreadState.ts_eval_breaker]
    HG_DISABLE_CHECKING rax, 8
%endif
    lock or qword [rbx + ThreadState.ts_eval_breaker], EB_BRC_MERGE
    leave
    ret
.bqp_oom:
    CSTRING rdi, "out of memory growing BRC merge queue"
    call fatal_error
END_FUNC brc_queue_push

;; ============================================================================
;; brc_enqueue(edi = owner_tid, rsi = PyObject *obj) -> eax = 1 if queued to
;;   a running owner, 0 if merged here (still alive), 2 if merged here and the
;;   total refcount reached 0 (caller must obj_dealloc after return)
;;
;; Called by a remote thread when ob_ref_shared drops below 0 on a non-merged
;; object.  The caller merges for an owner that cannot: one that exited, under
;; the bucket lock so a recycled tid cannot register meanwhile, or one that is
;; detached, under tstate_list_lock as well so it cannot reattach.  A detached
;; owner may stay blocked forever, and touches no refcount until it reattaches.
;;
;; Lock order: bucket lock, then tstate_list_lock, then a gc shard lock.
;; ============================================================================
BE_TID   equ 8
BE_OBJ   equ 16
BE_PIN   equ 24                 ; 1 while tstate_list_lock is held
BE_FRAME equ 32                 ; + 2 pushes = 48, 16-aligned
global brc_enqueue
DEF_FUNC brc_enqueue, BE_FRAME
    push rbx
    push r12
    mov [rbp - BE_TID], edi
    mov [rbp - BE_OBJ], rsi
    mov qword [rbp - BE_PIN], 0

    mov eax, edi
    and eax, BRC_BUCKET_MASK
    shl eax, 6
    lea r12, [rel brc_buckets]
    add r12, rax

    mov rdi, r12
    call rt_mutex_lock

    mov ebx, [rbp - BE_TID]
    mov rax, [r12 + 8]
.be_scan:
    test rax, rax
    jz .be_orphan
    cmp [rax + ThreadState.ts_tid], ebx
    je .be_found
    mov rax, [rax + ThreadState.ts_brc_hash_next]
    jmp .be_scan

.be_found:
    mov rbx, rax                        ; rbx = owner ThreadState*
    call .be_pin_detached
    test eax, eax
    jnz .be_merge_detached
    mov rsi, [rbp - BE_OBJ]
    call brc_queue_push

    ; The owner may have detached since the first look.  The bucket lock still
    ; makes this object the queue's last entry, so take it back.
    call .be_pin_detached
    test eax, eax
    jz .be_queued
    dec qword [rbx + ThreadState.ts_brc_len]
    jmp .be_merge_detached
.be_queued:
    mov rdi, r12
    call rt_mutex_unlock
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret

.be_pin_detached:
    ; -> eax = 1 with tstate_list_lock held if owner rbx is detached, else 0
%ifdef HELGRIND
    lea rax, [rbx + ThreadState.ts_state]   ; a hint, read again under the lock
    HG_DISABLE_CHECKING rax, 4
%endif
    cmp dword [rbx + ThreadState.ts_state], TS_STATE_DETACHED
    jne .be_not_detached
    sub rsp, 8
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    cmp dword [rbx + ThreadState.ts_state], TS_STATE_DETACHED
    je .be_pinned
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    add rsp, 8
.be_not_detached:
    xor eax, eax
    ret
.be_pinned:
    add rsp, 8
    mov qword [rbp - BE_PIN], 1
    mov eax, 1
    ret

.be_merge_detached:
    mov rdi, [rbp - BE_OBJ]
    HG_HAPPENS_BEFORE rdi
    HG_DISABLE_CHECKING rdi, 12
    mov rdi, [rbp - BE_OBJ]
    call gc_promote_local               ; off the detached owner's private list

.be_orphan:
    ; Merge ob_ref_local into ob_ref_shared for an owner that exited or that is
    ; pinned detached.
    mov rbx, [rbp - BE_OBJ]
    mov r8d, [rbx + PyObject.ob_ref_local]
    mov dword [rbx + PyObject.ob_ref_local], 0
    mov dword [rbx + PyObject.ob_tid], REF_TID_MERGED
    shl r8d, REF_SHARED_SHIFT
    mov eax, [rbx + PyObject.ob_ref_shared]
.be_orphan_cas:
    mov edx, eax
    add edx, r8d
    and edx, ~REF_QUEUED_BIT
    or edx, REF_MERGED_BIT
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .be_orphan_cas
    xor ebx, ebx
    cmp edx, REF_MERGED_BIT
    sete bl
    add ebx, ebx                        ; 2 = dead (must dealloc), 0 = alive
    cmp qword [rbp - BE_PIN], 0
    je .be_unpinned
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
.be_unpinned:
    mov rdi, r12
    call rt_mutex_unlock
    mov eax, ebx
    pop r12
    pop rbx
    leave
    ret
END_FUNC brc_enqueue

;; ============================================================================
;; brc_take_queue(rdi = ThreadState*, rsi = &out_len) -> rax = PyObject** or 0
;;
;; Atomically detach a thread's BRC queue under its bucket lock so the owner
;; (or STW GC) can merge & deallocate entries without holding the bucket lock.
;; Caller must free() the returned buffer when non-NULL.
;; ============================================================================
global brc_take_queue
DEF_FUNC brc_take_queue
    push rbx
    push r12
    push r13
    sub rsp, 8
    mov rbx, rdi                        ; tstate
    mov r13, rsi                        ; &out_len
    mov eax, [rbx + ThreadState.ts_tid]
    and eax, BRC_BUCKET_MASK
    shl eax, 6
    lea r12, [rel brc_buckets]
    add r12, rax

    mov rdi, r12
    call rt_mutex_lock
    mov rax, [rbx + ThreadState.ts_brc_buf]
    mov rcx, [rbx + ThreadState.ts_brc_len]
    mov [r13], rcx
    test rcx, rcx
    jz .btq_empty
    mov qword [rbx + ThreadState.ts_brc_buf], 0
    mov qword [rbx + ThreadState.ts_brc_len], 0
    mov qword [rbx + ThreadState.ts_brc_cap], 0
%ifdef HELGRIND
    lea rcx, [rbx + ThreadState.ts_eval_breaker]
    HG_DISABLE_CHECKING rcx, 8
%endif
    lock and qword [rbx + ThreadState.ts_eval_breaker], ~EB_BRC_MERGE
    mov rbx, rax
    mov rdi, r12
    call rt_mutex_unlock
    mov rax, rbx
    add rsp, 8
    pop r13
    pop r12
    pop rbx
    leave
    ret
.btq_empty:
%ifdef HELGRIND
    lea rcx, [rbx + ThreadState.ts_eval_breaker]
    HG_DISABLE_CHECKING rcx, 8
%endif
    lock and qword [rbx + ThreadState.ts_eval_breaker], ~EB_BRC_MERGE
    mov rdi, r12
    call rt_mutex_unlock
    xor eax, eax
    add rsp, 8
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC brc_take_queue

;; ============================================================================
;; brc_reset_after_fork(rdi = surviving ThreadState*) -> nothing
;;
;; Zero all 64 BRC bucket locks/lists in a forked child and re-register only
;; the surviving thread.
;; ============================================================================
global brc_reset_after_fork
DEF_FUNC brc_reset_after_fork
    push rbx
    sub rsp, 8
    mov rbx, rdi
    lea rdi, [rel brc_buckets]
    xor eax, eax
    mov ecx, (BRC_NBUCKETS * BRC_BUCKET_STRIDE) / 8
    rep stosq
    mov qword [rbx + ThreadState.ts_brc_hash_next], 0
    call brc_locks_held                 ; registering clears the credit
    mov [rbx + ThreadState.ts_locks_held], rax
    cmp qword [rbx + ThreadState.ts_brc_len], 0
    jne .braf_reg
    lock and qword [rbx + ThreadState.ts_eval_breaker], ~EB_BRC_MERGE
.braf_reg:
    mov dword [rel rt_tid_lock], 0
%ifdef HELGRIND
    lea rax, [rel rt_tid_free_len]          ; the child is the only thread
    HG_DISABLE_CHECKING rax, 8
%endif
    mov qword [rel rt_tid_free_len], 0
    mov byte [rel rt_threaded], 0
    mov byte [rel ic_membarrier_ok], 0
    lea rdi, [rel rt_tid_revoked]
    xor eax, eax
    mov ecx, RT_TID_REVOKED_CAP / 8
    rep stosq
    mov rdi, rbx
    call brc_register_thread
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC brc_reset_after_fork

;; ============================================================================
;; obj_decref_local_zero(rdi = PyObject *obj) -> nothing
;;
;; Owner thread just decremented ob_ref_local to 0.  In single-threaded mode
;; (rt_threaded == 0) with ob_ref_shared == 0, deallocate immediately with no
;; locked instruction.  In concurrent mode, atomically transition ob_ref_shared
;; to REF_MERGED and ob_tid to REF_TID_MERGED so a racing weakref try-incref
;; cannot resurrect the dying object.
;; ============================================================================
global obj_decref_local_zero
DEF_FUNC_BARE obj_decref_local_zero
    cmp byte [rel rt_threaded], 0
    jne .odlz_conc
    cmp dword [rdi + PyObject.ob_ref_shared], 0
    je obj_dealloc
.odlz_conc:
    HG_HAPPENS_BEFORE rdi
    HG_DISABLE_CHECKING rdi, 12
    ; Fast path: if ob_ref_shared == 0, atomically seal it to REF_MERGED_BIT
    ; (count 0 -> dead, blocking concurrent weakref obj_try_incref) BEFORE
    ; changing ob_tid, avoiding gc_promote_local on the 99.9% local-free path.
    xor eax, eax
    mov edx, REF_MERGED_BIT
    lock cmpxchg [rdi + PyObject.ob_ref_shared], edx
    jne .odlz_shared
    mov dword [rdi + PyObject.ob_tid], REF_TID_MERGED
    jmp .odlz_dealloc
.odlz_shared:
    ; Another thread holds a ref (or just took one via weakref).  While ob_tid
    ; is still our tid, promote any GC_TAG_LOCAL object out of our private
    ; ts_gen0 into shard 0 so a peer thread can safely untrack it later.
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 8                          ; + 1 push = 16, 16-aligned
    mov rbx, rdi
    call gc_promote_local
    mov dword [rbx + PyObject.ob_tid], REF_TID_MERGED
    mov eax, [rbx + PyObject.ob_ref_shared]
.odlz_cas:
    mov edx, eax
    or edx, REF_MERGED_BIT
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .odlz_cas
    mov rdi, rbx
    add rsp, 8
    pop rbx
    leave
    cmp edx, REF_MERGED_BIT
    je .odlz_dealloc
    ret
.odlz_dealloc:
    HG_HAPPENS_AFTER rdi
    HG_HAPPENS_FORGET rdi
    jmp obj_dealloc
END_FUNC obj_decref_local_zero

;; ============================================================================
;; obj_decref_shared(rdi = PyObject *obj) -> nothing
;;
;; Non-owner or merged-object decrement on ob_ref_shared.  If a non-merged
;; object's shared count drops below zero, sets REF_QUEUED_BIT and enqueues
;; it onto the owner's BRC merge queue (or merges directly if the owner exited).
;; ============================================================================
global obj_decref_shared
DEF_FUNC obj_decref_shared, 8           ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    cmp dword [rbx + PyObject.ob_tid], REF_TID_SHARDED
    je .ods_sharded
    HG_HAPPENS_BEFORE rbx
    HG_DISABLE_CHECKING rbx, 12
    ; Check sharded-RC promotion BEFORE dropping our reference while caller
    ; still guarantees rbx is live (reading ob_type after decrementing is a UAF).
    cmp byte [rel rt_threaded], 0
    je .ods_dec
    cmp dword [rel sharded_rc_active], SHARDED_RC_CAP
    jae .ods_dec
    cmp dword [rel rc_promote_len], RC_PROMOTE_CAP
    jae .ods_dec
    mov rax, [rbx + PyObject.ob_type]
    test rax, rax
    jz .ods_dec
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_SHARDED_RC
    jz .ods_dec
    mov eax, [rbx + PyObject.ob_ref_shared]
    mov ecx, eax
    sar ecx, REF_SHARED_SHIFT
    test eax, REF_MERGED_BIT
    jnz .ods_chk_merged
    cmp ecx, 1
    jl .ods_dec
    jmp .ods_do_promote
.ods_chk_merged:
    cmp ecx, 2
    jl .ods_dec
.ods_do_promote:
    mov rdi, rbx
    call rc_promote_enqueue
.ods_dec:
    mov eax, [rbx + PyObject.ob_ref_shared]
.ods_cas:
    test eax, REF_MERGED_BIT
    jnz .ods_merged
    mov edx, eax
    sub edx, REF_SHARED_ONE
    test edx, edx
    jns .ods_store
    test eax, REF_QUEUED_BIT
    jnz .ods_store
    or edx, REF_QUEUED_BIT
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .ods_cas
    mov edi, [rbx + PyObject.ob_tid]
    mov rsi, rbx
    call brc_enqueue
    cmp eax, 2
    jne .ods_done
    HG_HAPPENS_AFTER rbx
    HG_HAPPENS_FORGET rbx
    mov rdi, rbx
    pop rbx
    leave
    jmp obj_dealloc
.ods_store:
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .ods_cas
.ods_done:
    pop rbx
    leave
    ret
.ods_sharded:
    mov eax, [rbx + PyObject.ob_ref_local]
    dec dword [gs:ThreadState.ts_sharded_rc + rax*4]
    pop rbx
    leave
    ret
.ods_merged:
    mov edx, eax
    sub edx, REF_SHARED_ONE
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .ods_cas
    cmp edx, REF_MERGED_BIT
    jne .ods_done
    HG_HAPPENS_AFTER rbx
    HG_HAPPENS_FORGET rbx
    mov rdi, rbx
    pop rbx
    leave
    jmp obj_dealloc
END_FUNC obj_decref_shared

;; ============================================================================
;; obj_decref_shared_p(rdi = PyObject *obj) -> nothing
;; ABI: preserve
;; Clobbers: rdi
;;
;; Register-preserving wrapper around obj_decref_shared for DECREF_V's cold
;; non-local path.
;; ============================================================================
global obj_decref_shared_p
DEF_FUNC_BARE obj_decref_shared_p
    push rax
    push rcx
    push rdx
    push rsi
    push r8
    push r9
    push r10
    push r11
    sub rsp, 8
    call obj_decref_shared
    add rsp, 8
    pop r11
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret
END_FUNC obj_decref_shared_p

;; ============================================================================
;; obj_decref_no_dealloc(rdi = PyObject *obj) -> eax = 1 if still alive (>0),
;;   0 if total refcount reached 0 (does NOT call obj_dealloc)
;; ============================================================================
global obj_decref_no_dealloc
DEF_FUNC obj_decref_no_dealloc, 8       ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    HG_HAPPENS_BEFORE rbx
    HG_DISABLE_CHECKING rbx, 12
    mov eax, [rbx + PyObject.ob_tid]
    test eax, eax
    jz .odnd_alive
    cmp eax, [gs:ThreadState.ts_tid]
    jne .odnd_nonlocal
    dec dword [rbx + PyObject.ob_ref_local]
    jnz .odnd_alive
    mov rdi, rbx
    call gc_promote_local
    mov dword [rbx + PyObject.ob_tid], REF_TID_MERGED
    mov eax, [rbx + PyObject.ob_ref_shared]
.odnd_lcas:
    mov edx, eax
    or edx, REF_MERGED_BIT
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .odnd_lcas
    cmp edx, REF_MERGED_BIT
    je .odnd_dead
.odnd_alive:
    mov eax, 1
    pop rbx
    leave
    ret
.odnd_dead:
    HG_HAPPENS_AFTER rbx
    xor eax, eax
    pop rbx
    leave
    ret
.odnd_nonlocal:
    cmp eax, REF_TID_SHARDED
    je .odnd_sharded
    mov eax, [rbx + PyObject.ob_ref_shared]
.odnd_scas:
    test eax, REF_MERGED_BIT
    jnz .odnd_smerged
    mov edx, eax
    sub edx, REF_SHARED_ONE
    test edx, edx
    jns .odnd_sstore
    test eax, REF_QUEUED_BIT
    jnz .odnd_sstore
    or edx, REF_QUEUED_BIT
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .odnd_scas
    mov edi, [rbx + PyObject.ob_tid]
    mov rsi, rbx
    call brc_enqueue
    cmp eax, 2
    je .odnd_dead
    jmp .odnd_alive
.odnd_sstore:
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .odnd_scas
    jmp .odnd_alive
.odnd_smerged:
    mov edx, eax
    sub edx, REF_SHARED_ONE
    lock cmpxchg [rbx + PyObject.ob_ref_shared], edx
    jne .odnd_scas
    cmp edx, REF_MERGED_BIT
    je .odnd_dead
    jmp .odnd_alive
.odnd_sharded:
    mov eax, [rbx + PyObject.ob_ref_local]
    dec dword [gs:ThreadState.ts_sharded_rc + rax*4]
    jmp .odnd_alive
END_FUNC obj_decref_no_dealloc

;; ============================================================================
;; obj_try_incref(rdi = PyObject *obj) -> eax = 1 if incremented, 0 if dying
;; ============================================================================
global obj_try_incref
DEF_FUNC_BARE obj_try_incref
    HG_DISABLE_CHECKING rdi, 12
    mov eax, [rdi + PyObject.ob_tid]
    test eax, eax
    jz .oti_ok
    cmp eax, [gs:ThreadState.ts_tid]
    jne .oti_shared
    cmp dword [rdi + PyObject.ob_ref_local], 0
    je .oti_dead
    inc dword [rdi + PyObject.ob_ref_local]
.oti_ok:
    mov eax, 1
    ret
.oti_shared:
    cmp eax, REF_TID_SHARDED
    je .oti_sharded
    mov eax, [rdi + PyObject.ob_ref_shared]
.oti_cas:
    test eax, REF_MERGED_BIT
    jz .oti_add
    mov edx, eax
    sar edx, REF_SHARED_SHIFT
    test edx, edx
    jle .oti_dead
.oti_add:
    lea edx, [eax + REF_SHARED_ONE]
    lock cmpxchg [rdi + PyObject.ob_ref_shared], edx
    jne .oti_cas
    mov eax, 1
    ret
.oti_dead:
    xor eax, eax
    ret
.oti_sharded:
    mov eax, [rdi + PyObject.ob_ref_local]
    inc dword [gs:ThreadState.ts_sharded_rc + rax*4]
    mov eax, 1
    ret
END_FUNC obj_try_incref

;; ============================================================================
;; obj_get_refcount(rdi = PyObject *obj) -> rax = total refcount
;; ============================================================================
global obj_get_refcount
DEF_FUNC_BARE obj_get_refcount
    HG_DISABLE_CHECKING rdi, 12
    mov ecx, [rdi + PyObject.ob_tid]
    test ecx, ecx
    jz .ogr_immortal
    mov eax, [rdi + PyObject.ob_ref_shared]
    sar eax, REF_SHARED_SHIFT
    movsxd rax, eax
    cmp ecx, REF_TID_MERGED
    je .ogr_done
    cmp ecx, REF_TID_SHARDED
    je .ogr_sharded
    mov edx, [rdi + PyObject.ob_ref_local]
    add rax, rdx
.ogr_done:
    ret
.ogr_immortal:
    mov eax, 0xFFFFFFFF
    ret
.ogr_sharded:
    ; Only the STW owner itself (after sharded_rc_sync_stw has folded all
    ; ts_sharded_rc deltas into ob_ref_shared) can skip sharded_rc_read_live.
    ; Another thread observing stw_requested != 0 has not parked yet, so its
    ; own ts_sharded_rc delta is still live and unfolded.
    mov rcx, [rel stw_owner_ts]
    cmp rcx, [gs:ThreadState.ts_self]
    je .ogr_done
    jmp sharded_rc_read_live
END_FUNC obj_get_refcount

;; ============================================================================
;; obj_addref_bulk(rdi = PyObject *obj, rsi = uint64_t count) -> nothing
;; ============================================================================
global obj_addref_bulk
DEF_FUNC_BARE obj_addref_bulk
    HG_DISABLE_CHECKING rdi, 12
    mov eax, [rdi + PyObject.ob_tid]
    cmp eax, [gs:ThreadState.ts_tid]
    jne .oab_nonlocal
    add dword [rdi + PyObject.ob_ref_local], esi
    ret
.oab_nonlocal:
    test eax, eax
    jz .oab_done
    cmp eax, REF_TID_SHARDED
    je .oab_sharded
    mov ecx, esi
    shl ecx, REF_SHARED_SHIFT
    lock add dword [rdi + PyObject.ob_ref_shared], ecx
.oab_done:
    ret
.oab_sharded:
    mov ecx, [rdi + PyObject.ob_ref_local]
    add dword [gs:ThreadState.ts_sharded_rc + rcx*4], esi
    ret
END_FUNC obj_addref_bulk

;; ============================================================================
;; brc_drain_thread(rdi = ThreadState *ts) -> nothing
;; ============================================================================
BDT_LEN   equ 8
BDT_FRAME equ 24                        ; + 3 pushes = 48, 16-aligned
global brc_drain_thread
DEF_FUNC brc_drain_thread, BDT_FRAME
    push rbx
    push r12
    push r13
    lea rsi, [rbp - BDT_LEN]
    call brc_take_queue
    test rax, rax
    jz .bdt_done
    mov rbx, rax
    mov r12, [rbp - BDT_LEN]
    xor r13d, r13d
.bdt_loop:
    cmp r13, r12
    jae .bdt_free
    mov rdi, [rbx + r13*8]
    inc r13
    HG_HAPPENS_BEFORE rdi
    HG_DISABLE_CHECKING rdi, 12
    push rdi
    sub rsp, 8                          ; 16-byte aligned
    call gc_promote_local
    add rsp, 8
    pop rdi
    mov r8d, [rdi + PyObject.ob_ref_local]
    mov dword [rdi + PyObject.ob_ref_local], 0
    mov dword [rdi + PyObject.ob_tid], REF_TID_MERGED
    shl r8d, REF_SHARED_SHIFT
    mov eax, [rdi + PyObject.ob_ref_shared]
.bdt_cas:
    mov edx, eax
    add edx, r8d
    and edx, ~REF_QUEUED_BIT
    or edx, REF_MERGED_BIT
    lock cmpxchg [rdi + PyObject.ob_ref_shared], edx
    jne .bdt_cas
    cmp edx, REF_MERGED_BIT
    jne .bdt_loop
    HG_HAPPENS_AFTER rdi
    HG_HAPPENS_FORGET rdi
    call obj_dealloc
    jmp .bdt_loop
.bdt_free:
    mov rdi, rbx
    call free wrt ..plt
.bdt_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC brc_drain_thread

;; ============================================================================
;; Held Python locks.
;;
;; Merging a dead object runs its finalizers and weakref callbacks in the owner
;; thread, at whatever point that thread had reached.  CPython runs them in the
;; thread that dropped the object, so a callback there may take a lock the
;; owner holds; here it would deadlock.  The owner therefore merges only while
;; it holds no Python lock.
;;
;; Each lock has a 32-bit holder word: the owner tid, 0 when free, or
;; LOCK_UNTRACKED.  Only mutual exclusion counts.  A lock that another thread
;; released, or that its own holder blocked on, is a signal (the waiter of a
;; Condition): it turns LOCK_UNTRACKED for good, since counting it would defer
;; merges on a thread that guards nothing.
;; ============================================================================

;; lock_hold(rdi = holder word*) -> nothing.  The caller just took the lock.
global lock_hold
DEF_FUNC_BARE lock_hold
    mov eax, [rdi]
    test eax, eax
    jnz .lh_used
    mov eax, [gs:ThreadState.ts_tid]
    cmp eax, BRC_LOCK_TIDS
    jae .lh_ret
    mov [rdi], eax
    inc qword [gs:ThreadState.ts_locks_held]
.lh_ret:
    ret
.lh_used:
    ; Untracked, or released by another thread before its last holder got here.
    jmp lock_forget
END_FUNC lock_hold

;; lock_drop(rdi = holder word*) -> nothing
;;
;; Called before the lock is released, or when a held lock is destroyed.
global lock_drop
DEF_FUNC_BARE lock_drop
    mov eax, [rdi]
    cmp eax, [gs:ThreadState.ts_tid]
    jne lock_forget
    mov dword [rdi], 0
    jmp lock_drop_own
END_FUNC lock_drop

;; lock_drop_own() -> nothing.  This thread holds one tracked lock fewer.
DEF_FUNC_BARE_LOCAL lock_drop_own
    dec qword [gs:ThreadState.ts_locks_held]
    cmp qword [gs:ThreadState.ts_brc_len], 0
    je .ldo_ret
    sub rsp, 8
    call brc_locks_held
    add rsp, 8
    test rax, rax
    jg .ldo_ret
    ; A merge waited for this: take it at the next checkpoint, along with the
    ; unlatch that waited for the merge.
    lock or qword [gs:ThreadState.ts_eval_breaker], EB_BRC_MERGE
    lock or qword [rel eval_breaker], EB_UNLATCH_THREADING
.ldo_ret:
    ret
END_FUNC lock_drop_own

;; lock_forget(rdi = holder word*) -> nothing
;;
;; The lock turned out to be a signal: stop counting it, for its holder and
;; from now on.  A holder blocking on it races the thread releasing it, so the
;; one whose cmpxchg lands does the accounting.
;;
;; If the holder is already blocked, with a queue it left unmerged on account
;; of this lock, the calling thread merges it.  What turns out dead goes onto
;; its own queue: no finalizer runs here, where a Python lock may be held.
LF_TID   equ 8
LF_FRAME equ 8                          ; + 5 pushes = 48, 16-aligned
global lock_forget
DEF_FUNC lock_forget, LF_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov eax, [rdi]
    mov edx, LOCK_UNTRACKED
.lf_cas:
    lea ecx, [rax + 1]
    cmp ecx, 1
    jbe .lf_done                        ; free or already untracked
    lock cmpxchg [rdi], edx
    jne .lf_cas
    cmp eax, [gs:ThreadState.ts_tid]
    je .lf_own
    lea rdx, [rel brc_lock_credit]
    lock inc dword [rdx + rax*4]
    ; The holder may have put off a merge on this lock's account.  It clears
    ; EB_BRC_MERGE before it reads the credit, so this cannot be lost.
    mov [rbp - LF_TID], eax
    and eax, BRC_BUCKET_MASK
    shl eax, 6
    lea rbx, [rel brc_buckets]
    add rbx, rax
    mov rdi, rbx
    call rt_mutex_lock
    mov ecx, [rbp - LF_TID]
    mov rax, [rbx + 8]
.lf_find:
    test rax, rax
    jz .lf_unlock
    cmp [rax + ThreadState.ts_tid], ecx
    je .lf_found
    mov rax, [rax + ThreadState.ts_brc_hash_next]
    jmp .lf_find
.lf_found:
    cmp qword [rax + ThreadState.ts_brc_len], 0
    je .lf_unlock
    lock or qword [rax + ThreadState.ts_eval_breaker], EB_BRC_MERGE
    mov r15, rax
%ifdef HELGRIND
    lea rcx, [r15 + ThreadState.ts_state]   ; a hint, read again under the lock
    HG_DISABLE_CHECKING rcx, 4
%endif
    cmp dword [r15 + ThreadState.ts_state], TS_STATE_DETACHED
    jne .lf_unlock
    lea rdi, [rel tstate_list_lock]     ; lock order as brc_enqueue
    call rt_mutex_lock
    cmp dword [r15 + ThreadState.ts_state], TS_STATE_DETACHED
    jne .lf_unpin
    mov ecx, [rbp - LF_TID]
    lea rdx, [rel brc_lock_credit]
    mov ecx, [rdx + rcx*4]
    cmp [r15 + ThreadState.ts_locks_held], rcx
    jg .lf_unpin                        ; it holds another lock
    mov r12, [r15 + ThreadState.ts_brc_buf]
    mov r13, [r15 + ThreadState.ts_brc_len]
    mov qword [r15 + ThreadState.ts_brc_buf], 0
    mov qword [r15 + ThreadState.ts_brc_len], 0
    mov qword [r15 + ThreadState.ts_brc_cap], 0
    lock and qword [r15 + ThreadState.ts_eval_breaker], ~EB_BRC_MERGE
    xor r14d, r14d                      ; next to merge
    xor r15d, r15d                      ; dead, packed at the front of r12
.lf_merge:
    cmp r14, r13
    jae .lf_merged
    mov rdi, [r12 + r14*8]
    inc r14
    HG_HAPPENS_BEFORE rdi
    HG_DISABLE_CHECKING rdi, 12
    mov rdi, [r12 + r14*8 - 8]
    call gc_promote_local
    mov rdi, [r12 + r14*8 - 8]
    mov r8d, [rdi + PyObject.ob_ref_local]
    mov dword [rdi + PyObject.ob_ref_local], 0
    mov dword [rdi + PyObject.ob_tid], REF_TID_MERGED
    shl r8d, REF_SHARED_SHIFT
    mov eax, [rdi + PyObject.ob_ref_shared]
.lf_mcas:
    mov edx, eax
    add edx, r8d
    and edx, ~REF_QUEUED_BIT
    or edx, REF_MERGED_BIT
    mov ecx, edx
    or ecx, REF_QUEUED_BIT
    cmp edx, REF_MERGED_BIT
    cmove edx, ecx                      ; dead: stays queued, on our queue
    lock cmpxchg [rdi + PyObject.ob_ref_shared], edx
    jne .lf_mcas
    cmp edx, REF_MERGED_BIT | REF_QUEUED_BIT
    jne .lf_merge
    mov [r12 + r15*8], rdi
    inc r15
    jmp .lf_merge
.lf_merged:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    mov rdi, rbx
    call rt_mutex_unlock
    xor ebx, ebx
.lf_adopt:
    cmp rbx, r15
    jae .lf_adopted
    mov rdi, [r12 + rbx*8]
    inc rbx
    call brc_queue_own
    jmp .lf_adopt
.lf_adopted:
    mov rdi, r12
    call free wrt ..plt
    jmp .lf_done
.lf_unpin:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
.lf_unlock:
    mov rdi, rbx
    call rt_mutex_unlock
.lf_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lf_own:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    jmp lock_drop_own
END_FUNC lock_forget

;; brc_locks_held() -> rax = Python locks this thread holds (<= 0 for none).
;; Clobbers rcx, rdx.
global brc_locks_held
DEF_FUNC_BARE brc_locks_held
    mov rax, [gs:ThreadState.ts_locks_held]
    mov ecx, [gs:ThreadState.ts_tid]
    cmp ecx, BRC_LOCK_TIDS
    jae .blh_ret
    lea rdx, [rel brc_lock_credit]
    mov ecx, [rdx + rcx*4]
    sub rax, rcx
.blh_ret:
    ret
END_FUNC brc_locks_held

;; ============================================================================
;; brc_forget_dead_locks() -> nothing
;;
;; A lock that died held, with its last reference dropped by another thread,
;; waits in this thread's queue for a merge that its own count puts off (the
;; waiter of a Condition.wait(0) that raced a notify).  Nothing can contend for
;; it: stop counting it.
;;
;; A long queue is scanned only as it doubles, which keeps queuing linear.
;; ============================================================================
BFD_SCAN_ALL equ 64
BFD_FRAME    equ 8                      ; + 5 pushes = 48, 16-aligned
DEF_FUNC_LOCAL brc_forget_dead_locks, BFD_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, [gs:ThreadState.ts_self]
    mov r13, [rbx + ThreadState.ts_brc_len]
    cmp r13, BFD_SCAN_ALL
    jbe .bfd_scan
    lea rax, [r13 - 1]
    test rax, r13
    jnz .bfd_done
.bfd_scan:
    xor r12d, r12d
.bfd_loop:
    ; Re-read under the bucket lock each time: lock_forget runs without it.
    mov eax, [rbx + ThreadState.ts_tid]
    and eax, BRC_BUCKET_MASK
    shl eax, 6
    lea r14, [rel brc_buckets]
    add r14, rax
    mov rdi, r14
    call rt_mutex_lock
    xor r15d, r15d
.bfd_next:
    cmp r12, [rbx + ThreadState.ts_brc_len]
    jae .bfd_unlock
    mov rax, [rbx + ThreadState.ts_brc_buf]
    mov rdi, [rax + r12*8]
    inc r12
    extern thread_lock_type
    IS_OBJ_TYPE rdi, thread_lock_type
    jne .bfd_next
    HG_DISABLE_CHECKING rdi, 12
    mov eax, [rdi + PyObject.ob_ref_shared]
    sar eax, REF_SHARED_SHIFT
    add eax, [rdi + PyObject.ob_ref_local]
    jnz .bfd_next                       ; alive
    mov r15, rdi
.bfd_unlock:
    mov rdi, r14
    call rt_mutex_unlock
    test r15, r15
    jz .bfd_done
    ; Only this thread merges its queue while attached, so the lock stays.
    lea rdi, [r15 + LOCK_OBJ_HOLDER]
    call lock_forget
    jmp .bfd_loop
.bfd_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC brc_forget_dead_locks

;; ============================================================================
;; brc_requeue_dead(rdi = PyObject *obj) -> nothing
;;
;; Drop the pin brc_drain_all_stw gave a dead object, but leave it dead in this
;; thread's queue rather than deallocate it: the thread holds a Python lock.
;; A weakref may have revived the object since, and then only the pin goes.
;; ============================================================================
BRD_OBJ   equ 8
BRD_FRAME equ 16
global brc_requeue_dead
DEF_FUNC brc_requeue_dead, BRD_FRAME
    mov [rbp - BRD_OBJ], rdi
    mov eax, [rdi + PyObject.ob_ref_shared]
.brd_cas:
    mov edx, eax
    sub edx, REF_SHARED_ONE
    cmp edx, REF_MERGED_BIT
    jne .brd_store
    or edx, REF_QUEUED_BIT
.brd_store:
    lock cmpxchg [rdi + PyObject.ob_ref_shared], edx
    jne .brd_cas
    cmp edx, REF_MERGED_BIT | REF_QUEUED_BIT
    jne .brd_done
    mov rdi, [rbp - BRD_OBJ]
    call brc_queue_own
.brd_done:
    leave
    ret
END_FUNC brc_requeue_dead

;; brc_queue_own(rdi = PyObject *obj, dead and flagged REF_QUEUED_BIT) -> nothing
BQO_OBJ   equ 8
BQO_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL brc_queue_own, BQO_FRAME
    push rbx
    mov [rbp - BQO_OBJ], rdi
    mov rbx, [gs:ThreadState.ts_self]
    mov eax, [rbx + ThreadState.ts_tid]
    and eax, BRC_BUCKET_MASK
    shl eax, 6
    lea rdi, [rel brc_buckets]
    add rdi, rax
    push rdi
    sub rsp, 8
    call rt_mutex_lock
    mov rsi, [rbp - BQO_OBJ]
    call brc_queue_push
    add rsp, 8
    pop rdi
    call rt_mutex_unlock
    pop rbx
    leave
    ret
END_FUNC brc_queue_own

;; ============================================================================
;; brc_drain_if_safe() -> nothing
;;
;; Merge this thread's queue unless it holds a Python lock; releasing the last
;; one raises EB_BRC_MERGE again.
;; ============================================================================
global brc_drain_if_safe
DEF_FUNC brc_drain_if_safe
    lock and qword [gs:ThreadState.ts_eval_breaker], ~EB_BRC_MERGE
    call brc_locks_held
    test rax, rax
    jle .bdi_drain
    call brc_forget_dead_locks
    call brc_locks_held
    test rax, rax
    jle .bdi_drain
    cmp qword [gs:ThreadState.ts_brc_len], BRC_HELD_MAX
    jb .bdi_done
.bdi_drain:
    mov rdi, [gs:ThreadState.ts_self]
    call brc_drain_thread
.bdi_done:
    leave
    ret
END_FUNC brc_drain_if_safe

;; ============================================================================
;; brc_wait_detach() -> nothing
;;
;; Detach before a wait of unbounded length, leaving no object queued that this
;; thread could have merged.  A remote thread that finds its owner detached
;; merges for it (brc_enqueue).  One that queued just before the detach is
;; caught by reading the length after it: brc_enqueue queues and then reads the
;; state, so at least one side sees the other.
;; ============================================================================
global brc_wait_detach
DEF_FUNC brc_wait_detach
.bwd_retry:
    cmp qword [gs:ThreadState.ts_brc_len], 0
    je .bwd_detach
    call brc_drain_if_safe
.bwd_detach:
    extern rt_detach_if_threaded
    call rt_detach_if_threaded
    cmp byte [rel rt_threaded], 0
    je .bwd_done
    cmp qword [gs:ThreadState.ts_brc_len], 0
    je .bwd_done
    call brc_locks_held
    test rax, rax
    jg .bwd_done
    extern rt_attach_if_threaded
    call rt_attach_if_threaded
    jmp .bwd_retry
.bwd_done:
    leave
    ret
END_FUNC brc_wait_detach

;; ============================================================================
;; brc_drain_all_stw() -> rax = libc-malloc'd PyObject** of deferred dead
;;   objects (each pinned with refcount=1), rdx = count (0 if none)
;;
;; Must ONLY be called inside STW (or single-threaded).  Drains every live
;; ThreadState's BRC queue so every object's refcount is exact before GC
;; reachability analysis.  Never calls obj_dealloc inside STW: objects whose
;; refcount reaches 0 are bumped back to 1 and returned for unlocked DECREF
;; after stw_start_world().
;; ============================================================================
BDA_BUF   equ 8
BDA_LEN   equ 16
BDA_CAP   equ 24
BDA_QLEN  equ 32
BDA_FRAME equ 40                        ; + 5 pushes = 80, 16-aligned
global brc_drain_all_stw
DEF_FUNC brc_drain_all_stw, BDA_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov qword [rbp - BDA_BUF], 0
    mov qword [rbp - BDA_LEN], 0
    mov qword [rbp - BDA_CAP], 0

    mov r15, [rel tstate_list_head]
.bda_ts_loop:
    test r15, r15
    jz .bda_done
    cmp qword [r15 + ThreadState.ts_brc_len], 0
    je .bda_ts_next
    mov rdi, r15
    lea rsi, [rbp - BDA_QLEN]
    call brc_take_queue
    test rax, rax
    jz .bda_ts_next
    mov rbx, rax
    mov r12, [rbp - BDA_QLEN]
    xor r13d, r13d
.bda_obj_loop:
    cmp r13, r12
    jae .bda_free_q
    mov r14, [rbx + r13*8]
    inc r13
    HG_DISABLE_CHECKING r14, 12
    mov rdi, r14
    call gc_promote_local_stw
    mov r8d, [r14 + PyObject.ob_ref_local]
    mov dword [r14 + PyObject.ob_ref_local], 0
    shl r8d, REF_SHARED_SHIFT
    mov eax, [r14 + PyObject.ob_ref_shared]
.bda_cas:
    mov edx, eax
    add edx, r8d
    and edx, ~REF_QUEUED_BIT
    or edx, REF_MERGED_BIT
    lock cmpxchg [r14 + PyObject.ob_ref_shared], edx
    jne .bda_cas
    mov dword [r14 + PyObject.ob_tid], REF_TID_MERGED
    cmp edx, REF_MERGED_BIT
    jne .bda_obj_loop
    ; Refcount reached 0 inside STW: pin to 1 and defer dealloc until after STW.
    mov dword [r14 + PyObject.ob_ref_shared], REF_MERGED_BIT | REF_SHARED_ONE
    mov rax, [rbp - BDA_LEN]
    cmp rax, [rbp - BDA_CAP]
    jb .bda_append
    mov rcx, [rbp - BDA_CAP]
    test rcx, rcx
    jnz .bda_grow
    mov ecx, 16
    jmp .bda_realloc
.bda_grow:
    shl rcx, 1
.bda_realloc:
    mov [rbp - BDA_CAP], rcx
    mov rdi, [rbp - BDA_BUF]
    lea rsi, [rcx * 8]
    call realloc wrt ..plt
    test rax, rax
    jz .bda_oom
    mov [rbp - BDA_BUF], rax
.bda_append:
    mov rax, [rbp - BDA_BUF]
    mov rcx, [rbp - BDA_LEN]
    mov [rax + rcx * 8], r14
    inc qword [rbp - BDA_LEN]
    jmp .bda_obj_loop
.bda_free_q:
    mov rdi, rbx
    call free wrt ..plt
.bda_ts_next:
    mov r15, [r15 + ThreadState.ts_next]
    jmp .bda_ts_loop
.bda_done:
    mov rax, [rbp - BDA_BUF]
    mov rdx, [rbp - BDA_LEN]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.bda_oom:
    CSTRING rdi, "out of memory draining BRC queues during STW"
    call fatal_error
END_FUNC brc_drain_all_stw

;; ============================================================================
;; rt_detach() -> nothing
;;
;; Transition the calling thread from TS_STATE_ATTACHED to TS_STATE_DETACHED.
;; If a Stop-The-World pause is currently waiting for attached threads to park,
;; decrement stw_remaining and wake the STW coordinator when it reaches 0.
;; ============================================================================
global rt_detach
DEF_FUNC rt_detach
    cmp byte [rel rt_threaded], 0
    je .rtd_done
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov rax, [gs:ThreadState.ts_self]
    cmp dword [rax + ThreadState.ts_state], TS_STATE_ATTACHED
    jne .rtd_unlock
    mov dword [rax + ThreadState.ts_state], TS_STATE_DETACHED
    HG_HAPPENS_BEFORE_SYM stw_remaining
    cmp dword [rel stw_requested], 0
    je .rtd_unlock
    cmp rax, [rel stw_owner_ts]
    je .rtd_unlock
    dec dword [rel stw_remaining]
    jnz .rtd_unlock
    ; Wake the STW coordinator waiting on stw_remaining
    mov eax, SYS_futex
    lea rdi, [rel stw_remaining]
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
.rtd_unlock:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
.rtd_done:
    leave
    ret
END_FUNC rt_detach

;; ============================================================================
;; rt_reattach() -> nothing
;;
;; Transition the calling thread back to TS_STATE_ATTACHED.  If a STW pause
;; is active, block on the stw_requested futex until the world resumes.
;; ============================================================================
global rt_reattach
DEF_FUNC rt_reattach
    cmp qword [rel rt_finalizing], 0
    je .rtr_not_fin
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .rtr_park_forever
.rtr_not_fin:
    cmp byte [rel rt_threaded], 0
    je .rtr_done
.rtr_retry:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    cmp qword [rel rt_finalizing], 0
    je .rtr_check_stw
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .rtr_shutdown_park
.rtr_check_stw:
    cmp dword [rel stw_requested], 0
    jne .rtr_wait
    mov rax, [gs:ThreadState.ts_self]
    mov dword [rax + ThreadState.ts_state], TS_STATE_ATTACHED
    HG_HAPPENS_AFTER_SYM stw_requested
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
.rtr_done:
    leave
    ret
.rtr_wait:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    mov eax, SYS_futex
    lea rdi, [rel stw_requested]
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    jmp .rtr_retry
.rtr_shutdown_park:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
.rtr_park_forever:
    call pause wrt ..plt
    jmp .rtr_park_forever
END_FUNC rt_reattach

;; ============================================================================
;; stw_safepoint() -> nothing
;;
;; Called from eval_breaker_slow (EB_STOP_WORLD) and long native loops (sre,
;; timsort).  Parks the calling thread until stw_start_world() clears
;; stw_requested and wakes all parked threads (or permanently if shutting down).
;; ============================================================================
global stw_safepoint
DEF_FUNC stw_safepoint
    cmp dword [rel stw_requested], 0
    je .sp_done
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    cmp dword [rel stw_requested], 0
    je .sp_unlock_done
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel stw_owner_ts]
    je .sp_unlock_done
    cmp dword [rax + ThreadState.ts_state], TS_STATE_ATTACHED
    jne .sp_unlock_wait
    mov dword [rax + ThreadState.ts_state], TS_STATE_PARKED
    HG_HAPPENS_BEFORE_SYM stw_remaining
    dec dword [rel stw_remaining]
    jnz .sp_unlock_wait
    mov eax, SYS_futex
    lea rdi, [rel stw_remaining]
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
.sp_unlock_wait:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    cmp qword [rel rt_finalizing], 0
    je .sp_wait_loop
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .sp_park_forever
.sp_wait_loop:
    mov eax, SYS_futex
    lea rdi, [rel stw_requested]
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    cmp qword [rel rt_finalizing], 0
    je .sp_recheck_stw
    mov rax, [gs:ThreadState.ts_self]
    cmp rax, [rel tstate_main_ptr]
    jne .sp_shutdown_unlock
.sp_recheck_stw:
    cmp dword [rel stw_requested], 0
    jne .sp_unlock_wait
    mov rax, [gs:ThreadState.ts_self]
    mov dword [rax + ThreadState.ts_state], TS_STATE_ATTACHED
    HG_HAPPENS_AFTER_SYM stw_requested
.sp_unlock_done:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
.sp_done:
    leave
    ret
.sp_shutdown_unlock:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
.sp_park_forever:
    call pause wrt ..plt
    jmp .sp_park_forever
END_FUNC stw_safepoint

;; ============================================================================
;; stw_stop_world() -> nothing
;;
;; Stop all other attached Python threads at safepoints.  No-op while
;; rt_threaded == 0.  Detaches self while acquiring stw_mutex so two concurrent
;; STW requesters never deadlock against each other.
;; ============================================================================
global stw_stop_world
DEF_FUNC stw_stop_world
    cmp byte [rel rt_threaded], 0
    je .ssw_done
    ; Detach while waiting on stw_mutex so another active STW does not wait on us.
    call rt_detach
    lea rdi, [rel stw_mutex]
    call rt_mutex_lock

    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov rcx, [gs:ThreadState.ts_self]
    mov dword [rcx + ThreadState.ts_state], TS_STATE_ATTACHED
    mov [rel stw_owner_ts], rcx
    mov dword [rel stw_requested], 1
    lock or qword [rel eval_breaker], EB_STOP_WORLD

    ; Count every other thread currently in TS_STATE_ATTACHED.
    xor edx, edx
    mov rax, [rel tstate_list_head]
.ssw_count:
    test rax, rax
    jz .ssw_counted
    cmp rax, rcx
    je .ssw_next
    cmp dword [rax + ThreadState.ts_state], TS_STATE_ATTACHED
    jne .ssw_next
    inc edx
.ssw_next:
    mov rax, [rax + ThreadState.ts_next]
    jmp .ssw_count
.ssw_counted:
    mov [rel stw_remaining], edx
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock

    ; Wait until every attached thread has parked or detached.
.ssw_wait:
    mov edx, [rel stw_remaining]
    test edx, edx
    jz .ssw_parked
    mov eax, SYS_futex
    lea rdi, [rel stw_remaining]
    mov esi, FUTEX_WAIT_PRIVATE
    ; edx = observed stw_remaining
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    jmp .ssw_wait
.ssw_parked:
    HG_HAPPENS_AFTER_SYM stw_remaining
.ssw_done:
    leave
    ret
END_FUNC stw_stop_world

;; ============================================================================
;; stw_start_world() -> nothing
;;
;; Resume all threads parked by stw_stop_world().  No-op while rt_threaded == 0.
;; ============================================================================
global stw_start_world
DEF_FUNC stw_start_world
    cmp qword [rel stw_owner_ts], 0
    je .srw_done
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    lock and qword [rel eval_breaker], ~EB_STOP_WORLD
    mov qword [rel stw_owner_ts], 0
    HG_HAPPENS_BEFORE_SYM stw_requested
    mov dword [rel stw_requested], 0
    mov eax, SYS_futex
    lea rdi, [rel stw_requested]
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 0x7FFFFFFF
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    lea rdi, [rel stw_mutex]
    call rt_mutex_unlock
.srw_done:
    leave
    ret
END_FUNC stw_start_world

;; ============================================================================
;; stw_reset_after_fork() -> nothing
;; Reset STW coordinator and IC lock state in a forked child (single thread
;; survives).
;; ============================================================================
global stw_reset_after_fork
DEF_FUNC_BARE stw_reset_after_fork
    mov dword [rel stw_mutex], 0
    mov dword [rel stw_requested], 0
    mov dword [rel stw_remaining], 0
    mov qword [rel stw_owner_ts], 0
    mov dword [rel ic_spec_lock], 0
    lea rdi, [rel ic_read_locks]
    xor eax, eax
    mov ecx, (IC_READ_LOCK_CNT * IC_READ_LOCK_STRIDE) / 8
    rep stosq
    lock and qword [rel eval_breaker], ~EB_STOP_WORLD
    lock and qword [gs:ThreadState.ts_eval_breaker], ~EB_GC_COLLECT
    ret
END_FUNC stw_reset_after_fork

;; ============================================================================
;; stw_notify_unlink(rdi = ThreadState *self) -> nothing
;;
;; Called by tstate_unlink while holding tstate_list_lock.  If a STW is waiting
;; on this exiting attached thread, decrement stw_remaining and wake owner.
;; ============================================================================
global stw_notify_unlink
DEF_FUNC_BARE stw_notify_unlink
    cmp dword [rdi + ThreadState.ts_state], TS_STATE_ATTACHED
    jne .snu_done
    mov dword [rdi + ThreadState.ts_state], TS_STATE_DETACHED
    HG_HAPPENS_BEFORE_SYM stw_remaining
    cmp dword [rel stw_requested], 0
    je .snu_done
    cmp rdi, [rel stw_owner_ts]
    je .snu_done
    dec dword [rel stw_remaining]
    jnz .snu_done
    mov eax, SYS_futex
    lea rdi, [rel stw_remaining]
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
.snu_done:
    ret
END_FUNC stw_notify_unlink

;; ============================================================================
;; rt_foreign_enter() -> eax = 0 (already attached), 1 (reattached Python
;;   thread), or 2 (newly created foreign ThreadState)
;;
;; Entry guard for C-to-Python callbacks (ctypes cx_tramp).  Uses POSIX
;; pthread_getspecific(rt_tstate_key) rather than ARCH_GET_GS because Linux
;; clone() inherits the creator's gs_base onto foreign pthreads whereas
;; pthread TLS keys are guaranteed NULL on every newly spawned foreign thread.
;; ============================================================================
global rt_foreign_enter
DEF_FUNC rt_foreign_enter
    push rbx
    push r12
    mov edi, [rel rt_tstate_key]
    call pthread_getspecific wrt ..plt
    test rax, rax
    jz .rfe_foreign

    ; Known Python thread: check shutdown before rt_threaded early-out, then
    ; reattach if detached (e.g. inside ALLOW_THREADS ffi_call).
    cmp qword [rel rt_finalizing], 0
    je .rfe_not_fin
    cmp rax, [rel tstate_main_ptr]
    jne .rfe_park_forever
.rfe_not_fin:
    cmp byte [rel rt_threaded], 0
    je .rfe_already
    cmp dword [rax + ThreadState.ts_state], TS_STATE_ATTACHED
    je .rfe_already
    call rt_reattach
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret

.rfe_already:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.rfe_park_forever:
    call pause wrt ..plt
    jmp .rfe_park_forever

.rfe_foreign:
    ; Foreign C pthread with no ThreadState: park if interpreter is shutting down.
    cmp qword [rel rt_finalizing], 0
    jne .rfe_park_forever
    extern rt_begin_thread_start
    call rt_begin_thread_start
    mov edi, 64
    mov esi, TSTATE_ALLOC_SZ
    call aligned_alloc wrt ..plt
    test rax, rax
    jz .rfe_oom
    mov rbx, rax
    mov rdi, rax
    mov ecx, TSTATE_ALLOC_SZ / 8
    xor eax, eax
    rep stosq

    mov rdi, rbx
    call tstate_install
    extern interp_main_ptr
    mov rax, [rel interp_main_ptr]
    mov [rbx + ThreadState.interp], rax
    mov edi, [rel rt_tstate_key]
    mov rsi, rbx
    call pthread_setspecific wrt ..plt
    call rt_tid_alloc
    mov [rbx + ThreadState.ts_tid], eax
    mov dword [rbx + ThreadState.ts_state], TS_STATE_DETACHED
    mov rdi, rbx
    call brc_register_thread
    call pthread_self wrt ..plt
    mov [rbx + ThreadState.ts_ident], rax
    mov eax, SYS_gettid
    syscall
    mov [rbx + ThreadState.ts_native_id], rax
    extern tstate_link_started
    call tstate_link_started
    call rt_reattach
    mov eax, 2
    pop r12
    pop rbx
    leave
    ret
.rfe_oom:
    CSTRING rdi, "out of memory creating foreign ThreadState"
    call fatal_error
END_FUNC rt_foreign_enter

;; ============================================================================
;; rt_foreign_leave(edi = flag from rt_foreign_enter) -> nothing
;; ============================================================================
global rt_foreign_leave
DEF_FUNC rt_foreign_leave, 8            ; + 1 push = 16, 16-aligned
    push rbx
    test edi, edi
    jz .rfl_done
    cmp edi, 1
    jne .rfl_foreign
    call rt_detach
    jmp .rfl_done

.rfl_foreign:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .rfl_no_exc
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.rfl_no_exc:
    call sre_cpcache_clear_thread
    mov rdi, [gs:ThreadState.ts_import_ns_portions]
    test rdi, rdi
    jz .rfl_no_ns
    mov qword [gs:ThreadState.ts_import_ns_portions], 0
    call obj_decref
.rfl_no_ns:
    mov rdi, [gs:ThreadState.ts_context]
    test rdi, rdi
    jz .rfl_no_context
    mov qword [gs:ThreadState.ts_context], 0
    inc qword [gs:ThreadState.ts_context_ver]
    call obj_decref
.rfl_no_context:
    mov rdi, [gs:ThreadState.ts_dict]
    test rdi, rdi
    jz .rfl_no_dict
    mov qword [gs:ThreadState.ts_dict], 0
    call obj_decref
.rfl_no_dict:
    mov rdi, [gs:ThreadState.frame_datastack_base]
    test rdi, rdi
    jz .rfl_no_stack
    mov qword [gs:ThreadState.frame_datastack_base], 0
    mov qword [gs:ThreadState.frame_datastack_top], 0
    mov qword [gs:ThreadState.frame_datastack_end], 0
    call ap_free
.rfl_no_stack:
    mov rdi, [gs:ThreadState.repr_stack]
    test rdi, rdi
    jz .rfl_no_repr
    call ap_free
.rfl_no_repr:
    mov rbx, [gs:ThreadState.ts_self]
    call ic_qsbr_flush
    mov rdi, rbx
    call brc_drain_thread
    call gc_thread_flush
    mov rdi, rbx
    call brc_unregister_thread
    mov rdi, rbx
    call brc_drain_thread
    call gc_thread_flush
    call sharded_rc_thread_exit
    call alloc_thread_flush
    call tstate_unlink
    mov edi, [rbx + ThreadState.ts_tid]
    call rt_tid_free

    ; Clear pthread TLS key and gs_base before freeing ThreadState
    mov edi, [rel rt_tstate_key]
    xor esi, esi
    call pthread_setspecific wrt ..plt
    mov eax, SYS_arch_prctl
    mov edi, ARCH_SET_GS
    xor esi, esi
    syscall

    mov rdi, [rbx + ThreadState.trash_buf]
    test rdi, rdi
    jz .rfl_no_trash
    call free wrt ..plt
.rfl_no_trash:
    mov rdi, [rbx + ThreadState.ssl_pw_buf]
    test rdi, rdi
    jz .rfl_no_ssl
    call free wrt ..plt
.rfl_no_ssl:
    mov rdi, [rbx + ThreadState.ts_path_scratch]
    test rdi, rdi
    jz .rfl_no_path
    call free wrt ..plt
.rfl_no_path:
    mov rdi, [rbx + ThreadState.ts_err_dyn]
    test rdi, rdi
    jz .rfl_no_err_dyn
    call free wrt ..plt
.rfl_no_err_dyn:
    mov rdi, [rbx + ThreadState.ts_qsbr_buf]
    test rdi, rdi
    jz .rfl_no_qsbr
    call free wrt ..plt
.rfl_no_qsbr:
    mov rdi, [rbx + ThreadState.ts_marshal]
    test rdi, rdi
    jz .rfl_no_marshal
    call free wrt ..plt
.rfl_no_marshal:
    mov rdi, [rbx + ThreadState.ts_eventloop]
    test rdi, rdi
    jz .rfl_no_eventloop
    call free wrt ..plt
.rfl_no_eventloop:
    mov rdi, rbx
    call free wrt ..plt

.rfl_done:
    pop rbx
    leave
    ret
END_FUNC rt_foreign_leave

;; ============================================================================
;; sharded_rc_read_live(rdi = PyObject *obj) -> rax = total refcount
;;
;; Cold helper for obj_get_refcount when ob_tid == REF_TID_SHARDED outside STW.
;; Sums ob_ref_shared >> 2 with every live thread's ts_sharded_rc[slot].
;; ============================================================================
DEF_FUNC_LOCAL sharded_rc_read_live
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, [rbx + PyObject.ob_ref_local] ; slot
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov eax, [rbx + PyObject.ob_ref_shared]
    sar eax, REF_SHARED_SHIFT
    movsxd rax, eax
    mov rcx, [rel tstate_list_head]
.srrl_loop:
    test rcx, rcx
    jz .srrl_done
%ifdef HELGRIND
    lea rdx, [rcx + ThreadState.ts_sharded_rc + r12*4]
    HG_DISABLE_CHECKING rdx, 4
%endif
    movsxd rdx, dword [rcx + ThreadState.ts_sharded_rc + r12*4]
    add rax, rdx
    mov rcx, [rcx + ThreadState.ts_next]
    jmp .srrl_loop
.srrl_done:
    mov rbx, rax
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC sharded_rc_read_live

;; ============================================================================
;; rc_promote_enqueue(rdi = PyObject *obj) -> nothing
;;
;; Queue a contended TYPE_FLAG_SHARDED_RC object for STW promotion to
;; REF_TID_SHARDED.  Takes a temporary +1 ref via obj_try_incref so the object
;; stays alive until rc_promote_pending_stw processes it.
;;
;; A sharded object dies only at a collection.  That suits what lives as long as
;; its module; a nested function, or a lambda with defaults, is made to be
;; dropped, and would keep what it captured alive.
;; ============================================================================
DEF_FUNC_LOCAL rc_promote_enqueue, 8    ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    extern func_type
    IS_OBJ_TYPE rbx, func_type
    jne .rpe_eligible
    mov rax, [rbx + PyFuncObject.func_code]
    test dword [rax + PyCodeObject.co_flags], CO_NESTED
    jnz .rpe_out
    cmp qword [rbx + PyFuncObject.func_defaults], 0
    je .rpe_eligible
    mov rax, [rbx + PyFuncObject.func_name]
    cmp byte [rax + PyStrObject.data], '<'
    je .rpe_out
.rpe_eligible:
    lea rdi, [rel rc_promote_lock]
    call rt_mutex_lock
    mov eax, [rbx + PyObject.ob_tid]
    test eax, eax
    jz .rpe_unlock
    cmp eax, REF_TID_SHARDED
    je .rpe_unlock
    cmp dword [rel sharded_rc_active], SHARDED_RC_CAP
    jae .rpe_unlock
    mov ecx, [rel rc_promote_len]
    cmp ecx, RC_PROMOTE_CAP
    jae .rpe_unlock
    ; Deduplicate within the small pending queue
    lea rdx, [rel rc_promote_buf]
    xor eax, eax
.rpe_dup:
    cmp eax, ecx
    jae .rpe_add
    cmp [rdx + rax*8], rbx
    je .rpe_unlock
    inc eax
    jmp .rpe_dup
.rpe_add:
    mov rdi, rbx
    call obj_try_incref
    test eax, eax
    jz .rpe_unlock
    mov ecx, [rel rc_promote_len]
    lea rdx, [rel rc_promote_buf]
    mov [rdx + rcx*8], rbx
    inc ecx
    mov [rel rc_promote_len], ecx
    lock or qword [rel eval_breaker], EB_RC_PROMOTE
.rpe_unlock:
    lea rdi, [rel rc_promote_lock]
    call rt_mutex_unlock
.rpe_out:
    pop rbx
    leave
    ret
END_FUNC rc_promote_enqueue

;; ============================================================================
;; rc_share_const_p(rdi = PyObject *obj, a contended code constant) -> nothing
;; ABI: preserve
;; Clobbers: rdi
;;
;; Shard the refcount of a constant several threads load, as rc_promote_enqueue
;; does for a function they call.  Only types that cannot run code when they
;; die, since a sharded object dies at a collection.  The last quarter of the
;; table is left to functions, types and modules.
;; ============================================================================
global rc_share_const_p
DEF_FUNC_BARE rc_share_const_p
    push rax
    push rcx
    push rdx
    push rsi
    push r8
    push r9
    push r10
    push r11
    sub rsp, 8
    cmp dword [rel sharded_rc_active], SHARDED_RC_CAP * 3 / 4
    jae .rsc_done
    cmp dword [rel rc_promote_len], RC_PROMOTE_CAP
    jae .rsc_done
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .rsc_share
    IS_TYPE rax, tuple_type
    je .rsc_share
    IS_TYPE rax, bytes_type
    je .rsc_share
    IS_TYPE rax, int_type
    jne .rsc_done
.rsc_share:
    call rc_promote_enqueue
.rsc_done:
    add rsp, 8
    pop r11
    pop r10
    pop r9
    pop r8
    pop rsi
    pop rdx
    pop rcx
    pop rax
    ret
END_FUNC rc_share_const_p

;; ============================================================================
;; rc_promote_pending_stw() -> nothing
;;
;; Called from eval_breaker_slow (zero locks held) when EB_RC_PROMOTE is set.
;; Runs a brief STW pause to transition queued objects to REF_TID_SHARDED.
;; ============================================================================
RPP_BRC_BUF  equ 8
RPP_BRC_LEN  equ 16
RPP_DEAD_LEN equ 24
RPP_DEAD_ARR equ 280                    ; 32 * 8 = 256 bytes at [rbp-280..rbp-25]
RPP_FRAME    equ 288                    ; + 4 pushes = 320, 16-aligned
global rc_promote_pending_stw
DEF_FUNC rc_promote_pending_stw, RPP_FRAME
    push rbx
    push r12
    push r13
    push r14
    lock and qword [rel eval_breaker], ~EB_RC_PROMOTE
    cmp dword [rel rc_promote_len], 0
    je .rpp_ret
    mov qword [rbp - RPP_DEAD_LEN], 0
    call stw_stop_world
    call brc_drain_all_stw
    mov [rbp - RPP_BRC_BUF], rax
    mov [rbp - RPP_BRC_LEN], rdx

    mov r12d, [rel rc_promote_len]
    mov dword [rel rc_promote_len], 0
    xor r13d, r13d
.rpp_loop:
    cmp r13d, r12d
    jae .rpp_start_world
    lea rax, [rel rc_promote_buf]
    mov rbx, [rax + r13*8]
    inc r13d
    HG_DISABLE_CHECKING rbx, 12
    mov eax, [rbx + PyObject.ob_tid]
    test eax, eax
    jz .rpp_loop
    cmp eax, REF_TID_SHARDED
    je .rpp_already_sharded

    ; Compute total refcount minus the queue's temporary +1 ref.
    xor ecx, ecx
    cmp eax, REF_TID_MERGED
    je .rpp_no_local
    mov ecx, [rbx + PyObject.ob_ref_local]
.rpp_no_local:
    mov edx, [rbx + PyObject.ob_ref_shared]
    sar edx, REF_SHARED_SHIFT
    add edx, ecx
    dec edx                             ; drop queue's +1 ref
    test edx, edx
    jle .rpp_dead

    ; Allocate a sharded RC slot (free stack first, else hwm).
    mov eax, [rel sharded_rc_free_len]
    test eax, eax
    jz .rpp_alloc_hwm
    dec eax
    mov [rel sharded_rc_free_len], eax
    lea rcx, [rel sharded_rc_free]
    mov r14d, [rcx + rax*4]
    jmp .rpp_got_slot
.rpp_alloc_hwm:
    mov r14d, [rel sharded_rc_hwm]
    cmp r14d, SHARDED_RC_CAP
    jae .rpp_full
    inc dword [rel sharded_rc_hwm]
.rpp_got_slot:
    ; Ensure every live thread's delta for this slot starts at 0.
    mov rcx, [rel tstate_list_head]
.rpp_zero_ts:
    test rcx, rcx
    jz .rpp_install
%ifdef HELGRIND
    lea rax, [rcx + ThreadState.ts_sharded_rc + r14*4]
    HG_DISABLE_CHECKING rax, 4
%endif
    mov dword [rcx + ThreadState.ts_sharded_rc + r14*4], 0
    mov rcx, [rcx + ThreadState.ts_next]
    jmp .rpp_zero_ts
.rpp_install:
    push rdx
    sub rsp, 8                          ; 16-byte aligned
    mov rdi, rbx
    call gc_promote_local_stw
    add rsp, 8
    pop rdx
    lea rax, [rel sharded_rc_objs]
    mov [rax + r14*8], rbx
    inc dword [rel sharded_rc_active]
    mov [rbx + PyObject.ob_ref_local], r14d
    shl edx, REF_SHARED_SHIFT
    or edx, REF_MERGED_BIT
    mov [rbx + PyObject.ob_ref_shared], edx
    mov dword [rbx + PyObject.ob_tid], REF_TID_SHARDED
    jmp .rpp_loop

.rpp_full:
    ; Table full: drop queue's +1 ref by folding into merged state.
    push rdx
    sub rsp, 8                          ; 16-byte aligned
    mov rdi, rbx
    call gc_promote_local_stw
    add rsp, 8
    pop rdx
    mov dword [rbx + PyObject.ob_ref_local], 0
    shl edx, REF_SHARED_SHIFT
    or edx, REF_MERGED_BIT
    mov [rbx + PyObject.ob_ref_shared], edx
    mov dword [rbx + PyObject.ob_tid], REF_TID_MERGED
    jmp .rpp_loop

.rpp_dead:
    mov rdi, rbx
    call gc_promote_local_stw
    mov dword [rbx + PyObject.ob_tid], REF_TID_MERGED
    mov dword [rbx + PyObject.ob_ref_local], 0
    mov dword [rbx + PyObject.ob_ref_shared], REF_MERGED_BIT | REF_SHARED_ONE
    mov rax, [rbp - RPP_DEAD_LEN]
    lea rcx, [rbp - RPP_DEAD_ARR]
    mov [rcx + rax*8], rbx
    inc rax
    mov [rbp - RPP_DEAD_LEN], rax
    jmp .rpp_loop

.rpp_already_sharded:
    mov ecx, [rbx + PyObject.ob_ref_local]
    dec dword [gs:ThreadState.ts_sharded_rc + rcx*4]
    jmp .rpp_loop

.rpp_start_world:
    call stw_start_world
    mov rdi, [rbp - RPP_BRC_BUF]
    mov rsi, [rbp - RPP_BRC_LEN]
    call ic_qsbr_decref_buf
    xor r13d, r13d
    mov r12, [rbp - RPP_DEAD_LEN]
.rpp_free_dead:
    cmp r13, r12
    jae .rpp_ret
    lea rcx, [rbp - RPP_DEAD_ARR]
    mov rdi, [rcx + r13*8]
    call obj_decref
    inc r13
    jmp .rpp_free_dead
.rpp_ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC rc_promote_pending_stw

;; ============================================================================
;; sharded_rc_sync_stw() -> (rax = PyObject** dead_buf or 0, rdx = count)
;;
;; Called ONLY during Stop-The-World.  Folds every thread's ts_sharded_rc[slot]
;; deltas into ob_ref_shared (zeroing per-thread slots).  Any sharded object
;; reaching total refcount <= 0 is detached from its slot and returned in
;; dead_buf (with ob_tid=REF_TID_MERGED, rc=1) for ic_qsbr_decref_buf after STW.
;; ============================================================================
SRS_BUF   equ 8
SRS_LEN   equ 16
SRS_CAP   equ 24
SRS_FRAME equ 32                        ; + 4 pushes = 64, 16-aligned
global sharded_rc_sync_stw
DEF_FUNC sharded_rc_sync_stw, SRS_FRAME
    push rbx
    push r12
    push r13
    push r14
    cmp dword [rel sharded_rc_active], 0
    je .srs_empty
    mov qword [rbp - SRS_BUF], 0
    mov qword [rbp - SRS_LEN], 0
    mov qword [rbp - SRS_CAP], 0
    xor r12d, r12d
    mov r13d, [rel sharded_rc_hwm]
.srs_loop:
    cmp r12d, r13d
    jae .srs_done
    lea rax, [rel sharded_rc_objs]
    mov rbx, [rax + r12*8]
    test rbx, rbx
    jz .srs_next
    ; Sum and zero all threads' deltas for slot r12d.
    xor r14d, r14d
    mov rcx, [rel tstate_list_head]
.srs_sum:
    test rcx, rcx
    jz .srs_fold
%ifdef HELGRIND
    lea rax, [rcx + ThreadState.ts_sharded_rc + r12*4]
    HG_DISABLE_CHECKING rax, 4
%endif
    add r14d, [rcx + ThreadState.ts_sharded_rc + r12*4]
    mov dword [rcx + ThreadState.ts_sharded_rc + r12*4], 0
    mov rcx, [rcx + ThreadState.ts_next]
    jmp .srs_sum
.srs_fold:
    HG_DISABLE_CHECKING rbx, 12
    mov eax, [rbx + PyObject.ob_ref_shared]
    sar eax, REF_SHARED_SHIFT
    add eax, r14d
    test eax, eax
    jle .srs_dead
    shl eax, REF_SHARED_SHIFT
    or eax, REF_MERGED_BIT
    mov [rbx + PyObject.ob_ref_shared], eax
    jmp .srs_next
.srs_dead:
    lea rax, [rel sharded_rc_objs]
    mov qword [rax + r12*8], 0
    mov ecx, [rel sharded_rc_free_len]
    lea rdx, [rel sharded_rc_free]
    mov [rdx + rcx*4], r12d
    inc ecx
    mov [rel sharded_rc_free_len], ecx
    dec dword [rel sharded_rc_active]
    mov dword [rbx + PyObject.ob_tid], REF_TID_MERGED
    mov dword [rbx + PyObject.ob_ref_local], 0
    mov dword [rbx + PyObject.ob_ref_shared], REF_MERGED_BIT | REF_SHARED_ONE
    ; Append rbx to dead_buf
    mov rcx, [rbp - SRS_LEN]
    cmp rcx, [rbp - SRS_CAP]
    jb .srs_push
    mov rax, [rbp - SRS_CAP]
    test rax, rax
    jnz .srs_dbl
    mov eax, 32
    jmp .srs_grow
.srs_dbl:
    shl rax, 1
.srs_grow:
    mov [rbp - SRS_CAP], rax
    mov rdi, [rbp - SRS_BUF]
    lea rsi, [rax * 8]
    call realloc wrt ..plt
    test rax, rax
    jz .srs_oom
    mov [rbp - SRS_BUF], rax
    mov rcx, [rbp - SRS_LEN]
.srs_push:
    mov rax, [rbp - SRS_BUF]
    mov [rax + rcx*8], rbx
    inc rcx
    mov [rbp - SRS_LEN], rcx
.srs_next:
    inc r12d
    jmp .srs_loop
.srs_done:
    mov rax, [rbp - SRS_BUF]
    mov rdx, [rbp - SRS_LEN]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.srs_empty:
    xor eax, eax
    xor edx, edx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.srs_oom:
    CSTRING rdi, "out of memory in sharded_rc_sync_stw"
    call fatal_error
END_FUNC sharded_rc_sync_stw

;; ============================================================================
;; sharded_rc_demote_obj_stw(rdi = PyObject *obj) -> nothing
;;
;; Called during STW on an unreachable cyclic object before releasing STW so
;; tp_clear can immediately free it when its cycle refs drop to 0.
;; ============================================================================
global sharded_rc_demote_obj_stw
DEF_FUNC_BARE sharded_rc_demote_obj_stw
    cmp dword [rdi + PyObject.ob_tid], REF_TID_SHARDED
    jne .srdo_ret
    mov eax, [rdi + PyObject.ob_ref_local]
    lea rcx, [rel sharded_rc_objs]
    mov qword [rcx + rax*8], 0
    mov edx, [rel sharded_rc_free_len]
    lea rcx, [rel sharded_rc_free]
    mov [rcx + rdx*4], eax
    inc edx
    mov [rel sharded_rc_free_len], edx
    dec dword [rel sharded_rc_active]
    mov dword [rdi + PyObject.ob_ref_local], 0
    mov dword [rdi + PyObject.ob_tid], REF_TID_MERGED
.srdo_ret:
    ret
END_FUNC sharded_rc_demote_obj_stw

;; ============================================================================
;; sharded_rc_demote_all_single() -> (rax = PyObject** buf or 0, rdx = count)
;;
;; Called by rt_try_unlatch_threading under tstate_list_lock when only one
;; thread exists.  Demotes all sharded objects back to normal owner-local RC
;; and returns any pending promotion-queue refs or zero-rc objects in buf for
;; the caller to release via ic_qsbr_decref_buf after releasing tstate_list_lock.
;; ============================================================================
SRD_BUF   equ 8
SRD_LEN   equ 16
SRD_CAP   equ 24
SRD_FRAME equ 32                        ; + 4 pushes = 64, 16-aligned
global sharded_rc_demote_all_single
DEF_FUNC sharded_rc_demote_all_single, SRD_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov qword [rbp - SRD_BUF], 0
    mov qword [rbp - SRD_LEN], 0
    mov qword [rbp - SRD_CAP], 0

    ; 1. Drain any pending rc_promote_buf entries (each holds a +1 ref to drop)
    mov r12d, [rel rc_promote_len]
    test r12d, r12d
    jz .srd_slots
    mov dword [rel rc_promote_len], 0
    lock and qword [rel eval_breaker], ~EB_RC_PROMOTE
    lea rdi, [r12 * 8]
    call malloc wrt ..plt
    test rax, rax
    jz .srd_oom
    mov [rbp - SRD_BUF], rax
    mov [rbp - SRD_CAP], r12
    mov [rbp - SRD_LEN], r12
    lea rsi, [rel rc_promote_buf]
    xor ecx, ecx
.srd_cp_pend:
    cmp ecx, r12d
    jae .srd_slots
    mov rdx, [rsi + rcx*8]
    mov [rax + rcx*8], rdx
    inc ecx
    jmp .srd_cp_pend

.srd_slots:
    cmp dword [rel sharded_rc_active], 0
    je .srd_reset
    mov r14d, [gs:ThreadState.ts_tid]
    xor r12d, r12d
    mov r13d, [rel sharded_rc_hwm]
.srd_loop:
    cmp r12d, r13d
    jae .srd_reset
    lea rax, [rel sharded_rc_objs]
    mov rbx, [rax + r12*8]
    test rbx, rbx
    jz .srd_next
    mov qword [rax + r12*8], 0
    mov edx, [gs:ThreadState.ts_sharded_rc + r12*4]
    mov dword [gs:ThreadState.ts_sharded_rc + r12*4], 0
    mov eax, [rbx + PyObject.ob_ref_shared]
    sar eax, REF_SHARED_SHIFT
    add eax, edx
    test eax, eax
    jle .srd_dead
    mov [rbx + PyObject.ob_tid], r14d
    mov [rbx + PyObject.ob_ref_local], eax
    mov dword [rbx + PyObject.ob_ref_shared], 0
    jmp .srd_next
.srd_dead:
    mov dword [rbx + PyObject.ob_tid], REF_TID_MERGED
    mov dword [rbx + PyObject.ob_ref_local], 0
    mov dword [rbx + PyObject.ob_ref_shared], REF_MERGED_BIT | REF_SHARED_ONE
    mov rcx, [rbp - SRD_LEN]
    cmp rcx, [rbp - SRD_CAP]
    jb .srd_push
    mov rax, [rbp - SRD_CAP]
    test rax, rax
    jnz .srd_dbl
    mov eax, 32
    jmp .srd_grow
.srd_dbl:
    shl rax, 1
.srd_grow:
    mov [rbp - SRD_CAP], rax
    mov rdi, [rbp - SRD_BUF]
    lea rsi, [rax * 8]
    call realloc wrt ..plt
    test rax, rax
    jz .srd_oom
    mov [rbp - SRD_BUF], rax
    mov rcx, [rbp - SRD_LEN]
.srd_push:
    mov rax, [rbp - SRD_BUF]
    mov [rax + rcx*8], rbx
    inc rcx
    mov [rbp - SRD_LEN], rcx
.srd_next:
    inc r12d
    jmp .srd_loop
.srd_reset:
    mov dword [rel sharded_rc_active], 0
    mov dword [rel sharded_rc_hwm], 0
    mov dword [rel sharded_rc_free_len], 0
    mov rax, [rbp - SRD_BUF]
    mov rdx, [rbp - SRD_LEN]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.srd_oom:
    CSTRING rdi, "out of memory in sharded_rc_demote_all_single"
    call fatal_error
END_FUNC sharded_rc_demote_all_single

;; ============================================================================
;; sharded_rc_thread_exit() -> nothing
;;
;; Fold this exiting thread's ts_sharded_rc deltas back into each sharded
;; object's ob_ref_shared before tstate_unlink.  Safe without STW because this
;; thread is still TS_STATE_ATTACHED, preventing concurrent STW slot freeing.
;; ============================================================================
global sharded_rc_thread_exit
DEF_FUNC_BARE sharded_rc_thread_exit
    cmp dword [rel sharded_rc_active], 0
    je .srte_ret
    xor ecx, ecx
    mov r8d, [rel sharded_rc_hwm]
    lea r9, [rel sharded_rc_objs]
.srte_loop:
    cmp ecx, r8d
    jae .srte_ret
    mov edx, [gs:ThreadState.ts_sharded_rc + rcx*4]
    test edx, edx
    jz .srte_next
    mov dword [gs:ThreadState.ts_sharded_rc + rcx*4], 0
    mov rax, [r9 + rcx*8]
    test rax, rax
    jz .srte_next
    shl edx, REF_SHARED_SHIFT
    HG_DISABLE_CHECKING rax, 12
    lock add dword [rax + PyObject.ob_ref_shared], edx
.srte_next:
    inc ecx
    jmp .srte_loop
.srte_ret:
    ret
END_FUNC sharded_rc_thread_exit

;; ============================================================================
;; sharded_rc_reset_after_fork(rdi = surviving ThreadState*) -> nothing
;;
;; Reset sharded RC locks/tables in a forked child and demote all sharded
;; objects back to normal owner-local RC owned by the surviving thread.
;; ============================================================================
global sharded_rc_reset_after_fork
DEF_FUNC_BARE sharded_rc_reset_after_fork
    mov dword [rel rc_promote_lock], 0
    mov dword [rel rc_promote_len], 0
    lock and qword [rel eval_breaker], ~EB_RC_PROMOTE
    mov r8d, [rel sharded_rc_hwm]
    test r8d, r8d
    jz .srf_reset
    mov r9d, [rdi + ThreadState.ts_tid]
    lea r10, [rel sharded_rc_objs]
    xor ecx, ecx
.srf_loop:
    cmp ecx, r8d
    jae .srf_reset
    mov rdx, [r10 + rcx*8]
    mov dword [rdi + ThreadState.ts_sharded_rc + rcx*4], 0
    test rdx, rdx
    jz .srf_next
    mov qword [r10 + rcx*8], 0
    mov eax, [rdx + PyObject.ob_ref_shared]
    sar eax, REF_SHARED_SHIFT
    test eax, eax
    jg .srf_alive
    mov eax, 1
.srf_alive:
    mov [rdx + PyObject.ob_tid], r9d
    mov [rdx + PyObject.ob_ref_local], eax
    mov dword [rdx + PyObject.ob_ref_shared], 0
.srf_next:
    inc ecx
    jmp .srf_loop
.srf_reset:
    mov dword [rel sharded_rc_active], 0
    mov dword [rel sharded_rc_hwm], 0
    mov dword [rel sharded_rc_free_len], 0
    ret
END_FUNC sharded_rc_reset_after_fork
