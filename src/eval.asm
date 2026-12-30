; eval.asm - Bytecode evaluation loop
; Core dispatch loop and opcode table for the Python 3.12 interpreter
; Includes exception unwind mechanism

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
%include "syscall.inc"
section .text.hot

; External opcode handlers (defined in opcodes_*.asm files)
extern op_pop_top
extern op_push_null
extern op_return_value
extern op_return_const
extern op_load_const
extern op_load_fast
extern op_store_fast
extern op_load_global
extern op_load_global_module
extern op_load_global_builtin
extern op_load_attr_method_no_dict
extern op_load_attr_method_with_values
extern op_load_attr_instance_value
extern op_binary_op_and_int
extern op_binary_op_or_int
extern op_binary_op_xor_int
extern op_binary_op_remainder_int
extern op_compare_op_float
extern op_compare_op_float_lt_jf
extern op_compare_op_float_le_jf
extern op_compare_op_float_gt_jf
extern op_compare_op_float_ge_jf
extern op_compare_op_float_lt_jt
extern op_compare_op_float_le_jt
extern op_compare_op_float_gt_jt
extern op_compare_op_float_ge_jt
extern op_compare_op_float_ne_jt
extern op_compare_op_float_eq_jt
extern op_compare_op_str_eq
extern op_compare_op_str_ne_jt
extern op_compare_op_str_eq_jt
extern op_load_fast_load_fast
extern op_store_fast_load_fast
extern op_load_fast_load_const
extern op_store_fast_jump_backward
extern op_load_const_store_fast
extern op_binary_op_add_int_store_fast
extern op_binary_op_subtract_int_store_fast
extern op_for_iter_range_store_fast
extern op_load_name
extern op_store_name
extern op_store_global
extern op_binary_op
extern op_call
extern op_compare_op
extern op_pop_jump_if_false
extern op_pop_jump_if_true
extern op_jump_forward
extern op_jump_backward
extern op_copy
extern op_swap
extern op_unary_negative
extern op_unary_not
extern op_pop_jump_if_none
extern op_pop_jump_if_not_none
extern op_make_function
extern op_binary_subscr
extern op_store_subscr
extern op_build_tuple
extern op_build_list
extern op_build_map
extern op_build_const_key_map
extern op_unpack_sequence
extern op_get_iter
extern op_for_iter
extern op_end_for
extern op_list_append
extern op_list_extend
extern op_map_add
extern op_dict_update
extern op_dict_merge
extern op_unpack_ex
extern op_kw_names
extern op_is_op
extern op_contains_op
extern op_load_build_class
extern op_store_attr
extern op_load_attr
extern op_unary_invert
extern op_make_cell
extern op_load_closure
extern op_load_deref
extern op_store_deref
extern op_delete_deref
extern op_copy_free_vars
extern op_build_slice
extern op_binary_slice
extern op_store_slice
extern op_format_value
extern op_build_string
extern op_delete_fast
extern op_delete_name
extern op_delete_global
extern op_delete_attr
extern op_delete_subscr
extern op_load_fast_check
extern op_load_fast_and_clear
extern op_return_generator
extern op_yield_value
extern op_end_send
extern op_send
extern op_get_yield_from_iter
extern op_jump_backward_no_interrupt
extern op_call_intrinsic_1
extern op_call_function_ex
extern op_before_with
extern op_with_except_start
extern op_build_set
extern op_set_add
extern op_set_update
extern op_get_len
extern op_setup_annotations
extern op_load_locals
extern op_load_from_dict_or_globals
extern op_load_from_dict_or_deref
extern op_match_mapping
extern op_match_sequence
extern op_match_keys
extern op_match_class
extern op_call_intrinsic_2
extern op_load_super_attr
extern op_import_name
extern op_import_from
extern op_binary_subscr_list_int
extern op_unpack_sequence_tuple
extern op_unpack_sequence_two_tuple
extern op_store_attr_instance_value
extern op_store_attr_slot
extern op_store_attr_property
extern op_call_py_exact_args
extern op_call_bound_method
extern op_call_builtin_method
extern op_call_type_plain
extern op_call_type_init
extern op_call_list_append_pop
extern op_call_list_append_pop_s1
extern op_load_attr_slot
extern op_load_attr_module
extern op_load_attr_property
extern op_unpack_sequence_list
extern op_binary_subscr_tuple_int
extern op_store_subscr_list_int
extern op_binary_op_add_int
extern op_binary_op_subtract_int
extern op_compare_op_int
extern op_compare_op_int_jump_ae
extern op_compare_op_int_jump_a
extern op_compare_op_int_jump_ne
extern op_compare_op_int_jump_e
extern op_compare_op_int_jump_be
extern op_compare_op_int_jump_b
extern op_binary_op_add_float
extern op_binary_op_subtract_float
extern op_binary_op_multiply_float
extern op_binary_op_truediv_float
extern op_binary_op_multiply_int
extern op_binary_op_floordiv_int
extern op_binary_op_lshift_int
extern op_binary_op_rshift_int
extern op_binary_op_power_int
extern op_binary_op_truediv_int
extern op_binary_op_inplace_add_unicode
extern op_for_iter_list
extern op_for_iter_range

; Async opcode handlers
extern op_get_awaitable
extern op_get_aiter
extern op_get_anext
extern op_before_async_with
extern op_end_async_for
extern op_cleanup_throw

; State-1 (register-cached TOS in r14) opcode handlers (src/opcodes/stack_s1.asm)
extern op_cache_s1
extern op_nop_s1
extern op_pop_top_s1
extern op_return_value_s1
extern op_yield_value_s1
extern op_load_const_s1
extern op_load_fast_s1
extern op_load_fast_check_s1
extern op_store_fast_s1
extern op_load_fast_load_fast_s1
extern op_load_fast_load_const_s1
extern op_store_fast_load_fast_s1
extern op_store_fast_jump_backward_s1
extern op_jump_forward_s1
extern op_pop_jump_if_false_s1
extern op_pop_jump_if_true_s1
extern op_pop_jump_if_none_s1
extern op_pop_jump_if_not_none_s1
extern op_copy_s1
extern op_swap_s1
extern op_unary_negative_s1
extern op_unary_not_s1
extern op_unary_invert_s1
extern op_load_global_module_s1
extern op_load_global_builtin_s1
; Specialized State-1 handlers (src/opcodes/stack_s1_spec.asm)
extern op_binary_op_add_float_s1
extern op_binary_op_add_int_s1
extern op_binary_op_multiply_float_s1
extern op_binary_op_multiply_int_s1
extern op_binary_op_subtract_float_s1
extern op_binary_op_subtract_int_s1
extern op_binary_subscr_list_int_s1
extern op_binary_subscr_tuple_int_s1
extern op_compare_op_float_s1
extern op_compare_op_int_s1
extern op_load_attr_instance_value_s1
extern op_load_attr_slot_s1
extern op_load_attr_module_s1
extern op_load_attr_method_no_dict_s1
extern op_is_op_s1
extern op_store_subscr_list_int_s1
extern op_binary_op_truediv_float_s1
extern op_binary_op_floordiv_int_s1
extern op_binary_op_and_int_s1
extern op_binary_op_or_int_s1
extern op_binary_op_xor_int_s1
extern op_binary_op_remainder_int_s1
extern op_binary_op_lshift_int_s1
extern op_binary_op_rshift_int_s1
extern op_binary_op_truediv_int_s1
extern op_compare_op_int_jump_ae_s1
extern op_compare_op_int_jump_a_s1
extern op_compare_op_int_jump_ne_s1
extern op_compare_op_int_jump_e_s1
extern op_compare_op_int_jump_be_s1
extern op_compare_op_int_jump_b_s1
extern op_compare_op_float_lt_jf_s1
extern op_compare_op_float_le_jf_s1
extern op_compare_op_float_gt_jf_s1
extern op_compare_op_float_ge_jf_s1
extern op_compare_op_float_lt_jt_s1
extern op_compare_op_float_le_jt_s1
extern op_compare_op_float_gt_jt_s1
extern op_compare_op_float_ge_jt_s1
extern op_compare_op_float_ne_jt_s1
extern op_compare_op_float_eq_jt_s1
extern op_compare_op_str_eq_s1
extern op_compare_op_str_ne_jt_s1
extern op_compare_op_str_eq_jt_s1
extern op_binary_op_add_int_store_fast_s1
extern op_binary_op_subtract_int_store_fast_s1

; External error handler

; Exception infrastructure
extern exc_table_find_handler
extern exc_from_cstr
extern exc_set_context
extern obj_decref
extern sys_write
extern sys_exit
extern str_type

; Exception type singletons (for raising)

; ExceptionGroup support

; eval_frame(PyFrame *frame) -> PyObject*
; Main entry point: sets up registers from the frame and enters the dispatch loop.
; Returns NULL if an unhandled exception propagated out.
; rdi = frame
section .rodata
eval_no_frame_msg: db "exception raised outside the interpreter loop", 0
extern op_push_exc_info
extern op_pop_except
extern op_check_exc_match
extern op_check_eg_match
extern op_raise_varargs
extern op_reraise

extern fatal_error

section .text.hot

;; ============================================================================
;; eval_frame(rdi=PyFrame*) -> rax=Value (0 with exception pending on unwind)
;; ============================================================================
DEF_FUNC eval_frame
    cmp byte [rel perf_active], 0
    jne .perf
.entered:
    SAVE_EVAL_REGS
    mov r15, [gs:ThreadState.ts_self]   ; one gs load; the rest are base+disp

    ; r12 = frame
    mov r12, rdi

    ; Load code object from frame
    mov rax, [r12 + PyFrame.code]

    ; Check for generator resume (instr_ptr != 0 means resume)
    mov rbx, [r12 + PyFrame.instr_ptr]
    test rbx, rbx
    jnz .eval_resume            ; out of line, below the dispatch

    ; Normal entry: start from co_code beginning
    lea rbx, [rax + PyCodeObject.co_code]
    mov r13, [r12 + PyFrame.stack_base]

.eval_setup_consts:
    ; Derive the co_consts / co_names item pointers
    mov r14, [rax + PyCodeObject.co_consts]
    mov r14, [r14 + PyTupleObject.ob_item]

    mov rcx, [rax + PyCodeObject.co_names]
    mov rcx, [rcx + PyTupleObject.ob_item]

    ; Save caller's eval globals (for nested eval_frame calls).  The caller's
    ; IP and stack top already live in the caller's disp_ip and disp_sp.
    ; Link prev_frame from the same load of eval_saved_r12 so sys._getframe
    ; can walk f_back without a second ThreadState read.
    mov rax, [r15 + ThreadState.eval_saved_r12]
    mov [r12 + PyFrame.prev_frame], rax
    push rax
    push qword [r15 + ThreadState.eval_co_names]
    push qword [r15 + ThreadState.eval_co_consts]
    push qword [r15 + ThreadState.eval_base_rsp]

    ; KW_NAMES is per-call-site state: it names the keywords of the ONE call
    ; that follows it, and the callee is meant to consume it.  A builtin that
    ; ignores it leaves it set -- and __import__ runs a whole module body
    ; before returning, so the first class statement in that module read the
    ; importer's `fromlist=`/`level=` as its own class keywords and raised
    ; "__init_subclass__() takes no keyword arguments" from a module with no
    ; keyword arguments in it anywhere.  Scope it to the frame.  The tuple is
    ; borrowed from co_consts, so no refcounting.
    push qword [r15 + ThreadState.kw_names_pending]
    mov qword [r15 + ThreadState.kw_names_pending], 0
    ; One pad so the push list stays odd (ret + rbp + 5 eval regs + 7 = 14,
    ; 16-byte aligned).
    sub rsp, 8

    ; The exception being HANDLED is scoped to the frame as well.
    ;
    ; Two rules, and both are CPython's.  A frame that is handling nothing
    ; SHARES its caller's, which is what makes `except E: f()` give a raise
    ; inside f a __context__ of E -- CPython reaches the same answer by
    ; walking previous_item until it finds one that is set.  A frame that has
    ; its own -- only a generator or coroutine can, by suspending inside an
    ; except block -- swaps it in here and back out in eval_return.
    ;
    ; Which of the two it is, is PyFrame.exc_depth: the number of
    ; PUSH_EXC_INFOs this frame has run and not popped.
    mov rax, [r12 + PyFrame.exc_state]
    test rax, rax
    jnz .ef_own_exc
    mov rax, [r15 + ThreadState.handled_exception]        ; shared: keep it, count it
    test rax, rax
    jz .ef_exc_pushed
    INCREF rax
    jmp .ef_exc_pushed
.ef_own_exc:
    mov qword [r12 + PyFrame.exc_state], 0
    mov r11, [r15 + ThreadState.handled_exception]        ; ours to hold for the duration
    mov [r15 + ThreadState.handled_exception], rax        ; the frame's reference moves in
    mov rax, r11
.ef_exc_pushed:
    push rax

    ; Set globals for this frame
    mov [r15 + ThreadState.eval_co_consts], r14
    mov [r15 + ThreadState.eval_co_names], rcx
    ; sys._getframe(1).f_lineno reads the call site the caller published
    ; in PyFrame.disp_ip before entering this frame.
    mov [r15 + ThreadState.eval_saved_r12], r12
    ; Save machine stack pointer for exception unwind cleanup
    mov [r15 + ThreadState.eval_base_rsp], rsp

    ; Recursion guard.  Increment in a register to avoid a store-forwarding
    ; stall on the comparison immediately after.
    mov rax, [r15 + ThreadState.recursion_depth]
    inc rax
    mov [r15 + ThreadState.recursion_depth], rax
    mov rcx, [r15 + ThreadState.interp]
    cmp rax, [rcx + InterpState.recursion_limit]
    jg .eval_recursion_error
    ; A high Python recursion limit can outlive the thread's native stack.
    cmp rsp, [r15 + ThreadState.eval_stack_floor]
    jb .eval_recursion_error

    ; Check for pending throw (set by gen_throw before resume)
    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
    cmp byte [r15 + ThreadState.throw_pending], 0
    jne .throw_resume           ; out of line, below the dispatch

%ifdef EXC_STRICT
    ; A frame entered from C starts with nothing pending, or "0 AND an
    ; exception pending" cannot be read as a failure anywhere beneath it.
    cmp qword [r15 + ThreadState.current_exception], 0
    je .exc_strict_ok
    ud2
.exc_strict_ok:
%endif
    ; The 'call' event.  Here rather than earlier because the frame's globals
    ; and eval_base_rsp are in place by now, so a raise from the trace
    ; function unwinds through this frame and sys._getframe() inside the
    ; tracer sees it.  systrace_call is a load and a branch when nothing is
    ; set.
    cmp qword [r15 + ThreadState.systrace_any], 0
    je .no_trace_call
    extern systrace_call
    call systrace_call
    test eax, eax
    js .trace_call_raised
.no_trace_call:
    ; Its own dispatch, as every handler has: falling into eval_dispatch ran
    ; that function's alignment padding on every frame entry.
    DISPATCH

.perf:
    extern perf_eval_frame, perf_active
    leave
    jmp perf_eval_frame         ; which comes back through eval_frame_plain

.eval_resume:
    ; Generator resume: use saved IP and stack pointer
    mov r13, [r12 + PyFrame.stack_ptr]
    jmp .eval_setup_consts

.throw_resume:
    mov byte [r15 + ThreadState.throw_pending], 0
    ; A throw into a suspended frame is PY_THROW, which sys.settrace and
    ; sys.setprofile report as 'call' (monitor_throw, legacy_tracing.c) --
    ; close() and a dropped generator included.  The thrown exception is
    ; held aside while the tracer runs; one the tracer raises replaces it.
    cmp qword [r15 + ThreadState.systrace_any], 0
    je .throw_mon
    mov rax, [r15 + ThreadState.current_exception]
    mov qword [r15 + ThreadState.current_exception], 0
    push rax
    sub rsp, 8
    call systrace_call
    add rsp, 8
    pop rdi
    test eax, eax
    js .throw_trace_raised
    mov [r15 + ThreadState.current_exception], rdi
    jmp .throw_mon
.throw_trace_raised:
    call obj_decref                 ; the thrown exception, superseded
    jmp .throw_resume_unwind
.throw_mon:
    extern mon_exc_active
    cmp qword [rel mon_exc_active], 0
    je .throw_resume_unwind
    mov rdi, r12
    mov rsi, rbx
    extern mon_on_throw
    call mon_on_throw
.throw_resume_unwind:
    jmp eval_exception_unwind

.eval_recursion_error:
    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
    ; CPython refuses the call before the frame exists, so its traceback ends
    ; at the caller.  This frame is already up; keep it out of the report.
    mov byte [r15 + ThreadState.tb_suppress_frame], 1
    RAISE exc_RecursionError_type, "maximum recursion depth exceeded"

