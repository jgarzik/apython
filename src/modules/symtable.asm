; symtable.asm - native `_symtable` module exposing the compiler's symbol table.
;
; Implements CPython 3.12's `_symtable` extension over the existing native
; compiler pipeline (`comp_init` -> `lex_run` -> `par_*` -> `sym_build`):
;   - `_symtable.symtable(source, filename, compile_type)` -> root `ste`
;   - `ste` (`<class 'symtable entry'>`): read-only `id`, `name`, `symbols`,
;     `varnames`, `children`, `nested`, `type`, `lineno`; hashable + repr
;   - All 24 CPython `_symtable` constants (`USE`, `DEF_*`, `LOCAL`..`CELL`,
;     `SCOPE_OFF`, `SCOPE_MASK`, `TYPE_*`)

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"


extern _bytes_decode_impl
extern ap_free
extern ap_malloc
extern str_data_cmp
extern ast_at
extern ast_written_name
extern dict_setdefault
extern builtin_func_new_checked
extern bytearray_type
extern bytes_from_data
extern bytes_type
extern comp_free
extern comp_init
extern comp_set_pending
extern dict_new
extern dict_set_str
extern exc_TypeError_type
extern exc_ValueError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern lex_run
extern list_append
extern list_new
extern memchr
extern module_new
extern obj_decref
extern par_eval_root
extern par_module
extern par_single_check
extern set_exception
extern snprintf
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern sym_at
extern sym_build
extern sym_params_into
extern type_type

; CPython 3.12 _symtable constants
CPY_DEF_GLOBAL      equ 1
CPY_DEF_LOCAL       equ 2
CPY_DEF_PARAM       equ 4
CPY_DEF_NONLOCAL    equ 8
CPY_USE             equ 16
CPY_DEF_FREE        equ 32
CPY_DEF_FREE_CLASS  equ 64
CPY_DEF_IMPORT      equ 128
CPY_DEF_ANNOT       equ 256
CPY_DEF_BOUND       equ 134             ; DEF_LOCAL | DEF_PARAM | DEF_IMPORT
CPY_SCOPE_OFF       equ 12
CPY_SCOPE_MASK      equ 15
CPY_LOCAL           equ 1
CPY_GLOBAL_EXPLICIT equ 2
CPY_GLOBAL_IMPLICIT equ 3
CPY_FREE            equ 4
CPY_CELL            equ 5
CPY_TYPE_FUNCTION   equ 0
CPY_TYPE_CLASS      equ 1
CPY_TYPE_MODULE     equ 2
CPY_TYPE_ANNOTATION equ 3
CPY_TYPE_TV_BOUND   equ 4
CPY_TYPE_TYPE_ALIAS equ 5
CPY_TYPE_TYPE_PARAM equ 6

; PySymtableEntryObject layout (GC-tracked)
STE_ID       equ PyObject_size          ; +24: qword unique id
STE_NAME     equ PyObject_size + 8      ; +32: PyStrObject* (owned)
STE_SYMBOLS  equ PyObject_size + 16     ; +40: PyDictObject* (owned)
STE_VARNAMES equ PyObject_size + 24     ; +48: PyListObject* (owned)
STE_CHILDREN equ PyObject_size + 32     ; +56: PyListObject* (owned)
STE_TYPE     equ PyObject_size + 40     ; +64: qword CPY_TYPE_*
STE_LINENO   equ PyObject_size + 48     ; +72: qword lineno
STE_NESTED   equ PyObject_size + 56     ; +80: qword 0 or 1
STE_SIZE     equ PyObject_size + 64     ; 88 bytes

section .text

;; ============================================================================
;; ste_dealloc(rdi = ste) -> void
;; ============================================================================
DEF_FUNC_LOCAL ste_dealloc, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + STE_NAME]
    test rdi, rdi
    jz .no_name
    mov qword [rbx + STE_NAME], 0
    call obj_decref
.no_name:
    mov rdi, [rbx + STE_SYMBOLS]
    test rdi, rdi
    jz .no_syms
    mov qword [rbx + STE_SYMBOLS], 0
    call obj_decref
.no_syms:
    mov rdi, [rbx + STE_VARNAMES]
    test rdi, rdi
    jz .no_vars
    mov qword [rbx + STE_VARNAMES], 0
    call obj_decref
.no_vars:
    mov rdi, [rbx + STE_CHILDREN]
    test rdi, rdi
    jz .no_ch
    mov qword [rbx + STE_CHILDREN], 0
    call obj_decref
.no_ch:
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC ste_dealloc

;; ============================================================================
;; ste_traverse(rdi = ste, r14 = visit callback) -> void
;; ============================================================================
DEF_FUNC_LOCAL ste_traverse, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + STE_SYMBOLS]
    VISIT_PTR rdi
    mov rdi, [rbx + STE_VARNAMES]
    VISIT_PTR rdi
    mov rdi, [rbx + STE_CHILDREN]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC ste_traverse

;; ============================================================================
;; ste_clear(rdi = ste) -> int
;; ============================================================================
DEF_FUNC_LOCAL ste_clear, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + STE_SYMBOLS]
    test rdi, rdi
    jz .c_vars
    mov qword [rbx + STE_SYMBOLS], 0
    call obj_decref
.c_vars:
    mov rdi, [rbx + STE_VARNAMES]
    test rdi, rdi
    jz .c_ch
    mov qword [rbx + STE_VARNAMES], 0
    call obj_decref
.c_ch:
    mov rdi, [rbx + STE_CHILDREN]
    test rdi, rdi
    jz .done
    mov qword [rbx + STE_CHILDREN], 0
    call obj_decref
.done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ste_clear

;; ============================================================================
;; ste_hash(rdi = ste) -> rax = hash
;; ============================================================================
DEF_FUNC_LOCAL ste_hash, 0
    mov rax, [rdi + STE_ID]
    cmp rax, -1
    jne .ok
    mov rax, -2
.ok:
    leave
    ret
END_FUNC ste_hash

