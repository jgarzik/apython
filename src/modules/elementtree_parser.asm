; elementtree_parser.asm - native `_elementtree.TreeBuilder` and
; `_elementtree.XMLParser` (directly over libexpat).
;
; Implements:
;   - `TreeBuilder(element_factory=None, *, comment_factory=None,
;                  pi_factory=None, insert_comments=False, insert_pis=False)`
;     with start, end, data, comment, pi, close.
;   - `XMLParser(*, target=None, encoding=None)`
;     with feed, close, flush, _parse_whole, _setevents, target, entity, version.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern XML_ErrorString
extern XML_ExpatVersion
extern XML_GetCurrentColumnNumber
extern XML_GetCurrentLineNumber
extern XML_GetErrorCode
extern XML_Parse
extern XML_ParserCreateNS
extern XML_ParserFree
extern XML_SetCharacterDataHandler
extern XML_SetCommentHandler
extern XML_SetDefaultHandlerExpand
extern XML_SetEncoding
extern XML_SetEndElementHandler
extern XML_SetEndNamespaceDeclHandler
extern XML_SetProcessingInstructionHandler
extern XML_SetStartDoctypeDeclHandler
extern XML_SetStartElementHandler
extern XML_SetStartNamespaceDeclHandler
extern XML_SetUnknownEncodingHandler
extern XML_SetUserData
extern XML_StopParser
extern dlsym
extern bytes_type
extern import_module
extern obj_repr
extern runtime_warn
extern str_concat
extern sys_modules_dict
extern add_method_to_dict_checked
extern add_new_staticmethod
extern ap_free
extern ap_malloc
extern ap_memcpy
extern snprintf
extern ap_strcmp
extern ap_strlen
extern bool_false
extern bool_true
extern bytes_like_ptr_len
extern call_iternext
extern dict_get
extern dict_new
extern dict_set
extern dict_set_str
extern et_add_getset
extern et_comment_factory
extern et_element_alloc
extern et_element_type
extern et_ensure_children
extern et_is_element
extern et_parseerror_type
extern et_pi_factory
extern exc_AssertionError_type
extern exc_AttributeError_type
extern exc_IndexError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_install
extern exc_new
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern get_iterator
extern instance_getattr
extern instance_setattr
extern list_append
extern list_type
extern list_new
extern math_bind_kw_named
extern none_singleton
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern obj_richcompare_bool
extern set_exception
extern str_from_cstr_heap
extern str_new_heap
extern tuple_new
extern type_call
extern type_stamp_methods
extern type_type

; Mirror of PyElementObject from elementtree.asm
struc PyElementObject
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .el_tag:        resq 1
    .el_text:       resq 1
    .el_tail:       resq 1
    .el_attrib:     resq 1
    .el_children:   resq 1
endstruc

; PyTreeBuilderObject (104 bytes, GC-tracked, basetype)
struc PyTreeBuilderObject
    .ob_ref_local:       resd 1 ; +0
    .ob_ref_shared:      resd 1 ; +4
    .ob_tid:             resd 1 ; +8
    .ob_mutex:           resd 1 ; +12
    .ob_type:            resq 1 ; +16
    .tb_factory:         resq 1 ; +24  owned Value (Element or custom factory)
    .tb_comment_factory: resq 1 ; +32  owned Value
    .tb_pi_factory:      resq 1 ; +40  owned Value
    .tb_data:            resq 1 ; +48  owned PyListObject* of str chunks
    .tb_elem:            resq 1 ; +56  owned PyListObject* element stack
    .tb_last:            resq 1 ; +64  owned Value (None or Element)
    .tb_root:            resq 1 ; +72  owned Value (None or root Element)
    .tb_tail:            resq 1 ; +80  0 = text, 1 = tail
    .tb_ins_comments:    resq 1 ; +88  0 or 1
    .tb_ins_pis:         resq 1 ; +96  0 or 1
endstruc

; PyXmlParserObject (88 bytes, GC-tracked, basetype)
struc PyXmlParserObject
    .ob_ref_local:  resd 1      ; +0
    .ob_ref_shared: resd 1      ; +4
    .ob_tid:        resd 1      ; +8
    .ob_mutex:      resd 1      ; +12
    .ob_type:       resq 1      ; +16
    .xp_parser:     resq 1      ; +24  XML_Parser handle or 0
    .xp_target:     resq 1      ; +32  owned Value or 0 (uninitialized -> None)
    .xp_entity:     resq 1      ; +40  owned PyDictObject* or 0
    .xp_names:      resq 1      ; +48  owned PyDictObject* fixname cache
    .xp_events:     resq 1      ; +56  owned PyListObject* or 0 (_setevents)
    .xp_ev_flags:   resq 1      ; +64  event bitmask
    .xp_err:        resq 1      ; +72  1 if callback raised Python exception
    .xp_ev_seen:    resq 1      ; +80  reserved
endstruc

EV_START    equ 0x01
EV_END      equ 0x02
EV_START_NS equ 0x04
EV_END_NS   equ 0x08
EV_COMMENT  equ 0x10
EV_PI       equ 0x20

section .text

;; ============================================================================
;; Helper: et_set_attr_cstr(rdi = obj, rsi = attr_cstr, rdx = val Value) -> int (0/-1)
;; Sets attribute via tp_setattr (used for ParseError.code/position and
;; custom TreeBuilder elements).
;; ============================================================================
SAC_OBJ   equ 8
SAC_VAL   equ 16
SAC_STR   equ 24
SAC_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL et_set_attr_cstr, SAC_FRAME
    mov [rbp - SAC_OBJ], rdi
    mov [rbp - SAC_VAL], rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - SAC_STR], rax
    mov rdi, [rbp - SAC_OBJ]
    mov rcx, [rdi + PyObject.ob_type]
    mov r8, [rcx + PyTypeObject.tp_setattr]
    test r8, r8
    jz .use_inst
    mov rsi, rax
    mov rdx, [rbp - SAC_VAL]
    call r8
    jmp .done
.use_inst:
    mov rsi, rax
    mov rdx, [rbp - SAC_VAL]
    call instance_setattr               ; err: returned directly after decref
.done:
    push rax
    sub rsp, 8
    mov rdi, [rbp - SAC_STR]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC et_set_attr_cstr

;; ============================================================================
;; TreeBuilder lifecycle & methods
;; ============================================================================

;; tb_alloc(rdi = cls PyTypeObject*) -> PyTreeBuilderObject* or 0
TBA_CLS   equ 8
TBA_SIZE  equ 16
TBA_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tb_alloc, TBA_FRAME
    mov [rbp - TBA_CLS], rdi
    mov rsi, rdi
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    cmp rdi, PyTreeBuilderObject_size
    jae .sz_ok
    mov rdi, PyTreeBuilderObject_size
.sz_ok:
    mov [rbp - TBA_SIZE], rdi
    call gc_alloc
    test rax, rax
    jz .fail
    mov ecx, 24
    mov rdx, [rbp - TBA_SIZE]
.z_loop:
    cmp rcx, rdx
    jae .init_none
    mov qword [rax + rcx], 0
    add rcx, 8
    jmp .z_loop
.init_none:
    lea rcx, [rel none_singleton]
    INCREF rcx
    mov [rax + PyTreeBuilderObject.tb_last], rcx
    INCREF rcx
    mov [rax + PyTreeBuilderObject.tb_root], rcx
    mov rdx, [rbp - TBA_CLS]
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
END_FUNC tb_alloc

;; tb_clear_fields(rdi = PyTreeBuilderObject*) -> void
TBCF_SELF  equ 8
TBCF_FRAME equ 16                       ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tb_clear_fields, TBCF_FRAME
    mov [rbp - TBCF_SELF], rdi
    mov rax, [rdi + PyTreeBuilderObject.tb_factory]
    mov qword [rdi + PyTreeBuilderObject.tb_factory], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - TBCF_SELF]
    mov rax, [rdi + PyTreeBuilderObject.tb_comment_factory]
    mov qword [rdi + PyTreeBuilderObject.tb_comment_factory], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - TBCF_SELF]
    mov rax, [rdi + PyTreeBuilderObject.tb_pi_factory]
    mov qword [rdi + PyTreeBuilderObject.tb_pi_factory], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - TBCF_SELF]
    mov rax, [rdi + PyTreeBuilderObject.tb_data]
    mov qword [rdi + PyTreeBuilderObject.tb_data], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - TBCF_SELF]
    mov rax, [rdi + PyTreeBuilderObject.tb_elem]
    mov qword [rdi + PyTreeBuilderObject.tb_elem], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - TBCF_SELF]
    mov rax, [rdi + PyTreeBuilderObject.tb_last]
    mov qword [rdi + PyTreeBuilderObject.tb_last], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - TBCF_SELF]
    mov rax, [rdi + PyTreeBuilderObject.tb_root]
    mov qword [rdi + PyTreeBuilderObject.tb_root], 0
    XDECREF_V rax, rcx

    ; Clear subclass slots
    mov rdi, [rbp - TBCF_SELF]
    mov rcx, [rdi + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_basicsize]
    mov r8d, PyTreeBuilderObject_size
.tl:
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
    jmp .tl
.done:
    leave
    ret
END_FUNC tb_clear_fields

;; tb_clear_slot(rdi = PyTreeBuilderObject*) -> int (0)
DEF_FUNC_LOCAL tb_clear_slot
    call tb_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC tb_clear_slot

;; tb_dealloc(rdi = PyTreeBuilderObject*) -> void
DEF_FUNC_LOCAL tb_dealloc, 0            ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call tb_clear_fields
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    mov rdi, r12
    call obj_decref
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC tb_dealloc

;; tb_traverse(rdi = PyTreeBuilderObject*) -> void
DEF_FUNC_LOCAL tb_traverse, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, [rbx + PyTreeBuilderObject.tb_factory]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTreeBuilderObject.tb_comment_factory]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTreeBuilderObject.tb_pi_factory]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTreeBuilderObject.tb_data]
    VISIT_PTR rdi
    mov rdi, [rbx + PyTreeBuilderObject.tb_elem]
    VISIT_PTR rdi
    mov rdi, [rbx + PyTreeBuilderObject.tb_last]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyTreeBuilderObject.tb_root]
    VISIT_V rdi, rax
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR rax
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13d, PyTreeBuilderObject_size
.tl:
    cmp r13, r12
    jae .done
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    add r13, 8
    jmp .tl
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tb_traverse

;; tb_dunder_new(rdi = args, rsi = nargs) -> PyTreeBuilderObject* or 0
DEF_FUNC_LOCAL tb_dunder_new
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rsi, rsi
    jz .missing
    mov rdi, [rdi]
    call tb_alloc
    leave
    ret
.missing:
    FAIL exc_TypeError_type, "TreeBuilder.__new__(): not enough arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_dunder_new

;; ============================================================================
;; tb_m_init(rdi = args, rsi = nargs) -> None or 0
;; TreeBuilder.__init__(self, element_factory=None, *, comment_factory=None,
;;                      pi_factory=None, insert_comments=False, insert_pis=False)
;; ============================================================================
TBI_SELF  equ 8
TBI_ARGS  equ 16
TBI_KW4   equ 24                        ; insert_pis      (out[4])
TBI_KW3   equ 32                        ; insert_comments (out[3])
TBI_KW2   equ 40                        ; pi_factory      (out[2])
TBI_KW1   equ 48                        ; comment_factory (out[1])
TBI_KW0   equ 56                        ; element_factory (out[0], lowest addr)
TBI_FRAME equ 64                        ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL tb_m_init, TBI_FRAME
    mov rax, [rdi]
    mov [rbp - TBI_SELF], rax
    add rdi, 8
    dec rsi
    mov [rbp - TBI_ARGS], rdi
    mov qword [rbp - TBI_KW0], 0
    mov qword [rbp - TBI_KW1], 0
    mov qword [rbp - TBI_KW2], 0
    mov qword [rbp - TBI_KW3], 0
    mov qword [rbp - TBI_KW4], 0

    lea rdx, [rel tb_init_kwnames]
    lea rcx, [rbp - TBI_KW0]
    lea r8, [rel etp_n_TreeBuilder]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 1
    ja .too_many
    test rax, rax
    jz .chk_vals
    cmp qword [rbp - TBI_KW0], 0
    jne .dup
    mov r8, [rbp - TBI_ARGS]
    mov rdx, [r8]
    mov [rbp - TBI_KW0], rdx