.trace_call_raised:
    ; A trace function that raised on the way into the frame.  The exception
    ; is pending; unwind from here, which is what the frame's own raise would
    ; have done.  Out of line, so it is not in the fall-through to dispatch.
    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
    jmp eval_exception_unwind
END_FUNC eval_frame

;; ============================================================================
;; eval_frame_plain(rdi=PyFrame*) -> rax=Value (0 with exception pending)
;; eval_frame for a caller that has been through perf_eval_frame.
;; ============================================================================
global eval_frame_plain
DEF_FUNC eval_frame_plain
    jmp eval_frame.entered
END_FUNC eval_frame_plain

;; ============================================================================
;; eval_frame_inline(rdi=PyFrame*, rax=PyCodeObject*, r12=caller PyFrame*,
;;                   r15=ThreadState*) -> DISPATCH
;; Fast inline entry for bytecode handlers that push a fresh non-generator
;; frame (entry_kind != FRAME_ENTRY_CALL) with kw_names_pending == 0 and
;; caller disp_ip/disp_sp already published via PUBLISH_FRAME.
;;
;; Saves only the 4 caller ThreadState words (32 bytes, preserving 16-byte
;; stack alignment).  Caller r12 is recovered from callee PyFrame.prev_frame
;; and caller rbx/r13 from caller PyFrame.disp_ip/disp_sp in eval_return.
;; ============================================================================
DEF_FUNC_BARE eval_frame_inline  ; lint: aligned-entry
    push qword [r15 + ThreadState.eval_base_rsp]
    push qword [r15 + ThreadState.eval_co_names]
    push qword [r15 + ThreadState.eval_co_consts]
    mov rdx, [r15 + ThreadState.handled_exception]
    test rdx, rdx
    jnz .efi_inc_exc
.efi_exc_ready:
    push rdx

    mov [rdi + PyFrame.prev_frame], r12
    mov r12, rdi
    mov [r15 + ThreadState.eval_saved_r12], r12
    mov [r15 + ThreadState.eval_base_rsp], rsp

    lea rbx, [rax + PyCodeObject.co_code]
    mov r13, [r12 + PyFrame.stack_base]
    mov rdx, [rax + PyCodeObject.co_consts]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [r15 + ThreadState.eval_co_consts], rdx
    mov rcx, [rax + PyCodeObject.co_names]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [r15 + ThreadState.eval_co_names], rcx

    mov rax, [r15 + ThreadState.recursion_depth]
    inc rax
    mov [r15 + ThreadState.recursion_depth], rax
    mov rcx, [r15 + ThreadState.interp]
    cmp rax, [rcx + InterpState.recursion_limit]
    jg .efi_recursion_error
    cmp rsp, [r15 + ThreadState.eval_stack_floor]
    jb .efi_recursion_error

    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
%ifdef EXC_STRICT
    cmp qword [r15 + ThreadState.current_exception], 0
    je .efi_exc_strict_ok
    ud2
.efi_exc_strict_ok:
%endif
    cmp qword [r15 + ThreadState.systrace_any], 0
    jne .efi_trace_call
    DISPATCH

.efi_inc_exc:
    INCREF_OBJ_VM rdx, rcx
    jmp .efi_exc_ready

.efi_trace_call:
    cmp byte [rel perf_active], 0
    jne .efi_perf
    call systrace_call
    test eax, eax
    js .efi_trace_raised
    DISPATCH

.efi_perf:
    ; perf names a frame by a return address, so this frame has to be a call:
    ; undo the entry, make it, and resume the caller as eval_return would.
    dec qword [r15 + ThreadState.recursion_depth]
    mov rbx, r12
    pop rdi                     ; our reference to the handled exception
    pop qword [r15 + ThreadState.eval_co_consts]
    pop qword [r15 + ThreadState.eval_co_names]
    pop qword [r15 + ThreadState.eval_base_rsp]
    mov r12, [rbx + PyFrame.prev_frame]
    mov [r15 + ThreadState.eval_saved_r12], r12
    test rdi, rdi
    jz .efi_perf_call
    call obj_decref
.efi_perf_call:
    mov r13d, [rbx + PyFrame.entry_kind]
    mov dword [rbx + PyFrame.entry_kind], FRAME_ENTRY_CALL
    mov rdi, rbx
    call eval_frame
    mov [rbx + PyFrame.entry_kind], r13d
    mov r9, rbx
    xor r11d, r11d              ; no exception waits to be released
    mov rbx, [r12 + PyFrame.disp_ip]
    mov r13, [r12 + PyFrame.disp_sp]
    jmp eval_inline_resume

.efi_recursion_error:
    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
    mov byte [r15 + ThreadState.tb_suppress_frame], 1
    RAISE exc_RecursionError_type, "maximum recursion depth exceeded"

.efi_trace_raised:
    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
    jmp eval_exception_unwind
END_FUNC eval_frame_inline

;; ============================================================================
;; eval_frame_gen_next(rdi=PyGenObject*, rsi=PyFrame*, rdx=ThreadState*)
;;   -> rax=yielded Value, or 0 on exhaustion / error
;; Fast single-threaded generator resume entry tail-jumped from gen_iternext.
;; Preconditions verified by gen_iternext: rt_threaded == 0, gi_running == 0,
;; frame->exc_state == 0, current_exception == 0, handled_exception == 0,
;; kw_names_pending == 0, systrace_any == 0, throw_pending == 0.
;; ============================================================================
DEF_FUNC eval_frame_gen_next
    SAVE_EVAL_REGS

    mov qword [rdi + PyGenObject.gi_running], 1
    mov qword [rdi + PyGenObject.gi_started], 1
    mov r12, rsi                    ; r12 = PyFrame*
    mov r15, rdx                    ; r15 = ThreadState*
    mov dword [r12 + PyFrame.entry_kind], FRAME_ENTRY_GEN

    mov rbx, [r12 + PyFrame.instr_ptr]
    mov r13, [r12 + PyFrame.stack_ptr]
    mov rax, [r12 + PyFrame.code]

    ; Save the 4 caller ThreadState words plus caller handled_exception (0,
    ; required at [eval_base_rsp] because op_pop_except reads [eval_base_rsp]
    ; when leaving a generator's outermost except block).  5 eval regs + 5
    ; words = 10 pushes + rbp -> rsp is 16-aligned at DISPATCH.  PyGenObject*
    ; is recovered from [r12 + PyFrame.gen_owner] in .er_gen.
    mov rcx, [r15 + ThreadState.eval_saved_r12]
    mov [r12 + PyFrame.prev_frame], rcx
    push rcx
    push qword [r15 + ThreadState.eval_co_names]
    push qword [r15 + ThreadState.eval_co_consts]
    push qword [r15 + ThreadState.eval_base_rsp]
    push 0                          ; [eval_base_rsp] = caller handled_exception (0)

    mov rdx, [rax + PyCodeObject.co_consts]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [r15 + ThreadState.eval_co_consts], rdx
    mov rcx, [rax + PyCodeObject.co_names]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [r15 + ThreadState.eval_co_names], rcx
    mov [r15 + ThreadState.eval_saved_r12], r12
    mov [r15 + ThreadState.eval_base_rsp], rsp

    ; Check recursion limit BEFORE fast-forwarding rbx past RESUME 1; POP_TOP,
    ; so an entry RecursionError unwinds from the RESUME offset rather than
    ; landing inside a post-yield try/except block.
    mov rdx, [r15 + ThreadState.recursion_depth]
    inc rdx
    mov [r15 + ThreadState.recursion_depth], rdx
    mov rcx, [r15 + ThreadState.interp]
    cmp rdx, [rcx + InterpState.recursion_limit]
    jg .efg_recursion_error
    cmp rsp, [r15 + ThreadState.eval_stack_floor]
    jb .efg_recursion_error

    ; Fast-forward `FRAME_PUSH_NONE` + `RESUME 1` + `POP_TOP` when the code
    ; object is already quickened and no global/per-thread breaker or trace
    ; hook is active.
    cmp dword [rax + PyCodeObject.co_quickened], 0
    je .efg_push_none
    cmp dword [rbx], (OP_RESUME | (1 << 8) | (OP_POP_TOP << 16))
    jne .efg_push_none
    mov rdx, [rel eval_breaker]
    or rdx, [r15 + ThreadState.ts_eval_breaker]
    or rdx, [rel eval_hook_mask]
    jnz .efg_push_none
    add rbx, 4
    jmp .efg_ip_ready
.efg_push_none:
    VPUSH_NONE
.efg_ip_ready:

    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
%ifdef EXC_STRICT
    cmp qword [r15 + ThreadState.current_exception], 0
    je .efg_exc_strict_ok
    ud2
.efg_exc_strict_ok:
%endif
    DISPATCH

.efg_recursion_error:
    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
    mov byte [r15 + ThreadState.tb_suppress_frame], 1
    RAISE exc_RecursionError_type, "maximum recursion depth exceeded"
END_FUNC eval_frame_gen_next

;; ============================================================================
;; eval_dispatch(rbx=ip, r12=frame, r13=sp, r15=tstate) -> noreturn
;; Reads the next opcode and arg, advances rbx, and jumps to the handler.
;; ============================================================================
align 16
DEF_FUNC_BARE eval_dispatch
    DISPATCH
END_FUNC eval_dispatch

;; ============================================================================
;; eval_hook_thunk(rax=opcode, ecx=arg, rbx=ip, r12=frame, r13=sp) -> noreturn
;;
;; While a hook is set, all 256 opcode_table entries point here, so an
;; interpreter-wide hook costs NOTHING at all when it is off: DISPATCH indexes
;; the same table either way.  A `cmp [rel tracing]` inside DISPATCH would
;; have added a second conditional branch at every one of its expansions,
;; against a design that spends a BTB entry per site on the indirect jump
;; precisely so each predicts its own successor.  The handler itself is
;; reached through opcode_table_real, the copy eval_hooks_set keeps.
;;
;; The mask selects opcode printing, trace events, and fault snapshots.
;; rax holds the opcode and ecx the argument, exactly
;; as the real handler expects them.
;; ============================================================================
DEF_FUNC_BARE eval_hook_thunk
    PUBLISH_FRAME rdx
    ; When tracing/stepping is active, un-fuse any superinstruction (>= 210)
    ; back to its base opcode so line events and opcode hooks see every single
    ; instruction boundary cleanly.
    cmp eax, 210
    jb .eht_check_mon_despec
.eht_despec_now:
    extern cd_base_op
    lea rdx, [rel cd_base_op]
    movzx edx, byte [rdx + rax]
    test edx, edx
    jz .eht_not_fused
    mov byte [rbx - 2], dl
    mov eax, edx
    jmp .eht_not_fused
.eht_check_mon_despec:
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR
    jz .eht_not_fused
    cmp eax, OP_CALL_PY_EXACT_ARGS
    je .eht_despec_now
    cmp eax, OP_CALL_BOUND_METHOD
    je .eht_despec_now
    cmp eax, OP_CALL_BUILTIN_METHOD
    je .eht_despec_now
    cmp eax, OP_CALL_TYPE_PLAIN
    je .eht_despec_now
    cmp eax, OP_CALL_TYPE_INIT
    je .eht_despec_now
    cmp eax, OP_STORE_ATTR_PROPERTY
    je .eht_despec_now
    cmp eax, OP_FOR_ITER_LIST
    je .eht_despec_now
    cmp eax, OP_FOR_ITER_RANGE
    je .eht_despec_now
.eht_not_fused:
    push rax
    push rcx                    ; two pushes: rsp keeps whatever alignment it had
    test qword [rel eval_hook_mask], 8
    jz .eht_no_snapshot
    ; A native call can block or fault before the next dispatch. Publish
    ; its exact call site. Sample other bytecode so -X dev does not spend
    ; most execution time formatting Python stacks.
    cmp eax, OP_CALL
    je .eht_check_snapshot
    cmp eax, OP_CALL_FUNCTION_EX
    je .eht_check_snapshot
    cmp eax, OP_CALL_BUILTIN_METHOD
    je .eht_check_snapshot
    cmp eax, OP_CALL_PY_EXACT_ARGS
    je .eht_check_snapshot
    cmp eax, OP_CALL_BOUND_METHOD
    je .eht_check_snapshot
    cmp eax, OP_CALL_TYPE_PLAIN
    je .eht_check_snapshot
    cmp eax, OP_CALL_TYPE_INIT
    je .eht_check_snapshot
    cmp eax, OP_STORE_ATTR_PROPERTY
    je .eht_check_snapshot
    dec dword [r15 + ThreadState.ts_fault_budget]
    jg .eht_no_snapshot
.eht_check_snapshot:
    mov dword [r15 + ThreadState.ts_fault_budget], 64
    cmp [r15 + ThreadState.ts_fault_frame], r12
    jne .eht_snapshot
    mov rdx, [r12 + PyFrame.code]
    cmp [r15 + ThreadState.ts_fault_code], rdx
    jne .eht_snapshot
    lea rdx, [rbx - 2]
    cmp rdx, [r15 + ThreadState.ts_fault_ip_start]
    jb .eht_snapshot
    cmp rdx, [r15 + ThreadState.ts_fault_ip_end]
    jb .eht_no_snapshot
.eht_snapshot:
    mov rdi, r15
    mov rsi, r12
    extern faultdump_publish
    call faultdump_publish
    mov rax, [rsp + 8]
    mov rcx, [rsp]
.eht_no_snapshot:
    test qword [rel eval_hook_mask], 1
    jz .eht_no_print
    mov edi, eax
    mov esi, ecx
    call trace_print_opcode
.eht_no_print:
    test qword [rel eval_hook_mask], 2
    jz .eht_check_mon
    ; rbx already points PAST the instruction word; systrace_line backs up.
    mov rdi, rbx
    extern systrace_line
    call systrace_line
    ; A trace function that raises raises INTO the traced frame at the
    ; instruction it was told about (whose IP and stack top DISPATCH has just
    ; published); unwind on negative return.
    test eax, eax
    js .eht_raised
    ; If the trace function jumped THIS frame via frame.f_lineno = new_line,
    ; ts_jump_pending holds r12 and disp_ip/disp_sp/handled_exception were updated.
    cmp [r15 + ThreadState.ts_jump_pending], r12
    je .eht_apply_jump
.eht_check_mon:
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR
    jz .eht_done
    mov rdi, [rsp + 8]          ; opcode
    mov rsi, [rsp]              ; arg
    mov rdx, rbx                ; post-advance IP
    mov rcx, r12                ; PyFrame*
    mov r8, r13                 ; value stack pointer
    extern mon_on_pre_opcode
    call mon_on_pre_opcode      ; err: negative checked below -> .eht_raised
    test eax, eax
    js .eht_raised
    cmp eax, 1
    je .eht_mon_branch
    cmp [r15 + ThreadState.ts_jump_pending], r12
    jne .eht_done
.eht_apply_jump:
    mov qword [r15 + ThreadState.ts_jump_pending], 0
    cmp qword [r15 + ThreadState.ts_jump_exc_dirty], 0
    je .eht_jump_go
    mov qword [r15 + ThreadState.ts_jump_exc_dirty], 0
    mov rax, [r15 + ThreadState.ts_jump_new_exc]
    mov qword [r15 + ThreadState.ts_jump_new_exc], 0
    mov rdi, [r15 + ThreadState.handled_exception]
    mov [r15 + ThreadState.handled_exception], rax
    test rdi, rdi
    jz .eht_jump_go
    call obj_decref
.eht_jump_go:
    pop rcx
    pop rax
    mov rbx, [r12 + PyFrame.disp_ip]
    mov r13, [r12 + PyFrame.disp_sp]
    jmp eval_dispatch
.eht_mon_branch:
    mov rdi, [rsp + 8]          ; opcode
    mov rsi, [rsp]              ; arg
    mov rdx, rbx                ; post-advance IP
    mov rcx, r12                ; PyFrame*
    mov r8, r13                 ; sp
    extern mon_eval_branch
    call mon_eval_branch        ; err: 0 checked below -> .eht_raised
    ERR_NULL .eht_raised
    mov rbx, rax
    mov r13, rdx
    cmp [r15 + ThreadState.ts_jump_pending], r12
    je .eht_apply_jump
    add rsp, 16
    jmp eval_dispatch
.eht_raised:
    add rsp, 16
    jmp eval_exception_unwind
.eht_done:
    pop rcx
    pop rax
    lea rdx, [rel opcode_table_real]
    jmp [rdx + rax*8]
END_FUNC eval_hook_thunk

;; ============================================================================
;; eval_return(rax=Value, r12=frame, r15=ThreadState*) -> rax=Value
;; rax contains the return value. Restores callee-saved regs and returns.
;; eval_return_body is the untraced continuation used by op_return_generator.
;; ============================================================================
global eval_return_body
DEF_FUNC_BARE eval_return
    dec qword [r15 + ThreadState.recursion_depth]

    ; The 'return' event.  This is the single exit -- op_return_value,
    ; op_yield_value, op_interpreter_exit and the unwinder's .no_handler all
    ; arrive here -- so one hook covers CPython's PY_RETURN, PY_YIELD and
    ; PY_UNWIND, which its legacy layer maps to 'return' anyway.  rax says
    ; which: a value means a return or a yield, 0 means the frame is
    ; unwinding and CPython reports None.
    ;
    ; It has to run BEFORE the pop chain below, and rax and rdx are the return
    ; value, so both are saved across it.
    cmp qword [r15 + ThreadState.systrace_any], 0
    je eval_return_body
    push rax
    push rdx
    mov rdi, rax
    extern systrace_return
    call systrace_return
    ; A tracer that raised on the way OUT of a frame that was returning a
    ; value: the exception is the outcome, as it is in CPython, so the value
    ; is released and the frame leaves the way an unwinding one does.  Handing
    ; back both -- a value AND a pending exception -- is the one state nothing
    ; downstream can read.
    cmp qword [r15 + ThreadState.current_exception], 0
    je .er_traced
    mov rdi, [rsp + 8]
    test rdi, rdi
    jz .er_traced
    DECREF_V rdi, rcx
    mov qword [rsp + 8], 0
    mov qword [rsp], 0
.er_traced:
    pop rdx
    pop rax
eval_return_body:
    ; Inline frames pushed via eval_frame_inline save only 4 ThreadState words
    ; (no rbp, no SAVE_EVAL_REGS, no kw_names_pending, no eval_saved_r12).
    ; Check entry_kind first so the common inline return falls through.
    cmp dword [r12 + PyFrame.entry_kind], FRAME_ENTRY_INLINE
    jb .er_call_or_gen

    pop rcx
    mov r11, [r15 + ThreadState.handled_exception]
    mov [r15 + ThreadState.handled_exception], rcx
    pop rcx
    mov [r15 + ThreadState.eval_co_consts], rcx
    pop rcx
    mov [r15 + ThreadState.eval_co_names], rcx
    pop rcx
    mov [r15 + ThreadState.eval_base_rsp], rcx

    mov r9, r12                         ; the callee frame for eval_inline_resume to free
    mov r12, [r9 + PyFrame.prev_frame]
    mov [r15 + ThreadState.eval_saved_r12], r12
    mov rbx, [r12 + PyFrame.disp_ip]
    mov r13, [r12 + PyFrame.disp_sp]
    extern eval_inline_resume
    jmp eval_inline_resume

.er_call_or_gen:
    cmp dword [r12 + PyFrame.entry_kind], FRAME_ENTRY_GEN
    jne .er_call
    mov dword [r12 + PyFrame.entry_kind], FRAME_ENTRY_CALL
    xor r11d, r11d
    cmp qword [r15 + ThreadState.handled_exception], 0
    jne .er_gen_exc
.er_gen_exc_done:
    add rsp, 8                      ; discard saved caller handled_exception (0)
    pop rcx
    mov [r15 + ThreadState.eval_base_rsp], rcx
    pop rcx
    mov [r15 + ThreadState.eval_co_consts], rcx
    pop rcx
    mov [r15 + ThreadState.eval_co_names], rcx
    pop rcx
    mov [r15 + ThreadState.eval_saved_r12], rcx
    mov rdx, [r12 + PyFrame.gen_owner]  ; rdx = PyGenObject*
    mov qword [rdx + PyGenObject.gi_running], 0
    test r11, r11
    jnz .er_gen_release_exc
.er_gen_after_rel:
    test rax, rax
    jz .er_gen_raised
    cmp qword [r12 + PyFrame.instr_ptr], 0
    je .er_gen_exhausted
    RESTORE_EVAL_REGS
    pop rbp
    ret

.er_gen_exc:
    mov r11, [r15 + ThreadState.handled_exception]
    mov qword [r15 + ThreadState.handled_exception], 0
    cmp dword [r12 + PyFrame.exc_depth], 0
    je .er_gen_exc_done
    mov [r12 + PyFrame.exc_state], r11
    xor r11d, r11d
    jmp .er_gen_exc_done

.er_gen_release_exc:
    ; Stack has rbp + 5 eval regs (8 mod 16); push 3 words (24B -> 16-aligned).
    push rax
    push rdx
    push r12
    mov rdi, r11
    call obj_decref
    pop r12
    pop rdx
    pop rax
    jmp .er_gen_after_rel

.er_gen_raised:
    ; Generator body raised (rax == 0, instr_ptr == 0). Stack is 8 mod 16.
    push rdx                        ; save gen (now 16-aligned)
    mov rdi, rdx
    extern gen_pep479_check
    call gen_pep479_check
    pop rdx
    mov qword [rdx + PyGenObject.gi_frame], 0
    push rdx                        ; save gen (16-aligned)
    mov rdi, r12
    extern frame_free
    call frame_free
    pop rdx
    mov qword [rdx + PyGenObject.gi_return_value], 0
    RESTORE_EVAL_REGS
    xor eax, eax
    pop rbp
    ret

.er_gen_exhausted:
    ; Generator returned cleanly (rax = return value, instr_ptr == 0).
    mov qword [rdx + PyGenObject.gi_frame], 0
    sub rsp, 8                      ; stack 8 mod 16 -> 0 mod 16
    push rax                        ; 8 mod 16
    push rdx                        ; 0 mod 16
    mov rdi, r12
    call frame_free
    pop rdx
    pop rax
    add rsp, 8
    mov [rdx + PyGenObject.gi_return_value], rax
    RESTORE_EVAL_REGS
    xor eax, eax
    pop rbp
    ret

.er_call:
    ; Restore caller's eval globals (reverse of eval_frame's save order).
    ; Keep r11 in register across the pops (no pad spill needed).
    pop rcx
    mov r11, [r15 + ThreadState.handled_exception]
    mov [r15 + ThreadState.handled_exception], rcx
    cmp dword [r12 + PyFrame.exc_depth], 0
    jne .er_exc_own             ; out of line, past the function's exits
    mov qword [r12 + PyFrame.exc_state], 0
