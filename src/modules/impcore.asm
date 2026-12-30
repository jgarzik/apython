; impcore.asm - the `_impcore` module: what lib/_imp.py cannot say in Python
;
; CPython's importlib runs the import system, and lib/_imp.py is the C module
; it is written against.  Two of _imp's functions need the interpreter's own
; hands:
;
;   create_builtin(name)        a builtin module, made WITHOUT importlib.
;       BuiltinImporter.create_module ends here, and the import statement
;       ends in importlib -- so if this went through `__import__` the two
;       would call each other forever.  It goes to the interpreter's own
;       loader instead, which knows the module table and the stand-ins in
;       lib/ that sys.builtin_module_names lists beside it.
;
;   fix_co_filename(code, path) CPython's _imp._fix_co_filename.  A .pyc
;       records the path it was compiled from; when the source has since
;       moved -- or was compiled under a relative name, as `make` compiles
;       stdlib/ -- the loader rewrites co_filename in place, through every
;       nested code object, so tracebacks name the file where it is.  Code
;       objects are immutable to Python, so this cannot be Python.

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "value.inc"
%include "attach.inc"
%include "syscall.inc"

extern module_intern_names
extern dict_new
extern dict_get
extern module_new
extern obj_decref
extern str_from_cstr_heap
extern str_type
extern code_type
extern builtin_func_new
extern dict_set
extern dict_set_str
extern builtin_module_table
extern builtin_module_count
extern ap_memcmp
extern set_exception
extern exc_TypeError_type
extern exc_ImportError_type
extern import_find_and_load_asm
extern pc_dynload
extern list_new
extern list_append
extern ap_strcmp
extern bytes_from_data
extern tuple_new
extern int_to_i64
extern obj_is_true
extern int_type
extern type_is_subtype
extern frozen_bootstrap_table
extern frozen_stdlib_table
extern frozen_test_table
extern frozen_modules_disabled
extern frozen_modules_override

section .text

;; ============================================================================
;; imp_create_builtin_native(rdi = name PyStrObject*) -> rax = owned module, or 0
;; Fails: 0?
;;
;; Look up a compiled-in module in the current interpreter's builtin_cache.
;; On a miss, ensure the pristine template module exists in the process-wide
;; native_builtin_cache (created once under native_mod_lock), then clone a
;; fresh PyModuleObject with a shallow-copied __dict__ for this interpreter
;; and cache it in InterpState.builtin_cache.  Returns 0 with no exception
;; pending if name is not a compiled-in module, or 0 with current_exception
;; set if create_fn fails.
;; ============================================================================
ICBN_NAME  equ 8
ICBN_FN    equ 16
ICBN_TMPL  equ 24
ICBN_FRAME equ 24               ; + 3 pushes = 48, 16-aligned
global imp_create_builtin_native
DEF_FUNC imp_create_builtin_native, ICBN_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - ICBN_NAME], rdi

    INTERP_GET rax, builtin_cache
    test rax, rax
    jz .icbn_scan_start
    mov rdi, rax
    mov rsi, [rbp - ICBN_NAME]
    call dict_get
    ERR_DICT_GET .icbn_miss
    test rax, rax
    jnz .icbn_done

.icbn_scan_start:
    ; Scan read-only builtin_module_table before touching any lock so
    ; non-builtin imports pay zero lock overhead.
    mov rbx, [rbp - ICBN_NAME]
    mov r10, [rbx + PyStrObject.ob_size]
    lea r11, [rbx + PyStrObject.data]
    lea r8, [rel builtin_module_table]
    mov r9, [rel builtin_module_count]
.icbn_scan:
    test r9, r9
    jz .icbn_miss
    mov rdx, [r8 + BuiltinModule.name]
    xor ecx, ecx
.icbn_cmp:
    cmp rcx, r10
    je .icbn_chk_end
    movzx eax, byte [rdx + rcx]
    test al, al
    jz .icbn_next
    cmp al, [r11 + rcx]
    jne .icbn_next
    inc rcx
    jmp .icbn_cmp
.icbn_chk_end:
    cmp byte [rdx + rcx], 0
    je .icbn_matched
.icbn_next:
    add r8, BuiltinModule_size
    dec r9
    jmp .icbn_scan

.icbn_matched:
    mov rax, [r8 + BuiltinModule.create_fn]
    test rax, rax
    jz .icbn_miss
    mov [rbp - ICBN_FN], rax

    ; Obtain (or lazily create once) the pristine template module in
    ; native_builtin_cache under the brief process-wide native_mod_lock.
    call native_mod_acquire
    mov rdi, [rel native_builtin_cache]
    test rdi, rdi
    jnz .icbn_recheck_tmpl
    call dict_new
    mov [rel native_builtin_cache], rax
    mov rdi, rax
.icbn_recheck_tmpl:
    mov rsi, [rbp - ICBN_NAME]
    call dict_get
    ERR_DICT_GET .icbn_tmpl_fail
    test rax, rax
    jnz .icbn_have_tmpl

    mov rax, [rbp - ICBN_FN]
    call rax
    test rax, rax
    jz .icbn_tmpl_fail
    mov rbx, rax
    mov rdi, rax
    call module_intern_names
    mov rdi, [rel native_builtin_cache]
    mov rsi, [rbp - ICBN_NAME]
    mov rdx, rbx
    call dict_set_str
    mov rax, rbx
