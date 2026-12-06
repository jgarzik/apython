; macros.inc - Common NASM macros for apython
; System V AMD64 ABI conventions
;
; ==========================================================================
; REGISTER CONVENTION STANDARD
; ==========================================================================
;
; 1. EVAL LOOP REGISTERS (callee-saved, global interpreter state)
;    rbx  = bytecode instruction pointer (IP into co_code[])
;    r12  = current frame pointer (PyFrame*)
;    r13  = value stack top pointer (Value[], one 64-bit word per slot)
;    r14  = free (callee-saved scratch for handlers)
;    r15  = current ThreadState* (pinned across eval loop; enforced by lint.py)
;    ecx  = opcode arg on handler entry (set by eval_dispatch)
;
;    co_names / co_consts are read from ThreadState through r15 (LOAD_CO_NAMES
;    / [r15 + ThreadState.eval_co_consts]).  Handlers use *_VM refcount macros
;    to read ts_tid through r15; regular SysV functions keep the gs: forms.
;
; 2. OPCODE HANDLER RULE
;    Never hold live values in caller-saved registers (rax, rcx, rdx,
;    rsi, rdi, r8-r11) across any `call` instruction or DECREF/DECREF_REG
;    macro.  Two safe patterns for preserving values across calls:
;      a) Machine stack: push val before call, pop val after
;      b) Callee-saved reg or rbp-frame local [rbp-N]
;
; 3. DECREF SAFETY
;    DECREF_REG calls obj_decref_local_zero (which clobbers ALL caller-saved
;    regs) when ob_ref_local hits zero.  DECREF saves/restores rdi only.  Any
;    value in rax, rcx, rdx, rsi, r8-r11 is destroyed if the refcount reaches zero.
;
; 4. REGULAR FUNCTION CONVENTION (SysV ABI)
;    rdi = self/first arg.  Use callee-saved regs (rbx, r12-r15) or
;    machine stack to preserve values across calls.  Prefer tail calls
;    (jmp) over call+ret when no cleanup is needed after the call.
; ==========================================================================

%ifndef MACROS_INC
%define MACROS_INC

%include "threadstate.inc"
%include "helgrind.inc"
%include "sync.inc"
%include "value.inc"

; Standard global function with RBP frame
%macro DEF_FUNC 1
    global %1:function (%1 %+ .end - %1)
%1:
    push rbp
    mov rbp, rsp
%endmacro

; Global function with RBP frame + local space
%macro DEF_FUNC 2
    global %1:function (%1 %+ .end - %1)
%1:
    push rbp
    mov rbp, rsp
    sub rsp, %2
%endmacro

; Global function without prologue (opcode handlers, leaf, tail-call)
%macro DEF_FUNC_BARE 1
    global %1:function (%1 %+ .end - %1)
%1:
%endmacro

; File-local function with RBP frame (not exported)
%macro DEF_FUNC_LOCAL 1
%1:
    push rbp
    mov rbp, rsp
%endmacro

; File-local function with RBP frame + local space (not exported)
%macro DEF_FUNC_LOCAL 2
%1:
    push rbp
    mov rbp, rsp
    sub rsp, %2
%endmacro

; End any function — emits .end label for ELF size
%macro END_FUNC 1
%1 %+ .end:
%endmacro

; File initialization (GNU-stack + text section reset)
%macro ASM_INIT 0
    section .note.GNU-stack noalloc noexec nowrite progbits
    section .text
%endmacro

; Initialize biased RC + mutex fields on a newly allocated heap PyObject*.
; Sets ob_ref_local = 1, ob_ref_shared = 0, ob_tid = [gs:ts_tid], ob_mutex = 0.
; Preserves ALL registers (flags untouched; no caller-saved clobber).
%macro INIT_OBJ_RC 1            ; %1 = reg holding PyObject*
    mov qword [%1 + PyObject.ob_ref_local], 1   ; ob_ref_local=1, ob_ref_shared=0
%ifidni %1, rax
    push rcx
    mov ecx, [gs:ThreadState.ts_tid]            ; zero-extends -> ob_mutex=0
    mov [%1 + PyObject.ob_tid], rcx
    pop rcx
%else
    push rax
    mov eax, [gs:ThreadState.ts_tid]            ; zero-extends -> ob_mutex=0
    mov [%1 + PyObject.ob_tid], rax
    pop rax
%endif
%endmacro

; Scratch-aware variant of INIT_OBJ_RC: no push/pop on the allocation fast path.
%macro INIT_OBJ_RC_S 2          ; %1 = PyObject* reg, %2 = distinct 64-bit scratch
%ifidni %1, %2
    %error "INIT_OBJ_RC_S reg and scratch must differ"
%endif
    mov qword [%1 + PyObject.ob_ref_local], 1   ; ob_ref_local=1, ob_ref_shared=0
    mov _R32_%+%2, [gs:ThreadState.ts_tid]      ; zero-extends -> ob_mutex=0
    mov [%1 + PyObject.ob_tid], %2
%endmacro

; Biased reference counting (heap pointers only — callers must not pass SmallInts).
; INCREF_OBJ reg, scratch: owner-local plain inc, immortal (ob_tid==0) no-op,
; remote inline `lock add ob_ref_shared, REF_SHARED_ONE`.
%macro _INCREF_OBJ 4            ; %1 = PyObject* reg, %2 = scratch, %3 = ts_tid addr, %4 = ts_sharded_rc base
    mov _R32_%+%2, [%1 + PyObject.ob_tid]
    cmp _R32_%+%2, [%3]
    jne %%nonlocal
    inc dword [%1 + PyObject.ob_ref_local]
    jmp %%done
%%nonlocal:
    test _R32_%+%2, _R32_%+%2
    jz %%done
    cmp _R32_%+%2, REF_TID_SHARDED
    je %%sharded
    HG_DISABLE_CHECKING %1, 12
    lock add dword [%1 + PyObject.ob_ref_shared], REF_SHARED_ONE
    jmp %%done
%%sharded:
    mov _R32_%+%2, [%1 + PyObject.ob_ref_local]
    inc dword [%4 + %2*4]
%%done:
%endmacro

%macro INCREF_OBJ 2             ; %1 = PyObject* reg, %2 = scratch 64-bit reg
    _INCREF_OBJ %1, %2, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc
%endmacro

%macro INCREF_OBJ_VM 2          ; handler-only: uses pinned r15 (ThreadState*)
    _INCREF_OBJ %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc
%endmacro

%macro INCREF 1                 ; %1 = PyObject* reg (preserves all GPRs)
%ifidni %1, rax
    push rcx
    INCREF_OBJ %1, rcx
    pop rcx
%else
    push rax
    INCREF_OBJ %1, rax
    pop rax
%endif
%endmacro

%macro INCREF_VM 1              ; handler-only: preserves all GPRs, uses r15
%ifidni %1, rax
    push rcx
    INCREF_OBJ_VM %1, rcx
    pop rcx
%else
    push rax
    INCREF_OBJ_VM %1, rax
    pop rax
%endif
%endmacro

; Internal helper for DECREF / DECREF_REG / DECREF_VM / DECREF_REG_VM.
; %1 = PyObject* reg, %2 = 1 to preserve rdi across slow-path calls (0 otherwise),
; %3 = ts_tid memory address (`gs:ThreadState.ts_tid` or `r15 + ThreadState.ts_tid`).
; Preserves ALL GPRs on the owner non-zero and immortal fast paths, and keeps
; rsp 16-byte aligned across slow-path calls.
%macro _DECREF_PTR_FAST 4
%ifidni %1, rax
    push rcx
    mov ecx, [%1 + PyObject.ob_tid]
    cmp ecx, [%3]
    jne %%nonlocal
    pop rcx
    dec dword [%1 + PyObject.ob_ref_local]
    jnz %%skip
