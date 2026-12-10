; abcmod.asm - the _abc accelerator module
;
; abc.py imports eight names from here and builds ABCMeta on them.  The pure
; Python fallback it reaches for when the import fails, _py_abc, needs
; _weakrefset and so _weakref, which does not exist here -- so this module is
; what makes `import abc` work, and with it collections.abc, os, inspect,
; typing and most of what stands on them.
;
; The algorithm matches CPython's Modules/_abc.c:
;
;   * Registries and caches hold weak references via abc_ref (falling back to
;     strong references only for types that cannot carry weakrefs) so
;     registered classes remain collectable.
;   * Step 6 recurses directly into the type's subclass list maintained in
;     src/pyo/subclasses.asm rather than going through Python __subclasses__.
;
; State lives in the class's own tp_dict, under the names _py_abc uses, and is
; read straight out of it rather than through type_getattr: an ABC's subclass
; must not inherit its base's registry.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern dict_get_mro
extern dict_set
extern dict_del
extern dict_new
extern set_new
extern set_add
extern set_contains
extern str_from_cstr_heap
extern str_intern_cstr
extern module_new
extern builtin_func_new
extern obj_incref
extern obj_decref
extern obj_is_true
extern tuple_new
extern type_is_subtype
extern type_check_is_class
extern value_type
extern ap_strcmp
extern rbt_append_cstr
extern exc_TypeError_type
extern exc_RuntimeError_type
extern bool_true
extern bool_false
extern none_singleton
extern notimpl_singleton

section .text

;; ============================================================================
;; abc_state_get(rdi = cls, rsi = key, an abck_* string) -> rax = Value, or 0
;; Reads the class's own tp_dict.  The answer is owned.
;;
;; The keys are interned once, by abc_module_create.  Building each from its C
;; string per call -- allocate, hash, probe, free, two or three times per
;; isinstance() against an ABC -- was a third of that isinstance.
;; ============================================================================
DEF_FUNC_BARE_LOCAL abc_state_get
    mov rdi, [rdi + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .absent
    jmp dict_get_mro
.absent:
    xor eax, eax
    ret
END_FUNC abc_state_get

;; ============================================================================
;; abc_state_set(rdi = cls, rsi = key, an abck_* string, rdx = value Value)
;;   -> rax = 0
;; Fails: -1
;; Stores into the class's own tp_dict, creating it if the type has none.
;; ============================================================================
AS_CLS   equ 8
AS_KEY   equ 16
AS_VAL   equ 24
AS_FRAME equ 32            ; 24 + 8 pad, + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL abc_state_set, AS_FRAME
    mov [rbp - AS_CLS], rdi
    mov [rbp - AS_KEY], rsi
    mov [rbp - AS_VAL], rdx
    mov rdi, [rdi + PyTypeObject.tp_dict]
    test rdi, rdi
    jnz .have_dict
    call dict_new
    mov rcx, [rbp - AS_CLS]
    mov [rcx + PyTypeObject.tp_dict], rax
    mov rdi, rax
.have_dict:
    mov rsi, [rbp - AS_KEY]
    mov rdx, [rbp - AS_VAL]
    call dict_set       ; err: returned to the caller
    leave
    ret
END_FUNC abc_state_set

;; ============================================================================
;; abc_fresh_set(rdi = cls, rsi = key, an abck_* string) -> rax = the new set (borrowed)
;; Fails: 0
;; ============================================================================
AF_CLS   equ 8
AF_NAME  equ 16
AF_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL abc_fresh_set, AF_FRAME
    push rbx
    mov [rbp - AF_CLS], rdi
    mov [rbp - AF_NAME], rsi
    call set_new
    mov rbx, rax
    mov rdi, [rbp - AF_CLS]
    mov rsi, [rbp - AF_NAME]
    mov rdx, rbx
    call abc_state_set          ; err: tested once our reference is released -- the dict takes its own
    mov [rbp - AF_NAME], rax
    mov rdi, rbx
    call obj_decref
    mov rax, rbx
    cmp qword [rbp - AF_NAME], 0
    je .af_done
    xor eax, eax                ; the class's dict refused it, and the set is gone
.af_done:
    pop rbx
    leave
    ret
END_FUNC abc_fresh_set

;; ============================================================================
;; abc_ref(rdi = a class) -> rax = an OWNED reference to what the registry and
;;   the caches hold for it
;;
;; Returns a weak reference (matching CPython's _abc WeakSets) so registering
;; or querying a class against a process-lifetime ABC does not pin the class,
;; its dict, its methods, or its closures indefinitely.
;;
;; A ref with no callback is SHARED, so the same class always yields the same
;; object: a set lookup finds what a registration put there without any
;; special comparison, and a weakref hashes as its referent does.  A class
;; that cannot carry a weakref is held strongly.
;; ============================================================================
DEF_FUNC abc_ref, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    V_TEST_PTR rdi, rax
    ja .ar_strong
    mov rdi, [rbx + PyObject.ob_type]
    extern weakref_referenceable
    call weakref_referenceable
    test eax, eax
    jz .ar_strong
    extern weakref_make_shared
    mov rdi, rbx
    call weakref_make_shared
    test rax, rax
    jz .ar_strong
    pop rbx
    leave
    ret
.ar_strong:
    mov rax, rbx
    V_TEST_PTR rax, rcx
    ja .ar_done
    INCREF rax
.ar_done:
    pop rbx
    leave
    ret
END_FUNC abc_ref

;; ============================================================================
;; abc_deref(rdi = what a set holds) -> rax = the class, borrowed, or 0 when
;;   the weak reference has gone dead
;; ============================================================================
DEF_FUNC_BARE abc_deref
    V_TEST_PTR rdi, rax
    ja .ad_none
    mov rax, [rdi + PyObject.ob_type]
    extern weakref_type
    IS_TYPE rax, weakref_type
    jne .ad_itself
    mov rax, [rdi + PyWeakRefObject.wr_object]
    ret
.ad_itself:
    mov rax, rdi
    ret
.ad_none:
    xor eax, eax
    ret
END_FUNC abc_deref

;; ============================================================================
;; abc_require_class(rdi = an argument, as a Value) -> rax = it, when a class
;; Fails: 0
;;
;; Every entry point here reads its state out of the argument's tp_dict, and
;; none of them asked whether the argument HAD one: `_abc._reset_registry(1.5)`
;; read a field of a float's bits and `_abc._get_dump("s")` one of a str's.
;; CPython's _get_impl fetches `_abc_impl` off whatever it is handed, so what
;; it says of a non-class is the AttributeError that fetch raises -- "'float'
;; object has no attribute '_abc_impl'" -- and so does this.
;; ============================================================================
ARC_ARG   equ 8
ARC_NAME  equ 16
ARC_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
extern set_no_attribute
DEF_FUNC_LOCAL abc_require_class, ARC_FRAME
    mov [rbp - ARC_ARG], rdi
    call type_check_is_class
    test eax, eax
    jz .arc_refuse
    mov rax, [rbp - ARC_ARG]
    leave
    ret
.arc_refuse:
    CSTRING rdi, "_abc_impl"
    call str_from_cstr_heap
    mov [rbp - ARC_NAME], rax
    mov rdi, [rbp - ARC_ARG]
    mov rsi, rax
    call set_no_attribute
    mov rdi, [rbp - ARC_NAME]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC abc_require_class

;; ============================================================================
;; abc_class_arg(rdi = args, rsi = nargs, rdx = the no-keywords sentence,
;;               rcx = the arity sentence up to its count)
;;   -> rax = the one argument, a class (borrowed)
;; Fails: 0
;;
;; Shared argument parser for _get_dump, _reset_registry, and _reset_caches
;; (CPython's METH_O: no keywords, exactly one positional argument, which must
;; be an ABC).
;; ============================================================================
ACA_ARGS  equ 8
ACA_N     equ 16
ACA_ARITY equ 24
ACA_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
extern set_exception
extern set_type_error_counted
DEF_FUNC_LOCAL abc_class_arg, ACA_FRAME
    mov [rbp - ACA_ARGS], rdi
    mov [rbp - ACA_N], rsi
    mov [rbp - ACA_ARITY], rcx
    cmp qword [gs:ThreadState.kw_names_pending], 0
    je .aca_no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    lea rdi, [rel exc_TypeError_type]
    mov rsi, rdx
    call set_exception
    jmp .aca_fail
.aca_no_kw:
    cmp qword [rbp - ACA_N], 1
    jne .aca_arity
    mov rdi, [rbp - ACA_ARGS]
    mov rdi, [rdi]
    call abc_require_class
    ERR_NULL .aca_fail
    leave
    ret
.aca_arity:
    mov rdi, [rbp - ACA_ARITY]
    mov rsi, [rbp - ACA_N]
    CSTRING rdx, " given)"
    call set_type_error_counted
.aca_fail:
    RET_NULL
    leave
    ret
END_FUNC abc_class_arg

;; ============================================================================
;; get_cache_token() -> int
;; ============================================================================
DEF_FUNC abc_get_cache_token
    mov rax, [rel abc_invalidation_counter]
    V_PACK_I64 rax, rcx
    leave
    ret
END_FUNC abc_get_cache_token

;; ============================================================================
;; abc_getattr(rdi = object Value, rsi = name str) -> rax = Value, or 0
;;
;; Implements `getattr(value, "__isabstractmethod__", False)` via the full
;; attribute protocol rather than raw tp_dict reads, so descriptors on
;; classmethod and property wrappers are evaluated instead of treated as
;; truthy descriptor objects.
;; ============================================================================
DEF_FUNC_LOCAL abc_getattr
    V_TEST_PTR rdi, rax
    ja .aga_none
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 returned directly to caller (a new reference, or 0 with no exception set)
    leave
    ret
.aga_none:
    xor eax, eax
    leave
    ret
END_FUNC abc_getattr

;; ============================================================================
;; abc_is_abstract(rdi = value Value) -> rax 0/1
;; Fails: -1
;;   -- the truth of its __isabstractmethod__ could not be asked.
;; ============================================================================
AIA_S1    equ 32            ; spill slots, by nesting depth
AIA_FRAME equ 40            ; 24 + 8 slots + 8 pad, + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL abc_is_abstract, AIA_FRAME
    push rbx
    CSTRING rsi, "__isabstractmethod__"
    mov [rbp - AIA_S1], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - AIA_S1]
    mov rsi, rbx
    call abc_getattr
    mov [rbp - AIA_S1], rax
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - AIA_S1]
    test rdi, rdi
    jz .aia_no
    mov rbx, rdi
    call obj_is_true            ; err: its -1, with the exception, is this function's too
    mov [rbp - AIA_S1], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - AIA_S1]
    pop rbx
    leave
    ret
