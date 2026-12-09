; elementtree_ops.asm - native `xml.etree.ElementTree.Element` methods.
;
; Implements clear, get, set, keys, items, append, extend, insert, remove,
; makeelement, iter, itertext, find, findtext, findall, iterfind, __copy__,
; __deepcopy__, __getstate__, __setstate__, __sizeof__.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"


extern add_method_to_dict_checked
extern ap_memmove
extern call_iternext
extern dict_copy_shallow
extern dict_get
extern dict_new
extern dict_set
extern dict_set_str
extern dict_type
extern et_element_alloc
extern et_ensure_children
extern et_is_element
extern et_iter_new
extern exc_TypeError_type
extern exc_ValueError_type
extern get_iterator
extern import_module
extern list_append
extern list_new
extern list_type
extern math_bind_kw_named
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_richcompare_bool
extern set_exception
extern str_from_cstr_heap
extern sys_modules_dict
extern tuple_new

; Mirror of PyElementObject from elementtree.asm
struc PyElementObject
    OB_HEAD
    .el_tag:        resq 1  ; +24
    .el_text:       resq 1  ; +32
    .el_tail:       resq 1  ; +40
    .el_attrib:     resq 1  ; +48
    .el_children:   resq 1  ; +56
endstruc

section .text

;; ============================================================================
;; et_method_clear(rdi = args, rsi = nargs) -> None
;; Resets attrib, children, text, tail safely (swap before decref: bpo-31728).
;; ============================================================================
EC_TEXT   equ 8
EC_TAIL   equ 16
EC_ATTR   equ 24
EC_CHILD  equ 32
EC_FRAME  equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL et_method_clear, EC_FRAME
    NO_KEYWORDS_RET "clear() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov rax, [rcx + PyElementObject.el_text]
    mov [rbp - EC_TEXT], rax
    mov rax, [rcx + PyElementObject.el_tail]
    mov [rbp - EC_TAIL], rax
    mov rax, [rcx + PyElementObject.el_attrib]
    mov [rbp - EC_ATTR], rax
    mov rax, [rcx + PyElementObject.el_children]
    mov [rbp - EC_CHILD], rax

    LOAD_NONE rdx
    INCREF rdx
    mov [rcx + PyElementObject.el_text], rdx
    INCREF rdx
    mov [rcx + PyElementObject.el_tail], rdx
    mov qword [rcx + PyElementObject.el_attrib], 0
    mov qword [rcx + PyElementObject.el_children], 0

    mov rax, [rbp - EC_TEXT]
    XDECREF_V rax, rcx
    mov rax, [rbp - EC_TAIL]
    XDECREF_V rax, rcx
    mov rax, [rbp - EC_ATTR]
    XDECREF_V rax, rcx
    mov rax, [rbp - EC_CHILD]
    XDECREF_V rax, rcx

    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_clear

;; ============================================================================
;; et_method_get(rdi = args, rsi = nargs) -> Value or 0
;; Element.get(self, key, default=None) — holds strong ref on attrib across
;; dict_get (issue 27946: test_dict_disappearing_during_get_item).
;; ============================================================================
EG_SELF   equ 8
EG_ARGS   equ 16
EG_KW1    equ 24                        ; default (out[1])
EG_KW0    equ 32                        ; key     (out[0], lowest addr)
EG_ATTR   equ 40
EG_FRAME  equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_method_get, EG_FRAME
    mov rax, [rdi]
    mov [rbp - EG_SELF], rax
    add rdi, 8
    dec rsi
    mov [rbp - EG_ARGS], rdi
    mov qword [rbp - EG_KW0], 0
    mov qword [rbp - EG_KW1], 0

    lea rdx, [rel et_get_kwnames]
    lea rcx, [rbp - EG_KW0]
    lea r8, [rel et_n_get]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 2
    ja .too_many
    mov r8, [rbp - EG_ARGS]
    xor ecx, ecx
.fill:
    cmp rcx, rax
    jae .chk
    cmp qword [rbp - EG_KW0 + rcx*8], 0
    jne .dup
    mov rdx, [r8 + rcx*8]
    mov [rbp - EG_KW0 + rcx*8], rdx
    inc rcx
    jmp .fill
.chk:
    cmp qword [rbp - EG_KW0], 0
    je .missing
    cmp qword [rbp - EG_KW1], 0
    jne .have_def
    LOAD_NONE rax
    mov [rbp - EG_KW1], rax
.have_def:
    mov rcx, [rbp - EG_SELF]
    mov rdi, [rcx + PyElementObject.el_attrib]
    test rdi, rdi
    jz .ret_def
    ; Strong reference protects attrib dict if key.__hash__ mutates elem.attrib!
    INCREF rdi
    mov [rbp - EG_ATTR], rdi
    mov rsi, [rbp - EG_KW0]
    call dict_get                       ; err: checked via current_exception after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - EG_ATTR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jnz .ret_found
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
.ret_def:
    mov rax, [rbp - EG_KW1]
    INCREF_V rax, rcx
.ret_found:
    leave
    ret
.too_many:
    FAIL exc_TypeError_type, "get() takes at most 2 arguments", .fail
.dup:
    FAIL exc_TypeError_type, "get() got multiple values for argument", .fail
.missing:
    FAIL exc_TypeError_type, "get() missing required argument 'key'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_get

;; ============================================================================
;; et_method_set(rdi = args, rsi = nargs) -> None or 0
;; Element.set(self, key, value)
;; ============================================================================
ES_SELF   equ 8
ES_KEY    equ 16
ES_VAL    equ 24
ES_FRAME  equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL et_method_set, ES_FRAME
    NO_KEYWORDS_RET "set() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - ES_SELF], rax
    mov rcx, [rdi + ARG1]
    mov [rbp - ES_KEY], rcx
    mov rdx, [rdi + ARG2]
    mov [rbp - ES_VAL], rdx

    mov rdi, [rax + PyElementObject.el_attrib]
    test rdi, rdi
    jnz .have_dict
    call dict_new
    mov rcx, [rbp - ES_SELF]
    mov [rcx + PyElementObject.el_attrib], rax
    mov rdi, rax
.have_dict:
    mov rsi, [rbp - ES_KEY]
    mov rdx, [rbp - ES_VAL]
    call dict_set
    ERR_M1 .fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_set