.chk_vals:
    ; Reset data and elem lists
    xor edi, edi
    call list_new
    mov rcx, [rbp - TBI_SELF]
    mov rdx, [rcx + PyTreeBuilderObject.tb_data]
    mov [rcx + PyTreeBuilderObject.tb_data], rax
    XDECREF_V rdx, r8

    xor edi, edi
    call list_new
    mov rcx, [rbp - TBI_SELF]
    mov rdx, [rcx + PyTreeBuilderObject.tb_elem]
    mov [rcx + PyTreeBuilderObject.tb_elem], rax
    XDECREF_V rdx, r8

    mov rcx, [rbp - TBI_SELF]
    lea rdx, [rel none_singleton]
    INCREF rdx
    mov rax, [rcx + PyTreeBuilderObject.tb_last]
    mov [rcx + PyTreeBuilderObject.tb_last], rdx
    XDECREF_V rax, r8
    mov rcx, [rbp - TBI_SELF]
    lea rdx, [rel none_singleton]
    INCREF rdx
    mov rax, [rcx + PyTreeBuilderObject.tb_root]
    mov [rcx + PyTreeBuilderObject.tb_root], rdx
    XDECREF_V rax, r8
    mov rcx, [rbp - TBI_SELF]
    mov qword [rcx + PyTreeBuilderObject.tb_tail], 0

    ; element_factory (default et_element_type)
    mov rax, [rbp - TBI_KW0]
    test rax, rax
    jz .def_ef
    lea rdx, [rel none_singleton]
    cmp rax, rdx
    jne .set_ef
.def_ef:
    lea rax, [rel et_element_type]
.set_ef:
    INCREF_V rax, r8
    mov rcx, [rbp - TBI_SELF]
    mov rdx, [rcx + PyTreeBuilderObject.tb_factory]
    mov [rcx + PyTreeBuilderObject.tb_factory], rax
    XDECREF_V rdx, r8

    ; comment_factory (default et_comment_factory)
    mov rax, [rbp - TBI_KW1]
    test rax, rax
    jz .def_cf
    lea rdx, [rel none_singleton]
    cmp rax, rdx
    jne .set_cf
.def_cf:
    mov rax, [rel et_comment_factory]
    test rax, rax
    jnz .set_cf
    lea rax, [rel none_singleton]
.set_cf:
    INCREF_V rax, r8
    mov rcx, [rbp - TBI_SELF]
    mov rdx, [rcx + PyTreeBuilderObject.tb_comment_factory]
    mov [rcx + PyTreeBuilderObject.tb_comment_factory], rax
    XDECREF_V rdx, r8

    ; pi_factory (default et_pi_factory)
    mov rax, [rbp - TBI_KW2]
    test rax, rax
    jz .def_pf
    lea rdx, [rel none_singleton]
    cmp rax, rdx
    jne .set_pf
.def_pf:
    mov rax, [rel et_pi_factory]
    test rax, rax
    jnz .set_pf
    lea rax, [rel none_singleton]
.set_pf:
    INCREF_V rax, r8
    mov rcx, [rbp - TBI_SELF]
    mov rdx, [rcx + PyTreeBuilderObject.tb_pi_factory]
    mov [rcx + PyTreeBuilderObject.tb_pi_factory], rax
    XDECREF_V rdx, r8

    ; insert_comments / insert_pis
    mov rcx, [rbp - TBI_SELF]
    mov qword [rcx + PyTreeBuilderObject.tb_ins_comments], 0
    mov rdi, [rbp - TBI_KW3]
    test rdi, rdi
    jz .chk_ipis
    call obj_is_true
    ERR_M1 .fail
    mov rcx, [rbp - TBI_SELF]
    mov [rcx + PyTreeBuilderObject.tb_ins_comments], rax
.chk_ipis:
    mov rcx, [rbp - TBI_SELF]
    mov qword [rcx + PyTreeBuilderObject.tb_ins_pis], 0
    mov rdi, [rbp - TBI_KW4]
    test rdi, rdi
    jz .done
    call obj_is_true
    ERR_M1 .fail
    mov rcx, [rbp - TBI_SELF]
    mov [rcx + PyTreeBuilderObject.tb_ins_pis], rax

.done:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.too_many:
    FAIL exc_TypeError_type, "TreeBuilder() takes at most 1 positional argument", .fail
.dup:
    FAIL exc_TypeError_type, "TreeBuilder() got multiple values for argument 'element_factory'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_m_init

;; ============================================================================
;; tb_flush(rdi = PyTreeBuilderObject*) -> int (0 ok, -1 error)
;; Joins tb_data chunks and assigns to tb_last.tail (if tb_tail) or tb_last.text.
;; Fails: -1
;; ============================================================================
TBF_SELF  equ 8
TBF_DATA  equ 16
TBF_TOT   equ 24
TBF_BUF   equ 32
TBF_STR   equ 40
TBF_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL tb_flush, TBF_FRAME
    mov [rbp - TBF_SELF], rdi
    mov rax, [rdi + PyTreeBuilderObject.tb_data]
    test rax, rax
    jz .ok
    mov rcx, [rax + PyListObject.ob_size]
    test rcx, rcx
    jz .ok
    mov [rbp - TBF_DATA], rax

    ; Replace tb_data with a fresh empty list right away
    xor edi, edi
    call list_new
    mov rdx, [rbp - TBF_SELF]
    mov [rdx + PyTreeBuilderObject.tb_data], rax

    ; If tb_last is None, just drop the buffered chunks
    mov r8, [rdx + PyTreeBuilderObject.tb_last]
    lea r9, [rel none_singleton]
    cmp r8, r9
    je .drop_data

    ; Single-chunk fast path
    mov rax, [rbp - TBF_DATA]
    cmp qword [rax + PyListObject.ob_size], 1
    jne .join_many
    mov r8, [rax + PyListObject.ob_item]
    mov rax, [r8]
    INCREF_V rax, r9
    mov [rbp - TBF_STR], rax
    jmp .assign_text

.join_many:
    ; Sum byte lengths of all str chunks
    mov r8, [rax + PyListObject.ob_item]
    mov r9, [rax + PyListObject.ob_size]
    xor ecx, ecx
    xor r10d, r10d
.sum_loop:
    cmp rcx, r9
    jae .alloc_join
    mov r11, [r8 + rcx*8]
    V_TEST_PTR r11, rax
    ja .bad_data
    mov rax, [r11 + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_data
    add r10, [r11 + PyStrObject.ob_size]
    inc rcx
    jmp .sum_loop

.alloc_join:
    mov [rbp - TBF_TOT], r10
    mov rdi, r10
    test rdi, rdi
    jnz .do_malloc
    mov edi, 1
.do_malloc:
    call ap_malloc
    test rax, rax
    jz .fail_data
    mov [rbp - TBF_BUF], rax

    ; Copy all chunks
    mov r8, [rbp - TBF_DATA]
    mov r9, [r8 + PyListObject.ob_size]
    xor ecx, ecx
    mov rdi, rax
.cp_loop:
    cmp rcx, r9
    jae .make_str
    push rcx
    push r9
    push rdi
    sub rsp, 8
    mov r8, [rbp - TBF_DATA]
    mov r8, [r8 + PyListObject.ob_item]
    mov r11, [r8 + rcx*8]
    lea rsi, [r11 + PyStrObject.data]
    mov rdx, [r11 + PyStrObject.ob_size]
    push rdx
    sub rsp, 8
    call ap_memcpy
    add rsp, 8
    pop rdx
    add rsp, 8
    pop rdi
    add rdi, rdx
    pop r9
    pop rcx
    inc rcx
    jmp .cp_loop

.make_str:
    mov rdi, [rbp - TBF_BUF]
    mov rsi, [rbp - TBF_TOT]
    call str_new_heap
    mov [rbp - TBF_STR], rax
    mov rdi, [rbp - TBF_BUF]
    call ap_free

.assign_text:
    mov rdi, [rbp - TBF_DATA]
    call obj_decref

    mov r8, [rbp - TBF_SELF]
    mov rdi, [r8 + PyTreeBuilderObject.tb_last]
    ; Fast path when tb_last is exact Element
    lea rcx, [rel et_element_type]
    cmp [rdi + PyObject.ob_type], rcx
    jne .slow_set
    mov rax, [rbp - TBF_STR]
    cmp qword [r8 + PyTreeBuilderObject.tb_tail], 0
    jne .fast_tail
    mov rdx, [rdi + PyElementObject.el_text]
    mov [rdi + PyElementObject.el_text], rax
    XDECREF_V rdx, rcx
    jmp .ok
.fast_tail:
    mov rdx, [rdi + PyElementObject.el_tail]
    mov [rdi + PyElementObject.el_tail], rax
    XDECREF_V rdx, rcx
    jmp .ok

.slow_set:
    lea rsi, [rel etp_a_text]
    cmp qword [r8 + PyTreeBuilderObject.tb_tail], 0
    je .do_slow_set
    lea rsi, [rel etp_a_tail]
.do_slow_set:
    mov rdx, [rbp - TBF_STR]
    call et_set_attr_cstr
    push rax
    sub rsp, 8
    mov rax, [rbp - TBF_STR]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    js .fail
.ok:
    xor eax, eax
    leave
    ret
.drop_data:
    mov rdi, [rbp - TBF_DATA]
    call obj_decref
    xor eax, eax
    leave
    ret
.bad_data:
    SET_EXC exc_TypeError_type, "expected str in TreeBuilder data"
.fail_data:
    mov rdi, [rbp - TBF_DATA]
    call obj_decref
.fail:
    mov rax, -1
    leave
    ret
END_FUNC tb_flush

;; tb_m_data(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL tb_m_data
    NO_KEYWORDS_RET "data() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rsi, [rdi + 8]
    mov rdi, [rax + PyTreeBuilderObject.tb_data]
    test rdi, rdi
    jz .not_init
    call list_append
    ERR_M1 .fail
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.not_init:
    FAIL exc_ValueError_type, "TreeBuilder not initialized", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_m_data

;; ============================================================================
;; tb_m_start(rdi = args, rsi = nargs) -> Element or 0
;; TreeBuilder.start(self, tag, attrs)
;; ============================================================================
TBS_SELF  equ 8
TBS_TAG   equ 16
TBS_ATTR  equ 24
TBS_ELEM  equ 32
TBS_A1    equ 40                        ; attrs (args[1])
TBS_A0    equ 48                        ; tag   (args[0], lowest addr)
TBS_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL tb_m_start, TBS_FRAME
    NO_KEYWORDS_RET "start() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - TBS_SELF], rax
    mov rcx, [rdi + 8]
    mov [rbp - TBS_TAG], rcx
    mov rdx, [rdi + 16]
    mov [rbp - TBS_ATTR], rdx

    mov rdi, rax
    call tb_flush
    ERR_M1 .fail

    ; Create elem = self.tb_factory(tag, attrs)
    mov r8, [rbp - TBS_SELF]
    mov rdi, [r8 + PyTreeBuilderObject.tb_factory]
    mov rcx, [rbp - TBS_TAG]
    mov [rbp - TBS_A0], rcx
    mov rcx, [rbp - TBS_ATTR]
    mov [rbp - TBS_A1], rcx
    lea rsi, [rbp - TBS_A0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - TBS_ELEM], rax

    ; If tb_elem stack non-empty: tb_elem[-1].append(elem)
    ; Else if tb_root is None: tb_root = elem
    mov r8, [rbp - TBS_SELF]
    mov r9, [r8 + PyTreeBuilderObject.tb_elem]
    mov rcx, [r9 + PyListObject.ob_size]
    test rcx, rcx
    jz .maybe_root

    mov r10, [r9 + PyListObject.ob_item]
    mov rdi, [r10 + rcx*8 - 8]          ; parent = tb_elem[-1]
    lea r11, [rel et_element_type]
    cmp [rdi + PyObject.ob_type], r11
    jne .slow_append
    call et_ensure_children
    mov rdi, rax
    mov rsi, [rbp - TBS_ELEM]
    call list_append
    ERR_M1 .fail_elem
    jmp .push_elem

.slow_append:
    push rdi
    sub rsp, 8
    lea rdi, [rel etp_n_append]
    call str_from_cstr_heap
    mov r10, rax
    add rsp, 8
    pop rdi
    push r10
    sub rsp, 8
    mov rsi, r10
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov r11, rax
    add rsp, 8
    pop rdi
    push r11
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .fail_elem
    push rdi
    sub rsp, 8
    mov rax, [rbp - TBS_ELEM]
    mov [rbp - TBS_A0], rax
    lea rsi, [rbp - TBS_A0]
    mov edx, 1
    call obj_call_n                     ; err: checked via test rax, rax after decref
    mov r10, rax
    add rsp, 8
    pop rax
    push r10
    sub rsp, 8
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_NULL .fail_elem
    DECREF_V rax, rcx
    jmp .push_elem

.maybe_root:
    lea rcx, [rel none_singleton]
    cmp [r8 + PyTreeBuilderObject.tb_root], rcx
    jne .push_elem
    mov rax, [rbp - TBS_ELEM]
    INCREF_V rax, rdx
    mov rdx, [r8 + PyTreeBuilderObject.tb_root]
    mov [r8 + PyTreeBuilderObject.tb_root], rax
    XDECREF_V rdx, rcx

.push_elem:
    mov r8, [rbp - TBS_SELF]
    mov rdi, [r8 + PyTreeBuilderObject.tb_elem]
    mov rsi, [rbp - TBS_ELEM]
    call list_append
    ERR_M1 .fail_elem

    mov r8, [rbp - TBS_SELF]
    mov rax, [rbp - TBS_ELEM]
    INCREF_V rax, rcx
    mov rdx, [r8 + PyTreeBuilderObject.tb_last]
    mov [r8 + PyTreeBuilderObject.tb_last], rax
    XDECREF_V rdx, rcx
    mov r8, [rbp - TBS_SELF]
    mov qword [r8 + PyTreeBuilderObject.tb_tail], 0

    mov rax, [rbp - TBS_ELEM]
    leave
    ret
.fail_elem:
    mov rax, [rbp - TBS_ELEM]
    DECREF_V rax, rcx
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_m_start

;; ============================================================================
;; tb_m_end(rdi = args, rsi = nargs) -> Element or 0
;; TreeBuilder.end(self, tag)
;; ============================================================================
TBE_SELF  equ 8
TBE_TAG   equ 16
TBE_ELEM  equ 24
TBE_ETAG  equ 32
TBE_STR   equ 40
TBE_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL tb_m_end, TBE_FRAME
    NO_KEYWORDS_RET "end() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - TBE_SELF], rax
    mov rcx, [rdi + 8]
    mov [rbp - TBE_TAG], rcx

    mov rdi, rax
    call tb_flush
    ERR_M1 .fail

    ; Pop from tb_elem stack
    mov r8, [rbp - TBE_SELF]
    mov r9, [r8 + PyTreeBuilderObject.tb_elem]
    mov rcx, [r9 + PyListObject.ob_size]
    test rcx, rcx
    jz .empty_pop
    dec rcx
    mov [r9 + PyListObject.ob_size], rcx
    mov r10, [r9 + PyListObject.ob_item]
    mov rax, [r10 + rcx*8]              ; transfers ownership
    mov qword [r10 + rcx*8], 0
    mov [rbp - TBE_ELEM], rax

    ; Verify elem.tag == tag
    lea r11, [rel et_element_type]
    cmp [rax + PyObject.ob_type], r11
    jne .slow_tag
    mov rdi, [rax + PyElementObject.el_tag]
    mov rsi, [rbp - TBE_TAG]
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 checked below
    test eax, eax
    js .fail_elem
    jz .mismatch
    jmp .set_last

.slow_tag:
    lea rdi, [rel etp_a_tag]
    call str_from_cstr_heap
    mov [rbp - TBE_STR], rax
    mov rdi, [rbp - TBE_ELEM]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - TBE_STR]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .fail_elem
    mov [rbp - TBE_ETAG], rax
    mov rdi, rax
    mov rsi, [rbp - TBE_TAG]
    mov edx, PY_EQ
    call obj_richcompare_bool           ; err: checked via eax < 0 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - TBE_ETAG]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test eax, eax
    js .fail_elem
    jz .mismatch

