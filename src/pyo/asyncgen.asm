; asyncgen.asm - the awaitables an async generator hands out, and what drives
; them.
;
; An async generator yields through objects rather than directly: `__anext__()`
; and `asend(v)` answer an AsyncGenASend, `aclose()` and `athrow(exc)` answer an
; AsyncGenAThrow, and each `yield` inside the generator arrives wrapped in an
; AsyncGenWrappedValue so the machinery can tell "the generator yielded" from
; "the generator awaited something".  This file is those three objects: the two
; drives, the constructors, the by-name send/throw/close, and the wrapped value.
;
; Companion to generator.asm, which owns generator, coroutine, and async
; generator objects themselves (construction, resumption, throw, close,
; dealloc, GC hooks, and type tables).
;
; The rule that runs through all of it: a wrapped value is the generator's own
; `yield` and COMPLETES the await it arrived in, so by name it becomes
; StopIteration(value); anything else that comes out is an `await` inside the
; generator passing outward, and reaches the caller unchanged.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern ap_malloc
extern ap_free
extern obj_decref
extern type_type
extern set_exception
extern exc_install
extern exc_new
extern exc_TypeError_type
extern exc_StopIteration_type
extern exc_RuntimeError_type
extern exc_GeneratorExit_type
extern exc_StopAsyncIteration_type
extern builtin_func_new
extern type_is_subtype
extern type_is_exc_subclass
extern deprecation_warn
extern gen_throw
extern gen_throw_args
extern obj_incref
extern obj_call_n
extern async_gen_type
extern async_gen_wrapped_type
extern async_gen_asend_type
extern async_gen_athrow_type
extern eval_frame
extern frame_free
extern async_gen_iternext

; The three lazily built builtins this file's by-name methods are reached
; through; they came over with the methods that fill them.
section .bss
alignb 8
_agen_asend_cache: resq 1
_agen_aclose_cache: resq 1
_agen_athrow_cache: resq 1

section .text

;; ============================================================================
;; ags_iternext(AsyncGenASend *self) -> one Value, or 0
;; Called by SEND loop. Drives the async generator.
;;
;; State machine:
;;   0 (initial)  → resume async gen, return yielded value, go to state 1
;;   1 (yielded)  → return NULL (SEND sees exhausted, reads gi_return_value)
;;   2 (closed)   → raise StopAsyncIteration
;;
;; rdi = AsyncGenASend wrapper
;; Returns: owned (Value in rax, or 0 for exhaustion/error)
;; tp_iternext's contract is one Value; every producer packs and every consumer
;; unpacks exactly once.  0 with an exception pending is a failure -- the body
;; raised, the generator is finished (StopAsyncIteration), or the awaitable was
;; reused.
;; Fails: 0?
;; ============================================================================
DEF_FUNC ags_iternext
    push rbx
    push r12

    mov rbx, rdi               ; rbx = wrapper

    ; Check state: 0=INIT, 1=ITER (suspended on inner await), 2=CLOSED
    mov eax, [rbx + AsyncGenASend.ags_state]
    cmp eax, 2
    jae .agsi_closed

    mov r12, [rbx + AsyncGenASend.ags_gen] ; r12 = async generator

    ; State 0 (INIT): guard against concurrent awaitables and just-started non-None send
    test eax, eax
    jnz .agsi_active
    cmp qword [r12 + PyGenObject.ag_running_async], 0
    jne .agsi_already_running
    mov qword [r12 + PyGenObject.ag_running_async], 1
    mov dword [rbx + AsyncGenASend.ags_state], 1

.agsi_active:
    ; Check if generator is exhausted
    mov rdi, [r12 + PyGenObject.gi_frame]
    test rdi, rdi
    jz .agsi_gen_exhausted

    ; Only None can start it.
    cmp qword [r12 + PyGenObject.gi_started], 0
    jne .agsi_can_send
    mov rdi, [rbx + AsyncGenASend.ags_sendval]
    test rdi, rdi
    jz .agsi_can_send
    LOAD_NONE rcx
    cmp rdi, rcx
    je .agsi_can_send
    mov qword [rbx + AsyncGenASend.ags_sendval], 0
    DECREF_V rdi, rcx
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2
    FAIL exc_TypeError_type, "can't send non-None value to a just-started async generator", .agsi_error
.agsi_can_send:

    ; Atomically claim gi_running (0 -> 1) before resuming across threads
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [r12 + PyGenObject.gi_running], rcx
    jne .agsi_error
    mov qword [r12 + PyGenObject.gi_started], 1

    ; Push the sent value onto the generator's frame stack.  None unless
    ; asend.send(v) put one there, in which case the reference it took moves
    ; onto the frame with it.
    mov rdi, [r12 + PyGenObject.gi_frame]
    mov rax, [rbx + AsyncGenASend.ags_sendval]
    test rax, rax
    jz .agsi_send_none
    mov qword [rbx + AsyncGenASend.ags_sendval], 0
    FRAME_PUSH_VALUE rdi, rax, rcx
    jmp .agsi_sent
.agsi_send_none:
    FRAME_PUSH_NONE rdi, rax
.agsi_sent:

    ; Resume execution of the async generator
    mov rdi, [r12 + PyGenObject.gi_frame]
    ; A generator is its own execution context, and two globals say so in
    ; different ways.  handled_exception -- what an except block installed --
    ; is swapped between the global and PyFrame.exc_state by eval_frame and
    ; eval_return, so a generator suspended inside a handler carries that
    ; state across the suspension and the caller gets its own back.  Nothing
    ; here has to do anything about it.
    ;
    ; current_exception is the other one: an exception in FLIGHT.  It is
    ; cleared for the duration of the resume so that a NULL result means the
    ; body raised and nothing else, and put back if it did not.
    push rax
    mov rax, [gs:ThreadState.current_exception]
    push rax
    mov qword [gs:ThreadState.current_exception], 0
    call eval_frame
    pop rcx
    ; An exception the async generator body raised is the result, and
    ; restoring over it ended the iteration silently.
    test rax, rax
    jz .agsend_raised
    mov [gs:ThreadState.current_exception], rcx
    jmp .agsend_settled
.agsend_raised:
    add rsp, 8                  ; the scratch pushed before eval_frame
    test rcx, rcx
    jz .agsi_body_raised
    mov rdi, rcx
    call obj_decref
    jmp .agsi_body_raised
.agsend_settled:
    add rsp, 8
    ; rax = result Value
    push rax
    sub rsp, 8

    ; Mark as not running
    mov qword [r12 + PyGenObject.gi_running], 0

    ; Check if exhausted (instr_ptr == 0)
    mov rdi, [r12 + PyGenObject.gi_frame]
    cmp qword [rdi + PyFrame.instr_ptr], 0
    jne .agsi_yielded

    ; Async gen returned (exhausted).  Clear before freeing, as gen_iternext
    ; does and for the same reason.
    mov qword [r12 + PyGenObject.gi_frame], 0
    call frame_free
    add rsp, 8
    pop rax                    ; result Value
    mov [r12 + PyGenObject.gi_return_value], rax

    ; Mark wrapper as closed and release ag_running_async
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2

    ; During aclose(), clean exit returns None rather than StopAsyncIteration.
    cmp dword [rbx + AsyncGenASend.ags_aclose], 0
    jne .agsi_aclose_return_none

    ; Raise StopAsyncIteration
    mov qword [r12 + PyGenObject.ag_closed], 1
    lea rdi, [rel exc_StopAsyncIteration_type]
    xor esi, esi
    xor edx, edx
    call exc_new
    mov rdi, rax
    call exc_install
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.agsi_aclose_return_none:
    ; gi_return_value stays 0: None, and by name a StopIteration without one.
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

;; --- the body raised ---------------------------------------------------
;; Not a result, and above all not the end of the iteration.  The arm below
;; decides "exhausted or yielded" from instr_ptr, and a body that raised
;; leaves the frame finished -- so it read as exhausted and manufactured a
;; StopAsyncIteration, whose raise_exception_obj then DECREF'd the real
;; exception away.  `async for x in ag()` over a generator that raises ended
;; the loop cleanly and lost the exception outright: not caught by an
;; enclosing except, not reported at exit, the program simply carried on past
;; a `raise`.
;;
;; The exception is pending and already owns its reference.  Do the same
;; bookkeeping the exhausted arm does -- the generator is finished either way
;; -- and answer 0 over it, which is how that arm reaches END_ASYNC_FOR too.
.agsi_body_raised:
    mov qword [r12 + PyGenObject.gi_running], 0
    extern gen_pep479_check
    mov rdi, r12
    call gen_pep479_check
    mov rdi, [r12 + PyGenObject.gi_frame]
    test rdi, rdi
    jz .agsi_body_raised_closed
    mov qword [r12 + PyGenObject.gi_frame], 0
    call frame_free
.agsi_body_raised_closed:
    mov rdi, r12
    call agen_note_exit
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2
    ; During aclose(), swallow GeneratorExit / StopAsyncIteration and return None.
    cmp dword [rbx + AsyncGenASend.ags_aclose], 0
    je .agsi_body_raised_ret
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .agsi_aclose_return_none
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_GeneratorExit_type]
    call type_is_subtype
    test eax, eax
    jnz .agsi_aclose_swallow
    mov rdi, [gs:ThreadState.current_exception]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_StopAsyncIteration_type]
    call type_is_subtype
    test eax, eax
    jz .agsi_body_raised_ret
