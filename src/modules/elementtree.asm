; elementtree.asm - native `_elementtree` core (`Element`, `ElementIter`,
; `ParseError`, `SubElement`, `_set_factories`, and `elementtree_module_create`).
;
; Pairs with `src/modules/elementtree_ops.asm` (Element methods) and
; `src/modules/elementtree_parser.asm` (`TreeBuilder` and `XMLParser` over
; libexpat) to provide CPython's `_elementtree` C accelerator in pure x86-64
; assembly.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern add_method_to_dict_checked
extern add_new_staticmethod
extern ap_strcmp
extern snprintf
extern bool_false
extern bool_true
extern builtin_func_new
extern builtin_func_new_checked
extern call_iternext
extern deprecation_warn
extern dict_copy_shallow
extern dict_get
extern dict_new
extern dict_set
extern dict_set_str
extern dict_type
extern et_init_element_methods
extern et_init_parser_types
extern et_treebuilder_type
extern et_xmlparser_type
extern exc_AttributeError_type
extern exc_IndexError_type
extern exc_RecursionError_type
extern exc_SyntaxError_type
extern exc_TypeError_type
extern exc_install
extern exc_new
extern recursion_limit
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern get_iterator
extern getset_descr_new
extern instance_getattr
extern instance_setattr
extern list_append
extern list_ass_subscript
extern list_new
extern list_subscript
extern list_tp_iter
extern list_type
extern module_new
extern none_singleton
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern obj_repr
extern obj_richcompare_bool
extern set_exception
extern slice_type
extern str_concat
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern tuple_new
extern type_call
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type

; PyElementObject (64 bytes, GC-tracked, basetype, weakrefable)
struc PyElementObject
    .ob_ref_local:  resd 1  ; +0
    .ob_ref_shared: resd 1  ; +4
    .ob_tid:        resd 1  ; +8
    .ob_mutex:      resd 1  ; +12
    .ob_type:       resq 1  ; +16
    .el_tag:        resq 1  ; +24  owned Value (None initially)
    .el_text:       resq 1  ; +32  owned Value (None initially)
    .el_tail:       resq 1  ; +40  owned Value (None initially)
    .el_attrib:     resq 1  ; +48  owned PyDictObject* or 0 (lazy)
    .el_children:   resq 1  ; +56  owned PyListObject* or 0 (lazy)
endstruc

; PyElementIterObject (48 bytes, GC-tracked, non-instantiable)
; Used for both elem.iter(tag=None) (mode=0) and elem.itertext() (mode=1).
struc PyElementIterObject
    .ob_ref_local:  resd 1  ; +0
    .ob_ref_shared: resd 1  ; +4
    .ob_tid:        resd 1  ; +8
    .ob_mutex:      resd 1  ; +12
    .ob_type:       resq 1  ; +16
    .ei_stack:      resq 1  ; +24  owned PyListObject* of pending items
    .ei_tag:        resq 1  ; +32  owned filter Value (0 = match all)
    .ei_mode:       resq 1  ; +40  0 = iter(tag), 1 = itertext()
endstruc

ET_TRASHCAN_LIMIT equ 64

section .bss
alignb 8
global et_parseerror_type
global et_comment_factory
global et_pi_factory
et_parseerror_type: resq 1
et_comment_factory: resq 1
et_pi_factory:      resq 1

; Iterative trashcan state for deeply nested Element trees (test_trashcan: 200k)
alignb 64
et_trash_lock:      resd 1
alignb 8
et_dealloc_depth:   resq 1
et_dealloc_head:    resq 1

section .text

;; ============================================================================
;; et_is_element(rdi = Value) -> eax = 1 if Element or subclass, 0 otherwise
;; ============================================================================
global et_is_element
DEF_FUNC et_is_element
    V_TEST_PTR rdi, rax
    ja .no
    test rdi, rdi
    jz .no
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel et_element_type]
    cmp rax, rcx
    je .yes
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC et_is_element

;; ============================================================================
;; et_element_alloc(rdi = cls PyTypeObject*) -> PyElementObject* or 0
;; Allocates a bare GC-tracked Element (or subclass) with tag/text/tail=None,
;; attrib=0, children=0.
;; Fails: 0
;; ============================================================================
EEA_CLS   equ 8
EEA_SIZE  equ 16
EEA_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
global et_element_alloc
DEF_FUNC et_element_alloc, EEA_FRAME
    mov [rbp - EEA_CLS], rdi
    mov rsi, rdi
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    cmp rdi, PyElementObject_size
    jae .sz_ok
    mov rdi, PyElementObject_size
.sz_ok:
    mov [rbp - EEA_SIZE], rdi
    call gc_alloc
    test rax, rax
    jz .fail

    ; Zero all fields and any subclass tail slots
    mov ecx, 24
    mov rdx, [rbp - EEA_SIZE]
.z_loop:
    cmp rcx, rdx
    jae .init_fields
    mov qword [rax + rcx], 0
    add rcx, 8
    jmp .z_loop

.init_fields:
    lea rcx, [rel none_singleton]
    INCREF rcx
    mov [rax + PyElementObject.el_tag], rcx
    INCREF rcx
    mov [rax + PyElementObject.el_text], rcx
    INCREF rcx
    mov [rax + PyElementObject.el_tail], rcx

    mov rdx, [rbp - EEA_CLS]
    test dword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .track
    INCREF rdx
.track:
    push rax
    sub rsp, 8
    mov rdi, rax
    call gc_track
    add rsp, 8
    pop rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_element_alloc

;; ============================================================================
;; et_element_clear_fields(rdi = PyElementObject*) -> void
;; Safely snapshots & clears all fields BEFORE decrefing (safe against
;; reentrant __del__ in test_bpo_31728).
;; ============================================================================
ECF_SELF  equ 8
ECF_TAG   equ 16
ECF_TEXT  equ 24
ECF_TAIL  equ 32
ECF_ATTR  equ 40
ECF_CHILD equ 48
ECF_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_element_clear_fields, ECF_FRAME
    mov [rbp - ECF_SELF], rdi
    mov rax, [rdi + PyElementObject.el_tag]
    mov [rbp - ECF_TAG], rax
    mov qword [rdi + PyElementObject.el_tag], 0
    mov rax, [rdi + PyElementObject.el_text]
    mov [rbp - ECF_TEXT], rax
    mov qword [rdi + PyElementObject.el_text], 0
    mov rax, [rdi + PyElementObject.el_tail]
    mov [rbp - ECF_TAIL], rax
    mov qword [rdi + PyElementObject.el_tail], 0
    mov rax, [rdi + PyElementObject.el_attrib]
    mov [rbp - ECF_ATTR], rax
    mov qword [rdi + PyElementObject.el_attrib], 0
    mov rax, [rdi + PyElementObject.el_children]
    mov [rbp - ECF_CHILD], rax
    mov qword [rdi + PyElementObject.el_children], 0

    mov rax, [rbp - ECF_TAG]
    XDECREF_V rax, rcx
    mov rax, [rbp - ECF_TEXT]
    XDECREF_V rax, rcx
    mov rax, [rbp - ECF_TAIL]
    XDECREF_V rax, rcx
    mov rax, [rbp - ECF_ATTR]
    XDECREF_V rax, rcx
    mov rax, [rbp - ECF_CHILD]
    XDECREF_V rax, rcx

    ; Clear subclass __dict__/__slots__ past PyElementObject_size
    mov rdi, [rbp - ECF_SELF]
    mov rcx, [rdi + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_basicsize]
    mov r8d, PyElementObject_size
.tail_loop:
    cmp r8, rdx
    jae .done
    mov rax, [rdi + r8]
    mov qword [rdi + r8], 0
    push rdi
    push rdx
    push r8
    sub rsp, 8
    XDECREF_V rax, rcx
    add rsp, 8
    pop r8
    pop rdx
    pop rdi
    add r8, 8
    jmp .tail_loop
