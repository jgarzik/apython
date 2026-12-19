; codegen_comp.asm - Comprehensions and generator expressions
;
; PEP 709: sync list, set, and dict comprehensions are inlined into their
; enclosing frame using LOAD_FAST_AND_CLEAR / STORE_FAST (with MAKE_CELL for
; captured iteration variables and an exception-table cleanup handler to
; restore shadowed locals on exception).  Generator expressions and async
; comprehensions keep the nested-function form taking `.0`.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"
extern cg_check_blocks
extern buf_init
extern buf_free
extern buf_push_u32
extern ast_obj_at
extern sym_lp_index

extern asm_assemble
extern ast_at
extern ast_child
extern ast_span_at
extern cg_const
extern ast_obj
extern cg_emit
extern cg_emit_jump
extern cg_emit_jump_back
extern cg_expr
extern cg_jump_if
extern cg_set_loc
extern cg_label_bind
extern cg_label_new
extern cg_nameop
extern cg_store
extern cg_unit_free
extern cg_unit_init
extern comp_intern_cstr
extern obj_decref
extern str_from_cstr_heap
extern sym_at
extern comp_error_node
extern sym_get
extern sym_add
extern sym_scope_of
extern sym_flags_of
extern sym_is_function_like
extern sym_add_unique
extern sym_str_eq
extern sym_dict_key_at
extern sym_finalize
extern cg_cell_prologue
extern cg_closure_tuple
extern cg_send_loop
extern cg_await_value
extern cg_push_handler
extern cg_pop_handler
extern tuple_type


; --- Named frame-layout constants ---
CM2_LINE  equ 32
CM2_SCOPE equ 40
CM2_CODE  equ 48
CM2_NAME  equ 56
CM2_KIND   equ 64
CM2_AITER  equ 72
CM2_OLDSCP equ 80
CM2_UNIT2  equ 88 + CompUnit_size
CM2_FRAME  equ ((CM2_UNIT2 + 15) / 16) * 16 + 8     ; + 3 pushes = 16-aligned

section .text

;; ============================================================================
;; cg_e_comprehension(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;; ============================================================================
DEF_FUNC cg_e_comprehension, CM2_FRAME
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
    mov [rbp - CM2_LINE], rcx
    mov [r12 + CompUnit.curline], ecx
    movzx ecx, word [rax + AstNode.flags]
    mov [rbp - CM2_SCOPE], rcx
    movzx ecx, byte [rax + AstNode.kind]
    mov [rbp - CM2_KIND], rcx

    ; PEP 709: sync list/set/dict comprehensions are emitted inline into the
    ; enclosing frame (no nested code object, no <listcomp> traceback frame).
    mov rdi, rbx
    mov rsi, [rbp - CM2_SCOPE]
    call sym_at
    test dword [rax + Scope.flags], SCF_ASYNC_MISUSED
    jnz .misused
    test dword [rax + Scope.flags], SCF_INLINED
    jz .nested_comp
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_e_comp_inlined
    jmp .ret

.misused:
    mov rdi, rbx
    mov rsi, r13
    CSTRING rdx, "asynchronous comprehension outside of an asynchronous function"
    call comp_error_node
    jmp .ret

.nested_comp:
    ; Save caller's cur_scope (may be an enclosing inlined comprehension).
    mov eax, [rbx + Comp.cur_scope]
    mov [rbp - CM2_OLDSCP], rax

    ; Settle the comprehension scope's layout before emitting into it.
    mov rax, [rbp - CM2_SCOPE]
    mov [rbx + Comp.cur_scope], eax
    mov rdi, rbx
    mov rsi, [rbp - CM2_SCOPE]
    xor edx, edx
    call sym_finalize
    test eax, eax
    jz .fail_restore

    mov rdi, rbx
    lea rsi, [rbp - CM2_UNIT2]
    mov rdx, r13
    call cg_comp_body
    mov [rbp - CM2_CODE], rax
    test rax, rax
    jz .fail_restore
    ; CompUnit.consts holds a BORROWED pointer, so the arena has to own this
    ; reference -- otherwise nothing ever releases it and every comprehension
    ; leaks its code object.
    mov rdi, rbx
    mov rsi, rax
    call ast_obj

    ; Back in the caller's scope for the iterable and the call.
    mov eax, [rbp - CM2_OLDSCP]
    mov [rbx + Comp.cur_scope], eax

    mov rdi, r12
    mov esi, OP_PUSH_NULL
    xor edx, edx
    mov rcx, [rbp - CM2_LINE]
    call cg_emit

    ; A comprehension that captured anything needs a closure like any other
    ; nested function -- `[x + n for x in it]` inside a function reads n.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CM2_SCOPE]
    mov rcx, [rbp - CM2_LINE]
    call cg_closure_tuple
    cmp rax, -1
    je .fail
    mov [rbp - CM2_NAME], rax

    mov rdi, r12
    mov rsi, [rbp - CM2_CODE]
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CM2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_MAKE_FUNCTION
    mov rdx, [rbp - CM2_NAME]
    mov rcx, [rbp - CM2_LINE]
    call cg_emit

    ; The outermost iterable is evaluated here, not inside: that is why
    ; `[x for x in undefined]` raises at the comprehension rather than lazily.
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
    movzx ecx, byte [rax + AstNode.subkind]
    mov [rbp - CM2_AITER], rcx
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov esi, OP_GET_ITER
    cmp qword [rbp - CM2_AITER], 0
    je .sync_outer
    mov esi, OP_GET_AITER
