; systrace.asm - sys.settrace and sys.setprofile, and the events they see.
;
; CPython 3.12 builds these on top of PEP 669's sys.monitoring; this builds
; them directly.  Monitoring would need a writable, versioned co_code and a
; second set of INSTRUMENTED_* opcodes to swap into it, and co_code here is
; inline object payload that arrives from marshal.  CPython layered them this
; way through 3.11 and inverted it only to serve monitoring, which nothing
; here asks for.
;
; WHAT IT COSTS WHEN IT IS OFF: nothing.  DISPATCH already jumps through
; opcode_dispatch_table -- a pointer, not the table -- because `-t` needed
; somewhere to interpose, and 222 expansions of the macro already pay for the
; load.  Turning tracing on stores opcode_trace_table there; turning it off
; stores opcode_table back.  A `cmp [rel tracing]` inside DISPATCH would have
; been strictly worse: a second conditional branch at each of those 222 sites,
; against a design that deliberately spends one BTB entry per site on the
; indirect jump so each predicts its own successor.
;
; THE EVENTS, and where each is raised from:
;
;   'call'      eval_frame, once the frame's globals and eval_base_rsp are in
;               place so a raise from the tracer unwinds through it
;   'line'      the dispatch thunk, when the line changes or a jump goes
;               backwards
;   'opcode'    the same thunk, when the frame asked for f_trace_opcodes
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

ASM_INIT

extern obj_call_n
extern builtin_func_type
extern method_type
extern obj_decref
extern none_singleton
extern bool_true
extern bool_false
extern frameobj_for
extern frameobj_refresh_pos
extern code_addr2line
extern opcode_dispatch_table
extern opcode_dispatch_table_s1
extern opcode_trace_table
extern opcode_trace_table_s1
extern opcode_table
extern opcode_table_s1

; Per thread, as CPython's are, so in ThreadState (src/include/threadstate.inc):
;   sys_tracefunc, sys_profilefunc  the trace and profile functions, as
;                                   Values, or 0 for "not set"
;   tracing_depth                   non-zero while a callback is running:
;                                   nothing inside one is traced
;   systrace_any                    non-zero when either hook is installed.
;                                   eval_frame and eval_return test this one
;                                   word rather than two, so the cost of
;                                   tracing being off is a single
;                                   predictable, never-taken branch
;
; eval_hook_mask and the dispatch table it selects stay global: DISPATCH reads
; one table for every thread.

extern eval_hook_mask

section .data
align 64
systrace_lock:   dd 0
align 8

