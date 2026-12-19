; methods/object.asm - object's own dunders, and the slot-backed ones
;
; object.__init__/__str__/__repr__/__format__ and friends, plus the three
; DEF_DUNDER_* macros that generate __len__, __iter__, __str__ and __repr__
; for six builtin types at once.  Those stay together: one block generates
; methods for str, bytes, int, float, dict, list, tuple and set, so it cannot
; be distributed by type.
;
; Methods are registered into each type's tp_dict by methods_init, in
; methods_init.asm.  A method is name(PyObject *self, PyObject **args,
; int64_t nargs); args are borrowed, the result is a new reference.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

; External functions
extern exc_ValueError_type
extern frozenset_type
extern require_self_refused
extern int_is_integer
extern complex_type
extern obj_decref
extern obj_repr
extern obj_str
extern str_type
extern bool_true
extern bool_false
extern set_exception
extern exc_TypeError_type
extern int_type
extern obj_is_true
extern notimpl_singleton
extern dict_type
extern list_type
extern tuple_type

; Set entry layout constants (must match set.asm)

; --- moved to a sibling file by the split ---

extern bytes_type
extern bytearray_type

extern float_type

extern set_type

section .text

;; ============================================================================
;; object.__init__ / __str__ / __repr__
;;
;; object_type.tp_dict held only __new__.  types.py builds its type zoo out of
;; `type(object.__init__)` and `type(object().__str__)`, so these have to be
;; reachable before it can import -- and `super().__init__()` in a class that
;; derives straight from object needs the first one anyway.

;; ============================================================================
;; scalar_method_new(args, nargs) -> Value   -- int.__new__ / str.__new__
;;
;; `int.__new__(cls, v)` builds an instance of cls carrying v, WITHOUT going
;; back through cls.__new__.  That distinction is the whole reason it has to
;; exist: enum makes each member with `member_type.__new__(cls, *args)` where
;; cls is the enum class, whose own __new__ is what is calling this.
;;
;; It also has to be findable: enum decides which base is the "data type" by
;; asking whether __new__ or __init__ is in that base's __dict__, and int and
;; str had neither.
;; Fails: 0
;; ============================================================================
extern int_sub_new
extern str_sub_new
DEF_FUNC_LOCAL scalar_method_new
    push rbx
    push r12
    test rsi, rsi
    jz .sdn_bad
    mov rbx, [rdi]                      ; cls
    lea r12, [rdi + ARG1]                  ; the rest of the arguments
    dec rsi
    V_TEST_PTR rbx, rax
    ja .sdn_bad

    mov rax, [rbx + PyTypeObject.tp_flags]
    IS_TYPE rbx, int_type
    je .sdn_int
    test rax, TYPE_FLAG_INT_SUBCLASS
    jnz .sdn_int
    IS_TYPE rbx, str_type
    je .sdn_str
    test rax, TYPE_FLAG_STR_SUBCLASS
    jnz .sdn_str
    IS_TYPE rbx, float_type
    je .sdn_float
    test rax, TYPE_FLAG_FLOAT_SUBCLASS
    jnz .sdn_float
    IS_TYPE rbx, complex_type
    je .sdn_complex
    test rax, TYPE_FLAG_COMPLEX_SUBCLASS
    jnz .sdn_complex
    jmp .sdn_bad

.sdn_int:
    mov rdi, rbx
    mov rdx, rsi
    mov rsi, r12
    call int_sub_new
    pop r12
    pop rbx
    leave
    ret

.sdn_str:
    ; str.__new__(str) is a plain str, not a subclass instance.  str_sub_new
    ; allocates through gc_alloc and appends a tail __dict__ word; handing
    ; that object str_type meant str_dealloc freed it with ap_free, and
    ; `str.__new__(str)` aborted with "double free or corruption".
    lea rcx, [rel str_type]
    cmp rbx, rcx
    jne .sdn_str_sub
    mov rdi, r12
    mov rsi, rsi                ; the argument count, less the class
    extern builtin_str_fn
    call builtin_str_fn         ; err: its 0 is this function's own
    pop r12
    pop rbx
    leave
    ret
.sdn_str_sub:
    mov rdi, rbx
    mov rdx, rsi
    mov rsi, r12
    call str_sub_new
    pop r12
    pop rbx
    leave
    ret

;; float and complex have constructors that already read the type they are
;; handed, so the subclass arm is the same call as the base one.
.sdn_float:
    extern float_type_call
    mov rdi, rbx
    mov rdx, rsi
    mov rsi, r12
    call float_type_call        ; err: its 0 is this function's own
    pop r12
    pop rbx
    leave
    ret

.sdn_complex:
    extern complex_type_call
    mov rdi, rbx
    mov rdx, rsi
    mov rsi, r12
    call complex_type_call      ; err: its 0 is this function's own
    pop r12
    pop rbx
    leave
    ret

.sdn_bad:
    SET_EXC exc_TypeError_type, "__new__() argument 1 must be a subclass of int or str"
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC scalar_method_new

;; ============================================================================
;; ============================================================================
;; builtin_method_format(rdi = args, rsi = nargs) -> rax = str Value
;; __format__ for the four types the spec mini-language knows how to render.
;;
;; CPython gives int, float, str and complex a __format__ of their own, and a
;; subclass inherits it.  Without one, `class F(float)` inherited OBJECT's,
;; which refuses any non-empty spec: format(F(2.5), ".2f") was "unsupported
;; format string passed to object.__format__".
;; Fails: 0
;; ============================================================================
extern format_apply_spec

DEF_FUNC builtin_method_format
    cmp rsi, 2
    jne .bmf_bad
    mov rax, [rdi + ARG1]                  ; the format spec
    V_TEST_PTR rax, rcx
    ja .bmf_bad_spec
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .bmf_bad_spec
    mov rsi, rax
    mov rdi, [rdi]
    call format_apply_spec      ; err: its 0 is this method's own
    leave
    ret
.bmf_bad:
    SET_EXC exc_TypeError_type, "__format__() takes exactly one argument"
    RET_NULL
    leave
    ret
.bmf_bad_spec:
    SET_EXC exc_TypeError_type, "__format__() argument must be str"
    RET_NULL
    leave
    ret
END_FUNC builtin_method_format

;; object_method_format(rdi = args, rsi = nargs) -> rax = str Value
;; object.__format__(self, format_spec)
;;
;; An empty spec is str(self); anything else is an error, because object has no
;; formatting of its own to apply.  enum reaches for this by name when it
;; decides whether a mixin overrode it.
;; Fails: 0
;; ============================================================================
DEF_FUNC object_method_format
    cmp rsi, 2
    jne .omf_bad
    mov rax, [rdi + ARG1]                  ; the format spec
    V_TEST_PTR rax, rcx
    ja .omf_bad_spec
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .omf_bad_spec
    cmp qword [rax + PyStrObject.ob_size], 0
    jne .omf_unsupported
    mov rdi, [rdi]
    call obj_str                ; err: 0 returned directly to caller
    leave
    ret
.omf_bad:
    SET_EXC exc_TypeError_type, "__format__() takes exactly one argument"
    RET_NULL
    leave
    ret
.omf_bad_spec:
    SET_EXC exc_TypeError_type, "__format__() argument must be str"
    RET_NULL
    leave
    ret
.omf_unsupported:
    mov rdi, [rdi]
    call value_type
    mov rsi, rax
    CSTRING rdi, `unsupported format string passed to \x01.__format__`
    extern set_type_error_with_typename
    call set_type_error_with_typename
    RET_NULL
    leave
    ret
END_FUNC object_method_format

;; ============================================================================
;; object.__sizeof__(self) -> allocation size for bytes, tp_basicsize otherwise
;; ============================================================================
DEF_FUNC object_method_sizeof
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .oso_zero
    mov rcx, [rax + PyObject.ob_type]
    mov rdi, [rcx + PyTypeObject.tp_basicsize]
    test dword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jz .oso_return
    mov rdi, [rax + PyBytesObject.ob_size]
    add rdi, PyBytesObject.data + 1
    IS_TYPE rcx, bytes_type
    je .oso_return
    add rdi, 7                 ; subclass storage has a padded terminator
    cmp qword [rcx + PyTypeObject.tp_dictoffset], TP_DICT_AT_TAIL
    jne .oso_return
    add rdi, 8
.oso_return:
    call val_from_i64
    leave
    ret
.oso_zero:
    xor edi, edi
    call val_from_i64
    leave
    ret
END_FUNC object_method_sizeof

;; ============================================================================
;; object.__dir__(self) -> the names its type and instance dict carry
;;
;; The default walk, and only that: dir() is what asks for __dir__ in the
;; first place, so calling it back from here made the pair circular and left
;; neither of them asking the object anything.
;; ============================================================================
DEF_FUNC object_method_dir
    extern dir_default
    mov rdi, [rdi]              ; args[0] = self, a Value
    call dir_default          ; err: its 0 is this method's own answer
    leave
    ret
END_FUNC object_method_dir

;; ============================================================================
;; object.__reduce_ex__(self, protocol) / object.__reduce__(self)
;;   -> rax = the reduction tuple, as a Value
;;
;; Delegated to lib/_reduce.py, which is where CPython's Python half of this
;; lives -- and where the protocol-2 half CPython writes in C has been written
;; to join it.  Assembling a
;; five-tuple here would mean calling back into Python for
;; __getnewargs_ex__, __getstate__ and the list/dict iterators anyway, and a
;; reduction assembled wrongly does not fail: it makes a pickle that
;; unpickles into the wrong object.
;;
;; Needed by copy.copy(x) (which calls cls.__reduce_ex__(x, 4)), deepcopy, and
;; pickling of ordinary instances (e.g. tarfile.TarInfo).
;;
;; object.__reduce__(self) is protocol 0, as CPython's is.
;; Fails: 0
;; ============================================================================
;; ============================================================================
;; object_method_reduce(rdi = args, rsi = nargs) -> rax = tuple Value
;; object.__reduce__(self): invokes _reduce.object_reduce_ex(self, None) so an
;; overridden __reduce__ can safely delegate to object.__reduce__(self) without
;; recursing back into itself.
;; Fails: 0
;; ============================================================================
ORX_ARGS  equ 16            ; two Values: args[0] = self, args[1] = protocol
ORX_FN    equ 24
ORX_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC object_method_reduce, ORX_FRAME
    cmp rsi, 1
    jne .or_bad_nargs
    mov rax, [rdi]
    mov [rbp - ORX_ARGS], rax   ; args[0] = self
    LOAD_NONE rax
    INCREF rax
    mov [rbp - ORX_ARGS + 8], rax   ; args[1] = None sentinel (skip override check)
    jmp object_method_reduce_ex.orx_dispatch
.or_bad_nargs:
    SET_EXC exc_TypeError_type, "object.__reduce__() takes no arguments"
    RET_NULL
    leave
    ret
END_FUNC object_method_reduce

;; ============================================================================
;; object_method_reduce_ex(rdi = args, rsi = nargs) -> rax = tuple Value
;; object.__reduce_ex__(self, protocol=0): invokes _reduce.object_reduce_ex.
;; Fails: 0
;; ============================================================================
DEF_FUNC object_method_reduce_ex, ORX_FRAME
    cmp rsi, 2
    jne .orx_nargs
    mov rax, [rdi]
    mov [rbp - ORX_ARGS], rax   ; args[0] = self
    push rdi
    sub rsp, 8
    mov rdi, [rdi + ARG1]
    extern obj_as_index
    call obj_as_index
    ERR_M1 .orx_fail
    add rsp, 8
    pop rdi
.orx_have_proto:
    push rax
    sub rsp, 8
    mov rdi, rax
    call val_from_i64
    add rsp, 8
    add rsp, 8                  ; the pushed protocol is not needed again
    mov [rbp - ORX_ARGS + 8], rax   ; args[1] = the protocol
.orx_dispatch:
    call object_reduce_impl
    test rax, rax
    jz .orx_failed
    mov rdi, rax
    lea rsi, [rbp - ORX_ARGS]
    mov edx, 2
    extern obj_call_n
    call obj_call_n             ; err: 0 goes to the caller as it stands
    push rax
    sub rsp, 8
    mov rdi, [rbp - ORX_ARGS + 8]
    DECREF_V rdi, rcx           ; the protocol int/None
    add rsp, 8
    pop rax
    leave
    ret

.orx_failed:
    mov rdi, [rbp - ORX_ARGS + 8]
    DECREF_V rdi, rcx
    SET_EXC exc_TypeError_type, "cannot pickle this object: _reduce is not available"
    jmp .orx_fail
.orx_nargs:
    SET_EXC exc_TypeError_type, "object.__reduce_ex__() takes exactly one argument"
.orx_fail:
    RET_NULL
    leave
    ret
END_FUNC object_method_reduce_ex

;; ============================================================================
;; object_reduce_impl() -> rax = _reduce.object_reduce_ex, borrowed, or 0
;;
;; Looked up lazily and cached for the life of the process, the way
;; co_ast_builder caches _ast._from_raw and for the same reason: builtins are
;; built long before the import system can run.
;; ============================================================================
section .data
omr_cached: dq 0
section .rodata
omr_mod:  db "_reduce", 0
omr_attr: db "object_reduce_ex", 0
section .text