.agsi_aclose_swallow:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .agsi_aclose_return_none
.agsi_body_raised_ret:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.agsi_yielded:
    add rsp, 8
    pop rax                    ; result Value

    ; Only a boxed value is this generator's own item.  Anything else is an
    ; `await` inside the body yielding outward, and has to reach the event loop
    ; unchanged -- with the state left at 0, so the next SEND resumes the
    ; generator rather than reporting it exhausted.
    V_TEST_PTR rax, rcx
    ja .agsi_passthrough
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel async_gen_wrapped_type]
    cmp rcx, rdx
    jne .agsi_passthrough

    ; The item: unwrap it, hand it to SEND through the exhaustion path, and
    ; drop the box.  gi_return_value owns its reference (ags_dealloc frees it),
    ; so the value is INCREF'd before the box that held it goes away.
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2
    cmp dword [rbx + AsyncGenASend.ags_aclose], 0
    jne .agsi_aclose_ignored_exit
    mov rcx, [rax + AsyncGenWrapped.agw_value]
    INCREF_V rcx, rdx
    mov [rbx + AsyncGenASend.gi_return_value], rcx
    mov rdi, rax
    DECREF_REG rdi
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.agsi_aclose_ignored_exit:
    mov rdi, rax
    DECREF_REG rdi
    FAIL exc_RuntimeError_type, "async generator ignored GeneratorExit", .agsi_error

.agsi_passthrough:
    ; .agsi_yielded already packed this, and tp_iternext's contract is one
    ; Value -- op_send unpacks what it gets back.  Decoding here as well left a
    ; pointer intact but stripped the tag off the SLEEP and IO_WAIT sentinels,
    ; so the event loop read a nanosecond count as an object pointer.
    pop r12
    pop rbx
    leave
    ret

.agsi_gen_exhausted:
    ; Generator already exhausted
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2
    cmp dword [rbx + AsyncGenASend.ags_aclose], 0
    jne .agsi_aclose_return_none
    mov qword [r12 + PyGenObject.ag_closed], 1
    lea rdi, [rel exc_StopAsyncIteration_type]
    xor esi, esi
    xor edx, edx
    call exc_new
    mov rdi, rax
    call exc_install
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.agsi_already_running:
    mov dword [rbx + AsyncGenASend.ags_state], 2
    FAIL exc_RuntimeError_type, "anext(): asynchronous generator is already running", .agsi_error

.agsi_closed:
    ; State 2: closed.  CPython refuses a REUSE rather than reporting
    ; exhaustion -- an asend is one step of one iteration, and driving the
    ; same one twice is a bug in the caller, not the end of the generator.
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, async_gen_athrow_type
    je .agsi_closed_athrow
    FAIL exc_RuntimeError_type, "cannot reuse already awaited __anext__()/asend()", .agsi_error
.agsi_closed_athrow:
    FAIL exc_RuntimeError_type, "cannot reuse already awaited aclose()/athrow()", .agsi_error

.agsi_closed_unused:
    lea rdi, [rel exc_StopAsyncIteration_type]
    xor esi, esi
    xor edx, edx
    call exc_new
    mov rdi, rax
    call exc_install
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.agsi_error:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ags_iternext

;; ============================================================================
;; agen_note_exit(rdi = an async generator) -> nothing
;; It is closed if the pending exception says it ended: StopAsyncIteration or
;; GeneratorExit.
;; ============================================================================
DEF_FUNC_LOCAL agen_note_exit, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ret
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_StopAsyncIteration_type]
    call type_is_subtype
    test eax, eax
    jnz .closed
    mov rdi, [gs:ThreadState.current_exception]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_GeneratorExit_type]
    call type_is_subtype
    test eax, eax
    jz .ret
.closed:
    mov qword [rbx + PyGenObject.ag_closed], 1
.ret:
    pop rbx
    leave
    ret
END_FUNC agen_note_exit

;; ============================================================================
;; ags_iter_self(AsyncGenASend *self) -> self with INCREF
;; tp_iter for AsyncGenASend: return self (it IS the iterator)
;; ============================================================================
DEF_FUNC_BARE ags_iter_self
    INCREF rdi
    mov rax, rdi
    ret
END_FUNC ags_iter_self

;; ============================================================================
;; async_gen_wrap_value(Value v) -> PyObject*, stealing v
;; INTRINSIC_ASYNC_GEN_WRAP.  See AsyncGenWrapped in object.inc for why the box
;; exists at all.
;; ============================================================================
DEF_FUNC async_gen_wrap_value, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov edi, AsyncGenWrapped_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel async_gen_wrapped_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + AsyncGenWrapped.agw_value], rbx
    pop rbx
    leave
    ret
END_FUNC async_gen_wrap_value

;; ============================================================================
;; agw_dealloc(rdi = an AsyncGenWrappedValue) -> nothing
;;
;; The box holds one Value, which is a reference, and nothing else: no GC head,
;; because a box lives only between the `yield` that made it and the drive that
;; unwraps it, and never long enough to be in a cycle.
;; ============================================================================
DEF_FUNC agw_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + AsyncGenWrapped.agw_value]
    DECREF_V rdi, rsi
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC agw_dealloc

;; ============================================================================
;; ags_dealloc(rdi = an AsyncGenASend or AsyncGenAThrow) -> nothing
;;
;; Both awaitables share the layout and so share this: the generator, the value
;; or exception it was going to deliver, and whatever the last drive parked in
;; gi_return_value.  An athrow whose exception was never delivered -- one that
;; was thrown into instead of awaited -- still owns it here, which is why the
;; field is released rather than assumed consumed.
;; ============================================================================
DEF_FUNC ags_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF stored return value if present
    mov rdi, [rbx + AsyncGenASend.gi_return_value]
    XDECREF_V rdi, rsi

    ; ...and the value the awaitable was going to resume with, which is
    ; asend's argument or athrow's exception.  Both are owned, and neither
    ; was released when the awaitable was dropped unawaited.
    mov rdi, [rbx + AsyncGenASend.ags_sendval]
    mov qword [rbx + AsyncGenASend.ags_sendval], 0
    DECREF_V rdi, rsi

    ; The generator stays "already running" when an awaitable is dropped in the
    ; middle of its await, as in CPython.
    ; DECREF the async generator
    mov rdi, [rbx + AsyncGenASend.ags_gen]
    call obj_decref

    ; Free the wrapper itself
    mov rdi, rbx
    call ap_free

    pop rbx
    leave
    ret
END_FUNC ags_dealloc

;; ============================================================================
;; agt_iternext(AsyncGenASend *self) -> one Value, or 0
;;
;; What `await agen.aclose()` and `await agen.athrow(exc)` drive.  Both used
;; to be aliases for the SYNCHRONOUS gen_close/gen_throw, which answered None
;; and the raw yielded box respectively -- so `await agen.aclose()` awaited
;; None and raised TypeError, and every `async with` over an
;; @asynccontextmanager generator failed there.  CPython answers an awaitable
;; from both, and this is it: one object, told apart by whether ags_sendval
;; carries an exception.
;;
;; The operation happens on the FIRST drive and its result reaches `await`
;; through the exhaustion path -- tp_iternext answers 0 with gi_return_value
;; set, which is what SEND reads.  A generator that awaits inside its own
;; except or finally passes that outward instead, and ags_started is what
;; makes the next drive resume it rather than throw again.
;; Fails: 0?
;; ============================================================================
AGT_ARGS   equ 8            ; athrow's arguments, a tuple
AGT_RESULT equ 16           ; what it gave, across their release
AGT_FRAME  equ 16           ; + 2 pushes = 32, 16-aligned
DEF_FUNC agt_iternext, AGT_FRAME
    push rbx
    push r12
    mov rbx, rdi

    ; State 0=INIT, 1=ITER (suspended on inner await -> resume via ags_iternext),
    ; 2=CLOSED (reuse error).
    mov eax, [rbx + AsyncGenASend.ags_state]
    cmp eax, 2
    jae .agt_reuse
    mov r12, [rbx + AsyncGenASend.ags_gen]
    cmp qword [r12 + PyGenObject.gi_frame], 0
    je .agt_finished                    ; nothing to throw into: just None
    cmp eax, 1
    je .agt_resume

    cmp qword [r12 + PyGenObject.ag_running_async], 0
    jne .agt_already_running
    cmp qword [r12 + PyGenObject.ag_closed], 0
    jne .agt_closed
    mov qword [r12 + PyGenObject.ag_running_async], 1
    mov dword [rbx + AsyncGenASend.ags_state], 1
    mov dword [rbx + AsyncGenASend.ags_started], 1

    ; Consumed here: left in place, .agt_resume would push it as a SENT value.
    mov rsi, [rbx + AsyncGenASend.ags_sendval]
    mov qword [rbx + AsyncGenASend.ags_sendval], 0
    test rsi, rsi
    jz .agt_close

    ; The arguments are looked at only now.
    mov [rbp - AGT_ARGS], rsi
    mov rdx, [rsi + PyTupleObject.ob_size]
    lea rax, [rdx - 1]
    cmp rax, 2
    ja .agt_bad_count
    mov rsi, [rsi + PyTupleObject.ob_item]
    mov rdi, r12
    call gen_throw_args
    mov [rbp - AGT_RESULT], rax
    mov rdi, [rbp - AGT_ARGS]
    call obj_decref
    mov rax, [rbp - AGT_RESULT]

    test rax, rax
    jz .agt_throw_done

    ; A value came out.  The generator's own yield is a wrapped box; anything
    ; else is an `await` inside the handler passing outward, and reaches the
    ; loop unchanged with ags_state=1 and ag_running_async=1.
    V_TEST_PTR rax, rcx
    ja .agt_out
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel async_gen_wrapped_type]
    cmp rcx, rdx
    jne .agt_out

    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2
    mov rcx, [rax + AsyncGenWrapped.agw_value]
    INCREF_V rcx, rdx
    mov [rbx + AsyncGenASend.gi_return_value], rcx
    mov rdi, rax
    DECREF_REG rdi
    jmp .agt_null

.agt_bad_count:
    ; Which uses nothing up.
    mov rdi, rdx
    lea rsi, [rel aat_name]
    call throw_args_check               ; err: always
    mov rdi, [rbp - AGT_ARGS]
    call obj_decref
    jmp .agt_null

.agt_throw_done:
    ; The generator finished.  If it did not handle the throw its exception
    ; is pending and belongs to the awaiting frame; if it swallowed it and
    ; returned, the athrow ends the way an exhausted iteration does.
    mov rdi, r12
    call agen_note_exit
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2
    cmp qword [gs:ThreadState.current_exception], 0
    jne .agt_null
