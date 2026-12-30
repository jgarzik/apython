; sysmod.asm - sys module initialization
; Creates the sys module with standard attributes

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "clinic.inc"

extern dict_get_str
extern dict_set
extern dict_set_str
extern ap_strlen
extern obj_decref
extern obj_incref
extern str_data_cmp
extern ap_strcmp
extern str_from_cstr_heap
extern str_new
extern str_type
extern int_to_i64
extern none_singleton
extern bool_true
extern bool_false
extern dict_new
extern str_intern
extern str_intern_cstr
extern list_new
extern list_append
extern tuple_new
extern module_new
extern obj_call_n
extern dunder_call_1
extern fileobj_new
extern builtin_func_new
extern set_exception

;; SYS_ADD_FUNC impl, name -- the module dict is in r15 here, not r12, so
;; MODULE_ADD_FUNC does not fit; this is the same four steps.
%macro SYS_ADD_FUNC 2
    lea rdi, [rel %1]
    lea rsi, [rel %2]
    call builtin_func_new
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rbp - SMI_S1], rax
    lea rdi, [rel %2]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref
%endmacro

%macro SYS_ADD_FUNC_KW 2
    lea rdi, [rel %1]
    lea rsi, [rel %2]
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rbp - SMI_S1], rax
    lea rdi, [rel %2]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref
%endmacro

;; SYS_ADD_FUNC_ALIAS impl, name, alias -- the same object under two names.
;; sys.excepthook and sys.__excepthook__ ARE the same object in CPython, and
;; code checks it: `sys.excepthook is sys.__excepthook__` is how a program
;; asks whether anything has replaced the hook.  Two SYS_ADD_FUNC calls made
;; two objects and that test was always False.
%macro SYS_ADD_FUNC_ALIAS_KW 3
    lea rdi, [rel %1]
    lea rsi, [rel %2]
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rbp - SMI_S1], rax
    lea rdi, [rel %2]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    lea rdi, [rel %3]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref
%endmacro

%macro SYS_ADD_FUNC_ALIAS 3
    lea rdi, [rel %1]
    lea rsi, [rel %2]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel %2]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    lea rdi, [rel %3]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref
%endmacro



;; SYS_ADD_INT name, value -- one integer attribute, the shape sys.maxsize is
;; written out in longhand below.
%macro SYS_ADD_INT 2
    mov rdi, %2
    call val_from_i64
    mov [rbp - SMI_S1], rax
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    DECREF_V rdi, rcx
%endmacro

;; SYS_ADD_OBJ name, obj_label -- one attribute bound to a static object.
%macro SYS_ADD_OBJ 2
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    lea rdx, [rel %2]
    call dict_set
    mov rdi, [rbp - SMI_S1]
    call obj_decref
%endmacro

;; SYS_ALIAS_SLOT name, slot -- a second name for an object already installed,
;; read back out of the .bss slot that remembers it.  sys.__stdout__ IS
;; sys.stdout in CPython, and code checks it the way it checks __excepthook__.
%macro SYS_ALIAS_SLOT 2
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rel %2]
    call dict_set
    mov rdi, [rbp - SMI_S1]
    call obj_decref
%endmacro

;; ============================================================================
;; sm_sort_names(rdi = a tuple of str) -> nothing; sorts it in place, by bytes
;;
;; An insertion sort over thirty-odd names, which is what it takes to keep
;; sys.builtin_module_names in CPython's order once two tables feed it.
;; ============================================================================
SSN_TUP   equ 8
SSN_N     equ 16
SSN_I     equ 24
SSN_J     equ 32
SSN_FRAME equ 48            ; + 1 push = 56... one word more to land right
DEF_FUNC_LOCAL sm_sort_names, 56        ; + 1 push = 64, 16-aligned
    push rbx
    mov rbx, rdi
    mov [rbp - SSN_TUP], rdi
    mov rax, [rdi + PyTupleObject.ob_size]
    mov [rbp - SSN_N], rax
    mov qword [rbp - SSN_I], 1
.ssn_outer:
    mov rax, [rbp - SSN_I]
    cmp rax, [rbp - SSN_N]
    jge .ssn_done
    mov [rbp - SSN_J], rax
.ssn_inner:
    cmp qword [rbp - SSN_J], 0
    jle .ssn_next
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov rdx, [rbp - SSN_J]
    mov rdi, [rcx + rdx*8 - 8]
    mov rsi, [rcx + rdx*8]
    add rdi, PyStrObject.data
    add rsi, PyStrObject.data
    call ap_strcmp
    test eax, eax
    jle .ssn_next
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov rdx, [rbp - SSN_J]
    mov rdi, [rcx + rdx*8 - 8]
    mov rsi, [rcx + rdx*8]
    mov [rcx + rdx*8 - 8], rsi
    mov [rcx + rdx*8], rdi
    dec qword [rbp - SSN_J]
    jmp .ssn_inner
.ssn_next:
    inc qword [rbp - SSN_I]
    jmp .ssn_outer
.ssn_done:
    pop rbx
    leave
    ret
END_FUNC sm_sort_names

;; ============================================================================
;; sys_module_init(int argc, char **argv) -> void
;; Initialize the sys module and register it in sys.modules
;; ============================================================================
SMI_ARGC  equ 8
SMI_ARGV  equ 16
SMI_TMP   equ 24            ; whichever object is being installed just now
SMI_S1    equ 32            ; S1..S4: short-lived temporaries (key strings,
SMI_S2    equ 40            ;   values being installed, argv loop state),
SMI_S3    equ 48            ;   indexed by nesting depth
SMI_S4    equ 56
SMI_FRAME equ 56            ; + 5 pushes = 96, 16-aligned


;; ============================================================================
;; sm_add_exe_paths(rdi = the sys module dict) -> nothing; seven names installed
;;
;; sys.executable, sys._base_executable, the four prefix names and
;; sys._stdlib_dir, all as pathconfig.asm worked them out: the executable
;; as it was invoked (a venv's bin/python, not what it links to), and the
;; prefix of the installation or build tree the binary belongs to.  site.py
;; moves sys.prefix and sys.exec_prefix to a venv's directory when it finds
;; a pyvenv.cfg; the base_ pair stays where the standard library is.
;;
;; sys.executable must be a real path: script_helper's
;; interpreter_requires_environment() spawns `[sys.executable, '-E', ...]`
;; and an empty one killed forty of CPython's test modules at import.
;; ============================================================================
SME_DICT  equ 8
SME_STR   equ 16            ; the string being installed under several names
SME_FRAME equ 16
DEF_FUNC_LOCAL sm_add_exe_paths, SME_FRAME
    mov [rbp - SME_DICT], rdi
    extern pc_executable, pc_prefix, pc_stdlib

    lea rdi, [rel pc_executable]
    call str_from_cstr_heap
    mov [rbp - SME_STR], rax
    ; sm_add_owned takes the reference it is handed, so every use but the last
    ; of each string needs one of its own.
    mov rdi, rax
    INCREF rdi
    CSTRING rdi, "executable"
    mov rsi, [rbp - SME_STR]
    mov rdx, [rbp - SME_DICT]
    call sm_add_owned
    CSTRING rdi, "_base_executable"
    mov rsi, [rbp - SME_STR]
    mov rdx, [rbp - SME_DICT]
    call sm_add_owned

    lea rdi, [rel pc_prefix]
    call str_from_cstr_heap
    mov [rbp - SME_STR], rax
    mov rdi, rax
    mov esi, 3
    extern obj_addref_bulk
    call obj_addref_bulk
    CSTRING rdi, "prefix"
    mov rsi, [rbp - SME_STR]
    mov rdx, [rbp - SME_DICT]
    call sm_add_owned
    CSTRING rdi, "exec_prefix"
    mov rsi, [rbp - SME_STR]
    mov rdx, [rbp - SME_DICT]
    call sm_add_owned
    CSTRING rdi, "base_prefix"
    mov rsi, [rbp - SME_STR]
    mov rdx, [rbp - SME_DICT]
    call sm_add_owned
    CSTRING rdi, "base_exec_prefix"
    mov rsi, [rbp - SME_STR]
    mov rdx, [rbp - SME_DICT]
    call sm_add_owned

    ; CPython's names the standard library, and platform reads it.
    lea rdi, [rel pc_stdlib]
    call str_from_cstr_heap
    mov rsi, rax
    CSTRING rdi, "_stdlib_dir"
    mov rdx, [rbp - SME_DICT]
    call sm_add_owned
    leave
    ret
END_FUNC sm_add_exe_paths

;; ============================================================================
;; sm_add_str(rdi = name cstr, rsi = value cstr, rdx = the module dict)
;;
;; One string attribute, interned from two C strings.  Open-coded it is
;; fifteen lines, and this file does it fifty-odd times; the prefix family is
;; where that started to hide which names were actually being set.
;; ============================================================================
;; SS_SET index, value -- fill one field of the structseq being built in rbx
;;
;; sys.flags and sys.float_info are assembled a field at a time, and the four
;; instructions that set one repeated forty-seven times.  The receiver is
;; always rbx and the index always the next integer, so the only thing worth
;; reading at a call site is which value goes where.
;;
;; `value` is a VALUE, not an integer: V_INT(n) for a literal, a register for
;; something computed.  Nothing generated here calls anything but
;; structseq_set, so rbx survives across the whole run.
;; ============================================================================
%macro SS_SET 2                 ; %1 = field index, %2 = the Value
    mov rdi, rbx
%if %1 == 0
    xor esi, esi
%else
    mov esi, %1
%endif
    mov rdx, %2
    call structseq_set
%endmacro

;; ============================================================================
;; sm_add_str(rdi = name cstr, rsi = val cstr, rdx = dict) -> void
SAS_DICT  equ 8
SAS_KEY   equ 16
SAS_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sm_add_str, SAS_FRAME
    push rbx
    mov [rbp - SAS_DICT], rdx
    mov rbx, rsi
    call str_from_cstr_heap             ; the key
    mov [rbp - SAS_KEY], rax
    mov rdi, rbx
    call str_from_cstr_heap             ; the value
    mov rbx, rax
    mov rdi, [rbp - SAS_DICT]
    mov rsi, [rbp - SAS_KEY]
    mov rdx, rax
    call dict_set_str                       ; takes its own reference to both
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - SAS_KEY]
    call obj_decref
    pop rbx
    leave
    ret
END_FUNC sm_add_str

;; ============================================================================
;; sm_add_owned(rdi = name cstr, rsi = the object, OWNED, rdx = module dict)
;;   -> nothing; the dict holds the object and the caller's reference is gone
;;
;; The counterpart to sm_add_str for a value that is built rather than spelled:
;; a fresh list or dict.  Open-coding it cost eight pushes and two pads each
;; time, and path_importer_cache was written out that way before there were
;; three more of them.
;; ============================================================================
SAO_DICT  equ 8
SAO_VAL   equ 16
SAO_KEY   equ 24
SAO_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sm_add_owned, SAO_FRAME
    push rbx
    mov [rbp - SAO_DICT], rdx
    mov [rbp - SAO_VAL], rsi
    call str_from_cstr_heap             ; the key
    mov [rbp - SAO_KEY], rax
    mov rdi, [rbp - SAO_DICT]
    mov rsi, rax
    mov rdx, [rbp - SAO_VAL]
    call dict_set_str                       ; takes its own reference to both
    mov rdi, [rbp - SAO_VAL]
    call obj_decref
    mov rdi, [rbp - SAO_KEY]
    call obj_decref
    pop rbx
    leave
    ret
END_FUNC sm_add_owned

;; sys_module_init(rdi = argc, rsi = argv) -> void
DEF_FUNC sys_module_init, SMI_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [rbp - SMI_ARGC], rdi          ; argc
    mov [rbp - SMI_ARGV], rsi         ; argv

    ; sys_int_max_str_digits defaults to 4300 in .data and may already have been
    ; overridden by -X int_max_str_digits or PYTHONINTMAXSTRDIGITS in main.asm.

    ; Create sys.modules dict
    call dict_new
    INTERP_SET sys_modules, rax, rcx
    mov r14, rax                ; r14 = modules dict

    ; Create sys module dict
    call dict_new
    mov r15, rax                ; r15 = sys dict

    ; --- sys.modules ---
    lea rdi, [rel sm_modules]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, r14
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.path ---
    ; Do not prepend a '' placeholder here: CPython leaves path0 out while
    ; site.py / sitecustomize.py run, and main inserts path0 at index 0 of the
    ; live sys.path list afterward (matching pymain_sys_path_add_path0).
    xor edi, edi                ; empty list
    call list_new
    mov [rel sys_path_list], rax
    mov r12, rax                ; r12 = sys.path list

    ; Store sys.path
    lea rdi, [rel sm_path]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, r12
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, r12            ; DECREF sys.path (dict_set INCREF'd)
    call obj_decref

    ; --- sys.argv ---
    xor edi, edi
    call list_new
    mov r13, rax                ; r13 = sys.argv list

    ; Populate sys.argv from process argv, starting at the *script*.  CPython's
    ; sys.argv[0] is the script, not the interpreter, so a script reading
    ; sys.argv[1] for its first argument was getting its own path.  main has
    ; already shifted argv past a -t if there was one, so index 1 is the script
    ; either way.
    mov rcx, [rbp - SMI_ARGC]         ; argc
    mov rdx, [rbp - SMI_ARGV]        ; argv
    mov ebx, 1                 ; i = 1: skip the interpreter
.argv_loop:
    cmp rbx, rcx
    jge .argv_done
    mov [rbp - SMI_S1], rcx
    mov [rbp - SMI_S2], rdx
    mov [rbp - SMI_S3], rbx

    mov rdi, [rdx + rbx * 8]  ; argv[i]
    call sys_decode_argv_cstr
    mov [rbp - SMI_S4], rax
    mov rdi, r13
    mov rsi, rax
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - SMI_S4]
    call obj_decref

    mov rbx, [rbp - SMI_S3]
    mov rdx, [rbp - SMI_S2]
    mov rcx, [rbp - SMI_S1]
    inc rbx
    jmp .argv_loop
