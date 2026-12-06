; pyo/instance_attr.asm - the attribute protocol for a heaptype instance
;
; tp_getattr and tp_setattr for heaptype instances: the __getattribute__ hook,
; descriptor and MRO resolution, and attribute storage (companion to class.asm,
; which owns the metatype, construction, and instance lifecycle).
;
; type_refresh_attr_flags lives here too: it is the cold half of both hot
; checks, and it answers the same questions they ask.

%include "macros.inc"
%include "object.inc"
extern dict_get
extern dict_set
extern type_number_methods
extern gc_alloc
extern gc_track
extern gc_dealloc
extern ap_free
extern obj_decref
extern obj_dealloc
extern set_exception
extern none_singleton
extern obj_incref
extern dict_new
extern str_from_cstr
extern str_from_cstr_heap
extern ap_strcmp
extern type_repr
extern exc_AttributeError_type
extern exc_TypeError_type
extern func_type
extern type_type
extern sub_list_for_type
extern object_method_getattribute
extern dunder_lookup
extern dunder_call_2
extern builtin_func_type
extern dict_type
extern tuple_type
extern int_type
extern str_type
extern staticmethod_type
extern method_new
extern instance_new
extern int_sub_new
extern str_sub_new
extern tuple_sub_fill
extern builtin_sub_init_base
extern classmethod_type
extern property_type
extern member_descr_type
extern getset_descr_type

; Kept in class.asm, which also uses them
extern base_slot
extern type_install_slots

section .text

;; ============================================================================
;; instance_getattr(rdi = instance, rsi = name str) -> rax = Value, or 0
;;
;; tp_getattr for a heaptype instance, and the entry point of the whole
;; attribute protocol -- checking `__getattribute__` first, since a class that
;; defines one intercepts every access whether or not the attribute exists.
;;
;; object's own is the one every class inherits, and calling it would be an
;; infinite regress, so it is recognised and skipped -- and
;; object.__getattribute__, which a user's almost always delegates to, enters
;; at instance_getattr_default below to skip the hook the same way CPython's
;; slot dispatch does.
;; ============================================================================
IGA_SELF  equ 8
IGA_NAME  equ 16
IGA_WHERE equ 24        ; out-parameter: where the answer came from, or NULL
IGA_UNBOUND equ 32      ; 1 when the caller will take a method UNBOUND
IGA_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
;; ============================================================================
;; instance_getattr_where(rdi = self, rsi = name, rdx = int64_t *from_inst_dict,
;;                        ecx = 1 to accept a method UNBOUND)
;;   -> rax = Value, and *rdx = 1 when the answer came out of the INSTANCE
;;      dict, 2 when it is a function the caller asked for unbound, or -1 on
;;      an exhaustive miss (MRO, inst_dict, generic, __getattr__, base slot all
;;      consulted) so callers must not re-walk the MRO.
;;
;; The unbound form exists so that `c.m()` does not build a bound method for
;; op_load_attr to take apart two instructions later: method_new is a gc_alloc,
;; two increfs and a gc_track, and the wrapper is released again immediately.
;; It has to be asked for rather than implied by the out-pointer, because
;; obj_getattr_opt shares this entry and getattr(c, 'm') must still answer a
;; bound method.
;;
;; instance_getattr with one more thing said.  Where the answer came from
;; matters because the descriptor protocol applies to what a TYPE supplies and
;; not to what an instance happens to be holding: a property stored in an
;; instance dict is a property object, not a call to its getter, and an object
;; with __get__ stored there is itself.
;;
;; The same shape as type_getattr / type_getattr_meta, and for the same reason.
;; An out-parameter in the caller's frame is re-entrant; a global would be
;; clobbered by any lookup a descriptor makes on its way through.
;; Fails: 0?
;; ============================================================================
global instance_getattr_where
DEF_FUNC instance_getattr_where, IGA_FRAME
    mov [rbp - IGA_WHERE], rdx
    mov [rbp - IGA_UNBOUND], rcx
    jmp instance_getattr.iga_body
END_FUNC instance_getattr_where

;; ============================================================================
;; instance_getattr(rdi = self, rsi = name) -> rax = Value
;;
;; The tp_getattr slot: instance_getattr_where with nowhere to report.
;; Fails: 0?
;; ============================================================================
DEF_FUNC instance_getattr, IGA_FRAME
    mov qword [rbp - IGA_WHERE], 0
    mov qword [rbp - IGA_UNBOUND], 0
.iga_body:
    CLEAR_ATTR_ERROR_PENDING
    mov [rbp - IGA_SELF], rdi
    mov [rbp - IGA_NAME], rsi
    test rdi, rdi
    jz .iga_default
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .iga_default
    ; object.__getattribute__ delegating back is not the hook running again:
    ; it asks for the ordinary resolution, and it says so by naming the object
    ; it is asking about.  CPython gets this from slot dispatch -- calling
    ; object's slot cannot reach the subclass's -- and this is the same thing
    ; said explicitly.
    mov rax, [gs:ThreadState.instance_getattr_skip]
    cmp rax, rdi
    jne .iga_hook
    mov qword [gs:ThreadState.instance_getattr_skip], 0
    jmp .iga_default
.iga_hook:
    mov rdi, [rdi + PyObject.ob_type]
    ; Fast-path bit check avoiding a full MRO walk on every attribute access
    ; when __getattribute__ is object's default.
    ; See TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN in object.inc for who maintains it.
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN
    jz .iga_default
    lea rsi, [rel ig_getattribute_name]
    call dunder_lookup
    V_TEST_PTR rax, rdx
    ja .iga_default
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jz .iga_drop_call
    extern object_method_getattribute
    lea r8, [rel object_method_getattribute]
    cmp [rax + PyBuiltinObject.func_ptr], r8
    jne .iga_drop_call
    mov rdi, rax
    call obj_decref
    jmp .iga_default
.iga_drop_call:
    mov rdi, rax
    call obj_decref
    jmp .iga_call
.iga_call:
    mov rdi, [rbp - IGA_SELF]
    mov rsi, [rbp - IGA_NAME]
    lea rdx, [rel ig_getattribute_name]
    call dunder_call_2          ; err: 0, absent or raised, is tested below
    test rax, rax
    jz .iga_raised
    leave
    ret
.iga_raised:
    ; Only an AttributeError (or subclass) means "absent": first fall back to
    ; __getattr__ if defined on self's type (live lookup so deleting __getattr__
    ; inside __getattribute__ is respected), otherwise leave attr_error_pending
    ; set for obj_getattr_opt / raise_no_attribute.  Any other exception
    ; propagates un-swallowed.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .iga_raised_bare
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .iga_raised_bare

    mov rax, [rbp - IGA_SELF]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel ig_getattr_name]
    call dunder_exists
    test eax, eax
    jz .iga_raised_attr

    ; Clear __getattribute__'s AttributeError and invoke __getattr__(self, name).
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    mov qword [gs:ThreadState.attr_error_pending], 0
    test rdi, rdi
    jz .iga_call_getattr
    call obj_decref
.iga_call_getattr:
    mov rdi, [rbp - IGA_SELF]
    mov rsi, [rbp - IGA_NAME]
    lea rdx, [rel ig_getattr_name]
    call dunder_call_2          ; err: 0, absent or raised, is tested below
    test rax, rax
    jz .iga_getattr_raised
    leave
    ret
.iga_getattr_raised:
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .iga_raised_bare
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .iga_raised_bare
.iga_raised_attr:
    mov qword [gs:ThreadState.attr_error_pending], 1
.iga_raised_bare:
    xor eax, eax
    leave
    ret
.iga_default:
    mov rdi, [rbp - IGA_SELF]
    mov rsi, [rbp - IGA_NAME]
    mov rdx, [rbp - IGA_WHERE]
    mov rcx, [rbp - IGA_UNBOUND]
    leave
    jmp instance_getattr_default
END_FUNC instance_getattr

;; ============================================================================
;; attr_is_data_descr(rdi = a Value) -> eax = 1 if it is a DATA descriptor
;;
;; CPython's rule is "its type defines __set__ or __delete__".  The three
;; builtin descriptor types are answered by identity; a user descriptor costs
;; two MRO walks, but only ever on the cold path that fills in a type's flags.
;;
;; staticmethod, classmethod and a plain function are deliberately NOT data
;; descriptors: they lose to an entry in the instance dict, and that is the
;; whole distinction this exists to draw.
;; ============================================================================
DEF_FUNC attr_is_data_descr, 8   ; 1 push below, so rsp stays 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .aidd_no                 ; an immediate is not a descriptor
    test rdi, rdi
    jz .aidd_no
    mov rbx, [rdi + PyObject.ob_type]
    test rbx, rbx
    jz .aidd_no

    lea rax, [rel member_descr_type]
    cmp rbx, rax
    je .aidd_yes
    lea rax, [rel getset_descr_type]
    cmp rbx, rax
    je .aidd_yes
    lea rax, [rel property_type]
    cmp rbx, rax
    je .aidd_yes

    ; Anything else is one only if its own type says so.  This answer must be
    ; EXACT: instance_getattr_default calls it live at .found_type to decide
    ; whether the MRO entry outranks the instance dict, and a non-data
    ; descriptor that answered yes there would beat an instance attribute.
    ; The cached flag's scan wants a different question and asks
    ; attr_may_be_data_descr below.
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .aidd_no
    mov rdi, rbx
    CSTRING rsi, "__set__"
    extern dunder_exists
    call dunder_exists
    test eax, eax
    jnz .aidd_yes
    mov rdi, rbx
    CSTRING rsi, "__delete__"
    call dunder_exists
    test eax, eax
    jnz .aidd_yes

