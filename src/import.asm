; import.asm - Import machinery for apython
; Handles IMPORT_NAME / IMPORT_FROM opcodes and module loading

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "marshal.inc"

extern module_intern_names
extern dict_get
extern dict_set
extern dict_get_str
extern dict_set_str
extern ap_malloc
extern ap_free
extern ap_memcpy
extern ap_strlen
extern obj_decref
extern obj_incref
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern module_type
extern obj_call_n
extern exc_set_import
extern set_exception
extern str_intern_cstr
extern dict_new
extern list_new
extern list_append
extern module_new
extern fatal_error
extern eval_frame
extern frame_new
extern frame_free
extern code_from_path
extern path_is_source

; Marshal globals (save/restore across nested loads)

; sys module globals
extern sys_path_list
extern sys_module_init

; builtins
extern builtins_dict_global
extern exc_ImportError_type
extern exc_ModuleNotFoundError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_KeyError_type
extern dict_type
extern obj_is_true
extern obj_getattr_opt
extern str_concat

; The path search, src/import_find.asm
extern import_abspath
extern import_source_path
extern import_search_syspath
extern import_search_dirs
extern import_make_namespace

; Builtin modules

; --- import_module frame layout ---
IF_NAME     equ 8            ; import name str
IF_FROMLIST equ 16           ; fromlist
IF_LEVEL    equ 24           ; level (int)
IF_TOPMOD   equ 32           ; top-level module
IF_MBUF     equ 40           ; saved marshal_buf
IF_MPOS     equ 48           ; saved marshal_pos
IF_MLEN     equ 56           ; saved marshal_len
IF_MREFS    equ 64           ; saved marshal_refs
IF_MRCNT    equ 72           ; saved marshal_ref_count
IF_MRCAP    equ 80           ; saved marshal_ref_cap
IF_EXC      equ 88           ; current_exception on entry (see .import_error)
IF_POS      equ 96           ; byte position while walking a dotted name
IF_PARENT   equ 104          ; the module the next component hangs off
IF_LEAF     equ 112          ; the module the walk has reached
IF_FAILLEN  equ 120          ; length of the prefix to blame in an error
IF_FAILPAR  equ 128          ; length of its parent, when that is the reason
IF_WEND     equ 144          ; where the walked component ends
IF_WPFX     equ 152          ; the walked prefix string, owned
IF_WKEY     equ 160          ; the bare component key, owned
IF_CMOD     equ 168          ; the owned module of a sys.modules hit
IF_ARGV     equ 176          ; one-Value argument vector
IF_TMP      equ 184          ; a temporary held across a call
IF_VAL      equ 192          ; a value held across a call
IF_FRAME    equ 200            ; + 5 pushes = 240, 16-aligned

; --- import_find_and_load frame layout ---
; path_component buffer lives on stack below frame locals
FL_NAME     equ 8            ; name_str (PyObject*)
FL_LEAF     equ 16           ; leaf name cstr ptr
FL_LEAFLEN  equ 24           ; leaf name length
FL_TMP      equ 32           ; a temporary held across a call
FL_FRAME    equ 56            ; + 5 pushes = 96, 16-aligned
FL_STKSZ    equ 4096         ; stack buffer for path component

; Path buffer size
PATHBUF_SIZE equ 8192
; Room for the longest suffix this file appends after the directory and the
; module component: "/__pycache__/__init__.cpython-312.pyc" is 37 bytes.
IM_PATH_MARGIN equ 64

;; ============================================================================
;; import_init(int argc, char **argv)
;; Initialize the import system: sys module + builtins in sys.modules

;; ============================================================================
;; import_add_exe_relative_path(rdi = suffix cstr)
;; Appends <directory of the running binary>/<suffix> to sys.path.  Falls back
;; to the plain relative entry when /proc/self/exe cannot be read.

;; ============================================================================
;; import_resolve_relative(rdi = name str, rsi = globals dict, rdx = level)
;;   -> rax = the absolute name, a new reference
;; Fails: 0
;;
;; `from . import x` inside a package: level counts how far up from the
;; importing module's package to start when building the absolute name.
;; ============================================================================
IRR_NAME  equ 8
IRR_LEVEL equ 16
IRR_PKG   equ 24
IRR_LEN   equ 32
IRR_GLOBS equ 40
IRR_ARG2  equ 48            ; args[2] = level Value
IRR_ARG1  equ 56            ; args[1] = globals
IRR_ARG0  equ 64            ; args[0] = name
IRR_BUF   equ 1096          ; 1024 bytes, [rbp-1096, rbp-72)
IRR_TMP   equ 1104          ; a temporary held across a call
IRR_FRAME equ 1104          ; + 2 pushes = 1120, 16-aligned
DEF_FUNC_LOCAL import_resolve_relative, IRR_FRAME
    push rbx
    push r12
    mov [rbp - IRR_NAME], rdi
    mov [rbp - IRR_GLOBS], rsi
    mov [rbp - IRR_LEVEL], rdx

    ; CPython resolve_name: NULL globals -> KeyError("'__name__' not in globals"),
    ; non-dict globals (including explicit None) -> TypeError("globals must be a dict").
    test rsi, rsi
    jz .irr_null_globals
    V_TEST_PTR rsi, rcx
    ja .irr_bad_globals
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, dict_type
    je .irr_globals_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .irr_bad_globals
.irr_globals_ok:

    ; Once importlib is installed, delegate full PEP 328/366/451 resolution
    ; (__package__ / __spec__.parent / __name__+__path__ + warnings) to
    ; lib/_importlib_bootstrap.py::_resolve_relative.
    CSTRING rdi, "_resolve_relative"
    call im_importlib_func
    ERR_PENDING .irr_fail
    test rax, rax
    jz .irr_fallback
    mov rbx, rax                ; owned _resolve_relative fn
    mov rdi, [rbp - IRR_LEVEL]
    call val_from_i64
    mov [rbp - IRR_ARG2], rax
    mov rcx, [rbp - IRR_GLOBS]
    mov [rbp - IRR_ARG1], rcx
    mov rcx, [rbp - IRR_NAME]
    mov [rbp - IRR_ARG0], rcx
    mov rdi, rbx
    lea rsi, [rbp - IRR_ARG0]
    mov edx, 3
    call obj_call_n             ; err: tested after releasing fn & level
    mov r12, rax
    mov rdi, [rbp - IRR_ARG2]
    DECREF_V rdi, rcx
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, r12
    test rax, rax
    jz .irr_fail
    pop r12
    pop rbx
    leave
    ret

.irr_fallback:
    ; Early bootstrap fallback before _importlib_bootstrap is loaded.
    mov rsi, [rbp - IRR_GLOBS]
    mov [rbp - IRR_TMP], rsi
    lea rdi, [rel irr_package_key]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - IRR_TMP]
    mov rsi, rbx
    call dict_get           ; err: tested once the key is released
    mov [rbp - IRR_TMP], rax
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - IRR_TMP]
    ERR_PENDING .irr_fail       ; the globals held a key that would not compare
    test rax, rax
    jz .irr_no_package
    V_TEST_PTR rax, rcx
    ja .irr_no_package
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .irr_drop_no_pkg
    mov [rbp - IRR_PKG], rax
    mov rcx, [rax + PyStrObject.ob_size]
    test rcx, rcx
    jz .irr_drop_no_pkg

    ; Copy the package name, then drop one trailing component per extra level.
    lea rbx, [rbp - IRR_BUF]
    cmp rcx, 960
    jae .irr_drop_no_pkg
    mov [rbp - IRR_LEN], rcx
    mov rdi, rbx
    mov rax, [rbp - IRR_PKG]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, rcx
    call ap_memcpy
    mov rdi, [rbp - IRR_PKG]
    call obj_decref             ; drop owned __package__ ref from dict_get

    mov r12, [rbp - IRR_LEVEL]
    dec r12
.irr_strip:
    test r12, r12
    jle .irr_have_base
    mov rcx, [rbp - IRR_LEN]
.irr_find_dot:
    test rcx, rcx
    jz .irr_beyond_top
    dec rcx
    cmp byte [rbx + rcx], '.'
    jne .irr_find_dot
    mov [rbp - IRR_LEN], rcx
    dec r12
    jmp .irr_strip

.irr_have_base:
    ; Append ".name" when there is a name; `from . import x` has none.
    mov rax, [rbp - IRR_NAME]
    mov rdx, [rax + PyStrObject.ob_size]
    test rdx, rdx
    jz .irr_build
    mov rcx, [rbp - IRR_LEN]
    mov byte [rbx + rcx], '.'
    inc rcx
    mov [rbp - IRR_LEN], rcx
    lea rdi, [rbx + rcx]
    lea rsi, [rax + PyStrObject.data]
    mov [rbp - IRR_TMP], rdx
    call ap_memcpy
    mov rdx, [rbp - IRR_TMP]
    add [rbp - IRR_LEN], rdx

.irr_build:
    mov rdi, rbx
    mov rsi, [rbp - IRR_LEN]
    call str_new_heap
    pop r12
    pop rbx
    leave
    ret

.irr_null_globals:
    FAIL exc_KeyError_type, "'__name__' not in globals", .irr_fail
.irr_bad_globals:
    FAIL exc_TypeError_type, "globals must be a dict", .irr_fail
.irr_beyond_top:
    FAIL exc_ImportError_type, "attempted relative import beyond top-level package", .irr_fail
.irr_drop_no_pkg:
    mov rdi, rax
    call obj_decref
.irr_no_package:
    SET_EXC exc_ImportError_type, "attempted relative import with no known parent package"
.irr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC import_resolve_relative

;; ============================================================================
;; exe_path(rdi = a buffer, rsi = its size) -> rax = the length written, or 0
;;
;; Where this interpreter's binary is, from /proc/self/exe.  NOT from argv[0]:
;; main() shifts argv past `-t`, so argv[0] is sometimes "-t", and a bare
;; "./apython" would not survive a chdir -- which is exactly what a subprocess
;; spawned from a temporary working directory does.
;;
;; The buffer is NOT NUL-terminated by readlink, so the caller writes its own
;; terminator at the returned length; the size passed should leave room for it.
;; sys.executable and sys.prefix are the other caller.
;; ============================================================================
global exe_path
DEF_FUNC exe_path               ; + 0 pushes, 16-aligned at the call below
    mov rdx, rsi                ; size, before rdi is spent on the path
    mov rsi, rdi                ; buf
    CSTRING rdi, "/proc/self/exe"
    extern readlink
    call readlink
    test rax, rax
    jg .ep_out
    xor eax, eax                ; a failure reads as an empty path
.ep_out:
    leave
    ret
END_FUNC exe_path

;; ============================================================================
;; import_add_path_cstr(rdi = C string) -> nothing; appended to sys.path
;; ============================================================================
DEF_FUNC_LOCAL import_add_path_cstr
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rel sys_path_list]
    mov rsi, rax
    call list_append          ; err: startup, before anything can be sorting sys.path
    add rsp, 8
    pop rdi
    call obj_decref
    leave
    ret
END_FUNC import_add_path_cstr

