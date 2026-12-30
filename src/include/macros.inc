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
;    r14  = cached TOS Value in State-1 handlers (opcode_table_s1); free
;           callee-saved scratch in State-0 handlers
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
%include "interpstate.inc"
%include "helgrind.inc"
%include "sync.inc"
%include "value.inc"

; Named byte offsets into a Value[] argument vector (args[0]..args[15]).
; Enforced by lint.py (check_arg_slots) in place of raw [reg + 8*N] indexing.
ARG0  equ 0
ARG1  equ 8
ARG2  equ 16
ARG3  equ 24
ARG4  equ 32
ARG5  equ 40
ARG6  equ 48
ARG7  equ 56
ARG8  equ 64
ARG9  equ 72
ARG10 equ 80
ARG11 equ 88
ARG12 equ 96
ARG13 equ 104
ARG14 equ 112
ARG15 equ 120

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

; File-local function without prologue (not exported)
%macro DEF_FUNC_BARE_LOCAL 1
    static %1:function (%1 %+ .end - %1)
%1:
%endmacro

; File-local function with RBP frame (not exported).  `static` makes it a
; sized LOCAL FUNC symbol, so GDB, perf and the probes see its bounds.
%macro DEF_FUNC_LOCAL 1
    static %1:function (%1 %+ .end - %1)
%1:
    push rbp
    mov rbp, rsp
%endmacro

; File-local function with RBP frame + local space (not exported)
%macro DEF_FUNC_LOCAL 2
    static %1:function (%1 %+ .end - %1)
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
    section .text.unlikely progbits alloc exec nowrite align=16
    section .text.hot progbits alloc exec nowrite align=16
    section .text
%endmacro

; Initialize biased RC + mutex fields on a newly allocated heap PyObject*.
; Sets ob_ref_local = 1, ob_ref_shared = 0, ob_tid = ts_tid,
; ob_mutex = ts_mutex_init (0 biased, or OBJ_MUTEX_INFLATED when pre-inflated).
; Preserves ALL registers (flags untouched; no caller-saved clobber).
%macro INIT_OBJ_RC 1            ; %1 = reg holding PyObject*
    mov qword [%1 + PyObject.ob_ref_local], 1   ; ob_ref_local=1, ob_ref_shared=0
%ifidni %1, rax
    push rcx
    mov rcx, [gs:ThreadState.ts_tid]            ; low32=ts_tid, high32=ts_mutex_init
    mov [%1 + PyObject.ob_tid], rcx
    pop rcx
%else
    push rax
    mov rax, [gs:ThreadState.ts_tid]            ; low32=ts_tid, high32=ts_mutex_init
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
    mov %2, [gs:ThreadState.ts_tid]             ; low32=ts_tid, high32=ts_mutex_init
    mov [%1 + PyObject.ob_tid], %2
%endmacro

; Biased reference counting on a known non-NULL heap pointer (never an
; immediate).  The state machine itself is _RC_INC / _RC_DEC in value.inc.
%macro INCREF_OBJ 2             ; %1 = PyObject* reg, %2 = scratch 64-bit reg
    _RC_INC %1, %2, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc, 0
%endmacro

%macro INCREF_OBJ_VM 2          ; handler-only: uses pinned r15 (ThreadState*)
    _RC_INC %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc, 0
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

; DECREF family on a known non-NULL PyObject*.  The register forms borrow a
; scratch (rcx when the object is in rax, else rax) with push/pop, so they
; preserve every GPR on the owner-nonzero, immortal and sharded paths; the
; dealloc call on the owner-zero path clobbers caller-saved registers.
%macro _DECREF_PTR 4            ; %1 = PyObject* reg, %2 = extra RCF_*, %3 ts_tid addr, %4 ts_sharded_rc base
%ifidni %1, rax
    push rcx
    _RC_DEC %1, rcx, %3, %4, RCF_SAVED | (%2)
