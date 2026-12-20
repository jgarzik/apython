; pyo/genericalias.asm - types.GenericAlias: `list[int]` as an object (PEP 585)
;
; Companion to pyo/descriptors.asm and pyo/uniontype.asm: implements
; GenericAlias (`list[int]`), reached through __class_getitem__ and nb_or.
;
; union_type stays behind, because it is spelt in the same table block as the
; descriptor types; it borrows generic_alias_dealloc and the two are the same
; two-field record, which is why that one is exported.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

; --- what descriptors.asm keeps ---
extern dict_get_mro
extern ga_name_str
extern generic_alias_as_number

; --- the rest of the tree ---
extern builtin_sub_alloc
extern str_data_cmp
extern bool_false
extern bool_true
extern dict_get
extern ellipsis_singleton
extern exc_TypeError_type
extern none_type
extern obj_decref
extern obj_hash
extern obj_incref
extern str_from_cstr_heap
extern obj_getattr_opt
extern obj_repr
extern obj_richcompare_bool
extern set_exception
extern str_from_cstr
extern str_new_heap
extern str_type
extern tuple_new
extern type_is_subtype
extern list_new
extern list_append
extern list_type
extern obj_call_n
extern rbt_append_cstr
extern mapping_getitem_opt
extern tuple_type
extern type_type

section .text

;; ============================================================================
;; types.GenericAlias -- what `list[int]` evaluates to (PEP 585).
;;
;; _collections_abc does `GenericAlias = type(list[int])` at import time, and
;; every stdlib module carrying annotations reaches it eventually.  It is a
;; two-field record: the origin type and the argument.  It is callable, so
;; `list[int]()` still builds a list.
;;
;; generic_alias_new(rdi = origin type, rsi = the argument) -> rax = the alias,
;;   a new reference, or 0 with the exception pending
;; ============================================================================
DEF_FUNC generic_alias_new
    mov rdx, rsi                ; the argument
    mov rsi, rdi                ; origin
    lea rdi, [rel generic_alias_type]
    call generic_alias_new_for
    leave
    ret
END_FUNC generic_alias_new

;; ============================================================================
;; generic_alias_new_for(rdi = cls, rsi = origin, rdx = the argument Value)
;;   -> rax = a new alias of class `cls`, or 0 with the exception pending
;;
;; The same record, built as a SUBCLASS.  `_CallableGenericAlias(GenericAlias)`
;; in _collections_abc calls `super().__new__(cls, origin, args)` and the
;; object that comes back has to be a _CallableGenericAlias, or its own
;; __repr__ and __getitem__ are never reached and `collections.abc.Callable`
;; reprs as a plain alias.
;;
;; A subclass's tp_basicsize is at least ours -- __slots__ = () keeps it equal,
;; a subclass without __slots__ adds a dict word -- so the tail past our three
;; fields is zeroed here rather than assumed.
;; ============================================================================
DEF_FUNC generic_alias_new_for
    push rbx
    push r12
    push r13
    push r14
    mov r13, rdi                ; cls
    mov rbx, rsi                ; origin
    mov r12, rdx                ; args
    ; Normalize non-tuple args to a 1-element tuple so GenericAlias(list, int)
    ; and GenericAlias(list, (int,)) share identical ga_args, hash, and eq.
    xor r14d, r14d              ; r14 = 1 if we allocated a wrapper tuple
    test r12, r12
    jz .gan_args_ready
    V_TEST_PTR r12, rax
    ja .gan_wrap_arg
    IS_OBJ_TYPE r12, tuple_type
    je .gan_args_ready
.gan_wrap_arg:
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .gan_oom
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], r12
    INCREF_V r12, rdx
    mov r12, rax                ; owned 1-tuple
    mov r14d, 1
.gan_args_ready:
    mov rdi, r13
    call builtin_sub_alloc
    test rax, rax
    jz .gan_oom_drop
    mov [rax + PyGenericAliasObject.ga_origin], rbx
    mov [rax + PyGenericAliasObject.ga_args], r12
    mov qword [rax + PyGenericAliasObject.ga_starred], 0
    push rax
    test rbx, rbx
    jz .gan_no_orig_inc
    INCREF_V rbx, rcx           ; any object at all: GenericAlias(5, int)
.gan_no_orig_inc:
    ; Transfer ownership if we allocated the wrapper tuple; else INCREF
    test r14d, r14d
    jnz .gan_args_owned
    mov rax, r12
    INCREF_V rax, rcx
.gan_args_owned:
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.gan_oom_drop:
    test r14d, r14d
    jz .gan_oom
    mov rdi, r12
    call obj_decref
.gan_oom:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC generic_alias_new_for

;; ============================================================================
;; generic_alias_dealloc(rdi = the alias) -> nothing; the object is freed
;;
;; union_type borrows this: a union is the same two-field record, so the two
;; release the same two fields.  It is why this one is exported.
;; ============================================================================
global generic_alias_dealloc
DEF_FUNC generic_alias_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    extern gc_untrack
    call gc_untrack
    mov rdi, rbx
    call generic_alias_clear
    mov rdi, rbx
    extern gc_dealloc
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC generic_alias_dealloc

;; ============================================================================
;; generic_alias_clear(rdi = the alias) -> nothing; both fields released
;;
;; With generic_alias_traverse, what frees a class that names itself in its
;; own annotations: `class C: x: list[C]`.  union_type shares the pair.
;; ============================================================================
global generic_alias_clear
DEF_FUNC generic_alias_clear, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    xor eax, eax
    xchg rax, [rbx + PyGenericAliasObject.ga_origin]
    XDECREF_V rax, rcx
    xor eax, eax
    xchg rax, [rbx + PyGenericAliasObject.ga_args]
    XDECREF_V rax, rcx
    pop rbx
    leave
    ret
END_FUNC generic_alias_clear

;; generic_alias_traverse(rdi = the alias, r14 = visit callback) -> nothing
global generic_alias_traverse
DEF_FUNC generic_alias_traverse, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyGenericAliasObject.ga_origin]
    VISIT_V rax, rcx
    mov rax, [rbx + PyGenericAliasObject.ga_args]
    VISIT_V rax, rcx
    mov rdi, rbx
    mov esi, PyGenericAliasObject_size
    extern gc_visit_subclass
    call gc_visit_subclass
    pop rbx
    leave
    ret
END_FUNC generic_alias_traverse

;; ============================================================================
;; generic_alias_construct(rdi = type, rsi = args, rdx = nargs)
;;   -> rax = a new GenericAlias, rdx = heap ptr
;;
;; tp_new for generic_alias_type: types.GenericAlias(origin, args).
;;
;; The type had no constructor, so `GenericAlias(list, str)` fell through to
;; the ordinary class-construction path: it allocated a GC-headed block, left
;; ga_origin and ga_args holding whatever was there, and then freed it with
;; this type's tp_dealloc -- a plain free at the object address rather than at
;; the GC head, which glibc reports as a double free.  os.PathLike is written
;; `__class_getitem__ = classmethod(GenericAlias)`, so `os.PathLike[str]` was
;; the crash; importlib.resources is one line of it.
;; ============================================================================
;; ============================================================================
;; generic_alias_iter(rdi = the alias) -> rax = _generic_alias_iterator
;;
;; PEP 646 compiles `*tuple[int, str]` by iterating the alias once to produce
;; a copy with __unpacked__ = True. Using a dedicated iterator type also lets
;; `ga_iter.__reduce__()` return `(iter, (unstarred,))`, which makes pickling
;; and copying starred aliases (`*tuple[int, ...]`) non-recursive, matching
;; CPython's `_Py_GenericAliasIterType`.
;; ============================================================================
GAITER_OBJ  equ PyObject_size           ; offset 24: PyGenericAliasObject* (or 0 if exhausted)
GAITER_SIZE equ PyObject_size + 8       ; 32 bytes

DEF_FUNC generic_alias_iter, 16         ; + 0 pushes = 16, 16-aligned
    push rbx
    sub rsp, 8
    mov rbx, rdi
    mov edi, GAITER_SIZE
    lea rsi, [rel ga_iter_type]
    extern gc_alloc
    call gc_alloc
    test rax, rax
    jz .gai_fail
    mov [rax + GAITER_OBJ], rbx
    INCREF rbx
    mov rbx, rax
    mov rdi, rax
    extern gc_track
    call gc_track
    mov rax, rbx
    add rsp, 8
    pop rbx
    leave
    ret
.gai_fail:
    add rsp, 8
    pop rbx
    xor eax, eax
    leave
    ret
END_FUNC generic_alias_iter

;; ============================================================================
;; ga_iter_dealloc(rdi = ga_iter) -> void
;; ============================================================================
DEF_FUNC_LOCAL ga_iter_dealloc, 8
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, [rbx + GAITER_OBJ]
    test rdi, rdi
    jz .done
    mov qword [rbx + GAITER_OBJ], 0
    call obj_decref
.done:
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC ga_iter_dealloc

;; ============================================================================
;; ga_iter_traverse(rdi = ga_iter, r14 = visit callback) -> void
;; ============================================================================
DEF_FUNC_LOCAL ga_iter_traverse
    mov rdi, [rdi + GAITER_OBJ]
    VISIT_PTR rdi
    leave
    ret
END_FUNC ga_iter_traverse

;; ============================================================================
;; ga_iter_clear(rdi = ga_iter) -> int
;; ============================================================================
DEF_FUNC_LOCAL ga_iter_clear
    mov rax, [rdi + GAITER_OBJ]
    test rax, rax
    jz .done
    mov qword [rdi + GAITER_OBJ], 0
    mov rdi, rax
    call obj_decref
.done:
    xor eax, eax
    leave
    ret
END_FUNC ga_iter_clear

;; ============================================================================
;; ga_iter_tp_iter(rdi = ga_iter) -> self (owned)
;; ============================================================================
DEF_FUNC_LOCAL ga_iter_tp_iter
    INCREF rdi
    mov rax, rdi
    leave
    ret
END_FUNC ga_iter_tp_iter

;; ============================================================================
;; ga_iter_iternext(rdi = ga_iter) -> starred GenericAlias Value or 0
;; ============================================================================
DEF_FUNC_LOCAL ga_iter_iternext, 8
    push rbx
    mov rbx, rdi
    mov rax, [rbx + GAITER_OBJ]
    test rax, rax
    jz .exhausted
    mov qword [rbx + GAITER_OBJ], 0
    push rax
    sub rsp, 8
    mov rdi, [rax + PyObject.ob_type]
    mov rsi, [rax + PyGenericAliasObject.ga_origin]
    mov rdx, [rax + PyGenericAliasObject.ga_args]
    call generic_alias_new_for
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref
    test rbx, rbx
    jz .fail
    mov qword [rbx + PyGenericAliasObject.ga_starred], 1
    mov rax, rbx
    pop rbx
    leave
    ret
.exhausted:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC ga_iter_iternext

;; ============================================================================
;; generic_alias_method_iter(rdi = args, rsi = nargs) -> _generic_alias_iterator
;; ============================================================================
global generic_alias_method_iter
DEF_FUNC generic_alias_method_iter
    NO_KEYWORDS_RET "__iter__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call generic_alias_iter
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC generic_alias_method_iter

;; ============================================================================
;; ga_iter_method_iter(rdi = args, rsi = nargs) -> self
;; ============================================================================
global ga_iter_method_iter
DEF_FUNC ga_iter_method_iter
    NO_KEYWORDS_RET "__iter__() takes no keyword arguments", .fail
    mov rax, [rdi]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC ga_iter_method_iter

;; ============================================================================
;; ga_iter_method_next(rdi = args, rsi = nargs) -> next Value or StopIteration
;; ============================================================================
global ga_iter_method_next
DEF_FUNC ga_iter_method_next
    NO_KEYWORDS_RET "__next__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call ga_iter_iternext               ; err: StopIteration raised on 0 when no exc pending
    test rax, rax
    jnz .ok
    ERR_PENDING .fail
    extern exc_StopIteration_type
    FAIL exc_StopIteration_type, "", .fail
.ok:
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC ga_iter_method_next

