; unparse.asm - AST expression unparser for PEP 563 (`from __future__ import annotations`)
;
; Walks the compiler's expression AST and renders canonical Python source
; matching CPython's Python/ast_unparse.c (operator precedence, repr-normalized
; constants, 1e309 for infinite floats/complex, f-strings, slices/subscripts,
; lambdas, comprehensions, and raw unmangled identifiers).

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_at
extern ast_child
extern ast_obj_at
extern ast_rawname_at
extern buf_free
extern buf_push_u8
extern buf_reserve
extern ap_memcpy
extern str_new_heap
extern obj_repr
extern obj_decref
extern int_type
extern tuple_type
extern complex_type
extern str_type
extern ellipsis_singleton

; Precedence levels matching CPython's Python/ast_unparse.c
PR_TUPLE  equ 0
PR_TEST   equ 1                 ; if-else, lambda
PR_OR     equ 2                 ; or
PR_AND    equ 3                 ; and
PR_NOT    equ 4                 ; not
PR_CMP    equ 5                 ; comparisons
PR_BOR    equ 6                 ; |
PR_BXOR   equ 7                 ; ^
PR_BAND   equ 8                 ; &
PR_SHIFT  equ 9                 ; << >>
PR_ARITH  equ 10                ; + -
PR_TERM   equ 11                ; * @ / % //
PR_FACTOR equ 12                ; unary + - ~
PR_POWER  equ 13                ; **
PR_AWAIT  equ 14                ; await
PR_ATOM   equ 15

; Unparse context struct on caller stack:
;   [ctx + 0]  = Comp*
;   [ctx + 8]  = Buf (32 bytes: data, len, cap, elsz)
UNP_COMP equ 0
UNP_BUF  equ 8
UNP_SIZE equ 40

section .text

;; ============================================================================
;; ast_unparse_expr(rdi = Comp*, esi = node_idx) -> rax = owned PyStrObject*, or 0
;; Fails: 0
;; ============================================================================
AUE_CTX   equ 40                ; UNP_SIZE = 40
AUE_NODE  equ 48
AUE_FRAME equ 64                ; + 2 pushes = 80, 16-aligned
global ast_unparse_expr
DEF_FUNC ast_unparse_expr, AUE_FRAME
    push rbx
    push r12

    mov [rbp - AUE_NODE], rsi
    lea rbx, [rbp - AUE_CTX]
    mov [rbx + UNP_COMP], rdi
    mov qword [rbx + UNP_BUF + Buf.data], 0
    mov qword [rbx + UNP_BUF + Buf.len], 0
    mov qword [rbx + UNP_BUF + Buf.cap], 0
    mov qword [rbx + UNP_BUF + Buf.elsz], 1

    mov rdi, rbx
    mov esi, [rbp - AUE_NODE]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .aue_fail

    mov rdi, [rbx + UNP_BUF + Buf.data]
    mov rsi, [rbx + UNP_BUF + Buf.len]
    test rdi, rdi
    jnz .aue_make_str
    lea rdi, [rel unp_empty_cstr]
    xor esi, esi
.aue_make_str:
    call str_new_heap
    mov r12, rax
    lea rdi, [rbx + UNP_BUF]
    call buf_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.aue_fail:
    lea rdi, [rbx + UNP_BUF]
    call buf_free
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC ast_unparse_expr

;; ============================================================================
;; unp_ch(rdi = UnpCtx*, sil = byte) -> void
;; Appends a single byte to ctx->buf.
;; ============================================================================
DEF_FUNC_LOCAL unp_ch
    lea rdi, [rdi + UNP_BUF]
    movzx esi, sil
    call buf_push_u8
    leave
    ret
END_FUNC unp_ch

;; ============================================================================
;; unp_bytes(rdi = UnpCtx*, rsi = ptr, rdx = len) -> void
;; Appends len bytes from ptr to ctx->buf.
;; ============================================================================
UB_PTR   equ 8
UB_LEN   equ 16
UB_FRAME equ 16                 ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL unp_bytes, UB_FRAME
    test rdx, rdx
    jz .ub_done
    mov [rbp - UB_PTR], rsi
    mov [rbp - UB_LEN], rdx
    lea rdi, [rdi + UNP_BUF]
    mov rsi, rdx
    call buf_reserve
    mov rdi, rax
    mov rsi, [rbp - UB_PTR]
    mov rdx, [rbp - UB_LEN]
    call ap_memcpy
.ub_done:
    leave
    ret
END_FUNC unp_bytes

;; ============================================================================
;; unp_cstr(rdi = UnpCtx*, rsi = NUL-terminated cstr) -> void
;; Appends a C string to ctx->buf.
;; ============================================================================
DEF_FUNC_LOCAL unp_cstr
    xor edx, edx
.uc_len:
    cmp byte [rsi + rdx], 0
    je .uc_go
    inc rdx
    jmp .uc_len
.uc_go:
    call unp_bytes
    leave
    ret
END_FUNC unp_cstr

;; ============================================================================
;; unp_pystr(rdi = UnpCtx*, rsi = PyStrObject*) -> void
;; Appends a PyStrObject's UTF-8 bytes to ctx->buf.
;; ============================================================================
DEF_FUNC_LOCAL unp_pystr
    mov rdx, [rsi + PyStrObject.ob_size]
    lea rsi, [rsi + PyStrObject.data]
    call unp_bytes
    leave
    ret
END_FUNC unp_pystr

;; ============================================================================
;; unp_name_idx(rdi = UnpCtx*, esi = obj_idx) -> void
;; Emits an identifier using Comp.rawnames when mangled.
;; ============================================================================
UNI_CTX   equ 8
UNI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL unp_name_idx, UNI_FRAME
    mov [rbp - UNI_CTX], rdi
    mov rdi, [rdi + UNP_COMP]
    mov edx, esi
    push rdx
    sub rsp, 8
    call ast_rawname_at
    add rsp, 8
    pop rdx
    test eax, eax
    jz .uni_use_orig
    mov edx, eax
.uni_use_orig:
    mov rcx, [rbp - UNI_CTX]
    mov rdi, [rcx + UNP_COMP]
    mov esi, edx
    call ast_obj_at
    test rax, rax
    jz .uni_done
    mov rdi, [rbp - UNI_CTX]
    mov rsi, rax
    call unp_pystr
.uni_done:
    leave
    ret
END_FUNC unp_name_idx

;; ============================================================================
;; unp_repr_inf(rdi = UnpCtx*, rsi = PyStrObject*, edx = replace_inf) -> void
;; Emits repr text; when replace_inf != 0, replaces "inf" with "1e309".
;; ============================================================================
URI_CTX   equ 8
URI_PTR   equ 16
URI_LEN   equ 24
URI_I     equ 32
URI_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL unp_repr_inf, URI_FRAME
    test edx, edx
    jnz .uri_scan_init
    call unp_pystr
    leave
    ret