.aia_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC abc_is_abstract

;; ============================================================================
;; abc_compute_abstracts(rdi = cls)
;;
;; __abstractmethods__ is what makes an abstract class refuse to be
;; instantiated, and CPython computes it here rather than in abc.py: the names
;; in the class body that are marked abstract, plus any the bases left abstract
;; and this class did not override.
;; -> rax = 0
;; Fails: -1
;; for a name whose __hash__ or __eq__ raises as the set is built, or an
;; __isabstractmethod__ whose truth raised, as CPython's does.
;; ============================================================================
CA_CLS   equ 8
CA_SET   equ 16
CA_IDX   equ 24
CA_DICT  equ 32
CA_KEY   equ 48
CA_FRAME equ 64             ; + 2 pushes = 80
DEF_FUNC_LOCAL abc_compute_abstracts, CA_FRAME
    push rbx
    push r12
    mov [rbp - CA_CLS], rdi
    call set_new
    mov [rbp - CA_SET], rax

    ; The class's own namespace.
    mov rax, [rbp - CA_CLS]
    mov rax, [rax + PyTypeObject.tp_dict]
    test rax, rax
    jz .ca_bases
    mov [rbp - CA_DICT], rax
    mov qword [rbp - CA_IDX], 0
.ca_own_loop:
    mov r8, [rbp - CA_DICT]
    OBJ_LOCK r8
    mov rcx, [rbp - CA_IDX]
    cmp rcx, [r8 + PyDictObject.dk_nentries]
    jge .ca_own_unlock_bases
    mov rdx, [r8 + PyDictObject.entries]
    imul rcx, rcx, DICT_ENTRY_SIZE
    mov rbx, [rdx + rcx + DictEntry.key]
    mov r12, [rdx + rcx + DictEntry.value]
    inc qword [rbp - CA_IDX]
    test rbx, rbx
    jz .ca_own_unlock_next
    INCREF_V rbx, rax
    INCREF_V r12, rax
    OBJ_UNLOCK r8
    mov rdi, r12
    call abc_is_abstract        ; err: checked below after dropping pins
    cmp rax, -1
    je .ca_own_fail_pins
    test eax, eax
    jz .ca_own_drop_pins
    mov rdi, [rbp - CA_SET]
    mov rsi, rbx
    call set_add                ; err: checked below after dropping pins
    cmp rax, -1
    je .ca_own_fail_pins
.ca_own_drop_pins:
    DECREF_V rbx, rcx
    DECREF_V r12, rcx
    jmp .ca_own_loop
.ca_own_fail_pins:
    DECREF_V rbx, rcx
    DECREF_V r12, rcx
    jmp .ca_fail
.ca_own_unlock_next:
    OBJ_UNLOCK r8
    jmp .ca_own_loop
.ca_own_unlock_bases:
    OBJ_UNLOCK r8

.ca_bases:
    ; Anything a base left abstract and this class did not define concretely.
    ; The MRO rather than __bases__: a static type keeps no tp_bases tuple,
    ; and every entry carries its own __abstractmethods__ anyway.
    mov rbx, [rbp - CA_CLS]
.ca_base_loop:
    MRO_NEXT rbx, [rbp - CA_CLS]
    test rbx, rbx
    jz .ca_store
    mov rdi, rbx
    mov rsi, [rel abck_abstractmethods]
    call abc_state_get
    mov r12, rax
    test r12, r12
    jz .ca_base_loop
    V_TEST_PTR r12, rax
    ja .ca_base_loop
    ; Only walk set/frozenset entries: type.__dict__['__abstractmethods__'] is
    ; the getset descriptor itself, not a set of abstract method names.
    mov rax, [r12 + PyObject.ob_type]
    extern set_type
    IS_TYPE rax, set_type
    je .ca_is_set
    extern frozenset_type
    IS_TYPE rax, frozenset_type
    jne .ca_base_drop
.ca_is_set:
    mov qword [rbp - CA_IDX], 0
