; modules/pickle.asm - Native `_pickle` module
;
; Exposes PickleBuffer (from picklebuf.asm), PickleError/PicklingError/
; UnpicklingError exception classes, immutable GC-tracked basetypes Pickler
; and Unpickler with method_descriptors and getset_descriptors, and module
; functions dump/dumps/load/loads.  Protocol 0-5 opcode serialization and
; deserialization are lazily delegated to lib/_pickle_bridge.py so importing
; _pickle during stdlib/pickle.py startup never triggers a circular import.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern add_new_staticmethod
extern builtin_func_new
extern type_call
extern dict_add_builtin_func
extern dict_get
extern dict_new
extern dict_set_str
extern exc_Exception_type
extern exc_TypeError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern gc_visit_inst_dict
extern getset_descr_new
extern import_module
extern instance_getattr
extern instance_setattr
extern module_new
extern obj_call_n
extern obj_decref
extern picklebuf_init_type
extern picklebuf_type
extern set_exception
extern str_from_cstr_heap
extern tuple_new
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type

; Shared instance layout for PyPicklerObject and PyUnpicklerObject (48 bytes):
;   +0..23 : OB_HEAD (24 bytes)
;   +24    : pk_impl (owned Value, or 0 if __init__ has not run)
;   +32    : pk_dt (owned dispatch_table Value on Pickler, or 0 if unset)
;   +40    : pk_dict (owned PyDictObject* or 0; tp_dictoffset = 40)
; Subclass __slots__ live past PK_OBJ_SIZE and are traversed/cleared generically.
PK_IMPL     equ 24
PK_DT       equ 32
PK_DICT     equ 40
PK_OBJ_SIZE equ 48

section .text

;; ============================================================================
;; pickle_bridge_get(rdi = attr_cstr) -> rax = owned callable Value or 0
;; Lazily imports _pickle_bridge and fetches `attr_cstr` from its module dict.
;; Preserves nothing in kw_names_pending: callers that forward kwargs must
;; save/zero kw_names_pending before calling and restore it afterward.
;; Fails: 0
;; ============================================================================
PBG_ATTR  equ 8
PBG_KEY   equ 16
PBG_MOD   equ 24
PBG_VAL   equ 32
PBG_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pickle_bridge_get, PBG_FRAME
    mov [rbp - PBG_ATTR], rdi
    lea rdi, [rel pk_bridge_modname]
    call str_from_cstr_heap
    mov [rbp - PBG_KEY], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call import_module          ; err: 0 checked below after releasing key
    mov [rbp - PBG_MOD], rax
    mov rdi, [rbp - PBG_KEY]
    call obj_decref
    mov rax, [rbp - PBG_MOD]
    test rax, rax
    jz .pbg_fail

    mov rdi, [rbp - PBG_ATTR]
    call str_from_cstr_heap
    mov [rbp - PBG_KEY], rax
    mov rdi, [rbp - PBG_MOD]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get               ; err: 0 checked below after cleanup
    mov [rbp - PBG_VAL], rax
    mov rdi, [rbp - PBG_KEY]
    call obj_decref
    mov rdi, [rbp - PBG_MOD]
    call obj_decref
    mov rax, [rbp - PBG_VAL]
    test rax, rax
    jz .pbg_missing
    leave
    ret
.pbg_missing:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pbg_fail
    SET_EXC exc_TypeError_type, "_pickle bridge attribute missing"
.pbg_fail:
    RET_NULL
    leave
    ret
END_FUNC pickle_bridge_get

