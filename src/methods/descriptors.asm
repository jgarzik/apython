; methods/descriptors.asm - the methods in staticmethod's, classmethod's and
;                           property's tp_dicts
;
; The same split as everywhere else in the tree: src/pyo/descriptors.asm is
; the three types, this is what they answer to by NAME.  It exists because
; each of them needs an `__init__`, and until it did a SUBCLASS could not have
; one of its own:
;
;     class Named(property):
;         def __init__(self, fget, label):
;             super().__init__(fget)      ; reached object.__init__, which
;             self.label = label          ; refuses arguments
;
; CPython puts the argument parsing in tp_init and leaves tp_new to allocate.
; Here it is in tp_new, because that is what the interpreter's own call path
; reaches for the exact type -- type_call's builtin shortcut runs tp_new and
; nothing else.  A heaptype subclass takes the other road and runs both, so
; these re-run the parse over whatever the subclass passed up, and the last
; write wins.  For a subclass that defines no __init__ of its own they are
; simply handed the same arguments twice and settle on the same answer.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern obj_decref
extern obj_dealloc
extern obj_incref
extern none_singleton
extern exc_TypeError_type
extern set_exception
extern property_type
extern property_construct

section .text

;; ============================================================================
;; prop_new_of(rdi = the class to build, rsi = a [fget, fset, fdel] array,
;;             rdx = how many of them are meaningful) -> rax = a new property
;;
;; What property.getter, property.setter and property.deleter each hand back:
;; a copy of the original with one accessor replaced, and of the ORIGINAL'S
;; class, so a decorator chain on a subclass still yields the subclass.
;;
;; It goes through __init__ rather than through the constructor's own parse,
;; because a subclass's tp_new deliberately leaves the accessors alone -- they
;; are its __init__'s business, which is the only way `class Named(property)`
;; taking (fget, label) can work at all.  Building one here therefore has to
;; run the same fill type_call would, and running it for the exact type too
;; keeps one path instead of two.
;; ============================================================================
PNO_SELF  equ 8
PNO_ARGS  equ 48                ; [self, fget, fset, fdel], contiguous
PNO_N     equ 56
PNO_FRAME equ 56                ; 56 + 1 push keeps rsp 16-aligned

DEF_FUNC prop_new_of, PNO_FRAME
    push rbx
    mov [rbp - PNO_N], rdx

    ; Copy the accessors into the tail of the argument array, leaving room for
    ; self in front of them.
    xor ecx, ecx
.pno_copy:
    cmp rcx, rdx
    jge .pno_copied
    mov rax, [rsi + rcx*8]
    mov [rbp - PNO_ARGS + 8 + rcx*8], rax
    inc rcx
    jmp .pno_copy
.pno_copied:

    ; An EMPTY property of the right class.  Nought arguments, so the exact
    ; type does not parse either -- one fill, below.
    xor esi, esi
    xor edx, edx
    call property_construct
    ERR_NULL .pno_out
    mov rbx, rax
    mov [rbp - PNO_ARGS], rax               ; args[0] = self

    lea rdi, [rbp - PNO_ARGS]
    mov rsi, [rbp - PNO_N]
    inc rsi                                 ; self as well
    call property_method_init
    ERR_NULL .pno_failed
    mov rax, rbx
.pno_out:
    pop rbx
    leave
    ret
.pno_failed:
    mov rdi, rbx
    call obj_decref
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC prop_new_of

;; ============================================================================
;; staticmethod_method_init(rdi = args, rsi = nargs) -> a Value, always None
;; Fails: 0
;;
;; staticmethod.__init__(self, callable).  The wrapped callable is a VALUE,
;; not a pointer: `staticmethod(0)` is an ordinary call.
;; ============================================================================
DEF_FUNC staticmethod_method_init
    push rbx
    push r12
    cmp rsi, 2
    jne .smi_bad
    mov rbx, [rdi]                          ; self
    mov r12, [rdi + 8]                      ; the new callable
    mov rdi, [rbx + PyStaticMethodObject.sm_callable]
    mov [rbx + PyStaticMethodObject.sm_callable], r12
    INCREF_V r12, rax
    XDECREF_V rdi, rax
    mov rdi, rbx
    mov rsi, r12
    extern descr_wraps_copy
    call descr_wraps_copy
    ERR_M1 .smi_fail
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.smi_bad:
    SET_EXC exc_TypeError_type, "staticmethod expected 1 argument"
.smi_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC staticmethod_method_init

;; ============================================================================
;; classmethod_method_init(rdi = args, rsi = nargs) -> a Value, always None
;; Fails: 0
;;
;; classmethod.__init__(self, callable), and the same VALUE caveat.
;; ============================================================================
DEF_FUNC classmethod_method_init
    push rbx
    push r12
    cmp rsi, 2
    jne .cmi_bad
    mov rbx, [rdi]                          ; self
    mov r12, [rdi + 8]                      ; the new callable
    mov rdi, [rbx + PyClassMethodObject.cm_callable]
    mov [rbx + PyClassMethodObject.cm_callable], r12
    INCREF_V r12, rax
    XDECREF_V rdi, rax
    mov rdi, rbx
    mov rsi, r12
    call descr_wraps_copy
    ERR_M1 .cmi_fail
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.cmi_bad:
    SET_EXC exc_TypeError_type, "classmethod expected 1 argument"
.cmi_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC classmethod_method_init

;; Move one field out of the freshly parsed property and into self, releasing
;; what self was holding.  The temporary's slot is zeroed first so that
;; releasing IT afterwards does not take the value with it.
%macro PMI_MOVE 1               ; %1 = the PyPropertyObject field
    mov rax, [r12 + PyPropertyObject.%1]
    mov rdi, [rbx + PyPropertyObject.%1]
    mov [rbx + PyPropertyObject.%1], rax
    mov qword [r12 + PyPropertyObject.%1], 0
    XDECREF_V rdi, rcx          ; may dealloc, so nothing lives in rax here
%endmacro