.ca_names_loop:
    OBJ_LOCK r12
    mov rcx, [rbp - CA_IDX]
    cmp rcx, [r12 + PySetObject.capacity]
    jge .ca_names_unlock_drop
    mov rdx, [r12 + PySetObject.entries]
    shl rcx, 4                  ; SET_ENTRY_SIZE
    mov rax, [rdx + rcx + 8]    ; the key (the hash sits at +0)
    inc qword [rbp - CA_IDX]
    test rax, rax
    jz .ca_names_unlock_next
    V_TEST_PTR rax, rcx
    ja .ca_names_unlock_next
    INCREF rax
    OBJ_UNLOCK r12
    mov [rbp - CA_KEY], rax
    mov rdi, [rbp - CA_CLS]
    mov rsi, rax
    mov rdx, -1                 ; direct MRO lookup (skip metaclass __getattribute__/__getattr__)
    extern type_getattr_meta
    call type_getattr_meta      ; err: 0 is absent (no user hooks invoked)
    test rax, rax
    jz .ca_names_drop_key
    push rax
    sub rsp, 8
    mov rdi, rax
    call abc_is_abstract        ; err: tested as rcx below, once the attribute is released
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    DECREF_V rdi, rdx
    add rsp, 8
    pop rcx
    cmp rcx, -1                 ; never an answer
    je .ca_fail_drop_key
    test ecx, ecx
    jz .ca_names_drop_key
    mov rdi, [rbp - CA_SET]
    mov rsi, [rbp - CA_KEY]
    call set_add                ; err: checked below after dropping key pin
    cmp rax, -1
    je .ca_fail_drop_key
.ca_names_drop_key:
    mov rdi, [rbp - CA_KEY]
    call obj_decref
    jmp .ca_names_loop
.ca_names_unlock_next:
    OBJ_UNLOCK r12
    jmp .ca_names_loop
.ca_names_unlock_drop:
    OBJ_UNLOCK r12
.ca_base_drop:
    mov rdi, r12
    call obj_decref
    jmp .ca_base_loop
.ca_fail_drop_key:
    mov rdi, [rbp - CA_KEY]
    call obj_decref
.ca_fail_drop:
    mov rdi, r12
    call obj_decref
    jmp .ca_fail

.ca_store:
    mov rax, [rbp - CA_SET]
    lea rcx, [rel frozenset_type]
    mov [rax + PyObject.ob_type], rcx   ; the name set is immutable
    mov rdi, [rbp - CA_CLS]
    mov rsi, [rel abck_abstractmethods]
    mov rdx, rax
    call abc_state_set
    ERR_M1 .ca_fail
    mov rdi, [rbp - CA_CLS]
    extern type_refresh_attr_flags
    call type_refresh_attr_flags
    mov rdi, [rbp - CA_SET]
    call obj_decref
    xor eax, eax
.ca_ret:
    pop r12
    pop rbx
    leave
    ret
.ca_fail:
    mov rdi, [rbp - CA_SET]     ; the half-built set
    call obj_decref
    mov rax, -1
    jmp .ca_ret
END_FUNC abc_compute_abstracts

;; ============================================================================
;; _abc_init(cls) -> None
;; Fails: 0
;; ============================================================================
AI_CLS   equ 8
AI_FRAME equ 16             ; + 0 pushes = 16
DEF_FUNC abc_init_func, AI_FRAME
    cmp rsi, 1
    jl .bad
    mov rax, [rdi]
    mov [rbp - AI_CLS], rax
    mov rdi, rax
    call type_check_is_class
    test eax, eax
    jz .bad

    mov rdi, [rbp - AI_CLS]
    mov rsi, [rel abck_registry]
    call abc_fresh_set
    ERR_NULL .ai_fail
    mov rdi, [rbp - AI_CLS]
    mov rsi, [rel abck_cache]
    call abc_fresh_set
    ERR_NULL .ai_fail
    mov rdi, [rbp - AI_CLS]
    mov rsi, [rel abck_negative_cache]
    call abc_fresh_set
    ERR_NULL .ai_fail
    mov rdi, [rbp - AI_CLS]
    mov rsi, [rel abck_negative_cache_version]
    mov rdx, [rel abc_invalidation_counter]
    V_PACK_I64 rdx, rcx
    call abc_state_set
    ERR_M1 .ai_fail

    mov rdi, [rbp - AI_CLS]
    call abc_compute_abstracts
    ERR_M1 .ai_fail

    ; Process optional __abc_tpflags__ class attribute (PEP 634: Mapping and
    ; Sequence set Py_TPFLAGS_MAPPING / Py_TPFLAGS_SEQUENCE and pop the key).
    mov rdi, [rbp - AI_CLS]
    call abc_apply_tpflags
    ERR_M1 .ai_fail

    LOAD_NONE rax
    INCREF rax
    leave
    ret
.bad:
    SET_EXC exc_TypeError_type, "_abc_init() requires a class"
.ai_fail:
    RET_NULL
    leave
    ret
END_FUNC abc_init_func

;; ============================================================================
;; abc_set_collection_flag_recursive(rdi = cls, rsi = flag) -> void
;; Set TYPE_FLAG_SEQUENCE or TYPE_FLAG_MAPPING on cls and its existing
;; subclasses, matching CPython Modules/_abc.c set_collection_flag_recursive.
;; Never mutates static types or sets SEQUENCE on str/bytes/bytearray subtypes.
;; ============================================================================
SCR_CLS   equ 8
SCR_FLAG  equ 16
SCR_SNAP  equ 24
SCR_IDX   equ 32
SCR_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL abc_set_collection_flag_recursive, SCR_FRAME
    push rbx
    mov [rbp - SCR_CLS], rdi
    mov [rbp - SCR_FLAG], rsi

    ; Static (immutable) types are never mutated by ABC.register().
    mov rax, [rdi + PyTypeObject.tp_flags]
    test eax, TYPE_FLAG_HEAPTYPE
    jz .scr_ret

    ; str, bytes, bytearray subclasses are never marked as PEP 634 sequences.
    mov rcx, TYPE_FLAG_SEQUENCE
    cmp rsi, rcx
    jne .scr_update
    test eax, TYPE_FLAG_STR_SUBCLASS | TYPE_FLAG_BYTES_SUBCLASS | TYPE_FLAG_BYTEARRAY_SUBCLASS
    jnz .scr_ret

.scr_update:
    mov r8, ~(TYPE_FLAG_SEQUENCE | TYPE_FLAG_MAPPING)
.scr_cas:
    mov rax, [rdi + PyTypeObject.tp_flags]
    mov rdx, rax
    and rdx, r8
    or rdx, rsi
    cmp rdx, rax
    je .scr_ret                         ; already has the exact flag
    lock cmpxchg [rdi + PyTypeObject.tp_flags], rdx
    jne .scr_cas

    extern sub_list_snapshot
    call sub_list_snapshot
    test rax, rax
    jz .scr_ret
    mov [rbp - SCR_SNAP], rax
    mov qword [rbp - SCR_IDX], 0
.scr_loop:
    mov rax, [rbp - SCR_SNAP]
    mov rcx, [rbp - SCR_IDX]
    cmp rcx, [rax + PyListObject.ob_size]
    jge .scr_done
    mov rdx, [rax + PyListObject.ob_item]
    mov rdi, [rdx + rcx*8]
    inc qword [rbp - SCR_IDX]
    cmp rdi, [rbp - SCR_CLS]
    je .scr_loop
    mov rsi, [rbp - SCR_FLAG]
    call abc_set_collection_flag_recursive
    jmp .scr_loop
.scr_done:
    mov rdi, [rbp - SCR_SNAP]
    call obj_decref
.scr_ret:
    pop rbx
    leave
    ret
END_FUNC abc_set_collection_flag_recursive