.argv_done:

    lea rdi, [rel sm_argv]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, r13
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, r13            ; DECREF sys.argv (dict_set INCREF'd)
    call obj_decref

    ; --- sys.orig_argv ---
    ; Every token the process was started with, interpreter and flags
    ; included, where sys.argv starts at the script.  CPython's is how a
    ; program re-execs itself with the same options, and platform and
    ; multiprocessing both read it.  main shifts argv past the flags it
    ; consumed, so this is what is LEFT of the original -- the honest answer
    ; from here, and enough for the re-exec it exists for.
    xor edi, edi
    call list_new
    mov r13, rax
    extern main_orig_argc
    extern main_orig_argv
    mov rcx, [rel main_orig_argc]
    mov rdx, [rel main_orig_argv]
    test rdx, rdx
    jz .oargv_done              ; not started from main: nothing to report
    xor ebx, ebx                ; from index 0: the interpreter itself
.oargv_loop:
    cmp rbx, rcx
    jge .oargv_done
    mov [rbp - SMI_S1], rcx
    mov [rbp - SMI_S2], rdx
    mov [rbp - SMI_S3], rbx
    mov rdi, [rdx + rbx * 8]
    call sys_decode_argv_cstr
    mov [rbp - SMI_S4], rax
    mov rdi, r13
    mov rsi, rax
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - SMI_S4]
    call obj_decref
    mov rbx, [rbp - SMI_S3]
    mov rdx, [rbp - SMI_S2]
    mov rcx, [rbp - SMI_S1]
    inc rbx
    jmp .oargv_loop
.oargv_done:
    lea rdi, [rel sm_orig_argv]
    mov rsi, r13
    mov rdx, r15
    call sm_add_owned

    ; --- sys.maxsize ---
    mov rdi, 0x7fffffffffffffff
    call val_from_i64
    mov [rbp - SMI_S1], rax ; save value
    lea rdi, [rel sm_maxsize]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax               ; key = "maxsize" (str)
    mov rdx, [rbp - SMI_S1]         ; value (Value)
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref            ; DECREF key string
    mov rdi, [rbp - SMI_S1]
    DECREF_V rdi, rcx          ; DECREF boxed PyIntObject (0x7fffffffffffffff > 2^50)

    ; --- sys.platform ---
    lea rdi, [rel sm_linux]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_platform]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.version ---
    lea rdi, [rel sm_version_val]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_version]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.version_info (a struct sequence) ---
    ; It was a bare tuple, so type(sys.version_info).__name__ was 'tuple' and
    ; sys.version_info.major was an AttributeError.  platform.py and several
    ; stdlib modules read the names.
    extern version_info_type
    extern float_info_type
    extern int_info_type
    extern hash_info_type
    extern thread_info_type
    extern float_info_v0
    extern float_info_v3
    extern float_info_v8
    extern hash_info_v5
    extern thread_info_v0
    extern structseq_new
    extern structseq_set
    extern structseq_init_type
    lea rdi, [rel version_info_type]
    call structseq_init_type
    ; sys.UnraisableHookArgs, which sys.unraisablehook is handed.  Only the
    ; type needs registering; the instances are built one at a time by the
    ; unraisable printer.
    extern unraisable_args_type
    lea rdi, [rel unraisable_args_type]
    call structseq_init_type
    ; sys.asyncgen_hooks, which get_asyncgen_hooks answers with.  Only the type
    ; is registered here; an instance is built per call.
    extern asyncgen_hooks_type
    lea rdi, [rel asyncgen_hooks_type]
    call structseq_init_type
    lea rdi, [rel version_info_type]
    call structseq_new
    mov rbx, rax                ; rbx = the version_info object

    ; (3, 12, 16, 'final', 0): the release the vendored stdlib/ is, and so
    ; the behaviour this interpreter answers for.  version and hexversion say
    ; the same; pyvenv.cfg and every version gate in the stdlib read them.
    SS_SET 0, V_INT(3)
    SS_SET 1, V_INT(12)
    SS_SET 2, V_INT(16)
    lea rdi, [rel sm_final]
    call str_from_cstr_heap
    mov rdx, rax                ; structseq_set takes over the reference
    mov rdi, rbx
    mov esi, 3
    call structseq_set
    mov rdi, rbx
    mov esi, 4
    xor edx, edx
    V_PACK_I64 rdx, rcx
    call structseq_set

    lea rdi, [rel sm_version_info]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref

    ; --- sys.executable, sys._base_executable, and the four prefix names ---
    ; All six come from /proc/self/exe.  base_prefix and base_exec_prefix are
    ; what a virtualenv leaves pointing at the installation it was made from;
    ; with no virtualenv all four name the same place.  CPython's getopt,
    ; gettext and optparse read the base_ pair unconditionally, so their
    ; absence was an AttributeError at import rather than anything the program
    ; could ask about.
    mov rdi, r15
    call sm_add_exe_paths

    ; --- sys.platlibdir ---
    ; The directory name a platform puts its libraries in: "lib" by default,
    ; overridable via PYTHONPLATLIBDIR unless -E/-I was passed.
    extern main_platlibdir
    mov rsi, [rel main_platlibdir]
    test rsi, rsi
    jnz .sm_have_platlib
    lea rsi, [rel sm_lib]
.sm_have_platlib:
    lea rdi, [rel sm_platlibdir]
    mov rdx, r15
    call sm_add_str

    ; --- sys.abiflags ---
    ; The suffix a CPython build puts on its library names -- "d" for a debug
    ; build, empty for an ordinary one.  sysconfig interpolates it into the
    ; name of the _sysconfigdata module it looks for, so its absence stopped
    ; the same imports platlibdir did, one line further on.
    lea rdi, [rel sm_abiflags]
    lea rsi, [rel sm_empty]
    mov rdx, r15
    call sm_add_str

    ; --- sys.copyright ---
    ; site.py reads it to build the `copyright` banner, unconditionally, so
    ; without it `import site` was an AttributeError.  Ours carries both
    ; notices: the interpreter is MIT, and the standard library it runs is
    ; the PSF's.
    lea rdi, [rel sm_copyright]
    lea rsi, [rel sm_copyright_text]
    mov rdx, r15
    call sm_add_str

    ; --- sys.stdout (fd=1) ---
    mov edi, 1
    lea rsi, [rel sm_stdout_name]
    lea rdx, [rel sm_mode_w]
    call fileobj_new
    mov [rel sys_stdout_obj], rax
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_stdout]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; sys.__stdout__ IS sys.stdout in CPython, and code checks the pair the way
    ; it checks sys.excepthook against sys.__excepthook__.
    SYS_ALIAS_SLOT sm_dunder_stdout, sys_stdout_obj

    ; --- sys.stderr (fd=2) ---
    mov edi, 2
    lea rsi, [rel sm_stderr_name]
    lea rdx, [rel sm_mode_w]
    call fileobj_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_stderr]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    ; the same object under its __ name, as CPython does
    lea rdi, [rel sm_dunder_stderr]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]     ; the file object, installed above
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.stdin (fd=0) ---
    xor edi, edi
    lea rsi, [rel sm_stdin_name]
    lea rdx, [rel sm_mode_r]
    call fileobj_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_stdin]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    ; the same object under its __ name, as CPython does
    lea rdi, [rel sm_dunder_stdin]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]     ; the file object, installed above
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.exit function ---
    lea rdi, [rel sys_exit_func]
    lea rsi, [rel sm_exit]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_exit]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.getrecursionlimit / sys.setrecursionlimit ---
    lea rdi, [rel sys_getrecursionlimit_func]
    lea rsi, [rel sm_getrecursionlimit]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_getrecursionlimit]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    lea rdi, [rel sys_setrecursionlimit_func]
    lea rsi, [rel sm_setrecursionlimit]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_setrecursionlimit]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.getdlopenflags / sys.setdlopenflags ---
    lea rdi, [rel sys_getdlopenflags_func]
    CSTRING rsi, "getdlopenflags"
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    CSTRING rdi, "getdlopenflags"
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    lea rdi, [rel sys_setdlopenflags_func]
    CSTRING rsi, "setdlopenflags"
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    CSTRING rdi, "setdlopenflags"
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.implementation ---
    ; types.py takes SimpleNamespace from `type(sys.implementation)`, so this
    ; has to be a namespace rather than a tuple or a dict.  cache_tag is what
    ; a loader uses to NAME a .pyc, so it is this interpreter's own: apython
    ; reads CPython 3.12's caches as well, but it must not write under their
    ; name, or a python3 in the same tree picks up bytecode from our compiler.
    ; r14/r15 belong to the module dicts here, so the namespace lives in a
    ; frame slot.
    extern namespace_new
    extern namespace_set
    call namespace_new
    mov [rbp - SMI_TMP], rax

    lea rdi, [rel sm_apython_name]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, [rbp - SMI_TMP]
    lea rsi, [rel sm_name]
    mov rdx, rax
    call namespace_set
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    lea rdi, [rel sm_cache_tag_val]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, [rbp - SMI_TMP]
    lea rsi, [rel sm_cache_tag]
    mov rdx, rax
    call namespace_set
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; version comes back out of the sys dict rather than a stale register
    lea rdi, [rel sm_version_info]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    call dict_get_str
    mov rdi, [rbp - SMI_S1]
    mov [rbp - SMI_S1], rax
    call obj_decref
    mov rax, [rbp - SMI_S1]
    test rax, rax
    jz .no_impl_version
    mov [rbp - SMI_S1], rax
    mov rdi, [rbp - SMI_TMP]
    lea rsi, [rel sm_version]
    mov rdx, rax
    call namespace_set
    mov rdi, [rbp - SMI_S1]
    DECREF_V rdi, rdx
.no_impl_version:

    mov rdi, [rbp - SMI_TMP]
    lea rsi, [rel sm_hexversion]
    mov rdx, V_INT(0x030C10F0)
    call namespace_set

    lea rdi, [rel sm_implementation]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_TMP]
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, [rbp - SMI_TMP]
    call obj_decref

    ; --- sys.warnoptions (empty; nothing parses -W yet) ---
    xor edi, edi
    call list_new
    mov [rbp - SMI_TMP], rax
    lea rdi, [rel sm_warnoptions]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_TMP]
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, [rbp - SMI_TMP]
    call obj_decref

    ; --- sys.builtin_module_names ---
    ; The modules that are compiled in rather than found on sys.path.  os.py
    ; reads it to decide which platform module to import, and several others
    ; use it to tell a built-in apart from a shadowing file.
    ; Built dynamically from builtin_module_table, the same table import_init
    ; registers from, so it stays in sync with the compiled-in modules.
    ;
    ; The list also carries the modules this tree supplies from lib/ in place
    ; of a CPython builtin.  From a program's point of view they ARE built in
    ; -- the interpreter finds them with no path entry, and nothing on
    ; sys.path shadows one -- and CPython's own importlib._bootstrap tests
    ; this list by name before it will load `_thread` or `_warnings`, which
    ; is what twenty-one modules of its Lib/ stop at.
    extern builtin_module_table
    extern builtin_module_count
    mov rdi, [rel builtin_module_count]
    add rdi, SM_SUPPLIED_COUNT
    call tuple_new
    mov [rbp - SMI_TMP], rax
    xor r13d, r13d
.sm_bmn_loop:
    cmp r13, [rel builtin_module_count]
    jge .sm_bmn_supplied
    lea rax, [rel builtin_module_table]
    mov rcx, r13
    shl rcx, 4                              ; BuiltinModule_size
    mov rdi, [rax + rcx + BuiltinModule.name]
    call str_from_cstr_heap
    mov rcx, [rbp - SMI_TMP]
    mov rcx, [rcx + PyTupleObject.ob_item]  ; reload: the allocation moves it
    mov [rcx + r13*8], rax
    inc r13
    jmp .sm_bmn_loop
.sm_bmn_supplied:
    xor r12d, r12d
.sm_bmn_sup_loop:
    cmp r12, SM_SUPPLIED_COUNT
    jge .sm_bmn_done
    lea rax, [rel sm_supplied_names]
    mov rdi, [rax + r12*8]
    call str_from_cstr_heap
    mov rcx, [rbp - SMI_TMP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + r13*8], rax
    inc r13
    inc r12
    jmp .sm_bmn_sup_loop
.sm_bmn_done:
    ; CPython's is sorted, and a program may rely on that -- so the two
    ; tables are concatenated and then sorted, rather than each being kept in
    ; order against the other.
    mov rdi, [rbp - SMI_TMP]
    call sm_sort_names

    lea rdi, [rel sm_builtin_module_names]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_TMP]
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, [rbp - SMI_TMP]
    call obj_decref

    ; --- sys.byteorder ---
    lea rdi, [rel sm_little]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_byteorder]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.flags ---
    extern flags_type
    lea rdi, [rel flags_type]
    call structseq_init_type
    lea rdi, [rel flags_type]
    call structseq_new
    mov rbx, rax
    ; Every field but the two bools and int_max_str_digits is a count main
    ; recorded while it read the command line.
    xor r12d, r12d
.flags_field:
    cmp r12d, SF_DEV_MODE
    je .flags_bool
    cmp r12d, SF_SAFE_PATH
    je .flags_bool
    lea rax, [rel main_sysflags]
    movzx edx, byte [rax + r12]
    V_PACK_I64 rdx, rcx
    mov rdi, rbx
    mov esi, r12d
    call structseq_set
    jmp .flags_next
.flags_bool:
    lea rax, [rel main_sysflags]
    lea rdx, [rel bool_false]
    cmp byte [rax + r12], 0
    je .flags_have_bool
    lea rdx, [rel bool_true]
.flags_have_bool:
    INCREF rdx
    mov rdi, rbx
    mov esi, r12d
    call structseq_set
