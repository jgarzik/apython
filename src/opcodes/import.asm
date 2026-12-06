; opcodes/import.asm - IMPORT_NAME and IMPORT_FROM opcode handlers

%include "macros.inc"
%include "object.inc"
section .text.hot

extern dict_get
extern import_module_level
extern builtin_import_key
extern builtin_import_obj
extern obj_as_index
extern obj_call_n
extern obj_decref
extern set_exception
extern exc_ImportError_type
extern str_from_cstr_heap
extern str_type
extern opcode_table
extern eval_exception_unwind

;; ============================================================================
;; op_import_name(ecx = name_idx, stack: level, fromlist -> module) -> DISPATCH
;;
;; Stack in: [level, fromlist] (TOS = fromlist, TOS1 = level)
;; Stack out: [module]
;;
;; Mirrors CPython Python/ceval.c::import_name: looks up __import__ in
;; frame.builtins; takes the fast native import_module_level path when it is
;; the default builtin, or calls custom __import__(name, globals, locals,
;; fromlist, level) when overridden.
;; ============================================================================
OIN_NAME     equ 8
OIN_FROMLIST equ 16
OIN_LEVEL    equ 24
OIN_FUNC     equ 32
OIN_ARG4     equ 40          ; args[4] = level Value
OIN_ARG3     equ 48          ; args[3] = fromlist Value
OIN_ARG2     equ 56          ; args[2] = locals Value
OIN_ARG1     equ 64          ; args[1] = globals Value
OIN_ARG0     equ 72          ; args[0] = name Value (lowest addr)
OIN_FRAME    equ 72          ; + 0 pushes, entered 16-aligned -> push rbp + 72 = 80 (16-aligned)

DEF_FUNC op_import_name, OIN_FRAME
    PUBLISH_FRAME
    ; Get module name from co_names[ecx] (payload array: 8-byte stride)
    shl ecx, 3
    LOAD_CO_NAMES rax
    mov rax, [rax + rcx]        ; name_str from co_names
    mov [rbp - OIN_NAME], rax

    ; Pop fromlist (TOS) and level (TOS1) as raw Values
    VPOP rax
    mov [rbp - OIN_FROMLIST], rax
    VPOP rax
    mov [rbp - OIN_LEVEL], rax
    mov qword [rbp - OIN_FUNC], 0

    ; Both operands are owned by this frame now.
    PUBLISH_SP_VM

    ; Look up __import__ in frame.builtins (CPython import_name).
    mov rdi, [r12 + PyFrame.builtins]
    test rdi, rdi
    jz .oin_no_import
    mov rsi, [rel builtin_import_key]
    extern ns_mapping_get
    call ns_mapping_get         ; err: checked via ERR_PENDING and test rax
    ERR_PENDING .oin_unwind
    test rax, rax
    jz .oin_no_import
    mov [rbp - OIN_FUNC], rax

    ; Fast path when builtins.__import__ has not been overridden
    cmp rax, [rel builtin_import_obj]
    jne .oin_custom_import

    ; Release owned lookup ref (immortal, no-op)
    mov qword [rbp - OIN_FUNC], 0
    DECREF_V_VM rax, rcx

    ; Decode level via __index__
    mov rdi, [rbp - OIN_LEVEL]
    call obj_as_index
    ERR_M1 .oin_unwind

    mov rdi, [rbp - OIN_NAME]
    mov rsi, [r12 + PyFrame.globals]
    mov rdx, [rbp - OIN_FROMLIST]
    mov rcx, rax                ; level
    call import_module_level
    ERR_NULL .oin_unwind
    jmp .oin_push_done

.oin_custom_import:
    ; Call custom __import__(name, globals, locals_or_None, fromlist, level)
    mov rax, [rbp - OIN_NAME]
    mov [rbp - OIN_ARG0], rax
    mov rax, [r12 + PyFrame.globals]
    test rax, rax
    jnz .oin_have_globs
    LOAD_NONE rax
.oin_have_globs:
    mov [rbp - OIN_ARG1], rax
    mov rax, [r12 + PyFrame.locals]
    test rax, rax
    jnz .oin_have_locs
    LOAD_NONE rax