;; ============================================================================
;; abc_apply_tpflags(rdi = cls) -> rax = 0 ok, -1 error
;; Fails: -1
;; Read and delete __abc_tpflags__ from cls->tp_dict, translating CPython's
;; Py_TPFLAGS_SEQUENCE (1<<5) and Py_TPFLAGS_MAPPING (1<<6) into internal bits.
;; ============================================================================
ATP_CLS   equ 8
ATP_KEY   equ 16
ATP_VAL   equ 24
ATP_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL abc_apply_tpflags, ATP_FRAME
    push rbx
    push r12
    mov [rbp - ATP_CLS], rdi
    mov r12, [rdi + PyTypeObject.tp_dict]
    test r12, r12
    jz .atp_ok

    CSTRING rdi, "__abc_tpflags__"
    call str_from_cstr_heap
    mov [rbp - ATP_KEY], rax

    mov rdi, r12
    mov rsi, rax
    call dict_get_mro
    test rax, rax
    jz .atp_drop_key

    ; dict_get_mro already returns an owned Value; keep it pinned across dict_del.
    mov [rbp - ATP_VAL], rax
    mov rdi, r12
    mov rsi, [rbp - ATP_KEY]
    call dict_del               ; err: str key just found in own tp_dict cannot raise
    mov rdi, [rbp - ATP_KEY]
    call obj_decref

    ; Convert __abc_tpflags__ to int64; ignore non-int only after raising TypeError.
    mov rdi, [rbp - ATP_VAL]
    V_IS_INT rdi, rax
    jb .atp_not_int
    V_TO_I64 rdi
    mov rbx, rdi
    jmp .atp_have_val
.atp_not_int:
    mov rdi, [rbp - ATP_VAL]
    extern obj_as_index
    call obj_as_index
    ERR_M1 .atp_err_val
    mov rbx, rax
.atp_have_val:
    mov rdi, [rbp - ATP_VAL]
    DECREF_V rdi, rcx

    ; CPython Py_TPFLAGS_SEQUENCE = 1<<5 (0x20), Py_TPFLAGS_MAPPING = 1<<6 (0x40).
    mov rax, rbx
    and rax, 0x60
    cmp rax, 0x60
    je .atp_both
    test rbx, ~0x60
    jnz .atp_bad_bits
    test rax, rax
    jz .atp_ok

    mov rsi, TYPE_FLAG_SEQUENCE
    cmp eax, 0x20
    je .atp_set
    mov rsi, TYPE_FLAG_MAPPING
.atp_set:
    mov rdi, [rbp - ATP_CLS]
    call abc_set_collection_flag_recursive
    jmp .atp_ok

.atp_drop_key:
    mov rdi, [rbp - ATP_KEY]
    call obj_decref
.atp_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.atp_both:
    SET_EXC exc_TypeError_type, "Cannot set both Py_TPFLAGS_SEQUENCE and Py_TPFLAGS_MAPPING"
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
.atp_bad_bits:
    SET_EXC exc_TypeError_type, "__abc_tpflags__ can only be Py_TPFLAGS_SEQUENCE or Py_TPFLAGS_MAPPING"
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
.atp_err_val:
    mov rdi, [rbp - ATP_VAL]
    DECREF_V rdi, rcx
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC abc_apply_tpflags

;; ============================================================================
;; abc_call_issubclass(rdi = sub, rsi = parent) -> eax 0/1, -1 on error
;; The builtin, so a registered class that is itself an ABC gets its own
;; __subclasscheck__ consulted.
;; ============================================================================
DEF_FUNC_LOCAL abc_call_issubclass, 24
    push rbx
    sub rsp, 16
    mov [rsp], rdi
    mov [rsp + 8], rsi
    extern builtin_issubclass
    mov rdi, rsp
    mov esi, 2
    call builtin_issubclass     ; err: .err, two lines down
    add rsp, 16
    test rax, rax
    jz .err
    mov rbx, rax
    mov rdi, rax
    call obj_is_true            ; err: a bool, straight from the builtin
    mov rdi, rbx
    mov ebx, eax
    call obj_decref
    mov eax, ebx
    pop rbx
    leave
    ret
.err:
    mov eax, -1
    pop rbx
    leave
    ret
END_FUNC abc_call_issubclass

;; ============================================================================
;; abc_subclasscheck(rdi = cls, rsi = subclass) -> eax 1 yes / 0 no / -1 error
;; Modules/_abc.c, _abc__abc_subclasscheck_impl.
;; ============================================================================
SC_CLS    equ 8
SC_SUB    equ 16
SC_CACHE  equ 24
SC_NEG    equ 32
SC_HOOK   equ 40
SC_IDX    equ 48
SC_REG    equ 56
SC_S1     equ 72            ; spill slots, by nesting depth
SC_S2     equ 80
SC_FRAME  equ 80            ; 64 + 16 slots, + 2 pushes = 96, 16-aligned
DEF_FUNC abc_subclasscheck, SC_FRAME
    push rbx
    push r12
    mov [rbp - SC_CLS], rdi
    mov [rbp - SC_SUB], rsi
    mov qword [rbp - SC_CACHE], 0
    mov qword [rbp - SC_NEG], 0

    ; 1. the positive cache
    mov rsi, [rel abck_cache]
    call abc_state_get
    mov [rbp - SC_CACHE], rax
    test rax, rax
    jz .no_state
    mov rdi, rax
    mov rsi, [rbp - SC_SUB]
    mov [rbp - SC_S1], rdi
    mov rdi, rsi
    call abc_ref                ; what the set holds: a weak reference
    mov rdi, [rbp - SC_S1]
    mov [rbp - SC_S1], rax
    mov rsi, rax
    call set_contains
    ERR_M1 .error_ref
    mov [rbp - SC_S2], rax
    mov rdi, [rbp - SC_S1]
    call obj_decref
    mov rax, [rbp - SC_S2]
    test eax, eax
    jnz .yes

    ; 2. the negative cache, invalidated when the token has moved on
    mov rdi, [rbp - SC_CLS]
    mov rsi, [rel abck_negative_cache_version]
    call abc_state_get
    mov rcx, rax
    V_TO_I64 rax
    mov [rbp - SC_S1], rax
    DECREF_V rcx, rdx
    mov rax, [rbp - SC_S1]
    cmp rax, [rel abc_invalidation_counter]
    jge .neg_current
    mov rdi, [rbp - SC_CLS]
    mov rsi, [rel abck_negative_cache]
    call abc_fresh_set
    ERR_NULL .error
    INCREF rax                  ; own a ref uniformly with abc_state_get
    mov [rbp - SC_NEG], rax
    mov rdi, [rbp - SC_CLS]
    mov rsi, [rel abck_negative_cache_version]
    mov rdx, [rel abc_invalidation_counter]
    V_PACK_I64 rdx, rcx
    call abc_state_set
    ERR_M1 .error
    jmp .hook

.neg_current:
    mov rdi, [rbp - SC_CLS]
    mov rsi, [rel abck_negative_cache]
    call abc_state_get
    mov [rbp - SC_NEG], rax
    test rax, rax
    jz .hook
    mov rdi, rax
    mov rsi, [rbp - SC_SUB]
    mov [rbp - SC_S1], rdi
    mov rdi, rsi
    call abc_ref
    mov rdi, [rbp - SC_S1]
    mov [rbp - SC_S1], rax
    mov rsi, rax
    call set_contains
    ERR_M1 .error_ref
    mov [rbp - SC_S2], rax
    mov rdi, [rbp - SC_S1]
    call obj_decref
    mov rax, [rbp - SC_S2]
    test eax, eax
    jnz .no