;; ============================================================================
;; pickle_call_bridge_kw(rdi = attr_cstr, rsi = args, rdx = nargs)
;;   -> rax = owned Value or 0
;; Forwards (args, nargs) and any pending keyword names to `_pickle_bridge.<attr>`.
;; Fails: 0
;; ============================================================================
PCK_ARGS  equ 8
PCK_NARGS equ 16
PCK_KW    equ 24
PCK_FN    equ 32
PCK_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pickle_call_bridge_kw, PCK_FRAME
    mov [rbp - PCK_ARGS], rsi
    mov [rbp - PCK_NARGS], rdx
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - PCK_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    call pickle_bridge_get
    ERR_NULL .pck_fail
    mov [rbp - PCK_FN], rax

    mov rcx, [rbp - PCK_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    mov rdi, rax
    mov rsi, [rbp - PCK_ARGS]
    mov rdx, [rbp - PCK_NARGS]
    call obj_call_n             ; err: 0 propagated after releasing fn
    push rax
    sub rsp, 8
    mov rdi, [rbp - PCK_FN]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret
.pck_fail:
    RET_NULL
    leave
    ret
END_FUNC pickle_call_bridge_kw

;; ============================================================================
;; pickle_call_bridge_n(rdi = attr_cstr, rsi = args, rdx = nargs)
;;   -> rax = owned Value or 0 (no keywords)
;; Fails: 0
;; ============================================================================
PCN_ARGS  equ 8
PCN_NARGS equ 16
PCN_FN    equ 24
PCN_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pickle_call_bridge_n, PCN_FRAME
    mov [rbp - PCN_ARGS], rsi
    mov [rbp - PCN_NARGS], rdx
    call pickle_bridge_get
    ERR_NULL .pcn_fail
    mov [rbp - PCN_FN], rax
    mov rdi, rax
    mov rsi, [rbp - PCN_ARGS]
    mov rdx, [rbp - PCN_NARGS]
    call obj_call_n             ; err: 0 propagated after releasing fn
    push rax
    sub rsp, 8
    mov rdi, [rbp - PCN_FN]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret
.pcn_fail:
    RET_NULL
    leave
    ret
END_FUNC pickle_call_bridge_n

;; ============================================================================
;; pk_clear_fields(rdi = PyPicklerObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL pk_clear_fields, 8       ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov rdi, [rbx + PK_IMPL]
    mov qword [rbx + PK_IMPL], 0
    XDECREF_V rdi, rcx

    mov rdi, [rbx + PK_DT]
    mov qword [rbx + PK_DT], 0
    XDECREF_V rdi, rcx

    mov rdi, [rbx + PK_DICT]
    mov qword [rbx + PK_DICT], 0
    test rdi, rdi
    jz .pkcf_tail
    call obj_decref

.pkcf_tail:
    mov rax, [rbx + PyObject.ob_type]
    mov r12, [rax + PyTypeObject.tp_basicsize]
    mov r13, PK_OBJ_SIZE
.pkcf_loop:
    cmp r13, r12
    jae .pkcf_done
    mov rdi, [rbx + r13]
    mov qword [rbx + r13], 0
    XDECREF_V rdi, rcx
    add r13, 8
    jmp .pkcf_loop
.pkcf_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_clear_fields

;; pk_clear_slot(rdi = PyPicklerObject*) -> int (0)
DEF_FUNC_LOCAL pk_clear_slot
    call pk_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC pk_clear_slot

;; pk_dealloc(rdi = PyPicklerObject*) -> void
DEF_FUNC_LOCAL pk_dealloc, 0            ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call pk_clear_fields
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .pkd_done
    mov rdi, r12
    call obj_decref
.pkd_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_dealloc

;; pk_traverse(rdi = self) -> void (GC visitor callback in r14)
DEF_FUNC_LOCAL pk_traverse, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov rdi, [rbx + PK_IMPL]
    VISIT_V rdi, rax
    mov rdi, [rbx + PK_DT]
    VISIT_V rdi, rax
    mov rdi, [rbx + PK_DICT]
    call gc_visit_inst_dict

    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .pkt_tail
    VISIT_PTR rax
.pkt_tail:
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PK_OBJ_SIZE
.pkt_loop:
    cmp r13, r12
    jae .pkt_done
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    add r13, 8
    jmp .pkt_loop
.pkt_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_traverse

;; pk_alloc_common(rdi = cls, rsi = base_type) -> instance or 0
;; Fails: 0
PKA_CLS   equ 8
PKA_SZ    equ 16
PKA_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
DEF_FUNC_LOCAL pk_alloc_common, PKA_FRAME
    push rbx
    mov [rbp - PKA_CLS], rdi
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .pka_bad_cls
    cmp rdi, rsi
    je .pka_ok
    call type_is_subtype
    test eax, eax
    jz .pka_bad_cls
.pka_ok:
    mov rsi, [rbp - PKA_CLS]
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    cmp rdi, PK_OBJ_SIZE
    jae .pka_sz_ok
    mov edi, PK_OBJ_SIZE
.pka_sz_ok:
    mov [rbp - PKA_SZ], rdi
    call gc_alloc
    mov rbx, rax
    mov qword [rbx + PK_IMPL], 0
    mov qword [rbx + PK_DT], 0
    mov qword [rbx + PK_DICT], 0
    mov rdx, PK_OBJ_SIZE
    mov rcx, [rbp - PKA_SZ]
.pka_zloop:
    cmp rdx, rcx
    jae .pka_zdone
    mov qword [rbx + rdx], 0
    add rdx, 8
    jmp .pka_zloop
.pka_zdone:
    mov rax, [rbp - PKA_CLS]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .pka_track
    INCREF rax
.pka_track:
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
.pka_bad_cls:
    SET_EXC exc_TypeError_type, "__new__(X): X is not a subtype"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_alloc_common

;; ============================================================================
;; Pickler / Unpickler __new__ staticmethods and methods
;; ============================================================================
;; pickler_method_new(rdi = args, rsi = nargs) -> PyPicklerObject* or 0
;; Fails: 0
DEF_FUNC_LOCAL pickler_method_new
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp rsi, 1
    jb .pdn_arity
    mov rdi, [rdi]              ; cls
    V_TEST_PTR rdi, rax
    ja .pdn_not_type
    lea rsi, [rel pickler_type]
    call pk_alloc_common        ; err: 0 propagated directly
    leave
    ret
.pdn_arity:
    SET_EXC exc_TypeError_type, "Pickler.__new__(): not enough arguments"
    jmp .pdn_fail
.pdn_not_type:
    SET_EXC exc_TypeError_type, "Pickler.__new__(X): X is not a type object"
.pdn_fail:
    RET_NULL
    leave
    ret
END_FUNC pickler_method_new

;; unpickler_method_new(rdi = args, rsi = nargs) -> PyUnpicklerObject* or 0
;; Fails: 0
DEF_FUNC_LOCAL unpickler_method_new
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp rsi, 1
    jb .udn_arity
    mov rdi, [rdi]              ; cls
    V_TEST_PTR rdi, rax
    ja .udn_not_type
    lea rsi, [rel unpickler_type]
    call pk_alloc_common        ; err: 0 propagated directly
    leave
    ret
.udn_arity:
    SET_EXC exc_TypeError_type, "Unpickler.__new__(): not enough arguments"
    jmp .udn_fail
.udn_not_type:
    SET_EXC exc_TypeError_type, "Unpickler.__new__(X): X is not a type object"
.udn_fail:
    RET_NULL
    leave
    ret
END_FUNC unpickler_method_new

;; pickler_method_init(rdi = args, rsi = nargs) -> None or 0
;; Fails: 0
PMI_SELF  equ 8
PMI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pickler_method_init, PMI_FRAME
    cmp rsi, 1
    jb .pmi_arity
    mov rax, [rdi]
    mov [rbp - PMI_SELF], rax
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel pk_bf_pickler_init]
    call pickle_call_bridge_kw
    ERR_NULL .pmi_fail
    mov rcx, [rbp - PMI_SELF]
    mov rdi, [rcx + PK_IMPL]
    mov [rcx + PK_IMPL], rax
    XDECREF_V rdi, rdx
    ; Sync dispatch_table if subclass assigned self.dispatch_table before super().__init__()
    mov rcx, [rbp - PMI_SELF]
    mov rdx, [rcx + PK_DT]
    test rdx, rdx
    jz .pmi_ret_none
    sub rsp, 16
    mov rax, [rcx + PK_IMPL]
    mov [rsp], rax
    mov [rsp + 8], rdx
    lea rdi, [rel pk_bf_p_set_dt]
    mov rsi, rsp
    mov edx, 2
    call pickle_call_bridge_n
    add rsp, 16
    ERR_NULL .pmi_fail
    DECREF_V rax, rcx
.pmi_ret_none:
    RET_NONE
    leave
    ret
.pmi_arity:
    SET_EXC exc_TypeError_type, "Pickler.__init__() requires self"
.pmi_fail:
    RET_NULL
    leave
    ret
END_FUNC pickler_method_init

;; unpickler_method_init(rdi = args, rsi = nargs) -> None or 0
;; Fails: 0
DEF_FUNC_LOCAL unpickler_method_init, PMI_FRAME
    cmp rsi, 1
    jb .umi_arity
    mov rax, [rdi]
    mov [rbp - PMI_SELF], rax
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel pk_bf_unpickler_init]
    call pickle_call_bridge_kw
    ERR_NULL .umi_fail
    mov rcx, [rbp - PMI_SELF]
    mov rdi, [rcx + PK_IMPL]
    mov [rcx + PK_IMPL], rax
    XDECREF_V rdi, rdx
    RET_NONE
    leave
    ret