.done:
    leave
    ret
END_FUNC et_element_clear_fields

;; et_element_clear_slot(rdi = PyElementObject*) -> int (0)
DEF_FUNC_LOCAL et_element_clear_slot
    call et_element_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC et_element_clear_slot

;; ============================================================================
;; et_element_dealloc(rdi = PyElementObject*) -> void
;; tp_dealloc with iterative trashcan so 200,000+ nested Elements never
;; overflow the call stack (test_xml_etree_c.test_trashcan).
;; Untracks from GC before repurposing gc_prev as the deferred-list link, and
;; guards the shared depth/head words with et_trash_lock for free-threading.
;; ============================================================================
DEF_FUNC_LOCAL et_element_dealloc, 0    ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi

    ; Untrack from the GC list FIRST so gc_prev is free to reuse as link ptr.
    call gc_untrack

    RT_LOCK_GATED et_trash_lock
    mov rax, [rel et_dealloc_depth]
    cmp rax, ET_TRASHCAN_LIMIT
    jb .run_now
    mov rcx, [rel et_dealloc_head]
    mov [rbx - GC_HEAD_SIZE + PyGC_Head.gc_prev], rcx
    mov [rel et_dealloc_head], rbx
    RT_UNLOCK_GATED et_trash_lock
    pop r12
    pop rbx
    leave
    ret

.run_now:
    inc qword [rel et_dealloc_depth]
    RT_UNLOCK_GATED et_trash_lock

    mov r12, [rbx + PyObject.ob_type]
    mov rdi, rbx
    call et_element_clear_fields
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .after_one
    mov rdi, r12
    call obj_decref

.after_one:
    RT_LOCK_GATED et_trash_lock
    dec qword [rel et_dealloc_depth]
    ; When back at depth 0, iteratively drain any deferred Elements
    cmp qword [rel et_dealloc_depth], 0
    jne .unlock_done
.drain_loop:
    mov rbx, [rel et_dealloc_head]
    test rbx, rbx
    jz .unlock_done
    mov rcx, [rbx - GC_HEAD_SIZE + PyGC_Head.gc_prev]
    mov [rel et_dealloc_head], rcx
    mov qword [rbx - GC_HEAD_SIZE + PyGC_Head.gc_prev], 0
    inc qword [rel et_dealloc_depth]
    RT_UNLOCK_GATED et_trash_lock

    mov r12, [rbx + PyObject.ob_type]
    mov rdi, rbx
    call et_element_clear_fields
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .drain_next
    mov rdi, r12
    call obj_decref
.drain_next:
    RT_LOCK_GATED et_trash_lock
    dec qword [rel et_dealloc_depth]
    jmp .drain_loop

.unlock_done:
    RT_UNLOCK_GATED et_trash_lock
    pop r12
    pop rbx
    leave
    ret
END_FUNC et_element_dealloc

;; ============================================================================
;; et_element_traverse(rdi = PyElementObject*) -> void
;; tp_traverse slot (apython GC ABI: visitor callback in r14).
;; ============================================================================
DEF_FUNC_LOCAL et_element_traverse, 8   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov rdi, [rbx + PyElementObject.el_tag]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyElementObject.el_text]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyElementObject.el_tail]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyElementObject.el_attrib]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyElementObject.el_children]
    VISIT_PTR rdi

    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR rax
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13d, PyElementObject_size
.tail_loop:
    cmp r13, r12
    jae .done
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    add r13, 8
    jmp .tail_loop
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC et_element_traverse

;; ============================================================================
;; et_element_repr(rdi = PyElementObject*) -> PyStrObject* or 0
;; Returns "<Element {repr(tag)} at 0x{addr:x}>"
;; Fails: 0
;; ============================================================================
ER_SELF   equ 8
ER_TREPR  equ 16
ER_HDR    equ 24
ER_TAIL   equ 32
ER_TMP    equ 40
ER_TAG    equ 48
ER_BUF    equ 96                        ; 48-byte scratch buffer for " at 0x...>"
ER_FRAME  equ 96                        ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL et_element_repr, ER_FRAME
    mov [rbp - ER_SELF], rdi
    mov rax, [gs:ThreadState.c_recursion_depth]
    cmp rax, [rel recursion_limit]
    jge .rec_err
    inc rax
    mov [gs:ThreadState.c_recursion_depth], rax

    mov rdi, [rdi + PyElementObject.el_tag]
    test rdi, rdi
    jnz .have_tag
    lea rdi, [rel none_singleton]
.have_tag:
    INCREF_V rdi, rcx
    mov [rbp - ER_TAG], rdi
    call obj_repr               ; err: 0 checked below
    mov rcx, rax
    mov rdi, [rbp - ER_TAG]
    mov [rbp - ER_TREPR], rcx
    XDECREF_V rdi, rcx
    dec qword [gs:ThreadState.c_recursion_depth]
    mov rax, [rbp - ER_TREPR]
    ERR_NULL .fail

    lea rdi, [rel et_s_repr_pre]
    call str_from_cstr_heap
    mov [rbp - ER_HDR], rax

    mov rdi, rax
    mov rsi, [rbp - ER_TREPR]
    call str_concat                     ; err: both operands are exact str
    mov [rbp - ER_TMP], rax
    mov rdi, [rbp - ER_HDR]
    call obj_decref
    mov rdi, [rbp - ER_TREPR]
    call obj_decref

    lea rdi, [rbp - ER_BUF]
    mov esi, 38
    lea rdx, [rel et_s_repr_suf]
    mov rcx, [rbp - ER_SELF]
    xor eax, eax
    call snprintf
    lea rdi, [rbp - ER_BUF]
    call str_from_cstr_heap
    mov [rbp - ER_TAIL], rax

    mov rdi, [rbp - ER_TMP]
    mov rsi, rax
    call str_concat                     ; err: both operands are exact str
    push rax
    sub rsp, 8
    mov rdi, [rbp - ER_TMP]
    call obj_decref
    mov rdi, [rbp - ER_TAIL]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
.rec_err:
    FAIL exc_RecursionError_type, "maximum recursion depth exceeded while getting the repr of an object", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_element_repr

;; ============================================================================
;; Element.__new__(cls, *args, **kwargs) -> bare PyElementObject*
;; ============================================================================
DEF_FUNC_LOCAL et_element_dunder_new
    ; Consume any pending keyword names (will be handled by __init__)
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rsi, rsi
    jz .missing
    mov rdi, [rdi]
    call et_element_alloc               ; err: returned directly (0 on OOM)
    leave
    ret
.missing:
    FAIL exc_TypeError_type, "Element.__new__(): not enough arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_element_dunder_new

;; ============================================================================
;; et_merge_attrib(rdi = attrib Value or 0, rsi = kw_names tuple or 0,
;;                 rdx = kw_vals Value* ptr) -> PyDictObject* or 0
;; Validates attrib is a dict (if given), shallow-copies it, and merges **extra.
;; Fails: 0
;; ============================================================================
EMA_ATTR  equ 8
EMA_KWN   equ 16
EMA_KWV   equ 24
EMA_DICT  equ 32
EMA_IDX   equ 40
EMA_NKW   equ 48
EMA_SKIP  equ 56                        ; kw index consumed as `attrib=`, or -1
EMA_BUF   equ 176                       ; 120-byte error message buffer
EMA_FRAME equ 176                       ; + 0 pushes = 176, 16-aligned
global et_merge_attrib
DEF_FUNC et_merge_attrib, EMA_FRAME
    mov [rbp - EMA_ATTR], rdi
    mov [rbp - EMA_KWN], rsi
    mov [rbp - EMA_KWV], rdx
    mov qword [rbp - EMA_SKIP], -1

    ; If positional attrib was not given, check whether `attrib=` was passed as a kwarg
    test rdi, rdi
    jnz .check_attrib
    test rsi, rsi
    jz .new_empty
    mov rcx, [rsi + PyTupleObject.ob_size]
    mov [rbp - EMA_NKW], rcx
    mov qword [rbp - EMA_IDX], 0