.uri_scan_init:
    mov [rbp - URI_CTX], rdi
    lea rax, [rsi + PyStrObject.data]
    mov [rbp - URI_PTR], rax
    mov rax, [rsi + PyStrObject.ob_size]
    mov [rbp - URI_LEN], rax
    mov qword [rbp - URI_I], 0
.uri_loop:
    mov rcx, [rbp - URI_I]
    mov rdx, [rbp - URI_LEN]
    cmp rcx, rdx
    jae .uri_done
    mov rax, [rbp - URI_PTR]
    lea r8, [rcx + 3]
    cmp r8, rdx
    ja .uri_one
    cmp byte [rax + rcx], 'i'
    jne .uri_one
    cmp byte [rax + rcx + 1], 'n'
    jne .uri_one
    cmp byte [rax + rcx + 2], 'f'
    jne .uri_one
    mov rdi, [rbp - URI_CTX]
    lea rsi, [rel unp_inf_str]
    mov edx, 5
    call unp_bytes
    add qword [rbp - URI_I], 3
    jmp .uri_loop
.uri_one:
    mov rdi, [rbp - URI_CTX]
    movzx esi, byte [rax + rcx]
    call unp_ch
    inc qword [rbp - URI_I]
    jmp .uri_loop
.uri_done:
    leave
    ret
END_FUNC unp_repr_inf

;; ============================================================================
;; unp_const_val(rdi = UnpCtx*, rsi = Value) -> eax = 1 ok, 0 err
;; Renders a constant Value (including constant-folded tuples and inf floats).
;; ============================================================================
UCV_CTX   equ 8
UCV_VAL   equ 16
UCV_I     equ 24
UCV_N     equ 32
UCV_INF   equ 40
UCV_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL unp_const_val, UCV_FRAME
    push rbx
    push r12
    mov [rbp - UCV_CTX], rdi
    mov [rbp - UCV_VAL], rsi
    mov qword [rbp - UCV_INF], 0

    ; Check float immediate -> replace_inf = 1
    V_IS_FLOAT rsi, rax
    jb .ucv_set_inf

    ; Check pointer types (Ellipsis -> "...", tuple -> recursive; complex -> replace_inf = 1)
    V_TEST_PTR rsi, rax
    ja .ucv_repr
    lea rcx, [rel ellipsis_singleton]
    cmp rsi, rcx
    je .ucv_ellipsis
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    je .ucv_tuple
    lea rcx, [rel complex_type]
    cmp rax, rcx
    jne .ucv_repr
.ucv_set_inf:
    mov qword [rbp - UCV_INF], 1
.ucv_repr:
    mov rdi, [rbp - UCV_VAL]
    call obj_repr               ; err: 0 checked below
    test rax, rax
    jz .ucv_fail
    mov rbx, rax
    mov rdi, [rbp - UCV_CTX]
    mov rsi, rbx
    mov edx, [rbp - UCV_INF]
    call unp_repr_inf
    mov rdi, rbx
    call obj_decref
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.ucv_ellipsis:
    mov rdi, [rbp - UCV_CTX]
    lea rsi, [rel unp_ellipsis]
    mov edx, 3
    call unp_bytes
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret

.ucv_tuple:
    mov rbx, rsi
    mov rax, [rbx + PyTupleObject.ob_size]
    mov [rbp - UCV_N], rax
    mov rdi, [rbp - UCV_CTX]
    mov sil, '('
    call unp_ch
    mov qword [rbp - UCV_I], 0
.ucv_tup_loop:
    mov rcx, [rbp - UCV_I]
    cmp rcx, [rbp - UCV_N]
    jae .ucv_tup_end
    test rcx, rcx
    jz .ucv_tup_elem
    mov rdi, [rbp - UCV_CTX]
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ucv_tup_elem:
    mov rcx, [rbp - UCV_I]
    mov rdx, [rbx + PyTupleObject.ob_item]
    mov rsi, [rdx + rcx*8]
    mov rdi, [rbp - UCV_CTX]
    call unp_const_val
    test eax, eax
    jz .ucv_fail
    inc qword [rbp - UCV_I]
    jmp .ucv_tup_loop
.ucv_tup_end:
    cmp qword [rbp - UCV_N], 1
    jne .ucv_tup_close
    mov rdi, [rbp - UCV_CTX]
    mov sil, ','
    call unp_ch
.ucv_tup_close:
    mov rdi, [rbp - UCV_CTX]
    mov sil, ')'
    call unp_ch
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.ucv_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC unp_const_val

;; ============================================================================
;; unp_expr(rdi = UnpCtx*, esi = node_idx, edx = level) -> eax = 1 ok, 0 err
;; Dispatches an expression AST node at precedence `level`.
;; ============================================================================
UE_CTX   equ 8
UE_NODE  equ 16
UE_LVL   equ 24
UE_I     equ 32
UE_N     equ 40
UE_A     equ 48
UE_B     equ 56
UE_C     equ 64
UE_SUB   equ 72
UE_PAREN equ 80
UE_FRAME equ 88                 ; + 3 pushes = 112, 16-aligned
DEF_FUNC_LOCAL unp_expr, UE_FRAME
    push rbx
    push r12
    push r13

    mov rbx, rdi                ; rbx = UnpCtx*
    mov [rbp - UE_CTX], rdi
    mov [rbp - UE_NODE], rsi
    mov [rbp - UE_LVL], rdx
    mov qword [rbp - UE_PAREN], 0

    test esi, esi
    jz .ue_ok

    mov rdi, [rbx + UNP_COMP]
    call ast_at
    test rax, rax
    jz .ue_fail

    movzx ecx, byte [rax + AstNode.kind]
    movzx r8d, byte [rax + AstNode.subkind]
    mov [rbp - UE_SUB], r8
    mov r8d, [rax + AstNode.a]
    mov [rbp - UE_A], r8
    mov r8d, [rax + AstNode.b]
    mov [rbp - UE_B], r8
    mov r8d, [rax + AstNode.c]
    mov [rbp - UE_C], r8
    mov r8d, [rax + AstNode.nchild]
    mov [rbp - UE_N], r8

    cmp ecx, AST_CONST
    je .ue_const
    cmp ecx, AST_NAME
    je .ue_name
    cmp ecx, AST_BINOP
    je .ue_binop
    cmp ecx, AST_UNARYOP
    je .ue_unaryop
    cmp ecx, AST_BOOLOP
    je .ue_boolop
    cmp ecx, AST_COMPARE
    je .ue_compare
    cmp ecx, AST_IFEXP
    je .ue_ifexp
    cmp ecx, AST_LAMBDA
    je .ue_lambda
    cmp ecx, AST_TUPLE
    je .ue_tuple
    cmp ecx, AST_LIST
    je .ue_list
    cmp ecx, AST_SET
    je .ue_set
    cmp ecx, AST_DICT
    je .ue_dict
    cmp ecx, AST_CALL
    je .ue_call
    cmp ecx, AST_ATTRIBUTE
    je .ue_attr
    cmp ecx, AST_SUBSCRIPT
    je .ue_subscr
    cmp ecx, AST_SLICE
    je .ue_slice
    cmp ecx, AST_STARRED
    je .ue_starred
    cmp ecx, AST_DOUBLESTARRED
    je .ue_doublestarred
    cmp ecx, AST_KEYWORD
    je .ue_keyword
    cmp ecx, AST_NAMEDEXPR
    je .ue_namedexpr
    cmp ecx, AST_YIELD
    je .ue_yield
    cmp ecx, AST_YIELDFROM
    je .ue_yieldfrom
    cmp ecx, AST_AWAIT
    je .ue_await
    cmp ecx, AST_JOINEDSTR
    je .ue_joinedstr
    cmp ecx, AST_FORMATTEDVALUE
    je .ue_formattedvalue
    cmp ecx, AST_LISTCOMP
    je .ue_listcomp
    cmp ecx, AST_SETCOMP
    je .ue_setcomp
    cmp ecx, AST_DICTCOMP
    je .ue_dictcomp
    cmp ecx, AST_GENEXP
    je .ue_genexp
    jmp .ue_fail

