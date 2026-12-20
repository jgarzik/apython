; symtab_analyze.asm - Symbol table pass 2 (classification, cell promotion, slot layout)
;
; Split from symtab.asm.  Owns scope analysis, free/cell variable propagation,
; and finalization of varnames/cellvars/freevars/localsplus.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_at
extern ast_child
extern ast_obj_at
extern buf_push_ptr
extern buf_slot
extern comp_msg_start
extern comp_msg_cstr
extern comp_intern_cstr


extern sym_at
extern sym_new
extern sym_get
extern sym_set
extern sym_visit
extern sym_class_name
extern sym_classdict_name

section .text

;; ============================================================================
;; sym_is_function_like(Comp *c, uint32_t scope) -> rax = 1 or 0
;; Module and class blocks are NOT function-like.  Everything downstream of
;; that answer -- fast locals, LOAD_GLOBAL, whether a name can be a cell --
;; turns on it, so it lives in one place.
;; ============================================================================
global sym_is_function_like
DEF_FUNC sym_is_function_like, 16
    call sym_at
    mov ecx, [rax + Scope.kind]
    mov eax, 1
    cmp ecx, SCOPE_FUNCTION
    je .yes
    cmp ecx, SCOPE_LAMBDA
    je .yes
    cmp ecx, SCOPE_COMP
    je .yes
    xor eax, eax
.yes:
    leave
    ret
END_FUNC sym_is_function_like

;; ============================================================================
;; sym_analyze(Comp *c, uint32_t scope) -> rax = 1 ok, 0 error
;;
;; Pass two, post-order.  Classify every name this block mentions, then walk the
;; children, then promote to cells whatever a child turned out to need.
;;
;; The order of the tests follows CPython's analyze_name, and it is an order
;; rather than a set of independent rules: an explicit `global` wins over a
;; binding in the same block, a binding wins over an enclosing one, and only a
;; name with no local answer at all looks outward.
;; ============================================================================
SAN_I     equ 24
SAN_N     equ 32
SAN_FLAGS equ 48
SAN_NAME  equ 56
SAN_FRAME equ 56          ; + 3 pushes = 80
DEF_FUNC_LOCAL sym_analyze, SAN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi

    ; --- classify this block's own names ---
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov r13, [rax + Scope.symbols]
    ; Walk the dense entry array: it is in insertion order, which is what makes
    ; co_varnames and co_names deterministic rather than hash-order.
    mov rax, [r13 + PyDictObject.dk_nentries]
    mov [rbp - SAN_N], rax
    mov qword [rbp - SAN_I], 0
.name_loop:
    mov rax, [rbp - SAN_I]
    cmp rax, [rbp - SAN_N]
    jae .children

    mov rdi, r13
    mov rsi, [rbp - SAN_I]
    call sym_dict_key_at
    test rax, rax
    jz .next_name
    mov [rbp - SAN_NAME], rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call sym_get
    mov [rbp - SAN_FLAGS], rax

    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SAN_NAME]
    mov rcx, [rbp - SAN_FLAGS]
    call sym_classify
    test eax, eax
    jz .fail
.next_name:
    inc qword [rbp - SAN_I]
    jmp .name_loop

.children:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov ecx, [rax + Scope.children + Buf.len]
    mov [rbp - SAN_N], rcx
    mov qword [rbp - SAN_I], 0
.child_loop:
    mov rax, [rbp - SAN_I]
    cmp rax, [rbp - SAN_N]
    jae .cells
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov rdx, [rax + Scope.children + Buf.data]
    mov rcx, [rbp - SAN_I]
    mov esi, [rdx + rcx*4]
    mov rdi, rbx
    call sym_analyze
    test eax, eax
    jz .fail
    inc qword [rbp - SAN_I]
    jmp .child_loop

.cells:
    mov rdi, rbx
    mov rsi, r12
    call sym_promote_cells
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_analyze

;; ============================================================================
;; sym_dict_key_at(PyDictObject *d, uint64_t i) -> rax = key Value, or 0
;; The i'th slot of the dense entry array; 0 for a hole.
;; ============================================================================
DEF_FUNC_BARE sym_dict_key_at
    mov rax, [rdi + PyDictObject.entries]
    imul rsi, rsi, DictEntry_size
    mov rax, [rax + rsi + DictEntry.key]
    ret
END_FUNC sym_dict_key_at

;; ============================================================================
;; sym_binds(Comp *c, uint32_t scope, PyStrObject *name) -> rax = 1 or 0
;; Does this block bind the name in a way a nested block could capture?
;;
;; A `global` or `nonlocal` declaration says no, even though the assignment
;; that follows it still stamps DEF_LOCAL on the name -- sym_visit adds that
;; for every store target without looking at the declarations.  `global x;
;; x = 1` writes the module dict, so there is no cell here to close over, and
;; answering yes made the nested block a closure over a slot nobody had
;; allocated: "free variable has no cell in the enclosing scope".  CPython's
;; analyze_name puts a DEF_GLOBAL name in `global` and a DEF_NONLOCAL one in
;; `free`, never in `local` -- and `local` is the only thing that feeds the
;; `bound` set the children are told they may capture.
;; ============================================================================
DEF_FUNC sym_binds, 16
    call sym_get
    mov ecx, eax                        ; the raw flags
    xor eax, eax
    test ecx, DEF_GLOBAL | DEF_NONLOCAL
    jnz .done
    test ecx, DEF_LOCAL | DEF_PARAM | DEF_IMPORT
    setnz al
