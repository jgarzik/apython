; codegen_stmt.asm - Statement emitters
;
; Statement emitters leave nothing on the stack; expression emitters leave
; exactly one.  The depth pass in assemble.asm is what holds both to it, which
; is why a missing POP_TOP shows up as a co_stacksize disagreement rather than
; as a value that quietly accumulates.
;
; At module and class scope every name goes through STORE_NAME and LOAD_NAME.
; That is not a simplification: nothing there is function-like, so names live
; in the frame's locals mapping -- which is exactly the dict a caller hands to
; exec(src, d), and the reason that call works at all.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"
extern sym_finalize
extern ast_obj
extern cg_closure_tuple
extern obj_incref
extern cg_unit_init
extern asm_assemble
extern cg_unit_free
extern obj_decref

extern ast_at
extern ast_child
extern ast_obj_at
extern sym_at
extern comp_error_node
extern comp_intern_cstr
extern cg_const
extern comp_keep
extern cg_emit
extern cg_emit_jump
extern cg_emit_jump_back
extern cg_check_blocks
extern cg_loop_pop
extern cg_loop_push
extern cg_loop_top
extern cg_expr
extern cg_slice_bounds_2
extern cg_jump_if
extern cg_set_attr_loc
extern cg_set_loc
extern cg_label_bind
extern cg_label_new
extern cg_name
extern cg_nameop
extern cg_unwind_finallys
extern cg_s_asyncfor
extern cg_s_match
extern cg_s_classdef
extern cg_s_decorated
extern cg_s_try
extern cg_s_with
extern cg_s_functiondef
extern cg_s_return
extern cg_error

extern comp_empty_string
extern str_from_cstr_heap
extern tuple_new


; --- Named frame-layout constants ---
CST_LINE  equ 32
CST_I     equ 40
CST_N     equ 48
CST_TMP   equ 56
CST_TMP2  equ 64
CST_SLINE equ 72          ; the caller's location, saved field by field across
CST_SEND  equ 76          ; the emitter this statement dispatches to
CST_SCOL  equ 80
CST_SECOL equ 84
CST_FN    equ 96
CST_SPILL equ 104         ; a temporary held across a call
CST_FRAME equ 104         ; + 3 pushes = 128

section .text

;; ============================================================================
;; cg_stmt(Comp *c, CompUnit *u, uint32_t node) -> rax = 1 ok, 0 error
;; ============================================================================
DEF_FUNC_LOCAL cg_stmt, CST_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r13, r13
    jz .bad

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_COUNT
    jae .bad
    lea rcx, [rel cg_stmt_table]
    mov rax, [rcx + rax*8]
    test rax, rax
    jz .unsupported
    mov [rbx + Comp.cur_unit], r12

    ; The statement's own position, restored on the way out, so that anything
    ; emitted after a nested expression is attributed to the statement again.
    ; The four fields are contiguous, so the save is two qwords.
    mov ecx, [r12 + CompUnit.curline]
    mov [rbp - CST_SLINE], ecx
    mov ecx, [r12 + CompUnit.curend]
    mov [rbp - CST_SEND], ecx
    mov ecx, [r12 + CompUnit.curcol]
    mov [rbp - CST_SCOL], ecx
    mov ecx, [r12 + CompUnit.curendcol]
    mov [rbp - CST_SECOL], ecx
    mov [rbp - CST_FN], rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc

    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call qword [rbp - CST_FN]
    mov ecx, [rbp - CST_SLINE]
    mov [r12 + CompUnit.curline], ecx
    mov ecx, [rbp - CST_SEND]
    mov [r12 + CompUnit.curend], ecx
    mov ecx, [rbp - CST_SCOL]
    mov [r12 + CompUnit.curcol], ecx
    mov ecx, [rbp - CST_SECOL]
    mov [r12 + CompUnit.curendcol], ecx
    jmp .ret

.unsupported:
    mov rdi, rbx
    CSTRING rsi, "this statement is not supported yet"
    call cg_error
    xor eax, eax
    jmp .ret
.bad:
    mov rdi, rbx
    CSTRING rsi, "invalid syntax"
    call cg_error
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_stmt

;; ============================================================================
;; cg_body(Comp *c, CompUnit *u, uint32_t node) -> rax = 1 ok, 0 error
;; Emit every statement in a node's child list.
;; ============================================================================
;; cg_body(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
DEF_FUNC_BARE cg_body
    xor ecx, ecx
    jmp cg_body_from
END_FUNC cg_body

;; cg_body_from(Comp *c, CompUnit *u, uint32_t node, uint64_t start) -> eax = 1 ok, 0 error
global cg_body_from
DEF_FUNC cg_body_from, CST_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CST_I], rcx
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CST_N], rcx
.loop:
    mov rax, [rbp - CST_I]
    cmp rax, [rbp - CST_N]
    jae .done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CST_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_stmt
    test eax, eax
    jz .fail
    inc qword [rbp - CST_I]
    jmp .loop
.done:
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_body_from

;; ============================================================================
;; cg_store(Comp *c, CompUnit *u, uint32_t target) -> rax = 1 ok, 0 error
;;
;; Emit the store for one target, consuming the value already on the stack.
;; A tuple or list target unpacks first; a starred element inside one turns the
;; UNPACK_SEQUENCE into an UNPACK_EX whose oparg carries the counts on each
;; side of the star.
;; ============================================================================
CSV_LINE  equ 32
CSV_I     equ 40
CSV_N     equ 48
CSV_STAR  equ 56
CSV_NPTR  equ 64
CSV_FRAME equ 72          ; + 3 pushes = 96
DEF_FUNC cg_store, CSV_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov [rbp - CSV_NPTR], rax
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CSV_LINE], rcx
    movzx eax, byte [rax + AstNode.kind]

    cmp eax, AST_NAME
    je .name
    cmp eax, AST_ATTRIBUTE
    je .attribute
    cmp eax, AST_SUBSCRIPT
    je .subscript
    cmp eax, AST_TUPLE
    je .sequence
    cmp eax, AST_LIST
    je .sequence
    cmp eax, AST_STARRED
    je .starred_top
    jmp .bad

.name:
    ; A store is attributed to its target, not to the statement around it:
    ; that is where CPython draws the caret when the store itself raises.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rax, [rbp - CSV_NPTR]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rcx, [rbp - CSV_LINE]
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
    jmp .ok

.attribute:
    ; The value is already on the stack, so the object goes above it and
    ; STORE_ATTR takes them in that order.
    mov rax, [rbp - CSV_NPTR]
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_name
    push rax
    push rax                            ; twice, to keep rsp 16-byte aligned
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_attr_loc
    pop rdx
    pop rdx
    mov rdi, r12
    mov esi, OP_STORE_ATTR
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    jmp .ok

.subscript:
    mov rax, [rbp - CSV_NPTR]
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    ; Python 3.12: emit OP_STORE_SLICE for 2-arg slices (obj[start:stop] = val).
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_SLICE
    jne .subscr_store_plain
    cmp byte [rax + AstNode.subkind], 2
    jne .subscr_store_plain
    pop rdx
    pop rcx
    mov rdi, rbx
    mov rsi, r12
    call cg_slice_bounds_2
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_STORE_SLICE
    xor edx, edx
    mov rcx, [rbp - CSV_LINE]
    call cg_emit
    jmp .ok
.subscr_store_plain:
    pop rdx
    pop rcx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_STORE_SUBSCR
    xor edx, edx
    mov rcx, [rbp - CSV_LINE]
    call cg_emit
    jmp .ok

.sequence:
    mov rax, [rbp - CSV_NPTR]
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CSV_N], rcx

    ; Find a starred element, if any; its position splits the counts.
    mov qword [rbp - CSV_STAR], -1
    mov qword [rbp - CSV_I], 0
.find_star:
    mov rax, [rbp - CSV_I]
    cmp rax, [rbp - CSV_N]
    jae .have_star
    call .child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_STARRED
    jne .find_next
    cmp qword [rbp - CSV_STAR], -1
    jne .two_stars
    mov rax, [rbp - CSV_I]
    mov [rbp - CSV_STAR], rax
.find_next:
    inc qword [rbp - CSV_I]
    jmp .find_star
.have_star:

    cmp qword [rbp - CSV_STAR], -1
    jne .unpack_ex
    mov rdi, r12
    mov esi, OP_UNPACK_SEQUENCE
    mov rdx, [rbp - CSV_N]
    mov rcx, [rbp - CSV_LINE]
    call cg_emit
    jmp .store_each
.unpack_ex:
    ; The oparg packs the count before the star in the low byte (0..255) and
    ; the count after it in the upper 24 bits (0..0xFFFFFF).
    cmp qword [rbp - CSV_STAR], 256
    jae .too_many_star
    mov rax, [rbp - CSV_N]
    sub rax, [rbp - CSV_STAR]
    dec rax                             ; elements after the star
    cmp rax, 0x1000000
    jae .too_many_star
    shl rax, 8
    or rax, [rbp - CSV_STAR]
    mov rdi, r12
    mov esi, OP_UNPACK_EX
    mov rdx, rax
    mov rcx, [rbp - CSV_LINE]
    call cg_emit

