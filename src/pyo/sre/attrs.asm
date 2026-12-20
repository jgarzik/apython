; sre/attrs.asm - what the types of the re module's objects hold
;
; The argument lists of their methods, the getters of their computed
; attributes, and the dicts of re.Pattern, re.Match and _sre.SRE_Scanner.

%include "macros.inc"
%include "object.inc"
%include "sre.inc"
%include "clinic.inc"
%include "methodinit.inc"

extern clinic_bind
extern core_publish_str
extern dict_add_getset
extern dict_add_member
extern dict_new
extern mappingproxy_new
extern obj_as_index
extern tuple_new
extern type_stamp_methods
extern sre_pattern_type
extern sre_match_type
extern sre_scanner_type
extern sre_template_type

section .rodata
CLINIC_SPEC sre_spec_split, "split", 0, 1, 2, 2, "string", "maxsplit"

section .text

;; ============================================================================
;; sre_args_range(rdi = args after self, rsi = nargs, rdx = &pos,
;;                rcx = &endpos, r8 = a ClinicSpec) -> rax = the string, borrowed
;; Fails: 0
;;
;; (string, pos=0, endpos=sys.maxsize).
;; ============================================================================
SAR_OUT   equ 24                ; 3 Values at [rbp - 24]: string, pos, endpos
SAR_POS   equ 32
SAR_END   equ 40
SAR_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC sre_args_range, SAR_FRAME
    mov [rbp - SAR_POS], rdx
    mov [rbp - SAR_END], rcx
    mov rdx, r8
    lea rcx, [rbp - SAR_OUT]
    call clinic_bind
    ERR_M1 .fail
    xor eax, eax
    mov rdi, [rbp - SAR_OUT + 8]
    test rdi, rdi
    jz .have_pos
    call obj_as_index
    ERR_M1 .fail
.have_pos:
    mov rdx, [rbp - SAR_POS]
    mov [rdx], rax
    mov rax, 0x7fffffffffffffff
    mov rdi, [rbp - SAR_OUT + 16]
    test rdi, rdi
    jz .have_end
    call obj_as_index
    ERR_M1 .fail
.have_end:
    mov rdx, [rbp - SAR_END]
    mov [rdx], rax
    mov rax, [rbp - SAR_OUT]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sre_args_range

;; ============================================================================
;; sre_args_split(rdi = args after self, rsi = nargs, rdx = &maxsplit)
;;   -> rax = the string, borrowed
;; Fails: 0
;; ============================================================================
SAS_OUT   equ 16                ; 2 Values at [rbp - 16]: string, maxsplit
SAS_MAX   equ 24
SAS_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC sre_args_split, SAS_FRAME
    mov [rbp - SAS_MAX], rdx
    lea rdx, [rel sre_spec_split]
    lea rcx, [rbp - SAS_OUT]
    call clinic_bind
    ERR_M1 .fail
    xor eax, eax
    mov rdi, [rbp - SAS_OUT + 8]
    test rdi, rdi
    jz .have_max
    call obj_as_index
    ERR_M1 .fail
.have_max:
    mov rdx, [rbp - SAS_MAX]
    mov [rdx], rax
    mov rax, [rbp - SAS_OUT]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sre_args_split

;; ============================================================================
;; sre_args_sub(rdi = args after self, rsi = nargs, rdx = &string,
;;              rcx = &count, r8 = a ClinicSpec) -> rax = repl, borrowed
;; Fails: 0
;; ============================================================================
SAB_OUT   equ 24                ; 3 Values at [rbp - 24]: repl, string, count
SAB_STR   equ 32
SAB_COUNT equ 40
SAB_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC sre_args_sub, SAB_FRAME
    mov [rbp - SAB_STR], rdx
    mov [rbp - SAB_COUNT], rcx
    mov rdx, r8
    lea rcx, [rbp - SAB_OUT]
    call clinic_bind
    ERR_M1 .fail
    xor eax, eax
    mov rdi, [rbp - SAB_OUT + 16]
    test rdi, rdi
    jz .have_count
    call obj_as_index
    ERR_M1 .fail
