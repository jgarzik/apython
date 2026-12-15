; generator.asm - Generator, coroutine, and async generator object implementation
; Phase 10: suspendable frames via RETURN_GENERATOR / YIELD_VALUE
; Phase 11: async/await — coro_type, async_gen_type, gen_throw

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern bool_true
extern bool_false
extern ap_malloc
extern gc_alloc
extern gc_track
extern gc_dealloc
extern obj_decref
extern obj_incref
extern eval_frame
extern frame_free
extern str_from_cstr
extern type_type
extern ap_strcmp
extern set_exception
extern exc_new
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_StopIteration_type
extern exc_RuntimeError_type
extern exc_GeneratorExit_type
extern exc_StopAsyncIteration_type
extern method_new
extern builtin_func_new
extern exc_set_context

; The awaitables live in asyncgen.asm; these are what this file reaches for.
extern _get_agen_aclose_builtin
extern _get_agen_athrow_builtin
extern _get_agen_asend_builtin
extern agw_dealloc
extern ags_dealloc
extern ags_iter_self
extern ags_iternext
extern agt_iternext

;; gen_init_names(rdi = PyGenObject *gen, rsi = PyFrame *frame) -> void
;; Copy __name__ and __qualname__ from the creating function when present,
;; falling back to the code object's co_name (and leaving gi_qualname NULL
;; for co_qualname fallback).
DEF_FUNC_LOCAL gen_init_names, 16       ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    ; __name__: func->func_name if available, else code->co_name
    xor ecx, ecx
    mov rax, [r12 + PyFrame.func_obj]
    test rax, rax
    jz .gin_code_name
    mov rcx, [rax + PyFuncObject.func_name]
.gin_code_name:
    test rcx, rcx
    jnz .gin_have_name
    mov rax, [r12 + PyFrame.code]
    mov rcx, [rax + PyCodeObject.co_name]
.gin_have_name:
    mov [rbx + PyGenObject.gi_name], rcx
    test rcx, rcx
    jz .gin_qualname
    mov rdi, rcx
    call obj_incref

.gin_qualname:
    mov qword [rbx + PyGenObject.gi_qualname], 0
    mov rax, [r12 + PyFrame.func_obj]
    test rax, rax
    jz .gin_done
    mov rcx, [rax + PyFuncObject.func_qualname]
    test rcx, rcx
    jz .gin_done
    mov [rbx + PyGenObject.gi_qualname], rcx
    mov rdi, rcx
    call obj_incref
.gin_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_init_names

;; ============================================================================
;; gen_new(PyFrame *frame) -> PyGenObject*
;; Create a new generator object that owns the given frame.
;; rdi = frame (ownership transfers to generator)
;; ============================================================================
DEF_FUNC gen_new
    push rbx
    push r12

    mov rbx, rdi               ; rbx = frame

    mov edi, PyGenObject_size
    lea rsi, [rel gen_type]
    call gc_alloc
    mov r12, rax               ; r12 = gen object (ob_ref_local=1, ob_tid and ob_type set)

    mov [r12 + PyGenObject.gi_frame], rbx
    mov [rbx + PyFrame.gen_owner], r12   ; borrowed; frame.clear() needs it
    mov qword [r12 + PyGenObject.gi_running], 0

    ; Copy code from frame and INCREF it
    mov rdx, [rbx + PyFrame.code]
    mov [r12 + PyGenObject.gi_code], rdx
    mov rdi, rdx
    call obj_incref

    mov rdi, r12
    mov rsi, rbx
    call gen_init_names
    mov qword [r12 + PyGenObject.gi_started], 0

    ; gi_return_value = NULL (no return value yet)
    mov qword [r12 + PyGenObject.gi_return_value], 0

    ; The two PEP 525 words, which only an ASYNC generator ever uses.  All
    ; three constructors allocate at PyGenObject_size, so the words are there
    ; for an ordinary generator too -- and gc_alloc does not zero, so leaving
    ; them meant gen_traverse and gen_dealloc read allocator leftovers as an
    ; owned pointer the moment they started consulting the field.
    mov qword [r12 + PyGenObject.ag_hooks_done], 0
    mov qword [r12 + PyGenObject.ag_finalizer], 0
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov qword [r12 + PyGenObject.cr_origin], 0

    mov rdi, r12
    call gc_track

    mov rax, r12               ; return gen object
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_new

;; ============================================================================
;; coro_capture_origin(rdi = caller PyFrame*, rsi = depth) -> rax = tuple or 0
;;
;; Captures up to `depth` (filename, lineno, funcname) tuples walking
;; prev_frame from the caller frame, matching CPython's compute_cr_origin.
;; ============================================================================
CCO_CALLER equ 8
CCO_COUNT  equ 16
CCO_OUTER  equ 24
CCO_CUR    equ 32
CCO_IDX    equ 40
CCO_CODE   equ 48
CCO_LINE   equ 56
CCO_FRAME  equ 64           ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL coro_capture_origin, CCO_FRAME
    mov [rbp - CCO_CALLER], rdi

    ; Count frames up to depth.
    xor ecx, ecx
    mov rax, rdi
.cco_count:
    test rax, rax
    jz .cco_counted
    cmp rcx, rsi
    jge .cco_counted
    inc rcx
    mov rax, [rax + PyFrame.prev_frame]
    jmp .cco_count
.cco_counted:
    mov [rbp - CCO_COUNT], rcx
    mov rdi, rcx
    extern tuple_new
    call tuple_new
    mov [rbp - CCO_OUTER], rax

    mov rax, [rbp - CCO_CALLER]
    mov [rbp - CCO_CUR], rax
    mov qword [rbp - CCO_IDX], 0
.cco_fill:
    mov rcx, [rbp - CCO_IDX]
    cmp rcx, [rbp - CCO_COUNT]
    jge .cco_done

    mov r8, [rbp - CCO_CUR]
    mov rdi, [r8 + PyFrame.code]
    mov [rbp - CCO_CODE], rdi

    ; Resolve line number from disp_ip (or instr_ptr fallback).
    mov rsi, [r8 + PyFrame.disp_ip]
    test rsi, rsi
    jnz .cco_have_ip
    mov rsi, [r8 + PyFrame.instr_ptr]
.cco_have_ip:
    test rsi, rsi
    jz .cco_firstline
    lea rax, [rdi + PyCodeObject.co_code]
    sub rsi, rax
    js .cco_firstline
    shr rsi, 1
    extern code_addr2line
    call code_addr2line
    jmp .cco_pack_line
.cco_firstline:
    mov eax, [rdi + PyCodeObject.co_firstlineno]
.cco_pack_line:
    V_PACK_I64 rax, rcx
    mov [rbp - CCO_LINE], rax

    ; Build 3-tuple (filename, lineno, funcname).
    mov edi, 3
    call tuple_new
    mov r9, [rax + PyTupleObject.ob_item]
    mov r8, [rbp - CCO_CODE]
    mov rcx, [r8 + PyCodeObject.co_filename]
    INCREF rcx
    mov [r9], rcx
    mov rcx, [rbp - CCO_LINE]
    mov [r9 + 8], rcx
    mov rcx, [r8 + PyCodeObject.co_name]
    INCREF rcx
    mov [r9 + 16], rcx

    ; Store into outer tuple.
    mov rdx, [rbp - CCO_OUTER]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov rcx, [rbp - CCO_IDX]
    mov [rdx + rcx*8], rax

    mov r8, [rbp - CCO_CUR]
    mov r8, [r8 + PyFrame.prev_frame]
    mov [rbp - CCO_CUR], r8
    inc qword [rbp - CCO_IDX]
    jmp .cco_fill

.cco_done:
    mov rax, [rbp - CCO_OUTER]
    leave
    ret
END_FUNC coro_capture_origin

;; ============================================================================
;; coro_new(rdi = PyFrame *frame, rsi = caller PyFrame*) -> PyGenObject*
;; Same as gen_new but ob_type = coro_type, plus optional cr_origin capture.
;; ============================================================================
CN_CALLER equ 8
CN_FRAME  equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC coro_new, CN_FRAME
    push rbx
    push r12

    mov rbx, rdi               ; rbx = frame
    mov [rbp - CN_CALLER], rsi ; caller frame for cr_origin

    mov edi, PyGenObject_size
    lea rsi, [rel coro_type]
    call gc_alloc
    mov r12, rax               ; r12 = coro object (ob_ref_local=1, ob_tid and ob_type set)

    mov [r12 + PyGenObject.gi_frame], rbx
    mov [rbx + PyFrame.gen_owner], r12   ; borrowed; frame.clear() needs it
    mov qword [r12 + PyGenObject.gi_running], 0

    ; Copy code from frame and INCREF it
    mov rdx, [rbx + PyFrame.code]
    mov [r12 + PyGenObject.gi_code], rdx
    mov rdi, rdx
    call obj_incref

    mov rdi, r12
    mov rsi, rbx
    call gen_init_names
    mov qword [r12 + PyGenObject.gi_started], 0
    mov qword [r12 + PyGenObject.gi_return_value], 0
    mov qword [r12 + PyGenObject.ag_hooks_done], 0   ; see gen_new
    mov qword [r12 + PyGenObject.ag_finalizer], 0
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov qword [r12 + PyGenObject.cr_origin], 0

    mov rsi, [gs:ThreadState.coroutine_origin_depth]
    test rsi, rsi
    jle .cn_no_origin
    mov rdi, [rbp - CN_CALLER]
    test rdi, rdi
    jz .cn_no_origin
    call coro_capture_origin
    mov [r12 + PyGenObject.cr_origin], rax
.cn_no_origin:

    mov rdi, r12
    call gc_track

    mov rax, r12               ; return coro object
    pop r12
    pop rbx
    leave
    ret
END_FUNC coro_new

;; ============================================================================
;; async_gen_new(PyFrame *frame) -> PyGenObject* (async generator)
;; Same as gen_new but ob_type = async_gen_type.
;; rdi = frame (ownership transfers to async generator)
;; ============================================================================
DEF_FUNC async_gen_new
    push rbx
    push r12

    mov rbx, rdi               ; rbx = frame

    mov edi, PyGenObject_size
    lea rsi, [rel async_gen_type]
    call gc_alloc
    mov r12, rax               ; ob_ref_local=1, ob_tid and ob_type set

    mov [r12 + PyGenObject.gi_frame], rbx
    mov [rbx + PyFrame.gen_owner], r12   ; borrowed; frame.clear() needs it
    mov qword [r12 + PyGenObject.gi_running], 0

    mov rdx, [rbx + PyFrame.code]
    mov [r12 + PyGenObject.gi_code], rdx
    mov rdi, rdx
    call obj_incref

    mov rdi, r12
    mov rsi, rbx
    call gen_init_names
    mov qword [r12 + PyGenObject.gi_return_value], 0
    mov qword [r12 + PyGenObject.ag_hooks_done], 0
    mov qword [r12 + PyGenObject.ag_finalizer], 0
    mov qword [r12 + PyGenObject.gi_started], 0
    mov qword [r12 + PyGenObject.ag_running_async], 0
    mov qword [r12 + PyGenObject.cr_origin], 0

    mov rdi, r12
    call gc_track

    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC async_gen_new

;; ============================================================================
;; gen_iternext(PyGenObject *self) -> rax = Value or NULL
;; Resume the generator. Push None as sent value, call eval_frame.
;; Returns yielded value, or NULL if generator is exhausted.
;; rdi = generator
;; ============================================================================
DEF_FUNC_BARE gen_iternext
    ; Fast single-threaded path: tail-jump directly into eval_frame_gen_next
    ; (avoids double prologue, lock cmpxchg, and redundant ThreadState saves).
    mov rsi, [rdi + PyGenObject.gi_frame]
    test rsi, rsi
    jz gen_iternext_slow
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne gen_iternext_slow
    cmp qword [rdi + PyGenObject.gi_running], 0
    jne gen_iternext_slow
    cmp qword [rsi + PyFrame.exc_state], 0
    jne gen_iternext_slow
    mov rdx, [gs:ThreadState.ts_self]
    mov rax, [rdx + ThreadState.current_exception]
    or rax, [rdx + ThreadState.handled_exception]
    or rax, [rdx + ThreadState.kw_names_pending]
    or rax, [rdx + ThreadState.systrace_any]
    jnz gen_iternext_slow
    cmp byte [rdx + ThreadState.throw_pending], 0
    jne gen_iternext_slow
    extern eval_frame_gen_next
    jmp eval_frame_gen_next
END_FUNC gen_iternext

;; ============================================================================
;; gen_iternext_slow(PyGenObject *self) -> rax = Value or NULL
;; General path for threaded, traced, active-exception, or exhausted resumes.
;; ============================================================================
DEF_FUNC_LOCAL gen_iternext_slow
    push rbx
    push r12

    mov rbx, rdi               ; rbx = generator

    ; Check if generator is exhausted
    mov r12, [rbx + PyGenObject.gi_frame]
    test r12, r12
    jz .exhausted

    ; Claim gi_running (0 -> 1); only use atomic cmpxchg when threaded.
    cmp byte [rel rt_threaded], 0
    jne .claim_mt
    cmp qword [rbx + PyGenObject.gi_running], 0
    jne .running_error
    mov qword [rbx + PyGenObject.gi_running], 1
    jmp .claimed
.claim_mt:
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [rbx + PyGenObject.gi_running], rcx
    jne .running_error
.claimed:
    mov qword [rbx + PyGenObject.gi_started], 1

    ; Push None as the "sent" value onto the frame's value stack
    FRAME_PUSH_NONE r12, rax

    ; Resume execution
    mov rdi, r12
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
    test rax, rax
    jz .gs_gen_raised
    mov [gs:ThreadState.current_exception], rcx    ; takes over the saved reference
    jmp .gs_exc_settled
