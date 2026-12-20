; symtab.asm - Scope analysis
;
; Two passes over the AST: pass 1 records bindings and uses per block; pass 2
; classifies each name as local, cell, free, or explicit/implicit global.
; Module and class blocks are not function-like, so names there use LOAD_NAME.
; Name maps are PyDictObjects.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern dict_get_str
extern dict_set_str
extern ast_at
extern ast_child
extern ast_obj_at
extern ast_rawname_at
extern sym_is_function_like
extern buf_free
extern buf_init
extern buf_reserve
extern comp_msg_start
extern comp_msg_cstr
extern comp_error_node
extern comp_intern_cstr

extern dict_new
extern obj_decref



; --- Named frame-layout constants ---
SN_PARENT equ 16
SN_KIND  equ 24
SN_NODE  equ 32
SN_FRAME equ 40          ; + 3 pushes = 64

section .text

;; ============================================================================
;; sym_at(Comp *c, uint32_t idx) -> Scope*
;; Valid until the next sym_new; recompute rather than cache.
;; ============================================================================
DEF_FUNC_BARE sym_at
    mov rax, rsi
    imul rax, rax, Scope_size
    add rax, [rdi + Comp.scopes + Buf.data]
    ret
END_FUNC sym_at

;; ============================================================================
;; sym_new(Comp *c, uint32_t parent, int kind, uint32_t node) -> scope index
;; ============================================================================
DEF_FUNC sym_new, SN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - SN_PARENT], rsi
    mov [rbp - SN_KIND], rdx
    mov [rbp - SN_NODE], rcx

    ; Index 0 is reserved so a zero parent reads as "no enclosing scope".
    cmp qword [rbx + Comp.scopes + Buf.len], 0
    jne .have_zero
    lea rdi, [rbx + Comp.scopes]
    mov esi, 1
    call buf_reserve
    mov rdi, rax
    xor esi, esi
    mov edx, Scope_size
    call sym_zero
.have_zero:

    lea rdi, [rbx + Comp.scopes]
    mov esi, 1
    call buf_reserve
    mov r12, rax
    mov rdi, r12
    xor esi, esi
    mov edx, Scope_size
    call sym_zero

    mov rax, [rbp - SN_PARENT]
    mov [r12 + Scope.parent], eax
    mov rax, [rbp - SN_KIND]
    mov [r12 + Scope.kind], eax
    mov rax, [rbp - SN_NODE]
    mov [r12 + Scope.node], eax

    ; The scope's own name, for __qualname__.  A function or a class keeps it
    ; in its node's `a` field, which is where cg_compile_body reads co_name
    ; from; every other kind of scope has no name to speak of and keeps the 0
    ; sym_zero left, which cg_set_qualname reads as "do not guess".
    mov qword [r12 + Scope.name], 0
    mov qword [r12 + Scope.qualname], 0
    mov rax, [rbp - SN_KIND]
    cmp eax, SCOPE_FUNCTION
    je .sn_named
    cmp eax, SCOPE_LAMBDA
    je .sn_lambda
    cmp eax, SCOPE_CLASS
    jne .sn_unnamed
.sn_named:
    mov rdi, rbx
    mov esi, [rbp - SN_NODE]
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    ; A borrowed reference, as everything in comp.objs is.  A class body whose
    ; `a` is not a name reads as 0 here and is simply left unnamed.
    V_TEST_PTR rax, rcx
    ja .sn_unnamed
    mov [r12 + Scope.name], rax
    jmp .sn_unnamed
.sn_lambda:
    ; A lambda has no name node, but it is "<lambda>" in every qualname
    ; nested inside it: CPython's `(lambda: lambda: 0)()` is
    ; "<lambda>.<locals>.<lambda>".  Left at 0, the chain was dropped whole.
    mov rdi, rbx
    lea rsi, [rel sym_lambda_name]
    call comp_intern_cstr
    mov [r12 + Scope.name], rax
.sn_unnamed:

    call dict_new
    mov [r12 + Scope.symbols], rax

    lea rdi, [r12 + Scope.varnames]
    mov esi, 8
    call buf_init
    lea rdi, [r12 + Scope.cellvars]
    mov esi, 8
    call buf_init
    lea rdi, [r12 + Scope.freevars]
    mov esi, 8
    call buf_init
    lea rdi, [r12 + Scope.localsplus]
    mov esi, 8
    call buf_init
    lea rdi, [r12 + Scope.var_index]
    mov esi, 4
    call buf_init
    lea rdi, [r12 + Scope.lp_index]
    mov esi, 4
    call buf_init
    lea rdi, [r12 + Scope.children]
    mov esi, 4
    call buf_init

    mov r13, [rbx + Comp.scopes + Buf.len]
    dec r13

    ; Link into the parent, and inherit the nested flag so CO_NESTED is right.
    mov rax, [rbp - SN_PARENT]
    test rax, rax
    jz .no_parent
    mov rdi, rbx
    mov rsi, rax
    call sym_at
    test dword [rax + Scope.flags], SCF_NESTED
    jnz .set_nested
    mov ecx, [rax + Scope.kind]
    cmp ecx, SCOPE_FUNCTION
    je .set_nested
    cmp ecx, SCOPE_LAMBDA
    je .set_nested
    cmp ecx, SCOPE_COMP
    jne .link_parent
.set_nested:
    or dword [r12 + Scope.flags], SCF_NESTED
.link_parent:
    lea rdi, [rax + Scope.children]
    mov rsi, r13
    call sym_push_u32
.no_parent:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_new

;; ============================================================================
;; sym_zero(rdi=p, esi=unused, rdx=n) -> nothing; local memset, to avoid
;; pulling the whole memory interface into this file for one call.
;; ============================================================================
DEF_FUNC_BARE_LOCAL sym_zero
    xor eax, eax
.loop:
    test rdx, rdx
    jz .done
    mov [rdi], al
    inc rdi
    dec rdx
    jmp .loop
.done:
    ret
END_FUNC sym_zero

;; sym_push_u32(rdi=Buf *b, esi=uint32_t v) -> rax=new len
DEF_FUNC_BARE_LOCAL sym_push_u32
    extern buf_push_u32
    jmp buf_push_u32
END_FUNC sym_push_u32

;; ============================================================================
;; sym_free_all(rdi=Comp *c) -> nothing; release every scope's maps & buffers.
;; ============================================================================
SFA_SCOPE equ 8                 ; the scope being released
DEF_FUNC sym_free_all, 8        ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, [rbx + Comp.scopes + Buf.len]
    mov r12d, 1                     ; index 0 is the reserved blank
.loop:
    cmp r12, r13
    jae .done
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov [rbp - SFA_SCOPE], rax
    mov rdi, [rax + Scope.symbols]
    test rdi, rdi
    jz .no_dict
    call obj_decref
.no_dict:
    mov rax, [rbp - SFA_SCOPE]
    mov qword [rax + Scope.symbols], 0
    lea rdi, [rax + Scope.varnames]
    call buf_free
    mov rax, [rbp - SFA_SCOPE]
    lea rdi, [rax + Scope.cellvars]
    call buf_free
    mov rax, [rbp - SFA_SCOPE]
    lea rdi, [rax + Scope.freevars]
    call buf_free
    mov rax, [rbp - SFA_SCOPE]
    lea rdi, [rax + Scope.localsplus]
    call buf_free
    mov rax, [rbp - SFA_SCOPE]
    lea rdi, [rax + Scope.var_index]
    call buf_free
    mov rax, [rbp - SFA_SCOPE]
    lea rdi, [rax + Scope.lp_index]
    call buf_free
    mov rax, [rbp - SFA_SCOPE]
    lea rdi, [rax + Scope.children]
    call buf_free
    inc r12
    jmp .loop
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_free_all

;; ============================================================================
;; sym_get(Comp *c, uint32_t scope, PyStrObject *name) -> eax = flags, 0 absent
;; ============================================================================
DEF_FUNC sym_get, 8
    push rbx
    mov rbx, rsi
    call sym_at
    mov rdi, [rax + Scope.symbols]
    mov rsi, rdx
    call dict_get_str
    test rax, rax
    jz .absent
    V_TO_I64 rax
    pop rbx
    leave
    ret
.absent:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sym_get

;; ============================================================================
;; sym_set(rdi=Comp *c, esi=scope, rdx=name, ecx=flags) -> nothing
;; ============================================================================
SS_FLAGS equ 8
SS_NAME  equ 16
SS_FRAME equ 16          ; + 2 pushes = 32
DEF_FUNC sym_set, SS_FRAME
    push rbx
    push r12
    mov [rbp - SS_FLAGS], rcx
    mov [rbp - SS_NAME], rdx
    call sym_at
    mov r12, [rax + Scope.symbols]
    mov rax, [rbp - SS_FLAGS]
    V_PACK_I64 rax, rcx
    mov rdi, r12
    mov rsi, [rbp - SS_NAME]
    mov rdx, rax
    call dict_set_str
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_set

;; ============================================================================
;; sym_add(rdi=Comp *c, esi=scope, rdx=name, ecx=add_flags) -> nothing
;; Fold new flags into whatever the name already carries in this block.
;; ============================================================================
SA2_ADD   equ 8
SA2_NAME  equ 16
SA2_SCOPE equ 24
SA2_COMP  equ 32
SA2_FRAME equ 40          ; + 1 push = 48
DEF_FUNC_LOCAL sym_add, SA2_FRAME
    push rbx
    mov [rbp - SA2_COMP], rdi
    mov [rbp - SA2_SCOPE], rsi
    mov [rbp - SA2_NAME], rdx
    mov [rbp - SA2_ADD], rcx
    mov rbx, rdi
    call sym_get
    or rax, [rbp - SA2_ADD]
    mov rdi, rbx
    mov rsi, [rbp - SA2_SCOPE]
    mov rdx, [rbp - SA2_NAME]
    mov rcx, rax
    call sym_set
    pop rbx
    leave
    ret
END_FUNC sym_add


;; ============================================================================
;; sym_visit(Comp *c, uint32_t scope, uint32_t node) -> rax = 1 ok, 0 error
;;
;; Pass one.  Walks the tree recording bindings and uses.  It is a single
;; generic walk rather than one visitor per node kind: almost every node just
;; needs its children visited, and the handful that bind something -- targets,
;; parameters, imports, def, lambda -- are picked out by kind here.
;; ============================================================================
SV_I     equ 32
SV_N     equ 40
SV_NPTR  equ 48
SV_KIND  equ 56
SV_NAME  equ 64          ; the walrus target, across the scope walk
SV_TASCOPE equ 72        ; a `type` statement's own block, before PEP 695's
                         ; type-parameter wrapper displaces it