.hook:
    ; 3. __subclasshook__, which is where the structural ABCs answer
    CSTRING rdi, "__subclasshook__"
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - SC_CLS]
    mov rsi, rbx
    mov rdx, -1                 ; direct MRO lookup (skip metaclass __getattribute__/__getattr__)
    call type_getattr_meta      ; err: 0 is absent (no user hooks invoked)
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    test rax, rax
    jz .mro
    mov [rbp - SC_HOOK], rax

    V_TEST_PTR rax, rcx
    ja .mro                     ; not callable; fall through to the MRO check
    ; type_getattr hands back what is in the dict, wrappers included, and
    ; __subclasshook__ is always a classmethod -- unwrap it and pass the
    ; class explicitly, which is what binding would have done.
    mov rcx, [rax + PyObject.ob_type]
    extern classmethod_type
    IS_TYPE rcx, classmethod_type
    je .hook_cm
    extern classmethod_descriptor_type
    IS_TYPE rcx, classmethod_descriptor_type
    jne .hook_plain
.hook_cm:
    mov rdx, [rax + PyClassMethodObject.cm_callable]
    test rdx, rdx
    jz .hook_release
    mov rcx, [rdx + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_call]
    test rcx, rcx
    jz .hook_release
    mov rax, [rbp - SC_CLS]
    mov [rbp - SC_S2], rax
    mov rax, [rbp - SC_SUB]
    mov [rbp - SC_S1], rax
    mov rdi, rdx
    lea rsi, [rbp - SC_S2]
    mov edx, 2
    call rcx
    jmp .hook_have_result
.hook_plain:
    mov rcx, [rcx + PyTypeObject.tp_call]
    test rcx, rcx
    jz .hook_release
    mov rax, [rbp - SC_SUB]
    mov [rbp - SC_S2], rax
    mov rdi, [rbp - SC_HOOK]
    lea rsi, [rbp - SC_S2]
    mov edx, 1
    call rcx
.hook_have_result:
    mov rbx, rax                ; rbx = the hook's result
    mov rdi, [rbp - SC_HOOK]
    call obj_decref
    mov qword [rbp - SC_HOOK], 0
    test rbx, rbx
    jz .error

    CMP_SYM rbx, notimpl_singleton
    je .hook_undecided
    mov rdi, rbx
    call obj_is_true            ; err: tested as r12 below, once the answer is released
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    cmp r12, -1                 ; never an answer: its __bool__ raised
    je .error
    test r12d, r12d
    jz .cache_no
    jmp .cache_yes

.hook_undecided:
    mov rdi, rbx
    call obj_decref
    jmp .mro

.hook_release:
    mov rdi, [rbp - SC_HOOK]
    call obj_decref

.mro:
    ; 4. an ordinary subclass, found by walking the MRO
    mov rdi, [rbp - SC_SUB]
    mov rsi, [rbp - SC_CLS]
    call type_is_subtype
    test eax, eax
    jnz .cache_yes

    ; 5. a subclass of something registered
    mov rdi, [rbp - SC_CLS]
    mov rsi, [rel abck_registry]
    call abc_state_get
    test rax, rax
    jz .subclasses
    mov [rbp - SC_REG], rax
    mov qword [rbp - SC_IDX], 0
.reg_loop:
    mov r8, [rbp - SC_REG]
    OBJ_LOCK r8
    mov rcx, [rbp - SC_IDX]
    cmp rcx, [r8 + PySetObject.capacity]
    jge .reg_unlock_done_drop
    mov rdx, [r8 + PySetObject.entries]
    shl rcx, 4                  ; SET_ENTRY_SIZE
    mov rdi, [rdx + rcx + 8]    ; the entry's key Value (hash sits at +0)
    inc qword [rbp - SC_IDX]
    V_TEST_PTR rdi, rax
    ja .reg_unlock_next
    INCREF rdi
    OBJ_UNLOCK r8
    mov [rbp - SC_S1], rdi
    mov [rbp - SC_S2], rdi
    call abc_deref              ; a weak reference, unless it could not be one
    test rax, rax
    jz .reg_drop_pin            ; the registered class has been collected
    mov rsi, rax                ; the registered class
    mov rdi, [rbp - SC_SUB]
    call abc_call_issubclass    ; err: checked below after dropping pin
    mov rcx, rax
    mov rdi, [rbp - SC_S2]
    mov rdi, [rbp - SC_S1]
    mov [rbp - SC_S1], rcx
    mov [rbp - SC_S2], rcx
    call obj_decref
    mov rax, [rbp - SC_S2]
    mov rax, [rbp - SC_S1]
    cmp eax, -1
    je .reg_error_drop
    test eax, eax
    jz .reg_loop
    mov rdi, [rbp - SC_REG]
    call obj_decref
    jmp .cache_yes
.reg_drop_pin:
    mov rdi, [rbp - SC_S2]
    mov rdi, [rbp - SC_S1]
    call obj_decref
    jmp .reg_loop
.reg_unlock_next:
    OBJ_UNLOCK r8
    jmp .reg_loop
.reg_unlock_done_drop:
    OBJ_UNLOCK r8
    jmp .reg_done_drop
.reg_error_drop:
    mov rdi, [rbp - SC_REG]
    call obj_decref
    jmp .error
.reg_done_drop:
    mov rdi, [rbp - SC_REG]
    call obj_decref