;; ============================================================================
;; et_method_keys(rdi = args, rsi = nargs) -> list of attrib keys
;; ============================================================================
EK_LIST   equ 8
EK_DICT   equ 16
EK_IDX    equ 24
EK_CAP    equ 32
EK_FRAME  equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL et_method_keys, EK_FRAME
    NO_KEYWORDS_RET "keys() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rcx, [rax + PyElementObject.el_attrib]
    mov [rbp - EK_DICT], rcx

    xor edi, edi
    call list_new
    mov [rbp - EK_LIST], rax
    mov rcx, [rbp - EK_DICT]
    test rcx, rcx
    jz .done
    mov rax, [rcx + PyDictObject.capacity]
    mov [rbp - EK_CAP], rax
    mov qword [rbp - EK_IDX], 0
.loop:
    mov rcx, [rbp - EK_IDX]
    cmp rcx, [rbp - EK_CAP]
    jae .done
    mov rdx, [rbp - EK_DICT]
    mov rdx, [rdx + PyDictObject.entries]
    imul r8, rcx, DICT_ENTRY_SIZE
    add rdx, r8
    ENTRY_CLASSIFY rdx, .next, .next
    mov rdi, [rbp - EK_LIST]
    mov rsi, [rdx + DictEntry.key]
    call list_append
    ERR_M1 .fail_list
.next:
    inc qword [rbp - EK_IDX]
    jmp .loop
.done:
    mov rax, [rbp - EK_LIST]
    leave
    ret
.fail_list:
    mov rdi, [rbp - EK_LIST]
    call obj_decref
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_keys

;; ============================================================================
;; et_method_items(rdi = args, rsi = nargs) -> list of (k, v) tuples
;; ============================================================================
EI_LIST   equ 8
EI_DICT   equ 16
EI_IDX    equ 24
EI_CAP    equ 32
EI_TUP    equ 40
EI_FRAME  equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_method_items, EI_FRAME
    NO_KEYWORDS_RET "items() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov rcx, [rax + PyElementObject.el_attrib]
    mov [rbp - EI_DICT], rcx

    xor edi, edi
    call list_new
    mov [rbp - EI_LIST], rax
    mov rcx, [rbp - EI_DICT]
    test rcx, rcx
    jz .done
    mov rax, [rcx + PyDictObject.capacity]
    mov [rbp - EI_CAP], rax
    mov qword [rbp - EI_IDX], 0
.loop:
    mov rcx, [rbp - EI_IDX]
    cmp rcx, [rbp - EI_CAP]
    jae .done
    mov rdx, [rbp - EI_DICT]
    mov rdx, [rdx + PyDictObject.entries]
    imul r8, rcx, DICT_ENTRY_SIZE
    add rdx, r8
    ENTRY_CLASSIFY rdx, .next, .next
    push rdx
    sub rsp, 8
    mov edi, 2
    call tuple_new
    add rsp, 8
    pop rdx
    mov [rbp - EI_TUP], rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rdx + DictEntry.key]
    INCREF_V r9, r10
    mov [r8], r9
    mov r9, [rdx + DictEntry.value]
    INCREF_V r9, r10
    mov [r8 + 8], r9
    mov rdi, [rbp - EI_LIST]
    mov rsi, rax
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - EI_TUP]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_M1 .fail_list
.next:
    inc qword [rbp - EI_IDX]
    jmp .loop
.done:
    mov rax, [rbp - EI_LIST]
    leave
    ret
.fail_list:
    mov rdi, [rbp - EI_LIST]
    call obj_decref
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_items

;; ============================================================================
;; et_method_append(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
EA_SELF   equ 8
EA_SUB    equ 16
EA_FRAME  equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL et_method_append, EA_FRAME
    NO_KEYWORDS_RET "append() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - EA_SELF], rax
    mov rcx, [rdi + ARG1]
    mov [rbp - EA_SUB], rcx

    mov rdi, rcx
    call et_is_element
    test eax, eax
    jz .bad_elem

    mov rdi, [rbp - EA_SELF]
    call et_ensure_children
    mov rdi, rax
    mov rsi, [rbp - EA_SUB]
    call list_append
    ERR_M1 .fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.bad_elem:
    FAIL exc_TypeError_type, "append() argument must be xml.etree.ElementTree.Element", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_append

;; ============================================================================
;; et_method_extend(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
EX_SELF   equ 8
EX_ITER   equ 16
EX_ITEM   equ 24
EX_CH     equ 32
EX_FRAME  equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL et_method_extend, EX_FRAME
    NO_KEYWORDS_RET "extend() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - EX_SELF], rax
    mov rcx, [rdi + ARG1]

    ; Collect via iterator (handles self.extend(self) safely by snapshotting
    ; if rcx == self!)
    cmp rax, rcx
    je .self_extend

    mov rdi, rcx
    call get_iterator
    ERR_NULL .fail
    mov [rbp - EX_ITER], rax

.loop:
    mov rdi, [rbp - EX_ITER]
    call call_iternext
    ERR_PENDING .fail_iter
    test rax, rax
    jz .done_iter
    mov [rbp - EX_ITEM], rax
    mov rdi, rax
    call et_is_element
    test eax, eax
    jz .bad_elem
    mov rdi, [rbp - EX_SELF]
    call et_ensure_children
    mov rdi, rax
    mov rsi, [rbp - EX_ITEM]
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - EX_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_iter
    jmp .loop

.done_iter:
    mov rax, [rbp - EX_ITER]
    DECREF_V rax, rcx
    LOAD_NONE rax
    INCREF rax
    leave
    ret

.self_extend:
    mov rdi, rax
    mov rax, [rdi + PyElementObject.el_children]
    test rax, rax
    jz .ret_none
    mov [rbp - EX_CH], rax
    mov rcx, [rax + PyListObject.ob_size]
    xor edx, edx
.se_loop:
    cmp rdx, rcx
    jae .ret_none
    push rcx
    push rdx
    mov rax, [rbp - EX_CH]
    mov r8, [rax + PyListObject.ob_item]
    mov rsi, [r8 + rdx*8]
    mov rdi, rax
    call list_append
    pop rdx
    pop rcx
    ERR_M1 .fail
    inc rdx
    jmp .se_loop
.ret_none:
    LOAD_NONE rax
    INCREF rax
    leave
    ret

.bad_elem:
    mov rax, [rbp - EX_ITEM]
    DECREF_V rax, rcx
    SET_EXC exc_TypeError_type, "extend() argument must contain Elements"
.fail_iter:
    mov rax, [rbp - EX_ITER]
    DECREF_V rax, rcx
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_extend

;; ============================================================================
;; et_method_insert(rdi = args, rsi = nargs) -> None or 0
;; Element.insert(self, index, subelement)
;; ============================================================================
EINS_SELF  equ 8
EINS_IDX   equ 16
EINS_SUB   equ 24
EINS_A2    equ 32                       ; subelement (args[2])
EINS_A1    equ 40                       ; index      (args[1])
EINS_A0    equ 48                       ; children   (args[0], lowest addr)
EINS_FRAME equ 48                       ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_method_insert, EINS_FRAME
    NO_KEYWORDS_RET "insert() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - EINS_SELF], rax
    mov rcx, [rdi + ARG1]
    mov [rbp - EINS_IDX], rcx
    mov rdx, [rdi + ARG2]
    mov [rbp - EINS_SUB], rdx

    mov rdi, rdx
    call et_is_element
    test eax, eax
    jz .bad_elem

    mov rdi, [rbp - EINS_SELF]
    call et_ensure_children
    ; list_method_insert takes 16-byte stride? Check: in apython methods use
    ; 8-byte Value slots now — wait: call list.insert via obj_getattr_opt so
    ; stride/signature is always guaranteed!
    mov [rbp - EINS_A0], rax
    lea rdi, [rel et_n_insert]
    call str_from_cstr_heap
    mov [rbp - EINS_SELF], rax          ; temp name str
    mov rdi, [rbp - EINS_A0]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - EINS_SELF]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .fail
    mov [rbp - EINS_SELF], rax          ; bound insert method

    mov rcx, [rbp - EINS_IDX]
    mov [rbp - EINS_A0], rcx
    mov rcx, [rbp - EINS_SUB]
    mov [rbp - EINS_A1], rcx
    mov rdi, rax
    lea rsi, [rbp - EINS_A0]
    mov edx, 2
    call obj_call_n                     ; err: checked via ERR_NULL after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - EINS_SELF]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_NULL .fail
    leave
    ret
