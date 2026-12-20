; operatormod.asm - the _operator module: the operators as functions, and
; itemgetter, attrgetter and methodcaller.
;
; The operators themselves are elsewhere (obj_binary_op, objops.asm); what is
; here takes a call's arguments to them.  The three types have itertools'
; object layout and share its helpers.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "methodinit.inc"
%include "itertools.inc"

extern dict_add_new
extern async_import_attr
extern bool_false
extern bool_true
extern builtin_abs
extern builtin_getattr
extern core_publish
extern core_publish_str
extern dict_new
extern dict_set
extern exc_BufferError_type
extern exc_TypeError_type
extern exc_format
extern it_args
extern it_build
extern it_clear
extern it_dealloc
extern it_n
extern it_pair
extern it_traverse
extern list_append_own
extern list_new
extern module_new
extern mn___getattribute__
extern mn___reduce__
extern mn___repr__
extern mn___call__
extern new_from_slot
extern obj_as_index_object
extern obj_binary_op
extern obj_call_n
extern obj_concat
extern obj_contains
extern obj_decref
extern obj_getitem
extern obj_is_true
extern obj_length_hint_or
extern obj_richcompare
extern obj_search
extern obj_setitem
extern obj_unary_op
extern pk_call_kw
extern pk_dict_next
extern PyBuffer_Release
extern PyObject_GetBuffer
extern repr_check_active
extern repr_pop
extern repr_push
extern set_exception
extern str_from_cstr_heap
extern str_intern
extern str_intern_bytes
extern str_method_join
extern str_type
extern str_vformat
extern tuple_new
extern tuple_type
extern type_stamp_methods
extern type_type
extern val_from_i64

section .text

;; ############################################################################
;; The functions: (rdi = args, rsi = how many) -> rax = a Value, 0 for failure
;; ############################################################################

; _operator's name, then the NB_ index.
%macro OPERATOR_BINARIES 1
    %1 add, 0
    %1 and_, 1
    %1 floordiv, 2
    %1 lshift, 3
    %1 matmul, 4
    %1 mul, 5
    %1 mod, 6
    %1 or_, 7
    %1 pow, 8
    %1 rshift, 9
    %1 sub, 10
    %1 truediv, 11
    %1 xor, 12
    %1 iadd, 13
    %1 iand, 14
    %1 ifloordiv, 15
    %1 ilshift, 16
    %1 imatmul, 17
    %1 imul, 18
    %1 imod, 19
    %1 ior, 20
    %1 ipow, 21
    %1 irshift, 22
    %1 isub, 23
    %1 itruediv, 24
    %1 ixor, 25
%endmacro

%macro DEF_OPERATOR_BINARY 2
;; operator_%1(rdi = args) -> rax = the result
;; Fails: 0
DEF_FUNC_BARE_LOCAL operator_%1
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    mov edx, %2
    jmp obj_binary_op
END_FUNC operator_%1
%endmacro
OPERATOR_BINARIES DEF_OPERATOR_BINARY

%macro OPERATOR_COMPARES 1
    %1 lt, PY_LT
    %1 le, PY_LE
    %1 eq, PY_EQ
    %1 ne, PY_NE
    %1 gt, PY_GT
    %1 ge, PY_GE
%endmacro

%macro DEF_OPERATOR_COMPARE 2
;; operator_%1(rdi = args) -> rax = the result
;; Fails: 0
DEF_FUNC_BARE_LOCAL operator_%1
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    mov edx, %2
    jmp obj_richcompare
END_FUNC operator_%1
%endmacro
OPERATOR_COMPARES DEF_OPERATOR_COMPARE

%macro DEF_OPERATOR_UNARY 3
;; operator_%1(rdi = args) -> rax = the result
;; Fails: 0
DEF_FUNC_LOCAL operator_%1
    mov rdi, [rdi]
    mov esi, PyNumberMethods.%2
    CSTRING rdx, %3
    call obj_unary_op           ; err: 0 is this function's too
    leave
    ret
END_FUNC operator_%1
%endmacro
DEF_OPERATOR_UNARY neg, nb_negative, "-"
DEF_OPERATOR_UNARY pos, nb_positive, "+"
DEF_OPERATOR_UNARY invert, nb_invert, "~"

;; operator_index(rdi = args) -> rax = the object as an int
;; Fails: 0
DEF_FUNC_BARE_LOCAL operator_index
    mov rdi, [rdi]
    jmp obj_as_index_object
END_FUNC operator_index

; rax = the bool of eax, which is 0 or 1
%macro BOOL_OF_EAX 0
    lea rcx, [rel bool_true]
    test eax, eax
    lea rax, [rel bool_false]
    cmovnz rax, rcx
%endmacro

;; operator_truth(rdi = args) -> rax = bool(x)
;; Fails: 0
DEF_FUNC_LOCAL operator_truth
    mov rdi, [rdi]
    call obj_is_true
    ERR_M1 .fail
    BOOL_OF_EAX
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC operator_truth

;; operator_not_(rdi = args) -> rax = not x
;; Fails: 0
DEF_FUNC_LOCAL operator_not_
    mov rdi, [rdi]
    call obj_is_true
    ERR_M1 .fail
    xor eax, 1
    BOOL_OF_EAX
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC operator_not_