.oin_have_locs:
    mov [rbp - OIN_ARG2], rax
    mov rax, [rbp - OIN_FROMLIST]
    mov [rbp - OIN_ARG3], rax
    mov rax, [rbp - OIN_LEVEL]
    mov [rbp - OIN_ARG4], rax

    mov rdi, [rbp - OIN_FUNC]
    lea rsi, [rbp - OIN_ARG0]
    mov edx, 5
    call obj_call_n
    ERR_NULL .oin_unwind

.oin_push_done:
    ; Release fromlist, level, and custom import func (if any)
    push rax
    sub rsp, 8
    mov rdi, [rbp - OIN_FUNC]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - OIN_FROMLIST]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - OIN_LEVEL]
    DECREF_V_VM rdi, rcx
    add rsp, 8
    pop rax
    VPUSH rax
    leave
    DISPATCH

.oin_no_import:
    SET_EXC exc_ImportError_type, "__import__ not found"
.oin_unwind:
    mov rdi, [rbp - OIN_FUNC]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - OIN_FROMLIST]
    DECREF_V_VM rdi, rcx
    mov rdi, [rbp - OIN_LEVEL]
    DECREF_V_VM rdi, rcx
    leave
    jmp eval_exception_unwind
END_FUNC op_import_name


;; ============================================================================
;; import_module_dict(rdi = an object) -> rax = its mod_dict, or 0 when the
;;   object is not a module
;;
;; sys.modules is an ordinary dict and a program may put anything in it --
;; importlib's own import_fresh_module does.  Reading mod_dict off whatever
;; was there handed dict_get a field that belongs to some other struct: a
;; string's characters, in the crash that found this.
;; ============================================================================
extern module_type
DEF_FUNC_BARE import_module_dict
    V_TEST_PTR rdi, rax
    ja .imd_no                  ; a number, which sys.modules may also hold
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel module_type]
    cmp rax, rcx
    je .imd_yes
    ; A ModuleType SUBCLASS is a module too, and lib/ ships one.
    push rdi
    mov rdi, rax
    mov rsi, rcx
    extern type_is_subtype
    call type_is_subtype
    pop rdi
    test eax, eax
    jz .imd_no
.imd_yes:
    mov rax, [rdi + PyModuleObject.mod_dict]
    ret
.imd_no:
    xor eax, eax
    ret
END_FUNC import_module_dict

;; ============================================================================
;; op_import_from(ecx = name_idx, stack: module -> module, attr) -> DISPATCH
;;
;; Stack in: [module] (TOS = module, NOT popped)
;; Stack out: [module, attr]
;;
;; ecx = arg = index into co_names for attribute name
;;
;; If attr not found on module, tries importing <pkg_name>.<attr_name>
;; as a submodule (CPython submodule fallback).
;; ============================================================================
extern obj_incref

IF_ATTR  equ 8
IF2_MOD  equ 16
IF2_SUB  equ 24             ; the submodule the fallback loaded
IF2_T1   equ 40             ; the two temporaries the dotted-name concat used
IF2_T2   equ 48             ; to push and pop one at a time
IF2_FRAME equ 56            ; 40 was the aligned size; +16 keeps the parity

DEF_FUNC op_import_from, IF2_FRAME
    PUBLISH_FRAME
    ; Get attribute name from co_names[ecx] (payload array: 8-byte stride)
    shl ecx, 3
    LOAD_CO_NAMES rsi
    mov rsi, [rsi + rcx]       ; attr name_str
    mov [rbp - IF_ATTR], rsi

    ; Peek module (TOS, don't pop)
    VPEEK rdi
    mov [rbp - IF2_MOD], rdi

    ; Anything but an exact module -- six.moves is a ModuleType SUBCLASS
    ; whose names are lazy descriptors on the class -- takes the whole
    ; attribute protocol, as `obj.name` does; tp_getattr alone handed back
    ; the descriptor itself.  CPython's import_from is PyObject_GetAttr.
    ; sys.modules may hold anything at all, a number included, and a number
    ; has no ob_type to read: it takes the attribute protocol too.
    V_TEST_PTR rdi, rcx
    ja .if_any_object
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel module_type]
    cmp rax, rcx
    je .if_plain_module
.if_any_object:
    extern obj_getattr_opt
    call obj_getattr_opt
    ERR_PENDING_JUMP
    test rax, rax
    jz .if_try_submodule
    VPUSH rax
    leave
    DISPATCH
