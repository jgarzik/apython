; attach.inc - Free-threaded attachment & eval-breaker interface (src/attach.asm)
;
; Multiple threads execute Python bytecode concurrently (no GIL).  All shared
; runtime state is protected by per-object/subsystem leaf futex locks and
; biased reference counting (src/sync.asm).
;
; ALLOW_THREADS_BEGIN / ALLOW_THREADS_END and BLOCKING_CALL mark the calling
; thread as TS_STATE_DETACHED around blocking syscalls and long native C calls
; so Stop-The-World (STW) GC, fork(), and shutdown pauses never wait on a
; blocked thread.  Between BEGIN and END the thread MUST NOT touch Python
; objects, allocate, free, read or write refcounts, or raise.
;
; Until a second thread or foreign callback closure is admitted (rt_threaded ==
; 0), both macros cost one load and one branch.

%ifndef ATTACH_INC
%define ATTACH_INC

; Process-wide bits of global eval_breaker.
EB_SIGNAL     equ 1             ; a signal arrived; the main thread runs handlers
EB_STOP_WORLD equ 4             ; STW safepoint requested (GC / fork / shutdown)
EB_UNLATCH_THREADING equ 32     ; sole remaining thread may clear rt_threaded
EB_RC_PROMOTE equ 64            ; promote contended shared objects to sharded RC

; Per-thread bits of ThreadState.ts_eval_breaker.
EB_BRC_MERGE  equ 8             ; this thread has queued BRC merges
EB_GC_COLLECT equ 16            ; deferred auto-GC collection on this thread
EB_NO_MEMORY  equ 128           ; ap_malloc used its reserve: raise MemoryError
EB_LOW_MEMORY equ 256           ; ...and it is still short: try to fill it

; ALLOW_THREADS_BEGIN -- detach the calling thread (TS_STATE_DETACHED) before
; a call that may block.  Clobbers every caller-saved register.
%macro ALLOW_THREADS_BEGIN 0
    extern rt_detach_if_threaded
    call rt_detach_if_threaded
%endmacro

; ALLOW_THREADS_END -- reattach the calling thread (TS_STATE_ATTACHED).
; Preserves rax and rdx (the blocked call's result); clobbers the other
; caller-saved registers.
%macro ALLOW_THREADS_END 0
    extern rt_attach_if_threaded
    call rt_attach_if_threaded
%endmacro

; BLOCKING_CALL fn -- `call fn` while detached (TS_STATE_DETACHED).  For a
; function that may block and touches no interpreter state: the syscall
; wrappers in runtime.asm.  rdi, rsi, rdx, rcx, r8 and r9 arrive as set; rax
; and rdx come back as the function left them.  Anything the call reads or
; writes through a pointer must be memory no other thread can move or free
; meanwhile -- a frame slot, a buffer this call owns.
%macro BLOCKING_CALL 1
    extern rt_blocking_call
    lea rax, [rel %1]
    call rt_blocking_call
%endmacro

; ALLOW_THREADS_BEGIN_WAIT -- ALLOW_THREADS_BEGIN for a wait of unbounded
; length.  First merges the objects other threads dropped, so none outlives its
; last reference for as long as the wait lasts.  Finalizers and weakref
; callbacks run here: the caller holds no leaf lock and no borrowed reference.
%macro ALLOW_THREADS_BEGIN_WAIT 0
    extern brc_wait_detach
    call brc_wait_detach
%endmacro

; BLOCKING_WAIT_CALL fn -- BLOCKING_CALL with the same merge first.
%macro BLOCKING_WAIT_CALL 1
    extern rt_blocking_wait_call
    lea rax, [rel %1]
    call rt_blocking_wait_call
%endmacro

%endif ; ATTACH_INC