.aidd_no:
    xor eax, eax
    pop rbx
    leave
    ret
.aidd_yes:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC attr_is_data_descr

;; ============================================================================
;; attr_is_get_data_descr(rdi = a Value) -> eax = 1 if it is a data descriptor
;; that ALSO defines __get__ (so it shadows instance/class dicts on READ).
;; A set-only / delete-only data descriptor does NOT shadow the dict on read.
;; ============================================================================
global attr_is_get_data_descr
DEF_FUNC attr_is_get_data_descr, 8      ; 1 push = 16, 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .aigdd_no
    test rdi, rdi
    jz .aigdd_no
    mov rbx, [rdi + PyObject.ob_type]
    test rbx, rbx
    jz .aigdd_no

    lea rax, [rel member_descr_type]
    cmp rbx, rax
    je .aigdd_yes
    lea rax, [rel getset_descr_type]
    cmp rbx, rax
    je .aigdd_yes
    lea rax, [rel property_type]
    cmp rbx, rax
    je .aigdd_yes

    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .aigdd_no
    call attr_is_data_descr
    test eax, eax
    jz .aigdd_no
    mov rdi, rbx
    CSTRING rsi, "__get__"
    call dunder_exists
    test eax, eax
    jnz .aigdd_yes
.aigdd_no:
    xor eax, eax
    pop rbx
    leave
    ret
.aigdd_yes:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC attr_is_get_data_descr

;; ============================================================================
;; attr_may_be_data_descr(rdi = a Value) -> eax = 1 if it could EVER be one
;;
;; The question TYPE_FLAG_MRO_HAS_DATA_DESCR actually needs, which is not the
;; one attr_is_data_descr answers.  That flag is computed when a class is
;; created and when something is stored ON that class -- but a descriptor's
;; OWN type can gain `__set__` long afterwards, and that write touches neither
;; the class holding the descriptor nor any of its bases:
;;
;;     class Lazy:
;;         def __get__(self, o, t=None): return 1
;;     class B: pass
;;     B.l = Lazy()            ; refreshes B; Lazy has no __set__ yet
;;     Lazy.__set__ = ...      ; refreshes Lazy, which B knows nothing about
;;     b.l = 7                 ; must still call the setter
;;
;; With the exact test the flag stayed clear and that store went straight into
;; the instance dict.  Nothing short of re-scanning every class in the process
;; on `__set__` keeps an exact answer true, so the flag means "there MIGHT be
;; one here" and the walk it gates decides for real -- op_store_attr and
;; instance_getattr_default both make a live attr_is_data_descr check once
;; they get there.  A false positive costs an MRO walk; the false negative was
;; a wrong answer.
;;
;; The over-approximation is exactly as wide as the uncertainty.  A static
;; type cannot gain `__set__` -- setattr on one is refused -- so only a value
;; whose type is a HEAPTYPE is in doubt, and a class body holding an instance
;; of a user class is overwhelmingly the descriptor idiom already.  Functions,
;; ints, strs, staticmethod and classmethod have static types and answer no.
;; ============================================================================
DEF_FUNC attr_may_be_data_descr, 8   ; 1 push below, so rsp stays 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .amdd_no                 ; an immediate is not a descriptor
    test rdi, rdi
    jz .amdd_no
    mov rbx, [rdi + PyObject.ob_type]
    test rbx, rbx
    jz .amdd_no
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .amdd_yes
    ; A static type is fixed, so the exact test is also the final one.
    pop rbx
    leave
    jmp attr_is_data_descr
.amdd_no:
    xor eax, eax
    pop rbx
    leave
    ret
.amdd_yes:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC attr_may_be_data_descr

;; ============================================================================
;; dict_has_data_descr(rdi = a dict) -> eax = 1 if any value is a data descr
;;
;; The dense entries array, holes skipped -- the same walk dict.copy() makes.
;; ============================================================================
DEF_FUNC dict_has_data_descr
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    xor r14d, r14d
.dhdd_loop:
    OBJ_LOCK rbx
    cmp r14, [rbx + PyDictObject.capacity]
    jge .dhdd_unlock_no
    mov rax, [rbx + PyDictObject.entries]
    imul rcx, r14, DICT_ENTRY_SIZE
    add rax, rcx
    mov r12, [rax + DictEntry.key]
    test r12, r12
    jz .dhdd_unlock_next
    mov rdi, [rax + DictEntry.value]
    V_TEST_PTR rdi, rcx
    ja .dhdd_ask
    test rdi, rdi
    jz .dhdd_unlock_next
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel getset_descr_type]
    cmp rcx, rdx
    jne .dhdd_ask
    test qword [rdi + PyGetSetDescrObject.gs_flags], GS_LAYOUT
    jnz .dhdd_unlock_next
.dhdd_ask:
    mov r13, rdi
    INCREF_V r13, rcx
    OBJ_UNLOCK rbx
    mov rdi, r13
    call attr_may_be_data_descr
    push rax
    push rax
    DECREF_V r13, rcx
    pop rax
    pop rax
    test eax, eax
    jnz .dhdd_yes
    jmp .dhdd_next
.dhdd_unlock_next:
    OBJ_UNLOCK rbx
.dhdd_next:
    inc r14
    jmp .dhdd_loop
.dhdd_unlock_no:
    OBJ_UNLOCK rbx
.dhdd_no:
    xor eax, eax
    jmp .dhdd_out
.dhdd_yes:
    mov eax, 1
.dhdd_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_has_data_descr

;; ============================================================================
;; type_bump_version(rdi = a type, or NULL) -> nothing
;;
;; Give the type a fresh version number so every inline cache guarding on its
;; prior version misses.  The version is the high 32 bits of tp_flags; see
;; TYPE_VERSION_SHIFT in object.inc for why it lives there.
;;
;; Zero is the "never cached" sentinel, so the counter skips it on wraparound
;; the way dk_version does.  Wrapping is not a correctness question either
;; way -- a stale cache entry would have to survive 2^32 intervening class
;; mutations AND land on the one type that reused its number -- but skipping
;; zero keeps the sentinel meaning one thing.
;;
;; Every caller reaches this through type_refresh_attr_flags, which already
;; runs at class creation and from type_setattr and already pushes its answer
;; down every subclass.  That recursion is the whole reason the version can be
;; a single word: a change to a base invalidates its subclasses' caches
;; because the walk stamps each of them too.
;; ============================================================================
DEF_FUNC_BARE type_bump_version
    test rdi, rdi
    jz .tbv_out
.tbv_ver_retry:
    mov eax, 1
    lock xadd [rel type_version_counter], eax
    inc eax                         ; eax = new version value
    jz .tbv_ver_retry               ; skip 0 (sentinel for unversioned)
    mov ecx, eax                    ; keep new 32-bit version in ecx
.tbv_cas:
    mov rax, [rdi + PyTypeObject.tp_flags]
    mov edx, eax                    ; keep low 32 flag bits
    mov r8, rcx
    shl r8, TYPE_VERSION_SHIFT
    or rdx, r8
    lock cmpxchg [rdi + PyTypeObject.tp_flags], rdx
    jne .tbv_cas
.tbv_out:
    ret
END_FUNC type_bump_version

;; ============================================================================
;; type_bump_version_tree(rdi = a type) -> nothing
;;
;; Bump tp_version on rdi and every subclass so type_cache entries referencing
;; this class hierarchy are invalidated before tp_dict mutation.
;; ============================================================================
global type_bump_version_tree
DEF_FUNC type_bump_version_tree
    push rbx
    push r12
    push r13
    push r14
    test rdi, rdi
    jz .tbvt_out
    mov rbx, rdi
    call type_bump_version
    mov rdi, rbx
    extern sub_list_snapshot
    call sub_list_snapshot
    test rax, rax
    jz .tbvt_out
    mov r12, rax
    mov r13, [r12 + PyListObject.ob_size]
    xor r14d, r14d
.tbvt_loop:
    cmp r14, r13
    jge .tbvt_drop
    mov rax, [r12 + PyListObject.ob_item]
    mov rdi, [rax + r14*8]
    test rdi, rdi
    jz .tbvt_next
    call type_bump_version_tree
.tbvt_next:
    inc r14
    jmp .tbvt_loop
.tbvt_drop:
    mov rdi, r12
    call obj_decref
.tbvt_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_bump_version_tree

;; ============================================================================
;; type_clear_version_tree(rdi = a type) -> nothing
;;
;; Clear tp_version to 0 on rdi and every subclass so type_lookup_cached will
;; not populate new cache entries during a concurrent tp_dict mutation.
;; ============================================================================
global type_clear_version_tree
DEF_FUNC type_clear_version_tree
    push rbx
    push r12
    push r13
    push r14
    test rdi, rdi
    jz .tcvt_out
    mov rbx, rdi
.tcvt_cas:
    mov rax, [rbx + PyTypeObject.tp_flags]
    mov edx, eax                    ; keep low 32 flag bits, version = 0
    lock cmpxchg [rbx + PyTypeObject.tp_flags], rdx
    jne .tcvt_cas
    mov rdi, rbx
    call sub_list_snapshot
    test rax, rax
    jz .tcvt_out
    mov r12, rax
    mov r13, [r12 + PyListObject.ob_size]
    xor r14d, r14d