;; ============================================================================
;; property_method_init(rdi = args, rsi = nargs) -> a Value, always None
;; Fails: 0
;;
;; property.__init__(self, fget, fset, fdel, doc), with all four
;; positional-or-keyword, which is a hundred lines of parsing in
;; property_construct.  Rather than keep a second copy of it, this builds a
;; throwaway property from the same arguments and moves its four fields over.
;; The allocation is one gc_alloc on the coldest path there is -- constructing
;; a property subclass -- and the alternative is two spellings of the argument
;; rules that can drift apart.
;;
;; prop_name is deliberately not moved: __set_name__ records where the
;; property was assigned, and re-running __init__ does not move it.
;; ============================================================================
PMI_FRAME equ 8                 ; 8 + 3 pushes keeps rsp 16-aligned

DEF_FUNC property_method_init, PMI_FRAME
    push rbx
    push r12
    push r13
    test rsi, rsi
    jz .pmi_bad
    mov rbx, [rdi]                          ; self

    mov rdx, rsi
    dec rdx                                 ; the arguments after self
    lea rsi, [rdi + 8]
    lea rdi, [rel property_type]
    call property_construct                 ; -> rax = a parsed property
    ERR_NULL .pmi_fail                      ; refused the arguments
    mov r12, rax

    PMI_MOVE prop_get
    PMI_MOVE prop_set
    PMI_MOVE prop_del
    PMI_MOVE prop_doc
    mov rax, [r12 + PyPropertyObject.prop_getter_doc]
    mov [rbx + PyPropertyObject.prop_getter_doc], rax

    ; A SUBCLASS keeps __doc__ in its own instance dict or slot.
    ; Match CPython's property_init_impl: always call setattr(self, "__doc__",
    ; doc or None); if that raises AttributeError and the doc did NOT come
    ; from fget.__doc__ (getter_doc == 0), clear the error and drop prop_doc.
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel property_type]
    cmp rax, rcx
    je .pmi_done
    mov r13, [rbx + PyPropertyObject.prop_doc]
    test r13, r13
    jnz .pmi_have_doc
    lea r13, [rel none_singleton]
.pmi_have_doc:
    lea rdi, [rel pmi_doc_name]
    extern dunder_name_obj
    call dunder_name_obj                    ; an interned "__doc__"
    mov rsi, rax
    mov rax, [rbx + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_setattr]
    test rax, rax
    jz .pmi_done
    mov rdi, rbx
    mov rdx, r13                            ; the doc, a Value
    call rax
    movsxd rax, eax
    test rax, rax
    jns .pmi_done
    ; setattr failed: silently drop AttributeError when getter_doc == 0.
    cmp qword [rbx + PyPropertyObject.prop_getter_doc], 0
    jne .pmi_store_failed
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .pmi_store_failed
    mov rdi, [rax + PyObject.ob_type]
    extern exc_AttributeError_type
    lea rsi, [rel exc_AttributeError_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .pmi_store_failed
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    mov rdi, [rbx + PyPropertyObject.prop_doc]
    mov qword [rbx + PyPropertyObject.prop_doc], 0
    XDECREF_V rdi, rcx
.pmi_done:

    mov rdi, r12                            ; the throwaway, now emptied
    call obj_decref
    RET_NONE
    pop r13
    pop r12
    pop rbx
    leave
    ret
.pmi_store_failed:                          ; a subclass's __setattr__ raised
    mov rdi, r12                            ; the throwaway goes all the same
    call obj_decref
    jmp .pmi_fail
.pmi_bad:
    SET_EXC exc_TypeError_type, "property.__init__() needs an instance"
.pmi_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret

section .rodata
pmi_doc_name: db "__doc__", 0
section .text
END_FUNC property_method_init

;; ============================================================================
;; mappingproxy generic protocol helpers and Python methods
;; ============================================================================
extern mappingproxy_type
extern mappingproxy_subscript
extern mappingproxy_len
extern mappingproxy_iter
extern mappingproxy_nb_or
extern mappingproxy_nb_ior
extern dict_type
extern dict_nb_or
extern dunder_contains
extern dunder_ror
extern dunder_call_2
extern obj_is_true
extern obj_richcompare
extern obj_getattr_opt
extern obj_call_n
extern get_iterator
extern call_iternext
extern set_attribute_error
extern set_binop_type_error
extern str_from_cstr_heap
extern val_from_i64
extern bool_true
extern notimpl_singleton

;; ============================================================================
;; mappingproxy_contains_generic(rdi = mapping, rsi = key Value) -> 1, 0, or -1
;; Generic membership check for non-exact-dict mappings wrapped by mappingproxy.
;; Fails: -1
;; ============================================================================
MPCG_MAP   equ 8
MPCG_KEY   equ 16
MPCG_ITER  equ 24
MPCG_FRAME equ 32               ; + 2 pushes = 48, 16-aligned
global mappingproxy_contains_generic
DEF_FUNC mappingproxy_contains_generic, MPCG_FRAME
    push rbx
    push r12
    mov [rbp - MPCG_MAP], rdi
    mov [rbp - MPCG_KEY], rsi
    mov rcx, [rdi + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_as_sequence]
    test rdx, rdx
    jz .mpcg_dunder
    mov rax, [rdx + PySequenceMethods.sq_contains]
    test rax, rax
    jz .mpcg_dunder
    call rax
    jmp .mpcg_ret
.mpcg_dunder:
    mov rdi, [rbp - MPCG_MAP]
    mov rsi, [rbp - MPCG_KEY]
    lea rdx, [rel dunder_contains]
    call dunder_call_2          ; err: 0 checked below (.mpcg_no_dunder)
    test rax, rax
    jz .mpcg_no_dunder
    mov rbx, rax
    mov rdi, rax
    call obj_is_true            ; err: -1/0/1 returned directly after decref
    mov r12, rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, r12
    jmp .mpcg_ret
.mpcg_no_dunder:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mpcg_err
    mov rdi, [rbp - MPCG_MAP]
    call get_iterator           ; err: 0 branches to .mpcg_err
    test rax, rax
    jz .mpcg_err
    mov [rbp - MPCG_ITER], rax
.mpcg_iter_loop:
    mov rdi, [rbp - MPCG_ITER]
    call call_iternext          ; err: 0 checked at .mpcg_iter_end
    test rax, rax
    jz .mpcg_iter_end
    mov rbx, rax                ; owned item
    mov rdi, rbx
    mov rsi, [rbp - MPCG_KEY]
    mov edx, PY_EQ
    call obj_richcompare        ; err: 0 checked after decref below
    mov r12, rax                ; comparison result (or 0 on error)
    mov rdi, rbx
    DECREF_V rdi, rcx
    test r12, r12
    jz .mpcg_iter_err
    mov rdi, r12
    call obj_is_true            ; err: -1 checked below after decref
    mov rbx, rax
    mov rdi, r12
    DECREF_V rdi, rcx
    test rbx, rbx
    jl .mpcg_iter_err
    jg .mpcg_iter_found
    jmp .mpcg_iter_loop
.mpcg_iter_found:
    mov rdi, [rbp - MPCG_ITER]
    call obj_decref
    mov eax, 1
    jmp .mpcg_ret
.mpcg_iter_end:
    mov rdi, [rbp - MPCG_ITER]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mpcg_err
    xor eax, eax
    jmp .mpcg_ret
.mpcg_iter_err:
    mov rdi, [rbp - MPCG_ITER]
    call obj_decref
.mpcg_err:
    mov rax, -1
.mpcg_ret:
    pop r12
    pop rbx
    leave
    ret
END_FUNC mappingproxy_contains_generic

;; ============================================================================
;; mappingproxy_nb_or_generic(rdi = left, rsi = right) -> rax = Value or 0
;; Dispatches `|` on unwrapped mappingproxy operands.
;; Fails: 0?
;; ============================================================================
MPOR_L     equ 8
MPOR_R     equ 16
MPOR_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
global mappingproxy_nb_or_generic
DEF_FUNC mappingproxy_nb_or_generic, MPOR_FRAME
    mov [rbp - MPOR_L], rdi
    mov [rbp - MPOR_R], rsi
    ; Try left's nb_or first
    V_TEST_PTR rdi, rax
    ja .mpor_try_r
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_as_number]
    test rcx, rcx
    jz .mpor_try_r
    mov rcx, [rcx + PyNumberMethods.nb_or]
    test rcx, rcx
    jz .mpor_try_r
    call rcx
    test rax, rax
    jz .mpor_chk_l_exc
    lea rcx, [rel notimpl_singleton]
    cmp rax, rcx
    jne .mpor_done
    mov rdi, rax
    call obj_decref
    jmp .mpor_try_r