.store_each:
    mov qword [rbp - CSV_I], 0
.store_loop:
    mov rax, [rbp - CSV_I]
    cmp rax, [rbp - CSV_N]
    jae .ok
    call .child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_STARRED
    jne .store_plain
    ; A starred target stores the list UNPACK_EX left in its place.
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    mov edx, [rax + AstNode.a]
.store_plain:
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .fail
    inc qword [rbp - CSV_I]
    jmp .store_loop

.too_many_star:
    mov rdi, rbx
    CSTRING rsi, "too many expressions in star-unpacking assignment"
    call cg_error
    jmp .fail

.two_stars:
    mov rdi, rbx
    mov rsi, r13
    CSTRING rdx, "multiple starred expressions in assignment"
    call comp_error_node
    jmp .fail
.starred_top:
    mov rdi, rbx
    mov rsi, r13
    CSTRING rdx, "starred assignment target must be in a list or tuple"
    call comp_error_node
    jmp .fail
.bad:
    mov rdi, rbx
    CSTRING rsi, "cannot assign to that expression"
    call cg_error
.fail:
    xor eax, eax
    jmp .ret
.ok:
    mov eax, 1
    jmp .ret

; Local: the i'th child of the target node.  Only leaf calls follow.
.child:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CSV_I]
    mov rdi, rbx
    call ast_child
    ret

.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_store

;; ============================================================================
;; Statement emitters.  All share
;;     fn(Comp *c, CompUnit *u, uint32_t node) -> rax = 1 ok, 0 error
;; and leave the stack as they found it.
;; ============================================================================

;; cg_s_expr(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; A bare expression statement: evaluate it and throw it away.
DEF_FUNC_LOCAL cg_s_expr, CST_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    ; Dead constant expression statements (outside module-level single mode)
    ; emit NOP to preserve line tracing without polluting co_consts.
    cmp dword [rbx + Comp.mode], CMODE_SINGLE
    jne .check_dead_const
    push rdx
    sub rsp, 8
    mov rdi, rbx
    mov esi, [r12 + CompUnit.scope]
    call sym_at
    add rsp, 8
    pop rdx
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    je .eval_expr
.check_dead_const:
    push rdx
    sub rsp, 8
    mov rdi, rbx
    mov esi, edx
    call ast_at
    add rsp, 8
    pop rdx
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .eval_expr
    mov rdi, rbx
    mov rsi, r12
    mov edx, r13d
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_NOP
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov eax, 1
    jmp .fail
.eval_expr:
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    pop rdx
    pop rdx
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov ecx, [r12 + CompUnit.curline]
    mov [rbp - CST_LINE], rcx

    ; In "single" mode a bare expression at MODULE level is displayed rather
    ; than discarded -- that is what makes a REPL echo, and what doctest reads
    ; its expected output from.  CPython emits CALL_INTRINSIC_1 INTRINSIC_PRINT
    ; before the POP_TOP; it calls sys.displayhook, which is where the echo
    ; and the `_` binding live.  Inside a function the statement is an
    ; ordinary discard, in single mode as in exec.
    cmp dword [rbx + Comp.mode], CMODE_SINGLE
    jne .plain_discard
    mov rdi, rbx
    mov esi, [r12 + CompUnit.scope]
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    jne .plain_discard
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, INTRINSIC_PRINT
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    test eax, eax
    jz .fail

.plain_discard:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_expr

;; cg_s_pass(Comp *c, CompUnit *u, uint32_t node) -> eax = 1
;; No instruction, but a LOCATION.  A `pass` exists to satisfy the
;; grammar, not the code generator; an empty suite is impossible, so nothing
;; needs emitting.
;;
;; It still has to record where it was.  `lastline` is what cs_return_none
;; gives the implicit return, and it only advances in cg_emit -- so a body
;; that is nothing but `pass` left it at 0, and the module's return landed on
;; line 0 where CPython puts it on the `pass`.  With no line of its own the
;; return fired no trace event, and `pdb` on such a file never saw a command.
DEF_FUNC_LOCAL cg_s_pass, CST_FRAME
    ; One push, so the 104-byte frame lands 16-aligned at the call below.
    push rbx
    mov rbx, rsi                ; the CompUnit; rdi is already the Comp
    mov rsi, rdx                ; the node
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    test ecx, ecx
    jz .csp_done
    mov rdi, rbx
    mov esi, OP_NOP
    xor edx, edx
    call cg_emit
.csp_done:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC cg_s_pass

;; cg_s_assign(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; `a = b = value`
;; The value is computed once; each extra target takes a COPY of it, because
;; assignment binds a value rather than re-evaluating an expression.
DEF_FUNC_LOCAL cg_s_assign, CST_FRAME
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
    mov [rbp - CST_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CST_N], rcx
    mov edx, [rax + AstNode.b]          ; the value
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov qword [rbp - CST_I], 0
.loop:
    mov rax, [rbp - CST_I]
    cmp rax, [rbp - CST_N]
    jae .done
    ; Every target but the last needs its own copy of the value.
    mov rax, [rbp - CST_I]
    inc rax
    cmp rax, [rbp - CST_N]
    jae .no_copy
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov rcx, [rbp - CST_LINE]
    call cg_emit
.no_copy:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CST_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .fail
    inc qword [rbp - CST_I]
    jmp .loop
.done:
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_assign

;; ============================================================================
;; cg_s_typealias(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;;
;;     LOAD_CONST 'X'
;;     LOAD_CONST None                 the type parameters, when there are none
;;     LOAD_CONST <code X>; MAKE_FUNCTION
;;     BUILD_TUPLE 3
;;     CALL_INTRINSIC_1 11             INTRINSIC_TYPEALIAS
;;     <store X>
;;
;; The value is a nested function rather than an eager expression, which is
;; the whole point of the statement form: TypeAliasType.__value__ calls it on
;; first access, so an alias may name another defined further down and
;; `type Tree = int | list[Tree]` can refer to itself.
;;
;; `type X[T] = V` still lowers its parameters away: CPython wraps the whole
;; statement in a second scope that binds them as cells, and nothing here
;; generates one.  The value function is built either way.
;; ============================================================================
CTA_LINE  equ 32
CTA_SCOPE equ 40
CTA_CODE  equ 48
CTA_NAME  equ 56
CTA_TMP   equ 64            ; a temporary held across a call
CTA_UNIT2 equ 80 + CompUnit_size
CTA_FRAME equ ((CTA_UNIT2 + 15) / 16) * 16 + 8      ; + 3 pushes = 16-aligned
DEF_FUNC_LOCAL cg_s_typealias, CTA_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    ; `type Y[T] = ...` goes through the same wrapper a generic def does,
    ; which is what binds T for the value to name.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov ecx, 2                          ; an alias
    extern cg_generic_wrap
    call cg_generic_wrap
    cmp rax, -1
    je .cta_fail
    test rax, rax
    jnz .cta_store

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CTA_LINE], rcx
    mov [r12 + CompUnit.curline], ecx
    movzx ecx, word [rax + AstNode.flags]
    mov [rbp - CTA_SCOPE], rcx

    ; The alias's name, as a constant and as the value function's co_name.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_at
    mov esi, [rax + AstNode.a]          ; the AST_NAME's object index
    mov rdi, rbx
    extern ast_written_name
    call ast_written_name
    mov [rbp - CTA_NAME], rax

    ; Settle the value scope's layout before emitting into it.
    mov rax, [rbp - CTA_SCOPE]
    mov [rbx + Comp.cur_scope], eax
    mov rdi, rbx
    mov rsi, [rbp - CTA_SCOPE]
    xor edx, edx
    call sym_finalize
    test eax, eax
    jz .cta_fail

    mov rdi, rbx
    lea rsi, [rbp - CTA_UNIT2]
    mov rdx, r13
    call cg_typealias_value
    mov [rbp - CTA_CODE], rax
    test rax, rax
    jz .cta_fail
    ; CompUnit.consts holds a BORROWED pointer, so the arena owns this one.
    mov rdi, rbx
    mov rsi, rax
    call ast_obj

    ; Back in the enclosing scope for the three constants and the call.
    mov eax, [r12 + CompUnit.scope]
    mov [rbx + Comp.cur_scope], eax

    mov rdi, r12
    mov rsi, [rbp - CTA_NAME]
    INCREF rsi
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CTA_LINE]
    call cg_emit

    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CTA_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CTA_SCOPE]
    mov rcx, [rbp - CTA_LINE]
    call cg_closure_tuple
    cmp rax, -1
    je .cta_fail
    mov [rbp - CTA_TMP], rax
    mov rdi, r12
    mov rsi, [rbp - CTA_CODE]
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CTA_LINE]
    call cg_emit
    mov rdx, [rbp - CTA_TMP]
    mov rdi, r12
    mov esi, OP_MAKE_FUNCTION
    mov rcx, [rbp - CTA_LINE]
    call cg_emit

    mov rdi, r12
    mov esi, OP_BUILD_TUPLE
    mov edx, 3
    mov rcx, [rbp - CTA_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, 11                         ; INTRINSIC_TYPEALIAS
    mov rcx, [rbp - CTA_LINE]
    call cg_emit

.cta_store:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]          ; the name, with a Store context
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .cta_fail
    mov eax, 1
