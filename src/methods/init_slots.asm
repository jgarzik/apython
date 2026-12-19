; init_slots.asm - operators of a builtin type that are reachable by name
;
; CPython gives a type's dictionary a wrapper for every slot the type fills
; in.  Each wrapper here reads the slot of the first static type under its
; receiver, so one function serves every type in the table, and a Python
; subclass that calls the inherited one does not get its own override back.
; The receiver is one of the type's, or of a subclass's: that was checked
; before the call.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"

extern add_method_to_dict_checked
extern base_slot
extern dict_add_new
extern dict_add_none
extern dict_new
extern instance_repr_default
extern mn___and__
extern mn___bool__
extern mn___eq__
extern mn___ge__
extern mn___getattribute__
extern mn___gt__
extern mn___hash__
extern mn___le__
extern mn___lt__
extern mn___ne__
extern mn___or__
extern mn___rand__
extern mn___repr__
extern mn___ror__
extern mn___rsub__
extern mn___rxor__
extern mn___sizeof__
extern mn___str__
extern mn___sub__
extern mn___xor__
extern new_from_slot
extern notimpl_singleton
extern obj_is_true
extern object_hash
extern object_method_getattribute
extern object_method_sizeof
extern type_stamp_methods
extern val_from_i64

section .text

;; ============================================================================
;; receiver_slot(rdi = a heap object, rsi = a slot's byte offset)
;;   -> rax = the slot of the first static type under it, or 0
;; ============================================================================
DEF_FUNC_LOCAL receiver_slot
    mov rdi, [rdi + PyObject.ob_type]
    test dword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .base
    mov rax, [rdi + rsi]
    leave
    ret
.base:
    leave
    jmp base_slot
END_FUNC receiver_slot

;; ============================================================================
;; slot_method_repr(rdi = args, rsi = nargs) -> rax = a str, or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL slot_method_repr, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov rdi, rbx
    mov esi, PyTypeObject.tp_repr
    call receiver_slot
    mov rdi, rbx
    lea rcx, [rel instance_repr_default]
    test rax, rax
    cmovz rax, rcx
    pop rbx
    leave
    jmp rax
END_FUNC slot_method_repr

;; ============================================================================
;; slot_method_str(rdi = args, rsi = nargs) -> rax = a str, or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL slot_method_str, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov rdi, rbx
    mov esi, PyTypeObject.tp_str
    call receiver_slot
    mov rdi, rbx
    pop rbx
    leave
    jmp rax
END_FUNC slot_method_str

;; ============================================================================
;; slot_method_hash(rdi = args, rsi = nargs) -> rax = an int, or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL slot_method_hash, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov rdi, rbx
    mov esi, PyTypeObject.tp_hash
    call receiver_slot
    mov rdi, rbx
    lea rcx, [rel object_hash]
    test rax, rax
    cmovz rax, rcx                      ; no slot of its own: object's
    call rax
    ERR_M1 .failed
    mov rdi, rax
    call val_from_i64
    jmp .out
.failed:
    RET_NULL
.out:
    pop rbx
    leave
    ret
END_FUNC slot_method_hash

;; ============================================================================
;; slot_method_bool(rdi = args, rsi = nargs) -> rax = True or False, or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL slot_method_bool
    mov rdi, [rdi]
    call obj_is_true
    ERR_M1 .failed
    RET_BOOL_RAX
    leave
    ret
.failed:
    RET_NULL
    leave
    ret
END_FUNC slot_method_bool

;; ============================================================================
;; slot_method_new(rdi = args, rsi = nargs, rdx = this builtin)
;;   -> rax = a new object, or 0
;; Fails: 0
;;
;; __new__ of the type the builtin belongs to, through its tp_new.
;; ============================================================================
DEF_FUNC_LOCAL slot_method_new
    mov rax, [rdx + PyBuiltinObject.func_owner]
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, rax
    leave
    jmp new_from_slot
END_FUNC slot_method_new

;; ============================================================================
;; slot_compare(rdi = args, edx = a PY_* op) -> rax = the answer, or 0
;; Fails: 0
;; ============================================================================
SCM_EXC   equ 8
SCM_OP    equ 16
SCM_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL slot_compare, SCM_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - SCM_OP], rdx
    mov rdi, [rbx]
    mov esi, PyTypeObject.tp_richcompare
    call receiver_slot
    test rax, rax
    jz .identity
    DUNDER_EXC_SAVE [rbp - SCM_EXC]
    mov rdi, [rbx]
    mov rsi, [rbx + ARG1]
    mov edx, [rbp - SCM_OP]
    call rax
    test rax, rax
    jnz .out
    EXC_RAISED_SINCE [rbp - SCM_EXC], rcx, .out
.declined:
    lea rax, [rel notimpl_singleton]
    INCREF rax
.out:
    pop rbx
    leave
    ret
