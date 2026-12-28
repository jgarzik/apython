; compile.asm - The compiler pipeline, every way into it, and how it fails
;
; Three entry points reach the same passes: code_from_path for `apython foo.py`
; and for importing a .py, and compile()/exec()/eval() for a string.
;
; A pass may not call raise_exception.  That tail-jumps into
; eval_exception_unwind, which calls fatal_error when there is no live frame --
; and the path entry point compiles before any frame exists.  So a failing pass
; records the error with comp_error and returns 0/NULL, the first error wins,
; and the driver turns it into a pending exception once every buffer has been
; freed.  The record side and the raise side are both here now, which is the
; only way to read that contract in one place.  A compiler that raised from
; inside the parser would strand every allocation the parse had made.
;
; The exception is the compile()/exec()/eval() builtins below: those are called
; from a running frame, so raising directly is correct there.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
%include "value.inc"
%include "errno.inc"
%include "compiler.inc"

PYCF_ALLOW_TOP_LEVEL_AWAIT equ 0x2000

extern str_intern_cstr
extern dict_get
extern dict_set
extern set_exception
extern ap_free
extern str_from_cstr_heap
extern ap_malloc
extern ap_memcpy
extern ap_memset
extern buf_free
extern buf_init
extern buf_push_u8
extern buf_reserve
extern exc_SyntaxError_type
extern ast_child
extern exc_IndentationError_type
extern obj_decref
extern comp_audit_compile

extern lex_run
extern sym_build
extern sym_finalize
extern sym_free_all
extern str_new_heap
extern str_intern_bytes
extern str_all_name_chars

extern asm_assemble
extern ast_obj
extern ast_at
extern comp_attach_location
extern comp_emit_warnings
extern comp_error
extern comp_failed
extern ast_obj_at
extern cg_const
extern cg_emit
extern cg_expr
extern cg_unit_free
extern cg_unit_init
extern exc_set_context
extern par_expect
extern par_expr
extern par_module
extern par_peek
extern ast_mark
extern ast_push
extern par_finish_list
extern cg_body
extern par_kind
extern par_advance

; --- Named frame-layout constants ---
CI_SRC   equ 16
CI_LEN   equ 24
CI_FILE  equ 32
CI_MODE  equ 40
CI_FRAME equ 40          ; + 1 push = 48

section .text

;; ============================================================================
;; comp_src_normalize(const char *src, int64_t len, int64_t *out_len)
;;   -> char * (owned), NUL-terminated with CODE-style tail padding
;;
;; Three normalizations, all of which the rest of the compiler then gets to
;; ignore:
;;   - a UTF-8 BOM is dropped;
;;   - CRLF and a lone CR both become LF, so the lexer has one line ending;
;;   - the buffer carries 8 trailing NUL bytes, because the keyword matcher
;;     reads 8 bytes at once and the operator matcher 4, either of which can
;;     start on the last byte of the source.
;; ============================================================================
SN_OUT   equ 8
SN_DST   equ 16
SN_FRAME equ 24          ; + 3 pushes = 48
DEF_FUNC_LOCAL comp_src_normalize, SN_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - SN_OUT], rdx
    mov rbx, rdi                        ; source
    mov r12, rsi                        ; length

    ; Drop a UTF-8 byte-order mark.
    cmp r12, 3
    jb .no_bom
    cmp byte [rbx], 0xef
    jne .no_bom
    cmp byte [rbx + 1], 0xbb
    jne .no_bom
    cmp byte [rbx + 2], 0xbf
    jne .no_bom
    add rbx, 3
    sub r12, 3
.no_bom:

    lea rdi, [r12 + 8]
    call ap_malloc
    mov [rbp - SN_DST], rax
    mov r13, rax                        ; write cursor

    xor ecx, ecx                        ; read index
.copy_loop:
    cmp rcx, r12
    jae .copy_done
    movzx eax, byte [rbx + rcx]
    cmp al, 13                          ; CR
    jne .copy_plain
    ; CRLF collapses to one LF; a lone CR becomes one LF.
    inc rcx
    cmp rcx, r12
    jae .emit_lf
    cmp byte [rbx + rcx], 10
    jne .emit_lf
    inc rcx
.emit_lf:
    mov byte [r13], 10
    inc r13
    jmp .copy_loop
.copy_plain:
    mov [r13], al
    inc r13
    inc rcx
    jmp .copy_loop
.copy_done:

    mov rax, r13
    sub rax, [rbp - SN_DST]
    mov rdx, [rbp - SN_OUT]
    mov [rdx], rax                      ; the normalized length

    mov rdi, r13                        ; zero the 8-byte tail
    xor esi, esi
    mov edx, 8
    call ap_memset

    mov rax, [rbp - SN_DST]
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_src_normalize

;; ============================================================================
;; comp_init(Comp *c, const char *src, int64_t len, PyStrObject *filename,
;;           int mode) -> nothing
;; The filename reference is borrowed; the caller outlives the compilation.
;; ============================================================================
DEF_FUNC comp_init, CI_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CI_SRC], rsi
    mov [rbp - CI_LEN], rdx
    mov [rbp - CI_FILE], rcx
    mov [rbp - CI_MODE], r8

    mov rdi, rbx
    xor esi, esi
    mov edx, Comp_size
    call ap_memset

    mov rdi, [rbp - CI_SRC]
    mov rsi, [rbp - CI_LEN]
    lea rdx, [rbx + Comp.srclen]
    call comp_src_normalize
    mov [rbx + Comp.src], rax

    mov rax, [rbp - CI_FILE]
    mov [rbx + Comp.filename], rax
    mov rax, [rbp - CI_MODE]
    mov [rbx + Comp.mode], eax

    lea rdi, [rbx + Comp.tokens]
    mov esi, Token_size
    call buf_init
    lea rdi, [rbx + Comp.nodes]
    mov esi, AstNode_size
    call buf_init
    lea rdi, [rbx + Comp.spans]
    mov esi, AstSpan_size
    call buf_init
    lea rdi, [rbx + Comp.children]
    mov esi, 4
    call buf_init
    lea rdi, [rbx + Comp.pending]
    mov esi, 4
    call buf_init
    lea rdi, [rbx + Comp.objs]
    mov esi, 8
    call buf_init
    lea rdi, [rbx + Comp.rawnames]
    mov esi, 4
    call buf_init
    lea rdi, [rbx + Comp.typeparams]
    mov esi, 4
    call buf_init
    lea rdi, [rbx + Comp.typecomments]
    mov esi, 4
    call buf_init
    lea rdi, [rbx + Comp.typeignores]
    mov esi, 4
    call buf_init
    mov dword [rbx + Comp.want_tc], 0
    mov dword [rbx + Comp.pending_tc], 0
    mov dword [rbx + Comp.tree_h], 0
    mov dword [rbx + Comp.want_ast], 0
    mov qword [rbx + Comp.const_cache], 0
    mov dword [rbx + Comp.feature_ver], 12
    mov dword [rbx + Comp.allow_suite_tc], 0
    lea rdi, [rbx + Comp.scopes]
    mov esi, Scope_size
    call buf_init

    ; Reserve node 0 as the null node, so a 0 index reads as "absent" without
    ; any call site needing a separate presence flag.  Its span goes with it:
    ; the two Bufs are indexed the same way and must stay in step.
    lea rdi, [rbx + Comp.nodes]
    mov esi, 1
    call buf_reserve
    mov rdi, rax
    xor esi, esi
    mov edx, AstNode_size
    call ap_memset
    lea rdi, [rbx + Comp.spans]
    mov esi, 1
    call buf_reserve
    mov dword [rax + AstSpan.end_lineno], -1
    mov dword [rax + AstSpan.end_col], -1
    ; And its type-parameter slot: typeparams is indexed by node number too,
    ; and ast_make only ever appends for a node it makes itself.
    lea rdi, [rbx + Comp.typeparams]
    mov esi, 1
    call buf_reserve
    mov dword [rax], 0
    lea rdi, [rbx + Comp.typecomments]
    mov esi, 1
    call buf_reserve
    mov dword [rax], 0

    ; Reserve objs[0] for the same reason.  Without it the first literal in a
    ; compilation gets index 0, and every caller that tests an object index for
    ; zero reads it as a failure -- which is exactly what `import sys` hit.
    lea rdi, [rbx + Comp.objs]
    mov esi, 1
    call buf_reserve
    mov qword [rax], 0
    ; rawnames is indexed by the same number and grows with objs in ast_obj,
    ; so slot 0 is reserved here too.
    lea rdi, [rbx + Comp.rawnames]
    mov esi, 1
    call buf_reserve
    mov dword [rax], 0

    pop rbx
    leave
    ret
END_FUNC comp_init

;; ============================================================================
;; comp_free(rdi = Comp *c) -> nothing
;; Releases everything a compilation allocated, on the success and failure
;; paths alike.  comp.objs holds every PyObject the front end builds, and
;; Comp.const_cache its own references to the constants that were merged.
;; ============================================================================
DEF_FUNC comp_free, 8
    push rbx
    push r12
    push r13
    mov rbx, rdi

    ; comp.objs holds Values, not pointers.  A small int and a float are
    ; immediates rather than heap objects, so releasing them has to go through
    ; DECREF_V -- which is NULL-safe and a no-op for anything that is not a
    ; pointer.  Using obj_decref here would treat the bits of 1.5 as an
    ; address.
    mov r12, [rbx + Comp.objs + Buf.data]
    mov r13, [rbx + Comp.objs + Buf.len]
.obj_loop:
    test r13, r13
    jz .objs_done
    dec r13
    mov rax, [r12 + r13*8]
    DECREF_V rax, rcx
    mov r12, [rbx + Comp.objs + Buf.data]   ; obj_dealloc clobbers caller-saved
    jmp .obj_loop
.objs_done:
    mov rdi, [rbx + Comp.const_cache]
    test rdi, rdi
    jz .no_const_cache
    mov qword [rbx + Comp.const_cache], 0
    call obj_decref
.no_const_cache:

    mov rdi, rbx
    call sym_free_all
    lea rdi, [rbx + Comp.scopes]
    call buf_free
    lea rdi, [rbx + Comp.objs]
    call buf_free
    lea rdi, [rbx + Comp.rawnames]
    call buf_free
    lea rdi, [rbx + Comp.typeparams]
    call buf_free
    lea rdi, [rbx + Comp.typecomments]
    call buf_free
    lea rdi, [rbx + Comp.typeignores]
    call buf_free
    lea rdi, [rbx + Comp.pending]
    call buf_free
    lea rdi, [rbx + Comp.spans]
    call buf_free
    lea rdi, [rbx + Comp.children]
    call buf_free
    lea rdi, [rbx + Comp.nodes]
    call buf_free
    lea rdi, [rbx + Comp.tokens]
    call buf_free

    mov rdi, [rbx + Comp.src]
    call ap_free
    mov qword [rbx + Comp.src], 0

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_free

;; ============================================================================
;; comp_intern(const char *s, int64_t len) -> rax = owned PyStrObject*
;;
;; Every identifier and string LITERAL the front end builds goes through here.
;; Keeping a single entry point ensures constants can be shared and that every
;; PyStrObject has both lengths populated via str_new_heap -- ob_size in bytes
;; and ob_length in code points -- so non-ASCII identifiers and literals get
;; the right len().
;;
;; It also dedups, through the process-wide intern table -- but only for a
;; string that LOOKS LIKE AN IDENTIFIER, every byte [A-Za-z0-9_].  That is
;; CPython's rule for a string constant and it is the guard rail: over-interning
;; is invisible inside one module and shows up as two modules' unrelated long
;; strings sharing an object.  `"hello"` is shared; `"hello world"` is not.
;;
;; Deduping matters here for a reason beyond memory.  `cg_name` dedups within
;; ONE CompUnit, by linear scan, so `__init__` and a sibling method held two
;; different objects for the same attribute name -- and `op_load_attr_instance`
;; guards its cache by pointer identity between `co_names[i]` and the key the
;; instance dict kept, which is the FIRST writer's.  So `self.x` read from a
;; method other than the one that wrote it failed the guard on every execution,
;; deopted and re-specialized forever.  A .pyc did not show it, because
;; marshal's FLAG_REF happened to share those strings; our own compiler's
;; output did, at about 47% on an attribute loop.
;; ============================================================================
CIN2_S     equ 8
CIN2_LEN   equ 16
CIN2_FRAME equ 16           ; + 0 pushes = 16-aligned at the calls
DEF_FUNC comp_intern, CIN2_FRAME
    mov [rbp - CIN2_S], rdi
    mov [rbp - CIN2_LEN], rsi
    call str_all_name_chars
    mov rdi, [rbp - CIN2_S]
    mov rsi, [rbp - CIN2_LEN]
    test eax, eax
    jz .ci_plain
    call str_intern_bytes
    leave
    ret