%if %2
    push rdi
    push rdi
%endif
    mov rdi, %1
    extern obj_decref_local_zero
    call obj_decref_local_zero
%if %2
    pop rdi
    pop rdi
%endif
    jmp %%skip
%%nonlocal:
    test ecx, ecx
    jz %%pop_skip
    cmp ecx, REF_TID_SHARDED
    je %%sharded
    pop rcx
    push rdi
    push rdi
    mov rdi, %1
    extern obj_decref_shared_p
    call obj_decref_shared_p
    pop rdi
    pop rdi
    jmp %%skip
%%sharded:
    mov ecx, [%1 + PyObject.ob_ref_local]
    dec dword [%4 + rcx*4]
%%pop_skip:
    pop rcx
%%skip:
%else
    push rax
    mov eax, [%1 + PyObject.ob_tid]
    cmp eax, [%3]
    jne %%nonlocal
    pop rax
    dec dword [%1 + PyObject.ob_ref_local]
    jnz %%skip
%if %2
    push rdi
    push rdi
%endif
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_local_zero
    call obj_decref_local_zero
%if %2
    pop rdi
    pop rdi
%endif
    jmp %%skip
%%nonlocal:
    test eax, eax
    jz %%pop_skip
    cmp eax, REF_TID_SHARDED
    je %%sharded
    pop rax
    push rdi
    push rdi
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_shared_p
    call obj_decref_shared_p
    pop rdi
    pop rdi
    jmp %%skip
%%sharded:
    mov eax, [%1 + PyObject.ob_ref_local]
    dec dword [%4 + rax*4]
%%pop_skip:
    pop rax
%%skip:
%endif
%endmacro

%macro DECREF 1                 ; %1 = PyObject* reg (preserves all GPRs on fast path; preserves rdi on slow path)
    _DECREF_PTR_FAST %1, 1, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc
%endmacro

; DECREF for a register operand.  Preserves all GPRs on fast path; clobbers rdi and caller-saved regs on zero.
%macro DECREF_REG 1
    _DECREF_PTR_FAST %1, 0, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc
%endmacro

; Handler-only forms using pinned r15 (ThreadState*).
%macro DECREF_VM 1
    _DECREF_PTR_FAST %1, 1, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc
%endmacro

%macro DECREF_REG_VM 1
    _DECREF_PTR_FAST %1, 0, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc
%endmacro

; Scratch-aware DECREF for a known non-NULL PyObject* (no push/pop on fast path).
; Clobbers %2 on fast path; clobbers rdi and caller-saved regs on zero dealloc.
%macro _DECREF_OBJ_FAST 4       ; %1 = PyObject* reg, %2 = distinct scratch, %3 = ts_tid addr, %4 = ts_sharded_rc base
%ifidni %1, %2
    %error "DECREF_OBJ reg and scratch must differ"
%endif
    mov _R32_%+%2, [%1 + PyObject.ob_tid]
    cmp _R32_%+%2, [%3]
    jne %%nonlocal
    dec dword [%1 + PyObject.ob_ref_local]
    jnz %%skip
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_local_zero
    call obj_decref_local_zero
    jmp %%skip
%%nonlocal:
    test _R32_%+%2, _R32_%+%2
    jz %%skip
    cmp _R32_%+%2, REF_TID_SHARDED
    je %%sharded
    push rdi
    push rdi
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_shared_p
    call obj_decref_shared_p
    pop rdi
    pop rdi
    jmp %%skip
%%sharded:
    mov _R32_%+%2, [%1 + PyObject.ob_ref_local]
    dec dword [%4 + %2*4]
%%skip:
%endmacro

%macro DECREF_OBJ 2             ; %1 = PyObject* reg, %2 = distinct 64-bit scratch
    _DECREF_OBJ_FAST %1, %2, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc
%endmacro

%macro DECREF_OBJ_VM 2          ; handler-only: uses pinned r15 (ThreadState*)
    _DECREF_OBJ_FAST %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc
%endmacro

; Scratch-aware leaf-handler DECREF for a known non-NULL PyObject* (no push/pop
; on fast path).  Publishes disp_ip = [rbx - 2] only on cold zero/nonlocal paths.
; Requires r12 = PyFrame*, rbx = ip + 2.
%macro DECREF_OBJ_LEAF 2        ; %1 = PyObject* reg, %2 = distinct 64-bit scratch
%ifidni %1, %2
    %error "DECREF_OBJ_LEAF reg and scratch must differ"
%endif
    mov _R32_%+%2, [%1 + PyObject.ob_tid]
    cmp _R32_%+%2, [r15 + ThreadState.ts_tid]
    jne %%nonlocal
    dec dword [%1 + PyObject.ob_ref_local]
    jnz %%skip
%ifnidni %1, rdi
    mov rdi, %1
%endif
    lea r11, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], r11
    extern obj_decref_local_zero
    call obj_decref_local_zero
    jmp %%skip
%%nonlocal:
    test _R32_%+%2, _R32_%+%2
    jz %%skip
    cmp _R32_%+%2, REF_TID_SHARDED
    je %%sharded
    push rdi
    push rdi
%ifnidni %1, rdi
    mov rdi, %1
%endif
    lea r11, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], r11
    extern obj_decref_shared_p
    call obj_decref_shared_p
    pop rdi
    pop rdi
    jmp %%skip
%%sharded:
    mov _R32_%+%2, [%1 + PyObject.ob_ref_local]
    dec dword [r15 + ThreadState.ts_sharded_rc + %2*4]
%%skip:
%endmacro

; Leaf-handler form: same as DECREF_REG_VM, plus publishes disp_ip = [rbx - 2]
; on the cold zero-refcount / nonlocal dealloc path so __del__ sees the exact
; instruction offset under lazy publication.  Requires r12 = PyFrame*, rbx = ip+2.
%macro DECREF_REG_LEAF 1
%ifidni %1, rax
    mov r11d, [rax + PyObject.ob_tid]
    cmp r11d, [r15 + ThreadState.ts_tid]
    jne %%nonlocal
    dec dword [rax + PyObject.ob_ref_local]
    jnz %%skip
    lea r11, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], r11
    mov rdi, rax
    extern obj_decref_local_zero
    call obj_decref_local_zero
    jmp %%skip
%%nonlocal:
    test r11d, r11d
    jz %%skip
    cmp r11d, REF_TID_SHARDED
    je %%sharded
    lea r11, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], r11
    push rdi
    push rdi
    mov rdi, rax
    extern obj_decref_shared_p
    call obj_decref_shared_p
    pop rdi
    pop rdi
    jmp %%skip
%%sharded:
    mov r11d, [rax + PyObject.ob_ref_local]
    dec dword [r15 + ThreadState.ts_sharded_rc + r11*4]
%%skip:
%else
    push rax
    mov eax, [%1 + PyObject.ob_tid]
    cmp eax, [r15 + ThreadState.ts_tid]
    jne %%nonlocal
    pop rax
    dec dword [%1 + PyObject.ob_ref_local]
    jnz %%skip
    lea r11, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], r11
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_local_zero
    call obj_decref_local_zero
    jmp %%skip
%%nonlocal:
    test eax, eax
    jz %%pop_skip
    cmp eax, REF_TID_SHARDED
    je %%sharded
    pop rax
    lea r11, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], r11
    push rdi
    push rdi
%ifnidni %1, rdi
    mov rdi, %1
%endif
    extern obj_decref_shared_p
    call obj_decref_shared_p
    pop rdi
    pop rdi
    jmp %%skip