.tcvt_loop:
    cmp r14, r13
    jge .tcvt_drop
    mov rax, [r12 + PyListObject.ob_item]
    mov rdi, [rax + r14*8]
    test rdi, rdi
    jz .tcvt_next
    call type_clear_version_tree
.tcvt_next:
    inc r14
    jmp .tcvt_loop
.tcvt_drop:
    mov rdi, r12
    call obj_decref
.tcvt_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_clear_version_tree

;; ============================================================================
;; type_refresh_attr_flags(rdi = a heaptype) -> nothing
;; Recompute MRO attribute flags and bump version across the subclass tree.
;; ============================================================================
DEF_FUNC type_refresh_attr_flags
    push rbx
    push r12
    push r13
    push r14
    test rdi, rdi
    jz .trg_out
    mov rbx, rdi

    extern type_lock
    RT_LOCK_GATED type_lock

    ; Compute all refreshed flags in r13 FIRST, then publish them atomically
    ; via lock cmpxchg BEFORE stamping the new tp_version.  Never transiently
    ; clear TYPE_FLAG_MRO_HAS_DATA_DESCR / TYPE_FLAG_HAS_DEL while concurrent
    ; readers inspect tp_flags.
    xor r13d, r13d                      ; r13 = new flag bitmask

    lea rsi, [rel ig_getattribute_name]
    call dunder_lookup
    V_TEST_PTR rax, rdx
    ja .trg_data_descr                  ; nothing in the MRO, or not a pointer
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jz .trg_drop_set
    lea r8, [rel object_method_getattribute]
    cmp [rax + PyBuiltinObject.func_ptr], r8
    jne .trg_drop_set
    mov rdi, rax
    call obj_decref
    jmp .trg_data_descr
.trg_drop_set:
    mov rdi, rax
    call obj_decref
    or r13, TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN

.trg_data_descr:
    mov r12, rbx                        ; the MRO walker
.trg_mro:
    test r12, r12
    jz .trg_has_del
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .trg_mro_next
    call dict_has_data_descr
    test eax, eax
    jz .trg_mro_next
    or r13, TYPE_FLAG_MRO_HAS_DATA_DESCR
    test qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .trg_mro_next
    or r13, TYPE_FLAG_HEAP_DATA_DESCR
    jmp .trg_has_del
.trg_mro_next:
    MRO_NEXT r12, rbx
    jmp .trg_mro

.trg_has_del:
    mov rdi, rbx
    lea rsi, [rel trg_del_name]
    call dunder_exists
    test eax, eax
    jz .trg_publish_flags
    or r13, TYPE_FLAG_HAS_DEL

.trg_publish_flags:
    mov r8, ~(TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN | TYPE_FLAG_MRO_HAS_DATA_DESCR | \
              TYPE_FLAG_HEAP_DATA_DESCR | TYPE_FLAG_HAS_DEL)
.trg_cas:
    mov rax, [rbx + PyTypeObject.tp_flags]
    mov rdx, rax
    and rdx, r8
    or rdx, r13
    lock cmpxchg [rbx + PyTypeObject.tp_flags], rdx
    jne .trg_cas

    mov rdi, rbx
    call type_bump_version

.trg_children:
    RT_UNLOCK_GATED type_lock
    mov rdi, rbx
    call sub_list_snapshot
    test rax, rax
    jz .trg_out
    mov r12, rax
    mov r13, [r12 + PyListObject.ob_size]
    xor r14d, r14d
.trg_loop:
    cmp r14, r13
    jge .trg_drop
    mov rax, [r12 + PyListObject.ob_item]
    mov rdi, [rax + r14*8]
    test rdi, rdi
    jz .trg_next
    call type_refresh_attr_flags
.trg_next:
    inc r14
    jmp .trg_loop
.trg_drop:
    mov rdi, r12
    call obj_decref

.trg_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_refresh_attr_flags

; Give back the descriptor IG_HELD is keeping alive, if there is one.  Every
; exit has produced its own owned result by the time this runs, so a __del__
; reached from here cannot take the answer with it.  Two pushes: this frame
; leaves rsp 16-aligned at the epilogue.
%macro IG_RELEASE_HELD 0
    cmp qword [rbp - IG_HELD], 0
    je %%none
    push rax
    push rdx
    mov rdi, [rbp - IG_HELD]
    mov qword [rbp - IG_HELD], 0
    DECREF_V rdi, rsi
    pop rdx
    pop rax
%%none:
%endmacro

;; ============================================================================
;; inst_dict_get(rdi=instance, rsi=name) -> rax=owned Value (0 on miss/error),
;;                                          rdx=dict_get error code (-1 or -2)
;;
;; Safe instance-dict lookup: in single-threaded mode tail-calls dict_get;
;; when rt_threaded != 0 pins inst_dict under OBJ_LOCK inst so concurrent
;; `obj.__dict__ = new_dict` cannot free the dict during dict_get.
;; ============================================================================
DEF_FUNC_LOCAL inst_dict_get, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .idg_mt
    LOAD_INST_DICT rdi, rbx, .idg_miss
    test rdi, rdi
    jz .idg_miss
    pop rbx
    leave
    jmp dict_get
.idg_mt:
    OBJ_LOCK rbx
    LOAD_INST_DICT rax, rbx, .idg_mt_unlock_miss
    test rax, rax
    jz .idg_mt_unlock_miss
    INCREF_OBJ rax, rcx
    OBJ_UNLOCK rbx
    mov rbx, rax
    mov rdi, rbx
    call dict_get                       ; err: forwarded to caller via rax/rdx
    push rax
    push rdx                            ; 2 pushes = 16-aligned
    mov rdi, rbx
    call obj_decref
    pop rdx
    pop rax
    pop rbx
    leave
    ret
.idg_mt_unlock_miss:
    OBJ_UNLOCK rbx
.idg_miss:
    xor eax, eax
    mov rdx, -1
    pop rbx
    leave
    ret
END_FUNC inst_dict_get

;; ============================================================================
;; instance_getattr_default(PyInstanceObject *self, PyObject *name,
;;                          int64_t *from_inst_dict_or_null,
;;                          ecx = 1 to accept a method UNBOUND) -> Value
;; Look up an attribute on an instance, without the __getattribute__ hook.
;; 1. Check type->tp_dict (walk MRO via type_lookup_cached)
;; 2. If data descriptor, use it; else check self->inst_dict
;; 3. If found in type dict and callable, create bound method
;; 4. If found, INCREF and return
;; 5. If not found, generic attrs, __getattr__, base tp_getattr, then miss (-1)
;;
;; rdi = instance, rsi = name (PyStrObject*)
;; Returns: owned reference to attribute value, or NULL.  NULL with nothing
;; pending is "absent"; with an AttributeError pending and attr_error_pending
;; set it is a hook saying absent; with anything else pending it is a failure.
;; Fails: 0?
;; ============================================================================

IG_NAME   equ 8
IG_ORIGIN equ 16        ; the type the MRO walk started from
IG_DESCR1 equ 24        ; 1 when the MRO was consulted BEFORE the dict
IG_WHERE  equ 32        ; out-parameter: set to 1 for an instance-dict hit
IG_UNBOUND equ 40       ; 1 when the caller will take a method unbound
; A reference to what the MRO walk found, held across the instance-dict lookup
; and released at every exit.  See .ft_beaten_by_inst.
IG_HELD   equ 48
IG_FRAME  equ 56            ; + 3 pushes = 80, 16-aligned
global instance_getattr_default
DEF_FUNC instance_getattr_default, IG_FRAME
    push rbx
    push r12
    push r13
    CLEAR_ATTR_ERROR_PENDING

    mov rbx, rdi                ; rbx = self (instance)
    mov r12, rsi                ; r12 = name
    mov [rbp - IG_NAME], rsi    ; r12 is reused as scratch further down
    mov qword [rbp - IG_DESCR1], 0
    mov qword [rbp - IG_HELD], 0
    ; rdx is the out-parameter, or NULL.  Everything but .found_inst leaves it
    ; at 0, so only an instance-dict hit reports one.
    mov [rbp - IG_WHERE], rdx
    mov [rbp - IG_UNBOUND], rcx
    test rdx, rdx
    jz .ig_no_where
    mov qword [rdx], 0
.ig_no_where:

    ; Always consult the MRO before the instance dict, matching CPython's
    ; PyObject_GenericGetAttr: data descriptors win immediately, non-data
    ; descriptors / class attributes yield to the instance dict, and class
    ; mutations during an instance-dict probe cannot change what MRO saw.
    mov qword [rbp - IG_DESCR1], 1

.check_type_dict:

    ; Not in inst_dict -- ask the class what it defines for this name.  That
    ; is an MRO walk with a dict probe per entry, and the answer only changes
    ; when a class in the MRO is written to, so type_lookup_cached keeps it
    ; against the type's version.  It walks unchanged on a miss, and for a
    ; static type, which has no version.
    mov rdi, [rbx + PyObject.ob_type]
    mov [rbp - IG_ORIGIN], rdi
    mov rsi, r12
    extern type_lookup_cached
    call type_lookup_cached             ; rax = owned Value (or 0), rcx = the owner
    test rax, rax
    jnz .found_type