;; operator_is_(rdi = args) -> rax = whether the two are one object
;; ABI: leaf
DEF_FUNC_BARE_LOCAL operator_is_
    mov rcx, [rdi]
    xor eax, eax
    cmp rcx, [rdi + ARG1]
    sete al
    BOOL_OF_EAX
    ret
END_FUNC operator_is_

;; operator_is_not(rdi = args) -> rax = whether the two are two objects
;; ABI: leaf
DEF_FUNC_BARE_LOCAL operator_is_not
    mov rcx, [rdi]
    xor eax, eax
    cmp rcx, [rdi + ARG1]
    setne al
    BOOL_OF_EAX
    ret
END_FUNC operator_is_not

;; operator_concat(rdi = args) -> rax = a + b, for sequences
;; Fails: 0
DEF_FUNC_BARE_LOCAL operator_concat
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    xor edx, edx
    jmp obj_concat
END_FUNC operator_concat

;; operator_iconcat(rdi = args) -> rax = a += b, for sequences
;; Fails: 0
DEF_FUNC_BARE_LOCAL operator_iconcat
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    mov edx, 1
    jmp obj_concat
END_FUNC operator_iconcat

;; operator_contains(rdi = args) -> rax = b in a
;; Fails: 0
DEF_FUNC_LOCAL operator_contains
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call obj_contains
    ERR_M1 .fail
    BOOL_OF_EAX
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC operator_contains

%macro DEF_OPERATOR_SEARCH 2
;; operator_%1(rdi = args) -> rax = the count or the index
;; Fails: 0
DEF_FUNC_LOCAL operator_%1
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    mov edx, %2
    call obj_search
    ERR_M1 .fail
    mov rdi, rax
    call val_from_i64
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC operator_%1
%endmacro
DEF_OPERATOR_SEARCH countOf, SEARCH_COUNT
DEF_OPERATOR_SEARCH indexOf, SEARCH_INDEX

;; operator_getitem(rdi = args) -> rax = a[b]
;; Fails: 0
DEF_FUNC_BARE_LOCAL operator_getitem
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    jmp obj_getitem
END_FUNC operator_getitem

;; operator_setitem(rdi = args) -> rax = None, with a[b] = c done
;; Fails: 0
DEF_FUNC_LOCAL operator_setitem
    mov rdx, [rdi + ARG2]
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call obj_setitem
    ERR_M1 .fail
    LOAD_NONE rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC operator_setitem

;; operator_delitem(rdi = args) -> rax = None, with a[b] deleted
;; Fails: 0
DEF_FUNC_LOCAL operator_delitem
    xor edx, edx
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call obj_setitem
    ERR_M1 .fail
    LOAD_NONE rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC operator_delitem

;; operator_length_hint(rdi = args, rsi = how many) -> rax = the hint
;; Fails: 0
OLN_ARGS  equ 8
OLN_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL operator_length_hint, OLN_FRAME
    mov [rbp - OLN_ARGS], rdi
    xor eax, eax
    cmp rsi, 2
    jb .have_default
    mov rdi, [rdi + ARG1]
    call it_n
    ERR_M1 .fail
.have_default:
    mov rdi, [rbp - OLN_ARGS]
    mov rdi, [rdi]
    mov rsi, rax
    call obj_length_hint_or
    ERR_M1 .fail
    mov rdi, rax
    call val_from_i64
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC operator_length_hint

;; operator_call(rdi = args, rsi = how many) -> rax = args[0](*args[1:])
;; Fails: 0
;;
;; Keywords are still pending, and go to the call as they are.
DEF_FUNC_BARE_LOCAL operator_call
    mov rdx, [gs:ThreadState.kw_names_pending]
    mov rcx, rsi
    test rdx, rdx
    jz .counted
    sub rcx, [rdx + PyTupleObject.ob_size]
.counted:
    test rcx, rcx
    jz .none
    lea rdx, [rsi - 1]
    lea rsi, [rdi + ARG1]
    mov rdi, [rdi]
    jmp obj_call_n
.none:
    mov qword [gs:ThreadState.kw_names_pending], 0
    sub rsp, 8
    SET_EXC exc_TypeError_type, "call expected at least 1 argument, got 0"
    add rsp, 8
    RET_NULL
    ret
END_FUNC operator_call

;; operator_compare_digest(rdi = args) -> rax = whether two strings or two
;;   buffers are equal, in a time that does not say where they differ
;; Fails: 0
OCD_ARGS  equ 8
OCD_RES   equ 16
OCD_A     equ 16 + Py_buffer_size
OCD_B     equ 16 + 2*Py_buffer_size
OCD_FRAME equ ((OCD_B + 15) / 16) * 16  ; + 0 pushes, 16-aligned
DEF_FUNC operator_compare_digest, OCD_FRAME
    mov [rbp - OCD_ARGS], rdi
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .buffers
    V_TEST_PTR rsi, rax
    ja .buffers
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .buffers
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .buffers
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, [rdi + PyStrObject.ob_length]
    jne .not_ascii
    mov rcx, [rsi + PyStrObject.ob_size]
    cmp rcx, [rsi + PyStrObject.ob_length]
    jne .not_ascii
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [rsi + PyStrObject.data]
    call digest_equal
    BOOL_OF_EAX
    leave
    ret
