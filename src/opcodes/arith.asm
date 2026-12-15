; opcodes/arith.asm - Arithmetic and comparison opcode handlers
;
; BINARY_OP and COMPARE_OP, the unary operators, and the specialized and fused
; int/float superinstructions the quickening pass emits in their place.
; binary_op_offsets lives here, next to the only handler that reads it.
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

extern str_type
extern int_is_integer
extern obj_is_true
extern bool_true
extern bool_false
extern int_type
extern float_type
extern float_number_methods
extern raise_exception
extern exc_TypeError_type
extern obj_decref
extern opcode_table

;; Stack layout constants for binary_op / compare_op generic paths.
;; After 4 pushes (32 bytes, 16-byte aligned):
BO_RIGHT equ 0
BO_LEFT  equ 8
; The pad, put to work: "the right slot was tried for a concat; if it declined,
; the left's sq_concat is still owed a turn" (.binop_try_dunder reads it).
BO_SEQFB equ 16
; The op index, pushed under the operands for the error path at the end.
BO_OP    equ 24
BO_SIZE  equ 32
; op_compare_op shares BO_RIGHT (0) and BO_LEFT (8), with CO_EXC (the
; exception pending on entry) and CO_OP (comparison op 0..5) under them (32 bytes total).
CO_EXC   equ 16
CO_OP    equ 24
CO_SIZE  equ 32

; Did the comparison just RAISE, or merely decline?
;
; tp_richcompare and dunder_call_2 both report "no opinion" by returning a
; NULL Value, and a raise arrives as the same NULL.  op_compare_op told the
; two apart by not asking, so every exception out of a user __eq__ was
; swallowed and the answer came from the identity fallback: `a == b` was False
; and `a == a` was True where CPython raises, and the ordering operators
; reported "'<' not supported between instances of ..." instead of whatever
; had been raised.  The exception was never cleared either, so it resurfaced
; at interpreter shutdown.
;
; A frame may already be handling an exception -- inside an `except` block it
; is -- so "is anything pending now" is not the question; "is the pending one
; different from the one that was pending before the call" is.  This is
; EXC_RAISED_SINCE's rule; the macro itself cannot be used here because it
; pushes a scratch register, and every operand in this handler is addressed
; through rsp.
;
; %1 = bytes pushed above the four-word base at this point
; %2 = where to go when it really was a decline
;
; rax is the scratch: every path that reaches this had a zero Value, so
; V_UNPACK left rax and edx both zero.  edx is left alone -- the decline paths
; read it.
%macro CMP_DECLINED_OR_RAISED 2
    mov rax, [r15 + ThreadState.current_exception]
    test rax, rax
    jz %2
    cmp rax, [rsp + %1 + CO_EXC]
    je %2
%if %1 != 0
    add rsp, %1
%endif
    jmp .cmp_raised
%endmacro

; A dunder that answers the NotImplemented singleton is DECLINING, exactly as
; a slot declines with a NULL Value -- the protocol is supposed to move on to
; the reflected form and then to TypeError.  All three dunder calls below
; handed it back as the result instead, so `B() + C()` for a B whose __add__
; returns NotImplemented printed NotImplemented rather than calling C.__radd__.
; (rax, edx) hold the returned Value; r9 holds the op code and does not
; survive obj_decref.
%macro DUNDER_NULL_RAISED 0
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .binop_subclass_raised
%endmacro

%macro BINOP_DECLINED 1         ; %1 = where to go when it declined
    extern notimpl_singleton
    lea rcx, [rel notimpl_singleton]
    cmp rax, rcx
    jne %%kept
    push r9
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop r9
    jmp %1
%%kept:
%endmacro

section .text.hot

;; ============================================================================
;; op_binary_op - Perform a binary operation
;;
;; ecx = NB_* argument (operation selector)
;; Pops right (b) then left (a), dispatches through type's tp_as_number.
;; Followed by 1 CACHE entry (2 bytes) that must be skipped.
;; ============================================================================
;; ============================================================================
;; binop_is_number(rdi = Value) -> eax 0/1
;; True for the types float arithmetic may coerce with: int/float immediates,
;; heap ints, bools, and int/float subclasses.  Shared with float_binop_accepts.
;; ============================================================================
DEF_FUNC_BARE binop_is_number
    extern float_binop_accepts
    jmp float_binop_accepts
END_FUNC binop_is_number


;; ============================================================================
;; binop_left_wrapper(rdi = left Value, edx = op index 0..25)
;;   -> rax = the slots.asm binary wrapper the LEFT operand's type holds for
;;      this op, or 0
;;
;; Clobbers rax, rcx and rdx only: op_binary_op keeps the slot offset in r8
;; and the op index in r9 across the call.
;; ============================================================================
extern slot_binop_wrappers
DEF_FUNC_BARE binop_left_wrapper
    V_TEST_PTR rdi, rax
    ja .blw_no
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz .blw_no
    mov ecx, edx
    lea rdx, [rel binary_op_offsets]
    mov rdx, [rdx + rcx*8]
    mov rax, [rax + rdx]        ; the function this type holds for the op
    test rax, rax
    jz .blw_no
    lea rdx, [rel slot_binop_wrappers]
    cmp rax, [rdx + rcx*8]
    jne .blw_no
    ret
.blw_no:
    xor eax, eax
    ret
END_FUNC binop_left_wrapper

;; ============================================================================
;; binop_subclass_first(rdi = left Value, rsi = right Value,
;;                      r8 = the byte offset into PyNumberMethods,
;;                      r9 = the reflected dunder's C string, or 0)
;;   -> rax = a result VALUE with ecx = 1, ecx = 0 to carry on,
;;      or ecx = 2 when the reflected call raised
;; ============================================================================
BSF_LEFT  equ 8
BSF_RIGHT equ 16
BSF_LTYPE equ 24
BSF_RTYPE equ 32
BSF_RNAME equ 40
BSF_LMETH equ 48
BSF_EXC   equ 56
BSF_FRAME equ 64            ; + 0 pushes = 64
extern eval_exception_unwind
DEF_FUNC_LOCAL binop_subclass_first, BSF_FRAME
    mov [rbp - BSF_LEFT], rdi
    mov [rbp - BSF_RIGHT], rsi
    mov [rbp - BSF_RNAME], r9
    test r9, r9
    jz .bsf_no                  ; no reflected form for this operator

    call binop_type_of
    test rax, rax
    jz .bsf_no
    mov [rbp - BSF_LTYPE], rax
    mov rdi, [rbp - BSF_RIGHT]
    call binop_type_of
    test rax, rax
    jz .bsf_no
    mov [rbp - BSF_RTYPE], rax
    cmp rax, [rbp - BSF_LTYPE]
    je .bsf_no                  ; same type: nothing to prefer

    mov rdi, [rbp - BSF_RTYPE]
    mov rsi, [rbp - BSF_LTYPE]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .bsf_no                  ; and a PROPER one, the equality above having
                                ; excluded the other case

    ; method_is_overloaded: the right type must define the reflected name,
    ; and not merely inherit the left type's.
    mov rdi, [rbp - BSF_RTYPE]
    mov rsi, [rbp - BSF_RNAME]
    extern dunder_lookup
    call dunder_lookup
    test rax, rax               ; owned Value; 0 is the miss
    jz .bsf_no
    mov [rbp - BSF_LMETH], rax
    mov rdi, [rbp - BSF_LTYPE]
    mov rsi, [rbp - BSF_RNAME]
    call dunder_lookup
    mov r8, rax
    mov r9, [rbp - BSF_LMETH]
    push r8
    push r9
    DECREF_V r8, rcx
    mov rdi, [rsp]
    DECREF_V rdi, rcx
    pop r9
    pop r8
    test r8, r8
    jz .bsf_call                ; only the right type defines it
    cmp r8, r9
    je .bsf_no                  ; the same object: inherited, not overridden

.bsf_call:
    DUNDER_EXC_SAVE [rbp - BSF_EXC]
    mov rdi, [rbp - BSF_RIGHT]
    mov rsi, [rbp - BSF_LEFT]
    mov rdx, [rbp - BSF_RNAME]
    extern dunder_call_2
    call dunder_call_2          ; err: 0, absent or raised, goes to .bsf_none_or_raised
    test rax, rax
    jz .bsf_none_or_raised

    extern notimpl_singleton
    CMP_SYM rax, notimpl_singleton
    je .bsf_drop_notimpl
    mov ecx, 1
    leave
    ret

.bsf_drop_notimpl:
    mov rdi, rax                ; dunder_call_2 hands back an owned reference
    call obj_decref
.bsf_no:
    xor eax, eax
    xor ecx, ecx
    leave
    ret

.bsf_none_or_raised:
    EXC_RAISED_SINCE [rbp - BSF_EXC], rcx, .bsf_raised
    xor eax, eax
    xor ecx, ecx
    leave
    ret
.bsf_raised:
    xor eax, eax
    mov ecx, 2
    leave
    ret
END_FUNC binop_subclass_first

;; ============================================================================
;; binop_type_of(rdi = Value) -> rax = the PyTypeObject*, or 0
;; ============================================================================
DEF_FUNC_LOCAL binop_type_of
    V_IS_INT rdi, rax
    jae .bto_int
    V_IS_FLOAT rdi, rax
    jb .bto_float
    V_TEST_PTR rdi, rax
    ja .bto_no
    mov rax, [rdi + PyObject.ob_type]
    leave
    ret
.bto_int:
    lea rax, [rel int_type]
    leave
    ret
.bto_float:
    lea rax, [rel float_type]
    leave
    ret
.bto_no:
    xor eax, eax
    leave
    ret
END_FUNC binop_type_of

;; ============================================================================
;; cmp_subclass_first(rdi = left Value, rsi = right Value,
;;                    edx = the comparison op)
;;   -> rax = a result VALUE with edx = 1, edx = 0 to carry on,
;;      or edx = 2 when the reflected comparison raised
;; ============================================================================
CSF_LEFT  equ 8
CSF_RIGHT equ 16
CSF_LTYPE equ 24
CSF_RTYPE equ 32
CSF_OP    equ 40
CSF_EXC   equ 48
CSF_FRAME equ 64            ; + 0 pushes = 64
DEF_FUNC_LOCAL cmp_subclass_first, CSF_FRAME
    mov [rbp - CSF_LEFT], rdi
    mov [rbp - CSF_RIGHT], rsi
    mov [rbp - CSF_OP], rdx

    ; A pointer on the right is the only shape that can be a subclass of
    ; anything: an immediate names a static type, and no static type here is
    ; a proper subclass of another.
    V_TEST_PTR rsi, rax
    ja .csf_no

    call binop_type_of
    test rax, rax
    jz .csf_no
    mov [rbp - CSF_LTYPE], rax
    mov rdi, [rbp - CSF_RIGHT]
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - CSF_RTYPE], rax
    cmp rax, [rbp - CSF_LTYPE]
    je .csf_no

    mov rdi, [rbp - CSF_RTYPE]
    mov rsi, [rbp - CSF_LTYPE]
    call type_is_subtype
    test eax, eax
    jz .csf_no

    ; It has to be able to answer: a heaptype with the comparison dunder, or
    ; a type with a tp_richcompare of its own.
    mov rax, [rbp - CSF_RTYPE]
    mov rcx, [rax + PyTypeObject.tp_richcompare]
    test rcx, rcx
    jnz .csf_slot

    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .csf_no
    ; The dunder, with the op swapped: LT<->GT, LE<->GE, EQ and NE their own.
    DUNDER_EXC_SAVE [rbp - CSF_EXC]
    mov rax, [rbp - CSF_OP]
    lea rcx, [rel cmp_swap_table_shared]
    mov eax, [rcx + rax*4]
    extern cmp_dunder_table
    lea rcx, [rel cmp_dunder_table]
    mov rdx, [rcx + rax*8]
    test rdx, rdx
    jz .csf_no
    mov rdi, [rbp - CSF_RIGHT]
    mov rsi, [rbp - CSF_LEFT]
    call dunder_call_2          ; err: 0, absent or raised, goes to .csf_none_or_raised
    test rax, rax
    jz .csf_none_or_raised
    CMP_SYM rax, notimpl_singleton
    je .csf_drop_notimpl
    mov edx, 1
    leave
    ret