; Number of threads with an active trace function.  Because the dispatch
; table is process-wide, bit 1 of eval_hook_mask stays set while any thread
; is tracing (one thread's settrace(None) must not disable tracing for others).
systrace_threads: dq 0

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
;;   -> nothing (opcode_dispatch_table repointed to match)
;;
;; The dispatch table is shared by `-t` and by sys.settrace, so it is the OR
;; of the two that decides which table DISPATCH jumps through.
;; ============================================================================
global eval_hooks_set
DEF_FUNC eval_hooks_set
    RT_LOCK systrace_lock
    call eval_hooks_set_locked
    RT_UNLOCK systrace_lock
    leave
    ret
END_FUNC eval_hooks_set

;; eval_hooks_set_locked(edi = bit, esi = 1/0) -> nothing (caller holds systrace_lock)
DEF_FUNC_LOCAL eval_hooks_set_locked
    mov ecx, edi
    mov eax, 1
    shl rax, cl
    test esi, esi
    jz .ehs_clear
    or [rel eval_hook_mask], rax
    jmp .ehs_apply
.ehs_clear:
    not rax
    and [rel eval_hook_mask], rax
.ehs_apply:
    lea rax, [rel opcode_table]
    lea rdx, [rel opcode_table_s1]
    cmp qword [rel eval_hook_mask], 0
    je .ehs_store
    lea rax, [rel opcode_trace_table]
    lea rdx, [rel opcode_trace_table_s1]
.ehs_store:
    mov [rel opcode_dispatch_table], rax
    mov [rel opcode_dispatch_table_s1], rdx
    leave
    ret
END_FUNC eval_hooks_set_locked

;; ============================================================================
;; systrace_after_fork_child() -> nothing
;;
;; Only the forking thread survives in the child; reset systrace_threads to
;; match its own tracing state so vanished threads do not keep tracing enabled.
;; ============================================================================
global systrace_after_fork_child
DEF_FUNC systrace_after_fork_child
    mov dword [rel systrace_lock], 0
    xor eax, eax
    cmp qword [gs:ThreadState.systrace_any], 0
    setne al
    mov [rel systrace_threads], rax
    mov edi, 1
    mov esi, eax
    call eval_hooks_set
    leave
    ret
END_FUNC systrace_after_fork_child

;; ============================================================================
;; systrace_recount() -> nothing (systrace_any updated)
;; ============================================================================
DEF_FUNC_BARE systrace_recount
    xor eax, eax
    cmp qword [gs:ThreadState.sys_tracefunc], 0
    jne .src_on
    cmp qword [gs:ThreadState.sys_profilefunc], 0
    je .src_store
.src_on:
    mov eax, 1
.src_store:
    mov [gs:ThreadState.systrace_any], rax
    ret
END_FUNC systrace_recount

;; ============================================================================
;; systrace_active() -> eax = 1 when a callback may be made right now
;;
;; A trace function is set, and we are not already inside one.  Everything
;; below opens with this, because the answer is the same for all five events.
;; ============================================================================
DEF_FUNC_BARE systrace_active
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
    lea r8, [rel ev_call]
    cmp rdx, r8
    je .si_ev_call
    lea r8, [rel ev_line]
    cmp rdx, r8
    je .si_ev_line
    lea r8, [rel ev_return]
    cmp rdx, r8
    je .si_ev_ret
    lea r8, [rel ev_exception]
    cmp rdx, r8
    je .si_ev_exc
    lea r8, [rel ev_opcode]
    cmp rdx, r8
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
    push rax
    sub rsp, 8
    mov rdi, [rbp - SI_ARGS]
    call systrace_locals_to_fast
    test eax, eax
    jnz .si_sync_ok
    ; Warning escalated to error (e.g. -Werror): drop callback result.
    pop rcx
    pop rdi
    XDECREF_V rdi, rdx
    xor eax, eax
    jmp .si_no_sync
.si_sync_ok:
    add rsp, 8
    pop rax
.si_no_sync:
    dec qword [gs:ThreadState.tracing_depth]
    mov rcx, [rbp - SI_PREV_FLOC]
    mov [gs:ThreadState.ts_trace_flocals], rcx
    mov rcx, [rbp - SI_PREV_FR]
    mov [gs:ThreadState.ts_trace_frame], rcx
    mov rcx, [rbp - SI_PREV_EV]
    mov [gs:ThreadState.ts_trace_event], rcx

    push rax
    sub rsp, 8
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
    add rsp, 8
    mov rdi, [rbp - SI_ARGS + 8]
    call obj_decref
    mov rdi, [rbp - SI_ARGS]
    call obj_decref
    mov rax, [rbp - SI_KW_NAMES]
    mov [gs:ThreadState.kw_names_pending], rax
    pop rax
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

    lea rcx, [rel none_singleton]
    cmp rsi, rcx
    je .sr_drop_result

    mov rdi, [rbx + PyFrameObject.f_trace]
    mov [rbx + PyFrameObject.f_trace], rsi
    test rdi, rdi
    jz .sr_ok
    call obj_decref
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
    call obj_decref
.sr_off:
    mov rdi, [gs:ThreadState.sys_tracefunc]
    mov qword [gs:ThreadState.sys_tracefunc], 0
    test rdi, rdi
    jz .sr_off_done
    call obj_decref
.sr_off_done:
    mov edi, 1
    xor esi, esi
    call eval_hooks_set
    call systrace_recount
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
global systrace_profile
DEF_FUNC systrace_profile, 48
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
    call obj_decref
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
    call obj_decref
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
;; systrace_c_callable(rdi = the callable Value) -> rax = the builtin, or 0
;;
;; The profile hook's c_* events are for C functions only, and the argument
;; they carry is the function itself.  A builtin bound to an instance is an
;; ordinary method object here where CPython has a second builtin type, so
;; both shapes have to be unwrapped -- see DIVERGENCES.md.
;; ============================================================================
global systrace_c_callable
DEF_FUNC_BARE systrace_c_callable
    xor eax, eax
    cmp qword [gs:ThreadState.sys_profilefunc], 0
    je .scc_no
    cmp qword [gs:ThreadState.tracing_depth], 0
    jne .scc_no
    V_TEST_PTR rdi, rcx
    ja .scc_no
    mov rcx, [rdi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jnz .scc_yes
    lea rdx, [rel method_type]
    cmp rcx, rdx
    jne .scc_no
    mov rdi, [rdi + PyMethodObject.im_func]
    test rdi, rdi
    jz .scc_no
    V_TEST_PTR rdi, rcx
    ja .scc_no
    mov rcx, [rdi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jz .scc_no
.scc_yes:
    mov rax, rdi
.scc_no:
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
STC_FRAME equ 24            ; + 0 pushes = 24; padded to 32 below
global systrace_call
DEF_FUNC systrace_call, 32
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
    lea rsi, [rel none_singleton]
    call systrace_profile
    test eax, eax
    js .stc_out

    call systrace_active
    test eax, eax
    jz .stc_none

    mov rdi, [gs:ThreadState.eval_saved_r12]
    test rdi, rdi
    jz .stc_none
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
    lea rcx, [rel none_singleton]   ; the arg is borrowed; invoke never drops it
    call systrace_invoke
    mov rsi, rax
    mov rdi, [rbp - STC_OBJ]
    call systrace_result
    push rax
    mov rdi, [rbp - STC_OBJ]
    call obj_decref
    pop rax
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
STL_FRAME equ 40            ; + 0 pushes = 40; padded to 48 below
global systrace_local
DEF_FUNC systrace_local, 48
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
    push rax
    mov rdi, [rbp - STL_OBJ]
    call obj_decref
    pop rax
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
    lea rdi, [rel none_singleton]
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

    cmp qword [rax + PyFrameObject.f_trace_opcodes], 0
    jne .sln_fire_opcode
.sln_after_opcode:

    ; RESUME never starts a line.  Skipping it without recording its line is
    ; what makes a module's first statement report -- CPython gives a module's
    ; RESUME line 0 and this compiler gives it line 1, so recording it would
    ; swallow line 1 exactly where trace.py counts it.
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
    jmp .sln_none
.sln_real_line:
    movsxd rax, eax
    ; Keep f_lineno tracking the last executed real line even when f_trace_lines
    ; is False, so a subsequent return on a NO_LINE implicit RETURN_CONST still
    ; reports the line of the last executed statement.
    mov [rcx + PyFrameObject.f_lineno], rax
    cmp qword [rcx + PyFrameObject.f_trace_lines], 0
    je .sln_none
    cmp rdx, [rcx + PyFrameObject.ft_prev]
    mov [rcx + PyFrameObject.ft_prev], rdx
    jb .sln_set_fire            ; backward jump to a real line always fires

    cmp rax, [rcx + PyFrameObject.ft_line]
    je .sln_none
.sln_set_fire:
    mov [rcx + PyFrameObject.ft_line], rax

.sln_fire:
    lea rdi, [rel ev_line]
    lea rsi, [rel none_singleton]
    call systrace_local
    leave
    ret

.sln_fire_opcode:
    ; f_trace_opcodes is nearly free here: the thunk already runs at every
    ; instruction, so this is one more test rather than a second mechanism.
    push rsi
    lea rdi, [rel ev_opcode]
    lea rsi, [rel none_singleton]
    call systrace_local
    pop rsi
    mov rax, [rbp - STLN_OBJ]
    jmp .sln_after_opcode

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
    lea rcx, [rel none_singleton]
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
    lea rcx, [rel gen_type]
    cmp rax, rcx
    je .stsi_is_gen
    lea rcx, [rel coro_type]
    cmp rax, rcx
    je .stsi_is_gen
    lea rcx, [rel async_gen_asend_type]
    cmp rax, rcx
    je .stsi_is_gen
    lea rcx, [rel coro_wrapper_type]
    cmp rax, rcx
    jne .stsi_ok
    mov rdx, [rdx + PyCoroWrapperObject.cw_coro]
    test rdx, rdx
    jz .stsi_ok

.stsi_is_gen:
    mov rax, [rdx + PyGenObject.gi_return_value]
    lea rcx, [rel none_singleton]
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
.sti_counted:
    mov edi, 1
    xor esi, esi
    cmp qword [rel systrace_threads], 0
    setne sil
    call eval_hooks_set_locked
    xor eax, eax
    cmp qword [rbx + ThreadState.sys_tracefunc], 0
    jne .sti_any
    cmp qword [rbx + ThreadState.sys_profilefunc], 0
    je .sti_store
.sti_any:
    mov eax, 1
.sti_store:
    mov [rbx + ThreadState.systrace_any], rax
    RT_UNLOCK systrace_lock
    ; The old function last: releasing it can run Python.
    mov rdi, [rbp - STI_OLD]
    test rdi, rdi
    jz .sti_done
    call obj_decref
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
    xor eax, eax
    test rsi, rsi
    jnz .spi_any
    cmp qword [rbx + ThreadState.sys_tracefunc], 0
    je .spi_store
.spi_any:
    mov eax, 1
.spi_store:
    mov [rbx + ThreadState.systrace_any], rax
    test rdi, rdi
    jz .spi_done
    call obj_decref
.spi_done:
    pop rbx
    leave
    ret
END_FUNC sysprofile_install

;; ============================================================================
;; systrace_hook_arg(rdi = args, rsi = nargs) -> rax = the function, with a
;;   new reference, or 0 for None and for no argument
;; ============================================================================
DEF_FUNC_BARE systrace_hook_arg
    xor eax, eax
    test rsi, rsi
    jz .sha_done
    mov rax, [rdi]
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    jne .sha_keep
    xor eax, eax
    ret
.sha_keep:
    INCREF_V rax, rcx
.sha_done:
    ret
END_FUNC systrace_hook_arg

;; ============================================================================
;; sys_settrace_func(rdi = args, rsi = nargs) -> rax = None as a Value
;;
;; sys.settrace(f) installs the calling thread's trace function and repoints
;; dispatch; sys.settrace(None) takes it down, and the dispatch table with it
;; once no thread is tracing.
;; ============================================================================
global sys_settrace_func
DEF_FUNC sys_settrace_func
    call systrace_hook_arg
    mov rsi, rax
    mov rdi, [gs:ThreadState.ts_self]
    call systrace_install
    lea rax, [rel none_singleton]
    INCREF rax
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
    call systrace_hook_arg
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
    INCREF r12
%%install:
    mov rdi, rbx
    call %2
    mov rbx, r13
    jmp %%loop
%%done:
    test r12, r12
    jz %%none
    mov rdi, r12
    call obj_decref             ; the reference systrace_hook_arg took
%%none:
    lea rax, [rel none_singleton]
    INCREF rax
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
    lea rax, [rel none_singleton]
.sgt_have:
    INCREF rax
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
;; ============================================================================
global sys_setprofile_func
DEF_FUNC sys_setprofile_func
    call systrace_hook_arg
    mov rsi, rax
    mov rdi, [gs:ThreadState.ts_self]
    call sysprofile_install
    lea rax, [rel none_singleton]
    INCREF rax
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
    lea rax, [rel none_singleton]
.sgp_have:
    INCREF rax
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
    mov rdx, [rdi + 8]              ; the args tuple
    mov rdi, [rdi]                  ; the callable
    ; It is a VALUE, and an int is an immediate: `sys.call_tracing(type, 2)`
    ; -- which is the whole of CPython's own test for this function -- read
    ; ob_type off the number 2.
    mov [rbp - SCT_ARG2], rdx
    V_TEST_PTR rdx, rax
    ja .sct_not_tuple
    test rdx, rdx
    jz .sct_not_tuple
    mov rcx, [rdx + PyObject.ob_type]
    extern tuple_type
    lea rax, [rel tuple_type]
    cmp rcx, rax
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
;; systrace_set_lineno(rdi = PyFrameObject*, rsi = new_lineno Value or 0)
;;   -> eax = 0 on success, -1 with exception pending
;;
;; Implements frame.f_lineno = new_lineno (used by pdb's `jump` and
;; test_sys_settrace.JumpTestCase).
;; Fails: -1
;; ============================================================================
SSL_FOBJ   equ 8
SSL_VAL    equ 16               ; saved new_lineno Value
SSL_FRAME  equ 24               ; live PyFrame*
SSL_CODE   equ 32               ; PyCodeObject*
SSL_NEWLN  equ 40               ; requested int64 line number
SSL_SRC    equ 48               ; current offset in code units
SSL_TGT    equ 56               ; target offset in code units (-1 if not found)
SSL_MINLN  equ 64               ; minimum real line in code
SSL_NUNITS equ 72               ; total code units (co_code_len >> 1)
SSL_TGT_DP equ 80               ; computed target stack depth
SSL_SRC_DP equ 88               ; computed source block depth (for/with/except)
SSL_EXCNT  equ 96               ; count of exited except blocks
SSL_EXDEP  equ 160              ; up to 8 exited except handler depths (64B)
SSL_SRCH_N equ 168              ; unique active lasti==1 handler count at src
SSL_TGTH_N equ 176              ; unique active lasti==1 handler count at tgt
SSL_SRCH   equ 304              ; up to 16 active (target<<32)|depth keys at src (128B)
SSL_TGTH   equ 432              ; up to 16 active (target<<32)|depth keys at tgt (128B)
SSL_ERRBUF equ 560              ; 128B formatted ValueError buffer
SSL_FSIZE  equ 560              ; + 4 pushes = 592, 16-aligned

global systrace_set_lineno
DEF_FUNC systrace_set_lineno, SSL_FSIZE
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SSL_FOBJ], rdi
    mov [rbp - SSL_VAL], rsi
    test rsi, rsi
    jz .ssl_del_err

    ; 1. Value must be an integer (int / bool / int subclass).
    mov rdi, rsi
    extern int_is_integer
    call int_is_integer
    test eax, eax
    jz .ssl_not_int
    mov rdi, [rbp - SSL_VAL]
    extern int_to_i64
    call int_to_i64             ; err: check pending below
    cmp qword [gs:ThreadState.current_exception], 0
    jne .ssl_fail
    mov [rbp - SSL_NEWLN], rax

    ; 2. Must be inside a trace callback on the currently executing frame.
    cmp qword [gs:ThreadState.tracing_depth], 0
    je .ssl_only_in_trace
    mov rbx, [rbp - SSL_FOBJ]
    mov r12, [rbx + PyFrameObject.f_frame]
    test r12, r12
    jz .ssl_only_in_trace
    cmp r12, [gs:ThreadState.ts_trace_frame]
    jne .ssl_only_in_trace
    mov [rbp - SSL_FRAME], r12

    ; Check active trace event: 'call' -> specific message; only 'line' allowed
    ; (CPython 3.12 forbids jumping from 'opcode' where expression temporaries
    ; may be live on the value stack).
    mov rax, [gs:ThreadState.ts_trace_event]
    cmp rax, 1
    je .ssl_from_call
    cmp rax, 2
    jne .ssl_only_line
.ssl_event_ok:

    ; 3. Locate target offset for SSL_NEWLN by scanning code units via co_linetable.
    mov r13, [r12 + PyFrame.code]
    test r13, r13
    jz .ssl_only_in_trace
    mov [rbp - SSL_CODE], r13

    mov rax, [rbp - SSL_NEWLN]
    movsxd rcx, dword [r13 + PyCodeObject.co_firstlineno]
    cmp rax, rcx
    jl .ssl_before

    mov eax, [r13 + PyCodeObject.co_code_len]
    shr eax, 1
    mov [rbp - SSL_NUNITS], rax

    ; Current offset in code units
    mov rax, [r12 + PyFrame.disp_ip]
    lea rcx, [r13 + PyCodeObject.co_code]
    sub rax, rcx
    shr rax, 1
    mov [rbp - SSL_SRC], rax

    ; Find target offset and min_line in a single O(L) pass over co_linetable.
    mov rdi, r13
    mov rsi, [rbp - SSL_NEWLN]
    extern code_find_line_offset
    call code_find_line_offset
    mov [rbp - SSL_TGT], rax
    mov [rbp - SSL_MINLN], rdx
    cmp rax, -1
    jne .ssl_have_tgt
    mov rax, [rbp - SSL_NEWLN]
    cmp rax, [rbp - SSL_MINLN]
    jl .ssl_before
    jmp .ssl_after

.ssl_have_tgt:
    ; 4. Scan co_exceptiontable for except/finally/with block nesting.
    ; Collect active lasti==1 handlers by unique (target << 32) | depth key for
    ; src and tgt so a nested try that splits an enclosing except block into
    ; multiple ranges still recognizes src and tgt as being in the SAME handler.
    mov qword [rbp - SSL_TGT_DP], 0
    mov qword [rbp - SSL_SRC_DP], 0
    mov qword [rbp - SSL_EXCNT], 0
    mov qword [rbp - SSL_SRCH_N], 0
    mov qword [rbp - SSL_TGTH_N], 0

    mov rax, [r13 + PyCodeObject.co_exceptiontable]
    test rax, rax
    jz .ssl_scan_for
    mov r14, [rax + PyBytesObject.ob_size]
    test r14, r14
    jz .ssl_scan_for
    lea rbx, [rax + PyBytesObject.data]     ; cursor
    add r14, rbx                            ; end

.ssl_et_loop:
    cmp rbx, r14
    jae .ssl_et_finish
    ; Decode 4 varints: start, length, target, depth_lasti
    call .ssl_et_varint
    mov r8d, eax                            ; start
    call .ssl_et_varint
    add eax, r8d
    mov r9d, eax                            ; end = start + length
    call .ssl_et_varint
    mov r10d, eax                           ; handler target
    call .ssl_et_varint
    mov r11d, eax                           ; depth_lasti (depth = >>1, lasti = &1)

    ; Check src_in = (src >= start && src < end), tgt_in = (tgt >= start && tgt < end)
    xor ecx, ecx
    mov rax, [rbp - SSL_SRC]
    cmp rax, r8
    jb .ssl_et_chk_tgt
    cmp rax, r9
    jae .ssl_et_chk_tgt
    or ecx, 1                               ; bit 0 = src_in
.ssl_et_chk_tgt:
    mov rax, [rbp - SSL_TGT]
    cmp rax, r8
    jb .ssl_et_eval
    cmp rax, r9
    jae .ssl_et_eval
    or ecx, 2                               ; bit 1 = tgt_in
.ssl_et_eval:
    test ecx, ecx
    jz .ssl_et_loop
    ; Classify this entry:
    ; - lasti == 1 -> except/finally handler body (PUSH_EXC_INFO active)
    test r11d, 1
    jz .ssl_et_try_or_with
    ; Build unique handler key: (target << 32) | (depth_lasti >> 1)
    mov rax, r10
    shl rax, 32
    mov edx, r11d
    shr edx, 1
    or rax, rdx                             ; rax = handler key
    test ecx, 1
    jz .ssl_et_rec_tgt
    ; Insert rax into SSL_SRCH if not already present (max 16)
    mov r8, [rbp - SSL_SRCH_N]
    lea rsi, [rbp - SSL_SRCH]
    xor edx, edx
.ssl_srch_dup:
    cmp rdx, r8
    jae .ssl_srch_add
    cmp [rsi + rdx*8], rax
    je .ssl_et_rec_tgt
    inc rdx
    jmp .ssl_srch_dup
.ssl_srch_add:
    cmp r8, 16
    jae .ssl_et_rec_tgt
    mov [rsi + r8*8], rax
    inc qword [rbp - SSL_SRCH_N]
.ssl_et_rec_tgt:
    test ecx, 2
    jz .ssl_et_loop
    ; Insert rax into SSL_TGTH if not already present (max 16)
    mov r8, [rbp - SSL_TGTH_N]
    lea rsi, [rbp - SSL_TGTH]
    xor edx, edx
.ssl_tgth_dup:
    cmp rdx, r8
    jae .ssl_tgth_add
    cmp [rsi + rdx*8], rax
    je .ssl_et_loop
    inc rdx
    jmp .ssl_tgth_dup
.ssl_tgth_add:
    cmp r8, 16
    jae .ssl_et_loop
    mov [rsi + r8*8], rax
    inc qword [rbp - SSL_TGTH_N]
    jmp .ssl_et_loop

.ssl_et_try_or_with:
    ; Check if this protected region is a `with` / `async with` block
    ; (preceded by BEFORE_WITH or BEFORE_ASYNC_WITH).
    test r8d, r8d
    jz .ssl_et_loop
    lea rsi, [r13 + PyCodeObject.co_code]
    movzx eax, byte [rsi + r8*2 - 2]
    cmp al, OP_BEFORE_WITH
    je .ssl_et_is_with
    cmp al, OP_BEFORE_ASYNC_WITH
    je .ssl_et_is_with
    ; Check 2 units back in case of POP_TOP / STORE_FAST right after BEFORE_WITH
    cmp r8d, 2
    jb .ssl_et_loop
    movzx eax, byte [rsi + r8*2 - 4]
    cmp al, OP_BEFORE_WITH
    je .ssl_et_is_with
    cmp al, OP_BEFORE_ASYNC_WITH
    jne .ssl_et_loop
.ssl_et_is_with:
    ; Jumping into a with block is illegal (misses __enter__ / __exit__ push).
    cmp ecx, 2
    je .ssl_into_block
    test ecx, 2
    jz .ssl_et_w_src
    inc qword [rbp - SSL_TGT_DP]
.ssl_et_w_src:
    test ecx, 1
    jz .ssl_et_loop
    inc qword [rbp - SSL_SRC_DP]
    jmp .ssl_et_loop

.ssl_et_finish:
    ; Reconcile unique active lasti==1 handler sets between src and tgt:
    ; 1. Every handler active at tgt MUST already be active at src (cannot jump
    ;    into a different/nested except block).
    mov rax, [rbp - SSL_TGTH_N]
    add [rbp - SSL_TGT_DP], rax
    mov rax, [rbp - SSL_SRCH_N]
    add [rbp - SSL_SRC_DP], rax
    xor ecx, ecx
.ssl_chk_tgt_h:
    cmp rcx, [rbp - SSL_TGTH_N]
    jae .ssl_chk_src_h
    lea rsi, [rbp - SSL_TGTH]
    mov rax, [rsi + rcx*8]                  ; tgt handler key
    lea rdi, [rbp - SSL_SRCH]
    xor edx, edx
.ssl_find_in_src:
    cmp rdx, [rbp - SSL_SRCH_N]
    jae .ssl_into_except                    ; tgt in an except handler src is NOT in
    cmp [rdi + rdx*8], rax
    je .ssl_tgt_h_ok
    inc rdx
    jmp .ssl_find_in_src
.ssl_tgt_h_ok:
    inc rcx
    jmp .ssl_chk_tgt_h

.ssl_chk_src_h:
    ; 2. Every handler active at src but NOT at tgt is an exited except block.
    xor ecx, ecx
.ssl_src_h_loop:
    cmp rcx, [rbp - SSL_SRCH_N]
    jae .ssl_sort_exdep
    lea rsi, [rbp - SSL_SRCH]
    mov rax, [rsi + rcx*8]                  ; src handler key
    lea rdi, [rbp - SSL_TGTH]
    xor edx, edx
.ssl_find_in_tgt:
    cmp rdx, [rbp - SSL_TGTH_N]
    jae .ssl_rec_exited
    cmp [rdi + rdx*8], rax
    je .ssl_src_h_next
    inc rdx
    jmp .ssl_find_in_tgt
.ssl_rec_exited:
    mov r8, [rbp - SSL_EXCNT]
    cmp r8, 8
    jae .ssl_src_h_next
    mov eax, eax                            ; low 32 bits = handler base depth
    lea rdi, [rbp - SSL_EXDEP]
    mov [rdi + r8*8], rax
    inc qword [rbp - SSL_EXCNT]
.ssl_src_h_next:
    inc rcx
    jmp .ssl_src_h_loop

.ssl_sort_exdep:
    ; Sort SSL_EXDEP ascending so .ssl_unwind_exc_loop (which runs in reverse)
    ; always unwinds the deepest (innermost) exited except block first.
    mov r8, [rbp - SSL_EXCNT]
    cmp r8, 2
    jb .ssl_scan_for
    lea rdi, [rbp - SSL_EXDEP]
    xor ecx, ecx
.ssl_sort_i:
    inc rcx
    cmp rcx, r8
    jae .ssl_scan_for
    mov rax, [rdi + rcx*8]
    mov rdx, rcx
.ssl_sort_j:
    test rdx, rdx
    jz .ssl_sort_ins
    mov r9, [rdi + rdx*8 - 8]
    cmp r9, rax
    jbe .ssl_sort_ins
    mov [rdi + rdx*8], r9
    dec rdx
    jmp .ssl_sort_j
.ssl_sort_ins:
    mov [rdi + rdx*8], rax
    jmp .ssl_sort_i

.ssl_scan_for:
    ; 5. Scan bytecode for FOR_ITER / FOR_ITER_LIST / FOR_ITER_RANGE loops,
    ; skipping every instruction's inline CACHE words (which may hold arbitrary
    ; specialized pointer/version/hash bytes that look like opcodes).
    ; Each loop at offset i with arg extends over (i, i + 2 + arg].
    xor r14d, r14d                          ; i = 0
    xor r8d, r8d                            ; ext_arg accumulator
    lea rbx, [r13 + PyCodeObject.co_code]
.ssl_for_loop:
    cmp r14, [rbp - SSL_NUNITS]
    jae .ssl_validate_depth
    movzx eax, byte [rbx + r14*2]           ; opcode
    movzx ecx, byte [rbx + r14*2 + 1]       ; oparg
    or ecx, r8d
    xor r8d, r8d
    cmp al, OP_EXTENDED_ARG
    jne .ssl_for_not_ext
    mov r8d, ecx
    shl r8d, 8
    inc r14
    jmp .ssl_for_loop
.ssl_for_not_ext:
    ; Map specialized opcodes back to their generic base opcode so we both
    ; recognize FOR_ITER_* and skip the exact inline cache count.
    extern cd_base_op
    lea r10, [rel cd_base_op]
    movzx r11d, byte [r10 + rax]
    test r11d, r11d
    cmovnz eax, r11d
.ssl_for_base_ok:
    extern op_meta
    lea r10, [rel op_meta]
    movzx r10d, byte [r10 + rax*4]          ; inline cache word count
    cmp al, OP_FOR_ITER
    je .ssl_for_found
    lea r14, [r14 + r10 + 1]                ; advance past opcode + CACHE words
    jmp .ssl_for_loop
.ssl_for_found:
    ; Loop body spans (r14, r14 + 2 + rcx] (end = r14 + 2 + rcx, END_FOR at end)
    lea r9, [r14 + rcx + 2]
    xor edx, edx
    mov rax, [rbp - SSL_SRC]
    cmp rax, r14
    jbe .ssl_for_chk_tgt
    cmp rax, r9
    ja .ssl_for_chk_tgt
    or edx, 1                               ; src inside for-loop
.ssl_for_chk_tgt:
    mov rax, [rbp - SSL_TGT]
    cmp rax, r14
    jbe .ssl_for_eval
    cmp rax, r9
    ja .ssl_for_eval
    or edx, 2                               ; tgt inside for-loop
.ssl_for_eval:
    cmp edx, 2
    je .ssl_into_block                      ; jumping INTO a for-loop is illegal
    test edx, 2
    jz .ssl_for_src_cnt
    inc qword [rbp - SSL_TGT_DP]
.ssl_for_src_cnt:
    test edx, 1
    jz .ssl_for_next
    inc qword [rbp - SSL_SRC_DP]
.ssl_for_next:
    lea r14, [r14 + r10 + 1]                ; skip FOR_ITER + its CACHE word
    jmp .ssl_for_loop

.ssl_validate_depth:
    ; 6. Validate stack depth: cannot jump to a deeper stack than we currently have.
    mov r12, [rbp - SSL_FRAME]
    mov rax, [r12 + PyFrame.disp_sp]
    sub rax, [r12 + PyFrame.stack_base]
    sar rax, 3                              ; rax = current value stack depth
    mov rcx, [rbp - SSL_TGT_DP]
    cmp rcx, rax
    jg .ssl_bad_stack

    ; 7. Unwind value stack from current depth down to target depth,
    ; restoring handled_exception for any exited except blocks.
    ; First: for each exited except block, unwind its exc_depth and restore handled_exception.
    mov r14, [rbp - SSL_EXCNT]
    test r14, r14
    jz .ssl_pop_remaining
.ssl_unwind_exc_loop:
    dec r14
    ; Pop any stack values down to the exited except block's depth.
    lea rsi, [rbp - SSL_EXDEP]
    mov rcx, [rsi + r14*8]                  ; depth of prev_exc + 1 (1-based)
    mov rdi, [r12 + PyFrame.stack_base]
    lea rbx, [rdi + rcx*8]                  ; sp right above prev_exc
.ssl_uex_pop:
    mov rax, [r12 + PyFrame.disp_sp]
    cmp rax, rbx
    jbe .ssl_uex_restore
    sub rax, 8
    mov [r12 + PyFrame.disp_sp], rax
    mov rdi, [rax]
    XDECREF_V rdi, rdx
    jmp .ssl_uex_pop
.ssl_uex_restore:
    ; Pop prev_exc (if disp_sp > stack_base) and record it for eval_hook_thunk
    ; to install into handled_exception once the tracer callback returns
    ; (eval_return of the tracer would otherwise overwrite handled_exception).
    mov rax, [r12 + PyFrame.disp_sp]
    cmp rax, [r12 + PyFrame.stack_base]
    jbe .ssl_uex_next
    sub rax, 8
    mov [r12 + PyFrame.disp_sp], rax
    mov rbx, [rax]                          ; prev_exc (or None)
    cmp dword [r12 + PyFrame.exc_depth], 0
    jle .ssl_uex_drop_prev
    dec dword [r12 + PyFrame.exc_depth]
    ; Drop any previously staged ts_jump_new_exc from an inner except block.
    cmp qword [gs:ThreadState.ts_jump_exc_dirty], 0
    je .ssl_uex_stage
    mov rdi, [gs:ThreadState.ts_jump_new_exc]
    mov qword [gs:ThreadState.ts_jump_new_exc], 0
    test rdi, rdi
    jz .ssl_uex_stage
    call obj_decref
.ssl_uex_stage:
    mov qword [gs:ThreadState.ts_jump_exc_dirty], 1
    lea rdx, [rel none_singleton]
    cmp rbx, rdx
    je .ssl_uex_set_null
    mov [gs:ThreadState.ts_jump_new_exc], rbx
    xor ebx, ebx
    jmp .ssl_uex_drop_prev
.ssl_uex_set_null:
    mov qword [gs:ThreadState.ts_jump_new_exc], 0
.ssl_uex_drop_prev:
    test rbx, rbx
    jz .ssl_uex_next
    mov rdi, rbx
    XDECREF_V rdi, rdx
.ssl_uex_next:
    test r14, r14
    jnz .ssl_unwind_exc_loop

.ssl_pop_remaining:
    ; Pop any remaining excess items (e.g., FOR_ITER iterator) down to SSL_TGT_DP.
    mov rcx, [rbp - SSL_TGT_DP]
    mov rdi, [r12 + PyFrame.stack_base]
    lea rbx, [rdi + rcx*8]
.ssl_pop_loop:
    mov rax, [r12 + PyFrame.disp_sp]
    cmp rax, rbx
    jbe .ssl_commit
    sub rax, 8
    mov [r12 + PyFrame.disp_sp], rax
    mov rdi, [rax]
    XDECREF_V rdi, rdx
    jmp .ssl_pop_loop

.ssl_commit:
    ; 7b. CPython 3.12: jumping f_lineno in a fast-locals function may land at
    ; an unchecked LOAD_FAST for an unbound local.  Assign None to every
    ; currently unbound plain fast local and emit a RuntimeWarning.
    cmp qword [r12 + PyFrame.locals], 0
    jne .ssl_commit_ip
    mov rdi, r12
    call systrace_fill_unbound_locals
    test eax, eax
    jz .ssl_err_ret

.ssl_commit_ip:
    ; 8. Commit new IP and update PyFrameObject tracking fields.
    mov r13, [rbp - SSL_CODE]
    mov rcx, [rbp - SSL_TGT]
    lea rax, [r13 + PyCodeObject.co_code]
    lea rax, [rax + rcx*2]
    mov [r12 + PyFrame.disp_ip], rax
    mov rbx, [rbp - SSL_FOBJ]
    lea rdx, [rcx * 2]
    mov [rbx + PyFrameObject.f_lasti], rdx
    mov rax, [rbp - SSL_NEWLN]
    mov [rbx + PyFrameObject.f_lineno], rax
    mov [rbx + PyFrameObject.ft_line], rax
    mov [rbx + PyFrameObject.ft_prev], rcx
    mov [gs:ThreadState.ts_jump_pending], r12
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Local varint reader for co_exceptiontable (rbx = cursor, r14 = end -> eax = val)
.ssl_et_varint:
    xor eax, eax
    cmp rbx, r14
    jae .ssl_et_v_done
    movzx edx, byte [rbx]
    inc rbx
    mov eax, edx
    and eax, 0x3F
.ssl_et_v_more:
    test edx, 0x40
    jz .ssl_et_v_done
    cmp rbx, r14
    jae .ssl_et_v_done
    movzx edx, byte [rbx]
    inc rbx
    shl eax, 6
    mov ecx, edx
    and ecx, 0x3F
    or eax, ecx
    jmp .ssl_et_v_more
.ssl_et_v_done:
    ret

.ssl_del_err:
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "can't delete f_lineno"
    jmp .ssl_fail
.ssl_not_int:
    extern exc_TypeError_type
    SET_EXC exc_TypeError_type, "lineno must be an integer"
    jmp .ssl_fail
.ssl_only_in_trace:
    extern exc_ValueError_type
    SET_EXC exc_ValueError_type, "f_lineno can only be set in a trace function"
    jmp .ssl_fail
.ssl_from_call:
    SET_EXC exc_ValueError_type, "can't jump from the 'call' trace event of a new frame"
    jmp .ssl_fail
.ssl_only_line:
    SET_EXC exc_ValueError_type, "can only jump from a 'line' trace event"
    jmp .ssl_fail
.ssl_before:
    extern snprintf
    lea rdi, [rbp - SSL_ERRBUF]
    mov esi, 120
    CSTRING rdx, "line %ld comes before the current code block"
    mov rcx, [rbp - SSL_NEWLN]
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rbp - SSL_ERRBUF]
    extern set_exception
    call set_exception
    jmp .ssl_fail