%%sharded:
    mov eax, [%1 + PyObject.ob_ref_local]
    dec dword [r15 + ThreadState.ts_sharded_rc + rax*4]
%%pop_skip:
    pop rax
%%skip:
%endif
%endmacro

; Opcode dispatch - inline decode + jump (direct threading)
; Each DISPATCH site gets its own BTB entry for better branch prediction.
;
; The jump goes through opcode_dispatch_table (a pointer) rather than directly
; to opcode_table so `-t` / sys.settrace / -X dev hooks can swap it for a
; 256-entry table targeting eval_hook_thunk with no branch in the dispatch
; sequence.
;
; Lazy state publication: DISPATCH does NOT store PyFrame.disp_ip / .disp_sp.
; Pure leaf handlers and specialized fast paths skip both stores completely;
; eval_hook_thunk, CHECK_EVAL_SIGNALS, and non-leaf handlers publish them via
; PUBLISH_FRAME before any call, raise, or unwind (enforced by lint.py).
%macro DISPATCH 0
%ifdef EXC_STRICT
    ; `make EXC_STRICT=1`: an instruction that ends with an exception still
    ; pending is a bug -- it either lost an error or left a stale one for
    ; ERR_PENDING / ERR_M1 to misread -- and this is where it stops.
    cmp qword [r15 + ThreadState.current_exception], 0
    je %%exc_strict_ok
    ud2
%%exc_strict_ok:
%endif
    movzx eax, byte [rbx]         ; load opcode
    movzx ecx, byte [rbx+1]      ; load arg into ecx
    add rbx, 2                     ; advance past instruction word
    mov rdx, [rel opcode_dispatch_table]
    jmp [rdx + rax*8]             ; dispatch to handler
%endmacro

; State-1 opcode dispatch (TOS cached in r14; memory stack holds deeper slots).
; When NO_STACK_CACHE is defined, spills r14 and dispatches in State 0 for A/B
; comparison.  When tracing hooks are active, opcode_dispatch_table_s1 points
; to opcode_trace_table_s1 (eval_s1_hook_thunk spills r14 before eval_hook_thunk).
%macro DISPATCH_S1 0
%ifdef NO_STACK_CACHE
    VPUSH r14
    DISPATCH
%else
%ifdef EXC_STRICT
    cmp qword [r15 + ThreadState.current_exception], 0
    je %%exc_strict_s1_ok
    ud2
%%exc_strict_s1_ok:
%endif
    movzx eax, byte [rbx]         ; load opcode
    movzx ecx, byte [rbx+1]      ; load arg into ecx
    add rbx, 2                     ; advance past instruction word
    extern opcode_dispatch_table_s1
    mov rdx, [rel opcode_dispatch_table_s1]
    jmp [rdx + rax*8]             ; dispatch to State-1 handler (r14 = TOS)
%endif
%endmacro

; PUBLISH_FRAME [scratch] -- publish current instruction IP ([rbx - 2]) and
; value stack top (r13) into the running frame (r12).  Must be executed before
; any VPOP, call, or RAISE on non-leaf handler paths (default scratch rdx
; preserves opcode in eax and oparg in ecx on handler entry).
%macro PUBLISH_FRAME 0-1 rdx
    lea %1, [rbx - 2]
    mov [r12 + PyFrame.disp_ip], %1
    mov [r12 + PyFrame.disp_sp], r13
%endmacro

; PUBLISH_SP / PUBLISH_IP -- republish the value stack top (r13) or the
; bytecode IP (rbx) for the unwinder, from code that cannot be sure r12 is
; still the running frame: a helper with its own use of r12, or one reached
; from a handler through a call.  The running frame is found through
; ThreadState.eval_saved_r12, which is where the unwinder will look.  Every
; register and the flags' consumers are preserved; rsp moves by 8 and back.
; A handler that has not touched r12 writes [r12 + PyFrame.disp_sp] directly.
%macro PUBLISH_SP 0
    push rax
    mov rax, [gs:ThreadState.eval_saved_r12]
    mov [rax + PyFrame.disp_sp], r13
    pop rax
%endmacro
%macro PUBLISH_IP 0
    push rax
    mov rax, [gs:ThreadState.eval_saved_r12]
    mov [rax + PyFrame.disp_ip], rbx
    pop rax
%endmacro
%macro PUBLISH_SP_VM 0
    push rax
    mov rax, [r15 + ThreadState.eval_saved_r12]
    mov [rax + PyFrame.disp_sp], r13
    pop rax
%endmacro
%macro PUBLISH_IP_VM 0
    push rax
    mov rax, [r15 + ThreadState.eval_saved_r12]
    mov [rax + PyFrame.disp_ip], rbx
    pop rax
%endmacro

; CLEAR_ATTR_ERROR_PENDING -- every ordinary attribute lookup clears
; ThreadState.attr_error_pending.  It is almost always zero already, and a
; gs-relative store issues at half the rate of a plain one, so the store is
; made only when there is something to clear.  Clobbers the flags.
%macro CLEAR_ATTR_ERROR_PENDING 0
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je %%clear_done
    mov qword [gs:ThreadState.attr_error_pending], 0
%%clear_done:
%endmacro
%macro CLEAR_ATTR_ERROR_PENDING_VM 0
    cmp qword [r15 + ThreadState.attr_error_pending], 0
    je %%clear_done
    mov qword [r15 + ThreadState.attr_error_pending], 0
%%clear_done:
%endmacro

; CHECK_EVAL_SIGNALS -- run any Python signal handler that is waiting.
;
; A C signal handler cannot run Python: it has no frame and no value stack,
; and it interrupted something half-finished.  So signal_trampoline sets a
; flag and the eval loop reads it -- here, at the points CPython reads it.
;
; Checkpoints sit at loop back-edges and call returns: a signal arriving during
; a blocking syscall must be delivered when that call returns, even in
; straight-line code with no following loop.
;
; Falls through when nothing is pending, which is every time but one; that
; path is one load and one branch.  Jumps to the unwinder when a handler
; raised, so KeyboardInterrupt lands on the instruction that was interrupted.
; rbx must already be advanced past the instruction and r13 be the live stack
; top: both are published for the unwinder, exactly as DISPATCH publishes
; them.
%macro CHECK_EVAL_SIGNALS 0
    extern eval_breaker
    mov rax, [rel eval_breaker]
    or rax, [r15 + ThreadState.ts_eval_breaker]
    jz %%no_signals
    mov [r12 + PyFrame.disp_ip], rbx
    mov [r12 + PyFrame.disp_sp], r13
    extern eval_breaker_slow
    call eval_breaker_slow
    test eax, eax
    jz %%no_signals
    extern eval_exception_unwind
    jmp eval_exception_unwind
%%no_signals:
%endmacro

; Save/restore callee-saved registers used in eval loop
%macro SAVE_EVAL_REGS 0
    push rbx
    push r12
    push r13
    push r14
    push r15
%endmacro

%macro RESTORE_EVAL_REGS 0
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
%endmacro

; Create a C string in .rodata and load its address
%macro CSTRING 2  ; %1 = register, %2 = string
    section .rodata
    %%str: db %2, 0
    section .text
    lea %1, [rel %%str]
%endmacro

; CSTRING_DUNDER reg, suffix -- the address of "__<suffix>__".
;
; A dunder generator knows its own suffix as a bare token, and NASM does not
; expand one inside a string literal.  %defstr turns the token into a string
; first, which is the only way to build the name the descriptor is registered
; under from the name the macro was invoked with.
%macro CSTRING_DUNDER 2
    %defstr CSTRING_DUNDER_STR %2
    section .rodata
    %%str: db "__", CSTRING_DUNDER_STR, "__", 0
    section .text
    lea %1, [rel %%str]
