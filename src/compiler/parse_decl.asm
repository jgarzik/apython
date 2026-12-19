; parse_decl.asm - Function, class, parameter, decorator, and type-alias parsing
;
; Split from parse_stmt.asm.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_at
extern ast_make
extern ast_set_typeparams
extern ast_end_at
extern ast_end_here
extern ast_mark
extern ast_obj_at
extern ast_push
extern ast_take_typecomment
extern ast_park_typecomment
extern ast_claim_typecomment
extern ast_child

extern comp_msg_start
extern comp_msg_cstr
extern comp_error
extern comp_error_span
extern exc_SyntaxError_type
extern ap_strcmp

extern par_advance
extern par_expect
extern par_expr
extern par_finish_list
extern par_kind
extern par_peek
extern par_peek_next
extern par_syntax_error
extern par_name_obj
extern par_statement
extern par_statement_any
extern par_simple_stmts
extern psu_no_block
extern ps_for
extern ps_with
extern in_call_public

section .text

;; ============================================================================
;; par_params(Comp *c, int close) -> rax = an AST_ARGUMENTS node, 0 on error
;;
;; The child list holds the positional parameters followed by the keyword-only
;; ones -- the order co_varnames needs -- while `*args` and `**kwargs` hang off
;; .b and .c.  They cannot go in the list: localsplus puts them after the
;; keyword-only slots, and func_call finds them by arithmetic on co_argcount
;; and co_kwonlyargcount rather than by searching.
;;
;;   .a      an AST_EXTRA node carrying argcount / posonly / kwonly
;;   .b      the *args parameter, or 0
;;   .c      the **kwargs parameter, or 0
;;   .clist  positional parameters, then keyword-only ones
;; ============================================================================
PP_CLOSE  equ 16
PP_LINE   equ 24
PP_MARK   equ 32
PP_NPOS   equ 40
PP_NKW    equ 48
PP_POSONLY equ 56
PP_STAR   equ 64
PP_VARARG equ 72
PP_VARKW  equ 80
PP_NODE   equ 88
PP_DEFLT    equ 96        ; have we passed a parameter with a default?
PP_BAD      equ 104       ; the parameter an error is about
PP_STAR_POS equ 112       ; packed TOK_POS of bare '*' for error span
PP_TMP      equ 120       ; a temporary held across a call
PP_MSG      equ 128       ; the duplicate-argument message buffer
PP_FRAME    equ 136       ; + 1 push = 144, 16-aligned
DEF_FUNC par_params, PP_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PP_CLOSE], rsi
    call par_peek
    TOK_POS rax
    mov [rbp - PP_LINE], rcx
    mov rdi, rbx
    call ast_mark
    mov [rbp - PP_MARK], rax
    mov qword [rbp - PP_NPOS], 0
    mov qword [rbp - PP_NKW], 0
    mov qword [rbp - PP_POSONLY], 0
    mov qword [rbp - PP_STAR], 0        ; have we passed the * marker?
    mov qword [rbp - PP_VARARG], 0
    mov qword [rbp - PP_VARKW], 0
    mov qword [rbp - PP_DEFLT], 0
    mov qword [rbp - PP_BAD], 0

.loop:
    mov rdi, rbx
    call par_kind
    cmp rax, [rbp - PP_CLOSE]
    je .build
    cmp eax, TOK_ENDMARKER
    je .build

    ; `**kwargs` is the last thing a parameter list may hold.
    cmp qword [rbp - PP_VARKW], 0
    je .not_after_varkw
    CSTRING rdx, "arguments cannot follow var-keyword argument"
    jmp .param_error
.not_after_varkw:
    cmp eax, TOK_SLASH
    je .posonly_marker
    cmp eax, TOK_STAR
    je .star_marker
    cmp eax, TOK_DOUBLESTAR
    je .varkw

    ; An ordinary parameter.
    mov rdi, rbx
    mov esi, 1
    cmp qword [rbp - PP_CLOSE], TOK_COLON
    jne .ann_ok1
    xor esi, esi
.ann_ok1:
    call par_param_here
    test rax, rax
    jz .fail
    mov [rbp - PP_BAD], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - PP_MARK]
    mov rcx, [rbp - PP_VARARG]
    mov r8, [rbp - PP_VARKW]
    call pp_duplicate
    test rax, rax
    jnz .dup_param
    mov rsi, [rbp - PP_BAD]
    mov rdi, rbx
    call ast_push
    cmp qword [rbp - PP_STAR], 0
    je .count_pos
    inc qword [rbp - PP_NKW]
    jmp .comma
.count_pos:
    ; A default makes every positional parameter after it optional, so one
    ; without a default cannot follow.  Keyword-only parameters are exempt:
    ; `def f(*, a=1, b)` is legal, because they are named at the call.
    mov rdi, rbx
    mov rsi, [rbp - PP_BAD]
    call ast_at
    cmp dword [rax + AstNode.c], 0
    je .no_default
    mov qword [rbp - PP_DEFLT], 1
    jmp .counted
.no_default:
    cmp qword [rbp - PP_DEFLT], 0
    je .counted
    CSTRING rdx, "parameter without a default follows parameter with a default"
    jmp .param_error_prev
.counted:
    inc qword [rbp - PP_NPOS]
    jmp .comma

.dup_param:
    ; "duplicate argument 'a' in function definition", blamed at the repeat.
    ; rax is the name pp_duplicate found, a str in the object arena.
    mov [rbp - PP_TMP], rax
    call comp_msg_start
    mov [rbp - PP_MSG], rax     ; the buffer, which becomes the message
    mov rdi, rax
    CSTRING rsi, "duplicate argument '"
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - PP_TMP]
    add rsi, PyStrObject.data
    call comp_msg_cstr
    mov rdi, rax
    CSTRING rsi, "' in function definition"
    call comp_msg_cstr
    mov rdx, [rbp - PP_MSG]     ; the message
    mov dword [rbx + Comp.post_parse], COMP_SYMTAB  ; which CPython leaves it to
    jmp .param_error_prev

.posonly_marker:
    cmp dword [rbx + Comp.feature_ver], 8
    jae .posonly_ver_ok
    CSTRING rdx, "Positional-only parameters are only supported in Python 3.8 and greater"
    jmp .param_error
.posonly_ver_ok:
    ; `/` marks the end of the positional-only run, so it cannot come after
    ; `*`, cannot appear twice, and must have at least one parameter before it.
    cmp qword [rbp - PP_STAR], 0
    jne .posonly_after_star
    cmp qword [rbp - PP_POSONLY], 0
    jne .posonly_dup
    cmp qword [rbp - PP_NPOS], 0
    je .posonly_empty
    jmp .posonly_ok