.er_exc_done:
    add rsp, 8                  ; skip alignment pad
    pop rcx
    mov [r15 + ThreadState.kw_names_pending], rcx
    pop rcx
    mov [r15 + ThreadState.eval_base_rsp], rcx
    pop rcx
    mov [r15 + ThreadState.eval_co_consts], rcx
    pop rcx
    mov [r15 + ThreadState.eval_co_names], rcx
    pop rcx
    mov [r15 + ThreadState.eval_saved_r12], rcx

    RESTORE_EVAL_REGS
    test r11, r11
    jnz .er_release
    pop rbp
    ret
.er_release:
    ; Everything is the caller's again -- rbx, r12, r13, the globals -- so a
    ; __del__ reached from this DECREF runs exactly where the caller's next
    ; opcode would.  Doing it any earlier would run it in a state that is
    ; neither frame's.  rax and rdx are the return value.
    push rax
    push rdx                    ; two pushes: rsp keeps its alignment
    mov rdi, r11
    call obj_decref
    pop rdx
    pop rax
    pop rbp
    ret

.er_exc_own:
    ; The frame owns an exception-state slot (a generator's): keep the
    ; reference on the frame and clear r11 so nothing is released below.
    mov [r12 + PyFrame.exc_state], r11
    xor r11d, r11d
    jmp .er_exc_done
END_FUNC eval_return

;; ============================================================================
;; trace_print_opcode(edi=opcode, esi=arg) -> nothing
;; Called from eval_dispatch when tracing is enabled.
;; edi = opcode number, esi = arg value
;; ============================================================================
TP_OPCODE equ 8
TP_ARG    equ 16
TP_NAME   equ 24
TP_NL     equ 25            ; the digits are written backwards from here
TP_FRAME  equ 48            ; + 0 pushes = 48

DEF_FUNC_LOCAL trace_print_opcode, TP_FRAME
    mov dword [rbp - TP_OPCODE], edi
    mov dword [rbp - TP_ARG], esi

    ; Look up opcode name string
    lea rax, [rel opcode_names]
    movzx edi, dil
    mov rax, [rax + rdi*8]
    mov [rbp - TP_NAME], rax

    ; Write "  " prefix to stderr
    mov edi, 2
    lea rsi, [rel trace_prefix]
    mov edx, 2
    call sys_write

    ; Write opcode name (strlen + write)
    mov rsi, [rbp - TP_NAME]
    xor ecx, ecx
.strlen:
    cmp byte [rsi + rcx], 0
    je .strlen_done
    inc ecx
    jmp .strlen
.strlen_done:
    mov edx, ecx
    mov edi, 2
    call sys_write

    ; Write " " separator
    mov edi, 2
    lea rsi, [rel trace_space]
    mov edx, 1
    call sys_write

    ; Convert arg to decimal string + newline in frame buffer
    mov eax, dword [rbp - TP_ARG]
    lea rdi, [rbp - TP_NL]        ; newline position
    mov byte [rdi], 10

    test eax, eax
    jnz .convert
    dec rdi
    mov byte [rdi], '0'
    jmp .write_num
.convert:
    mov ecx, 10
.div_loop:
    xor edx, edx
    div ecx
    add dl, '0'
    dec rdi
    mov byte [rdi], dl
    test eax, eax
    jnz .div_loop
.write_num:
    lea rdx, [rbp - TP_NL + 1]    ; one past the newline
    sub rdx, rdi
    mov rsi, rdi
    mov edi, 2
    call sys_write

    leave
    ret
END_FUNC trace_print_opcode

;; ============================================================================
;; Exception unwind mechanism
;; ============================================================================

;; ============================================================================
;; eval_exception_unwind() -> noreturn
;; The exception object must already be stored in [current_exception].
;; This routine searches the exception table for a handler. If found,
;; it adjusts the value stack and jumps to the handler. If not found,
;; it returns NULL from eval_frame to propagate to the caller.
;; ============================================================================
DEF_FUNC_BARE eval_exception_unwind
    ; Restore r15 = ThreadState* first: raise_exception can longjmp here out
    ; of a SysV C-ABI function that used r15 as a callee-saved scratch reg.
    mov r15, [gs:ThreadState.ts_self]

    ; eval_base_rsp lives in .bss, so it is 0 before the first eval_frame and
    ; again after the last one -- during startup, and during the shutdown
    ; DECREF cascade, which runs __del__.  Unwinding to it would be
    ; `mov rsp, 0`; there is genuinely nowhere to unwind to, so say so.
    cmp qword [r15 + ThreadState.eval_base_rsp], 0
    je .no_interpreter_frame

    ; Restore machine stack to eval frame level (discard intermediate frames)
    mov rsp, [r15 + ThreadState.eval_base_rsp]

    ; Clear stale kw_names_pending — the non-local jump from raise_exception
    ; bypasses CALL opcode cleanup, leaving kw_names_pending set.
    mov qword [r15 + ThreadState.kw_names_pending], 0

    ; repr_depth is bracketed by repr_push/repr_pop around a container repr,
    ; and the pop is skipped by any raise from inside a nested __repr__.
    ; Drop only the repr entries recorded below the landing rsp (those
    ; discarded by this unwind) and keep outer entries intact so a nested
    ; __repr__ that catches an error preserves recursion detection for
    ; enclosing containers.
    mov rcx, [r15 + ThreadState.repr_depth]
    test rcx, rcx
    jz .repr_trimmed
    mov rdx, [r15 + ThreadState.repr_stack]
.repr_trim:
    mov rax, rcx
    dec rax
    shl rax, 4                  ; two words an entry; the rsp is the second
    mov rax, [rdx + rax + 8]
    cmp rax, rsp
    ja .repr_trim_done          ; recorded above the landing: still running
    dec rcx
    jnz .repr_trim
.repr_trim_done:
    mov [r15 + ThreadState.repr_depth], rcx
.repr_trimmed:
    mov qword [r15 + ThreadState.c_recursion_depth], 0

    ; gc_collecting is set for the duration of a collection and cleared at
    ; the end.  A raise that escapes the collector -- one with no Python frame
    ; beneath it, which lands in an OUTER frame and so discards
    ; gc_collect_gen's -- would leave it set forever, after which the
    ; reentrancy guard makes the collector a permanent no-op and cyclic
    ; garbage accumulates silently.
    ;
    ; Only clear gc_collecting when unwinding PAST the collector's frame
    ; (higher rsp on this downward-growing stack).  When a raising __del__
    ; unwinds into its own frame below gc_collect_rsp, the collector is still
    ; active on the stack and the reentrancy guard must stay set.
    mov rax, [r15 + ThreadState.gc_collect_rsp]
    test rax, rax
    jz .gc_flag_done            ; no collection running; nothing to decide
    cmp rax, [r15 + ThreadState.eval_base_rsp]
    ja .gc_flag_done            ; landing deeper: the collector is still there
    mov qword [rel gc_collecting], 0
    mov qword [r15 + ThreadState.gc_collect_rsp], 0
.gc_flag_done:
    extern gc_collecting
    extern exc_RecursionError_type

    ; Restore eval loop registers that may have been corrupted.
    ; When raise_exception is called from inside a function that saved/modified
    ; callee-saved regs (e.g. list_subscript saves rbx for temp use), the
    ; non-local jump to here bypasses the restore, leaving regs corrupted.
    ; rbx: use saved copy from eval_dispatch (pre-advance, points to instruction)
    ; r12: reload from frame pointer (saved in eval_frame_r12)
    mov r12, [r15 + ThreadState.eval_saved_r12]   ; restore frame pointer
    mov rbx, [r12 + PyFrame.disp_ip]           ; restore bytecode IP (pre-advance copy)
    mov r13, [r12 + PyFrame.disp_sp]           ; restore value stack pointer

    ; Record this frame in the exception's traceback so every frame the
    ; exception unwinds through appears in the "most recent call last" report.
    ; Suppressed unwinds (RERAISE, bare raise, CLEANUP_THROW, recursion limit)
    ; jump directly to unwind in CPython without recording a duplicate
    ; traceback entry or firing another 'exception' trace event.
    cmp byte [r15 + ThreadState.tb_suppress_frame], 0
    je .tb_record
    mov byte [r15 + ThreadState.tb_suppress_frame], 0
    jmp .no_trace_exc
.tb_record:
    mov rax, [r15 + ThreadState.current_exception]
    test rax, rax
    jz .skip_tb
    mov rsi, [r12 + PyFrame.code]
    test rsi, rsi
    jz .skip_tb
    mov rdi, rax
    lea rdx, [rsi + PyCodeObject.co_code]
    mov rcx, rbx                     ; pre-advance IP
    sub rcx, rdx                     ; byte offset into co_code
    mov rdx, rcx
    mov rcx, r12                     ; live PyFrame*
    extern traceback_here
    call traceback_here
.skip_tb:

    ; The 'exception' event.  The unwinder is entered once per frame as an
    ; exception travels outward, which is where CPython raises it too, and by
    ; here rbx, r12 and r13 are the frame's own again.
    cmp qword [r15 + ThreadState.systrace_any], 0
    je .no_trace_exc
    extern systrace_exception
    call systrace_exception
.no_trace_exc:
    ; PEP 669 RAISE / RERAISE event (protected: preserves current_exception)
    mov r8, [r15 + ThreadState.mon_is_reraise]
    mov qword [r15 + ThreadState.mon_is_reraise], 0
    cmp qword [rel mon_exc_active], 0
    je .no_mon_raise
    mov rdi, r12
    mov rsi, rbx
    mov edx, r8d
    extern mon_on_exc_raise
    call mon_on_exc_raise
.no_mon_raise:

    ; Re-derive the co_consts / co_names globals from the code object
    mov rax, [r12 + PyFrame.code]
    mov rcx, [rax + PyCodeObject.co_consts]
    mov rcx, [rcx + PyTupleObject.ob_item]          ; consts payload array
    mov [r15 + ThreadState.eval_co_consts], rcx
    mov rcx, [rax + PyCodeObject.co_names]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [r15 + ThreadState.eval_co_names], rcx

    ; Compute bytecode offset in instruction units (halfwords).
    ; Normally rbx (= PyFrame.disp_ip) is the faulting instruction; when
    ; RERAISE oparg!=0 restored disp_ip to an earlier lasti, tb_unwind_ip
    ; holds the RERAISE instruction's own IP for the exception table lookup.
    lea rcx, [rax + PyCodeObject.co_code]
    mov rdi, rax             ; rdi = code object for exc_table_find_handler
    mov rsi, [r15 + ThreadState.tb_unwind_ip]
    test rsi, rsi
    jz .use_disp_ip
    mov qword [r15 + ThreadState.tb_unwind_ip], 0
    jmp .have_unwind_ip
.use_disp_ip:
    mov rsi, rbx             ; rbx = saved pre-advance bytecode IP
.have_unwind_ip:
    sub rsi, rcx             ; rsi = byte offset from co_code start
    shr esi, 1               ; rsi = offset in instruction units (halfwords)

    ; Call exc_table_find_handler(code, offset)
    ; Returns: rax = handler target (in halfwords), edx = depth, ecx = push_lasti
    ; Or rax = -1 if no handler
    call exc_table_find_handler

    cmp rax, -1
    je .no_handler

    ; Handler found!
    ; rax = handler target in instruction units
    ; edx = stack depth (number of items on value stack relative to stack_base)
    ; ecx = push_lasti flag

    ; Save handler info
    push rax                 ; save target
    push rcx                 ; save push_lasti flag

    ; Adjust value stack to target depth
    mov rdi, [r12 + PyFrame.stack_base]
    mov eax, edx
    lea rdi, [rdi + rax*8]              ; target stack ptr
    ; DECREF any items being popped from stack
    cmp r13, rdi
    jb .stack_below          ; shallower than the table says -- see below
    jbe .stack_adjusted
.pop_stack:
    sub r13, 8
    cmp r13, rdi
    jb .stack_adjusted
    push rdi                 ; save target stack ptr
    push rdi                 ; pad: with the two words above, keeps the
                             ; dealloc call XDECREF may make 16-aligned
    mov rdi, [r13]
    XDECREF_V rdi, rsi
    pop rdi
    pop rdi
    cmp r13, rdi
    ja .pop_stack
.stack_adjusted:
    mov r13, rdi             ; set stack to target depth

    ; Check push_lasti flag
    pop rcx                  ; restore push_lasti
    pop rax                  ; restore target

    ; If push_lasti, push the frame's current instruction offset in code units
    ; (matching CPython's _PyInterpreterFrame_LASTI / RERAISE oparg).
    test ecx, ecx
    jz .no_lasti
    mov rdx, [r12 + PyFrame.code]
    lea rdx, [rdx + PyCodeObject.co_code]
    mov rcx, rbx
    sub rcx, rdx
    sar rcx, 1               ; code units
    VPUSH_INT rcx, rsi
.no_lasti:
    ; PEP 669 EXCEPTION_HANDLED event at handler target byte offset
    cmp qword [rel mon_exc_active], 0
    je .no_mon_handled
    push rax
    push rax                    ; keep 16-byte alignment across call
    mov rdi, r12
    lea esi, [eax * 2]
    extern mon_on_exc_handled
    call mon_on_exc_handled
    pop rax
    add rsp, 8
.no_mon_handled:

    ; Push the exception onto the value stack (transfer ownership)
    mov rdx, [r15 + ThreadState.current_exception]
    mov qword [r15 + ThreadState.current_exception], 0   ; clear: ownership moves to value stack
    VPUSH_PTR rdx

    ; Set rbx to handler target
    ; target is in instruction units (halfwords), so bytes = target * 2
    mov rcx, [r12 + PyFrame.code]
    lea rbx, [rcx + PyCodeObject.co_code]
    lea rbx, [rbx + rax*2]   ; target * 2 = byte offset

    DISPATCH

.stack_below:
    ; The stack is SHALLOWER than the depth the exception table names.  CPython
    ; asserts here (`STACK_LEVEL() >= level`, Python/ceval.c); this cannot
    ; assert, so it makes the recovery safe instead.
    ;
    ; The unconditional `mov r13, rdi` below raises the stack back to the
    ; table's depth, which re-exposes whatever words happen to sit between --
    ; a handler's dead operands, or nothing that was ever a Value.  The
    ; handler then reads them, and the next unwind DECREFs them.  Zeroing
    ; first makes them NULL, which every VPOP/XDECREF_V path already treats as
    ; empty, so a reachable-but-wrong depth degrades to a clean NULL rather
    ; than to a wild pointer.
    ;
    ; Reaching here at all means some handler published PyFrame.disp_sp below
    ; the depth its own instruction is covered at.  Nothing does today.
    mov rsi, r13
.sb_zero:
    cmp rsi, rdi
    jae .stack_adjusted
    mov qword [rsi], 0
    add rsi, 8
    jmp .sb_zero

.no_interpreter_frame:
    NORETURN_ALIGN              ; rsp is whatever the raiser left
    lea rdi, [rel eval_no_frame_msg]
    call fatal_error            ; does not return

.no_handler:
    ; No handler found - must clean up value stack before returning
    ; DECREF all items on value stack (from stack_base to r13)
    mov rdi, [r12 + PyFrame.stack_base]
.no_handler_cleanup:
    cmp r13, rdi
    jbe .no_handler_done
    sub r13, 8
    push rdi                 ; save stack_base
    push rdi                 ; pad: keeps XDECREF's dealloc call 16-aligned
    mov rdi, [r13]
    XDECREF_V rdi, rsi
    pop rdi
    pop rdi                  ; restore stack_base
    jmp .no_handler_cleanup
.no_handler_done:
    ; PEP 669 PY_UNWIND event while frame is still active on the call stack
    cmp qword [rel mon_exc_active], 0
    je .no_mon_unwind
    mov rdi, r12
    mov rsi, rbx
    extern mon_on_exc_unwind
    call mon_on_exc_unwind
.no_mon_unwind:
    ; Clear instr_ptr so gen_throw/gen_send detect exhaustion
    mov qword [r12 + PyFrame.instr_ptr], 0
    xor eax, eax
    xor edx, edx              ; NULL Value for proper value return
    jmp eval_return
END_FUNC eval_exception_unwind

;; ============================================================================
;; exc_install(rdi = the new exception, an OWNED reference) -> void
;;
;; Chains __context__ and makes it the exception in flight.  The one place
;; that rule is written down; four call sites had a copy of it.
;;
;; The context is the exception being HANDLED, which is CPython's rule and is
;; why handled_exception exists as a word of its own.  It stays installed --
;; the `except` block it belongs to is still running and its POP_EXCEPT will
;; take it down -- so it is borrowed here, and exc_set_context takes the
;; reference it keeps.
;;
;; An exception already in flight is a different matter: it is being replaced,
;; so it is both the context and ours to release.  That happens when something
;; raises while the unwinder is running a finalizer, and nothing else.
;; ============================================================================
DEF_FUNC exc_install, 8            ; 1 pushes, so rsp is 16-aligned
    push rdi
    mov rsi, [gs:ThreadState.current_exception]
    test rsi, rsi
    jnz .ei_replace
    mov rsi, [gs:ThreadState.handled_exception]
    test rsi, rsi
    jz .ei_done
    call exc_set_context        ; rdi = new, rsi = context (borrowed)
    jmp .ei_done
.ei_replace:
    call exc_set_context
    mov rdi, [gs:ThreadState.current_exception]
    call obj_decref
.ei_done:
    pop rdi
    mov [gs:ThreadState.current_exception], rdi
    leave
    ret
END_FUNC exc_install

;; ============================================================================
;; exc_fetch() -> rax = the exception in flight, or 0
;; exc_restore(rdi = what exc_fetch answered) -> nothing
;;
;; CPython's PyErr_Fetch and PyErr_Restore.  Ordinary code runs with NOTHING
;; pending: that is what lets "0 AND an exception pending" and "-1 AND an
;; exception pending" mean failure (ERR_PENDING, ERR_M1).  So anything that
;; runs Python -- or calls a slot -- while an exception is in flight takes it
;; out of the global first and puts it back after: a finalizer, a weakref
;; callback, a trace hook, print flushing what it had before str() raised.
;;
;; The reference moves with the pointer, so neither takes nor drops one.  If
;; something else became pending in between, exc_restore releases it: the
;; exception that was already in flight is the one that continues.
;; ============================================================================
DEF_FUNC_BARE exc_fetch
    mov rax, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    ret
END_FUNC exc_fetch

;; exc_restore(rdi=exc_or_null) -> nothing
DEF_FUNC exc_restore
    mov rax, rdi
    mov rdi, [gs:ThreadState.current_exception]
    mov [gs:ThreadState.current_exception], rax
    test rdi, rdi
    jz .er_done
    call obj_decref
.er_done:
    leave
    ret
END_FUNC exc_restore

;; ============================================================================
;; raise_exception(PyTypeObject *type, const char *msg_cstr)
;; Create an exception from a C string and begin unwinding.
;; Callable from opcode handlers - uses eval loop registers.
;; set_exception(rdi = exception type, rsi = message C string)
;;
;; raise_exception's first half, without the unwind.  raise_exception tail-jumps
;; into eval_exception_unwind, which abandons the C stack -- so a helper that
;; holds an owned reference cannot raise and still release it, and every one
;; that tried leaked.  A helper whose contract already says "0 (or -1) with an
;; exception pending" uses this instead and returns normally, leaving the
;; unwinding to the interpreter frame that called it.
;;
;; -> rax = 0, always: the value most callers are about to return.
;; ============================================================================
DEF_FUNC set_exception
    call exc_from_cstr
    mov rdi, rax
    call exc_install
    xor eax, eax                ; so `SET_EXC ... / leave / ret` IS "Fails: 0"
    leave
    ret
END_FUNC set_exception

;; raise_exception(rdi=exc_type, rsi=msg_cstr) -> noreturn
DEF_FUNC raise_exception
    NORETURN_ALIGN
    call exc_from_cstr
    mov rdi, rax
    call exc_install
    leave
    jmp eval_exception_unwind
END_FUNC raise_exception

;; ============================================================================
;; raise_exception_obj(rdi=PyExceptionObject*) -> noreturn
;; Set exception and begin unwinding.
;; Takes ownership of the exc reference (caller must pass an owned ref).
;; ============================================================================
DEF_FUNC raise_exception_obj
    NORETURN_ALIGN
    call exc_install
    leave
    jmp eval_exception_unwind
END_FUNC raise_exception_obj

;; ============================================================================
;; op_unimplemented() -> does not return: SystemError("unknown opcode <n>")
;;
;; The handler for every opcode apython does not implement, matching CPython
;; 3.12.  Sentinel opcode 255 carries the original user-supplied opcode in
;; its oparg byte (used when code.replace(co_code=...) or CodeType() supplies
;; an opcode that collides with one of apython's specialized opcodes in
;; cd_base_op).
;; ============================================================================
DEF_FUNC_BARE_LOCAL op_unimplemented
    PUBLISH_FRAME
    movzx edi, byte [rbx - 2]
    cmp edi, 255
    jne .ou_fmt
    movzx edi, byte [rbx - 1]
.ou_fmt:
    sub rsp, 64                 ; buffer + alignment (rsp is 16-aligned on entry)
    lea rsi, [rsp]
    CSTRING rdx, "unknown opcode "
    ; copy prefix
    xor ecx, ecx
.ou_cp:
    mov al, [rdx + rcx]
    mov [rsi + rcx], al
    test al, al
    jz .ou_num
    inc rcx
    jmp .ou_cp
.ou_num:
    ; format decimal edi (0..255) at rsi + rcx
    lea r8, [rsi + rcx]
    mov eax, edi
    cmp eax, 100
    jb .ou_lt100
    xor edx, edx
    mov r9d, 100
    div r9d
    add al, '0'
    mov [r8], al
    inc r8
    mov eax, edx
    xor edx, edx
    mov r9d, 10
    div r9d
    add al, '0'
    mov [r8], al
    inc r8
    add dl, '0'
    mov [r8], dl
    inc r8
    jmp .ou_term
.ou_lt100:
    cmp eax, 10
    jb .ou_lt10
    xor edx, edx
    mov r9d, 10
    div r9d
    add al, '0'
    mov [r8], al
    inc r8
    add dl, '0'
    mov [r8], dl
    inc r8
    jmp .ou_term
.ou_lt10:
    add al, '0'
    mov [r8], al
    inc r8
.ou_term:
    mov byte [r8], 0
    extern exc_SystemError_type
    extern set_exception
    lea rdi, [rel exc_SystemError_type]
    lea rsi, [rsp]
    call set_exception
    add rsp, 64
    jmp eval_exception_unwind
END_FUNC op_unimplemented

;; op_cache() -> dispatches the next instruction (CACHE, opcode 0: a no-op)
DEF_FUNC_BARE_LOCAL op_cache
    DISPATCH
END_FUNC op_cache

;; op_nop() -> dispatches the next instruction (NOP, opcode 9)
DEF_FUNC_BARE_LOCAL op_nop
    DISPATCH
END_FUNC op_nop

;; ============================================================================
;; op_resume() -> dispatches the next instruction (RESUME, opcode 151)
;;
;; The eval-breaker checkpoint at the top of every function, as it is in
;; CPython.  The other checkpoints sit on a backward jump and on the RETURN
;; from a call.  A program can run for ever between them: f() calling itself
;; until RecursionError and calling itself again from the handler leaves
;; every call by an exception, never by a return, and loops without a jump.
;; It then never ran a signal handler and never gave the GIL to another
;; thread -- CPython's own test for interrupt_main during exactly that hung.
;; ============================================================================
DEF_FUNC_BARE_LOCAL op_resume
    mov rax, [r12 + PyFrame.code]
    cmp dword [rax + PyCodeObject.co_quickened], 0
    je .resume_quicken
.resume_done_quicken:
    CHECK_EVAL_SIGNALS
    DISPATCH
.resume_quicken:
    cmp qword [rel eval_hook_mask], 0
    jne .resume_done_quicken
    cmp byte [rel rt_threaded], 0
    jne .resume_quicken_mt
    mov rdi, rax
    extern code_quicken
    call code_quicken
    jmp .resume_done_quicken
.resume_quicken_mt:
%ifdef NO_THREADED_IC
    jmp .resume_done_quicken
%else
    extern ic_spec_lock
    RT_LOCK ic_spec_lock
    cmp dword [rax + PyCodeObject.co_quickened], 0
    jne .resume_quicken_unlock
    cmp qword [rel eval_hook_mask], 0
    jne .resume_quicken_unlock
    mov rdi, rax
    call code_quicken
.resume_quicken_unlock:
    RT_UNLOCK ic_spec_lock
    jmp .resume_done_quicken
%endif
END_FUNC op_resume

;; ============================================================================
;; op_interpreter_exit() -> eval_return with the popped Value (INTERPRETER_EXIT,
;;   opcode 3); with an exception still pending, prints a bare traceback and
;;   exits the process with status 1
;;
;; The exit path is a last resort: the unwinder normally takes a pending
;; exception long before this opcode runs.  It never returns, so it realigns
;; rsp and keeps what it needs in rbx and r13, whose VM meanings are over.
;; ============================================================================
DEF_FUNC_BARE_LOCAL op_interpreter_exit
    ; Check for unhandled exception
    mov rax, [r15 + ThreadState.current_exception]
    test rax, rax
    jnz .unhandled_exception
    VPOP rax                  ; the return Value
    jmp eval_return

.unhandled_exception:
    NORETURN_ALIGN

    ; "Traceback (most recent call last):"
    mov edi, 2
    lea rsi, [rel tb_header]
    mov edx, tb_header_len
    call sys_write

    ; "  File \"<filename>\", line ???, in <name>"
    mov rbx, [r12 + PyFrame.code]
    mov rdi, [rbx + PyCodeObject.co_filename]
    test rdi, rdi
    jz .no_filename
    mov edi, 2
    lea rsi, [rel tb_file_prefix]
    mov edx, tb_file_prefix_len
    call sys_write
    mov rax, [rbx + PyCodeObject.co_filename]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    mov edi, 2
    call sys_write
    mov edi, 2
    lea rsi, [rel tb_line_prefix]
    mov edx, tb_line_prefix_len
    call sys_write
    mov rax, [rbx + PyCodeObject.co_name]
    test rax, rax
    jz .no_funcname
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    mov edi, 2
    call sys_write
.no_funcname:
    mov edi, 2
    lea rsi, [rel tb_newline]
    mov edx, 1
    call sys_write

.no_filename:
    ; "TypeName: message"
    mov r13, [r15 + ThreadState.current_exception]
    mov rax, [r13 + PyExceptionObject.ob_type]
    mov rsi, [rax + PyTypeObject.tp_name]
    xor edx, edx
.strlen1:
    cmp byte [rsi + rdx], 0
    je .strlen1_done
    inc edx
    jmp .strlen1
.strlen1_done:
    mov edi, 2
    call sys_write

    ; the message, when it is a str
    mov rbx, [r13 + PyExceptionObject.exc_value]
    V_TEST_PTR rbx, rcx
    ja .no_message
    mov edi, 2
    lea rsi, [rel tb_colon]
    mov edx, 2
    call sys_write
    mov rcx, [rbx + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .no_message
    lea rsi, [rbx + PyStrObject.data]
    mov rdx, [rbx + PyStrObject.ob_size]
    mov edi, 2
    call sys_write

.no_message:
    mov edi, 2
    lea rsi, [rel tb_newline]
    mov edx, 1
    call sys_write

    mov edi, 1
    call sys_exit
END_FUNC op_interpreter_exit

;; ============================================================================
;; op_extended_arg() -> dispatches the NEXT instruction with its arg extended
;;
;; Shifts current arg left 8 bits, combines with next instruction's arg,
;; then dispatches next instruction with the combined arg.
;; Can chain: multiple EXTENDED_ARGs shift 8 more bits each time.
;; ============================================================================
DEF_FUNC_BARE_LOCAL op_extended_arg
    shl ecx, 8                 ; shift current arg left 8
    movzx eax, byte [rbx]     ; next opcode
    movzx edx, byte [rbx+1]   ; next arg
    or ecx, edx               ; combine args
    add rbx, 2                 ; advance past next instruction
    _DISPATCH_JMP              ; dispatch with combined arg in ecx
END_FUNC op_extended_arg

;; ============================================================================
;; op_load_assertion_error() -> pushes AssertionError and dispatches
;; ============================================================================
extern exc_AssertionError_type
DEF_FUNC_BARE_LOCAL op_load_assertion_error
    lea rax, [rel exc_AssertionError_type]
    INCREF_VM rax
    VPUSH_PTR rax
    DISPATCH
END_FUNC op_load_assertion_error

;; ============================================================================
;; eval_s1_hook_thunk(rax = op, ecx = arg, r14 = cached TOS) -> eval_hook_thunk
;; State-1 tracing entry: spills cached TOS so trace/profile/fault hooks always
;; observe the canonical State-0 stack.
;; ============================================================================
DEF_FUNC_BARE eval_s1_hook_thunk
    VPUSH r14
    jmp eval_hook_thunk
END_FUNC eval_s1_hook_thunk

;; ============================================================================
;; op_extended_arg_s1(ecx = hi arg, r14 = cached TOS) -> DISPATCH_S1
;; State-1 EXTENDED_ARG: composes next opcode's argument while keeping r14 live.
;; ============================================================================
DEF_FUNC_BARE_LOCAL op_extended_arg_s1
    shl ecx, 8
    movzx eax, byte [rbx]
    movzx edx, byte [rbx + 1]
    or ecx, edx
    add rbx, 2
    _DISPATCH_JMP_S1
END_FUNC op_extended_arg_s1

;; ============================================================================
;; Read-mostly hot interpreter globals (co-located on one 64-byte cache line)
;;
;; Every inline cache, OBJ_LOCK fast path, and call/frame entry reads one or
;; more of these words, and none is written during normal execution.  Packing
;; them on one dedicated 64B line keeps them resident in a single L1D line
;; with zero false sharing against writable globals.
;; ============================================================================
section .data
align 64

; Bits 0 and 1 select -t and sys.settrace. Bits 2 and 3 select fault snapshots
; for installed signal handlers and the native watchdog respectively.
global eval_hook_mask
eval_hook_mask:        dq 0

; Global builtins dict pointer (read by inline frame creation).
global builtins_dict_global
builtins_dict_global:  dq 0

; 0 while only the main thread is running Python; set to 1 before admitting a
; worker thread or foreign callback closure, unlatched back to 0 at an eval
; boundary once all workers have exited (and reset in a forked child).
global rt_threaded
rt_threaded:           db 0
                       times 39 db 0   ; pad read-mostly line to 64 bytes

; The table DISPATCH indexes.  Each entry names its handler until a hook is
; set; eval_hooks_set, in src/systrace.asm, then points all 256 at
; eval_hook_thunk and keeps the handlers in opcode_table_real, which is how a
; hook reaches handlers that dispatch inline -- which is all of them.
align 64
global opcode_table
opcode_table:
    dq op_cache              ; 0   = CACHE
    dq op_pop_top            ; 1   = POP_TOP
    dq op_push_null          ; 2   = PUSH_NULL
    dq op_interpreter_exit   ; 3   = INTERPRETER_EXIT
    dq op_end_for            ; 4   = END_FOR
    dq op_end_send           ; 5   = END_SEND
    dq op_binary_op_add_float      ; 6   = BINARY_OP_ADD_FLOAT (specialized)
    dq op_binary_op_add_int        ; 7   = BINARY_OP_ADD_INT (specialized)
    dq op_unimplemented            ; 8
    dq op_nop                      ; 9   = NOP
    dq op_binary_op_inplace_add_unicode ; 10 = BINARY_OP_INPLACE_ADD_UNICODE (specialized)
    dq op_unary_negative           ; 11  = UNARY_NEGATIVE
    dq op_unary_not                ; 12  = UNARY_NOT
    dq op_binary_op_multiply_float ; 13  = BINARY_OP_MULTIPLY_FLOAT (specialized)
    dq op_binary_op_multiply_int   ; 14  = BINARY_OP_MULTIPLY_INT (specialized)
    dq op_unary_invert             ; 15  = UNARY_INVERT
    dq op_binary_op_subtract_float ; 16  = BINARY_OP_SUBTRACT_FLOAT (specialized)
    dq op_unimplemented            ; 17  = RESERVED
    dq op_binary_op_subtract_int   ; 18  = BINARY_OP_SUBTRACT_INT (specialized)
    dq op_unimplemented            ; 19
    dq op_unimplemented            ; 20
    dq op_binary_subscr_list_int   ; 21  = BINARY_SUBSCR_LIST_INT (specialized)
    dq op_binary_subscr_tuple_int  ; 22  = BINARY_SUBSCR_TUPLE_INT (specialized)
    dq op_call_py_exact_args            ; 23  = CALL_PY_EXACT_ARGS (specialized)
    dq op_call_bound_method             ; 24  = CALL_BOUND_METHOD (specialized)
    dq op_binary_subscr      ; 25  = BINARY_SUBSCR
    dq op_binary_slice       ; 26  = BINARY_SLICE
    dq op_store_slice        ; 27  = STORE_SLICE
    dq op_call_builtin_method ; 28  = CALL_BUILTIN_METHOD (specialized)
    dq op_call_type_plain     ; 29  = CALL_TYPE_PLAIN (specialized)
    dq op_get_len            ; 30  = GET_LEN
    dq op_match_mapping      ; 31  = MATCH_MAPPING
    dq op_match_sequence     ; 32  = MATCH_SEQUENCE
    dq op_match_keys         ; 33  = MATCH_KEYS
    dq op_call_type_init      ; 34  = CALL_TYPE_INIT (specialized)
    dq op_push_exc_info      ; 35  = PUSH_EXC_INFO
    dq op_check_exc_match    ; 36  = CHECK_EXC_MATCH
    dq op_check_eg_match     ; 37  = CHECK_EG_MATCH
    dq op_unimplemented      ; 38
    dq op_unimplemented      ; 39
    dq op_unimplemented      ; 40
    dq op_unimplemented      ; 41
    dq op_unimplemented      ; 42
    dq op_unimplemented      ; 43
    dq op_unimplemented      ; 44
    dq op_unimplemented      ; 45
    dq op_unimplemented      ; 46
    dq op_unimplemented      ; 47
    dq op_unimplemented      ; 48
    dq op_with_except_start  ; 49  = WITH_EXCEPT_START
    dq op_get_aiter          ; 50  = GET_AITER
    dq op_get_anext          ; 51  = GET_ANEXT
    dq op_before_async_with  ; 52  = BEFORE_ASYNC_WITH
    dq op_before_with        ; 53  = BEFORE_WITH
    dq op_end_async_for      ; 54  = END_ASYNC_FOR
    dq op_cleanup_throw      ; 55  = CLEANUP_THROW
    dq op_unimplemented      ; 56
    dq op_compare_op_float   ; 57  = COMPARE_OP_FLOAT (specialized)
    dq op_compare_op_int     ; 58  = COMPARE_OP_INT (specialized)
    dq op_unimplemented      ; 59
    dq op_store_subscr       ; 60  = STORE_SUBSCR
    dq op_delete_subscr      ; 61  = DELETE_SUBSCR
    dq op_for_iter_list      ; 62  = FOR_ITER_LIST (specialized)
    dq op_unimplemented      ; 63
    dq op_for_iter_range     ; 64  = FOR_ITER_RANGE (specialized)
    dq op_unimplemented      ; 65
    dq op_unimplemented      ; 66
    dq op_unimplemented      ; 67
    dq op_get_iter           ; 68  = GET_ITER
    dq op_get_yield_from_iter ; 69  = GET_YIELD_FROM_ITER
    dq op_unimplemented      ; 70
    dq op_load_build_class   ; 71  = LOAD_BUILD_CLASS
    dq op_unimplemented      ; 72
    dq op_load_attr_instance_value ; 73 = LOAD_ATTR_INSTANCE_VALUE (specialized)
    dq op_load_assertion_error ; 74  = LOAD_ASSERTION_ERROR
    dq op_return_generator   ; 75  = RETURN_GENERATOR
    dq op_load_attr_slot     ; 76  = LOAD_ATTR_SLOT (specialized)
    dq op_load_attr_property ; 77  = LOAD_ATTR_PROPERTY (specialized)
    dq op_load_attr_module   ; 78  = LOAD_ATTR_MODULE (specialized)
    dq op_unimplemented      ; 79
    dq op_unimplemented      ; 80
    dq op_load_attr_method_no_dict     ; 81 = LOAD_ATTR_METHOD_NO_DICT (specialized)
    dq op_load_attr_method_with_values ; 82 = LOAD_ATTR_METHOD_WITH_VALUES (specialized)
    dq op_return_value       ; 83  = RETURN_VALUE
    dq op_unimplemented      ; 84
    dq op_setup_annotations  ; 85  = SETUP_ANNOTATIONS
    dq op_unimplemented      ; 86
    dq op_load_locals        ; 87  = LOAD_LOCALS
    dq op_unimplemented      ; 88
    dq op_pop_except         ; 89  = POP_EXCEPT
    dq op_store_name         ; 90  = STORE_NAME
    dq op_delete_name        ; 91  = DELETE_NAME
    dq op_unpack_sequence    ; 92  = UNPACK_SEQUENCE
    dq op_for_iter           ; 93  = FOR_ITER
    dq op_unpack_ex          ; 94  = UNPACK_EX
    dq op_store_attr         ; 95  = STORE_ATTR
    dq op_delete_attr        ; 96  = DELETE_ATTR
    dq op_store_global       ; 97  = STORE_GLOBAL
    dq op_delete_global      ; 98  = DELETE_GLOBAL
    dq op_swap               ; 99  = SWAP
    dq op_load_const         ; 100 = LOAD_CONST
    dq op_load_name          ; 101 = LOAD_NAME
    dq op_build_tuple        ; 102 = BUILD_TUPLE
    dq op_build_list         ; 103 = BUILD_LIST
    dq op_build_set          ; 104 = BUILD_SET
    dq op_build_map          ; 105 = BUILD_MAP
    dq op_load_attr          ; 106 = LOAD_ATTR
    dq op_compare_op         ; 107 = COMPARE_OP
    dq op_import_name        ; 108 = IMPORT_NAME
    dq op_import_from        ; 109 = IMPORT_FROM
    dq op_jump_forward       ; 110 = JUMP_FORWARD
    dq op_load_global_builtin ; 111 = LOAD_GLOBAL_BUILTIN (specialized)
    dq op_load_global_module  ; 112 = LOAD_GLOBAL_MODULE (specialized)
    dq op_store_attr_instance_value ; 113 = STORE_ATTR_INSTANCE_VALUE (specialized)
    dq op_pop_jump_if_false  ; 114 = POP_JUMP_IF_FALSE
    dq op_pop_jump_if_true   ; 115 = POP_JUMP_IF_TRUE
    dq op_load_global        ; 116 = LOAD_GLOBAL
    dq op_is_op              ; 117 = IS_OP
    dq op_contains_op        ; 118 = CONTAINS_OP
    dq op_reraise            ; 119 = RERAISE
    dq op_copy               ; 120 = COPY
    dq op_return_const       ; 121 = RETURN_CONST
    dq op_binary_op          ; 122 = BINARY_OP
    dq op_send               ; 123 = SEND
    dq op_load_fast          ; 124 = LOAD_FAST
    dq op_store_fast         ; 125 = STORE_FAST
    dq op_delete_fast        ; 126 = DELETE_FAST
    dq op_load_fast_check    ; 127 = LOAD_FAST_CHECK
    dq op_pop_jump_if_not_none ; 128 = POP_JUMP_IF_NOT_NONE
    dq op_pop_jump_if_none   ; 129 = POP_JUMP_IF_NONE
    dq op_raise_varargs      ; 130 = RAISE_VARARGS
    dq op_get_awaitable      ; 131 = GET_AWAITABLE
    dq op_make_function      ; 132 = MAKE_FUNCTION
    dq op_build_slice        ; 133 = BUILD_SLICE
    dq op_jump_backward_no_interrupt ; 134 = JUMP_BACKWARD_NO_INTERRUPT
    dq op_make_cell          ; 135 = MAKE_CELL
    dq op_load_closure       ; 136 = LOAD_CLOSURE
    dq op_load_deref         ; 137 = LOAD_DEREF
    dq op_store_deref        ; 138 = STORE_DEREF
    dq op_delete_deref       ; 139 = DELETE_DEREF
    dq op_jump_backward      ; 140 = JUMP_BACKWARD
    dq op_load_super_attr    ; 141 = LOAD_SUPER_ATTR
    dq op_call_function_ex   ; 142 = CALL_FUNCTION_EX
    dq op_load_fast_and_clear ; 143 = LOAD_FAST_AND_CLEAR
    dq op_extended_arg       ; 144 = EXTENDED_ARG
    dq op_list_append        ; 145 = LIST_APPEND
    dq op_set_add            ; 146 = SET_ADD
    dq op_map_add            ; 147 = MAP_ADD
    dq op_store_attr_slot    ; 148 = STORE_ATTR_SLOT (specialized)
    dq op_copy_free_vars     ; 149 = COPY_FREE_VARS
    dq op_yield_value        ; 150 = YIELD_VALUE
    dq op_resume             ; 151 = RESUME
    dq op_match_class        ; 152 = MATCH_CLASS
    dq op_store_attr_property ; 153 = STORE_ATTR_PROPERTY (specialized)
    dq op_unimplemented      ; 154
    dq op_format_value       ; 155 = FORMAT_VALUE
    dq op_build_const_key_map ; 156 = BUILD_CONST_KEY_MAP
    dq op_build_string       ; 157 = BUILD_STRING
    dq op_unimplemented      ; 158
    dq op_unimplemented      ; 159
    dq op_store_subscr_list_int ; 160 = STORE_SUBSCR_LIST_INT (specialized)
    dq op_unpack_sequence_list ; 161 = UNPACK_SEQUENCE_LIST (specialized)
    dq op_list_extend        ; 162 = LIST_EXTEND
    dq op_set_update         ; 163 = SET_UPDATE
    dq op_dict_merge         ; 164 = DICT_MERGE
    dq op_dict_update        ; 165 = DICT_UPDATE
    dq op_unpack_sequence_tuple ; 166 = UNPACK_SEQUENCE_TUPLE (specialized)
    dq op_unpack_sequence_two_tuple ; 167 = UNPACK_SEQUENCE_TWO_TUPLE (specialized)
    dq op_unimplemented      ; 168
    dq op_unimplemented      ; 169
    dq op_unimplemented      ; 170
    dq op_call               ; 171 = CALL
    dq op_kw_names           ; 172 = KW_NAMES
    dq op_call_intrinsic_1   ; 173 = CALL_INTRINSIC_1
    dq op_call_intrinsic_2   ; 174 = CALL_INTRINSIC_2
    dq op_load_from_dict_or_globals ; 175 = LOAD_FROM_DICT_OR_GLOBALS
    dq op_load_from_dict_or_deref ; 176 = LOAD_FROM_DICT_OR_DEREF
    dq op_unimplemented      ; 177
    dq op_unimplemented      ; 178
    dq op_unimplemented      ; 179
    dq op_unimplemented      ; 180
    dq op_unimplemented      ; 181
    dq op_unimplemented      ; 182
    dq op_unimplemented      ; 183
    dq op_unimplemented      ; 184
    dq op_unimplemented      ; 185
    dq op_unimplemented      ; 186
    dq op_unimplemented      ; 187
    dq op_unimplemented      ; 188
    dq op_unimplemented      ; 189
    dq op_unimplemented      ; 190
    dq op_unimplemented      ; 191
    dq op_unimplemented      ; 192
    dq op_unimplemented      ; 193
    dq op_unimplemented      ; 194
    dq op_unimplemented      ; 195
    dq op_unimplemented      ; 196
    dq op_unimplemented      ; 197
    dq op_unimplemented      ; 198
    dq op_unimplemented      ; 199
    dq op_binary_op_truediv_float   ; 200 = BINARY_OP_TRUEDIV_FLOAT (apython-only)
    dq op_binary_op_floordiv_int    ; 201 = BINARY_OP_FLOORDIV_INT (apython-only)
    dq op_binary_op_and_int         ; 202 = BINARY_OP_AND_INT (apython-only)
    dq op_binary_op_or_int          ; 203 = BINARY_OP_OR_INT (apython-only)
    dq op_binary_op_xor_int         ; 204 = BINARY_OP_XOR_INT (apython-only)
    dq op_binary_op_remainder_int   ; 205 = BINARY_OP_REMAINDER_INT (apython-only)
    dq op_binary_op_lshift_int      ; 206 = BINARY_OP_LSHIFT_INT (apython-only)
    dq op_binary_op_rshift_int      ; 207 = BINARY_OP_RSHIFT_INT (apython-only)
    dq op_binary_op_power_int         ; 208 = BINARY_OP_POWER_INT (apython-only)
    dq op_binary_op_truediv_int     ; 209 = BINARY_OP_TRUEDIV_INT (apython-only)
    dq op_compare_op_int_jump_ae        ; 210 = COMPARE_OP_INT_JUMP_AE (superinstruction)
    dq op_compare_op_int_jump_a         ; 211 = COMPARE_OP_INT_JUMP_A (superinstruction)
    dq op_compare_op_float_lt_jf        ; 212 = COMPARE_OP_FLOAT_LT_JF (superinstruction)
    dq op_compare_op_float_le_jf        ; 213 = COMPARE_OP_FLOAT_LE_JF (superinstruction)
    dq op_load_fast_load_fast           ; 214 = LOAD_FAST_LOAD_FAST (superinstruction)
    dq op_store_fast_load_fast          ; 215 = STORE_FAST_LOAD_FAST (superinstruction)
    dq op_load_fast_load_const          ; 216 = LOAD_FAST_LOAD_CONST (superinstruction)
    dq op_store_fast_jump_backward      ; 217 = STORE_FAST_JUMP_BACKWARD (superinstruction)
    dq op_load_const_store_fast         ; 218 = LOAD_CONST_STORE_FAST (superinstruction)
    dq op_binary_op_add_int_store_fast  ; 219 = BINARY_OP_ADD_INT_STORE_FAST (superinstruction)
    dq op_binary_op_subtract_int_store_fast ; 220 = BINARY_OP_SUBTRACT_INT_STORE_FAST (superinstruction)
    dq op_for_iter_range_store_fast     ; 221 = FOR_ITER_RANGE_STORE_FAST (superinstruction)
    dq op_call_list_append_pop          ; 222 = CALL_LIST_APPEND_POP (superinstruction)
    dq op_compare_op_int_jump_ne        ; 223 = COMPARE_OP_INT_JUMP_NE (superinstruction)
    dq op_compare_op_int_jump_e         ; 224 = COMPARE_OP_INT_JUMP_E (superinstruction)
    dq op_compare_op_int_jump_be        ; 225 = COMPARE_OP_INT_JUMP_BE (superinstruction)
    dq op_compare_op_int_jump_b         ; 226 = COMPARE_OP_INT_JUMP_B (superinstruction)
    dq op_compare_op_float_gt_jf        ; 227 = COMPARE_OP_FLOAT_GT_JF (superinstruction)
    dq op_compare_op_float_ge_jf        ; 228 = COMPARE_OP_FLOAT_GE_JF (superinstruction)
    dq op_compare_op_float_lt_jt        ; 229 = COMPARE_OP_FLOAT_LT_JT (superinstruction)
    dq op_compare_op_float_le_jt        ; 230 = COMPARE_OP_FLOAT_LE_JT (superinstruction)
    dq op_compare_op_float_gt_jt        ; 231 = COMPARE_OP_FLOAT_GT_JT (superinstruction)
    dq op_compare_op_float_ge_jt        ; 232 = COMPARE_OP_FLOAT_GE_JT (superinstruction)
    dq op_compare_op_float_ne_jt        ; 233 = COMPARE_OP_FLOAT_NE_JT (superinstruction)
    dq op_compare_op_float_eq_jt        ; 234 = COMPARE_OP_FLOAT_EQ_JT (superinstruction)
    dq op_compare_op_str_eq             ; 235 = COMPARE_OP_STR_EQ (superinstruction)
    dq op_compare_op_str_ne_jt          ; 236 = COMPARE_OP_STR_NE_JT (superinstruction)
    dq op_compare_op_str_eq_jt          ; 237 = COMPARE_OP_STR_EQ_JT (superinstruction)
    dq op_unimplemented      ; 238
    dq op_unimplemented      ; 239
    dq op_unimplemented      ; 240
    dq op_unimplemented      ; 241
    dq op_unimplemented      ; 242
    dq op_unimplemented      ; 243
    dq op_unimplemented      ; 244
    dq op_unimplemented      ; 245
    dq op_unimplemented      ; 246
    dq op_unimplemented      ; 247
    dq op_unimplemented      ; 248
    dq op_unimplemented      ; 249
    dq op_unimplemented      ; 250
    dq op_unimplemented      ; 251
    dq op_unimplemented      ; 252
    dq op_unimplemented      ; 253
    dq op_unimplemented      ; 254
    dq op_unimplemented      ; 255

; S1_SPILL first[, last] -- State-1 table entries for opcodes with no State-1
; handler.  Each gets its own stub, op_s1_spill_<n>, laid down in .text beside
; the table entry that names it: spill the cached TOS onto [r13], then jump
; through opcode_table[n] to the State-0 handler.  One stub per opcode makes
; every such jump monomorphic -- the one shared stub this replaces fanned out
; to some two hundred targets from a single indirect jump -- and opcode_table
; stays the only place a handler is named.
;
; While a trace hook is set every opcode_table_s1 entry is
; eval_s1_hook_thunk and no stub is dispatched to.  A thread already inside a
; stub when another thread sets the hook jumps to eval_hook_thunk with r14
; spilled, which is exactly what eval_s1_hook_thunk does.
%macro S1_SPILL 1-2
%if %0 == 2
  %assign %%last %2
%else
  %assign %%last %1
%endif
%assign %%n %1
%rep %%last - %1 + 1
    [section .text.hot]
    global op_s1_spill_%[%%n]:function (op_s1_spill_%[%%n].end - op_s1_spill_%[%%n])
op_s1_spill_%[%%n]:
    VPUSH r14
    jmp [rel opcode_table + %%n * 8]
op_s1_spill_%[%%n].end:
    __?SECT?__
    dq op_s1_spill_%[%%n]
%assign %%n %%n + 1
%endrep
%endmacro

; State-1 (TOS cached in r14) 256-entry dispatch table.  Opcodes without a
; dedicated S1 handler get an S1_SPILL stub.
align 64
global opcode_table_s1
opcode_table_s1:
    dq op_cache_s1               ; 0   = CACHE
    dq op_pop_top_s1             ; 1   = POP_TOP
    S1_SPILL 2, 5
    dq op_binary_op_add_float_s1 ; 6   = BINARY_OP_ADD_FLOAT
    dq op_binary_op_add_int_s1   ; 7   = BINARY_OP_ADD_INT
    S1_SPILL 8
    dq op_nop_s1                 ; 9   = NOP
    S1_SPILL 10
    dq op_unary_negative_s1      ; 11  = UNARY_NEGATIVE
    dq op_unary_not_s1           ; 12  = UNARY_NOT
    dq op_binary_op_multiply_float_s1 ; 13 = BINARY_OP_MULTIPLY_FLOAT
    dq op_binary_op_multiply_int_s1   ; 14 = BINARY_OP_MULTIPLY_INT
    dq op_unary_invert_s1        ; 15  = UNARY_INVERT
    dq op_binary_op_subtract_float_s1 ; 16 = BINARY_OP_SUBTRACT_FLOAT
    S1_SPILL 17
    dq op_binary_op_subtract_int_s1   ; 18 = BINARY_OP_SUBTRACT_INT
    S1_SPILL 19, 20
    dq op_binary_subscr_list_int_s1   ; 21 = BINARY_SUBSCR_LIST_INT
    dq op_binary_subscr_tuple_int_s1  ; 22 = BINARY_SUBSCR_TUPLE_INT
    S1_SPILL 23, 56
    dq op_compare_op_float_s1    ; 57  = COMPARE_OP_FLOAT
    dq op_compare_op_int_s1      ; 58  = COMPARE_OP_INT
    S1_SPILL 59, 72
    dq op_load_attr_instance_value_s1 ; 73 = LOAD_ATTR_INSTANCE_VALUE
    S1_SPILL 74, 75
    dq op_load_attr_slot_s1      ; 76  = LOAD_ATTR_SLOT
    S1_SPILL 77
    dq op_load_attr_module_s1    ; 78  = LOAD_ATTR_MODULE
    S1_SPILL 79, 80
    dq op_load_attr_method_no_dict_s1 ; 81 = LOAD_ATTR_METHOD_NO_DICT
    S1_SPILL 82
    dq op_return_value_s1        ; 83  = RETURN_VALUE
    S1_SPILL 84, 98
    dq op_swap_s1                ; 99  = SWAP
    dq op_load_const_s1          ; 100 = LOAD_CONST
    S1_SPILL 101, 109
    dq op_jump_forward_s1        ; 110 = JUMP_FORWARD
    dq op_load_global_builtin_s1 ; 111 = LOAD_GLOBAL_BUILTIN
    dq op_load_global_module_s1  ; 112 = LOAD_GLOBAL_MODULE
    S1_SPILL 113
    dq op_pop_jump_if_false_s1   ; 114 = POP_JUMP_IF_FALSE
    dq op_pop_jump_if_true_s1    ; 115 = POP_JUMP_IF_TRUE
    S1_SPILL 116
    dq op_is_op_s1               ; 117 = IS_OP
    S1_SPILL 118, 119
    dq op_copy_s1                ; 120 = COPY
    S1_SPILL 121, 123
    dq op_load_fast_s1           ; 124 = LOAD_FAST
    dq op_store_fast_s1          ; 125 = STORE_FAST
    S1_SPILL 126
    dq op_load_fast_check_s1     ; 127 = LOAD_FAST_CHECK
    dq op_pop_jump_if_not_none_s1 ; 128 = POP_JUMP_IF_NOT_NONE
    dq op_pop_jump_if_none_s1    ; 129 = POP_JUMP_IF_NONE
    S1_SPILL 130, 143
    dq op_extended_arg_s1        ; 144 = EXTENDED_ARG
    S1_SPILL 145, 149
    dq op_yield_value_s1         ; 150 = YIELD_VALUE
    S1_SPILL 151, 159
    dq op_store_subscr_list_int_s1    ; 160 = STORE_SUBSCR_LIST_INT
    S1_SPILL 161, 199
    dq op_binary_op_truediv_float_s1  ; 200 = BINARY_OP_TRUEDIV_FLOAT
    dq op_binary_op_floordiv_int_s1   ; 201 = BINARY_OP_FLOORDIV_INT
    dq op_binary_op_and_int_s1        ; 202 = BINARY_OP_AND_INT
    dq op_binary_op_or_int_s1         ; 203 = BINARY_OP_OR_INT
    dq op_binary_op_xor_int_s1        ; 204 = BINARY_OP_XOR_INT
    dq op_binary_op_remainder_int_s1  ; 205 = BINARY_OP_REMAINDER_INT
    dq op_binary_op_lshift_int_s1     ; 206 = BINARY_OP_LSHIFT_INT
    dq op_binary_op_rshift_int_s1     ; 207 = BINARY_OP_RSHIFT_INT
    S1_SPILL 208
    dq op_binary_op_truediv_int_s1    ; 209 = BINARY_OP_TRUEDIV_INT
    dq op_compare_op_int_jump_ae_s1      ; 210 = COMPARE_OP_INT_JUMP_AE
    dq op_compare_op_int_jump_a_s1       ; 211 = COMPARE_OP_INT_JUMP_A
    dq op_compare_op_float_lt_jf_s1      ; 212 = COMPARE_OP_FLOAT_LT_JF
    dq op_compare_op_float_le_jf_s1      ; 213 = COMPARE_OP_FLOAT_LE_JF
    dq op_load_fast_load_fast_s1         ; 214 = LOAD_FAST_LOAD_FAST
    dq op_store_fast_load_fast_s1        ; 215 = STORE_FAST_LOAD_FAST
    dq op_load_fast_load_const_s1        ; 216 = LOAD_FAST_LOAD_CONST
    dq op_store_fast_jump_backward_s1    ; 217 = STORE_FAST_JUMP_BACKWARD
    S1_SPILL 218
    dq op_binary_op_add_int_store_fast_s1      ; 219 = BINARY_OP_ADD_INT_STORE_FAST
    dq op_binary_op_subtract_int_store_fast_s1 ; 220 = BINARY_OP_SUBTRACT_INT_STORE_FAST
    S1_SPILL 221              ; FOR_ITER_RANGE_STORE_FAST
    dq op_call_list_append_pop_s1              ; 222 = CALL_LIST_APPEND_POP
    dq op_compare_op_int_jump_ne_s1      ; 223 = COMPARE_OP_INT_JUMP_NE
    dq op_compare_op_int_jump_e_s1       ; 224 = COMPARE_OP_INT_JUMP_E
    dq op_compare_op_int_jump_be_s1      ; 225 = COMPARE_OP_INT_JUMP_BE
    dq op_compare_op_int_jump_b_s1       ; 226 = COMPARE_OP_INT_JUMP_B
    dq op_compare_op_float_gt_jf_s1      ; 227 = COMPARE_OP_FLOAT_GT_JF
    dq op_compare_op_float_ge_jf_s1      ; 228 = COMPARE_OP_FLOAT_GE_JF
    dq op_compare_op_float_lt_jt_s1      ; 229 = COMPARE_OP_FLOAT_LT_JT
    dq op_compare_op_float_le_jt_s1      ; 230 = COMPARE_OP_FLOAT_LE_JT
    dq op_compare_op_float_gt_jt_s1      ; 231 = COMPARE_OP_FLOAT_GT_JT
    dq op_compare_op_float_ge_jt_s1      ; 232 = COMPARE_OP_FLOAT_GE_JT
    dq op_compare_op_float_ne_jt_s1      ; 233 = COMPARE_OP_FLOAT_NE_JT
    dq op_compare_op_float_eq_jt_s1      ; 234 = COMPARE_OP_FLOAT_EQ_JT
    dq op_compare_op_str_eq_s1           ; 235 = COMPARE_OP_STR_EQ
    dq op_compare_op_str_ne_jt_s1        ; 236 = COMPARE_OP_STR_NE_JT
    dq op_compare_op_str_eq_jt_s1        ; 237 = COMPARE_OP_STR_EQ_JT
    S1_SPILL 238, 255
%if ($ - opcode_table_s1) != 256 * 8
    %error "opcode_table_s1 must contain exactly 256 entries"
%endif

;; ============================================================================
;; The main thread's ThreadState (src/include/threadstate.inc)
;; ============================================================================
;; Every per-thread word the interpreter keeps -- current_exception and
;; handled_exception, the registers DISPATCH publishes, the pending words, the
;; recursion counters -- lives in a ThreadState reached through gs.  This is
;; the main thread's, installed by tstate_install as the first thing main does.
;;
;; `align 64` because the first line of the struct is the eight words DISPATCH
;; and eval_frame/eval_return touch; the struct keeps its byte flags at the end
;; so no word after them is off 8-byte alignment.  That arrangement was learned
;; the hard way when these were loose .bss words: a lone `resb 1` in the middle
;; put eval_saved_r12 across a line on every Python call.
;;
;; The two exception words answer different questions.  current_exception is
;; the one IN FLIGHT; handled_exception is the one an `except` block is
;; HANDLING -- CPython's tstate->exc_info->exc_value, which sys.exc_info()
;; reads, a bare `raise` re-raises and an implicit __context__ chains to.  A
;; generator swaps its own in and out around each resume (PyFrame.exc_state).
section .bss
alignb 64
global main_tstate
main_tstate: resb ThreadState_size

; The handlers opcode_table and opcode_table_s1 named before the first hook
; was set.  eval_hooks_set (src/systrace.asm) fills these once, restores the
; live tables from them, and eval_hook_thunk reaches the real handler here.
alignb 64
global opcode_table_real
opcode_table_real:    resq 256
global opcode_table_s1_real
opcode_table_s1_real: resq 256

section .text.hot
;; ============================================================================
;; tstate_install(rdi = ThreadState*) -> nothing
;;
;; Point gs at a ThreadState and record its own address in ts_self.  The
;; raw syscall, not glibc's: arch_prctl has no wrapper worth the PLT, and
;; nothing here may touch a field before gs is set.  Failure is fatal --
;; every opcode writes through gs.
;; ============================================================================
ARCH_SET_GS     equ 0x1001
DEF_FUNC tstate_install
    push rdi
    sub rsp, 8
    mov rsi, rdi
    mov edi, ARCH_SET_GS
    mov eax, SYS_arch_prctl
    syscall
    add rsp, 8
    pop rdi
    test rax, rax
    jnz .ti_failed
    mov [gs:ThreadState.ts_self], rdi
    cmp qword [rdi + ThreadState.ts_gen0], 0
    jne .ti_have_gen0
    lea rax, [rdi + ThreadState.ts_gen0]
    lea rcx, [rax + 7]                  ; GC_TAG_LOCAL = 7
    mov [rax], rcx
    mov [rax + 8], rax
.ti_have_gen0:
    cmp dword [gs:ThreadState.ts_tid], 0
    jne .ti_have_tid
    mov dword [gs:ThreadState.ts_tid], 1
    mov qword [gs:ThreadState.ts_bias_match], 1
.ti_have_tid:
    call tstate_stack_floor
    leave
    ret
.ti_failed:
    CSTRING rdi, "tstate_install: arch_prctl(ARCH_SET_GS) failed"
    call fatal_error
END_FUNC tstate_install

;; tstate_stack_floor() -> void
;; Reserve native stack space for creating and unwinding RecursionError.
;; A pthread may have a much smaller stack than the main thread.
TSF_BASE  equ 8
TSF_SIZE  equ 16
TSF_ATTR  equ 72             ; 56-byte pthread_attr_t
TSF_FRAME equ 80
DEF_FUNC_LOCAL tstate_stack_floor, TSF_FRAME
    extern pthread_self
    call pthread_self
    mov rdi, rax
    lea rsi, [rbp - TSF_ATTR]
    extern pthread_getattr_np
    call pthread_getattr_np
    test eax, eax
    jnz .out
    lea rdi, [rbp - TSF_ATTR]
    lea rsi, [rbp - TSF_BASE]
    lea rdx, [rbp - TSF_SIZE]
    extern pthread_attr_getstack
    call pthread_attr_getstack
    test eax, eax
    jnz .destroy
    mov rax, [rbp - TSF_SIZE]
    shr rax, 2
    mov edx, 128 * 1024
    cmp rax, rdx
    cmova rax, rdx
    add rax, [rbp - TSF_BASE]
    mov [gs:ThreadState.eval_stack_floor], rax
.destroy:
    lea rdi, [rbp - TSF_ATTR]
    extern pthread_attr_destroy
    call pthread_attr_destroy
.out:
    leave
    ret
END_FUNC tstate_stack_floor

;; ============================================================================
;; Read-only data for traceback printing
;; ============================================================================
section .rodata
tb_header: db "Traceback (most recent call last):", 10
tb_header_len equ $ - tb_header

tb_file_prefix: db '  File "', 0
tb_file_prefix_len equ $ - tb_file_prefix - 1

tb_line_prefix: db '", line ?, in '
tb_line_prefix_len equ $ - tb_line_prefix

tb_colon: db ": "
tb_newline: db 10

;; ============================================================================
;; Trace output helper strings
;; ============================================================================
trace_prefix: db "  "
trace_space: db " "

;; ============================================================================
;; Opcode name strings
;; ============================================================================
opn_unknown: db "???", 0
opn_CACHE: db "CACHE", 0
opn_POP_TOP: db "POP_TOP", 0
opn_PUSH_NULL: db "PUSH_NULL", 0
opn_INTERPRETER_EXIT: db "INTERPRETER_EXIT", 0
opn_END_FOR: db "END_FOR", 0
opn_END_SEND: db "END_SEND", 0
opn_NOP: db "NOP", 0
opn_UNARY_NEGATIVE: db "UNARY_NEGATIVE", 0
opn_UNARY_NOT: db "UNARY_NOT", 0
opn_UNARY_INVERT: db "UNARY_INVERT", 0
opn_BINARY_SUBSCR: db "BINARY_SUBSCR", 0
opn_BINARY_SLICE: db "BINARY_SLICE", 0
opn_STORE_SLICE: db "STORE_SLICE", 0
opn_GET_LEN: db "GET_LEN", 0
opn_MATCH_MAPPING: db "MATCH_MAPPING", 0
opn_MATCH_SEQUENCE: db "MATCH_SEQUENCE", 0
opn_MATCH_KEYS: db "MATCH_KEYS", 0
opn_PUSH_EXC_INFO: db "PUSH_EXC_INFO", 0
opn_CHECK_EXC_MATCH: db "CHECK_EXC_MATCH", 0
opn_CHECK_EG_MATCH: db "CHECK_EG_MATCH", 0
opn_WITH_EXCEPT_START: db "WITH_EXCEPT_START", 0
opn_GET_AITER: db "GET_AITER", 0
opn_GET_ANEXT: db "GET_ANEXT", 0
opn_BEFORE_ASYNC_WITH: db "BEFORE_ASYNC_WITH", 0
opn_BEFORE_WITH: db "BEFORE_WITH", 0
opn_END_ASYNC_FOR: db "END_ASYNC_FOR", 0
opn_CLEANUP_THROW: db "CLEANUP_THROW", 0
opn_STORE_SUBSCR: db "STORE_SUBSCR", 0
opn_DELETE_SUBSCR: db "DELETE_SUBSCR", 0
opn_GET_ITER: db "GET_ITER", 0
opn_GET_YIELD_FROM_ITER: db "GET_YIELD_FROM_ITER", 0
opn_LOAD_BUILD_CLASS: db "LOAD_BUILD_CLASS", 0
opn_LOAD_ASSERTION_ERROR: db "LOAD_ASSERTION_ERROR", 0
opn_RETURN_GENERATOR: db "RETURN_GENERATOR", 0
opn_RETURN_VALUE: db "RETURN_VALUE", 0
opn_SETUP_ANNOTATIONS: db "SETUP_ANNOTATIONS", 0
opn_LOAD_LOCALS: db "LOAD_LOCALS", 0
opn_POP_EXCEPT: db "POP_EXCEPT", 0
opn_STORE_NAME: db "STORE_NAME", 0
opn_DELETE_NAME: db "DELETE_NAME", 0
opn_UNPACK_SEQUENCE: db "UNPACK_SEQUENCE", 0
opn_FOR_ITER: db "FOR_ITER", 0
opn_UNPACK_EX: db "UNPACK_EX", 0
opn_STORE_ATTR: db "STORE_ATTR", 0
opn_DELETE_ATTR: db "DELETE_ATTR", 0
opn_STORE_GLOBAL: db "STORE_GLOBAL", 0
opn_DELETE_GLOBAL: db "DELETE_GLOBAL", 0
opn_SWAP: db "SWAP", 0
opn_LOAD_CONST: db "LOAD_CONST", 0
opn_LOAD_NAME: db "LOAD_NAME", 0
opn_BUILD_TUPLE: db "BUILD_TUPLE", 0
opn_BUILD_LIST: db "BUILD_LIST", 0
opn_BUILD_SET: db "BUILD_SET", 0
opn_BUILD_MAP: db "BUILD_MAP", 0
opn_LOAD_ATTR: db "LOAD_ATTR", 0
opn_COMPARE_OP: db "COMPARE_OP", 0
opn_IMPORT_NAME: db "IMPORT_NAME", 0
opn_IMPORT_FROM: db "IMPORT_FROM", 0
opn_JUMP_FORWARD: db "JUMP_FORWARD", 0
opn_POP_JUMP_IF_FALSE: db "POP_JUMP_IF_FALSE", 0
opn_POP_JUMP_IF_TRUE: db "POP_JUMP_IF_TRUE", 0
opn_LOAD_GLOBAL: db "LOAD_GLOBAL", 0
opn_IS_OP: db "IS_OP", 0
opn_CONTAINS_OP: db "CONTAINS_OP", 0
opn_RERAISE: db "RERAISE", 0
opn_COPY: db "COPY", 0
opn_RETURN_CONST: db "RETURN_CONST", 0
opn_BINARY_OP: db "BINARY_OP", 0
opn_SEND: db "SEND", 0
opn_LOAD_FAST: db "LOAD_FAST", 0
opn_STORE_FAST: db "STORE_FAST", 0
opn_DELETE_FAST: db "DELETE_FAST", 0
opn_LOAD_FAST_CHECK: db "LOAD_FAST_CHECK", 0
opn_POP_JUMP_IF_NOT_NONE: db "POP_JUMP_IF_NOT_NONE", 0
opn_POP_JUMP_IF_NONE: db "POP_JUMP_IF_NONE", 0
opn_RAISE_VARARGS: db "RAISE_VARARGS", 0
opn_GET_AWAITABLE: db "GET_AWAITABLE", 0
opn_MAKE_FUNCTION: db "MAKE_FUNCTION", 0
opn_BUILD_SLICE: db "BUILD_SLICE", 0
opn_JUMP_BACKWARD_NO_INTERRUPT: db "JUMP_BACKWARD_NO_INTERRUPT", 0
opn_MAKE_CELL: db "MAKE_CELL", 0
opn_LOAD_CLOSURE: db "LOAD_CLOSURE", 0
opn_LOAD_DEREF: db "LOAD_DEREF", 0
opn_STORE_DEREF: db "STORE_DEREF", 0
opn_DELETE_DEREF: db "DELETE_DEREF", 0
opn_JUMP_BACKWARD: db "JUMP_BACKWARD", 0
opn_LOAD_SUPER_ATTR: db "LOAD_SUPER_ATTR", 0
opn_CALL_FUNCTION_EX: db "CALL_FUNCTION_EX", 0
opn_LOAD_FAST_AND_CLEAR: db "LOAD_FAST_AND_CLEAR", 0
opn_EXTENDED_ARG: db "EXTENDED_ARG", 0
opn_LIST_APPEND: db "LIST_APPEND", 0
opn_SET_ADD: db "SET_ADD", 0
opn_MAP_ADD: db "MAP_ADD", 0
opn_COPY_FREE_VARS: db "COPY_FREE_VARS", 0
opn_YIELD_VALUE: db "YIELD_VALUE", 0
opn_RESUME: db "RESUME", 0
opn_MATCH_CLASS: db "MATCH_CLASS", 0
opn_FORMAT_VALUE: db "FORMAT_VALUE", 0
opn_BUILD_CONST_KEY_MAP: db "BUILD_CONST_KEY_MAP", 0
opn_BUILD_STRING: db "BUILD_STRING", 0
opn_LIST_EXTEND: db "LIST_EXTEND", 0
opn_SET_UPDATE: db "SET_UPDATE", 0
opn_DICT_MERGE: db "DICT_MERGE", 0
opn_DICT_UPDATE: db "DICT_UPDATE", 0
opn_CALL: db "CALL", 0
opn_KW_NAMES: db "KW_NAMES", 0
opn_CALL_INTRINSIC_1: db "CALL_INTRINSIC_1", 0
opn_CALL_INTRINSIC_2: db "CALL_INTRINSIC_2", 0
opn_LOAD_FROM_DICT_OR_GLOBALS: db "LOAD_FROM_DICT_OR_GLOBALS", 0
opn_LOAD_FROM_DICT_OR_DEREF: db "LOAD_FROM_DICT_OR_DEREF", 0
opn_BINARY_OP_ADD_FLOAT: db "BINARY_OP_ADD_FLOAT", 0
opn_BINARY_OP_ADD_INT: db "BINARY_OP_ADD_INT", 0
opn_BINARY_OP_INPLACE_ADD_UNICODE: db "BINARY_OP_INPLACE_ADD_UNICODE", 0
opn_BINARY_OP_MULTIPLY_FLOAT: db "BINARY_OP_MULTIPLY_FLOAT", 0
opn_BINARY_OP_MULTIPLY_INT: db "BINARY_OP_MULTIPLY_INT", 0
opn_BINARY_OP_SUBTRACT_FLOAT: db "BINARY_OP_SUBTRACT_FLOAT", 0
opn_BINARY_OP_SUBTRACT_INT: db "BINARY_OP_SUBTRACT_INT", 0
opn_BINARY_SUBSCR_LIST_INT: db "BINARY_SUBSCR_LIST_INT", 0
opn_BINARY_SUBSCR_TUPLE_INT: db "BINARY_SUBSCR_TUPLE_INT", 0
opn_CALL_PY_EXACT_ARGS: db "CALL_PY_EXACT_ARGS", 0
opn_COMPARE_OP_FLOAT: db "COMPARE_OP_FLOAT", 0
opn_COMPARE_OP_INT: db "COMPARE_OP_INT", 0
opn_FOR_ITER_LIST: db "FOR_ITER_LIST", 0
opn_FOR_ITER_RANGE: db "FOR_ITER_RANGE", 0
opn_LOAD_ATTR_INSTANCE_VALUE: db "LOAD_ATTR_INSTANCE_VALUE", 0
opn_LOAD_ATTR_SLOT: db "LOAD_ATTR_SLOT", 0
opn_LOAD_ATTR_PROPERTY: db "LOAD_ATTR_PROPERTY", 0
opn_LOAD_ATTR_MODULE: db "LOAD_ATTR_MODULE", 0
opn_LOAD_ATTR_METHOD_WITH_VALUES: db "LOAD_ATTR_METHOD_WITH_VALUES", 0
opn_LOAD_GLOBAL_BUILTIN: db "LOAD_GLOBAL_BUILTIN", 0
opn_LOAD_GLOBAL_MODULE: db "LOAD_GLOBAL_MODULE", 0
opn_STORE_ATTR_INSTANCE_VALUE: db "STORE_ATTR_INSTANCE_VALUE", 0
opn_STORE_ATTR_SLOT: db "STORE_ATTR_SLOT", 0
opn_STORE_ATTR_PROPERTY: db "STORE_ATTR_PROPERTY", 0
opn_STORE_SUBSCR_LIST_INT: db "STORE_SUBSCR_LIST_INT", 0
opn_UNPACK_SEQUENCE_LIST: db "UNPACK_SEQUENCE_LIST", 0
opn_UNPACK_SEQUENCE_TUPLE: db "UNPACK_SEQUENCE_TUPLE", 0
opn_BINARY_OP_TRUEDIV_FLOAT: db "BINARY_OP_TRUEDIV_FLOAT", 0
opn_BINARY_OP_FLOORDIV_INT: db "BINARY_OP_FLOORDIV_INT", 0
opn_BINARY_OP_AND_INT: db "BINARY_OP_AND_INT", 0
opn_BINARY_OP_OR_INT: db "BINARY_OP_OR_INT", 0
opn_BINARY_OP_XOR_INT: db "BINARY_OP_XOR_INT", 0
opn_BINARY_OP_REMAINDER_INT: db "BINARY_OP_REMAINDER_INT", 0
opn_BINARY_OP_LSHIFT_INT: db "BINARY_OP_LSHIFT_INT", 0
opn_BINARY_OP_RSHIFT_INT: db "BINARY_OP_RSHIFT_INT", 0
opn_BINARY_OP_POWER_INT: db "BINARY_OP_POWER_INT", 0
opn_BINARY_OP_TRUEDIV_INT: db "BINARY_OP_TRUEDIV_INT", 0
opn_COMPARE_OP_INT_JUMP_AE: db "COMPARE_OP_INT_JUMP_AE", 0
opn_COMPARE_OP_INT_JUMP_A: db "COMPARE_OP_INT_JUMP_A", 0
opn_COMPARE_OP_INT_JUMP_NE: db "COMPARE_OP_INT_JUMP_NE", 0
opn_COMPARE_OP_INT_JUMP_E: db "COMPARE_OP_INT_JUMP_E", 0
opn_COMPARE_OP_INT_JUMP_BE: db "COMPARE_OP_INT_JUMP_BE", 0
opn_COMPARE_OP_INT_JUMP_B: db "COMPARE_OP_INT_JUMP_B", 0
opn_COMPARE_OP_FLOAT_LT_JF: db "COMPARE_OP_FLOAT_LT_JF", 0
opn_COMPARE_OP_FLOAT_LE_JF: db "COMPARE_OP_FLOAT_LE_JF", 0
opn_COMPARE_OP_FLOAT_GT_JF: db "COMPARE_OP_FLOAT_GT_JF", 0
opn_COMPARE_OP_FLOAT_GE_JF: db "COMPARE_OP_FLOAT_GE_JF", 0
opn_COMPARE_OP_FLOAT_LT_JT: db "COMPARE_OP_FLOAT_LT_JT", 0
opn_COMPARE_OP_FLOAT_LE_JT: db "COMPARE_OP_FLOAT_LE_JT", 0
opn_COMPARE_OP_FLOAT_GT_JT: db "COMPARE_OP_FLOAT_GT_JT", 0
opn_COMPARE_OP_FLOAT_GE_JT: db "COMPARE_OP_FLOAT_GE_JT", 0
opn_COMPARE_OP_FLOAT_NE_JT: db "COMPARE_OP_FLOAT_NE_JT", 0
opn_COMPARE_OP_FLOAT_EQ_JT: db "COMPARE_OP_FLOAT_EQ_JT", 0
opn_COMPARE_OP_STR_EQ: db "COMPARE_OP_STR_EQ", 0
opn_COMPARE_OP_STR_NE_JT: db "COMPARE_OP_STR_NE_JT", 0
opn_COMPARE_OP_STR_EQ_JT: db "COMPARE_OP_STR_EQ_JT", 0
opn_CALL_BUILTIN_METHOD: db "CALL_BUILTIN_METHOD", 0
opn_CALL_BOUND_METHOD: db "CALL_BOUND_METHOD", 0
opn_CALL_TYPE_PLAIN: db "CALL_TYPE_PLAIN", 0
opn_CALL_TYPE_INIT: db "CALL_TYPE_INIT", 0
opn_LOAD_ATTR_METHOD_NO_DICT: db "LOAD_ATTR_METHOD_NO_DICT", 0
opn_UNPACK_SEQUENCE_TWO_TUPLE: db "UNPACK_SEQUENCE_TWO_TUPLE", 0
opn_LOAD_FAST_LOAD_FAST: db "LOAD_FAST_LOAD_FAST", 0
opn_STORE_FAST_LOAD_FAST: db "STORE_FAST_LOAD_FAST", 0
opn_LOAD_FAST_LOAD_CONST: db "LOAD_FAST_LOAD_CONST", 0
opn_STORE_FAST_JUMP_BACKWARD: db "STORE_FAST_JUMP_BACKWARD", 0
opn_LOAD_CONST_STORE_FAST: db "LOAD_CONST_STORE_FAST", 0
opn_BINARY_OP_ADD_INT_STORE_FAST: db "BINARY_OP_ADD_INT_STORE_FAST", 0
opn_BINARY_OP_SUBTRACT_INT_STORE_FAST: db "BINARY_OP_SUBTRACT_INT_STORE_FAST", 0
opn_FOR_ITER_RANGE_STORE_FAST: db "FOR_ITER_RANGE_STORE_FAST", 0
opn_CALL_LIST_APPEND_POP: db "CALL_LIST_APPEND_POP", 0

;; ============================================================================
;; Opcode name lookup table (256 entries, in .data for relocations)
;; ============================================================================
section .data
align 8
global opcode_names
opcode_names:
    dq opn_CACHE                      ; 0
    dq opn_POP_TOP                    ; 1
    dq opn_PUSH_NULL                  ; 2
    dq opn_INTERPRETER_EXIT           ; 3
    dq opn_END_FOR                    ; 4
    dq opn_END_SEND                   ; 5
    dq opn_BINARY_OP_ADD_FLOAT        ; 6
    dq opn_BINARY_OP_ADD_INT          ; 7
    dq opn_unknown                    ; 8
    dq opn_NOP                        ; 9
    dq opn_BINARY_OP_INPLACE_ADD_UNICODE ; 10
    dq opn_UNARY_NEGATIVE             ; 11
    dq opn_UNARY_NOT                  ; 12
    dq opn_BINARY_OP_MULTIPLY_FLOAT   ; 13
    dq opn_BINARY_OP_MULTIPLY_INT     ; 14
    dq opn_UNARY_INVERT               ; 15
    dq opn_BINARY_OP_SUBTRACT_FLOAT   ; 16
    dq opn_unknown                    ; 17
    dq opn_BINARY_OP_SUBTRACT_INT     ; 18
    dq opn_unknown                    ; 19
    dq opn_unknown                    ; 20
    dq opn_BINARY_SUBSCR_LIST_INT     ; 21
    dq opn_BINARY_SUBSCR_TUPLE_INT    ; 22
    dq opn_CALL_PY_EXACT_ARGS         ; 23
    dq opn_CALL_BOUND_METHOD          ; 24
    dq opn_BINARY_SUBSCR              ; 25
    dq opn_BINARY_SLICE               ; 26
    dq opn_STORE_SLICE                ; 27
    dq opn_CALL_BUILTIN_METHOD        ; 28
    dq opn_CALL_TYPE_PLAIN            ; 29
    dq opn_GET_LEN                    ; 30
    dq opn_MATCH_MAPPING              ; 31
    dq opn_MATCH_SEQUENCE             ; 32
    dq opn_MATCH_KEYS                 ; 33
    dq opn_CALL_TYPE_INIT             ; 34
    dq opn_PUSH_EXC_INFO              ; 35
    dq opn_CHECK_EXC_MATCH            ; 36
    dq opn_CHECK_EG_MATCH             ; 37
    dq opn_unknown                    ; 38
    dq opn_unknown                    ; 39
    dq opn_unknown                    ; 40
    dq opn_unknown                    ; 41
    dq opn_unknown                    ; 42
    dq opn_unknown                    ; 43
    dq opn_unknown                    ; 44
    dq opn_unknown                    ; 45
    dq opn_unknown                    ; 46
    dq opn_unknown                    ; 47
    dq opn_unknown                    ; 48
    dq opn_WITH_EXCEPT_START          ; 49
    dq opn_GET_AITER                  ; 50
    dq opn_GET_ANEXT                  ; 51
    dq opn_BEFORE_ASYNC_WITH          ; 52
    dq opn_BEFORE_WITH                ; 53
    dq opn_END_ASYNC_FOR              ; 54
    dq opn_CLEANUP_THROW              ; 55
    dq opn_unknown                    ; 56
    dq opn_COMPARE_OP_FLOAT           ; 57
    dq opn_COMPARE_OP_INT             ; 58
    dq opn_unknown                    ; 59
    dq opn_STORE_SUBSCR               ; 60
    dq opn_DELETE_SUBSCR              ; 61
    dq opn_FOR_ITER_LIST              ; 62
    dq opn_unknown                    ; 63
    dq opn_FOR_ITER_RANGE             ; 64
    dq opn_unknown                    ; 65
    dq opn_unknown                    ; 66
    dq opn_unknown                    ; 67
    dq opn_GET_ITER                   ; 68
    dq opn_GET_YIELD_FROM_ITER        ; 69
    dq opn_unknown                    ; 70
    dq opn_LOAD_BUILD_CLASS           ; 71
    dq opn_unknown                    ; 72
    dq opn_LOAD_ATTR_INSTANCE_VALUE   ; 73
    dq opn_LOAD_ASSERTION_ERROR       ; 74
    dq opn_RETURN_GENERATOR           ; 75
    dq opn_LOAD_ATTR_SLOT             ; 76
    dq opn_LOAD_ATTR_PROPERTY         ; 77
    dq opn_LOAD_ATTR_MODULE           ; 78
    dq opn_unknown                    ; 79
    dq opn_unknown                    ; 80
    dq opn_LOAD_ATTR_METHOD_NO_DICT   ; 81
    dq opn_LOAD_ATTR_METHOD_WITH_VALUES ; 82
    dq opn_RETURN_VALUE               ; 83
    dq opn_unknown                    ; 84
    dq opn_SETUP_ANNOTATIONS          ; 85
    dq opn_unknown                    ; 86
    dq opn_LOAD_LOCALS                ; 87
    dq opn_unknown                    ; 88
    dq opn_POP_EXCEPT                 ; 89
    dq opn_STORE_NAME                 ; 90
    dq opn_DELETE_NAME                ; 91
    dq opn_UNPACK_SEQUENCE            ; 92
    dq opn_FOR_ITER                   ; 93
    dq opn_UNPACK_EX                  ; 94
    dq opn_STORE_ATTR                 ; 95
    dq opn_DELETE_ATTR                ; 96
    dq opn_STORE_GLOBAL               ; 97
    dq opn_DELETE_GLOBAL              ; 98
    dq opn_SWAP                       ; 99
    dq opn_LOAD_CONST                 ; 100
    dq opn_LOAD_NAME                  ; 101
    dq opn_BUILD_TUPLE                ; 102
    dq opn_BUILD_LIST                 ; 103
    dq opn_BUILD_SET                  ; 104
    dq opn_BUILD_MAP                  ; 105
    dq opn_LOAD_ATTR                  ; 106
    dq opn_COMPARE_OP                 ; 107
    dq opn_IMPORT_NAME                ; 108
    dq opn_IMPORT_FROM                ; 109
    dq opn_JUMP_FORWARD               ; 110
    dq opn_LOAD_GLOBAL_BUILTIN        ; 111
    dq opn_LOAD_GLOBAL_MODULE         ; 112
    dq opn_STORE_ATTR_INSTANCE_VALUE  ; 113
    dq opn_POP_JUMP_IF_FALSE          ; 114
    dq opn_POP_JUMP_IF_TRUE           ; 115
    dq opn_LOAD_GLOBAL                ; 116
    dq opn_IS_OP                      ; 117
    dq opn_CONTAINS_OP                ; 118
    dq opn_RERAISE                    ; 119
    dq opn_COPY                       ; 120
    dq opn_RETURN_CONST               ; 121
    dq opn_BINARY_OP                  ; 122
    dq opn_SEND                       ; 123
    dq opn_LOAD_FAST                  ; 124
    dq opn_STORE_FAST                 ; 125
    dq opn_DELETE_FAST                ; 126
    dq opn_LOAD_FAST_CHECK            ; 127
    dq opn_POP_JUMP_IF_NOT_NONE       ; 128
    dq opn_POP_JUMP_IF_NONE           ; 129
    dq opn_RAISE_VARARGS              ; 130
    dq opn_GET_AWAITABLE              ; 131
    dq opn_MAKE_FUNCTION              ; 132
    dq opn_BUILD_SLICE                ; 133
    dq opn_JUMP_BACKWARD_NO_INTERRUPT ; 134
    dq opn_MAKE_CELL                  ; 135
    dq opn_LOAD_CLOSURE               ; 136
    dq opn_LOAD_DEREF                 ; 137
    dq opn_STORE_DEREF                ; 138
    dq opn_DELETE_DEREF               ; 139
    dq opn_JUMP_BACKWARD              ; 140
    dq opn_LOAD_SUPER_ATTR            ; 141
    dq opn_CALL_FUNCTION_EX           ; 142
    dq opn_LOAD_FAST_AND_CLEAR        ; 143
    dq opn_EXTENDED_ARG               ; 144
    dq opn_LIST_APPEND                ; 145
    dq opn_SET_ADD                    ; 146
    dq opn_MAP_ADD                    ; 147
    dq opn_STORE_ATTR_SLOT            ; 148
    dq opn_COPY_FREE_VARS             ; 149
    dq opn_YIELD_VALUE                ; 150
    dq opn_RESUME                     ; 151
    dq opn_MATCH_CLASS                ; 152
    dq opn_STORE_ATTR_PROPERTY        ; 153
    dq opn_unknown                    ; 154
    dq opn_FORMAT_VALUE               ; 155
    dq opn_BUILD_CONST_KEY_MAP        ; 156
    dq opn_BUILD_STRING               ; 157
    dq opn_unknown                    ; 158
    dq opn_unknown                    ; 159
    dq opn_STORE_SUBSCR_LIST_INT      ; 160
    dq opn_UNPACK_SEQUENCE_LIST       ; 161
    dq opn_LIST_EXTEND                ; 162
    dq opn_SET_UPDATE                 ; 163
    dq opn_DICT_MERGE                 ; 164
    dq opn_DICT_UPDATE                ; 165
    dq opn_UNPACK_SEQUENCE_TUPLE      ; 166
    dq opn_UNPACK_SEQUENCE_TWO_TUPLE  ; 167
    dq opn_unknown                    ; 168
    dq opn_unknown                    ; 169
    dq opn_unknown                    ; 170
    dq opn_CALL                       ; 171
    dq opn_KW_NAMES                   ; 172
    dq opn_CALL_INTRINSIC_1           ; 173
    dq opn_CALL_INTRINSIC_2           ; 174
    dq opn_LOAD_FROM_DICT_OR_GLOBALS  ; 175
    dq opn_LOAD_FROM_DICT_OR_DEREF    ; 176
    dq opn_unknown                    ; 177
    dq opn_unknown                    ; 178
    dq opn_unknown                    ; 179
    dq opn_unknown                    ; 180
    dq opn_unknown                    ; 181
    dq opn_unknown                    ; 182
    dq opn_unknown                    ; 183
    dq opn_unknown                    ; 184
    dq opn_unknown                    ; 185
    dq opn_unknown                    ; 186
    dq opn_unknown                    ; 187
    dq opn_unknown                    ; 188
    dq opn_unknown                    ; 189
    dq opn_unknown                    ; 190
    dq opn_unknown                    ; 191
    dq opn_unknown                    ; 192
    dq opn_unknown                    ; 193
    dq opn_unknown                    ; 194
    dq opn_unknown                    ; 195
    dq opn_unknown                    ; 196
    dq opn_unknown                    ; 197
    dq opn_unknown                    ; 198
    dq opn_unknown                    ; 199
    dq opn_BINARY_OP_TRUEDIV_FLOAT    ; 200
    dq opn_BINARY_OP_FLOORDIV_INT     ; 201
    dq opn_BINARY_OP_AND_INT          ; 202
    dq opn_BINARY_OP_OR_INT           ; 203
    dq opn_BINARY_OP_XOR_INT          ; 204
    dq opn_BINARY_OP_REMAINDER_INT    ; 205
    dq opn_BINARY_OP_LSHIFT_INT       ; 206
    dq opn_BINARY_OP_RSHIFT_INT       ; 207
    dq opn_BINARY_OP_POWER_INT        ; 208
    dq opn_BINARY_OP_TRUEDIV_INT      ; 209
    dq opn_COMPARE_OP_INT_JUMP_AE     ; 210
    dq opn_COMPARE_OP_INT_JUMP_A      ; 211
    dq opn_COMPARE_OP_FLOAT_LT_JF     ; 212
    dq opn_COMPARE_OP_FLOAT_LE_JF     ; 213
    dq opn_LOAD_FAST_LOAD_FAST        ; 214
    dq opn_STORE_FAST_LOAD_FAST       ; 215
    dq opn_LOAD_FAST_LOAD_CONST       ; 216
    dq opn_STORE_FAST_JUMP_BACKWARD   ; 217
    dq opn_LOAD_CONST_STORE_FAST      ; 218
    dq opn_BINARY_OP_ADD_INT_STORE_FAST ; 219
    dq opn_BINARY_OP_SUBTRACT_INT_STORE_FAST ; 220
    dq opn_FOR_ITER_RANGE_STORE_FAST  ; 221
    dq opn_CALL_LIST_APPEND_POP       ; 222
    dq opn_COMPARE_OP_INT_JUMP_NE     ; 223
    dq opn_COMPARE_OP_INT_JUMP_E      ; 224
    dq opn_COMPARE_OP_INT_JUMP_BE     ; 225
    dq opn_COMPARE_OP_INT_JUMP_B      ; 226
    dq opn_COMPARE_OP_FLOAT_GT_JF     ; 227
    dq opn_COMPARE_OP_FLOAT_GE_JF     ; 228
    dq opn_COMPARE_OP_FLOAT_LT_JT     ; 229
    dq opn_COMPARE_OP_FLOAT_LE_JT     ; 230
    dq opn_COMPARE_OP_FLOAT_GT_JT     ; 231
    dq opn_COMPARE_OP_FLOAT_GE_JT     ; 232
    dq opn_COMPARE_OP_FLOAT_NE_JT     ; 233
    dq opn_COMPARE_OP_FLOAT_EQ_JT     ; 234
    dq opn_COMPARE_OP_STR_EQ          ; 235
    dq opn_COMPARE_OP_STR_NE_JT       ; 236
    dq opn_COMPARE_OP_STR_EQ_JT       ; 237
    dq opn_unknown                    ; 238
    dq opn_unknown                    ; 239
    dq opn_unknown                    ; 240
    dq opn_unknown                    ; 241
    dq opn_unknown                    ; 242
    dq opn_unknown                    ; 243
    dq opn_unknown                    ; 244
    dq opn_unknown                    ; 245
    dq opn_unknown                    ; 246
    dq opn_unknown                    ; 247
    dq opn_unknown                    ; 248
    dq opn_unknown                    ; 249
    dq opn_unknown                    ; 250
    dq opn_unknown                    ; 251
    dq opn_unknown                    ; 252
    dq opn_unknown                    ; 253
    dq opn_unknown                    ; 254
    dq opn_unknown                    ; 255