.done:
    leave
    ret
END_FUNC sym_binds

;; ============================================================================
;; sym_enclosing_binds(Comp *c, uint32_t scope, PyStrObject *name)
;;   -> rax = the binding scope index, 0 (implicit global), or -1 (explicit global
;;      from enclosing class seen by SCF_SEES_CLASS)
;; ============================================================================
DEF_FUNC_BARE sym_enclosing_binds
    xor ecx, ecx
    jmp sym_enclosing_binds_ex
END_FUNC sym_enclosing_binds

;; ============================================================================
;; sym_enclosing_binds_ex(Comp *c, uint32_t scope, PyStrObject *name,
;;                        int is_nonlocal) -> rax = scope index, 0, -1, or,
;;                        for `nonlocal`, -2 when a type parameter has the name
;; ============================================================================
SEB_NAME  equ 16
SEB_CUR   equ 24
SEB_NL    equ 32
SEB_SEES  equ 40
SEB_FRAME equ 48          ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sym_enclosing_binds_ex, SEB_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - SEB_NAME], rdx
    mov [rbp - SEB_NL], rcx
    mov r12, rsi

    ; Record whether the starting scope is a PEP 695 annotation scope inside a class.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov eax, [rax + Scope.flags]
    and eax, SCF_SEES_CLASS
    mov [rbp - SEB_SEES], rax

.loop:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov ecx, [rax + Scope.parent]
    test ecx, ecx
    jz .none
    mov r12, rcx
    mov [rbp - SEB_CUR], rcx

    mov rdi, rbx
    mov rsi, r12
    call sym_is_function_like
    test eax, eax
    jnz .function_block
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    jne .loop
    mov rdi, rbx
    lea rsi, [rel sym_class_name]
    call comp_intern_cstr
    test rax, rax
    jz .loop
    mov rdi, rax
    mov rsi, [rbp - SEB_NAME]
    call sym_str_eq
    test eax, eax
    jnz .found_class_scope
    mov rdi, rbx
    mov rsi, [rbp - SEB_NAME]
    call sym_is_classdict_name
    test eax, eax
    jnz .check_binds
    ; PEP 695: when an annotation scope sees its enclosing class scope, check
    ; how the class declares/binds this name before looking past the class.
    cmp qword [rbp - SEB_NL], 0
    jne .loop
    cmp qword [rbp - SEB_SEES], 0
    je .loop
    mov qword [rbp - SEB_SEES], 0
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SEB_NAME]
    call sym_get
    test eax, DEF_GLOBAL
    jnz .class_global
    test eax, DEF_NONLOCAL
    jnz .loop
    test eax, DEF_LOCAL | DEF_IMPORT
    jnz .none
    jmp .loop
.class_global:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
.found_class_scope:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.function_block:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SEB_NAME]
    call sym_get
    test eax, DEF_GLOBAL
    jnz .none

.check_binds:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SEB_NAME]
    call sym_binds
    test eax, eax
    jz .loop
    ; `nonlocal` (SEB_NL == 1) cannot target a PEP 695 annotation scope, and
    ; a shadowing type parameter stops the search from reaching outer scopes.
    cmp qword [rbp - SEB_NL], 1
    jne .found_bind
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    test dword [rax + Scope.flags], SCF_ANNOTATION
    jz .found_bind
    mov rax, -2
    pop r12
    pop rbx
    leave
    ret
.found_bind:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.none:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_enclosing_binds_ex

;; ============================================================================
;; sym_classify(Comp *c, uint32_t scope, PyStrObject *name, uint32_t flags)
;;   -> rax = 1 ok, 0 error
;;
;; The order below is CPython's analyze_name, and it is an order rather than a
;; set of independent rules: an explicit `global` beats a binding in the same
;; block, a binding beats an enclosing one, and only a name with no local
;; answer at all looks outward.
;; ============================================================================
SCL_SCOPE equ 16
SCL_NAME  equ 24
SCL_FLAGS equ 32
SCL_PRE   equ 40          ; a name error's two message halves
SCL_SUF   equ 48
SCL_MSG   equ 56          ; and its buffer
SCL_FRAME equ 56          ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL sym_classify, SCL_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - SCL_SCOPE], rsi
    mov [rbp - SCL_NAME], rdx
    mov [rbp - SCL_FLAGS], rcx

    ; Already classified (a cell promoted by a nested block) -- leave it alone.
    test ecx, SCOPE_MASK
    jnz .ok

    test ecx, DEF_GLOBAL
    jnz .explicit_global
    test ecx, DEF_NONLOCAL
    jnz .nonlocal
    test ecx, DEF_LOCAL | DEF_PARAM | DEF_IMPORT
    jnz .local

    ; Not bound here: an enclosing function-like block may bind it.
    mov rdi, rbx
    mov rsi, [rbp - SCL_SCOPE]
    mov rdx, [rbp - SCL_NAME]
    call sym_enclosing_binds
    cmp rax, -1
    je .explicit_global_class
    test eax, eax
    jnz .free
    mov ecx, SYM_GLOBAL_IMPLICIT
    jmp .store
.explicit_global_class:
    mov ecx, SYM_GLOBAL_EXPLICIT
    jmp .store

.explicit_global:
    test dword [rbp - SCL_FLAGS], DEF_NONLOCAL
    jnz .both
    mov ecx, SYM_GLOBAL_EXPLICIT
    jmp .store