.icbn_have_tmpl:
    mov [rbp - ICBN_TMPL], rax
    call native_mod_release

    ; Double-checked per-interpreter clone under this interpreter's import lock.
    call imp_acquire_lock
    INTERP_GET rdi, builtin_cache
    test rdi, rdi
    jz .icbn_do_clone
    mov rsi, [rbp - ICBN_NAME]
    call dict_get
    ERR_DICT_GET .icbn_clone_unlock_fail
    test rax, rax
    jz .icbn_do_clone
    mov r12, rax
    call imp_release_lock
    mov rdi, [rbp - ICBN_TMPL]
    call obj_decref
    mov rax, r12
    jmp .icbn_done

.icbn_do_clone:
    mov rax, [rbp - ICBN_TMPL]
    mov rdi, [rax + PyModuleObject.mod_dict]
    extern dict_copy_shallow
    call dict_copy_shallow
    test rax, rax
    jz .icbn_clone_unlock_fail
    mov rbx, rax                ; copied dict
    mov rdi, [rbp - ICBN_NAME]
    mov rsi, rbx
    call module_new
    mov r13, rax                ; cloned PyModuleObject*
    mov rdi, rbx
    call obj_decref             ; module_new INCREF'd rbx
    test r13, r13
    jz .icbn_clone_unlock_fail
    INTERP_GET rdi, builtin_cache
    test rdi, rdi
    jz .icbn_clone_done
    mov rsi, [rbp - ICBN_NAME]
    mov rdx, r13
    call dict_set_str
    extern array_module_obj
    mov rax, [rbp - ICBN_TMPL]
    cmp rax, [rel array_module_obj]
    jne .icbn_clone_done
    INTERP_SET array_mod, r13, rcx
.icbn_clone_done:
    call imp_release_lock
    mov rdi, [rbp - ICBN_TMPL]
    call obj_decref
    INTERP_GET rax, array_mod
    cmp rax, r13
    jne .icbn_clone_ret
    extern array_register_abc
    call array_register_abc
.icbn_clone_ret:
    mov rax, r13
    jmp .icbn_done

.icbn_clone_unlock_fail:
    call imp_release_lock
    mov rdi, [rbp - ICBN_TMPL]
    call obj_decref
    jmp .icbn_miss
.icbn_tmpl_fail:
    call native_mod_release
.icbn_miss:
    xor eax, eax
.icbn_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC imp_create_builtin_native

;; ============================================================================
;; impcore_create_builtin(args, nargs) -> the module, a new reference
;; Fails: 0
;;
;; One argument, the module's name.  The interpreter's own loader finds it in
;; the module table or among the lib/ stand-ins; an exception its body raises
;; propagates, and a name it cannot find is an ImportError.
;; ============================================================================
ICB_NAME  equ 8
ICB_EXC   equ 16
ICB_SAVED equ 24
ICB_FRAME equ 32
DEF_FUNC_LOCAL impcore_create_builtin, ICB_FRAME
    cmp rsi, 1
    jne .icb_arity
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .icb_type
    IS_OBJ_TYPE rdi, str_type
    jne .icb_type
    mov [rbp - ICB_NAME], rdi
    ; Check/instantiate native built-in modules first (also serves
    ; import_fresh_module after a module is removed from sys.modules).
    call imp_create_builtin_native
    ERR_PENDING .icb_propagate
    test rax, rax
    jz .icb_try_lib
    leave
    ret
.icb_try_lib:
    DUNDER_EXC_SAVE [rbp - ICB_EXC]
    ; The search covers the stand-ins' directory and nothing else, however
    ; sys.path has been rearranged: pip's bootstrap replaces it outright.
    mov rax, [rel icb_dirs]
    test rax, rax
    jnz .icb_have_dirs
    xor edi, edi
    call list_new
    mov [rel icb_dirs], rax
    lea rdi, [rel pc_dynload]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rel icb_dirs]
    mov rsi, rax
    call list_append          ; err: a list built here is not being sorted
    add rsp, 8
    pop rdi
    call obj_decref
.icb_have_dirs:
    mov rcx, [gs:ThreadState.import_path_override]
    mov [rbp - ICB_SAVED], rcx
    mov rax, [rel icb_dirs]
    mov [gs:ThreadState.import_path_override], rax
    mov rdi, [rbp - ICB_NAME]
    call import_find_and_load_asm   ; err: either 0 goes to fallback / .icb_failed, once override is cleared
    mov rcx, [rbp - ICB_SAVED]
    mov [gs:ThreadState.import_path_override], rcx
    test rax, rax
    jnz .icb_ok
    ; If the stand-in was absent from pc_dynload (e.g. a copied non-installed
    ; binary with lib/ supplied on PYTHONPATH) and no error was raised, retry
    ; on sys.path before reporting ImportError.
    DUNDER_RAISED [rbp - ICB_EXC], .icb_propagate
    mov qword [gs:ThreadState.import_path_override], 0
    mov rdi, [rbp - ICB_NAME]
    call import_find_and_load_asm   ; err: 0 goes to .icb_failed after override restore
    mov rcx, [rbp - ICB_SAVED]
    mov [gs:ThreadState.import_path_override], rcx
    test rax, rax
    jz .icb_failed
.icb_ok:
    leave
    ret
.icb_failed:
    DUNDER_RAISED [rbp - ICB_EXC], .icb_propagate
    SET_EXC exc_ImportError_type, "no built-in module by that name"
.icb_propagate:
    RET_NULL
    leave
    ret