.if_plain_module:
    mov rdi, [rbp - IF2_MOD]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_getattr]
    test rax, rax
    jz .if_no_getattr

    ; Call tp_getattr(module, name_str)
    call rax
    GETATTR_HOOK_SKIP .if_ga_ok
    ERR_PENDING_JUMP
.if_ga_ok:
    test rax, rax
    jnz .if_got_attr

    ; tp_getattr returned NULL -- try dict_get directly.  A module's PEP 562
    ; __getattr__ reports "absent" by raising AttributeError, and CPython's
    ; import_from swallows that before trying the submodule of the same name:
    ; `from pkg import sub` must reach the submodule, not report what the hook
    ; said about a name that was never meant to be an attribute.
    extern import_clear_attr_error
    call import_clear_attr_error
    mov rdi, [rbp - IF2_MOD]
    call import_module_dict
    mov rdi, rax
    test rdi, rdi
    jz .if_try_submodule
    mov rsi, [rbp - IF_ATTR]
    call dict_get
    ERR_DICT_GET_JUMP
    test rax, rax
    jnz .if_found_in_dict
    jmp .if_try_submodule

.if_no_getattr:
    ; No tp_getattr — try dict_get on module dict
    mov rdi, [rbp - IF2_MOD]
    call import_module_dict
    mov rdi, rax
    test rdi, rdi
    jz .if_try_submodule
    mov rsi, [rbp - IF_ATTR]
    call dict_get
    ERR_DICT_GET_JUMP
    test rax, rax
    jnz .if_found_in_dict
    jmp .if_try_submodule

.if_found_in_dict:
    VPUSH rax
    leave
    DISPATCH

.if_got_attr:
    VPUSH rax
    leave
    DISPATCH

.if_try_submodule:
    ; Submodule fallback: construct "<pkg_name>.<attr_name>" and try importing
    ; Get module's __name__ from its dict
    ; Only a module can have one; whatever else sys.modules held has no
    ; mod_dict field to read.
    mov rdi, [rbp - IF2_MOD]
    call import_module_dict
    test rax, rax
    jz .if_error

    ; The attribute is not there, so it may be a SUBMODULE the package's own
    ; body never bound.  import_submodule_attr builds the dotted name, loads
    ; it, and binds it on the package -- which is also what IMPORT_STAR needs,
    ; and used not to have.
    mov rdi, [rbp - IF2_MOD]
    mov rsi, [rbp - IF_ATTR]
    extern import_submodule_attr
    call import_submodule_attr  ; err: 0 goes to .if_error, which hands on a pending exception first
    test rax, rax
    jz .if_error
    mov [rbp - IF2_SUB], rax

    ; import_find_and_load hands back a BORROWED reference -- sys.modules owns
    ; it -- and the value stack owns what it holds.
    mov rdi, [rbp - IF2_SUB]
    call obj_incref
    mov rax, [rbp - IF2_SUB]
    VPUSH_PTR rax
    leave
    DISPATCH

.if_error:
    ; A submodule whose body raised leaves its exception pending; reporting
    ; "cannot import name" over it would hide the real cause.
    cmp qword [r15 + ThreadState.current_exception], 0
    jne .propagate_from_exc
    PUBLISH_SP_VM
    mov rdi, [rbp - IF2_MOD]
    mov rsi, [rbp - IF_ATTR]
    call import_from_error
    ud2

.propagate_from_exc:
    PUBLISH_SP_VM
    leave
    jmp eval_exception_unwind
END_FUNC op_import_from

section .rodata
section .text.hot