.find_akw:
    mov rcx, [rbp - EMA_IDX]
    cmp rcx, [rbp - EMA_NKW]
    jae .new_empty
    mov r8, [rbp - EMA_KWN]
    mov r8, [r8 + PyTupleObject.ob_item]
    mov r9, [r8 + rcx*8]
    lea rdi, [r9 + PyStrObject.data]
    lea rsi, [rel et_a_attrib]
    call ap_strcmp
    test eax, eax
    jz .found_akw
    inc qword [rbp - EMA_IDX]
    jmp .find_akw
.found_akw:
    mov rcx, [rbp - EMA_IDX]
    mov [rbp - EMA_SKIP], rcx
    mov r9, [rbp - EMA_KWV]
    mov rdi, [r9 + rcx*8]
    mov [rbp - EMA_ATTR], rdi

.check_attrib:
    mov rdi, [rbp - EMA_ATTR]
    V_TEST_PTR rdi, rax
    ja .bad_attrib
    test rdi, rdi
    jz .bad_attrib
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .bad_attrib
    call dict_copy_shallow
    ERR_NULL .fail
    mov [rbp - EMA_DICT], rax
    jmp .merge_kw

.new_empty:
    call dict_new
    mov [rbp - EMA_DICT], rax

.merge_kw:
    mov rax, [rbp - EMA_KWN]
    test rax, rax
    jz .done
    mov rcx, [rax + PyTupleObject.ob_size]
    mov [rbp - EMA_NKW], rcx
    mov qword [rbp - EMA_IDX], 0
.kw_loop:
    mov rcx, [rbp - EMA_IDX]
    cmp rcx, [rbp - EMA_NKW]
    jae .done
    cmp rcx, [rbp - EMA_SKIP]
    je .kw_next
    mov r8, [rbp - EMA_KWN]
    mov r8, [r8 + PyTupleObject.ob_item]
    mov rsi, [r8 + rcx*8]
    mov r9, [rbp - EMA_KWV]
    mov rdx, [r9 + rcx*8]
    mov rdi, [rbp - EMA_DICT]
    call dict_set
    ERR_M1 .fail_dict
.kw_next:
    inc qword [rbp - EMA_IDX]
    jmp .kw_loop

.done:
    mov rax, [rbp - EMA_DICT]
    leave
    ret
.fail_dict:
    mov rdi, [rbp - EMA_DICT]
    call obj_decref
    jmp .fail
.bad_attrib:
    ; Format "attrib must be dict, not <type>"
    mov rax, [rbp - EMA_ATTR]
    lea rcx, [rel et_s_t_other]
    V_IS_INT rax, rdx
    jae .ba_int
    V_IS_FLOAT rax, rdx
    jb .ba_flt
    V_TEST_PTR rax, rdx
    ja .ba_fmt
    test rax, rax
    jz .ba_fmt
    mov rdx, [rax + PyObject.ob_type]
    mov rcx, [rdx + PyTypeObject.tp_name]
    jmp .ba_fmt
.ba_int:
    lea rcx, [rel et_s_t_int]
    jmp .ba_fmt
.ba_flt:
    lea rcx, [rel et_s_t_float]
.ba_fmt:
    lea rdi, [rbp - EMA_BUF]
    mov esi, 118
    lea rdx, [rel et_s_bad_attrib]
    xor eax, eax
    call snprintf
    lea rdi, [rbp - EMA_BUF]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    lea rdi, [rel exc_TypeError_type]
    mov rsi, rax
    call exc_new
    mov rdi, rax
    call exc_install
    add rsp, 8
    pop rdi
    call obj_decref
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_merge_attrib

;; ============================================================================
;; Element.__init__(self, tag, attrib={}, **extra) -> None or 0
;; ============================================================================
EI_SELF   equ 8
EI_ARGS   equ 16
EI_NPOS   equ 24
EI_KWN    equ 32
EI_NKW    equ 40
EI_TAG    equ 48
EI_ATTR   equ 56
EI_FRAME  equ 64                        ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL et_element_m_init, EI_FRAME
    mov [rbp - EI_ARGS], rdi
    mov rax, [rdi]
    mov [rbp - EI_SELF], rax

    ; Capture & clear kw_names_pending
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - EI_KWN], rax
    xor ecx, ecx
    test rax, rax
    jz .no_kw
    mov rcx, [rax + PyTupleObject.ob_size]
.no_kw:
    mov [rbp - EI_NKW], rcx
    mov rax, rsi
    sub rax, rcx                        ; npos (including self)
    mov [rbp - EI_NPOS], rax

    cmp rax, 2
    jb .too_few
    cmp rax, 3
    ja .too_many

    mov r8, [rbp - EI_ARGS]
    mov rdx, [r8 + 8]                   ; tag
    mov [rbp - EI_TAG], rdx

    xor edi, edi                        ; attrib = 0 (default empty)
    cmp rax, 3
    jb .do_merge
    mov rdi, [r8 + 16]                  ; positional attrib
.do_merge:
    mov rsi, [rbp - EI_KWN]
    mov rax, [rbp - EI_NPOS]
    lea rdx, [r8 + rax*8]               ; kw values start at args[npos]
    call et_merge_attrib
    ERR_NULL .fail
    mov [rbp - EI_ATTR], rax

    ; Swap tag and attrib safely before decrefing old values
    mov rcx, [rbp - EI_SELF]
    mov rdx, [rbp - EI_TAG]
    INCREF_V rdx, r8
    mov rax, [rcx + PyElementObject.el_tag]
    mov [rcx + PyElementObject.el_tag], rdx
    XDECREF_V rax, r8

    mov rcx, [rbp - EI_SELF]
    mov rdx, [rbp - EI_ATTR]
    mov rax, [rcx + PyElementObject.el_attrib]
    mov [rcx + PyElementObject.el_attrib], rdx
    XDECREF_V rax, r8

    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.too_few:
    FAIL exc_TypeError_type, "Element() missing required argument 'tag'", .fail
.too_many:
    FAIL exc_TypeError_type, "Element() takes at most 2 positional arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_element_m_init

;; ============================================================================
;; Getsets for Element: tag, text, tail, attrib (reject del with AttributeError)
;; ============================================================================

;; et_get_tag(rdi = PyElementObject*) -> Value
DEF_FUNC_LOCAL et_get_tag
    mov rax, [rdi + PyElementObject.el_tag]
    test rax, rax
    jnz .ok
    lea rax, [rel none_singleton]
.ok:
    INCREF_V rax, rcx
    leave
    ret
END_FUNC et_get_tag

;; et_set_tag(rdi = PyElementObject*, rsi = Value or 0 for del) -> int (0 or -1)
DEF_FUNC_LOCAL et_set_tag
    test rsi, rsi
    jz .no_del
    INCREF_V rsi, rcx
    mov rax, [rdi + PyElementObject.el_tag]
    mov [rdi + PyElementObject.el_tag], rsi
    XDECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.no_del:
    FAIL exc_AttributeError_type, "can't delete attribute 'tag'", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC et_set_tag

;; et_get_text(rdi = PyElementObject*) -> Value
DEF_FUNC_LOCAL et_get_text
    mov rax, [rdi + PyElementObject.el_text]
    test rax, rax
    jnz .ok
    lea rax, [rel none_singleton]
.ok:
    INCREF_V rax, rcx
    leave
    ret
END_FUNC et_get_text