SV_J     equ 80          ; inner loop index (e.g. duplicate kwarg check)
SV_TARGET equ 88         ; a walrus's target NAME node, which PEP 572's two
SV_MSG    equ 96         ; refusals blame, and the message one of them builds
SV_TMP   equ 104         ; a temporary held across a call
SV_FRAME equ 104         ; + 3 pushes = 128
DEF_FUNC sym_visit, SV_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r13, r13
    jz .ok

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov [rbp - SV_NPTR], rax
    movzx eax, byte [rax + AstNode.kind]
    mov [rbp - SV_KIND], rax

    cmp eax, AST_NAME
    je .name
    cmp eax, AST_ATTRIBUTE
    je .attribute
    cmp eax, AST_GLOBAL
    je .global_decl
    cmp eax, AST_NONLOCAL
    je .nonlocal_decl
    cmp eax, AST_FUNCTIONDEF
    je .funcdef
    cmp eax, AST_LAMBDA
    je .lambda
    cmp eax, AST_CLASSDEF
    je .classdef
    cmp eax, AST_LISTCOMP
    je .comprehension
    cmp eax, AST_SETCOMP
    je .comprehension
    cmp eax, AST_DICTCOMP
    je .comprehension
    cmp eax, AST_GENEXP
    je .comprehension
    cmp eax, AST_ALIAS
    je .alias
    cmp eax, AST_ARG
    je .arg
    cmp eax, AST_HANDLER
    je .handler
    cmp eax, AST_NAMEDEXPR
    je .namedexpr
    cmp eax, AST_PAT_CAPTURE
    je .pat_capture
    cmp eax, AST_PAT_AS
    je .pat_as
    cmp eax, AST_PAT_KEYWORD
    je .pat_keyword
    cmp eax, AST_PAT_MAPPING
    je .pat_mapping
    cmp eax, AST_PAT_VALUE
    je .children
    cmp eax, AST_COMPARE
    je .compare
    cmp eax, AST_YIELD
    je .mark_generator
    cmp eax, AST_YIELDFROM
    je .mark_generator
    cmp eax, AST_AWAIT
    je .mark_coroutine
    cmp eax, AST_TYPEALIAS
    je .typealias
    cmp eax, AST_ANNASSIGN
    je .annassign
    cmp eax, AST_FOR
    je .maybe_async
    cmp eax, AST_WITH
    je .maybe_async
    cmp eax, AST_CALL
    je .call_node
    jmp .children

;; A bare name: a use, or a binding, depending on the context the parser set.
.name:
    mov rax, [rbp - SV_NPTR]
    movzx ecx, byte [rax + AstNode.subkind]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    mov [rbp - SV_TMP], rcx
    call ast_obj_at
    mov rcx, [rbp - SV_TMP]
    mov rdx, rax
    mov r8d, DEF_USE
    cmp ecx, CTX_LOAD
    je .name_flags
    mov r8d, DEF_LOCAL
    cmp ecx, CTX_DEL
    jne .name_flags
    or r8d, DEF_UNBOUND
.name_flags:
    ; Assigning to or deleting __debug__ is always a SyntaxError.
    test r8d, DEF_LOCAL
    jz .name_in_target
    push rdx
    push r8
    mov rdi, rbx
    mov rsi, rdx
    mov edx, r13d
    xor ecx, ecx
    test r8d, DEF_UNBOUND
    setnz cl
    call sym_check_debug
    pop r8
    pop rdx
    test eax, eax
    jz .fail
.name_in_target:
    ; A name reached while visiting a comprehension clause's TARGET is an
    ; iteration variable, and PEP 572 forbids a walrus from rebinding one.  A
    ; name only read there, as a is in `for a[i] in y`, counts too.
    cmp dword [rbx + Comp.in_comp_iter], 0
    je .name_store_done
    or r8d, DEF_COMP_ITER
    ; PEP 572: a later `for` clause inside a comprehension cannot rebind a name
    ; already targeted by a walrus expression in an earlier clause/filter.
    push rdx
    push r8
    mov rdi, rbx
    mov rsi, r12
    call sym_get
    pop r8
    pop rdx
    test eax, DEF_COMP_WALRUS
    jnz .comp_inner_rebind
.name_store_done:
    mov [rbp - SV_NAME], rdx
    mov rdi, rbx
    mov rsi, r12
    mov rcx, r8
    call sym_add
    ; Reading `super` in a function counts as reading `__class__`, which is how
    ; the zero-argument form finds its class: the source never writes the name.
    cmp qword [rbp - SV_TMP], CTX_LOAD
    jne .ok
    mov rdi, [rbp - SV_NAME]
    cmp qword [rdi + PyStrObject.ob_size], 5
    jne .ok
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [rel sym_super_name]
    call str_data_cmp
    test eax, eax
    jnz .ok
    mov rdi, rbx
    mov rsi, r12
    call sym_is_function_like
    test eax, eax
    jz .ok
    mov rdi, rbx
    lea rsi, [rel sym_class_name]
    call comp_intern_cstr
    test rax, rax
    jz .fail
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_USE
    call sym_add
    jmp .ok
.comp_inner_rebind:
    ; Use the unmangled name if private-name mangling rewrote it.
    mov rax, [rbp - SV_NPTR]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    push rdx
    push rdx                            ; 16-byte aligned
    call ast_rawname_at
    pop rdx
    pop rdx
    test eax, eax
    jz .cir_have_name
    mov esi, eax
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
.cir_have_name:
    CSTRING rax, "comprehension inner loop cannot rebind assignment expression target '"
    CSTRING rcx, "'"
    jmp .decl_fmt_err

.attribute:
    ; Assigning to an attribute named __debug__ (`obj.__debug__ = 1` or
    ; `obj.__debug__: int`) is a SyntaxError; deleting it is allowed.
    mov rax, [rbp - SV_NPTR]
    cmp byte [rax + AstNode.subkind], CTX_STORE
    jne .children
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    test eax, eax
    jz .fail
    jmp .children

.call_node:
    ; Reject duplicate keyword arguments (`f(x=1, x=2)` and
    ; `class C(metaclass=M, metaclass=N):`) at compile time rather than parse
    ; time so `ast.parse()` still returns the AST while `compile()` rejects it.
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.nchild]
    cmp ecx, 2
    jb .children
    mov [rbp - SV_N], rcx
    mov qword [rbp - SV_I], 0
.call_kw_i:
    mov rax, [rbp - SV_I]
    cmp rax, [rbp - SV_N]
    jae .children
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SV_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - SV_TARGET], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_KEYWORD
    jne .call_kw_next_i
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov [rbp - SV_NAME], rax
    mov qword [rbp - SV_J], 0
.call_kw_j:
    mov rax, [rbp - SV_J]
    cmp rax, [rbp - SV_I]
    jae .call_kw_next_i
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SV_J]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_KEYWORD
    jne .call_kw_next_j
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rax
    mov rsi, [rbp - SV_NAME]
    extern sym_str_eq
    call sym_str_eq
    test eax, eax
    jnz .call_kw_dup
.call_kw_next_j:
    inc qword [rbp - SV_J]
    jmp .call_kw_j
.call_kw_next_i:
    inc qword [rbp - SV_I]
    jmp .call_kw_i
.call_kw_dup:
    call comp_msg_start
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rax
    CSTRING rsi, "keyword argument repeated: "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - SV_NAME]
    extern comp_msg_name
    call comp_msg_name
    pop rdx
    pop rax
    mov rdi, rbx
    mov esi, [rbp - SV_TARGET]
    call comp_error_node
    jmp .fail

.annassign:
    mov rax, [rbp - SV_NPTR]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_at
    cmp byte [rax + AstNode.kind], AST_NAME
    je .ann_is_name
    ; Non-name target (e.g. `obj.attr: T`, `obj[i]: T`): visit target only,
    ; then fall through to .ann_rest so PEP 563 future annotations are handled.
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
    jmp .ann_rest
.ann_is_name:
    mov rcx, [rbp - SV_NPTR]
    mov r8d, DEF_LOCAL | DEF_ANNOT
    cmp byte [rcx + AstNode.subkind], 0
    je .ann_add
    cmp dword [rcx + AstNode.c], 0
    je .ann_check_dbg_only
    mov r8d, DEF_LOCAL
    jmp .ann_add
.ann_check_dbg_only:
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    test eax, eax
    jz .fail
    jmp .ann_rest
.ann_add:
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    push rax
    push r8
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    pop r8
    pop rax
    test eax, eax
    jz .fail
    ; In a non-module scope, a simple annotation (`x: T`) conflicts with a
    ; prior `global x` or `nonlocal x` declaration.
    test r8d, DEF_ANNOT
    jz .ann_do_add
    cmp r12, 1
    je .ann_do_add
    push rax
    push r8
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call sym_get
    pop r8
    pop rdx
    test eax, DEF_GLOBAL
    jnz .ann_global_err
    test eax, DEF_NONLOCAL
    jnz .ann_nonlocal_err
    mov rax, rdx
.ann_do_add:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    mov ecx, r8d
    call sym_add
    jmp .ann_rest
.ann_global_err:
    CSTRING rax, "annotated name '"
    CSTRING rcx, "' can't be global"
    jmp .decl_fmt_err
.ann_nonlocal_err:
    CSTRING rax, "annotated name '"
    CSTRING rcx, "' can't be nonlocal"
    jmp .decl_fmt_err
.ann_rest:
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.b]
    cmp dword [rbx + Comp.future_anno], 0
    jne .ann_future_annot
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    jmp .ann_after_b
.ann_future_annot:
    mov rdi, rbx
    mov esi, edx
    call sym_visit_future_annot
.ann_after_b:
    test eax, eax
    jz .fail
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.c]
    test edx, edx
    jz .ok
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
    jmp .ok

;; `global x` / `nonlocal x`: a declaration about a name, not a binding of it.
.global_decl:
    mov r8d, DEF_GLOBAL
    jmp .decl_common
.nonlocal_decl:
    mov r8d, DEF_NONLOCAL
.decl_common:
    mov [rbp - SV_KIND], r8
    mov rax, [rbp - SV_NPTR]
    mov [rax + AstNode.flags], r12w     ; for an error found after the walk
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SV_N], rcx
    mov qword [rbp - SV_I], 0
.decl_loop:
    mov rax, [rbp - SV_I]
    cmp rax, [rbp - SV_N]
    jae .ok
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SV_I]
    mov rdi, rbx
    call ast_child
    mov rsi, rax
    mov rdi, rbx
    call ast_obj_at
    push rax
    push rax                            ; 16-byte aligned
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call sym_get
    pop rdx
    pop rdx
    test eax, DEF_PARAM
    jnz .param_decl_err
    test eax, DEF_ANNOT
    jnz .annot_decl_err
    test eax, DEF_LOCAL | DEF_IMPORT
    jnz .assigned_decl_err
    test eax, DEF_USE
    jnz .used_decl_err
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - SV_KIND]
    call sym_add
    pop rdx
    pop rdx
    ; A `global` declaration in a nested block also marks the name global in
    ; the module scope (CPython's st->st_global), so module-level assignments
    ; under exec(src, globals, locals) compile to STORE_GLOBAL.
    cmp qword [rbp - SV_KIND], DEF_GLOBAL
    jne .decl_next
    cmp r12, 1
    je .decl_next
    mov rdi, rbx
    mov esi, 1
    mov ecx, DEF_GLOBAL
    call sym_add
.decl_next:
    inc qword [rbp - SV_I]
    jmp .decl_loop
.param_decl_err:
    CSTRING rax, "name '"
    CSTRING rcx, "' is parameter and global"
    cmp qword [rbp - SV_KIND], DEF_GLOBAL
    je .decl_fmt_err
    CSTRING rcx, "' is parameter and nonlocal"
    jmp .decl_fmt_err
.annot_decl_err:
    CSTRING rax, "annotated name '"
    CSTRING rcx, "' can't be global"
    cmp qword [rbp - SV_KIND], DEF_GLOBAL
    je .decl_fmt_err
    CSTRING rcx, "' can't be nonlocal"
    jmp .decl_fmt_err
.assigned_decl_err:
    CSTRING rax, "name '"
    CSTRING rcx, "' is assigned to before global declaration"
    cmp qword [rbp - SV_KIND], DEF_GLOBAL
    je .decl_fmt_err
    CSTRING rcx, "' is assigned to before nonlocal declaration"
    jmp .decl_fmt_err
.used_decl_err:
    CSTRING rax, "name '"
    CSTRING rcx, "' is used prior to global declaration"
    cmp qword [rbp - SV_KIND], DEF_GLOBAL
    je .decl_fmt_err
    CSTRING rcx, "' is used prior to nonlocal declaration"
.decl_fmt_err:
    ; rax = prefix, rdx = PyStrObject *name, rcx = suffix, r13 = node.
    push rcx                            ; [rsp + 24]
    push rdx                            ; [rsp + 16]
    push rax                            ; [rsp + 8]
    push rax                            ; [rsp + 0] alignment
    call comp_msg_start
    mov [rsp], rax
    mov rdi, rax
    mov rsi, [rsp + 8]
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rsp + 16]
    call comp_msg_name
    mov rdi, rax
    mov rsi, [rsp + 24]
    call comp_msg_cstr
    pop rdx                             ; formatted message
    add rsp, 24
    jmp .out_of_scope

