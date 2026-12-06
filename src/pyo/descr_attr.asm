; descr_attr.asm - what the descriptor wrappers answer by NAME
;
; staticmethod, classmethod and property are three small objects whose whole
; job is the descriptor protocol, and descriptors.asm is that protocol: the
; constructors, __get__ / __set__ / __delete__, and the type objects.  This
; file is the other thing Python can do with one -- read an attribute off it:
;
;   property      fget, fset, fdel, __doc__, and getter() / setter() /
;                 deleter(), each of which answers a COPY with one accessor
;                 replaced
;   staticmethod  __func__ and __wrapped__, and __name__ / __qualname__ /
;   classmethod   __doc__ / __module__ forwarded to what is wrapped
;   all three     __isabstractmethod__, which is how abc sees through a
;                 wrapper to the @abstractmethod underneath
;
; Companion to descriptors.asm, owning descriptor attribute access and copy
; helpers.  Nothing here raises by jumping.

%include "macros.inc"
%include "object.inc"

extern ap_strcmp
extern obj_decref
extern obj_dealloc
extern method_new
extern builtin_func_new
extern prop_new_of
extern bool_true
extern bool_false
extern set_exception

section .data
align 8
; Cached builtin function singletons for property.setter/getter/deleter
_prop_setter_cache: dq 0
_prop_getter_cache: dq 0
_prop_deleter_cache: dq 0

section .rodata
descr_func_name: db "__func__", 0
descr_wrapped_name: db "__wrapped__", 0
descr_fwd_name:     db "__name__", 0
descr_fwd_qualname: db "__qualname__", 0
descr_fwd_doc:      db "__doc__", 0
descr_fwd_module:   db "__module__", 0
descr_fwd_ann:      db "__annotations__", 0
descr_dict_name:    db "__dict__", 0

section .text

;; ============================================================================
;; property_getattr(PyPropertyObject *self, PyObject *name) -> rax = Value
;; Handles: "setter", "getter", "deleter", "fget", "fset", "fdel"
;; ============================================================================
DEF_FUNC property_getattr
    push rbx
    push r12

    mov rbx, rdi                ; self (property)
    mov r12, rsi                ; name

    ; Compare name against known attributes
    ; name is a PyStrObject — get its data pointer
    lea rdi, [r12 + PyStrObject.data]

    ; Check "setter"
    CSTRING rsi, "setter"
    call ap_strcmp
    test eax, eax
    jz .pga_setter

    ; Check "getter"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "getter"
    call ap_strcmp
    test eax, eax
    jz .pga_getter

    ; Check "deleter"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "deleter"
    call ap_strcmp
    test eax, eax
    jz .pga_deleter

    ; Check "__doc__"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__doc__"
    call ap_strcmp
    test eax, eax
    jz .pga_doc

    ; Check "fget"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "fget"
    call ap_strcmp
    test eax, eax
    jz .pga_fget

    ; Check "fset"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "fset"
    call ap_strcmp
    test eax, eax
    jz .pga_fset

    ; Check "fdel"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "fdel"
    call ap_strcmp
    test eax, eax
    jz .pga_fdel

    ; Not found
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.pga_setter:
    ; Return bound method: method_new(prop_setter_builtin, self)
    call _get_prop_setter_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    jmp .pga_done

.pga_getter:
    call _get_prop_getter_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    jmp .pga_done

.pga_deleter:
    call _get_prop_deleter_builtin
    mov rdi, rax
    mov rsi, rbx
    call method_new
    jmp .pga_done

.pga_fget:
    mov rax, [rbx + PyPropertyObject.prop_get]
    test rax, rax
    jnz .pga_incref_ret
    ; Return None if NULL
    extern none_singleton
    lea rax, [rel none_singleton]
    jmp .pga_incref_ret

.pga_fset:
    mov rax, [rbx + PyPropertyObject.prop_set]
    test rax, rax
    jnz .pga_incref_ret
    lea rax, [rel none_singleton]
    jmp .pga_incref_ret

.pga_fdel:
    mov rax, [rbx + PyPropertyObject.prop_del]
    test rax, rax
    jnz .pga_incref_ret
    lea rax, [rel none_singleton]
    jmp .pga_incref_ret