.ci_plain:
    call str_new_heap
    leave
    ret
END_FUNC comp_intern

;; ============================================================================
;; comp_intern_forced(const char *s, int64_t len) -> rax = owned PyStrObject*
;;
;; The same, without the identifier-shaped test: a NAME is interned whatever
;; it is written in, as CPython interns every identifier including a non-ASCII
;; one. Also used for identifiers supplied as AST objects.
;; ============================================================================
DEF_FUNC_BARE comp_intern_forced
    jmp str_intern_bytes
END_FUNC comp_intern_forced


;; comp_source_ident(rdi = source bytes, rsi = length) -> owned interned str
;; Fails: 0
;; The lexer already checked XID. Apply NFKC to non-ASCII NAME spellings
;; here, after token classification and before interning.
CSI_LEN equ 8
CSI_NORMALIZED equ 16
CSI_FRAME equ 24
DEF_FUNC comp_source_ident, CSI_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CSI_LEN], rsi
    call str_all_name_chars
    mov rdi, rbx
    mov rsi, [rbp - CSI_LEN]
    test eax, eax
    jz .normalize
    call str_intern_bytes
    jmp .out
.normalize:
    call str_new_heap
    mov rbx, rax
    mov rdi, rax
    extern udn_normalize_identifier
    call udn_normalize_identifier
    mov [rbp - CSI_NORMALIZED], rax
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - CSI_NORMALIZED]
    test rdi, rdi
    jz .failed
    extern str_intern_steal
    call str_intern_steal
    jmp .out
.failed:
    xor eax, eax
.out:
    pop rbx
    leave
    ret
END_FUNC comp_source_ident

;; comp_name_obj(Comp *c, const char *s, int64_t len) -> arena index or 0
;; Use the mangled name for compilation and retain the canonical unmangled
;; spelling for ast.parse when mangling changes it.
CNO_COMP  equ 8
CNO_NAME  equ 16
CNO_IDX   equ 24
CNO_FRAME equ 32
DEF_FUNC comp_name_obj, CNO_FRAME
    mov [rbp - CNO_COMP], rdi
    mov rdi, rsi
    mov rsi, rdx
    call comp_source_ident
    ERR_NULL .failed
    mov [rbp - CNO_NAME], rax

    mov rdi, [rbp - CNO_COMP]
    mov rsi, rax
    cmp qword [rdi + Comp.private], 0
    je .plain
    call comp_mangle_name
    test rax, rax
    jz .release
    mov rsi, rax
    mov rdi, [rbp - CNO_COMP]
    cmp rax, [rbp - CNO_NAME]
    je .plain
    call ast_obj
    mov [rbp - CNO_IDX], rax
    mov rdi, [rbp - CNO_COMP]
    mov rsi, [rbp - CNO_NAME]
    call ast_obj
    mov rcx, [rbp - CNO_COMP]
    mov rcx, [rcx + Comp.rawnames + Buf.data]
    mov rdx, [rbp - CNO_IDX]
    mov [rcx + rdx*4], eax
    mov rax, rdx
    leave
    ret
.plain:
    call ast_obj
    leave
    ret
.release:
    mov rdi, [rbp - CNO_NAME]
    call obj_decref
.failed:
    xor eax, eax
    leave
    ret
END_FUNC comp_name_obj