;; `import a` and `from m import a as b` bind a name in this block.
.alias:
    ; The name the import BINDS, which the parser worked out: the asname, or
    ; the mangled leading component of the dotted name.  Binding .a instead
    ; recorded a local literally called "a.b" for `import a.b`, where CPython
    ; binds `a` -- so the symbol table and the store disagreed about the name.
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.c]
    test ecx, ecx
    jnz .alias_name
    ; `from m import *` is only allowed at module level.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    je .ok
    CSTRING rdx, "import * only allowed at module level"
    jmp .out_of_scope
.alias_name:
    mov esi, ecx
    mov rdi, rbx
    call ast_obj_at
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    pop rdx
    pop rdx
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_IMPORT
    call sym_add
    jmp .ok

;; A parameter binds in the function's own scope; its default is evaluated in
;; the enclosing one, and was already visited there.
.arg:
    mov rax, [rbp - SV_NPTR]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    pop rdx
    pop rdx
    test eax, eax
    jz .fail
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, r12
    call sym_get
    pop rdx
    pop rdx
    test eax, DEF_PARAM
    jnz .dup_param_err
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_PARAM
    call sym_add
    jmp .ok
.dup_param_err:
    ; Named as it was written, not as the class mangles it.
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_rawname_at
    test eax, eax
    jz .dup_param_named
    mov rdi, rbx
    mov esi, eax
    call ast_obj_at
    mov [rsp], rax
.dup_param_named:
    pop rdx
    pop rcx
    CSTRING rax, "duplicate argument '"
    CSTRING rcx, "' in function definition"
    jmp .decl_fmt_err

;; `except E as e:` binds e in this block, exactly as an assignment would --
;; and it is a local in a function, not a global.  Nothing else visits the
;; name, because it hangs off .b rather than the child list.
.handler:
    call .visit_a
    jz .fail
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jz .handler_body
    mov esi, ecx
    mov rdi, rbx
    call ast_obj_at
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    pop rdx
    pop rdx
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_LOCAL | DEF_UNBOUND
    call sym_add
.handler_body:
    call .visit_list
    jz .fail
    jmp .ok

;; A pattern's names are bindings, not uses: `case x` stores into x.  They live
;; in .a or .b as OBJECT indices, so the generic walk must not follow them --
;; the two index spaces collide, and following one lands on an unrelated node.
;; PEP 572: a walrus inside a comprehension binds in the scope the
;; comprehension appears in, not in the comprehension itself.  Ours are
;; compiled as nested functions, so the target has to become a cell of the
;; enclosing function -- or a global at module level -- and be declared in
;; every comprehension scope in between.  Without that, `[y := i for i in r]`
;; left y visible only inside the comprehension.
.ne_in_class:
    ; CPython blames the TARGET NAME, not the whole `q := 1`.
    mov rdi, rbx
    mov esi, r13d
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    CSTRING rdx, "assignment expression within a comprehension cannot be used in a class body"
    call comp_error_node
    jmp .fail

.namedexpr:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_COMP
    je .ne_place_ok
    mov ecx, [rax + Scope.flags]
    test ecx, SCF_ANNOTATION
    jz .ne_place_ok
    CSTRING rdx, "named expression cannot be used within the definition of a generic"
    test ecx, SCF_ANN_BOUND
    jz .ne_ann_not_bound
    CSTRING rdx, "named expression cannot be used within a TypeVar bound"
    jmp .ne_ann_err
.ne_ann_not_bound:
    test ecx, SCF_ANN_ALIAS
    jz .ne_ann_err
    CSTRING rdx, "named expression cannot be used within a type alias"
.ne_ann_err:
    mov rdi, rbx
    mov esi, r13d
    call comp_error_node
    jmp .fail
.ne_place_ok:

    ; PEP 572 forbids a walrus in two places inside a comprehension (the
    ; iterable expression and rebinding a target).  The iterable rule is checked
    ; first because `[i for i in a for i2 in (i := b)]` breaks both and CPython
    ; reports that one.
    cmp dword [rbx + Comp.in_comp_iterable], 0
    je .ne_not_in_iterable
    mov rdi, rbx
    mov esi, r13d
    CSTRING rdx, "assignment expression cannot be used in a comprehension iterable expression"
    call comp_error_node
    jmp .fail
.ne_not_in_iterable:

    ; The target's NAME node -- what CPython blames for the rebind rule -- and
    ; the name itself, which the scope walk below wants anyway.
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.a]
    mov [rbp - SV_TARGET], rcx
    mov rdi, rbx
    mov esi, ecx
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov [rbp - SV_NAME], rax
    mov rdi, rbx
    mov rsi, rax
    mov edx, [rbp - SV_TARGET]
    xor ecx, ecx
    call sym_check_debug
    test eax, eax
    jz .fail

    ; A walrus may not rebind an ITERATION VARIABLE of a comprehension it is
    ; written in, nor of one it escapes on the way out.
    mov [rbp - SV_N], r12
.ne_iter_climb:
    mov rdi, rbx
    mov rsi, [rbp - SV_N]
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_COMP
    jne .ne_iter_check_ann
    mov ecx, [rax + Scope.parent]
    mov [rbp - SV_I], rcx               ; the parent, across sym_get
    mov rdi, rbx
    mov rsi, [rbp - SV_N]
    mov rdx, [rbp - SV_NAME]
    call sym_get
    test eax, DEF_COMP_ITER
    jz .ne_iter_next
    test eax, DEF_LOCAL
    jnz .ne_rebind                      ; not merely read in the target
.ne_iter_next:
    mov rcx, [rbp - SV_I]
    test ecx, ecx
    jz .ne_iter_done
    mov [rbp - SV_N], rcx
    jmp .ne_iter_climb
.ne_iter_check_ann:
    ; Only one that left a comprehension gets here with the flag up.
    mov ecx, [rax + Scope.flags]
    test ecx, SCF_ANNOTATION
    jz .ne_iter_done
    CSTRING rdx, "assignment expression within a comprehension cannot be used within the definition of a generic"
    test ecx, SCF_ANN_BOUND
    jz .ne_cann_not_bound
    CSTRING rdx, "assignment expression within a comprehension cannot be used in a TypeVar bound"
    jmp .ne_cann_err
.ne_cann_not_bound:
    test ecx, SCF_ANN_ALIAS
    jz .ne_cann_err
    CSTRING rdx, "assignment expression within a comprehension cannot be used in a type alias"
.ne_cann_err:
    mov rdi, rbx
    mov esi, [rbp - SV_TARGET]
    call comp_error_node
    jmp .fail
.ne_rebind:
    ; Report the unmangled source name when private-name mangling rewrote it.
    mov rdi, rbx
    mov rsi, [rbp - SV_TARGET]
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_rawname_at
    mov rdx, [rbp - SV_NAME]
    test eax, eax
    jz .ne_rebind_name
    mov esi, eax
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
.ne_rebind_name:
    push rdx
    push rdx                            ; 16-byte aligned
    call comp_msg_start
    mov [rbp - SV_MSG], rax
    mov rdi, rax
    CSTRING rsi, "assignment expression cannot rebind comprehension iteration variable '"
    call comp_msg_cstr
    pop rsi
    pop rsi
    mov rdi, rax
    call comp_msg_name
    mov rdi, rax
    CSTRING rsi, "'"
    call comp_msg_cstr
    mov rdi, rbx
    mov esi, [rbp - SV_TARGET]
    mov rdx, [rbp - SV_MSG]
    call comp_error_node
    jmp .fail
.ne_iter_done:

    ; Find the nearest enclosing scope that is not a comprehension.
    mov [rbp - SV_N], r12               ; the scope the target belongs to
.ne_climb:
    mov rdi, rbx
    mov rsi, [rbp - SV_N]
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_COMP
    jne .ne_found
    mov ecx, [rax + Scope.parent]
    test ecx, ecx
    jz .ne_found
    mov [rbp - SV_N], rcx
    jmp .ne_climb
.ne_found:
    ; A class body is not somewhere a comprehension can bind into: the
    ; comprehension has a scope of its own and a class body's namespace is not
    ; a scope its children can see, so CPython refuses the combination
    ; outright rather than binding somewhere surprising.  Only when the climb
    ; actually left a comprehension -- a bare walrus in a class body is fine.
    mov rcx, [rbp - SV_N]
    cmp rcx, r12
    je .ne_not_in_class
    mov rdi, rbx
    mov rsi, rcx
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    je .ne_in_class
.ne_not_in_class:
    ; Outside a comprehension the value comes before the name; inside one, the
    ; name is declared first, as symtable_handle_namedexpr has it.
    mov rcx, [rbp - SV_N]
    cmp rcx, r12
    jne .ne_bind
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.b]
    call .visit_field
    test eax, eax
    jz .fail
.ne_bind:

    ; Whether the target is nonlocal or global depends on what the enclosing
    ; scope has already SAID about it, not only on what kind of scope it is.
    mov rdi, rbx
    mov rsi, [rbp - SV_N]
    call sym_at
    xor r13d, r13d
    cmp dword [rax + Scope.kind], SCOPE_FUNCTION
    je .ne_func_enclosing
    cmp dword [rax + Scope.kind], SCOPE_LAMBDA
    jne .ne_is_global                   ; module or class: a global
.ne_func_enclosing:
    ; ...and a function that declared the name `global` makes the target one
    ; too.  Taking the scope's kind as the whole answer declared it NONLOCAL,
    ; and sym_classify then walked out looking for a binding it had itself
    ; just been told not to look for: `[G := 5 for _ in r]` under a
    ; `global G` was "no binding for nonlocal 'G' found".
    mov rdi, rbx
    mov rsi, [rbp - SV_N]
    mov rdx, [rbp - SV_NAME]
    call sym_get
    test eax, DEF_GLOBAL
    jz .ne_have_kind
.ne_is_global:
    mov r13d, 1
.ne_have_kind:
    mov [rbp - SV_I], r13

    ; Bind it where it belongs.
    mov rdi, rbx
    mov rsi, [rbp - SV_N]
    mov rdx, [rbp - SV_NAME]
    mov ecx, DEF_LOCAL
    call sym_add

    ; ...and declare it in the comprehension, unless that is also where it
    ; belongs.  One further out that does not bind the name itself finds it as
    ; any nested scope does; one that does is the scope the name then means.
    cmp r12, [rbp - SV_N]
    je .ok
    cmp dword [rbx + Comp.in_comp_iter], 0
    jne .ne_in_target
    mov ecx, DEF_NONLOCAL | DEF_COMP_WALRUS
    cmp qword [rbp - SV_I], 0
    je .ne_decl_kind
    mov ecx, DEF_GLOBAL | DEF_COMP_WALRUS