.nonlocal:
    ; A module has nothing to be nonlocal TO, whatever the name.
    mov rdi, rbx
    mov rsi, [rbp - SCL_SCOPE]
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    je .at_module
    mov rdi, rbx
    mov rsi, [rbp - SCL_SCOPE]
    mov rdx, [rbp - SCL_NAME]
    mov ecx, 1                          ; skip PEP 695 annotation scopes
    call sym_enclosing_binds_ex
    cmp rax, -2
    je .type_param
    test rax, rax
    jle .no_binding
    mov ecx, SYM_FREE
    jmp .store

.local:
    mov ecx, SYM_LOCAL
    jmp .store
.free:
    mov ecx, SYM_FREE

.store:
    shl ecx, SCOPE_SHIFT
    or rcx, [rbp - SCL_FLAGS]
    mov rdi, rbx
    mov rsi, [rbp - SCL_SCOPE]
    mov rdx, [rbp - SCL_NAME]
    call sym_set
.ok:
    mov eax, 1
    pop rbx
    leave
    ret

.both:
    CSTRING rax, "name '"
    CSTRING rcx, "' is nonlocal and global"
    jmp .name_error
.type_param:
    CSTRING rax, "nonlocal binding not allowed for type parameter '"
    CSTRING rcx, "'"
    jmp .name_error
.at_module:
    mov rdi, rbx
    mov rsi, [rbp - SCL_SCOPE]
    mov rdx, [rbp - SCL_NAME]
    CSTRING rcx, "nonlocal declaration not allowed at module level"
    call comp_error_sym_nonlocal
    xor eax, eax
    pop rbx
    leave
    ret
.no_binding:
    CSTRING rax, "no binding for nonlocal '"
    CSTRING rcx, "' found"
.name_error:
    mov [rbp - SCL_SUF], rcx
    mov [rbp - SCL_PRE], rax
    call comp_msg_start
    mov [rbp - SCL_MSG], rax            ; the buffer, which is the message
    mov rdi, rax
    mov rsi, [rbp - SCL_PRE]
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - SCL_NAME]
    extern comp_msg_name
    call comp_msg_name
    mov rdi, rax
    mov rsi, [rbp - SCL_SUF]
    call comp_msg_cstr
    mov rdx, [rbp - SCL_MSG]            ; the message
    mov rdi, rbx
    mov rsi, [rbp - SCL_SCOPE]
    mov rcx, rdx
    mov rdx, [rbp - SCL_NAME]
    extern comp_error_sym_nonlocal
    call comp_error_sym_nonlocal
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sym_classify

;; ============================================================================
;; sym_promote_cells(Comp *c, uint32_t scope) -> rax = 1
;;
;; A local that some nested block referenced as free has to live in a cell
;; rather than a fast slot, because the two frames must share one storage
;; location.  This is the only place LOCAL turns into CELL, and it runs after
;; the children are analyzed for exactly that reason.
;; ============================================================================
SPC_CI    equ 24
SPC_CN    equ 32
SPC_NI    equ 40
SPC_NN    equ 48
SPC_CHILD equ 56
SPC_NAME  equ 64
SPC_NCELL equ 72
SPC_FRAME equ 88          ; + 3 pushes = 112
DEF_FUNC sym_promote_cells, SPC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi

    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov ecx, [rax + Scope.children + Buf.len]
    mov [rbp - SPC_CN], rcx
    mov qword [rbp - SPC_CI], 0

.child_loop:
    mov rax, [rbp - SPC_CI]
    cmp rax, [rbp - SPC_CN]
    jae .done
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov rdx, [rax + Scope.children + Buf.data]
    mov rcx, [rbp - SPC_CI]
    mov eax, [rdx + rcx*4]
    mov [rbp - SPC_CHILD], rax

    mov rdi, rbx
    mov rsi, rax
    call sym_at
    mov r13, [rax + Scope.symbols]
    mov rax, [r13 + PyDictObject.dk_nentries]
    mov [rbp - SPC_NN], rax
    mov qword [rbp - SPC_NI], 0

.name_loop:
    mov rax, [rbp - SPC_NI]
    cmp rax, [rbp - SPC_NN]
    jae .next_child
    mov rdi, r13
    mov rsi, rax
    call sym_dict_key_at
    test rax, rax
    jz .next_name
    mov [rbp - SPC_NAME], rax

    ; Is it free in the child?
    mov rdi, rbx
    mov rsi, [rbp - SPC_CHILD]
    mov rdx, rax
    call sym_get
    mov ecx, eax                        ; the child's raw flags
    shr eax, SCOPE_SHIFT
    and eax, 7
    cmp eax, SYM_FREE
    je .free_in_child
    test ecx, DEF_FREE_CLASS
    jz .next_name
.free_in_child:
    ; An inlined comprehension shares the enclosing frame directly: only a
    ; non-inlined descendant (def/lambda/genexp) needs a real cell in parent.
    mov qword [rbp - SPC_NCELL], 1
    push rcx
    push rcx                            ; 16-byte aligned
    mov rdi, rbx
    mov rsi, [rbp - SPC_CHILD]
    call sym_at
    pop rcx
    pop rcx
    test dword [rax + Scope.flags], SCF_INLINED
    jz .fic_checked
    test ecx, DEF_NONINLINE_FREE
    jnz .fic_checked
    ; Only suppress cell promotion when parent is function-like (same frame
    ; as the binding).  A SCOPE_CLASS has a separate frame from its enclosing
    ; function, so a free var of a class-body comprehension must still travel
    ; as DEF_FREE_CLASS and force a cell in the enclosing function.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    je .fic_checked
    mov qword [rbp - SPC_NCELL], 0