;; object_reduce_impl() -> rax = _reduce.object_reduce_ex (borrowed) or 0
ORI_KEY   equ 8
ORI_MOD   equ 16
ORI_VAL   equ 24
ORI_FRAME equ 32            ; + 0 pushes = 32
DEF_FUNC_LOCAL object_reduce_impl, ORI_FRAME
    mov rax, [rel omr_cached]
    test rax, rax
    jnz .ori_out

    lea rdi, [rel omr_mod]
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov [rbp - ORI_KEY], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    extern import_module
    call import_module          ; err: its 0 is tested below, once the name is released
    mov [rbp - ORI_MOD], rax
    mov rdi, [rbp - ORI_KEY]
    call obj_decref
    mov rax, [rbp - ORI_MOD]
    test rax, rax
    jz .ori_fail

    lea rdi, [rel omr_attr]
    call str_from_cstr_heap
    mov [rbp - ORI_KEY], rax
    mov rdi, [rbp - ORI_MOD]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    extern dict_get
    call dict_get           ; err: a 0 goes to .ori_fail either way, with whatever is pending
    mov [rbp - ORI_VAL], rax
    mov rdi, [rbp - ORI_KEY]
    call obj_decref
    mov rdi, [rbp - ORI_MOD]
    call obj_decref             ; sys.modules keeps the module alive
    mov rax, [rbp - ORI_VAL]
    V_TEST_PTR rax, rdx
    ja .ori_fail
    mov [rel omr_cached], rax       ; cache owns ref from dict_get
.ori_out:
    leave
    ret
.ori_fail:
    xor eax, eax
    leave
    ret
END_FUNC object_reduce_impl

;; ============================================================================
;; object_method_init(rdi = args, rsi = nargs) -> rax = None Value
;; Fails: 0
extern str_from_cstr
OMI_SELF  equ 8
OMI_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC object_method_init, OMI_FRAME
    ; object.__init__(self, ...) does nothing -- but it does not accept
    ; anything either.  CPython's object_init refuses excess arguments
    ; unless the other half of the construction is overridden, so a class
    ; that defines neither __new__ nor __init__ cannot be handed any.
    cmp rsi, 1
    jbe .omi_done
    mov rax, [rdi]              ; self, a Value
    V_TEST_PTR rax, rcx
    ja .omi_done
    mov rdi, [rax + PyObject.ob_type]
    mov [rbp - OMI_SELF], rdi
    extern init_dunder_cstr
    lea rsi, [rel init_dunder_cstr]
    mov edx, PyTypeObject.tp_init
    extern type_defines_dunder
    call type_defines_dunder
    test eax, eax
    jnz .omi_own_init
    mov rdi, [rbp - OMI_SELF]
    extern new_dunder_cstr
    lea rsi, [rel new_dunder_cstr]
    mov edx, PyTypeObject.tp_new
    call type_defines_dunder
    test eax, eax
    jz .omi_no_args
.omi_done:
    RET_NONE
    leave
    ret

.omi_own_init:
    SET_EXC exc_TypeError_type, \
          "object.__init__() takes exactly one argument (the instance to initialize)"
    RET_NULL
    leave
    ret
.omi_no_args:
    mov rsi, [rbp - OMI_SELF]
    CSTRING rdi, \
        `\x01.__init__() takes exactly one argument (the instance to initialize)`
    call set_type_error_with_typename
    RET_NULL
    leave
    ret
END_FUNC object_method_init

;; object_method_str(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
DEF_FUNC object_method_str
    ; object.__str__ defers to __repr__, which is what CPython does.  It must
    ; not call obj_str: that dispatches back to tp_str, which looks up
    ; __str__, which finds this again.
    test rsi, rsi
    jz .oms_bad
    mov rdi, [rdi]
    call obj_repr               ; err: 0 returned directly to caller
    leave
    ret
.oms_bad:
    SET_EXC exc_TypeError_type, "__str__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC object_method_str

;; object_method_repr(rdi = args, rsi = nargs) -> rax = str Value
;; object.__repr__ is the *default* implementation, not a re-dispatch: it
;; writes "<module.qualname object at 0x...>" (matching instance_repr_default
;; and CPython's object_repr).  Calling obj_repr here would come back through
;; tp_repr to this same method.
;; Fails: 0
DEF_FUNC object_method_repr, 16
    cmp rsi, 1
    jne .omr_bad
    mov rdi, [rdi]
    test rdi, rdi
    jz .omr_plain
    V_TEST_PTR rdi, rax
    ja .omr_imm
    extern instance_repr_default
    call instance_repr_default
    leave
    ret

.omr_imm:
    ; Non-pointer Value (SmallInt / Float): format as "<int object at 0x...>".
    push rdi
    sub rsp, 8
    extern value_type
    call value_type
    add rsp, 8
    pop rdi
    xor esi, esi
    mov rdx, [rax + PyTypeObject.tp_name]
    extern obj_default_repr_named
    call obj_default_repr_named
    leave
    ret

.omr_plain:
    CSTRING rdi, "<object>"
    call str_from_cstr
    leave
    ret

.omr_bad:
    SET_EXC exc_TypeError_type, "__repr__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC object_method_repr

;; ============================================================================
;; object.__init_subclass__(cls) -> None
;; A no-op hook every class inherits, so that a real one can end with
;; `super().__init_subclass__()` -- which is how they are written.  Keywords
;; are an error here: whoever declared them should have consumed them.
;; Fails: 0
;; ============================================================================
DEF_FUNC object_method_init_subclass
    cmp rsi, 2
    jge .omis_bad
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.omis_bad:
    SET_EXC exc_TypeError_type, "__init_subclass__() takes no keyword arguments"
    RET_NULL
    leave
    ret
END_FUNC object_method_init_subclass

;; ============================================================================
;; A builtin's own __str__ and __repr__, reachable by name.
;;
;; They were not: `str.__str__` resolved through the MRO to object's, and enum
;; asks precisely that question -- "if member_type.__str__ is object.__str__,
;; use its __repr__ instead" -- so every StrEnum member printed as
;; <Names object>.  The thunk calls the *defining* type's slot, not the
;; argument's, which is what keeps it right on a subclass and out of the
;; recursion a re-dispatch would cause.  An immediate int or float has no
;; ob_type to read a slot from, so it goes through obj_repr, which knows them.
;; ============================================================================
%macro DEF_DUNDER_STRREPR 3     ; %1 = type prefix, %2 = tp_str or tp_repr, %3 = the dunder's own name
DEF_FUNC %1_method_%2
    cmp rsi, 1                  ; exactly self; an extra was accepted
    jne %%bad
    mov rdi, [rdi]
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING rcx, %3             ; %2 is the slot name, not the dunder's
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    V_TEST_PTR rdi, rax
    ja %%immediate
    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_%2]
    test rax, rax
    jz %%immediate
    call rax
    leave
    ret
%%immediate:
    call obj_repr
    leave
    ret
%%bad:
    ; CPython reports both counts, and counts self in neither.
    dec rsi                     ; rsi is still nargs on this path
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC %1_method_%2
%endmacro

;; A builtin container's __len__ and __iter__, reachable by name.  They were
;; slots and nothing else, so `cache.__len__` -- how functools' lru_cache reads
;; its size without paying for the len() call -- raised AttributeError.  Like
;; the str/repr thunks these read the *defining* type's slot, so a subclass
;; inherits the base's behaviour rather than re-dispatching into itself.
%macro DEF_DUNDER_LEN 1-2 0
DEF_FUNC %1_method_len
    cmp rsi, 1                  ; exactly self: an extra argument
    jne %%arity                 ; was silently accepted
    mov rdi, [rdi]
    lea rsi, [rel %1_type]
%ifnum %2
    xor edx, edx
%else
    lea rdx, [rel %2]
%endif
    CSTRING rcx, "__len__"

    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    lea rax, [rel %1_type]
    mov rcx, [rax + PyTypeObject.tp_as_mapping]
    test rcx, rcx
    jz %%seq
    mov rcx, [rcx + PyMappingMethods.mp_length]
    test rcx, rcx
    jnz %%have
%%seq:
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz %%bad
    mov rcx, [rcx + PySequenceMethods.sq_length]
    test rcx, rcx
    jz %%bad
%%have:
    call rcx
    ERR_M1 %%failed
    V_PACK_I64 rax, rdx
    leave
    ret
%%failed:
    xor eax, eax
    leave
    ret
%%arity:
    dec rsi
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
%%bad:
    SET_EXC exc_TypeError_type, "object has no len()"
    xor eax, eax
    leave
    ret
END_FUNC %1_method_len
%endmacro

;; ============================================================================
;; DEF_DUNDER_CALL type_prefix -- `__call__` in a callable builtin's tp_dict.
;
;; The stdlib asks by NAME.  collections.abc.Callable's __subclasshook__ is
;; _check_methods(C, "__call__"), which walks C.__mro__ looking in each
;; __dict__ -- so a type whose callability lives only in tp_call answered False
;; to isinstance(x, Callable), and every builtin, function and lambda did.
;
;; The thunk calls the DEFINING type's tp_call, captured here, and not the
;; argument's: reading it from the argument would send a subclass that
;; installed slot_tp_call straight back into itself.
;
;; Unlike __iter__ and __len__ this one is variadic.  args[0] is self and the
;; rest are already contiguous behind it, so they forward without a copy, and
;; `len.__call__([1,2,3])` is the same call as `len([1,2,3])`.
;; ============================================================================
DDC_ARGS  equ 8
DDC_N     equ 16
DDC_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
%macro DEF_DUNDER_CALL 1
DEF_FUNC %1_method_call, DDC_FRAME
    test rsi, rsi
    jz %%noself
    mov [rbp - DDC_ARGS], rdi
    mov [rbp - DDC_N], rsi

    mov rdi, [rdi]              ; self
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING rcx, "__call__"
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax                ; the receiver, checked

    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jz %%bad
    mov rsi, [rbp - DDC_ARGS]
    add rsi, 8                  ; the arguments after self
    mov rdx, [rbp - DDC_N]
    dec rdx
    call rax                    ; tp_call already answers one Value
    leave
    ret
%%bad:
    SET_EXC exc_TypeError_type, "object is not callable"
    xor eax, eax
    leave
    ret
%%noself:
    xor edi, edi
    xor edx, edx
    mov esi, 1
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC %1_method_call
%endmacro

; The callable builtins.  Every type with a tp_call needs one, or the ABC
; answers False for its instances.
extern method_type
extern method_wrapper_type
extern func_type
extern builtin_func_type
extern method_descriptor_type
extern wrapper_descriptor_type
extern staticmethod_type
extern type_type
DEF_DUNDER_CALL method
DEF_DUNDER_CALL method_wrapper
DEF_DUNDER_CALL func
DEF_DUNDER_CALL builtin_func
DEF_DUNDER_CALL method_descriptor
DEF_DUNDER_CALL wrapper_descriptor
DEF_DUNDER_CALL staticmethod
DEF_DUNDER_CALL type

%macro DEF_DUNDER_ITER 1-2 0
DEF_FUNC %1_method_iter
    cmp rsi, 1                  ; exactly self: an extra argument
    jne %%arity                 ; was silently accepted
    mov rdi, [rdi]
    lea rsi, [rel %1_type]
%ifnum %2
    xor edx, edx
%else
    lea rdx, [rel %2]
%endif
    CSTRING rcx, "__iter__"

    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_iter]
    test rax, rax
    jz %%bad
    call rax
    test rax, rax
    jz %%failed
    leave
    ret
%%failed:
    xor eax, eax
    leave
    ret
%%arity:
    dec rsi
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
%%bad:
    SET_EXC exc_TypeError_type, "object is not iterable"
    xor eax, eax
    leave
    ret
END_FUNC %1_method_iter
%endmacro

; range's type symbol is range_obj_type, so the generators that build
; `%1_type` need the alias.  It is a preprocessor name, not a second symbol.
%define range_type range_obj_type
extern range_obj_type