.cta_fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_typealias

;; ============================================================================
;; cg_typealias_func(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;;
;;     LOAD_CONST <code X>; MAKE_FUNCTION [closure]
;;
;; The value function alone, for the generic form: the wrapper has already put
;; the name and the parameter tuple on the stack, and this completes the three
;; INTRINSIC_TYPEALIAS takes.  The closure matters here and not in the plain
;; form -- the value names the parameters, which are the wrapper's cells.
;; ============================================================================
CTF_LINE  equ 32
CTF_SCOPE equ 40
CTF_CODE  equ 48
CTF_TMP   equ 56            ; a temporary held across a call
CTF_UNIT2 equ 72 + CompUnit_size
CTF_FRAME equ ((CTF_UNIT2 + 15) / 16) * 16 + 8      ; + 3 pushes = 16-aligned
global cg_typealias_func
DEF_FUNC cg_typealias_func, CTF_FRAME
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
    mov [rbp - CTF_LINE], rcx
    movzx ecx, word [rax + AstNode.flags]
    mov [rbp - CTF_SCOPE], rcx

    mov rax, [rbp - CTF_SCOPE]
    mov [rbx + Comp.cur_scope], eax
    mov rdi, rbx
    mov rsi, [rbp - CTF_SCOPE]
    xor edx, edx
    call sym_finalize
    test eax, eax
    jz .ctf_fail

    mov rdi, rbx
    lea rsi, [rbp - CTF_UNIT2]
    mov rdx, r13
    call cg_typealias_value
    mov [rbp - CTF_CODE], rax
    test rax, rax
    jz .ctf_fail
    mov rdi, rbx
    mov rsi, rax
    call ast_obj

    mov eax, [r12 + CompUnit.scope]
    mov [rbx + Comp.cur_scope], eax

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CTF_SCOPE]
    mov rcx, [rbp - CTF_LINE]
    call cg_closure_tuple
    cmp rax, -1
    je .ctf_fail
    mov [rbp - CTF_TMP], rax
    mov rdi, r12
    mov rsi, [rbp - CTF_CODE]
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CTF_LINE]
    call cg_emit
    mov rdx, [rbp - CTF_TMP]
    mov rdi, r12
    mov esi, OP_MAKE_FUNCTION
    mov rcx, [rbp - CTF_LINE]
    call cg_emit
    mov eax, 1
    jmp .ctf_ret
.ctf_fail:
    xor eax, eax
.ctf_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_typealias_func

;; ============================================================================
;; cg_typealias_value(Comp *c, CompUnit *u, uint32_t node) -> PyCodeObject*, 0
;;
;;     RESUME 0
;;     <value>
;;     RETURN_VALUE
;;
;; A nullary function whose co_name is the alias's own, which is what a
;; traceback through a lazily evaluated alias shows.
;; ============================================================================
CTV_LINE  equ 32
CTV_SCOPE equ 40
CTV_CODE  equ 48
CTV_NAME  equ 56
CTV_FRAME equ 72            ; + 3 pushes = 96, 16-aligned
DEF_FUNC_LOCAL cg_typealias_value, CTV_FRAME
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
    mov [rbp - CTV_LINE], rcx
    movzx ecx, word [rax + AstNode.flags]
    mov [rbp - CTV_SCOPE], rcx

    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_written_name
    mov [rbp - CTV_NAME], rax
    mov rdi, rax
    call obj_incref

    mov rdi, r12
    mov rsi, [rbx + Comp.filename]
    mov rdx, [rbp - CTV_NAME]
    call cg_unit_init
    mov rax, [rbp - CTV_SCOPE]
    mov [r12 + CompUnit.scope], eax
    mov [r12 + CompUnit.comp], rbx
    mov rax, [rbp - CTV_LINE]
    mov [r12 + CompUnit.firstline], eax
    mov [r12 + CompUnit.curline], eax
    mov dword [r12 + CompUnit.flags], CO_OPTIMIZED | CO_NEWLOCALS
    mov rdi, r12
    extern cg_note_nested
    call cg_note_nested
    mov rdi, rbx
    mov rsi, r12
    mov edx, [r12 + CompUnit.scope]
    extern cg_set_qualname
    call cg_set_qualname

    ; The same prologue every other nested unit gets: MAKE_CELL for each cell
    ; this scope owns, COPY_FREE_VARS for the ones it borrows.  Without it a
    ; STORE_DEREF writes through a slot that was never boxed.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CTV_SCOPE]
    extern cg_cell_prologue
    call cg_cell_prologue
    test eax, eax
    jz .ctv_fail

    mov rdi, r12
    mov esi, OP_RESUME
    xor edx, edx
    mov rcx, [rbp - CTV_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]          ; the value expression
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .ctv_fail

    mov rdi, r12
    mov esi, OP_RETURN_VALUE
    xor edx, edx
    mov rcx, [rbp - CTV_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, r12
    call asm_assemble
    mov [rbp - CTV_CODE], rax
    mov rdi, r12
    call cg_unit_free
    mov rdi, [rbp - CTV_NAME]
    call obj_decref
    mov rax, [rbp - CTV_CODE]
    jmp .ctv_ret
.ctv_fail:
    mov rdi, r12
    call cg_unit_free
    mov rdi, [rbp - CTV_NAME]
    call obj_decref
    xor eax, eax
.ctv_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_typealias_value

;; cg_s_augassign(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; `a += b`
;;
;; The target is evaluated ONCE.  A name just loads and stores, but a subscript
;; or an attribute has an object expression -- and an index expression -- that
;; must not run twice: `d[next(it)] += 5` drew two values from the iterator,
;; and `obj().n += 5` called obj() twice.  CPython duplicates the pieces it has
;; already evaluated with COPY and puts them back in the order the store wants
;; with SWAP:
;;
;;     obj; idx; COPY 2; COPY 2; BINARY_SUBSCR; rhs; BINARY_OP; SWAP 3; SWAP 2;
;;     STORE_SUBSCR
;;     obj; COPY 1; LOAD_ATTR n; rhs; BINARY_OP; SWAP 2; STORE_ATTR n
;; ============================================================================
DEF_FUNC_LOCAL cg_s_augassign, CST_FRAME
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
    mov [rbp - CST_LINE], rcx
    movzx ecx, byte [rax + AstNode.subkind]
    mov [rbp - CST_TMP], rcx
    mov ecx, [rax + AstNode.a]
    mov [rbp - CST_TMP2], rcx

    mov rdi, rbx
    mov rsi, [rbp - CST_TMP2]
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_ATTRIBUTE
    je .aug_attr
    cmp ecx, AST_SUBSCRIPT
    je .aug_subscr

    ; A plain name: load, combine, store.  It was marked CTX_STORE by the
    ; parser, so read it as a load by temporarily treating it as an
    ; expression.
    mov rdi, rbx
    mov rsi, [rbp - CST_TMP2]
    call ast_at
    mov byte [rax + AstNode.subkind], CTX_LOAD
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_TMP2]
    call cg_expr
    test eax, eax
    jz .fail

    call .aug_rhs_and_op
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, [rbp - CST_TMP2]
    call ast_at
    mov byte [rax + AstNode.subkind], CTX_STORE
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_TMP2]
    call cg_store
    jmp .ret

.aug_attr:
    ; obj; COPY 1; LOAD_ATTR n; rhs; BINARY_OP; SWAP 2; STORE_ATTR n
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_TMP2]
    call cg_set_attr_loc
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 1
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit

    call .aug_attr_name
    mov rdx, rax
    add rdx, rdx                        ; index << 1: not the method form
    mov rdi, r12
    mov esi, OP_LOAD_ATTR
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit

    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    call .aug_rhs_and_op
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_TMP2]
    call cg_set_attr_loc
    call .aug_attr_name
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_STORE_ATTR
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov eax, 1
    jmp .ret

.aug_subscr:
    mov ecx, [rax + AstNode.b]
    mov [rbp - CST_I], rcx              ; the index expression
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, [rbp - CST_I]
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_SLICE
    jne .aug_subscr_plain
    cmp byte [rax + AstNode.subkind], 2
    jne .aug_subscr_plain

    ; 2-arg slice: obj; start; stop; COPY 3; COPY 3; COPY 3; BINARY_SLICE;
    ; rhs; BINARY_OP; SWAP 4; SWAP 3; SWAP 2; STORE_SLICE
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_I]
    call cg_slice_bounds_2
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 3
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 3
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 3
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_BINARY_SLICE
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit

    call .aug_rhs_and_op
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 4
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 3
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_STORE_SLICE
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