.fic_checked:

    ; Then it must be a cell here, if we are the block that binds it.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SPC_NAME]
    call sym_get
    mov ecx, eax
    shr eax, SCOPE_SHIFT
    and eax, 7
    cmp eax, SYM_LOCAL
    je .bound_here
    cmp eax, SYM_CELL
    je .next_name
    cmp eax, SYM_FREE
    jne .not_already_free
    cmp qword [rbp - SPC_NCELL], 0
    je .next_name
    or ecx, DEF_NONINLINE_FREE
    jmp .store_scope
.not_already_free:
    ; We do not bind it, so it comes from further out and has to travel through
    ; this block as a free variable of its own.  Without this a two-level
    ; closure breaks: in `def f(): a=1; def g(): def h(): return a`, g never
    ; mentions a, so nothing else would ever mark it free there -- and h would
    ; have no cell to read.
    ; A class block travels too, even though it is not function-like and holds
    ; no fast locals of its own: a method's free variable resolves past the
    ; class body to the enclosing function, and the class body carries it
    ; through in co_freevars so it can hand it on.  Without this,
    ; `def f(): class M: def g(self): return M` had nowhere to put M.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    je .class_travels
    mov rdi, rbx
    mov rsi, r12
    call sym_is_function_like
    test eax, eax
    jz .next_name
    ; An explicit `global` is the end of the line: the name is not ours to pass
    ; on, and making it free compiles `global x; x = 1` to a STORE_DEREF into
    ; an enclosing function's cell.  sym_enclosing_binds already stops at a
    ; block that declares the name global, so no child should reach here with
    ; it free; this is the belt to that suspenders.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SPC_NAME]
    call sym_get
    test eax, DEF_GLOBAL
    jnz .next_name
    jmp .travels

.class_travels:
    ; A class block absorbs any child's free __class__ into its own synthetic
    ; __class__ cell (SCF_NEEDS_CLASS_CLOSURE) without modifying the class
    ; body's own symbol table entry or forwarding __class__ upward.
    mov rdi, rbx
    mov rsi, [rbp - SPC_NAME]
    call sym_is_class_name
    test eax, eax
    jz .class_travels_other
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    or dword [rax + Scope.flags], SCF_NEEDS_CLASS_CLOSURE
    jmp .next_name
.class_travels_other:
    ; A class body that declares the name global still has to carry it: the
    ; declaration governs the class body's own stores, not a method's read.
    ; `def f(): x = 1` / `class C: global x; x = 9; def m(self): return x`
    ; compiles the 9 to STORE_GLOBAL and still gives C a free x for m's
    ; closure.  CPython's update_symbols sets DEF_FREE_CLASS for a class-block
    ; name that is DEF_BOUND *or* DEF_GLOBAL.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SPC_NAME]
    call sym_get
    test eax, DEF_GLOBAL
    jnz .class_free
.travels:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SPC_NAME]
    mov ecx, 2                          ; propagating child freevar: ignore SCF_SEES_CLASS
    call sym_enclosing_binds_ex
    test rax, rax
    jle .next_name
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SPC_NAME]
    call sym_get
    mov ecx, eax
    and ecx, ~SCOPE_MASK
    or ecx, SYM_FREE << SCOPE_SHIFT
    cmp qword [rbp - SPC_NCELL], 0
    je .store_scope
    or ecx, DEF_NONINLINE_FREE
    jmp .store_scope
.bound_here:
    cmp qword [rbp - SPC_NCELL], 0
    je .next_name
    ; The module never boxes anything.  Its frame carries no cells, so a cell
    ; made here is a NULL one and every LOAD_DEREF through it is a wild read;
    ; CPython runs analyze_cells for a FunctionBlock only.  Nothing should
    ; reach here with a module scope now that sym_enclosing_binds stops at one,
    ; but the cost of being wrong about that is a segfault, not a wrong answer.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_MODULE
    je .next_name

    ; A function-like block boxes the name: the two frames have to share one
    ; storage location, and a fast slot cannot be shared.
    ;
    ; A class body must not.  Its names live in the mapping __build_class__
    ; hands it, and `name = "H"` has to reach the class dict as STORE_NAME.
    ; Promoting it here compiled that store to STORE_DEREF, so H.name did not
    ; exist and the method read the class body's value rather than the
    ; enclosing function's.  CPython runs analyze_cells for a FunctionBlock
    ; only; a ClassBlock runs drop_class_free instead.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    jne .make_cell
    ; ...with one exception, and it is drop_class_free's own: __class__ gets a
    ; synthetic cell tracked by SCF_NEEDS_CLASS_CLOSURE without overwriting the
    ; class body's own symbol table entry (so `__class__ = 413`, `global __class__`,
    ; and `x = __class__` in the class body keep their normal scoping).
    mov rdi, rbx
    mov rsi, [rbp - SPC_NAME]
    call sym_is_class_name
    test eax, eax
    jz .check_classdict
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    or dword [rax + Scope.flags], SCF_NEEDS_CLASS_CLOSURE
    jmp .next_name
.check_classdict:
    ; ...and __classdict__, for the same reason and by the same route: the
    ; type-parameter wrapper PEP 695 hangs inside the body reads the body's
    ; namespace through it, so it has to be a real cell here and a free
    ; variable there.
    mov rdi, rbx
    mov rsi, [rbp - SPC_NAME]
    call sym_is_classdict_name
    test eax, eax
    jnz .make_cell