.posonly_after_star:
    CSTRING rdx, "/ must be ahead of *"
    jmp .param_error
.posonly_dup:
    CSTRING rdx, "/ may appear only once"
    jmp .param_error
.posonly_empty:
    CSTRING rdx, "at least one argument must precede /"
    jmp .param_error
.posonly_ok:
    ; Everything so far was positional-any.
    mov rax, [rbp - PP_NPOS]
    mov [rbp - PP_POSONLY], rax
    mov qword [rbp - PP_BAD], 0
    mov rdi, rbx
    call par_advance
    jmp .comma

.star_marker:
    cmp qword [rbp - PP_STAR], 0
    jne .star_dup
    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - PP_STAR_POS], rcx
    mov rdi, rbx
    call par_advance
    mov qword [rbp - PP_STAR], 1
    mov qword [rbp - PP_BAD], 0
    ; A bare `*` only separates; `*args` also collects.
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    je .comma
    cmp rax, [rbp - PP_CLOSE]
    je .build
    ; Bit 1 (2): *args annotation may be starred (`def g(*rest: *Ts)`).
    ; Bit 2 (4): *args cannot take a default value.
    mov rdi, rbx
    mov esi, 2 | 4
    cmp qword [rbp - PP_CLOSE], TOK_COLON
    jne .ann_ok2
    mov esi, 4
.ann_ok2:
    call par_param_here
    test rax, rax
    jz .fail
    mov [rbp - PP_BAD], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - PP_MARK]
    xor ecx, ecx
    mov r8, [rbp - PP_VARKW]
    call pp_duplicate
    test rax, rax
    jnz .dup_param
    mov rcx, [rbp - PP_BAD]
    mov [rbp - PP_VARARG], rcx
    jmp .comma
.star_dup:
    CSTRING rdx, "* argument may appear only once"
    jmp .param_error

.varkw:
    mov rdi, rbx
    call par_advance
    ; Bit 2 (4): **kwargs cannot take a default value.
    mov rdi, rbx
    mov esi, 1 | 4
    cmp qword [rbp - PP_CLOSE], TOK_COLON
    jne .ann_ok3
    mov esi, 4
.ann_ok3:
    call par_param_here
    test rax, rax
    jz .fail
    mov [rbp - PP_BAD], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - PP_MARK]
    mov rcx, [rbp - PP_VARARG]
    xor r8d, r8d
    call pp_duplicate
    test rax, rax
    jnz .dup_param
    mov rcx, [rbp - PP_BAD]
    mov [rbp - PP_VARKW], rcx

.comma:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .no_comma
    mov rdi, rbx
    call par_advance
    ; `def g(a,  # type: int` -- the comment follows the comma and belongs to
    ; the parameter before it, which PP_BAD is already holding.
    cmp qword [rbp - PP_BAD], 0
    je .comma_no_tc
    mov rdi, rbx
    mov rsi, [rbp - PP_BAD]
    call ast_take_typecomment
    jmp .loop
.comma_no_tc:
    ; Nor is a type comment allowed on the "*" that names nothing.
    cmp dword [rbx + Comp.want_tc], 0
    je .loop
    cmp qword [rbp - PP_STAR], 0
    je .loop
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_TYPE_COMMENT
    jne .loop
    CSTRING rdx, "bare * has associated type comment"
    jmp .param_error
.no_comma:
    ; `def g(\n a = 1  # type: A\n):` -- no trailing comma before the comment.
    cmp qword [rbp - PP_BAD], 0
    je .build
    mov rdi, rbx
    mov rsi, [rbp - PP_BAD]
    call ast_take_typecomment

.build:
    ; A bare `*` separates the positional parameters from the keyword-only
    ; ones, so there has to BE a keyword-only one: `def f(*): pass` is a
    ; SyntaxError, and was accepted here.
    cmp qword [rbp - PP_STAR], 0
    je .build_ok
    cmp qword [rbp - PP_VARARG], 0
    jne .build_ok
    cmp qword [rbp - PP_NKW], 0
    jne .build_ok
    CSTRING rdx, "named arguments must follow bare *"
    cmp qword [rbp - PP_CLOSE], TOK_COLON
    je .param_error
    mov rax, [rbp - PP_STAR_POS]
    mov ecx, eax
    shr rax, 32
    mov r8d, eax
    mov r9d, ecx
    lea r10d, [r8d + 1]
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    call comp_error_span
    jmp .fail
.build_ok:
    mov rdi, rbx
    mov esi, AST_ARGUMENTS
    mov rdx, [rbp - PP_LINE]
    mov rcx, [rbp - PP_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - PP_NODE], rax

    ; The counts live on an auxiliary node: five fields are not enough.
    mov rdi, rbx
    mov esi, AST_EXTRA
    xor edx, edx
    mov rcx, [rbp - PP_LINE]
    mov r8, [rbp - PP_NPOS]
    mov r9, [rbp - PP_POSONLY]
    call ast_make
    mov rsi, rax
    mov [rbp - PP_TMP], rsi
    mov rdi, rbx
    call ast_at
    mov rsi, [rbp - PP_TMP]
    mov rdx, [rbp - PP_NKW]
    mov [rax + AstNode.c], edx

    mov rdi, rbx
    mov [rbp - PP_TMP], rsi
    mov rsi, [rbp - PP_NODE]
    call ast_at
    mov rsi, [rbp - PP_TMP]
    mov [rax + AstNode.a], esi
    mov rdx, [rbp - PP_VARARG]
    mov [rax + AstNode.b], edx
    mov rdx, [rbp - PP_VARKW]
    mov [rax + AstNode.c], edx

    mov rax, [rbp - PP_NODE]
    pop rbx
    leave
    ret
;; rdx = the message, PP_BAD = the parameter it is about.  The parser is
;; already past that parameter, and CPython blames the parameter itself, so
;; the position comes off its node rather than off the cursor.
.param_error_prev:
    mov [rbp - PP_TMP], rdx
    mov rdi, rbx
    mov rsi, [rbp - PP_BAD]
    call ast_at
    mov r8d, [rax + AstNode.col]
    mov ecx, [rax + AstNode.lineno]
    mov rdx, [rbp - PP_TMP]
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    call comp_error
    jmp .fail

;; rdx = the message.  CPython blames the token the list has reached, and
;; gives it a one-character span, which is comp_error's default.
.param_error:
    mov [rbp - PP_TMP], rdx
    mov rdi, rbx
    call par_peek
    mov r8d, [rax + Token.col]
    mov ecx, [rax + Token.lineno]
    mov rdx, [rbp - PP_TMP]
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    call comp_error
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_params

