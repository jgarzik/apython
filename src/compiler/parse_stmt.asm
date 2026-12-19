; parse_stmt.asm - Statement parsing
;
; Statements dispatch on their leading keyword through stmt_table; anything
; that is not a keyword falls through to the expression-or-assignment parser.
;
; Assignment is not decided by lookahead.  A target is parsed as an ordinary
; expression -- `a, b` and `a, b = t` are the same production until the `=`
; appears -- and then re-marked with ast_set_ctx, which is also where "cannot
; assign to a literal" is discovered: a node kind with no store form fails
; there.  Backtracking would work too, and CPython's PEG parser does exactly
; that, but this is smaller and gives a better message.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_at
extern ast_make
extern ast_end_here
extern ast_mark
extern ast_obj_at
extern ast_push
extern ast_set_ctx
extern exc_SyntaxError_type
extern comp_msg_start
extern comp_msg_cstr
extern ap_strcmp
extern ast_child
extern comp_error_node
extern str_type
extern par_bad_target
extern comp_msg_i64
extern comp_error_span
extern ast_take_typecomment
extern ast_park_typecomment
extern ast_claim_typecomment
extern exc_IndentationError_type
extern par_dotted_name

extern par_advance
extern par_expect
extern par_expr
extern par_finish_list
extern par_kind
extern par_peek
extern par_syntax_error
extern par_looks_like_match
extern par_soft_keyword_is
extern ps_match
extern ps_try
extern ps_with

extern ps_def
extern ps_async
extern par_looks_like_type_alias
extern ps_type_alias
extern ps_class
extern ps_decorated


BP_NONE equ 0
BP_COMPARE equ 12

; --- Named frame-layout constants ---
PM_MARK  equ 16
PM_LINE  equ 24
PM_FRAME equ 24          ; + 1 push = 32

section .text

;; ============================================================================
;; par_module(Comp *c) -> rax = the AST_MODULE node, 0 on error
;; ============================================================================
DEF_FUNC par_module, PM_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PM_LINE], rcx
    mov rdi, rbx
    call ast_mark
    mov [rbp - PM_MARK], rax

.loop:
    ; A `# type: ignore` on a line of its own is recorded and skipped wherever
    ; it appears -- including after the last statement, where par_statement is
    ; never reached again.
    mov rdi, rbx
    extern ast_take_typeignore
    call ast_take_typeignore
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_ENDMARKER
    je .done
    ; An INDENT where a statement should start is an indentation error, not a
    ; grammar one, and CPython says so: "unexpected indent", at the first
    ; non-blank column and running to the end of the line.
    cmp eax, TOK_INDENT
    je .bad_indent
    cmp eax, TOK_NEWLINE
    jne .stmt
    mov rdi, rbx
    call par_advance
    jmp .loop

.bad_indent:
    mov rdi, rbx
    call par_peek
    mov ecx, [rax + Token.lineno]
    mov r8d, [rax + Token.col]
    test r8d, r8d
    jz .bad_indent_col
    dec r8d                             ; CPython offset == indent width
.bad_indent_col:
    mov r9d, ecx
    mov r10d, -2                        ; CPython's end_offset here is -1
    mov rdi, rbx
    lea rsi, [rel exc_IndentationError_type]
    CSTRING rdx, "unexpected indent"
    call comp_error_span
    jmp .fail

.stmt:
    ; par_statement_any, not par_simple_stmts: a compound statement consumes
    ; its own suite and the DEDENT that ends it, so there is no NEWLINE left
    ; for the simple-statement path to demand.
    mov rdi, rbx
    call par_statement_any
    test eax, eax
    jz .fail
    jmp .loop

.done:
    mov rdi, rbx
    mov esi, AST_MODULE
    mov rdx, [rbp - PM_LINE]
    mov rcx, [rbp - PM_MARK]
    call par_finish_list
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_module

;; ============================================================================
;; ps_future_window(rdi = Comp*, esi = the statement just parsed) -> nothing
;;
;; Shuts the window a future statement may appear in.  It stays open across
;; the module docstring and across other future statements, and closes on
;; anything else -- CPython's rule, and it is checked per STATEMENT rather
;; than per line: `from __future__ import x; import y; from __future__ import
;; z` is three of them and the third is late.
;;
;; Comp.future_here is set by ps_note_future while the statement is being
;; parsed, and consumed here; the count of statements already seen is what
;; makes the docstring the FIRST one rather than any string expression.
;; ============================================================================
PID_COMP equ 8
PID_FRAME equ 16            ; + 1 push = 24... padded to 16 below
DEF_FUNC_LOCAL ps_future_window, 24
    push rbx
    mov rbx, rdi
    mov [rbp - PID_COMP], rsi           ; the statement node
    cmp dword [rbx + Comp.future_shut], 0
    jne .pid_out                        ; already shut
    ; EVERY statement counts, including a future one -- `from __future__
    ; import x` followed by a string followed by another future import is
    ; badsyntax_future10, and the string is not a docstring there.
    mov ecx, [rbx + Comp.future_nstmt]
    mov dword [rbx + Comp.future_nstmt], 1
    cmp dword [rbx + Comp.future_here], 0
    je .pid_check
    mov dword [rbx + Comp.future_here], 0
    jmp .pid_out                        ; a future statement keeps it open
.pid_check:
    test ecx, ecx
    jnz .pid_shut                       ; a docstring is only ever the first
    mov rdi, rbx
    mov esi, [rbp - PID_COMP]
    call ast_at
    test rax, rax
    jz .pid_shut
    cmp byte [rax + AstNode.kind], AST_EXPR_STMT
    jne .pid_shut
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_at
    test rax, rax
    jz .pid_shut
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .pid_shut
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .pid_shut
    V_TEST_PTR rax, rcx
    ja .pid_shut
    mov rcx, [rax + PyObject.ob_type]
    lea rax, [rel str_type]
    cmp rcx, rax
    je .pid_out                         ; a docstring; the window stays open
.pid_shut:
    mov dword [rbx + Comp.future_shut], 1
.pid_out:
    pop rbx
    leave
    ret
END_FUNC ps_future_window

;; ============================================================================
;; par_simple_stmts(Comp *c) -> rax = 1 ok, 0 error
;; One logical line: `stmt (';' stmt)* NEWLINE`, each pushed onto the pending
;; stack for whatever list is being built.
;; ============================================================================
PSS_STMT  equ 8
PSS_FRAME equ 16            ; + 1 push = 24... one word more to land right
DEF_FUNC par_simple_stmts, 24           ; + 1 push = 32, 16-aligned
    push rbx
    mov rbx, rdi
    mov qword [rbp - PSS_STMT], 0
.loop:
    ; Python's grammar forbids compound statements inside simple_stmts
    ; (after ';' or in a single-line suite after ':').
    mov rdi, rbx
    call par_is_compound_stmt
    test eax, eax
    jnz .bad_compound
    mov dword [rbx + Comp.future_here], 0
    mov rdi, rbx
    call par_statement
    test eax, eax
    jz .fail
    mov [rbp - PSS_STMT], rax
    mov rdi, rbx
    mov esi, eax
    call ps_future_window
    mov rdi, rbx
    mov rsi, [rbp - PSS_STMT]           ; reloaded: the call above clobbers rax
    call ast_push

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_SEMI
    jne .end_of_line
    mov rdi, rbx
    call par_advance
    ; A trailing semicolon is allowed: `x = 1;` ends the line.
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    je .end_of_line
    cmp eax, TOK_ENDMARKER
    je .ok
    jmp .loop

.end_of_line:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_ENDMARKER
    je .ok
    ; Python 2's print and exec are the one shape CPython guesses at:
    ; `print 'hi'` gets "Missing parentheses in call to 'print'. Did you mean
    ; print(...)?", spanning the whole line.  It is worth the special case
    ; because the statement is otherwise a bare name followed by nonsense,
    ; and the message a beginner needs is not "invalid syntax".
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    je .pss_have_newline
    mov rdi, rbx
    mov rsi, [rbp - PSS_STMT]
    call pss_py2_statement
    test eax, eax
    jnz .fail
.pss_have_newline:
    mov rdi, rbx
    mov esi, TOK_NEWLINE
    CSTRING rdx, "invalid syntax"
    call par_expect
    test eax, eax
    jz .fail
.ok:
    mov eax, 1
    pop rbx
    leave
    ret
.bad_compound:
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call par_syntax_error
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_simple_stmts

;; ============================================================================
;; pss_py2_statement(Comp *c, uint32_t stmt) -> rax = 1 when it reported a
;; Python 2 print or exec statement, 0 when this is not one
;;
;; `print 'hi'` parses as the bare name `print` and then stops, because a
;; string does not follow a name.  CPython recognises exactly that shape and
;; says what to do about it, spanning from the name to the end of the line.
;; ============================================================================
PPS_COMP  equ 8
PPS_STMT  equ 16
PPS_NAME  equ 24
PPS_TOK   equ 32
PPS_PEND  equ 40
PPS_MSG   equ 48            ; the message buffer
PPS_FRAME equ 56            ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL pss_py2_statement, PPS_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PPS_COMP], rdi
    mov [rbp - PPS_STMT], rsi
    test rsi, rsi
    jz .pps_no

    ; The statement has to be an expression statement holding a bare name.
    mov rdi, rbx
    mov rsi, [rbp - PPS_STMT]
    call ast_at
    cmp byte [rax + AstNode.kind], AST_EXPR_STMT
    jne .pps_no
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_at
    cmp byte [rax + AstNode.kind], AST_NAME
    jne .pps_no
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - PPS_NAME], rcx
    mov r8d, [rax + AstNode.col]
    mov [rbp - PPS_NAME + 4], r8d
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .pps_no
    mov rbx, rax

    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "print"
    call ap_strcmp
    test eax, eax
    jz .pps_report
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "exec"
    call ap_strcmp
    test eax, eax
    jnz .pps_no

