; module.asm - Dict-backed attribute namespaces
;
; A module and a SimpleNamespace are the same object with different repr:
; a dict, and getattr/setattr that read and write it by name.
; PyModuleObject: name + dict

%include "macros.inc"
%include "object.inc"
%include "sync.inc"

extern str_intern
extern builtin_func_type
extern dict_get
extern dict_set
extern dict_set_str
extern gc_alloc
extern gc_track
extern gc_dealloc
extern obj_decref
extern set_exception
extern exc_TypeError_type
extern obj_incref
extern str_from_cstr
extern str_type
extern dict_new
extern type_type
extern none_singleton
extern ap_strcmp
extern str_from_cstr_heap
extern obj_call_n
extern exc_AttributeError_type
extern type_is_subtype
extern dir_default

;; ============================================================================
;; module_new(PyObject *name_str, PyObject *dict) -> PyModuleObject*
;; Create a new module with given name and dict
;; If dict is NULL, creates a new empty dict
;;
;; module_new_of takes the target TYPE (for ModuleType subclasses) and
;; ecx = 0 to leave the dict empty until module.__init__ populates it.
;; ============================================================================
DEF_FUNC module_new
    lea rdx, [rel module_type]
    mov ecx, 1
    leave
    jmp module_new_of
END_FUNC module_new

;; ============================================================================
;; module_intern_names(rdi = a module no Python has seen) -> nothing
;;
;; Make every name in its dict the interned string, as CPython's
;; PyDict_SetItemString does.  The code that reads a name holds that string, and
;; the inline caches compare the two by address.
;; ============================================================================
MIN_LEFT  equ 8
MIN_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC module_intern_names, MIN_FRAME
    push rbx
    push r12
    test rdi, rdi
    jz .done
    IS_OBJ_TYPE rdi, module_type
    jne .done
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rax, [rdi + PyDictObject.dk_nentries]
    mov [rbp - MIN_LEFT], rax
    mov rbx, [rdi + PyDictObject.entries]
.next:
    dec qword [rbp - MIN_LEFT]
    js .done
    mov rdi, [rbx + DictEntry.key]
    test rdi, rdi
    jz .skip
    V_TEST_PTR rdi, rax
    ja .skip
    IS_OBJ_TYPE rdi, str_type
    jne .skip
    mov r12, rdi
    call str_intern
    mov [rbx + DictEntry.key], rax
    mov rdi, r12
    call obj_decref
.skip:
    add rbx, DICT_ENTRY_SIZE
    jmp .next
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC module_intern_names

;; ============================================================================
;; module_new_of(rdi = name_str, rsi = dict or NULL, rdx = the type,
;;               ecx = 1 to write __name__ and __doc__) -> PyModuleObject*
;; ============================================================================
MNO_FILL  equ 8
MNO_RES   equ 16            ; the new module
MNO_TMP   equ 24            ; its size, then a key str, across calls
MNO_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
global module_new_of
DEF_FUNC module_new_of, MNO_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - MNO_FILL], rcx

    mov rbx, rdi                ; name_str
    mov r12, rsi                ; dict (or NULL)
    mov r13, rdx                ; the type

    ; Create dict if NULL
    test r12, r12
    jnz .have_dict
    call dict_new
    mov r12, rax
    jmp .alloc
.have_dict:
    ; INCREF the dict (module holds a reference)
    mov rdi, r12
    call obj_incref

.alloc:
    ; Allocate PyModuleObject (GC-tracked).  A subclass is wider, and gc_alloc
    ; does not zero what it hands back, so the tail past the module's own
    ; fields is cleared here -- instance_traverse walks it as Values.
    mov rdi, [r13 + PyTypeObject.tp_basicsize]
    cmp rdi, PyModuleObject_size
    jae .alloc_size_ok
    mov rdi, PyModuleObject_size
.alloc_size_ok:
    mov [rbp - MNO_TMP], rdi
    mov rsi, r13
    call gc_alloc
    ; Every instance holds a reference to its type (matching builtin_sub_alloc
    ; and instance_dealloc); immortal module_type ignores INCREF/DECREF.
    INCREF r13
    mov rcx, [rbp - MNO_TMP]
    ; ob_ref_local=1, ob_type set by gc_alloc
    mov rdx, PyModuleObject_size
.alloc_zero:
    cmp rdx, rcx
    jae .alloc_zeroed
    mov qword [rax + rdx], 0
    add rdx, 8
    jmp .alloc_zero
.alloc_zeroed:

    ; INCREF name
    mov [rbp - MNO_RES], rax
    mov rdi, rbx
    call obj_incref
    mov rax, [rbp - MNO_RES]

    ; Fill module fields
    mov [rax + PyModuleObject.mod_name], rbx
    mov [rax + PyModuleObject.mod_dict], r12
    cmp qword [rbp - MNO_FILL], 0
    je .mn_tracked

    ; __name__ lives in the dict, not only in mod_name: module_getattr looks
    ; nowhere else, so every builtin module answered AttributeError for it --
    ; and reading a module's own __name__ is ordinary code, not introspection.
    ; CPython's module init writes it into the dict for the same reason.
    lea rdi, [rel mod_name_key]
    call str_intern_cstr
    mov [rbp - MNO_TMP], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - MNO_TMP]
    call obj_decref

    ; __doc__ = None when absent (preserving any pre-populated docstring such
    ; as builtins.__doc__).
    lea rdi, [rel mod_doc_key]
    call str_intern_cstr
    mov [rbp - MNO_TMP], rax
    mov rdi, r12
    mov rsi, rax
    extern dict_get_str
    call dict_get_str
    test rax, rax
    jnz .mn_have_doc
    mov rdi, r12
    mov rsi, [rbp - MNO_TMP]
    LOAD_NONE rdx
    call dict_set_str
    jmp .mn_doc_done
.mn_have_doc:
    mov rdi, rax
    DECREF_V rdi, rcx
.mn_doc_done:
    mov rdi, [rbp - MNO_TMP]
    call obj_decref

    ; Stamp __module__ on every module-level builtin function in this dict
    ; that does not already carry one (so time.sleep, math.sin, posix.getpid,
    ; etc. report their owning module and pickle by reference).
    test rbx, rbx
    jz .mn_tracked
    mov rdi, rbx
    call module_public_name
    mov [rbp - MNO_TMP], rax
    mov rdi, r12
    mov rsi, rax
    xor edx, edx
    cmp rax, rbx
    setne dl
    call module_stamp_builtins
    mov rdi, r12
    mov rsi, rbx
    xor edx, edx
    call module_stamp_builtins
    mov rdi, [rbp - MNO_TMP]
    call obj_decref

.mn_tracked:
    mov rdi, [rbp - MNO_RES]
    call gc_track
    mov rax, [rbp - MNO_RES]

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC module_new_of

section .rodata
msb_core0: db "_asyncio_native", 0
msb_public0: db "_asyncio", 0
msb_core1: db "_faulthandler", 0
msb_public1: db "faulthandler", 0
msb_core2: db "_impcore", 0
msb_public2: db "_imp", 0
msb_core3: db "_signalcore", 0
msb_public3: db "_signal", 0
msb_core4: db "_threadcore", 0
msb_public4: db "_thread", 0
msb_own0: db "create_builtin", 0
msb_own1: db "dump_traceback", 0
msb_own2: db "dump_traceback_later", 0
msb_own3: db "enable", 0
msb_own4: db "find_frozen", 0
msb_own5: db "getitimer", 0
msb_own6: db "interrupt_main", 0
msb_own7: db "register", 0
msb_own8: db "set_wakeup_fd", 0
msb_own9: db "setitimer", 0
msb_own10: db "unregister", 0
;; The module that re-exports each private core's functions.
align 8
msb_public_names:
    dq msb_core0, msb_public0
    dq msb_core1, msb_public1
    dq msb_core2, msb_public2
    dq msb_core3, msb_public3
    dq msb_core4, msb_public4
    dq 0
;; The functions of those cores that lib/ wraps and does not re-export: they
;; take other arguments than the public functions of the same name.
msb_wrapped_names:
    dq msb_own0
    dq msb_own1
    dq msb_own2
    dq msb_own3
    dq msb_own4
    dq msb_own5
    dq msb_own6
    dq msb_own7
    dq msb_own8
    dq msb_own9
    dq msb_own10
    dq 0
section .text