;; ============================================================================
;; ste_repr(rdi = ste) -> Value (PyStrObject*)
;; Formats `<symtable entry name(id), line lineno>`.
;; ============================================================================
STR_BUF   equ 256
STR_FRAME equ 256                       ; + 0 pushes = 256, 16-aligned
DEF_FUNC_LOCAL ste_repr, STR_FRAME
    mov rcx, [rdi + STE_NAME]
    lea rcx, [rcx + PyStrObject.data]
    mov r8, [rdi + STE_ID]
    mov r9, [rdi + STE_LINENO]
    lea rdi, [rbp - STR_BUF]
    mov esi, STR_BUF
    lea rdx, [rel st_repr_fmt]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - STR_BUF]
    call str_from_cstr_heap
    leave
    ret
END_FUNC ste_repr

;; ============================================================================
;; ste_getattr(rdi = ste, rsi = PyStrObject *name) -> Value or 0
;; ============================================================================
STG_SELF  equ 8
STG_NAME  equ 16
STG_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ste_getattr, STG_FRAME
    mov [rbp - STG_SELF], rdi
    lea rax, [rsi + PyStrObject.data]
    mov [rbp - STG_NAME], rax

    mov rdi, rax
    CSTRING rsi, "id"
    call str_data_cmp
    test eax, eax
    jz .get_id

    mov rdi, [rbp - STG_NAME]
    CSTRING rsi, "name"
    call str_data_cmp
    test eax, eax
    jz .get_name

    mov rdi, [rbp - STG_NAME]
    CSTRING rsi, "symbols"
    call str_data_cmp
    test eax, eax
    jz .get_symbols

    mov rdi, [rbp - STG_NAME]
    CSTRING rsi, "varnames"
    call str_data_cmp
    test eax, eax
    jz .get_varnames

    mov rdi, [rbp - STG_NAME]
    CSTRING rsi, "children"
    call str_data_cmp
    test eax, eax
    jz .get_children

    mov rdi, [rbp - STG_NAME]
    CSTRING rsi, "type"
    call str_data_cmp
    test eax, eax
    jz .get_type

    mov rdi, [rbp - STG_NAME]
    CSTRING rsi, "lineno"
    call str_data_cmp
    test eax, eax
    jz .get_lineno

    mov rdi, [rbp - STG_NAME]
    CSTRING rsi, "nested"
    call str_data_cmp
    test eax, eax
    jz .get_nested

    xor eax, eax
    leave
    ret

.get_id:
    mov rax, [rbp - STG_SELF]
    mov rdi, [rax + STE_ID]
    call val_from_i64
    leave
    ret
.get_name:
    mov rax, [rbp - STG_SELF]
    mov rax, [rax + STE_NAME]
    INCREF rax
    leave
    ret
.get_symbols:
    mov rax, [rbp - STG_SELF]
    mov rax, [rax + STE_SYMBOLS]
    INCREF rax
    leave
    ret
.get_varnames:
    mov rax, [rbp - STG_SELF]
    mov rax, [rax + STE_VARNAMES]
    INCREF rax
    leave
    ret
.get_children:
    mov rax, [rbp - STG_SELF]
    mov rax, [rax + STE_CHILDREN]
    INCREF rax
    leave
    ret
.get_type:
    mov rax, [rbp - STG_SELF]
    mov rdi, [rax + STE_TYPE]
    call val_from_i64
    leave
    ret
.get_lineno:
    mov rax, [rbp - STG_SELF]
    mov rdi, [rax + STE_LINENO]
    call val_from_i64
    leave
    ret
.get_nested:
    mov rax, [rbp - STG_SELF]
    mov rdi, [rax + STE_NESTED]
    call val_from_i64
    leave
    ret
END_FUNC ste_getattr

;; ============================================================================
;; ste_translate_flags(edi = internal compiler flags) -> eax = CPython flags
;; Translates compiler.inc DEF_* / SYM_* bitmask to CPython _symtable flags.
;; ============================================================================
DEF_FUNC_BARE_LOCAL ste_translate_flags
    xor eax, eax
    test edi, DEF_GLOBAL
    jz .f1
    or eax, CPY_DEF_GLOBAL
.f1:
    test edi, DEF_LOCAL
    jz .f2
    or eax, CPY_DEF_LOCAL
.f2:
    test edi, DEF_PARAM
    jz .f3
    or eax, CPY_DEF_PARAM
.f3:
    test edi, DEF_NONLOCAL
    jz .f4
    or eax, CPY_DEF_NONLOCAL
.f4:
    test edi, DEF_IMPORT
    jz .f5
    or eax, CPY_DEF_IMPORT
.f5:
    test edi, DEF_USE
    jz .f6
    or eax, CPY_USE
.f6:
    test edi, DEF_FREE_CLASS
    jz .f7
    or eax, CPY_DEF_FREE_CLASS
.f7:
    test edi, DEF_ANNOT
    jz .f8
    or eax, CPY_DEF_ANNOT
.f8:
    ; Resolved scope sits in bits 12..14 in both compiler.inc and CPython!
    mov ecx, edi
    and ecx, SCOPE_MASK
    or eax, ecx
    ret
END_FUNC ste_translate_flags

;; ============================================================================
;; ste_written_name(rdi = Comp*, esi = the def, class or alias node)
;;   -> rax = its name as the source spells it, borrowed
;; ============================================================================
DEF_FUNC_LOCAL ste_written_name, 8
    push rbx
    mov rbx, rdi
    call ast_at
    mov esi, [rax + AstNode.a]
    cmp byte [rax + AstNode.kind], AST_TYPEALIAS
    jne .have_index
    mov rdi, rbx                        ; an alias holds an AST_NAME node
    call ast_at
    mov esi, [rax + AstNode.a]
.have_index:
    mov rdi, rbx
    call ast_written_name
    pop rbx
    leave
    ret
END_FUNC ste_written_name