.agt_closed:
    mov qword [r12 + PyGenObject.ag_closed], 1
    mov dword [rbx + AsyncGenASend.ags_state], 2
    lea rdi, [rel exc_StopAsyncIteration_type]
    xor esi, esi
    xor edx, edx
    call exc_new
    mov rdi, rax
    call exc_install
    jmp .agt_null

.agt_close:
    ; aclose(): if never started, close frame and return None.
    ; Otherwise throw GeneratorExit via gen_throw so `finally: await ...` can
    ; suspend and resume cleanly across event loop turns.
    mov qword [r12 + PyGenObject.ag_closed], 1
    mov rdi, [r12 + PyGenObject.gi_frame]
    cmp qword [r12 + PyGenObject.gi_started], 0
    jne .agt_close_throw
    mov qword [r12 + PyGenObject.gi_frame], 0
    call frame_free
    jmp .agt_close_none
.agt_close_throw:
    mov rdi, r12
    lea rsi, [rel exc_GeneratorExit_type]
    call gen_throw
    test rax, rax
    jz .agt_close_done
    ; Unwrapped value = inner `await` inside finally: keep ag_running_async=1, ags_state=1.
    V_TEST_PTR rax, rcx
    ja .agt_out
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel async_gen_wrapped_type]
    cmp rcx, rdx
    jne .agt_out
    ; Wrapped yield during aclose() -> async generator ignored GeneratorExit.
    mov rdi, rax
    DECREF_REG rdi
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2
    FAIL exc_RuntimeError_type, "async generator ignored GeneratorExit", .agt_null
.agt_close_done:
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov dword [rbx + AsyncGenASend.ags_state], 2
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .agt_close_ret_none
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_GeneratorExit_type]
    call type_is_subtype
    test eax, eax
    jnz .agt_close_swallow
    mov rdi, [gs:ThreadState.current_exception]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_StopAsyncIteration_type]
    call type_is_subtype
    test eax, eax
    jz .agt_null
.agt_close_swallow:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.agt_close_ret_none:
    ; gi_return_value stays 0: None, and by name a StopIteration without one.
    jmp .agt_null
.agt_close_none:
    mov qword [r12 + PyGenObject.ag_running_async], 0
.agt_finished:
    mov dword [rbx + AsyncGenASend.ags_state], 2
    jmp .agt_close_ret_none

.agt_already_running:
    mov dword [rbx + AsyncGenASend.ags_state], 2
    cmp dword [rbx + AsyncGenASend.ags_aclose], 0
    jne .agt_ar_aclose
    FAIL exc_RuntimeError_type, "athrow(): asynchronous generator is already running", .agt_null
.agt_ar_aclose:
    FAIL exc_RuntimeError_type, "aclose(): asynchronous generator is already running", .agt_null

.agt_out:
    pop r12
    pop rbx
    leave
    ret

.agt_null:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.agt_resume:
    ; The throw has been delivered and the generator suspended on an await of
    ; its own; from here it is an ordinary resume, which is asend's job.
    mov rdi, rbx
    call ags_iternext                   ; err: its 0 is this one's too
    cmp dword [rbx + AsyncGenASend.ags_aclose], 0
    jne .agt_out
    ; CPython's athrow() is never used up once it has suspended: driving it
    ; again resumes the generator.
    mov dword [rbx + AsyncGenASend.ags_state], 1
    jmp .agt_out

.agt_reuse:
    FAIL exc_RuntimeError_type, "cannot reuse already awaited aclose()/athrow()", .agt_null
END_FUNC agt_iternext

;; ============================================================================
;; async_gen_athrow_new(rdi = the async generator, rsi = athrow's arguments, a
;;                      tuple, or 0 for aclose) -> rax = the awaitable, owned
;; ============================================================================
DEF_FUNC async_gen_athrow_new               ; 2 pushes, so rsp is 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    mov edi, AsyncGenASend_size
    call ap_malloc

    INIT_OBJ_RC rax
    lea rcx, [rel async_gen_athrow_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + AsyncGenASend.ags_gen], rbx
    mov dword [rax + AsyncGenASend.ags_state], 0
    mov [rax + AsyncGenASend.ags_sendval], r12
    mov dword [rax + AsyncGenASend.ags_started], 0
    ; No exception to deliver is what aclose() asks for, and the mode outlives
    ; ags_sendval: a yielded value means something different in each.
    mov ecx, 1
    test r12, r12
    jnz .agan_have_exc
    mov dword [rax + AsyncGenASend.ags_aclose], ecx
    jmp .agan_mode_set
.agan_have_exc:
    mov dword [rax + AsyncGenASend.ags_aclose], 0
.agan_mode_set:
    mov qword [rax + AsyncGenASend.gi_return_value], 0

    INCREF rbx
    INCREF_V r12, rcx

    pop r12
    pop rbx
    leave
    ret
END_FUNC async_gen_athrow_new

;; ============================================================================
;; _agen_aclose_impl(rdi = args, rsi = nargs) -> rax = Value
;;
;; agen.aclose().  Answers the awaitable above rather than doing the work,
;; which is what makes `await` on it legal.
;; Fails: 0
;; ============================================================================
ACI_GEN   equ 8
ACI_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC _agen_aclose_impl, ACI_FRAME
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    call _agen_check_receiver
    ERR_NULL .fail
    mov [rbp - ACI_GEN], rax
    mov rdi, rax
    extern async_gen_init_hooks
    call async_gen_init_hooks
    ERR_NULL .fail
    mov rdi, [rbp - ACI_GEN]
    xor esi, esi                ; no arguments: this is a close
    call async_gen_athrow_new
.fail:
    leave
    ret
.arity:
    SET_EXC exc_TypeError_type, "aclose() takes no arguments"
    leave
    ret
END_FUNC _agen_aclose_impl

;; ============================================================================
;; _agen_athrow_impl(rdi = args, rsi = nargs) -> rax = Value
;;
;; agen.athrow(exc), the other half of aclose above: the same awaitable,
;; carrying the exception rather than the GeneratorExit aclose implies.
;; Fails: 0
;; ============================================================================
AAT_ARGS  equ 8
AAT_N     equ 16
AAT_RECV  equ 24            ; the async generator
AAT_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC _agen_athrow_impl, AAT_FRAME
    mov [rbp - AAT_N], rsi
    mov [rbp - AAT_ARGS], rdi
    mov rdi, [rdi]
    call _agen_check_receiver
    ERR_NULL .out
    mov [rbp - AAT_RECV], rax
    ; Only the deprecated spelling is remarked on here.  What the arguments
    ; are is looked at when the awaitable is driven.
    cmp qword [rbp - AAT_N], 2
    jbe .hooks
    lea rdi, [rel aat_deprecated]
    call deprecation_warn
    ERR_NULL .out
.hooks:
    mov rdi, [rbp - AAT_RECV]
    call async_gen_init_hooks
    ERR_NULL .out
    mov rdi, [rbp - AAT_N]
    dec rdi
    extern tuple_new
    call tuple_new
    mov rcx, [rbp - AAT_N]
    mov rsi, [rbp - AAT_ARGS]
    mov rdi, [rax + PyTupleObject.ob_item]
.copy:
    dec rcx
    jz .copied
    mov rdx, [rsi + rcx*8]
    INCREF_V rdx, r8
    mov [rdi + rcx*8 - 8], rdx
    jmp .copy
.copied:
    mov [rbp - AAT_ARGS], rax
    mov rdi, [rbp - AAT_RECV]
    mov rsi, rax
    call async_gen_athrow_new           ; takes its own reference
    mov rdi, [rbp - AAT_ARGS]
    mov [rbp - AAT_ARGS], rax
    call obj_decref
    mov rax, [rbp - AAT_ARGS]
.out:
    leave
    ret
END_FUNC _agen_athrow_impl

;; ============================================================================
;; throw_args_check(rdi = how many arguments follow self, rsi = the method's
;;                  name, rdx = the message for its deprecated spelling)
;;   -> eax = 1
;;
;; What generator.throw(), coroutine.throw() and the async generator's
;; awaitables ask of typ[, val[, tb]] before anything looks at them: their
;; number, and a warning for the two longer spellings.
;; Fails: 0
;; ============================================================================
TA_N     equ 8
TA_NAME  equ 16
TA_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC throw_args_check, TA_FRAME
    mov [rbp - TA_N], rdi
    mov [rbp - TA_NAME], rsi
    cmp rdi, 1
    jl .arity
    cmp rdi, 3
    jg .arity
    jb .maybe_warn
.warn:
    mov rdi, rdx
    call deprecation_warn
    ERR_NULL .raised            ; a filter made it an error
.ok:
    mov eax, 1
    leave
    ret
.maybe_warn:
    cmp rdi, 2
    je .warn
    jmp .ok
.raised:
    RET_NULL
    leave
    ret

.arity:
    ; _PyArg_CheckPositional's wording, which names the count it got.
    TS_LEA rdi, ts_errbuf
    mov rsi, [rbp - TA_NAME]
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    cmp qword [rbp - TA_N], 1
    jl .too_few
    CSTRING rsi, " expected at most 3 arguments, got "
    jmp .say
.too_few:
    CSTRING rsi, " expected at least 1 argument, got "
.say:
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - TA_N]
    extern msg_append_i64
    call msg_append_i64
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .raised
END_FUNC throw_args_check

