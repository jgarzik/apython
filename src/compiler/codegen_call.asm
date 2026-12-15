; codegen_call.asm - Call and super() expression emitters
;
; Split from codegen.asm to stay under the 100 KiB hand-written file cap.
; Handles plain and unpacked calls, super() attribute optimization, keyword
; tuple construction, and class base-list argument emission.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_at
extern ast_span_at
extern ast_child
extern ast_obj_at
extern cg_const
extern cg_emit
extern cg_error
extern cg_expr
extern cg_has_star
extern cg_name
extern cg_nameop
extern cg_set_attr_loc
extern cg_set_loc
extern cg_set_method_call_loc
extern cg_warn_bad_call
extern comp_intern_cstr
extern comp_keep
extern sym_at
extern sym_str_eq
extern sym_scope_of
extern tuple_new

section .text

;; ============================================================================
;; cg_e_call(rdi = Comp*, rsi = CompUnit*, edx = node) -> eax = 1 ok, 0 error
;;
;; Two shapes, chosen by whether the call has any `*a` or `**k`.
;;
;; Plain: PUSH_NULL, the callable, the arguments, an optional KW_NAMES naming
;; the trailing keyword ones, then CALL n.  The NULL slot is where a bound
;; method's self goes; when the callable is an attribute, LOAD_ATTR's bit 0
;; fills it instead and no PUSH_NULL is emitted -- that is the whole point of
;; the method-call form, and it is why `o.m(1)` is three instructions.
;;
;; Unpacked: the positional arguments are gathered into a list, extended by
;; each `*a`, converted to a tuple, and the keywords into a dict merged by each
;; `**k`; then CALL_FUNCTION_EX.  A fixed-count CALL cannot absorb an iterable
;; whose length is unknown until run time.
;; ============================================================================
CC2_I     equ 32
CC2_N     equ 40
CC2_LINE  equ 48
CC2_NPOS  equ 56
CC2_NKW   equ 64
CC2_CHILD equ 72
CC2_EX    equ 88
CC2_FRAME equ 104         ; + 3 pushes = 128
DEF_FUNC cg_e_call, CC2_FRAME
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
    mov [rbp - CC2_N], rcx
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CC2_LINE], rcx
    ; Emit SyntaxWarning when calling a non-callable literal (missed comma).
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    mov edx, ecx
    call cg_warn_bad_call

    ; Whether the call is unpacked has to be settled before the callable is
    ; emitted.  CALL_FUNCTION_EX reads [NULL, callable, args], and the
    ; method-call form fills that NULL slot with the instance instead -- so an
    ; unpacked call cannot use it.  Deciding this down at .args, after
    ; LOAD_ATTR had already gone out with bit 0 set, left `o.m(*a)` calling
    ; the object rather than the method.
    mov rdi, rbx
    mov rsi, r13
    mov edx, AST_STARRED
    call cg_has_star
    mov [rbp - CC2_EX], rax
    test eax, eax
    jnz .ex_known
    mov rdi, rbx
    mov rsi, r13
    mov edx, AST_DOUBLESTARRED
    call cg_has_star
    mov [rbp - CC2_EX], rax
    test eax, eax
    jnz .ex_known
    ; Large calls build args/kwargs incrementally via CALL_FUNCTION_EX so
    ; co_stacksize stays O(1).
    cmp qword [rbp - CC2_N], 32
    jbe .ex_known
    mov qword [rbp - CC2_EX], 1
.ex_known:

    ; --- the callable, with the method-call shortcut where it applies ---
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    mov [rbp - CC2_CHILD], rdx
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_ATTRIBUTE
    je .method_call
    cmp eax, AST_NAME
    je .name_call

.plain_callee:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CC2_CHILD]
    call cg_set_loc
    mov rdi, r12
    mov esi, OP_PUSH_NULL
    xor edx, edx
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CC2_CHILD]
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    jmp .args

.name_call:
    ; Fuse PUSH_NULL into LOAD_GLOBAL's bit 0 when calling a global name, and
    ; keep the callee name's source span on the load/PUSH_NULL instructions.
    ; `__debug__` is a compile-time constant bool, so route it through cg_expr.
    mov rdi, rbx
    mov rsi, [rbp - CC2_CHILD]
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    cmp qword [rax + PyStrObject.ob_size], 9
    jne .name_call_go
    push rax
    push rax
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__debug__"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    pop rax
    pop rdx
    jz .plain_callee
