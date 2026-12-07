; opcodes/flow.asm - Control flow, f-strings, and generators
;
; RETURN_*, the conditional and unconditional jumps, FORMAT_VALUE and
; BUILD_STRING, cell creation, and the generator/coroutine send protocol.
;
; Register convention (callee-saved, preserved across handlers):
;   rbx = bytecode instruction pointer (current position in co_code[])
;   r12 = current frame pointer (PyFrame*)
;   r13 = value stack top pointer (Value[], one 64-bit word per slot)
;   r14 = free callee-saved scratch for handlers
;   r15 = current ThreadState* (pinned across eval loop)
;
; co_names is accessed via the LOAD_CO_NAMES macro (reads via r15).
; ecx = opcode argument on entry (set by eval_dispatch)
; rbx has already been advanced past the 2-byte instruction word.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
section .text.hot

section .text.hot

extern get_iterator_opt
extern eval_return
extern obj_is_true
extern bool_true
extern bool_false
extern cell_new
extern gen_new
extern coro_new
extern async_gen_new
extern raise_exception
extern exc_TypeError_type
extern eval_exception_unwind
extern obj_decref
extern opcode_table

;; Stack layout constants for binary_op / compare_op generic paths.
;; After 4 pushes: right, right_tag, left, left_tag
;; Offsets relative to rsp immediately after the 4 pushes.

;; Stack layout constants for op_format_value (DEF_FUNC).
FV_ARG     equ 8
FV_HASSPEC equ 16
FV_SPEC    equ 24
FV_VALUE   equ 32
FV_FRAME   equ 40           ; + 0 pushes = 40 (8 mod 16: handler entered aligned)

;; Stack layout constants for op_build_string (DEF_FUNC, 16 bytes).
BS_COUNT   equ 8
BS_ACCUM   equ 16
BS_BASE    equ 24           ; where the fragments start on the value stack
BS_BYTES   equ 32           ; their total length in bytes
BS_CP      equ 40           ; and in code points
BS_IDX     equ 48           ; the release loop's index, across DECREF_V
BS_FRAME   equ 56           ; + 2 pushes = 64, 16-byte aligned

;; Stack layout constants for op_send (DEF_FUNC).
SND_ARG    equ 8
SND_SENT   equ 16
SND_RECV   equ 24
SND_RESULT equ 32
SND_EXC    equ 40    ; what was pending before the send, to tell a raise apart
SND_METH   equ 48    ; bound .send method for duck-typed generators
SND_FRAME  equ 72    ; + 0 pushes = 72 (8 mod 16: handler entered aligned)

;; Stack layout constants for op_match_keys (DEF_FUNC, 32 bytes).

; --- moved to a sibling file by the split ---

section .text.hot

;; ============================================================================
;; op_return_value(stack: val ->) -> eval_return (rax = val)
;; Return TOS from current frame.
;;
;; Phase 4 (simple case): module-level code, no previous frame.
;; Pop return value and jump to eval_return.
;; ============================================================================
DEF_FUNC_BARE op_return_value
    PUBLISH_FRAME
    VPOP rax                     ; rax = the return Value
    mov qword [r12 + PyFrame.instr_ptr], 0  ; mark frame as "returned" (not yielded)
    jmp eval_return
END_FUNC op_return_value

;; ============================================================================
;; op_return_const(ecx = const_idx) -> eval_return (rax = co_consts[arg])
;; Return co_consts[arg] without popping the stack.
;;
;; Load constant, INCREF, and jump to eval_return.
;; ============================================================================
DEF_FUNC_BARE op_return_const
    ; ecx = arg (index into co_consts)
    PUBLISH_FRAME
    mov rax, [r15 + ThreadState.eval_co_consts]
    mov rax, [rax + rcx * 8]
    INCREF_V_VM rax, rdx
    mov qword [r12 + PyFrame.instr_ptr], 0  ; mark frame as "returned" (not yielded)
    jmp eval_return
END_FUNC op_return_const

;; ============================================================================
;; op_pop_jump_if_false(ecx = delta, stack: cond ->) -> DISPATCH
;; Pop TOS, jump forward by delta words if falsy.
;;
;; Python 3.12: arg is the absolute target offset in instruction words
;; (2-byte units from start of co_code).
;; ============================================================================
DEF_FUNC_BARE op_pop_jump_if_false
    mov rdi, [r13 - 8]          ; peek TOS so disp_sp stays at entry depth if slow path runs
    cmp rdi, bool_false             ; an address is a 32-bit immediate here
    je .pjif_bool_jump
    cmp rdi, bool_true
    je .pjif_bool_stay

    PUBLISH_FRAME
    sub r13, 8
    ; Anything else.  obj_is_true takes a Value directly (already in rdi).
    push rcx                    ; the jump target
    push rdi                    ; the value, for the release below
    call obj_is_true
    ERR_M1_JUMP                 ; __bool__ or __len__ raised
    mov rdi, [rsp]              ; the value
    mov [rsp], rax              ; park the answer where it was
    DECREF_V_VM rdi, rsi
    pop rax                     ; the answer
    pop rcx                     ; the jump target
    test eax, eax
    jz .pjif_jump               ; falsy: take the branch
    DISPATCH

.pjif_bool_stay:
    sub r13, 8
    DISPATCH
.pjif_bool_jump:
    sub r13, 8
.pjif_jump:
    lea rbx, [rbx + rcx*2]
    DISPATCH
END_FUNC op_pop_jump_if_false