.aug_subscr_plain:
    ; obj; idx; COPY 2; COPY 2; BINARY_SUBSCR; rhs; BINARY_OP; SWAP 3; SWAP 2;
    ; STORE_SUBSCR
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_I]
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 2
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_COPY
    mov edx, 2
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_BINARY_SUBSCR
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit

    call .aug_rhs_and_op
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 3
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_STORE_SUBSCR
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

; Local: the right-hand side and the in-place operator.
.aug_rhs_and_op:
    sub rsp, 8
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .rhs_fail
    mov rdi, r12
    mov esi, OP_BINARY_OP
    mov rdx, [rbp - CST_TMP]
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov eax, 1
    add rsp, 8
    ret
.rhs_fail:
    xor eax, eax
    add rsp, 8
    ret

; Local: the co_names index of the attribute the target names.
.aug_attr_name:
    sub rsp, 8
    mov rdi, rbx
    mov rsi, [rbp - CST_TMP2]
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_name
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
END_FUNC cg_s_augassign

;; ============================================================================
;; cg_has_annotation(Comp *c, uint32_t node) -> rax = 1 if the block contains
;; an annotated assignment
;;
;; SETUP_ANNOTATIONS goes at the top of a module or class body that has one
;; anywhere in it, including inside an `if` or a loop -- but not inside a
;; nested def or class, which get their own.
;; ============================================================================
HA_I     equ 8
HA_N     equ 16
HA_C     equ 24
HA_K     equ 32           ; the node's kind, for the AST_FOR fix-up
HA_FRAME equ 48           ; + 2 pushes = 64
;; cg_has_annotation_body(Comp *c, uint32_t node) -> eax = 1 if found, 0 else
;; The body form skips the kind test on the node itself: a class body is the
;; classdef's own child list, and the node would otherwise stop the walk dead.
;; The caller must therefore pass a node whose clist really IS a statement list
;; -- a classdef or a module.  Handed an AST_GLOBAL it would walk that node's
;; object indices as node indices, which is the trap cg_has_annotation below
;; refuses by allow-list.
DEF_FUNC cg_has_annotation_body, HA_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    test r12, r12
    jz .hb_no
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - HA_N], rcx
    mov qword [rbp - HA_I], 0
.hb_loop:
    mov rax, [rbp - HA_I]
    cmp rax, [rbp - HA_N]
    jae .hb_no
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - HA_I]
    mov rdi, rbx
    call ast_child
    mov rsi, rax
    mov rdi, rbx
    call cg_has_annotation
    test eax, eax
    jnz .hb_yes
    inc qword [rbp - HA_I]
    jmp .hb_loop
.hb_yes:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.hb_no:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_has_annotation_body

;; ============================================================================
;; cg_has_annotation(Comp *c, uint32_t node) -> eax = 1 if found, 0 else
;; ============================================================================
DEF_FUNC cg_has_annotation, HA_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    test r12, r12
    jz .ha_no
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    mov [rbp - HA_K], rcx
    cmp ecx, AST_ANNASSIGN
    je .ha_yes
    cmp ecx, AST_FUNCTIONDEF
    je .ha_no
    cmp ecx, AST_CLASSDEF
    je .ha_no
    cmp ecx, AST_LAMBDA
    je .ha_no

    ; Only the compound statements have nested blocks in a/b/c.  Following
    ; a/b/c for every kind walks an *object* index as a node index -- the two
    ; arenas overlap -- and lands anywhere at all.
    cmp ecx, AST_IF
    je .ha_fields
    cmp ecx, AST_WHILE
    je .ha_fields
    cmp ecx, AST_FOR
    je .ha_fields
    cmp ecx, AST_TRY
    je .ha_fields
    cmp ecx, AST_WITH
    je .ha_fields
    cmp ecx, AST_MATCH
    je .ha_fields
    cmp ecx, AST_CASE
    je .ha_fields
    cmp ecx, AST_HANDLER
    je .ha_children_only
    cmp ecx, AST_BLOCK
    je .ha_children_only
    cmp ecx, AST_MODULE
    je .ha_children_only
    cmp ecx, AST_DECORATED
    je .ha_no
    ; Everything else: an allow-list, not a default-recurse.  A child list is
    ; only a list of NODES for the kinds above.  AST_GLOBAL and AST_NONLOCAL
    ; hold object indices there, and the two arenas overlap freely, so walking
    ; one as a node reads whatever sits at that index -- `global a` at module
    ; level recursed about a hundred thousand deep and segfaulted the compiler.
    ; AST_COMPARE is the same trap one size smaller: its child list interleaves
    ; raw CMPOP_* codes with node indices.
    jmp .ha_no

.ha_fields:
    mov ecx, [rax + AstNode.a]
    mov [rbp - HA_I], rcx
    mov ecx, [rax + AstNode.b]
    mov [rbp - HA_N], rcx
    mov ecx, [rax + AstNode.c]
    mov [rbp - HA_C], rcx

    mov rdi, rbx
    mov rsi, [rbp - HA_I]
    call cg_has_annotation
    test eax, eax
    jnz .ha_yes
    mov rdi, rbx
    mov rsi, [rbp - HA_N]
    call cg_has_annotation
    test eax, eax
    jnz .ha_yes
    mov rdi, rbx
    mov rsi, [rbp - HA_C]
    call cg_has_annotation
    test eax, eax
    jnz .ha_yes

    ; AST_FOR keeps its else block in clist with nchild at 0 -- a is the
    ; target, b the iterable and c the body -- so the child walk below never
    ; reaches it, and `for i in []: pass / else: x: int = 1` never emitted
    ; SETUP_ANNOTATIONS.  sym_visit has the same fix-up for the same reason.
    cmp qword [rbp - HA_K], AST_FOR
    jne .ha_children_only
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov esi, [rax + AstNode.clist]
    mov rdi, rbx
    call cg_has_annotation
    test eax, eax
    jnz .ha_yes

.ha_children_only:

    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - HA_N], rcx
    mov qword [rbp - HA_I], 0
.ha_loop:
    mov rax, [rbp - HA_I]
    cmp rax, [rbp - HA_N]
    jae .ha_no
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - HA_I]
    mov rdi, rbx
    call ast_child
    mov rsi, rax
    mov rdi, rbx
    call cg_has_annotation
    test eax, eax
    jnz .ha_yes
    inc qword [rbp - HA_I]
    jmp .ha_loop
.ha_yes:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.ha_no:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_has_annotation

;; cg_eval_drop(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; The expression's value, dropped.
DEF_FUNC_LOCAL cg_eval_drop
    push rbx
    push r12
    mov r12, rsi
    mov rsi, rdx
    push rdi
    push rdx
    call ast_at
    mov ebx, [rax + AstNode.lineno]
    pop rdx
    pop rdi
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, rbx
    call cg_emit
    mov eax, 1
.fail:
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_eval_drop

;; cg_probe_index(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; What is between the brackets of a target that nothing is stored into: each
;; bound of a slice and each element of a tuple evaluated, and dropped.
CPI_NODE  equ 8
CPI_I     equ 16
CPI_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL cg_probe_index, CPI_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - CPI_NODE], rdx
    mov qword [rbp - CPI_I], 0
    mov rsi, rdx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_SLICE
    je .bound
    cmp ecx, AST_TUPLE
    je .element
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CPI_NODE]
    call cg_eval_drop
    jmp .ret
.bound:
    mov rdi, rbx
    mov rsi, [rbp - CPI_NODE]
    call ast_at
    mov rcx, [rbp - CPI_I]
    cmp rcx, 3
    jae .ok
    inc qword [rbp - CPI_I]
    mov edx, [rax + AstNode.a + rcx*4]
    test edx, edx
    jz .bound
    mov rdi, rbx
    mov rsi, r12
    call cg_eval_drop
    test eax, eax
    jnz .bound
    jmp .ret
.element:
    mov rdi, rbx
    mov rsi, [rbp - CPI_NODE]
    call ast_at
    mov rdx, [rbp - CPI_I]
    cmp edx, [rax + AstNode.nchild]
    jae .ok
    inc qword [rbp - CPI_I]
    mov rdi, rbx
    mov rsi, rax
    call ast_child
    mov edx, eax
    mov rdi, rbx
    mov rsi, r12
    call cg_probe_index
    test eax, eax
    jnz .element
    jmp .ret
.ok:
    mov eax, 1
.ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_probe_index

;; cg_s_annassign(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; `x: T` and `x: T = v`
;;
;; At module and class scope the annotation is evaluated and recorded in
;; __annotations__, which is what makes `x: Undefined` a NameError and what
;; dataclasses reads.  Inside a function it is not evaluated at all, as
;; CPython does.  Nothing was evaluated anywhere, so a bad annotation was
;; silently accepted and __annotations__ never existed.
;;
;;     <annotation>; LOAD_NAME __annotations__; LOAD_CONST 'x'; STORE_SUBSCR
;; ============================================================================
DEF_FUNC_LOCAL cg_s_annassign, CST_FRAME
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
    mov [rbp - CST_LINE], rcx
    mov ecx, [rax + AstNode.c]
    mov [rbp - CST_TMP], rcx
    test ecx, ecx
    jz .no_value

    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .fail
    jmp .target_done
.no_value:
    ; A target that is not a name is still looked at, in any kind of block:
    ; `a[f()]: int` calls f, and `a.b: int` needs a.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    mov edx, [rax + AstNode.b]
    mov [rbp - CST_SPILL], rdx
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    cmp ecx, AST_ATTRIBUTE
    je .probe_object
    cmp ecx, AST_SUBSCRIPT
    jne .target_done
    call cg_eval_drop
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_SPILL]
    call cg_probe_index
    test eax, eax
    jz .fail
    jmp .target_done