.name_call_go:
    push rax
    push rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CC2_CHILD]
    call cg_set_loc
    pop rdx                             ; name PyStrObject*
    pop rcx
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_LOAD
    mov r8d, 1                          ; want_null
    call cg_nameop
    test eax, eax
    jz .fail
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc
    jmp .args

.method_call:
    ; An unpacked call needs the NULL slot the method form would consume, and
    ; nothing else emits one here: LOAD_GLOBAL for `super` goes out without
    ; bit 0 set, so the PUSH_NULL has to be ours.
    cmp qword [rbp - CC2_EX], 0
    je .method_have_null
    mov rdi, r12
    mov esi, OP_PUSH_NULL
    xor edx, edx
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
.method_have_null:

    ; super().m(...) is not an ordinary attribute load: LOAD_SUPER_ATTR takes
    ; the place of both the call to super and the attribute lookup.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CC2_CHILD]
    mov ecx, 1                          ; the method form
    cmp qword [rbp - CC2_EX], 0
    je .method_super_form
    xor ecx, ecx
.method_super_form:
    call cg_super_attr
    cmp rax, -1
    je .fail
    test rax, rax
    jnz .args

    ; LOAD_ATTR with bit 0 set pushes the function and the instance, filling
    ; the slot PUSH_NULL would otherwise occupy.
    mov rdi, rbx
    mov rsi, [rbp - CC2_CHILD]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    ; The load belongs to the ATTRIBUTE name, not to the call around it.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CC2_CHILD]
    call cg_set_attr_loc
    mov rdi, rbx
    mov rsi, [rbp - CC2_CHILD]
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_name
    lea rdx, [rax + rax]                ; index << 1
    cmp qword [rbp - CC2_EX], 0
    jne .attr_oparg_ready
    inc rdx                             ; bit 0: the method form
.attr_oparg_ready:
    mov rdi, r12
    mov esi, OP_LOAD_ATTR
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call cg_set_loc

.args:
    cmp qword [rbp - CC2_EX], 0
    jne .unpacked

    ; --- the plain shape ---
    ; Positional arguments must all precede the keyword ones; CALL's oparg is a
    ; single count and KW_NAMES names only a suffix of it.
    mov qword [rbp - CC2_NPOS], 0
    mov qword [rbp - CC2_NKW], 0
    mov qword [rbp - CC2_I], 0
.plain_loop:
    mov rax, [rbp - CC2_I]
    cmp rax, [rbp - CC2_N]
    jae .plain_kwnames
    call .child_at
    mov [rbp - CC2_CHILD], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_KEYWORD
    je .plain_kw

    cmp qword [rbp - CC2_NKW], 0
    jne .pos_after_kw
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CC2_CHILD]
    call cg_expr
    test eax, eax
    jz .fail
    inc qword [rbp - CC2_NPOS]
    inc qword [rbp - CC2_I]
    jmp .plain_loop

.plain_kw:
    mov rdi, rbx
    mov rsi, [rbp - CC2_CHILD]
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    inc qword [rbp - CC2_NKW]
    inc qword [rbp - CC2_I]
    jmp .plain_loop

.plain_kwnames:
    cmp qword [rbp - CC2_NKW], 0
    je .plain_call
    ; KW_NAMES takes a constant tuple naming the trailing arguments.
    mov rdi, rbx
    mov rsi, r13
    call cg_kwnames_tuple
    test eax, eax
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
    mov esi, OP_KW_NAMES
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
.plain_call:
    ; Method calls span from the attribute name to the closing ')'.
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov edx, [rax + AstNode.a]
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    pop rdx
    pop rdx
    cmp eax, AST_ATTRIBUTE
    jne .plain_call_loc_ok
    mov rdi, rbx
    mov rsi, r12
    mov rcx, r13
    call cg_set_method_call_loc
.plain_call_loc_ok:
    mov rdi, r12
    mov esi, OP_CALL
    mov rdx, [rbp - CC2_NPOS]
    add rdx, [rbp - CC2_NKW]
    mov ecx, [r12 + CompUnit.curline]
    call cg_emit
    mov eax, 1
    jmp .ret