;; ============================================================================
;; ga_iter_reduce(rdi = args, rsi = nargs) -> (iter, (unstarred_ga,)) or (iter, ((),))
;; ============================================================================
GAIR_SELF  equ 8
GAIR_ITEM  equ 16
GAIR_ARGS  equ 24
GAIR_ITER  equ 32
GAIR_FRAME equ 48                       ; + 0 pushes = 48, 16-aligned
global ga_iter_reduce
DEF_FUNC ga_iter_reduce, GAIR_FRAME
    NO_KEYWORDS_RET "__reduce__() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - GAIR_SELF], rax
    ; Look up builtins.iter BEFORE inspecting GAITER_OBJ so a mutating
    ; builtins lookup that exhausts this iterator is reflected in the result.
    extern ir_iter_builtin
    call ir_iter_builtin
    test rax, rax
    jz .fail
    mov [rbp - GAIR_ITER], rax
    mov rax, [rbp - GAIR_SELF]
    mov rcx, [rax + GAITER_OBJ]
    test rcx, rcx
    jz .empty
    ; If ga_starred is set, build an unstarred copy so pickling terminates.
    cmp qword [rcx + PyGenericAliasObject.ga_starred], 0
    je .use_direct
    mov rdi, [rcx + PyObject.ob_type]
    mov rsi, [rcx + PyGenericAliasObject.ga_origin]
    mov rdx, [rcx + PyGenericAliasObject.ga_args]
    call generic_alias_new_for
    test rax, rax
    jz .fail_iter
    mov [rbp - GAIR_ITEM], rax
    jmp .pack
.use_direct:
    INCREF rcx
    mov [rbp - GAIR_ITEM], rcx
    jmp .pack
.empty:
    xor edi, edi
    call tuple_new
    test rax, rax
    jz .fail_iter
    mov [rbp - GAIR_ITEM], rax
.pack:
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .fail_item
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - GAIR_ITEM]
    mov [rcx], rdx                      ; transfers ownership
    mov [rbp - GAIR_ARGS], rax
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail_args
    mov rdx, rax
    mov rcx, [rbp - GAIR_ITER]          ; owned Value from ir_iter_builtin; transfer ownership
    mov qword [rbp - GAIR_ITER], 0
    mov r8, [rdx + PyTupleObject.ob_item]
    mov [r8], rcx
    mov r9, [rbp - GAIR_ARGS]
    mov [r8 + 8], r9                    ; transfers ownership
    mov rax, rdx
    leave
    ret
.fail_args:
    mov rdi, [rbp - GAIR_ARGS]
    call obj_decref
    jmp .fail_iter
.fail_item:
    mov rdi, [rbp - GAIR_ITEM]
    call obj_decref
.fail_iter:
    mov rdi, [rbp - GAIR_ITER]
    XDECREF_V rdi, rcx
.fail:
    xor eax, eax
    leave
    ret
END_FUNC ga_iter_reduce

;; ============================================================================
;; generic_alias_construct(rdi = type, rsi = args, rdx = nargs) -> Value
;;
;; tp_new: `types.GenericAlias(list, int)` spelt out, which is what
;; _collections_abc and typing both do rather than subscripting.
;; Fails: 0
;; ============================================================================
DEF_FUNC generic_alias_construct
    cmp rdx, 2
    jne .gac_error
    ; rdi is the class to build, and it is not always ours: a subclass
    ; reaching super().__new__(cls, ...) has to get an instance of ITSELF, or
    ; its own __repr__ and __getitem__ are never found.
    mov rcx, [rsi + ARG1]          ; the argument, whatever it is
    mov rsi, [rsi]              ; the origin
    mov rdx, rcx
    call generic_alias_new_for
    test rax, rax
    jz .gac_failed
    leave
    ret
.gac_error:
    SET_EXC exc_TypeError_type, "GenericAlias expected 2 arguments"
.gac_failed:
    RET_NULL
    leave
    ret
END_FUNC generic_alias_construct

;; ============================================================================
;; generic_alias_method_new(args, nargs) -> Value    -- types.GenericAlias.__new__
;;
;; The constructor lives in tp_new and the type had no tp_dict at all, so
;; `super().__new__(cls, ...)` in a subclass walked past it to object.__new__
;; and was refused.  `_CallableGenericAlias` in _collections_abc is written
;; exactly that way, which made `collections.abc.Callable[[int], int]` a
;; TypeError outright.
;; ============================================================================
extern new_from_slot
DEF_FUNC generic_alias_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel generic_alias_type]
    call new_from_slot          ; err: its 0 is this __new__'s own
    leave
    ret
END_FUNC generic_alias_method_new

;; ============================================================================
;; generic_alias_class_getitem(rdi = args, rsi = nargs) -> Value: the alias
;;
;; The builtin registered as __class_getitem__ on each container type.
;; args[0] = cls, args[1] = the subscript.
;; Fails: 0
;; ============================================================================
DEF_FUNC generic_alias_class_getitem
    cmp rsi, 2
    jne .gacg_bad
    mov rax, [rdi + ARG1]
    mov rdi, [rdi]
    mov rsi, rax
    call generic_alias_new
    leave
    ret
.gacg_bad:
    SET_EXC exc_TypeError_type, "__class_getitem__() takes exactly one argument"
    leave
    ret
END_FUNC generic_alias_class_getitem

;; ============================================================================
;; generic_alias_method_or(args = (self, other), nargs) -> a UnionType, or
;;   NotImplemented
;;
;; `list[int] | None` was answered by the nb_or slot alone, and a slot is not
;; inherited by a Python subclass the way a dict entry is -- so
;; collections.abc's _CallableGenericAlias, a GenericAlias subclass, could not
;; be or'ed: `Callable[[Any], None] | None` in pluggy, which pytest imports
;; first thing, was a TypeError.  Published by name, they are inherited.
;; Fails: 0
;; ============================================================================
global generic_alias_method_or
DEF_FUNC generic_alias_method_or
    cmp rsi, 2
    jne .gado_bad
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    leave
    jmp gad_or_common
.gado_bad:
    SET_EXC exc_TypeError_type, "__or__() takes exactly one argument"
    leave
    ret
END_FUNC generic_alias_method_or

;; ============================================================================
;; generic_alias_method_ror(args = (self, other), nargs) -> other | self
;; Fails: 0
;; ============================================================================
global generic_alias_method_ror
DEF_FUNC generic_alias_method_ror
    cmp rsi, 2
    jne .gadr_bad
    mov rax, [rdi]
    mov rdi, [rdi + ARG1]
    mov rsi, rax
    leave
    jmp gad_or_common
.gadr_bad:
    SET_EXC exc_TypeError_type, "__ror__() takes exactly one argument"
    leave
    ret
END_FUNC generic_alias_method_ror

;; ============================================================================
;; gad_or_common(rdi = left, rsi = right) -> a UnionType, or NotImplemented
;;
;; Tail-jumped into from the two above with their frames already gone.
;; ============================================================================
DEF_FUNC_LOCAL gad_or_common
    extern union_type_or
    call union_type_or
    ERR_PENDING .goc_fail
    test rax, rax
    jz .goc_ni
    leave
    ret
.goc_fail:
    xor eax, eax                ; a member's __eq__ raised
    leave
    ret
.goc_ni:
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
    leave
    ret
END_FUNC gad_or_common

;; ============================================================================
;; generic_alias_mro_entries(args = (self, bases), nargs) -> (origin,)
;;
;; PEP 560: `class C(list[int])` subclasses list.  __build_class__ asks each
;; base that is not a class what to put in its place, and an alias answers
;; with its origin -- so `class D(dict["k", int])`, which setuptools'
;; pkg_resources declares at module scope, was "bases must be types".
;; Fails: 0
;; ============================================================================
global generic_alias_mro_entries
DEF_FUNC generic_alias_mro_entries
    cmp rsi, 2
    jne .game_bad
    mov rax, [rdi]
    push qword [rax + PyGenericAliasObject.ga_origin]
    sub rsp, 8
    mov edi, 1
    call tuple_new
    add rsp, 8
    pop rdi
    INCREF_V rdi, rcx
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], rdi
    leave
    ret
.game_bad:
    SET_EXC exc_TypeError_type, "__mro_entries__() takes exactly one argument"
    leave
    ret
END_FUNC generic_alias_mro_entries

;; ============================================================================
;; generic_alias_repr(rdi = the alias) -> rax = a PyStrObject*, or 0
;;
;; "list[int]" -- origin name, then the argument's repr.
;; ============================================================================
GAR_BUF   equ 264
GAR_SELF  equ 272
GAR_FRAME equ 296            ; + 5 pushes = 336, 16-aligned
DEF_FUNC generic_alias_repr, GAR_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - GAR_SELF], rdi
    lea rbx, [rbp - GAR_BUF]
    xor r13d, r13d

    ; An UNPACKED alias reprs with a leading star: `*tuple[int, str]` is what
    ; PEP 646 writes and what CPython prints back.
    cmp qword [rdi + PyGenericAliasObject.ga_starred], 0
    je .gar_no_star
    mov byte [rbx], '*'
    mov r13d, 1
.gar_no_star:

    mov rdi, [rdi + PyGenericAliasObject.ga_origin]
    test rdi, rdi
    jz .gar_open
    mov rsi, rbx
    mov rdx, r13
    call ga_emit_name
    test rax, rax
    js .gar_fail
    mov r13, rax

.gar_open:
    mov byte [rbx + r13], '['
    inc r13
    mov rdi, [rbp - GAR_SELF]
    mov rdi, [rdi + PyGenericAliasObject.ga_args]
    test rdi, rdi
    jz .gar_close
    ; A tuple argument prints comma-joined without its parentheses, and a
    ; type prints as its name: list[int], not list[<class 'int'>].
    V_TEST_PTR rdi, rax         ; classify before reading ob_type: the
    ja .gar_one                 ; argument may be a number
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    jne .gar_one
    mov r14, [rdi + PyTupleObject.ob_size]
    test r14, r14
    jnz .gar_tuple_nonempty
    ; Empty tuple args: list[()] prints as "list[()]"
    mov byte [rbx + r13], '('
    mov byte [rbx + r13 + 1], ')'
    add r13, 2
    jmp .gar_close
.gar_tuple_nonempty:
    mov r15, [rdi + PyTupleObject.ob_item]
    xor r12d, r12d
.gar_tuple_loop:
    cmp r12, r14
    jge .gar_close
    test r12, r12
    jz .gar_no_comma
    mov byte [rbx + r13], ','
    mov byte [rbx + r13 + 1], ' '
    add r13, 2
.gar_no_comma:
    mov rdi, [r15 + r12*8]
    mov rsi, rbx
    mov rdx, r13
    call ga_emit_name
    test rax, rax
    js .gar_fail
    mov r13, rax
    inc r12
    jmp .gar_tuple_loop

.gar_one:
    mov rsi, rbx
    mov rdx, r13
    call ga_emit_name
    test rax, rax
    js .gar_fail
    mov r13, rax
    jmp .gar_close

;; .gar_emit_one(rdi = a Value) -- append its display form to the buffer
.gar_emit_one:
    push r12
    push r14
    push r15
    ; ... shows as "...", which is what CPython's alias repr does even though
    ; repr(Ellipsis) is "Ellipsis"
    lea rax, [rel ellipsis_singleton]
    cmp rdi, rax
    jne .geo_not_ellipsis
    cmp r13, GAR_BUF - 8
    jae .geo_done
    mov byte [rbx + r13], '.'
    mov byte [rbx + r13 + 1], '.'
    mov byte [rbx + r13 + 2], '.'
    add r13, 3
    jmp .geo_done
.geo_not_ellipsis:
    ; a type shows as its (unqualified) name
    V_TEST_PTR rdi, rax
    ja .geo_repr
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .geo_repr
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .geo_repr
    call .gar_qualified
    jmp .geo_done

.geo_repr:
    call obj_repr               ; err: 0 checked below
    ERR_NULL .geo_done
    push rax
    mov r8, [rax + PyStrObject.ob_size]
    lea rsi, [rax + PyStrObject.data]
    xor ecx, ecx
.geo_repr_copy:
    cmp rcx, r8
    jge .geo_repr_done
    cmp r13, GAR_BUF - 8
    jae .geo_repr_done
    movzx eax, byte [rsi + rcx]
    mov [rbx + r13], al
    inc r13
    inc rcx
    jmp .geo_repr_copy
.geo_repr_done:
    pop rdi
    call obj_decref
.geo_done:
    pop r15
    pop r14
    pop r12
    ret


;; .gar_qualified(rdi = a class) -- append "module.QualName" to rbx at r13.
;;
;; CPython writes an alias's origin and its type arguments the way it writes a
;; class in an annotation: qualified by module, with "builtins" left off, and
;; using __qualname__ so a nested class keeps its "Outer.Inner".  Only the
;; bare tp_name was written, which for a class built by a metaclass of its own
;; -- every ABC, and os.PathLike is one -- was not reached at all, because the
;; test for "is this a class?" was a comparison against the two metatypes this
;; tree ships rather than TYPE_FLAG_METATYPE.
.gar_qualified:
    push r12
    push r14
    push r15
    mov r12, rdi                    ; the class
    mov r14, [rdi + PyTypeObject.tp_dict]

    ; --- the module, unless it is "builtins" ---
    test r14, r14
    jz .gq_module_from_name
    CSTRING rdi, "__module__"
    call str_from_cstr
    mov r15, rax
    mov rsi, rax
    mov rdi, r14
    call dict_get_mro
    xchg r15, rax               ; the name was built for this one lookup and
    mov rdi, rax                ; was never released: two strings per class
    call obj_decref             ; named, on every repr of an alias
    mov rax, r15
    V_TEST_PTR rax, rdx
    ja .gq_module_from_name
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .gq_mod_drop_fallback
    lea rsi, [rax + PyStrObject.data]
    mov rdi, rsi
    CSTRING rsi, "builtins"
    push rdi
    call str_data_cmp
    pop rsi
    test eax, eax
    jz .gq_mod_drop_qual            ; "builtins" is left off
    call .gq_copy_cstr
    mov byte [rbx + r13], '.'
    inc r13