%else
    push rax
    _RC_DEC %1, rax, %3, %4, RCF_SAVED | (%2)
%endif
%endmacro

; DECREF for a register operand.  Preserves all GPRs on fast path; clobbers rdi and caller-saved regs on zero.
%macro DECREF_REG 1
    _DECREF_PTR %1, 0, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc
%endmacro

; Handler-only forms using pinned r15 (ThreadState*).
%macro DECREF_VM 1
    _DECREF_PTR %1, RCF_KEEPRDI, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc
%endmacro

%macro DECREF_REG_VM 1
    _DECREF_PTR %1, 0, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc
%endmacro

; Scratch-aware DECREF for a known non-NULL PyObject* (no push/pop on fast path).
; Clobbers %2 on fast path; clobbers rdi and caller-saved regs on zero dealloc.
%macro DECREF_OBJ 2             ; %1 = PyObject* reg, %2 = distinct 64-bit scratch
    _RC_DEC %1, %2, gs:ThreadState.ts_tid, gs:ThreadState.ts_sharded_rc, 0
%endmacro

%macro DECREF_OBJ_VM 2          ; handler-only: uses pinned r15 (ThreadState*)
    _RC_DEC %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc, 0
%endmacro

; Leaf-handler forms: publish disp_ip = [rbx - 2] on the cold dealloc paths
; only, so __del__ sees the exact instruction offset under lazy publication.
; Require r12 = PyFrame*, rbx = ip + 2.
%macro DECREF_OBJ_LEAF 2        ; %1 = PyObject* reg, %2 = distinct 64-bit scratch
    _RC_DEC %1, %2, r15 + ThreadState.ts_tid, r15 + ThreadState.ts_sharded_rc, RCF_LEAF
%endmacro

; Opcode dispatch - inline decode + jump (direct threading)
; Each DISPATCH site gets its own BTB entry for better branch prediction.
;
; The jump indexes opcode_table itself, by absolute address: the image is
; linked -no-pie, so the table base is a 32-bit displacement and the dispatch
; makes one load, not two.  `-t` / sys.settrace / -X dev hooks interpose by
; rewriting the 256 entries in place (eval_hooks_set, src/systrace.asm), so
; there is still no branch in the dispatch sequence.  These two macros are
; the only absolute memory references in the tree; lint's check_rel keeps
; every .asm file rip-relative.
%macro _DISPATCH_JMP 0          ; rax = opcode -> State-0 handler
    jmp [opcode_table + rax*8]
%endmacro

%macro _DISPATCH_JMP_S1 0       ; rax = opcode -> State-1 handler (r14 = TOS)
    jmp [opcode_table_s1 + rax*8]
%endmacro
;
; Lazy state publication: DISPATCH does NOT store PyFrame.disp_ip / .disp_sp.
; Pure leaf handlers and specialized fast paths skip both stores completely;
; eval_hook_thunk, CHECK_EVAL_SIGNALS, and non-leaf handlers publish them via
; PUBLISH_FRAME before any call, raise, or unwind (enforced by lint.py).
; _DISPATCH_AT bytes -- the dispatch body: fetch the instruction word that
; starts `bytes` past rbx (the CACHE words the handler consumed), step rbx past
; it, and jump.  Folding the skip into the loads saves the separate
; `add rbx, N` a handler with CACHE entries used to make.
%macro _DISPATCH_AT 1
%ifdef EXC_STRICT
    ; `make EXC_STRICT=1`: an instruction that ends with an exception still
    ; pending is a bug -- it either lost an error or left a stale one for
    ; ERR_PENDING / ERR_M1 to misread -- and this is where it stops.
    cmp qword [r15 + ThreadState.current_exception], 0
    je %%exc_strict_ok
    ud2
%%exc_strict_ok:
%endif
    movzx eax, byte [rbx + %1]    ; load opcode
    movzx ecx, byte [rbx + %1 + 1] ; load arg into ecx
    add rbx, %1 + 2                ; advance past CACHE and instruction word
    _DISPATCH_JMP