;; ============================================================================
;; module_public_name(rdi = a module's name, a str) -> rax = the name its
;;   functions go by, a str, owned: a module in lib/ built on a private core
;;   re-exports the core's functions, which are the public module's
;; ============================================================================
DEF_FUNC_LOCAL module_public_name
    push rbx
    push r12
    mov r12, rdi
    lea rbx, [rel msb_public_names]
.next:
    mov rsi, [rbx]
    test rsi, rsi
    jz .as_is
    lea rdi, [r12 + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .found
    add rbx, 16
    jmp .next
.found:
    mov rdi, [rbx + 8]
    call str_from_cstr_heap
    jmp .done
.as_is:
    mov rax, r12
    INCREF rax
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC module_public_name

;; ============================================================================
;; module_is_wrapped_name(rdi = a str) -> eax = 1 when msb_wrapped_names has it
;; ============================================================================
DEF_FUNC_LOCAL module_is_wrapped_name
    push rbx
    push r12
    mov r12, rdi
    lea rbx, [rel msb_wrapped_names]
.next:
    mov rsi, [rbx]
    test rsi, rsi
    jz .no
    lea rdi, [r12 + PyStrObject.data]
    call ap_strcmp
    add rbx, 8
    test eax, eax
    jnz .next
    mov eax, 1
    jmp .done
.no:
    xor eax, eax
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC module_is_wrapped_name

;; ============================================================================
;; module_stamp_builtins(rdi = mod_dict, rsi = name_str, edx = 1 to pass over
;;   what msb_wrapped_names has) -> void
;; Set PyBuiltinObject.func_module = name_str on every plain builtin function
;; in mod_dict that has no func_module and no func_owner yet.
;; ============================================================================
MSB_PUBLIC equ 8
MSB_IDX    equ 16
MSB_FUNC   equ 24
MSB_FRAME  equ 24               ; + 3 pushes = 48, 16-aligned
DEF_FUNC module_stamp_builtins, MSB_FRAME
    push rbx
    push r12
    push r13
    test rdi, rdi
    jz .done
    test rsi, rsi
    jz .done
    mov rbx, rdi                        ; dict
    mov r13, rsi                        ; name_str
    mov [rbp - MSB_PUBLIC], rdx
    OBJ_LOCK rbx
    mov r12, [rbx + PyDictObject.entries]
    test r12, r12
    jz .unlock
    xor r8d, r8d
.loop:
    cmp r8, [rbx + PyDictObject.capacity]
    jge .unlock
    mov rax, r8
    imul rax, DICT_ENTRY_SIZE
    add rax, r12
    mov rdx, [rax + DictEntry.key]
    test rdx, rdx
    jz .next
    mov rax, [rax + DictEntry.value]
    V_TEST_PTR rax, r9
    ja .next
    IS_OBJ_TYPE rax, builtin_func_type
    jne .next
    cmp qword [rax + PyBuiltinObject.func_owner], 0
    jne .next
    cmp qword [rax + PyBuiltinObject.func_module], 0
    jne .next
    cmp qword [rbp - MSB_PUBLIC], 0
    je .stamp
    mov [rbp - MSB_IDX], r8
    mov [rbp - MSB_FUNC], rax
    mov rdi, [rax + PyBuiltinObject.func_name]
    call module_is_wrapped_name
    mov r8, [rbp - MSB_IDX]
    test eax, eax
    jnz .next
    mov rax, [rbp - MSB_FUNC]
.stamp:
    mov [rax + PyBuiltinObject.func_module], r13
    INCREF r13
.next:
    inc r8
    jmp .loop
.unlock:
    OBJ_UNLOCK rbx
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC module_stamp_builtins

;; ============================================================================
;; module_dealloc(rdi = PyModuleObject*) -> void
;; ============================================================================
global module_dealloc
DEF_FUNC module_dealloc
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]

    ; XDECREF name
    mov rdi, [rbx + PyModuleObject.mod_name]
    test rdi, rdi
    jz .no_name
    call obj_decref
.no_name:
    ; XDECREF dict
    mov rdi, [rbx + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .no_dict
    call obj_decref
.no_dict:
    mov rdi, rbx
    call gc_dealloc
    mov rdi, r12
    call obj_decref

    pop r12
    pop rbx
    leave
    ret
END_FUNC module_dealloc

;; ============================================================================
;; mg_getattr_name() -> rax = the str "__getattr__", borrowed, or 0
;;
;; PEP 562's hook is looked up by name on every module attribute that MISSES,
;; so the name is built once and kept rather than allocated per miss.  Borrowed
;; for the life of the interpreter, like the builtins the reduce protocol
;; caches.
;; ============================================================================
DEF_FUNC_LOCAL mg_getattr_name
    mov rax, [rel mg_name_cached]
    test rax, rax
    jnz .mgn_done
    CSTRING rdi, "__getattr__"
    call str_intern_cstr
    test rax, rax
    jz .mgn_done                ; 0, and the caller treats it as "no hook"
    mov rdx, rax
    xor eax, eax
    lock cmpxchg [rel mg_name_cached], rdx
    jz .mgn_installed
    push rax
    push rax
    mov rdi, rdx
    call obj_decref
    pop rax
    pop rdx
    jmp .mgn_done
.mgn_installed:
    mov rax, rdx
.mgn_done:
    leave
    ret
END_FUNC mg_getattr_name

;; ============================================================================
;; mg_dir_name() -> rax = the str "__dir__", borrowed, or 0
;;
;; Built once and kept, for the same reason mg_getattr_name is.
;; ============================================================================
DEF_FUNC_LOCAL mg_dir_name
    mov rax, [rel mg_dir_cached]
    test rax, rax
    jnz .mdn_done
    CSTRING rdi, "__dir__"
    call str_intern_cstr
    test rax, rax
    jz .mdn_done
    mov rdx, rax
    xor eax, eax
    lock cmpxchg [rel mg_dir_cached], rdx
    jz .mdn_installed
    push rax
    push rax
    mov rdi, rdx
    call obj_decref
    pop rax
    pop rdx
    jmp .mdn_done
.mdn_installed:
    mov rax, rdx
.mdn_done:
    leave
    ret
END_FUNC mg_dir_name

;; ============================================================================
;; module_method_dir(rdi = args Value*, rsi = nargs) -> rax = a list, as a Value
;;   args[0] = the module
;;
;; PEP 562's other half.  A module may define its own __dir__ as a plain
;; module-level function, and it lives in mod_dict -- which is the module's
;; INSTANCE namespace, not its type's -- so builtin_dir's dunder_call_1, which
;; searches the type, would never find it.  This method is what the type
;; answers with, and it does the instance-dict probe on the module's behalf.
;;
;; It has to be a real entry in module_type.tp_dict rather than an arm inside
;; dir_default: the stdlib asks `hasattr(m, "__dir__")` and CPython says True
;; for every module.  That is the "a builtin's behaviour that lives only in a
;; slot" rule, pointing the other way.
;;
;; builtin_dir sorts whatever comes back and accepts any iterable, so a
;; module's own __dir__ may answer a tuple or a generator, as CPython's may.
;; ============================================================================
MDD_HOOK  equ 8              ; the module's own __dir__, owned across the call
MDD_RES   equ 16             ; its result, parked across the release
MDD_DICT  equ 24             ; self.__dict__ (owned)
MDD_IDX   equ 32             ; entry scan index
MDD_LIST  equ 40             ; result list
MDD_FRAME equ 48             ; + 2 pushes = 64, 16-aligned
DEF_FUNC module_method_dir, MDD_FRAME
    push rbx
    push r12
    mov rbx, [rdi]              ; args[0] = self

    V_TEST_PTR rbx, rax
    ja .mdd_default
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel module_type]
    call type_is_subtype
    test eax, eax
    jz .mdd_default

    ; CPython module___dir___impl: look up self.__dict__ via attribute access
    ; (so a ModuleType subclass overriding __dict__ with a property is honored)
    ; and require it to be a dict (or dict subclass).
    CSTRING rdi, "__dict__"
    extern str_intern_cstr
    call str_intern_cstr
    test rax, rax
    jz .mdd_fail
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .mdd_no_dict
    mov [rbp - MDD_DICT], rax

    V_TEST_PTR rax, rcx
    ja .mdd_not_dict
    mov rcx, [rax + PyObject.ob_type]
    extern dict_type
    lea rdx, [rel dict_type]
    cmp rcx, rdx
    je .mdd_dict_ok
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .mdd_not_dict

.mdd_dict_ok:
    call mg_dir_name
    test rax, rax
    jz .mdd_keys
    mov rdi, [rbp - MDD_DICT]
    mov rsi, rax
    call dict_get
    ERR_PENDING .mdd_fail_dict
    test rax, rax
    jz .mdd_keys

    ; The module's own __dir__, called with no arguments.
    mov [rbp - MDD_HOOK], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: 0 returned after decrefs
    mov [rbp - MDD_RES], rax
    mov rdi, [rbp - MDD_HOOK]
    DECREF_V rdi, rcx
    mov rdi, [rbp - MDD_DICT]
    call obj_decref
    mov rax, [rbp - MDD_RES]
    pop r12
    pop rbx
    leave
    ret

.mdd_keys:
    ; Return list(d.keys()) directly (not dir_default, which includes class attrs).
    xor edi, edi
    extern list_new
    call list_new
    test rax, rax
    jz .mdd_fail_dict
    mov [rbp - MDD_LIST], rax
    mov qword [rbp - MDD_IDX], 0
.mdd_key_loop:
    mov r12, [rbp - MDD_DICT]
    mov rcx, [rbp - MDD_IDX]
    cmp rcx, [r12 + PyDictObject.dk_nentries]
    jge .mdd_key_done
    inc qword [rbp - MDD_IDX]
    mov rax, [r12 + PyDictObject.entries]
    imul rdx, rcx, DICT_ENTRY_SIZE
    mov rsi, [rax + rdx + DictEntry.key]
    test rsi, rsi
    jz .mdd_key_loop
    mov rdi, [rbp - MDD_LIST]
    extern list_append
    call list_append
    ERR_M1 .mdd_fail_list
    jmp .mdd_key_loop
.mdd_key_done:
    mov rdi, [rbp - MDD_DICT]
    call obj_decref
    mov rax, [rbp - MDD_LIST]
    pop r12
    pop rbx
    leave
    ret

.mdd_no_dict:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mdd_fail
    jmp .mdd_not_dict_err
.mdd_not_dict:
    mov rdi, [rbp - MDD_DICT]
    DECREF_V rdi, rcx
.mdd_not_dict_err:
    SET_EXC exc_TypeError_type, "module.__dict__ is not a dictionary"
    jmp .mdd_fail
.mdd_fail_list:
    mov rdi, [rbp - MDD_LIST]
    call obj_decref
.mdd_fail_dict:
    mov rdi, [rbp - MDD_DICT]
    call obj_decref
    jmp .mdd_fail

.mdd_default:
    mov rdi, rbx
    call dir_default          ; err: its 0 is this method's own answer
    pop r12
    pop rbx
    leave
    ret
.mdd_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC module_method_dir

;; ============================================================================
;; module_getattr(PyObject *self, PyObject *name_str) -> rax = Value
;; Look up attribute in module's dict, then PEP 562's __getattr__.
;;
;; The hook runs only on a MISS, which is why it is here rather than at the
;; three call sites -- op_load_attr, obj_getattr_opt and op_import_from each
;; turn this function's 0 into an error of their own, and each would have
;; needed its own copy.
;;
;; An AttributeError out of the hook is the protocol saying "absent", and
;; getattr(m, n, default) and hasattr() have to be able to see that; anything
;; else is a genuine failure in the middle of a lookup: 0 with it pending and
;; the flag clear.
;; That is the same handshake instance_getattr's .getattr_raised uses, down to
;; the attr_error_pending flag raise_no_attribute reads.
;; Fails: 0?
;; ============================================================================
MG_HOOK   equ 8              ; the module's own __getattr__, owned across the call
MG_NAME   equ 16             ; the attribute name, as the hook's one argument
MG_FRAME  equ 32             ; + 2 pushes = 48, 16-aligned
DEF_FUNC module_getattr, MG_FRAME
    push rbx
    push r12
    mov rbx, rdi                ; self
    mov r12, rsi                ; save name_str

    ; Check for __dict__ special attribute (guard ob_size against embedded NUL)
    cmp qword [r12 + PyStrObject.ob_size], 8
    jne .normal_lookup
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel ma_dunder_dict]
    call ap_strcmp
    test eax, eax
    jnz .normal_lookup

    ; Return the module's dict directly (always a heap object)
    mov rax, [rbx + PyModuleObject.mod_dict]
    test rax, rax
    jz .not_found
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.normal_lookup:
    ; dict_get(mod_dict, name_str)
    mov rdi, [rbx + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .not_found
    mov rsi, r12
    call dict_get
    ERR_DICT_GET .mg_really_not_found

    ; dict_get already returned an owned Value
    test rax, rax
    jz .not_found
    pop r12
    pop rbx
    leave
    ret

.not_found:
    ; PEP 562.  The module's own __getattr__, if it has one, answers the miss.
    mov rdi, [rbx + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .mg_really_not_found

    ; Lazy __annotations__ on modules (CPython 3.10+): create and store {} when
    ; accessed on a module that did not define any module-level annotations.
    cmp qword [r12 + PyStrObject.ob_size], 15
    jne .mg_chk_getattr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__annotations__"
    call ap_strcmp
    test eax, eax
    jnz .mg_chk_getattr
    call dict_new
    push rax
    sub rsp, 8
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, r12
    mov rdx, rax
    call dict_set               ; err: checked on pop; dict_set INCREFs val
    add rsp, 8
    pop rcx
    test rax, rax
    js .mg_anno_fail
    mov rax, rcx
    pop r12
    pop rbx
    leave
    ret
.mg_anno_fail:
    mov rdi, rcx
    call obj_decref
    jmp .mg_really_not_found

.mg_chk_getattr:
    ; Never on the hook's own name: looking __getattr__ up in the dict and
    ; missing must not ask the hook for itself.
    cmp qword [r12 + PyStrObject.ob_size], 11
    jne .mg_load_getattr
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel mg_dunder_getattr]
    call ap_strcmp
    test eax, eax
    jz .mg_really_not_found
.mg_load_getattr:

    call mg_getattr_name
    test rax, rax
    jz .mg_really_not_found
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get               ; a Value; 0 is the miss, and it never raises
    ERR_PENDING .mg_really_not_found
    test rax, rax
    jz .mg_really_not_found
    mov [rbp - MG_HOOK], rax    ; borrowed; nothing below runs Python

    ; A module __getattr__ hook only answers a miss after checking both the
    ; module dict and the type (matching CPython's module_getattro): attributes
    ; supplied by the type (`__class__`, `__reduce__`, subclass methods) must
    ; not invoke the hook.  Returning 0 with no pending exception lets the
    ; caller walk the type normally.
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, r12
    extern type_lookup_cached
    call type_lookup_cached     ; rax = owned Value (or 0)
    test rax, rax
    jz .mg_check_generic
    DECREF_V rax, rdx
    mov rdi, [rbp - MG_HOOK]
    DECREF_V rdi, rcx
    jmp .mg_really_not_found
.mg_check_generic:
    mov rdi, rbx
    mov rsi, r12
    extern obj_generic_attr
    call obj_generic_attr       ; __class__, which no dict holds; owned, or 0
    test rax, rax
    jz .mg_call_hook
    push rax
    sub rsp, 8
    mov rdi, [rbp - MG_HOOK]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    jmp .mg_generic
.mg_call_hook:
    mov rax, [rbp - MG_HOOK]

    ; MG_HOOK is already owned from dict_get; hold it across the call.
    mov [rbp - MG_NAME], r12    ; the one-Value argument array
    mov rdi, rax
    lea rsi, [rbp - MG_NAME]
    mov edx, 1
    call obj_call_n             ; err: .mg_hook_raised, below
    ; Release it here, before anything branches: the hook is finished with,
    ; and one release point on the straight line is worth four on the exits.
    ; The result, or the 0 that says the
    ; hook raised, goes to a frame slot across the DECREF, because obj_dealloc
    ; clobbers every caller-saved register, rax included.
    mov [rbp - MG_NAME], rax
    mov rdi, [rbp - MG_HOOK]
    DECREF_V rdi, rcx
    mov rax, [rbp - MG_NAME]
    test rax, rax
    jz .mg_hook_raised
    pop r12
    pop rbx
    leave
    ret                         ; already a Value, and owned

.mg_generic:
    pop r12
    pop rbx
    leave
    ret                         ; a Value, and owned

.mg_hook_raised:
    ; An AttributeError is "absent" and has to reach getattr()'s default and
    ; hasattr(); raise_no_attribute reads attr_error_pending and propagates
    ; this one rather than replacing it, so `m.missing` still reports what the
    ; hook said.  Anything else is a failure, handed back as one.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .mg_really_not_found
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jz .mg_hook_unwind
    mov qword [gs:ThreadState.attr_error_pending], 1
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.mg_hook_unwind:
    mov qword [gs:ThreadState.attr_error_pending], 0
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.mg_really_not_found:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC module_getattr

;; ============================================================================
;; module_setattr(PyObject *self, PyObject *name_str, PyObject *value)
;;   -> rax = 0, or -1 with the AttributeError pending
;; Set attribute in module's dict
;; Fails: -1
;; ============================================================================
DEF_FUNC module_setattr
    ; A NULL value is tp_setattr's DELETE convention -- the same one
    ; dict_ass_subscript honours by routing to dict_del.  This handed it to
    ; dict_set, which stored the NULL and kept the key, so `del mod.x` left
    ; the entry findable with a NULL value.  Two things followed: dk_version
    ; did not move, because a dict's keys version tracks the KEY SET and
    ; overwriting a value is not a change to it, so every LOAD_GLOBAL_BUILTIN
    ; inline cache guarding on it stayed valid; and when a cache did notice
    ; the NULL and deopt, op_load_global looked the name up again, FOUND it,
    ; re-specialized, and pushed the NULL.  A NULL Value on the value stack is
    ; not an error anything notices -- it propagates until something
    ; dereferences it.
    mov rax, rdi                ; self
    ; __dict__ is read-only; __class__ supports assignment to ModuleType subclasses.
    push rax
    push rsi
    push rdx
    sub rsp, 8
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__dict__"
    call ap_strcmp
    test eax, eax
    jz .ms_dict_readonly_pop
    mov rax, [rsp + 16]         ; saved rsi (name)
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__class__"
    call ap_strcmp
    add rsp, 8
    pop rdx
    pop rsi
    pop rdi
    test eax, eax
    jnz .ms_normal_attr
    extern instance_set_class
    call instance_set_class     ; err: status returned directly
    leave
    ret
.ms_normal_attr:
    mov rax, rdi
    test rdx, rdx
    jz .ms_delete
    mov rdi, [rax + PyModuleObject.mod_dict]
    ; rsi = name_str and rdx = value are both already Values
    call dict_set       ; err: returned to the caller as is
    leave                       ; rax is dict_set's own 0 or -1
    ret

.ms_dict_readonly_pop:
    add rsp, 8
    pop rdx
    pop rsi
    pop rdi
.ms_dict_readonly:
    SET_EXC exc_AttributeError_type, "readonly attribute"
    mov rax, -1
    leave
    ret

.ms_delete:
    push rax                    ; the module, for the error message
    push rsi                    ; the name, likewise
    mov rdi, [rax + PyModuleObject.mod_dict]
    extern dict_del_opt
    call dict_del_opt           ; -1 when the name was never there -- err: the key is an attribute name, a str
    pop rsi
    pop rdi
    test eax, eax
    js .ms_missing
    xor eax, eax               ; return 0 (success)
    leave
    ret

.ms_missing:
    ; Deleting a missing attribute raises AttributeError naming the module,
    ; matching a failed attribute read rather than inserting a NULL entry.
    mov qword [gs:ThreadState.attr_error_pending], 0
    extern set_no_attribute
    call set_no_attribute
    mov rax, -1
    leave
    ret
END_FUNC module_setattr

;; ============================================================================
;; module_repr(PyObject *self) -> PyObject*
;;
;; Formats "<module 'sys' (built-in)>" for built-in modules,
;; "<module 'x' from '/path'>" when __file__ is a str, and "<module 'x'>"
;; otherwise.
;;
;; Note that __file__ here is the .pyc a module was loaded from, where
;; CPython's is the .py -- a difference in that attribute, not in this.
;; ============================================================================
MR_FILE    equ 8
MR_BUILTIN equ 16       ; is this name in builtin_module_table?
MR_ARG     equ 24       ; 1-element argv for _module_repr(self)
MR_MOD     equ 32       ; _frozen_importlib module ref
MR_FN      equ 40       ; _module_repr callable ref
MR_TMP     equ 48       ; scratch across a call: a key str, a table row
MR_TMP2    equ 56       ; ...a lookup result, the rows left
MR_TMP3    equ 64       ; ...the name being compared
MR_FRAME   equ 72       ; + 1 push = 80, 16-aligned
DEF_FUNC module_repr, MR_FRAME
    push rbx
    mov rbx, rdi
    mov qword [rbp - MR_FILE], 0

    ; Delegate to importlib._bootstrap._module_repr(self) when loaded,
    ; matching CPython's module_repr().  Clear any error and fall back below.
    extern sys_modules_dict
    mov rax, [rel sys_modules_dict]
    test rax, rax
    jz .mr_fallback
    CSTRING rdi, "_frozen_importlib"
    call str_intern_cstr
    test rax, rax
    jz .mr_clear_fb
    mov rdi, [rel sys_modules_dict]
    mov rsi, rax
    push rax
    sub rsp, 8
    call dict_get               ; err: cleared on fallback below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mr_clear_fb
    test rax, rax
    jz .mr_fallback
    V_TEST_PTR rax, rcx
    ja .mr_fallback
    mov [rbp - MR_MOD], rax
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, module_type
    jne .mr_drop_mod_fb
    mov rax, [rax + PyModuleObject.mod_dict]
    test rax, rax
    jz .mr_drop_mod_fb
    CSTRING rdi, "_module_repr"
    call str_intern_cstr
    test rax, rax
    jz .mr_drop_mod_clear_fb
    mov rcx, [rbp - MR_MOD]
    mov rdi, [rcx + PyModuleObject.mod_dict]
    mov rsi, rax
    push rax
    sub rsp, 8
    call dict_get               ; err: cleared on fallback below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mr_drop_mod_clear_fb
    test rax, rax
    jz .mr_drop_mod_fb
    mov [rbp - MR_FN], rax
    mov [rbp - MR_ARG], rbx
    mov rdi, rax
    lea rsi, [rbp - MR_ARG]
    mov edx, 1
    call obj_call_n             ; err: cleared on fallback below
    push rax
    sub rsp, 8
    mov rdi, [rbp - MR_FN]
    DECREF_V rdi, rcx
    mov rdi, [rbp - MR_MOD]
    call obj_decref
    add rsp, 8
    pop rax
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mr_clear_res_fb
    test rax, rax
    jz .mr_fallback
    V_TEST_PTR rax, rcx
    ja .mr_fallback
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel str_type]
    cmp rdi, rsi
    je .mr_ret_str
    push rax
    sub rsp, 8
    call type_is_subtype
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jnz .mr_ret_str
    mov rdi, rax
    call obj_decref
    jmp .mr_fallback
.mr_ret_str:
    pop rbx
    leave
    ret
.mr_drop_mod_clear_fb:
    mov rdi, [rbp - MR_MOD]
    call obj_decref
    jmp .mr_clear_fb
.mr_drop_mod_fb:
    mov rdi, [rbp - MR_MOD]
    test rdi, rdi
    jz .mr_fallback
    call obj_decref
    jmp .mr_fallback
.mr_clear_res_fb:
    test rax, rax
    jz .mr_clear_fb
    DECREF_V rax, rcx
.mr_clear_fb:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .mr_fallback
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.mr_fallback:

    extern obj_repr_buf
    extern obj_repr_buf_str
    extern rbt_append_cstr

    ; __file__ out of the module dict, when it is a str.
    mov rax, [rbx + PyModuleObject.mod_dict]
    test rax, rax
    jz .mr_no_file
    mov rdi, rax
    lea rdi, [rel mod_file_key]
    call str_from_cstr
    mov [rbp - MR_TMP], rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get       ; err: tested below, once the name is released
    mov [rbp - MR_TMP2], rax
    mov rdi, [rbp - MR_TMP]
    call obj_decref
    mov rax, [rbp - MR_TMP2]
    ERR_PENDING .mr_fail
    test rax, rax
    jz .mr_no_file
    V_TEST_PTR rax, rdx
    ja .mr_no_file
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .mr_save_file
    mov rdi, rax
    call obj_decref
    jmp .mr_no_file
.mr_save_file:
    mov [rbp - MR_FILE], rax
.mr_no_file:

    ; "(built-in)" applies only to actual built-in modules; a hand-constructed
    ; module without __file__ (e.g. types.ModuleType('x')) formats as plain
    ; `<module 'x'>`.
    ;
    ; __spec__ cannot answer here: it is None or absent on every module in
    ; this tree.  builtin_module_table can, exactly -- it is the list
    ; sys.builtin_module_names is built from, so "is this name in it" IS the
    ; question "is this module built-in".
    mov qword [rbp - MR_BUILTIN], 0
    mov rsi, [rbx + PyModuleObject.mod_name]
    test rsi, rsi
    jz .mr_not_builtin
    lea rsi, [rsi + PyStrObject.data]
    extern builtin_module_table
    extern builtin_module_count
    lea r8, [rel builtin_module_table]
    mov r9, [rel builtin_module_count]
.mr_bm_loop:
    test r9, r9
    jz .mr_not_builtin
    mov rdi, [r8]                   ; the row's name, a C string
    mov [rbp - MR_TMP], r8
    mov [rbp - MR_TMP2], r9
    mov [rbp - MR_TMP3], rsi
    call ap_strcmp
    mov rsi, [rbp - MR_TMP3]
    mov r9, [rbp - MR_TMP2]
    mov r8, [rbp - MR_TMP]
    test eax, eax
    jz .mr_is_builtin
    add r8, BuiltinModule_size
    dec r9
    jmp .mr_bm_loop
.mr_is_builtin:
    mov qword [rbp - MR_BUILTIN], 1
.mr_not_builtin:

    lea rdi, [rel mod_repr_open]
    call obj_repr_buf
    mov rdi, rax
    mov rsi, [rbx + PyModuleObject.mod_name]
    test rsi, rsi
    jz .mr_unnamed
    lea rsi, [rsi + PyStrObject.data]
    jmp .mr_have_name
.mr_unnamed:
    lea rsi, [rel mod_repr_unknown]
.mr_have_name:
    call rbt_append_cstr
    mov rdi, rax
    cmp qword [rbp - MR_FILE], 0
    jne .mr_from
    cmp qword [rbp - MR_BUILTIN], 0
    je .mr_plain
    lea rsi, [rel mod_repr_builtin]
    call rbt_append_cstr
    jmp .mr_done
.mr_plain:
    lea rsi, [rel mod_repr_plain]
    call rbt_append_cstr
    jmp .mr_done
.mr_from:
    ; A path has no length limit, and the shared buffer's pieces stop at
    ; eighty characters -- a project a few directories deep printed its
    ; module as "...src/pk'>".  So this form is assembled from strings:
    ; CPython's "<module %R from %R>", the repr of the name and of the path.
    mov rdi, rbx
    mov rsi, [rbp - MR_FILE]
    call module_repr_from
    push rax
    push rdx
    mov rdi, [rbp - MR_FILE]
    call obj_decref
    pop rdx
    pop rax
    pop rbx
    leave
    ret
.mr_done:
    call obj_repr_buf_str
    pop rbx
    leave
    ret
.mr_fail:                       ; the module's dict could not be searched
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC module_repr

;; ============================================================================
;; module_repr_from(rdi = a module, rsi = its __file__ str)
;;   -> rax = "<module 'name' from '/path'>"
;; ============================================================================
MRF_MOD   equ 8
MRF_FILE  equ 16
MRF_ACC   equ 24                ; the string so far
MRF_FRAME equ 32
DEF_FUNC_LOCAL module_repr_from, MRF_FRAME
    mov [rbp - MRF_MOD], rdi
    mov [rbp - MRF_FILE], rsi
    lea rdi, [rel mod_repr_open_r]
    call str_from_cstr_heap
    mov [rbp - MRF_ACC], rax
    mov rax, [rbp - MRF_MOD]
    mov rdi, [rax + PyModuleObject.mod_name]
    test rdi, rdi
    jnz .mrf_named
    lea rdi, [rel mod_repr_unknown]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rax
    call obj_repr               ; err: 0 returned after cleanup
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    jmp .mrf_add_name
.mrf_named:
    call obj_repr               ; err: 0 checked below
.mrf_add_name:
    mov rdi, [rbp - MRF_ACC]
    mov rsi, rax
    call mrf_append
    ERR_NULL .mrf_fail
    mov [rbp - MRF_ACC], rax
    lea rdi, [rel mod_repr_from_r]
    call str_from_cstr_heap
    mov rdi, [rbp - MRF_ACC]
    mov rsi, rax
    call mrf_append
    ERR_NULL .mrf_fail
    mov [rbp - MRF_ACC], rax
    mov rdi, [rbp - MRF_FILE]
    call obj_repr               ; err: 0 checked below
    mov rdi, [rbp - MRF_ACC]
    mov rsi, rax
    call mrf_append
    ERR_NULL .mrf_fail
    mov [rbp - MRF_ACC], rax
    lea rdi, [rel mod_repr_close_r]
    call str_from_cstr_heap
    mov rdi, [rbp - MRF_ACC]
    mov rsi, rax
    call mrf_append           ; err: its 0 is this function's own answer
    leave
    ret
.mrf_fail:
    RET_NULL                    ; a __repr__ raised; the pieces are released
    leave
    ret
END_FUNC module_repr_from

;; ============================================================================
;; mrf_append(rdi = a str, owned, rsi = a str, owned, or 0) -> rax = the two
;;   concatenated; both references released
;; Fails: 0
;; when the second is 0 -- an obj_repr that raised, handed straight on -- with
;; that exception still pending.
;; ============================================================================
MRA_A     equ 8
MRA_B     equ 16
MRA_FRAME equ 16
DEF_FUNC_LOCAL mrf_append, MRA_FRAME
    mov [rbp - MRA_A], rdi
    mov [rbp - MRA_B], rsi
    test rsi, rsi
    jz .mra_fail
    extern str_concat
    call str_concat
    ERR_NULL .mra_fail
    push rax
    sub rsp, 8
    mov rdi, [rbp - MRA_A]
    call obj_decref
    mov rdi, [rbp - MRA_B]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
.mra_fail:
    mov rdi, [rbp - MRA_A]
    call obj_decref
    mov rdi, [rbp - MRA_B]
    test rdi, rdi
    jz .mra_fail_out
    call obj_decref
.mra_fail_out:
    RET_NULL
    leave
    ret
END_FUNC mrf_append

;; ============================================================================
;; Data
;; ============================================================================
section .rodata

mod_name_key: db "__name__", 0
mod_doc_key: db "__doc__", 0
mod_file_key: db "__file__", 0
mod_repr_open:    db "<module '", 0
mod_repr_unknown: db "?", 0
mod_repr_builtin: db "' (built-in)>", 0
mod_repr_plain:   db "'>", 0
mod_repr_open_r:  db "<module ", 0
mod_repr_from_r:  db " from ", 0
mod_repr_close_r: db ">", 0
module_type_name: db "module", 0
ma_dunder_dict: db "__dict__", 0
mg_dunder_getattr: db "__getattr__", 0

section .data
align 8
global module_type


module_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq module_type_name         ; tp_name
    dq PyModuleObject_size      ; tp_basicsize
    dq module_dealloc           ; tp_dealloc
    dq module_repr              ; tp_repr
    dq module_repr              ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq module_getattr           ; tp_getattr
    dq module_setattr           ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq module_type_new          ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_BASETYPE | TYPE_FLAG_SHARDED_RC   ; tp_flags
    dq 0                        ; tp_bases
    dq module_traverse                        ; tp_traverse
    dq module_clear_gc                        ; tp_clear
    ; A module's own dict IS its __dict__, which is what makes `self.x = 1`
    ; work on a ModuleType subclass -- CPython's PyModule_Type says the same
    ; thing with offsetof(PyModuleObject, md_dict).
    dq PyModuleObject.mod_dict  ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

;; ============================================================================
;; (was src/pyo/namespace.asm)
;; ============================================================================

section .text

extern str_new_heap
extern obj_repr

section .text

;; ============================================================================
;; namespace_alloc(rdi = the type to build) -> rax = the object, or 0
;;
;; builtin_sub_alloc rather than a bare ap_malloc, because the type is not
;; always THIS one: `class Sub(SimpleNamespace)` is a heaptype, its
;; tp_basicsize is larger and it is collector-tracked, so its instances come
;; from gc_alloc with a header sixteen bytes below the object.  It also counts
;; the type, which namespace_dealloc gives back.
;; ============================================================================
extern builtin_sub_alloc
DEF_FUNC_LOCAL namespace_alloc, 8            ; 1 push = 16, 16-aligned
    push rbx
    call builtin_sub_alloc
    test rax, rax
    jz .nsa_out
    mov rbx, rax
    call dict_new
    test rax, rax
    jz .nsa_no_dict
    mov [rbx + PySimpleNamespaceObject.ns_dict], rax
    mov rax, rbx
.nsa_out:
    pop rbx
    leave
    ret
.nsa_no_dict:
    mov rdi, rbx
    call obj_decref
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC namespace_alloc

;; ============================================================================
;; namespace_new() -> PySimpleNamespaceObject* with a fresh dict
;; ============================================================================
DEF_FUNC namespace_new, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    lea rdi, [rel namespace_type]
    call namespace_alloc
    pop rbx
    leave
    ret
END_FUNC namespace_new

;; ============================================================================
;; namespace_type_call(rdi = type, rsi = args, rdx = nargs) -> rax = Value
;; Fails: 0
;;
;; types.SimpleNamespace(**kwargs).  A subclass gets an empty one, for its
;; __init__ to fill: the arguments are that one's to judge.
;; ============================================================================
NTC_NS    equ 8
NTC_ARGS  equ 16
NTC_NARGS equ 24
NTC_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL namespace_type_call, NTC_FRAME
    mov [rbp - NTC_ARGS], rsi
    mov [rbp - NTC_NARGS], rdx
    mov rax, rdi
    CMP_SYM rax, namespace_type
    je .exact
    mov qword [gs:ThreadState.kw_names_pending], 0
    call namespace_alloc
    leave
    ret
.exact:
    call namespace_alloc
    mov [rbp - NTC_NS], rax
    mov rdi, rax
    mov rsi, [rbp - NTC_ARGS]
    mov rdx, [rbp - NTC_NARGS]
    call namespace_update
    ERR_M1 .failed
    mov rax, [rbp - NTC_NS]
    leave
    ret
.failed:
    mov rdi, [rbp - NTC_NS]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC namespace_type_call

;; ============================================================================
;; namespace_update(rdi = a namespace, rsi = args, rdx = nargs, the pending
;;                  keywords among them) -> rax = 0
;; Fails: -1
;;
;; Every keyword becomes an attribute, and there may be nothing else.
;; ============================================================================
NSU_KW    equ 8
NSU_FRAME equ 8             ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL namespace_update, NSU_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    xor eax, eax
    xchg rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - NSU_KW], rax
    xor r13d, r13d
    xor ecx, ecx
    test rax, rax
    jz .counted
    mov rcx, [rax + PyTupleObject.ob_size]