.gs_gen_raised:
    ; The body raised, and that exception is the result.  The caller's, if it
    ; had one, is ours to drop: the global gave up its reference above.
    add rsp, 8                  ; the scratch pushed before eval_frame
    test rcx, rcx
    jz .gs_exc_pep479
    mov rdi, rcx
    call obj_decref
.gs_exc_pep479:
    mov rdi, rbx
    call gen_pep479_check
    xor eax, eax                ; the result is NULL: the body raised
    jmp .gs_exc_unpadded
.gs_exc_settled:
    add rsp, 8
.gs_exc_unpadded:
    mov r12, rax               ; save return value (Value)

    ; Mark as not running
    mov qword [rbx + PyGenObject.gi_running], 0

    ; Check if generator returned (vs yielded)
    ; If frame->instr_ptr == 0, generator returned (exhausted)
    mov rdi, [rbx + PyGenObject.gi_frame]
    cmp qword [rdi + PyFrame.instr_ptr], 0
    jne .yielded

    ; Generator is exhausted.  Clear gi_frame BEFORE freeing it: frame_free
    ; releases localsplus, and a __del__ down there that touches this
    ; generator must not find gi_frame naming a frame being torn down.
    mov qword [rbx + PyGenObject.gi_frame], 0
    call frame_free

    ; Store return value in gi_return_value (for StopIteration.value)
    mov [rbx + PyGenObject.gi_return_value], r12

    ; Return NULL to signal StopIteration
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.yielded:
    ; Return the yielded value
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.exhausted:
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, coro_type
    jne .exhausted_plain
    SET_EXC exc_RuntimeError_type, "cannot reuse already awaited coroutine"
.exhausted_plain:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.running_error:
    mov rdi, rbx
    call gen_running_error
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_iternext_slow

;; ============================================================================
;; gen_pep479_check(rdi = PyGenObject *gen) -> void
;;
;; PEP 479: if current_exception is a StopIteration (or StopAsyncIteration for
;; an async generator) escaping the frame body, replace it with a RuntimeError
;; chained via __cause__ and __context__.
;; ============================================================================
global gen_pep479_check
DEF_FUNC gen_pep479_check, 8            ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi                        ; gen
    mov r12, [gs:ThreadState.current_exception]
    test r12, r12
    jz .p479_done

    ; Check if async_gen_type
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, async_gen_type
    je .p479_async

    ; gen_type or coro_type: check StopIteration
    extern exc_isinstance
    mov rdi, r12
    lea rsi, [rel exc_StopIteration_type]
    call exc_isinstance                 ; err: static exc type cannot fail
    test eax, eax
    jz .p479_done

    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, coro_type
    je .p479_coro_msg
    CSTRING r13, "generator raised StopIteration"
    jmp .p479_wrap
.p479_coro_msg:
    CSTRING r13, "coroutine raised StopIteration"
    jmp .p479_wrap

.p479_async:
    mov rdi, r12
    lea rsi, [rel exc_StopAsyncIteration_type]
    call exc_isinstance                 ; err: static exc type cannot fail
    test eax, eax
    jnz .p479_async_sai
    mov rdi, r12
    lea rsi, [rel exc_StopIteration_type]
    call exc_isinstance                 ; err: static exc type cannot fail
    test eax, eax
    jz .p479_done
    CSTRING r13, "async generator raised StopIteration"
    jmp .p479_wrap
.p479_async_sai:
    CSTRING r13, "async generator raised StopAsyncIteration"

.p479_wrap:
    ; Create RuntimeError(r13) with __cause__ = __context__ = r12
    mov rdi, r13
    call str_from_cstr
    push rax                            ; msg str (owned)
    sub rsp, 8                          ; 16-align
    lea rdi, [rel exc_RuntimeError_type]
    mov rsi, rax
    call exc_new
    mov r13, rax                        ; new RuntimeError (owned)
    add rsp, 8
    pop rdi
    call obj_decref                     ; release msg str

    ; Set __cause__ = r12 (owned) and __suppress_context__ = 1, plus __context__ = r12
    INCREF r12
    mov [r13 + PyExceptionObject.exc_cause], r12
    mov qword [r13 + PyExceptionObject.exc_suppress], 1
    mov rdi, r13
    mov rsi, r12
    call exc_set_context

    ; Replace current_exception with r13 (drops old owned ref on r12)
    mov [gs:ThreadState.current_exception], r13
    mov rdi, r12
    call obj_decref

.p479_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_pep479_check

;; gen_ignored_exit_error(rdi = PyGenObject *gen) -> void (sets RuntimeError)
DEF_FUNC_LOCAL gen_ignored_exit_error
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, coro_type
    je .gie_coro
    IS_TYPE rax, async_gen_type
    je .gie_agen
    SET_EXC exc_RuntimeError_type, "generator ignored GeneratorExit"
    leave
    ret
.gie_coro:
    SET_EXC exc_RuntimeError_type, "coroutine ignored GeneratorExit"
    leave
    ret
.gie_agen:
    SET_EXC exc_RuntimeError_type, "async generator ignored GeneratorExit"
    leave
    ret
END_FUNC gen_ignored_exit_error

;; gen_running_error(self) -> NULL with ValueError pending
DEF_FUNC_LOCAL gen_running_error
    mov rax, [rdi + PyObject.ob_type]
    CSTRING rsi, "generator already executing"
    lea rcx, [rel coro_type]
    cmp rax, rcx
    jne .async
    CSTRING rsi, "coroutine already executing"
    jmp .raise
.async:
    lea rcx, [rel async_gen_type]
    cmp rax, rcx
    jne .raise
    CSTRING rsi, "async generator already executing"
.raise:
    lea rdi, [rel exc_ValueError_type]
    call set_exception
    leave
    ret
END_FUNC gen_running_error

;; ============================================================================
;; async_gen_init_hooks(rdi = an async generator) -> nothing
;;
;; PEP 525's firstiter, fired once per generator, and the finalizer snapshotted
;; beside it.  Anything the hook raises is left pending: the caller is building
;; an asend wrapper and has no way to report, and CPython's own
;; async_gen_init_hooks propagates it from the same place.
;; ============================================================================
AGIH_GEN   equ 8
AGIH_FRAME equ 16           ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL async_gen_init_hooks, AGIH_FRAME
    cmp qword [rdi + PyGenObject.ag_hooks_done], 0
    jne .agih_done
    mov qword [rdi + PyGenObject.ag_hooks_done], 1
    mov [rbp - AGIH_GEN], rdi

    mov rax, [gs:ThreadState.asyncgen_finalizer_hook]
    test rax, rax
    jz .agih_no_final
    mov [rdi + PyGenObject.ag_finalizer], rax
    mov rdi, rax
    call obj_incref
.agih_no_final:

    mov rax, [gs:ThreadState.asyncgen_firstiter_hook]
    test rax, rax
    jz .agih_done
    sub rsp, 16
    mov rcx, [rbp - AGIH_GEN]
    mov [rsp], rcx
    mov rdi, rax
    mov rsi, rsp
    mov edx, 1
    extern obj_call_n
    call obj_call_n
    add rsp, 16
    ERR_NULL .agih_done
    DECREF_V rax, rcx
.agih_done:
    leave
    ret
END_FUNC async_gen_init_hooks

;; ============================================================================
;; async_gen_iternext(PyGenObject *self) -> Value (AsyncGenASend wrapper)
;; Called by GET_ANEXT. Creates an AsyncGenASend wrapper that, when iterated
;; by SEND, actually resumes the async generator.
;; rdi = async generator
;; Returns: owned (AsyncGenASend* in rax)
;; ============================================================================


DEF_FUNC async_gen_iternext, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi               ; rbx = async generator

    ; PEP 525: the first time an async generator is used, the event loop's
    ; firstiter hook is told about it -- that is how asyncio builds the set
    ; shutdown_asyncgens() closes -- and the finalizer in force at that moment
    ; is kept on the generator, so one collected later is still closed by the
    ; loop that started it.
    call async_gen_init_hooks

    ; Allocate AsyncGenASend wrapper
    mov edi, AsyncGenASend_size
    call ap_malloc
    ; rax = wrapper

    INIT_OBJ_RC rax
    lea rcx, [rel async_gen_asend_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + AsyncGenASend.ags_gen], rbx
    mov dword [rax + AsyncGenASend.ags_state], 0   ; initial
    mov dword [rax + AsyncGenASend.ags_aclose], 0  ; athrow's flag too
    mov qword [rax + AsyncGenASend.ags_sendval], 0 ; resume with None
    mov dword [rax + AsyncGenASend.ags_started], 0 ; athrow's flag
    mov qword [rax + AsyncGenASend.gi_return_value], 0

    ; INCREF the async generator (wrapper holds a ref)
    INCREF rbx

    pop rbx
    leave
    ret
END_FUNC async_gen_iternext



;; ============================================================================
;; gen_dealloc(PyObject *self)
;; Free generator: free frame if still held, DECREF code.
;; ============================================================================

;; ============================================================================
;; gen_dealloc_close(rdi = a generator with a live, suspended frame) -> void
;;
;; gen_close, minus the two arms that leave through the unwinder.  A dealloc
;; is called from arbitrary depth -- including from inside
;; eval_exception_unwind's own release loop -- and unwinding from there
;; abandons a C stack that is in the middle of something.  So a cleanup that
;; raises leaves its exception pending for gen_dealloc to report, the way
;; instance_dealloc reports one from __del__, and nothing jumps.
;; ============================================================================
GDC_GEN   equ 8
GDC_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL gen_dealloc_close, GDC_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - GDC_GEN], rbx

    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .gdc_free

    mov rdi, rbx
    lea rsi, [rel exc_GeneratorExit_type]
    call gen_throw
    test rax, rax
    jz .gdc_settle

    ; It yielded instead of finishing.  Python reports that; here it is
    ; recorded rather than raised, because there is nowhere to raise to.
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rdi, rbx
    call gen_ignored_exit_error
    ; Attach a traceback frame for the active Python caller so unraisablehook
    ; receives a non-None exc_traceback matching CPython.
    mov rcx, [gs:ThreadState.eval_saved_r12]
    test rcx, rcx
    jz .gdc_free
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .gdc_free
    mov rsi, [rcx + PyFrame.code]
    test rsi, rsi
    jz .gdc_free
    mov rax, [rcx + PyFrame.disp_ip]
    test rax, rax
    jz .gdc_tb_zero
    lea rdx, [rsi + PyCodeObject.co_code]
    sub rax, rdx
    mov rdx, rax
    jmp .gdc_tb_call
.gdc_tb_zero:
    xor edx, edx
.gdc_tb_call:
    extern traceback_here
    call traceback_here
    jmp .gdc_free

.gdc_settle:
    ; GeneratorExit and StopIteration on the way out are the expected
    ; outcomes; anything else is left pending for the caller to report.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .gdc_free
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, exc_GeneratorExit_type
    je .gdc_swallow
    lea rdx, [rel exc_StopIteration_type]
    cmp rcx, rdx
    jne .gdc_free
.gdc_swallow:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.gdc_free:
    mov rbx, [rbp - GDC_GEN]
    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .gdc_done
    mov qword [rbx + PyGenObject.gi_frame], 0
    call frame_free
.gdc_done:
    pop rbx
    leave
    ret
END_FUNC gen_dealloc_close

;; ============================================================================
;; coro_warn_never_awaited(rdi = PyGenObject* coro) -> void
;;
;; Mirrors CPython's _PyErr_WarnUnawaitedCoroutine:
;;   1. Calls warnings._warn_unawaited_coroutine(coro) when available.
;;   2. If that raises RuntimeWarning (e.g. -Werror), prints it as unraisable
;;      and skips the fallback. If it raises anything else (broken hook),
;;      prints it as unraisable with coro as the object and runs the fallback.
;;   3. Fallback formats "coroutine '<qualname>' was never awaited" and emits
;;      RuntimeWarning, printing unraisable if that raises.
;; Always leaves current_exception clear.
;; ============================================================================
CWNA_CORO   equ 8
CWNA_KW     equ 16
CWNA_WARNED equ 24
CWNA_MOD    equ 32
CWNA_FN     equ 40
CWNA_TMP    equ 48
CWNA_ARG    equ 56
CWNA_BUF    equ 320         ; 256-byte message buffer at [rbp-320 .. rbp-64)
CWNA_FRAME  equ 320         ; + 0 pushes = 320, 16-aligned
global coro_warn_never_awaited
DEF_FUNC coro_warn_never_awaited, CWNA_FRAME
    mov [rbp - CWNA_CORO], rdi
    mov qword [rbp - CWNA_WARNED], 0

    ; Park pending keyword names while importing/calling warnings.
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - CWNA_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    ; Try warnings._warn_unawaited_coroutine(coro).
    CSTRING rdi, "warnings"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov [rbp - CWNA_TMP], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    extern import_module
    call import_module          ; err: checked below after releasing name
    mov [rbp - CWNA_MOD], rax
    mov rdi, [rbp - CWNA_TMP]
    call obj_decref
    mov rax, [rbp - CWNA_MOD]
    test rax, rax
    jz .cwna_check_exc

    CSTRING rdi, "_warn_unawaited_coroutine"
    call str_from_cstr_heap
    mov [rbp - CWNA_TMP], rax
    mov rdi, [rbp - CWNA_MOD]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: checked below after cleanup
    mov [rbp - CWNA_FN], rax
    mov rdi, [rbp - CWNA_TMP]
    call obj_decref
    mov rdi, [rbp - CWNA_MOD]
    call obj_decref

    mov rdi, [rbp - CWNA_FN]
    test rdi, rdi
    jz .cwna_check_exc

    mov rax, [rbp - CWNA_CORO]
    mov [rbp - CWNA_ARG], rax
    lea rsi, [rbp - CWNA_ARG]
    mov edx, 1
    call obj_call_n             ; err: tested below
    mov [rbp - CWNA_TMP], rax
    mov rdi, [rbp - CWNA_FN]
    DECREF_V rdi, rcx

    mov rax, [rbp - CWNA_TMP]
    test rax, rax
    jz .cwna_call_raised
    mov qword [rbp - CWNA_WARNED], 1
    XDECREF_V rax, rcx
    jmp .cwna_check_exc

