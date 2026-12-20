; systrace.asm - sys.settrace and sys.setprofile, and the events they see.
;
; CPython 3.12 builds these on top of PEP 669's sys.monitoring; this builds
; them directly.  Monitoring would need a writable, versioned co_code and a
; second set of INSTRUMENTED_* opcodes to swap into it, and co_code here is
; inline object payload that arrives from marshal.  CPython layered them this
; way through 3.11 and inverted it only to serve monitoring, which nothing
; here asks for.
;
; WHAT IT COSTS WHEN IT IS OFF: nothing.  DISPATCH indexes opcode_table, and
; turning tracing on rewrites every entry of that table to eval_hook_thunk;
; turning it off copies the handlers back from opcode_table_real.  A
; `cmp [rel tracing]` inside DISPATCH would have been strictly worse: a second
; conditional branch at each expansion of the macro, against a design that
; deliberately spends one BTB entry per site on the indirect jump so each
; predicts its own successor.
;
; THE EVENTS, and where each is raised from:
;
;   'call'      eval_frame, once the frame's globals and eval_base_rsp are in
;               place so a raise from the tracer unwinds through it
;   'line'      the dispatch thunk, when the line changes or a jump goes
;               backwards
;   'opcode'    the same thunk, when the frame asked for f_trace_opcodes, and
;               some frame had asked before the last sys.settrace() (as in 3.12)
;   'return'    the top of eval_return, which is the single exit -- a return,
;               a yield and the unwinder's .no_handler all reach it.  rax and
;               current_exception between them say which of CPython's
;               PY_RETURN / PY_YIELD / PY_UNWIND it is, and all three map to
;               'return' the way CPython's legacy layer maps them
;   'exception' eval_exception_unwind, which is entered once per frame as an
;               exception propagates outward
;
; THE LINE RULE.  CPython decides statically which instructions start a line
; and then suppresses at run time when the dynamically previous instruction
; had the same line; on top of that it fires on EVERY backward jump, even
; within one line, which is what makes `while True: pass` traceable.  Here the
; static half is folded into the dynamic one: an event fires when the line
; differs from the last one reported, or when the offset went backwards.  The
; two are equivalent for compiler output.  END_FOR, END_SEND and RESUME need
; no special case -- the first two are only ever reached from an instruction on
; their own line, and RESUME is covered by the reset at frame entry, which is
; exactly why CPython special-cases it.
;
; RE-ENTRY.  tracing_depth is non-zero for the whole of a callback, so a trace
; function that itself runs Python is not traced.  sys.call_tracing exists to
; turn that off deliberately, and is four instructions, as CPython's is.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"


extern bound_builtin_new
extern method_descriptor_type
extern type_is_subtype
extern value_type
extern obj_call_n
extern method_type
extern obj_decref
extern none_singleton
extern frameobj_for
extern frameobj_refresh_pos
extern opcode_table
extern opcode_table_s1
extern opcode_table_real
extern opcode_table_s1_real
extern eval_hook_thunk
extern eval_s1_hook_thunk

; Per thread, as CPython's are, so in ThreadState (src/include/threadstate.inc):
;   sys_tracefunc, sys_profilefunc  the trace and profile functions, as
;                                   Values, or 0 for "not set"
;   tracing_depth                   non-zero while a callback is running:
;                                   nothing inside one is traced
;   systrace_any                    non-zero when either hook is installed,
;                                   or perf trampolines are on (perf.asm).
;                                   eval_frame and eval_return test this one
;                                   word rather than two, so the cost of
;                                   tracing being off is a single
;                                   predictable, never-taken branch
;
; eval_hook_mask and the dispatch tables it rewrites stay global: DISPATCH
; reads one table for every thread.

extern eval_hook_mask

section .data
align 64
systrace_lock:   dd 0
align 8