;; ============================================================================
;; op_pop_jump_if_true(ecx = delta, stack: cond ->) -> DISPATCH
;; Pop TOS, jump forward by delta words if truthy.
;; ============================================================================
DEF_FUNC_BARE op_pop_jump_if_true
    mov rdi, [r13 - 8]          ; peek TOS so disp_sp stays at entry depth if slow path runs
    cmp rdi, bool_true             ; an address is a 32-bit immediate here
    je .pjit_bool_jump
    cmp rdi, bool_false
    je .pjit_bool_stay

    PUBLISH_FRAME
    sub r13, 8
    push rcx                    ; the jump target
    push rdi                    ; the value, for the release below
    call obj_is_true
    ERR_M1_JUMP                 ; __bool__ or __len__ raised
    mov rdi, [rsp]              ; the value
    mov [rsp], rax              ; park the answer where it was
    DECREF_V_VM rdi, rsi
    pop rax                     ; the answer
    pop rcx                     ; the jump target
    test eax, eax
    jnz .pjit_jump              ; truthy: take the branch
    DISPATCH

.pjit_bool_stay:
    sub r13, 8
    DISPATCH
.pjit_bool_jump:
    sub r13, 8
.pjit_jump:
    lea rbx, [rbx + rcx*2]
    DISPATCH
END_FUNC op_pop_jump_if_true

;; ============================================================================
;; op_pop_jump_if_none(ecx = delta, stack: val ->) -> DISPATCH
;; Pop TOS, jump forward by delta words if None.
;; ============================================================================
DEF_FUNC_BARE op_pop_jump_if_none
    VPOP rax                    ; rax = Value

    ; Check for None
    LOAD_NONE rdx
    cmp rax, rdx
    jne .not_none

.is_none:
    ; IS None: save jump offset, DECREF, jump
    push rcx                   ; save jump offset
    push rcx                   ; keep rsp 16-byte aligned
    DECREF_V_LEAF rax, rsi
    pop rcx
    pop rcx                    ; restore jump offset
    lea rbx, [rbx + rcx*2]
    DISPATCH

.not_none:
    ; NOT None: just DECREF and continue
    DECREF_V_LEAF rax, rsi
    DISPATCH
END_FUNC op_pop_jump_if_none

;; ============================================================================
;; op_pop_jump_if_not_none(ecx = delta, stack: val ->) -> DISPATCH
;; Pop TOS, jump forward by delta words if NOT None.
;; ============================================================================
DEF_FUNC_BARE op_pop_jump_if_not_none
    VPOP rax                    ; rax = Value

    ; Check for None
    LOAD_NONE rdx
    cmp rax, rdx
    je .is_none

    ; NOT None: save jump offset, DECREF, jump
    push rcx                   ; save jump offset
    push rcx                   ; keep rsp 16-byte aligned
    DECREF_V_LEAF rax, rsi
    pop rcx
    pop rcx                    ; restore jump offset
    lea rbx, [rbx + rcx*2]
    DISPATCH

.is_none:
    ; IS None: just DECREF and continue
    DECREF_V_LEAF rax, rsi
    DISPATCH
END_FUNC op_pop_jump_if_not_none

;; ============================================================================
;; op_jump_forward(ecx = delta) -> DISPATCH
;; Unconditional forward jump.
;;
;; arg = number of instruction words to skip
;; Each instruction word is 2 bytes, so advance rbx by arg*2 bytes.
;; ============================================================================
DEF_FUNC_BARE op_jump_forward
    ; ecx = arg (instruction words to skip)
    lea rbx, [rbx + rcx*2]
    DISPATCH
END_FUNC op_jump_forward

;; ============================================================================
;; op_jump_backward(ecx = delta) -> DISPATCH
;; Unconditional backward jump with eval signal check.
;;
;; arg = number of instruction words to go back
;; Subtract arg*2 bytes from rbx.
;; ============================================================================
DEF_FUNC_BARE op_jump_backward
    ; ecx = arg (instruction words to go back)
    shl ecx, 1                 ; ecx = arg * 2 (zero-extends to rcx)
    sub rbx, rcx
    ; The top of every loop is one of the two places a signal is delivered;
    ; the other is the return of a call.  The IP is already advanced past this
    ; instruction and the unwinder reads it from PyFrame.disp_ip, so a handler
    ; that raises reports the line the loop was on.
    CHECK_EVAL_SIGNALS
    DISPATCH
END_FUNC op_jump_backward

;; ============================================================================
;; op_format_value(ecx = flags, stack: val [, spec] -> str) -> DISPATCH
;; Format a value for f-strings.
;;
;; arg & 0x03: conversion (0=none, 1=!s, 2=!r, 3=!a)
;; arg & 0x04: format spec present on stack below value
;; Pops value (and optional fmt_spec), pushes formatted string.
;; ============================================================================
DEF_FUNC op_format_value, FV_FRAME
    PUBLISH_FRAME

    mov [rbp - FV_ARG], rcx    ; save arg
    mov rax, rcx
    and eax, 4
    mov [rbp - FV_HASSPEC], rax ; has_fmt_spec
    mov qword [rbp - FV_SPEC], 0 ; fmt_spec Value (0 if absent)

    ; If format spec present, pop it first
    ; Stack order: TOS = fmt_spec, TOS1 = value
    test qword [rbp - FV_HASSPEC], 4
    jz .fv_no_spec
    VPOP rax                   ; fmt_spec Value
    mov [rbp - FV_SPEC], rax   ; save fmt_spec