%endmacro

%macro DISPATCH 0
    _DISPATCH_AT 0
%endmacro

; DISPATCH_SKIP n -- DISPATCH after skipping n CACHE entries (2n bytes).
%macro DISPATCH_SKIP 1
    _DISPATCH_AT 2 * (%1)
%endmacro

; State-1 opcode dispatch (TOS cached in r14; memory stack holds deeper slots).
; When NO_STACK_CACHE is defined, spills r14 and dispatches in State 0 for A/B
; comparison.  When tracing hooks are active, every opcode_table_s1 entry is
; eval_s1_hook_thunk, which spills r14 before eval_hook_thunk.
%macro _DISPATCH_S1_AT 1
%ifdef NO_STACK_CACHE
    VPUSH r14
    _DISPATCH_AT %1
%else
%ifdef EXC_STRICT
    cmp qword [r15 + ThreadState.current_exception], 0
    je %%exc_strict_s1_ok
    ud2
%%exc_strict_s1_ok:
%endif
    movzx eax, byte [rbx + %1]    ; load opcode
    movzx ecx, byte [rbx + %1 + 1] ; load arg into ecx
    add rbx, %1 + 2                ; advance past CACHE and instruction word
    _DISPATCH_JMP_S1
%endif
%endmacro

%macro DISPATCH_S1 0
    _DISPATCH_S1_AT 0
%endmacro

; DISPATCH_S1_SKIP n -- DISPATCH_S1 after skipping n CACHE entries.
%macro DISPATCH_S1_SKIP 1
    _DISPATCH_S1_AT 2 * (%1)
%endmacro

; FRAME_INIT_TRANSIENT frame -- reset transient fields in a recycled PyFrame.
; The constructor supplies code, namespaces, locals and entry mode separately.
; eval_frame initializes disp_sp before the frame can run or unwind.
; Clobbers xmm0.
%macro FRAME_INIT_TRANSIENT 1
%if (PyFrame.stack_ptr != PyFrame.instr_ptr + 8) || (PyFrame.exc_state != PyFrame.disp_ip + 8) || (PyFrame.gen_owner != PyFrame.frame_obj + 8) || (PyFrame.mon_last_off != PyFrame.mon_last_line + 4)
    %error "FRAME_INIT_TRANSIENT expects contiguous PyFrame transient pairs"
%endif
    pxor xmm0, xmm0
    movdqu [%1 + PyFrame.instr_ptr], xmm0
    movdqu [%1 + PyFrame.disp_ip], xmm0
    movdqu [%1 + PyFrame.frame_obj], xmm0
    mov dword [%1 + PyFrame.exc_depth], 0
    mov qword [%1 + PyFrame.mon_last_line], -1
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

; PUBLISH_SP_VM -- republish the value stack top (r13) for the unwinder, from code that cannot be sure r12 is
; still the running frame: a helper with its own use of r12, or one reached
; from a handler through a call.  The running frame is found through
; ThreadState.eval_saved_r12, which is where the unwinder will look.  Every
; register and the flags' consumers are preserved; rsp moves by 8 and back.
; A handler that has not touched r12 writes [r12 + PyFrame.disp_sp] directly.
%macro PUBLISH_SP_VM 0
    push rax
    mov rax, [r15 + ThreadState.eval_saved_r12]
    mov [rax + PyFrame.disp_sp], r13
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

; Create a C string in .rodata and load its address.  The bracketed
; [section] primitive leaves __?SECT?__ alone, so expanding __?SECT?__
; afterwards returns to whatever section the caller was in (.text,
; .text.hot, a cold section) rather than forcing .text.
%macro CSTRING 2  ; %1 = register, %2 = string
    [section .rodata]
    %%str: db %2, 0
    __?SECT?__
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
    [section .rodata]
    %%str: db "__", CSTRING_DUNDER_STR, "__", 0
    __?SECT?__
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