; Number of threads with an active trace function.  Because the dispatch
; table is process-wide, bit 1 of eval_hook_mask stays set while any thread
; is tracing (one thread's settrace(None) must not disable tracing for others).
systrace_threads: dq 0

; Whether any frame was ever given a true f_trace_opcodes, and whether that had
; happened by the last sys.settrace(f): 'opcode' events wait for the second.
global opcode_trace_asked
opcode_trace_asked: db 0
opcode_trace_on:    db 0

; Non-zero once opcode_table_real holds the handlers.  Written under
; systrace_lock, before eval_hook_mask first becomes non-zero and so before
; the first entry of either live table is overwritten.
ehs_real_saved:   db 0

section .rodata
ev_call:      db "call", 0
ev_line:      db "line", 0
ev_return:    db "return", 0
ev_exception: db "exception", 0
ev_opcode:    db "opcode", 0
ev_c_call:      db "c_call", 0
ev_c_return:    db "c_return", 0
ev_c_exception: db "c_exception", 0

section .text

;; ============================================================================
;; eval_hooks_set(edi = which bit, esi = 1 to set / 0 to clear)
;;   -> nothing (opcode_table and opcode_table_s1 rewritten to match)
;;
;; The dispatch tables are shared by `-t` and by sys.settrace, so it is the OR
;; of the two that decides whether DISPATCH reaches the handlers or the thunk.
;; ============================================================================
global eval_hooks_set
DEF_FUNC eval_hooks_set
    RT_LOCK systrace_lock
    call eval_hooks_set_locked
    RT_UNLOCK systrace_lock
    leave
    ret
END_FUNC eval_hooks_set

;; ============================================================================
;; eval_hooks_set_locked(edi = bit, esi = 1/0) -> nothing
;; The caller holds systrace_lock.
;;
;; Entries are rewritten one aligned qword at a time while other threads
;; dispatch through them.  A thread sees each opcode hooked or not; either is
;; a state the pointer swap this replaces also exposed, because the thunk
;; forwards to the real handler and re-reads eval_hook_mask itself.
;;
;; The order is what a fork from another thread depends on, since the child
;; inherits whatever instant it was taken at: opcode_table_real is complete
;; and ehs_real_saved set BEFORE the mask first becomes non-zero, so a
;; non-zero mask always has a whole copy to restore from.
;; ============================================================================
DEF_FUNC_LOCAL eval_hooks_set_locked
    mov ecx, edi
    mov eax, 1
    shl rax, cl
    mov r8, [rel eval_hook_mask]    ; r8 = the mask as it was
    mov rdx, r8
    test esi, esi
    jz .ehs_clear
    or rdx, rax
    jmp .ehs_apply
.ehs_clear:
    not rax
    and rdx, rax
.ehs_apply:
    cmp rdx, r8
    je .ehs_done
    cmp byte [rel ehs_real_saved], 0
    jne .ehs_publish
    ; First hook of the process: the live tables still name the handlers.
    lea rsi, [rel opcode_table]
    lea rdi, [rel opcode_table_real]
    mov ecx, 256
    rep movsq
    lea rsi, [rel opcode_table_s1]
    lea rdi, [rel opcode_table_s1_real]
    mov ecx, 256
    rep movsq
    mov byte [rel ehs_real_saved], 1
.ehs_publish:
    mov [rel eval_hook_mask], rdx
    test r8, r8
    jz .ehs_sync                ; nothing was hooked: fill
    test rdx, rdx
    jnz .ehs_done               ; still hooked: only the mask changed
.ehs_sync:
    call ehs_sync_tables
.ehs_done:
    leave
    ret
END_FUNC eval_hooks_set_locked

;; ============================================================================
;; ehs_sync_tables() -> nothing; clobbers rax, rcx, rsi, rdi
;;
;; Make both dispatch tables match eval_hook_mask: every entry the thunk while
;; any hook is set, the handlers otherwise.  Idempotent.  The caller holds
;; systrace_lock, or is the only thread there is.
;; ============================================================================
DEF_FUNC_BARE_LOCAL ehs_sync_tables
    cmp qword [rel eval_hook_mask], 0
    je .est_restore
    lea rax, [rel eval_hook_thunk]
    lea rdi, [rel opcode_table]
    mov ecx, 256
    rep stosq
    lea rax, [rel eval_s1_hook_thunk]
    lea rdi, [rel opcode_table_s1]
    mov ecx, 256
    rep stosq
    ret
.est_restore:
    cmp byte [rel ehs_real_saved], 0
    je .est_done                ; never hooked: the live tables are the handlers
    lea rsi, [rel opcode_table_real]
    lea rdi, [rel opcode_table]
    mov ecx, 256
    rep movsq
    lea rsi, [rel opcode_table_s1_real]
    lea rdi, [rel opcode_table_s1]
    mov ecx, 256
    rep movsq
.est_done:
    ret
END_FUNC ehs_sync_tables

;; ============================================================================
;; systrace_after_fork_child() -> nothing
;;
;; Only the forking thread survives in the child; reset systrace_threads to
;; match its own tracing state so vanished threads do not keep tracing enabled.
;;
;; A thread that vanished may have been part-way through rewriting the
;; dispatch tables, so they are rewritten whole from the mask whether or not
;; the mask changes here.
;; ============================================================================
global systrace_after_fork_child
DEF_FUNC systrace_after_fork_child
    mov dword [rel systrace_lock], 0
    mov rax, [gs:ThreadState.systrace_any]
    and eax, SYSTRACE_ANY_HOOK
    mov [rel systrace_threads], rax
    mov edi, 1
    mov esi, eax
    call eval_hooks_set
    call ehs_sync_tables
    leave
    ret
END_FUNC systrace_after_fork_child

;; ============================================================================
;; systrace_recount() -> nothing (systrace_any updated)
;; ============================================================================
DEF_FUNC_BARE_LOCAL systrace_recount
    cmp qword [gs:ThreadState.sys_tracefunc], 0
    jne .src_on
    cmp qword [gs:ThreadState.sys_profilefunc], 0
    jne .src_on
    lock and qword [gs:ThreadState.systrace_any], ~SYSTRACE_ANY_HOOK
    ret
.src_on:
    lock or qword [gs:ThreadState.systrace_any], SYSTRACE_ANY_HOOK
    ret
END_FUNC systrace_recount

;; ============================================================================
;; systrace_active() -> eax = 1 when a callback may be made right now
;;
;; A trace function is set, and we are not already inside one.  Everything
;; below opens with this, because the answer is the same for all five events.
;; ============================================================================
DEF_FUNC_BARE_LOCAL systrace_active
    xor eax, eax
    cmp qword [gs:ThreadState.tracing_depth], 0
    jne .sta_no
    cmp qword [gs:ThreadState.sys_tracefunc], 0
    je .sta_no
    mov eax, 1
.sta_no:
    ret
END_FUNC systrace_active

;; ============================================================================
;; systrace_invoke(rdi = the callback Value, rsi = frame object,
;;                 rdx = the event name, a C string, rcx = the arg Value)
;;   -> rax = the callback's result Value, or 0 with an exception pending
;;
;; One call, with tracing suppressed around it.  The frame object is BORROWED
;; and INCREFd for the duration, because the callback may drop the last other
;; reference to it.  The ARG is borrowed too and is never touched: every
;; caller already holds it for as long as the call lasts.
;; ============================================================================
SI_FN    equ 8
SI_SAVED equ 16             ; the exception in flight, parked across the call
SI_ARGS  equ 40             ; three Values: frame, event, arg
SI_EVENT equ 48
SI_KW_NAMES equ 56
SI_PREV_EV   equ 64
SI_PREV_FR   equ 72
SI_PREV_FLOC equ 80
SI_RES       equ 88         ; the callback's result, across the epilogue's calls
SI_FRAME     equ 96
DEF_FUNC_LOCAL systrace_invoke, SI_FRAME
    mov [rbp - SI_FN], rdi
    mov [rbp - SI_ARGS], rsi
    mov [rbp - SI_ARGS + 16], rcx
    mov [rbp - SI_EVENT], rdx

    INCREF rsi

    ; The event name is a str built here rather than interned once: these are
    ; five short literals and a callback runs Python for far longer.
    mov rdi, [rbp - SI_EVENT]
    extern str_from_cstr_heap
    call str_from_cstr_heap
    test rax, rax
    jz .si_fail
    mov [rbp - SI_ARGS + 8], rax

    ; The 'exception' event and the 'return' of an unwinding frame arrive with
    ; an exception in flight.  Clear current_exception while the callback runs
    ; so Python code never executes with one pending, then restore it (or chain
    ; a new exception raised by the callback via exc_install).
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - SI_SAVED], rax
    mov qword [gs:ThreadState.current_exception], 0
    ; An opcode trace can run between KW_NAMES and CALL. Those names
    ; belong to the traced frame's pending call, not to this callback.
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - SI_KW_NAMES], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    ; Record which trace event is active so frame.f_lineno can enforce CPython's
    ; rule (allowed on 'line'/'opcode', refused on 'call'/'return'/'exception').
    mov rax, [gs:ThreadState.ts_trace_event]
    mov [rbp - SI_PREV_EV], rax
    mov rdx, [rbp - SI_EVENT]
    xor ecx, ecx
    CMP_SYM rdx, ev_call
    je .si_ev_call
    CMP_SYM rdx, ev_line
    je .si_ev_line
    CMP_SYM rdx, ev_return
    je .si_ev_ret
    CMP_SYM rdx, ev_exception
    je .si_ev_exc
    CMP_SYM rdx, ev_opcode
    jne .si_ev_set
    mov ecx, 5
    jmp .si_ev_set
.si_ev_call:
    mov ecx, 1
    jmp .si_ev_set
.si_ev_line:
    mov ecx, 2
    jmp .si_ev_set
.si_ev_ret:
    mov ecx, 3
    jmp .si_ev_set
.si_ev_exc:
    mov ecx, 4
.si_ev_set:
    mov [gs:ThreadState.ts_trace_event], rcx
    mov rax, [gs:ThreadState.ts_trace_frame]
    mov [rbp - SI_PREV_FR], rax
    mov rax, [rbp - SI_ARGS]
    mov rax, [rax + PyFrameObject.f_frame]
    mov [gs:ThreadState.ts_trace_frame], rax
    mov rax, [gs:ThreadState.ts_trace_flocals]
    mov [rbp - SI_PREV_FLOC], rax
    mov qword [gs:ThreadState.ts_trace_flocals], 0

    inc qword [gs:ThreadState.tracing_depth]
    mov rdi, [rbp - SI_FN]
    lea rsi, [rbp - SI_ARGS]
    mov edx, 3
    call obj_call_n             ; err: 0 goes to the caller as it stands
    ; If the trace callback touched frame.f_locals on a fast-locals frame,
    ; sync modifications/deletions back to localsplus before leaving tracing.
    test rax, rax
    jz .si_no_sync
    cmp qword [gs:ThreadState.ts_trace_flocals], 0
    je .si_no_sync
    mov [rbp - SI_RES], rax
    mov rdi, [rbp - SI_ARGS]
    call systrace_locals_to_fast
    test eax, eax
    jnz .si_sync_ok
    ; Warning escalated to error (e.g. -Werror): drop callback result.
    mov rdi, [rbp - SI_RES]
    XDECREF_V rdi, rdx
    xor eax, eax
    jmp .si_no_sync
.si_sync_ok:
    mov rax, [rbp - SI_RES]