.counted:
    cmp rdx, rcx
    jne .positional
.keyword:
    cmp r13, rcx
    jge .done
    mov rax, [rbp - NSU_KW]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rsi, [rax + r13*8]
    mov rdx, [r12 + r13*8]
    mov rdi, [rbx + PySimpleNamespaceObject.ns_dict]
    call dict_set
    ERR_M1 .out
    inc r13
    mov rax, [rbp - NSU_KW]
    mov rcx, [rax + PyTupleObject.ob_size]
    jmp .keyword
.positional:
    SET_EXC exc_TypeError_type, "no positional arguments expected"
    mov rax, -1
    jmp .out
.done:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC namespace_update

;; ============================================================================
;; namespace_method_init(rdi = args, rsi = nargs) -> rax = None, or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC namespace_method_init
    lea rdx, [rsi - 1]
    lea rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call namespace_update
    ERR_M1 .failed
    RET_NONE
    leave
    ret
.failed:
    RET_NULL
    leave
    ret
END_FUNC namespace_method_init

;; namespace_set(rdi = ns, rsi = name cstr, rdx = value Value) -> void
;; Helper for building one from assembly; steals nothing, INCREFs via dict_set.
NSET_KEY   equ 8             ; the name str, released after the store
NSET_FRAME equ 16           ; + 2 pushes = 32, 16-aligned
DEF_FUNC namespace_set, NSET_FRAME
    push rbx
    push r12
    mov rbx, [rdi + PySimpleNamespaceObject.ns_dict]
    mov r12, rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - NSET_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call dict_set_str
    mov rdi, [rbp - NSET_KEY]
    call obj_decref
    pop r12
    pop rbx
    leave
    ret
