; codegen_match.asm - the `match` statement
;
; One contract runs through everything here:
;
;   cg_pattern(pat, fail) is entered with the value to match on top of the
;   stack, and CONSUMES it either way.  On a match it falls through with the
;   pattern's names bound; on a mismatch it jumps to `fail`.
;
; Making failure consume the subject too is what keeps the nesting simple.
; CPython instead tracks how many values a pattern has left above the subject
; and pops exactly that many on each failure path (its `pc->on_top`), which
; produces tighter code and a great deal more bookkeeping.  Here the caller
; keeps its own spare copy, so no pattern ever has to know what is beneath it.
;
; A case is then:
;
;       COPY 1                  ; the spare, for the next case
;       <pattern, fail -> next>
;       [<guard>; POP_JUMP_IF_FALSE next]
;       POP_TOP                 ; drop the spare
;       <body>
;       JUMP_FORWARD end
;     next:
;
; Sub-patterns are the one place the contract needs help: UNPACK_SEQUENCE
; leaves n values on the stack, and a failure at element k has to drop the
; k+1..n that are still there.  Each sequence, mapping and class pattern builds
; a small ladder of POP_TOPs for that, one entry per depth -- the same shape as
; CPython's fail_pop.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
%include "value.inc"
%include "compiler.inc"

extern ast_at
extern comp_keep
extern ast_child
extern ast_obj_at
extern cg_body
extern cg_const
extern cg_emit
extern cg_emit_jump
extern cg_expr
extern cg_set_loc
extern cg_cmpop
extern cg_label_bind
extern cg_label_new
extern cg_nameop
extern comp_error_node
extern tuple_new
extern set_new
extern set_contains
extern set_add
extern obj_decref
extern ap_strcmp
extern none_singleton

PAT_MAX_BINDS equ 128

; PatBindCtx layout (16 bytes)
PBC_NAMES equ 0
PBC_COUNT equ 8

global cg_s_match

section .text

;; ============================================================================
;; cg_s_match(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;; ============================================================================
SM_LINE  equ 32
SM_CLINE equ 40
SM_I     equ 48
SM_N     equ 56
SM_END   equ 64
SM_NEXT  equ 72
SM_CASE  equ 80
SM_PFAIL equ 88
SM_K     equ 96
SM_BCTX  equ 120          ; 16-byte PatBindCtx at [rbp - 120]..[rbp - 105]
SM_NAMES equ 120 + PAT_MAX_BINDS * 8
SM_FRAME equ ((SM_NAMES + 15) / 16) * 16 + 8  ; + 3 pushes = 16-aligned
DEF_FUNC cg_s_match, SM_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - SM_LINE], rcx
    mov [rbp - SM_CLINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SM_N], rcx

    ; The subject, evaluated once.
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, r12
    call cg_label_new
    mov [rbp - SM_END], rax
    mov qword [rbp - SM_I], 0
.case_loop:
    mov rax, [rbp - SM_I]
    cmp rax, [rbp - SM_N]
    jae .no_more
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SM_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - SM_CASE], rax

    ; Validate the pattern (duplicate bindings, OR-branch parity, duplicate
    ; mapping literal keys, irrefutable alternatives) and collect unique bound
    ; names into SM_NAMES.
    lea rdx, [rbp - SM_NAMES]
    mov [rbp - SM_BCTX + PBC_NAMES], rdx
    mov qword [rbp - SM_BCTX + PBC_COUNT], 0
    mov rdi, rbx
    mov rsi, [rbp - SM_CASE]
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - SM_CLINE], rcx
    ; Only the last case, or a guarded one, may match everything.
    mov rcx, [rbp - SM_I]
    inc rcx
    xor edx, edx
    cmp rcx, [rbp - SM_N]
    setae dl
    cmp dword [rax + AstNode.b], 0
    setne cl
    or dl, cl
    mov [rbx + Comp.pat_irref], edx
    mov esi, [rax + AstNode.a]          ; case pattern
    mov rdi, rbx
    lea rdx, [rbp - SM_NAMES]
    lea rcx, [rbp - SM_BCTX + PBC_COUNT]
    call pat_validate
    test eax, eax
    jz .fail

    mov rdi, r12
    call cg_label_new
    mov [rbp - SM_NEXT], rax

    mov rax, [rbp - SM_BCTX + PBC_COUNT]
    test rax, rax
    jz .case_no_binds

    ; Allocate a temporary [None] * K list beneath the subject copy so partial
    ; captures never leak into local/global variables if a later sub-pattern
    ; fails.  Stack: [subject] -> [subject, buf, subject_copy].
    LOAD_NONE rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - SM_CLINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_BUILD_LIST
    mov edx, 1
    mov rcx, [rbp - SM_CLINE]
    call cg_emit
    mov rsi, [rbp - SM_BCTX + PBC_COUNT]
    V_PACK_I64 rsi, rcx
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - SM_CLINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_BINARY_OP
    mov edx, NB_MULTIPLY
    mov rcx, [rbp - SM_CLINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 2                          ; copy subject over buf
    mov rcx, [rbp - SM_CLINE]
    call cg_emit

    mov rdi, r12
    call cg_label_new
    mov [rbp - SM_PFAIL], rax

    mov rdi, rbx
    mov rsi, [rbp - SM_CASE]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - SM_PFAIL]
    lea r8, [rbp - SM_BCTX]
    mov r9d, 2                          ; buf is at 1-based depth 2
    call cg_pattern
    test eax, eax
    jz .fail

    ; Pattern succeeded: unpack buf and commit all K bindings atomically before
    ; evaluating any guard, anchored at the pattern node's source span.
    mov rdi, rbx
    mov rsi, [rbp - SM_CASE]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_UNPACK_SEQUENCE
    mov rdx, [rbp - SM_BCTX + PBC_COUNT]
    mov rcx, [rbp - SM_CLINE]
    call cg_emit
    mov qword [rbp - SM_K], 0
.commit_loop:
    mov rax, [rbp - SM_K]
    cmp rax, [rbp - SM_BCTX + PBC_COUNT]
    jae .case_guard
    lea rcx, [rbp - SM_NAMES]
    mov rdx, [rcx + rax*8]
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
    test eax, eax
    jz .fail
    inc qword [rbp - SM_K]
    jmp .commit_loop

.case_no_binds:
    mov qword [rbp - SM_PFAIL], 0
    ; A spare copy, because a pattern consumes what it is given and the next
    ; case still needs the subject.
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - SM_CLINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, [rbp - SM_CASE]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - SM_NEXT]
    xor r8d, r8d
    xor r9d, r9d
    call cg_pattern
    test eax, eax
    jz .fail

.case_guard:
    ; The guard runs with the names already bound, which is what lets it read
    ; them; a guard that fails leaves them bound, exactly as CPython does.
    mov rdi, rbx
    mov rsi, [rbp - SM_CASE]
    call ast_at
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jz .no_guard
    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    mov rdx, [rbp - SM_NEXT]
    mov rcx, [rbp - SM_CLINE]
    call cg_emit_jump
.no_guard:

    mov rdi, r12
    mov esi, OP_POP_TOP                 ; the spare
    xor edx, edx
    mov rcx, [rbp - SM_CLINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, [rbp - SM_CASE]
    call ast_at
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SM_CASE]
    call cg_body
    test eax, eax
    jz .fail
    ; Use the body's last emitted line when control falls through to the case
    ; end jump; if the preceding instruction ends with IF_NOFALL (e.g. a dead
    ; `return` inside `if False:`), the jump is only reachable via an earlier
    ; branch and must carry NO_LINE so tracing does not report the dead line.
    mov ecx, [r12 + CompUnit.lastline]
    mov rax, [r12 + CompUnit.instrs + Buf.len]
    test rax, rax
    jz .case_end_jmp_emit
    dec rax
    shl rax, INSTR_SHIFT
    add rax, [r12 + CompUnit.instrs + Buf.data]
    test byte [rax + Instr.flags], IF_NOFALL
    jnz .case_end_jmp_noline
    movzx edx, byte [rax + Instr.opcode]
    cmp edx, OP_RETURN_VALUE
    je .case_end_jmp_noline
    cmp edx, OP_RETURN_CONST
    je .case_end_jmp_noline
    cmp edx, OP_RAISE_VARARGS
    je .case_end_jmp_noline
    cmp edx, OP_RERAISE
    jne .case_end_jmp_emit
.case_end_jmp_noline:
    xor ecx, ecx