;; ============================================================================
;; import_init(rdi=argc, rsi=argv) -> nothing
;; Initialize pathconfig, sys, builtins, and sys.path.
;; ============================================================================
II_KEY   equ 8              ; a str key, held until released
II_NAME  equ 16             ; a str name, held until released
II_FRAME equ 16             ; + 2 pushes = 32, 16-aligned
DEF_FUNC import_init, II_FRAME
    push rbx
    push r12
    mov rbx, rdi                ; argc
    mov r12, rsi                ; argv

    ; Where this interpreter's library is, before sys exists to report it.
    extern pathconfig_init
    call pathconfig_init

    ; Initialize sys module
    mov rdi, rbx
    mov rsi, r12
    call sys_module_init

    ; Cache of native built-in modules for _impcore.create_builtin so
    ; import_fresh_module() can re-import any built-in after removing it from
    ; sys.modules.  Initialize the process-wide native_builtin_cache eagerly
    ; during single-threaded startup so concurrent readers never race on init.
    call dict_new
    INTERP_SET builtin_cache, rax, rcx
    call dict_new
    extern native_builtin_cache
    mov [rel native_builtin_cache], rax
    CSTRING rdi, "sys"
    call str_intern_cstr
    mov [rbp - II_KEY], rax
    INTERP_GET rdi, builtin_cache
    mov rsi, rax
    extern sys_module_obj
    mov rdx, [rel sys_module_obj]
    call dict_set_str
    mov rdi, [rbp - II_KEY]
    call obj_decref
    mov rdi, [rel sys_module_obj]
    call module_intern_names

    ; Register builtins module in sys.modules
    lea rdi, [rel im_builtins]
    call str_intern_cstr
    mov [rbp - II_KEY], rax

    ; Create builtins module wrapping existing builtins dict
    lea rdi, [rel im_builtins]
    call str_intern_cstr
    mov [rbp - II_NAME], rax
    mov rdi, rax
    mov rsi, [rel builtins_dict_global]
    call module_new
    mov rbx, rax                ; builtins module
    ; Kept, borrowed, because a module-level builtin's __self__ IS this module
    ; in CPython -- `len.__self__` is <module 'builtins'> there, and pickling
    ; a builtin by name goes through it.  sys.modules holds the reference.
    INTERP_SET builtins, rax, rcx
    mov rdi, rax
    call module_intern_names
    mov rdi, [rbp - II_NAME]    ; DECREF name (module_new INCREF'd)
    call obj_decref

    ; dict_set(sys_modules, "builtins", builtins_module)
    INTERP_GET rdi, sys_modules
    mov rsi, [rbp - II_KEY]     ; key = "builtins"
    mov rdx, rbx
    call dict_set_str
    INTERP_GET rdi, builtin_cache
    mov rsi, [rbp - II_KEY]
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - II_KEY]     ; DECREF key (dict_set INCREF'd)
    call obj_decref
    mov rdi, rbx                ; DECREF module (dict_set INCREF'd)
    call obj_decref

    ; Cache the interned "__import__" key and default builtin object so
    ; IMPORT_NAME can detect overrides in one pointer comparison.
    CSTRING rdi, "__import__"
    call str_intern_cstr
    mov [rel builtin_import_key], rax
    mov rdi, [rel builtins_dict_global]
    mov rsi, rax
    call dict_get_str
    mov [rel builtin_import_obj], rax

    ; All remaining rows in builtin_module_table are instantiated lazily on
    ; first import via imp_create_builtin_native, matching CPython's startup
    ; sys.modules and skipping unused module initialization (curses, sqlite3,
    ; ssl, etc.).

    ; If <exe>._pth was found, sys.path comes solely from it (ignoring
    ; PYTHONPATH and default stdlib/lib paths), matching CPython's getpath.
    extern pc_has_pth
    extern pathconfig_fill_pth
    cmp byte [rel pc_has_pth], 0
    je .ii_normal_paths
    mov rdi, [rel sys_path_list]
    call pathconfig_fill_pth
    jmp .ii_paths_done
.ii_normal_paths:

    ; PYTHONPATH, colon-separated, appended in order (skipped under -E or -I).
    ; Any stdlib directory on sys.path is configured explicitly by the caller.
    extern main_sysflags
    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .no_pythonpath
    CSTRING rdi, "PYTHONPATH"
    extern getenv
    call getenv
    test rax, rax
    jz .no_pythonpath
    mov r12, rax                ; cursor over the value
.pp_entry:
    cmp byte [r12], 0
    je .no_pythonpath
    ; measure up to ':' or NUL
    xor ecx, ecx
.pp_scan:
    movzx eax, byte [r12 + rcx]
    test al, al
    jz .pp_have_len
    cmp al, ':'
    je .pp_have_len
    inc rcx
    jmp .pp_scan
.pp_have_len:
    test rcx, rcx
    jz .pp_skip_sep             ; empty entry
    mov rdi, r12
    mov rsi, rcx
    mov [rbp - II_NAME], rcx
    call str_new_heap
    mov [rbp - II_KEY], rax
    mov rdi, [rel sys_path_list]
    mov rsi, rax
    call list_append          ; err: startup, before anything can be sorting sys.path
    mov rdi, [rbp - II_KEY]
    call obj_decref
    mov rcx, [rbp - II_NAME]
.pp_skip_sep:
    add r12, rcx
    cmp byte [r12], 0
    je .no_pythonpath
    inc r12                     ; step over the ':'
    jmp .pp_entry
.no_pythonpath:

    ; The library apython ships, last, and found relative to the interpreter
    ; binary rather than the working directory -- a relative "lib" entry only
    ; resolved when apython happened to be run from its own source tree, so
    ; `import itertools` worked there and nowhere else.
    ;
    ; Two directories, in this order.  stdlib/ is CPython's own Lib/,
    ; unmodified; lib/ is what stands in for CPython's C modules (_io,
    ; _socket, _thread, ...).  The stand-ins come SECOND so that no name in
    ; lib/ can shadow a CPython module of the same name: a module that needs
    ; to differ from CPython's is a bug or a C module, and either way it does
    ; not belong ahead of the real one.
    ; Their locations come from pathconfig.asm, which knows the build tree
    ; from an installation.
    extern pc_zippath, pc_stdlib, pc_dynload, pc_extra
    lea rdi, [rel pc_zippath]
    call import_add_path_cstr
    lea rdi, [rel pc_stdlib]
    call import_add_path_cstr
    lea rdi, [rel pc_dynload]
    call import_add_path_cstr
    cmp byte [rel pc_extra], 0
    je .ii_paths_done
    lea rdi, [rel pc_extra]
    call import_add_path_cstr
.ii_paths_done:

    pop r12
    pop rbx
    leave
    ret
END_FUNC import_init

;; ============================================================================
;; import_set_no_module(rdi = name C string, rsi = name length,
;;                      rdx = parent length or 0)
;;   -> rax = 0, always, with the ModuleNotFoundError pending
;;
;; Raises ModuleNotFoundError, matching CPython's two wordings:
;;
;;     No module named 'a.b'
;;     No module named 'a.b'; 'a' is not a package
;;
;; The name is given as a LENGTH into the full dotted string rather than as a
;; NUL-terminated one, because the prefix to blame is rarely the whole request:
;; `import sys.foo.bar` fails at `sys.foo`, and CPython names that.  The parent
;; is a second length into the same buffer, so neither needs a copy.
;; ============================================================================
IRNM_BUF equ 520                ; + 3 pushes = 544, 16-aligned
DEF_FUNC_LOCAL import_set_no_module, IRNM_BUF
    push rbx
    push r12
    push r13
    mov rbx, rdi                ; the name buffer
    mov r12, rsi                ; the name length
    mov r13, rdx                ; the parent length, or 0
    lea rdi, [rbp - IRNM_BUF]
    xor ecx, ecx
    lea rdx, [rel im_no_module_prefix]
    call irnm_cat_cstr
    mov rdx, rbx
    mov rsi, r12
    call irnm_cat_n
    mov byte [rdi + rcx], 0x27  ; closing quote
    inc rcx
    test r13, r13
    jz .irnm_done
    lea rdx, [rel im_not_pkg_mid]
    call irnm_cat_cstr
    mov rdx, rbx
    mov rsi, r13
    call irnm_cat_n
    lea rdx, [rel im_not_pkg_tail]
    call irnm_cat_cstr
.irnm_done:
    mov byte [rdi + rcx], 0
    ; .name is the prefix that actually failed -- `import sys.foo.bar` reports
    ; 'sys.foo' -- so it is built from the same two values the message used.
    push rdi                    ; the message buffer, on this frame
    sub rsp, 8
    mov rdi, rbx
    mov rsi, r12
    call str_new_heap           ; 0 is tolerated: it becomes None
    add rsp, 8
    pop rsi                     ; the message
    mov rdx, rax                ; .name
    lea rdi, [rel exc_ModuleNotFoundError_type]
    xor ecx, ecx                ; .path is None
    mov r8d, 1                  ; the name string is ours to hand over
    call exc_set_import         ; rax = 0
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC import_set_no_module

;; ============================================================================
;; irnm_cat_cstr(rdi = buffer, rcx = offset, rdx = NUL-terminated source)
;;     -> rcx advanced.  Clobbers rax and rdx only; rdi and every other
;;        register the caller is holding survive, because the caller keeps its
;;        buffer in rdi across a run of these.
;; ============================================================================
DEF_FUNC_BARE_LOCAL irnm_cat_cstr
.loop:
    movzx eax, byte [rdx]
    test al, al
    jz .done
    inc rdx
    cmp rcx, IRNM_BUF - 64      ; room for the longest remaining tail
    jae .done
    mov [rdi + rcx], al
    inc rcx
    jmp .loop
.done:
    ret
END_FUNC irnm_cat_cstr

;; ============================================================================
;; irnm_cat_n(rdi = buffer, rcx = offset, rdx = source, rsi = source length)
;;     -> rcx advanced.  Same contract as irnm_cat_cstr, for a counted string.
;; ============================================================================
DEF_FUNC_BARE_LOCAL irnm_cat_n
    xor eax, eax
.loop:
    cmp rax, rsi
    jae .done
    cmp rcx, IRNM_BUF - 64
    jae .done
    mov r8b, [rdx + rax]
    mov [rdi + rcx], r8b
    inc rax
    inc rcx
    jmp .loop
.done:
    ret
END_FUNC irnm_cat_n

;; ============================================================================
;; import_clear_attr_error() -> void
;;
;; A module's PEP 562 __getattr__ may raise AttributeError, and module_getattr
;; leaves that pending with attr_error_pending set so getattr()'s default and
;; hasattr() can still see it.  The import machinery asks modules for names it
;; expects to be missing -- `__path__` on a plain module, and the attribute
;; IMPORT_FROM is about before it tries a submodule of the same name -- and for
;; those a miss is an answer, not a failure.  CPython reads them with
;; _PyObject_LookupAttr, which swallows the AttributeError for the same reason.
;;
;; Only an AttributeError the hook raised is cleared: attr_error_pending says
;; so, and anything else pending is a real failure that must keep propagating.
;; ============================================================================
global import_clear_attr_error
DEF_FUNC import_clear_attr_error
    extern attr_miss_swallow
    call attr_miss_swallow      ; which RELEASES it; zeroing the word leaked it
    leave
    ret
END_FUNC import_clear_attr_error

;; ============================================================================
;; import_parent_is_package(rdi = whatever sys.modules holds for the parent)
;;     -> rax = 1 if a submodule of it may be imported, 0 if not
;; Fails: -1
;;
;; CPython reads `parent.__path__` and turns an AttributeError into "'a' is not
;; a package".  A plain module without __path__ answers no, and so does the
;; None a blocker leaves behind -- which is why `import blocked.sub` reports
;; not-a-package rather than the halted message.
;;
;; Anything that is NOT a plain module answers YES, deliberately.  A module
;; subclass (the lazy-import trick) keeps its __path__ somewhere this cannot
;; see, and refusing it would break an import that works today; the cost is
;; that an exotic non-package object left in sys.modules keeps the older,
;; shorter message.  None is excluded from that leniency because a blocker is
;; the one case where the object is known not to be a package at all.
;; ============================================================================
IPP_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL import_parent_is_package, IPP_FRAME
    push rbx
    mov rbx, rdi
    test rbx, rbx
    jz .ipp_no
    V_TEST_PTR rbx, rax
    ja .ipp_yes                 ; an immediate is not a module; be lenient
    LOAD_NONE rax
    cmp rbx, rax
    je .ipp_no
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, module_type
    jne .ipp_yes
    mov rax, [rbx + PyModuleObject.mod_dict]
    test rax, rax
    jz .ipp_no

    ; the interned "__path__", built once and kept for the process
    mov rax, [rel im_path_key]
    test rax, rax
    jnz .ipp_have_key
    lea rdi, [rel im_dunder_path]
    call str_intern_cstr
    test rax, rax
    jz .ipp_yes                 ; out of memory: do not invent a refusal
    mov [rel im_path_key], rax
.ipp_have_key:
    mov rsi, rax
    mov rdi, [rbx + PyModuleObject.mod_dict]
    call dict_get           ; a Value; 0 is the miss
    ERR_PENDING .ipp_raised
    test rax, rax
    jz .ipp_no
    DECREF_V rax, rcx
.ipp_yes:
    mov eax, 1
    pop rbx
    leave
    ret
.ipp_no:
    xor eax, eax
    pop rbx
    leave
    ret
.ipp_raised:                    ; the module's dict could not be searched
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC import_parent_is_package

;; ============================================================================
;; import_set_halted(rdi = module name C string)
;;   -> rax = 0, always, with the ModuleNotFoundError pending
;;
;; A None sitting in sys.modules is a deliberate BLOCK, not a cached module
;; (e.g. `test.support.import_fresh_module(m, blocked=[x])`), so importing it
;; raises ModuleNotFoundError.
;;
;; CPython raises this from _bootstrap._find_and_load, right after the
;; sys.modules hit and before anything else, so it is checked for the name
;; actually being imported and only for that name -- `import a.b` with `a`
;; blocked is reported by the parent's own "is not a package" path instead.
;; The type is ModuleNotFoundError, an ImportError subclass.
;; ============================================================================
IRH_BUF equ 264                 ; + 1 push = 272, 16-aligned
DEF_FUNC_LOCAL import_set_halted, IRH_BUF
    push rbx
    mov rbx, rdi                ; the name, kept across the message build
    mov rsi, rdi                ; the name
    lea rdi, [rbp - IRH_BUF]
    xor ecx, ecx
    lea rdx, [rel im_halted_prefix]
.irh_prefix:
    movzx eax, byte [rdx]
    test al, al
    jz .irh_name
    inc rdx
    mov [rdi + rcx], al
    inc rcx
    jmp .irh_prefix
.irh_name:
    movzx eax, byte [rsi]
    test al, al
    jz .irh_suffix
    inc rsi
    cmp rcx, IRH_BUF - 40       ; room for the whole suffix and the NUL
    jae .irh_suffix
    mov [rdi + rcx], al
    inc rcx
    jmp .irh_name
.irh_suffix:
    lea rdx, [rel im_halted_suffix]
.irh_suffix_loop:
    movzx eax, byte [rdx]
    test al, al
    jz .irh_done
    inc rdx
    mov [rdi + rcx], al
    inc rcx
    jmp .irh_suffix_loop
.irh_done:
    mov byte [rdi + rcx], 0
    ; CPython sets .name to the module that was blocked, and leaves .path None.
    ; The string is built only for this, and nothing here reads it again,
    ; so it is handed over to be released there.
    push rdi                    ; the message buffer, on this frame
    sub rsp, 8
    mov rdi, rbx
    call str_from_cstr_heap     ; 0 is tolerated: it becomes None
    add rsp, 8
    pop rsi                     ; the message
    mov rdx, rax                ; .name
    lea rdi, [rel exc_ModuleNotFoundError_type]
    xor ecx, ecx                ; .path is None
    mov r8d, 1                  ; the name string is ours to hand over
    call exc_set_import         ; rax = 0
    pop rbx
    leave
    ret
END_FUNC import_set_halted

;; ============================================================================
;; import_module_level(rdi = name, rsi = globals, rdx = fromlist, rcx = level)
;;   -> rax = module (new reference), or 0 with exception pending
;; Fails: 0
;;
;; Unified implementation of CPython's PyImport_ImportModuleLevelObject,
;; shared by both builtin __import__() and IMPORT_NAME.
;; ============================================================================
IML_NAME     equ 8
IML_GLOBALS  equ 16
IML_FROMLIST equ 24
IML_LEVEL    equ 32
IML_ABSNAME  equ 40          ; owned PyStrObject*
IML_MOD      equ 48          ; owned Value
IML_ARG1     equ 56          ; call args[1] (higher addr)
IML_ARG0     equ 64          ; call args[0] (lower addr)
IML_EXC      equ 72          ; saved current_exception on entry
IML_T1       equ 80          ; importtime start ns
IML_PREVACC  equ 88          ; importtime saved accumulated ns
IML_FRAME    equ 88          ; + 3 pushes = 112, 16-aligned
global import_module_level
DEF_FUNC import_module_level, IML_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - IML_NAME], rdi
    mov [rbp - IML_GLOBALS], rsi
    mov [rbp - IML_FROMLIST], rdx
    mov [rbp - IML_LEVEL], rcx
    mov qword [rbp - IML_ABSNAME], 0
    mov qword [rbp - IML_MOD], 0
    DUNDER_EXC_SAVE [rbp - IML_EXC]

    ; Validate name is str (or str subclass)
    test rdi, rdi
    jz .iml_empty_name
    V_TEST_PTR rdi, rax
    ja .iml_bad_name
    mov rax, [rdi + PyObject.ob_type]
    lea r8, [rel str_type]
    cmp rax, r8
    je .iml_name_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .iml_bad_name