.bad_elem:
    FAIL exc_TypeError_type, "insert() argument 2 must be xml.etree.ElementTree.Element", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_insert

;; ============================================================================
;; et_method_remove(rdi = args, rsi = nargs) -> None or 0
;; Fails: 0
;; Element.remove(self, subelement)
;; Re-reads self->el_children on every iteration and before deletion so
;; reentrant __eq__ mutations (root.clear(), del root[:]) match CPython
;; _elementtree.c (gh-126033).
;; ============================================================================
ERM_LIST  equ 8
ERM_RC    equ 16
ERM_FRAME equ 16                        ; + 4 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_method_remove, ERM_FRAME
    push rbx
    push r12
    push r13
    push r14
    NO_KEYWORDS_RET "remove() takes no keyword arguments", .fail
    mov rbx, [rdi]                      ; self (PyElementObject*)
    mov r12, [rdi + ARG1]               ; subelement (Value)
    xor r14d, r14d                      ; index = 0

.loop:
    mov rdi, [rbx + PyElementObject.el_children]
    test rdi, rdi
    jz .not_in_list
    OBJ_LOCK rdi
    cmp qword [rdi + PyListObject.ob_item], 0
    je .unlock_not_found
    cmp r14, [rdi + PyListObject.ob_size]
    jge .unlock_not_found
    mov rax, [rdi + PyListObject.ob_item]
    mov r13, [rax + r14 * 8]
    cmp r13, r12
    je .found_locked
    INCREF_V r13, rdx
    OBJ_UNLOCK rdi
    mov rdi, r13
    mov rsi, r12
    mov edx, PY_EQ
    call obj_richcompare_bool           ; err: checked below after dropping pin
    mov [rbp - ERM_RC], rax
    DECREF_V r13, rcx
    mov rax, [rbp - ERM_RC]
    cmp eax, -1
    je .fail
    test eax, eax
    jnz .reacquire_found
    inc r14
    jmp .loop

.reacquire_found:
    mov rdi, [rbx + PyElementObject.el_children]
    test rdi, rdi
    jz .ret_none
    OBJ_LOCK rdi
    cmp qword [rdi + PyListObject.ob_item], 0
    je .unlock_ret_none
    cmp r14, [rdi + PyListObject.ob_size]
    jge .unlock_ret_none

.found_locked:
    mov [rbp - ERM_LIST], rdi
    mov rax, [rdi + PyListObject.ob_item]
    mov r13, [rax + r14 * 8]            ; removed child, decref'd outside lock
    mov rdx, [rdi + PyListObject.ob_size]
    sub rdx, r14
    dec rdx
    shl rdx, 3
    jz .shrink
    lea rdi, [rax + r14 * 8]
    lea rsi, [rdi + 8]
    call ap_memmove
    mov rdi, [rbp - ERM_LIST]
.shrink:
    dec qword [rdi + PyListObject.ob_size]
    OBJ_UNLOCK rdi
    DECREF_V r13, rcx
    jmp .ret_none

.unlock_ret_none:
    OBJ_UNLOCK rdi
.ret_none:
    RET_NONE
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.unlock_not_found:
    OBJ_UNLOCK rdi
.not_in_list:
    FAIL exc_ValueError_type, "list.remove(x): x not in list", .fail
.fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC et_method_remove

;; ============================================================================
;; et_method_makeelement(rdi = args, rsi = nargs) -> Element or 0
;; Element.makeelement(self, tag, attrib) -> type(self)(tag, attrib)
;; ============================================================================
EME_A1    equ 8                         ; attrib (args[1])
EME_A0    equ 16                        ; tag    (args[0], lowest addr)
EME_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL et_method_makeelement, EME_FRAME
    NO_KEYWORDS_RET "makeelement() takes no keyword arguments", .fail
    mov rax, [rdi]                      ; self
    mov rcx, [rdi + ARG1]                  ; tag
    mov rdx, [rdi + ARG2]                 ; attrib
    mov [rbp - EME_A0], rcx
    mov [rbp - EME_A1], rdx
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rbp - EME_A0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_makeelement