.pga_doc:
    mov rax, [rbx + PyPropertyObject.prop_doc]
    test rax, rax
    jnz .pga_incref_ret
    lea rax, [rel none_singleton]
    jmp .pga_incref_ret

.pga_incref_ret:
    mov rdi, rax
    push rax
    INCREF_V rdi, rcx
    pop rax

.pga_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC property_getattr

;; ============================================================================
;; Lazy-init helpers for property setter/getter/deleter builtin singletons
;; Each returns a borrowed ref to a cached PyBuiltinObject.
;; ============================================================================

;; _get_prop_setter_builtin() -> PyBuiltinObject* (borrowed)
DEF_FUNC_LOCAL _get_prop_setter_builtin
    mov rax, [rel _prop_setter_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _prop_setter_impl]
    CSTRING rsi, "setter"
    call builtin_func_new
    extern property_type
    lea rcx, [rel property_type]
    mov [rax + PyBuiltinObject.func_owner], rcx
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rel _prop_setter_cache], rax
.ret:
    leave
    ret
END_FUNC _get_prop_setter_builtin

;; _get_prop_getter_builtin() -> PyBuiltinObject* (borrowed)
DEF_FUNC_LOCAL _get_prop_getter_builtin
    mov rax, [rel _prop_getter_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _prop_getter_impl]
    CSTRING rsi, "getter"
    call builtin_func_new
    extern property_type
    lea rcx, [rel property_type]
    mov [rax + PyBuiltinObject.func_owner], rcx
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rel _prop_getter_cache], rax
.ret:
    leave
    ret
END_FUNC _get_prop_getter_builtin

;; _get_prop_deleter_builtin() -> PyBuiltinObject* (borrowed)
DEF_FUNC_LOCAL _get_prop_deleter_builtin
    mov rax, [rel _prop_deleter_cache]
    test rax, rax
    jnz .ret
    lea rdi, [rel _prop_deleter_impl]
    CSTRING rsi, "deleter"
    call builtin_func_new
    extern property_type
    lea rcx, [rel property_type]
    mov [rax + PyBuiltinObject.func_owner], rcx
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rel _prop_deleter_cache], rax
.ret:
    leave
    ret
END_FUNC _get_prop_deleter_builtin

;; ============================================================================
;; property_copy(rdi = old, rsi = get_or_0, rdx = set_or_0, rcx = del_or_0)
;;   -> rax = new property Value, or 0 raising
;; Matches CPython's property_copy: preserves explicit doc when getter_doc==0,
;; passes doc=None when getter_doc==1 and get!=None so __init__ re-reads
;; fget.__doc__, calls type(old)(get, set, del, doc), and copies prop_name.
;; Fails: 0
;; ============================================================================
PCOPY_OLD   equ 8
PCOPY_ARGS  equ 40              ; 4 Values: [get, set, del, doc] at -40..-16
PCOPY_FRAME equ 48              ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL property_copy, PCOPY_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - PCOPY_OLD], rdi
    lea r8, [rel none_singleton]

    ; get
    test rsi, rsi
    jz .pc_old_get
    cmp rsi, r8
    jne .pc_have_get
.pc_old_get:
    mov rsi, [rbx + PyPropertyObject.prop_get]
    test rsi, rsi
    jnz .pc_have_get
    mov rsi, r8
.pc_have_get:
    mov [rbp - PCOPY_ARGS], rsi

    ; set
    test rdx, rdx
    jz .pc_old_set
    cmp rdx, r8
    jne .pc_have_set
.pc_old_set:
    mov rdx, [rbx + PyPropertyObject.prop_set]
    test rdx, rdx
    jnz .pc_have_set
    mov rdx, r8
.pc_have_set:
    mov [rbp - PCOPY_ARGS + 8], rdx

    ; del
    test rcx, rcx
    jz .pc_old_del
    cmp rcx, r8
    jne .pc_have_del
.pc_old_del:
    mov rcx, [rbx + PyPropertyObject.prop_del]
    test rcx, rcx
    jnz .pc_have_del
    mov rcx, r8