;; ============================================================================
;; pp_duplicate(rdi = Comp*, rsi = a new AST_ARG node, rdx = the pending-stack
;;              mark, rcx = the *args node or 0, r8 = the **kwargs node or 0)
;;   -> rax = the name str it repeats, or 0
;;
;; `def f(a, a)` is a SyntaxError, and every name in the list counts -- the
;; starred ones included, so `def f(a, *a)` is one too.  The comparison is on
;; the characters: the object arena holds a str per occurrence rather than one
;; per distinct name, so two `a`s are two objects.
;; ============================================================================
PD_COMP   equ 8
PD_NAME   equ 16
PD_MARK   equ 24
PD_VARARG equ 32
PD_VARKW  equ 40
PD_I      equ 48
PD_FRAME  equ 48            ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL pp_duplicate, PD_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - PD_COMP], rdi
    mov [rbp - PD_MARK], rdx
    mov [rbp - PD_VARARG], rcx
    mov [rbp - PD_VARKW], r8

    mov rdi, rbx
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov r12, rax                        ; the new parameter's name
    mov [rbp - PD_NAME], rax

    mov rcx, [rbp - PD_VARARG]
    test rcx, rcx
    jz .pd_no_vararg
    mov rsi, rcx
    call .pd_name_of
    call .pd_same
    test eax, eax
    jnz .pd_found
.pd_no_vararg:
    mov rcx, [rbp - PD_VARKW]
    test rcx, rcx
    jz .pd_no_varkw
    mov rsi, rcx
    call .pd_name_of
    call .pd_same
    test eax, eax
    jnz .pd_found
.pd_no_varkw:
    mov rax, [rbp - PD_MARK]
    mov [rbp - PD_I], rax
.pd_loop:
    mov rdi, [rbp - PD_COMP]
    mov rcx, [rbp - PD_I]
    cmp rcx, [rdi + Comp.pending + Buf.len]
    jge .pd_none
    mov rax, [rdi + Comp.pending + Buf.data]
    mov esi, [rax + rcx*4]
    call .pd_name_of
    call .pd_same
    test eax, eax
    jnz .pd_found
    inc qword [rbp - PD_I]
    jmp .pd_loop

.pd_found:
    mov rax, [rbp - PD_NAME]
    pop r12
    pop rbx
    leave
    ret
.pd_none:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

; Local: is the str in rax the same NAME as the one in r12?  The arena holds
; one object per occurrence, not one per distinct name, so this compares the
; characters.
.pd_same:
    test rax, rax
    jz .pd_same_no
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jnz .pd_same_no
    mov eax, 1
    ret
.pd_same_no:
    xor eax, eax
    ret

; Local: the name object of the AST_ARG node whose index is in esi.
.pd_name_of:
    mov rdi, [rbp - PD_COMP]
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, [rbp - PD_COMP]
    call ast_obj_at
    ret
END_FUNC pp_duplicate

;; ============================================================================
;; par_one_param(Comp *c) -> rax = an AST_ARG node, 0 on error
;;   .a = the name, .b = its annotation node, .c = its default expression
;; ============================================================================
POP_LINE  equ 16
POP_NAME  equ 24
POP_ANN   equ 32
POP_DEF   equ 40
POP_NODE  equ 48
POP_END   equ 56          ; the token cursor where the parameter itself ends
POP_STAR  equ 64          ; packed TOK_POS of `*` in `*args: *Ts`
POP_FRAME equ 72          ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL par_one_param, POP_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi                        ; 0 none, 1 allowed, 2 star allowed
    call par_peek
    TOK_POS rax
    mov [rbp - POP_LINE], rcx
    mov qword [rbp - POP_ANN], 0
    mov qword [rbp - POP_DEF], 0

    mov rdi, rbx
    call par_name_obj
    test rax, rax
    jz .fail
    mov [rbp - POP_NAME], rax

    ; A lambda's parameter list is terminated by a colon, so a colon there is
    ; the end of the list rather than an annotation -- and lambda parameters
    ; cannot be annotated at all.
    test r12, 3
    jz .no_ann
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COLON
    jne .no_ann
    mov rdi, rbx
    call par_advance

    ; PEP 646: the *args parameter's annotation may itself be starred, and
    ; `*Ts` is the whole reason a TypeVarTuple exists.  par_expr will not
    ; take a leading `*`, so the star is consumed here and the expression
    ; wrapped, exactly as CPython's star_annotation rule has it.
    xor r13d, r13d
    test r12, 2
    jz .ann_expr
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_STAR
    jne .ann_expr
    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - POP_STAR], rcx
    mov rdi, rbx
    call par_advance
    mov r13d, 1
.ann_expr:
    mov rdi, rbx
    mov esi, BP_WALRUS
    mov eax, BP_STAROP
    test r13d, r13d
    cmovnz esi, eax
    call par_expr
    test rax, rax
    jz .fail
    test r13d, r13d
    jz .ann_plain
    mov r8d, eax                        ; a = the expression
    mov rdi, rbx
    mov esi, AST_STARRED
    xor edx, edx
    mov rcx, [rbp - POP_STAR]
    xor r9d, r9d
    call ast_make
    test rax, rax
    jz .fail
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rax
    call ast_end_here
    pop rax
    pop rax
.ann_plain:
    mov [rbp - POP_ANN], rax
.no_ann:
    ; A parameter ends at its name, or at its annotation; the default that
    ; may follow is not part of it, and this node is not made until after it
    ; has been parsed.
    mov eax, [rbx + Comp.tok_idx]
    mov [rbp - POP_END], rax
    test r12, 4
    jnz .build
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_EQUAL
    jne .build
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - POP_DEF], rax

.build:
    mov rdi, rbx
    mov esi, AST_ARG
    xor edx, edx
    mov rcx, [rbp - POP_LINE]
    mov r8, [rbp - POP_NAME]
    mov r9, [rbp - POP_ANN]
    call ast_make
    mov [rbp - POP_NODE], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - POP_DEF]
    mov [rax + AstNode.c], edx
    mov rdi, rbx
    mov rsi, [rbp - POP_NODE]
    mov edx, [rbp - POP_END]
    call ast_end_at
    mov rax, [rbp - POP_NODE]
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_one_param

;; ============================================================================
;; par_param_here(Comp *c) -> one parameter, annotations allowed only when the
;; list is not a lambda's.  par_params keeps the terminator in PP_CLOSE, and a
;; colon terminator means a lambda.
;; ============================================================================
DEF_FUNC_BARE_LOCAL par_param_here
    ; PP_CLOSE lives in the caller's frame; par_params passes it through rsi.
    jmp par_one_param
