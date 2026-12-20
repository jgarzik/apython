; opcodes/call_spec.asm - the specialized call
;
; CALL had no specialization at all where CPython 3.12 has seventeen, and a
; profile of a call-heavy benchmark put roughly half its instructions in the
; call machinery: op_call 12%, func_call 8%, frame_new and frame_free 15%,
; eval_frame and eval_return 17%.
;
; This takes the first two.  A call whose callable is a plain Python function
; and whose arguments exactly fill its parameters needs none of op_call's
; 104-byte frame, its tp_call indirection, its profiling gate or its cleanup
; loop, and none of func_call's prologue, keyword handling or six binder
; phases -- func.asm already isolates exactly this predicate and calls it "the
; shape almost every call has".
;
; Both call shapes are handled, because the second is the one that matters for
; object-oriented code: LOAD_ATTR_METHOD leaves [method, self] on the stack
; with self already contiguous with the arguments, so a method call is the
; plain case with one more argument and the callable one slot deeper.  That
; layout exists precisely so no argument array has to be built.
;
; The frame is now pushed WITHOUT a C-level call: the handler builds it, writes
; PyFrame.entry_kind, and jumps into eval_frame rather than calling it.
; eval_return reads that field while the frame is still current, restores the
; caller exactly as it always did, and jumps to eval_inline_resume below
; instead of returning.  What is still shared, unchanged, is eval_frame's whole
; prologue and eval_return's whole restore -- the 19-word state block, the
; handled_exception swap, prev_frame linking, eval_base_rsp, the recursion
; count and the trace hooks.
;
; The frame allocation is still frame_new's.
;
; A generator, coroutine or async generator is refused at the guard.  Such a
; call returns with the frame still live -- op_return_generator hands it to the
; generator object and func_call reads instr_ptr to decide not to free it --
; and this handler frees unconditionally.  That guard is load-bearing twice
; over: the unconditional frame_free is also what lets the arguments' stack
; references be MOVED into the frame rather than copied.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
section .text.hot

extern opcode_table
extern eval_frame_inline
extern eval_exception_unwind
extern frame_alloc_inline
extern frame_free
extern func_type
extern builtins_dict_global
extern obj_decref
extern obj_decref_local_zero
extern obj_decref_shared_p
extern op_call

; Inline fast-free for clean datastack frames in eval_inline_resume.
; Expects r9 = callee PyFrame*, r15 = ThreadState*, rsp 16-byte aligned.
; Releases localsplus while r9 is still on the datastack (a local's __del__
; may push new datastack frames above us), then rewinds frame_datastack_top
; and drops frame->code.  Falls back to frame_free if frame_obj/instr_ptr/
; exc_state is non-zero or if r9 came from the heap frame pool.
%macro INLINE_FRAME_FREE 0
    mov rax, [r9 + PyFrame.frame_obj]
    or rax, [r9 + PyFrame.instr_ptr]
    or rax, [r9 + PyFrame.exc_state]
    jnz %%slow
    cmp r9, [r15 + ThreadState.frame_datastack_base]
    jb %%slow
    cmp r9, [r15 + ThreadState.frame_datastack_end]
    jae %%slow

    mov eax, [r9 + PyFrame.nlocalsplus]
    test eax, eax
    jz %%pop_ds
    lea r8, [r9 + PyFrame.localsplus]
    lea r10, [r8 + rax*8]
    mov edx, [r15 + ThreadState.ts_tid]
    mov rsi, [rel v_ptr_max_m1]
%%loop:
    mov rdi, [r8]
    lea rax, [rdi - 1]
    cmp rax, rsi
    ja %%next
    mov eax, [rdi + PyObject.ob_tid]
    test eax, eax
    jz %%next
    cmp eax, edx
    jne %%nonlocal
    dec dword [rdi + PyObject.ob_ref_local]
    jz %%zero
%%next:
    add r8, 8
    cmp r8, r10
    jb %%loop
%%pop_ds:
    mov rdi, [r9 + PyFrame.code]
    mov [r15 + ThreadState.frame_datastack_top], r9
    DECREF_OBJ_VM rdi, rcx
    COLD_BEGIN
%%zero:
    push r9
    push r8
    push r10
    push r10                            ; 4 pushes keep 16-byte alignment
    call obj_decref_local_zero
    pop r10
    pop r10
    pop r8
    pop r9
    mov edx, [r15 + ThreadState.ts_tid]
    mov rsi, [rel v_ptr_max_m1]
    jmp %%next
%%nonlocal:
    cmp eax, REF_TID_SHARDED
    jne %%remote
    mov eax, [rdi + PyObject.ob_ref_local]
    dec dword [r15 + ThreadState.ts_sharded_rc + rax*4]
    jmp %%next
%%remote:
    call obj_decref_shared_p            ; preserves all GPRs except rdi
    jmp %%next
%%slow:
    mov rdi, r9
    call frame_free
    jmp %%done
    COLD_END
%%done:
%endmacro

section .text.hot