.umi_arity:
    SET_EXC exc_TypeError_type, "Unpickler.__init__() requires self"
.umi_fail:
    RET_NULL
    leave
    ret
END_FUNC unpickler_method_init

;; pickler_method_dump(rdi = args, rsi = nargs) -> None or 0
;; Pickler.dump(self, obj, /)
;; Fails: 0
PMD_A0    equ 24                ; 3-element argv [owner, impl, obj] at [rbp-24..rbp-8]
PMD_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pickler_method_dump, PMD_FRAME
    NO_KEYWORDS_RET "dump() takes no keyword arguments", .pmd_fail
    cmp rsi, 2
    jne .pmd_arity
    mov rax, [rdi]              ; self
    mov rcx, [rax + PK_IMPL]
    test rcx, rcx
    jz .pmd_uninit
    mov [rbp - PMD_A0], rax
    mov [rbp - PMD_A0 + 8], rcx
    mov rdx, [rdi + ARG1]          ; obj
    mov [rbp - PMD_A0 + 16], rdx
    lea rdi, [rel pk_bf_pickler_dump]
    lea rsi, [rbp - PMD_A0]
    mov edx, 3
    call pickle_call_bridge_n   ; err: 0 propagated directly
    leave
    ret
.pmd_uninit:
    mov rdi, [rel pickling_err_type]
    CSTRING rsi, "Pickler.__init__() was not called by _pickle.Pickler.__init__()"
    call set_exception
    jmp .pmd_fail
.pmd_arity:
    SET_EXC exc_TypeError_type, "dump() takes exactly one argument"
.pmd_fail:
    RET_NULL
    leave
    ret
END_FUNC pickler_method_dump

;; pickler_method_clear_memo(rdi = args, rsi = nargs) -> None or 0
;; Fails: 0
PMC_A0    equ 8
PMC_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pickler_method_clear_memo, PMC_FRAME
    NO_KEYWORDS_RET "clear_memo() takes no keyword arguments", .pmc_fail
    cmp rsi, 1
    jne .pmc_arity
    mov rax, [rdi]
    mov rcx, [rax + PK_IMPL]
    test rcx, rcx
    jz .pmc_none
    mov [rbp - PMC_A0], rcx
    lea rdi, [rel pk_bf_pickler_clear_memo]
    lea rsi, [rbp - PMC_A0]
    mov edx, 1
    call pickle_call_bridge_n   ; err: 0 propagated directly
    leave
    ret
.pmc_none:
    RET_NONE
    leave
    ret
.pmc_arity:
    SET_EXC exc_TypeError_type, "clear_memo() takes no arguments"