END_FUNC par_param_here

;; ============================================================================
;; ps_def - `def name(params) [-> ann]: body`
;;   .a = the name, .b = the AST_ARGUMENTS node, .clist = the body statements
;; ============================================================================
PDF_LINE  equ 16
PDF_NAME  equ 24
PDF_ARGS  equ 32
PDF_MARK  equ 40
PDF_NODE  equ 48
PDF_RET   equ 56          ; the return annotation, kept but never generated
PDF_TP    equ 64          ; the PEP 695 type parameters, likewise
PDF_ARROW equ 72          ; the `->`'s line and column, for "expected ':'"
PDF_FRAME equ 88          ; + 1 push = 96, 16-aligned
DEF_FUNC ps_def, PDF_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PDF_LINE], rcx
    mov rdi, rbx
    call par_advance                    ; `def`

    mov rdi, rbx
    call par_name_obj
    test rax, rax
    jz .fail
    mov [rbp - PDF_NAME], rax

    mov rdi, rbx
    lea rsi, [rbp - PDF_TP]
    call par_type_params
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov esi, TOK_LPAR
    CSTRING rdx, "expected '(' after the function name"
    call par_expect
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov esi, TOK_RPAR
    call par_params
    test rax, rax
    jz .fail
    mov [rbp - PDF_ARGS], rax
    mov rdi, rbx
    mov esi, TOK_RPAR
    CSTRING rdx, "invalid syntax"
    call par_expect
    test eax, eax
    jz .fail

    ; `.c` is the return annotation.  cg_annotations emits it under the name
    ; "return", sym_visit_defaults classifies the names in it -- both in the
    ; enclosing scope, where it is evaluated -- and `_ast` reports it as
    ; `returns`.
    mov qword [rbp - PDF_RET], 0
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_RARROW
    jne .suite
    ; `def f(x) -> : pass` -- CPython treats the whole `-> expr` as optional
    ; and, finding no expression, asks for the colon AT THE ARROW rather than
    ; blaming whatever followed it.
    mov rdi, rbx
    call par_peek
    mov ecx, [rax + Token.lineno]
    mov [rbp - PDF_ARROW], ecx
    mov ecx, [rax + Token.col]
    mov [rbp - PDF_ARROW + 4], ecx
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COLON
    jne .pdf_ann
    mov ecx, [rbp - PDF_ARROW]
    mov r8d, [rbp - PDF_ARROW + 4]
    mov r9d, ecx
    lea r10d, [r8d + 2]                 ; the arrow is two characters
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "expected ':'"
    call comp_error_span
    jmp .fail
.pdf_ann:
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PDF_RET], rax

.suite:
    ; The body is collected directly into the def's own child list.
    mov rdi, rbx
    call ast_mark
    mov [rbp - PDF_MARK], rax
    SUITE_FOR "function definition", dword [rbp - PDF_LINE]
    mov dword [rbx + Comp.allow_suite_tc], 2
    mov rdi, rbx
    mov esi, 1
    call par_suite_into
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov esi, AST_FUNCTIONDEF
    mov rdx, [rbp - PDF_LINE]
    mov rcx, [rbp - PDF_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - PDF_NODE], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PDF_NAME]
    mov [rax + AstNode.a], edx
    mov rdx, [rbp - PDF_ARGS]
    mov [rax + AstNode.b], edx
    mov rdx, [rbp - PDF_RET]
    mov [rax + AstNode.c], edx
    ; The type parameters go in the side table: every field is spoken for.
    mov rdi, rbx
    mov esi, [rbp - PDF_NODE]
    mov edx, [rbp - PDF_TP]
    call ast_set_typeparams
    mov rdi, rbx
    mov rsi, [rbp - PDF_NODE]
    call ast_claim_typecomment
    mov rax, [rbp - PDF_NODE]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_def

;; ============================================================================
;; par_suite_into(Comp *c) -> rax = 1 ok, 0 error
;; Like par_suite, but pushes the statements onto the caller's pending list
;; instead of wrapping them in a block node.
;; ============================================================================
PSI_HARD  equ 8
PSI_TC    equ 16
PSI_FRAME equ 24          ; + 1 push = 32, 16-aligned
DEF_FUNC par_suite_into, PSI_FRAME
    push rbx
    mov rbx, rdi
    mov eax, [rbx + Comp.allow_suite_tc]
    mov [rbp - PSI_TC], rax
    mov dword [rbx + Comp.allow_suite_tc], 0
    ; par_suite's two errors and its cut flag.
    mov [rbp - PSI_HARD], rsi
    call par_kind
    CSTRING rdx, "expected ':'"
    cmp qword [rbp - PSI_HARD], 0
    jne .psi_have_msg
    cmp eax, TOK_NEWLINE
    je .psi_have_msg
    cmp eax, TOK_ENDMARKER
    je .psi_have_msg
    CSTRING rdx, "invalid syntax"
.psi_have_msg:
    mov rdi, rbx
    mov esi, TOK_COLON
    call par_expect
    test eax, eax
    jz .fail
    ; Only `def` (PSI_TC == 2) accepts a type comment on its header/body.
    cmp qword [rbp - PSI_TC], 0
    je .psi_no_hdr_tc
    mov rdi, rbx
    call ast_park_typecomment
.psi_no_hdr_tc:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    je .block
    mov rdi, rbx
    call par_simple_stmts
    pop rbx
    leave
    ret
.block:
    mov rdi, rbx
    call par_advance
    ; For `def`, a `# type:` comment on its own line sits between NEWLINE and
    ; INDENT; having both an inline header comment and a body comment is an error.
    cmp qword [rbp - PSI_TC], 2
    jne .psi_check_indent
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_TYPE_COMMENT
    jne .psi_check_indent
    cmp dword [rbx + Comp.pending_tc], 0
    je .psi_park_body_tc
    mov rdi, rbx
    CSTRING rsi, "Cannot have two type comments on def"
    call par_syntax_error
    jmp .fail
.psi_park_body_tc:
    mov rdi, rbx
    call ast_park_typecomment
.psi_check_indent:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_INDENT
    je .have_indent
    mov rdi, rbx
    call psu_no_block
    jmp .fail
.have_indent:
    mov rdi, rbx
    call par_advance
.stmts:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_DEDENT
    je .close
    cmp eax, TOK_ENDMARKER
    je .close
    cmp eax, TOK_NEWLINE
    jne .one
    mov rdi, rbx
    call par_advance
    jmp .stmts
.one:
    mov rdi, rbx
    call par_statement_any
    test eax, eax
    jz .fail
    jmp .stmts