;; ============================================================================
;; op_call_py_exact_args (23) -> nothing; replaces the call sequence with its result
;;
;; Guards, in the order that rejects soonest:
;;   - no keyword names pending
;;   - the callable is exactly a Python function
;;   - its parameters are exactly filled: argcount matches, no keyword-only
;;     parameters, no *args or **kwargs
;;   - it is not a generator, coroutine or async generator
;;
;; CALL carries an oparg, so the deopt jumps to op_call with ecx intact rather
;; than rewinding rbx.  Nothing is popped before the last guard.
;;
;; Stack, top last:  func_or_null, callable_or_self, arg0 .. argN-1
;; A NULL in the first slot means the second is the function and the arguments
;; are the N; a non-NULL means the first is the method, the second is self, and
;; the arguments are self plus the N.  Either way N+2 slots go and one comes
;; back, and the values to release are the arguments plus the callable -- which
;; is the slot immediately below them in both shapes.
;; ============================================================================
;; No frame is allocated here: the fast path spills nothing across calls, and
;; the slow path's call to frame_pool_get runs with rsp already 16-byte aligned
;; (handlers are entered aligned via jmp, and DEF_FUNC_BARE preserves that).
DEF_FUNC_BARE op_call_py_exact_args
    ; ecx is the oparg and must survive to .cpe_deopt, so nothing before the
    ; last guard touches rcx.
    cmp qword [r15 + ThreadState.kw_names_pending], 0
    jne .cpe_deopt

    mov r8d, ecx
    add r8d, 2
    neg r8
    mov r9, [r13 + r8*8]                ; func_or_null
    mov r10d, ecx                       ; the callee's argument count
    test r9, r9
    jz .cpe_plain
    inc r10d                            ; self is an argument too
    mov rdi, r9                         ; and the method is the callable
    jmp .cpe_have_callable
.cpe_plain:
    mov rdi, [r13 + r8*8 + 8]
.cpe_have_callable:
    V_TEST_PTR rdi, rax
    ja .cpe_deopt
    lea rax, [rel func_type]
    cmp [rdi + PyObject.ob_type], rax
    jne .cpe_deopt

    PUBLISH_FRAME
    movzx r8d, byte [rel rt_threaded]
    test r8d, r8d
    jz .cpe_read_code
    IC_READ_LOCK_VM
.cpe_read_code:
    mov rax, [rdi + PyFuncObject.func_code]
    cmp r10d, [rax + PyCodeObject.co_argcount]
    jne .cpe_unlock_deopt
    cmp dword [rax + PyCodeObject.co_kwonlyargcount], 0
    jne .cpe_unlock_deopt
    test dword [rax + PyCodeObject.co_flags], \
         CO_VARARGS | CO_VARKEYWORDS | CO_GENERATOR | CO_COROUTINE | \
         CO_ASYNC_GENERATOR
    jnz .cpe_unlock_deopt

    INCREF_OBJ_VM rax, rdx
    test r8d, r8d
    jz .cpe_size
    IC_READ_UNLOCK_VM
.cpe_size:
    ; The frame's size, in 64 bits.  co_nlocalsplus and co_stacksize are 32-bit
    ; fields out of a .pyc, and adding them in 32 would let a crafted pair near
    ; 2**31 wrap to a small total -- frame_new makes the same point.
    mov r8d, [rax + PyCodeObject.co_nlocalsplus]
    mov r9d, [rax + PyCodeObject.co_stacksize]
    add r9, r8
    shl r9, 3
    add r9, FRAME_HEADER_SIZE

    ; The frame comes off the datastack: an add and a compare.  It can, because
    ; this handler's guards refuse the three shapes that return with a frame
    ; still live, so an inline frame is always released by the resume of the
    ; call that made it and these frames nest -- src/frame.asm's header over
    ; frame_alloc_inline is where that argument is written out.
    ;
    ; Before the first inline call top and end are both zero, so the compare
    ; fails and the region gets made below; after it, this is the whole
    ; allocation.
    mov r11, [r15 + ThreadState.frame_datastack_top]
    lea rdx, [r11 + r9]
    cmp rdx, [r15 + ThreadState.frame_datastack_end]
    ja .cpe_frame_slow
    mov [r15 + ThreadState.frame_datastack_top], rdx

.cpe_frame_ready:
    ; frame_new's header, minus what this path already knows.  prev_frame is
    ; not zeroed: eval_frame overwrites it from eval_saved_r12 a few
    ; instructions later, and nothing runs in between.
    mov [r11 + PyFrame.code], rax
    mov rdx, [rdi + PyFuncObject.func_globals]
    mov [r11 + PyFrame.globals], rdx
    mov rdx, [rdi + PyFuncObject.func_builtins]
    test rdx, rdx
    jnz .cs_store_b
    mov rdx, [rel builtins_dict_global]
.cs_store_b:
    mov [r11 + PyFrame.builtins], rdx
    mov edx, [rdi + PyFuncObject.func_ns_flags]
    mov [r11 + PyFrame.ns_flags], edx
    mov [r11 + PyFrame.func_obj], rdi
    mov qword [r11 + PyFrame.locals], 0     ; a function call has fast locals
    FRAME_INIT_TRANSIENT r11
    mov [r11 + PyFrame.nlocalsplus], r8d

    ; How the frame is entered, and what the resume has to undo: N+2 slots go,
    ; whichever of the two call shapes this was.
    mov dword [r11 + PyFrame.entry_kind], FRAME_ENTRY_INLINE
    lea edx, [rcx + 2]
    mov [r11 + PyFrame.entry_slots], edx

    lea rdx, [r11 + PyFrame.localsplus]
    lea rsi, [rdx + r8*8]
    mov [r11 + PyFrame.stack_base], rsi

    ; Every parameter has an argument, so the bind is a copy.  Defaults need no
    ; test: a default could not apply to a parameter that already has one.
    ;
    ; And it is a copy in the ownership sense too: the stack slot's reference
    ; MOVES into the frame, which is what CPython's CALL_PY_EXACT_ARGS does.
    ; The slots below are popped and never read again, and frame_free releases
    ; every localsplus entry unconditionally -- which this handler's own guards
    ; guarantee runs, because they exclude the generator, coroutine and async
    ; generator shapes, the only ones that return with the frame still live.
    ; So the pair of refcount operations per argument becomes none, on the path
    ; every Python call takes.
    ;
    ; Nothing sees the slots twice in the window between: neither the value
    ; stack nor localsplus is reached by any tp_traverse -- an interpreter
    ; frame is pool-allocated and untracked, and frameobj_traverse walks
    ; f_back, f_globals, f_locals and f_trace -- so the collector cannot
    ; subtract two references where only one exists.
    ;
    ; And it is the frame's initialisation as well.  frame_new zeroed every
    ; slot and this loop then overwrote the first ones; here only the slots
    ; BEYOND the arguments -- the cells, the frees and the locals a function
    ; has not assigned yet -- need zeroing.
    xor edx, edx
    test r10d, r10d
    jz .cpe_zero_rest
    mov r9, r10
    neg r9
    lea r9, [r13 + r9*8]                ; the first argument on the value stack