;; ============================================================================
;; ste_add_symbols(rdi = Comp*, esi = scope index, rdx = the dict, ecx = merging)
;;   -> eax = 0, or -1
;; Adds the names a block mentions, then those of the comprehensions inlined
;; into it, which have no table of their own, and then the ones it only passes
;; through to a block inside.  The first to add a name decides its flags, and
;; the .0 of an inlined comprehension is left out.
;; Fails: -1
;; ============================================================================
SAS_DICT  equ 32
SAS_MERGE equ 40
SAS_I     equ 48
SAS_SCOPE equ 56
SAS_KIND  equ 64
SAS_ENTRY equ 72
SAS_FRAME equ 72                        ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL ste_add_symbols, SAS_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - SAS_SCOPE], rsi
    mov [rbp - SAS_DICT], rdx
    mov [rbp - SAS_MERGE], rcx
    xor ecx, ecx                        ; the ones it mentions
    call .own
    ERR_M1 .fail

    mov qword [rbp - SAS_I], 0
.next_child:
    mov rdi, rbx
    mov rsi, [rbp - SAS_SCOPE]
    mov rdx, [rbp - SAS_I]
    inc qword [rbp - SAS_I]
    call ste_child
    test eax, eax
    jz .children_done
    mov r13d, eax
    mov rdi, rbx
    mov esi, eax
    call sym_at
    test dword [rax + Scope.flags], SCF_INLINED
    jz .next_child
    mov rdi, rbx
    mov esi, r13d
    mov rdx, [rbp - SAS_DICT]
    mov ecx, 1
    call ste_add_symbols
    ERR_M1 .fail
    jmp .next_child
.children_done:
    mov ecx, 1                          ; the ones it passes through
    call .own
    ERR_M1 .fail
    xor eax, eax
    jmp .ret
.fail:
    mov eax, -1
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret

; .own(ecx = 0 for the names with a DEF_ flag, 1 for the others) -> eax = 0 or -1
.own:
    push r14
    mov r14d, ecx
    mov rdi, rbx
    mov rsi, [rbp - SAS_SCOPE]
    call sym_at
    mov r12, [rax + Scope.symbols]
    mov ecx, [rax + Scope.kind]
    mov [rbp - SAS_KIND], rcx
    mov qword [rbp - SAS_I], 0
    test r12, r12
    jz .own_done
.own_next:
    mov rcx, [rbp - SAS_I]
    cmp rcx, [r12 + PyDictObject.dk_nentries]
    jge .own_done
    inc qword [rbp - SAS_I]
    imul rdx, rcx, DICT_ENTRY_SIZE
    add rdx, [r12 + PyDictObject.entries]
    mov r13, [rdx + DictEntry.key]
    test r13, r13
    jz .own_next
    mov rax, [rbp - SAS_KIND]
    cmp eax, SCOPE_CLASS
    jne .own_flags
    mov [rbp - SAS_ENTRY], rdx
    lea rdi, [r13 + PyStrObject.data]   ; the compiler's cell for the namespace
    CSTRING rsi, "__classdict__"
    call str_data_cmp
    test eax, eax
    jz .own_next
    mov rdx, [rbp - SAS_ENTRY]
.own_flags:
    mov rdi, [rdx + DictEntry.value]
    V_TO_I64 rdi                        ; the compiler's own flags
    cmp qword [rbp - SAS_MERGE], 0
    je .own_translate
    test edi, DEF_PARAM
    jnz .own_next
.own_translate:
    call ste_translate_flags
    xor ecx, ecx
    test eax, (1 << CPY_SCOPE_OFF) - 1
    setz cl
    cmp ecx, r14d
    jne .own_next
    mov edi, eax
    call val_from_i64
    mov rdi, [rbp - SAS_DICT]
    mov rsi, r13
    mov rdx, rax                        ; a small int
    call dict_setdefault
    ERR_NULL .own_fail
    DECREF_V rax, rcx
    jmp .own_next
.own_done:
    xor eax, eax
    pop r14
    ret
.own_fail:
    mov eax, -1
    pop r14
    ret
END_FUNC ste_add_symbols

;; ============================================================================
;; ste_child(rdi = Comp*, esi = scope index, rdx = i) -> eax = its i'th child
;;   scope, or 0 past the last
;; ============================================================================
SCH_I equ 8
DEF_FUNC_LOCAL ste_child, 16
    mov [rbp - SCH_I], rdx
    call sym_at
    mov rdx, [rbp - SCH_I]
    cmp rdx, [rax + Scope.children + Buf.len]
    jae .none
    mov rax, [rax + Scope.children + Buf.data]
    mov eax, [rax + rdx*4]
    leave
    ret
.none:
    xor eax, eax
    leave
    ret
END_FUNC ste_child

;; ============================================================================
;; ste_add_children(rdi = Comp*, esi = scope index, rdx = the list, rcx = nested)
;;   -> eax = 0, or -1
;; Appends a table for each block inside this one; a comprehension inlined into
;; it gives its own children instead.
;; Fails: -1
;; ============================================================================
SAC_LIST   equ 32
SAC_NESTED equ 40
SAC_I      equ 48
SAC_FRAME  equ 56                       ; + 3 pushes = 80, 16-aligned
DEF_FUNC_LOCAL ste_add_children, SAC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    mov [rbp - SAC_LIST], rdx
    mov [rbp - SAC_NESTED], rcx
    mov qword [rbp - SAC_I], 0
.next:
    mov rdi, rbx
    mov esi, r12d
    mov rdx, [rbp - SAC_I]
    inc qword [rbp - SAC_I]
    call ste_child
    test eax, eax
    jz .done
    mov r13d, eax
    mov rdi, rbx
    mov esi, eax
    call sym_at
    test dword [rax + Scope.flags], SCF_INLINED
    jnz .inlined
    mov rdi, rbx
    mov esi, r13d
    mov rdx, [rbp - SAC_NESTED]
    call ste_build_tree
    ERR_NULL .fail
    mov r13, rax
    mov rdi, [rbp - SAC_LIST]
    mov rsi, rax
    call list_append                    ; err: checked once the table is released
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, r13
    call obj_decref
    pop rax
    pop rcx
    ERR_M1 .fail
    jmp .next