.probe_object:
    call cg_eval_drop
    test eax, eax
    jz .fail
.target_done:

    ; Only a module or class body evaluates the annotation.
    mov rdi, rbx
    mov esi, [r12 + CompUnit.scope]     ; a dword field
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_FUNCTION
    je .ann_done

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]          ; the annotation expression
    test edx, edx
    jz .ann_done
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CST_LINE]
    extern cg_annotation
    call cg_annotation                  ; PEP 563 turns this into its text
    test eax, eax
    jz .fail

    ; A simple name is recorded; anything else is evaluated and dropped.  A
    ; PARENTHESISED name is not simple either -- `(x): int = 1` records
    ; nothing in CPython -- and the parser leaves that bit in the node's
    ; subkind, since (x) and x are otherwise the same Name node.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    cmp byte [rax + AstNode.subkind], 0
    jne .ann_discard
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, rdx
    mov [rbp - CST_SPILL], rdx
    call ast_at
    mov rdx, [rbp - CST_SPILL]
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_NAME
    jne .ann_discard

    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_const
    mov [rbp - CST_I], rax

    mov rdi, rbx
    lea rsi, [rel cg_annotations_dunder]
    call comp_intern_cstr
    test rax, rax
    jz .fail
    mov rdi, r12
    mov rsi, rax
    call cg_name
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_NAME
    mov rcx, [rbp - CST_LINE]
    call cg_emit

    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rdx, [rbp - CST_I]
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_STORE_SUBSCR
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    jmp .ann_done

.ann_discard:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit

.ann_done:
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_annassign

;; cg_s_delete(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; `del a, b[0]`
DEF_FUNC_LOCAL cg_s_delete, CST_FRAME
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
    mov [rbp - CST_N], rcx
    mov qword [rbp - CST_I], 0
.loop:
    mov rax, [rbp - CST_I]
    cmp rax, [rbp - CST_N]
    jae .done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CST_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_delete_target
    test eax, eax
    jz .fail
    inc qword [rbp - CST_I]
    jmp .loop
.done:
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_delete

;; cg_delete_target(Comp *c, CompUnit *u, uint32_t target) -> 1 ok, 0 error
DEF_FUNC_LOCAL cg_delete_target, CST_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    ; What deletes each target is placed at the target.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CST_LINE], rcx
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_NAME
    je .name
    cmp eax, AST_ATTRIBUTE
    je .attribute
    cmp eax, AST_SUBSCRIPT
    je .subscript
    cmp eax, AST_TUPLE
    je .sequence
    cmp eax, AST_LIST
    je .sequence
    jmp .bad

.sequence:
    ; `del (a, b)` and `del [a, b]` delete each element: the parentheses are
    ; grouping, not a target of their own.  (rax holds the kind by now, not
    ; the node.)
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CST_N], rcx
    mov qword [rbp - CST_I], 0
.seq_loop:
    mov rax, [rbp - CST_I]
    cmp rax, [rbp - CST_N]
    jae .ok
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CST_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_delete_target
    test eax, eax
    jz .fail
    inc qword [rbp - CST_I]
    jmp .seq_loop

.name:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rcx, [rbp - CST_LINE]
    mov [r12 + CompUnit.curline], ecx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_DEL
    xor r8d, r8d
    call cg_nameop
    jmp .ok
.attribute:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_attr_loc
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_name
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_DELETE_ATTR
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    jmp .ok
.subscript:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_DELETE_SUBSCR
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    jmp .ok
.bad:
    mov rdi, rbx
    CSTRING rsi, "cannot delete that expression"
    call cg_error
.fail:
    xor eax, eax
    jmp .ret
.ok:
    mov eax, 1
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_delete_target

;; cg_s_scope(Comp *c, CompUnit *u, uint32_t node) -> eax = 1
;; `global x` / `nonlocal x` emit nothing; they are declarations
;; the symbol table reads, not instructions.
DEF_FUNC_LOCAL cg_s_scope, CST_FRAME
    mov eax, 1
    leave
    ret
END_FUNC cg_s_scope

;; cg_s_assert(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; `assert test, msg`
;;     <test>; POP_JUMP_IF_TRUE end
;;     LOAD_ASSERTION_ERROR; [<msg>; CALL 0]; RAISE_VARARGS 1
;;   end:
DEF_FUNC_LOCAL cg_s_assert, CST_FRAME
    push rbx
    push r12
    push r13
    extern main_sysflags
    mov rax, [gs:ThreadState.comp_optimize_override]
    test rax, rax
    jnz .csa_opt_override
    movzx eax, byte [rel main_sysflags + SF_OPTIMIZE]
    jmp .csa_opt_check
.csa_opt_override:
    dec rax
.csa_opt_check:
    test eax, eax
    jz .csa_emit
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
.csa_emit:
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CST_LINE], rcx

    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_TMP], rax

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    ; Warn on `assert (a, b)` (a non-empty tuple test is always truthy,
    ; whether kept as AST_TUPLE or constant-folded into an AST_CONST tuple).
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov esi, edx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_TUPLE
    je .csa_chk_tuple_node
    cmp ecx, AST_CONST
    jne .csa_no_warn
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .csa_no_warn
    V_TEST_PTR rax, rcx
    ja .csa_no_warn
    extern tuple_type
    IS_OBJ_TYPE rax, tuple_type
    jne .csa_no_warn
    cmp qword [rax + PyTupleObject.ob_size], 0
    je .csa_no_warn
    jmp .csa_do_warn
.csa_chk_tuple_node:
    cmp dword [rax + AstNode.nchild], 0
    je .csa_no_warn
.csa_do_warn:
    mov rdi, rbx
    CSTRING rsi, "assertion is always true, perhaps remove parentheses?"
    mov edx, [rbp - CST_LINE]
    extern comp_warn
    call comp_warn
.csa_no_warn:
    pop rdx
    pop rdx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_TRUE
    mov rdx, [rbp - CST_TMP]
    mov rcx, [rbp - CST_LINE]
    call cg_emit_jump

    mov rdi, r12
    mov esi, OP_LOAD_ASSERTION_ERROR
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.b]
    mov [rbp - CST_TMP2], rcx
    test ecx, ecx
    jz .no_msg
    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    ; With a message, LOAD_ASSERTION_ERROR sits in the callable slot and the
    ; message in the one a bound method's self would occupy, so CALL's oparg
    ; counts zero further arguments.  Without one there is nothing to call:
    ; RAISE_VARARGS instantiates the class itself.
    mov rdi, r12
    mov esi, OP_CALL
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
.no_msg:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]          ; test expression span for RAISE_VARARGS
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_RAISE_VARARGS
    mov edx, 1
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit

    mov rdi, r12
    mov rsi, [rbp - CST_TMP]
    call cg_label_bind
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_assert