.not_ascii:
    FAIL exc_TypeError_type, "comparing strings with non-ASCII characters is not supported", .fail

.buffers:
    call has_buffer
    mov ecx, eax
    mov rdi, rsi
    call has_buffer
    or eax, ecx
    jz .unsupported
    mov rdi, [rbp - OCD_ARGS]
    mov rdi, [rdi]
    lea rsi, [rbp - OCD_A]
    xor edx, edx                ; PyBUF_SIMPLE
    call PyObject_GetBuffer
    movsxd rax, eax
    ERR_M1 .fail
    cmp dword [rbp - OCD_A + Py_buffer.ndim], 1
    jg .many_a
    mov rdi, [rbp - OCD_ARGS]
    mov rdi, [rdi + ARG1]
    lea rsi, [rbp - OCD_B]
    xor edx, edx
    call PyObject_GetBuffer
    movsxd rax, eax
    ERR_M1 .fail_a
    cmp dword [rbp - OCD_B + Py_buffer.ndim], 1
    jg .many_b
    mov rdi, [rbp - OCD_A + Py_buffer.buf]
    mov rdx, [rbp - OCD_A + Py_buffer.len]
    mov rsi, [rbp - OCD_B + Py_buffer.buf]
    mov rcx, [rbp - OCD_B + Py_buffer.len]
    call digest_equal
    BOOL_OF_EAX
    mov [rbp - OCD_RES], rax
    lea rdi, [rbp - OCD_B]
    call PyBuffer_Release
    lea rdi, [rbp - OCD_A]
    call PyBuffer_Release
    mov rax, [rbp - OCD_RES]
    leave
    ret
.unsupported:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "unsupported operand types(s) or combination of types: '%T' and '%T'"
    mov rcx, [rbp - OCD_ARGS]
    mov rdx, [rcx]
    mov rcx, [rcx + ARG1]
    call exc_format
    jmp .fail
.many_b:
    lea rdi, [rbp - OCD_B]
    call PyBuffer_Release
.many_a:
    SET_EXC exc_BufferError_type, "Buffer must be single dimension"
.fail_a:
    lea rdi, [rbp - OCD_A]
    call PyBuffer_Release
.fail:
    RET_NULL
    leave
    ret
END_FUNC operator_compare_digest

;; has_buffer(rdi = a Value) -> eax = 1 if it gives its bytes out, else 0
;; Keeps rcx and rsi.
;; ABI: leaf
DEF_FUNC_BARE_LOCAL has_buffer
    xor eax, eax
    V_TEST_PTR rdi, rdx
    ja .out
    mov rdx, [rdi + PyObject.ob_type]
    mov rdx, [rdx + PyTypeObject.tp_as_buffer]
    test rdx, rdx
    jz .out
    cmp qword [rdx + PyBufferProcs.bf_getbuffer], 0
    setne al
.out:
    ret
END_FUNC has_buffer

;; digest_equal(rdi, rdx = bytes and their length, rsi, rcx = the others)
;;   -> eax = 1 if they are the same, else 0
;; ABI: leaf
;;
;; The second is gone through to its end whatever it is compared with, itself if
;; the lengths differ, so the time depends on its length alone.
DEF_FUNC_BARE_LOCAL digest_equal
    xor eax, eax
    cmp rdx, rcx
    setne al
    cmovne rdi, rsi
    xor edx, edx
.next:
    cmp rdx, rcx
    jae .compared
    mov r8b, [rdi + rdx]
    xor r8b, [rsi + rdx]
    or al, r8b
    inc rdx
    jmp .next
.compared:
    test al, al
    sete al
    movzx eax, al
    ret
END_FUNC digest_equal

;; ############################################################################
;; itemgetter, attrgetter, methodcaller
;;
;; .x is how many items or names a getter has.
;; ############################################################################

GET_ITEM  equ IT_SLOT(0)        ; itemgetter: the item, or a tuple of several
GET_NAMES equ IT_SLOT(0)        ; attrgetter: a tuple of the names, as given
GET_PATHS equ IT_SLOT(1)        ; ... and of what to look up for each: the
                                ; name, or a tuple of the parts between dots
CALL_NAME equ IT_SLOT(0)        ; methodcaller
CALL_ARGS equ IT_SLOT(1)        ; a tuple
CALL_KW   equ IT_SLOT(2)        ; a dict, or 0

;; getter_tuple(rdi = Values, rsi = how many) -> rax = a tuple of them
DEF_FUNC_LOCAL getter_tuple
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call tuple_new
    mov rdx, [rax + PyTupleObject.ob_item]
    xor ecx, ecx
.next:
    cmp rcx, r12
    jae .out
    mov rsi, [rbx + rcx*8]
    INCREF_V rsi, rdi
    mov [rdx + rcx*8], rsi
    inc rcx
    jmp .next
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC getter_tuple

; The arguments of getter %1's __new__: r12 = them, rsi = how many, rbx = the
; class.  At least one, and no keywords.
%macro GETTER_NEW_ARGS 1
    mov rbx, rdi
    mov r12, rsi
    mov rsi, rdx
    lea rdx, [rel operator_%1_type]
    CSTRING rcx, %str(%1)
    mov r8d, 1
    mov r9, rsi
    cmp r9, 1
    adc r9, 0                   ; "expected 1 argument, got 0"
    call it_args
    ERR_M1 .fail
    mov rsi, rax