.close:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_ENDMARKER
    je .close_eof
    mov rdi, rbx
    call par_advance
    jmp .ok
.close_eof:
    test dword [rbx + Comp.comp_flags], PYCF_DONT_IMPLY_DEDENT
    jz .ok
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call par_syntax_error
    jmp .fail
.ok:
    mov eax, 1
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_suite_into

;; ============================================================================
;; ps_async(Comp *c) -> node   -- `async def`, `async for`, `async with`
;;
;; `async` only ever prefixes one of three statements, and each of the three
;; already has a parser.  So consume the keyword, run the ordinary parser, and
;; stamp subkind=1 on what comes back; every consumer of AST_FUNCTIONDEF,
;; AST_FOR and AST_WITH reads that one bit rather than a parallel node kind.
;; ============================================================================
PAS_LINE  equ 8           ; the `async` keyword's own position
PAS_FRAME equ 24          ; + 1 push = 32
DEF_FUNC ps_async, PAS_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - PAS_LINE], rcx
    mov rdi, rbx
    call par_advance                    ; `async`

    mov rdi, rbx
    call par_kind
    mov rdi, rbx
    cmp eax, TOK_DEF
    je .def
    cmp eax, TOK_FOR
    je .for
    cmp eax, TOK_WITH
    je .with

    mov rdi, rbx
    CSTRING rsi, "expected 'def', 'for' or 'with' after 'async'"
    call par_syntax_error
    xor eax, eax
    pop rbx
    leave
    ret

.def:
    call ps_def
    jmp .stamp
.for:
    call ps_for
    jmp .stamp
.with:
    call ps_with
.stamp:
    test rax, rax
    jz .done
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov byte [rax + AstNode.subkind], 1
    ; The statement begins at `async`, not at the `def`/`for`/`with` that the
    ; inner parser saw first.
    mov rcx, [rbp - PAS_LINE]
    mov [rax + AstNode.lineno], ecx
    shr rcx, 32
    mov [rax + AstNode.col], ecx
    add rsp, 8
    pop rax
.done:
    pop rbx
    leave
    ret
END_FUNC ps_async

;; ============================================================================
;; par_type_params(Comp *c, uint32_t *out) -> rax = 1 ok, 0 error
;;
;; PEP 695's `def f[T](...)`, `class C[T]:` and `type X[T] = ...`.
;;
;;   type_params: '[' type_param (',' type_param)* [','] ']'
;;   type_param:  NAME [':' expression] | '*' NAME | '**' NAME
;;
;; *out is an AST_TYPEPARAMS node, or 0 when there were no brackets.  The
;; parameters are parsed and then ignored by everything downstream: a type
;; parameter is visible only to annotations, and annotations are not evaluated
;; here at all -- op_make_function pops and discards them -- so there is
;; nothing for the names to be bound for.  What the tree says is the point:
;; this was a bracket-depth token skipper that interned nothing, so
;; `type X = int` was indistinguishable from `X = int` in the AST, and
;; `def f[1, +]()` was accepted.
;; ============================================================================
PTP_OUT   equ 8
PTP_MARK  equ 16
PTP_LINE  equ 24
PTP_NAME  equ 32
PTP_ILINE equ 40          ; where the item itself starts: the '*' or the name
PTP_N     equ 48          ; items so far, so that `[]` is rejected
PTP_A     equ 56          ; the name's node, across the bound's parse
PTP_FRAME equ 56          ; + 1 push = 64
DEF_FUNC_LOCAL par_type_params, PTP_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PTP_OUT], rsi
    mov qword [rsi], 0

    call par_kind
    cmp eax, TOK_LSQB
    jne .ptp_none
    cmp dword [rbx + Comp.feature_ver], 12
    jae .ptp_ver_ok
    mov rdi, rbx
    CSTRING rsi, "Type parameter lists are only supported in Python 3.12 and greater"
    call par_syntax_error
    jmp .ptp_fail
.ptp_ver_ok:

    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - PTP_LINE], rcx
    mov rdi, rbx
    call par_advance                    ; the '['

    mov rdi, rbx
    call ast_mark
    mov [rbp - PTP_MARK], rax
    mov qword [rbp - PTP_N], 0

.ptp_item:
    ; Each parameter carries its own position, and it is the '*' or the '**'
    ; that starts a starred one -- CPython's TypeVarTuple begins at the star.
    ; Taken before par_kind, which returns in the same register par_peek does.
    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - PTP_ILINE], rcx

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_RSQB
    je .ptp_maybe_close
    cmp eax, TOK_ENDMARKER
    je .ptp_unterminated
    cmp eax, TOK_NEWLINE
    je .ptp_unterminated

    ; `*Ts` and `**P` are the two starred forms; anything else is a plain name.
    mov qword [rbp - PTP_NAME], AST_TYPEVAR
    cmp eax, TOK_STAR
    je .ptp_star
    cmp eax, TOK_DOUBLESTAR
    je .ptp_doublestar
    jmp .ptp_name
.ptp_star:
    mov qword [rbp - PTP_NAME], AST_TYPEVARTUPLE
    mov rdi, rbx
    call par_advance
    jmp .ptp_name
.ptp_doublestar:
    mov qword [rbp - PTP_NAME], AST_PARAMSPEC
    mov rdi, rbx
    call par_advance

.ptp_name:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NAME
    jne .ptp_expected_name
    mov rdi, rbx
    call par_name_obj                   ; interns and advances
    test rax, rax
    jz .ptp_fail
    mov r8d, eax                        ; a = the name

    ; A bound belongs to a plain TypeVar only: `*Ts: int` or `**P: (a, b)` is
    ; a syntax error, distinguishing bound vs tuple constraints and the kind.
    mov rdi, rbx
    mov [rbp - PTP_A], r8
    call par_kind
    mov r8, [rbp - PTP_A]
    xor r9d, r9d                        ; no bound (par_kind clobbers r9)
    cmp eax, TOK_COLON
    jne .ptp_build
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    mov r8, [rbp - PTP_A]
    test rax, rax
    jz .ptp_fail
    mov r9d, eax                        ; b = the bound
    cmp qword [rbp - PTP_NAME], AST_TYPEVAR
    jne .ptp_bad_bound

.ptp_build:
    mov rdi, rbx
    mov rsi, [rbp - PTP_NAME]
    xor edx, edx
    mov rcx, [rbp - PTP_ILINE]
    call ast_make
    test rax, rax
    jz .ptp_fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    inc qword [rbp - PTP_N]

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .ptp_close
    mov rdi, rbx
    call par_advance
    jmp .ptp_item