.unpacked:
    ; CPython compiles a call whose positional arguments are exactly one `*x`
    ; to a BARE CALL_FUNCTION_EX: the expression IS the argument sequence, with
    ; no list built around it.  That is not cosmetic -- the refusal then comes
    ; from the call, which knows the callee, so `f(*5)` reads
    ; "__main__.f() argument after * must be an iterable, not int" instead of
    ; the anonymous sentence LIST_EXTEND words for `f(*a, *b)` and `[*5]`.
    mov qword [rbp - CC2_NPOS], 0       ; plain positional arguments seen
    mov qword [rbp - CC2_NKW], 0        ; reused here as the count of *a
    mov qword [rbp - CC2_I], 0
.lone_scan:
    mov rax, [rbp - CC2_I]
    cmp rax, [rbp - CC2_N]
    jae .lone_decide
    call .child_at
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_KEYWORD
    je .lone_next
    cmp eax, AST_DOUBLESTARRED
    je .lone_next
    cmp eax, AST_STARRED
    je .lone_star
    inc qword [rbp - CC2_NPOS]
    jmp .lone_next
.lone_star:
    inc qword [rbp - CC2_NKW]
.lone_next:
    inc qword [rbp - CC2_I]
    jmp .lone_scan
.lone_decide:
    cmp qword [rbp - CC2_NPOS], 0
    jne .build_args
    cmp qword [rbp - CC2_NKW], 1
    jne .build_args
    mov qword [rbp - CC2_I], 0
.lone_find:
    call .child_at
    mov [rbp - CC2_CHILD], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_STARRED
    je .lone_emit
    inc qword [rbp - CC2_I]
    jmp .lone_find
.lone_emit:
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    jmp .kwargs

.build_args:
    ; Positional arguments become a list, extended by each *a, then a tuple.
    mov rdi, r12
    mov esi, OP_BUILD_LIST
    xor edx, edx
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
    mov qword [rbp - CC2_I], 0
.pos_loop:
    mov rax, [rbp - CC2_I]
    cmp rax, [rbp - CC2_N]
    jae .pos_done
    call .child_at
    mov [rbp - CC2_CHILD], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_KEYWORD
    je .pos_next
    cmp eax, AST_DOUBLESTARRED
    je .pos_next
    cmp eax, AST_STARRED
    je .pos_star

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CC2_CHILD]
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_LIST_APPEND
    mov edx, 1
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
    jmp .pos_next
.pos_star:
    mov rdi, rbx
    mov rsi, [rbp - CC2_CHILD]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_LIST_EXTEND
    mov edx, 1
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
.pos_next:
    inc qword [rbp - CC2_I]
    jmp .pos_loop
.pos_done:
    mov rdi, r12
    mov esi, OP_CALL_INTRINSIC_1
    mov edx, INTRINSIC_LIST_TO_TUPLE
    mov rcx, [rbp - CC2_LINE]
    call cg_emit

.kwargs:
    ; Keywords become a dict, merged by each **k.  It is emitted only when
    ; there are any: CALL_FUNCTION_EX's bit 0 says whether one is present.
    mov rdi, rbx
    mov rsi, r13
    mov edx, AST_DOUBLESTARRED
    call cg_has_star
    mov [rbp - CC2_NKW], rax
    test rax, rax
    jnz .need_kwdict
    mov rdi, rbx
    mov rsi, r13
    call cg_call_has_keyword
    mov [rbp - CC2_NKW], rax
    test rax, rax
    jz .ex_call

.need_kwdict:
    mov rdi, r12
    mov esi, OP_BUILD_MAP
    xor edx, edx
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
    mov qword [rbp - CC2_I], 0
.kw_loop:
    mov rax, [rbp - CC2_I]
    cmp rax, [rbp - CC2_N]
    jae .ex_call
    call .child_at
    mov [rbp - CC2_CHILD], rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_KEYWORD
    je .kw_named
    cmp eax, AST_DOUBLESTARRED
    je .kw_unpack
    jmp .kw_next

.kw_named:
    ; One key and one value, built into a one-entry map and merged.
    mov rdi, rbx
    mov rsi, [rbp - CC2_CHILD]
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_const
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_CONST
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
    mov rdi, rbx
    mov rsi, [rbp - CC2_CHILD]
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_BUILD_MAP
    mov edx, 1
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
    mov rdi, r12
    mov esi, OP_DICT_MERGE
    mov edx, 1
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
    jmp .kw_next