END_FUNC namespace_set

;; ============================================================================
;; namespace_dealloc(rdi = PySimpleNamespaceObject*) -> void
;; ============================================================================
NSD_TYPE  equ 8
NSD_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL namespace_dealloc, NSD_FRAME
    push rbx
    mov rbx, rdi
    extern gc_untrack
    call gc_untrack
    mov rdi, [rbx + PySimpleNamespaceObject.ns_dict]
    test rdi, rdi
    jz .nsd_free
    call obj_decref
.nsd_free:
    ; gc_dealloc, not ap_free: a SUBCLASS of this type is a heaptype and is
    ; collector-tracked, so its block starts sixteen bytes below the object.
    ; And the reference namespace_alloc took on the type goes back, after the
    ; object is gone -- gc_dealloc reads ob_type on its way past.
    mov rax, [rbx + PyObject.ob_type]
    mov [rbp - NSD_TYPE], rax
    mov rdi, rbx
    call gc_dealloc
    mov rdi, [rbp - NSD_TYPE]
    call obj_decref
    pop rbx
    leave
    ret
END_FUNC namespace_dealloc

;; ============================================================================
;; namespace_traverse(rdi = self, r14 = the visitor) -> nothing
;; The attributes, and for a subclass its class and its __slots__.
;; ============================================================================
DEF_FUNC_LOCAL namespace_traverse, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PySimpleNamespaceObject.ns_dict]
    extern gc_visit_inst_dict
    call gc_visit_inst_dict
    mov rdi, rbx
    mov esi, PySimpleNamespaceObject_size
    extern gc_visit_subclass
    call gc_visit_subclass
    pop rbx
    leave
    ret