.gq_mod_drop_qual:
    mov rdi, r15
    call obj_decref
    jmp .gq_qualname
.gq_mod_drop_fallback:
    mov rdi, r15
    call obj_decref

.gq_module_from_name:
    ; A static type records no __module__; its tp_name carries the dotted
    ; prefix instead -- "types.GenericAlias" -- and everything else is a
    ; builtin, which prints unqualified either way.
    mov rsi, [r12 + PyTypeObject.tp_name]
    xor ecx, ecx
    xor r15, r15                    ; length of the prefix, 0 for none
.gq_scan:
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .gq_scanned
    cmp al, '.'
    jne .gq_scan_next
    lea r15, [rcx + 1]
.gq_scan_next:
    inc rcx
    jmp .gq_scan
.gq_scanned:
    test r15, r15
    jz .gq_qualname
    xor ecx, ecx
.gq_prefix:
    cmp rcx, r15
    jge .gq_qualname
    cmp r13, GAR_BUF - 8
    jae .gq_qualname
    movzx eax, byte [rsi + rcx]
    mov [rbx + r13], al
    inc r13
    inc rcx
    jmp .gq_prefix

.gq_qualname:
    test r14, r14
    jz .gq_from_tp_name
    CSTRING rdi, "__qualname__"
    call str_from_cstr
    mov r15, rax
    mov rsi, rax
    mov rdi, r14
    call dict_get_mro
    xchg r15, rax               ; the name was built for this one lookup and
    mov rdi, rax                ; was never released: two strings per class
    call obj_decref             ; named, on every repr of an alias
    mov rax, r15
    V_TEST_PTR rax, rdx
    ja .gq_from_tp_name
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .gq_qual_drop_fallback
    lea rsi, [rax + PyStrObject.data]
    call .gq_copy_cstr
    mov rdi, r15
    call obj_decref
    jmp .gq_done
.gq_qual_drop_fallback:
    mov rdi, r15
    call obj_decref

.gq_from_tp_name:
    ; The last dotted component: "types.GenericAlias" prints "GenericAlias",
    ; the prefix having gone in as the module above.
    mov rsi, [r12 + PyTypeObject.tp_name]
    mov rdi, rsi
    xor ecx, ecx
.gq_last_dot:
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .gq_tail
    cmp al, '.'
    jne .gq_dot_next
    lea rdi, [rsi + rcx + 1]
.gq_dot_next:
    inc rcx
    jmp .gq_last_dot
.gq_tail:
    mov rsi, rdi
    call .gq_copy_cstr
.gq_done:
    pop r15
    pop r14
    pop r12
    ret

;; .gq_copy_cstr(rsi = a NUL-terminated string) -- append it, bounded.
.gq_copy_cstr:
    movzx eax, byte [rsi]
    test al, al
    jz .gq_copied
    inc rsi
    cmp r13, GAR_BUF - 8
    jae .gq_copied
    mov [rbx + r13], al
    inc r13
    jmp .gq_copy_cstr
.gq_copied:
    ret

.gar_close:
    mov byte [rbx + r13], ']'
    inc r13
    mov rdi, rbx
    mov rsi, r13
    call str_new_heap
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.gar_fail:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC generic_alias_repr

;; ============================================================================
;; generic_alias_method_repr(rdi = args, rsi = nargs) -> str Value or 0
;; Registered in generic_alias_type.tp_dict so subclasses (such as
;; collections.abc._CallableGenericAlias) reach GenericAlias.__repr__ via
;; super().__repr__() instead of falling through to object.__repr__.
;; Fails: 0
;; ============================================================================
global generic_alias_method_repr
DEF_FUNC generic_alias_method_repr
    NO_KEYWORDS_RET "__repr__() takes no keyword arguments", .gadr_fail
    cmp rsi, 1
    jne .gadr_arity
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .gadr_type
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel generic_alias_type]
    cmp rcx, rdx
    je .gadr_go
    push rdi
    sub rsp, 8
    mov rdi, rcx
    mov rsi, rdx
    call type_is_subtype
    mov ecx, eax
    add rsp, 8
    pop rdi
    test ecx, ecx
    jz .gadr_type
.gadr_go:
    call generic_alias_repr
    leave
    ret
.gadr_arity:
    FAIL exc_TypeError_type, "__repr__() takes no arguments", .gadr_fail
.gadr_type:
    FAIL exc_TypeError_type, "descriptor '__repr__' for 'types.GenericAlias' objects doesn't apply to this object", .gadr_fail
.gadr_fail:
    RET_NULL
    leave
    ret
END_FUNC generic_alias_method_repr

;; ============================================================================
;; generic_alias_call(rdi = the alias, rsi = args, rdx = nargs) -> Value
;;
;; Calling an alias constructs the origin: list[int]() is a list, and sets
;; `result.__orig_class__ = self` (ignoring AttributeError / TypeError),
;; matching CPython's ga_call in Objects/genericaliasobject.c.
;; Fails: 0
;; ============================================================================
GAC_SELF  equ 8
GAC_RES   equ 16
GAC_NAME  equ 24
GAC_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC generic_alias_call, GAC_FRAME
    mov [rbp - GAC_SELF], rdi
    mov rax, [rdi + PyGenericAliasObject.ga_origin]
    mov rdi, rax
    V_TEST_PTR rax, rcx
    ja .gac_bad
    mov rcx, [rax + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_call]
    test rcx, rcx
    jz .gac_bad
    call rcx                    ; err: 0 propagated directly
    test rax, rax
    jz .gac_fail
    mov [rbp - GAC_RES], rax
    V_TEST_PTR rax, rcx
    ja .gac_done
    mov rcx, [rax + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_setattr]
    test rcx, rcx
    jz .gac_done
    CSTRING rdi, "__orig_class__"
    call str_from_cstr_heap
    test rax, rax
    jz .gac_done
    mov [rbp - GAC_NAME], rax
    mov rdi, [rbp - GAC_RES]
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_setattr]
    mov rsi, rax
    mov rdx, [rbp - GAC_SELF]
    call rcx                    ; err: -1 handled below
    push rax
    sub rsp, 8
    mov rdi, [rbp - GAC_NAME]
    call obj_decref
    add rsp, 8
    pop rax
    test eax, eax
    jz .gac_done
    ; Ignore AttributeError and TypeError (CPython ga_call semantics);
    ; propagate any other exception.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .gac_done
    mov rdi, [rax + PyObject.ob_type]
    extern exc_AttributeError_type
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jnz .gac_clear_exc
    mov rax, [gs:ThreadState.current_exception]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_TypeError_type]
    call type_is_subtype
    test eax, eax
    jnz .gac_clear_exc
    mov rdi, [rbp - GAC_RES]
    call obj_decref
    RET_NULL
    leave
    ret
.gac_clear_exc:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.gac_done:
    mov rax, [rbp - GAC_RES]
    leave
    ret
.gac_bad:
    mov rsi, [rbp - GAC_SELF]
    mov rsi, [rsi + PyGenericAliasObject.ga_origin]
    CSTRING rdi, `'\x01' object is not callable`
    extern set_type_error_with_name
    call set_type_error_with_name
.gac_fail:
    RET_NULL
    leave
    ret
END_FUNC generic_alias_call

;; ============================================================================
;; generic_alias_getattr(rdi = the alias, rsi = name str) -> Value, or 0
;;
;; __origin__ and __args__, the two fields typing reads off an alias.
;; ============================================================================
GAG_NAME  equ 8
GAG_FRAME equ 24            ; + 1 push = 32, 16-aligned

DEF_FUNC generic_alias_getattr, GAG_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - GAG_NAME], rsi
    ; Honor object.__getattribute__(ga, name): bypass origin proxying so
    ; lookups read GenericAlias's own type dict (e.g. __doc__ for pydoc).
    cmp rdi, [gs:ThreadState.instance_getattr_skip]
    jne .gag_no_skip
    mov qword [gs:ThreadState.instance_getattr_skip], 0
    xor eax, eax
    pop rbx
    leave
    ret