.set_last:
    mov r8, [rbp - TBE_SELF]
    mov rax, [rbp - TBE_ELEM]
    INCREF_V rax, rcx
    mov rdx, [r8 + PyTreeBuilderObject.tb_last]
    mov [r8 + PyTreeBuilderObject.tb_last], rax
    XDECREF_V rdx, rcx
    mov r8, [rbp - TBE_SELF]
    mov qword [r8 + PyTreeBuilderObject.tb_tail], 1

    mov rax, [rbp - TBE_ELEM]
    leave
    ret
.empty_pop:
    FAIL exc_IndexError_type, "pop from empty list", .fail
.mismatch:
    mov rax, [rbp - TBE_ELEM]
    DECREF_V rax, rcx
    FAIL exc_AssertionError_type, "end tag mismatch", .fail
.fail_elem:
    mov rax, [rbp - TBE_ELEM]
    DECREF_V rax, rcx
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_m_end

;; ============================================================================
;; tb_handle_single(rdi = self, rsi = factory, rdx = ins_flag, rcx = args, r8d = nargs)
;;   -> elem or 0
;; Shared helper for TreeBuilder.comment() and TreeBuilder.pi().
;; ============================================================================
THS_SELF  equ 8
THS_INS   equ 16
THS_ELEM  equ 24
THS_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL tb_handle_single, THS_FRAME
    mov [rbp - THS_SELF], rdi
    mov [rbp - THS_INS], rdx

    mov rdi, rsi
    mov rsi, rcx
    mov edx, r8d
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - THS_ELEM], rax

    cmp qword [rbp - THS_INS], 0
    je .ret_elem
    mov rdi, [rbp - THS_SELF]
    call tb_flush
    ERR_M1 .fail_elem

    mov r8, [rbp - THS_SELF]
    mov rax, [rbp - THS_ELEM]
    INCREF_V rax, rcx
    mov rdx, [r8 + PyTreeBuilderObject.tb_last]
    mov [r8 + PyTreeBuilderObject.tb_last], rax
    XDECREF_V rdx, rcx

    mov r8, [rbp - THS_SELF]
    mov r9, [r8 + PyTreeBuilderObject.tb_elem]
    mov rcx, [r9 + PyListObject.ob_size]
    test rcx, rcx
    jz .set_tail
    mov r10, [r9 + PyListObject.ob_item]
    mov rdi, [r10 + rcx*8 - 8]
    call et_ensure_children
    mov rdi, rax
    mov rsi, [rbp - THS_ELEM]
    call list_append
    ERR_M1 .fail_elem
.set_tail:
    mov r8, [rbp - THS_SELF]
    mov qword [r8 + PyTreeBuilderObject.tb_tail], 1
.ret_elem:
    mov rax, [rbp - THS_ELEM]
    leave
    ret
.fail_elem:
    mov rax, [rbp - THS_ELEM]
    DECREF_V rax, rcx
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_handle_single

;; tb_m_comment(rdi = args, rsi = nargs) -> Element or 0
TBC_ARG0  equ 8
TBC_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tb_m_comment, TBC_FRAME
    NO_KEYWORDS_RET "comment() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rcx, [rdi + 8]
    mov [rbp - TBC_ARG0], rcx
    mov rdi, rax
    mov rsi, [rax + PyTreeBuilderObject.tb_comment_factory]
    mov rdx, [rax + PyTreeBuilderObject.tb_ins_comments]
    lea rcx, [rbp - TBC_ARG0]
    mov r8d, 1
    call tb_handle_single
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_m_comment

;; tb_m_pi(rdi = args, rsi = nargs) -> Element or 0
;; TreeBuilder.pi(self, target, text=None)
TBP_A1    equ 8                         ; text   (args[1])
TBP_A0    equ 16                        ; target (args[0], lowest addr)
TBP_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tb_m_pi, TBP_FRAME
    NO_KEYWORDS_RET "pi() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rcx, [rdi + 8]
    mov [rbp - TBP_A0], rcx
    lea rdx, [rel none_singleton]
    cmp rsi, 3
    jb .have_text
    mov rdx, [rdi + 16]
.have_text:
    mov [rbp - TBP_A1], rdx
    mov rdi, rax
    mov rsi, [rax + PyTreeBuilderObject.tb_pi_factory]
    mov rdx, [rax + PyTreeBuilderObject.tb_ins_pis]
    lea rcx, [rbp - TBP_A0]
    mov r8d, 2
    call tb_handle_single
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_m_pi

;; tb_m_close(rdi = args, rsi = nargs) -> root Element or None
DEF_FUNC_LOCAL tb_m_close
    NO_KEYWORDS_RET "close() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov rdx, [rcx + PyTreeBuilderObject.tb_elem]
    test rdx, rdx
    jz .ret_root
    cmp qword [rdx + PyListObject.ob_size], 0
    jne .missing_end
.ret_root:
    mov rax, [rcx + PyTreeBuilderObject.tb_root]
    test rax, rax
    jnz .ok
    lea rax, [rel none_singleton]
.ok:
    INCREF_V rax, rdx
    leave
    ret
.missing_end:
    FAIL exc_AssertionError_type, "missing end tags", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tb_m_close

;; ============================================================================
;; XMLParser over libexpat
;; ============================================================================

;; xp_alloc(rdi = cls PyTypeObject*) -> PyXmlParserObject* or 0
XPA_CLS   equ 8
XPA_SIZE  equ 16
XPA_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL xp_alloc, XPA_FRAME
    mov [rbp - XPA_CLS], rdi
    mov rsi, rdi
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    cmp rdi, PyXmlParserObject_size
    jae .sz_ok
    mov rdi, PyXmlParserObject_size
.sz_ok:
    mov [rbp - XPA_SIZE], rdi
    call gc_alloc
    test rax, rax
    jz .fail
    mov ecx, 24
    mov rdx, [rbp - XPA_SIZE]
.z_loop:
    cmp rcx, rdx
    jae .track_prep
    mov qword [rax + rcx], 0
    add rcx, 8
    jmp .z_loop
.track_prep:
    mov rdx, [rbp - XPA_CLS]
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
END_FUNC xp_alloc

;; xp_clear_fields(rdi = PyXmlParserObject*) -> void
XPCF_SELF  equ 8
XPCF_FRAME equ 16                       ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL xp_clear_fields, XPCF_FRAME
    mov [rbp - XPCF_SELF], rdi
    mov rcx, [rdi + PyXmlParserObject.xp_parser]
    mov qword [rdi + PyXmlParserObject.xp_parser], 0
    test rcx, rcx
    jz .clr_py
    mov rdi, rcx
    call XML_ParserFree
.clr_py:
    mov rdi, [rbp - XPCF_SELF]
    mov rax, [rdi + PyXmlParserObject.xp_target]
    mov qword [rdi + PyXmlParserObject.xp_target], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - XPCF_SELF]
    mov rax, [rdi + PyXmlParserObject.xp_entity]
    mov qword [rdi + PyXmlParserObject.xp_entity], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - XPCF_SELF]
    mov rax, [rdi + PyXmlParserObject.xp_names]
    mov qword [rdi + PyXmlParserObject.xp_names], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - XPCF_SELF]
    mov rax, [rdi + PyXmlParserObject.xp_events]
    mov qword [rdi + PyXmlParserObject.xp_events], 0
    XDECREF_V rax, rcx

    ; Clear subclass tail slots
    mov rdi, [rbp - XPCF_SELF]
    mov rcx, [rdi + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_basicsize]
    mov r8d, PyXmlParserObject_size
.tl:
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
    jmp .tl
.done:
    leave
    ret
END_FUNC xp_clear_fields

;; xp_clear_slot(rdi = PyXmlParserObject*) -> int (0)
DEF_FUNC_LOCAL xp_clear_slot
    call xp_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC xp_clear_slot

;; xp_dealloc(rdi = PyXmlParserObject*) -> void
DEF_FUNC_LOCAL xp_dealloc, 0            ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call xp_clear_fields
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    mov rdi, r12
    call obj_decref
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC xp_dealloc

;; xp_traverse(rdi = PyXmlParserObject*) -> void
DEF_FUNC_LOCAL xp_traverse, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, [rbx + PyXmlParserObject.xp_target]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyXmlParserObject.xp_entity]
    VISIT_PTR rdi
    mov rdi, [rbx + PyXmlParserObject.xp_names]
    VISIT_PTR rdi
    mov rdi, [rbx + PyXmlParserObject.xp_events]
    VISIT_PTR rdi
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR rax
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13d, PyXmlParserObject_size
.tl:
    cmp r13, r12
    jae .done
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    add r13, 8
    jmp .tl
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xp_traverse

;; xp_dunder_new(rdi = args, rsi = nargs) -> PyXmlParserObject* or 0
DEF_FUNC_LOCAL xp_dunder_new
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rsi, rsi
    jz .missing
    mov rdi, [rdi]
    call xp_alloc
    leave
    ret
.missing:
    FAIL exc_TypeError_type, "XMLParser.__new__(): not enough arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC xp_dunder_new