.fv_no_spec:

    VPOP rdi                   ; value Value
    mov [rbp - FV_VALUE], rdi  ; save value

    ; !s / !r / !a apply *before* the format spec when one is present (the
    ; no-spec path below handles its own conversion).
    mov eax, [rbp - FV_ARG]
    and eax, 3
    jz .fv_converted
    test qword [rbp - FV_HASSPEC], 4
    jz .fv_converted            ; the no-spec path below already converts
    mov rdi, [rbp - FV_VALUE]
    cmp eax, 1
    je .fv_conv_str
    extern obj_repr
    call obj_repr               ; err: 0 checked below (!r and !a: repr, which is ASCII already)
    jmp .fv_conv_done
.fv_conv_str:
    extern obj_str
    call obj_str                ; err: 0 checked below
.fv_conv_done:
    test rax, rax
    jz .fv_have_result          ; !s/!r/!a raised: 0 is the failure Value
    push rax
    push rax
    mov rdi, [rbp - FV_VALUE]
    DECREF_V_VM rdi, rsi
    pop rax
    pop rax
    mov [rbp - FV_VALUE], rax
    ; the converted string formats as a string from here on
    mov qword [rbp - FV_ARG], 4
.fv_converted:

    ; If format spec present AND value is float, use float_format_spec
    test qword [rbp - FV_HASSPEC], 4
    jz .fv_no_format_spec

    ; A class defining __format__ formats itself.  Only float had a spec path
    ; here, so f"{obj:>5}" ignored both the spec and the method.
    mov rdi, [rbp - FV_VALUE]
    V_TEST_PTR rdi, rax
    ja .fv_spec_not_ptr
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .fv_spec_not_ptr
    mov rsi, [rbp - FV_SPEC]
    V_TEST_PTR rsi, rax
    ja .fv_type_error
    lea rdx, [rel fv_format_name]
    extern dunder_call_2
    call dunder_call_2          ; err: 0, absent or raised, goes to .fv_spec_dunder_none
    test rax, rax
    jz .fv_spec_dunder_none
    ; It has to BE a str: an int answered here reached the f-string machinery,
    ; which read a string out of it.
    push rax
    push rax
    mov rdi, rax
    extern format_require_str
    call format_require_str
    ERR_M1_JUMP
    pop rax
    pop rax
    jmp .fv_have_result         ; __format__ produced the string
.fv_spec_dunder_none:
    ; NULL is either "no __format__" or "__format__ raised"; falling through
    ; in the second case replaced the exception with a formatting result.
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .fv_have_result         ; it raised; rax is already 0
    mov rdi, [rbp - FV_VALUE]   ; no __format__: fall through as before

.fv_spec_not_ptr:
    ; Everything else goes through the full spec grammar.  Only float had a
    ; path here, and it understood just a precision and a type letter, so
    ; f"{255:08b}" was "255" and f"{5:>5}" was "5".
    mov rsi, [rbp - FV_SPEC]
    V_TEST_PTR rsi, rax
    ja .fv_type_error
    mov rdi, [rbp - FV_VALUE]
    extern format_apply_spec
    call format_apply_spec      ; err: .fv_conv_failed, tested at .fv_push
    jmp .fv_have_result

.fv_conv_failed:
    PUBLISH_SP_VM
    leave
    jmp eval_exception_unwind

.fv_type_error:
    RAISE exc_TypeError_type, "format spec must be str"

.fv_no_format_spec:
    ; Apply conversion based on arg & 3
    mov rdi, [rbp - FV_VALUE]  ; reload value Value
    mov eax, [rbp - FV_ARG]
    and eax, 3
    cmp eax, 2
    jge .fv_repr               ; !r and !a both go through repr
    test eax, eax
    jnz .fv_use_str            ; !s asks for str() explicitly

    ; No conversion and no spec: f"{obj}" still goes through __format__ with
    ; an empty spec in CPython, not through str().
    V_TEST_PTR rdi, rax
    ja .fv_use_str
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .fv_use_str
    extern str_from_cstr_heap
    ; Two pushes at each call, not one: this frame leaves rsp aligned, so a
    ; lone save puts the callee 8 out.
    push rdi
    push rdi
    CSTRING rdi, ""
    call str_from_cstr_heap
    mov rsi, rax               ; the empty spec
    pop rdi
    pop rdi
    push rsi
    push rsi
    lea rdx, [rel fv_format_name]
    call dunder_call_2          ; err: 0, absent or raised, goes to .fv_bare_dunder_none
    pop rdi
    pop rdi                    ; the empty spec, ours to release
    push rax
    push rax
    call obj_decref
    pop rax
    pop rax
    test rax, rax
    jz .fv_bare_dunder_none
    push rax
    push rax
    mov rdi, rax
    call format_require_str
    ERR_M1_JUMP
    pop rax
    pop rax
    jmp .fv_have_result
.fv_bare_dunder_none:
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .fv_have_result         ; it raised; rax is already 0
    ; No __format__: fall through to str() as before.
    mov rdi, [rbp - FV_VALUE]

.fv_use_str:
    ; Default: str() — conversion 0 (none) and 1 (!s) both use str()
    call obj_str                ; err: 0 checked at shared join label
    jmp .fv_have_result

.fv_repr:
    call obj_repr               ; err: 0 returned after cleanup

.fv_have_result:
    push rax                   ; save result Value (PyStrObject* or 0)
    sub rsp, 8                 ; keep 16-byte alignment across DECREF_V

    ; DECREF original value
    mov rdi, [rbp - FV_VALUE]
    DECREF_V_VM rdi, rsi

    ; DECREF fmt_spec if present
    mov rdi, [rbp - FV_SPEC]
    XDECREF_V_VM rdi, rsi

.fv_push:
    add rsp, 8
    pop rax                    ; result PyStrObject* (or 0)
    ; A NULL result means the conversion raised, and every arm now arrives
    ; here rather than leaving early, so the value and the spec are released
    ; exactly once either way.
    test rax, rax
    jz .fv_conv_failed
    VPUSH rax
    leave
    DISPATCH