.gag_no_skip:
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__origin__"
    call str_data_cmp
    test eax, eax
    jz .gag_origin

    ; __args__ is always a tuple, even for a single argument, matching CPython
    ; and typing.get_args().
    mov rdi, [rbp - GAG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__args__"
    call str_data_cmp
    test eax, eax
    jz .gag_args

    ; typing walks __parameters__ to find the TypeVars an alias is still
    ; generic over.  It is the TypeVars among the arguments, in first-seen
    ; order, and it answered nothing at all -- so list[T].__parameters__ was
    ; an AttributeError where CPython says (~T,).
    mov rdi, [rbp - GAG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__parameters__"
    call str_data_cmp
    test eax, eax
    jz .gag_parameters

    ; PEP 646 asks whether an alias is the unpacked form, and typing reads it
    ; by name.
    mov rdi, [rbp - GAG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__unpacked__"
    call str_data_cmp
    test eax, eax
    je .gag_unpacked

    mov rdi, [rbp - GAG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "__typing_unpacked_tuple_args__"
    call str_data_cmp
    test eax, eax
    je .gag_unpacked_tuple_args

    ; Matching CPython's ga_getattro: proxy to ga_origin FIRST unless the name
    ; is in _ATTR_EXCEPTIONS (which includes __origin__, __args__, __parameters__,
    ; __mro_entries__, __reduce__, __reduce_ex__, __copy__, __deepcopy__, __or__,
    ; __ror__, __dir__, __class__, __bases__, __dict__, __weakref__, etc.).
    ; If in _ATTR_EXCEPTIONS or absent on ga_origin, return NULL so
    ; obj_getattr_raw / op_load_attr falls back to GenericAlias's own MRO.
.gag_proxy_check:
    mov rdi, [rbp - GAG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    call ga_is_attr_exception
    test eax, eax
    jnz .gag_missing
    mov rdi, [rbx + PyGenericAliasObject.ga_origin]
    test rdi, rdi
    jz .gag_missing
    mov rsi, [rbp - GAG_NAME]
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    test rax, rax
    jz .gag_missing
    pop rbx
    leave
    ret

.gag_unpacked_tuple_args:
    cmp qword [rbx + PyGenericAliasObject.ga_starred], 0
    je .gag_uta_none
    mov rax, [rbx + PyGenericAliasObject.ga_origin]
    IS_TYPE rax, tuple_type
    jne .gag_uta_none
    jmp .gag_args
.gag_uta_none:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret

.gag_unpacked:
    cmp qword [rbx + PyGenericAliasObject.ga_starred], 0
    je .gag_not_unpacked
    lea rax, [rel bool_true]
    jmp .gag_bool
.gag_not_unpacked:
    lea rax, [rel bool_false]
.gag_bool:
    INCREF rax
    pop rbx
    leave
    ret

.gag_parameters:
    ; Built each time rather than cached: CPython caches it on the object and
    ; the field would have to be traversed by the collector, and nothing here
    ; asks for it in a loop.  A TypeVar is anything with a __typing_subst__,
    ; which is how typing itself recognises one.
    mov rdi, rbx
    call generic_alias_parameters
    test rax, rax
    jz .gag_missing
    pop rbx
    leave
    ret

.gag_args:

    mov rax, [rbx + PyGenericAliasObject.ga_args]
    test rax, rax
    jz .gag_empty_args
    V_TEST_PTR rax, rcx
    ja .gag_wrap_args
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .gag_wrap_args
    mov rdi, rax
    call obj_incref
    mov rax, [rbx + PyGenericAliasObject.ga_args]
    pop rbx
    leave
    ret
.gag_wrap_args:
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .gag_missing
    mov rcx, [rbx + PyGenericAliasObject.ga_args]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx
    push rax
    mov rax, rcx
    INCREF_V rax, rcx
    pop rax
    pop rbx
    leave
    ret
.gag_empty_args:
    xor edi, edi
    call tuple_new
    pop rbx
    leave
    ret

.gag_missing:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.gag_origin:
    mov rax, [rbx + PyGenericAliasObject.ga_origin]
    INCREF_V rax, rcx
    pop rbx
    leave
    ret
END_FUNC generic_alias_getattr

;; ============================================================================
;; generic_alias_parameters(rdi = a generic alias) -> rax = a tuple, owned,
;;   or 0
;;
;; The TypeVars among the alias's arguments, in first-seen order and without
;; repeats -- which is what typing walks to find what an alias is still
;; generic over.  `list[T].__parameters__` was an AttributeError; CPython
;; answers (~T,).
;;
;; A TypeVar is recognised the way typing itself recognises one: by having a
;; __typing_subst__.  That keeps this from naming lib/_typing.py's classes,
;; so a TypeVar from a real typing module counts too.
;; ============================================================================
GAP_SELF  equ 8
GAP_OUT   equ 16
GAP_N     equ 24
GAP_RES   equ 32            ; the trimmed tuple, across the old one's release
GAP_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC generic_alias_parameters, GAP_FRAME
    push rbx
    push r12
    mov [rbp - GAP_SELF], rdi
    mov qword [rbp - GAP_N], 0

    ; The arguments, always as a tuple: ga_args holds the bare object when the
    ; subscript was one thing.
    mov rbx, [rdi + PyGenericAliasObject.ga_args]
    test rbx, rbx
    jz .gap_empty
    V_TEST_PTR rbx, rcx
    ja .gap_single
    lea rcx, [rel tuple_type]
    cmp [rbx + PyObject.ob_type], rcx
    jne .gap_single
    mov r12, [rbx + PyTupleObject.ob_size]
    jmp .gap_have_n
.gap_single:
    mov r12d, 1
.gap_have_n:

    ; One pass to count, one to fill: a tuple cannot grow.  The counting pass
    ; runs with no output tuple, and gap_already then has nothing to dedup
    ; against -- so it walks the arguments it has already passed instead.
    ; That cannot see a TypeVar contributed by a NESTED alias, so the count
    ; may come out high; the fill pass dedups properly and the tuple is
    ; trimmed to what it actually wrote.
    xor eax, eax
    mov [rbp - GAP_OUT], rax
    call gap_collect             ; counts into GAP_N
    mov rdi, [rbp - GAP_N]
    call tuple_new
    test rax, rax
    jz .gap_fail
    mov [rbp - GAP_OUT], rax
    mov qword [rbp - GAP_N], 0
    call gap_collect             ; fills GAP_OUT
    ; Trim: the counting pass could not dedup across nested aliases, so the
    ; tuple may be longer than what was written.  The tail is NULL, and a
    ; tuple with a NULL in it is not a tuple anyone may see.
    mov rax, [rbp - GAP_OUT]
    mov rcx, [rbp - GAP_N]
    cmp rcx, [rax + PyTupleObject.ob_size]
    je .gap_exact
    mov rdi, rcx
    call tuple_new
    test rax, rax
    jz .gap_fail_out
    mov rdx, [rbp - GAP_OUT]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov r8, [rax + PyTupleObject.ob_item]
    xor ecx, ecx
.gap_trim:
    cmp rcx, [rbp - GAP_N]
    jge .gap_trimmed
    mov r9, [rdx + rcx*8]
    mov [r8 + rcx*8], r9
    mov rdi, r9
    push rax
    push rcx
    call obj_incref
    pop rcx
    pop rax
    inc rcx
    jmp .gap_trim
.gap_trimmed:
    mov [rbp - GAP_RES], rax
    mov rdi, [rbp - GAP_OUT]
    call obj_decref
    mov rax, [rbp - GAP_RES]
    pop r12
    pop rbx
    leave
    ret
.gap_exact:
    mov rax, [rbp - GAP_OUT]
    pop r12
    pop rbx
    leave
    ret
.gap_fail_out:
    mov rdi, [rbp - GAP_OUT]
    call obj_decref
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.gap_empty:
    xor edi, edi
    call tuple_new
    pop r12
    pop rbx
    leave
    ret
.gap_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC generic_alias_parameters

;; ============================================================================
;; generic_alias_subscript(rdi = the alias, rsi = the key Value) -> Value
;;
;; mp_subscript: PEP 585's parameter substitution, `list[T][int]` -> `list[int]`.
;;
;; The type carried no tp_as_mapping at all, so an alias that was still
;; generic could not be filled in: `list[T][int]` said "'types.GenericAlias'
;; object is not subscriptable", and so did every `C[T][int]` for a
;; Generic subclass, since typing builds those on this.  It was the largest
;; single cause of failure in CPython's own test_typing.
;;
;; CPython's _Py_subs_parameters, with its three arms per argument: a TypeVar
;; is substituted through its own __typing_subst__, a nested alias that is
;; still generic is subscripted with the items ITS parameters ask for, and
;; anything else is carried over.
;; ============================================================================
GAS_SELF   equ 8
GAS_KEY    equ 16
GAS_PARAMS equ 24           ; __parameters__, owned
GAS_ITEMS  equ 32           ; the key as a tuple, owned
GAS_ARGS   equ 40           ; self's arguments as a tuple, owned
GAS_NEW    equ 48           ; the list being built, owned
GAS_I      equ 56
GAS_UNPACK equ 64           ; whether current arg is an unpacked TypeVarTuple
GAS_FRAME  equ 80           ; + 2 pushes = 96, 16-aligned

DEF_FUNC generic_alias_subscript, GAS_FRAME
    push rbx
    push r12
    mov [rbp - GAS_SELF], rdi
    mov [rbp - GAS_KEY], rsi
    xor eax, eax
    mov [rbp - GAS_PARAMS], rax
    mov [rbp - GAS_ITEMS], rax
    mov [rbp - GAS_ARGS], rax
    mov [rbp - GAS_NEW], rax

    call generic_alias_parameters
    test rax, rax
    jz .gas_fail
    mov [rbp - GAS_PARAMS], rax
    cmp qword [rax + PyTupleObject.ob_size], 0
    je .gas_no_params

    ; The key as a tuple, with any *tuple[...] / Unpack[Tuple[...]] spliced in
    ; (matching CPython's _unpack_args).
    mov rbx, [rbp - GAS_KEY]
    call gas_as_tuple
    test rax, rax
    jz .gas_fail
    mov [rbp - GAS_ITEMS], rax
    mov rdi, rax
    call gas_unpack_args
    test rax, rax
    jz .gas_fail
    push rax
    sub rsp, 8
    mov rdi, [rbp - GAS_ITEMS]
    call obj_decref
    add rsp, 8
    pop rax
    mov [rbp - GAS_ITEMS], rax

    ; Let any variadic/ParamSpec parameter prepare/pack the argument tuple via
    ; param.__typing_prepare_subst__(self, items).
    mov qword [rbp - GAS_I], 0
.gas_prep_loop:
    mov rax, [rbp - GAS_PARAMS]
    mov rcx, [rbp - GAS_I]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .gas_prep_done
    mov rax, [rax + PyTupleObject.ob_item]
    mov rbx, [rax + rcx*8]
    V_TEST_PTR rbx, rdx
    ja .gas_prep_next
    mov rdi, rbx
    CSTRING rsi, "__typing_prepare_subst__"
    call gap_has_attr
    test eax, eax
    jz .gas_prep_next
    mov rdi, rbx
    CSTRING rsi, "__typing_prepare_subst__"
    mov rdx, [rbp - GAS_SELF]
    mov rcx, [rbp - GAS_ITEMS]
    call gas_call_2
    test rax, rax
    jz .gas_fail
    ; Ensure prepared result is a tuple (normalize via gas_as_tuple)
    push rax
    sub rsp, 8
    mov rbx, rax
    call gas_as_tuple
    mov r12, rax
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx
    test r12, r12
    jz .gas_fail
    mov rdi, [rbp - GAS_ITEMS]
    call obj_decref
    mov [rbp - GAS_ITEMS], r12
.gas_prep_next:
    inc qword [rbp - GAS_I]
    jmp .gas_prep_loop

.gas_prep_done:
    mov rax, [rbp - GAS_ITEMS]
    mov rcx, [rbp - GAS_PARAMS]
    mov rcx, [rcx + PyTupleObject.ob_size]
    cmp [rax + PyTupleObject.ob_size], rcx
    jl .gas_too_few
    jg .gas_too_many

    ; Our own arguments, as a tuple, the way __args__ reports them.
    mov rdi, [rbp - GAS_SELF]
    mov rbx, [rdi + PyGenericAliasObject.ga_args]
    call gas_as_tuple
    test rax, rax
    jz .gas_fail
    mov [rbp - GAS_ARGS], rax

    mov rdi, [rax + PyTupleObject.ob_size]
    call list_new
    test rax, rax
    jz .gas_fail
    mov [rbp - GAS_NEW], rax

    mov qword [rbp - GAS_I], 0
.gas_loop:
    mov rax, [rbp - GAS_ARGS]
    mov rcx, [rbp - GAS_I]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .gas_built
    mov rax, [rax + PyTupleObject.ob_item]
    mov rbx, [rax + rcx*8]              ; the argument, a Value
    mov qword [rbp - GAS_UNPACK], 0

    ; Non-pointer Values and class objects (type instances) are kept as-is.
    V_TEST_PTR rbx, rcx
    ja .gas_keep
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .gas_keep

    ; Check _is_unpacked_typevartuple(arg) before substitution so a tuple
    ; returned by Unpack[Ts][...] is spliced into GAS_NEW.
    mov rdi, rbx
    call gas_is_unpacked_tvt
    ERR_M1 .gas_fail
    mov [rbp - GAS_UNPACK], rax

    ; Arm one: a TypeVar/ParamSpec/TypeVarTuple with __typing_subst__.
    mov rdi, rbx
    CSTRING rsi, "__typing_subst__"
    call gap_has_attr
    test eax, eax
    jnz .gas_typevar

    ; Arm two: something still generic of its own -- a nested alias / Unpack[Ts].
    mov rdi, rbx
    CSTRING rsi, "__parameters__"
    call gap_has_attr
    test eax, eax
    jnz .gas_nested

.gas_keep:
    mov rdi, [rbp - GAS_NEW]
    mov rsi, rbx
    call list_append                    ; err: internal list cannot fail
    jmp .gas_next

.gas_typevar:
    ; items[params.index(arg)], handed to arg.__typing_subst__
    mov rdi, rbx
    mov rsi, [rbp - GAS_PARAMS]
    mov rdx, [rbp - GAS_ITEMS]
    call gas_item_for
    test rax, rax
    jz .gas_fail
    mov r12, rax                        ; the item, borrowed from GAS_ITEMS
    mov rdi, rbx
    CSTRING rsi, "__typing_subst__"
    mov rdx, r12
    call gas_call_1
    test rax, rax
    jz .gas_fail
    jmp .gas_store_res

.gas_nested:
    mov rdi, rbx
    mov rsi, [rbp - GAS_PARAMS]
    mov rdx, [rbp - GAS_ITEMS]
    call gas_subst_nested
    test rax, rax
    jz .gas_fail
.gas_store_res:
    ; rax = owned Value. If GAS_UNPACK != 0 and rax is a tuple, splice its items.
    cmp qword [rbp - GAS_UNPACK], 0
    je .gas_append_one
    V_TEST_PTR rax, rcx
    ja .gas_append_one
    IS_OBJ_TYPE rax, tuple_type
    jne .gas_append_one
    mov r12, rax                        ; owned tuple to splice
    xor ebx, ebx
.gas_splice_loop:
    cmp rbx, [r12 + PyTupleObject.ob_size]
    jge .gas_splice_done
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov rsi, [rcx + rbx*8]
    mov rdi, [rbp - GAS_NEW]
    call list_append                    ; err: internal list cannot fail
    inc rbx
    jmp .gas_splice_loop
.gas_splice_done:
    mov rdi, r12
    call obj_decref
    jmp .gas_next

.gas_append_one:
    push rax
    sub rsp, 8
    mov rdi, [rbp - GAS_NEW]
    mov rsi, rax
    call list_append                    ; err: internal list cannot fail
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx

.gas_next:
    inc qword [rbp - GAS_I]
    jmp .gas_loop

.gas_built:
    ; Convert GAS_NEW list to a tuple, then splice any *tuple[...] produced
    ; inside nested substitutions, and instantiate Py_TYPE(self)(origin, args).
    mov rdi, [rbp - GAS_NEW]
    call gas_list_to_tuple
    test rax, rax
    jz .gas_fail
    mov r12, rax
    mov rdi, r12
    call gas_unpack_args
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop r12
    test r12, r12
    jz .gas_fail

    mov rcx, [rbp - GAS_SELF]
    mov rdi, [rcx + PyObject.ob_type]
    mov rsi, [rcx + PyGenericAliasObject.ga_origin]
    mov rdx, r12
    call generic_alias_new_for
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .gas_fail
    mov rcx, [rbp - GAS_SELF]
    mov rdx, [rcx + PyGenericAliasObject.ga_starred]
    mov [rax + PyGenericAliasObject.ga_starred], rdx
    push rax
    sub rsp, 8
    call gas_release
    add rsp, 8
    pop rax
    pop r12
    pop rbx
    leave
    ret

.gas_fail:
    call gas_release
.gas_failed:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret

.gas_no_params:
    mov rdi, [rbp - GAS_SELF]
    CSTRING rsi, " is not a generic class"
    xor edx, edx
    jmp .gas_raise
.gas_too_few:
    mov rdi, [rbp - GAS_SELF]
    CSTRING rsi, "Too few arguments for "
    mov edx, 1
    jmp .gas_raise
.gas_too_many:
    mov rdi, [rbp - GAS_SELF]
    CSTRING rsi, "Too many arguments for "
    mov edx, 1
.gas_raise:
    push rdi
    push rsi
    push rdx
    sub rsp, 8
    call gas_release
    add rsp, 8
    pop rdx
    pop rsi
    pop rdi
    call gas_set_named
    jmp .gas_failed
END_FUNC generic_alias_subscript

;; ============================================================================
;; gas_set_named(rdi = the alias, rsi = message text cstr, edx = 0 suffix / 1 prefix)
;;   -> rax = 0, always, with a TypeError naming the alias pending
;;
;; CPython words all three refusals around the alias's own repr:
;;   "<repr> is not a generic class"
;;   "Too few arguments for <repr>"
;;   "Too many arguments for <repr>"
;; ============================================================================
GRN_TEXT   equ 8
GRN_REPR   equ 16
GRN_PREFIX equ 24
GRN_BUF    equ 216
GRN_FRAME  equ 224          ; + 0 pushes = 224, 16-aligned
DEF_FUNC_LOCAL gas_set_named, GRN_FRAME
    mov [rbp - GRN_TEXT], rsi
    mov [rbp - GRN_PREFIX], rdx
    call obj_repr               ; err: 0 checked below
    mov [rbp - GRN_REPR], rax
    lea rdi, [rbp - GRN_BUF]
    cmp qword [rbp - GRN_PREFIX], 0
    jne .grn_prefix_mode
    test rax, rax
    jz .grn_noname
    lea rsi, [rax + PyStrObject.data]
    call rbt_append_cstr
    jmp .grn_suffix
.grn_noname:
    CSTRING rsi, "the alias"
    call rbt_append_cstr
.grn_suffix:
    mov rdi, rax
    mov rsi, [rbp - GRN_TEXT]
    call rbt_append_cstr
    jmp .grn_drop
.grn_prefix_mode:
    mov rsi, [rbp - GRN_TEXT]
    call rbt_append_cstr
    mov rdi, rax
    mov rax, [rbp - GRN_REPR]
    test rax, rax
    jz .grn_pref_noname
    lea rsi, [rax + PyStrObject.data]
    call rbt_append_cstr
    jmp .grn_drop
.grn_pref_noname:
    CSTRING rsi, "the alias"
    call rbt_append_cstr
.grn_drop:
    mov rdi, [rbp - GRN_REPR]
    test rdi, rdi
    jz .grn_go
    call obj_decref
.grn_go:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - GRN_BUF]
    call set_exception
    leave
    ret
END_FUNC gas_set_named

;; ============================================================================
;; gas_release() -- drop the four owned temporaries in the caller's frame
;;
;; Only callable from generic_alias_subscript's frame.  -> nothing
;; ============================================================================
DEF_FUNC_BARE gas_release
    push rbx
    push r12
    sub rsp, 8                  ; entered by CALL, so rsp arrives 8 mod 16 and
                                ; an EVEN push list leaves obj_decref below
                                ; misaligned; the pad is what squares it
    mov ebx, GAS_PARAMS
.gasr_loop:
    mov rax, rbp
    sub rax, rbx
    mov rdi, [rax]
    test rdi, rdi
    jz .gasr_next
    mov qword [rax], 0
    mov r12, rbx
    call obj_decref
    mov rbx, r12
.gasr_next:
    add rbx, 8
    cmp rbx, GAS_NEW
    jle .gasr_loop
    add rsp, 8
    pop r12
    pop rbx
    ret
END_FUNC gas_release

;; ============================================================================
;; gas_as_tuple(rbx = a Value) -> rax = a tuple, OWNED, or 0
;;
;; The subscript and the argument list are both "a tuple, or the one thing
;; that would have been in it".  A tuple is handed back with a reference
;; taken, anything else is wrapped in a one-tuple, so the caller releases
;; exactly one thing either way.
;; ============================================================================
DEF_FUNC_BARE gas_as_tuple
    push rbx
    test rbx, rbx
    jz .gast_wrap
    V_TEST_PTR rbx, rcx
    ja .gast_wrap
    IS_OBJ_TYPE rbx, tuple_type
    jne .gast_wrap
    mov rdi, rbx
    call obj_incref
    mov rax, rbx
    pop rbx
    ret
.gast_wrap:
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .gast_out
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], rbx
    push rax
    mov rax, rbx
    INCREF_V rax, rcx
    pop rax
.gast_out:
    pop rbx
    ret
END_FUNC gas_as_tuple

;; ============================================================================
;; gas_item_for(rdi = a TypeVar, rsi = the __parameters__ tuple,
;;              rdx = the items tuple) -> rax = the item chosen for it,
;;   BORROWED from the items tuple, or 0 when the TypeVar is not among them
;;
;; The position of the TypeVar in __parameters__ chooses the item.  The two
;; tuples are ARGUMENTS rather than frame slots because a nested alias reaches
;; this through a function of its own: reading the caller's rbp worked only
;; for the direct call, and `list[list[T]][int]` failed with nothing pending.
;; ============================================================================
DEF_FUNC_BARE gas_item_for
    push rbx
    push r12
    mov r12, rdi
    mov rcx, [rsi + PyTupleObject.ob_size]
    mov rax, [rsi + PyTupleObject.ob_item]
    xor ebx, ebx
.gasi_loop:
    cmp rbx, rcx
    jge .gasi_missing
    cmp [rax + rbx*8], r12
    je .gasi_found
    inc rbx
    jmp .gasi_loop
.gasi_found:
    mov rax, [rdx + PyTupleObject.ob_item]
    mov rax, [rax + rbx*8]
    pop r12
    pop rbx
    ret
.gasi_missing:
    xor eax, eax
    pop r12
    pop rbx
    ret
END_FUNC gas_item_for

;; ============================================================================
;; gas_call_1(rdi = an object, rsi = a method name cstr, rdx = one argument
;;   Value) -> rax = the result Value, or 0 with the exception pending
;; ============================================================================
GC1_ARG   equ 8
GC1_FN    equ 16
; Saved across calls in frame slots (rather than individual stack pushes) so
; rsp stays 16-byte aligned for every call.
GC1_OBJ   equ 24
GC1_TMP   equ 32
GC1_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL gas_call_1, GC1_FRAME
    mov [rbp - GC1_ARG], rdx
    mov [rbp - GC1_OBJ], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - GC1_FN], rax
    mov rdi, [rbp - GC1_OBJ]
    test rax, rax
    jz .gc1_fail
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - GC1_TMP], rax
    mov rdi, [rbp - GC1_FN]
    call obj_decref
    mov rdi, [rbp - GC1_TMP]
    test rdi, rdi
    jz .gc1_fail
    mov [rbp - GC1_FN], rdi             ; the bound method, ours to release
    lea rsi, [rbp - GC1_ARG]
    mov edx, 1
    call obj_call_n             ; err: 0 goes to the caller as it stands
    mov [rbp - GC1_TMP], rax
    mov rdi, [rbp - GC1_FN]
    DECREF_V rdi, rcx
    mov rax, [rbp - GC1_TMP]
    leave
    ret
.gc1_fail:
    xor eax, eax
    leave
    ret
END_FUNC gas_call_1

;; ============================================================================
;; gas_call_2(rdi = obj, rsi = method name cstr, rdx = arg0, rcx = arg1)
;;   -> rax = result Value, or 0 with exception pending
;; ============================================================================
GC2_ARG0  equ 8
GC2_ARG1  equ 16
GC2_FN    equ 24
GC2_OBJ   equ 32
GC2_TMP   equ 40
GC2_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL gas_call_2, GC2_FRAME
    mov [rbp - GC2_OBJ], rdi
    mov [rbp - GC2_ARG0], rdx
    mov [rbp - GC2_ARG1], rcx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - GC2_FN], rax
    test rax, rax
    jz .gc2_fail
    mov rdi, [rbp - GC2_OBJ]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - GC2_TMP], rax
    mov rdi, [rbp - GC2_FN]
    call obj_decref
    mov rdi, [rbp - GC2_TMP]
    test rdi, rdi
    jz .gc2_fail
    mov [rbp - GC2_FN], rdi
    sub rsp, 16
    mov rax, [rbp - GC2_ARG0]
    mov [rsp], rax
    mov rax, [rbp - GC2_ARG1]
    mov [rsp + 8], rax
    mov rsi, rsp
    mov edx, 2
    call obj_call_n                     ; err: 0 propagated to caller
    add rsp, 16
    mov [rbp - GC2_TMP], rax
    mov rdi, [rbp - GC2_FN]
    DECREF_V rdi, rcx
    mov rax, [rbp - GC2_TMP]
    leave
    ret