.sync_outer:
    mov rdi, r12
    xor edx, edx
    mov rcx, [rbp - CM2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_CALL
    mov edx, 1
    mov rcx, [rbp - CM2_LINE]
    call cg_emit

    ; A list, set or dict comprehension that had to become a coroutine hands
    ; back an awaitable rather than the container, so the await belongs here.
    ; A generator expression does not: `(x async for x in y)` IS the async
    ; generator, and awaiting it would consume it.
    cmp qword [rbp - CM2_KIND], AST_GENEXP
    je .no_await
    mov rdi, rbx
    mov rsi, [rbp - CM2_SCOPE]
    call sym_at
    test dword [rax + Scope.flags], SCF_COROUTINE
    jz .no_await
    mov rdi, r12
    mov rsi, [rbp - CM2_LINE]
    xor edx, edx
    call cg_await_value
    test eax, eax
    jz .fail
.no_await:
    mov eax, 1
    jmp .ret
.fail_restore:
    mov eax, [rbp - CM2_OLDSCP]
    mov [rbx + Comp.cur_scope], eax
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_comprehension

;; ============================================================================
;; cg_comp_body(Comp *c, CompUnit *u, uint32_t node) -> PyCodeObject*, or 0
;;
;;     BUILD_LIST 0                (or BUILD_SET / BUILD_MAP; nothing for a
;;                                  generator expression)
;;     LOAD_FAST .0
;;   top: FOR_ITER exit
;;     <store target>
;;     [<condition>; POP_JUMP_IF_FALSE top]  for each condition
;;     ... inner clauses, nested the same way ...
;;     <element>; LIST_APPEND n     (or SET_ADD / MAP_ADD / YIELD_VALUE)
;;     JUMP_BACKWARD top
;;   exit: END_FOR
;;     RETURN_VALUE                (RETURN_CONST None for a generator)
;;
;; The accumulator sits beneath every loop's iterator, so the LIST_APPEND oparg
;; counts back past them -- one per enclosing clause.
;; ============================================================================
CB2_LINE  equ 32
CB2_SCOPE equ 40
CB2_KIND  equ 48
CB2_NAME  equ 56
CB2_CODE  equ 64
CB2_ASYNC equ 72
CB2_FRAME equ 88          ; + 3 pushes = 112
DEF_FUNC_LOCAL cg_comp_body, CB2_FRAME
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
    mov [rbp - CB2_LINE], rcx
    movzx ecx, word [rax + AstNode.flags]
    mov [rbp - CB2_SCOPE], rcx
    movzx ecx, byte [rax + AstNode.kind]
    mov [rbp - CB2_KIND], rcx

    ; A name for tracebacks, matching CPython's.
    lea rdi, [rel cm_listcomp]
    cmp qword [rbp - CB2_KIND], AST_SETCOMP
    jne .not_set
    lea rdi, [rel cm_setcomp]
    jmp .have_name
.not_set:
    cmp qword [rbp - CB2_KIND], AST_DICTCOMP
    jne .not_dict
    lea rdi, [rel cm_dictcomp]
    jmp .have_name
.not_dict:
    cmp qword [rbp - CB2_KIND], AST_GENEXP
    jne .have_name
    lea rdi, [rel cm_genexpr]
.have_name:
    call str_from_cstr_heap
    mov [rbp - CB2_NAME], rax

    mov rdi, r12
    mov rsi, [rbx + Comp.filename]
    mov rdx, [rbp - CB2_NAME]
    call cg_unit_init
    mov rax, [rbp - CB2_SCOPE]
    mov [r12 + CompUnit.scope], eax
    mov [r12 + CompUnit.comp], rbx
    mov rdi, rbx
    mov rsi, r12
    mov edx, eax
    extern cg_set_qualname
    call cg_set_qualname
    mov rax, [rbp - CB2_LINE]
    mov [r12 + CompUnit.firstline], eax
    mov [r12 + CompUnit.curline], eax
    mov dword [r12 + CompUnit.flags], CO_OPTIMIZED | CO_NEWLOCALS | CO_NESTED
    mov dword [r12 + CompUnit.argcount], 1      ; the implicit .0

    ; A comprehension containing `async for` or `await` is a coroutine (or, if
    ; it is also a generator expression, an async generator).  Which of the
    ; three it is decides both the flag and whether the caller awaits the call.
    mov rdi, rbx
    mov rsi, [rbp - CB2_SCOPE]
    call sym_at
    mov edx, [rax + Scope.flags]
    and edx, SCF_COROUTINE
    mov [rbp - CB2_ASYNC], rdx
    xor ecx, ecx
    cmp qword [rbp - CB2_KIND], AST_GENEXP
    jne .not_gen
    mov ecx, CO_GENERATOR
    test rdx, rdx
    jz .not_gen
    mov ecx, CO_ASYNC_GENERATOR
.not_gen:
    test rdx, rdx
    jz .have_flag
    test ecx, ecx
    jnz .have_flag
    mov ecx, CO_COROUTINE
.have_flag:
    or dword [r12 + CompUnit.flags], ecx

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CB2_SCOPE]
    call cg_cell_prologue
    test eax, eax
    jz .fail

    ; A generator expression must announce itself before RESUME, or the body
    ; runs eagerly on the first call rather than producing a generator.
    cmp qword [rbp - CB2_KIND], AST_GENEXP
    je .gen_prologue
    cmp qword [rbp - CB2_ASYNC], 0
    je .no_gen_prologue
.gen_prologue:
    mov rdi, r12
    mov esi, OP_RETURN_GENERATOR
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov ecx, [rax + Instr.line]
    test ecx, ecx
    jnz .rg_has_line
    or byte [rax + Instr.flags], IF_NOLINE
.rg_has_line:
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
.no_gen_prologue:

    mov rdi, r12
    mov esi, OP_RESUME
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE

    ; The accumulator, except for a generator, which yields instead.
    cmp qword [rbp - CB2_KIND], AST_GENEXP
    je .no_accum
    mov esi, OP_BUILD_LIST
    cmp qword [rbp - CB2_KIND], AST_SETCOMP
    jne .not_set2
    mov esi, OP_BUILD_SET
    jmp .emit_accum
.not_set2:
    cmp qword [rbp - CB2_KIND], AST_DICTCOMP
    jne .emit_accum
    mov esi, OP_BUILD_MAP
.emit_accum:
    mov rdi, r12
    xor edx, edx
    mov rcx, [rbp - CB2_LINE]
    call cg_emit
.no_accum:

    ; The clauses, nested innermost-last.  This is the nested-function form,
    ; so the outermost iterator is the parameter rather than the stack.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call cg_comp_clause
    test eax, eax
    jz .fail

    cmp qword [rbp - CB2_KIND], AST_GENEXP
    je .gen_return
    mov rdi, r12
    mov esi, OP_RETURN_VALUE
    xor edx, edx
    mov rcx, [rbp - CB2_LINE]
    call cg_emit
    jmp .assemble
.gen_return:
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov ecx, [r12 + CompUnit.lastline]
    mov [r12 + CompUnit.curline], ecx
    mov eax, [r12 + CompUnit.lastend]
    mov [r12 + CompUnit.curend], eax
    mov eax, [r12 + CompUnit.lastcol]
    mov [r12 + CompUnit.curcol], eax
    mov eax, [r12 + CompUnit.lastendcol]
    mov [r12 + CompUnit.curendcol], eax
    mov rdi, r12
    mov esi, OP_RETURN_CONST
    call cg_emit
    cmp dword [rax + Instr.line], 0
    jnz .assemble
    or byte [rax + Instr.flags], IF_NOLINE

.assemble:
    mov rdi, rbx
    mov rsi, r12
    call asm_assemble
    mov [rbp - CB2_CODE], rax
    mov rdi, r12
    call cg_unit_free
    mov rdi, [rbp - CB2_NAME]
    call obj_decref
    mov rax, [rbp - CB2_CODE]
    jmp .ret
.fail:
    mov rdi, r12
    call cg_unit_free
    mov rdi, [rbp - CB2_NAME]
    call obj_decref
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_comp_body