.cpe_bind:
    mov rsi, [r9 + rdx*8]
    mov [r11 + PyFrame.localsplus + rdx*8], rsi
    inc edx
    cmp edx, r10d
    jb .cpe_bind
.cpe_zero_rest:
    cmp edx, r8d
    jae .cpe_run
.cpe_zero:
    mov qword [r11 + PyFrame.localsplus + rdx*8], 0
    inc edx
    cmp edx, r8d
    jb .cpe_zero

.cpe_run:
    ; Hand the frame to eval_frame_inline WITHOUT calling it (rax = code,
    ; rdi = callee frame, r12 = caller frame with disp_ip/disp_sp published,
    ; r15 = ThreadState*, rsp 16-byte aligned).
    ;
    ; rbx is deliberately NOT advanced past the CACHE entries here:
    ; PUBLISH_FRAME left disp_ip pointing at the CALL word, which the
    ; unwinder reads on exception and eval_inline_resume advances by 8.
    mov rdi, r11
    jmp eval_frame_inline

.cpe_frame_slow:
    ; Out of line, and the only place this handler calls anything: the region
    ; does not exist yet, or has no room and the pool has to serve.  Four
    ; pushes, so rsp keeps the alignment it was entered with.
    push rcx
    push r10
    push rdi
    push rax
    mov rdi, r9
    call frame_alloc_inline
    mov r11, rax
    pop rax
    pop rdi
    pop r10
    pop rcx
    ; r8 held co_nlocalsplus and is caller-saved, so the call above took it.
    ; Re-reading it is one instruction and this arm is not the hot one; pushing
    ; it would have cost the alignment a second slot as well.
    mov r8d, [rax + PyCodeObject.co_nlocalsplus]
    jmp .cpe_frame_ready

.cpe_unlock_deopt:
    test r8d, r8d
    jz .cpe_deopt
    IC_READ_UNLOCK_VM
.cpe_deopt:
    mov byte [rbx - 2], OP_CALL
    jmp op_call
END_FUNC op_call_py_exact_args

;; ============================================================================
;; op_call_bound_method (24) -> eval_frame_inline (replaces CALL for method_type)
;;
;; Inline-frame call specialization for bound Python methods (`f = obj.m; f(x)`).
;; Stack: NULL, bound_method, arg0 .. argN-1.  Pre-binds localsplus[0] = im_self
;; (with an owned INCREF; bound_method stays on the caller's stack until
;; eval_inline_resume releases it) and steals arg0 .. argN-1 into localsplus[1..N].
;; Uses FRAME_ENTRY_INLINE directly so eval_inline_resume needs no new branch.
;; ============================================================================
DEF_FUNC_BARE op_call_bound_method
    cmp qword [r15 + ThreadState.kw_names_pending], 0
    jne .cbm_deopt

    mov r8d, ecx
    add r8d, 2
    neg r8
    cmp qword [r13 + r8*8], 0           ; plain call shape (func_or_null == NULL)
    jne .cbm_deopt
    mov r9, [r13 + r8*8 + 8]            ; bound_method
    V_TEST_PTR r9, rax
    ja .cbm_deopt
    extern method_type
    IS_OBJ_TYPE r9, method_type
    jne .cbm_deopt

    mov rdi, [r9 + PyMethodObject.im_func]
    V_TEST_PTR rdi, rax
    ja .cbm_deopt
    IS_OBJ_TYPE rdi, func_type
    jne .cbm_deopt
    mov r14, [r9 + PyMethodObject.im_self] ; callee-saved; survives slow frame alloc

    PUBLISH_FRAME
    movzx r8d, byte [rel rt_threaded]
    test r8d, r8d
    jz .cbm_read_code
    IC_READ_LOCK_VM
.cbm_read_code:
    mov rax, [rdi + PyFuncObject.func_code]
    lea r10d, [ecx + 1]                 ; im_self + N stack args
    cmp r10d, [rax + PyCodeObject.co_argcount]
    jne .cbm_unlock_deopt
    cmp dword [rax + PyCodeObject.co_kwonlyargcount], 0
    jne .cbm_unlock_deopt
    test dword [rax + PyCodeObject.co_flags], \
         CO_VARARGS | CO_VARKEYWORDS | CO_GENERATOR | CO_COROUTINE | \
         CO_ASYNC_GENERATOR
    jnz .cbm_unlock_deopt

    INCREF_OBJ_VM rax, rdx
    test r8d, r8d
    jz .cbm_size
    IC_READ_UNLOCK_VM
.cbm_size:
    mov r8d, [rax + PyCodeObject.co_nlocalsplus]
    mov r9d, [rax + PyCodeObject.co_stacksize]
    add r9, r8
    shl r9, 3
    add r9, FRAME_HEADER_SIZE

    mov r11, [r15 + ThreadState.frame_datastack_top]
    lea rdx, [r11 + r9]
    cmp rdx, [r15 + ThreadState.frame_datastack_end]
    ja .cbm_frame_slow
    mov [r15 + ThreadState.frame_datastack_top], rdx