.kw_unpack:
    mov rdi, rbx
    mov rsi, [rbp - CC2_CHILD]
    call ast_at
    mov edx, [rax + AstNode.a]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    mov rdi, r12
    mov esi, OP_DICT_MERGE
    mov edx, 1
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
.kw_next:
    inc qword [rbp - CC2_I]
    jmp .kw_loop

.ex_call:
    mov rdi, r12
    mov esi, OP_CALL_FUNCTION_EX
    xor edx, edx
    cmp qword [rbp - CC2_NKW], 0
    je .ex_emit
    mov edx, 1
.ex_emit:
    mov rcx, [rbp - CC2_LINE]
    call cg_emit
    mov eax, 1
    jmp .ret

.pos_after_kw:
    mov rdi, rbx
    CSTRING rsi, "positional argument follows keyword argument"
    call cg_error
.fail:
    xor eax, eax
    jmp .ret

; Local: the i'th argument node.  Only leaf calls follow, so the 8-byte skew
; from `call .child_at` does not reach libc.
.child_at:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CC2_I]
    mov rdi, rbx
    call ast_child
    ret

.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_e_call

;; ============================================================================
;; cg_try_zero_super(Comp *c, CompUnit *u, uint32_t call)
;;   -> rax = 1 if it emitted the call, 0 if this is not one, -1 on error
;;
;; Emits  PUSH_NULL; LOAD_GLOBAL super; LOAD_DEREF __class__; LOAD_FAST self;
;;        CALL 2
;; for a bare `super()` inside a method.  The first parameter is whatever the
;; method called it -- `self` by convention only -- so it comes from the
;; scope's first varname rather than from a hard-coded name.
;; ============================================================================
ZS_ATTR   equ 8
ZS_METH   equ 16
ZS_LINE   equ 24
ZS_CALL   equ 32
ZS_NARGS  equ 40
ZS_TWOARG equ 48
ZS_I      equ 56
ZS_FRAME  equ 56          ; + 3 pushes = 80
DEF_FUNC cg_super_attr, ZS_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - ZS_ATTR], rdx
    mov [rbp - ZS_METH], rcx

    ; CPython never emits LOAD_SUPER_ATTR at module scope; fall through to
    ; ordinary CALL + LOAD_ATTR.
    mov esi, [r12 + CompUnit.scope]
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    je .no

    ; The attribute's value has to be a call to the name `super`.
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - ZS_LINE], rcx
    mov ecx, [rax + AstNode.a]
    mov [rbp - ZS_CALL], rcx
    test ecx, ecx
    jz .no
    mov rdi, rbx
    mov rsi, rcx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_CALL
    jne .no
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jnz .no                             ; keyword args to super() decline optimization
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - ZS_NARGS], rcx
    cmp rcx, 2
    ja .no                              ; super() takes zero or two arguments
    cmp rcx, 1
    je .no
    mov edx, [rax + AstNode.a]
    push rdx
    push rdx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_NAME
    jne .no_pop_sname
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov r13, rax
    mov rdi, rbx
    lea rsi, [rel cg_super_name]
    call comp_intern_cstr
    test rax, rax
    jz .no_pop_sname
    mov rdi, r13
    mov rsi, rax
    call sym_str_eq
    test eax, eax
    jz .no_pop_sname

    ; Decline LOAD_SUPER_ATTR when `super` is shadowed in the current,
    ; enclosing, or module scope (matching CPython can_optimize_super_call).
    mov rdi, rbx
    mov esi, [r12 + CompUnit.scope]
    mov rdx, r13
    call sym_scope_of
    cmp eax, SYM_GLOBAL_IMPLICIT
    jne .no_pop_sname
    ; Walk up to the top-level (module) scope and decline if `super` is bound there.
    mov esi, [r12 + CompUnit.scope]
.find_top_scope:
    mov rdi, rbx
    push rsi
    sub rsp, 8
    call sym_at
    add rsp, 8
    pop rsi
    mov ecx, [rax + Scope.parent]
    test ecx, ecx
    jz .check_top_scope
    mov esi, ecx
    jmp .find_top_scope