;; ============================================================================
;; cg_comp_clause(Comp *c, CompUnit *u, uint32_t node, uint64_t i,
;;                int on_stack, uint64_t depth) -> 1 ok, 0 error
;; One `for` clause, with the remaining ones -- and finally the element --
;; nested inside it.
;;
;; `on_stack` says where the OUTERMOST iterator comes from: a nested
;; comprehension is a function and takes it as the parameter `.0`, an inlined
;; one has it on the stack already.  It only matters for clause 0.
;; `depth` counts live iterators currently on the stack above the accumulator
;; (may be less than `i` when an inner clause uses the 1-element assignment
;; idiom `for y in [expr]`).
;; ============================================================================
CC5_I     equ 32
CC5_LINE  equ 40
CC5_TOP   equ 48
CC5_EXIT  equ 56
CC5_CL    equ 64
CC5_N     equ 72
CC5_J     equ 80
CC5_KIND  equ 88
CC5_CONT  equ 96
CC5_ASYNC equ 104
CC5_STACK equ 112         ; is the outermost iterator already on the stack?
CC5_DEPTH equ 120         ; live iterators on the stack above accumulator
CC5_FRAME equ 136         ; + 3 pushes = 160
DEF_FUNC_LOCAL cg_comp_clause, CC5_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CC5_I], rcx
    mov [rbp - CC5_STACK], r8
    mov [rbp - CC5_DEPTH], r9

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CC5_LINE], rcx
    movzx ecx, byte [rax + AstNode.kind]
    mov [rbp - CC5_KIND], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CC5_N], rcx

    mov rax, [rbp - CC5_I]
    cmp rax, [rbp - CC5_N]
    jb .one_clause

    ; Past the last clause: emit the element and accumulate it.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CC5_DEPTH]
    call cg_comp_element
    jmp .ret

.one_clause:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CC5_I]
    mov rdi, rbx
    call ast_child
    mov [rbp - CC5_CL], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx ecx, byte [rax + AstNode.subkind]
    mov [rbp - CC5_ASYNC], rcx

    ; The outermost iterable arrives as the parameter -- or is already on the
    ; stack, for an inlined comprehension; the rest are evaluated here, one
    ; loop deeper each time.
    cmp qword [rbp - CC5_I], 0
    jne .inner_iter
    cmp qword [rbp - CC5_STACK], 0
    jne .loop_top
    mov rdi, rbx
    lea rsi, [rel cm_dot_zero]
    call comp_intern_cstr
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_LOAD
    xor r8d, r8d
    call cg_nameop
    test eax, eax
    jz .fail
    jmp .loop_top
.inner_iter:
    ; Sync inner clause assignment idiom: `for y in [expr]` or `for y in (expr,)`
    ; (including constant-folded 1-tuple) evaluates expr once and stores directly
    ; into target without GET_ITER / FOR_ITER / END_FOR.
    cmp qword [rbp - CC5_ASYNC], 0
    jne .inner_iter_loop
    mov rdi, rbx
    mov rsi, [rbp - CC5_CL]
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_LIST
    je .check_single_seq
    cmp ecx, AST_TUPLE
    je .check_single_seq
    cmp ecx, AST_CONST
    jne .inner_iter_loop
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    V_TEST_PTR rax, rcx
    ja .inner_iter_loop
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, tuple_type
    jne .inner_iter_loop
    cmp qword [rax + PyTupleObject.ob_size], 1
    jne .inner_iter_loop
    ; 1-element constant tuple: LOAD_CONST item[0]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rsi, [rax]
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CC5_LINE]
    call cg_emit
    jmp .single_assign

.check_single_seq:
    cmp dword [rax + AstNode.nchild], 1
    jne .inner_iter_loop
    mov rsi, rax
    xor edx, edx
    mov rdi, rbx
    call ast_child
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_STARRED
    pop rdx
    pop rdx
    je .inner_iter_loop
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

.single_assign:
    mov rdi, rbx
    mov rsi, [rbp - CC5_CL]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .fail

    mov rdi, r12
    call cg_label_new
    mov [rbp - CC5_EXIT], rax

    mov qword [rbp - CC5_J], 0
.sa_cond:
    mov rdi, rbx
    mov rsi, [rbp - CC5_CL]
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    cmp [rbp - CC5_J], rcx
    jae .sa_nest
    mov rsi, rax
    mov rdx, [rbp - CC5_J]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_POP_JUMP_IF_FALSE
    mov rdx, [rbp - CC5_EXIT]
    mov rcx, [rbp - CC5_LINE]
    call cg_emit_jump
    inc qword [rbp - CC5_J]
    jmp .sa_cond

.sa_nest:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CC5_I]
    inc rcx
    mov r8, [rbp - CC5_STACK]
    mov r9, [rbp - CC5_DEPTH]           ; no iterator pushed on stack!
    call cg_comp_clause
    test eax, eax
    jz .fail
    mov rdi, r12
    mov rsi, [rbp - CC5_EXIT]
    call cg_label_bind
    mov eax, 1
    jmp .ret

.inner_iter_loop:
    mov rdi, rbx
    mov rsi, [rbp - CC5_CL]
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov esi, OP_GET_ITER
    cmp qword [rbp - CC5_ASYNC], 0
    je .sync_iter
    mov esi, OP_GET_AITER
.sync_iter:
    mov rdi, r12
    xor edx, edx
    mov rcx, [rbp - CC5_LINE]
    call cg_emit

.loop_top:
    mov rdi, r12
    call cg_label_new
    mov [rbp - CC5_TOP], rax
    mov rdi, r12
    call cg_label_new
    mov [rbp - CC5_EXIT], rax
    mov rdi, r12
    call cg_label_new
    mov [rbp - CC5_CONT], rax
    mov rdi, r12
    mov rsi, [rbp - CC5_TOP]
    call cg_label_bind
    cmp qword [rbp - CC5_ASYNC], 0
    jne .async_head
    ; Attribute FOR_ITER to the clause's iterable span so next() tracebacks
    ; underline the iterable rather than the whole comprehension (CPython 3.12.6+ gh-123142).
    mov rdi, rbx
    mov rsi, [rbp - CC5_CL]
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_FOR_ITER
    mov rdx, [rbp - CC5_EXIT]
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit_jump
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    jmp .have_item
.async_head:
    ; `async for` leaves the loop by raising StopAsyncIteration, so the exit
    ; edge is an exception edge and the head has to sit in a protected region.
    inc dword [r12 + CompUnit.nblocks]
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_check_blocks
    test eax, eax
    jz .fail
    mov rdi, r12
    mov rsi, [rbp - CC5_EXIT]
    xor edx, edx
    call cg_push_handler
    mov rdi, r12
    mov esi, OP_GET_ANEXT
    xor edx, edx
    mov rcx, [rbp - CC5_LINE]
    call cg_emit
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CC5_LINE]
    call cg_emit
    mov rdi, r12
    mov rsi, [rbp - CC5_LINE]
    mov edx, 3
    call cg_send_loop
    test eax, eax
    jz .fail
    mov rdi, r12
    call cg_pop_handler
.have_item:

    mov rdi, rbx
    mov rsi, [rbp - CC5_CL]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_store
    test eax, eax
    jz .fail

    ; Conditions: any that fails goes straight back round the loop.
    mov qword [rbp - CC5_J], 0
.cond_loop:
    mov rdi, rbx
    mov rsi, [rbp - CC5_CL]
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    cmp [rbp - CC5_J], rcx
    jae .nest
    mov rsi, rax
    mov rdx, [rbp - CC5_J]
    mov rdi, rbx
    call ast_child
    mov edx, eax
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rbp - CC5_CONT]
    xor r8d, r8d                        ; jump to loop tail if false
    call cg_jump_if
    test eax, eax
    jz .fail
    inc qword [rbp - CC5_J]
    jmp .cond_loop