%endmacro

; REQUIRE_SELF / REQUIRE_SELF_BARE type_label
;
; A dunder registered by name is called with whatever the caller passed, and
; the slot behind it decodes args[0] without asking -- so str.__getitem__(5, 0)
; is a wild pointer, not an error.  Both forms read args[0] out of rdi, hand
; it to dunder_require_self, and leave rdi untouched.  A receiver of the wrong
; type is the helper's 0, and the macro RETURNS it from the function it sits
; in -- (0, 0), the TypeError pending -- which is right only because it is
; the function's first act: nothing is held and nothing is pushed.
;
; Both preserve rdi AND rsi.  rsi is the argument count, and every one of
; these checks its arity after the receiver, so clobbering it turns a correct
; call into "expected exactly one argument".
;
; Two spellings only because of the stack: inside DEF_FUNC the frame has
; already realigned rsp, and inside DEF_FUNC_BARE it has not.
; An optional second argument names the descriptor, so the TypeError reads
; as CPython's "descriptor '__and__' requires a 'set' object"; without one
; the two type names carry the message alone.
%macro REQUIRE_SELF 1-2 0
    push rdi
    push rsi                    ; rsi is the argument COUNT here, not a value
    mov rdi, [rdi]
    lea rsi, [rel %1]
    xor edx, edx
%ifnum %2
    xor ecx, ecx
%else
    CSTRING rcx, %2
%endif
    extern dunder_require_self
    extern require_self_refused
    call dunder_require_self
    pop rsi
    pop rdi
    ERR_NULL require_self_refused       ; nothing is held yet: 0, through `leave`
%endmacro

%macro REQUIRE_SELF_BARE 1-2 0
    push rdi
    push rsi
    sub rsp, 8
    mov rdi, [rdi]
    lea rsi, [rel %1]
    xor edx, edx
%ifnum %2
    xor ecx, ecx
%else
    CSTRING rcx, %2
%endif
    extern dunder_require_self
    extern require_self_refused_bare
    call dunder_require_self
    add rsp, 8
    pop rsi
    pop rdi
    ERR_NULL require_self_refused_bare  ; no frame and nothing held: 0, by `ret`
%endmacro

; Raise an exception with a literal message.
; raise_exception does not return, so nothing follows it.
;
;   RAISE exc_TypeError_type, "descriptive error message"
;
; The macro declares no externs of its own: eval.asm *defines* raise_exception
; and exception.asm defines the exception types, so an extern here would
; collide with the definition.  Declare them per file, as before.

%macro RAISE 2                  ; %1 = exception type symbol, %2 = message
    lea rdi, [rel %1]
    CSTRING rsi, %2
    call raise_exception
%endmacro

; A builtin that takes no keyword arguments at all, refusing them the way
; CPython does.  kw_names_pending is CONSUMED either way: a builtin that
; leaves it set hands its caller's keywords to whatever call runs next.
;
;   NO_KEYWORDS "set() takes no keyword arguments"
;
; Placed at the top of the function, before anything is popped or allocated,
; so RAISE has nothing to release.
%macro NO_KEYWORDS 1            ; %1 = the whole message
    cmp qword [gs:ThreadState.kw_names_pending], 0
    je %%no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    RAISE exc_TypeError_type, %1
%%no_kw:
%endmacro

; The same refusal, with the carve-out CPython's generated constructors carry:
; a class that overrides __init__ absorbs the keywords itself, so only the type
; itself and a subclass that has NOT overridden __init__ refuse them.  tuple,
; float and frozenset are written this way; list is the odd one out and puts
; its check in __init__ with a carve-out on __new__ instead.
;
;   NO_KEYWORDS_TP_INIT owner_type, "tuple() takes no keyword arguments"
;
; rax must hold the class being constructed.
%macro NO_KEYWORDS_TP_INIT 2    ; %1 = the owning type, %2 = the whole message
    cmp qword [gs:ThreadState.kw_names_pending], 0
    je %%no_kw
    lea rcx, [rel %1]
    cmp rax, rcx
    je %%refuse
    mov rdx, [rax + PyTypeObject.tp_init]
    cmp rdx, [rcx + PyTypeObject.tp_init]
    jne %%no_kw
%%refuse:
    mov qword [gs:ThreadState.kw_names_pending], 0
    RAISE exc_TypeError_type, %2
%%no_kw:
%endmacro

; The returning forms of the two above: the same tests, FAIL instead of RAISE.
; %label is the function's error exit, which answers its `Fails:` value.
;
;   NO_KEYWORDS_RET "set() takes no keyword arguments", .fail
;   NO_KEYWORDS_TP_INIT_RET owner_type, "tuple() takes no ...", .fail
%macro NO_KEYWORDS_RET 2        ; %1 = the whole message, %2 = the error exit
    cmp qword [gs:ThreadState.kw_names_pending], 0
    je %%no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_TypeError_type, %1, %2
%%no_kw:
%endmacro

%macro NO_KEYWORDS_TP_INIT_RET 3 ; %1 = the owning type, %2 = the whole
                                ; message, %3 = the error exit
    cmp qword [gs:ThreadState.kw_names_pending], 0
    je %%no_kw
    lea rcx, [rel %1]
    cmp rax, rcx
    je %%refuse
    mov rdx, [rax + PyTypeObject.tp_init]
    cmp rdx, [rcx + PyTypeObject.tp_init]
    jne %%no_kw
%%refuse:
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_TypeError_type, %2, %3
%%no_kw:
%endmacro

; The same, but it comes back: set_exception records the exception and returns,
; leaving the unwind to the interpreter frame.  For a helper that holds owned
; references at the point it fails -- RAISE would abandon the C stack and leak
; every one of them.  The caller must return its documented error value.
%macro SET_EXC 2                ; %1 = exception type symbol, %2 = message
    lea rdi, [rel %1]
    CSTRING rsi, %2
    call set_exception
%endmacro

; ---------------------------------------------------------------------------
; ERRORS RETURN.  Only an opcode handler may jump into the unwinder: it IS the
; eval loop, and the unwinder releases its operands.  Everything that is
; CALLED records the exception and returns, through the same epilogue its
; success path uses, so what it holds is released and its caller can act.
; A function's docblock says which value means "failed":
;
;   ;; Fails: 0     0 is never an answer            -> ERR_NULL
;   ;; Fails: 0?    0 is an answer; 0 AND pending   -> ERR_PENDING
;   ;; Fails: -1    -1 is an answer; -1 AND pending -> ERR_M1
;
; lint.py holds every `call` of such a function to one of the checks below
; within three instructions, or to the words `err:` in a comment on the call
; saying why none is needed.
;
;   FAIL exc_TypeError_type, "message", .fail     record it, go to the exit
;   call dict_get_item
;   ERR_NULL .fail                                 propagate through my exit
;
; The _JUMP forms are a HANDLER's check: the callee returned its error, and
; the handler -- which is the eval loop -- passes it to the unwinder.  lint.py
; refuses them, and every other way into the unwinder, outside src/opcodes/
; and src/eval.asm.
; ---------------------------------------------------------------------------
%macro FAIL 3                   ; %1 = type, %2 = message, %3 = the error exit
    SET_EXC %1, %2
    jmp %3
%endmacro

%macro ERR_NULL 1               ; rax == 0 -> %1
    test rax, rax
    jz %1
%endmacro

%macro ERR_PENDING 1            ; rax == 0 and an exception pending -> %1
    test rax, rax
    jnz %%ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne %1
%%ok:
%endmacro

%macro ERR_M1 1                 ; rax == -1 and an exception pending -> %1
    cmp rax, -1
    jne %%ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne %1