.check_top_scope:
    mov rdi, rbx
    mov rdx, r13
    call sym_scope_of
    test eax, eax
    jnz .no_pop_sname

    ; Decline LOAD_SUPER_ATTR for `__class__` (matches CPython).
    mov rdi, rbx
    mov rsi, [rbp - ZS_ATTR]
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    push rax
    sub rsp, 8
    mov rdi, rbx
    CSTRING rsi, "__class__"
    call comp_intern_cstr
    add rsp, 8
    pop rdi
    test rax, rax
    jz .no_pop_sname
    mov rsi, rax
    call sym_str_eq
    test eax, eax
    jnz .no_pop_sname

    ; Zero-arg super() requires a first parameter AND a __class__ cell/free
    ; binding in the current scope (i.e. inside a class body); otherwise fall
    ; through to a normal call so runtime raises RuntimeError (or finds an
    ; injected __class__ closure cell).
    cmp qword [rbp - ZS_NARGS], 0
    jne .emit_super_load
    cmp dword [r12 + CompUnit.argcount], 0
    je .no_pop_sname
    mov rdi, rbx
    CSTRING rsi, "__class__"
    call comp_intern_cstr
    test rax, rax
    jz .no_pop_sname
    mov rdi, rbx
    mov esi, [r12 + CompUnit.scope]
    mov rdx, rax
    call sym_scope_of
    cmp eax, SYM_FREE
    je .emit_super_load
    cmp eax, SYM_CELL
    jne .no_pop_sname
.emit_super_load:
    pop rdx
    pop rdx
    mov rdi, rbx
    mov rsi, r12
    call cg_set_loc
    ; LOAD_SUPER_ATTR wants the super builtin, the class and the instance, in
    ; that order; the zero-argument form expands into the class cell and the
    ; method's first parameter.
    mov rdi, rbx
    lea rsi, [rel cg_super_name]
    call comp_intern_cstr
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_LOAD
    xor r8d, r8d
    call cg_nameop
    test eax, eax
    jz .err
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - ZS_ATTR]
    call cg_set_loc
    jmp .super_args
.no_pop_sname:
    pop rdx
    pop rdx
    jmp .no
.super_args:

    cmp qword [rbp - ZS_NARGS], 2
    je .explicit

    ; Zero-argument: __class__ from the cell, and the first parameter, both
    ; resolved in the enclosing method's scope (matters inside an inlined
    ; comprehension where Comp.cur_scope is the comprehension's own scope).
    cmp dword [r12 + CompUnit.argcount], 0
    je .bad_context
    mov eax, [rbx + Comp.cur_scope]
    push rax
    push rax                            ; 16-byte aligned
    mov eax, [r12 + CompUnit.scope]
    mov [rbx + Comp.cur_scope], eax

    mov rdi, rbx
    lea rsi, [rel cg_classvar_name]
    call comp_intern_cstr
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_LOAD
    xor r8d, r8d
    call cg_nameop
    test eax, eax
    jz .err_pop_scp

    mov rdi, rbx
    mov esi, [r12 + CompUnit.scope]
    call sym_at
    mov rcx, [rax + Scope.varnames + Buf.len]
    test rcx, rcx
    jz .bad_context_pop_scp
    mov rax, [rax + Scope.varnames + Buf.data]
    mov rdx, [rax]
    mov rdi, rbx
    mov rsi, r12
    mov ecx, CTX_LOAD
    xor r8d, r8d
    call cg_nameop
    pop rcx
    pop rcx
    mov [rbx + Comp.cur_scope], ecx
    test eax, eax
    jz .err
    mov qword [rbp - ZS_TWOARG], 0
    jmp .emit

.bad_context_pop_scp:
    pop rcx
    pop rcx
    mov [rbx + Comp.cur_scope], ecx
    jmp .bad_context
.err_pop_scp:
    pop rcx
    pop rcx
    mov [rbx + Comp.cur_scope], ecx
    jmp .err

.explicit:
    mov qword [rbp - ZS_I], 0
.explicit_loop:
    mov rax, [rbp - ZS_I]
    cmp rax, 2
    jae .two_done
    mov rdi, rbx
    mov rsi, [rbp - ZS_CALL]
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - ZS_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .err
    inc qword [rbp - ZS_I]
    jmp .explicit_loop