%endmacro

; One argument to a call of getter %1: rdx = how many it was given.
%macro GETTER_CALL_ARGS 1
    cmp rdx, 1
    jne %%count
    cmp qword [gs:ThreadState.kw_names_pending], 0
    je %%one
%%count:
    lea rdi, [rel operator_%1_type]
    mov rsi, rdx
    mov rdx, rdi
    CSTRING rcx, %str(%1)
    mov r8d, 1
    mov r9d, 1
    call it_args
    ERR_M1 .fail
%%one:
%endmacro

;; itemgetter_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   itemgetter
;; Fails: 0
IGN_ITEM  equ 8
IGN_N     equ 16
IGN_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL itemgetter_new, IGN_FRAME
    push rbx
    push r12
    GETTER_NEW_ARGS itemgetter
    mov [rbp - IGN_N], rsi
    mov rax, [r12]
    INCREF_V rax, rcx
    cmp rsi, 1
    je .have_item
    DECREF_V rax, rcx
    mov rdi, r12
    mov rsi, [rbp - IGN_N]
    call getter_tuple
.have_item:
    mov [rbp - IGN_ITEM], rax
    mov rdi, rbx
    lea rsi, [rbp - IGN_ITEM]
    mov edx, 1
    call it_build
    mov rcx, [rbp - IGN_N]
    mov [rax + ItObj.x], rcx
.out:
    pop r12
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC itemgetter_new

;; itemgetter_call(rdi = itemgetter, rsi = args, rdx = how many) -> rax = the
;;   item, or a tuple of them
;; Fails: 0
DEF_FUNC_LOCAL itemgetter_call
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    GETTER_CALL_ARGS itemgetter
    mov r12, [r12]
    cmp qword [rbx + ItObj.x], 1
    jne .several
    mov rsi, [rbx + GET_ITEM]
    ; A tuple and an index into it: what a sort's key is.
    V_TEST_PTR r12, rax
    ja .get
    IS_OBJ_TYPE r12, tuple_type
    jne .get
    V_IS_INT rsi, rax
    jb .get
    mov rax, rsi
    V_TO_I64 rax
    cmp rax, [r12 + PyTupleObject.ob_size]
    jae .get                    ; a negative one is larger than any size
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov rax, [rcx + rax*8]
    INCREF_V rax, rcx
    jmp .out
.get:
    mov rdi, r12
    call obj_getitem            ; err: 0 is this function's too
    jmp .out
.several:
    mov rdi, [rbx + ItObj.x]
    call tuple_new
    mov r13, rax
    xor r14d, r14d
.next:
    cmp r14, [rbx + ItObj.x]
    jae .filled
    mov rsi, [rbx + GET_ITEM]
    mov rsi, [rsi + PyTupleObject.ob_item]
    mov rsi, [rsi + r14*8]
    mov rdi, r12
    call obj_getitem
    ERR_NULL .drop
    mov rcx, [r13 + PyTupleObject.ob_item]
    mov [rcx + r14*8], rax
    inc r14
    jmp .next
.filled:
    mov rax, r13
    jmp .out
.drop:
    mov rdi, r13
    call obj_decref
.fail:
    RET_NULL
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC itemgetter_call

;; attr_path(rdi = a str, what attrgetter was given) -> rax = it interned, or a
;;   tuple of its parts if it has dots
DEF_FUNC_LOCAL attr_path, 8     ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rcx, [rbx + PyStrObject.ob_size]
    xor eax, eax                ; how many dots
    xor edx, edx
.count:
    cmp rdx, rcx
    jae .counted
    cmp byte [rbx + PyStrObject.data + rdx], '.'
    jne .no_dot
    inc rax
.no_dot:
    inc rdx
    jmp .count
.counted:
    test rax, rax
    jz .plain
    lea rdi, [rax + 1]
    call tuple_new
    mov r12, rax
    xor r13d, r13d              ; which part
    xor r14d, r14d              ; where it starts
.part:
    mov r15, r14
.scan:
    cmp r15, [rbx + PyStrObject.ob_size]
    jae .ended
    cmp byte [rbx + PyStrObject.data + r15], '.'
    je .ended
    inc r15
    jmp .scan
.ended:
    lea rdi, [rbx + PyStrObject.data + r14]
    mov rsi, r15
    sub rsi, r14
    call str_intern_bytes
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov [rcx + r13*8], rax
    inc r13
    lea r14, [r15 + 1]
    cmp r13, [r12 + PyTupleObject.ob_size]
    jb .part
    mov rax, r12
    jmp .out
.plain:
    mov rdi, rbx
    call str_intern
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC attr_path