; --- AST_CONST ---
.ue_const:
    cmp qword [rbp - UE_SUB], 1
    jne .ue_const_val
    mov rdi, rbx
    mov sil, 'u'
    call unp_ch
.ue_const_val:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_A]
    call ast_obj_at
    test rax, rax
    jz .ue_fail
    mov rdi, rbx
    mov rsi, rax
    call unp_const_val
    jmp .ue_ret

; --- AST_NAME ---
.ue_name:
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    call unp_name_idx
    jmp .ue_ok

; --- AST_BINOP ---
.ue_binop:
    mov rcx, [rbp - UE_SUB]
    cmp rcx, 12
    ja .ue_fail
    lea rax, [rel unp_binop_prec]
    movzx r12d, byte [rax + rcx]        ; r12 = op precedence
    cmp [rbp - UE_LVL], r12
    jbe .ue_bo_noparen
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_bo_noparen:
    ; Right-associative for ** (left = pr+1, right = pr); left-assoc otherwise.
    mov r13, r12                        ; r13 = right prec
    mov rdx, r12                        ; rdx = left prec
    cmp qword [rbp - UE_SUB], NB_POWER
    jne .ue_bo_left
    inc rdx
    jmp .ue_bo_emit_left
.ue_bo_left:
    inc r13
.ue_bo_emit_left:
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rcx, [rbp - UE_SUB]
    lea rax, [rel unp_binop_strs]
    mov rsi, [rax + rcx*8]
    mov rdi, rbx
    call unp_cstr
    mov rdi, rbx
    mov esi, [rbp - UE_B]
    mov edx, r13d
    call unp_expr
    test eax, eax
    jz .ue_fail
    jmp .ue_close_paren

; --- AST_UNARYOP ---
.ue_unaryop:
    mov rcx, [rbp - UE_SUB]
    cmp rcx, UOP_NOT
    je .ue_uop_not
    mov r12d, PR_FACTOR
    cmp [rbp - UE_LVL], r12
    jbe .ue_uop_sym
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_uop_sym:
    mov rcx, [rbp - UE_SUB]
    lea rax, [rel unp_uop_chars]
    movzx esi, byte [rax + rcx]
    mov rdi, rbx
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_FACTOR
    call unp_expr
    test eax, eax
    jz .ue_fail
    jmp .ue_close_paren
.ue_uop_not:
    mov r12d, PR_NOT
    cmp [rbp - UE_LVL], r12
    jbe .ue_uop_not_body
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_uop_not_body:
    mov rdi, rbx
    lea rsi, [rel unp_not_sp]
    mov edx, 4
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_NOT
    call unp_expr
    test eax, eax
    jz .ue_fail
    jmp .ue_close_paren

; --- AST_BOOLOP ---
.ue_boolop:
    mov r12d, PR_AND
    lea r13, [rel unp_and_str]
    cmp qword [rbp - UE_SUB], BOOL_AND
    je .ue_bool_go
    mov r12d, PR_OR
    lea r13, [rel unp_or_str]
.ue_bool_go:
    cmp [rbp - UE_LVL], r12
    jbe .ue_bool_loop_init
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_bool_loop_init:
    mov qword [rbp - UE_I], 0
.ue_bool_loop:
    mov rcx, [rbp - UE_I]
    cmp rcx, [rbp - UE_N]
    jae .ue_close_paren
    test rcx, rcx
    jz .ue_bool_item
    mov rdi, rbx
    mov rsi, r13
    call unp_cstr
.ue_bool_item:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    lea edx, [r12d + 1]
    call unp_expr
    test eax, eax
    jz .ue_fail
    inc qword [rbp - UE_I]
    jmp .ue_bool_loop

; --- AST_COMPARE ---
.ue_compare:
    mov r12d, PR_CMP
    cmp [rbp - UE_LVL], r12
    jbe .ue_cmp_left
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_cmp_left:
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_CMP + 1
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov qword [rbp - UE_I], 0
.ue_cmp_loop:
    mov rcx, [rbp - UE_I]
    cmp rcx, [rbp - UE_N]
    jae .ue_close_paren
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    shl edx, 1
    mov rdi, [rbx + UNP_COMP]
    call ast_child                      ; op code
    cmp eax, 9
    ja .ue_fail
    lea rcx, [rel unp_cmp_strs]
    mov rsi, [rcx + rax*8]
    mov rdi, rbx
    call unp_cstr
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    shl edx, 1
    inc edx
    mov rdi, [rbx + UNP_COMP]
    call ast_child                      ; comparator node
    mov rdi, rbx
    mov esi, eax
    mov edx, PR_CMP + 1
    call unp_expr
    test eax, eax
    jz .ue_fail
    inc qword [rbp - UE_I]
    jmp .ue_cmp_loop

; --- AST_IFEXP ---
.ue_ifexp:
    cmp qword [rbp - UE_LVL], PR_TEST
    jbe .ue_if_body
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_if_body:
    mov rdi, rbx
    mov esi, [rbp - UE_B]
    mov edx, PR_TEST + 1
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    lea rsi, [rel unp_if_str]
    mov edx, 4
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_TEST + 1
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    lea rsi, [rel unp_else_str]
    mov edx, 6
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_C]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    jmp .ue_close_paren

; --- AST_LAMBDA ---
.ue_lambda:
    cmp qword [rbp - UE_LVL], PR_TEST
    jbe .ue_lam_go
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_lam_go:
    mov rdi, rbx
    lea rsi, [rel unp_lambda_str]
    mov edx, 6
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_B]
    call unp_lambda_args
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    lea rsi, [rel unp_colon_sp]
    mov edx, 2
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_C]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    jmp .ue_close_paren

; --- AST_TUPLE ---
.ue_tuple:
    cmp qword [rbp - UE_N], 0
    je .ue_tup_empty
    cmp qword [rbp - UE_LVL], PR_TUPLE
    jbe .ue_tup_items
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_tup_items:
    mov qword [rbp - UE_I], 0