.case_end_jmp_emit:
    push rcx
    sub rsp, 8
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - SM_END]
    call cg_emit_jump
    add rsp, 8
    pop rcx
    test ecx, ecx
    jnz .case_end_jmp_done
    or byte [rax + Instr.flags], IF_NOLINE
.case_end_jmp_done:

    cmp qword [rbp - SM_PFAIL], 0
    je .bind_next
    mov rdi, r12
    mov rsi, [rbp - SM_PFAIL]
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_POP_TOP                 ; drop uncommitted bind buffer
    xor edx, edx
    mov rcx, [rbp - SM_CLINE]
    call cg_emit
.bind_next:
    mov rdi, r12
    mov rsi, [rbp - SM_NEXT]
    call cg_label_bind
    inc qword [rbp - SM_I]
    jmp .case_loop

.no_more:
    ; No case matched: the subject is dropped and control carries on.  `match`
    ; is not required to be exhaustive.
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - SM_CLINE]
    call cg_emit
    mov rdi, r12
    mov rsi, [rbp - SM_END]
    call cg_label_bind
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
END_FUNC cg_s_match

;; ============================================================================
;; cg_pattern(Comp *c, CompUnit *u, uint32_t pat, uint64_t fail) -> 1 ok, 0 err
;; Consumes the value on top of the stack; falls through on a match, jumps to
;; `fail` on a mismatch.  See the contract at the top of the file.
;; ============================================================================
CP3_FAIL  equ 32
CP3_LINE  equ 40
CP3_KIND  equ 48
CP3_A     equ 56
CP3_L1    equ 64
CP3_L2    equ 72
CP3_SLINE equ 80
CP3_SEND  equ 84
CP3_SCOL  equ 88
CP3_SECOL equ 92
CP3_BCTX  equ 104
CP3_DEPTH equ 112
CP3_FRAME equ 120         ; + 3 pushes = 144, 16-aligned
DEF_FUNC_LOCAL cg_pattern, CP3_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CP3_FAIL], rcx
    mov [rbp - CP3_BCTX], r8
    mov [rbp - CP3_DEPTH], r9

    mov eax, [r12 + CompUnit.curline]
    mov [rbp - CP3_SLINE], eax
    mov eax, [r12 + CompUnit.curend]
    mov [rbp - CP3_SEND], eax
    mov eax, [r12 + CompUnit.curcol]
    mov [rbp - CP3_SCOL], eax
    mov eax, [r12 + CompUnit.curendcol]
    mov [rbp - CP3_SECOL], eax

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CP3_LINE], rcx
    movzx ecx, byte [rax + AstNode.kind]
    mov [rbp - CP3_KIND], rcx
    mov ecx, [rax + AstNode.a]
    mov [rbp - CP3_A], rcx

    ; Capture leaves inside a compound pattern inherit the enclosing pattern's
    ; span so STORE_NAME carries the sequence/mapping/class pattern's location.
    cmp qword [rbp - CP3_KIND], AST_PAT_CAPTURE
    jne .pat_set_loc
    cmp dword [rbp - CP3_SCOL], 0
    jge .pat_loc_done
.pat_set_loc:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
.pat_loc_done:

    mov rax, [rbp - CP3_KIND]
    cmp eax, AST_PAT_CAPTURE
    je .capture
    cmp eax, AST_PAT_VALUE
    je .value
    cmp eax, AST_PAT_AS
    je .as_pattern
    cmp eax, AST_PAT_OR
    je .or_pattern
    cmp eax, AST_PAT_SEQUENCE
    je .sequence
    cmp eax, AST_PAT_MAPPING
    je .mapping
    cmp eax, AST_PAT_CLASS
    je .class_pattern
    mov rdi, rbx
    mov esi, r13d
    CSTRING rdx, "unsupported pattern"
    call comp_error_node
    jmp .fail

;; `x` binds and always matches; `_` matches and binds nothing.
.capture:
    cmp qword [rbp - CP3_A], 0
    jne .bind
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CP3_LINE]
    call cg_emit
    jmp .ok
.bind:
    mov rsi, [rbp - CP3_A]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CP3_BCTX]
    mov r8, [rbp - CP3_DEPTH]
    mov r9, [rbp - CP3_LINE]
    call pat_emit_bind
    test eax, eax
    jz .fail
    jmp .ok

;; A literal or a dotted name.  None, True and False compare by identity and
;; everything else by equality -- `case 1:` has to match True, because 1 ==
;; True, while `case True:` must not match 1.
.value:
    mov edx, [rbp - CP3_A]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    cmp byte [rax + AstNode.subkind], 0
    je .by_equality
    mov rdi, r12
    mov esi, OP_IS_OP
    xor edx, edx
    mov rcx, [rbp - CP3_LINE]
    call cg_emit
    jmp .test_bool
.by_equality:
    mov rdi, r12
    mov esi, CMPOP_EQ
    mov rdx, [rbp - CP3_LINE]
    call cg_cmpop
.test_bool:
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    mov rdx, [rbp - CP3_FAIL]
    mov rcx, [rbp - CP3_LINE]
    call cg_emit_jump
    jmp .ok

;; `p as name`: match p against a copy, then bind the original.  A failed
;; inner pattern has consumed only the copy, so the original still has to go.
.as_pattern:
    cmp qword [rbp - CP3_A], 0
    je .as_bind                         ; `_ as name` needs no test at all

    mov rdi, r12
    call cg_label_new
    mov [rbp - CP3_L1], rax             ; the inner pattern's failure
    mov rdi, r12
    call cg_label_new
    mov [rbp - CP3_L2], rax             ; past the failure block

    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - CP3_LINE]
    call cg_emit
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CP3_A]
    mov rcx, [rbp - CP3_L1]
    mov r8, [rbp - CP3_BCTX]
    mov r9, [rbp - CP3_DEPTH]
    inc r9
    call cg_pattern
    test eax, eax
    jz .fail
.as_bind:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CP3_BCTX]
    mov r8, [rbp - CP3_DEPTH]
    mov r9, [rbp - CP3_LINE]
    call pat_emit_bind
    test eax, eax
    jz .fail
    cmp qword [rbp - CP3_A], 0
    je .ok

    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - CP3_L2]
    mov rcx, [rbp - CP3_LINE]
    call cg_emit_jump
    mov rdi, r12
    mov rsi, [rbp - CP3_L1]
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_POP_TOP                 ; the original, which no one took
    xor edx, edx
    mov rcx, [rbp - CP3_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - CP3_FAIL]
    mov rcx, [rbp - CP3_LINE]
    call cg_emit_jump
    mov rdi, r12
    mov rsi, [rbp - CP3_L2]
    call cg_label_bind
    jmp .ok

.or_pattern:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CP3_FAIL]
    mov r8, [rbp - CP3_BCTX]
    mov r9, [rbp - CP3_DEPTH]
    call cg_pat_or
    jmp .ret
.sequence:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CP3_FAIL]
    mov r8, [rbp - CP3_BCTX]
    mov r9, [rbp - CP3_DEPTH]
    call cg_pat_sequence
    jmp .ret
.mapping:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CP3_FAIL]
    mov r8, [rbp - CP3_BCTX]
    mov r9, [rbp - CP3_DEPTH]
    call cg_pat_mapping
    jmp .ret
.class_pattern:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CP3_FAIL]
    mov r8, [rbp - CP3_BCTX]
    mov r9, [rbp - CP3_DEPTH]
    call cg_pat_class
    jmp .ret
.ok:
    mov eax, 1
    jmp .ret
.fail:
    xor eax, eax
.ret:
    mov ecx, [rbp - CP3_SLINE]
    mov [r12 + CompUnit.curline], ecx
    mov ecx, [rbp - CP3_SEND]
    mov [r12 + CompUnit.curend], ecx
    mov ecx, [rbp - CP3_SCOL]
    mov [r12 + CompUnit.curcol], ecx
    mov ecx, [rbp - CP3_SECOL]
    mov [r12 + CompUnit.curendcol], ecx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_pattern

;; ============================================================================
;; cg_pat_or(rdi = Comp*, rsi = CompUnit*, edx = pat, rcx = fail) -> eax = 1 ok, 0 error
;; `p1 | p2 | ...`.  Every alternative but the last matches against a copy, so
;; a failure still leaves the subject for the next one; the last consumes it.
;; ============================================================================
PR_FAIL  equ 32
PR_LINE  equ 40
PR_I     equ 48
PR_N     equ 56
PR_OK    equ 64
PR_NEXT  equ 72
PR_BCTX  equ 80
PR_DEPTH equ 88
PR_FRAME equ 104          ; + 3 pushes = 128
DEF_FUNC_LOCAL cg_pat_or, PR_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - PR_FAIL], rcx
    mov [rbp - PR_BCTX], r8
    mov [rbp - PR_DEPTH], r9

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - PR_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PR_N], rcx

    mov rdi, r12
    call cg_label_new
    mov [rbp - PR_OK], rax
    mov qword [rbp - PR_I], 0