; Go to %2 unless the Value in %1 is a str.  Uses rax and rcx.
%macro STR_OR 2
    V_TEST_PTR %1, rax
    ja %2
    mov rax, [%1 + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, %2
%endmacro

;; attrgetter_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   attrgetter
;; Fails: 0
AGN_PATHS equ 8                 ; the two Values it_build takes
AGN_NAMES equ 16
AGN_FRAME equ 24                ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL attrgetter_new, AGN_FRAME
    push rbx
    push r12
    push r13
    GETTER_NEW_ARGS attrgetter
    mov r13, rsi
    xor edx, edx
.check:
    mov rdi, [r12 + rdx*8]
    STR_OR rdi, .not_str
    inc rdx
    cmp rdx, r13
    jb .check
    mov rdi, r12
    mov rsi, r13
    call getter_tuple
    mov [rbp - AGN_NAMES], rax
    mov rdi, r13
    call tuple_new
    mov [rbp - AGN_PATHS], rax
    xor r13d, r13d
.name:
    mov rdi, [r12 + r13*8]
    call attr_path
    mov rcx, [rbp - AGN_PATHS]
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rdx + r13*8], rax
    inc r13
    cmp r13, [rcx + PyTupleObject.ob_size]
    jb .name
    mov rdi, rbx
    lea rsi, [rbp - AGN_NAMES]
    mov edx, 2
    call it_build
    mov [rax + ItObj.x], r13
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_str:
    SET_EXC exc_TypeError_type, "attribute name must be a string"
.fail:
    RET_NULL
    jmp .out
END_FUNC attrgetter_new

;; attr_follow(rdi = an object, rsi = what attr_path made) -> rax = the
;;   attribute
;; Fails: 0
AFO_NAME  equ 8
AFO_OBJ   equ 16
AFO_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL attr_follow, AFO_FRAME
    push rbx
    push r12
    IS_OBJ_TYPE rsi, tuple_type
    je .dotted
    mov [rbp - AFO_OBJ], rdi
    mov [rbp - AFO_NAME], rsi
    lea rdi, [rbp - AFO_OBJ]
    mov esi, 2
    call builtin_getattr        ; err: 0 is this function's too
    jmp .out
.dotted:
    mov rbx, rsi
    xor r12d, r12d
    mov rax, rdi
    INCREF_V rax, rcx
.next:
    mov [rbp - AFO_OBJ], rax
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov rcx, [rcx + r12*8]
    mov [rbp - AFO_NAME], rcx
    lea rdi, [rbp - AFO_OBJ]
    mov esi, 2
    call builtin_getattr        ; err: 0 is passed on below
    mov rdi, [rbp - AFO_OBJ]
    mov [rbp - AFO_OBJ], rax
    DECREF_V rdi, rcx
    mov rax, [rbp - AFO_OBJ]
    test rax, rax
    jz .out
    inc r12
    cmp r12, [rbx + PyTupleObject.ob_size]
    jb .next
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC attr_follow

;; attrgetter_call(rdi = attrgetter, rsi = args, rdx = how many) -> rax = the
;;   attribute, or a tuple of them
;; Fails: 0
DEF_FUNC_LOCAL attrgetter_call
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    GETTER_CALL_ARGS attrgetter
    mov r12, [r12]
    mov r14, [rbx + GET_PATHS]
    cmp qword [rbx + ItObj.x], 1
    jne .several
    mov rdi, r12
    mov rsi, [r14 + PyTupleObject.ob_item]
    mov rsi, [rsi]
    call attr_follow            ; err: 0 is this function's too
    jmp .out
.several:
    mov rdi, [rbx + ItObj.x]
    call tuple_new
    mov r13, rax
    xor ebx, ebx
.next:
    cmp rbx, [r14 + PyTupleObject.ob_size]
    jae .filled
    mov rdi, r12
    mov rsi, [r14 + PyTupleObject.ob_item]
    mov rsi, [rsi + rbx*8]
    call attr_follow
    ERR_NULL .drop
    mov rcx, [r13 + PyTupleObject.ob_item]
    mov [rcx + rbx*8], rax
    inc rbx
    jmp .next
.filled:
    mov rax, r13
    jmp .out
.drop:
    mov rdi, r13
    call obj_decref
.fail:
    RET_NULL
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC attrgetter_call

; Answer "X(...)" for the object in rbx if its repr is already being made, and
; say that it is otherwise.  %1 is the frame slot for the arguments.
%macro REPR_ENTER 1
    mov rdi, rbx
    call repr_check_active
    test eax, eax
    jnz .recursive
    call repr_push
    ERR_M1 .fail
    mov rax, [rbx + PyObject.ob_type]
    mov [rbp - %1], rax
%endmacro

%macro REPR_RECURSIVE 1
.recursive:
    mov rax, [rbx + PyObject.ob_type]
    mov [rbp - %1], rax
    CSTRING rdi, "%N(...)"
    lea rsi, [rbp - %1]
    call str_vformat            ; err: 0 is this function's too
    jmp .out
%endmacro

;; getter_repr(rdi = an itemgetter or attrgetter) -> rax = its repr
;; Fails: 0
GRP_ARG   equ 8                 ; str_vformat's arguments
GRP_TYPE  equ 16
GRP_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL getter_repr, GRP_FRAME
    push rbx
    mov rbx, rdi
    REPR_ENTER GRP_TYPE
    mov rdx, [rbx + IT_SLOT(0)]
    CSTRING rdi, "%N%R"
    cmp qword [rbx + ItObj.x], 1
    jne .format
    CSTRING rdi, "%N(%R)"
    IS_TYPE rax, operator_attrgetter_type
    jne .format
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov rdx, [rdx]
.format:
    mov [rbp - GRP_ARG], rdx
    lea rsi, [rbp - GRP_TYPE]
    call str_vformat            ; err: 0 is this function's too
    call repr_pop