.iml_name_ok:

    ; Validate level >= 0
    cmp qword [rbp - IML_LEVEL], 0
    jl .iml_neg_level
    jg .iml_rel_name

    ; level == 0: empty name is ValueError("Empty module name")
    cmp qword [rdi + PyStrObject.ob_size], 0
    je .iml_empty_name
    mov [rbp - IML_ABSNAME], rdi
    call obj_incref
    jmp .iml_have_absname

.iml_rel_name:
    mov rdi, [rbp - IML_NAME]
    mov rsi, [rbp - IML_GLOBALS]
    mov rdx, [rbp - IML_LEVEL]
    call import_resolve_relative
    ERR_NULL .iml_fail
    mov [rbp - IML_ABSNAME], rax

.iml_have_absname:
    ; Fast path: check sys.modules[abs_name]
    INTERP_GET rdi, sys_modules
    mov rsi, [rbp - IML_ABSNAME]
    call dict_get
    ERR_PENDING .iml_fail
    test rax, rax
    jz .iml_load
    LOAD_NONE rcx
    cmp rax, rcx
    je .iml_cached_none

    mov [rbp - IML_MOD], rax

    ; Wait for concurrent initialization in another thread if threaded
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je .iml_cached_ready
    CSTRING rdi, "_ensure_initialized"
    call im_importlib_func
    ERR_PENDING .iml_fail
    test rax, rax
    jz .iml_cached_ready
    mov rbx, rax                ; owned helper
    mov rcx, [rbp - IML_ABSNAME]
    mov [rbp - IML_ARG0], rcx
    mov rdi, rbx
    lea rsi, [rbp - IML_ARG0]
    mov edx, 1
    call obj_call_n             ; err: tested after decref
    mov r12, rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    test r12, r12
    jz .iml_fail
    DECREF_V r12, rcx
    ; Re-fetch sys.modules[abs_name] after waiting
    INTERP_GET rdi, sys_modules
    mov rsi, [rbp - IML_ABSNAME]
    call dict_get
    ERR_PENDING .iml_fail
    mov rdi, [rbp - IML_MOD]
    mov [rbp - IML_MOD], rax
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .iml_load
    LOAD_NONE rcx
    cmp rax, rcx
    jne .iml_cached_ready
    mov qword [rbp - IML_MOD], 0
    jmp .iml_cached_none

.iml_cached_ready:
    mov rax, [rbp - IML_MOD]
    INTERP_GET rcx, array_mod
    test rcx, rcx
    jz .iml_have_mod
    cmp rax, rcx
    jne .iml_have_mod
    extern array_register_abc
    call array_register_abc
    jmp .iml_have_mod

.iml_cached_none:
    mov rdi, rax
    call obj_decref

.iml_load:
    ; Prefer importlib._bootstrap._find_and_load once bootstrap has run
    CSTRING rdi, "_find_and_load"
    call im_importlib_func
    ERR_PENDING .iml_fail
    test rax, rax
    jz .iml_load_asm
    mov rbx, rax                ; owned _find_and_load
    extern main_import_time
    cmp byte [rel main_import_time], 0
    je .iml_no_t1
    call import_time_enter
    mov [rbp - IML_T1], rax
    mov [rbp - IML_PREVACC], rdx
.iml_no_t1:
    mov rcx, [rbp - IML_ABSNAME]
    mov [rbp - IML_ARG0], rcx
    mov rdi, rbx
    lea rsi, [rbp - IML_ARG0]
    mov edx, 1
    call obj_call_n             ; err: tested after decref
    mov r12, rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    cmp byte [rel main_import_time], 0
    je .iml_no_t2
    mov rdi, [rbp - IML_ABSNAME]
    mov rsi, [rbp - IML_T1]
    mov rdx, [rbp - IML_PREVACC]
    call import_time_exit
.iml_no_t2:
    test r12, r12
    jz .iml_fail
    mov [rbp - IML_MOD], r12
    jmp .iml_have_mod

.iml_load_asm:
    ; Early startup before _importlib_bootstrap is installed
    cmp byte [rel main_import_time], 0
    je .iml_asm_no_t1
    call import_time_enter
    mov [rbp - IML_T1], rax
    mov [rbp - IML_PREVACC], rdx
.iml_asm_no_t1:
    mov rdi, [rbp - IML_ABSNAME]
    mov rsi, [rbp - IML_FROMLIST]
    xor edx, edx
    call import_module_asm      ; err: checked below after import_time_exit
    mov r12, rax
    cmp byte [rel main_import_time], 0
    je .iml_asm_no_t2
    mov rdi, [rbp - IML_ABSNAME]
    mov rsi, [rbp - IML_T1]
    mov rdx, [rbp - IML_PREVACC]
    call import_time_exit
.iml_asm_no_t2:
    test r12, r12
    jz .iml_fail
    mov [rbp - IML_MOD], r12
    jmp .iml_return_mod

.iml_have_mod:
    ; Decide whether fromlist is truthy (CPython PyImport_ImportModuleLevelObject)
    mov rax, [rbp - IML_FROMLIST]
    test rax, rax
    jz .iml_no_from
    LOAD_NONE rcx
    cmp rax, rcx
    je .iml_no_from
    mov rdi, rax
    call obj_is_true
    ERR_M1 .iml_fail
    test eax, eax
    jz .iml_no_from

    ; Non-empty fromlist: if mod has __path__, call _handle_fromlist
    CSTRING rdi, "__path__"
    call str_intern_cstr
    mov rbx, rax
    mov rdi, [rbp - IML_MOD]
    mov rsi, rbx
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    DUNDER_RAISED [rbp - IML_EXC], .iml_fail
    test r12, r12
    jz .iml_return_mod
    DECREF_V r12, rcx

    CSTRING rdi, "_handle_fromlist"
    call im_importlib_func
    ERR_PENDING .iml_fail
    test rax, rax
    jz .iml_return_mod
    mov rbx, rax                ; owned _handle_fromlist
    mov rcx, [rbp - IML_MOD]
    mov [rbp - IML_ARG0], rcx
    mov rcx, [rbp - IML_FROMLIST]
    mov [rbp - IML_ARG1], rcx
    mov rdi, rbx
    lea rsi, [rbp - IML_ARG0]
    mov edx, 2
    call obj_call_n             ; err: tested after decref
    mov r12, rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    test r12, r12
    jz .iml_fail
    mov rdi, [rbp - IML_MOD]
    mov [rbp - IML_MOD], r12
    DECREF_V rdi, rcx
    jmp .iml_return_mod

.iml_no_from:
    ; Empty fromlist: return top-level (level==0) or prefix up to first dot in name
    mov r12, [rbp - IML_NAME]
    mov r13, [r12 + PyStrObject.ob_size]
    cmp qword [rbp - IML_LEVEL], 0
    je .iml_scan_dot
    test r13, r13
    jz .iml_return_mod          ; relative empty name -> return mod directly
.iml_scan_dot:
    lea r8, [r12 + PyStrObject.data]
    xor ebx, ebx
.iml_dot_loop:
    cmp rbx, r13
    jae .iml_return_mod         ; no dot in name -> return mod directly
    cmp byte [r8 + rbx], '.'
    je .iml_have_dot
    inc rbx
    jmp .iml_dot_loop

.iml_have_dot:
    cmp qword [rbp - IML_LEVEL], 0
    jne .iml_rel_no_from
    ; level == 0: recursively import front = name[:dot]
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, rbx
    call str_new_heap
    mov r12, rax
    mov rdi, r12
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    call import_module_level    ; err: checked after releasing front
    mov r13, rax
    mov rdi, r12
    call obj_decref
    test r13, r13
    jz .iml_fail
    mov rdi, [rbp - IML_MOD]
    mov [rbp - IML_MOD], r13
    DECREF_V rdi, rcx
    jmp .iml_return_mod

.iml_rel_no_from:
    ; level > 0, dotted name: to_return = abs_name[:len(abs_name) - (len(name) - dot)]
    mov rcx, r13
    sub rcx, rbx                ; cut_off = len(name) - dot
    mov r12, [rbp - IML_ABSNAME]
    mov rsi, [r12 + PyStrObject.ob_size]
    sub rsi, rcx
    lea rdi, [r12 + PyStrObject.data]
    call str_new_heap
    mov r12, rax                ; owned to_return
    INTERP_GET rdi, sys_modules
    mov rsi, r12
    call dict_get               ; err: tested after releasing to_return
    mov r13, rax
    ERR_PENDING .iml_rel_missing_drop
    test r13, r13
    jz .iml_rel_not_in_sysmod
    mov rdi, r12
    call obj_decref
    mov rdi, [rbp - IML_MOD]
    mov [rbp - IML_MOD], r13
    DECREF_V rdi, rcx
    jmp .iml_return_mod

.iml_rel_not_in_sysmod:
    mov rdi, r12
    call obj_decref
    SET_EXC exc_KeyError_type, "module not in sys.modules as expected"
    jmp .iml_fail