.pps_report:
    ; Only suggest missing parentheses if the trailing tokens on the line form
    ; a valid expression list (otherwise `print {1:(foo.)}` must report the
    ; ordinary "invalid syntax", matching CPython).
    mov rdi, [rbp - PPS_COMP]
    mov eax, [rdi + Comp.tok_idx]
    mov [rbp - PPS_TOK], rax
    mov rax, [rdi + Comp.pending + Buf.len]
    mov [rbp - PPS_PEND], rax
    call par_exprlist_stmt
    mov rdi, [rbp - PPS_COMP]
    mov rcx, [rbp - PPS_PEND]
    mov [rdi + Comp.pending + Buf.len], rcx
    test rax, rax
    jz .pps_restore_no
    call par_kind
    cmp eax, TOK_NEWLINE
    je .pps_expr_ok
    cmp eax, TOK_SEMI
    je .pps_expr_ok
    cmp eax, TOK_ENDMARKER
    je .pps_expr_ok
    cmp eax, TOK_DEDENT
    je .pps_expr_ok
.pps_restore_no:
    mov rdi, [rbp - PPS_COMP]
    mov rax, [rbp - PPS_TOK]
    mov [rdi + Comp.tok_idx], eax
    mov dword [rdi + Comp.err + CompErr.set], 0
    jmp .pps_no
.pps_expr_ok:
    mov rdi, [rbp - PPS_COMP]
    mov rax, [rbp - PPS_TOK]
    mov [rdi + Comp.tok_idx], eax

    ; "Missing parentheses in call to 'print'. Did you mean print(...)?",
    ; from the name to the end of the line.
    call comp_msg_start
    mov [rbp - PPS_MSG], rax
    mov rdi, rax
    CSTRING rsi, "Missing parentheses in call to '"
    call comp_msg_cstr
    mov rdi, rax
    lea rsi, [rbx + PyStrObject.data]
    call comp_msg_cstr
    mov rdi, rax
    CSTRING rsi, "'. Did you mean "
    call comp_msg_cstr
    mov rdi, rax
    lea rsi, [rbx + PyStrObject.data]
    call comp_msg_cstr
    mov rdi, rax
    CSTRING rsi, "(...)?"
    call comp_msg_cstr
    mov rdx, [rbp - PPS_MSG]

    ; The span ends where the token that follows the name does, which for a
    ; whole `print 'hi'` is the end of the line.
    mov rdi, [rbp - PPS_COMP]
    call par_peek
    mov r9d, [rax + Token.lineno]
    mov r10d, [rax + Token.col]
    add r10d, [rax + Token.len]
    mov ecx, [rbp - PPS_NAME]
    mov r8d, [rbp - PPS_NAME + 4]
    mov rdi, [rbp - PPS_COMP]
    lea rsi, [rel exc_SyntaxError_type]
    call comp_error_span
    mov eax, 1
    pop rbx
    leave
    ret
.pps_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC pss_py2_statement

;; ============================================================================
;; par_statement(Comp *c) -> rax = a statement node, 0 on error
;; ============================================================================
DEF_FUNC par_statement, 8
    push rbx
    mov rbx, rdi
    ; A `# type: ignore` on a line of its own reaches statement position,
    ; where nothing else will take it: ast_take_typecomment collects one only
    ; when a statement precedes it.  CPython records it on the Module wherever
    ; it appears, so record it here and carry on to the real statement.
    call ast_take_typeignore
    mov rdi, rbx
    call par_kind
    ; `match` is a soft keyword, so it arrives as a NAME and cannot be in
    ; stmt_table: only its context tells it from a variable of the same name.
    cmp eax, TOK_NAME
    jne .not_soft
    mov rdi, rbx
    call par_looks_like_match
    test eax, eax
    jz .maybe_alias
    mov rdi, rbx
    call ps_match
    pop rbx
    leave
    ret
.maybe_alias:
    ; `type` is a soft keyword as well as a builtin, so only the statement
    ; shape -- `type X =` or `type X[` -- is taken as one (Python 3.12+).
    cmp dword [rbx + Comp.feature_ver], 12
    jb .as_expr
    mov rdi, rbx
    lea rsi, [rel ps_type_kw]
    mov edx, 4
    call par_soft_keyword_is
    test eax, eax
    jz .as_expr
    mov rdi, rbx
    call par_looks_like_type_alias
    test eax, eax
    jz .as_expr
    mov rdi, rbx
    call ps_type_alias
    pop rbx
    leave
    ret
.not_soft:
    cmp eax, TOK_COUNT
    jae .as_expr
    lea rcx, [rel stmt_table]
    mov rax, [rcx + rax*8]
    test rax, rax
    jz .as_expr
    mov rdi, rbx
    call rax
    pop rbx
    leave
    ret
.as_expr:
    mov rdi, rbx
    call par_expr_stmt
    pop rbx
    leave
    ret
END_FUNC par_statement

;; ============================================================================
;; par_expr_stmt(Comp *c) -> node
;;
;; An expression, an assignment, an augmented assignment or an annotated one --
;; decided by what follows the first expression rather than by lookahead.
;; ============================================================================
PE2_FIRST equ 16
PE2_LINE  equ 24
PE2_MARK  equ 32
PE2_OP    equ 40
PE2_NODE  equ 48
PE2_PAREN equ 56         ; 1 when the statement began with '(' -- see .annassign
PE2_BAD   equ 64         ; the target an assignment was refused for
PE2_TMP   equ 72         ; a temporary held across a call
PE2_FRAME equ 72         ; + 1 push = 80
DEF_FUNC_LOCAL par_expr_stmt, PE2_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PE2_LINE], rcx
    ; Whether the statement began with '(', which is the whole of what
    ; AnnAssign.simple asks -- see .annassign.
    xor ecx, ecx
    movzx edx, word [rax + Token.kind]
    cmp edx, TOK_LPAR
    sete cl
    mov [rbp - PE2_PAREN], rcx

    mov rdi, rbx
    call par_rhs              ; an expression, or a bare tuple
    test rax, rax
    jz .fail
    mov [rbp - PE2_FIRST], rax

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_EQUAL
    je .assign
    cmp eax, TOK_COLON
    je .annassign
    cmp eax, TOK_COLONEQUAL
    je .bad_walrus_stmt
    call par_augop
    cmp eax, -1
    jne .augassign

    ; A bare expression statement.
    mov rdi, rbx
    mov esi, AST_EXPR_STMT
    xor edx, edx
    mov rcx, [rbp - PE2_LINE]
    mov r8, [rbp - PE2_FIRST]
    xor r9d, r9d
    call ast_make
    pop rbx
    leave
    ret

.bad_walrus_stmt:
    ; At statement level, `a := 1` is plain "invalid syntax", while `(a, b) := 1`
    ; delegates to in_walrus so it reports "cannot use assignment expressions with ...".
    mov rdi, rbx
    mov rsi, [rbp - PE2_FIRST]
    call ast_at
    cmp byte [rax + AstNode.kind], AST_NAME
    je .expr_stmt_done
    mov rdi, rbx
    mov rsi, [rbp - PE2_FIRST]
    extern in_walrus
    call in_walrus
    jmp .fail
.expr_stmt_done:
    mov rdi, rbx
    mov esi, AST_EXPR_STMT
    xor edx, edx
    mov rcx, [rbp - PE2_LINE]
    mov r8, [rbp - PE2_FIRST]
    xor r9d, r9d
    call ast_make
    pop rbx
    leave
    ret

.assign:
    ; Every `=`-separated item but the last is a target; the last is the value.
    mov rdi, rbx
    call ast_mark
    mov [rbp - PE2_MARK], rax
    mov rdi, rbx
    mov rsi, [rbp - PE2_FIRST]
    call ast_push
.assign_loop:
    mov rdi, rbx
    call par_advance                    ; consume '='
    mov rdi, rbx
    call par_rhs
    test rax, rax
    jz .fail
    mov [rbp - PE2_FIRST], rax
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_EQUAL
    jne .assign_done
    mov rdi, rbx
    mov rsi, [rbp - PE2_FIRST]
    call ast_push
    jmp .assign_loop

.assign_done:
    ; Mark everything staged as a store target.
    mov rdi, rbx
    call ast_mark
    mov rcx, rax
    mov rdx, [rbp - PE2_MARK]
.mark_loop:
    cmp rdx, rcx
    jae .marked
    push rcx
    push rdx
    mov rax, [rbx + Comp.pending + Buf.data]
    mov esi, [rax + rdx*4]
    mov [rbp - PE2_BAD], rsi
    mov rdi, rbx
    mov edx, CTX_STORE
    call ast_set_ctx
    pop rdx
    pop rcx
    test eax, eax
    jz .bad_target
    inc rdx
    jmp .mark_loop
.marked:
    mov rdi, rbx
    mov esi, AST_ASSIGN
    mov rdx, [rbp - PE2_LINE]
    mov rcx, [rbp - PE2_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - PE2_NODE], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PE2_FIRST]
    mov [rax + AstNode.b], edx          ; the value
    ; `x = 1  # type: int`.  The comment token sits between the value and the
    ; NEWLINE, which is where the tokenizer found it.
    mov rdi, rbx
    mov rsi, [rbp - PE2_NODE]
    call ast_take_typecomment
    mov rax, [rbp - PE2_NODE]
    pop rbx
    leave
    ret

.augassign:
    mov [rbp - PE2_OP], rax
    mov rdi, rbx
    call par_advance                    ; consume the operator
    mov rdi, rbx
    mov rsi, [rbp - PE2_FIRST]
    mov [rbp - PE2_BAD], rsi
    mov edx, CTX_STORE
    call ast_set_ctx
    test eax, eax
    jz .bad_aug_ctx
    ; Only a single, simple target may be augmented: `a, b += 1` is illegal.
    mov rdi, rbx
    mov rsi, [rbp - PE2_FIRST]
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_NAME
    je .aug_ok
    cmp eax, AST_ATTRIBUTE
    je .aug_ok
    cmp eax, AST_SUBSCRIPT
    jne .bad_aug_target
