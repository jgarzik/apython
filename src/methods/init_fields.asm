; init_fields.asm - which attributes of the builtin types are fields
;
; CPython has two descriptor types for a builtin type's attributes: a
; member_descriptor reads a C struct field, a getset_descriptor calls a
; function.  inspect, pydoc and mock tell them apart, and a store to a
; read-only one is refused in other words.  Here nearly all of them are made
; as getsets, over the function that answers the attribute anyway; this is the
; list of those CPython keeps as fields.

%include "macros.inc"
%include "object.inc"

extern cstr_data_cmp
extern getset_descr_type
extern member_descr_new

section .text

;; ============================================================================
;; type_fields_to_members(rdi = a type whose dict's getsets have owners,
;;                        rsi = 1 when every one of them is a field)
;;   -> nothing
;;
;; Wrap the getset of each field of the type in a member_descriptor.  With
;; rsi = 0 the fields are the ones field_table has for the type.
;; ============================================================================
FTM_NAMES equ 8                 ; the type's names, or 0 for every getset
FTM_KEY   equ 16
FTM_FRAME equ 24                ; + 3 pushes = 48, 16-aligned
DEF_FUNC type_fields_to_members, FTM_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov qword [rbp - FTM_NAMES], 0
    test esi, esi
    jnz .walk
    lea rax, [rel field_table]
.find_type:
    mov rcx, [rax]
    test rcx, rcx
    jz .done
    cmp rcx, rbx
    je .have_names
    add rax, 16
    jmp .find_type
.have_names:
    mov rax, [rax + 8]
    mov [rbp - FTM_NAMES], rax

.walk:
    mov rax, [rbx + PyTypeObject.tp_dict]
    mov r12, [rax + PyDictObject.entries]
    imul r13, [rax + PyDictObject.dk_nentries], DICT_ENTRY_SIZE
    add r13, r12                        ; the end
.entry:
    cmp r12, r13
    jae .done
    mov rax, [r12 + DictEntry.value]
    V_TEST_PTR rax, rcx
    ja .next
    IS_OBJ_TYPE rax, getset_descr_type
    jne .next
    mov rdi, [rbp - FTM_NAMES]
    test rdi, rdi
    jz .wrap
.name:
    cmp byte [rdi], 0
    je .next                            ; the end of the list
    mov [rbp - FTM_KEY], rdi
    mov rsi, [r12 + DictEntry.key]
    add rsi, PyStrObject.data
    call cstr_data_cmp
    test eax, eax
    jz .wrap
    mov rdi, [rbp - FTM_KEY]
.skip_name:
    inc rdi
    cmp byte [rdi - 1], 0
    jne .skip_name
    jmp .name

.wrap:
    mov rdi, [r12 + DictEntry.value]    ; the getset, which it takes over
    mov rsi, [r12 + DictEntry.key]
    INCREF_OBJ rsi, rax
    mov rdx, rbx
    call member_descr_new
    mov qword [rax + PyMemberDescrObject.md_nullable], MD_ACCESSOR
    mov [r12 + DictEntry.value], rax
.next:
    add r12, DICT_ENTRY_SIZE
    jmp .entry

.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_fields_to_members

section .rodata
; FIELDS type, "name", ... -- a row of field_table
%macro FIELDS 2-*
    extern %1
    [section .rodata.names]
%%names:
%rep %0 - 1
%rotate 1
    db %1, 0
%endrep
    db 0
    __?SECT?__
%rotate 1
    dq %1, %%names
%endmacro

align 8
field_table:
    FIELDS exc_AttributeError_type, "name", "obj"
    FIELDS exc_BaseException_type, "__suppress_context__"
    FIELDS exc_BaseExceptionGroup_type, "exceptions", "message"
    FIELDS exc_ImportError_type, "msg", "name", "name_from", "path"
    FIELDS exc_NameError_type, "name"
    FIELDS exc_StopIteration_type, "value"
    FIELDS exc_SystemExit_type, "code"
    FIELDS exc_SyntaxError_type, "end_lineno", "end_offset", "filename", \
           "lineno", "msg", "offset", "print_file_and_line", "text"
    FIELDS exc_UnicodeDecodeError_type, "encoding", "end", "object", "reason", "start"
    FIELDS exc_UnicodeEncodeError_type, "encoding", "end", "object", "reason", "start"
    FIELDS exc_UnicodeTranslateError_type, "encoding", "end", "object", "reason", "start"
    FIELDS async_gen_type, "ag_running"
    FIELDS builtin_func_type, "__module__"
    FIELDS classmethod_type, "__func__", "__wrapped__"
    FIELDS staticmethod_type, "__func__", "__wrapped__"
    FIELDS classmethod_descriptor_type, "__name__", "__objclass__"
    FIELDS method_descriptor_type, "__name__", "__objclass__"
    FIELDS wrapper_descriptor_type, "__name__", "__objclass__"
    FIELDS method_wrapper_type, "__self__"
    FIELDS code_type, "co_argcount", "co_consts", "co_exceptiontable", \
           "co_filename", "co_firstlineno", "co_flags", "co_kwonlyargcount", \
           "co_linetable", "co_name", "co_names", "co_nlocals", \
           "co_posonlyargcount", "co_qualname", "co_stacksize"
    FIELDS coro_type, "cr_origin"
    FIELDS frame_object_type, "f_trace_lines"
    FIELDS func_type, "__builtins__", "__closure__", "__doc__", "__module__"
    FIELDS method_type, "__func__", "__self__"
    FIELDS module_type, "__dict__"
    FIELDS property_type, "__doc__", "fdel", "fget", "fset"
    FIELDS super_type, "__self__", "__self_class__", "__thisclass__"
    FIELDS traceback_type, "tb_frame", "tb_lasti"
    FIELDS type_type, "__base__", "__basicsize__", "__dictoffset__", \
           "__flags__", "__itemsize__", "__weakrefoffset__"
    FIELDS generic_alias_type, "__args__", "__origin__", "__unpacked__"
    FIELDS union_type, "__args__"
    FIELDS namespace_type, "__dict__"
    FIELDS weakref_type, "__callback__"
    dq 0