.ptp_maybe_close:
    ; `[]` is not an empty list of parameters, it is a syntax error.
    cmp qword [rbp - PTP_N], 0
    je .ptp_expected_name

.ptp_close:
    mov rdi, rbx
    mov esi, TOK_RSQB
    CSTRING rdx, "'[' was never closed"
    call par_expect
    test eax, eax
    jz .ptp_fail

    mov rdi, rbx
    mov esi, AST_TYPEPARAMS
    mov rdx, [rbp - PTP_LINE]
    mov rcx, [rbp - PTP_MARK]
    call par_finish_list
    test rax, rax
    jz .ptp_fail
    mov rcx, [rbp - PTP_OUT]
    mov [rcx], rax
    mov eax, 1
    pop rbx
    leave
    ret

.ptp_expected_name:
    mov rdi, rbx
    CSTRING rsi, "expected a type parameter name"
    call par_syntax_error
    jmp .ptp_fail
.ptp_bad_bound:
    mov rdi, rbx
    mov esi, r9d
    call ast_at
    cmp byte [rax + AstNode.kind], AST_TUPLE
    je .ptp_bad_constraints
    CSTRING rsi, "cannot use bound with TypeVarTuple"
    cmp qword [rbp - PTP_NAME], AST_TYPEVARTUPLE
    je .ptp_emit_bad
    CSTRING rsi, "cannot use bound with ParamSpec"
    jmp .ptp_emit_bad
.ptp_bad_constraints:
    CSTRING rsi, "cannot use constraints with TypeVarTuple"
    cmp qword [rbp - PTP_NAME], AST_TYPEVARTUPLE
    je .ptp_emit_bad
    CSTRING rsi, "cannot use constraints with ParamSpec"
.ptp_emit_bad:
    mov rdi, rbx
    call par_syntax_error
    jmp .ptp_fail
.ptp_unterminated:
    mov rdi, rbx
    CSTRING rsi, "'[' was never closed"
    call par_syntax_error
.ptp_fail:
    xor eax, eax
    pop rbx
    leave
    ret

.ptp_none:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC par_type_params

;; ============================================================================
;; par_looks_like_type_alias(Comp *c) -> rax = 1 for a PEP 695 `type X = ...`
;; `type` is a soft keyword and also a builtin, so `type(x)`, `type = f` and
;; `type.mro` all have to keep working: the statement form is NAME NAME, or
;; NAME NAME '[', and nothing else is.
;; ============================================================================
DEF_FUNC_BARE par_looks_like_type_alias
    mov eax, [rdi + Comp.tok_idx]
    inc eax
    mov rdx, [rdi + Comp.tokens + Buf.len]
    cmp rax, rdx
    jae .no
    mov rcx, [rdi + Comp.tokens + Buf.data]
    mov rsi, rax
    imul rsi, rsi, Token_size
    movzx esi, word [rcx + rsi + Token.kind]
    cmp esi, TOK_NAME
    jne .no
    ; The token after the alias name settles it: '=' or a parameter list.
    inc rax
    cmp rax, rdx
    jae .no
    imul rax, rax, Token_size
    movzx eax, word [rcx + rax + Token.kind]
    cmp eax, TOK_EQUAL
    je .yes
    cmp eax, TOK_LSQB
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret
END_FUNC par_looks_like_type_alias

;; ============================================================================
;; ps_type_alias(Comp *c) -> node   -- `type X = V` and `type X[T] = V`
;;
;; Compiled as the assignment `X = V`.  CPython makes X a TypeAliasType whose
;; value is evaluated lazily; there is no such type here, and nothing that
;; would observe the difference, since annotations are never evaluated.  The
;; alias is the value, which is what code that reads it back expects.
;; ============================================================================
PTA_LINE  equ 8
PTA_NAME  equ 16
PTA_MARK  equ 24
PTA_VALUE equ 32
PTA_NODE  equ 40
PTA_TP    equ 48          ; the PEP 695 type parameters
PTA_NLINE equ 56          ; where the alias's own name starts
PTA_FRAME equ 72          ; + 1 push = 80
DEF_FUNC ps_type_alias, PTA_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PTA_LINE], rcx
    mov rdi, rbx
    call par_advance                    ; the soft keyword `type`

    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - PTA_NLINE], rcx
    mov rdi, rbx
    call par_name_obj
    test rax, rax
    jz .fail
    mov r8, rax
    mov rdi, rbx
    mov esi, AST_NAME
    mov edx, CTX_STORE
    mov rcx, [rbp - PTA_NLINE]
    xor r9d, r9d
    call ast_make
    test rax, rax
    jz .fail
    mov [rbp - PTA_NAME], rax

    mov rdi, rbx
    lea rsi, [rbp - PTA_TP]
    call par_type_params
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov esi, TOK_EQUAL
    CSTRING rdx, "expected '=' in a type alias"
    call par_expect
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PTA_VALUE], rax

    ; Emit a dedicated AST_TYPEALIAS node so the tree preserves the statement
    ; form and codegen can build a lazy TypeAliasType rather than an eager
    ; assignment.
    mov rdi, rbx
    mov esi, AST_TYPEALIAS
    xor edx, edx
    mov rcx, [rbp - PTA_LINE]
    mov r8d, [rbp - PTA_NAME]
    mov r9d, [rbp - PTA_VALUE]
    call ast_make
    test rax, rax
    jz .fail
    mov [rbp - PTA_NODE], rax
    mov rdi, rbx
    mov esi, eax
    mov edx, [rbp - PTA_TP]
    call ast_set_typeparams
    mov rax, [rbp - PTA_NODE]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_type_alias

;; ============================================================================
;; ps_class(rdi=Comp *c) -> rax = AST_CLASSDEF node, 0 error (`class C: body`)
;;   .a = the name, .b = an AST_CALL holding the bases and keywords,
;;   .clist = the body statements
;; ============================================================================
PC_LINE   equ 8
PC_NAME   equ 16
PC_BASES  equ 24
PC_MARK   equ 32
PC_NODE   equ 40
PC_PRIV   equ 48          ; Comp.private, saved across the body
PC_TP     equ 56          ; the PEP 695 type parameters
PC_FRAME  equ 72          ; + 1 push = 80
DEF_FUNC ps_class, PC_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PC_LINE], rcx
    mov rdi, rbx
    call par_advance                    ; `class`

    mov rdi, rbx
    call par_name_obj
    test rax, rax
    jz .fail
    mov [rbp - PC_NAME], rax
    mov qword [rbp - PC_BASES], 0

    ; Save Comp.private; non-generic and generic class bases keep enclosing
    ; mangling, and private type parameters of this class are selectively
    ; mangled after parsing type_params and bases (matching CPython ste_mangled_names).
    mov rax, [rbx + Comp.private]
    mov [rbp - PC_PRIV], rax

    mov rdi, rbx
    lea rsi, [rbp - PC_TP]
    call par_type_params
    test eax, eax
    jz .fail

    ; The base list is an argument list, keywords and all -- `class C(B,
    ; metaclass=M)` -- so it is parsed by the same code that parses a call.
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_LPAR
    jne .pc_mangle_tp
    mov rdi, rbx
    xor esi, esi                    ; a placeholder callee
    call in_call_public
    test rax, rax
    jz .fail
    mov [rbp - PC_BASES], rax

