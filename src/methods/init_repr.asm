; init_repr.asm - the containers' __repr__, reachable by name, from one table
;
; Registers each container type's own __repr__ in tp_dict so
; `list.__repr__ is not object.__repr__` (matching CPython).  pprint relies on
; distinct unbound __repr__ descriptors as keys in its dispatch table
; (`_dispatch[list.__repr__] = _pprint_list`, `_dispatch[dict.__repr__] = ...`),
; so sharing object.__repr__ would collide every container onto a single entry.
;
; Driven from a table rather than per-type blocks, as in init_iter.asm.
;
; The thunks are DEF_DUNDER_STRREPR in methods/object.asm, beside every other
; dunder generator -- a NASM macro does not cross a file boundary.  Each reads
; the DEFINING type's slot, so a subclass with a __repr__ of its own wins and
; one without inherits the base's rather than re-dispatching into itself.
;
; Registers __repr__ and not __str__, even though every one of these types has
; tp_str == tp_repr: CPython gives none of them a __str__ of its own, and
; `member_type.__str__ is object.__str__` is a question enum asks by name.

%include "macros.inc"
%include "object.inc"

extern dict_new
extern dict_add_builtin_func
extern add_method_to_dict_checked
extern add_class_getitem
extern type_stamp_methods

extern mn___repr__
extern object_method_getattribute
extern object_method_sizeof
extern object_method_dir
extern enumerate_iter_type

;; ============================================================================
;; repr_types_init() -> nothing; installs builtin __repr__ and slot-wrapper
;; dunder entries from tables.
;;
;; Called from methods_init once every tp_dict it builds is in place.
;; ============================================================================
RTI_IDX   equ 8
RTI_DICT  equ 16
RTI_FRAME equ 40            ; + 1 push = 48, 16-aligned

global repr_types_init
DEF_FUNC repr_types_init, RTI_FRAME
    push rbx
    mov qword [rbp - RTI_IDX], 0

.rti_loop:
    mov rax, [rbp - RTI_IDX]
    cmp rax, REPR_TYPE_COUNT
    jge .rti_extras

    imul rax, rax, REPR_ROW_SIZE
    lea rbx, [rel repr_type_table]
    add rbx, rax

    mov rax, [rbx + REPR_ROW_TYPE]
    mov rax, [rax + PyTypeObject.tp_dict]
    test rax, rax
    jnz .rti_have_dict
    call dict_new
    mov rcx, [rbx + REPR_ROW_TYPE]
    mov [rcx + PyTypeObject.tp_dict], rax
.rti_have_dict:
    mov [rbp - RTI_DICT], rax

    mov rdi, rax
    lea rsi, [rel mn___repr__]
    mov rdx, [rbx + REPR_ROW_FN]
    call dict_add_builtin_func

    mov rdi, [rbx + REPR_ROW_TYPE]
    call type_stamp_methods

    inc qword [rbp - RTI_IDX]
    jmp .rti_loop

.rti_extras:
    mov qword [rbp - RTI_IDX], 0
.rti_ex_loop:
    mov rax, [rbp - RTI_IDX]
    cmp rax, EXTRA_DUNDER_COUNT
    jge .rti_enum_cg

    imul rax, rax, EX_ROW_SIZE
    lea rbx, [rel extra_dunder_table]
    add rbx, rax

    mov rax, [rbx + EX_ROW_TYPE]
    mov rax, [rax + PyTypeObject.tp_dict]
    test rax, rax
    jnz .rti_ex_have_dict
    call dict_new
    mov rcx, [rbx + EX_ROW_TYPE]
    mov [rcx + PyTypeObject.tp_dict], rax
.rti_ex_have_dict:
    mov rdi, rax
    mov rsi, [rbx + EX_ROW_NAME]
    mov rdx, [rbx + EX_ROW_FN]
    mov rcx, [rbx + EX_ROW_MIN]
    mov r8,  [rbx + EX_ROW_MAX]
    call add_method_to_dict_checked

    mov rdi, [rbx + EX_ROW_TYPE]
    call type_stamp_methods

    inc qword [rbp - RTI_IDX]
    jmp .rti_ex_loop