.ig_mro_miss:

    ; Nothing in the MRO.  On the descriptor-first order that leaves the
    ; instance dict still unread.
    cmp qword [rbp - IG_DESCR1], 0
    je .not_found
    mov qword [rbp - IG_DESCR1], 0
    mov rdi, rbx
    mov rsi, [rbp - IG_NAME]
    call inst_dict_get
    ERR_DICT_GET .getattr_unwind
    test rax, rax
    jnz .found_inst
    jmp .not_found

.found_inst:
    ; Found in instance dict — INCREF and return raw value.  Tell the caller,
    ; if it asked: this value gets no descriptor protocol run over it.
    mov rcx, [rbp - IG_WHERE]
    test rcx, rcx
    jz .found_inst_nowhere
    mov qword [rcx], 1
.found_inst_nowhere:
    mov r13, rax                ; save payload (already owned from dict_get)
    mov r12, rdx                ; save tag (name no longer needed)
    mov rax, r13
    mov rdx, r12                ; restore tag from dict_get
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.found_type:
    ; type_lookup_cached returns an owned Value; park pointers in IG_HELD
    ; so every exit releases it automatically via IG_RELEASE_HELD.
    V_TEST_PTR rax, rdx
    ja .ft_check_descr
    mov [rbp - IG_HELD], rax
.ft_check_descr:
    ; On the descriptor-first order the instance dict has not been consulted
    ; yet, and it outranks everything here except a data descriptor.
    cmp qword [rbp - IG_DESCR1], 0
    je .found_type_dispatch
    mov qword [rbp - IG_DESCR1], 0      ; ask once
    V_TEST_PTR rax, rdx
    ja .ft_beaten_by_inst
    push rax
    sub rsp, 8
    mov rdi, rax
    call attr_is_get_data_descr
    add rsp, 8
    pop rdi
    test eax, eax
    mov rax, rdi
    jnz .found_type_dispatch            ; data descriptor with __get__: it wins
.ft_beaten_by_inst:
    ; Not one.  If the instance has the name, that is the answer.
    ; IG_HELD already holds our owned ref across the instance dict lookup.
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, [rbp - IG_NAME]
    call inst_dict_get
    ERR_DICT_GET .ig_dict_raised
    test rax, rax
    jz .ft_no_inst
    add rsp, 16                         ; drop the saved type-dict answer
    jmp .found_inst
.ft_no_inst:
    add rsp, 8
    pop rax

.found_type_dispatch:
    ; Found in type dict — handle method binding.
    ; Descriptors (staticmethod, classmethod, property) are returned as-is
    ; for LOAD_ATTR to unwrap, since LOAD_ATTR knows the push convention.
    ; Member descriptors (slots) read from fixed instance offset.
    ; Regular callables are bound to the instance.
    mov r13, rax                ; r13 = attr Value (borrowed via IG_HELD)
    V_TEST_PTR r13, rdx
    ja .found_type_raw          ; non-pointer — return as-is

    mov rcx, [rax + PyObject.ob_type]

    ; Check for member descriptor (slot) → read from instance offset
    extern member_descr_type
    lea rdx, [rel member_descr_type]
    cmp rcx, rdx
    je .found_slot

    ; A getset descriptor calls its getter.  int, float and complex register
    ; real/imag/numerator/denominator this way, and a subclass instance
    ; reaches them here rather than through the base's tp_getattr.
    extern getset_descr_type
    lea rdx, [rel getset_descr_type]
    cmp rcx, rdx
    je .found_getset

    ; Check for staticmethod/classmethod/property → return raw descriptor
    ; LOAD_ATTR handles unwrapping with the correct push convention
    lea rdx, [rel staticmethod_type]
    cmp rcx, rdx
    je .found_type_raw

    lea rdx, [rel classmethod_type]
    cmp rcx, rdx
    je .found_type_raw
    extern classmethod_descriptor_type
    lea rdx, [rel classmethod_descriptor_type]
    cmp rcx, rdx
    je .found_type_raw

    lea rdx, [rel property_type]
    cmp rcx, rdx
    je .found_type_raw

    ; Whether it binds is the object's question, not its type's: a Python
    ; function always does, and a builtin does only when it is a method or a
    ; wrapper descriptor rather than a module-level function.  Types, classes
    ; and other callables are returned as they stand.  builtin_should_bind
    ; also refuses a descriptor that meets a receiver of the wrong class, which
    ; is where CPython raises it -- at the access, not at the call.
    mov rdi, r13
    mov rsi, rbx
    extern builtin_should_bind
    call builtin_should_bind
    ERR_M1 .getattr_unwind
    test eax, eax
    jnz .bind_method
    jmp .found_type_raw

.bind_method:
    ; A caller that is about to CALL this does not need the wrapper: it wants
    ; the function and the receiver, which is what op_load_attr takes the
    ; wrapper apart to get.  Answer with the function and say so, and the
    ; gc_alloc, the gc_track, the two increfs and the immediate dealloc all go.
    cmp qword [rbp - IG_UNBOUND], 0
    je .bind_method_wrapped
    mov rcx, [rbp - IG_WHERE]
    test rcx, rcx
    jz .bind_method_wrapped
    mov qword [rcx], 2          ; "a function, not bound"
    mov rax, r13
    INCREF rax
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.bind_method_wrapped:
    ; Function found in type dict — create bound method
    mov rdi, r13                ; func
    mov rsi, rbx                ; self (instance)
    call method_new
    ; rax = bound method (method_new INCREFs func and self)
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.found_slot:
    ; Member descriptor found — read the value out of the instance.
    ; A __slots__ value is instance storage exactly as a dict entry is, so it
    ; reports the same way: the descriptor protocol does not run over it.
    mov rcx, [rbp - IG_WHERE]
    test rcx, rcx
    jz .found_slot_nowhere
    mov qword [rcx], 1
.found_slot_nowhere:
    ; r13 = member descriptor, rbx = instance.  The descriptor is an OFFSET
    ; into an instance of the class it was made for, and it need not have come
    ; from this one's: `class Sneaky: borrowed = Other.slot` puts it in a
    ; class with a different layout.
    extern member_check_receiver
    mov rdi, r13
    mov rsi, rbx
    call member_check_receiver  ; refuses when the layouts do not match
    ERR_NULL .getattr_unwind
    mov rcx, [r13 + PyMemberDescrObject.md_offset]
    cmp qword [r13 + PyMemberDescrObject.md_nullable], 2
    je .found_slot_double
    OBJ_LOCK rbx
    SLOT_ADDR rdx, rbx, rcx
    mov rax, [rdx]             ; slot Value
    test rax, rax
    jz .found_slot_unset
    INCREF_V rax, rdx
    OBJ_UNLOCK rbx
.found_slot_ret:
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret
.found_slot_unset:
    OBJ_UNLOCK rbx
    cmp qword [r13 + PyMemberDescrObject.md_nullable], 0
    je .slot_not_set
    lea rax, [rel none_singleton]
    jmp .found_slot_ret
.found_slot_double:
    mov rax, [rbx + rcx]
    V_FROM_F64 rax, rdx
    jmp .found_slot_ret

.found_getset:
    ; getset_descr_get answers a Value, or 0 with the exception pending --
    ; which, with the flag clear, is this lookup's own failure.
    mov rdi, r13
    mov rsi, rbx
    extern getset_descr_get
    call getset_descr_get       ; err: its 0, exception pending, is ours
    test rax, rax
    jnz .getset_result
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .getset_result
    mov rdi, rbx
    mov rsi, [rbp - IG_NAME]
    call attr_getattr_hook
.getset_result:
    mov rcx, [rbp - IG_WHERE]
    test rcx, rcx
    jz .getset_out
    mov qword [rcx], 1          ; the getter or hook already resolved the value