%%ok:
%endmacro

; After dict_get, on a path where a MISS is the common answer -- attribute
; and global lookup.  dict_get leaves rdx = -2 beside a 0 that is a failure
; (-1 beside one that is "absent"), so telling them apart is a register
; compare where ERR_PENDING is a load through gs on every miss.
%macro ERR_DICT_GET 1           ; rax == 0 and rdx == -2 -> %1
    test rax, rax
    jnz %%ok
    cmp rdx, -2
    je %1
%%ok:
%endmacro

; The same after dict_get_index, whose answer is an index and whose miss is
; a negative one.
%macro ERR_DICT_IDX 1           ; rax < 0 and rdx == -2 -> %1
    test rax, rax
    jns %%ok
    cmp rdx, -2
    je %1
%%ok:
%endmacro

%macro ERR_DICT_GET_JUMP 0
    ERR_DICT_GET eval_exception_unwind
%endmacro

%macro ERR_DICT_IDX_JUMP 0
    ERR_DICT_IDX eval_exception_unwind
%endmacro

%macro ERR_NULL_JUMP 0
    ERR_NULL eval_exception_unwind
%endmacro

%macro ERR_PENDING_JUMP 0
    ERR_PENDING eval_exception_unwind
%endmacro

%macro ERR_M1_JUMP 0
    ERR_M1 eval_exception_unwind
%endmacro

; After a tp_getattr answered: go to %1 unless it answered 0 with something
; pending that is NOT a __getattr__ hook's own AttributeError.  That one is
; the protocol saying "absent" (attr_error_pending says which it is), and the
; miss path of each caller already knows what to do with it; anything else
; pending is a failure, and the caller follows this with ERR_PENDING.
;
;   call rax                        ; tp_getattr
;   GETATTR_HOOK_SKIP .have
;   ERR_PENDING_JUMP
; .have:
%macro GETATTR_HOOK_SKIP 1
    test rax, rax
    jnz %1
    cmp qword [gs:ThreadState.attr_error_pending], 0
    jne %1
%endmacro

; Build an immortal builtin function and store it in a module dict (r12) under
; its own name.  Default-closed: rejects keyword arguments unless registered
; via MODULE_ADD_FUNC_KW.
;
;   MODULE_ADD_FUNC impl_symbol, name_cstr_symbol
;
%macro MODULE_ADD_FUNC 2        ; %1 = implementation, %2 = NUL-terminated name
    sub rsp, 16
    lea rdi, [rel %1]
    lea rsi, [rel %2]
    call builtin_func_new
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rsp + 8], rax
    lea rdi, [rel %2]
    extern str_intern_cstr
    call str_intern_cstr
    mov [rsp], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rsp + 8]
    extern dict_set_str
    call dict_set_str           ; a module's own dict, before it is published
    mov rdi, [rsp]
    call obj_decref
    mov rdi, [rsp + 8]
    call obj_decref
    add rsp, 16
%endmacro

; Same as MODULE_ADD_FUNC, opting the function into keyword arguments (BF_KWARGS).
%macro MODULE_ADD_FUNC_KW 2     ; %1 = implementation, %2 = NUL-terminated name
    sub rsp, 16
    lea rdi, [rel %1]
    lea rsi, [rel %2]
    call builtin_func_new
    mov qword [rax + PyBuiltinObject.func_flags], BF_KWARGS
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rsp + 8], rax
    lea rdi, [rel %2]
    extern str_intern_cstr
    call str_intern_cstr
    mov [rsp], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rsp + 8]
    extern dict_set_str
    call dict_set_str
    mov rdi, [rsp]
    call obj_decref
    mov rdi, [rsp + 8]
    call obj_decref
    add rsp, 16
%endmacro

; A Python freelist hands out a previously allocated block as a new object.
; rax is the object pointer, %1 the allocation prefix, and %2 the object size.
%macro TRACE_FREELIST_REUSE 2
    extern tracemalloc_running
    extern tracemalloc_record
    cmp dword [rel tracemalloc_running], 0
    je %%done
    lea rdi, [rax - %1]
    mov esi, %1 + %2
    call tracemalloc_record
%if %1 != 0
    add rax, %1
%endif
%%done:
%endmacro

; Load co_names payload pointer (&tuple.ob_item[0]) into a register.
; Handler-only: reads through pinned r15 (ThreadState*).
%macro LOAD_CO_NAMES 1          ; %1 = dest reg
    mov %1, [r15 + ThreadState.eval_co_names]
%endmacro

; Compute the linear address of a ThreadState field into %1.  Preserves flags
; and every other register.
%macro TS_LEA 2                 ; %1 = dest reg, %2 = ThreadState field name
    mov %1, [gs:ThreadState.ts_self]
    lea %1, [%1 + ThreadState.%2]
%endmacro

; ==========================================================================
; VALUE STACK
;
; One u64 per slot, holding a NaN-boxed Value (see include/value.inc).
; r13 is the top; there is no tag sidecar.
; ==========================================================================

; Push a Value.
%macro VPUSH 1                  ; %1 = Value
    mov [r13], %1
    add r13, 8
%endmacro

; Pop a Value.
%macro VPOP 1                   ; %1 = dest
    sub r13, 8
    mov %1, [r13]
%endmacro

; Peek at the top Value without popping.
%macro VPEEK 1                  ; %1 = dest
    mov %1, [r13 - 8]
%endmacro

; Push a raw int64, boxing it when it falls outside the immediate range.
; %2 must not be rax.
%macro VPUSH_INT 2              ; %1 = int64 (clobbered), %2 = scratch
    V_PACK_I64 %1, %2
    mov [r13], %1
    add r13, 8
%endmacro

; Push raw IEEE-754 double bits.
%macro VPUSH_FLOAT 2            ; %1 = bits (clobbered), %2 = scratch
    V_FROM_F64 %1, %2
    mov [r13], %1
    add r13, 8
%endmacro

; Push the None singleton (immortal: no refcount write).
%macro VPUSH_NONE 0
    mov qword [r13], none_singleton
    add r13, 8
%endmacro

; Push True/False (immortal: no refcount write) from a 0/1 value.  Clobbers %1.
%macro VPUSH_BOOL 1             ; %1 = 0 (False) or 1 (True)
    test %1, %1
    jz %%false
    lea %1, [rel bool_true]
    jmp %%store
%%false:
    lea %1, [rel bool_false]
%%store:
    mov [r13], %1
    add r13, 8
%endmacro

; Push a heap pointer.  A pointer is its own Value.
%macro VPUSH_PTR 1
    mov [r13], %1
    add r13, 8
%endmacro

; Push a NULL Value (the empty callable slot CALL expects).
%macro VPUSH_NULL 0
    mov qword [r13], 0
    add r13, 8
%endmacro

; Undo N pops by re-advancing the stack pointer (deopt paths, where the
; popped slots are still intact in memory).
%macro VUNDROP 1                ; %1 = number of slots
    add r13, %1 * 8
%endmacro

; Discard the top %1 slots without reading them.  For values the caller has
; already established are immediates, so there is nothing to DECREF.
%macro VDROP 1                  ; %1 = number of slots
    sub r13, %1 * 8
%endmacro

; ==========================================================================
; None / True / False as owned singleton pointers
;
; These have no immediate form: they are the immortal heap singletons.  The
; including file must declare the externs itself (none.asm / bool.asm define
; these symbols and must not also extern them).
; ==========================================================================

; Return None (immortal).  Clobbers rax.
%macro RET_NONE 0
    lea rax, [rel none_singleton]
%endmacro

