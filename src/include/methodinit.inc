; methodinit.inc - Macros that install methods and descriptors into a type's tp_dict.
;
; Shared by src/methods/init.asm and src/methods/init_num.asm.
;
; Each macro reads the target dict from rbx, except the _D forms, which read it
; from a frame slot [rbp - slot] (used by shared method initialization blocks).

%ifndef METHODINIT_INC
%define METHODINIT_INC

; A name a type's own tp_getattr already answers, published as a read-only
; getset descriptor so the type's dict holds it too.  The dict is in rbx, as
; ADD_FN wants it.
%macro TYPE_GETATTR 2           ; %1 = the name symbol, %2 = the getattr fn
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    call dict_add_getattr
%endmacro

%macro MV_GETATTR 1
    TYPE_GETATTR %1, memoryview_getattr
%endmacro

%macro PROP_GETATTR 1
    TYPE_GETATTR %1, property_getattr
%endmacro

%macro DESCR_GETATTR 1
    TYPE_GETATTR %1, descr_func_attr
%endmacro

%macro ADD_FN 2
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    call dict_add_builtin_func
%endmacro

%macro ADD_FN_KW 2
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    extern dict_add_builtin_func_kw
    call dict_add_builtin_func_kw
%endmacro

;; ADD_FN_D slot, name, func -- the same, for the few blocks whose dict is in a
;; frame slot rather than in rbx.
%macro ADD_FN_D 3
    mov rdi, [rbp - %1]
    lea rsi, [rel %2]
    lea rdx, [rel %3]
    call dict_add_builtin_func
%endmacro

; The same with an explicit dict, for the shared blocks that keep theirs in
; a frame slot rather than in rbx.
%macro ADD_FN_DN 5
    mov rdi, [rbp - %1]
    lea rsi, [rel %2]
    lea rdx, [rel %3]
    mov rcx, %4
    mov r8, %5
    extern add_method_to_dict_checked
    call add_method_to_dict_checked
%endmacro

%macro ADD_FN_N 4
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    mov rcx, %3
    mov r8, %4
    extern add_method_to_dict_checked
    call add_method_to_dict_checked
%endmacro

; Encode a bounded max_args that also accepts keyword arguments:
;   raw = -(max_args + 2)  (decoded in builtin_func_call as (-raw) - 2).
; -1 remains unlimited + accepts keywords; >= 0 is bounded + rejects keywords.
%define BUILTIN_MAX_KW(n) (-((n) + 2))

%macro ADD_FN_NK 4
    ; Same as ADD_FN_N but opts into keyword arguments (BF_KWARGS).
    ; Pass %4 == -1 for unlimited positional args + kwargs.
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    mov rcx, %3
%if (%4) == -1
    mov r8, -1
    extern add_method_to_dict_checked_kw
    call add_method_to_dict_checked_kw
%else
    mov r8, BUILTIN_MAX_KW(%4)
    extern add_method_to_dict_checked
    call add_method_to_dict_checked
%endif
%endmacro

; _CLASSMETHOD_INSTALL name -- wrap the builtin function in rax in a new
; classmethod descriptor and store it in the dict in rbx under `name`.
; Every push is paired, so each call below runs at an even push depth -- the
; same parity as the call that built rax, which the invoking frame aligns.
%macro _CLASSMETHOD_INSTALL 1
    push rax
    push rax                    ; the function, held across gc_alloc
    extern classmethod_descriptor_type
    mov edi, PyClassMethodObject_size
    lea rsi, [rel classmethod_descriptor_type]
    call gc_alloc
    pop rcx
    pop rcx
    mov [rax + PyClassMethodObject.cm_callable], rcx
    mov qword [rax + PyClassMethodObject.cm_dict], 0
    push rax
    push rax                    ; the descriptor, until the dict holds it
    mov rdi, rax
    call gc_track
    lea rdi, [rel %1]
    call str_intern_cstr
    push rax
    push rax                    ; the name, until the dict holds it
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rsp + 16]
    call dict_set_str
    pop rdi
    pop rdi
    call obj_decref             ; the name
    pop rdi
    pop rdi
    call obj_decref             ; the descriptor
%endmacro

%macro ADD_CLASSMETHOD_KW 2
    lea rdi, [rel %2]
    lea rsi, [rel %1]
    extern builtin_func_new_kw
    call builtin_func_new_kw
    _CLASSMETHOD_INSTALL %1
%endmacro

; Any number of arguments and keywords; the function words the refusals.
%macro ADD_CLASSMETHOD_NK 3             ; %1 = name, %2 = function, %3 = least
    lea rdi, [rel %2]
    lea rsi, [rel %1]
    mov edx, %3
    mov rcx, -1
    call builtin_func_new_checked
    mov qword [rax + PyBuiltinObject.func_flags], BF_KWARGS
    _CLASSMETHOD_INSTALL %1
%endmacro

; A by-name dunder that a generator in methods/object.asm made.
%macro ADD_DUNDER 3                     ; %1 = name, %2 = function, %3 = arguments
    extern %2
    ADD_FN_N %1, %2, %3, %3
%endmacro

%macro ADD_CLASSMETHOD_N 4
    lea rdi, [rel %2]
    lea rsi, [rel %1]
    mov rdx, %3
    mov rcx, %4
    call builtin_func_new_checked
    _CLASSMETHOD_INSTALL %1
%endmacro

%macro GEN_GETSET 2             ; %1 = the name string, %2 = the getter
    mov rdi, rbx
    lea rsi, [rel %1]
    extern %2
    lea rdx, [rel %2]
    xor ecx, ecx
    call dict_add_getset
%endmacro

%macro GEN_GETSET_RW 3          ; %1 = name, %2 = getter, %3 = setter
    mov rdi, rbx
    lea rsi, [rel %1]
    extern %2
    lea rdx, [rel %2]
    extern %3
    lea rcx, [rel %3]
    call dict_add_getset
%endmacro

; What a type gets, as the bits of type_add_slots' mask.
SL_COMPARE  equ 1 << 0                  ; the six comparisons
SL_HASH     equ 1 << 1
SL_NO_HASH  equ 1 << 2                  ; __hash__ is None
SL_REPR     equ 1 << 3
SL_STR      equ 1 << 4
SL_SIZEOF   equ 1 << 5
SL_GETATTR  equ 1 << 6
SL_BOOL     equ 1 << 7
SL_SETOPS   equ 1 << 8
SL_NEW      equ 1 << 9

%endif ; METHODINIT_INC
