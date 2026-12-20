; objops.asm - the protocols behind a[b], a[b] = c, del a[b] and b in a, for
; every caller: the opcode handlers, _operator, and the modules.
;
; obj_binary_op, the arithmetic one, is in object.asm.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern call_iternext
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern exc_isinstance
extern generic_alias_new
extern get_iterator
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_richcompare_bool
extern set_exception
extern str_intern_cstr
extern type_type
extern value_type
extern notimpl_singleton
extern obj_binary_op

section .text

;; obj_getitem(rdi = an object, rsi = a key) -> rax = object[key]
;; Fails: 0
;;
;; PyObject_GetItem: the mapping slot, the sequence slot, and for a class its
;; __class_getitem__.
OGI_OBJ   equ 8
OGI_KEY   equ 16
OGI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC obj_getitem, OGI_FRAME
    V_TEST_PTR rdi, rax
    ja .refuse
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_as_mapping]
    test rcx, rcx
    jz .sequence
    mov rcx, [rcx + PyMappingMethods.mp_subscript]
    test rcx, rcx
    jz .sequence
    call rcx
    test rax, rax
    jz .answered_nothing
    leave
    ret
.answered_nothing:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    SET_EXC exc_TypeError_type, "subscript failed without an exception"
.fail:
    RET_NULL
    leave
    ret
.sequence:
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .class
    cmp qword [rcx + PySequenceMethods.sq_item], 0
    je .class
    mov [rbp - OGI_OBJ], rdi
    mov rdi, rsi
    call obj_as_index
    ERR_M1 .fail
    mov rdi, [rbp - OGI_OBJ]
    mov rsi, rax
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    call [rax + PySequenceMethods.sq_item]
    test rax, rax
    jz .answered_nothing
    leave
    ret
.class:
    ; "Is this a class" is the flag on its type, not a comparison with the
    ; metaclasses there happen to be.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .refuse
    CMP_SYM rdi, type_type
    jne .class_lookup
    call generic_alias_new      ; err: 0 is this function's too
    leave
    ret
.class_lookup:
    call class_getitem          ; err: 0 is this function's too
    leave
    ret
.refuse:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "'%T' object is not subscriptable"
    call exc_format
    leave
    ret
END_FUNC obj_getitem

;; class_getitem(rdi = a class, rsi = a key) -> rax = its
;;   __class_getitem__(key)
;; Fails: 0
CGI_CLS   equ 8
CGI_KEY   equ 16
CGI_TMP   equ 24
CGI_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL class_getitem, CGI_FRAME
    mov [rbp - CGI_CLS], rdi
    mov [rbp - CGI_KEY], rsi
    CSTRING rdi, "__class_getitem__"
    call str_intern_cstr
    mov [rbp - CGI_TMP], rax
    mov rdi, [rbp - CGI_CLS]
    mov rsi, rax
    call obj_getattr_opt        ; err: "absent" is told from "raised" below
    mov rdi, [rbp - CGI_TMP]
    mov [rbp - CGI_TMP], rax
    call obj_decref
    mov rdi, [rbp - CGI_TMP]
    test rdi, rdi
    jz .none
    LOAD_NONE rax
    cmp rdi, rax                ; None is as good as none
    je .refuse
    lea rsi, [rbp - CGI_KEY]
    mov edx, 1
    call obj_call_n             ; err: 0 is this function's too
    mov rdi, [rbp - CGI_TMP]
    mov [rbp - CGI_TMP], rax
    DECREF_V rdi, rcx
    mov rax, [rbp - CGI_TMP]
    leave
    ret
.none:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .out
.refuse:                        ; None is immortal: nothing to release
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "type '%N' is not subscriptable"
    mov rdx, [rbp - CGI_CLS]
    call exc_format
.out:
    RET_NULL
    leave
    ret
END_FUNC class_getitem

;; obj_setitem(rdi = an object, rsi = a key, rdx = a Value, or 0 to delete the
;;   item) -> rax = 0
;; Fails: -1
OSI_OBJ   equ 8
OSI_VAL   equ 16
OSI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC obj_setitem, OSI_FRAME
    V_TEST_PTR rdi, rax
    ja .refuse
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_as_mapping]
    test rcx, rcx
    jz .sequence
    mov rcx, [rcx + PyMappingMethods.mp_ass_subscript]
    test rcx, rcx
    jz .sequence
    call rcx