; list and tuple already have hand-written ones.
extern deque_type
extern deque_iter_type
extern deque_rev_iter_type
DEF_DUNDER_LEN deque
DEF_DUNDER_ITER deque
extern odict_type
extern odict_iter_type
extern odict_keys_view_type
extern odict_values_view_type
extern odict_items_view_type
DEF_DUNDER_ITER odict
DEF_DUNDER_LEN dict
DEF_DUNDER_LEN str
;; ============================================================================
;; DEF_DUNDER_NEXT %1 -- generates %1_method_next, the tp_dict entry for
;; %1_type's __next__.  (rdi = args, rsi = nargs) -> rax = a Value
;;
;; The stdlib asks for __next__ by NAME -- heapq.py does `next = it.__next__`
;; at module level -- and a slot with no matching tp_dict entry answers that
;; wrong.  This reads the DEFINING type's tp_iternext, never the argument's,
;; so a subclass that defines __next__ does not re-dispatch into itself.
;;
;; The exhaustion arm is builtin_next_fn's: a NULL from tp_iternext is a clean
;; stop OR a raise, and manufacturing a StopIteration without asking which
;; would report a dict mutated during iteration as the end of the dict.
;;
;; It SETS that StopIteration and answers NULL; it does not RAISE.  This said
;; the opposite, on the reasoning that the thunk is only ever called from a
;; live Python frame -- and that stopped being true the moment dunder_bind
;; learned not to prepend self to a bound method, because
;; `type("C", (), {"__next__": iter([1]).__next__})` then reaches this thunk
;; from slot_tp_iternext with no Python frame in between.  A RAISE there
;; unwinds to the nearest enclosing Python frame and straight past the wrapper
;; whose whole job is to turn a StopIteration back into exhaustion, so a `for`
;; over such an object never terminated.  Every caller of a builtin already
;; propagates a NULL with an exception pending, so the ordinary
;; `it.__next__()` is unchanged.
;; ============================================================================
DN_EXC   equ 8
DN_FRAME equ 32             ; + 0 pushes = 32, 16-aligned.  It was 24, so
                            ; every one of the twenty-two functions this macro
                            ; generates called dunder_require_self -- and then
                            ; tp_iternext, which for map and filter reaches
                            ; arbitrary Python -- eight bytes out.  lint's
                            ; check_alignment skips a DEF_FUNC inside a %macro,
                            ; so nothing saw it.

%macro DEF_DUNDER_NEXT 1
DEF_FUNC %1_method_next, DN_FRAME
    cmp rsi, 1                  ; exactly self
    jne %%arity
    mov rdi, [rdi]
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING rcx, "__next__"
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax

    DUNDER_EXC_SAVE [rbp - DN_EXC]
    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz %%bad
    call rax
    test rax, rax
    jz %%stop
    leave
    ret

%%stop:
    EXC_RAISED_SINCE [rbp - DN_EXC], rcx, %%failed
    xor esi, esi                ; a bare StopIteration: str(e) is ""
    extern exc_StopIteration_type
    lea rdi, [rel exc_StopIteration_type]
    extern exc_new
    call exc_new
    mov rdi, rax
    extern exc_install
    call exc_install            ; takes ownership; falls through to %%failed

%%failed:
    xor eax, eax
    leave
    ret

%%arity:
    dec rsi
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
%%bad:
    SET_EXC exc_TypeError_type, "object is not an iterator"
    xor eax, eax
    leave
    ret
END_FUNC %1_method_next
%endmacro

DEF_DUNDER_LEN set
DEF_DUNDER_LEN frozenset
DEF_DUNDER_LEN bytes
DEF_DUNDER_ITER dict
DEF_DUNDER_ITER list
DEF_DUNDER_ITER tuple
DEF_DUNDER_ITER str
DEF_DUNDER_ITER set
DEF_DUNDER_ITER frozenset
DEF_DUNDER_ITER bytes
DEF_DUNDER_LEN range
DEF_DUNDER_ITER range

;; ============================================================================
;; bytes_method_bytes(rdi = args, rsi = nargs) -> rax = a bytes, as a Value
;;
;; `bytes.__bytes__`, which CPython added in 3.11 so that bytes() over a
;; bytes-like object has a protocol to ask rather than a type to recognise.
;; Exact bytes answer with themselves; a subclass answers with an exact copy,
;; as CPython's bytes_bytes does.
;; Fails: 0
;; ============================================================================
DEF_FUNC bytes_method_bytes
    cmp rsi, 1
    jne .bdb_bad
    mov rdi, [rdi]
    lea rsi, [rel bytes_type]
    xor edx, edx
    CSTRING rcx, "__bytes__"
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    jne .bdb_copy
    INCREF rdi
    mov rax, rdi
    leave
    ret
.bdb_copy:
    mov rsi, [rdi + PyBytesObject.ob_size]
    lea rdi, [rdi + PyBytesObject.data]
    extern bytes_from_data
    call bytes_from_data
    leave
    ret
.bdb_bad:
    dec rsi
    xor edi, edi
    xor edx, edx
    call set_wrapper_arity
    RET_NULL
    leave
    ret
END_FUNC bytes_method_bytes

;; The builtin iterators, which had a tp_iternext and a tp_iter and no way
;; to reach either by name.  heapq.py's `next = it.__next__` and
;; inspect.py's `iter(lines).__next__` are what noticed.

extern list_iter_type
extern tuple_iter_type
extern range_iter_type
extern longrange_iter_type
extern str_iter_type
extern str_ascii_iter_type
extern bytes_iter_type
extern bytearray_iter_type
extern memoryview_iter_type
extern set_iter_type
extern dict_iter_type
extern dict_value_iter_type
extern dict_item_iter_type
extern dict_rev_iter_type
extern enumerate_iter_type
extern zip_iter_type
extern map_iter_type
extern filter_iter_type
extern callable_iter_type
extern seq_iter_type
extern csv_reader_type
extern reversed_iter_type
extern list_rev_iter_type
extern sre_scanner_type
extern scandir_iter_type

DEF_DUNDER_ITER list_iter
DEF_DUNDER_NEXT list_iter
DEF_DUNDER_ITER tuple_iter
DEF_DUNDER_NEXT tuple_iter
DEF_DUNDER_ITER range_iter
DEF_DUNDER_NEXT range_iter
DEF_DUNDER_ITER longrange_iter
DEF_DUNDER_NEXT longrange_iter
DEF_DUNDER_ITER str_iter
DEF_DUNDER_NEXT str_iter
DEF_DUNDER_ITER str_ascii_iter
DEF_DUNDER_NEXT str_ascii_iter
DEF_DUNDER_ITER bytes_iter
DEF_DUNDER_NEXT bytes_iter
DEF_DUNDER_ITER deque_iter
DEF_DUNDER_NEXT deque_iter
DEF_DUNDER_ITER odict_iter
DEF_DUNDER_NEXT odict_iter
DEF_DUNDER_ITER csv_reader
DEF_DUNDER_NEXT csv_reader
DEF_DUNDER_ITER deque_rev_iter
DEF_DUNDER_NEXT deque_rev_iter
DEF_DUNDER_ITER bytearray_iter
DEF_DUNDER_NEXT bytearray_iter
DEF_DUNDER_ITER memoryview_iter
DEF_DUNDER_NEXT memoryview_iter
DEF_DUNDER_ITER set_iter
DEF_DUNDER_NEXT set_iter
DEF_DUNDER_ITER dict_iter
DEF_DUNDER_NEXT dict_iter
DEF_DUNDER_ITER dict_value_iter
DEF_DUNDER_NEXT dict_value_iter
DEF_DUNDER_ITER dict_item_iter
DEF_DUNDER_NEXT dict_item_iter
DEF_DUNDER_ITER dict_rev_iter
DEF_DUNDER_NEXT dict_rev_iter
DEF_DUNDER_ITER enumerate_iter
DEF_DUNDER_NEXT enumerate_iter
DEF_DUNDER_ITER zip_iter
DEF_DUNDER_NEXT zip_iter
DEF_DUNDER_ITER map_iter
DEF_DUNDER_NEXT map_iter
DEF_DUNDER_ITER filter_iter
DEF_DUNDER_NEXT filter_iter
DEF_DUNDER_ITER callable_iter
DEF_DUNDER_NEXT callable_iter
DEF_DUNDER_ITER seq_iter
DEF_DUNDER_NEXT seq_iter
DEF_DUNDER_ITER reversed_iter
DEF_DUNDER_NEXT reversed_iter
DEF_DUNDER_ITER list_rev_iter
DEF_DUNDER_NEXT list_rev_iter
DEF_DUNDER_ITER sre_scanner
DEF_DUNDER_NEXT sre_scanner
DEF_DUNDER_ITER scandir_iter
DEF_DUNDER_NEXT scandir_iter

; A generator is its own iterator, and CPython's type says so by name.
extern gen_type
extern coro_type
extern async_gen_asend_type
DEF_DUNDER_ITER async_gen_asend
extern async_gen_athrow_type
DEF_DUNDER_ITER async_gen_athrow
DEF_DUNDER_ITER gen
; A coroutine's __await__ is the same thing under the name `await` uses.
DEF_DUNDER_ITER coro


;; A builtin number's unary dunders, reachable by name.  int and float had
;; none at all: `(-5).__abs__()` was an AttributeError, and -- worse -- an MRO
;; name lookup could not prefer int's operator over a later base's, because
;; int had nothing in its dict to find.  `class I(int, M)` with an M defining
;; __invert__ therefore installed M's, where CPython answers int's.
;;
;; Like the str/repr thunks these call the *defining* type's slot rather than
;; the argument's, which is what keeps a subclass out of its own recursion.
%macro DEF_DUNDER_UNARY 3       ; %1 = type prefix, %2 = suffix, %3 = nb_ field
DEF_FUNC %1_method_%2
    cmp rsi, 1
    jne %%bad
    mov rdi, [rdi]              ; args[0] = self, a Value
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING_DUNDER rcx, %2
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz %%bad
    mov rax, [rax + PyNumberMethods.%3]
    test rax, rax
    jz %%bad
    call rax
    leave
    ret
%%bad:
    ; CPython reports both counts, and counts self in neither.
    dec rsi                     ; rsi is still nargs on this path
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC %1_method_%2
%endmacro

;; ============================================================================
;; DEF_SEQ_DUNDER prefix, suffix, implementation
;;
;; The sequence operators, by name.  Two things separate these from
;; DEF_DUNDER_BINARY.
;;
;; CPython RAISES for an operand a sequence slot refuses -- [1].__add__(5) is
;; a TypeError where {}.__or__(5) is NotImplemented -- so the implementation's
;; own error is the answer, and is left to propagate.
;;
;; And every one of these implementations declines a SELF of the wrong type
;; through BINOP_REQUIRE_LEFT, which answers a NULL Value with nothing
;; pending.  A builtin's caller reads that as "it raised", finds no exception,
;; and falls over -- so list.__add__(5, []) has to be turned into the
;; TypeError CPython gives.
;;
;; Arity is not checked here.  It is in the registration, and
;; builtin_func_call rejects the wrong count before this is entered.
;; ============================================================================
%macro DEF_SEQ_DUNDER 3-4       ; %1 prefix, %2 suffix, %3 implementation,
                                ; %4 present = decline as NotImplemented
DEF_FUNC %1_method_%2, DB_FRAME
    cmp rsi, 2
    jne %%bad
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    mov [rbp - DB_RHS], rsi
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING_DUNDER rcx, %2
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    mov rsi, [rbp - DB_RHS]
    DUNDER_EXC_SAVE [rbp - DB_EXC]
    extern %3
    call %3
    test rax, rax
    jnz %%out
    EXC_RAISED_SINCE [rbp - DB_EXC], rcx, %%out
%if %0 >= 4
%ifidn %4,count
    ; A repetition whose count is not an index.  The OPERATOR words this as
    ; "can't multiply sequence by non-int of type 'str'"; the dunder called by
    ; name says what the count itself had to be, and CPython draws the same
    ; line.  The slots decline rather than raise so that `[1] * R()` can still
    ; reach R.__rmul__, and without this the decline came out of the dunder as
    ; a bare "unsupported operand type" -- or, where the dunder tail-jumps
    ; into the slot, as a NULL that bound nothing at all.
    mov rsi, [rbp - DB_RHS]
    extern set_seq_repeat_not_index
    call set_seq_repeat_not_index
    xor eax, eax
    leave
    ret
%else
    ; The implementation declined the pair without raising.  Called by name,
    ; that has to read as NotImplemented so the caller can try the reflected
    ; form; only the operator machinery turns a decline into a TypeError.
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
    leave
    ret
%endif
%endif
%%bad:
    SET_EXC exc_TypeError_type, "unsupported operand type"
    xor eax, eax
    leave
    ret
%%out:
    leave
    ret
END_FUNC %1_method_%2
%endmacro

;; The reflected sequence form: self is the RIGHT operand, and the slot is
;; called with the operands the way it expects them.  `2 * L` reaches
;; list.__rmul__(L, 2), and sq_repeat wants (L, 2).
%macro DEF_SEQ_RDUNDER 3-4      ; %1 prefix, %2 suffix, %3 implementation,
                                ; %4 = count: a decline is a bad count
DEF_FUNC %1_method_%2, DB_FRAME
    cmp rsi, 2
    jne %%bad
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    mov [rbp - DB_RHS], rsi
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING_DUNDER rcx, %2
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    mov rsi, [rbp - DB_RHS]
    DUNDER_EXC_SAVE [rbp - DB_EXC]
    extern %3
    call %3
    test rax, rax
    jnz %%out
    EXC_RAISED_SINCE [rbp - DB_EXC], rcx, %%out
%if %0 >= 4
    mov rsi, [rbp - DB_RHS]
    extern set_seq_repeat_not_index
    call set_seq_repeat_not_index
    xor eax, eax
    leave
    ret
%endif
%%bad:
    SET_EXC exc_TypeError_type, "unsupported operand type"
    xor eax, eax
    leave
    ret
%%out:
    leave
    ret
END_FUNC %1_method_%2
%endmacro