.getset_out:
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.found_type_raw:
    ; Not callable, SmallInt, or descriptor — INCREF and return
    INCREF_V r13, r12
    mov rax, r13
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.slot_not_set:
    ; A __slots__ slot that has never been assigned is ABSENT, and __getattr__
    ; is the hook for absent -- the same join attr_getattr_hook makes for a
    ; property whose getter says so.  Asked only when the class has one:
    ; without it the direct raise below is what names the type and the
    ; attribute, and returning NULL instead would let LOAD_ATTR's fallback
    ; find the member descriptor in tp_dict and hand THAT back.
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel ig_getattr_name]
    call dunder_exists
    test eax, eax
    jnz .ig_ask_getattr

    ; CPython names the type and the attribute here as it does everywhere
    ; else.  Installed rather than raised, with attr_error_pending saying so,
    ; as .getattr_raised does: unwinding from here skipped hasattr()'s and
    ; getattr()'s native frames, so hasattr(o, "slot") raised instead of
    ; answering False.  The callers that would otherwise fall back to the type
    ; dict -- and find the member descriptor there -- check the flag first.
    mov rdi, rbx
    mov rsi, [rbp - IG_NAME]
    extern set_no_attribute
    call set_no_attribute
    mov qword [gs:ThreadState.attr_error_pending], 1
    RET_NULL
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.not_found:
    ; __class__ and __dict__ are part of ordinary resolution, not of the hook:
    ; CPython answers them from getsets on the type, so a class that defines
    ; __getattr__ never sees either name.  Asking the hook first made
    ; `self.__dict__` INSIDE a __getattr__ re-enter it -- which is how
    ; typing.py's _BaseGenericAlias.__getattr__ is written, and it recursed
    ; until the stack ran out, taking the whole typing module with it.
    mov rdi, rbx
    mov rsi, [rbp - IG_NAME]
    extern obj_generic_attr
    call obj_generic_attr
    test rax, rax
    jz .ig_ask_getattr
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ig_ask_getattr:
    ; Ordinary lookup missed.  __getattr__ is Python's hook for exactly that
    ; -- it runs only when normal resolution fails -- and it was never
    ; consulted, so a class defining it got a bare AttributeError.
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel ig_getattr_name]
    call dunder_exists
    test eax, eax
    jz .really_not_found
    ; A __getattr__ explicitly set to None is not absent.  CPython calls it and
    ; the call fails as "'NoneType' object is not callable"; treating it as
    ; absent turned that into a plain AttributeError, which is what a caller
    ; would then swallow.  dunder_call_2 raises it, so just let it through.

    ; dunder_call_2(self, name, "__getattr__", TAG_PTR)
    mov rdi, rbx
    mov rsi, [rbp - IG_NAME]    ; the attribute name str
    lea rdx, [rel ig_getattr_name]
    extern dunder_call_2
    call dunder_call_2          ; err: 0, absent or raised, goes to .getattr_raised
    test rax, rax
    jz .getattr_raised          ; the slot is present, so NULL means it raised
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.getattr_raised:
    ; An AttributeError from __getattr__ is the protocol saying "absent", and
    ; getattr(o, n, default) and hasattr() have to be able to see that and
    ; answer.  Unwinding from here skips their native frames entirely, so they
    ; never got the chance.  Hand back NULL with the exception still pending
    ; and a flag saying so; raise_no_attribute propagates it rather than
    ; replacing it, so `o.missing` still reports what __getattr__ raised.
    ;
    ; Anything else is a genuine failure in the middle of a lookup, and goes
    ; back as 0 with the exception pending and the flag clear.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .getattr_unwind
    push rax
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    extern type_is_subtype
    call type_is_subtype
    pop rcx
    test eax, eax
    jz .getattr_unwind
    mov qword [gs:ThreadState.attr_error_pending], 1
    RET_NULL
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret
.getattr_unwind:
    ; 0 with the exception pending and the flag clear: a failure, which every
    ; reader of a tp_getattr tells from "absent" by exactly that.
    RET_NULL
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.really_not_found:
    ; A builtin base may answer through its own tp_getattr rather than a
    ; tp_dict entry -- bytes.decode and str.encode live there -- and a
    ; subclass inherits those.  Only the *base's* slot: this type's own is
    ; instance_getattr, which is where we already are.
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, PyTypeObject.tp_getattr
    call base_slot
    test rax, rax
    jz .no_base_getattr
    lea rcx, [rel instance_getattr]
    cmp rax, rcx
    je .no_base_getattr
    mov rdi, rbx
    mov rsi, [rbp - IG_NAME]
    call rax
    GETATTR_HOOK_SKIP .ig_base_ok
    ERR_PENDING .getattr_unwind
.ig_base_ok:
    test rax, rax
    jz .no_base_getattr
    ; It hands back an *unbound* builtin -- its own instances reach it through
    ; LOAD_ATTR's method form -- so bind it here, where the caller is about to
    ; be told the answer came from a heaptype and needs no self.
    ;
    ; Unconditionally, unlike the type-dict path above: what a base's
    ; tp_getattr answers is built on the spot and never stamped, so its
    ; func_kind says FUNCTION and builtin_should_bind would decline it.  It is
    ; a method of that base by construction -- bytes.decode reached from a
    ; bytes subclass -- so the question does not arise.
    V_TEST_PTR rax, rdx
    ja .base_getattr_done
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jz .base_getattr_done
    mov rdi, rax
    mov rsi, rbx
    push rax
    call method_new
    mov r13, rax
    pop rdi
    call obj_decref
    mov rax, r13
.base_getattr_done:
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret

.no_base_getattr:
    mov rcx, [rbp - IG_WHERE]
    test rcx, rcx
    jz .no_base_nowhere
    mov qword [rcx], -1         ; exhaustive miss: do not re-walk MRO
.no_base_nowhere:
    RET_NULL
    IG_RELEASE_HELD
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ig_dict_raised:                ; the instance dict could not be searched
    add rsp, 16                 ; the saved type-dict answer; IG_HELD has it
    jmp .getattr_unwind
END_FUNC instance_getattr_default

;; ============================================================================
;; attr_ask_getattr(rdi = object, rsi = name str) -> rax = the hook's answer,
;;   a Value and a new reference; or 0 with nothing pending when the type has
;;   no __getattr__; or 0 with an AttributeError pending and
;;   attr_error_pending set, the hook saying "absent"; or 0 with any other
;;   exception pending, a real failure
;;
;; The last step of a lookup that has found nothing, for a type whose own
;; tp_getattr does the search (exceptions): CPython's slot_tp_getattr_hook
;; calls __getattr__ once __getattribute__ fails, whatever the type.
;; instance_getattr asks it inline at .ig_ask_getattr, with the same
;; contract.  A __getattr__ set to None is present, and calling it fails.
;; Fails: 0?
;; ============================================================================
AAG_OBJ   equ 8
AAG_NAME  equ 16
AAG_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global attr_ask_getattr
DEF_FUNC attr_ask_getattr, AAG_FRAME
    mov [rbp - AAG_OBJ], rdi
    mov [rbp - AAG_NAME], rsi
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel ig_getattr_name]
    call dunder_exists
    test eax, eax
    jz .aag_none
    mov rdi, [rbp - AAG_OBJ]
    mov rsi, [rbp - AAG_NAME]
    lea rdx, [rel ig_getattr_name]
    call dunder_call_2          ; err: 0 means it raised; sorted below
    test rax, rax
    jnz .aag_out
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .aag_none
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .aag_none
    mov qword [gs:ThreadState.attr_error_pending], 1
.aag_none:
    xor eax, eax
.aag_out:
    leave
    ret
END_FUNC attr_ask_getattr

;; ============================================================================
;; attr_getattr_hook(rdi = the object, rsi = the name str)
;;   -> rax = Value; 0 means the exception is still pending
;;
;; Offer a FAILED lookup to __getattr__.  instance_getattr asks the hook at
;; .ig_ask_getattr when the search found nothing, but a search that found the
;; attribute and then failed running it is the same thing to Python: a
;; @property whose getter raises AttributeError is absent, and a class with a
;; __getattr__ must get its chance at the name.
;;
;;     class G:
;;         @property
;;         def v(self): raise AttributeError("not here")
;;         def __getattr__(self, n): return "fallback:" + n
;;     G().v                       ; "fallback:v", not AttributeError
;;
;; CPython has no seam here at all: slot_tp_getattr_hook wraps the WHOLE of
;; __getattribute__, so it cannot tell whether the error came from the search
;; or from a descriptor the search ran.  Ours runs the descriptor outside
;; instance_getattr -- op_load_attr, op_load_attr_property and obj_getattr_opt
;; each do it themselves -- so the two halves are joined here instead, and
;; each of those three calls this on the way to propagating.
;;
;; Only an AttributeError.  Anything else is a genuine failure in the middle of
;; a lookup and keeps unwinding, which is what all three did before.  And the
;; error is CLEARED rather than chained, because __getattr__ is not handling
;; it -- it is the rest of the lookup -- which is what CPython does too.
;; ============================================================================
AGH_OBJ   equ 8
AGH_NAME  equ 16
AGH_FRAME equ 24                ; 24 + 1 push keeps rsp 16-aligned

global attr_getattr_hook
DEF_FUNC attr_getattr_hook, AGH_FRAME
    push rbx
    mov [rbp - AGH_OBJ], rdi
    mov [rbp - AGH_NAME], rsi

    ; Only a real object has a type to ask.
    V_TEST_PTR rdi, rax
    ja .agh_no
    test rdi, rdi
    jz .agh_no

    mov rbx, [gs:ThreadState.current_exception]
    test rbx, rbx
    jz .agh_no
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .agh_no

    mov rdi, [rbp - AGH_OBJ]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel ig_getattr_name]
    call dunder_exists
    test eax, eax
    jz .agh_no

    ; rbx still holds the exception, and the global still holds its reference.
    mov qword [gs:ThreadState.current_exception], 0
    mov qword [gs:ThreadState.attr_error_pending], 0
    mov rdi, rbx
    call obj_decref

    mov rdi, [rbp - AGH_OBJ]
    mov rsi, [rbp - AGH_NAME]
    lea rdx, [rel ig_getattr_name]
    call dunder_call_2          ; err: 0, absent or raised, falls through `jnz .agh_out`
    test rax, rax
    jnz .agh_out

    ; The hook raised in its turn.  An AttributeError from it is still the
    ; protocol saying "absent", and getattr(o, n, default) has to see that --
    ; the same handover .getattr_raised above makes.
    mov rbx, [gs:ThreadState.current_exception]
    test rbx, rbx
    jz .agh_zero
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .agh_zero
    mov qword [gs:ThreadState.attr_error_pending], 1
.agh_zero:
    xor eax, eax
.agh_out:
    pop rbx
    leave
    ret

.agh_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC attr_getattr_hook