.flags_next:
    inc r12d
    cmp r12d, SYSFLAGS_COUNT
    jb .flags_field
    mov rdx, [rel sys_int_max_str_digits]
    V_PACK_I64 rdx, rcx
    mov rdi, rbx
    mov esi, 17
    call structseq_set
    lea rdi, [rel sm_flags]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    ; --- sys.float_info ---
    lea rdi, [rel float_info_type]
    call structseq_init_type
    lea rdi, [rel float_info_type]
    call structseq_new
    mov rbx, rax
    mov rdi, rbx
    xor esi, esi
    mov rdx, [rel float_info_v0]
    V_FROM_F64 rdx, rcx
    call structseq_set
    SS_SET 1, V_INT(1024)
    SS_SET 2, V_INT(308)
    mov rdi, rbx
    mov esi, 3
    mov rdx, [rel float_info_v3]
    V_FROM_F64 rdx, rcx
    call structseq_set
    SS_SET 4, V_INT(-1021)
    SS_SET 5, V_INT(-307)
    SS_SET 6, V_INT(15)
    SS_SET 7, V_INT(53)
    mov rdi, rbx
    mov esi, 8
    mov rdx, [rel float_info_v8]
    V_FROM_F64 rdx, rcx
    call structseq_set
    SS_SET 9, V_INT(2)
    SS_SET 10, V_INT(1)
    lea rdi, [rel sm_float_info]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref

    ; --- sys.int_info ---
    ; GMP-backed ints have no fixed digit size; these are CPython's
    ; numbers, which is what the modules reading them expect.
    lea rdi, [rel int_info_type]
    call structseq_init_type
    lea rdi, [rel int_info_type]
    call structseq_new
    mov rbx, rax
    SS_SET 0, V_INT(30)
    SS_SET 1, V_INT(4)
    SS_SET 2, V_INT(4300)
    SS_SET 3, V_INT(640)
    lea rdi, [rel sm_int_info]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref

    ; --- sys.hash_info ---
    ; Matches CPython 3.12's SipHash-1-3 parameters: 64-bit hash, 128-bit seed,
    ; 2^61-1 numeric modulus, 1000003 imag multiplier, and cutoff=0.
    lea rdi, [rel hash_info_type]
    call structseq_init_type
    lea rdi, [rel hash_info_type]
    call structseq_new
    mov rbx, rax
    SS_SET 0, V_INT(64)
    mov rdi, rbx
    mov esi, 1
    mov rdx, 2305843009213693951
    V_PACK_I64 rdx, rcx
    call structseq_set
    SS_SET 2, V_INT(314159)
    SS_SET 3, V_INT(0)
    SS_SET 4, V_INT(1000003)
    mov rdi, rbx
    mov esi, 5
    lea rdi, [rel hash_info_v5]
    call str_from_cstr_heap
    mov rdx, rax
    mov rdi, rbx
    mov esi, 5
    call structseq_set
    SS_SET 6, V_INT(64)
    SS_SET 7, V_INT(128)
    SS_SET 8, V_INT(0)
    lea rdi, [rel sm_hash_info]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref

    ; --- sys.thread_info ---
    ; What CPython reports on Linux: POSIX threads, locks that are
    ; semaphores (src/modules/thread.asm), and the thread library's own
    ; version string, which glibc answers through confstr.
    lea rdi, [rel thread_info_type]
    call structseq_init_type
    lea rdi, [rel thread_info_type]
    call structseq_new
    mov rbx, rax
    lea rdi, [rel thread_info_v0]
    call str_from_cstr_heap
    mov rdx, rax
    mov rdi, rbx
    xor esi, esi
    call structseq_set
    extern thread_info_v1
    extern thread_info_version
    lea rdi, [rel thread_info_v1]
    call str_from_cstr_heap
    mov rdx, rax                ; structseq_set takes over the reference
    mov rdi, rbx
    mov esi, 1
    call structseq_set
    call thread_info_version    ; a str, or None when glibc will not say
    mov rdx, rax
    mov rdi, rbx
    mov esi, 2
    call structseq_set
    lea rdi, [rel sm_thread_info]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref

    ; --- sys.getdefaultencoding function ---
    lea rdi, [rel sys_getdefaultencoding_func]
    lea rsi, [rel sm_getdefaultencoding]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_getdefaultencoding]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.getfilesystemencoding function ---
    ; os._createenviron decodes posix.environ with it.  It answers 'utf-8'
    ; unconditionally: PEP 540's locale handling does not exist here, and
    ; neither does the surrogateescape error handler that would make a
    ; non-UTF-8 filename survive the round trip.
    lea rdi, [rel sys_getfsencoding_func]
    lea rsi, [rel sm_getfsencoding]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_getfsencoding]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.getfilesystemencodeerrors function ---
    ; os._fscodec reads it next to getfilesystemencoding.  It answers
    ; 'surrogateescape', which is the name CPython uses -- and which
    ; str.encode here accepts and ignores.
    lea rdi, [rel sys_getfsencodeerrors_func]
    lea rsi, [rel sm_getfsencodeerrors]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_getfsencodeerrors]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.excepthook / sys.__excepthook__ / sys.unraisablehook ---
    ;
    ; threading reads sys.excepthook at import time, to save and restore it
    ; around a thread's run().  It is the same report the interpreter prints
    ; for an uncaught exception, which traceback_print already produces.
    SYS_ADD_FUNC_ALIAS sys_excepthook_func, sm_excepthook, sm_dunder_excepthook
    extern sys_displayhook_func
    extern sys_excepthook_func
    extern sys_unraisablehook_func
    SYS_ADD_FUNC_ALIAS sys_displayhook_func, sm_displayhook, sm_dunder_displayhook
    SYS_ADD_FUNC sys_getrefcount_func, sm_getrefcount
    SYS_ADD_FUNC sys_getallocatedblocks_func, sm_getallocatedblocks
    SYS_ADD_FUNC sys_is_finalizing_func, sm_is_finalizing
    SYS_ADD_FUNC sys_activate_trampoline_func, sm_act_tramp
    SYS_ADD_FUNC sys_deactivate_trampoline_func, sm_deact_tramp
    SYS_ADD_FUNC sys_is_trampoline_active_func, sm_is_tramp
    SYS_ADD_FUNC sys_debugmallocstats_func, sm_dbgmalloc
    SYS_ADD_FUNC sys_is_gil_enabled_func, sm_is_gil_enabled
    SYS_ADD_FUNC_KW sys_getunicodeinternedsize_func, sm_getunicodeinternedsize
    SYS_ADD_FUNC_ALIAS sys_unraisablehook_func, sm_unraisablehook, \
                       sm_dunder_unraisablehook
    SYS_ADD_FUNC sys_get_asyncgen_hooks_func, sm_get_asyncgen_hooks
    SYS_ADD_FUNC_KW sys_set_asyncgen_hooks_func, sm_set_asyncgen_hooks
    SYS_ADD_FUNC sys_exc_info_func, sm_exc_info
    SYS_ADD_FUNC sys_exception_func, sm_exception

    ; Constants CPython has had since 2.x and code reads without asking.
    ; hexversion is the one a version test is usually written against.
    SYS_ADD_INT sm_hexversion, 0x030C10F0
    SYS_ADD_INT sm_maxunicode, 0x10FFFF
    ; "short" is true: src/dtoa.asm computes the shortest round-tripping
    ; decimal rather than searching for it.
    lea rdi, [rel sm_float_repr_style]
    lea rsi, [rel sm_short]
    mov rdx, r15
    call sm_add_str
    lea rdi, [rel sm_framework]
    lea rsi, [rel sm_empty_str]
    mov rdx, r15
    call sm_add_str
    ; import.asm caches what it compiles, so this is a switch now rather than
    ; a fact.  -B is the initial value; a program may set it either way, and
    ; pyc_write_cache reads it back on every write.
    extern main_no_bytecode
    cmp byte [rel main_no_bytecode], 0
    jne .sm_no_bytecode
    SYS_ADD_OBJ sm_dont_write_bytecode, bool_false
    jmp .sm_bytecode_done
.sm_no_bytecode:
    SYS_ADD_OBJ sm_dont_write_bytecode, bool_true
.sm_bytecode_done:
    ; None, and importlib._bootstrap_external reads it on every path it
    ; caches -- unguarded, so its absence stopped importlib installing its
    ; own finders and left sys.meta_path empty.
    SYS_ADD_OBJ sm_pycache_prefix, none_singleton
    ; The import machinery's own three attributes, all empty.  The finders here
    ; are assembly rather than importlib path hooks, so nothing will ever
    ; populate them -- but importlib._bootstrap walks meta_path on EVERY import
    ; and path_hooks whenever a path entry has no finder cached, and neither
    ; read is guarded, so their absence was an AttributeError raised from
    ; inside `import`.  Measured over CPython 3.12's own Lib/test, that was the
    ; single most common way a module failed.
    call dict_new
    lea rdi, [rel sm_path_importer_cache]
    mov rsi, rax
    mov rdx, r15
    call sm_add_owned
    xor edi, edi
    call list_new
    lea rdi, [rel sm_meta_path]
    mov rsi, rax
    mov rdx, r15
    call sm_add_owned
    xor edi, edi
    call list_new
    lea rdi, [rel sm_path_hooks]
    mov rsi, rax
    mov rdx, r15
    call sm_add_owned
    extern sys_audit_fn
    extern sys_addaudithook_fn
    extern sys_breakpointhook_v2
    extern sys_current_exceptions_fn
    SYS_ADD_FUNC sys_audit_fn, sm_audit
    SYS_ADD_FUNC sys_addaudithook_fn, sm_addaudithook

    ; --- sys._getframe / sys._getframemodulename ---
    ;
    ; warnings._deprecated reaches for both, and nine stdlib modules come in
    ; behind that one call.  What comes back is a live VIEW onto the frame,
    ; and the same object each time it is asked -- see src/pyo/frameobj.asm.
    extern sys_getframe_func
    extern sys_getframemodulename_func
    SYS_ADD_FUNC sys_getframe_func, sm_getframe
    SYS_ADD_FUNC sys_getframemodulename_func, sm_getframemodulename
    SYS_ADD_FUNC sys_getsizeof_func, sm_getsizeof
    SYS_ADD_FUNC sys_clear_type_cache_func, sm_clear_type_cache
    extern sys_current_frames_func
    SYS_ADD_FUNC sys_current_frames_func, sm_current_frames
    SYS_ADD_FUNC sys_current_exceptions_fn, sm_current_exceptions
    ; breakpointhook and __breakpointhook__ are ONE object, as excepthook and
    ; __excepthook__ are: `sys.breakpointhook is sys.__breakpointhook__` is
    ; how a program asks whether a debugger has replaced it.
    SYS_ADD_FUNC_ALIAS_KW sys_breakpointhook_v2, sm_breakpointhook, \
                          sm_dunder_breakpointhook

    ; --- the tracing hooks ---
    ;
    ; bdb, pdb, trace and profile are written against these five and nothing
    ; else.  What they cost when nothing is set is nothing: see
    ; src/systrace.asm.
    extern sys_settrace_func
    extern sys_gettrace_func
    extern sys_setprofile_func
    extern sys_getprofile_func
    extern sys_call_tracing_func
    SYS_ADD_FUNC sys_settrace_func, sm_settrace
    SYS_ADD_FUNC sys_gettrace_func, sm_gettrace
    SYS_ADD_FUNC sys_setprofile_func, sm_setprofile
    extern sys_settraceallthreads_func
    extern sys_setprofileallthreads_func
    SYS_ADD_FUNC sys_settraceallthreads_func, sm_settraceall
    SYS_ADD_FUNC sys_setprofileallthreads_func, sm_setprofileall
    SYS_ADD_FUNC sys_getprofile_func, sm_getprofile
    SYS_ADD_FUNC sys_call_tracing_func, sm_call_tracing

    ; --- sys.intern function ---
    lea rdi, [rel sys_intern_func]
    lea rsi, [rel sm_intern]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_intern]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.get_int_max_str_digits function ---
    lea rdi, [rel sys_get_int_max_str_digits_func]
    lea rsi, [rel sm_get_int_max_str_digits]
    call builtin_func_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_get_int_max_str_digits]
    call str_from_cstr_heap
    mov [rbp - SMI_S2], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - SMI_S1]
    call dict_set_str
    mov rdi, [rbp - SMI_S2]
    call obj_decref
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    ; --- sys.set_int_max_str_digits function ---
    SYS_ADD_FUNC_KW sys_set_int_max_str_digits_func, sm_set_int_max_str_digits

    ; --- sys.get/set_coroutine_origin_tracking_depth ---
    SYS_ADD_FUNC sys_get_coroutine_origin_tracking_depth_func, \
                 sm_get_coroutine_origin_tracking_depth
    SYS_ADD_FUNC sys_set_coroutine_origin_tracking_depth_func, \
                 sm_set_coroutine_origin_tracking_depth

    ; --- the attributes a program asks for by name -----------------------
    ;
    ; None of these is decoration.  test.support and regrtest read _xoptions
    ; and _git on the way in, so their absence stopped fifty-five and
    ; twenty-seven of CPython's tests before any of them ran; api_version,
    ; orig_argv and _stdlib_dir are read by platform, and __spec__,
    ; __loader__ and __package__ are what every module HAS -- sys is built by
    ; hand here and never goes through import_load_module, which is the only
    ; reason it had none.
    SYS_ADD_INT sm_api_version, 1013

    ; -X options: an empty dict, and it has to BE a dict.  test.support does
    ; `sys._xoptions.get(...)`, and absent is an AttributeError a dozen
    ; modules do not survive.
    call dict_new
    lea rdi, [rel sm_xoptions]
    mov rsi, rax
    mov rdx, r15
    call sm_add_owned

    ; sys._git is (implementation, branch, revision).  CPython's carries its
    ; own repository's; this names itself and leaves the other two empty,
    ; which is the shape and the only honest content.
    mov edi, 3
    call tuple_new
    mov [rbp - SMI_S1], rax
    lea rdi, [rel sm_apython]
    call str_from_cstr_heap
    mov rcx, [rbp - SMI_S1]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    lea rdi, [rel sm_empty]
    call str_from_cstr_heap
    mov rcx, [rbp - SMI_S1]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    lea rdi, [rel sm_empty]
    call str_from_cstr_heap
    mov rcx, [rbp - SMI_S1]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 16], rax
    mov rsi, [rbp - SMI_S1]
    lea rdi, [rel sm_git]
    mov rdx, r15
    call sm_add_owned

    ; Standard module attributes: __spec__ and __loader__ are None (no
    ; ModuleSpec is built here), and __package__ is "" for a top-level module.
    SYS_ADD_OBJ sm_dunder_spec, none_singleton
    SYS_ADD_OBJ sm_dunder_loader, none_singleton
    lea rdi, [rel sm_dunder_package]
    lea rsi, [rel sm_empty]
    mov rdx, r15
    call sm_add_str

    ; --- sys.stdlib_module_names ---
    extern sys_stdlib_module_names_build
    call sys_stdlib_module_names_build
    mov rsi, rax
    CSTRING rdi, "stdlib_module_names"
    mov rdx, r15
    call sm_add_owned

    ; --- sys.monitoring (PEP 669) ---
    extern monitoring_module_init
    call monitoring_module_init
    mov rsi, rax
    CSTRING rdi, "monitoring"
    mov rdx, r15
    call sm_add_owned

    ; --- Create the sys module object ---
    lea rdi, [rel sm_sys]
    call str_from_cstr_heap
    mov rdi, rax
    mov rsi, r15                ; dict
    call module_new
    mov [rel sys_module_obj], rax
    INTERP_SET sys_module, rax, rcx

    ; Register sys in sys.modules
    lea rdi, [rel sm_sys]
    call str_from_cstr_heap
    mov [rbp - SMI_S1], rax
    mov rdi, r14                ; sys.modules dict
    mov rsi, rax
    mov rdx, [rel sys_module_obj]
    call dict_set_str
    mov rdi, [rbp - SMI_S1]
    call obj_decref

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sys_module_init

