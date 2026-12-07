; buildclass.asm - Building a class object
;
; type_from_parts and what it calls.  This is the far end of what
; `class C(B, metaclass=M): ...` compiles down to: buildclass_stmt.asm resolves
; the metaclass, runs __prepare__ and executes the body into the namespace it
; returns; buildclass_type.asm is `type`'s own methods, type.__new__ among
; them, which is how a metaclass arrives here; this builds the type; and
; buildclass_ns.asm holds the passes it then makes over that namespace.

%include "macros.inc"
%include "object.inc"

extern type_is_subtype
extern dict_copy_shallow
extern dict_type
extern dict_new
extern dict_get
extern dict_set
extern dict_get_mro
extern str_from_cstr_heap
extern obj_call_n
extern tuple_new
extern obj_incref
extern obj_decref
extern gc_alloc
extern gc_track
extern set_exception
extern str_type
extern instance_dealloc
extern instance_repr
extern instance_getattr
extern instance_setattr
extern type_call
extern user_type_metatype
extern staticmethod_type
extern classmethod_type
extern func_type
extern type_type
extern list_type
extern tuple_type
extern bytes_type
extern ap_strcmp
extern object_type

; New builtin function implementations (in builtins_extra.asm)
extern bytearray_type
extern memoryview_type

; Iterator builtins (in itertools.asm)

; Exception types
extern exc_TypeError_type

; --- moved to a sibling file by the split ---

; --- buildclass_ns.asm: the passes over the new class's namespace ---
extern type_apply_set_name
extern type_apply_hash_rule
extern type_wrap_implicit_classmethods

; Used for the __doc__ default.

section .text

;; ============================================================================
;; bc_fill_cell(rdi = the class namespace, rsi = a cstring name, rdx = a Value,
;;              rcx = the refusal to word when the name is not a cell)
;;   -> rax = 0
;; Fails: -1
;;
;; Fill the cell the compiler left under that name, then take the name back
;; out: both cells a class body can leave are plumbing rather than attributes,
;; and CPython's type_new deletes each after using it.  A missing name is the
;; ordinary case and does nothing.
;;
;; What is under the name need not be a cell: a metaclass can put anything
;; there, and CPython's own test_super puts None, 0, "" and object() there on
;; purpose.  This wrote the class straight into PyCellObject.ob_ref of
;; whatever it found -- into the None singleton, or through an int immediate
;; as if it were an address.
;; ============================================================================
BFC_DICT equ 8
BFC_NAME equ 16
BFC_VAL  equ 24
BFC_KEY  equ 32
BFC_MSG  equ 40
BFC_FOUND equ 48                ; what was under the name, across the release
BFC_FRAME equ 64                ; + 0 pushes, 16-aligned
DEF_FUNC_LOCAL bc_fill_cell, BFC_FRAME
    mov [rbp - BFC_DICT], rdi
    mov [rbp - BFC_NAME], rsi
    mov [rbp - BFC_VAL], rdx
    mov [rbp - BFC_MSG], rcx

    mov rdi, rsi
    call str_from_cstr_heap
    test rax, rax
    jz .bfc_out
    mov [rbp - BFC_KEY], rax
    mov rdi, [rbp - BFC_DICT]
    mov rsi, rax
    call dict_get               ; a Value; 0 is the miss
    ERR_DICT_GET .bfc_fail_key  ; a foreign key in the namespace refused the
                                ; comparison
    test rax, rax
    jz .bfc_drop_key

    ; It has to BE a cell.  CPython's type_new asks the same question and
    ; words the refusal the same way, naming the type it found instead.
    mov [rbp - BFC_FOUND], rax
    V_TEST_PTR rax, rcx
    ja .bfc_not_a_cell
    mov rcx, [rax + PyObject.ob_type]
    extern cell_type
    lea rdx, [rel cell_type]
    cmp rcx, rdx
    jne .bfc_not_a_cell

    mov rcx, [rbp - BFC_VAL]
    mov rdx, [rax + PyCellObject.ob_ref]
    mov [rax + PyCellObject.ob_ref], rcx  ; a pointer is its own Value
    push rdx
    sub rsp, 8
    mov rdi, rcx
    call obj_incref
    add rsp, 8
    pop rdi
    XDECREF_V rdi, rcx
    mov rdi, [rbp - BFC_DICT]
    mov rsi, [rbp - BFC_KEY]
    extern dict_del_opt
    call dict_del_opt         ; err: the key is a str built in this function
    mov rdi, [rbp - BFC_FOUND]
    DECREF_V rdi, rcx
.bfc_drop_key:
    mov rdi, [rbp - BFC_KEY]
    call obj_decref
.bfc_out:
    xor eax, eax
    leave
    ret

.bfc_not_a_cell:
    mov rdi, [rbp - BFC_KEY]
    call obj_decref
    mov rdi, [rbp - BFC_MSG]
    mov rsi, [rbp - BFC_FOUND]
    extern set_type_error_with_name
    call set_type_error_with_name
    mov rdi, [rbp - BFC_FOUND]
    DECREF_V rdi, rcx
    mov rax, -1
    leave
    ret

.bfc_fail_key:
    mov rdi, [rbp - BFC_KEY]
    call obj_decref
    mov rax, -1
    leave
    ret
END_FUNC bc_fill_cell