.si_no_sync:
    dec qword [gs:ThreadState.tracing_depth]
    mov rcx, [rbp - SI_PREV_FLOC]
    mov [gs:ThreadState.ts_trace_flocals], rcx
    mov rcx, [rbp - SI_PREV_FR]
    mov [gs:ThreadState.ts_trace_frame], rcx
    mov rcx, [rbp - SI_PREV_EV]
    mov [gs:ThreadState.ts_trace_event], rcx

    mov [rbp - SI_RES], rax
    mov rsi, [rbp - SI_SAVED]
    test rsi, rsi
    jz .si_exc_settled
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jnz .si_replaced
    mov [gs:ThreadState.current_exception], rsi
    jmp .si_exc_settled
.si_replaced:
    extern exc_set_context
    call exc_set_context        ; rdi = the new one, rsi = what it replaced
    mov rdi, [rbp - SI_SAVED]
    call obj_decref
.si_exc_settled:
    mov rdi, [rbp - SI_ARGS + 8]
    call obj_decref
    mov rdi, [rbp - SI_ARGS]
    call obj_decref
    mov rax, [rbp - SI_KW_NAMES]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rax, [rbp - SI_RES]
    leave
    ret
.si_fail:
    mov rdi, [rbp - SI_ARGS]
    call obj_decref
    xor eax, eax
    leave
    ret
END_FUNC systrace_invoke

;; ============================================================================
;; systrace_result(rdi = the frame object, rsi = the callback's result)
;;   -> eax = 0, or -1 with an exception pending
;;
;; CPython's trace_trampoline tail.  NULL means the callback raised: tracing
;; is turned off wholesale, as sys.settrace(None) would, and the frame's local
;; hook is dropped -- otherwise every later event would re-enter a function
;; that is known to fail.  None leaves f_trace alone; anything else becomes
;; the frame's local trace function.
;; ============================================================================
DEF_FUNC_LOCAL systrace_result, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    test rsi, rsi
    jz .sr_failed

    LOAD_NONE rcx
    cmp rsi, rcx
    je .sr_drop_result

    mov rdi, [rbx + PyFrameObject.f_trace]
    mov [rbx + PyFrameObject.f_trace], rsi
    test rdi, rdi
    jz .sr_ok
    DECREF_V rdi, rcx           ; any Value: sys.settrace(5) is accepted
    jmp .sr_ok

.sr_drop_result:
    mov rdi, rsi
    call obj_decref
.sr_ok:
    xor eax, eax
    pop rbx
    leave
    ret

.sr_failed:
    mov rdi, [rbx + PyFrameObject.f_trace]
    mov qword [rbx + PyFrameObject.f_trace], 0
    test rdi, rdi
    jz .sr_off
    DECREF_V rdi, rcx           ; any Value: sys.settrace(5) is accepted
.sr_off:
    ; This thread's trace function only: systrace_install keeps the count of
    ; tracing threads, and the dispatch tables stay hooked while another
    ; thread is still being traced.
    mov rdi, [gs:ThreadState.ts_self]
    xor esi, esi
    call systrace_install
    mov eax, -1
    pop rbx
    leave
    ret
END_FUNC systrace_result

;; ============================================================================
;; systrace_profile(rdi = the event name, rsi = the arg Value)
;;   -> eax = 0, or -1 with an exception pending
;;
;; The profile hook is global, not per-frame: it sees every frame's 'call' and
;; 'return' and no lines at all, which is the whole point of it.  Its return
;; value is ignored, as CPython ignores it.
;; ============================================================================
SPR_EVENT equ 8
SPR_ARG   equ 16
SPR_OBJ   equ 24
SPR_FRAME equ 40            ; + 0 pushes = 40; padded to 48 below
DEF_FUNC_LOCAL systrace_profile, 48
    mov [rbp - SPR_EVENT], rdi
    mov [rbp - SPR_ARG], rsi
    cmp qword [gs:ThreadState.tracing_depth], 0
    jne .spr_none
    cmp qword [gs:ThreadState.sys_profilefunc], 0
    je .spr_none
    mov rdi, [gs:ThreadState.eval_saved_r12]
    test rdi, rdi
    jz .spr_none
    call frameobj_for
    test rax, rax
    jz .spr_none
    mov [rbp - SPR_OBJ], rax

    mov rdi, [gs:ThreadState.sys_profilefunc]
    mov rsi, rax
    mov rdx, [rbp - SPR_EVENT]
    mov rcx, [rbp - SPR_ARG]
    call systrace_invoke
    test rax, rax
    jz .spr_raised
    mov rdi, rax
    DECREF_V rdi, rcx           ; any Value: sys.settrace(5) is accepted
    mov rdi, [rbp - SPR_OBJ]
    call obj_decref
    xor eax, eax
    leave
    ret
.spr_raised:
    ; A profile function that raised turns profiling off, the way a trace
    ; function that raised turns tracing off.
    mov rdi, [gs:ThreadState.sys_profilefunc]
    mov qword [gs:ThreadState.sys_profilefunc], 0
    test rdi, rdi
    jz .spr_off
    DECREF_V rdi, rcx           ; any Value: sys.settrace(5) is accepted
.spr_off:
    call systrace_recount
    mov rdi, [rbp - SPR_OBJ]
    call obj_decref
    mov eax, -1
    leave
    ret
.spr_none:
    xor eax, eax
    leave
    ret
END_FUNC systrace_profile

;; ============================================================================
;; systrace_c_callable(rdi = the callable Value, rsi = its arguments, rdx = how
;;                     many) -> rax = what the c_* events name, owned, or 0
;;
;; They are for C functions only, and carry the function itself.  A method
;; called through its type is named bound to its first argument, as CPython
;; names it, and is passed over when that is not one it takes.  So is a slot
;; wrapper.
;; ============================================================================
SCB_ARGS  equ 16
SCB_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC systrace_c_callable, SCB_FRAME
    push rbx
    cmp qword [gs:ThreadState.sys_profilefunc], 0
    je .scc_no
    cmp qword [gs:ThreadState.tracing_depth], 0
    jne .scc_no
    V_TEST_PTR rdi, rcx
    ja .scc_no
    mov rcx, [rdi + PyObject.ob_type]
    IS_TYPE rcx, method_type
    jne .scc_unwrapped
    lea rsi, [rdi + PyMethodObject.im_self]
    mov edx, 1
    mov rdi, [rdi + PyMethodObject.im_func]
    V_TEST_PTR rdi, rcx
    ja .scc_no
    mov rcx, [rdi + PyObject.ob_type]
.scc_unwrapped:
    mov rax, rdi
    IS_BUILTIN_TYPE rcx
    je .scc_yes
    IS_TYPE rcx, method_descriptor_type
    jne .scc_no
    test rdx, rdx
    jz .scc_no
    mov rbx, rdi
    mov rdi, [rsi]
    mov [rbp - SCB_ARGS], rdi
    call value_type
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_owner]
    test rsi, rsi
    jz .scc_bind
    call type_is_subtype
    test eax, eax
    jz .scc_no
.scc_bind:
    mov rdi, rbx
    mov rsi, [rbp - SCB_ARGS]
    call bound_builtin_new
    jmp .scc_out
.scc_yes:
    INCREF rax
    jmp .scc_out
.scc_no:
    xor eax, eax
.scc_out:
    pop rbx
    leave
    ret
END_FUNC systrace_c_callable

;; ============================================================================
;; systrace_c_event(rdi = the builtin, esi = 0 for c_call, 1 for c_return,
;;                  2 for c_exception) -> nothing
;;
;; The three events around a call into C.  profile.py needs them: without
;; them every builtin's time is charged to its caller.
;; ============================================================================
SCE_FN    equ 8
SCE_FRAME equ 16            ; + 0 pushes = 16
global systrace_c_event
DEF_FUNC systrace_c_event, SCE_FRAME
    mov [rbp - SCE_FN], rdi
    lea rdx, [rel ev_c_call]
    test esi, esi
    jz .sce_go
    lea rdx, [rel ev_c_return]
    cmp esi, 1
    je .sce_go
    lea rdx, [rel ev_c_exception]