;; ============================================================================
;; et_method_iter(rdi = args, rsi = nargs) -> ElementIter or 0
;; Element.iter(self, tag=None)
;; ============================================================================
EIT_SELF  equ 8
EIT_ARGS  equ 16
EIT_KW0   equ 24
EIT_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL et_method_iter, EIT_FRAME
    mov rax, [rdi]
    mov [rbp - EIT_SELF], rax
    add rdi, 8
    dec rsi
    mov [rbp - EIT_ARGS], rdi
    mov qword [rbp - EIT_KW0], 0
    lea rdx, [rel et_iter_kwnames]
    lea rcx, [rbp - EIT_KW0]
    lea r8, [rel et_n_iter]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 1
    ja .too_many
    test rax, rax
    jz .chk_tag
    cmp qword [rbp - EIT_KW0], 0
    jne .dup
    mov r8, [rbp - EIT_ARGS]
    mov rdx, [r8]
    mov [rbp - EIT_KW0], rdx
.chk_tag:
    mov rsi, [rbp - EIT_KW0]
    test rsi, rsi
    jz .match_all
    LOAD_NONE rcx
    cmp rsi, rcx
    je .match_all
    ; Wildcard "*" also matches all tags
    V_TEST_PTR rsi, rax
    ja .run_iter
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .run_iter
    cmp qword [rsi + PyStrObject.ob_size], 1
    jne .run_iter
    cmp byte [rsi + PyStrObject.data], '*'
    jne .run_iter
.match_all:
    xor esi, esi
.run_iter:
    mov rdi, [rbp - EIT_SELF]
    xor edx, edx
    call et_iter_new
    ERR_NULL .fail
    leave
    ret
.too_many:
    FAIL exc_TypeError_type, "iter() takes at most 1 argument", .fail
.dup:
    FAIL exc_TypeError_type, "iter() got multiple values for argument 'tag'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_iter

;; ============================================================================
;; et_method_itertext(rdi = args, rsi = nargs) -> ElementIter (text mode) or 0
;; ============================================================================
DEF_FUNC_LOCAL et_method_itertext
    NO_KEYWORDS_RET "itertext() takes no keyword arguments", .fail
    mov rdi, [rdi]
    xor esi, esi
    mov edx, 1
    call et_iter_new
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_itertext

;; ============================================================================
;; et_call_elementpath(rdi = fn_name cstr, rsi = args, rdx = nargs) -> Value or 0
;; Forwards find/findtext/findall/iterfind (including any kw_names_pending!)
;; straight to xml.etree.ElementPath.<fn_name>(self, ...).
;; Fails: 0
;; ============================================================================
ECP_NAME  equ 8
ECP_ARGS  equ 16
ECP_NARGS equ 24
ECP_KWN   equ 32
ECP_MOD   equ 40
ECP_STR   equ 48
ECP_FN    equ 56
ECP_FRAME equ 64                        ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL et_call_elementpath, ECP_FRAME
    mov [rbp - ECP_NAME], rdi
    mov [rbp - ECP_ARGS], rsi
    mov [rbp - ECP_NARGS], rdx
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - ECP_KWN], rax

    ; Lookup sys.modules["xml.etree.ElementPath"] (import if missing)
    lea rdi, [rel et_s_ep_mod]
    call str_from_cstr_heap
    mov [rbp - ECP_STR], rax
    mov rdi, [rel sys_modules_dict]
    mov rsi, rax
    call dict_get                       ; err: checked via current_exception
    test rax, rax
    jnz .have_mod_borrowed
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_str
    ; Not yet imported: import_module(str, None, 0) then re-fetch from sys.modules
    mov rdi, [rbp - ECP_STR]
    LOAD_NONE rsi
    xor edx, edx
    call import_module
    ERR_NULL .fail_str
    DECREF_V rax, rcx
    mov rdi, [rel sys_modules_dict]
    mov rsi, [rbp - ECP_STR]
    call dict_get                       ; err: checked below
    test rax, rax
    jz .fail_str
.have_mod_borrowed:
    ; dict_get returns an owned reference; do not double-INCREF
    mov [rbp - ECP_MOD], rax
    mov rdi, [rbp - ECP_STR]
    call obj_decref
    jmp .have_mod
.fail_str:
    mov rdi, [rbp - ECP_STR]
    call obj_decref
    jmp .fail
.have_mod:

    mov rdi, [rbp - ECP_NAME]
    call str_from_cstr_heap
    mov [rbp - ECP_STR], rax
    mov rdi, [rbp - ECP_MOD]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - ECP_STR]
    call obj_decref
    mov rax, [rbp - ECP_MOD]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_NULL .fail
    mov [rbp - ECP_FN], rax

    ; Forward exact args + kw_names_pending
    mov rcx, [rbp - ECP_KWN]
    mov [gs:ThreadState.kw_names_pending], rcx
    mov rdi, rax
    mov rsi, [rbp - ECP_ARGS]
    mov rdx, [rbp - ECP_NARGS]
    call obj_call_n                     ; err: returned directly after decref
    mov qword [gs:ThreadState.kw_names_pending], 0
    push rax
    sub rsp, 8
    mov rax, [rbp - ECP_FN]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC et_call_elementpath

;; et_method_find(rdi = args, rsi = nargs) -> Element/None or 0
DEF_FUNC_LOCAL et_method_find
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel et_n_find]
    call et_call_elementpath
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_find

;; et_method_findtext(rdi = args, rsi = nargs) -> str/default or 0
DEF_FUNC_LOCAL et_method_findtext
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel et_n_findtext]
    call et_call_elementpath
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_findtext

;; et_method_findall(rdi = args, rsi = nargs) -> list or 0
DEF_FUNC_LOCAL et_method_findall
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel et_n_findall]
    call et_call_elementpath
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_findall

;; et_method_iterfind(rdi = args, rsi = nargs) -> iterator or 0
DEF_FUNC_LOCAL et_method_iterfind
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel et_n_iterfind]
    call et_call_elementpath
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_iterfind