.loop:
    mov rax, [rbp - PR_I]
    mov rcx, [rbp - PR_N]
    dec rcx
    cmp rax, rcx
    jae .last

    mov rdi, r12
    call cg_label_new
    mov [rbp - PR_NEXT], rax
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - PR_LINE]
    call cg_emit
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PR_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - PR_NEXT]
    mov r8, [rbp - PR_BCTX]
    mov r9, [rbp - PR_DEPTH]
    inc r9
    call cg_pattern
    test eax, eax
    jz .fail
    ; Matched: the spare is still below, and belongs to nobody now.
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - PR_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - PR_OK]
    mov rcx, [rbp - PR_LINE]
    call cg_emit_jump
    mov rdi, r12
    mov rsi, [rbp - PR_NEXT]
    call cg_label_bind
    inc qword [rbp - PR_I]
    jmp .loop

.last:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PR_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - PR_FAIL]
    mov r8, [rbp - PR_BCTX]
    mov r9, [rbp - PR_DEPTH]
    call cg_pattern
    test eax, eax
    jz .fail
    mov rdi, r12
    mov rsi, [rbp - PR_OK]
    call cg_label_bind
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
END_FUNC cg_pat_or

;; ============================================================================
;; cg_pat_ladder(rdi = CompUnit*, rsi = labels, rdx = n, rcx = fail, r8d = line)
;;   -> eax = 1
;; The failure ladder a destructuring pattern needs: labels[k] pops k values
;; and falls into labels[k-1], and labels[0] jumps to `fail`.  Sub-pattern k of
;; n jumps to labels[n-1-k], because that is how many of its siblings are still
;; on the stack when it gives up.
;; ============================================================================
LD_LABS  equ 16
LD_N     equ 24
LD_FAIL  equ 32
LD_LINE  equ 40
LD_I     equ 48
LD_FRAME equ 56           ; + 1 push = 64
DEF_FUNC_LOCAL cg_pat_ladder, LD_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - LD_LABS], rsi
    mov [rbp - LD_N], rdx
    mov [rbp - LD_FAIL], rcx
    mov [rbp - LD_LINE], r8
    mov rax, [rbp - LD_N]
    mov [rbp - LD_I], rax
.loop:
    cmp qword [rbp - LD_I], 0
    je .bottom
    mov rax, [rbp - LD_LABS]
    mov rcx, [rbp - LD_I]
    mov rsi, [rax + rcx*8]
    mov rdi, rbx
    call cg_label_bind
    mov rdi, rbx
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - LD_LINE]
    call cg_emit
    dec qword [rbp - LD_I]
    jmp .loop
.bottom:
    mov rax, [rbp - LD_LABS]
    mov rsi, [rax]
    mov rdi, rbx
    call cg_label_bind
    mov rdi, rbx
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - LD_FAIL]
    mov rcx, [rbp - LD_LINE]
    call cg_emit_jump
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC cg_pat_ladder

;; The most sub-patterns one destructuring pattern may have.  The failure
;; ladder is one label per depth and lives in the emitter's own frame, so it is
;; bounded rather than grown; CPython's limit here is the same order.
PAT_MAX_ITEMS equ 64

;; ============================================================================
;; cg_pat_sequence(rdi = Comp*, rsi = CompUnit*, edx = pat, rcx = fail) -> eax = 1 ok, 0 error
;;
;;     MATCH_SEQUENCE; POP_JUMP_IF_FALSE fail1
;;     GET_LEN; LOAD_CONST n; COMPARE_OP == (or >=); POP_JUMP_IF_FALSE fail1
;;     UNPACK_SEQUENCE n   (or UNPACK_EX for a starred element)
;;     <sub-pattern for each, innermost failure into the ladder>
;;
;; MATCH_SEQUENCE leaves the subject in place and pushes a flag, so the first
;; two failures still have the subject to drop -- that is ladder depth 1.
;; ============================================================================
PS2_FAIL  equ 32
PS2_LINE  equ 40
PS2_I     equ 48
PS2_N     equ 56
PS2_STAR  equ 64
PS2_BCTX  equ 72
PS2_DEPTH equ 80
PS2_LABS  equ 88 + PAT_MAX_ITEMS * 8
PS2_FRAME equ ((PS2_LABS + 15) / 16) * 16 + 8    ; + 3 pushes = 16-aligned
DEF_FUNC_LOCAL cg_pat_sequence, PS2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - PS2_FAIL], rcx
    mov [rbp - PS2_BCTX], r8
    mov [rbp - PS2_DEPTH], r9

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - PS2_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PS2_N], rcx
    mov ecx, [rax + AstNode.b]          ; 1 + the starred index, or 0
    mov [rbp - PS2_STAR], rcx
    cmp qword [rbp - PS2_N], PAT_MAX_ITEMS
    jae .too_many

    ; One ladder label per depth: 0 for "nothing left of mine", then one per
    ; sub-pattern still on the stack.
    mov rax, [rbp - PS2_N]
    inc rax
    mov [rbp - PS2_I], rax
.mklabs:
    cmp qword [rbp - PS2_I], 0
    js .labs_done
    mov rdi, r12
    call cg_label_new
    mov rcx, [rbp - PS2_I]
    lea rdx, [rbp - PS2_LABS]
    mov [rdx + rcx*8], rax
    dec qword [rbp - PS2_I]
    cmp qword [rbp - PS2_I], 0
    jge .mklabs
.labs_done:

    mov rdi, r12
    mov esi, OP_MATCH_SEQUENCE
    xor edx, edx
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    lea rax, [rbp - PS2_LABS]
    mov rdx, [rax + 8]                  ; one value of ours is still there
    mov rcx, [rbp - PS2_LINE]
    call cg_emit_jump

    ; `case [*_]` matches any sequence without calling __len__ or __iter__.
    cmp qword [rbp - PS2_STAR], 1
    jne .seq_need_len
    cmp qword [rbp - PS2_N], 1
    jne .seq_need_len
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    xor edx, edx
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_PAT_CAPTURE
    jne .seq_need_len
    cmp dword [rax + AstNode.a], 0
    jne .seq_need_len
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    jmp .matched

.seq_need_len:
    mov rdi, r12
    mov esi, OP_GET_LEN
    xor edx, edx
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    mov rax, [rbp - PS2_N]
    cmp qword [rbp - PS2_STAR], 0
    je .exact_len
    dec rax                             ; the star soaks up the rest
.exact_len:
    mov rsi, rax
    V_PACK_I64 rsi, rcx                 ; a small count is always an immediate
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    mov esi, CMPOP_EQ
    cmp qword [rbp - PS2_STAR], 0
    je .have_cmp
    mov esi, CMPOP_GE
.have_cmp:
    mov rdi, r12
    mov rdx, [rbp - PS2_LINE]
    call cg_cmpop
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    lea rax, [rbp - PS2_LABS]
    mov rdx, [rax + 8]
    mov rcx, [rbp - PS2_LINE]
    call cg_emit_jump

    ; `case []` already proved len == 0; drop the subject without iterating it.
    cmp qword [rbp - PS2_N], 0
    jne .seq_nonempty
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    jmp .matched

.seq_nonempty:
    ; Take the sequence apart.  UNPACK_SEQUENCE consumes the subject and pushes
    ; the elements so that the first is on top, which is the order the
    ; sub-patterns want.
    cmp qword [rbp - PS2_STAR], 0
    jne .unpack_ex
    mov rdi, r12
    mov esi, OP_UNPACK_SEQUENCE
    mov rdx, [rbp - PS2_N]
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    jmp .items
.unpack_ex:
    ; If the starred slot is a wildcard (`*_`), index prefix/suffix elements
    ; directly with BINARY_SUBSCR so we never iterate the whole sequence.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PS2_STAR]
    dec rdx
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_PAT_CAPTURE
    jne .unpack_ex_iter
    cmp dword [rax + AstNode.a], 0
    je .star_wildcard_subscr