.sce_go:
    mov rdi, rdx                ; the event name
    mov rsi, [rbp - SCE_FN]     ; the arg, borrowed
    call systrace_profile
    leave
    ret
END_FUNC systrace_c_event

;; ============================================================================
;; systrace_call() -> eax = 0, or -1 with an exception pending
;;
;; The 'call' event, from eval_frame.  The GLOBAL trace function is the one
;; consulted here -- that is what makes a per-frame f_trace exist at all, and
;; it is why a frame entered while tracing is off is never traced.
;; ============================================================================
STC_OBJ   equ 8
STC_TMP   equ 16            ; a temporary held across a call
STC_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global systrace_call
DEF_FUNC systrace_call, STC_FRAME
    ; A generator function's first pass through eval_frame exists only to run
    ; RETURN_GENERATOR and hand back the generator object; CPython reports
    ; nothing for it, and the 'call' its caller sees comes from the first
    ; send().  The instruction about to run is what says which pass this is.
    mov rax, [gs:ThreadState.eval_saved_r12]   ; the running frame
    test rax, rax
    jz .stc_not_birth
    mov rax, [rax + PyFrame.disp_ip]
    test rax, rax
    jz .stc_not_birth
    cmp byte [rax], OP_RETURN_GENERATOR
    je .stc_none
.stc_not_birth:

    lea rdi, [rel ev_call]
    LOAD_NONE rsi
    call systrace_profile
    test eax, eax
    js .stc_out

    call systrace_active
    test eax, eax
    jz .stc_none

    mov rdi, [gs:ThreadState.eval_saved_r12]
    test rdi, rdi
    jz .stc_none
    ; Do not expose internal Python stand-ins for CPython's C _thread, _io,
    ; and _imp modules to sys.settrace (bdb/pdb/trace expect C-level frames).
    mov rax, [rdi + PyFrame.code]
    test rax, rax
    jz .stc_not_hidden
    mov rcx, [rax + PyCodeObject.co_filename]
    test rcx, rcx
    jz .stc_not_hidden
    push rcx
    sub rsp, 8
    lea rdi, [rcx + PyStrObject.data]
    mov rsi, [rcx + PyStrObject.ob_size]
    CSTRING rdx, "_thread.py"
    extern pc_is_dynload_path
    call pc_is_dynload_path
    test eax, eax
    jnz .stc_hidden_pop
    mov rcx, [rsp + 8]
    lea rdi, [rcx + PyStrObject.data]
    mov rsi, [rcx + PyStrObject.ob_size]
    CSTRING rdx, "_io.py"
    call pc_is_dynload_path
    test eax, eax
    jnz .stc_hidden_pop
    mov rcx, [rsp + 8]
    lea rdi, [rcx + PyStrObject.data]
    mov rsi, [rcx + PyStrObject.ob_size]
    CSTRING rdx, "_imp.py"
    call pc_is_dynload_path
    test eax, eax
    jnz .stc_hidden_pop
    add rsp, 8
    pop rcx
    mov rdi, [gs:ThreadState.eval_saved_r12]
    jmp .stc_not_hidden
.stc_hidden_pop:
    add rsp, 8
    pop rcx
    jmp .stc_none
.stc_not_hidden:
    call frameobj_for
    test rax, rax
    jz .stc_none
    mov [rbp - STC_OBJ], rax
    ; Seed the line state from where the frame actually IS.  That is the
    ; RESUME, or the generator prologue's POP_TOP just before it, and CPython
    ; reports neither: `def g(n):` is never a line of g's body, and a
    ; generator resuming does not re-report the line it suspended on.  A
    ; module's RESUME carries line 0, which is why the module's first real
    ; line still fires.
    mov rdi, rax
    call frameobj_refresh_pos
    mov rax, [rbp - STC_OBJ]
    mov rcx, [rax + PyFrameObject.f_lasti]
    sar rcx, 1
    mov [rax + PyFrameObject.ft_prev], rcx
    ; Seed ft_line ONLY when resuming a generator/coroutine (f_lasti > 0) so
    ; it does not re-report the line it suspended on.  On a fresh entry
    ; (f_lasti == 0, RESUME 0), leave ft_line at -1: RESUME itself is skipped
    ; by systrace_line, while one-line functions (`def f(): return 1`), class
    ; bodies (whose __module__/__qualname__ start on co_firstlineno), and empty
    ; modules still fire their entry line event as CPython does.
    test rcx, rcx
    jz .stc_seeded
    mov rcx, [rax + PyFrameObject.f_lineno]
    test rcx, rcx
    jle .stc_seeded
    mov [rax + PyFrameObject.ft_line], rcx
.stc_seeded:

    mov rdi, [gs:ThreadState.sys_tracefunc]
    mov rsi, rax
    lea rdx, [rel ev_call]
    LOAD_NONE rcx    ; the arg is borrowed; invoke never drops it
    call systrace_invoke
    mov rsi, rax
    mov rdi, [rbp - STC_OBJ]
    call systrace_result
    mov [rbp - STC_TMP], rax
    mov rdi, [rbp - STC_OBJ]
    call obj_decref
    mov rax, [rbp - STC_TMP]
    leave
    ret
.stc_none:
    xor eax, eax
.stc_out:
    leave
    ret
END_FUNC systrace_call

;; ============================================================================
;; systrace_local(rdi = the event name, rsi = the arg Value)
;;   -> eax = 0, or -1 with an exception pending
;;
;; The three events that go to the frame's OWN hook rather than to the global
;; one: 'line', 'return' and 'exception'.  A frame with no f_trace is not
;; traced, which is how a `return None` from the 'call' handler switches local
;; tracing off for a whole call -- bdb's set_continue does exactly that.
;; ============================================================================
STL_EVENT equ 8
STL_ARG   equ 16
STL_OBJ   equ 24
STL_TMP   equ 32            ; a temporary held across a call
STL_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL systrace_local, STL_FRAME
    mov [rbp - STL_EVENT], rdi
    mov [rbp - STL_ARG], rsi

    call systrace_active
    test eax, eax
    jz .stl_none

    mov rdi, [gs:ThreadState.eval_saved_r12]
    test rdi, rdi
    jz .stl_none
    ; frameobj_for, not frame_obj directly: a frame the tracer never asked
    ; about has no view, and no view means no f_trace, which means nothing to
    ; call -- but the check has to be on f_trace, not on the view.
    mov rax, [rdi + PyFrame.frame_obj]
    test rax, rax
    jz .stl_none
    cmp qword [rax + PyFrameObject.f_trace], 0
    je .stl_none
    INCREF rax
    mov [rbp - STL_OBJ], rax

    mov rdi, [rax + PyFrameObject.f_trace]
    mov rsi, rax
    mov rdx, [rbp - STL_EVENT]
    mov rcx, [rbp - STL_ARG]
    call systrace_invoke
    mov rsi, rax
    mov rdi, [rbp - STL_OBJ]
    call systrace_result
    mov [rbp - STL_TMP], rax
    mov rdi, [rbp - STL_OBJ]
    call obj_decref
    mov rax, [rbp - STL_TMP]
    leave
    ret
.stl_none:
    xor eax, eax
    leave
    ret
END_FUNC systrace_local

