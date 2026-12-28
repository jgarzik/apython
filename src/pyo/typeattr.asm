; typeattr.asm - reading and writing a class's attributes: `type_getattr`
; itself, the descriptors `type.__dict__` answers those attributes through,
; `type.mro()`, and `type_setattr`.
;
; Class construction, reprs, dealloc, and GC live in class.asm; attribute
; lookup/mutation and the `type.__dict__` getset descriptors live here.
;
; `type.__dict__` exposes descriptors for `__mro__` and friends because
; stdlib code (e.g. inspect.py's `type.__dict__['__mro__'].__get__`)
; reaches for the descriptor directly to read an MRO without triggering
; `__getattr__`.
;
; Each descriptor is a getset whose getter is a two-instruction thunk: load
; the interned name for its slot, and hand it to type_getattr, which already
; knows how to answer it.  That keeps one implementation of what `__mro__`
; means rather than two that can drift, and it is why a static type with no
; tp_mro answers here too -- the synthesis lives there.

%include "macros.inc"
%include "object.inc"
%include "builtindoc.inc"
%include "value.inc"

extern str_intern_steal
extern dict_get_mro
extern dict_set
extern dict_set_str
extern type_type
extern object_type
extern str_from_cstr
extern user_type_metatype
extern func_type
extern method_new
extern str_data_cmp
extern str_type
extern dict_new
extern dict_del_opt
extern obj_incref
extern value_type
extern type_refresh_attr_flags
extern getset_descr_new
extern str_from_cstr_heap
extern obj_decref
extern list_new
extern list_append
extern exc_TypeError_type
extern exc_AttributeError_type
extern set_exception

;; The attributes exposed, in slot order.  Every one of them is a name
;; type_getattr answers from the type itself rather than from its dict.
TYA_COUNT equ 17

section .bss
alignb 64
global type_lock
type_lock: resd 1
alignb 8
;; The interned name for each slot, built once by type_dict_add_attrs.  A
;; thunk has no argument but self, so this is how it knows which it is.
tya_names: resq TYA_COUNT

;; Where type_setattr builds its refusal for a static type.  A raise follows
;; immediately, so nothing outlives the call.
TS_IMM_BUFSZ equ 256

section .rodata
tya_mro:           db "__mro__", 0
tya_bases:         db "__bases__", 0
tya_base:          db "__base__", 0
tya_name:          db "__name__", 0
tya_qualname:      db "__qualname__", 0
tya_module:        db "__module__", 0
tya_dict:          db "__dict__", 0
tya_basicsize:     db "__basicsize__", 0
tya_dictoffset:    db "__dictoffset__", 0
tya_weakrefoffset: db "__weakrefoffset__", 0
tya_flags:          db "__flags__", 0
tya_annotations:    db "__annotations__", 0
tya_abstractmethods: db "__abstractmethods__", 0
tya_text_signature: db "__text_signature__", 0
tya_doc:            db "__doc__", 0
tya_type_params:    db "__type_params__", 0
tya_itemsize:       db "__itemsize__", 0

;; Parallel to tya_names: the C string for each slot, so the registration is
;; one loop rather than ten copies of it.
align 8
tya_cstrs:
    dq tya_mro, tya_bases, tya_base, tya_name, tya_qualname
    dq tya_module, tya_dict, tya_basicsize, tya_dictoffset, tya_weakrefoffset
    dq tya_flags, tya_annotations, tya_abstractmethods, tya_text_signature
    dq tya_doc, tya_type_params, tya_itemsize

section .text

;; ============================================================================
;; tya_fetch(rdi = self Value, rsi = name str) -> rax = Value, or 0 with the
;;   exception pending
;; Fails: 0
;;
;; The body every thunk tail-jumps into.  `self` reaches a getset getter
;; unchecked as far as its own type goes -- getset_check_receiver only proves
;; it is an instance of the owner -- and the owner here is `type`, whose
;; instances are classes.  A class IS a type object, so the test is that its
;; own type is a metatype.
;; ============================================================================
TYF_SELF  equ 8
TYF_NAME  equ 16
TYF_FRAME equ 16            ; + 0 pushes = 16
DEF_FUNC_LOCAL tya_fetch, TYF_FRAME
    V_TEST_PTR rdi, rax
    ja .tyf_not_a_type
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .tyf_not_a_type
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .tyf_not_a_type
    mov [rbp - TYF_SELF], rdi
    mov [rbp - TYF_NAME], rsi
    mov rdx, -1                 ; direct slot read: bypass metaclass __getattribute__ and data descriptors
    call type_getattr_meta      ; err: 0 means missing (no exc) or raised
    test rax, rax
    jnz .tyf_done
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tyf_done
    mov rdi, [rbp - TYF_SELF]
    mov rsi, [rbp - TYF_NAME]
    xor edx, edx
    extern set_no_attribute
    call set_no_attribute
    xor eax, eax
.tyf_done:
    leave
    ret
.tyf_not_a_type:
    SET_EXC exc_TypeError_type, "descriptor requires a type object"
    leave
    ret
END_FUNC tya_fetch

;; CPython's Py_TPFLAGS_*, for the bits this tree can answer honestly.
CPY_TPFLAGS_STATIC_BUILTIN         equ 0x00000002
CPY_TPFLAGS_SEQUENCE               equ 0x00000020
CPY_TPFLAGS_MAPPING                equ 0x00000040
CPY_TPFLAGS_DISALLOW_INSTANTIATION equ 0x00000080
CPY_TPFLAGS_IMMUTABLETYPE          equ 0x00000100
CPY_TPFLAGS_HEAPTYPE               equ 0x00000200
CPY_TPFLAGS_BASETYPE               equ 0x00000400
CPY_TPFLAGS_READY                  equ 0x00001000
CPY_TPFLAGS_HAVE_GC                equ 0x00004000
CPY_TPFLAGS_METHOD_DESCRIPTOR      equ 0x00020000
CPY_TPFLAGS_VALID_VERSION_TAG      equ 0x00080000
CPY_TPFLAGS_IS_ABSTRACT            equ 0x00100000
CPY_TPFLAGS_MATCH_SELF             equ 0x00400000
CPY_TPFLAGS_LONG_SUBCLASS          equ 0x01000000
CPY_TPFLAGS_LIST_SUBCLASS          equ 0x02000000
CPY_TPFLAGS_TUPLE_SUBCLASS         equ 0x04000000
CPY_TPFLAGS_BYTES_SUBCLASS         equ 0x08000000
CPY_TPFLAGS_UNICODE_SUBCLASS       equ 0x10000000
CPY_TPFLAGS_DICT_SUBCLASS          equ 0x20000000
CPY_TPFLAGS_BASE_EXC_SUBCLASS      equ 0x40000000
CPY_TPFLAGS_TYPE_SUBCLASS          equ 0x80000000

;; Types whose instances the collector visits in CPython and not here.
section .data
align 8
tcf_gc_types:
    dq getset_descr_type, member_descr_type, mappingproxy_type
    dq sre_match_type, sre_pattern_type, array_type, thread_lock_type, 0
section .text
extern getset_descr_type, member_descr_type, mappingproxy_type
extern sre_match_type, sre_pattern_type, array_type, thread_lock_type

;; TGF_BIT ours, theirs -- copy one flag across, ecx holding this type's.
%macro TGF_BIT 2
    test ecx, %1
    jz %%off
    or eax, %2
%%off:
%endmacro

;; TYA_GET name, slot -- one getter, which is the whole body of a descriptor.
%macro TYA_GET 2
DEF_FUNC_BARE %1
    mov rsi, [rel tya_names + 8 * %2]
    jmp tya_fetch
END_FUNC %1
%endmacro

TYA_GET tya_get_mro,           0
TYA_GET tya_get_bases,         1
TYA_GET tya_get_base,          2
TYA_GET tya_get_name,          3
TYA_GET tya_get_qualname,      4
TYA_GET tya_get_module,        5
TYA_GET tya_get_dict,          6
TYA_GET tya_get_basicsize,     7
TYA_GET tya_get_dictoffset,    8
TYA_GET tya_get_weakrefoffset, 9
TYA_GET tya_get_annotations,   11
TYA_GET tya_get_abstractmethods, 12
TYA_GET tya_get_text_signature, 13
TYA_GET tya_get_doc,           14
TYA_GET tya_get_type_params,   15
TYA_GET tya_get_itemsize,      16

;; ============================================================================
;; tya_store(rdi = self, rsi = name str, rdx = val Value or 0) -> rax = 0 or -1
;; Fails: -1
;; Setter counterpart to tya_fetch: validates self is a type and delegates to
;; type_setattr.
;; ============================================================================
DEF_FUNC_BARE_LOCAL tya_store
    V_TEST_PTR rdi, rax
    ja .tys_not_a_type
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .tys_not_a_type
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .tys_not_a_type
    jmp type_setattr
.tys_not_a_type:
    sub rsp, 8
    SET_EXC exc_TypeError_type, "descriptor requires a type object"
    add rsp, 8
    mov rax, -1
    ret
END_FUNC tya_store

;; TYA_SET name, slot -- setter thunk forwarding (self, val) -> type_setattr.
%macro TYA_SET 2
DEF_FUNC_BARE %1
    mov rdx, rsi
    mov rsi, [rel tya_names + 8 * %2]
    jmp tya_store
END_FUNC %1
%endmacro

TYA_SET tya_set_name,          3
TYA_SET tya_set_qualname,      4
TYA_SET tya_set_module,        5
TYA_SET tya_set_annotations,   11
TYA_SET tya_set_abstractmethods, 12
TYA_SET tya_set_doc,           14
TYA_SET tya_set_type_params,   15

;; ============================================================================
;; tya_get_flags(rdi = the class) -> rax = its Py_TPFLAGS_* word, as an int
;;
;; tp_flags cannot be reported raw: internal bit positions differ from
;; CPython's.  This translates the bits that mean the same thing in both.
;;
;; Internal CPython memory-layout bits (MANAGED_DICT, MANAGED_WEAKREF,
;; HAVE_VECTORCALL, ITEMS_AT_END) are omitted because apython does not use
;; CPython's pre-header layout.  doc/divergences.md carries the list.
;; Fails: 0
;; ============================================================================
TGF_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tya_get_flags, TGF_FRAME
    V_TEST_PTR rdi, rax
    ja .tgf_bad
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .tgf_bad
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .tgf_bad
    call type_cpython_flags
    V_PACK_I64 rax, rcx
    leave
    ret
.tgf_bad:
    SET_EXC exc_TypeError_type, "descriptor requires a type object"
    leave
    ret
END_FUNC tya_get_flags

;; ============================================================================
;; type_cpython_flags(rdi = a type) -> rax = its Py_TPFLAGS_* word
;;
;; Shared with type_getattr, which answers __flags__ ahead of the tp_dict walk
;; because CPython's is a data descriptor on the metatype.
;; ============================================================================
global type_cpython_flags
TCF_VAL   equ 8
TCF_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC type_cpython_flags, TCF_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov rcx, [rdi + PyTypeObject.tp_flags]
    ; READY, and the compatibility bit every CPython type carries.  A type
    ; that can be asked for its flags at all is ready by construction here.
    mov eax, CPY_TPFLAGS_READY

    test ecx, TYPE_FLAG_HEAPTYPE
    jz .tcf_static
    or eax, CPY_TPFLAGS_HEAPTYPE
    mov rdx, TYPE_FLAG_IMMUTABLETYPE
    test rcx, rdx
    jz .tcf_after_heap
    or eax, CPY_TPFLAGS_IMMUTABLETYPE
    jmp .tcf_after_heap
.tcf_static:
    ; A static type is immutable unless TYPE_FLAG_MUTABLE_TYPE is set, and
    ; CPython stamps VALID_VERSION_TAG on the ones it has readied.  A static
    ; type with no tp_new disallows instantiation.
    mov r12d, eax
    extern type_has_heap_twin
    call type_has_heap_twin
    test eax, eax
    mov eax, CPY_TPFLAGS_HEAPTYPE
    mov edx, CPY_TPFLAGS_STATIC_BUILTIN
    cmovz eax, edx
    or eax, r12d
    or eax, CPY_TPFLAGS_VALID_VERSION_TAG
    mov rdx, TYPE_FLAG_MUTABLE_TYPE
    test rcx, rdx
    jnz .tcf_static_new
    or eax, CPY_TPFLAGS_IMMUTABLETYPE
.tcf_static_new:
    cmp qword [rbx + PyTypeObject.tp_new], 0
    jne .tcf_after_heap
    test ecx, TYPE_FLAG_METATYPE
    jnz .tcf_after_heap
    or eax, CPY_TPFLAGS_DISALLOW_INSTANTIATION
.tcf_after_heap:

    ; BASETYPE is "can be subclassed", and this tree keeps the NEGATIVE of it:
    ; TYPE_FLAG_BASETYPE is set on three types by hand, while TYPE_FLAG_FINAL
    ; is the flag buildclass actually consults to refuse a base.  Translating
    ; the positive one reported `object` as un-subclassable.
    test ecx, TYPE_FLAG_FINAL
    jnz .tcf_no_base
    or eax, CPY_TPFLAGS_BASETYPE
.tcf_no_base:
    ; object() itself is tracked here; its class says it is not.  These are the
    ; other way round: what CPython's refer to, ours hold in another way.
    IS_TYPE rbx, object_type
    je .tcf_no_gc
    test ecx, TYPE_FLAG_HAVE_GC | TYPE_FLAG_METATYPE
    jnz .tcf_gc
    lea rdx, [rel tcf_gc_types]
.tcf_gc_scan:
    mov rsi, [rdx]
    add rdx, 8
    test rsi, rsi
    jz .tcf_no_gc
    cmp rsi, rbx
    jne .tcf_gc_scan
.tcf_gc:
    or eax, CPY_TPFLAGS_HAVE_GC
.tcf_no_gc:

    ; The subclass bits, seven of them one flag each.
    ; Not TYPE_FLAG_INT_SUBCLASS for bool: setting that flag on bool_type
    ; makes `WIFEXITED(s)` answer 1 rather than True, because the flag is how
    ; several places ask "is this an int" and a bool then takes the int path
    ; and loses its boolness.  The MRO answers the same question without
    ; touching what anything else reads.
    TGF_BIT TYPE_FLAG_INT_SUBCLASS,       CPY_TPFLAGS_LONG_SUBCLASS
    TGF_BIT TYPE_FLAG_LIST_SUBCLASS,      CPY_TPFLAGS_LIST_SUBCLASS
    TGF_BIT TYPE_FLAG_TUPLE_SUBCLASS,     CPY_TPFLAGS_TUPLE_SUBCLASS
    TGF_BIT TYPE_FLAG_BYTES_SUBCLASS,     CPY_TPFLAGS_BYTES_SUBCLASS
    TGF_BIT TYPE_FLAG_STR_SUBCLASS,       CPY_TPFLAGS_UNICODE_SUBCLASS
    TGF_BIT TYPE_FLAG_DICT_SUBCLASS,      CPY_TPFLAGS_DICT_SUBCLASS
    TGF_BIT TYPE_FLAG_METATYPE,           CPY_TPFLAGS_TYPE_SUBCLASS

    ; SEQUENCE / MAPPING: stored directly in tp_flags bits 32 and 33
    mov rdx, TYPE_FLAG_SEQUENCE
    test rcx, rdx
    jz .tcf_no_seq
    or eax, CPY_TPFLAGS_SEQUENCE
.tcf_no_seq:
    mov rdx, TYPE_FLAG_MAPPING
    test rcx, rdx
    jz .tcf_no_map
    or eax, CPY_TPFLAGS_MAPPING
.tcf_no_map:

    ; METHOD_DESCRIPTOR: function, method_descriptor, wrapper_descriptor
    IS_TYPE rbx, func_type
    je .tcf_set_md
    extern method_descriptor_type
    IS_TYPE rbx, method_descriptor_type
    je .tcf_set_md
    extern wrapper_descriptor_type
    IS_TYPE rbx, wrapper_descriptor_type
    je .tcf_set_md
    extern lru_cache_type
    IS_TYPE rbx, lru_cache_type
    jne .tcf_no_md
.tcf_set_md:
    or eax, CPY_TPFLAGS_METHOD_DESCRIPTOR
.tcf_no_md:

    ; Preserve accumulated flags in r12d across helper calls.
    mov r12d, eax

    ; Two that want the MRO instead of a flag: BASE_EXC has none at all, and
    ; bool's LONG deliberately is not set (see above).
    mov rdi, rbx
    lea rsi, [rel exc_BaseException_type]
    extern type_is_subtype
    extern exc_BaseException_type
    call type_is_subtype
    test eax, eax
    jz .tcf_no_exc
    or r12d, CPY_TPFLAGS_BASE_EXC_SUBCLASS
    and r12d, ~CPY_TPFLAGS_DISALLOW_INSTANTIATION   ; made through tp_call here
.tcf_no_exc:
    test r12d, CPY_TPFLAGS_LONG_SUBCLASS
    jnz .tcf_no_long
    mov rdi, rbx
    lea rsi, [rel int_type]
    extern int_type
    call type_is_subtype
    test eax, eax
    jz .tcf_no_long
    or r12d, CPY_TPFLAGS_LONG_SUBCLASS
.tcf_no_long:

    ; MATCH_SELF: bool, bytearray, bytes, dict, float, frozenset, int, list,
    ; set, str, tuple (and subclasses).
    test r12d, CPY_TPFLAGS_LONG_SUBCLASS
    jnz .tcf_set_match_self
    mov rcx, [rbx + PyTypeObject.tp_flags]
    test ecx, TYPE_FLAG_STR_SUBCLASS | TYPE_FLAG_BYTES_SUBCLASS | TYPE_FLAG_BYTEARRAY_SUBCLASS | TYPE_FLAG_FLOAT_SUBCLASS | TYPE_FLAG_LIST_SUBCLASS | TYPE_FLAG_TUPLE_SUBCLASS | TYPE_FLAG_DICT_SUBCLASS | TYPE_FLAG_SET_SUBCLASS
    jz .tcf_no_match_self
.tcf_set_match_self:
    or r12d, CPY_TPFLAGS_MATCH_SELF
.tcf_no_match_self:

    ; IS_ABSTRACT: heaptype whose own tp_dict carries a truthy __abstractmethods__
    mov rcx, [rbx + PyTypeObject.tp_flags]
    test ecx, TYPE_FLAG_HEAPTYPE
    jz .tcf_done
    mov rdi, [rbx + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tcf_done
    mov rsi, [rel tya_names + 8 * 12]
    test rsi, rsi
    jz .tcf_done
    call dict_get_mro
    test rax, rax
    jz .tcf_done
    V_TEST_PTR rax, rdx
    ja .tcf_abs_truth
    mov rcx, [rax + PyObject.ob_type]
    extern set_type
    IS_TYPE rcx, set_type
    je .tcf_abs_set
    extern frozenset_type
    IS_TYPE rcx, frozenset_type
    jne .tcf_abs_generic
.tcf_abs_set:
    cmp qword [rax + PyDictObject.ob_size], 0
    je .tcf_abs_drop
    or r12d, CPY_TPFLAGS_IS_ABSTRACT
    jmp .tcf_abs_drop
.tcf_abs_generic:
    ; Skip data descriptors (e.g. property/getset) stored under __abstractmethods__.
    mov [rbp - TCF_VAL], rax
    mov rdi, rax
    extern attr_is_get_data_descr
    call attr_is_get_data_descr
    test eax, eax
    jnz .tcf_abs_drop_saved
    mov rax, [rbp - TCF_VAL]
.tcf_abs_truth:
    mov [rbp - TCF_VAL], rax
    mov rdi, rax
    extern obj_is_true
    call obj_is_true            ; err: -1 cleared below (flag helper cannot raise)
    cmp eax, 1
    je .tcf_abs_mark
    test eax, eax
    jns .tcf_abs_drop_saved
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tcf_abs_drop_saved
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .tcf_abs_drop_saved
.tcf_abs_mark:
    or r12d, CPY_TPFLAGS_IS_ABSTRACT
.tcf_abs_drop_saved:
    mov rax, [rbp - TCF_VAL]
.tcf_abs_drop:
    DECREF_V rax, rdx
.tcf_done:
    mov eax, r12d
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_cpython_flags

;; ============================================================================
;; tya_solid_base(rdi = PyTypeObject*) -> rax = solid base PyTypeObject*
;; Walks tp_base until hitting a non-heaptype or a type that adds instance
;; storage beyond __dict__ (matches CPython's solid_base / extra_ivars).
;; ============================================================================
global tya_solid_base
DEF_FUNC_BARE tya_solid_base
    mov rax, rdi
.tsol_loop:
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .tsol_done
    cmp qword [rax + PyTypeObject.tp_tailslots], 0
    jne .tsol_done
    mov rcx, [rax + PyTypeObject.tp_base]
    test rcx, rcx
    jz .tsol_done
    ; extra = tp_basicsize - base.tp_basicsize (- 8 if this type newly added __dict__)
    mov rdx, [rax + PyTypeObject.tp_basicsize]
    sub rdx, [rcx + PyTypeObject.tp_basicsize]
    cmp qword [rax + PyTypeObject.tp_dictoffset], 0
    je .tsol_chk_extra
    cmp qword [rcx + PyTypeObject.tp_dictoffset], 0
    jne .tsol_chk_extra
    sub rdx, 8
.tsol_chk_extra:
    test rdx, rdx
    jg .tsol_done
    mov rax, rcx
    jmp .tsol_loop
.tsol_done:
    ret
END_FUNC tya_solid_base

;; ============================================================================
;; tya_collect_postorder(rdi = PyTypeObject*, rsi = owned PyListObject* worklist)
;;   -> void
;; Post-order DFS over live subclasses (via sub_list_snapshot), appending each
;; unique type once (owned ref in worklist). Reversing worklist yields a valid
;; topological order (parents before all descendants) even for diamond DAGs.
;; ============================================================================
TCP_CLS   equ 8
TCP_LIST  equ 16
TCP_SUBS  equ 24
TCP_IDX   equ 32
TCP_FRAME equ 48            ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL tya_collect_postorder, TCP_FRAME
    push rbx
    push r12
    mov [rbp - TCP_CLS], rdi
    mov [rbp - TCP_LIST], rsi

    ; Already visited? Linear scan of worklist.
    mov rcx, [rsi + PyListObject.ob_size]
    mov rdx, [rsi + PyListObject.ob_item]
    xor eax, eax
.tcp_seen:
    cmp rax, rcx
    jge .tcp_visit
    cmp [rdx + rax*8], rdi
    je .tcp_ret
    inc rax
    jmp .tcp_seen

.tcp_visit:
    extern sub_list_snapshot
    call sub_list_snapshot
    mov [rbp - TCP_SUBS], rax
    test rax, rax
    jz .tcp_append
    mov qword [rbp - TCP_IDX], 0
.tcp_sub_loop:
    mov rbx, [rbp - TCP_SUBS]
    mov rcx, [rbp - TCP_IDX]
    cmp rcx, [rbx + PyListObject.ob_size]
    jge .tcp_subs_done
    inc qword [rbp - TCP_IDX]
    mov rdx, [rbx + PyListObject.ob_item]
    mov rdi, [rdx + rcx*8]
    mov rsi, [rbp - TCP_LIST]
    call tya_collect_postorder
    jmp .tcp_sub_loop
.tcp_subs_done:
    mov rdi, [rbp - TCP_SUBS]
    call obj_decref

.tcp_append:
    ; Re-check not already added by a diamond branch
    mov rdi, [rbp - TCP_CLS]
    mov rsi, [rbp - TCP_LIST]
    mov rcx, [rsi + PyListObject.ob_size]
    mov rdx, [rsi + PyListObject.ob_item]
    xor eax, eax
.tcp_seen2:
    cmp rax, rcx
    jge .tcp_do_append
    cmp [rdx + rax*8], rdi
    je .tcp_ret
    inc rax
    jmp .tcp_seen2
.tcp_do_append:
    mov rdi, [rbp - TCP_LIST]
    mov rsi, [rbp - TCP_CLS]
    call list_append            ; err: list is local scratch, never being sorted
.tcp_ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC tya_collect_postorder

;; ============================================================================
;; tya_set_bases(rdi = class, rsi = new_bases tuple or 0) -> 0 ok, -1 error
;; Validates post-audit, enforces cycle & solid-base layout checks, stages MRO
;; updates across the entire descendant DAG with full rollback on error, then
;; rebinds subclass registrations, refreshes slots, and bumps cache versions.
;; Fails: -1
;; ============================================================================
TSB_CLS     equ 8
TSB_NEW     equ 16
TSB_SOLID   equ 24
TSB_EXACT   equ 32
TSB_WORK    equ 40
TSB_N       equ 48
TSB_OLDM    equ 56
TSB_NEWM    equ 64
TSB_DONE    equ 72
TSB_OLDB    equ 80
TSB_OLDBASE equ 88
TSB_ERR     equ 96
TSB_FRAME   equ 112         ; + 2 pushes = 128, 16-aligned
DEF_FUNC_LOCAL tya_set_bases, TSB_FRAME
    push rbx
    push r12
    mov [rbp - TSB_CLS], rdi
    mov [rbp - TSB_NEW], rsi
    test rsi, rsi
    jz .tsb_del_err
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .tsb_static_err
    V_TEST_PTR rsi, rax
    ja .tsb_type_err
    extern tuple_type
    IS_OBJ_TYPE rsi, tuple_type
    jne .tsb_type_err
    mov rcx, [rsi + PyTupleObject.ob_size]
    test rcx, rcx
    jz .tsb_empty_err

    ; Audit before staging/mutating so reentrant hooks cannot invalidate staged state.
    extern audit_emit_cstr3
    CSTRING rdi, "object.__setattr__"
    mov rsi, [rbp - TSB_CLS]
    mov rdx, [rel tya_names + 8]    ; "__bases__" str
    mov rcx, [rbp - TSB_NEW]
    call audit_emit_cstr3
    ERR_M1 .tsb_fail

    ; Re-validate every base (type, no direct/indirect cycle, compatible solid base).
    mov rdi, [rbp - TSB_CLS]
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .tsb_static_err
    call tya_solid_base
    mov [rbp - TSB_SOLID], rax
    mov qword [rbp - TSB_EXACT], 0

    mov rax, [rbp - TSB_NEW]
    mov rcx, [rax + PyTupleObject.ob_size]
    test rcx, rcx
    jz .tsb_empty_err
    xor r12d, r12d
.tsb_chk:
    mov rax, [rbp - TSB_NEW]
    cmp r12, [rax + PyTupleObject.ob_size]
    jge .tsb_chk_done
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rbx, [rbx + r12*8]
    V_TEST_PTR rbx, rdx
    ja .tsb_item_err
    mov rdx, [rbx + PyObject.ob_type]
    test dword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .tsb_item_err
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_FINAL
    jnz .tsb_final_err
    ; Reject direct or indirect inheritance cycles through tp_mro OR tp_base/tp_bases
    mov rdi, rbx
    mov rsi, [rbp - TSB_CLS]
    extern type_has_base_cycle
    call type_has_base_cycle
    test eax, eax
    jnz .tsb_cycle_err
    ; Layout compatibility: solid_base(cls) must be a subtype of solid_base(base)
    mov rdi, rbx
    call tya_solid_base
    cmp rax, [rbp - TSB_SOLID]
    jne .tsb_chk_sub_solid
    cmp qword [rbp - TSB_EXACT], 0
    jne .tsb_chk_next
    mov [rbp - TSB_EXACT], rbx      ; first base matching solid_base (best_base)
    jmp .tsb_chk_next
.tsb_chk_sub_solid:
    mov rdi, [rbp - TSB_SOLID]
    mov rsi, rax
    call type_is_subtype
    test eax, eax
    jz .tsb_layout_err
.tsb_chk_next:
    inc r12
    jmp .tsb_chk

.tsb_chk_done:
    ; At least one new base must preserve cls's solid base (e.g. int subclass
    ; cannot drop int to inherit only from object).
    cmp qword [rbp - TSB_EXACT], 0
    je .tsb_layout_err

    ; Collect cls and all live descendants in post-order, then reverse for
    ; topological order (cls at index 0, every parent before its children).
    xor edi, edi
    call list_new
    mov [rbp - TSB_WORK], rax
    mov rdi, [rbp - TSB_CLS]
    mov rsi, rax
    call tya_collect_postorder
    mov rax, [rbp - TSB_WORK]
    mov rcx, [rax + PyListObject.ob_size]
    mov [rbp - TSB_N], rcx
    ; Reverse worklist in place
    mov rdx, [rax + PyListObject.ob_item]
    xor r8d, r8d
    lea r9, [rcx - 1]
.tsb_rev:
    cmp r8, r9
    jge .tsb_rev_done
    mov rax, [rdx + r8*8]
    mov rbx, [rdx + r9*8]
    mov [rdx + r8*8], rbx
    mov [rdx + r9*8], rax
    inc r8
    dec r9
    jmp .tsb_rev
.tsb_rev_done:

    ; Allocate old_mro[] and new_mro[] staging arrays.
    mov rdi, [rbp - TSB_N]
    shl rdi, 3
    extern ap_malloc
    call ap_malloc
    mov [rbp - TSB_OLDM], rax
    mov rdi, [rbp - TSB_N]
    shl rdi, 3
    call ap_malloc
    mov [rbp - TSB_NEWM], rax

    ; Snapshot owned old_mro[i] for every class in worklist (so reentrant
    ; mutation cannot free an MRO we may need to restore).
    mov rax, [rbp - TSB_WORK]
    mov rdx, [rax + PyListObject.ob_item]
    mov r8, [rbp - TSB_OLDM]
    xor r12d, r12d
.tsb_save_mro:
    cmp r12, [rbp - TSB_N]
    jge .tsb_install_bases
    mov rax, [rbp - TSB_WORK]
    mov rdx, [rax + PyListObject.ob_item]
    mov rbx, [rdx + r12*8]
    mov rdi, [rbx + PyTypeObject.tp_mro]
    mov r8, [rbp - TSB_OLDM]
    mov [r8 + r12*8], rdi
    test rdi, rdi
    jz .tsb_save_next
    call obj_incref
.tsb_save_next:
    inc r12
    jmp .tsb_save_mro

.tsb_install_bases:
    ; Install new tp_bases / tp_base and rebind subclass registrations BEFORE
    ; invoking custom mro() hooks, matching CPython's type_set_bases.  This
    ; lets custom mro() see the new __bases__, catches reentrant tp_base cycles,
    ; and lets us detect reentrant cls.__bases__ mutation afterwards.
    mov rbx, [rbp - TSB_CLS]
    mov rdi, [rbp - TSB_NEW]
    call obj_incref
    mov rax, [rbx + PyTypeObject.tp_bases]
    mov [rbp - TSB_OLDB], rax
    mov rcx, [rbp - TSB_NEW]
    mov [rbx + PyTypeObject.tp_bases], rcx

    mov rdi, [rbp - TSB_EXACT]
    call obj_incref
    mov rax, [rbx + PyTypeObject.tp_base]
    mov [rbp - TSB_OLDBASE], rax
    mov rcx, [rbp - TSB_EXACT]
    mov [rbx + PyTypeObject.tp_base], rcx

    mov rdi, rbx
    mov rsi, [rbp - TSB_OLDB]
    mov rdx, [rbp - TSB_NEW]
    extern subclass_rebind_bases
    call subclass_rebind_bases

    ; Compute and install new MROs in topological order via mro_internal.
    mov qword [rbp - TSB_DONE], 0
    mov qword [rbp - TSB_ERR], 0
.tsb_mro_loop:
    mov r12, [rbp - TSB_DONE]
    cmp r12, [rbp - TSB_N]
    jge .tsb_commit
    mov rax, [rbp - TSB_WORK]
    mov rax, [rax + PyListObject.ob_item]
    mov rbx, [rax + r12*8]      ; target class
    mov rdi, rbx
    mov rsi, [rbx + PyTypeObject.tp_bases]
    extern mro_internal
    call mro_internal           ; err: checked below after reentrancy check
    ; Check reentrancy FIRST: if a custom mro() reassigned cls.__bases__, the
    ; inner assignment already updated cls's bases, subclasses, and MROs.
    mov rcx, [rbp - TSB_CLS]
    mov rdx, [rbp - TSB_NEW]
    cmp [rcx + PyTypeObject.tp_bases], rdx
    jne .tsb_reentered_after_mro
    test rax, rax
    jz .tsb_rollback
    mov rcx, [rbp - TSB_NEWM]
    mov [rcx + r12*8], rax
    xchg [rbx + PyTypeObject.tp_mro], rax
    test rax, rax
    jz .tsb_mro_next
    mov rdi, rax
    call obj_decref             ; drop tp_mro's previous ref (old_mro[] still owns one)
.tsb_mro_next:
    inc qword [rbp - TSB_DONE]
    jmp .tsb_mro_loop

.tsb_reentered_after_mro:
    ; If mro_internal returned a tuple, drop it; if it raised, preserve the error.
    test rax, rax
    jz .tsb_reent_err
    mov rdi, rax
    call obj_decref
    jmp .tsb_reent_cleanup
.tsb_reent_err:
    mov qword [rbp - TSB_ERR], -1
.tsb_reent_cleanup:
    ; Do NOT touch cls->tp_bases / tp_base / tp_subclasses / tp_mro: the
    ; reentrant assignment already committed a consistent state.
    mov rdi, [rbp - TSB_OLDB]
    test rdi, rdi
    jz .tsb_rc_base
    call obj_decref
.tsb_rc_base:
    mov rdi, [rbp - TSB_OLDBASE]
    test rdi, rdi
    jz .tsb_rc_mros
    call obj_decref
.tsb_rc_mros:
    xor r12d, r12d
.tsb_rc_mro_loop:
    cmp r12, [rbp - TSB_N]
    jge .tsb_rc_free
    mov rcx, [rbp - TSB_OLDM]
    mov rdi, [rcx + r12*8]
    test rdi, rdi
    jz .tsb_rc_mro_next
    call obj_decref
.tsb_rc_mro_next:
    inc r12
    jmp .tsb_rc_mro_loop
.tsb_rc_free:
    mov rdi, [rbp - TSB_OLDM]
    extern ap_free
    call ap_free
    mov rdi, [rbp - TSB_NEWM]
    call ap_free
    mov rdi, [rbp - TSB_WORK]
    call obj_decref
    mov rax, [rbp - TSB_ERR]
    pop r12
    pop rbx
    leave
    ret

.tsb_rollback:
    ; Restore cls->tp_bases, tp_base, and subclass registrations.
    mov rbx, [rbp - TSB_CLS]
    mov rdi, rbx
    mov rsi, [rbp - TSB_NEW]
    mov rdx, [rbp - TSB_OLDB]
    call subclass_rebind_bases
    mov rax, [rbp - TSB_OLDB]
    mov rdi, [rbx + PyTypeObject.tp_bases]
    mov [rbx + PyTypeObject.tp_bases], rax  ; transfer TSB_OLDB ref back
    test rdi, rdi
    jz .tsb_rb_base
    call obj_decref                         ; drop TSB_NEW ref
.tsb_rb_base:
    mov rax, [rbp - TSB_OLDBASE]
    mov rdi, [rbx + PyTypeObject.tp_base]
    mov [rbx + PyTypeObject.tp_base], rax   ; transfer TSB_OLDBASE ref back
    test rdi, rdi
    jz .tsb_rb_mros
    call obj_decref                         ; drop TSB_EXACT ref
.tsb_rb_mros:
    ; Restore every tentatively replaced tp_mro (transferring old_mro[] ref
    ; back to tp_mro and releasing the displaced new MRO), and drop unused
    ; old_mro[] snapshots for indices >= TSB_DONE.
    xor r12d, r12d
.tsb_rb_loop:
    cmp r12, [rbp - TSB_N]
    jge .tsb_rb_free
    mov rcx, [rbp - TSB_OLDM]
    mov rdi, [rcx + r12*8]
    cmp r12, [rbp - TSB_DONE]
    jge .tsb_rb_drop_unused
    mov rax, [rbp - TSB_WORK]
    mov rax, [rax + PyListObject.ob_item]
    mov rbx, [rax + r12*8]
    xchg [rbx + PyTypeObject.tp_mro], rdi   ; restore old_mro, rdi = displaced new_mro
    test rdi, rdi
    jz .tsb_rb_next
    call obj_decref
    jmp .tsb_rb_next
.tsb_rb_drop_unused:
    test rdi, rdi
    jz .tsb_rb_next
    call obj_decref
.tsb_rb_next:
    inc r12
    jmp .tsb_rb_loop
.tsb_rb_free:
    mov rdi, [rbp - TSB_OLDM]
    call ap_free
    mov rdi, [rbp - TSB_NEWM]
    call ap_free
    mov rdi, [rbp - TSB_WORK]
    call obj_decref
    jmp .tsb_fail

.tsb_commit:
    ; Clear tp_version down the subclass tree BEFORE releasing old bases or
    ; recomputing slots/attr flags so neither type_install_slots_tree nor
    ; type_refresh_attr_flags (nor any __del__) can observe stale type_cache
    ; entries.  In free-threaded mode, also quiesce concurrent IC readers.
    mov rdi, [rbp - TSB_CLS]
    call type_clear_version_tree
    cmp byte [rel rt_threaded], 0
    je .tsb_drop_refs
    call ic_read_quiesce
.tsb_drop_refs:
    ; All MROs succeeded without reentrant override! Release old bases, old
    ; base, and snapshot MRO refs, then refresh slots, attr flags, and caches.
    mov rdi, [rbp - TSB_OLDB]
    test rdi, rdi
    jz .tsb_drop_oldbase
    call obj_decref
.tsb_drop_oldbase:
    mov rdi, [rbp - TSB_OLDBASE]
    test rdi, rdi
    jz .tsb_drop_old_mros
    call obj_decref

.tsb_drop_old_mros:
    xor r12d, r12d
.tsb_dom_loop:
    cmp r12, [rbp - TSB_N]
    jge .tsb_free_stage
    mov rcx, [rbp - TSB_OLDM]
    mov rdi, [rcx + r12*8]
    test rdi, rdi
    jz .tsb_dom_next
    call obj_decref
.tsb_dom_next:
    inc r12
    jmp .tsb_dom_loop

.tsb_free_stage:
    mov rdi, [rbp - TSB_OLDM]
    call ap_free
    mov rdi, [rbp - TSB_NEWM]
    call ap_free
    mov rdi, [rbp - TSB_WORK]
    call obj_decref

    ; Recompute inherited protocol slots, attr flags (e.g. __getattribute__),
    ; and invalidate caches for cls + subclass tree.
    mov rdi, [rbp - TSB_CLS]
    extern type_install_slots_tree
    call type_install_slots_tree
    mov rdi, [rbp - TSB_CLS]
    call type_refresh_attr_flags
    mov rdi, [rbp - TSB_CLS]
    call type_bump_version_tree

    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.tsb_del_err:
    SET_EXC exc_TypeError_type, "can't delete __bases__ attribute"
    jmp .tsb_fail
.tsb_static_err:
    SET_EXC exc_TypeError_type, "cannot set '__bases__' attribute of immutable type"
    jmp .tsb_fail
.tsb_type_err:
    SET_EXC exc_TypeError_type, "can only assign tuple to __bases__"
    jmp .tsb_fail
.tsb_empty_err:
    SET_EXC exc_TypeError_type, "can only assign non-empty tuple to __bases__"
    jmp .tsb_fail
.tsb_item_err:
    SET_EXC exc_TypeError_type, "bases must be types"
    jmp .tsb_fail
.tsb_cycle_err:
    SET_EXC exc_TypeError_type, "a __bases__ item causes an inheritance cycle"
    jmp .tsb_fail
.tsb_final_err:
    mov rdi, rbx
    extern set_final_base
    call set_final_base
    jmp .tsb_fail
.tsb_layout_err:
    SET_EXC exc_TypeError_type, "__bases__ assignment: object layout differs"
.tsb_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC tya_set_bases

section .rodata
align 8
tya_getters:
    dq tya_get_mro, tya_get_bases, tya_get_base, tya_get_name
    dq tya_get_qualname, tya_get_module, tya_get_dict, tya_get_basicsize
    dq tya_get_dictoffset, tya_get_weakrefoffset, tya_get_flags
    dq tya_get_annotations, tya_get_abstractmethods, tya_get_text_signature
    dq tya_get_doc, tya_get_type_params, tya_get_itemsize
align 8
tya_setters:
    dq 0, tya_set_bases, 0, tya_set_name
    dq tya_set_qualname, tya_set_module, 0, 0
    dq 0, 0, 0
    dq tya_set_annotations, tya_set_abstractmethods, 0
    dq tya_set_doc, tya_set_type_params, 0
section .text

;; ============================================================================
;; type_dict_add_attrs(rdi = type's tp_dict) -> void
;;
;; Called while type_type's dict is being built.  Interns each name, keeps it
;; in tya_names for the thunk that will need it, and stores a read-only getset
;; under it.  gs_owner is type_type, which is what makes the repr read
;; "<attribute '__mro__' of 'type' objects>".
;; ============================================================================
TDA_DICT  equ 8
TDA_I     equ 16
TDA_NAME  equ 24
TDA_FRAME equ 32            ; + 2 pushes = 48
DEF_FUNC type_dict_add_attrs, TDA_FRAME
    push rbx
    push r12
    mov [rbp - TDA_DICT], rdi
    xor ebx, ebx
.tda_loop:
    cmp rbx, TYA_COUNT
    jge .tda_done
    lea rax, [rel tya_cstrs]
    mov rdi, [rax + rbx*8]
    call str_from_cstr_heap
    test rax, rax
    jz .tda_done
    mov [rbp - TDA_NAME], rax
    ; The slot keeps the reference the dict key would otherwise be the only
    ; owner of: a thunk reads it for the life of the process.
    lea rcx, [rel tya_names]
    mov [rcx + rbx*8], rax
    lea rcx, [rel tya_getters]
    mov rdi, [rcx + rbx*8]
    lea rcx, [rel tya_setters]
    mov rsi, [rcx + rbx*8]
    mov rdx, rax
    call getset_descr_new
    test rax, rax
    jz .tda_done
    mov r12, rax
    lea rcx, [rel type_type]
    mov [r12 + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, [rbp - TDA_DICT]
    mov rsi, [rbp - TDA_NAME]
    mov rdx, r12
    call dict_set_str
    mov rdi, r12
    call obj_decref
    inc rbx
    jmp .tda_loop
.tda_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_dict_add_attrs

;; ============================================================================
;; type_method_mro(rdi = args Value*, rsi = nargs) -> rax = Value
;;
;; `type.mro(C)`, and `C.mro()` through the same entry -- a builtin in
;; type's dict binds to the class the way any other method binds to its
;; receiver, so both arrive here with the class as args[0].
;;
;; CPython's recomputes the linearization; this reads the one the class
;; already carries, which is the same list for every class that has one and
;; is the only answer available for a static type that has none.
;; Fails: 0
;; ============================================================================
TMM_LIST  equ 8
TMM_TUPLE equ 16
TMM_FRAME equ 32            ; + 2 pushes = 48
DEF_FUNC type_method_mro, TMM_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .tmm_arity
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .tmm_not_a_type
    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .tmm_not_a_type
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .tmm_not_a_type

    ; Recompute C3 linearization for heaptypes (so type.mro(cls) works inside
    ; custom metaclass mro() hooks during class creation or __bases__ update).
    mov rsi, [rdi + PyTypeObject.tp_bases]
    test rsi, rsi
    jz .tmm_static
    extern mro_compute
    call mro_compute
    ERR_NULL .tmm_failed
    mov [rbp - TMM_TUPLE], rax
    jmp .tmm_to_list
.tmm_static:
    lea rax, [rel tya_names]
    mov rsi, [rax]              ; slot 0 is "__mro__"
    test rsi, rsi
    jz .tmm_not_a_type
    call type_getattr
    test rax, rax
    jz .tmm_failed
    mov [rbp - TMM_TUPLE], rax
.tmm_to_list:

    mov rdi, [rax + PyTupleObject.ob_size]
    call list_new
    test rax, rax
    jz .tmm_drop_tuple
    mov [rbp - TMM_LIST], rax

    mov r12, [rbp - TMM_TUPLE]
    xor ebx, ebx
.tmm_copy:
    cmp rbx, [r12 + PyTupleObject.ob_size]
    jge .tmm_copied
    mov rdi, [rbp - TMM_LIST]
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rsi, [rax + rbx*8]
    call list_append          ; err: a list built here is not being sorted
    inc rbx
    jmp .tmm_copy
.tmm_copied:
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - TMM_LIST]
    pop r12
    pop rbx
    leave
    ret

.tmm_drop_tuple:
    mov rdi, [rbp - TMM_TUPLE]
    call obj_decref
.tmm_failed:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.tmm_arity:
    FAIL exc_TypeError_type, "mro() takes no arguments", .tmm_failed
.tmm_not_a_type:
    FAIL exc_TypeError_type, "mro() requires a type", .tmm_failed
END_FUNC type_method_mro

;; ============================================================================
;; type_setattr(rdi = the type, rsi = the name str, rdx = the value Value or 0
;;              to delete, ecx = the value's tag)
;;   -> rax = 0, or -1 with the exception pending
;;
;; Writes into the type's tp_dict, except for the names that are not dict
;; entries at all: __name__ is tp_name, and a static type refuses every write.
;; Fails: -1
;; ============================================================================
TS_RBX equ 8                ; the caller's rbx, the first push: the refusals
                            ; are reached at four different stack depths, so
                            ; the error exit reloads it rather than popping
DEF_FUNC type_setattr
    push rbx
    push rcx                    ; keep the stack aligned

    ; --- immutable types refuse attribute writes (matching Py_TPFLAGS_IMMUTABLETYPE) ---
    ; Static types without TYPE_FLAG_MUTABLE_TYPE, and heaptypes marked with
    ; TYPE_FLAG_IMMUTABLETYPE, are immutable.
    mov rax, [rdi + PyTypeObject.tp_flags]
    mov rcx, TYPE_FLAG_IMMUTABLETYPE
    test rax, rcx
    jnz .ts_immutable
    mov rcx, TYPE_FLAG_HEAPTYPE | TYPE_FLAG_MUTABLE_TYPE
    test rax, rcx
    jz .ts_immutable

    ; --- a data descriptor on the metatype takes the write ---
    ; CPython stores into a class through the GENERIC setattr, so a metaclass
    ; property with a setter runs it and the class dict is never touched.
    ; op_store_attr already asked; setattr(), delattr() and `del C.x` come
    ; straight here.  The gate is the one type_getattr_meta uses.
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAP_DATA_DESCR
    jnz .ts_meta_data
.ts_no_meta_data:

    ; --- __name__ renames the class ---
    ; A class's name is tp_name, not a dict entry, so `C.__name__ = "x"` set a
    ; key nothing ever read and the class kept its old name.  typing.py
    ; renames two classes and then registers them in sys.modules UNDER THE
    ; NEW NAME -- so `sys.modules["re"]` became typing's deprecated `re`
    ; class, and the next `import re` handed a class to everything that
    ; wanted the module.
    mov rbx, rdi
    test rsi, rsi
    jz .ts_not_name
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .ts_not_name
    lea rdi, [rsi + PyStrObject.data]
    push rsi
    push rdx
    CSTRING rsi, "__name__"
    call str_data_cmp
    pop rdx
    pop rsi
    test eax, eax
    jz .ts_rename

    ; --- __qualname__ is ht_qualname, not a dict entry ---
    ; It comes out of the class body's namespace at build time, so a later
    ; `C.__qualname__ = "x"` has to go to the same place or the class keeps
    ; the one it was born with.
    lea rdi, [rsi + PyStrObject.data]
    push rsi
    push rdx
    CSTRING rsi, "__qualname__"
    call str_data_cmp
    pop rdx
    pop rsi
    test eax, eax
    jz .ts_requalify

    ; --- __bases__ updates tp_bases / tp_base / tp_mro ---
    lea rdi, [rsi + PyStrObject.data]
    push rsi
    push rdx
    CSTRING rsi, "__bases__"
    call str_data_cmp
    pop rdx
    pop rsi
    test eax, eax
    jnz .ts_chk_class_tp
    mov rdi, rbx
    mov rsi, rdx
    call tya_set_bases          ; err: status returned directly
    pop rcx
    pop rbx
    leave
    ret
.ts_chk_class_tp:
    ; --- __class__ swaps the metaclass and refreshes version tags ---
    lea rdi, [rsi + PyStrObject.data]
    push rsi
    push rdx
    CSTRING rsi, "__class__"
    call str_data_cmp
    pop rdx
    pop rsi
    test eax, eax
    jnz .ts_chk_dict_tp
    mov rdi, rbx
    extern instance_set_class
    call instance_set_class     ; err: -1 checked below
    test eax, eax
    js .ts_class_done
    mov rdi, rbx
    call type_refresh_attr_flags
    xor eax, eax
.ts_class_done:
    pop rcx
    pop rbx
    leave
    ret
.ts_chk_dict_tp:
    ; __dict__ is read-only on type objects (exposed as mappingproxy).
    lea rdi, [rsi + PyStrObject.data]
    push rsi
    push rdx
    CSTRING rsi, "__dict__"
    call str_data_cmp
    pop rdx
    pop rsi
    test eax, eax
    jz .ts_dict_readonly
    ; __type_params__ and __doc__ cannot be deleted (raise TypeError).
    test rdx, rdx
    jnz .ts_not_name
    lea rdi, [rsi + PyStrObject.data]
    push rsi
    push rdx
    CSTRING rsi, "__type_params__"
    call str_data_cmp
    pop rdx
    pop rsi
    test eax, eax
    jz .ts_del_type_params
    lea rdi, [rsi + PyStrObject.data]
    push rsi
    push rdx
    CSTRING rsi, "__doc__"
    call str_data_cmp
    pop rdx
    pop rsi
    test eax, eax
    jz .ts_del_doc
.ts_not_name:
    ; PEP 578: setting special type attributes __module__, __doc__,
    ; __type_params__ on a heaptype emits object.__setattr__(type, name, value).
    test rdx, rdx
    jz .ts_not_special_audit
    extern audit_hook_count
    cmp qword [rel audit_hook_count], 0
    je .ts_not_special_audit
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .ts_not_special_audit
    push rsi
    push rdx
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__module__"
    call str_data_cmp
    test eax, eax
    jz .ts_special_audit_emit
    mov rax, [rsp + 8]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__doc__"
    call str_data_cmp
    test eax, eax
    jz .ts_special_audit_emit
    mov rax, [rsp + 8]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__type_params__"
    call str_data_cmp
    test eax, eax
    jnz .ts_special_audit_skip
.ts_special_audit_emit:
    CSTRING rdi, "object.__setattr__"
    mov rsi, rbx
    mov rdx, [rsp + 8]          ; attr name str
    mov rcx, [rsp]              ; value
    call audit_emit_cstr3       ; err: tested below after pops
    pop rdx
    pop rsi
    test rax, rax
    js .ts_fail
    jmp .ts_not_special_audit
.ts_special_audit_skip:
    pop rdx
    pop rsi
.ts_not_special_audit:
    mov rdi, rbx
    mov rdi, [rbx + PyTypeObject.tp_dict]
    test rdi, rdi
    jnz .ts_have_dict

    ; Allocate a new dict for this type (CAS publish for concurrent setattr)
    push rsi
    push rdx
    call dict_new
    mov rdx, rax
    xor eax, eax
    lock cmpxchg [rbx + PyTypeObject.tp_dict], rdx
    jz .ts_dict_installed
    ; Another thread won the race; drop our spare dict and use the winner's.
    push rax
    push rax
    mov rdi, rdx
    call obj_decref
    pop rdx
    pop rax
.ts_dict_installed:
    mov rdi, rdx
    pop rdx
    pop rsi

.ts_have_dict:
    ; Clear tp_version to 0 (uncacheable) down the subclass tree BEFORE
    ; mutating tp_dict so no lookup during dict_set/del (including __del__),
    ; type_install_slots_tree, or type_refresh_attr_flags can hit stale
    ; type_cache entries whose TC_VALUE may already have been freed.  In
    ; free-threaded mode, also quiesce concurrent type_cache and IC readers.
    ; type_refresh_attr_flags stamps a fresh version after mutation.
    push rdi
    push rsi
    push rdx
    push rdx
    mov rdi, rbx
    extern type_clear_version_tree
    call type_clear_version_tree
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je .ts_pre_mut_pop
    extern type_cache_quiesce
    call type_cache_quiesce
    extern ic_read_quiesce
    call ic_read_quiesce
.ts_pre_mut_pop:
    pop rdx
    pop rdx
    pop rsi
    pop rdi
.ts_pre_mut_done:
    test rdx, rdx
    jz .ts_dict_del
    ; dict_set(dict, name Value, value Value).  The tag is read in place: its
    ; word stays pushed until .ts_done, so every call below is aligned.
    mov rcx, [rsp]
    call dict_set
    ERR_M1 .ts_restore_fail
    jmp .ts_wrote

.ts_meta_data:
    push rdi
    push rsi
    push rdx
    push rdx                    ; the pad: four pushes keep the call aligned
    call ts_meta_descr_set      ; err: the sign is tested once the stack is back
    pop rdx
    pop rdx
    pop rsi
    pop rdi
    test eax, eax
    jz .ts_no_meta_data
    js .ts_fail                 ; the descriptor took the write, and raised
    xor eax, eax
    pop rcx
    pop rbx
    leave
    ret

.ts_dict_del:
    ; The alignment push is still on the stack here (it stays until
    ; .ts_done); borrow that word to carry the name across, since rsi does
    ; not survive a call and there is no frame.
    mov [rsp], rsi
    call dict_del_opt           ; -1 when it was never there -- err: the key is an attribute name, a str
    mov rsi, [rsp]
    test eax, eax
    jnz .ts_del_missing

.ts_wrote:
    ; Assigning a dunder after the class exists has to take effect, the way
    ; `C.__eq__ = f` does in CPython: the slot is installed at class creation
    ; from what the body defined, and nothing re-ran this.  Only a heaptype
    ; has slots to install; a static type's are in its table.
    mov rax, [rbx + PyTypeObject.tp_flags]
    test rax, TYPE_FLAG_HEAPTYPE
    jz .ts_done
    mov rdi, rbx
    call type_install_slots_tree

    ; And the __getattribute__ bit, which unlike a slot is inherited -- so
    ; this pushes the new answer down every subclass, not just this type.
    ; Without it `Base.__getattribute__ = f` would leave an already-built D
    ; saying "no override" and the hook would silently never run.
    mov rdi, rbx
    call type_refresh_attr_flags
.ts_done:

    xor eax, eax
    pop rcx
    pop rbx
    leave
    ret

.ts_del_missing:
    ; `del C.nosuch` succeeded silently while dict_set was storing a NULL over
    ; a key that was never there.  CPython raises, and so does the instance
    ; path next door.  rsi is the name, restored above.
    mov rdi, rbx                ; the type -- a pointer is its own Value
    extern set_no_attribute_store   ; a delete is a set, as far as the wording goes
    call set_no_attribute_store
.ts_restore_fail:
    mov rdi, rbx
    extern type_bump_version_tree
    call type_bump_version_tree
    jmp .ts_fail

.ts_rename:
    ; tp_name points into a PyStrObject's data, and the type owns a reference
    ; to that string -- user_type_dealloc recovers it the same way.  So a
    ; rename is: take the new one, point at its data, drop the previous one.
    mov rax, rdx
    test rax, rax
    jz .ts_rename_bad
    V_TEST_PTR rax, rcx
    ja .ts_rename_bad
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .ts_rename_bad
    mov rcx, [rbx + PyTypeObject.tp_flags]
    test rcx, TYPE_FLAG_HEAPTYPE
    jz .ts_rename_static
    push rax
    push rsi
    mov rdi, rax
    mov esi, 1
    extern type_check_str_utf8
    call type_check_str_utf8    ; err: checked below after pops
    pop rsi
    pop r8
    test rax, rax
    js .ts_fail
    mov rax, r8
    push rax
    push rsi
    CSTRING rdi, "object.__setattr__"
    mov rdx, rsi                ; "__name__" str
    mov rsi, rbx                ; class
    mov rcx, rax                ; new name str
    call audit_emit_cstr3       ; err: tested below after pops
    pop rsi
    pop r8                      ; saved new name str
    test rax, rax
    js .ts_fail
    mov rax, r8
    mov rdi, rax
    push rax
    call obj_incref
    pop rax
    lea rcx, [rax + PyStrObject.data]
    xchg [rbx + PyTypeObject.tp_name], rcx
    test rcx, rcx
    jz .ts_rename_done
    sub rcx, PyStrObject.data
    mov rdi, rcx
    call obj_decref
    mov rax, TYPE_FLAG_MODULE_IN_NAME
    test [rbx + PyTypeObject.tp_flags], rax
    jz .ts_rename_done
    not rax
    lock and [rbx + PyTypeObject.tp_flags], rax
    mov rdi, rbx
    extern type_name_module
    call type_name_module
.ts_rename_done:
    xor eax, eax
    pop rcx
    pop rbx
    leave
    ret
.ts_requalify:
    ; CPython refuses a non-str and refuses a delete.  Only heaptypes carry
    ; ht_qualname; mutable non-heaptypes cannot be renamed.
    mov rcx, [rbx + PyTypeObject.tp_flags]
    test rcx, TYPE_FLAG_HEAPTYPE
    jz .ts_rename_static
    mov rax, rdx
    test rax, rax
    jz .ts_requalify_del
    V_TEST_PTR rax, rcx
    ja .ts_requalify_bad
    mov rcx, [rax + PyObject.ob_type]
    lea rdi, [rel str_type]
    cmp rcx, rdi
    jne .ts_requalify_bad
    push rax
    push rsi
    CSTRING rdi, "object.__setattr__"
    mov rdx, rsi                ; "__qualname__" str
    mov rsi, rbx                ; class
    mov rcx, rax                ; new qualname str
    call audit_emit_cstr3       ; err: tested below after pops
    pop rsi
    pop r8
    test rax, rax
    js .ts_fail
    mov rax, r8
    mov rdi, rax
    push rax
    call obj_incref
    pop rax
    mov rcx, rax
    xchg [rbx + HT_QUALNAME], rcx
    test rcx, rcx
    jz .ts_rename_done
    mov rdi, rcx
    call obj_decref
    jmp .ts_rename_done

.ts_requalify_bad:
    ; "can only assign string to C.__qualname__, not 'int'" -- both halves are
    ; the caller's, so it is built the way the immutable-type refusal below is.
    ;
    ; The value goes on the machine stack, not into a callee-saved register:
    ; this function saves only rbx.
    push rdx
    push rdx                            ; and a pad, to keep rsp even
    TS_LEA r8, ts_errbuf
    xor ecx, ecx
    CSTRING r9, "can only assign string to "
    call ts_imm_append
    mov r9, [rbx + PyTypeObject.tp_name]
    call ts_imm_append
    CSTRING r9, ".__qualname__, not '"
    call ts_imm_append
    mov rdi, [rsp]
    push r8
    push rcx
    call value_type
    pop rcx
    pop r8
    xor r9d, r9d
    test rax, rax
    jz .ts_requalify_nameless
    mov r9, [rax + PyTypeObject.tp_name]
.ts_requalify_nameless:
    call ts_imm_append
    CSTRING r9, "'"
    call ts_imm_append
    mov byte [r8 + rcx], 0
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .ts_fail

.ts_requalify_del:
    ; CPython says "immutable type" here even for a class that is not one:
    ; type_setattro reaches its shared refusal before the two part company.
    TS_LEA r8, ts_errbuf
    xor ecx, ecx
    CSTRING r9, "cannot delete '__qualname__' attribute of immutable type '"
    call ts_imm_append
    mov r9, [rbx + PyTypeObject.tp_name]
    call ts_imm_append
    CSTRING r9, "'"
    call ts_imm_append
    mov byte [r8 + rcx], 0
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .ts_fail

.ts_immutable:
    ; "cannot set 'foo' attribute of immutable type 'str'".  Both halves are
    ; the caller's, so the message is built rather than named.  CPython says
    ; "set" for a delete too -- its check is ahead of the point where the two
    ; part company -- so this does not look at the value.
    mov rbx, rdi                        ; the type
    TS_LEA r8, ts_errbuf
    xor ecx, ecx
    CSTRING r9, "cannot set '"
    call ts_imm_append
    ; the attribute name
    xor r9d, r9d
    test rsi, rsi
    jz .ts_imm_after_name
    mov rax, [rsi + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rax, rdx
    jne .ts_imm_after_name
    lea r9, [rsi + PyStrObject.data]
.ts_imm_after_name:
    call ts_imm_append
    CSTRING r9, "' attribute of immutable type '"
    call ts_imm_append
    mov r9, [rbx + PyTypeObject.tp_name]
    call ts_imm_append
    CSTRING r9, "'"
    call ts_imm_append
    mov byte [r8 + rcx], 0
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .ts_fail

.ts_dict_readonly:
    FAIL exc_AttributeError_type, "attribute '__dict__' of 'type' objects is not writable", .ts_fail
.ts_del_type_params:
    TS_LEA r8, ts_errbuf
    xor ecx, ecx
    CSTRING r9, "cannot delete '__type_params__' attribute of immutable type '"
    call ts_imm_append
    mov r9, [rbx + PyTypeObject.tp_name]
    call ts_imm_append
    CSTRING r9, "'"
    call ts_imm_append
    mov byte [r8 + rcx], 0
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .ts_fail
.ts_del_doc:
    TS_LEA r8, ts_errbuf
    xor ecx, ecx
    CSTRING r9, "cannot delete '__doc__' attribute of immutable type '"
    call ts_imm_append
    mov r9, [rbx + PyTypeObject.tp_name]
    call ts_imm_append
    CSTRING r9, "'"
    call ts_imm_append
    mov byte [r8 + rcx], 0
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .ts_fail
.ts_rename_static:
    FAIL exc_TypeError_type, "cannot set __name__ of a built-in type", .ts_fail
.ts_rename_bad:
    SET_EXC exc_TypeError_type, "can only assign string to __name__"
.ts_fail:
    mov rax, -1
    mov rbx, [rbp - TS_RBX]
    leave
    ret
END_FUNC type_setattr

;; ============================================================================
;; ts_imm_append(r8 = buffer, rcx = length, r9 = NUL-terminated source or 0)
;;   -> rcx advanced past what was copied
;;
;; The one piece of string building type_setattr's refusal needs.  Everything
;; else it touches is caller-saved and it is on a path that ends in a raise,
;; so it keeps to r8/rcx/r9 and clobbers only rax.
;; ============================================================================
DEF_FUNC_LOCAL ts_imm_append
    test r9, r9
    jz .tia_done
.tia_loop:
    movzx eax, byte [r9]
    test al, al
    jz .tia_done
    cmp rcx, TS_IMM_BUFSZ - 2
    jae .tia_done
    mov [r8 + rcx], al
    inc rcx
    inc r9
    jmp .tia_loop
.tia_done:
    leave
    ret
END_FUNC ts_imm_append

; TGA_DROP_GETSET label -- rax is an owned Value from the type's own dict.  A
; getset there describes the type's INSTANCES, and the metatype's descriptor of
; the same name outranks it: release it and go to label.
%macro TGA_DROP_GETSET 1
    V_TEST_PTR rax, rcx
    ja %%keep
    mov rcx, rax
    GETSET_OF rcx, %%keep
    mov rdi, rax
    call obj_decref
    jmp %1
%%keep:
%endmacro

;; ============================================================================
;; type_getattr(PyTypeObject *self, PyObject *name) -> PyObject*
;; Look up an attribute on a type object itself (class variables).
;; Also handles __name__ (from tp_name) and __bases__.
;; rdi = type object, rsi = name (PyStrObject*)
;; Returns: owned reference to attribute value, or NULL
;; ============================================================================
extern tuple_new
TGA_ORIGIN   equ 8          ; the type the MRO walk started from
TGA_META     equ 16         ; its metatype, for the second walk
TGA_FROMMETA equ 24         ; where to report which walk answered, or 0
TGA_FALLBACK equ 32         ; 0 = none, 1 = empty __annotations__, 2 = empty __type_params__
TGA_MRO      equ 40         ; pinned owned tp_mro tuple during walk (or 0)
TGA_MRO_I    equ 48         ; current index in pinned tp_mro
TGA_NOHOOK   equ 56         ; 1 when direct slot fetch / object.__getattribute__ skip
TGA_TMP      equ 64         ; the lone base, across tuple_new
TGA_FRAME    equ 64         ; + 2 pushes = 80, 16-aligned
DEF_FUNC_BARE type_getattr
    xor edx, edx                ; no caller wants to know where it came from
    jmp type_getattr_meta
END_FUNC type_getattr

;; ============================================================================
;; type_getattr_meta(rdi = type, rsi = name, rdx = &from_metatype) -> Value
;;
;; The same lookup, reporting WHICH of the two MROs answered: the class's own,
;; or its metatype's.  It writes 1 through rdx for the metatype and 0 for the
;; class, and rdx may be 0.
;;
;; The caller that needs this is the descriptor protocol.  CPython does not
;; run a property's getter when the property was found in the class's own MRO
;; -- `C.prop` IS the property object, which is how `C.prop.__doc__ = ...` can
;; be written at all -- but it does run one found on the METATYPE, which is
;; what makes Enum.__members__ work.  Deciding that from "is the object a
;; class" gets the second case wrong, and until now this function had no way
;; to say which it was.
;; ============================================================================
DEF_FUNC type_getattr_meta, TGA_FRAME
    push rbx
    push r12

    mov [rbp - TGA_FROMMETA], rdx
    mov rbx, rsi                ; rbx = name
    mov r12, rdi                ; r12 = type (walks)
    mov [rbp - TGA_ORIGIN], rdi
    mov qword [rbp - TGA_FALLBACK], 0
    mov qword [rbp - TGA_NOHOOK], 0

    ; rdx == -1 is an internal direct slot fetch (type.__dict__['__mro__'] etc.):
    ; bypass metaclass __getattribute__, __getattr__, and data descriptors.
    cmp rdx, -1
    jne .tga_check_out
    mov qword [rbp - TGA_FROMMETA], 0
    mov qword [rbp - TGA_NOHOOK], 1
    jmp .tga_ladder
.tga_check_out:
    test rdx, rdx
    jz .tga_no_out
    mov qword [rdx], 0
.tga_no_out:

    ; Honor object.__getattribute__(cls, name) / super().__getattribute__(name)
    ; skip guard, otherwise invoke metaclass __getattribute__ when overridden.
    mov rax, [gs:ThreadState.instance_getattr_skip]
    cmp rax, rdi
    jne .tga_check_hook
    mov qword [gs:ThreadState.instance_getattr_skip], 0
    mov qword [rbp - TGA_NOHOOK], 1
    jmp .tga_check_meta_data
.tga_check_hook:
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN
    jnz .tga_meta_getattribute

.tga_check_meta_data:
    ; A DATA descriptor on the metatype outranks both the special-name ladder
    ; and the class's own MRO, matching CPython's type_getattro (e.g. a
    ; metaclass property named __module__ overrides the class dict).  Only a
    ; user metaclass can hold one not already covered by the ladder, so
    ; TYPE_FLAG_HEAP_DATA_DESCR gates this check to one load and test in the
    ; common case.
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAP_DATA_DESCR
    jnz .tga_meta_data
.tga_ladder:

    ; Every name the ladder below can match begins with "__", and there are
    ; twelve of them, each an ap_strcmp CALL made before any dict is touched.
    ; An ordinary attribute -- which is what `C.attr` almost always is --
    ; matched none of them and paid for all twelve: ap_strcmp was 17% of the
    ; case and type_getattr_meta another 12%.  Two byte compares now stand in
    ; front of the lot.  The second byte is read only when the first is an
    ; underscore, so an empty name reads its NUL terminator and stops.
    ;
    ; A dunder that gets this far still met an ap_strcmp per rung -- about
    ; twenty for `Enum.__members__` or `cls.__new__`.  Each rung is guarded by
    ; a compare of the name's byte length against its literal's, so a dunder
    ; makes one or two calls instead.
    cmp byte [rbx + PyStrObject.data], '_'
    jne .tga_walk
    cmp byte [rbx + PyStrObject.data + 1], '_'
    jne .tga_walk

    ; Check for __class__ (data descriptor on metatype: wins over class MRO
    ; and avoids returning object.__dict__['__class__'] unbound on a class).
    cmp qword [rbx + PyStrObject.ob_size], 9
    jne .tga_len1
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__class__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_class
.tga_len1:

    ; Check for __name__: compare name string data with "__name__"
    cmp qword [rbx + PyStrObject.ob_size], 8
    jne .tga_len_name
    lea rdi, [rbx + PyStrObject.data]
    lea rsi, [rel tga_name_str]
    call str_data_cmp
    test eax, eax
    jz .tga_return_name
.tga_len_name:

    ; A builtin type's __qualname__ is its __name__, and its __module__ is
    ; "builtins".  Neither existed, so `ValueError.__qualname__` was an
    ; AttributeError -- and CPython's traceback and warnings machinery reads
    ; both off an exception's type.  A heaptype sets them in its own dict,
    ; which the walk below finds first.
    cmp qword [rbx + PyStrObject.ob_size], 12
    jne .tga_len2
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__qualname__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_qualname
.tga_len2:

    cmp qword [rbx + PyStrObject.ob_size], 10
    jne .tga_len3
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__module__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_module
.tga_len3:

    cmp qword [rbx + PyStrObject.ob_size], 8
    jne .tga_len4
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__dict__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_dict
.tga_len4:

    cmp qword [rbx + PyStrObject.ob_size], 7
    jne .tga_len5
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__mro__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_mro
.tga_len5:

    cmp qword [rbx + PyStrObject.ob_size], 9
    jne .tga_len6
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__bases__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_bases
.tga_len6:

    cmp qword [rbx + PyStrObject.ob_size], 8
    jne .tga_len7
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__base__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_base
.tga_len7:

    ; The instance layout, as CPython reports it.  These are getsets on the
    ; metatype in CPython, so they are data descriptors and win over anything
    ; a class body puts under the same name -- hence the check here, ahead of
    ; the tp_dict walk, rather than after it.
    cmp qword [rbx + PyStrObject.ob_size], 13
    jne .tga_len8
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__basicsize__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_basicsize
.tga_len8:

    cmp qword [rbx + PyStrObject.ob_size], 12
    jne .tga_len9
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__itemsize__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_itemsize
.tga_len9:

    cmp qword [rbx + PyStrObject.ob_size], 14
    jne .tga_len10
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__dictoffset__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_dictoffset
.tga_len10:

    cmp qword [rbx + PyStrObject.ob_size], 17
    jne .tga_len11
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__weakrefoffset__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_weakrefoffset
.tga_len11:

    ; __flags__ is computed rather than read, but it is a data descriptor on
    ; the metatype in CPython for the same reason as the three above, so it
    ; has to be answered here too -- otherwise `type.__flags__` finds the
    ; getset in type's own dict and hands back the descriptor.
    cmp qword [rbx + PyStrObject.ob_size], 9
    jne .tga_len12
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__flags__"
    call str_data_cmp
    test eax, eax
    jz .tga_return_flags
.tga_len12:

    ; These two are answered from the class's OWN dict and nothing else, so
    ; they belong in front of the walk -- CPython answers both from a getset on
    ; `type`, and a data descriptor on the metatype wins over whatever the
    ; class inherits through its own MRO.  Asked at the END of the walk, as
    ; they were, `class Sub(Base): pass` reported BASE's annotations, and
    ; because the dict is handed out by reference
    ; `Sub.__annotations__['y'] = str` then wrote into Base's.
    cmp qword [rbx + PyStrObject.ob_size], 15
    jne .tga_len13
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__annotations__"
    call str_data_cmp
    test eax, eax
    jz .tga_annotations
.tga_len13:

    cmp qword [rbx + PyStrObject.ob_size], 19
    jne .tga_len14
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__abstractmethods__"
    call str_data_cmp
    test eax, eax
    jz .tga_abstractmethods
.tga_len14:

    cmp qword [rbx + PyStrObject.ob_size], 15
    jne .tga_len15
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__type_params__"
    call str_data_cmp
    test eax, eax
    jz .tga_type_params
.tga_len15:

    cmp qword [rbx + PyStrObject.ob_size], 18
    jne .tga_len16
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__text_signature__"
    call str_data_cmp
    test eax, eax
    jz .tga_text_sig
.tga_len16:

    cmp qword [rbx + PyStrObject.ob_size], 7
    jne .tga_len17
    lea rdi, [rbx + PyStrObject.data]
    CSTRING rsi, "__doc__"
    call str_data_cmp
    test eax, eax
    jz .tga_doc
.tga_len17:

    ; Pin an owned reference to tp_mro if present so __bases__ mutation during
    ; a custom key's __eq__ cannot switch or free the MRO mid-lookup.
.tga_walk:
    mov rax, [rbp - TGA_ORIGIN]
    mov rdi, [rax + PyTypeObject.tp_mro]
    test rdi, rdi
    jz .tga_walk_chain
    mov [rbp - TGA_MRO], rdi
    call obj_incref
    mov qword [rbp - TGA_MRO_I], 0
.tga_mro_loop:
    mov rax, [rbp - TGA_MRO]
    mov rcx, [rbp - TGA_MRO_I]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .tga_mro_miss
    inc qword [rbp - TGA_MRO_I]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov r12, [rdx + rcx*8]
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_mro_loop
    mov rsi, rbx
    call dict_get_mro
    test rax, rax
    jz .tga_mro_loop
    push rax
    sub rsp, 8
    mov rdi, [rbp - TGA_MRO]
    call obj_decref
    add rsp, 8
    pop rax
    jmp .tga_found
.tga_mro_miss:
    mov rdi, [rbp - TGA_MRO]
    call obj_decref
    jmp .tga_not_found

.tga_walk_chain:
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_next_base

    mov rsi, rbx
    call dict_get_mro               ; a Value; 0 is the only miss
    test rax, rax
    jnz .tga_found

.tga_next_base:
    MRO_NEXT r12, [rbp - TGA_ORIGIN]
    test r12, r12
    jnz .tga_walk_chain
    jmp .tga_not_found

.tga_return_dict:
    ; A class dict is exposed read-only, as CPython does: types.py takes
    ; MappingProxyType straight out of `type(type.__dict__)`, so the wrapper
    ; has to exist and be its own type.  A static type may have no tp_dict
    ; at all; give it an empty one rather than reporting no __dict__.
    mov r12, [rbp - TGA_ORIGIN]
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jnz .tga_have_tp_dict
    call dict_new
    mov [r12 + PyTypeObject.tp_dict], rax
    mov rdi, rax
.tga_have_tp_dict:
    extern mappingproxy_new
    call mappingproxy_new
    pop r12
    pop rbx
    leave
    ret

.tga_return_mro:
    mov rcx, [rbp - TGA_ORIGIN]
    mov rax, [rcx + PyTypeObject.tp_mro]
    test rax, rax
    jnz .tga_return_tuple
    ; A heaptype with tp_mro == 0 is mid-construction (inside custom mro()),
    ; where CPython reports cls.__mro__ as None.
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tga_ret_none
    jmp .tga_synth_mro
.tga_return_bases:
    mov rax, [rbp - TGA_ORIGIN]
    mov rax, [rax + PyTypeObject.tp_bases]
    test rax, rax
    jnz .tga_return_tuple
    ; A static type keeps no tuple; build one from tp_base.  Its chain ends at
    ; 0 rather than at object -- type_mro_next, type_mro_len and type_mro_fill
    ; each substitute the object that anchors the end, and this did not, so
    ; every builtin reported no bases at all while reporting a two-entry
    ; __mro__.  Nothing in the language notices until something walks
    ; __bases__ itself: functools._c3_mro(str) answered [str], _find_impl
    ; answered None, and singledispatch raised "'NoneType' object is not
    ; callable" on its first call, before anything had been registered.
    mov rcx, [rbp - TGA_ORIGIN]
    mov rcx, [rcx + PyTypeObject.tp_base]
    test rcx, rcx
    jnz .tga_bases_one
    ; object is the one type that really has no bases; everything else has it.
    lea rcx, [rel object_type]
    cmp rcx, [rbp - TGA_ORIGIN]
    je .tga_empty_tuple
.tga_bases_one:
    mov [rbp - TGA_TMP], rcx
    mov edi, 1
    call tuple_new
    mov rcx, [rbp - TGA_TMP]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx
    push rax
    mov rdi, rcx
    call obj_incref
    pop rax
    pop r12
    pop rbx
    leave
    ret

.tga_synth_mro:
    ; Likewise for __mro__: walk the base chain into a fresh tuple.
    mov rdi, [rbp - TGA_ORIGIN]
    extern type_mro_len
    call type_mro_len
    mov rdi, rax
    call tuple_new
    mov r12, rax
    mov rdi, [rbp - TGA_ORIGIN]
    mov rsi, [rax + PyTupleObject.ob_item]
    extern type_mro_fill
    call type_mro_fill
    ; The tuple owns a reference to each entry.
    mov rcx, [r12 + PyTupleObject.ob_item]
    xor edx, edx
.tga_mro_incref:
    cmp rdx, rax
    jge .tga_mro_done
    push rax
    push rdx
    push rcx
    mov rdi, [rcx + rdx*8]
    call obj_incref
    pop rcx
    pop rdx
    pop rax
    inc rdx
    jmp .tga_mro_incref
.tga_mro_done:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.tga_return_base:
    ; The one base a class's layout comes from.  `object.__base__` is None,
    ; and only object's is: a static type's tp_base is 0 and its base is
    ; object, the same substitution __bases__ makes above.
    mov rax, [rbp - TGA_ORIGIN]
    mov rax, [rax + PyTypeObject.tp_base]
    test rax, rax
    jnz .tga_return_object
    lea rax, [rel object_type]
    cmp rax, [rbp - TGA_ORIGIN]
    jne .tga_return_object
    LOAD_NONE rax
.tga_return_object:
    mov rdi, rax
    push rax
    call obj_incref
    pop rax
    pop r12
    pop rbx
    leave
    ret

.tga_empty_tuple:
    xor edi, edi
    call tuple_new
    pop r12
    pop rbx
    leave
    ret

.tga_return_tuple:
    mov rdi, rax
    push rax
    call obj_incref
    pop rax
    pop r12
    pop rbx
    leave
    ret

.tga_found:
    ; A hidden-on-class getset (decimal.Context.flags/.traps) raises
    ; AttributeError on a class access instead of answering itself.
    V_TEST_PTR rax, rcx
    ja .tga_found_ok
    mov rcx, [rax + PyObject.ob_type]
    extern getset_descr_type
    lea rdx, [rel getset_descr_type]
    cmp rcx, rdx
    jne .tga_found_ok
    test qword [rax + PyGetSetDescrObject.gs_flags], GS_HIDE_ON_CLASS
    jz .tga_found_ok
    mov rdi, rax
    call obj_decref
    lea rdi, [rel exc_AttributeError_type]
    mov rsi, [rax + PyGetSetDescrObject.gs_name]
    lea rsi, [rsi + PyStrObject.data]
    extern set_exception
    call set_exception
    pop r12
    pop rbx
    leave
    ret
.tga_found_ok:
    ; dict_get_mro already returns an owned Value.
    pop r12
    pop rbx
    leave
    ret

.tga_return_flags:
    mov rdi, r12
    extern type_cpython_flags
    call type_cpython_flags
    mov rdi, rax
    jmp .tga_return_layout_int

.tga_return_basicsize:
    mov rdi, [r12 + PyTypeObject.tp_basicsize]
    jmp .tga_return_layout_int

.tga_return_itemsize:
    mov rcx, [r12 + PyTypeObject.tp_flags]
    mov edi, 8
    test ecx, TYPE_FLAG_TUPLE_SUBCLASS
    jnz .tga_return_layout_int
    extern memoryview_type
    IS_TYPE r12, memoryview_type
    je .tga_return_layout_int
    mov edi, 1
    test ecx, TYPE_FLAG_BYTES_SUBCLASS
    jnz .tga_return_layout_int
    mov edi, 4
    test ecx, TYPE_FLAG_INT_SUBCLASS
    jnz .tga_return_layout_int
    extern bool_type
    IS_TYPE r12, bool_type
    je .tga_return_layout_int
    mov edi, 40
    test ecx, TYPE_FLAG_METATYPE
    jnz .tga_return_layout_int
    xor edi, edi
    jmp .tga_return_layout_int

.tga_return_dictoffset:
    mov rdi, [r12 + PyTypeObject.tp_dictoffset]
    jmp .tga_return_layout_int

.tga_return_weakrefoffset:
    ; Weakrefs live in a side table rather than an inline slot; report -1 when
    ; instances of this type are weak-referenceable and 0 otherwise.
    mov rdi, r12
    extern weakref_referenceable
    call weakref_referenceable
    xor edi, edi
    test eax, eax
    jz .tga_return_layout_int
    mov rdi, -1

.tga_return_layout_int:
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret

.tga_return_qualname:
    ; A class defined in Python records its own, which carries the enclosing
    ; scope -- "outer.<locals>.Local".  It lives in ht_qualname, past the type
    ; and only on a heaptype, because it is a getset on `type` in CPython and
    ; must not be visible in tp_dict or from an instance.  Only a builtin type
    ; falls through to __name__.
    test qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .tga_return_name
    mov rax, [r12 + HT_QUALNAME]
    test rax, rax
    jz .tga_return_name
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.tga_return_module:
    ; A class defined in Python records its own __module__ in its dict; only
    ; a builtin type falls through to the default below. Skip type_type itself
    ; whose tp_dict holds the __module__ getset descriptor for class objects.
    IS_TYPE r12, type_type
    je .tga_module_builtin
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_module_builtin
    mov rsi, rbx
    call dict_get_mro
    test rax, rax
    jz .tga_module_builtin
    TGA_DROP_GETSET .tga_module_builtin
    pop r12
    pop rbx
    leave
    ret

.tga_module_builtin:
    ; The dotted prefix of tp_name when there is one -- "_io.FileIO" is in
    ; module "_io" -- and "builtins" otherwise, as CPython has it.
    mov rsi, [r12 + PyTypeObject.tp_name]
    xor ecx, ecx
    xor r8d, r8d                ; the index just past the last dot, or 0
.tga_mod_scan:
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .tga_mod_done
    cmp al, '.'
    jne .tga_mod_next
    mov r8, rcx
.tga_mod_next:
    inc rcx
    jmp .tga_mod_scan
.tga_mod_done:
    test r8, r8
    jz .tga_mod_plain
    mov rdi, rsi
    mov rsi, r8
    extern str_new_heap
    call str_new_heap
    mov rdi, rax
    call str_intern_steal
    pop r12
    pop rbx
    leave
    ret

.tga_annotations:
    ; The class's OWN dict -- never the MRO's, which is what made
    ; `class Sub(Base): pass` report Base's -- then the METATYPE's, and only
    ; then the create-and-keep below.  Skipping the metatype walk was the
    ; other half of the same commit's mistake: a metaclass with annotations of
    ; its own supplies them to its instances, and
    ; `class Meta(type): registry: dict = {}` gave `C.__annotations__` as {}.
    ; Skip type_type itself: its tp_dict holds the getset descriptor.
    IS_TYPE r12, type_type
    je .tga_really_really_not_found
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_ann_try_meta
    mov rsi, rbx
    call dict_get_mro               ; a Value; 0 is the only miss
    test rax, rax
    jz .tga_ann_try_meta
    TGA_DROP_GETSET .tga_really_really_not_found
    jmp .tga_found
.tga_ann_try_meta:
    mov qword [rbp - TGA_FALLBACK], 1
    jmp .tga_meta_start

.tga_abstractmethods:
    ; Only a class's OWN dict answers __abstractmethods__, never type_type's
    ; getset descriptor and never inherited from a base class.
    IS_TYPE r12, type_type
    je .tga_really_really_not_found
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_really_really_not_found
    mov rsi, rbx
    call dict_get_mro
    test rax, rax
    jnz .tga_found
    jmp .tga_really_really_not_found

.tga_type_params:
    ; type.__type_params__ is () on CPython 3.12.9+ (skip type's own getset).
    IS_TYPE r12, type_type
    je .tga_empty_type_params
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_tp_try_meta
    mov rsi, rbx
    call dict_get_mro
    test rax, rax
    jnz .tga_found
.tga_tp_try_meta:
    mov qword [rbp - TGA_FALLBACK], 2
    jmp .tga_meta_start

.tga_empty_type_params:
    ; A class with no type parameters has an EMPTY tuple, not no attribute --
    ; typing and dataclasses both read it unguarded, and so does int's.
    extern empty_tuple_singleton
    lea rax, [rel empty_tuple_singleton]
    pop r12
    pop rbx
    leave
    ret

.tga_make_annotations:
    ; CPython creates the dict on first read and KEEPS it, so that
    ; `C.__annotations__['x'] = int` persists -- but only for a class that has
    ; a dict of its own to keep it in.  A static type answers AttributeError
    ; there and here.
    mov r12, [rbp - TGA_ORIGIN]
    test qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .tga_really_really_not_found
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_really_really_not_found
    push rdi
    push rdi
    call dict_new
    pop rdi
    pop rdi
    test rax, rax
    jz .tga_really_really_not_found
    push rax
    push rax
    mov rdx, rax
    mov rsi, rbx                ; the name, "__annotations__"
    call dict_set
    ERR_M1 .tga_ann_set_raised
    pop rax
    pop rax
    pop r12
    pop rbx
    leave
    ret
.tga_mod_plain:
    CSTRING rdi, "builtins"
    call str_intern_cstr
    pop r12
    pop rbx
    leave
    ret

.tga_return_class:
    mov rdi, r12
    call value_type
    test rax, rax
    jz .tga_really_not_found
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.tga_return_name:
    ; __name__ is the last dotted component of tp_name: CPython stores
    ; "types.GenericAlias" but reports "GenericAlias", keeping the qualified
    ; form for the repr.  A heaptype answers its whole name as an interned
    ; string so repeated lookups preserve identity (needed by inspect).
    mov rdi, [r12 + PyTypeObject.tp_name]
    mov rcx, [r12 + PyTypeObject.tp_flags]
    test rcx, TYPE_FLAG_HEAPTYPE
    jnz .tga_name_heap
    mov rsi, rdi
    xor ecx, ecx
.tga_name_scan:
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .tga_name_done
    cmp al, '.'
    jne .tga_name_next
    lea rdi, [rsi + rcx + 1]
.tga_name_next:
    inc rcx
    jmp .tga_name_scan
.tga_name_done:
    call str_from_cstr
    pop r12
    pop rbx
    leave
    ret
.tga_name_heap:
    mov rax, TYPE_FLAG_MODULE_IN_NAME
    test rcx, rax
    jz .tga_name_whole
    mov rdi, r12
    extern type_short_name
    call type_short_name
    mov rdi, rax
.tga_name_whole:
    extern str_intern_cstr
    call str_intern_cstr
    pop r12
    pop rbx
    leave
    ret

.tga_not_found:
    ; Then the metatype's own MRO.  Anything found from here on came from the
    ; metatype, which the caller may need to know.
    mov rax, [rbp - TGA_FROMMETA]
    test rax, rax
    jz .tga_meta_no_out
    mov qword [rax], 1
.tga_meta_no_out:
    ; A metaclass's methods are attributes of the classes it makes, bound to
    ; the class the way an ordinary class's methods bind to its instances --
    ; `ByteString.register` is ABCMeta's, two links up the metatype chain.
    ; Only a user metaclass is walked: the three builtin metatypes hold
    ; entries meant for `type` itself, and offering those on every class would
    ; shadow what a class inherits from object.
.tga_meta_start:
    mov r12, [rbp - TGA_ORIGIN]
    mov r12, [r12 + PyObject.ob_type]
    test r12, r12
    jz .tga_really_not_found
    IS_TYPE r12, type_type
    je .tga_really_not_found
    IS_TYPE r12, user_type_metatype
    je .tga_really_not_found
    extern exc_metatype
    lea rax, [rel exc_metatype]
    cmp r12, rax
    je .tga_really_not_found
    mov [rbp - TGA_META], r12

.tga_meta_walk:
    ; For __annotations__ / __type_params__ fallback walks, stop before
    ; type_type so we never return type_type's own getset_descriptor.
    cmp qword [rbp - TGA_FALLBACK], 0
    je .tga_meta_walk_check
    lea rax, [rel type_type]
    cmp r12, rax
    je .tga_really_not_found
.tga_meta_walk_check:
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_meta_next
    mov rsi, rbx
    call dict_get_mro
    test rax, rax
    jnz .tga_meta_found
.tga_meta_next:
    MRO_NEXT r12, [rbp - TGA_META]
    test r12, r12
    jnz .tga_meta_walk
    jmp .tga_really_not_found

.tga_meta_getattribute:
    ; Confirm metaclass __getattribute__ is not object's default.
    mov rdi, rax
    CSTRING rsi, "__getattribute__"
    extern dunder_lookup
    call dunder_lookup
    V_TEST_PTR rax, rdx
    ja .tga_mg_default
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jz .tga_mg_drop_call
    extern object_method_getattribute
    CMP_SYM qword [rax + PyBuiltinObject.func_ptr], object_method_getattribute
    jne .tga_mg_drop_call
    mov rdi, rax
    call obj_decref
.tga_mg_default:
    mov rdi, [rbp - TGA_ORIGIN]
    jmp .tga_check_meta_data
.tga_mg_drop_call:
    mov rdi, rax
    call obj_decref
    mov rdi, [rbp - TGA_ORIGIN]
    mov rsi, rbx
    CSTRING rdx, "__getattribute__"
    extern dunder_call_2
    call dunder_call_2          ; err: 0 checked below
    test rax, rax
    jz .tga_mg_raised
.tga_mg_final:
    mov rcx, [rbp - TGA_FROMMETA]
    test rcx, rcx
    jz .tga_ret_owned
    mov qword [rcx], 2          ; final value from custom hook: do not re-bind descriptors
    jmp .tga_ret_owned
.tga_mg_raised:
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .tga_mg_fail
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .tga_mg_fail
    mov rax, [rbp - TGA_ORIGIN]
    mov rdi, [rax + PyObject.ob_type]
    CSTRING rsi, "__getattr__"
    extern dunder_exists
    call dunder_exists
    test eax, eax
    jz .tga_mg_attr_err
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    mov qword [gs:ThreadState.attr_error_pending], 0
    test rdi, rdi
    jz .tga_mg_call_getattr
    call obj_decref
.tga_mg_call_getattr:
    mov rdi, [rbp - TGA_ORIGIN]
    mov rsi, rbx
    CSTRING rdx, "__getattr__"
    call dunder_call_2          ; err: 0 checked below
    test rax, rax
    jnz .tga_mg_final
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .tga_mg_fail
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .tga_mg_fail
.tga_mg_attr_err:
    mov qword [gs:ThreadState.attr_error_pending], 1
    mov rcx, [rbp - TGA_FROMMETA]
    test rcx, rcx
    jz .tga_mg_fail
    mov qword [rcx], -1
.tga_mg_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.tga_meta_data:
    mov rdi, rax
    mov rsi, rbx
    call type_meta_data_descr   ; OWNED descriptor, or 0
    test rax, rax
    jz .tga_ladder
    ; Only a data descriptor that also defines __get__ shadows the class's own
    ; dict on read; a set-only / delete-only descriptor falls through to the
    ; class MRO first (and is still found on the metatype if absent there).
    push rax
    sub rsp, 8
    mov rdi, rax
    call attr_is_get_data_descr
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jnz .tga_meta_data_wins
    mov rdi, rax
    call obj_decref
    jmp .tga_ladder
.tga_meta_data_wins:
    mov rcx, [rbp - TGA_FROMMETA]
    test rcx, rcx
    jz .tga_meta_data_found
    mov qword [rcx], 1          ; the caller runs its __get__
.tga_meta_data_found:
    mov [rbp - TGA_META], rax   ; owned ref
    push rax
    sub rsp, 8
    mov rdi, rax
    xor esi, esi
    extern builtin_should_bind
    call builtin_should_bind    ; err: no receiver given, nothing to refuse
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jz .tga_meta_data_plain
    mov rdi, rax
    mov rsi, [rbp - TGA_ORIGIN]
    push rax
    sub rsp, 8
    call method_new
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref             ; drop owned descriptor (method_new INCREF'd it)
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.tga_meta_data_plain:
    pop r12
    pop rbx
    leave
    ret
.tga_meta_found:
    V_TEST_PTR rax, rdx
    ja .tga_meta_plain
    ; A builtin binds too when it is a descriptor, as it does everywhere else
    ; a method is fetched.  type.__subclasses__ is one, and this walk is the
    ; ONLY road to it for a class whose metatype is a metaclass of its own --
    ; every ABC and every Enum -- so A.__subclasses__() came back unbound and
    ; answered "takes no arguments".  A module-level builtin stored on a
    ; metaclass is not a descriptor and is handed over as it stands.
    push rax
    sub rsp, 8
    mov rdi, rax
    xor esi, esi                   ; the receiver here is a CLASS, by design
    call builtin_should_bind     ; err: no receiver given, nothing to refuse
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jz .tga_meta_plain
.tga_meta_bind:
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rsi, [rbp - TGA_ORIGIN]
    call method_new
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref             ; drop owned ref from dict_get_mro
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.tga_meta_plain:
    ; Already owned from dict_get_mro
    pop r12
    pop rbx
    leave
    ret

.tga_really_not_found:
    ; __annotations__ and __type_params__ are checked in the ladder first (so
    ; a subclass does not inherit its base's value) and fall back here when
    ; absent to synthesize an empty default rather than raising AttributeError.
    cmp qword [rbp - TGA_FALLBACK], 1
    je .tga_make_annotations
    cmp qword [rbp - TGA_FALLBACK], 2
    je .tga_empty_type_params
    ; Fall back to metaclass __getattr__ when defined (unless bypassed by
    ; direct slot fetch or object.__getattribute__ skip).
    cmp qword [rbp - TGA_NOHOOK], 0
    jne .tga_really_really_not_found
    mov rax, [rbp - TGA_ORIGIN]
    mov rdi, [rax + PyObject.ob_type]
    test rdi, rdi
    jz .tga_really_really_not_found
    CSTRING rsi, "__getattr__"
    call dunder_exists
    test eax, eax
    jnz .tga_mg_call_getattr
.tga_really_really_not_found:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.tga_ann_set_raised:            ; the class's dict refused the new __annotations__
    pop rdi
    pop rax
    call obj_decref
    jmp .tga_really_really_not_found

.tga_text_sig:
    ; Heaptypes have __text_signature__ == None unless explicitly set in own dict.
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_ts_static
    ; Skip type_type's own getset descriptor when looking up on type itself
    IS_TYPE r12, type_type
    je .tga_ts_static
    mov rsi, rbx
    call dict_get_mro
    test rax, rax
    jz .tga_ts_static
    TGA_DROP_GETSET .tga_ts_static
    jmp .tga_ret_owned
.tga_ts_static:
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tga_ts_from_doc
    mov rdi, [r12 + PyTypeObject.tp_name]
    test rdi, rdi
    jz .tga_ret_none
    call type_doc_row_lookup
    test rax, rax
    jz .tga_ret_none
    mov rdi, [rax + BuiltinDoc.sig]
    test rdi, rdi
    jz .tga_ret_none
    call str_from_cstr_heap
    jmp .tga_ret_owned

.tga_ts_from_doc:
    ; Extract Clinic-style "(...)\n--\n" text signature from a heaptype's own
    ; __doc__ string, matching CPython's _PyType_GetTextSignatureFromInternalDoc.
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_ret_none
    mov rsi, [rel tya_names + 8 * 14]   ; "__doc__"
    test rsi, rsi
    jz .tga_ret_none
    call dict_get_mro
    test rax, rax
    jz .tga_ret_none
    V_TEST_PTR rax, rcx
    ja .tga_ts_doc_none
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .tga_ts_doc_drop
    ; Match CPython's find_signature: doc must start with "<short_tp_name>("
    ; and contain ")\n--\n\n".
    mov rsi, [r12 + PyTypeObject.tp_name]
    test rsi, rsi
    jz .tga_ts_doc_drop
    ; Find last '.' in tp_name so short name is after it.
    mov r8, rsi
.tga_ts_dot:
    movzx r10d, byte [r8]
    test r10b, r10b
    jz .tga_ts_dot_done
    cmp r10b, '.'
    jne .tga_ts_dot_next
    lea rsi, [r8 + 1]
.tga_ts_dot_next:
    inc r8
    jmp .tga_ts_dot
.tga_ts_dot_done:
    sub r8, rsi                         ; r8 = len(short_name)
    mov rcx, [rax + PyStrObject.ob_size]
    lea rdx, [rax + PyStrObject.data]
    cmp rcx, r8
    jbe .tga_ts_doc_drop                ; need at least short_name + '('
    xor r9d, r9d
.tga_ts_cmp:
    cmp r9, r8
    jge .tga_ts_cmp_ok
    movzx r10d, byte [rdx + r9]
    cmp r10b, [rsi + r9]
    jne .tga_ts_doc_drop
    inc r9
    jmp .tga_ts_cmp
.tga_ts_cmp_ok:
    cmp byte [rdx + r8], '('
    jne .tga_ts_doc_drop
    lea r8, [rdx + r8]                  ; r8 = pointer to '('
    inc r9                              ; scan starting right after '('
.tga_ts_scan:
    lea r11, [r9 + 5]                   ; need "\n--\n\n" (5 bytes)
    cmp r11, rcx
    ja .tga_ts_doc_drop
    cmp byte [rdx + r9], 10             ; '\n'
    jne .tga_ts_next
    cmp byte [rdx + r9 + 1], '-'
    jne .tga_ts_next
    cmp byte [rdx + r9 + 2], '-'
    jne .tga_ts_next
    cmp byte [rdx + r9 + 3], 10
    jne .tga_ts_next
    cmp byte [rdx + r9 + 4], 10
    je .tga_ts_found
.tga_ts_next:
    inc r9
    jmp .tga_ts_scan
.tga_ts_found:
    ; Verify char immediately before '\n' is ')'.
    lea r11, [rdx + r9]
    cmp r11, r8
    jbe .tga_ts_doc_drop
    cmp byte [r11 - 1], ')'
    jne .tga_ts_doc_drop
    sub r11, r8                         ; slice length = &doc[r9] - paren
    push rax
    sub rsp, 8
    mov rdi, r8
    mov rsi, r11
    call str_new_heap
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    jmp .tga_ret_owned
.tga_ts_doc_drop:
    mov rdi, rax
    call obj_decref
.tga_ts_doc_none:
    jmp .tga_ret_none

.tga_doc:
    ; Check own tp_dict first (except on type_type itself, whose tp_dict holds the getset).
    IS_TYPE r12, type_type
    je .tga_doc_static
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tga_doc_static
    mov rsi, rbx
    call dict_get_mro
    test rax, rax
    jz .tga_doc_static
    ; If a static type has a None placeholder for __doc__ in tp_dict, fall
    ; through to builtin_doc_lookup for its CPython docstring.
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tga_ret_owned
    LOAD_NONE rcx
    cmp rax, rcx
    jne .tga_doc_own
    mov rdi, rax
    call obj_decref
.tga_doc_static:
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tga_ret_none
    mov rdi, [r12 + PyTypeObject.tp_name]
    test rdi, rdi
    jz .tga_ret_none
    call type_doc_row_lookup
    test rax, rax
    jz .tga_ret_none
    mov rdi, [rax + BuiltinDoc.doc]
    test rdi, rdi
    jz .tga_ret_none
    call str_from_cstr_heap
    jmp .tga_ret_owned

.tga_doc_own:
    ; A static type's docstring comes before a __doc__ descriptor it keeps for
    ; its instances; with no docstring, the descriptor is the answer.
    V_TEST_PTR rax, rcx
    ja .tga_ret_owned
    mov rcx, rax
    GETSET_OF rcx, .tga_ret_owned
    mov [rbp - TGA_TMP], rax
    mov rdi, [r12 + PyTypeObject.tp_name]
    call type_doc_row_lookup
    test rax, rax
    jz .tga_doc_descr
    mov rdi, [rax + BuiltinDoc.doc]
    test rdi, rdi
    jz .tga_doc_descr
    call str_from_cstr_heap
    xchg rax, [rbp - TGA_TMP]
    mov rdi, rax
    call obj_decref
.tga_doc_descr:
    mov rax, [rbp - TGA_TMP]
    jmp .tga_ret_owned

.tga_ret_none:
    LOAD_NONE rax
    INCREF rax
.tga_ret_owned:
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_getattr_meta

;; ============================================================================
;; type_doc_row_lookup(rdi = tp_name cstr) -> rax = builtins_doc_table row* or 0
;; Looks up ("", tp_name) first, then retries with the short name after the
;; last '.' for dotted static types such as "types.GenericAlias".
;; ============================================================================
global type_doc_row_lookup
DEF_FUNC type_doc_row_lookup, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rsi, rdi
    CSTRING rdi, ""
    extern builtin_doc_lookup
    call builtin_doc_lookup
    test rax, rax
    jnz .tdrl_done
    mov rcx, rbx
    xor rdx, rdx
.tdrl_scan:
    movzx eax, byte [rcx]
    test al, al
    jz .tdrl_dot_done
    cmp al, '.'
    jne .tdrl_next
    lea rdx, [rcx + 1]
.tdrl_next:
    inc rcx
    jmp .tdrl_scan
.tdrl_dot_done:
    test rdx, rdx
    jz .tdrl_miss
    CSTRING rdi, ""
    mov rsi, rdx
    call builtin_doc_lookup
    jmp .tdrl_done
.tdrl_miss:
    xor eax, eax
.tdrl_done:
    pop rbx
    leave
    ret
END_FUNC type_doc_row_lookup

;; ============================================================================
;; type_method_or(rdi = Value *args, rsi = nargs) -> Value
;; type.__or__(self, other) -> UnionType or NotImplemented
;; Fails: 0
;; ============================================================================
global type_method_or
DEF_FUNC type_method_or
    cmp rsi, 2
    jne .tdo_arity
    mov rax, [rdi]
    mov rsi, [rdi + ARG1]
    mov rdi, rax
    extern union_type_or
    call union_type_or          ; err: NULL with no exc pending means NotImplemented
    test rax, rax
    jnz .tdo_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tdo_ret
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
.tdo_ret:
    leave
    ret
.tdo_arity:
    SET_EXC exc_TypeError_type, "descriptor '__or__' of 'type' object needs an argument"
    leave
    ret
END_FUNC type_method_or

;; ============================================================================
;; type_method_ror(rdi = Value *args, rsi = nargs) -> Value
;; type.__ror__(self, other) -> UnionType or NotImplemented
;; Fails: 0
;; ============================================================================
global type_method_ror
DEF_FUNC type_method_ror
    cmp rsi, 2
    jne .tdr_arity
    mov rax, [rdi + ARG1]
    mov rsi, [rdi]
    mov rdi, rax
    call union_type_or          ; err: NULL with no exc pending means NotImplemented
    test rax, rax
    jnz .tdr_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tdr_ret
    lea rax, [rel notimpl_singleton]
    INCREF rax
.tdr_ret:
    leave
    ret
.tdr_arity:
    SET_EXC exc_TypeError_type, "descriptor '__ror__' of 'type' object needs an argument"
    leave
    ret
END_FUNC type_method_ror

;; ============================================================================
;; type_method_setattr(rdi = Value *args, rsi = nargs) -> rax = None or 0
;; type.__setattr__(self, name, value)
;; Fails: 0
;; ============================================================================
global type_method_setattr
DEF_FUNC type_method_setattr
    cmp rsi, 3
    jne .tds_arity
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .tds_not_type
    mov rcx, [rax + PyObject.ob_type]
    test dword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .tds_not_type
    mov rsi, [rdi + ARG1]
    V_TEST_PTR rsi, rcx
    ja .tds_not_str
    mov rcx, [rsi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .tds_not_str
    mov rdx, [rdi + ARG2]
    mov rdi, rax
    call type_setattr
    ERR_M1 .tds_fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.tds_arity:
    SET_EXC exc_TypeError_type, "type.__setattr__() takes 3 arguments"
    jmp .tds_fail
.tds_not_type:
    SET_EXC exc_TypeError_type, "descriptor '__setattr__' for 'type' objects doesn't apply to this object"
    jmp .tds_fail
.tds_not_str:
    SET_EXC exc_TypeError_type, "attribute name must be string"
.tds_fail:
    RET_NULL
    leave
    ret
END_FUNC type_method_setattr

;; ============================================================================
;; type_method_delattr(rdi = Value *args, rsi = nargs) -> rax = None or 0
;; type.__delattr__(self, name)
;; Fails: 0
;; ============================================================================
global type_method_delattr
DEF_FUNC type_method_delattr
    cmp rsi, 2
    jne .tdd_arity
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .tdd_not_type
    mov rcx, [rax + PyObject.ob_type]
    test dword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .tdd_not_type
    mov rsi, [rdi + ARG1]
    V_TEST_PTR rsi, rcx
    ja .tdd_not_str
    mov rcx, [rsi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .tdd_not_str
    xor edx, edx
    mov rdi, rax
    call type_setattr
    ERR_M1 .tdd_fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.tdd_arity:
    SET_EXC exc_TypeError_type, "type.__delattr__() takes 2 arguments"
    jmp .tdd_fail
.tdd_not_type:
    SET_EXC exc_TypeError_type, "descriptor '__delattr__' for 'type' objects doesn't apply to this object"
    jmp .tdd_fail
.tdd_not_str:
    SET_EXC exc_TypeError_type, "attribute name must be string"
.tdd_fail:
    RET_NULL
    leave
    ret
END_FUNC type_method_delattr

;; ============================================================================
;; ts_meta_descr_set(rdi = a class, rsi = the name, rdx = the value Value, or
;;   0 to delete) -> eax = 1 when a data descriptor on the metatype took it,
;;   0 when there is none, rax = -1 when one took it and raised
;; Fails: -1
;;
;; A property's setter or deleter, or a descriptor's __set__ / __delete__,
;; called with the CLASS as the instance.
;; ============================================================================
TSM_CLS   equ 8
TSM_VAL   equ 16
TSM_DESC  equ 24
TSM_FRAME equ 32
DEF_FUNC_LOCAL ts_meta_descr_set, TSM_FRAME
    mov [rbp - TSM_CLS], rdi
    mov [rbp - TSM_VAL], rdx
    mov rdi, [rdi + PyObject.ob_type]
    call type_meta_data_descr
    test rax, rax
    jz .tsm_no
    mov [rbp - TSM_DESC], rax
    mov rcx, [rax + PyObject.ob_type]
    mov r8, [rcx + PyTypeObject.tp_descr_set]
    mov rdi, rax
    mov rsi, [rbp - TSM_CLS]
    mov rdx, [rbp - TSM_VAL]    ; 0 is delete
    call r8
    ERR_M1 .tsm_raised
    mov rdi, [rbp - TSM_DESC]
    call obj_decref
    mov eax, 1
    leave
    ret
.tsm_no:
    xor eax, eax
    leave
    ret
.tsm_raised:
    mov rdi, [rbp - TSM_DESC]
    call obj_decref
    mov rax, -1
    leave
    ret
END_FUNC ts_meta_descr_set

;; ============================================================================
;; type_meta_data_descr(rdi = a metatype, rsi = a name) -> rax = an OWNED
;;   data descriptor the metatype's MRO defines under that name, or 0
;; ============================================================================
TMD_DESCR equ 8
TMD_FRAME equ 16
DEF_FUNC_LOCAL type_meta_data_descr, TMD_FRAME
    extern type_lookup_cached
    call type_lookup_cached     ; rax = owned Value (or 0), rcx = the owner
    V_TEST_PTR rax, rdx
    ja .tmd_no
    mov [rbp - TMD_DESCR], rax
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .tmd_drop_no
    mov rdx, [rax + PyObject.ob_type]
    cmp qword [rdx + PyTypeObject.tp_descr_set], 0
    je .tmd_drop_no
    leave
    ret
.tmd_drop_no:
    mov rdi, [rbp - TMD_DESCR]
    call obj_decref
.tmd_no:
    xor eax, eax
    leave
    ret
END_FUNC type_meta_data_descr

section .rodata
tga_name_str:       db "__name__", 0

section .text