.unpack_ex_iter:
    ; UNPACK_EX's oparg is (before | after << 8) round the starred element.
    mov rax, [rbp - PS2_STAR]
    dec rax                             ; the starred index
    mov rdx, [rbp - PS2_N]
    sub rdx, rax
    dec rdx                             ; how many follow it
    shl rdx, 8
    or rdx, rax
    mov rdi, r12
    mov esi, OP_UNPACK_EX
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    jmp .items

.star_wildcard_subscr:
    mov qword [rbp - PS2_I], 0
.sw_loop:
    mov rax, [rbp - PS2_I]
    cmp rax, [rbp - PS2_N]
    jae .sw_done
    mov rcx, [rbp - PS2_STAR]
    dec rcx
    cmp rax, rcx
    je .sw_next                         ; skip the wildcard *_
    push rax                            ; align + save index
    push rcx                            ; save star_idx
    ; COPY 1 (duplicate subject)
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    pop rcx                             ; star_idx
    pop rax                             ; index
    cmp rax, rcx
    ja .sw_suffix
    ; Prefix index: LOAD_CONST i; BINARY_SUBSCR
    mov rsi, rax
    V_PACK_I64 rsi, rdx
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    jmp .sw_subscr
.sw_suffix:
    ; Suffix index: GET_LEN; LOAD_CONST (n - i); BINARY_OP -; BINARY_SUBSCR
    mov rdi, r12
    mov esi, OP_GET_LEN
    xor edx, edx
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    mov rsi, [rbp - PS2_N]
    sub rsi, [rbp - PS2_I]
    V_PACK_I64 rsi, rdx
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_BINARY_OP
    mov edx, NB_SUBTRACT
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
.sw_subscr:
    mov rdi, r12
    mov esi, OP_BINARY_SUBSCR
    xor edx, edx
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PS2_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    lea rax, [rbp - PS2_LABS]
    mov rcx, [rax + 8]                  ; subject still on stack underneath
    mov r8, [rbp - PS2_BCTX]
    mov r9, [rbp - PS2_DEPTH]
    inc r9
    call cg_pattern
    test eax, eax
    jz .fail
.sw_next:
    inc qword [rbp - PS2_I]
    jmp .sw_loop
.sw_done:
    mov rdi, r12
    mov esi, OP_POP_TOP                 ; drop subject
    xor edx, edx
    mov rcx, [rbp - PS2_LINE]
    call cg_emit
    jmp .matched

.items:
    mov qword [rbp - PS2_I], 0
.item_loop:
    mov rax, [rbp - PS2_I]
    cmp rax, [rbp - PS2_N]
    jae .matched
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PS2_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    ; A starred element binds the rest as a list, so it is a plain capture of
    ; whatever UNPACK_EX left in its slot.
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - PS2_N]
    sub rcx, [rbp - PS2_I]
    dec rcx                             ; siblings still on the stack
    mov r9, [rbp - PS2_DEPTH]
    add r9, rcx
    mov r8, [rbp - PS2_BCTX]
    lea rax, [rbp - PS2_LABS]
    mov rcx, [rax + rcx*8]
    call cg_pattern
    test eax, eax
    jz .fail
    inc qword [rbp - PS2_I]
    jmp .item_loop

.matched:
    mov rdi, r12
    call cg_label_new
    mov [rbp - PS2_STAR], rax           ; reused: past the ladder
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, rax
    mov rcx, [rbp - PS2_LINE]
    call cg_emit_jump
    mov rdi, r12
    lea rsi, [rbp - PS2_LABS]
    mov rdx, [rbp - PS2_N]
    ; `case []` has no sub-patterns, but MATCH_SEQUENCE's own failure still has
    ; the subject to drop, so depth 1 must exist.
    cmp rdx, 1
    jae .have_depth
    mov edx, 1
.have_depth:
    mov rcx, [rbp - PS2_FAIL]
    mov r8, [rbp - PS2_LINE]
    call cg_pat_ladder
    mov rdi, r12
    mov rsi, [rbp - PS2_STAR]
    call cg_label_bind
    mov eax, 1
    jmp .ret

.too_many:
    mov rdi, rbx
    mov esi, r13d
    CSTRING rdx, "too many sub-patterns in one pattern"
    call comp_error_node
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_pat_sequence

;; ============================================================================
;; cg_pat_class(rdi = Comp*, rsi = CompUnit*, edx = pat, rcx = fail) -> eax = 1 ok, 0 error
;;
;;     <class>; LOAD_CONST (kwnames); MATCH_CLASS npos
;;     COPY 1; POP_JUMP_IF_NONE fail1
;;     UNPACK_SEQUENCE total
;;     <sub-pattern for each attribute, in the order MATCH_CLASS returned them>
;;
;; MATCH_CLASS does all the work of finding __match_args__ and reading the
;; attributes; it hands back a tuple of them, or None.  The positional
;; sub-patterns come first in that tuple and the keyword ones follow, which is
;; the order the parser already put them in.
;; ============================================================================
PK2_FAIL  equ 32
PK2_LINE  equ 40
PK2_I     equ 48
PK2_N     equ 56
PK2_NPOS  equ 64
PK2_DONE  equ 72
PK2_TMP   equ 80            ; a temporary held across a call
PK2_BCTX  equ 88
PK2_DEPTH equ 96
PK2_LABS  equ 104 + PAT_MAX_ITEMS * 8
PK2_FRAME equ ((PK2_LABS + 15) / 16) * 16 + 8    ; + 3 pushes = 16-aligned
DEF_FUNC_LOCAL cg_pat_class, PK2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - PK2_FAIL], rcx
    mov [rbp - PK2_BCTX], r8
    mov [rbp - PK2_DEPTH], r9

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - PK2_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PK2_N], rcx
    mov ecx, [rax + AstNode.b]
    mov [rbp - PK2_NPOS], rcx
    cmp qword [rbp - PK2_N], PAT_MAX_ITEMS
    jae .too_many

    mov rax, [rbp - PK2_N]
    inc rax
    mov [rbp - PK2_I], rax
.mklabs:
    mov rdi, r12
    call cg_label_new
    mov rcx, [rbp - PK2_I]
    lea rdx, [rbp - PK2_LABS]
    mov [rdx + rcx*8], rax
    dec qword [rbp - PK2_I]
    cmp qword [rbp - PK2_I], 0
    jge .mklabs

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]          ; the class
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    ; The keyword names, as one constant tuple.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - PK2_NPOS]
    mov r8, [rbp - PK2_N]
    call cg_pat_kwnames
    test eax, eax
    jz .fail
    mov rdx, rax
    dec rdx                             ; cg_pat_kwnames biases by one
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - PK2_LINE]
    call cg_emit

    mov rdi, r12
    mov esi, OP_MATCH_CLASS
    mov rdx, [rbp - PK2_NPOS]
    mov rcx, [rbp - PK2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - PK2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_NONE
    lea rax, [rbp - PK2_LABS]
    mov rdx, [rax + 8]                  ; the None is still there to drop
    mov rcx, [rbp - PK2_LINE]
    call cg_emit_jump

    mov rdi, r12
    mov esi, OP_UNPACK_SEQUENCE
    mov rdx, [rbp - PK2_N]
    mov rcx, [rbp - PK2_LINE]
    call cg_emit

    mov qword [rbp - PK2_I], 0
.item_loop:
    mov rax, [rbp - PK2_I]
    cmp rax, [rbp - PK2_N]
    jae .matched
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PK2_I]
    mov rdi, rbx
    call ast_child
    ; A keyword sub-pattern wraps the pattern proper; unwrap it.
    mov [rbp - PK2_TMP], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_PAT_KEYWORD
    jne .have_sub
    mov ecx, [rax + AstNode.b]
    mov [rbp - PK2_TMP], rcx
.have_sub:
    mov rdx, [rbp - PK2_TMP]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - PK2_N]
    sub rcx, [rbp - PK2_I]
    dec rcx
    mov r9, [rbp - PK2_DEPTH]
    add r9, rcx
    mov r8, [rbp - PK2_BCTX]
    lea rax, [rbp - PK2_LABS]
    mov rcx, [rax + rcx*8]
    call cg_pattern
    test eax, eax
    jz .fail
    inc qword [rbp - PK2_I]
    jmp .item_loop

.matched:
    mov rdi, r12
    call cg_label_new
    mov [rbp - PK2_DONE], rax
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, rax
    mov rcx, [rbp - PK2_LINE]
    call cg_emit_jump
    mov rdi, r12
    lea rsi, [rbp - PK2_LABS]
    mov rdx, [rbp - PK2_N]
    cmp rdx, 1
    jae .have_depth
    mov edx, 1