.pc_mangle_tp:
    cmp qword [rbp - PC_TP], 0
    je .body
    mov rdi, rbx
    mov rsi, [rbp - PC_TP]
    mov rdx, [rbp - PC_BASES]
    mov rcx, [rbp - PC_NAME]
    call par_mangle_class_tp
    test eax, eax
    jz .fail

.body:
    mov rdi, rbx
    call ast_mark
    mov [rbp - PC_MARK], rax

    ; Private names inside the body always mangle against this class.
    mov rdi, rbx
    mov rsi, [rbp - PC_NAME]
    extern ast_rawname_at
    call ast_rawname_at
    test eax, eax
    jnz .pc_body_idx
    mov eax, [rbp - PC_NAME]
.pc_body_idx:
    mov rdi, rbx
    mov esi, eax
    call ast_obj_at
    mov [rbx + Comp.private], rax

    SUITE_FOR "class definition", dword [rbp - PC_LINE]
    mov rdi, rbx
    xor esi, esi
    call par_suite_into
    push rax
    mov rax, [rbp - PC_PRIV]
    mov [rbx + Comp.private], rax
    pop rax
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov esi, AST_CLASSDEF
    mov rdx, [rbp - PC_LINE]
    mov rcx, [rbp - PC_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - PC_NODE], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PC_NAME]
    mov [rax + AstNode.a], edx
    mov rdx, [rbp - PC_BASES]
    mov [rax + AstNode.b], edx
    mov rdi, rbx
    mov esi, [rbp - PC_NODE]
    mov edx, [rbp - PC_TP]
    call ast_set_typeparams
    mov rax, [rbp - PC_NODE]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_class

;; ============================================================================
;; par_mangle_class_tp(rdi = Comp*, esi = tp_node, edx = bases_node,
;;                     ecx = class_name_obj_idx) -> eax = 1 ok, 0 err
;;
;; Selectively mangles private type parameters (`__T`) of a generic class
;; (`class Foo[__T, __U: __T](make_base(__T)):`) inside the type-parameter
;; declarations, their bounds, and the class bases — without mangling other
;; private names in bounds/bases (matching CPython's ste_mangled_names).
;; ============================================================================
PMCT_TP    equ 8
PMCT_BASES equ 16
PMCT_CLS   equ 24
PMCT_N     equ 32
PMCT_I     equ 40
PMCT_PRIV  equ 48
PMCT_RAW   equ 56
PMCT_MANG  equ 64
PMCT_FRAME equ 72           ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL par_mangle_class_tp, PMCT_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - PMCT_TP], rsi
    mov [rbp - PMCT_BASES], rdx

    ; Resolve unmangled class name PyStrObject* for mangling.
    mov esi, ecx
    push rcx
    sub rsp, 8
    call ast_rawname_at
    add rsp, 8
    pop rcx
    test eax, eax
    jz .pmct_cls_orig
    mov ecx, eax
.pmct_cls_orig:
    mov rdi, rbx
    mov esi, ecx
    call ast_obj_at
    mov [rbp - PMCT_CLS], rax

    mov rdi, rbx
    mov rsi, [rbp - PMCT_TP]
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PMCT_N], rcx
    mov qword [rbp - PMCT_I], 0

.pmct_loop:
    mov rcx, [rbp - PMCT_I]
    cmp rcx, [rbp - PMCT_N]
    jae .pmct_ok
    mov rdi, rbx
    mov rsi, [rbp - PMCT_TP]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - PMCT_I]
    mov rdi, rbx
    call ast_child
    mov r12d, eax                       ; param node
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov r13d, [rax + AstNode.a]         ; param name obj idx (current)

    ; Check if its raw name is a private identifier (`__foo`, not `__foo__`).
    mov rdi, rbx
    mov esi, r13d
    call ast_rawname_at
    test eax, eax
    jnz .pmct_have_raw_idx
    mov eax, r13d
.pmct_have_raw_idx:
    mov [rbp - PMCT_RAW], rax
    mov rdi, rbx
    mov esi, eax
    call ast_obj_at
    mov rcx, [rax + PyStrObject.ob_size]
    cmp rcx, 3
    jb .pmct_next
    cmp byte [rax + PyStrObject.data], '_'
    jne .pmct_next
    cmp byte [rax + PyStrObject.data + 1], '_'
    jne .pmct_next
    cmp byte [rax + PyStrObject.data + rcx - 1], '_'
    jne .pmct_do_mangle
    cmp byte [rax + PyStrObject.data + rcx - 2], '_'
    je .pmct_next                       ; dunder __foo__ is not mangled

.pmct_do_mangle:
    ; Compute mangled obj idx against this class using comp_name_obj.
    mov rdx, [rbx + Comp.private]
    mov [rbp - PMCT_PRIV], rdx
    mov rdx, [rbp - PMCT_CLS]
    mov [rbx + Comp.private], rdx
    lea rsi, [rax + PyStrObject.data]
    mov rdx, rcx
    mov rdi, rbx
    extern comp_name_obj
    call comp_name_obj
    mov rcx, [rbp - PMCT_PRIV]
    mov [rbx + Comp.private], rcx
    test rax, rax
    jz .pmct_fail
    mov [rbp - PMCT_MANG], rax

    ; Update the type-parameter node itself.
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov edx, [rbp - PMCT_MANG]
    mov [rax + AstNode.a], edx

    ; Rewrite matching AST_NAME nodes inside all type-param bounds and bases
    ; (match by interned PyStrObject* pointer, not obj_idx, since each token
    ; allocates a fresh Comp.objs slot).
    mov rdi, rbx
    mov esi, r13d
    call ast_obj_at
    mov r13, rax                        ; old PyStrObject*
    mov rdi, rbx
    mov esi, [rbp - PMCT_TP]
    mov rdx, r13
    mov ecx, [rbp - PMCT_MANG]
    call par_rewrite_ast_name
    mov esi, [rbp - PMCT_BASES]
    test esi, esi
    jz .pmct_next
    mov rdi, rbx
    mov rdx, r13
    mov ecx, [rbp - PMCT_MANG]
    call par_rewrite_ast_name