.have_count:
    mov rdx, [rbp - SAB_COUNT]
    mov [rdx], rax
    mov rax, [rbp - SAB_OUT + 8]
    mov rdx, [rbp - SAB_STR]
    mov [rdx], rax
    mov rax, [rbp - SAB_OUT]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sre_args_sub

;; sre_pattern_groupindex(rdi = a pattern) -> rax = a mappingproxy, or as in
;;   CPython a new dict when no group has a name
DEF_FUNC_LOCAL sre_pattern_groupindex
    mov rdi, [rdi + SRE_PatternObject.groupindex]
    leave
    test rdi, rdi
    jz dict_new
    cmp qword [rdi + PyDictObject.ob_size], 0
    je dict_new
    jmp mappingproxy_new
END_FUNC sre_pattern_groupindex

;; sre_match_lastindex(rdi = a match) -> rax = an int, or None for no group
DEF_FUNC_BARE_LOCAL sre_match_lastindex
    mov rax, [rdi + SRE_MatchObject.lastindex]
    test rax, rax
    js .none
    V_PACK_I64 rax, rdx
    ret
.none:
    LOAD_NONE rax
    ret
END_FUNC sre_match_lastindex

;; sre_match_regs(rdi = a match) -> rax = the (start, end) pair of every group
SMR_OUT   equ 8
SMR_LEFT  equ 16
SMR_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sre_match_regs, SMR_FRAME
    push rbx
    push r12
    lea rbx, [rdi + SRE_MatchObject.marks]
    mov rax, [rdi + SRE_MatchObject.pattern]
    movsxd rdi, dword [rax + SRE_PatternObject.groups]
    inc rdi
    mov [rbp - SMR_LEFT], rdi
    call tuple_new
    mov [rbp - SMR_OUT], rax
    mov r12, [rax + PyTupleObject.ob_item]
.next:
    mov edi, 2
    call tuple_new
    mov [r12], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rax, [rbx]
    V_PACK_I64 rax, rdx
    mov [rcx], rax
    mov rax, [rbx + 8]
    V_PACK_I64 rax, rdx
    mov [rcx + 8], rax
    add rbx, 16
    add r12, 8
    dec qword [rbp - SMR_LEFT]
    jnz .next
    mov rax, [rbp - SMR_OUT]
    pop r12
    pop rbx
    leave
    ret
END_FUNC sre_match_regs

; SRE_MEMBER name, field, MD_* kind, type
%macro SRE_MEMBER 4
    mov rdi, rbx
    CSTRING rsi, %1
    mov edx, %2
    lea rcx, [rel %4]
    mov r8d, %3
    call dict_add_member
%endmacro

; SRE_GETSET name, getter
%macro SRE_GETSET 2
    mov rdi, rbx
    CSTRING rsi, %1
    lea rdx, [rel %2]
    xor ecx, ecx
    call dict_add_getset
%endmacro

; SRE_METHOD name, method, least, most arguments, counting self
%macro SRE_METHOD 4
%ifnidn %2, sre_self_method
    extern %2
%endif
    ADD_FN_N %%name, %2, %3, %4
section .rodata
%%name: db %1, 0
section .text
%endmacro

; SRE_METHOD_KW name, method: one that binds its own arguments
%macro SRE_METHOD_KW 2
    extern %2
    ADD_FN_KW %%name, %2
section .rodata
%%name: db %1, 0
section .text
%endmacro

; SRE_TYPE type: give the dict in rbx to the type
%macro SRE_TYPE 1
    lea rdi, [rel %1]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
%endmacro