;; ============================================================================
;; comp_set_pending(rdi = Comp *c) -> nothing
;;
;; Turn the recorded error into a real exception object and make it the pending
;; one -- WITHOUT unwinding.  raise_exception would tail-jump into
;; eval_exception_unwind, which calls fatal_error when there is no interpreter
;; frame, and `./apython foo.py` compiles before any frame exists.  Setting
;; current_exception directly leaves the caller free to clean up and return
;; a failure the ordinary way.
;; ============================================================================
CSP_EXC   equ 16
CSP_FRAME equ 24
extern syn_explain
DEF_FUNC comp_set_pending, CSP_FRAME
    push rbx
    mov rbx, rdi
    cmp dword [rbx + Comp.err + CompErr.set], 0
    je .none
    call syn_explain            ; rdi = the Comp still

    ; A prebuilt exception (a format spec's bad escape) installs as-is.
    cmp qword [rbx + Comp.err + CompErr.u_exc], 0
    je .csp_build
    mov rdi, [rbx + Comp.err + CompErr.u_exc]
    extern exc_install
    call exc_install
    pop rbx
    leave
    ret
.csp_build:
    mov rdi, [rbx + Comp.err + CompErr.type]
    mov rsi, [rbx + Comp.err + CompErr.msg]
    extern comp_msg_exc
    call comp_msg_exc
    mov [rbp - CSP_EXC], rax

    ; A syntax error carries where it happened, in CPython's shape:
    ; args = (msg, (filename, lineno, offset, text)).  The traceback printer
    ; reads that tuple to produce the File/line/caret block, and str() reads it
    ; for the "(file, line N)" suffix; without it a syntax error is a bare
    ; message with nothing to locate it by.
    mov rdi, rbx
    mov rsi, rax
    call comp_attach_location

    ; Chain onto an active exception (pending or currently handled), as a raise would.
    mov rax, [rbp - CSP_EXC]
    mov rsi, [gs:ThreadState.current_exception]
    test rsi, rsi
    jz .check_handled
    mov rdi, rax
    call exc_set_context
    mov rdi, [gs:ThreadState.current_exception]
    call obj_decref
    mov rax, [rbp - CSP_EXC]
    jmp .no_prev
.check_handled:
    mov rsi, [gs:ThreadState.handled_exception]
    test rsi, rsi
    jz .no_prev
    mov rdi, rax
    call exc_set_context
    mov rax, [rbp - CSP_EXC]
.no_prev:
    mov [gs:ThreadState.current_exception], rax
.none:
    pop rbx
    leave
    ret
END_FUNC comp_set_pending

;; ============================================================================
;; per_star_check(Comp *c, uint32_t node) -> eax = 1 when the node is not a
;;     starred element, 0 after recording the SyntaxError that says it is
;;
;; eval's start symbol is `testlist` where a statement's is
;; `testlist_star_expr`, so `eval("*a")` and `eval("1, *a")` are syntax errors
;; while `exec` takes both.  CPython blames the star itself, one character
;; wide, which is what the node's own line and column are: par_starred_bp
;; takes them from the star token.
;; ============================================================================
DEF_FUNC_LOCAL per_star_check, 8        ; + 1 push = 16
    push rbx
    mov rbx, rdi
    call ast_at
    cmp byte [rax + AstNode.kind], AST_STARRED
    je .star
    mov eax, 1
    pop rbx
    leave
    ret
.star:
    mov ecx, [rax + AstNode.lineno]
    mov r8d, [rax + AstNode.col]
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "invalid syntax"
    call comp_error                     ; answers 0, which is our answer too
    pop rbx
    leave
    ret
END_FUNC per_star_check

;; ============================================================================
;; par_eval_root(Comp *c) -> rax = the root expression node, 0 on error
;; The `eval` start symbol: CPython's is `eval_input: testlist NEWLINE*
;; ENDMARKER`, and a testlist is COMMA-SEPARATED -- so `eval("1, 2")` is a
;; tuple, not a syntax error.  This called par_expr, which parses one `test`
;; and stops at the comma, and the ENDMARKER check below then refused the
;; rest; ast.literal_eval of any tuple went the same way.
;;
;; The loop is par_exprlist_stmt's, not a call to it, because the two start
;; symbols differ in one place: a statement's is `testlist_star_expr` and
;; takes `*a`, and eval's does not.  Calling it and rejecting starred children
;; afterwards cannot tell `eval("1, *a")`, which is an error, from
;; `eval("(*a,)")`, which is not -- both arrive as a tuple with a starred
;; child, and only the first one's star is at the top level.
;;
;; Trailing junk is still an error rather than being ignored, which is what
;; makes eval("1 2") a syntax error.
;; ============================================================================
PER_FIRST equ 8
PER_LINE  equ 16
PER_MARK  equ 24
PER_FRAME equ 32                ; + 2 pushes = 48
DEF_FUNC par_eval_root, PER_FRAME
    push rbx
    push r12
    mov rbx, rdi

    call par_peek
    TOK_POS rax
    mov [rbp - PER_LINE], rcx

    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov [rbp - PER_FIRST], rax
    mov rdi, rbx
    mov esi, eax
    call per_star_check
    test eax, eax
    jz .fail

    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .single

    mov rdi, rbx
    call ast_mark
    mov [rbp - PER_MARK], rax
    mov rdi, rbx
    mov rsi, [rbp - PER_FIRST]
    call ast_push
.tuple_loop:
    mov rdi, rbx
    call par_advance                    ; consume ','
    mov rdi, rbx
    call par_kind
    ; A trailing comma ends the tuple: eval("1,") is a one-tuple.
    cmp eax, TOK_NEWLINE
    je .tuple_done
    cmp eax, TOK_ENDMARKER
    je .tuple_done
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr
    test rax, rax
    jz .fail
    mov r12, rax
    mov rdi, rbx
    mov esi, eax
    call per_star_check
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    call ast_push
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    je .tuple_loop
.tuple_done:
    mov rdi, rbx
    mov esi, AST_TUPLE
    mov rdx, [rbp - PER_LINE]
    mov rcx, [rbp - PER_MARK]
    call par_finish_list
    test rax, rax
    jz .fail
    mov r12, rax
    jmp .skip_newlines

.single:
    mov r12, [rbp - PER_FIRST]

.skip_newlines:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    jne .at_end
    mov rdi, rbx
    call par_advance
    jmp .skip_newlines

.at_end:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_INDENT
    je .bad_indent
    mov rdi, rbx
    mov esi, TOK_ENDMARKER
    CSTRING rdx, "invalid syntax"
    call par_expect
    test eax, eax
    jz .fail
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.bad_indent:
    mov rdi, rbx
    call par_peek
    mov ecx, [rax + Token.lineno]
    mov r8d, [rax + Token.col]
    test r8d, r8d
    jz .bad_indent_col
    dec r8d
.bad_indent_col:
    mov r9d, ecx
    mov r10d, -2
    mov rdi, rbx
    lea rsi, [rel exc_IndentationError_type]
    CSTRING rdx, "unexpected indent"
    extern comp_error_span
    call comp_error_span
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_eval_root

;; ============================================================================
;; par_func_type_root(Comp *c) -> rax = an AST_FUNCTIONTYPE node, 0 on error
;;
;; The "func_type" start symbol: `(int, str) -> bool`, or `(...) -> bool` for
;; a signature whose arguments are not spelled out.  It is the type comment a
;; stub file carries, and the only mode whose grammar is not a subset of the
;; module's -- a bare `->` is not an expression anywhere else.
;; ============================================================================
PFT_MARK  equ 16
PFT_RET   equ 24
PFT_LINE  equ 32
PFT_FRAME equ 40            ; + 2 pushes = 56... one word more to land right
DEF_FUNC_LOCAL par_func_type_root, 48         ; + 2 pushes = 64, 16-aligned
    push rbx
    push r12
    mov rbx, rdi

    call par_peek
    TOK_POS rax
    mov [rbp - PFT_LINE], rcx

    mov rdi, rbx
    mov esi, TOK_LPAR
    CSTRING rdx, "invalid syntax"
    call par_expect
    test eax, eax
    jz .pft_fail

    mov rdi, rbx
    call ast_mark
    mov [rbp - PFT_MARK], rax

    ; `(...)` means "any arguments"; CPython answers an empty argtypes list
    ; with an Ellipsis constant in it, which ast.dump shows as [Constant(...)].
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_RPAR
    je .pft_args_done

    ; r12 = arg state: 0 = positional, 1 = saw *arg, 2 = saw **arg
    xor r12d, r12d
.pft_arg_loop:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_STAR
    je .pft_star
    cmp eax, TOK_DOUBLESTAR
    je .pft_dstar
    cmp r12, 2
    jae .pft_bad_order
    jmp .pft_parse_arg
.pft_star:
    cmp r12, 1
    jae .pft_bad_order
    mov r12d, 1
    mov rdi, rbx
    call par_advance
    jmp .pft_parse_arg
.pft_dstar:
    cmp r12, 2
    jae .pft_bad_order
    mov r12d, 2
    mov rdi, rbx
    call par_advance
.pft_parse_arg:
    mov rdi, rbx
    xor esi, esi                    ; BP_NONE
    call par_expr
    test rax, rax
    jz .pft_fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .pft_args_done
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_RPAR
    je .pft_args_done
    jmp .pft_arg_loop
.pft_bad_order:
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    extern par_syntax_error
    call par_syntax_error
    jmp .pft_fail

.pft_args_done:
    mov rdi, rbx
    mov esi, TOK_RPAR
    CSTRING rdx, "invalid syntax"
    call par_expect
    test eax, eax
    jz .pft_fail

    mov rdi, rbx
    mov esi, TOK_RARROW
    CSTRING rdx, "invalid syntax"
    call par_expect
    test eax, eax
    jz .pft_fail

    mov rdi, rbx
    xor esi, esi                    ; BP_NONE
    call par_expr
    test rax, rax
    jz .pft_fail
    mov [rbp - PFT_RET], rax

.pft_skip_newlines:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    jne .pft_at_end
    mov rdi, rbx
    call par_advance
    jmp .pft_skip_newlines

.pft_at_end:
    mov rdi, rbx
    mov esi, TOK_ENDMARKER
    CSTRING rdx, "invalid syntax"
    call par_expect
    test eax, eax
    jz .pft_fail

    mov rdi, rbx
    mov esi, AST_FUNCTIONTYPE
    mov rdx, [rbp - PFT_LINE]
    mov rcx, [rbp - PFT_MARK]
    call par_finish_list
    test rax, rax
    jz .pft_fail
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov edx, [rbp - PFT_RET]
    mov [rax + AstNode.a], edx          ; the return type
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.pft_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_func_type_root

;; ============================================================================
;; ============================================================================
;; compile_ast_raw(const char *src, i64 len, PyStrObject *filename, int mode,
;;                  int want_type_comments) -> rax = the raw tree, or 0 with
;;                  the exception already pending
;;
;; compile_source's sibling, stopping where the AST is complete.  It runs
;; comp_init, the lexer and the parser, hands the arena to ar_node, and then
;; tears the Comp down exactly as compile_source does -- so nothing about the
;; arena's lifetime changes: the tree ar_node builds is made of ordinary
;; Python objects that own themselves, and by the time this returns there is
;; no arena left to point into.
;;
;; No symbol table, no CompUnit, no codegen.  Those decide how names are
;; stored and what bytecode says it; neither is a question about the tree.
;; ============================================================================
CAR_SRC   equ 8
CAR_LEN   equ 16
CAR_FILE  equ 24
CAR_MODE  equ 32
CAR_ROOT  equ 40
CAR_TREE  equ 48
CAR_COMP  equ 56
CAR_WANTTC equ 64           ; PyCF_TYPE_COMMENTS
CAR_FV     equ 72           ; _feature_version minor (default 12)
CAR_TMP    equ 80           ; a temporary held across a call
CAR_FRAME  equ 88           ; + 1 push = 96, 16-byte aligned

global compile_ast_raw
DEF_FUNC compile_ast_raw, CAR_FRAME
    push rbx
    mov [rbp - CAR_SRC], rdi
    mov [rbp - CAR_LEN], rsi
    mov [rbp - CAR_FILE], rdx
    mov [rbp - CAR_MODE], rcx
    mov [rbp - CAR_WANTTC], r8
    mov [rbp - CAR_FV], r9
    mov qword [rbp - CAR_TREE], 0

    extern comp_check_nul_str
    call comp_check_nul_str
    ERR_NULL .car_nul_fail

    mov edi, Comp_size
    call ap_malloc
    mov rbx, rax
    mov [rbp - CAR_COMP], rax

    mov rdi, rbx
    mov rsi, [rbp - CAR_SRC]
    mov rdx, [rbp - CAR_LEN]
    mov rcx, [rbp - CAR_FILE]
    mov r8, [rbp - CAR_MODE]
    call comp_init
    mov rax, [rbp - CAR_WANTTC]
    mov [rbx + Comp.want_tc], eax
    mov dword [rbx + Comp.want_ast], 1
    mov rax, [rbp - CAR_FV]
    test eax, eax
    jle .car_fv_default
    mov [rbx + Comp.feature_ver], eax
.car_fv_default:
    mov rdi, rbx
    call comp_take_future

    mov rdi, rbx
    xor esi, esi                        ; the whole source
    xor edx, edx
    xor ecx, ecx
    call lex_run
    test eax, eax
    jz .car_failed

    cmp qword [rbp - CAR_MODE], CMODE_EVAL
    je .car_parse_eval
    cmp qword [rbp - CAR_MODE], CMODE_FUNC_TYPE
    je .car_parse_func_type
    mov rdi, rbx
    call par_module
    test rax, rax
    jz .car_failed
    ; "single" is exec with a different root: CPython's is Interactive, whose
    ; body is a statement list exactly as Module's is, so the node the parser
    ; already built only needs its kind changed.  Nothing compiles this tree,
    ; so the kind is never dispatched on.
    cmp qword [rbp - CAR_MODE], CMODE_SINGLE
    jne .car_parsed
    mov [rbp - CAR_TMP], rax
    mov rdi, rbx
    mov esi, eax
    call ast_at
    mov byte [rax + AstNode.kind], AST_INTERACTIVE
    mov rdi, rbx
    mov rsi, rax
    call par_single_check
    mov rax, [rbp - CAR_TMP]
    test eax, eax
    jz .car_failed
    jmp .car_parsed
.car_parse_func_type:
    mov rdi, rbx
    call par_func_type_root
    test rax, rax
    jz .car_failed
    jmp .car_parsed

.car_parse_eval:
    mov rdi, rbx
    call par_eval_root
    test rax, rax
    jz .car_failed
    ; par_eval_root answers the bare expression, because that is all codegen
    ; needs; CPython's `eval` mode root is an Expression around it, and
    ; AST_EXPRESSION exists for exactly this and had no producer.
    mov r8d, eax                    ; a = the expression
    mov rdi, rbx
    mov esi, AST_EXPRESSION
    xor edx, edx                    ; subkind
    mov ecx, 1                      ; lineno
    xor r9d, r9d                    ; b
    extern ast_make
    call ast_make
.car_parsed:
    test rax, rax
    jz .car_failed
    mov [rbp - CAR_ROOT], rax

    mov rdi, rbx
    mov esi, eax
    extern ar_node
    call ar_node
    mov [rbp - CAR_TREE], rax

.car_cleanup:
    ; Emit recorded SyntaxWarnings (matching compile_source), including when
    ; parsing failed with a SyntaxError after an earlier warning.
    cmp qword [rbp - CAR_TREE], 0
    je .car_warn_on_err
    mov rdi, rbx
    call comp_emit_warnings
    test eax, eax
    jnz .car_free
    mov rdi, [rbp - CAR_TREE]
    call obj_decref
    mov qword [rbp - CAR_TREE], 0
    jmp .car_free
.car_warn_on_err:
    cmp dword [rbx + Comp.warn_n], 0
    je .car_free
    call exc_fetch
    push rax
    sub rsp, 8
    mov rdi, rbx
    call comp_emit_warnings
    add rsp, 8
    pop rdi
    test eax, eax
    jz .car_drop_saved_err
    call exc_restore
    jmp .car_free
.car_drop_saved_err:
    test rdi, rdi
    jz .car_free
    call obj_decref
.car_free:
    mov rdi, rbx
    call comp_free
    mov rdi, rbx
    call ap_free
    mov rax, [rbp - CAR_TREE]
    pop rbx
    leave
    ret

.car_failed:
    mov rdi, rbx
    call comp_set_pending
    mov qword [rbp - CAR_TREE], 0
    jmp .car_cleanup
.car_nul_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC compile_ast_raw

;; PEP 563: whether the code that called compile(), exec() or eval() was
;; itself compiled under `from __future__ import annotations`.  CPython
;; inherits the future flags of the calling frame into a nested compile
;; unless dont_inherit says otherwise, so the three builtins read their
;; caller's co_flags and leave the answer here.  A global rather than a
;; parameter because compile_source has four callers that are not builtins --
;; `./apython foo.py` among them -- and none of them has a frame to inherit
;; from.  CONSUMED by the next compile, so it can never leak into one that
;; did not ask.  comp_inherit_future lives in ThreadState (src/include/threadstate.inc).
section .text


;; compile_source(const char *src, int64_t len, PyStrObject *filename, int mode)
;;   -> rax = PyCodeObject*, or 0 with the exception already pending
;; compile_source_ex(..., Value raw)
;;   -- the same, with r8 a raw tree from lib/_ast_load.py to build the arena
;;      from in place of lexing and parsing `src`: compile() of an AST object.
;;      See astload.asm.  0 is compile_source.
;;
;; The whole pipeline, and the only place that disposes of it.  Every pass
;; below returns a failure rather than raising, so there is exactly one exit
;; path that frees the buffers and exactly one that turns a recorded error into
;; an exception.
;; ============================================================================
CS_SRC   equ 8
CS_LEN   equ 16
CS_FILE  equ 24
CS_MODE  equ 32
CS_ROOT  equ 40
CS_CODE  equ 48
; The CompUnit is a large struct living in this frame, so its offset is derived
; from its size rather than written out: a hand-picked number silently overlaps
; the scalar slots above the first time the struct grows, and the symptom is a
; field reading as garbage rather than anything that looks like a layout bug.
CS_UNIT  equ 48 + CompUnit_size
CS_COMP  equ CS_UNIT + 8
CS_RAW   equ CS_COMP + 8
CS_FV    equ CS_RAW + 8
CS_TMP   equ CS_FV + 8      ; a temporary held across a call
CS_FRAME equ ((CS_TMP + 15) / 16) * 16 + 8        ; + 3 pushes = 16-aligned
DEF_FUNC_BARE compile_source
    xor r8d, r8d
    xor r9d, r9d
    jmp compile_source_ex
END_FUNC compile_source

;; ============================================================================
;; compile_source_ex(src, len, filename, mode, Value raw, int feature_ver)
;;   -> rax = PyCodeObject*, or 0 with the exception already pending
;;
;; The body of compile_source.  `raw` is 0 for source text, or the raw tree
;; astload.asm's al_root builds the arena from in place of the lexer and the
;; parser.  `feature_ver` <= 0 defaults to 12.
;; ============================================================================
DEF_FUNC compile_source_ex, CS_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - CS_RAW], r8
    mov [rbp - CS_FV], r9
    mov [rbp - CS_SRC], rdi
    mov [rbp - CS_LEN], rsi
    mov [rbp - CS_FILE], rdx
    mov [rbp - CS_MODE], rcx
    mov qword [rbp - CS_CODE], 0

    test r8, r8
    jnz .cs_no_nul_check
    call comp_check_nul_str
    ERR_NULL .cs_nul_fail
.cs_no_nul_check:

    mov edi, Comp_size
    call ap_malloc
    mov rbx, rax
    mov [rbp - CS_COMP], rax

    mov rdi, rbx
    mov rsi, [rbp - CS_SRC]
    mov rdx, [rbp - CS_LEN]
    mov rcx, [rbp - CS_FILE]
    mov r8, [rbp - CS_MODE]
    call comp_init
    mov rax, [rbp - CS_FV]
    test eax, eax
    jle .cs_fv_default
    mov [rbx + Comp.feature_ver], eax
.cs_fv_default:

    mov rdi, rbx
    call comp_take_future

    lea r12, [rbp - CS_UNIT]
    mov rdi, r12
    mov rsi, [rbp - CS_FILE]
    lea rdx, [rel cs_module_name]
    call cs_unit_setup

    ; An AST object's tree stands in for the lexer and the parser both.
    cmp qword [rbp - CS_RAW], 0
    je .cs_lex
    mov rdi, rbx
    mov rsi, [rbp - CS_RAW]
    extern al_root
    call al_root
    jmp .parsed
.cs_lex:
    mov rdi, rbx
    xor esi, esi                        ; the whole source
    xor edx, edx
    xor ecx, ecx
    call lex_run
    test eax, eax
    jz .failed

    cmp qword [rbp - CS_MODE], CMODE_EVAL
    je .parse_eval
    mov rdi, rbx
    call par_module
    test rax, rax
    jz .parsed
    cmp qword [rbp - CS_MODE], CMODE_SINGLE
    jne .parsed
    ; `single` is exec with a narrower start symbol; par_single_check is what
    ; enforces the narrowing, and compile_ast_raw applies it to the tree it
    ; hands back for the same reason.
    mov [rbp - CS_TMP], rax
    mov rdi, rbx
    mov esi, eax
    call ast_at
    mov rdi, rbx
    mov rsi, rax
    call par_single_check
    mov rcx, [rbp - CS_TMP]
    test eax, eax
    jz .failed
    mov rax, rcx
    jmp .parsed
.parse_eval:
    mov rdi, rbx
    call par_eval_root
.parsed:
    test rax, rax
    jz .failed
    mov [rbp - CS_ROOT], rax
    mov dword [rbx + Comp.post_parse], COMP_SYMTAB

    ; The symbol table has to run before anything is emitted: it is what
    ; decides whether each name is a fast local, a cell, a free variable or a
    ; global, and no emitter can answer that from the syntax alone.
    mov rdi, rbx
    mov rsi, [rbp - CS_ROOT]
    mov rdx, [rbp - CS_MODE]
    call sym_build
    test eax, eax
    jz .failed
    mov [r12 + CompUnit.scope], eax
    mov [r12 + CompUnit.comp], rbx
    mov [rbx + Comp.cur_scope], eax
    ; The future import is parsed by now, so the module's code object can
    ; carry the flag a nested compile() reads back.
    cmp dword [rbx + Comp.future_anno], 0
    je .cs_no_future_flag
    or dword [r12 + CompUnit.flags], CO_FUTURE_ANNOTATIONS
.cs_no_future_flag:
    mov rdi, rbx
    mov rsi, rax
    xor edx, edx                        ; a module has no parameters
    call sym_finalize
    test eax, eax
    jz .failed
    mov dword [rbx + Comp.post_parse], COMP_CODEGEN

    ; Constant folding & AST peephole rewrites run after symbol analysis and
    ; before codegen (compile_ast_raw returns before this, keeping ast.parse
    ; untouched).
    mov rdi, rbx
    mov esi, [rbp - CS_ROOT]
    extern ast_fold
    call ast_fold

    ; Top-level await (PyCF_ALLOW_TOP_LEVEL_AWAIT): mark the module code object
    ; as CO_COROUTINE and emit RETURN_GENERATOR + POP_TOP before RESUME.
    mov rdi, rbx
    mov esi, [rbx + Comp.cur_scope]
    extern sym_at
    call sym_at
    test dword [rax + Scope.flags], SCF_COROUTINE
    jz .cs_not_coro
    or dword [r12 + CompUnit.flags], CO_COROUTINE
    mov rdi, r12
    mov esi, OP_RETURN_GENERATOR
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
.cs_not_coro:

    ; RESUME must be the first instruction of every code object: the frame
    ; setup, the eval breaker and the tracing hook all key off it.  A module's
    ; carries line ZERO, which is what CPython gives it -- co_lines() on
    ; `x=1` answers (0, 2, 0) -- and which is not the same as no location at
    ; all.  A tracer seeds itself from the frame's line at the 'call' event,
    ; so a RESUME claiming line 1 swallowed the module's first real line.
    mov rdi, r12
    mov esi, OP_RESUME
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_LINE0
    ; CPython's module RESUME is (0, 1, 0, 0): line zero, ending at line one,
    ; with an empty column span at the start of the file.  cg_emit attaches no
    ; columns to it because the line it is emitted for is zero and .curline is
    ; not, so they are written here.
    mov dword [rax + Instr.end_line], 1
    mov dword [rax + Instr.col], 0
    mov dword [rax + Instr.end_col], 0

    cmp qword [rbp - CS_MODE], CMODE_EVAL
    je .gen_eval

    ; A module that annotates anything needs __annotations__ to exist first,
    ; carrying the first statement's source location (matching CPython 3.12).
    mov rdi, rbx
    mov rsi, [rbp - CS_ROOT]
    extern cg_has_annotation
    call cg_has_annotation
    test eax, eax
    jz .no_annotations
    mov rdi, rbx
    mov rsi, [rbp - CS_ROOT]
    call ast_at
    cmp dword [rax + AstNode.nchild], 0
    je .sa_noline
    mov rsi, rax
    xor edx, edx
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    extern cg_set_loc
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_SETUP_ANNOTATIONS
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    jmp .no_annotations
.sa_noline:
    mov rdi, r12
    mov esi, OP_SETUP_ANNOTATIONS
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
.no_annotations:

    ; A leading string literal is the module's __doc__, not a statement whose
    ; value is thrown away.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CS_ROOT]
    extern cg_docstring
    call cg_docstring
    test eax, eax
    jz .failed

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CS_ROOT]
    call cg_body
    test eax, eax
    jz .failed
    ; A module body has no value of its own: it always returns None, and exec()
    ; discards even that.
    mov rdi, r12
    mov rsi, [rbp - CS_ROOT]
    call cs_return_none
    jmp .assemble

.gen_eval:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CS_ROOT]
    call cg_expr
    test eax, eax
    jz .failed
    ; An eval-mode code object returns the expression's own value.
    mov rdi, r12
    mov esi, OP_RETURN_VALUE
    xor edx, edx
    mov ecx, 1
    call cg_emit

.assemble:
    ; A recorded error that no return value carried is still an error.  Every
    ; emitter is supposed to answer 0 for one, but cg_e_attribute handed back
    ; cg_super_attr's -1 instead and every caller read that as success, so the
    ; module assembled and ran with the offending expression simply missing.
    ; Asking comp_failed here closes the whole class rather than that instance.
    mov rdi, rbx
    call comp_failed
    test eax, eax
    jnz .failed

    mov rdi, rbx
    mov rsi, r12
    call asm_assemble
    mov [rbp - CS_CODE], rax
    test rax, rax
    jz .failed

.cleanup:
    ; Emit any recorded SyntaxWarnings. Even when compilation failed with a
    ; SyntaxError, CPython still emits warnings from earlier string literals
    ; (e.g. eval("'\\e' $")); save/restore the pending error around emission.
    cmp qword [rbp - CS_CODE], 0
    je .cleanup_warn_on_err
    mov rdi, rbx
    call comp_emit_warnings
    test eax, eax
    jnz .cleanup_free
    mov rdi, [rbp - CS_CODE]
    call obj_decref
    mov qword [rbp - CS_CODE], 0
    jmp .cleanup_free
.cleanup_warn_on_err:
    cmp dword [rbx + Comp.warn_n], 0
    je .cleanup_free
    extern exc_fetch, exc_restore
    call exc_fetch
    push rax
    sub rsp, 8
    mov rdi, rbx
    call comp_emit_warnings
    add rsp, 8
    pop rdi
    test eax, eax
    jz .cleanup_drop_saved_err
    call exc_restore
    jmp .cleanup_free
.cleanup_drop_saved_err:
    test rdi, rdi
    jz .cleanup_free
    call obj_decref

.cleanup_free:
    mov rdi, r12
    call cg_unit_free
    mov rdi, [rbp - CS_UNIT + CompUnit.name]
    call obj_decref
    mov rdi, rbx
    call comp_free
    mov rdi, rbx
    call ap_free
    mov rax, [rbp - CS_CODE]
    pop r13
    pop r12
    pop rbx
    leave
    ret
.failed:
    mov rdi, rbx
    call comp_set_pending
    mov qword [rbp - CS_CODE], 0
    jmp .cleanup
.cs_nul_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC compile_source_ex

;; ============================================================================
;; cs_unit_setup(CompUnit *u, PyStrObject *filename, const char *name)
;;   -> nothing
;; Wraps cg_unit_init, interning the code object's name.  The unit borrows the
;; filename from the caller and owns the name it makes here.
;; ============================================================================
DEF_FUNC_LOCAL cs_unit_setup, 16      ; + 2 pushes = 32
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rdx
    call str_from_cstr_heap
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_unit_init
    pop r12
    pop rbx
    leave
    ret
END_FUNC cs_unit_setup

;; ============================================================================
;; cs_return_none(rdi = CompUnit *u, esi = uint32_t root) -> nothing
;; The implicit `return None` every module body ends with.
;; ============================================================================
DEF_FUNC_LOCAL cs_return_none, 8
    push rbx
    mov rbx, rdi
    ; No INCREF: cg_const stores a borrowed reference and
    ; asm_tuple_from_values takes co_consts' own, so incrementing here just
    ; leaked one per module compiled.  None outlives everything regardless.
    LOAD_NONE rsi
    mov rdi, rbx
    call cg_const
    mov r9, rax

    ; Same incoming-label check as cg_return_none: if a branch targets the
    ; implicit module return, mark it NO_LINE so control arriving from an
    ; earlier branch does not jump onto the last lexical line.
    mov rax, [rbx + CompUnit.instrs + Buf.len]
    mov rcx, [rbx + CompUnit.labels + Buf.len]
    mov rdx, [rbx + CompUnit.labels + Buf.data]
    xor r8d, r8d
.csrn_lbl_loop:
    cmp r8, rcx
    jae .csrn_linear
    cmp dword [rdx + r8*4], eax
    je .csrn_noline
    inc r8
    jmp .csrn_lbl_loop
.csrn_noline:
    mov rdi, rbx
    mov esi, OP_RETURN_CONST
    mov rdx, r9
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
    jmp .crn_have_line
.csrn_linear:
    mov rdi, rbx
    mov esi, OP_RETURN_CONST
    ; CPython gives the implicit return the line of the last statement, not
    ; "no location": `compile("x = 1\ny = 2\n")` ends its line table with a
    ; run for line 2, where this produced a trailing run with none at all.
    mov ecx, [rbx + CompUnit.lastline]
    ; ...and the columns with it, which means positioning the unit there so
    ; cg_emit's own column logic applies.  CPython gives the implicit return
    ; the last statement's extent, not "no location".
    mov [rbx + CompUnit.curline], ecx
    mov edx, [rbx + CompUnit.lastend]
    mov [rbx + CompUnit.curend], edx
    mov edx, [rbx + CompUnit.lastcol]
    mov [rbx + CompUnit.curcol], edx
    mov edx, [rbx + CompUnit.lastendcol]
    mov [rbx + CompUnit.curendcol], edx
    mov rdx, r9                 ; the const index, saved above
    call cg_emit
    ; An EMPTY body leaves lastline at 0, and line 0 is what CPython gives
    ; that return -- `compile("")` has the single run (0, 4, 0), covering the
    ; RESUME and the RETURN_CONST together.  IF_LINE0 is how an instruction
    ; says "line zero, and I mean it", which IF_NOLINE is not: marked as
    ; having no location the return was trace-invisible, sys.settrace fired no
    ; `line` event at all for an empty module, and nothing ever set pdb's
    ; _user_requested_quit -- so `pdb empty.py` printed "The program finished
    ; and will be restarted" for ever.
    cmp dword [rax + Instr.line], 0     ; cg_emit clobbered rcx
    jnz .crn_have_line
    or byte [rax + Instr.flags], IF_LINE0
.crn_have_line:
    pop rbx
    leave
    ret
END_FUNC cs_return_none

;; ============================================================================
;; comp_intern_cstr(Comp *c, const char *s) -> rax = a borrowed PyStrObject*
;;
;; For names the compiler invents rather than reads from the source --
;; __module__, __qualname__, the leading component of a dotted import.  They go
;; into comp.objs like every other literal, because CompUnit.names holds
;; BORROWED references: a string created and released at the call site leaves a
;; dangling pointer in co_names, and the failure surfaces as a wild jump inside
;; dict_lookup at run time.
;; ============================================================================
DEF_FUNC comp_intern_cstr, 16
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_obj
    mov rdi, rbx
    mov rsi, rax
    call ast_obj_at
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
END_FUNC comp_intern_cstr

;; ============================================================================
;; comp_mangle_name(Comp *c, PyStrObject *canonical)
;;   -> rax = canonical (borrowed) or the mangled name (owned), 0 on failure
;;
;; An identifier of the form __spam written inside `class C` is _C__spam --
;; which is what keeps a base's private attribute from colliding with a
;; subclass's.  Nothing mangled at all here, so `self.__x` in A and in B named
;; the same slot.  CPython's rule: two leading underscores, not two trailing
;; ones, and a class name with its own leading underscores stripped off.
;; ============================================================================
CIN_NAME  equ 8
CIN_P     equ 16
CIN_LEN   equ 24
CIN_BUF   equ 56
CIN_TMP   equ 64          ; a temporary held across a call
CIN_FRAME equ 80          ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL comp_mangle_name, CIN_FRAME
    push rbx
    push r12
    mov [rbp - CIN_NAME], rsi
    mov rdx, [rsi + PyStrObject.ob_size]
    add rsi, PyStrObject.data
    mov [rbp - CIN_P], rsi
    mov [rbp - CIN_LEN], rdx

    mov rax, [rdi + Comp.private]
    cmp rdx, 2
    jl .plain
    cmp byte [rsi], '_'
    jne .plain
    cmp byte [rsi + 1], '_'
    jne .plain
    ; ...but not one that also ends in two underscores.  There is no length
    ; floor on that: `__` is two leading underscores AND two trailing ones,
    ; and CPython does not mangle it, nor `___`.  Skipping the check below
    ; four characters mangled both, so a class body's `__ = 2` was stored as
    ; `_C__` and `C.__` was an AttributeError.
    mov rcx, rdx
    cmp byte [rsi + rcx - 1], '_'
    jne .mangle_ok
    cmp byte [rsi + rcx - 2], '_'
    je .plain
.mangle_ok:
    ; Strip the class name's own leading underscores; an all-underscore class
    ; name mangles nothing.
    mov rbx, [rdi + Comp.private]
    lea rbx, [rbx + PyStrObject.data]
    mov rax, [rdi + Comp.private]
    mov r12, [rax + PyStrObject.ob_size]
.strip:
    test r12, r12
    jz .plain
    cmp byte [rbx], '_'
    jne .stripped
    inc rbx
    dec r12
    jmp .strip
.stripped:

    lea rdi, [rbp - CIN_BUF]
    mov esi, 1
    call buf_init
    lea rdi, [rbp - CIN_BUF]
    mov esi, '_'
    call buf_push_u8
.copy_cls:
    test r12, r12
    jz .copy_name
    lea rdi, [rbp - CIN_BUF]
    movzx esi, byte [rbx]
    call buf_push_u8
    inc rbx
    dec r12
    jmp .copy_cls
.copy_name:
    mov rbx, [rbp - CIN_P]
    mov r12, [rbp - CIN_LEN]
.copy_name_loop:
    test r12, r12
    jz .copy_done
    lea rdi, [rbp - CIN_BUF]
    movzx esi, byte [rbx]
    call buf_push_u8
    inc rbx
    dec r12
    jmp .copy_name_loop
.copy_done:
    mov rdi, [rbp - CIN_BUF + Buf.data]
    mov rsi, [rbp - CIN_BUF + Buf.len]
    call comp_intern_forced
    mov [rbp - CIN_TMP], rax
    lea rdi, [rbp - CIN_BUF]
    call buf_free
    mov rax, [rbp - CIN_TMP]
    pop r12
    pop rbx
    leave
    ret

.plain:
    mov rax, [rbp - CIN_NAME]
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_mangle_name

;; ============================================================================
;; comp_keep(Comp *c, Value v) -> rax = the same value, now arena-owned
;;
;; CompUnit.consts holds BORROWED references and asm_tuple_from_values takes
;; its own when it builds co_consts, so an owned object built for one constant
;; and handed to cg_const would leak without an owner.  Handing it to the
;; object arena first gives it one: comp_free releases the arena however
;; compilation ends, including error paths.  Takes ownership of v.
;; ============================================================================
DEF_FUNC comp_keep, 16
    push rbx
    push r12
    mov rbx, rdi
    call ast_obj                        ; rsi already holds the value
    mov rdi, rbx
    mov rsi, rax
    call ast_obj_at
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_keep

;; ============================================================================
;; comp_intern_keep(Comp *c, const char *s, int64_t len)
;;   -> rax = a borrowed PyStrObject*
;;
;; comp_intern_cstr for a counted slice: the components of a dotted import
;; name.  Same reason it exists -- CompUnit.names holds BORROWED references,
;; so a string created and released at the call site leaves a dangling pointer
;; in co_names and the failure surfaces as a wild jump inside dict_lookup.
;; ============================================================================
DEF_FUNC comp_intern_keep, 16
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    call comp_intern
    test rax, rax
    jz .ik_fail
    mov rdi, rbx
    mov rsi, rax
    call ast_obj
    mov rdi, rbx
    mov rsi, rax
    call ast_obj_at
    pop r12
    pop rbx
    leave
    ret
.ik_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_intern_keep

;; ============================================================================
;; comp_empty_string(Comp *c) -> rax = a borrowed empty PyStrObject*
;; `from . import x` has no module name, but IMPORT_NAME still needs one.
;; ============================================================================
DEF_FUNC comp_empty_string, 8
    push rbx
    mov rbx, rdi
    lea rdi, [rel cs_empty]
    call str_from_cstr_heap
    mov rdi, rbx
    mov rsi, rax
    call ast_obj                        ; parked in comp.objs, so it is freed
    mov rdi, rbx
    mov rsi, rax
    call ast_obj_at
    pop rbx
    leave
    ret
END_FUNC comp_empty_string

section .rodata
cs_empty: db "", 0

cs_module_name: db "<module>", 0

section .text

;; ============================================================================
;; comp_lex_span(Comp *c, const char *start, const char *end, int lineno,
;;               const char *line_start)
;;   -> rax = the token index the span's tokens start at, or -1
;;
;; Appends a span's tokens to the array and hands back where they begin, so a
;; caller can point the parser's cursor at them.  The lexer state is saved and
;; restored around it: an f-string's field is lexed in the middle of a file
;; whose own indent stack and paren depth must survive.
;; ============================================================================
CLS_START equ 16
CLS_END   equ 24
CLS_LINE  equ 32
CLS_IDX   equ 40
CLS_BASE  equ 48          ; where the span's line begins, for its columns
CLS_SAVE  equ 56 + Lexer_size
CLS_TMP   equ CLS_SAVE + 8  ; a temporary held across a call
CLS_FRAME equ ((CLS_TMP + 15) / 16) * 16 + 8      ; + 1 push = 16-aligned
DEF_FUNC comp_lex_span, CLS_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CLS_START], rsi
    mov [rbp - CLS_END], rdx
    mov [rbp - CLS_LINE], rcx
    mov [rbp - CLS_BASE], r8

    mov rax, [rbx + Comp.tokens + Buf.len]
    mov [rbp - CLS_IDX], rax

    lea rdi, [rbp - CLS_SAVE]
    lea rsi, [rbx + Comp.lex]
    mov edx, Lexer_size
    call ap_memcpy

    mov rdi, rbx
    mov rsi, [rbp - CLS_START]
    mov rdx, [rbp - CLS_END]
    mov rcx, [rbp - CLS_LINE]
    mov r8, [rbp - CLS_BASE]
    call lex_run
    mov [rbp - CLS_TMP], rax
    lea rdi, [rbx + Comp.lex]
    lea rsi, [rbp - CLS_SAVE]
    mov edx, Lexer_size
    call ap_memcpy
    mov rax, [rbp - CLS_TMP]
    test eax, eax
    jz .fail
    mov rax, [rbp - CLS_IDX]
    pop rbx
    leave
    ret
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC comp_lex_span

;; ============================================================================
;; par_single_check(Comp *c, AstNode *root) -> rax = 1 ok, 0 with an error set
;;
;; CPython's `single` start symbol is `NEWLINE | simple_stmt | compound_stmt
;; NEWLINE`, and this ran the full module grammar and then relabelled the
;; root -- so it accepted three things CPython refuses, and the tree it built
;; for them was fine.  Nothing else here notices, which is why this is a
;; check rather than a second parser.
;;
;;   * nothing at all.  "" and "\n" and "# comment\n" are all a SyntaxError
;;     there, despite NEWLINE being one of the three alternatives.
;;   * more than one statement, which has a message of its own.
;;   * a compound statement whose last suite is on the same line as its
;;     header, without a trailing newline: `def f(): pass` is an error and
;;     `def f(): pass\n` is not, and so are `if 1: pass` and
;;     `if 1:\n pass\nelse: pass`, where the LAST line is the inline one.
;;     The tokenizer's NEWLINE is what CPython is really testing for; the
;;     readable equivalent is that the last non-blank line is indented, which
;;     is what an inline suite is not.
;; ============================================================================
PSC_COMP  equ 8
PSC_ROOT  equ 16
PSC_COMPOUND equ 24         ; is the FIRST statement a compound one?
PSC_FRAME equ 40            ; 24 used + 16 pad = 40, + 1 push = 16-aligned
DEF_FUNC par_single_check, PSC_FRAME
    push rbx
    mov [rbp - PSC_COMP], rdi
    mov [rbp - PSC_ROOT], rsi
    mov rbx, rsi                    ; the Interactive root
    mov qword [rbp - PSC_COMPOUND], 0

    mov ecx, [rbx + AstNode.nchild]
    test ecx, ecx
    jz .psc_empty

    ; Is the first statement a compound one?  Which of the two messages a
    ; second statement gets depends on it: CPython's grammar fails at the
    ; parse for `compound_stmt` followed by anything, and only reaches its
    ; "multiple statements" check for a simple one.
    mov rdi, [rbp - PSC_COMP]
    mov rsi, rbx
    xor edx, edx
    call ast_child
    mov rdi, [rbp - PSC_COMP]
    mov esi, eax
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_IF
    je .psc_is_compound
    cmp ecx, AST_WHILE
    je .psc_is_compound
    cmp ecx, AST_FOR
    je .psc_is_compound
    cmp ecx, AST_TRY
    je .psc_is_compound
    cmp ecx, AST_WITH
    je .psc_is_compound
    cmp ecx, AST_FUNCTIONDEF
    je .psc_is_compound
    cmp ecx, AST_CLASSDEF
    je .psc_is_compound
    cmp ecx, AST_MATCH
    jne .psc_have_kind
.psc_is_compound:
    mov qword [rbp - PSC_COMPOUND], 1
.psc_have_kind:

    mov ecx, [rbx + AstNode.nchild]
    cmp ecx, 1
    jbe .psc_one

    ; More than one node is still ONE statement when they are the halves of a
    ; `;`-separated simple_stmt: `x=1; y=2` is a single statement to that
    ; grammar and two children to this parser.  What CPython refuses is a
    ; second LOGICAL line, so the test is whether they all start on one.
    mov r9d, ecx                    ; the count
    xor r10d, r10d                  ; i
    mov r11d, -1                    ; the first child's line
.psc_line_loop:
    cmp r10d, r9d
    jge .psc_ok
    push r9
    push r10
    push r11
    sub rsp, 8
    mov rdi, [rbp - PSC_COMP]
    mov rsi, rbx
    mov edx, r10d
    call ast_child
    mov rdi, [rbp - PSC_COMP]
    mov esi, eax
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    add rsp, 8
    pop r11
    pop r10
    pop r9
    cmp r11d, -1
    jne .psc_line_cmp
    mov r11d, ecx
.psc_line_cmp:
    cmp r11d, ecx
    jne .psc_multiple
    inc r10d
    jmp .psc_line_loop

.psc_one:
    cmp qword [rbp - PSC_COMPOUND], 0
    je .psc_ok

    ; A trailing newline settles it.
    mov rdi, [rbp - PSC_COMP]
    mov rsi, [rdi + Comp.src]
    mov rcx, [rdi + Comp.srclen]
    test rcx, rcx
    jz .psc_empty
    cmp byte [rsi + rcx - 1], 10
    je .psc_ok
    ; Otherwise the last non-blank line has to be indented, which an inline
    ; suite is not: `if 1:\n pass` ends on an indented line and is legal,
    ; `if 1: pass` and `if 1:\n pass\nelse: pass` do not and are not.
.psc_back:
    dec rcx
    jz .psc_invalid                 ; the whole source is one line
    cmp byte [rsi + rcx - 1], 10
    jne .psc_back
    movzx eax, byte [rsi + rcx]
    cmp al, ' '
    je .psc_ok
    cmp al, 9                       ; tab
    je .psc_ok
    jmp .psc_invalid

.psc_ok:
    mov eax, 1
    pop rbx
    leave
    ret

.psc_multiple:
    cmp qword [rbp - PSC_COMPOUND], 0
    jne .psc_invalid
    mov rdi, [rbp - PSC_COMP]
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "multiple statements found while compiling a single statement"
    mov ecx, 1
    xor r8d, r8d
    call comp_error
    xor eax, eax
    pop rbx
    leave
    ret

.psc_empty:
.psc_invalid:
    mov rdi, [rbp - PSC_COMP]
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "invalid syntax"
    mov ecx, 1
    xor r8d, r8d
    call comp_error
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_single_check


;; ============================================================================
;; (was compiler/srcfile.asm)
;; ============================================================================

section .text

extern ap_strlen
extern pyc_read_file
extern sys_close
extern sys_fstat
extern sys_open
extern sys_read

global code_from_path
global path_is_source

STAT_SIZE    equ 144
PYC_MAGIC    equ 0x0a0d0dcb     ; 3531 and \r\n, as marshal.asm checks it
STAT_ST_SIZE equ 48

section .text

;; ============================================================================
;; path_is_source(const char *path) -> rax = 1 if it ends in ".py", else 0
;; ".pyc" ends in "yc", so the test is exact rather than a prefix match.
;; ============================================================================
DEF_FUNC_BARE path_is_source
    push rbx
    mov rbx, rdi
    call ap_strlen
    xor ecx, ecx
    cmp rax, 3
    jb .done
    cmp byte [rbx + rax - 3], '.'
    jne .done
    cmp byte [rbx + rax - 2], 'p'
    jne .done
    cmp byte [rbx + rax - 1], 'y'
    jne .done
    mov ecx, 1
.done:
    mov eax, ecx
    pop rbx
    ret
END_FUNC path_is_source

;; ============================================================================
;; src_read_file(const char *path, int64_t *out_len) -> rax = buffer, or 0
;; The whole file in one ap_malloc'd block, NUL-terminated.  The caller frees.
;; ============================================================================
SR_OUT   equ 16
SR_FD    equ 24
SR_SIZE  equ 32
SR_BUF   equ 40
SR_GOT   equ 48
SR_STAT  equ 56 + STAT_SIZE
SR_FRAME equ ((SR_STAT + 15) / 16) * 16 + 8      ; + 1 push = 16-aligned
DEF_FUNC_LOCAL src_read_file, SR_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - SR_OUT], rsi

    mov rdi, rbx
    xor esi, esi                        ; O_RDONLY
    xor edx, edx
    call sys_open
    test rax, rax
    js .fail
    mov [rbp - SR_FD], rax

    mov rdi, rax
    lea rsi, [rbp - SR_STAT]
    call sys_fstat
    test rax, rax
    js .close_fail
    mov rax, [rbp - SR_STAT + STAT_ST_SIZE]
    mov [rbp - SR_SIZE], rax

    ; One extra byte for the NUL, so an empty file still gets a valid buffer.
    lea rdi, [rax + 1]
    call ap_malloc
    test rax, rax
    jz .close_fail
    mov [rbp - SR_BUF], rax
    mov qword [rbp - SR_GOT], 0

.read_loop:
    mov rax, [rbp - SR_GOT]
    cmp rax, [rbp - SR_SIZE]
    jae .read_done
    mov rdi, [rbp - SR_FD]
    mov rsi, [rbp - SR_BUF]
    add rsi, rax
    mov rdx, [rbp - SR_SIZE]
    sub rdx, rax
    call sys_read
    test rax, rax
    jz .read_done
    cmp rax, -EINTR                     ; interrupted, not finished
    je .read_loop
    js .read_error
    add [rbp - SR_GOT], rax
    jmp .read_loop
    ; A zero read is the real length: /proc and other synthetic files report a
    ; size of 0 from fstat and still have contents, and a file that shrank
    ; between the fstat and the read is not an error either.  A NEGATIVE one is
    ; not that -- folding EISDIR or EIO in here reported a directory as an
    ; empty module, and a failed read partway through as a truncated one.
.read_error:
    mov rdi, [rbp - SR_BUF]
    call ap_free
    jmp .close_fail

.read_done:
    mov rdi, [rbp - SR_FD]
    call sys_close
    mov rax, [rbp - SR_BUF]
    mov rcx, [rbp - SR_GOT]
    mov byte [rax + rcx], 0
    mov rdx, [rbp - SR_OUT]
    test rdx, rdx
    jz .no_out
    mov [rdx], rcx
.no_out:
    pop rbx
    leave
    ret

.close_fail:
    mov rdi, [rbp - SR_FD]
    call sys_close
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC src_read_file

;; ============================================================================
;; path_is_pyc(const char *path) -> eax = 1 when it is marshalled bytecode
;;
;; CPython's maybe_pyc_file: a ".pyc" name, or a file that opens with the
;; 3.12 magic number.  Anything else is treated as source regardless of
;; filename, including extensionless scripts like a venv's bin/pip.
;; ============================================================================
PIP_PATH  equ 8
PIP_FD    equ 16
PIP_BUF   equ 24
PIP_FRAME equ 32
DEF_FUNC_LOCAL path_is_pyc, PIP_FRAME
    mov [rbp - PIP_PATH], rdi
    call ap_strlen
    mov rcx, [rbp - PIP_PATH]
    cmp rax, 4
    jb .pip_probe
    cmp dword [rcx + rax - 4], '.pyc'
    je .pip_yes
.pip_probe:
    mov rdi, [rbp - PIP_PATH]
    xor esi, esi                    ; O_RDONLY
    xor edx, edx
    call sys_open
    test rax, rax
    js .pip_yes                     ; unopenable: pyc_read_file says so
    mov [rbp - PIP_FD], rax
    mov dword [rbp - PIP_BUF], 0
    mov rdi, rax
    lea rsi, [rbp - PIP_BUF]
    mov edx, 4
    call sys_read
    mov rdi, [rbp - PIP_FD]
    call sys_close
    cmp dword [rbp - PIP_BUF], PYC_MAGIC
    jne .pip_no
.pip_yes:
    mov eax, 1
    leave
    ret
.pip_no:
    xor eax, eax
    leave
    ret
END_FUNC path_is_pyc

;; ============================================================================
;; code_from_path(const char *path) -> rax = PyCodeObject*, or 0
;; A .py is compiled; anything else is read as marshalled bytecode.  A failed
;; compile leaves its exception pending, exactly as pyc_read_file's callers
;; already expect.
;; ============================================================================
CP_SRC   equ 8
CP_LEN   equ 16
CP_FRAME equ 24           ; + 1 push = 32, 16-aligned
DEF_FUNC code_from_path, CP_FRAME
    push rbx
    mov rbx, rdi
    call path_is_source
    test eax, eax
    jnz .source
    mov rdi, rbx
    call path_is_pyc
    test eax, eax
    jz .source
    mov rdi, rbx
    call pyc_read_file          ; err: 0 is this function's too
    pop rbx
    leave
    ret

.source:
    mov rdi, rbx
    lea rsi, [rbp - CP_LEN]
    call src_read_file
    test rax, rax
    jz .fail
    mov [rbp - CP_SRC], rax

    ; -x: skip the first line of source (preserving line numbers with a blank line)
    extern main_skip_first_line
    cmp byte [rel main_skip_first_line], 0
    je .no_skip_line
    mov byte [rel main_skip_first_line], 0
    mov rsi, [rbp - CP_LEN]
    xor ecx, ecx
.skip_first_loop:
    cmp rcx, rsi
    jae .no_skip_line
    cmp byte [rax + rcx], 10
    je .no_skip_line
    mov byte [rax + rcx], ' '
    inc rcx
    jmp .skip_first_loop
.no_skip_line:

    mov rdi, rax
    mov rsi, [rbp - CP_LEN]
    mov rdx, rbx
    call code_from_source       ; err: 0 is this function's too
    mov rbx, rax
    mov rdi, [rbp - CP_SRC]
    call ap_free
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC code_from_path

;; ============================================================================
;; code_from_source(rdi = the bytes of a program read from a file or standard
;;                  input, rsi = how many, rdx = its name, a C string)
;;   -> rax = PyCodeObject*, or 0 with the exception pending
;; The bytes are the caller's, and are decoded as their coding line asks.
;; Fails: 0
;; ============================================================================
CFS_DEC   equ 8
CFS_SRC   equ 16
CFS_LEN   equ 24
CFS_FILE  equ 32
CFS_FRAME equ 40           ; + 1 push = 48, 16-aligned
DEF_FUNC code_from_source, CFS_FRAME
    push rbx
    mov [rbp - CFS_SRC], rdi
    mov [rbp - CFS_LEN], rsi
    mov qword [rbp - CFS_DEC], 0
    xor ebx, ebx
    mov rdi, rdx
    call str_from_cstr_heap
    mov [rbp - CFS_FILE], rax
    mov rdi, [rbp - CFS_SRC]
    mov rsi, [rbp - CFS_LEN]
    mov rdx, rax
    mov ecx, 1
    extern comp_decode_bytes_source
    call comp_decode_bytes_source
    ERR_NULL .done
    mov rdi, [rbp - CFS_SRC]
    mov rsi, [rbp - CFS_LEN]
    cmp rax, 1
    je .compile
    mov [rbp - CFS_DEC], rax
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rax + PyStrObject.ob_size]
.compile:
    mov rdx, [rbp - CFS_FILE]
    mov ecx, CMODE_EXEC
    extern syn_source_is_file
    mov byte [rel syn_source_is_file], 1
    call compile_source         ; err: 0 is this function's too
    mov byte [rel syn_source_is_file], 0
    mov rbx, rax
    mov rdi, [rbp - CFS_DEC]
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    mov rdi, [rbp - CFS_FILE]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC code_from_source

;; ============================================================================
;; (was compiler/evalexec.asm)
;; ============================================================================

section .text

extern builtins_dict_global
extern type_is_subtype
extern dict_type
extern eval_frame
extern frame_free
extern frame_new
extern code_type

extern exc_TypeError_type

; --- Named frame-layout constants ---
EV_ARGS  equ 8
EV_NARGS equ 16
EV_CODE  equ 24
EV_GLOB  equ 32
EV_LOC   equ 40
EV_BLT   equ 48
EV_OWNLOC equ 56         ; a locals dict we materialised, ours to release
EV_DEC   equ 64          ; decoded PyStrObject* for PEP 263 bytes source, or 0
EV_CLOS  equ 72          ; exec's closure= tuple (borrowed), or 0
EV_ISBYTES equ 80        ; the source is a bytes-like
EV_FRAME equ 88          ; + 3 pushes = 112, 16-aligned

section .bss
; Set by ev_resolve_ns when it had to build the locals mapping itself; the
; caller takes it from here and releases it.  Read immediately after the call,
; so a nested eval cannot race it.

section .text

;; ============================================================================
;; ev_resolve_ns(Comp-less) - shared globals/locals resolution
;;   rdi = args, rsi = nargs
;;   -> rax = globals, rdx = locals
;; Fails: 0
;;   -- a TypeError is pending: globals that are not a dict, or no frame to
;;   take the defaults from.
;;
;; Defaults follow CPython exactly:
;;   neither given  -> the calling frame's globals and locals
;;   globals only   -> locals = globals
;;   both given     -> used as they are
;; ============================================================================
NS_ARGS   equ 8
NS_NARGS  equ 16
NS_GLOB   equ 24
NS_LOC    equ 32
NS_OWNLOC equ 40
NS_TMP    equ 48         ; a temporary held across a call
NS_FRAME  equ 56         ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL ev_resolve_ns, NS_FRAME
    push rbx
    mov qword [rbp - NS_OWNLOC], 0
    mov [rbp - NS_ARGS], rdi
    mov [rbp - NS_NARGS], rsi
    mov qword [rbp - NS_GLOB], 0
    mov qword [rbp - NS_LOC], 0

    cmp rsi, 2
    jb .defaults
    mov rax, [rdi + ARG1]
    LOAD_NONE rcx    ; a pointer is its own Value
    cmp rax, rcx
    je .check_locals
    mov [rbp - NS_GLOB], rax
.check_locals:
    cmp qword [rbp - NS_NARGS], 3
    jb .defaults
    mov rdi, [rbp - NS_ARGS]
    mov rax, [rdi + ARG2]
    LOAD_NONE rcx
    cmp rax, rcx
    je .defaults
    mov [rbp - NS_LOC], rax

.defaults:
    cmp qword [rbp - NS_GLOB], 0
    jne .have_globals
    ; Nothing supplied: fall back to the calling frame, the same source
    ; globals() and locals() use.
    mov rax, [gs:ThreadState.eval_saved_r12]
    test rax, rax
    jz .no_frame
    mov rdx, [rax + PyFrame.globals]
    mov [rbp - NS_GLOB], rdx
    cmp qword [rbp - NS_LOC], 0
    jne .have_globals
    mov rdx, [rax + PyFrame.locals]
    test rdx, rdx
    jz .need_ftl
    mov rdi, rax
    extern frame_has_bound_fast
    call frame_has_bound_fast
    test eax, eax
    mov rax, [gs:ThreadState.eval_saved_r12]
    mov rdx, [rax + PyFrame.locals]
    jz .use_frame_locals
.need_ftl:
    ; A function frame keeps its locals in the localsplus array rather than in
    ; a mapping, and substituting globals here is why eval("lv + 1") inside a
    ; function raised NameError for a name two words away, and why
    ; exec("out = ...") wrote to the module.  Materialise them instead.  The
    ; dict is ours; ev_locals_owned hands it to the caller to release.
    mov [rbp - NS_TMP], rax
    mov rdi, rax
    extern frame_fast_to_locals
    call frame_fast_to_locals
    mov rcx, [rbp - NS_TMP]
    test rax, rax
    jz .ftl_failed
    mov [rbp - NS_OWNLOC], rax
    mov rdx, rax
    jmp .use_frame_locals
.ftl_failed:
    mov rdx, [rcx + PyFrame.globals]
.use_frame_locals:
    mov [rbp - NS_LOC], rdx

.have_globals:
    ; With globals given but no locals, the two are the same mapping.  This is
    ; the case eval(expr, ns) takes, and it is why names resolve against ns.
    cmp qword [rbp - NS_LOC], 0
    jne .check_type
    mov rax, [rbp - NS_GLOB]
    mov [rbp - NS_LOC], rax

.check_type:
    mov rax, [rbp - NS_GLOB]
    test rax, rax
    jz .no_frame
    ; It is a Value, and an int is an immediate: eval("1", 1) read ob_type
    ; off the number.
    V_TEST_PTR rax, rcx
    ja .globals_not_dict
    ; PyDict_Check accepts a subclass, and an exact-type test rejected one --
    ; `exec(src, MyDict())` is ordinary Python.
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel dict_type]
    call type_is_subtype
    test eax, eax
    jz .globals_not_dict

    mov rax, [rbp - NS_GLOB]
    mov rdx, [rbp - NS_LOC]
    mov rcx, [rbp - NS_OWNLOC]
    pop rbx
    leave
    ret

.globals_not_dict:
    FAIL exc_TypeError_type, "globals must be a real dict", .ns_fail
.no_frame:
    SET_EXC exc_TypeError_type, "eval must be given globals and locals when called without a frame"
.ns_fail:
    ; Neither arm is reached with ev_locals_owned set: a locals dict is only
    ; built from the calling frame, whose globals are a dict.
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ev_resolve_ns

;; ============================================================================
;; ev_inject_builtins(PyObject *globals) -> rax = the builtins mapping to use
;; Fails: 0
;;
;; Only injected when absent -- a caller that provides its own __builtins__ is
;; making a deliberate choice about what the evaluated code can reach.  The
;; value that ends up there is also what the frame gets, so honouring it costs
;; nothing and is what makes a restricted namespace actually restricted.
;; ============================================================================
DEF_FUNC_LOCAL ev_inject_builtins, 16 ; + 2 pushes = 32
    push rbx
    push r12
    mov rbx, rdi
    lea rdi, [rel ev_builtins_name]
    call str_intern_cstr
    mov r12, rax

    mov rdi, rbx
    mov rsi, r12
    call dict_get
    ERR_PENDING .eib_fail       ; the caller's globals hold a key that would not compare
    test rax, rax
    jnz .present_drop

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rel builtins_dict_global]
    call dict_set
    ERR_M1 .eib_fail
    mov rax, [rel builtins_dict_global]
    jmp .present
.present_drop:
    ; Drop dict_get's extra ref; globals still owns the entry (refcnt >= 1).
    push rax
    sub rsp, 8
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
.present:
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx

    ; Match CPython's _PyEval_BuiltinsFromGlobals: if __builtins__ is a module,
    ; extract its mod_dict; otherwise pass whatever object the caller provided
    ; straight through (dict subclass, MappingProxyType, or even a non-mapping).
    test rax, rax
    jz .fallback
    V_TEST_PTR rax, rdx
    ja .done
    mov rbx, rax
    mov rdi, [rax + PyObject.ob_type]
    extern module_type
    lea rsi, [rel module_type]
    call type_is_subtype
    test eax, eax
    jz .keep_as_is
    mov rax, [rbx + PyModuleObject.mod_dict]
    test rax, rax
    jnz .done
.keep_as_is:
    mov rax, rbx
    jmp .done
.fallback:
    mov rax, [rel builtins_dict_global]
.done:
    pop r12
    pop rbx
    leave
    ret
.eib_fail:
    mov rdi, r12                ; the name
    call obj_decref
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ev_inject_builtins

;; ============================================================================
;; ev_run_code(rdi = code, rsi = globals, rdx = builtins, rcx = locals,
;;   r8 = closure tuple or 0) -> Value
;; The module-body pattern from src/import.asm: build a frame, run it, free it.
;; A closure (exec's closure=, already checked) rides on a function made for
;; the run: COPY_FREE_VARS reads the cells from the frame's func_obj, which is
;; borrowed, so the function is released only after the frame is freed.
;; ============================================================================
RC_CODE  equ 8
RC_FRAME_P equ 16
RC_RET   equ 24
RC_FUNC  equ 32
RC_FRAME equ 40          ; + 1 push = 48
DEF_FUNC_LOCAL ev_run_code, RC_FRAME
    push rbx
    mov [rbp - RC_CODE], rdi
    mov qword [rbp - RC_FUNC], 0
    push rsi
    push rdx
    push rcx
    push r8
    extern audit_emit_cstr1
    mov rsi, rdi
    CSTRING rdi, "exec"
    call audit_emit_cstr1       ; err: tested below after pops
    pop r8
    pop rcx
    pop rdx
    pop rsi
    test rax, rax
    js .rc_audit_fail
    test r8, r8
    jz .rc_no_closure
    push rsi
    push rdx
    push rcx
    push r8
    mov rdi, [rbp - RC_CODE]
    extern func_new
    call func_new                       ; (code, globals)
    pop r8
    pop rcx
    pop rdx
    pop rsi
    test rax, rax
    jz .rc_audit_fail
    mov [rbp - RC_FUNC], rax
    mov [rax + PyFuncObject.func_closure], r8
    INCREF r8
.rc_no_closure:
    mov rdi, [rbp - RC_CODE]
    call frame_new                      ; (code, globals, builtins, locals)
    mov [rbp - RC_FRAME_P], rax
    mov rbx, rax
    mov rcx, [rbp - RC_FUNC]
    mov [rbx + PyFrame.func_obj], rcx

    mov rdi, rbx
    call eval_frame
    mov [rbp - RC_RET], rax

    ; If RETURN_GENERATOR suspended this frame (e.g. top-level await), the
    ; coroutine now owns the frame; do not free it here.
    cmp qword [rbx + PyFrame.instr_ptr], 0
    jne .rc_skip_free
    mov rdi, rbx
    call frame_free
.rc_skip_free:

    mov rdi, [rbp - RC_FUNC]
    test rdi, rdi
    jz .rc_no_func
    call obj_decref
.rc_no_func:
    mov rax, [rbp - RC_RET]
    pop rbx
    leave
    ret
.rc_audit_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ev_run_code

;; ============================================================================
;; comp_note_caller_future() -> nothing
;;
;; Seeds comp_inherit_future from the code object of the frame that called
;; compile(), exec() or eval().  CPython inherits the caller's __future__
;; flags into a nested compile unless dont_inherit says otherwise, so
;;
;;     from __future__ import annotations
;;     exec("def f(x: Missing): pass", ns)
;;
;; stores 'Missing' rather than raising NameError -- and without this the
;; two halves of one file disagreed about what an annotation is.
;; ============================================================================
DEF_FUNC comp_note_caller_future
    mov qword [gs:ThreadState.comp_inherit_future], 0
    mov rax, [gs:ThreadState.eval_saved_r12]
    test rax, rax
    jz .cncf_done
    mov rax, [rax + PyFrame.code]
    test rax, rax
    jz .cncf_done
    mov eax, [rax + PyCodeObject.co_flags]
    and eax, CO_FUTURE_ANNOTATIONS | CO_FUTURE_BARRY_AS_BDFL
    mov [gs:ThreadState.comp_inherit_future], rax
.cncf_done:
    leave
    ret
END_FUNC comp_note_caller_future

;; comp_take_future(rdi = Comp*) -> void
;; Consume the flags for this compile before parsing can re-enter Python.
DEF_FUNC_BARE_LOCAL comp_take_future
    mov rax, [gs:ThreadState.comp_inherit_future]
    mov qword [gs:ThreadState.comp_inherit_future], 0
    mov ecx, eax
    mov edx, eax
    mov r8d, eax
    and eax, CO_FUTURE_ANNOTATIONS
    and edx, CO_FUTURE_BARRY_AS_BDFL
    and ecx, PYCF_ALLOW_TOP_LEVEL_AWAIT
    and r8d, PYCF_DONT_IMPLY_DEDENT | PYCF_ALLOW_INCOMPLETE_INPUT
    mov [rdi + Comp.future_anno], eax
    mov [rdi + Comp.future_barry], edx
    mov [rdi + Comp.allow_top_level_await], ecx
    mov [rdi + Comp.comp_flags], r8d
    ret
END_FUNC comp_take_future

;; ============================================================================
;; builtin_eval_fn(args, nargs) -> Value
;; ============================================================================
DEF_FUNC builtin_eval_fn, EV_FRAME
    push rbx
    push r12
    push r13
    NO_KEYWORDS_RET "eval() takes no keyword arguments", .ev_own_prop_0
    mov [rbp - EV_ARGS], rdi
    mov [rbp - EV_NARGS], rsi

    test rsi, rsi
    jz .bad_nargs
    cmp rsi, 3
    ja .bad_nargs

    call ev_resolve_ns
    ERR_NULL .ev_own_prop_0     ; nothing is held yet
    mov [rbp - EV_GLOB], rax
    mov [rbp - EV_LOC], rdx
    mov [rbp - EV_OWNLOC], rcx

    mov rdi, rax
    call ev_inject_builtins
    ERR_NULL .propagate
    mov [rbp - EV_BLT], rax

    mov rdi, [rbp - EV_ARGS]
    mov rbx, [rdi]                      ; the source argument
    ; V_TEST_PTR, not `test rbx, rbx`: a Value is one word and an int inside
    ; +-2^50 or any float is an IMMEDIATE with no ob_type to read.  The load
    ; below dereferenced the number, so eval(1) was a SIGSEGV rather than a
    ; TypeError.  The macro rejects NULL in the same compare.
    V_TEST_PTR rbx, rax
    ja .bad_source
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, code_type
    je .have_code
    mov rdi, rbx
    lea rsi, [rbp - EV_CODE]
    extern comp_check_source
    extern comp_extract_source_buf
    call comp_extract_source_buf        ; err: rax==0 && rdx!=0 jumps to .propagate
    test rax, rax
    jnz .ev_got_buf
    test rdx, rdx
    jnz .propagate
    jmp .bad_source
.ev_got_buf:
    mov qword [rbp - EV_DEC], 0
    mov r12, rax
    mov r13, [rbp - EV_CODE]
    mov [rbp - EV_ISBYTES], rdx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, edx
    mov rdx, r13
    call comp_check_source
    ERR_NULL .propagate
    cmp qword [rbp - EV_ISBYTES], 0
    je .strip
    ; bytes-like source may carry a PEP 263 coding cookie or UTF-8 BOM.
    lea rdi, [rel ev_string_name]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, r12
    mov rsi, r13
    mov rdx, rax
    xor ecx, ecx
    call comp_decode_bytes_source       ; err: tested after releasing filename
    mov [rsp], rax
    mov rdi, [rsp + 8]
    call obj_decref
    pop rax
    add rsp, 8
    test rax, rax
    jz .propagate
    cmp rax, 1
    je .strip
    mov [rbp - EV_DEC], rax
    mov r13, [rax + PyStrObject.ob_size]
    lea r12, [rax + PyStrObject.data]
.strip:
    test r13, r13
    jz .stripped
    movzx eax, byte [r12]
    cmp al, ' '
    je .strip_one
    cmp al, 9
    jne .stripped
.strip_one:
    inc r12
    dec r13
    jmp .strip
.stripped:

    lea rdi, [rel ev_string_name]
    call str_from_cstr_heap
    mov [rbp - EV_CODE], rax            ; parked: the filename, "<string>"

    mov rdi, rbx
    mov rsi, rax
    call comp_audit_compile     ; err: decref filename then propagate
    test rax, rax
    jns .ev_audit_ok
    mov rdi, [rbp - EV_DEC]
    test rdi, rdi
    jz .ev_audit_drop_fn
    call obj_decref
.ev_audit_drop_fn:
    mov rdi, [rbp - EV_CODE]
    call obj_decref
    jmp .propagate
.ev_audit_ok:
    call comp_note_caller_future        ; PEP 563 is inherited; see the helper
    mov rdi, r12
    mov rsi, r13
    mov rdx, [rbp - EV_CODE]
    mov ecx, CMODE_EVAL
    call compile_source
    mov r12, rax                        ; the code object, or 0
    mov rdi, [rbp - EV_DEC]
    test rdi, rdi
    jz .ev_no_dec
    call obj_decref
.ev_no_dec:
    mov rdi, [rbp - EV_CODE]
    call obj_decref                     ; the code object took its own reference
    test r12, r12
    jz .propagate
    mov [rbp - EV_CODE], r12
    jmp .run

.have_code:
    ; eval() refuses code objects that expect free variables (there is no
    ; closure= parameter on eval()).
    mov rax, [rbx + PyCodeObject.co_localspluskinds]
    test rax, rax
    jz .ev_code_ok
    mov rcx, [rax + PyBytesObject.ob_size]
    lea rdx, [rax + PyBytesObject.data]
    xor r8d, r8d
.ev_free_scan:
    cmp r8, rcx
    jae .ev_code_ok
    test byte [rdx + r8], CO_FAST_FREE
    jnz .ev_has_freevars
    inc r8
    jmp .ev_free_scan
.ev_code_ok:
    INCREF rbx
    mov [rbp - EV_CODE], rbx

.run:
    mov rdi, [rbp - EV_CODE]
    mov rsi, [rbp - EV_GLOB]
    mov rdx, [rbp - EV_BLT]
    mov rcx, [rbp - EV_LOC]
    xor r8d, r8d
    call ev_run_code
    mov rbx, rax
    mov rdi, [rbp - EV_CODE]
    call obj_decref
    ; The locals mapping, if we built it rather than being handed one.
    mov rdi, [rbp - EV_OWNLOC]
    test rdi, rdi
    jz .ev_own_run
    mov qword [rbp - EV_OWNLOC], 0
    call obj_decref
.ev_own_run:
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.propagate:
    ; compile_source has already made the exception pending; a NULL Value is
    ; how a builtin reports that, and op_call unwinds from there.
    ; The locals mapping, if we built it rather than being handed one.
    mov rdi, [rbp - EV_OWNLOC]
    test rdi, rdi
    jz .ev_own_prop_0
    mov qword [rbp - EV_OWNLOC], 0
    call obj_decref
.ev_own_prop_0:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret

.bad_nargs:
    FAIL exc_TypeError_type, "eval() takes 1 to 3 arguments", .ev_own_prop_0
.bad_source:
    FAIL exc_TypeError_type, "eval() arg 1 must be a string, bytes or code object", .propagate
.ev_has_freevars:
    FAIL exc_TypeError_type, "code object passed to eval() may not contain free variables", .propagate
END_FUNC builtin_eval_fn


;; ============================================================================
;; builtin_exec_fn(args, nargs) -> Value
;;   exec(source[, globals[, locals]])
;;
;; The same namespace rules as eval, with two differences that matter: exec
;; does NOT strip leading whitespace from its source -- exec("  x=1") is an
;; IndentationError where eval("  1+1") is fine -- and it always returns None,
;; discarding whatever the module body's implicit return produced.
;; ============================================================================
DEF_FUNC builtin_exec_fn, EV_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - EV_ARGS], rdi
    extern exec_take_closure
    call exec_take_closure      ; err: nothing is held yet
    test rax, rax
    js .ev_own_prop_2
    mov [rbp - EV_CLOS], rdx
    mov [rbp - EV_NARGS], rax
    mov rdi, [rbp - EV_ARGS]
    mov rsi, rax

    test rsi, rsi
    jz .bad_nargs
    cmp rsi, 3
    ja .bad_nargs

    call ev_resolve_ns
    ERR_NULL .ev_own_prop_2     ; nothing is held yet
    mov [rbp - EV_GLOB], rax
    mov [rbp - EV_LOC], rdx
    mov [rbp - EV_OWNLOC], rcx

    mov rdi, rax
    call ev_inject_builtins
    ERR_NULL .propagate
    mov [rbp - EV_BLT], rax

    mov rdi, [rbp - EV_ARGS]
    mov rbx, [rdi]
    V_TEST_PTR rbx, rax                 ; an immediate has no ob_type; see eval
    ja .bad_source
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, code_type
    je .have_code
    mov rdi, rbx
    lea rsi, [rbp - EV_CODE]
    call comp_extract_source_buf        ; err: rax==0 && rdx!=0 jumps to .propagate
    test rax, rax
    jnz .ex_got_buf
    test rdx, rdx
    jnz .propagate
    jmp .bad_source
.ex_got_buf:
    mov qword [rbp - EV_DEC], 0
    mov r12, rax
    mov r13, [rbp - EV_CODE]
    mov [rbp - EV_ISBYTES], rdx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, edx
    mov rdx, r13
    call comp_check_source
    ERR_NULL .propagate
    cmp qword [rbp - EV_ISBYTES], 0
    je .ex_have_src
    lea rdi, [rel ev_string_name]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, r12
    mov rsi, r13
    mov rdx, rax
    xor ecx, ecx
    call comp_decode_bytes_source       ; err: tested after releasing filename
    mov [rsp], rax
    mov rdi, [rsp + 8]
    call obj_decref
    pop rax
    add rsp, 8
    test rax, rax
    jz .propagate
    cmp rax, 1
    je .ex_have_src
    mov [rbp - EV_DEC], rax
    mov r13, [rax + PyStrObject.ob_size]
    lea r12, [rax + PyStrObject.data]
.ex_have_src:

    lea rdi, [rel ev_string_name]
    call str_from_cstr_heap
    mov [rbp - EV_CODE], rax
    mov rdi, rbx
    mov rsi, rax
    call comp_audit_compile     ; err: decref filename then propagate
    test rax, rax
    jns .ex_audit_ok
    mov rdi, [rbp - EV_DEC]
    test rdi, rdi
    jz .ex_audit_drop_fn
    call obj_decref
.ex_audit_drop_fn:
    mov rdi, [rbp - EV_CODE]
    call obj_decref
    jmp .propagate
.ex_audit_ok:
    call comp_note_caller_future        ; PEP 563 is inherited; see the helper
    mov rdi, r12
    mov rsi, r13
    mov rdx, [rbp - EV_CODE]
    mov ecx, CMODE_EXEC
    call compile_source
    mov r12, rax
    mov rdi, [rbp - EV_DEC]
    test rdi, rdi
    jz .ex_no_dec
    call obj_decref
.ex_no_dec:
    mov rdi, [rbp - EV_CODE]
    call obj_decref
    test r12, r12
    jz .propagate
    mov [rbp - EV_CODE], r12
    jmp .run

.have_code:
    INCREF rbx
    mov [rbp - EV_CODE], rbx

.run:
    mov rdi, [rbp - EV_CODE]
    mov rsi, [rbp - EV_GLOB]
    mov rdx, [rbp - EV_BLT]
    mov rcx, [rbp - EV_LOC]
    mov r8, [rbp - EV_CLOS]
    call ev_run_code
    mov rbx, rax
    mov rdi, [rbp - EV_CODE]
    call obj_decref
    ; The locals mapping, if we built it rather than being handed one.
    mov rdi, [rbp - EV_OWNLOC]
    test rdi, rdi
    jz .ev_own_run
    mov qword [rbp - EV_OWNLOC], 0
    call obj_decref
.ev_own_run:
    ; A NULL result means the body raised; propagate it rather than returning
    ; None over the top of a live exception.
    test rbx, rbx
    jz .propagate
    DECREF_V rbx, rcx                   ; the body's None; exec has no result
    RET_NONE
    pop r13
    pop r12
    pop rbx
    leave
    ret

.propagate:
    ; The locals mapping, if we built it rather than being handed one.
    mov rdi, [rbp - EV_OWNLOC]
    test rdi, rdi
    jz .ev_own_prop_2
    mov qword [rbp - EV_OWNLOC], 0
    call obj_decref
.ev_own_prop_2:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret

.bad_nargs:
    FAIL exc_TypeError_type, "exec() takes 1 to 3 arguments", .ev_own_prop_2
.bad_source:
    FAIL exc_TypeError_type, "exec() arg 1 must be a string, bytes or code object", .propagate
END_FUNC builtin_exec_fn

section .rodata
ev_builtins_name: db "__builtins__", 0
ev_string_name:   db "<string>", 0

section .text