;; et_set_text(rdi = PyElementObject*, rsi = Value or 0 for del) -> int (0 or -1)
DEF_FUNC_LOCAL et_set_text
    test rsi, rsi
    jz .no_del
    INCREF_V rsi, rcx
    mov rax, [rdi + PyElementObject.el_text]
    mov [rdi + PyElementObject.el_text], rsi
    XDECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.no_del:
    FAIL exc_AttributeError_type, "can't delete attribute 'text'", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC et_set_text

;; et_get_tail(rdi = PyElementObject*) -> Value
DEF_FUNC_LOCAL et_get_tail
    mov rax, [rdi + PyElementObject.el_tail]
    test rax, rax
    jnz .ok
    lea rax, [rel none_singleton]
.ok:
    INCREF_V rax, rcx
    leave
    ret
END_FUNC et_get_tail

;; et_set_tail(rdi = PyElementObject*, rsi = Value or 0 for del) -> int (0 or -1)
DEF_FUNC_LOCAL et_set_tail
    test rsi, rsi
    jz .no_del
    INCREF_V rsi, rcx
    mov rax, [rdi + PyElementObject.el_tail]
    mov [rdi + PyElementObject.el_tail], rsi
    XDECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.no_del:
    FAIL exc_AttributeError_type, "can't delete attribute 'tail'", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC et_set_tail

;; et_get_attrib(rdi = PyElementObject*) -> PyDictObject*
DEF_FUNC_LOCAL et_get_attrib, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyElementObject.el_attrib]
    test rax, rax
    jnz .have
    call dict_new
    mov [rbx + PyElementObject.el_attrib], rax
.have:
    INCREF_V rax, rcx
    pop rbx
    leave
    ret
END_FUNC et_get_attrib

;; et_set_attrib(rdi = PyElementObject*, rsi = Value or 0 for del) -> int (0 or -1)
DEF_FUNC_LOCAL et_set_attrib
    test rsi, rsi
    jz .no_del
    V_TEST_PTR rsi, rax
    ja .bad_type
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .bad_type
    INCREF rsi
    mov rax, [rdi + PyElementObject.el_attrib]
    mov [rdi + PyElementObject.el_attrib], rsi
    XDECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "attrib must be a dict", .fail
.no_del:
    FAIL exc_AttributeError_type, "can't delete attribute 'attrib'", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC et_set_attrib

;; ============================================================================
;; Element sequence / mapping / number / iter protocol slots
;; ============================================================================

;; et_ensure_children(rdi = PyElementObject*) -> PyListObject*
global et_ensure_children
DEF_FUNC et_ensure_children, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyElementObject.el_children]
    test rax, rax
    jnz .done
    xor edi, edi
    call list_new
    mov [rbx + PyElementObject.el_children], rax
.done:
    pop rbx
    leave
    ret
END_FUNC et_ensure_children

;; et_elem_bool(rdi = PyElementObject*) -> rax = 0, 1, or -1 (on warning error)
;; Fails: -1
DEF_FUNC_LOCAL et_elem_bool, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rdi, [rel et_s_bool_warn]
    call deprecation_warn
    test eax, eax
    jz .err
    mov rax, [rbx + PyElementObject.el_children]
    test rax, rax
    jz .is_false
    cmp qword [rax + PyListObject.ob_size], 0
    setne al
    movzx eax, al
    pop rbx
    leave
    ret
.is_false:
    xor eax, eax
    pop rbx
    leave
    ret
.err:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC et_elem_bool

;; et_elem_length(rdi = PyElementObject*) -> rax = len
DEF_FUNC_LOCAL et_elem_length
    mov rax, [rdi + PyElementObject.el_children]
    test rax, rax
    jz .zero
    mov rax, [rax + PyListObject.ob_size]
    leave
    ret
.zero:
    xor eax, eax
    leave
    ret
END_FUNC et_elem_length

;; et_elem_subscript(rdi = PyElementObject*, rsi = key Value) -> Value or 0
EES_KEY   equ 8
EES_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL et_elem_subscript, EES_FRAME
    mov [rbp - EES_KEY], rsi
    call et_ensure_children
    mov rdi, rax
    mov rsi, [rbp - EES_KEY]
    call list_subscript                 ; err: returned directly
    leave
    ret
END_FUNC et_elem_subscript

;; et_elem_ass_subscript(rdi = PyElementObject*, rsi = key, rdx = val or 0) -> int (0 or -1)
EEAS_SELF  equ 8
EEAS_KEY   equ 16
EEAS_VAL   equ 24
EEAS_LIST  equ 32
EEAS_ITER  equ 40
EEAS_ITEM  equ 48
EEAS_FRAME equ 48                       ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_elem_ass_subscript, EEAS_FRAME
    mov [rbp - EEAS_SELF], rdi
    mov [rbp - EEAS_KEY], rsi
    mov [rbp - EEAS_VAL], rdx

    ; Deletion (rdx == 0): delegate directly to list_ass_subscript
    test rdx, rdx
    jz .do_assign

    ; Slice assignment vs single-index assignment
    V_TEST_PTR rsi, rax
    ja .single_val
    test rsi, rsi
    jz .single_val
    lea rcx, [rel slice_type]
    cmp [rsi + PyObject.ob_type], rcx
    je .slice_val

.single_val:
    mov rdi, rdx
    call et_is_element
    test eax, eax
    jz .bad_elem
    jmp .do_assign

.slice_val:
    ; Validate every element in iterable is an Element, collecting into a temp list
    xor edi, edi
    call list_new
    mov [rbp - EEAS_LIST], rax
    mov rdi, [rbp - EEAS_VAL]
    call get_iterator
    ERR_NULL .fail_list
    mov [rbp - EEAS_ITER], rax
.sl_loop:
    mov rdi, [rbp - EEAS_ITER]
    call call_iternext
    ERR_PENDING .fail_iter
    test rax, rax
    jz .sl_done
    mov [rbp - EEAS_ITEM], rax
    mov rdi, rax
    call et_is_element
    test eax, eax
    jz .bad_slice_elem
    mov rdi, [rbp - EEAS_LIST]
    mov rsi, [rbp - EEAS_ITEM]
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - EEAS_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_iter
    jmp .sl_loop
.sl_done:
    mov rax, [rbp - EEAS_ITER]
    DECREF_V rax, rcx

    mov rdi, [rbp - EEAS_SELF]
    call et_ensure_children
    mov rdi, rax
    mov rsi, [rbp - EEAS_KEY]
    mov rdx, [rbp - EEAS_LIST]
    call list_ass_subscript             ; err: returned directly after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - EEAS_LIST]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret

.do_assign:
    mov rdi, [rbp - EEAS_SELF]
    call et_ensure_children
    mov rdi, rax
    mov rsi, [rbp - EEAS_KEY]
    mov rdx, [rbp - EEAS_VAL]
    call list_ass_subscript             ; err: returned directly
    leave
    ret

.bad_slice_elem:
    mov rax, [rbp - EEAS_ITEM]
    DECREF_V rax, rcx
    SET_EXC exc_TypeError_type, "expected an Element"
.fail_iter:
    mov rax, [rbp - EEAS_ITER]
    DECREF_V rax, rcx
.fail_list:
    mov rdi, [rbp - EEAS_LIST]
    call obj_decref
    jmp .fail
.bad_elem:
    FAIL exc_TypeError_type, "expected an Element", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC et_elem_ass_subscript

;; et_elem_tp_iter(rdi = PyElementObject*) -> list iterator
DEF_FUNC_LOCAL et_elem_tp_iter
    call et_ensure_children
    mov rdi, rax
    call list_tp_iter
    leave
    ret
END_FUNC et_elem_tp_iter