.nest:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CC5_I]
    inc rcx
    mov r8, [rbp - CC5_STACK]
    mov r9, [rbp - CC5_DEPTH]
    inc r9                              ; this clause has 1 live iterator on stack
    call cg_comp_clause
    test eax, eax
    jz .fail

    mov rdi, r12
    mov rsi, [rbp - CC5_CONT]
    call cg_label_bind
    ; Keep the element span set by cg_comp_element for JUMP_BACKWARD.
    mov rdi, r12
    mov esi, OP_JUMP_BACKWARD
    mov rdx, [rbp - CC5_TOP]
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit_jump_back
    mov rdi, r12
    mov rsi, [rbp - CC5_EXIT]
    call cg_label_bind
    cmp qword [rbp - CC5_ASYNC], 0
    jne .async_end
    ; Sync END_FOR takes the clause's iterable span (matches CPython 3.12.6+).
    mov rdi, rbx
    mov rsi, [rbp - CC5_CL]
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov esi, OP_END_FOR
    jmp .sync_end
.async_end:
    dec dword [r12 + CompUnit.nblocks]
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov esi, OP_END_ASYNC_FOR
.sync_end:
    mov rdi, r12
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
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
END_FUNC cg_comp_clause

;; ============================================================================
;; cg_comp_element(Comp *c, CompUnit *u, uint32_t node, uint64_t depth)
;;   -> 1 ok, 0 error
;; The element, accumulated into the container `depth` iterators below.
;; ============================================================================
CE4_DEPTH equ 32
CE4_LINE  equ 40
CE4_KIND  equ 48
CE4_FRAME equ 56          ; + 3 pushes = 80
DEF_FUNC_LOCAL cg_comp_element, CE4_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CE4_DEPTH], rcx

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CE4_LINE], rcx
    movzx ecx, byte [rax + AstNode.kind]
    mov [rbp - CE4_KIND], rcx

    ; A dict comprehension pushes key then value; everything else one element.
    cmp qword [rbp - CE4_KIND], AST_DICTCOMP
    jne .single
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
    ; Span for MAP_ADD and JUMP_BACKWARD: key start -> value end.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_span_at
    test rax, rax
    jz .dc_emit
    mov ecx, [rax + AstSpan.end_lineno]
    mov edx, [rax + AstSpan.end_col]
    test ecx, ecx
    jl .dc_emit
    test edx, edx
    jl .dc_emit
    mov [r12 + CompUnit.curend], ecx
    mov [r12 + CompUnit.curendcol], edx
.dc_emit:
    mov rdi, r12
    mov esi, OP_MAP_ADD
    mov rdx, [rbp - CE4_DEPTH]
    inc rdx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    jmp .ok

.single:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    pop rdx
    pop rdx
    test eax, eax
    jz .fail
    ; Attribute YIELD_VALUE / LIST_APPEND / SET_ADD (and JUMP_BACKWARD) to elt.
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc

    cmp qword [rbp - CE4_KIND], AST_GENEXP
    jne .accumulate
    ; A generator yields the element and resumes where it left off.
    test dword [r12 + CompUnit.flags], CO_ASYNC_GENERATOR
    jz .plain_yield
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, INTRINSIC_ASYNC_GEN_WRAP
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
.plain_yield:
    mov rdi, r12
    mov esi, OP_YIELD_VALUE
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov rdi, r12
    mov esi, OP_RESUME
    mov edx, 1
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    jmp .ok

.accumulate:
    mov esi, OP_LIST_APPEND
    cmp qword [rbp - CE4_KIND], AST_SETCOMP
    jne .have_add
    mov esi, OP_SET_ADD
.have_add:
    mov rdi, r12
    mov rdx, [rbp - CE4_DEPTH]
    inc rdx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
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
END_FUNC cg_comp_element

;; ============================================================================
;; cg_yield_ok(rdi = Comp*, rsi = CompUnit*, edx = a yield's node) -> eax = 1,
;;   or 0 with a SyntaxError recorded when no function is being compiled
;; ============================================================================
YO_COMP  equ 8
YO_NODE  equ 16
YO_FRAME equ 16           ; + 0 pushes = 16
DEF_FUNC_LOCAL cg_yield_ok, YO_FRAME
    mov [rbp - YO_COMP], rdi
    mov [rbp - YO_NODE], rdx
    mov esi, [rsi + CompUnit.scope]
    call sym_at
    mov ecx, [rax + Scope.kind]
    mov edx, [rax + Scope.flags]
    mov rdi, [rbp - YO_COMP]
    mov rsi, [rbp - YO_NODE]
    cmp ecx, SCOPE_FUNCTION
    je .function
    cmp ecx, SCOPE_LAMBDA
    je .fine
    call ast_at
    cmp byte [rax + AstNode.kind], AST_YIELDFROM
    CSTRING rdx, "'yield' outside function"
    jne .refuse
    CSTRING rdx, "'yield from' outside function"
    jmp .refuse
.function:
    test edx, SCF_ASYNC_DEF
    jz .fine
    call ast_at
    cmp byte [rax + AstNode.kind], AST_YIELDFROM
    jne .fine
    CSTRING rdx, "'yield from' inside async function"
.refuse:
    mov rdi, [rbp - YO_COMP]
    mov rsi, [rbp - YO_NODE]
    call comp_error_node
    xor eax, eax
    leave
    ret
.fine:
    mov eax, 1
    leave
    ret
END_FUNC cg_yield_ok

;; ============================================================================
;; cg_e_yield(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;;
;;     <value or None>; YIELD_VALUE; RESUME 1
;;
;; The value the generator is resumed with is left on the stack, which is what
;; makes `x = yield v` receive from send().  A statement-level yield discards
;; it through the POP_TOP an expression statement already emits.
;; ============================================================================
CY_NODE  equ 24
CY_LINE  equ 32
CY_FRAME equ 40           ; + 3 pushes = 64
DEF_FUNC cg_e_yield, CY_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call cg_yield_ok
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CY_LINE], rcx
    mov ecx, [rax + AstNode.a]
    test ecx, ecx
    jz .bare
    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    jmp .emit
.bare:
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CY_LINE]
    call cg_emit
.emit:
    ; An async generator yields through an __anext__ awaitable rather than
    ; straight to the caller, so the value is boxed first; the interpreter's
    ; asend/athrow machinery unwraps it on the other side.
    test dword [r12 + CompUnit.flags], CO_ASYNC_GENERATOR
    jz .plain_yield
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, INTRINSIC_ASYNC_GEN_WRAP
    mov rcx, [rbp - CY_LINE]
    call cg_emit