END_FUNC namespace_traverse

;; namespace_clear(rdi = self) -> rax = 0
DEF_FUNC_LOCAL namespace_clear
    xor eax, eax
    xchg rax, [rdi + PySimpleNamespaceObject.ns_dict]
    test rax, rax
    jz .nsc_done
    mov rdi, rax
    call obj_decref
.nsc_done:
    xor eax, eax
    leave
    ret
END_FUNC namespace_clear

;; namespace_getattr(rdi = self, rsi = name) -> Value or NULL
NSG_NAME  equ 8
NSG_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC namespace_getattr, NSG_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - NSG_NAME], rsi
    cmp qword [rdi + PySimpleNamespaceObject.ns_dict], 0
    je .nsg_none

    ; __dict__ IS the storage, and writing through it is how CPython lets a
    ; caller add attributes in bulk.  vars(ns) asks the same question.
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__dict__"
    call ap_strcmp
    test eax, eax
    jnz .nsg_lookup
    mov rax, [rbx + PySimpleNamespaceObject.ns_dict]
    INCREF rax
    pop rbx
    leave
    ret

.nsg_lookup:
    mov rdi, [rbx + PySimpleNamespaceObject.ns_dict]
    mov rsi, [rbp - NSG_NAME]
    call dict_get
    ERR_PENDING .nsg_none
    test rax, rax
    jz .nsg_none
    pop rbx
    leave
    ret