.inlined:
    mov rdi, rbx
    mov esi, r13d
    mov rdx, [rbp - SAC_LIST]
    mov ecx, 1                          ; a comprehension nests what is in it
    call ste_add_children
    ERR_M1 .fail
    jmp .next
.done:
    xor eax, eax
    jmp .ret
.fail:
    mov eax, -1
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ste_add_children

;; ============================================================================
;; ste_build_tree(rdi = Comp*, esi = scope_idx, edx = nested_flag) -> ste or 0
;; Recursively converts a compiler Scope subtree into PySymtableEntryObjects.
;; Fails: 0
;; ============================================================================
SBT_COMP   equ 8
SBT_SCIDX  equ 16
SBT_NESTED equ 24
SBT_STE    equ 32
SBT_SCOPE  equ 40
SBT_IDX    equ 48
SBT_NEXTN  equ 56
SBT_FRAME  equ 64                       ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL ste_build_tree, SBT_FRAME
    push rbx
    push r12
    mov [rbp - SBT_COMP], rdi
    mov [rbp - SBT_SCIDX], rsi
    mov [rbp - SBT_NESTED], rdx

    ; Allocate GC-tracked ste
    mov edi, STE_SIZE
    lea rsi, [rel ste_type]
    call gc_alloc
    test rax, rax
    jz .fail
    mov [rbp - SBT_STE], rax
    mov [rax + STE_ID], rax             ; unique non-zero id
    mov qword [rax + STE_NAME], 0
    mov qword [rax + STE_SYMBOLS], 0
    mov qword [rax + STE_VARNAMES], 0
    mov qword [rax + STE_CHILDREN], 0
    mov rdx, [rbp - SBT_NESTED]
    mov [rax + STE_NESTED], rdx
    mov rdi, rax
    call gc_track

    ; Look up Scope*
    mov rdi, [rbp - SBT_COMP]
    mov rsi, [rbp - SBT_SCIDX]
    call sym_at
    mov [rbp - SBT_SCOPE], rax
    mov r12, rax

    ; Determine CPython type, name, lineno, and next_nested flag
    mov eax, dword [r12 + Scope.kind]
    cmp eax, SCOPE_MODULE
    je .kind_module
    cmp eax, SCOPE_CLASS
    je .kind_class
    cmp eax, SCOPE_LAMBDA
    je .kind_lambda
    cmp eax, SCOPE_COMP
    je .kind_comp
    ; SCOPE_FUNCTION (or PEP 695 wrapper/alias/typevar bound)
    mov qword [rbp - SBT_NEXTN], 1
    mov rdi, [rbp - SBT_COMP]
    mov esi, dword [r12 + Scope.node]
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    mov edx, dword [rax + AstNode.lineno]
    mov rbx, [rbp - SBT_STE]
    mov [rbx + STE_LINENO], rdx
    cmp ecx, AST_TYPEPARAMS
    je .kind_typeparam
    cmp ecx, AST_TYPEALIAS
    je .kind_typealias
    cmp ecx, AST_TYPEVAR
    je .kind_tvbound
    mov qword [rbx + STE_TYPE], CPY_TYPE_FUNCTION
    jmp .name_from_scope
.kind_typeparam:
    mov qword [rbx + STE_TYPE], CPY_TYPE_TYPE_PARAM
    ; PEP 695 type-param wrapper scopes don't store a name in Scope.name;
    ; CPython gives them the same name as the wrapped def/class/typealias
    ; (the last child in Scope.children).
    mov rcx, [r12 + Scope.children + Buf.len]
    test rcx, rcx
    jz .name_from_scope
    mov rax, [r12 + Scope.children + Buf.data]
    mov esi, dword [rax + rcx*4 - 4]
    mov rdi, [rbp - SBT_COMP]
    call sym_at
    mov rdi, [rbp - SBT_COMP]
    mov esi, [rax + Scope.node]
    call ste_written_name
    INCREF rax
    mov [rbx + STE_NAME], rax
    jmp .have_meta
.kind_typealias:
    mov qword [rbx + STE_TYPE], CPY_TYPE_TYPE_ALIAS
    jmp .name_from_scope
.kind_tvbound:
    mov qword [rbx + STE_TYPE], CPY_TYPE_TV_BOUND
    ; TypeVar bound/constraint scope takes the TypeVar's own name (AstNode.a)
    mov rdi, [rbp - SBT_COMP]
    mov esi, dword [r12 + Scope.node]
    call ast_at
    mov esi, dword [rax + AstNode.a]
    mov rdi, [rbp - SBT_COMP]
    call ast_written_name
    INCREF rax
    mov [rbx + STE_NAME], rax
    jmp .have_meta

.kind_module:
    mov qword [rbp - SBT_NEXTN], 0
    mov rbx, [rbp - SBT_STE]
    mov qword [rbx + STE_TYPE], CPY_TYPE_MODULE
    mov qword [rbx + STE_LINENO], 0
    CSTRING rdi, "top"
    call str_from_cstr_heap
    test rax, rax
    jz .fail_ste
    mov [rbx + STE_NAME], rax
    jmp .have_meta

.kind_class:
    mov rax, [rbp - SBT_NESTED]
    mov [rbp - SBT_NEXTN], rax
    mov rbx, [rbp - SBT_STE]
    mov qword [rbx + STE_TYPE], CPY_TYPE_CLASS
    mov rdi, [rbp - SBT_COMP]
    mov esi, dword [r12 + Scope.node]
    call ast_at
    mov edx, dword [rax + AstNode.lineno]
    mov [rbx + STE_LINENO], rdx
    jmp .name_from_scope

.kind_lambda:
    mov qword [rbp - SBT_NEXTN], 1
    mov rbx, [rbp - SBT_STE]
    mov qword [rbx + STE_TYPE], CPY_TYPE_FUNCTION
    mov rdi, [rbp - SBT_COMP]
    mov esi, dword [r12 + Scope.node]
    call ast_at
    mov edx, dword [rax + AstNode.lineno]
    mov [rbx + STE_LINENO], rdx
    CSTRING rdi, "lambda"
    call str_from_cstr_heap
    test rax, rax
    jz .fail_ste
    mov [rbx + STE_NAME], rax
    jmp .have_meta