.plain_yield:
    mov rdi, r12
    mov esi, OP_YIELD_VALUE
    xor edx, edx
    mov rcx, [rbp - CY_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_RESUME
    mov edx, 1
    mov rcx, [rbp - CY_LINE]
    call cg_emit
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_yield

;; ============================================================================
;; cg_e_yieldfrom(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;;
;;     <iterable>; GET_YIELD_FROM_ITER; LOAD_CONST None
;;   top: SEND end
;;     YIELD_VALUE; RESUME 2
;;     JUMP_BACKWARD_NO_INTERRUPT top
;;   end: END_SEND
;;
;; SEND drives the sub-iterator and jumps out when it is exhausted, leaving its
;; return value; the loop in between is what forwards send() and throw()
;; through to it.
;; ============================================================================
DEF_FUNC cg_e_yieldfrom, CY_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call cg_yield_ok
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CY_LINE], rcx
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, r12
    mov esi, OP_GET_YIELD_FROM_ITER
    xor edx, edx
    mov rcx, [rbp - CY_LINE]
    call cg_emit
    LOAD_NONE rsi
    INCREF rsi
    mov rdi, r12
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CY_LINE]
    call cg_emit

    mov rdi, r12
    call cg_label_new
    mov r13, rax                        ; top
    mov rdi, r12
    call cg_label_new
    mov [rbp - CY_NODE], rax            ; end

    mov rdi, r12
    mov rsi, r13
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_SEND
    mov rdx, [rbp - CY_NODE]
    mov rcx, [rbp - CY_LINE]
    call cg_emit_jump
    mov rdi, r12
    mov esi, OP_YIELD_VALUE
    xor edx, edx
    mov rcx, [rbp - CY_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_RESUME
    mov edx, 2
    mov rcx, [rbp - CY_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_JUMP_BACKWARD_NO_INTERRUPT
    mov rdx, r13
    mov rcx, [rbp - CY_LINE]
    call cg_emit_jump_back
    mov rdi, r12
    mov rsi, [rbp - CY_NODE]
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_END_SEND
    xor edx, edx
    mov rcx, [rbp - CY_LINE]
    call cg_emit
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_yieldfrom

;; ============================================================================
;; cg_e_joinedstr(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;; Each piece in order, then one BUILD_STRING over all of them.
;; ============================================================================
CJ2_LINE  equ 32
CJ2_I     equ 40
CJ2_N     equ 48
CJ2_FRAME equ 56          ; + 3 pushes = 80
DEF_FUNC cg_e_joinedstr, CJ2_FRAME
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
    mov [rbp - CJ2_LINE], rcx
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CJ2_N], rcx
    mov qword [rbp - CJ2_I], 0
.loop:
    mov rax, [rbp - CJ2_I]
    cmp rax, [rbp - CJ2_N]
    jae .join
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CJ2_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    inc qword [rbp - CJ2_I]
    jmp .loop
.join:
    ; A single-piece JoinedStr whose sole child is a str Constant or
    ; FormattedValue already leaves a str on top of stack; omit BUILD_STRING 1.
    cmp qword [rbp - CJ2_N], 1
    jne .emit_build_str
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
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_FORMATTEDVALUE
    je .skip_build_str
    cmp ecx, AST_CONST
    jne .emit_build_str
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    test rax, rax
    jz .emit_build_str
    V_TEST_PTR rax, rcx
    ja .emit_build_str
    extern str_type
    IS_OBJ_TYPE rax, str_type
    je .skip_build_str
.emit_build_str:
    mov rdi, r12
    mov esi, OP_BUILD_STRING
    mov rdx, [rbp - CJ2_N]
    mov rcx, [rbp - CJ2_LINE]
    call cg_emit
.skip_build_str:
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_joinedstr

;; ============================================================================
;; cg_e_formattedvalue(Comp *c, CompUnit *u, uint32_t node) -> 1 ok, 0 error
;;
;;     <value>; [<spec>]; FORMAT_VALUE conv | (spec ? 4 : 0)
;;
;; The conversion is in the low two bits (0 none, 1 !s, 2 !r, 3 !a) and bit 2
;; says a format spec was pushed as well.
;; ============================================================================
DEF_FUNC cg_e_formattedvalue, CJ2_FRAME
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
    mov [rbp - CJ2_LINE], rcx
    movzx ecx, byte [rax + AstNode.subkind]
    mov [rbp - CJ2_N], rcx              ; the conversion
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jz .no_spec
    mov edx, ecx
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    or qword [rbp - CJ2_N], 4
.no_spec:
    mov rdi, r12
    mov esi, OP_FORMAT_VALUE
    mov rdx, [rbp - CJ2_N]
    mov rcx, [rbp - CJ2_LINE]
    call cg_emit
    mov eax, 1
.fail:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_formattedvalue

section .rodata
cm_listcomp: db "<listcomp>", 0
cm_setcomp:  db "<setcomp>", 0
cm_dictcomp: db "<dictcomp>", 0
cm_genexpr:  db "<genexpr>", 0
cm_dot_zero: db ".0", 0
cm_super:    db "super", 0
cm_class:    db "__class__", 0

section .text

;; ============================================================================
;; cm_is_dot_zero(rdi = PyStrObject *s) -> eax = 1 if s == ".0", else 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL cm_is_dot_zero
    cmp qword [rdi + PyStrObject.ob_size], 2
    jne .no
    cmp byte [rdi + PyStrObject.data], '.'
    jne .no
    cmp byte [rdi + PyStrObject.data + 1], '0'
    jne .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC cm_is_dot_zero

;; ============================================================================
;; cm_buf_has_str(rdi = Buf *b, rsi = PyStrObject *name) -> eax = 1 if present
;; ============================================================================
DEF_FUNC_LOCAL cm_buf_has_str, 24       ; + 3 pushes = 48
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
.loop:
    cmp r13, [rbx + Buf.len]
    jae .no
    mov rax, [rbx + Buf.data]
    mov rdi, [rax + r13*8]
    mov rsi, r12
    call sym_str_eq
    test eax, eax
    jnz .yes
    inc r13
    jmp .loop
.yes:
    mov eax, 1
    jmp .ret
.no:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cm_buf_has_str

;; ============================================================================
;; sym_comp_finalize_inline(rdi = Comp *c, esi = comp_scope, edx = comp_node)
;;   -> nothing
;;
;; Marks sync list/set/dict comprehensions with SCF_INLINED and propagates
;; zero-arg super() / __class__ usage up to an enclosing method inside a class.
;; ============================================================================
SCFI_NODE  equ 24
SCFI_CUR   equ 32
SCFI_FRAME equ 40                       ; + 3 pushes = 64
global sym_comp_finalize_inline
DEF_FUNC sym_comp_finalize_inline, SCFI_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    mov [rbp - SCFI_NODE], rdx

    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    cmp byte [rax + AstNode.kind], AST_GENEXP
    je .done

    mov rdi, rbx
    mov esi, r12d
    call sym_at
    test dword [rax + Scope.flags], SCF_GENERATOR
    jnz .done
    ; Async list/set/dict comprehensions inline into an enclosing async def
    ; (or top-level await module), matching PEP 709.
    test dword [rax + Scope.flags], SCF_COROUTINE
    jz .can_inline
    mov ecx, [rax + Scope.parent]
.chk_async_parent:
    test ecx, ecx
    jz .done
    mov rdi, rbx
    mov esi, ecx
    call sym_at
    test dword [rax + Scope.flags], SCF_INLINED
    jz .chk_async_owner
    mov ecx, [rax + Scope.parent]
    jmp .chk_async_parent
.chk_async_owner:
    test dword [rax + Scope.flags], SCF_ASYNC_DEF | SCF_COROUTINE
    jnz .can_inline
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    jne .done
    cmp dword [rbx + Comp.allow_top_level_await], 0
    je .done
.can_inline:
    mov rdi, rbx
    mov esi, r12d
    call sym_at
    or dword [rax + Scope.flags], SCF_INLINED

    ; Check whether this inlined comprehension mentions `super` or `__class__`.
    mov rdi, rbx
    lea rsi, [rel cm_super]
    call comp_intern_cstr
    test rax, rax
    jz .done
    mov rdx, rax
    mov rdi, rbx
    mov esi, r12d
    call sym_get
    test eax, eax
    jnz .prop_class

    mov rdi, rbx
    lea rsi, [rel cm_class]
    call comp_intern_cstr
    test rax, rax
    jz .done
    mov rdx, rax
    mov rdi, rbx
    mov esi, r12d
    call sym_get
    test eax, eax
    jz .done

.prop_class:
    ; Climb through any enclosing SCF_INLINED scopes to the owning unit scope.
    mov r13d, r12d
.climb:
    mov rdi, rbx
    mov esi, r13d
    call sym_at
    mov ecx, [rax + Scope.parent]
    test ecx, ecx
    jz .done
    mov r13d, ecx
    mov rdi, rbx
    mov esi, r13d
    call sym_at
    test dword [rax + Scope.flags], SCF_INLINED
    jnz .climb

    ; If the enclosing unit is a function/lambda directly inside a class body,
    ; record __class__ on both the class body and the method (and this comp).
    mov ecx, [rax + Scope.kind]
    cmp ecx, SCOPE_FUNCTION
    je .chk_cls
    cmp ecx, SCOPE_LAMBDA
    jne .done
.chk_cls:
    mov ecx, [rax + Scope.parent]
    test ecx, ecx
    jz .done
    mov [rbp - SCFI_CUR], rcx
    mov rdi, rbx
    mov esi, ecx
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    jne .done

    mov rdi, rbx
    lea rsi, [rel cm_class]
    call comp_intern_cstr
    test rax, rax
    jz .done
    mov rdx, rax
    push rdx
    push rdx                            ; 16-byte aligned
    ; Class body binds __class__
    mov rdi, rbx
    mov rsi, [rbp - SCFI_CUR]
    mov ecx, DEF_LOCAL
    call sym_add
    ; Enclosing method uses __class__
    mov rdx, [rsp]
    mov rdi, rbx
    mov esi, r13d
    mov ecx, DEF_USE
    call sym_add
    ; Comprehension itself uses __class__
    pop rdx
    pop rdx
    mov rdi, rbx
    mov esi, r12d
    mov ecx, DEF_USE
    call sym_add
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_comp_finalize_inline

;; ============================================================================
;; sym_collect_inlined_vars(rdi = Comp *c, esi = uint32_t unit_scope) -> nothing
;;
;; Appends fast-local slots to `unit_scope.varnames` for every SYM_LOCAL or
;; SYM_CELL variable (excluding `.0`) of every recursively nested SCF_INLINED
;; comprehension inside `unit_scope`, unless the name already has a slot in
;; `unit_scope.varnames`, `cellvars`, or `freevars`.
;; ============================================================================
SCIV_UNIT  equ 24
SCIV_CI    equ 32
SCIV_CN    equ 40
SCIV_CH    equ 48
SCIV_NI    equ 56
SCIV_NN    equ 64
SCIV_NAME  equ 72
SCIV_FRAME equ 88                       ; + 3 pushes = 112
global sym_collect_inlined_vars
DEF_FUNC sym_collect_inlined_vars, SCIV_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - SCIV_UNIT], rsi
    mov r12, rsi
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    test dword [rax + Scope.flags], SCF_INLINED
    jnz .done                           ; never run standalone on an inlined comp
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r12
    call .walk
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Recursive worker: .walk(rdi = Comp*, rsi = unit_scope, rdx = cur_scope)
.walk:
    push rbp
    mov rbp, rsp
    sub rsp, SCIV_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - SCIV_UNIT], rsi
    mov r12, rdx

    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov ecx, [rax + Scope.children + Buf.len]
    mov [rbp - SCIV_CN], rcx
    mov qword [rbp - SCIV_CI], 0