.mpor_chk_l_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mpor_done
.mpor_try_r:
    mov rsi, [rbp - MPOR_R]
    V_TEST_PTR rsi, rax
    ja .mpor_notimpl
    mov rax, [rsi + PyObject.ob_type]
    ; If right is a dict subclass, dict_nb_or handles (left, right) directly.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .mpor_r_dunder
    mov rdi, [rbp - MPOR_L]
    call dict_nb_or             ; err: 0 returned directly to caller
    jmp .mpor_done
.mpor_r_dunder:
    mov rdi, rsi
    mov rsi, [rbp - MPOR_L]
    lea rdx, [rel dunder_ror]
    call dunder_call_2          ; err: 0 returned directly to caller
    test rax, rax
    jz .mpor_done
    lea rcx, [rel notimpl_singleton]
    cmp rax, rcx
    jne .mpor_done
    mov rdi, rax
    call obj_decref
.mpor_notimpl:
    xor eax, eax
.mpor_done:
    leave
    ret
END_FUNC mappingproxy_nb_or_generic

;; ============================================================================
;; mp_call_method_0(rdi = args, rsi = nargs, rdx = method name cstr) -> Value
;; Shared body for mappingproxy.keys/values/items/copy/__reversed__.
;; Fails: 0
;; ============================================================================
MPC0_MAP   equ 8
MPC0_NAME  equ 16
MPC0_METH  equ 24
MPC0_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL mp_call_method_0, MPC0_FRAME
    mov [rbp - MPC0_NAME], rdx
    cmp rsi, 1
    jne .mpc0_arity
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .mpc0_bad_self
    lea rcx, [rel mappingproxy_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .mpc0_bad_self
    mov rax, [rax + PyMappingProxyObject.mp_mapping]
    mov [rbp - MPC0_MAP], rax
    mov rdi, [rbp - MPC0_NAME]
    call str_from_cstr_heap
    mov [rbp - MPC0_NAME], rax
    mov rdi, [rbp - MPC0_MAP]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 handled at .mpc0_no_attr
    test rax, rax
    jz .mpc0_no_attr
    mov [rbp - MPC0_METH], rax
    mov rdi, [rbp - MPC0_NAME]
    call obj_decref
    mov rdi, [rbp - MPC0_METH]
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: 0 returned directly after decref
    mov rdx, rax
    mov rdi, [rbp - MPC0_METH]
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret
.mpc0_no_attr:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mpc0_drop_name
    mov rdi, [rbp - MPC0_MAP]
    mov rsi, [rbp - MPC0_NAME]
    xor edx, edx
    call set_attribute_error
.mpc0_drop_name:
    mov rdi, [rbp - MPC0_NAME]
    call obj_decref
    xor eax, eax
    leave
    ret
.mpc0_bad_self:
    SET_EXC exc_TypeError_type, "descriptor requires a 'mappingproxy' object"
    xor eax, eax
    leave
    ret
.mpc0_arity:
    SET_EXC exc_TypeError_type, "mappingproxy method takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC mp_call_method_0

;; mappingproxy.keys() -> mapping.keys()
;; Fails: 0
global mappingproxy_method_keys
DEF_FUNC_BARE mappingproxy_method_keys
    CSTRING rdx, "keys"
    jmp mp_call_method_0
END_FUNC mappingproxy_method_keys

;; mappingproxy.values() -> mapping.values()
;; Fails: 0
global mappingproxy_method_values
DEF_FUNC_BARE mappingproxy_method_values
    CSTRING rdx, "values"
    jmp mp_call_method_0
END_FUNC mappingproxy_method_values

;; mappingproxy.items() -> mapping.items()
;; Fails: 0
global mappingproxy_method_items
DEF_FUNC_BARE mappingproxy_method_items
    CSTRING rdx, "items"
    jmp mp_call_method_0
END_FUNC mappingproxy_method_items

;; mappingproxy.copy() -> mapping.copy()
;; Fails: 0
global mappingproxy_method_copy
DEF_FUNC_BARE mappingproxy_method_copy
    CSTRING rdx, "copy"
    jmp mp_call_method_0
END_FUNC mappingproxy_method_copy

;; mappingproxy.__reversed__() -> mapping.__reversed__()
;; Fails: 0
global mappingproxy_method_reversed
DEF_FUNC_BARE mappingproxy_method_reversed
    CSTRING rdx, "__reversed__"
    jmp mp_call_method_0
END_FUNC mappingproxy_method_reversed

;; ============================================================================
;; mappingproxy_method_get(rdi = args, rsi = nargs) -> Value
;; mappingproxy.get(key[, default=None]) -> mapping.get(key, default)
;; Fails: 0
;; ============================================================================
MPGT_MAP   equ 8
MPGT_NAME  equ 16
MPGT_METH  equ 24
MPGT_ARGS  equ 40               ; [key, default] (16 bytes: -40 and -32)
MPGT_FRAME equ 48               ; + 0 pushes = 48, 16-aligned
global mappingproxy_method_get
DEF_FUNC mappingproxy_method_get, MPGT_FRAME
    cmp rsi, 2
    jl .mpgt_arity
    cmp rsi, 3
    jg .mpgt_arity
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .mpgt_bad_self
    lea rcx, [rel mappingproxy_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .mpgt_bad_self
    mov rcx, [rax + PyMappingProxyObject.mp_mapping]
    mov [rbp - MPGT_MAP], rcx
    mov rcx, [rdi + 8]
    mov [rbp - MPGT_ARGS], rcx          ; key
    lea rcx, [rel none_singleton]
    cmp rsi, 3
    jne .mpgt_def_set
    mov rcx, [rdi + 16]
.mpgt_def_set:
    mov [rbp - MPGT_ARGS + 8], rcx      ; default
    CSTRING rdi, "get"
    call str_from_cstr_heap
    mov [rbp - MPGT_NAME], rax
    mov rdi, [rbp - MPGT_MAP]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 handled at .mpgt_no_attr
    test rax, rax
    jz .mpgt_no_attr
    mov [rbp - MPGT_METH], rax
    mov rdi, [rbp - MPGT_NAME]
    call obj_decref
    mov rdi, [rbp - MPGT_METH]
    lea rsi, [rbp - MPGT_ARGS]
    mov edx, 2
    call obj_call_n             ; err: 0 returned directly after decref
    mov rdx, rax
    mov rdi, [rbp - MPGT_METH]
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret
.mpgt_no_attr:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mpgt_drop_name
    mov rdi, [rbp - MPGT_MAP]
    mov rsi, [rbp - MPGT_NAME]
    xor edx, edx
    call set_attribute_error
.mpgt_drop_name:
    mov rdi, [rbp - MPGT_NAME]
    call obj_decref
    xor eax, eax
    leave
    ret
.mpgt_bad_self:
    SET_EXC exc_TypeError_type, "descriptor 'get' requires a 'mappingproxy' object"
    xor eax, eax
    leave
    ret
.mpgt_arity:
    SET_EXC exc_TypeError_type, "get expected at least 1 argument"
    xor eax, eax
    leave
    ret
END_FUNC mappingproxy_method_get

;; ============================================================================
;; mappingproxy slot wrappers (__getitem__, __len__, __iter__, __or__, __ror__, __ior__)
;; ============================================================================
;; mappingproxy.__getitem__(self, key) -> value
;; Fails: 0
global mappingproxy_dunder_getitem
DEF_FUNC_BARE mappingproxy_dunder_getitem
    REQUIRE_SELF_BARE mappingproxy_type, "__getitem__"
    cmp rsi, 2
    jne .mpdg_err
    mov rax, [rdi]
    mov rsi, [rdi + 8]
    mov rdi, rax
    jmp mappingproxy_subscript
.mpdg_err:
    sub rsp, 8
    SET_EXC exc_TypeError_type, "expected 1 argument"
    add rsp, 8
    xor eax, eax
    ret
END_FUNC mappingproxy_dunder_getitem

;; mappingproxy.__len__(self) -> int
;; Fails: 0
global mappingproxy_dunder_len
DEF_FUNC mappingproxy_dunder_len
    REQUIRE_SELF mappingproxy_type, "__len__"
    cmp rsi, 1
    jne .mpdl_err
    mov rdi, [rdi]
    call mappingproxy_len       ; err: <0 checked below (.mpdl_fail)
    test rax, rax
    js .mpdl_fail
    mov rdi, rax
    call val_from_i64
    leave
    ret
.mpdl_err:
    SET_EXC exc_TypeError_type, "expected 0 arguments"
.mpdl_fail:
    xor eax, eax
    leave
    ret
END_FUNC mappingproxy_dunder_len

;; mappingproxy.__iter__(self) -> iterator
;; Fails: 0
global mappingproxy_dunder_iter
DEF_FUNC_BARE mappingproxy_dunder_iter
    REQUIRE_SELF_BARE mappingproxy_type, "__iter__"
    cmp rsi, 1
    jne .mpdi_err
    mov rdi, [rdi]
    jmp mappingproxy_iter
.mpdi_err:
    sub rsp, 8
    SET_EXC exc_TypeError_type, "expected 0 arguments"
    add rsp, 8
    xor eax, eax
    ret
END_FUNC mappingproxy_dunder_iter

;; mappingproxy.__or__(self, other) -> merged mapping
;; Fails: 0
MPDO_L     equ 8
MPDO_R     equ 16
MPDO_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
global mappingproxy_dunder_or
DEF_FUNC mappingproxy_dunder_or, MPDO_FRAME
    REQUIRE_SELF mappingproxy_type, "__or__"
    cmp rsi, 2
    jne .mpdo_err
    mov rax, [rdi]
    mov rcx, [rdi + 8]
    mov [rbp - MPDO_L], rax
    mov [rbp - MPDO_R], rcx
    mov rdi, rax
    mov rsi, rcx
    call mappingproxy_nb_or     ; err: 0 checked below with current_exception
    test rax, rax
    jnz .mpdo_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mpdo_ret
    mov rdi, [rbp - MPDO_L]
    mov rdi, [rdi + PyMappingProxyObject.mp_mapping]
    mov rsi, [rbp - MPDO_R]
    CSTRING rdx, "unsupported operand type(s) for |"
    call set_binop_type_error
    xor eax, eax
.mpdo_ret:
    leave
    ret
.mpdo_err:
    SET_EXC exc_TypeError_type, "expected 1 argument"
    xor eax, eax
    leave
    ret
END_FUNC mappingproxy_dunder_or

;; mappingproxy.__ror__(self, other) -> merged mapping
;; Fails: 0
global mappingproxy_dunder_ror
DEF_FUNC mappingproxy_dunder_ror, MPDO_FRAME
    REQUIRE_SELF mappingproxy_type, "__ror__"
    cmp rsi, 2
    jne .mpdr_err
    mov rax, [rdi + 8]          ; left = other
    mov rcx, [rdi]              ; right = self
    mov [rbp - MPDO_L], rax
    mov [rbp - MPDO_R], rcx
    mov rdi, rax
    mov rsi, rcx
    call mappingproxy_nb_or     ; err: 0 checked below with current_exception
    test rax, rax
    jnz .mpdr_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mpdr_ret
    mov rdi, [rbp - MPDO_L]
    mov rsi, [rbp - MPDO_R]
    mov rsi, [rsi + PyMappingProxyObject.mp_mapping]
    CSTRING rdx, "unsupported operand type(s) for |"
    call set_binop_type_error
    xor eax, eax
.mpdr_ret:
    leave
    ret
.mpdr_err:
    SET_EXC exc_TypeError_type, "expected 1 argument"
    xor eax, eax
    leave
    ret
END_FUNC mappingproxy_dunder_ror

;; mappingproxy.__ior__(self, other) -> raises TypeError
;; Fails: 0
global mappingproxy_dunder_ior
DEF_FUNC mappingproxy_dunder_ior
    REQUIRE_SELF mappingproxy_type, "__ior__"
    cmp rsi, 2
    jne .mpdio_err
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call mappingproxy_nb_ior    ; err: 0 returned directly to caller
    leave
    ret
.mpdio_err:
    SET_EXC exc_TypeError_type, "expected 1 argument"
    xor eax, eax
    leave
    ret
END_FUNC mappingproxy_dunder_ior

;; ============================================================================
;; object_get_class(rdi = self Value) -> rax = type(self) (owned)
;; Getter for object.__dict__['__class__'].
;; Fails: 0
;; ============================================================================
extern value_type
extern instance_set_class
extern str_intern_cstr
global object_get_class
DEF_FUNC object_get_class
    call value_type
    test rax, rax
    jz .ogc_fail
    INCREF rax
    leave
    ret
.ogc_fail:
    xor eax, eax
    leave
    ret
END_FUNC object_get_class

;; ============================================================================
;; object_set_class(rdi = self Value, rsi = new_cls or 0) -> rax = 0 or -1
;; Setter for object.__dict__['__class__'].
;; Fails: -1
;; ============================================================================
OSC_SELF  equ 8
OSC_VAL   equ 16
OSC_NAME  equ 24
OSC_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
global object_set_class
DEF_FUNC object_set_class, OSC_FRAME
    mov [rbp - OSC_SELF], rdi
    mov [rbp - OSC_VAL], rsi
    V_TEST_PTR rdi, rax
    ja .osc_bad_self
    CSTRING rdi, "__class__"
    call str_intern_cstr
    mov [rbp - OSC_NAME], rax
    mov rdi, [rbp - OSC_SELF]
    mov rsi, rax
    mov rdx, [rbp - OSC_VAL]
    call instance_set_class     ; err: -1 returned directly after decref
    mov rdx, rax
    mov rdi, [rbp - OSC_NAME]
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
.osc_bad_self:
    SET_EXC exc_TypeError_type, "__class__ assignment only supported for mutable types or ModuleType subclasses"
    mov rax, -1
    leave
    ret
END_FUNC object_set_class

;; ============================================================================
;; bool_dunder_new(rdi = args, rsi = nargs) -> bool Value
;; bool.__new__(cls, x=False) registered directly in bool.__dict__.
;; Fails: 0
;; ============================================================================
extern bool_type
extern new_from_slot
global bool_dunder_new
DEF_FUNC bool_dunder_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel bool_type]
    call new_from_slot          ; err: 0 returned directly to caller
    leave
    ret
END_FUNC bool_dunder_new

;; ============================================================================
;; getset_descriptor attribute getters for getset_descr_type.tp_dict
;; Expose __name__, __qualname__, __objclass__ in dir(getset_descriptor).
;; Fails: 0
;; ============================================================================
extern getset_descr_type
extern getset_descr_getattr

;; Shared helper: gsd_attr_get(rdi = descr, rsi = attr_name_cstr) -> Value or 0
GSD_SELF  equ 8
GSD_NAME  equ 16
GSD_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL gsd_attr_get, GSD_FRAME
    mov [rbp - GSD_SELF], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - GSD_NAME], rax
    mov rdi, [rbp - GSD_SELF]
    mov rsi, rax
    call getset_descr_getattr
    mov rdx, rax
    mov rdi, [rbp - GSD_NAME]
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC gsd_attr_get