.ue_tup_loop:
    mov rcx, [rbp - UE_I]
    cmp rcx, [rbp - UE_N]
    jae .ue_tup_after
    test rcx, rcx
    jz .ue_tup_one
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ue_tup_one:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    inc qword [rbp - UE_I]
    jmp .ue_tup_loop
.ue_tup_after:
    cmp qword [rbp - UE_N], 1
    jne .ue_close_paren
    mov rdi, rbx
    mov sil, ','
    call unp_ch
    jmp .ue_close_paren
.ue_tup_empty:
    mov rdi, rbx
    lea rsi, [rel unp_empty_tup]
    mov edx, 2
    call unp_bytes
    jmp .ue_ok

; --- AST_LIST ---
.ue_list:
    mov rdi, rbx
    mov sil, '['
    call unp_ch
    mov qword [rbp - UE_I], 0
.ue_list_loop:
    mov rcx, [rbp - UE_I]
    cmp rcx, [rbp - UE_N]
    jae .ue_list_end
    test rcx, rcx
    jz .ue_list_item
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ue_list_item:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    inc qword [rbp - UE_I]
    jmp .ue_list_loop
.ue_list_end:
    mov rdi, rbx
    mov sil, ']'
    call unp_ch
    jmp .ue_ok

; --- AST_SET ---
.ue_set:
    mov rdi, rbx
    mov sil, '{'
    call unp_ch
    mov qword [rbp - UE_I], 0
.ue_set_loop:
    mov rcx, [rbp - UE_I]
    cmp rcx, [rbp - UE_N]
    jae .ue_set_end
    test rcx, rcx
    jz .ue_set_item
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ue_set_item:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    inc qword [rbp - UE_I]
    jmp .ue_set_loop
.ue_set_end:
    mov rdi, rbx
    mov sil, '}'
    call unp_ch
    jmp .ue_ok

; --- AST_DICT ---
.ue_dict:
    mov rdi, rbx
    mov sil, '{'
    call unp_ch
    shr qword [rbp - UE_N], 1           ; pair count
    mov qword [rbp - UE_I], 0
.ue_dict_loop:
    mov rcx, [rbp - UE_I]
    cmp rcx, [rbp - UE_N]
    jae .ue_dict_end
    test rcx, rcx
    jz .ue_dict_pair
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ue_dict_pair:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    shl edx, 1
    mov rdi, [rbx + UNP_COMP]
    call ast_child                      ; key node (or AST_DOUBLESTARRED with val=0)
    test eax, eax
    jz .ue_dict_dstar
    mov rdi, rbx
    mov esi, eax
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    shl edx, 1
    inc edx
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    test eax, eax
    jz .ue_dict_next                    ; **val entry has value == 0
    push rax
    sub rsp, 8
    mov rdi, rbx
    lea rsi, [rel unp_colon_sp]
    mov edx, 2
    call unp_bytes
    add rsp, 8
    pop rsi
    mov rdi, rbx
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    jmp .ue_dict_next
.ue_dict_dstar:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    shl edx, 1
    inc edx
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov edx, PR_BOR
    call unp_expr
    test eax, eax
    jz .ue_fail
.ue_dict_next:
    inc qword [rbp - UE_I]
    jmp .ue_dict_loop
.ue_dict_end:
    mov rdi, rbx
    mov sil, '}'
    call unp_ch
    jmp .ue_ok

; --- AST_CALL ---
.ue_call:
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_ATOM
    call unp_expr
    test eax, eax
    jz .ue_fail
    ; Special case: single GeneratorExp argument omits extra parens: f(x for x in a)
    cmp qword [rbp - UE_N], 1
    jne .ue_call_normal
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    xor edx, edx
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov r12d, eax
    mov rdi, [rbx + UNP_COMP]
    mov esi, r12d
    call ast_at
    cmp byte [rax + AstNode.kind], AST_GENEXP
    jne .ue_call_normal
    mov rdi, rbx
    mov esi, r12d
    mov edx, PR_TEST
    call unp_expr
    jmp .ue_ret
.ue_call_normal:
    mov rdi, rbx
    mov sil, '('
    call unp_ch
    mov qword [rbp - UE_I], 0
.ue_call_loop:
    mov rcx, [rbp - UE_I]
    cmp rcx, [rbp - UE_N]
    jae .ue_call_end
    test rcx, rcx
    jz .ue_call_arg
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ue_call_arg:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UE_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    inc qword [rbp - UE_I]
    jmp .ue_call_loop
.ue_call_end:
    mov rdi, rbx
    mov sil, ')'
    call unp_ch
    jmp .ue_ok

; --- AST_ATTRIBUTE ---
.ue_attr:
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_ATOM
    call unp_expr
    test eax, eax
    jz .ue_fail
    ; Emit space before '.' if value is a non-bool integer constant (`1 .real`).
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UE_A]
    call ast_at
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .ue_attr_dot
    mov esi, [rax + AstNode.a]
    mov rdi, [rbx + UNP_COMP]
    call ast_obj_at
    V_IS_INT rax, rcx
    jae .ue_attr_space
    V_TEST_PTR rax, rcx
    ja .ue_attr_dot
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel int_type]
    cmp rcx, rdx
    jne .ue_attr_dot
.ue_attr_space:
    mov rdi, rbx
    mov sil, ' '
    call unp_ch
.ue_attr_dot:
    mov rdi, rbx
    mov sil, '.'
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_B]
    call unp_name_idx
    jmp .ue_ok

; --- AST_SUBSCRIPT ---
.ue_subscr:
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_ATOM
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov sil, '['
    call unp_ch
    ; Index tuple inside subscript omits outer parens unless empty: PR_TUPLE.
    mov rdi, rbx
    mov esi, [rbp - UE_B]
    mov edx, PR_TUPLE
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov sil, ']'
    call unp_ch
    jmp .ue_ok

; --- AST_SLICE ---
.ue_slice:
    mov esi, [rbp - UE_A]
    test esi, esi
    jz .ue_sl_c1
    mov rdi, rbx
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
.ue_sl_c1:
    mov rdi, rbx
    mov sil, ':'
    call unp_ch
    mov esi, [rbp - UE_B]
    test esi, esi
    jz .ue_sl_step
    mov rdi, rbx
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
.ue_sl_step:
    mov esi, [rbp - UE_C]
    test esi, esi
    jz .ue_ok
    mov rdi, rbx
    mov sil, ':'
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_C]
    mov edx, PR_TEST
    call unp_expr
    jmp .ue_ret

; --- AST_STARRED ---
.ue_starred:
    mov rdi, rbx
    mov sil, '*'
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_BOR
    call unp_expr
    jmp .ue_ret

; --- AST_DOUBLESTARRED ---
.ue_doublestarred:
    mov rdi, rbx
    lea rsi, [rel unp_dstar]
    mov edx, 2
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_BOR
    call unp_expr
    jmp .ue_ret