;; ============================================================================
;; sys.getsizeof(o[, default]) -> int
;;
;; CPython calls type(o).__sizeof__(o), so a type that overrides it is
;; honoured; this does the same, through dunder_call_1.
;; test.support.check_sizeof is written on it and
;; lib/_testinternalcapi.py's SIZEOF_PYGC_HEAD is added to what it answers,
;; so its absence stopped a dozen of CPython's test modules before their
;; first test.
;;
;; object.__sizeof__ answers tp_basicsize and nothing more.  CPython adds
;; ob_size * tp_itemsize for a variable-size type, and there is no
;; tp_itemsize in this tree's PyTypeObject -- the types that carry their data
;; inline each know their own stride and nothing central records it -- so a
;; str, a tuple and a bytes all report the header alone.  doc/divergences.md
;; records it; what reads this wants an int, and one that a type can override.
;;
;; The default argument is reached only when there is no __sizeof__ at all,
;; which is what CPython uses it for too.
;; Fails: 0
;; ============================================================================
SGS_ARGS  equ 8
SGS_NARGS equ 16
SGS_RES   equ 24            ; __sizeof__'s result, owned until converted
SGS_SIZE  equ 32            ; its value as a Py_ssize_t
SGS_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sys_getsizeof_func, SGS_FRAME
    test rsi, rsi
    jz .sgs_args
    mov [rbp - SGS_ARGS], rdi
    mov [rbp - SGS_NARGS], rsi
    mov rdi, [rdi]              ; args[0], as a Value
    ; dunder_call_1 takes a POINTER.  An immediate is its own Value and has no
    ; object to look a dunder up on, so its own type answers for it: the size
    ; of the PyIntObject or PyFloatObject it would have needed on the heap.
    V_TEST_PTR rdi, rcx
    ja .sgs_immediate
    CSTRING rsi, "__sizeof__"
    call dunder_call_1
    ERR_PENDING .sgs_raised
    test rax, rax
    jz .sgs_no_sizeof
    ; As CPython's _PySys_GetSizeOf: the result must be an int (no __index__,
    ; as PyLong_AsSsize_t), it is converted as a Py_ssize_t and released, and
    ; a negative size is refused.  A TypeError here takes the default below.
    mov [rbp - SGS_RES], rax
    V_IS_INT rax, rcx
    jae .sgs_convert            ; an immediate int
    V_TEST_PTR rax, rcx
    ja .sgs_not_int             ; a float or other immediate
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_INT_TYPE rcx, rdx, .sgs_not_int
.sgs_convert:
    mov rdi, rax
    call obj_as_index           ; err: -1 with a pending OverflowError, below
    mov [rbp - SGS_SIZE], rax
    mov rdi, [rbp - SGS_RES]
    DECREF_V rdi, rax
    mov rax, [rbp - SGS_SIZE]
    cmp rax, -1
    jne .sgs_have_size
    cmp qword [gs:ThreadState.current_exception], 0
    jne .sgs_raised