;; gsd_get_name(rdi = descr) -> PyStrObject* or 0
;; Fails: 0
global gsd_get_name
DEF_FUNC_BARE gsd_get_name
    CSTRING rsi, "__name__"
    jmp gsd_attr_get
END_FUNC gsd_get_name

;; gsd_get_qualname(rdi = descr) -> PyStrObject* or 0
;; Fails: 0
global gsd_get_qualname
DEF_FUNC_BARE gsd_get_qualname
    CSTRING rsi, "__qualname__"
    jmp gsd_attr_get
END_FUNC gsd_get_qualname

;; gsd_get_objclass(rdi = descr) -> PyTypeObject* or 0
;; Fails: 0
global gsd_get_objclass
DEF_FUNC_BARE gsd_get_objclass
    CSTRING rsi, "__objclass__"
    jmp gsd_attr_get
END_FUNC gsd_get_objclass

;; ============================================================================
;; bool bitwise dunder wrappers (__and__, __or__, __xor__, __rand__, __ror__, __rxor__)
;; Registered on bool_type.tp_dict so bool defines its own bitwise methods
;; matching CPython (and inspect.classify_class_attrs(bool)).
;; Fails: 0
;; ============================================================================
extern bool_and
extern bool_or
extern bool_xor

%macro DEF_BOOL_BITOP 4         ; %1 = fn name, %2 = slot fn, %3 = 1 for reflected, %4 = dunder name
;; %1(args, nargs) -> bool/int or NotImplemented
;; Fails: 0
global %1
DEF_FUNC %1
    REQUIRE_SELF bool_type, %4
    cmp rsi, 2
    jne %%bad_arity