.ssl_after:
    lea rdi, [rbp - SSL_ERRBUF]
    mov esi, 120
    CSTRING rdx, "line %ld comes after the current code block"
    mov rcx, [rbp - SSL_NEWLN]
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rbp - SSL_ERRBUF]
    call set_exception
    jmp .ssl_fail
.ssl_into_except:
    SET_EXC exc_ValueError_type, "can't jump into an 'except' block as there's no exception"
    jmp .ssl_fail
.ssl_into_block:
    SET_EXC exc_ValueError_type, "can't jump into the middle of a block"
    jmp .ssl_fail
.ssl_bad_stack:
    SET_EXC exc_ValueError_type, "can't jump: incompatible stack depth"
.ssl_fail:
    mov eax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ssl_err_ret:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC systrace_set_lineno

;; ============================================================================
;; systrace_fill_unbound_locals(rdi = PyFrame *f) -> eax = 1 ok, 0 raised
;;
;; Assigns None to every currently unbound plain fast local (CO_FAST_LOCAL
;; without CO_FAST_CELL) and emits RuntimeWarning("assigning None to N unbound
;; local[s]") when N > 0.
;; ============================================================================
SFU_CNT   equ 16
SFU_BUF   equ 112                       ; 96-byte message buffer at [rbp-112]
SFU_FRAME equ 120                       ; + 1 push = 128, 16-aligned
DEF_FUNC_LOCAL systrace_fill_unbound_locals, SFU_FRAME
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyFrame.code]
    test rax, rax
    jz .sfu_ok
    mov r8, [rax + PyCodeObject.co_localspluskinds]
    test r8, r8
    jz .sfu_ok
    mov ecx, [rbx + PyFrame.nlocalsplus]
    mov r9, [r8 + PyBytesObject.ob_size]
    cmp rcx, r9
    jbe .sfu_have_n
    mov rcx, r9