.nsg_none:
    ; Not here: LOAD_ATTR's shared tail still gets a chance at __class__,
    ; so returning NULL is the right answer.
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC namespace_getattr

;; namespace_setattr(rdi = self, rsi = name, rdx = value Value)
;;   -> rax = 0, or -1 with the exception pending
;; Fails: -1
NSS_SELF  equ 8
NSS_NAME  equ 16
NSS_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL namespace_setattr, NSS_FRAME
    mov [rbp - NSS_SELF], rdi
    mov [rbp - NSS_NAME], rsi
    mov rdi, [rdi + PySimpleNamespaceObject.ns_dict]
    test rdi, rdi
    jz .nss_no_dict
    ; A NULL value is a DELETE -- that is tp_setattr's convention, and this
    ; stored the NULL instead, leaving an entry whose value was nothing.
    ; `del ns.a` then showed as `a=` in the repr and read back as garbage.
    test rdx, rdx
    jz .nss_delete
    call dict_set       ; err: returned to the caller as is
    leave                       ; rax is dict_set's own 0 or -1
    ret

.nss_delete:
    call dict_del_opt         ; err: the key is an attribute name, a str
    test eax, eax
    js .nss_missing
    xor eax, eax
    leave
    ret

.nss_missing:
    mov rdi, [rbp - NSS_SELF]
    mov rsi, [rbp - NSS_NAME]
    mov qword [gs:ThreadState.attr_error_pending], 0
    call set_no_attribute
    jmp .nss_fail

.nss_no_dict:
    SET_EXC exc_TypeError_type, "namespace has no attribute storage"
.nss_fail:
    mov rax, -1
    leave
    ret
END_FUNC namespace_setattr

;; namespace_repr(rdi = self) -> str   "namespace(a=1, b=2)"
NR_SELF  equ 8
NR_DICT  equ 16
NR_IDX   equ 24
NR_COUNT equ 32
NR_CAP   equ 40
NR_VAL   equ 48             ; a value, then its repr, across the calls
NR_BUF   equ 1080        ; 1024 bytes, [rbp-1080, rbp-56)
NR_FRAME equ 1088           ; + 2 pushes = 1104
DEF_FUNC_LOCAL namespace_repr, NR_FRAME
    push rbx
    push r13
    mov [rbp - NR_SELF], rdi
    mov qword [rbp - NR_IDX], 0
    mov qword [rbp - NR_COUNT], 0

    ; A namespace can hold itself, and this walked into it for ever.  The
    ; recursion stack the container reprs share is what stops it, and CPython
    ; prints the same marker whatever the type is called.
    extern repr_check_active
    extern repr_push
    extern repr_pop
    call repr_check_active
    test eax, eax
    jnz .nr_recursive
    mov rdi, [rbp - NR_SELF]
    call repr_push
    ERR_M1 .nr_too_deep         ; nothing was pushed

    lea rbx, [rbp - NR_BUF]
    xor r13d, r13d
    ; A SUBCLASS reprs under its own name -- `Sub(q=9)` -- while this type
    ; itself is spelled "namespace" and not by its tp_name, which is
    ; "types.SimpleNamespace".
    mov rax, [rbp - NR_SELF]
    mov rax, [rax + PyObject.ob_type]
    IS_TYPE rax, namespace_type
    je .nr_own_name
    mov rsi, [rax + PyTypeObject.tp_name]
    jmp .nr_prefix
.nr_own_name:
    CSTRING rsi, "namespace"
.nr_prefix:
    movzx eax, byte [rsi]
    test al, al
    jz .nr_open_paren
    inc rsi
    mov [rbx + r13], al
    inc r13
    jmp .nr_prefix
.nr_open_paren:
    mov byte [rbx + r13], '('
    inc r13
    jmp .nr_setup

.nr_too_deep:
    xor eax, eax                ; the RecursionError is pending
    xor edx, edx
    pop r13
    pop rbx
    leave
    ret

.nr_recursive:
    lea rdi, [rel nr_recursive_str]
    call str_from_cstr_heap
    pop r13
    pop rbx
    leave
    ret

.nr_setup:
    mov rax, [rbp - NR_SELF]
    mov rax, [rax + PySimpleNamespaceObject.ns_dict]
    test rax, rax
    jz .nr_close
    mov [rbp - NR_DICT], rax

.nr_scan:
    mov r10, [rbp - NR_DICT]
    OBJ_LOCK r10
    mov rcx, [rbp - NR_IDX]
    cmp rcx, [r10 + PyDictObject.capacity]
    jge .nr_unlock_close
    mov rax, [r10 + PyDictObject.entries]
    imul rdx, rcx, DICT_ENTRY_SIZE
    mov rsi, [rax + rdx + DictEntry.key]
    test rsi, rsi
    jz .nr_unlock_next
    cmp r13, NR_BUF - 64
    jae .nr_unlock_close

    ; ", " between items
    cmp qword [rbp - NR_COUNT], 0
    je .nr_no_sep
    mov byte [rbx + r13], ','
    mov byte [rbx + r13 + 1], ' '
    add r13, 2