.pc_have_del:
    mov [rbp - PCOPY_ARGS + 16], rcx

    ; doc: if old.prop_getter_doc && get != None -> None; else old.prop_doc or None
    cmp qword [rbx + PyPropertyObject.prop_getter_doc], 0
    je .pc_keep_doc
    cmp rsi, r8
    je .pc_keep_doc
    mov rax, r8
    jmp .pc_have_doc
.pc_keep_doc:
    mov rax, [rbx + PyPropertyObject.prop_doc]
    test rax, rax
    jnz .pc_have_doc
    mov rax, r8
.pc_have_doc:
    mov [rbp - PCOPY_ARGS + 24], rax

    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rbp - PCOPY_ARGS]
    mov edx, 4
    extern obj_call_n
    call obj_call_n             ; err: 0 checked below
    test rax, rax
    jz .pc_out
    mov r12, rax
    ; If new is a property (or subclass) and old had prop_name, copy it.
    mov rbx, [rbp - PCOPY_OLD]
    mov rcx, [rbx + PyPropertyObject.prop_name]
    test rcx, rcx
    jz .pc_ret_new
    V_TEST_PTR r12, rdx
    ja .pc_ret_new
    mov rdi, [r12 + PyObject.ob_type]
    extern property_type
    lea rsi, [rel property_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .pc_ret_new
    mov rdi, [r12 + PyPropertyObject.prop_name]
    test rdi, rdi
    jz .pc_no_oldname
    call obj_decref
.pc_no_oldname:
    mov rdi, [rbx + PyPropertyObject.prop_name]
    mov [r12 + PyPropertyObject.prop_name], rdi
    extern obj_incref
    call obj_incref
.pc_ret_new:
    mov rax, r12
.pc_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC property_copy

;; ============================================================================
;; _prop_setter_impl(args, nargs) -> rax = copied property Value or 0
;; Fails: 0
;; ============================================================================
extern method_one_arg_check
DEF_FUNC _prop_setter_impl, 8            ; 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    CSTRING rdx, "property.setter() takes no keyword arguments"
    CSTRING rcx, "property.setter() takes exactly one argument ("
    call method_one_arg_check
    ERR_NULL .psi_fail
    mov rdi, [rbx]
    xor esi, esi
    mov rdx, [rbx + 8]
    xor ecx, ecx
    call property_copy          ; err: 0 returned as-is
    pop rbx
    leave
    ret
.psi_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC _prop_setter_impl

;; ============================================================================
;; _prop_getter_impl(args, nargs) -> rax = copied property Value or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC _prop_getter_impl, 8            ; 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    CSTRING rdx, "property.getter() takes no keyword arguments"
    CSTRING rcx, "property.getter() takes exactly one argument ("
    call method_one_arg_check
    ERR_NULL .pgi_fail
    mov rdi, [rbx]
    mov rsi, [rbx + 8]
    xor edx, edx
    xor ecx, ecx
    call property_copy          ; err: 0 returned as-is
    pop rbx
    leave
    ret
.pgi_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC _prop_getter_impl

;; ============================================================================
;; _prop_deleter_impl(args, nargs) -> rax = copied property Value or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC _prop_deleter_impl, 8            ; 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    CSTRING rdx, "property.deleter() takes no keyword arguments"
    CSTRING rcx, "property.deleter() takes exactly one argument ("
    call method_one_arg_check
    ERR_NULL .pdi_fail
    mov rdi, [rbx]
    xor esi, esi
    xor edx, edx
    mov rcx, [rbx + 8]
    call property_copy          ; err: 0 returned as-is
    pop rbx
    leave
    ret
.pdi_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC _prop_deleter_impl

;; ============================================================================
;; descr_func_attr(wrapper, PyStrObject *name) -> Value
;;
;; __func__, the wrapped function.  It is the only way to reach the function
;; through the wrapper, and collections.namedtuple needs it: after building
;; _make as a classmethod it does `_make.__func__.__doc__ = ...`.
;;
;; __name__, __qualname__, __doc__ and __module__ are FORWARDED to it, which
;; is what CPython 3.10 made these two wrappers do (bpo-43682) -- a
;; staticmethod is "callable as a regular function" and reads like one.  A
;; module-level callable that must not bind when a class body stores it can
;; only be spelled as a staticmethod here, and lib/select.py does; without the
;; forwarding, `select.select.__name__` was an AttributeError.
;;
;; One function serves both wrappers -- sm_callable and cm_callable are the
;; same slot -- so both type tables point straight at it.
;; ============================================================================
DF_NAME  equ 8              ; the attribute name, across ap_strcmp
DF_FRAME equ 8              ; + 1 push = 16, 16-byte aligned
DEF_FUNC descr_func_attr, DF_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DF_NAME], rsi    ; a push here would unalign rsp for ap_strcmp
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_func_name]
    call ap_strcmp
    test eax, eax
    je .have
    ; __wrapped__ is the same slot under CPython 3.10's second name, and
    ; functools.wraps and inspect.unwrap both look for it.
    mov rsi, [rbp - DF_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_wrapped_name]
    call ap_strcmp
    test eax, eax
    je .have

    ; __dict__ (lazy dict on classmethod / staticmethod, CPython 3.10+)
    mov rsi, [rbp - DF_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_dict_name]
    call ap_strcmp
    test eax, eax
    je .get_dict

    ; Check instance __dict__ first (e.g. @typing.final sets __final__ = True).
    mov rdi, [rbx + PyClassMethodObject.cm_dict]
    test rdi, rdi
    jz .check_fwd
    mov rsi, [rbp - DF_NAME]
    extern dict_get
    call dict_get               ; err: 0 on miss or pending error
    test rax, rax
    jnz .ret_owned
    ERR_PENDING .none