;; cg_s_raise(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; `raise`, `raise E`, `raise E from F`
;; RAISE_VARARGS' oparg is simply how many operands were pushed.
DEF_FUNC_LOCAL cg_s_raise, CST_FRAME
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
    mov [rbp - CST_LINE], rcx
    mov qword [rbp - CST_N], 0

    mov ecx, [rax + AstNode.a]
    test ecx, ecx
    jz .emit
    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov qword [rbp - CST_N], 1

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jz .emit
    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov qword [rbp - CST_N], 2
.emit:
    mov rdi, r12
    mov esi, OP_RAISE_VARARGS
    mov rdx, [rbp - CST_N]
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_raise

;; ============================================================================
;; cg_load_const_int(CompUnit *u, int64_t v, int line) -> nothing
;; A small integer constant, for the import level and similar fixed operands.
;; ============================================================================
DEF_FUNC_LOCAL cg_load_const_int, 16          ; + 2 pushes = 32
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rdx
    mov rax, rsi
    V_PACK_I64 rax, rcx
    mov rdi, rbx
    mov rsi, rax
    call cg_const
    mov rdx, rax
    mov rdi, rbx
    mov esi, OP_LOAD_CONST
    mov rcx, r12
    call cg_emit
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_load_const_int

;; ============================================================================
;; cg_load_none(CompUnit *u, int line) -> nothing
;; ============================================================================
DEF_FUNC_LOCAL cg_load_none, 16          ; + 2 pushes = 32
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, rbx
    call cg_const
    mov rdx, rax
    mov rdi, rbx
    mov esi, OP_LOAD_CONST
    mov rcx, r12
    call cg_emit
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_load_none

;; ============================================================================
;; cg_s_import(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; `import a.b as c`
;;
;;     LOAD_CONST 0        ; the relative level: absolute
;;     LOAD_CONST None     ; no fromlist
;;     IMPORT_NAME "a.b"
;;     STORE_NAME ...
;;
;; Without an `as`, a dotted import binds the TOP package -- `import a.b` binds
;; `a`, not `a.b` -- because the submodule is reached through the attribute.
;; With an `as` it binds the final module, which needs an IMPORT_FROM walk.
;; ============================================================================
CIM_LINE  equ 32
CIM_I     equ 40
CIM_N     equ 48
CIM_ALIAS equ 56
CIM_TARGET equ 64         ; the `as` name's object index
CIM_J     equ 72          ; which dotted component the walk is on
CIM_TMP   equ 80          ; a temporary held across a call
CIM_FRAME equ 88          ; + 3 pushes = 112
DEF_FUNC_LOCAL cg_s_import, CIM_FRAME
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
    mov [rbp - CIM_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CIM_N], rcx
    mov qword [rbp - CIM_I], 0

.loop:
    mov rax, [rbp - CIM_I]
    cmp rax, [rbp - CIM_N]
    jae .done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CIM_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - CIM_ALIAS], rax

    mov rdi, r12
    xor esi, esi
    mov rdx, [rbp - CIM_LINE]
    call cg_load_const_int
    mov rdi, r12
    mov rsi, [rbp - CIM_LINE]
    call cg_load_none

    mov rdi, rbx
    mov rsi, [rbp - CIM_ALIAS]
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_name
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_IMPORT_NAME
    mov rcx, [rbp - CIM_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, [rbp - CIM_ALIAS]
    call ast_at
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jnz .with_as

    ; The name this import binds, through the symbol table like any other
    ; assignment.  STORE_NAME unconditionally wrote into a locals mapping that
    ; a function frame does not have, so `def f(): import sys` left sys empty.
    mov esi, [rax + AstNode.c]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rcx, [rbp - CIM_LINE]
    mov [r12 + CompUnit.curline], ecx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
    test eax, eax
    jz .fail
    jmp .next

.with_as:
    ; `import a.b.c as n` binds the *submodule*, not the top package: after
    ; IMPORT_NAME leaves `a` on the stack, each remaining component is walked
    ; with IMPORT_FROM.  Storing the IMPORT_NAME result straight into `n` gave
    ; `import os.path as p` the `os` module.
    mov [rbp - CIM_TARGET], rcx
    mov qword [rbp - CIM_J], 1
.from_loop:
    mov rdi, rbx
    mov rsi, [rbp - CIM_ALIAS]
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    mov rcx, [rbp - CIM_J]
    call cg_name_component
    cmp rax, -1
    je .from_done
    mov [rbp - CIM_TMP], rax
    ; Everything but the first walk step leaves the previous module behind.
    cmp qword [rbp - CIM_J], 1
    je .no_shift
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - CIM_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CIM_LINE]
    call cg_emit
.no_shift:
    mov rdx, [rbp - CIM_TMP]
    mov rdi, r12
    mov esi, OP_IMPORT_FROM
    mov rcx, [rbp - CIM_LINE]
    call cg_emit
    inc qword [rbp - CIM_J]
    jmp .from_loop
.from_done:

    mov rsi, [rbp - CIM_TARGET]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rcx, [rbp - CIM_LINE]
    mov [r12 + CompUnit.curline], ecx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
    test eax, eax
    jz .fail
    ; The package IMPORT_NAME left behind, if the walk ever ran.
    cmp qword [rbp - CIM_J], 1
    je .next
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CIM_LINE]
    call cg_emit
.next:
    inc qword [rbp - CIM_I]
    jmp .loop
.done:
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
END_FUNC cg_s_import

;; ============================================================================
;; cg_name_component(Comp *c, CompUnit *u, PyStrObject *dotted, uint64_t i)
;;   -> co_names index of the i-th dot-separated component, or -1 if there is
;;      no such component.  `import a.b.c as n` walks 1, 2, ... with it.
;; ============================================================================
CNC_COMP  equ 8
CNC_UNIT  equ 16
CNC_I     equ 24
CNC_FRAME equ 48          ; + 2 pushes = 56
DEF_FUNC_LOCAL cg_name_component, CNC_FRAME
    push rbx
    push r12
    mov [rbp - CNC_COMP], rdi
    mov [rbp - CNC_UNIT], rsi
    mov [rbp - CNC_I], rcx
    lea rbx, [rdx + PyStrObject.data]
    mov r12, [rdx + PyStrObject.ob_size]

    xor ecx, ecx                        ; byte position
    xor r8d, r8d                        ; component number
.find_start:
    cmp r8, [rbp - CNC_I]
    jae .have_start
.scan_dot:
    cmp rcx, r12
    jae .none
    cmp byte [rbx + rcx], '.'
    je .past_dot
    inc rcx
    jmp .scan_dot
.past_dot:
    inc rcx
    inc r8
    jmp .find_start
.have_start:
    cmp rcx, r12
    jae .none
    mov r9, rcx
.scan_end:
    cmp rcx, r12
    jae .have_end
    cmp byte [rbx + rcx], '.'
    je .have_end
    inc rcx
    jmp .scan_end
.have_end:
    ; comp_intern_keep, not comp_intern: CompUnit.names holds a borrowed
    ; pointer, so the string has to outlive this call.
    mov rdi, [rbp - CNC_COMP]
    lea rsi, [rbx + r9]
    mov rdx, rcx
    sub rdx, r9
    extern comp_intern_keep
    call comp_intern_keep
    test rax, rax
    jz .none
    mov rdi, [rbp - CNC_UNIT]
    mov rsi, rax
    call cg_name
    pop r12
    pop rbx
    leave
    ret
.none:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_name_component

;; ============================================================================
;; cg_s_importfrom(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; `from a import b as c` and `from . import x`
;;
;;     LOAD_CONST <level>
;;     LOAD_CONST ('b', ...)      ; the fromlist, as a constant tuple
;;     IMPORT_NAME "a"
;;     IMPORT_FROM b ; STORE_NAME c   (repeated)
;;     POP_TOP                    ; drop the module itself
;;
;; `from m import *` is CALL_INTRINSIC_1 INTRINSIC_IMPORT_STAR instead, which
;; consumes the module rather than leaving it.
;; ============================================================================
CIF_LINE  equ 32
CIF_I     equ 40
CIF_N     equ 48
CIF_ALIAS equ 56
CIF_FRAME equ 72          ; + 3 pushes = 96
DEF_FUNC_LOCAL cg_s_importfrom, CIF_FRAME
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
    mov [rbp - CIF_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CIF_N], rcx
    cmp dword [rax + AstNode.c], 0
    jne .late_future

    ; level
    movzx esi, byte [rax + AstNode.subkind]
    mov rdi, r12
    mov rdx, [rbp - CIF_LINE]
    call cg_load_const_int

    ; Is this the star form?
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
    movzx eax, byte [rax + AstNode.subkind]
    cmp eax, 1
    je .star

    ; The fromlist, as one constant tuple of names.
    mov rdi, rbx
    mov rsi, r13
    call cg_fromlist_tuple
    test rax, rax
    jz .fail
    ; The tuple is owned and cg_const stores a borrowed reference, so hand it
    ; to the arena: comp_free releases it however the compilation ended.
    mov rdi, rbx
    mov rsi, rax
    call comp_keep
    mov rdi, r12
    mov rsi, rax
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CIF_LINE]
    call cg_emit
    jmp .import_name

.star:
    ; CPython still passes a fromlist of ('*',) so the import machinery knows.
    mov rdi, rbx
    mov rsi, r13
    call cg_fromlist_star
    test rax, rax
    jz .fail
    ; The tuple is owned and cg_const stores a borrowed reference, so hand it
    ; to the arena: comp_free releases it however the compilation ended.
    mov rdi, rbx
    mov rsi, rax
    call comp_keep
    mov rdi, r12
    mov rsi, rax
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CIF_LINE]
    call cg_emit

.import_name:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.a]
    test ecx, ecx
    jz .empty_module
    mov esi, ecx
    mov rdi, rbx
    call ast_obj_at
    jmp .have_module
.empty_module:
    ; `from . import x` has no module name; IMPORT_NAME still wants one.
    mov rdi, rbx
    call comp_empty_string
.have_module:
    mov rdi, r12
    mov rsi, rax
    call cg_name
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_IMPORT_NAME
    mov rcx, [rbp - CIF_LINE]
    call cg_emit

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
    movzx eax, byte [rax + AstNode.subkind]
    cmp eax, 1
    jne .each_name

    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, INTRINSIC_IMPORT_STAR
    mov rcx, [rbp - CIF_LINE]
    call cg_emit
    ; The intrinsic is net zero -- it consumes the module and pushes None --
    ; so the module has to be popped.  Without this every `from m import *`
    ; grew the stack by one, and inside a loop the depth worklist grew
    ; without bound.
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CIF_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