.cwna_call_raised:
    ; If warnings converted the warning into RuntimeWarning, we warned.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .cwna_check_exc
    mov rdi, [rax + PyObject.ob_type]
    extern exc_RuntimeWarning_type
    lea rsi, [rel exc_RuntimeWarning_type]
    call type_is_subtype
    test eax, eax
    jz .cwna_check_exc
    mov qword [rbp - CWNA_WARNED], 1

.cwna_check_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .cwna_maybe_fallback
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbp - CWNA_TMP], rdi
    mov rsi, [rbp - CWNA_CORO]
    call traceback_print_unraisable
    mov rdi, [rbp - CWNA_TMP]
    call obj_decref

.cwna_maybe_fallback:
    cmp qword [rbp - CWNA_WARNED], 0
    jne .cwna_done

    ; Fallback: choose gi_qualname, co_qualname, co_name, gi_name, or "coroutine".
    mov rdi, [rbp - CWNA_CORO]
    mov rsi, [rdi + PyGenObject.gi_qualname]
    test rsi, rsi
    jnz .cwna_have_str
    mov r8, [rdi + PyGenObject.gi_code]
    xor esi, esi
    test r8, r8
    jz .cwna_try_giname
    mov rsi, [r8 + PyCodeObject.co_qualname]
    test rsi, rsi
    jnz .cwna_have_str
    mov rsi, [r8 + PyCodeObject.co_name]
    test rsi, rsi
    jnz .cwna_have_str
.cwna_try_giname:
    mov rsi, [rdi + PyGenObject.gi_name]
.cwna_have_str:
    lea r9, [rel cwna_fallback]
    test rsi, rsi
    jz .cwna_fmt
    lea r9, [rsi + PyStrObject.data]
.cwna_fmt:
    lea rdi, [rbp - CWNA_BUF]
    lea rsi, [rel cwna_prefix]
    xor ecx, ecx
.cwna_p:
    movzx eax, byte [rsi]
    test al, al
    jz .cwna_name
    mov [rdi + rcx], al
    inc rsi
    inc rcx
    jmp .cwna_p
.cwna_name:
    mov rsi, r9
.cwna_n:
    cmp rcx, 220
    jae .cwna_suf
    movzx eax, byte [rsi]
    test al, al
    jz .cwna_suf
    mov [rdi + rcx], al
    inc rsi
    inc rcx
    jmp .cwna_n
.cwna_suf:
    lea rsi, [rel cwna_suffix]
.cwna_s:
    movzx eax, byte [rsi]
    mov [rdi + rcx], al
    test al, al
    jz .cwna_warn
    inc rsi
    inc rcx
    jmp .cwna_s
.cwna_warn:
    extern runtime_warn
    call runtime_warn
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .cwna_done
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbp - CWNA_TMP], rdi
    mov rsi, [rbp - CWNA_CORO]
    call traceback_print_unraisable
    mov rdi, [rbp - CWNA_TMP]
    call obj_decref

.cwna_done:
    mov rax, [rbp - CWNA_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    leave
    ret
END_FUNC coro_warn_never_awaited

section .rodata
cwna_prefix:   db "coroutine '", 0
cwna_suffix:   db "' was never awaited", 0
cwna_fallback: db "coroutine", 0
section .text

GD_EXC   equ 8
GD_UNR   equ 16             ; the unraisable exception, across its report
GD_FRAME equ 32             ; + 2 pushes = 48, 16-aligned
;; ============================================================================
;; gen_gc_finalize(rdi = PyGenObject*) -> nothing
;; PEP 442 finalizer called by GC Phase 4.5 before tp_clear: closes a
;; suspended generator/coroutine (running its try/finally) or warns on an
;; unawaited coroutine.
;; ============================================================================
global gen_gc_finalize
DEF_FUNC gen_gc_finalize, 16            ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .ggf_done
    cmp qword [rbx + PyGenObject.gi_started], 0
    jne .ggf_susp
    lea rax, [rel coro_type]
    cmp [rbx + PyObject.ob_type], rax
    jne .ggf_done
    DUNDER_EXC_SAVE r12
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rbx
    call coro_warn_never_awaited
    jmp .ggf_after
.ggf_susp:
    cmp qword [rdi + PyFrame.instr_ptr], 0
    je .ggf_done
    DUNDER_EXC_SAVE r12
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rbx
    call gen_dealloc_close
.ggf_after:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ggf_restore
    mov qword [gs:ThreadState.current_exception], 0
    push rdi
    sub rsp, 8
    mov rsi, rbx
    extern traceback_print_unraisable
    call traceback_print_unraisable
    add rsp, 8
    pop rdi
    call obj_decref
.ggf_restore:
    mov [gs:ThreadState.current_exception], r12
.ggf_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_gc_finalize

;; gen_dealloc(rdi = PyGenObject*) -> void
DEF_FUNC gen_dealloc, GD_FRAME
    push rbx
    push r12

    mov rbx, rdi
    extern rt_shutdown_done
    cmp byte [rel rt_shutdown_done], 0
    jne .gd_just_free
    test qword [rbx - GC_HEAD_SIZE + PyGC_Head.gc_prev], GC_PREV_MASK_FINALIZED
    jnz .gd_just_free

    ; A generator suspended inside a try/finally has cleanup still to run, and
    ; CPython runs it when the generator is collected.  Doing it here means
    ; running Python inside a dealloc, which needs three things:
    ;
    ;   - a resurrection bump, because the cleanup can take and drop
    ;     references to the generator and would otherwise re-enter this at
    ;     refcount 0;
    ;   - the pending exception saved and put back, because a dealloc runs at
    ;     arbitrary points -- including in the middle of somebody else's raise
    ;     -- and the close both reads and clears current_exception;
    ;   - and nothing that unwinds, which is what gen_dealloc_close is for.
    ;
    ; A generator/coroutine with gi_frame != 0 and gi_started == 0 was never
    ; started (op_return_generator already stored the post-RETURN_GENERATOR IP
    ; in instr_ptr, so instr_ptr alone cannot distinguish never-started from
    ; suspended).  Coroutines destroyed without ever being awaited or closed
    ; emit RuntimeWarning("coroutine '<qualname>' was never awaited"), matching
    ; CPython's gen_finalize.
    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .no_frame
    cmp qword [rbx + PyGenObject.gi_started], 0
    jne .gd_check_suspended
    IS_OBJ_TYPE rbx, coro_type
    jne .gd_just_free
    mov rdi, rbx
    extern gc_mark_finalized
    call gc_mark_finalized
    test eax, eax
    jnz .gd_just_free
    INCREF rbx
    DUNDER_EXC_SAVE r12
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rbx
    call coro_warn_never_awaited
    jmp .gd_closed

.gd_check_suspended:
    cmp qword [rdi + PyFrame.instr_ptr], 0
    je .gd_just_free
    mov rdi, rbx
    call gc_mark_finalized
    test eax, eax
    jnz .gd_just_free
    INCREF rbx
    ; Move any pending exception out of current_exception for the duration of
    ; cleanup (transferring ownership to r12 without adding an extra ref);
    ; .gd_close_done restores the same reference afterward.
    DUNDER_EXC_SAVE r12
    mov qword [gs:ThreadState.current_exception], 0

    ; An async generator with a finalizer is HANDED OVER rather than closed.
    ; Closing it here would run its `await`s with no loop to run them on;
    ; the hook exists so that the loop which started the generator schedules
    ; an aclose of its own, and CPython's gen_finalize makes the same choice.
    ; Only an async generator ever has this field set.
    cmp qword [rbx + PyGenObject.ag_finalizer], 0
    jne .gd_hand_over

    mov rdi, rbx
    call gen_dealloc_close
    jmp .gd_closed

.gd_hand_over:
    mov rdi, rbx
    call async_gen_call_finalizer
.gd_closed:

    ; Anything the cleanup raised is reported and dropped, as an exception
    ; from __del__ is: there is no caller left to hand it to.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .gd_close_done
    mov qword [gs:ThreadState.current_exception], 0
    ; Print the full unraisable report (generator repr and traceback), matching CPython.
    mov [rbp - GD_UNR], rdi
    mov rsi, rbx
    call traceback_print_unraisable
    mov rdi, [rbp - GD_UNR]
    call obj_decref
.gd_close_done:
    ; Put back the exception taken out above, reference and all.
    mov [gs:ThreadState.current_exception], r12
    mov rdi, rbx
    extern obj_decref_no_dealloc
    call obj_decref_no_dealloc
    test eax, eax
    jnz .gd_resurrected         ; someone kept it: free nothing

.gd_just_free:
    ; Free the frame if the close did not.
    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .no_frame
    mov qword [rbx + PyGenObject.gi_frame], 0
    call frame_free
.no_frame:

    ; XDECREF gi_return_value
    mov rdi, [rbx + PyGenObject.gi_return_value]
    XDECREF_V rdi, rsi

    ; DECREF code object
    mov rdi, [rbx + PyGenObject.gi_code]
    call obj_decref

    ; DECREF gi_name and gi_qualname if set
    mov rdi, [rbx + PyGenObject.gi_name]
    test rdi, rdi
    jz .gd_no_name
    mov qword [rbx + PyGenObject.gi_name], 0
    call obj_decref
.gd_no_name:
    mov rdi, [rbx + PyGenObject.gi_qualname]
    test rdi, rdi
    jz .gd_no_qualname
    mov qword [rbx + PyGenObject.gi_qualname], 0
    call obj_decref
.gd_no_qualname:

    ; The snapshotted finalizer, if it was never handed over -- a generator
    ; that ran to the end keeps one and is freed without ever consulting it.
    ; Owned since firstiter, and released by nobody until now: five started and
    ; dropped generators took their finalizer's refcount from 3 to 8.
    mov rdi, [rbx + PyGenObject.ag_finalizer]
    test rdi, rdi
    jz .gd_no_final
    mov qword [rbx + PyGenObject.ag_finalizer], 0
    call obj_decref
.gd_no_final:
    mov rdi, [rbx + PyGenObject.cr_origin]
    test rdi, rdi
    jz .gd_no_origin
    mov qword [rbx + PyGenObject.cr_origin], 0
    call obj_decref
.gd_no_origin:

    ; Free self (GC-aware)
    mov rdi, rbx
    call gc_dealloc

    pop r12
    pop rbx
    leave
    ret

.gd_resurrected:
    ; The cleanup, or the finalizer hook, took a reference to the generator and
    ; still holds it.  Nothing here may be freed -- and it goes back into the
    ; collector's lists, because obj_dealloc untracked it on the way in and a
    ; cycle through a live object the collector cannot see is a leak.
    mov rdi, rbx
    call gc_track
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_dealloc

;; ============================================================================
;; gen_method_del(rdi = args, rsi = nargs) -> rax = None or 0
;; __del__() slot wrapper for generator, coroutine, and async_generator.
;; Mirrors gen_dealloc's finalization logic without freeing the object.
;; Fails: 0
;; ============================================================================
GMD_UNR   equ 8
GMD_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
global gen_method_del
DEF_FUNC gen_method_del, GMD_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "__del__() takes no keyword arguments", .gmd_fail
    mov rbx, [rdi + ARG0]

    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .gmd_none
    cmp qword [rbx + PyGenObject.gi_started], 0
    jne .gmd_check_suspended
    IS_OBJ_TYPE rbx, coro_type
    jne .gmd_none
    DUNDER_EXC_SAVE r12
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rbx
    call coro_warn_never_awaited
    jmp .gmd_finish

.gmd_check_suspended:
    cmp qword [rdi + PyFrame.instr_ptr], 0
    je .gmd_none
    DUNDER_EXC_SAVE r12
    mov qword [gs:ThreadState.current_exception], 0
    cmp qword [rbx + PyGenObject.ag_finalizer], 0
    jne .gmd_hand_over
    mov rdi, rbx
    call gen_dealloc_close
    jmp .gmd_finish
.gmd_hand_over:
    mov rdi, rbx
    call async_gen_call_finalizer
.gmd_finish:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .gmd_restore
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbp - GMD_UNR], rdi
    mov rsi, rbx
    call traceback_print_unraisable
    mov rdi, [rbp - GMD_UNR]
    call obj_decref
.gmd_restore:
    mov [gs:ThreadState.current_exception], r12
.gmd_none:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.gmd_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_method_del

;; async_gen_call_finalizer(rdi = async generator) -> void
;; Takes the snapshotted hook before calling Python. The caller owns a
;; reference to the generator and saves and reports exceptions.
AGF_GEN   equ 8
AGF_HOOK  equ 16
AGF_FRAME equ 16
DEF_FUNC async_gen_call_finalizer, AGF_FRAME
    mov [rbp - AGF_GEN], rdi
    mov rax, [rdi + PyGenObject.ag_finalizer]
    mov [rbp - AGF_HOOK], rax
    mov qword [rdi + PyGenObject.ag_finalizer], 0
    mov rdi, rax
    lea rsi, [rbp - AGF_GEN]
    mov edx, 1
    call obj_call_n
    ERR_NULL .release
    DECREF_V rax, rcx
.release:
    mov rdi, [rbp - AGF_HOOK]
    call obj_decref
    leave
    ret