.iml_rel_missing_drop:
    mov rdi, r12
    call obj_decref
    jmp .iml_fail

.iml_empty_name:
    FAIL exc_ValueError_type, "Empty module name", .iml_fail
.iml_bad_name:
    FAIL exc_TypeError_type, "module name must be a string", .iml_fail
.iml_neg_level:
    FAIL exc_ValueError_type, "level must be >= 0", .iml_fail

.iml_return_mod:
    mov rdi, [rbp - IML_ABSNAME]
    test rdi, rdi
    jz .iml_ret_ok
    call obj_decref
.iml_ret_ok:
    mov rax, [rbp - IML_MOD]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.iml_fail:
    mov rdi, [rbp - IML_MOD]
    DECREF_V rdi, rcx
    mov rdi, [rbp - IML_ABSNAME]
    test rdi, rdi
    jz .iml_ret_zero
    call obj_decref
.iml_ret_zero:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC import_module_level

;; ============================================================================
;; import_module(PyObject *name_str, PyObject *fromlist, int64_t level) -> PyObject*
;; Fails: 0
;; Compatibility wrapper for internal callers passing (name, fromlist, level).
;; ============================================================================
DEF_FUNC_BARE import_module
    mov rcx, rdx                ; level
    mov rdx, rsi                ; fromlist
    xor esi, esi                ; globals = NULL
    jmp import_module_level
END_FUNC import_module

;; ============================================================================
;; import_module_asm(PyObject *name_str, PyObject *fromlist, int64_t level) -> PyObject*
;; Fails: 0
;; Early-bootstrap fallback loader used before _importlib_bootstrap is installed.
;; ============================================================================
DEF_FUNC_LOCAL import_module_asm, IF_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [rbp - IF_NAME], rdi        ; name_str
    mov [rbp - IF_FROMLIST], rsi    ; fromlist
    mov [rbp - IF_LEVEL], rdx       ; level
    DUNDER_EXC_SAVE [rbp - IF_EXC]  ; see .import_error

    ; Get name as C string for comparisons
    mov rdi, [rbp - IF_NAME]
    lea rbx, [rdi + PyStrObject.data]  ; rbx = name cstr
    mov r14, [rdi + PyStrObject.ob_size] ; r14 = name length
    mov [rbp - IF_FAILLEN], r14     ; blame the whole name unless a walk
    mov qword [rbp - IF_FAILPAR], 0 ; narrows it to a failing prefix

    ; Check sys.modules first
    INTERP_GET rdi, sys_modules
    mov rsi, [rbp - IF_NAME]
    call dict_get
    ERR_PENDING .fail           ; nothing is held yet
    test rax, rax
    jnz .found_cached
.not_cached:

    ; For dotted names (a.b.c), import each component
    ; First, check if name contains a dot
    xor ecx, ecx
.find_dot:
    cmp rcx, r14
    jge .no_dot
    cmp byte [rbx + rcx], '.'
    je .has_dots
    inc rcx
    jmp .find_dot