.answered:
    movsxd rax, eax
    test rax, rax
    jns .out
    cmp qword [gs:ThreadState.current_exception], 0
    jne .out
    SET_EXC exc_TypeError_type, \
            "item assignment failed without an exception"
.fail:
    mov rax, -1
.out:
    leave
    ret
.sequence:
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .refuse
    cmp qword [rcx + PySequenceMethods.sq_ass_item], 0
    je .refuse
    mov [rbp - OSI_OBJ], rdi
    mov [rbp - OSI_VAL], rdx
    mov rdi, rsi
    call obj_as_index
    ERR_M1 .fail
    mov rdi, [rbp - OSI_OBJ]
    mov rsi, rax
    mov rdx, [rbp - OSI_VAL]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    call [rax + PySequenceMethods.sq_ass_item]
    jmp .answered
.refuse:
    mov [rbp - OSI_OBJ], rdi
    CSTRING rcx, "'%T' object does not support item assignment"
    test rdx, rdx
    jnz .say
    ; Two wordings: for an index into something with sequence methods, as every
    ; class has, and for the rest.
    CSTRING rcx, "'%T' object does not support item deletion"
    V_TEST_PTR rdi, rax
    ja .say
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .sequence_methods
    cmp qword [rax + PyTypeObject.tp_as_sequence], 0
    je .say
.sequence_methods:
    mov rdi, rsi
    call value_type
    CSTRING rcx, "'%T' object does not support item deletion"
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz .say
    cmp qword [rax + PyNumberMethods.nb_index], 0
    je .say
    CSTRING rcx, "'%T' object doesn't support item deletion"
.say:
    lea rdi, [rel exc_TypeError_type]
    mov rsi, rcx
    mov rdx, [rbp - OSI_OBJ]
    call exc_format
    jmp .fail
END_FUNC obj_setitem

;; obj_contains(rdi = a container, rsi = a Value) -> rax = 1 if it holds the
;;   Value, else 0
;; Fails: -1
DEF_FUNC obj_contains
    V_TEST_PTR rdi, rax
    ja .search
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .search
    mov rax, [rax + PySequenceMethods.sq_contains]
    test rax, rax
    jz .search
    call rax
    movsxd rax, eax
    leave
    ret
.search:
    mov edx, SEARCH_CONTAINS
    call obj_search             ; err: -1 is this function's too
    leave
    ret
END_FUNC obj_contains

;; obj_search(rdi = an iterable, rsi = a Value, edx = SEARCH_*) -> rax = whether
;;   an item is or equals the Value, how many do, or the index of the first
;; Fails: -1
;;
;; _PySequence_IterSearch.
OSR_VAL   equ 8
OSR_OP    equ 16
OSR_EXC   equ 24
OSR_FRAME equ 32                ; + 4 pushes = 64, 16-aligned
DEF_FUNC obj_search, OSR_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - OSR_VAL], rsi
    mov [rbp - OSR_OP], rdx
    mov rbx, rdi
    DUNDER_EXC_SAVE [rbp - OSR_EXC]
    xor r12d, r12d              ; the count, or the index
    call get_iterator
    ERR_NULL .not_iterable
    mov rbx, rax
.next:
    mov rdi, rbx
    call call_iternext          ; err: an exception is told apart at .ended
    test rax, rax
    jz .ended
    mov r13, rax
    mov rdi, rax
    mov rsi, [rbp - OSR_VAL]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 is told apart below
    movsxd r14, eax
    DECREF_V r13, rcx
    test r14, r14
    js .fail
    jz .no
    cmp qword [rbp - OSR_OP], SEARCH_COUNT
    jne .found
.count:
    inc r12
    jmp .next
.no:
    cmp qword [rbp - OSR_OP], SEARCH_INDEX
    je .count
    jmp .next
.found:
    cmp qword [rbp - OSR_OP], SEARCH_INDEX
    je .done
    mov r12d, 1
    jmp .done
.ended:
    EXC_RAISED_SINCE [rbp - OSR_EXC], rcx, .fail
    cmp qword [rbp - OSR_OP], SEARCH_INDEX
    jne .done
    SET_EXC exc_ValueError_type, "sequence.index(x): x not in sequence"
.fail:
    mov r12, -1