END_FUNC op_format_value

;; ============================================================================
;; op_build_string(ecx = fragment count) -> nothing; pushes the joined str
;;
;; Single-pass join (matching CPython): one pass sums total byte and code-point
;; lengths (ob_size and ob_length) so the result needs only one allocation and
;; one memcpy per fragment rather than quadratic pairwise concatenation.
;; Both PyStrObject lengths are summed -- ob_size in bytes and
;; ob_length in code points -- because concatenating whole strings
;; concatenates their code points too, which is what str_concat relied on and
;; what str_set_length would otherwise have to recount.
;; ============================================================================
DEF_FUNC op_build_string, BS_FRAME
    PUBLISH_FRAME
    push rbx
    push r12

    mov [rbp - BS_COUNT], rcx  ; count

    test ecx, ecx
    jz .bs_zero
    cmp ecx, 1
    je .bs_one

    ; Pop every fragment at once; r13 is then the base of the run.
    mov rdi, rcx
    shl rdi, 3                 ; count * 8 bytes/slot
    sub r13, rdi
    mov [rbp - BS_BASE], r13

    ; --- pass one: total the two lengths, and check the types -------------
    xor r11, r11               ; bytes
    xor r10, r10               ; code points
    xor rcx, rcx
.bs_measure:
    cmp rcx, [rbp - BS_COUNT]
    jge .bs_measured
    mov rax, [r13 + rcx*8]
    V_TEST_PTR rax, r9
    ja .bs_type_error
    mov r9, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE r9, rbx, .bs_type_error
    add r11, [rax + PyStrObject.ob_size]
    add r10, [rax + PyStrObject.ob_length]
    inc rcx
    jmp .bs_measure
.bs_measured:
    mov [rbp - BS_BYTES], r11
    mov [rbp - BS_CP], r10

    ; --- one allocation ----------------------------------------------------
    ; The +8 is the NUL padding every str carries, so ap_strcmp may read the
    ; terminator eight bytes at a time.
    lea rdi, [r11 + PyStrObject.data + 8]
    extern ap_malloc
    call ap_malloc
    mov rbx, rax               ; rbx = the answer, across the copies below

    INIT_OBJ_RC rbx
    extern str_type
    lea rcx, [rel str_type]
    mov [rbx + PyObject.ob_type], rcx
    mov rax, [rbp - BS_BYTES]
    mov [rbx + PyStrObject.ob_size], rax
    mov rax, [rbp - BS_CP]
    mov [rbx + PyStrObject.ob_length], rax
    mov qword [rbx + PyStrObject.ob_hash], -1
    mov qword [rbx + PyStrObject.ob_cp_index], 0

    ; --- pass two: one memcpy per fragment ---------------------------------
    xor r12, r12               ; the write offset
    xor rcx, rcx
.bs_copy:
    cmp rcx, [rbp - BS_COUNT]
    jge .bs_copied
    mov r9, [rbp - BS_BASE]
    mov rax, [r9 + rcx*8]
    mov rdx, [rax + PyStrObject.ob_size]
    test rdx, rdx
    jz .bs_copy_next           ; ap_memcpy of nothing, skipped
    push rcx
    push rdx
    lea rdi, [rbx + PyStrObject.data + r12]
    lea rsi, [rax + PyStrObject.data]
    extern ap_memcpy
    call ap_memcpy
    pop rdx
    pop rcx
    add r12, rdx
.bs_copy_next:
    inc rcx
    jmp .bs_copy
.bs_copied:
    ; The eight-byte NUL pad ap_strcmp reads through.
    mov rax, [rbp - BS_BYTES]
    mov qword [rbx + PyStrObject.data + rax], 0

    ; --- release the fragments --------------------------------------------
    mov qword [rbp - BS_IDX], 0
.bs_decref_loop:
    mov rcx, [rbp - BS_IDX]
    cmp rcx, [rbp - BS_COUNT]
    jge .bs_push
    mov r9, [rbp - BS_BASE]
    mov rdi, [r9 + rcx*8]
    inc rcx
    mov [rbp - BS_IDX], rcx
    DECREF_V_VM rdi, rsi
    jmp .bs_decref_loop

.bs_push:
    mov rax, rbx
    VPUSH_PTR rax
    pop r12
    pop rbx
    leave
    DISPATCH

.bs_type_error:
    pop r12
    pop rbx
    RAISE exc_TypeError_type, "build_string expects str"

.bs_zero:
    ; Empty f-string: push empty string
    extern str_from_cstr
    CSTRING rdi, ""
    call str_from_cstr
    VPUSH_PTR rax
    pop r12
    pop rbx
    leave
    DISPATCH

.bs_one:
    ; Shortcut: 1 fragment, just leave it on stack
    pop r12
    pop rbx
    leave
    DISPATCH
END_FUNC op_build_string

;; ============================================================================
;; Data section - binary op offset lookup table
;; ============================================================================

;; ============================================================================
;; op_make_cell(ecx = slot) -> DISPATCH
;; Wrap localsplus[arg] in a cell object.
;;
;; If localsplus[arg] is not already a cell, create one and wrap the value.
;; If localsplus[arg] is NULL, create an empty cell.
;; ============================================================================
DEF_FUNC_BARE op_make_cell
    PUBLISH_FRAME
    lea rdx, [rcx*8]              ; slot * 8

    ; Current Value in the slot
    mov rdi, [r12 + PyFrame.localsplus + rdx]

    push rdx                ; slot offset
    push rdi                ; old Value, for the DECREF below

    call cell_new              ; takes the contents Value in rdi
    ; rax = new cell

    pop rdi                 ; old Value
    pop rdx                 ; slot offset

    ; Release the slot's reference; cell_new took its own
    push rax
    push rdx
    DECREF_V_VM rdi, rsi
    pop rdx
    pop rax

    ; A cell pointer is its own Value
    mov [r12 + PyFrame.localsplus + rdx], rax
    DISPATCH