.ne_decl_kind:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SV_NAME]
    call sym_add
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.b]
    call .visit_field
    test eax, eax
    jz .fail
    ; Bound here only once the value has been seen, so that a comprehension in
    ; the value may name the same target.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SV_NAME]
    mov ecx, DEF_LOCAL
    call sym_add
    jmp .ok
.ne_in_target:
    ; In the `for` target itself, as in `for a[b := c] in y`: the name is one of
    ; the target's, and so clashes with itself.
    mov rdi, rbx
    mov rsi, [rbp - SV_TARGET]
    call ast_at
    mov [rbp - SV_NPTR], rax
    mov r13, [rbp - SV_TARGET]
    mov rdx, [rbp - SV_NAME]
    jmp .comp_inner_rebind

.pat_capture:
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.a]
    test ecx, ecx
    jz .ok                              ; the `_` wildcard binds nothing
    jmp .bind_pat_name
.pat_as:
    ; .a is the inner pattern (a node), .b the bound name (an object).
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.a]
    test edx, edx
    jz .as_name
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
.as_name:
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.b]
    jmp .bind_pat_name
.pat_keyword:
    ; .a is the keyword's name (an object); .b is the sub-pattern.
    mov rax, [rbp - SV_NPTR]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, rax
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.b]
    xor ecx, ecx
    call sym_check_debug
    test eax, eax
    jz .fail
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    jmp .ret
.pat_mapping:
    ; .b is the **rest name, an object; the child list is visited as usual.
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jz .children
    mov [rbp - SV_TMP], rcx
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SV_N], rcx
    mov esi, [rbp - SV_TMP]
    mov rdi, rbx
    call ast_obj_at
    mov [rbp - SV_TMP], rax
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    test eax, eax
    jz .fail
    mov rdx, [rbp - SV_TMP]
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_LOCAL
    call sym_add
    jmp .children
.bind_pat_name:
    mov esi, ecx
    mov rdi, rbx
    call ast_obj_at
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    pop rdx
    pop rdx
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_LOCAL
    call sym_add
    jmp .ok

;; `def f(...)`: f binds here; the body gets its own scope.
.funcdef:
    mov rax, [rbp - SV_NPTR]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    pop rdx
    pop rdx
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_LOCAL
    call sym_add

    ; Defaults are ALWAYS evaluated in the enclosing scope (outside any
    ; PEP 695 type-parameter scope), while annotations belong inside the
    ; type-parameter scope when present.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    xor ecx, ecx                        ; defaults only, in enclosing scope
    call sym_visit_defaults
    test eax, eax
    jz .fail
    call .visit_decorators
    jz .fail

    ; PEP 695: `def f[T](...)` puts the def and its annotations inside a
    ; wrapper scope that binds T.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call sym_enter_typeparams
    test eax, eax
    jz .fail
    mov r12, rax                        ; the wrapper, or the scope we had

    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov ecx, 2                          ; annotations only, in wrapper/enclosing scope
    call sym_visit_defaults
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov ecx, SCOPE_FUNCTION
    call sym_enter_function
    jmp .ret

.typealias:
    mov [rbp - SV_TASCOPE], r12         ; before any wrapper displaces it
    ; `type X = V`.  The NAME binds in this scope; the VALUE does not belong
    ; to it at all -- PEP 695 evaluates it lazily, inside a function of its
    ; own, which is what lets an alias name another defined further down and
    ; lets `type Tree = int | list[Tree]` refer to itself.  So the value gets
    ; a scope, and this one only learns the name.
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.a]          ; the target, an AST_NAME
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
    ; `type Y[T] = ...` binds T in a scope of its own, between this one and
    ; the value's -- which is what lets the value name it.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call sym_enter_typeparams
    test eax, eax
    jz .fail
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - SV_TASCOPE]         ; the scope the statement was in
    call sym_enter_typealias
    jmp .ret

.comprehension:
    ; PEP 695: comprehensions are disallowed in an annotation scope within a class.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    test dword [rax + Scope.flags], SCF_SEES_CLASS
    jz .comp_allowed
    CSTRING rdx, "Cannot use comprehension in annotation scope within class scope"
    jmp .out_of_scope
.comp_allowed:
    ; A comprehension compiles to a nested function taking the outermost
    ; iterable as its one argument, so the iterable itself is evaluated in the
    ; ENCLOSING scope while everything else belongs to the new one.  That is
    ; also what keeps the loop variable from leaking, without any special rule.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    xor edx, edx
    mov rdi, rbx
    call ast_child                      ; the first clause
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov edx, [rax + AstNode.b]          ; its iterable
    mov rdi, rbx
    mov rsi, r12
    inc dword [rbx + Comp.in_comp_iterable]
    call sym_visit
    dec dword [rbx + Comp.in_comp_iterable]
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call sym_enter_comp
    jmp .ret

.classdef:
    ; The class name binds in the enclosing block; the body gets a scope of its
    ; own, which is NOT function-like -- so nothing in it is a fast local, and
    ; its names are invisible to the methods defined inside it.
    mov rax, [rbp - SV_NPTR]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rax
    mov edx, r13d
    xor ecx, ecx
    call sym_check_debug
    pop rdx
    pop rdx
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_LOCAL
    call sym_add
    call .visit_decorators
    jz .fail

    ; `class C[T](Base[T])` binds T in a scope of its own, and the bases are
    ; evaluated inside it -- which is the only way one may name a parameter.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call sym_enter_typeparams
    test eax, eax
    jz .fail
    mov r12, rax

    ; The bases and keywords are evaluated in the enclosing scope.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    test edx, edx
    jz .class_body
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
.class_body:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov ecx, SCOPE_CLASS
    call sym_enter_function
    jmp .ret

.lambda:
    ; PEP 695: lambdas are disallowed in an annotation scope within a class.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    test dword [rax + Scope.flags], SCF_SEES_CLASS
    jz .lambda_allowed
    CSTRING rdx, "Cannot use lambda in annotation scope within class scope"
    jmp .out_of_scope
.lambda_allowed:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    xor ecx, ecx                        ; a lambda annotates nothing
    call sym_visit_defaults
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov ecx, SCOPE_LAMBDA
    call sym_enter_function
    jmp .ret

.mark_generator:
    ; Any yield anywhere in a function makes the whole function a generator --
    ; the flag belongs to the scope, not to the statement.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov ecx, [rax + Scope.flags]
    test ecx, SCF_ANNOTATION
    jz .mg_not_ann
    CSTRING rdx, "yield expression cannot be used within the definition of a generic"
    test ecx, SCF_ANN_BOUND
    jz .mg_ann_not_bound
    CSTRING rdx, "yield expression cannot be used within a TypeVar bound"
    jmp .out_of_scope
.mg_ann_not_bound:
    test ecx, SCF_ANN_ALIAS
    jz .out_of_scope
    CSTRING rdx, "yield expression cannot be used within a type alias"
    jmp .out_of_scope
.mg_not_ann:
    cmp dword [rax + Scope.kind], SCOPE_FUNCTION
    je .mg_ok
    cmp dword [rax + Scope.kind], SCOPE_LAMBDA
    je .mg_ok
    cmp dword [rax + Scope.kind], SCOPE_COMP
    jne .children                       ; outside a function: codegen says so
.mg_in_comp:
    ; Python 3.8+: `yield` and `yield from` are SyntaxErrors inside any
    ; comprehension or generator expression -- once what they yield is known to
    ; be good.
    call .visit_a
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov esi, [rax + Scope.node]
    mov rdi, rbx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    CSTRING rdx, "'yield' inside list comprehension"
    cmp ecx, AST_LISTCOMP
    je .out_of_scope
    CSTRING rdx, "'yield' inside set comprehension"
    cmp ecx, AST_SETCOMP
    je .out_of_scope
    CSTRING rdx, "'yield' inside dict comprehension"
    cmp ecx, AST_DICTCOMP
    je .out_of_scope
    CSTRING rdx, "'yield' inside generator expression"
    jmp .out_of_scope
.mg_ok:
    or dword [rax + Scope.flags], SCF_GENERATOR
    jmp .children

.out_of_scope:
    ; rdx = the message, r13 = the node it is about.
    mov rdi, rbx
    mov esi, r13d
    call comp_error_node
    jmp .fail

;; `await` makes the enclosing block a coroutine, exactly as `yield` makes it a
;; generator.  A block that has both is an async generator; the two flags are
;; independent here and only combine in the code generator.
;;
;; Whether it may is for codegen to say, which meets it in the order the source
;; has things.
.mark_coroutine:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov edx, [rax + Scope.flags]
    test edx, SCF_ANNOTATION
    jz .mc_not_ann
    mov rcx, [rbp - SV_NPTR]
    cmp byte [rcx + AstNode.kind], AST_AWAIT
    jne .mc_not_ann
    mov ecx, edx
    CSTRING rdx, "await expression cannot be used within the definition of a generic"
    test ecx, SCF_ANN_BOUND
    jz .mc_ann_not_bound
    CSTRING rdx, "await expression cannot be used within a TypeVar bound"
    jmp .out_of_scope
.mc_ann_not_bound:
    test ecx, SCF_ANN_ALIAS
    jz .out_of_scope
    CSTRING rdx, "await expression cannot be used within a type alias"
    jmp .out_of_scope
.mc_not_ann:
    mov ecx, [rax + Scope.kind]
    cmp ecx, SCOPE_CLASS
    je .children
    cmp ecx, SCOPE_MODULE
    jne .mc_ok
    cmp dword [rbx + Comp.allow_top_level_await], 0
    je .children
.mc_ok:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    or dword [rax + Scope.flags], SCF_COROUTINE
    jmp .children

;; `async for` and `async with` carry the same implication as `await`; a plain
;; one does not, so the bit has to be read before deciding.
.maybe_async:
    mov rax, [rbp - SV_NPTR]
    cmp byte [rax + AstNode.subkind], 0
    jne .mark_coroutine
    jmp .children

;; A comparison chain interleaves operator CODES with operand nodes in its
;; child list, so only the odd slots are nodes.  Walking the whole list treats
;; a code like CMPOP_NE as a node index and recurses into whatever happens to
;; live there.
.compare:
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.a]          ; the left operand
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]     ; pairs, not entries
    shl rcx, 1
    mov [rbp - SV_N], rcx
    mov qword [rbp - SV_I], 1           ; the first operand, skipping its op
.cmp_loop:
    mov rax, [rbp - SV_I]
    cmp rax, [rbp - SV_N]
    jae .ok
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SV_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
    add qword [rbp - SV_I], 2
    jmp .cmp_loop

;; Everything else: visit whatever it points at, in the order CPython's symtable
;; does.  The order is that of the symbol table's own entries, and it decides
;; which of two errors is the one reported.
.children:
    mov rax, [rbp - SV_KIND]
    cmp eax, AST_CONST
    je .ok
    cmp eax, AST_ALIAS
    je .ok
    cmp eax, AST_IF
    je .a_c_b
    cmp eax, AST_WHILE
    je .a_c_b
    cmp eax, AST_CALL
    je .a_list_b
    cmp eax, AST_TRY
    je .try_order
    cmp eax, AST_DICT
    je .dict_order
    cmp eax, AST_ASSIGN
    je .list_a_b_c
    cmp eax, AST_WITH
    je .list_a_b_c
    cmp eax, AST_DECORATED
    je .decorated

    call .visit_a
    jz .fail
    ; Three pattern kinds keep something that is not a node index in .b: a
    ; sequence pattern's star position, a class pattern's positional count,
    ; and a mapping pattern's object index for **rest.  Walking one as a node
    ; visits whatever sits at that index in the *node* arena -- the two index
    ; spaces overlap freely -- and adds bindings from it.
    mov rax, [rbp - SV_KIND]
    cmp eax, AST_PAT_SEQUENCE
    je .skip_b
    cmp eax, AST_PAT_MAPPING
    je .skip_b
    cmp eax, AST_PAT_CLASS
    je .skip_b
    call .visit_b
    jz .fail