; --- AST_KEYWORD ---
.ue_keyword:
    mov esi, [rbp - UE_A]
    test esi, esi
    jz .ue_kw_dstar
    mov rdi, rbx
    call unp_name_idx
    mov rdi, rbx
    mov sil, '='
    call unp_ch
    jmp .ue_kw_val
.ue_kw_dstar:
    mov rdi, rbx
    lea rsi, [rel unp_dstar]
    mov edx, 2
    call unp_bytes
.ue_kw_val:
    mov rdi, rbx
    mov esi, [rbp - UE_B]
    mov edx, PR_TEST
    call unp_expr
    jmp .ue_ret

; --- AST_NAMEDEXPR ---
.ue_namedexpr:
    cmp qword [rbp - UE_LVL], PR_TUPLE
    jbe .ue_ne_body
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_ne_body:
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_ATOM
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    lea rsi, [rel unp_walrus]
    mov edx, 4
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_B]
    mov edx, PR_ATOM
    call unp_expr
    test eax, eax
    jz .ue_fail
    jmp .ue_close_paren

; --- AST_YIELD ---
.ue_yield:
    mov rdi, rbx
    lea rsi, [rel unp_yield_open]
    mov edx, 6
    call unp_bytes
    mov esi, [rbp - UE_A]
    test esi, esi
    jz .ue_y_close
    mov rdi, rbx
    mov sil, ' '
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
.ue_y_close:
    mov rdi, rbx
    mov sil, ')'
    call unp_ch
    jmp .ue_ok

; --- AST_YIELDFROM ---
.ue_yieldfrom:
    mov rdi, rbx
    lea rsi, [rel unp_yfrom_open]
    mov edx, 12
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov sil, ')'
    call unp_ch
    jmp .ue_ok

; --- AST_AWAIT ---
.ue_await:
    cmp qword [rbp - UE_LVL], PR_AWAIT
    jbe .ue_aw_body
    mov qword [rbp - UE_PAREN], 1
    mov rdi, rbx
    mov sil, '('
    call unp_ch
.ue_aw_body:
    mov rdi, rbx
    lea rsi, [rel unp_await_str]
    mov edx, 6
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_ATOM
    call unp_expr
    test eax, eax
    jz .ue_fail
    jmp .ue_close_paren

; --- AST_JOINEDSTR ---
.ue_joinedstr:
    mov rdi, rbx
    mov esi, [rbp - UE_NODE]
    xor edx, edx                        ; is_format_spec = 0
    call unp_joinedstr
    jmp .ue_ret

; --- AST_FORMATTEDVALUE ---
.ue_formattedvalue:
    mov rdi, rbx
    mov esi, [rbp - UE_NODE]
    call unp_formattedvalue
    jmp .ue_ret

; --- Comprehensions ---
.ue_listcomp:
    mov rdi, rbx
    mov sil, '['
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov esi, [rbp - UE_NODE]
    call unp_comp_clauses
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov sil, ']'
    call unp_ch
    jmp .ue_ok

.ue_setcomp:
    mov rdi, rbx
    mov sil, '{'
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov esi, [rbp - UE_NODE]
    call unp_comp_clauses
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov sil, '}'
    call unp_ch
    jmp .ue_ok

.ue_dictcomp:
    mov rdi, rbx
    mov sil, '{'
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    lea rsi, [rel unp_colon_sp]
    mov edx, 2
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - UE_B]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov esi, [rbp - UE_NODE]
    call unp_comp_clauses
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov sil, '}'
    call unp_ch
    jmp .ue_ok

.ue_genexp:
    mov rdi, rbx
    mov sil, '('
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - UE_A]
    mov edx, PR_TEST
    call unp_expr
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov esi, [rbp - UE_NODE]
    call unp_comp_clauses
    test eax, eax
    jz .ue_fail
    mov rdi, rbx
    mov sil, ')'
    call unp_ch
    jmp .ue_ok

.ue_close_paren:
    cmp qword [rbp - UE_PAREN], 0
    je .ue_ok
    mov rdi, rbx
    mov sil, ')'
    call unp_ch
.ue_ok:
    mov eax, 1
.ue_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ue_fail:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .ue_fail_ret
    mov rdi, [rbx + UNP_COMP]
    cmp dword [rdi + Comp.err + CompErr.set], 0
    jne .ue_fail_ret
    mov esi, [rbp - UE_NODE]
    test esi, esi
    jz .ue_fail_ret
    CSTRING rdx, "cannot unparse annotation expression"
    extern comp_error_node
    call comp_error_node
.ue_fail_ret:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC unp_expr

;; ============================================================================
;; unp_comp_clauses(rdi = UnpCtx*, esi = comp_node) -> eax = 1 ok, 0 err
;; Emits ` [async] for target in iter [if cond]...` for a comprehension node.
;; ============================================================================
UCC_CTX   equ 8
UCC_NODE  equ 16
UCC_N     equ 24
UCC_I     equ 32
UCC_CL    equ 40
UCC_CN    equ 48
UCC_CI    equ 56
UCC_FRAME equ 64                ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL unp_comp_clauses, UCC_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - UCC_CTX], rdi
    mov [rbp - UCC_NODE], rsi

    mov rdi, [rbx + UNP_COMP]
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - UCC_N], rcx
    mov qword [rbp - UCC_I], 0

.ucc_loop:
    mov rcx, [rbp - UCC_I]
    cmp rcx, [rbp - UCC_N]
    jae .ucc_ok
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UCC_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UCC_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov [rbp - UCC_CL], rax
    mov rdi, [rbx + UNP_COMP]
    mov esi, eax
    call ast_at
    mov r12, rax
    mov ecx, [r12 + AstNode.nchild]
    mov [rbp - UCC_CN], rcx

    cmp byte [r12 + AstNode.subkind], 0
    je .ucc_sync
    mov rdi, rbx
    lea rsi, [rel unp_async_for]
    mov edx, 11
    call unp_bytes
    jmp .ucc_target
.ucc_sync:
    mov rdi, rbx
    lea rsi, [rel unp_for_str]
    mov edx, 5
    call unp_bytes
.ucc_target:
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UCC_CL]
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    mov edx, PR_TUPLE
    call unp_expr
    test eax, eax
    jz .ucc_fail

    mov rdi, rbx
    lea rsi, [rel unp_in_str]
    mov edx, 4
    call unp_bytes

    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UCC_CL]
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    mov edx, PR_TEST + 1
    call unp_expr
    test eax, eax
    jz .ucc_fail

    mov qword [rbp - UCC_CI], 0
.ucc_if_loop:
    mov rcx, [rbp - UCC_CI]
    cmp rcx, [rbp - UCC_CN]
    jae .ucc_next
    mov rdi, rbx
    lea rsi, [rel unp_if_str]
    mov edx, 4
    call unp_bytes
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UCC_CL]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UCC_CI]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov edx, PR_TEST + 1
    call unp_expr
    test eax, eax
    jz .ucc_fail
    inc qword [rbp - UCC_CI]
    jmp .ucc_if_loop