;; et_m_getitem(rdi = args, rsi = nargs) -> Value or 0
DEF_FUNC_LOCAL et_m_getitem
    NO_KEYWORDS_RET "__getitem__() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov rsi, [rdi + 8]
    mov rdi, rcx
    call et_elem_subscript
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_m_getitem

;; et_m_setitem(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL et_m_setitem
    NO_KEYWORDS_RET "__setitem__() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov rsi, [rdi + 8]
    mov rdx, [rdi + 16]
    mov rdi, rcx
    call et_elem_ass_subscript
    ERR_M1 .fail
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_m_setitem

;; et_m_delitem(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL et_m_delitem
    NO_KEYWORDS_RET "__delitem__() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov rsi, [rdi + 8]
    xor edx, edx
    mov rdi, rcx
    call et_elem_ass_subscript
    ERR_M1 .fail
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_m_delitem

;; et_m_len(rdi = args, rsi = nargs) -> int Value or 0
DEF_FUNC_LOCAL et_m_len
    NO_KEYWORDS_RET "__len__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call et_elem_length
    mov rdi, rax
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_m_len

;; et_m_bool(rdi = args, rsi = nargs) -> bool Value or 0
DEF_FUNC_LOCAL et_m_bool
    NO_KEYWORDS_RET "__bool__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call et_elem_bool
    ERR_M1 .fail
    test eax, eax
    jnz .ret_true
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.ret_true:
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_m_bool

;; et_m_repr(rdi = args, rsi = nargs) -> str Value or 0
DEF_FUNC_LOCAL et_m_repr
    NO_KEYWORDS_RET "__repr__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call et_element_repr                ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_m_repr

;; ============================================================================
;; ElementIter (preorder Element/text iterator; non-instantiable)
;; ============================================================================

;; et_iter_new(rdi = root Element, rsi = tag Value or 0, edx = mode (0=iter, 1=itertext))
;;   -> PyElementIterObject* or 0
;; Fails: 0
EIN_ROOT  equ 8
EIN_TAG   equ 16
EIN_MODE  equ 24
EIN_STK   equ 32
EIN_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
global et_iter_new
DEF_FUNC et_iter_new, EIN_FRAME
    mov [rbp - EIN_ROOT], rdi
    mov [rbp - EIN_TAG], rsi
    mov [rbp - EIN_MODE], rdx

    mov edi, 2
    call list_new
    mov [rbp - EIN_STK], rax
    mov rdi, rax
    mov rsi, [rbp - EIN_ROOT]
    call list_append
    ERR_M1 .fail_stk
    cmp qword [rbp - EIN_MODE], 0
    je .mk_obj
    ; Mode 1 (itertext): push kind = 0 (root element: do not emit root.tail)
    xor edi, edi
    call val_from_i64
    mov rdi, [rbp - EIN_STK]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_stk
.mk_obj:

    mov edi, PyElementIterObject_size
    lea rsi, [rel et_iter_type]
    call gc_alloc
    test rax, rax
    jz .fail_stk

    mov rcx, [rbp - EIN_STK]
    mov [rax + PyElementIterObject.ei_stack], rcx
    mov rcx, [rbp - EIN_TAG]
    test rcx, rcx
    jz .no_tag
    INCREF_V rcx, rdx
.no_tag:
    mov [rax + PyElementIterObject.ei_tag], rcx
    mov rcx, [rbp - EIN_MODE]
    mov [rax + PyElementIterObject.ei_mode], rcx

    push rax
    sub rsp, 8
    mov rdi, rax
    call gc_track
    add rsp, 8
    pop rax
    leave
    ret
.fail_stk:
    mov rdi, [rbp - EIN_STK]
    call obj_decref
    xor eax, eax
    leave
    ret
END_FUNC et_iter_new

;; et_iter_clear_fields(rdi = PyElementIterObject*) -> void
EICF_SELF  equ 8
EICF_FRAME equ 16                       ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL et_iter_clear_fields, EICF_FRAME
    mov [rbp - EICF_SELF], rdi
    mov rax, [rdi + PyElementIterObject.ei_stack]
    mov qword [rdi + PyElementIterObject.ei_stack], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - EICF_SELF]
    mov rax, [rdi + PyElementIterObject.ei_tag]
    mov qword [rdi + PyElementIterObject.ei_tag], 0
    XDECREF_V rax, rcx
    leave
    ret
END_FUNC et_iter_clear_fields

;; et_iter_clear_slot(rdi = PyElementIterObject*) -> int (0)
DEF_FUNC_LOCAL et_iter_clear_slot
    call et_iter_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC et_iter_clear_slot

;; et_iter_dealloc(rdi = PyElementIterObject*) -> void
DEF_FUNC_LOCAL et_iter_dealloc, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call et_iter_clear_fields
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC et_iter_dealloc

;; et_iter_traverse(rdi = PyElementIterObject*) -> void
DEF_FUNC_LOCAL et_iter_traverse, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyElementIterObject.ei_stack]
    VISIT_PTR rdi
    mov rdi, [rbx + PyElementIterObject.ei_tag]
    VISIT_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC et_iter_traverse

;; et_iter_self(rdi = PyElementIterObject*) -> self
DEF_FUNC_LOCAL et_iter_self
    INCREF rdi
    mov rax, rdi
    leave
    ret
END_FUNC et_iter_self

;; ============================================================================
;; et_iter_next(rdi = PyElementIterObject*) -> next Value, or 0 (exhausted/err)
;; Preorder DFS using ei_stack:
;;   - mode 0 (iter): stack holds Elements; pop elem, push children in reverse,
;;     yield elem if tag matches (or ei_tag == 0).
;;   - mode 1 (itertext): stack holds Elements AND tail strings (non-Element
;;     entries are yielded directly as text!). Pop item: if not Element ->
;;     yield if non-empty; else push tail (if truthy str), push children in
;;     reverse, yield elem.text if truthy!
;; ============================================================================
EITN_SELF  equ 8
EITN_ITEM  equ 16
EITN_CH    equ 24
EITN_IDX   equ 32
EITN_KIND  equ 40
EITN_TEXT  equ 48
EITN_FRAME equ 48                       ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_iter_next, EITN_FRAME
    mov [rbp - EITN_SELF], rdi

.loop:
    mov rdi, [rbp - EITN_SELF]
    mov r8, [rdi + PyElementIterObject.ei_stack]
    test r8, r8
    jz .exhausted
    mov rcx, [r8 + PyListObject.ob_size]
    test rcx, rcx
    jz .exhausted

    cmp qword [rdi + PyElementIterObject.ei_mode], 0
    jne .mode_text

    ; Mode 0: iter(tag) — pop top element
    dec rcx
    mov [r8 + PyListObject.ob_size], rcx
    mov r9, [r8 + PyListObject.ob_item]
    mov rax, [r9 + rcx*8]
    mov qword [r9 + rcx*8], 0
    mov [rbp - EITN_ITEM], rax

    ; Push elem's children in reverse order
    mov rcx, [rax + PyElementObject.el_children]
    test rcx, rcx
    jz .chk_tag
    mov rdx, [rcx + PyListObject.ob_size]
    test rdx, rdx
    jz .chk_tag
    mov [rbp - EITN_CH], rcx
    mov [rbp - EITN_IDX], rdx
.push_ch0:
    dec qword [rbp - EITN_IDX]
    js .chk_tag
    mov rcx, [rbp - EITN_CH]
    mov r9, [rcx + PyListObject.ob_item]
    mov rdx, [rbp - EITN_IDX]
    mov rsi, [r9 + rdx*8]
    mov rdi, [rbp - EITN_SELF]
    mov rdi, [rdi + PyElementIterObject.ei_stack]
    call list_append
    ERR_M1 .fail_item
    jmp .push_ch0