.pmct_next:
    inc qword [rbp - PMCT_I]
    jmp .pmct_loop
.pmct_ok:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
.pmct_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_mangle_class_tp

;; ============================================================================
;; par_rewrite_ast_name(rdi = Comp*, esi = node, edx = old_obj_idx,
;;                      ecx = new_obj_idx) -> void
;; Recursively replaces AST_NAME.a == old_obj_idx with new_obj_idx inside an
;; expression / type-param / bases subtree.
;; ============================================================================
PRAN_NODE equ 8
PRAN_OLD  equ 16
PRAN_NEW  equ 24
PRAN_I    equ 32
PRAN_N    equ 40
PRAN_FRAME equ 48           ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL par_rewrite_ast_name, PRAN_FRAME
    push rbx
    push r12
    test esi, esi
    jz .pran_ret
    mov rbx, rdi
    mov [rbp - PRAN_NODE], rsi
    mov [rbp - PRAN_OLD], rdx
    mov [rbp - PRAN_NEW], rcx

    call ast_at
    movzx r12d, byte [rax + AstNode.kind]
    cmp r12d, AST_NAME
    jne .pran_not_name
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .pran_ret
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rbp - PRAN_OLD]
    lea rsi, [rsi + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jnz .pran_ret
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov ecx, [rbp - PRAN_NEW]
    mov [rax + AstNode.a], ecx
    jmp .pran_ret

.pran_not_name:
    cmp r12d, AST_CONST
    je .pran_ret
    cmp r12d, AST_PARAMSPEC
    je .pran_ret
    cmp r12d, AST_TYPEVARTUPLE
    je .pran_ret
    cmp r12d, AST_TYPEVAR
    je .pran_b_only
    cmp r12d, AST_ATTRIBUTE
    je .pran_a_only
    cmp r12d, AST_KEYWORD
    je .pran_b_only
    cmp r12d, AST_ARG
    je .pran_bc_only
    cmp r12d, AST_ARGUMENTS
    je .pran_bc_and_clist
    cmp r12d, AST_COMPARE
    je .pran_compare

    ; Generic expression/container node: visit .a, .b, .c, and clist.
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .pran_g_b
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
.pran_g_b:
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .pran_g_c
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
.pran_g_c:
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov esi, [rax + AstNode.c]
    test esi, esi
    jz .pran_clist
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    jmp .pran_clist

.pran_a_only:
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    jmp .pran_ret

.pran_b_only:
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    jmp .pran_ret

.pran_bc_only:
    ; For AST_ARG, also mangle the parameter name in .a when it matches PRAN_OLD
    ; (e.g. `class Foo[__T](base(lambda __T=99: __T)):`).
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .pran_bc_b
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .pran_bc_b
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rbp - PRAN_OLD]
    lea rsi, [rsi + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jnz .pran_bc_b
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov ecx, [rbp - PRAN_NEW]
    mov [rax + AstNode.a], ecx
.pran_bc_b:
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov esi, [rax + AstNode.c]
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    jmp .pran_ret

.pran_bc_and_clist:
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov esi, [rax + AstNode.c]
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    jmp .pran_clist

.pran_compare:
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PRAN_N], rcx
    mov qword [rbp - PRAN_I], 0
.pran_cmp_loop:
    mov rcx, [rbp - PRAN_I]
    cmp rcx, [rbp - PRAN_N]
    jae .pran_ret
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - PRAN_I]
    shl edx, 1
    inc edx
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    inc qword [rbp - PRAN_I]
    jmp .pran_cmp_loop

.pran_clist:
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PRAN_N], rcx
    mov qword [rbp - PRAN_I], 0
.pran_cl_loop:
    mov rcx, [rbp - PRAN_I]
    cmp rcx, [rbp - PRAN_N]
    jae .pran_ret
    mov rdi, rbx
    mov esi, [rbp - PRAN_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - PRAN_I]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov rdx, [rbp - PRAN_OLD]
    mov ecx, [rbp - PRAN_NEW]
    call par_rewrite_ast_name
    inc qword [rbp - PRAN_I]
    jmp .pran_cl_loop

.pran_ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_rewrite_ast_name

;; ============================================================================
;; ps_decorated(rdi=Comp *c) -> rax = AST_DECORATED node, 0 error
;; One or more `@decorator` lines, then a def or class.
;;
;; The decorators are evaluated top to bottom and applied bottom to top, which
;; is why they are collected in order and the calls emitted in reverse.
;; ============================================================================
PDC_LINE  equ 8
PDC_MARK  equ 16
PDC_TARGET equ 24
PDC_NODE  equ 32
PDC_FRAME equ 40          ; + 1 push = 48
DEF_FUNC ps_decorated, PDC_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PDC_LINE], rcx

    mov rdi, rbx
    call ast_mark
    mov [rbp - PDC_MARK], rax
.loop:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_AT
    jne .target
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    mov esi, BP_NONE
    call par_expr
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rdi, rbx
    mov esi, TOK_NEWLINE
    CSTRING rdx, "expected a newline after the decorator"
    call par_expect
    test eax, eax
    jz .fail
.skip_blank:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    jne .loop
    mov rdi, rbx
    call par_advance
    jmp .skip_blank

.target:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_DEF
    je .have_target
    cmp eax, TOK_CLASS
    je .have_target
    ; `async def` is decoratable and `async for` / `async with` are not, so the
    ; one token of lookahead decides it here rather than after the statement is
    ; parsed -- the error then points at the `async`, not at the end of a loop.
    ; @wraps over an async def is how contextlib.py and a hundred other Lib/
    ; sites are written, and this rejected every one of them.
    cmp eax, TOK_ASYNC
    jne .bad_target
    mov rdi, rbx
    call par_peek_next
    cmp eax, TOK_DEF
    je .have_target
.bad_target:
    mov rdi, rbx
    CSTRING rsi, "expected 'def', 'class' or 'async def' after a decorator"
    call par_syntax_error
    jmp .fail
.have_target:
    mov rdi, rbx
    call par_statement
    test rax, rax
    jz .fail
    mov [rbp - PDC_TARGET], rax

    ; The decorated node carries the decorator list; the emitter applies them.
    mov rdi, rbx
    mov esi, AST_DECORATED
    mov rdx, [rbp - PDC_LINE]
    mov rcx, [rbp - PDC_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - PDC_NODE], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PDC_TARGET]
    mov [rax + AstNode.a], edx
    mov rax, [rbp - PDC_NODE]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_decorated