.kind_comp:
    mov qword [rbp - SBT_NEXTN], 1
    mov rbx, [rbp - SBT_STE]
    mov qword [rbx + STE_TYPE], CPY_TYPE_FUNCTION
    mov rdi, [rbp - SBT_COMP]
    mov esi, dword [r12 + Scope.node]
    call ast_at
    mov edx, dword [rax + AstNode.lineno]
    mov [rbx + STE_LINENO], rdx
    movzx ecx, byte [rax + AstNode.kind]
    CSTRING rdi, "listcomp"
    cmp ecx, AST_LISTCOMP
    je .comp_name_ok
    CSTRING rdi, "setcomp"
    cmp ecx, AST_SETCOMP
    je .comp_name_ok
    CSTRING rdi, "dictcomp"
    cmp ecx, AST_DICTCOMP
    je .comp_name_ok
    CSTRING rdi, "genexpr"
.comp_name_ok:
    call str_from_cstr_heap
    test rax, rax
    jz .fail_ste
    mov [rbx + STE_NAME], rax
    jmp .have_meta

.name_from_scope:
    mov rdi, [rbp - SBT_COMP]
    mov esi, [r12 + Scope.node]
    call ste_written_name
    INCREF rax
    mov [rbx + STE_NAME], rax

.have_meta:
    ; Build symbols dict (translated to CPython flags)
    call dict_new
    test rax, rax
    jz .fail_ste
    mov rbx, [rbp - SBT_STE]
    mov [rbx + STE_SYMBOLS], rax

    mov rdi, [rbp - SBT_COMP]
    mov rsi, [rbp - SBT_SCIDX]
    mov rdx, rax
    xor ecx, ecx
    call ste_add_symbols
    ERR_M1 .fail_ste

    ; Build varnames list (parameter names in CPython order for functions/lambdas)
    xor edi, edi
    call list_new
    test rax, rax
    jz .fail_ste
    mov rbx, [rbp - SBT_STE]
    mov [rbx + STE_VARNAMES], rax

    mov r12, [rbp - SBT_SCOPE]
    mov eax, dword [r12 + Scope.kind]
    cmp eax, SCOPE_FUNCTION
    je .vars_func
    cmp eax, SCOPE_LAMBDA
    je .vars_lambda
    cmp eax, SCOPE_COMP
    je .vars_comp
    jmp .vars_done

.vars_comp:
    ; Comprehension/genexpr blocks carry synthetic first parameter '.0'
    ; (Lib/symtable.py Class.get_methods checks `'.0' in st.varnames` to
    ; distinguish a generator expression from a method named `genexpr`).
    CSTRING rdi, ".0"
    call str_from_cstr_heap
    test rax, rax
    jz .fail_ste
    push rax
    sub rsp, 8
    mov rbx, [rbp - SBT_STE]
    mov rdi, [rbx + STE_VARNAMES]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_dot0
    add rsp, 8
    pop rdi
    call obj_decref
    jmp .vars_done
.fail_dot0:
    add rsp, 8
    pop rdi
    call obj_decref
    jmp .fail_ste

.vars_func:
    mov rdi, [rbp - SBT_COMP]
    mov esi, dword [r12 + Scope.node]
    call ast_at
    cmp byte [rax + AstNode.kind], AST_FUNCTIONDEF
    jne .vars_done
    mov esi, dword [rax + AstNode.b]
    jmp .vars_populate
.vars_lambda:
    mov rdi, [rbp - SBT_COMP]
    mov esi, dword [r12 + Scope.node]
    call ast_at
    mov esi, dword [rax + AstNode.a]
.vars_populate:
    test esi, esi
    jz .vars_done
    mov rdi, [rbp - SBT_COMP]
    mov ecx, dword [rbp - SBT_SCIDX]
    mov dword [rdi + Comp.cur_scope], ecx
    call sym_params_into
    ; Refresh Scope* (Buf may not have moved, safe to re-fetch)
    mov rdi, [rbp - SBT_COMP]
    mov rsi, [rbp - SBT_SCIDX]
    call sym_at
    mov [rbp - SBT_SCOPE], rax
    mov r12, rax
    mov qword [rbp - SBT_IDX], 0
.var_loop:
    mov rcx, [rbp - SBT_IDX]
    cmp rcx, [r12 + Scope.varnames + Buf.len]
    jae .vars_done
    mov rax, [r12 + Scope.varnames + Buf.data]
    mov rsi, [rax + rcx*8]
    mov rbx, [rbp - SBT_STE]
    mov rdi, [rbx + STE_VARNAMES]
    call list_append
    ERR_M1 .fail_ste
    inc qword [rbp - SBT_IDX]
    jmp .var_loop
.vars_done:

    ; Build children list recursively from Scope.children (u32 scope indices)
    xor edi, edi
    call list_new
    test rax, rax
    jz .fail_ste
    mov rbx, [rbp - SBT_STE]
    mov [rbx + STE_CHILDREN], rax

    mov rdi, [rbp - SBT_COMP]
    mov rsi, [rbp - SBT_SCIDX]
    mov rdx, rax
    mov rcx, [rbp - SBT_NEXTN]
    call ste_add_children
    ERR_M1 .fail_ste

.done:
    mov rax, [rbp - SBT_STE]
    pop r12
    pop rbx
    leave
    ret

.fail_ste:
    mov rdi, [rbp - SBT_STE]
    call obj_decref
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ste_build_tree