.icb_arity:
    FAIL exc_TypeError_type, "create_builtin() takes exactly one argument", .icb_propagate
.icb_type:
    FAIL exc_TypeError_type, "create_builtin() argument must be str", .icb_propagate
END_FUNC impcore_create_builtin

;; ============================================================================
;; icf_str_eq(rdi = str, rsi = str) -> eax = 1 when equal, else 0
;; ============================================================================
DEF_FUNC_LOCAL icf_str_eq
    cmp rdi, rsi
    je .ise_yes
    test rdi, rdi
    jz .ise_no
    test rsi, rsi
    jz .ise_no
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, [rsi + PyStrObject.ob_size]
    jne .ise_no
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [rsi + PyStrObject.data]
    call ap_memcmp
    test eax, eax
    jnz .ise_no
.ise_yes:
    mov eax, 1
    leave
    ret
.ise_no:
    xor eax, eax
    leave
    ret
END_FUNC icf_str_eq

;; ============================================================================
;; icf_update(rdi = code, rsi = old name, rdx = new name) -> nothing
;;
;; CPython's update_code_filenames: a code object whose co_filename is the
;; old name gets the new one, and so does every code object among its
;; constants, recursively.  One that already has another name is left alone,
;; and so is everything under it.
;; ============================================================================
ICU_CODE  equ 8
ICU_OLD   equ 16
ICU_NEW   equ 24
ICU_I     equ 32
ICU_FRAME equ 32
DEF_FUNC_LOCAL icf_update, ICU_FRAME
    mov [rbp - ICU_CODE], rdi
    mov [rbp - ICU_OLD], rsi
    mov [rbp - ICU_NEW], rdx
    mov rdi, [rdi + PyCodeObject.co_filename]
    call icf_str_eq
    test eax, eax
    jz .icu_out

    mov rcx, [rbp - ICU_CODE]
    mov rax, [rbp - ICU_NEW]
    INCREF rax
    mov rdi, [rcx + PyCodeObject.co_filename]
    mov [rcx + PyCodeObject.co_filename], rax
    call obj_decref

    mov qword [rbp - ICU_I], 0
.icu_const:
    mov rcx, [rbp - ICU_CODE]
    mov rcx, [rcx + PyCodeObject.co_consts]
    test rcx, rcx
    jz .icu_out
    mov rax, [rbp - ICU_I]
    cmp rax, [rcx + PyTupleObject.ob_size]
    jae .icu_out
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdi, [rcx + rax * 8]
    inc qword [rbp - ICU_I]
    V_TEST_PTR rdi, rax
    ja .icu_const
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, code_type
    jne .icu_const
    mov rsi, [rbp - ICU_OLD]
    mov rdx, [rbp - ICU_NEW]
    call icf_update
    jmp .icu_const
.icu_out:
    leave
    ret
END_FUNC icf_update

;; ============================================================================
;; impcore_fix_co_filename(args, nargs) -> None
;; Fails: 0
;;
;; (code, path).  Nothing happens when the code already names that path.
;; ============================================================================
IFC_OLD   equ 8
IFC_ARGS  equ 16
IFC_FRAME equ 16
DEF_FUNC_LOCAL impcore_fix_co_filename, IFC_FRAME
    cmp rsi, 2
    jne .ifc_arity
    mov [rbp - IFC_ARGS], rdi
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .ifc_type
    IS_OBJ_TYPE rax, code_type
    jne .ifc_type
    mov rsi, [rdi + ARG1]
    V_TEST_PTR rsi, rcx
    ja .ifc_type
    IS_OBJ_TYPE rsi, str_type
    jne .ifc_type

    mov rdi, [rax + PyCodeObject.co_filename]
    call icf_str_eq
    test eax, eax
    jnz .ifc_none

    ; The old name has to outlive the rewrite that drops the code's own
    ; reference to it, since every nested code is compared against it.
    mov rax, [rbp - IFC_ARGS]
    mov rax, [rax]
    mov rsi, [rax + PyCodeObject.co_filename]
    INCREF rsi
    mov [rbp - IFC_OLD], rsi
    mov rdi, rax
    mov rdx, [rbp - IFC_ARGS]
    mov rdx, [rdx + ARG1]
    call icf_update
    mov rdi, [rbp - IFC_OLD]
    call obj_decref
.ifc_none:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.ifc_arity:
    SET_EXC exc_TypeError_type, "_fix_co_filename() takes exactly two arguments"
    leave                           ; rax = 0
    ret
.ifc_type:
    SET_EXC exc_TypeError_type, "_fix_co_filename() takes a code object and a str"
    leave
    ret
END_FUNC impcore_fix_co_filename

;; ============================================================================
;; _impcore._as_builtins(namespace) -> None
;; Every Python function in a module's namespace that is native in CPython
;; becomes a builtin_function_or_method around it: one that does not bind when
;; it is a class's attribute, and is described, and counts its arguments, as
;; CPython's does.
;; Fails: 0
;; ============================================================================
IAB_DICT  equ 8
IAB_NAME  equ 16                        ; the module's
IAB_POS   equ 24
IAB_KEY   equ 32
IAB_VALUE equ 40
IAB_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
extern dict_type
extern func_type
extern builtin_func_type
DEF_FUNC_LOCAL impcore_as_builtins, IAB_FRAME
    mov rax, [rdi]
    IS_OBJ_TYPE rax, dict_type
    jne .type
    mov [rbp - IAB_DICT], rax
    CSTRING rdi, "__name__"
    call str_intern_cstr
    mov rsi, rax
    mov rdi, [rbp - IAB_DICT]
    extern dict_get_str
    call dict_get_str
    test rax, rax
    jz .type
    mov [rbp - IAB_NAME], rax
    mov qword [rbp - IAB_POS], 0