;; ============================================================================
;; instance_setattr(rdi = instance, rsi = name, rdx = value Value)
;;   -> rax = 0, or -1 with the exception pending
;;
;; tp_setattr for a heaptype instance.  Walks the MRO for a data descriptor
;; first, then falls back to the instance dict, creating it if this family
;; has one and it has not been made yet.  A value of 0 means DELETE_ATTR.
;; Fails: -1
;; ============================================================================
DEF_FUNC instance_setattr
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                ; instance
    mov r12, rsi                ; name
    mov r13, rdx                ; value Value

    ; Does the MRO define this name as a data descriptor?
    mov rax, [rbx + PyObject.ob_type]
    ; A slot, a property and a getset are all data descriptors, so the flag
    ; that says none of them is in this MRO says the lookup will find nothing.
    ; It is an over-approximation, so a clear flag is a real negative.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_MRO_HAS_DATA_DESCR
    jz .sa_no_slot

    ; Asked through the type cache, not by walking.  This is the SECOND time
    ; the same MRO is searched for the same name on an ordinary store --
    ; op_store_attr asks first -- and as a raw dict_get per level it cost more
    ; than everything else the store does put together, every level of it
    ; finding nothing.  Same registers as the walk it replaces, and the
    ; reference is borrowed the same way.
    mov rdi, rax
    mov rsi, r12                ; name
    call type_lookup_cached     ; rax = owned Value (or 0)
    V_TEST_PTR rax, rdx
    ja .sa_no_slot
    mov r9, rax