.done:
    mov rdi, rbx
    call obj_decref
.out:
    mov rax, r12
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_iterable:
    mov r12, -1
    mov rdi, [gs:ThreadState.current_exception]
    lea rsi, [rel exc_TypeError_type]
    call exc_isinstance         ; err: a static type cannot fail
    test eax, eax
    jz .out
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "argument of type '%T' is not iterable"
    mov rdx, rbx
    call exc_format
    jmp .out
END_FUNC obj_search

;; obj_concat(rdi = a sequence, rsi = another, edx = 1 for +=, else 0) -> rax =
;;   the two joined
;; Fails: 0
;;
;; PySequence_Concat and PySequence_InPlaceConcat: the sequence's own method
;; first, then what + does if both are sequences.
OCC_LEFT  equ 8
OCC_RIGHT equ 16
OCC_OP    equ 24
OCC_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC obj_concat, OCC_FRAME
    mov [rbp - OCC_LEFT], rdi
    mov [rbp - OCC_RIGHT], rsi
    mov [rbp - OCC_OP], rdx
    V_TEST_PTR rdi, rax
    ja .refuse
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .number
    test edx, edx
    jz .plain
    mov rax, [rcx + PySequenceMethods.sq_inplace_concat]
    test rax, rax
    jnz .call
.plain:
    mov rax, [rcx + PySequenceMethods.sq_concat]
    test rax, rax
    jz .number
.call:
    call rax
    test rax, rax
    jz .declined
    CMP_SYM rax, notimpl_singleton
    je .refuse
.out:
    leave
    ret
.declined:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .out
    jmp .refuse
.number:
    call is_sequence
    test eax, eax
    jz .refuse
    mov rdi, [rbp - OCC_RIGHT]
    call is_sequence
    test eax, eax
    jz .refuse
    mov rdi, [rbp - OCC_LEFT]
    mov rsi, [rbp - OCC_RIGHT]
    imul edx, dword [rbp - OCC_OP], 13 ; NB_INPLACE_ADD
    or edx, NB_CONCAT
    call obj_binary_op          ; err: 0 is this function's too
    leave
    ret
.refuse:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "'%T' object can't be concatenated"
    mov rdx, [rbp - OCC_LEFT]
    call exc_format
    leave
    ret
END_FUNC obj_concat

;; is_sequence(rdi = a Value) -> eax = 1 if it has items by index and is not a
;;   dict, else 0
;;
;; A class with __getitem__ has it as a mapping's slot here, and as both there.
;; ABI: leaf
DEF_FUNC_BARE_LOCAL is_sequence
    xor eax, eax
    V_TEST_PTR rdi, rcx
    ja .out
    mov rcx, [rdi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jnz .out
    mov rdx, [rcx + PyTypeObject.tp_as_sequence]
    test rdx, rdx
    jz .class
    cmp qword [rdx + PySequenceMethods.sq_item], 0
    jne .yes
.class:
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .out
    mov rdx, [rcx + PyTypeObject.tp_as_mapping]
    test rdx, rdx
    jz .out
    cmp qword [rdx + PyMappingMethods.mp_subscript], 0
    je .out
.yes:
    mov eax, 1
.out:
    ret
END_FUNC is_sequence

;; obj_unary_op(rdi = a Value, esi = the operator's offset in PyNumberMethods,
;;   rdx = its symbol, for the refusal) -> rax = the result
;; Fails: 0
OUO_OBJ   equ 8
OUO_SLOT  equ 16
OUO_SYM   equ 24
OUO_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC obj_unary_op, OUO_FRAME
    mov [rbp - OUO_OBJ], rdi
    mov [rbp - OUO_SLOT], rsi
    mov [rbp - OUO_SYM], rdx
    call value_type
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz .refuse
    mov ecx, [rbp - OUO_SLOT]
    mov rax, [rax + rcx]
    test rax, rax
    jz .refuse
    mov rdi, [rbp - OUO_OBJ]
    call rax
    ERR_PENDING .out
    test rax, rax
    jz .refuse                  ; the slot of a class without the method
.out:
    leave
    ret
.refuse:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "bad operand type for unary %s: '%T'"
    mov rdx, [rbp - OUO_SYM]
    mov rcx, [rbp - OUO_OBJ]
    call exc_format
    leave
    ret
END_FUNC obj_unary_op