.csf_slot:
    ; tp_richcompare(right Value, left Value, swapped_op)
    DUNDER_EXC_SAVE [rbp - CSF_EXC]
    mov rax, [rbp - CSF_OP]
    lea rdx, [rel cmp_swap_table_shared]
    mov edx, [rdx + rax*4]
    mov rdi, [rbp - CSF_RIGHT]
    mov rsi, [rbp - CSF_LEFT]
    mov rax, [rbp - CSF_RTYPE]
    mov rax, [rax + PyTypeObject.tp_richcompare]
    call rax
    test rax, rax
    jz .csf_slot_none_or_raised
    CMP_SYM rax, notimpl_singleton
    je .csf_drop_notimpl
    mov edx, 1
    leave
    ret

.csf_slot_none_or_raised:
    EXC_RAISED_SINCE [rbp - CSF_EXC], rcx, .csf_raised
    xor eax, eax
    mov edx, 3                  ; right tp_richcompare ran and declined
    leave
    ret

.csf_drop_notimpl:
    mov rdi, rax
    call obj_decref
    xor eax, eax
    mov edx, 3                  ; right ran and returned NotImplemented
    leave
    ret
.csf_no:
    xor eax, eax
    xor edx, edx
    leave
    ret

.csf_none_or_raised:
    EXC_RAISED_SINCE [rbp - CSF_EXC], rcx, .csf_raised
    xor eax, eax
    xor edx, edx
    leave
    ret
.csf_raised:
    xor eax, eax
    mov edx, 2
    leave
    ret
END_FUNC cmp_subclass_first

section .rodata
align 4
; LT<->GT, LE<->GE, EQ and NE their own; the same permutation op_compare_op's
; own reflected arm uses, hoisted so both can name it.
cmp_swap_table_shared:
    dd PY_GT, PY_GE, PY_EQ, PY_NE, PY_LT, PY_LE
; Per-op fused compare-and-branch tables indexed by PY_LT..PY_GE (0..5).
int_cmp_jf_ops:
    db OP_COMPARE_OP_INT_JUMP_AE, OP_COMPARE_OP_INT_JUMP_A
    db OP_COMPARE_OP_INT_JUMP_NE, OP_COMPARE_OP_INT_JUMP_E
    db OP_COMPARE_OP_INT_JUMP_BE, OP_COMPARE_OP_INT_JUMP_B
int_cmp_jt_ops:
    db OP_COMPARE_OP_INT_JUMP_B,  OP_COMPARE_OP_INT_JUMP_BE
    db OP_COMPARE_OP_INT_JUMP_E,  OP_COMPARE_OP_INT_JUMP_NE
    db OP_COMPARE_OP_INT_JUMP_A,  OP_COMPARE_OP_INT_JUMP_AE
float_cmp_jf_ops:
    db OP_COMPARE_OP_FLOAT_LT_JF, OP_COMPARE_OP_FLOAT_LE_JF
    db OP_COMPARE_OP_FLOAT_NE_JT, OP_COMPARE_OP_FLOAT_EQ_JT
    db OP_COMPARE_OP_FLOAT_GT_JF, OP_COMPARE_OP_FLOAT_GE_JF
float_cmp_jt_ops:
    db OP_COMPARE_OP_FLOAT_LT_JT, OP_COMPARE_OP_FLOAT_LE_JT
    db OP_COMPARE_OP_FLOAT_EQ_JT, OP_COMPARE_OP_FLOAT_NE_JT
    db OP_COMPARE_OP_FLOAT_GT_JT, OP_COMPARE_OP_FLOAT_GE_JT
section .text.hot

;; op_binary_op(ecx=nb_op, stack: left, right) -> DISPATCH (pushes result; skips 2B cache)
DEF_FUNC_BARE op_binary_op
    PUBLISH_FRAME
    ; ecx = NB_* op code
    VPOP rsi                    ; rsi = right Value (b)
    VPOP rdi                    ; rdi = left Value (a)

    ; Bools are heap singletons shaped like PyIntObject, so they arrive as
    ; heap ptr and the ordinary int path handles them -- no tag rewriting.

    ; Fast path: SmallInt add (NB_ADD=0, NB_INPLACE_ADD=13)
    test ecx, ecx                   ; NB_ADD
    je .binop_try_smallint_add
    cmp ecx, 13                ; NB_INPLACE_ADD
    je .binop_try_smallint_add

    ; Fast path: SmallInt subtract (NB_SUBTRACT=10, NB_INPLACE_SUBTRACT=23)
    cmp ecx, 10                ; NB_SUBTRACT
    je .binop_try_smallint_sub
    cmp ecx, 23                ; NB_INPLACE_SUBTRACT
    je .binop_try_smallint_sub

    ; Fast path: SmallInt multiply (NB_MULTIPLY=5, NB_INPLACE_MULTIPLY=18)
    cmp ecx, 5                 ; NB_MULTIPLY
    je .binop_try_smallint_mul
    cmp ecx, 18                ; NB_INPLACE_MULTIPLY
    je .binop_try_smallint_mul

    ; Fast path: float truediv (NB_TRUE_DIVIDE=11, NB_INPLACE_TRUE_DIVIDE=24)
    cmp ecx, 11                ; NB_TRUE_DIVIDE
    je .binop_try_float_truediv
    cmp ecx, 24                ; NB_INPLACE_TRUE_DIVIDE
    je .binop_try_float_truediv

    ; Fast path: SmallInt floor divide (NB_FLOOR_DIVIDE=2, NB_INPLACE_FLOOR_DIVIDE=15)
    cmp ecx, 2                 ; NB_FLOOR_DIVIDE
    je .binop_try_smallint_fdiv
    cmp ecx, 15                ; NB_INPLACE_FLOOR_DIVIDE
    je .binop_try_smallint_fdiv

    ; Fast path: SmallInt remainder (NB_REMAINDER=6, NB_INPLACE_REMAINDER=19).
    ; This was not in the ladder at all, so `i % 7` went straight to the
    ; generic protocol and reached int_mod's own int64 arm three calls deep.
    cmp ecx, 6                 ; NB_REMAINDER
    je .binop_try_smallint_mod
    cmp ecx, 19                ; NB_INPLACE_REMAINDER
    je .binop_try_smallint_mod

    ; Fast path: SmallInt bitwise.  int_and/int_or/int_xor have had int64 arms
    ; all along; they were just reached through the whole generic protocol.
    cmp ecx, 1                 ; NB_AND
    je .binop_try_smallint_and
    cmp ecx, 14                ; NB_INPLACE_AND
    je .binop_try_smallint_and
    cmp ecx, 7                 ; NB_OR
    je .binop_try_smallint_or
    cmp ecx, 20                ; NB_INPLACE_OR
    je .binop_try_smallint_or
    cmp ecx, 12                ; NB_XOR
    je .binop_try_smallint_xor
    cmp ecx, 25                ; NB_INPLACE_XOR
    je .binop_try_smallint_xor

    ; Fast path: SmallInt shifts and power.  int_lshift, int_rshift and
    ; int_power grew int64 arms of their own, but reaching them still cost the
    ; whole generic protocol -- 45% of a shift loop and 33% of a power loop
    ; went on getting there.
    cmp ecx, 3                 ; NB_LSHIFT
    je .binop_try_smallint_lshift
    cmp ecx, 16                ; NB_INPLACE_LSHIFT
    je .binop_try_smallint_lshift
    cmp ecx, 9                 ; NB_RSHIFT
    je .binop_try_smallint_rshift
    cmp ecx, 22                ; NB_INPLACE_RSHIFT
    je .binop_try_smallint_rshift
    cmp ecx, 8                 ; NB_POWER
    je .binop_try_smallint_pow
    cmp ecx, 21                ; NB_INPLACE_POWER
    je .binop_try_smallint_pow

    ; Everything the ladder did not match -- matrix multiply -- is the
    ; generic protocol's.  This jump is load-bearing: the arms below sit
    ; between here and .binop_generic, so falling through reaches the AND arm
    ; and `i << 3` quietly computed `i & 3`.
    jmp .binop_generic

;; ============================================================================
;; The bitwise and remainder arms of op_binary_op.
;;
;; AND, OR and XOR of two immediates cannot leave the immediate range: a value
;; in [-2^50, 2^50) has bits 50..63 all equal to its sign bit, and a bitwise op
;; on two such values leaves those bits uniform too.  So there is no overflow
;; case to fall out of -- unlike add, subtract and multiply.
;; ============================================================================
.binop_try_smallint_and:
    V_IS_INT rdi, r10
    jb .binop_generic
    V_IS_INT rsi, r10
    jb .binop_generic
    mov rax, rdi
    V_TO_I64 rax
    mov r11, rsi
    V_TO_I64 r11
    and rax, r11
    mov byte [rbx - 2], OP_BINARY_OP_AND_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_smallint_or:
    V_IS_INT rdi, r10
    jb .binop_generic
    V_IS_INT rsi, r10
    jb .binop_generic
    mov rax, rdi
    V_TO_I64 rax
    mov r11, rsi
    V_TO_I64 r11
    or rax, r11
    mov byte [rbx - 2], OP_BINARY_OP_OR_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_smallint_xor:
    V_IS_INT rdi, r10
    jb .binop_generic
    V_IS_INT rsi, r10
    jb .binop_generic
    mov rax, rdi
    V_TO_I64 rax
    mov r11, rsi
    V_TO_I64 r11
    xor rax, r11
    mov byte [rbx - 2], OP_BINARY_OP_XOR_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_smallint_mod:
    V_IS_INT rdi, r10
    jb .binop_generic
    V_IS_INT rsi, r10
    jb .binop_generic
    mov r11, rsi
    V_TO_I64 r11
    test r11, r11
    jz .binop_generic          ; zero divisor: the generic path raises
    mov rax, rdi
    V_TO_I64 rax
    cqo
    idiv r11                   ; rdx = remainder, carrying the DIVIDEND's sign
    ; Python's % takes the sign of the DIVISOR, C's takes the dividend's, so
    ; a remainder that disagrees with the divisor gets the divisor added.  The
    ; result's magnitude is below the divisor's, so it stays an immediate.
    test rdx, rdx
    jz .binop_mod_done
    mov r10, rdx
    xor r10, r11
    jns .binop_mod_done        ; signs already agree
    add rdx, r11