.cbm_frame_ready:
    mov [r11 + PyFrame.code], rax
    mov rdx, [rdi + PyFuncObject.func_globals]
    mov [r11 + PyFrame.globals], rdx
    mov rdx, [rdi + PyFuncObject.func_builtins]
    test rdx, rdx
    jnz .cbm_store_b
    mov rdx, [rel builtins_dict_global]
.cbm_store_b:
    mov [r11 + PyFrame.builtins], rdx
    mov edx, [rdi + PyFuncObject.func_ns_flags]
    mov [r11 + PyFrame.ns_flags], edx
    mov [r11 + PyFrame.func_obj], rdi
    mov qword [r11 + PyFrame.locals], 0
    FRAME_INIT_TRANSIENT r11
    mov [r11 + PyFrame.nlocalsplus], r8d
    mov dword [r11 + PyFrame.entry_kind], FRAME_ENTRY_INLINE
    lea edx, [rcx + 2]
    mov [r11 + PyFrame.entry_slots], edx

    lea rdx, [r11 + PyFrame.localsplus]
    lea rsi, [rdx + r8*8]
    mov [r11 + PyFrame.stack_base], rsi

    ; localsplus[0] = im_self (owned ref); localsplus[1..N] = stolen stack args.
    INCREF_V_VM r14, rdx
    mov [r11 + PyFrame.localsplus], r14
    mov edx, 1
    test ecx, ecx
    jz .cbm_zero_rest
    mov r9d, ecx
    neg r9
    lea r9, [r13 + r9*8]                ; &arg0 on value stack
    xor esi, esi
.cbm_bind:
    mov r10, [r9 + rsi*8]
    mov [r11 + PyFrame.localsplus + rdx*8], r10
    inc esi
    inc edx
    cmp esi, ecx
    jb .cbm_bind
.cbm_zero_rest:
    cmp edx, r8d
    jae .cbm_run
.cbm_zero:
    mov qword [r11 + PyFrame.localsplus + rdx*8], 0
    inc edx
    cmp edx, r8d
    jb .cbm_zero
.cbm_run:
    mov rdi, r11
    jmp eval_frame_inline

.cbm_frame_slow:
    push rcx
    push r10
    push rdi
    push rax
    mov rdi, r9
    call frame_alloc_inline
    mov r11, rax
    pop rax
    pop rdi
    pop r10
    pop rcx
    mov r8d, [rax + PyCodeObject.co_nlocalsplus]
    jmp .cbm_frame_ready

.cbm_unlock_deopt:
    test r8d, r8d
    jz .cbm_deopt
    IC_READ_UNLOCK_VM
.cbm_deopt:
    mov byte [rbx - 2], OP_CALL
    jmp op_call
END_FUNC op_call_bound_method