.aug_ok:
    mov rdi, rbx
    call par_rhs
    test rax, rax
    jz .fail
    mov r9, rax
    mov rdi, rbx
    mov esi, AST_AUGASSIGN
    mov rdx, [rbp - PE2_OP]
    mov rcx, [rbp - PE2_LINE]
    mov r8, [rbp - PE2_FIRST]
    call ast_make
    pop rbx
    leave
    ret

.annassign:
    mov rdi, rbx
    call par_advance                    ; consume ':'
    mov rdi, rbx
    mov rsi, [rbp - PE2_FIRST]
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_NAME
    je .ann_target_ok
    cmp eax, AST_ATTRIBUTE
    je .ann_target_ok
    cmp eax, AST_SUBSCRIPT
    je .ann_target_ok
    cmp eax, AST_TUPLE
    je .ann_bad_tuple
    cmp eax, AST_LIST
    je .ann_bad_list
    cmp eax, AST_STARRED
    je .ann_bad_star
    jmp .ann_target_ok
.ann_bad_tuple:
    mov rdi, rbx
    mov esi, [rbp - PE2_FIRST]
    CSTRING rdx, "only single target (not tuple) can be annotated"
    call comp_error_node
    jmp .fail
.ann_bad_list:
    mov rdi, rbx
    mov esi, [rbp - PE2_FIRST]
    CSTRING rdx, "only single target (not list) can be annotated"
    call comp_error_node
    jmp .fail
.ann_target_ok:
    mov rdi, rbx
    mov rsi, [rbp - PE2_FIRST]
    mov [rbp - PE2_BAD], rsi
    mov edx, CTX_STORE
    call ast_set_ctx
    test eax, eax
    jz .bad_target
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_STAR
    je .ann_bad_star
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr                       ; the annotation
    test rax, rax
    jz .fail
    mov [rbp - PE2_OP], rax

    ; subkind = 1 means "the target was parenthesised", which is CPython's
    ; AnnAssign.simple = 0.  `(x): int` and `x: int` produce the identical
    ; Name node -- pf_group hands back the inner one untouched -- so the one
    ; bit has to come from the token stream, and the statement's first token
    ; is the whole answer.  It is not only ast.dump: `simple` is what decides
    ; whether the annotation is RECORDED, so `(x): int = 1` was writing
    ; __annotations__['x'] where CPython writes nothing.
    mov rdi, rbx
    mov esi, AST_ANNASSIGN
    mov rdx, [rbp - PE2_PAREN]
    mov rcx, [rbp - PE2_LINE]
    mov r8, [rbp - PE2_FIRST]
    mov r9, [rbp - PE2_OP]
    call ast_make
    mov [rbp - PE2_NODE], rax

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_EQUAL
    jne .ann_done
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_rhs
    test rax, rax
    jz .fail
    mov rdx, rax
    mov rdi, rbx
    mov rsi, [rbp - PE2_NODE]
    mov [rbp - PE2_TMP], rdx
    call ast_at
    mov rdx, [rbp - PE2_TMP]
    mov [rax + AstNode.c], edx
    ; The node was made before the value: its end is here, not at the
    ; annotation.
    mov rdi, rbx
    mov esi, [rbp - PE2_NODE]
    call ast_end_here
.ann_done:
    mov rax, [rbp - PE2_NODE]
    pop rbx
    leave
    ret
.ann_bad_star:
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call par_syntax_error
    jmp .fail

.bad_aug_ctx:
    mov rdi, rbx
    mov esi, [rbp - PE2_BAD]
    extern par_bad_augassign
    call par_bad_augassign
    jmp .fail
.bad_target:
    cmp qword [rbp - PE2_PAREN], 0
    jne .bad_target_generic
    mov rdi, rbx
    mov esi, [rbp - PE2_BAD]
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_YIELD
    je .bad_target_yield
    cmp eax, AST_YIELDFROM
    jne .bad_target_generic
.bad_target_yield:
    mov rdi, rbx
    mov esi, [rbp - PE2_BAD]
    CSTRING rdx, "assignment to yield expression not possible"
    call comp_error_node
    jmp .fail
.bad_target_generic:
    ; CPython names the kind of thing that cannot be a target, spans the
    ; target itself, and -- except for generator expressions -- suggests '=='.
    mov rdi, rbx
    mov esi, [rbp - PE2_BAD]
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    xor edx, edx
    cmp eax, AST_GENEXP
    je .btg_emit
    CSTRING rdx, " here. Maybe you meant '==' instead of '='?"
.btg_emit:
    mov rdi, rbx
    mov esi, [rbp - PE2_BAD]
    call par_bad_target
    jmp .fail
.bad_aug_target:
    mov rdi, rbx
    CSTRING rsi, "augmented assignment requires a single simple target"
    call par_syntax_error
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_expr_stmt

;; ============================================================================
;; par_rhs(Comp *c) -> node, or 0: a statement that is an expression, or what
;;   an assignment assigns, either of which can be a yield
;; ============================================================================
extern pf_yield
DEF_FUNC_LOCAL par_rhs, 8               ; + 1 push = 16
    push rbx
    mov rbx, rdi
    call par_kind
    mov rdi, rbx
    cmp eax, TOK_YIELD
    je .yield
    call par_exprlist_stmt
    pop rbx
    leave
    ret
.yield:
    call pf_yield
    pop rbx
    leave
    ret
END_FUNC par_rhs

;; ============================================================================
;; par_exprlist_stmt(Comp *c) -> node
;; An expression, or a bare comma-separated tuple: `a, b` and `x = 1, 2` both
;; need one, and neither has brackets to delimit it.  Unparenthesised `:=` is
;; forbidden here (Python's `star_expressions` grammar rule).
;; ============================================================================
DEF_FUNC_BARE_LOCAL par_exprlist_stmt
    mov esi, BP_WALRUS
    jmp par_exprlist_stmt_bp
END_FUNC par_exprlist_stmt

;; ============================================================================
;; par_exprlist_named(Comp *c) -> node
;; Like par_exprlist_stmt, but allows unparenthesised `:=` (for `match` subject).
;; ============================================================================
DEF_FUNC_BARE par_exprlist_named
    xor esi, esi                        ; BP_NONE
    jmp par_exprlist_stmt_bp
END_FUNC par_exprlist_named

;; ============================================================================
;; par_exprlist_stmt_bp(Comp *c, int min_bp) -> node
;; Shared core for par_exprlist_stmt and par_exprlist_named.
;; ============================================================================
PX2_FIRST equ 16
PX2_LINE  equ 24
PX2_MARK  equ 32
PX2_BP    equ 40
PX2_FRAME equ 40         ; + 1 push = 48
DEF_FUNC_LOCAL par_exprlist_stmt_bp, PX2_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PX2_BP], rsi
    call par_peek
    TOK_POS rax
    mov [rbp - PX2_LINE], rcx

    mov rdi, rbx
    mov rsi, [rbp - PX2_BP]
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PX2_FIRST], rax

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .single

    mov rdi, rbx
    call ast_mark
    mov [rbp - PX2_MARK], rax
    mov rdi, rbx
    mov rsi, [rbp - PX2_FIRST]
    call ast_push
.tuple_loop:
    mov rdi, rbx
    call par_advance                    ; consume ','
    mov rdi, rbx
    call par_kind
    ; A trailing comma ends the tuple: `x = 1,` is a one-tuple.
    cmp eax, TOK_NEWLINE
    je .tuple_done
    cmp eax, TOK_ENDMARKER
    je .tuple_done
    cmp eax, TOK_EQUAL
    je .tuple_done
    cmp eax, TOK_SEMI
    je .tuple_done
    cmp eax, TOK_COLON
    je .tuple_done
    cmp eax, TOK_RPAR
    je .tuple_done
    mov rdi, rbx
    mov rsi, [rbp - PX2_BP]
    call par_expr
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    je .tuple_loop
.tuple_done:
    mov rdi, rbx
    mov esi, AST_TUPLE
    mov rdx, [rbp - PX2_LINE]
    mov rcx, [rbp - PX2_MARK]
    call par_finish_list
    pop rbx
    leave
    ret

.single:
    mov rax, [rbp - PX2_FIRST]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_exprlist_stmt_bp

;; ============================================================================
;; par_augop(Comp *c) -> eax = the NB_INPLACE_* code, or -1
;; Does not consume the token.
;; ============================================================================
DEF_FUNC_LOCAL par_augop, 8
    push rbx
    mov rbx, rdi
    call par_kind
    cmp eax, TOK_ATEQUAL
    jne .scan_start
    cmp dword [rbx + Comp.feature_ver], 5
    jb .none
.scan_start:
    lea rcx, [rel augop_table]
    xor edx, edx
.scan:
    mov r8d, [rcx + rdx*8]
    cmp r8d, -1
    je .none
    cmp r8d, eax
    je .found
    inc rdx
    jmp .scan
.found:
    mov eax, [rcx + rdx*8 + 4]
    pop rbx
    leave
    ret
.none:
    mov eax, -1
    pop rbx
    leave
    ret
END_FUNC par_augop

;; ============================================================================
;; Keyword statement parsers.  Each is entered with its keyword current and
;; returns a node, or 0 with an error recorded.
;; ============================================================================

PK_LINE  equ 16
PK_A     equ 24
PK_B     equ 32
PK_MARK  equ 40
PK_NODE  equ 48
PK_ALINE equ 56          ; where one alias starts, which is not where the
                         ; statement does
PK_TMP   equ 64          ; a temporary held across a call (both frames)
PK_FRAME equ 72          ; + 1 push = 80, 16-byte aligned
PK2_FRAME equ 64         ; + 2 pushes = 80, 16-byte aligned; for the handlers
                         ; that save r12

;; ps_simple(rdi=Comp *c) -> rax = node (pass/break/continue)
DEF_FUNC_LOCAL ps_simple, PK_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PK_LINE], rcx
    movzx eax, word [rax + Token.kind]
    mov esi, AST_PASS
    cmp eax, TOK_BREAK
    jne .not_break
    mov esi, AST_BREAK
    jmp .have