END_FUNC async_gen_call_finalizer

;; ============================================================================
;; gen_iter_self(PyObject *self) -> self with INCREF
;; tp_iter for generator: return self
;; ============================================================================
DEF_FUNC_BARE gen_iter_self
    INCREF rdi
    mov rax, rdi
    ret
END_FUNC gen_iter_self

;; ============================================================================
;; gen_repr / coro_repr / async_gen_repr (PyObject *self) -> PyStrObject*
;;
;; "<generator object NAME at 0x...>", using the code object's qualified name
;; (e.g. "<genexpr>" for a generator expression or the function's qualname).
;; ============================================================================
GRP_KIND  equ 8
GRP_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL gen_repr_kind, GRP_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - GRP_KIND], rsi
    mov rax, [rbx + PyGenObject.gi_code]
    test rax, rax
    jz .grp_gi_name
    mov rax, [rax + PyCodeObject.co_qualname]
    test rax, rax
    jnz .grp_have_name
.grp_gi_name:
    mov rax, [rbx + PyGenObject.gi_name]
    test rax, rax
    jz .grp_no_name
.grp_have_name:
    lea rdx, [rax + PyStrObject.data]
    jmp .grp_build
.grp_no_name:
    xor edx, edx
.grp_build:
    mov rdi, rbx
    mov rsi, [rbp - GRP_KIND]
    extern obj_repr_named_at
    call obj_repr_named_at
    pop rbx
    leave
    ret
END_FUNC gen_repr_kind

;; gen_repr(rdi = PyGenObject*) -> rax = PyStrObject*
DEF_FUNC_BARE gen_repr
    lea rsi, [rel gen_repr_str]
    jmp gen_repr_kind
END_FUNC gen_repr

;; coro_repr(rdi = PyGenObject*) -> rax = PyStrObject*
DEF_FUNC_BARE_LOCAL coro_repr
    lea rsi, [rel coro_repr_str]
    jmp gen_repr_kind
END_FUNC coro_repr

;; async_gen_repr(rdi = PyGenObject*) -> rax = PyStrObject*
DEF_FUNC_BARE async_gen_repr
    lea rsi, [rel async_gen_repr_str]
    jmp gen_repr_kind
END_FUNC async_gen_repr

;; ============================================================================
;; gen_send(PyGenObject *gen, PyObject *value) -> PyObject*
;; Resume generator with a sent value. Returns yielded value or NULL.
;; rdi = generator, rsi = value to send
;; ============================================================================
DEF_FUNC gen_send
    ; rdi = generator, rsi = sent Value
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi               ; rbx = generator
    mov r13, rsi               ; r13 = value to send (Value)

    ; Check if generator is exhausted
    mov r12, [rbx + PyGenObject.gi_frame]
    test r12, r12
    jz .gs_exhausted

    ; Sending non-None to a just-started generator or coroutine is a TypeError.
    cmp qword [rbx + PyGenObject.gi_started], 0
    jne .gs_started_ok
    LOAD_NONE rax
    cmp r13, rax
    jne .gs_just_started_err
.gs_started_ok:

    ; Claim gi_running (0 -> 1); only use atomic cmpxchg when threaded.
    cmp byte [rel rt_threaded], 0
    jne .gs_claim_mt
    cmp qword [rbx + PyGenObject.gi_running], 0
    jne .gs_error
    mov qword [rbx + PyGenObject.gi_running], 1
    jmp .gs_claimed
.gs_claim_mt:
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [rbx + PyGenObject.gi_running], rcx
    jne .gs_error
.gs_claimed:
    mov qword [rbx + PyGenObject.gi_started], 1

    ; INCREF the sent Value
    INCREF_V r13, r14

    ; Push the sent Value onto the frame's value stack
    FRAME_PUSH_VALUE r12, r13, rax

    ; Resume execution
    mov rdi, r12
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
    ; If the generator body raised, keep that exception active rather than
    ; overwriting it with the caller's saved exception.
    test rax, rax
    jz .gsend_raised
    mov [gs:ThreadState.current_exception], rcx
    jmp .gsend_settled
.gsend_raised:
    add rsp, 8                  ; the scratch pushed before eval_frame
    test rcx, rcx
    jz .gsend_pep479
    mov rdi, rcx
    call obj_decref
.gsend_pep479:
    mov rdi, rbx
    call gen_pep479_check
    xor eax, eax                ; the result is NULL: the body raised
    jmp .gsend_unpadded
.gsend_settled:
    add rsp, 8
.gsend_unpadded:
    mov r12, rax               ; save return Value

    ; Mark as not running
    mov qword [rbx + PyGenObject.gi_running], 0

    ; Check if exhausted
    mov rdi, [rbx + PyGenObject.gi_frame]
    cmp qword [rdi + PyFrame.instr_ptr], 0
    jne .gs_yielded

    ; Exhausted.  Clear before freeing, as gen_iternext does.
    mov qword [rbx + PyGenObject.gi_frame], 0
    call frame_free

    ; Store return value in gi_return_value (for StopIteration.value)
    mov [rbx + PyGenObject.gi_return_value], r12

    ; Return NULL to signal StopIteration
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gs_yielded:
    mov rax, r12
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gs_exhausted:
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, coro_type
    jne .gs_exhausted_plain
    SET_EXC exc_RuntimeError_type, "cannot reuse already awaited coroutine"
.gs_exhausted_plain:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gs_just_started_err:
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, coro_type
    je .gs_just_started_coro
    SET_EXC exc_TypeError_type, "can't send non-None value to a just-started generator"
    jmp .gs_just_started_ret
.gs_just_started_coro:
    SET_EXC exc_TypeError_type, "can't send non-None value to a just-started coroutine"
.gs_just_started_ret:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gs_error:
    mov rdi, rbx
    call gen_running_error
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_send

;; ============================================================================
;; gt_is_generator_exit(rdi = throw()'s argument, a class or an instance)
;;   -> eax = 1 when it is GeneratorExit or a subclass of it
;;
;; close() reaches gen_throw with the class; a program may throw an instance.
;; Both have to answer yes, because it is what decides whether a sub-iterator
;; is closed or thrown into.
;; ============================================================================
DEF_FUNC_LOCAL gt_is_generator_exit
    V_TEST_PTR rdi, rax
    ja .gige_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, exc_metatype
    je .gige_class
    IS_TYPE rax, user_type_metatype
    je .gige_class
    IS_TYPE rax, type_type
    je .gige_class
    mov rdi, rax                ; an instance: ask about its type
.gige_class:
    lea rsi, [rel exc_GeneratorExit_type]
    extern type_is_subtype
    call type_is_subtype
    leave
    ret
.gige_no:
    xor eax, eax
    leave
    ret
END_FUNC gt_is_generator_exit

;; ============================================================================
;; gt_throw_by_name(rdi = the sub-iterator, rsi = the exception, class or
;;                  instance) -> rax/edx = what its throw answered, or 0
;;
;; PEP 380's fallback for a sub-iterator that is not a generator: look for a
;; `throw` method and call it.  Not having one is allowed and means the
;; exception is raised in the delegating generator instead, which is what the
;; 0/0 answer here asks the caller to do -- so it is told apart from a throw
;; that RAISED by whether anything is pending.
;; ============================================================================
GTBN_IT   equ 8
GTBN_EXC  equ 16
GTBN_TMP  equ 24
GTBN_FRAME equ 32           ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL gt_throw_by_name, GTBN_FRAME
    mov [rbp - GTBN_IT], rdi
    mov [rbp - GTBN_EXC], rsi
    CSTRING rdi, "throw"
    call str_from_cstr_heap
    test rax, rax
    jz .gtbn_none
    mov [rbp - GTBN_TMP], rax
    mov rdi, [rbp - GTBN_IT]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - GTBN_IT], rax
    mov rdi, [rbp - GTBN_TMP]
    call obj_decref
    cmp qword [rbp - GTBN_IT], 0
    je .gtbn_absent
    mov rdi, [rbp - GTBN_IT]
    lea rsi, [rbp - GTBN_EXC]       ; the one-Value argument array
    mov edx, 1
    call obj_call_n             ; err: .gtbn_raised, below
    mov [rbp - GTBN_TMP], rax
    mov rdi, [rbp - GTBN_IT]
    DECREF_V rdi, rcx               ; the bound method, or whatever `throw` is
    mov rax, [rbp - GTBN_TMP]
    test rax, rax
    jz .gtbn_raised
    xor ecx, ecx
    leave
    ret

.gtbn_raised:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    leave
    ret

.gtbn_absent:
    ; No throw at all is not an error, but any non-AttributeError raised by
    ; __getattr__ must propagate out of throw() rather than being treated as a
    ; missing attribute.
    cmp qword [gs:ThreadState.current_exception], 0
    je .gtbn_none
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .gtbn_raised
    mov qword [gs:ThreadState.attr_error_pending], 0
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.gtbn_none:
    xor eax, eax
    xor edx, edx
    mov ecx, 1
    leave
    ret
END_FUNC gt_throw_by_name

;; ============================================================================
;; gen_throw(PyGenObject *gen, PyObject *exc_type) -> Value
;; Throw an exception into a generator/coroutine.
;; If gi_frame == NULL → re-raise (generator exhausted).
;; Sets current_exception, pushes dummy value onto frame stack,
;; resumes eval_frame → exception unwind finds handler or propagates.
;; On yield: return yielded value. On exhaustion: return NULL.
;; rdi = generator, rsi = exc_type (PyTypeObject*)
;; ============================================================================
GT_SAVED_EXC equ 24    ; the caller's pending exception, put aside
GT_YF        equ 32    ; the sub-iterator, when this is a delegation
GT_SAVED_F   equ 40    ; caller's eval_saved_r12 across delegation
GT_FRAME equ 56            ; + 3 pushes = 80, 16-aligned
DEF_FUNC gen_throw, GT_FRAME
    push rbx
    push r12
    push r13

    mov rbx, rdi               ; rbx = generator
    mov r12, rsi               ; r12 = exc_type

    ; Check if generator is exhausted
    mov r13, [rbx + PyGenObject.gi_frame]
    test r13, r13
    jz .gt_exhausted

    ; Atomically claim gi_running (0 -> 1) before delegating or throwing
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [rbx + PyGenObject.gi_running], rcx
    jne .gt_error

    ; The caller's pending exception is put aside rather than released: it
    ; belongs to the caller, and DECREFing it here freed an exception that was
    ; still being handled out there.  Before the delegation below, because the
    ; sub-iterator's throw runs arbitrary code.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - GT_SAVED_EXC], rax

    ; --- PEP 380: a `yield from` throws into the SUB-iterator first --------
    mov rdi, rbx
    call gen_yf_claimed
    mov [rbp - GT_YF], rax
    test rax, rax
    jz .gt_local
    ; A delegate can re-enter the parent, directly or through another
    ; yield from. Keep the parent running and linked onto eval_saved_r12
    ; until the delegation returns so traceback.extract_stack() sees the full
    ; chain.
    mov qword [rbx + PyGenObject.gi_running], 1
    mov rax, [gs:ThreadState.eval_saved_r12]
    mov [rbp - GT_SAVED_F], rax
    mov [r13 + PyFrame.prev_frame], rax
    mov [gs:ThreadState.eval_saved_r12], r13

    ; GeneratorExit is the exception: the child is CLOSED rather than thrown
    ; into, so its `except GeneratorExit` sees its own close.  That is
    ; CPython's close_on_genexit, and gen_close reaches here through it.
    mov rdi, r12
    call gt_is_generator_exit
    test eax, eax
    jz .gt_forward
    mov rdi, [rbp - GT_YF]
    call gen_close_iter
    test eax, eax
    jz .gt_unlink_local
    ; The child's cleanup raised.  CPython resumes this generator with THAT
    ; pending rather than raising GeneratorExit over the top of it, so an
    ; outer `finally` sees what actually went wrong.
    jmp .gt_unlink_resume

.gt_forward:
    mov rax, [rbp - GT_YF]
    V_TEST_PTR rax, rcx
    ja .gt_unlink_local             ; an immediate has no throw
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, gen_type
    je .gt_forward_gen
    IS_TYPE rcx, coro_type
    je .gt_forward_gen
    lea rdx, [rel async_gen_type]
    cmp rcx, rdx
    je .gt_forward_gen
    ; Anything else answers a `throw` method, or does not -- `yield from
    ; [1,2,3]` delegates to a list iterator, which has none, and then the
    ; exception is raised here as though there were no delegation at all.
    mov rdi, rax
    mov rsi, r12
    call gt_throw_by_name
    test ecx, ecx
    jnz .gt_unlink_local        ; no throw method: raise it here instead
    jmp .gt_child_done

.gt_forward_gen:
    mov rdi, [rbp - GT_YF]
    mov rsi, r12
    call gen_throw