.sa_found_type:
    ; Check if it's a member descriptor (r9 = owned heap pointer)
    mov r14, r9                 ; keep owned descriptor in callee-saved r14
    extern member_descr_type
    lea rcx, [rel member_descr_type]
    cmp [r14 + PyObject.ob_type], rcx
    je .sa_member

    lea rcx, [rel property_type]
    cmp [r14 + PyObject.ob_type], rcx
    jne .sa_check_getset
    mov rdi, r14
    mov rsi, rbx
    mov rdx, r13                ; the value Value; 0 means delete
    extern property_descr_set
    call property_descr_set     ; err: its status is this slot's own
    push rax
    sub rsp, 8
    mov rdi, r14
    call obj_decref
    add rsp, 8
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sa_check_getset:
    extern getset_descr_type
    lea rcx, [rel getset_descr_type]
    cmp [r14 + PyObject.ob_type], rcx
    jne .sa_check_heap_descr
    test qword [r14 + PyGetSetDescrObject.gs_flags], GS_LAYOUT
    jnz .sa_drop_no_slot
    mov rdi, r14
    mov rsi, rbx
    mov rdx, r13
    extern getset_descr_set
    call getset_descr_set       ; err: its status is this slot's own
    push rax
    sub rsp, 8
    mov rdi, r14
    call obj_decref
    add rsp, 8
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sa_check_heap_descr:
    mov rcx, [r14 + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .sa_drop_no_slot
    mov rdi, rcx
    extern dunder_set
    lea rsi, [rel dunder_set]
    test r13, r13
    jnz .sa_heap_lookup
    lea rsi, [rel ia_dunder_delete]
.sa_heap_lookup:
    call dunder_lookup          ; rax = the function (owned), or 0
    test rax, rax
    jz .sa_drop_no_slot
SA_ARG_DESC equ 0
SA_ARG_INST equ 8
SA_ARG_VAL  equ 16
SA_ARG_FN   equ 24
SA_ARG_SZ   equ 32
    sub rsp, SA_ARG_SZ
    mov [rsp + SA_ARG_DESC], r14
    mov [rsp + SA_ARG_INST], rbx
    mov [rsp + SA_ARG_VAL], r13
    mov [rsp + SA_ARG_FN], rax
    mov rdi, rax
    mov rsi, rsp
    mov edx, 3
    test r13, r13
    jnz .sa_heap_call
    mov edx, 2                  ; __delete__(descriptor, instance)
.sa_heap_call:
    extern obj_call_n
    call obj_call_n             ; err: checked via ERR_NULL .sa_fail after releasing r14 + fn
    mov r8, [rsp + SA_ARG_FN]   ; owned fn
    add rsp, SA_ARG_SZ
    push rax
    push r8
    mov rdi, r8
    DECREF_V rdi, rcx
    mov rdi, r14
    call obj_decref
    pop r8
    pop rax
    ERR_NULL .sa_fail
    DECREF_V rax, rcx
    jmp .sa_ok

.sa_member:
    mov rdi, r14
    mov rsi, rbx
    mov rdx, r13
    extern member_descr_set
    call member_descr_set       ; err: forward the result
    push rax
    sub rsp, 8
    mov rdi, r14
    call obj_decref
    add rsp, 8
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sa_drop_no_slot:
    mov rdi, r14
    call obj_decref
.sa_no_slot:
    ; __dict__ and __weakref__ are the two names that reach here and must NOT
    ; become instance-dict keys.  Their getsets carry GS_LAYOUT, which stays
    ; deliberately out of TYPE_FLAG_MRO_HAS_DATA_DESCR (see object.inc), so
    ; the descriptor walk above is skipped for every class -- and
    ; `o.__dict__ = d` added a key spelled '__dict__' and left the real dict
    ; exactly as it was, while `o.__weakref__ = x` quietly succeeded.  A
    ; two-byte compare gates the rest, so an ordinary `self.x = v` pays one
    ; instruction.
    cmp word [r12 + PyStrObject.data], '__'
    jne .sa_plain_name
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__class__"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    jz .sa_set_class
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__dict__"
    call ap_strcmp
    test eax, eax
    jz .sa_layout_dict
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__weakref__"
    call ap_strcmp
    test eax, eax
    jz .sa_layout_weakref
.sa_plain_name:
    ; No slot found. Fall back to the instance dict.
    ; In free-threaded mode, pin inst_dict under OBJ_LOCK rbx so concurrent
    ; `obj.__dict__ = new_dict` cannot free it during dict_set / dict_del_opt.
    xor r14d, r14d                      ; r14 = pinned dict to decref (0 in ST)
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .sa_plain_mt
    LOAD_INST_DICT rdi, rbx, .sa_no_dict_slot
    test rdi, rdi
    jnz .sa_have_dict
    jmp .sa_no_dict_yet
.sa_plain_mt:
    OBJ_LOCK rbx
    LOAD_INST_DICT rdi, rbx, .sa_plain_mt_no_slot
    test rdi, rdi
    jz .sa_plain_mt_null
    INCREF_OBJ rdi, rcx
    mov r14, rdi
    OBJ_UNLOCK rbx
    jmp .sa_have_dict
.sa_plain_mt_no_slot:
    OBJ_UNLOCK rbx
    jmp .sa_no_dict_slot
.sa_plain_mt_null:
    OBJ_UNLOCK rbx
.sa_no_dict_yet:

    ; inst_dict is NULL — check if __slots__ class (can't set arbitrary attrs)
    mov rax, [rbx + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_flags]
    test rax, TYPE_FLAG_HAS_SLOTS
    jnz .sa_no_dict_error

    ; Regular class without __slots__ — create private dict on the fly (locked publish)
    push r12
    push r13
    push r14
    call dict_new
    mov r14, rax
    or dword [r14 + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    OBJ_LOCK rbx
    LOAD_INST_DICT rdi, rbx, .sa_unlock_no_dict
    test rdi, rdi
    jnz .sa_dict_race_lost
    STORE_INST_DICT rbx, r14, rcx, .sa_unlock_no_dict
    cmp byte [rel rt_threaded], 0
    je .sa_dict_pub_st
    INCREF_OBJ r14, rcx
    OBJ_UNLOCK rbx
    mov rdi, r14
    mov [rsp], r14                      ; pop r14 below keeps pinned ref
    jmp .sa_dict_ready
.sa_dict_pub_st:
    OBJ_UNLOCK rbx
    mov rdi, r14
    jmp .sa_dict_ready
.sa_dict_race_lost:
    cmp byte [rel rt_threaded], 0
    je .sa_dict_race_st
    INCREF_OBJ rdi, rcx
    mov [rsp], rdi                      ; pop r14 below keeps pinned ref
.sa_dict_race_st:
    OBJ_UNLOCK rbx
    push rdi
    push rdi
    mov rdi, r14
    call obj_decref
    pop rdi
    pop rax
.sa_dict_ready:
    pop r14
    pop r13
    pop r12
    jmp .sa_dict_set
.sa_unlock_no_dict:
    OBJ_UNLOCK rbx
    mov rdi, r14
    call obj_decref
    pop r14
    pop r13
    pop r12
    jmp .sa_no_dict_slot

.sa_have_dict:
.sa_dict_set:
    ; A NULL value means DELETE, not "store a NULL".  dict_set was called
    ; either way, so `del obj.attr` left the key in the instance dict bound
    ; to a NULL Value: vars(obj) could not be repr'd, len(vars(obj)) still
    ; counted it, and deleting twice succeeded.
    test r13, r13
    jz .sa_dict_del
    mov rsi, r12                ; name
    mov rdx, r13                ; value
    call dict_set               ; err: checked via ERR_M1 after releasing pinned dict
    test r14, r14
    jz .sa_dict_set_chk
    push rax
    push rax
    mov rdi, r14
    call obj_decref
    pop rax
    pop rcx
.sa_dict_set_chk:
    ERR_M1 .sa_fail
.sa_ok:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sa_dict_del:
    mov rsi, r12                ; name
    extern dict_del_opt
    call dict_del_opt           ; -1 when it was never there -- err: the key is an attribute name, a str
    test r14, r14
    jz .sa_dict_del_chk
    push rax
    push rax
    mov rdi, r14
    call obj_decref
    pop rax
    pop rcx
.sa_dict_del_chk:
    test eax, eax
    jnz .sa_del_missing
    jmp .sa_ok

.sa_del_missing:
    mov rdi, rbx
    mov rsi, r12
    extern set_no_attribute_store
    call set_no_attribute_store ; a delete: CPython fills in neither attribute
    jmp .sa_fail

.sa_layout_dict:
    ; ModuleType (and its subclasses) have a read-only __dict__ member.
    mov rdi, [rbx + PyObject.ob_type]
    extern module_type
    lea rsi, [rel module_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jnz .sa_layout_dict_readonly
    ; Replace the instance dict outright.  CPython's subtype_setdict: only a
    ; dict (or a subclass of one) is accepted, and a DELETE clears the slot --
    ; after which the next read builds a fresh empty one, which is why
    ; `del o.__dict__` leaves `o.__dict__` as {}.
    test r13, r13
    jz .sa_layout_dict_clear
    V_TEST_PTR r13, rax
    ja .sa_layout_dict_bad
    mov rax, [r13 + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .sa_layout_dict_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .sa_layout_dict_bad
.sa_layout_dict_ok:
    mov rdi, r13
    call obj_incref
.sa_layout_dict_clear:
    ; Swap instance dict atomically under OBJ_LOCK; release old dict unlocked.
    OBJ_LOCK rbx
    LOAD_INST_DICT r14, rbx, .sa_layout_unlock_no_slot
    STORE_INST_DICT rbx, r13, rcx, .sa_layout_unlock_no_slot
    OBJ_UNLOCK rbx
    test r14, r14
    jz .sa_layout_done
    mov rdi, r14
    call obj_decref
.sa_layout_done:
    jmp .sa_ok
.sa_layout_unlock_no_slot:
    OBJ_UNLOCK rbx
    test r13, r13
    jz .sa_no_dict_slot
    mov rdi, r13
    call obj_decref
    jmp .sa_no_dict_slot

.sa_layout_dict_readonly:
    SET_EXC exc_AttributeError_type, "readonly attribute"
    jmp .sa_fail
.sa_layout_dict_bad:
    ; "not a 'int'" -- the quotes are CPython's, and so is naming the type of
    ; the value rather than the attribute.
    mov rdi, r13
    extern value_type
    call value_type             ; 0 for an immediate; the marker drops out
    CSTRING rdi, `__dict__ must be set to a dictionary, not a '\x01'`
    mov rsi, rax
    extern type_name_message
    call type_name_message
    mov rsi, rax
    extern exc_TypeError_type
    lea rdi, [rel exc_TypeError_type]
    call set_exception
    jmp .sa_fail

.sa_set_class:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call instance_set_class
    ERR_M1 .sa_fail
    jmp .sa_ok

.sa_layout_weakref:
    ; CPython's __weakref__ getset has no setter at all, so both a store and a
    ; delete are refused, and the message names the class.  A class whose
    ; instances cannot be weak-referenced at all has no such getset to refuse
    ; with, and says "has no attribute" instead.
    mov rdi, [rbx + PyObject.ob_type]
    extern weakref_referenceable
    call weakref_referenceable
    test eax, eax
    jz .sa_no_dict_slot
    mov rsi, [rbx + PyObject.ob_type]
    CSTRING rdi, `attribute '__weakref__' of '\x01' objects is not writable`
    call type_name_message
    mov rsi, rax
    lea rdi, [rel exc_AttributeError_type]
    call set_exception
    jmp .sa_fail

.sa_no_dict_error:
.sa_no_dict_slot:
    ; This type's instances have no dict slot -- a str subclass, or a class
    ; with __slots__.  If the attribute exists on the type MRO (e.g. a class
    ; attribute or method), CPython reports "'<cls>' object attribute '<name>'
    ; is read-only"; otherwise "'<cls>' object has no attribute '<name>'".
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, r12
    call type_lookup_cached
    test rax, rax
    jz .sa_no_dict_missing
    DECREF_V rax, rcx
    ; Compose "'<cls>' object attribute '<name>' is read-only" in a stack buffer.
    sub rsp, 256
    mov rdi, rsp
    mov byte [rdi], "'"
    inc rdi
    mov rax, [rbx + PyObject.ob_type]
    mov rsi, [rax + PyTypeObject.tp_name]
    test rsi, rsi
    jnz .sa_ro_have_cls
    CSTRING rsi, "object"
.sa_ro_have_cls:
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' object attribute '"
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [r12 + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' is read-only"
    call rbt_append_cstr
    lea rdi, [rel exc_AttributeError_type]
    mov rsi, rsp
    call set_exception
    add rsp, 256
    jmp .sa_fail
.sa_no_dict_missing:
    mov rdi, rbx
    mov rsi, r12
    call set_no_attribute_store ; only a store or a delete lands here
.sa_fail:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC instance_setattr

;; ============================================================================
;; isc_count_slots(rdi = PyTypeObject*, rsi = other PyTypeObject* or 0) -> rax
;; Counts member_descriptor entries in rdi->tp_dict.  When rsi != 0, verifies
;; every such slot name also maps to a member_descriptor in rsi->tp_dict,
;; returning -1 on mismatch.
;; ============================================================================
ICS_DICT  equ 8
ICS_OTHER equ 16
ICS_IDX   equ 24
ICS_CNT   equ 32
ICS_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL isc_count_slots, ICS_FRAME
    push rbx
    push r12
    mov rax, [rdi + PyTypeObject.tp_dict]
    mov [rbp - ICS_DICT], rax
    mov [rbp - ICS_OTHER], rsi
    mov qword [rbp - ICS_IDX], 0
    mov qword [rbp - ICS_CNT], 0
    test rax, rax
    jz .ics_done
.ics_loop:
    mov rbx, [rbp - ICS_DICT]
    mov rcx, [rbp - ICS_IDX]
    cmp rcx, [rbx + PyDictObject.dk_nentries]
    jge .ics_done
    inc qword [rbp - ICS_IDX]
    mov rax, [rbx + PyDictObject.entries]
    imul rdx, rcx, DICT_ENTRY_SIZE
    mov r12, [rax + rdx + DictEntry.key]
    test r12, r12
    jz .ics_loop
    mov rax, [rax + rdx + DictEntry.value]
    V_TEST_PTR rax, rcx
    ja .ics_loop
    test rax, rax
    jz .ics_loop
    lea rcx, [rel member_descr_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .ics_loop
    inc qword [rbp - ICS_CNT]
    mov rdx, [rbp - ICS_OTHER]
    test rdx, rdx
    jz .ics_loop
    mov rdi, [rdx + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .ics_mismatch
    mov rsi, r12
    extern dict_get_mro
    call dict_get_mro
    V_TEST_PTR rax, rcx
    ja .ics_mismatch
    test rax, rax
    jz .ics_mismatch
    lea rcx, [rel member_descr_type]
    cmp [rax + PyObject.ob_type], rcx
    sete bl
    push rax
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rax
    test bl, bl
    jz .ics_mismatch
    jmp .ics_loop
.ics_done:
    mov rax, [rbp - ICS_CNT]
    pop r12
    pop rbx
    leave
    ret
.ics_mismatch:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC isc_count_slots

;; ============================================================================
;; instance_set_class(rdi = obj, rsi = name str, rdx = new_cls or 0) -> 0 / -1
;; Fails: -1
;; Shared __class__ assignment for heaptypes and ModuleType / ModuleType
;; subclasses.  Enforces CPython's compatible_for_assignment checks: mutable or
;; ModuleType, matching basicsize/dictoffset/tailslots/weakref support, and
;; identical solid-base slot layout.
;; ============================================================================
ISC_OBJ   equ 8
ISC_NAME  equ 16
ISC_NEW   equ 24
ISC_OLD   equ 32
ISC_SOLD  equ 40
ISC_SNEW  equ 48
ISC_FRAME equ 64                ; + 2 pushes = 80, 16-aligned
global instance_set_class
DEF_FUNC instance_set_class, ISC_FRAME
    push rbx
    push r12
    mov [rbp - ISC_OBJ], rdi
    mov [rbp - ISC_NAME], rsi
    mov [rbp - ISC_NEW], rdx

    test rdx, rdx
    jz .isc_del_err
    V_TEST_PTR rdx, rax
    ja .isc_type_err
    mov rax, [rdx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .isc_type_err

    mov rbx, [rdi + PyObject.ob_type]   ; old type
    mov r12, rdx                        ; new type
    mov [rbp - ISC_OLD], rbx

    ; Both old and new must be heaptypes or ModuleType.
    lea rcx, [rel module_type]
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .isc_old_ok
    cmp rbx, rcx
    jne .isc_layout_err
.isc_old_ok:
    test qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .isc_new_ok
    cmp r12, rcx
    jne .isc_layout_err
.isc_new_ok:
    ; Check basicsize, dictoffset, tailslots.
    mov rax, [rbx + PyTypeObject.tp_basicsize]
    cmp rax, [r12 + PyTypeObject.tp_basicsize]
    jne .isc_diff_err
    mov rax, [rbx + PyTypeObject.tp_dictoffset]
    cmp rax, [r12 + PyTypeObject.tp_dictoffset]
    jne .isc_diff_err
    mov rax, [rbx + PyTypeObject.tp_tailslots]
    cmp rax, [r12 + PyTypeObject.tp_tailslots]
    jne .isc_diff_err

    ; Check weakref-referenceability parity.
    mov rdi, rbx
    call weakref_referenceable
    push rax
    sub rsp, 8
    mov rdi, r12
    call weakref_referenceable
    add rsp, 8
    pop rcx
    cmp eax, ecx
    jne .isc_diff_err

    ; Check solid_base compatibility (same solid_base, or both heaptypes with
    ; identical tp_base and identical member-descriptor slot name sets).
    mov rdi, rbx
    extern tya_solid_base
    call tya_solid_base
    mov [rbp - ISC_SOLD], rax
    mov rdi, r12
    call tya_solid_base
    mov [rbp - ISC_SNEW], rax
    cmp rax, [rbp - ISC_SOLD]
    je .isc_compat_ok

    mov rdi, [rbp - ISC_SOLD]
    mov rsi, rax
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .isc_diff_err
    test qword [rsi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .isc_diff_err
    mov rcx, [rdi + PyTypeObject.tp_base]
    cmp rcx, [rsi + PyTypeObject.tp_base]
    jne .isc_diff_err
    call isc_count_slots        ; count & verify all of s_old's slots are in s_new
    test rax, rax
    js .isc_diff_err
    push rax
    sub rsp, 8
    mov rdi, [rbp - ISC_SNEW]
    xor esi, esi
    call isc_count_slots        ; count s_new's slots
    add rsp, 8
    pop rcx
    cmp rax, rcx
    jne .isc_diff_err

.isc_compat_ok:
    ; Audit object.__setattr__(self, '__class__', new_cls)
    extern audit_emit_cstr3
    CSTRING rdi, "object.__setattr__"
    mov rsi, [rbp - ISC_OBJ]
    mov rdx, [rbp - ISC_NAME]
    mov rcx, r12
    call audit_emit_cstr3
    ERR_M1 .isc_fail

    ; Atomically swap ob_type with weakref-flag propagation and RCU quiesce.
    mov rbx, [rbp - ISC_OBJ]
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_WEAKREF
    jz .isc_no_wr_pre
    lock or qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_WEAKREF
.isc_no_wr_pre:
    mov rdi, r12
    call obj_incref
    OBJ_LOCK rbx
    mov rdi, r12
    xchg [rbx + PyObject.ob_type], rdi
    OBJ_UNLOCK rbx
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_WEAKREF
    jz .isc_no_wr_post
    lock or qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_WEAKREF
.isc_no_wr_post:
    cmp byte [rel rt_threaded], 0
    je .isc_decref_old
    push rdi
    push rdi
    extern ic_read_quiesce
    call ic_read_quiesce
    pop rdi
    pop rax
.isc_decref_old:
    call obj_decref
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.isc_del_err:
    SET_EXC exc_TypeError_type, "can't delete __class__ attribute"
    jmp .isc_fail
.isc_type_err:
    SET_EXC exc_TypeError_type, "__class__ must be set to a class"
    jmp .isc_fail
.isc_layout_err:
    SET_EXC exc_TypeError_type, "__class__ assignment only supported for mutable types or ModuleType subclasses"
    jmp .isc_fail
.isc_diff_err:
    SET_EXC exc_TypeError_type, "__class__ assignment: object layout differs"
.isc_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC instance_set_class

;; ============================================================================
;; object_collect_slotnames(rdi = instance) -> rax = dict / 0 / -1, edx = handled
;;
;; Checks cls->tp_dict["__slotnames__"] (matching CPython's _PyType_GetSlotNames
;; fast path).  Returns:
;;   edx = 0, rax = 0   -> no __slotnames__ on cls (caller should fall back)
;;   edx = 1, rax = 0   -> __slotnames__ is None or yielded no attributes
;;   edx = 1, rax = ptr -> owned dict of {name: getattr(self, name)}
;;   rax = -1           -> error pending (TypeError, RuntimeError, or from getattr)
;; Fails: -1
;; ============================================================================
OCSN_SELF  equ 8
OCSN_LIST  equ 16
OCSN_DICT  equ 24
OCSN_SIZE  equ 32
OCSN_IDX   equ 40
OCSN_NAME  equ 48
OCSN_FRAME equ 64               ; + 2 pushes = 80, 16-aligned
global object_collect_slotnames
DEF_FUNC object_collect_slotnames, OCSN_FRAME
    push rbx
    push r12
    mov [rbp - OCSN_SELF], rdi
    mov qword [rbp - OCSN_DICT], 0
    mov rax, [rdi + PyObject.ob_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .ocsn_not_handled

    CSTRING rdi, "__slotnames__"
    extern str_intern_cstr
    call str_intern_cstr
    test rax, rax
    jz .ocsn_err
    mov rbx, rax
    mov rax, [rbp - OCSN_SELF]
    mov rax, [rax + PyObject.ob_type]
    mov rdi, [rax + PyTypeObject.tp_dict]
    mov rsi, rbx
    call dict_get_mro           ; owned Value, or 0
    push rax
    sub rsp, 8
    mov rdi, rbx
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .ocsn_not_handled

    ; None -> explicitly no slots
    extern none_singleton
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .ocsn_none

    ; Must be a list (or list subclass)
    mov [rbp - OCSN_LIST], rax
    V_TEST_PTR rax, rcx
    ja .ocsn_bad_type
    mov rcx, [rax + PyObject.ob_type]
    extern list_type
    lea rdx, [rel list_type]
    cmp rcx, rdx
    je .ocsn_is_list
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS
    jz .ocsn_bad_type

.ocsn_is_list:
    mov rax, [rbp - OCSN_LIST]
    mov rcx, [rax + PyListObject.ob_size]
    mov [rbp - OCSN_SIZE], rcx
    mov qword [rbp - OCSN_IDX], 0
    test rcx, rcx
    jz .ocsn_done

.ocsn_loop:
    mov rcx, [rbp - OCSN_IDX]
    cmp rcx, [rbp - OCSN_SIZE]
    jge .ocsn_done
    inc qword [rbp - OCSN_IDX]

    ; Pin item before getattr (getattr may mutate __slotnames__[:]).
    mov rax, [rbp - OCSN_LIST]
    mov rdx, [rax + PyListObject.ob_item]
    mov r12, [rdx + rcx*8]
    INCREF_V r12, r8
    mov [rbp - OCSN_NAME], r12

    mov rdi, [rbp - OCSN_SELF]
    mov rsi, r12
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below; attr_error_pending swallowed
    test rax, rax
    jz .ocsn_attr_miss

    mov rbx, rax                ; owned value
    mov rdi, [rbp - OCSN_DICT]
    test rdi, rdi
    jnz .ocsn_have_dict
    call dict_new
    test rax, rax
    jz .ocsn_err_val
    mov [rbp - OCSN_DICT], rax
    mov rdi, rax
.ocsn_have_dict:
    mov rsi, [rbp - OCSN_NAME]
    mov rdx, rbx
    call dict_set               ; err: -1 checked after releasing val
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    js .ocsn_err_name
    jmp .ocsn_next

.ocsn_attr_miss:
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .ocsn_next
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .ocsn_err_name
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    mov qword [gs:ThreadState.attr_error_pending], 0
    call obj_decref

.ocsn_next:
    mov rdi, [rbp - OCSN_NAME]
    DECREF_V rdi, rcx
    mov rax, [rbp - OCSN_LIST]
    mov rcx, [rax + PyListObject.ob_size]
    cmp rcx, [rbp - OCSN_SIZE]
    jne .ocsn_changed
    jmp .ocsn_loop

.ocsn_done:
    mov rdi, [rbp - OCSN_LIST]
    call obj_decref
    mov rax, [rbp - OCSN_DICT]
    mov edx, 1
    pop r12
    pop rbx
    leave
    ret

.ocsn_none:
    mov rdi, rax
    call obj_decref
    xor eax, eax
    mov edx, 1
    pop r12
    pop rbx
    leave
    ret

.ocsn_not_handled:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret

.ocsn_changed:
    extern exc_RuntimeError_type
    SET_EXC exc_RuntimeError_type, "__slotnames__ changed size during iteration"
    jmp .ocsn_err_list
.ocsn_bad_type:
    SET_EXC exc_TypeError_type, "__slotnames__ should be a list or None"
    jmp .ocsn_err_list
.ocsn_err_val:
    mov rdi, rbx
    DECREF_V rdi, rcx
.ocsn_err_name:
    mov rdi, [rbp - OCSN_NAME]
    DECREF_V rdi, rcx
.ocsn_err_list:
    mov rdi, [rbp - OCSN_LIST]
    DECREF_V rdi, rcx
    mov rdi, [rbp - OCSN_DICT]
    test rdi, rdi
    jz .ocsn_err
    call obj_decref
.ocsn_err:
    mov rax, -1
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
END_FUNC object_collect_slotnames

section .rodata
ig_getattr_name: db "__getattr__", 0
ig_getattribute_name: db "__getattribute__", 0
trg_del_name:         db "__del__", 0

section .bss
type_version_counter: resd 1

section .rodata
ia_dunder_delete: db "__delete__", 0