; Return a constant bool (immortal).
%macro RET_TRUE 0
    lea rax, [rel bool_true]
%endmacro

%macro RET_FALSE 0
    lea rax, [rel bool_false]
%endmacro

; Return a bool Value from a 0/1 value already in rax (immortal).
%macro RET_BOOL_RAX 0
    lea rdx, [rel bool_false]
    test rax, rax
    jz %%false
    lea rdx, [rel bool_true]
%%false:
    mov rax, rdx
%endmacro

; Compare a value against the None singleton; ZF is set when it is None.
%macro IS_NONE 2                ; %1 = Value reg/mem, %2 = scratch reg
    lea %2, [rel none_singleton]
    cmp %1, %2
%endmacro

; Load the None singleton (immortal) into a register.  Clobbers only %1.
%macro LOAD_NONE 1              ; %1 = dest
    lea %1, [rel none_singleton]
%endmacro

; Return NULL/error Value (rax = 0).
%macro RET_NULL 0
    xor eax, eax
%endmacro

; Push one pointer Value as a single-argument array on the machine stack.
%macro SPUSH_PTR 1              ; %1 = PyObject*
    sub rsp, 16                 ; one Value; 16 keeps rsp 16-byte aligned
    mov [rsp], %1
%endmacro

; ==========================================================================
; FRAME STACK PUSH — push onto a saved frame's value stack (stack_ptr)
; Used by generator resume to push sent/None values before calling eval_frame.
; ==========================================================================

; Push None onto a frame's saved value stack.
; %1 = frame register, %2 = scratch register (clobbered)
%macro FRAME_PUSH_NONE 2
    mov %2, [%1 + PyFrame.stack_ptr]
    mov qword [%2], none_singleton
    add %2, 8
    mov [%1 + PyFrame.stack_ptr], %2
%endmacro

; Push a Value onto a frame's saved value stack.
; %1 = frame register, %2 = Value register, %3 = scratch register
%macro FRAME_PUSH_VALUE 3
    mov %3, [%1 + PyFrame.stack_ptr]
    mov [%3], %2
    add %3, 8
    mov [%1 + PyFrame.stack_ptr], %3
%endmacro

; Bound C-level recursion through self-referential containers to prevent
; machine-stack overflow during comparison or hashing.
; %1 is taken when the limit is hit; the counter is reset wholesale by
; eval_exception_unwind, since a raise discards these frames.
%macro C_RECURSION_ENTER 1
    inc qword [gs:ThreadState.c_recursion_depth]
    mov rax, [gs:ThreadState.c_recursion_depth]
    cmp rax, [rel recursion_limit]
    jg %1
%endmacro

%macro C_RECURSION_LEAVE 0
    dec qword [gs:ThreadState.c_recursion_depth]
%endmacro

; Instance __dict__ access via the type's tp_dictoffset (rather than a fixed
; +24).  Subclasses of list, tuple, dict, or set embed the base layout first
; so the dict offset varies by family; str and bytes subclasses store the dict
; at the tail (TP_DICT_AT_TAIL).  Only heaptypes have a non-zero tp_dictoffset.
;
; LOAD_INST_DICT dest, inst, none_label -- dest gets the dict pointer, or the
; label is taken when this type's instances have no dict slot.
%macro LOAD_INST_DICT 3
    mov %1, [%2 + PyObject.ob_type]
    mov %1, [%1 + PyTypeObject.tp_dictoffset]
    test %1, %1
    jz %3
    cmp %1, TP_DICT_AT_TAIL
    je %%tail
    mov %1, [%2 + %1]
    jmp %%done
%%tail:
    INST_DICT_TAIL %1, %2
    mov %1, [%1]
%%done:
%endmacro

; STORE_INST_DICT inst, value, scratch, none_label
%macro STORE_INST_DICT 4
    mov %3, [%1 + PyObject.ob_type]
    mov %3, [%3 + PyTypeObject.tp_dictoffset]
    test %3, %3
    jz %4
    cmp %3, TP_DICT_AT_TAIL
    je %%tail
    mov [%1 + %3], %2
    jmp %%done
%%tail:
    INST_DICT_TAIL %3, %1
    mov [%3], %2
%%done:
%endmacro