;; ============================================================================
;; et_method_copy(rdi = args, rsi = nargs) -> shallow Element copy or 0
;; ============================================================================
ECP2_SELF  equ 8
ECP2_ATTR  equ 16
ECP2_NEW   equ 24
ECP2_CH    equ 32
ECP2_IDX   equ 40
ECP2_LEN   equ 48
ECP2_FRAME equ 48                       ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL et_method_copy, ECP2_FRAME
    NO_KEYWORDS_RET "__copy__() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - ECP2_SELF], rax

    ; Copy attrib dict if present
    mov rdi, [rax + PyElementObject.el_attrib]
    test rdi, rdi
    jz .no_attr
    call dict_copy_shallow
    ERR_NULL .fail
    mov [rbp - ECP2_ATTR], rax
    jmp .alloc_new
.no_attr:
    mov qword [rbp - ECP2_ATTR], 0

.alloc_new:
    mov rax, [rbp - ECP2_SELF]
    mov rdi, [rax + PyObject.ob_type]
    call et_element_alloc
    ERR_NULL .fail_attr
    mov [rbp - ECP2_NEW], rax

    ; Copy tag, text, tail, attrib
    mov r8, [rbp - ECP2_SELF]
    mov r9, [r8 + PyElementObject.el_tag]
    INCREF_V r9, rcx
    mov rdx, [rax + PyElementObject.el_tag]
    mov [rax + PyElementObject.el_tag], r9
    XDECREF_V rdx, rcx

    mov rax, [rbp - ECP2_NEW]
    mov r8, [rbp - ECP2_SELF]
    mov r9, [r8 + PyElementObject.el_text]
    INCREF_V r9, rcx
    mov rdx, [rax + PyElementObject.el_text]
    mov [rax + PyElementObject.el_text], r9
    XDECREF_V rdx, rcx

    mov rax, [rbp - ECP2_NEW]
    mov r8, [rbp - ECP2_SELF]
    mov r9, [r8 + PyElementObject.el_tail]
    INCREF_V r9, rcx
    mov rdx, [rax + PyElementObject.el_tail]
    mov [rax + PyElementObject.el_tail], r9
    XDECREF_V rdx, rcx

    mov rax, [rbp - ECP2_NEW]
    mov rdx, [rbp - ECP2_ATTR]
    mov [rax + PyElementObject.el_attrib], rdx

    ; Shallow-copy children list if non-empty
    mov r8, [rbp - ECP2_SELF]
    mov rcx, [r8 + PyElementObject.el_children]
    test rcx, rcx
    jz .done
    mov rdx, [rcx + PyListObject.ob_size]
    test rdx, rdx
    jz .done
    mov [rbp - ECP2_CH], rcx
    mov [rbp - ECP2_LEN], rdx
    mov qword [rbp - ECP2_IDX], 0
.ch_loop:
    mov rcx, [rbp - ECP2_IDX]
    cmp rcx, [rbp - ECP2_LEN]
    jae .done
    mov rdi, [rbp - ECP2_NEW]
    call et_ensure_children
    mov r8, [rbp - ECP2_CH]
    mov r8, [r8 + PyListObject.ob_item]
    mov rcx, [rbp - ECP2_IDX]
    mov rsi, [r8 + rcx*8]
    mov rdi, rax
    call list_append
    ERR_M1 .fail_new
    inc qword [rbp - ECP2_IDX]
    jmp .ch_loop

.done:
    mov rax, [rbp - ECP2_NEW]
    leave
    ret
.fail_new:
    mov rdi, [rbp - ECP2_NEW]
    call obj_decref
    jmp .fail
.fail_attr:
    mov rax, [rbp - ECP2_ATTR]
    XDECREF_V rax, rcx
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_copy