;; ============================================================================
;; eval_inline_resume(r9 = the frame just left, r11 = a deferred exception or 0,
;;                    rax:rdx = the returned Value) -> nothing; dispatches on
;;                    in the caller, or unwinds
;;
;; The far side of the jump above.
;;
;; eval_return jumps here in place of returning, having already restored
;; rbx, r12, r13, r14, rbp, and all thirteen scoped globals.
;;
;;   r9  = the frame just left, to free
;;   r11 = an exception whose release eval_return deferred to here, or 0
;;   rax:rdx = the returned Value; rax == 0 means the callee is unwinding
;;
;; Two ordering constraints must be preserved: the deferred exception release
;; runs before frame_free (so any __del__ executes in the caller's context),
;; and entry_slots is read before frame_free returns the frame to the pool.
;; ============================================================================
DEF_FUNC_BARE eval_inline_resume  ; lint: callee-saved (eval loop VM regs)
    ; The stack top first, while the frame is still there to be asked.  r13 is
    ; callee-saved, so lowering it now means nothing below has to carry the
    ; count across a call -- and the slots are still physically there, which is
    ; what makes finding the callable below work.
    mov r10d, dword [r9 + PyFrame.entry_slots]
    shl r10, 3
    sub r13, r10                        ; N+2 slots go, whichever shape it was

    ; Only rax holds the returned Value.  Carry it across the calls below in
    ; r14 (free callee-saved handler scratch) instead of spilling to the stack.
    mov r14, rax

    cmp dword [r9 + PyFrame.entry_kind], FRAME_ENTRY_INLINE
    jne .eir_init

    ; The exception eval_return deferred, released before the frame is freed,
    ; which is the order it had: eval_return did this last and the caller did
    ; frame_free first.  Its point is that a __del__ runs where the caller's
    ; next opcode would, and that is here.
    test r11, r11
    jz .eir_no_deferred
    push r9
    push r9                             ; twice: rsp keeps its alignment
    mov rdi, r11
    call obj_decref
    pop r9
    pop r9
.eir_no_deferred:
    INLINE_FRAME_FREE

    ; Release the callable, and only the callable.  The arguments' references
    ; went into the frame at .cpe_bind and frame_free has just given them back;
    ; releasing them here as well would be one DECREF too many.
    ;
    ; Which slot it is depends on the call's shape, and the stack still says
    ; which: the deepest of the consumed slots is the method in one shape and a
    ; NULL in the other, and in the second the callable is the slot above it.
    mov rdi, [r13]
    test rdi, rdi
    jnz .eir_have_callable
    mov rdi, [r13 + 8]
.eir_have_callable:
    DECREF_V_VM rdi, rcx

    mov rax, r14
    test rax, rax
    jz .eir_propagate
    VPUSH rax
    add rbx, 8                          ; skip 2B CALL + 3 CACHE entries (6B)
    ; A specialised handler is a second copy of the generic one, and a check
    ; added to only one of them shows up only on cold sites.
    CHECK_EVAL_SIGNALS
    DISPATCH

.eir_propagate:
    ; The callee raised and found no handler.  rbx is still the CALL's own
    ; address, which is what the unwinder reads out of PyFrame.disp_ip.
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.eir_init:
    cmp dword [r9 + PyFrame.entry_kind], FRAME_ENTRY_PROP_SET
    je .eir_prop_set
    ; FRAME_ENTRY_INIT: __init__ just finished on a newly allocated instance.
    ; [r13] = self (owned), [r13 + 8] = cls (owned), [r9 + func_obj] = init_func (owned).
    push qword [r13]                    ; [rsp + 8] = self
    push qword [r9 + PyFrame.func_obj]  ; [rsp] = init_func
    test r11, r11
    jz .eir_init_no_def
    push r9
    push r9
    mov rdi, r11
    call obj_decref
    pop r9
    pop r9
.eir_init_no_def:
    INLINE_FRAME_FREE
    pop rdi                             ; init_func
    push qword [r13 + 8]                ; [rsp] = cls (keeps 16-byte alignment)
    DECREF_OBJ_VM rdi, rcx
    pop rdi                             ; cls
    sub rsp, 8                          ; keep 16-byte alignment across cls decref
    DECREF_OBJ_VM rdi, rcx
    add rsp, 8
    pop rdi                             ; self
    test r14, r14
    jz .eir_init_drop_self
    IS_NONE r14
    jne .eir_init_bad_ret
    VPUSH rdi
    add rbx, 8                          ; skip 2B CALL + 3 CACHE entries (6B)
    CHECK_EVAL_SIGNALS
    DISPATCH

.eir_init_bad_ret:
    DECREF_OBJ_VM rdi, rcx              ; release half-built instance
    CSTRING rdi, `__init__() should return None, not '\x01'`
    mov rsi, r14
    extern set_type_error_with_name
    call set_type_error_with_name
    DECREF_V_VM r14, rcx
    jmp .eir_propagate

.eir_init_drop_self:
    DECREF_OBJ_VM rdi, rcx
    jmp .eir_propagate

.eir_prop_set:
    ; FRAME_ENTRY_PROP_SET: @property setter finished.  obj and value were
    ; stolen into localsplus[0..1] (freed by frame_free); [r9 + func_obj] holds
    ; the pinned setter ref; r14 holds the setter's return value (0 on raise).
    push qword [r9 + PyFrame.func_obj]  ; [rsp + 8] = setter (owned)
    sub rsp, 8                          ; 16-aligned
    test r11, r11
    jz .eir_ps_no_def
    push r9
    push r9
    mov rdi, r11
    call obj_decref
    pop r9
    pop r9
.eir_ps_no_def:
    INLINE_FRAME_FREE
    add rsp, 8
    pop rdi                             ; setter (owned)
    DECREF_OBJ_VM rdi, rcx
    test r14, r14
    jz .eir_propagate
    DECREF_V_VM r14, rcx                ; discard setter return value
    add rbx, 10                         ; skip 2B STORE_ATTR + 8B CACHE
    CHECK_EVAL_SIGNALS
    DISPATCH
END_FUNC eval_inline_resume

;; ============================================================================
;; op_call_builtin_method (28) -> nothing; calls PyBuiltinObject directly
;;
;; Handles both unbound builtin methods (counts.get(k, 0), out.append(c)) and
;; plain builtin functions (len(x), ord(c), chr(i)).  Guards no pending kwargs,
;; no active sys.setprofile hook, exact builtin_func_type with func_self == 0
;; and func_kind != BUILTIN_KIND_PYWRAP, exact receiver ob_type == func_owner
;; (when func_owner != 0 and not ON_TYPE), and min_args/max_args bounds.
;;
;; Skips op_call's 104-byte stack frame, tp_call indirection, and
;; builtin_func_call's prologue/type_is_subtype walk.  Deopts jump to op_call
;; with ecx intact (preserves EXTENDED_ARG).
;; ============================================================================
DEF_FUNC_BARE op_call_builtin_method
    cmp qword [r15 + ThreadState.kw_names_pending], 0
    jne .cbm_deopt
    cmp qword [r15 + ThreadState.sys_profilefunc], 0
    jne .cbm_deopt

    mov r8d, ecx
    add r8d, 2
    neg r8
    mov rdi, [r13 + r8*8]               ; func_or_null
    mov r10d, ecx                       ; total_nargs
    test rdi, rdi
    jz .cbm_plain
    inc r10d                            ; method call: self is args[0]
    lea r9, [r13 + r8*8 + 8]            ; args_ptr = &self
    jmp .cbm_check_fn
.cbm_plain:
    mov rdi, [r13 + r8*8 + 8]           ; callable
    lea r9, [r13 + r8*8 + 16]           ; args_ptr = &arg0
.cbm_check_fn:
    V_TEST_PTR rdi, rax
    ja .cbm_deopt
    extern builtin_func_type
    extern method_descriptor_type
    extern wrapper_descriptor_type
    mov rdx, [rdi + PyObject.ob_type]
    lea rax, [rel method_descriptor_type]
    cmp rdx, rax
    je .cbm_type_ok
    lea rax, [rel builtin_func_type]
    cmp rdx, rax
    je .cbm_type_ok
    lea rax, [rel wrapper_descriptor_type]
    cmp rdx, rax
    jne .cbm_deopt
.cbm_type_ok:
    cmp qword [rdi + PyBuiltinObject.func_self], 0
    jne .cbm_deopt
    cmp qword [rdi + PyBuiltinObject.func_kind], BUILTIN_KIND_PYWRAP
    je .cbm_deopt

    ; Receiver type guard for unbound method descriptors (func_owner != 0)
    mov rdx, [rdi + PyBuiltinObject.func_owner]
    test rdx, rdx
    jz .cbm_check_arity
    cmp qword [rdi + PyBuiltinObject.func_kind], BUILTIN_KIND_ON_TYPE
    je .cbm_check_arity
    test r10d, r10d
    jz .cbm_deopt
    mov rax, [r9]                       ; args[0] = self
    V_TEST_PTR rax, r11
    ja .cbm_deopt
    cmp [rax + PyObject.ob_type], rdx   ; exact match (subclasses deopt)
    jne .cbm_deopt

.cbm_check_arity:
    mov rax, [rdi + PyBuiltinObject.min_args]
    test rax, rax
    jz .cbm_min_ok
    cmp r10, rax
    jl .cbm_deopt
.cbm_min_ok:
    mov rax, [rdi + PyBuiltinObject.max_args]
    cmp rax, -1
    je .cbm_call
    jge .cbm_have_max
    neg rax
    sub rax, 2
.cbm_have_max:
    cmp r10, rax
    jg .cbm_deopt

.cbm_call:
    ; Past the last guard.  Publish frame state and call func_ptr(args, nargs).
    PUBLISH_FRAME
    mov r14d, ecx                       ; r14 = nargs (free callee-saved scratch)
    mov rax, [rdi + PyBuiltinObject.func_ptr]
    mov rdx, rdi                        ; arg3 = the builtin, for a __new__
    mov rdi, r9                         ; arg1 = args_ptr
    mov rsi, r10                        ; arg2 = total_nargs
    call rax
    push rax                            ; [rsp + 8] = retval
    sub rsp, 8                          ; 16-byte align across DECREF_V_VM

    ; Pop & DECREF nargs args + shallower + deeper slot (matches op_call).
    test r14, r14
    jz .cbm_args_done
.cbm_decref_args:
    VPOP rdi
    DECREF_V_VM rdi, rsi
    dec r14
    jnz .cbm_decref_args
.cbm_args_done:
    VPOP rdi                            ; self or callable
    DECREF_V_VM rdi, rsi
    VPOP rdi                            ; callable or NULL
    XDECREF_V_VM rdi, rsi

    add rsp, 8
    pop rax                             ; retval
    test rax, rax
    jz .cbm_err

    VPUSH rax
    add rbx, 6                          ; skip 3 CACHE entries
    CHECK_EVAL_SIGNALS
    DISPATCH

.cbm_err:
    cmp qword [r15 + ThreadState.current_exception], 0
    jnz .cbm_unwind
    extern exc_SystemError_type
    extern set_exception
    SET_EXC exc_SystemError_type, "NULL result without error in call"
.cbm_unwind:
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.cbm_deopt:
    mov byte [rbx - 2], OP_CALL
    jmp op_call
END_FUNC op_call_builtin_method

;; ============================================================================
;; op_call_list_append_pop (222) -> fused CALL 1 (list.append) + POP_TOP
;;
;; Appends TOS directly into an exact list receiver, stealing the value stack's
;; reference (saving both item INCREF and DECREF) and skipping None push/POP_TOP.
;; Automatically despecialized to OP_CALL by eval_hook_thunk when hooks turn on.
;; ============================================================================
extern list_append_builtin_obj
extern list_type
extern list_append_slow
DEF_FUNC_BARE op_call_list_append_pop
    cmp qword [r15 + ThreadState.kw_names_pending], 0
    jne .clapp_deopt
    cmp qword [r15 + ThreadState.sys_profilefunc], 0
    jne .clapp_deopt
    cmp ecx, 1
    jne .clapp_deopt

    mov rax, [r13 - 24]                 ; method slot
    cmp rax, [rel list_append_builtin_obj]
    jne .clapp_deopt

    mov rdi, [r13 - 16]                 ; self slot
    V_TEST_PTR rdi, rdx
    ja .clapp_deopt
    lea rdx, [rel list_type]
    cmp [rdi + PyObject.ob_type], rdx
    jne .clapp_deopt

    OBJ_LOCK rdi
    mov r8, [rdi + PyListObject.ob_item]
    test r8, r8
    jz .clapp_slow
    mov r9, [rdi + PyListObject.ob_size]
    cmp r9, [rdi + PyListObject.allocated]
    jge .clapp_slow

    ; Steal the item's stack reference directly into ob_item[ob_size].
    mov r10, [r13 - 8]
    mov [r8 + r9 * 8], r10
    inc r9
    mov [rdi + PyListObject.ob_size], r9
    OBJ_UNLOCK rdi

    sub r13, 24                         ; pop item, self, immortal method
    PUBLISH_FRAME
    DECREF_OBJ_VM rdi, rdx              ; release self
    add rbx, 8                          ; skip 3 CACHE entries (6B) + POP_TOP (2B)
    CHECK_EVAL_SIGNALS
    DISPATCH

.clapp_slow:
    PUBLISH_FRAME
    mov rsi, [r13 - 8]                  ; item Value (steal=1)
    mov edx, 1
    mov r14, rdi                        ; save self in callee-saved scratch
    call list_append_slow               ; unlocks rdi; steals on 0
    ERR_M1 .clapp_err
    sub r13, 24
    PUBLISH_SP_VM
    mov rdi, r14
    DECREF_OBJ_VM rdi, rdx
    add rbx, 8
    CHECK_EVAL_SIGNALS
    DISPATCH

.clapp_err:
    VPOP rdi                            ; item was not stolen on error
    DECREF_V_VM rdi, rdx
    sub r13, 16                         ; self + immortal method
    mov rdi, r14
    DECREF_OBJ_VM rdi, rdx
    PUBLISH_SP_VM
    jmp eval_exception_unwind

.clapp_deopt:
    mov byte [rbx - 2], OP_CALL
    jmp op_call
END_FUNC op_call_list_append_pop

;; ============================================================================
;; op_call_list_append_pop_s1 (222, S1 mode) -> dispatches next opcode
;; Stack has [..., method, self]; r14 holds the item to append.
;; ============================================================================
DEF_FUNC_BARE op_call_list_append_pop_s1
    cmp qword [r15 + ThreadState.kw_names_pending], 0
    jne .clapps1_deopt
    cmp qword [r15 + ThreadState.sys_profilefunc], 0
    jne .clapps1_deopt
    cmp ecx, 1
    jne .clapps1_deopt

    mov rax, [r13 - 16]                 ; method slot
    cmp rax, [rel list_append_builtin_obj]
    jne .clapps1_deopt

    mov rdi, [r13 - 8]                  ; self slot
    V_TEST_PTR rdi, rdx
    ja .clapps1_deopt
    lea rdx, [rel list_type]
    cmp [rdi + PyObject.ob_type], rdx
    jne .clapps1_deopt

    OBJ_LOCK rdi
    mov r8, [rdi + PyListObject.ob_item]
    test r8, r8
    jz .clapps1_slow
    mov r9, [rdi + PyListObject.ob_size]
    cmp r9, [rdi + PyListObject.allocated]
    jge .clapps1_slow

    ; Steal r14 (TOS) directly into ob_item[ob_size].
    mov [r8 + r9 * 8], r14
    inc r9
    mov [rdi + PyListObject.ob_size], r9
    OBJ_UNLOCK rdi

    sub r13, 16                         ; pop self, immortal method
    PUBLISH_FRAME
    DECREF_OBJ_VM rdi, rdx              ; release self
    add rbx, 8                          ; skip 3 CACHE entries (6B) + POP_TOP (2B)
    CHECK_EVAL_SIGNALS
    DISPATCH

.clapps1_slow:
    ; Spill r14 to stack and fall into S0 .clapp_slow (OBJ_LOCK rdi still held).
    VPUSH r14
    jmp op_call_list_append_pop.clapp_slow

.clapps1_deopt:
    VPUSH r14
    mov byte [rbx - 2], OP_CALL
    jmp op_call
END_FUNC op_call_list_append_pop_s1

;; ============================================================================
;; op_call_type_plain (29) -> nothing; allocates heaptype instance directly
;;
;; Specializes 0-arg calls to a heap class whose MRO uses object.__new__ and
;; object.__init__ (ht_init_func == HT_INIT_TRIVIAL).  CACHE[+0..+3] holds the
;; verified non-zero tp_version.
;; ============================================================================
DEF_FUNC_BARE op_call_type_plain
    cmp qword [r15 + ThreadState.kw_names_pending], 0
    jne .ctp_deopt
    cmp qword [r15 + ThreadState.sys_profilefunc], 0
    jne .ctp_deopt
    test ecx, ecx
    jnz .ctp_deopt
    cmp qword [r13 - 16], 0             ; must be plain call (NULL, cls)
    jne .ctp_deopt
    mov rdi, [r13 - 8]                  ; cls
    V_TEST_PTR rdi, rax
    ja .ctp_deopt
    extern user_type_metatype
    IS_OBJ_TYPE rdi, user_type_metatype
    jne .ctp_deopt

    extern rt_threaded
    movzx r8d, byte [rel rt_threaded]
    test r8d, r8d
    jz .ctp_chk_ver
%ifdef NO_THREADED_IC
    jmp .ctp_deopt_mt
%endif
    IC_READ_LOCK_VM
.ctp_chk_ver:
    mov eax, [rdi + PyTypeObject.tp_version]
    test eax, eax
    jz .ctp_unlock_deopt
    cmp eax, dword [rbx]
    jne .ctp_unlock_deopt
    test r8d, r8d
    jz .ctp_alloc
    IC_READ_UNLOCK_VM

.ctp_alloc:
    PUBLISH_FRAME
    mov r14, rdi                        ; save cls across instance_new
    extern instance_new
    call instance_new                   ; rax = owned new instance
    sub r13, 16                         ; pop NULL and cls
    mov rdi, r14                        ; cls (instance_new INCREFed it, so rc >= 2)
    mov r14, rax                        ; hold new instance across decref
    DECREF_OBJ_VM rdi, rcx
    VPUSH r14
    add rbx, 6                          ; skip 3 CACHE entries
    CHECK_EVAL_SIGNALS
    DISPATCH

.ctp_unlock_deopt:
    test r8d, r8d
    jz .ctp_deopt
    IC_READ_UNLOCK_VM
.ctp_deopt_mt:
    mov byte [rbx - 2], OP_CALL
    jmp op_call
.ctp_deopt:
    cmp byte [rel rt_threaded], 0
    jne .ctp_deopt_mt
    mov dword [rbx], 0
    mov byte [rbx - 2], OP_CALL
    jmp op_call
END_FUNC op_call_type_plain

;; ============================================================================
;; op_call_type_init (34) -> nothing; allocates instance and inline-enters __init__
;;
;; Specializes plain calls to a heap class with object.__new__ and an exact-args
;; Python __init__ cached in PyHeapType.ht_init_func.  CACHE[+0..+3] holds the
;; verified non-zero tp_version.
;; ============================================================================
DEF_FUNC_BARE op_call_type_init
    cmp qword [r15 + ThreadState.kw_names_pending], 0
    jne .cti_deopt
    cmp qword [r15 + ThreadState.sys_profilefunc], 0
    jne .cti_deopt

    mov r8d, ecx
    add r8d, 2
    neg r8
    cmp qword [r13 + r8*8], 0           ; must be plain call (NULL, cls, args...)
    jne .cti_deopt
    mov r9, [r13 + r8*8 + 8]            ; cls
    V_TEST_PTR r9, rax
    ja .cti_deopt
    IS_OBJ_TYPE r9, user_type_metatype
    jne .cti_deopt

    PUBLISH_FRAME
    movzx r8d, byte [rel rt_threaded]
    test r8d, r8d
    jz .cti_chk_ver
%ifdef NO_THREADED_IC
    jmp .cti_deopt_mt
%endif
    IC_READ_LOCK_VM
.cti_chk_ver:
    mov eax, [r9 + PyTypeObject.tp_version]
    test eax, eax
    jz .cti_unlock_deopt
    cmp eax, dword [rbx]
    jne .cti_unlock_deopt
    mov rdi, [r9 + PyHeapType.ht_init_func]
    cmp rdi, HT_INIT_TRIVIAL
    jbe .cti_unlock_deopt
    mov rax, [rdi + PyFuncObject.func_code]
    lea r10d, [ecx + 1]                 ; self + nargs
    cmp r10d, [rax + PyCodeObject.co_argcount]
    jne .cti_unlock_deopt
    cmp dword [rax + PyCodeObject.co_kwonlyargcount], 0
    jne .cti_unlock_deopt
    test dword [rax + PyCodeObject.co_flags], \
         CO_VARARGS | CO_VARKEYWORDS | CO_GENERATOR | CO_COROUTINE | \
         CO_ASYNC_GENERATOR
    jnz .cti_unlock_deopt

    INCREF_OBJ_VM rax, rdx              ; owned code ref for new frame
    INCREF_OBJ_VM rdi, rdx              ; owned init_func ref for eval_inline_resume
    test r8d, r8d
    jz .cti_size
    IC_READ_UNLOCK_VM

.cti_size:
    mov r14, r9                         ; save cls across frame alloc + instance_new
    mov r8d, [rax + PyCodeObject.co_nlocalsplus]
    mov r9d, [rax + PyCodeObject.co_stacksize]
    add r9, r8
    shl r9, 3
    add r9, FRAME_HEADER_SIZE

    mov r11, [r15 + ThreadState.frame_datastack_top]
    lea rdx, [r11 + r9]
    cmp rdx, [r15 + ThreadState.frame_datastack_end]
    ja .cti_frame_slow
    mov [r15 + ThreadState.frame_datastack_top], rdx

.cti_frame_ready:
    mov [r11 + PyFrame.code], rax
    mov rdx, [rdi + PyFuncObject.func_globals]
    mov [r11 + PyFrame.globals], rdx
    mov rdx, [rdi + PyFuncObject.func_builtins]
    test rdx, rdx
    jnz .cti_store_b
    mov rdx, [rel builtins_dict_global]
.cti_store_b:
    mov [r11 + PyFrame.builtins], rdx
    mov edx, [rdi + PyFuncObject.func_ns_flags]
    mov [r11 + PyFrame.ns_flags], edx
    mov [r11 + PyFrame.func_obj], rdi
    mov qword [r11 + PyFrame.locals], 0
    FRAME_INIT_TRANSIENT r11
    mov [r11 + PyFrame.nlocalsplus], r8d
    mov dword [r11 + PyFrame.entry_kind], FRAME_ENTRY_INIT
    lea edx, [rcx + 2]
    mov [r11 + PyFrame.entry_slots], edx

    lea rdx, [r11 + PyFrame.localsplus]
    lea rsi, [rdx + r8*8]
    mov [r11 + PyFrame.stack_base], rsi

    ; Allocate the new instance; r11 (unlinked inline frame) and rcx (nargs)
    ; are saved across instance_new (2 pushes = 16-byte aligned).
    push r11
    push rcx
    mov rdi, r14
    call instance_new                   ; rax = owned new instance (rc = 1)
    pop rcx
    pop r11

    ; Park owned self ref in the NULL slot for eval_inline_resume to return,
    ; and take a second ref for localsplus[0] (released by frame_free).
    lea r9, [rcx + 2]
    neg r9
    mov [r13 + r9*8], rax
    INCREF_OBJ_VM rax, rdx
    mov [r11 + PyFrame.localsplus], rax

    ; Move arg0..argN-1 from the value stack into localsplus[1..N].
    mov r8d, [r11 + PyFrame.nlocalsplus]
    mov edx, 1
    test ecx, ecx
    jz .cti_zero_rest
    mov r9, rcx
    neg r9
    lea r9, [r13 + r9*8]
    xor esi, esi
.cti_bind:
    mov r10, [r9 + rsi*8]
    mov [r11 + PyFrame.localsplus + rdx*8], r10
    inc esi
    inc edx
    cmp esi, ecx
    jb .cti_bind
.cti_zero_rest:
    cmp edx, r8d
    jae .cti_run
.cti_zero:
    mov qword [r11 + PyFrame.localsplus + rdx*8], 0
    inc edx
    cmp edx, r8d
    jb .cti_zero

.cti_run:
    mov rdi, r11
    mov rax, [r11 + PyFrame.code]
    jmp eval_frame_inline

.cti_frame_slow:
    push rcx
    push rdi
    push rax
    push rax                            ; 4 pushes: keeps 16-byte alignment
    mov rdi, r9
    call frame_alloc_inline
    mov r11, rax
    pop rax
    pop rax
    pop rdi
    pop rcx
    mov r8d, [rax + PyCodeObject.co_nlocalsplus]
    jmp .cti_frame_ready

.cti_unlock_deopt:
    test r8d, r8d
    jz .cti_deopt
    IC_READ_UNLOCK_VM
.cti_deopt_mt:
    mov byte [rbx - 2], OP_CALL
    jmp op_call
.cti_deopt:
    cmp byte [rel rt_threaded], 0
    jne .cti_deopt_mt
    mov dword [rbx], 0
    mov byte [rbx - 2], OP_CALL
    jmp op_call
END_FUNC op_call_type_init