END_FUNC op_make_cell

;; ============================================================================
;; op_copy_free_vars(ecx = count) -> DISPATCH
;; Copy closure cells into frame's freevar slots.
;;
;; arg = count of free vars to copy.
;; Source: current function's func_closure tuple.
;; Destination: localsplus[co_nlocals + ncellvars + i] for i in 0..arg-1
;;
;; In Python 3.12, the function being executed is NOT on the stack.
;; We find it via the calling frame's CALL setup. However, the bytecode
;; compiler ensures COPY_FREE_VARS is the first opcode, and the function
;; object is passed to eval_frame. We need to get it from the frame.
;;
;; Actually, in Python 3.12: the closure tuple is stored in the function
;; object. The function that owns the current frame can be found by
;; looking at the frame's localsplus from the caller. But simpler:
;; we stash the function object in the frame during func_call.
;; ============================================================================
DEF_FUNC_BARE op_copy_free_vars
    ; ecx = number of free vars to copy
    test ecx, ecx
    jz .cfv_done

    ; Get the function object from frame's func_obj slot
    mov rax, [r12 + PyFrame.func_obj]
    test rax, rax
    jz .cfv_done

    ; Get closure tuple from function
    mov rax, [rax + PyFuncObject.func_closure]
    test rax, rax
    jz .cfv_done

    ; rax = closure tuple, ecx = count
    ; Destination: localsplus starts at nlocalsplus - ecx (freevar slots at end)
    ; Actually: Python 3.12 puts freevars after cellvars in localsplus
    ; COPY_FREE_VARS arg tells us the count. The slots are at the END
    ; of localsplus: index [nlocalsplus - arg ... nlocalsplus - 1]
    mov edx, [r12 + PyFrame.nlocalsplus]
    sub edx, ecx                   ; edx = first freevar index

    ; Copy cells from closure tuple to freevar slots
    mov rdi, [rax + PyTupleObject.ob_item]       ; payloads
    xor r8d, r8d                   ; loop counter
.cfv_loop:
    cmp r8d, ecx
    jge .cfv_done

    ; Get cell Value from closure tuple item[i]
    mov r9, [rdi + r8*8]
    INCREF_V_VM r9, r11

    ; Compute destination index: edx + r8d
    mov r10d, edx
    add r10d, r8d
    mov [r12 + PyFrame.localsplus + r10*8], r9
.cfv_next:
    inc r8d
    jmp .cfv_loop

.cfv_done:
    DISPATCH
END_FUNC op_copy_free_vars

;; ============================================================================
;; op_return_generator() -> eval_return (rax = gen/coro/async_gen)
;; Create generator from current frame.
;;
;; RETURN_GENERATOR (75): First instruction in a generator function.
;; Creates a PyGenObject holding the current frame, returns it from eval_frame.
;; The frame is NOT freed by func_call (instr_ptr != 0 signals this).
;; ============================================================================
DEF_FUNC_BARE op_return_generator
    PUBLISH_FRAME
    ; Save current execution state in frame for later resumption
    mov [r12 + PyFrame.instr_ptr], rbx
    mov [r12 + PyFrame.stack_ptr], r13
    ; Save caller frame for coro_new's origin capture before dropping the
    ; caller link: this frame is about to leave the call stack and outlive the
    ; call that built it, so a generator that is never started answers None.
    mov rsi, [r12 + PyFrame.prev_frame]
    mov qword [r12 + PyFrame.prev_frame], 0

    ; Check co_flags to decide which object type to create
    mov rax, [r12 + PyFrame.code]
    mov eax, [rax + PyCodeObject.co_flags]

    ; Create the appropriate object: gen_new/coro_new/async_gen_new(frame)
    mov rdi, r12
    test eax, CO_COROUTINE
    jnz .ret_gen_coro
    test eax, CO_ASYNC_GENERATOR
    jnz .ret_gen_async

    ; Plain generator
    call gen_new
    jmp .ret_gen_done

.ret_gen_coro:
    call coro_new
    jmp .ret_gen_done

.ret_gen_async:
    call async_gen_new

.ret_gen_done:
    ; rax = new gen/coro/async_gen object — a pointer is its own Value

    ; Return from eval_frame without firing 'return' (generator creation fires
    ; neither 'call' nor 'return').
    ; frame->instr_ptr is non-zero, so func_call will skip frame_free
    dec qword [r15 + ThreadState.recursion_depth]
    extern eval_return_body
    jmp eval_return_body
END_FUNC op_return_generator

;; ============================================================================
;; op_yield_value(stack: val ->) -> eval_return (rax = val)
;; Yield a value from generator.
;;
;; YIELD_VALUE (150): Pop TOS (value to yield), save frame state,
;; return value from eval_frame. The generator is suspended.
;; ============================================================================
DEF_FUNC_BARE op_yield_value
    PUBLISH_FRAME
    ; Pop the Value to yield
    VPOP rax

    ; Save frame state for resumption
    mov [r12 + PyFrame.instr_ptr], rbx
    mov [r12 + PyFrame.stack_ptr], r13
    ; A suspended generator is off the call stack and has no caller until
    ; eval_frame links one on resume.  Clear prev_frame so it cannot dangle
    ; once the resuming frame is recycled by the frame pool (which would break
    ; f_back inspection and frameobj_detach).
    mov qword [r12 + PyFrame.prev_frame], 0

    ; If a frame object view was materialized while this generator/coroutine
    ; was running, clear its cached f_back too so suspending does not pin the
    ; caller's frame chain in memory or report a stale f_back while suspended.
    mov rcx, [r12 + PyFrame.frame_obj]
    test rcx, rcx
    jz .yield_no_fo
    mov rdi, [rcx + PyFrameObject.f_back]
    test rdi, rdi
    jz .yield_no_fo
    mov qword [rcx + PyFrameObject.f_back], 0
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
.yield_no_fo:

    ; Return yielded value from eval_frame
    jmp eval_return