.gt_child_done:
    mov rcx, [rbp - GT_SAVED_F]
    mov [gs:ThreadState.eval_saved_r12], rcx
    mov qword [r13 + PyFrame.prev_frame], 0
    mov qword [rbx + PyGenObject.gi_running], 0
    test rax, rax
    jz .gt_child_finished
    ; The child yielded, so this generator is still suspended at the same
    ; `yield from` and that value is its answer.
    mov rcx, [rbp - GT_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gt_unlink_local:
    mov rcx, [rbp - GT_SAVED_F]
    mov [gs:ThreadState.eval_saved_r12], rcx
    mov qword [r13 + PyFrame.prev_frame], 0
    jmp .gt_local

.gt_unlink_resume:
    mov rcx, [rbp - GT_SAVED_F]
    mov [gs:ThreadState.eval_saved_r12], rcx
    mov qword [r13 + PyFrame.prev_frame], 0
    jmp .gt_resume_throwing

.gt_child_finished:
    ; The child is done.  If it RAISED, this generator is resumed in throwing
    ; mode so its own handlers -- and the CLEANUP_THROW over the yield -- get
    ; the exception.  If it merely finished, it is resumed normally: the
    ; delegation loop re-enters SEND, finds the child exhausted and takes its
    ; return value, which is what a `value = yield from sub` is waiting for.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .gt_resume_throwing

    mov rcx, [rbp - GT_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rcx
    mov rdi, rbx
    LOAD_NONE rsi
    pop r13
    pop r12
    pop rbx
    leave
    jmp gen_send

.gt_resume_throwing:
    mov qword [rbx + PyGenObject.gi_running], 1
    mov r13, [rbx + PyGenObject.gi_frame]
    jmp .gt_resume

.gt_local:
    ; Mark as running, and as started: what gi_suspended asks is whether the
    ; body has been entered, which instr_ptr cannot say.
    mov qword [rbx + PyGenObject.gi_running], 1
    mov qword [rbx + PyGenObject.gi_started], 1
    ; throw() takes either an exception class or an already-built instance.
    ; This always called exc_new on it, so g.throw(ValueError("x")) built an
    ; exception whose type was the *instance* -- and `except ValueError`
    ; inside the generator never matched, so every throw came back out as a
    ; re-raise.
    mov rax, [r12 + PyObject.ob_type]
    extern exc_metatype
    IS_TYPE rax, exc_metatype
    je .gt_from_class
    extern user_type_metatype
    IS_TYPE rax, user_type_metatype
    je .gt_from_class
    lea rcx, [rel type_type]
    cmp rax, rcx
    je .gt_from_class

    ; Already an instance: take a reference and use it as-is.
    mov rdi, r12
    call obj_incref
    mov rax, r12
    jmp .gt_have_exc

.gt_from_class:
    ; Instantiate via normal call protocol so custom __new__ runs, and verify
    ; the result is a BaseException instance.  Any error from instantiation or
    ; validation is thrown into the generator at the suspended yield.
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, r12
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: 0 leaves exc pending and flows into .gt_resume
    ERR_NULL .gt_resume
    V_TEST_PTR rax, rcx
    ja .gt_bad_exc_inst
    push rax
    sub rsp, 8
    mov rdi, [rax + PyObject.ob_type]
    extern type_is_exc_subclass
    call type_is_exc_subclass
    add rsp, 8
    pop rdi
    test eax, eax
    jz .gt_bad_exc_inst_ptr
    mov rax, rdi
    jmp .gt_have_exc

.gt_bad_exc_inst:
    mov rdi, rax
.gt_bad_exc_inst_ptr:
    DECREF_V rdi, rcx
    SET_EXC exc_TypeError_type, "calling exception class should have returned an instance of BaseException"
    jmp .gt_resume

.gt_have_exc:
    mov [gs:ThreadState.current_exception], rax

.gt_resume:
    ; The exception is raised AT the suspended yield, so its __context__ is
    ; what this frame is handling there -- not what the caller of throw() is
    ; handling, which for asyncio's Task.__wakeup is the very object being
    ; thrown.  A frame handling nothing leaves the context alone: a delegator
    ; resumed with the exception its child let go chains it to its own
    ; handler on the way through.  That is _PyErr_ChainStackItem, and
    ; exc_set_context refuses a self-link and breaks cycles as it does.
    mov rsi, [r13 + PyFrame.exc_state]
    test rsi, rsi
    jz .gt_no_chain
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .gt_no_chain
    call exc_set_context
.gt_no_chain:
    ; Push dummy value onto frame stack (eval_frame expects TOS after YIELD_VALUE)
    FRAME_PUSH_NONE r13, rax

    ; Back up instr_ptr by 2 bytes so it points to YIELD_VALUE itself
    ; (not the CACHE entry after it). The exception table covers YIELD_VALUE's
    ; offset but NOT the CACHE entry's offset.
    mov rax, [r13 + PyFrame.instr_ptr]
    sub rax, 2
    mov [r13 + PyFrame.instr_ptr], rax

    ; Set throw_pending so eval_frame resume immediately unwinds
    mov byte [gs:ThreadState.throw_pending], 1

    ; Resume execution — eval_frame will see throw_pending and unwind
    mov rdi, r13
    ; The exception being thrown is handed in through current_exception, so
    ; it must survive the resume; the caller's was put aside above and goes
    ; back below, once it is known whether the generator handled it.
    call eval_frame
    mov r12, rax               ; save result Value

    ; Mark as not running
    mov qword [rbx + PyGenObject.gi_running], 0

    ; Check if exhausted.  gi_frame can be gone already: the generator may have
    ; closed ITSELF while unwinding -- a delegating generator whose child
    ; finishes the throw reaches here that way -- and reading instr_ptr off a
    ; NULL frame is a dereference of address 40.
    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .gt_frame_gone
    cmp qword [rdi + PyFrame.instr_ptr], 0
    jne .gt_yielded

    ; Exhausted.  If something is still pending, the generator did not
    ; handle the throw and it propagates -- which is what CPython does, and
    ; raising StopIteration over the top of it freed it twice.  Otherwise
    ; the caller's own pending exception goes back.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .gt_exhausted_pep479
    mov rcx, [rbp - GT_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rcx
    jmp .gt_exhausted_propagating
.gt_exhausted_pep479:
    mov rdi, rbx
    call gen_pep479_check
.gt_exhausted_propagating:

    ; Exhausted.  Clear before freeing, as gen_iternext does.
    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .gt_no_frame_to_free
    mov qword [rbx + PyGenObject.gi_frame], 0
    call frame_free
.gt_no_frame_to_free:
    mov [rbx + PyGenObject.gi_return_value], r12

    ; Return NULL to signal StopIteration
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gt_frame_gone:
    ; It closed itself on the way out; there is nothing left to free and the
    ; exhausted bookkeeping below is still what the caller needs.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .gt_exhausted_propagating
    mov rcx, [rbp - GT_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rcx
    jmp .gt_exhausted_propagating

.gt_yielded:
    ; The generator is suspended.  Whatever it is handling went into its
    ; frame's exc_state on the way out of eval_return; what goes back here is
    ; the caller's in-flight exception, put aside before the throw.
    mov rcx, [rbp - GT_SAVED_EXC]
    mov [gs:ThreadState.current_exception], rcx
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gt_exhausted:
    ; An already-exhausted coroutine rejects throw() with RuntimeError just
    ; like send(), rather than re-raising the thrown exception.
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, coro_type
    jne .gt_exh_not_coro
    SET_EXC exc_RuntimeError_type, "cannot reuse already awaited coroutine"
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
.gt_exh_not_coro:
    ; Generator is exhausted -- re-raise the exception.
    ;
    ; throw() takes a class OR an already-built instance, and this arm used
    ; to call exc_new on both.  Handed an instance that made an exception
    ; whose exc_type was the INSTANCE, and the next `except ValueError` read
    ; tp_base off it -- a segfault in type_mro_next, several frames away.
    ; The live path above learned this; this one had not.
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, exc_metatype
    je .gt_exh_from_class
    IS_TYPE rax, user_type_metatype
    je .gt_exh_from_class
    IS_TYPE rax, type_type
    je .gt_exh_from_class
    ; Already an instance: raise it as it stands.
    mov rdi, r12
    call obj_incref
    mov rdi, r12
    jmp .gt_exh_raise
.gt_exh_from_class:
    mov rdi, r12               ; exc_type
    xor esi, esi
    xor edx, edx
    call exc_new
    mov rdi, rax
.gt_exh_raise:
    extern exc_install
    call exc_install            ; pending; the (0, 0) below is how a caller
    RET_NULL                    ; is told the throw came straight back out
    pop r13
    pop r12
    pop rbx
    leave
    ret

.gt_error:
    mov rdi, rbx
    call gen_running_error
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_throw

;; ============================================================================
;; gen_yf(rdi = the generator) -> rax = the sub-iterator it is delegating to,
;;                                BORROWED, or 0
;;
;; CPython's _PyGen_yf.  A generator suspended at a `yield from` is not
;; suspended at a yield of its own: the value came from a sub-iterator, and
;; PEP 380 says throw() and close() must reach that one first.
;;
;; There is no gi_yieldfrom field here, and none is needed, because the shape
;; the compiler emits says it:
;;
;;     <iterable>; GET_YIELD_FROM_ITER; LOAD_CONST None
;;   top: SEND end
;;     YIELD_VALUE; RESUME 2
;;     JUMP_BACKWARD_NO_INTERRUPT top
;;   end: END_SEND
;;
;; op_yield_value leaves instr_ptr AFTER its own instruction word, so a frame
;; suspended in a delegation has instr_ptr on that RESUME, and its argument is
;; 2 or more only there -- a function's own opening RESUME carries 0.  The
;; sub-iterator is what SEND left under the yielded value, at stack_ptr - 8.
;; CPython reads exactly the same two facts.
;; ============================================================================
DEF_FUNC_BARE gen_yf
    cmp qword [rdi + PyGenObject.gi_running], 0
    jne .gyf_none               ; executing: it is not suspended anywhere
    jmp gen_yf_claimed
.gyf_none:
    xor eax, eax
    ret
END_FUNC gen_yf

;; gen_yf_claimed(rdi = generator already claimed by caller) -> rax = sub-iter Value or 0
DEF_FUNC_BARE gen_yf_claimed
    mov rax, [rdi + PyGenObject.gi_frame]
    test rax, rax
    jz .gyfc_none
    mov rcx, [rax + PyFrame.instr_ptr]
    test rcx, rcx
    jz .gyfc_none                ; finished
    cmp byte [rcx], OP_RESUME
    jne .gyfc_none
    cmp byte [rcx + 1], 2
    jb .gyfc_none
    mov rcx, [rax + PyFrame.stack_ptr]
    mov rax, [rcx - 8]
    ret
.gyfc_none:
    xor eax, eax
    ret
END_FUNC gen_yf_claimed

;; ============================================================================
;; gen_close_iter(rdi = the sub-iterator, as a Value) -> void
;;
;; CPython's gen_close_iter.  A generator or coroutine is closed directly; for
;; anything else the protocol is a `close` method, and not having one is
;; allowed -- `yield from [1, 2, 3]` delegates to a list iterator, which has
;; none and needs no cleanup.
;;
;; An exception the child's close raises is left pending and reported in eax,
;; which is what makes `close()` report a failing cleanup rather than swallow
;; it -- and what keeps it from unwinding out of the three frames it is nested
;; inside.
;;
;;   -> eax = 1 when an exception is pending, 0 otherwise
;; ============================================================================
GCI_IT    equ 8
GCI_NAME  equ 16
GCI_ORIG  equ 24
GCI_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC gen_close_iter, GCI_FRAME
    V_TEST_PTR rdi, rax
    ja .gci_done                ; an immediate has no close
    mov [rbp - GCI_IT], rdi
    mov [rbp - GCI_ORIG], rdi
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, gen_type
    je .gci_generator
    IS_TYPE rax, coro_type
    je .gci_generator
    IS_TYPE rax, async_gen_type
    jne .gci_by_name
.gci_generator:
    mov rdi, [rbp - GCI_IT]
    call gen_close_impl
    leave
    ret

.gci_by_name:
    CSTRING rdi, "close"
    call str_from_cstr_heap
    test rax, rax
    jz .gci_done
    mov [rbp - GCI_NAME], rax
    mov rdi, [rbp - GCI_IT]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - GCI_IT], rax     ; the bound close, or 0
    mov rdi, [rbp - GCI_NAME]
    call obj_decref
    mov rax, [rbp - GCI_IT]
    test rax, rax
    jz .gci_no_close
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: .gci_raised, after the release
    mov [rbp - GCI_NAME], rax   ; whatever it answered, or 0 with a raise
    mov rdi, [rbp - GCI_IT]
    DECREF_V rdi, rcx           ; the bound method, or whatever `close` is
    mov rdi, [rbp - GCI_NAME]
    test rdi, rdi
    jz .gci_raised              ; it raised; leave that pending
    DECREF_V rdi, rcx
    jmp .gci_done

.gci_no_close:
    ; Missing close() is ignored.  If __getattr__ raised a non-AttributeError,
    ; report it as unraisable (matching CPython's gen_close_iter) and finish
    ; closing the outer generator.
    cmp qword [gs:ThreadState.current_exception], 0
    je .gci_done
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .gci_unraisable
    mov qword [gs:ThreadState.attr_error_pending], 0
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .gci_done
.gci_unraisable:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbp - GCI_NAME], rdi
    mov rsi, [rbp - GCI_ORIG]
    call traceback_print_unraisable
    mov rdi, [rbp - GCI_NAME]
    call obj_decref

.gci_done:
    xor eax, eax
    leave
    ret
.gci_raised:
    mov eax, 1
    leave
    ret
END_FUNC gen_close_iter

;; ============================================================================
;; gen_close(PyGenObject *gen) -> rax = None, as a Value
;;
;; The Python-facing close(): an exception out of the cleanup is left pending
;; and the answer is 0.
;; Fails: 0
;; ============================================================================
GCW_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC gen_close, GCW_FRAME
    call gen_close_impl
    test eax, eax
    jnz .gcw_propagate
    LOAD_NONE rax
    mov rdi, rax
    call obj_incref
    RET_NONE
    leave
    ret
.gcw_propagate:
    RET_NULL
    leave
    ret
END_FUNC gen_close

;; ============================================================================
;; gen_close_impl(rdi = the generator) -> eax = 1 when an exception is left
;;   pending, 0 when the generator closed cleanly
;;
;; RETURNS the failure rather than raising it, which is what lets one
;; generator close another.  gen_close_iter calls this from inside gen_throw,
;; which is inside another gen_close, and a raise here is a non-local jump
;; into the unwinder -- it abandons all three frames and resumes the eval loop
;; with rbx pointing at nothing.  CPython's gen_close returns an int for the
;; same reason, and its caller resumes the outer generator with the child's
;; exception pending instead of raising GeneratorExit over the top of it.
;; ============================================================================
GC_GEN   equ 8
GC_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC gen_close_impl, GC_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - GC_GEN], rbx

    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .gc_done                     ; already exhausted: nothing to unwind

    ; Throw GeneratorExit in so finally blocks and context managers run.
    ; gen_throw handles `yield from` delegation by closing any active
    ; sub-iterator explicitly (even if held by another reference) before
    ; raising GeneratorExit in the outer generator.
    mov rdi, rbx
    lea rsi, [rel exc_GeneratorExit_type]
    call gen_throw
    test rax, rax
    jnz .gc_ignored_exit

    ; The generator finished.  GeneratorExit and StopIteration coming back
    ; out are the expected outcomes and are swallowed; anything else is a
    ; real error from the cleanup and propagates.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .gc_done
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, exc_GeneratorExit_type
    je .gc_swallow
    lea rdx, [rel exc_StopIteration_type]
    cmp rcx, rdx
    jne .gc_propagate

.gc_swallow:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.gc_done:
    ; Make sure the frame is gone even if the generator never started.
    mov rbx, [rbp - GC_GEN]
    mov rdi, [rbx + PyGenObject.gi_frame]
    test rdi, rdi
    jz .gc_no_frame
    mov qword [rbx + PyGenObject.gi_frame], 0
    call frame_free
.gc_no_frame:
    xor eax, eax
    pop rbx
    leave
    ret

.gc_ignored_exit:
    ; It yielded instead of finishing, which Python reports.  Set rather than
    ; raised, for the reason in this function's header.
    mov rdi, [rbp - GC_GEN]
    call gen_ignored_exit_error
    mov eax, 1
    pop rbx
    leave
    ret

.gc_propagate:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC gen_close_impl

;; ============================================================================
;; gen_getattr(PyGenObject *self, PyObject *name) -> rax = Value
;; Attribute lookup for generators: handles send, close, throw
;; ============================================================================
DEF_FUNC gen_getattr
    push rbx
    push r12

    mov rbx, rdi               ; self
    mov r12, rsi               ; name

    lea rdi, [r12 + PyStrObject.data]

    ; Check "send"
    CSTRING rsi, "send"
    call ap_strcmp
    test eax, eax
    jz .gga_send

    ; Check "close"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "close"
    call ap_strcmp
    test eax, eax
    jz .gga_close

    ; Check "throw"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "throw"
    call ap_strcmp
    test eax, eax
    jz .gga_throw

    ; Not found
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.gga_send:
    ; A *bound* method: returning the raw builtin left self to LOAD_ATTR's
    ; method fast path, so `f = gen.send; f(None)` and `gen.send(*args)` both
    ; called it with no generator.
    call _get_gen_send_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.gga_close:
    ; A *bound* method: returning the raw builtin left self to LOAD_ATTR's
    ; method fast path, so `f = gen.send; f(None)` and `gen.send(*args)` both
    ; called it with no generator.
    call _get_gen_close_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.gga_throw:
    ; A *bound* method: returning the raw builtin left self to LOAD_ATTR's
    ; method fast path, so `f = gen.send; f(None)` and `gen.send(*args)` both
    ; called it with no generator.
    call _get_gen_throw_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_getattr

;; ============================================================================
;; The generator protocol, by name.
;;
;; gen_type had no tp_dict at all, so `hasattr(gen, "__next__")` was False and
;; `it.__next__` an AttributeError -- and `_counter = _count(1).__next__` is
;; line 838 of CPython's threading.py, which is as far as it got.  The four
;; getters are what a repr and the async machinery read.
;; ============================================================================
%macro DEF_GEN_GETTER 2         ; %1 = the exposed name, %2 = the field
DEF_FUNC gen_get_%1
    mov rax, [rdi + PyGenObject.%2]
    test rax, rax
    jnz %%have
    LOAD_NONE rax
    leave
    ret
%%have:
    INCREF_V rax, rdx
    leave
    ret
END_FUNC gen_get_%1
%endmacro
DEF_GEN_GETTER name,    gi_name

;; ============================================================================
;; gen_audit_attr(rdi = gen, rsi = gen_cstr, rdx = coro_cstr, rcx = ag_cstr)
;;   -> rax = 0 ok, -1 audit error
;; Fails: -1
;; ============================================================================
GAA_GEN   equ 8
GAA_ATTR  equ 16
GAA_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL gen_audit_attr, GAA_FRAME
    extern audit_hook_count
    cmp qword [rel audit_hook_count], 0
    je .gaa_ok
    mov [rbp - GAA_GEN], rdi
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, coro_type
    je .gaa_coro
    IS_TYPE rax, async_gen_type
    je .gaa_ag
    mov rdi, rsi
    jmp .gaa_make
.gaa_coro:
    mov rdi, rdx
    jmp .gaa_make
.gaa_ag:
    mov rdi, rcx
.gaa_make:
    call str_from_cstr_heap
    mov [rbp - GAA_ATTR], rax
    extern audit_emit_cstr2
    CSTRING rdi, "object.__getattr__"
    mov rsi, [rbp - GAA_GEN]
    mov rdx, rax
    call audit_emit_cstr2       ; err: preserved across decref below
    push rax
    sub rsp, 8
    mov rdi, [rbp - GAA_ATTR]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
.gaa_ok:
    xor eax, eax
    leave
    ret
END_FUNC gen_audit_attr

;; ============================================================================
;; gen_get_code(rdi = the generator/coro/async_gen) -> rax = code or None / 0
;; Fails: 0
;; ============================================================================
GGC_SELF  equ 8
GGC_FRAME equ 16
DEF_FUNC gen_get_code, GGC_FRAME
    mov [rbp - GGC_SELF], rdi
    CSTRING rsi, "gi_code"
    CSTRING rdx, "cr_code"
    CSTRING rcx, "ag_code"
    call gen_audit_attr
    ERR_M1 .ggc_fail
    mov rdi, [rbp - GGC_SELF]
    mov rax, [rdi + PyGenObject.gi_code]
    test rax, rax
    jnz .ggc_have
    LOAD_NONE rax
    leave
    ret
.ggc_have:
    INCREF_V rax, rdx
    leave
    ret
.ggc_fail:
    RET_NULL
    leave
    ret
END_FUNC gen_get_code

;; ============================================================================
;; gen_get_frame(rdi = the generator) -> rax = its frame object, or None / 0
;;
;; gi_frame / cr_frame / ag_frame getter: returns an owned PyFrameObject view via
;; frameobj_for while the generator is alive (enabling frame.clear() on
;; suspended generators), or None once exhausted.
;; Fails: 0
;; ============================================================================
GGF_SELF  equ 8
GGF_FRAME equ 16
DEF_FUNC gen_get_frame, GGF_FRAME
    mov [rbp - GGF_SELF], rdi
    CSTRING rsi, "gi_frame"
    CSTRING rdx, "cr_frame"
    CSTRING rcx, "ag_frame"
    call gen_audit_attr
    ERR_M1 .ggf_fail
    mov rdi, [rbp - GGF_SELF]
    mov rax, [rdi + PyGenObject.gi_frame]
    test rax, rax
    jz .ggf_none
    mov rdi, rax
    extern frameobj_for
    call frameobj_for
    test rax, rax
    jz .ggf_none
    leave
    ret
.ggf_none:
    LOAD_NONE rax
    leave
    ret
.ggf_fail:
    RET_NULL
    leave
    ret
END_FUNC gen_get_frame

;; coro_get_origin(rdi = PyGenObject*) -> rax = tuple or None (owned)
global coro_get_origin
DEF_FUNC coro_get_origin
    mov rax, [rdi + PyGenObject.cr_origin]
    test rax, rax
    jz .cgo_none
    INCREF rax
    leave
    ret
.cgo_none:
    LOAD_NONE rax
    leave
    ret
END_FUNC coro_get_origin

;; gen_get_running(rdi = PyGenObject*) -> rax = bool singleton (owned)
DEF_FUNC gen_get_running
    mov rax, [rdi + PyGenObject.gi_running]
    test rax, rax
    jz .ggr_false
    lea rax, [rel bool_true]
    jmp .ggr_out
.ggr_false:
    lea rax, [rel bool_false]
.ggr_out:
    INCREF rax
    leave
    ret
END_FUNC gen_get_running

;; ============================================================================
;; coro_getattr(PyGenObject *self, PyObject *name) -> rax = Value
;; Attribute lookup for coroutines: send, close, throw, cr_await, cr_running
;; ============================================================================
DEF_FUNC coro_getattr
    push rbx
    push r12

    mov rbx, rdi               ; self
    mov r12, rsi               ; name

    lea rdi, [r12 + PyStrObject.data]

    ; Check "send"
    CSTRING rsi, "send"
    call ap_strcmp
    test eax, eax
    jz .cga_send

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "close"
    call ap_strcmp
    test eax, eax
    jz .cga_close

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "throw"
    call ap_strcmp
    test eax, eax
    jz .cga_throw

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "cr_running"
    call ap_strcmp
    test eax, eax
    jz .cga_cr_running

    ; Not found
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

    ; Return bound methods carrying the coroutine receiver so storing or
    ; calling them indirectly (e.g. `f = c.close; f()` or unittest.addCleanup)
    ; supplies `self` even outside LOAD_METHOD's fast path.
.cga_send:
    call _get_gen_send_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.cga_close:
    call _get_gen_close_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.cga_throw:
    call _get_gen_throw_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.cga_cr_running:
    ; Return bool for cr_running
    mov rax, [rbx + PyGenObject.gi_running]
    RET_BOOL_RAX
    pop r12
    pop rbx
    leave
    ret
END_FUNC coro_getattr

;; ============================================================================
;; async_gen_getattr(PyGenObject *self, PyObject *name) -> rax = Value
;; Attribute lookup for async generators: asend, aclose, athrow
;; Also supports send, close, throw (same underlying operations)
;; ============================================================================
DEF_FUNC async_gen_getattr
    push rbx
    push r12

    mov rbx, rdi
    mov r12, rsi

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "asend"
    call ap_strcmp
    test eax, eax
    jz .aga_asend

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "send"
    call ap_strcmp
    test eax, eax
    jz .aga_send

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "aclose"
    call ap_strcmp
    test eax, eax
    jz .aga_aclose

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "close"
    call ap_strcmp
    test eax, eax
    jz .aga_close

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "athrow"
    call ap_strcmp
    test eax, eax
    jz .aga_athrow

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "throw"
    call ap_strcmp
    test eax, eax
    jz .aga_throw

    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.aga_aclose:
    ; aclose is NOT close, for the reason asend is not send: `await` needs an
    ; awaitable, and close answers None.
    call _get_agen_aclose_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.aga_athrow:
    call _get_agen_athrow_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.aga_asend:
    ; asend is NOT send: it answers the awaitable, and `send` resumes.  They
    ; shared an arm, so `await agen.asend(v)` awaited the wrapped yield the
    ; sync path had already produced and v never reached the generator.
    call _get_agen_asend_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.aga_send:
    ; A *bound* method: returning the raw builtin left self to LOAD_ATTR's
    ; method fast path, so `f = gen.send; f(None)` and `gen.send(*args)` both
    ; called it with no generator.
    call _get_gen_send_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.aga_close:
    ; A *bound* method: returning the raw builtin left self to LOAD_ATTR's
    ; method fast path, so `f = gen.send; f(None)` and `gen.send(*args)` both
    ; called it with no generator.
    call _get_gen_close_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret

.aga_throw:
    ; A *bound* method: returning the raw builtin left self to LOAD_ATTR's
    ; method fast path, so `f = gen.send; f(None)` and `gen.send(*args)` both
    ; called it with no generator.
    call _get_gen_throw_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    pop r12
    pop rbx
    leave
    ret
END_FUNC async_gen_getattr

;; ============================================================================
;; Builtin implementations for gen.send(), gen.close(), gen.throw()
;; These follow the builtin calling convention: (args, nargs)
;; args[0] = self (generator), remaining args follow
;; ============================================================================

;; _gen_send_impl(rdi = args, rsi = nargs) -> rax = yielded Value or 0
;; Exhaustion is a StopIteration carrying the return value, set and returned
;; like any other failure.
;; Fails: 0
global _gen_send_impl
GSI_RET   equ 8
GSI_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC _gen_send_impl, GSI_FRAME
    push rbx

    cmp rsi, 2
    jne .gsi_error

    mov rax, rdi               ; save args ptr
    mov rbx, [rax]            ; rbx = gen (save for return value access)
    mov rsi, [rax + ARG1]        ; value = args[1] (Value)
    mov rdi, rbx              ; gen = args[0]
    call gen_send
    test rax, rax
    jnz .gsi_ret

    ; A NULL result means exhaustion only when nothing is pending; the
    ; generator body may have raised, and turning that into StopIteration
    ; swallowed it.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .gsi_propagate

    ; StopIteration — consume and clear gi_return_value so later calls do not
    ; reuse it.
    mov rsi, [rbx + PyGenObject.gi_return_value]   ; already a Value
    mov qword [rbx + PyGenObject.gi_return_value], 0
    mov [rbp - GSI_RET], rsi
    lea rdi, [rel exc_StopIteration_type]
    test rsi, rsi
    jz .gsi_no_val
    ; A generator that returns None raises a bare StopIteration in CPython,
    ; so str(e) is "" rather than "None".
    LOAD_NONE rax
    cmp rsi, rax
    jne .gsi_have_val
.gsi_no_val:
    xor esi, esi
.gsi_have_val:
    call exc_new
    mov rbx, rax
    mov rdi, [rbp - GSI_RET]
    XDECREF_V rdi, rcx
    mov rdi, rbx
    call exc_install

.gsi_propagate:
    RET_NULL
    pop rbx
    leave
    ret

.gsi_ret:
    pop rbx
    leave
    ret

.gsi_error:
    SET_EXC exc_TypeError_type, "send() takes exactly one argument"
    jmp .gsi_propagate
END_FUNC _gen_send_impl


;; _gen_close_impl(rdi = args, rsi = nargs) -> rax = Value (None) or 0
;; Fails: 0
global _gen_close_impl
DEF_FUNC _gen_close_impl
    mov rdi, [rdi]             ; gen = args[0]
    call gen_close              ; err: its 0 is this method's own
    leave
    ret
END_FUNC _gen_close_impl

;; _gen_throw_impl(rdi = args, rsi = nargs) -> rax = yielded Value or 0
;; Implements gen.throw(typ[, val[, tb]]) and coroutine.throw().
;; throw_args_exc in asyncgen.asm settles the arguments, for agen.athrow() as well.
;; Fails: 0
GTI_EXC   equ 8             ; what throw_args_exc answered
GTI_OWNED equ 16            ; non-zero when GTI_EXC is a reference of ours
GTI_FRAME equ 24            ; + 1 push = 32, 16-aligned
global _gen_throw_impl
DEF_FUNC _gen_throw_impl, GTI_FRAME
    push rbx

    mov rbx, [rdi]            ; rbx = gen
    add rdi, 8                ; self is not one of them
    dec rsi
    lea rdx, [rel gti_name]
    lea rcx, [rel gti_deprecated]
    extern throw_args_exc
    call throw_args_exc
    ERR_NULL .gti_propagate
    mov [rbp - GTI_EXC], rax
    mov [rbp - GTI_OWNED], rdx
    mov rdi, rbx
    mov rsi, rax
    call gen_throw            ; takes a reference of its own
    cmp qword [rbp - GTI_OWNED], 0
    je .gti_dropped
    push rax
    sub rsp, 8
    mov rdi, [rbp - GTI_EXC]
    call obj_decref
    add rsp, 8
    pop rax
.gti_dropped:
    test rax, rax
    jnz .gti_ret

    ; The generator did not handle it: in Python the exception propagates
    ; out of throw().  Raising StopIteration instead also DECREF'd the
    ; still-pending exception a second time, which is where the double free
    ; came from.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .gti_propagate

    ; Exhausted — consume and clear gi_return_value so later next()/send()
    ; calls on the exhausted generator raise StopIteration(None).
    mov rsi, [rbx + PyGenObject.gi_return_value]   ; already a Value
    mov qword [rbx + PyGenObject.gi_return_value], 0
    mov [rbp - GTI_EXC], rsi
    lea rdi, [rel exc_StopIteration_type]
    test rsi, rsi
    jz .gti_no_val
    ; A generator that returns None raises a BARE StopIteration in CPython --
    ; args is (), so str(e) is "" and the traceback says "StopIteration" and
    ; not "StopIteration: None".  gi_return_value holds the None singleton
    ; for such a generator, which is not the same as holding nothing.
    LOAD_NONE rax
    cmp rsi, rax
    jne .gti_have_val
    xor esi, esi
.gti_no_val:
    xor esi, esi
.gti_have_val:
    call exc_new
    mov rbx, rax
    mov rdi, [rbp - GTI_EXC]
    XDECREF_V rdi, rcx
    mov rdi, rbx
    call exc_install
    jmp .gti_propagate

.gti_ret:
    pop rbx
    leave
    ret

.gti_propagate:
    ; The generator did not handle it, so the exception leaves throw(): it
    ; is pending, and the 0 says so.
    RET_NULL
    pop rbx
    leave
    ret

END_FUNC _gen_throw_impl

section .rodata
gti_name: db "throw", 0
gti_deprecated: db "the (type, exc, tb) signature of throw() is deprecated, use the single-arg signature instead.", 0
section .text

;; Lazy-init helpers for gen method builtins
;; ============================================================================

;; _get_gen_send_builtin() -> rax = PyBuiltinObject* (borrowed)
DEF_FUNC_LOCAL _get_gen_send_builtin
    mov rax, [rel _gen_send_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _gen_send_impl]
    CSTRING rsi, "send"
    call builtin_func_new
    mov [rel _gen_send_cache], rax
.ret:
    leave
    ret
END_FUNC _get_gen_send_builtin

;; _get_gen_close_builtin() -> rax = PyBuiltinObject* (borrowed)
DEF_FUNC_LOCAL _get_gen_close_builtin
    mov rax, [rel _gen_close_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _gen_close_impl]
    CSTRING rsi, "close"
    call builtin_func_new
    mov [rel _gen_close_cache], rax
.ret:
    leave
    ret
END_FUNC _get_gen_close_builtin

;; _get_gen_throw_builtin() -> rax = PyBuiltinObject* (borrowed)
DEF_FUNC_LOCAL _get_gen_throw_builtin
    mov rax, [rel _gen_throw_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _gen_throw_impl]
    CSTRING rsi, "throw"
    call builtin_func_new
    mov [rel _gen_throw_cache], rax
.ret:
    leave
    ret
END_FUNC _get_gen_throw_builtin

;; ============================================================================
;; Data section
;; ============================================================================
section .rodata

gen_name_str:       db "generator", 0
gen_repr_str:       db "generator object", 0
coro_name_str:      db "coroutine", 0
coro_repr_str:      db "coroutine object", 0
async_gen_name_str: db "async_generator", 0
async_gen_repr_str: db "async_generator object", 0

section .data
; Cached builtin singletons for gen methods
align 8
_gen_send_cache: dq 0
_gen_close_cache: dq 0
_gen_throw_cache: dq 0

align 8
global gen_type
gen_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq gen_name_str             ; tp_name
    dq PyGenObject_size         ; tp_basicsize
    dq gen_dealloc              ; tp_dealloc
    dq gen_repr                 ; tp_repr
    dq gen_repr                 ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    extern gen_setattr
    dq gen_getattr              ; tp_getattr (.send, .close, .throw)
    dq gen_setattr              ; tp_setattr (__name__, __qualname__)
    dq 0                        ; tp_richcompare
    dq gen_iter_self            ; tp_iter (return self)
    dq gen_iternext             ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL | TYPE_FLAG_HAS_GI_RETVAL ; tp_flags
    dq 0                        ; tp_bases
    dq gen_traverse                        ; tp_traverse
    dq gen_clear                        ; tp_clear
    dq 0      ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global coro_type
coro_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq coro_name_str            ; tp_name
    dq PyGenObject_size         ; tp_basicsize
    dq gen_dealloc              ; tp_dealloc
    dq coro_repr                ; tp_repr
    dq coro_repr                ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq coro_getattr             ; tp_getattr
    dq gen_setattr              ; tp_setattr (__name__, __qualname__)
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter (coroutines are awaitable, not iterable)
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL | TYPE_FLAG_HAS_GI_RETVAL ; tp_flags
    dq 0                        ; tp_bases
    dq gen_traverse                        ; tp_traverse
    dq gen_clear                        ; tp_clear
    dq 0      ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global async_gen_type
async_gen_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq async_gen_name_str       ; tp_name
    dq PyGenObject_size         ; tp_basicsize
    dq gen_dealloc              ; tp_dealloc
    dq async_gen_repr           ; tp_repr
    dq async_gen_repr           ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq async_gen_getattr        ; tp_getattr
    dq gen_setattr              ; tp_setattr (__name__, __qualname__)
    dq 0                        ; tp_richcompare
    dq gen_iter_self            ; tp_iter (return self)
    dq async_gen_iternext       ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL | TYPE_FLAG_HAS_GI_RETVAL ; tp_flags
    dq 0                        ; tp_bases
    dq gen_traverse                        ; tp_traverse
    dq gen_clear                        ; tp_clear
    dq 0      ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
ags_name_str: db "async_generator_asend", 0

align 8
agw_name_str: db "async_generator_wrapped_value", 0
section .data
align 8
global async_gen_wrapped_type
async_gen_wrapped_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq agw_name_str             ; tp_name
    dq AsyncGenWrapped_size     ; tp_basicsize
    dq agw_dealloc              ; tp_dealloc
    times 24 dq 0               ; the rest: this box is never used as a value
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global async_gen_asend_type
async_gen_asend_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq ags_name_str             ; tp_name
    dq AsyncGenASend_size       ; tp_basicsize
    dq ags_dealloc              ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq ags_iter_self            ; tp_iter (return self)
    dq ags_iternext             ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_AWAITABLE | TYPE_FLAG_FINAL | TYPE_FLAG_HAS_GI_RETVAL ; tp_flags -- tp_iter IS am_await here
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
agt_name_str: db "async_generator_athrow", 0
section .data
align 8
global async_gen_athrow_type
async_gen_athrow_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq agt_name_str             ; tp_name
    dq AsyncGenASend_size       ; tp_basicsize -- the same box as asend
    dq ags_dealloc              ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq ags_iter_self            ; tp_iter (return self)
    dq agt_iternext             ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_AWAITABLE | TYPE_FLAG_FINAL | TYPE_FLAG_HAS_GI_RETVAL ; tp_flags -- tp_iter IS am_await here
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .text

;; ============================================================================
;; GC traverse and clear.  These lived in gc.asm, which left the collector
;; holding the reference graph of every type in the system; a type's own
;; file is the only place that knows which of its fields are owned.
;; ============================================================================

;; ============================================================================
;; gen_traverse(rdi = PyGenObject*, r14 = visitproc) -> void
;; ============================================================================
DEF_FUNC gen_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    push r12
    push r13

    mov rbx, rdi

    ; Visit code
    mov rdi, [rbx + PyGenObject.gi_code]
    VISIT_PTR rdi

    ; Visit name
    mov rdi, [rbx + PyGenObject.gi_name]
    VISIT_PTR rdi

    ; Visit return value (fat)
    mov rdi, [rbx + PyGenObject.gi_return_value]

    VISIT_V rdi, rsi

    ; The finalizer an async generator snapshotted at firstiter, which the
    ; generator OWNS.  An event loop's finalizer is a bound method of the loop,
    ; and the loop holds the generators started under it -- so this edge closes
    ; a cycle, and without it nothing could break one.
    mov rdi, [rbx + PyGenObject.ag_finalizer]
    VISIT_PTR rdi

    mov rdi, [rbx + PyGenObject.cr_origin]
    VISIT_PTR rdi

    ; Traverse frame localsplus if frame exists and is not currently executing.
    ; A running generator/coroutine's frame is rooted on the active call stack
    ; (cannot be unreachable garbage), and skipping it matches CPython 3.12's
    ; _PyFrame_Traverse where an executing frame has stacktop == 0 (so
    ; gc.get_referrers(local_var) does not report the running coroutine itself).
    cmp qword [rbx + PyGenObject.gi_running], 0
    jne .done
    mov r12, [rbx + PyGenObject.gi_frame]
    test r12, r12
    jz .done

    ; Get nlocalsplus from code object
    mov rax, [rbx + PyGenObject.gi_code]
    mov r13d, [rax + PyCodeObject.co_nlocalsplus]
    test r13d, r13d
    jz .visit_stack

    lea r12, [r12 + PyFrame.localsplus]  ; start of the Value array
.frame_loop:
    dec r13d
    mov rdi, [r12 + r13*8]
    VISIT_V rdi, rsi
    test r13d, r13d
    jnz .frame_loop

.visit_stack:
    ; And the frame's VALUE STACK, which this stopped short of: a suspended
    ; generator's live values are exactly there -- the iterator a `for` was
    ; walking above all -- so a cycle through one was invisible to the
    ; collector.  Only a suspended frame has a meaningful stack_ptr; see
    ; frame_free for why instr_ptr is the test.
    mov r12, [rbx + PyGenObject.gi_frame]
    test r12, r12
    jz .done
    cmp qword [r12 + PyFrame.instr_ptr], 0
    je .done
    ; ...and only while it is SUSPENDED.  stack_ptr is written by
    ; YIELD_VALUE and by nothing else, so in a running generator it records
    ; the depth of the previous suspension: slots already popped and
    ; released.  Visiting those subtracts gc_refs for references that no
    ; longer exist, which can make a live object look unreachable.  A
    ; running generator's stack needs no visiting anyway -- it holds owned
    ; references that no tp_traverse accounts for, which is exactly what
    ; makes the interpreter stack a root.
    cmp qword [rbx + PyGenObject.gi_running], 0
    jne .done
    mov r13, [r12 + PyFrame.stack_ptr]
    test r13, r13
    jz .done
    mov r12, [r12 + PyFrame.stack_base]
.stack_visit_loop:
    cmp r13, r12
    jbe .done
    sub r13, 8
    mov rdi, [r13]
    VISIT_V rdi, rsi
    jmp .stack_visit_loop

.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC gen_traverse

;; gen_clear(rdi = PyGenObject*) -> void
DEF_FUNC gen_clear, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; The snapshotted finalizer, which gen_traverse hands over: whatever this
    ; breaks the cycle through has to be released here too.
    mov rdi, [rbx + PyGenObject.ag_finalizer]
    mov qword [rbx + PyGenObject.ag_finalizer], 0
    test rdi, rdi
    jz .gc_no_final
    call obj_decref
.gc_no_final:

    mov rdi, [rbx + PyGenObject.cr_origin]
    mov qword [rbx + PyGenObject.cr_origin], 0
    test rdi, rdi
    jz .gc_no_origin
    call obj_decref
.gc_no_origin:

    ; Clear return value
    mov rdi, [rbx + PyGenObject.gi_return_value]
    mov qword [rbx + PyGenObject.gi_return_value], 0
    XDECREF_V rdi, rsi

    ; Free frame if held (frame_free DECREFs localsplus)
    mov rdi, [rbx + PyGenObject.gi_frame]
    mov qword [rbx + PyGenObject.gi_frame], 0
    test rdi, rdi
    jz .done
    call frame_free

.done:
    pop rbx
    leave
    ret
END_FUNC gen_clear

section .rodata
gd_ignored_msg: db "Exception ignored in: generator cleanup", 10, 0
gd_ignored_len  equ $ - gd_ignored_msg - 1

section .text

;; ============================================================================
;; async_gen_method_aiter(rdi = args Value[], rsi = nargs)
;;   -> (rax = args[0], rdx = heap ptr) -- an async generator is its own
;;      async iterator
;;
;; CPython's async_generator carries __aiter__ and __anext__ by name, and
;; aiter()/anext() and `async for` all ask for them.  This type had a getattr
;; of its own and no tp_dict at all, so `hasattr(g, "__aiter__")` was False
;; and aiter(g) refused a genuine async generator.
;; Fails: 0
;; ============================================================================
global async_gen_method_aiter
DEF_FUNC async_gen_method_aiter
    test rsi, rsi
    jz .agda_error
    mov rax, [rdi]
    push rax
    mov rdi, rax
    call obj_incref
    pop rax
    leave
    ret
.agda_error:
    SET_EXC exc_TypeError_type, "__aiter__() takes exactly one argument"
    leave
    ret
END_FUNC async_gen_method_aiter

;; ============================================================================
;; async_gen_method_anext(rdi = args Value[], rsi = nargs)
;;   -> the awaitable the next value comes from, as tp_iternext gives it
;; Fails: 0
;; ============================================================================
global async_gen_method_anext
DEF_FUNC async_gen_method_anext
    test rsi, rsi
    jz .agdn_error
    mov rdi, [rdi]
    call async_gen_iternext
    leave
    ret
.agdn_error:
    SET_EXC exc_TypeError_type, "__anext__() takes exactly one argument"
    leave
    ret
END_FUNC async_gen_method_anext

;; ============================================================================
;; gen_get_yieldfrom(rdi = the generator) -> rax = the sub-iterator, owned,
;;   or None
;;
;; gi_yieldfrom, and cr_await for a coroutine: what a generator suspended at a
;; `yield from` is delegating to.  gen_yf already answers it -- it is what
;; throw() and close() use to reach the child first, under PEP 380 -- and
;; borrows; this takes a reference, because an attribute read hands one over.
;; ============================================================================
DEF_FUNC gen_get_yieldfrom, 16        ; + 0 pushes = 16, 16-aligned
    call gen_yf
    test rax, rax
    jnz .ggy_have
    LOAD_NONE rax
.ggy_have:
    INCREF rax
    leave
    ret
END_FUNC gen_get_yieldfrom

;; ============================================================================
;; gen_get_suspended(rdi = the generator) -> rax = True when it is stopped at
;;   a yield rather than unstarted, running or finished
;;
;; CPython's gi_suspended, which inspect.getgeneratorstate answers from.  The
;; frame is what says so: a generator that has never run and one that has
;; returned both have none, and one that is RUNNING has gi_running set.
;; ============================================================================
DEF_FUNC gen_get_suspended, 16        ; + 0 pushes = 16, 16-aligned
    mov rax, [rdi + PyGenObject.gi_running]
    test rax, rax
    jnz .ggs_false
    mov rax, [rdi + PyGenObject.gi_frame]
    test rax, rax
    jz .ggs_false
    ; A generator that has never been entered is CREATED, not SUSPENDED --
    ; the distinction inspect's four states rest on, and one instr_ptr cannot
    ; make: it is non-zero for a fresh generator as much as for a suspended
    ; one, and zero only once the generator has finished.
    cmp qword [rdi + PyGenObject.gi_started], 0
    je .ggs_false
    lea rax, [rel bool_true]
    jmp .ggs_out
.ggs_false:
    lea rax, [rel bool_false]
.ggs_out:
    INCREF rax
    leave
    ret
END_FUNC gen_get_suspended

;; ============================================================================
;; gen_get_qualname(rdi = the generator) -> rax = its qualified name, owned
;;
;; co_qualname, not co_name: a generator defined inside a function is
;; `outer.<locals>.inner` and not `inner`, which is what a traceback and
;; asyncio's task names show.  gi_name holds the short one, which is what
;; __name__ is; nothing held the long one, so __qualname__ answered the short
;; one too.
;; ============================================================================
DEF_FUNC gen_get_qualname, 16       ; + 0 pushes = 16, 16-aligned
    mov rax, [rdi + PyGenObject.gi_qualname]
    test rax, rax
    jz .ggq_from_code
    INCREF rax
    leave
    ret
.ggq_from_code:
    mov rax, [rdi + PyGenObject.gi_code]
    test rax, rax
    jz .ggq_fallback
    mov rax, [rax + PyCodeObject.co_qualname]
    test rax, rax
    jz .ggq_fallback
    INCREF rax
    leave
    ret
.ggq_fallback:
    ; No code object, or no qualname on it: the short name is the better of
    ; the two answers left.
    leave
    jmp gen_get_name
END_FUNC gen_get_qualname

;; ============================================================================
;; coroutine_wrapper — iterator returned by coroutine.__await__()
;;
;; CPython returns a distinct coroutine_wrapper iterator rather than self so
;; that a user awaitable writing `def __await__(self): return self.coro.__await__()`
;; yields a valid iterator (not a coroutine), while returning a bare coroutine
;; from __await__ is still rejected as a non-iterator.
;; ============================================================================

;; coro_wrapper_new(rdi = PyGenObject* coro) -> owned PyCoroWrapperObject*
DEF_FUNC_LOCAL coro_wrapper_new, 8
    push rbx
    mov rbx, rdi
    mov edi, PyCoroWrapperObject_size
    lea rsi, [rel coro_wrapper_type]
    call gc_alloc
    INCREF rbx
    mov [rax + PyCoroWrapperObject.cw_coro], rbx
    mov qword [rax + PyCoroWrapperObject.cw_pad1], 0
    mov qword [rax + PyCoroWrapperObject.cw_pad2], 0
    mov qword [rax + PyCoroWrapperObject.cw_pad3], 0
    mov qword [rax + PyCoroWrapperObject.gi_return_value], 0
    push rax
    sub rsp, 8
    mov rdi, rax
    call gc_track
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
END_FUNC coro_wrapper_new

;; coro_method_await(rdi = args, rsi = nargs) -> owned PyCoroWrapperObject*
;; Fails: 0
DEF_FUNC coro_method_await
    NO_KEYWORDS_RET "__await__() takes no keyword arguments", .cda_fail
    cmp rsi, 1
    jne .cda_arity
    mov rdi, [rdi]
    call coro_wrapper_new
    leave
    ret
.cda_arity:
    FAIL exc_TypeError_type, "__await__() takes no arguments", .cda_fail
.cda_fail:
    RET_NULL
    leave
    ret
END_FUNC coro_method_await

;; coro_wrapper_iter(rdi = self) -> owned self
DEF_FUNC_LOCAL coro_wrapper_iter
    INCREF rdi
    mov rax, rdi
    leave
    ret
END_FUNC coro_wrapper_iter

;; coro_wrapper_clear(rdi = PyCoroWrapperObject*) -> 0
DEF_FUNC_LOCAL coro_wrapper_clear, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyCoroWrapperObject.cw_coro]
    mov qword [rbx + PyCoroWrapperObject.cw_coro], 0
    XDECREF_V rdi, rax
    mov rdi, [rbx + PyCoroWrapperObject.gi_return_value]
    mov qword [rbx + PyCoroWrapperObject.gi_return_value], 0
    XDECREF_V rdi, rax
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC coro_wrapper_clear

;; coro_wrapper_traverse(rdi = PyCoroWrapperObject*, r14 = visit) -> 0
DEF_FUNC_LOCAL coro_wrapper_traverse, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyCoroWrapperObject.cw_coro]
    VISIT_PTR rdi
    mov rdi, [rbx + PyCoroWrapperObject.gi_return_value]
    VISIT_V rdi, rax
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC coro_wrapper_traverse