;; ============================================================================
;; xp_raise_parseerror(rdi = PyXmlParserObject*, rsi = code (or 0 to query expat),
;;                     rdx = custom_msg cstr (or 0 to use XML_ErrorString)) -> void
;; Installs ParseError(msg) with .code and .position = (line, col).
;; ============================================================================
XPE_SELF  equ 8
XPE_CODE  equ 16
XPE_LINE  equ 24
XPE_COL   equ 32
XPE_MSG   equ 40
XPE_EXC   equ 48
XPE_POS   equ 56
XPE_VAL   equ 64
XPE_BUF   equ 208                       ; 144-byte formatted message buffer
XPE_FRAME equ 208                       ; + 0 pushes = 208, 16-aligned
DEF_FUNC_LOCAL xp_raise_parseerror, XPE_FRAME
    mov [rbp - XPE_SELF], rdi
    mov [rbp - XPE_CODE], rsi
    mov [rbp - XPE_MSG], rdx

    mov rdi, [rdi + PyXmlParserObject.xp_parser]
    test rsi, rsi
    jnz .have_code
    push rdi
    sub rsp, 8
    call XML_GetErrorCode
    mov [rbp - XPE_CODE], rax
    add rsp, 8
    pop rdi
.have_code:
    push rdi
    sub rsp, 8
    call XML_GetCurrentLineNumber
    mov [rbp - XPE_LINE], rax
    add rsp, 8
    pop rdi
    call XML_GetCurrentColumnNumber
    mov [rbp - XPE_COL], rax

    mov rcx, [rbp - XPE_MSG]
    test rcx, rcx
    jnz .fmt
    mov edi, [rbp - XPE_CODE]
    call XML_ErrorString
    mov rcx, rax
    test rcx, rcx
    jnz .fmt
    lea rcx, [rel etp_s_unknown_err]

.fmt:
    lea rdi, [rbp - XPE_BUF]
    mov esi, 140
    lea rdx, [rel etp_s_err_fmt]
    mov r8, [rbp - XPE_LINE]
    mov r9, [rbp - XPE_COL]
    xor eax, eax
    call snprintf

    lea rdi, [rbp - XPE_BUF]
    call str_from_cstr_heap
    mov [rbp - XPE_VAL], rax
    mov rdi, [rel et_parseerror_type]
    mov rsi, rax
    call exc_new
    mov [rbp - XPE_EXC], rax
    mov rdi, [rbp - XPE_VAL]
    call obj_decref

    ; exc.code = code
    mov rdi, [rbp - XPE_CODE]
    call val_from_i64
    mov [rbp - XPE_VAL], rax
    mov rdi, [rbp - XPE_EXC]
    lea rsi, [rel etp_a_code]
    mov rdx, rax
    call et_set_attr_cstr
    mov rax, [rbp - XPE_VAL]
    DECREF_V rax, rcx

    ; exc.position = (line, col)
    mov edi, 2
    call tuple_new
    mov [rbp - XPE_POS], rax
    mov rdi, [rbp - XPE_LINE]
    call val_from_i64
    mov r8, [rbp - XPE_POS]
    mov r8, [r8 + PyTupleObject.ob_item]
    mov [r8], rax
    mov rdi, [rbp - XPE_COL]
    call val_from_i64
    mov r8, [rbp - XPE_POS]
    mov r8, [r8 + PyTupleObject.ob_item]
    mov [r8 + 8], rax
    mov rdi, [rbp - XPE_EXC]
    lea rsi, [rel etp_a_position]
    mov rdx, [rbp - XPE_POS]
    call et_set_attr_cstr
    mov rdi, [rbp - XPE_POS]
    call obj_decref

    mov rdi, [rbp - XPE_EXC]
    call exc_install
    leave
    ret
END_FUNC xp_raise_parseerror

;; ============================================================================
;; xp_fixname(rdi = PyXmlParserObject*, rsi = cstr) -> owned PyStrObject*
;; Converts Expat NS-separated "uri}local" to "{uri}local", memoized in xp_names.
;; ============================================================================
XFN_SELF  equ 8
XFN_CSTR  equ 16
XFN_LEN   equ 24
XFN_KEY   equ 32
XFN_BUF   equ 40
XFN_VAL   equ 48
XFN_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_fixname, XFN_FRAME
    mov [rbp - XFN_SELF], rdi
    mov [rbp - XFN_CSTR], rsi

    mov rdi, rsi
    call ap_strlen
    mov [rbp - XFN_LEN], rax
    mov rdi, [rbp - XFN_CSTR]
    mov rsi, rax
    call str_new_heap
    mov [rbp - XFN_KEY], rax

    ; Check xp_names cache first
    mov rcx, [rbp - XFN_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_names]
    mov rsi, rax
    call dict_get                       ; err: cache lookup best-effort
    test rax, rax
    jz .not_cached
    push rax
    sub rsp, 8
    mov rdi, [rbp - XFN_KEY]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret

.not_cached:
    ; Scan for '}' in cstr
    mov r8, [rbp - XFN_CSTR]
    mov r9, [rbp - XFN_LEN]
    xor ecx, ecx
.scan:
    cmp rcx, r9
    jae .no_ns
    cmp byte [r8 + rcx], '}'
    je .has_ns
    inc rcx
    jmp .scan

.no_ns:
    ; Store key -> key in cache and return key
    mov rcx, [rbp - XFN_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_names]
    mov rsi, [rbp - XFN_KEY]
    mov rdx, rsi
    call dict_set                       ; err: cache insert best-effort
    mov rax, [rbp - XFN_KEY]
    leave
    ret

.has_ns:
    ; Build "{" + cstr
    lea rdi, [r9 + 1]
    call ap_malloc
    mov [rbp - XFN_BUF], rax
    mov byte [rax], '{'
    lea rdi, [rax + 1]
    mov rsi, [rbp - XFN_CSTR]
    mov rdx, [rbp - XFN_LEN]
    call ap_memcpy
    mov rdi, [rbp - XFN_BUF]
    mov rsi, [rbp - XFN_LEN]
    inc rsi
    call str_new_heap
    mov [rbp - XFN_VAL], rax
    mov rdi, [rbp - XFN_BUF]
    call ap_free

    mov rcx, [rbp - XFN_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_names]
    mov rsi, [rbp - XFN_KEY]
    mov rdx, [rbp - XFN_VAL]
    call dict_set                       ; err: cache insert best-effort
    mov rdi, [rbp - XFN_KEY]
    call obj_decref
    mov rax, [rbp - XFN_VAL]
    leave
    ret
END_FUNC xp_fixname

;; ============================================================================
;; xp_record_event(rdi = self, rsi = ev_name cstr, rdx = val Value) -> int (0/-1)
;; Appends (ev_name, val) to self.xp_events if xp_events is set.
;; Supports list (fast path) and any sequence/deque with .append().
;; ============================================================================
XRE_SELF  equ 8
XRE_VAL   equ 16
XRE_STR   equ 24
XRE_TUP   equ 32
XRE_FN    equ 40
XRE_EVQ   equ 48
XRE_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_record_event, XRE_FRAME
    mov [rbp - XRE_SELF], rdi
    mov [rbp - XRE_VAL], rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - XRE_STR], rax
    mov edi, 2
    call tuple_new
    mov [rbp - XRE_TUP], rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rbp - XRE_STR]
    mov [r8], r9                        ; transfers ownership
    mov r9, [rbp - XRE_VAL]
    INCREF_V r9, rcx
    mov [r8 + 8], r9

    mov rcx, [rbp - XRE_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_events]
    mov [rbp - XRE_EVQ], rdi
    V_TEST_PTR rdi, r8
    ja .slow_append
    lea r8, [rel list_type]
    cmp [rdi + PyObject.ob_type], r8
    jne .slow_append
    mov rsi, rax
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - XRE_TUP]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_M1 .fail
    xor eax, eax
    leave
    ret
.slow_append:
    lea rdi, [rel etp_n_append]
    call str_from_cstr_heap
    mov [rbp - XRE_STR], rax
    mov rdi, [rbp - XRE_EVQ]
    mov rsi, rax
    call obj_getattr_opt                ; err: checked after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - XRE_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .slow_no_attr
    mov [rbp - XRE_FN], rax
    mov rdi, rax
    lea rsi, [rbp - XRE_TUP]
    mov edx, 1
    call obj_call_n                     ; err: checked after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - XRE_FN]
    DECREF_V rax, rcx
    mov rdi, [rbp - XRE_TUP]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail
    DECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.slow_no_attr:
    mov rdi, [rbp - XRE_TUP]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    FAIL exc_AttributeError_type, "events queue has no 'append' attribute", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC xp_record_event

;; xp_stop_on_err(rdi = PyXmlParserObject*) -> void
DEF_FUNC_LOCAL xp_stop_on_err
    mov qword [rdi + PyXmlParserObject.xp_err], 1
    mov rdi, [rdi + PyXmlParserObject.xp_parser]
    test rdi, rdi
    jz .done
    xor esi, esi
    call XML_StopParser
.done:
    leave
    ret
END_FUNC xp_stop_on_err

;; ============================================================================
;; xp_call_target(rdi = self, rsi = meth_cstr, rdx = args, ecx = nargs,
;;                r8 = found_out int64*) -> owned Value or 0
;; Looks up self.target.<meth_cstr>; if absent sets *found_out=0 and returns 0;
;; if present sets *found_out=1 and calls it.
;; ============================================================================
XCT_SELF  equ 8
XCT_ARGS  equ 16
XCT_NARGS equ 24
XCT_FOUT  equ 32
XCT_STR   equ 40
XCT_METH  equ 48
XCT_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_call_target, XCT_FRAME
    mov [rbp - XCT_SELF], rdi
    mov [rbp - XCT_ARGS], rdx
    mov [rbp - XCT_NARGS], rcx
    mov [rbp - XCT_FOUT], r8
    mov qword [r8], 0

    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - XCT_STR], rax
    mov rcx, [rbp - XCT_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_target]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - XCT_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .absent
    mov r8, [rbp - XCT_FOUT]
    mov qword [r8], 1
    mov [rbp - XCT_METH], rax
    mov rdi, rax
    mov rsi, [rbp - XCT_ARGS]
    mov edx, [rbp - XCT_NARGS]
    call obj_call_n                     ; err: returned directly after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - XCT_METH]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    leave
    ret
.absent:
    xor eax, eax
    leave
    ret
END_FUNC xp_call_target

;; ============================================================================
;; Expat C callbacks (System V AMD64 ABI)
;; ============================================================================

;; xp_cb_start(rdi = self, rsi = tag_cstr, rdx = char **atts) -> void
CBS_SELF  equ 8
CBS_ATTS  equ 16
CBS_TAG   equ 24
CBS_DICT  equ 32
CBS_KEY   equ 40
CBS_VAL   equ 48
CBS_RES   equ 56
CBS_FOUND equ 64
CBS_A1    equ 72                        ; attrib (args[1])
CBS_A0    equ 80                        ; tag    (args[0], lowest addr)
CBS_FRAME equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL xp_cb_start, CBS_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    mov [rbp - CBS_SELF], rdi
    mov [rbp - CBS_ATTS], rdx

    call xp_fixname
    mov [rbp - CBS_TAG], rax

    call dict_new
    mov [rbp - CBS_DICT], rax
    mov r8, [rbp - CBS_ATTS]
    test r8, r8
    jz .call_start
.att_loop:
    mov rsi, [r8]
    test rsi, rsi
    jz .call_start
    push r8
    sub rsp, 8
    mov rdi, [rbp - CBS_SELF]
    call xp_fixname
    mov [rbp - CBS_KEY], rax
    add rsp, 8
    pop r8
    push r8
    sub rsp, 8
    mov rdi, [r8 + 8]
    call str_from_cstr_heap
    mov [rbp - CBS_VAL], rax
    mov rdi, [rbp - CBS_DICT]
    mov rsi, [rbp - CBS_KEY]
    mov rdx, rax
    call dict_set                       ; err: checked via ERR_M1 after decrefs
    push rax
    sub rsp, 8
    mov rdi, [rbp - CBS_KEY]
    call obj_decref
    mov rdi, [rbp - CBS_VAL]
    call obj_decref
    add rsp, 8
    pop rax
    add rsp, 8
    pop r8
    ERR_M1 .err_tag_dict
    add r8, 16
    jmp .att_loop