;; ============================================================================
;; systrace_return(rdi = the returned Value, or 0 when the frame is unwinding)
;;   -> nothing (any exception the tracer raised is left pending)
;;
;; CPython's PY_RETURN, PY_YIELD and PY_UNWIND all become 'return'; a yield is
;; a return here in the same sense, because a generator's resume is a fresh
;; eval_frame and so a fresh 'call'.  An unwinding frame reports None, as
;; CPython's does.
;; ============================================================================
STR_VAL equ 8
STR_FRAME equ 16            ; + 0 pushes = 16
global systrace_return
DEF_FUNC systrace_return, STR_FRAME
    test rdi, rdi
    jnz .str_have
    LOAD_NONE rdi
.str_have:
    mov [rbp - STR_VAL], rdi
    ; The position the frame reached, while its IP is still readable: after
    ; this the frame goes back on the pool and f_lineno can only be whatever
    ; was copied out.
    mov rax, [gs:ThreadState.eval_saved_r12]
    test rax, rax
    jz .str_go
    mov rax, [rax + PyFrame.frame_obj]
    test rax, rax
    jz .str_go
    mov rdi, rax
    call frameobj_refresh_pos
.str_go:
    lea rdi, [rel ev_return]
    mov rsi, [rbp - STR_VAL]
    call systrace_local
    lea rdi, [rel ev_return]
    mov rsi, [rbp - STR_VAL]
    call systrace_profile
    leave
    ret
END_FUNC systrace_return