.w_cloop:
    mov rax, [rbp - SCIV_CI]
    cmp rax, [rbp - SCIV_CN]
    jae .w_done
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov rdx, [rax + Scope.children + Buf.data]
    mov rcx, [rbp - SCIV_CI]
    mov eax, [rdx + rcx*4]
    mov [rbp - SCIV_CH], rax
    mov rdi, rbx
    mov rsi, rax
    call sym_at
    test dword [rax + Scope.flags], SCF_INLINED
    jz .w_cnext

    ; Scan this inlined child's symbols.
    mov r13, [rax + Scope.symbols]
    mov rax, [r13 + PyDictObject.dk_nentries]
    mov [rbp - SCIV_NN], rax
    mov qword [rbp - SCIV_NI], 0
.w_nloop:
    mov rax, [rbp - SCIV_NI]
    cmp rax, [rbp - SCIV_NN]
    jae .w_recurse
    mov rdi, r13
    mov rsi, rax
    call sym_dict_key_at
    test rax, rax
    jz .w_nnext
    mov [rbp - SCIV_NAME], rax
    mov rdi, rax
    call cm_is_dot_zero
    test eax, eax
    jnz .w_nnext

    mov rdi, rbx
    mov rsi, [rbp - SCIV_CH]
    mov rdx, [rbp - SCIV_NAME]
    call sym_scope_of
    cmp eax, SYM_LOCAL
    je .w_need_slot
    cmp eax, SYM_CELL
    jne .w_nnext

.w_need_slot:
    ; Reuse existing slot if already in unit's varnames, cellvars, or freevars.
    mov rdi, rbx
    mov rsi, [rbp - SCIV_UNIT]
    call sym_at
    push rax
    push rax                            ; 16-byte aligned
    lea rdi, [rax + Scope.cellvars]
    mov rsi, [rbp - SCIV_NAME]
    call cm_buf_has_str
    test eax, eax
    jnz .w_pop_next
    mov rax, [rsp]
    lea rdi, [rax + Scope.freevars]
    mov rsi, [rbp - SCIV_NAME]
    call cm_buf_has_str
    test eax, eax
    jnz .w_pop_next
    mov rax, [rsp]
    lea rdi, [rax + Scope.varnames]
    mov rsi, [rbp - SCIV_NAME]
    call sym_add_unique
.w_pop_next:
    pop rax
    pop rax

.w_nnext:
    inc qword [rbp - SCIV_NI]
    jmp .w_nloop

.w_recurse:
    mov rdi, rbx
    mov rsi, [rbp - SCIV_UNIT]
    mov rdx, [rbp - SCIV_CH]
    call .walk

.w_cnext:
    inc qword [rbp - SCIV_CI]
    jmp .w_cloop

.w_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_collect_inlined_vars