.have_depth:
    mov rcx, [rbp - PK2_FAIL]
    mov r8, [rbp - PK2_LINE]
    call cg_pat_ladder
    mov rdi, r12
    mov rsi, [rbp - PK2_DONE]
    call cg_label_bind
    mov eax, 1
    jmp .ret

.too_many:
    mov rdi, rbx
    mov esi, r13d
    CSTRING rdx, "too many sub-patterns in one pattern"
    call comp_error_node
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_pat_class

;; ============================================================================
;; cg_pat_kwnames(Comp *c, CompUnit *u, uint32_t pat, uint64_t npos,
;;                uint64_t n) -> rax = 1 + the const index, or 0 on error
;; The tuple of keyword names MATCH_CLASS reads, built at compile time.
;; ============================================================================
KN_NPOS  equ 32
KN_N     equ 40
KN_TUPLE equ 48
KN_I     equ 56
KN_FRAME equ 72           ; + 3 pushes = 96
DEF_FUNC_LOCAL cg_pat_kwnames, KN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - KN_NPOS], rcx
    mov [rbp - KN_N], r8

    mov rdi, r8
    sub rdi, rcx
    call tuple_new
    test rax, rax
    jz .fail
    mov [rbp - KN_TUPLE], rax

    mov rax, [rbp - KN_NPOS]
    mov [rbp - KN_I], rax
.loop:
    mov rax, [rbp - KN_I]
    cmp rax, [rbp - KN_N]
    jae .done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - KN_I]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov esi, [rax + AstNode.a]          ; the keyword's name
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .fail
    INCREF rax
    mov rdx, [rbp - KN_TUPLE]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov rcx, [rbp - KN_I]
    sub rcx, [rbp - KN_NPOS]
    mov [rdx + rcx*8], rax
    inc qword [rbp - KN_I]
    jmp .loop
.done:
    mov rdi, r12
    mov rsi, [rbp - KN_TUPLE]
    call cg_const
    inc rax                             ; bias, so index 0 is not "failed"
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_pat_kwnames

;; ============================================================================
;; cg_pat_mapping(rdi = Comp*, rsi = CompUnit*, edx = pat, rcx = fail) -> eax = 1 ok, 0 error
;;
;;     MATCH_MAPPING; POP_JUMP_IF_FALSE fail1
;;     GET_LEN; LOAD_CONST nkeys; COMPARE_OP >=; POP_JUMP_IF_FALSE fail1
;;     LOAD_CONST (keys); MATCH_KEYS
;;     COPY 1; POP_JUMP_IF_NONE fail3
;;     UNPACK_SEQUENCE nkeys
;;     <sub-pattern per value>
;;     [**rest]
;;
;; MATCH_KEYS consumes neither the subject nor the keys tuple: it pushes its
;; result on top of both, so from there on three things are in play and the
;; failure depths run to nkeys + 2 rather than nkeys.  Getting that wrong is
;; silent -- the stack ends one deep and the damage surfaces somewhere else.
;;
;; A `**rest` is built by copying the subject and deleting the keys that were
;; named; no opcode produces the remainder directly.  CPython arrives at the
;; same place through a run of SWAPs that keeps everything on the stack; going
;; through a plain copy is shorter and does the same thing.
;; ============================================================================
PM2_FAIL  equ 32
PM2_LINE  equ 40
PM2_I     equ 48
PM2_N     equ 56
PM2_NKEY  equ 64
PM2_REST  equ 72
PM2_DONE  equ 80
PM2_BCTX  equ 88
PM2_DEPTH equ 96
PM2_LABS  equ 104 + PAT_MAX_ITEMS * 8
PM2_FRAME equ ((PM2_LABS + 15) / 16) * 16 + 8    ; + 3 pushes = 16-aligned
DEF_FUNC_LOCAL cg_pat_mapping, PM2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - PM2_FAIL], rcx
    mov [rbp - PM2_BCTX], r8
    mov [rbp - PM2_DEPTH], r9

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - PM2_LINE], rcx
    mov ecx, [rax + AstNode.nchild]     ; key/pattern pairs, flattened
    mov [rbp - PM2_N], rcx
    shr rcx, 1
    mov [rbp - PM2_NKEY], rcx
    mov ecx, [rax + AstNode.b]
    mov [rbp - PM2_REST], rcx
    cmp qword [rbp - PM2_NKEY], PAT_MAX_ITEMS
    jae .too_many

    ; Ladder depths run from 0 to nkeys + 2: the subject, the keys tuple, and
    ; whatever MATCH_KEYS or UNPACK_SEQUENCE put above them.
    mov rax, [rbp - PM2_NKEY]
    add rax, 3
    mov [rbp - PM2_I], rax
.mklabs:
    mov rdi, r12
    call cg_label_new
    mov rcx, [rbp - PM2_I]
    lea rdx, [rbp - PM2_LABS]
    mov [rdx + rcx*8], rax
    dec qword [rbp - PM2_I]
    cmp qword [rbp - PM2_I], 0
    jge .mklabs

    mov rdi, r12
    mov esi, OP_MATCH_MAPPING
    xor edx, edx
    mov rcx, [rbp - PM2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    lea rax, [rbp - PM2_LABS]
    mov rdx, [rax + 8]
    mov rcx, [rbp - PM2_LINE]
    call cg_emit_jump

    ; `case {}` / `case {**rest}` has no keys: skip GET_LEN and MATCH_KEYS.
    cmp qword [rbp - PM2_NKEY], 0
    je .after_keys

    mov rdi, r12
    mov esi, OP_GET_LEN
    xor edx, edx
    mov rcx, [rbp - PM2_LINE]
    call cg_emit
    mov rsi, [rbp - PM2_NKEY]
    V_PACK_I64 rsi, rcx
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - PM2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, CMPOP_GE
    mov rdx, [rbp - PM2_LINE]
    call cg_cmpop
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    lea rax, [rbp - PM2_LABS]
    mov rdx, [rax + 8]
    mov rcx, [rbp - PM2_LINE]
    call cg_emit_jump

    ; The keys.  cg_pat_keys emits them -- one LOAD_CONST when they are all
    ; literals, and an expression apiece plus a BUILD_TUPLE when they are not.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_pat_keys
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_MATCH_KEYS
    xor edx, edx
    mov rcx, [rbp - PM2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - PM2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_NONE
    lea rax, [rbp - PM2_LABS]
    mov rdx, [rax + 24]                 ; subject, keys and the None
    mov rcx, [rbp - PM2_LINE]
    call cg_emit_jump

    mov rdi, r12
    mov esi, OP_UNPACK_SEQUENCE
    mov rdx, [rbp - PM2_NKEY]
    mov rcx, [rbp - PM2_LINE]
    call cg_emit

    mov qword [rbp - PM2_I], 0
.value_loop:
    mov rax, [rbp - PM2_I]
    cmp rax, [rbp - PM2_NKEY]
    jae .values_done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PM2_I]
    shl rdx, 1
    inc rdx                             ; the value pattern of the pair
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    ; Still on the stack: the remaining values, plus the subject and the keys
    ; tuple underneath them.
    mov rcx, [rbp - PM2_NKEY]
    sub rcx, [rbp - PM2_I]
    inc rcx
    mov r9, [rbp - PM2_DEPTH]
    add r9, rcx
    mov r8, [rbp - PM2_BCTX]
    lea rax, [rbp - PM2_LABS]
    mov rcx, [rax + rcx*8]
    call cg_pattern
    test eax, eax
    jz .fail
    inc qword [rbp - PM2_I]
    jmp .value_loop

.values_done:
    ; The keys tuple has done its work.
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - PM2_LINE]
    call cg_emit

.after_keys:
    ; The subject is still here.  With a `**rest` it becomes the remainder;
    ; otherwise it is dropped.
    cmp qword [rbp - PM2_REST], 0
    je .drop_subject
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - PM2_BCTX]
    mov r8, [rbp - PM2_DEPTH]
    call cg_pat_rest
    test eax, eax
    jz .fail
    jmp .matched
.drop_subject:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - PM2_LINE]
    call cg_emit

.matched:
    mov rdi, r12
    call cg_label_new
    mov [rbp - PM2_DONE], rax
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, rax
    mov rcx, [rbp - PM2_LINE]
    call cg_emit_jump
    mov rdi, r12
    lea rsi, [rbp - PM2_LABS]
    mov rdx, [rbp - PM2_NKEY]
    add rdx, 2                          ; the subject and the keys tuple
    cmp rdx, 3
    jae .have_depth
    mov edx, 3