;; dunder_operand_is_str(rdi = Value) -> eax = 1 if str or subclass, else 0
;; What str and bytes accept on the other side of their reflected `%`.
global dunder_operand_is_str
DEF_FUNC_BARE dunder_operand_is_str    ; lint: exported (a DEF_DUNDER_* macro externs it)
    V_TEST_PTR rdi, rax
    ja .dois_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .dois_yes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .dois_no
.dois_yes:
    mov eax, 1
    ret
.dois_no:
    xor eax, eax
    ret
END_FUNC dunder_operand_is_str

;; dunder_operand_is_bytes(rdi = Value) -> eax = 1 if bytes/bytearray/subclass, else 0
global dunder_operand_is_bytes
DEF_FUNC_BARE dunder_operand_is_bytes    ; lint: exported (a DEF_DUNDER_* macro externs it)
    V_TEST_PTR rdi, rax
    ja .doib_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    je .doib_yes
    IS_TYPE rax, bytearray_type
    je .doib_yes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jz .doib_no
.doib_yes:
    mov eax, 1
    ret
.doib_no:
    xor eax, eax
    ret
END_FUNC dunder_operand_is_bytes

;; dunder_operand_any(rdi = Value) -> eax = 1
;; Anything at all: the dict and set slots validate both operands themselves
;; and decline a pair they do not want with a NULL Value, which
;; DEF_DUNDER_BINARY already turns into NotImplemented.
global dunder_operand_any
DEF_FUNC_BARE dunder_operand_any    ; lint: exported (a DEF_DUNDER_* macro externs it)
    mov eax, 1
    ret
END_FUNC dunder_operand_any

;; ============================================================================
;; DEF_DUNDER_BINARY prefix, suffix, nb_field, reflected
;;
;; The binary operator dunders, by name.  int.__add__ did not exist at all --
;; dir(int) was short by about forty names -- so a class delegating to it found
;; nothing, and the stdlib's habit of asking `hasattr(x, "__add__")` answered
;; no for the type it is truest of.
;;
;; The slot is the *defining* type's, as in DEF_DUNDER_UNARY: reading it off
;; the argument would send a subclass back into its own wrapper.  A reflected
;; form swaps the operands and calls the same slot, which is what nb_ slots
;; expect -- they take both operands and answer NotImplemented when the pair
;; is not theirs, so `int.__radd__(1, "x")` comes out right without a second
;; table.
;; ============================================================================
;; dunder_operand_is_int / _is_real -- what each type's binary dunders accept.
;; The SLOTS here coerce: int_add adds an int to a float quite happily, which
;; is what makes 1 + 2.5 work without a reflected step.  A dunder called by
;; name must not: CPython's int.__add__(1, 2.5) is NotImplemented, and code
;; that dispatches on that answer -- the numeric tower in fractions and
;; decimal does -- reads a computed 3.5 as "int handled it".
;; dunder_operand_is_int(rdi = Value) -> eax = 1 if int or subclass, else 0
global dunder_operand_is_int
DEF_FUNC_BARE dunder_operand_is_int
    jmp int_is_integer
END_FUNC dunder_operand_is_int