.two_done:
    mov qword [rbp - ZS_TWOARG], 2

.emit:
    mov rdi, rbx
    mov rsi, [rbp - ZS_ATTR]
    call ast_at
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, r12
    mov rsi, rax
    call cg_name
    shl rax, 2
    or rax, [rbp - ZS_TWOARG]
    or rax, [rbp - ZS_METH]
    mov rdx, rax
    mov rdi, r12
    mov esi, OP_LOAD_SUPER_ATTR
    mov rcx, [rbp - ZS_LINE]
    call cg_emit
    ; Multi-line super(\n).attr: emit a line-bearing NOP on the attribute's
    ; line so line tracing/monitoring observes the attribute line after super().
    mov rdi, rbx
    mov rsi, [rbp - ZS_ATTR]
    call ast_span_at
    mov ecx, [rax + AstSpan.end_lineno]
    test ecx, ecx
    jle .emit_done
    cmp rcx, [rbp - ZS_LINE]
    je .emit_done
    mov rdi, r12
    mov esi, OP_NOP
    xor edx, edx
    call cg_emit
.emit_done:
    mov eax, 1
    jmp .ret

.bad_context:
    mov rdi, rbx
    CSTRING rsi, "super(): no arguments and no enclosing method"
    call cg_error
.err:
    mov rax, -1
    jmp .ret
.no:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_super_attr

section .rodata
cg_super_name:    db "super", 0
cg_classvar_name: db "__class__", 0
section .text

;; ============================================================================
;; cg_call_has_keyword(Comp *c, uint32_t call) -> rax = 1 if any named argument
;; ============================================================================
; DEF_FUNC_BARE, not DEF_FUNC: this tail-jumps into another function that sets
; up its own frame, so pushing rbp here would leak it.
DEF_FUNC_BARE_LOCAL cg_call_has_keyword
    mov edx, AST_KEYWORD
    jmp cg_has_star
END_FUNC cg_call_has_keyword

;; ============================================================================
;; cg_kwnames_tuple(Comp *c, uint32_t call) -> rax = an owned tuple Value, or 0
;;
;; The names of the trailing keyword arguments, in order, as one constant.  The
;; tuple takes its own reference to each name, so it survives independently of
;; the compilation that produced it.
;; ============================================================================
KT_TUP   equ 24
KT_I     equ 32
KT_N     equ 40
KT_K     equ 48
KT_FRAME equ 56          ; + 3 pushes = 80
DEF_FUNC_LOCAL cg_kwnames_tuple, KT_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - KT_N], rcx

    ; Count the keyword arguments first, so the tuple is sized exactly.
    xor r12d, r12d
    mov qword [rbp - KT_I], 0
.count:
    mov rax, [rbp - KT_I]
    cmp rax, [rbp - KT_N]
    jae .counted
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - KT_I]
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    cmp eax, AST_KEYWORD
    jne .count_next
    inc r12
.count_next:
    inc qword [rbp - KT_I]
    jmp .count
.counted:

    mov rdi, r12
    call tuple_new
    test rax, rax
    jz .fail
    mov [rbp - KT_TUP], rax

    mov qword [rbp - KT_I], 0
    mov qword [rbp - KT_K], 0
.fill:
    mov rax, [rbp - KT_I]
    cmp rax, [rbp - KT_N]
    jae .done
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - KT_I]
    mov rdi, rbx
    call ast_child
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx ecx, byte [rax + AstNode.kind]
    cmp ecx, AST_KEYWORD
    jne .fill_next
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdx, [rbp - KT_TUP]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov rcx, [rbp - KT_K]
    mov [rdx + rcx*8], rax
    INCREF_V rax, rdx
    inc qword [rbp - KT_K]
.fill_next:
    inc qword [rbp - KT_I]
    jmp .fill
.done:
    mov rax, [rbp - KT_TUP]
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
END_FUNC cg_kwnames_tuple