.binop_mod_done:
    mov rax, rdx
    mov byte [rbx - 2], OP_BINARY_OP_REMAINDER_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
;; ============================================================================
;; The shift and power arms of op_binary_op.
;;
;; Each declines to the generic path rather than specializing when the answer
;; would not fit an immediate, so a site that overflows once stays generic
;; instead of rewriting itself into an opcode that must immediately deopt.
;; ============================================================================
.binop_try_smallint_lshift:
    V_IS_INT rdi, r10
    jb .binop_generic
    V_IS_INT rsi, r10
    jb .binop_generic
    mov r11, rsi
    V_TO_I64 r11
    cmp r11, V_INT_SHIFT + 1
    jae .binop_generic         ; unsigned: catches a negative count, which
                               ; raises, and any count that cannot fit
    mov r10, rcx               ; the op index, which cl is about to take
    mov rcx, r11
    mov rax, rdi
    V_TO_I64 rax
    mov r8, rax
    shl rax, cl
    mov rdx, rax
    sar rdx, cl                ; bits that fell off the top do not come back,
                               ; and `sar` brings a negative one back too
    mov rcx, r10               ; restore before any exit
    cmp rdx, r8
    jne .binop_generic
    mov rdx, rax
    sar rdx, V_INT_SHIFT
    inc rdx
    cmp rdx, 2
    jae .binop_generic         ; fits an int64 but not an immediate
    mov byte [rbx - 2], OP_BINARY_OP_LSHIFT_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_smallint_rshift:
    V_IS_INT rdi, r10
    jb .binop_generic
    V_IS_INT rsi, r10
    jb .binop_generic
    mov r11, rsi
    V_TO_I64 r11
    cmp r11, 64
    jae .binop_generic         ; a negative count raises; 64 and up answer
                               ; 0 or -1, which GMP settles rarely enough
    mov r10, rcx
    mov rcx, r11
    mov rax, rdi
    V_TO_I64 rax
    sar rax, cl                ; already floors, which is what Python wants
    mov rcx, r10
    ; |result| <= |left| < 2^50, so it is always an immediate.
    mov byte [rbx - 2], OP_BINARY_OP_RSHIFT_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_smallint_pow:
    V_IS_INT rdi, r10
    jb .binop_generic
    V_IS_INT rsi, r10
    jb .binop_generic
    mov r11, rsi
    V_TO_I64 r11
    test r11, r11
    js .binop_generic          ; a negative exponent answers a float
    cmp r11, 64
    jae .binop_generic         ; any base but 0 and +-1 overflows long before
    ; Repeated squaring, checked at every step.
    mov eax, 1                 ; the running result
    mov r10, rdi               ; b, the running square
    V_TO_I64 r10
.binop_pow_loop:
    test r11, r11
    jz .binop_pow_fits
    test r11b, 1
    jz .binop_pow_square
    imul rax, r10
    jo .binop_generic
.binop_pow_square:
    shr r11, 1
    jz .binop_pow_fits
    imul r10, r10
    jo .binop_generic
    jmp .binop_pow_loop
.binop_pow_fits:
    mov rdx, rax
    sar rdx, V_INT_SHIFT
    inc rdx
    cmp rdx, 2
    jae .binop_generic
    mov byte [rbx - 2], OP_BINARY_OP_POWER_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_smallint_truediv:
    ; Reached only from .binop_try_float_truediv, which has already
    ; established that both operands are integer immediates.
    mov r11, rsi
    V_TO_I64 r11
    test r11, r11
    jz .binop_generic          ; zero divisor: the generic path raises
    mov rax, rdi
    V_TO_I64 rax
    cvtsi2sd xmm0, rax
    cvtsi2sd xmm1, r11
    divsd xmm0, xmm1
    movq rax, xmm0
    mov byte [rbx - 2], OP_BINARY_OP_TRUEDIV_INT
    VPUSH_FLOAT rax, rcx
    DISPATCH_SKIP 1
.binop_generic:
    ; Save operands (Values) for DECREF after call (32 bytes, 16-byte aligned)
    push rcx                   ; [rsp + BO_OP] = op index
    push 0                     ; [rsp + BO_SEQFB] = seq fallback flag
    push rdi                   ; [rsp + BO_LEFT] = left Value
    push rsi                   ; [rsp + BO_RIGHT] = right Value

    ; Two EXACT ints -- an immediate, or a heap object whose type is int
    ; itself -- have nothing to ask the generic protocol: no heaptype wrapper,
    ; no subclass-first rule, no float coercion and no sequence repeat can
    ; apply, and int has no in-place slots, so nb_i<op> is nb_<op>.  The
    ; protocol below cost more than the arithmetic for every operand past
    ; +-2^50, which is where every 64-bit hash, mask and counter lives.
    V_EXACT_INT_OR rdi, rax, .binop_generic_slow
    V_EXACT_INT_OR rsi, rax, .binop_generic_slow
    mov r9d, ecx
    cmp ecx, 13
    jb .binop_exact_base
    sub ecx, 13
.binop_exact_base:
    lea rax, [rel binary_op_offsets]
    mov r8, [rax + rcx*8]
    extern int_number_methods
    lea rax, [rel int_number_methods]
    mov rax, [rax + r8]
    mov ecx, r9d
    test rax, rax
    jnz .binop_have_method
.binop_generic_slow:

    ; Look up offset in binary_op_offsets table
    lea rax, [rel binary_op_offsets]
    mov r8, [rax + rcx*8]      ; r8 = offset into PyNumberMethods
    mov r9d, ecx               ; r9d = binary op code

    ; A heaptype that overrides this operator carries the slots.asm wrapper
    ; for it, and for a LEFT operand that wrapper is the whole answer.
    mov rdi, [rsp + BO_LEFT]
    mov edx, r9d
    call binop_left_wrapper
    test rax, rax
    jz .binop_check_subclass_first
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    jmp .binop_have_method

.binop_check_subclass_first:
    ; When the right operand's type is a proper subclass of the left's and
    ; overrides the reflected operator, the right side goes first.
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    mov r10, r8                 ; the slot offset; the call clobbers r8
    push r9
    push r10
    mov eax, r9d
    cmp eax, 13
    jl .binop_bsf_ridx
    sub eax, 13
.binop_bsf_ridx:
    extern binop_rdunder_table
    lea r9, [rel binop_rdunder_table]
    mov r9, [r9 + rax*8]
    mov r8, r10
    call binop_subclass_first
    mov r11d, ecx
    pop r10
    pop r9
    mov r8, r10
    test r11d, r11d
    jz .binop_no_left_wrapper
    cmp r11d, 2
    je .binop_subclass_raised
    jmp .binop_have_result
.binop_subclass_raised:
    add rsp, BO_SIZE
    jmp eval_exception_unwind
.binop_no_left_wrapper:

    ; Float coercion: if either operand is a float immediate AND the other
    ; operand is accepted by float arithmetic, use float_number_methods.
    mov rdi, [rsp + BO_LEFT]
    V_IS_FLOAT rdi, rax
    jae .binop_check_right_float
    mov rdi, [rsp + BO_RIGHT]
    call binop_is_number
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test eax, eax
    jz .no_float_coerce
    jmp .use_float_methods

.binop_check_right_float:
    mov rsi, [rsp + BO_RIGHT]
    V_IS_FLOAT rsi, rax
    jae .no_float_coerce
    mov rdi, [rsp + BO_LEFT]
    call binop_is_number
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test eax, eax
    jz .no_float_coerce
    jmp .use_float_methods

.no_float_coerce:
    ; For NB_MULTIPLY (5/18): an integer on one side and a sequence on the
    ; other means sq_repeat -- 3 * "ab", 3 * [1,2].
    mov rdi, [rsp + BO_LEFT]
    call int_is_integer
    mov r9d, [rsp + BO_OP]
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test eax, eax
    jz .binop_not_int_left
    ; Left is an integer — check if right has sequence methods
    cmp r9d, 5              ; NB_MULTIPLY
    je .binop_try_right_seq
    cmp r9d, 18             ; NB_INPLACE_MULTIPLY
    jne .binop_left_type
    ; An int subclass overriding __mul__ (without __imul__) falls back to its
    ; __mul__ before right's sq_repeat.
    mov edx, 5
    call binop_left_wrapper
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test rax, rax
    jnz .binop_left_type