.identity:
    ; object's: equal to itself, and not unequal to itself
    mov rax, [rbx]
    cmp rax, [rbx + ARG1]
    jne .declined
    cmp qword [rbp - SCM_OP], PY_NE
    je .not_unequal
    cmp qword [rbp - SCM_OP], PY_EQ
    jne .declined
    RET_TRUE
    jmp .out
.not_unequal:
    RET_FALSE
    jmp .out
END_FUNC slot_compare

;; COMPARE_METHOD suffix, op -- slot_method_<suffix>
%macro COMPARE_METHOD 2
DEF_FUNC_LOCAL slot_method_%1
    mov edx, %2
    leave
    jmp slot_compare
END_FUNC slot_method_%1
%endmacro
;; slot_method_lt .. slot_method_ge(rdi = args, rsi = nargs) -> rax = the
;;   answer, or 0
COMPARE_METHOD lt, PY_LT
COMPARE_METHOD le, PY_LE
COMPARE_METHOD eq, PY_EQ
COMPARE_METHOD ne, PY_NE
COMPARE_METHOD gt, PY_GT
COMPARE_METHOD ge, PY_GE

;; ============================================================================
;; slot_binary(rdi = args, esi = an nb_* offset, edx = 1 when the receiver is
;;             the right operand) -> rax = the answer, or 0
;; Fails: 0
;; ============================================================================
SBN_EXC   equ 8
SBN_SLOT  equ 16
SBN_RIGHT equ 24
SBN_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL slot_binary, SBN_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - SBN_SLOT], rsi
    mov [rbp - SBN_RIGHT], rdx
    mov rdi, [rbx]
    mov esi, PyTypeObject.tp_as_number
    call receiver_slot
    mov rcx, [rbp - SBN_SLOT]
    mov rax, [rax + rcx]
    DUNDER_EXC_SAVE [rbp - SBN_EXC]
    mov rdi, [rbx]
    mov rsi, [rbx + ARG1]
    cmp qword [rbp - SBN_RIGHT], 0
    je .call
    xchg rdi, rsi
.call:
    call rax
    test rax, rax
    jnz .out
    EXC_RAISED_SINCE [rbp - SBN_EXC], rcx, .out
    lea rax, [rel notimpl_singleton]
    INCREF rax
.out:
    pop rbx
    leave
    ret
END_FUNC slot_binary

;; BINARY_METHODS suffix, slot -- slot_method_<suffix> and slot_method_r<suffix>
%macro BINARY_METHODS 2
DEF_FUNC_LOCAL slot_method_%1
    mov esi, PyNumberMethods.%2
    xor edx, edx
    leave
    jmp slot_binary
END_FUNC slot_method_%1
DEF_FUNC_LOCAL slot_method_r%1
    mov esi, PyNumberMethods.%2
    mov edx, 1
    leave
    jmp slot_binary
END_FUNC slot_method_r%1
%endmacro
;; slot_method_and, slot_method_rand ..(rdi = args, rsi = nargs) -> rax = the
;;   answer, or 0
BINARY_METHODS and, nb_and
BINARY_METHODS or, nb_or
BINARY_METHODS sub, nb_subtract
BINARY_METHODS xor, nb_xor

;; ============================================================================
;; type_add_slots(rdi = a static type, rsi = SL_* bits) -> nothing
;;
;; Add what the bits name to the type's dictionary, which is made when it has
;; none.
;; ============================================================================
TAS_TYPE  equ 8
TAS_MASK  equ 16
TAS_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC type_add_slots, TAS_FRAME
    push rbx
    push r12
    mov [rbp - TAS_TYPE], rdi
    mov [rbp - TAS_MASK], rsi
    mov rbx, [rdi + PyTypeObject.tp_dict]
    test rbx, rbx
    jnz .have_dict
    call dict_new
    mov rbx, rax
    mov rcx, [rbp - TAS_TYPE]
    mov [rcx + PyTypeObject.tp_dict], rax
.have_dict:
    lea r12, [rel slot_methods]
.method:
    mov rsi, [r12 + SlotMethod.name]
    test rsi, rsi
    jz .special
    mov rax, [r12 + SlotMethod.bit]
    test [rbp - TAS_MASK], rax
    jz .next
    mov rdi, rbx
    mov rdx, [r12 + SlotMethod.fn]
    mov rcx, [r12 + SlotMethod.nargs]
    mov r8, rcx
    call add_method_to_dict_checked
.next:
    add r12, SlotMethod_size
    jmp .method
.special:
    test qword [rbp - TAS_MASK], SL_NO_HASH
    jz .not_none
    mov rdi, rbx
    lea rsi, [rel mn___hash__]
    call dict_add_none
.not_none:
    test qword [rbp - TAS_MASK], SL_NEW
    jz .stamp
    mov rdi, rbx
    lea rsi, [rel slot_method_new]
    call dict_add_new