.no_dot:
    ; Simple name, no dots
    mov rdi, [rbp - IF_NAME]
    call import_find_and_load   ; err: either 0 goes to .import_error, which asks what was raised
    test rax, rax
    jz .import_error
    mov r12, rax                ; r12 = module

    ; If fromlist is empty/None, return this module
    ; If fromlist is non-empty, return this module (it's already the leaf)
    mov rax, r12
    jmp .done

.has_dots:
    ; Dotted name: import each prefix in turn, `a`, then `a.b`, then `a.b.c`,
    ; binding each as an attribute of the one before.  Importing only the
    ; first component and then the whole name skipped the intermediate
    ; packages entirely, so anything three deep -- `import a.b.c` -- reported
    ; ModuleNotFoundError, and the submodule was hung off the *top* package
    ; rather than its own parent.
    mov qword [rbp - IF_POS], 0
    mov qword [rbp - IF_PARENT], 0
    mov qword [rbp - IF_LEAF], 0
    mov qword [rbp - IF_TOPMOD], 0

.walk_component:
    ; The prefix ends at the next dot, or at the end of the name.
    mov rcx, [rbp - IF_POS]
.walk_scan:
    cmp rcx, r14
    jae .walk_have_end
    cmp byte [rbx + rcx], '.'
    je .walk_have_end
    inc rcx
    jmp .walk_scan
.walk_have_end:
    mov [rbp - IF_WEND], rcx    ; where this component ends
    mov rdi, rbx
    mov rsi, rcx
    call str_new_heap           ; the prefix, "a" then "a.b" then "a.b.c"
    test rax, rax
    jz .walk_oom
    mov [rbp - IF_WPFX], rax

    INTERP_GET rdi, sys_modules
    mov rsi, rax
    call dict_get
    ERR_PENDING .walk_get_raised
    test rax, rax               ; dict_get answers with an owned Value; 0 is the miss
    jz .walk_not_in_sysmod
    mov [rbp - IF_TMP], rax
    DECREF_V rax, rcx           ; sys.modules still owns the entry
    mov rax, [rbp - IF_TMP]
    jmp .walk_have_module
.walk_not_in_sysmod:

    ; A parent that is not a package cannot have submodules -- but ONLY ask
    ; that once the child's own sys.modules entry has missed, which is
    ; CPython's order in _find_and_load_unlocked:
    ;
    ;     if parent not in sys.modules: import_(parent)
    ;     # Crazy side-effects!
    ;     if name in sys.modules: return sys.modules[name]
    ;     parent_module = sys.modules[parent]
    ;     try: path = parent_module.__path__
    ;     except AttributeError: ... 'x' is not a package
    ;
    ; A package may install its own submodule there, and `os` is exactly that
    ; arrangement: it is NOT a package, and lib/os.py ends with
    ; `sys.modules['os.path'] = path`.  Asking about `os.__path__` first made
    ; `import os.path` a ModuleNotFoundError.
    ;
    ; The check still has to come before import_find_and_load, which falls
    ; back to sys.path when the parent has no __path__ to search -- so with a
    ; top-level foo.py importable, `import sys.foo` SUCCEEDED and bound it as
    ; sys.foo.  Between the two lookups is the only place both are true.
    mov rax, [rbp - IF_PARENT]
    test rax, rax
    jz .walk_load
    mov rdi, rax
    call import_parent_is_package
    ERR_M1 .walk_get_raised
    test eax, eax
    jnz .walk_load
    mov rcx, [rbp - IF_WEND]        ; where this component ends
    mov [rbp - IF_FAILLEN], rcx     ; the child, `sys.foo`
    mov rax, [rbp - IF_POS]
    dec rax                         ; less the dot: the parent, `sys`
    mov [rbp - IF_FAILPAR], rax
    mov rdi, [rbp - IF_WPFX]
    call obj_decref                 ; the prefix string
    jmp .import_error

.walk_load:
    mov rdi, [rbp - IF_WPFX]
    call import_find_and_load   ; err: either 0 goes to .walk_load_failed, and on to .import_error
    test rax, rax
    jz .walk_load_failed

.walk_have_module:
    mov r13, rax                ; this prefix's module, borrowed
    mov rdi, [rbp - IF_WPFX]    ; the prefix string
    call obj_decref
    mov rcx, [rbp - IF_WEND]    ; where the component ended

    ; Bind it on its parent under the bare component name.
    mov rax, [rbp - IF_PARENT]
    test rax, rax
    jz .walk_no_parent
    mov rdi, [rbp - IF_POS]
    lea rdi, [rbx + rdi]        ; the bare component
    mov rsi, rcx
    sub rsi, [rbp - IF_POS]
    call str_new_heap
    test rax, rax
    jz .walk_no_parent_reload
    mov [rbp - IF_WKEY], rax
    mov rax, [rbp - IF_PARENT]
    mov rdi, [rax + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .walk_drop_key
    mov rsi, [rbp - IF_WKEY]
    mov rdx, r13                ; this prefix's module
    call dict_set
    ERR_M1 .walk_set_raised
.walk_drop_key:
    mov rdi, [rbp - IF_WKEY]
    call obj_decref
.walk_no_parent_reload:
    mov rcx, [rbp - IF_WEND]
.walk_no_parent:

    mov [rbp - IF_PARENT], r13
    mov [rbp - IF_LEAF], r13
    cmp qword [rbp - IF_TOPMOD], 0
    jne .walk_have_top
    mov [rbp - IF_TOPMOD], r13
.walk_have_top:

    cmp rcx, r14
    jae .walk_done
    lea rcx, [rcx + 1]          ; step past the dot
    mov [rbp - IF_POS], rcx
    jmp .walk_component

.walk_done:
    mov r12, [rbp - IF_TOPMOD]
    INCREF r12
    mov r13, [rbp - IF_LEAF]

.skip_set_parent:
    ; Decide what to return based on fromlist
    mov rax, [rbp - IF_FROMLIST]
    ; Check if fromlist is None (inline None has payload=0, pointer form has none_singleton)
    test rax, rax
    jz .return_top
    LOAD_NONE rcx
    cmp rax, rcx
    je .return_top
    ; Check tuple size (fromlist is always None or tuple)
    mov rcx, [rax + PyTupleObject.ob_size]
    test rcx, rcx
    jz .return_top
    ; Check tuple size
    mov rcx, [rax + PyTupleObject.ob_size]
    test rcx, rcx
    jz .return_top

    ; fromlist is non-empty -> return leaf module
    mov rax, r13
    INCREF rax
    ; DECREF top module
    mov rdi, r12
    call obj_decref
    jmp .done

.return_top:
    ; fromlist empty -> return top-level module
    mov rax, r12
    ; r12 already INCREF'd above
    jmp .done

.walk_load_failed:
    mov rdi, [rbp - IF_WPFX]    ; the prefix string
    call obj_decref
    mov rcx, [rbp - IF_WEND]    ; where the component ended
    mov [rbp - IF_FAILLEN], rcx ; `import sys.foo.bar` fails at `sys.foo`
    jmp .import_error

.walk_set_raised:               ; the parent's dict refused the store
    mov rdi, [rbp - IF_WKEY]    ; the bare component
    call obj_decref
    jmp .import_error
.walk_get_raised:               ; sys.modules, or the parent, could not be searched
    mov rdi, [rbp - IF_WPFX]    ; the prefix string
    call obj_decref
.walk_oom:
    jmp .import_error

.found_cached:
    ; A None here is a BLOCK, not a module -- see import_set_halted.  It has
    ; to be tested before the want-top rewrite below, which would otherwise
    ; read PyStrObject fields off the None while looking for the first
    ; component.
    LOAD_NONE rcx
    cmp rax, rcx
    je .cached_blocked

    ; In sys.modules -- but perhaps only because ANOTHER THREAD is in the
    ; middle of importing it.  A module is entered there before its body
    ; runs, so a second thread that took it as it stands got a module with
    ; half its names: `import json; json.dumps` raised AttributeError when
    ; two threads imported json at once.  CPython's import_ensure_initialized
    ; asks the spec and, if it is still initialising, waits on the module's
    ; lock; _ensure_initialized (lib/_importlib_bootstrap.py) is that.  With
    ; one thread there is nobody to wait for, and the same test would only
    ; find this thread's own circular import, so it is skipped.
    cmp byte [rel rt_threaded], 0
    je .cached_ready
    mov [rbp - IF_CMOD], rax    ; the owned module
    CSTRING rdi, "_ensure_initialized"
    call im_importlib_func
    ERR_PENDING .cached_wait_raised
    test rax, rax
    jz .cached_waited           ; importlib is not up yet: nothing to wait on
    mov rcx, [rbp - IF_NAME]
    mov [rbp - IF_ARGV], rcx
    mov [rbp - IF_TMP], rax     ; the owned helper fn
    mov rdi, rax
    lea rsi, [rbp - IF_ARGV]
    mov edx, 1
    call obj_call_n             ; err: tested below after releasing helper fn
    mov rdi, [rbp - IF_TMP]     ; helper fn
    mov [rbp - IF_TMP], rax
    DECREF_V rdi, rcx
    mov rax, [rbp - IF_TMP]
    ERR_NULL .cached_wait_raised
    DECREF_V rax, rcx
    ; The import this waited for may have FAILED and taken the module back
    ; out, so ask sys.modules again rather than trust what was read before.
    INTERP_GET rdi, sys_modules
    mov rsi, [rbp - IF_NAME]
    call dict_get
    ERR_PENDING .cached_wait_raised
    mov [rbp - IF_TMP], rax
    mov rdi, [rbp - IF_CMOD]    ; release old owned module
    DECREF_V rdi, rcx
    mov rax, [rbp - IF_TMP]
    test rax, rax
    jz .not_cached
    LOAD_NONE rcx
    cmp rax, rcx
    je .cached_blocked
    jmp .cached_ready
.cached_wait_raised:
    mov rdi, [rbp - IF_CMOD]    ; release old owned module
    DECREF_V rdi, rcx
    jmp .import_error
.cached_waited:
    mov rax, [rbp - IF_CMOD]    ; the owned module
.cached_ready:
    ; Register array.array with collections.abc.MutableSequence on first
    ; `import array` (after sys.path is configured, matching CPython's
    ; array_modexec).
    INTERP_GET rcx, array_mod
    test rcx, rcx
    jz .cached_not_array
    cmp rax, rcx
    jne .cached_not_array
    mov [rbp - IF_TMP], rax
    call array_register_abc
    mov rax, [rbp - IF_TMP]
.cached_not_array:

    ; Found in sys.modules.  With an empty fromlist a dotted import still
    ; evaluates to the *top* package -- `import a.b` binds `a` -- so a cache
    ; hit on the full name has to hand back the first component instead, or
    ; the IMPORT_FROM walk that follows is applied to the wrong module.
    mov rdx, [rbp - IF_FROMLIST]
    test rdx, rdx
    jz .cached_want_top
    LOAD_NONE rcx
    cmp rdx, rcx
    je .cached_want_top
    cmp qword [rdx + PyTupleObject.ob_size], 0
    jne .cached_as_is
.cached_want_top:
    ; Only when the name is dotted; otherwise it already is the top.
    xor ecx, ecx
.cached_find_dot:
    cmp rcx, r14
    jae .cached_as_is
    cmp byte [rbx + rcx], '.'
    je .cached_dotted
    inc rcx
    jmp .cached_find_dot
.cached_dotted:
    mov [rbp - IF_CMOD], rax
    mov rdi, rbx
    mov rsi, rcx
    call str_new_heap
    test rax, rax
    jz .cached_pop_as_is
    mov [rbp - IF_WPFX], rax
    INTERP_GET rdi, sys_modules
    mov rsi, rax
    call dict_get           ; err: tested below, once the prefix string is released
    mov [rbp - IF_TMP], rax
    mov rdi, [rbp - IF_WPFX]
    call obj_decref             ; the prefix string
    mov rcx, [rbp - IF_TMP]
    mov rax, [rbp - IF_CMOD]
    test rcx, rcx
    jnz .cached_have_top
    cmp qword [gs:ThreadState.current_exception], 0
    je .cached_as_is            ; not cached after all; the full one will do
    DECREF_V rax, rdx           ; drop owned full module on error
    jmp .fail                   ; sys.modules could not be searched
.cached_have_top:
    mov [rbp - IF_TMP], rcx
    DECREF_V rax, rdx           ; drop owned full module; returning owned top
    mov rax, [rbp - IF_TMP]
    jmp .cached_as_is
.cached_blocked:
    mov rdi, rbx                ; the name C string, still live from the entry
    call import_set_halted
    jmp .fail

.cached_pop_as_is:
    mov rax, [rbp - IF_CMOD]
.cached_as_is:
    ; rax is already owned from dict_get
    jmp .done

.import_error:
    ; If the module was found and its body raised, that exception is the
    ; error; raising ImportError over it would replace the real cause with
    ; a generic "no module named X".
    ;
    ; Compared against the value saved on entry, not against 0:
    ; current_exception is also the exception *being handled*, so inside
    ; `except ImportError:` -- which is how the whole stdlib probes for its
    ; optional C accelerators -- a bare test sees the handled exception and
    ; re-propagates it in place of the real one.
    DUNDER_RAISED [rbp - IF_EXC], .fail

    ; ModuleNotFoundError, not a bare ImportError: it is an ImportError
    ; subclass and stdlib code catches it specifically.  CPython's wording
    ; is "No module named 'x'".
    mov rdi, rbx                ; the dotted name buffer
    mov rsi, [rbp - IF_FAILLEN] ; the prefix that actually failed
    mov rdx, [rbp - IF_FAILPAR] ; and its parent, when that is the reason
    call import_set_no_module

.fail:
    ; Nothing is owned here: every module seen so far is sys.modules', and
    ; each arm released the prefix string it had built.  rsp goes back to
    ; the five saved registers whatever path arrived.
    lea rsp, [rbp - IF_FRAME - 40]
    xor eax, eax

.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC import_module_asm


;; ============================================================================
;; import_submodule_attr(rdi = a package module, rsi = an attribute name str)
;;   -> rax = the submodule, BORROWED (sys.modules owns it), or 0
;; Fails: 0?
;;   -- 0 alone is "the package has no such submodule"; 0 with an exception
;;   pending is an import that was attempted and raised, which is the
;;   caller's to hand on rather than to report as a missing name.
;;
;; `from pkg import sub` and `from pkg import *` both have to IMPORT a
;; submodule that the package's own body never bound.  CPython does it in
;; _handle_fromlist, once, for both; the two paths here had drifted apart --
;; IMPORT_FROM did it and IMPORT_STAR did not, so an __all__ naming a
;; submodule raised AttributeError instead of importing it.
;;
;; The submodule is also bound on the package under its bare name, which is
;; what makes `from . import x` inside one submodule leave `x` visible in the
;; package itself: a package's __init__ shares its globals with the module
;; object, so CPython's setattr on the parent is the whole mechanism.
;; ============================================================================
ISA_MOD  equ 8
ISA_ATTR equ 16
ISA_T1   equ 24
ISA_T2   equ 32
ISA_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
global import_submodule_attr
DEF_FUNC import_submodule_attr, ISA_FRAME
    mov [rbp - ISA_MOD], rdi
    mov [rbp - ISA_ATTR], rsi

    ; With importlib installed, lib/_importlib_bootstrap.py answers, CPython's
    ; way: sys.modules first, an import only for a package, and only a
    ; ModuleNotFoundError for exactly that submodule taken as "absent".
    CSTRING rdi, "_import_submodule"
    call im_importlib_func
    ERR_PENDING .isa_none
    test rax, rax
    jz .isa_own
    ; (module, name) as an argument array: ISA_T2 is the lower address.
    mov rcx, [rbp - ISA_MOD]
    mov [rbp - ISA_T2], rcx
    mov rcx, [rbp - ISA_ATTR]
    mov [rbp - ISA_T1], rcx
    push rax                    ; save owned _import_submodule fn
    sub rsp, 8
    mov rdi, rax
    lea rsi, [rbp - ISA_T2]
    mov edx, 2
    call obj_call_n             ; err: tested below after releasing fn
    add rsp, 8
    pop rdi                     ; owned fn
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_NULL .isa_out_raw          ; it raised: 0 with the exception pending
    LOAD_NONE rcx
    cmp rax, rcx
    je .isa_absent
    ; sys.modules holds the module; the caller takes a borrowed reference.
    mov [rbp - ISA_T2], rax
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rax, [rbp - ISA_T2]
    leave
    ret
.isa_absent:
    DECREF_V rax, rcx
    xor eax, eax
.isa_out_raw:
    leave
    ret
.isa_own:
    mov rdi, [rbp - ISA_MOD]
    mov rsi, [rbp - ISA_ATTR]
    ; Only a module has a mod_dict; sys.modules may contain arbitrary objects
    ; (e.g. from import_fresh_module), so extract it via import_module_dict.
    extern import_module_dict
    call import_module_dict
    mov rdi, rax
    test rdi, rdi
    jz .isa_none

    ; The package's own __name__, which the dotted name is built from.
    lea rdi, [rel isa_dunder_name]
    call str_from_cstr_heap
    test rax, rax
    jz .isa_none
    mov [rbp - ISA_T1], rax
    mov rdi, [rbp - ISA_MOD]
    call import_module_dict
    mov rdi, rax
    mov rsi, [rbp - ISA_T1]
    call dict_get           ; err: a 0 goes to .isa_none either way; both callers hand on what is pending
    mov [rbp - ISA_T2], rax
    mov rdi, [rbp - ISA_T1]
    call obj_decref
    cmp qword [rbp - ISA_T2], 0
    je .isa_none

    ; "pkg" + "." + "attr" (ISA_T2 holds owned __name__ from dict_get)
    lea rdi, [rel isa_dot]
    call str_from_cstr_heap
    test rax, rax
    jz .isa_drop_t2_none
    mov [rbp - ISA_T1], rax
    mov rdi, [rbp - ISA_T2]
    mov rsi, rax
    call str_concat           ; err: both strs were built from C strings just above
    push rax
    sub rsp, 8
    mov rdi, [rbp - ISA_T2]
    call obj_decref             ; drop owned __name__ from dict_get
    mov rdi, [rbp - ISA_T1]
    call obj_decref
    add rsp, 8
    pop rax
    mov [rbp - ISA_T2], rax
    test rax, rax
    jz .isa_none

    mov rdi, [rbp - ISA_T2]
    mov rsi, [rbp - ISA_ATTR]
    call str_concat           ; err: its 0 is [ISA_T1], tested below once T2 is released
    mov [rbp - ISA_T1], rax
    mov rdi, [rbp - ISA_T2]
    call obj_decref
    cmp qword [rbp - ISA_T1], 0
    je .isa_none

    mov rdi, [rbp - ISA_T1]
    call import_find_and_load   ; err: its 0 is [ISA_T2], tested below: this function's own 0 either way
    mov [rbp - ISA_T2], rax
    mov rdi, [rbp - ISA_T1]
    call obj_decref
    cmp qword [rbp - ISA_T2], 0
    je .isa_none

    mov rdi, [rbp - ISA_MOD]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .isa_out
    mov rsi, [rbp - ISA_ATTR]
    mov rdx, [rbp - ISA_T2]
    call dict_set
    ERR_M1 .isa_set_raised
.isa_out:
    mov rax, [rbp - ISA_T2]
    leave
    ret
.isa_set_raised:                ; the package's dict refused the binding
    mov rdi, [rbp - ISA_T2]
    call obj_decref             ; the submodule is not the answer any more
    xor eax, eax
    leave
    ret
.isa_drop_t2_none:
    mov rdi, [rbp - ISA_T2]
    call obj_decref
.isa_none:
    xor eax, eax
    leave
    ret
END_FUNC import_submodule_attr

section .rodata
isa_dunder_name: db "__name__", 0
isa_dot:         db ".", 0
section .text

;; ============================================================================
;; ifl_get(rdi = a dict, rsi = C string key) -> rax = the Value, BORROWED, or 0
;; Fails: 0?
;; ============================================================================
IFG_DICT  equ 8
IFG_KEY   equ 16
IFG_VAL   equ 24
IFG_FRAME equ 32
DEF_FUNC_LOCAL ifl_get, IFG_FRAME
    mov [rbp - IFG_DICT], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - IFG_KEY], rax
    mov rdi, [rbp - IFG_DICT]
    mov rsi, rax
    call dict_get           ; err: returned to the caller as is, once the key is released
    mov [rbp - IFG_VAL], rax
    mov rdi, [rbp - IFG_KEY]
    call obj_decref
    mov rax, [rbp - IFG_VAL]
    leave
    ret
END_FUNC ifl_get

;; ============================================================================
;; im_importlib_func(rdi = C string) -> rax = that function of
;;   lib/_importlib_bootstrap.py, BORROWED, or 0 while it is not loaded yet
;; Fails: 0?
;;
;; Looked up each time rather than cached: a process-lifetime pointer to a
;; module attribute dangles when the module is dropped from sys.modules.
;; ============================================================================
IIF_NAME  equ 8
IIF_FRAME equ 16
DEF_FUNC_LOCAL im_importlib_func, IIF_FRAME
    mov [rbp - IIF_NAME], rdi
    INTERP_GET rdi, sys_modules
    CSTRING rsi, "_importlib_bootstrap"
    call ifl_get                ; err: a 0 goes to .iif_none, which returns it with what is pending
    test rax, rax
    jz .iif_none
    V_TEST_PTR rax, rcx
    ja .iif_none
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, module_type
    jne .iif_drop_none
    mov rdi, [rax + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .iif_drop_none
    push rax                    ; owned _importlib_bootstrap module
    sub rsp, 8
    mov rsi, [rbp - IIF_NAME]
    call ifl_get                ; err: returned to the caller as is (owned)
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    call obj_decref             ; drop owned module ref
    add rsp, 8
    pop rax
    leave
    ret
.iif_drop_none:
    mov rdi, rax
    call obj_decref
.iif_none:
    xor eax, eax
    leave
    ret
END_FUNC im_importlib_func

;; ============================================================================
;; import_find_and_load(PyObject *name_str) -> PyObject*, or 0
;; Fails: 0?
;;   -- 0 with an exception pending is an import that failed.  0 ALONE is
;;   "there is no such module", and only the interpreter's own loader below
;;   says it that way: importlib's miss arrives as its ModuleNotFoundError.
;;   Every caller has to tell the two apart, and import_module words the
;;   second.
;;
;; What the import statement does on a sys.modules miss: CPython's
;; _bootstrap._find_and_load, reached through lib/_importlib_bootstrap.py --
;; meta_path, path hooks, specs, loaders, all CPython's own code.  Until that
;; module has finished loading there is no importlib to ask, and the
;; interpreter's own loader below does the job; it is how importlib itself
;; gets loaded, and what _impcore.create_builtin uses for a builtin.
;; ============================================================================
IFL_NAME  equ 8
IFL_ARG   equ 16
IFL_FRAME equ 16
DEF_FUNC_LOCAL import_find_and_load, IFL_FRAME
    mov [rbp - IFL_NAME], rdi
    CSTRING rdi, "_find_and_load"
    call im_importlib_func
    ERR_PENDING .ifl_fail
    test rax, rax
    jz .ifl_own
    mov rcx, [rbp - IFL_NAME]
    mov [rbp - IFL_ARG], rcx
    push rax                    ; owned _find_and_load fn
    sub rsp, 8
    mov rdi, rax
    lea rsi, [rbp - IFL_ARG]
    mov edx, 1
    call obj_call_n             ; err: 0 goes to the caller as it stands
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret
.ifl_own:
    extern interp_imports_disabled
    cmp qword [rel interp_imports_disabled], 0
    jne .ifl_shutting_down
    mov rdi, [rbp - IFL_NAME]
    call import_find_and_load_asm   ; err: returned to the caller as is, either 0 included
    leave
    ret
.ifl_shutting_down:
    SET_EXC exc_ImportError_type, "sys.meta_path is None, Python is likely shutting down"
    xor eax, eax
    leave
    ret
.ifl_fail:                      ; sys.modules could not be searched
    xor eax, eax
    leave
    ret
END_FUNC import_find_and_load

;; ============================================================================
;; import_find_and_load_asm(PyObject *name_str) -> PyObject*, or 0
;; Fails: 0?
;;   -- 0 alone is "not found anywhere"; 0 with an exception pending is a
;;   module that was found and could not be loaded, or a name sys.modules
;;   has blocked.
;; Find module on disk and load it, without importlib.
;; For dotted names (e.g. "unittest.case"), searches parent package's __path__.
;; ============================================================================
global import_find_and_load_asm
DEF_FUNC import_find_and_load_asm, FL_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov [rbp - FL_NAME], rdi    ; save name_str

    ; Check sys.modules first — avoid re-loading already-imported modules
    INTERP_GET rdi, sys_modules
    mov rsi, [rbp - FL_NAME]
    call dict_get
    ERR_PENDING .fl_fail        ; nothing is held yet
    test rax, rax               ; dict_get answers with a Value; 0 is the miss
    jnz .found_in_sysmod

    ; Instantiate native built-ins lazily on first import (no overlap with lib/).
    extern imp_create_builtin_native
    mov rdi, [rbp - FL_NAME]
    call imp_create_builtin_native
    ERR_PENDING .fl_fail
    test rax, rax
    jz .fl_after_builtin
    mov rbx, rax
    INTERP_GET rdi, sys_modules
    mov rsi, [rbp - FL_NAME]
    mov rdx, rbx
    call dict_set_str
    mov rax, rbx
    jmp .found_in_sysmod
.fl_after_builtin:

    ; Ensure per-thread path scratch is allocated
    call ts_get_path_scratch

    ; Compute leaf name: last component after final '.'
    ; e.g. "unittest.case" -> leaf="case", "unittest" -> leaf="unittest"
    mov rbx, [rbp - FL_NAME]
    lea r14, [rbx + PyStrObject.data]  ; full name cstr
    mov r15, [rbx + PyStrObject.ob_size] ; full name length

    ; Find last '.' to get leaf name
    mov rcx, r15
.find_last_dot:
    dec rcx
    js .no_dot_found
    cmp byte [r14 + rcx], '.'
    jne .find_last_dot
    ; Found dot at position rcx; leaf starts at rcx+1
    lea rax, [r14 + rcx + 1]
    mov [rbp - FL_LEAF], rax
    mov rax, r15
    sub rax, rcx
    dec rax                     ; leaf length
    mov [rbp - FL_LEAFLEN], rax
    jmp .have_leaf

.no_dot_found:
    ; No dot: leaf = full name
    mov [rbp - FL_LEAF], r14
    mov [rbp - FL_LEAFLEN], r15

.have_leaf:
    ; For dotted names, try parent package's __path__ first
    ; Find last '.' position again to extract parent name
    mov rcx, r15
.find_parent_dot:
    dec rcx
    js .search_sys_path         ; no dot -> top-level, search sys.path
    cmp byte [r14 + rcx], '.'
    jne .find_parent_dot

    ; Dotted name: parent = name[0..rcx]
    ; Create parent name string and look up in sys.modules
    lea rdi, [r14]              ; parent name cstr
    mov rsi, rcx                ; parent name length
    call str_new_heap
    mov r12, rax                ; r12 = parent name str

    ; Look up parent in sys.modules
    INTERP_GET rdi, sys_modules
    mov rsi, r12
    call dict_get           ; err: tested at .fl_parent_miss, once the name is released
    mov r13, rax                ; r13 = parent module Value (or 0)

    ; DECREF parent name str
    mov rdi, r12
    call obj_decref

    ; If parent not found, fall through to sys.path search
    test r13, r13
    jz .fl_parent_miss
    V_TEST_PTR r13, rdx
    ja .search_sys_path

    ; Get parent's __path__ attribute (from module dict)
    ; r13 is an owned ref to parent module from dict_get
    mov rax, [r13 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_getattr]
    test rax, rax
    jnz .fl_parent_has_getattr
    mov rdi, r13
    call obj_decref
    jmp .search_sys_path
.fl_parent_has_getattr:

    ; getattr(parent_module, "__path__")
    ; Save tp_getattr (caller-saved regs clobbered by str_from_cstr)
    push rax                    ; save tp_getattr
    push r13                    ; save parent module
    lea rdi, [rel im_dunder_path]
    call str_intern_cstr
    pop r13                     ; restore parent module
    pop rcx                     ; restore tp_getattr
    sub rsp, 8                  ; keep rsp 16-aligned across tp_getattr
    push rax                    ; save "__path__" str
    mov rdi, r13                ; parent module
    mov rsi, rax                ; "__path__" key
    call rcx                    ; tp_getattr
    GETATTR_HOOK_SKIP .fl_path_ok
    ERR_PENDING .fl_path_failed
.fl_path_ok:
    mov r12, rax                ; r12 = __path__ list (or NULL)
    pop rdi                     ; DECREF "__path__" str
    add rsp, 8
    call obj_decref
    mov rdi, r13                ; DECREF owned parent module
    call obj_decref

    test r12, r12
    jnz .have_parent_path
    ; A plain module has no __path__, and under PEP 562 its own __getattr__ may
    ; have said so by raising; that is an answer here, not a failure.
    call import_clear_attr_error
    jmp .search_sys_path
.have_parent_path:

    ; r12 = parent's __path__ (a list). Search it for the leaf module.
    mov rdi, r12                ; search_list = __path__
    mov rsi, [rbp - FL_LEAF]    ; leaf cstr
    mov rdx, [rbp - FL_LEAFLEN] ; leaf len
    call import_search_dirs
    ; DECREF __path__ (getattr returned new ref)
    mov [rbp - FL_TMP], rax  ; save result
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - FL_TMP]

    test rax, rax
    jnz .found_result           ; found it in parent's __path__
    ; Fall through to sys.path

.search_sys_path:
    ; Build full path component: name with dots replaced by slashes
    ; Stack buffer for path component
    sub rsp, FL_STKSZ
    mov r12, rsp                ; r12 = path_component buffer

    ; Copy name, replacing '.' with '/'
    mov rbx, [rbp - FL_NAME]
    lea r14, [rbx + PyStrObject.data]
    mov r15, [rbx + PyStrObject.ob_size]
    xor ecx, ecx
.copy_name:
    cmp rcx, r15
    jge .copy_done
    movzx eax, byte [r14 + rcx]
    cmp al, '.'
    jne .no_replace
    mov al, '/'
.no_replace:
    mov [r12 + rcx], al
    inc rcx
    jmp .copy_name
.copy_done:
    mov byte [r12 + rcx], 0    ; null-terminate

    ; Search sys.path -- or, for _impcore.create_builtin, only the directory
    ; the stand-ins for C modules live in: a builtin does not depend on what
    ; a program has done to sys.path, as CPython's are compiled in.
    xor r13d, r13d              ; r13 = owned live sys.path to DECREF, or 0
    mov rdi, [gs:ThreadState.import_path_override]
    test rdi, rdi
    jnz .have_search_list
    extern sys_get_path_list
    call sys_get_path_list
    test rax, rax
    jz .no_search_list
    mov r13, rax
    mov rdi, rax
.have_search_list:
    mov rsi, [rbp - FL_LEAF]
    mov rdx, [rbp - FL_LEAFLEN]
    mov rcx, r12                ; full path component (with slashes)
    call import_search_syspath
    jmp .done_search_list
.no_search_list:
    xor eax, eax
.done_search_list:
    add rsp, FL_STKSZ
    test r13, r13
    jz .no_drop_syspath
    mov [rbp - FL_TMP], rax
    mov rdi, r13
    call obj_decref
    mov rax, [rbp - FL_TMP]
.no_drop_syspath:

    test rax, rax
    jnz .found_result

    ; Fallback to embedded startup stand-ins when lib/ is absent (only on
    ; unrestricted sys.path lookup so caller-supplied PYTHONPATH wins first).
    cmp qword [gs:ThreadState.import_path_override], 0
    jne .fl_not_found
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fl_not_found
    mov rdi, [rbp - FL_NAME]
    call import_load_embedded_standin   ; err: returned directly to caller (0 absent or pending error)
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fl_not_found:
    ; Not found anywhere
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.found_in_sysmod:
    ; A None here is a BLOCK, not a module; see import_set_halted.
    LOAD_NONE rcx
    cmp rax, rcx
    jne .fis_real
    mov rdi, [rbp - FL_NAME]
    lea rdi, [rdi + PyStrObject.data]
    call import_set_halted      ; rax = 0
    jmp .fl_fail
.fl_parent_miss:                ; absent, or sys.modules could not be searched
    cmp qword [gs:ThreadState.current_exception], 0
    je .search_sys_path
    jmp .fl_fail
.fl_path_failed:
    pop rdi                     ; the "__path__" string
    add rsp, 8
    call obj_decref
    mov rdi, r13                ; owned parent module
    call obj_decref
.fl_fail:
    lea rsp, [rbp - FL_FRAME - 40]
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fis_real:
    ; Already imported — already owned from dict_get
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.found_result:
    ; rax = 1 (package), 2 (module) or 3 (a PEP 420 namespace package, which
    ; has no file to load); path is in import_path_buf_ptr
    mov r12d, eax               ; save type
    cmp r12d, 3
    je .load_as_namespace
    mov rdi, [rbp - FL_NAME]
    call ts_get_path_scratch
    mov rsi, rax
    xor edx, edx
    cmp r12d, 1
    jne .load_as_module
    mov edx, 1                  ; is_package = 1
.load_as_module:
    call import_load_module

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.load_as_namespace:
    mov rdi, [rbp - FL_NAME]
    call import_make_namespace

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC import_find_and_load_asm

;; ============================================================================
;; import_load_embedded_standin(rdi = PyStrObject* name_str) -> PyModuleObject* or 0
;; Fails: 0?
;; Look up name_str in embedded_standin_table; if present, unmarshal its code,
;; register in sys.modules, execute it, and return the module. Returns 0 with
;; no exception if absent.
;; ============================================================================
IES_NAME  equ 8
IES_EXC   equ 16
IES_TMP   equ 24
IES_VAL   equ 32
IES_FRAME equ 40                ; + 5 pushes = 80, 16-aligned
DEF_FUNC_LOCAL import_load_embedded_standin, IES_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi                ; name_str
    mov [rbp - IES_NAME], rdi
    DUNDER_EXC_SAVE [rbp - IES_EXC]

    ; Reject embedded NUL bytes in name_str
    mov rcx, [rbx + PyStrObject.ob_size]
    lea rdx, [rbx + PyStrObject.data]
    xor eax, eax
.ies_nul:
    cmp rax, rcx
    jae .ies_scan_init
    cmp byte [rdx + rax], 0
    je .ies_absent
    inc rax
    jmp .ies_nul

.ies_scan_init:
    extern embedded_standin_table
    lea r12, [rel embedded_standin_table]
.ies_scan:
    mov rdi, [r12]
    test rdi, rdi
    jz .ies_absent
    lea rsi, [rbx + PyStrObject.data]
    extern cstr_data_cmp
    call cstr_data_cmp
    test eax, eax
    jz .ies_found
    add r12, 24
    jmp .ies_scan

.ies_found:
    ; Unmarshal embedded code object
    mov rdi, [r12 + 8]          ; data ptr
    mov rsi, [r12 + 16]         ; byte len
    extern marshal_loads_buf
    call marshal_loads_buf
    ERR_NULL .ies_fail
    mov r14, rax                ; code object

    ; Create module dict with standard top-level module attributes
    call dict_new
    mov r15, rax                ; module dict

    lea rdi, [rel im_dunder_name]
    call str_intern_cstr
    mov [rbp - IES_TMP], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - IES_TMP]
    call obj_decref

    lea rdi, [rel im_empty]
    call str_from_cstr_heap
    mov [rbp - IES_VAL], rax
    lea rdi, [rel im_dunder_package]
    call str_intern_cstr
    mov [rbp - IES_TMP], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - IES_VAL]
    call dict_set_str
    mov rdi, [rbp - IES_TMP]
    call obj_decref
    mov rdi, [rbp - IES_VAL]
    call obj_decref

    lea rdi, [rel im_dunder_loader]
    call str_intern_cstr
    mov [rbp - IES_TMP], rax
    mov rdi, r15
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rbp - IES_TMP]
    call obj_decref

    lea rdi, [rel im_dunder_spec]
    call str_intern_cstr
    mov [rbp - IES_TMP], rax
    mov rdi, r15
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rbp - IES_TMP]
    call obj_decref

    lea rdi, [rel im_dunder_builtins]
    call str_intern_cstr
    mov [rbp - IES_TMP], rax
    mov rdi, r15
    mov rsi, rax
    INTERP_GET_BUILTINS_DICT rdx
    call dict_set_str
    mov rdi, [rbp - IES_TMP]
    call obj_decref

    ; Create module object and register in sys.modules before executing
    mov rdi, rbx
    mov rsi, r15
    call module_new
    mov r13, rax

    INTERP_GET rdi, sys_modules
    mov rsi, rbx
    mov rdx, r13
    call dict_set
    ERR_M1 .ies_reg_fail

    ; Execute module body
    mov rdi, r14
    mov rsi, r15
    INTERP_GET_BUILTINS_DICT rdx
    mov rcx, r15
    call frame_new
    mov r12, rax

    mov rdi, r12
    call eval_frame
    test rax, rax
    jnz .ies_body_ok
    DUNDER_RAISED [rbp - IES_EXC], .ies_body_fail