;; coro_wrapper_dealloc(rdi = PyCoroWrapperObject*) -> void
DEF_FUNC_LOCAL coro_wrapper_dealloc, 8
    push rbx
    mov rbx, rdi
    call coro_wrapper_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC coro_wrapper_dealloc

;; coro_wrapper_iternext(rdi = PyCoroWrapperObject*) -> yielded Value or 0
CWX_SELF  equ 8
CWX_FRAME equ 16
DEF_FUNC_LOCAL coro_wrapper_iternext, CWX_FRAME
    mov [rbp - CWX_SELF], rdi
    mov rdi, [rdi + PyCoroWrapperObject.cw_coro]
    call gen_iternext
    test rax, rax
    jnz .cwx_out
    ; Copy wrapped coroutine's gi_return_value so op_send / next() see it.
    mov rdi, [rbp - CWX_SELF]
    mov rcx, [rdi + PyCoroWrapperObject.cw_coro]
    mov rcx, [rcx + PyGenObject.gi_return_value]
    INCREF_V rcx, rdx
    mov rdx, [rdi + PyCoroWrapperObject.gi_return_value]
    mov [rdi + PyCoroWrapperObject.gi_return_value], rcx
    XDECREF_V rdx, r8
    xor eax, eax
.cwx_out:
    leave
    ret