.next:
    mov rdi, [rbp - IAB_DICT]
    mov rsi, [rbp - IAB_POS]
    extern pk_dict_next
    call pk_dict_next
    test rax, rax
    jz .done
    mov [rbp - IAB_KEY], rax
    mov [rbp - IAB_VALUE], rdx
    mov [rbp - IAB_POS], rcx
    V_TEST_PTR rdx, rcx
    ja .release
    IS_OBJ_TYPE rdx, func_type
    jne .native
    mov rdi, [rbp - IAB_NAME]
    add rdi, PyStrObject.data
    lea rsi, [rax + PyStrObject.data]
    extern builtin_doc_lookup
    call builtin_doc_lookup
    test rax, rax
    jz .release
    mov rdi, [rbp - IAB_VALUE]
    mov rsi, [rbp - IAB_NAME]
    mov rdx, [rbp - IAB_KEY]
    extern builtin_pywrap_new
    call builtin_pywrap_new
    mov rdi, [rbp - IAB_VALUE]
    mov [rbp - IAB_VALUE], rax
    call obj_decref
    mov rdi, [rbp - IAB_DICT]
    mov rsi, [rbp - IAB_KEY]
    mov rdx, [rbp - IAB_VALUE]
    call dict_set               ; err: none, the key is there already
.release:
    mov rdi, [rbp - IAB_KEY]
    call obj_decref
    mov rdi, [rbp - IAB_VALUE]
    DECREF_V rdi, rcx
    jmp .next
.done:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.native:
    ; One of ours out of _signalcore is _signal's.
    IS_OBJ_TYPE rdx, builtin_func_type
    jne .release
    mov rdi, [rdx + PyBuiltinObject.func_module]
    test rdi, rdi
    jz .release
    mov rsi, [rbp - IAB_NAME]
    mov rcx, [rsi + PyStrObject.ob_size]
    lea rax, [rcx + 4]
    cmp rax, [rdi + PyStrObject.ob_size]
    jne .release
    cmp dword [rdi + rcx + PyStrObject.data], 'core'
    jne .release
    add rdi, PyStrObject.data
    add rsi, PyStrObject.data
    repe cmpsb
    jne .release
    mov rax, [rbp - IAB_NAME]
    INCREF rax
    mov rdx, [rbp - IAB_VALUE]
    xchg rax, [rdx + PyBuiltinObject.func_module]
    mov rdi, rax
    call obj_decref
    jmp .release
.type:
    SET_EXC exc_TypeError_type, "_as_builtins() argument must be a module's namespace"
    leave
    ret
END_FUNC impcore_as_builtins

;; ============================================================================
;; impcore_make_union(args, nargs) -> types.UnionType or NotImplemented
;; Fails: 0
;; Direct entry to union_type_or for Python-defined unionable types (such as
;; _typing.TypeAliasType) without bypassing type.__or__'s descriptor check.
;; ============================================================================
DEF_FUNC_LOCAL impcore_make_union
    cmp rsi, 2
    jne .imu_arity
    mov rax, [rdi]
    mov rsi, [rdi + ARG1]
    mov rdi, rax
    extern union_type_or
    call union_type_or          ; err: 0 with no exc pending means NotImplemented
    test rax, rax
    jnz .imu_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .imu_ret
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
.imu_ret:
    leave
    ret
.imu_arity:
    SET_EXC exc_TypeError_type, "_make_union() takes exactly 2 arguments"
    leave
    ret
END_FUNC impcore_make_union

;; ============================================================================
;; impcore_register_type_alias_type(args, nargs) -> None
;; Fails: 0
;; Records _typing.TypeAliasType once so union_operand_ok checks exact type
;; identity rather than tp_name.
;; ============================================================================
DEF_FUNC_LOCAL impcore_register_type_alias_type
    cmp rsi, 1
    jne .irtat_arity
    INTERP_GET rcx, union_type_alias
    test rcx, rcx
    jnz .irtat_done
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .irtat_done
    INTERP_SET union_type_alias, rax, rcx
.irtat_done:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.irtat_arity:
    SET_EXC exc_TypeError_type, "_register_type_alias_type() takes exactly 1 argument"
    RET_NULL
    leave
    ret
END_FUNC impcore_register_type_alias_type

;; ============================================================================
;; impcore_write_unraisable(args, nargs) -> None
;; _impcore._write_unraisable(exc, err_msg, obj)
;;
;; Routes an unraisable exception from stdlib stand-ins (_thread, atexit,
;; _testcapi) through traceback_print_unraisable_msg so sys.unraisablehook and
;; the 'sys.unraisablehook' audit event fire identically to runtime-originated
;; unraisable exceptions.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL impcore_write_unraisable
    cmp rsi, 3
    jne .iwu_arity
    mov rax, [rdi]              ; exc
    V_TEST_PTR rax, rcx
    ja .iwu_bad_exc
    push rdi
    sub rsp, 8
    mov rdi, rax
    extern exc_BaseException_type
    lea rsi, [rel exc_BaseException_type]
    extern exc_isinstance
    call exc_isinstance         ; err: checked below (negative = pending exc)
    add rsp, 8
    pop rdi
    test eax, eax
    js .iwu_fail
    jz .iwu_bad_exc

    mov rdx, [rdi + 8]          ; err_msg (str or None)
    LOAD_NONE rcx
    cmp rdx, rcx
    jne .iwu_chk_msg
    xor edx, edx
    jmp .iwu_msg_ok