;; dunder_operand_is_real(rdi = Value) -> eax = 1 if int/float or subclass, else 0
global dunder_operand_is_real
DEF_FUNC dunder_operand_is_real, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    V_IS_FLOAT rdi, rax
    jb .doir_yes
    V_TEST_PTR rdi, rax
    ja .doir_int
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, float_type
    je .doir_yes
    mov rdi, rax
    lea rsi, [rel float_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jnz .doir_yes
.doir_int:
    mov rdi, rbx
    call int_is_integer
    pop rbx
    leave
    ret
.doir_yes:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC dunder_operand_is_real

;; ============================================================================
;; dunder_operand_is_complex(rdi = the other operand, a Value) -> eax = 1 when
;;   complex's binary dunders will take it
;;
;; A complex, or anything real.  The whole family was absent from complex's
;; tp_dict -- the operators worked through the slots, but
;; `hasattr(complex(1,2), "__add__")` was False, and the numeric tower asks by
;; name.
;; ============================================================================
global dunder_operand_is_complex
DEF_FUNC dunder_operand_is_complex, 8            ; 1 push, so rsp is 16-aligned; lint: exported (a DEF_DUNDER_* macro externs it)
    push rbx
    mov rbx, rdi
    V_TEST_PTR rdi, rax
    ja .doic_real
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, complex_type
    je .doic_yes
    mov rdi, rax
    lea rsi, [rel complex_type]
    call type_is_subtype
    test eax, eax
    jnz .doic_yes
.doic_real:
    mov rdi, rbx
    call dunder_operand_is_real
    pop rbx
    leave
    ret
.doic_yes:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC dunder_operand_is_complex

; The one frame slot these need: the exception pending before the slot ran.
DB_EXC   equ 8
DB_RHS   equ 16     ; the right operand, parked across the receiver check
; The three-argument form (pow with a modulus) rebuilds its argument array
; here, so a reflected dunder can swap the base and the exponent.  An
; argument array runs upward, so the three slots descend: DB_A0 is the lowest
; address and therefore args[0].
DB_A0    equ 40
DB_A1    equ 32
DB_A2    equ 24
DB_ARGV  equ 48             ; the three-argument form's args, across the operand check
DB_FRAME equ 48             ; + 0 pushes = 48, 16-aligned

;; %7, when given, is a three-argument form: pow() takes a modulus, and
;; `int.__pow__(5, 3)` is `pow(2, 5, 3)`.  It takes (args, nargs) as a builtin
;; does, so the reflected case has only to swap the first two before the call.
%macro DEF_DUNDER_BINARY 5-8 0, 0, 0 ; %1 prefix, %2 suffix, %3 nb_ field, %4 reflected, %5 operand check, %6 self check, %7 3-arg form, %8 check the operand in it
DEF_FUNC %1_method_%2, DB_FRAME
%ifnum %7
    cmp rsi, 2
    jne %%bad
%else
    cmp rsi, 3
    je %%three
    cmp rsi, 2
    jne %%bad
%endif
%if %4
    mov rsi, [rdi]              ; self is the right operand
    mov rdi, [rdi + 8]
%else
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
%endif

    ; Self has to be one of this type's, whichever side it arrived on:
    ; int.__radd__("x", 1) reaches the same slot as int.__add__.
%if %4
    mov [rbp - DB_RHS], rdi     ; the other operand; self is on the right
    mov rdi, rsi
    lea rsi, [rel %1_type]
%ifnum %6
    xor edx, edx
%else
    lea rdx, [rel %6]
%endif
    CSTRING_DUNDER rcx, %2
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rsi, rax
    mov rdi, [rbp - DB_RHS]
%else
    mov [rbp - DB_RHS], rsi
    lea rsi, [rel %1_type]
%ifnum %6
    xor edx, edx
%else
    lea rdx, [rel %6]
%endif
    CSTRING_DUNDER rcx, %2
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    mov rsi, [rbp - DB_RHS]
%endif

    ; The operand that is not self has to be one this type's dunder accepts.
    push rdi
    push rsi                    ; [rsp] = right, [rsp + 8] = left
%if %4
    mov rdi, [rsp + 8]
%else
    mov rdi, [rsp]
%endif
    extern %5
    call %5
    pop rsi
    pop rdi
    test eax, eax
    jz %%notimpl

    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz %%bad
    mov rax, [rax + PyNumberMethods.%3]
    test rax, rax
    jz %%bad
    DUNDER_EXC_SAVE [rbp - DB_EXC]
    call rax
    test rax, rax
    jnz %%out

    ; A slot declines a pair it does not want by answering NULL, and the
    ; operator machinery turns that into its TypeError.  A dunder called by
    ; name has to answer NotImplemented instead, so its caller can try the
    ; reflected form -- int.__add__(1, "x") is NotImplemented, not an error.
    EXC_RAISED_SINCE [rbp - DB_EXC], rcx, %%out
%%notimpl:
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
%%out:
    leave
    ret
%ifnnum %7
%%three:
%if %8
    ; int's slot declines a non-int operand before it ever looks at the
    ; modulus, so the dunder answers NotImplemented -- but float's checks the
    ; modulus first and raises, which is why only one of them tests here.
    ; The other operand is args[1] on both sides; self is args[0] either way.
    mov [rbp - DB_ARGV], rdi
    mov rdi, [rdi + 8]
    call %5
    mov rdi, [rbp - DB_ARGV]
    test eax, eax
    jz %%notimpl
    mov rax, [rdi + 16]
    LOAD_NONE rcx
    cmp rax, rcx
    je %%modulus_ok
%if %8 == 2
    SET_EXC exc_ValueError_type, "complex modulo"
    RET_NULL
    leave
    ret
%else
    mov rdi, rax
    call %5
    mov rdi, [rbp - DB_ARGV]
    test eax, eax
    jz %%notimpl
%endif
%%modulus_ok:
%endif
%if %4
    ; Reflected: self is the BASE's right operand, so the pair swaps.
    mov rax, [rdi]              ; self
    mov rcx, [rdi + 8]          ; the base
    mov [rbp - DB_A0], rcx
    mov [rbp - DB_A1], rax
    mov rax, [rdi + 16]         ; the modulus
    mov [rbp - DB_A2], rax
    lea rdi, [rbp - DB_A0]
%endif
    mov esi, 3
    extern %7
    call %7                     ; err: its 0 is this wrapper's own
    leave
    ret
%endif
%%bad:
    ; CPython reports both counts (counting self in neither) and uses slightly
    ; different wording for range-arity wrappers (" expected at most 2
    ; arguments, got 3"); ours reports the expected count.
    dec rsi                     ; rsi is still nargs on this path
    mov edi, 1
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC %1_method_%2
%endmacro

;; ============================================================================
;; DEF_DUNDER_DIVMOD prefix, suffix, reflected
;;
;; divmod has no nb_ slot filled on either numeric type -- the builtin drives
;; nb_floor_divide and nb_remainder itself -- so its dunder goes through the
;; builtin rather than through a slot.  The one thing that has to be kept is
;; the dunder's own answer for an operand it does not want: NotImplemented,
;; not a TypeError, so the caller can try the reflected form.
;; ============================================================================
%macro DEF_DUNDER_DIVMOD 4      ; %1 prefix, %2 suffix, %3 reflected, %4 operand check
DEF_FUNC %1_method_%2, 16
    cmp rsi, 2
    jne %%bad
    sub rsp, 16
%if %3
    mov rax, [rdi + 8]
    mov [rsp], rax
    mov rax, [rdi]
    mov [rsp + 8], rax
%else
    mov rax, [rdi]
    mov [rsp], rax
    mov rax, [rdi + 8]
    mov [rsp + 8], rax
%endif
    ; Self has to be one of this type's, whichever slot it landed in.
%if %3
    mov rdi, [rsp + 8]
%else
    mov rdi, [rsp]
%endif
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING_DUNDER rcx, %2
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet

    ; The operand that is not self has to be one this type accepts, as for
    ; the other binary dunders.  The reflected form already put self SECOND.
%if %3
    mov rdi, [rsp]
%else
    mov rdi, [rsp + 8]
%endif
    extern %4
    call %4
    test eax, eax
    jz %%notimpl
    mov rdi, rsp
    mov esi, 2
    extern builtin_divmod
    call builtin_divmod
    add rsp, 16
    leave
    ret
%%notimpl:
    add rsp, 16
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
    leave
    ret
%%bad:
    ; CPython reports both counts, and counts self in neither.
    dec rsi                     ; rsi is still nargs on this path
    mov edi, 1
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC %1_method_%2
%endmacro

;; __bool__ is the odd one: nb_bool answers 0 or 1 in eax, not a Value.
%macro DEF_DUNDER_BOOL 1
DEF_FUNC %1_method_bool
    cmp rsi, 1
    jne %%bad
    mov rdi, [rdi]
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING rcx, "__bool__"
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_as_number]
    test rax, rax
    jz %%bad
    mov rax, [rax + PyNumberMethods.nb_bool]
    test rax, rax
    jz %%bad
    call rax
    movsxd rax, eax             ; 0 or 1, or -1 with it raised
    ERR_M1 %%failed
    test eax, eax
    jz %%false
    extern bool_true
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
%%false:
    extern bool_false
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
%%failed:
    xor eax, eax
    leave
    ret
%%bad:
    ; CPython reports both counts, and counts self in neither.
    dec rsi                     ; rsi is still nargs on this path
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC %1_method_bool
%endmacro

DEF_DUNDER_UNARY int, neg, nb_negative
DEF_DUNDER_UNARY int, pos, nb_positive
DEF_DUNDER_UNARY int, abs, nb_absolute
DEF_DUNDER_UNARY int, invert, nb_invert
DEF_DUNDER_UNARY int, int, nb_int
DEF_DUNDER_UNARY int, float, nb_float
DEF_DUNDER_UNARY int, index, nb_index
DEF_DUNDER_UNARY int, trunc, nb_int

DEF_DUNDER_UNARY float, neg, nb_negative
DEF_DUNDER_UNARY float, pos, nb_positive
DEF_DUNDER_UNARY float, abs, nb_absolute
DEF_DUNDER_UNARY float, int, nb_int
DEF_DUNDER_UNARY float, float, nb_float
DEF_DUNDER_UNARY float, trunc, nb_int
DEF_DUNDER_BOOL float
; complex has an nb_bool of its own; only the by-name half was missing.
DEF_DUNDER_BOOL complex
; range and NoneType both carry nb_bool and neither could be asked for it by
; name.  `type(None).__bool__` is what test_descr reads to check that a type
; whose truth is fixed still says so through the protocol.
extern none_type
DEF_DUNDER_BOOL range
DEF_DUNDER_BOOL none

;; int's binary family, forward and reflected.
DEF_DUNDER_BINARY int, add, nb_add, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, sub, nb_subtract, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, mul, nb_multiply, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, mod, nb_remainder, 0, dunder_operand_is_int
DEF_DUNDER_DIVMOD int, divmod, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, pow, nb_power, 0, dunder_operand_is_int, 0, builtin_pow_fn, 1
DEF_DUNDER_BINARY int, lshift, nb_lshift, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, rshift, nb_rshift, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, and, nb_and, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, xor, nb_xor, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, or, nb_or, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, floordiv, nb_floor_divide, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, truediv, nb_true_divide, 0, dunder_operand_is_int
DEF_DUNDER_BINARY int, radd, nb_add, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rsub, nb_subtract, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rmul, nb_multiply, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rmod, nb_remainder, 1, dunder_operand_is_int
DEF_DUNDER_DIVMOD int, rdivmod, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rpow, nb_power, 1, dunder_operand_is_int, 0, builtin_pow_fn, 1
DEF_DUNDER_BINARY int, rlshift, nb_lshift, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rrshift, nb_rshift, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rand, nb_and, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rxor, nb_xor, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, ror, nb_or, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rfloordiv, nb_floor_divide, 1, dunder_operand_is_int
DEF_DUNDER_BINARY int, rtruediv, nb_true_divide, 1, dunder_operand_is_int

;; float's, which is the same list without the bitwise operators.
DEF_DUNDER_BINARY float, add, nb_add, 0, dunder_operand_is_real
DEF_DUNDER_BINARY float, sub, nb_subtract, 0, dunder_operand_is_real
DEF_DUNDER_BINARY float, mul, nb_multiply, 0, dunder_operand_is_real
DEF_DUNDER_BINARY float, mod, nb_remainder, 0, dunder_operand_is_real
DEF_DUNDER_DIVMOD float, divmod, 0, dunder_operand_is_real
DEF_DUNDER_BINARY float, pow, nb_power, 0, dunder_operand_is_real, 0, builtin_pow_fn
DEF_DUNDER_BINARY float, floordiv, nb_floor_divide, 0, dunder_operand_is_real
DEF_DUNDER_BINARY float, truediv, nb_true_divide, 0, dunder_operand_is_real
DEF_DUNDER_BINARY float, radd, nb_add, 1, dunder_operand_is_real
DEF_DUNDER_BINARY float, rsub, nb_subtract, 1, dunder_operand_is_real
DEF_DUNDER_BINARY float, rmul, nb_multiply, 1, dunder_operand_is_real
DEF_DUNDER_BINARY float, rmod, nb_remainder, 1, dunder_operand_is_real
DEF_DUNDER_DIVMOD float, rdivmod, 1, dunder_operand_is_real
DEF_DUNDER_BINARY float, rpow, nb_power, 1, dunder_operand_is_real, 0, builtin_pow_fn
DEF_DUNDER_BINARY float, rfloordiv, nb_floor_divide, 1, dunder_operand_is_real
DEF_DUNDER_BINARY float, rtruediv, nb_true_divide, 1, dunder_operand_is_real

;; complex.  Its operators went through the slots and nothing else, so
;; `complex(1,2).__add__` did not exist -- and a class that dispatches on
;; NotImplemented, as the numeric tower does, cannot ask a type that has no
;; __add__ to try.  There is no floordiv or mod: complex has neither.
DEF_DUNDER_BINARY complex, add, nb_add, 0, dunder_operand_is_complex
DEF_DUNDER_BINARY complex, sub, nb_subtract, 0, dunder_operand_is_complex
DEF_DUNDER_BINARY complex, mul, nb_multiply, 0, dunder_operand_is_complex
DEF_DUNDER_BINARY complex, truediv, nb_true_divide, 0, dunder_operand_is_complex
; The operand is checked before the modulus, as int's is: complex's slot
; declines a non-complex operand outright, so `z.__pow__("x", 0)` is
; NotImplemented rather than a complaint about the modulus.
DEF_DUNDER_BINARY complex, pow, nb_power, 0, dunder_operand_is_complex, 0, builtin_pow_fn, 2
DEF_DUNDER_BINARY complex, radd, nb_add, 1, dunder_operand_is_complex
DEF_DUNDER_BINARY complex, rsub, nb_subtract, 1, dunder_operand_is_complex
DEF_DUNDER_BINARY complex, rmul, nb_multiply, 1, dunder_operand_is_complex
DEF_DUNDER_BINARY complex, rtruediv, nb_true_divide, 1, dunder_operand_is_complex
DEF_DUNDER_BINARY complex, rpow, nb_power, 1, dunder_operand_is_complex, 0, builtin_pow_fn, 2
DEF_DUNDER_UNARY complex, neg, nb_negative
DEF_DUNDER_UNARY complex, pos, nb_positive
DEF_DUNDER_UNARY complex, abs, nb_absolute

;; ============================================================================
;; object's generic attribute dunders, and the two hooks
;;
;; All five were absent from the tree.  They are not protocol hooks here --
;; slot_table has no row for any of them and nothing looks one up -- so these
;; are the generic implementations by name and nothing more.  They are named
;; rather than registered as builtin_setattr directly so that the day
;; __setattr__ becomes a slot, the owner test in type_install_slots has a
;; function to recognise.
;; object_method_setattr(rdi = args, rsi = nargs) -> rax = None Value
;; ============================================================================
global object_method_setattr
DEF_FUNC_BARE object_method_setattr
    ; The GENERIC store, not builtin_setattr's dispatch through tp_setattr.
    ; Now that __setattr__ has a slot, that slot is the wrapper which called
    ; this, and re-entering it is unbounded recursion -- which is exactly what
    ; `object.__setattr__(self, k, v)` inside a __setattr__ does.
    extern object_generic_setattr
    jmp object_generic_setattr
END_FUNC object_method_setattr

;; object_method_delattr(rdi = args, rsi = nargs) -> rax = None Value
global object_method_delattr
DEF_FUNC_BARE object_method_delattr
    ; The generic delete, for the same reason as __setattr__ above.  A NULL
    ; value through the store is what a deletion is.
    extern object_generic_delattr
    jmp object_generic_delattr
END_FUNC object_method_delattr


;; ============================================================================
;; object_method_getattribute(rdi = args, rsi = nargs) -> rax = attr Value
;;
;; The ordinary resolution, with the object's own __getattribute__ NOT run: a
;; user's almost always ends in `return object.__getattribute__(self, attr)`,
;; and letting that re-enter the hook is an infinite regress.  CPython gets
;; this from slot dispatch, where calling object's slot cannot reach the
;; subclass's; here the object is named in a global that the first
;; instance_getattr for it consumes.
;; ============================================================================
OGA2_PREV  equ 8
OGA2_FRAME equ 16           ; + 0 pushes = 16
global object_method_getattribute
DEF_FUNC object_method_getattribute, OGA2_FRAME
    extern builtin_getattr
    mov rax, [gs:ThreadState.instance_getattr_skip]
    mov [rbp - OGA2_PREV], rax
    cmp rsi, 2
    jne .omg_plain
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .omg_plain
    mov [gs:ThreadState.instance_getattr_skip], rax
.omg_plain:
    call builtin_getattr        ; err: its 0 is this function's own, once the skip is restored
    mov rcx, [rbp - OGA2_PREV]
    mov [gs:ThreadState.instance_getattr_skip], rcx
    leave
    ret
END_FUNC object_method_getattribute

;; object.__getstate__(self) -> self.__dict__, the pair (dict, slots), or None
;;
;; CPython 3.11+ answers a two-tuple for a class with __slots__: (None,
;; {name: value}), or (the instance dict, {slots}) when it has both.  Only
;; the plain dict form was here, so every __slots__ class answered None and
;; pickling one through __getstate__ lost every slot it had.
;;
;; There is no name-carrying slot walk anywhere else -- instance_traverse and
;; instance_dealloc walk the same words by OFFSET, which is all they need --
;; so the names come from where they are actually recorded: the member
;; descriptors in each type's dict along the MRO.
;; Fails: 0
OGS_SELF  equ 8
OGS_DICT  equ 16
OGS_SLOTS equ 24
OGS_TUP   equ 32
OGS_FRAME equ 48            ; + 0 pushes = 48
global object_method_getstate
DEF_FUNC object_method_getstate, OGS_FRAME
    cmp rsi, 1
    jne .ogs_bad
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .ogs_none
    mov [rbp - OGS_SELF], rdi

    ; The instance dict, if this class has one.  An empty one is None, as
    ; CPython has it.
    mov qword [rbp - OGS_DICT], 0
    LOAD_INST_DICT rax, rdi, .ogs_no_dict
    test rax, rax
    jz .ogs_no_dict
    cmp qword [rax + PyDictObject.ob_size], 0
    je .ogs_no_dict
    mov [rbp - OGS_DICT], rax
    mov rdi, rax
    extern dict_materialize_private
    call dict_materialize_private
.ogs_no_dict:

    ; The slots: honor cls.__slotnames__ if present, else walk MRO slots.
    mov rdi, [rbp - OGS_SELF]
    extern object_collect_slotnames
    call object_collect_slotnames
    ERR_M1 .ogs_err
    test edx, edx
    jnz .ogs_have_slots
    mov rdi, [rbp - OGS_SELF]
    call object_collect_slots   ; -> rax = a dict, or 0 when there are none
.ogs_have_slots:
    mov [rbp - OGS_SLOTS], rax
    test rax, rax
    jnz .ogs_pair

    ; No slots: the plain dict form.
    mov rax, [rbp - OGS_DICT]
    test rax, rax
    jz .ogs_none
    INCREF rax
    leave
    ret

.ogs_pair:
    ; (dict_or_None, {slots}).  The tuple takes over the slots dict this
    ; built, and a reference to the instance dict.
    mov edi, 2
    extern tuple_new
    call tuple_new
    mov [rbp - OGS_TUP], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - OGS_DICT]
    test rcx, rcx
    jnz .ogs_pair_dict
    LOAD_NONE rcx
.ogs_pair_dict:
    INCREF rcx
    mov [rdx], rcx
    mov rcx, [rbp - OGS_SLOTS]
    mov [rdx + 8], rcx          ; the reference object_collect_slots returned
    mov rax, [rbp - OGS_TUP]
    leave
    ret
.ogs_none:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.ogs_bad:
    SET_EXC exc_TypeError_type, "__getstate__() takes no arguments"
.ogs_err:
    RET_NULL
    leave
    ret
END_FUNC object_method_getstate

;; ============================================================================
;; object_collect_slots(rdi = an instance) -> rax = a new dict of the slots
;; that are set, or 0 when there are none
;;
;; Walks the MRO, and each type's dict, for member descriptors -- which are
;; where a __slots__ name is recorded, one per slot, built by type_from_parts.
;; The value is read the way instance_getattr's .found_slot reads it,
;; including its convention that a 0 word means the slot was never assigned.
;;
;; CPython's order is the MRO's: the most derived class's slots first.
;; ============================================================================
OCS_SELF  equ 8
OCS_DICT  equ 16
OCS_TYPE  equ 24
OCS_WALK  equ 32
OCS_ENT   equ 40
OCS_DESCR equ 48
OCS_IDX   equ 56
OCS_VAL   equ 64
OCS_FRAME equ 64            ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL object_collect_slots, OCS_FRAME
    mov [rbp - OCS_SELF], rdi
    mov rax, [rdi + PyObject.ob_type]
    mov [rbp - OCS_TYPE], rax
    mov [rbp - OCS_WALK], rax
    mov qword [rbp - OCS_DICT], 0

.ocs_type_loop:
    mov rax, [rbp - OCS_WALK]
    test rax, rax
    jz .ocs_done
    ; Only a CLASS has __slots__.  A builtin's tp_dict holds member
    ; descriptors of its own -- func_type has one for __globals__ -- and
    ; taking those for slots made `f.__getstate__()` on a function answer a
    ; dict holding the whole module namespace.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .ocs_next_type
    ; Not rbx: that is the eval loop's bytecode IP, and this function does
    ; not save it.
    mov rdx, [rax + PyTypeObject.tp_dict]
    test rdx, rdx
    jz .ocs_next_type
    mov [rbp - OCS_ENT], rdx        ; save tp_dict ptr
    mov qword [rbp - OCS_IDX], 0