.class_free:
    ; Keep the scope, add DEF_FREE_CLASS (and DEF_NONINLINE_FREE if needed so
    ; an enclosing function knows to box the name into a cell for this class).
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SPC_NAME]
    call sym_get
    mov ecx, eax
    or ecx, DEF_FREE_CLASS
    cmp qword [rbp - SPC_NCELL], 0
    je .store_scope
    or ecx, DEF_NONINLINE_FREE
    jmp .store_scope

.make_cell:
    ; ecx has not survived the calls above; re-read rather than rely on it.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SPC_NAME]
    call sym_get
    mov ecx, eax
    and ecx, ~SCOPE_MASK
    or ecx, SYM_CELL << SCOPE_SHIFT
.store_scope:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SPC_NAME]
    call sym_set
.next_name:
    inc qword [rbp - SPC_NI]
    jmp .name_loop
.next_child:
    inc qword [rbp - SPC_CI]
    jmp .child_loop
.done:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_promote_cells

;; ============================================================================
;; sym_build(Comp *c, uint32_t root, int mode) -> rax = the module scope, 0 on error
;; ============================================================================
SB_MODE  equ 16
SB_SCOPE equ 24
SB_I     equ 32
SB_N     equ 40
SB_FRAME equ 40           ; + 3 pushes = 64
DEF_FUNC sym_build, SB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi
    mov [rbp - SB_MODE], rdx

    mov rdi, rbx
    xor esi, esi                        ; no parent
    mov edx, SCOPE_MODULE
    mov rcx, r13
    call sym_new
    mov r12, rax
    mov [rbp - SB_SCOPE], rax

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov [rax + AstNode.flags], r12w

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

    ; In eval mode the root is a single expression, not a statement list.
    ; Walking its children as statements would visit nothing at all -- and a
    ; top-level `lambda a: ...` would have no parameters bound anywhere.
    cmp qword [rbp - SB_MODE], CMODE_EVAL
    jne .as_module
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call sym_visit
    test eax, eax
    jz .fail
    jmp .analyze

.as_module:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SB_N], rcx
    mov qword [rbp - SB_I], 0
.loop:
    mov rax, [rbp - SB_I]
    cmp rax, [rbp - SB_N]
    jae .analyze
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SB_I]
    mov rdi, rbx
    call ast_child
    mov rdx, rax
    mov rdi, rbx
    mov rsi, r12
    call sym_visit
    test eax, eax
    jz .fail
    inc qword [rbp - SB_I]
    jmp .loop

.analyze:
    mov rdi, rbx
    mov rsi, r12
    call sym_analyze
    test eax, eax
    jz .fail
    mov rax, r12
    jmp .ret
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_build

;; ============================================================================
;; sym_scope_of(Comp *c, uint32_t scope, PyStrObject *name) -> eax = SYM_*
;; The answer the code generator asks for at every name.
;; ============================================================================
DEF_FUNC sym_scope_of, 16
    call sym_get
    shr eax, SCOPE_SHIFT
    and eax, 7
    leave
    ret
END_FUNC sym_scope_of

;; ============================================================================
;; sym_flags_of(Comp *c, uint32_t scope, PyStrObject *name) -> eax = DEF_*
;; The raw flags, for the one question the resolved scope does not answer:
;; whether the name can be unbound where it is read.
;; ============================================================================
DEF_FUNC sym_flags_of, 16
    call sym_get
    leave
    ret
END_FUNC sym_flags_of

;; ============================================================================
;; sym_finalize(Comp *c, uint32_t scope, uint32_t argsnode) -> rax = 1
;;
;; Fix the variable layout.  Order is not cosmetic here: func_call places the
;; *args tuple at co_argcount + co_kwonlyargcount and matches keywords by
;; scanning a window of co_localsplusnames, and COPY_FREE_VARS computes its
;; destination as nlocalsplus - nfree.  So:
;;
;;   varnames    parameters in signature order, then the other locals
;;   localsplus  varnames, then cells that are not already parameters,
;;               then free variables LAST
;;
;; A parameter that is also a cell keeps its parameter slot and is boxed in
;; place by MAKE_CELL, rather than being moved.
;; ============================================================================
SF_ARGS  equ 24
SF_I     equ 32
SF_N     equ 40
SF_NAME  equ 56
SF_IDX   equ 48           ; the copy loops' index, across the push
SF_FRAME equ 56           ; + 3 pushes = 80
DEF_FUNC sym_finalize, SF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - SF_ARGS], rdx

    ; --- parameters, in signature order ---
    mov rdx, [rbp - SF_ARGS]
    test rdx, rdx
    jz .other_locals
    mov rdi, rbx
    mov rsi, rdx
    call sym_params_into
    test eax, eax
    jz .fail

.other_locals:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov r13, [rax + Scope.symbols]
    mov rcx, [r13 + PyDictObject.dk_nentries]
    mov [rbp - SF_N], rcx
    ; Module/class bindings use STORE_NAME/GLOBAL, not fast locals.
    mov ecx, [rax + Scope.kind]
    cmp ecx, SCOPE_CLASS
    jbe .cells
    mov qword [rbp - SF_I], 0
