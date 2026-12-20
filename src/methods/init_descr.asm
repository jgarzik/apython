; init_descr.asm - descriptor, function, and method type tp_dict registration.
;
; Registers tp_dict for method, function, staticmethod, classmethod,
; classmethod_descriptor, property, getset_descriptor, member_descriptor,
; builtin_function_or_method, method_descriptor, wrapper_descriptor, and
; method_wrapper, using the shared macros in src/include/methodinit.inc.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"

extern add_method_to_dict_checked
extern dict_add_new
extern builtin_func_method_call
extern method_descriptor_method_call
extern wrapper_descriptor_method_call
extern builtin_func_method_get
extern builtin_func_reduce
extern builtin_func_type
extern classmethod_descr_method_call
extern classmethod_descr_method_get
extern classmethod_descriptor_type
extern classmethod_method_get
extern classmethod_method_new
extern classmethod_method_init
extern classmethod_type
extern descr_func_attr
extern descr_func_setattr
extern descr_wrapper_isabstract
extern dict_add_builtin_func
extern dict_add_getattr
extern dict_add_getattr_rw
extern dict_new
extern dict_set_str
extern func_method_call
extern func_method_get
extern func_type
extern getset_descr_method_delete
extern getset_descr_method_get
extern getset_descr_method_set
extern getset_descr_new
extern getset_descr_type
extern getset_descr_getattr
extern member_descr_getattr
extern member_descr_reduce
extern dict_add_member
extern member_descr_method_delete
extern member_descr_method_get
extern member_descr_method_set
extern member_descr_type
extern method_descriptor_type
extern method_method_call
extern method_wrapper_method_call
extern method_method_new
extern method_reduce
extern method_type
extern method_wrapper_type
extern obj_decref
extern property_method_delete
extern property_method_get
extern property_method_new
extern property_method_set
extern property_method_set_name
extern property_getattr
extern property_isabstract
extern property_method_init
extern property_type
extern staticmethod_method_call
extern staticmethod_method_get
extern staticmethod_method_new
extern staticmethod_method_init
extern staticmethod_type
extern str_intern_cstr
extern type_stamp_methods
extern wrapper_descriptor_type

section .rodata
dm___call__:            db "__call__", 0
dm___code__:            db "__code__", 0
dm___delete__:          db "__delete__", 0
dm___func__:            db "__func__", 0
dm___get__:             db "__get__", 0
dm___globals__:         db "__globals__", 0
dm___init__:            db "__init__", 0
dm___isabstractmethod__: db "__isabstractmethod__", 0
dm___reduce__:          db "__reduce__", 0
dm___set__:             db "__set__", 0
dm___set_name__:        db "__set_name__", 0
dm___wrapped__:         db "__wrapped__", 0
dm_deleter:             db "deleter", 0
dm_fdel:                db "fdel", 0
dm_fget:                db "fget", 0
dm_fset:                db "fset", 0
dm_getter:              db "getter", 0
dm_setter:              db "setter", 0

section .text