.ucc_next:
    inc qword [rbp - UCC_I]
    jmp .ucc_loop
.ucc_ok:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.ucc_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC unp_comp_clauses

;; ============================================================================
;; unp_lambda_args(rdi = UnpCtx*, esi = args_node) -> eax = 1 ok, 0 err
;; Emits lambda parameter list (leading space only if non-empty).
;; ============================================================================
ULA_CTX     equ 8
ULA_NODE    equ 16
ULA_NPOS    equ 24
ULA_POSONLY equ 32
ULA_NKW     equ 40
ULA_VARARG  equ 48
ULA_VARKW   equ 56
ULA_I       equ 64
ULA_FIRST   equ 72
ULA_FRAME   equ 80              ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL unp_lambda_args, ULA_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - ULA_CTX], rdi
    mov [rbp - ULA_NODE], rsi

    test esi, esi
    jz .ula_ok
    mov rdi, [rbx + UNP_COMP]
    call ast_at
    mov ecx, [rax + AstNode.a]          ; AST_EXTRA
    mov edx, [rax + AstNode.b]
    mov [rbp - ULA_VARARG], rdx
    mov edx, [rax + AstNode.c]
    mov [rbp - ULA_VARKW], rdx

    mov rdi, [rbx + UNP_COMP]
    mov esi, ecx
    call ast_at
    mov ecx, [rax + AstNode.a]
    mov [rbp - ULA_NPOS], rcx
    mov ecx, [rax + AstNode.b]
    mov [rbp - ULA_POSONLY], rcx
    mov ecx, [rax + AstNode.c]
    mov [rbp - ULA_NKW], rcx

    ; Any parameter at all?
    mov rax, [rbp - ULA_NPOS]
    or rax, [rbp - ULA_NKW]
    or rax, [rbp - ULA_VARARG]
    or rax, [rbp - ULA_VARKW]
    jz .ula_ok
    ; Match CPython ast_unparse.c: emit space after "lambda" only when
    ; positional parameters exist (not before *args, *, or **kwargs).
    cmp qword [rbp - ULA_NPOS], 0
    je .ula_no_space
    mov rdi, rbx
    mov sil, ' '
    call unp_ch
.ula_no_space:

    mov qword [rbp - ULA_FIRST], 1
    mov qword [rbp - ULA_I], 0

    ; Positional-only + regular positional args
.ula_pos_loop:
    mov rcx, [rbp - ULA_I]
    cmp rcx, [rbp - ULA_NPOS]
    jae .ula_after_pos
    ; Emit "/" right after posonly args
    mov rdx, [rbp - ULA_POSONLY]
    test rdx, rdx
    jz .ula_pos_emit
    cmp rcx, rdx
    jne .ula_pos_emit
    mov rdi, rbx
    lea rsi, [rel unp_slash_sep]
    mov edx, 3
    call unp_bytes
.ula_pos_emit:
    cmp qword [rbp - ULA_FIRST], 0
    jne .ula_pos_no_comma
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ula_pos_no_comma:
    mov qword [rbp - ULA_FIRST], 0
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - ULA_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - ULA_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    call unp_one_arg
    test eax, eax
    jz .ula_fail
    inc qword [rbp - ULA_I]
    jmp .ula_pos_loop

.ula_after_pos:
    ; If all positional args were posonly (npos == posonly > 0), emit ", /"
    mov rax, [rbp - ULA_POSONLY]
    test rax, rax
    jz .ula_vararg
    cmp rax, [rbp - ULA_NPOS]
    jne .ula_vararg
    mov rdi, rbx
    lea rsi, [rel unp_slash_sep]
    mov edx, 3
    call unp_bytes

.ula_vararg:
    mov rax, [rbp - ULA_VARARG]
    test rax, rax
    jz .ula_bare_star
    cmp qword [rbp - ULA_FIRST], 0
    jne .ula_va_nc
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ula_va_nc:
    mov qword [rbp - ULA_FIRST], 0
    mov rdi, rbx
    mov sil, '*'
    call unp_ch
    mov rdi, rbx
    mov esi, [rbp - ULA_VARARG]
    call unp_one_arg
    test eax, eax
    jz .ula_fail
    jmp .ula_kwonly

.ula_bare_star:
    cmp qword [rbp - ULA_NKW], 0
    je .ula_varkw
    cmp qword [rbp - ULA_FIRST], 0
    jne .ula_bs_nc
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ula_bs_nc:
    mov qword [rbp - ULA_FIRST], 0
    mov rdi, rbx
    mov sil, '*'
    call unp_ch

.ula_kwonly:
    mov rcx, [rbp - ULA_NPOS]
    mov [rbp - ULA_I], rcx
    mov r12, rcx
    add r12, [rbp - ULA_NKW]
.ula_kw_loop:
    cmp [rbp - ULA_I], r12
    jae .ula_varkw
    cmp qword [rbp - ULA_FIRST], 0
    jne .ula_kw_nc
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ula_kw_nc:
    mov qword [rbp - ULA_FIRST], 0
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - ULA_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - ULA_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    call unp_one_arg
    test eax, eax
    jz .ula_fail
    inc qword [rbp - ULA_I]
    jmp .ula_kw_loop

.ula_varkw:
    mov rax, [rbp - ULA_VARKW]
    test rax, rax
    jz .ula_ok
    cmp qword [rbp - ULA_FIRST], 0
    jne .ula_vkw_nc
    mov rdi, rbx
    lea rsi, [rel unp_comma_sp]
    mov edx, 2
    call unp_bytes
.ula_vkw_nc:
    mov rdi, rbx
    lea rsi, [rel unp_dstar]
    mov edx, 2
    call unp_bytes
    mov rdi, rbx
    mov esi, [rbp - ULA_VARKW]
    call unp_one_arg
    test eax, eax
    jz .ula_fail

.ula_ok:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.ula_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC unp_lambda_args

;; ============================================================================
;; unp_one_arg(rdi = UnpCtx*, esi = AST_ARG node) -> eax = 1 ok, 0 err
;; Emits `name` or `name=default`.
;; ============================================================================
UOA_CTX   equ 8
UOA_DEF   equ 16
UOA_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL unp_one_arg, UOA_FRAME
    mov [rbp - UOA_CTX], rdi
    mov rdi, [rdi + UNP_COMP]
    call ast_at
    mov ecx, [rax + AstNode.c]          ; default expr or 0
    mov [rbp - UOA_DEF], rcx
    mov esi, [rax + AstNode.a]          ; name obj idx
    mov rdi, [rbp - UOA_CTX]
    call unp_name_idx
    mov esi, [rbp - UOA_DEF]
    test esi, esi
    jz .uoa_ok
    mov rdi, [rbp - UOA_CTX]
    mov sil, '='
    call unp_ch
    mov rdi, [rbp - UOA_CTX]
    mov esi, [rbp - UOA_DEF]
    mov edx, PR_TEST
    call unp_expr
    leave
    ret
.uoa_ok:
    mov eax, 1
    leave
    ret