.local_loop:
    mov rax, [rbp - SF_I]
    cmp rax, [rbp - SF_N]
    jae .cells
    mov rdi, r13
    mov rsi, rax
    call sym_dict_key_at
    test rax, rax
    jz .local_next
    mov [rbp - SF_NAME], rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call sym_scope_of
    cmp eax, SYM_LOCAL
    jne .local_next
    ; A class-body local that a nested block captured belongs among the free
    ; variables instead, and in exactly ONE localsplus slot: COPY_FREE_VARS
    ; fills the last nfree slots, and the LOAD_CLOSURE emitted inside the class
    ; body names that slot.  Listing it here as well would leave sym_lp_index
    ; an earlier, permanently empty slot to find first.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SF_NAME]
    call sym_flags_of
    test eax, DEF_FREE_CLASS
    jnz .local_next
.add_local:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov rdi, rax
    mov rsi, [rbp - SF_NAME]
    call sym_add_varname
.local_next:
    inc qword [rbp - SF_I]
    jmp .local_loop

.cells:
    ; --- cells and free variables, in the same insertion order ---
    mov qword [rbp - SF_I], 0
.cell_loop:
    mov rax, [rbp - SF_I]
    cmp rax, [rbp - SF_N]
    jae .build_lp
    mov rdi, r13
    mov rsi, rax
    call sym_dict_key_at
    test rax, rax
    jz .cell_next
    mov [rbp - SF_NAME], rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call sym_scope_of
    cmp eax, SYM_CELL
    je .add_cell
    cmp eax, SYM_FREE
    je .add_free
    ; A class-body name the blocks inside it captured: LOCAL (or explicitly
    ; global) for the code generator, free for the layout.  CPython's
    ; dictbytype(symbols, FREE, DEF_FREE_CLASS, ncells) lands the same name in
    ; co_freevars the same way.
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - SF_NAME]
    call sym_flags_of
    test eax, DEF_FREE_CLASS
    jnz .add_free
    jmp .cell_next
.add_cell:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    lea rdi, [rax + Scope.cellvars]
    mov rsi, [rbp - SF_NAME]
    call buf_push_ptr                   ; a dict's keys differ
    jmp .cell_next
.add_free:
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    lea rdi, [rax + Scope.freevars]
    mov rsi, [rbp - SF_NAME]
    call buf_push_ptr                   ; a dict's keys differ
.cell_next:
    inc qword [rbp - SF_I]
    jmp .cell_loop

.build_lp:
    ; If a class body needs a synthetic __class__ cell (for nested super() or
    ; __class__ references), add __class__ to cellvars while leaving freevars
    ; untouched (a class body reading an outer __class__ can have __class__ in
    ; BOTH cellvars and freevars, matching CPython 3.12).
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    cmp dword [rax + Scope.kind], SCOPE_CLASS
    jne .sort_vars
    test dword [rax + Scope.flags], SCF_NEEDS_CLASS_CLOSURE
    jz .sort_vars
    mov rdi, rbx
    lea rsi, [rel sym_class_name]
    call comp_intern_cstr
    test rax, rax
    jz .fail
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    lea rdi, [rax + Scope.cellvars]
    mov rsi, [rsp + 8]
    call sym_add_unique
    add rsp, 16
.sort_vars:
    ; CPython sorts co_cellvars (non-parameter) and co_freevars by name.
    ; Sorting Scope.cellvars and Scope.freevars here leaves parameter cells
    ; in their signature-ordered varnames slots while ordering non-parameter
    ; cells and all freevars alphabetically in localsplus / co_freevars.
    mov rdi, rbx
    mov rsi, r12
    call sym_at
    push rax
    push rax                            ; 16-byte aligned
    lea rdi, [rax + Scope.cellvars]
    call sym_sort_names
    mov rax, [rsp]
    lea rdi, [rax + Scope.freevars]
    call sym_sort_names
    pop rax
    pop rax

    ; PEP 709: reserve fast slots in this unit for any inlined comprehension
    ; locals/cells that are not already in varnames/cellvars/freevars.
    mov rdi, rbx
    mov rsi, r12
    extern sym_collect_inlined_vars
    call sym_collect_inlined_vars

    mov rdi, rbx
    mov rsi, r12
    call sym_at
    mov r13, rax
    mov rcx, [r13 + Scope.varnames + Buf.len]
    mov [r13 + Scope.nlocals], ecx

    ; localsplus = varnames, then the cells not already among them, then the
    ; free variables.  The free ones MUST come last: COPY_FREE_VARS writes into
    ; the final nfree slots and nothing else tells it where they are.
    xor ecx, ecx
.lp_vars:
    cmp rcx, [r13 + Scope.varnames + Buf.len]
    jae .lp_cells
    mov rdx, [r13 + Scope.varnames + Buf.data]
    mov rsi, [rdx + rcx*8]
    mov [rbp - SF_IDX], rcx
    lea rdi, [r13 + Scope.localsplus]
    call buf_push_ptr
    mov rcx, [rbp - SF_IDX]
    inc rcx
    jmp .lp_vars
.lp_cells:
    xor ecx, ecx
    mov dword [r13 + Scope.ncells], 0
.lp_cell_loop:
    cmp rcx, [r13 + Scope.cellvars + Buf.len]
    jae .lp_frees
    mov rdx, [r13 + Scope.cellvars + Buf.data]
    mov rsi, [rdx + rcx*8]
    mov [rbp - SF_IDX], rcx
    mov rdx, rsi
    lea rdi, [r13 + Scope.localsplus]
    lea rsi, [r13 + Scope.lp_index]
    mov ecx, BSL_TEXT
    call buf_slot                       ; a cell that is also a parameter stays put
    mov rcx, [rbp - SF_IDX]
    inc rcx
    jmp .lp_cell_loop