.out:
    pop rbx
    leave
    ret
    REPR_RECURSIVE GRP_TYPE
.fail:
    RET_NULL
    jmp .out
END_FUNC getter_repr

;; operator_getter_method_reduce(rdi = args) -> rax = (type(self), its
;;   arguments)
;; Fails: 0
DEF_FUNC_LOCAL operator_getter_method_reduce, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov rax, [rbx + IT_SLOT(0)]
    INCREF_V rax, rcx
    IS_OBJ_TYPE rbx, operator_attrgetter_type
    je .have_args
    cmp qword [rbx + ItObj.x], 1
    jne .have_args
    DECREF_V rax, rcx
    lea rdi, [rbx + IT_SLOT(0)]
    mov esi, 1
    call getter_tuple
.have_args:
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    INCREF rdi
    call it_pair                ; err: 0 is this function's too
    pop rbx
    leave
    ret
END_FUNC operator_getter_method_reduce

;; methodcaller_new(rdi = class, rsi = args, rdx = how many, keyword values
;;   included) -> rax = a methodcaller
;; Fails: 0
MCN_KW    equ 8                 ; the three Values it_build takes
MCN_ARGS  equ 16
MCN_NAME  equ 24
MCN_NAMES equ 32                ; the keywords' names, borrowed
MCN_NPOS  equ 40
MCN_FRAME equ 40                ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL methodcaller_new, MCN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov qword [rbp - MCN_KW], 0
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - MCN_NAMES], rax
    test rax, rax
    jz .counted
    sub rdx, [rax + PyTupleObject.ob_size]
.counted:
    mov [rbp - MCN_NPOS], rdx
    test rdx, rdx
    jz .too_few
    mov rdi, [r12]
    STR_OR rdi, .not_str
    cmp qword [rbp - MCN_NAMES], 0
    je .no_keywords
    call dict_new
    mov [rbp - MCN_KW], rax
    xor r13d, r13d
.keyword:
    mov rcx, [rbp - MCN_NAMES]
    cmp r13, [rcx + PyTupleObject.ob_size]
    jae .no_keywords
    mov rdi, [rbp - MCN_KW]
    mov rsi, [rcx + PyTupleObject.ob_item]
    mov rsi, [rsi + r13*8]
    mov rdx, [rbp - MCN_NPOS]
    add rdx, r13
    mov rdx, [r12 + rdx*8]
    call dict_set
    ERR_M1 .drop
    inc r13
    jmp .keyword
.no_keywords:
    mov rdi, [r12]
    call str_intern
    mov [rbp - MCN_NAME], rax
    lea rdi, [r12 + ARG1]
    mov rsi, [rbp - MCN_NPOS]
    dec rsi
    call getter_tuple
    mov [rbp - MCN_ARGS], rax
    mov rdi, rbx
    lea rsi, [rbp - MCN_NAME]
    mov edx, 3
    call it_build
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.too_few:
    SET_EXC exc_TypeError_type, "methodcaller needs at least one argument, the method name"
    jmp .fail
.not_str:
    SET_EXC exc_TypeError_type, "method name must be a string"
    jmp .fail
.drop:
    mov rdi, [rbp - MCN_KW]
    call obj_decref
.fail:
    RET_NULL
    jmp .out
END_FUNC methodcaller_new

;; methodcaller_call(rdi = methodcaller, rsi = args, rdx = how many) -> rax =
;;   what the method gives
;; Fails: 0
MCC_NAME  equ 8
MCC_OBJ   equ 16
MCC_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL methodcaller_call, MCC_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    GETTER_CALL_ARGS methodcaller
    mov rax, [r12]
    mov [rbp - MCC_OBJ], rax
    mov rax, [rbx + CALL_NAME]
    mov [rbp - MCC_NAME], rax
    lea rdi, [rbp - MCC_OBJ]
    mov esi, 2
    call builtin_getattr
    ERR_NULL .fail
    mov r12, rax
    mov rdi, rax
    mov rsi, [rbx + CALL_ARGS]
    mov rdx, [rbx + CALL_KW]
    test rdx, rdx
    jnz .keywords
    mov rdx, [rsi + PyTupleObject.ob_size]
    mov rsi, [rsi + PyTupleObject.ob_item]
    call obj_call_n             ; err: passed on once the method is released
    jmp .called
.keywords:
    call pk_call_kw             ; err: passed on once the method is released
.called:
    mov rdi, r12
    mov r12, rax
    DECREF_V rdi, rcx
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC methodcaller_call

;; methodcaller_repr(rdi = methodcaller) -> rax = its repr
;; Fails: 0
MRP_VAL   equ 8                 ; str_vformat's arguments
MRP_KEY   equ 16
MRP_LIST  equ 24                ; str.join's
MRP_SEP   equ 32
MRP_FRAME equ 40                ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL methodcaller_repr, MRP_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    REPR_ENTER MRP_KEY
    xor edi, edi
    call list_new
    mov r12, rax
    mov rax, [rbx + CALL_NAME]
    mov [rbp - MRP_VAL], rax
    xor r13d, r13d