.sgs_have_size:
    test rax, rax
    js .sgs_negative
    ; CPython adds the collector's header when the object is tracked, and
    ; test.support.check_sizeof adds it back on the other side -- so the
    ; relationship between getsizeof and __sizeof__ has to hold even where
    ; the absolute numbers cannot.
    mov rdi, [rbp - SGS_ARGS]
    mov rdi, [rdi]
    mov rcx, [rdi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .sgs_box
    add rax, GC_HEAD_SIZE
.sgs_box:
    mov rdi, rax
    call val_from_i64
    leave
    ret
.sgs_not_int:
    mov rdi, [rbp - SGS_RES]
    DECREF_V rdi, rax
    SET_EXC exc_TypeError_type, "an integer is required"
    jmp .sgs_raised
.sgs_negative:
    SET_EXC exc_ValueError_type, "__sizeof__() should return >= 0"
    jmp .sgs_raised
.sgs_immediate:
    mov rdi, [rbp - SGS_ARGS]
    mov rdi, [rdi]
    extern value_type
    call value_type
    test rax, rax
    jz .sgs_no_sizeof
    mov rdi, [rax + PyTypeObject.tp_basicsize]
    call val_from_i64
    leave
    ret

.sgs_raised:
    ; __sizeof__ ran and raised: CPython returns the default only on TypeError
    ; (releasing the pending exception cleanly) and propagates every other
    ; exception unchanged.
    cmp qword [rbp - SGS_NARGS], 2
    jl .sgs_fail
    mov rax, [gs:ThreadState.current_exception]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_TypeError_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .sgs_fail
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .sgs_default
.sgs_fail:
    RET_NULL
    leave
    ret

.sgs_no_sizeof:
    ; Absent.  A default was given, or this is the TypeError CPython gives.
    cmp qword [rbp - SGS_NARGS], 2
    jl .sgs_no_default
.sgs_default:
    mov rdi, [rbp - SGS_ARGS]
    mov rax, [rdi + 8]
    INCREF_V rax, rdx
    leave
    ret
.sgs_no_default:
    SET_EXC exc_TypeError_type, "getsizeof() argument has no __sizeof__"
    leave
    ret
.sgs_args:
    SET_EXC exc_TypeError_type, "getsizeof() takes at least 1 argument"
    leave
    ret
END_FUNC sys_getsizeof_func

;; ============================================================================
;; sys._clear_type_cache() -> None
;;
;; The method cache is an invisible optimisation, and a test that changes a
;; class and asks whether the change took effect has to be able to empty it.
;; test_type_cache and test_descr both call this.
;; ============================================================================
DEF_FUNC_LOCAL sys_clear_type_cache_func
    extern type_cache_clear
    call type_cache_clear
    LOAD_NONE rax
    INCREF rax
    leave
    ret
END_FUNC sys_clear_type_cache_func

; sys_breakpointhook_v2 lives in src/audit.asm.

;; ============================================================================
;; sys_getrecursionlimit_func() -> rax = int Value (sys.getrecursionlimit)
;; The interpreter has had a recursion counter since the bare SIGSEGV was
;; replaced with a RecursionError; these expose the limit it checks.
;; ============================================================================
DEF_FUNC_LOCAL sys_getrecursionlimit_func
    test rsi, rsi
    jnz .sgrl_args
    INTERP_GET rax, recursion_limit
    V_PACK_I64 rax, rdx
    leave
    ret
.sgrl_args:
    SET_EXC exc_TypeError_type, "getrecursionlimit() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC sys_getrecursionlimit_func

;; sys_setrecursionlimit_func(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
SRL_LIMIT equ 8
SRL_DEPTH equ 16
SRL_BUF   equ 160               ; 144-byte formatting buffer at [rbp - 160 .. rbp - 17]
SRL_FRAME equ 160               ; + 0 pushes = 160, 16-aligned
DEF_FUNC_LOCAL sys_setrecursionlimit_func, SRL_FRAME
    cmp rsi, 1
    jne .srl_error
    mov rdi, [rdi]
    extern int_is_integer
    push rdi
    push rdi
    call int_is_integer
    pop rdi
    pop rdi
    test eax, eax
    jz .srl_error
    call int_to_i64
    cmp rax, 1
    jl .srl_value_error
    mov rcx, [gs:ThreadState.recursion_depth]
    cmp rax, rcx
    jle .srl_too_low
    INTERP_SET recursion_limit, rax, rdx
    RET_NONE
    leave
    ret
.srl_too_low:
    mov [rbp - SRL_LIMIT], rax
    mov [rbp - SRL_DEPTH], rcx
    lea rdi, [rbp - SRL_BUF]
    CSTRING rsi, "cannot set the recursion limit to "
    mov edx, 34
    extern ap_memcpy
    call ap_memcpy
    lea rdi, [rbp - SRL_BUF + 34]
    mov rsi, [rbp - SRL_LIMIT]
    extern io_append_i64
    call io_append_i64
    lea rdi, [rbp - SRL_BUF]
    call ap_strlen
    lea rdi, [rbp - SRL_BUF + rax]
    CSTRING rsi, " at the recursion depth "
    mov edx, 25                 ; includes NUL for ap_strlen below
    call ap_memcpy
    lea rdi, [rbp - SRL_BUF]
    call ap_strlen
    lea rdi, [rbp - SRL_BUF + rax]
    mov rsi, [rbp - SRL_DEPTH]
    call io_append_i64
    lea rdi, [rbp - SRL_BUF]
    call ap_strlen
    lea rdi, [rbp - SRL_BUF + rax]
    CSTRING rsi, ": the limit is too low"
    mov edx, 23                 ; includes NUL
    call ap_memcpy
    extern exc_RecursionError_type
    lea rdi, [rel exc_RecursionError_type]
    lea rsi, [rbp - SRL_BUF]
    call set_exception
    RET_NULL
    leave
    ret
.srl_error:
    SET_EXC exc_TypeError_type, "setrecursionlimit() argument must be an int"
    RET_NULL
    leave
    ret
.srl_value_error:
    extern exc_ValueError_type
    SET_EXC exc_ValueError_type, "recursion limit must be greater or equal than 1"
    RET_NULL
    leave
    ret
END_FUNC sys_setrecursionlimit_func

;; ============================================================================
;; sys_exit_func(PyObject **args, int64_t nargs) -> PyObject*
;; sys.exit([code]) — raises SystemExit: always 0, with it pending
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_exit_func
    NO_KEYWORDS_RET "exit() takes no keyword arguments", .se_fail
    cmp rsi, 1
    ja .se_too_many
    xor edx, edx                ; no argument -> SystemExit()
    cmp rsi, 1
    jne .se_raise
    mov rdx, [rdi]              ; args[0], already a Value
    LOAD_NONE rax
    cmp rdx, rax
    je .se_none
    ; CPython PyErr_SetObject(PyExc_SystemExit, arg) unpacks tuple args via *arg.
    V_TEST_PTR rdx, rax
    ja .se_raise
    mov rax, [rdx + PyObject.ob_type]
    extern tuple_type
    IS_TYPE rax, tuple_type
    je .se_tuple
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jz .se_raise
.se_tuple:
    extern exc_SystemExit_type
    lea rdi, [rel exc_SystemExit_type]
    mov rsi, [rdx + PyTupleObject.ob_item]
    mov rdx, [rdx + PyTupleObject.ob_size]
    call obj_call_n             ; err: 0 checked below
    ERR_NULL .se_fail
    mov rdi, rax
    extern exc_install
    call exc_install
    RET_NULL
    leave
    ret
.se_none:
    xor edx, edx                ; sys.exit(None) -> SystemExit()
.se_raise:
    mov rsi, rdx
    lea rdi, [rel exc_SystemExit_type]
    xor edx, edx
    extern exc_new
    call exc_new
    mov rdi, rax
    call exc_install            ; takes the reference
    RET_NULL
    leave
    ret
.se_too_many:
    SET_EXC exc_TypeError_type, "exit expected at most 1 argument"
.se_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_exit_func

;; ============================================================================
;; sys_getdefaultencoding_func(PyObject **args, int64_t nargs) -> rax = Value
;; Returns "utf-8"
;; ============================================================================
DEF_FUNC_LOCAL sys_getdefaultencoding_func
    test rsi, rsi
    jnz .sgde_args
    lea rdi, [rel sm_utf8]
    call str_from_cstr_heap
    leave
    ret
.sgde_args:
    SET_EXC exc_TypeError_type, "getdefaultencoding() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC sys_getdefaultencoding_func

;; ============================================================================
;; sys_get_int_max_str_digits_func(PyObject **args, int64_t nargs) -> rax = Value
;; Returns the current int max str digits limit
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_get_int_max_str_digits_func
    test rsi, rsi
    jne .get_imsd_error
    INTERP_GET rdi, int_max_str_digits
    call val_from_i64
    leave
    ret
.get_imsd_error:
    extern exc_TypeError_type
    SET_EXC exc_TypeError_type, "get_int_max_str_digits() takes no arguments"
    leave
    ret
END_FUNC sys_get_int_max_str_digits_func

;; ============================================================================
;; sys_set_int_max_str_digits_func(PyObject **args, int64_t nargs) -> rax = Value
;; Fails: 0
;;
;; set_int_max_str_digits(maxdigits): 0 is unlimited, otherwise at least 640.
;;
;; Validates the argument as an index (rejecting non-int types like float or
;; list) and accepts the keyword name `maxdigits`, consuming kw_names_pending.
;; ============================================================================
SIM_ARGS  equ 8
SIM_N     equ 16
SIM_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
extern set_type_error_counted
DEF_FUNC_LOCAL sys_set_int_max_str_digits_func, SIM_FRAME
    mov [rbp - SIM_ARGS], rdi
    mov [rbp - SIM_N], rsi
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp rsi, 1
    jg .set_imsd_too_many
    jl .set_imsd_missing
    test rax, rax
    jz .set_imsd_have           ; one positional argument
    ; One argument, by keyword: it has to be `maxdigits`.
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "maxdigits"
    call str_data_cmp
    test eax, eax
    jnz .set_imsd_missing

.set_imsd_have:
    mov rdi, [rbp - SIM_ARGS]
    mov rdi, [rdi]            ; args[0]
    call obj_as_index
    ERR_M1 .set_imsd_fail
    ; rax = new limit
    test rax, rax
    jz .set_imsd_ok         ; 0 = unlimited
    cmp rax, 640
    jl .set_imsd_value_error

.set_imsd_ok:
    INTERP_SET int_max_str_digits, rax, rcx
    RET_NONE
    leave
    ret

.set_imsd_value_error:
    FAIL exc_ValueError_type, \
        "maxdigits must be 0 or larger than 640", .set_imsd_fail

.set_imsd_missing:
    FAIL exc_TypeError_type, \
        "set_int_max_str_digits() missing required argument 'maxdigits' (pos 1)", \
        .set_imsd_fail

.set_imsd_too_many:
    CSTRING rdi, "set_int_max_str_digits() takes at most 1 argument ("
    mov rsi, [rbp - SIM_N]
    CSTRING rdx, " given)"
    call set_type_error_counted
.set_imsd_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_set_int_max_str_digits_func

;; ============================================================================
;; sys_get_coroutine_origin_tracking_depth_func(args, nargs) -> rax = Value
;;
;; -> the depth last set, as an int.  Zero until something sets it.
;;
;; asyncio's BaseEventLoop._set_coroutine_origin_tracking calls this on every
;; run_forever, so its absence was not a missing introspection knob: it was
;; every IsolatedAsyncioTestCase in the standard library dying before its
;; first await, which is the whole of test_unittest and test_inspect and most
;; of test_os.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_get_coroutine_origin_tracking_depth_func
    test rsi, rsi
    jne .get_codt_error
    mov rdi, [gs:ThreadState.coroutine_origin_depth]
    call val_from_i64
    leave
    ret
.get_codt_error:
    SET_EXC exc_TypeError_type, "get_coroutine_origin_tracking_depth() takes no arguments"
    leave
    ret
END_FUNC sys_get_coroutine_origin_tracking_depth_func

;; ============================================================================
;; sys_set_coroutine_origin_tracking_depth_func(args, nargs) -> rax = Value
;;
;; -> None.  Refuses a negative depth, as CPython's does.
;;
;; obj_as_index and not int_to_i64: that one reads PyIntObject fields off
;; whatever it is handed, so a float or a list was a dereference of the number
;; and `set_coroutine_origin_tracking_depth("hello")` stored a str's ob_size.
;; asyncio's _set_coroutine_origin_tracking forwards whatever it is given.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_set_coroutine_origin_tracking_depth_func
    cmp rsi, 1
    jne .set_codt_error

    mov rdi, [rdi]              ; args[0]
    extern obj_as_index
    call obj_as_index           ; names the type for anything else
    ERR_M1 .idx_fail
    test rax, rax
    js .set_codt_value_error

    mov [gs:ThreadState.coroutine_origin_depth], rax
    RET_NONE
    leave
    ret

.set_codt_value_error:
    SET_EXC exc_ValueError_type, "depth must be >= 0"
    leave
    ret

.set_codt_error:
    SET_EXC exc_TypeError_type, "set_coroutine_origin_tracking_depth() takes exactly 1 argument"
    leave
    ret
.idx_fail:                      ; not an index: the exception is pending
    RET_NULL
    leave
    ret
END_FUNC sys_set_coroutine_origin_tracking_depth_func

;; ============================================================================
;; sys_get_path_list() -> rax = owned PyListObject* (live sys.path), or 0
;; Looks up sys.path in sys.__dict__ so reassigning sys.path (e.g. in
;; sitecustomize.py) never leaves a dangling pointer.
;; ============================================================================
SGPL_KEY   equ 8
SGPL_VAL   equ 16
SGPL_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
global sys_get_path_list
DEF_FUNC sys_get_path_list, SGPL_FRAME
    INTERP_GET rax, sys_module
    test rax, rax
    jz .sgpl_none
    mov rax, [rax + PyModuleObject.mod_dict]
    test rax, rax
    jz .sgpl_none
    lea rdi, [rel sm_path]
    call str_from_cstr_heap
    mov [rbp - SGPL_KEY], rax
    INTERP_GET rdx, sys_module
    mov rdi, [rdx + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get_str           ; rax = owned Value or 0
    mov [rbp - SGPL_VAL], rax
    mov rdi, [rbp - SGPL_KEY]
    call obj_decref
    mov rax, [rbp - SGPL_VAL]
    test rax, rax
    jz .sgpl_none
    V_TEST_PTR rax, rcx
    ja .sgpl_drop
    extern list_type
    IS_OBJ_TYPE rax, list_type
    je .sgpl_ret
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS
    jnz .sgpl_ret
.sgpl_drop:
    mov rdi, rax
    DECREF_V rdi, rcx
.sgpl_none:
    xor eax, eax
.sgpl_ret:
    leave
    ret
END_FUNC sys_get_path_list

;; ============================================================================
;; sm_clone_list_attr(rdi = main sys dict, rsi = new sys dict, rdx = attr cstr)
;;   -> void
;; Copies a list attribute (e.g. sys.path, sys.argv, sys.warnoptions) from
;; main's sys dict into a fresh list on the subinterpreter's sys dict.
;; ============================================================================
SCLA_SRC   equ 8
SCLA_DST   equ 16
SCLA_NAME  equ 24
SCLA_KEY   equ 32
SCLA_FRAME equ 40               ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL sm_clone_list_attr, SCLA_FRAME
    push rbx
    mov [rbp - SCLA_SRC], rdi
    mov [rbp - SCLA_DST], rsi
    mov [rbp - SCLA_NAME], rdx
    mov rdi, rdx
    call str_intern_cstr
    mov [rbp - SCLA_KEY], rax
    mov rdi, [rbp - SCLA_SRC]
    mov rsi, rax
    call dict_get_str
    mov rbx, rax                ; owned value from main sys dict, or 0
    test rbx, rbx
    jz .empty_list
    V_TEST_PTR rbx, rcx
    ja .drop_empty
    IS_OBJ_TYPE rbx, list_type
    jne .drop_empty
    mov rdi, rbx
    extern list_copy
    call list_copy
    mov rdi, rbx
    mov rbx, rax                ; rbx = new list copy
    call obj_decref
    jmp .store
.drop_empty:
    mov rdi, rbx
    DECREF_V rdi, rcx
.empty_list:
    xor edi, edi
    call list_new
    mov rbx, rax
.store:
    mov rdi, [rbp - SCLA_DST]
    mov rsi, [rbp - SCLA_KEY]
    mov rdx, rbx
    call dict_set_str
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - SCLA_KEY]
    call obj_decref
    pop rbx
    leave
    ret
END_FUNC sm_clone_list_attr

;; ============================================================================
;; sys_snapshot_startup() -> void
;; Snapshot main's pristine sys.__dict__, builtins.__dict__, sys.path,
;; sys.argv, and sys.warnoptions right before user code runs so new
;; subinterpreters never inherit runtime mutations made by main.
;; ============================================================================
DEF_FUNC sys_snapshot_startup, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .done
    mov rbx, [rax + PyModuleObject.mod_dict]
    mov rdi, rbx
    extern dict_copy_shallow
    call dict_copy_shallow
    mov [rel startup_sys_dict], rax
    test rax, rax
    jz .snap_bi
    ; Copy startup sys.path, sys.argv, sys.warnoptions into startup_sys_dict
    ; so mutations to main's lists cannot alter the snapshot.
    mov rdi, rbx
    mov rsi, rax
    lea rdx, [rel sm_path]
    call sm_clone_list_attr
    mov rdi, rbx
    mov rsi, [rel startup_sys_dict]
    lea rdx, [rel sm_argv]
    call sm_clone_list_attr
    mov rdi, rbx
    mov rsi, [rel startup_sys_dict]
    lea rdx, [rel sm_warnoptions]
    call sm_clone_list_attr
.snap_bi:
    extern builtins_dict_global
    mov rdi, [rel builtins_dict_global]
    test rdi, rdi
    jz .done
    call dict_copy_shallow
    mov [rel startup_builtins_dict], rax
.done:
    pop rbx
    leave
    ret
END_FUNC sys_snapshot_startup

;; ============================================================================
;; sys_module_clone_subinterp() -> eax = 0 on success, -1 on OOM
;;
;; Initialize the current subinterpreter's isolated sys, builtins, and __main__
;; modules, fresh sys.modules, and fresh builtin_cache.  Must be called on the
;; subinterpreter's own thread with ThreadState.interp already installed.
;; ============================================================================
SMCS_KEY   equ 8
SMCS_MAIN  equ 16               ; pristine startup sys dict
SMCS_FRAME equ 24               ; + 5 pushes = 64, 16-aligned
DEF_FUNC sys_module_clone_subinterp, SMCS_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r15, [gs:ThreadState.interp]
    mov rax, [rel startup_sys_dict]
    test rax, rax
    jnz .have_src_sys
    mov rax, [rel sys_module_obj]
    mov rax, [rax + PyModuleObject.mod_dict]
.have_src_sys:
    mov [rbp - SMCS_MAIN], rax

    ; Fresh per-interpreter sys.modules and core builtin_cache.
    call dict_new
    test rax, rax
    jz .oom
    mov r14, rax
    mov [r15 + InterpState.sys_modules], r14

    call dict_new
    test rax, rax
    jz .oom
    mov r13, rax
    mov [r15 + InterpState.builtin_cache], r13

    ; Shallow-copy startup sys.__dict__, then replace mutable interpreter-owned
    ; containers (modules, path, argv, warnoptions, meta_path, path_hooks,
    ; path_importer_cache) and drop main's stdio streams (recreated by
    ; _io._init_stdio() in xx_run_bootstrap).
    mov rdi, [rbp - SMCS_MAIN]
    call dict_copy_shallow
    test rax, rax
    jz .oom
    mov r12, rax                ; r12 = new sys dict

    ; Clear main's stdio attributes so _io._init_stdio() builds fresh streams.
%macro SMCS_CLEAR_STDIO 1
    CSTRING rdi, %1
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, r12
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref
%endmacro
    SMCS_CLEAR_STDIO "stdin"
    SMCS_CLEAR_STDIO "stdout"
    SMCS_CLEAR_STDIO "stderr"
    SMCS_CLEAR_STDIO "__stdin__"
    SMCS_CLEAR_STDIO "__stdout__"
    SMCS_CLEAR_STDIO "__stderr__"

    lea rdi, [rel sm_modules]
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, r14
    call dict_set_str
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref

    mov rdi, [rbp - SMCS_MAIN]
    mov rsi, r12
    lea rdx, [rel sm_path]
    call sm_clone_list_attr

    mov rdi, [rbp - SMCS_MAIN]
    mov rsi, r12
    lea rdx, [rel sm_argv]
    call sm_clone_list_attr

    mov rdi, [rbp - SMCS_MAIN]
    mov rsi, r12
    lea rdx, [rel sm_warnoptions]
    call sm_clone_list_attr

    xor edi, edi
    call list_new
    lea rdi, [rel sm_meta_path]
    mov rsi, rax
    mov rdx, r12
    call sm_add_owned

    xor edi, edi
    call list_new
    lea rdi, [rel sm_path_hooks]
    mov rsi, rax
    mov rdx, r12
    call sm_add_owned

    call dict_new
    lea rdi, [rel sm_path_importer_cache]
    mov rsi, rax
    mov rdx, r12
    call sm_add_owned

    ; Wrap sys_dict into a fresh sys module object.
    lea rdi, [rel sm_sys]
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax                ; rbx = new sys module (owned)
    mov rdi, r12
    call obj_decref             ; module_new INCREF'd r12
    mov rdi, rbx
    extern module_intern_names
    call module_intern_names
    mov [r15 + InterpState.sys_module], rbx
    mov rdi, r14
    mov rsi, [rbp - SMCS_KEY]
    mov rdx, rbx
    call dict_set_str
    mov rdi, r13
    mov rsi, [rbp - SMCS_KEY]
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref

    ; Fresh builtins module wrapping a shallow copy of startup_builtins_dict.
    mov rdi, [rel startup_builtins_dict]
    test rdi, rdi
    jnz .have_src_bi
    mov rdi, [rel builtins_dict_global]
.have_src_bi:
    call dict_copy_shallow
    test rax, rax
    jz .oom
    mov r12, rax
    CSTRING rdi, "builtins"
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax                ; rbx = new builtins module (owned)
    mov rdi, r12
    call obj_decref
    mov rdi, rbx
    call module_intern_names
    mov [r15 + InterpState.builtins], rbx
    mov rdi, r14
    mov rsi, [rbp - SMCS_KEY]
    mov rdx, rbx
    call dict_set_str
    mov rdi, r13
    mov rsi, [rbp - SMCS_KEY]
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref

    ; Register static builtin types in this subinterpreter's subclass table.
    mov rdi, [rbx + PyModuleObject.mod_dict]
    extern subclass_register_builtins
    call subclass_register_builtins

    ; Fresh __main__ module with CPython's initial namespace keys:
    ; __name__, __doc__, __package__, __spec__, __annotations__, __builtins__.
    ; (__loader__ is populated by _importlib_bootstrap.)
    CSTRING rdi, "__main__"
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, rax
    xor esi, esi
    call module_new
    mov rbx, rax                ; rbx = new __main__ module (owned)
    mov [r15 + InterpState.main_mod], rbx
    mov r12, [rbx + PyModuleObject.mod_dict]
    mov [r15 + InterpState.globals], r12
    mov rdi, r14
    mov rsi, [rbp - SMCS_KEY]
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref

    lea rdi, [rel sm_dunder_package]
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, r12
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref

    lea rdi, [rel sm_dunder_spec]
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, r12
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref

    call dict_new
    mov rbx, rax
    CSTRING rdi, "__annotations__"
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref

    CSTRING rdi, "__builtins__"
    call str_intern_cstr
    mov [rbp - SMCS_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [r15 + InterpState.builtins]
    call dict_set_str
    mov rdi, [rbp - SMCS_KEY]
    call obj_decref

    xor eax, eax
    jmp .done
.oom:
    mov eax, -1
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sys_module_clone_subinterp

;; ============================================================================
;; subinterp_clear_state(edi = run_hooks) -> void
;;
;; Tear down the current subinterpreter's Python state (optionally shutdown
;; hooks, thread-locals, modules, builtins, sys, __main__, audit hooks, intern
;; table) while its worker thread is still ATTACHED.
;; ============================================================================
DEF_FUNC subinterp_clear_state
    push rbx
    push r12

    test edi, edi
    jz .skip_hooks
    extern subinterp_run_shutdown_hooks
    call subinterp_run_shutdown_hooks
.skip_hooks:

    ; Clear this worker's thread-local dict and context vars BEFORE tearing
    ; down sys/warnings so finalizers (e.g. ResourceWarning on open files)
    ; run with a live sys module and warning filters.
    xor edi, edi
    xchg rdi, [gs:ThreadState.ts_context]
    inc qword [gs:ThreadState.ts_context_ver]
    test rdi, rdi
    jz .no_ctx_clear
    call obj_decref
.no_ctx_clear:
    mov rdi, [gs:ThreadState.ts_import_ns_portions]
    test rdi, rdi
    jz .no_ns_clear
    mov qword [gs:ThreadState.ts_import_ns_portions], 0
    call obj_decref
.no_ns_clear:
    extern tstate_list_lock
    extern rt_mutex_lock
    extern rt_mutex_unlock
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov r12, [gs:ThreadState.ts_dict]
    mov qword [gs:ThreadState.ts_dict], 0
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    test r12, r12
    jz .no_tdict_clear
    mov rdi, r12
    call obj_decref
.no_tdict_clear:

    mov rbx, [gs:ThreadState.interp]
    test rbx, rbx
    jz .done

    ; Collect cyclic garbage while __main__ and imported modules are still
    ; intact, then again after clearing __main__ (while os/sys remain live for
    ; __del__ finalizers), matching CPython's interp_finalize_modules stages.
    extern ic_qsbr_flush
    call ic_qsbr_flush
    mov rdi, [gs:ThreadState.ts_self]
    extern brc_drain_thread
    call brc_drain_thread
    extern gc_collect_gen
    mov edi, 2
    call gc_collect_gen

    ; Stage 1: remove "__main__" from sys.modules and drop main_mod WITHOUT
    ; wiping __main__.__dict__ first, then run full GC so cyclic objects'
    ; __del__ finalizers still see module globals (like `os`) before GC clears
    ; the cycle (mirrors interp_finalize_modules in src/shutdown.asm).
    mov rdi, [rbx + InterpState.sys_modules]
    test rdi, rdi
    jz .drop_main_mod
    CSTRING rdi, "__main__"
    call str_intern_cstr
    mov r12, rax
    mov rdi, [rbx + InterpState.sys_modules]
    mov rsi, r12
    extern dict_del_opt
    call dict_del_opt           ; err: cleared below if absent
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .drop_main_key
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.drop_main_key:
    mov rdi, r12
    call obj_decref
.drop_main_mod:
    mov qword [rbx + InterpState.globals], 0
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.main_mod]
    test rdi, rdi
    jz .stage1_gc
    call obj_decref