.have_depth:
    mov rcx, [rbp - PM2_FAIL]
    mov r8, [rbp - PM2_LINE]
    call cg_pat_ladder
    mov rdi, r12
    mov rsi, [rbp - PM2_DONE]
    call cg_label_bind
    mov eax, 1
    jmp .ret

.too_many:
    mov rdi, rbx
    mov esi, r13d
    CSTRING rdx, "too many sub-patterns in one pattern"
    call comp_error_node
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_pat_mapping

;; ============================================================================
;; cg_pat_rest(Comp *c, CompUnit *u, uint32_t pat) -> 1 ok, 0 error
;; `**rest`: a copy of the subject with the named keys removed.  Entered with
;; the subject on top, which it consumes.
;;
;;     BUILD_MAP 0; SWAP 2; DICT_UPDATE 1     ; rest = dict(subject)
;;     for each key: COPY 1; LOAD_CONST k; DELETE_SUBSCR
;;     STORE rest
;; ============================================================================
PT3_LINE  equ 32
PT3_I     equ 40
PT3_N     equ 48
PT3_BCTX  equ 56
PT3_DEPTH equ 64
PT3_FRAME equ 72          ; + 3 pushes = 96
DEF_FUNC_LOCAL cg_pat_rest, PT3_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - PT3_BCTX], rcx
    mov [rbp - PT3_DEPTH], r8

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - PT3_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PT3_N], rcx

    mov rdi, r12
    mov esi, OP_BUILD_MAP
    xor edx, edx
    mov rcx, [rbp - PT3_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - PT3_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_DICT_UPDATE
    mov edx, 1
    mov rcx, [rbp - PT3_LINE]
    call cg_emit

    ; DICT_UPDATE pops the source, leaving the copy.
    mov qword [rbp - PT3_I], 0
.key_loop:
    mov rax, [rbp - PT3_I]
    cmp rax, [rbp - PT3_N]
    jae .store
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - PT3_LINE]
    call cg_emit
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PT3_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_DELETE_SUBSCR
    xor edx, edx
    mov rcx, [rbp - PT3_LINE]
    call cg_emit
    add qword [rbp - PT3_I], 2          ; keys sit at the even slots
    jmp .key_loop

.store:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - PT3_BCTX]
    mov r8, [rbp - PT3_DEPTH]
    mov r9, [rbp - PT3_LINE]
    call pat_emit_bind
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_pat_rest

;; ============================================================================
;; cg_pat_keys(Comp *c, CompUnit *u, uint32_t pat) -> 1 ok, 0 reported
;;
;; Emits the key tuple MATCH_KEYS looks up, leaving it on the stack.
;;
;; When every key is an AST_CONST literal (the common case), the keys are
;; folded into a single compile-time tuple constant.  Otherwise (e.g. dotted
;; names like `case {Color.RED: v}:`), each key is emitted as an expression
;; and the tuple is built at run time.  What may appear as a mapping key is
;; validated in the parser by pat_mapping_key_ok.
;; ============================================================================
PY2_TUPLE equ 32
PY2_I     equ 40
PY2_N     equ 48
PY2_LINE  equ 56          ; the pattern's line, for the ops this now emits
PY2_FRAME equ 72          ; + 3 pushes = 96
DEF_FUNC_LOCAL cg_pat_keys, PY2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov edx, [rax + AstNode.lineno]
    mov [rbp - PY2_LINE], rdx
    shr rcx, 1
    mov [rbp - PY2_N], rcx
    mov rdi, rcx
    call tuple_new
    test rax, rax
    jz .fail
    ; Arena-owned from here.  cg_const stores a borrowed reference, so the
    ; success path leaked it -- and .not_literal and .fail abandoned it
    ; without freeing it at all.
    mov rdi, rbx
    mov rsi, rax
    call comp_keep
    test rax, rax
    jz .fail
    mov [rbp - PY2_TUPLE], rax

    mov qword [rbp - PY2_I], 0
.loop:
    mov rax, [rbp - PY2_I]
    cmp rax, [rbp - PY2_N]
    jae .done
    mov rdi, rbx
    mov rsi, [rbp - PY2_I]
    call .key_node
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_CONST
    jne .not_all_const
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .fail
    INCREF_V rax, rdx
    mov rdx, [rbp - PY2_TUPLE]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov rcx, [rbp - PY2_I]
    mov [rdx + rcx*8], rax
    inc qword [rbp - PY2_I]
    jmp .loop
.done:
    ; Every key was a literal: one LOAD_CONST of a tuple built here.
    mov rdi, r12
    mov rsi, [rbp - PY2_TUPLE]
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - PY2_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

.not_all_const:
    ; One of them is not, so every key is emitted as an expression and the
    ; tuple is built at run time.  The half-filled constant tuple is left to
    ; the arena, which owns it.
    mov qword [rbp - PY2_I], 0
.expr_loop:
    mov rax, [rbp - PY2_I]
    cmp rax, [rbp - PY2_N]
    jae .expr_done
    mov rdi, rbx
    mov rsi, [rbp - PY2_I]
    call .key_node
    mov edx, eax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    inc qword [rbp - PY2_I]
    jmp .expr_loop
.expr_done:
    mov rdi, r12
    mov esi, OP_BUILD_TUPLE
    mov rdx, [rbp - PY2_N]
    mov rcx, [rbp - PY2_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

;; rdi = Comp, rsi = which pair -> eax = the key's node index
.key_node:
    push rsi
    push rsi                        ; a pair, so the calls stay aligned
    mov rsi, r13
    call ast_at
    mov rsi, rax
    pop rdx
    pop rcx
    shl rdx, 1                      ; the key half of the pair
    mov rdi, rbx
    call ast_child
    ret

.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_pat_keys

;; ============================================================================
;; pat_emit_bind(Comp *c, CompUnit *u, PyStrObject *name, PatBindCtx *bctx,
;;               uint64_t buf_depth, uint64_t line) -> eax = 1 ok, 0 err
;; Emit `buf[slot(name)] = TOS` via COPY buf_depth; LOAD_CONST slot; STORE_SUBSCR
;; when bctx != 0, or direct cg_nameop(CTX_STORE) when bctx == 0.
;; ============================================================================
PEB_NAME  equ 32
PEB_BCTX  equ 40
PEB_DEPTH equ 48
PEB_LINE  equ 56
PEB_I     equ 64
PEB_FRAME equ 72          ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL pat_emit_bind, PEB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - PEB_NAME], rdx
    mov [rbp - PEB_BCTX], rcx
    mov [rbp - PEB_DEPTH], r8
    mov [rbp - PEB_LINE], r9

    test rcx, rcx
    jz .direct_store

    ; Find slot index of `name` in bctx->names[0..bctx->count).
    mov qword [rbp - PEB_I], 0
.find_slot:
    mov rax, [rbp - PEB_BCTX]
    mov r13, [rbp - PEB_I]
    cmp r13, [rax + PBC_COUNT]
    jae .direct_store                   ; defensive fallback
    mov rcx, [rax + PBC_NAMES]
    mov rdi, [rcx + r13*8]
    add rdi, PyStrObject.data
    mov rsi, [rbp - PEB_NAME]
    add rsi, PyStrObject.data
    call ap_strcmp
    test eax, eax
    jz .have_slot
    inc qword [rbp - PEB_I]
    jmp .find_slot

.have_slot:
    mov rdi, r12
    mov esi, OP_COPY
    mov rdx, [rbp - PEB_DEPTH]
    mov rcx, [rbp - PEB_LINE]
    call cg_emit
    mov rsi, r13
    V_PACK_I64 rsi, rcx
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - PEB_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_STORE_SUBSCR
    xor edx, edx
    mov rcx, [rbp - PEB_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

.direct_store:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - PEB_NAME]
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_emit_bind

;; ============================================================================
;; pat_name_error(rdi = Comp *c, rsi = const char *before, rdx = a str the
;;                compilation owns, rcx = const char *after, r8d = node)
;;   -> eax = 0
;; Record a SyntaxError at the node with the str between the two texts.
;; ============================================================================
PNE_COMP  equ 8
PNE_NAME  equ 16
PNE_AFTER equ 24
PNE_NODE  equ 32
PNE_MSG   equ 40
PNE_FRAME equ 48
DEF_FUNC_LOCAL pat_name_error, PNE_FRAME
    mov [rbp - PNE_COMP], rdi
    mov [rbp - PNE_NAME], rdx
    mov [rbp - PNE_AFTER], rcx
    mov [rbp - PNE_NODE], r8
    extern comp_msg_start
    call comp_msg_start
    mov [rbp - PNE_MSG], rax
    mov rdi, rax
    extern comp_msg_cstr
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - PNE_NAME]
    extern comp_msg_name
    call comp_msg_name
    mov rdi, rax
    mov rsi, [rbp - PNE_AFTER]
    call comp_msg_cstr
    mov rdi, [rbp - PNE_COMP]
    mov esi, [rbp - PNE_NODE]
    mov rdx, [rbp - PNE_MSG]
    call comp_error_node
    leave
    ret