;; ============================================================================
;; cg_call_args_only(Comp *c, CompUnit *u, uint32_t call) -> rax = argument
;;   count, or -1 on error
;;
;; The positional and keyword arguments of a parsed call, without the callable
;; or the CALL itself.  The class statement's base list is an argument list, so
;; it reuses this rather than a near-copy; a keyword there is `metaclass=M`,
;; which __build_class__ takes like any other.
;;
;; rcx = 1 when this is a PEP 695 class's base list, which gets one more
;; positional base -- Generic[*type_params] -- emitted after the last written
;; one and BEFORE the first keyword.  Only this loop knows where that seam
;; is, which is why the flag comes here rather than staying with the caller.
;; ============================================================================
CA_I     equ 32
CA_N     equ 40
CA_LINE  equ 48
CA_NKW   equ 56
CA_GENERIC equ 64        ; PEP 695: one extra positional base is owed
CA_NPOS  equ 72          ; how many positional ones are on the stack
CA_KWNODE equ 80         ; the keyword node, across the call that pays the
                         ; PEP 695 base -- a slot rather than a push, because
                         ; a push here flips the parity the calls inside that
                         ; subroutine were aligned for
CA_EXTRA equ 88          ; the PEP 695 base, counted apart from CA_N -- which
                         ; is the LOOP BOUND, so adding to it walks one child
                         ; past the end and hands cg_expr a node that is not
                         ; one
CA_TMP   equ 96          ; a temporary held across a call
CA_FRAME equ 104         ; + 3 pushes = 128
DEF_FUNC cg_call_args_only, CA_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CA_GENERIC], rcx
    mov qword [rbp - CA_NPOS], 0
    mov qword [rbp - CA_EXTRA], 0
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - CA_N], rcx
    mov ecx, [rax + AstNode.lineno]
    mov [rbp - CA_LINE], rcx
    mov qword [rbp - CA_NKW], 0
    mov qword [rbp - CA_I], 0
.loop:
    mov rax, [rbp - CA_I]
    cmp rax, [rbp - CA_N]
    jae .kwnames
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - CA_I]
    mov rdi, rbx
    call ast_child
    mov r13, r13
    mov rdx, rax
    mov [rbp - CA_TMP], rdx
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    mov rdx, [rbp - CA_TMP]
    cmp eax, AST_KEYWORD
    je .keyword
    cmp eax, AST_STARRED
    je .unsupported
    cmp eax, AST_DOUBLESTARRED
    je .unsupported
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    inc qword [rbp - CA_NPOS]
    jmp .next
.keyword:
    ; rdx is the keyword node and .pay_generic calls through to cg_emit.
    mov [rbp - CA_KWNODE], rdx
    call .pay_generic                   ; before the first keyword, if owed
    mov rdx, [rbp - CA_KWNODE]
    mov rdi, rbx
    mov rsi, rdx
    call ast_at
    mov edx, [rax + AstNode.b]
    mov rdi, rbx
    mov rsi, r12
    call cg_expr
    test eax, eax
    jz .fail
    inc qword [rbp - CA_NKW]
.next:
    inc qword [rbp - CA_I]
    jmp .loop

.kwnames:
    call .pay_generic                   ; no keywords at all: it goes last
    cmp qword [rbp - CA_NKW], 0
    je .done
    mov rdi, rbx
    mov rsi, r13
    call cg_kwnames_tuple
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
    mov esi, OP_KW_NAMES
    mov rcx, [rbp - CA_LINE]
    call cg_emit
    jmp .done

;; The PEP 695 extra base, paid once, at whichever seam comes first: just
;; before the first keyword argument, or after the last positional when there
;; are no keywords.  A local subroutine because both sites want it and
;; neither is the other's fallthrough.
.pay_generic:
    cmp qword [rbp - CA_GENERIC], 0
    je .pg_done
    mov qword [rbp - CA_GENERIC], 0     ; once
    sub rsp, 8
    mov rdi, r12
    mov esi, [rbp - CA_NPOS]
    mov rdx, [rbp - CA_LINE]
    extern cg_emit_generic_base
    call cg_emit_generic_base
    add rsp, 8
    inc qword [rbp - CA_NPOS]
    inc qword [rbp - CA_EXTRA]          ; it is an argument like any other
.pg_done:
    ret

.done:
    mov rax, [rbp - CA_N]
    add rax, [rbp - CA_EXTRA]
    jmp .ret
.unsupported:
    mov rdi, rbx
    CSTRING rsi, "unpacking is not supported in a class base list"
    call cg_error
.fail:
    mov rax, -1
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cg_call_args_only

