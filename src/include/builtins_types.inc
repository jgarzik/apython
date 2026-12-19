; builtins_types.inc - type objects and globals for builtin functions
; Included by builtins.asm to keep it under the 100k hand-written file cap.

%ifndef BUILTINS_TYPES_INC
%define BUILTINS_TYPES_INC

extern builtins_dict_global

section .data

global build_class_obj
build_class_obj: dq 0

builtin_func_name_str: db "builtin_function_or_method", 0
builtin_method_name_str: db "builtin_method", 0
method_descriptor_name_str: db "method_descriptor", 0
wrapper_descriptor_name_str: db "wrapper_descriptor", 0

extern builtin_func_dealloc
extern builtin_func_repr
extern builtin_func_getattr
extern builtin_func_hash
extern builtin_func_richcompare
extern builtin_func_traverse
extern builtin_func_clear
extern method_descr_tp_descr_get

; Builtin function type object
align 8
global builtin_func_type
builtin_func_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq builtin_func_name_str    ; tp_name
    dq PyBuiltinObject_size     ; tp_basicsize
    dq builtin_func_dealloc     ; tp_dealloc
    dq builtin_func_repr        ; tp_repr
    dq builtin_func_repr        ; tp_str
    dq builtin_func_hash        ; tp_hash
    dq builtin_func_call        ; tp_call
    dq builtin_func_getattr     ; tp_getattr
    dq 0                        ; tp_setattr
    dq builtin_func_richcompare ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_BUILTIN_FUNC | TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq builtin_func_traverse    ; tp_traverse
    dq builtin_func_clear       ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; What binding a method makes when the method is told its defining class
align 8
global builtin_method_type
builtin_method_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq builtin_method_name_str   ; tp_name
    dq PyBuiltinObject_size     ; tp_basicsize
    dq builtin_func_dealloc     ; tp_dealloc
    dq builtin_func_repr        ; tp_repr
    dq builtin_func_repr        ; tp_str
    dq builtin_func_hash        ; tp_hash
    dq builtin_func_call        ; tp_call
    dq builtin_func_getattr     ; tp_getattr
    dq 0                        ; tp_setattr
    dq builtin_func_richcompare ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq builtin_func_type        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_BUILTIN_FUNC | TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq builtin_func_traverse    ; tp_traverse
    dq builtin_func_clear       ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Method descriptor type object (e.g. list.append, str.upper)
align 8
global method_descriptor_type
method_descriptor_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq method_descriptor_name_str ; tp_name
    dq PyBuiltinObject_size     ; tp_basicsize
    dq builtin_func_dealloc     ; tp_dealloc
    dq builtin_func_repr        ; tp_repr
    dq builtin_func_repr        ; tp_str
    dq 0                        ; tp_hash
    dq builtin_func_call        ; tp_call
    dq builtin_func_getattr     ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_BUILTIN_FUNC | TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq builtin_func_traverse    ; tp_traverse
    dq builtin_func_clear       ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq method_descr_tp_descr_get ; tp_descr_get
    dq 0                        ; tp_descr_set

; Wrapper descriptor type object (e.g. int.__add__, object.__init__)
align 8
global wrapper_descriptor_type
wrapper_descriptor_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq wrapper_descriptor_name_str ; tp_name
    dq PyBuiltinObject_size     ; tp_basicsize
    dq builtin_func_dealloc     ; tp_dealloc
    dq builtin_func_repr        ; tp_repr
    dq builtin_func_repr        ; tp_str
    dq 0                        ; tp_hash
    dq builtin_func_call        ; tp_call
    dq builtin_func_getattr     ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_BUILTIN_FUNC | TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq builtin_func_traverse    ; tp_traverse
    dq builtin_func_clear       ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq method_descr_tp_descr_get ; tp_descr_get
    dq 0                        ; tp_descr_set

section .bss
global bfg_get_cached
bfg_get_cached: resq 1      ; the shared `__get__` builtin, built once

%endif ; BUILTINS_TYPES_INC