END_FUNC pat_name_error

;; ============================================================================
;; pat_add_name(Comp *c, uint32_t node, PyStrObject *name,
;;              uint64_t *names, uint64_t *nnames_ptr) -> eax = 1 ok, 0 err
;; Append `name` to `names`, rejecting duplicate bindings in the same pattern.
;; ============================================================================
PAN_NODE  equ 32
PAN_NAME  equ 40
PAN_NAMES equ 48
PAN_NPTR  equ 56
PAN_I     equ 64
PAN_FRAME equ 72          ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL pat_add_name, PAN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - PAN_NODE], rsi
    mov [rbp - PAN_NAME], rdx
    mov [rbp - PAN_NAMES], rcx
    mov [rbp - PAN_NPTR], r8
    mov qword [rbp - PAN_I], 0
.scan:
    mov rax, [rbp - PAN_NPTR]
    mov r12, [rbp - PAN_I]
    cmp r12, [rax]
    jae .append
    mov rcx, [rbp - PAN_NAMES]
    mov rdi, [rcx + r12*8]
    add rdi, PyStrObject.data
    mov rsi, [rbp - PAN_NAME]
    add rsi, PyStrObject.data
    call ap_strcmp
    test eax, eax
    jz .dup
    inc qword [rbp - PAN_I]
    jmp .scan
.append:
    cmp r12, PAT_MAX_BINDS
    jae .too_many
    mov rcx, [rbp - PAN_NAMES]
    mov rdx, [rbp - PAN_NAME]
    mov [rcx + r12*8], rdx
    inc r12
    mov rax, [rbp - PAN_NPTR]
    mov [rax], r12
    mov eax, 1
    jmp .ret
.dup:
    mov rdi, rbx
    CSTRING rsi, "multiple assignments to name '"
    mov rdx, [rbp - PAN_NAME]
    CSTRING rcx, "' in pattern"
    mov r8d, [rbp - PAN_NODE]
    call pat_name_error
    xor eax, eax
    jmp .ret
.too_many:
    mov rdi, rbx
    mov esi, [rbp - PAN_NODE]
    CSTRING rdx, "too many bound names in pattern"
    call comp_error_node
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_add_name

;; ============================================================================
;; pat_unreachable(rdi = Comp *c, esi = a capture or wildcard node) -> eax = 0
;; Record the SyntaxError for a pattern that takes everything where others
;; follow it.
;; ============================================================================
PUN_NODE  equ 8
PUN_FRAME equ 8           ; + 1 push = 16
DEF_FUNC_LOCAL pat_unreachable, PUN_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PUN_NODE], rsi
    call ast_at
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .wildcard                    ; `_`, which binds nothing
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    CSTRING rsi, "name capture '"
    mov rdx, rax
    CSTRING rcx, "' makes remaining patterns unreachable"
    mov r8d, [rbp - PUN_NODE]
    call pat_name_error
    pop rbx
    leave
    ret
.wildcard:
    mov rdi, rbx
    mov esi, [rbp - PUN_NODE]
    CSTRING rdx, "wildcard makes remaining patterns unreachable"
    call comp_error_node
    pop rbx
    leave
    ret
END_FUNC pat_unreachable

;; ============================================================================
;; pat_validate(Comp *c, uint32_t pat, uint64_t *names, uint64_t *nnames_ptr)
;;   -> eax = 1, or 0 after recording the SyntaxError
;; Validate PEP 634 static rules and collect unique bound names into `names`.
;; Comp.pat_irref says whether the pattern may match everything: a pattern
;; inside a sequence, mapping or class always may, and an alternative only in
;; the last place of an or-pattern that may itself.
;; ============================================================================
PV2_PAT   equ 32
PV2_NAMES equ 40
PV2_NPTR  equ 48
PV2_I     equ 56
PV2_N     equ 64
PV2_SEEN  equ 72
PV2_KEY   equ 80
PV2_J     equ 88
PV2_ATTR  equ 96
PV2_FRAME equ 104         ; + 3 pushes = 128, 16-aligned
DEF_FUNC_LOCAL pat_validate, PV2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - PV2_PAT], rsi
    mov [rbp - PV2_NAMES], rdx
    mov [rbp - PV2_NPTR], rcx

    mov rdi, rbx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_PAT_CAPTURE
    je .v_capture
    cmp ecx, AST_PAT_VALUE
    je .v_value
    cmp ecx, AST_PAT_AS
    je .v_as
    cmp ecx, AST_PAT_OR
    je .v_or
    cmp ecx, AST_PAT_SEQUENCE
    je .v_seq
    cmp ecx, AST_PAT_MAPPING
    je .v_mapping
    cmp ecx, AST_PAT_CLASS
    je .v_class
    jmp .v_ok

.v_capture:
    cmp dword [rbx + Comp.pat_irref], 0
    je .v_unreachable
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .v_ok                            ; wildcard '_'
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    mov rdx, rax
    mov rcx, [rbp - PV2_NAMES]
    mov r8, [rbp - PV2_NPTR]
    call pat_add_name
    jmp .v_ret
.v_value:
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_at
    cmp byte [rax + AstNode.kind], AST_JOINEDSTR
    jne .v_ok
    CSTRING rdx, "patterns may only match literals and attribute lookups"
    jmp .v_refuse
.v_two_stars:
    CSTRING rdx, "multiple starred names in sequence pattern"
.v_refuse:
    mov rdi, rbx
    mov esi, [rbp - PV2_PAT]
    call comp_error_node
    jmp .v_fail
.v_unreachable:
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    call pat_unreachable
    jmp .v_ret

.v_as:
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .v_as_name
    mov rdi, rbx
    mov rdx, [rbp - PV2_NAMES]
    mov rcx, [rbp - PV2_NPTR]
    call pat_validate
    test eax, eax
    jz .v_fail
.v_as_name:
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    mov rdx, rax
    mov rcx, [rbp - PV2_NAMES]
    mov r8, [rbp - PV2_NPTR]
    call pat_add_name
    jmp .v_ret

.v_or:
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    mov rdx, [rbp - PV2_NAMES]
    mov rcx, [rbp - PV2_NPTR]
    call pat_validate_or
    jmp .v_ret

.v_seq:
    cmp byte [rax + AstNode.subkind], 0
    jne .v_two_stars
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PV2_N], rcx
    mov qword [rbp - PV2_I], 0
.v_seq_loop:
    mov rax, [rbp - PV2_I]
    cmp rax, [rbp - PV2_N]
    jae .v_ok
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PV2_I]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - PV2_NAMES]
    mov rcx, [rbp - PV2_NPTR]
    mov dword [rbx + Comp.pat_irref], 1
    call pat_validate
    test eax, eax
    jz .v_fail
    inc qword [rbp - PV2_I]
    jmp .v_seq_loop

.v_class:
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PV2_N], rcx
    mov qword [rbp - PV2_I], 0
.v_attr_loop:
    ; No two of the attributes may be the same.
    mov rdi, [rbp - PV2_I]
    call .v_attr
    test rax, rax
    jz .v_attr_next
    mov [rbp - PV2_ATTR], rax
    mov rax, [rbp - PV2_I]
    mov [rbp - PV2_J], rax
.v_attr_other:
    inc qword [rbp - PV2_J]
    mov rdi, [rbp - PV2_J]
    cmp rdi, [rbp - PV2_N]
    jae .v_attr_next
    call .v_attr
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rbp - PV2_ATTR]
    add rsi, PyStrObject.data
    call ap_strcmp
    test eax, eax
    jnz .v_attr_other
    mov rdi, rbx
    CSTRING rsi, "attribute name repeated in class pattern: "
    mov rdx, [rbp - PV2_ATTR]
    CSTRING rcx, ""
    mov r8d, [rbp - PV2_KEY]
    call pat_name_error
    jmp .v_fail
.v_attr_next:
    inc qword [rbp - PV2_I]
    mov rax, [rbp - PV2_I]
    cmp rax, [rbp - PV2_N]
    jb .v_attr_loop
    mov qword [rbp - PV2_I], 0