.skip_b:
    call .visit_c
    jz .fail
    ; AST_FOR keeps its `else` block in clist, with nchild left at 0.
    cmp qword [rbp - SV_KIND], AST_FOR
    jne .list_last
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.clist]
    call .visit_field
    test eax, eax
    jz .fail
    jmp .ok
.list_last:
    call .visit_list
    jz .fail
    jmp .ok

.a_c_b:                                 ; the test, the body, the else
    call .visit_a
    jz .fail
    call .visit_c
    jz .fail
    call .visit_b
    jz .fail
    jmp .ok
.a_list_b:                              ; the callee, its arguments, the keywords
    call .visit_a
    jz .fail
    call .visit_list
    jz .fail
    call .visit_b
    jz .fail
    jmp .ok
.decorated:                             ; the def visits them when it has bound
    mov [rbx + Comp.sym_decorated], r13d
    call .visit_a
    jz .fail
    jmp .ok
.list_a_b_c:
    call .visit_list
    jz .fail
    call .visit_a
    jz .fail
    call .visit_b
    jz .fail
    call .visit_c
    jz .fail
    jmp .ok
.try_order:                             ; the else before the handlers
    call .visit_list
    jz .fail
    call .visit_b
    jz .fail
    call .visit_a
    jz .fail
    call .visit_c
    jz .fail
    jmp .ok
.dict_order:                            ; all the keys, then all the values
    mov qword [rbp - SV_N], 0
.dict_pass:
    mov qword [rbp - SV_I], 0
.dict_pair:
    mov rsi, [rbp - SV_NPTR]
    mov rdx, [rbp - SV_I]
    mov ecx, [rsi + AstNode.nchild]
    cmp rdx, rcx
    jae .dict_pass_done
    inc rdx
    mov rdi, rbx
    call ast_child
    test eax, eax
    jnz .dict_keyed
    ; `**x` is (x, none): it has no key, and x is the value.
    cmp qword [rbp - SV_N], 0
    je .dict_next
    mov rdx, [rbp - SV_I]
    jmp .dict_visit
.dict_keyed:
    mov rdx, [rbp - SV_I]
    add rdx, [rbp - SV_N]
.dict_visit:
    mov rsi, [rbp - SV_NPTR]
    mov rdi, rbx
    call ast_child
    mov edx, eax
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
.dict_next:
    add qword [rbp - SV_I], 2
    jmp .dict_pair
.dict_pass_done:
    inc qword [rbp - SV_N]
    cmp qword [rbp - SV_N], 2
    jb .dict_pass

.ok:
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
    jmp .ret

; Local: the decorators of the def or class being visited.  ZF is up when one
; failed.
.visit_decorators:
    sub rsp, 8
    mov esi, [rbx + Comp.sym_decorated]
    mov dword [rbx + Comp.sym_decorated], 0
    test esi, esi
    jz .vd_none
    mov rdi, rbx
    call ast_at
    mov [rbp - SV_NPTR], rax
    call .visit_list
    jz .vd_ret
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov [rbp - SV_NPTR], rax
.vd_none:
    or eax, 1                           ; ZF down
.vd_ret:
    lea rsp, [rsp + 8]
    ret

; Local: visit a field, or the child list.  ZF is up when it failed.
.visit_a:
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.a]
    jmp .visit_flagged
.visit_b:
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.b]
    jmp .visit_flagged
.visit_c:
    mov rax, [rbp - SV_NPTR]
    mov edx, [rax + AstNode.c]
.visit_flagged:
    sub rsp, 8
    call .visit_field
    add rsp, 8
    test eax, eax
    ret
.visit_list:
    mov qword [rbp - SV_I], 0
    sub rsp, 8
.vl_loop:
    mov rax, [rbp - SV_NPTR]
    mov ecx, [rax + AstNode.nchild]
    cmp [rbp - SV_I], rcx
    jae .vl_done
    mov rsi, rax
    mov rdx, [rbp - SV_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    inc qword [rbp - SV_I]
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jnz .vl_loop
    add rsp, 8
    test eax, eax
    ret
.vl_done:
    add rsp, 8
    or eax, 1                           ; ZF down
    ret

; Local: visit one node-valued field, if it is a node at all.
.visit_field:
    sub rsp, 8
    test edx, edx
    jz .field_none
    ; Kinds whose a/b/c are object indices, not node indices.
    mov rax, [rbp - SV_KIND]
    cmp eax, AST_CONST
    je .field_none
    cmp eax, AST_NAME
    je .field_none
    cmp eax, AST_ATTRIBUTE
    je .field_attr
    cmp eax, AST_KEYWORD
    je .field_kw
    cmp eax, AST_IMPORTFROM
    je .field_none
    cmp eax, AST_CLASSDEF
    je .field_none
    cmp eax, AST_HANDLER
    je .field_handler
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    add rsp, 8
    ret
.field_handler:
    ; a is the exception type (a node); b is the bound name (an object).
    ; Walking b as a node is not a no-op: object indices and node indices come
    ; from different arenas and collide freely, so `except E as e` would visit
    ; whatever node happens to sit at e's object index -- and if that node is a
    ; function or a lambda, it gets a SECOND scope, overwriting the scope index
    ; stamped on it by the first.  The real owner then reads someone else's
    ; scope, and its closure comes out empty.
    mov rax, [rbp - SV_NPTR]
    cmp edx, [rax + AstNode.a]
    jne .field_none
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    add rsp, 8
    ret
.field_attr:
    ; a is the value (a node); b is the attribute name (an object).
    mov rax, [rbp - SV_NPTR]
    cmp edx, [rax + AstNode.a]
    jne .field_none
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    add rsp, 8
    ret
.field_kw:
    ; a is the keyword name (an object); b is the value (a node).
    mov rax, [rbp - SV_NPTR]
    cmp edx, [rax + AstNode.b]
    jne .field_none
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    add rsp, 8
    ret
.field_none:
    mov eax, 1
    add rsp, 8
    ret

.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_visit

;; ============================================================================
;; sym_visit_defaults(Comp *c, uint32_t scope, uint32_t fn, int annotated)
;;   -> 1 ok, 0 error
;;
;; Default values and annotations are evaluated in the ENCLOSING scope, at the
;; point the function is defined -- which is why `def f(x=n)` captures n's value
;; then rather than at call time.  Only the defaults were visited, so a name
;; used ONLY in an annotation was never classified: `def inner(x: T)` nested
;; two deep read T as a global rather than as the enclosing function's local,
;; and reported it undefined.
;;
;; `annotated` is 0 for a lambda, which cannot annotate anything and keeps its
;; body in the `.c` a def uses for the return annotation.
;; ============================================================================
SD_I     equ 32
SD_N     equ 40
SD_ARGS  equ 48
SD_ANN   equ 56
SD_TMP   equ 64          ; a temporary held across a call
SD_FRAME equ 72          ; + 3 pushes = 96
DEF_FUNC_LOCAL sym_visit_defaults, SD_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - SD_ANN], rcx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.b]          ; the AST_ARGUMENTS node
    mov [rbp - SD_ARGS], rcx
    test ecx, ecx
    jz .stars
    mov rdi, rbx
    mov rsi, rcx
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SD_N], rcx
    mov qword [rbp - SD_I], 0
.loop:
    mov rax, [rbp - SD_I]
    cmp rax, [rbp - SD_N]
    jae .stars
    mov rdi, rbx
    mov rsi, [rbp - SD_ARGS]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SD_I]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp qword [rbp - SD_ANN], 2
    je .child_ann
    mov edx, [rax + AstNode.c]          ; the default expression
    test edx, edx
    jz .child_ann
    mov [rbp - SD_TMP], rax
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    mov rcx, [rbp - SD_TMP]
    test eax, eax
    jz .fail
.child_ann:
    ; and its annotation, which is evaluated in the same place
    cmp qword [rbp - SD_ANN], 0
    je .next
    mov rdi, rbx
    mov rsi, [rbp - SD_ARGS]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SD_I]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov edx, [rax + AstNode.b]
    test edx, edx
    jz .next
    cmp dword [rbx + Comp.future_anno], 0
    jne .sd_param_future
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    jmp .sd_param_after
.sd_param_future:
    mov rdi, rbx
    mov esi, edx
    call sym_visit_future_annot
.sd_param_after:
    test eax, eax
    jz .fail
.next:
    inc qword [rbp - SD_I]
    jmp .loop

.stars:
    ; *args and **kwargs hang off the arguments node rather than the child
    ; list, and their annotations are evaluated here too; so is the return
    ; annotation, which is the def's own `.c`.
    cmp qword [rbp - SD_ANN], 0
    je .ok
    mov rax, [rbp - SD_ARGS]
    test rax, rax
    jz .ret_ann
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov ecx, [rax + AstNode.b]          ; *args
    mov [rbp - SD_N], rcx
    mov ecx, [rax + AstNode.c]          ; **kwargs
    mov [rbp - SD_I], rcx
    mov rdx, [rbp - SD_N]
    call .star_ann
    test eax, eax
    jz .fail
    mov rdx, [rbp - SD_I]
    call .star_ann
    test eax, eax
    jz .fail
.ret_ann:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.c]
    test edx, edx
    jz .ok
    cmp dword [rbx + Comp.future_anno], 0
    jne .sd_ret_future
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    jmp .sd_ret_after
.sd_ret_future:
    mov rdi, rbx
    mov esi, edx
    call sym_visit_future_annot
.sd_ret_after:
    test eax, eax
    jz .fail
.ok:
    mov eax, 1
    jmp .ret

;; Local: the annotation of one starred parameter node in rdx, if it has one.
.star_ann:
    sub rsp, 8
    test rdx, rdx
    jz .sa_ok
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    mov edx, [rax + AstNode.b]
    test edx, edx
    jz .sa_ok
    cmp dword [rbx + Comp.future_anno], 0
    jne .sa_future
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    add rsp, 8
    ret
.sa_future:
    mov rdi, rbx
    mov esi, edx
    call sym_visit_future_annot
    add rsp, 8
    ret
.sa_ok:
    mov eax, 1
    add rsp, 8
    ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_visit_defaults