%if %3
    mov rcx, [rdi]
    mov rdi, [rdi + 8]
    mov rsi, rcx
%else
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
%endif
    call %2
    test rax, rax
    jnz %%done
    cmp qword [gs:ThreadState.current_exception], 0
    jne %%done
    lea rax, [rel notimpl_singleton]
    INCREF rax
    jmp %%done
%%bad_arity:
    SET_EXC exc_TypeError_type, "expected 1 argument"
    xor eax, eax
%%done:
    leave
    ret
END_FUNC %1
%endmacro

DEF_BOOL_BITOP bool_dunder_and,  bool_and, 0, "__and__"
DEF_BOOL_BITOP bool_dunder_or,   bool_or,  0, "__or__"
DEF_BOOL_BITOP bool_dunder_xor,  bool_xor, 0, "__xor__"
DEF_BOOL_BITOP bool_dunder_rand, bool_and, 1, "__rand__"
DEF_BOOL_BITOP bool_dunder_ror,  bool_or,  1, "__ror__"
DEF_BOOL_BITOP bool_dunder_rxor, bool_xor, 1, "__rxor__"

;; ============================================================================
;; classmethod_descriptor_type methods (types.ClassMethodDescriptorType)
;; Used for builtin classmethods (dict.fromkeys, int.from_bytes, etc.).
;; Shares PyClassMethodObject layout with cm_callable holding a PyBuiltinObject.
;; ============================================================================
extern rbt_append_cstr
extern str_from_cstr
extern builtin_func_getattr
extern builtin_func_call
extern type_is_subtype
extern value_type
extern classmethod_bind
extern classmethod_descriptor_type
extern ap_strcmp