.each_name:
    mov qword [rbp - CIF_I], 0
.loop:
    mov rax, [rbp - CIF_I]
    cmp rax, [rbp - CIF_N]
    jae .finish
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CIF_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - CIF_ALIAS], rax

    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_name
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_IMPORT_FROM
    mov rcx, [rbp - CIF_LINE]
    call cg_emit

    ; Bind under the `as` name when there is one, else its own.
    mov rdi, rbx
    mov rsi, [rbp - CIF_ALIAS]
    call ast_at
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jnz .bind
    mov ecx, [rax + AstNode.a]
.bind:
    mov esi, ecx
    mov rdi, rbx
    call ast_obj_at
    mov rdx, rax
    mov rcx, [rbp - CIF_LINE]
    mov [r12 + CompUnit.curline], ecx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_STORE
    xor r8d, r8d
    call cg_nameop
    test eax, eax
    jz .fail
    inc qword [rbp - CIF_I]
    jmp .loop

.finish:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CIF_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret
.late_future:
    mov rdi, rbx
    mov rsi, r13
    CSTRING rdx, "from __future__ imports must occur at the beginning of the file"
    call comp_error_node
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_importfrom

;; ============================================================================
;; cg_fromlist_tuple(Comp *c, uint32_t node) -> rax = an owned tuple, or 0
;; The names a `from ... import ...` asks for, as one constant.
;; ============================================================================
FT_TUP   equ 24
FT_I     equ 32
FT_N     equ 40
FT_FRAME equ 40           ; + 3 pushes = 64
DEF_FUNC_LOCAL cg_fromlist_tuple, FT_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - FT_N], rcx
    mov rdi, rcx
    call tuple_new
    test rax, rax
    jz .fail
    mov [rbp - FT_TUP], rax
    mov r12, [rax + PyTupleObject.ob_item]
    mov qword [rbp - FT_I], 0
.loop:
    mov rax, [rbp - FT_I]
    cmp rax, [rbp - FT_N]
    jae .done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - FT_I]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rcx, [rbp - FT_I]
    mov [r12 + rcx*8], rax
    INCREF_V rax, rdx
    inc qword [rbp - FT_I]
    jmp .loop
.done:
    mov rax, [rbp - FT_TUP]
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_fromlist_tuple

;; ============================================================================
;; cg_fromlist_star(Comp *c, uint32_t node) -> rax = the tuple ('*',)
;; The import machinery keys off this to know a star import was asked for.
;; ============================================================================
DEF_FUNC_LOCAL cg_fromlist_star, 16          ; + 2 pushes = 32
    push rbx
    push r12
    mov rbx, rdi
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .fail
    mov r12, rax
    lea rdi, [rel cg_star_name]
    call str_from_cstr_heap
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov [rdx], rax
    mov rax, r12
.fail:
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_fromlist_star

;; ============================================================================
;; cg_block(Comp *c, CompUnit *u, uint32_t block) -> rax = 1 ok, 0 error
;; An absent clause is node 0 and emits nothing, which is how a missing `else`
;; stays distinct from an empty one.
;; ============================================================================
DEF_FUNC cg_block               ; no frame: it uses no slot, and one here
                                ; would misalign rsp at the cg_body call
    test rdx, rdx
    jz .empty
    call cg_body
    leave
    ret
.empty:
    mov eax, 1
    leave
    ret
END_FUNC cg_block

;; ============================================================================
;; cg_s_if(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; if / elif / else
;;
;;     <test>; POP_JUMP_IF_FALSE orelse
;;     <body>; JUMP_FORWARD end
;;   orelse:
;;     <else>
;;   end:
;;
;; An `elif` arrives here as an `if` nested in the else block, so a chain of
;; any length needs nothing extra.
;; ============================================================================
DEF_FUNC_LOCAL cg_s_if, CST_FRAME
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
    mov [rbp - CST_LINE], rcx

    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_TMP], rax            ; orelse
    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_TMP2], rax           ; end

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CST_TMP]
    xor r8d, r8d                        ; jump if false
    call cg_jump_if
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.c]          ; the body block
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jz .no_else                         ; nothing to jump over
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - CST_TMP2]
    xor ecx, ecx                        ; synthetic jump: NO_LINE (matches CPython)
    call cg_emit_jump
.no_else:
    mov rdi, r12
    mov rsi, [rbp - CST_TMP]
    call cg_label_bind

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - CST_TMP2]
    call cg_label_bind
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_if

;; ============================================================================
;; cg_s_while(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; while / else
;;
;;   top:  <test>; POP_JUMP_IF_FALSE orelse
;;         <body>; JUMP_BACKWARD top
;;   orelse: <else>
;;   end:
;;
;; The `else` clause runs when the condition finally fails, NOT when the loop
;; is broken out of -- which is why `break` targets `end` and the falling-off
;; path targets `orelse`.  CPython additionally duplicates the test to rotate
;; the loop; that is an optimization, and this shape is the one it optimizes.
;; ============================================================================
DEF_FUNC_LOCAL cg_s_while, CST_FRAME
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
    mov [rbp - CST_LINE], rcx

    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_I], rax              ; loop (continue target)
    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_N], rax              ; body
    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_TMP], rax            ; anchor (orelse)
    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_TMP2], rax           ; end

    mov rdi, r12
    mov rsi, [rbp - CST_I]
    call cg_label_bind

    ; Loop-rotated `while` matching CPython 3.12 compiler_while: evaluate the
    ; test once on entry (jumping to anchor on false), run the body, then
    ; re-test at the bottom (jumping to anchor on false, else JUMP_BACKWARD to
    ; body).  Matches CPython's trace line events for one-line while loops and
    ; eliminates the redundant top-of-loop unconditional back-edge.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CST_TMP]
    xor r8d, r8d                        ; jump if false
    call cg_jump_if
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - CST_N]
    call cg_label_bind

    mov rdi, r12
    mov rsi, [rbp - CST_TMP2]           ; break
    mov rdx, [rbp - CST_I]              ; continue
    xor ecx, ecx                        ; nothing to pop
    call cg_loop_push
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_check_blocks
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.c]
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    mov [rbp - CST_SPILL], rax
    mov rdi, r12
    call cg_loop_pop
    mov rax, [rbp - CST_SPILL]
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CST_TMP]
    xor r8d, r8d                        ; jump if false to anchor
    call cg_jump_if
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_JUMP_BACKWARD
    mov rdx, [rbp - CST_N]
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit_jump_back

    mov rdi, r12
    mov rsi, [rbp - CST_TMP]
    call cg_label_bind
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - CST_TMP2]
    call cg_label_bind
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_while

;; ============================================================================
;; cg_s_for(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; for / else
;;
;;         <iter>; GET_ITER
;;   top:  FOR_ITER exit
;;         <store target>; <body>; JUMP_BACKWARD top
;;   exit: END_FOR
;;         <else>
;;   end:
;;
;; FOR_ITER's target is the END_FOR itself, not what follows it: the
;; interpreter adds one to the delta so the exhausted path lands past it.  The
;; iterator stays on the stack across the body, so `break` has to drop it while
;; `continue` -- which jumps back to a FOR_ITER that still wants it -- does not.
;; ============================================================================
DEF_FUNC_LOCAL cg_s_for, CST_FRAME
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
    mov [rbp - CST_LINE], rcx

    ; `async for` shares nothing with this loop but its AST node: its exit edge
    ; is an exception, not a sentinel.
    cmp byte [rax + AstNode.subkind], 0
    je .sync
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_s_asyncfor
    jmp .fail
.sync:

    mov edx, [rax + AstNode.b]          ; the iterable
    mov [rbp - CST_SPILL], rdx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_SPILL]
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_GET_ITER
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit

    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_I], rax              ; top
    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_TMP], rax            ; exit, at the END_FOR
    mov rdi, r12
    call cg_label_new
    mov [rbp - CST_TMP2], rax           ; end, past the else clause

    mov rdi, r12
    mov rsi, [rbp - CST_I]
    call cg_label_bind
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_SPILL]
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_FOR_ITER
    mov rdx, [rbp - CST_TMP]
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit_jump

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]          ; the loop target
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - CST_TMP2]           ; break
    mov rdx, [rbp - CST_I]              ; continue
    mov ecx, 1                          ; break must drop the iterator
    call cg_loop_push
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_check_blocks
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.c]
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    mov [rbp - CST_SPILL], rax
    mov rdi, r12
    call cg_loop_pop
    mov rax, [rbp - CST_SPILL]
    test eax, eax
    jz .fail

    ; Synthetic loop back-edge: NO_LINE (matches CPython 3.12).
    mov rdi, r12
    mov esi, OP_JUMP_BACKWARD
    mov rdx, [rbp - CST_I]
    xor ecx, ecx
    call cg_emit_jump_back

    mov rdi, r12
    mov rsi, [rbp - CST_TMP]
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_END_FOR
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.clist]      ; the else block
    mov rdi, rbx
    mov rsi, r12
    call cg_block
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - CST_TMP2]
    call cg_label_bind
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_for