;; ============================================================================
;; sym_enter_function(Comp *c, uint32_t parent, uint32_t fn, int kind)
;;   -> rax = 1 ok, 0 error
;; Create the function's own scope, bind its parameters there, and walk its
;; body.  The scope index is stored back on the AST node so codegen can find it
;; without repeating the walk.
;; ============================================================================
SE_PARENT equ 16
SE_FN    equ 24
SE_KIND  equ 32
SE_SCOPE equ 40
SE_I     equ 48
SE_N     equ 56
SE_ARGS  equ 64
SE_FRAME equ 72          ; + 3 pushes = 96
DEF_FUNC_LOCAL sym_enter_function, SE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - SE_PARENT], rsi
    mov r13, rdx
    mov [rbp - SE_FN], rdx
    mov [rbp - SE_KIND], rcx

    mov rdi, rbx
    mov rsi, [rbp - SE_PARENT]
    mov rdx, [rbp - SE_KIND]
    mov rcx, r13
    call sym_new
    mov r12, rax
    mov [rbp - SE_SCOPE], rax

    ; Record the scope on the node; the code generator reads it back from here.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov [rax + AstNode.flags], r12w

    ; `async def` is a property of the block itself, not of anything inside it,
    ; so it is stamped here rather than discovered by the walk.  SCF_ASYNC_DEF
    ; is the half that says DECLARED async: SCF_COROUTINE is also what a bare
    ; `await` sets, and an `await` in a plain def has to be refused.
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_FUNCTIONDEF
    jne .not_async
    cmp byte [rax + AstNode.subkind], 0
    je .not_async
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    or dword [rax + Scope.flags], SCF_COROUTINE | SCF_ASYNC_DEF
.not_async:

    ; Parameters bind in the new scope, in signature order.  A class body has
    ; none: its .b is the base list, which belongs to the enclosing scope.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_CLASSDEF
    je .no_params
    mov ecx, [rax + AstNode.b]
    mov [rbp - SE_ARGS], rcx
    test ecx, ecx
    jz .body
    jmp .have_args
.no_params:
    mov qword [rbp - SE_ARGS], 0
    ; `class C[T]` binds __type_params__ from the wrapper's .type_params.
    mov rdi, rbx
    mov rsi, r13
    call ast_typeparams_at
    test eax, eax
    jz .body
    mov rdi, rbx
    CSTRING rsi, "__type_params__"
    call comp_intern_cstr
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_LOCAL
    call sym_add
    mov rdi, rbx
    lea rsi, [rel sym_dot_type_params]
    call comp_intern_cstr
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_USE
    call sym_add
    jmp .body
.have_args:
    mov rdi, rbx
    mov rsi, rcx
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SE_N], rcx
    mov qword [rbp - SE_I], 0
.param_loop:
    mov rax, [rbp - SE_I]
    cmp rax, [rbp - SE_N]
    jae .star_params
    mov rdi, rbx
    mov rsi, [rbp - SE_ARGS]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SE_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call sym_visit                      ; an AST_ARG binds its name
    test eax, eax
    jz .fail
    inc qword [rbp - SE_I]
    jmp .param_loop

.star_params:
    ; *args and **kwargs hang off .b and .c rather than the child list, because
    ; localsplus puts them after the keyword-only slots.  They still bind names
    ; in this scope, so they need visiting too -- without this, the body sees
    ; `a` in `def f(*a)` as an undefined global.
    mov rdi, rbx
    mov rsi, [rbp - SE_ARGS]
    call ast_at
    mov edx, [rax + AstNode.b]
    test edx, edx
    jz .star_kw
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
.star_kw:
    mov rdi, rbx
    mov rsi, [rbp - SE_ARGS]
    call ast_at
    mov edx, [rax + AstNode.c]
    test edx, edx
    jz .body
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail

.body:
    ; A lambda's body is one expression in .c; a def's is a statement list.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_LAMBDA
    je .lambda_body

    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SE_N], rcx
    mov qword [rbp - SE_I], 0
.stmt_loop:
    mov rax, [rbp - SE_I]
    cmp rax, [rbp - SE_N]
    jae .ok
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SE_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
    inc qword [rbp - SE_I]
    jmp .stmt_loop

.lambda_body:
    mov edx, [rax + AstNode.c]
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
.ok:
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_enter_function



;; ============================================================================
;; sym_note_classdict(Comp *c, uint32_t scope, uint32_t maybe_class)
;;   -> rax = 1 ok, 0 on an interning failure
;;
;; Give `scope` the standing to read the class body `maybe_class` -- if that
;; is what it is; anything else and this does nothing and answers 1.
;;
;; Ordinary scoping forbids it: a class body is invisible to a function nested
;; inside it, so `class Outer: B = list; class Inner[T](B)` would look B up as
;; a global and raise NameError.  PEP 695 keeps the scoping rule and adds a
;; runtime one -- the nested block takes the body's namespace as a free
;; variable called __classdict__ and reads through it with
;; LOAD_FROM_DICT_OR_GLOBALS, which falls back to the globals and the builtins
;; so every other name still resolves the ordinary way.
;;
;; Registering the name at both ends is all the analysis needs: it binds in the
;; body, so it becomes a cell there and a free variable here -- exactly what
;; __class__ does for super(), and it travels the same two exceptions, in
;; sym_enclosing_binds and at .bound_here.
;;
;; The blocks that get it are the ones CPython gives ste_can_see_class_scope:
;; a type-parameter wrapper, and a type alias's lazily-evaluated value.  Both
;; ask about the block the STATEMENT is written in, not their immediate
;; parent, so `type X[T] = V` inside a class reaches V from both of its
;; scopes.
;;
;; Unconditional, where CPython works out per name whether the body binds any
;; of them.  What that costs is a cell in a class body whose nested block
;; turns out not to need one; nothing but introspection of co_cellvars can
;; see it.
;; ============================================================================
SNC_SCOPE equ 8
SNC_CLASS equ 16
SNC_NAME  equ 24
SNC_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL sym_note_classdict, SNC_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - SNC_SCOPE], rsi
    mov [rbp - SNC_CLASS], rdx

    mov rdi, rbx
    mov rsi, rdx
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    jne .snc_done

    mov rdi, rbx
    lea rsi, [rel sym_classdict_name]
    call comp_intern_cstr
    test rax, rax
    jz .snc_fail
    mov [rbp - SNC_NAME], rax

    mov rdi, rbx
    mov rsi, [rbp - SNC_SCOPE]
    mov rdx, [rbp - SNC_NAME]
    mov ecx, DEF_USE
    call sym_add
    mov rdi, rbx
    mov rsi, [rbp - SNC_CLASS]
    mov rdx, [rbp - SNC_NAME]
    mov ecx, DEF_LOCAL
    call sym_add

    mov rdi, rbx
    mov rsi, [rbp - SNC_SCOPE]
    call sym_at
    or dword [rax + Scope.flags], SCF_SEES_CLASS
.snc_done:
    mov eax, 1
    pop rbx
    leave
    ret
.snc_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sym_note_classdict

;; ============================================================================
;; sym_has_kwdefault(Comp *c, uint32_t args) -> eax = 1 when a keyword-only
;;   parameter has a default, 0 when none has
;; ============================================================================
SHD_I     equ 32
SHD_N     equ 40
SHD_FRAME equ 40            ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sym_has_kwdefault, SHD_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    call ast_at
    mov esi, [rax + AstNode.a]          ; the counts
    mov rdi, rbx
    call ast_at
    mov ecx, [rax + AstNode.a]          ; positional parameters come first
    mov edx, ecx
    add ecx, [rax + AstNode.c]
    mov [rbp - SHD_I], rdx
    mov [rbp - SHD_N], rcx
.next:
    mov rdx, [rbp - SHD_I]
    cmp rdx, [rbp - SHD_N]
    jae .none
    inc qword [rbp - SHD_I]
    mov r13, rdx
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov rsi, rax
    mov rdx, r13
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp dword [rax + AstNode.c], 0
    je .next
    mov eax, 1
    jmp .ret
.none:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_has_kwdefault

;; ============================================================================
;; sym_enter_typeparams(Comp *c, uint32_t parent, uint32_t node)
;;   -> rax = the scope the def or class should be built in, or 0 on error
;;
;; PEP 695 wraps a `def f[T]` or a `class C[T]` in a hidden function scope
;; that binds T, which is what lets a default, an annotation, a bound or a
;; base name it.  When there are no brackets there is nothing to wrap, and the
;; parent comes straight back -- which is the only path anything but a generic
;; def takes.
;;
;; The wrapper's scope index goes on the AST_TYPEPARAMS node, the one place
;; that exists exactly when a wrapper is needed.
;; ============================================================================
STP_PARENT equ 16
STP_NODE   equ 24
STP_TP     equ 32
STP_SCOPE  equ 40
STP_I      equ 48
STP_N      equ 56
STP_FRAME  equ 72           ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL sym_enter_typeparams, STP_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - STP_PARENT], rsi
    mov [rbp - STP_NODE], rdx

    mov rdi, rbx
    mov esi, edx
    extern ast_typeparams_at
    call ast_typeparams_at
    test eax, eax
    jz .stp_none
    mov [rbp - STP_TP], rax

    mov rdi, rbx
    mov rsi, [rbp - STP_PARENT]
    mov edx, SCOPE_FUNCTION
    mov rcx, [rbp - STP_TP]
    call sym_new
    mov r12, rax
    mov [rbp - STP_SCOPE], rax
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    or dword [rax + Scope.flags], SCF_ANN_GENERIC
    mov rdi, rbx
    mov rsi, [rbp - STP_TP]
    call ast_at
    mov [rax + AstNode.flags], r12w
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - STP_N], rcx
    mov qword [rbp - STP_I], 0

    ; A wrapper written directly inside a CLASS body can see that body's names.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - STP_PARENT]
    call sym_note_classdict
    test eax, eax
    jz .stp_fail

    ; The names CPython's wrapper has beside the parameters.  A class body reads
    ; .type_params; the others are only seen in a symtable.
    mov rdi, rbx
    mov rsi, [rbp - STP_NODE]
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_CLASSDEF
    je .stp_class_names
    cmp ecx, AST_FUNCTIONDEF
    jne .stp_names_done
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .stp_names_done
    mov [rbp - STP_I], rsi              ; the arguments, until the loop has it
    lea rdx, [rel sym_dot_defaults]     ; CPython adds it with or without any
    mov ecx, DEF_PARAM
    call .stp_add
    mov rdi, rbx
    mov rsi, [rbp - STP_I]
    call sym_has_kwdefault
    test eax, eax
    jz .stp_names_done
    lea rdx, [rel sym_dot_kwdefaults]
    mov ecx, DEF_PARAM
    call .stp_add
    jmp .stp_names_done
.stp_class_names:
    lea rdx, [rel sym_dot_type_params]
    mov ecx, DEF_LOCAL | DEF_USE
    call .stp_add
    lea rdx, [rel sym_dot_generic_base]
    mov ecx, DEF_LOCAL | DEF_USE
    call .stp_add
.stp_names_done:
    mov qword [rbp - STP_I], 0

.stp_loop:
    mov rcx, [rbp - STP_I]
    cmp rcx, [rbp - STP_N]
    jge .stp_done
    mov rdi, rbx
    mov rsi, [rbp - STP_TP]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - STP_I]
    mov rdi, rbx
    call ast_child
    mov r13, rax

    ; The parameter's own name binds in the wrapper; duplicates are a SyntaxError.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    push rax
    sub rsp, 8
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel sym_classdict_name]
    call str_data_cmp
    test eax, eax
    jz .stp_reserved
    mov rdx, [rsp + 8]
    mov rdi, rbx
    mov rsi, r12
    call sym_get
    test eax, DEF_LOCAL
    jnz .stp_dup
    add rsp, 8
    pop rdx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_LOCAL
    call sym_add

    ; A bound or a constraint tuple is a lazy thunk of its own, compiled as a
    ; nullary function inside the wrapper -- which is what lets `def f[T: S,
    ; S]` name a parameter declared after it.  The thunk's scope index goes on
    ; the parameter node.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    test edx, edx
    jz .stp_next
    mov rdi, rbx
    mov rsi, r12
    mov edx, SCOPE_FUNCTION
    mov rcx, r13
    call sym_new
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    call sym_at
    or dword [rax + Scope.flags], SCF_ANN_BOUND
    mov rdi, rbx
    mov rsi, [rsp + 8]
    mov rdx, [rbp - STP_PARENT]
    call sym_note_classdict
    test eax, eax
    jz .stp_fail_pop
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rcx, [rsp + 8]
    mov [rax + AstNode.flags], cx
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, rcx
    call sym_visit
    add rsp, 8
    pop rcx
    test eax, eax
    jz .stp_fail