.v_cls_loop:
    mov rax, [rbp - PV2_I]
    cmp rax, [rbp - PV2_N]
    jae .v_ok
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PV2_I]
    mov rdi, rbx
    call ast_child
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    cmp byte [rax + AstNode.kind], AST_PAT_KEYWORD
    jne .v_cls_sub
    mov r12d, [rax + AstNode.b]
.v_cls_sub:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - PV2_NAMES]
    mov rcx, [rbp - PV2_NPTR]
    mov dword [rbx + Comp.pat_irref], 1
    call pat_validate
    test eax, eax
    jz .v_fail
    inc qword [rbp - PV2_I]
    jmp .v_cls_loop

.v_mapping:
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PV2_N], rcx
    ; Check duplicate literal keys by Python value equality (e.g. 0 == False == 0.0 == 0j).
    call set_new
    mov [rbp - PV2_SEEN], rax
    mov qword [rbp - PV2_I], 0
.v_map_kloop:
    mov rax, [rbp - PV2_I]
    cmp rax, [rbp - PV2_N]
    jae .v_map_kdone
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PV2_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - PV2_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_JOINEDSTR
    je .v_map_badkey
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .v_map_knext
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov r12, rax
    mov rdi, [rbp - PV2_SEEN]
    mov rsi, r12
    call set_contains           ; err: checked below (literal consts are hashable)
    cmp eax, -1
    je .v_map_clear_exc
    test eax, eax
    jnz .v_map_dupkey
    mov rdi, [rbp - PV2_SEEN]
    mov rsi, r12
    call set_add                ; err: checked below
    test eax, eax
    jnz .v_map_clear_exc
.v_map_knext:
    add qword [rbp - PV2_I], 2
    jmp .v_map_kloop
.v_map_clear_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .v_map_knext
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .v_map_knext
.v_map_dupkey:
    mov rdi, [rbp - PV2_SEEN]
    call obj_decref
    ; The message has the key's repr, which the compilation keeps until the
    ; message is read.
    mov rdi, r12
    extern obj_repr
    call obj_repr
    ERR_NULL .v_fail            ; too long an int, for one; left pending
    mov rdi, rbx
    mov rsi, rax
    extern ast_obj
    call ast_obj
    mov rdi, rbx
    mov esi, eax
    call ast_obj_at
    mov r12, rax
    CSTRING rsi, "mapping pattern checks duplicate key ("
    CSTRING rcx, ")"
    mov rdx, r12
    mov r8, [rbp - PV2_PAT]
    mov rdi, rbx
    call pat_name_error
    jmp .v_fail
.v_map_badkey:
    mov rdi, [rbp - PV2_SEEN]
    call obj_decref
    CSTRING rdx, "mapping pattern keys may only match literals and attribute lookups"
    jmp .v_refuse
.v_map_kdone:
    mov rdi, [rbp - PV2_SEEN]
    call obj_decref

    ; Validate each value sub-pattern.
    mov qword [rbp - PV2_I], 0
.v_map_vloop:
    mov rax, [rbp - PV2_I]
    cmp rax, [rbp - PV2_N]
    jae .v_map_rest
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PV2_I]
    inc rdx
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - PV2_NAMES]
    mov rcx, [rbp - PV2_NPTR]
    mov dword [rbx + Comp.pat_irref], 1
    call pat_validate
    test eax, eax
    jz .v_fail
    add qword [rbp - PV2_I], 2
    jmp .v_map_vloop
.v_map_rest:
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .v_ok
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    mov rdx, rax
    mov rcx, [rbp - PV2_NAMES]
    mov r8, [rbp - PV2_NPTR]
    call pat_add_name
    jmp .v_ret

.v_ok:
    mov eax, 1
    jmp .v_ret
.v_fail:
    xor eax, eax
.v_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret

; .v_attr(rdi = the index of a child of the class pattern) -> rax = the name
; of the attribute it matches, with that pattern in PV2_KEY, or 0 for one by
; position or past the end
.v_attr:
    sub rsp, 8
    cmp rdi, [rbp - PV2_N]
    jae .v_attr_none
    mov r12, rdi
    mov rdi, rbx
    mov rsi, [rbp - PV2_PAT]
    call ast_at
    mov rsi, rax
    mov rdx, r12
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_PAT_KEYWORD
    jne .v_attr_none
    mov ecx, [rax + AstNode.b]
    mov [rbp - PV2_KEY], rcx
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    add rsp, 8
    ret
.v_attr_none:
    xor eax, eax
    add rsp, 8
    ret
END_FUNC pat_validate

;; ============================================================================
;; pat_validate_or(Comp *c, uint32_t pat, uint64_t *names, uint64_t *nnames_ptr)
;;   -> eax = 1, or 0 after recording the SyntaxError
;; Validate an OR pattern: reject irrefutable non-final branches and require
;; every alternative to bind the exact same set of names.
;; ============================================================================
PVO_PAT   equ 32
PVO_NAMES equ 40
PVO_NPTR  equ 48
PVO_N     equ 56
PVO_I     equ 64
PVO_START equ 72
PVO_CNT0  equ 80
PVO_ALTN  equ 88
PVO_IRREF equ 96          ; Comp.pat_irref, for the last alternative
PVO_J     equ 104
PVO_K     equ 112
PVO_ALT   equ 120 + PAT_MAX_BINDS * 8
PVO_FRAME equ ((PVO_ALT + 15) / 16) * 16 + 8  ; + 3 pushes = 16-aligned
DEF_FUNC_LOCAL pat_validate_or, PVO_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - PVO_PAT], rsi
    mov [rbp - PVO_NAMES], rdx
    mov [rbp - PVO_NPTR], rcx

    mov rax, [rcx]
    mov [rbp - PVO_START], rax
    mov eax, [rbx + Comp.pat_irref]
    mov [rbp - PVO_IRREF], rax
    mov dword [rbx + Comp.pat_irref], 0
    mov rdi, rbx
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - PVO_N], rcx

    ; Validate branch 0 directly into caller's names array.
    mov rsi, rax
    xor edx, edx
    mov rdi, rbx
    call ast_child
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - PVO_NAMES]
    mov rcx, [rbp - PVO_NPTR]
    call pat_validate
    test eax, eax
    jz .fail
    mov rax, [rbp - PVO_NPTR]
    mov rax, [rax]
    sub rax, [rbp - PVO_START]
    mov [rbp - PVO_CNT0], rax

    mov qword [rbp - PVO_I], 1
.alt_loop:
    mov rax, [rbp - PVO_I]
    cmp rax, [rbp - PVO_N]
    jae .done
    mov rdi, rbx
    mov rsi, [rbp - PVO_PAT]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - PVO_I]
    mov rdi, rbx
    call ast_child
    mov r12, rax

    mov qword [rbp - PVO_ALTN], 0
    xor ecx, ecx
    mov rax, [rbp - PVO_I]
    inc rax
    cmp rax, [rbp - PVO_N]
    cmove ecx, [rbp - PVO_IRREF]
    mov [rbx + Comp.pat_irref], ecx
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rbp - PVO_ALT]
    lea rcx, [rbp - PVO_ALTN]
    call pat_validate
    test eax, eax
    jz .fail
    mov rax, [rbp - PVO_ALTN]
    cmp rax, [rbp - PVO_CNT0]
    jne .diff_names
    mov qword [rbp - PVO_J], 0
.j_loop:
    mov rax, [rbp - PVO_J]
    cmp rax, [rbp - PVO_ALTN]
    jae .next_alt
    lea rcx, [rbp - PVO_ALT]
    mov r13, [rcx + rax*8]              ; candidate name in alt_i
    mov qword [rbp - PVO_K], 0
.k_loop:
    mov rax, [rbp - PVO_K]
    cmp rax, [rbp - PVO_CNT0]
    jae .diff_names
    add rax, [rbp - PVO_START]
    mov rcx, [rbp - PVO_NAMES]
    mov rdi, [rcx + rax*8]
    add rdi, PyStrObject.data
    lea rsi, [r13 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .j_next
    inc qword [rbp - PVO_K]
    jmp .k_loop
.j_next:
    inc qword [rbp - PVO_J]
    jmp .j_loop

.next_alt:
    inc qword [rbp - PVO_I]
    jmp .alt_loop

.done:
    mov eax, 1
    jmp .ret
.diff_names:
    mov rdi, rbx
    mov esi, [rbp - PVO_PAT]
    CSTRING rdx, "alternative patterns bind different names"
    call comp_error_node
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_validate_or