.ocs_entry_loop:
    mov r8, [rbp - OCS_ENT]
    OBJ_LOCK r8
    mov rax, [rbp - OCS_IDX]
    cmp rax, [r8 + PyDictObject.capacity]
    jge .ocs_unlock_next_type
    mov rcx, [r8 + PyDictObject.entries]
    test rcx, rcx
    jz .ocs_unlock_next_type
    imul rax, DICT_ENTRY_SIZE
    add rax, rcx
    mov rdx, [rax + DictEntry.key]
    test rdx, rdx
    jz .ocs_unlock_next_entry
    mov rax, [rax + DictEntry.value]
    V_TEST_PTR rax, rcx
    ja .ocs_unlock_next_entry
    extern member_descr_type
    lea rcx, [rel member_descr_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .ocs_unlock_next_entry

    ; Pin member descriptor under OBJ_LOCK(tp_dict), then release tp_dict
    ; before locking self (preserving instance -> dict lock order) so a
    ; concurrent slot write cannot free the slot Value before we INCREF it.
    INCREF rax
    mov [rbp - OCS_DESCR], rax
    OBJ_UNLOCK r8

    mov rcx, [rax + PyMemberDescrObject.md_offset]
    mov r8, [rbp - OCS_SELF]
    OBJ_LOCK r8
    SLOT_ADDR rdi, r8, rcx
    mov rdx, [rdi]
    test rdx, rdx
    jz .ocs_slot_empty
    INCREF_V rdx, rcx
    OBJ_UNLOCK r8
    mov [rbp - OCS_VAL], rdx

    ; Make the dict on the first slot that is actually set
    cmp qword [rbp - OCS_DICT], 0
    jne .ocs_have_dict
    extern dict_new
    call dict_new
    mov [rbp - OCS_DICT], rax
.ocs_have_dict:
    mov rax, [rbp - OCS_DESCR]
    mov rdx, [rbp - OCS_VAL]
    mov rsi, [rax + PyMemberDescrObject.md_name]
    mov rdi, [rbp - OCS_DICT]
    extern dict_set_str
    call dict_set_str           ; a dict made here, keyed by slot names
    mov rdi, [rbp - OCS_VAL]
    DECREF_V rdi, rcx
    mov rdi, [rbp - OCS_DESCR]
    call obj_decref
    jmp .ocs_next_entry

.ocs_slot_empty:
    OBJ_UNLOCK r8
    mov rdi, [rbp - OCS_DESCR]
    call obj_decref
    jmp .ocs_next_entry

.ocs_unlock_next_entry:
    OBJ_UNLOCK r8
.ocs_next_entry:
    inc qword [rbp - OCS_IDX]
    jmp .ocs_entry_loop

.ocs_unlock_next_type:
    OBJ_UNLOCK r8
.ocs_next_type:
    mov rax, [rbp - OCS_WALK]
    MRO_NEXT rax, [rbp - OCS_TYPE]
    mov [rbp - OCS_WALK], rax
    jmp .ocs_type_loop

.ocs_done:
    mov rax, [rbp - OCS_DICT]
    leave
    ret
END_FUNC object_collect_slots

;; object.__subclasshook__(cls, subclass) -> NotImplemented
;;
;; "I have no opinion", which is what the structural ABCs override and what
;; abc_subclasscheck reads as "fall through to the MRO".  It has been looking
;; for this name since it was written and silently finding nothing.
global object_method_subclasshook
DEF_FUNC object_method_subclasshook
    lea rax, [rel notimpl_singleton]
    INCREF rax
    leave
    ret
END_FUNC object_method_subclasshook

;; --- the container operators, by name ------------------------------------
;; hasattr(list, "__add__") was False, and so was every other one of these:
;; the slot was there and the name was not, so `operator`-style code and
;; anything that duck-types on a dunder could not see them.
;;
;; The split is CPython's own.  A sequence slot RAISES for an operand it
;; refuses, so those get the thunk; an nb_ slot declines with NULL and has to
;; answer NotImplemented, so those get the DEF_DUNDER_BINARY shape.
DEF_SEQ_DUNDER  list, add,   list_concat
DEF_SEQ_DUNDER  list, mul,   list_repeat, count
DEF_SEQ_RDUNDER list, rmul,  list_repeat, count
DEF_SEQ_DUNDER  list, imul,  list_inplace_repeat, count

DEF_SEQ_DUNDER  deque, add,  deque_concat
DEF_SEQ_DUNDER  deque, iadd, deque_inplace_concat
DEF_SEQ_DUNDER  deque, mul,  deque_repeat, count
DEF_SEQ_RDUNDER deque, rmul, deque_repeat, count
DEF_SEQ_DUNDER  deque, imul, deque_inplace_repeat, count

DEF_SEQ_DUNDER  str, add,      str_concat
DEF_SEQ_DUNDER  str, mul,      str_repeat, count
DEF_SEQ_RDUNDER str, rmul,     str_repeat, count
DEF_SEQ_DUNDER  str, mod,      str_mod
DEF_SEQ_DUNDER  str, getitem,  str_subscript

DEF_SEQ_DUNDER  bytes, add,     bytes_concat
DEF_SEQ_DUNDER  bytes, mul,     bytes_repeat, count
DEF_SEQ_RDUNDER bytes, rmul,    bytes_repeat, count
DEF_SEQ_DUNDER  bytes, mod,     bytes_mod
DEF_SEQ_DUNDER  bytes, getitem, bytes_subscript

DEF_SEQ_DUNDER  bytearray, add,   bytearray_concat
DEF_SEQ_DUNDER  bytearray, mul,   bytearray_repeat, count
DEF_SEQ_RDUNDER bytearray, rmul,  bytearray_repeat, count
DEF_SEQ_DUNDER  bytearray, iadd,  bytearray_inplace_concat
DEF_SEQ_DUNDER  bytearray, imul,  bytearray_inplace_repeat, count
DEF_SEQ_DUNDER  bytearray, mod,   bytearray_mod

;; The reflected `%` forms answer NotImplemented for anything that is not a
;; str (or bytes), rather than reading it as one.
DEF_DUNDER_BINARY str,       rmod, nb_remainder, 1, dunder_operand_is_str
DEF_DUNDER_BINARY bytes,     rmod, nb_remainder, 1, dunder_operand_is_bytes
DEF_DUNDER_BINARY bytearray, rmod, nb_remainder, 1, dunder_operand_is_bytes

;; dict and set decline through their slots, so the operand check has nothing
;; left to do.
DEF_DUNDER_BINARY dict, or,  nb_or, 0, dunder_operand_any
DEF_DUNDER_BINARY dict, ror, nb_or, 1, dunder_operand_any
DEF_SEQ_DUNDER    dict, ior, dict_nb_ior
DEF_DUNDER_BINARY odict, or,  nb_or, 0, dunder_operand_any
DEF_DUNDER_BINARY odict, ror, nb_or, 1, dunder_operand_any
DEF_SEQ_DUNDER    odict, ior, odict_ior

;; Set and frozenset each register their own eight operator descriptors so
;; each accepts only its own receiver type (rejecting e.g.
;; set.__and__(frozenset(...), ...), matching CPython).  The bodies are
;; identical apart from the receiver check: frozenset_type shares
;; set_number_methods, so both reach the same slots.
DEF_DUNDER_BINARY set, sub,  nb_subtract, 0, dunder_operand_any
DEF_DUNDER_BINARY set, rsub, nb_subtract, 1, dunder_operand_any
DEF_DUNDER_BINARY set, and,  nb_and,      0, dunder_operand_any
DEF_DUNDER_BINARY set, rand, nb_and,      1, dunder_operand_any
DEF_DUNDER_BINARY set, xor,  nb_xor,      0, dunder_operand_any
DEF_DUNDER_BINARY set, rxor, nb_xor,      1, dunder_operand_any
DEF_DUNDER_BINARY set, or,   nb_or,       0, dunder_operand_any
DEF_DUNDER_BINARY set, ror,  nb_or,       1, dunder_operand_any

;; The in-place four, which set really does have and frozenset really does
;; not.  These take the mutating nb_inplace_* slots directly rather than
;; going through DEF_DUNDER_BINARY's nb_ lookup, because a subclass reaching
;; the slot off its own type would re-enter this wrapper.
DEF_SEQ_DUNDER    set, iand, set_nb_iand, 1
DEF_SEQ_DUNDER    set, ior,  set_nb_ior, 1
DEF_SEQ_DUNDER    set, isub, set_nb_isub, 1
DEF_SEQ_DUNDER    set, ixor, set_nb_ixor, 1

DEF_DUNDER_BINARY frozenset, sub,  nb_subtract, 0, dunder_operand_any
DEF_DUNDER_BINARY frozenset, rsub, nb_subtract, 1, dunder_operand_any
DEF_DUNDER_BINARY frozenset, and,  nb_and,      0, dunder_operand_any
DEF_DUNDER_BINARY frozenset, rand, nb_and,      1, dunder_operand_any
DEF_DUNDER_BINARY frozenset, xor,  nb_xor,      0, dunder_operand_any
DEF_DUNDER_BINARY frozenset, rxor, nb_xor,      1, dunder_operand_any
DEF_DUNDER_BINARY frozenset, or,   nb_or,       0, dunder_operand_any
DEF_DUNDER_BINARY frozenset, ror,  nb_or,       1, dunder_operand_any

;; int_method_bool(rdi = args, rsi = nargs) -> rax = bool Value
;; int's nb_bool takes the (payload, tag) pair rather than a Value -- it hands
;; the pair straight to int_unwrap -- so it cannot go through the macro.
;; Fails: 0
DEF_FUNC int_method_bool
    REQUIRE_SELF int_type, "__bool__"
    cmp rsi, 1
    jne .idb_bad
    mov rdi, [rdi]
    extern int_bool
    call int_bool
    test eax, eax
    jz .idb_false
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.idb_false:
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.idb_bad:
    ; CPython reports both counts, and counts self in neither.
    dec rsi
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    RET_NULL
    leave
    ret
END_FUNC int_method_bool

DEF_DUNDER_STRREPR str, str, "__str__"
DEF_DUNDER_STRREPR str, repr, "__repr__"
DEF_DUNDER_STRREPR bytes, str, "__str__"
DEF_DUNDER_STRREPR bytes, repr, "__repr__"
DEF_DUNDER_STRREPR int, repr, "__repr__"
DEF_DUNDER_STRREPR float, repr, "__repr__"
DEF_DUNDER_STRREPR complex, repr, "__repr__"

; The containers, for the same reason and one more: pprint keys its dispatch
; table on the UNBOUND repr -- `_dispatch[list.__repr__] = _pprint_list`, and
; nine lines like it -- so while every one of these resolved through the MRO to
; object's, they all collapsed onto a single key holding whichever line ran
; last.  pprint then handed a list to the SimpleNamespace printer, which is
; where every `'list' object has no attribute '__dict__'` came from.
;
; __repr__ only: CPython gives none of these a __str__ of its own, and
; `list.__str__ is object.__str__` is a question enum asks.
extern namespace_type
extern mappingproxy_type
extern memoryview_type
extern dict_keys_view_type
extern dict_values_view_type
extern dict_items_view_type

DEF_DUNDER_STRREPR list, repr, "__repr__"
DEF_DUNDER_STRREPR tuple, repr, "__repr__"
DEF_DUNDER_STRREPR dict, repr, "__repr__"
DEF_DUNDER_STRREPR set, repr, "__repr__"
DEF_DUNDER_STRREPR frozenset, repr, "__repr__"
DEF_DUNDER_STRREPR bytearray, repr, "__repr__"
DEF_DUNDER_STRREPR deque, repr, "__repr__"
DEF_DUNDER_STRREPR odict, repr, "__repr__"
DEF_DUNDER_STRREPR bool, repr, "__repr__"
DEF_DUNDER_STRREPR range_obj, repr, "__repr__"
DEF_DUNDER_STRREPR slice, repr, "__repr__"
DEF_DUNDER_STRREPR type, repr, "__repr__"
DEF_DUNDER_STRREPR namespace, repr, "__repr__"
DEF_DUNDER_STRREPR mappingproxy, repr, "__repr__"
DEF_DUNDER_STRREPR memoryview, repr, "__repr__"
DEF_DUNDER_STRREPR dict_keys_view, repr, "__repr__"
DEF_DUNDER_STRREPR dict_values_view, repr, "__repr__"
DEF_DUNDER_STRREPR dict_items_view, repr, "__repr__"
extern classmethod_type
extern super_type
DEF_DUNDER_STRREPR bytearray, str, "__str__"
DEF_DUNDER_STRREPR classmethod, repr, "__repr__"
DEF_DUNDER_STRREPR staticmethod, repr, "__repr__"
DEF_DUNDER_STRREPR super, repr, "__repr__"
DEF_DUNDER_ITER memoryview
DEF_DUNDER_ITER dict_keys_view
DEF_DUNDER_ITER dict_values_view
DEF_DUNDER_ITER dict_items_view
DEF_DUNDER_ITER odict_keys_view
DEF_DUNDER_ITER odict_values_view
DEF_DUNDER_ITER odict_items_view
DEF_DUNDER_LEN dict_keys_view
DEF_DUNDER_LEN dict_values_view
DEF_DUNDER_LEN dict_items_view

;; ############################################################################
;;                         SET METHODS
;; ############################################################################

;; ============================================================================
;; Slot-backed dunder methods
;;
;; The operators reach the type slots directly, but the methods themselves
;; were absent from most builtin type dicts, so `dict.__setitem__` and
;; `ref.__hash__` -- both of which collections and weakref bind at class
;; definition time -- raised AttributeError.  One implementation per slot,
;; dispatching through whatever the receiver's type provides.
;; ============================================================================

;; object.__eq__ / __ne__ / __hash__ and the ordering four.
;;
;; These must not go back through the comparison protocol: a heaptype's
;; tp_richcompare looks __eq__ up in the MRO, finds object's, and if that
;; re-entered the protocol the two would call each other forever.  CPython's
;; are self-contained for the same reason -- identity for __eq__, the type's
;; own EQ slot for __ne__, the address for __hash__.

;; Like __ne__, this defers to the type's own comparison before falling back to
;; identity.  It is reached only when nothing in the MRO defines __eq__ by name,
;; which for a builtin means its answer lives in tp_richcompare -- so comparing
;; addresses here made `a.__eq__(b)` return NotImplemented for two equal tuples.
;; CPython's constant folding shares one empty tuple, which hid it from every
;; test that spelled the operands out.

;; ============================================================================
;; object.__lt__ / __le__ / __gt__ / __ge__ -> NotImplemented, always
;;
;; CPython has all four, and they exist so that a class can call up to them
;; and so that dir(object) is complete.  They were left out here because a
;; builtin subclass looks __lt__ up in its MRO and would find object's
;; NotImplemented before reaching the base type's own comparison -- which is
;; exactly the problem type_install_slots' owner test solves: the dunder was
;; supplied by a type that is not a heaptype, so no wrapper is installed over
;; it and the subclass keeps its base's real slot.  That is what makes these
;; four safe -- `sorted([L([2]), L([1])])` on a list subclass still sorts by
;; contents.
;; ============================================================================
%macro DEF_OBJECT_ORDERING 1
DEF_FUNC object_method_%1
    cmp rsi, 2
    jne %%bad
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
    leave
    ret
%%bad:
    ; CPython reports both counts, and counts self in neither.
    dec rsi                     ; rsi is still nargs on this path
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC object_method_%1
%endmacro

DEF_OBJECT_ORDERING lt
DEF_OBJECT_ORDERING le
DEF_OBJECT_ORDERING gt
DEF_OBJECT_ORDERING ge

;; object_method_eq(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
DEF_FUNC object_method_eq, 8        ; + 1 push = 16, 16-aligned
    push rbx
    cmp rsi, 2
    jne .ome_error
    mov rbx, [rdi + ARG1]          ; other
    mov rdi, [rdi]              ; self
    V_TEST_PTR rdi, rax
    ja .ome_identity
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_richcompare]
    test rax, rax
    jz .ome_identity
    ; ...but not when that slot is the generic dispatcher.  It looks __eq__ up
    ; by name, walks to object's, and arrives back here -- unbounded recursion
    ; for any class defining a comparison other than __eq__ (a class that
    ; defines __eq__ never reaches this method at all).  __ne__ takes the same
    ; route through here, so both == and != segfaulted.
    extern slot_tp_richcompare
    lea rcx, [rel slot_tp_richcompare]
    cmp rax, rcx
    je .ome_identity
    mov rsi, rbx
    mov edx, CMP_EQ
    call rax
    ERR_PENDING .ome_failed
    test rax, rax
    jz .ome_notimpl
    pop rbx
    leave
    ret
.ome_failed:
    RET_NULL
    pop rbx
    leave
    ret
.ome_notimpl:
    lea rax, [rel notimpl_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.ome_identity:
    cmp rdi, rbx
    je .ome_true_pop
    lea rax, [rel notimpl_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.ome_true_pop:
    RET_TRUE
    pop rbx
    leave
    ret
.ome_error:
    SET_EXC exc_TypeError_type, "__eq__() takes exactly one argument"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC object_method_eq

;; object_method_ne(rdi = args, rsi = nargs) -> rax = bool or NotImplemented Value
;; __ne__ delegates to the type's own EQ comparison and inverts it, so a class
;; that defines only __eq__ still gets a correct !=.
;; Fails: 0
DEF_FUNC object_method_ne, 8        ; + 1 push = 16, 16-aligned
    push rbx
    cmp rsi, 2
    jne .omn_error
    mov rbx, [rdi + ARG1]          ; other
    mov rdi, [rdi]              ; self
    V_TEST_PTR rdi, rax
    ja .omn_identity
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_richcompare]
    test rax, rax
    jz .omn_identity
    mov rsi, rbx
    mov edx, CMP_EQ
    call rax
    ERR_PENDING .omn_failed
    test rax, rax
    jz .omn_notimpl
    CMP_SYM rax, notimpl_singleton
    je .omn_release_notimpl
    push rax
    sub rsp, 8
    mov rdi, rax
    call obj_is_true            ; err: tested as rbx below, once the answer is released
    mov rbx, rax
    mov rdi, [rsp + 8]
    DECREF_V rdi, rdx
    add rsp, 16
    cmp rbx, -1                 ; never an answer: __bool__ raised
    je .omn_failed
    test ebx, ebx
    jz .omn_true
    lea rax, [rel bool_false]
    jmp .omn_out
.omn_true:
    lea rax, [rel bool_true]
    jmp .omn_out
.omn_release_notimpl:
    mov rdi, rax
    call obj_decref
.omn_notimpl:
    lea rax, [rel notimpl_singleton]
    jmp .omn_out
.omn_identity:
    ; No tp_richcompare to delegate to, so this stands in for object's own
    ; __eq__ and inverts it: identity is the only thing it answers True to,
    ; and everything else is NotImplemented -- a DECLINE, which is what lets
    ; the other operand's __ne__ be asked.  Answering True here made
    ; `R() != Ord()` True where CPython calls Ord.__ne__, for every plain
    ; class with no comparison of its own.
    cmp rdi, rbx
    jne .omn_notimpl
.omn_same:
    lea rax, [rel bool_false]
.omn_out:
    INCREF rax
    pop rbx
    leave
    ret
.omn_failed:
    RET_NULL
    pop rbx
    leave
    ret
.omn_error:
    SET_EXC exc_TypeError_type, "__ne__() takes exactly one argument"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC object_method_ne

;; object_method_hash(rdi = args, rsi = nargs) -> rax = int Value
;; object.__hash__(self) -- the address, which is what obj_hash falls back to
;; when a type has no tp_hash, reached directly so a heaptype's slot cannot
;; bounce back into itself.
;;
;; Unpacks args[0] before calling object_hash so pointer addresses are hashed
;; directly and immediate ints are not double-biased (the bias belongs only on
;; the return Value).
;; Fails: 0
DEF_FUNC object_method_hash
    cmp rsi, 1
    jl .omh_error
    mov rdi, [rdi]
    V_IS_INT rdi, rdx
    jae .omh_imm_int
    V_IS_FLOAT rdi, rdx
    jb .omh_imm_float
    extern object_hash
    call object_hash
    mov rdi, rax                ; boxed, not biased: see DEF_DUNDER_HASH
    call val_from_i64
    leave
    ret
.omh_imm_int:
    V_TO_I64 rdi
    call val_from_i64
    leave
    ret
.omh_imm_float:
    V_TO_F64 rdi
    call val_from_i64
    leave
    ret
.omh_error:
    SET_EXC exc_TypeError_type, "__hash__() takes no arguments"
    RET_NULL
    leave
    ret
END_FUNC object_method_hash


;; ============================================================================
;; dict.__getitem__ / __setitem__ / __delitem__
;;
;; These call dict's own implementation rather than dispatching through the
;; instance's mp_ass_subscript.  A dict subclass that overrides __setitem__ has
;; a wrapper in that slot, so a virtual dispatch here turns
;; `super().__setitem__(k, v)` -- the ordinary way to write such an override --
;; into unbounded recursion.  `dict.__setitem__` means dict's, exactly as it
;; does in CPython, where it is a slot wrapper bound to dict.
;; ============================================================================





;; generic_method_hash(rdi = args, rsi = nargs) -> rax = int Value (args[0]=self)
;; Fails: 0
DEF_FUNC generic_method_hash
    cmp rsi, 1
    jne .gmh_error
    mov rdi, [rdi]
    extern obj_hash
    call obj_hash
    ERR_M1 .gmh_raised
    mov rdi, rax                ; boxed, not biased: see DEF_DUNDER_HASH
    call val_from_i64
    leave
    ret
.gmh_raised:
    RET_NULL
    leave
    ret
.gmh_error:
    SET_EXC exc_TypeError_type, "__hash__() takes no arguments"
    RET_NULL
    leave
    ret
END_FUNC generic_method_hash

;; ============================================================================
;; DEF_DUNDER_HASH prefix
;;
;; T.__hash__(x) calling the DEFINING type's tp_hash, the same rule
;; DEF_DUNDER_STRREPR and DEF_DUNDER_UNARY follow -- so a subclass reaches
;; the base's hash rather than re-entering its own.
;;
;; Nothing but object registered __hash__, so every builtin resolved the name
;; through the MRO to object's, which answers the ADDRESS:
;; str.__hash__('a') was 403506976 and float.__hash__(1.25) was 1.25.  The
;; stdlib binds these by name -- `__hash__ = tuple.__hash__` in a mixin is
;; ordinary -- and got object's every time.
;; ============================================================================
%macro DEF_DUNDER_HASH 1
DEF_FUNC %1_method_hash
    test rsi, rsi
    jz %%bad
    cmp rsi, 1
    jne %%bad
    mov rdi, [rdi]
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING rcx, "__hash__"
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_hash]
    test rax, rax
    jz %%bad
    call rax
    ERR_M1 %%failed
    ; A hash is a full int64 and most of them fall outside the +-2^50 an
    ; immediate holds, so it has to be boxed rather than biased: adding
    ; V_INT_BIAS to a large one lands in the float range, and
    ; str.__hash__('a') came out as -1.6e-80.
    mov rdi, rax
    call val_from_i64
    leave
    ret
%%failed:
    xor eax, eax
    leave
    ret
%%bad:
    dec rsi
    xor edi, edi
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC %1_method_hash
%endmacro

;; ============================================================================
;; DEF_DUNDER_RICHCMP prefix, suffix, PY_op
;;
;; T.__eq__(a, b) calling the DEFINING type's tp_richcompare -- the same rule
;; DEF_DUNDER_HASH above and DEF_DUNDER_STRREPR follow, so a subclass reaches
;; the base's comparison rather than re-entering its own.
;;
;; No builtin registered __eq__ or __ne__ at all, so every one resolved the
;; name through the MRO to object's, which compares identities:
;; `int.__eq__ is object.__eq__` was True where CPython says False, and
;; dict.__eq__(d, e) answered NotImplemented where CPython compares the
;; contents.  == itself was always right -- it goes through tp_richcompare --
;; so this is the by-name half, and the stdlib asks by name:
;; `__eq__ = dict.__eq__` in a mixin is ordinary.
;; ============================================================================
%macro DEF_DUNDER_RICHCMP 3     ; %1 prefix, %2 suffix, %3 the PY_ op
DEF_FUNC %1_method_%2, DB_FRAME
    cmp rsi, 2
    jne %%bad
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    mov [rbp - DB_RHS], rsi
    lea rsi, [rel %1_type]
    xor edx, edx
    CSTRING_DUNDER rcx, %2
    extern dunder_require_self
    call dunder_require_self
    ERR_NULL require_self_refused       ; nothing is held yet
    mov rdi, rax
    mov rsi, [rbp - DB_RHS]

    lea rax, [rel %1_type]
    mov rax, [rax + PyTypeObject.tp_richcompare]
    test rax, rax
    jz %%notimpl
    mov edx, %3
    DUNDER_EXC_SAVE [rbp - DB_EXC]
    call rax
    test rax, rax
    jnz %%out

    ; A slot declines with a NULL Value; by name that has to be
    ; NotImplemented, so the caller can try the reflected form.
    EXC_RAISED_SINCE [rbp - DB_EXC], rcx, %%out
%%notimpl:
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
%%out:
    leave
    ret
%%bad:
    ; CPython reports both counts, and counts self in neither.
    dec rsi                     ; rsi is still nargs on this path
    mov edi, 1
    xor edx, edx                ; check_num_args' wording, with no gap
    extern set_wrapper_arity
    call set_wrapper_arity
    xor eax, eax
    leave
    ret
END_FUNC %1_method_%2
%endmacro

;; All six, because every one of them is the same call with a different op
;; and CPython gives all six to each of these types.  A type whose slot has
;; no ordering -- dict -- answers NotImplemented for the four, which is what
;; its slot already does.
%macro DEF_RICHCMP_PAIR 1
DEF_DUNDER_RICHCMP %1, eq, PY_EQ
DEF_DUNDER_RICHCMP %1, ne, PY_NE
DEF_DUNDER_RICHCMP %1, lt, PY_LT
DEF_DUNDER_RICHCMP %1, le, PY_LE
DEF_DUNDER_RICHCMP %1, gt, PY_GT
DEF_DUNDER_RICHCMP %1, ge, PY_GE
%endmacro

DEF_RICHCMP_PAIR int
DEF_RICHCMP_PAIR str
DEF_RICHCMP_PAIR float
DEF_RICHCMP_PAIR bytes
DEF_RICHCMP_PAIR tuple
DEF_RICHCMP_PAIR dict
DEF_RICHCMP_PAIR list
DEF_RICHCMP_PAIR set
DEF_RICHCMP_PAIR frozenset

DEF_RICHCMP_PAIR bytearray
DEF_RICHCMP_PAIR complex
DEF_RICHCMP_PAIR memoryview
DEF_RICHCMP_PAIR slice
DEF_RICHCMP_PAIR deque
DEF_RICHCMP_PAIR odict
DEF_RICHCMP_PAIR range
DEF_DUNDER_HASH range
DEF_DUNDER_HASH memoryview

DEF_DUNDER_HASH int
DEF_DUNDER_HASH str
DEF_DUNDER_HASH float
DEF_DUNDER_HASH bytes
DEF_DUNDER_HASH tuple
DEF_DUNDER_HASH complex
extern bool_type
extern slice_type
DEF_DUNDER_HASH bool
DEF_DUNDER_HASH slice

;; ============================================================================
;; generic_method_contains(args, nargs) -> bool
;; args[0]=self, args[1]=item
;;
;; `x in c` reaches sq_contains directly, but the method itself was never in
;; any type's dict, so `frozenset(names).__contains__` -- keyword.py's
;; iskeyword, among others -- raised AttributeError.  One implementation
;; serves every type that has the slot.
;; Fails: 0
;; ============================================================================
DEF_FUNC generic_method_contains
    cmp rsi, 2
    jne .gmc_error
    mov rax, [rdi]              ; self
    V_TEST_PTR rax, rcx
    ja .gmc_error
    mov rcx, [rax + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .gmc_error
    mov rcx, [rcx + PySequenceMethods.sq_contains]
    test rcx, rcx
    jz .gmc_error
    mov rsi, [rdi + ARG1]          ; the item, as a Value
    mov rdi, rax
    call rcx
    movsxd rax, eax             ; 0 or 1, or -1 with it raised
    ERR_M1 .gmc_failed
    test eax, eax
    jz .gmc_false
    RET_TRUE
    leave
    ret
.gmc_failed:
    RET_NULL
    leave
    ret
.gmc_false:
    RET_FALSE
    leave
    ret
.gmc_error:
    SET_EXC exc_TypeError_type, "__contains__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC generic_method_contains

;; ============================================================================
;; new_from_slot(rdi = the type this __new__ belongs to, rsi = args,
;;               rdx = nargs) -> Value
;;
;; The __new__ for a builtin that keeps its constructor in tp_new and has no
;; entry of its own in tp_dict.  `weakref.ref` was the costly one: KeyedRef
;; does `super().__new__(type, ob, callback)`, that found object.__new__
;; instead, and object refuses extra arguments for a type whose real
;; constructor is elsewhere -- so WeakValueDictionary, and everything in the
;; standard library above it, could not be built.
;;
;; The slot called is the OWNER's, taken from rdi, never the argument's.  A
;; subclass that defines __new__ in Python has its own entry ahead of this one
;; in the MRO; reaching for cls->tp_new here would re-enter that and recurse.
;; The owner's constructor already takes the class to build as its first
;; argument, which is how a subclass instance still comes out.
;; ============================================================================
;; ============================================================================
;; new_check_class(rdi = the type this __new__ belongs to, rsi = args,
;;                 rdx = nargs) -> rax = args[0], the class to build
;; Fails: 0
;;
;; The three things CPython's tp_new_wrapper checks before any __new__ runs,
;; in its order and with its wording: there is a first argument, it is a type,
;; and it is a subtype of the type whose __new__ was reached.  Skipping the
;; last one is not a message-quality question -- `list.__new__(dict)` built a
;; DICT and handed it back as the result of list's constructor, and every
;; container and scalar __new__ in this tree did that.
;; ============================================================================
extern type_check_is_class
extern set_new_bad_class
NCC_OWNER equ 8
NCC_ARGS  equ 16
NCC_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC new_check_class, NCC_FRAME
    push rbx
    mov [rbp - NCC_OWNER], rdi
    mov [rbp - NCC_ARGS], rsi
    mov rbx, rdi

    test rdx, rdx
    jz .ncc_no_arg

    mov rdi, [rsi]                      ; cls
    call type_check_is_class
    test eax, eax
    jz .ncc_not_type

    mov rsi, [rbp - NCC_ARGS]
    mov rdi, [rsi]
    mov rsi, rbx
    call type_is_subtype
    test eax, eax
    jz .ncc_not_subtype

    ; ...and the constructor that would actually run for it has to be the one
    ; being asked for.  `int.__new__(bool)` is a subtype call and still wrong:
    ; bool builds itself, so int's constructor would make an int wearing
    ; bool's name.  CPython compares the two tp_new slots and so does this.
    mov rax, [rbp - NCC_ARGS]
    mov rdi, [rax]
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .ncc_static                      ; cls is static: its own slot answers
    ; Walk cls's MRO to find its solid base (first static base other than
    ; object_type, else object_type). Matches CPython's solid_base() check so
    ; mixin subclasses like `class Color(MixIn, int, Enum)` see `int` instead
    ; of MixIn's `object` tp_base.
    mov rcx, [rdi + PyTypeObject.tp_mro]
    test rcx, rcx
    jz .ncc_walk_base
    mov r8, [rcx + PyTupleObject.ob_size]
    mov r9, [rcx + PyTupleObject.ob_item]
    extern object_type
    lea r10, [rel object_type]
    xor r11d, r11d
.ncc_mro_loop:
    cmp r11, r8
    jge .ncc_mro_object
    mov rdx, [r9 + r11*8]
    test qword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .ncc_mro_next
    cmp rdx, r10
    je .ncc_mro_next
    mov rax, [rdx + PyTypeObject.tp_new]
    jmp .ncc_check_new
.ncc_mro_next:
    inc r11
    jmp .ncc_mro_loop
.ncc_mro_object:
    xor edx, edx
    mov rax, [r10 + PyTypeObject.tp_new]
    jmp .ncc_check_new
.ncc_walk_base:
    extern base_slot
    mov rsi, PyTypeObject.tp_new
    call base_slot                      ; fallback when tp_mro is absent
    xor edx, edx
.ncc_check_new:
    test rax, rax
    jz .ncc_ok                          ; no static base with one at all
    cmp rax, [rbx + PyTypeObject.tp_new]
    je .ncc_ok
    ; OrderedDict inherits dict's __new__, though its own constructor is the
    ; one its type is called through.
    CMP_SYM rdx, odict_type
    jne .ncc_not_safe
    lea rdx, [rel dict_type]
    mov rax, [rdx + PyTypeObject.tp_new]
    jmp .ncc_check_new
.ncc_static:
    mov rdx, rdi
    mov rax, [rdi + PyTypeObject.tp_new]
    jmp .ncc_check_new
.ncc_ok:
    mov rax, [rbp - NCC_ARGS]
    mov rax, [rax]
    pop rbx
    leave
    ret

.ncc_not_safe:
    mov rdi, rbx
    mov rsi, [rbp - NCC_ARGS]
    mov rsi, [rsi]
    mov edx, 3
    call set_new_bad_class
    jmp .ncc_fail
.ncc_no_arg:
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call set_new_bad_class
    jmp .ncc_fail
.ncc_not_type:
    mov rdi, rbx
    mov rsi, [rbp - NCC_ARGS]
    mov rsi, [rsi]
    mov edx, 1
    call set_new_bad_class
    jmp .ncc_fail
.ncc_not_subtype:
    mov rdi, rbx
    mov rsi, [rbp - NCC_ARGS]
    mov rsi, [rsi]
    mov edx, 2
    call set_new_bad_class
.ncc_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC new_check_class

;; ============================================================================
;; new_from_slot(rdi = the type this __new__ belongs to, rsi = args,
;;               rdx = nargs) -> Value
;;
;; The __new__ for a builtin that keeps its constructor in tp_new and has no
;; entry of its own in tp_dict.  `weakref.ref` was the costly one: KeyedRef
;; does `super().__new__(type, ob, callback)`, that found object.__new__
;; instead, and object refuses extra arguments for a type whose real
;; constructor is elsewhere -- so WeakValueDictionary, and everything in the
;; standard library above it, could not be built.
;;
;; The slot called is the OWNER's, taken from rdi, never the argument's.  A
;; subclass that defines __new__ in Python has its own entry ahead of this one
;; in the MRO; reaching for cls->tp_new here would re-enter that and recurse.
;; The owner's constructor already takes the class to build as its first
;; argument, which is how a subclass instance still comes out.
;; Fails: 0
;; ============================================================================
DEF_FUNC new_from_slot, 8               ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi                        ; the owning type
    mov r12, rsi                        ; args
    mov r13, rdx                        ; nargs

    call new_check_class                ; refuses in three ways
    ERR_NULL .nfs_fail

    mov rax, [rbx + PyTypeObject.tp_new]
    test rax, rax
    jz .nfs_no_ctor                     ; an owner with no constructor at all

    mov rdi, [r12]                      ; cls
    lea rsi, [r12 + ARG1]                  ; the arguments after cls
    lea rdx, [r13 - 1]
    pop r13
    pop r12
    pop rbx
    leave
    jmp rax                             ; the slot returns a Value already

.nfs_no_ctor:
    mov rdi, rbx
    mov rsi, [r12]
    mov edx, 2
    call set_new_bad_class
.nfs_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC new_from_slot

;; ============================================================================
;; The per-type __new__ entry points.
;;
;; container_method_new serves list, tuple, dict, set and frozenset, and
;; scalar_method_new serves int, str, float and complex: one body each,
;; because what they do is decided by the class argument's own flags.  That is
;; also why neither could check the argument -- a shared body does not know
;; which type's dict it was reached through, and "is dict a subtype of list"
;; is a question about the OWNER.  So each type gets four lines that name it,
;; and `list.__new__(dict)` stops answering `{}`.
;; ============================================================================
%macro NEW_THUNK 3-4            ; %1 = symbol, %2 = owner type, %3 = the body,
                                ; %4 = the message when the type takes NO
                                ; keywords at all
DEF_FUNC %1                     ; 2 pushes + frame 0 = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi                ; args
    mov r12, rsi                ; nargs
    lea rdi, [rel %2]
    mov rsi, rbx
    mov rdx, r12
    call new_check_class        ; refuses a bad class argument; rax = cls
    ERR_NULL %%fail
%if %0 >= 4
    NO_KEYWORDS_TP_INIT_RET %2, %4, %%fail
    ; Any remaining keywords passed NO_KEYWORDS_TP_INIT_RET because a subclass
    ; overrides __init__: strip them from nargs so immutable __new__ bodies
    ; (tuple/frozenset/float) see only positional arguments.
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz %%kw_stripped
    sub r12, [rax + PyTupleObject.ob_size]
%%kw_stripped:
%endif
    ; __new__ CONSUMES the keywords, which is the contract type_call states --
    ; it hands them back to __init__ from its own saved copy.  Leaving them set
    ; gave them to whatever the body calls next: a frozenset subclass's
    ; __new__ fills itself through set.update, which refuses keywords, so
    ; `class FS(frozenset)` with its own __init__ was refused under update's
    ; name before its __init__ ever ran.
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, rbx
    mov rsi, r12
    call %3
%%out:
    pop r12
    pop rbx
    leave
    ret
%%fail:
    xor eax, eax
    jmp %%out
END_FUNC %1
%endmacro

extern container_method_new
extern module_type
extern module_tp_new
NEW_THUNK list_method_new,      list_type,      container_method_new
NEW_THUNK tuple_method_new,     tuple_type,     container_method_new, "tuple() takes no keyword arguments"
NEW_THUNK dict_method_new,      dict_type,      container_method_new
NEW_THUNK set_method_new,       set_type,       container_method_new
NEW_THUNK frozenset_method_new, frozenset_type, container_method_new, "frozenset() takes no keyword arguments"
NEW_THUNK int_method_new,       int_type,       scalar_method_new
NEW_THUNK str_method_new,       str_type,       scalar_method_new
NEW_THUNK float_method_new,     float_type,     scalar_method_new, "float() takes no keyword arguments"
NEW_THUNK complex_method_new,   complex_type,   scalar_method_new
NEW_THUNK module_method_new,    module_type,    module_tp_new

;; bytes_method_new(rdi = args including cls, rsi = total count) -> Value
;; The native constructor binds the keyword tail after the class is removed.
DEF_FUNC bytes_method_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .validate
    sub rdx, [rax + PyTupleObject.ob_size]
.validate:
    extern bytes_type_call
    lea rdi, [rel bytes_type]
    mov rsi, rbx
    call new_check_class
    ERR_NULL .failed
    mov rdi, rax
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call bytes_type_call        ; err: its 0 is also this wrapper's failure
    jmp .out
.failed:
    mov qword [gs:ThreadState.kw_names_pending], 0
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC bytes_method_new