.ies_body_ok:
    DECREF_V rax, rsi

    mov rdi, r12
    call frame_free
    mov rdi, r14
    call obj_decref
    mov rdi, r15
    call obj_decref

    ; Re-read sys.modules[name] in case the module replaced itself
    INTERP_GET rdi, sys_modules
    mov rsi, rbx
    call dict_get
    ERR_PENDING .ies_reread_fail
    test rax, rax
    jz .ies_ret_created
    V_TEST_PTR rax, rcx
    ja .ies_ret_created
    cmp rax, r13
    je .ies_drop_dup
    mov rdi, r13
    mov r13, rax
    call obj_decref
    jmp .ies_ret_created
.ies_drop_dup:
    mov rdi, rax
    call obj_decref
.ies_ret_created:
    mov rax, r13
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ies_body_fail:
    mov rdi, r12
    call frame_free
    INTERP_GET rdi, sys_modules
    mov rsi, rbx
    call dict_del_opt           ; err: cleanup under body's pending exception
.ies_reg_fail:
    mov rdi, r14
    call obj_decref
    mov rdi, r15
    call obj_decref
.ies_reread_fail:
    mov rdi, r13
    call obj_decref
.ies_fail:
.ies_absent:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC import_load_embedded_standin


;; ============================================================================
;; import_load_module(PyObject *name_str, const char *path_cstr, int is_package) -> PyObject*
;; Load a .pyc file and execute it as a module
;; ============================================================================
DEF_FUNC import_load_module, IF_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi                ; name_str
    mov r13d, edx               ; is_package
    ; Copy path_cstr onto a private heap buffer so nested imports (e.g.
    ; `import warnings` inside comp_emit_warnings) cannot clobber r12.
    mov [rbp - IF_VAL], rsi
    mov rdi, rsi
    call ap_strlen
    lea rdi, [rax + 1]
    mov [rbp - IF_TMP], rdi
    call ap_malloc
    mov r12, rax                ; r12 = owned copy of path_cstr
    mov rdi, rax
    mov rdx, [rbp - IF_TMP]     ; len + 1
    mov rsi, [rbp - IF_VAL]
    call ap_memcpy
    DUNDER_EXC_SAVE [rbp - IF_EXC]

    ; Save marshal globals
    ENSURE_MARSHAL
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_buf]
    mov [rbp - IF_MBUF], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_pos]
    mov [rbp - IF_MPOS], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_len]
    mov [rbp - IF_MLEN], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_refs]
    mov [rbp - IF_MREFS], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_count]
    mov [rbp - IF_MRCNT], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.marshal_ref_cap]
    mov [rbp - IF_MRCAP], rax

    ; Reset marshal refs so inner import allocates fresh arrays
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_refs], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_count], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.marshal_ref_cap], 0

    ; Read the file -> code object; a .py is compiled on the spot.
    mov rdi, r12
    call code_from_path
    test rax, rax
    jz .load_failed
    mov r14, rax                ; r14 = code object

    ; Cache the bytecode when the finder handed over a .py.  Without this,
    ; lib/ is recompiled from source on every start -- and pyc_write_cache
    ; itself decides whether the path is a source file and whether
    ; sys.dont_write_bytecode forbids it.
    extern pyc_write_cache
    mov rdi, r12
    mov rsi, r14
    call pyc_write_cache

    ; Free inner import's marshal refs array (if allocated)
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.marshal_refs]
    test rdi, rdi
    jz .skip_inner_refs_free
    call ap_free