.chk_tag:
    mov rdi, [rbp - EITN_SELF]
    mov rsi, [rdi + PyElementIterObject.ei_tag]
    test rsi, rsi
    jz .yield_item
    mov rax, [rbp - EITN_ITEM]
    mov rdi, [rax + PyElementObject.el_tag]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 checked below
    test eax, eax
    js .fail_item
    jnz .yield_item
    mov rax, [rbp - EITN_ITEM]
    DECREF_V rax, rcx
    jmp .loop

.mode_text:
    ; Mode 1: itertext() — stack stores pairs [item, kind]:
    ;   kind 0 = root element (do NOT emit tail)
    ;   kind 1 = child element (push tail as kind 2 before children)
    ;   kind 2 = deferred tail value (test truthiness and yield)
    sub rcx, 2
    js .exhausted
    mov [r8 + PyListObject.ob_size], rcx
    mov r9, [r8 + PyListObject.ob_item]
    mov rax, [r9 + rcx*8]               ; item (transfers ownership)
    mov rdx, [r9 + rcx*8 + 8]           ; kind (SmallInt immediate 0/1/2)
    mov qword [r9 + rcx*8], 0
    mov qword [r9 + rcx*8 + 8], 0
    mov [rbp - EITN_ITEM], rax
    V_TO_I64 rdx
    mov [rbp - EITN_KIND], rdx

    cmp rdx, 2
    jne .mt_elem

    ; Deferred tail: test truthiness while holding strong ref
    mov rdi, rax
    call obj_is_true
    ERR_M1 .fail_item
    test eax, eax
    jnz .yield_item
    jmp .drop_elem

.mt_elem:
    ; If child element (kind == 1) and tail is not None, push (tail, 2)
    cmp rdx, 1
    jne .mt_chk_tag
    mov rax, [rbp - EITN_ITEM]
    mov rsi, [rax + PyElementObject.el_tail]
    test rsi, rsi
    jz .mt_chk_tag
    lea rcx, [rel none_singleton]
    cmp rsi, rcx
    je .mt_chk_tag
    mov rdi, [rbp - EITN_SELF]
    mov rdi, [rdi + PyElementIterObject.ei_stack]
    call list_append
    ERR_M1 .fail_item
    mov edi, 2
    call val_from_i64
    mov rdi, [rbp - EITN_SELF]
    mov rdi, [rdi + PyElementIterObject.ei_stack]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_item

.mt_chk_tag:
    ; Only traverse text + children if tag is str or None
    mov rax, [rbp - EITN_ITEM]
    mov rsi, [rax + PyElementObject.el_tag]
    test rsi, rsi
    jz .push_ch1_start
    lea rcx, [rel none_singleton]
    cmp rsi, rcx
    je .push_ch1_start
    V_TEST_PTR rsi, rcx
    ja .drop_elem
    mov rcx, [rsi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .drop_elem

.push_ch1_start:
    mov rax, [rbp - EITN_ITEM]
    mov rcx, [rax + PyElementObject.el_children]
    test rcx, rcx
    jz .chk_text
    mov rdx, [rcx + PyListObject.ob_size]
    test rdx, rdx
    jz .chk_text
    mov [rbp - EITN_CH], rcx
    mov [rbp - EITN_IDX], rdx
.push_ch1:
    dec qword [rbp - EITN_IDX]
    js .chk_text
    mov rcx, [rbp - EITN_CH]
    mov r9, [rcx + PyListObject.ob_item]
    mov rdx, [rbp - EITN_IDX]
    mov rsi, [r9 + rdx*8]
    mov rdi, [rbp - EITN_SELF]
    mov rdi, [rdi + PyElementIterObject.ei_stack]
    call list_append
    ERR_M1 .fail_item
    mov edi, 1
    call val_from_i64
    mov rdi, [rbp - EITN_SELF]
    mov rdi, [rdi + PyElementIterObject.ei_stack]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_item
    jmp .push_ch1

.chk_text:
    mov rax, [rbp - EITN_ITEM]
    mov rsi, [rax + PyElementObject.el_text]
    test rsi, rsi
    jz .drop_elem
    lea rcx, [rel none_singleton]
    cmp rsi, rcx
    je .drop_elem
    ; Hold strong ref on text across obj_is_true (test_lost_text)
    INCREF_V rsi, rcx
    mov [rbp - EITN_TEXT], rsi
    mov rdi, rsi
    call obj_is_true                    ; err: checked after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - EITN_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_text
    test eax, eax
    jz .drop_text
    mov rax, [rbp - EITN_TEXT]
    leave
    ret
.fail_text:
    mov rax, [rbp - EITN_TEXT]
    DECREF_V rax, rcx
    jmp .exhausted
.drop_text:
    mov rax, [rbp - EITN_TEXT]
    DECREF_V rax, rcx
    jmp .loop
.drop_elem:
    mov rax, [rbp - EITN_ITEM]
    DECREF_V rax, rcx
    jmp .loop

.yield_item:
    mov rax, [rbp - EITN_ITEM]
    leave
    ret
.fail_item:
    mov rax, [rbp - EITN_ITEM]
    DECREF_V rax, rcx
.exhausted:
    xor eax, eax
    leave
    ret
END_FUNC et_iter_next

;; ============================================================================
;; SubElement(parent, tag, attrib={}, **extra) -> Element or 0
;; ============================================================================
SE_ARGS   equ 8
SE_NPOS   equ 16
SE_KWN    equ 24
SE_PARENT equ 32
SE_TAG    equ 40
SE_ATTR   equ 48
SE_ELEM   equ 56
SE_METH   equ 64
SE_STR    equ 72
SE_CA1    equ 80                        ; call args[1]
SE_CA0    equ 88                        ; call args[0] (lowest addr)
SE_FRAME  equ 96                        ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL et_subelement_fn, SE_FRAME
    mov [rbp - SE_ARGS], rdi
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - SE_KWN], rax
    xor ecx, ecx
    test rax, rax
    jz .no_kw
    mov rcx, [rax + PyTupleObject.ob_size]
.no_kw:
    mov rax, rsi
    sub rax, rcx
    mov [rbp - SE_NPOS], rax
    cmp rax, 2
    jb .too_few
    cmp rax, 3
    ja .too_many

    mov r8, [rbp - SE_ARGS]
    mov rax, [r8]
    mov [rbp - SE_PARENT], rax
    mov rax, [r8 + 8]
    mov [rbp - SE_TAG], rax

    xor edi, edi
    cmp qword [rbp - SE_NPOS], 3
    jb .do_merge
    mov rdi, [r8 + 16]
.do_merge:
    mov rsi, [rbp - SE_KWN]
    mov rax, [rbp - SE_NPOS]
    lea rdx, [r8 + rax*8]
    call et_merge_attrib
    ERR_NULL .fail
    mov [rbp - SE_ATTR], rax

    ; Fast path when parent is exact Element: allocate directly and append
    mov r8, [rbp - SE_PARENT]
    V_TEST_PTR r8, rax
    ja .slow_parent
    test r8, r8
    jz .slow_parent
    lea rcx, [rel et_element_type]
    cmp [r8 + PyObject.ob_type], rcx
    jne .slow_parent

    mov rdi, rcx
    call et_element_alloc
    ERR_NULL .fail_attr
    mov [rbp - SE_ELEM], rax
    mov rdx, [rbp - SE_TAG]
    INCREF_V rdx, rcx
    mov r9, [rax + PyElementObject.el_tag]
    mov [rax + PyElementObject.el_tag], rdx
    XDECREF_V r9, rcx
    mov rax, [rbp - SE_ELEM]
    mov rdx, [rbp - SE_ATTR]
    mov [rax + PyElementObject.el_attrib], rdx

    mov rdi, [rbp - SE_PARENT]
    call et_ensure_children
    mov rdi, rax
    mov rsi, [rbp - SE_ELEM]
    call list_append
    ERR_M1 .fail_elem
    mov rax, [rbp - SE_ELEM]
    leave
    ret