.sfu_have_n:
    lea r8, [r8 + PyBytesObject.data]
    xor r9d, r9d                        ; index
    xor r10d, r10d                      ; unbound count
    extern none_singleton
    lea r11, [rel none_singleton]
.sfu_loop:
    cmp r9, rcx
    jae .sfu_done_scan
    movzx edx, byte [r8 + r9]
    and edx, CO_FAST_LOCAL | CO_FAST_CELL
    cmp edx, CO_FAST_LOCAL
    jne .sfu_next
    cmp qword [rbx + PyFrame.localsplus + r9*8], 0
    jne .sfu_next
    mov [rbx + PyFrame.localsplus + r9*8], r11
    inc r10
.sfu_next:
    inc r9
    jmp .sfu_loop

.sfu_done_scan:
    test r10, r10
    jz .sfu_ok
    mov [rbp - SFU_CNT], r10
    ; Format "assigning None to <N> unbound local[s]"
    lea rdi, [rbp - SFU_BUF]
    CSTRING rsi, "assigning None to "
    extern rbt_append_cstr
    call rbt_append_cstr
    ; Append unsigned decimal count in r10.
    mov rdi, rax
    mov rax, [rbp - SFU_CNT]
    call .sfu_append_u64
    mov rdi, rax
    CSTRING rsi, " unbound local"
    cmp qword [rbp - SFU_CNT], 1
    je .sfu_sing
    CSTRING rsi, " unbound locals"