; NORETURN_ALIGN -- first instruction of a helper that never returns but
; jumps to eval_exception_unwind (or of a path into one that never returns).  Such a helper is reached two ways: by
; `call` (rsp 8 off at entry, 16-aligned after the prologue) and by a
; handler's tail `jmp` (rsp ALIGNED at entry, 8 off after the prologue), so
; no frame size suits both.  Rounding rsp down makes every call it makes
; aligned either way; `leave` still restores rsp from rbp, and the unwinder
; reloads rsp from ThreadState.eval_base_rsp regardless.
%macro NORETURN_ALIGN 0
    and rsp, -16
%endmacro

%macro RAISE 2                  ; %1 = exception type symbol, %2 = message
    lea rdi, [rel %1]
    CSTRING rsi, %2
    call raise_exception
%endmacro

; A builtin that takes no keyword arguments refuses them the way CPython
; does.  kw_names_pending is CONSUMED either way: a builtin that leaves it
; set hands its caller's keywords to whatever call runs next.  The _TP_INIT
; form carries the carve-out CPython's generated constructors have: a class
; that overrides __init__ absorbs the keywords itself, so only the type itself
; and a subclass that has NOT overridden __init__ refuse them (rax holds the
; class being constructed).  %label is the function's error exit, which
; answers its `Fails:` value.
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
    extern set_exception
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

; The same, for a function whose argument count is checked for it.
%macro MODULE_ADD_FUNC_N 4      ; %1 = implementation, %2 = name, %3 = least, %4 = most
    sub rsp, 16
    lea rdi, [rel %1]
    lea rsi, [rel %2]
    mov edx, %3
    mov ecx, %4
    call builtin_func_new_checked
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
    extern none_singleton
    mov qword [r13], none_singleton
    add r13, 8
%endmacro

; Push True/False (immortal: no refcount write) from a 0/1 value.  Clobbers %1.
%macro VPUSH_BOOL 1             ; %1 = 0 (False) or 1 (True)
    test %1, %1
    jz %%false
    extern bool_true, bool_false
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
    extern none_singleton
    lea rax, [rel none_singleton]
%endmacro

; Return a constant bool (immortal).
%macro RET_TRUE 0
    extern bool_true
    lea rax, [rel bool_true]
%endmacro

%macro RET_FALSE 0
    extern bool_false
    lea rax, [rel bool_false]
%endmacro

; Return a bool Value from a 0/1 value already in rax (immortal).
%macro RET_BOOL_RAX 0
    extern bool_true, bool_false
    lea rdx, [rel bool_false]
    test rax, rax
    jz %%false
    lea rdx, [rel bool_true]
%%false:
    mov rax, rdx
%endmacro

; Compare a value against the None singleton; ZF is set when it is None.
%macro IS_NONE 1                ; %1 = Value reg
    extern none_singleton
    cmp %1, none_singleton
%endmacro

; Compare a 64-bit register (or qword [mem]) against a link-time symbol address
; as a 32-bit immediate (non-PIE binary below 2 GiB).  Sets flags like `cmp`.
%macro CMP_SYM 2                ; %1 = r64 or qword [mem], %2 = symbol
    cmp %1, %2
%endmacro

; Compare a type-pointer register against a PyTypeObject symbol.
%macro IS_TYPE 2                ; %1 = type reg, %2 = PyTypeObject symbol
    cmp %1, %2
%endmacro

; Compare an object header ob_type directly against a PyTypeObject symbol.
%macro IS_OBJ_TYPE 2            ; %1 = PyObject* reg, %2 = PyTypeObject symbol
    cmp qword [%1 + PyObject.ob_type], %2
%endmacro

; ZF when a type-pointer register holds the type of a builtin function or of a
; bound builtin method: builtin_function_or_method, or its subclass
; builtin_method.
%macro IS_BUILTIN_TYPE 1        ; %1 = type reg
    extern builtin_func_type
    extern builtin_method_type
    cmp %1, builtin_func_type
    je %%is
    cmp %1, builtin_method_type