.slow_parent:
    ; elem = parent.makeelement(tag, attrib); parent.append(elem)
    lea rdi, [rel et_n_makeelement]
    call str_from_cstr_heap
    mov [rbp - SE_STR], rax
    mov rdi, [rbp - SE_PARENT]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - SE_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .no_make
    mov [rbp - SE_METH], rax
    mov rcx, [rbp - SE_TAG]
    mov [rbp - SE_CA0], rcx
    mov rcx, [rbp - SE_ATTR]
    mov [rbp - SE_CA1], rcx
    mov rdi, rax
    lea rsi, [rbp - SE_CA0]
    mov edx, 2
    call obj_call_n                     ; err: checked via test rax, rax after decrefs
    push rax
    sub rsp, 8
    mov rax, [rbp - SE_METH]
    DECREF_V rax, rcx
    mov rdi, [rbp - SE_ATTR]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .fail
    mov [rbp - SE_ELEM], rax

    lea rdi, [rel et_n_append]
    call str_from_cstr_heap
    mov [rbp - SE_STR], rax
    mov rdi, [rbp - SE_PARENT]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - SE_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .no_append
    mov [rbp - SE_METH], rax
    mov rcx, [rbp - SE_ELEM]
    mov [rbp - SE_CA0], rcx
    mov rdi, rax
    lea rsi, [rbp - SE_CA0]
    mov edx, 1
    call obj_call_n                     ; err: checked via test rax, rax after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - SE_METH]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_NULL .fail_elem
    DECREF_V rax, rcx
    mov rax, [rbp - SE_ELEM]
    leave
    ret

.no_make:
    mov rdi, [rbp - SE_ATTR]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    FAIL exc_TypeError_type, "SubElement() argument 1 must be Element", .fail
.no_append:
    mov rax, [rbp - SE_ELEM]
    DECREF_V rax, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    FAIL exc_TypeError_type, "SubElement() parent has no append method", .fail
.fail_elem:
    mov rax, [rbp - SE_ELEM]
    DECREF_V rax, rcx
    jmp .fail
.fail_attr:
    mov rdi, [rbp - SE_ATTR]
    call obj_decref
    jmp .fail
.too_few:
    FAIL exc_TypeError_type, "SubElement() takes at least 2 arguments", .fail
.too_many:
    FAIL exc_TypeError_type, "SubElement() takes at most 3 positional arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_subelement_fn

;; ============================================================================
;; _set_factories(comment_factory, pi_factory) -> (old_comment, old_pi)
;; ============================================================================
SF_OLD0   equ 8
SF_OLD1   equ 16
SF_FRAME  equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL et_set_factories_fn, SF_FRAME
    NO_KEYWORDS_RET "_set_factories() takes no keyword arguments", .fail
    mov r8, [rdi]                       ; new comment_factory
    mov r9, [rdi + 8]                   ; new pi_factory
    INCREF_V r8, rcx
    INCREF_V r9, rcx

    mov rax, [rel et_comment_factory]
    mov [rel et_comment_factory], r8
    test rax, rax
    jnz .have0
    lea rax, [rel none_singleton]
    INCREF rax
.have0:
    mov [rbp - SF_OLD0], rax

    mov rax, [rel et_pi_factory]
    mov [rel et_pi_factory], r9
    test rax, rax
    jnz .have1
    lea rax, [rel none_singleton]
    INCREF rax
.have1:
    mov [rbp - SF_OLD1], rax

    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - SF_OLD0]
    mov [rcx], rdx
    mov rdx, [rbp - SF_OLD1]
    mov [rcx + 8], rdx
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_set_factories_fn

;; ============================================================================
;; et_make_parseerror_type() -> PyTypeObject* (ParseError(SyntaxError)) or 0
;; ============================================================================
MPE_NAME  equ 8
MPE_BASES equ 16
MPE_NS    equ 24
MPE_KEY   equ 32
MPE_VAL   equ 40
MPE_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_make_parseerror_type, MPE_FRAME
    lea rdi, [rel et_n_ParseError]
    call str_from_cstr_heap
    mov [rbp - MPE_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - MPE_BASES], rax
    lea rcx, [rel exc_SyntaxError_type]
    INCREF rcx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    call dict_new
    mov [rbp - MPE_NS], rax

    lea rdi, [rel et_n_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - MPE_KEY], rax
    lea rdi, [rel et_n_et_mod]
    call str_from_cstr_heap
    mov [rbp - MPE_VAL], rax
    mov rdi, [rbp - MPE_NS]
    mov rsi, [rbp - MPE_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MPE_KEY]
    call obj_decref
    mov rdi, [rbp - MPE_VAL]
    call obj_decref

    lea rdi, [rel et_n_dunder_qname]
    call str_from_cstr_heap
    mov [rbp - MPE_KEY], rax
    mov rdi, [rbp - MPE_NS]
    mov rsi, rax
    mov rdx, [rbp - MPE_NAME]
    call dict_set_str
    mov rdi, [rbp - MPE_KEY]
    call obj_decref

    mov rdi, [rbp - MPE_NAME]
    mov rsi, [rbp - MPE_BASES]
    mov rdx, [rbp - MPE_NS]
    call type_from_parts
    push rax
    sub rsp, 8
    mov rdi, [rbp - MPE_NAME]
    call obj_decref
    mov rdi, [rbp - MPE_BASES]
    call obj_decref
    ; MPE_NS ownership was consumed by type_from_parts.
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC et_make_parseerror_type

;; ============================================================================
;; et_add_getset(rdi = dict, rsi = name, rdx = getter, rcx = setter, r8 = owner) -> void
;; ============================================================================
AGS_DICT  equ 8
AGS_GET   equ 16
AGS_SET   equ 24
AGS_OWN   equ 32
AGS_KEY   equ 40
AGS_VAL   equ 48
AGS_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
global et_add_getset
DEF_FUNC et_add_getset, AGS_FRAME
    mov [rbp - AGS_DICT], rdi
    mov [rbp - AGS_GET], rdx
    mov [rbp - AGS_SET], rcx
    mov [rbp - AGS_OWN], r8
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - AGS_KEY], rax
    mov rdi, [rbp - AGS_GET]
    mov rsi, [rbp - AGS_SET]
    mov rdx, rax
    call getset_descr_new
    mov [rbp - AGS_VAL], rax
    mov rcx, [rbp - AGS_OWN]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, [rbp - AGS_DICT]
    mov rsi, [rbp - AGS_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - AGS_KEY]
    call obj_decref
    mov rdi, [rbp - AGS_VAL]
    call obj_decref
    leave
    ret
END_FUNC et_add_getset