END_FUNC op_yield_value

;; ============================================================================
;; op_end_send(stack: receiver, val -> val) -> DISPATCH
;; End of send operation.
;;
;; END_SEND (5): Pop TOS1 (receiver/generator), keep TOS (value).
;; ============================================================================
DEF_FUNC_BARE op_end_send
    ; TOS = value, TOS1 = receiver
    VPOP rax                   ; value Value
    VPOP rdi                   ; receiver Value
    push rax
    push rax                   ; keep rsp 16-byte aligned
    DECREF_V_LEAF rdi, rsi          ; DECREF receiver
    pop rax
    pop rax
    VPUSH rax                  ; push value back
    DISPATCH
END_FUNC op_end_send

;; ============================================================================
;; op_send(ecx = delta, stack: recv, val -> recv, res) -> DISPATCH
;; Send value to generator/coroutine.
;;
;; SEND (123): TOS = value_to_send, TOS1 = receiver (generator)
;; arg = jump offset (relative, used if generator exhausted)
;; Calls gen_send(receiver, value). If yielded: push result.
;; If exhausted (StopIteration): jump forward by arg.
;; Followed by 1 CACHE entry (2 bytes).
;; ============================================================================
extern gen_send
extern gen_type
extern coro_type
extern async_gen_type

DEF_FUNC op_send, SND_FRAME
    PUBLISH_FRAME
    ; ecx = arg (jump offset in instructions for StopIteration)
    ; Stack: ... | receiver | sent_value |
    mov [rbp - SND_ARG], rcx   ; save arg

    VPOP rsi                   ; sent_value Value
    mov [rbp - SND_SENT], rsi  ; save sent_value
    VPEEK rdi                  ; rdi = receiver (TOS1, stay on stack)
    mov [rbp - SND_RECV], rdi  ; save receiver

    ; Receiver must be a heap object
    V_TEST_PTR rdi, rax
    ja .send_error

    ; Check if sent value is None — use iternext, otherwise send
    mov rsi, [rbp - SND_SENT]
    LOAD_NONE rcx
    cmp rsi, rcx
    jne .send_non_none
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel coro_type]
    cmp rax, rcx
    je .send_use_iternext
    cmp qword [rax + PyTypeObject.tp_iternext], 0
    je .send_error
    jmp .send_use_iternext

.send_non_none:
    ; Dispatch native gen/coro/async_gen/coro_wrapper directly; otherwise call
    ; receiver.send(sent_value) (for duck-typed generators like _GeneratorWrapper).
    mov rdi, [rbp - SND_RECV]
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel gen_type]
    cmp rax, rcx
    je .send_gen_send
    lea rcx, [rel coro_type]
    cmp rax, rcx
    je .send_gen_send
    lea rcx, [rel async_gen_type]
    cmp rax, rcx
    je .send_gen_send
    extern coro_wrapper_type
    lea rcx, [rel coro_wrapper_type]
    cmp rax, rcx
    je .send_coro_wrapper

.send_duck_send:
    CSTRING rdi, "send"
    call str_from_cstr_heap
    mov [rbp - SND_METH], rax
    mov rdi, [rbp - SND_RECV]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 handled at .send_duck_no_attr
    test rax, rax
    jz .send_duck_no_attr
    mov rdi, [rbp - SND_METH]
    mov [rbp - SND_METH], rax
    call obj_decref
    mov rdi, [rbp - SND_METH]
    lea rsi, [rbp - SND_SENT]
    mov edx, 1
    extern obj_call_n
    call obj_call_n             ; err: 0 handled at .send_duck_check_exc after decrefs
    mov [rbp - SND_RESULT], rax
    mov rdi, [rbp - SND_METH]
    DECREF_V_VM rdi, rsi
    mov rdi, [rbp - SND_SENT]
    DECREF_V_VM rdi, rsi
    mov rax, [rbp - SND_RESULT]
    test rax, rax
    jz .send_duck_check_exc
    VPUSH rax
    add rbx, 2
    leave
    DISPATCH
.send_duck_no_attr:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .send_duck_drop_attr
    mov rdi, [rbp - SND_RECV]
    mov rsi, [rbp - SND_METH]
    xor edx, edx
    extern set_attribute_error
    call set_attribute_error
.send_duck_drop_attr:
    mov rdi, [rbp - SND_METH]
    call obj_decref
    mov rdi, [rbp - SND_SENT]
    DECREF_V_VM rdi, rsi
    jmp .send_propagate