; str and bytes keep variable-length data inline, so there is no fixed offset
; past the header for __dict__.  The dict pointer sits at the tail instead
; (past the data and the 8-byte NUL pad), and tp_dictoffset holds this
; sentinel (analogous to CPython's negative tp_dictoffset).
TP_DICT_AT_TAIL equ -1

; MV_ITEM_ADDR dest, view, index, scratch -- the address of a memoryview's
; item.  A contiguous view is mv_buf + i*itemsize; a strided one steps by
; mv_stride items, which is negative for a reversed view.  %3 is preserved.
%macro MV_ITEM_ADDR 4           ; %1 = dest, %2 = view, %3 = index, %4 = scratch
    mov %4, %3
    imul %4, [%2 + PyMemoryViewObject.mv_stride]
    imul %4, [%2 + PyMemoryViewObject.mv_itemsize]
    mov %1, [%2 + PyMemoryViewObject.mv_buf]
    add %1, %4
%endmacro

; SLOT_ADDR dest, inst, off -- the address of a __slots__ word.
;
; A non-negative md_offset is a byte offset from the object's start, which is
; every ordinary class.  A NEGATIVE one is a tail slot: a str subclass keeps
; its characters inline, so there is no fixed offset past the header to lay a
; slot at, and its slots follow the tail dict word instead.  -1 is the first,
; -2 the second, so the address is the tail plus 8 * -off.
%macro SLOT_ADDR 3              ; %1 = dest, %2 = instance, %3 = md_offset
    test %3, %3
    js %%tail
    lea %1, [%2 + %3]
    jmp %%done
%%tail:
    INST_DICT_TAIL %1, %2
    neg %3
    lea %1, [%1 + %3*8]
    neg %3
%%done:
%endmacro

; INST_DICT_TAIL dest, inst -- address of the tail dict pointer.
; str and bytes both keep eight spare bytes past their data (the NUL a str is
; padded with, the terminator bytes_type_call writes), so the dict sits one
; word beyond that in both.  Only where the data starts differs.
%macro INST_DICT_TAIL 2
    mov %1, [%2 + PyObject.ob_type]
    test qword [%1 + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz %%bytes_tail
    mov %1, [%2 + PyStrObject.ob_size]
    lea %1, [%2 + %1 + PyStrObject.data + 8]
    jmp %%tail_done
%%bytes_tail:
    mov %1, [%2 + PyBytesObject.ob_size]
    lea %1, [%2 + %1 + PyBytesObject.data + 8]
%%tail_done:
%endmacro

; A dunder call returns NULL for two different reasons: the type does not
; define the dunder, or it ran and raised.  Only the first is a fallback --
; treating the second as one swallows the exception, which then surfaces
; later at an unrelated instruction.
;
; current_exception alone cannot tell them apart: it stays set for the whole
; of an `except` block, so an ordinary dunder miss inside a handler would
; look like a failure.  Save it before the call and compare after.
%macro DUNDER_EXC_SAVE 1        ; %1 = destination slot (register or memory)
    push rax
    mov rax, [gs:ThreadState.current_exception]
    mov %1, rax
    pop rax
%endmacro

%macro DUNDER_RAISED 2          ; %1 = the saved slot, %2 = label to take
    push rax
    mov rax, [gs:ThreadState.current_exception]
    cmp rax, %1
    pop rax                     ; pop does not disturb the flags
    jne %2
%endmacro

; Like DUNDER_RAISED, for calls that may legitimately CLEAR current_exception
; (e.g., call_iternext swallowing StopIteration inside an `except` block,
; where current_exception transitions from the handled exception to 0).
; Branches to %3 only when a NEW non-NULL exception is pending.
%macro EXC_RAISED_SINCE 3       ; %1 = saved slot, %2 = scratch, %3 = label
    push %2                     ; the scratch is restored on both paths, so a
    mov %2, [gs:ThreadState.current_exception]  ; caller need not find a dead register
    test %2, %2
    jz %%no
    cmp %2, %1
    je %%no
    pop %2
    jmp %3
%%no:
    pop %2
%endmacro

; Require that a type object is list/tuple/dict or a subclass thereof; jump to
; %3 otherwise.
%macro REQUIRE_LIST_TYPE 3
    lea %2, [rel list_type]
    cmp %1, %2
    je %%list_like
    test qword [%1 + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS
    jz %3
%%list_like:
%endmacro

%macro REQUIRE_TUPLE_TYPE 3
    lea %2, [rel tuple_type]
    cmp %1, %2
    je %%tuple_like
    test qword [%1 + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jz %3
%%tuple_like:
%endmacro

%macro REQUIRE_DICT_TYPE 3
    lea %2, [rel dict_type]
    cmp %1, %2
    je %%dict_like
    test qword [%1 + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz %3
%%dict_like:
%endmacro

; Decline -- with a NULL Value, this tree's NotImplemented -- unless the LEFT
; operand of a binary nb_* slot is a pointer whose type is %1, or a subclass of
; it when %2 names a TYPE_FLAG_*_SUBCLASS bit (pass 0 for none).  %3 is 1 when
; the enclosing function has an rbp frame and must `leave` on the way out.
;
; Must be placed at the very top of the slot, before any push: the decline path
; unwinds nothing.
;
; Sequence operations live in nb_add / nb_multiply here (where CPython uses
; sq_concat / sq_repeat).  Because op_binary_op offers a declined pair to the
; right operand's slot as well (CPython's binary_op1), e.g. `1 + "a"` reaches
; str_concat with an int on the left, so slots must validate the left operand.
%macro BINOP_REQUIRE_LEFT 3
    V_TEST_PTR rdi, rax         ; ja == not a pointer, so not %1 either
    ja %%decline
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel %1]
    cmp rax, rcx
    je %%ok
%if %2
    test qword [rax + PyTypeObject.tp_flags], %2
    jnz %%ok
%endif
%%decline:
    xor eax, eax
%if %3
    leave
%endif
    ret
%%ok:
%endmacro

; Require that a type object is set, frozenset, or a subclass of either; jump
; to %3 otherwise.
%macro REQUIRE_SET_TYPE 3
    lea %2, [rel set_type]
    cmp %1, %2
    je %%set_like
    lea %2, [rel frozenset_type]
    cmp %1, %2
    je %%set_like
    test qword [%1 + PyTypeObject.tp_flags], TYPE_FLAG_SET_SUBCLASS
    jz %3
%%set_like:
%endmacro

; Skip static types during GC traversal/tracking.  Metatypes carry HAVE_GC
; because heap types they create are collected, so static types (`object`,
; `str`, `type`) pass the HAVE_GC check even though they have no PyGC_Head
; before their static table.
;
; A type's own GC-ness is what CPython asks through tp_is_gc, and `type`'s
; implementation of that slot is exactly "is this a heap type".  Every visitor
; and every is-it-tracked question has to ask it, because a tp_traverse hands
; over ob_type, tp_base and every tp_mro entry, and those are static types in
; any program at all.
; %1 = the object, %2 = its type, already loaded.  %3 = label to take when the
; object has no GC head.  Neither register is touched.
%macro GC_SKIP_STATIC_TYPE 3
    test qword [%2 + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz %%not_a_type             ; not a class: the flag answered already
    test qword [%1 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz %3                       ; a static type has no head to read
%%not_a_type:
%endmacro

; Require that a type object is str or a str subclass; jump to %3 otherwise.
; %1 = register holding the PyTypeObject*, %2 = scratch, %3 = fail label.
%macro REQUIRE_STR_TYPE 3
    lea %2, [rel str_type]
    cmp %1, %2
    je %%str_like
    test qword [%1 + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz %3
%%str_like:
%endmacro

; Require that a type object is int, bool, or an int subclass; jump away if
; not.  Python's bool derives from int, so an object indexed with True is
; indexed with 1 -- and bool_type carries tp_base = int_type but no
; TYPE_FLAG_INT_SUBCLASS, so testing the flag alone misses it.
; %1 = register holding the PyTypeObject*, %2 = scratch, %3 = label to take
; when the type is not int-like.  Both registers are preserved.
%macro REQUIRE_INT_TYPE 3
    lea %2, [rel int_type]
    cmp %1, %2
    je %%int_like
    lea %2, [rel bool_type]
    cmp %1, %2
    je %%int_like
    test qword [%1 + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz %3
%%int_like:
%endmacro

; Mark stack as non-executable and reset to .text section
ASM_INIT

; MRO_NEXT walker, origin -- advance `walker` to the next entry of `origin`'s
; method resolution order, or 0 at the end.  For a type with no tp_mro (every
; static builtin type) this simply follows `[walker + PyTypeObject.tp_base]`.
; Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
%macro MRO_NEXT 2
%ifnidni %2, rdi
    mov rdi, %2
%endif
%ifnidni %1, rsi
    mov rsi, %1
%endif
    extern type_mro_next
    call type_mro_next
    mov %1, rax
%endmacro

%endif ; MACROS_INC

;; ============================================================================
;; FLOAT_PAIR_OR_DEOPT label -- xmm0 = left, xmm1 = right, or jump to `label`
;;
;; Accepts a float on both sides, or a float on one side and an INTEGER
;; IMMEDIATE on the other.  rdi = left Value, rsi = right Value (preserved on
;; deopt and match).  Clobbers rax only (plus xmm0/xmm1 on match).
;;
;; TWO INTEGERS ARE REFUSED.  That pair belongs to the integer opcode, and
;; answering it here would produce a float where Python produces an int.
;; ============================================================================
%macro FLOAT_PAIR_OR_DEOPT 1
    V_IS_FLOAT rdi, rax
    jb %%left_float
    V_IS_INT rdi, rax
    jb %1
    V_IS_FLOAT rsi, rax
    jae %1                      ; int against non-float (including int+int)
    mov rax, rdi
    V_TO_I64 rax
    cvtsi2sd xmm0, rax
    mov rax, rsi
    V_TO_F64 rax
    movq xmm1, rax
    jmp %%ready
%%left_float:
    V_IS_FLOAT rsi, rax
    jb %%right_float
    V_IS_INT rsi, rax
    jb %1
    mov rax, rdi
    V_TO_F64 rax
    movq xmm0, rax
    mov rax, rsi
    V_TO_I64 rax
    cvtsi2sd xmm1, rax
    jmp %%ready
%%right_float:
    mov rax, rdi
    V_TO_F64 rax
    movq xmm0, rax
    mov rax, rsi
    V_TO_F64 rax
    movq xmm1, rax
%%ready:
%endmacro

;; ============================================================================
;; FLOAT_PAIR_OR_DEOPT_M label -- xmm0 = left, xmm1 = right, or jump to `label`
;;
;; What FLOAT_PAIR_OR_DEOPT accepts, read STRAIGHT OFF THE STACK without
;; popping first.  Same rules: float against float, float against an integer
;; immediate either way round, and two integers REFUSED, because that pair
;; belongs to the integer opcode and answering it here would produce a float
;; where Python produces an int.
;;
;; Classifies raw Values directly with V_IS_FLOAT and v_int_lo.
;;
;; Nothing is popped, so a handler using this has nothing to put back on its
;; deopt arm: it writes the generic opcode and re-dispatches with the stack as
;; it found it.
;;
;; Clobbers rax, rdi and rsi.  A pointer or NULL fails both tests and deopts.
;; ============================================================================
%macro FLOAT_PAIR_OR_DEOPT_M 1
    mov rdi, [r13 - 16]         ; left Value
    mov rsi, [r13 - 8]          ; right Value
    V_IS_FLOAT rdi, rax
    jb %%left_float
    ; Not a float, so the only pair left to accept is integer against float.
    cmp rdi, [rel v_int_lo]
    jb %1                       ; a pointer, NULL, or a sentinel
    V_IS_FLOAT rsi, rax
    jae %1                      ; two integers: not this opcode
    V_TO_I64 rdi
    cvtsi2sd xmm0, rdi
    V_TO_F64 rsi
    movq xmm1, rsi
    jmp %%ready
%%left_float:
    V_TO_F64 rdi
    movq xmm0, rdi
    V_IS_FLOAT rsi, rax
    jb %%right_float
    cmp rsi, [rel v_int_lo]
    jb %1
    V_TO_I64 rsi
    cvtsi2sd xmm1, rsi
    jmp %%ready
%%right_float:
    V_TO_F64 rsi
    movq xmm1, rsi
%%ready:
%endmacro

;; ============================================================================
;; INT_PAIR_OR_DEOPT label -- rdx = left Value, rax = right Value, or jump
;;
;; Reads the top two stack slots WITHOUT popping them, and rejects anything
;; that is not an integer immediate.  Because nothing was popped, the deopt
;; arm has nothing to undo: it writes the generic opcode back and re-dispatches
;; with the stack exactly as it found it.
;;
;; The two Values are left BIASED.  An immediate is `i - 2^50` taken modulo
;; 2^64 (V_INT_BIAS is 2^64 - 2^50), so for i in [-2^50, 2^50) the encoding is
;; strictly increasing as an UNSIGNED 64-bit number and never wraps.  Three
;; consequences the handlers below use:
;;
;;   - `v >= V_INT_LO` unsigned is the whole type check, one compare per side.
;;   - `cmp` on the biased Values, read unsigned, IS the signed comparison of
;;     the integers -- so a compare needs no decoding at all.
;;   - adding or subtracting biased Values gives the biased answer after one
;;     correction by the bias, and the same `>= V_INT_LO` test then doubles as
;;     the overflow check, since a sum outside the immediate range lands
;;     outside [V_INT_LO, 2^64) in either direction.
;;
;; Only multiply, divide and the bitwise ops have to decode, and they do it
;; with a single `sub` per operand.
;;
;; Safe in a specialized handler for the same reason the float form is: an
;; integer immediate is never a heaptype instance, so no user __add__ on an
;; int subclass is bypassed.  Heap PyIntObjects (including compact ones)
;; deopt to the generic path.
;; ============================================================================
; An int immediate has bits 63..51 all set (v >= V_INT_LO = 0xFFF8<<48), so
; `(left & right) >= V_INT_LO` unsigned holds iff both are int immediates.
; Clobbers r8 in addition to rax/rdx.
%macro INT_PAIR_OR_DEOPT 1
    mov rax, [r13 - 8]          ; right
    mov rdx, [r13 - 16]         ; left
    mov r8, rax
    and r8, rdx
    cmp r8, [rel v_int_lo]
    jb %1
%endmacro

;; ============================================================================
;; VREPLACE2 value -- drop two stack slots and store one Value in their place
;;
;; The counterpart to reading with INT_PAIR_OR_DEOPT rather than popping.
;; ============================================================================
%macro VREPLACE2 1              ; %1 = Value
    sub r13, 8
    mov [r13 - 8], %1
%endmacro

;; ============================================================================
;; VREPLACE2_BOOL reg, scratch -- the same, for a 0/1 in the low byte of %1
;;
;; Branchless: both singletons are addressed and one is selected with cmov,
;; so a comparison whose answer alternates costs no misprediction.  %1 is
;; clobbered.
;; ============================================================================
%macro VREPLACE2_BOOL 2         ; %1 = 0/1 (clobbered), %2 = scratch
    lea %2, [rel bool_true]
    test %1, %1
    lea %1, [rel bool_false]
    cmovnz %1, %2
    sub r13, 8
    mov [r13 - 8], %1
%endmacro

;; ============================================================================
;; STR_PAIR_OR_DEOPT left, right, label
;;
;; Continue only when both Values are EXACT strs; jump to `label` otherwise.
;; Both arguments must really be VALUES.  Handed a (payload, tag) pair's
;; payload instead, a small int arrives as the bare number and passes the
;; pointer test, and the type load then dereferences it.
;; Clobbers r10.  It deliberately does NOT touch rcx: at the specialization
;; site rcx still holds the BINARY_OP operator index that .binop_generic needs
;; on the way out, and at a specialized handler's deopt rcx is the oparg.
;; ============================================================================
%macro STR_PAIR_OR_DEOPT 3      ; %1 = left, %2 = right, %3 = deopt label
    V_TEST_PTR %1, r10
    ja %3
    test %1, %1
    jz %3
    V_TEST_PTR %2, r10
    ja %3
    test %2, %2
    jz %3
    lea r10, [rel str_type]
    cmp [%1 + PyObject.ob_type], r10
    jne %3
    cmp [%2 + PyObject.ob_type], r10
    jne %3
%endmacro

;; ============================================================================
;; INPLACE_ADD_TARGET_OR_DEOPT left, label
;;
;; Continue only when the string in %1 can be appended to where it stands:
;; the next instruction is the STORE_FAST that will consume the result, that
;; local still holds this very object, this stack slot and that local are its
;; only two references, and it has never been hashed.
;;
;; rbx is past the 2-byte instruction word, so the CACHE is at [rbx] and the
;; instruction after it at [rbx + 2].  Clobbers r10 and r11, and not rcx.
;; ============================================================================
%macro INPLACE_ADD_TARGET_OR_DEOPT 2    ; %1 = left, %2 = deopt label
    cmp byte [rbx + 2], 125             ; STORE_FAST
    jne %2
    movzx r11d, byte [rbx + 3]
    mov r10, [r12 + PyFrame.localsplus + r11*8]
    cmp %1, r10
    jne %2
    ; Provably exclusive uniqueness: owned by this thread, local==2, shared==0.
    mov r10d, [%1 + PyObject.ob_tid]
    cmp r10d, [gs:ThreadState.ts_tid]
    jne %2
    cmp dword [%1 + PyObject.ob_ref_local], 2
    jne %2
    cmp dword [%1 + PyObject.ob_ref_shared], 0
    jne %2
    cmp qword [%1 + PyStrObject.ob_hash], -1
    jne %2
%endmacro

; Indices into main_sysflags (src/main.asm), one byte per field, in the order
; of sys.flags itself -- sys_module_init copies them across by index.
SF_DEBUG          equ 0
SF_INSPECT        equ 1
SF_INTERACTIVE    equ 2
SF_OPTIMIZE       equ 3
SF_DONT_WRITE_BC  equ 4
SF_NO_USER_SITE   equ 5
SF_NO_SITE        equ 6
SF_IGNORE_ENV     equ 7
SF_VERBOSE        equ 8
SF_BYTES_WARNING  equ 9
SF_QUIET          equ 10
SF_HASH_RANDOM    equ 11
SF_ISOLATED       equ 12
SF_DEV_MODE       equ 13
SF_UTF8_MODE      equ 14
SF_WARN_DEF_ENC   equ 15
SF_SAFE_PATH      equ 16
SYSFLAGS_COUNT    equ 17