.argument:
    CSTRING rdi, "%R"
    lea rsi, [rbp - MRP_VAL]
    call str_vformat
    ERR_NULL .drop
    mov rdi, r12
    mov rsi, rax
    call list_append_own
    ERR_M1 .drop
    mov rcx, [rbx + CALL_ARGS]
    cmp r13, [rcx + PyTupleObject.ob_size]
    jae .arguments_done
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rcx, [rcx + r13*8]
    mov [rbp - MRP_VAL], rcx
    inc r13
    jmp .argument
.arguments_done:
    xor r13d, r13d
    cmp qword [rbx + CALL_KW], 0
    je .join
.keyword:
    mov rdi, [rbx + CALL_KW]
    mov rsi, r13
    call pk_dict_next
    test rax, rax
    jz .join
    mov r13, rcx
    mov [rbp - MRP_KEY], rax
    mov [rbp - MRP_VAL], rdx
    CSTRING rdi, "%S=%R"
    lea rsi, [rbp - MRP_KEY]
    call str_vformat            ; err: looked at once the pair is released
    mov rdi, [rbp - MRP_KEY]
    mov [rbp - MRP_KEY], rax
    call obj_decref
    mov rdi, [rbp - MRP_VAL]
    DECREF_V rdi, rcx
    mov rsi, [rbp - MRP_KEY]
    test rsi, rsi
    jz .drop
    mov rdi, r12
    call list_append_own
    ERR_M1 .drop
    jmp .keyword
.join:
    CSTRING rdi, ", "
    call str_from_cstr_heap
    mov [rbp - MRP_SEP], rax
    mov [rbp - MRP_LIST], r12
    lea rdi, [rbp - MRP_SEP]
    mov esi, 2
    call str_method_join        ; err: looked at once the separator is released
    mov [rbp - MRP_VAL], rax
    mov rdi, [rbp - MRP_SEP]
    call obj_decref
    cmp qword [rbp - MRP_VAL], 0
    je .drop
    mov rax, [rbx + PyObject.ob_type]
    mov [rbp - MRP_KEY], rax
    CSTRING rdi, "%N(%S)"
    lea rsi, [rbp - MRP_KEY]
    call str_vformat            ; err: passed on once the pieces are released
    mov r13, rax
    mov rdi, [rbp - MRP_VAL]
    call obj_decref
    jmp .release
.drop:
    xor r13d, r13d
.release:
    mov rdi, r12
    call obj_decref
    call repr_pop
    mov rax, r13
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
    REPR_RECURSIVE MRP_KEY
.fail:
    RET_NULL
    jmp .out
END_FUNC methodcaller_repr

;; operator_methodcaller_method_reduce(rdi = args) -> rax = (type(self), (name,
;;   *args)), or with keywords (partial(type(self), name, **kw), args)
;; Fails: 0
DEF_FUNC_LOCAL operator_methodcaller_method_reduce
    push rbx
    push r12
    push r13
    push r14
    mov rbx, [rdi]
    mov r13, [rbx + PyObject.ob_type]
    INCREF r13
    cmp qword [rbx + CALL_KW], 0
    jne .partial
    mov rcx, [rbx + CALL_ARGS]
    mov rdi, [rcx + PyTupleObject.ob_size]
    inc rdi
    call tuple_new
    mov r12, rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rax, [rbx + CALL_NAME]
    INCREF rax
    mov [rdx], rax
    mov rcx, [rbx + CALL_ARGS]
    mov rsi, [rcx + PyTupleObject.ob_item]
    mov rcx, [rcx + PyTupleObject.ob_size]
.copy:
    dec rcx
    js .pair
    mov rax, [rsi + rcx*8]
    INCREF_V rax, rdi
    mov [rdx + rcx*8 + 8], rax
    jmp .copy
.partial:
    CSTRING rdi, "functools"
    CSTRING rsi, "partial"
    call async_import_attr
    mov r14, rax
    ERR_NULL .fail
    mov rdi, r13
    mov rsi, [rbx + CALL_NAME]
    INCREF rsi
    call it_pair                ; err: both are there, so it is too
    mov r12, rax
    mov rdi, r14
    mov rsi, rax
    mov rdx, [rbx + CALL_KW]
    call pk_call_kw             ; err: it_pair below passes it on
    mov r13, rax
    mov rdi, r12
    call obj_decref
    mov rdi, r14
    call obj_decref
    mov r12, [rbx + CALL_ARGS]
    INCREF r12
.pair:
    mov rdi, r13
    mov rsi, r12
    call it_pair                ; err: 0 is this function's too
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rdi, r13
    call obj_decref
    RET_NULL
    jmp .out
END_FUNC operator_methodcaller_method_reduce

;; ############################################################################
;; The module
;; ############################################################################

%macro DEF_GETTER_NEW 1
;; operator_%1_method_new(rdi = args, rsi = how many) -> rax = an instance
;; Fails: 0
DEF_FUNC_LOCAL operator_%1_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel operator_%1_type]
    call new_from_slot          ; err: 0 is this function's too
    leave
    ret