.not_break:
    cmp eax, TOK_CONTINUE
    jne .have
    mov esi, AST_CONTINUE
.have:
    mov [rbp - PK_TMP], rsi
    mov rdi, rbx
    call par_advance
    mov rsi, [rbp - PK_TMP]
    mov rdi, rbx
    xor edx, edx
    mov rcx, [rbp - PK_LINE]
    xor r8d, r8d
    xor r9d, r9d
    call ast_make
    pop rbx
    leave
    ret
END_FUNC ps_simple

;; ps_del(rdi=Comp *c) -> rax = AST_DELETE node, 0 error (`del a, b[0], c.d`)
DEF_FUNC_LOCAL ps_del, PK_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PK_LINE], rcx
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call ast_mark
    mov [rbp - PK_MARK], rax
.loop:
    mov rdi, rbx
    mov esi, BP_NONE
    call par_expr
    test rax, rax
    jz .fail
    mov rsi, rax
    mov rdi, rbx
    mov edx, CTX_DEL
    mov [rbp - PK_TMP], rsi
    call ast_set_ctx
    mov rsi, [rbp - PK_TMP]
    test eax, eax
    jz .bad_target
    mov rdi, rbx
    call ast_push
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .done
    mov rdi, rbx
    call par_advance
    ; A trailing comma adds no target: `del y,` is Delete(targets=[Name('y')])
    ; in CPython -- one DELETE_NAME and no tuple -- and looping back into
    ; par_expr reported `invalid syntax`.  `del ,` and `del y, ,` still error,
    ; because this only fires after a target has been parsed.
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    je .done
    cmp eax, TOK_SEMI
    je .done
    cmp eax, TOK_ENDMARKER
    je .done
    jmp .loop
.done:
    mov rdi, rbx
    mov esi, AST_DELETE
    mov rdx, [rbp - PK_LINE]
    mov rcx, [rbp - PK_MARK]
    call par_finish_list
    pop rbx
    leave
    ret
.bad_target:
    ; rsi still holds the failed target node index popped right above.
    ; Unwrap tuple/list targets to locate the offending leaf element (`del (1, 2)`
    ; reports "cannot delete literal", not "cannot delete expression").
.bt_unwrap:
    mov [rbp - PK_NODE], rsi
    mov rdi, rbx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_TUPLE
    je .bt_seq
    cmp ecx, AST_LIST
    jne .bt_classify
.bt_seq:
    mov ecx, [rax + AstNode.nchild]
    test ecx, ecx
    jz .bt_classify
    mov [rbp - PK_B], rcx
    mov qword [rbp - PK_A], 0
.bt_seq_loop:
    mov rdx, [rbp - PK_A]
    cmp rdx, [rbp - PK_B]
    jae .bt_seq_done
    mov rdi, rbx
    mov rsi, [rbp - PK_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PK_A]
    mov rdi, rbx
    call ast_child
    mov rsi, rax
    push rsi
    push rsi                            ; 16-byte aligned
    mov rdi, rbx
    mov edx, CTX_DEL
    call ast_set_ctx
    pop rsi
    pop rdx
    test eax, eax
    jz .bt_unwrap
    inc qword [rbp - PK_A]
    jmp .bt_seq_loop
.bt_seq_done:
    mov rsi, [rbp - PK_NODE]
    mov rdi, rbx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
.bt_classify:
    cmp ecx, AST_CONST
    je .bt_literal
    cmp ecx, AST_CALL
    je .bt_call
    cmp ecx, AST_NAMEDEXPR
    je .bt_named
    cmp ecx, AST_STARRED
    je .bt_starred
    cmp ecx, AST_IFEXP
    je .bt_ifexp
    CSTRING rsi, "cannot delete expression"
    jmp .bt_report
.bt_starred:
    CSTRING rsi, "cannot delete starred"
    jmp .bt_report
.bt_ifexp:
    CSTRING rsi, "cannot delete conditional expression"
    jmp .bt_report
.bt_named:
    CSTRING rsi, "cannot delete named expression"
    jmp .bt_report
.bt_literal:
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    extern bool_true, bool_false, ellipsis_singleton
    call ast_obj_at
    LOAD_NONE rcx
    cmp rax, rcx
    je .bt_none
    CMP_SYM rax, bool_true
    je .bt_true
    CMP_SYM rax, bool_false
    je .bt_false
    CMP_SYM rax, ellipsis_singleton
    je .bt_ellipsis
    CSTRING rsi, "cannot delete literal"
    jmp .bt_report
.bt_none:
    CSTRING rsi, "cannot delete None"
    jmp .bt_report
.bt_true:
    CSTRING rsi, "cannot delete True"
    jmp .bt_report
.bt_false:
    CSTRING rsi, "cannot delete False"
    jmp .bt_report
.bt_ellipsis:
    CSTRING rsi, "cannot delete ellipsis"
    jmp .bt_report
.bt_call:
    CSTRING rsi, "cannot delete function call"
.bt_report:
    mov rdi, rbx
    call par_syntax_error
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_del

;; ps_scope(rdi=Comp *c) -> rax = AST_GLOBAL/NONLOCAL node, 0 error
DEF_FUNC_LOCAL ps_scope, PK2_FRAME
    push rbx
    push r12
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PK_LINE], rcx
    movzx eax, word [rax + Token.kind]
    mov r12d, AST_GLOBAL
    cmp eax, TOK_GLOBAL
    je .have
    mov r12d, AST_NONLOCAL
.have:
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call ast_mark
    mov [rbp - PK_MARK], rax
.loop:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NAME
    jne .need_name
    mov rdi, rbx
    call par_peek
    mov rsi, [rax + Token.start]
    mov edx, [rax + Token.len]
    ; Mangled, like every other identifier.  CPython mangles the DECLARATION
    ; too -- `global __v` inside a method of C is a declaration about _C__v --
    ; and interning it raw here bound a different name from the one every use
    ; of it resolved to, silently.
    mov rdi, rbx
    call comp_name_obj
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .done
    mov rdi, rbx
    call par_advance
    jmp .loop
.done:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - PK_LINE]
    mov rcx, [rbp - PK_MARK]
    call par_finish_list
    pop r12
    pop rbx
    leave
    ret
.need_name:
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call par_syntax_error
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC ps_scope

;; ps_assert(rdi=Comp *c) -> rax = AST_ASSERT node, 0 error (`assert t[, m]`)
DEF_FUNC_LOCAL ps_assert, PK_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PK_LINE], rcx
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PK_A], rax
    mov qword [rbp - PK_B], 0

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .build
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PK_B], rax
.build:
    mov rdi, rbx
    mov esi, AST_ASSERT
    xor edx, edx
    mov rcx, [rbp - PK_LINE]
    mov r8, [rbp - PK_A]
    mov r9, [rbp - PK_B]
    call ast_make
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_assert

;; ps_raise(rdi=Comp *c) -> rax = AST_RAISE node, 0 error (`raise [E [from F]]`)
DEF_FUNC_LOCAL ps_raise, PK_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PK_LINE], rcx
    mov rdi, rbx
    call par_advance
    mov qword [rbp - PK_A], 0
    mov qword [rbp - PK_B], 0

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    je .build
    cmp eax, TOK_SEMI
    je .build
    cmp eax, TOK_ENDMARKER
    je .build

    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PK_A], rax
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_FROM
    jne .build
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PK_B], rax
.build:
    mov rdi, rbx
    mov esi, AST_RAISE
    xor edx, edx
    mov rcx, [rbp - PK_LINE]
    mov r8, [rbp - PK_A]
    mov r9, [rbp - PK_B]
    call ast_make
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_raise

;; ============================================================================
;; par_bound_name(Comp *c, uint32_t dotted) -> rax = obj index of the name the
;;   import binds, or 0 on error.
;;
;; `import a.b` binds `a`, not `a.b`: the submodule is reached through the
;; attribute.  The head is mangled the way every other identifier in a class
;; body is -- CPython puts the raw dotted name in IMPORT_NAME and the mangled
;; head in STORE_NAME -- and here, with Comp.private still live, is the only
;; place that can do it.  By the time the symbol table runs, the class the
;; mangling depends on is gone.
;; ============================================================================
PBN_FRAME equ 24          ; + 1 push = 32
DEF_FUNC_LOCAL par_bound_name, PBN_FRAME
    push rbx
    mov rbx, rdi
    call ast_obj_at                     ; rax = the dotted PyStrObject*
    test rax, rax
    jz .fail
    mov rcx, [rax + PyStrObject.ob_size]
    lea rsi, [rax + PyStrObject.data]
    xor edx, edx
.scan:
    cmp rdx, rcx
    jae .have
    cmp byte [rsi + rdx], '.'
    je .have
    inc rdx
    jmp .scan
.have:
    mov rdi, rbx
    call comp_name_obj                  ; mangled, with the source name kept
    test rax, rax
    jz .fail
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_bound_name

;; ============================================================================
;; ============================================================================
;; par_name_obj(Comp *c) -> rax = obj index for the current NAME, 0 on error
;; ============================================================================
PNO_TMP equ 8
DEF_FUNC par_name_obj, 8
    push rbx
    mov rbx, rdi
    call par_kind
    cmp eax, TOK_NAME
    jne .bad
    mov rdi, rbx
    call par_peek
    mov rdi, rbx
    mov rsi, [rax + Token.start]
    mov edx, [rax + Token.len]
    extern comp_name_obj
    call comp_name_obj
    test rax, rax
    jz .fail
    mov [rbp - PNO_TMP], rax
    mov rdi, rbx
    call par_advance
    mov rax, [rbp - PNO_TMP]
    pop rbx
    leave
    ret
.bad:
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call par_syntax_error
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_name_obj

;; ps_import(rdi=Comp *c) -> rax = AST_IMPORT node, 0 error (`import a.b, c as d`)
DEF_FUNC_LOCAL ps_import, PK2_FRAME
    push rbx
    push r12
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PK_LINE], rcx
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call ast_mark
    mov [rbp - PK_MARK], rax