.skip_inner_refs_free:

    ; Restore marshal globals
    mov rax, [rbp - IF_MBUF]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_buf], rax
    mov rax, [rbp - IF_MPOS]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_pos], rax
    mov rax, [rbp - IF_MLEN]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_len], rax
    mov rax, [rbp - IF_MREFS]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_refs], rax
    mov rax, [rbp - IF_MRCNT]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_count], rax
    mov rax, [rbp - IF_MRCAP]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_cap], rax

    ; Create module dict
    call dict_new
    mov r15, rax                ; r15 = module dict

    ; Set __name__
    lea rdi, [rel im_dunder_name]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx                ; name_str
    call dict_set_str
    mov rdi, [rbp - IF_TMP]
    call obj_decref

    ; Set __file__
    ;
    ; The SOURCE path, not the cache file the code actually came out of.
    ; CPython records the .py even when it executes a cached .pyc -- it is
    ; what a module's repr prints, what inspect.getsource opens, and what a
    ; traceback through the module names -- and this recorded whichever file
    ; the search matched, so every import through __pycache__ answered
    ; ".../__pycache__/m.cpython-312.pyc".
    mov rdi, r12                ; path cstr
    call import_source_path     ; -> the .py, or r12 unchanged
    mov rdi, rax
    call import_abspath
    mov rdi, rax
    call str_from_cstr_heap
    mov [rbp - IF_VAL], rax                    ; file str
    lea rdi, [rel im_dunder_file]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - IF_VAL]
    call dict_set_str
    mov rdi, [rbp - IF_TMP]
    call obj_decref
    mov rdi, [rbp - IF_VAL]
    call obj_decref

    ; Set __cached__
    ;
    ; The other half of __file__: where the bytecode is, or would be.  A .pyc
    ; the finder matched IS its own cache file; a .py names the __pycache__
    ; entry beside it whether or not one has been written yet, which is what
    ; CPython records and what importlib and the pycache tests read back.
    mov rdi, r12                        ; path cstr
    extern pyc_cache_path
    call pyc_cache_path
    test rax, rax
    jnz .have_cached
    mov rax, r12                        ; not a source: it is its own cache
.have_cached:
    mov rdi, rax
    call import_abspath
    mov rdi, rax
    call str_from_cstr_heap
    mov [rbp - IF_VAL], rax
    lea rdi, [rel im_dunder_cached]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - IF_VAL]
    call dict_set_str
    mov rdi, [rbp - IF_TMP]
    call obj_decref
    mov rdi, [rbp - IF_VAL]
    call obj_decref

    ; Set __loader__ = None
    lea rdi, [rel im_dunder_loader]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rbp - IF_TMP]
    call obj_decref

    ; Set __spec__ = None
    lea rdi, [rel im_dunder_spec]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rbp - IF_TMP]
    call obj_decref

    ; Set __package__
    test r13d, r13d
    jz .set_parent_package

    ; Package: __package__ = name, __path__ = [dir]
    lea rdi, [rel im_dunder_package]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, rbx                ; name_str
    call dict_set_str
    mov rdi, [rbp - IF_TMP]
    call obj_decref

    ; Compute package directory from path.  A cached package is
    ; ".../pkg/__pycache__/__init__.cpython-312.pyc" -- two components to
    ; strip -- while a source package is ".../pkg/__init__.py", which is one.
    ; Either way we want ".../pkg".
    mov rdi, r12
    call path_is_source
    mov [rbp - IF_TMP], rax
    mov rdi, r12
    call ap_strlen
    mov r8, [rbp - IF_TMP]
    mov rcx, rax
    dec rcx
.find_slash1:
    dec rcx
    js .use_dot_path
    cmp byte [r12 + rcx], '/'
    jne .find_slash1
    ; Found the slash before __init__.*; for a source package that is already
    ; the package directory.
    test r8, r8
    jnz .have_pkg_dir
    dec rcx
.find_slash2:
    dec rcx
    js .use_dot_path
    cmp byte [r12 + rcx], '/'
    jne .find_slash2
    ; Found the second slash, the one before __pycache__.
.have_pkg_dir:
    ; pkg dir = path[0..rcx]
    mov rdi, r12
    mov rsi, rcx
    call str_new_heap
    jmp .set_path

.use_dot_path:
    lea rdi, [rel im_dot]
    call str_from_cstr_heap

.set_path:
    mov [rbp - IF_TMP], rax     ; pkg dir str

    ; __path__ = [pkg_dir]
    xor edi, edi
    call list_new
    mov [rbp - IF_VAL], rax     ; list
    mov rdi, rax
    mov rsi, [rbp - IF_TMP]     ; pkg dir str
    call list_append          ; err: a list built here is not being sorted
    ; DECREF pkg dir str
    mov rdi, [rbp - IF_TMP]
    call obj_decref

    ; Set __path__ in dict
    lea rdi, [rel im_dunder_path]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - IF_VAL]     ; list
    call dict_set_str
    mov rdi, [rbp - IF_TMP]     ; key
    call obj_decref
    mov rdi, [rbp - IF_VAL]     ; list
    call obj_decref

    jmp .create_module

.set_parent_package:
    ; Non-package: __package__ = parent name (before last '.')
    lea rdi, [rbx + PyStrObject.data]
    mov rcx, [rbx + PyStrObject.ob_size]
    ; Find last dot
    mov rdx, rcx
.find_last_dot:
    dec rdx
    js .no_parent_pkg
    cmp byte [rdi + rdx], '.'
    jne .find_last_dot

    ; Parent package = name[0..rdx]
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, rdx
    call str_new_heap
    jmp .store_package

.no_parent_pkg:
    ; Top-level module: __package__ = ""
    lea rdi, [rel im_empty]
    call str_from_cstr_heap

.store_package:
    mov [rbp - IF_VAL], rax
    lea rdi, [rel im_dunder_package]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - IF_VAL]
    call dict_set_str
    mov rdi, [rbp - IF_TMP]
    call obj_decref
    mov rdi, [rbp - IF_VAL]
    call obj_decref