.pmc_fail:
    RET_NULL
    leave
    ret
END_FUNC pickler_method_clear_memo

;; pk_method_sizeof(rdi = args, rsi = nargs) -> int Value or 0
;; Shared __sizeof__ for Pickler and Unpickler.
;; Fails: 0
DEF_FUNC_LOCAL pk_method_sizeof
    NO_KEYWORDS_RET "__sizeof__() takes no keyword arguments", .pks_fail
    cmp rsi, 1
    jne .pks_arity
    mov rax, [rdi]
    mov rax, [rax + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_basicsize]
    V_PACK_I64 rax, rcx
    leave
    ret
.pks_arity:
    SET_EXC exc_TypeError_type, "__sizeof__() takes no arguments"
.pks_fail:
    RET_NULL
    leave
    ret
END_FUNC pk_method_sizeof

;; unpickler_method_load(rdi = args, rsi = nargs) -> Value or 0
;; Unpickler.load(self, /)
;; Fails: 0
UML_A0    equ 16                ; 2-element argv [owner, impl]
UML_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL unpickler_method_load, UML_FRAME
    NO_KEYWORDS_RET "load() takes no keyword arguments", .uml_fail
    cmp rsi, 1
    jne .uml_arity
    mov rax, [rdi]              ; self
    mov rcx, [rax + PK_IMPL]
    test rcx, rcx
    jz .uml_uninit
    mov [rbp - UML_A0], rax
    mov [rbp - UML_A0 + 8], rcx
    lea rdi, [rel pk_bf_unpickler_load]
    lea rsi, [rbp - UML_A0]
    mov edx, 2
    call pickle_call_bridge_n   ; err: 0 propagated directly
    leave
    ret
.uml_uninit:
    mov rdi, [rel unpickling_err_type]
    CSTRING rsi, "Unpickler.__init__() was not called by _pickle.Unpickler.__init__()"
    call set_exception
    jmp .uml_fail
.uml_arity:
    SET_EXC exc_TypeError_type, "load() takes no arguments"
.uml_fail:
    RET_NULL
    leave
    ret
END_FUNC unpickler_method_load

;; unpickler_method_find_class(rdi = args, rsi = nargs) -> Value or 0
;; Unpickler.find_class(self, module_name, global_name, /)
;; Works even on an uninitialized Unpickler (passing None for impl).
;; Fails: 0
UMF_A0    equ 24                ; 3-element argv [impl_or_None, mod, name]
UMF_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL unpickler_method_find_class, UMF_FRAME
    NO_KEYWORDS_RET "find_class() takes no keyword arguments", .umf_fail
    cmp rsi, 3
    jne .umf_arity
    mov rax, [rdi]              ; self
    mov rcx, [rax + PK_IMPL]
    test rcx, rcx
    jnz .umf_have_impl
    LOAD_NONE rcx
.umf_have_impl:
    mov [rbp - UMF_A0], rcx
    mov rdx, [rdi + ARG1]
    mov [rbp - UMF_A0 + 8], rdx
    mov rdx, [rdi + ARG2]
    mov [rbp - UMF_A0 + 16], rdx
    lea rdi, [rel pk_bf_unpickler_find_class]
    lea rsi, [rbp - UMF_A0]
    mov edx, 3
    call pickle_call_bridge_n   ; err: 0 propagated directly
    leave
    ret
.umf_arity:
    SET_EXC exc_TypeError_type, "find_class() takes exactly 2 arguments"
.umf_fail:
    RET_NULL
    leave
    ret
END_FUNC unpickler_method_find_class

;; ============================================================================
;; Getset descriptor helpers for Pickler and Unpickler
;; ============================================================================
;; pk_get_bridge(rdi = self, rsi = bridge_fn_cstr) -> Value or 0
;; Fails: 0
PGB_A0    equ 8
PGB_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_get_bridge, PGB_FRAME
    mov rcx, [rdi + PK_IMPL]
    test rcx, rcx
    jnz .pgb_have
    LOAD_NONE rcx
.pgb_have:
    mov [rbp - PGB_A0], rcx
    mov rdi, rsi
    lea rsi, [rbp - PGB_A0]
    mov edx, 1
    call pickle_call_bridge_n   ; err: 0 propagated directly
    leave
    ret
END_FUNC pk_get_bridge

;; pk_set_bridge(rdi = self, rsi = val_or_0, rdx = set_fn_cstr, rcx = del_fn_cstr_or_0)
;;   -> rax = 0 ok, -1 error
;; Fails: -1
PSB_A0    equ 16                ; [impl_or_None, val]
PSB_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_set_bridge, PSB_FRAME
    mov r8, [rdi + PK_IMPL]
    test r8, r8
    jnz .psb_have_impl
    LOAD_NONE r8
.psb_have_impl:
    mov [rbp - PSB_A0], r8
    test rsi, rsi
    jz .psb_delete
    mov [rbp - PSB_A0 + 8], rsi
    mov rdi, rdx
    lea rsi, [rbp - PSB_A0]
    mov edx, 2
    call pickle_call_bridge_n
    ERR_NULL .psb_fail
    DECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.psb_delete:
    test rcx, rcx
    jz .psb_no_del
    mov rdi, rcx
    lea rsi, [rbp - PSB_A0]
    mov edx, 1
    call pickle_call_bridge_n
    ERR_NULL .psb_fail
    DECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.psb_no_del:
    SET_EXC exc_TypeError_type, "attribute deletion is not supported"