.loop:
    ; Each alias starts at its own name.  PK_LINE is the statement's, which
    ; is what `import` is at, and every alias in `import a, b` would take it.
    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - PK_ALINE], rcx
    mov rdi, rbx
    call par_dotted_name
    test rax, rax
    jz .fail
    mov r12, rax
    mov qword [rbp - PK_B], 0
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_AS
    jne .make_alias
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_name_obj
    test rax, rax
    jz .fail
    mov [rbp - PK_B], rax
.make_alias:
    mov rdi, rbx
    mov esi, AST_ALIAS
    xor edx, edx
    mov rcx, [rbp - PK_ALINE]
    mov r8, r12
    mov r9, [rbp - PK_B]
    call ast_make
    mov [rbp - PK_NODE], rax
    ; The name this alias binds, decided here rather than in codegen: only the
    ; parser still knows the enclosing class, and mangling needs it.
    mov rdx, [rbp - PK_B]
    test rdx, rdx
    jnz .bound_is_as
    mov rdi, rbx
    mov rsi, r12
    call par_bound_name
    test rax, rax
    jz .fail
    mov rdx, rax
.bound_is_as:
    mov rdi, rbx
    mov rsi, [rbp - PK_NODE]
    mov [rbp - PK_TMP], rdx
    call ast_at
    mov rdx, [rbp - PK_TMP]
    mov [rax + AstNode.c], edx
    mov rdi, rbx
    mov rsi, [rbp - PK_NODE]
    call ast_push
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .check_from
    mov rdi, rbx
    call par_advance
    jmp .loop
.check_from:
    cmp eax, TOK_FROM
    jne .done
    mov rdi, rbx
    CSTRING rsi, "Did you mean to use 'from ... import ...' instead?"
    call par_syntax_error
    jmp .fail
.done:
    mov rdi, rbx
    mov esi, AST_IMPORT
    mov rdx, [rbp - PK_LINE]
    mov rcx, [rbp - PK_MARK]
    call par_finish_list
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
END_FUNC ps_import

;; ps_from(rdi=Comp *c) -> rax = AST_IMPORTFROM node, 0 error (`from ... import`)
PFR_LEVEL equ 64
PFR_MOD   equ 72
PFR_TMP   equ 80         ; a temporary held across a call
PFR_FRAME equ 80         ; + 2 pushes = 96
DEF_FUNC_LOCAL ps_from, PFR_FRAME
    push rbx
    push r12
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PK_LINE], rcx
    mov rdi, rbx
    call par_advance
    mov qword [rbp - PFR_LEVEL], 0
    mov qword [rbp - PFR_MOD], 0

    ; Leading dots are the relative-import level; `...` counts as three.
.dots:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_DOT
    je .one_dot
    cmp eax, TOK_ELLIPSIS
    je .three_dots
    jmp .after_dots
.one_dot:
    inc qword [rbp - PFR_LEVEL]
    mov rdi, rbx
    call par_advance
    jmp .dots
.three_dots:
    add qword [rbp - PFR_LEVEL], 3
    mov rdi, rbx
    call par_advance
    jmp .dots
.after_dots:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_IMPORT
    jne .module
    cmp qword [rbp - PFR_LEVEL], 0
    jne .no_module
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call par_syntax_error
    jmp .fail
.module:
    mov rdi, rbx
    call par_dotted_name
    test rax, rax
    jz .fail
    mov [rbp - PFR_MOD], rax
.no_module:
    mov rdi, rbx
    mov esi, TOK_IMPORT
    CSTRING rdx, "expected 'import'"
    call par_expect
    test eax, eax
    jz .fail

    mov rdi, rbx
    call ast_mark
    mov [rbp - PK_MARK], rax

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_STAR
    je .star_import

    ; An optional parenthesised list: from m import (a, b)
    xor r12d, r12d
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_LPAR
    jne .names
    mov r12d, 1
    mov rdi, rbx
    call par_advance
.names:
    ; As in ps_import: the alias starts at its own name, not at `from`.
    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - PK_ALINE], rcx
    mov rdi, rbx
    call par_name_obj
    test rax, rax
    jz .fail
    mov [rbp - PK_A], rax
    mov qword [rbp - PK_B], 0
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_AS
    jne .make_alias
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_name_obj
    test rax, rax
    jz .fail
    mov [rbp - PK_B], rax
.make_alias:
    mov rdi, rbx
    mov esi, AST_ALIAS
    xor edx, edx
    mov rcx, [rbp - PK_ALINE]
    mov r8, [rbp - PK_A]
    mov r9, [rbp - PK_B]
    call ast_make
    ; Both halves are already mangled by par_name_obj, so the bound name is
    ; just the asname when there is one and the imported name otherwise.
    mov [rbp - PFR_TMP], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PK_B]
    test rdx, rdx
    jnz .from_bound_as
    mov rdx, [rbp - PK_A]
.from_bound_as:
    mov [rax + AstNode.c], edx
    mov rax, [rbp - PFR_TMP]
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .close_names
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_RPAR
    je .close_names                     ; a trailing comma
    test r12d, r12d
    jnz .names
    cmp eax, TOK_NEWLINE
    je .trailing_comma
    cmp eax, TOK_ENDMARKER
    je .trailing_comma
    cmp eax, TOK_SEMI
    jne .names
.trailing_comma:
    mov rdi, rbx
    CSTRING rsi, "trailing comma not allowed without surrounding parentheses"
    call par_syntax_error
    jmp .fail
.close_names:
    test r12d, r12d
    jz .build
    mov rdi, rbx
    mov esi, TOK_RPAR
    CSTRING rdx, "'(' was never closed"
    call par_expect
    test eax, eax
    jz .fail
    jmp .build

.star_import:
    ; The alias is at the '*', not at `from` -- the same rule as a named one.
    mov rdi, rbx
    call par_peek
    TOK_POS rax
    mov [rbp - PK_ALINE], rcx
    mov rdi, rbx
    call par_advance
    ; A star import is an alias with no name at all; codegen recognises it by
    ; the empty child list plus the star flag.
    mov rdi, rbx
    mov esi, AST_ALIAS
    mov edx, 1                          ; subkind 1 marks the star form
    mov rcx, [rbp - PK_ALINE]
    xor r8d, r8d
    xor r9d, r9d
    call ast_make
    mov rdi, rbx
    mov rsi, rax
    call ast_push

.build:
    mov rdi, rbx
    mov esi, AST_IMPORTFROM
    mov rdx, [rbp - PK_LINE]
    mov rcx, [rbp - PK_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - PK_NODE], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PFR_MOD]
    mov [rax + AstNode.a], edx
    mov rdx, [rbp - PFR_LEVEL]
    mov [rax + AstNode.subkind], dl
    ; PEP 563: `from __future__ import annotations` changes how every
    ; annotation in the FILE is compiled, so it is recorded on the Comp the
    ; moment it is read.  A future import is an ordinary ImportFrom
    ; everywhere else, and still binds its names.
    mov rdi, rbx
    mov rsi, [rbp - PK_NODE]
    call ps_note_future
    mov rax, [rbp - PK_NODE]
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
END_FUNC ps_from

;; ============================================================================
;; ps_note_future(rdi = Comp*, rsi = an AST_IMPORTFROM node) -> nothing
;;
;; What `from __future__ import ...` means to the compiler.  Two things:
;;
;;   - `annotations` sets Comp.future_anno, which is PEP 563 and changes how
;;     every annotation in the file is compiled.  The other nine features are
;;     already the language's behaviour in 3.12, so naming one is a no-op --
;;     but naming something that is NOT one of the ten is a SyntaxError, and
;;     so is the star form, which has no feature name at all.  CPython's
;;     future.c refuses both, and this did neither: `from __future__ import *`
;;     compiled and bound whatever __all__ listed.
;;
;;   - barry_as_FLUFL sets a code flag inherited by later compile() calls.
;;     Lexing this source has already happened by the time we see the import.
;;
;; The level is checked too -- `from .__future__ import annotations` is a
;; relative import of a module that happens to be called that, and CPython
;; treats it as an ordinary one.
;; ============================================================================
PNF_COMP  equ 8
PNF_NODE  equ 16
PNF_I     equ 24
PNF_N     equ 32
PNF_NAME  equ 40            ; the feature name being checked
PNF_ALIAS equ 48            ; the AST_ALIAS node currently being checked
PNF_FRAME equ 56            ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL ps_note_future, PNF_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PNF_NODE], rsi

    mov rdi, rbx
    mov rsi, [rbp - PNF_NODE]
    call ast_at
    test rax, rax
    jz .pnf_done
    movzx ecx, byte [rax + AstNode.subkind]
    test ecx, ecx
    jnz .pnf_done                       ; a relative import, not __future__
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PNF_N], rcx
    mov ecx, [rax + AstNode.a]
    test ecx, ecx
    jz .pnf_done                        ; `from . import x` has no module
    mov rdi, rbx
    mov esi, ecx
    call ast_obj_at
    test rax, rax
    jz .pnf_done
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__future__"
    call ap_strcmp
    test eax, eax
    jnz .pnf_done

    ; It is one, whatever it names -- so the window stays open for the next
    ; statement, and a late one is refused before any name is looked at.
    mov dword [rbx + Comp.future_here], 1
    cmp dword [rbx + Comp.future_shut], 0
    jne .pnf_late

    mov qword [rbp - PNF_I], 0
.pnf_loop:
    mov rax, [rbp - PNF_I]
    cmp rax, [rbp - PNF_N]
    jae .pnf_done
    mov rdi, rbx
    mov rsi, [rbp - PNF_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PNF_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - PNF_ALIAS], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    test rax, rax
    jz .pnf_next
    mov ecx, [rax + AstNode.a]          ; the imported name
    test ecx, ecx
    jz .pnf_star                        ; `from __future__ import *`
    mov rdi, rbx
    mov esi, ecx
    call ast_obj_at
    test rax, rax
    jz .pnf_next
    mov [rbp - PNF_NAME], rax

    ; `braces` has had its own answer since 3.0 and is not "is not defined".
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "braces"
    call ap_strcmp
    test eax, eax
    jz .pnf_braces

    ; Every other name has to be one of the ten features.
    mov rax, [rbp - PNF_NAME]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel pnf_feature_names]
    call pnf_known
    test eax, eax
    jz .pnf_unknown

    mov rax, [rbp - PNF_NAME]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "annotations"
    call ap_strcmp
    test eax, eax
    jnz .pnf_barry
    mov dword [rbx + Comp.future_anno], 1
    jmp .pnf_next