.gc2_fail:
    xor eax, eax
    leave
    ret
END_FUNC gas_call_2

;; ============================================================================
;; gas_list_to_tuple(rdi = PyListObject*) -> rax = owned PyTupleObject*, or 0
;; ============================================================================
DEF_FUNC_LOCAL gas_list_to_tuple, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyListObject.ob_size]
    call tuple_new
    test rax, rax
    jz .fail
    mov rcx, [rbx + PyListObject.ob_size]
    mov rsi, [rbx + PyListObject.ob_item]
    mov rdi, [rax + PyTupleObject.ob_item]
    xor r8d, r8d
.loop:
    cmp r8, rcx
    jge .done
    mov rdx, [rsi + r8*8]
    mov [rdi + r8*8], rdx
    INCREF_V rdx, r9
    inc r8
    jmp .loop
.done:
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gas_list_to_tuple

;; ============================================================================
;; gas_is_unpacked_tvt(rdi = obj ptr) -> rax = 1, 0, or -1 on error
;; Checks getattr(obj, "__typing_is_unpacked_typevartuple__", False).
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL gas_is_unpacked_tvt, 8
    push rbx
    mov rbx, rdi
    ; Builtin/user types never carry __typing_is_unpacked_typevartuple__
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, type_type
    je .false
    mov rdi, rbx
    CSTRING rsi, "__typing_is_unpacked_typevartuple__"
    call gas_getattr                    ; err: 0 on missing; check ERR_PENDING
    test rax, rax
    jz .check_err
    push rax
    sub rsp, 8
    mov rdi, rax
    extern obj_is_true
    call obj_is_true                    ; err: -1 propagated directly
    mov rbx, rax
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
.check_err:
    ERR_PENDING .err
.false:
    xor eax, eax
    pop rbx
    leave
    ret
.err:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC gas_is_unpacked_tvt

;; ============================================================================
;; gas_unpack_args(rdi = PyTupleObject*) -> rax = new owned PyTupleObject* or 0
;; Implements CPython's _unpack_args: splices finite unpacked tuple args
;; (`__typing_unpacked_tuple_args__` tuples not ending with Ellipsis).
;; ============================================================================
GUA_IN    equ 8
GUA_LIST  equ 16
GUA_IDX   equ 24
GUA_SUB   equ 32
GUA_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL gas_unpack_args, GUA_FRAME
    push rbx
    mov [rbp - GUA_IN], rdi
    mov rdi, [rdi + PyTupleObject.ob_size]
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - GUA_LIST], rax
    mov qword [rbp - GUA_IDX], 0