.stage1_gc:
    call ic_qsbr_flush
    mov rdi, [gs:ThreadState.ts_self]
    call brc_drain_thread
    mov edi, 2
    call gc_collect_gen

    ; Stage 2: clear sys.modules, builtin_cache, sys, builtins, and collect.
    extern dict_clear_all
    mov rdi, [rbx + InterpState.sys_modules]
    test rdi, rdi
    jz .no_mods_clear
    call dict_clear_all
.no_mods_clear:
    mov rdi, [rbx + InterpState.builtin_cache]
    test rdi, rdi
    jz .no_bcache_clear
    call dict_clear_all
.no_bcache_clear:
    mov rdi, [rbx + InterpState.sys_module]
    test rdi, rdi
    jz .no_sys_clear
    mov rdi, [rdi + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .no_sys_clear
    call dict_clear_all
.no_sys_clear:
    mov rdi, [rbx + InterpState.builtins]
    test rdi, rdi
    jz .no_bi_clear
    mov rdi, [rdi + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .no_bi_clear
    call dict_clear_all
.no_bi_clear:

    ; Drop owned InterpState references.
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.builtins]
    test rdi, rdi
    jz .drop_sys
    call obj_decref
.drop_sys:
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.sys_module]
    test rdi, rdi
    jz .drop_bcache
    call obj_decref
.drop_bcache:
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.builtin_cache]
    test rdi, rdi
    jz .drop_mods
    call obj_decref
.drop_mods:
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.sys_modules]
    test rdi, rdi
    jz .drop_audit
    call obj_decref
    mov edi, 2
    call gc_collect_gen

.drop_audit:
    ; Release per-interpreter os.register_at_fork hook lists.
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.atfork_before]
    test rdi, rdi
    jz .drop_af_p
    call obj_decref
.drop_af_p:
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.atfork_parent]
    test rdi, rdi
    jz .drop_af_c
    call obj_decref
.drop_af_c:
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.atfork_child]
    test rdi, rdi
    jz .drop_subclasses
    call obj_decref
.drop_subclasses:
    extern subclass_clear_interp
    call subclass_clear_interp
    extern pk_clear_interp
    call pk_clear_interp
    ; Release per-interpreter cached Python callables/objects.
%macro SUBINTERP_DROP_FIELD 1
    xor rdi, rdi
    xchg rdi, [rbx + InterpState.%1]
    XDECREF_V rdi, rcx
%endmacro
    SUBINTERP_DROP_FIELD codec_encode
    SUBINTERP_DROP_FIELD codec_decode
    SUBINTERP_DROP_FIELD codec_surr
    SUBINTERP_DROP_FIELD codec_devval
    SUBINTERP_DROP_FIELD tm_strptime
    SUBINTERP_DROP_FIELD et_comment_fac
    SUBINTERP_DROP_FIELD et_pi_fac
    SUBINTERP_DROP_FIELD wm_last_filters
    mov qword [rbx + InterpState.union_type_alias], 0

    mov r12, [rbx + InterpState.audit_hooks]
    test r12, r12
    jz .drop_intern
    mov rcx, [rbx + InterpState.audit_count]
    mov qword [rbx + InterpState.audit_hooks], 0
    mov qword [rbx + InterpState.audit_cap], 0
    mov qword [rbx + InterpState.audit_count], 0
    push rcx
    sub rsp, 8
.audit_loop:
    mov rcx, [rsp + 8]
    test rcx, rcx
    jz .audit_free
    dec rcx
    mov [rsp + 8], rcx
    mov rdi, [r12 + rcx*8]
    DECREF_V rdi, rax
    jmp .audit_loop
.audit_free:
    add rsp, 16
    mov rdi, r12
    extern ap_free
    call ap_free

.drop_intern:
    call ic_qsbr_flush
    mov rdi, [gs:ThreadState.ts_self]
    call brc_drain_thread

    mov r12, [rbx + InterpState.intern_slots]
    test r12, r12
    jz .done
    mov rcx, [rbx + InterpState.intern_cap]
    mov qword [rbx + InterpState.intern_slots], 0
    mov qword [rbx + InterpState.intern_cap], 0
    mov qword [rbx + InterpState.intern_used], 0
    push rcx
    sub rsp, 8
.intern_loop:
    mov rcx, [rsp + 8]
    test rcx, rcx
    jz .intern_free
    dec rcx
    mov [rsp + 8], rcx
    mov rdi, [r12 + rcx*8]
    test rdi, rdi
    jz .intern_loop
    call obj_decref
    jmp .intern_loop
.intern_free:
    add rsp, 16
    mov rdi, r12
    call ap_free

.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC subinterp_clear_state