.nr_no_sep:
    inc qword [rbp - NR_COUNT]

    ; key -- always a str here; copy bytes while OBJ_LOCK holds entry alive
    mov r8, [rsi + PyStrObject.ob_size]
    lea rsi, [rsi + PyStrObject.data]
    xor ecx, ecx
.nr_key:
    cmp rcx, r8
    jge .nr_key_done
    cmp r13, NR_BUF - 40
    jae .nr_key_done
    movzx r9d, byte [rsi + rcx]
    mov [rbx + r13], r9b
    inc r13
    inc rcx
    jmp .nr_key
.nr_key_done:
    mov byte [rbx + r13], '='
    inc r13

    ; Pin value under OBJ_LOCK before calling obj_repr unlocked
    mov rdi, [rax + rdx + DictEntry.value]
    INCREF_V rdi, rcx
    OBJ_UNLOCK r10
    mov [rbp - NR_VAL], rdi
    call obj_repr               ; err: 0 checked below
    mov rdi, [rbp - NR_VAL]         ; pinned value
    mov [rbp - NR_VAL], rax         ; preserve repr across DECREF_V
    DECREF_V rdi, rcx
    mov rax, [rbp - NR_VAL]
    test rax, rax
    jz .nr_next
    mov r8, [rax + PyStrObject.ob_size]
    lea rsi, [rax + PyStrObject.data]
    xor ecx, ecx
.nr_val:
    cmp rcx, r8
    jge .nr_val_done
    cmp r13, NR_BUF - 8
    jae .nr_val_done
    movzx edx, byte [rsi + rcx]
    mov [rbx + r13], dl
    inc r13
    inc rcx
    jmp .nr_val
.nr_val_done:
    mov rdi, rax
    call obj_decref
    jmp .nr_next

.nr_unlock_next:
    OBJ_UNLOCK r10
.nr_next:
    inc qword [rbp - NR_IDX]
    jmp .nr_scan

.nr_unlock_close:
    OBJ_UNLOCK r10
.nr_close:
    mov byte [rbx + r13], ')'
    inc r13
    call repr_pop
    mov rdi, rbx
    mov rsi, r13
    call str_new_heap
    pop r13
    pop rbx
    leave
    ret
END_FUNC namespace_repr

section .rodata
nr_recursive_str: db "namespace(...)", 0
section .text

;; ============================================================================
;; namespace_richcompare(rdi = left Value, rsi = right Value, edx = op)
;;   -> rax = Value (True/False), or NULL for NotImplemented
;;
;; Two namespaces are equal when their contents are, which is what makes
;; SimpleNamespace usable as a record.  There was no tp_richcompare at all, so
;; `SN(x=1) == SN(x=1)` fell through to identity and answered False.  CPython
;; requires BOTH to be namespaces -- a subclass counts -- and then asks the
;; two dicts.
;; ============================================================================
extern dict_richcompare
NRC_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL namespace_richcompare, NRC_FRAME
    cmp edx, 2                  ; PY_EQ
    je .nrc_op_ok
    cmp edx, 3                  ; PY_NE
    jne .nrc_notimpl
.nrc_op_ok:
    V_TEST_PTR rsi, r8
    ja .nrc_notimpl

    push rdi
    push rsi
    push rdx
    push rdx                    ; and a pad: the call below stays aligned
    mov rdi, [rsi + PyObject.ob_type]
    lea rsi, [rel namespace_type]
    call type_is_subtype
    pop rdx
    pop rdx
    pop rsi
    pop rdi
    test eax, eax
    jz .nrc_notimpl

    mov rdi, [rdi + PySimpleNamespaceObject.ns_dict]
    mov rsi, [rsi + PySimpleNamespaceObject.ns_dict]
    leave
    jmp dict_richcompare        ; a pointer is its own Value

.nrc_notimpl:
    RET_NULL
    leave
    ret
END_FUNC namespace_richcompare

section .rodata

align 8
ns_name_str: db "types.SimpleNamespace", 0

section .data
align 8
global namespace_type
namespace_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                    ; ob_type
    dq ns_name_str                  ; tp_name
    dq PySimpleNamespaceObject_size ; tp_basicsize
    dq namespace_dealloc            ; tp_dealloc
    dq namespace_repr               ; tp_repr
    dq namespace_repr               ; tp_str
    dq 0                            ; tp_hash
    dq 0                            ; tp_call
    dq namespace_getattr            ; tp_getattr
    dq namespace_setattr            ; tp_setattr
    dq namespace_richcompare        ; tp_richcompare
    dq 0                            ; tp_iter
    dq 0                            ; tp_iternext
    dq 0                            ; tp_init
    dq namespace_type_call          ; tp_new  (constructor)
    dq 0                            ; tp_as_number
    dq 0                            ; tp_as_sequence
    dq 0                            ; tp_as_mapping
    dq 0                            ; tp_base
    dq 0                            ; tp_dict
    dq 0                            ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                            ; tp_bases
    dq namespace_traverse           ; tp_traverse
    dq namespace_clear              ; tp_clear
    ; ns_dict IS the instance dict, and saying so is what lets the generic
    ; machinery find it: object.__getstate__ reads tp_dictoffset, so with a
    ; zero here `copy.copy(SimpleNamespace(a=1))` answered `namespace()` --
    ; a namespace with every attribute silently dropped.  CPython reports 16
    ; for the same field.
    dq PySimpleNamespaceObject.ns_dict  ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .text

;; ============================================================================
;; GC traverse and clear: kept beside the type definition since only this
;; file knows which module fields hold owned references.
;; ============================================================================

;; ============================================================================
;; module_traverse(rdi = PyModuleObject*, r14 = visitproc) -> void
;; ============================================================================
global module_traverse
DEF_FUNC module_traverse, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyModuleObject.mod_dict]
    VISIT_PTR rdi
    mov rdi, [rbx + PyModuleObject.mod_name]
    VISIT_PTR rdi
    mov rdi, rbx
    mov esi, PyModuleObject_size
    call gc_visit_subclass
    pop rbx
    leave
    ret
END_FUNC module_traverse

;; ============================================================================
;; module_clear_gc(rdi = PyModuleObject*) -> void
;; ============================================================================
global module_clear_gc
DEF_FUNC module_clear_gc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyModuleObject.mod_dict]
    mov qword [rbx + PyModuleObject.mod_dict], 0
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    pop rbx
    leave
    ret
END_FUNC module_clear_gc

section .text


;; MTN_SET_NONE key -- one dict entry bound to None, on the module in MTN_MOD.
%macro MTN_SET_NONE 1
    lea rdi, [rel %1]
    call str_intern_cstr
    push rax
    push rax                    ; pad
    mov rcx, [rbp - MTN_MOD]
    mov rdi, [rcx + PyModuleObject.mod_dict]
    mov rsi, rax
    lea rdx, [rel none_singleton]
    call dict_set
    pop rdi
    pop rdi
    call obj_decref
%endmacro

;; ============================================================================
;; module_type_new(rdi = type, rsi = args, rdx = nargs)
;;   -> (rax = the new module, rdx = heap ptr); (0, 0) with a TypeError
;;      pending on a bad argument
;; Fails: 0
;;
;; Implements `types.ModuleType(name[, doc])` in tp_new (consulted by
;; type_call; tp_call on a type makes its instances callable).
;;
;; module_new already writes __name__ and __doc__ = None into the dict, so the
;; only extra work is the optional doc.
;; ============================================================================
MTN_MOD   equ 8
MTN_TYPE  equ 16
MTN_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL module_type_new, MTN_FRAME
    mov [rbp - MTN_TYPE], rdi
    cmp rdx, 1
    jl .mtn_arity
    cmp rdx, 2
    jg .mtn_arity
    push rdx                    ; nargs
    push rsi                    ; args

    mov rdi, [rsi]              ; args[0], the name, as a Value
    V_TEST_PTR rdi, rax
    ja .mtn_bad_name
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .mtn_bad_name

    mov rdx, [rbp - MTN_TYPE]   ; the class that was called, not module_type
    xor esi, esi                ; a dict of its own
    mov ecx, 1
    call module_new_of
    mov [rbp - MTN_MOD], rax

    pop rsi
    pop rdx
    cmp rdx, 2
    jne .mtn_done

    ; The docstring, over the None module_new left there.
    mov rcx, [rsi + 8]          ; args[1]
    mov rax, [rbp - MTN_MOD]
    mov rdi, [rax + PyModuleObject.mod_dict]
    push rcx
    push rcx                    ; pad
    lea rdi, [rel mod_doc_key]
    call str_intern_cstr
    pop rcx
    pop rcx
    mov rsi, rax
    push rax
    push rax                    ; pad
    mov rax, [rbp - MTN_MOD]
    mov rdi, [rax + PyModuleObject.mod_dict]
    mov rdx, rcx
    call dict_set_str
    pop rdi
    pop rdi
    call obj_decref

.mtn_done:
    ; CPython's module.__init__ leaves these three in the dict as None, and
    ; sorted(m.__dict__) is how a test notices they are missing.  A module the
    ; import system builds gets real ones written over these.
    MTN_SET_NONE mtn_loader_key
    MTN_SET_NONE mtn_package_key
    MTN_SET_NONE mtn_spec_key
    mov rax, [rbp - MTN_MOD]
    leave
    ret