.stp_next:
    inc qword [rbp - STP_I]
    jmp .stp_loop
; .stp_add(rdx = a C string, ecx = flags): a name of the wrapper's own.
.stp_add:
    push rcx
    mov rdi, rbx
    mov rsi, rdx
    call comp_intern_cstr
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rsp]
    call sym_add
    pop rcx
    ret
.stp_reserved:
    add rsp, 8
    pop rax
    mov rdi, rbx
    mov esi, r13d
    CSTRING rdx, "reserved name '__classdict__' cannot be used for type parameter"
    call comp_error_node
    jmp .stp_fail
.stp_dup:
    add rsp, 8
    pop r12                             ; fallback PyStrObject* (callee-saved)
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_rawname_at
    test eax, eax
    jz .stp_dup_fallback
    mov rdi, rbx
    mov esi, eax
    call ast_obj_at
    mov rdx, rax
    jmp .stp_dup_msg
.stp_dup_fallback:
    mov rdx, r12
.stp_dup_msg:
    push rdx
    push rdx                            ; 16-byte aligned
    call comp_msg_start
    mov r12, rax                        ; msg buf
    mov rdi, rax
    CSTRING rsi, "duplicate type parameter '"
    call comp_msg_cstr
    pop rsi
    pop rsi
    mov rdi, rax
    call comp_msg_name
    mov rdi, rax
    CSTRING rsi, "'"
    call comp_msg_cstr
    mov rdi, rbx
    mov esi, r13d
    mov rdx, r12
    call comp_error_node
    jmp .stp_fail
.stp_fail_pop:
    add rsp, 8
    pop rcx
    jmp .stp_fail

.stp_done:
    mov rax, [rbp - STP_SCOPE]
    jmp .stp_ret
.stp_none:
    mov rax, [rbp - STP_PARENT]
    jmp .stp_ret
.stp_fail:
    xor eax, eax
.stp_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_enter_typeparams

;; ============================================================================
;; sym_enter_typealias(Comp *c, uint32_t parent, uint32_t node,
;;                     uint32_t stmt_scope) -> 1 ok, 0
;;
;; The scope an alias's VALUE is evaluated in.  It is a function scope with no
;; parameters: CPython gives it the alias's own name and calls it from
;; TypeAliasType.__value__ the first time anything reads it.  A `type X[T]`
;; puts its parameters in a scope above this one; that is not built here,
;; because nothing generates one yet.
;; ============================================================================
SET_PARENT equ 16
SET_NODE   equ 24
SET_STMT   equ 32           ; the scope the `type` statement is written in
SET_FRAME  equ 40           ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sym_enter_typealias, SET_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - SET_PARENT], rsi
    mov r13, rdx
    mov [rbp - SET_NODE], rdx
    mov [rbp - SET_STMT], rcx           ; the block the statement is written in

    mov rdi, rbx
    mov rsi, [rbp - SET_PARENT]
    mov edx, SCOPE_FUNCTION
    mov rcx, r13
    call sym_new
    mov r12, rax

    ; The scope's NAME.  sym_new reads node.a as an OBJECT index, which is
    ; right for a function or a class and wrong here: ps_type_alias puts an
    ; AST_NAME NODE index there, and the two arenas overlap freely -- so it
    ; read whatever sat at that offset in comp.objs, past the end of it for
    ; any but the smallest file.  The name is one level further in.
    mov rdi, rbx
    mov esi, r13d
    call ast_at
    mov esi, [rax + AstNode.a]          ; the AST_NAME node
    mov rdi, rbx
    call ast_at
    mov esi, [rax + AstNode.a]          ; its object index: the interned str
    mov rdi, rbx
    call ast_obj_at
    V_TEST_PTR rax, rcx
    ja .set_unnamed
    ; sym_new answers an INDEX, not a pointer; sym_at is what turns one into
    ; the other, and it has to be recomputed here because the buffer may have
    ; moved since.
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov esi, r12d
    call sym_at
    add rsp, 8
    pop rcx
    mov [rax + Scope.name], rcx
.set_unnamed:

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov [rax + AstNode.flags], r12w

    mov rdi, rbx
    mov rsi, r12
    call sym_at
    or dword [rax + Scope.flags], SCF_ANN_ALIAS

    ; The value is lazily evaluated in this scope, and if the alias was
    ; written in a class body it may name what that body binds -- `type
    ; Direct[T] = V` reads V from the class.  The BLOCK THE STATEMENT IS IN is
    ; the one to ask, which is rcx: for a generic alias the parent is the
    ; type-parameter wrapper, not the class.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SET_STMT]
    call sym_note_classdict
    test eax, eax
    jz .set_fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]          ; the value
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    pop r13
    pop r12
    pop rbx
    leave
    ret
.set_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_enter_typealias

;; ============================================================================
;; sym_enter_comp(Comp *c, uint32_t parent, uint32_t node) -> 1 ok, 0 error
;;
;; PEP 709: a list, set or dict comprehension has no scope of its own.  Its
;; targets, conditions and element belong to the block it is written in, and
;; the code generator saves and restores whatever they shadow.  That is what
;; makes `sys._getframe().f_code.co_name` inside one answer the enclosing
;; function's name, keeps a traceback from growing an entry, and lets
;; `[super().m() for _ in r]` work -- `__class__` is a free variable of the
;; method, and a comprehension with a frame of its own could not see it.
;;
;; Two keep a scope.  A GENERATOR expression has to: its body runs later,
;; from a frame of its own.  And a comprehension written at module or class
;; scope does too, because the saving needs the target to be a FAST local and
;; nothing at those scopes is one.
;;
;; So this either makes a scope and gives it the implicit `.0` parameter the
;; outermost iterable arrives in, or uses the parent's and gives it nothing:
;; an inlined comprehension takes its iterator from the stack.
;; ============================================================================
SEC_PARENT equ 16
SEC_NODE  equ 24
SEC_SCOPE equ 32
SEC_I     equ 40
SEC_N     equ 48
SEC_CL    equ 56
SEC_P     equ 64          ; the scope being climbed, for the async check
SEC_ITBL  equ 72          ; the enclosing in_comp_iterable, across this walk
SEC_OUT   equ 80          ; the OUTERMOST comprehension of the chain, which is
                          ; what CPython blames for an async one
SEC_TARGET equ 88         ; the enclosing in_comp_iter, across this walk
SEC_FRAME equ 88          ; + 3 pushes = 112, and rsp 16-aligned at every call
DEF_FUNC_LOCAL sym_enter_comp, SEC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - SEC_PARENT], rsi
    mov r13, rdx
    mov [rbp - SEC_NODE], rdx

    ; PEP 572 forbids walrus anywhere inside a comprehension's iterable
    ; expression, including inside a nested comprehension written there.
    ; Save in_comp_iterable across the walk without clearing it.
    mov eax, [rbx + Comp.in_comp_iterable]
    mov [rbp - SEC_ITBL], eax
    ; The target flag is the innermost comprehension's own.
    mov eax, [rbx + Comp.in_comp_iter]
    mov [rbp - SEC_TARGET], eax
    mov dword [rbx + Comp.in_comp_iter], 0

    ; Each comprehension keeps its own Scope so shadowing and class-scope
    ; visibility stay exact; sync list/set/dict comprehensions are then marked
    ; SCF_INLINED at .comp_ok and emitted inline into the enclosing frame.
    mov rdi, rbx
    mov rsi, r13
    call ast_at

.sec_own_scope:
    mov rdi, rbx
    mov rsi, [rbp - SEC_PARENT]
    mov edx, SCOPE_COMP
    mov rcx, r13
    call sym_new
    mov r12, rax
    mov [rbp - SEC_SCOPE], rax
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov [rax + AstNode.flags], r12w
.sec_have_scope:

    ; `async def` is a property of the block itself, not of anything inside it,
    ; so it is stamped here rather than discovered by the walk.
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_FUNCTIONDEF
    jne .not_async
    cmp byte [rax + AstNode.subkind], 0
    je .not_async
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    or dword [rax + Scope.flags], SCF_COROUTINE
.not_async:

    ; The implicit parameter.  CPython calls it `.0`, which no source can
    ; name; the outermost iterable is evaluated in the enclosing scope and
    ; handed in through it.
    mov rdi, rbx
    lea rsi, [rel sym_dot_zero]
    call comp_intern_cstr
    test rax, rax
    jz .fail
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, DEF_PARAM
    call sym_add

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SEC_N], rcx
    mov qword [rbp - SEC_I], 0
.clause_loop:
    mov rax, [rbp - SEC_I]
    cmp rax, [rbp - SEC_N]
    jae .element
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SEC_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - SEC_CL], rax

    ; `async for` makes the comprehension's own function a coroutine, exactly
    ; as it would any other block.  Nothing visits the clause node itself --
    ; this loop takes it apart field by field -- so the bit is read here.
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.subkind], 0
    je .not_async_clause
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    or dword [rax + Scope.flags], SCF_COROUTINE
.not_async_clause:

    ; The target binds in this scope; the conditions are evaluated here too.
    ; Its names are the comprehension's ITERATION VARIABLES, which is what
    ; the flag marks -- .name ORs DEF_COMP_ITER onto every store it sees
    ; while it is up.
    mov rdi, rbx
    mov rsi, [rbp - SEC_CL]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    inc dword [rbx + Comp.in_comp_iter]
    call sym_visit
    dec dword [rbx + Comp.in_comp_iter]
    test eax, eax
    jz .fail

    ; Every iterable but the outermost is evaluated inside the comprehension.
    ; No walrus may appear in ANY of them, the outermost included -- that one
    ; is visited by sym_visit's .comprehension arm, which raises the same flag.
    cmp qword [rbp - SEC_I], 0
    je .conds
    mov rdi, rbx
    mov rsi, [rbp - SEC_CL]
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    inc dword [rbx + Comp.in_comp_iterable]
    call sym_visit
    dec dword [rbx + Comp.in_comp_iterable]
    test eax, eax
    jz .fail
.conds:
    mov rdi, rbx
    mov rsi, [rbp - SEC_CL]
    call ast_at
    mov rsi, rax
    mov rdi, rbx
    mov rdx, r12
    call sym_visit_children
    test eax, eax
    jz .fail
    inc qword [rbp - SEC_I]
    jmp .clause_loop