.call_start:
    mov rax, [rbp - CBS_TAG]
    mov [rbp - CBS_A0], rax
    mov rax, [rbp - CBS_DICT]
    mov [rbp - CBS_A1], rax
    mov rdi, [rbp - CBS_SELF]
    lea rsi, [rel etp_n_start]
    lea rdx, [rbp - CBS_A0]
    mov ecx, 2
    lea r8, [rbp - CBS_FOUND]
    call xp_call_target
    mov [rbp - CBS_RES], rax
    mov rdi, [rbp - CBS_TAG]
    call obj_decref
    mov rdi, [rbp - CBS_DICT]
    call obj_decref

    cmp qword [rbp - CBS_FOUND], 0
    je .chk_exc
    mov rax, [rbp - CBS_RES]
    test rax, rax
    jz .on_err
    mov rcx, [rbp - CBS_SELF]
    test qword [rcx + PyXmlParserObject.xp_ev_flags], EV_START
    jz .drop_res
    mov rdi, rcx
    lea rsi, [rel etp_ev_start]
    mov rdx, rax
    call xp_record_event
    test rax, rax
    js .err_res
.drop_res:
    mov rax, [rbp - CBS_RES]
    DECREF_V rax, rcx
.done:
    leave
    ret
.chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    leave
    ret
.err_tag_dict:
    mov rdi, [rbp - CBS_TAG]
    call obj_decref
    mov rdi, [rbp - CBS_DICT]
    call obj_decref
    jmp .on_err
.err_res:
    mov rax, [rbp - CBS_RES]
    DECREF_V rax, rcx