;; ============================================================================
;; et_method_deepcopy(rdi = args, rsi = nargs) -> deep Element copy or 0
;; Element.__deepcopy__(self, memo)
;; ============================================================================
EDC_SELF  equ 8
EDC_MEMO  equ 16
EDC_DCFN  equ 24
EDC_NEW   equ 32
EDC_STR   equ 40
EDC_KEY   equ 48
EDC_A1    equ 56                        ; memo (args[1])
EDC_A0    equ 64                        ; obj  (args[0], lowest addr)
EDC_FRAME equ 64                        ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL et_method_deepcopy, EDC_FRAME
    NO_KEYWORDS_RET "__deepcopy__() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - EDC_SELF], rax
    mov rcx, [rdi + ARG1]
    mov [rbp - EDC_MEMO], rcx

    ; Import copy.deepcopy
    lea rdi, [rel et_s_copy_mod]
    call str_from_cstr_heap
    mov [rbp - EDC_STR], rax
    mov rdi, rax
    LOAD_NONE rsi
    xor edx, edx
    call import_module                  ; err: checked via ERR_NULL after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - EDC_STR]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .fail
    mov [rbp - EDC_NEW], rax            ; temporarily holds copy module
    lea rdi, [rel et_s_deepcopy]
    call str_from_cstr_heap
    mov [rbp - EDC_STR], rax
    mov rdi, [rbp - EDC_NEW]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - EDC_STR]
    call obj_decref
    mov rax, [rbp - EDC_NEW]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_NULL .fail
    mov [rbp - EDC_DCFN], rax

    ; Allocate new element and register in memo[id(self)] = new_elem first!
    mov rax, [rbp - EDC_SELF]
    mov rdi, [rax + PyObject.ob_type]
    call et_element_alloc
    ERR_NULL .fail_fn
    mov [rbp - EDC_NEW], rax

    mov rdi, [rbp - EDC_SELF]
    call val_from_i64
    mov [rbp - EDC_KEY], rax
    mov rdi, [rbp - EDC_MEMO]
    mov rsi, rax
    mov rdx, [rbp - EDC_NEW]
    call dict_set                       ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - EDC_KEY]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_new

    ; Deepcopy tag, text, tail, attrib, children
    mov rax, [rbp - EDC_MEMO]
    mov [rbp - EDC_A1], rax

    ; tag
    mov r8, [rbp - EDC_SELF]
    mov rax, [r8 + PyElementObject.el_tag]
    mov [rbp - EDC_A0], rax
    mov rdi, [rbp - EDC_DCFN]
    lea rsi, [rbp - EDC_A0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail_new
    mov r8, [rbp - EDC_NEW]
    mov rdx, [r8 + PyElementObject.el_tag]
    mov [r8 + PyElementObject.el_tag], rax
    XDECREF_V rdx, rcx

    ; text
    mov r8, [rbp - EDC_SELF]
    mov rax, [r8 + PyElementObject.el_text]
    mov [rbp - EDC_A0], rax
    mov rdi, [rbp - EDC_DCFN]
    lea rsi, [rbp - EDC_A0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail_new
    mov r8, [rbp - EDC_NEW]
    mov rdx, [r8 + PyElementObject.el_text]
    mov [r8 + PyElementObject.el_text], rax
    XDECREF_V rdx, rcx

    ; tail
    mov r8, [rbp - EDC_SELF]
    mov rax, [r8 + PyElementObject.el_tail]
    mov [rbp - EDC_A0], rax
    mov rdi, [rbp - EDC_DCFN]
    lea rsi, [rbp - EDC_A0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail_new
    mov r8, [rbp - EDC_NEW]
    mov rdx, [r8 + PyElementObject.el_tail]
    mov [r8 + PyElementObject.el_tail], rax
    XDECREF_V rdx, rcx

    ; attrib (if non-NULL)
    mov r8, [rbp - EDC_SELF]
    mov rax, [r8 + PyElementObject.el_attrib]
    test rax, rax
    jz .dc_children
    mov [rbp - EDC_A0], rax
    mov rdi, [rbp - EDC_DCFN]
    lea rsi, [rbp - EDC_A0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail_new
    mov r8, [rbp - EDC_NEW]
    mov [r8 + PyElementObject.el_attrib], rax

.dc_children:
    mov r8, [rbp - EDC_SELF]
    mov rax, [r8 + PyElementObject.el_children]
    test rax, rax
    jz .done
    cmp qword [rax + PyListObject.ob_size], 0
    je .done
    mov [rbp - EDC_A0], rax
    mov rdi, [rbp - EDC_DCFN]
    lea rsi, [rbp - EDC_A0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail_new
    ; Validate copied children is a list and every child is an Element
    V_TEST_PTR rax, rcx
    ja .bad_dc_list
    IS_OBJ_TYPE rax, list_type
    jne .bad_dc_list
    mov r8, [rbp - EDC_NEW]
    mov [r8 + PyElementObject.el_children], rax
    mov r9, [rax + PyListObject.ob_size]
    xor r10d, r10d
.dc_chk_loop:
    cmp r10, r9
    jge .done
    mov r11, [rax + PyListObject.ob_item]
    mov rdi, [r11 + r10*8]
    push rax
    push r9
    push r10
    sub rsp, 8
    call et_is_element
    add rsp, 8
    pop r10
    pop r9
    mov edx, eax
    pop rax
    test edx, edx
    jz .bad_dc_elem
    inc r10
    jmp .dc_chk_loop
.bad_dc_list:
    DECREF_V rax, rcx
.bad_dc_elem:
    FAIL exc_TypeError_type, "expected an Element", .fail_new

.done:
    mov rax, [rbp - EDC_DCFN]
    DECREF_V rax, rcx
    mov rax, [rbp - EDC_NEW]
    leave
    ret
.fail_new:
    mov rdi, [rbp - EDC_NEW]
    call obj_decref
.fail_fn:
    mov rax, [rbp - EDC_DCFN]
    DECREF_V rax, rcx
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_deepcopy

;; ============================================================================
;; et_method_getstate(rdi = args, rsi = nargs) -> dict state or 0
;; Returns {'tag': tag, 'attrib': attrib, '_children': children, 'text': text, 'tail': tail}
;; ============================================================================
EGS_SELF  equ 8
EGS_DICT  equ 16
EGS_KEY   equ 24
EGS_VAL   equ 32
EGS_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL et_method_getstate, EGS_FRAME
    NO_KEYWORDS_RET "__getstate__() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - EGS_SELF], rax

    call dict_new
    mov [rbp - EGS_DICT], rax

    ; 'tag'
    lea rdi, [rel et_k_tag]
    call str_from_cstr_heap
    mov [rbp - EGS_KEY], rax
    mov r8, [rbp - EGS_SELF]
    mov rdx, [r8 + PyElementObject.el_tag]
    mov rdi, [rbp - EGS_DICT]
    mov rsi, rax
    call dict_set_str
    mov rdi, [rbp - EGS_KEY]
    call obj_decref

    ; 'attrib'
    lea rdi, [rel et_k_attrib]
    call str_from_cstr_heap
    mov [rbp - EGS_KEY], rax
    mov r8, [rbp - EGS_SELF]
    mov rdx, [r8 + PyElementObject.el_attrib]
    test rdx, rdx
    jnz .have_attr
    call dict_new
    mov [rbp - EGS_VAL], rax
    mov rdi, [rbp - EGS_DICT]
    mov rsi, [rbp - EGS_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - EGS_VAL]
    call obj_decref
    jmp .done_attr
.have_attr:
    mov rdi, [rbp - EGS_DICT]
    mov rsi, [rbp - EGS_KEY]
    call dict_set_str
.done_attr:
    mov rdi, [rbp - EGS_KEY]
    call obj_decref

    ; '_children'
    lea rdi, [rel et_k_children]
    call str_from_cstr_heap
    mov [rbp - EGS_KEY], rax
    mov r8, [rbp - EGS_SELF]
    mov rdx, [r8 + PyElementObject.el_children]
    test rdx, rdx
    jnz .have_ch
    xor edi, edi
    call list_new
    mov [rbp - EGS_VAL], rax
    mov rdi, [rbp - EGS_DICT]
    mov rsi, [rbp - EGS_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - EGS_VAL]
    call obj_decref
    jmp .done_ch
.have_ch:
    mov rdi, [rbp - EGS_DICT]
    mov rsi, [rbp - EGS_KEY]
    call dict_set_str
.done_ch:
    mov rdi, [rbp - EGS_KEY]
    call obj_decref

    ; 'text'
    lea rdi, [rel et_k_text]
    call str_from_cstr_heap
    mov [rbp - EGS_KEY], rax
    mov r8, [rbp - EGS_SELF]
    mov rdx, [r8 + PyElementObject.el_text]
    mov rdi, [rbp - EGS_DICT]
    mov rsi, rax
    call dict_set_str
    mov rdi, [rbp - EGS_KEY]
    call obj_decref

    ; 'tail'
    lea rdi, [rel et_k_tail]
    call str_from_cstr_heap
    mov [rbp - EGS_KEY], rax
    mov r8, [rbp - EGS_SELF]
    mov rdx, [r8 + PyElementObject.el_tail]
    mov rdi, [rbp - EGS_DICT]
    mov rsi, rax
    call dict_set_str
    mov rdi, [rbp - EGS_KEY]
    call obj_decref

    mov rax, [rbp - EGS_DICT]
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_getstate

;; ============================================================================
;; et_method_setstate(rdi = args, rsi = nargs) -> None or 0
;; Element.__setstate__(self, state) — swaps all fields before decrefing old
;; values (safe against test_bpo_31728 and test_setstate_leaks).
;; ============================================================================
ESS_SELF  equ 8
ESS_STATE equ 16
ESS_STR   equ 24
ESS_TAG   equ 32
ESS_TEXT  equ 40
ESS_TAIL  equ 48
ESS_ATTR  equ 56
ESS_CH    equ 64
ESS_ITER  equ 72
ESS_ITEM  equ 80
ESS_FRAME equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL et_method_setstate, ESS_FRAME
    NO_KEYWORDS_RET "__setstate__() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - ESS_SELF], rax
    mov rsi, [rdi + ARG1]
    mov [rbp - ESS_STATE], rsi

    V_TEST_PTR rsi, rax
    ja .bad_state
    IS_OBJ_TYPE rsi, dict_type
    jne .bad_state

    ; Defaults: tag=None, text=None, tail=None, attrib=0, children=0
    LOAD_NONE rcx
    INCREF rcx
    mov [rbp - ESS_TAG], rcx
    INCREF rcx
    mov [rbp - ESS_TEXT], rcx
    INCREF rcx
    mov [rbp - ESS_TAIL], rcx
    mov qword [rbp - ESS_ATTR], 0
    mov qword [rbp - ESS_CH], 0

    ; Read 'tag'
    lea rdi, [rel et_k_tag]
    call str_from_cstr_heap
    mov [rbp - ESS_STR], rax
    mov rdi, [rbp - ESS_STATE]
    mov rsi, rax
    call dict_get                       ; err: checked via current_exception after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - ESS_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .chk_text
    mov rdx, [rbp - ESS_TAG]
    mov [rbp - ESS_TAG], rax
    DECREF_V rdx, rcx

.chk_text:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_fields
    lea rdi, [rel et_k_text]
    call str_from_cstr_heap
    mov [rbp - ESS_STR], rax
    mov rdi, [rbp - ESS_STATE]
    mov rsi, rax
    call dict_get                       ; err: checked via current_exception after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - ESS_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .chk_tail
    mov rdx, [rbp - ESS_TEXT]
    mov [rbp - ESS_TEXT], rax
    DECREF_V rdx, rcx

.chk_tail:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_fields
    lea rdi, [rel et_k_tail]
    call str_from_cstr_heap
    mov [rbp - ESS_STR], rax
    mov rdi, [rbp - ESS_STATE]
    mov rsi, rax
    call dict_get                       ; err: checked via current_exception after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - ESS_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .chk_attr
    mov rdx, [rbp - ESS_TAIL]
    mov [rbp - ESS_TAIL], rax
    DECREF_V rdx, rcx

.chk_attr:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_fields
    lea rdi, [rel et_k_attrib]
    call str_from_cstr_heap
    mov [rbp - ESS_STR], rax
    mov rdi, [rbp - ESS_STATE]
    mov rsi, rax
    call dict_get                       ; err: checked via current_exception after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - ESS_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .chk_ch
    LOAD_NONE rcx
    cmp rax, rcx
    je .drop_none_attr
    V_TEST_PTR rax, rcx
    ja .bad_attr_val
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .bad_attr_val
    mov [rbp - ESS_ATTR], rax
    jmp .chk_ch
.drop_none_attr:
    DECREF_V rax, rcx

.chk_ch:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_fields
    lea rdi, [rel et_k_children]
    call str_from_cstr_heap
    mov [rbp - ESS_STR], rax
    mov rdi, [rbp - ESS_STATE]
    mov rsi, rax
    call dict_get                       ; err: checked via current_exception after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - ESS_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .commit
    LOAD_NONE rcx
    cmp rax, rcx
    je .drop_none_ch
    mov [rbp - ESS_ITEM], rax           ; iterable of children
    xor edi, edi
    call list_new
    mov [rbp - ESS_CH], rax
    mov rdi, [rbp - ESS_ITEM]
    call get_iterator                   ; err: checked via test rax, rax after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - ESS_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail_fields
    mov [rbp - ESS_ITER], rax
.ch_loop:
    mov rdi, [rbp - ESS_ITER]
    call call_iternext
    ERR_PENDING .fail_iter
    test rax, rax
    jz .ch_done
    mov [rbp - ESS_ITEM], rax
    mov rdi, rax
    call et_is_element
    test eax, eax
    jz .bad_ch_elem
    mov rdi, [rbp - ESS_CH]
    mov rsi, [rbp - ESS_ITEM]
    call list_append                    ; err: checked via ERR_M1 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - ESS_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail_iter
    jmp .ch_loop
.ch_done:
    mov rax, [rbp - ESS_ITER]
    DECREF_V rax, rcx
    jmp .commit
.drop_none_ch:
    DECREF_V rax, rcx

.commit:
    ; Atomically swap all 5 fields BEFORE decrefing old values (bpo-31728!)
    mov r8, [rbp - ESS_SELF]
    mov rax, [r8 + PyElementObject.el_tag]
    mov rcx, [rbp - ESS_TAG]
    mov [r8 + PyElementObject.el_tag], rcx
    mov [rbp - ESS_TAG], rax

    mov rax, [r8 + PyElementObject.el_text]
    mov rcx, [rbp - ESS_TEXT]
    mov [r8 + PyElementObject.el_text], rcx
    mov [rbp - ESS_TEXT], rax

    mov rax, [r8 + PyElementObject.el_tail]
    mov rcx, [rbp - ESS_TAIL]
    mov [r8 + PyElementObject.el_tail], rcx
    mov [rbp - ESS_TAIL], rax

    mov rax, [r8 + PyElementObject.el_attrib]
    mov rcx, [rbp - ESS_ATTR]
    mov [r8 + PyElementObject.el_attrib], rcx
    mov [rbp - ESS_ATTR], rax

    mov rax, [r8 + PyElementObject.el_children]
    mov rcx, [rbp - ESS_CH]
    mov [r8 + PyElementObject.el_children], rcx
    mov [rbp - ESS_CH], rax

    ; Now release all old values outside the swap
    mov rax, [rbp - ESS_TAG]
    XDECREF_V rax, rcx
    mov rax, [rbp - ESS_TEXT]
    XDECREF_V rax, rcx
    mov rax, [rbp - ESS_TAIL]
    XDECREF_V rax, rcx
    mov rax, [rbp - ESS_ATTR]
    XDECREF_V rax, rcx
    mov rax, [rbp - ESS_CH]
    XDECREF_V rax, rcx

    LOAD_NONE rax
    INCREF rax
    leave
    ret

.bad_ch_elem:
    mov rax, [rbp - ESS_ITEM]
    DECREF_V rax, rcx
    SET_EXC exc_TypeError_type, "expected an Element"
.fail_iter:
    mov rax, [rbp - ESS_ITER]
    DECREF_V rax, rcx
    jmp .fail_fields
.bad_attr_val:
    DECREF_V rax, rcx
    SET_EXC exc_TypeError_type, "attrib must be a dict"
.fail_fields:
    mov rax, [rbp - ESS_TAG]
    XDECREF_V rax, rcx
    mov rax, [rbp - ESS_TEXT]
    XDECREF_V rax, rcx
    mov rax, [rbp - ESS_TAIL]
    XDECREF_V rax, rcx
    mov rax, [rbp - ESS_ATTR]
    XDECREF_V rax, rcx
    mov rax, [rbp - ESS_CH]
    XDECREF_V rax, rcx
    jmp .fail
.bad_state:
    FAIL exc_TypeError_type, "Don't know how to unpickle state as an Element", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_setstate

;; ============================================================================
;; et_method_sizeof(rdi = args, rsi = nargs) -> int
;; ============================================================================
DEF_FUNC_LOCAL et_method_sizeof
    NO_KEYWORDS_RET "__sizeof__() takes no keyword arguments", .fail
    mov rcx, [rdi]
    mov edi, PyElementObject_size
    mov rax, [rcx + PyElementObject.el_children]
    test rax, rax
    jz .ret
    mov rdx, [rax + PyListObject.allocated]
    lea rdi, [rdi + rdx*8 + PyListObject_size]
.ret:
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC et_method_sizeof

;; ============================================================================
;; et_init_element_methods(rdi = tp_dict) -> void
;; Registers all Element methods from elementtree_ops.asm.
;; ============================================================================
global et_init_element_methods
DEF_FUNC et_init_element_methods, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, rbx
    lea rsi, [rel et_n_clear]
    lea rdx, [rel et_method_clear]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_get]
    lea rdx, [rel et_method_get]
    mov ecx, 1
    mov r8, -5                  ; max_args=3, accepts keywords (-(3+2))
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_set]
    lea rdx, [rel et_method_set]
    mov ecx, 3
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_keys]
    lea rdx, [rel et_method_keys]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_items]
    lea rdx, [rel et_method_items]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_append]
    lea rdx, [rel et_method_append]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_extend]
    lea rdx, [rel et_method_extend]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_insert]
    lea rdx, [rel et_method_insert]
    mov ecx, 3
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_remove]
    lea rdx, [rel et_method_remove]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_makeelement]
    lea rdx, [rel et_method_makeelement]
    mov ecx, 3
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_iter]
    lea rdx, [rel et_method_iter]
    mov ecx, 1
    mov r8, -4                  ; max_args=2, accepts keywords (-(2+2))
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_itertext]
    lea rdx, [rel et_method_itertext]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    extern add_method_to_dict_checked_kw
    mov rdi, rbx
    lea rsi, [rel et_n_find]
    lea rdx, [rel et_method_find]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel et_n_findtext]
    lea rdx, [rel et_method_findtext]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel et_n_findall]
    lea rdx, [rel et_method_findall]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel et_n_iterfind]
    lea rdx, [rel et_method_iterfind]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel et_n_copy]
    lea rdx, [rel et_method_copy]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_deepcopy]
    lea rdx, [rel et_method_deepcopy]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_getstate]
    lea rdx, [rel et_method_getstate]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_setstate]
    lea rdx, [rel et_method_setstate]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel et_n_sizeof]
    lea rdx, [rel et_method_sizeof]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    pop rbx
    leave
    ret