;; ============================================================================
;; sys_path_add_script_dir(rdi = const char *pyc_path) -> void
;; Extract directory from the script path and insert at index 0 of live
;; sys.path (matching CPython's pymain_sys_path_add_path0).
;; ============================================================================
SPA_PATH   equ 8
SPA_LIST   equ 16
SPA_ARGS   equ 40               ; 3 qwords at -40, -32, -24
SPA_FRAME  equ 48               ; + 2 pushes = 64, 16-aligned
DEF_FUNC sys_path_add_script_dir, SPA_FRAME
    push rbx
    push r12

    mov rbx, rdi                ; pyc_path

    ; -P, -I, or ._pth: sys.path gets no entry for the script at all.
    extern main_sysflags
    extern pc_has_pth
    cmp byte [rel main_sysflags + SF_SAFE_PATH], 0
    jne .spa_out
    cmp byte [rel pc_has_pth], 0
    jne .spa_out
    ; An empty path is -c or stdin, whose entry CPython leaves as ''.
    cmp byte [rbx], 0
    jne .find_last
    lea rdi, [rel sm_empty]
    call str_from_cstr_heap
    jmp .set_path

.find_last:
    ; Find last '/' in path
    mov rdi, rbx
    call ap_strlen
    mov r12, rax                ; length
    mov rcx, rax

.find_slash:
    dec rcx
    js .use_dot                 ; no slash found, use "."
    cmp byte [rbx + rcx], '/'
    jne .find_slash

    ; Found slash at position rcx
    ; Create string from path[0..rcx] (the directory part)
    test rcx, rcx
    jz .use_root                ; path starts with /, use "/"

    ; Create substring
    lea rdi, [rbx]
    mov rsi, rcx                ; length (excludes the slash)
    call str_new
    jmp .set_path

.use_root:
    lea rdi, [rel sm_slash]
    call str_from_cstr_heap
    jmp .set_path

.use_dot:
    lea rdi, [rel sm_dot]
    call str_from_cstr_heap

.set_path:
    ; Insert path0 at index 0 of the live sys.path list.
    mov [rbp - SPA_PATH], rax
    call sys_get_path_list
    test rax, rax
    jz .spa_drop_path
    mov [rbp - SPA_LIST], rax
    mov [rbp - SPA_ARGS], rax
    mov rdx, V_INT(0)
    mov [rbp - SPA_ARGS + ARG1], rdx
    mov rcx, [rbp - SPA_PATH]
    mov [rbp - SPA_ARGS + ARG2], rcx
    lea rdi, [rbp - SPA_ARGS]
    mov esi, 3
    extern list_method_insert
    call list_method_insert     ; err: ignored if sys.path is unmodifiable
    ERR_NULL .spa_ins_err
    DECREF_V rax, rcx
    jmp .spa_drop_list
.spa_ins_err:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .spa_drop_list
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.spa_drop_list:
    mov rdi, [rbp - SPA_LIST]
    call obj_decref
.spa_drop_path:
    mov rdi, [rbp - SPA_PATH]
    DECREF_V rdi, rcx

.spa_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC sys_path_add_script_dir

;; ============================================================================
;; Data
;; ============================================================================

;; ============================================================================
;; sys.intern(string) -> string
;;
;; A real intern table, so `sys.intern(a) is sys.intern(b)` for equal strings.
;; functools and enum both intern names and then compare them with `is`.
;; ============================================================================
;; sys.getfilesystemencodeerrors() -> 'surrogateescape'
DEF_FUNC_LOCAL sys_getfsencodeerrors_func
    lea rdi, [rel sm_surrogateescape]
    call str_from_cstr_heap
    leave
    ret
END_FUNC sys_getfsencodeerrors_func

; sys_audit_fn and sys_addaudithook_fn live in src/audit.asm.

;; ============================================================================
;; sys_decode_argv_cstr(rdi = const char *s) -> rax = owned PyStrObject*
;; Decode a raw C argv / path string using the active filesystem/locale
;; encoding + PEP 383 surrogateescape (ASCII when utf8_mode == 0 in C/POSIX
;; locale, UTF-8 otherwise).
;; ============================================================================
global sys_decode_argv_cstr
DEF_FUNC sys_decode_argv_cstr, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call ap_strlen
    mov rdi, rbx
    mov rsi, rax
    extern main_posix_locale
    cmp byte [rel main_sysflags + SF_UTF8_MODE], 0
    jne .sdac_utf8
    cmp byte [rel main_posix_locale], 0
    je .sdac_utf8
    extern posix_fs_decode_ascii_bytes
    call posix_fs_decode_ascii_bytes    ; err: returns 0 directly to caller
    pop rbx
    leave
    ret
.sdac_utf8:
    extern posix_fs_decode_bytes
    call posix_fs_decode_bytes          ; err: returns 0 directly to caller
    pop rbx
    leave
    ret
END_FUNC sys_decode_argv_cstr

;; ============================================================================
;; sys.getfilesystemencoding() -> 'ascii' (utf8_mode=0 + C locale) or 'utf-8'
DEF_FUNC_LOCAL sys_getfsencoding_func
    cmp byte [rel main_sysflags + SF_UTF8_MODE], 0
    jne .sgfe_utf8
    cmp byte [rel main_posix_locale], 0
    je .sgfe_utf8
    CSTRING rdi, "ascii"
    call str_from_cstr_heap
    leave
    ret
.sgfe_utf8:
    lea rdi, [rel sm_utf8]
    call str_from_cstr_heap
    leave
    ret
END_FUNC sys_getfsencoding_func

;; sys_intern_func(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
SI_FRAME  equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL sys_intern_func, SI_FRAME
    push rbx
    cmp rsi, 1
    jne .si_error               ; exactly one argument, as CPython requires
    mov rbx, [rdi]
    V_TEST_PTR rbx, rax
    ja .si_not_str
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .si_not_str

    ; Shares the single process-wide intern table with marshal and the compiler
    ; so `sys.intern('foo') is 'foo'` holds (relied on by functools and enum).
    mov rdi, rbx
    call str_intern
    pop rbx
    leave
    ret
.si_not_str:
    mov rsi, rbx
    extern set_type_error_with_name
    CSTRING rdi, `intern() argument must be str, not \x01`
    call set_type_error_with_name
    pop rbx
    leave
    ret
.si_error:
    SET_EXC exc_TypeError_type, "sys.intern() takes exactly one argument"
    pop rbx
    leave
    ret
END_FUNC sys_intern_func

;; ============================================================================
;; sys_getunicodeinternedsize_func(args, nargs) -> int
;; sys.getunicodeinternedsize(*, _only_immortal=False)
;; ============================================================================
extern str_intern_count
extern obj_is_true
SGUI_IMMORTAL equ 8
SGUI_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sys_getunicodeinternedsize_func, SGUI_FRAME
    lea rdx, [rel interned_size_spec]
    lea rcx, [rbp - SGUI_IMMORTAL]
    extern clinic_bind
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - SGUI_IMMORTAL]
    test rdi, rdi
    jz .do_count
    call obj_is_true
    ERR_M1 .fail
    mov edi, eax
.do_count:
    call str_intern_count
    mov rdi, rax
    call val_from_i64
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sys_getunicodeinternedsize_func

section .rodata

sm_sys:          db "sys", 0
sm_modules:      db "modules", 0
sm_path:         db "path", 0
sm_argv:         db "argv", 0
sm_maxsize:      db "maxsize", 0
sm_platform:     db "platform", 0
sm_linux:        db "linux", 0
sm_version:      db "version", 0
; platform._sys_version's regex ends in `\[([^\]]+)\]?`, so a BRACKETED
; compiler field is not optional: without it every call into `platform` raised
; "failed to parse CPython sys.version".  The name a program should read for
; the implementation is sys.implementation.name, which is "apython";
; platform.python_implementation() has no hook for one and answers "CPython".
; doc/divergences.md records that.
sm_version_val:  db "3.12.16 (apython ", VERSION_STR, ") [NASM x86-64]", 0
sm_version_info: db "version_info", 0
sm_float_info:   db "float_info", 0
sm_flags:        db "flags", 0
sm_int_info:     db "int_info", 0
sm_hash_info:    db "hash_info", 0
sm_thread_info:  db "thread_info", 0
sm_final:        db "final", 0
sm_platlibdir:   db "platlibdir", 0
sm_abiflags:     db "abiflags", 0
sm_lib:          db "lib", 0
sm_copyright:        db "copyright", 0
sm_copyright_text:
    db "Copyright (c) 2026 Jeff Garzik.", 10
    db "All Rights Reserved.", 10
    db 10
    db "Portions of the standard library are", 10
    db "Copyright (c) 2001-2026 Python Software Foundation.", 10
    db "All Rights Reserved.", 0
sm_stdout:       db "stdout", 0
sm_stderr:       db "stderr", 0
sm_stdin:        db "stdin", 0
sm_stdout_name:  db "<stdout>", 0
sm_stderr_name:  db "<stderr>", 0
sm_stdin_name:   db "<stdin>", 0
sm_mode_w:       db "w", 0
sm_mode_r:       db "r", 0
sm_exit:         db "exit", 0
sm_getrecursionlimit: db "getrecursionlimit", 0
sm_setrecursionlimit: db "setrecursionlimit", 0
sm_implementation: db "implementation", 0
sm_name:         db "name", 0
sm_apython_name: db "apython", 0
sm_cache_tag:    db "cache_tag", 0
sm_cache_tag_val: db "apython-312", 0
sm_warnoptions:  db "warnoptions", 0
sm_builtin_module_names: db "builtin_module_names", 0

; The CPython builtins this tree supplies from lib/ instead.  Each is found
; with no path entry, so saying it is built in is what a program observes.
sm_n_thread:      db "_thread", 0
sm_n_imp:         db "_imp", 0
sm_n_codecs:      db "_codecs", 0
sm_n_collections: db "_collections", 0
sm_n_string:      db "_string", 0
sm_n_random:      db "_random", 0
sm_n_typing:      db "_typing", 0
sm_n_atexit:      db "atexit", 0
sm_n_ast:         db "_ast", 0
align 8
sm_supplied_names:
    dq sm_n_thread, sm_n_imp, sm_n_codecs, sm_n_collections
    dq sm_n_string, sm_n_random, sm_n_typing
    dq sm_n_atexit, sm_n_ast
SM_SUPPLIED_COUNT equ 9
sm_audit:         db "audit", 0
sm_addaudithook:  db "addaudithook", 0
sm_getfsencoding: db "getfilesystemencoding", 0
sm_getfsencodeerrors: db "getfilesystemencodeerrors", 0
sm_surrogateescape: db "surrogateescape", 0
sm_intern:       db "intern", 0
sm_excepthook:   db "excepthook", 0
sm_dunder_excepthook: db "__excepthook__", 0
sm_dunder_unraisablehook: db "__unraisablehook__", 0
sm_unraisablehook: db "unraisablehook", 0
sm_exc_info:     db "exc_info", 0
sm_exception:    db "exception", 0
sm_hexversion:   db "hexversion", 0
sm_maxunicode:   db "maxunicode", 0
sm_float_repr_style: db "float_repr_style", 0
sm_short:        db "short", 0
sm_dont_write_bytecode: db "dont_write_bytecode", 0
sm_path_importer_cache: db "path_importer_cache", 0
sm_meta_path:    db "meta_path", 0
sm_pycache_prefix: db "pycache_prefix", 0
sm_path_hooks:   db "path_hooks", 0
sm_get_asyncgen_hooks: db "get_asyncgen_hooks", 0
sm_set_asyncgen_hooks: db "set_asyncgen_hooks", 0
sm_displayhook:  db "displayhook", 0
sm_dunder_displayhook: db "__displayhook__", 0
sm_getrefcount:  db "getrefcount", 0
sm_getallocatedblocks: db "getallocatedblocks", 0
sm_act_tramp:    db "activate_stack_trampoline", 0
sm_deact_tramp:  db "deactivate_stack_trampoline", 0
sm_is_tramp:     db "is_stack_trampoline_active", 0
sm_dbgmalloc:    db "_debugmallocstats", 0
sm_dbgmalloc_fmt: db "# allocated blocks: %ld", 10, 0
sm_is_finalizing: db "is_finalizing", 0
sm_is_gil_enabled: db "_is_gil_enabled", 0
sm_getunicodeinternedsize: db "getunicodeinternedsize", 0
sm_framework:    db "_framework", 0
sm_empty_str:    db 0
sm_dunder_stdout: db "__stdout__", 0
sm_dunder_stderr: db "__stderr__", 0
sm_dunder_stdin:  db "__stdin__", 0
sm_getframe:     db "_getframe", 0
sm_getsizeof:    db "getsizeof", 0
sm_orig_argv:    db "orig_argv", 0
sm_clear_type_cache: db "_clear_type_cache", 0
sm_current_frames: db "_current_frames", 0
sm_current_exceptions: db "_current_exceptions", 0
sm_breakpointhook: db "breakpointhook", 0
sm_dunder_breakpointhook: db "__breakpointhook__", 0
sm_api_version:  db "api_version", 0
sm_xoptions:     db "_xoptions", 0
sm_git:          db "_git", 0
sm_apython:      db "apython", 0
sm_dunder_spec:  db "__spec__", 0
sm_dunder_loader: db "__loader__", 0
sm_dunder_package: db "__package__", 0
sm_getframemodulename: db "_getframemodulename", 0
sm_settrace:     db "settrace", 0
sm_gettrace:     db "gettrace", 0
sm_setprofile:   db "setprofile", 0
sm_settraceall:  db "_settraceallthreads", 0
sm_setprofileall: db "_setprofileallthreads", 0
sm_getprofile:   db "getprofile", 0
sm_call_tracing: db "call_tracing", 0
sm_byteorder:    db "byteorder", 0
sm_little:       db "little", 0
sm_getdefaultencoding: db "getdefaultencoding", 0
sm_get_int_max_str_digits: db "get_int_max_str_digits", 0
sm_set_int_max_str_digits: db "set_int_max_str_digits", 0
sm_get_coroutine_origin_tracking_depth: db "get_coroutine_origin_tracking_depth", 0
sm_set_coroutine_origin_tracking_depth: db "set_coroutine_origin_tracking_depth", 0
sm_utf8:         db "utf-8", 0
sm_empty:        db "", 0
sm_slash:        db "/", 0
sm_dot:          db ".", 0

section .bss
global sys_path_list
sys_path_list: resq 1

global sys_module_obj
sys_module_obj: resq 1

global sys_stdout_obj
sys_stdout_obj: resq 1

startup_sys_dict:      resq 1
startup_builtins_dict: resq 1

; PEP 525's two hooks, per interpreter.  An event loop installs them so that it
; learns about every async generator started under it and can close the ones
; still suspended when it shuts down; CPython's BaseEventLoop.run_forever reads
; them on its first line, which is why their absence stopped asyncio outright.
; NULL means "no hook", which is what a program sees as None.
; asyncgen_firstiter_hook / asyncgen_finalizer_hook lives in ThreadState (src/include/threadstate.inc).

; Set once, by main's teardown, before the first finalizer runs.  It is what
; sys.is_finalizing() answers, and the reason it is here rather than in main is
; that the reader is here: a __del__ asking "am I running at shutdown?" is
; asking whether the interpreter around it is still whole, and from Python
; there is only one way to ask.
global interp_finalizing
interp_finalizing: resq 1

; PEP 567's coroutine-origin tracking depth.  Nothing here reads it -- a
; coroutine carries no cr_origin -- but asyncio's event loop SETS it on every
; run_forever and GETS it back on the way out, so a missing pair is not a
; missing feature, it is a dead event loop.  An int that remembers what it was
; told is the whole contract a caller can observe; CPython's affects only the
; traceback a coroutine created under it carries.  coroutine_origin_depth
; lives in ThreadState (src/include/threadstate.inc).

section .data
align 8
; Not in .bss: the source compiler consults this to reject an over-long
; decimal literal, and ./apython foo.py compiles before sysmodule_init runs.
global sys_int_max_str_digits
sys_int_max_str_digits: dq 4300


section .text

;; ============================================================================
;; sys.excepthook(type, value, traceback)
;;
;; The report the interpreter prints for an uncaught exception, on stderr.
;; threading saves and restores this around a thread's run(), and reads it at
;; import time -- which is where CPython's threading.py stopped.
;;
;; Only the VALUE is used: the exception object carries its own type and
;; traceback, and CPython's C hook falls back on the same when the three
;; arguments disagree.
;; ============================================================================

;; ============================================================================
;; sys_getrefcount_func(args, nargs) -> Value: the object's reference count
;;
;; The count INCLUDES the reference this call's own argument holds -- CPython
;; documents its answer as one higher than expected for exactly that reason,
;; and the args array here points into the value stack, whose slot holds one.
;; So the two agree on what a program can actually measure, which is the
;; DIFFERENCE a binding makes.
;;
;; A Value that is not a pointer -- an int immediate, a float -- is not an
;; object and has no count.  CPython's nearest thing is an immortal object,
;; and 3.12 reports 4294967295 for one; `sys.getrefcount(5)` answers that
;; there and answers it here.
;; Fails: 0
;; ============================================================================
SGR_IMMORTAL equ 4294967295
DEF_FUNC_LOCAL sys_getrefcount_func
    cmp rsi, 1
    jne .sgr_args
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .sgr_immortal
    extern obj_get_refcount
    call obj_get_refcount
    V_PACK_I64 rax, rcx
    leave
    ret
.sgr_immortal:
    mov rax, SGR_IMMORTAL
    V_PACK_I64 rax, rcx
    leave
    ret
.sgr_args:
    SET_EXC exc_TypeError_type, "getrefcount() takes exactly one argument"
    leave
    ret
END_FUNC sys_getrefcount_func

;; ============================================================================
;; sys_is_gil_enabled_func(args, nargs) -> False (free-threaded runtime)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_is_gil_enabled_func
    test rsi, rsi
    jnz .sge_args
    RET_FALSE
    leave
    ret
.sge_args:
    SET_EXC exc_TypeError_type, "_is_gil_enabled() takes no arguments"
    leave
    ret
END_FUNC sys_is_gil_enabled_func

;; ============================================================================
;; sys_getallocatedblocks_func(args, nargs) -> Value: live allocator blocks
;;
;; CPython's sys.getallocatedblocks(): how many blocks the allocator has out.
;; The absolute number means little; that it does not CLIMB across repeats of
;; one operation is what tests/raise_probe.py measures.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_getallocatedblocks_func
    test rsi, rsi
    jnz .sgab_args
    extern ap_live_blocks
    call ap_live_blocks
    V_PACK_I64 rax, rcx
    leave
    ret
.sgab_args:
    SET_EXC exc_TypeError_type, "sys.getallocatedblocks() takes no arguments (1 given)"
    RET_NULL
    leave
    ret
END_FUNC sys_getallocatedblocks_func

;; ============================================================================
;; The stack-trampoline functions: perf.asm does the work.
;;
;; sys_activate_trampoline_func(args, nargs) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_activate_trampoline_func
    cmp rsi, 1
    jne .sat_arity
    mov rax, [rdi]
    mov rsi, rax
    V_TEST_PTR rax, rcx
    ja .sat_type
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .sat_str
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .sat_str
.sat_type:
    CSTRING rdi, `activate_stack_trampoline() argument must be str, not \x01`
    call set_type_error_with_name
    RET_NULL
    leave
    ret
.sat_str:
    cmp qword [rax + PyStrObject.ob_size], 4
    jne .sat_backend
    cmp dword [rax + PyStrObject.data], "perf"
    jne .sat_backend
    extern perf_activate
    call perf_activate          ; err: eax, below
    test eax, eax
    js .sat_failed
    LOAD_NONE rax
    leave
    ret
.sat_backend:
    lea rdx, [rax + PyStrObject.data]
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "invalid backend: %s"
    extern exc_format
    call exc_format
.sat_failed:
    RET_NULL
    leave
    ret
.sat_arity:
    CSTRING rdi, "sys.activate_stack_trampoline() takes exactly one argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    leave
    ret
END_FUNC sys_activate_trampoline_func

;; sys_deactivate_trampoline_func(args, nargs) -> None
;; Fails: 0
DEF_FUNC_LOCAL sys_deactivate_trampoline_func
    test rsi, rsi
    jnz .sdt_args
    extern perf_deactivate
    call perf_deactivate
    LOAD_NONE rax
    leave
    ret
.sdt_args:
    CSTRING rdi, "sys.deactivate_stack_trampoline() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    leave
    ret
END_FUNC sys_deactivate_trampoline_func

;; sys_is_trampoline_active_func(args, nargs) -> True or False
;; Fails: 0
DEF_FUNC_LOCAL sys_is_trampoline_active_func
    test rsi, rsi
    jnz .sita_args
    extern perf_active
    xor eax, eax
    cmp byte [rel perf_active], 0
    setne al
    RET_BOOL_RAX
    leave
    ret
.sita_args:
    CSTRING rdi, "sys.is_stack_trampoline_active() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    leave
    ret
END_FUNC sys_is_trampoline_active_func

;; ============================================================================
;; sys_debugmallocstats_func(args, nargs) -> None, having written what the
;;   allocator knows to the C stderr, as CPython does
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_debugmallocstats_func
    test rsi, rsi
    jnz .sdm_args
    call ap_live_blocks
    mov rdx, rax
    mov edi, 2
    lea rsi, [rel sm_dbgmalloc_fmt]
    xor eax, eax                ; a varargs call with no vector arguments
    extern dprintf
    call dprintf wrt ..plt
    LOAD_NONE rax
    leave
    ret
.sdm_args:
    CSTRING rdi, "sys._debugmallocstats() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    leave
    ret
END_FUNC sys_debugmallocstats_func

;; ============================================================================
;; sys_is_finalizing_func(args, nargs) -> Value: True during teardown
;;
;; Whether the interpreter is shutting down.  A finalizer is the only Python
;; that runs after teardown begins, and this is the only way one can ask --
;; asyncio's BaseEventLoop.close() and unix_events.py open with it, and
;; threading, logging and concurrent.futures all branch on it before touching
;; anything they might no longer own.
;;
;; main's teardown sets the flag before the shutdown collection, which is
;; where those finalizers run, and nothing clears it: there is no way back.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_is_finalizing_func
    test rsi, rsi
    jne .sif_args
    lea rax, [rel bool_false]
    cmp qword [rel interp_finalizing], 0
    je .sif_out
    lea rax, [rel bool_true]
.sif_out:
    mov rdi, rax
    push rax
    push rax                    ; pad: obj_incref must be called aligned
    call obj_incref
    pop rax
    pop rax
    leave
    ret
.sif_args:
    SET_EXC exc_TypeError_type, "is_finalizing() takes no arguments"
    leave
    ret
END_FUNC sys_is_finalizing_func

;; ============================================================================
;; sys_get_asyncgen_hooks_func(args, nargs) -> Value: an asyncgen_hooks pair
;;
;; PEP 525.  A struct sequence rather than a namespace, because CPython's event
;; loop restores the pair by splatting it back -- `set_asyncgen_hooks(*old)` --
;; while reading .firstiter and .finalizer by name elsewhere.  NULL storage
;; reads as None, which is what "no hook" looks like from Python.
;; Fails: 0
;; ============================================================================
GAH_OBJ   equ 8
GAH_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sys_get_asyncgen_hooks_func, GAH_FRAME
    push rbx
    test rsi, rsi
    jnz .gah_args
    lea rdi, [rel asyncgen_hooks_type]
    call structseq_new
    test rax, rax
    jz .gah_nomem
    mov [rbp - GAH_OBJ], rax

    ; obj_incref answers nothing -- rax still holds the object structseq_new
    ; gave back -- so the value is carried in rbx rather than read out of rax.
    ; Taken from rax, the pair stored ITSELF in both fields, and its repr
    ; recursed until the machine stack ran out.
    mov rbx, [gs:ThreadState.asyncgen_firstiter_hook]
    test rbx, rbx
    jnz .gah_have_first
    LOAD_NONE rbx
.gah_have_first:
    mov rdi, rbx
    call obj_incref             ; structseq_set takes over a reference
    mov rdi, [rbp - GAH_OBJ]
    xor esi, esi
    mov rdx, rbx
    call structseq_set

    mov rbx, [gs:ThreadState.asyncgen_finalizer_hook]
    test rbx, rbx
    jnz .gah_have_final
    LOAD_NONE rbx
.gah_have_final:
    mov rdi, rbx
    call obj_incref
    mov rdi, [rbp - GAH_OBJ]
    mov esi, 1
    mov rdx, rbx
    call structseq_set

    mov rax, [rbp - GAH_OBJ]
    pop rbx
    leave
    ret
.gah_args:
    SET_EXC exc_TypeError_type, "get_asyncgen_hooks() takes no arguments"
.gah_nomem:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC sys_get_asyncgen_hooks_func

;; ============================================================================
;; sys_set_asyncgen_hooks_func(args, nargs) -> Value: None
;;
;; Takes firstiter and finalizer, positionally or by keyword -- CPython's event
;; loop uses the keyword form to install and the positional splat to restore.
;; An argument left out leaves that half alone, as CPython's does; None clears
;; it; anything else must be callable.
;; Fails: 0
;; ============================================================================
SAH_FINAL  equ 8            ; finalizer Value (0 = not supplied)
SAH_FIRST  equ 16           ; firstiter Value (0 = not supplied)
SAH_FRAME  equ 16           ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sys_set_asyncgen_hooks_func, SAH_FRAME
    lea rdx, [rel asyncgen_hooks_spec]
    lea rcx, [rbp - SAH_FIRST]
    call clinic_bind
    ERR_M1 .sah_bad
    ; CPython checks & audits finalizer BEFORE firstiter when both are passed.
    mov rdi, [rbp - SAH_FINAL]
    test rdi, rdi
    jz .sah_apply_first
    mov esi, 1
    call sah_store              ; err: checked via eax below
    test eax, eax
    jz .sah_bad
.sah_apply_first:
    mov rdi, [rbp - SAH_FIRST]
    test rdi, rdi
    jz .sah_done
    xor esi, esi
    call sah_store              ; err: checked via eax below
    test eax, eax
    jz .sah_bad

.sah_done:
    LOAD_NONE rax
    INCREF rax
    leave
    ret

.sah_bad:
    RET_NULL
    leave
    ret
END_FUNC sys_set_asyncgen_hooks_func

;; ============================================================================
;; sah_store(rdi = Value, esi = 0 for firstiter / 1 for finalizer)
;;   -> eax = 1 stored, 0 with an exception recorded
;; Fails: 0
;;
;; None clears the hook; anything else has to be callable, which is the one
;; thing CPython checks here.  The hook is held for the life of the setting,
;; so the previous one is released.
;; ============================================================================
SAHS_VAL   equ 8
SAHS_WHICH equ 16
SAHS_FRAME equ 16           ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL sah_store, SAHS_FRAME
    mov [rbp - SAHS_VAL], rdi
    mov [rbp - SAHS_WHICH], rsi

    LOAD_NONE rcx
    cmp rdi, rcx
    je .sahs_audit
    V_TEST_PTR rdi, rax
    ja .sahs_not_callable
    ; Callable is one line, as builtin_callable's comment says: a type whose
    ; tp_call is set has callable instances.
    mov rax, [rdi + PyObject.ob_type]
    cmp qword [rax + PyTypeObject.tp_call], 0
    je .sahs_not_callable

.sahs_audit:
    extern audit_emit_cstr0
    cmp qword [rbp - SAHS_WHICH], 0
    jne .sahs_audit_final
    CSTRING rdi, "sys.set_asyncgen_hook_firstiter"
    jmp .sahs_audit_call
.sahs_audit_final:
    CSTRING rdi, "sys.set_asyncgen_hook_finalizer"
.sahs_audit_call:
    call audit_emit_cstr0
    ERR_M1 .sahs_audit_fail

    mov rdi, [rbp - SAHS_VAL]
    LOAD_NONE rcx
    cmp rdi, rcx
    je .sahs_clear
    call obj_incref
    mov rdx, [rbp - SAHS_VAL]
    jmp .sahs_put
.sahs_clear:
    xor edx, edx
.sahs_put:
    cmp qword [rbp - SAHS_WHICH], 0
    jne .sahs_final
    mov rdi, [gs:ThreadState.asyncgen_firstiter_hook]
    mov [gs:ThreadState.asyncgen_firstiter_hook], rdx
    jmp .sahs_release
.sahs_final:
    mov rdi, [gs:ThreadState.asyncgen_finalizer_hook]
    mov [gs:ThreadState.asyncgen_finalizer_hook], rdx
.sahs_release:
    test rdi, rdi
    jz .sahs_ok
    call obj_decref
.sahs_ok:
    mov eax, 1
    leave
    ret
.sahs_audit_fail:
    RET_NULL
    leave
    ret
.sahs_not_callable:
    ; CPython names the half it was given, so the message says which argument
    ; was wrong.
    mov rsi, [rbp - SAHS_VAL]
    cmp qword [rbp - SAHS_WHICH], 0
    jne .sahs_bad_final
    CSTRING rdi, `callable firstiter expected, got \x01`
    jmp .sahs_raise
.sahs_bad_final:
    CSTRING rdi, `callable finalizer expected, got \x01`
.sahs_raise:
    call set_type_error_with_name   ; answers the 0 this function fails with
    leave
    ret
END_FUNC sah_store

; sys_displayhook_func, sys_excepthook_func, sys_unraisablehook_func live in
; src/modules/syshooks.asm.


;; ============================================================================
;; sys.exc_info() -> (type, value, traceback), or (None, None, None)
;;
;; The exception being handled -- handled_exception, which an except block
;; installs and POP_EXCEPT takes down, and which a generator carries across a
;; suspension in PyFrame.exc_state.  Reading current_exception here answered
;; None from an `await` inside a handler onwards, and answered an exception
;; that was merely in flight in places where nothing was being handled at all.
;; threading reads it to report a thread that died, and CPython's contextlib
;; and unittest both use it.
;; ============================================================================
DEF_FUNC_LOCAL sys_exc_info_func
    mov rax, [gs:ThreadState.handled_exception]
    test rax, rax
    jz .sei_none
    push rax
    sub rsp, 8
    mov edi, 3
    call tuple_new
    add rsp, 8
    pop rcx
    test rax, rax
    jz .sei_failed
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rsi, [rcx + PyObject.ob_type]
    INCREF rsi
    mov [rdx], rsi
    INCREF rcx
    mov [rdx + 8], rcx
    mov rsi, [rcx + PyExceptionObject.exc_tb]
    test rsi, rsi
    jnz .sei_have_tb
    LOAD_NONE rsi
.sei_have_tb:
    INCREF rsi
    mov [rdx + 16], rsi
    leave
    ret
.sei_failed:
    xor eax, eax
    leave
    ret

.sei_none:
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .sei_failed
    mov rdx, [rax + PyTupleObject.ob_item]
    LOAD_NONE rcx
    INCREF rcx
    mov [rdx], rcx
    INCREF rcx
    mov [rdx + 8], rcx
    INCREF rcx
    mov [rdx + 16], rcx
    leave
    ret
END_FUNC sys_exc_info_func

;; ============================================================================
;; sys.exception() -> the exception being handled, or None
;;   -> rax = Value: handled_exception with a new reference, else None
;;
;; 3.11 added this as the one-value form of exc_info(), and CPython's own
;; traceback.py is written against it -- format_exc() is literally
;; "".join(format_exception(sys.exception(), ...)), so without this every
;; traceback.format_exc() and print_exc() raised AttributeError.  pdb reads it
;; too.
;;
;; Same source as exc_info's first element and for the same reason: the
;; exception being HANDLED, not the one merely in flight.
;; ============================================================================
DEF_FUNC_LOCAL sys_exception_func
    mov rax, [gs:ThreadState.handled_exception]
    test rax, rax
    jnz .sx_have
    LOAD_NONE rax
.sx_have:
    INCREF rax
    leave
    ret
END_FUNC sys_exception_func

section .data
global sys_dlopenflags
sys_dlopenflags: dq 2               ; RTLD_NOW on Linux
section .text

;; ============================================================================
;; sys_getdlopenflags_func(args, nargs) -> Value (int)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_getdlopenflags_func
    NO_KEYWORDS_RET "getdlopenflags() takes no keyword arguments", .gdf_fail
    test rsi, rsi
    jne .gdf_arity
    mov rdi, [rel sys_dlopenflags]
    call val_from_i64
    leave
    ret
.gdf_arity:
    SET_EXC exc_TypeError_type, "getdlopenflags() takes no arguments"
.gdf_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_getdlopenflags_func

;; ============================================================================
;; sys_setdlopenflags_func(args, nargs) -> Value (None)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sys_setdlopenflags_func
    NO_KEYWORDS_RET "setdlopenflags() takes no keyword arguments", .sdf_fail
    cmp rsi, 1
    jne .sdf_arity
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .sdf_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .sdf_overflow
    mov [rel sys_dlopenflags], rax
    RET_NONE
    leave
    ret
.sdf_overflow:
    extern exc_OverflowError_type
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C int"
    leave
    ret
.sdf_arity:
    SET_EXC exc_TypeError_type, "setdlopenflags() takes exactly one argument"
    leave
    ret
.sdf_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_setdlopenflags_func

section .rodata
CLINIC_SPEC interned_size_spec, "getunicodeinternedsize", 0, 0, 0, 0, \
            "_only_immortal"
CLINIC_SPEC asyncgen_hooks_spec, "", 0, 0, 2, 2, "firstiter", "finalizer"