.send_duck_check_exc:
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .send_no_retval
    mov rdi, [rax + PyObject.ob_type]
    extern exc_StopIteration_type
    lea rsi, [rel exc_StopIteration_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .send_propagate
    ; StopIteration: clear pending exception, read exc.value (falls back to None).
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - SND_METH], rax
    mov qword [gs:ThreadState.current_exception], 0
    CSTRING rdi, "value"
    extern str_intern_cstr
    call str_intern_cstr
    mov [rbp - SND_RESULT], rax
    mov rdi, [rbp - SND_METH]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below with current_exception
    push rax
    push rax                    ; keep 16-byte aligned
    mov rdi, [rbp - SND_RESULT]
    call obj_decref
    mov rdi, [rbp - SND_METH]
    call obj_decref
    pop rax
    pop rax
    test rax, rax
    jnz .send_duck_si_push
    cmp qword [gs:ThreadState.current_exception], 0
    jne .send_propagate
    LOAD_NONE rax
    INCREF_VM rax
.send_duck_si_push:
    VPUSH rax
    jmp .send_exhausted_jump

.send_coro_wrapper:
    ; Delegate send(val) to the wrapped coroutine and mirror gi_return_value on exhaustion.
    DUNDER_EXC_SAVE [rbp - SND_EXC]
    mov rdi, [rbp - SND_RECV]
    mov rdi, [rdi + PyCoroWrapperObject.cw_coro]
    mov rsi, [rbp - SND_SENT]
    call gen_send
    test rax, rax
    jnz .send_check_result
    mov rdi, [rbp - SND_RECV]
    mov rcx, [rdi + PyCoroWrapperObject.cw_coro]
    mov rax, [rcx + PyGenObject.gi_return_value]
    mov qword [rcx + PyGenObject.gi_return_value], 0
    mov rdx, [rdi + PyCoroWrapperObject.gi_return_value]
    mov [rdi + PyCoroWrapperObject.gi_return_value], rax
    XDECREF_V_VM rdx, r8
    xor eax, eax
    jmp .send_check_result

.send_gen_send:
    ; gen_send(receiver, value) -> Value or 0
    DUNDER_EXC_SAVE [rbp - SND_EXC]
    mov rdi, [rbp - SND_RECV]
    mov rsi, [rbp - SND_SENT]
    call gen_send
    jmp .send_check_result

.send_use_iternext:
    ; tp_iternext(receiver)
    DUNDER_EXC_SAVE [rbp - SND_EXC]
    mov rdi, [rbp - SND_RECV]
    mov rax, [rdi + PyObject.ob_type]
    ; If a delegated coroutine finished during gen_throw delegation, its frame
    ; is already cleared and its return value is in gi_return_value; go straight
    ; to .send_exhausted rather than triggering the reuse error.
    lea rcx, [rel coro_type]
    cmp rax, rcx
    jne .send_do_iternext
    cmp qword [rdi + PyGenObject.gi_frame], 0
    jne .send_coro_iternext
    xor eax, eax
    jmp .send_check_result
.send_coro_iternext:
    extern gen_iternext
    call gen_iternext
    jmp .send_check_result
.send_do_iternext:
    mov rax, [rax + PyTypeObject.tp_iternext]
    extern slot_tp_iternext
    lea rcx, [rel slot_tp_iternext]
    cmp rax, rcx
    je .send_slot_iternext
    call rax
    jmp .send_check_result

.send_slot_iternext:
    ; User-defined __next__ may raise StopIteration(val); calling
    ; slot_tp_iternext would swallow the StopIteration and discard .value.
    extern dunder_next
    extern dunder_call_1
    lea rsi, [rel dunder_next]
    call dunder_call_1          ; err: 0 checked below -> .send_duck_check_exc after decref
    mov [rbp - SND_RESULT], rax
    mov rdi, [rbp - SND_SENT]
    DECREF_V_VM rdi, rsi
    mov rax, [rbp - SND_RESULT]
    test rax, rax
    jz .send_duck_check_exc
    VPUSH rax
    add rbx, 2
    leave
    DISPATCH

.send_check_result:
    mov [rbp - SND_RESULT], rax ; save result Value (or 0)

    ; DECREF sent value
    mov rdi, [rbp - SND_SENT]
    DECREF_V_VM rdi, rsi

    mov rax, [rbp - SND_RESULT]
    test rax, rax
    jz .send_exhausted

    ; Yielded: push result on top (receiver stays below)
    ; Stack becomes: ... | receiver | yielded_value |
    VPUSH rax

    ; Skip 1 CACHE entry = 2 bytes
    add rbx, 2
    leave
    DISPATCH

.send_exhausted:
    ; A NULL is not always exhaustion.  A coroutine that RAISES also answers
    ; NULL, with its exception pending -- and this arm pushed the return value
    ; it never set and jumped past the loop, so the exception sat in the global
    ; until something else tripped over it.  Every error inside an awaited
    ; coroutine was lost that way: `await boom()` inside a try/except never
    ; reached the handler, and `async for` over a hand-written __anext__ spun
    ; for ever because the StopAsyncIteration that ends it never arrived.
    EXC_RAISED_SINCE [rbp - SND_EXC], rax, .send_propagate

    ; Legacy sys.settrace 'exception' event on implicit gen/coro/asend exhaustion
    extern eval_hook_mask
    test qword [rel eval_hook_mask], 2
    jz .send_no_trace_stop
    mov rax, [r12 + PyFrame.code]
    lea r10, [rax + PyCodeObject.co_code]
    mov rcx, [rbp - SND_ARG]
    lea rsi, [rbx + 2]
    lea rsi, [rsi + rcx*2]
    sub rsi, r10                ; end_send_off
    mov rdi, r12
    mov rdx, [rbp - SND_RECV]
    mov ecx, 1                  ; is_send = 1 (SEND)
    extern systrace_stop_iteration
    call systrace_stop_iteration ; err: -1 checked below -> .send_propagate
    test eax, eax
    js .send_propagate