;; ============================================================================
;; st_decode_bytes_coding(rdi = const char *buf, rsi = len) -> PyStrObject* or 0
;; Scans the first two lines for a PEP 263 coding cookie (`coding[:=]\s*NAME`).
;; If present, decodes `buf[0..len]` using that codec via `_bytes_decode_impl`
;; and returns an owned UTF-8 PyStrObject*. Returns 0 with no pending exception
;; when no coding cookie is present (caller keeps raw UTF-8 bytes).
;; Fails: 0?
;; ============================================================================
SDC_BUF   equ 8
SDC_LEN   equ 16
SDC_BYTES equ 24
SDC_ENC   equ 32
SDC_RES   equ 40
SDC_FRAME equ 48                        ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL st_decode_bytes_coding, SDC_FRAME
    push rbx
    push r12
    mov [rbp - SDC_BUF], rdi
    mov [rbp - SDC_LEN], rsi
    ; Find end of line 2
    xor ecx, ecx
    xor r8d, r8d                        ; newline count
.scan_lines:
    cmp rcx, rsi
    jae .lines_end
    cmp byte [rdi + rcx], 10            ; '\n'
    jne .sl_next
    inc r8d
    cmp r8d, 2
    jae .lines_end
.sl_next:
    inc rcx
    jmp .scan_lines
.lines_end:
    ; Scan [0..rcx) for "coding" followed by ':' or '='
    mov r12, rcx                        ; header limit
    xor ebx, ebx
.find_coding:
    lea rax, [rbx + 7]
    cmp rax, r12
    ja .no_cookie
    cmp byte [rdi + rbx], 'c'
    jne .fc_next
    cmp byte [rdi + rbx + 1], 'o'
    jne .fc_next
    cmp byte [rdi + rbx + 2], 'd'
    jne .fc_next
    cmp byte [rdi + rbx + 3], 'i'
    jne .fc_next
    cmp byte [rdi + rbx + 4], 'n'
    jne .fc_next
    cmp byte [rdi + rbx + 5], 'g'
    jne .fc_next
    movzx eax, byte [rdi + rbx + 6]
    cmp al, ':'
    je .found_coding
    cmp al, '='
    je .found_coding
.fc_next:
    inc rbx
    jmp .find_coding

.found_coding:
    add rbx, 7
.skip_ws:
    cmp rbx, r12
    jae .no_cookie
    movzx eax, byte [rdi + rbx]
    cmp al, ' '
    je .ws_next
    cmp al, 9                           ; '\t'
    je .ws_next
    jmp .enc_start
.ws_next:
    inc rbx
    jmp .skip_ws

.enc_start:
    mov r8, rbx                         ; start of encoding name
.enc_scan:
    cmp rbx, r12
    jae .enc_end
    movzx eax, byte [rdi + rbx]
    cmp al, '-'
    je .enc_ok
    cmp al, '_'
    je .enc_ok
    cmp al, '.'
    je .enc_ok
    cmp al, '0'
    jb .enc_end
    cmp al, '9'
    jbe .enc_ok
    or al, 0x20
    cmp al, 'a'
    jb .enc_end
    cmp al, 'z'
    jbe .enc_ok
    jmp .enc_end
.enc_ok:
    inc rbx
    jmp .enc_scan
.enc_end:
    mov rsi, rbx
    sub rsi, r8
    test rsi, rsi
    jz .no_cookie
    lea rdi, [rdi + r8]
    call str_new_heap
    test rax, rax
    jz .no_cookie
    mov [rbp - SDC_ENC], rax

    mov rdi, [rbp - SDC_BUF]
    mov rsi, [rbp - SDC_LEN]
    call bytes_from_data
    test rax, rax
    jz .fail_enc
    mov [rbp - SDC_BYTES], rax

    sub rsp, 16
    mov [rsp], rax
    mov rcx, [rbp - SDC_ENC]
    mov [rsp + 8], rcx
    mov rdi, rsp
    mov esi, 2
    call _bytes_decode_impl             ; err: propagated via SDC_RES
    add rsp, 16
    mov [rbp - SDC_RES], rax
    mov rdi, [rbp - SDC_BYTES]
    call obj_decref
    mov rdi, [rbp - SDC_ENC]
    call obj_decref
    mov rax, [rbp - SDC_RES]
    pop r12
    pop rbx
    leave
    ret
.fail_enc:
    mov rdi, [rbp - SDC_ENC]
    call obj_decref
.no_cookie:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC st_decode_bytes_coding

;; ============================================================================
;; st_symtable_fn(rdi = args, rsi = nargs) -> root ste or 0
;; _symtable.symtable(source, filename, compile_type)
;; ============================================================================
STF_SRC     equ 8
STF_SRCLEN  equ 16
STF_FNAME   equ 24
STF_MODE    equ 32
STF_COMP    equ 40
STF_ROOT    equ 48
STF_RES       equ 56
STF_DECODED   equ 64
STF_FNAME_OWN equ 72
STF_FRAME     equ 88                    ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL st_symtable_fn, STF_FRAME
    push rbx
    NO_KEYWORDS_RET "symtable() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - STF_COMP], 0
    mov qword [rbp - STF_DECODED], 0
    mov qword [rbp - STF_FNAME_OWN], 0

    ; arg 0: source (str, bytes, or bytearray)
    mov rdi, [rbx]
    V_TEST_PTR rdi, rax
    ja .bad_src
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .src_is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .src_is_str
    IS_TYPE rax, bytes_type
    je .src_is_bytes
    IS_TYPE rax, bytearray_type
    je .src_is_ba
    jmp .bad_src
.src_is_str:
    lea rcx, [rdi + PyStrObject.data]
    mov rdx, [rdi + PyStrObject.ob_size]
    jmp .src_check_nul
.src_is_bytes:
    lea rcx, [rdi + PyBytesObject.data]
    mov rdx, [rdi + PyBytesObject.ob_size]
    jmp .src_bytes_decode
.src_is_ba:
    mov rcx, [rdi + PyByteArrayObject.ob_bytes]
    mov rdx, [rdi + PyByteArrayObject.ob_size]
.src_bytes_decode:
    mov [rbp - STF_SRC], rcx
    mov [rbp - STF_SRCLEN], rdx
    mov rdi, rcx
    mov rsi, rdx
    call st_decode_bytes_coding
    ERR_PENDING .fail
    test rax, rax
    jz .src_bytes_raw
    mov [rbp - STF_DECODED], rax
    lea rcx, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    jmp .src_check_nul