;; ============================================================================
;; type_from_parts(rdi = name str, rsi = bases tuple or NULL, rdx = namespace dict)
;;   -> rax = the new type object, one strong reference
;; Fails: 0
;;
;; The name and the bases are BORROWED: the class takes references of its own
;; to both.  The namespace is CONSUMED, whether a class comes back or not --
;; an exact dict is copied into tp_dict and released, anything else becomes
;; tp_dict as it stands -- so a caller hands over a reference and keeps none.
;;
;; A refusal gives back everything built so far.  Before the type object
;; exists that is the namespace; after, it is the type, which owns the rest.
;; A half-built class already has its MRO, and the first entry of that tuple
;; is the class -- a cycle a release alone cannot free -- so it is handed to
;; the collector on the way out, exactly as a finished class would have been.
;;
;; Shared heaptype construction for __build_class__ and three-argument type().
;;
;; The frame is built by hand, not by DEF_FUNC's size argument, so that the
;; body's [rbp - TFP_BASE] slot keeps meaning what it meant inside __build_class__.
;; ============================================================================
; Class keywords (`class C(B, tag="t")`) forwarded to __init_subclass__ inside
; type_from_parts.  Set around the call and cleared by it, matching the
; kw_names_pending convention (class_kwnames_pending / class_kwvalues_pending
; in ThreadState, src/include/threadstate.inc).
;
; Explicit metatype from `type.__new__(mcls, ...)` stamped onto the new class
; before descriptors' __set_name__ and __init_subclass__ run, so hooks see the
; real metatype (e.g. enum's cls.__members__).  Set around the call and cleared
; by it (class_metatype_pending in ThreadState).


;; ============================================================================
;; bc_solid_base(rdi = type) -> rax = the type its instance layout belongs to
;;
;; CPython's solid_base: walk down tp_base for as long as the type adds
;; nothing to its base's layout except the instance dict word.  What comes
;; back is the type that actually owns the shape of the instance -- `list` for
;; any number of plain subclasses of list, `object` for a plain class.
;;
;; The dict word is excluded deliberately, exactly as extra_ivars() excludes
;; it: every heaptype over a builtin adds one, and if that counted as a layout
;; of its own then no two of them could ever be combined.
;; ============================================================================
DEF_FUNC_LOCAL bc_solid_base
.sb_loop:
    mov rsi, [rdi + PyTypeObject.tp_base]
    test rsi, rsi
    jz .sb_done                     ; object itself, or a base-less builtin
    mov rax, [rdi + PyTypeObject.tp_basicsize]
    mov rcx, [rsi + PyTypeObject.tp_basicsize]

    mov rdx, [rdi + PyTypeObject.tp_dictoffset]
    test rdx, rdx
    jz .sb_compare                  ; no dict word to discount
    cmp qword [rsi + PyTypeObject.tp_dictoffset], 0
    jne .sb_compare                 ; the base already had one
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .sb_compare
    cmp rdx, rcx
    jb .sb_compare                  ; inside the base's own layout, not added
    lea r8, [rdx + 8]
    cmp r8, rax
    jne .sb_compare                 ; TP_DICT_AT_TAIL, or not the last word
    sub rax, 8

.sb_compare:
    cmp rax, rcx
    jne .sb_done                    ; it adds a layout of its own
    mov rdi, rsi
    jmp .sb_loop

.sb_done:
    mov rax, rdi
    leave
    ret
END_FUNC bc_solid_base

;; ============================================================================
;; bc_take_qualname(r12 = the new heaptype) -> rax = 0
;; Fails: -1
;;
;; Moves __qualname__ out of tp_dict and into ht_qualname, or defaults
;; ht_qualname to an owned reference to the type's initial name string when
;; the namespace did not specify one (matching CPython's type_new_set_ht_name).
;; Whether an explicit __qualname__ IS a str was settled by bc_check_qualname
;; before the type existed, so the only failure left is the lookup's own:
;; tp_dict is a copy of the caller's namespace, and a key in it that is not a
;; str can refuse to be compared with the name.
;; ============================================================================
BTQ_KEY   equ 8
BTQ_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL bc_take_qualname, BTQ_FRAME
    mov rdi, [r12 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .btq_done
    lea rdi, [rel bc_qualname_name]
    call str_from_cstr_heap
    test rax, rax
    jz .btq_done
    mov [rbp - BTQ_KEY], rax
    mov rdi, [r12 + PyTypeObject.tp_dict]
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .btq_fail_key
    test rax, rax
    jz .btq_release_key

    ; A str, and bc_check_qualname has already said so.
    V_TEST_PTR rax, rcx
    ja .btq_release_key
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .btq_release_val

    ; ht_qualname takes ownership of dict_get's ref directly
    mov [r12 + HT_QUALNAME], rax
    mov rdi, [r12 + PyTypeObject.tp_dict]
    mov rsi, [rbp - BTQ_KEY]
    call dict_del_opt         ; err: the key is a str built in this function
    jmp .btq_release_key
.btq_release_val:
    mov rdi, rax
    call obj_decref

.btq_release_key:
    mov rdi, [rbp - BTQ_KEY]
    call obj_decref
.btq_done:
    cmp qword [r12 + HT_QUALNAME], 0
    jne .btq_ret
    mov rdi, [r12 + PyTypeObject.tp_name]
    test rdi, rdi
    jz .btq_ret
    sub rdi, PyStrObject.data
    mov [r12 + HT_QUALNAME], rdi
    call obj_incref
.btq_ret:
    xor eax, eax
    leave
    ret

.btq_fail_key:
    mov rdi, [rbp - BTQ_KEY]
    call obj_decref
    mov rax, -1
    leave
    ret
END_FUNC bc_take_qualname

;; ============================================================================
;; bc_check_qualname(rdi = the class body namespace, or 0) -> rax = 0
;; Fails: -1
;;
;; "type __qualname__ must be a str, not int", which CPython's type_new says
;; before it builds anything.  Separate from the move above because it runs
;; BEFORE the type object exists, where a refusal has only the namespace to
;; give back.
;; ============================================================================
BCQ_KEY   equ 8
BCQ_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL bc_check_qualname, BCQ_FRAME
    test rdi, rdi
    jz .bcq_done
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    jne .bcq_done               ; a __prepare__ mapping: type_new does not look
    push rdi
    sub rsp, 8
    lea rdi, [rel bc_qualname_name]
    call str_from_cstr_heap
    add rsp, 8
    pop rdi
    test rax, rax
    jz .bcq_done
    mov [rbp - BCQ_KEY], rax
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .bcq_fail_key
    push rax
    sub rsp, 8
    mov rdi, [rbp - BCQ_KEY]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .bcq_done
    V_TEST_PTR rax, rcx
    ja .bcq_not_str
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .bcq_not_str
    mov rdi, rax
    call obj_decref
    jmp .bcq_done
.bcq_not_str:
    push rax
    sub rsp, 8
    mov rsi, rax
    lea rdi, [rel bc_qualname_not_str]
    call set_type_error_with_name
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx
    mov rax, -1
    leave
    ret
.bcq_done:
    xor eax, eax
    leave
    ret
.bcq_fail_key:
    mov rdi, [rbp - BCQ_KEY]
    call obj_decref
    mov rax, -1
    leave
    ret
END_FUNC bc_check_qualname

section .rodata
bc_qualname_name:    db "__qualname__", 0
bc_qualname_not_str: db "type __qualname__ must be a str, not ", 1, 0
section .text


;; ============================================================================
;; type_check_str_utf8(rdi = PyStrObject*, esi = check_nul) -> rax = 0, or -1
;; Fails: -1
;; Validates strict UTF-8 (rejecting surrogates with UnicodeEncodeError) and,
;; when check_nul != 0, rejects embedded NUL bytes with ValueError.
;; ============================================================================
TCSU_STR   equ 8
TCSU_NUL   equ 16
TCSU_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
global type_check_str_utf8
DEF_FUNC type_check_str_utf8, TCSU_FRAME
    mov [rbp - TCSU_STR], rdi
    mov [rbp - TCSU_NUL], rsi
    mov rcx, [rdi + PyStrObject.ob_size]
    cmp rcx, [rdi + PyStrObject.ob_length]
    je .tcsu_check_nul
    add rdi, PyStrObject.data
    mov al, 0xed
.tcsu_scan:
    test rcx, rcx
    jz .tcsu_check_nul
    repne scasb
    jne .tcsu_check_nul
    test rcx, rcx
    jz .tcsu_check_nul
    mov dl, [rdi]
    and dl, 0xe0
    cmp dl, 0xa0
    jne .tcsu_scan
    lea rdi, [rbp - TCSU_STR]
    mov esi, 1
    extern str_method_encode
    call str_method_encode
    ERR_NULL .tcsu_fail
    mov rdi, rax
    call obj_decref
.tcsu_check_nul:
    cmp qword [rbp - TCSU_NUL], 0
    je .tcsu_ok
    mov rdi, [rbp - TCSU_STR]
    mov rsi, [rdi + PyStrObject.ob_size]
    add rdi, PyStrObject.data
    xor edx, edx
    extern ap_memchr
    call ap_memchr
    test rax, rax
    jnz .tcsu_nul
.tcsu_ok:
    xor eax, eax
    leave
    ret
.tcsu_nul:
    extern exc_ValueError_type
    SET_EXC exc_ValueError_type, "type name must not contain null characters"
.tcsu_fail:
    mov rax, -1
    leave
    ret
END_FUNC type_check_str_utf8

;; ============================================================================
;; bc_slot_is_dict_name(rdi = a slot-name str) -> eax = 1 when it is __dict__
;;
;; A str, and its callers are what guarantee that: this reads PyStrObject.data
;; off what it is handed, so a bytes or an int item would be compared as a
;; string.  bc_slots_validate refuses every non-str before anything below gets
;; to look at one.
;; ============================================================================
DEF_FUNC_LOCAL bc_slot_is_dict_name
    lea rsi, [rdi + PyStrObject.data]
    CSTRING rdi, "__dict__"
    xchg rdi, rsi
    call ap_strcmp
    test eax, eax
    jnz .bsidn_no
    mov eax, 1
    leave
    ret
.bsidn_no:
    xor eax, eax
    leave
    ret
END_FUNC bc_slot_is_dict_name

;; ============================================================================
;; bc_slot_is_weakref_name(rdi = a slot-name str) -> eax = 1 when __weakref__
;; ============================================================================
DEF_FUNC_LOCAL bc_slot_is_weakref_name
    lea rsi, [rdi + PyStrObject.data]
    CSTRING rdi, "__weakref__"
    xchg rdi, rsi
    call ap_strcmp
    test eax, eax
    jnz .bsiwn_no
    mov eax, 1
    leave
    ret
.bsiwn_no:
    xor eax, eax
    leave
    ret
END_FUNC bc_slot_is_weakref_name

;; ============================================================================
;; bc_slots_validate(rdi = slots sequence, rsi = nslots,
;;                   edx = bit0: base has dict, bit1: base has weakref)
;;   -> rax = bit0: '__dict__' requested, bit1: '__weakref__' requested
;; Fails: -1
;;
;; CPython's valid_identifier, plus type_new_slots_impl's special cases.
;; Every item must be a str and a valid identifier; '__dict__' and '__weakref__'
;; are rejected if duplicated or if a base already supplies one.
;; ============================================================================
BSV_N      equ 8
BSV_ITEMS  equ 16
BSV_I      equ 24
BSV_MAYNOT equ 32           ; bit0: base has dict, bit1: base has weakref
BSV_SEEN   equ 40           ; bit0: '__dict__' seen, bit1: '__weakref__' seen
BSV_S1    equ 56            ; spill slots, by nesting depth
BSV_FRAME equ 64            ; 48 + 8 slots + 8 pad, + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL bc_slots_validate, BSV_FRAME
    mov [rbp - BSV_N], rsi
    mov [rbp - BSV_MAYNOT], rdx
    mov qword [rbp - BSV_SEEN], 0
    mov rax, [rdi + PyTupleObject.ob_item]
    mov [rbp - BSV_ITEMS], rax
    mov qword [rbp - BSV_I], 0
.bsv_loop:
    mov rcx, [rbp - BSV_I]
    cmp rcx, [rbp - BSV_N]
    jge .bsv_done
    mov rax, [rbp - BSV_ITEMS]
    mov rdi, [rax + rcx*8]

    V_TEST_PTR rdi, rdx
    ja .bsv_not_str
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rdx, .bsv_not_str

    extern str_pred_impl
    mov [rbp - BSV_S1], rdi
    mov esi, 10                 ; the isidentifier predicate
    call str_pred_impl
    mov rdi, [rbp - BSV_S1]
    test eax, eax
    jz .bsv_not_identifier

    mov [rbp - BSV_S1], rdi
    call bc_slot_is_dict_name
    mov rdi, [rbp - BSV_S1]
    test eax, eax
    jz .bsv_check_weak
    test qword [rbp - BSV_MAYNOT], 1
    jnz .bsv_double_dict
    test qword [rbp - BSV_SEEN], 1
    jnz .bsv_double_dict
    or qword [rbp - BSV_SEEN], 1
    jmp .bsv_next
.bsv_check_weak:
    call bc_slot_is_weakref_name
    test eax, eax
    jz .bsv_next
    test qword [rbp - BSV_MAYNOT], 2
    jnz .bsv_double_weak
    test qword [rbp - BSV_SEEN], 2
    jnz .bsv_double_weak
    or qword [rbp - BSV_SEEN], 2
.bsv_next:
    inc qword [rbp - BSV_I]
    jmp .bsv_loop
.bsv_done:
    mov rax, [rbp - BSV_SEEN]
    leave
    ret

.bsv_not_str:
    mov rsi, rdi
    CSTRING rdi, `__slots__ items must be strings, not '\x01'`
    call set_type_error_with_name
    jmp .bsv_fail

.bsv_not_identifier:
    FAIL exc_TypeError_type, "__slots__ must be identifiers", .bsv_fail

.bsv_double_dict:
    SET_EXC exc_TypeError_type, "__dict__ slot disallowed: we already got one"
    jmp .bsv_fail
.bsv_double_weak:
    SET_EXC exc_TypeError_type, "__weakref__ slot disallowed: we already got one"
.bsv_fail:
    mov rax, -1
    leave
    ret
END_FUNC bc_slots_validate

;; ============================================================================
;; type_from_parts(rdi=name, rsi=bases_tuple_or_null, rdx=namespace_dict)
;;   -> rax = new PyTypeObject*, or 0 with an exception pending
;; ============================================================================
DEF_FUNC type_from_parts
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, TFP_SUB        ; the epilogue's `add rsp` must match this

TFP_BASE  equ 48            ; the layout base: the widest of the bases
TFP_BASES equ 56            ; the bases tuple, or NULL
TFP_FILLED equ 64           ; which of __module__ / __doc__ were filled in here
TFP_FILLED_MODULE equ 1
TFP_FILLED_DOC    equ 2
TFP_SLOTV equ 72            ; the tag of whatever __slots__ holds
TFP_SLOT1 equ 80            ; a one-tuple built for `__slots__ = 'name'`, owned
TFP_TAIL  equ 88            ; 1 when the slots go at the instance's TAIL
TFP_WANTDICT equ 96         ; 1 when __slots__ names '__dict__' itself
; Whether THIS class contributes the instance dict, and whether it contributes
; weak-referenceability -- the two questions that decide the __dict__ and
; __weakref__ entries.  Both are answered where TFP_BASE is in scope, because
; bc_base_has_dict reads it through the saved rbp.
TFP_ADDDICT equ 104
TFP_ADDWEAK equ 112
TFP_SLOTIDX equ 120
TFP_S1    equ 136           ; S1..S4: temporaries held across calls, by
TFP_S2    equ 144           ;   nesting depth, and the argument arrays built
TFP_S3    equ 152           ;   for calls (at ascending addresses)
TFP_S4    equ 160
TFP_SUB   equ 120           ; 5 pushes (40) + 120 = 160, 16-aligned
; Where rsp sits once the prologue is done: five pushes and TFP_SUB.  The error
; exits go back to it.
TFP_RSP   equ 40 + TFP_SUB
    mov r14, rdi                ; class name str
    mov r15, rdx                ; namespace dict, becomes tp_dict
    mov [rbp - TFP_BASES], rsi
    mov qword [rbp - TFP_SLOT1], 0
    mov qword [rbp - TFP_FILLED], 0
    mov qword [rbp - TFP_WANTDICT], 0

    ; Validate type name: reject UTF-8 surrogates (UnicodeEncodeError) and
    ; embedded NUL bytes (ValueError).
    mov rdi, r14
    mov esi, 1
    call type_check_str_utf8
    ERR_M1 .tfp_fail_ns

    ; tp_dict is a COPY of the namespace, never the namespace itself.  An exact
    ; dict uses dict_copy_shallow; a dict subclass (e.g. OrderedDict) copies
    ; via dict.update so overridden keys()/__getitem__ order is preserved.
    test r15, r15
    jz .tfp_ns_ready
    mov rax, [r15 + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    jne .tfp_ns_dict_sub
    mov rdi, r15
    call dict_copy_shallow
    test rax, rax
    jz .tfp_ns_ready            ; copy failed; keep the original
    mov rdi, r15                ; the caller's namespace, ours to release
    mov r15, rax
    call obj_decref
    jmp .tfp_ns_ready
.tfp_ns_dict_sub:
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .tfp_ns_ready
    call dict_new
    test rax, rax
    jz .tfp_ns_ready
    mov [rbp - TFP_S1], rax ; dst dict
    mov [rbp - TFP_S4], rax
    mov [rbp - TFP_S3], r15
    mov rcx, [gs:ThreadState.kw_names_pending]
    mov [rbp - TFP_S2], rcx
    mov qword [gs:ThreadState.kw_names_pending], 0
    lea rdi, [rbp - TFP_S4]
    mov esi, 2
    extern dict_method_update
    call dict_method_update     ; err: checked below after restoring kw_names
    mov rcx, [rbp - TFP_S2]
    mov [gs:ThreadState.kw_names_pending], rcx
    mov rbx, [rbp - TFP_S1] ; dst dict
    test rax, rax
    jz .tfp_ns_sub_fail
    mov rdi, rax
    call obj_decref             ; None from update()
    mov rdi, r15
    mov r15, rbx
    call obj_decref
    jmp .tfp_ns_ready
.tfp_ns_sub_fail:
    mov rdi, rbx
    call obj_decref
    jmp .tfp_fail_ns
.tfp_ns_ready:
    ; Validate initial __doc__ in namespace: surrogates raise UnicodeEncodeError.
    test r15, r15
    jz .tfp_doc_ok
    lea rdi, [rel bc_doc_name]
    call str_from_cstr_heap
    test rax, rax
    jz .tfp_doc_ok
    mov [rbp - TFP_S1], rax
    mov rdi, r15
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .tfp_doc_key_fail
    mov rbx, rax
    mov rdi, [rbp - TFP_S1]
    call obj_decref
    test rbx, rbx
    jz .tfp_doc_ok
    V_TEST_PTR rbx, rax
    ja .tfp_doc_ok
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .tfp_doc_drop
    mov rdi, rbx
    xor esi, esi
    call type_check_str_utf8    ; err: checked after releasing rbx
    mov [rbp - TFP_S1], rax
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - TFP_S1]
    ERR_M1 .tfp_fail_ns
    jmp .tfp_doc_ok
.tfp_doc_drop:
    mov rdi, rbx
    call obj_decref
    jmp .tfp_doc_ok
.tfp_doc_key_fail:
    mov rdi, [rbp - TFP_S1]
    call obj_decref
    jmp .tfp_fail_ns
.tfp_doc_ok:
    mov rsi, [rbp - TFP_BASES]  ; the scan below still reads it, and the calls
                                ; above are free to clobber a caller-saved reg

    ; The layout base is the widest base, not simply the first: `class
    ; C(Mixin, list)` has to be laid out as a list.  Ties go to the earlier
    ; base, which is what CPython's solid-base rule gives for the ordinary
    ; single-inheritance case -- except that a plain heaptype is only as wide
    ; as it is because it carries a __dict__, which is not a layout the way a
    ; builtin's inline value is.  float is 24 bytes and so is an ordinary
    ; heaptype, so `class MF(Mixin, float)` picked Mixin and the double had
    ; nowhere to live.  On a tie the static base wins.
    xor eax, eax                ; best base
    test rsi, rsi
    jz .tfp_base_done
    mov rcx, [rsi + PyTupleObject.ob_size]
    mov r8, [rsi + PyTupleObject.ob_item]
    xor r9, r9
    xor r10, r10                ; best basicsize
.tfp_base_scan:
    cmp r9, rcx
    jge .tfp_base_done
    mov r11, [r8 + r9*8]
    test r11, r11
    jz .tfp_base_next
    mov rdx, [r11 + PyTypeObject.tp_basicsize]
    cmp rdx, r10
    ja .tfp_base_take
    jb .tfp_base_next
    ; Equal widths: take this one only if the incumbent is a heaptype and
    ; this is not.
    test rax, rax
    jz .tfp_base_next
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .tfp_base_next           ; the incumbent is already a builtin
    test qword [r11 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tfp_base_next
    ; ...and only when the heaptype's own layout is object's.  One that
    ; descends from a builtin of the same width already IS that layout:
    ; `class G(F, ValueError)` with F an OSError subclass has to stay an
    ; OSError -- picking ValueError lost OSError's constructor, and with it
    ; .errno and .strerror (ssl.SSLCertVerificationError is that shape).
    mov rdx, rax
.tfp_base_static_of:
    mov rdx, [rdx + PyTypeObject.tp_base]
    test rdx, rdx
    jz .tfp_base_tie_take
    test qword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tfp_base_static_of
    lea rdi, [rel object_type]
    cmp rdx, rdi
    jne .tfp_base_next          ; a real layout of its own: keep it
.tfp_base_tie_take:
    mov rdx, r10                ; the widths are equal
.tfp_base_take:
    mov r10, rdx
    mov rax, r11
.tfp_base_next:
    inc r9
    jmp .tfp_base_scan
.tfp_base_done:
    mov [rbp - TFP_BASE], rax   ; layout base, or NULL

    ; Reject non-subclassable bases (e.g. bool) here rather than only in
    ; __build_class__, so three-argument type(name, bases, ns) enforces the
    ; same rule.
    cmp qword [rbp - TFP_BASES], 0
    je .tfp_final_ok
    xor r9, r9
.tfp_final_scan:
    mov rcx, [rbp - TFP_BASES]
    cmp r9, [rcx + PyTupleObject.ob_size]
    jge .tfp_final_ok
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rcx, [rcx + r9*8]
    test rcx, rcx
    jz .tfp_final_next
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_FINAL
    jnz .tfp_final_base
.tfp_final_next:
    inc r9
    jmp .tfp_final_scan
.tfp_final_base:
    mov rdi, [rcx + PyTypeObject.tp_name]
    extern set_final_base
    call set_final_base
    jmp .tfp_fail_ns
.tfp_final_ok:

    ; Two bases whose layouts are unrelated cannot both be laid out in one
    ; instance.  `class C(MyList, MyDict)` was accepted here and laid out as
    ; whichever base was wider, after which the family flags were OR'd from
    ; both and instance_dealloc ran whichever storage arm it tested first.
    ; CPython answers "multiple bases have instance lay-out conflict", and the
    ; question it asks is about the solid bases: unless one is a subtype of
    ; the other, the two shapes cannot be nested.
    ;
    ; rbx, r12 and r13 are free here -- r12 does not become the new type until
    ; the allocation below, and nothing has claimed the other two.
    test rax, rax
    jz .tfp_layout_ok
    mov rdi, rax
    call bc_solid_base
    mov r13, rax                ; the layout base's solid base
    cmp qword [rbp - TFP_BASES], 0
    je .tfp_layout_ok
    xor ebx, ebx
.tfp_layout_scan:
    mov rcx, [rbp - TFP_BASES]
    cmp rbx, [rcx + PyTupleObject.ob_size]
    jge .tfp_layout_ok
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdi, [rcx + rbx*8]
    test rdi, rdi
    jz .tfp_layout_next
    call bc_solid_base
    mov r12, rax
    mov rdi, r13
    mov rsi, r12
    call type_is_subtype
    test eax, eax
    jnz .tfp_layout_next
    mov rdi, r12
    mov rsi, r13
    call type_is_subtype
    test eax, eax
    jz .tfp_layout_conflict
.tfp_layout_next:
    inc rbx
    jmp .tfp_layout_scan
.tfp_layout_conflict:
    FAIL exc_TypeError_type, "multiple bases have instance lay-out conflict", .tfp_fail_ns
.tfp_layout_ok:
    ; __qualname__ is checked HERE, before the type object exists, as
    ; CPython's type_new checks it: there is only the namespace to give back.
    mov rdi, r15
    call bc_check_qualname
    ERR_M1 .tfp_fail_ns
    mov rax, [rbp - TFP_BASE]
    mov rdx, r15                ; restore namespace (scan clobbered rdx)

    ; Allocate the type object (GC-tracked).  A heaptype gets two words past
    ; the table: the struct-sequence descriptor slot a derived class inherits
    ; the meaning of, and ht_qualname -- see object.inc.
    mov edi, HEAPTYPE_ALLOC_SIZE
    lea rsi, [rel user_type_metatype]
    call gc_alloc
    mov r12, rax            ; r12 = new type object (ob_ref_local=1, ob_type set)

    ; The class holds a REFERENCE to its metatype, not a borrowed pointer.
    ;
    ; For the two metatypes this tree ships that is only bookkeeping -- they
    ; are static and outlive everything.  A metaclass written in Python is an
    ; ordinary heap type that can be collected, and ob_type pointing at one
    ; without counting is a dangling pointer the moment the metaclass dies
    ; first.  user_type_dealloc gives it back and type_traverse reports the
    ; edge, so a metaclass cycle stays collectable.
    ;
    ; Counted here at allocation rather than after metatype resolution so any
    ; failure through .tfp_fail_type -> user_type_dealloc releases ob_type.
    mov rdi, [rax + PyObject.ob_type]
    call obj_incref

    ; Zero-fill the type object (skip the 24-byte PyObject header set by gc_alloc)
    lea rdi, [r12 + OBJ_HEADER_SIZE]
    xor eax, eax
    mov ecx, (HEAPTYPE_ALLOC_SIZE - OBJ_HEADER_SIZE) / 8
    rep stosq

    ; tp_name: point to class_name string's data area.  The reference that
    ; keeps those characters alive is taken with it, so that the type owns
    ; its name from the first moment it can be released.
    lea rax, [r14 + PyStrObject.data]
    mov [r12 + PyTypeObject.tp_name], rax
    mov rdi, r14
    call obj_incref

    ; Instance layout.  A heaptype embeds its base's layout and puts its own
    ; __dict__ immediately after it, so both numbers come from the base:
    ; tp_dictoffset is the base's basicsize, and tp_basicsize is that plus
    ; the dict word.  With no base that yields 16 and 24 -- exactly
    ; PyInstanceObject, which is where those constants came from.
    ;
    ; A variable-size base such as str keeps its data inline, so there is no
    ; fixed offset past the header for a dict.  It gets one at the tail
    ; instead, which is what TP_DICT_AT_TAIL means; bytes and __slots__ classes
    ; still get none.
    mov qword [r12 + PyTypeObject.tp_basicsize], PyInstanceObject_size
    mov qword [r12 + PyTypeObject.tp_dictoffset], PyInstanceObject.inst_dict
    mov rax, [rbp - TFP_BASE]               ; base class
    test rax, rax
    jz .bc_layout_done
    ; Tail slots are inherited whether or not this class declares any of its
    ; own: they are part of the instance's size, and a subclass that reserved
    ; none of them would allocate short and let its base's slots write past
    ; the end.  The __slots__ code below adds to this.
    mov rcx, [rax + PyTypeObject.tp_tailslots]
    mov [r12 + PyTypeObject.tp_tailslots], rcx
    ; If the base already has a dict slot -- another heaptype, an int
    ; subclass, or an EXCEPTION, whose exc_dict is one -- share it rather than
    ; adding a second one, which would collide with whatever the base put
    ; there.
    mov rcx, [rax + PyTypeObject.tp_dictoffset]
    test rcx, rcx
    jnz .bc_layout_inherit

    mov rcx, [rax + PyTypeObject.tp_flags]
    test rcx, TYPE_FLAG_STR_SUBCLASS
    jnz .bc_layout_no_dict
    test rcx, TYPE_FLAG_INT_SUBCLASS
    jnz .bc_layout_done             ; int subclasses wrap rather than embed

    ; bytes keeps its data inline exactly as str does, so its subclasses get
    ; the same tail dict.  Putting one at the base's basicsize instead landed
    ; it *inside* the data: `B(bytes)` with an attribute corrupted itself.
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .bc_layout_no_dict
    ; memoryview borrows its storage and gets no tail dict.  bytearray has a
    ; fixed-size header with an out-of-line buffer, so its dict goes past the
    ; header like any other builtin.
    lea rcx, [rel memoryview_type]
    cmp rax, rcx
    je .bc_layout_none

    ; A builtin base with a fixed-size header: the dict goes just past it.
    mov rcx, [rax + PyTypeObject.tp_basicsize]
    test rcx, rcx
    jz .bc_layout_done
    mov [r12 + PyTypeObject.tp_dictoffset], rcx
    add rcx, 8
    mov [r12 + PyTypeObject.tp_basicsize], rcx
    jmp .bc_layout_done

.bc_layout_inherit:
    mov [r12 + PyTypeObject.tp_dictoffset], rcx
    mov rcx, [rax + PyTypeObject.tp_basicsize]
    mov [r12 + PyTypeObject.tp_basicsize], rcx
    jmp .bc_layout_done

.bc_layout_none:
    ; The base's own header, and no dict at all: tp_basicsize still has to be
    ; the base's, or the dealloc slot walk reads a negative count.
    mov qword [r12 + PyTypeObject.tp_dictoffset], 0
    mov rcx, [rax + PyTypeObject.tp_basicsize]
    mov [r12 + PyTypeObject.tp_basicsize], rcx
    jmp .bc_layout_done

.bc_layout_no_dict:
    mov qword [r12 + PyTypeObject.tp_dictoffset], TP_DICT_AT_TAIL
    mov rcx, [rax + PyTypeObject.tp_basicsize]
    mov [r12 + PyTypeObject.tp_basicsize], rcx

.bc_layout_done:

    ; Wire instance methods
    lea rax, [rel instance_dealloc]
    mov [r12 + PyTypeObject.tp_dealloc], rax

    lea rax, [rel instance_repr]
    mov [r12 + PyTypeObject.tp_repr], rax

    extern instance_str
    lea rax, [rel instance_str]
    mov [r12 + PyTypeObject.tp_str], rax

    ; tp_call left NULL: calling the type goes through metatype.tp_call (type_call).
    ; Calling instances falls through to __call__ dunder dispatch.

    lea rax, [rel instance_getattr]
    mov [r12 + PyTypeObject.tp_getattr], rax

    lea rax, [rel instance_setattr]
    mov [r12 + PyTypeObject.tp_setattr], rax

    ; tp_flags = HEAPTYPE | HAVE_GC (enables dunder dispatch fallbacks + GC tracking)
    mov qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE | TYPE_FLAG_HAVE_GC

    ; Set tp_traverse and tp_clear for GC cycle detection
    extern instance_traverse
    extern instance_clear
    lea rax, [rel instance_traverse]
    mov [r12 + PyTypeObject.tp_traverse], rax
    lea rax, [rel instance_clear]
    mov [r12 + PyTypeObject.tp_clear], rax

    ; A layout base with a dealloc, traverse or clear of its OWN keeps it.
    ;
    ; The three above are the generic ones, right for an ordinary class.  A
    ; base that keeps raw fields past the instance header has to clean them
    ; up itself, and _io.FileIO does: fileio_dealloc closes the descriptor,
    ; releases the name and the mode, zeroes the raw words and only then
    ; chains to the generic dealloc.  Overwriting it meant a subclass never
    ; ran any of that -- `class F(_io.FileIO): pass` leaked a file descriptor
    ; per instance, and the collector walked the descriptor as a pointer.
    ;
    ; Inheriting is CPython's rule too: a subtype that adds no storage gets
    ; its base's tp_dealloc.  Nothing changes for an ordinary base, whose
    ; three slots are the generic ones already.
    call bc_inherit_lifecycle

    ; tp_dict = class_dict (ownership transferred from r15, no INCREF needed)
    mov [r12 + PyTypeObject.tp_dict], r15

    ; __qualname__ comes OUT of the dict and into ht_qualname, as CPython's
    ; type_new takes it out.  It is a getset on `type` there, so
    ; `'__qualname__' in C.__dict__` is False and an instance of C cannot see
    ; it; here it sat in tp_dict, so every instance of every class answered
    ; its class's -- and vars(C) had an entry CPython's does not.
    call bc_take_qualname
    ERR_M1 .tfp_fail_type

    ; Fill and remove __classcell__ and __classdictcell__ BEFORE __slots__ and
    ; MRO computation so custom mro() methods see __class__ and a class can
    ; also declare __slots__ = ["__classcell__"].
    mov rdi, r15
    lea rsi, [rel bc_classcell_name]
    mov rdx, r12
    lea rcx, [rel bc_classcell_bad]
    call bc_fill_cell
    ERR_M1 .tfp_fail_type
    mov rdi, r15
    lea rsi, [rel bc_classdictcell_name]
    mov rdx, r15
    lea rcx, [rel bc_classdictcell_bad]
    call bc_fill_cell
    ERR_M1 .tfp_fail_type

    ; __new__ is an implicit staticmethod.  Without the wrapper, looking it up
    ; through the class or through super() binds it like an ordinary method
    ; and prepends the instance, so `super().__new__(cls, *args)` arrived one
    ; argument too long -- which is exactly how every metaclass in the stdlib
    ; calls it.
    lea rdi, [rel bc_new_name]
    call str_from_cstr_heap
    mov [rbp - TFP_S1], rax
    mov rdi, r15
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .tfp_fail_type_key
    mov rbx, rax                ; the current __new__, as a Value
    V_TEST_PTR rbx, rax
    ja .tfp_new_done
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel func_type]
    cmp rax, rcx
    jne .tfp_new_drop_done
    mov [rbp - TFP_S3], rbx
    extern staticmethod_construct
    lea rdi, [rel staticmethod_type]
    lea rsi, [rbp - TFP_S3]
    mov edx, 1
    call staticmethod_construct ; err: rax is tested once the old func is released
    mov [rbp - TFP_S2], rax
    mov rdi, rbx
    call obj_decref             ; drop owned func from dict_get
    mov rax, [rbp - TFP_S2]
    test rax, rax
    jz .tfp_new_done
    mov rbx, rax
    mov rdi, r15
    mov rsi, [rbp - TFP_S1]              ; the "__new__" key
    mov rdx, rbx
    call dict_set
    ERR_M1 .tfp_fail_type_key_rbx
    mov rdi, rbx
    call obj_decref             ; the dict holds it now
    jmp .tfp_new_done
.tfp_new_drop_done:
    mov rdi, rbx
    call obj_decref
.tfp_new_done:
    mov rdi, [rbp - TFP_S1]
    call obj_decref             ; the key

    ; A class statement's body sets __module__ itself; three-argument type()
    ; hands over a bare namespace, and without __module__ the repr comes out
    ; unqualified.  Fill it from the running frame's __name__, as CPython does.
    lea rdi, [rel bc_module_name]
    call str_from_cstr_heap
    mov [rbp - TFP_S1], rax
    mov rdi, r15
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .tfp_fail_type_key
    test rax, rax               ; dict_get answers with an owned Value; 0 is the miss
    jz .bc_fill_module
    DECREF_V rax, rcx
    jmp .bc_have_module
.bc_fill_module:
    mov rcx, [gs:ThreadState.eval_saved_r12]
    test rcx, rcx
    jz .bc_have_module
    mov rcx, [rcx + PyFrame.globals]
    test rcx, rcx
    jz .bc_have_module
    lea rdi, [rel bc_dunder_name_name]
    call str_from_cstr_heap
    mov [rbp - TFP_S2], rax
    mov rdi, [gs:ThreadState.eval_saved_r12]
    mov rdi, [rdi + PyFrame.globals]
    mov rsi, rax
    call dict_get               ; the caller's globals: anyone's dict
    ERR_DICT_GET .tfp_fail_type_key2
    mov rdi, [rbp - TFP_S2]
    mov [rbp - TFP_S2], rax
    call obj_decref                 ; the "__name__" key
    mov rbx, [rbp - TFP_S2] ; owned Value from globals["__name__"]
    test rbx, rbx
    jz .bc_have_module
    mov rdi, r15
    mov rsi, [rbp - TFP_S1]                  ; the "__module__" key
    mov rdx, rbx
    call dict_set                   ; err: tested below after releasing rbx
    mov [rbp - TFP_S2], rax
    DECREF_V rbx, rcx
    mov rax, [rbp - TFP_S2]
    ERR_M1 .tfp_fail_type_key
    or qword [rbp - TFP_FILLED], TFP_FILLED_MODULE
.bc_have_module:
    mov rdi, [rbp - TFP_S1]
    call obj_decref

    ; __doc__ is in EVERY class's own dict, None when the body wrote no
    ; docstring -- type_dict_set_doc puts it there during PyType_Ready.  Without
    ; it the name was simply absent and the MRO walk answered with a BASE's
    ; docstring: `class D(W): pass` over a documented W had D.__doc__ == 'base
    ; doc' where CPython says None, and inspect.getdoc's own inheritance walk
    ; was therefore looking at an answer it had not chosen.
    ;
    ; Last of the fill-ins, which is where CPython puts it: type_dict_set_doc
    ; runs after add_getsets, so `class D: pass` lists __doc__ after the rest
    ; while a class with a docstring has it where the body put it.
    lea rdi, [rel bc_doc_name]
    call str_from_cstr_heap
    test rax, rax
    jz .bc_have_doc_key
    mov [rbp - TFP_S1], rax
    mov rdi, r15
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .tfp_fail_type_key
    test rax, rax               ; owned Value; 0 is the miss
    jz .bc_fill_doc
    DECREF_V rax, rcx
    jmp .bc_have_doc
.bc_fill_doc:
    mov rdi, r15
    mov rsi, [rbp - TFP_S1]
    LOAD_NONE rdx
    call dict_set
    ERR_M1 .tfp_fail_type_key
    or qword [rbp - TFP_FILLED], TFP_FILLED_DOC
.bc_have_doc:
    mov rdi, [rbp - TFP_S1]
    call obj_decref
.bc_have_doc_key:

    ; === Parse __slots__ from class_dict ===
    ; r12=type, r15=class_dict, [rbp - TFP_BASE]=base_class
    lea rdi, [rel bc_slots_name]
    call str_from_cstr_heap
    mov [rbp - TFP_S1], rax ; save __slots__ str
    mov rdi, r15                    ; class_dict
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .tfp_fail_type_key
    mov rdi, [rbp - TFP_S1] ; __slots__ str
    mov [rbp - TFP_S1], rax ; save dict_get Value
    call obj_decref                 ; DECREF __slots__ str
    mov rax, [rbp - TFP_S1] ; Value
    test rax, rax
    jz .bc_no_slots
    V_TEST_PTR rax, rdx
    ja .bc_slots_from_iter
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    je .bc_slots_own_seq
    lea rdx, [rel list_type]
    cmp rcx, rdx
    je .bc_slots_own_seq
    ; `__slots__ = 'name'` declares exactly one, and is the form a class with
    ; a single slot is usually written with.  Wrap it, so the loop below sees
    ; one shape; the wrapper is released at .bc_no_slots, which every exit
    ; from the slot code passes through.
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .bc_slots_from_iter
    mov [rbp - TFP_S1], rax
    mov edi, 1
    call tuple_new
    mov rcx, [rbp - TFP_S1] ; owned str from dict_get
    test rax, rax
    jz .bc_slots_drop_rcx
    mov [rbp - TFP_SLOT1], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx                  ; transfer owned ref into tuple
    jmp .bc_slots_tuple
.bc_slots_from_iter:
    ; Any other iterable (e.g. dict {'banana': 'doc'}, set, generator)
    ; converts to a tuple via tuple(slots), matching CPython's type_new.
    mov [rbp - TFP_S2], rax                  ; owned original __slots__ value & arg[0]
    lea rdi, [rel tuple_type]
    lea rsi, [rbp - TFP_S2]
    mov edx, 1
    extern tuple_type_call
    call tuple_type_call            ; err: checked after releasing original
    mov rcx, [rbp - TFP_S2]
    mov [rbp - TFP_S1], rax
    mov rdi, rcx
    DECREF_V rdi, rdx
    mov rax, [rbp - TFP_S1]
    ERR_NULL .tfp_fail_type
    mov [rbp - TFP_SLOT1], rax
    jmp .bc_slots_tuple
.bc_slots_drop_rcx:
    mov rdi, rcx
    call obj_decref
    jmp .bc_no_slots
.bc_slots_own_seq:
    mov [rbp - TFP_SLOT1], rax      ; owned tuple/list, released at .bc_no_slots or fail

    ; rax = slots list — get size and item pointers (same layout as tuple for ob_size/ob_item)
.bc_slots_tuple:
    ; rax = slots sequence (tuple or list, both have ob_size at same offset)
    ;
    ; The class DECLARED __slots__, whatever is in them and whether or not the
    ; instance dict survives it.  TYPE_FLAG_HAS_SLOTS below answers the other
    ; question -- "has no instance dict" -- and the two part company for a
    ; __slots__ naming '__dict__'.  weakref_referenceable needs this one.
    or qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_DECLARED_SLOTS
    mov rbx, rax                    ; rbx = slots sequence
    mov r13, [rbx + PyTupleObject.ob_size]  ; r13 = nslots (works for both)
    test r13, r13
    jnz .bc_have_slots
    ; __slots__ = () is still __slots__.  Skipping it here left the flag
    ; unset, so a class that declares it took arbitrary attributes -- which is
    ; the one thing the empty form exists to prevent.
    call bc_base_has_dict
    test eax, eax
    jnz .bc_no_slots
    or qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HAS_SLOTS
    call bc_drop_dict_word
    jmp .bc_no_slots
.bc_have_slots:
    mov qword [rbp - TFP_TAIL], 0

    ; Validate every slot item first (must be str identifier, no duplicate
    ; __dict__ / __weakref__ or conflict with base's dict / weakref).
    call bc_base_has_dict
    mov [rbp - TFP_S1], rax
    call bc_base_has_weakref
    mov rdx, [rbp - TFP_S1]
    test eax, eax
    jz .bc_sv_flags_ready
    or edx, 2
.bc_sv_flags_ready:
    mov rdi, rbx
    mov rsi, r13
    call bc_slots_validate
    ERR_M1 .tfp_fail_type
    mov [rbp - TFP_WANTDICT], rax

    ; Non-empty __slots__ is unsupported for subtypes of int, bytes, or tuple
    ; (checked after normalizing any iterable including str).
    mov rdi, [rbp - TFP_BASE]
    test rdi, rdi
    jz .bc_slots_base_ok
    call bc_solid_base
    mov rcx, rax
    lea rdx, [rel int_type]
    cmp rcx, rdx
    je .bc_slots_base_bad
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    je .bc_slots_base_bad
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .bc_slots_base_ok
.bc_slots_base_bad:
    lea rdi, [rel bc_slots_unsupported]
    mov rsi, rcx
    extern set_type_error_with_typename
    call set_type_error_with_typename
    jmp .tfp_fail_type
.bc_slots_base_ok:

    ; And none of them may already be a name the class body bound: the member
    ; descriptor would silently replace it.
    mov rdi, rbx
    mov rsi, r15
    mov rdx, r14
    mov rcx, [rbp - TFP_FILLED]
    extern type_slots_conflict
    call type_slots_conflict
    ERR_M1 .tfp_fail_type

    ; Count real member slots (excluding __dict__ and __weakref__).
    mov r8, r13
    mov rax, [rbp - TFP_WANTDICT]
    test rax, 1
    jz .bc_cnt_no_d
    dec r8
.bc_cnt_no_d:
    test rax, 2
    jz .bc_cnt_done
    dec r8
.bc_cnt_done:
    mov [rbp - TFP_SLOTIDX], r8     ; temporarily holds real slot count

    mov rax, [rbp - TFP_BASE]
    test rax, rax
    jz .bc_slots_not_tail
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bc_slots_not_tail
    mov qword [rbp - TFP_TAIL], 1
    mov [rbp - TFP_S1], rax
    test qword [rbp - TFP_WANTDICT], 1
    jnz .bc_tail_keep_dict_pop
    call bc_base_has_dict
    mov rcx, [rbp - TFP_S1]
    test eax, eax
    jnz .bc_tail_keep_dict
    jmp .bc_tail_no_dict
.bc_tail_keep_dict_pop:
    mov rcx, [rbp - TFP_S1]
    jmp .bc_tail_keep_dict
.bc_tail_no_dict:
    or qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HAS_SLOTS
    mov qword [r12 + PyTypeObject.tp_dictoffset], 0
.bc_tail_keep_dict:
    mov rax, rcx
    mov rdi, [rax + PyTypeObject.tp_tailslots]
    mov rcx, rdi
    add rcx, [rbp - TFP_SLOTIDX]
    mov [r12 + PyTypeObject.tp_tailslots], rcx
    neg rdi
    dec rdi
    jmp .bc_have_basic

.bc_slots_not_tail:
    test qword [rbp - TFP_WANTDICT], 1
    jnz .bc_slots_share_dict
    call bc_base_has_dict
    test eax, eax
    jnz .bc_slots_share_dict
    or qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HAS_SLOTS
    call bc_drop_dict_word
    mov rdi, [r12 + PyTypeObject.tp_basicsize]
    jmp .bc_slots_bump
.bc_slots_share_dict:
    mov rdi, [r12 + PyTypeObject.tp_basicsize]
.bc_slots_bump:
    mov rax, [rbp - TFP_SLOTIDX]
    shl rax, 3                      ; real_nslots * 8
    add rax, rdi                    ; + base_basicsize
    mov [r12 + PyTypeObject.tp_basicsize], rax
.bc_have_basic:
    ; Sort mangled slot names alphabetically (excluding __dict__ and __weakref__)
    ; so classes with the same slots in different orders get identical offsets.
    mov [rbp - TFP_S1], rdi ; save base_basicsize
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r14
    mov rcx, [rbp - TFP_SLOTIDX]
    extern type_sort_slots
    call type_sort_slots
    mov rbx, rax                    ; owned sorted tuple
    mov r13, [rbx + PyTupleObject.ob_size]
    ; Replace TFP_SLOT1 with the sorted tuple (dropping previous wrapper).
    mov rdi, [rbp - TFP_SLOT1]
    mov [rbp - TFP_SLOT1], rbx
    test rdi, rdi
    jz .bc_slot_sorted_ready
    call obj_decref
.bc_slot_sorted_ready:
    xor edx, edx                    ; i = 0

.bc_slot_loop:
    cmp rdx, r13                    ; i < real_nslots?
    jge .bc_slots_done

    mov [rbp - TFP_S2], rdx ; save i

    mov rax, [rbx + PyTupleObject.ob_item]
    mov rcx, [rax + rdx*8]          ; mangled slot name str (owned by rbx)

    cmp qword [rbp - TFP_TAIL], 0
    jne .bc_slot_tail_off
    mov rdi, [rbp - TFP_S1]              ; base_basicsize
    lea rdi, [rdi + rdx*8]          ; offset
    jmp .bc_slot_have_off
.bc_slot_tail_off:
    mov rdi, [rbp - TFP_S1]              ; -(1 + inherited tail slots)
    sub rdi, rdx                    ; ... one lower per real slot
.bc_slot_have_off:

    ; Create descriptor: member_descr_new(offset, name_str, owner)
    mov rsi, rcx                    ; name string
    mov [rbp - TFP_S3], rcx ; save name for dict_set
    INCREF rsi                      ; descriptor takes ownership
    mov rdx, r12                    ; the class, for the repr
    extern member_descr_new
    call member_descr_new           ; rax = new descriptor

    ; Add to class_dict: dict_set(dict, name, descriptor)
    mov rdi, r15                    ; class_dict
    mov rsi, [rbp - TFP_S3]                  ; name (key)
    mov rdx, rax                    ; descriptor (value)
    mov [rbp - TFP_S4], rax ; save descriptor for DECREF
    call dict_set
    ERR_M1 .tfp_fail_type_desc      ; descriptor held (name borrowed from rbx)

    mov rdi, [rbp - TFP_S4]
    call obj_decref                 ; drop our ref on descriptor
    mov rcx, [rbp - TFP_S3] ; discard borrowed name
    mov rdx, [rbp - TFP_S2] ; restore i
    inc rdx
    jmp .bc_slot_loop

.bc_slots_done:
    mov rdi, [rbp - TFP_S1] ; clean base_basicsize

.bc_no_slots:
    ; The wrapper built for a single-string __slots__, if there was one.  The
    ; descriptors hold their own references to the name.
    mov rdi, [rbp - TFP_SLOT1]
    test rdi, rdi
    jz .bc_slot1_done
    mov qword [rbp - TFP_SLOT1], 0
    call obj_decref
.bc_slot1_done:

    ; Look up "__init__" in class_dict for tp_init
    lea rdi, [rel bc_init_name]
    call str_from_cstr_heap
    mov [rbp - TFP_S1], rax ; save __init__ str obj

    mov rdi, r15            ; class_dict
    mov rsi, rax            ; "__init__" str
    call dict_get_mro       ; a slot being filled in from the type's own
                            ; namespace, which is what _PyType_Lookup is for
    mov rbx, rax            ; rbx = owned __init__ Value or NULL

    ; DECREF the "__init__" string
    mov rdi, [rbp - TFP_S1]
    call obj_decref

    ; Store tp_init (func ptr or 0; non-owning, kept alive by class_dict)
    mov rax, rbx
    V_TEST_PTR rax, rdx
    jbe .bc_init_ptr
    xor eax, eax
.bc_init_ptr:
    mov [r12 + PyTypeObject.tp_init], rax
    test rbx, rbx
    jz .bc_init_done
    DECREF_V rbx, rcx
.bc_init_done:

    ; Set tp_base: use explicit base class, or default to object_type
    mov rax, [rbp - TFP_BASE]
    test rax, rax
    jnz .bc_have_base
    lea rax, [rel object_type]
    mov [rbp - TFP_BASE], rax           ; update saved base for later use
.bc_have_base:
    mov [r12 + PyTypeObject.tp_base], rax
    mov rdi, rax
    call obj_incref

    ; tp_bases and tp_mro.  With these in place a lookup or a subclass test
    ; can see every base, not just the first.
    mov rax, [rbp - TFP_BASES]
    test rax, rax
    jz .bc_no_bases
    cmp qword [rax + PyTupleObject.ob_size], 0
    jne .bc_have_bases_tuple
.bc_no_bases:
    ; No explicit bases: the linearization is (C, object).  An *empty* tuple
    ; means the same thing as none at all and reaches here through
    ; `class C(metaclass=M)` and `type.__new__(M, n, (), d)`, which the NULL
    ; test alone missed -- those classes got an MRO of just [C], so they were
    ; not even instances of object.  It stays invisible until a merge needs
    ; the object at the end: enum's `StrEnum(str, ReprEnum)` linearised to
    ; [StrEnum, str, object, ReprEnum, Enum].
    mov edi, 1
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    lea rdx, [rel object_type]
    mov [rcx], rdx
    mov rdi, rdx
    mov [rbp - TFP_BASES], rax
    call obj_incref
    jmp .bc_bases_ready
.bc_have_bases_tuple:
    mov rdi, rax
    call obj_incref
.bc_bases_ready:
    mov rax, [rbp - TFP_BASES]
    mov [r12 + PyTypeObject.tp_bases], rax

    ; Stamp the explicit metatype BEFORE mro_internal so custom metaclass mro()
    ; hooks run during class creation (matching CPython's PyType_Ready).
    ; Clear class_metatype_pending immediately so nested classes inside mro()
    ; do not inherit the outer class's metaclass.
    mov rax, [gs:ThreadState.class_metatype_pending]
    test rax, rax
    jz .tfp_default_metatype
    mov [r12 + PyObject.ob_type], rax
    mov qword [gs:ThreadState.class_metatype_pending], 0
    mov rdi, rax
    call obj_incref
    lea rdi, [rel user_type_metatype]
    call obj_decref
.tfp_default_metatype:

    mov rdi, r12
    mov rsi, [rbp - TFP_BASES]
    extern mro_internal
    call mro_internal
    ERR_NULL .tfp_fail_type
    mov [r12 + PyTypeObject.tp_mro], rax

    ; Inherit the family bits from every base, not only the layout one: a
    ; `class C(Mixin, list)` is still a list subclass.  The container bits
    ; were defined and set on the base types but never inherited at all, so
    ; nothing downstream could tell a list subclass from any other class.
    mov rax, [rbp - TFP_BASES]
    mov rcx, [rax + PyTupleObject.ob_size]
    mov r8, [rax + PyTupleObject.ob_item]
    xor r9, r9
    xor r10, r10
.bc_flag_scan:
    cmp r9, rcx
    jge .bc_flags_done
    mov r11, [r8 + r9*8]
    test r11, r11
    jz .bc_flag_next
    or r10, [r11 + PyTypeObject.tp_flags]
.bc_flag_next:
    inc r9
    jmp .bc_flag_scan
.bc_flags_done:
    and r10, TYPE_FLAG_INT_SUBCLASS | TYPE_FLAG_STR_SUBCLASS | \
             TYPE_FLAG_LIST_SUBCLASS | TYPE_FLAG_TUPLE_SUBCLASS | \
             TYPE_FLAG_DICT_SUBCLASS | TYPE_FLAG_SET_SUBCLASS | \
             TYPE_FLAG_FLOAT_SUBCLASS | TYPE_FLAG_COMPLEX_SUBCLASS | \
             TYPE_FLAG_BYTEARRAY_SUBCLASS | TYPE_FLAG_BYTES_SUBCLASS | \
             TYPE_FLAG_OSERROR_SUBCLASS | TYPE_FLAG_ARRAY_SUBCLASS
    or [r12 + PyTypeObject.tp_flags], r10

    ; PEP 634: TYPE_FLAG_SEQUENCE and TYPE_FLAG_MAPPING are mutually exclusive
    ; and inherited from the first base in MRO order that carries either bit.
    mov rax, [r12 + PyTypeObject.tp_mro]
    mov rcx, [rax + PyTupleObject.ob_size]
    mov r8, [rax + PyTupleObject.ob_item]
    mov r10, TYPE_FLAG_SEQUENCE | TYPE_FLAG_MAPPING
    mov r9d, 1                          ; skip self at index 0
.bc_patma_scan:
    cmp r9, rcx
    jge .bc_patma_done
    mov r11, [r8 + r9*8]
    mov rdx, [r11 + PyTypeObject.tp_flags]
    and rdx, r10
    jnz .bc_patma_found
    inc r9
    jmp .bc_patma_scan
.bc_patma_found:
    or [r12 + PyTypeObject.tp_flags], rdx
.bc_patma_done:

    ; A class deriving from `type` is a metatype: its instances are classes,
    ; so it uses type's attribute slots.  Leaving instance_getattr/setattr
    ; wired made `cls.x = 1` inside a metaclass __new__ walk tp_dictoffset on
    ; a PyTypeObject and write through a bogus offset.
    mov rdi, [rbp - TFP_BASE]
    test rdi, rdi
    jz .bc_not_metatype
    lea rsi, [rel type_type]
    call type_is_subtype
    test eax, eax
    jz .bc_not_metatype
    extern type_getattr
    extern type_setattr
    lea rax, [rel type_getattr]
    mov [r12 + PyTypeObject.tp_getattr], rax
    lea rax, [rel type_setattr]
    mov [r12 + PyTypeObject.tp_setattr], rax
    mov qword [r12 + PyTypeObject.tp_dictoffset], 0
    mov qword [r12 + PyTypeObject.tp_basicsize], TYPE_OBJECT_SIZE
    ; Calling a metatype builds a class, so it needs type's tp_call, not the
    ; instance-constructing one a heaptype gets by default.
    lea rax, [rel type_call]
    mov [r12 + PyTypeObject.tp_call], rax
    ; And say so in a bit, so that "is this object a class?" is one test
    ; rather than a comparison against the two metatypes we happen to ship.
    or qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    ; `C | None` for a class C is the METATYPE's nb_or, so a metaclass of a
    ; user's own has to carry type's numeric slots -- without them, only
    ; classes made by the two metatypes this tree ships could form a union.
    extern type_number_methods
    lea rax, [rel type_number_methods]
    mov [r12 + PyTypeObject.tp_as_number], rax
    ; A metatype's INSTANCES are classes, so releasing one has to unregister
    ; it from its bases and free a type's fields -- not walk it as an ordinary
    ; instance.  The dealloc used is the object's TYPE's, and a class built by
    ; a metaclass of the user's own has that metaclass as its type, so the
    ; generic heaptype dealloc freed a class the wrong way: the block went
    ; back to the allocator with the GC's list and the base's subclass list
    ; still pointing into it.
    ;
    ; And walked and cleared as one too, or the collector cannot break the
    ; cycle a class makes with its own MRO tuple -- which is the only thing
    ; that ever frees one, since the tuple's first element is the class.  The
    ; generic heaptype traverse reports none of a type's four references, so
    ; such a class simply accumulated, in memory and in its bases'
    ; __subclasses__().
    extern user_type_dealloc
    extern type_traverse
    extern type_clear
    lea rax, [rel user_type_dealloc]
    mov [r12 + PyTypeObject.tp_dealloc], rax
    lea rax, [rel type_traverse]
    mov [r12 + PyTypeObject.tp_traverse], rax
    lea rax, [rel type_clear]
    mov [r12 + PyTypeObject.tp_clear], rax
.bc_not_metatype:

    ; If base is an exception type, inherit exception-compatible methods
    extern type_is_exc_subclass
    mov rdi, [rbp - TFP_BASE]
    call type_is_exc_subclass
    test eax, eax
    jz .bc_check_int_sub

    ; Exception subclass: override instance_* with exc_* methods.
    ;
    ; tp_repr and tp_str stay instance_repr / instance_str, for the reason
    ; the int arm below spells out: they look for the class's own __repr__ /
    ; __str__ first and fall back to the base's slot -- exc_repr / exc_str --
    ; when there is none.  Overwriting them meant an exception subclass that
    ; defined __str__ never had it called, which is every argparse error
    ; message: ArgumentError.__str__ builds the text, so they all came out as
    ; the args tuple.
    extern exc_dealloc
    lea rax, [rel exc_dealloc]
    mov [r12 + PyTypeObject.tp_dealloc], rax
    ; Exception getattr/setattr for custom attributes via exc_dict
    extern exc_getattr
    extern exc_setattr
    lea rax, [rel exc_getattr]
    mov [r12 + PyTypeObject.tp_getattr], rax
    lea rax, [rel exc_setattr]
    mov [r12 + PyTypeObject.tp_setattr], rax
    ; Wire exc traverse/clear for exception subclasses
    extern exc_traverse
    extern exc_clear_gc
    lea rax, [rel exc_traverse]
    mov [r12 + PyTypeObject.tp_traverse], rax
    lea rax, [rel exc_clear_gc]
    mov [r12 + PyTypeObject.tp_clear], rax

    ; A subclass of an exception GROUP is still a group, and the four slots
    ; above are the exception's, not the group's: they neither answer
    ; `.exceptions` nor release the tuple behind it.  `except*` splits a group
    ; by constructing one of the group's OWN type, so a subclass reaches all
    ; of them.
    extern exc_BaseExceptionGroup_type
    mov rdi, [rbp - TFP_BASE]
    lea rsi, [rel exc_BaseExceptionGroup_type]
    call type_is_subtype
    test eax, eax
    jz .bc_no_set_base
    extern eg_dealloc
    extern eg_getattr
    extern eg_traverse
    extern eg_clear
    lea rax, [rel eg_dealloc]
    mov [r12 + PyTypeObject.tp_dealloc], rax
    lea rax, [rel eg_getattr]
    mov [r12 + PyTypeObject.tp_getattr], rax
    lea rax, [rel eg_traverse]
    mov [r12 + PyTypeObject.tp_traverse], rax
    lea rax, [rel eg_clear]
    mov [r12 + PyTypeObject.tp_clear], rax
    jmp .bc_no_set_base

.bc_check_int_sub:
    ; Int subclass: inherit int-compatible repr/str and number methods
    mov rax, [r12 + PyTypeObject.tp_flags]
    test rax, TYPE_FLAG_INT_SUBCLASS
    jz .bc_check_builtin_sub
    ; tp_repr and tp_str stay instance_repr/instance_str.  They already find
    ; the class's own __repr__ first and fall back to the builtin base's slot
    ; when there is none -- which is how a list subclass prints as a list.
    ; Overwriting them with int's here meant an int subclass that defined
    ; __repr__ never had it called.
    extern int_type
    mov rdi, [rel int_type + PyTypeObject.tp_as_number]
    mov [r12 + PyTypeObject.tp_as_number], rdi
    mov rdi, [rel int_type + PyTypeObject.tp_richcompare]
    mov [r12 + PyTypeObject.tp_richcompare], rdi
    mov rdi, [rel int_type + PyTypeObject.tp_hash]
    mov [r12 + PyTypeObject.tp_hash], rdi
    jmp .bc_no_set_base

.bc_check_builtin_sub:
    ; Inherit the base's constructor (tp_new) where that is the whole story.
    mov rax, [rbp - TFP_BASE]              ; base class
    test rax, rax
    jz .bc_no_set_base

    ; ...but not for bytes, bytearray or memoryview: inheriting tp_new sends
    ; type_call straight to the base constructor and returns, so a subclass
    ; __init__ never ran.  They go through .normal_type_call, which asks the
    ; base to build the instance and then runs __init__ on it.
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .bc_container_sub
    lea rcx, [rel bytearray_type]
    cmp rax, rcx
    je .bc_container_sub
    extern array_type
    lea rcx, [rel array_type]
    cmp rax, rcx
    je .bc_container_sub
    lea rcx, [rel memoryview_type]
    cmp rax, rcx
    je .bc_container_sub
    ; ...nor for float and complex, for the same reason.  Inheriting the
    ; thunk sent type_call straight to it, and it built and returned a plain
    ; float or complex: the subclass name was lost and its __init__ never
    ; ran.  Both constructors now read the type they are handed, so the
    ; base_slot route in type_call gives them the subclass.
    extern float_type
    lea rcx, [rel float_type]
    cmp rax, rcx
    je .bc_container_sub
    extern complex_type
    lea rcx, [rel complex_type]
    cmp rax, rcx
    je .bc_container_sub

    ; Not for the container families.  Inheriting tp_new sends type_call
    ; straight to the base constructor, which returns a plain list (or
    ; tuple, dict, set) and never reaches __init__ -- so the subclass name
    ; was lost and its __init__ never ran.  Leaving tp_new NULL routes them
    ; through .normal_type_call, the same path an ordinary class takes.
    mov rcx, [r12 + PyTypeObject.tp_flags]
    test rcx, TYPE_FLAG_LIST_SUBCLASS | TYPE_FLAG_TUPLE_SUBCLASS | \
              TYPE_FLAG_DICT_SUBCLASS | TYPE_FLAG_SET_SUBCLASS | \
              TYPE_FLAG_STR_SUBCLASS
    jnz .bc_container_sub
    mov rdi, [rax + PyTypeObject.tp_new]
    test rdi, rdi
    jz .bc_no_set_base
    ; Don't inherit object_type_call or type_call
    extern object_type_call
    lea rcx, [rel object_type_call]
    cmp rdi, rcx
    je .bc_no_set_base
    lea rcx, [rel type_call]
    cmp rdi, rcx
    je .bc_static_type_call
    ; Inherit the constructor from the base (for bytearray, etc.)
    mov [r12 + PyTypeObject.tp_new], rdi

    ; A base that OWNS references -- property, staticmethod, classmethod, and
    ; static GC bases with tp_clear -- needs its fields released and traced,
    ; and its subclass is instance-shaped besides: it has a __dict__ and may
    ; have __slots__.  bytes, bytearray and memoryview have neither a
    ; tp_traverse nor a tp_clear, keep their data inline, and are what
    ; builtin_sub_dealloc was written for.
    mov rcx, [rax + PyTypeObject.tp_clear]
    test rcx, rcx
    jz .bc_sub_plain
.bc_static_clear_inherit:
    mov [r12 + PyTypeObject.tp_clear], rcx
    mov rcx, [rax + PyTypeObject.tp_traverse]
    mov [r12 + PyTypeObject.tp_traverse], rcx
    extern descr_sub_dealloc
    lea rcx, [rel descr_sub_dealloc]
    mov [r12 + PyTypeObject.tp_dealloc], rcx
    jmp .bc_container_sub

.bc_static_type_call:
    ; Static bases using type_call for __new__/__init__ (e.g. _pickle.Pickler,
    ; _elementtree.Element) keep type_call as tp_new but still need subclasses
    ; to inherit tp_clear/tp_traverse/descr_sub_dealloc and protocol slots.
    mov rcx, [rax + PyTypeObject.tp_clear]
    test rcx, rcx
    jnz .bc_static_clear_inherit
    jmp .bc_no_set_base

.bc_sub_plain:
    ; Use builtin_sub_dealloc instead of instance_dealloc
    ; (builtin subclasses don't have inst_dict at PyObject_size)
    extern builtin_sub_dealloc
    lea rax, [rel builtin_sub_dealloc]
    mov [r12 + PyTypeObject.tp_dealloc], rax

.bc_container_sub:
    ; Inherit the base's protocol slots (tp_as_number/sequence/mapping) so
    ; builtin container subclasses keep container operations.
    ; type_install_slots runs after this and overrides whichever ones the
    ; class defines for itself.
    mov rax, [rbp - TFP_BASE]              ; base class
    mov rcx, [rax + PyTypeObject.tp_as_number]
    mov [r12 + PyTypeObject.tp_as_number], rcx
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    mov [r12 + PyTypeObject.tp_as_sequence], rcx
    mov rcx, [rax + PyTypeObject.tp_as_mapping]
    mov [r12 + PyTypeObject.tp_as_mapping], rcx
    mov rcx, [rax + PyTypeObject.tp_as_buffer]
    mov [r12 + PyTypeObject.tp_as_buffer], rcx
    mov rcx, [rax + PyTypeObject.tp_hash]
    mov [r12 + PyTypeObject.tp_hash], rcx
    mov rcx, [rax + PyTypeObject.tp_richcompare]
    mov [r12 + PyTypeObject.tp_richcompare], rcx
    mov rcx, [rax + PyTypeObject.tp_iter]
    mov [r12 + PyTypeObject.tp_iter], rcx
    mov rcx, [rax + PyTypeObject.tp_iternext]
    mov [r12 + PyTypeObject.tp_iternext], rcx
    mov rcx, [rax + PyTypeObject.tp_descr_get]
    mov [r12 + PyTypeObject.tp_descr_get], rcx
    mov rcx, [rax + PyTypeObject.tp_descr_set]
    mov [r12 + PyTypeObject.tp_descr_set], rcx

    ; tp_call is what makes the base's INSTANCES callable, and a subclass of
    ; weakref.ref that did not inherit it could not be dereferenced -- which
    ; is weakref.KeyedRef, and WeakValueDictionary above it.  The two
    ; metatype constructors are excluded for the same reason tp_new excludes
    ; them: calling an instance of an ordinary class must not build a class.
    mov rcx, [rax + PyTypeObject.tp_call]
    test rcx, rcx
    jz .bc_no_set_base
    lea rdx, [rel object_type_call]
    cmp rcx, rdx
    je .bc_no_set_base
    lea rdx, [rel type_call]
    cmp rcx, rdx
    je .bc_no_set_base
    mov [r12 + PyTypeObject.tp_call], rcx

.bc_no_set_base:

    ; Populate tp_iter, tp_iternext, tp_hash, tp_call, tp_richcompare, and
    ; tp_as_* slots from the dunders defined on this type.
    extern type_install_slots
    mov rdi, r12
    call type_install_slots

    ; __hash__ is the one slot whose ABSENCE is meaningful.  Python's rule:
    ; a class that defines __eq__ and not __hash__ is unhashable, and
    ; `__hash__ = None` says so explicitly.  type_install_slots leaves the
    ; inherited slot in place for both -- it treats a None dunder as "no
    ; definition" -- so `{Eq(): 1}` succeeded and Eq.__hash__ is None was
    ; False.  CPython does this in type_new for exactly the same reason: it
    ; cannot be expressed as a slot wrapper.
    mov rdi, r12
    mov rsi, r15
    call type_apply_hash_rule
    ERR_M1 .tfp_fail_type

    ; Two names are implicitly classmethods, whatever the class body wrote.
    ; CPython wraps them in type_new; without it `Template.__init_subclass__()`
    ; -- which CPython's own string.py does at import -- called a plain
    ; function with no arguments, and `C[int]` never reached
    ; __class_getitem__ with the class.
    mov rdi, r12
    mov rsi, r15
    call type_wrap_implicit_classmethods
    ERR_M1 .tfp_fail_type

    ; Record it against each of its bases, so type.__subclasses__ can answer.
    ; Borrowed, and dropped again by user_type_dealloc, so the list only ever
    ; holds live classes -- which is what CPython's weak-referenced
    ; tp_subclasses amounts to.
    ;
    ; BEFORE any user code runs, for the same reason the metatype above is:
    ; __init_subclass__ can read Base.__subclasses__() and CPython's already
    ; lists the class being created.  It also has to be before anything that
    ; can cache against a base, or the class would sit outside the walk that
    ; invalidates such a cache with no way back in.  Only tp_bases is needed,
    ; and that has been set since the layout was decided.
    extern subclass_register
    mov rdi, r12
    call subclass_register

    ; __dict__ and __weakref__, the two entries type_new adds that this did not.
    ;
    ; CPython's rule is not "this class's instances have them", it is "THIS
    ; CLASS contributes them": type_new_descriptors sets tp_dictoffset and
    ; tp_weaklistoffset only for what the class itself adds, and
    ; type_new_set_slots picks the getset table off those two fields before
    ; PyType_Ready inherits anything.  So `class D(C): pass` over a plain C gets
    ; neither, `class S(Slotted): pass` gets both, an int subclass gets the
    ; dict and not the weakref -- int keeps its value inline and variable-sized
    ; -- and a metaclass gets neither.
    ;
    ; Asked HERE because the metatype branch above has had its say about
    ; tp_dictoffset, mro_compute has run (weakref_referenceable does a dunder
    ; lookup), and type_refresh_attr_flags below has not -- so the flag it sets
    ; is computed once, over the final dict.
    mov qword [rbp - TFP_ADDDICT], 0
    mov qword [rbp - TFP_ADDWEAK], 0

    ; Does this class contribute the instance dict?  Its instances have one
    ; (tp_dictoffset non-zero, and no __slots__ suppressing it) and the layout
    ; base did not already supply one.  bc_base_has_dict is called from here
    ; and nowhere else: it reads TFP_BASE out of this frame.
    cmp qword [r12 + PyTypeObject.tp_dictoffset], 0
    je .bc_layout_weak
    test qword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HAS_SLOTS
    jnz .bc_layout_weak
    call bc_base_has_dict
    test eax, eax
    jnz .bc_layout_weak
    mov qword [rbp - TFP_ADDDICT], 1

.bc_layout_weak:
    test qword [rbp - TFP_WANTDICT], 2
    jnz .bc_layout_adds_weak
    mov rdi, r12
    extern weakref_referenceable
    call weakref_referenceable
    test eax, eax
    jz .bc_layout_install
    call bc_base_has_weakref
    test eax, eax
    jnz .bc_layout_install      ; a base already had it
.bc_layout_adds_weak:
    mov qword [rbp - TFP_ADDWEAK], 1

.bc_layout_install:
    mov rdi, r12
    mov rsi, [rbp - TFP_ADDDICT]
    mov rdx, [rbp - TFP_ADDWEAK]
    call bc_layout_entries
    ERR_M1 .tfp_fail_type

    ; Does anything in this MRO define a __getattribute__ of its own?  Asked
    ; once, here, instead of on every attribute access.  tp_mro, tp_dict and
    ; tp_bases are all set by now, which is all it reads.
    extern type_refresh_attr_flags
    mov rdi, r12
    call type_refresh_attr_flags

    ; Call descriptors' __set_name__ BEFORE __init_subclass__, matching CPython's
    ; type_new_init order so __init_subclass__ sees the bound attribute names.
    mov rdi, r12
    mov rsi, r15
    call type_apply_set_name
    test eax, eax
    jz .tfp_fail_type

    ; Call __init_subclass__, resolved as `super(cls, cls).__init_subclass__`.
    ; Verify cls itself is present in cls.__mro__ (matching super(cls, cls)'s
    ; supercheck when a custom mro() omits cls).
    mov rax, [r12 + PyTypeObject.tp_mro]
    test rax, rax
    jz .bc_bad_mro_self
    mov rcx, [rax + PyTupleObject.ob_size]
    mov rdx, [rax + PyTupleObject.ob_item]
    xor r8d, r8d
.bc_chk_self_mro:
    cmp r8, rcx
    jge .bc_bad_mro_self
    cmp [rdx + r8*8], r12
    je .bc_self_in_mro
    inc r8
    jmp .bc_chk_self_mro
.bc_bad_mro_self:
    FAIL exc_TypeError_type, "super(type, obj): obj must be an instance or subtype of type", .tfp_fail_type
.bc_self_in_mro:
    extern dunder_lookup_after
    mov rdi, r12               ; the class being built
    CSTRING rsi, "__init_subclass__"
    call dunder_lookup_after
    test rax, rax               ; owned Value; 0 is the miss
    jz .bc_no_init_subclass

    ; object's own is a classmethod wrapper; unwrap it, keeping an owned ref.
    mov r8, rax
    V_TEST_PTR r8, rcx
    ja .bc_is_have_callable
    mov rcx, [r8 + PyObject.ob_type]
    lea rdx, [rel classmethod_type]
    cmp rcx, rdx
    je .bc_is_cm
    extern classmethod_descriptor_type
    lea rdx, [rel classmethod_descriptor_type]
    cmp rcx, rdx
    jne .bc_is_have_callable
.bc_is_cm:
    mov rax, [r8 + PyClassMethodObject.cm_callable]
    INCREF_V rax, rcx
    mov [rbp - TFP_S1], rax
    mov rdi, r8
    call obj_decref
    mov rax, [rbp - TFP_S1]
    test rax, rax
    jz .bc_no_init_subclass
.bc_is_have_callable:
    mov [rbp - TFP_S1], rax
    mov [rbp - TFP_S4], r12
    mov rdi, rax               ; callable
    lea rsi, [rbp - TFP_S4] ; args
    mov edx, 1                 ; nargs
    mov rcx, [gs:ThreadState.class_kwnames_pending]
    mov r8, [gs:ThreadState.class_kwvalues_pending]
    call bc_call_kw            ; err: checked below after releasing callable
    mov r8, rax
    mov rdi, [rbp - TFP_S1] ; owned callable
    mov [rbp - TFP_S1], r8
    DECREF_V rdi, rcx
    mov rax, [rbp - TFP_S1]
    ERR_NULL .tfp_fail_type
    mov rdi, rax
    call obj_decref

.bc_no_init_subclass:

    ; Track the type object in GC
    mov rdi, r12
    call gc_track

    ; Return the new type object
    mov rax, r12

    add rsp, TFP_SUB            ; must match the sub in the prologue
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tfp_fail_type_desc:
    ; dict_set refused a slot descriptor: release it; the name is borrowed.
    mov rdi, [rbp - TFP_S4]
    call obj_decref
    lea rsp, [rbp - TFP_RSP]
    jmp .tfp_fail_type

.tfp_fail_type_key_rbx:
    ; ... holding something in rbx as well, over the key.
    mov rdi, [rbp - TFP_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    jmp .tfp_fail_type

.tfp_fail_type_key2:
    ; ... from under TWO owned references on the machine stack.  Both are
    ; popped before either is released, so the release runs at the depth the
    ; body's own did.
    mov rdi, [rbp - TFP_S2]
    mov rbx, [rbp - TFP_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    jmp .tfp_fail_type

.tfp_fail_type_key:
    ; A lookup in the class's namespace failed -- it is a copy of the
    ; caller's, and a key in it that is not a str may refuse to be compared
    ; with a name -- from under the name the body pushed.
    mov rdi, [rbp - TFP_S1]
    call obj_decref

.tfp_fail_type:
    ; Refused with the type object already built.  It owns everything taken
    ; since -- the dict the namespace became, the name, the bases, the MRO --
    ; so releasing it is the whole of the cleanup, bar the one-tuple a bare
    ; `__slots__ = 'name'` was wrapped in.
    ;
    ; Track in GC first if not already tracked: its MRO, filled __classcell__,
    ; and member descriptors all reference the class, forming cycles that only
    ; the collector can free if construction fails after this point.
    lea rsp, [rbp - TFP_RSP]
    mov rdi, [rbp - TFP_SLOT1]
    test rdi, rdi
    jz .tfp_fail_slot1_done
    call obj_decref
.tfp_fail_slot1_done:
    mov rdi, r12
    call gc_track
    mov rdi, r12
    call obj_decref
    jmp .tfp_fail

.tfp_fail_ns:
    ; Refused before anything was built: the namespace is all there is.
    lea rsp, [rbp - TFP_RSP]
    test r15, r15
    jz .tfp_fail
    mov rdi, r15
    call obj_decref
.tfp_fail:
    xor eax, eax
    add rsp, TFP_SUB            ; must match the sub in the prologue
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_from_parts

;; ============================================================================
;; bc_inherit_lifecycle() -> nothing -- keep the layout base's tp_dealloc /
;; tp_traverse / tp_clear when they are not the generic ones
;;
;; Reads type_from_parts' r12 (the new type) and [rbp - TFP_BASE] through the
;; saved rbp, as bc_base_has_dict does.
;; ============================================================================
DEF_FUNC_LOCAL bc_inherit_lifecycle
    mov r9, [rbp]                   ; type_from_parts' frame
    mov r9, [r9 - TFP_BASE]
    test r9, r9
    jz .bil_done

    ; Only a HEAPTYPE base.  A static builtin -- int, str, list, dict -- has
    ; a tp_dealloc written for its own storage layout, and a subclass of one
    ; is instance-shaped, not int-shaped; type_from_parts has dedicated arms
    ; further down for those.  The bases this is for are the heaptypes that
    ; were built here and then had their tp_basicsize patched to make room
    ; for raw fields: _io.FileIO and _io.BytesIO.
    test qword [r9 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .bil_done

    mov rax, [r9 + PyTypeObject.tp_dealloc]
    test rax, rax
    jz .bil_traverse
    lea rcx, [rel instance_dealloc]
    cmp rax, rcx
    je .bil_traverse
    mov [r12 + PyTypeObject.tp_dealloc], rax
.bil_traverse:
    mov rax, [r9 + PyTypeObject.tp_traverse]
    test rax, rax
    jz .bil_clear
    lea rcx, [rel instance_traverse]
    cmp rax, rcx
    je .bil_clear
    mov [r12 + PyTypeObject.tp_traverse], rax
.bil_clear:
    mov rax, [r9 + PyTypeObject.tp_clear]
    test rax, rax
    jz .bil_done
    lea rcx, [rel instance_clear]
    cmp rax, rcx
    je .bil_done
    mov [r12 + PyTypeObject.tp_clear], rax
.bil_done:
    leave
    ret
END_FUNC bc_inherit_lifecycle

;; ============================================================================
;; bc_drop_dict_word() -> nothing -- the class being built has no instance dict
;;
;; Zero tp_dictoffset and pull tp_basicsize back to where the header really
;; ends: the layout base's basicsize, or the bare object header when there is
;; no base yet (tp_base is filled in with object further down, and object is
;; exactly that size).  Both slot walks read the header end back out of these
;; two fields, so this is the only place that has to know.
;;
;; The type being built is r12, as it is throughout type_from_parts; the
;; layout base is reached through the saved rbp, as bc_base_has_dict does.
;; ============================================================================
DEF_FUNC_LOCAL bc_drop_dict_word
    push rbx
    mov rax, r12                        ; the type being built
    mov qword [rax + PyTypeObject.tp_dictoffset], 0
    mov rbx, [rbp]                      ; type_from_parts' frame
    mov rcx, [rbx - TFP_BASE]
    test rcx, rcx
    jz .bddw_no_base
    mov rcx, [rcx + PyTypeObject.tp_basicsize]
    test rcx, rcx
    jnz .bddw_store
.bddw_no_base:
    mov ecx, OBJ_HEADER_SIZE
.bddw_store:
    mov [rax + PyTypeObject.tp_basicsize], rcx
    pop rbx
    leave
    ret
END_FUNC bc_drop_dict_word

;; ============================================================================
;; bc_base_has_dict() -> eax = 1 when any base already gives instances a __dict__
;; Reads type_from_parts' [rbp - TFP_BASES]/[rbp - TFP_BASE] through saved rbp.
;; ============================================================================
DEF_FUNC_LOCAL bc_base_has_dict
    mov r8, [rbp]               ; type_from_parts' frame
    mov rcx, [r8 - TFP_BASES]
    test rcx, rcx
    jz .bbhd_single
    mov r9, [rcx + PyTupleObject.ob_size]
    test r9, r9
    jz .bbhd_single
    mov r10, [rcx + PyTupleObject.ob_item]
    xor r11d, r11d
.bbhd_loop:
    cmp r11, r9
    jge .bbhd_no
    mov rax, [r10 + r11*8]
    test rax, rax
    jz .bbhd_next
    cmp qword [rax + PyTypeObject.tp_dictoffset], 0
    je .bbhd_next
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAS_SLOTS
    jz .bbhd_yes
.bbhd_next:
    inc r11
    jmp .bbhd_loop
.bbhd_single:
    mov rax, [r8 - TFP_BASE]
    test rax, rax
    jz .bbhd_no
    cmp qword [rax + PyTypeObject.tp_dictoffset], 0
    je .bbhd_no
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAS_SLOTS
    jnz .bbhd_no
.bbhd_yes:
    mov eax, 1
    leave
    ret
.bbhd_no:
    xor eax, eax
    leave
    ret
END_FUNC bc_base_has_dict

;; ============================================================================
;; bc_base_has_weakref() -> eax = 1 when any base already supports weakrefs
;; Reads type_from_parts' [rbp - TFP_BASES]/[rbp - TFP_BASE] through saved rbp.
;; ============================================================================
BBHW_N     equ 8
BBHW_ITEMS equ 16
BBHW_I     equ 24
BBHW_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL bc_base_has_weakref, BBHW_FRAME
    mov rax, [rbp]              ; type_from_parts' frame
    mov rcx, [rax - TFP_BASES]
    test rcx, rcx
    jz .bbhw_single
    mov rdx, [rcx + PyTupleObject.ob_size]
    test rdx, rdx
    jz .bbhw_single
    mov [rbp - BBHW_N], rdx
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov [rbp - BBHW_ITEMS], rdx
    mov qword [rbp - BBHW_I], 0
.bbhw_loop:
    mov rcx, [rbp - BBHW_I]
    cmp rcx, [rbp - BBHW_N]
    jge .bbhw_no
    mov rax, [rbp - BBHW_ITEMS]
    mov rdi, [rax + rcx*8]
    test rdi, rdi
    jz .bbhw_next
    call weakref_referenceable
    test eax, eax
    jnz .bbhw_yes
.bbhw_next:
    inc qword [rbp - BBHW_I]
    jmp .bbhw_loop
.bbhw_single:
    mov rdi, [rax - TFP_BASE]
    test rdi, rdi
    jz .bbhw_no
    call weakref_referenceable
    test eax, eax
    jnz .bbhw_yes
.bbhw_no:
    xor eax, eax
    leave
    ret
.bbhw_yes:
    mov eax, 1
    leave
    ret
END_FUNC bc_base_has_weakref

;; ============================================================================
;; bc_layout_entries(rdi = the new heaptype, rsi = 1 to add __dict__,
;;                   rdx = 1 to add __weakref__) -> rax = 0
;; Fails: -1
;;
;; One read-only GS_NAMED getset per name, owned by the type, and skipped when
;; the name is already taken -- which is what keeps a `__slots__` naming either
;; of them from losing the member descriptor the slot loop just made.
;;
;; The descriptors are per-class and carry gs_owner, because
;; inspect._shadowed_dict tests `class_dict.__objclass__ is entry` and treats
;; anything else as a dict that SHADOWS the real one: a shared singleton would
;; stop getattr_static reading instance attributes for every class in the
;; process.  gs_owner is borrowed, as everywhere else -- the type owns the dict
;; that owns the descriptor, so it cannot outlive it.
;;
;; Read-only on purpose: CPython's __weakref__ getset has no setter, and
;; __dict__'s setter is not wired through here because the store path gates on
;; TYPE_FLAG_MRO_HAS_DATA_DESCR, which GS_LAYOUT deliberately keeps clear.
;; ============================================================================
BLE_TYPE  equ 8
BLE_DICT  equ 16
BLE_ADDD  equ 24
BLE_ADDW  equ 32
BLE_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL bc_layout_entries, BLE_FRAME
    push rbx
    mov [rbp - BLE_TYPE], rdi
    mov [rbp - BLE_ADDD], rsi
    mov [rbp - BLE_ADDW], rdx
    mov rbx, [rdi + PyTypeObject.tp_dict]
    mov [rbp - BLE_DICT], rbx
    test rbx, rbx
    jz .ble_done

    cmp qword [rbp - BLE_ADDD], 0
    je .ble_weak
    lea rdi, [rel ble_dict_name]
    mov rsi, [rbp - BLE_TYPE]
    extern obj_generic_attr
    lea rdx, [rel obj_generic_attr]
    call bc_add_layout_getset
    ERR_M1 .ble_out             ; rax is the -1 already

.ble_weak:
    cmp qword [rbp - BLE_ADDW], 0
    je .ble_done
    lea rdi, [rel ble_weakref_name]
    mov rsi, [rbp - BLE_TYPE]
    extern weakref_slot_get
    lea rdx, [rel weakref_slot_get]
    call bc_add_layout_getset
    ERR_M1 .ble_out

.ble_done:
    xor eax, eax
.ble_out:
    pop rbx
    leave
    ret
END_FUNC bc_layout_entries

;; ============================================================================
;; bc_add_layout_getset(rdi = name cstr, rsi = the owning type,
;;                      rdx = a tp_getattr-shaped getter) -> rax = 0
;; Fails: -1
;;
;; GS_NAMED means the getter is called (self, gs_name) and answers from the
;; name, which is what obj_generic_attr and weakref_slot_get both are; see
;; dict_add_getattr in methods/init.asm, which this mirrors for a dict that is
;; not a static type's.
;; ============================================================================
BAL_NAME  equ 8
BAL_DESC  equ 16
BAL_OWNER equ 24
BAL_GET   equ 32
BAL_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL bc_add_layout_getset, BAL_FRAME
    push rbx
    mov [rbp - BAL_OWNER], rsi
    mov [rbp - BAL_GET], rdx
    extern str_intern_cstr
    call str_intern_cstr
    test rax, rax
    jz .bal_done
    mov [rbp - BAL_NAME], rax
    mov rbx, [rbp - BAL_OWNER]
    mov rbx, [rbx + PyTypeObject.tp_dict]
    mov rdi, rbx
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .bal_fail_name
    test rax, rax               ; owned Value; 0 is the miss
    jz .bal_create
    DECREF_V rax, rcx           ; the class already has the name
    jmp .bal_drop_name
.bal_create:

    mov rdi, [rbp - BAL_GET]
    xor esi, esi                ; read-only
    mov rdx, [rbp - BAL_NAME]
    extern getset_descr_new
    call getset_descr_new
    test rax, rax
    jz .bal_drop_name
    mov [rbp - BAL_DESC], rax
    mov qword [rax + PyGetSetDescrObject.gs_flags], GS_NAMED | GS_LAYOUT
    mov rcx, [rbp - BAL_OWNER]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx   ; borrowed
    mov rdi, rbx
    mov rsi, [rbp - BAL_NAME]
    mov rdx, rax
    call dict_set
    ERR_M1 .bal_fail_desc
    mov rdi, [rbp - BAL_DESC]
    call obj_decref             ; dict_set took its own
.bal_drop_name:
    mov rdi, [rbp - BAL_NAME]
    call obj_decref             ; str_intern_cstr's, and getset_descr_new took
                                ; one of its own for gs_name
.bal_done:
    xor eax, eax
    pop rbx
    leave
    ret

.bal_fail_desc:
    mov rdi, [rbp - BAL_DESC]
    call obj_decref
.bal_fail_name:
    mov rdi, [rbp - BAL_NAME]
    call obj_decref
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC bc_add_layout_getset





;; ============================================================================
;; bc_call_kw(callable, Value *pos, uint64_t npos, names, values) -> Value
;;
;; One call with the class keywords attached.  The convention the interpreter
;; already uses is kw_names_pending plus the values sitting after the
;; positional ones, so both __prepare__ and the metaclass are reached exactly
;; the way an ordinary keyword call is.
;; Fails: 0
;; ============================================================================
BCK_MAX   equ 20

BCK_FN    equ 8
BCK_NPOS  equ 16
BCK_NAMES equ 24
BCK_VALS  equ 32
BCK_NKW   equ 40
BCK_ARGS  equ 48 + BCK_MAX * 8
BCK_FRAME equ ((BCK_ARGS + 15) / 16) * 16 + 8    ; + 3 pushes = 16-aligned
global bc_call_kw
DEF_FUNC bc_call_kw, BCK_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - BCK_FN], rdi
    mov rbx, rsi
    mov [rbp - BCK_NPOS], rdx
    mov [rbp - BCK_NAMES], rcx
    mov [rbp - BCK_VALS], r8

    xor eax, eax
    test r8, r8
    jz .have_nkw
    mov rax, [r8 + PyTupleObject.ob_size]
.have_nkw:
    mov [rbp - BCK_NKW], rax
    add rax, rdx
    cmp rax, BCK_MAX
    ja .too_many

    ; the positional arguments, then the keyword values
    xor r12d, r12d                      ; the write index
.copy_pos:
    cmp r12, [rbp - BCK_NPOS]
    jae .copy_kw
    mov rax, [rbx + r12*8]
    lea rcx, [rbp - BCK_ARGS]
    mov [rcx + r12*8], rax
    inc r12
    jmp .copy_pos
.copy_kw:
    cmp qword [rbp - BCK_NKW], 0
    je .no_kw
    mov rsi, [rbp - BCK_VALS]
    mov rsi, [rsi + PyTupleObject.ob_item]
    xor r13d, r13d
.copy_kw_loop:
    cmp r13, [rbp - BCK_NKW]
    jae .kw_copied
    mov rax, [rsi + r13*8]
    lea rcx, [rbp - BCK_ARGS]
    mov [rcx + r12*8], rax
    inc r12
    inc r13
    jmp .copy_kw_loop
.kw_copied:
    mov rax, [rbp - BCK_NAMES]
    mov [gs:ThreadState.kw_names_pending], rax
.no_kw:
    mov rdi, [rbp - BCK_FN]
    lea rsi, [rbp - BCK_ARGS]
    mov rdx, r12
    call obj_call_n             ; err: 0 goes to the caller as it stands
    mov qword [gs:ThreadState.kw_names_pending], 0
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.too_many:
    SET_EXC exc_TypeError_type, "too many class keyword arguments"
    xor eax, eax
    jmp .out
END_FUNC bc_call_kw
section .rodata
global bc_prepare_name
bc_prepare_name: db "__prepare__", 0
bc_init_name: db "__init__", 0
ble_dict_name:    db "__dict__", 0
ble_weakref_name: db "__weakref__", 0
bc_doc_name:   db "__doc__", 0
bc_module_name: db "__module__", 0
bc_dunder_name_name: db "__name__", 0
bc_classcell_name: db "__classcell__", 0
bc_classcell_bad: db `__classcell__ must be a nonlocal cell, not <class '\x01'>`, 0
bc_classdictcell_bad: db `__classdictcell__ must be a nonlocal cell, not <class '\x01'>`, 0
bc_classdictcell_name: db "__classdictcell__", 0
bc_slots_name: db "__slots__", 0
bc_slots_unsupported:
    db "nonempty __slots__ not supported for subtype of '", 1, "'", 0
bc_new_name:          db "__new__", 0
section .text