.on_err:
    mov rdi, [rbp - CBS_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_start

;; xp_cb_end(rdi = self, rsi = tag_cstr) -> void
CBE_SELF  equ 8
CBE_TAG   equ 16
CBE_RES   equ 24
CBE_FOUND equ 32
CBE_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xp_cb_end, CBE_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    mov [rbp - CBE_SELF], rdi
    call xp_fixname
    mov [rbp - CBE_TAG], rax
    mov rdi, [rbp - CBE_SELF]
    lea rsi, [rel etp_n_end]
    lea rdx, [rbp - CBE_TAG]
    mov ecx, 1
    lea r8, [rbp - CBE_FOUND]
    call xp_call_target
    mov [rbp - CBE_RES], rax
    mov rdi, [rbp - CBE_TAG]
    call obj_decref
    cmp qword [rbp - CBE_FOUND], 0
    je .chk_exc
    mov rax, [rbp - CBE_RES]
    test rax, rax
    jz .on_err
    mov rcx, [rbp - CBE_SELF]
    test qword [rcx + PyXmlParserObject.xp_ev_flags], EV_END
    jz .drop
    mov rdi, rcx
    lea rsi, [rel etp_ev_end]
    mov rdx, rax
    call xp_record_event
    test rax, rax
    js .err_res
.drop:
    mov rax, [rbp - CBE_RES]
    DECREF_V rax, rcx
.done:
    leave
    ret
.chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    leave
    ret
.err_res:
    mov rax, [rbp - CBE_RES]
    DECREF_V rax, rcx
.on_err:
    mov rdi, [rbp - CBE_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_end

;; xp_cb_data(rdi = self, rsi = char* s, edx = int len) -> void
CBD_SELF  equ 8
CBD_STR   equ 16
CBD_FOUND equ 24
CBD_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xp_cb_data, CBD_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    test edx, edx
    jz .done
    mov [rbp - CBD_SELF], rdi
    mov rdi, rsi
    movsxd rsi, edx
    call str_new_heap
    mov [rbp - CBD_STR], rax
    mov rdi, [rbp - CBD_SELF]
    lea rsi, [rel etp_n_data]
    lea rdx, [rbp - CBD_STR]
    mov ecx, 1
    lea r8, [rbp - CBD_FOUND]
    call xp_call_target
    push rax
    sub rsp, 8
    mov rdi, [rbp - CBD_STR]
    call obj_decref
    add rsp, 8
    pop rax
    cmp qword [rbp - CBD_FOUND], 0
    je .chk_exc
    test rax, rax
    jz .on_err
    DECREF_V rax, rcx
.done:
    leave
    ret
.chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    leave
    ret
.on_err:
    mov rdi, [rbp - CBD_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_data

;; xp_cb_comment(rdi = self, rsi = char* data) -> void
CBC_SELF  equ 8
CBC_STR   equ 16
CBC_RES   equ 24
CBC_FOUND equ 32
CBC_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xp_cb_comment, CBC_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    mov [rbp - CBC_SELF], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - CBC_STR], rax
    mov rdi, [rbp - CBC_SELF]
    lea rsi, [rel etp_n_comment]
    lea rdx, [rbp - CBC_STR]
    mov ecx, 1
    lea r8, [rbp - CBC_FOUND]
    call xp_call_target
    mov [rbp - CBC_RES], rax
    mov rdi, [rbp - CBC_STR]
    call obj_decref
    cmp qword [rbp - CBC_FOUND], 0
    je .chk_exc
    mov rax, [rbp - CBC_RES]
    test rax, rax
    jz .on_err
    mov rcx, [rbp - CBC_SELF]
    test qword [rcx + PyXmlParserObject.xp_ev_flags], EV_COMMENT
    jz .drop
    mov rdi, rcx
    lea rsi, [rel etp_ev_comment]
    mov rdx, rax
    call xp_record_event
    test rax, rax
    js .err_res
.drop:
    mov rax, [rbp - CBC_RES]
    DECREF_V rax, rcx
.done:
    leave
    ret
.chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    leave
    ret
.err_res:
    mov rax, [rbp - CBC_RES]
    DECREF_V rax, rcx
.on_err:
    mov rdi, [rbp - CBC_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_comment

;; xp_cb_pi(rdi = self, rsi = target cstr, rdx = data cstr) -> void
CBP_SELF  equ 8
CBP_DATA  equ 16
CBP_RES   equ 24
CBP_FOUND equ 32
CBP_A1    equ 40                        ; data   (args[1])
CBP_A0    equ 48                        ; target (args[0], lowest addr)
CBP_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_cb_pi, CBP_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    mov [rbp - CBP_SELF], rdi
    mov [rbp - CBP_DATA], rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - CBP_A0], rax
    mov rdi, [rbp - CBP_DATA]
    call str_from_cstr_heap
    mov [rbp - CBP_A1], rax
    mov rdi, [rbp - CBP_SELF]
    lea rsi, [rel etp_n_pi]
    lea rdx, [rbp - CBP_A0]
    mov ecx, 2
    lea r8, [rbp - CBP_FOUND]
    call xp_call_target
    mov [rbp - CBP_RES], rax
    mov rdi, [rbp - CBP_A0]
    call obj_decref
    mov rdi, [rbp - CBP_A1]
    call obj_decref
    cmp qword [rbp - CBP_FOUND], 0
    je .chk_exc
    mov rax, [rbp - CBP_RES]
    test rax, rax
    jz .on_err
    mov rcx, [rbp - CBP_SELF]
    test qword [rcx + PyXmlParserObject.xp_ev_flags], EV_PI
    jz .drop
    mov rdi, rcx
    lea rsi, [rel etp_ev_pi]
    mov rdx, rax
    call xp_record_event
    test rax, rax
    js .err_res
.drop:
    mov rax, [rbp - CBP_RES]
    DECREF_V rax, rcx
.done:
    leave
    ret
.chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    leave
    ret
.err_res:
    mov rax, [rbp - CBP_RES]
    DECREF_V rax, rcx
.on_err:
    mov rdi, [rbp - CBP_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_pi

;; xp_cb_start_ns(rdi = self, rsi = prefix or NULL, rdx = uri or NULL) -> void
CBN_SELF  equ 8
CBN_URI   equ 16
CBN_RES   equ 24
CBN_FOUND equ 32
CBN_A1    equ 40                        ; uri    (args[1])
CBN_A0    equ 48                        ; prefix (args[0], lowest addr)
CBN_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_cb_start_ns, CBN_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    mov [rbp - CBN_SELF], rdi
    mov [rbp - CBN_URI], rdx
    mov rdi, rsi
    test rdi, rdi
    jnz .mk_pre
    lea rdi, [rel etp_s_empty]
.mk_pre:
    call str_from_cstr_heap
    mov [rbp - CBN_A0], rax
    mov rdi, [rbp - CBN_URI]
    test rdi, rdi
    jnz .mk_uri
    lea rdi, [rel etp_s_empty]
.mk_uri:
    call str_from_cstr_heap
    mov [rbp - CBN_A1], rax

    mov rdi, [rbp - CBN_SELF]
    lea rsi, [rel etp_n_start_ns]
    lea rdx, [rbp - CBN_A0]
    mov ecx, 2
    lea r8, [rbp - CBN_FOUND]
    call xp_call_target
    mov [rbp - CBN_RES], rax

    cmp qword [rbp - CBN_FOUND], 0
    je .no_target_ns
    mov rax, [rbp - CBN_RES]
    test rax, rax
    jz .err_args
    mov rcx, [rbp - CBN_SELF]
    test qword [rcx + PyXmlParserObject.xp_ev_flags], EV_START_NS
    jz .cleanup_res
    mov rdi, rcx
    lea rsi, [rel etp_ev_start_ns]
    mov rdx, rax
    call xp_record_event
    test rax, rax
    js .err_res
.cleanup_res:
    mov rax, [rbp - CBN_RES]
    DECREF_V rax, rcx
    jmp .cleanup_args

.no_target_ns:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .err_args
    mov rcx, [rbp - CBN_SELF]
    test qword [rcx + PyXmlParserObject.xp_ev_flags], EV_START_NS
    jz .cleanup_args
    ; Default start-ns event payload is (prefix, uri)
    mov edi, 2
    call tuple_new
    mov [rbp - CBN_RES], rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rbp - CBN_A0]
    INCREF r9
    mov [r8], r9
    mov r9, [rbp - CBN_A1]
    INCREF r9
    mov [r8 + 8], r9
    mov rdi, [rbp - CBN_SELF]
    lea rsi, [rel etp_ev_start_ns]
    mov rdx, rax
    call xp_record_event
    push rax
    sub rsp, 8
    mov rdi, [rbp - CBN_RES]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    js .err_args

.cleanup_args:
    mov rdi, [rbp - CBN_A0]
    call obj_decref
    mov rdi, [rbp - CBN_A1]
    call obj_decref
.done:
    leave
    ret
.err_res:
    mov rax, [rbp - CBN_RES]
    DECREF_V rax, rcx
.err_args:
    mov rdi, [rbp - CBN_A0]
    call obj_decref
    mov rdi, [rbp - CBN_A1]
    call obj_decref
    mov rdi, [rbp - CBN_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_start_ns

;; xp_cb_end_ns(rdi = self, rsi = prefix or NULL) -> void
CBEN_SELF  equ 8
CBEN_PRE   equ 16
CBEN_RES   equ 24
CBEN_FOUND equ 32
CBEN_FRAME equ 32                       ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xp_cb_end_ns, CBEN_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    mov [rbp - CBEN_SELF], rdi
    mov rdi, rsi
    test rdi, rdi
    jnz .mk_pre
    lea rdi, [rel etp_s_empty]
.mk_pre:
    call str_from_cstr_heap
    mov [rbp - CBEN_PRE], rax

    mov rdi, [rbp - CBEN_SELF]
    lea rsi, [rel etp_n_end_ns]
    lea rdx, [rbp - CBEN_PRE]
    mov ecx, 1
    lea r8, [rbp - CBEN_FOUND]
    call xp_call_target
    mov [rbp - CBEN_RES], rax
    mov rdi, [rbp - CBEN_PRE]
    call obj_decref

    cmp qword [rbp - CBEN_FOUND], 0
    je .no_target
    mov rax, [rbp - CBEN_RES]
    test rax, rax
    jz .on_err
    mov rcx, [rbp - CBEN_SELF]
    test qword [rcx + PyXmlParserObject.xp_ev_flags], EV_END_NS
    jz .drop
    mov rdi, rcx
    lea rsi, [rel etp_ev_end_ns]
    mov rdx, rax
    call xp_record_event
    test rax, rax
    js .err_res
.drop:
    mov rax, [rbp - CBEN_RES]
    DECREF_V rax, rcx
.done:
    leave
    ret
.no_target:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    mov rcx, [rbp - CBEN_SELF]
    test qword [rcx + PyXmlParserObject.xp_ev_flags], EV_END_NS
    jz .done
    mov rdi, rcx
    lea rsi, [rel etp_ev_end_ns]
    lea rdx, [rel none_singleton]
    call xp_record_event
    test rax, rax
    js .on_err
    leave
    ret
.err_res:
    mov rax, [rbp - CBEN_RES]
    DECREF_V rax, rcx
.on_err:
    mov rdi, [rbp - CBEN_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_end_ns

;; xp_cb_default(rdi = self, rsi = char* s, edx = int len) -> void
;; Handles undefined entities via self.entity dict.
CBDF_SELF  equ 8
CBDF_KEY   equ 16
CBDF_VAL   equ 24
CBDF_FOUND equ 32
CBDF_BUF   equ 160                      ; 128-byte scratch for "undefined entity &...;"
CBDF_FRAME equ 160                      ; + 0 pushes = 160, 16-aligned
DEF_FUNC_LOCAL xp_cb_default, CBDF_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    cmp edx, 3
    jl .done
    cmp byte [rsi], '&'
    jne .done
    movsxd rcx, edx
    cmp byte [rsi + rcx - 1], ';'
    jne .done
    mov [rbp - CBDF_SELF], rdi

    ; Key = s[1..len-2]
    lea rdi, [rsi + 1]
    lea rsi, [rcx - 2]
    call str_new_heap
    mov [rbp - CBDF_KEY], rax

    mov r8, [rbp - CBDF_SELF]
    mov rdi, [r8 + PyXmlParserObject.xp_entity]
    mov rsi, rax
    call dict_get                       ; err: checked via current_exception below
    test rax, rax
    jz .not_found
    ; dict_get returns an owned reference
    mov [rbp - CBDF_VAL], rax
    mov rdi, [rbp - CBDF_KEY]
    call obj_decref

    ; Deliver entity expansion to target.data(val)
    mov rdi, [rbp - CBDF_SELF]
    lea rsi, [rel etp_n_data]
    lea rdx, [rbp - CBDF_VAL]
    mov ecx, 1
    lea r8, [rbp - CBDF_FOUND]
    call xp_call_target
    push rax
    sub rsp, 8
    mov rax, [rbp - CBDF_VAL]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    cmp qword [rbp - CBDF_FOUND], 0
    je .chk_exc
    test rax, rax
    jz .on_err
    DECREF_V rax, rcx
.done:
    leave
    ret
.chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    leave
    ret
.not_found:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .drop_key_err
    ; Format "undefined entity &<key>;"
    mov rcx, [rbp - CBDF_KEY]
    lea rcx, [rcx + PyStrObject.data]
    lea rdi, [rbp - CBDF_BUF]
    mov esi, 126
    lea rdx, [rel etp_s_undef_ent_fmt]
    xor eax, eax
    call snprintf
    mov rdi, [rbp - CBDF_KEY]
    call obj_decref
    ; XML_ERROR_UNDEFINED_ENTITY = 11
    mov rdi, [rbp - CBDF_SELF]
    mov esi, 11
    lea rdx, [rbp - CBDF_BUF]
    call xp_raise_parseerror
    jmp .on_err
.drop_key_err:
    mov rdi, [rbp - CBDF_KEY]
    call obj_decref
.on_err:
    mov rdi, [rbp - CBDF_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_default

;; xp_cb_unknown_encoding(rdi = self PyXmlParserObject*, rsi = name cstr, rdx = XML_Encoding* info) -> int
;; Delegates to pyexpat._encoding_map(name) to populate Expat's 256-entry int32 map.
CBUE_SELF  equ 8
CBUE_NAME  equ 16
CBUE_INFO  equ 24
CBUE_STR   equ 32
CBUE_MOD   equ 40
CBUE_FN    equ 48
CBUE_ARG   equ 56
CBUE_FRAME equ 64                       ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL xp_cb_unknown_encoding, CBUE_FRAME
    mov [rbp - CBUE_SELF], rdi
    mov [rbp - CBUE_NAME], rsi
    mov [rbp - CBUE_INFO], rdx

    ; Import pyexpat (or fetch from sys.modules)
    lea rdi, [rel etp_s_pyexpat]
    call str_from_cstr_heap
    mov [rbp - CBUE_STR], rax
    mov rdi, [rel sys_modules_dict]
    mov rsi, rax
    call dict_get                       ; err: propagated via xp_err
    test rax, rax
    jnz .have_mod_b
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_str
    mov rdi, [rbp - CBUE_STR]
    lea rsi, [rel none_singleton]
    xor edx, edx
    call import_module                  ; err: propagated via xp_err
    test rax, rax
    jz .fail_str
    mov [rbp - CBUE_MOD], rax
    mov rdi, [rbp - CBUE_STR]
    call obj_decref
    jmp .get_fn
.have_mod_b:
    ; dict_get returns an owned reference
    mov [rbp - CBUE_MOD], rax
    mov rdi, [rbp - CBUE_STR]
    call obj_decref
.get_fn:
    lea rdi, [rel etp_s_enc_map]
    call str_from_cstr_heap
    mov [rbp - CBUE_STR], rax
    mov rdi, [rbp - CBUE_MOD]
    mov rsi, rax
    call obj_getattr_opt                ; err: checked after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - CBUE_STR]
    call obj_decref
    mov rax, [rbp - CBUE_MOD]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .on_err
    mov [rbp - CBUE_FN], rax

    mov rdi, [rbp - CBUE_NAME]
    call str_from_cstr_heap
    mov [rbp - CBUE_ARG], rax
    mov rdi, [rbp - CBUE_FN]
    lea rsi, [rbp - CBUE_ARG]
    mov edx, 1
    call obj_call_n                     ; err: propagated via xp_err
    push rax
    sub rsp, 8
    mov rdi, [rbp - CBUE_ARG]
    call obj_decref
    mov rax, [rbp - CBUE_FN]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .on_err

    ; Must be bytes of length 1024 (256 * 4)
    V_TEST_PTR rax, rcx
    ja .drop_res
    lea rcx, [rel bytes_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .drop_res
    cmp qword [rax + PyBytesObject.ob_size], 1024
    jne .drop_res

    push rax
    sub rsp, 8
    mov rdi, [rbp - CBUE_INFO]
    lea rsi, [rax + PyBytesObject.data]
    mov edx, 1024
    call ap_memcpy
    mov rdi, [rbp - CBUE_INFO]
    mov qword [rdi + 1024], 0           ; data
    mov qword [rdi + 1032], 0           ; convert
    mov qword [rdi + 1040], 0           ; release
    add rsp, 8
    pop rdi
    call obj_decref
    mov eax, 1                          ; XML_STATUS_OK
    leave
    ret
.drop_res:
    DECREF_V rax, rcx
    jmp .on_err
.fail_str:
    mov rdi, [rbp - CBUE_STR]
    call obj_decref
.on_err:
    ; Propagate Python exception (ValueError for multi-byte, LookupError for unknown)
    cmp qword [gs:ThreadState.current_exception], 0
    je .ret_zero
    mov rdi, [rbp - CBUE_SELF]
    mov qword [rdi + PyXmlParserObject.xp_err], 1
.ret_zero:
    xor eax, eax                        ; XML_STATUS_ERROR
    leave
    ret
END_FUNC xp_cb_unknown_encoding

;; xp_cb_doctype(rdi = self, rsi = name, rdx = sysid, rcx = pubid, r8d = has_int) -> void
CBDT_SELF  equ 8
CBDT_SYS   equ 16
CBDT_PUB   equ 24
CBDT_FOUND equ 32
CBDT_A2    equ 40                       ; sysid (args[2])
CBDT_A1    equ 48                       ; pubid (args[1])
CBDT_A0    equ 56                       ; name  (args[0], lowest addr)
CBDT_FRAME equ 64                       ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL xp_cb_doctype, CBDT_FRAME
    cmp qword [rdi + PyXmlParserObject.xp_err], 0
    jne .done
    mov [rbp - CBDT_SELF], rdi
    mov [rbp - CBDT_SYS], rdx
    mov [rbp - CBDT_PUB], rcx

    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - CBDT_A0], rax

    mov rdi, [rbp - CBDT_PUB]
    test rdi, rdi
    jz .pub_none
    call str_from_cstr_heap
    mov [rbp - CBDT_A1], rax
    jmp .mk_sys
.pub_none:
    lea rax, [rel none_singleton]
    INCREF rax
    mov [rbp - CBDT_A1], rax
.mk_sys:
    mov rdi, [rbp - CBDT_SYS]
    test rdi, rdi
    jz .sys_none
    call str_from_cstr_heap
    mov [rbp - CBDT_A2], rax
    jmp .call_dt
.sys_none:
    lea rax, [rel none_singleton]
    INCREF rax
    mov [rbp - CBDT_A2], rax
.call_dt:
    mov rdi, [rbp - CBDT_SELF]
    lea rsi, [rel etp_n_doctype]
    lea rdx, [rbp - CBDT_A0]
    mov ecx, 3
    lea r8, [rbp - CBDT_FOUND]
    call xp_call_target
    push rax
    sub rsp, 8
    mov rdi, [rbp - CBDT_A0]
    call obj_decref
    mov rax, [rbp - CBDT_A1]
    DECREF_V rax, rcx
    mov rax, [rbp - CBDT_A2]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    cmp qword [rbp - CBDT_FOUND], 0
    je .chk_exc
    test rax, rax
    jz .on_err
    DECREF_V rax, rcx
.done:
    leave
    ret
.chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    ; If XMLParser subclass defines doctype(), emit RuntimeWarning (deprecated)
    lea rdi, [rel etp_n_doctype]
    call str_from_cstr_heap
    mov [rbp - CBDT_A0], rax
    mov rdi, [rbp - CBDT_SELF]
    mov rsi, rax
    call obj_getattr_opt                ; err: checked below
    push rax
    sub rsp, 8
    mov rdi, [rbp - CBDT_A0]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .chk_self_exc
    DECREF_V rax, rcx
    lea rdi, [rel etp_s_doctype_warn]
    call runtime_warn
    test eax, eax
    jz .on_err
    leave
    ret
.chk_self_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .on_err
    leave
    ret
.on_err:
    mov rdi, [rbp - CBDT_SELF]
    call xp_stop_on_err
    leave
    ret
END_FUNC xp_cb_doctype

;; ============================================================================
;; xp_m_init(rdi = args, rsi = nargs) -> None or 0
;; XMLParser.__init__(self, *, target=None, encoding=None)
;; ============================================================================
XPI_SELF  equ 8
XPI_KW1   equ 16                        ; encoding (out[1])
XPI_KW0   equ 24                        ; target   (out[0], lowest addr)
XPI_ENC   equ 32
XPI_STR   equ 40
XPI_IDX   equ 48
XPI_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_m_init, XPI_FRAME
    mov rax, [rdi]
    mov [rbp - XPI_SELF], rax
    add rdi, 8
    dec rsi
    mov qword [rbp - XPI_KW0], 0
    mov qword [rbp - XPI_KW1], 0

    lea rdx, [rel xp_init_kwnames]
    lea rcx, [rbp - XPI_KW0]
    lea r8, [rel etp_n_XMLParser]
    call math_bind_kw_named
    ERR_M1 .fail
    test rax, rax
    jnz .no_pos

    ; Validate encoding (None or str)
    mov qword [rbp - XPI_ENC], 0
    mov rax, [rbp - XPI_KW1]
    test rax, rax
    jz .create_parser
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .create_parser
    V_TEST_PTR rax, rcx
    ja .bad_enc
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_enc
    lea rdx, [rax + PyStrObject.data]
    mov [rbp - XPI_ENC], rdx

.create_parser:
    ; Free any pre-existing parser on re-init
    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    test rdi, rdi
    jz .new_expat
    mov qword [rcx + PyXmlParserObject.xp_parser], 0
    call XML_ParserFree
.new_expat:
    mov rdi, [rbp - XPI_ENC]
    mov esi, '}'
    call XML_ParserCreateNS
    test rax, rax
    jz .fail
    mov rcx, [rbp - XPI_SELF]
    mov [rcx + PyXmlParserObject.xp_parser], rax
    mov qword [rcx + PyXmlParserObject.xp_err], 0
    mov qword [rcx + PyXmlParserObject.xp_ev_flags], 0

    ; Wire user data and all Expat callbacks
    mov rdi, rax
    mov rsi, rcx
    call XML_SetUserData

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_start]
    call XML_SetStartElementHandler

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_end]
    call XML_SetEndElementHandler

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_data]
    call XML_SetCharacterDataHandler

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_comment]
    call XML_SetCommentHandler

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_pi]
    call XML_SetProcessingInstructionHandler

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_start_ns]
    call XML_SetStartNamespaceDeclHandler

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_end_ns]
    call XML_SetEndNamespaceDeclHandler

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_default]
    call XML_SetDefaultHandlerExpand

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_doctype]
    call XML_SetStartDoctypeDeclHandler

    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel xp_cb_unknown_encoding]
    mov rdx, rcx                        ; encodingHandlerData = self
    call XML_SetUnknownEncodingHandler

    ; target (default TreeBuilder())
    mov rax, [rbp - XPI_KW0]
    test rax, rax
    jz .def_target
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .def_target
    INCREF_V rax, rcx
    jmp .set_target