;; ============================================================================
;; elementtree_module_create() -> PyModuleObject* (_elementtree)
;; ============================================================================
EMC_KEY   equ 8
EMC_VAL   equ 16
EMC_MODN  equ 24
EMC_FRAME equ 32                        ; + 2 pushes = 48, 16-aligned
global elementtree_module_create
DEF_FUNC elementtree_module_create, EMC_FRAME
    push rbx
    push r12

    ; 1. Populate et_element_type.tp_dict
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel et_element_dunder_new]
    call add_new_staticmethod

    mov rdi, rbx
    lea rsi, [rel et_n_init]
    lea rdx, [rel et_element_m_init]
    mov ecx, 2
    mov r8, -1
    extern add_method_to_dict_checked_kw
    call add_method_to_dict_checked_kw

    ; Dunder methods (needed for subclass slot inheritance, e.g. sequence iter)
    mov rdi, rbx
    lea rsi, [rel et_n_getitem]
    lea rdx, [rel et_m_getitem]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_setitem]
    lea rdx, [rel et_m_setitem]
    mov ecx, 3
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_delitem]
    lea rdx, [rel et_m_delitem]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_len]
    lea rdx, [rel et_m_len]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_bool]
    lea rdx, [rel et_m_bool]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_repr]
    lea rdx, [rel et_m_repr]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    ; Getsets: tag, text, tail, attrib
    mov rdi, rbx
    lea rsi, [rel et_a_tag]
    lea rdx, [rel et_get_tag]
    lea rcx, [rel et_set_tag]
    lea r8, [rel et_element_type]
    call et_add_getset

    mov rdi, rbx
    lea rsi, [rel et_a_text]
    lea rdx, [rel et_get_text]
    lea rcx, [rel et_set_text]
    lea r8, [rel et_element_type]
    call et_add_getset

    mov rdi, rbx
    lea rsi, [rel et_a_tail]
    lea rdx, [rel et_get_tail]
    lea rcx, [rel et_set_tail]
    lea r8, [rel et_element_type]
    call et_add_getset

    mov rdi, rbx
    lea rsi, [rel et_a_attrib]
    lea rdx, [rel et_get_attrib]
    lea rcx, [rel et_set_attrib]
    lea r8, [rel et_element_type]
    call et_add_getset

    ; Register remaining Element methods (elementtree_ops.asm)
    mov rdi, rbx
    call et_init_element_methods

    lea rax, [rel et_element_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 2. Populate TreeBuilder and XMLParser types (elementtree_parser.asm)
    call et_init_parser_types

    ; 3. Create ParseError(SyntaxError)
    call et_make_parseerror_type
    test rax, rax
    jz .fail
    mov [rel et_parseerror_type], rax
    INCREF rax

    ; 4. Build _elementtree module dict
    call dict_new
    mov r12, rax

    lea rdi, [rel et_n_module]
    call str_from_cstr_heap
    mov [rbp - EMC_MODN], rax

    ; Element
    lea rdi, [rel et_n_Element]
    call str_from_cstr_heap
    mov [rbp - EMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel et_element_type]
    call dict_set_str
    mov rdi, [rbp - EMC_KEY]
    call obj_decref

    ; TreeBuilder
    lea rdi, [rel et_n_TreeBuilder]
    call str_from_cstr_heap
    mov [rbp - EMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel et_treebuilder_type]
    call dict_set_str
    mov rdi, [rbp - EMC_KEY]
    call obj_decref

    ; XMLParser
    lea rdi, [rel et_n_XMLParser]
    call str_from_cstr_heap
    mov [rbp - EMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel et_xmlparser_type]
    call dict_set_str
    mov rdi, [rbp - EMC_KEY]
    call obj_decref

    ; ParseError
    lea rdi, [rel et_n_ParseError]
    call str_from_cstr_heap
    mov [rbp - EMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rel et_parseerror_type]
    call dict_set_str
    mov rdi, [rbp - EMC_KEY]
    call obj_decref
    mov rdi, [rel et_parseerror_type]
    call obj_decref

    ; SubElement (with __module__ = "_elementtree")
    lea rdi, [rel et_subelement_fn]
    lea rsi, [rel et_n_SubElement]
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov [rbp - EMC_VAL], rax
    mov rcx, [rbp - EMC_MODN]
    INCREF rcx
    mov [rax + PyBuiltinObject.func_module], rcx
    lea rdi, [rel et_n_SubElement]
    call str_from_cstr_heap
    mov [rbp - EMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - EMC_VAL]
    call dict_set_str
    mov rdi, [rbp - EMC_KEY]
    call obj_decref
    mov rdi, [rbp - EMC_VAL]
    call obj_decref

    ; _set_factories (with __module__ = "_elementtree")
    lea rdi, [rel et_set_factories_fn]
    lea rsi, [rel et_n_set_factories]
    mov edx, 2
    mov ecx, 2
    call builtin_func_new_checked
    mov [rbp - EMC_VAL], rax
    mov rcx, [rbp - EMC_MODN]
    INCREF rcx
    mov [rax + PyBuiltinObject.func_module], rcx
    lea rdi, [rel et_n_set_factories]
    call str_from_cstr_heap
    mov [rbp - EMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - EMC_VAL]
    call dict_set_str
    mov rdi, [rbp - EMC_KEY]
    call obj_decref
    mov rdi, [rbp - EMC_VAL]
    call obj_decref

    ; Wrap dict in PyModuleObject
    mov rdi, [rbp - EMC_MODN]
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - EMC_MODN]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC elementtree_module_create

section .data
align 8
et_elem_number_methods:
    times PyNumberMethods.nb_bool db 0
    dq et_elem_bool
    times (PyNumberMethods_size - PyNumberMethods.nb_bool - 8) db 0

align 8
et_elem_mapping_methods:
    dq et_elem_length                   ; mp_length
    dq et_elem_subscript                ; mp_subscript
    dq et_elem_ass_subscript            ; mp_ass_subscript

align 8
global et_element_type
et_element_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq et_elem_tp_name                  ; tp_name
    dq PyElementObject_size             ; tp_basicsize
    dq et_element_dealloc               ; tp_dealloc
    dq et_element_repr                  ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq instance_getattr                 ; tp_getattr
    dq instance_setattr                 ; tp_setattr
    dq 0                                ; tp_richcompare
    dq et_elem_tp_iter                  ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init (in tp_dict)
    dq type_call                        ; tp_new (dispatches __new__ + __init__)
    dq et_elem_number_methods           ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq et_elem_mapping_methods          ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in elementtree_module_create)
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                                ; tp_bases
    dq et_element_traverse              ; tp_traverse
    dq et_element_clear_slot            ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version

align 8
et_iter_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq et_iter_tp_name                  ; tp_name
    dq PyElementIterObject_size         ; tp_basicsize
    dq et_iter_dealloc                  ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq et_iter_self                     ; tp_iter
    dq et_iter_next                     ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new (non-instantiable!)
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC                ; tp_flags
    dq 0                                ; tp_bases
    dq et_iter_traverse                 ; tp_traverse
    dq et_iter_clear_slot               ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version

section .rodata
et_n_module:        db "_elementtree", 0
et_n_et_mod:        db "xml.etree.ElementTree", 0
et_elem_tp_name:    db "xml.etree.ElementTree.Element", 0
et_iter_tp_name:    db "_elementtree._element_iterator", 0
et_n_Element:       db "Element", 0
et_n_SubElement:    db "SubElement", 0
et_n_TreeBuilder:   db "TreeBuilder", 0
et_n_XMLParser:     db "XMLParser", 0
et_n_ParseError:    db "ParseError", 0
et_n_set_factories: db "_set_factories", 0
et_n_init:          db "__init__", 0
et_n_getitem:       db "__getitem__", 0
et_n_setitem:       db "__setitem__", 0
et_n_delitem:       db "__delitem__", 0
et_n_len:           db "__len__", 0
et_n_bool:          db "__bool__", 0
et_n_repr:          db "__repr__", 0
et_n_makeelement:   db "makeelement", 0
et_n_append:        db "append", 0
et_n_dunder_mod:    db "__module__", 0
et_n_dunder_qname:  db "__qualname__", 0
et_a_tag:           db "tag", 0
et_a_text:          db "text", 0
et_a_tail:          db "tail", 0
et_a_attrib:        db "attrib", 0
et_s_repr_pre:      db "<Element ", 0
et_s_repr_suf:      db " at 0x%lx>", 0
et_s_bool_warn:     db "Testing an element's truth value will always return True in future versions.  Use specific 'len(elem)' or 'elem is not None' test instead.", 0
et_s_bad_attrib:    db "attrib must be dict, not %s", 0
et_s_t_int:         db "int", 0
et_s_t_float:       db "float", 0
et_s_t_other:       db "object", 0
