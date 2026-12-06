; sync.inc - Free-threaded synchronization primitives, biased RC constants,
; and leaf per-object locking macros (src/sync.asm).
;
; Every lock here is a 32-bit direct Linux futex word:
;   0 = unlocked
;   1 = locked (uncontended)
;   2 = locked (waiters parked in kernel)
;
; Empirical hardware probe on Intel Core Ultra 9 285K (24 cores) showed:
;   - spin=0 32-bit futex beats pthread_mutex_t by 21-40% at 2/4/8 threads
;     and beats spin=40 PAUSE by 1.9x at 8 threads.
;   - rt_threaded-gated OBJ_LOCK costs 0.19 ns/pair when single-threaded.
;
; CRITICAL INVARIANT for OBJ_LOCK / OBJ_UNLOCK:
;   Object locks are STRICTLY LEAF critical sections.  Never hold an object
;   lock across Python callbacks (__eq__, __hash__, __repr__, __del__, weakref
;   callbacks), blocking syscalls, or a DECREF that may reach zero.  Because
;   leaf sections never invoke Python or spawn threads, rt_threaded cannot
;   transition 0 -> 1 between OBJ_LOCK and OBJ_UNLOCK.

%ifndef SYNC_INC
%define SYNC_INC

; Register-width helper: map a 64-bit GPR token to its 32-bit sub-register
; via NASM token pasting (`_R32_%+%2`).
%define _R32_rax eax
%define _R32_rcx ecx
%define _R32_rdx edx
%define _R32_rbx ebx
%define _R32_rsi esi
%define _R32_rdi edi
%define _R32_r8  r8d
%define _R32_r9  r9d
%define _R32_r10 r10d
%define _R32_r11 r11d
%define _R32_r12 r12d
%define _R32_r13 r13d
%define _R32_r14 r14d
%define _R32_r15 r15d

; Linux futex / membarrier / sched_yield ABI
SYS_sched_yield    equ 24
SYS_futex          equ 202
SYS_membarrier     equ 324
FUTEX_WAIT_PRIVATE equ 128
FUTEX_WAKE_PRIVATE equ 129
MEMBARRIER_CMD_PRIVATE_EXPEDITED          equ 8
MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED equ 16

; ThreadState.ts_state values
TS_STATE_ATTACHED  equ 0
TS_STATE_DETACHED  equ 1
TS_STATE_PARKED    equ 2

; Biased Reference Counting (BRC) constants
REF_IMMORTAL_LOCAL equ 0xFFFFFFFF
REF_TID_IMMORTAL   equ 0
REF_TID_SHARDED    equ 0xFFFFFFFE ; ob_ref_local = slot (0..SHARDED_RC_CAP-1)
REF_TID_MERGED     equ 0xFFFFFFFF
SHARDED_RC_CAP     equ 1024       ; per-thread sharded refcount slots
REF_SHARED_SHIFT   equ 2
REF_SHARED_ONE     equ 4        ; 1 << REF_SHARED_SHIFT
REF_MERGED_BIT     equ 1        ; ob_ref_local has been folded into ob_ref_shared
REF_QUEUED_BIT     equ 2        ; object is queued on owner's BRC merge queue
REF_FLAGS_MASK     equ 3

; BRC thread-registry hash table size (power of 2)
BRC_NBUCKETS       equ 64
BRC_BUCKET_MASK    equ (BRC_NBUCKETS - 1)
BRC_BUCKET_STRIDE  equ 64       ; cache-line padded per bucket

; Striped per-thread IC reader locks (cache-line padded, indexed by ts_tid & 63)
IC_READ_LOCK_CNT    equ 64
IC_READ_LOCK_MASK   equ (IC_READ_LOCK_CNT - 1)
IC_READ_LOCK_STRIDE equ 64

; ---------------------------------------------------------------------------
; Leaf per-object locking macros.  Preserve ALL registers (only flags change).
; ---------------------------------------------------------------------------
%macro OBJ_LOCK 1               ; %1 = register holding PyObject*
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
%ifdef HELGRIND
    push rdi
    lea rdi, [%1 + PyObject.ob_mutex]
    extern rt_mutex_lock_p
    call rt_mutex_lock_p
    pop rdi
%else
%ifidni %1, rax
    push rcx
    mov ecx, 1
    xchg [%1 + PyObject.ob_mutex], ecx
    test ecx, ecx
    pop rcx