.pnf_barry:
    mov rax, [rbp - PNF_NAME]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "barry_as_FLUFL"
    call ap_strcmp
    test eax, eax
    jnz .pnf_next
    mov dword [rbx + Comp.future_barry], CO_FUTURE_BARRY_AS_BDFL
.pnf_next:
    inc qword [rbp - PNF_I]
    jmp .pnf_loop
.pnf_done:
    pop rbx
    leave
    ret

.pnf_late:
    ; For codegen to refuse when it gets to it.
    mov rdi, rbx
    mov esi, [rbp - PNF_NODE]
    call ast_at
    mov dword [rax + AstNode.c], 1
    pop rbx
    leave
    ret

; CPython looks at the features when the whole file has parsed, and refuses
; them as its symbol table does.
.pnf_star:
    mov rdi, rbx
    mov dword [rbx + Comp.post_parse], COMP_SYMTAB
    mov esi, [rbp - PNF_ALIAS]
    CSTRING rdx, "future feature * is not defined"
    call comp_error_node
    pop rbx
    leave
    ret

.pnf_braces:
    ; CPython's own wording, and it has never been anything else.
    mov rdi, rbx
    mov dword [rbx + Comp.post_parse], COMP_SYMTAB
    mov esi, [rbp - PNF_ALIAS]
    CSTRING rdx, "not a chance"
    call comp_error_node
    pop rbx
    leave
    ret

.pnf_unknown:
    ; "future feature <name> is not defined", with the name in it.  The buffer
    ; is static because CompErr keeps the POINTER rather than a copy, so a
    ; stack one is freed before the message is ever read -- which showed as
    ; three bytes of stack garbage where the feature name belonged.
    TS_LEA rdi, ts_errbuf
    CSTRING rsi, "future feature "
    call pnf_append
    mov rdi, rax
    mov rax, [rbp - PNF_NAME]
    lea rsi, [rax + PyStrObject.data]
    call pnf_append
    mov rdi, rax
    CSTRING rsi, " is not defined"
    call pnf_append
    mov rdi, rbx
    mov dword [rbx + Comp.post_parse], COMP_SYMTAB
    mov esi, [rbp - PNF_ALIAS]
    TS_LEA rdx, ts_errbuf
    call comp_error_node
    pop rbx
    leave
    ret
END_FUNC ps_note_future

;; ============================================================================
;; pnf_known(rdi = a NUL-terminated name, rsi = a NUL-separated, NUL-NUL
;;           terminated list) -> eax = 1 when the name is in the list
;; ============================================================================
PNK_TMP equ 8
DEF_FUNC_LOCAL pnf_known, 8
    push rbx
    mov rbx, rdi
.pk_next:
    cmp byte [rsi], 0
    je .pk_no
    mov rdi, rbx
    mov [rbp - PNK_TMP], rsi
    call ap_strcmp
    mov rsi, [rbp - PNK_TMP]
    test eax, eax
    jz .pk_yes
    ; past this entry's NUL
.pk_skip:
    cmp byte [rsi], 0
    je .pk_skipped
    inc rsi
    jmp .pk_skip
.pk_skipped:
    inc rsi
    jmp .pk_next
.pk_yes:
    mov eax, 1
    pop rbx
    leave
    ret
.pk_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC pnf_known

;; ============================================================================
;; pnf_append(rdi = where to write, rsi = a C string) -> rax = the NUL
;; Bounded by pnf_buf's end; a feature name is an identifier and short, but
;; the bound is what keeps a long one from running past it.
;; ============================================================================
DEF_FUNC_LOCAL pnf_append
    mov rax, rdi
    TS_LEA rcx, ts_errbuf
    add rcx, PNF_BUFLEN - 1
.pa_loop:
    cmp rax, rcx
    jae .pa_done
    mov dl, [rsi]
    test dl, dl
    jz .pa_done
    mov [rax], dl
    inc rax
    inc rsi
    jmp .pa_loop
.pa_done:
    mov byte [rax], 0
    leave
    ret
END_FUNC pnf_append

section .bss
PNF_BUFLEN equ 128

section .rodata
; The ten, NUL-separated and NUL-NUL terminated.  CPython's __future__.py
; lists the same names in all_feature_names.
pnf_feature_names:
    db "nested_scopes", 0, "generators", 0, "division", 0
    db "absolute_import", 0, "with_statement", 0, "print_function", 0
    db "unicode_literals", 0, "barry_as_FLUFL", 0, "generator_stop", 0
    db "annotations", 0
    db 0
section .text



section .bss
; par_suite reads these, and the SUITE_FOR macros in compiler.inc write them
; -- which is any file with a compound statement in it, parse_try.asm included.
section .text

;; ============================================================================
;; psu_no_block(Comp *c) -> rax = 0, always
;;
;; "expected an indented block after <what> on line <n>", spanning the token
;; that turned up instead -- CPython covers the whole of it, not its first
;; character.
;; ============================================================================
PNB_COMP equ 8
PNB_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC psu_no_block, PNB_FRAME
    mov [rbp - PNB_COMP], rdi
    test dword [rdi + Comp.comp_flags], PYCF_ALLOW_INCOMPLETE_INPUT
    jz .pnb_normal
    ; Pending DEDENT tokens before EOF still represent incomplete input
    ; (e.g. a nested `else:` at the end of an interactive block).
    mov eax, [rdi + Comp.tok_idx]
    mov rdx, [rdi + Comp.tokens + Buf.data]
    mov rcx, [rdi + Comp.tokens + Buf.len]
.pnb_skip_dedent:
    cmp rax, rcx
    jae .pnb_incomplete
    mov r8, rax
    shl r8, TOKEN_SHIFT
    movzx r9d, word [rdx + r8 + Token.kind]
    cmp r9d, TOK_DEDENT
    jne .pnb_check_eof
    inc eax
    jmp .pnb_skip_dedent
.pnb_check_eof:
    cmp r9d, TOK_ENDMARKER
    jne .pnb_normal
.pnb_incomplete:
    mov rdi, [rbp - PNB_COMP]
    call par_peek
    mov ecx, [rax + Token.lineno]
    mov r8d, [rax + Token.col]
    mov r9d, ecx
    mov r10d, -1
    mov rdi, [rbp - PNB_COMP]
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "incomplete input"
    call comp_error_span
    xor eax, eax
    leave
    ret
.pnb_normal:
    mov rdi, [rbp - PNB_COMP]
    call comp_msg_start
    push rax
    sub rsp, 8
    mov rdi, rax
    CSTRING rsi, "expected an indented block"
    call comp_msg_cstr
    mov rcx, [rbp - PNB_COMP]
    cmp qword [rcx + Comp.psu_what], 0
    je .pnb_done
    mov rdi, rax
    CSTRING rsi, " after "
    call comp_msg_cstr
    mov rdi, rax
    mov rcx, [rbp - PNB_COMP]
    mov rsi, [rcx + Comp.psu_what]
    call comp_msg_cstr
    mov rdi, rax
    CSTRING rsi, " on line "
    call comp_msg_cstr
    mov rdi, rax
    mov rcx, [rbp - PNB_COMP]
    mov esi, [rcx + Comp.psu_line]
    call comp_msg_i64
.pnb_done:
    add rsp, 8
    pop rdx                     ; the message

    mov rdi, [rbp - PNB_COMP]
    push rdx
    sub rsp, 8
    call par_peek
    add rsp, 8
    pop rdx
    ; At EOF right after the header's newline (`class C(): \n`), CPython
    ; blames the end of the header line with end_offset = -1.
    cmp word [rax + Token.kind], TOK_ENDMARKER
    jne .pnb_tok
    mov rdi, [rbp - PNB_COMP]
    mov ecx, [rdi + Comp.tok_idx]
    test ecx, ecx
    jz .pnb_tok
    dec ecx
    shl rcx, TOKEN_SHIFT
    add rcx, [rdi + Comp.tokens + Buf.data]
    cmp word [rcx + Token.kind], TOK_NEWLINE
    jne .pnb_tok
    mov rax, rcx
    mov ecx, [rax + Token.lineno]
    mov r8d, [rax + Token.col]
    mov r9d, ecx
    mov r10d, -2                        ; end_offset = -1
    jmp .pnb_report
.pnb_tok:
    mov ecx, [rax + Token.lineno]
    mov r8d, [rax + Token.col]
    mov r9d, ecx
    mov r10d, [rax + Token.len]
    add r10d, r8d               ; the end of the token, not the next column
.pnb_report:
    mov rdi, [rbp - PNB_COMP]
    lea rsi, [rel exc_IndentationError_type]
    call comp_error_span
    xor eax, eax
    leave
    ret
END_FUNC psu_no_block

;; ============================================================================
;; par_suite(Comp *c) -> rax = an AST_BLOCK node, 0 on error
;;
;; Either `: stmt; stmt` on one line, or `: NEWLINE INDENT stmts DEDENT`.  The
;; block node exists so an empty `else` and a missing one stay distinguishable:
;; node 0 means there was no clause at all.
;; ============================================================================
PSU_MARK  equ 16
PSU_LINE  equ 24
PSU_HARD  equ 32          ; the caller is at a grammar cut
PSU_TC    equ 40          ; allow_suite_tc saved and cleared on entry
PSU_FRAME equ 56          ; + 1 push = 64, 16-aligned
DEF_FUNC par_suite, PSU_FRAME
    push rbx
    mov rbx, rdi
    mov eax, [rbx + Comp.allow_suite_tc]
    mov [rbp - PSU_TC], rax
    mov dword [rbx + Comp.allow_suite_tc], 0
    call par_peek
    TOK_POS rax
    mov [rbp - PSU_LINE], rcx

    ; A missing colon and a LEFTOVER token are different errors: `if 1\n` is
    ; "expected ':'", `if 1 2:` is plain "invalid syntax".  A NEWLINE is what
    ; separates the two.  esi = 1 says the caller is at a grammar CUT -- `try`
    ; and `def` commit to the colon -- and keeps the first message either way.
    mov [rbp - PSU_HARD], rsi
    mov rdi, rbx
    call par_kind
    CSTRING rdx, "expected ':'"
    cmp qword [rbp - PSU_HARD], 0
    jne .psu_have_msg
    cmp eax, TOK_NEWLINE
    je .psu_have_msg
    cmp eax, TOK_ENDMARKER
    je .psu_have_msg
    CSTRING rdx, "invalid syntax"