.subclasses:
    ; 6. Walk cls.__subclasses__() via Python attribute lookup + call + iteration
    ; (matching CPython's _abc__abc_subclasscheck_impl and bpo-34441).
    CSTRING rdi, "__subclasses__"
    extern str_from_cstr
    call str_from_cstr
    mov [rbp - SC_S1], rax
    mov rdi, [rbp - SC_CLS]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked below after decref
    mov [rbp - SC_REG], rax
    mov rdi, [rbp - SC_S1]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .error
    mov rdi, [rbp - SC_REG]
    test rdi, rdi
    jz .cache_no
    xor esi, esi
    xor edx, edx
    extern obj_call_n
    call obj_call_n             ; err: checked below after releasing callable
    mov [rbp - SC_S1], rax
    mov rdi, [rbp - SC_REG]
    DECREF_V rdi, rcx
    mov rdi, [rbp - SC_S1]
    test rdi, rdi
    jz .error
    extern get_iterator
    call get_iterator           ; err: checked below after releasing result
    mov [rbp - SC_REG], rax
    mov rdi, [rbp - SC_S1]
    DECREF_V rdi, rcx
    cmp qword [rbp - SC_REG], 0
    je .error
    DUNDER_EXC_SAVE [rbp - SC_IDX]
.sub_loop:
    mov rdi, [rbp - SC_REG]
    extern call_iternext
    call call_iternext          ; err: EXC_RAISED_SINCE checked on NULL
    test rax, rax
    jz .sub_exhausted
    mov [rbp - SC_S1], rax      ; owned candidate subclass
    cmp rax, [rbp - SC_CLS]
    je .sub_skip_self
    mov rdi, [rbp - SC_SUB]
    mov rsi, rax
    call abc_call_issubclass
    mov [rbp - SC_S2], rax
    mov rdi, [rbp - SC_S1]
    DECREF_V rdi, rcx
    mov rax, [rbp - SC_S2]
    cmp eax, -1
    je .sub_error
    test eax, eax
    jz .sub_loop
    mov rdi, [rbp - SC_REG]
    call obj_decref
    jmp .cache_yes
.sub_skip_self:
    mov rdi, rax
    call obj_decref
    jmp .sub_loop
.sub_exhausted:
    EXC_RAISED_SINCE [rbp - SC_IDX], rcx, .sub_error
    mov rdi, [rbp - SC_REG]
    call obj_decref
    jmp .cache_no
.sub_error:
    mov rdi, [rbp - SC_REG]
    call obj_decref
    jmp .error

.cache_yes:
    mov rdi, [rbp - SC_CACHE]
    test rdi, rdi
    jz .yes
    mov [rbp - SC_S1], rdi
    mov rdi, [rbp - SC_SUB]
    call abc_ref
    mov rdi, [rbp - SC_S1]
    mov [rbp - SC_S1], rax
    mov rsi, rax
    call set_add
    ERR_M1 .error_ref
    mov rdi, [rbp - SC_S1]
    call obj_decref
.yes:
    mov rdi, [rbp - SC_CACHE]
    test rdi, rdi
    jz .yes_neg
    call obj_decref
.yes_neg:
    mov rdi, [rbp - SC_NEG]
    test rdi, rdi
    jz .yes_ret
    call obj_decref
.yes_ret:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret

.cache_no:
    mov rdi, [rbp - SC_NEG]
    test rdi, rdi
    jz .no
    mov [rbp - SC_S1], rdi
    mov rdi, [rbp - SC_SUB]
    call abc_ref
    mov rdi, [rbp - SC_S1]
    mov [rbp - SC_S1], rax
    mov rsi, rax
    call set_add
    ERR_M1 .error_ref
    mov rdi, [rbp - SC_S1]
    call obj_decref
.no:
    mov rdi, [rbp - SC_CACHE]
    test rdi, rdi
    jz .no_neg
    call obj_decref
.no_neg:
    mov rdi, [rbp - SC_NEG]
    test rdi, rdi
    jz .no_ret
    call obj_decref
.no_ret:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.no_state:
    ; Not initialised as an ABC: fall back to plain inheritance.
    mov rdi, [rbp - SC_SUB]
    mov rsi, [rbp - SC_CLS]
    call type_is_subtype
    pop r12
    pop rbx
    leave
    ret

.error_ref:
    ; Comparing the weak reference with what a cache already holds ran a
    ; class's __eq__, and it raised.  The reference is on top of the stack.
    mov rdi, [rbp - SC_S1]
    call obj_decref
.error:
    mov rdi, [rbp - SC_CACHE]
    test rdi, rdi
    jz .err_neg
    call obj_decref
.err_neg:
    mov rdi, [rbp - SC_NEG]
    test rdi, rdi
    jz .err_ret
    call obj_decref
.err_ret:
    mov eax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC abc_subclasscheck

;; ============================================================================
;; _abc_subclasscheck(cls, subclass) -> bool
;; Fails: 0
;;
;; Exactly two arguments, and both classes: the walk below reads tp_dict and
;; the MRO off each.  It took "at least two", so a longer call was accepted,
;; and it asked neither argument what it was.
;; ============================================================================
SCF_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC abc_subclasscheck_func, SCF_FRAME
    push rbx
    cmp rsi, 2
    jne .bad
    mov rbx, rdi                ; args
    mov rdi, [rbx]
    call abc_require_class
    ERR_NULL .propagate
    mov rdi, [rbx + 8]
    call type_check_is_class
    test eax, eax
    jz .not_a_class
    mov rdi, [rbx]
    mov rsi, [rbx + 8]
    call abc_subclasscheck
    cmp eax, -1
    je .propagate
    test eax, eax
    jz .false
    lea rax, [rel bool_true]
    INCREF rax
    pop rbx
    leave
    ret
.false:
    lea rax, [rel bool_false]
    INCREF rax
    pop rbx
    leave
    ret
.propagate:
    RET_NULL
    pop rbx
    leave
    ret
.not_a_class:
    FAIL exc_TypeError_type, "issubclass() arg 1 must be a class", .propagate
.bad:
    CSTRING rdi, "_abc_subclasscheck expected 2 arguments, got "
    xor edx, edx                ; rsi is still the count
    call set_type_error_counted
    jmp .propagate
END_FUNC abc_subclasscheck_func

;; ============================================================================
;; type_abstract_error(rdi = the type, rsi = its __abstractmethods__ set)
;;   -> rax = 0, always, with the TypeError pending
;;
;; "Can't instantiate abstract class Shape without an implementation for
;;  abstract methods 'area', 'perimeter'" -- CPython's wording, with sorted
;; method names and singular/plural noun agreement.
;; ============================================================================
TAE_NAMES equ 12 * 8        ; the sorted keys, up to TAE_MAX of them
TAE_COUNT equ TAE_NAMES + 8
TAE_BUF   equ TAE_COUNT + 8 + 1024
TAE_S1    equ 1144          ; spill slots, by nesting depth
TAE_S2    equ 1152
TAE_FRAME equ 1160          ; 1136 + 16 slots + 8 pad, + 3 pushes = 1184, 16-aligned
TAE_MAX   equ 12

global type_abstract_error
DEF_FUNC type_abstract_error, TAE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi                ; the type
    mov r12, rsi                ; the set

    ; --- collect the keys, up to TAE_MAX of them ---
    xor r13d, r13d              ; how many collected
    OBJ_LOCK r12
    mov rcx, [r12 + PySetObject.entries]
    xor r8d, r8d                ; the slot index
.tae_scan:
    cmp r8, [r12 + PySetObject.capacity]
    jge .tae_unlock_sort
    cmp r13, TAE_MAX
    jge .tae_unlock_sort
    mov rax, r8
    shl rax, 4                  ; SET_ENTRY_SIZE
    mov rdx, [rcx + rax + SET_ENTRY_KEY]
    test rdx, rdx
    jz .tae_scan_next
    mov rax, r13
    shl rax, 3
    lea r9, [rbp - TAE_NAMES]
    mov [r9 + rax], rdx
    inc r13
.tae_scan_next:
    inc r8
    jmp .tae_scan
.tae_unlock_sort:
    OBJ_UNLOCK r12

    ; --- insertion sort, by the bytes of the names ---
.tae_sort:
    mov [rbp - TAE_COUNT], r13
    cmp r13, 2
    jl .tae_build
    mov r8d, 1                      ; i
.tae_sort_outer:
    cmp r8, r13
    jge .tae_build
    mov r9, r8                  ; j
.tae_sort_inner:
    test r9, r9
    jz .tae_sort_next
    lea rcx, [rbp - TAE_NAMES]
    mov rax, r9
    shl rax, 3
    mov rdi, [rcx + rax]
    mov rsi, [rcx + rax - 8]
    add rdi, PyStrObject.data
    add rsi, PyStrObject.data
    mov [rbp - TAE_S1], r8
    mov [rbp - TAE_S2], r9
    call ap_strcmp
    mov r9, [rbp - TAE_S2]
    mov r8, [rbp - TAE_S1]
    test eax, eax
    jge .tae_sort_next
    lea rcx, [rbp - TAE_NAMES]
    mov rax, r9
    shl rax, 3
    mov rdi, [rcx + rax]
    mov rsi, [rcx + rax - 8]
    mov [rcx + rax], rsi
    mov [rcx + rax - 8], rdi
    dec r9
    jmp .tae_sort_inner
.tae_sort_next:
    inc r8
    jmp .tae_sort_outer

    ; --- build the message ---
.tae_build:
    lea rdi, [rbp - TAE_BUF]
    lea rsi, [rel tae_prefix]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyTypeObject.tp_name]
    call rbt_append_cstr
    mov rdi, rax
    mov r13, [rbp - TAE_COUNT]
    test r13, r13
    jz .tae_raise               ; nothing to name: keep the short form
    cmp r13, 1
    je .tae_singular
    lea rsi, [rel tae_plural]
    jmp .tae_middle