.rti_enum_cg:
    lea rax, [rel enumerate_iter_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .rti_done
    call add_class_getitem
    lea rdi, [rel enumerate_iter_type]
    call type_stamp_methods

.rti_done:
    pop rbx
    leave
    ret
END_FUNC repr_types_init

section .rodata
ir_n_eq:           db "__eq__", 0
ir_n_ne:           db "__ne__", 0
ir_n_lt:           db "__lt__", 0
ir_n_le:           db "__le__", 0
ir_n_gt:           db "__gt__", 0
ir_n_ge:           db "__ge__", 0
ir_n_str:          db "__str__", 0
ir_n_hash:         db "__hash__", 0
ir_n_iter:         db "__iter__", 0
ir_n_sizeof:       db "__sizeof__", 0
ir_n_getattribute: db "__getattribute__", 0
ir_n_dir:          db "__dir__", 0

REPR_ROW_TYPE equ 0
REPR_ROW_FN   equ 8
REPR_ROW_SIZE equ 16

%macro REPR_ROW 1
    extern %1_type
    extern %1_method_repr
    dq %1_type, %1_method_repr
%endmacro

align 8
repr_type_table:
    REPR_ROW list
    REPR_ROW tuple
    REPR_ROW dict
    REPR_ROW set
    REPR_ROW frozenset
    REPR_ROW bytearray
    REPR_ROW bool
    REPR_ROW range_obj
    REPR_ROW slice
    REPR_ROW type
    REPR_ROW namespace
    REPR_ROW mappingproxy
    REPR_ROW memoryview
    REPR_ROW dict_keys_view
    REPR_ROW dict_values_view
    REPR_ROW dict_items_view
    REPR_ROW generic_alias
    REPR_ROW classmethod
    REPR_ROW staticmethod
    REPR_ROW super
REPR_TYPE_COUNT equ ($ - repr_type_table) / REPR_ROW_SIZE

EX_ROW_TYPE equ 0
EX_ROW_NAME equ 8
EX_ROW_FN   equ 16
EX_ROW_MIN  equ 24
EX_ROW_MAX  equ 32
EX_ROW_SIZE equ 40

%macro EX_ROW 5
    dq %1, %2, %3, %4, %5
%endmacro

%macro EX_RICHCMP6 2            ; %1 = type symbol, %2 = fn prefix
    extern %2_method_eq
    extern %2_method_ne
    extern %2_method_lt
    extern %2_method_le
    extern %2_method_gt
    extern %2_method_ge
    EX_ROW %1, ir_n_eq, %2_method_eq, 2, 2
    EX_ROW %1, ir_n_ne, %2_method_ne, 2, 2
    EX_ROW %1, ir_n_lt, %2_method_lt, 2, 2
    EX_ROW %1, ir_n_le, %2_method_le, 2, 2
    EX_ROW %1, ir_n_gt, %2_method_gt, 2, 2
    EX_ROW %1, ir_n_ge, %2_method_ge, 2, 2
%endmacro

extern bytes_type
extern complex_type
extern filter_iter_type
extern int_type
extern map_iter_type
extern property_type
extern reversed_iter_type
extern str_type
extern zip_iter_type
extern bytearray_method_str
extern memoryview_method_hash
extern memoryview_method_iter
extern range_method_lt
extern range_method_le
extern range_method_gt
extern range_method_ge

align 8
extra_dunder_table:
    EX_RICHCMP6 bytearray_type,  bytearray
    EX_RICHCMP6 complex_type,    complex
    EX_RICHCMP6 memoryview_type, memoryview
    EX_RICHCMP6 slice_type,      slice
    EX_ROW range_obj_type,  ir_n_lt, range_method_lt, 2, 2
    EX_ROW range_obj_type,  ir_n_le, range_method_le, 2, 2
    EX_ROW range_obj_type,  ir_n_gt, range_method_gt, 2, 2
    EX_ROW range_obj_type,  ir_n_ge, range_method_ge, 2, 2
    EX_ROW bytearray_type,  ir_n_str,  bytearray_method_str,   1, 1
    EX_ROW memoryview_type, ir_n_hash, memoryview_method_hash, 1, 1
    EX_ROW memoryview_type, ir_n_iter, memoryview_method_iter, 1, 1
    EX_ROW type_type,       ir_n_dir,  object_method_dir,      1, 1
    EX_ROW bytearray_type,  ir_n_sizeof, object_method_sizeof, 1, 1
    EX_ROW dict_type,       ir_n_sizeof, object_method_sizeof, 1, 1
    EX_ROW frozenset_type,  ir_n_sizeof, object_method_sizeof, 1, 1
    EX_ROW int_type,        ir_n_sizeof, object_method_sizeof, 1, 1
    EX_ROW list_type,       ir_n_sizeof, object_method_sizeof, 1, 1
    EX_ROW set_type,        ir_n_sizeof, object_method_sizeof, 1, 1
    EX_ROW str_type,        ir_n_sizeof, object_method_sizeof, 1, 1
    EX_ROW type_type,       ir_n_sizeof, object_method_sizeof, 1, 1
    EX_ROW bytearray_type,  ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW bytes_type,      ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW complex_type,    ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW dict_type,       ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW enumerate_iter_type, ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW filter_iter_type,    ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW int_type,            ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW list_type,           ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW map_iter_type,       ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW memoryview_type,     ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW property_type,       ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW range_obj_type,      ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW reversed_iter_type,  ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW set_type,            ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW slice_type,          ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW super_type,          ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW tuple_type,          ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW type_type,           ir_n_getattribute, object_method_getattribute, 2, 2
    EX_ROW zip_iter_type,       ir_n_getattribute, object_method_getattribute, 2, 2
EXTRA_DUNDER_COUNT equ ($ - extra_dunder_table) / EX_ROW_SIZE