section .rodata
cmd_open_str:    db "<method '", 0
cmd_of_str:      db "' of '", 0
cmd_objects_str: db "' objects>", 0
cmd_fallback:    db "<classmethod_descriptor>", 0
cmd_obj_cstr:    db "object", 0
cmd_a_objclass:  db "__objclass__", 0
cmd_a_name:      db "__name__", 0
cmd_a_qualname:  db "__qualname__", 0
cmd_a_doc:       db "__doc__", 0
cmd_a_textsig:   db "__text_signature__", 0

section .text

;; classmethod_descr_repr(rdi = self) -> PyStrObject*
;; Formats "<method '<name>' of '<owner>' objects>".
;; Fails: 0
CDR_BUF   equ 256
CDR_FRAME equ 264                       ; 264 + 1 push (rbx) = 272 (16-aligned)
global classmethod_descr_repr
DEF_FUNC classmethod_descr_repr, CDR_FRAME
    push rbx
    mov rbx, [rdi + PyClassMethodObject.cm_callable]
    test rbx, rbx
    jz .cdr_fallback
    mov rax, [rbx + PyBuiltinObject.func_name]
    test rax, rax
    jz .cdr_fallback
    lea rdi, [rbp - CDR_BUF]
    lea rsi, [rel cmd_open_str]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_name]
    add rsi, PyStrObject.data
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel cmd_of_str]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbx + PyBuiltinObject.func_owner]
    test rsi, rsi
    jz .cdr_owner_obj
    mov rsi, [rsi + PyTypeObject.tp_name]
    jmp .cdr_have_owner
.cdr_owner_obj:
    lea rsi, [rel cmd_obj_cstr]
.cdr_have_owner:
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel cmd_objects_str]
    call rbt_append_cstr
    lea rdi, [rbp - CDR_BUF]
    call str_from_cstr
    pop rbx
    leave
    ret
.cdr_fallback:
    lea rdi, [rel cmd_fallback]
    call str_from_cstr
    pop rbx
    leave
    ret
END_FUNC classmethod_descr_repr

;; classmethod_descr_getattr(rdi = self, rsi = PyStrObject *name) -> Value or 0
;; Exposes __objclass__, __name__, __qualname__, __doc__, __text_signature__.
;; Fails: 0
CDG_NAME  equ 8
CDG_FRAME equ 8                         ; 8 + 1 push (rbx) = 16 (16-aligned)
global classmethod_descr_getattr
DEF_FUNC classmethod_descr_getattr, CDG_FRAME
    push rbx
    mov rbx, [rdi + PyClassMethodObject.cm_callable]
    mov [rbp - CDG_NAME], rsi
    test rbx, rbx
    jz .cdg_miss

    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel cmd_a_objclass]
    call ap_strcmp
    test eax, eax
    je .cdg_objclass

    mov rsi, [rbp - CDG_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel cmd_a_name]
    call ap_strcmp
    test eax, eax
    je .cdg_fwd

    mov rsi, [rbp - CDG_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel cmd_a_qualname]
    call ap_strcmp
    test eax, eax
    je .cdg_fwd

    mov rsi, [rbp - CDG_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel cmd_a_doc]
    call ap_strcmp
    test eax, eax
    je .cdg_fwd

    mov rsi, [rbp - CDG_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel cmd_a_textsig]
    call ap_strcmp
    test eax, eax
    jne .cdg_miss

.cdg_fwd:
    mov rdi, rbx
    mov rsi, [rbp - CDG_NAME]
    call builtin_func_getattr
    pop rbx
    leave
    ret