.sfu_sing:
    call rbt_append_cstr
    lea rdi, [rbp - SFU_BUF]
    extern runtime_warn
    call runtime_warn                   ; err: returns 1 ok / 0 raised directly
    pop rbx
    leave
    ret
.sfu_ok:
    mov eax, 1
    pop rbx
    leave
    ret

; Local: append unsigned decimal rax into rdi -> rax = new end pointer.
.sfu_append_u64:
    mov ecx, 10
    mov r8, rdi
.sfu_div:
    xor edx, edx
    div rcx
    add dl, '0'
    mov [rdi], dl
    inc rdi
    test rax, rax
    jnz .sfu_div
    mov byte [rdi], 0
    ; Reverse [r8 .. rdi-1] in place.
    lea r9, [rdi - 1]
.sfu_rev:
    cmp r8, r9
    jae .sfu_rev_done
    mov al, [r8]
    mov dl, [r9]
    mov [r8], dl
    mov [r9], al
    inc r8
    dec r9
    jmp .sfu_rev
.sfu_rev_done:
    mov rax, rdi
    ret
END_FUNC systrace_fill_unbound_locals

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
    lea rax, [rel none_singleton]
    mov [r12 + PyFrame.localsplus + rcx*8], rax
    XDECREF_V rdi, rdx

    ; Format "assigning None to unbound local '<name>'"
    lea rdi, [rbp - SLF_BUF]
    CSTRING rsi, "assigning None to unbound local '"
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