.check_fwd:
    ; Anything else the wrapped callable answers for itself.  Only the four
    ; CPython forwards, so a name the function happens to carry does not leak
    ; through the wrapper.
    mov rsi, [rbp - DF_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_fwd_name]
    call ap_strcmp
    test eax, eax
    je .forward
    mov rsi, [rbp - DF_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_fwd_qualname]
    call ap_strcmp
    test eax, eax
    je .forward
    mov rsi, [rbp - DF_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_fwd_doc]
    call ap_strcmp
    test eax, eax
    je .forward
    mov rsi, [rbp - DF_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_fwd_module]
    call ap_strcmp
    test eax, eax
    jne .none

.forward:
    mov rax, [rbx + PyClassMethodObject.cm_callable]
    V_TEST_PTR rax, rcx
    ja .none
    test rax, rax
    jz .none
    mov rdi, rax
    mov rsi, [rbp - DF_NAME]
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    test rax, rax
    jz .none
.ret_owned:
    pop rbx
    leave
    ret

.get_dict:
    mov rax, [rbx + PyClassMethodObject.cm_dict]
    test rax, rax
    jnz .dict_inc
    extern dict_new
    call dict_new
    test rax, rax
    jz .none
    mov [rbx + PyClassMethodObject.cm_dict], rax
.dict_inc:
    INCREF rax
    pop rbx
    leave
    ret

.have:
    mov rax, [rbx + PyClassMethodObject.cm_callable]
    test rax, rax
    jz .none
    ; A VALUE, as the constructor's own comment says.  INCREF wrote through
    ; the number for `staticmethod(1).__func__`, and the V_PACK that followed
    ; was a no-op the wrong way round -- an immediate is already its Value.
    INCREF_V rax, rcx
    xor edx, edx
    pop rbx
    leave
    ret
.none:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC descr_func_attr