.cdg_objclass:
    mov rax, [rbx + PyBuiltinObject.func_owner]
    test rax, rax
    jz .cdg_miss
    INCREF rax
    pop rbx
    leave
    ret

.cdg_miss:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC classmethod_descr_getattr

;; classmethod_descr_call(rdi = self, rsi = args, rdx = nargs) -> Value or 0
;; Validates first positional argument is a subtype of __objclass__, then calls
;; the underlying builtin with (cls, *rest).
;; Fails: 0
CDC_SELF  equ 8
CDC_ARGS  equ 16
CDC_NARGS equ 24
CDC_FRAME equ 24                        ; 24 + 1 push (rbx) = 32 (16-aligned)
global classmethod_descr_call
DEF_FUNC classmethod_descr_call, CDC_FRAME
    push rbx
    mov [rbp - CDC_SELF], rdi
    mov [rbp - CDC_ARGS], rsi
    mov [rbp - CDC_NARGS], rdx

    mov rbx, [rdi + PyClassMethodObject.cm_callable]
    test rbx, rbx
    jz .cdc_need_arg

    ; Positional arg count = nargs - len(kw_names_pending)
    mov rcx, rdx
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .cdc_check_npos
    sub rcx, [rax + PyTupleObject.ob_size]
.cdc_check_npos:
    cmp rcx, 1
    jl .cdc_need_arg

    ; args[0] must be a type object
    mov rdi, [rsi]
    V_TEST_PTR rdi, rcx
    ja .cdc_need_type
    test rdi, rdi
    jz .cdc_need_type
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .cdc_need_type

    ; args[0] must be a subtype of func_owner (if stamped)
    mov rsi, [rbx + PyBuiltinObject.func_owner]
    test rsi, rsi
    jz .cdc_dispatch
    call type_is_subtype
    test eax, eax
    jz .cdc_bad_subtype

.cdc_dispatch:
    mov rdi, rbx
    mov rsi, [rbp - CDC_ARGS]
    mov rdx, [rbp - CDC_NARGS]
    pop rbx
    leave
    jmp builtin_func_call

.cdc_need_arg:
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call cmd_set_type_error
    jmp .cdc_err
.cdc_need_type:
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdx, [rbp - CDC_ARGS]
    mov rdx, [rdx]
    mov rdi, rbx
    mov esi, 1
    call cmd_set_type_error
    jmp .cdc_err
.cdc_bad_subtype:
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdx, [rbp - CDC_ARGS]
    mov rdx, [rdx]
    mov rdi, rbx
    mov esi, 2
    call cmd_set_type_error
.cdc_err:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC classmethod_descr_call

;; classmethod_descr_dunder_call(rdi = args, rsi = nargs) -> Value or 0
;; __call__ wrapper for classmethod_descriptor_type.tp_dict.
;; Fails: 0
global classmethod_descr_dunder_call
DEF_FUNC classmethod_descr_dunder_call
    mov rcx, rsi
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .cddc_check
    sub rcx, [rax + PyTupleObject.ob_size]
.cddc_check:
    cmp rcx, 1
    jl .cddc_bad
    mov rax, [rdi]
    lea rdx, [rsi - 1]
    lea rsi, [rdi + 8]
    mov rdi, rax
    leave
    jmp classmethod_descr_call
.cddc_bad:
    mov qword [gs:ThreadState.kw_names_pending], 0
    SET_EXC exc_TypeError_type, "descriptor '__call__' needs an argument"
    xor eax, eax
    leave
    ret
END_FUNC classmethod_descr_dunder_call

;; classmethod_descr_dunder_get(rdi = args, rsi = nargs) -> Value or 0
;; __get__(self, obj, type=None) for classmethod_descriptor_type.
;; Validates type is a subtype of __objclass__ and binds cm_callable to type.
;; Fails: 0
CDGET_FRAME equ 8                       ; 8 + 1 push (rbx) = 16 (16-aligned)
global classmethod_descr_dunder_get
DEF_FUNC classmethod_descr_dunder_get, CDGET_FRAME
    push rbx
    cmp rsi, 2
    jl .cdget_arity
    cmp rsi, 3
    jg .cdget_arity

    mov rbx, [rdi]
    mov rbx, [rbx + PyClassMethodObject.cm_callable]
    test rbx, rbx
    jz .cdget_arity

    ; Resolve owner class: args[2] if provided and not None, else value_type(args[1]).
    lea rcx, [rel none_singleton]
    cmp rsi, 3
    jl .cdget_from_obj
    mov rdx, [rdi + 16]
    cmp rdx, rcx
    jne .cdget_check_type
.cdget_from_obj:
    mov rdx, [rdi + 8]
    cmp rdx, rcx
    je .cdget_none_none
    test rdx, rdx
    jz .cdget_none_none
    mov rdi, rdx
    call value_type
    mov rdx, rax
    test rdx, rdx
    jz .cdget_bad_type

