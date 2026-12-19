; codegen_seq.asm - building a list, set or tuple from its elements
;
; A display, and the positional arguments of a call that unpacks any: CPython's
; starunpack_helper (compile.c).

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"
%include "threadstate.inc"

extern ast_at
extern ast_child
extern ast_obj_at
extern cg_expr
extern cg_emit
extern cg_const
extern comp_keep
extern comp_merge_const
extern tuple_new
extern set_new_of_type
extern set_add
extern frozenset_type
extern obj_decref

; How many elements may wait on the stack for one BUILD_* (CPython's
; STACK_USE_GUIDELINE).
CS_BIG equ 30

section .text

;; ============================================================================
;; cg_e_seq(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
;; A list, set or tuple display.
;; ============================================================================
CES_UNIT  equ 16
CES_NODE  equ 24
CES_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC cg_e_seq, CES_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CES_UNIT], rsi
    mov [rbp - CES_NODE], rdx
    mov rsi, rdx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    mov rdi, rbx
    mov rsi, [rbp - CES_UNIT]
    mov rdx, [rbp - CES_NODE]
    call cg_unpack_seq
    pop rbx
    leave
    ret
END_FUNC cg_e_seq

;; ============================================================================
;; cs_child(rdi = Comp *c, rsi = node, rdx = i) -> eax = the i'th child, or 0
;;   when it is a keyword argument; ecx = its AST_* kind, edx = its .a
;; ============================================================================
CSC_CHILD equ 16
CSC_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cs_child, CSC_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CSC_CHILD], rdx
    call ast_at
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rbp - CSC_CHILD]
    call ast_child
    mov [rbp - CSC_CHILD], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    mov edx, [rax + AstNode.a]
    xor eax, eax
    cmp ecx, AST_KEYWORD
    je .csc_done
    cmp ecx, AST_DOUBLESTARRED
    je .csc_done
    mov eax, [rbp - CSC_CHILD]
.csc_done:
    pop rbx
    leave
    ret
END_FUNC cs_child

;; ============================================================================
;; cg_unpack_seq(rdi = Comp*, rsi = CompUnit*, edx = node, ecx = AST_LIST,
;;               AST_SET or AST_TUPLE) -> eax = 1 ok, 0 error
;;
;; Leave that kind of container, built from the node's children, on the stack.
;; The keyword arguments of a call are passed over.
;;
;;   - Three or more constants become one constant tuple or frozenset.  A list
;;     or set starts empty and is extended by it.
;;   - Up to CS_BIG elements, none of them `*x`, go on the stack for one
;;     BUILD_*.
;;   - Otherwise the container is built from what stands before the first `*x`,
;;     or empty when there are more than CS_BIG, and the rest is appended or
;;     extended onto it.  A tuple is a list until the end.
;; ============================================================================
CS_I      equ 32
CS_N      equ 40
CS_LINE   equ 48
CS_KIND   equ 56
CS_OPEN   equ 64
CS_ADD    equ 72
CS_EXT    equ 80
CS_ELT    equ 88            ; the element being emitted
CS_NSEQ   equ 96            ; how many of the children are elements
CS_NCONST equ 104           ; how many of those are constants
CS_NSTAR  equ 112           ; and how many `*x`
CS_BUILT  equ 120           ; the container is on the stack
CS_ONSTK  equ 128           ; elements on the stack, waiting for it
CS_FRAME  equ 136           ; + 3 pushes = 160, 16-aligned
DEF_FUNC cg_unpack_seq, CS_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CS_KIND], rcx

    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CS_N], rcx
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CS_LINE], rcx

    ; Pick the opcode trio for this container kind.
    mov qword [rbp - CS_OPEN], OP_BUILD_LIST
    mov qword [rbp - CS_ADD], OP_LIST_APPEND
    mov qword [rbp - CS_EXT], OP_LIST_EXTEND
    cmp qword [rbp - CS_KIND], AST_SET
    jne .have_ops
    mov qword [rbp - CS_OPEN], OP_BUILD_SET
    mov qword [rbp - CS_ADD], OP_SET_ADD
    mov qword [rbp - CS_EXT], OP_SET_UPDATE
.have_ops:

    xor eax, eax
    mov [rbp - CS_NSEQ], rax
    mov [rbp - CS_NCONST], rax
    mov [rbp - CS_NSTAR], rax
    mov [rbp - CS_BUILT], rax
    mov [rbp - CS_ONSTK], rax
    mov [rbp - CS_I], rax
.count:
    mov rdx, [rbp - CS_I]
    cmp rdx, [rbp - CS_N]
    jae .counted
    mov rdi, rbx
    mov rsi, r13
    call cs_child
    inc qword [rbp - CS_I]
    test eax, eax
    jz .count
    inc qword [rbp - CS_NSEQ]
    cmp ecx, AST_CONST
    jne .count_star
    inc qword [rbp - CS_NCONST]
    jmp .count
.count_star:
    cmp ecx, AST_STARRED
    jne .count
    inc qword [rbp - CS_NSTAR]
    jmp .count

.counted:
    mov rax, [rbp - CS_NSEQ]
    cmp rax, 2
    jbe .not_folded
    cmp rax, [rbp - CS_NCONST]
    jne .not_folded
    mov rdi, rbx
    mov rsi, r13
    mov rdx, rax
    mov rcx, [rbp - CS_KIND]
    call cs_fold
    test rax, rax
    jz .not_folded                      ; no memory: the long way round
    mov [rbp - CS_ELT], rax
    cmp qword [rbp - CS_KIND], AST_TUPLE
    je .load_folded
    xor edx, edx
    call .build