.loop:
    mov rax, [rbp - GUA_IN]
    mov rcx, [rbp - GUA_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .done
    mov rax, [rax + PyTupleObject.ob_item]
    mov rbx, [rax + rcx*8]
    V_TEST_PTR rbx, rdx
    ja .keep
    ; Skip real type objects
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, type_type
    je .keep
    ; Fast path: starred tuple GenericAlias
    IS_TYPE rax, generic_alias_type
    jne .lookup_attr
    cmp qword [rbx + PyGenericAliasObject.ga_starred], 0
    je .keep
    mov rax, [rbx + PyGenericAliasObject.ga_origin]
    IS_TYPE rax, tuple_type
    jne .keep
    mov rax, [rbx + PyGenericAliasObject.ga_args]
    INCREF rax
    jmp .have_sub
.lookup_attr:
    mov rdi, rbx
    CSTRING rsi, "__typing_unpacked_tuple_args__"
    call gas_getattr                    ; err: 0 on missing; check ERR_PENDING
    test rax, rax
    jnz .have_sub
    ERR_PENDING .fail_list
    jmp .keep
.have_sub:
    mov [rbp - GUA_SUB], rax
    IS_OBJ_TYPE rax, tuple_type
    jne .drop_sub_keep
    ; Do not unpack variable-length tuple[T, ...] (last item is Ellipsis)
    mov rcx, [rax + PyTupleObject.ob_size]
    test rcx, rcx
    jz .do_splice
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdx, [rdx + rcx*8 - 8]
    CMP_SYM rdx, ellipsis_singleton
    je .drop_sub_keep
.do_splice:
    xor ebx, ebx
.splice_loop:
    mov rax, [rbp - GUA_SUB]
    cmp rbx, [rax + PyTupleObject.ob_size]
    jge .splice_done
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rsi, [rdx + rbx*8]
    mov rdi, [rbp - GUA_LIST]
    call list_append                    ; err: internal list cannot fail
    inc rbx
    jmp .splice_loop
.splice_done:
    mov rdi, [rbp - GUA_SUB]
    call obj_decref
    jmp .next
.drop_sub_keep:
    mov rdi, [rbp - GUA_SUB]
    call obj_decref
.keep:
    mov rdi, [rbp - GUA_LIST]
    mov rsi, rbx
    call list_append                    ; err: internal list cannot fail
.next:
    inc qword [rbp - GUA_IDX]
    jmp .loop
.done:
    mov rdi, [rbp - GUA_LIST]
    call gas_list_to_tuple
    push rax
    sub rsp, 8
    mov rdi, [rbp - GUA_LIST]
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.fail_list:
    mov rdi, [rbp - GUA_LIST]
    call obj_decref
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gas_unpack_args

;; ============================================================================
;; gas_subst_nested(rdi = an argument that is still generic,
;;                   rsi = the outer __parameters__, rdx = the outer items)
;;   -> rax = the argument with ITS parameters filled in, owned, or 0
;;
;; Matches CPython's subs_tvars: splices tuple items when a parameter is
;; iterable (TypeVarTuple) so `Unpack[Ts]` and nested variadic generics receive
;; unpacked subargs.
;; ============================================================================
GSN_ARG    equ 8
GSN_SUB    equ 16           ; its __parameters__, owned
GSN_ITEMS  equ 24           ; the list built for it, owned
GSN_OPARAM equ 32           ; the outer __parameters__, borrowed
GSN_OITEMS equ 40           ; the outer items, borrowed
GSN_PARAM  equ 48           ; current sub-parameter
GSN_FRAME  equ 56           ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL gas_subst_nested, GSN_FRAME
    push rbx
    mov [rbp - GSN_ARG], rdi
    mov [rbp - GSN_OPARAM], rsi
    mov [rbp - GSN_OITEMS], rdx
    xor eax, eax
    mov [rbp - GSN_SUB], rax
    mov [rbp - GSN_ITEMS], rax

    CSTRING rsi, "__parameters__"
    call gas_getattr
    test rax, rax
    jz .gsn_keep
    mov [rbp - GSN_SUB], rax
    IS_OBJ_TYPE rax, tuple_type
    jne .gsn_keep
    mov rdi, [rax + PyTupleObject.ob_size]
    test rdi, rdi
    jz .gsn_keep
    call list_new
    test rax, rax
    jz .gsn_fail
    mov [rbp - GSN_ITEMS], rax

    xor ebx, ebx
.gsn_loop:
    mov rax, [rbp - GSN_SUB]
    cmp rbx, [rax + PyTupleObject.ob_size]
    jge .gsn_filled
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    mov [rbp - GSN_PARAM], rdi
    mov rsi, [rbp - GSN_OPARAM]
    mov rdx, [rbp - GSN_OITEMS]
    call gas_item_for
    test rax, rax
    jnz .gsn_have_item
    ; Parameter not in outer params: keep sub-param unchanged
    mov rsi, [rbp - GSN_PARAM]
    mov rdi, [rbp - GSN_ITEMS]
    call list_append                    ; err: internal list cannot fail
    jmp .gsn_next
.gsn_have_item:
    ; If param is iterable (TypeVarTuple) and item is a tuple, splice its items.
    push rax
    sub rsp, 8
    V_TEST_PTR rax, rcx
    ja .gsn_append_single
    IS_OBJ_TYPE rax, tuple_type
    jne .gsn_append_single
    mov rdi, [rbp - GSN_PARAM]
    V_TEST_PTR rdi, rcx
    ja .gsn_append_single
    CSTRING rsi, "__iter__"
    call gap_has_attr
    test eax, eax
    jz .gsn_append_single
    add rsp, 8
    pop rdi                             ; borrowed tuple item
    xor ecx, ecx
.gsn_splice:
    cmp rcx, [rdi + PyTupleObject.ob_size]
    jge .gsn_next
    push rdi
    push rcx
    mov rax, [rdi + PyTupleObject.ob_item]
    mov rsi, [rax + rcx*8]
    mov rdi, [rbp - GSN_ITEMS]
    call list_append                    ; err: internal list cannot fail
    pop rcx
    pop rdi
    inc rcx
    jmp .gsn_splice
.gsn_append_single:
    add rsp, 8
    pop rsi
    mov rdi, [rbp - GSN_ITEMS]
    call list_append                    ; err: internal list cannot fail
.gsn_next:
    inc rbx
    jmp .gsn_loop

.gsn_filled:
    mov rdi, [rbp - GSN_ITEMS]
    call gas_list_to_tuple
    test rax, rax
    jz .gsn_fail
    push rax
    sub rsp, 8
    mov rdi, [rbp - GSN_ARG]
    mov rsi, rax
    call gas_subscript_any
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, [rbp - GSN_SUB]
    call obj_decref
    mov rdi, [rbp - GSN_ITEMS]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret

.gsn_keep:
    ; Nothing to substitute: hand the argument back as it stands, owned,
    ; because the caller stores what this returns straight into the tuple.
    mov rdi, [rbp - GSN_SUB]
    test rdi, rdi
    jz .gsn_keep_arg
    call obj_decref
.gsn_keep_arg:
    mov rax, [rbp - GSN_ARG]
    INCREF_V rax, rcx
    pop rbx
    leave
    ret

.gsn_fail:
    mov rdi, [rbp - GSN_SUB]
    test rdi, rdi
    jz .gsn_fi
    call obj_decref
.gsn_fi:
    mov rdi, [rbp - GSN_ITEMS]
    test rdi, rdi
    jz .gsn_out
    call obj_decref
.gsn_out:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gas_subst_nested

;; ============================================================================
;; gas_getattr(rdi = an object, rsi = a name cstr) -> rax = the attribute,
;;   owned, or 0 with nothing pending
;; ============================================================================
GGA_NAME  equ 8
GGA_TMP   equ 16            ; the object, then the attribute, across a call
GGA_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL gas_getattr, GGA_FRAME
    mov [rbp - GGA_TMP], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - GGA_NAME], rax
    mov rdi, [rbp - GGA_TMP]
    test rax, rax
    jz .gga_no
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - GGA_TMP], rax
    mov rdi, [rbp - GGA_NAME]
    call obj_decref
    mov rax, [rbp - GGA_TMP]
    test rax, rax
    jz .gga_no
    V_TEST_PTR rax, rcx
    ja .gga_drop
    leave
    ret
.gga_drop:
    xor eax, eax
.gga_no:
    leave
    ret
END_FUNC gas_getattr

;; ============================================================================
;; gas_subscript_any(rdi = an object, rsi = a tuple of items) -> rax = the
;;   subscripted object, owned, or 0
;;
;; A nested argument may be one of ours or typing's own Python class, so the
;; mapping slot is tried first and the dunder second -- which is the order
;; op_binary_subscr uses.
;; ============================================================================
DEF_FUNC gas_subscript_any
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .gsa_dunder
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .gsa_dunder
    call rax                    ; 0 when __getitem__ raised, and the
    leave                       ; caller, gas_subst_nested, hands that on
    ret
.gsa_dunder:
    call mapping_getitem_opt    ; err: 0 goes to the caller as it stands
    leave
    ret
END_FUNC gas_subscript_any

;; ============================================================================
;; gap_collect() -- one pass over the arguments of the alias
;; generic_alias_parameters parked in its frame.  Counts into GAP_N, and fills
;; GAP_OUT when it is not 0.  Only callable from there.
;;   -> nothing
;; ============================================================================
DEF_FUNC_BARE gap_collect
    push rbx
    push r12
    push r13
    push r14
    push r15                    ; five (+ call return addr = 48), 16-aligned
    mov r13, [rbp - GAP_SELF]
    mov r13, [r13 + PyGenericAliasObject.ga_args]
    xor r14d, r14d              ; the index into the arguments
.gapc_loop:
    cmp r14, r12
    jge .gapc_done
    ; The argument at r14 -- or the bare object, when there is only one.
    mov rbx, r13
    V_TEST_PTR rbx, rcx
    ja .gapc_have_arg
    IS_OBJ_TYPE rbx, tuple_type
    jne .gapc_have_arg
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rbx, [rax + r14*8]
.gapc_have_arg:
    V_TEST_PTR rbx, rcx
    ja .gapc_next

    ; Classes (type instances) are never TypeVars or generic aliases
    ; (matches CPython's _make_parameters checking `!PyType_Check(arg)`).
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .gapc_next

    ; Any object carrying __parameters__ (GenericAlias, subclasses, UnionType,
    ; typing._GenericAlias, typing._UnpackGenericAlias) contributes its
    ; parameters in order; otherwise a TypeVar/ParamSpec/TypeVarTuple is
    ; recognised by __typing_subst__.
    CSTRING rdi, "__parameters__"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt                ; err: best-effort attribute probe
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .gapc_plain
    V_TEST_PTR rax, rcx
    ja .gapc_drop_params_val
    IS_OBJ_TYPE rax, tuple_type
    jne .gapc_drop_params_obj
    push rax
    mov r15, rax
    xor ecx, ecx
.gapc_nested:
    cmp rcx, [r15 + PyTupleObject.ob_size]
    jge .gapc_nested_done
    push rcx
    mov rax, [r15 + PyTupleObject.ob_item]
    mov rbx, [rax + rcx*8]
    call gap_take
    pop rcx
    inc rcx
    jmp .gapc_nested
.gapc_nested_done:
    pop rdi
    call obj_decref
    jmp .gapc_next
.gapc_drop_params_obj:
    mov rdi, rax
    call obj_decref
    jmp .gapc_plain
.gapc_drop_params_val:
    DECREF_V rax, rcx

.gapc_plain:
    ; Is it a TypeVar / ParamSpec / TypeVarTuple?
    mov rdi, rbx
    CSTRING rsi, "__typing_subst__"
    call gap_has_attr
    test eax, eax
    jz .gapc_next
    call gap_take
.gapc_next:
    inc r14
    jmp .gapc_loop
.gapc_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
END_FUNC gap_collect

;; ============================================================================
;; gap_take() -- record the TypeVar in rbx, unless it is already there
;;
;; Counts on the first pass and fills on the second, the way gap_collect
;; does; only callable from generic_alias_parameters' frame.
;;   -> nothing
;; ============================================================================
DEF_FUNC_BARE gap_take
    push rbx
    mov rdi, rbx
    call gap_already
    test eax, eax
    jnz .gapt_done
    mov rax, [rbp - GAP_OUT]
    test rax, rax
    jz .gapt_count
    mov rcx, [rbp - GAP_N]
    mov rax, [rax + PyTupleObject.ob_item]
    mov [rax + rcx*8], rbx
    mov rdi, rbx
    call obj_incref
.gapt_count:
    inc qword [rbp - GAP_N]
.gapt_done:
    pop rbx
    ret
END_FUNC gap_take

;; ============================================================================
;; gap_has_attr(rdi = an object, rsi = a name cstr) -> eax = 1 when it has it
;;
;; hasattr, without leaving an exception behind: obj_getattr_opt answers 0 for
;; a miss and may leave one for a raise, and a probe must not.
;; ============================================================================
GHA_NAME  equ 8
GHA_TMP   equ 16            ; the object, then the attribute, across a call
GHA_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL gap_has_attr, GHA_FRAME
    mov [rbp - GHA_TMP], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - GHA_NAME], rax
    mov rdi, [rbp - GHA_TMP]
    test rax, rax
    jz .gha_no
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - GHA_TMP], rax
    mov rdi, [rbp - GHA_NAME]
    call obj_decref
    mov rax, [rbp - GHA_TMP]
    test rax, rax
    jz .gha_clear
    mov rdi, rax
    V_TEST_PTR rdi, rcx
    ja .gha_yes
    call obj_decref
.gha_yes:
    mov eax, 1
    leave
    ret
.gha_clear:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .gha_no
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.gha_no:
    xor eax, eax
    leave
    ret