.psb_fail:
    mov rax, -1
    leave
    ret
END_FUNC pk_set_bridge

%macro PK_GETSET_GET 2          ; %1 = func name, %2 = bridge cstr label
DEF_FUNC_BARE_LOCAL %1
    lea rsi, [rel %2]
    jmp pk_get_bridge
END_FUNC %1
%endmacro

%macro PK_GETSET_SET 3          ; %1 = func name, %2 = set cstr, %3 = del cstr or 0
DEF_FUNC_BARE_LOCAL %1
    lea rdx, [rel %2]
%ifidn %3, 0
    xor ecx, ecx
%else
    lea rcx, [rel %3]
%endif
    jmp pk_set_bridge
END_FUNC %1
%endmacro

PK_GETSET_GET pickler_get_memo,           pk_bf_p_get_memo
PK_GETSET_SET pickler_set_memo,           pk_bf_p_set_memo, 0
PK_GETSET_GET pickler_get_fast,           pk_bf_p_get_fast
PK_GETSET_SET pickler_set_fast,           pk_bf_p_set_fast, 0
PK_GETSET_GET pickler_get_bin,            pk_bf_p_get_bin
;; pickler_get_dispatch_table(rdi = self) -> Value or 0
;; Fails: 0
DEF_FUNC_LOCAL pickler_get_dispatch_table
    mov rax, [rdi + PK_DT]
    test rax, rax
    jz .pgdt_miss
    INCREF_V rax, rcx
    leave
    ret
.pgdt_miss:
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "'_pickle.Pickler' object has no attribute 'dispatch_table'"
    RET_NULL
    leave
    ret
END_FUNC pickler_get_dispatch_table

;; pickler_set_dispatch_table(rdi = self, rsi = val_or_0) -> 0 ok, -1 err
;; Supports assignment both before and after Pickler.__init__().
;; Fails: -1
PSDT_SELF equ 8
PSDT_A0   equ 24                ; [impl, val]
PSDT_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pickler_set_dispatch_table, PSDT_FRAME
    mov [rbp - PSDT_SELF], rdi
    test rsi, rsi
    jz .psdt_del
    INCREF_V rsi, rcx
    mov rax, [rdi + PK_DT]
    mov [rdi + PK_DT], rsi
    XDECREF_V rax, rcx
    mov rdi, [rbp - PSDT_SELF]
    mov rcx, [rdi + PK_IMPL]
    test rcx, rcx
    jz .psdt_ok
    mov [rbp - PSDT_A0], rcx
    mov rax, [rdi + PK_DT]
    mov [rbp - PSDT_A0 + 8], rax
    lea rdi, [rel pk_bf_p_set_dt]
    lea rsi, [rbp - PSDT_A0]
    mov edx, 2
    call pickle_call_bridge_n
    ERR_NULL .psdt_fail
    DECREF_V rax, rcx
.psdt_ok:
    xor eax, eax
    leave
    ret
.psdt_del:
    mov rax, [rdi + PK_DT]
    test rax, rax
    jz .psdt_del_miss
    mov qword [rdi + PK_DT], 0
    DECREF_V rax, rcx
    mov rdi, [rbp - PSDT_SELF]
    mov rcx, [rdi + PK_IMPL]
    test rcx, rcx
    jz .psdt_ok
    mov [rbp - PSDT_A0], rcx
    lea rdi, [rel pk_bf_p_del_dt]
    lea rsi, [rbp - PSDT_A0]
    mov edx, 1
    call pickle_call_bridge_n
    ERR_NULL .psdt_fail
    DECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.psdt_del_miss:
    SET_EXC exc_AttributeError_type, "dispatch_table"
.psdt_fail:
    mov rax, -1
    leave
    ret
END_FUNC pickler_set_dispatch_table

PK_GETSET_GET pickler_get_persistent_id,  pk_bf_p_get_pid
PK_GETSET_SET pickler_set_persistent_id,  pk_bf_p_set_pid, 0

PK_GETSET_GET unpickler_get_memo,            pk_bf_u_get_memo
PK_GETSET_SET unpickler_set_memo,            pk_bf_u_set_memo, 0
PK_GETSET_GET unpickler_get_persistent_load, pk_bf_u_get_pload
PK_GETSET_SET unpickler_set_persistent_load, pk_bf_u_set_pload, 0

;; ============================================================================
;; Module-level functions: dump, dumps, load, loads
;; ============================================================================
%macro PK_MOD_FUNC 2            ; %1 = func name, %2 = bridge cstr label
DEF_FUNC_LOCAL %1
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel %2]
    call pickle_call_bridge_kw  ; err: 0 propagated directly
    leave
    ret
END_FUNC %1
%endmacro

PK_MOD_FUNC pickle_fn_dump,  pk_bf_dump
PK_MOD_FUNC pickle_fn_dumps, pk_bf_dumps
PK_MOD_FUNC pickle_fn_load,  pk_bf_load
PK_MOD_FUNC pickle_fn_loads, pk_bf_loads