;; ============================================================================
;; cg_resolve_name_scope(rdi = Comp *c, rsi = CompUnit *u, rdx = PyStrObject *name)
;;   -> eax = action (0=by_name, 1=global, 2=fast, 3=deref), edx = resolved scope
;;
;; Walks from Comp.cur_scope up through enclosing SCF_INLINED scopes whenever
;; `name` is SYM_FREE inside an inlined comprehension, stopping at the scope
;; that actually owns the binding (or CompUnit.scope).
;; ============================================================================
CRN_UNIT   equ 24
CRN_NAME   equ 32
CRN_USCP   equ 40
CRN_FRAME  equ 40                       ; + 3 pushes = 64
global cg_resolve_name_scope
DEF_FUNC cg_resolve_name_scope, CRN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - CRN_UNIT], rsi
    mov [rbp - CRN_NAME], rdx
    mov r12d, [rsi + CompUnit.scope]    ; unit_s
    mov [rbp - CRN_USCP], r12
    mov r13d, [rbx + Comp.cur_scope]    ; s = cur_scope
    ; Only an inlined comprehension runs with cur_scope != unit_scope.
    cmp r13d, r12d
    je .climb
    mov rdi, rbx
    mov esi, r13d
    call sym_at
    test dword [rax + Scope.flags], SCF_INLINED
    jnz .climb
    mov r13d, r12d

.climb:
    mov rdi, rbx
    mov esi, r13d
    mov rdx, [rbp - CRN_NAME]
    call sym_scope_of
    cmp r13d, r12d
    je .settled
    cmp eax, SYM_FREE
    jne .settled
    mov rdi, rbx
    mov esi, r13d
    call sym_at
    mov r13d, [rax + Scope.parent]
    ; If we just climbed out of an inlined comp into its enclosing SCOPE_CLASS,
    ; check DEF_FREE_CLASS: the comp captures the enclosing function's cell
    ; carried by the class, NOT the class attribute / global of the same name.
    cmp r13d, r12d
    jne .climb
    mov rdi, rbx
    mov esi, r12d
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    jne .climb
    mov rdi, rbx
    mov esi, r12d
    mov rdx, [rbp - CRN_NAME]
    call sym_flags_of
    test eax, DEF_FREE_CLASS
    jnz .ret_deref
    jmp .climb

.settled:
    cmp eax, SYM_CELL
    je .ret_deref
    cmp eax, SYM_FREE
    je .ret_deref
    cmp eax, SYM_GLOBAL_EXPLICIT
    je .ret_global
    cmp eax, SYM_LOCAL
    je .check_local

    ; SYM_GLOBAL_IMPLICIT or absent.
    cmp r13d, r12d
    je .imp_normal
    ; Inside an inlined comprehension: module-level comps use LOAD_NAME (so
    ; exec(src, g, l) sees locals), while class/function comps use LOAD_GLOBAL.
    mov rdi, rbx
    mov esi, r12d
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    jne .ret_global
    mov rdi, rbx
    mov esi, r12d
    mov rdx, [rbp - CRN_NAME]
    call sym_scope_of
    cmp eax, SYM_GLOBAL_EXPLICIT
    je .ret_global
    jmp .ret_byname

.imp_normal:
    mov rdi, rbx
    mov esi, r13d
    call sym_is_function_like
    test eax, eax
    jnz .ret_global
    jmp .ret_byname

.check_local:
    mov rdi, rbx
    mov esi, r13d
    call sym_is_function_like
    test eax, eax
    jnz .ret_fast
.ret_byname:
    xor eax, eax
    jmp .done
.ret_global:
    mov eax, 1
    jmp .done
.ret_fast:
    mov eax, 2
    jmp .done
.ret_deref:
    mov eax, 3
.done:
    mov edx, r13d
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_resolve_name_scope

;; ============================================================================
;; cg_e_comp_inlined(rdi = Comp *c, rsi = CompUnit *u, rdx = uint32_t node)
;;   -> rax = 1 ok, 0 error
;;
;; PEP 709 inlined sync list/set/dict comprehension:
;;     <outermost iterable>; GET_ITER
;;     [LOAD_FAST_AND_CLEAR slot_j; (MAKE_CELL slot_j if cell)] * K
;;     [SWAP K+1]
;;     --- push exc handler -> exc_lbl ---
;;     BUILD_{LIST,SET,MAP} 0; SWAP 2
;;     <clauses with on_stack=1, Comp.cur_scope = comp_scope>
;;     --- pop exc handler ---
;;     [SWAP K+1; STORE_FAST slot_{K-1}..slot_0; JUMP_FORWARD done_lbl
;;      exc_lbl: SWAP 2; POP_TOP; SWAP K+1; STORE_FAST slot_{K-1}..slot_0; RERAISE 0
;;      done_lbl:]
;; ============================================================================
CI_LINE    equ 32
CI_SCOPE   equ 40
CI_KIND    equ 48
CI_OLDSCP  equ 56
CI_EXC     equ 64
CI_DONE    equ 72
CI_N       equ 80
CI_I       equ 88
CI_NAME    equ 96
CI_DICT    equ 104
CI_SLOTS   equ 112 + Buf_size           ; Buf of u32: (is_cell << 31) | slot
CI_FRAME   equ ((CI_SLOTS + 15) / 16) * 16 + 8  ; + 3 pushes = 16-aligned
DEF_FUNC_LOCAL cg_e_comp_inlined, CI_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    mov eax, [rbx + Comp.cur_scope]
    mov [rbp - CI_OLDSCP], rax

    lea rdi, [rbp - CI_SLOTS]
    mov esi, 4
    call buf_init

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CI_LINE], rcx
    movzx ecx, word [rax + AstNode.flags]
    mov [rbp - CI_SCOPE], rcx
    movzx ecx, byte [rax + AstNode.kind]
    mov [rbp - CI_KIND], rcx

    ; 1. Collect all SYM_LOCAL / SYM_CELL names of comp_scope (excluding `.0`)
    ;    mapped to their slot index in CompUnit.scope.
    mov rdi, rbx
    mov rsi, [rbp - CI_SCOPE]
    call sym_at
    mov rax, [rax + Scope.symbols]
    mov [rbp - CI_DICT], rax
    mov rax, [rax + PyDictObject.dk_nentries]
    mov [rbp - CI_N], rax
    mov qword [rbp - CI_I], 0
.collect:
    mov rax, [rbp - CI_I]
    cmp rax, [rbp - CI_N]
    jae .collect_done
    mov rdi, [rbp - CI_DICT]
    mov rsi, rax
    call sym_dict_key_at
    test rax, rax
    jz .collect_next
    mov [rbp - CI_NAME], rax
    mov rdi, rax
    call cm_is_dot_zero
    test eax, eax
    jnz .collect_next

    mov rdi, rbx
    mov rsi, [rbp - CI_SCOPE]
    mov rdx, [rbp - CI_NAME]
    call sym_scope_of
    cmp eax, SYM_LOCAL
    je .c_local
    cmp eax, SYM_CELL
    jne .collect_next
    mov ecx, 0x80000000                 ; is_cell bit
    jmp .c_lookup
.c_local:
    xor ecx, ecx
.c_lookup:
    push rcx
    push rcx                            ; 16-byte aligned
    mov rdi, rbx
    mov esi, [r12 + CompUnit.scope]
    mov rdx, [rbp - CI_NAME]
    call sym_lp_index
    pop rcx
    pop rcx
    cmp eax, -1
    je .fail
    or eax, ecx
    lea rdi, [rbp - CI_SLOTS]
    mov esi, eax
    call buf_push_u32