%%is:
%endmacro

; Load the None singleton (immortal) into a register.  Clobbers only %1.
%macro LOAD_NONE 1              ; %1 = dest
    extern none_singleton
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
    extern none_singleton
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
    mov r11, [gs:ThreadState.interp]
    cmp rax, [r11 + InterpState.recursion_limit]
    jg %1
%endmacro

%macro C_RECURSION_LEAVE 0
    dec qword [gs:ThreadState.c_recursion_depth]
%endmacro

; GETSET_OF reg, label
; reg is a descriptor: go to label unless it is a getset, or a member over one
; (MD_ACCESSOR), whose getset replaces it.
%macro GETSET_OF 2
    extern getset_descr_type
    IS_OBJ_TYPE %1, getset_descr_type
    je %%have
    extern member_descr_type
    IS_OBJ_TYPE %1, member_descr_type
    jne %2
    cmp qword [%1 + PyMemberDescrObject.md_nullable], MD_ACCESSOR
    jne %2
    mov %1, [%1 + PyMemberDescrObject.md_offset]
%%have:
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
    test %1, INST_VALUES_TAG
    jz %%done
    push %2
    extern inst_values_to_dict_p
    call inst_values_to_dict_p
    pop %1
    jmp %%done
%%tail:
    INST_DICT_TAIL %1, %2
    mov %1, [%1]
%%done:
%endmacro

; LOAD_INST_WORD dst, inst, none_label
; As LOAD_INST_DICT, but leaves an instance's InstValues block a block: dst is
; a PyDictObject*, 0, or an InstValues* with INST_VALUES_TAG.
%macro LOAD_INST_WORD 3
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

; Can the value be part of a reference cycle?  CPython's
; _PyObject_GC_MAY_BE_TRACKED: an immediate cannot, nor an object whose type
; the collector does not follow, a static type, a plain object(), or a tuple
; that is itself untracked.  %1 = the value, %2 = scratch, %3 = label to take
; when it cannot.  The including file needs tuple_type and object_type.
%macro GC_SKIP_UNTRACKABLE 3
    V_TEST_PTR %1, %2
    ja %3
    mov %2, [%1 + PyObject.ob_type]
    test qword [%2 + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC | TYPE_FLAG_METATYPE
    jz %3
    GC_SKIP_STATIC_TYPE %1, %2, %3
    IS_TYPE %2, object_type
    je %3
    IS_TYPE %2, tuple_type
    jne %%may
    cmp qword [%1 - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    je %3
%%may:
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
    extern int_type, bool_type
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
;; INT_CMP_BIT / FLOAT_CMP_BIT -- eax = the outcome of the compare just made
;;
;; COMPARE_OP's oparg is (op << 4) | mask, where the mask has one bit per
;; outcome the operator calls true: 1 unordered, 2 less, 4 greater, 8 equal.
;; These leave the outcome's bit in eax, so `test eax, ecx` against the oparg
;; answers all six operators with no table and no decode of the operator.
;;
;; INT_CMP_BIT follows `cmp left, right` on two biased int immediates, whose
;; unsigned order is the integers' order.  FLOAT_CMP_BIT follows
;; `ucomisd left, right`, which reports unordered as CF = ZF = PF = 1.
;; mov and cmov leave the flags alone.  Clobbers edx.
;; ============================================================================
%macro INT_CMP_BIT 0
    mov eax, 8
    mov edx, 2
    cmovb eax, edx
    mov edx, 4
    cmova eax, edx
%endmacro

%macro FLOAT_CMP_BIT 0
    INT_CMP_BIT
    mov edx, 1
    cmovp eax, edx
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
    extern bool_true, bool_false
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
    V_TEST_PTR %2, r10
    ja %3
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