;; ============================================================================
;; init_descr_types() -> void
;; Populate tp_dict for function, method, and descriptor types.
;; ============================================================================
global init_descr_types
DEF_FUNC init_descr_types, 8            ; 8 + 3 pushes (rbx,r12,r13) = 32 (16-aligned)
    push rbx
    push r12
    push r13

    ;; --- method: a bound method is callable, and says so by name ---
    call dict_new
    mov rbx, rax
    ADD_FN_KW dm___call__, method_method_call
    ADD_FN_N dm___reduce__, method_reduce, 1, 1
    mov rdi, rbx
    lea rsi, [rel method_method_new]
    call dict_add_new
    lea rax, [rel method_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ;; --- function type: expose its introspection attributes on the type ---
    ;; types.py takes GetSetDescriptorType from `type(FunctionType.__code__)`
    ;; and MemberDescriptorType from `type(FunctionType.__globals__)`.
    call dict_new
    mov rbx, rax

    lea rdi, [rel dm___code__]
    call str_intern_cstr
    mov r12, rax
    xor edi, edi
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov r13, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call dict_set_str
    mov rdi, r13
    call obj_decref
    mov rdi, r12
    call obj_decref

    mov rdi, rbx
    lea rsi, [rel dm___globals__]
    mov edx, PyFuncObject.func_globals
    lea rcx, [rel func_type]
    mov r8d, MD_OBJECT_RO
    call dict_add_member

    ADD_FN dm___get__, func_method_get
    ADD_FN_KW dm___call__, func_method_call

    lea rax, [rel func_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ;; --- staticmethod, classmethod, classmethod_descriptor ---
    call dict_new
    mov rbx, rax
    ADD_FN dm___get__, staticmethod_method_get
    ADD_FN_KW dm___init__, staticmethod_method_init
    ADD_FN_KW dm___call__, staticmethod_method_call
    DESCR_GETATTR dm___func__
    DESCR_GETATTR dm___wrapped__
    mov rdi, rbx
    CSTRING rsi, "__dict__"
    lea rdx, [rel descr_func_attr]
    lea rcx, [rel descr_func_setattr]
    call dict_add_getattr_rw
    TYPE_GETATTR dm___isabstractmethod__, descr_wrapper_isabstract
    mov rdi, rbx
    lea rsi, [rel staticmethod_method_new]
    call dict_add_new
    lea rax, [rel staticmethod_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    call dict_new
    mov rbx, rax
    ADD_FN dm___get__, classmethod_method_get
    ADD_FN_KW dm___init__, classmethod_method_init
    DESCR_GETATTR dm___func__
    DESCR_GETATTR dm___wrapped__
    mov rdi, rbx
    CSTRING rsi, "__dict__"
    lea rdx, [rel descr_func_attr]
    lea rcx, [rel descr_func_setattr]
    call dict_add_getattr_rw
    TYPE_GETATTR dm___isabstractmethod__, descr_wrapper_isabstract
    mov rdi, rbx
    lea rsi, [rel classmethod_method_new]
    call dict_add_new
    lea rax, [rel classmethod_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    call dict_new
    mov rbx, rax
    ADD_FN_N dm___get__, classmethod_descr_method_get, 2, 3
    ADD_FN_KW dm___call__, classmethod_descr_method_call
    lea rax, [rel classmethod_descriptor_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ;; --- property ---
    call dict_new
    mov rbx, rax
    ADD_FN dm___get__, property_method_get
    ADD_FN_KW dm___init__, property_method_init
    ADD_FN dm___set__, property_method_set
    ADD_FN dm___delete__, property_method_delete
    ADD_FN dm___set_name__, property_method_set_name
    PROP_GETATTR dm_fget
    PROP_GETATTR dm_fset
    PROP_GETATTR dm_fdel
    extern property_method_getter
    ADD_FN dm_getter, property_method_getter
    extern property_method_setter
    ADD_FN dm_setter, property_method_setter
    extern property_method_deleter
    ADD_FN dm_deleter, property_method_deleter
    TYPE_GETATTR dm___isabstractmethod__, property_isabstract
    mov rdi, rbx
    lea rsi, [rel property_method_new]
    call dict_add_new
    lea rax, [rel property_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ;; --- getset_descriptor ---
    call dict_new
    mov rbx, rax
    ADD_FN dm___get__, getset_descr_method_get
    ADD_FN dm___set__, getset_descr_method_set
    ADD_FN dm___delete__, getset_descr_method_delete
    mov rdi, rbx
    CSTRING rsi, "__name__"
    mov edx, PyGetSetDescrObject.gs_name
    lea rcx, [rel getset_descr_type]
    mov r8d, MD_OBJECT_RO
    call dict_add_member
    mov rdi, rbx
    CSTRING rsi, "__objclass__"
    mov edx, PyGetSetDescrObject.gs_owner
    lea rcx, [rel getset_descr_type]
    mov r8d, MD_OBJECT_RO
    call dict_add_member
    mov rdi, rbx
    CSTRING rsi, "__qualname__"
    lea rdx, [rel getset_descr_getattr]
    call dict_add_getattr
    mov rdi, rbx
    CSTRING rsi, "__doc__"
    lea rdx, [rel getset_descr_getattr]
    call dict_add_getattr
    lea rax, [rel getset_descr_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ;; --- member_descriptor ---
    call dict_new
    mov rbx, rax
    ADD_FN dm___get__, member_descr_method_get
    ADD_FN dm___set__, member_descr_method_set
    ADD_FN dm___delete__, member_descr_method_delete
    ADD_FN_N dm___reduce__, member_descr_reduce, 1, 1
    mov rdi, rbx
    CSTRING rsi, "__name__"
    mov edx, PyMemberDescrObject.md_name
    lea rcx, [rel member_descr_type]
    mov r8d, MD_OBJECT_RO
    call dict_add_member
    mov rdi, rbx
    CSTRING rsi, "__objclass__"
    mov edx, PyMemberDescrObject.md_owner
    lea rcx, [rel member_descr_type]
    mov r8d, MD_OBJECT_RO
    call dict_add_member
    mov rdi, rbx
    CSTRING rsi, "__qualname__"
    lea rdx, [rel member_descr_getattr]
    call dict_add_getattr
    mov rdi, rbx
    CSTRING rsi, "__doc__"
    lea rdx, [rel member_descr_getattr]
    call dict_add_getattr
    lea rax, [rel member_descr_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ;; --- builtin_function_or_method ---
    call dict_new
    mov rbx, rax
    ADD_FN_KW dm___call__, builtin_func_method_call
    ADD_FN_N dm___reduce__, builtin_func_reduce, 1, 1
    lea rax, [rel builtin_func_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ;; --- method_descriptor_type & wrapper_descriptor_type ---
    call dict_new
    mov rbx, rax
    ADD_FN_KW dm___call__, method_descriptor_method_call
    ADD_FN_N dm___reduce__, builtin_func_reduce, 1, 1
    ADD_FN dm___get__, builtin_func_method_get
    lea rax, [rel method_descriptor_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    call dict_new
    mov rbx, rax
    ADD_FN_KW dm___call__, wrapper_descriptor_method_call
    ADD_FN_N dm___reduce__, builtin_func_reduce, 1, 1
    ADD_FN dm___get__, builtin_func_method_get
    lea rax, [rel wrapper_descriptor_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ;; --- method_wrapper_type ("method-wrapper", e.g. (1).__add__) ---
    call dict_new
    mov rbx, rax
    ADD_FN_KW dm___call__, method_wrapper_method_call
    ADD_FN_N dm___reduce__, method_reduce, 1, 1
    lea rax, [rel method_wrapper_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC init_descr_types