END_FUNC unp_one_arg

;; ============================================================================
;; unp_fstr_escape(rdi = UnpCtx*, rsi = PyStrObject*) -> void
;; Appends a literal f-string piece with `{` -> `{{` and `}` -> `}}`.
;; ============================================================================
UFE_CTX   equ 8
UFE_PTR   equ 16
UFE_LEN   equ 24
UFE_I     equ 32
UFE_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL unp_fstr_escape, UFE_FRAME
    mov [rbp - UFE_CTX], rdi
    lea rax, [rsi + PyStrObject.data]
    mov [rbp - UFE_PTR], rax
    mov rax, [rsi + PyStrObject.ob_size]
    mov [rbp - UFE_LEN], rax
    mov qword [rbp - UFE_I], 0
.ufe_loop:
    mov rcx, [rbp - UFE_I]
    cmp rcx, [rbp - UFE_LEN]
    jae .ufe_done
    mov rax, [rbp - UFE_PTR]
    movzx esi, byte [rax + rcx]
    cmp sil, '{'
    je .ufe_dup
    cmp sil, '}'
    je .ufe_dup
    mov rdi, [rbp - UFE_CTX]
    call unp_ch
    jmp .ufe_next
.ufe_dup:
    push rsi
    sub rsp, 8
    mov rdi, [rbp - UFE_CTX]
    call unp_ch
    add rsp, 8
    pop rsi
    mov rdi, [rbp - UFE_CTX]
    call unp_ch
.ufe_next:
    inc qword [rbp - UFE_I]
    jmp .ufe_loop
.ufe_done:
    leave
    ret
END_FUNC unp_fstr_escape

;; ============================================================================
;; unp_fstr_elem(rdi = UnpCtx*, esi = elem_node, edx = is_spec) -> eax = 1/0
;; ============================================================================
UFM_CTX   equ 8
UFM_SPEC  equ 16
UFM_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL unp_fstr_elem, UFM_FRAME
    mov [rbp - UFM_CTX], rdi
    mov [rbp - UFM_SPEC], rdx
    mov rdi, [rdi + UNP_COMP]
    push rsi
    sub rsp, 8
    call ast_at
    add rsp, 8
    pop rsi
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_CONST
    je .ufm_const
    cmp ecx, AST_JOINEDSTR
    je .ufm_joined
    cmp ecx, AST_FORMATTEDVALUE
    je .ufm_fval
    xor eax, eax
    leave
    ret
.ufm_const:
    mov esi, [rax + AstNode.a]
    mov rcx, [rbp - UFM_CTX]
    mov rdi, [rcx + UNP_COMP]
    call ast_obj_at
    test rax, rax
    jz .ufm_fail
    mov rdi, [rbp - UFM_CTX]
    mov rsi, rax
    call unp_fstr_escape
    mov eax, 1
    leave
    ret
.ufm_joined:
    mov rdi, [rbp - UFM_CTX]
    mov edx, [rbp - UFM_SPEC]
    call unp_joinedstr
    leave
    ret
.ufm_fval:
    mov rdi, [rbp - UFM_CTX]
    call unp_formattedvalue
    leave
    ret
.ufm_fail:
    xor eax, eax
    leave
    ret
END_FUNC unp_fstr_elem

;; ============================================================================
;; unp_joinedstr(rdi = UnpCtx*, esi = node, edx = is_format_spec) -> eax = 1/0
;; Builds f-string body in a temporary buffer, then writes `f` + repr(body)
;; (or raw body when is_format_spec != 0).
;; ============================================================================
UJS_OUT   equ 8
UJS_NODE  equ 16
UJS_SPEC  equ 24
UJS_N     equ 32
UJS_I     equ 40
UJS_BODY  equ 80                ; UNP_SIZE = 40 bytes (41..80)
UJS_FRAME equ 88                ; + 3 pushes = 112, 16-aligned
DEF_FUNC_LOCAL unp_joinedstr, UJS_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - UJS_OUT], rdi
    mov [rbp - UJS_NODE], rsi
    mov [rbp - UJS_SPEC], rdx

    lea rbx, [rbp - UJS_BODY]
    mov rax, [rdi + UNP_COMP]
    mov [rbx + UNP_COMP], rax
    mov qword [rbx + UNP_BUF + Buf.data], 0
    mov qword [rbx + UNP_BUF + Buf.len], 0
    mov qword [rbx + UNP_BUF + Buf.cap], 0
    mov qword [rbx + UNP_BUF + Buf.elsz], 1

    mov rdi, rax
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - UJS_N], rcx
    mov qword [rbp - UJS_I], 0

.ujs_loop:
    mov rcx, [rbp - UJS_I]
    cmp rcx, [rbp - UJS_N]
    jae .ujs_finish
    mov rdi, [rbx + UNP_COMP]
    mov esi, [rbp - UJS_NODE]
    call ast_at
    mov rsi, rax
    mov edx, [rbp - UJS_I]
    mov rdi, [rbx + UNP_COMP]
    call ast_child
    mov rdi, rbx
    mov esi, eax
    mov edx, [rbp - UJS_SPEC]
    call unp_fstr_elem
    test eax, eax
    jz .ujs_fail
    inc qword [rbp - UJS_I]
    jmp .ujs_loop

.ujs_finish:
    cmp qword [rbp - UJS_SPEC], 0
    jne .ujs_raw
    mov rdi, [rbx + UNP_BUF + Buf.data]
    mov rsi, [rbx + UNP_BUF + Buf.len]
    test rdi, rdi
    jnz .ujs_mkstr
    lea rdi, [rel unp_empty_cstr]
    xor esi, esi
.ujs_mkstr:
    call str_new_heap
    mov r12, rax
    mov rdi, r12
    call obj_repr               ; err: 0 checked below
    mov r13, rax
    mov rdi, r12
    call obj_decref
    test r13, r13
    jz .ujs_fail
    mov rdi, [rbp - UJS_OUT]
    mov sil, 'f'
    call unp_ch
    mov rdi, [rbp - UJS_OUT]
    mov rsi, r13
    call unp_pystr
    mov rdi, r13
    call obj_decref
    jmp .ujs_ok

.ujs_raw:
    mov rdi, [rbp - UJS_OUT]
    mov rsi, [rbx + UNP_BUF + Buf.data]
    mov rdx, [rbx + UNP_BUF + Buf.len]
    call unp_bytes

.ujs_ok:
    lea rdi, [rbx + UNP_BUF]
    call buf_free
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ujs_fail:
    lea rdi, [rbx + UNP_BUF]
    call buf_free
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC unp_joinedstr