.stamp:
    mov rdi, [rbp - TAS_TYPE]
    pop r12
    pop rbx
    leave
    jmp type_stamp_methods
END_FUNC type_add_slots

;; ============================================================================
;; slot_types_init() -> nothing; every row of slot_types
;; ============================================================================
DEF_FUNC slot_types_init, 8             ; + 1 push = 16, 16-aligned
    push rbx
    lea rbx, [rel slot_types]
.type:
    mov rdi, [rbx]
    test rdi, rdi
    jz .done
    mov rsi, [rbx + 8]
    call type_add_slots
    add rbx, 16
    jmp .type
.done:
    pop rbx
    leave
    ret
END_FUNC slot_types_init

section .rodata
struc SlotMethod
    .bit:   resq 1
    .name:  resq 1
    .fn:    resq 1
    .nargs: resq 1                      ; with self
endstruc

align 8
slot_methods:
    dq SL_COMPARE, mn___lt__, slot_method_lt, 2
    dq SL_COMPARE, mn___le__, slot_method_le, 2
    dq SL_COMPARE, mn___eq__, slot_method_eq, 2
    dq SL_COMPARE, mn___ne__, slot_method_ne, 2
    dq SL_COMPARE, mn___gt__, slot_method_gt, 2
    dq SL_COMPARE, mn___ge__, slot_method_ge, 2
    dq SL_HASH, mn___hash__, slot_method_hash, 1
    dq SL_REPR, mn___repr__, slot_method_repr, 1
    dq SL_STR, mn___str__, slot_method_str, 1
    dq SL_SIZEOF, mn___sizeof__, object_method_sizeof, 1
    dq SL_GETATTR, mn___getattribute__, object_method_getattribute, 2
    dq SL_BOOL, mn___bool__, slot_method_bool, 1
    dq SL_SETOPS, mn___and__, slot_method_and, 2
    dq SL_SETOPS, mn___rand__, slot_method_rand, 2
    dq SL_SETOPS, mn___or__, slot_method_or, 2
    dq SL_SETOPS, mn___ror__, slot_method_ror, 2
    dq SL_SETOPS, mn___sub__, slot_method_sub, 2
    dq SL_SETOPS, mn___rsub__, slot_method_rsub, 2
    dq SL_SETOPS, mn___xor__, slot_method_xor, 2
    dq SL_SETOPS, mn___rxor__, slot_method_rxor, 2
    dq 0, 0, 0, 0

%macro SLOTS 2                          ; a type, its SL_* bits
    extern %1
    dq %1, %2
%endmacro

slot_types:
    SLOTS none_type, SL_COMPARE | SL_HASH | SL_REPR
    SLOTS notimpl_type, SL_BOOL | SL_REPR
    SLOTS ellipsis_type, SL_REPR
    SLOTS async_gen_type, SL_REPR | SL_SIZEOF
    SLOTS coro_type, SL_REPR | SL_SIZEOF
    SLOTS gen_type, SL_REPR | SL_SIZEOF
    SLOTS frame_object_type, SL_REPR | SL_SIZEOF
    SLOTS builtin_func_type, SL_COMPARE | SL_HASH | SL_REPR
    SLOTS method_wrapper_type, SL_COMPARE | SL_HASH | SL_REPR
    SLOTS method_type, SL_COMPARE | SL_HASH | SL_REPR | SL_GETATTR
    SLOTS func_type, SL_REPR | SL_NEW
    SLOTS classmethod_descriptor_type, SL_REPR
    SLOTS method_descriptor_type, SL_REPR
    SLOTS wrapper_descriptor_type, SL_REPR
    SLOTS getset_descr_type, SL_REPR
    SLOTS member_descr_type, SL_REPR
    SLOTS cell_type, SL_COMPARE | SL_NO_HASH | SL_REPR | SL_NEW
    SLOTS code_type, SL_COMPARE | SL_HASH | SL_REPR | SL_SIZEOF | SL_NEW
    SLOTS dict_keys_view_type, SL_COMPARE | SL_NO_HASH | SL_SETOPS
    SLOTS dict_items_view_type, SL_COMPARE | SL_NO_HASH | SL_SETOPS
    SLOTS mappingproxy_type, SL_COMPARE | SL_HASH | SL_STR
    SLOTS module_type, SL_REPR | SL_GETATTR
    SLOTS generic_alias_type, SL_COMPARE | SL_HASH | SL_GETATTR
    SLOTS union_type, SL_COMPARE | SL_HASH | SL_REPR | SL_GETATTR
    SLOTS namespace_type, SL_COMPARE | SL_NO_HASH
    SLOTS weakref_type, SL_COMPARE | SL_REPR
    SLOTS memoryview_type, SL_NEW
    SLOTS range_obj_type, SL_NEW
    SLOTS reversed_iter_type, SL_NEW
    SLOTS traceback_type, SL_NEW
    dq 0