;; ============================================================================
;; systrace_line(rdi = the current bytecode IP) -> eax = 0, or -1
;;
;; The line rule, and the only event that has to decide whether to fire.
;; ============================================================================
STLN_OBJ  equ 8
STLN_OFF  equ 16
STLN_FRAME equ 32           ; + 0 pushes = 32
global systrace_line
DEF_FUNC systrace_line, STLN_FRAME
    mov r10, [gs:ThreadState.eval_saved_r12]
    test r10, r10
    jz .sln_none
    mov rax, [r10 + PyFrame.frame_obj]
    test rax, rax
    jz .sln_none
    cmp qword [rax + PyFrameObject.f_trace], 0
    je .sln_none
    mov [rbp - STLN_OBJ], rax

    mov rsi, [r10 + PyFrame.code]
    test rsi, rsi
    jz .sln_none
    ; The IP arrives pointing PAST the instruction word DISPATCH just read,
    ; so back up two bytes to name the instruction about to run.
    sub rdi, 2
    lea rcx, [rsi + PyCodeObject.co_code]
    sub rdi, rcx
    js .sln_none
    shr rdi, 1                  ; code units
    mov [rbp - STLN_OFF], rdi

    ; RESUME never starts a line and never fires an 'opcode' event (matching
    ; CPython 3.12's INSTRUMENTED_RESUME).
    ; DISPATCH stores rbx BEFORE advancing it, so PyFrame.disp_ip points AT the
    ; instruction about to run and its first byte is the opcode.
    mov rcx, [gs:ThreadState.eval_saved_r12]   ; the running frame
    test rcx, rcx
    jz .sln_not_resume
    mov rcx, [rcx + PyFrame.disp_ip]
    test rcx, rcx
    jz .sln_not_resume
    cmp byte [rcx], OP_RESUME
    je .sln_none
.sln_not_resume:

    ; Synthetic / NO_LINE instructions (co_linetable code 15) never fire 'line'
    ; and must not overwrite ft_line, but DO advance ft_prev so a subsequent
    ; backward jump back to the same single-line loop body still triggers 'line'.
    mov rdi, rsi
    mov rsi, [rbp - STLN_OFF]
    extern code_addr2line_strict
    call code_addr2line_strict
    mov rcx, [rbp - STLN_OBJ]
    mov rdx, [rbp - STLN_OFF]
    cmp eax, -1
    jne .sln_real_line
    mov [rcx + PyFrameObject.ft_prev], rdx
    jmp .sln_maybe_opcode
.sln_real_line:
    movsxd rax, eax
    mov [rcx + PyFrameObject.f_lineno], rax
    cmp qword [rcx + PyFrameObject.f_trace_lines], 0
    je .sln_maybe_opcode
    mov r8, [rcx + PyFrameObject.ft_prev]
    mov [rcx + PyFrameObject.ft_prev], rdx
    cmp rdx, r8
    jae .sln_check_same_line
    ; Backward jump: fire 'line' even on the same line, EXCEPT for internal
    ; JUMP_BACKWARD_NO_INTERRUPT (await / yield-from SEND loop, matching
    ; CPython 3.12 where JUMP_BACKWARD_NO_INTERRUPT is not instrumented for JUMP).
    test r8, r8
    js .sln_set_fire
    mov r9, [rcx + PyFrameObject.f_code]
    test r9, r9
    jz .sln_set_fire
    mov r10d, [r9 + PyCodeObject.co_code_len]
    shr r10d, 1
    cmp r8, r10
    jae .sln_set_fire
    cmp byte [r9 + PyCodeObject.co_code + r8*2], OP_JUMP_BACKWARD_NO_INTERRUPT
    je .sln_check_same_line
    jmp .sln_set_fire
.sln_check_same_line:
    cmp rax, [rcx + PyFrameObject.ft_line]
    je .sln_maybe_opcode
.sln_set_fire:
    mov [rcx + PyFrameObject.ft_line], rax

.sln_fire:
    lea rdi, [rel ev_line]
    LOAD_NONE rsi
    call systrace_local
    test eax, eax
    js .sln_ret
    ; If the 'line' callback jumped f_lineno, do not fire 'opcode' for the old IP.
    cmp qword [gs:ThreadState.ts_jump_pending], 0
    jne .sln_none

.sln_maybe_opcode:
    ; 'line' always fires before 'opcode' (CPython 3.12); re-check f_trace and
    ; f_trace_opcodes because a 'line' callback (e.g. pdb `continue`) may have
    ; disabled tracing on this frame.
    mov rax, [rbp - STLN_OBJ]
    cmp qword [rax + PyFrameObject.f_trace], 0
    je .sln_none
    cmp qword [rax + PyFrameObject.f_trace_opcodes], 0
    je .sln_none
    cmp byte [rel opcode_trace_on], 0
    je .sln_none
    lea rdi, [rel ev_opcode]
    LOAD_NONE rsi
    call systrace_local
.sln_ret:
    leave
    ret

.sln_none:
    xor eax, eax
    leave
    ret
END_FUNC systrace_line

;; ============================================================================
;; systrace_exception() -> nothing (the in-flight exception is left as it was)
;;
;; The 'exception' event, from the unwinder.  arg is the (type, value,
;; traceback) triple CPython passes.
;;
;; The exception in flight is parked in a local for the duration: the callback
;; runs Python, and a raise from inside it would replace current_exception.
;; Restoring it afterwards is what keeps the unwind that is already under way
;; from being lost.
;; ============================================================================
STE_EXC   equ 8
STE_TUP   equ 16
STE_FRAME equ 32            ; + 0 pushes = 32
global systrace_exception
DEF_FUNC systrace_exception, STE_FRAME
    push rbx
    push r12                    ; two pushes: rsp keeps its alignment
    call systrace_active
    test eax, eax
    jz .ste_done

    mov rax, [gs:ThreadState.eval_saved_r12]
    test rax, rax
    jz .ste_done
    mov rax, [rax + PyFrame.frame_obj]
    test rax, rax
    jz .ste_done
    cmp qword [rax + PyFrameObject.f_trace], 0
    je .ste_done

    mov rbx, [gs:ThreadState.current_exception]
    test rbx, rbx
    jz .ste_done
    mov [rbp - STE_EXC], rbx
    INCREF rbx
    xor r12d, r12d

    mov edi, 3
    extern tuple_new
    call tuple_new
    test rax, rax
    jz .ste_release
    mov [rbp - STE_TUP], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rbx, [rbp - STE_EXC]
    mov rcx, [rbx + PyObject.ob_type]
    mov [rdx], rcx
    INCREF rcx
    mov [rdx + 8], rbx
    INCREF rbx
    mov rcx, [rbx + PyExceptionObject.exc_tb]
    test rcx, rcx
    jnz .ste_have_tb
    LOAD_NONE rcx
.ste_have_tb:
    mov [rdx + 16], rcx
    INCREF rcx

    lea rdi, [rel ev_exception]
    mov rsi, [rbp - STE_TUP]
    call systrace_local
    mov r12d, eax               ; -1 if callback raised, 0 otherwise

    mov rdi, [rbp - STE_TUP]
    call obj_decref

.ste_release:
    ; If the trace callback raised an exception, CPython lets the callback's
    ; exception replace the in-flight exception (with tracing already disabled
    ; by systrace_result).  Otherwise restore STE_EXC if it was cleared.
    test r12d, r12d
    js .ste_drop_saved
    mov rax, [rbp - STE_EXC]
    mov rdi, [gs:ThreadState.current_exception]
    cmp rdi, rax
    je .ste_drop
    mov [gs:ThreadState.current_exception], rax
    test rdi, rdi
    jz .ste_done
.ste_drop:
    call obj_decref
    jmp .ste_done
.ste_drop_saved:
    mov rdi, [rbp - STE_EXC]
    call obj_decref
.ste_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC systrace_exception

;; ============================================================================
;; systrace_stop_iteration(rdi = PyFrame*, esi = end_byte_off, rdx = iter_obj,
;;                         ecx = is_send)
;;   -> eax = 0 on normal return, -1 if trace callback raised an exception
;; Fails: -1
;;
;; Legacy sys.settrace delivers an 'exception' event carrying StopIteration
;; when FOR_ITER (with a non-None generator return value) or SEND exhausts a
;; generator, coroutine, coro_wrapper, or async_gen_asend.
;; ============================================================================
STSI_FRAME   equ 8
STSI_OFF     equ 16
STSI_RET     equ 24
STSI_SAVEDIP equ 32
STSI_EXC     equ 40
STSI_ISSEND  equ 48
STSI_FSIZE   equ 64             ; + 2 pushes = 80, 16-aligned
global systrace_stop_iteration
DEF_FUNC systrace_stop_iteration, STSI_FSIZE
    push rbx
    push r12
    mov r12, rdi
    mov [rbp - STSI_FRAME], rdi
    mov [rbp - STSI_OFF], rsi
    mov [rbp - STSI_ISSEND], rcx

    ; Fast gate: tracing must be active on this thread and frame.
    call systrace_active
    test eax, eax
    jz .stsi_ok
    mov rax, [r12 + PyFrame.frame_obj]
    test rax, rax
    jz .stsi_ok
    cmp qword [rax + PyFrameObject.f_trace], 0
    je .stsi_ok

    ; Only generator / coroutine / coro_wrapper / async_gen_asend produce
    ; implicit StopIteration without raising through eval_exception_unwind.
    V_TEST_PTR rdx, rax
    ja .stsi_ok
    mov rax, [rdx + PyObject.ob_type]
    extern gen_type, coro_type, coro_wrapper_type, async_gen_asend_type
    IS_TYPE rax, gen_type
    je .stsi_is_gen
    IS_TYPE rax, coro_type
    je .stsi_is_gen
    IS_TYPE rax, async_gen_asend_type
    je .stsi_is_gen
    IS_TYPE rax, coro_wrapper_type
    jne .stsi_ok
    mov rdx, [rdx + PyCoroWrapperObject.cw_coro]
    test rdx, rdx
    jz .stsi_ok

.stsi_is_gen:
    mov rax, [rdx + PyGenObject.gi_return_value]
    LOAD_NONE rcx
    cmp rax, rcx
    jne .stsi_ret_ready
    xor eax, eax                ; None -> StopIteration() with empty args
.stsi_ret_ready:
    ; FOR_ITER on a generator returning None does NOT fire an 'exception' event
    ; in CPython 3.12 (gen_iternext returns NULL without setting StopIteration).
    test rax, rax
    jnz .stsi_have_val
    cmp qword [rbp - STSI_ISSEND], 0
    je .stsi_ok
.stsi_have_val:
    mov [rbp - STSI_RET], rax

    ; Build StopIteration(gi_return_value) or StopIteration().
    extern exc_StopIteration_type
    lea rdi, [rel exc_StopIteration_type]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    lea rsi, [rbp - STSI_RET]
    xor edx, edx
    cmp qword [rbp - STSI_RET], 0
    je .stsi_ctor
    mov edx, 1
.stsi_ctor:
    call rax                    ; err: 0 -> propagate
    test rax, rax
    jz .stsi_fail
    mov rbx, rax
    mov [rbp - STSI_EXC], rbx

    ; Temporarily point disp_ip at END_FOR / END_SEND so frame.f_lineno and
    ; f_lasti match CPython inside the 'exception' trace callback.
    mov rax, [r12 + PyFrame.disp_ip]
    mov [rbp - STSI_SAVEDIP], rax
    mov rcx, [r12 + PyFrame.code]
    lea rcx, [rcx + PyCodeObject.co_code]
    add rcx, [rbp - STSI_OFF]
    mov [r12 + PyFrame.disp_ip], rcx

    ; Install temporary StopIteration, fire 'exception' trace event.
    mov [gs:ThreadState.current_exception], rbx
    INCREF rbx                  ; hold our own ref to compare after callback
    call systrace_exception

    ; Restore disp_ip.
    mov rax, [rbp - STSI_SAVEDIP]
    mov [r12 + PyFrame.disp_ip], rax

    ; If the trace callback returned normally, current_exception is still our
    ; StopIteration: clear it and return 0.  If the callback raised a new
    ; exception, leave the new exception pending and return -1.
    mov rax, [gs:ThreadState.current_exception]
    cmp rax, rbx
    jne .stsi_cb_raised
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rbx
    call obj_decref             ; drop current_exception's ref
    mov rdi, rbx
    call obj_decref             ; drop our saved ref
.stsi_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.stsi_cb_raised:
    mov rdi, rbx
    call obj_decref             ; drop our saved ref
.stsi_fail:
    mov eax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC systrace_stop_iteration

;; ============================================================================
;; systrace_install(rdi = ThreadState*, rsi = trace function or 0, OWNED)
;;   -> nothing
;;
;; Give one thread a trace function, or take its own away.  Any thread's
;; state, not only the caller's: sys._settraceallthreads walks the list, and
;; a thread that ends hands its function back through here.  GIL held.
;; ============================================================================
STI_OLD   equ 8                 ; the function being replaced
STI_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
global systrace_install
DEF_FUNC systrace_install, STI_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    RT_LOCK systrace_lock
    mov rax, [rbx + ThreadState.sys_tracefunc]
    mov [rbp - STI_OLD], rax
    mov [rbx + ThreadState.sys_tracefunc], r12
    test rax, rax
    jz .sti_no_old
    dec qword [rel systrace_threads]
.sti_no_old:
    test r12, r12
    jz .sti_counted
    inc qword [rel systrace_threads]
    ; 'opcode' events start with the first settrace() after some frame asked.
    mov al, [rel opcode_trace_asked]
    mov [rel opcode_trace_on], al
.sti_counted:
    mov edi, 1
    xor esi, esi
    cmp qword [rel systrace_threads], 0
    setne sil
    call eval_hooks_set_locked
    cmp qword [rbx + ThreadState.sys_tracefunc], 0
    jne .sti_any
    cmp qword [rbx + ThreadState.sys_profilefunc], 0
    jne .sti_any
    lock and qword [rbx + ThreadState.systrace_any], ~SYSTRACE_ANY_HOOK
    jmp .sti_stored
.sti_any:
    lock or qword [rbx + ThreadState.systrace_any], SYSTRACE_ANY_HOOK
.sti_stored:
    RT_UNLOCK systrace_lock
    ; The old function last: releasing it can run Python.
    mov rdi, [rbp - STI_OLD]
    test rdi, rdi
    jz .sti_done
    DECREF_V rdi, rcx           ; any Value: sys.settrace(5) is accepted
.sti_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC systrace_install

;; ============================================================================
;; sysprofile_install(rdi = ThreadState*, rsi = profile function or 0, OWNED)
;;   -> nothing
;;
;; The same for the profile function, which needs no dispatch table of its
;; own: it is called from eval_frame and eval_return.
;; ============================================================================
global sysprofile_install
DEF_FUNC sysprofile_install, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + ThreadState.sys_profilefunc]
    mov [rbx + ThreadState.sys_profilefunc], rsi
    test rsi, rsi
    jnz .spi_any
    cmp qword [rbx + ThreadState.sys_tracefunc], 0
    jne .spi_any
    lock and qword [rbx + ThreadState.systrace_any], ~SYSTRACE_ANY_HOOK
    jmp .spi_stored