.src_bytes_raw:
    mov rcx, [rbp - STF_SRC]
    mov rdx, [rbp - STF_SRCLEN]
.src_check_nul:
    mov [rbp - STF_SRC], rcx
    mov [rbp - STF_SRCLEN], rdx
    test rdx, rdx
    jz .src_ok
    mov rdi, rcx
    xor esi, esi
    call memchr wrt ..plt
    test rax, rax
    jnz .src_nul
.src_ok:

    ; arg 1: filename (str or bytes)
    mov rdi, [rbx + ARG1]
    V_TEST_PTR rdi, rax
    ja .bad_fname
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .fname_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .fname_ok
    IS_TYPE rax, bytes_type
    jne .bad_fname
    lea rsi, [rdi + PyBytesObject.ob_size]
    mov rsi, [rsi]
    lea rdi, [rdi + PyBytesObject.data]
    call str_new_heap
    test rax, rax
    jz .fail
    mov [rbp - STF_FNAME_OWN], rax
    mov rdi, rax
.fname_ok:
    mov [rbp - STF_FNAME], rdi

    ; arg 2: compile_type ("exec", "eval", or "single")
    mov rdi, [rbx + ARG2]
    V_TEST_PTR rdi, rax
    ja .bad_mode_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .mode_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_mode_type
.mode_str:
    lea rbx, [rdi + PyStrObject.data]
    mov rdi, rbx
    CSTRING rsi, "exec"
    call str_data_cmp
    test eax, eax
    jz .mode_exec
    mov rdi, rbx
    CSTRING rsi, "eval"
    call str_data_cmp
    test eax, eax
    jz .mode_eval
    mov rdi, rbx
    CSTRING rsi, "single"
    call str_data_cmp
    test eax, eax
    jz .mode_single
    jmp .bad_mode_val
.mode_exec:
    mov qword [rbp - STF_MODE], CMODE_EXEC
    jmp .do_compile
.mode_eval:
    mov qword [rbp - STF_MODE], CMODE_EVAL
    jmp .do_compile
.mode_single:
    mov qword [rbp - STF_MODE], CMODE_SINGLE

.do_compile:
    mov edi, Comp_size
    call ap_malloc
    test rax, rax
    jz .fail
    mov [rbp - STF_COMP], rax

    mov rdi, rax
    mov rsi, [rbp - STF_SRC]
    mov rdx, [rbp - STF_SRCLEN]
    mov rcx, [rbp - STF_FNAME]
    mov r8, [rbp - STF_MODE]
    call comp_init
    test eax, eax
    jz .comp_err

    mov rdi, [rbp - STF_COMP]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call lex_run
    test eax, eax
    jz .comp_err

    cmp qword [rbp - STF_MODE], CMODE_EVAL
    je .parse_eval
    mov rdi, [rbp - STF_COMP]
    call par_module
    test rax, rax
    jz .comp_err
    cmp qword [rbp - STF_MODE], CMODE_SINGLE
    jne .parsed
    mov [rbp - STF_ROOT], rax
    mov rdi, [rbp - STF_COMP]
    mov esi, eax
    call ast_at
    mov rdi, [rbp - STF_COMP]
    mov rsi, rax
    call par_single_check
    test eax, eax
    jz .comp_err
    mov rax, [rbp - STF_ROOT]
    jmp .parsed
.parse_eval:
    mov rdi, [rbp - STF_COMP]
    call par_eval_root
    test rax, rax
    jz .comp_err
.parsed:
    mov [rbp - STF_ROOT], rax

    mov rdi, [rbp - STF_COMP]
    mov rsi, rax
    mov rdx, [rbp - STF_MODE]
    mov dword [rdi + Comp.post_parse], COMP_SYMTAB
    call sym_build
    test eax, eax
    jz .comp_err

    ; Build ste tree from root scope index eax
    mov rdi, [rbp - STF_COMP]
    mov esi, eax
    xor edx, edx
    call ste_build_tree
    ERR_NULL .free_fail
    mov [rbp - STF_RES], rax

    mov rdi, [rbp - STF_COMP]
    call comp_free
    mov rdi, [rbp - STF_COMP]
    call ap_free
    mov rdi, [rbp - STF_DECODED]
    test rdi, rdi
    jz .ret_chk_fn
    call obj_decref
.ret_chk_fn:
    mov rdi, [rbp - STF_FNAME_OWN]
    test rdi, rdi
    jz .ret_ok
    call obj_decref
.ret_ok:
    mov rax, [rbp - STF_RES]
    pop rbx
    leave
    ret

.comp_err:
    mov rdi, [rbp - STF_COMP]
    call comp_set_pending
.free_fail:
    mov rdi, [rbp - STF_COMP]
    call comp_free
    mov rdi, [rbp - STF_COMP]
    call ap_free
    jmp .fail

.bad_src:
    FAIL exc_TypeError_type, "symtable() argument 1 must be str", .fail
.src_nul:
    FAIL exc_ValueError_type, "source code string cannot contain null bytes", .fail
.bad_fname:
    FAIL exc_TypeError_type, "symtable() argument 2 must be str", .fail
.bad_mode_type:
    FAIL exc_TypeError_type, "symtable() argument 3 must be str", .fail
.bad_mode_val:
    FAIL exc_ValueError_type, "symtable() arg 3 must be 'exec' or 'eval' or 'single'", .fail
.fail:
    mov rdi, [rbp - STF_DECODED]
    test rdi, rdi
    jz .fail_chk_fn
    call obj_decref
.fail_chk_fn:
    mov rdi, [rbp - STF_FNAME_OWN]
    test rdi, rdi
    jz .fail_ret
    call obj_decref
.fail_ret:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC st_symtable_fn