.binop_try_right_seq:
    ; Check right operand's tp_as_sequence->sq_repeat
    V_TEST_PTR rsi, rax
    ja .binop_left_type
    mov rax, [rsi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .binop_left_type
    mov rax, [rax + PySequenceMethods.sq_repeat]
    test rax, rax
    jz .binop_left_type
    ; Call sq_repeat(right=sequence Value, left=count Value): swap args
    xchg rdi, rsi
    call rax
    ERR_PENDING_JUMP
    test rax, rax               ; NULL Value = NotImplemented
    jz .binop_try_dunder
    jmp .binop_have_result

.binop_not_int_left:
    ; A float immediate has no ob_type to read but does have slots.
    V_IS_FLOAT rdi, rax
    jb .binop_left_type
    V_TEST_PTR rdi, rax
    ja .binop_no_method
    ; Check if left has sq_repeat and right is int (e.g. tuple*3, list*3)
    ; Only for NB_MULTIPLY, not INPLACE (imul uses nb_imul/sq_inplace_repeat)
    cmp r9d, 5              ; NB_MULTIPLY
    je .binop_try_left_seq
    jmp .binop_left_seq_done
.binop_try_left_seq:
    mov rdi, [rsp + BO_RIGHT]
    call int_is_integer
    mov r9d, [rsp + BO_OP]
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test eax, eax
    jz .binop_left_seq_done
    ; An int subclass on the right overriding __mul__/__rmul__ gets its
    ; reflected turn before left's sq_repeat.
    mov rdi, rsi
    mov edx, 5
    call binop_left_wrapper
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test rax, rax
    jnz .binop_left_seq_done
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .binop_left_seq_done
    mov rax, [rax + PySequenceMethods.sq_repeat]
    test rax, rax
    jz .binop_left_seq_done
    ; Call sq_repeat(left=sequence Value, right=count Value)
    call rax
    ERR_PENDING_JUMP
    test rax, rax               ; NULL Value = NotImplemented
    jz .binop_try_dunder
    jmp .binop_have_result
.binop_left_seq_done:
    mov rax, [rdi + PyObject.ob_type]
    jmp .binop_have_type
.binop_left_type:
    ; Get type's tp_as_number method table from left operand Value
    V_IS_INT rdi, rax
    jae .binop_smallint_type
    V_IS_FLOAT rdi, rax
    jb .binop_float_type
    V_TEST_PTR rdi, rax
    ja .binop_no_method
    mov rax, [rdi + PyObject.ob_type]
    jmp .binop_have_type
.binop_smallint_type:
    lea rax, [rel int_type]
    jmp .binop_have_type
.binop_float_type:
    lea rax, [rel float_type]
.binop_have_type:
    push rax                   ; save type ptr for sq fallback
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jnz .binop_have_number
    pop rax                    ; restore type ptr
    jmp .binop_try_seq_fallback
.binop_have_number:
    mov rcx, [rax + r8]
    test rcx, rcx
    jnz .binop_number_ok
    cmp qword [rsp], 0
    je .binop_number_ok
    mov rcx, [rsp]
    cmp qword [rcx + PyTypeObject.tp_as_sequence], 0
    je .binop_number_ok
    test r9d, r9d                   ; NB_ADD
    je .binop_seq_from_stack
    cmp r9d, 5                  ; NB_MULTIPLY
    je .binop_seq_from_stack
    cmp r9d, 13                 ; NB_INPLACE_ADD
    je .binop_seq_iadd_check
    cmp r9d, 18                 ; NB_INPLACE_MULTIPLY
    jne .binop_number_ok
    ; NB_INPLACE_MULTIPLY: if left defines nb_multiply (e.g. a sequence subclass
    ; overriding __mul__), fall back to nb_multiply before sq_inplace_repeat.
    cmp qword [rax + PyNumberMethods.nb_multiply], 0
    jne .binop_number_ok
    jmp .binop_seq_from_stack
.binop_seq_iadd_check:
    ; NB_INPLACE_ADD: keep inherited sq_inplace_concat (e.g. list.__iadd__);
    ; otherwise if left defines nb_add (e.g. str/tuple/bytes subclass overriding
    ; __add__), fall back to nb_add before sq_concat.
    mov rdx, [rcx + PyTypeObject.tp_as_sequence]
    cmp qword [rdx + PySequenceMethods.sq_inplace_concat], 0
    jnz .binop_seq_from_stack
    cmp qword [rax + PyNumberMethods.nb_add], 0
    jne .binop_number_ok
.binop_seq_from_stack:
    pop rax                    ; the type, for the sequence fallback
    jmp .binop_try_seq_fallback
.binop_number_ok:
    add rsp, 8                 ; discard saved type ptr
    jmp .binop_call_method

.use_float_methods:
    lea rax, [rel float_number_methods]

.binop_call_method:
    ; Get the specific method function pointer
    mov rax, [rax + r8]
    test rax, rax
    jnz .binop_have_method

    ; If inplace slot was NULL, fall back to non-inplace slot
    cmp r9d, 13
    jl .binop_try_right_slot

    ; For a HEAPTYPE, if the base non-inplace op is handled by a slot wrapper
    ; (e.g. a str/list/int subclass overriding __add__ or __mul__ without
    ; __iadd__/__imul__), call that nb_* slot directly (bypassing float
    ; coercion, matching line 759 and CPython's binary_iop1 -> binary_op1).
    ; Note that an explicit `__i<op>__ = None` installs slot_nb_i<op> and was
    ; already handled above.
    mov rcx, [rsp + BO_LEFT]
    V_TEST_PTR rcx, rax
    ja .binop_fb_remap
    mov rcx, [rcx + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .binop_fb_remap
    mov rdi, [rsp + BO_LEFT]
    mov edx, r9d
    sub edx, 13
    call binop_left_wrapper
    test rax, rax
    jz .binop_try_dunder
    mov ecx, r9d
    sub ecx, 13
    lea rdx, [rel binary_op_offsets]
    mov r8, [rdx + rcx*8]       ; effective non-inplace offset for right-slot try
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    jmp .binop_have_method

.binop_fb_remap:
    ; Map inplace op to non-inplace offset
    mov ecx, r9d
    sub ecx, 13                 ; inplace → base op
    lea rdx, [rel binary_op_offsets]
    mov rdx, [rdx + rcx*8]     ; non-inplace offset
    ; Float coercion, on the same terms as .use_float_methods.
    mov rdi, [rsp + BO_LEFT]
    V_IS_FLOAT rdi, rax
    jae .binop_fb_right_float
    push rdx
    push r9
    mov rdi, [rsp + 16 + BO_RIGHT]
    call binop_is_number
    pop r9
    pop rdx
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test eax, eax
    jnz .binop_fallback_float
    jmp .binop_fb_no_float
.binop_fb_right_float:
    mov rsi, [rsp + BO_RIGHT]
    V_IS_FLOAT rsi, rax
    jae .binop_fb_no_float
    push rdx
    push r9
    mov rdi, [rsp + 16 + BO_LEFT]
    call binop_is_number
    pop r9
    pop rdx
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test eax, eax
    jnz .binop_fallback_float
.binop_fb_no_float:
    ; Reload type's tp_as_number
    V_IS_INT rdi, rax
    jae .binop_fallback_int
    V_IS_FLOAT rdi, rax
    jb .binop_fallback_float_type
    V_TEST_PTR rdi, rax
    ja .binop_try_dunder
    mov rax, [rdi + PyObject.ob_type]
    jmp .binop_fallback_have_type
.binop_fallback_float_type:
    lea rax, [rel float_type]
    jmp .binop_fallback_have_type
.binop_fallback_float:
    lea rax, [rel float_number_methods]
    jmp .binop_fallback_have_methods
.binop_fallback_int:
    lea rax, [rel int_type]
.binop_fallback_have_type:
    mov rax, [rax + PyTypeObject.tp_as_number]
.binop_fallback_have_methods:
    mov r8, rdx                ; the effective slot offset, for the right-slot try
    test rax, rax
    jz .binop_try_right_slot
    mov rax, [rax + rdx]
    test rax, rax
    jz .binop_try_right_slot

.binop_have_method:
.binop_do_call:
    ; Call the method: rdi = left Value, rsi = right Value
    push r9
    push r8
    call rax
    ERR_PENDING_JUMP
    pop r8
    pop r9
    ; A NULL Value means NotImplemented: continue to right operand.
    test rax, rax
    jz .binop_try_right_slot

.binop_have_result:
    ; rax = result Value; save it while DECREFing operands
    push rax
    sub rsp, 8                 ; 16-byte align (+16 shift)
    mov rdi, [rsp + 16 + BO_RIGHT]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + 16 + BO_LEFT]
    DECREF_V_VM rdi, rsi
    add rsp, 8
    pop rax
    add rsp, BO_SIZE           ; discard saved operands

    ; Push result
    VPUSH rax
    DISPATCH_SKIP 1
.binop_try_seq_fallback:
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .binop_try_right_slot
    test r9d, r9d                   ; NB_ADD
    je .binop_seq_concat
    cmp r9d, 13             ; NB_INPLACE_ADD
    je .binop_seq_iconcat
    cmp r9d, 5
    je .binop_seq_repeat_left
    cmp r9d, 18             ; NB_INPLACE_MULTIPLY
    je .binop_seq_irepeat
    jmp .binop_try_right_slot

.binop_seq_iconcat:
    cmp qword [rsp + BO_SEQFB], 0
    jne .binop_seq_iconcat_direct
    mov qword [rsp + BO_SEQFB], 1
    jmp .binop_try_right_slot
.binop_seq_iconcat_direct:
    mov qword [rsp + BO_SEQFB], 0
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    mov rcx, [rax + PySequenceMethods.sq_inplace_concat]
    test rcx, rcx
    jz .binop_seq_concat_direct
    mov rax, rcx
    jmp .binop_seq_have_concat

.binop_seq_irepeat:
    cmp qword [rsp + BO_SEQFB], 0
    jne .binop_seq_irepeat_direct
    mov qword [rsp + BO_SEQFB], 1
    jmp .binop_try_right_slot
.binop_seq_irepeat_direct:
    mov qword [rsp + BO_SEQFB], 0
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .binop_dunder_start
    mov rcx, [rax + PySequenceMethods.sq_inplace_repeat]
    test rcx, rcx
    jz .binop_seq_repeat_direct
    mov rax, rcx
    jmp .binop_seq_have_repeat

.binop_seq_concat:
    cmp qword [rsp + BO_SEQFB], 0
    jne .binop_seq_concat_direct
    mov qword [rsp + BO_SEQFB], 1
    jmp .binop_try_right_slot
.binop_seq_concat_direct:
    mov qword [rsp + BO_SEQFB], 0
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .binop_dunder_start
    mov rax, [rax + PySequenceMethods.sq_concat]
    test rax, rax
    jz .binop_dunder_start
.binop_seq_have_concat:
    ; sq_concat(left Value, right Value): rdi/rsi already set
    call rax
    ERR_PENDING_JUMP
    test rax, rax
    jz .binop_dunder_start
    jmp .binop_have_result

.binop_seq_repeat_left:
    cmp qword [rsp + BO_SEQFB], 0
    jne .binop_seq_repeat_direct
    mov qword [rsp + BO_SEQFB], 1
    jmp .binop_try_right_slot
.binop_seq_repeat_direct:
    mov qword [rsp + BO_SEQFB], 0
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .binop_dunder_start
    mov rax, [rax + PySequenceMethods.sq_repeat]
    test rax, rax
    jz .binop_dunder_start
.binop_seq_have_repeat:
    ; sq_repeat(left=sequence Value, right=count Value)
    call rax
    ERR_PENDING_JUMP
    test rax, rax
    jz .binop_dunder_start
    jmp .binop_have_result

.binop_try_right_slot:
    cmp r9d, 13
    jl .brs_have_offset
    mov ecx, r9d
    sub ecx, 13                 ; inplace -> base op
    lea rax, [rel binary_op_offsets]
    mov r8, [rax + rcx*8]
.brs_have_offset:
    mov rsi, [rsp + BO_RIGHT]
    V_IS_INT rsi, rax
    jae .brs_int_type
    V_IS_FLOAT rsi, rax
    jb .brs_float_type
    V_TEST_PTR rsi, rax
    ja .binop_try_dunder        ; not a pointer: no type to ask
    mov rax, [rsi + PyObject.ob_type]
    jmp .brs_have_type
.brs_int_type:
    lea rax, [rel int_type]
    jmp .brs_have_type
.brs_float_type:
    lea rax, [rel float_type]
.brs_have_type:
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz .binop_try_dunder
    mov rax, [rax + r8]         ; r8 = the effective nb_* slot offset
    test rax, rax
    jz .binop_try_dunder

    push r9
    push rax
    mov ecx, r9d
    cmp ecx, 13
    jl .brs_have_base
    sub ecx, 13
.brs_have_base:
    mov rdi, [rsp + 16 + BO_LEFT]
    mov edx, ecx
    call binop_left_wrapper
    test rax, rax
    jz .brs_not_shared
    cmp rax, [rsp]
    je .brs_shared
.brs_not_shared:
    pop rax
    pop r9

    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    push r9
    push r8
    call rax
    ERR_PENDING_JUMP
    pop r8
    pop r9
    test rax, rax
    jz .binop_try_dunder        ; both sides declined
    jmp .binop_have_result

.brs_shared:
    pop rax
    pop r9

.binop_try_dunder:
    cmp qword [rsp + BO_SEQFB], 0
    je .binop_dunder_start
    mov ecx, r9d
    cmp ecx, 13
    je .binop_seq_iconcat_direct
    cmp ecx, 5
    je .binop_seq_repeat_direct
    cmp ecx, 18
    je .binop_seq_irepeat_direct
    jmp .binop_seq_concat_direct

.binop_dunder_start:
    extern binop_dunder_table
    extern binop_inplace_dunder_table

    ; Check if left is heaptype
    mov rdi, [rsp + BO_LEFT]
    V_TEST_PTR rdi, rax
    ja .binop_try_right_dunder
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .binop_try_right_dunder

    push r9
    sub rsp, 8                 ; 16-byte align (+16 shift)
    mov rdi, [rsp + 16 + BO_LEFT]
    mov edx, r9d
    call binop_left_wrapper
    add rsp, 8
    pop r9
    test rax, rax
    jz .binop_dunder_no_wrapper
    cmp r9d, 13
    jl .binop_try_right_dunder
    jmp .binop_left_dunder

.binop_dunder_no_wrapper:
    cmp r9d, 13
    jl .binop_left_dunder

    ; If left has a slot wrapper for the base op, .binop_fb_remap already ran
    ; it when nb_i<op> was NULL; do not call __<op>__ a second time.
    mov rdi, [rsp + BO_LEFT]
    mov edx, r9d
    sub edx, 13
    call binop_left_wrapper
    test rax, rax
    jnz .binop_try_right_dunder

    ; --- Inplace dunder probe ---
    push r9
    sub rsp, 8                 ; 16-byte align (+16 shift)
    mov rdi, [rsp + 16 + BO_LEFT]
    mov rdi, [rdi + PyObject.ob_type]
    mov eax, r9d
    sub eax, 13
    lea rsi, [rel binop_inplace_dunder_table]
    mov rsi, [rsi + rax*8]
    call dunder_lookup
    add rsp, 8
    pop r9
    test rax, rax
    jz .binop_left_dunder
    V_TEST_PTR rax, rcx
    ja .binop_no_method
    IS_NONE rax
    je .binop_no_method
    push r9
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop r9

    ; Inplace dunder exists and is callable — call via dunder_call_2
    push r9
    sub rsp, 8                 ; 16-byte align (+16 shift)
    mov eax, r9d
    sub eax, 13
    lea rdx, [rel binop_inplace_dunder_table]
    mov rdx, [rdx + rax*8]
    mov rdi, [rsp + 16 + BO_LEFT]
    mov rsi, [rsp + 16 + BO_RIGHT]
    call dunder_call_2          ; err: 0, absent or raised, goes to .binop_idunder_null
    add rsp, 8
    pop r9
    test rax, rax
    jz .binop_idunder_null
    BINOP_DECLINED .binop_left_dunder
    jmp .binop_have_result

.binop_left_dunder:
    mov eax, r9d
    cmp eax, 13
    jl .binop_dunder_idx
    sub eax, 13
.binop_dunder_idx:
    lea rdx, [rel binop_dunder_table]
    mov rdx, [rdx + rax*8]
    test rdx, rdx
    jz .binop_try_right_dunder

    push r9
    sub rsp, 8                 ; 16-byte align (+16 shift)
    mov rdi, [rsp + 16 + BO_LEFT]
    mov rsi, [rsp + 16 + BO_RIGHT]
    call dunder_call_2          ; err: 0, absent or raised, goes to .binop_ldunder_null
    add rsp, 8
    pop r9
    test rax, rax
    jz .binop_ldunder_null
    BINOP_DECLINED .binop_try_right_dunder
    jmp .binop_have_result

.binop_try_right_dunder:
    ; Try reflected dunder on right operand
    mov rdi, [rsp + BO_RIGHT]
    V_TEST_PTR rdi, rax
    ja .binop_no_method
    mov rax, [rdi + PyObject.ob_type]
    mov rdx, [rax + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .binop_no_method

    mov eax, r9d
    cmp eax, 13
    jl .binop_rdunder_idx
    sub eax, 13
.binop_rdunder_idx:
    lea rdx, [rel binop_rdunder_table]
    mov rdx, [rdx + rax*8]
    test rdx, rdx
    jz .binop_no_method

    mov rdi, [rsp + BO_RIGHT]
    mov rsi, [rsp + BO_LEFT]
    call dunder_call_2          ; err: 0, absent or raised, goes to .binop_rdunder_null
    test rax, rax
    jz .binop_rdunder_null
    BINOP_DECLINED .binop_no_method
    jmp .binop_have_result

.binop_idunder_null:
    DUNDER_NULL_RAISED
    jmp .binop_left_dunder
.binop_ldunder_null:
    DUNDER_NULL_RAISED
    jmp .binop_try_right_dunder
.binop_rdunder_null:
    DUNDER_NULL_RAISED
.binop_no_method:
    mov r9d, [rsp + BO_OP]
    cmp r9d, 5                  ; NB_MULTIPLY
    je .bnm_mul
    cmp r9d, 18                 ; NB_INPLACE_MULTIPLY
    jne .bnm_generic
.bnm_mul:
    mov rdi, [rsp + BO_LEFT]
    V_TEST_PTR rdi, rax
    ja .bnm_mul_try_right
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .bnm_mul_try_right
    cmp qword [rax + PySequenceMethods.sq_repeat], 0
    je .bnm_mul_try_right
    mov rsi, [rsp + BO_RIGHT]
    jmp .bnm_mul_msg
.bnm_mul_try_right:
    mov rdi, [rsp + BO_RIGHT]
    V_TEST_PTR rdi, rax
    ja .bnm_generic
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .bnm_generic
    mov rax, [rax + PySequenceMethods.sq_repeat]
    test rax, rax
    jz .bnm_generic
    mov rdi, [rsp + BO_LEFT]
    push rax
    sub rsp, 8
    extern binop_is_count
    call binop_is_count
    add rsp, 8
    pop rcx
    test eax, eax
    jz .bnm_mul_right_msg
    mov rdi, [rsp + BO_RIGHT]
    mov rsi, [rsp + BO_LEFT]
    call rcx
    ERR_PENDING_JUMP
    test rax, rax
    jnz .binop_have_result
.bnm_mul_right_msg:
    mov rsi, [rsp + BO_LEFT]
.bnm_mul_msg:
    CSTRING rdi, `can't multiply sequence by non-int of type '\x01'`
    extern raise_type_error_with_name
    call raise_type_error_with_name
    ud2

.bnm_generic:
    ; Python 2 migration hint for `print >> stream, ...`
    cmp r9d, 9                  ; NB_RSHIFT (>>)
    jne .bnm_no_print_hint
    mov rax, [rsp + BO_LEFT]
    V_TEST_PTR rax, rcx
    ja .bnm_no_print_hint
    mov rcx, [rax + PyObject.ob_type]
    extern builtin_func_type
    IS_TYPE rcx, builtin_func_type
    jne .bnm_no_print_hint
    mov rcx, [rax + PyBuiltinObject.func_ptr]
    extern builtin_print
    lea rdx, [rel builtin_print]
    cmp rcx, rdx
    jne .bnm_no_print_hint
    CSTRING rdi, `unsupported operand type(s) for >>: 'builtin_function_or_method' and '\x01'. Did you mean "print(<message>, file=<output_stream>)"?`
    mov rsi, [rsp + BO_RIGHT]
    call raise_type_error_with_name
    ud2
.bnm_no_print_hint:
    mov r10d, r9d
    cmp r10d, 26
    jb .bnm_have_op
    xor r10d, r10d
.bnm_have_op:
    lea rax, [rel binary_op_symbols]
    mov r10, [rax + r10*8]
    sub rsp, 64
    mov rdi, rsp
    lea rsi, [rel binop_msg_prefix]
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, r10
    call rbt_append_cstr
    mov rdi, [rsp + 64 + BO_LEFT]
    mov rsi, [rsp + 64 + BO_RIGHT]
    mov rdx, rsp
    extern raise_binop_type_error
    call raise_binop_type_error
    ud2

.binop_try_smallint_add:
    V_IS_INT rdi, r10
    jb .binop_try_float_add
    V_IS_INT rsi, r10
    jb .binop_try_float_add

    mov rax, rdi
    V_TO_I64 rax
    mov r11, rsi
    V_TO_I64 r11
    add rax, r11
    jo .binop_generic
    extern eval_hook_mask
    cmp qword [rel eval_hook_mask], 0
    jne .binop_add_int_plain
    cmp byte [rbx + 2], OP_STORE_FAST
    jne .binop_add_int_plain
    mov byte [rbx - 2], OP_BINARY_OP_ADD_INT_STORE_FAST
    jmp .binop_add_int_push
.binop_add_int_plain:
    mov byte [rbx - 2], OP_BINARY_OP_ADD_INT
.binop_add_int_push:
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_float_add:
    FLOAT_PAIR_OR_DEOPT .binop_try_str_add
    mov byte [rbx - 2], OP_BINARY_OP_ADD_FLOAT
    addsd xmm0, xmm1
    movq rax, xmm0
    VPUSH_FLOAT rax, rcx
    DISPATCH_SKIP 1
.binop_try_str_add:
    V_TEST_PTR rdi, rax
    ja .binop_try_heapint_add
    V_TEST_PTR rsi, rax
    ja .binop_try_heapint_add
    lea r10, [rel str_type]
    cmp [rdi + PyObject.ob_type], r10
    jne .binop_try_heapint_add
    cmp [rsi + PyObject.ob_type], r10
    jne .binop_try_heapint_add
    INPLACE_ADD_TARGET_OR_DEOPT rdi, .binop_generic
    mov byte [rbx - 2], OP_BINARY_OP_INPLACE_ADD_UNICODE
    jmp .binop_generic

.binop_try_heapint_add:
    V_IS_INT rdi, r10
    jae .bha_l_ok
    V_TEST_PTR rdi, r10
    ja .binop_generic
    IS_OBJ_TYPE rdi, int_type
    jne .binop_generic
.bha_l_ok:
    V_IS_INT rsi, r10
    jae .bha_r_ok
    V_TEST_PTR rsi, r10
    ja .binop_generic
    IS_OBJ_TYPE rsi, int_type
    jne .binop_generic
.bha_r_ok:
    mov byte [rbx - 2], OP_BINARY_OP_ADD_INT
    jmp .binop_generic

.binop_try_smallint_sub:
    V_IS_INT rdi, r10
    jb .binop_try_float_sub
    V_IS_INT rsi, r10
    jb .binop_try_float_sub

    mov rax, rdi
    V_TO_I64 rax
    mov r11, rsi
    V_TO_I64 r11
    sub rax, r11
    jo .binop_generic
    cmp qword [rel eval_hook_mask], 0
    jne .binop_sub_int_plain
    cmp byte [rbx + 2], OP_STORE_FAST
    jne .binop_sub_int_plain
    mov byte [rbx - 2], OP_BINARY_OP_SUBTRACT_INT_STORE_FAST
    jmp .binop_sub_int_push
.binop_sub_int_plain:
    mov byte [rbx - 2], OP_BINARY_OP_SUBTRACT_INT
.binop_sub_int_push:
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_float_sub:
    FLOAT_PAIR_OR_DEOPT .binop_try_heapint_sub
    mov byte [rbx - 2], OP_BINARY_OP_SUBTRACT_FLOAT
    subsd xmm0, xmm1
    movq rax, xmm0
    VPUSH_FLOAT rax, rcx
    DISPATCH_SKIP 1
.binop_try_heapint_sub:
    V_IS_INT rdi, r10
    jae .bhs_l_ok
    V_TEST_PTR rdi, r10
    ja .binop_generic
    IS_OBJ_TYPE rdi, int_type
    jne .binop_generic
.bhs_l_ok:
    V_IS_INT rsi, r10
    jae .bhs_r_ok
    V_TEST_PTR rsi, r10
    ja .binop_generic
    IS_OBJ_TYPE rsi, int_type
    jne .binop_generic
.bhs_r_ok:
    mov byte [rbx - 2], OP_BINARY_OP_SUBTRACT_INT
    jmp .binop_generic

.binop_try_smallint_mul:
    V_IS_INT rdi, r10
    jb .binop_try_float_mul
    V_IS_INT rsi, r10
    jb .binop_try_float_mul

    mov rax, rdi
    V_TO_I64 rax
    mov r11, rsi
    V_TO_I64 r11
    imul r11
    jo .binop_generic
    mov byte [rbx - 2], OP_BINARY_OP_MULTIPLY_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
.binop_try_float_mul:
    FLOAT_PAIR_OR_DEOPT .binop_try_heapint_mul
    mov byte [rbx - 2], OP_BINARY_OP_MULTIPLY_FLOAT
    mulsd xmm0, xmm1
    movq rax, xmm0
    VPUSH_FLOAT rax, rcx
    DISPATCH_SKIP 1
.binop_try_heapint_mul:
    V_IS_INT rdi, r10
    jae .bhm_l_ok
    V_TEST_PTR rdi, r10
    ja .binop_generic
    IS_OBJ_TYPE rdi, int_type
    jne .binop_generic
.bhm_l_ok:
    V_IS_INT rsi, r10
    jae .bhm_r_ok
    V_TEST_PTR rsi, r10
    ja .binop_generic
    IS_OBJ_TYPE rsi, int_type
    jne .binop_generic
.bhm_r_ok:
    mov byte [rbx - 2], OP_BINARY_OP_MULTIPLY_INT
    jmp .binop_generic

.binop_try_float_truediv:
    V_IS_INT rdi, r10
    jb .binop_tfd_not_int_pair
    V_IS_INT rsi, r10
    jae .binop_try_smallint_truediv
.binop_tfd_not_int_pair:
    FLOAT_PAIR_OR_DEOPT .binop_generic
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    jp .binop_tfd_nonzero
    je .binop_generic
.binop_tfd_nonzero:
    mov byte [rbx - 2], OP_BINARY_OP_TRUEDIV_FLOAT
    divsd xmm0, xmm1
    movq rax, xmm0
    VPUSH_FLOAT rax, rcx
    DISPATCH_SKIP 1
.binop_try_smallint_fdiv:
    V_IS_INT rdi, r10
    jb .binop_generic
    V_IS_INT rsi, r10
    jb .binop_generic
    mov r11, rsi
    V_TO_I64 r11
    test r11, r11
    jz .binop_generic          ; zero divisor → generic raises error
    mov rax, rdi
    V_TO_I64 rax
    mov r8, rax
    cqo
    idiv r11                    ; rax=quotient, rdx=remainder
    ; Floor: if remainder != 0 and signs differ, subtract 1
    test rdx, rdx
    jz .fdiv_exact
    mov r10, r8
    xor r10, r11
    jns .fdiv_exact             ; same sign → truncation == floor
    dec rax
.fdiv_exact:
    mov byte [rbx - 2], OP_BINARY_OP_FLOORDIV_INT
    VPUSH_INT rax, rcx
    DISPATCH_SKIP 1
END_FUNC op_binary_op

;; ============================================================================
;; op_compare_op(ecx=arg, stack: left, right) -> DISPATCH (rich comparison)
;;
;; Python 3.12: comparison op = arg >> 4
;; ecx = arg, extract comparison op by shifting right 4.
;; Calls type's tp_richcompare(left, right, op).
;; Followed by 1 CACHE entry (2 bytes) that must be skipped.
;; ============================================================================
DEF_FUNC_BARE op_compare_op
    PUBLISH_FRAME
    ; ecx = arg; comparison op = arg >> 4
    shr ecx, 4                 ; ecx = PY_LT/LE/EQ/NE/GT/GE (0-5)

    VPOP rsi                   ; rsi = right Value
    VPOP rdi                   ; rdi = left Value

    ; Fast path: both immediate int — inline compare, no type dispatch
    V_IS_INT rdi, rax
    jb .cmp_slow_path
    V_IS_INT rsi, rax
    jb .cmp_slow_path

    ; Both immediate int: specialize (skip jump-fusion while hooks are active)
    cmp qword [rel eval_hook_mask], 0
    jne .cmp_spec_int_plain
    cmp ecx, 5
    ja .cmp_spec_int_plain
    cmp byte [rbx + 2], 114    ; POP_JUMP_IF_FALSE
    je .cmp_specialize_jump_false
    cmp byte [rbx + 2], 115    ; POP_JUMP_IF_TRUE
    je .cmp_specialize_jump_true
.cmp_spec_int_plain:
    mov byte [rbx - 2], OP_COMPARE_OP_INT
    jmp .cmp_do_compare
.cmp_specialize_jump_false:
    lea rax, [rel int_cmp_jf_ops]
    mov al, [rax + rcx]
    mov byte [rbx - 2], al
    jmp .cmp_do_compare
.cmp_specialize_jump_true:
    lea rax, [rel int_cmp_jt_ops]
    mov al, [rax + rcx]
    mov byte [rbx - 2], al

.cmp_do_compare:
    ; Biased immediate ints are strictly monotonic unsigned: setae/setbe
    ; match signed >=/<= without decoding either operand.
    cmp rdi, rsi
    setae al                   ; a >= b
    setbe dl                   ; a <= b
    movzx eax, al
    movzx edx, dl
    lea eax, [rdx + rax*2]     ; 1 = less, 2 = greater, 3 = equal
    lea eax, [rax + rcx*4]     ; + op*4
    extern int_cmp_result
    lea rdx, [rel int_cmp_result]
    movzx eax, byte [rdx + rax]
    VPUSH_BOOL rax             ; immortal singletons, no INCREF
    DISPATCH_SKIP 1
.cmp_slow_path:
    ; Float / mixed float+int immediate specialization:
    V_IS_FLOAT rdi, rax
    jb .cmp_float_left_ok
    V_IS_INT rdi, rax
    jb .cmp_slow_real
    V_IS_FLOAT rsi, rax
    jae .cmp_slow_real
    jmp .cmp_float_pair_ok
.cmp_float_left_ok:
    V_IS_FLOAT rsi, rax
    jb .cmp_float_pair_ok
    V_IS_INT rsi, rax
    jb .cmp_slow_real
.cmp_float_pair_ok:
    cmp qword [rel eval_hook_mask], 0
    jne .cmp_spec_float_plain
    cmp ecx, 5
    ja .cmp_spec_float_plain
    cmp byte [rbx + 2], 114     ; POP_JUMP_IF_FALSE
    je .cmp_spec_float_jf
    cmp byte [rbx + 2], 115     ; POP_JUMP_IF_TRUE
    je .cmp_spec_float_jt
.cmp_spec_float_plain:
    mov byte [rbx - 2], OP_COMPARE_OP_FLOAT
    jmp .cmp_float_rerun
.cmp_spec_float_jf:
    lea rax, [rel float_cmp_jf_ops]
    mov al, [rax + rcx]
    mov byte [rbx - 2], al
    jmp .cmp_float_rerun
.cmp_spec_float_jt:
    lea rax, [rel float_cmp_jt_ops]
    mov al, [rax + rcx]
    mov byte [rbx - 2], al
.cmp_float_rerun:
    VUNDROP 2
    sub rbx, 2
    DISPATCH

.cmp_slow_real:
    ; Exact-str equality specialization (== / !=); skip while hooks are active
    ; since opcodes >= 210 are un-fused by eval_hook_thunk.
    cmp qword [rel eval_hook_mask], 0
    jne .cmp_generic
    lea eax, [ecx - 2]
    cmp eax, 1
    ja .cmp_generic
    V_TEST_PTR rdi, rax
    ja .cmp_generic
    V_TEST_PTR rsi, rax
    ja .cmp_generic
    IS_OBJ_TYPE rdi, str_type
    jne .cmp_generic
    IS_OBJ_TYPE rsi, str_type
    jne .cmp_generic
    mov al, OP_COMPARE_OP_STR_EQ
    cmp byte [rbx + 2], 114     ; POP_JUMP_IF_FALSE
    je .cmp_spec_str_jf
    cmp byte [rbx + 2], 115     ; POP_JUMP_IF_TRUE
    jne .cmp_spec_str_write
    mov al, OP_COMPARE_OP_STR_EQ_JT
    cmp ecx, 2                  ; PY_EQ + JT -> EQ_JT; PY_NE + JT -> NE_JT
    je .cmp_spec_str_write
    mov al, OP_COMPARE_OP_STR_NE_JT
    jmp .cmp_spec_str_write
.cmp_spec_str_jf:
    mov al, OP_COMPARE_OP_STR_NE_JT
    cmp ecx, 2                  ; PY_EQ + JF -> NE_JT; PY_NE + JF -> EQ_JT
    je .cmp_spec_str_write
    mov al, OP_COMPARE_OP_STR_EQ_JT
.cmp_spec_str_write:
    mov byte [rbx - 2], al
    VUNDROP 2
    sub rbx, 2
    DISPATCH

.cmp_generic:
    ; Save op, pending exception, and operands (32 bytes, 16-byte aligned)
    push rcx                   ; [rsp + CO_OP] = comparison op (0..5)
    push rax                   ; [rsp + CO_EXC], filled below
    push rdi                   ; [rsp + BO_LEFT] = left Value
    push rsi                   ; [rsp + BO_RIGHT] = right Value
    mov rax, [r15 + ThreadState.current_exception]
    mov [rsp + CO_EXC], rax

    ; Two exact ints: int_compare is the whole answer (see .binop_generic).
    V_EXACT_INT_OR rdi, rax, .cmp_not_exact_ints
    V_EXACT_INT_OR rsi, rax, .cmp_not_exact_ints
    mov edx, ecx
    extern int_compare
    call int_compare
    jmp .cmp_do_call_result
.cmp_not_exact_ints:

    ; Float coercion: use float_compare when one operand is a float immediate
    ; AND the other is a non-heaptype accepted by float_binop_accepts.
    V_IS_FLOAT rdi, rax
    jb .cmp_probe_right
    V_IS_FLOAT rsi, rax
    jae .cmp_no_float
    mov rdi, [rsp + BO_LEFT]
    jmp .cmp_probe
.cmp_probe_right:
    mov rdi, [rsp + BO_RIGHT]
.cmp_probe:
    V_TEST_PTR rdi, rax
    ja .cmp_probe_not_heap
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .cmp_probe_not_heap
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .cmp_no_float
.cmp_probe_not_heap:
    call float_binop_accepts
    mov ecx, [rsp + CO_OP]
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    test eax, eax
    jnz .cmp_use_float

.cmp_no_float:
    ; CPython's do_richcompare tries the RIGHT operand first when its type is
    ; a proper subclass of the left's.
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    mov edx, [rsp + CO_OP]
    call cmp_subclass_first
    mov ecx, [rsp + CO_OP]
    test edx, edx
    jz .cmp_no_subclass_first
    cmp edx, 3
    je .cmp_subclass_declined
    cmp edx, 2
    je .cmp_subclass_raised
    jmp .cmp_do_call_result
.cmp_subclass_declined:
    mov dword [rsp + CO_OP + 4], 1
    jmp .cmp_no_subclass_first
.cmp_subclass_raised:
.cmp_raised:
    add rsp, CO_SIZE
    jmp eval_exception_unwind
.cmp_no_subclass_first:
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]

    ; Get type's tp_richcompare
    V_IS_INT rdi, rax
    jae .cmp_smallint_type
    V_IS_FLOAT rdi, rax
    jb .cmp_float_type
    mov rax, [rdi + PyObject.ob_type]
    jmp .cmp_have_type
.cmp_smallint_type:
    lea rax, [rel int_type]
    jmp .cmp_have_type
.cmp_float_type:
    lea rax, [rel float_type]
.cmp_have_type:
    mov r9, rax                 ; r9 = type (save for dunder check)
    mov rax, [rax + PyTypeObject.tp_richcompare]
    test rax, rax
    jnz .cmp_do_call

    ; No tp_richcompare — try dunder on heaptype
    mov rdx, [r9 + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .cmp_left_declines

    lea rax, [rel cmp_dunder_table]
    movsxd rdx, ecx
    mov rdx, [rax + rdx*8]     ; rdx = dunder name C string

    push rcx
    sub rsp, 8                 ; 16-byte align
    call dunder_call_2          ; err: 0, absent or raised, falls through `jnz .cmp_have_dunder_result`
    add rsp, 8
    pop rcx

    test rax, rax
    jnz .cmp_have_dunder_result
    CMP_DECLINED_OR_RAISED 0, .cmp_dunder_absent

.cmp_dunder_absent:
    cmp ecx, PY_NE
    jne .cmp_decline_left

.cmp_have_dunder_result:
    CMP_SYM rax, notimpl_singleton
    jne .cmp_do_call_result
    push rcx
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rcx
    cmp ecx, PY_NE
    je .cmp_ne_from_eq

.cmp_decline_left:
    push rcx
    sub rsp, 8
    jmp .cmp_try_right

.cmp_ne_from_eq:
    ; Try __eq__ on left's heaptype
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    lea rax, [rel cmp_dunder_table]
    mov rdx, [rax + PY_EQ*8]
    push rcx
    sub rsp, 8
    call dunder_call_2          ; err: 0, absent or raised, falls through `jnz .cmp_ne_from_eq_have`
    add rsp, 8
    pop rcx
    test rax, rax
    jnz .cmp_ne_from_eq_have
    CMP_DECLINED_OR_RAISED 0, .cmp_decline_left
.cmp_ne_from_eq_have:
    CMP_SYM rax, notimpl_singleton
    jne .cmp_ne_negate
    push rcx
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rcx
    jmp .cmp_decline_left
.cmp_ne_negate:
    ; Negate __eq__ result if it is a bool singleton
    CMP_SYM rax, bool_true
    je .ne_return_false
    CMP_SYM rax, bool_false
    je .ne_return_true
    jmp .cmp_do_call_result
.ne_return_false:
    lea rax, [rel bool_false]
    jmp .cmp_do_call_result
.ne_return_true:
    lea rax, [rel bool_true]
    jmp .cmp_do_call_result

.cmp_use_float:
    extern float_compare
    mov edx, ecx               ; edx = comparison op
    push rdx
    sub rsp, 8                 ; 16-byte align (+16 shift)
    call float_compare
    test rax, rax
    jnz .cmp_float_have
    CMP_DECLINED_OR_RAISED 16, .cmp_try_right
.cmp_float_have:
    add rsp, 16                ; discard saved comparison op + pad
    jmp .cmp_do_call_result

.cmp_do_call:
    ; Call tp_richcompare(left Value, right Value, op)
    mov edx, ecx               ; edx = comparison op
    push rdx
    sub rsp, 8                 ; 16-byte align (+16 shift)
    call rax
    test rax, rax
    jnz .cmp_slot_have
    CMP_DECLINED_OR_RAISED 16, .cmp_try_right
.cmp_slot_have:
    add rsp, 16                ; discard saved comparison op + pad

.cmp_do_call_result:
    ; Save result Value, DECREF operands
    push rax
    sub rsp, 8                 ; 16-byte align (+16 shift)
    mov rdi, [rsp + 16 + BO_RIGHT]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + 16 + BO_LEFT]
    DECREF_V_VM rdi, rsi
    add rsp, 8
    pop rax
    add rsp, CO_SIZE

    VPUSH rax
    DISPATCH_SKIP 1
.cmp_left_declines:
    push rcx
    sub rsp, 8

.cmp_try_right:
    ; Left declined. Try right operand's tp_richcompare with swapped args/op,
    ; unless cmp_subclass_first already ran it and got NotImplemented.
    ; Stack: [rsp]=pad, [rsp+8]=saved_op, [rsp+16+BO_*]=operands
    add rsp, 8
    pop rcx                    ; ecx = original comparison op
    cmp dword [rsp + CO_OP + 4], 0
    jne .cmp_identity

    ; Resolve right operand's type
    mov rdi, [rsp + BO_RIGHT]
    V_IS_INT rdi, rax
    jae .cmp_right_int
    V_IS_FLOAT rdi, rax
    jb .cmp_right_float
    mov rax, [rdi + PyObject.ob_type]
    jmp .cmp_right_have_type
.cmp_right_int:
    lea rax, [rel int_type]
    jmp .cmp_right_have_type
.cmp_right_float:
    lea rax, [rel float_type]
.cmp_right_have_type:
    mov r9, rax                ; r9 = right type
    mov rax, [rax + PyTypeObject.tp_richcompare]
    test rax, rax
    jnz .cmp_right_do_call

    ; No tp_richcompare — try dunder on heaptype (right side)
    mov rdx, [r9 + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .cmp_identity

    ; Swap comparison op: LT↔GT, LE↔GE, EQ↔EQ, NE↔NE
    lea rax, [rel .cmp_swap_table]
    movsxd rdx, ecx
    mov edx, [rax + rdx*4]

    lea rax, [rel cmp_dunder_table]
    movsxd rdx, edx
    mov rdx, [rax + rdx*8]

    push rcx
    sub rsp, 8                 ; 16-byte align (+16 shift)
    mov rsi, [rsp + 16 + BO_LEFT]
    call dunder_call_2          ; err: 0, absent or raised, falls through `jnz .cmp_right_dunder_have`
    add rsp, 8
    pop rcx

    test rax, rax
    jnz .cmp_right_dunder_have
    CMP_DECLINED_OR_RAISED 0, .cmp_identity
.cmp_right_dunder_have:
    CMP_SYM rax, notimpl_singleton
    jne .cmp_do_call_result
    push rcx
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rcx
    jmp .cmp_identity

.cmp_right_do_call:
    ; Swap comparison op: LT↔GT, LE↔GE, EQ↔EQ, NE↔NE
    push rcx
    sub rsp, 8                 ; 16-byte align (+16 shift)
    lea r9, [rel .cmp_swap_table]
    movsxd rcx, ecx
    mov edx, [r9 + rcx*4]      ; swapped op
    mov rsi, [rsp + 16 + BO_LEFT]
    call rax
    test rax, rax
    jnz .cmp_try_right_ok
    CMP_DECLINED_OR_RAISED 16, .cmp_right_both_decline
.cmp_right_both_decline:
    add rsp, 8
    pop rcx
    jmp .cmp_identity
.cmp_try_right_ok:
    add rsp, 16
    jmp .cmp_do_call_result

section .data
align 4
.cmp_swap_table:
    dd 4                       ; PY_LT(0) → PY_GT(4)
    dd 5                       ; PY_LE(1) → PY_GE(5)
    dd 2                       ; PY_EQ(2) → PY_EQ(2)
    dd 3                       ; PY_NE(3) → PY_NE(3)
    dd 0                       ; PY_GT(4) → PY_LT(0)
    dd 1                       ; PY_GE(5) → PY_LE(1)
section .text.hot

.cmp_identity:
    cmp ecx, PY_EQ
    je .cmp_id_eq_ne
    cmp ecx, PY_NE
    je .cmp_id_eq_ne

    mov r10d, ecx
    cmp r10d, 6
    jb .cmp_have_op
    xor r10d, r10d
.cmp_have_op:
    lea rax, [rel compare_op_symbols]
    mov r10, [rax + r10*8]
    mov rdi, [rsp + BO_LEFT]
    mov rsi, [rsp + BO_RIGHT]
    add rsp, CO_SIZE
    sub rsp, 64
    mov [rsp + 48], rdi
    mov [rsp + 56], rsi
    mov rdi, rsp
    lea rsi, [rel cmp_msg_quote]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, r10
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel cmp_msg_tail]
    call rbt_append_cstr
    mov rdi, [rsp + 48]
    mov rsi, [rsp + 56]
    mov rdx, rsp
    lea rcx, [rel cmp_msg_open]
    extern raise_binop_type_error_ex
    call raise_binop_type_error_ex
    ud2
    DISPATCH

.cmp_id_eq_ne:
    mov rsi, [rsp + BO_RIGHT]
    mov rdi, [rsp + BO_LEFT]
    cmp rdi, rsi
    je .cmp_id_equal
    cmp ecx, PY_NE
    je .cmp_id_true
    jmp .cmp_id_false
.cmp_id_equal:
    cmp ecx, PY_EQ
    je .cmp_id_true
.cmp_id_false:
    mov rdi, [rsp + BO_LEFT]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + BO_RIGHT]
    DECREF_V_VM rdi, rsi
    add rsp, CO_SIZE
    lea rax, [rel bool_false]
    INCREF_VM rax
    VPUSH_PTR rax
    DISPATCH_SKIP 1
.cmp_id_true:
    mov rdi, [rsp + BO_LEFT]
    DECREF_V_VM rdi, rsi
    mov rdi, [rsp + BO_RIGHT]
    DECREF_V_VM rdi, rsi
    add rsp, CO_SIZE
    lea rax, [rel bool_true]
    INCREF_VM rax
    VPUSH_PTR rax
    DISPATCH_SKIP 1
END_FUNC op_compare_op

;; ============================================================================
;; op_unary_negative(stack: x) -> DISPATCH (pushes -x)
;;
;; Calls type's nb_negative from tp_as_number.
;; ============================================================================
DEF_FUNC_BARE op_unary_negative
    mov rdi, [r13 - 8]          ; peek operand so disp_sp stays entry depth on slow path

    ; Int immediate fast path: v(-i) = 2*V_INT_BIAS - v(i) = V_INT_LO - v(i)
    ; mod 2^64.  Strict `ja` excludes V_INT_LO (-2^50), whose negation +2^50
    ; overflows the immediate range and falls through to box.
    cmp rdi, [rel v_int_lo]
    ja .neg_smallint

    ; Float immediate fast path: inline sign flip, no DECREF needed
    V_IS_FLOAT rdi, rax
    jb .neg_float

    PUBLISH_FRAME
    sub r13, 8
    ; Save operand for DECREF after call (16-byte aligned)
    push rdi
    sub rsp, 8

    V_IS_INT rdi, rax
    jae .neg_smallint_type
    V_TEST_PTR rdi, rax
    ja .neg_type_error
    mov rax, [rdi + PyObject.ob_type]
    jmp .neg_have_type
.neg_smallint_type:
    lea rax, [rel int_type]
.neg_have_type:
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz .neg_type_error
    mov rax, [rax + PyNumberMethods.nb_negative]
    test rax, rax
    jz .neg_type_error

    ; Call nb_negative(rdi = operand Value) -> rax = result Value
    call rax
    ERR_NULL_JUMP

    ; DECREF old operand, keeping rsp 16-byte aligned
    mov rdi, [rsp + 8]
    mov [rsp + 8], rax
    DECREF_V_VM rdi, rsi
    add rsp, 8
    pop rax

    VPUSH rax
    DISPATCH

.neg_smallint:
    mov rax, [rel v_int_lo]
    sub rax, rdi
    mov [r13 - 8], rax
    DISPATCH

.neg_float:
    V_TO_F64 rdi
    btc rdi, 63
    V_FROM_F64 rdi, rax
    mov [r13 - 8], rdi
    DISPATCH

.neg_type_error:
    RAISE exc_TypeError_type, "bad operand type for unary -"
END_FUNC op_unary_negative

;; ============================================================================
;; op_unary_invert(stack: x) -> DISPATCH (pushes ~x)
;;
;; Calls type's nb_invert from tp_as_number.
;; ============================================================================
DEF_FUNC_BARE op_unary_invert
    mov rdi, [r13 - 8]          ; peek operand so disp_sp stays entry depth on slow path

    ; Int immediate fast path: flipping bits 50..0 gives v(~i) directly and
    ; never overflows the immediate range [-2^50, 2^50).
    cmp rdi, [rel v_int_lo]
    jae .inv_smallint

    PUBLISH_FRAME
    sub r13, 8
    push rdi
    sub rsp, 8                 ; 16-byte align

    V_IS_INT rdi, rax
    jae .inv_smallint_type
    V_TEST_PTR rdi, rax
    ja .inv_type_error
    mov rax, [rdi + PyObject.ob_type]
    jmp .inv_have_type
.inv_smallint_type:
    lea rax, [rel int_type]
.inv_have_type:
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz .inv_type_error
    mov rax, [rax + PyNumberMethods.nb_invert]
    test rax, rax
    jz .inv_type_error

    ; Call nb_invert(rdi = operand Value) -> rax = result Value
    call rax
    ERR_NULL_JUMP
    mov rdi, [rsp + 8]
    mov [rsp + 8], rax
    DECREF_V_VM rdi, rsi
    add rsp, 8
    pop rax
    VPUSH rax
    DISPATCH

.inv_smallint:
    xor rdi, [rel v_int_invert_mask]
    mov [r13 - 8], rdi
    DISPATCH

.inv_type_error:
    RAISE exc_TypeError_type, "bad operand type for unary ~"
END_FUNC op_unary_invert

;; ============================================================================
;; op_unary_not(stack: x) -> DISPATCH (pushes not x)
;;
;; Calls obj_is_true, then pushes the inverted boolean.
;; ============================================================================
DEF_FUNC_BARE op_unary_not
    mov rdi, [r13 - 8]          ; peek operand so disp_sp stays entry depth on slow path

    CMP_SYM rdi, bool_true
    je .not_of_true
    CMP_SYM rdi, bool_false
    je .not_of_false

    PUBLISH_FRAME
    sub r13, 8
    sub rsp, 8                  ; the second of the two
    push rdi                    ; the operand, for the release below
    call obj_is_true
    ERR_M1_JUMP                 ; __bool__ or __len__ raised
    mov rdi, [rsp]
    mov [rsp], rax              ; park the answer where it was
    DECREF_V_VM rdi, rsi
    pop rax
    add rsp, 8

    test eax, eax
    jnz .push_false
    jmp .push_true
.not_of_false:
    lea rax, [rel bool_true]
    mov [r13 - 8], rax
    DISPATCH
.not_of_true:
    lea rax, [rel bool_false]
    mov [r13 - 8], rax
    DISPATCH
.push_true:
    lea rax, [rel bool_true]
    VPUSH rax
    DISPATCH
.push_false:
    lea rax, [rel bool_false]
    VPUSH rax
    DISPATCH
END_FUNC op_unary_not
section .data

;; Maps NB_* argument (0-25) to the byte offset within PyNumberMethods
;; where the corresponding method function pointer resides.
align 8
; Also read by obj_binary_op (src/object.asm), which is the same protocol made
; callable from a builtin.
global binary_op_offsets
binary_op_offsets:
    ; Symbolic byte offsets into PyNumberMethods so struct reordering cannot
    ; silently mis-dispatch binary operators.
    dq PyNumberMethods.nb_add            ; NB_ADD (0)
    dq PyNumberMethods.nb_and            ; NB_AND (1)
    dq PyNumberMethods.nb_floor_divide   ; NB_FLOOR_DIVIDE (2)
    dq PyNumberMethods.nb_lshift         ; NB_LSHIFT (3)
    dq PyNumberMethods.nb_matmul         ; NB_MATRIX_MULTIPLY (4)
    dq PyNumberMethods.nb_multiply       ; NB_MULTIPLY (5)
    dq PyNumberMethods.nb_remainder      ; NB_REMAINDER (6)
    dq PyNumberMethods.nb_or             ; NB_OR (7)
    dq PyNumberMethods.nb_power          ; NB_POWER (8)
    dq PyNumberMethods.nb_rshift         ; NB_RSHIFT (9)
    dq PyNumberMethods.nb_subtract       ; NB_SUBTRACT (10)
    dq PyNumberMethods.nb_true_divide    ; NB_TRUE_DIVIDE (11)
    dq PyNumberMethods.nb_xor            ; NB_XOR (12)
    dq PyNumberMethods.nb_iadd           ; NB_INPLACE_ADD (13)
    dq PyNumberMethods.nb_iand           ; NB_INPLACE_AND (14)
    dq PyNumberMethods.nb_ifloor_divide  ; NB_INPLACE_FLOOR_DIVIDE (15)
    dq PyNumberMethods.nb_ilshift        ; NB_INPLACE_LSHIFT (16)
    dq PyNumberMethods.nb_imatmul        ; NB_INPLACE_MATRIX_MULTIPLY (17)
    dq PyNumberMethods.nb_imul           ; NB_INPLACE_MULTIPLY (18)
    dq PyNumberMethods.nb_irem           ; NB_INPLACE_REMAINDER (19)
    dq PyNumberMethods.nb_ior            ; NB_INPLACE_OR (20)
    dq PyNumberMethods.nb_ipow           ; NB_INPLACE_POWER (21)
    dq PyNumberMethods.nb_irshift        ; NB_INPLACE_RSHIFT (22)
    dq PyNumberMethods.nb_isub           ; NB_INPLACE_SUBTRACT (23)
    dq PyNumberMethods.nb_itrue_divide   ; NB_INPLACE_TRUE_DIVIDE (24)
    dq PyNumberMethods.nb_ixor           ; NB_INPLACE_XOR (25)

; The same 26 rows again, as the operator writes.  CPython's TypeError names
; the operator -- "unsupported operand type(s) for +: 'int' and 'str'" -- and
; ours was the bare prefix, because nothing anywhere mapped an op index to its
; symbol.
; The six comparison operators, indexed by PY_LT..PY_GE.
global compare_op_symbols
compare_op_symbols:
    dq cops_lt, cops_le, cops_eq, cops_ne, cops_gt, cops_ge

global binary_op_symbols
binary_op_symbols:
    dq bops_add, bops_and, bops_floordiv, bops_lshift, bops_matmul
    dq bops_mul, bops_mod, bops_or, bops_pow, bops_rshift
    dq bops_sub, bops_truediv, bops_xor
    dq bops_iadd, bops_iand, bops_ifloordiv, bops_ilshift, bops_imatmul
    dq bops_imul, bops_imod, bops_ior, bops_ipow, bops_irshift
    dq bops_isub, bops_itruediv, bops_ixor

section .rodata
cops_lt:        db "<", 0
cops_le:        db "<=", 0
cops_eq:        db "==", 0
cops_ne:        db "!=", 0
cops_gt:        db ">", 0
cops_ge:        db ">=", 0
bops_add:       db "+", 0
bops_and:       db "&", 0
bops_floordiv:  db "//", 0
bops_lshift:    db "<<", 0
bops_matmul:    db "@", 0
bops_mul:       db "*", 0
bops_mod:       db "%", 0
bops_or:        db "|", 0
bops_pow:       db "** or pow()", 0
bops_rshift:    db ">>", 0
bops_sub:       db "-", 0
bops_truediv:   db "/", 0
bops_xor:       db "^", 0
bops_iadd:      db "+=", 0
bops_iand:      db "&=", 0
bops_ifloordiv: db "//=", 0
bops_ilshift:   db "<<=", 0
bops_imatmul:   db "@=", 0
bops_imul:      db "*=", 0
bops_imod:      db "%=", 0
bops_ior:       db "|=", 0
bops_ipow:      db "**=", 0
bops_irshift:   db ">>=", 0
bops_isub:      db "-=", 0
bops_itruediv:  db "/=", 0
bops_ixor:      db "^=", 0
cmp_msg_quote:  db "'", 0
cmp_msg_tail:   db "' not supported between instances", 0
global binop_msg_prefix
binop_msg_prefix: db "unsupported operand type(s) for ", 0
global cmp_msg_open
cmp_msg_open:     db " of '", 0
section .data

section .text.hot