.cdget_check_type:
    ; Owner must be a type object
    V_TEST_PTR rdx, rax
    ja .cdget_bad_type
    test rdx, rdx
    jz .cdget_bad_type
    mov rax, [rdx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .cdget_bad_type

    ; Owner must be a subtype of func_owner (if stamped)
    mov rsi, [rbx + PyBuiltinObject.func_owner]
    test rsi, rsi
    jz .cdget_bind
    push rdx
    sub rsp, 8
    mov rdi, rdx
    call type_is_subtype
    add rsp, 8
    pop rdx
    test eax, eax
    jz .cdget_bad_subtype

.cdget_bind:
    mov rdi, rbx
    mov rsi, rdx
    call classmethod_bind       ; err: 0 returned directly to caller
    pop rbx
    leave
    ret

.cdget_none_none:
    SET_EXC exc_TypeError_type, "__get__(None, None) is invalid"
    jmp .cdget_fail
.cdget_bad_type:
    mov rdi, rbx
    mov esi, 1
    call cmd_set_type_error
    jmp .cdget_fail
.cdget_bad_subtype:
    mov rdi, rbx
    mov esi, 2
    call cmd_set_type_error
    jmp .cdget_fail
.cdget_arity:
    SET_EXC exc_TypeError_type, "__get__ expected 1 or 2 arguments"
.cdget_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC classmethod_descr_dunder_get

;; ============================================================================
;; classmethod_descr_tp_descr_get(rdi = cmd, rsi = obj_or_0, rdx = owner)
;;   -> rax = owned Value, or 0 on error
;; Fails: 0
;; ============================================================================
CMDDG_FRAME equ 8               ; + 1 push = 16, 16-aligned
global classmethod_descr_tp_descr_get
DEF_FUNC classmethod_descr_tp_descr_get, CMDDG_FRAME
    push rbx
    mov rbx, [rdi + PyClassMethodObject.cm_callable]
    test rbx, rbx
    jz .cmddg_fail
    test rdx, rdx
    jnz .cmddg_check_type
    test rsi, rsi
    jz .cmddg_none_none
    mov rdi, rsi
    call value_type
    mov rdx, rax
    test rdx, rdx
    jz .cmddg_bad_type
.cmddg_check_type:
    V_TEST_PTR rdx, rax
    ja .cmddg_bad_type
    mov rax, [rdx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .cmddg_bad_type
    mov rsi, [rbx + PyBuiltinObject.func_owner]
    test rsi, rsi
    jz .cmddg_bind
    push rdx
    sub rsp, 8
    mov rdi, rdx
    call type_is_subtype
    add rsp, 8
    pop rdx
    test eax, eax
    jz .cmddg_bad_subtype
.cmddg_bind:
    mov rdi, rbx
    mov rsi, rdx
    call classmethod_bind       ; err: 0 returned directly to caller
    pop rbx
    leave
    ret
.cmddg_none_none:
    SET_EXC exc_TypeError_type, "__get__(None, None) is invalid"
    jmp .cmddg_fail
.cmddg_bad_type:
    mov rdi, rbx
    mov esi, 1
    call cmd_set_type_error
    jmp .cmddg_fail
.cmddg_bad_subtype:
    mov rdi, rbx
    mov esi, 2
    call cmd_set_type_error
.cmddg_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC classmethod_descr_tp_descr_get

%macro CMDE_OWNER_CSTR 0
    mov rcx, [rbp - CMDE_BF]
    lea rsi, [rel cmd_obj_cstr]
    test rcx, rcx
    jz %%done
    mov rcx, [rcx + PyBuiltinObject.func_owner]
    test rcx, rcx
    jz %%done
    mov rdx, [rcx + PyTypeObject.tp_name]
    test rdx, rdx
    cmovnz rsi, rdx
%%done:
%endmacro

;; ============================================================================
;; cmd_set_type_error(rdi = PyBuiltinObject *bf, esi = kind, rdx = bad_val) -> void
;; Formats CPython-matching TypeError messages for classmethod_descriptor:
;;   kind 0: descriptor '<name>' of '<owner>' object needs an argument
;;   kind 1: descriptor '<name>' for type '<owner>' needs a type, not a '<got>' as arg 2
;;   kind 2: descriptor '<name>' requires a subtype of '<owner>' but received '<got>'
;; ============================================================================
CMDE_BF    equ 8
CMDE_KIND  equ 16
CMDE_BAD   equ 24
CMDE_FRAME equ 24                       ; 24 + 1 push (rbx) = 32 (16-aligned)
DEF_FUNC_LOCAL cmd_set_type_error, CMDE_FRAME
    push rbx
    mov [rbp - CMDE_BF], rdi
    mov [rbp - CMDE_KIND], rsi
    mov [rbp - CMDE_BAD], rdx

    TS_LEA rdi, ts_errbuf
    CSTRING rsi, "descriptor '"
    call rbt_append_cstr
    mov rbx, [rbp - CMDE_BF]
    test rbx, rbx
    jz .cmde_no_name
    mov rsi, [rbx + PyBuiltinObject.func_name]
    test rsi, rsi
    jz .cmde_no_name
    mov rdi, rax
    add rsi, PyStrObject.data
    call rbt_append_cstr
.cmde_no_name:
    mov rcx, [rbp - CMDE_KIND]
    cmp rcx, 1
    je .cmde_k1
    cmp rcx, 2
    je .cmde_k2

    ; kind 0: "' of '<owner>' object needs an argument"
    mov rdi, rax
    CSTRING rsi, "' of '"
    call rbt_append_cstr
    mov rdi, rax
    CMDE_OWNER_CSTR
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' object needs an argument"
    call rbt_append_cstr
    jmp .cmde_set

.cmde_k1:
    ; kind 1: "' for type '<owner>' needs a type, not a '<got>' as arg 2"
    mov rdi, rax
    CSTRING rsi, "' for type '"
    call rbt_append_cstr
    mov rdi, rax
    CMDE_OWNER_CSTR
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' needs a type, not a '"
    call rbt_append_cstr
    mov rbx, rax
    mov rdi, [rbp - CMDE_BAD]
    call value_type
    test rax, rax
    jz .cmde_k1_obj
    mov rsi, [rax + PyTypeObject.tp_name]
    jmp .cmde_k1_got
.cmde_k1_obj:
    lea rsi, [rel cmd_obj_cstr]
.cmde_k1_got:
    mov rdi, rbx
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' as arg 2"
    call rbt_append_cstr
    jmp .cmde_set

.cmde_k2:
    ; kind 2: "' requires a subtype of '<owner>' but received '<got>'"
    mov rdi, rax
    CSTRING rsi, "' requires a subtype of '"
    call rbt_append_cstr
    mov rdi, rax
    CMDE_OWNER_CSTR
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' but received '"
    call rbt_append_cstr
    mov rbx, rax
    mov rcx, [rbp - CMDE_BAD]
    mov rsi, [rcx + PyTypeObject.tp_name]
    test rsi, rsi
    jnz .cmde_k2_got
    lea rsi, [rel cmd_obj_cstr]
.cmde_k2_got:
    mov rdi, rbx
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "'"
    call rbt_append_cstr

.cmde_set:
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    pop rbx
    leave
    ret
END_FUNC cmd_set_type_error