;; ============================================================================
;; symtable_module_create() -> rax = PyModuleObject* or 0
;; ============================================================================
STMC_KEY   equ 8
STMC_VAL   equ 16
STMC_FRAME equ 16                       ; + 2 pushes = 32, 16-aligned
global symtable_module_create
DEF_FUNC symtable_module_create, STMC_FRAME
    push rbx
    push r12

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; symtable(source, filename, compile_type)
    lea rdi, [rel st_symtable_fn]
    lea rsi, [rel st_n_symtable]
    mov edx, 3
    mov ecx, 3
    call builtin_func_new_checked
    mov [rbp - STMC_VAL], rax
    lea rdi, [rel st_n_symtable]
    call str_from_cstr_heap
    mov [rbp - STMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - STMC_VAL]
    call dict_set_str
    mov rdi, [rbp - STMC_KEY]
    call obj_decref
    mov rdi, [rbp - STMC_VAL]
    call obj_decref

    ; Export all 24 integer constants
    lea rbx, [rel st_consts]
.const_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .consts_done
    call str_from_cstr_heap
    mov [rbp - STMC_KEY], rax
    mov rdi, [rbx + 8]
    call val_from_i64
    mov [rbp - STMC_VAL], rax
    mov rdi, r12
    mov rsi, [rbp - STMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - STMC_KEY]
    call obj_decref
    mov rax, [rbp - STMC_VAL]
    DECREF_V rax, rcx
    add rbx, 16
    jmp .const_loop
.consts_done:

    lea rdi, [rel st_n_module]
    call str_from_cstr_heap
    mov [rbp - STMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - STMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC symtable_module_create

section .rodata
st_n_module:   db "_symtable", 0
st_n_symtable: db "symtable", 0
st_ste_tname:  db "symtable entry", 0
st_repr_fmt:   db "<symtable entry %s(%ld), line %ld>", 0

st_c_USE:             db "USE", 0
st_c_DEF_GLOBAL:      db "DEF_GLOBAL", 0
st_c_DEF_LOCAL:       db "DEF_LOCAL", 0
st_c_DEF_PARAM:       db "DEF_PARAM", 0
st_c_DEF_NONLOCAL:    db "DEF_NONLOCAL", 0
st_c_DEF_FREE:        db "DEF_FREE", 0
st_c_DEF_FREE_CLASS:  db "DEF_FREE_CLASS", 0
st_c_DEF_IMPORT:      db "DEF_IMPORT", 0
st_c_DEF_ANNOT:       db "DEF_ANNOT", 0
st_c_DEF_BOUND:       db "DEF_BOUND", 0
st_c_SCOPE_OFF:       db "SCOPE_OFF", 0
st_c_SCOPE_MASK:      db "SCOPE_MASK", 0
st_c_LOCAL:           db "LOCAL", 0
st_c_GLOBAL_EXPLICIT: db "GLOBAL_EXPLICIT", 0
st_c_GLOBAL_IMPLICIT: db "GLOBAL_IMPLICIT", 0
st_c_FREE:            db "FREE", 0
st_c_CELL:            db "CELL", 0
st_c_TYPE_FUNCTION:   db "TYPE_FUNCTION", 0
st_c_TYPE_CLASS:      db "TYPE_CLASS", 0
st_c_TYPE_MODULE:     db "TYPE_MODULE", 0
st_c_TYPE_ANNOTATION: db "TYPE_ANNOTATION", 0
st_c_TYPE_TV_BOUND:   db "TYPE_TYPE_VAR_BOUND", 0
st_c_TYPE_TYPE_ALIAS: db "TYPE_TYPE_ALIAS", 0
st_c_TYPE_TYPE_PARAM: db "TYPE_TYPE_PARAM", 0

align 8
st_consts:
    dq st_c_USE,             CPY_USE
    dq st_c_DEF_GLOBAL,      CPY_DEF_GLOBAL
    dq st_c_DEF_LOCAL,       CPY_DEF_LOCAL
    dq st_c_DEF_PARAM,       CPY_DEF_PARAM
    dq st_c_DEF_NONLOCAL,    CPY_DEF_NONLOCAL
    dq st_c_DEF_FREE,        CPY_DEF_FREE
    dq st_c_DEF_FREE_CLASS,  CPY_DEF_FREE_CLASS
    dq st_c_DEF_IMPORT,      CPY_DEF_IMPORT
    dq st_c_DEF_ANNOT,       CPY_DEF_ANNOT
    dq st_c_DEF_BOUND,       CPY_DEF_BOUND
    dq st_c_SCOPE_OFF,       CPY_SCOPE_OFF
    dq st_c_SCOPE_MASK,      CPY_SCOPE_MASK
    dq st_c_LOCAL,           CPY_LOCAL
    dq st_c_GLOBAL_EXPLICIT, CPY_GLOBAL_EXPLICIT
    dq st_c_GLOBAL_IMPLICIT, CPY_GLOBAL_IMPLICIT
    dq st_c_FREE,            CPY_FREE
    dq st_c_CELL,            CPY_CELL
    dq st_c_TYPE_FUNCTION,   CPY_TYPE_FUNCTION
    dq st_c_TYPE_CLASS,      CPY_TYPE_CLASS
    dq st_c_TYPE_MODULE,     CPY_TYPE_MODULE
    dq st_c_TYPE_ANNOTATION, CPY_TYPE_ANNOTATION
    dq st_c_TYPE_TV_BOUND,   CPY_TYPE_TV_BOUND
    dq st_c_TYPE_TYPE_ALIAS, CPY_TYPE_TYPE_ALIAS
    dq st_c_TYPE_TYPE_PARAM, CPY_TYPE_TYPE_PARAM
    dq 0, 0

section .data
align 8
global ste_type
ste_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq st_ste_tname                     ; tp_name
    dq STE_SIZE                         ; tp_basicsize
    dq ste_dealloc                      ; tp_dealloc
    dq ste_repr                         ; tp_repr
    dq ste_repr                         ; tp_str
    dq ste_hash                         ; tp_hash
    dq 0                                ; tp_call
    dq ste_getattr                      ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC                ; tp_flags
    dq 0                                ; tp_bases
    dq ste_traverse                     ; tp_traverse
    dq ste_clear                        ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