.psu_have_msg:
    mov rdi, rbx
    mov esi, TOK_COLON
    call par_expect
    test eax, eax
    jz .fail
    ; `for x in y:  # type: int` -- only for/with suites accept a type comment.
    cmp qword [rbp - PSU_TC], 0
    je .psu_no_tc
    mov rdi, rbx
    call ast_park_typecomment
.psu_no_tc:

    mov rdi, rbx
    call ast_mark
    mov [rbp - PSU_MARK], rax

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    je .block

    ; A one-line suite: `if x: a; b`
    mov rdi, rbx
    call par_simple_stmts
    test eax, eax
    jz .fail
    jmp .done

.block:
    mov rdi, rbx
    call par_advance                    ; the NEWLINE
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
    je .end_block
    cmp eax, TOK_ENDMARKER
    je .end_block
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
.end_block:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_ENDMARKER
    je .end_eof
    mov rdi, rbx
    call par_advance                    ; the DEDENT
    jmp .done
.end_eof:
    test dword [rbx + Comp.comp_flags], PYCF_DONT_IMPLY_DEDENT
    jz .done
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call par_syntax_error
    jmp .fail

.done:
    mov rdi, rbx
    mov esi, AST_BLOCK
    mov rdx, [rbp - PSU_LINE]
    mov rcx, [rbp - PSU_MARK]
    call par_finish_list
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_suite

;; ============================================================================
;; par_is_compound_stmt(Comp *c) -> eax = 1 if current token starts a compound
;; statement, 0 otherwise
;; ============================================================================
DEF_FUNC_LOCAL par_is_compound_stmt, 8
    push rbx
    mov rbx, rdi
    call par_kind
    cmp eax, TOK_IF
    je .yes
    cmp eax, TOK_WHILE
    je .yes
    cmp eax, TOK_FOR
    je .yes
    cmp eax, TOK_DEF
    je .yes
    cmp eax, TOK_TRY
    je .yes
    cmp eax, TOK_WITH
    je .yes
    cmp eax, TOK_CLASS
    je .yes
    cmp eax, TOK_AT
    je .yes
    cmp eax, TOK_ASYNC
    je .yes
    ; `match` is a soft keyword: an ordinary name everywhere else.
    cmp eax, TOK_NAME
    jne .no
    mov rdi, rbx
    call par_looks_like_match
    test eax, eax
    jnz .yes
.no:
    xor eax, eax
    pop rbx
    leave
    ret
.yes:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC par_is_compound_stmt

;; ============================================================================
;; par_statement_any(Comp *c) -> rax = 1 ok, 0 error
;; One statement, compound or simple, pushed onto the pending stack.  A
;; compound statement is a whole logical unit and consumes its own NEWLINEs; a
;; simple one is part of a `;`-separated line.
;; ============================================================================
DEF_FUNC par_statement_any, 8
    push rbx
    mov rbx, rdi
    call par_is_compound_stmt
    test eax, eax
    jnz .compound
.simple:
    mov rdi, rbx
    call par_simple_stmts
    pop rbx
    leave
    ret
.compound:
    ; A compound statement is never a future import and never a docstring, so
    ; it shuts the window -- before its body is parsed, which is what refuses
    ; one written inside a def at the top of a file.
    mov dword [rbx + Comp.future_shut], 1
    mov rdi, rbx
    call par_statement
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov eax, 1
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_statement_any

;; ============================================================================
;; ps_if(rdi=Comp *c) -> rax = AST_IF node, 0 error (`if` / `elif` / `else`)
;; An `elif` is parsed as an `if` nested inside the outer one's else block,
;; which is what makes a chain need no special handling in either the parser or
;; the code generator.  The chain is as long as COMP_MAX_DEPTH lets it be.
;; ============================================================================
PIF_LINE  equ 16
PIF_TEST  equ 24
PIF_BODY  equ 32
PIF_ELSE  equ 40
PIF_NODE  equ 48
PIF_MARK  equ 56
PIF_FRAME equ 56          ; + 1 push = 64
DEF_FUNC_LOCAL ps_if, PIF_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PIF_LINE], rcx
    mov rdi, rbx
    call par_advance                    ; `if` or `elif`

    mov rdi, rbx
    mov esi, BP_NONE
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PIF_TEST], rax

    SUITE_FOR "'if' statement", dword [rbp - PIF_LINE]
    mov rdi, rbx
    xor esi, esi
    call par_suite
    test rax, rax
    jz .fail
    mov [rbp - PIF_BODY], rax
    mov qword [rbp - PIF_ELSE], 0

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_ELIF
    je .elif
    cmp eax, TOK_ELSE
    jne .build

    SUITE_FOR_HERE "'else' statement"
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    xor esi, esi
    call par_suite
    test rax, rax
    jz .fail
    mov [rbp - PIF_ELSE], rax
    jmp .build

.elif:
    ; Wrap the nested `if` in a block so the else branch has a uniform shape.
    mov rdi, rbx
    call ast_mark
    mov [rbp - PIF_MARK], rax
    inc dword [rbx + Comp.depth]
    mov rdi, rbx
    extern par_depth_ok
    call par_depth_ok
    test eax, eax
    jz .too_deep
    mov rdi, rbx
    call ps_if
    dec dword [rbx + Comp.depth]
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rdi, rbx
    mov esi, AST_BLOCK
    mov rdx, [rbp - PIF_LINE]
    mov rcx, [rbp - PIF_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - PIF_ELSE], rax

.build:
    mov rdi, rbx
    mov esi, AST_IF
    xor edx, edx
    mov rcx, [rbp - PIF_LINE]
    mov r8, [rbp - PIF_TEST]
    mov r9, [rbp - PIF_ELSE]
    call ast_make
    mov [rbp - PIF_NODE], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PIF_BODY]
    mov [rax + AstNode.c], edx
    mov rax, [rbp - PIF_NODE]
    pop rbx
    leave
    ret
.too_deep:
    dec dword [rbx + Comp.depth]
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_if

;; ============================================================================
;; ps_while(rdi=Comp *c) -> rax = AST_WHILE node, 0 error (`while test: body`)
;; ============================================================================
DEF_FUNC_LOCAL ps_while, PIF_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PIF_LINE], rcx
    mov rdi, rbx
    call par_advance

    mov rdi, rbx
    mov esi, BP_NONE
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PIF_TEST], rax

    SUITE_FOR "'while' statement", dword [rbp - PIF_LINE]
    mov rdi, rbx
    xor esi, esi
    call par_suite
    test rax, rax
    jz .fail
    mov [rbp - PIF_BODY], rax
    mov qword [rbp - PIF_ELSE], 0

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_ELSE
    jne .build
    SUITE_FOR_HERE "'else' statement"
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    xor esi, esi
    call par_suite
    test rax, rax
    jz .fail
    mov [rbp - PIF_ELSE], rax

.build:
    mov rdi, rbx
    mov esi, AST_WHILE
    xor edx, edx
    mov rcx, [rbp - PIF_LINE]
    mov r8, [rbp - PIF_TEST]
    mov r9, [rbp - PIF_ELSE]
    call ast_make
    mov [rbp - PIF_NODE], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PIF_BODY]
    mov [rax + AstNode.c], edx
    mov rax, [rbp - PIF_NODE]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_while

;; ============================================================================
;; ps_for(rdi=Comp *c) -> rax = AST_FOR node, 0 error (`for t in it: body`)
;; The target is parsed as an expression and re-marked, exactly as an
;; assignment target is -- `for a, b in pairs` unpacks for the same reason
;; `a, b = pair` does.
;; ============================================================================
DEF_FUNC ps_for, PIF_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PIF_LINE], rcx
    mov rdi, rbx
    call par_advance

    mov rdi, rbx
    call par_for_target
    test rax, rax
    jz .fail
    mov [rbp - PIF_TEST], rax           ; the target

    mov rdi, rbx
    mov esi, TOK_IN
    CSTRING rdx, "expected 'in' after the loop target"
    call par_expect
    test eax, eax
    jz .fail

    mov rdi, rbx
    call par_exprlist_stmt              ; `for x in a, b` iterates the tuple
    test rax, rax
    jz .fail
    mov [rbp - PIF_NODE], rax           ; the iterable

    SUITE_FOR "'for' statement", dword [rbp - PIF_LINE]
    mov dword [rbx + Comp.allow_suite_tc], 1
    mov rdi, rbx
    xor esi, esi
    call par_suite
    test rax, rax
    jz .fail
    mov [rbp - PIF_BODY], rax
    mov qword [rbp - PIF_ELSE], 0

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_ELSE
    jne .build
    SUITE_FOR_HERE "'else' statement"
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    xor esi, esi
    call par_suite
    test rax, rax
    jz .fail
    mov [rbp - PIF_ELSE], rax

.build:
    mov rdi, rbx
    mov esi, AST_FOR
    xor edx, edx
    mov rcx, [rbp - PIF_LINE]
    mov r8, [rbp - PIF_TEST]            ; a = target
    mov r9, [rbp - PIF_NODE]            ; b = iterable
    call ast_make
    mov [rbp - PIF_MARK], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov rdx, [rbp - PIF_BODY]
    mov [rax + AstNode.c], edx          ; c = body block
    mov rdx, [rbp - PIF_ELSE]
    mov [rax + AstNode.clist], edx      ; clist doubles as the else block here
    mov rdi, rbx
    mov rsi, [rbp - PIF_MARK]
    call ast_claim_typecomment
    mov rax, [rbp - PIF_MARK]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_for