.create_module:
    ; Done with path_cstr copy before r12 is reused for the execution frame.
    mov rdi, r12
    call ap_free
    ; Create module object
    mov rdi, rbx                ; name
    mov rsi, r15                ; dict
    call module_new
    mov r13, rax                ; r13 = module object (reuse r13, is_package no longer needed)

    ; Register in sys.modules BEFORE execution (circular import safety)
    INTERP_GET rdi, sys_modules
    mov rsi, rbx                ; name_str
    mov rdx, r13
    call dict_set
    ERR_M1 .fl_register_failed

    ; Set __builtins__ in module dict
    lea rdi, [rel im_dunder_builtins]
    call str_intern_cstr
    mov [rbp - IF_TMP], rax
    mov rdi, r15
    mov rsi, rax
    INTERP_GET_BUILTINS_DICT rdx
    call dict_set_str
    mov rdi, [rbp - IF_TMP]
    call obj_decref

    ; Execute module code
    ; frame_new(code, globals=mod_dict, builtins, locals=mod_dict)
    mov rdi, r14                ; code
    mov rsi, r15                ; globals = module dict
    INTERP_GET_BUILTINS_DICT rdx        ; builtins
    mov rcx, r15                ; locals = module dict
    call frame_new
    mov r12, rax                ; r12 = frame

    mov rdi, r12
    call eval_frame
    test rax, rax
    jnz .body_returned
    DUNDER_RAISED [rbp - IF_EXC], .body_raised
.body_returned:
    DECREF_V rax, rsi
.no_retval:

    ; Free frame
    mov rdi, r12
    call frame_free

    ; DECREF code object
    mov rdi, r14
    call obj_decref

    ; The module owns the dict now; release the reference dict_new gave us.
    mov rdi, r15
    call obj_decref

    ; A module body may REPLACE itself in sys.modules, and the value bound by
    ; `import x` has to be what sys.modules holds when the body finishes, not
    ; the object that was put there before it ran.  CPython's _bootstrap._load
    ; re-reads it for exactly this reason:
    ;
    ;     module = sys.modules.pop(spec.name)
    ;     sys.modules[spec.name] = module
    ;     return module
    ;
    ; Returning the created object instead is not a cosmetic difference: the
    ; replacement idiom is how an alias module names something else (it is
    ; what `_frozen_importlib` does), and worse, the object we created has
    ; already been released by the dict_set that overwrote it -- so `mov rax,
    ; r13` could hand back freed memory.
    INTERP_GET rdi, sys_modules
    mov rsi, rbx                ; name_str
    call dict_get           ; owned Value, or 0 for a miss
    ERR_PENDING .fl_reread_failed
    test rax, rax
    jz .fl_keep_created         ; the body deleted itself; hand back what we made
    V_TEST_PTR rax, rcx
    ja .fl_keep_created         ; not a pointer -- nothing sane to return
    cmp rax, r13
    je .fl_drop_dup_keep        ; the ordinary case: unchanged
    mov rdi, r13                ; rax is already owned from dict_get
    mov r13, rax
    call obj_decref             ; and the object we built is no longer ours
    jmp .fl_keep_created
.fl_drop_dup_keep:
    mov rdi, rax
    call obj_decref
.fl_keep_created:

    ; Return module (already in sys.modules with INCREF from dict_set)
    mov rax, r13

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fl_reread_failed:
    ; sys.modules could not be searched after the body ran.  The frame, the
    ; code and the dict have gone back; the module is all that is left.
    mov rdi, r13
    call obj_decref
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fl_register_failed:
    ; sys.modules refused the new module: nothing ran and there is no frame.
    mov rdi, r14                ; the code
    call obj_decref
    jmp .br_not_cached

.load_failed:
    mov rdi, r12
    call ap_free
    ; Free inner import's marshal refs array (if allocated)
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.marshal_refs]
    test rdi, rdi
    jz .skip_fail_refs_free
    call ap_free
.skip_fail_refs_free:

    ; Restore marshal globals even on failure
    mov rax, [rbp - IF_MBUF]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_buf], rax
    mov rax, [rbp - IF_MPOS]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_pos], rax
    mov rax, [rbp - IF_MLEN]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_len], rax
    mov rax, [rbp - IF_MREFS]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_refs], rax
    mov rax, [rbp - IF_MRCNT]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_count], rax
    mov rax, [rbp - IF_MRCAP]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.marshal_ref_cap], rax

    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.body_raised:
    ; Undo the whole load and hand the caller a NULL with the body's
    ; exception still pending.
    mov rdi, r12
    call frame_free
    mov rdi, r14
    call obj_decref

    ; Drop the half-built module from sys.modules, as CPython's
    ; remove_module() does, so a retry re-executes the body instead of
    ; handing back an empty module.  The body may have deleted the entry
    ; itself, so look before deleting -- dict_del raises on a missing key.
    INTERP_GET rdi, sys_modules
    mov rsi, rbx
    call dict_get           ; err: cleanup under the body's exception; a miss and a failure both skip the delete
    test rax, rax               ; dict_get answers with an owned Value; 0 is the miss
    jz .br_not_cached
    DECREF_V rax, rcx
    INTERP_GET rdi, sys_modules
    mov rsi, rbx
    extern dict_del_opt
    call dict_del_opt           ; err: cleanup under the body's exception; the answer changes nothing below
.br_not_cached:

    mov rdi, r13                ; our own reference to the module
    call obj_decref
    mov rdi, r15                ; and to its dict
    call obj_decref

    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC import_load_module

;; ============================================================================
;; Data
;; ============================================================================
section .rodata

im_no_module_prefix: db "No module named '", 0
im_not_pkg_mid:     db "; '", 0
im_not_pkg_tail:    db "' is not a package", 0
im_halted_prefix:    db "import of ", 0
im_halted_suffix:    db " halted; None in sys.modules", 0
irr_package_key:    db "__package__", 0
im_builtins:        db "builtins", 0
global im_dunder_name
im_dunder_name:     db "__name__", 0
global im_dunder_file
im_dunder_file:     db "__file__", 0
im_dunder_cached:   db "__cached__", 0
global im_dunder_loader
im_dunder_loader:   db "__loader__", 0
global im_dunder_spec
im_dunder_spec:     db "__spec__", 0
global im_dunder_package
im_dunder_package:  db "__package__", 0
global im_dunder_path
im_dunder_path:     db "__path__", 0
global im_dunder_builtins
im_dunder_builtins: db "__builtins__", 0
im_empty:           db "", 0
im_dot:             db ".", 0

section .bss
im_path_key:        resq 1      ; the interned "__path__", built on first use

section .text

;; ============================================================================
;; ts_get_path_scratch() -> rax = per-thread TS_PATH_SIZE scratch block
;; Lazily malloc'd per thread and freed on worker exit (src/modules/thread.asm).
;; ============================================================================
extern malloc
global ts_get_path_scratch
DEF_FUNC_BARE ts_get_path_scratch
    mov rax, [gs:ThreadState.ts_path_scratch]
    test rax, rax
    jnz .tgps_ok
    push rdi
    push rsi
    push rdx
    push rcx
    push r8
    push r9
    sub rsp, 8
    mov edi, TS_PATH_SIZE
    call malloc wrt ..plt
    test rax, rax
    jnz .tgps_store
    CSTRING rdi, "out of memory allocating import scratch"
    call fatal_error
.tgps_store:
    mov [gs:ThreadState.ts_path_scratch], rax
    add rsp, 8
    pop r9
    pop r8
    pop rcx
    pop rdx
    pop rsi
    pop rdi
.tgps_ok:
    ret
END_FUNC ts_get_path_scratch

;; ============================================================================
;; import_time_enter() -> rax = t1_ns, rdx = prev_accum_ns
;; Prints the -X importtime header once and begins timing an import.
;; ============================================================================
extern clock_gettime
extern snprintf
extern sys_write
ITEN_TS   equ 16                ; struct timespec (16 bytes)
ITEN_PREV equ 24
ITEN_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL import_time_enter, ITEN_FRAME
    cmp byte [rel import_time_header], 0
    jne .hdr_done
    mov byte [rel import_time_header], 1
    mov edi, 2
    lea rsi, [rel it_header_str]
    mov edx, it_header_len
    call sys_write
.hdr_done:
    mov rax, [rel import_time_accum]
    mov [rbp - ITEN_PREV], rax
    mov qword [rel import_time_accum], 0
    inc qword [rel import_time_level]

    mov edi, 1                  ; CLOCK_MONOTONIC
    lea rsi, [rbp - ITEN_TS]
    call clock_gettime wrt ..plt
    mov rax, [rbp - ITEN_TS]    ; tv_sec
    imul rax, 1000000000
    add rax, [rbp - ITEN_TS + 8] ; tv_nsec
    mov rdx, [rbp - ITEN_PREV]
    leave
    ret
END_FUNC import_time_enter

;; ============================================================================
;; import_time_exit(rdi = abs_name PyStrObject*, rsi = t1_ns, rdx = prev_accum)
;;   -> void
;; Prints one -X importtime line to stderr and updates accumulated child time.
;; ============================================================================
ITE_NAME  equ 8
ITE_T1    equ 16
ITE_PREV  equ 24
ITE_TS    equ 40                ; struct timespec (16 bytes: [rbp-40 .. rbp-24))
ITE_BUF   equ 552               ; char[512] at [rbp-552 .. rbp-40)
ITE_FRAME equ 560               ; + 2 pushes = 576, 16-aligned
DEF_FUNC_LOCAL import_time_exit, ITE_FRAME
    push rbx
    push r12
    mov [rbp - ITE_NAME], rdi
    mov [rbp - ITE_T1], rsi
    mov [rbp - ITE_PREV], rdx

    mov edi, 1                  ; CLOCK_MONOTONIC
    lea rsi, [rbp - ITE_TS]
    call clock_gettime wrt ..plt
    mov rbx, [rbp - ITE_TS]
    imul rbx, 1000000000
    add rbx, [rbp - ITE_TS + 8]
    sub rbx, [rbp - ITE_T1]     ; rbx = cum_ns
    test rbx, rbx
    jns .cum_ok
    xor ebx, ebx
.cum_ok:
    mov rax, [rel import_time_level]
    dec rax
    test rax, rax
    jns .lvl_ok
    xor eax, eax
.lvl_ok:
    mov [rel import_time_level], rax
    mov r12, rax                ; r12 = level (after dec)

    ; self_ns = max(0, cum_ns - import_time_accum)
    mov rax, rbx
    sub rax, [rel import_time_accum]
    test rax, rax
    jns .self_ok
    xor eax, eax
.self_ok:
    ; Convert self_ns -> self_us (ceiling: (ns + 999) / 1000)
    add rax, 999
    xor edx, edx
    mov ecx, 1000
    div rcx
    mov rcx, rax                ; arg 4 (rcx) = self_us

    ; Convert cum_ns -> cum_us
    mov rax, rbx
    add rax, 999
    xor edx, edx
    mov r8d, 1000
    div r8
    mov r8, rax                 ; arg 5 (r8) = cum_us

    ; indent = level * 2 (capped at 64)
    lea r9, [r12 * 2]
    cmp r9, 64
    jle .ind_ok
    mov r9d, 64
.ind_ok:
    mov rax, [rbp - ITE_NAME]
    lea rax, [rax + PyStrObject.data]
    push rax                    ; arg 8: package name
    lea rax, [rel it_empty_str]
    push rax                    ; arg 7: "" (for %*s)
    lea rdi, [rbp - ITE_BUF]
    mov esi, 512
    lea rdx, [rel it_line_fmt]
    xor eax, eax                ; SysV ABI: 0 XMM args
    call snprintf wrt ..plt
    add rsp, 16

    test eax, eax
    jle .update_acc
    cmp eax, 511
    jle .len_ok
    mov eax, 511
.len_ok:
    mov edi, 2
    lea rsi, [rbp - ITE_BUF]
    mov edx, eax
    call sys_write
.update_acc:
    mov rax, [rbp - ITE_PREV]
    add rax, rbx
    mov [rel import_time_accum], rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC import_time_exit

section .rodata
it_header_str: db "import time: self [us] | cumulative | imported package", 10
it_header_len  equ $ - it_header_str
it_line_fmt:   db "import time: %9ld | %10ld | %*s%s", 10, 0
it_empty_str:  db 0

section .bss
import_time_header: resb 1
alignb 8
import_time_level:  resq 1
import_time_accum:  resq 1
; The builtins module, borrowed: sys.modules holds the reference for the life
; of the interpreter.  A module-level builtin's __self__ is this, as CPython's
; is, and pickling one by name reads it.


global builtin_import_key
builtin_import_key: resq 1
global builtin_import_obj
builtin_import_obj: resq 1


; A list searched in place of sys.path by the interpreter's own finder, or 0.
; _impcore.create_builtin points it at the lib/ directory alone.
; import_path_override lives in ThreadState (src/include/threadstate.inc).