.spi_any:
    lock or qword [rbx + ThreadState.systrace_any], SYSTRACE_ANY_HOOK
.spi_stored:
    test rdi, rdi
    jz .spi_done
    DECREF_V rdi, rcx           ; any Value: sys.settrace(5) is accepted
.spi_done:
    pop rbx
    leave
    ret
END_FUNC sysprofile_install

;; ============================================================================
;; systrace_hook_arg(rdi = args, rsi = nargs) -> rax = the function, with a
;;   new reference, or 0 for None; edx = 0 on success, -1 on TypeError.
;; Fails: edx != 0
;; ============================================================================
DEF_FUNC_LOCAL systrace_hook_arg
    cmp rsi, 1
    jne .sha_arity
    mov rax, [rdi]
    LOAD_NONE rcx
    cmp rax, rcx
    jne .sha_keep
    xor eax, eax
    xor edx, edx
    leave
    ret
.sha_keep:
    INCREF_V rax, rcx
    xor edx, edx
    leave
    ret
.sha_arity:
    extern exc_TypeError_type
    extern set_exception
    SET_EXC exc_TypeError_type, "takes exactly one argument"
    xor eax, eax
    mov edx, -1
    leave
    ret
END_FUNC systrace_hook_arg

;; ============================================================================
;; sys_settrace_func(rdi = args, rsi = nargs) -> rax = None as a Value
;;
;; sys.settrace(f) installs the calling thread's trace function and repoints
;; dispatch; sys.settrace(None) takes it down, and the dispatch table with it
;; once no thread is tracing.
;; Fails: 0
;; ============================================================================
SST_HOOK  equ 8
SST_FRAME equ 16
global sys_settrace_func
DEF_FUNC sys_settrace_func, SST_FRAME
    call systrace_hook_arg      ; err: checked via edx below
    test edx, edx
    jnz .sst_fail
    mov [rbp - SST_HOOK], rax
    extern audit_emit_cstr0
    CSTRING rdi, "sys.settrace"
    call audit_emit_cstr0       ; err: checked below before releasing hook arg
    test rax, rax
    js .sst_audit_fail
    mov rsi, [rbp - SST_HOOK]
    mov rdi, [gs:ThreadState.ts_self]
    call systrace_install
    ; The frame making this call is part-way through a line.  If it has a
    ; local trace function, its next 'line' event is the NEXT line; without
    ; this the dispatch hook, switched on just now, took the rest of this
    ; line for a new one.
    mov rax, [gs:ThreadState.eval_saved_r12]
    test rax, rax
    jz .sst_seeded
    mov rdi, [rax + PyFrame.frame_obj]
    test rdi, rdi
    jz .sst_seeded
    extern frameobj_seed_line
    call frameobj_seed_line
.sst_seeded:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.sst_audit_fail:
    mov rax, [rbp - SST_HOOK]
    test rax, rax
    jz .sst_fail
    DECREF_V rax, rcx
.sst_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_settrace_func

;; ============================================================================
;; sys_settraceallthreads_func(rdi = args, rsi = nargs) -> rax = None
;; sys_setprofileallthreads_func(rdi = args, rsi = nargs) -> rax = None
;;
;; sys._settraceallthreads and sys._setprofileallthreads: the same function
;; for every thread that exists now.  threading.settrace_all_threads adds the
;; threads still to come, through threading.settrace.
;; ============================================================================
%macro DEF_HOOK_ALL_THREADS 2   ; %1 = the builtin's name, %2 = the installer
global %1
DEF_FUNC %1, 8                  ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    call systrace_hook_arg      ; err: checked via edx below
    test edx, edx
    jnz %%fail
    mov r12, rax                ; one reference, handed to the last thread
    extern tstate_list_head
    mov rbx, [rel tstate_list_head]
%%loop:
    test rbx, rbx
    jz %%done
    mov r13, [rbx + ThreadState.ts_next]    ; before the installer runs Python
    mov rsi, r12
    test r12, r12
    jz %%install
    INCREF_V r12, rcx
%%install:
    mov rdi, rbx
    call %2
    mov rbx, r13
    jmp %%loop
%%done:
    test r12, r12
    jz %%none
    mov rdi, r12
    DECREF_V rdi, rcx           ; the reference systrace_hook_arg took
%%none:
    lea rax, [rel none_singleton]
    INCREF rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
%%fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC %1
%endmacro

DEF_HOOK_ALL_THREADS sys_settraceallthreads_func, systrace_install
DEF_HOOK_ALL_THREADS sys_setprofileallthreads_func, sysprofile_install

;; ============================================================================
;; sys_gettrace_func(rdi = args, rsi = nargs) -> rax = the trace function as a
;;   Value, or None when none is set
;; ============================================================================
global sys_gettrace_func
DEF_FUNC sys_gettrace_func
    mov rax, [gs:ThreadState.sys_tracefunc]
    test rax, rax
    jnz .sgt_have
    LOAD_NONE rax
.sgt_have:
    INCREF_V rax, rcx           ; any Value may have been installed
    leave
    ret
END_FUNC sys_gettrace_func

;; ============================================================================
;; sys_setprofile_func(rdi = args, rsi = nargs) -> rax = None as a Value
;; sys_getprofile_func(rdi = args, rsi = nargs) -> rax = the function, or None
;;
;; The profile hook sees 'call' and 'return' and not 'line', which is the
;; whole point of it: no per-instruction work at all.  It shares the trace
;; function's slot logic and its own global.
;; Fails: 0
;; ============================================================================
SSP_HOOK  equ 8
SSP_FRAME equ 16
global sys_setprofile_func
DEF_FUNC sys_setprofile_func, SSP_FRAME
    call systrace_hook_arg      ; err: checked via edx below
    test edx, edx
    jnz .ssp_fail
    mov [rbp - SSP_HOOK], rax
    CSTRING rdi, "sys.setprofile"
    call audit_emit_cstr0       ; err: checked below before releasing hook arg
    test rax, rax
    js .ssp_audit_fail
    mov rsi, [rbp - SSP_HOOK]
    mov rdi, [gs:ThreadState.ts_self]
    call sysprofile_install
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.ssp_audit_fail:
    mov rax, [rbp - SSP_HOOK]
    test rax, rax
    jz .ssp_fail
    DECREF_V rax, rcx
.ssp_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_setprofile_func