.mtn_bad_name:
    add rsp, 16
    FAIL exc_TypeError_type, "module.__init__() argument 1 must be str, not None", .mtn_fail
.mtn_arity:
    CSTRING rdi, "module() takes at most 2 arguments ("
    mov rsi, rdx
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
.mtn_fail:
    RET_NULL
    leave
    ret
END_FUNC module_type_new

;; MMI_SET key_cstr, value -- write one entry into the module being
;; initialised.  rdi (args) and rsi (nargs) are preserved across it.
%macro MMI_SET 2
    mov rax, %2
    push rsi
    push rdi
    push rax
    push rax                    ; pad
    lea rdi, [rel %1]
    call str_from_cstr_heap
    pop rdx
    pop rdx                     ; the value again
    push rax
    push rax                    ; pad
    mov rcx, [rbp - MMI_SELF]
    mov rdi, [rcx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_set
    pop rdi
    pop rdi
    call obj_decref
    pop rdi
    pop rsi
%endmacro

%macro MMI_SET_NONE 1
    push rsi
    push rdi
    lea rdi, [rel %1]
    call str_intern_cstr
    push rax
    push rax                    ; pad
    mov rcx, [rbp - MMI_SELF]
    mov rdi, [rcx + PyModuleObject.mod_dict]
    mov rsi, rax
    lea rdx, [rel none_singleton]
    call dict_set
    pop rdi
    pop rdi
    call obj_decref
    pop rdi
    pop rsi
%endmacro


;; ============================================================================
;; module_tp_new(rdi = args, rsi = nargs) -> a Value
;;
;; `module.__new__(cls, *args)`.  CPython's is PyType_GenericNew: it allocates
;; and nothing more, and module.__init__ is what writes the name.  The split
;; matters because a ModuleType subclass is written that way --
;;
;;     class M(ModuleType):
;;         def __init__(self, name):
;;             super().__init__(name)
;;
;; -- and with neither name in module's tp_dict, `super().__init__` resolved
;; to object's and raised, while `super().__new__` hit the object.__new__
;; gate.  module_type had no tp_dict at all.
;; Fails: 0
;; ============================================================================
MMN_TYPE  equ 8
MMN_TMP   equ 16            ; the name, then the module, across a call
MMN_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC module_tp_new, MMN_FRAME
    test rsi, rsi
    jle .mmn_no_args
    mov rdi, [rdi]              ; args[0], the class
    V_TEST_PTR rdi, rax
    ja .mmn_not_a_type
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .mmn_not_a_type
    mov [rbp - MMN_TYPE], rdi
    lea rsi, [rel module_type]
    call type_is_subtype
    test eax, eax
    jz .mmn_not_a_module

    ; An empty name rather than a NULL one: module_repr and module_dealloc
    ; both read the field, and __init__ overwrites it a moment later.
    lea rdi, [rel mod_empty_name]
    call str_from_cstr_heap
    mov [rbp - MMN_TMP], rax
    mov rdi, rax
    xor esi, esi                ; a dict of its own
    mov rdx, [rbp - MMN_TYPE]
    xor ecx, ecx                ; and an EMPTY one, as CPython's is
    call module_new_of
    mov rdi, [rbp - MMN_TMP]
    mov [rbp - MMN_TMP], rax
    call obj_decref             ; the module holds the name now
    mov rax, [rbp - MMN_TMP]
    leave
    ret

.mmn_no_args:
    FAIL exc_TypeError_type, "module.__new__(): not enough arguments", .mmn_fail
.mmn_not_a_type:
    FAIL exc_TypeError_type, "module.__new__(X): X is not a type object", .mmn_fail
.mmn_not_a_module:
    SET_EXC exc_TypeError_type, "module.__new__(X): X is not a subtype of module"
.mmn_fail:
    RET_NULL
    leave
    ret
END_FUNC module_tp_new

;; ============================================================================
;; module_method_init(rdi = args, rsi = nargs) -> a Value (None)
;;
;; `module.__init__(self, name[, doc])` -- the half that writes the name, the
;; docstring and the three attributes CPython leaves as None.
;; Fails: 0
;; ============================================================================
MMI_SELF  equ 8
MMI_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC module_method_init, MMI_FRAME
    cmp rsi, 2
    jl .mmi_arity
    cmp rsi, 3
    jg .mmi_arity
    push rsi
    push rdi
    mov rdi, [rdi]              ; args[0], self
    V_TEST_PTR rdi, rax
    ja .mmi_bad_self
    mov rax, [rdi + PyObject.ob_type]
    push rdi
    push rdi
    mov rdi, rax
    lea rsi, [rel module_type]
    call type_is_subtype
    pop rdi
    pop rdi
    test eax, eax
    jz .mmi_bad_self
    mov [rbp - MMI_SELF], rdi

    pop rdi                     ; args
    pop rsi                     ; nargs
    mov rdx, [rdi + 8]          ; args[1], the name
    V_TEST_PTR rdx, rax
    ja .mmi_bad_name
    mov rax, [rdx + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .mmi_bad_name

    ; The name, in the field and in the dict both.
    push rsi
    push rdi
    mov rdi, rdx
    call obj_incref
    pop rdi
    pop rsi
    mov rdx, [rdi + 8]
    mov rcx, [rbp - MMI_SELF]
    mov rax, [rcx + PyModuleObject.mod_name]
    mov [rcx + PyModuleObject.mod_name], rdx
    push rsi
    push rdi
    mov rdi, rax
    call obj_decref             ; whatever __new__ left there
    pop rdi
    pop rsi

    MMI_SET mod_name_key, [rdi + 8]
    cmp rsi, 3
    jl .mmi_no_doc
    MMI_SET mod_doc_key, [rdi + 16]
    jmp .mmi_rest
.mmi_no_doc:
    MMI_SET_NONE mod_doc_key
.mmi_rest:
    MMI_SET_NONE mtn_loader_key
    MMI_SET_NONE mtn_package_key
    MMI_SET_NONE mtn_spec_key

    LOAD_NONE rax
    INCREF rax
    leave
    ret

.mmi_bad_self:
    add rsp, 16
    FAIL exc_TypeError_type, \
        "module.__init__() argument 1 must be a module", .mmi_fail
.mmi_bad_name:
    FAIL exc_TypeError_type, \
        "module.__init__() argument 1 must be str, not None", .mmi_fail
.mmi_arity:
    SET_EXC exc_TypeError_type, "module.__init__() takes at most 2 arguments"
.mmi_fail:
    RET_NULL
    leave
    ret
END_FUNC module_method_init


;; ============================================================================
;; namespace_method_new(args, nargs) -> Value    -- types.SimpleNamespace.__new__
;;
;; SimpleNamespace.__new__ ignores every argument but the class: they are
;; __init__'s.
;; Fails: 0
;; ============================================================================
DEF_FUNC namespace_method_new
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel namespace_type]
    extern new_check_class
    call new_check_class
    ERR_NULL .out
    mov rdi, rax
    call namespace_alloc
.out:
    leave
    ret
END_FUNC namespace_method_new

;; ============================================================================
;; namespace_method_reduce(rdi = args, rsi = nargs) -> (type(self), (), self.__dict__)
;; SimpleNamespace.__reduce__() matching CPython Objects/namespaceobject.c.
;; Fails: 0
;; ============================================================================
global namespace_method_reduce
DEF_FUNC namespace_method_reduce, 16    ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    REQUIRE_SELF namespace_type, "__reduce__"
    cmp rsi, 1
    jne .nmr_arity
    mov rbx, [rdi]              ; self
    xor edi, edi
    extern tuple_new
    call tuple_new
    ERR_NULL .nmr_fail
    mov r12, rax                ; empty args tuple
    mov edi, 3
    call tuple_new
    ERR_NULL .nmr_fail_args
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbx + PyObject.ob_type]
    INCREF rcx
    mov [rdx], rcx              ; tuple[0] = type(self)
    mov [rdx + 8], r12          ; tuple[1] = () (ownership transferred)
    mov rcx, [rbx + PySimpleNamespaceObject.ns_dict]
    test rcx, rcx
    jnz .nmr_have_dict
    LOAD_NONE rcx
.nmr_have_dict:
    INCREF rcx
    mov [rdx + 16], rcx         ; tuple[2] = self.__dict__
    pop r12
    pop rbx
    leave
    ret
.nmr_fail_args:
    mov rdi, r12
    call obj_decref
    jmp .nmr_fail
.nmr_arity:
    SET_EXC exc_TypeError_type, "SimpleNamespace.__reduce__() takes no arguments"
.nmr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC namespace_method_reduce



section .rodata
mtn_loader_key:  db "__loader__", 0
mtn_package_key: db "__package__", 0
mtn_spec_key:    db "__spec__", 0
mod_empty_name:  db "", 0

section .bss
mg_name_cached: resq 1        ; the str "__getattr__", built once
mg_dir_cached:  resq 1        ; the str "__dir__", built once