END_FUNC coro_wrapper_iternext

;; coro_wrapper_send(rdi = args, rsi = nargs) -> yielded Value or 0
;; Fails: 0
CWS_A1    equ 8
CWS_A0    equ 16
CWS_FRAME equ 16
DEF_FUNC coro_wrapper_send, CWS_FRAME
    cmp rsi, 2
    jne .cws_bad
    mov rax, [rdi]
    mov rax, [rax + PyCoroWrapperObject.cw_coro]
    mov [rbp - CWS_A0], rax
    mov rax, [rdi + ARG1]
    mov [rbp - CWS_A1], rax
    lea rdi, [rbp - CWS_A0]
    call _gen_send_impl         ; err: propagate
    leave
    ret
.cws_bad:
    FAIL exc_TypeError_type, "send() takes exactly one argument", .cws_fail
.cws_fail:
    RET_NULL
    leave
    ret
END_FUNC coro_wrapper_send

;; coro_wrapper_throw(rdi = args, rsi = nargs) -> yielded Value or 0
;; Fails: 0
CWT_A3    equ 8
CWT_A2    equ 16
CWT_A1    equ 24
CWT_A0    equ 32
CWT_FRAME equ 32
DEF_FUNC coro_wrapper_throw, CWT_FRAME
    cmp rsi, 2
    jb .cwt_bad
    cmp rsi, 4
    ja .cwt_bad
    mov rax, [rdi]
    mov rax, [rax + PyCoroWrapperObject.cw_coro]
    mov [rbp - CWT_A0], rax
    mov rax, [rdi + ARG1]
    mov [rbp - CWT_A1], rax
    cmp rsi, 3
    jb .cwt_call
    mov rax, [rdi + ARG2]
    mov [rbp - CWT_A2], rax
    cmp rsi, 4
    jb .cwt_call
    mov rax, [rdi + ARG3]
    mov [rbp - CWT_A3], rax