;; ============================================================================
;; sys_getprofile_func(rdi = args, rsi = nargs) -> rax = the profile function
;;   as a Value, or None when none is set
;; ============================================================================
global sys_getprofile_func
DEF_FUNC sys_getprofile_func
    mov rax, [gs:ThreadState.sys_profilefunc]
    test rax, rax
    jnz .sgp_have
    LOAD_NONE rax
.sgp_have:
    INCREF_V rax, rcx           ; any Value may have been installed
    leave
    ret
END_FUNC sys_getprofile_func

;; ============================================================================
;; sys_call_tracing_func(rdi = args, rsi = nargs) -> rax = whatever func
;;   returned, as a Value, or 0 with an exception pending
;;
;; Call func with tracing suppressed and then restored, so a debugger can run
;; a command inside its own trace function without tracing itself.  Four
;; instructions around the call, as CPython's _PyEval_CallTracing is.
;; ============================================================================
SCT_SAVED equ 8
SCT_ARG2  equ 16            ; the second argument, for the refusal below
SCT_FRAME equ 32            ; + 0 pushes = 32
global sys_call_tracing_func
DEF_FUNC sys_call_tracing_func, SCT_FRAME
    cmp rsi, 2
    jne .sct_arity
    mov rdx, [rdi + ARG1]              ; the args tuple
    mov rdi, [rdi]                  ; the callable
    ; It is a VALUE, and an int is an immediate: `sys.call_tracing(type, 2)`
    ; -- which is the whole of CPython's own test for this function -- read
    ; ob_type off the number 2.
    mov [rbp - SCT_ARG2], rdx
    V_TEST_PTR rdx, rax
    ja .sct_not_tuple
    mov rcx, [rdx + PyObject.ob_type]
    extern tuple_type
    IS_TYPE rcx, tuple_type
    jne .sct_not_tuple

    mov rax, [gs:ThreadState.tracing_depth]
    mov [rbp - SCT_SAVED], rax
    mov qword [gs:ThreadState.tracing_depth], 0
    mov rsi, [rdx + PyTupleObject.ob_item]
    mov rdx, [rdx + PyTupleObject.ob_size]
    call obj_call_n             ; err: 0 goes to the caller as it stands
    push rax
    mov rcx, [rbp - SCT_SAVED]
    mov [gs:ThreadState.tracing_depth], rcx
    pop rax
    leave
    ret
.sct_arity:
    ; CPython says how many it got, and the two refusals are different
    ; sentences: the count is an arity error, the type is an argument error.
    extern set_type_error_counted
    CSTRING rdi, "call_tracing expected 2 arguments, got "
    xor edx, edx
    call set_type_error_counted ; rax = 0
    leave
    ret

.sct_not_tuple:
    mov rsi, [rbp - SCT_ARG2]
    CSTRING rdi, `call_tracing() argument 2 must be tuple, not \x02`
    extern set_type_error_with_name
    call set_type_error_with_name   ; rax = 0
    leave
    ret
END_FUNC sys_call_tracing_func

;; ============================================================================
;; systrace_locals_to_fast(rdi = PyFrameObject *fobj) -> eax = 1 ok, 0 raised
;;
;; Syncs modifications/deletions made to frame.f_locals during a trace callback
;; back into the live fast-locals array.  Deleting a bound plain fast local
;; assigns None and emits RuntimeWarning("assigning None to unbound local '<n>'").
;; ============================================================================
SLF_FRAMEP equ 32
SLF_DICT   equ 40
SLF_NAMES  equ 48
SLF_KINDS  equ 56
SLF_N      equ 64
SLF_I      equ 72
SLF_KEY    equ 80
SLF_BUF    equ 216                      ; 128-byte warning message buffer
SLF_FRAME  equ 216                      ; + 3 pushes = 240, 16-aligned
DEF_FUNC_LOCAL systrace_locals_to_fast, SLF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rbx + PyFrameObject.f_frame]
    test r12, r12
    jz .slf_ok
    cmp qword [r12 + PyFrame.locals], 0
    jne .slf_ok
    mov r13, [rbx + PyFrameObject.f_locals]
    test r13, r13
    jz .slf_ok
    cmp r13, [rbx + PyFrameObject.f_globals]
    je .slf_ok
    mov [rbp - SLF_FRAMEP], r12
    mov [rbp - SLF_DICT], r13

    mov rax, [r12 + PyFrame.code]
    test rax, rax
    jz .slf_ok
    mov rcx, [rax + PyCodeObject.co_localsplusnames]
    test rcx, rcx
    jz .slf_ok
    mov [rbp - SLF_NAMES], rcx
    mov rdx, [rax + PyCodeObject.co_localspluskinds]
    test rdx, rdx
    jz .slf_ok
    mov [rbp - SLF_KINDS], rdx

    mov eax, [r12 + PyFrame.nlocalsplus]
    cmp rax, [rcx + PyTupleObject.ob_size]
    jbe .slf_n1
    mov rax, [rcx + PyTupleObject.ob_size]
.slf_n1:
    cmp rax, [rdx + PyBytesObject.ob_size]
    jbe .slf_n2
    mov rax, [rdx + PyBytesObject.ob_size]
.slf_n2:
    mov [rbp - SLF_N], rax
    mov qword [rbp - SLF_I], 0

.slf_loop:
    mov rax, [rbp - SLF_I]
    cmp rax, [rbp - SLF_N]
    jae .slf_ok
    mov rdx, [rbp - SLF_KINDS]
    movzx ecx, byte [rdx + PyBytesObject.data + rax]
    and ecx, CO_FAST_LOCAL | CO_FAST_CELL
    cmp ecx, CO_FAST_LOCAL
    jne .slf_next

    mov rcx, [rbp - SLF_NAMES]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rsi, [rcx + rax*8]
    test rsi, rsi
    jz .slf_next
    mov [rbp - SLF_KEY], rsi

    mov rdi, [rbp - SLF_DICT]
    extern dict_get
    call dict_get                       ; err: checked via current_exception below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .slf_fail
    test rax, rax
    jz .slf_missing

    ; Present in f_locals: update localsplus[i] if changed.
    mov rcx, [rbp - SLF_I]
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]
    cmp rax, rdi
    je .slf_next
    INCREF_V rax, rdx
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    XDECREF_V rdi, rdx
    jmp .slf_next

.slf_missing:
    ; Absent from f_locals: if it was bound, it was deleted -> assign None + warn.
    mov rcx, [rbp - SLF_I]
    mov rdi, [r12 + PyFrame.localsplus + rcx*8]
    test rdi, rdi
    jz .slf_next
    LOAD_NONE rax
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    XDECREF_V rdi, rdx

    ; Format "assigning None to unbound local '<name>'"
    lea rdi, [rbp - SLF_BUF]
    CSTRING rsi, "assigning None to unbound local '"
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - SLF_KEY]
    mov rcx, [rsi + PyStrObject.ob_size]
    cmp rcx, 80
    jbe .slf_cp_name
    mov ecx, 80
.slf_cp_name:
    lea rsi, [rsi + PyStrObject.data]
.slf_cp_loop:
    test rcx, rcx
    jz .slf_cp_done
    mov dl, [rsi]
    mov [rdi], dl
    inc rsi
    inc rdi
    dec rcx
    jmp .slf_cp_loop
.slf_cp_done:
    mov byte [rdi], "'"
    mov byte [rdi + 1], 0
    lea rdi, [rbp - SLF_BUF]
    extern runtime_warn
    call runtime_warn                   ; err: 0 aborts loop and returns 0
    test eax, eax
    jz .slf_fail

.slf_next:
    inc qword [rbp - SLF_I]
    jmp .slf_loop

.slf_ok:
    mov eax, 1
    jmp .slf_ret
.slf_fail:
    xor eax, eax
.slf_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC systrace_locals_to_fast