;; ============================================================================
;; throw_make_exc(rdi = Value *args, rsi = how many, 1 to 3)
;;   -> rax = the exception instance they name, owned, its __traceback__ set;
;;      or 0 with edx = 1 when building it raised, and edx = 0 when the
;;      arguments are no exception at all
;;
;; CPython's _gen_throw after `throw_here`: typ[, val[, tb]], where None stands
;; for an absent val or tb.  The two failures differ: what a constructor raised
;; is thrown into the generator, and a bad argument leaves it alone.
;; Fails: 0
;; ============================================================================
TM_EXC   equ 8              ; typ, borrowed until something is built
TM_VAL   equ 16             ; val, or 0 for absent / None
TM_TB    equ 24             ; tb, or 0 for absent / None
TM_CLASS equ 32             ; typ, when it was called
TM_FRAME equ 32             ; + 0 pushes = 32, 16-aligned
DEF_FUNC throw_make_exc, TM_FRAME
    mov rax, [rdi]
    mov [rbp - TM_EXC], rax
    mov qword [rbp - TM_VAL], 0
    mov qword [rbp - TM_TB], 0
    LOAD_NONE rcx
    cmp rsi, 1
    je .classify
    mov rax, [rdi + ARG1]
    cmp rax, rcx
    je .no_value                ; None is no value at all
    mov [rbp - TM_VAL], rax
.no_value:
    cmp rsi, 3
    jl .classify
    mov rax, [rdi + ARG2]
    cmp rax, rcx
    je .classify
    V_TEST_PTR rax, rcx
    ja .bad_tb
    mov [rbp - TM_TB], rax
    mov rax, [rax + PyObject.ob_type]
    extern traceback_type
    IS_TYPE rax, traceback_type
    jne .bad_tb

.classify:
    ; It has to BE an exception class or instance.  A class is anything whose
    ; type is a metatype, not one of the three metatypes we ship by pointer.
    mov rax, [rbp - TM_EXC]
    V_TEST_PTR rax, rcx
    ja .not_an_exception
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .a_class

    ; An INSTANCE: its type must derive from BaseException, and a separate
    ; value is refused rather than used.
    mov rdi, rcx
    call type_is_exc_subclass
    test eax, eax
    jz .not_an_exception
    cmp qword [rbp - TM_VAL], 0
    jne .separate_value
    mov rdi, [rbp - TM_EXC]
    call obj_incref
    cmp qword [rbp - TM_TB], 0
    je .done                    ; it keeps the traceback it has
    jmp .set_tb

.a_class:
    mov rdi, rax
    call type_is_exc_subclass
    test eax, eax
    jz .not_an_exception
    mov rdx, [rbp - TM_VAL]
    test rdx, rdx
    jz .build_none

    ; A value that is ALREADY an instance of the class is the exception, not
    ; an argument to build one from -- _PyErr_SetObject's rule, and without it
    ; `athrow(ValueError, ValueError('z'))` raised ValueError(ValueError('z')).
    V_TEST_PTR rdx, rcx
    ja .build_one
    mov rdi, [rdx + PyObject.ob_type]
    mov rsi, [rbp - TM_EXC]
    call type_is_subtype
    test eax, eax
    jz .not_instance
    mov rdi, [rbp - TM_VAL]
    mov [rbp - TM_EXC], rdi
    call obj_incref
    jmp .set_tb

.not_instance:
    ; A tuple is the argument list, anything else the one argument.
    mov rdx, [rbp - TM_VAL]
    mov rdi, [rdx + PyObject.ob_type]
    extern tuple_type
    lea rsi, [rel tuple_type]
    call type_is_subtype
    test eax, eax
    jz .build_one
    mov rdx, [rbp - TM_VAL]
    mov rsi, [rdx + PyTupleObject.ob_item]
    mov rdx, [rdx + PyTupleObject.ob_size]
    jmp .build
.build_none:
    xor esi, esi
    xor edx, edx
    jmp .build
.build_one:
    lea rsi, [rbp - TM_VAL]     ; a one-Value array
    mov edx, 1
.build:
    mov rdi, [rbp - TM_EXC]
    mov [rbp - TM_CLASS], rdi
    call obj_call_n
    ERR_NULL .building_raised
    mov [rbp - TM_EXC], rax
    ; A class is free to answer something else.
    V_TEST_PTR rax, rcx
    ja .not_built
    mov rdi, [rax + PyObject.ob_type]
    call type_is_exc_subclass
    test eax, eax
    jz .not_built
.set_tb:
    mov rax, [rbp - TM_EXC]
    mov rdi, [rbp - TM_TB]
    test rdi, rdi
    jz .swap_tb
    call obj_incref
    mov rax, [rbp - TM_EXC]
    mov rdi, [rbp - TM_TB]
.swap_tb:
    xchg rdi, [rax + PyExceptionObject.exc_tb]
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    mov rax, [rbp - TM_EXC]
    xor edx, edx
    leave
    ret

.not_built:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "calling %R should have returned an instance of BaseException, not %T"
    mov rdx, [rbp - TM_CLASS]
    mov rcx, [rbp - TM_EXC]
    extern exc_format
    call exc_format
    mov rdi, [rbp - TM_EXC]
    DECREF_V rdi, rcx
.building_raised:
    RET_NULL
    mov edx, 1
    leave
    ret

.separate_value:
    SET_EXC exc_TypeError_type, "instance exception may not have a separate value"
    jmp .bad
.bad_tb:
    SET_EXC exc_TypeError_type, "throw() third argument must be a traceback object"
    jmp .bad
.not_an_exception:
    mov rsi, [rbp - TM_EXC]
    CSTRING rdi, `exceptions must be classes or instances deriving from BaseException, not \x01`
    extern set_type_error_with_name
    call set_type_error_with_name
.bad:
    RET_NULL
    xor edx, edx
    leave
    ret
END_FUNC throw_make_exc

section .rodata
aat_name: db "athrow", 0
agtt_name: db "throw", 0
agtt_deprecated: db "the (type, exc, tb) signature of throw() is deprecated, use the single-arg signature instead.", 0
aat_deprecated: db "the (type, exc, tb) signature of athrow() is deprecated, use the single-arg signature instead.", 0
section .bss
section .text

;; ============================================================================
;; _agen_check_receiver(rdi = the candidate) -> rax = it, unchanged, or 0
;;   with a TypeError pending when it is not an async generator
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL _agen_check_receiver
    V_TEST_PTR rdi, rcx
    ja .bad
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel async_gen_type]
    cmp rcx, rdx
    jne .bad
    mov rax, rdi
    leave
    ret
.bad:
    SET_EXC exc_TypeError_type, "descriptor requires an async_generator object"
    leave
    ret
END_FUNC _agen_check_receiver

;; ============================================================================
;; _get_agen_aclose_builtin() -> rax = the `aclose` builtin, borrowed
;; ============================================================================
DEF_FUNC _get_agen_aclose_builtin
    mov rax, [rel _agen_aclose_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _agen_aclose_impl]
    CSTRING rsi, "aclose"
    call builtin_func_new
    mov [rel _agen_aclose_cache], rax
.ret:
    leave
    ret
END_FUNC _get_agen_aclose_builtin

;; ============================================================================
;; _get_agen_athrow_builtin() -> rax = the `athrow` builtin, borrowed
;; ============================================================================
DEF_FUNC _get_agen_athrow_builtin
    mov rax, [rel _agen_athrow_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _agen_athrow_impl]
    CSTRING rsi, "athrow"
    call builtin_func_new
    mov [rel _agen_athrow_cache], rax
.ret:
    leave
    ret
END_FUNC _get_agen_athrow_builtin

;; ============================================================================
;; _ags_send_impl(rdi = args, rsi = nargs) -> rax = Value
;;
;; asend.send(value) and asend.__next__(), which are one function in CPython
;; too.  The asend object had a live tp_iternext and no tp_dict at all, so
;; `agen.__anext__().send(None)` -- the only way to drive an async generator
;; without an event loop, and exactly what CPython's own test_asyncgen does
;; -- raised AttributeError, and the whole "compare a sync generator with an
;; async one" half of that file with it.
;;
;; ags_iternext answers NULL for the generator's own item and leaves it in
;; gi_return_value, because that is the shape op_send's exhaustion path
;; reads.  By NAME the protocol is the other one: StopIteration carrying the
;; value, the same as a generator's own send().
;;
;; send() wants its argument and __next__() refuses one, so the arity check
;; cannot be shared even though everything after it is.
;; Fails: 0
;; ============================================================================
AGSS_SELF  equ 8
AGSS_VAL   equ 16           ; the item, held across exc_new so it can be freed
AGSS_FRAME equ 32           ; + 0 pushes = 32, 16-aligned

global _ags_send_impl
DEF_FUNC_BARE _ags_send_impl
    cmp rsi, 2
    jne .send_arity
    jmp ags_send_core
.send_arity:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "send() takes exactly one argument"
    jmp set_exception           ; no frame here: its 0 is this call's answer
END_FUNC _ags_send_impl

;; ============================================================================
;; _ags_next_impl(rdi = args, rsi = nargs) -> rax = Value
;;
;; asend.__next__(), which is send(None) under the name a for-loop uses.
;; Fails: 0
;; ============================================================================
global _ags_next_impl
DEF_FUNC_BARE _ags_next_impl
    cmp rsi, 1
    jne .next_arity
    jmp ags_send_core
.next_arity:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "__next__() takes no arguments"
    jmp set_exception           ; no frame here: its 0 is this call's answer
END_FUNC _ags_next_impl

;; ============================================================================
;; ags_send_core(rdi = args, rsi = nargs) -> rax = Value
;;
;; Everything send() and __next__() share, past the arity check that is all
;; that separates them.  Drives the awaitable through its own tp_iternext:
;; the aclose/athrow object shares this method and has a different one.
;; The item arrives as a StopIteration carrying it, set and returned as 0.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL ags_send_core, AGSS_FRAME
    mov rax, [rdi]              ; self
    V_TEST_PTR rax, rcx
    ja .agss_receiver
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel async_gen_asend_type]
    cmp rcx, rdx
    je .agss_asend
    lea rdx, [rel async_gen_athrow_type]
    cmp rcx, rdx
    jne .agss_receiver

    ; --- the aclose/athrow awaitable ---
    ; ags_sendval is NOT a resume value here: it is the exception agt_iternext
    ; is going to throw.  Storing the sent value over it handed gen_throw a
    ; plain int to raise -- a segfault from ordinary Python -- and dropped the
    ; exception's reference on the way.  CPython refuses the send instead.
    mov [rbp - AGSS_SELF], rax
    cmp rsi, 2
    jne .agss_go
    mov rdx, [rdi + ARG1]
    LOAD_NONE rcx
    cmp rdx, rcx
    je .agss_go
    cmp dword [rax + AsyncGenASend.ags_started], 0
    jne .agss_store             ; already thrown: this is an ordinary resume
    ; What agt_iternext refuses, it refuses whatever is sent.
    cmp dword [rax + AsyncGenASend.ags_state], 2
    jae .agss_go
    mov rcx, [rax + AsyncGenASend.ags_gen]
    cmp qword [rcx + PyGenObject.gi_frame], 0
    je .agss_go
    cmp qword [rcx + PyGenObject.ag_running_async], 0
    jne .agss_go
    cmp qword [rcx + PyGenObject.ag_closed], 0
    jne .agss_go
    FAIL exc_RuntimeError_type, "can't send non-None value to a just-started coroutine", .agss_propagate