.lp_frees:
    mov rax, [r13 + Scope.localsplus + Buf.len]
    sub rax, [r13 + Scope.varnames + Buf.len]
    mov [r13 + Scope.ncells], eax       ; cells that needed a new slot
    xor ecx, ecx
.lp_free_loop:
    cmp rcx, [r13 + Scope.freevars + Buf.len]
    jae .lp_done
    mov rdx, [r13 + Scope.freevars + Buf.data]
    mov rsi, [rdx + rcx*8]
    mov [rbp - SF_IDX], rcx
    lea rdi, [r13 + Scope.localsplus]
    call buf_push_ptr
    mov rcx, [rbp - SF_IDX]
    inc rcx
    jmp .lp_free_loop
.lp_done:
    mov rcx, [r13 + Scope.freevars + Buf.len]
    mov [r13 + Scope.nfrees], ecx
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
END_FUNC sym_finalize

;; ============================================================================
;; sym_add_varname(rdi = Scope*, rsi = PyStrObject *name) -> nothing
;; Append to Scope.varnames unless the name is there.
;; ============================================================================
DEF_FUNC_BARE sym_add_varname
    mov rdx, rsi
    lea rsi, [rdi + Scope.var_index]
    lea rdi, [rdi + Scope.varnames]
    mov ecx, BSL_TEXT
    jmp buf_slot
END_FUNC sym_add_varname

;; ============================================================================
;; sym_add_unique(rdi=Buf *b, rsi=uint64_t value) -> nothing
;; Append unless the buffer already holds an equal string.
;; ============================================================================
DEF_FUNC_LOCAL sym_add_unique, 8
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
.scan:
    cmp r13, [rbx + Buf.len]
    jae .append
    mov rax, [rbx + Buf.data]
    mov rdi, [rax + r13*8]
    mov rsi, r12
    call sym_str_eq
    test eax, eax
    jnz .done
    inc r13
    jmp .scan
.append:
    mov rdi, rbx
    mov rsi, r12
    call buf_push_ptr
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_add_unique

;; ============================================================================
;; sym_str_cmp(rdi = PyStrObject *a, rsi = PyStrObject *b) -> eax < 0 / 0 / > 0
;; UTF-8 bytewise lexicographic comparison (identical to Unicode code-point
;; order for valid UTF-8 strings).
;; ============================================================================
DEF_FUNC_LOCAL sym_str_cmp, 8
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, [rbx + PyStrObject.ob_size]
    mov rdx, [r12 + PyStrObject.ob_size]
    cmp r13, rdx
    jb .ssc_min_a
    mov r13, rdx
.ssc_min_a:
    test r13, r13
    jz .ssc_len
    lea rdi, [rbx + PyStrObject.data]
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, r13
    extern ap_memcmp
    call ap_memcmp
    test eax, eax
    jnz .ssc_ret
.ssc_len:
    mov rax, [rbx + PyStrObject.ob_size]
    mov rcx, [r12 + PyStrObject.ob_size]
    cmp rax, rcx
    jb .ssc_lt
    ja .ssc_gt
    xor eax, eax
    jmp .ssc_ret
.ssc_lt:
    mov eax, -1
    jmp .ssc_ret
.ssc_gt:
    mov eax, 1
.ssc_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_str_cmp

;; ============================================================================
;; sym_sort_names(rdi = Buf *b) -> nothing
;; Sort a Buf of PyStrObject* by name, in place: insertion over a shrinking gap
;; (Shell's sort).  No two are equal, so it need not be stable.
;; ============================================================================
SSN_BUF   equ 8
SSN_KEY   equ 16
SSN_FRAME equ 24          ; + 5 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sym_sort_names, SSN_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - SSN_BUF], rdi
    mov rbx, [rdi + Buf.len]
    mov r14d, 1                         ; the gap: 1, 4, 13, ... below n / 3
.ssn_widen:
    lea rax, [r14 + r14*2 + 1]
    lea rcx, [rax + rax*2]
    cmp rcx, rbx
    ja .ssn_pass
    mov r14, rax
    jmp .ssn_widen
.ssn_pass:
    mov r12, r14                        ; i = gap
.ssn_outer:
    cmp r12, rbx
    jae .ssn_narrow
    mov rax, [rbp - SSN_BUF]
    mov r15, [rax + Buf.data]
    mov rax, [r15 + r12*8]
    mov [rbp - SSN_KEY], rax
    mov r13, r12                        ; j = i
.ssn_inner:
    sub r13, r14
    js .ssn_place
    mov rdi, [r15 + r13*8]
    mov rsi, [rbp - SSN_KEY]
    call sym_str_cmp
    test eax, eax
    jle .ssn_place
    mov rdx, [r15 + r13*8]
    lea rcx, [r13 + r14]
    mov [r15 + rcx*8], rdx
    jmp .ssn_inner
.ssn_place:
    add r13, r14
    mov rdx, [rbp - SSN_KEY]
    mov [r15 + r13*8], rdx
    inc r12
    jmp .ssn_outer
.ssn_narrow:
    mov rax, r14                        ; (gap - 1) / 3, and 1 is the last
    dec rax
    jz .ssn_done
    xor edx, edx
    mov ecx, 3
    div rcx
    mov r14, rax
    jmp .ssn_pass
.ssn_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_sort_names