.iwu_chk_msg:
    V_TEST_PTR rdx, rcx
    ja .iwu_bad_msg
    mov rax, [rdx + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .iwu_bad_msg
.iwu_msg_ok:
    mov rsi, [rdi + 16]         ; obj (any Value; None -> 0)
    LOAD_NONE rcx
    cmp rsi, rcx
    jne .iwu_obj_ok
    xor esi, esi
.iwu_obj_ok:
    mov rdi, [rdi]              ; exc
    extern traceback_print_unraisable_msg
    call traceback_print_unraisable_msg
    RET_NONE
    leave
    ret
.iwu_arity:
    SET_EXC exc_TypeError_type, "_write_unraisable() takes exactly 3 arguments"
    RET_NULL
    leave
    ret
.iwu_bad_exc:
    SET_EXC exc_TypeError_type, "_write_unraisable() argument 1 must be a BaseException instance"
    RET_NULL
    leave
    ret
.iwu_bad_msg:
    SET_EXC exc_TypeError_type, "_write_unraisable() argument 2 must be str or None"
.iwu_fail:
    RET_NULL
    leave
    ret
END_FUNC impcore_write_unraisable

;; ============================================================================
;; impcore_module_create() -> rax = the module object
;; ============================================================================
IMC_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
global impcore_module_create
DEF_FUNC impcore_module_create, IMC_FRAME
    push rbx
    push r12
    call dict_new
    mov r12, rax                ; MODULE_ADD_FUNC reads the dict from r12
    MODULE_ADD_FUNC impcore_create_builtin, imc_n_create_builtin
    MODULE_ADD_FUNC impcore_fix_co_filename, imc_n_fix_co_filename
    MODULE_ADD_FUNC impcore_acquire_lock, imc_n_acquire_lock
    MODULE_ADD_FUNC impcore_release_lock, imc_n_release_lock
    MODULE_ADD_FUNC impcore_lock_held, imc_n_lock_held
    MODULE_ADD_FUNC impcore_as_builtins, imc_n_as_builtins
    MODULE_ADD_FUNC impcore_make_union, imc_n_make_union
    MODULE_ADD_FUNC impcore_register_type_alias_type, imc_n_reg_type_alias
    MODULE_ADD_FUNC impcore_write_unraisable, imc_n_write_unraisable
    MODULE_ADD_FUNC impcore_find_frozen, imc_n_find_frozen
    MODULE_ADD_FUNC impcore_frozen_module_names, imc_n_frozen_names
    MODULE_ADD_FUNC impcore_override_frozen_modules, imc_n_override_frozen
    extern xx_xid_get
    extern xx_xid_restore
    MODULE_ADD_FUNC xx_xid_get, imc_n_xid_get
    MODULE_ADD_FUNC xx_xid_restore, imc_n_xid_restore

    ; Expose -u / PYTHONUNBUFFERED flag to _io._init_stdio()
    extern main_unbuffered
    extern bool_true
    extern bool_false
    CSTRING rdi, "_unbuffered"
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, r12
    mov rsi, rbx
    lea rdx, [rel bool_false]
    cmp byte [rel main_unbuffered], 0
    je .imc_unbuf_set
    lea rdx, [rel bool_true]
.imc_unbuf_set:
    call dict_set               ; err: str key on fresh module dict cannot fail
    mov rdi, rbx
    call obj_decref

    lea rdi, [rel imc_name]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    push rax
    push rax
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call obj_decref
    pop rax
    pop rcx
    pop r12
    pop rbx
    leave
    ret
END_FUNC impcore_module_create

;; ============================================================================
;; Native reentrant global import lock (_imp.acquire_lock / release_lock /
;; lock_held) with CPython-compatible fork semantics.
;;
;; Held by one thread at a time with recursion count in imp_lock_level.
;; Contended waits detach from STW (ALLOW_THREADS_BEGIN/END) before sleeping
;; on SYS_futex so GC never deadlocks while a thread waits for an import.
;; ============================================================================

;; native_mod_acquire() / native_mod_release() -> void
;; Reentrant process-wide lock held briefly while populating pristine module
;; templates in native_builtin_cache.  Distinct from per-interpreter imp_lock
;; so holding _imp.acquire_lock() in one interpreter never blocks create().
DEF_FUNC_LOCAL native_mod_acquire, 16
    mov rcx, [gs:ThreadState.ts_self]
    cmp [rel native_mod_owner], rcx
    jne .nma_acquire
    inc qword [rel native_mod_level]
    leave
    ret
.nma_acquire:
    xor eax, eax
    mov edx, 1
    lock cmpxchg [rel native_mod_word], edx
    jz .nma_owned
    ALLOW_THREADS_BEGIN
.nma_wait:
    mov eax, 2
    xchg [rel native_mod_word], eax
    test eax, eax
    jz .nma_slow_done
    mov eax, SYS_futex
    lea rdi, [rel native_mod_word]
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, 2
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    jmp .nma_wait
.nma_slow_done:
    ALLOW_THREADS_END
    mov rcx, [gs:ThreadState.ts_self]
.nma_owned:
    mov [rel native_mod_owner], rcx
    mov qword [rel native_mod_level], 1
    leave
    ret
END_FUNC native_mod_acquire

;; native_mod_release() -> void
DEF_FUNC_LOCAL native_mod_release
    mov rcx, [gs:ThreadState.ts_self]
    cmp [rel native_mod_owner], rcx
    jne .nmr_done
    dec qword [rel native_mod_level]
    jnz .nmr_done
    mov qword [rel native_mod_owner], 0
    xor eax, eax
    xchg [rel native_mod_word], eax
    cmp eax, 2
    jne .nmr_done
    mov eax, SYS_futex
    lea rdi, [rel native_mod_word]
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
.nmr_done:
    leave
    ret
END_FUNC native_mod_release

;; imp_acquire_lock() -> void (per-interpreter reentrant import lock)
DEF_FUNC_LOCAL imp_acquire_lock, 16
    mov r8, [gs:ThreadState.interp]
    mov rcx, [gs:ThreadState.ts_self]
    cmp [r8 + InterpState.imp_lock_owner], rcx
    jne .ial_acquire
    inc qword [r8 + InterpState.imp_lock_level]
    leave
    ret
.ial_acquire:
    xor eax, eax
    mov edx, 1
    lock cmpxchg [r8 + InterpState.imp_lock_word], edx
    jz .ial_owned
    ALLOW_THREADS_BEGIN
.ial_wait:
    mov r8, [gs:ThreadState.interp]
    mov eax, 2
    xchg [r8 + InterpState.imp_lock_word], eax
    test eax, eax
    jz .ial_slow_done
    mov eax, SYS_futex
    lea rdi, [r8 + InterpState.imp_lock_word]
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, 2
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
    jmp .ial_wait
.ial_slow_done:
    ALLOW_THREADS_END
    mov r8, [gs:ThreadState.interp]
    mov rcx, [gs:ThreadState.ts_self]
.ial_owned:
    mov [r8 + InterpState.imp_lock_owner], rcx
    mov qword [r8 + InterpState.imp_lock_level], 1
    leave
    ret
END_FUNC imp_acquire_lock

;; imp_release_lock() -> eax = 0 on success, -1 if current thread does not hold it
DEF_FUNC_LOCAL imp_release_lock
    mov r8, [gs:ThreadState.interp]
    mov rcx, [gs:ThreadState.ts_self]
    cmp [r8 + InterpState.imp_lock_owner], rcx
    jne .irl_not_held
    dec qword [r8 + InterpState.imp_lock_level]
    jnz .irl_ok
    mov qword [r8 + InterpState.imp_lock_owner], 0
    xor eax, eax
    xchg [r8 + InterpState.imp_lock_word], eax
    cmp eax, 2
    jne .irl_ok
    mov eax, SYS_futex
    lea rdi, [r8 + InterpState.imp_lock_word]
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    xor r8d, r8d
    xor r9d, r9d
    syscall
.irl_ok:
    xor eax, eax
    leave
    ret
.irl_not_held:
    mov eax, -1
    leave
    ret
END_FUNC imp_release_lock

;; imp_fork_before() -> void (acquire import lock before fork)
DEF_FUNC_BARE imp_fork_before
    jmp imp_acquire_lock
END_FUNC imp_fork_before

;; imp_fork_after_parent() -> void (release import lock in parent after fork)
DEF_FUNC imp_fork_after_parent
    call imp_release_lock
    leave
    ret
END_FUNC imp_fork_after_parent

;; imp_fork_after_child() -> void
;; Reset lock futex in child and preserve pre-fork recursion count (level - 1),
;; matching CPython's _PyImport_ReInitLock.
DEF_FUNC_BARE imp_fork_after_child
    mov dword [rel native_mod_word], 0
    mov qword [rel native_mod_owner], 0
    mov qword [rel native_mod_level], 0
    mov r8, [gs:ThreadState.interp]
    mov rax, [r8 + InterpState.imp_lock_level]
    cmp rax, 1
    ja .ifac_nested
    mov dword [r8 + InterpState.imp_lock_word], 0
    mov qword [r8 + InterpState.imp_lock_owner], 0
    mov qword [r8 + InterpState.imp_lock_level], 0
    ret
.ifac_nested:
    dec rax
    mov dword [r8 + InterpState.imp_lock_word], 1
    mov rcx, [gs:ThreadState.ts_self]
    mov [r8 + InterpState.imp_lock_owner], rcx
    mov [r8 + InterpState.imp_lock_level], rax
    ret
END_FUNC imp_fork_after_child

;; impcore_acquire_lock(args, nargs) -> None
;; Fails: 0
DEF_FUNC_LOCAL impcore_acquire_lock
    test rsi, rsi
    jnz .ical_arity
    call imp_acquire_lock
    RET_NONE
    leave
    ret
.ical_arity:
    FAIL exc_TypeError_type, "acquire_lock() takes no arguments", .ical_fail
.ical_fail:
    RET_NULL
    leave
    ret
END_FUNC impcore_acquire_lock

;; impcore_release_lock(args, nargs) -> None
;; Fails: 0
DEF_FUNC_LOCAL impcore_release_lock
    test rsi, rsi
    jnz .icrl_arity
    call imp_release_lock
    test eax, eax
    js .icrl_not_held
    RET_NONE
    leave
    ret
.icrl_arity:
    FAIL exc_TypeError_type, "release_lock() takes no arguments", .icrl_fail
.icrl_not_held:
    extern exc_RuntimeError_type
    FAIL exc_RuntimeError_type, "not holding the import lock", .icrl_fail
.icrl_fail:
    RET_NULL
    leave
    ret
END_FUNC impcore_release_lock

;; impcore_lock_held(args, nargs) -> bool
;; Fails: 0
DEF_FUNC_LOCAL impcore_lock_held
    test rsi, rsi
    jnz .iclh_arity
    xor eax, eax
    INTERP_GET rcx, imp_lock_owner
    test rcx, rcx
    setne al
    RET_BOOL_RAX
    leave
    ret
.iclh_arity:
    FAIL exc_TypeError_type, "lock_held() takes no arguments", .iclh_fail
.iclh_fail:
    RET_NULL
    leave
    ret
END_FUNC impcore_lock_held

;; ============================================================================
;; Frozen module table helpers (bootstrap, stdlib, test)
;; Entry layout (40 bytes, frozen_tables.asm):
;;   +0  name (cstr, 0 = sentinel)
;;   +8  data (bytes ptr)
;;   +16 size (qword)
;;   +24 origname (cstr, or 0)
;;   +32 is_package (qword 0 or 1)
;; ============================================================================
FZ_NAME     equ 0
FZ_DATA     equ 8
FZ_SIZE     equ 16
FZ_ORIG     equ 24
FZ_ISPKG    equ 32
FZ_STRIDE   equ 40

;; imp_use_frozen() -> eax = 1 if non-bootstrap frozen modules are active, else 0
DEF_FUNC_BARE_LOCAL imp_use_frozen
    mov rax, [rel frozen_modules_override]
    test rax, rax
    jg .yes
    jl .no
    cmp byte [rel frozen_modules_disabled], 0
    jne .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC imp_use_frozen

;; imp_scan_frozen_table(rdi = table ptr, rsi = name cstr) -> rax = entry ptr or 0
ISF_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL imp_scan_frozen_table, ISF_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
.loop:
    mov rdi, [rbx + FZ_NAME]
    test rdi, rdi
    jz .not_found
    mov rsi, r12
    call ap_strcmp
    test eax, eax
    jz .found
    add rbx, FZ_STRIDE
    jmp .loop
.found:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.not_found:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC imp_scan_frozen_table

;; imp_lookup_frozen(rdi = name cstr) -> rax = entry ptr or 0
ILF_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL imp_lookup_frozen, ILF_FRAME
    push rbx
    mov rbx, rdi
    lea rdi, [rel frozen_bootstrap_table]
    mov rsi, rbx
    call imp_scan_frozen_table
    test rax, rax
    jnz .done
    call imp_use_frozen
    test eax, eax
    jz .not_found
    lea rdi, [rel frozen_stdlib_table]
    mov rsi, rbx
    call imp_scan_frozen_table
    test rax, rax
    jnz .done
    lea rdi, [rel frozen_test_table]
    mov rsi, rbx
    call imp_scan_frozen_table
    jmp .done
.not_found:
    xor eax, eax
.done:
    pop rbx
    leave
    ret
END_FUNC imp_lookup_frozen

;; impcore_find_frozen(args, nargs) -> (bytes|None, bool, str|None) or None
;; Fails: 0
;; (name, withdata) -> lookup frozen entry; None if absent or embedded NUL.
IFF_ENTRY equ 8
IFF_WDATA equ 16
IFF_DATA  equ 24
IFF_ORIG  equ 32
IFF_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL impcore_find_frozen, IFF_FRAME
    cmp rsi, 2
    jne .iff_arity
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .iff_type
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    je .iff_str_ok
    push rdi
    push rax
    mov rdi, rcx
    mov rsi, rdx
    call type_is_subtype
    mov ecx, eax
    pop rax
    pop rdi
    test ecx, ecx
    jz .iff_type
.iff_str_ok:
    ; Save name ptr in IFF_ENTRY temporarily, evaluate withdata truthiness
    mov [rbp - IFF_ENTRY], rax
    mov rdi, [rdi + 8]
    call obj_is_true
    ERR_M1 .iff_fail
    mov [rbp - IFF_WDATA], rax
    ; Reject embedded NUL bytes: treat as not found
    mov rdi, [rbp - IFF_ENTRY]
    mov rcx, [rdi + PyStrObject.ob_size]
    lea rsi, [rdi + PyStrObject.data]
    xor edx, edx
.iff_nul_chk:
    cmp rdx, rcx
    jae .iff_lookup
    cmp byte [rsi + rdx], 0
    je .iff_none
    inc rdx
    jmp .iff_nul_chk
.iff_lookup:
    mov rdi, rsi
    call imp_lookup_frozen
    test rax, rax
    jz .iff_none
    mov [rbp - IFF_ENTRY], rax
    ; Item 0: bytes_from_data if withdata else None
    cmp qword [rbp - IFF_WDATA], 0
    je .iff_data_none
    mov rdi, [rax + FZ_DATA]
    mov rsi, [rax + FZ_SIZE]
    call bytes_from_data
    mov [rbp - IFF_DATA], rax
    jmp .iff_orig
.iff_data_none:
    LOAD_NONE rax
    INCREF rax
    mov [rbp - IFF_DATA], rax
.iff_orig:
    ; Item 2: origname str or None
    mov rax, [rbp - IFF_ENTRY]
    mov rdi, [rax + FZ_ORIG]
    test rdi, rdi
    jz .iff_orig_none
    call str_from_cstr_heap
    mov [rbp - IFF_ORIG], rax
    jmp .iff_pack
.iff_orig_none:
    LOAD_NONE rax
    INCREF rax
    mov [rbp - IFF_ORIG], rax
.iff_pack:
    mov edi, 3
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - IFF_DATA]
    mov [rcx], rdx
    mov r8, [rbp - IFF_ENTRY]
    lea rdx, [rel bool_false]
    cmp qword [r8 + FZ_ISPKG], 0
    je .iff_ispkg_set
    lea rdx, [rel bool_true]