.agss_asend:
    ; The sent value.  ags_iternext resumes with None; anything else is
    ; stashed for it to push instead, and the reference goes with it.
    mov [rbp - AGSS_SELF], rax
    cmp rsi, 2
    jne .agss_go
    mov rdx, [rdi + ARG1]
    LOAD_NONE rcx
    cmp rdx, rcx
    je .agss_go

.agss_store:
    ; asend(v).send(w) is CPython's "w wins", so what asend() left here is
    ; released rather than leaked.
    push rdx
    sub rsp, 8                  ; a pad: XDECREF_V expands to a call, and a
                                ; lone push leaves it eight out
    mov rdi, [rax + AsyncGenASend.ags_sendval]
    mov qword [rax + AsyncGenASend.ags_sendval], 0
    XDECREF_V rdi, rcx
    add rsp, 8
    pop rdx
    mov rax, [rbp - AGSS_SELF]
    INCREF_V rdx, rcx
    mov [rax + AsyncGenASend.ags_sendval], rdx

.agss_go:
    ; Through the slot, not through ags_iternext: the athrow awaitable shares
    ; this method and has a tp_iternext of its own.
    mov rdi, [rbp - AGSS_SELF]
    mov rax, [rdi + PyObject.ob_type]
    call [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jnz .agss_out               ; an `await` passing outward: hand it back

    ; NULL means the item is ready, unless the body raised or the generator
    ; is finished -- ags_iternext raises StopAsyncIteration for the second,
    ; and a pending exception is the caller's either way.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .agss_propagate

    ; The item.
    mov rcx, [rbp - AGSS_SELF]
    mov rsi, [rcx + AsyncGenASend.gi_return_value]
    mov qword [rcx + AsyncGenASend.gi_return_value], 0   ; the reference moves
    mov [rbp - AGSS_VAL], rsi   ; ...to here, and is released below
    lea rdi, [rel exc_StopIteration_type]
    ; A yielded None is an argument like another, StopIteration(None); 0 is the
    ; StopIteration() of an aclose().
    call exc_new
    ; exc_new took a reference of its own, so the one moved out of the
    ; wrapper is this function's to drop.  Leaving it held leaked the yielded
    ; item once per drive -- five objects for five turns of a hand-driven
    ; `async for`, invisible to every gate because nothing crashed.
    push rax
    sub rsp, 8                  ; a pad, as above
    mov rdi, [rbp - AGSS_VAL]
    XDECREF_V rdi, rcx
    add rsp, 8
    pop rdi
    call exc_install

.agss_propagate:
    RET_NULL
    leave
    ret

.agss_out:
    leave
    ret                         ; ags_iternext already answers one Value

.agss_receiver:
    FAIL exc_TypeError_type, "send() requires an async_generator_asend", .agss_propagate
END_FUNC ags_send_core

;; ============================================================================
;; _agt_throw_impl(rdi = args, rsi = nargs) -> rax = Value
;;
;; asend.throw(exc) and aclose()/athrow().throw(exc): what CANCELLING a task
;; that awaits one of these does.  Neither awaitable had it, and
;; collections.abc.Coroutine is a STRUCTURAL check -- send, throw, close and
;; __await__ -- so the missing name made `isinstance(agen.aclose(), Coroutine)`
;; False and asyncio's create_task refused the object with "a coroutine was
;; expected".  That is what stopped the finalizer hook's own aclose from
;; running, which is the whole reason the hook exists.
;;
;; The exception goes into the GENERATOR, as CPython's async_gen_asend_throw
;; and async_gen_athrow_throw both do, and what comes back is converted the way
;; send() converts it: the generator's own yield is a wrapped box and is
;; unwrapped, an exhausted generator becomes StopIteration, and anything the
;; generator did not handle propagates.
;; Fails: 0
;; ============================================================================
AGTT_SELF  equ 8
AGTT_GEN   equ 16
AGTT_VAL   equ 24           ; the unwrapped yield, across the box's release
AGTT_ARGS  equ 32
AGTT_N     equ 40
AGTT_FRAME equ 48           ; + 0 pushes = 48, 16-aligned
global _agt_throw_impl
DEF_FUNC _agt_throw_impl, AGTT_FRAME
    test rsi, rsi
    jz .agtt_receiver
    mov [rbp - AGTT_ARGS], rdi
    mov [rbp - AGTT_N], rsi
    mov rax, [rdi]              ; self
    V_TEST_PTR rax, rcx
    ja .agtt_receiver
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, async_gen_asend_type
    je .agtt_ok
    IS_TYPE rcx, async_gen_athrow_type
    jne .agtt_receiver
.agtt_ok:
    mov [rbp - AGTT_SELF], rax
    mov rcx, [rax + AsyncGenASend.ags_gen]
    mov [rbp - AGTT_GEN], rcx
    mov edx, [rax + AsyncGenASend.ags_state]
    cmp edx, 2
    jae .agtt_reuse
    test edx, edx
    jnz .agtt_active
    ; State 0 (INIT): check concurrent ag_running_async before claiming it.
    cmp qword [rcx + PyGenObject.ag_running_async], 0
    jne .agtt_already_running
    mov qword [rcx + PyGenObject.ag_running_async], 1
    mov dword [rax + AsyncGenASend.ags_state], 1
.agtt_active:
    ; An athrow's own exception will never be delivered now; ags_dealloc still
    ; owns it, and the flag is what keeps a later drive from throwing it.
    mov dword [rax + AsyncGenASend.ags_started], 1

    ; The arguments only now: a bad one uses the awaitable up too.
    mov rdi, [rbp - AGTT_N]
    dec rdi
    lea rsi, [rel agtt_name]
    lea rdx, [rel agtt_deprecated]
    call throw_args_check
    ERR_NULL .agtt_finished
    mov rdi, [rbp - AGTT_GEN]
    mov rsi, [rbp - AGTT_ARGS]
    add rsi, 8
    mov rdx, [rbp - AGTT_N]
    dec rdx
    call gen_throw_args
    test rax, rax
    jz .agtt_finished

    ; A value came out.  A wrapped box is the generator's own `yield`, and from
    ; the awaiting side that COMPLETES the await -- so it becomes
    ; StopIteration(value), which is what CPython's async_gen_unwrap_value does
    ; with one.  Anything else is an `await` inside the handler passing outward,
    ; and reaches the caller unchanged (keeping ag_running_async=1, ags_state=1).
    V_TEST_PTR rax, rcx
    ja .agtt_out
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel async_gen_wrapped_type]
    cmp rcx, rdx
    jne .agtt_out
    mov rcx, [rax + AsyncGenWrapped.agw_value]
    INCREF_V rcx, rdx
    ; Keep the value in a frame slot rather than pushing across DECREF_REG
    ; (which calls obj_dealloc and requires 16-byte stack alignment).
    mov [rbp - AGTT_VAL], rcx
    mov rdi, rax
    DECREF_REG rdi
    mov rsi, [rbp - AGTT_VAL]
    mov rdx, [rbp - AGTT_GEN]
    mov qword [rdx + PyGenObject.ag_running_async], 0
    mov rcx, [rbp - AGTT_SELF]
    mov dword [rcx + AsyncGenASend.ags_state], 2
    ; In ACLOSE mode a yield is not an answer: the generator was told to shut
    ; down and kept going.  CPython says so in as many words, and the value is
    ; dropped rather than handed back.
    cmp dword [rcx + AsyncGenASend.ags_aclose], 0
    jne .agtt_ignored_exit
    jmp .agtt_stop_with

.agtt_ignored_exit:
    mov rdi, rsi
    DECREF_V rdi, rcx
    FAIL exc_RuntimeError_type, "async generator ignored GeneratorExit", .agtt_propagate

.agtt_finished:
    mov rdx, [rbp - AGTT_GEN]
    mov qword [rdx + PyGenObject.ag_running_async], 0
    mov rcx, [rbp - AGTT_SELF]
    mov dword [rcx + AsyncGenASend.ags_state], 2
    cmp qword [gs:ThreadState.current_exception], 0
    je .agtt_exhausted

    ; aclose() swallows the two exits that mean "it is closed now" and reports
    ; the await as finished instead, which is CPython's rule for that mode; an
    ; athrow, and anything else, propagates.
    mov rcx, [rbp - AGTT_SELF]
    cmp dword [rcx + AsyncGenASend.ags_aclose], 0
    jne .agtt_aclose
    mov rdi, [rbp - AGTT_GEN]
    call agen_note_exit
    jmp .agtt_propagate
.agtt_aclose:
    mov rdi, [gs:ThreadState.current_exception]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_GeneratorExit_type]
    call type_is_subtype
    test eax, eax
    jnz .agtt_swallow
    mov rdi, [gs:ThreadState.current_exception]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_StopAsyncIteration_type]
    call type_is_subtype
    test eax, eax
    jz .agtt_propagate
.agtt_swallow:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .agtt_stop_iteration