;; ============================================================================
;; Helper: pk_make_exc_type(rdi = name_cstr, rsi = base_type) -> PyTypeObject* or 0
;; Creates an exception subclass with __module__ = "_pickle".
;; Fails: 0
;; ============================================================================
PME_BASE  equ 8
PME_NAME  equ 16
PME_BASES equ 24
PME_NS    equ 32
PME_KEY   equ 40
PME_VAL   equ 48
PME_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL pk_make_exc_type, PME_FRAME
    mov [rbp - PME_BASE], rsi
    call str_from_cstr_heap
    mov [rbp - PME_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - PME_BASES], rax
    mov rcx, [rbp - PME_BASE]
    INCREF rcx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    call dict_new
    mov [rbp - PME_NS], rax

    lea rdi, [rel pk_s_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - PME_KEY], rax
    lea rdi, [rel pk_mod_name]
    call str_from_cstr_heap
    mov [rbp - PME_VAL], rax
    mov rdi, [rbp - PME_NS]
    mov rsi, [rbp - PME_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - PME_KEY]
    call obj_decref
    mov rdi, [rbp - PME_VAL]
    call obj_decref

    lea rdi, [rel pk_s_dunder_qname]
    call str_from_cstr_heap
    mov [rbp - PME_KEY], rax
    mov rdi, [rbp - PME_NS]
    mov rsi, rax
    mov rdx, [rbp - PME_NAME]
    call dict_set_str
    mov rdi, [rbp - PME_KEY]
    call obj_decref

    mov rdi, [rbp - PME_NAME]
    mov rsi, [rbp - PME_BASES]
    mov rdx, [rbp - PME_NS]
    call type_from_parts        ; err: 0 propagated after cleanup
    push rax
    sub rsp, 8
    mov rdi, [rbp - PME_NAME]
    call obj_decref
    mov rdi, [rbp - PME_BASES]
    call obj_decref
    ; PME_NS ownership was consumed by type_from_parts.
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC pk_make_exc_type

;; ============================================================================
;; Helper: pk_add_getset(rdi = dict, rsi = name_cstr, rdx = getter,
;;                       rcx = setter_or_0, r8 = owner_type) -> void
;; ============================================================================
PAG_DICT  equ 8
PAG_GET   equ 16
PAG_SET   equ 24
PAG_OWN   equ 32
PAG_KEY   equ 40
PAG_VAL   equ 48
PAG_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL pk_add_getset, PAG_FRAME
    mov [rbp - PAG_DICT], rdi
    mov [rbp - PAG_GET], rdx
    mov [rbp - PAG_SET], rcx
    mov [rbp - PAG_OWN], r8
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - PAG_KEY], rax
    mov rdi, [rbp - PAG_GET]
    mov rsi, [rbp - PAG_SET]
    mov rdx, rax
    call getset_descr_new
    mov [rbp - PAG_VAL], rax
    mov rcx, [rbp - PAG_OWN]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, [rbp - PAG_DICT]
    mov rsi, [rbp - PAG_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - PAG_KEY]
    call obj_decref
    mov rdi, [rbp - PAG_VAL]
    call obj_decref
    leave
    ret
END_FUNC pk_add_getset

;; ============================================================================
;; Helper: pk_add_kw_func(rdi = dict, rsi = name_cstr, rdx = fn) -> void
;; Registers a builtin_func with BF_KWARGS enabled.
;; ============================================================================
PKF_DICT  equ 8
PKF_NAME  equ 16
PKF_FN    equ 24
PKF_KEY   equ 32
PKF_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_add_kw_func, PKF_FRAME
    mov [rbp - PKF_DICT], rdi
    mov [rbp - PKF_NAME], rsi
    mov rdi, rdx
    call builtin_func_new
    or qword [rax + PyBuiltinObject.func_flags], BF_KWARGS
    mov [rbp - PKF_FN], rax
    mov rdi, [rbp - PKF_NAME]
    call str_from_cstr_heap
    mov [rbp - PKF_KEY], rax
    mov rdi, [rbp - PKF_DICT]
    mov rsi, rax
    mov rdx, [rbp - PKF_FN]
    call dict_set_str
    mov rdi, [rbp - PKF_FN]
    call obj_decref
    mov rdi, [rbp - PKF_KEY]
    call obj_decref
    leave
    ret
END_FUNC pk_add_kw_func

;; ============================================================================
;; Helper: pk_set_attr(rdi = dict, rsi = name_cstr, rdx = obj) -> void
;; ============================================================================
PSA_DICT  equ 8
PSA_OBJ   equ 16
PSA_KEY   equ 24
PSA_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_set_attr, PSA_FRAME
    mov [rbp - PSA_DICT], rdi
    mov [rbp - PSA_OBJ], rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - PSA_KEY], rax
    mov rdi, [rbp - PSA_DICT]
    mov rsi, rax
    mov rdx, [rbp - PSA_OBJ]
    call dict_set_str
    mov rdi, [rbp - PSA_KEY]
    call obj_decref
    leave
    ret
END_FUNC pk_set_attr