;; ============================================================================
;; sre_types_init() -> nothing
;; Fill the dicts of the re module's types, at startup.
;; ============================================================================
DEF_FUNC sre_types_init, 8      ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax
    SRE_METHOD_KW "match", sre_pattern_match_method
    SRE_METHOD_KW "fullmatch", sre_pattern_fullmatch_method
    SRE_METHOD_KW "search", sre_pattern_search_method
    SRE_METHOD_KW "sub", sre_pattern_sub_method
    SRE_METHOD_KW "subn", sre_pattern_subn_method
    SRE_METHOD_KW "findall", sre_pattern_findall_method
    SRE_METHOD_KW "split", sre_pattern_split_method
    SRE_METHOD_KW "finditer", sre_pattern_finditer_method
    SRE_METHOD_KW "scanner", sre_pattern_scanner_method
    SRE_METHOD "__copy__", sre_self_method, 1, 1
    SRE_METHOD "__deepcopy__", sre_self_method, 2, 2
    SRE_MEMBER "pattern", SRE_PatternObject.pattern, MD_OBJECT_RO, sre_pattern_type
    SRE_MEMBER "flags", SRE_PatternObject.flags, MD_INT_RO, sre_pattern_type
    SRE_MEMBER "groups", SRE_PatternObject.groups, MD_INT_RO, sre_pattern_type
    SRE_GETSET "groupindex", sre_pattern_groupindex
    CSTRING rdi, "__module__"
    CSTRING rsi, "re"
    mov rdx, rbx
    call core_publish_str
    SRE_TYPE sre_pattern_type

    call dict_new
    mov rbx, rax
    SRE_METHOD "group", sre_match_group_method, 1, -1
    SRE_METHOD "start", sre_match_start_method, 1, 2
    SRE_METHOD "end", sre_match_end_method, 1, 2
    SRE_METHOD "span", sre_match_span_method, 1, 2
    SRE_METHOD_KW "groups", sre_match_groups_method
    SRE_METHOD_KW "groupdict", sre_match_groupdict_method
    SRE_METHOD_KW "expand", sre_match_expand_method
    SRE_METHOD "__copy__", sre_self_method, 1, 1
    SRE_METHOD "__deepcopy__", sre_self_method, 2, 2
    SRE_METHOD "__getitem__", sre_match_method_getitem, 2, 2
    SRE_MEMBER "string", SRE_MatchObject.string, MD_OBJECT_RO, sre_match_type
    SRE_MEMBER "re", SRE_MatchObject.pattern, MD_OBJECT_RO, sre_match_type
    SRE_MEMBER "pos", SRE_MatchObject.pos, MD_I64_RO, sre_match_type
    SRE_MEMBER "endpos", SRE_MatchObject.endpos, MD_I64_RO, sre_match_type
    SRE_GETSET "lastindex", sre_match_lastindex
    SRE_GETSET "lastgroup", sre_match_lastgroup
    SRE_GETSET "regs", sre_match_regs
    CSTRING rdi, "__module__"
    CSTRING rsi, "re"
    mov rdx, rbx
    call core_publish_str
    SRE_TYPE sre_match_type

    call dict_new
    mov rbx, rax
    SRE_METHOD_KW "match", sre_scanner_match_method
    SRE_METHOD_KW "search", sre_scanner_search_method
    SRE_MEMBER "pattern", SRE_ScannerObject.pattern, MD_OBJECT_RO, sre_scanner_type
    CSTRING rdi, "__module__"
    CSTRING rsi, "_sre"
    mov rdx, rbx
    call core_publish_str
    SRE_TYPE sre_scanner_type

    call dict_new
    mov rbx, rax
    CSTRING rdi, "__module__"
    CSTRING rsi, "_sre"
    mov rdx, rbx
    call core_publish_str
    SRE_TYPE sre_template_type
    pop rbx
    leave
    ret
END_FUNC sre_types_init

;; sre_match_lastgroup(rdi = a match) -> rax = a str, or None for no group
;; ABI: leaf
DEF_FUNC_BARE_LOCAL sre_match_lastgroup
    mov rax, [rdi + SRE_MatchObject.lastgroup]
    test rax, rax
    jz .none
    INCREF rax
    ret
.none:
    LOAD_NONE rax
    ret
END_FUNC sre_match_lastgroup

;; sre_self_method(rdi = args) -> rax = args[0], owned
;;
;; __copy__ and __deepcopy__ of patterns and matches, which never change.
;; ABI: leaf
DEF_FUNC_BARE_LOCAL sre_self_method
    mov rax, [rdi]
    INCREF rax
    ret
END_FUNC sre_self_method