.agtt_exhausted:
    ; Normal return from an async generator ends aclose() with StopIteration,
    ; and ends asend()/athrow() with StopAsyncIteration.
    mov rcx, [rbp - AGTT_SELF]
    mov rdx, [rcx + PyObject.ob_type]
    IS_TYPE rdx, async_gen_athrow_type
    jne .agtt_stop_async
    cmp dword [rcx + AsyncGenASend.ags_aclose], 0
    jne .agtt_stop_iteration
.agtt_stop_async:
    mov rcx, [rbp - AGTT_GEN]
    mov qword [rcx + PyGenObject.ag_closed], 1
    lea rdi, [rel exc_StopAsyncIteration_type]
    xor esi, esi
    xor edx, edx
    call exc_new
    mov rdi, rax
    call exc_install
    jmp .agtt_propagate

.agtt_stop_iteration:
    ; A closed generator: StopIteration without a value.
    xor esi, esi
.agtt_stop_with:
    ; rsi = the value the await completes with, a reference of ours, or 0.
    mov [rbp - AGTT_VAL], rsi
    lea rdi, [rel exc_StopIteration_type]
    call exc_new                        ; takes a reference of its own
    mov rdi, [rbp - AGTT_VAL]
    mov [rbp - AGTT_VAL], rax
    XDECREF_V rdi, rcx
    mov rdi, [rbp - AGTT_VAL]
    call exc_install

.agtt_propagate:
    RET_NULL
    leave
    ret

.agtt_out:
    leave
    ret

.agtt_already_running:
    mov rcx, [rbp - AGTT_SELF]
    mov dword [rcx + AsyncGenASend.ags_state], 2
    mov rax, [rcx + PyObject.ob_type]
    IS_TYPE rax, async_gen_athrow_type
    jne .agtt_ar_asend
    cmp dword [rcx + AsyncGenASend.ags_aclose], 0
    jne .agtt_ar_aclose
    FAIL exc_RuntimeError_type, "athrow(): asynchronous generator is already running", .agtt_propagate
.agtt_ar_aclose:
    FAIL exc_RuntimeError_type, "aclose(): asynchronous generator is already running", .agtt_propagate
.agtt_ar_asend:
    FAIL exc_RuntimeError_type, "anext(): asynchronous generator is already running", .agtt_propagate

.agtt_reuse:
    mov rcx, [rbp - AGTT_SELF]
    mov rax, [rcx + PyObject.ob_type]
    IS_TYPE rax, async_gen_athrow_type
    jne .agtt_reuse_asend
    FAIL exc_RuntimeError_type, "cannot reuse already awaited aclose()/athrow()", .agtt_propagate
.agtt_reuse_asend:
    FAIL exc_RuntimeError_type, "cannot reuse already awaited __anext__()/asend()", .agtt_propagate
.agtt_receiver:
    FAIL exc_TypeError_type, "throw() requires an async generator awaitable", .agtt_propagate
END_FUNC _agt_throw_impl

;; ============================================================================
;; _ags_close_impl(rdi = args, rsi = nargs) -> rax = Value
;;
;; asend.close().  CPython's does nothing but mark the awaitable closed --
;; the generator behind it is not touched, because closing THAT is aclose()'s
;; job and this object is one step of one iteration.
;; Fails: 0
;; ============================================================================
global _ags_close_impl
DEF_FUNC _ags_close_impl
    cmp rsi, 1
    jne .agsc_arity
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .agsc_receiver
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel async_gen_asend_type]
    cmp rcx, rdx
    je .agsc_ok
    lea rdx, [rel async_gen_athrow_type]
    cmp rcx, rdx
    jne .agsc_receiver
.agsc_ok:
    mov dword [rax + AsyncGenASend.ags_state], 2
    RET_NONE
    leave
    ret
.agsc_receiver:
    SET_EXC exc_TypeError_type, "close() requires an async_generator_asend"
    leave
    ret
.agsc_arity:
    SET_EXC exc_TypeError_type, "close() takes no arguments"
    leave
    ret
END_FUNC _ags_close_impl

;; _agen_asend_impl(rdi = args, rsi = nargs) -> rax = Value (AsyncGenASend*)
;;
;; agen.asend(value) returns an AsyncGenASend awaitable carrying the value to
;; send when resumed (it does not resume the generator itself).
;; Fails: 0
;; ============================================================================
DEF_FUNC _agen_asend_impl
    cmp rsi, 2
    jne .arity
    mov rax, [rdi]              ; the async generator
    V_TEST_PTR rax, rcx
    ja .receiver
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel async_gen_type]
    cmp rcx, rdx
    jne .receiver

    push rbx
    push r12
    mov rbx, rax
    mov r12, [rdi + ARG1]          ; the value to resume with, borrowed

    mov rdi, rbx
    call async_gen_iternext     ; the wrapper, with ags_sendval clear
    ERR_NULL .done

    LOAD_NONE rcx
    cmp r12, rcx
    je .done                    ; None is what the wrapper already resumes with
    INCREF_V r12, rcx
    mov [rax + AsyncGenASend.ags_sendval], r12
.done:
    pop r12
    pop rbx
    leave
    ret

.receiver:
    SET_EXC exc_TypeError_type, "asend() requires an async_generator"
    leave
    ret
.arity:
    SET_EXC exc_TypeError_type, "asend() takes exactly one argument"
    leave
    ret
END_FUNC _agen_asend_impl

;; ============================================================================
;; _get_agen_asend_builtin() -> rax = the `asend` builtin, borrowed
;; Built once and cached, as every other generator method is.
;; ============================================================================
DEF_FUNC _get_agen_asend_builtin
    mov rax, [rel _agen_asend_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _agen_asend_impl]
    CSTRING rsi, "asend"
    call builtin_func_new
    mov [rel _agen_asend_cache], rax
.ret:
    leave
    ret
END_FUNC _get_agen_asend_builtin

;; ============================================================================
;; anext_awaitable_type - wrapper returned by anext(ait, default)
;;
;; Layout matches PyGenObject.gi_return_value at +56 so op_send reads the
;; return value on exhaustion automatically.
;; ============================================================================
struc AnextAwaitable
    OB_HEAD
    .aa_awaitable:   resq 1     ; +24: inner awaitable Value (owned)
    .aa_iter:        resq 1     ; +32: resolved awaitable iterator (owned)
    .aa_default:     resq 1     ; +40: default Value (owned)
    .aa_done:        resq 1     ; +48: 1 once exhausted
    .aa_return_val:  resq 1     ; +56: == PyGenObject.gi_return_value (owned)
endstruc

;; anext_awaitable_new(rdi = awaitable Value [stolen], rsi = default Value [borrowed])
;;   -> rax = AnextAwaitable* (owned)
global anext_awaitable_new
DEF_FUNC anext_awaitable_new            ; 0 frame + 2 pushes = 16-aligned
    push rbx
    push r12
    mov rbx, rdi                        ; awaitable (stolen)
    mov r12, rsi                        ; default (borrowed)

    mov edi, AnextAwaitable_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel anext_awaitable_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + AnextAwaitable.aa_awaitable], rbx
    mov qword [rax + AnextAwaitable.aa_iter], 0
    INCREF_V r12, rcx
    mov [rax + AnextAwaitable.aa_default], r12
    mov qword [rax + AnextAwaitable.aa_done], 0
    mov qword [rax + AnextAwaitable.aa_return_val], 0

    pop r12
    pop rbx
    leave
    ret
END_FUNC anext_awaitable_new

;; ============================================================================
;; aa_dealloc(rdi = AnextAwaitable*) -> void
;; ============================================================================
DEF_FUNC_LOCAL aa_dealloc, 8            ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + AnextAwaitable.aa_awaitable]
    XDECREF_V rdi, rax
    mov rdi, [rbx + AnextAwaitable.aa_iter]
    test rdi, rdi
    jz .aad_no_iter
    call obj_decref
.aad_no_iter:
    mov rdi, [rbx + AnextAwaitable.aa_default]
    XDECREF_V rdi, rax
    mov rdi, [rbx + AnextAwaitable.aa_return_val]
    XDECREF_V rdi, rax
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC aa_dealloc

;; ============================================================================
;; aa_iter_self(rdi = AnextAwaitable*) -> AnextAwaitable* (owned)
;; ============================================================================
DEF_FUNC_LOCAL aa_iter_self
    INCREF rdi
    mov rax, rdi
    leave
    ret
END_FUNC aa_iter_self

;; aa_iternext(rdi = AnextAwaitable*) -> Value or 0
AAI_SAVED_EXC equ 8
AAI_FRAME     equ 16                    ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL aa_iternext, AAI_FRAME
    push rbx
    push r12
    mov rbx, rdi

    ; Lazily obtain iterator from inner awaitable; always delegate to it so
    ; reuse after close()/completion surfaces the inner awaitable's RuntimeError.
    mov r12, [rbx + AnextAwaitable.aa_iter]
    test r12, r12
    jnz .aai_step

    extern async_awaitable_iter
    mov rdi, [rbx + AnextAwaitable.aa_awaitable]
    call async_awaitable_iter
    test rax, rax
    jz .aai_bad_awaitable
    mov [rbx + AnextAwaitable.aa_iter], rax
    mov r12, rax

.aai_step:
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - AAI_SAVED_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0

    mov rax, [r12 + PyObject.ob_type]
    extern coro_type
    lea rcx, [rel coro_type]
    cmp rax, rcx
    je .aai_step_coro
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz .aai_restore_not_iter
    mov rdi, r12
    call rax
    jmp .aai_step_done
.aai_step_coro:
    extern gen_iternext
    mov rdi, r12
    call gen_iternext