;; ============================================================================
;; par_for_target(Comp *c) -> node, marked for storing
;; Stops at `in`, which par_expr would otherwise take as a comparison.
;; ============================================================================
PFT_FIRST equ 16
PFT_LINE  equ 24
PFT_MARK  equ 32
PFT_FRAME equ 40          ; + 1 push = 48
DEF_FUNC par_for_target, PFT_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PFT_LINE], rcx

    mov rdi, rbx
    mov esi, BP_COMPARE                 ; above `in`, so the loop keyword ends it
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PFT_FIRST], rax

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .single

    mov rdi, rbx
    call ast_mark
    mov [rbp - PFT_MARK], rax
    mov rdi, rbx
    mov rsi, [rbp - PFT_FIRST]
    call ast_push
.loop:
    mov rdi, rbx
    call par_advance                    ; the comma
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_IN
    je .close
    mov rdi, rbx
    mov esi, BP_COMPARE
    call par_expr
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    je .loop
.close:
    mov rdi, rbx
    mov esi, AST_TUPLE
    mov rdx, [rbp - PFT_LINE]
    mov rcx, [rbp - PFT_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - PFT_FIRST], rax
.single:
    mov rdi, rbx
    mov rsi, [rbp - PFT_FIRST]
    mov edx, CTX_STORE
    call ast_set_ctx
    test eax, eax
    jz .bad
    mov rax, [rbp - PFT_FIRST]
    pop rbx
    leave
    ret
.bad:
    mov rdi, rbx
    mov esi, [rbp - PFT_FIRST]
    xor edx, edx
    call par_bad_target
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_for_target


;; ============================================================================
;; ps_return(rdi=Comp *c) -> rax = AST_RETURN node, 0 error (`return [value]`)
;; ============================================================================
DEF_FUNC_LOCAL ps_return, PK_FRAME
    push rbx
    mov rbx, rdi
    call par_peek
    TOK_POS rax
    mov [rbp - PK_LINE], rcx
    mov rdi, rbx
    call par_advance
    mov qword [rbp - PK_A], 0
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    je .build
    cmp eax, TOK_SEMI
    je .build
    cmp eax, TOK_ENDMARKER
    je .build
    cmp eax, TOK_DEDENT
    je .build
    mov rdi, rbx
    call par_exprlist_stmt
    test rax, rax
    jz .fail
    mov [rbp - PK_A], rax
.build:
    mov rdi, rbx
    mov esi, AST_RETURN
    xor edx, edx
    mov rcx, [rbp - PK_LINE]
    mov r8, [rbp - PK_A]
    xor r9d, r9d
    call ast_make
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ps_return




section .rodata

;; ============================================================================
;; stmt_table - leading token -> statement parser.  A zero entry means the
;; statement does not begin with a keyword, and falls through to the
;; expression-or-assignment parser.
;; ============================================================================
align 8
stmt_table:
    dq 0            ;  0 TOK_ENDMARKER
    dq 0            ;  1 TOK_NEWLINE
    dq 0            ;  2 TOK_INDENT
    dq 0            ;  3 TOK_DEDENT
    dq 0            ;  4 TOK_NAME
    dq 0            ;  5 TOK_NUMBER
    dq 0            ;  6 TOK_STRING
    dq 0            ;  7 TOK_FSTRING
    dq 0            ;  8 TOK_LPAR
    dq 0            ;  9 TOK_RPAR
    dq 0            ; 10 TOK_LSQB
    dq 0            ; 11 TOK_RSQB
    dq 0            ; 12 TOK_LBRACE
    dq 0            ; 13 TOK_RBRACE
    dq 0            ; 14 TOK_COLON
    dq 0            ; 15 TOK_COMMA
    dq 0            ; 16 TOK_SEMI
    dq 0            ; 17 TOK_DOT
    dq 0            ; 18 TOK_ELLIPSIS
    dq 0            ; 19 TOK_PLUS
    dq 0            ; 20 TOK_MINUS
    dq 0            ; 21 TOK_STAR
    dq 0            ; 22 TOK_DOUBLESTAR
    dq 0            ; 23 TOK_SLASH
    dq 0            ; 24 TOK_DOUBLESLASH
    dq 0            ; 25 TOK_PERCENT
    dq ps_decorated            ; 26 TOK_AT
    dq 0            ; 27 TOK_VBAR
    dq 0            ; 28 TOK_AMPER
    dq 0            ; 29 TOK_CIRCUMFLEX
    dq 0            ; 30 TOK_TILDE
    dq 0            ; 31 TOK_LEFTSHIFT
    dq 0            ; 32 TOK_RIGHTSHIFT
    dq 0            ; 33 TOK_LESS
    dq 0            ; 34 TOK_GREATER
    dq 0            ; 35 TOK_LESSEQUAL
    dq 0            ; 36 TOK_GREATEREQUAL
    dq 0            ; 37 TOK_EQEQUAL
    dq 0            ; 38 TOK_NOTEQUAL
    dq 0            ; 39 TOK_EQUAL
    dq 0            ; 40 TOK_COLONEQUAL
    dq 0            ; 41 TOK_RARROW
    dq 0            ; 42 TOK_PLUSEQUAL
    dq 0            ; 43 TOK_MINEQUAL
    dq 0            ; 44 TOK_STAREQUAL
    dq 0            ; 45 TOK_DOUBLESTAREQUAL
    dq 0            ; 46 TOK_SLASHEQUAL
    dq 0            ; 47 TOK_DOUBLESLASHEQUAL
    dq 0            ; 48 TOK_PERCENTEQUAL
    dq 0            ; 49 TOK_ATEQUAL
    dq 0            ; 50 TOK_VBAREQUAL
    dq 0            ; 51 TOK_AMPEREQUAL
    dq 0            ; 52 TOK_CIRCUMFLEXEQUAL
    dq 0            ; 53 TOK_LEFTSHIFTEQUAL
    dq 0            ; 54 TOK_RIGHTSHIFTEQUAL
    dq 0            ; 55 TOK_FALSE
    dq 0            ; 56 TOK_NONE
    dq 0            ; 57 TOK_TRUE
    dq 0            ; 58 TOK_AND
    dq 0            ; 59 TOK_AS
    dq ps_assert    ; 60 TOK_ASSERT
    dq ps_async                ; 61 TOK_ASYNC
    dq 0            ; 62 TOK_AWAIT
    dq ps_simple    ; 63 TOK_BREAK
    dq ps_class                ; 64 TOK_CLASS
    dq ps_simple    ; 65 TOK_CONTINUE
    dq ps_def                  ; 66 TOK_DEF
    dq ps_del       ; 67 TOK_DEL
    dq 0            ; 68 TOK_ELIF
    dq 0            ; 69 TOK_ELSE
    dq 0            ; 70 TOK_EXCEPT
    dq 0            ; 71 TOK_FINALLY
    dq ps_for                  ; 72 TOK_FOR
    dq ps_from      ; 73 TOK_FROM
    dq ps_scope     ; 74 TOK_GLOBAL
    dq ps_if                   ; 75 TOK_IF
    dq ps_import    ; 76 TOK_IMPORT
    dq 0            ; 77 TOK_IN
    dq 0            ; 78 TOK_IS
    dq 0            ; 79 TOK_LAMBDA
    dq ps_scope     ; 80 TOK_NONLOCAL
    dq 0            ; 81 TOK_NOT
    dq 0            ; 82 TOK_OR
    dq ps_simple    ; 83 TOK_PASS
    dq ps_raise     ; 84 TOK_RAISE
    dq ps_return               ; 85 TOK_RETURN
    dq ps_try                  ; 86 TOK_TRY
    dq ps_while                ; 87 TOK_WHILE
    dq ps_with                 ; 88 TOK_WITH
    dq 0            ; 89 TOK_YIELD
    dq 0            ; 90 TOK_TYPE_COMMENT
    dq 0            ; 91 TOK_TYPE_IGNORE
stmt_table_end:

;; The dispatch above bounds against TOK_COUNT, so the table has to have that
;; many rows -- and it did not: the two type-comment tokens were added to the
;; token set without rows here, so a `# type:` comment in statement position
;; read past the end and called whatever followed it.  Nothing catches a
;; short table at run time, so the assembler catches it here.
%if (stmt_table_end - stmt_table) / 8 != TOK_COUNT
    %error "stmt_table must have one row per token kind"
%endif

section .rodata

;; Augmented-assignment operators, paired with their BINARY_OP in-place codes.
align 8
augop_table:
    dd TOK_PLUSEQUAL,        NB_INPLACE_ADD
    dd TOK_MINEQUAL,         NB_INPLACE_SUBTRACT
    dd TOK_STAREQUAL,        NB_INPLACE_MULTIPLY
    dd TOK_SLASHEQUAL,       NB_INPLACE_TRUE_DIVIDE
    dd TOK_DOUBLESLASHEQUAL, NB_INPLACE_FLOOR_DIVIDE
    dd TOK_PERCENTEQUAL,     NB_INPLACE_REMAINDER
    dd TOK_DOUBLESTAREQUAL,  NB_INPLACE_POWER
    dd TOK_LEFTSHIFTEQUAL,   NB_INPLACE_LSHIFT
    dd TOK_RIGHTSHIFTEQUAL,  NB_INPLACE_RSHIFT
    dd TOK_AMPEREQUAL,       NB_INPLACE_AND
    dd TOK_VBAREQUAL,        NB_INPLACE_OR
    dd TOK_CIRCUMFLEXEQUAL,  NB_INPLACE_XOR
    dd TOK_ATEQUAL,          NB_INPLACE_MATRIX_MULTIPLY
    dd -1, 0

section .text

section .rodata
ps_type_kw: db "type", 0