;; ============================================================================
;; sym_str_eq(PyStrObject *a, PyStrObject *b) -> rax = 1 or 0
;; ============================================================================
DEF_FUNC sym_str_eq, 8
    push rbx
    mov rbx, rsi
    cmp rdi, rsi
    je .same
    mov rax, [rdi + PyStrObject.ob_size]
    cmp rax, [rsi + PyStrObject.ob_size]
    jne .differ
    mov rdx, rax
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [rsi + PyStrObject.data]
    call ap_memcmp
    test eax, eax
    jnz .differ
.same:
    mov eax, 1
    pop rbx
    leave
    ret
.differ:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sym_str_eq

;; ============================================================================
;; sym_is_class_name(Comp *c, PyStrObject *name) -> rax = 1 if it is __class__
;;
;; The one name a class body may hold in a cell.  An interning failure answers
;; no, which is the same direction sym_enclosing_binds takes for it.
;; ============================================================================
DEF_FUNC sym_is_class_name, 8
    push rbx
    mov rbx, rsi
    lea rsi, [rel sym_class_name]
    call comp_intern_cstr
    test rax, rax
    jz .no
    mov rdi, rax
    mov rsi, rbx
    call sym_str_eq
    pop rbx
    leave
    ret
.no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sym_is_class_name

;; ============================================================================
;; sym_is_classdict_name(Comp *c, PyStrObject *name) -> rax = 1 if __classdict__
;;
;; The other name that comes OUT of a class body's free set and gets a real
;; cell.  PEP 695 hangs a type-parameter wrapper inside the class body and
;; that wrapper is a function, so ordinary scoping hides the body from it;
;; the cell holds the body's own namespace mapping so the wrapper can read
;; through it.  See sym_enter_typeparams.
;; ============================================================================
global sym_is_classdict_name
DEF_FUNC sym_is_classdict_name, 8
    push rbx
    mov rbx, rsi
    lea rsi, [rel sym_classdict_name]
    call comp_intern_cstr
    test rax, rax
    jz .no
    mov rdi, rax
    mov rsi, rbx
    call sym_str_eq
    pop rbx
    leave
    ret
.no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sym_is_classdict_name

;; ============================================================================
;; sym_params_into(Comp *c, uint32_t argsnode) -> rax = 1 ok
;; Append the parameter names to the scope's varnames, in the order
;; co_varnames requires: positional, keyword-only, *args, **kwargs.
;; ============================================================================
SPI_I     equ 32
SPI_N     equ 40
SPI_FRAME equ 40          ; + 3 pushes = 64
DEF_FUNC sym_params_into, SPI_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r13, rsi

    ; The scope was left as the current one by the caller.
    mov rdi, rbx
    mov esi, [rbx + Comp.cur_scope]
    call sym_at
    mov r12, rax

    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - SPI_N], rcx
    mov qword [rbp - SPI_I], 0
.loop:
    mov rax, [rbp - SPI_I]
    cmp rax, [rbp - SPI_N]
    jae .vararg
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - SPI_I]
    mov rdi, rbx
    call ast_child
    call .name_of
    mov rdi, r12
    mov rsi, rax
    call sym_add_varname
    inc qword [rbp - SPI_I]
    jmp .loop

.vararg:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.b]
    test ecx, ecx
    jz .varkw
    mov rax, rcx
    call .name_of
    mov rdi, r12
    mov rsi, rax
    call sym_add_varname
.varkw:
    mov rdi, rbx
    mov rsi, r13
    call ast_at
    mov ecx, [rax + AstNode.c]
    test ecx, ecx
    jz .ok
    mov rax, rcx
    call .name_of
    mov rdi, r12
    mov rsi, rax
    call sym_add_varname
.ok:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Local: the PyStrObject of the AST_ARG node in rax.
.name_of:
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    add rsp, 8
    ret
END_FUNC sym_params_into

;; ============================================================================
;; sym_lp_index(Comp *c, uint32_t scope, PyStrObject *name) -> eax = index, -1
;; The localsplus slot a name occupies.
;; ============================================================================
DEF_FUNC sym_lp_index, 8
    push rbx
    mov rbx, rdx
    call sym_at
    lea rdi, [rax + Scope.localsplus]
    lea rsi, [rax + Scope.lp_index]
    mov rdx, rbx
    mov ecx, BSL_TEXT | BSL_FIND
    call buf_slot
    pop rbx
    leave
    ret
END_FUNC sym_lp_index

;; ============================================================================
;; sym_lp_free_index(Comp *c, uint32_t scope, PyStrObject *name) -> eax = slot or -1
;; Like sym_lp_index, but scans only the freevars tail (starting at
;; nlocals + ncells).  Needed when a class body holds BOTH a synthetic
;; __class__ cell (slot 0) and a free __class__ from an enclosing class (slot 1).
;; ============================================================================
global sym_lp_free_index
DEF_FUNC sym_lp_free_index, 8
    push rbx
    push r12
    push r13
    mov rbx, rdx
    call sym_at
    mov r12, rax
    mov r13d, [r12 + Scope.nlocals]
    add r13d, [r12 + Scope.ncells]
.scan:
    cmp r13, [r12 + Scope.localsplus + Buf.len]
    jae .none
    mov rax, [r12 + Scope.localsplus + Buf.data]
    mov rdi, [rax + r13*8]
    mov rsi, rbx
    call sym_str_eq
    test eax, eax
    jnz .found
    inc r13
    jmp .scan
.found:
    mov eax, r13d
    jmp .ret
.none:
    mov eax, -1
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sym_lp_free_index