;; ============================================================================
;; unp_formattedvalue(rdi = UnpCtx*, esi = node) -> eax = 1 ok, 0 err
;; ============================================================================
UFV_OUT   equ 8
UFV_NODE  equ 16
UFV_CONV  equ 24
UFV_SPEC  equ 32
UFV_TMP   equ 72                ; UNP_SIZE = 40 bytes
UFV_FRAME equ 80                ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL unp_formattedvalue, UFV_FRAME
    push rbx
    push r12

    mov [rbp - UFV_OUT], rdi
    mov [rbp - UFV_NODE], rsi

    lea rbx, [rbp - UFV_TMP]
    mov rax, [rdi + UNP_COMP]
    mov [rbx + UNP_COMP], rax
    mov qword [rbx + UNP_BUF + Buf.data], 0
    mov qword [rbx + UNP_BUF + Buf.len], 0
    mov qword [rbx + UNP_BUF + Buf.cap], 0
    mov qword [rbx + UNP_BUF + Buf.elsz], 1

    mov rdi, rax
    call ast_at
    movzx ecx, byte [rax + AstNode.subkind]
    mov [rbp - UFV_CONV], rcx
    mov ecx, [rax + AstNode.b]
    mov [rbp - UFV_SPEC], rcx
    mov esi, [rax + AstNode.a]          ; value expr

    mov rdi, rbx
    mov edx, PR_TEST + 1
    call unp_expr
    test eax, eax
    jz .ufv_fail

    ; If formatted expression begins with '{', emit "{ " to avoid "{{".
    mov rdi, [rbp - UFV_OUT]
    mov sil, '{'
    call unp_ch
    cmp qword [rbx + UNP_BUF + Buf.len], 0
    je .ufv_write_expr
    mov rax, [rbx + UNP_BUF + Buf.data]
    cmp byte [rax], '{'
    jne .ufv_write_expr
    mov rdi, [rbp - UFV_OUT]
    mov sil, ' '
    call unp_ch
.ufv_write_expr:
    mov rdi, [rbp - UFV_OUT]
    mov rsi, [rbx + UNP_BUF + Buf.data]
    mov rdx, [rbx + UNP_BUF + Buf.len]
    call unp_bytes

    ; Conversion: 1=!s, 2=!r, 3=!a
    mov rcx, [rbp - UFV_CONV]
    test rcx, rcx
    jz .ufv_spec
    cmp rcx, 1
    je .ufv_cs
    cmp rcx, 2
    je .ufv_cr
    cmp rcx, 3
    je .ufv_ca
    jmp .ufv_spec
.ufv_cs:
    lea rsi, [rel unp_conv_s]
    jmp .ufv_emit_c
.ufv_cr:
    lea rsi, [rel unp_conv_r]
    jmp .ufv_emit_c
.ufv_ca:
    lea rsi, [rel unp_conv_a]
.ufv_emit_c:
    mov rdi, [rbp - UFV_OUT]
    mov edx, 2
    call unp_bytes

.ufv_spec:
    mov esi, [rbp - UFV_SPEC]
    test esi, esi
    jz .ufv_close
    mov rdi, [rbp - UFV_OUT]
    mov sil, ':'
    call unp_ch
    mov rdi, [rbp - UFV_OUT]
    mov esi, [rbp - UFV_SPEC]
    mov edx, 1                          ; is_format_spec = 1
    call unp_fstr_elem
    test eax, eax
    jz .ufv_fail

.ufv_close:
    mov rdi, [rbp - UFV_OUT]
    mov sil, '}'
    call unp_ch
    lea rdi, [rbx + UNP_BUF]
    call buf_free
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.ufv_fail:
    lea rdi, [rbx + UNP_BUF]
    call buf_free
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC unp_formattedvalue

section .rodata

unp_empty_cstr: db 0
unp_ellipsis:   db "...", 0
unp_inf_str:    db "1e309", 0
unp_comma_sp:   db ", ", 0
unp_colon_sp:   db ": ", 0
unp_empty_tup:  db "()", 0
unp_dstar:      db "**", 0
unp_not_sp:     db "not ", 0
unp_and_str:    db " and ", 0
unp_or_str:     db " or ", 0
unp_if_str:     db " if ", 0
unp_else_str:   db " else ", 0
unp_lambda_str: db "lambda", 0
unp_walrus:     db " := ", 0
unp_yield_open: db "(yield", 0
unp_yfrom_open: db "(yield from ", 0
unp_await_str:  db "await ", 0
unp_for_str:    db " for ", 0
unp_async_for:  db " async for ", 0
unp_in_str:     db " in ", 0
unp_slash_sep:  db ", /", 0
unp_conv_s:     db "!s", 0
unp_conv_r:     db "!r", 0
unp_conv_a:     db "!a", 0

unp_uop_chars:  db '+', '-', '~'

; Indexed by NB_* (0..12)
unp_binop_prec:
    db PR_ARITH     ; 0  NB_ADD
    db PR_BAND      ; 1  NB_AND
    db PR_TERM      ; 2  NB_FLOOR_DIVIDE
    db PR_SHIFT     ; 3  NB_LSHIFT
    db PR_TERM      ; 4  NB_MATRIX_MULTIPLY
    db PR_TERM      ; 5  NB_MULTIPLY
    db PR_TERM      ; 6  NB_REMAINDER
    db PR_BOR       ; 7  NB_OR
    db PR_POWER     ; 8  NB_POWER
    db PR_SHIFT     ; 9  NB_RSHIFT
    db PR_ARITH     ; 10 NB_SUBTRACT
    db PR_TERM      ; 11 NB_TRUE_DIVIDE
    db PR_BXOR      ; 12 NB_XOR

unp_op_add:     db " + ", 0
unp_op_and:     db " & ", 0
unp_op_fdiv:    db " // ", 0
unp_op_lsh:     db " << ", 0
unp_op_mat:     db " @ ", 0
unp_op_mul:     db " * ", 0
unp_op_mod:     db " % ", 0
unp_op_or:      db " | ", 0
unp_op_pow:     db " ** ", 0
unp_op_rsh:     db " >> ", 0
unp_op_sub:     db " - ", 0
unp_op_tdiv:    db " / ", 0
unp_op_xor:     db " ^ ", 0

align 8
unp_binop_strs:
    dq unp_op_add, unp_op_and, unp_op_fdiv, unp_op_lsh
    dq unp_op_mat, unp_op_mul, unp_op_mod, unp_op_or
    dq unp_op_pow, unp_op_rsh, unp_op_sub, unp_op_tdiv, unp_op_xor

unp_cmp_lt:     db " < ", 0
unp_cmp_le:     db " <= ", 0
unp_cmp_eq:     db " == ", 0
unp_cmp_ne:     db " != ", 0
unp_cmp_gt:     db " > ", 0
unp_cmp_ge:     db " >= ", 0
unp_cmp_in:     db " in ", 0
unp_cmp_notin:  db " not in ", 0
unp_cmp_is:     db " is ", 0
unp_cmp_isnot:  db " is not ", 0

align 8
unp_cmp_strs:
    dq unp_cmp_lt, unp_cmp_le, unp_cmp_eq, unp_cmp_ne
    dq unp_cmp_gt, unp_cmp_ge, unp_cmp_in, unp_cmp_notin
    dq unp_cmp_is, unp_cmp_isnot

ASM_INIT