.tae_singular:
    lea rsi, [rel tae_singular_s]
.tae_middle:
    call rbt_append_cstr
    mov rdi, rax

    xor r12d, r12d              ; the index
.tae_names_loop:
    cmp r12, r13
    jge .tae_raise
    test r12, r12
    jz .tae_no_comma
    lea rsi, [rel tae_comma]
    call rbt_append_cstr
    mov rdi, rax
.tae_no_comma:
    lea rsi, [rel tae_quote]
    call rbt_append_cstr
    mov rdi, rax
    lea rcx, [rbp - TAE_NAMES]
    mov rax, r12
    shl rax, 3
    mov rsi, [rcx + rax]
    add rsi, PyStrObject.data
    mov [rbp - TAE_S1], r12
    mov [rbp - TAE_S2], r13
    call rbt_append_cstr
    mov r13, [rbp - TAE_S2]
    mov r12, [rbp - TAE_S1]
    mov rdi, rax
    lea rsi, [rel tae_quote]
    call rbt_append_cstr
    mov rdi, rax
    inc r12
    jmp .tae_names_loop

.tae_raise:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - TAE_BUF]
    call set_exception
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_abstract_error


;; ============================================================================
;; _abc_instancecheck(cls, instance) -> bool
;; Fails: 0
;;
;; CPython consults instance.__class__ as well as type(instance), so proxy and
;; mock objects that customize __class__ (e.g. via a property) are respected.
;;
;; The declared class is checked first, and the real type is checked only if
;; the two differ and the first check returns False.
;; ============================================================================
IC_CLS   equ 8
IC_SUB   equ 16
IC_INST  equ 24
IC_DECL  equ 32             ; instance.__class__, when it is a class and differs
IC_CACHE equ 40             ; owned _abc_cache set
IC_REF   equ 48             ; owned weakref to IC_SUB
IC_RES   equ 56             ; set_contains result across decrefs
IC_S1     equ 72            ; spill slots, by nesting depth
IC_FRAME  equ 80            ; 64 + 8 slots + 8 pad, + 0 pushes = 80, 16-aligned
DEF_FUNC abc_instancecheck_func, IC_FRAME
    cmp rsi, 2
    jne .bad
    mov rax, [rdi]
    mov [rbp - IC_CLS], rax
    mov rax, [rdi + 8]
    mov [rbp - IC_INST], rax
    mov qword [rbp - IC_DECL], 0
    mov rdi, [rbp - IC_CLS]
    call abc_require_class      ; the cache below is read off its tp_dict
    ERR_NULL .propagate
    mov rdi, [rbp - IC_INST]
    call value_type
    mov [rbp - IC_SUB], rax
    mov qword [rbp - IC_DECL], 0

    ; instance.__class__, if it is a class and is not simply the type again.
    lea rdi, [rel ic_class_attr]
    extern dunder_name_obj
    call dunder_name_obj        ; borrowed, interned by literal
    mov rsi, rax
    mov rdi, [rbp - IC_INST]
    call obj_getattr_opt
    ERR_PENDING .propagate
    test rax, rax
    jz .ic_no_declared
    mov [rbp - IC_S1], rax
    mov rdi, rax
    call type_check_is_class
    mov rdi, [rbp - IC_S1]
    test eax, eax
    jz .ic_drop_declared
    cmp rdi, [rbp - IC_SUB]
    je .ic_drop_declared        ; the same answer, so one check does
    mov [rbp - IC_DECL], rdi
    jmp .ic_have_declared
.ic_drop_declared:
    call obj_decref
.ic_no_declared:
.ic_have_declared:

    mov rdi, [rbp - IC_CLS]
    mov rsi, [rel abck_cache]
    call abc_state_get
    test rax, rax
    jz .full
    mov [rbp - IC_CACHE], rax
    mov rdi, [rbp - IC_SUB]
    call abc_ref
    mov [rbp - IC_REF], rax
    mov rdi, [rbp - IC_CACHE]
    mov rsi, rax
    call set_contains
    ERR_M1 .propagate_ref_cache
    mov [rbp - IC_RES], rax
    mov rdi, [rbp - IC_REF]
    call obj_decref
    mov rdi, [rbp - IC_CACHE]
    call obj_decref
    mov rax, [rbp - IC_RES]
    test eax, eax
    jnz .true

.full:
    ; The declared class first, when there is one to ask.
    cmp qword [rbp - IC_DECL], 0
    je .ic_check_type
    mov rdi, [rbp - IC_CLS]
    mov rsi, [rbp - IC_DECL]
    call abc_subclasscheck
    cmp eax, -1
    je .propagate
    test eax, eax
    jnz .true

.ic_check_type:
    mov rdi, [rbp - IC_CLS]
    mov rsi, [rbp - IC_SUB]
    call abc_subclasscheck
    cmp eax, -1
    je .propagate
    test eax, eax
    jz .false
.true:
    call .ic_release_declared
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.false:
    call .ic_release_declared
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.propagate_ref_cache:
    mov rdi, [rbp - IC_REF]
    call obj_decref
    mov rdi, [rbp - IC_CACHE]
    call obj_decref
.propagate:
    call .ic_release_declared
    RET_NULL
    leave
    ret
.ic_release_declared:
    mov rdi, [rbp - IC_DECL]
    test rdi, rdi
    jz .ic_nothing
    mov qword [rbp - IC_DECL], 0
    jmp obj_decref
.ic_nothing:
    ret
.bad:
    CSTRING rdi, "_abc_instancecheck expected 2 arguments, got "
    xor edx, edx                ; rsi is still the count
    call set_type_error_counted
    leave
    ret
END_FUNC abc_instancecheck_func

;; ============================================================================
;; _abc_register(cls, subclass) -> subclass
;; Fails: 0
;; ============================================================================
RG_CLS   equ 8
RG_SUB   equ 16
RG_REG   equ 24             ; owned _abc_registry set
RG_REF   equ 32             ; owned weakref to RG_SUB
RG_FRAME equ 32             ; + 0 pushes = 32, 16-aligned
DEF_FUNC abc_register_func, RG_FRAME
    cmp rsi, 2
    jne .bad
    mov rax, [rdi]
    mov [rbp - RG_CLS], rax
    mov rax, [rdi + 8]
    mov [rbp - RG_SUB], rax
    ; The ABC has to be a class too: it is the second argument of the
    ; issubclass() below, and CPython's refusal is that call's.
    mov rdi, [rbp - RG_CLS]
    call type_check_is_class
    test eax, eax
    jz .abc_not_a_class
    mov rdi, [rbp - RG_SUB]
    call type_check_is_class
    test eax, eax
    jz .not_a_class

    ; Already a subclass?  Registering is then a no-op.
    mov rdi, [rbp - RG_SUB]
    mov rsi, [rbp - RG_CLS]
    call type_is_subtype
    test eax, eax
    jnz .done

    ; The other way round would make an inheritance cycle.
    mov rdi, [rbp - RG_CLS]
    mov rsi, [rbp - RG_SUB]
    call type_is_subtype
    test eax, eax
    jnz .cycle

    mov rdi, [rbp - RG_CLS]
    mov rsi, [rel abck_registry]
    call abc_state_get
    test rax, rax
    jz .done
    mov [rbp - RG_REG], rax
    mov rdi, [rbp - RG_SUB]
    call abc_ref
    mov [rbp - RG_REF], rax
    mov rdi, [rbp - RG_REG]
    mov rsi, rax
    call set_add
    ERR_M1 .raised_ref
    mov rdi, [rbp - RG_REF]
    call obj_decref
    mov rdi, [rbp - RG_REG]
    call obj_decref
    inc qword [rel abc_invalidation_counter]

    ; Propagate PEP 634 SEQUENCE / MAPPING flag from the ABC to subclass and
    ; all of its existing subclasses.
    mov rax, [rbp - RG_CLS]
    mov rsi, [rax + PyTypeObject.tp_flags]
    mov rcx, TYPE_FLAG_SEQUENCE | TYPE_FLAG_MAPPING
    and rsi, rcx
    jz .done
    mov rdi, [rbp - RG_SUB]
    call abc_set_collection_flag_recursive