END_FUNC gap_has_attr

;; ============================================================================
;; gap_already(rdi = a TypeVar) -> eax = 1 when GAP_OUT already holds it
;;
;; By identity, as CPython's does: two TypeVars with the same name are two
;; parameters.  Answers 0 on the counting pass, when there is no tuple yet --
;; which would overcount a repeat, so the counting pass keeps its own guard
;; by walking the arguments it has already passed.
;; ============================================================================
DEF_FUNC_BARE gap_already
    push rbx
    mov rbx, [rbp - GAP_OUT]
    test rbx, rbx
    jz .gapa_scan_args
    mov rcx, [rbp - GAP_N]
    mov rax, [rbx + PyTupleObject.ob_item]
    xor edx, edx
.gapa_loop:
    cmp rdx, rcx
    jge .gapa_no
    cmp [rax + rdx*8], rdi
    je .gapa_yes
    inc rdx
    jmp .gapa_loop
.gapa_scan_args:
    ; The counting pass: look back over the arguments already visited.
    mov rax, [rbp - GAP_SELF]
    mov rax, [rax + PyGenericAliasObject.ga_args]
    V_TEST_PTR rax, rcx
    ja .gapa_no
    IS_OBJ_TYPE rax, tuple_type
    jne .gapa_no
    mov rax, [rax + PyTupleObject.ob_item]
    xor edx, edx
.gapa_back:
    cmp rdx, r14
    jge .gapa_no
    cmp [rax + rdx*8], rdi
    je .gapa_yes
    inc rdx
    jmp .gapa_back
.gapa_yes:
    mov eax, 1
    pop rbx
    ret
.gapa_no:
    xor eax, eax
    pop rbx
    ret
END_FUNC gap_already

;; ga_emit_name(rdi = Value, rsi = buffer, rdx = length, r8 = capacity)
;;   -> rax = new length
;; The display form used inside a generic alias or a union: a type shows as
;; its unqualified name, Ellipsis as "...", anything else as its repr.
GEN_HAD_MOD equ 8
DEF_FUNC ga_emit_name, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rsi
    mov r13, rdx
    mov r12, rdi

    CMP_SYM r12, ellipsis_singleton
    jne .gen_not_ellipsis
    cmp r13, 240
    jae .gen_out
    mov byte [rbx + r13], '.'
    mov byte [rbx + r13 + 1], '.'
    mov byte [rbx + r13 + 2], '.'
    add r13, 3
    jmp .gen_out

.gen_not_ellipsis:
    ; NoneType prints as None, in a union and in a subscript alike:
    ; `int | None` and `list[None]` are what CPython spells these.
    IS_TYPE r12, none_type
    jne .gen_not_none
    cmp r13, 240
    jae .gen_out
    mov byte [rbx + r13], 'N'
    mov byte [rbx + r13 + 1], 'o'
    mov byte [rbx + r13 + 2], 'n'
    mov byte [rbx + r13 + 3], 'e'
    add r13, 4
    jmp .gen_out

.gen_not_none:
    V_TEST_PTR r12, rax
    ja .gen_repr
    ; A list argument inside GenericAlias (e.g. Callable[[int, str], float])
    ; formats each element via ga_emit_name so types print as `int`, not `<class 'int'>`.
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, list_type
    je .gen_list
    ; Any class, whichever metatype made it -- a class built by a metaclass of
    ; its own is still a class, and comparing ob_type against the two
    ; metatypes this tree ships answered no for it.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .gen_repr

.gen_typename:
    ; CPython qualifies a class with its module here as it does in a repr:
    ; `__main__.C | None`, and `int | None` for anything in builtins.  The
    ; module comes from the type's dict, and the name is what follows the
    ; last dot of tp_name ONLY when a module came from tp_dict -- a static C
    ; type like `re.Match` has no `__module__` in tp_dict and already carries
    ; its module in tp_name.
    mov qword [rbp - GEN_HAD_MOD], 0 ; 1 once __module__ was found in tp_dict
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .gen_no_module
    push rdi
    sub rsp, 8
    CSTRING rdi, "__module__"
    call str_from_cstr
    add rsp, 8
    pop rdi
    test rax, rax
    jz .gen_no_module
    push rax                        ; save owned "__module__" key
    sub rsp, 8
    mov rsi, rax
    call dict_get_mro               ; err: checked via test rax, rax below
    mov rcx, rax
    add rsp, 8
    pop rdi                         ; release owned "__module__" key
    push rcx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .gen_no_module
    V_TEST_PTR rax, rcx
    ja .gen_mod_drop_val
    push rax                        ; save owned __module__ ref (+8; sub 8 below)
    sub rsp, 8
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .gen_mod_drop_no
    mov rcx, [rax + PyStrObject.ob_size]
    test rcx, rcx
    jz .gen_mod_drop_no
    mov qword [rbp - GEN_HAD_MOD], 1
    lea rdi, [rax + PyStrObject.data]
    cmp rcx, 8
    jne .gen_copy_module
    push rax
    push rcx
    CSTRING rsi, "builtins"
    call str_data_cmp
    pop rcx
    pop rax
    test eax, eax
    jz .gen_mod_drop_no         ; builtins is left off, as CPython leaves it
    lea rdi, [rax + PyStrObject.data]
.gen_copy_module:
    xor edx, edx
.gen_mod_loop:
    cmp rdx, rcx
    jge .gen_mod_done
    cmp r13, 240
    jae .gen_mod_done
    mov al, [rdi + rdx]
    mov [rbx + r13], al
    inc r13
    inc rdx
    jmp .gen_mod_loop
.gen_mod_done:
    cmp r13, 240
    jae .gen_mod_drop_no
    mov byte [rbx + r13], '.'
    inc r13
.gen_mod_drop_no:
    add rsp, 8
    pop rdi
    call obj_decref
    jmp .gen_no_module
.gen_mod_drop_val:
    DECREF_V rax, rcx

.gen_no_module:
    ; Prefer __qualname__ (e.g. BaseTest.test_repr.<locals>.MyList) for
    ; Python heaptypes, falling back to tp_name (after the last dot only when
    ; __module__ was already read from tp_dict).
    test qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .gen_use_tp_name
    mov rdi, r12
    CSTRING rsi, "__qualname__"
    call gas_getattr
    test rax, rax
    jz .gen_use_tp_name
    push rax
    sub rsp, 8
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .gen_qn_drop
    mov rcx, [rax + PyStrObject.ob_size]
    lea rdi, [rax + PyStrObject.data]
    xor edx, edx
.gen_qn_loop:
    cmp rdx, rcx
    jge .gen_qn_done
    cmp r13, 240
    jae .gen_qn_done
    mov al, [rdi + rdx]
    mov [rbx + r13], al
    inc r13
    inc rdx
    jmp .gen_qn_loop
.gen_qn_done:
    add rsp, 8
    pop rdi
    call obj_decref
    jmp .gen_out
.gen_qn_drop:
    add rsp, 8
    pop rdi
    call obj_decref
.gen_use_tp_name:
    mov rsi, [r12 + PyTypeObject.tp_name]
    cmp qword [rbp - GEN_HAD_MOD], 0
    je .gen_name_copy
    mov rdi, rsi
    xor ecx, ecx
.gen_last_dot:
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .gen_name_start
    cmp al, '.'
    jne .gen_dot_next
    lea rdi, [rsi + rcx + 1]
.gen_dot_next:
    inc rcx
    jmp .gen_last_dot
.gen_name_start:
    mov rsi, rdi
.gen_name_copy:
    movzx eax, byte [rsi]
    test al, al
    jz .gen_out
    inc rsi
    cmp r13, 240
    jae .gen_out
    mov [rbx + r13], al
    inc r13
    jmp .gen_name_copy

.gen_list:
    cmp r13, 240
    jae .gen_out
    mov byte [rbx + r13], '['
    inc r13
    mov rcx, [r12 + PyListObject.ob_size]
    xor edx, edx
.gen_list_loop:
    cmp rdx, rcx
    jge .gen_list_close
    test rdx, rdx
    jz .gen_list_elem
    cmp r13, 238
    jae .gen_list_close
    mov byte [rbx + r13], ','
    mov byte [rbx + r13 + 1], ' '
    add r13, 2
.gen_list_elem:
    push rcx
    push rdx
    mov rax, [r12 + PyListObject.ob_item]
    mov rdi, [rax + rdx*8]
    mov rsi, rbx
    mov rdx, r13
    call ga_emit_name
    mov r13, rax
    pop rdx
    pop rcx
    test r13, r13
    js .gen_fail
    inc rdx
    jmp .gen_list_loop
.gen_list_close:
    cmp r13, 240
    jae .gen_out
    mov byte [rbx + r13], ']'
    inc r13
    jmp .gen_out

.gen_repr:
    mov rdi, r12
    call obj_repr
    ERR_NULL .gen_fail
    push rax
    mov r8, [rax + PyStrObject.ob_size]
    lea rsi, [rax + PyStrObject.data]
    xor ecx, ecx
.gen_repr_copy:
    cmp rcx, r8
    jge .gen_repr_done
    cmp r13, 240
    jae .gen_repr_done
    movzx eax, byte [rsi + rcx]
    mov [rbx + r13], al
    inc r13
    inc rcx
    jmp .gen_repr_copy
.gen_repr_done:
    pop rdi
    call obj_decref

.gen_out:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
.gen_fail:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ga_emit_name


;; ============================================================================
;; generic_alias_hash(rdi = self) -> rax = hash
;; generic_alias_richcompare(rdi = left, rsi = right, edx = op) -> Value
;;
;; union_type got both of these and generic_alias_type did not, so
;; `{list[int]: 1}[list[int]]` was a KeyError: two aliases spelt the same way
;; hashed by identity and compared by it.  Unlike a union, an alias is ordered
;; -- list[int, str] is not list[str, int] -- so this is a plain combine over
;; (origin, args) rather than union's set equality.
;; ============================================================================
GAH_FRAME equ 16            ; + 2 pushes = 32

DEF_FUNC generic_alias_hash, GAH_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, [rbx + PyGenericAliasObject.ga_origin]
    test rdi, rdi
    jz .gah_no_origin
    call obj_hash
    ERR_M1 .gah_ret             ; the origin's -1 is this hash's
    jmp .gah_have_origin
.gah_no_origin:
    xor eax, eax
.gah_have_origin:
    mov r12, rax
    mov rdi, [rbx + PyGenericAliasObject.ga_args]
    test rdi, rdi
    jz .gah_done
    call obj_hash
    ERR_M1 .gah_ret
    imul r12, r12, 1000003
    xor r12, rax
.gah_done:
    cmp qword [rbx + PyGenericAliasObject.ga_starred], 0
    je .gah_unstarred
    xor r12, 0x55555555
.gah_unstarred:
    mov rax, r12
    cmp rax, -1
    jne .gah_ret
    mov rax, -2
.gah_ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC generic_alias_hash

;; ============================================================================
;; generic_alias_richcompare(rdi = left, rsi = right, edx = op) -> Value
;;
;; The other half of the pair documented above hash: an alias is ORDERED, so
;; equality is origin-then-args in order, and every other op declines.
;; ============================================================================
GRC_LEFT  equ 8
GRC_RIGHT equ 16
GRC_OP    equ 24
GRC_FRAME equ 32            ; + 0 pushes = 32

DEF_FUNC generic_alias_richcompare, GRC_FRAME
    cmp edx, PY_EQ
    je .grc_ok
    cmp edx, PY_NE
    jne .grc_decline
.grc_ok:
    mov [rbp - GRC_OP], edx
    ; Both sides must be GenericAlias (or subclass); anything else declines.
    V_TEST_PTR rdi, rax
    ja .grc_decline
    V_TEST_PTR rsi, rax
    ja .grc_decline
    mov [rbp - GRC_LEFT], rdi
    mov [rbp - GRC_RIGHT], rsi
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel generic_alias_type]
    cmp rdi, rsi
    je .grc_chk_right
    call type_is_subtype
    test eax, eax
    jz .grc_decline
.grc_chk_right:
    mov rax, [rbp - GRC_RIGHT]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel generic_alias_type]
    cmp rdi, rsi
    je .grc_types_ok
    call type_is_subtype
    test eax, eax
    jz .grc_decline
.grc_types_ok:
    mov rdi, [rbp - GRC_LEFT]
    mov rsi, [rbp - GRC_RIGHT]
    ; Unpacked (*tuple[int]) != non-unpacked (tuple[int])
    mov rax, [rdi + PyGenericAliasObject.ga_starred]
    cmp rax, [rsi + PyGenericAliasObject.ga_starred]
    jne .grc_false

    mov rdi, [rdi + PyGenericAliasObject.ga_origin]
    mov rsi, [rsi + PyGenericAliasObject.ga_origin]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    test eax, eax
    jl .grc_raised
    test eax, eax
    jz .grc_false

    mov rdi, [rbp - GRC_LEFT]
    mov rdi, [rdi + PyGenericAliasObject.ga_args]
    mov rsi, [rbp - GRC_RIGHT]
    mov rsi, [rsi + PyGenericAliasObject.ga_args]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller
    test eax, eax
    jl .grc_raised
    test eax, eax
    jz .grc_false

    mov eax, 1
    jmp .grc_answer