.send_no_trace_stop:

    ; PEP 669 STOP_ITERATION on implicit generator/coro exhaustion in SEND
    test qword [rel eval_hook_mask], EVAL_HOOK_MONITOR
    jz .send_no_mon_stop
    mov rax, [r12 + PyFrame.code]
    lea r10, [rax + PyCodeObject.co_code]
    mov rcx, [rbp - SND_ARG]
    lea rsi, [rbx + 2]
    lea rsi, [rsi + rcx*2]
    sub rsi, r10                ; end_send_off
    mov rdi, r12
    mov rdx, [rbp - SND_RECV]
    extern mon_on_stop_iteration
    call mon_on_stop_iteration  ; err: -1 checked below -> .send_propagate
    test eax, eax
    js .send_propagate
.send_no_mon_stop:

    ; Receiver exhausted. Push return value (for yield-from protocol).
    ; Only types marked TYPE_FLAG_HAS_GI_RETVAL carry gi_return_value at +56;
    ; plain iterators (dict_iter, list_iter, custom objects) push None.
    mov rdi, [rbp - SND_RECV]
    V_TEST_PTR rdi, rax
    ja .send_no_retval
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, TYPE_FLAG_HAS_GI_RETVAL
    test [rax + PyTypeObject.tp_flags], rcx
    jz .send_no_retval
    mov rax, [rdi + PyGenObject.gi_return_value]
    test rax, rax
    jnz .send_have_retval
.send_no_retval:
    ; No return value — push None (immortal)
    VPUSH_NONE
    jmp .send_exhausted_jump
.send_have_retval:
    ; Take ownership of gi_return_value and clear it so subsequent calls on
    ; the exhausted generator do not observe a stale return value.
    mov qword [rdi + PyGenObject.gi_return_value], 0
    VPUSH rax
.send_exhausted_jump:
    ; Skip 1 CACHE entry = 2 bytes, then jump forward by arg * 2 bytes
    add rbx, 2
    mov rcx, [rbp - SND_ARG]
    lea rbx, [rbx + rcx*2]
    leave
    DISPATCH

.send_propagate:
    ; The receiver raised.  Its exception belongs to this frame's handlers --
    ; which is what makes END_ASYNC_FOR, and every `try` around an `await`,
    ; work at all.
    PUBLISH_SP_VM
    leave
    jmp eval_exception_unwind

.send_error:
    ; Unsupported receiver — just push None and continue
    mov rdi, [rbp - SND_SENT]
    DECREF_V_VM rdi, rsi
    VPUSH_NONE
    add rbx, 2
    leave
    DISPATCH
END_FUNC op_send

;; ============================================================================
;; op_get_yield_from_iter(stack: iterable -> iter) -> DISPATCH
;; Get iterator for yield-from.
;;
;; GET_YIELD_FROM_ITER (69): TOS should be an iterable.
;; If TOS is already a generator, leave it. Otherwise call iter().
;; ============================================================================
DEF_FUNC_BARE op_get_yield_from_iter
    PUBLISH_FRAME
    ; TOS = iterable
    VPEEK rdi                  ; rdi = TOS (don't pop)

    ; If it's already a generator or coroutine, done — must be a real object
    V_TEST_PTR rdi, rax
    ja .gyfi_call_iter
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel gen_type]
    cmp rax, rcx
    je .gyfi_done              ; already a generator, leave on stack
    lea rcx, [rel coro_type]
    cmp rax, rcx
    jne .gyfi_call_iter
    ; Coroutine objects may only be yielded-from inside a coroutine or
    ; @types.coroutine generator.
    mov rax, [r12 + PyFrame.code]
    mov eax, [rax + PyCodeObject.co_flags]
    test eax, CO_COROUTINE | CO_ITERABLE_COROUTINE
    jnz .gyfi_done
    RAISE exc_TypeError_type, "cannot 'yield from' a coroutine object in a non-coroutine generator"

.gyfi_call_iter:
    ; Not a generator — call tp_iter to get an iterator
    VPOP rdi                   ; pop iterable Value

    ; Must be a real pointer to dereference ob_type
    V_TEST_PTR rdi, r8
    ja .gyfi_error_nopush

    push rdi                   ; pad (keeps 16-byte alignment)
    push rdi                   ; save iterable

    ; get_iterator_opt, not a tp_iter read: an object with __getitem__ and no
    ; __iter__ is iterable, and `yield from` rejected it.
    call get_iterator_opt
    ERR_PENDING_JUMP
    test rax, rax
    jz .gyfi_error
    push rax                   ; save iterator
    sub rsp, 8                 ; keep 16-byte alignment

    ; DECREF original iterable
    mov rdi, [rsp + 16]        ; iterable Value
    DECREF_V_VM rdi, rsi

    add rsp, 8
    pop rax                    ; restore iterator
    add rsp, 16                ; discard saved iterable + pad
    VPUSH_PTR rax              ; push iterator as new TOS

.gyfi_done:
    DISPATCH

.gyfi_error:
    add rsp, 16                ; discard saved iterable + pad
.gyfi_error_nopush:
    RAISE exc_TypeError_type, "object is not iterable"
END_FUNC op_get_yield_from_iter

;; ============================================================================
;; op_jump_backward_no_interrupt(ecx = delta) -> DISPATCH
;; Jump backward (no interrupt check).
;;
;; JUMP_BACKWARD_NO_INTERRUPT (134): Same as JUMP_BACKWARD for us.
;; ============================================================================
DEF_FUNC_BARE op_jump_backward_no_interrupt
    shl ecx, 1                 ; arg * 2 = byte offset (zero-extends to rcx)
    sub rbx, rcx
    DISPATCH
END_FUNC op_jump_backward_no_interrupt

section .rodata
fv_format_name: db "__format__", 0