.done:
    mov rax, [rbp - RG_SUB]
    mov rdi, rax
    call obj_incref
    mov rax, [rbp - RG_SUB]
    leave
    ret
.raised_ref:
    mov rdi, [rbp - RG_REF]
    call obj_decref
    mov rdi, [rbp - RG_REG]
    call obj_decref
    RET_NULL
    leave
    ret
.not_a_class:
    SET_EXC exc_TypeError_type, "Can only register classes"
    leave
    ret
.cycle:
    SET_EXC exc_RuntimeError_type, "Refusing to create an inheritance cycle"
    leave
    ret
.abc_not_a_class:
    SET_EXC exc_TypeError_type, \
        "issubclass() arg 2 must be a class, a tuple of classes, or a union"
    leave
    ret
.bad:
    CSTRING rdi, "_abc_register expected 2 arguments, got "
    xor edx, edx                ; rsi is still the count
    call set_type_error_counted
    leave
    ret
END_FUNC abc_register_func

;; ============================================================================
;; _get_dump(cls) -> (registry, cache, negative_cache, negative_cache_version)
;; Fails: 0
;; ============================================================================
GD_CLS   equ 8
GD_TUP   equ 16
GD_FRAME equ 16             ; + 0 pushes = 16
DEF_FUNC abc_get_dump_func, GD_FRAME
    CSTRING rdx, "_abc._get_dump() takes no keyword arguments"
    CSTRING rcx, "_abc._get_dump() takes exactly one argument ("
    call abc_class_arg
    ERR_NULL .fail
    mov [rbp - GD_CLS], rax
    mov edi, 4
    call tuple_new
    mov [rbp - GD_TUP], rax

    %macro GD_SLOT 2
    mov rdi, [rbp - GD_CLS]
    mov rsi, [rel %2]
    call abc_state_get
    test rax, rax
    jnz %%have
    lea rax, [rel none_singleton]
    INCREF rax
    %%have:
    mov rcx, [rbp - GD_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + %1 * 8], rax
    %endmacro

    GD_SLOT 0, abck_registry
    GD_SLOT 1, abck_cache
    GD_SLOT 2, abck_negative_cache
    GD_SLOT 3, abck_negative_cache_version

    mov rax, [rbp - GD_TUP]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC abc_get_dump_func

;; ============================================================================
;; _reset_registry(cls) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC abc_reset_registry_func
    CSTRING rdx, "_abc._reset_registry() takes no keyword arguments"
    CSTRING rcx, "_abc._reset_registry() takes exactly one argument ("
    call abc_class_arg
    ERR_NULL .fail
    mov rdi, rax
    mov rsi, [rel abck_registry]
    call abc_fresh_set
    ERR_NULL .fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC abc_reset_registry_func

;; ============================================================================
;; _reset_caches(cls) -> None
;; Fails: 0
;; ============================================================================
RC_CLS   equ 8
RC_FRAME equ 16             ; + 0 pushes = 16
DEF_FUNC abc_reset_caches_func, RC_FRAME
    CSTRING rdx, "_abc._reset_caches() takes no keyword arguments"
    CSTRING rcx, "_abc._reset_caches() takes exactly one argument ("
    call abc_class_arg
    ERR_NULL .fail
    mov [rbp - RC_CLS], rax
    mov rdi, rax
    mov rsi, [rel abck_cache]
    call abc_fresh_set
    ERR_NULL .fail
    mov rdi, [rbp - RC_CLS]
    mov rsi, [rel abck_negative_cache]
    call abc_fresh_set
    ERR_NULL .fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC abc_reset_caches_func

;; ============================================================================
;; abc_module_create() -> rax = PyModuleObject*
;; Module construction for _abc.
;; ============================================================================

ABC_S1    equ 24            ; spill slots, by nesting depth
ABC_FRAME equ 32            ; 16 + 8 slots + 8 pad, + 2 pushes = 48, 16-aligned
DEF_FUNC abc_module_create, ABC_FRAME
    push rbx
    push r12

    ; The state keys, interned once and kept for the process (the module can
    ; be created again by import_fresh_module; the keys are not).
    cmp qword [rel abck_cache], 0
    jne .keys_ready
    %macro ABC_KEY 2
    CSTRING rdi, %2
    call str_intern_cstr
    mov [rel %1], rax
    %endmacro
    ABC_KEY abck_registry, "_abc_registry"
    ABC_KEY abck_negative_cache, "_abc_negative_cache"
    ABC_KEY abck_negative_cache_version, "_abc_negative_cache_version"
    ABC_KEY abck_abstractmethods, "__abstractmethods__"
    ABC_KEY abck_cache, "_abc_cache"     ; last: the readiness test reads it
.keys_ready:

    call dict_new
    mov r12, rax

    MODULE_ADD_FUNC abc_get_cache_token,      abcm_get_cache_token
    MODULE_ADD_FUNC abc_init_func,            abcm_abc_init
    MODULE_ADD_FUNC abc_register_func,        abcm_abc_register
    MODULE_ADD_FUNC abc_instancecheck_func,   abcm_abc_instancecheck
    MODULE_ADD_FUNC abc_subclasscheck_func,   abcm_abc_subclasscheck
    MODULE_ADD_FUNC_KW abc_get_dump_func,        abcm_get_dump
    MODULE_ADD_FUNC_KW abc_reset_registry_func,  abcm_reset_registry
    MODULE_ADD_FUNC_KW abc_reset_caches_func,    abcm_reset_caches

    lea rdi, [rel abcm_name]
    call str_from_cstr_heap
    mov [rbp - ABC_S1], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - ABC_S1]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx

    pop r12
    pop rbx
    leave
    ret
END_FUNC abc_module_create

section .data
align 8
abc_invalidation_counter: dq 0
; Interned keys of the per-class ABC state in tp_dict (abc_module_create).
abck_registry:               dq 0
abck_cache:                  dq 0
abck_negative_cache:         dq 0
abck_negative_cache_version: dq 0
abck_abstractmethods:        dq 0

section .rodata
abcm_name:                 db "_abc", 0
abcm_get_cache_token:      db "get_cache_token", 0
abcm_abc_init:             db "_abc_init", 0
abcm_abc_register:         db "_abc_register", 0
abcm_abc_instancecheck:    db "_abc_instancecheck", 0
ic_class_attr:             db "__class__", 0
abcm_abc_subclasscheck:    db "_abc_subclasscheck", 0
abcm_get_dump:             db "_get_dump", 0
abcm_reset_registry:       db "_reset_registry", 0
abcm_reset_caches:         db "_reset_caches", 0

tae_prefix:     db "Can't instantiate abstract class ", 0
tae_singular_s: db " without an implementation for abstract method ", 0
tae_plural:     db " without an implementation for abstract methods ", 0
tae_comma:      db ", ", 0
tae_quote:      db "'", 0