.iff_ispkg_set:
    INCREF rdx
    mov [rcx + 8], rdx
    mov rdx, [rbp - IFF_ORIG]
    mov [rcx + 16], rdx
    leave
    ret
.iff_none:
    RET_NONE
    leave
    ret
.iff_arity:
    FAIL exc_TypeError_type, "find_frozen() takes exactly 2 arguments", .iff_fail
.iff_type:
    FAIL exc_TypeError_type, "find_frozen() argument 1 must be str", .iff_fail
.iff_fail:
    RET_NULL
    leave
    ret
END_FUNC impcore_find_frozen

;; imp_append_table_names(rdi = list, rsi = table ptr) -> void
IAT_LIST  equ 8
IAT_CUR   equ 16
IAT_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL imp_append_table_names, IAT_FRAME
    mov [rbp - IAT_LIST], rdi
    mov [rbp - IAT_CUR], rsi
.loop:
    mov rax, [rbp - IAT_CUR]
    mov rdi, [rax + FZ_NAME]
    test rdi, rdi
    jz .done
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - IAT_LIST]
    mov rsi, rax
    call list_append          ; err: fresh list not being sorted
    add rsp, 8
    pop rdi
    call obj_decref
    add qword [rbp - IAT_CUR], FZ_STRIDE
    jmp .loop