.element:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]          ; a dict comprehension's value first
    test edx, edx
    jz .no_value
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
.no_value:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
.ok:
    ; An ASYNCHRONOUS comprehension -- one with an `async for` clause, or one
    ; whose body awaits -- is only legal inside an async def.  Both set
    ; SCF_COROUTINE on this scope, so one test after the walk covers them; and
    ; it is here rather than in .mark_coroutine because CPython reports at the
    ; COMPREHENSION and not at the await inside it.
    ;
    ; A GENERATOR EXPRESSION is exempt, and completely: PEP 530 lets
    ; `(i async for i in a)` and `(await i for i in a)` appear anywhere,
    ; because the thing they build is an async generator the caller drives
    ; rather than something this block has to await.  test_asyncgen returns
    ; one from a plain def on line 1743.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    cmp byte [rax + AstNode.kind], AST_GENEXP
    je .comp_ok
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    test dword [rax + Scope.flags], SCF_COROUTINE
    jz .comp_ok
    mov [rbp - SEC_OUT], r12            ; blamed unless a comprehension encloses it

    ; ...and the ENCLOSING block becomes a coroutine too.  CPython's
    ; symtable_handle_comprehension computes
    ; `is_async = ste_coroutine && !is_generator` and, after exiting the
    ; comprehension's block, sets ste_coroutine on the block it returns to.
    ; Nothing here did, so `([i async for i in x] for x in y)` compiled to a
    ; plain generator: cg_comp_body reads SCF_COROUTINE off the GENEXP's own
    ; scope to choose CO_ASYNC_GENERATOR over CO_GENERATOR, and the flag was
    ; only ever on the inner comprehension.  `async for lst in that_genexp`
    ; was a TypeError.  A .pyc got it right, because the flag came from the
    ; marshalled code object rather than from here.
    ;
    ; The `!is_generator` half is the `je .comp_ok` above: a genexp does not
    ; propagate, which is what keeps a genexp nested in a genexp a plain
    ; generator.
    mov ecx, [rax + Scope.parent]
    test ecx, ecx
    jz .sec_no_enclosing
    mov rdi, rbx
    mov esi, ecx
    call sym_at
    or dword [rax + Scope.flags], SCF_COROUTINE
.sec_no_enclosing:
    ; The legality climb below wants rax back as THIS scope and ecx as its
    ; parent, which is where the two calls above left off.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov ecx, [rax + Scope.parent]
.comp_climb:
    ; Out through any enclosing comprehensions to the nearest function.
    test ecx, ecx
    jz .comp_bad                        ; module level: no function at all
    mov [rbp - SEC_P], rcx
    mov rdi, rbx
    mov rsi, rcx
    call sym_at
    mov ecx, [rax + Scope.kind]
    cmp ecx, SCOPE_COMP
    jne .comp_have
    ; An enclosing GENERATOR EXPRESSION is as good as an async def, and the
    ; climb stops there.  A genexp with an async comprehension inside it is
    ; itself an async generator the caller drives, so
    ; `([i async for i in x] for x in y)` is legal anywhere -- including a
    ; plain def and a class body -- while the same thing inside a LIST
    ; comprehension is not.  Climbing past the genexp refused all of it.
    mov ecx, [rax + Scope.node]
    mov rdi, rbx
    mov esi, ecx
    call ast_at
    cmp byte [rax + AstNode.kind], AST_GENEXP
    je .comp_ok
    ; Not a genexp, so keep climbing -- and remember it: CPython blames the
    ; OUTERMOST comprehension of the chain, so `[[i async for i in x] for x
    ; in y]` is reported at the outer one and not at the inner.
    mov rdi, rbx
    mov rsi, [rbp - SEC_P]
    call sym_at
    or dword [rax + Scope.flags], SCF_COROUTINE
    mov rcx, [rbp - SEC_P]
    mov [rbp - SEC_OUT], rcx
    mov ecx, [rax + Scope.parent]
    jmp .comp_climb
.comp_have:
    cmp ecx, SCOPE_MODULE
    jne .comp_not_mod
    cmp dword [rbx + Comp.allow_top_level_await], 0
    je .comp_bad
    or dword [rax + Scope.flags], SCF_COROUTINE
    jmp .comp_ok
.comp_not_mod:
    cmp ecx, SCOPE_FUNCTION
    je .comp_want_async
    cmp ecx, SCOPE_LAMBDA
    jne .comp_bad                       ; a class body is not a function
.comp_want_async:
    test dword [rax + Scope.flags], SCF_ASYNC_DEF
    jnz .comp_ok
.comp_bad:
    mov rdi, rbx
    mov rsi, [rbp - SEC_OUT]
    call sym_at
    or dword [rax + Scope.flags], SCF_ASYNC_MISUSED
.comp_ok:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    extern sym_comp_finalize_inline
    call sym_comp_finalize_inline
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    mov ecx, [rbp - SEC_ITBL]
    mov [rbx + Comp.in_comp_iterable], ecx
    mov ecx, [rbp - SEC_TARGET]
    mov [rbx + Comp.in_comp_iter], ecx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_enter_comp

;; ============================================================================
;; sym_visit_children(Comp *c, AstNode *n, uint32_t scope) -> 1 ok, 0 error
;; Visit a node's child list only.
;; ============================================================================
SVC_I     equ 32
SVC_N     equ 40
SVC_CLIST equ 48
SVC_FRAME equ 48          ; + 2 pushes = 64
DEF_FUNC_LOCAL sym_visit_children, SVC_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rdx
    mov ecx, [rsi + AstNode.nchild]
    mov [rbp - SVC_N], rcx
    mov ecx, [rsi + AstNode.clist]
    mov [rbp - SVC_CLIST], rcx
    mov qword [rbp - SVC_I], 0
.loop:
    mov rax, [rbp - SVC_I]
    cmp rax, [rbp - SVC_N]
    jae .ok
    mov rdx, [rbx + Comp.children + Buf.data]
    mov rcx, [rbp - SVC_CLIST]
    add rcx, rax
    mov edx, [rdx + rcx*4]
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
    inc qword [rbp - SVC_I]
    jmp .loop
.ok:
    mov eax, 1
.fail:
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_visit_children

;; ============================================================================
;; sym_check_debug(rdi = Comp *c, rsi = PyStrObject *name, edx = uint32_t node,
;;                 ecx = int is_del) -> eax = 1 ok, 0 SyntaxError recorded
;; Assigning to or deleting `__debug__` is a compile-time SyntaxError.
;; ============================================================================
SCD_COMP  equ 8
SCD_NODE  equ 16
SCD_DEL   equ 24
SCD_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL sym_check_debug, SCD_FRAME
    push rbx
    test rsi, rsi
    jz .scd_ok
    cmp qword [rsi + PyStrObject.ob_size], 9
    jne .scd_ok
    mov [rbp - SCD_COMP], rdi
    mov [rbp - SCD_NODE], rdx
    mov [rbp - SCD_DEL], rcx
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel sym_debug_name]
    extern str_data_cmp
    call str_data_cmp
    test eax, eax
    jnz .scd_ok
    mov rdi, [rbp - SCD_COMP]
    mov esi, [rbp - SCD_NODE]
    CSTRING rdx, "cannot assign to __debug__"
    cmp qword [rbp - SCD_DEL], 0
    je .scd_err
    CSTRING rdx, "cannot delete __debug__"
.scd_err:
    mov dword [rdi + Comp.post_parse], COMP_CODEGEN ; whose error it is in CPython
    call comp_error_node
    xor eax, eax
    pop rbx
    leave
    ret
.scd_ok:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC sym_check_debug

;; ============================================================================
;; sym_visit_future_annot(rdi = Comp *c, esi = uint32_t node) -> eax = 1 ok, 0 err
;; PEP 563: when `from __future__ import annotations` is active, annotations
;; are stringified rather than evaluated, so they do not add symbols to any
;; scope -- but yield, yield from, await, and named expressions inside them
;; are still SyntaxErrors.
;; ============================================================================
SFA_NODE  equ 24
SFA_KIND  equ 32
SFA_I     equ 40
SFA_N     equ 48
SFA_STEP  equ 56
SFA_FRAME equ 72            ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL sym_visit_future_annot, SFA_FRAME
    push rbx
    push r12
    push r13
    test esi, esi
    jz .sfa_ok
    mov rbx, rdi
    mov r12d, esi
    mov [rbp - SFA_NODE], r12

    mov rdi, rbx
    mov esi, r12d
    call ast_at
    test rax, rax
    jz .sfa_ok
    mov r13, rax
    movzx eax, byte [r13 + AstNode.kind]
    mov [rbp - SFA_KIND], rax

    cmp eax, AST_YIELD
    je .sfa_yield
    cmp eax, AST_YIELDFROM
    je .sfa_yield
    cmp eax, AST_AWAIT
    je .sfa_await
    cmp eax, AST_NAMEDEXPR
    je .sfa_walrus
    cmp eax, AST_CONST
    je .sfa_ok
    cmp eax, AST_NAME
    je .sfa_ok
    cmp eax, AST_EXTRA
    je .sfa_ok
    cmp eax, AST_ATTRIBUTE
    je .sfa_only_a
    cmp eax, AST_KEYWORD
    je .sfa_only_b
    cmp eax, AST_ARG
    je .sfa_bc_only
    cmp eax, AST_LAMBDA
    je .sfa_only_b

    ; Walk a, b, c (re-fetching node pointer around recursive calls).
    mov esi, [r13 + AstNode.a]
    test esi, esi
    jz .sfa_b
    mov rdi, rbx
    call sym_visit_future_annot
    test eax, eax
    jz .sfa_fail
.sfa_b:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .sfa_c
    mov rdi, rbx
    call sym_visit_future_annot
    test eax, eax
    jz .sfa_fail
.sfa_c:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.c]
    test esi, esi
    jz .sfa_children
    mov rdi, rbx
    call sym_visit_future_annot
    test eax, eax
    jz .sfa_fail

.sfa_children:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SFA_N], rcx
    mov qword [rbp - SFA_I], 0
    mov qword [rbp - SFA_STEP], 1
    cmp qword [rbp - SFA_KIND], AST_COMPARE
    jne .sfa_cloop
    ; AST_COMPARE stores (op, node) pairs; nchild is pair count, so walk 1, 3, ...
    shl rcx, 1
    mov [rbp - SFA_N], rcx
    mov qword [rbp - SFA_I], 1
    mov qword [rbp - SFA_STEP], 2
.sfa_cloop:
    mov rax, [rbp - SFA_I]
    cmp rax, [rbp - SFA_N]
    jae .sfa_ok
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - SFA_I]
    call ast_child
    mov esi, eax
    mov rdi, rbx
    call sym_visit_future_annot
    test eax, eax
    jz .sfa_fail
    mov rax, [rbp - SFA_STEP]
    add [rbp - SFA_I], rax
    jmp .sfa_cloop

.sfa_only_a:
    mov esi, [r13 + AstNode.a]
    mov rdi, rbx
    call sym_visit_future_annot
    jmp .sfa_ret
.sfa_only_b:
    mov esi, [r13 + AstNode.b]
    mov rdi, rbx
    call sym_visit_future_annot
    jmp .sfa_ret
.sfa_bc_only:
    jmp .sfa_b

.sfa_yield:
    CSTRING rdx, "yield expression cannot be used within an annotation"
    jmp .sfa_err
.sfa_await:
    CSTRING rdx, "await expression cannot be used within an annotation"
    jmp .sfa_err
.sfa_walrus:
    CSTRING rdx, "named expression cannot be used within an annotation"
.sfa_err:
    mov rdi, rbx
    mov esi, r12d
    call comp_error_node
.sfa_fail:
    xor eax, eax
    jmp .sfa_ret
.sfa_ok:
    mov eax, 1
.sfa_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_visit_future_annot

section .rodata
sym_debug_name: db "__debug__", 0
sym_dot_zero: db ".0", 0
sym_lambda_name: db "<lambda>", 0
sym_dot_type_params: db ".type_params", 0
sym_dot_generic_base: db ".generic_base", 0
sym_dot_defaults: db ".defaults", 0
sym_dot_kwdefaults: db ".kwdefaults", 0

sym_super_name: db "super", 0
global sym_class_name
sym_class_name: db "__class__", 0
global sym_classdict_name
sym_classdict_name: db "__classdict__", 0

section .text