END_FUNC operator_%1_method_new
%endmacro
DEF_GETTER_NEW itemgetter
DEF_GETTER_NEW attrgetter
DEF_GETTER_NEW methodcaller

%macro INIT_GETTER 2            ; %1 = the type, %2 = its __reduce__
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel operator_%1_method_new]
    call dict_add_new
    CSTRING rdi, "__module__"
    CSTRING rsi, "operator"
    mov rdx, rbx
    call core_publish_str
    extern object_method_getattribute
    ADD_FN_N mn___getattribute__, object_method_getattribute, 2, 2
    ADD_DUNDER mn___repr__, operator_%1_method_repr, 1
    extern operator_%1_method_call
    ADD_FN_KW mn___call__, operator_%1_method_call
    ADD_FN_N mn___reduce__, %2, 1, 1
    lea rdi, [rel operator_%1_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
%endmacro

;; operator_module_create() -> rax = the _operator module
DEF_FUNC operator_module_create
    push rbx
    push r12
    cmp qword [rel operator_itemgetter_type + PyTypeObject.tp_dict], 0
    jne .types_ready
    INIT_GETTER itemgetter, operator_getter_method_reduce
    INIT_GETTER attrgetter, operator_getter_method_reduce
    INIT_GETTER methodcaller, operator_methodcaller_method_reduce
.types_ready:
    call dict_new
    mov rbx, rax
%macro PUBLISH_GETTER 1
    CSTRING rdi, %str(%1)
    lea rsi, [rel operator_%1_type]
    mov rdx, rbx
    call core_publish
%endmacro
    PUBLISH_GETTER itemgetter
    PUBLISH_GETTER attrgetter
    PUBLISH_GETTER methodcaller
    lea r12, [rel operator_functions]
.function:
    mov rdi, rbx
    mov rsi, [r12 + OPF_NAME]
    mov rdx, [r12 + OPF_FUNC]
    mov rcx, [r12 + OPF_LEAST]
    mov r8, [r12 + OPF_MOST]
    extern add_method_to_dict_checked
    call add_method_to_dict_checked
    add r12, OPF_SIZE
    cmp qword [r12 + OPF_NAME], 0
    jne .function
    ADD_FN_NK op_n_call, operator_call, 0, -1
    CSTRING rdi, "__doc__"
    lea rsi, [rel operator_module_doc]
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "_operator"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call module_new
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC operator_module_create

; An entry of operator_functions.
OPF_NAME  equ 0
OPF_FUNC  equ 8
OPF_LEAST equ 16
OPF_MOST  equ 24
OPF_SIZE  equ 32

%macro OPERATOR_NAME 1
[section .rodata]
op_n_%1: db %str(%1), 0
__?SECT?__
%endmacro

%macro FUNCTION 2-4             ; name, least, most, function if not by name
    OPERATOR_NAME %1
    dq op_n_%1
%if %0 == 4
    dq %4
%else
    dq operator_%1
%endif
    dq %2
%if %0 >= 3
    dq %3
%else
    dq %2
%endif
%endmacro
%macro FUNCTION_OF_TWO 2
    FUNCTION %1, 2
%endmacro

section .data
align 8
operator_functions:
    OPERATOR_BINARIES FUNCTION_OF_TWO
    OPERATOR_COMPARES FUNCTION_OF_TWO
    FUNCTION neg, 1
    FUNCTION pos, 1
    FUNCTION invert, 1
    FUNCTION inv, 1, 1, operator_invert
    FUNCTION abs, 1, 1, builtin_abs
    FUNCTION index, 1
    FUNCTION truth, 1
    FUNCTION not_, 1
    FUNCTION is_, 2
    FUNCTION is_not, 2
    FUNCTION concat, 2
    FUNCTION iconcat, 2
    FUNCTION contains, 2
    FUNCTION countOf, 2
    FUNCTION indexOf, 2
    FUNCTION getitem, 2
    FUNCTION setitem, 3
    FUNCTION delitem, 2
    FUNCTION length_hint, 1, 2
    FUNCTION _compare_digest, 2, 2, operator_compare_digest
    dq 0

section .rodata
op_n_call: db "call", 0
op_tp_name_itemgetter:   db "operator.itemgetter", 0
op_tp_name_attrgetter:   db "operator.attrgetter", 0
op_tp_name_methodcaller: db "operator.methodcaller", 0
operator_module_doc:
    db "Operator interface.", 10
    db 10
    db "This module exports a set of functions implemented in C corresponding", 10
    db "to the intrinsic operators of Python.  For example, operator.add(x, y)", 10
    db "is equivalent to the expression x+y.  The function names are those", 10
    db "used for special methods; variants without leading and trailing", 10
    db "'__' are also provided for convenience.", 0

section .data
IT_TYPE operator_itemgetter_type, op_tp_name_itemgetter, 1, 0, itemgetter_new, TYPE_FLAG_FINAL, getter_repr, itemgetter_call
IT_TYPE operator_attrgetter_type, op_tp_name_attrgetter, 2, 0, attrgetter_new, TYPE_FLAG_FINAL, getter_repr, attrgetter_call
IT_TYPE operator_methodcaller_type, op_tp_name_methodcaller, 3, 0, methodcaller_new, TYPE_FLAG_FINAL, methodcaller_repr, methodcaller_call