.done:
    leave
    ret
END_FUNC imp_append_table_names

;; impcore_frozen_module_names(args, nargs) -> list[str]
;; Fails: 0
IFN_LIST  equ 8
IFN_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL impcore_frozen_module_names, IFN_FRAME
    test rsi, rsi
    jnz .ifn_arity
    xor edi, edi
    call list_new
    mov [rbp - IFN_LIST], rax
    mov rdi, rax
    lea rsi, [rel frozen_bootstrap_table]
    call imp_append_table_names
    call imp_use_frozen
    test eax, eax
    jz .ifn_done
    mov rdi, [rbp - IFN_LIST]
    lea rsi, [rel frozen_stdlib_table]
    call imp_append_table_names
    mov rdi, [rbp - IFN_LIST]
    lea rsi, [rel frozen_test_table]
    call imp_append_table_names
.ifn_done:
    mov rax, [rbp - IFN_LIST]
    leave
    ret
.ifn_arity:
    FAIL exc_TypeError_type, "_frozen_module_names() takes no arguments", .ifn_fail
.ifn_fail:
    RET_NULL
    leave
    ret
END_FUNC impcore_frozen_module_names

;; impcore_override_frozen_modules(args, nargs) -> None
;; Fails: 0
DEF_FUNC_LOCAL impcore_override_frozen_modules
    cmp rsi, 1
    jne .iof_arity
    mov rdi, [rdi]
    V_IS_INT rdi, rax
    jae .iof_ok
    V_TEST_PTR rdi, rax
    ja .iof_type
    push rdi
    sub rsp, 8
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel int_type]
    call type_is_subtype
    add rsp, 8
    pop rdi
    test eax, eax
    jz .iof_type