;; ============================================================================
;; descr_func_setattr(rdi = wrapper, rsi = name str, rdx = value or 0 to del)
;;   -> 0 on success, -1 on error
;; Supports arbitrary attribute storage in cm_dict / sm_dict (CPython 3.10+),
;; rejecting writes to readonly __func__ / __wrapped__.
;; Fails: -1
;; ============================================================================
DFS_NAME  equ 8
DFS_VAL   equ 16
DFS_FRAME equ 24            ; + 1 push = 32, 16-aligned
global descr_func_setattr
DEF_FUNC descr_func_setattr, DFS_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DFS_NAME], rsi
    mov [rbp - DFS_VAL], rdx

    ; Reject __func__ and __wrapped__ (readonly attributes)
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_func_name]
    call ap_strcmp
    test eax, eax
    je .dfs_readonly
    mov rsi, [rbp - DFS_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_wrapped_name]
    call ap_strcmp
    test eax, eax
    je .dfs_readonly

    ; Handle __dict__ assignment / deletion
    mov rsi, [rbp - DFS_NAME]
    lea rdi, [rsi + PyStrObject.data]
    lea rsi, [rel descr_dict_name]
    call ap_strcmp
    test eax, eax
    je .dfs_set_dict

    ; Delete or set attribute in cm_dict
    mov rdx, [rbp - DFS_VAL]
    test rdx, rdx
    jz .dfs_del

    mov rdi, [rbx + PyClassMethodObject.cm_dict]
    test rdi, rdi
    jnz .dfs_have_dict
    call dict_new
    test rax, rax
    jz .dfs_fail
    mov [rbx + PyClassMethodObject.cm_dict], rax
    mov rdi, rax
.dfs_have_dict:
    mov rsi, [rbp - DFS_NAME]
    mov rdx, [rbp - DFS_VAL]
    extern dict_set
    call dict_set
    ERR_M1 .dfs_fail
    xor eax, eax
    pop rbx
    leave
    ret

.dfs_del:
    mov rdi, [rbx + PyClassMethodObject.cm_dict]
    test rdi, rdi
    jz .dfs_no_attr
    mov rsi, [rbp - DFS_NAME]
    extern dict_del
    call dict_del
    ERR_M1 .dfs_no_attr
    xor eax, eax
    pop rbx
    leave
    ret