.def_target:
    lea rdi, [rel et_treebuilder_type]
    xor esi, esi
    xor edx, edx
    call obj_call_n
    ERR_NULL .fail
.set_target:
    mov rcx, [rbp - XPI_SELF]
    mov rdx, [rcx + PyXmlParserObject.xp_target]
    mov [rcx + PyXmlParserObject.xp_target], rax
    XDECREF_V rdx, r8

    ; Eagerly probe target handler attributes so non-AttributeError __getattr__
    ; exceptions surface in XMLParser(target=...) (test_builder_lookup_errors).
    mov qword [rbp - XPI_IDX], 0
.probe_loop:
    mov rcx, [rbp - XPI_IDX]
    lea r8, [rel xp_probe_names]
    mov rdi, [r8 + rcx*8]
    test rdi, rdi
    jz .probe_done
    call str_from_cstr_heap
    mov [rbp - XPI_STR], rax
    mov rcx, [rbp - XPI_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_target]
    mov rsi, rax
    call obj_getattr_opt                ; err: checked below
    push rax
    sub rsp, 8
    mov rdi, [rbp - XPI_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .probe_miss
    DECREF_V rax, rcx
    jmp .probe_next
.probe_miss:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
.probe_next:
    inc qword [rbp - XPI_IDX]
    jmp .probe_loop
.probe_done:

    ; entity = {}, names = {}
    call dict_new
    mov rcx, [rbp - XPI_SELF]
    mov rdx, [rcx + PyXmlParserObject.xp_entity]
    mov [rcx + PyXmlParserObject.xp_entity], rax
    XDECREF_V rdx, r8

    call dict_new
    mov rcx, [rbp - XPI_SELF]
    mov rdx, [rcx + PyXmlParserObject.xp_names]
    mov [rcx + PyXmlParserObject.xp_names], rax
    XDECREF_V rdx, r8

    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret

.no_pos:
    FAIL exc_TypeError_type, "XMLParser() takes no positional arguments", .fail
.bad_enc:
    FAIL exc_TypeError_type, "XMLParser() argument 'encoding' must be str or None", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC xp_m_init

;; ============================================================================
;; xp_feed_bytes(rdi = PyXmlParserObject*, rsi = data Value) -> int (0 ok, -1 err)
;; Feeds str (UTF-8) or bytes-like into XML_Parse(..., isFinal=0).
;; Fails: -1
;; ============================================================================
XFB_SELF  equ 8
XFB_PTR   equ 16
XFB_LEN   equ 24
XFB_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xp_feed_bytes, XFB_FRAME
    mov [rbp - XFB_SELF], rdi
    cmp qword [rdi + PyXmlParserObject.xp_parser], 0
    je .not_init

    ; Accept str (UTF-8) or bytes-like
    V_TEST_PTR rsi, rax
    ja .bad_type
    test rsi, rsi
    jz .bad_type
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .try_bytes
    ; Unicode str is stored as UTF-8 in PyStrObject.data: override any
    ; encoding="..." declaration in the XML prolog with UTF-8.
    lea rax, [rsi + PyStrObject.data]
    mov r10, [rsi + PyStrObject.ob_size]
    mov [rbp - XFB_PTR], rax
    mov [rbp - XFB_LEN], r10
    mov rdi, [rbp - XFB_SELF]
    mov rdi, [rdi + PyXmlParserObject.xp_parser]
    lea rsi, [rel etp_s_utf8]
    call XML_SetEncoding
    mov rax, [rbp - XFB_PTR]
    mov r10, [rbp - XFB_LEN]
    jmp .check_len

.try_bytes:
    mov rdi, rsi
    call bytes_like_ptr_len
    test ecx, ecx
    jz .bad_type

.check_len:
    ; Guard against > INT_MAX (test_xml_etree_c.test_length_overflow)
    mov ecx, 0x7FFFFFFF
    cmp r10, rcx
    ja .too_long

    mov rdi, [rbp - XFB_SELF]
    mov qword [rdi + PyXmlParserObject.xp_err], 0
    mov rdi, [rdi + PyXmlParserObject.xp_parser]
    mov rsi, rax
    mov edx, r10d
    xor ecx, ecx                        ; isFinal = 0
    call XML_Parse
    mov rcx, [rbp - XFB_SELF]
    cmp qword [rcx + PyXmlParserObject.xp_err], 0
    jne .fail
    test eax, eax
    jz .parse_err
    xor eax, eax
    leave
    ret

.parse_err:
    mov rdi, [rbp - XFB_SELF]
    xor esi, esi
    xor edx, edx
    call xp_raise_parseerror
    jmp .fail
.not_init:
    FAIL exc_ValueError_type, "parser not initialized", .fail
.too_long:
    FAIL exc_OverflowError_type, "size does not fit in an int", .fail
.bad_type:
    FAIL exc_TypeError_type, "feed() argument must be str or bytes-like object", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC xp_feed_bytes

;; xp_m_feed(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL xp_m_feed
    NO_KEYWORDS_RET "feed() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call xp_feed_bytes
    ERR_M1 .fail
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC xp_m_feed

;; xp_m_close(rdi = args, rsi = nargs) -> result of target.close() or None
XCL_SELF  equ 8
XCL_FOUND equ 16
XCL_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL xp_m_close, XCL_FRAME
    NO_KEYWORDS_RET "close() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov [rbp - XCL_SELF], rcx
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    test rdi, rdi
    jz .not_init

    mov qword [rcx + PyXmlParserObject.xp_err], 0
    lea rsi, [rel etp_s_empty]
    xor edx, edx
    mov ecx, 1                          ; isFinal = 1
    call XML_Parse
    mov rcx, [rbp - XCL_SELF]
    cmp qword [rcx + PyXmlParserObject.xp_err], 0
    jne .free_fail
    test eax, eax
    jnz .free_ok
    mov rdi, rcx
    xor esi, esi
    xor edx, edx
    call xp_raise_parseerror
.free_fail:
    mov rcx, [rbp - XCL_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    mov qword [rcx + PyXmlParserObject.xp_parser], 0
    test rdi, rdi
    jz .fail
    call XML_ParserFree
    jmp .fail

.free_ok:
    mov rcx, [rbp - XCL_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    mov qword [rcx + PyXmlParserObject.xp_parser], 0
    test rdi, rdi
    jz .call_close
    call XML_ParserFree
.call_close:
    mov rdi, [rbp - XCL_SELF]
    lea rsi, [rel etp_n_close]
    xor edx, edx
    xor ecx, ecx
    lea r8, [rbp - XCL_FOUND]
    call xp_call_target
    cmp qword [rbp - XCL_FOUND], 0
    jne .ret_res
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    lea rax, [rel none_singleton]
    INCREF rax
.ret_res:
    leave
    ret
.not_init:
    FAIL exc_ValueError_type, "parser not initialized", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC xp_m_close

;; xp_m_flush(rdi = args, rsi = nargs) -> None or 0
;; Temporarily disables Expat's reparse deferral (Expat >= 2.6.0), calls
;; XML_Parse(p, "", 0, 0) to flush buffered tokens, and restores deferral.
XFL_SELF  equ 8
XFL_HAD   equ 16
XFL_OK    equ 24
XFL_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL xp_m_flush, XFL_FRAME
    NO_KEYWORDS_RET "flush() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov [rbp - XFL_SELF], rcx
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    test rdi, rdi
    jz .not_init

    mov qword [rbp - XFL_HAD], 0
    mov rax, [rel xp_set_reparse]
    test rax, rax
    jz .do_parse
    mov qword [rbp - XFL_HAD], 1
    xor esi, esi                        ; disable deferral
    call rax

.do_parse:
    mov rcx, [rbp - XFL_SELF]
    mov qword [rcx + PyXmlParserObject.xp_err], 0
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    lea rsi, [rel etp_s_empty]
    xor edx, edx
    xor ecx, ecx                        ; isFinal = 0
    call XML_Parse
    mov [rbp - XFL_OK], rax

    ; Restore reparse deferral
    cmp qword [rbp - XFL_HAD], 0
    je .after_restore
    mov rcx, [rbp - XFL_SELF]
    mov rdi, [rcx + PyXmlParserObject.xp_parser]
    test rdi, rdi
    jz .after_restore
    mov esi, 1
    call [rel xp_set_reparse]

.after_restore:
    mov rcx, [rbp - XFL_SELF]
    cmp qword [rcx + PyXmlParserObject.xp_err], 0
    jne .fail
    cmp qword [rbp - XFL_OK], 0
    jz .parse_err
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.parse_err:
    mov rdi, [rbp - XFL_SELF]
    xor esi, esi
    xor edx, edx
    call xp_raise_parseerror
    jmp .fail
.not_init:
    FAIL exc_ValueError_type, "parser not initialized", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC xp_m_flush

;; ============================================================================
;; xp_m_parse_whole(rdi = args, rsi = nargs) -> root Element or 0
;; XMLParser._parse_whole(self, file)
;; ============================================================================
XPW_SELF  equ 8
XPW_FILE  equ 16
XPW_READ  equ 24
XPW_STR   equ 32
XPW_CHUNK equ 40
XPW_ARG   equ 48
XPW_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_m_parse_whole, XPW_FRAME
    NO_KEYWORDS_RET "_parse_whole() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - XPW_SELF], rax
    mov rcx, [rdi + 8]
    mov [rbp - XPW_FILE], rcx
    cmp qword [rax + PyXmlParserObject.xp_parser], 0
    je .not_init

    ; Get file.read
    lea rdi, [rel etp_n_read]
    call str_from_cstr_heap
    mov [rbp - XPW_STR], rax
    mov rdi, [rbp - XPW_FILE]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - XPW_STR]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .fail
    mov [rbp - XPW_READ], rax

    mov edi, 16384
    call val_from_i64
    mov [rbp - XPW_ARG], rax

.read_loop:
    mov rdi, [rbp - XPW_READ]
    lea rsi, [rbp - XPW_ARG]
    mov edx, 1
    call obj_call_n
    ERR_NULL .fail_read
    mov [rbp - XPW_CHUNK], rax

    ; Stop when chunk is empty (falsy)
    mov rdi, rax
    call obj_is_true
    ERR_M1 .fail_chunk
    test eax, eax
    jz .eof

    mov rdi, [rbp - XPW_SELF]
    mov rsi, [rbp - XPW_CHUNK]
    call xp_feed_bytes                  ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - XPW_CHUNK]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_read
    jmp .read_loop

.eof:
    mov rax, [rbp - XPW_CHUNK]
    DECREF_V rax, rcx
    mov rax, [rbp - XPW_ARG]
    DECREF_V rax, rcx
    mov rax, [rbp - XPW_READ]
    DECREF_V rax, rcx

    ; Finalize via xp_m_close
    lea rdi, [rbp - XPW_SELF]
    mov esi, 1
    call xp_m_close
    leave
    ret

.fail_chunk:
    mov rax, [rbp - XPW_CHUNK]
    DECREF_V rax, rcx
.fail_read:
    mov rax, [rbp - XPW_ARG]
    DECREF_V rax, rcx
    mov rax, [rbp - XPW_READ]
    DECREF_V rax, rcx
    jmp .fail
.not_init:
    FAIL exc_ValueError_type, "parser not initialized", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC xp_m_parse_whole

;; ============================================================================
;; xp_m_setevents(rdi = args, rsi = nargs) -> None or 0
;; XMLParser._setevents(self, events_queue, events_to_report=None)
;; ============================================================================
XSE_SELF  equ 8
XSE_Q     equ 16
XSE_EVS   equ 24
XSE_FLAGS equ 32
XSE_ITER  equ 40
XSE_ITEM  equ 48
XSE_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_m_setevents, XSE_FRAME
    NO_KEYWORDS_RET "_setevents() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - XSE_SELF], rax
    mov rcx, [rdi + 8]
    mov [rbp - XSE_Q], rcx
    lea rdx, [rel none_singleton]
    cmp rsi, 3
    jb .have_evs
    mov rdx, [rdi + 16]
.have_evs:
    mov [rbp - XSE_EVS], rdx

    cmp qword [rax + PyXmlParserObject.xp_parser], 0
    je .not_init

    ; Default events_to_report = ("end",) when None
    lea rcx, [rel none_singleton]
    cmp rdx, rcx
    jne .parse_iter
    mov qword [rbp - XSE_FLAGS], EV_END
    jmp .commit

.parse_iter:
    mov qword [rbp - XSE_FLAGS], 0
    mov rdi, rdx
    call get_iterator
    ERR_NULL .fail
    mov [rbp - XSE_ITER], rax
.ev_loop:
    mov rdi, [rbp - XSE_ITER]
    call call_iternext
    ERR_PENDING .fail_iter
    test rax, rax
    jz .ev_done
    mov [rbp - XSE_ITEM], rax
    V_TEST_PTR rax, rcx
    ja .bad_ev
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_ev

    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel etp_ev_start]
    call ap_strcmp
    test eax, eax
    jnz .c_end
    or qword [rbp - XSE_FLAGS], EV_START
    jmp .ev_next
.c_end:
    mov rax, [rbp - XSE_ITEM]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel etp_ev_end]
    call ap_strcmp
    test eax, eax
    jnz .c_sns
    or qword [rbp - XSE_FLAGS], EV_END
    jmp .ev_next