.iof_ok:
    call int_to_i64
    mov [rel frozen_modules_override], rax
    RET_NONE
    leave
    ret
.iof_arity:
    FAIL exc_TypeError_type, "_override_frozen_modules_for_tests() takes exactly one argument", .iof_fail
.iof_type:
    FAIL exc_TypeError_type, "_override_frozen_modules_for_tests() argument must be int", .iof_fail
.iof_fail:
    RET_NULL
    leave
    ret
END_FUNC impcore_override_frozen_modules

section .bss
icb_dirs: resq 1               ; [the stand-ins directory], made once
global native_builtin_cache
native_builtin_cache: resq 1   ; process-wide pristine template modules
alignb 4
native_mod_word:  resd 1       ; futex for native_builtin_cache template creation
alignb 8
native_mod_owner: resq 1
native_mod_level: resq 1

section .rodata
imc_name:               db "_impcore", 0
imc_n_create_builtin:   db "create_builtin", 0
imc_n_fix_co_filename:  db "fix_co_filename", 0
imc_n_acquire_lock:     db "acquire_lock", 0
imc_n_release_lock:     db "release_lock", 0
imc_n_lock_held:        db "lock_held", 0
imc_n_as_builtins:      db "_as_builtins", 0
imc_n_make_union:       db "_make_union", 0
imc_n_reg_type_alias:   db "_register_type_alias_type", 0
imc_n_xid_get:          db "_get_crossinterp_data", 0
imc_n_xid_restore:      db "_restore_crossinterp_data", 0
imc_n_write_unraisable: db "_write_unraisable", 0
imc_n_find_frozen:      db "find_frozen", 0
imc_n_frozen_names:     db "frozen_module_names", 0
imc_n_override_frozen:  db "override_frozen_modules", 0