.aai_step_done:
    test rax, rax
    jnz .aai_yielded

    ; NULL return from inner iterator: did it raise or finish normally?
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .aai_inner_finished

    ; Check if StopAsyncIteration
    extern exc_isinstance
    lea rsi, [rel exc_StopAsyncIteration_type]
    call exc_isinstance                 ; err: static exc type cannot fail
    test eax, eax
    jz .aai_propagate_exc

    ; Caught StopAsyncIteration -> drop it, restore caller exc, return default
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    mov rax, [rbp - AAI_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rax

    mov rax, [rbx + AnextAwaitable.aa_default]
    INCREF_V rax, rcx
    mov rdi, [rbx + AnextAwaitable.aa_return_val]
    mov [rbx + AnextAwaitable.aa_return_val], rax
    XDECREF_V rdi, rcx
    mov qword [rbx + AnextAwaitable.aa_done], 1
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.aai_inner_finished:
    mov rax, [rbp - AAI_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rax
    ; Transfer inner return value if the receiver carries gi_return_value at +56.
    mov rcx, [r12 + PyObject.ob_type]
    mov rdx, TYPE_FLAG_HAS_GI_RETVAL
    test [rcx + PyTypeObject.tp_flags], rdx
    jz .aai_fin_none
    mov rax, [r12 + PyGenObject.gi_return_value]
    test rax, rax
    jz .aai_fin_none
    mov qword [r12 + PyGenObject.gi_return_value], 0
    jmp .aai_fin_store
.aai_fin_none:
    LOAD_NONE rax
    INCREF rax
.aai_fin_store:
    mov rdi, [rbx + AnextAwaitable.aa_return_val]
    mov [rbx + AnextAwaitable.aa_return_val], rax
    XDECREF_V rdi, rcx
    mov qword [rbx + AnextAwaitable.aa_done], 1
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.aai_yielded:
    mov rcx, [rbp - AAI_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rcx
    pop r12
    pop rbx
    leave
    ret

.aai_propagate_exc:
    mov rdi, [rbp - AAI_SAVED_EXC]
    test rdi, rdi
    jz .aai_prop_done
    call obj_decref
.aai_prop_done:
    mov qword [rbx + AnextAwaitable.aa_done], 1
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.aai_bad_awaitable:
    ; edx == 1: exception already pending; edx == 2/3/0: set TypeError
    cmp edx, 1
    je .aai_done_empty
    cmp edx, 3
    je .aai_bad_coro
    cmp edx, 2
    je .aai_bad_noniter
    mov rsi, [rbx + AnextAwaitable.aa_awaitable]
    CSTRING rdi, `anext(): __anext__ returned non-awaitable of type '\x01'`
    call set_type_error_with_name
    jmp .aai_done_empty
.aai_bad_coro:
    SET_EXC exc_TypeError_type, "__await__() returned a coroutine"
    jmp .aai_done_empty
.aai_bad_noniter:
    mov rsi, rcx
    CSTRING rdi, `__await__() returned non-iterator of type '\x01'`
    call set_type_error_with_name
    jmp .aai_done_empty

.aai_restore_not_iter:
    mov rax, [rbp - AAI_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rax
    SET_EXC exc_TypeError_type, "awaitable is not an iterator"
.aai_done_empty:
    mov qword [rbx + AnextAwaitable.aa_done], 1
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC aa_iternext

;; aa_getattr_cstr(rdi = obj, rsi = cstr) -> rax = attr Value or 0 (exc set)
AAGC_OBJ   equ 8
AAGC_STR   equ 16
AAGC_VAL   equ 24
AAGC_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL aa_getattr_cstr, AAGC_FRAME
    mov [rbp - AAGC_OBJ], rdi
    mov rdi, rsi
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov [rbp - AAGC_STR], rax
    mov rdi, [rbp - AAGC_OBJ]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 means missing (no exc) or exc pending
    mov [rbp - AAGC_VAL], rax
    mov rdi, [rbp - AAGC_STR]
    call obj_decref
    mov rax, [rbp - AAGC_VAL]
    leave
    ret
END_FUNC aa_getattr_cstr

;; ============================================================================
;; aa_method_iter(rdi = args, rsi = nargs) -> rax = self (Value, owned)
;; anext_awaitable.__iter__() and __await__() both return self.
;; Fails: 0
;; ============================================================================
global aa_method_iter
DEF_FUNC aa_method_iter
    cmp rsi, 1
    jne .aadi_arity
    mov rax, [rdi]
    INCREF rax
    leave
    ret
.aadi_arity:
    SET_EXC exc_TypeError_type, "__await__() takes no arguments"
    RET_NULL
    leave
    ret
END_FUNC aa_method_iter

;; ============================================================================
;; aa_method_next(rdi = args, rsi = nargs) -> rax = Value or 0 (StopIteration)
;; Fails: 0
;; ============================================================================
AADN_SELF  equ 8
AADN_VAL   equ 16
AADN_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
global aa_method_next
DEF_FUNC aa_method_next, AADN_FRAME
    cmp rsi, 1
    jne .aadn_arity
    mov rdi, [rdi]
    mov [rbp - AADN_SELF], rdi
    call aa_iternext            ; err: 0 means either exception or finished
    test rax, rax
    jnz .aadn_out
    cmp qword [gs:ThreadState.current_exception], 0
    jne .aadn_out
    ; Finished normally (or caught StopAsyncIteration): raise StopIteration(val)
    mov rcx, [rbp - AADN_SELF]
    mov rsi, [rcx + AnextAwaitable.aa_return_val]
    mov qword [rcx + AnextAwaitable.aa_return_val], 0
    mov [rbp - AADN_VAL], rsi
    lea rdi, [rel exc_StopIteration_type]
    test rsi, rsi
    jz .aadn_no_val
    LOAD_NONE rax
    cmp rsi, rax
    jne .aadn_have_val
.aadn_no_val:
    xor esi, esi
.aadn_have_val:
    call exc_new
    push rax
    sub rsp, 8
    mov rdi, [rbp - AADN_VAL]
    XDECREF_V rdi, rcx
    add rsp, 8
    pop rdi
    call exc_install
    xor eax, eax
.aadn_out:
    leave
    ret
.aadn_arity:
    SET_EXC exc_TypeError_type, "__next__() takes no arguments"
    RET_NULL
    leave
    ret
END_FUNC aa_method_next

;; ============================================================================
;; aa_method_send(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
;; ============================================================================
AAMS_SELF  equ 8
AAMS_VAL   equ 16
AAMS_SAVED equ 24
AAMS_FN    equ 32
AAMS_FRAME equ 48               ; + 2 pushes = 64, 16-aligned
global aa_method_send
DEF_FUNC aa_method_send, AAMS_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .aams_arity
    mov rbx, [rdi]              ; self
    mov r12, [rdi + ARG1]          ; value to send
    mov [rbp - AAMS_SELF], rbx
    mov [rbp - AAMS_VAL], r12

    ; send(None) is identical to __next__()
    LOAD_NONE rax
    cmp r12, rax
    jne .aams_non_none
    lea rdi, [rbp - AAMS_SELF]
    mov esi, 1
    call aa_method_next         ; err: 0 propagates as-is
    jmp .aams_out

.aams_non_none:
    mov rdi, [rbx + AnextAwaitable.aa_iter]
    test rdi, rdi
    jnz .aams_have_iter
    ; Lazily obtain inner iterator
    mov rdi, [rbx + AnextAwaitable.aa_awaitable]
    call async_awaitable_iter
    test rax, rax
    jz .aams_bad_awaitable
    mov [rbx + AnextAwaitable.aa_iter], rax
    mov rdi, rax
.aams_have_iter:
    ; Call inner.send(val), catching StopAsyncIteration -> StopIteration(default)
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - AAMS_SAVED], rax
    mov qword [gs:ThreadState.current_exception], 0

    CSTRING rsi, "send"
    call aa_getattr_cstr        ; err: tested below
    test rax, rax
    jz .aams_no_send
    mov [rbp - AAMS_FN], rax
    mov rdi, rax
    lea rsi, [rbp - AAMS_VAL]
    mov edx, 1
    call obj_call_n             ; err: tested below
    push rax
    sub rsp, 8
    mov rdi, [rbp - AAMS_FN]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .aams_check_exc
    mov rcx, [rbp - AAMS_SAVED]
    mov [gs:ThreadState.current_exception], rcx
    jmp .aams_out

.aams_no_send:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .aams_check_exc
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "iterator has no 'send' method"
    jmp .aams_propagate

.aams_check_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .aams_stop_restore
    lea rsi, [rel exc_StopAsyncIteration_type]
    call exc_isinstance         ; err: static exc type
    test eax, eax
    jz .aams_propagate
    ; Caught StopAsyncIteration -> drop it and raise StopIteration(default)
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    mov rax, [rbp - AAMS_SAVED]
    mov [gs:ThreadState.current_exception], rax
    mov qword [rbx + AnextAwaitable.aa_done], 1
    mov rsi, [rbx + AnextAwaitable.aa_default]
    lea rdi, [rel exc_StopIteration_type]
    LOAD_NONE rax
    cmp rsi, rax
    jne .aams_si_val
    xor esi, esi
.aams_si_val:
    call exc_new
    mov rdi, rax
    call exc_install
    xor eax, eax
    jmp .aams_out

.aams_propagate:
    mov qword [rbx + AnextAwaitable.aa_done], 1
    mov rdi, [rbp - AAMS_SAVED]
    test rdi, rdi
    jz .aams_ret0
    call obj_decref
.aams_ret0:
    xor eax, eax
    jmp .aams_out

.aams_stop_restore:
    mov rax, [rbp - AAMS_SAVED]
    mov [gs:ThreadState.current_exception], rax
.aams_stop:
    mov qword [rbx + AnextAwaitable.aa_done], 1
    lea rdi, [rel exc_StopIteration_type]
    xor esi, esi
    call exc_new
    mov rdi, rax
    call exc_install
    xor eax, eax
    jmp .aams_out

.aams_bad_awaitable:
    mov qword [rbx + AnextAwaitable.aa_done], 1
    cmp qword [gs:ThreadState.current_exception], 0
    jne .aams_ret0
    SET_EXC exc_TypeError_type, "anext(): __anext__ returned non-awaitable"
    xor eax, eax
    jmp .aams_out

.aams_arity:
    SET_EXC exc_TypeError_type, "send() takes exactly one argument"
    xor eax, eax
.aams_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC aa_method_send

;; ============================================================================
;; aa_method_close(rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
;; ============================================================================
global aa_method_close
DEF_FUNC aa_method_close, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov qword [rbx + AnextAwaitable.aa_done], 1
    mov rdi, [rbx + AnextAwaitable.aa_iter]
    test rdi, rdi
    jz .aamc_none
    CSTRING rsi, "close"
    call aa_getattr_cstr        ; err: missing close() is ignored
    test rax, rax
    jz .aamc_clear
    push rax
    sub rsp, 8
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: propagate if close() raised
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref
    test rbx, rbx
    jz .aamc_fail
    mov rdi, rbx
    DECREF_V rdi, rcx
    jmp .aamc_none
.aamc_clear:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    test rdi, rdi
    jz .aamc_none
    call obj_decref
.aamc_none:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.aamc_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC aa_method_close

;; ============================================================================
;; aa_method_throw(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
;; ============================================================================
AAMT_SELF  equ 8
AAMT_ARGS  equ 16
AAMT_NARGS equ 24
AAMT_SAVED equ 32
AAMT_FN    equ 40
AAMT_FRAME equ 48               ; + 1 push? make 56 -> 64
global aa_method_throw
DEF_FUNC aa_method_throw, 56
    push rbx
    cmp rsi, 2
    jl .aamt_arity
    cmp rsi, 4
    jg .aamt_arity
    mov rbx, [rdi]
    mov [rbp - AAMT_SELF], rbx
    mov [rbp - AAMT_ARGS], rdi
    mov [rbp - AAMT_NARGS], rsi

    mov rdi, [rbx + AnextAwaitable.aa_iter]
    test rdi, rdi
    jz .aamt_raise_direct

    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - AAMT_SAVED], rax
    mov qword [gs:ThreadState.current_exception], 0

    CSTRING rsi, "throw"
    call aa_getattr_cstr        ; err: missing throw() -> raise directly
    test rax, rax
    jz .aamt_no_throw
    mov [rbp - AAMT_FN], rax
    mov rdi, rax
    mov rsi, [rbp - AAMT_ARGS]
    add rsi, 8
    mov rdx, [rbp - AAMT_NARGS]
    dec rdx
    call obj_call_n             ; err: tested below
    push rax
    sub rsp, 8
    mov rdi, [rbp - AAMT_FN]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .aamt_check_exc
    mov rcx, [rbp - AAMT_SAVED]
    mov [gs:ThreadState.current_exception], rcx
    pop rbx
    leave
    ret

.aamt_check_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .aamt_done_stop
    lea rsi, [rel exc_StopAsyncIteration_type]
    call exc_isinstance         ; err: static exc type
    test eax, eax
    jz .aamt_propagate
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    mov rax, [rbp - AAMT_SAVED]
    mov [gs:ThreadState.current_exception], rax
    mov qword [rbx + AnextAwaitable.aa_done], 1
    mov rsi, [rbx + AnextAwaitable.aa_default]
    lea rdi, [rel exc_StopIteration_type]
    LOAD_NONE rax
    cmp rsi, rax
    jne .aamt_si_val
    xor esi, esi
.aamt_si_val:
    call exc_new
    mov rdi, rax
    call exc_install
    RET_NULL
    pop rbx
    leave
    ret

.aamt_propagate:
    mov qword [rbx + AnextAwaitable.aa_done], 1
    mov rdi, [rbp - AAMT_SAVED]
    test rdi, rdi
    jz .aamt_ret0
    call obj_decref
.aamt_ret0:
    RET_NULL
    pop rbx
    leave
    ret

.aamt_done_stop:
    mov rax, [rbp - AAMT_SAVED]
    mov [gs:ThreadState.current_exception], rax
    mov qword [rbx + AnextAwaitable.aa_done], 1
    lea rdi, [rel exc_StopIteration_type]
    xor esi, esi
    call exc_new
    mov rdi, rax
    call exc_install
    RET_NULL
    pop rbx
    leave
    ret

.aamt_no_throw:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    test rdi, rdi
    jz .aamt_no_throw_r
    call obj_decref
.aamt_no_throw_r:
    mov rax, [rbp - AAMT_SAVED]
    mov [gs:ThreadState.current_exception], rax
.aamt_raise_direct:
    mov qword [rbx + AnextAwaitable.aa_done], 1
    mov rdi, [rbp - AAMT_ARGS]
    mov rdi, [rdi + ARG1]          ; exc or exc type
    V_TEST_PTR rdi, rax
    ja .aamt_bad_exc
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .aamt_inst
    ; Instantiate type
    mov rax, [rax + PyTypeObject.tp_call]
    xor esi, esi
    xor edx, edx
    call rax                    ; err: tested below
    test rax, rax
    jz .aamt_ret0
    mov rdi, rax
    call exc_install
    RET_NULL
    pop rbx
    leave
    ret
.aamt_inst:
    INCREF rdi
    call exc_install
    RET_NULL
    pop rbx
    leave
    ret
.aamt_bad_exc:
    SET_EXC exc_TypeError_type, "exceptions must be classes or instances deriving from BaseException"
    RET_NULL
    pop rbx
    leave
    ret
.aamt_arity:
    SET_EXC exc_TypeError_type, "throw() takes from 1 to 3 arguments"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC aa_method_throw

section .rodata
anext_awaitable_name_str: db "anext_awaitable", 0

section .data
align 8
global anext_awaitable_type
anext_awaitable_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq anext_awaitable_name_str ; tp_name
    dq AnextAwaitable_size      ; tp_basicsize
    dq aa_dealloc               ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq aa_iter_self             ; tp_iter
    dq aa_iternext              ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_AWAITABLE | TYPE_FLAG_FINAL | TYPE_FLAG_HAS_GI_RETVAL ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
section .text

;; ============================================================================
;; Writable __name__ / __qualname__ setters and tp_setattr for generators,
;; coroutines, and async generators.
;; ============================================================================

;; gen_set_name(rdi = PyGenObject*, rsi = new Value or 0) -> rax = 0 ok, -1 error
;; Fails: -1
extern str_type
DEF_FUNC gen_set_name, 16
    test rsi, rsi
    jz .gsn_del
    V_TEST_PTR rsi, rax
    ja .gsn_not_str
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .gsn_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .gsn_not_str
.gsn_ok:
    INCREF rsi
    mov rax, [rdi + PyGenObject.gi_name]
    mov [rdi + PyGenObject.gi_name], rsi
    test rax, rax
    jz .gsn_done
    mov rdi, rax
    call obj_decref
.gsn_done:
    xor eax, eax
    leave
    ret
.gsn_del:
    SET_EXC exc_TypeError_type, "cannot delete attribute"
    mov rax, -1
    leave
    ret
.gsn_not_str:
    SET_EXC exc_TypeError_type, "__name__ must be set to a string object"
    mov rax, -1
    leave
    ret
END_FUNC gen_set_name

;; gen_set_qualname(rdi = PyGenObject*, rsi = new Value or 0) -> rax = 0 ok, -1 error
;; Fails: -1
DEF_FUNC gen_set_qualname, 16
    test rsi, rsi
    jz .gsq_del
    V_TEST_PTR rsi, rax
    ja .gsq_not_str
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .gsq_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .gsq_not_str
.gsq_ok:
    INCREF rsi
    mov rax, [rdi + PyGenObject.gi_qualname]
    mov [rdi + PyGenObject.gi_qualname], rsi
    test rax, rax
    jz .gsq_done
    mov rdi, rax
    call obj_decref
.gsq_done:
    xor eax, eax
    leave
    ret
.gsq_del:
    SET_EXC exc_TypeError_type, "cannot delete attribute"
    mov rax, -1
    leave
    ret
.gsq_not_str:
    SET_EXC exc_TypeError_type, "__qualname__ must be set to a string object"
    mov rax, -1
    leave
    ret
END_FUNC gen_set_qualname

;; gen_setattr(rdi = PyGenObject*, rsi = name PyStrObject*, rdx = value or 0)
;;   -> rax = 0 ok, -1 error
;; Fails: -1
GSA_SELF  equ 8
GSA_NAME  equ 16
GSA_VAL   equ 24
GSA_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
extern str_data_cmp
extern dict_get_str
extern set_no_attribute_store
DEF_FUNC gen_setattr, GSA_FRAME
    mov [rbp - GSA_SELF], rdi
    mov [rbp - GSA_NAME], rsi
    mov [rbp - GSA_VAL], rdx
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__name__"
    call str_data_cmp
    test eax, eax
    jz .gsa_name
    mov rsi, [rbp - GSA_NAME]
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__qualname__"
    call str_data_cmp
    test eax, eax
    jz .gsa_qualname
    ; Known attribute in tp_dict -> "attribute '<name>' of '<type>' objects is not writable"
    mov rax, [rbp - GSA_SELF]
    mov rax, [rax + PyObject.ob_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .gsa_no_attr
    mov rsi, [rbp - GSA_NAME]
    call dict_get_str
    test rax, rax
    jz .gsa_no_attr
    DECREF_V rax, rcx
    TS_LEA rdi, ts_errbuf
    CSTRING rsi, "attribute '"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - GSA_NAME]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' of '"
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - GSA_SELF]
    mov rcx, [rcx + PyObject.ob_type]
    mov rsi, [rcx + PyTypeObject.tp_name]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' objects is not writable"
    call rbt_append_cstr
    lea rdi, [rel exc_AttributeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    mov rax, -1
    leave
    ret
.gsa_no_attr:
    mov rdi, [rbp - GSA_SELF]
    mov rsi, [rbp - GSA_NAME]
    call set_no_attribute_store
    mov rax, -1
    leave
    ret
.gsa_name:
    mov rdi, [rbp - GSA_SELF]
    mov rsi, [rbp - GSA_VAL]
    call gen_set_name           ; err: propagated directly as tp_setattr's return
    leave
    ret
.gsa_qualname:
    mov rdi, [rbp - GSA_SELF]
    mov rsi, [rbp - GSA_VAL]
    call gen_set_qualname       ; err: propagated directly as tp_setattr's return
    leave
    ret
END_FUNC gen_setattr