.c_sns:
    mov rax, [rbp - XSE_ITEM]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel etp_ev_start_ns]
    call ap_strcmp
    test eax, eax
    jnz .c_ens
    or qword [rbp - XSE_FLAGS], EV_START_NS
    jmp .ev_next
.c_ens:
    mov rax, [rbp - XSE_ITEM]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel etp_ev_end_ns]
    call ap_strcmp
    test eax, eax
    jnz .c_com
    or qword [rbp - XSE_FLAGS], EV_END_NS
    jmp .ev_next
.c_com:
    mov rax, [rbp - XSE_ITEM]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel etp_ev_comment]
    call ap_strcmp
    test eax, eax
    jnz .c_pi
    or qword [rbp - XSE_FLAGS], EV_COMMENT
    jmp .ev_next
.c_pi:
    mov rax, [rbp - XSE_ITEM]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel etp_ev_pi]
    call ap_strcmp
    test eax, eax
    jnz .bad_ev
    or qword [rbp - XSE_FLAGS], EV_PI
.ev_next:
    mov rax, [rbp - XSE_ITEM]
    DECREF_V rax, rcx
    jmp .ev_loop

.ev_done:
    mov rax, [rbp - XSE_ITER]
    DECREF_V rax, rcx

.commit:
    mov r8, [rbp - XSE_SELF]
    mov rax, [rbp - XSE_Q]
    INCREF_V rax, rcx
    mov rdx, [r8 + PyXmlParserObject.xp_events]
    mov [r8 + PyXmlParserObject.xp_events], rax
    XDECREF_V rdx, rcx
    mov r8, [rbp - XSE_SELF]
    mov rax, [rbp - XSE_FLAGS]
    mov [r8 + PyXmlParserObject.xp_ev_flags], rax

    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret

.bad_ev:
    ; Format "unknown event <repr(item)>"
    mov rdi, [rbp - XSE_ITEM]
    call obj_repr                       ; err: fallback to generic msg if 0
    push rax
    sub rsp, 8
    mov rax, [rbp - XSE_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .bad_ev_fallback
    mov [rbp - XSE_ITEM], rax
    lea rdi, [rel etp_s_unk_ev_pre]
    call str_from_cstr_heap
    mov [rbp - XSE_FLAGS], rax
    mov rdi, rax
    mov rsi, [rbp - XSE_ITEM]
    call str_concat                     ; err: both are exact str
    push rax
    sub rsp, 8
    mov rdi, [rbp - XSE_FLAGS]
    call obj_decref
    mov rdi, [rbp - XSE_ITEM]
    call obj_decref
    add rsp, 8
    pop rsi
    push rsi
    sub rsp, 8
    lea rdi, [rel exc_ValueError_type]
    call exc_new
    mov rdi, rax
    call exc_install
    add rsp, 8
    pop rdi
    call obj_decref
    jmp .fail_iter
.bad_ev_fallback:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_iter
    SET_EXC exc_ValueError_type, "unknown event"
.fail_iter:
    mov rax, [rbp - XSE_ITER]
    DECREF_V rax, rcx
    jmp .fail
.not_init:
    FAIL exc_ValueError_type, "parser not initialized", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC xp_m_setevents

;; ============================================================================
;; XMLParser getsets: target, entity, version
;; ============================================================================

;; xp_get_target(rdi = PyXmlParserObject*) -> Value
DEF_FUNC_LOCAL xp_get_target
    mov rax, [rdi + PyXmlParserObject.xp_target]
    test rax, rax
    jnz .ok
    lea rax, [rel none_singleton]
.ok:
    INCREF_V rax, rcx
    leave
    ret
END_FUNC xp_get_target

;; xp_get_entity(rdi = PyXmlParserObject*) -> dict or None
DEF_FUNC_LOCAL xp_get_entity
    mov rax, [rdi + PyXmlParserObject.xp_entity]
    test rax, rax
    jnz .ok
    lea rax, [rel none_singleton]
.ok:
    INCREF_V rax, rcx
    leave
    ret
END_FUNC xp_get_entity

;; xp_get_version(rdi = PyXmlParserObject*) -> "Expat X.Y.Z"
XGV_BUF   equ 48
XGV_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xp_get_version, XGV_FRAME
    call XML_ExpatVersion
    ; XML_ExpatVersion returns "expat_2.x.y"; replace "expat_" with "Expat "
    mov rcx, rax
    cmp byte [rcx], 'e'
    jne .plain
    cmp byte [rcx + 5], '_'
    jne .plain
    add rcx, 6
    lea rdi, [rbp - XGV_BUF]
    mov esi, 44
    lea rdx, [rel etp_s_ver_fmt]
    xor eax, eax
    call snprintf
    lea rdi, [rbp - XGV_BUF]
    call str_from_cstr_heap
    leave
    ret
.plain:
    mov rdi, rax
    call str_from_cstr_heap
    leave
    ret
END_FUNC xp_get_version

;; ============================================================================
;; et_init_parser_types() -> void
;; Populates et_treebuilder_type.tp_dict and et_xmlparser_type.tp_dict.
;; ============================================================================
global et_init_parser_types
DEF_FUNC et_init_parser_types, 8        ; + 1 push = 16, 16-aligned
    push rbx

    ; 1. TreeBuilder
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel tb_dunder_new]
    call add_new_staticmethod

    mov rdi, rbx
    lea rsi, [rel etp_n_init]
    lea rdx, [rel tb_m_init]
    mov ecx, 1
    mov r8, -1
    extern add_method_to_dict_checked_kw
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel etp_n_data]
    lea rdx, [rel tb_m_data]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_start]
    lea rdx, [rel tb_m_start]
    mov ecx, 3
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_end]
    lea rdx, [rel tb_m_end]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_comment]
    lea rdx, [rel tb_m_comment]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_pi]
    lea rdx, [rel tb_m_pi]
    mov ecx, 2
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_close]
    lea rdx, [rel tb_m_close]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    lea rax, [rel et_treebuilder_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 2. XMLParser
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel xp_dunder_new]
    call add_new_staticmethod

    mov rdi, rbx
    lea rsi, [rel etp_n_init]
    lea rdx, [rel xp_m_init]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel etp_n_feed]
    lea rdx, [rel xp_m_feed]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_close]
    lea rdx, [rel xp_m_close]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_flush]
    lea rdx, [rel xp_m_flush]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_parse_whole]
    lea rdx, [rel xp_m_parse_whole]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_n_setevents]
    lea rdx, [rel xp_m_setevents]
    mov ecx, 2
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel etp_a_target]
    lea rdx, [rel xp_get_target]
    xor ecx, ecx
    lea r8, [rel et_xmlparser_type]
    call et_add_getset

    mov rdi, rbx
    lea rsi, [rel etp_a_entity]
    lea rdx, [rel xp_get_entity]
    xor ecx, ecx
    lea r8, [rel et_xmlparser_type]
    call et_add_getset

    mov rdi, rbx
    lea rsi, [rel etp_a_version]
    lea rdx, [rel xp_get_version]
    xor ecx, ecx
    lea r8, [rel et_xmlparser_type]
    call et_add_getset

    lea rax, [rel et_xmlparser_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; Resolve optional Expat >= 2.6.0 reparse deferral APIs via dlsym
    xor edi, edi                        ; RTLD_DEFAULT
    lea rsi, [rel etp_sym_get_reparse]
    call dlsym
    mov [rel xp_get_reparse], rax
    xor edi, edi
    lea rsi, [rel etp_sym_set_reparse]
    call dlsym
    mov [rel xp_set_reparse], rax

    pop rbx
    leave
    ret
END_FUNC et_init_parser_types

section .bss
alignb 8
xp_get_reparse: resq 1
xp_set_reparse: resq 1

section .data
align 8
global et_treebuilder_type
et_treebuilder_type:
    dq 0x00000000FFFFFFFF
    dq 0
    dq type_type
    dq etp_tb_tp_name
    dq PyTreeBuilderObject_size
    dq tb_dealloc
    dq 0
    dq 0
    dq 0
    dq 0
    dq instance_getattr
    dq instance_setattr
    dq 0
    dq 0
    dq 0
    dq 0
    dq type_call
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC
    dq 0
    dq tb_traverse
    dq tb_clear_slot
    dq 0
    dq 0
    dq 0
    dq 0                        ; tp_version

align 8
global et_xmlparser_type
et_xmlparser_type:
    dq 0x00000000FFFFFFFF
    dq 0
    dq type_type
    dq etp_xp_tp_name
    dq PyXmlParserObject_size
    dq xp_dealloc
    dq 0
    dq 0
    dq 0
    dq 0
    dq instance_getattr
    dq instance_setattr
    dq 0
    dq 0
    dq 0
    dq 0
    dq type_call
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR
    dq 0
    dq xp_traverse
    dq xp_clear_slot
    dq 0
    dq 0
    dq 0
    dq 0                        ; tp_version

section .rodata
etp_tb_tp_name:    db "xml.etree.ElementTree.TreeBuilder", 0
etp_xp_tp_name:    db "xml.etree.ElementTree.XMLParser", 0
etp_n_TreeBuilder: db "TreeBuilder", 0
etp_n_XMLParser:   db "XMLParser", 0
etp_n_init:        db "__init__", 0
etp_n_data:        db "data", 0
etp_n_start:       db "start", 0
etp_n_end:         db "end", 0
etp_n_comment:     db "comment", 0
etp_n_pi:          db "pi", 0
etp_n_close:       db "close", 0
etp_n_append:      db "append", 0
etp_n_feed:        db "feed", 0
etp_n_flush:       db "flush", 0
etp_n_parse_whole: db "_parse_whole", 0
etp_n_setevents:   db "_setevents", 0
etp_n_read:        db "read", 0
etp_n_start_ns:    db "start_ns", 0
etp_n_end_ns:      db "end_ns", 0
etp_n_doctype:     db "doctype", 0

etp_ev_start:      db "start", 0
etp_ev_end:        db "end", 0
etp_ev_start_ns:   db "start-ns", 0
etp_ev_end_ns:     db "end-ns", 0
etp_ev_comment:    db "comment", 0
etp_ev_pi:         db "pi", 0

etp_a_tag:         db "tag", 0
etp_a_text:        db "text", 0
etp_a_tail:        db "tail", 0
etp_a_code:        db "code", 0
etp_a_position:    db "position", 0
etp_a_target:      db "target", 0
etp_a_entity:      db "entity", 0
etp_a_version:     db "version", 0

etp_kw_ef:         db "element_factory", 0
etp_kw_cf:         db "comment_factory", 0
etp_kw_pf:         db "pi_factory", 0
etp_kw_ic:         db "insert_comments", 0
etp_kw_ip:         db "insert_pis", 0
etp_kw_target:     db "target", 0
etp_kw_encoding:   db "encoding", 0

etp_s_empty:          db 0
etp_s_utf8:           db "utf-8", 0
etp_s_pyexpat:        db "pyexpat", 0
etp_s_enc_map:        db "_encoding_map", 0
etp_s_ver_fmt:        db "Expat %s", 0
etp_s_err_fmt:        db "%s: line %lu, column %lu", 0
etp_s_unknown_err:    db "unknown XML parse error", 0
etp_s_undef_ent_fmt:  db "undefined entity &%s;", 0
etp_s_unk_ev_pre:     db "unknown event ", 0
etp_s_doctype_warn:   db "The doctype() method of XMLParser is ignored.  Define doctype() method on the TreeBuilder target.", 0
etp_sym_get_reparse:  db "XML_GetReparseDeferralEnabled", 0
etp_sym_set_reparse:  db "XML_SetReparseDeferralEnabled", 0

align 8
xp_probe_names:
    dq etp_n_start, etp_n_end, etp_n_data, etp_n_comment, etp_n_pi
    dq etp_n_close, etp_n_doctype, 0

align 8
tb_init_kwnames:
    dq etp_kw_ef, etp_kw_cf, etp_kw_pf, etp_kw_ic, etp_kw_ip, 0

xp_init_kwnames:
    dq etp_kw_target, etp_kw_encoding, 0