END_FUNC et_init_element_methods

section .rodata
et_n_clear:       db "clear", 0
et_n_get:         db "get", 0
et_n_set:         db "set", 0
et_n_keys:        db "keys", 0
et_n_items:       db "items", 0
et_n_append:      db "append", 0
et_n_extend:      db "extend", 0
et_n_insert:      db "insert", 0
et_n_remove:      db "remove", 0
et_n_makeelement: db "makeelement", 0
et_n_iter:        db "iter", 0
et_n_itertext:    db "itertext", 0
et_n_find:        db "find", 0
et_n_findtext:    db "findtext", 0
et_n_findall:     db "findall", 0
et_n_iterfind:    db "iterfind", 0
et_n_copy:        db "__copy__", 0
et_n_deepcopy:    db "__deepcopy__", 0
et_n_getstate:    db "__getstate__", 0
et_n_setstate:    db "__setstate__", 0
et_n_sizeof:      db "__sizeof__", 0

et_s_ep_mod:      db "xml.etree.ElementPath", 0
et_s_copy_mod:    db "copy", 0
et_s_deepcopy:    db "deepcopy", 0

et_k_tag:         db "tag", 0
et_k_attrib:      db "attrib", 0
et_k_children:    db "_children", 0
et_k_text:        db "text", 0
et_k_tail:        db "tail", 0
et_kw_key:        db "key", 0
et_kw_default:    db "default", 0

align 8
et_get_kwnames:
    dq et_kw_key, et_kw_default, 0

et_iter_kwnames:
    dq et_k_tag, 0