.collect_next:
    inc qword [rbp - CI_I]
    jmp .collect
.collect_done:

    ; 2. Evaluate outermost iterable in the caller's scope (Comp.cur_scope is
    ;    still the caller's scope!) and GET_ITER.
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
    mov edx, [rax + AstNode.b]
    movzx ecx, byte [rax + AstNode.subkind] ; is_async
    push rcx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    pop rdx
    pop rcx
    test eax, eax
    jz .fail
    push rcx
    push rcx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    pop rcx
    pop rcx
    mov esi, OP_GET_ITER
    test ecx, ecx
    jz .ci_emit_iter
    mov esi, OP_GET_AITER
.ci_emit_iter:
    mov rdi, r12
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc

    ; 3. Save & clear each comprehension variable (K = slots.len).
    mov rax, [rbp - CI_SLOTS + Buf.len]
    mov [rbp - CI_N], rax
    test rax, rax
    jz .no_save

    mov qword [rbp - CI_I], 0
.save_loop:
    mov rax, [rbp - CI_I]
    cmp rax, [rbp - CI_N]
    jae .save_swap
    mov rdx, [rbp - CI_SLOTS + Buf.data]
    mov eax, [rdx + rax*4]
    push rax
    push rax                            ; 16-byte aligned
    and eax, 0x7fffffff
    mov edx, eax
    mov rdi, r12
    mov esi, OP_LOAD_FAST_AND_CLEAR
    mov rcx, [rbp - CI_LINE]
    call cg_emit
    pop rax
    pop rax
    test eax, 0x80000000
    jz .save_next
    and eax, 0x7fffffff
    mov edx, eax
    mov rdi, r12
    mov esi, OP_MAKE_CELL
    mov rcx, [rbp - CI_LINE]
    call cg_emit
.save_next:
    inc qword [rbp - CI_I]
    jmp .save_loop

.save_swap:
    mov rdi, r12
    mov esi, OP_SWAP
    mov rdx, [rbp - CI_N]
    inc rdx                             ; SWAP (K + 1)
    mov rcx, [rbp - CI_LINE]
    call cg_emit

    ; Open exception cleanup handler covering BUILD_* through END_FOR.
    mov rdi, r12
    call cg_label_new
    mov [rbp - CI_EXC], rax
    mov rdi, r12
    call cg_label_new
    mov [rbp - CI_DONE], rax
    mov rdi, r12
    mov rsi, [rbp - CI_EXC]
    xor edx, edx                        ; lasti = 0
    call cg_push_handler

.no_save:
    ; 4. Build accumulator and SWAP 2 so stack is [..., accum, iter].
    mov esi, OP_BUILD_LIST
    cmp qword [rbp - CI_KIND], AST_SETCOMP
    jne .not_set_in
    mov esi, OP_BUILD_SET
    jmp .emit_acc_in
.not_set_in:
    cmp qword [rbp - CI_KIND], AST_DICTCOMP
    jne .emit_acc_in
    mov esi, OP_BUILD_MAP
.emit_acc_in:
    mov rdi, r12
    xor edx, edx
    mov rcx, [rbp - CI_LINE]
    call cg_emit

    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    mov rcx, [rbp - CI_LINE]
    call cg_emit

    ; 5. Emit clauses with Comp.cur_scope = comp_scope and on_stack = 1.
    mov rax, [rbp - CI_SCOPE]
    mov [rbx + Comp.cur_scope], eax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    xor ecx, ecx                        ; clause 0
    mov r8d, 1                          ; on_stack = 1
    xor r9d, r9d                        ; depth = 0
    call cg_comp_clause
    push rax
    push rax                            ; 16-byte aligned
    mov ecx, [rbp - CI_OLDSCP]
    mov [rbx + Comp.cur_scope], ecx
    pop rax
    pop rax
    test eax, eax
    jz .fail_pop_h

    ; 6. Close handler and restore saved variables (if K > 0).
    cmp qword [rbp - CI_N], 0
    je .ok

    mov rdi, r12
    call cg_pop_handler

    ; Normal exit: SWAP (K + 1); STORE_FAST slot_{K-1}..slot_0; JUMP_FORWARD done
    ; Restore location to the comprehension span (END_FOR left curloc on the
    ; clause's iterable span).
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_SWAP
    mov rdx, [rbp - CI_N]
    inc rdx
    mov rcx, [rbp - CI_LINE]
    call cg_emit
    call .emit_restores
    mov rdi, r12
    mov esi, OP_JUMP_FORWARD
    mov rdx, [rbp - CI_DONE]
    mov rcx, [rbp - CI_LINE]
    call cg_emit_jump

    ; Exception exit: SWAP 2; POP_TOP (NO_LINE, matching CPython 3.12);
    ; SWAP (K + 1); restores; RERAISE 0 (comprehension span).
    mov rdi, r12
    mov rsi, [rbp - CI_EXC]
    call cg_label_bind
    mov rdi, r12
    mov esi, OP_SWAP
    mov edx, 2
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
    mov rdi, r12
    mov esi, OP_POP_TOP
    xor edx, edx
    xor ecx, ecx
    call cg_emit
    or byte [rax + Instr.flags], IF_NOLINE
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_SWAP
    mov rdx, [rbp - CI_N]
    inc rdx
    mov rcx, [rbp - CI_LINE]
    call cg_emit
    call .emit_restores
    mov rdi, r12
    mov esi, OP_RERAISE
    xor edx, edx
    mov rcx, [rbp - CI_LINE]
    call cg_emit
    or byte [rax + Instr.flags], IF_NOFALL

    mov rdi, r12
    mov rsi, [rbp - CI_DONE]
    call cg_label_bind
    jmp .ok

; Local helper: emit STORE_FAST for slots[K-1] down to slots[0].
.emit_restores:
    sub rsp, 8
    mov rax, [rbp - CI_N]
    mov [rbp - CI_I], rax
.er_loop:
    mov rax, [rbp - CI_I]
    test rax, rax
    jz .er_done
    dec rax
    mov [rbp - CI_I], rax
    mov rdx, [rbp - CI_SLOTS + Buf.data]
    mov edx, [rdx + rax*4]
    and edx, 0x7fffffff
    mov rdi, r12
    mov esi, OP_STORE_FAST
    mov rcx, [rbp - CI_LINE]
    call cg_emit
    or byte [rax + Instr.flags], IF_MAYBE_NULL
    jmp .er_loop
.er_done:
    add rsp, 8
    ret

.ok:
    lea rdi, [rbp - CI_SLOTS]
    call buf_free
    mov eax, 1
    jmp .ret

.fail_pop_h:
    cmp qword [rbp - CI_N], 0
    je .fail
    mov rdi, r12
    call cg_pop_handler
.fail:
    mov ecx, [rbp - CI_OLDSCP]
    mov [rbx + Comp.cur_scope], ecx
    lea rdi, [rbp - CI_SLOTS]
    call buf_free
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_comp_inlined


section .text