;; ============================================================================
;; import_from_error(rdi = the module, rsi = the attribute name str)
;;     -> does not return
;;
;; CPython's ceval.c import_from names the attribute, the module, and where
;; the module came from:
;;
;;     cannot import name 'X' from 'm' (/path/to/m.py)
;;     cannot import name 'X' from 'm' (unknown location)
;;     cannot import name 'X' from '<unknown module name>' (unknown location)
;;
;; and sets .name to the module's __name__ and .path to its __file__, which is
;; how a caller distinguishes "no such module" from "that module has no such
;; name".  We raised a bare "cannot import name" with neither in it.
;;
;; and the fourth, when the module's __spec__._initializing says its body is
;; still running -- the shape of a circular import:
;;
;;     cannot import name 'X' from partially initialized module 'm' (most
;;     likely due to a circular import) (/path/to/m.py)
;;
;; %R of a str is its repr, but every name that can appear in an import
;; statement is an identifier and every __name__ a dotted one, so plain quotes
;; are exactly CPython's output rather than an approximation of it.
;; ============================================================================
IFE_ATTR  equ 8
IFE_MOD   equ 16
IFE_NAME  equ 24                ; __name__, if it is a str
IFE_PATH  equ 32                ; __file__, if it is a str
IFE_INIT  equ 40                ; 1 while the module is initializing
IFE_CAP   equ 1024
IFE_BUF   equ 48 + IFE_CAP
IFE_FRAME equ IFE_BUF           ; + 0 pushes, and IFE_BUF is a multiple of 16
DEF_FUNC_LOCAL import_from_error, IFE_FRAME
    mov [rbp - IFE_MOD], rdi
    mov [rbp - IFE_ATTR], rsi
    mov qword [rbp - IFE_NAME], 0
    mov qword [rbp - IFE_PATH], 0
    mov qword [rbp - IFE_INIT], 0

    mov rdi, [rbp - IFE_MOD]
    call import_module_dict
    test rax, rax
    jz .ife_build
    mov [rbp - IFE_MOD], rax        ; the dict from here on

    mov rdi, rax
    CSTRING rsi, "__name__"
    call ife_str_field
    mov [rbp - IFE_NAME], rax
    mov rdi, [rbp - IFE_MOD]
    CSTRING rsi, "__file__"
    call ife_str_field
    mov [rbp - IFE_PATH], rax
    mov rdi, [rbp - IFE_MOD]
    call ife_initializing
    mov [rbp - IFE_INIT], rax

.ife_build:
    lea rdi, [rbp - IFE_BUF]
    xor ecx, ecx
    CSTRING rdx, "cannot import name '"
    call ife_cat_z
    mov rdx, [rbp - IFE_ATTR]
    call ife_cat_str
    CSTRING rdx, "' from '"
    cmp qword [rbp - IFE_INIT], 0
    je .ife_from
    CSTRING rdx, "' from partially initialized module '"
.ife_from:
    call ife_cat_z
    mov rdx, [rbp - IFE_NAME]
    test rdx, rdx
    jz .ife_no_name
    call ife_cat_str
    jmp .ife_after_name
.ife_no_name:
    CSTRING rdx, "<unknown module name>"
    call ife_cat_z
.ife_after_name:
    CSTRING rdx, "' ("
    cmp qword [rbp - IFE_INIT], 0
    je .ife_open
    CSTRING rdx, "' (most likely due to a circular import) ("
.ife_open:
    call ife_cat_z
    mov rdx, [rbp - IFE_PATH]
    test rdx, rdx
    jz .ife_no_path
    call ife_cat_str
    jmp .ife_after_path
.ife_no_path:
    CSTRING rdx, "unknown location"
    call ife_cat_z
.ife_after_path:
    CSTRING rdx, ")"
    call ife_cat_z
    mov byte [rdi + rcx], 0

    lea rdi, [rel exc_ImportError_type]
    lea rsi, [rbp - IFE_BUF]
    mov rdx, [rbp - IFE_NAME]
    mov rcx, [rbp - IFE_PATH]
    mov r8, [rbp - IFE_ATTR]        ; name_from (borrowed from co_names)
    mov r9d, 1                      ; own name & path from ife_str_field
    extern exc_raise_import_from
    call exc_raise_import_from
    ud2
END_FUNC import_from_error

;; ============================================================================
;; ife_str_field(rdi = a dict, rsi = key C string) -> rax = the value when it
;;     is a str, else 0
;;
;; A non-str answers 0, because CPython requires a str for both __name__ and
;; __file__ and falls back to its "unknown" wording otherwise -- a module whose
;; __file__ someone set to an int must not reach the message builder as a
;; pointer.
;; ============================================================================
ISF_DICT  equ 8
ISF_KEY   equ 16
ISF_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ife_str_field, ISF_FRAME
    push rbx
    mov [rbp - ISF_DICT], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    test rax, rax
    jz .isf_none
    mov [rbp - ISF_KEY], rax
    mov rdi, [rbp - ISF_DICT]
    mov rsi, rax
    call dict_get                   ; a Value; 0 is the miss
    ERR_DICT_GET_JUMP
    mov rbx, rax
    mov rdi, [rbp - ISF_KEY]
    call obj_decref
    test rbx, rbx
    jz .isf_none
    V_TEST_PTR rbx, rax
    ja .isf_none                    ; an immediate is not a str
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .isf_drop_none
    mov rax, rbx
    pop rbx
    leave
    ret