.load_folded:
    mov rdi, r12
    mov rsi, [rbp - CS_ELT]
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CS_LINE]
    call cg_emit
    cmp qword [rbp - CS_KIND], AST_TUPLE
    je .ok
    mov rsi, [rbp - CS_EXT]
    call .onto
    jmp .ok

.not_folded:
    mov qword [rbp - CS_I], 0
    cmp qword [rbp - CS_NSEQ], CS_BIG
    jbe .next
    xor edx, edx
    call .build
.next:
    mov rdx, [rbp - CS_I]
    cmp rdx, [rbp - CS_N]
    jae .done
    mov rdi, rbx
    mov rsi, r13
    call cs_child
    inc qword [rbp - CS_I]
    test eax, eax
    jz .next
    cmp ecx, AST_STARRED
    je .star

    mov edx, eax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .ret
    cmp qword [rbp - CS_BUILT], 0
    jne .add
    inc qword [rbp - CS_ONSTK]
    jmp .next
.add:
    mov rsi, [rbp - CS_ADD]
    call .onto
    jmp .next

.star:
    mov [rbp - CS_ELT], rdx             ; what the `*` is on
    cmp qword [rbp - CS_BUILT], 0
    jne .star_built
    mov rdx, [rbp - CS_ONSTK]
    call .build
.star_built:
    mov rdi, rbx
    mov rsi, r12
    mov edx, [rbp - CS_ELT]
    call cg_expr
    test eax, eax
    jz .ret
    mov rsi, [rbp - CS_EXT]
    call .onto
    jmp .next

.done:
    cmp qword [rbp - CS_BUILT], 0
    jne .finish
    ; Every element is on the stack.
    mov esi, OP_BUILD_TUPLE
    cmp qword [rbp - CS_KIND], AST_TUPLE
    cmovne rsi, [rbp - CS_OPEN]
    mov rdi, r12
    mov rdx, [rbp - CS_ONSTK]
    mov rcx, [rbp - CS_LINE]
    call cg_emit
    jmp .ok
.finish:
    cmp qword [rbp - CS_KIND], AST_TUPLE
    jne .ok
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, INTRINSIC_LIST_TO_TUPLE
    mov rcx, [rbp - CS_LINE]
    call cg_emit
.ok:
    mov eax, 1
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Local: start the container from the rdx elements on the stack.  The callee
; is entered 8 off alignment without the sub.
.build:
    sub rsp, 8
    mov qword [rbp - CS_BUILT], 1
    mov rdi, r12
    mov rsi, [rbp - CS_OPEN]
    mov rcx, [rbp - CS_LINE]
    call cg_emit
    add rsp, 8
    ret

; Local: the opcode rsi, putting the top of the stack onto the container
; beneath it.
.onto:
    sub rsp, 8
    mov rdi, r12
    mov edx, 1
    mov rcx, [rbp - CS_LINE]
    call cg_emit
    add rsp, 8
    ret
END_FUNC cg_unpack_seq

;; ============================================================================
;; cs_fold(rdi = Comp *c, rsi = node, rdx = how many constants its children
;;         hold, ecx = AST_LIST, AST_SET or AST_TUPLE)
;;   -> rax = a tuple of them, or a frozenset for AST_SET, borrowed from the
;;      object arena; 0 when there was no memory for it, with nothing pending
;; ============================================================================
CSF_OBJ   equ 32
CSF_KIND  equ 40
CSF_FILL  equ 48            ; how many tuple items are filled
CSF_FRAME equ 56            ; + 3 pushes = 80, 16-aligned
DEF_FUNC_LOCAL cs_fold, CSF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - CSF_KIND], rcx
    mov qword [rbp - CSF_FILL], 0
    cmp ecx, AST_SET
    je .csf_set
    mov rdi, rdx
    call tuple_new
    jmp .csf_made
.csf_set:
    lea rdi, [rel frozenset_type]
    call set_new_of_type
.csf_made:
    mov [rbp - CSF_OBJ], rax
    test rax, rax
    jz .csf_clear
    xor r13d, r13d
.csf_next:
    mov rdi, rbx
    mov rsi, r12
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    cmp r13, rcx
    jae .csf_done
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cs_child
    inc r13
    test eax, eax
    jz .csf_next
    mov rdi, rbx
    mov esi, edx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, rax
    call comp_merge_const
    cmp qword [rbp - CSF_KIND], AST_SET
    je .csf_add
    INCREF_V rax, rcx
    mov rcx, [rbp - CSF_OBJ]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdx, [rbp - CSF_FILL]
    mov [rcx + rdx*8], rax
    inc qword [rbp - CSF_FILL]
    jmp .csf_next
.csf_add:
    mov rdi, [rbp - CSF_OBJ]
    mov rsi, rax
    call set_add                ; err: abandoned and cleared below
    test rax, rax
    jz .csf_next
    mov rdi, [rbp - CSF_OBJ]
    call obj_decref
.csf_clear:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .csf_none
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.csf_none:
    xor eax, eax
    jmp .csf_ret
.csf_done:
    mov rdi, rbx
    mov rsi, [rbp - CSF_OBJ]
    call comp_keep
.csf_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cs_fold