.cwt_call:
    lea rdi, [rbp - CWT_A0]
    call _gen_throw_impl        ; err: propagate
    leave
    ret
.cwt_bad:
    FAIL exc_TypeError_type, "throw() takes from 1 to 3 positional arguments", .cwt_fail
.cwt_fail:
    RET_NULL
    leave
    ret
END_FUNC coro_wrapper_throw

;; coro_wrapper_close(rdi = args, rsi = nargs) -> None or 0
;; Fails: 0
CWC_A0    equ 8
CWC_FRAME equ 16
DEF_FUNC coro_wrapper_close, CWC_FRAME
    cmp rsi, 1
    jne .cwc_bad
    mov rax, [rdi]
    mov rax, [rax + PyCoroWrapperObject.cw_coro]
    mov [rbp - CWC_A0], rax
    lea rdi, [rbp - CWC_A0]
    call _gen_close_impl        ; err: propagate
    leave
    ret
.cwc_bad:
    FAIL exc_TypeError_type, "close() takes no arguments", .cwc_fail
.cwc_fail:
    RET_NULL
    leave
    ret
END_FUNC coro_wrapper_close

;; coro_wrapper_method_iter(rdi = args, rsi = nargs) -> self
;; Fails: 0
DEF_FUNC coro_wrapper_method_iter
    NO_KEYWORDS_RET "__iter__() takes no keyword arguments", .cwdi_fail
    cmp rsi, 1
    jne .cwdi_bad
    mov rax, [rdi]
    INCREF rax
    leave
    ret
.cwdi_bad:
    FAIL exc_TypeError_type, "__iter__() takes no arguments", .cwdi_fail
.cwdi_fail:
    RET_NULL
    leave
    ret
END_FUNC coro_wrapper_method_iter

section .rodata
coro_wrapper_name: db "coroutine_wrapper", 0

section .data
align 8
global coro_wrapper_type
coro_wrapper_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq coro_wrapper_name        ; tp_name
    dq PyCoroWrapperObject_size ; tp_basicsize
    dq coro_wrapper_dealloc     ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq coro_wrapper_iter        ; tp_iter
    dq coro_wrapper_iternext    ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict (populated in methods/init.asm)
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL | TYPE_FLAG_HAS_GI_RETVAL ; tp_flags
    dq 0                        ; tp_bases
    dq coro_wrapper_traverse    ; tp_traverse
    dq coro_wrapper_clear       ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