%else
    push rax
    mov eax, 1
    xchg [%1 + PyObject.ob_mutex], eax
    test eax, eax
    pop rax
%endif
    jz %%skip
    push rdi
    lea rdi, [%1 + PyObject.ob_mutex]
    extern rt_mutex_lock_slow_p
    call rt_mutex_lock_slow_p
    pop rdi
%endif
%%skip:
%endmacro

%macro OBJ_UNLOCK 1             ; %1 = register holding PyObject*
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
%ifdef HELGRIND
    push rdi
    lea rdi, [%1 + PyObject.ob_mutex]
    extern rt_mutex_unlock_p
    call rt_mutex_unlock_p
    pop rdi
%else
    lock dec dword [%1 + PyObject.ob_mutex]
    jz %%skip
    push rdi
    lea rdi, [%1 + PyObject.ob_mutex]
    extern rt_mutex_unlock_slow_p
    call rt_mutex_unlock_slow_p
    pop rdi
%endif
%%skip:
%endmacro

; Ordered two-object leaf lock (ascending address order, handles %1 == %2).
%macro OBJ_LOCK2 2              ; %1, %2 = distinct registers holding PyObject*
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
    push rdi
    push rsi
    lea rdi, [%1 + PyObject.ob_mutex]
    lea rsi, [%2 + PyObject.ob_mutex]
    extern rt_mutex_lock2_p
    call rt_mutex_lock2_p
    pop rsi
    pop rdi
%%skip:
%endmacro

%macro OBJ_UNLOCK2 2            ; %1, %2 = distinct registers holding PyObject*
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
    push rdi
    push rsi
    lea rdi, [%1 + PyObject.ob_mutex]
    lea rsi, [%2 + PyObject.ob_mutex]
    extern rt_mutex_unlock2_p
    call rt_mutex_unlock2_p
    pop rsi
    pop rdi
%%skip:
%endmacro

; Global futex lock gated by rt_threaded (preserves ALL registers).
%macro RT_LOCK_GATED 1          ; %1 = symbol of aligned dword futex
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
    push rdi
    lea rdi, [rel %1]
    extern rt_mutex_lock_p
    call rt_mutex_lock_p
    pop rdi
%%skip:
%endmacro

%macro RT_UNLOCK_GATED 1        ; %1 = symbol of aligned dword futex
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
    push rdi
    lea rdi, [rel %1]
    extern rt_mutex_unlock_p
    call rt_mutex_unlock_p
    pop rdi
%%skip:
%endmacro

; Always-active global futex lock (preserves ALL registers).
%macro RT_LOCK 1                ; %1 = symbol of aligned dword futex
    push rdi
    lea rdi, [rel %1]
    extern rt_mutex_lock_p
    call rt_mutex_lock_p
    pop rdi
%endmacro

%macro RT_UNLOCK 1              ; %1 = symbol of aligned dword futex
    push rdi
    lea rdi, [rel %1]
    extern rt_mutex_unlock_p
    call rt_mutex_unlock_p
    pop rdi
%endmacro

; Asymmetric-RCU IC read-side guard (r15 = ThreadState*, preserves ALL GPRs).
; On Linux 4.14+ (ic_membarrier_ok == 1): single thread-local L1 store (~0.3 ns,
; zero lock/fence/call); rare mutators pair via SYS_membarrier PRIVATE_EXPEDITED
; in ic_read_quiesce().  Falls back to 64-stripe futex locks if membarrier is
; unavailable.  Strictly leaf: never acquire OBJ_LOCK or ic_spec_lock inside.
%macro IC_READ_LOCK_VM 0
    extern ic_membarrier_ok
    cmp byte [rel ic_membarrier_ok], 0
    je %%slow
    mov dword [r15 + ThreadState.ts_ic_active], 1
    jmp %%done
%%slow:
    extern ic_read_lock_vm
    call ic_read_lock_vm
%%done:
%endmacro

%macro IC_READ_UNLOCK_VM 0
    extern ic_membarrier_ok
    cmp byte [rel ic_membarrier_ok], 0
    je %%slow
    mov dword [r15 + ThreadState.ts_ic_active], 0
    jmp %%done
%%slow:
    extern ic_read_unlock_vm
    call ic_read_unlock_vm
%%done:
%endmacro

%endif ; SYNC_INC