.isf_drop_none:
    mov rdi, rbx
    call obj_decref
.isf_none:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ife_str_field

;; ============================================================================
;; ife_cat_str(rdi = buffer, rcx = offset, rdx = a PyStrObject) -> rcx advanced
;;
;; Clobbers rax, rsi, r8 and rdx only.  rdi and rcx are the running buffer and
;; offset the caller keeps across a whole run of these, and every other
;; register it holds survives -- the message builder relies on that.
;; ============================================================================
DEF_FUNC_BARE_LOCAL ife_cat_str
    mov rsi, [rdx + PyStrObject.ob_size]
    lea rdx, [rdx + PyStrObject.data]
    jmp ife_cat_n
END_FUNC ife_cat_str

;; ============================================================================
;; ife_cat_z(rdi = buffer, rcx = offset, rdx = NUL-terminated source)
;;     -> rcx advanced.  Same register contract as ife_cat_str.
;; ============================================================================
DEF_FUNC_BARE_LOCAL ife_cat_z
    xor esi, esi
.measure:
    cmp byte [rdx + rsi], 0
    je ife_cat_n
    inc rsi
    jmp .measure
END_FUNC ife_cat_z

;; ============================================================================
;; ife_initializing(rdi = a module dict) -> rax = 1 while its body runs, else 0
;;
;; CPython's _PyModuleSpec_IsInitializing: getattr(__spec__, "_initializing",
;; False), and true.  importlib sets it around the module body.
;; ============================================================================
IFI_SPEC  equ 8
IFI_KEY   equ 16
IFI_DICT  equ 24
IFI_FRAME equ 32
DEF_FUNC_LOCAL ife_initializing, IFI_FRAME
    mov [rbp - IFI_DICT], rdi
    CSTRING rdi, "__spec__"
    call str_from_cstr_heap
    mov [rbp - IFI_KEY], rax
    mov rdi, [rbp - IFI_DICT]
    mov rsi, rax
    call dict_get
    ERR_DICT_GET_JUMP
    mov [rbp - IFI_SPEC], rax
    mov rdi, [rbp - IFI_KEY]
    call obj_decref
    mov rdi, [rbp - IFI_SPEC]
    test rdi, rdi
    jz .ifi_no
    V_TEST_PTR rdi, rax
    ja .ifi_no
    CSTRING rdi, "_initializing"
    call str_from_cstr_heap
    mov [rbp - IFI_KEY], rax
    mov rdi, [rbp - IFI_SPEC]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - IFI_SPEC]
    call obj_decref             ; drop owned __spec__ from dict_get
    add rsp, 8
    pop rax
    mov [rbp - IFI_SPEC], rax
    mov rdi, [rbp - IFI_KEY]
    call obj_decref
    mov rdi, [rbp - IFI_SPEC]
    test rdi, rdi
    jz .ifi_no
    extern obj_is_true
    call obj_is_true
    ERR_M1_JUMP                 ; __bool__ or __len__ raised
    mov [rbp - IFI_KEY], rax
    mov rdi, [rbp - IFI_SPEC]
    DECREF_V rdi, rcx
    mov rax, [rbp - IFI_KEY]
    test eax, eax
    setnz al
    movzx eax, al
    leave
    ret
.ifi_no:
    xor eax, eax
    leave
    ret
END_FUNC ife_initializing

;; ============================================================================
;; ife_cat_n(rdi = buffer, rcx = offset, rdx = source, rsi = length)
;;     -> rcx advanced.  Same register contract as ife_cat_str.
;;
;; Stops at IFE_CAP - 8, leaving room for the closing ")" and the NUL that
;; import_from_error writes unconditionally, so a very long __file__ truncates
;; the path rather than the message's shape.
;; ============================================================================
DEF_FUNC_BARE_LOCAL ife_cat_n
    xor eax, eax
.loop:
    cmp rax, rsi
    jae .done
    cmp rcx, IFE_CAP - 8
    jae .done
    mov r8b, [rdx + rax]
    mov [rdi + rcx], r8b
    inc rax
    inc rcx
    jmp .loop
.done:
    ret
END_FUNC ife_cat_n