;; ============================================================================
;; cg_s_break(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; ============================================================================
DEF_FUNC_LOCAL cg_s_break, CST_FRAME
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
    mov [rbp - CST_LINE], rcx
    mov rdi, r12
    call cg_loop_top
    test rax, rax
    jz .outside
    ; A break or continue leaving a try/finally inside the loop has to run that
    ; finally body on its way out, exactly as a return does.  When any finally
    ; or with-cleanup runs, emit a NOP on the break line first so tracing hits
    ; the break line BEFORE the finally body, and give the trailing pop/jump
    ; NO_LINE so tracing does not jump back to the break line afterwards.
    mov ecx, [rax + LoopFrame.fdepth]
    mov [rbp - CST_N], rcx
    cmp [r12 + CompUnit.finallys + Buf.len], rcx
    jbe .brk_no_pre_nop
    mov rdi, r12
    mov esi, OP_NOP
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov qword [rbp - CST_LINE], 0       ; trailing pops/jump: NO_LINE
.brk_no_pre_nop:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_N]
    xor ecx, ecx                        ; break and continue carry no value
    xor r8d, r8d                        ; the loop's own items are popped below
    call cg_unwind_finallys
    test eax, eax
    jz .fail_unwind
    mov rdi, r12
    call cg_loop_top
    mov ecx, [rax + LoopFrame.npop]
    mov [rbp - CST_I], rcx
    mov ecx, [rax + LoopFrame.brk]
    mov [rbp - CST_TMP], rcx
.pop_loop:
    cmp qword [rbp - CST_I], 0
    je .jump
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    dec qword [rbp - CST_I]
    jmp .pop_loop
.jump:
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - CST_TMP]
    mov rcx, [rbp - CST_LINE]
    call cg_emit_jump
    mov eax, 1
    jmp .ret
.fail_unwind:
    xor eax, eax
    jmp .ret
.outside:
    ; What it would have left is compiled first, as CPython does, and an error
    ; there, or an except* on the way, is the one to report.
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    call cg_unwind_finallys
    test eax, eax
    jz .ret
    mov rdi, rbx
    CSTRING rsi, "'break' outside loop"
    call cg_error
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_break

;; ============================================================================
;; cg_s_continue(Comp *c, CompUnit *u, uint32_t node) -> eax = 1 ok, 0 error
;; ============================================================================
DEF_FUNC_LOCAL cg_s_continue, CST_FRAME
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
    mov [rbp - CST_LINE], rcx
    mov rdi, r12
    call cg_loop_top
    test rax, rax
    jz .outside
    mov ecx, [rax + LoopFrame.fdepth]
    mov [rbp - CST_N], rcx
    cmp [r12 + CompUnit.finallys + Buf.len], rcx
    jbe .cont_no_pre_nop
    mov rdi, r12
    mov esi, OP_NOP
    xor edx, edx
    mov rcx, [rbp - CST_LINE]
    call cg_emit
    mov qword [rbp - CST_LINE], 0       ; trailing jump: NO_LINE
.cont_no_pre_nop:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CST_N]
    xor ecx, ecx                        ; break and continue carry no value
    xor r8d, r8d                        ; the loop's own items are popped below
    call cg_unwind_finallys
    test eax, eax
    jz .fail_unwind
    mov rdi, r12
    call cg_loop_top
    mov ecx, [rax + LoopFrame.cont]
    mov rdi, r12
    mov esi, OP_JUMP_BACKWARD
    mov rdx, rcx
    mov rcx, [rbp - CST_LINE]
    call cg_emit_jump_back
    mov eax, 1
    jmp .ret
.fail_unwind:
    xor eax, eax
    jmp .ret
.outside:
    ; What it would have left is compiled first, as CPython does, and an error
    ; there, or an except* on the way, is the one to report.
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    call cg_unwind_finallys
    test eax, eax
    jz .ret
    mov rdi, rbx
    CSTRING rsi, "'continue' not properly in loop"
    call cg_error
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_s_continue

section .rodata
;; AST kind -> statement emitter.  A zero entry is reported by cg_stmt as
;; unsupported rather than silently emitting nothing.
align 8
cg_stmt_table:
    dq 0                ;  0 AST_NULL
    dq 0                ;  1 AST_CONST
    dq 0                ;  2 AST_NAME
    dq 0                ;  3 AST_BINOP
    dq 0                ;  4 AST_UNARYOP
    dq 0                ;  5 AST_SHIFT
    dq 0                ;  6 AST_COMPARE
    dq 0                ;  7 AST_IFEXP
    dq 0                ;  8 AST_LAMBDA
    dq 0                ;  9 AST_TUPLE
    dq 0                ; 10 AST_LIST
    dq 0                ; 11 AST_SET
    dq 0                ; 12 AST_DICT
    dq 0                ; 13 AST_CALL
    dq 0                ; 14 AST_ATTRIBUTE
    dq 0                ; 15 AST_SUBSCRIPT
    dq 0                ; 16 AST_SLICE
    dq 0                ; 17 AST_STARRED
    dq 0                ; 18 AST_DOUBLESTARRED
    dq 0                ; 19 AST_KEYWORD
    dq 0                ; 20 AST_NAMEDEXPR
    dq 0                ; 21 AST_YIELD
    dq 0                ; 22 AST_YIELDFROM
    dq 0                ; 23 AST_AWAIT
    dq 0                ; 24 AST_JOINEDSTR
    dq 0                ; 25 AST_FORMATTEDVALUE
    dq 0                ; 26 AST_LISTCOMP
    dq 0                ; 27 AST_SETCOMP
    dq 0                ; 28 AST_DICTCOMP
    dq 0                ; 29 AST_GENEXP
    dq 0                ; 30 AST_COMPREHENSION
    dq 0                ; 31 
    dq 0                ; 32 
    dq 0                ; 33 
    dq 0                ; 34 
    dq 0                ; 35 
    dq 0                ; 36 
    dq 0                ; 37 
    dq 0                ; 38 
    dq 0                ; 39 
    dq 0                ; 40 AST_MODULE
    dq 0                ; 41 AST_EXPRESSION
    dq cg_s_expr        ; 42 AST_EXPR_STMT
    dq cg_s_assign      ; 43 AST_ASSIGN
    dq cg_s_augassign   ; 44 AST_AUGASSIGN
    dq cg_s_annassign   ; 45 AST_ANNASSIGN
    dq cg_s_if                         ; 46 AST_IF
    dq cg_s_while                      ; 47 AST_WHILE
    dq cg_s_for                        ; 48 AST_FOR
    dq cg_body                         ; 49 AST_BLOCK
    dq cg_s_pass        ; 50 AST_PASS
    dq cg_s_break                      ; 51 AST_BREAK
    dq cg_s_continue                   ; 52 AST_CONTINUE
    dq cg_s_return                     ; 53 AST_RETURN
    dq cg_s_delete      ; 54 AST_DELETE
    dq cg_s_raise       ; 55 AST_RAISE
    dq cg_s_assert      ; 56 AST_ASSERT
    dq cg_s_scope       ; 57 AST_GLOBAL
    dq cg_s_scope       ; 58 AST_NONLOCAL
    dq cg_s_import      ; 59 AST_IMPORT
    dq cg_s_importfrom  ; 60 AST_IMPORTFROM
    dq 0                ; 61 AST_ALIAS
    dq cg_s_functiondef                ; 62 AST_FUNCTIONDEF
    dq cg_s_classdef                   ; 63 AST_CLASSDEF
    dq cg_s_try                        ; 64 AST_TRY
    dq 0                ; 65 AST_HANDLER
    dq cg_s_with                       ; 66 AST_WITH
    dq 0                ; 67 AST_WITHITEM
    dq 0                ; 68 AST_ARGUMENTS
    dq 0                ; 69 AST_ARG
    dq cg_s_match       ; 70 AST_MATCH
    dq 0                ; 71 AST_EXTRA
    dq cg_s_decorated   ; 72 AST_DECORATED
    dq 0                ; 73 AST_CASE
    dq 0                ; 74 AST_PAT_VALUE
    dq 0                ; 75 AST_PAT_CAPTURE
    dq 0                ; 76 AST_PAT_SEQUENCE
    dq 0                ; 77 AST_PAT_MAPPING
    dq 0                ; 78 AST_PAT_CLASS
    dq 0                ; 79 AST_PAT_KEYWORD
    dq 0                ; 80 AST_PAT_OR
    dq 0                ; 81 AST_PAT_AS
    dq 0                ; 82 AST_INTERACTIVE  (never compiled)
    dq cg_s_typealias   ; 83 AST_TYPEALIAS
    dq 0                ; 84 AST_TYPEPARAMS   (parsed, never generated)
    dq 0                ; 85 AST_TYPEVAR
    dq 0                ; 86 AST_PARAMSPEC
    dq 0                ; 87 AST_TYPEVARTUPLE

cg_star_name: db "*", 0

section .rodata
cg_annotations_dunder: db "__annotations__", 0

section .text