.grc_false:
    xor eax, eax
.grc_answer:
    cmp dword [rbp - GRC_OP], PY_NE
    jne .grc_emit
    xor eax, 1
.grc_emit:
    test eax, eax
    jz .grc_emit_false
    lea rax, [rel bool_true]
    jmp .grc_emit_done
.grc_emit_false:
    lea rax, [rel bool_false]
.grc_emit_done:
    INCREF rax
    leave
    ret
.grc_decline:
    xor eax, eax                ; a NULL Value: NotImplemented
    xor edx, edx
    leave
    ret
.grc_raised:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC generic_alias_richcompare

;; ============================================================================
;; ga_is_attr_exception(rdi = name cstr) -> eax = 1 if attribute must NOT be
;; proxied to ga_origin (matches CPython Objects/genericaliasobject.c).
;; ============================================================================
DEF_FUNC_LOCAL ga_is_attr_exception, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rdx, [rel ga_attr_exc_table]
.loop:
    mov rsi, [rdx]
    test rsi, rsi
    jz .no
    push rdx
    sub rsp, 8
    mov rdi, rbx
    call str_data_cmp
    add rsp, 8
    pop rdx
    test eax, eax
    jz .yes
    add rdx, 8
    jmp .loop
.yes:
    mov eax, 1
    pop rbx
    leave
    ret
.no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ga_is_attr_exception

;; ============================================================================
;; generic_alias_method_reduce(rdi = args, rsi = nargs) ->
;;   (cls, (origin, args)) when unstarred, or (next, (ga_iter(unstarred),))
;;   when starred (matching CPython's ga_reduce).
;; ============================================================================
GARED_SELF  equ 8
GARED_ARGS  equ 16
GARED_NEXT  equ 24
GARED_FRAME equ 32                      ; + 0 pushes = 32, 16-aligned
global generic_alias_method_reduce
DEF_FUNC generic_alias_method_reduce, GARED_FRAME
    NO_KEYWORDS_RET "__reduce__() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - GARED_SELF], rax
    cmp qword [rax + PyGenericAliasObject.ga_starred], 0
    jne .starred

    ; Build inner (origin, args)
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail
    mov [rbp - GARED_ARGS], rax
    mov r8, [rbp - GARED_SELF]
    mov r9, [rax + PyTupleObject.ob_item]
    mov rcx, [r8 + PyGenericAliasObject.ga_origin]
    INCREF_V rcx, rdx
    mov [r9], rcx
    mov rcx, [r8 + PyGenericAliasObject.ga_args]
    INCREF_V rcx, rdx
    mov [r9 + 8], rcx
    ; Build outer (type(self), (origin, args))
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail_inner
    mov r8, [rbp - GARED_SELF]
    mov r9, [rax + PyTupleObject.ob_item]
    mov rcx, [r8 + PyObject.ob_type]
    INCREF rcx
    mov [r9], rcx
    mov rcx, [rbp - GARED_ARGS]
    mov [r9 + 8], rcx                   ; transfers ownership
    leave
    ret

.starred:
    ; Starred alias: return (builtins.next, (ga_iter(unstarred),))
    mov r8, [rbp - GARED_SELF]
    mov rdi, [r8 + PyObject.ob_type]
    mov rsi, [r8 + PyGenericAliasObject.ga_origin]
    mov rdx, [r8 + PyGenericAliasObject.ga_args]
    call generic_alias_new_for
    test rax, rax
    jz .fail
    push rax
    sub rsp, 8
    mov rdi, rax
    call generic_alias_iter
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call obj_decref                     ; iterator holds unstarred now
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail
    mov [rbp - GARED_ARGS], rax         ; temporarily holds iterator
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .fail_inner
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - GARED_ARGS]
    mov [rcx], rdx                      ; transfers iterator ownership
    mov [rbp - GARED_ARGS], rax         ; now holds 1-tuple (iter,)

    ; Look up builtins.next (dict_get returns OWNED Value)
    CSTRING rdi, "next"
    call str_from_cstr_heap
    test rax, rax
    jz .fail_inner
    push rax
    sub rsp, 8
    extern builtins_dict_global
    mov rdi, [rel builtins_dict_global]
    mov rsi, rax
    call dict_get                       ; err: checked via test rax, rax below
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail_inner
    mov [rbp - GARED_NEXT], rax         ; owned builtins.next

    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail_next
    mov r9, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - GARED_NEXT]
    mov [r9], rcx                       ; transfers ownership
    mov rcx, [rbp - GARED_ARGS]
    mov [r9 + 8], rcx                   ; transfers ownership
    leave
    ret

.fail_next:
    mov rdi, [rbp - GARED_NEXT]
    DECREF_V rdi, rcx
.fail_inner:
    mov rdi, [rbp - GARED_ARGS]
    call obj_decref
.fail:
    xor eax, eax
    leave
    ret
END_FUNC generic_alias_method_reduce

;; ============================================================================
;; generic_alias_method_getitem(rdi = args, rsi = nargs) -> Value or 0
;; ============================================================================
global generic_alias_method_getitem
DEF_FUNC generic_alias_method_getitem
    NO_KEYWORDS_RET "__getitem__() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad_arity
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call generic_alias_subscript
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "__getitem__() takes exactly one argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC generic_alias_method_getitem

;; ============================================================================
;; generic_alias_method_dir(rdi = args, rsi = nargs) -> list of attr names
;; ============================================================================
GADIR_SELF  equ 8
GADIR_LIST  equ 16
GADIR_FRAME equ 16                      ; + 0 pushes = 16, 16-aligned
global generic_alias_method_dir
DEF_FUNC generic_alias_method_dir, GADIR_FRAME
    NO_KEYWORDS_RET "__dir__() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - GADIR_SELF], rax
    ; Start from dir(self.__origin__)
    mov rcx, [rax + PyGenericAliasObject.ga_origin]
    sub rsp, 16
    mov [rsp], rcx
    mov rdi, rsp
    mov esi, 1
    extern builtin_dir
    call builtin_dir                    ; err: checked via test rax, rax
    add rsp, 16
    test rax, rax
    jz .fail
    mov [rbp - GADIR_LIST], rax
    ; Append __origin__, __args__, __parameters__, __unpacked__
    lea r8, [rel ga_dir_extra]
.add_loop:
    mov rdi, [r8]
    test rdi, rdi
    jz .done
    push r8
    sub rsp, 8
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - GADIR_LIST]
    mov rsi, rax
    call list_append                    ; err: best-effort dir list
    add rsp, 8
    pop rdi
    call obj_decref
    add rsp, 8
    pop r8
    add r8, 8
    jmp .add_loop
.done:
    mov rax, [rbp - GADIR_LIST]
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC generic_alias_method_dir

;; ============================================================================
;; generic_alias_method_call(rdi = args, rsi = nargs) -> rax = Value or 0
;; GenericAlias.__call__(self, *args, **kwargs)
;; Fails: 0
;; ============================================================================
global generic_alias_method_call
DEF_FUNC generic_alias_method_call
    mov rdx, rsi
    dec rdx                         ; nargs excluding self
    lea rsi, [rdi + ARG1]           ; args after self
    mov rdi, [rdi + ARG0]           ; self
    call generic_alias_call         ; err: 0 propagated directly
    leave
    ret
END_FUNC generic_alias_method_call

;; ============================================================================
;; generic_alias_method_instancecheck(rdi = args, rsi = nargs) -> rax = 0
;; GenericAlias.__instancecheck__(self, obj) -> always raises TypeError
;; Fails: 0
;; ============================================================================
global generic_alias_method_instancecheck
DEF_FUNC generic_alias_method_instancecheck
    NO_KEYWORDS_RET "__instancecheck__() takes no keyword arguments", .fail
    SET_EXC exc_TypeError_type, "isinstance() argument 2 cannot be a parameterized generic"
.fail:
    RET_NULL
    leave
    ret
END_FUNC generic_alias_method_instancecheck

;; ============================================================================
;; generic_alias_method_subclasscheck(rdi = args, rsi = nargs) -> rax = 0
;; GenericAlias.__subclasscheck__(self, cls) -> always raises TypeError
;; Fails: 0
;; ============================================================================
global generic_alias_method_subclasscheck
DEF_FUNC generic_alias_method_subclasscheck
    NO_KEYWORDS_RET "__subclasscheck__() takes no keyword arguments", .fail
    SET_EXC exc_TypeError_type, "issubclass() argument 2 cannot be a parameterized generic"
.fail:
    RET_NULL
    leave
    ret
END_FUNC generic_alias_method_subclasscheck

section .rodata
ga_ae_class:     db "__class__", 0
ga_ae_origin:    db "__origin__", 0
ga_ae_args:      db "__args__", 0
ga_ae_unpacked:  db "__unpacked__", 0
ga_ae_params:    db "__parameters__", 0
ga_ae_uta:       db "__typing_unpacked_tuple_args__", 0
ga_ae_mro:       db "__mro_entries__", 0
ga_ae_redex:     db "__reduce_ex__", 0
ga_ae_red:       db "__reduce__", 0
ga_ae_copy:      db "__copy__", 0
ga_ae_dcopy:     db "__deepcopy__", 0
ga_ae_bases:     db "__bases__", 0
ga_ae_dict:      db "__dict__", 0
ga_ae_weakref:   db "__weakref__", 0
ga_ae_inst:      db "__instancecheck__", 0
ga_ae_sub:       db "__subclasscheck__", 0
ga_ae_or:        db "__or__", 0
ga_ae_ror:       db "__ror__", 0
ga_ae_dir:       db "__dir__", 0

align 8
ga_attr_exc_table:
    dq ga_ae_class, ga_ae_origin, ga_ae_args, ga_ae_unpacked, ga_ae_params
    dq ga_ae_uta, ga_ae_mro, ga_ae_redex, ga_ae_red, ga_ae_copy, ga_ae_dcopy
    dq ga_ae_bases, ga_ae_dict, ga_ae_weakref, ga_ae_inst, ga_ae_sub
    dq ga_ae_or, ga_ae_ror, ga_ae_dir, 0

align 8
ga_dir_extra:
    dq ga_ae_origin, ga_ae_args, ga_ae_params, ga_ae_unpacked, 0

section .data

align 8
; PEP 585's parameter substitution is a MAPPING subscript, which is the first
; slot op_binary_subscr reads -- so `list[T][int]` needs no opcode change,
; only somewhere to put mp_subscript.  Modelled on generic_alias_as_number,
; which is the same shape one slot over.
generic_alias_as_mapping:
    dq 0                            ; mp_length
    dq generic_alias_subscript      ; mp_subscript
    dq 0                            ; mp_ass_subscript

align 8
global generic_alias_type
generic_alias_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                    ; ob_type
    dq ga_name_str                  ; tp_name
    dq PyGenericAliasObject_size    ; tp_basicsize
    dq generic_alias_dealloc        ; tp_dealloc
    dq generic_alias_repr           ; tp_repr
    dq generic_alias_repr           ; tp_str
    dq generic_alias_hash           ; tp_hash
    dq generic_alias_call           ; tp_call
    dq generic_alias_getattr        ; tp_getattr
    dq 0                            ; tp_setattr
    dq generic_alias_richcompare    ; tp_richcompare
    dq generic_alias_iter           ; tp_iter
    dq 0                            ; tp_iternext
    dq 0                            ; tp_init
    dq generic_alias_construct      ; tp_new
    dq generic_alias_as_number      ; tp_as_number
    dq 0                            ; tp_as_sequence
    dq generic_alias_as_mapping     ; tp_as_mapping
    dq 0                            ; tp_base
    dq 0                            ; tp_dict
    dq 0                            ; tp_mro
    dq TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                            ; tp_bases
    dq generic_alias_traverse   ; tp_traverse
    dq generic_alias_clear      ; tp_clear
    dq 0                            ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
ga_iter_name_str: db "generic_alias_iterator", 0

section .data
align 8
global ga_iter_type
ga_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq ga_iter_name_str         ; tp_name
    dq GAITER_SIZE              ; tp_basicsize
    dq ga_iter_dealloc          ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq ga_iter_tp_iter          ; tp_iter
    dq ga_iter_iternext         ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC        ; tp_flags
    dq 0                        ; tp_bases
    dq ga_iter_traverse         ; tp_traverse
    dq ga_iter_clear            ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