.dfs_set_dict:
    mov rdx, [rbp - DFS_VAL]
    test rdx, rdx
    jz .dfs_no_del_dict
    V_TEST_PTR rdx, rax
    ja .dfs_bad_dict
    extern dict_type
    mov rax, [rdx + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .dfs_dict_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .dfs_bad_dict
.dfs_dict_ok:
    INCREF rdx
    mov rdi, [rbx + PyClassMethodObject.cm_dict]
    mov [rbx + PyClassMethodObject.cm_dict], rdx
    XDECREF_V rdi, rax
    xor eax, eax
    pop rbx
    leave
    ret

.dfs_readonly:
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "readonly attribute"
    jmp .dfs_fail
.dfs_no_attr:
    SET_EXC exc_AttributeError_type, "object has no such attribute"
    jmp .dfs_fail
.dfs_no_del_dict:
    extern exc_TypeError_type
    SET_EXC exc_TypeError_type, "cannot delete __dict__"
    jmp .dfs_fail
.dfs_bad_dict:
    SET_EXC exc_TypeError_type, "__dict__ must be set to a dictionary"
.dfs_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC descr_func_setattr

;; ============================================================================
;; descr_is_abstract(rdi = a callable Value, or 0) -> rax = 1 when it carries a
;;   truthy __isabstractmethod__, 0 when it does not
;; Fails: -1
;;   -- the truth of that attribute could not be asked.
;;
;; What abc marks a function with.  A wrapper is abstract when what it wraps
;; is, which is how `@property` over `@abstractmethod` reaches
;; ABCMeta.__new__: it collects the names whose values answer True here, and
;; a wrapper that could not answer at all left __abstractmethods__ empty and
;; the class instantiable.
;; ============================================================================
DIA_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC descr_is_abstract, DIA_FRAME
    push rbx
    test rdi, rdi
    jz .dia_no
    V_TEST_PTR rdi, rax
    ja .dia_no
    mov rbx, rdi
    lea rdi, [rel dia_name]
    extern str_from_cstr_heap
    call str_from_cstr_heap
    push rax
    push rax                            ; pad
    mov rdi, rbx
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt                ; err: checked below after releasing name
    mov rbx, rax
    pop rdi
    pop rdi
    call obj_decref                     ; the name
    test rbx, rbx
    jnz .dia_have
    cmp qword [gs:ThreadState.current_exception], 0
    jne .dia_err
    jmp .dia_no
.dia_have:
    mov rdi, rbx
    extern obj_is_true
    call obj_is_true                    ; err: its -1, with the exception, is this function's too
    push rax
    push rax                            ; pad
    mov rdi, rbx
    extern obj_decref
    DECREF_V rdi, rcx
    pop rax
    pop rcx
    pop rbx
    leave
    ret
.dia_no:
    xor eax, eax
    pop rbx
    leave
    ret
.dia_err:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC descr_is_abstract

section .rodata
dia_name: db "__isabstractmethod__", 0
section .text

;; ============================================================================
;; descr_wrapper_isabstract(rdi = a staticmethod or classmethod, rsi = unused)
;;   -> rax = Value: True or False
;;
;; Both keep what they wrap in the same slot, which is why one body serves the
;; pair everywhere else in this file too.
;; ============================================================================
DEF_FUNC descr_wrapper_isabstract
    mov rdi, [rdi + PyStaticMethodObject.sm_callable]
    call descr_is_abstract
    ERR_M1 .dwa_raised
    test eax, eax
    jnz .dwa_true
    lea rax, [rel bool_false]
    jmp .dwa_done
.dwa_true:
    lea rax, [rel bool_true]
.dwa_done:
    INCREF rax
    leave
    ret
.dwa_raised:
    xor eax, eax
    leave
    ret
END_FUNC descr_wrapper_isabstract

;; ============================================================================
;; property_isabstract(rdi = a property, rsi = unused) -> rax = Value
;;
;; A property is abstract when ANY of its three accessors is, which is what
;; lets `@property` sit over `@abstractmethod` and also over a concrete
;; setter.
;; ============================================================================
PIA_SELF  equ 8
PIA_FRAME equ 16            ; + 0 pushes = 16, and a call needs 8 more
DEF_FUNC property_isabstract, PIA_FRAME
    mov [rbp - PIA_SELF], rdi
    mov rdi, [rdi + PyPropertyObject.prop_get]
    call descr_is_abstract
    ERR_M1 .pia_raised
    test eax, eax
    jnz .pia_true
    mov rdi, [rbp - PIA_SELF]
    mov rdi, [rdi + PyPropertyObject.prop_set]
    call descr_is_abstract
    ERR_M1 .pia_raised
    test eax, eax
    jnz .pia_true
    mov rdi, [rbp - PIA_SELF]
    mov rdi, [rdi + PyPropertyObject.prop_del]
    call descr_is_abstract
    ERR_M1 .pia_raised
    test eax, eax
    jnz .pia_true
    lea rax, [rel bool_false]
    jmp .pia_done
.pia_true:
    lea rax, [rel bool_true]
.pia_done:
    INCREF rax
    leave
    ret
.pia_raised:
    xor eax, eax
    leave
    ret
END_FUNC property_isabstract

section .rodata
align 8
dwc_attr_table:
    dq descr_fwd_module
    dq descr_fwd_name
    dq descr_fwd_qualname
    dq descr_fwd_doc
    dq descr_fwd_ann
    dq 0

section .text
;; ============================================================================
;; descr_wraps_copy(rdi = PyStaticMethodObject/PyClassMethodObject *wrapper,
;;                  rsi = wrapped Value) -> eax = 0 on ok, -1 on error
;;
;; Matches CPython's functools_wraps() called by cm_init / sm_init: copies
;; __module__, __name__, __qualname__, __doc__, and __annotations__ from
;; `wrapped` into wrapper->cm_dict (same offset as sm_dict), swallowing
;; AttributeError and propagating any other exception.
;; Fails: -1
;; ============================================================================
DWC_WRAP    equ 8
DWC_WRAPPED equ 16
DWC_IDX     equ 24
DWC_KEY     equ 32
DWC_FRAME   equ 48              ; + 2 pushes = 64, 16-aligned
global descr_wraps_copy
DEF_FUNC descr_wraps_copy, DWC_FRAME
    push rbx
    push r12
    mov [rbp - DWC_WRAP], rdi
    mov [rbp - DWC_WRAPPED], rsi
    mov qword [rbp - DWC_IDX], 0
    test rsi, rsi
    jz .dwc_ok

.dwc_loop:
    mov rcx, [rbp - DWC_IDX]
    lea rax, [rel dwc_attr_table]
    mov rdi, [rax + rcx*8]
    test rdi, rdi
    jz .dwc_ok
    inc qword [rbp - DWC_IDX]

    extern str_intern_cstr
    call str_intern_cstr
    test rax, rax
    jz .dwc_fail
    mov [rbp - DWC_KEY], rax

    mov rdi, [rbp - DWC_WRAPPED]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below; attr_error_pending already swallowed
    test rax, rax
    jz .dwc_check_err
    mov rbx, rax                ; owned attr value

    ; Ensure wrapper->cm_dict exists.
    mov r12, [rbp - DWC_WRAP]
    mov rdi, [r12 + PyClassMethodObject.cm_dict]
    test rdi, rdi
    jnz .dwc_have_dict
    call dict_new
    test rax, rax
    jz .dwc_fail_val
    mov [r12 + PyClassMethodObject.cm_dict], rax
    mov rdi, rax
.dwc_have_dict:
    mov rsi, [rbp - DWC_KEY]
    mov rdx, rbx
    extern dict_set
    call dict_set               ; err: -1 checked after releasing val+key
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rdi, [rbp - DWC_KEY]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    js .dwc_fail
    jmp .dwc_loop

.dwc_check_err:
    mov rdi, [rbp - DWC_KEY]
    call obj_decref
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .dwc_loop
    ; Swallow AttributeError (matching CPython's functools_copy_attr);
    ; propagate any other exception.
    mov rdi, [rax + PyObject.ob_type]
    extern exc_AttributeError_type
    lea rsi, [rel exc_AttributeError_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .dwc_fail
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    mov qword [gs:ThreadState.attr_error_pending], 0
    call obj_decref
    jmp .dwc_loop

.dwc_fail_val:
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rdi, [rbp - DWC_KEY]
    call obj_decref
.dwc_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret

.dwc_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC descr_wraps_copy

;; ============================================================================
;; classmethod_bind(rdi = cm_callable Value, rsi = cls) -> rax = Value, or 0
;;
;; Matches CPython 3.12's cm_descr_get: if cm_callable is itself a descriptor
;; (e.g. `@classmethod @property`), invoke its __get__(cls, type(cls));
;; otherwise return a bound method_new(cm_callable, cls).
;; Fails: 0
;; ============================================================================
CMB_CALL  equ 8
CMB_CLS   equ 16
CMB_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
global classmethod_bind
DEF_FUNC classmethod_bind, CMB_FRAME
    mov [rbp - CMB_CALL], rdi
    mov [rbp - CMB_CLS], rsi
    V_TEST_PTR rdi, rax
    ja .cmb_method
    test rdi, rdi
    jz .cmb_method
    mov rcx, [rdi + PyObject.ob_type]
    extern property_type
    lea rdx, [rel property_type]
    cmp rcx, rdx
    je .cmb_property
    extern getset_descr_type
    lea rdx, [rel getset_descr_type]
    cmp rcx, rdx
    je .cmb_getset
    extern member_descr_type
    lea rdx, [rel member_descr_type]
    cmp rcx, rdx
    je .cmb_member
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE | TYPE_FLAG_DESCRIPTOR
    jz .cmb_method
    push rcx
    sub rsp, 8
    mov rdi, rcx
    CSTRING rsi, "__get__"
    extern dunder_exists
    call dunder_exists
    add rsp, 8
    pop rcx
    test eax, eax
    jz .cmb_method
    mov rdi, [rbp - CMB_CALL]
    mov rsi, [rbp - CMB_CLS]
    mov rdx, [rsi + PyObject.ob_type]
    CSTRING rcx, "__get__"
    extern dunder_call_3
    call dunder_call_3          ; err: 0 returned directly to caller
    leave
    ret

.cmb_property:
    extern property_descr_get
    call property_descr_get     ; err: 0 returned directly to caller
    leave
    ret
.cmb_getset:
    extern getset_descr_get
    call getset_descr_get       ; err: 0 returned directly to caller
    leave
    ret
.cmb_member:
    extern member_descr_get
    call member_descr_get       ; err: 0 returned directly to caller
    leave
    ret

.cmb_method:
    mov rdi, [rbp - CMB_CALL]
    mov rsi, [rbp - CMB_CLS]
    call method_new
    leave
    ret
END_FUNC classmethod_bind

;; ============================================================================
;; property_tp_descr_get(rdi = prop, rsi = obj_or_0, rdx = owner) -> rax Value|0
;; Fails: 0
;; ============================================================================
global property_tp_descr_get
DEF_FUNC_BARE property_tp_descr_get
    test rsi, rsi
    jz .ptdg_self
    extern property_descr_get
    jmp property_descr_get
.ptdg_self:
    mov rax, rdi
    INCREF rax
    ret
END_FUNC property_tp_descr_get

;; ============================================================================
;; getset_tp_descr_get(rdi = gs, rsi = obj_or_0, rdx = owner) -> rax Value|0
;; Fails: 0
;; ============================================================================
global getset_tp_descr_get
DEF_FUNC_BARE getset_tp_descr_get
    test rsi, rsi
    jz .gtdg_self
    extern getset_descr_get
    jmp getset_descr_get
.gtdg_self:
    mov rax, rdi
    INCREF rax
    ret
END_FUNC getset_tp_descr_get

;; ============================================================================
;; member_tp_descr_get(rdi = md, rsi = obj_or_0, rdx = owner) -> rax Value|0
;; Fails: 0
;; ============================================================================
global member_tp_descr_get
DEF_FUNC_BARE member_tp_descr_get
    test rsi, rsi
    jz .mtdg_self
    extern member_descr_get
    jmp member_descr_get
.mtdg_self:
    mov rax, rdi
    INCREF rax
    ret
END_FUNC member_tp_descr_get

;; ============================================================================
;; staticmethod_tp_descr_get(rdi = sm, rsi = obj_or_0, rdx = owner) -> rax Value|0
;; Fails: 0
;; ============================================================================
global staticmethod_tp_descr_get
DEF_FUNC staticmethod_tp_descr_get
    mov rax, [rdi + PyStaticMethodObject.sm_callable]
    test rax, rax
    jz .smtdg_uninit
    INCREF_V rax, rcx
    leave
    ret
.smtdg_uninit:
    extern exc_RuntimeError_type
    SET_EXC exc_RuntimeError_type, "uninitialized staticmethod object"
    xor eax, eax
    leave
    ret
END_FUNC staticmethod_tp_descr_get

;; ============================================================================
;; classmethod_tp_descr_get(rdi = cm, rsi = obj_or_0, rdx = owner) -> rax Value|0
;; Fails: 0
;; ============================================================================
CMTDG_CALL  equ 8
CMTDG_FRAME equ 16              ; + 0 pushes = 16, 16-aligned
global classmethod_tp_descr_get
DEF_FUNC classmethod_tp_descr_get, CMTDG_FRAME
    mov rax, [rdi + PyClassMethodObject.cm_callable]
    test rax, rax
    jz .cmtdg_uninit
    mov [rbp - CMTDG_CALL], rax
    test rdx, rdx
    jnz .cmtdg_bind
    test rsi, rsi
    jz .cmtdg_none_none
    mov rdi, rsi
    extern value_type
    call value_type
    mov rdx, rax
    test rdx, rdx
    jz .cmtdg_none_none
.cmtdg_bind:
    mov rdi, [rbp - CMTDG_CALL]
    mov rsi, rdx
    call classmethod_bind       ; err: 0 returned directly to caller
    leave
    ret
.cmtdg_uninit:
    extern exc_RuntimeError_type
    SET_EXC exc_RuntimeError_type, "uninitialized classmethod object"
    xor eax, eax
    leave
    ret
.cmtdg_none_none:
    extern exc_TypeError_type
    SET_EXC exc_TypeError_type, "__get__(None, None) is invalid"
    xor eax, eax
    leave
    ret
END_FUNC classmethod_tp_descr_get