;; ============================================================================
;; pickle_module_create() -> PyModuleObject* or 0
;; Idempotent across import_fresh_module() reloads.
;; Fails: 0
;; ============================================================================
PKM_DICT  equ 8
PKM_NAME  equ 16
PKM_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global pickle_module_create
DEF_FUNC pickle_module_create, PKM_FRAME
    push rbx

    ; 1. Initialize PickleBuffer type once
    call picklebuf_init_type

    ; 2. Create exception hierarchy once: PickleError -> PicklingError / UnpicklingError
    cmp qword [rel pickle_err_type], 0
    jne .pm_exc_ready
    lea rdi, [rel pk_n_PickleError]
    lea rsi, [rel exc_Exception_type]
    call pk_make_exc_type
    ERR_NULL .pm_fail
    mov [rel pickle_err_type], rax

    lea rdi, [rel pk_n_PicklingError]
    mov rsi, rax
    call pk_make_exc_type
    ERR_NULL .pm_fail
    mov [rel pickling_err_type], rax

    lea rdi, [rel pk_n_UnpicklingError]
    mov rsi, [rel pickle_err_type]
    call pk_make_exc_type
    ERR_NULL .pm_fail
    mov [rel unpickling_err_type], rax
.pm_exc_ready:

    ; 3. Initialize Pickler type dict once
    lea rax, [rel pickler_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .pm_pickler_ready
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel pickler_method_new]
    call add_new_staticmethod

    mov rdi, rbx
    lea rsi, [rel pk_n_init]
    lea rdx, [rel pickler_method_init]
    call pk_add_kw_func

    mov rdi, rbx
    lea rsi, [rel pk_n_dump]
    lea rdx, [rel pickler_method_dump]
    call dict_add_builtin_func

    mov rdi, rbx
    lea rsi, [rel pk_n_clear_memo]
    lea rdx, [rel pickler_method_clear_memo]
    call dict_add_builtin_func

    mov rdi, rbx
    lea rsi, [rel pk_n_sizeof]
    lea rdx, [rel pk_method_sizeof]
    call dict_add_builtin_func

    mov rdi, rbx
    lea rsi, [rel pk_n_memo]
    lea rdx, [rel pickler_get_memo]
    lea rcx, [rel pickler_set_memo]
    lea r8, [rel pickler_type]
    call pk_add_getset

    mov rdi, rbx
    lea rsi, [rel pk_n_fast]
    lea rdx, [rel pickler_get_fast]
    lea rcx, [rel pickler_set_fast]
    lea r8, [rel pickler_type]
    call pk_add_getset

    mov rdi, rbx
    lea rsi, [rel pk_n_bin]
    lea rdx, [rel pickler_get_bin]
    xor ecx, ecx
    lea r8, [rel pickler_type]
    call pk_add_getset

    mov rdi, rbx
    lea rsi, [rel pk_n_dispatch_table]
    lea rdx, [rel pickler_get_dispatch_table]
    lea rcx, [rel pickler_set_dispatch_table]
    lea r8, [rel pickler_type]
    call pk_add_getset

    mov rdi, rbx
    lea rsi, [rel pk_n_persistent_id]
    lea rdx, [rel pickler_get_persistent_id]
    lea rcx, [rel pickler_set_persistent_id]
    lea r8, [rel pickler_type]
    call pk_add_getset

    lea rdi, [rel pickler_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
.pm_pickler_ready:

    ; 4. Initialize Unpickler type dict once
    lea rax, [rel unpickler_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .pm_unpickler_ready
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel unpickler_method_new]
    call add_new_staticmethod

    mov rdi, rbx
    lea rsi, [rel pk_n_init]
    lea rdx, [rel unpickler_method_init]
    call pk_add_kw_func

    mov rdi, rbx
    lea rsi, [rel pk_n_load]
    lea rdx, [rel unpickler_method_load]
    call dict_add_builtin_func

    mov rdi, rbx
    lea rsi, [rel pk_n_find_class]
    lea rdx, [rel unpickler_method_find_class]
    call dict_add_builtin_func

    mov rdi, rbx
    lea rsi, [rel pk_n_sizeof]
    lea rdx, [rel pk_method_sizeof]
    call dict_add_builtin_func

    mov rdi, rbx
    lea rsi, [rel pk_n_memo]
    lea rdx, [rel unpickler_get_memo]
    lea rcx, [rel unpickler_set_memo]
    lea r8, [rel unpickler_type]
    call pk_add_getset

    mov rdi, rbx
    lea rsi, [rel pk_n_persistent_load]
    lea rdx, [rel unpickler_get_persistent_load]
    lea rcx, [rel unpickler_set_persistent_load]
    lea r8, [rel unpickler_type]
    call pk_add_getset

    lea rdi, [rel unpickler_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
.pm_unpickler_ready:

    ; 5. Build _pickle module dict
    call dict_new
    mov rbx, rax
    mov [rbp - PKM_DICT], rax

    mov rdi, rbx
    lea rsi, [rel pk_n_PickleBuffer]
    lea rdx, [rel picklebuf_type]
    call pk_set_attr

    mov rdi, rbx
    lea rsi, [rel pk_n_PickleError]
    mov rdx, [rel pickle_err_type]
    call pk_set_attr

    mov rdi, rbx
    lea rsi, [rel pk_n_PicklingError]
    mov rdx, [rel pickling_err_type]
    call pk_set_attr

    mov rdi, rbx
    lea rsi, [rel pk_n_UnpicklingError]
    mov rdx, [rel unpickling_err_type]
    call pk_set_attr

    mov rdi, rbx
    lea rsi, [rel pk_n_Pickler]
    lea rdx, [rel pickler_type]
    call pk_set_attr

    mov rdi, rbx
    lea rsi, [rel pk_n_Unpickler]
    lea rdx, [rel unpickler_type]
    call pk_set_attr

    mov rdi, rbx
    lea rsi, [rel pk_n_dump]
    lea rdx, [rel pickle_fn_dump]
    call pk_add_kw_func

    mov rdi, rbx
    lea rsi, [rel pk_n_dumps]
    lea rdx, [rel pickle_fn_dumps]
    call pk_add_kw_func

    mov rdi, rbx
    lea rsi, [rel pk_n_load]
    lea rdx, [rel pickle_fn_load]
    call pk_add_kw_func

    mov rdi, rbx
    lea rsi, [rel pk_n_loads]
    lea rdx, [rel pickle_fn_loads]
    call pk_add_kw_func

    lea rdi, [rel pk_mod_name]
    call str_from_cstr_heap
    mov [rbp - PKM_NAME], rax
    mov rdi, rax
    mov rsi, [rbp - PKM_DICT]
    call module_new
    mov rbx, rax
    mov rdi, [rbp - PKM_DICT]
    call obj_decref
    mov rdi, [rbp - PKM_NAME]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
.pm_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pickle_module_create

section .rodata
pk_mod_name:         db "_pickle", 0
pk_bridge_modname:   db "_pickle_bridge", 0
pk_s_dunder_mod:     db "__module__", 0
pk_s_dunder_qname:   db "__qualname__", 0

pk_pickler_tp_name:   db "_pickle.Pickler", 0
pk_unpickler_tp_name: db "_pickle.Unpickler", 0

pk_n_PickleBuffer:    db "PickleBuffer", 0
pk_n_PickleError:     db "PickleError", 0
pk_n_PicklingError:   db "PicklingError", 0
pk_n_UnpicklingError: db "UnpicklingError", 0
pk_n_Pickler:         db "Pickler", 0
pk_n_Unpickler:       db "Unpickler", 0
pk_n_init:            db "__init__", 0
pk_n_dump:            db "dump", 0
pk_n_dumps:           db "dumps", 0
pk_n_clear_memo:      db "clear_memo", 0
pk_n_load:            db "load", 0
pk_n_loads:           db "loads", 0
pk_n_find_class:      db "find_class", 0
pk_n_sizeof:          db "__sizeof__", 0
pk_n_memo:            db "memo", 0
pk_n_fast:            db "fast", 0
pk_n_bin:             db "bin", 0
pk_n_dispatch_table:  db "dispatch_table", 0
pk_n_persistent_id:   db "persistent_id", 0
pk_n_persistent_load: db "persistent_load", 0

pk_bf_pickler_init:         db "pickler_init", 0
pk_bf_pickler_dump:         db "pickler_dump", 0
pk_bf_pickler_clear_memo:   db "pickler_clear_memo", 0
pk_bf_p_get_memo:           db "pickler_get_memo", 0
pk_bf_p_set_memo:           db "pickler_set_memo", 0
pk_bf_p_get_fast:           db "pickler_get_fast", 0
pk_bf_p_set_fast:           db "pickler_set_fast", 0
pk_bf_p_get_bin:            db "pickler_get_bin", 0
pk_bf_p_set_dt:             db "pickler_set_dispatch_table", 0
pk_bf_p_del_dt:             db "pickler_del_dispatch_table", 0
pk_bf_p_get_pid:            db "pickler_get_persistent_id", 0
pk_bf_p_set_pid:            db "pickler_set_persistent_id", 0

pk_bf_unpickler_init:       db "unpickler_init", 0
pk_bf_unpickler_load:       db "unpickler_load", 0
pk_bf_unpickler_find_class: db "unpickler_find_class", 0
pk_bf_u_get_memo:           db "unpickler_get_memo", 0
pk_bf_u_set_memo:           db "unpickler_set_memo", 0
pk_bf_u_get_pload:          db "unpickler_get_persistent_load", 0
pk_bf_u_set_pload:          db "unpickler_set_persistent_load", 0

pk_bf_dump:                 db "dump", 0
pk_bf_dumps:                db "dumps", 0
pk_bf_load:                 db "load", 0
pk_bf_loads:                db "loads", 0

section .bss
alignb 8
pickle_err_type:     resq 1
pickling_err_type:   resq 1
unpickling_err_type: resq 1

section .data
align 8
global pickler_type
pickler_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq pk_pickler_tp_name       ; tp_name
    dq PK_OBJ_SIZE              ; tp_basicsize
    dq pk_dealloc               ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq instance_getattr         ; tp_getattr
    dq instance_setattr         ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq type_call                ; tp_new (dispatches __new__ + __init__)
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                        ; tp_bases
    dq pk_traverse              ; tp_traverse
    dq pk_clear_slot            ; tp_clear
    dq PK_DICT                  ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global unpickler_type
unpickler_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq pk_unpickler_tp_name     ; tp_name
    dq PK_OBJ_SIZE              ; tp_basicsize
    dq pk_dealloc               ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq instance_getattr         ; tp_getattr
    dq instance_setattr         ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq type_call                ; tp_new (dispatches __new__ + __init__)
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                        ; tp_bases
    dq pk_traverse              ; tp_traverse
    dq pk_clear_slot            ; tp_clear
    dq PK_DICT                  ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
