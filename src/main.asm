; main.asm - Entry point for apython
; Parses argv, loads .pyc, creates frame, runs bytecode

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "compiler.inc"
%include "errno.inc"

extern str_intern_cstr
extern dict_get_str
extern dict_set_str
extern bool_init
extern ap_strcmp
extern value_selftest_main
extern compile_selftest_main
extern alloc_selftest_main
extern sync_selftest_main
extern dis_main
extern dis_mode
extern builtins_init
extern methods_init
extern import_init
extern sys_path_add_script_dir
extern dict_new
extern frame_new
extern frame_free
extern frame_pool_drain
extern eval_frame
extern code_from_path
extern sys_exit_now
extern fatal_error
extern obj_decref
extern str_from_cstr_heap
extern module_new
extern sys_module_obj
extern sys_write
extern stat
extern open
extern read
extern close
extern strerror
extern __errno_location

;; ============================================================================
;; main(int argc, char **argv) -> int
;; The 8 pads the five pushes to a 16-aligned rsp.  main holds argc and argv in
;; r14/r15 across the whole compile, so a source file with a float literal
;; reaches glibc's strtod from here -- and that is one of the few call paths out
;; of this codebase that actually uses aligned SSE.
;; ============================================================================
extern main_tstate
extern tstate_install
DEF_FUNC main, 8
    push rbx
    push r12
    push r13
    push r14
    push r15

    ; gs first: every per-thread word -- the exception state, the dispatch
    ; loop's published registers, the recursion counters -- is reached
    ; through it, and the selftest modes run code that touches them too.
    mov r14d, edi
    mov r15, rsi
    lea rdi, [rel main_tstate]
    call tstate_install
    extern interp_new
    call interp_new            ; the main interpreter; id 1
    mov [gs:ThreadState.interp], rax
    extern rt_init
    call rt_init               ; this thread is the main one, and holds the GIL
    ; Match CPython Py_PreInitialize: initialize LC_CTYPE from the environment
    ; so nl_langinfo(CODESET) / _locale.getencoding() reflects UTF-8 vs POSIX/C
    ; locale while leaving LC_NUMERIC in "C" for strtod.
    extern setlocale
    xor edi, edi                ; LC_CTYPE = 0 on Linux
    CSTRING rsi, ""
    call setlocale
    mov edi, r14d
    mov rsi, r15

    ; Save argc/argv early
    mov r14d, edi               ; r14 = argc
    mov r15, rsi                ; r15 = argv

    ; And keep a COPY of the original pointer array, for sys.orig_argv.  Not
    ; the array itself: the flag loop shifts r15 past what it consumes and
    ; -c writes its own token OVER the command in place, so by the time sys
    ; is built the caller's array no longer holds what the process was
    ; started with.  sys.orig_argv is every one of those tokens, which is how
    ; a program re-execs itself with the same options.
    mov [rel main_orig_argc], rdi
    push rdi
    push rsi
    shl rdi, 3
    extern ap_malloc
    call ap_malloc
    pop rsi
    pop rdi
    test rax, rax
    jz .orig_argv_skipped
    mov [rel main_orig_argv], rax
    xor ecx, ecx
.orig_argv_copy:
    cmp rcx, rdi
    jge .orig_argv_skipped
    mov rdx, [rsi + rcx*8]
    mov [rax + rcx*8], rdx
    inc rcx
    jmp .orig_argv_copy
.orig_argv_skipped:
    mov r14d, edi               ; the copy loop clobbered neither, but be
    mov r15, rsi                ; explicit: these are the working pair

    cmp r14d, 2
    jl .options

    ; Check for --selftest-value flag (NaN-box encoding self-test)
    mov rdi, [r15 + 8]          ; rdi = argv[1]
    lea rsi, [rel selftest_flag]
    call ap_strcmp
    test eax, eax
    jne .not_selftest
    call bool_init
    call value_selftest_main
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_selftest:

    ; Check for --selftest-compile flag (source compiler self-test)
    mov rdi, [r15 + 8]          ; rdi = argv[1]
    lea rsi, [rel selftest_compile_flag]
    call ap_strcmp
    test eax, eax
    jne .not_selftest_compile
    call bool_init
    call compile_selftest_main
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_selftest_compile:

    ; Check for --selftest-alloc flag (the pool allocator, without the
    ; interpreter: an allocator bug reaches Python as data corruption
    ; somewhere else entirely, so it is worth catching here)
    mov rdi, [r15 + 8]          ; rdi = argv[1]
    lea rsi, [rel selftest_alloc_flag]
    call ap_strcmp
    test eax, eax
    jne .not_selftest_alloc
    call alloc_selftest_main
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_selftest_alloc:

    ; Check for --selftest-sync flag (futex locks + BRC registry self-test)
    mov rdi, [r15 + 8]
    lea rsi, [rel selftest_sync_flag]
    call ap_strcmp
    test eax, eax
    jne .not_selftest_sync
    call sync_selftest_main
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_selftest_sync:

    ; Check for --dis: compile argv[2] as an expression and print its bytecode.
    ; Fidelity is semantic rather than byte-for-byte, so putting this beside
    ; `python3 -m dis` is the quickest way to localise a codegen bug.
    mov rdi, [r15 + 8]
    lea rsi, [rel dis_flag]
    call ap_strcmp
    test eax, eax
    jne .not_dis
    cmp r14, 3                  ; argc
    jl .usage
    call bool_init
    ; `--dis -x <source>` disassembles in exec mode rather than eval mode.
    mov rdi, [r15 + 16]         ; argv[2]
    cmp byte [rdi], '-'
    jne .dis_go
    cmp byte [rdi + 1], 'x'
    jne .dis_go
    cmp r14, 4
    jl .usage
    mov qword [rel dis_mode], CMODE_EXEC
    mov rdi, [r15 + 24]
.dis_go:
    call dis_main
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_dis:

    ; Check for -t flag (opcode tracing)
    mov rax, [r15 + 8]         ; rax = argv[1]
    cmp byte [rax], '-'
    jne .no_trace_flag
    cmp byte [rax + 1], 't'
    jne .no_trace_flag
    cmp byte [rax + 2], 0
    jne .no_trace_flag
    ; Point dispatch at the hook table.  Setting a flag was not enough: every
    ; handler dispatches inline and only eval_dispatch tested it.  Through
    ; eval_hooks_set, because sys.settrace wants the same table and the two
    ; must not overwrite each other.
    xor edi, edi                ; bit 0 = the -t printer
    mov esi, 1
    extern eval_hooks_set
    call eval_hooks_set
    add r15, 8                  ; skip -t in argv
    dec r14d                    ; adjust argc
    cmp r14d, 2
    jl .usage
.no_trace_flag:

    ; --- interpreter flags, and -c ---
    ;
    ; What test.support's script_helper sends is
    ;   [sys.executable, '-X', 'faulthandler'] + ('-I' or '-E') + the caller's
    ;   arguments, which are usually '-c' and a command.  Forty of CPython's
    ;   test modules cannot reach their first test without it.
    ;
    ; The single-letter flags are recorded in main_sysflags, which becomes
    ; sys.flags; -E, -s, -S, -I and -P are acted on further down.  Unknown
    ; flags are refused -- a lenient scan would swallow a filename beginning
    ; with '-'.
.options:
    mov qword [rel cmd_source], 0
.flag_loop:
    cmp r14d, 2
    jl .flag_no_program
    mov rax, [r15 + 8]
    cmp byte [rax], '-'
    jne .flags_done
    cmp byte [rax + 1], 0
    je .flag_stdin              ; a bare "-" is the program on stdin

    ; Long options starting with "--"
    cmp byte [rax + 1], '-'
    jne .flag_short
    cmp byte [rax + 2], 0
    jne .flag_long_opt
    ; Bare "--": end of interpreter options
    add r15, 8
    dec r14d
    cmp r14d, 2
    jl .flag_no_program
    jmp .flags_done

.flag_long_opt:
    mov rdi, rax
    lea rsi, [rel version_flag]
    call ap_strcmp
    test eax, eax
    je .do_version
    mov rdi, [r15 + 8]
    lea rsi, [rel help_flag]
    call ap_strcmp
    test eax, eax
    je .do_help
    mov rdi, [r15 + 8]
    lea rsi, [rel help_env_flag]
    call ap_strcmp
    test eax, eax
    je .do_help_env
    mov rdi, [r15 + 8]
    lea rsi, [rel help_xopt_flag]
    call ap_strcmp
    test eax, eax
    je .do_help_xopt
    mov rdi, [r15 + 8]
    lea rsi, [rel help_all_flag]
    call ap_strcmp
    test eax, eax
    je .do_help_all
    ; --check-hash-based-pycs[=default|always|never]
    mov rdi, [r15 + 8]
    lea rsi, [rel check_hash_pyc_flag]
    call main_str_prefix
    test eax, eax
    jz .unknown_long_opt
    mov rax, [r15 + 8]
    add rax, check_hash_pyc_len
    cmp byte [rax], '='
    je .chbp_inline
    cmp byte [rax], 0
    jne .unknown_long_opt
    cmp r14d, 3
    jl .usage
    mov rdi, [r15 + 16]
    call main_validate_hash_pyc
    test eax, eax
    jz .usage
    add r15, 16
    sub r14d, 2
    jmp .flag_loop
.chbp_inline:
    lea rdi, [rax + 1]
    call main_validate_hash_pyc
    test eax, eax
    jz .usage
    jmp .flag_one

.do_version:
    mov edi, 1
    lea rsi, [rel version_msg]
    mov edx, version_msg_len
    call sys_write
    jmp .exit_zero
.do_version_vv:
    mov edi, 1
    lea rsi, [rel version_msg_vv]
    mov edx, version_msg_vv_len
    call sys_write
    jmp .exit_zero
.do_help:
    mov edi, 1
    lea rsi, [rel help_msg]
    mov edx, help_msg_len
    call sys_write
    jmp .exit_zero
.do_help_env:
    mov edi, 1
    lea rsi, [rel help_env_msg]
    mov edx, help_env_msg_len
    call sys_write
    jmp .exit_zero
.do_help_xopt:
    mov edi, 1
    lea rsi, [rel help_xopt_msg]
    mov edx, help_xopt_msg_len
    call sys_write
    jmp .exit_zero
.do_help_all:
    mov edi, 1
    lea rsi, [rel help_msg]
    mov edx, help_msg_len
    call sys_write
    mov edi, 1
    lea rsi, [rel help_env_msg]
    mov edx, help_env_msg_len
    call sys_write
    mov edi, 1
    lea rsi, [rel help_xopt_msg]
    mov edx, help_xopt_msg_len
    call sys_write
.exit_zero:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.flag_short:
    ; -h / -? (even after other flags)
    cmp byte [rax + 2], 0
    jne .chk_v_short
    cmp byte [rax + 1], 'h'
    je .do_help
    cmp byte [rax + 1], '?'
    je .do_help
.chk_v_short:
    ; -V or -VV
    cmp byte [rax + 1], 'V'
    jne .chk_c_short
    cmp byte [rax + 2], 0
    je .do_version
    cmp byte [rax + 2], 'V'
    jne .usage
    cmp byte [rax + 3], 0
    je .do_version_vv
    jmp .usage

.chk_c_short:
    ; -c <command> OR -c<command>
    cmp byte [rax + 1], 'c'
    jne .flag_not_c
    cmp byte [rax + 2], 0
    jne .flag_c_attached
    cmp r14d, 3
    jl .usage
    mov rcx, [r15 + 8]          ; the "-c" token
    mov rdx, [r15 + 16]         ; the command
    mov [rel cmd_source], rdx
    mov [r15 + 16], rcx
    add r15, 8
    dec r14d
    jmp .flags_done
.flag_c_attached:
    lea rdx, [rax + 2]
    mov [rel cmd_source], rdx
    lea rcx, [rel main_dash_c_tok]
    mov [r15 + 8], rcx
    jmp .flags_done

.flag_not_c:
    ; -m <module> OR -m<module>
    cmp byte [rax + 1], 'm'
    jne .flag_not_m
    cmp byte [rax + 2], 0
    jne .flag_m_attached
    cmp r14d, 3
    jl .usage
    lea rax, [rel main_runmodule_cmd]
    mov [rel cmd_source], rax
    add r15, 8
    dec r14d
    jmp .flags_done
.flag_m_attached:
    lea rdx, [rax + 2]
    mov [r15 + 8], rdx
    lea rax, [rel main_runmodule_cmd]
    mov [rel cmd_source], rax
    jmp .flags_done

.flag_not_m:
    ; -X <opt> / -X<opt> and -W <spec> / -W<spec>
    movzx ecx, byte [rax + 1]
    cmp cl, 'X'
    je .flag_xw
    cmp cl, 'W'
    je .flag_xw
    jmp .flag_word

.flag_xw:
    cmp byte [rax + 2], 0
    je .flag_two
    ; Attached argument: arg starts at rax + 2, consume 1 token
    lea rdx, [rax + 2]
    movzx ecx, byte [rax + 1]
    call main_record_xw
    jmp .flag_one

.flag_word:
    ; Every character after the '-' has to be one this accepts, so that -OO,
    ; -bb, -Ev, -x work and -z does not.  Also support clustered -c/-m/-W/-X
    ; at the end of a cluster? CPython allows e.g. -EO -c... as separate tokens
    ; and -X... / -W... attached.
    lea rcx, [rax + 1]
.flag_char:
    movzx edx, byte [rcx]
    test dl, dl
    jz .flag_one
    ; Handle -V / -h / -? / -c / -m / -W / -X inside a cluster (e.g. -EV, -Im, -Ec, -IXutf8)
    cmp dl, 'V'
    je .do_version
    cmp dl, 'h'
    je .do_help
    cmp dl, '?'
    je .do_help
    cmp dl, 'c'
    je .cluster_c
    cmp dl, 'm'
    je .cluster_m
    cmp dl, 'W'
    je .cluster_xw
    cmp dl, 'X'
    je .cluster_xw
    lea rsi, [rel main_noop_flags]
.flag_char_scan:
    movzx edi, byte [rsi]
    test dil, dil
    jz .unknown_short_opt       ; not one of ours
    cmp dil, dl
    je .flag_char_next
    inc rsi
    jmp .flag_char_scan
.flag_char_next:
    lea rsi, [rel main_flag_chars]
    xor edi, edi
.flag_index:
    movzx eax, byte [rsi + rdi]
    test al, al
    jz .flag_specials
    cmp al, dl
    je .flag_count
    inc edi
    jmp .flag_index
.flag_count:
    lea rsi, [rel main_flag_index]
    movzx eax, byte [rsi + rdi]
    lea rsi, [rel main_sysflags]
    inc byte [rsi + rax]
.flag_specials:
    cmp dl, 'I'
    jne .flag_not_isolated
    mov byte [rel main_sysflags + SF_ISOLATED], 1
    mov byte [rel main_sysflags + SF_IGNORE_ENV], 1
    mov byte [rel main_sysflags + SF_NO_USER_SITE], 1
    mov byte [rel main_sysflags + SF_SAFE_PATH], 1
.flag_not_isolated:
    cmp dl, 'i'
    jne .flag_not_interactive
    mov byte [rel main_sysflags + SF_INTERACTIVE], 1
    mov byte [rel main_sysflags + SF_INSPECT], 1
.flag_not_interactive:
    cmp dl, 'B'
    jne .flag_not_b
    mov byte [rel main_no_bytecode], 1
.flag_not_b:
    cmp dl, 'u'
    jne .flag_not_u
    mov byte [rel main_unbuffered], 1
.flag_not_u:
    cmp dl, 'R'
    jne .flag_not_r
    mov byte [rel main_sysflags + SF_HASH_RANDOM], 1
    mov byte [rel main_force_hash_random], 1
.flag_not_r:
    cmp dl, 'x'
    jne .flag_char_step
    mov byte [rel main_skip_first_line], 1
.flag_char_step:
    inc rcx
    jmp .flag_char

.cluster_c:
    cmp byte [rcx + 1], 0
    jne .cluster_c_att
    cmp r14d, 3
    jl .usage
    mov rdx, [r15 + 16]
    mov [rel cmd_source], rdx
    lea rcx, [rel main_dash_c_tok]
    mov [r15 + 16], rcx
    add r15, 8
    dec r14d
    jmp .flags_done
.cluster_c_att:
    lea rdx, [rcx + 1]
    mov [rel cmd_source], rdx
    lea rcx, [rel main_dash_c_tok]
    mov [r15 + 8], rcx
    jmp .flags_done

.cluster_m:
    cmp byte [rcx + 1], 0
    jne .cluster_m_att
    cmp r14d, 3
    jl .usage
    lea rax, [rel main_runmodule_cmd]
    mov [rel cmd_source], rax
    add r15, 8
    dec r14d
    jmp .flags_done
.cluster_m_att:
    lea rdx, [rcx + 1]
    mov [r15 + 8], rdx
    lea rax, [rel main_runmodule_cmd]
    mov [rel cmd_source], rax
    jmp .flags_done

.cluster_xw:
    cmp byte [rcx + 1], 0
    jne .cluster_xw_att
    cmp r14d, 3
    jl .usage
    mov r8d, edx                        ; 'W' or 'X'
    mov rdx, [r15 + 16]
    mov ecx, r8d
    call main_record_xw
    add r15, 16
    sub r14d, 2
    jmp .flag_loop
.cluster_xw_att:
    mov r8d, edx
    lea rdx, [rcx + 1]
    mov ecx, r8d
    call main_record_xw

.flag_one:
    add r15, 8
    dec r14d
    jmp .flag_loop
.flag_two:
    cmp r14d, 3
    jl .usage
    mov rdx, [r15 + 16]             ; the option's argument
    movzx ecx, byte [rax + 1]
    call main_record_xw
    add r15, 16
    sub r14d, 2
    jmp .flag_loop

.flag_no_program:
    ; sys.argv is [""] when stdin is implicit. Use a separate vector so
    ; the original argv and its terminator still describe the invocation.
    mov rax, [r15]
    lea r15, [rel main_stdin_argv]
    mov [r15], rax
    CSTRING rax, ""
    mov [r15 + 8], rax
    mov r14d, 2
.flag_stdin:
    mov qword [rel cmd_is_stdin], 1
    cmp byte [rel main_sysflags + SF_INTERACTIVE], 0
    jne .flag_repl
    xor edi, edi
    extern fileobj_fd_isatty
    call fileobj_fd_isatty
    test eax, eax
    jnz .flag_repl
    ; `apython -` reads the program from standard input, slurping it whole and
    ; compiling it like -c under CPython's "<stdin>" filename.
    call main_read_stdin
    test rax, rax
    jz .stdin_failed
    mov [rel cmd_source], rax
    jmp .flags_done
.flag_repl:
    lea rax, [rel main_repl_cmd]
    mov [rel cmd_source], rax

.flags_done:
    call main_env_flags

    ; Save argv[1] (the .pyc filename, or "-c", after any shift)
    mov rbx, [r15 + 8]         ; rbx = argv[1]

    ; If argv[1] is a directory or a zip archive, delegate to _runmodule.run_path()
    ; so __main__.py / __main__.pyc inside the directory or zip executes with
    ; sys.path[0] set to that path.
    cmp qword [rel cmd_source], 0
    jne .script_named
    mov rdi, rbx
    call main_is_dir_or_zip
    test eax, eax
    jz .regular_script
    lea rax, [rel main_runpath_cmd]
    mov [rel cmd_source], rax
    jmp .script_named
.regular_script:
    mov rdi, rbx
    extern pathconfig_script
    call pathconfig_script
    mov rbx, rax
.script_named:

    ; Initialize subsystems before compiling/loading the entry script so
    ; PEP 263 coding cookies can import _codecs during code_from_path and
    ; SyntaxError reporting already has sys.stderr / sys.excepthook ready.
    call bool_init
    call builtins_init
    mov r13, rax                ; r13 = builtins dict
    call methods_init
    mov edi, r14d               ; argc
    mov rsi, r15                ; argv
    call import_init
    extern ap_memory_init
    call ap_memory_init
    call main_sys_options
    extern signal_default_init
    call signal_default_init
    call main_start_diagnostics

    xor r12d, r12d              ; no code object yet

    ; Create globals dict
    call dict_new
    push rax                    ; save globals dict on stack

    ; Set __name__ = "__main__" in globals
    lea rdi, [rel __name__cstr]
    call str_intern_cstr
    push rax                    ; save key str
    lea rdi, [rel __main__cstr]
    call str_intern_cstr
    push rax                    ; save value str
    mov rdx, rax                ; value = "__main__" str
    mov rsi, [rsp + 8]          ; key = "__name__" str
    mov rdi, [rsp + 16]         ; dict = globals (from stack)
    call dict_set_str
    pop rdi                     ; value str
    call obj_decref
    pop rdi                     ; key str
    call obj_decref

    ; Set __doc__ = None: a module without a docstring still HAS the name,
    ; and reading it was a NameError.  The body's own STORE_NAME overwrites
    ; this when there is a docstring.
    lea rdi, [rel __doc__cstr]
    call str_intern_cstr
    push rax
    mov rdi, [rsp + 8]         ; globals dict
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    pop rdi
    call obj_decref

    ; Set __file__ only when running a script file (not -c, -m, REPL, or stdin),
    ; matching CPython.  (-m sets __file__ via runpy; non-interactive stdin sets
    ; __file__ = "<stdin>" after `import site` so site.abs_paths() doesn't
    ; rewrite it.)
    cmp qword [rel cmd_source], 0
    jne .main_no_file
    cmp qword [rel cmd_is_stdin], 0
    jne .main_no_file
    lea rdi, [rel __file__cstr]
    call str_intern_cstr
    push rax
    mov rdi, rbx                ; script path, as given on the command line
    extern sys_decode_argv_cstr
    call sys_decode_argv_cstr
    push rax
    mov rdx, rax
    mov rsi, [rsp + 8]
    mov rdi, [rsp + 16]         ; globals dict
    call dict_set_str
    pop rdi
    call obj_decref
    pop rdi
    call obj_decref
    ; Set __cached__ = None, matching CPython.
    CSTRING rdi, "__cached__"
    call str_intern_cstr
    push rax
    mov rdi, [rsp + 8]         ; globals dict
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    pop rdi
    call obj_decref
.main_no_file:

    ; Set __package__ = None in globals (top-level module has no package)
    lea rdi, [rel __package__cstr]
    call str_intern_cstr
    push rax
    mov rdi, [rsp + 8]         ; globals dict
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    pop rdi
    call obj_decref

    ; Set __spec__ = None in globals (CPython always defines __main__.__spec__)
    lea rdi, [rel __spec__cstr]
    call str_intern_cstr
    push rax
    mov rdi, [rsp + 8]         ; globals dict
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    pop rdi
    call obj_decref

    ; Set __builtins__ in globals to the builtins module (CPython __main__ contract)
    extern builtins_dict_global
        lea rdi, [rel __builtins__cstr]
    call str_intern_cstr
    push rax
    mov rdi, [rsp + 8]         ; globals dict
    mov rsi, rax
    INTERP_GET rdx, builtins
    call dict_set_str
    pop rdi
    call obj_decref

    pop rax                     ; rax = globals dict
    mov r14, rax                ; r14 = globals dict

    ; Create __main__ module and register in sys.modules
    lea rdi, [rel __main__cstr]
    call str_intern_cstr
    push rax                    ; save "__main__" name str
    mov rdi, rax
    mov rsi, r14                ; dict = globals
    call module_new
    push rax                    ; save module object
    ; Register in sys.modules
    INTERP_GET rdi, sys_modules
    mov rsi, [rsp + 8]         ; key = "__main__" str
    mov rdx, rax               ; value = module object
    call dict_set_str
    pop rdi                     ; module object (owned by sys.modules now)
    call obj_decref
    pop rdi                     ; "__main__" str
    call obj_decref

    ; site, unless -S: it is what adds site-packages, the user site and the
    ; .pth files, and sets up a venv.  CPython imports it after __main__
    ; exists and before sys.path[0] is the script's directory, and a failure
    ; is fatal there as it is here.
    ;
    ; Before it, under -S as well: CPython's importlib, which every import
    ; from here on goes through (lib/_importlib_bootstrap.py says how).
    ; When a ._pth file replaced sys.path, bootstrap importlib from the
    ; installation's dynload/stdlib directories without altering sys.path.
    extern list_new
    extern list_append
    extern pc_has_pth
    extern pc_dynload
    extern pc_stdlib
    cmp byte [rel pc_has_pth], 0
    je .boot_importlib_normal
    xor edi, edi
    call list_new
    push rax                    ; saved override list
    sub rsp, 8
    lea rdi, [rel pc_dynload]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rsp + 24]
    mov rsi, rax
    call list_append            ; err: fresh startup list is never being sorted
    add rsp, 8
    pop rdi
    call obj_decref
    lea rdi, [rel pc_stdlib]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rsp + 24]
    mov rsi, rax
    call list_append            ; err: fresh startup list is never being sorted
    add rsp, 8
    pop rdi
    call obj_decref
    mov rax, [rsp + 8]
    mov [gs:ThreadState.import_path_override], rax
    CSTRING rdi, "import _importlib_bootstrap"
    mov esi, 27
    call main_run_startup
    mov qword [gs:ThreadState.import_path_override], 0
    mov rdi, [rsp + 8]          ; override list
    mov [rsp + 8], rax          ; save startup rc across obj_decref
    call obj_decref
    add rsp, 8
    pop rax                     ; startup rc
    test eax, eax
    jnz .check_uncaught
    jmp .boot_importlib_done
.boot_importlib_normal:
    CSTRING rdi, "import _importlib_bootstrap"
    mov esi, 27
    call main_run_startup
    test eax, eax
    jnz .check_uncaught
.boot_importlib_done:
    ; Upgrade early bootstrap stdio streams to real _io.TextIOWrapper stacks,
    ; and import warnings whenever sys.warnoptions is non-empty (matching
    ; CPython's init_interp_main, including under -S).
    CSTRING rdi, "import _io, sys; _io._init_stdio(); sys.warnoptions and __import__('warnings')"
    mov esi, 78
    call main_run_startup
    test eax, eax
    jnz .check_uncaught
    cmp byte [rel main_sysflags + SF_NO_SITE], 0
    jne .site_done
    CSTRING rdi, "import site"
    mov esi, 11
    call main_run_startup
    test eax, eax
    jnz .check_uncaught
.site_done:
    ; Non-interactive stdin sets __file__ = "<stdin>" and __cached__ = None
    ; AFTER site.py runs (matching CPython's PyRun_SimpleFileObject) so
    ; site.abs_paths() does not turn "<stdin>" into "<cwd>/<stdin>".
    cmp qword [rel cmd_is_stdin], 0
    je .stdin_meta_done
    CMP_SYM qword [rel cmd_source], main_repl_cmd
    je .stdin_meta_done
    lea rdi, [rel __file__cstr]
    call str_intern_cstr
    push rax
    CSTRING rdi, "<stdin>"
    call str_from_cstr_heap
    push rax
    mov rdi, r14
    mov rsi, [rsp + 8]
    mov rdx, rax
    call dict_set_str
    pop rdi
    call obj_decref
    pop rdi
    call obj_decref
    CSTRING rdi, "__cached__"
    call str_intern_cstr
    push rax
    mov rdi, r14
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    pop rdi
    call obj_decref
.stdin_meta_done:

    ; sys.path[0]: the script's directory, '' for -c and stdin, and the
    ; working directory for -m -- which a trailing slash on it gives.
    mov rdi, rbx
    mov rax, [rel cmd_source]
    test rax, rax
    jnz .path0_not_script
    extern pathconfig_path0
    call pathconfig_path0
    mov rdi, rax
    jmp .path0_have
.path0_not_script:
    CSTRING rdi, ""
    CMP_SYM rax, main_runmodule_cmd
    jne .path0_have
    extern pathconfig_cwd_dir
    call pathconfig_cwd_dir
    mov rdi, rax
.path0_have:
    call sys_path_add_script_dir
    extern sys_snapshot_startup
    call sys_snapshot_startup

    ; Emit PEP 578 cpython.run_file / cpython.run_stdin / cpython.run_command
    ; (run_module is emitted in _runmodule.py, run_startup/interactivehook/
    ; interactive run_stdin in _repl.py).
        INTERP_GET rax, audit_count
    test rax, rax
    je .run_audit_done
    mov rax, [rel cmd_source]
    test rax, rax
    jz .run_audit_file
    CMP_SYM rax, main_repl_cmd
    je .run_audit_done
    CMP_SYM rax, main_runmodule_cmd
    je .run_audit_done
    CMP_SYM rax, main_runpath_cmd
    je .run_audit_done
    cmp qword [rel cmd_is_stdin], 0
    jne .run_audit_stdin
    ; -c command: CPython passes command + "\n"
    mov rdi, rax
    call ap_strlen
    lea rdi, [rax + 2]
    push rax
    sub rsp, 8
    call ap_malloc
    pop rcx                     ; pad
    pop rcx                     ; cmd len
    push rax                    ; buf
    push rcx                    ; cmd len
    mov rdi, rax
    mov rsi, [rel cmd_source]
    mov rdx, rcx
    extern ap_memcpy
    call ap_memcpy
    pop rcx                     ; cmd len
    pop rax                     ; buf
    mov byte [rax + rcx], 10    ; '\n'
    mov byte [rax + rcx + 1], 0
    push rax
    sub rsp, 8
    mov rdi, rax
    lea rsi, [rcx + 1]
    call str_new_heap
    mov rdi, [rsp + 8]
    mov [rsp + 8], rax          ; save str_obj across ap_free
    extern ap_free
    call ap_free
    extern audit_emit_cstr1
    CSTRING rdi, "cpython.run_command"
    mov rsi, [rsp + 8]
    call audit_emit_cstr1       ; err: tested after decref
    mov rdi, [rsp + 8]
    mov [rsp + 8], rax
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    js .check_uncaught
    jmp .run_audit_done
.run_audit_file:
    mov rdi, rbx                ; script filename cstr
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    CSTRING rdi, "cpython.run_file"
    mov rsi, rax
    call audit_emit_cstr1       ; err: tested after decref
    mov rdi, [rsp + 8]
    mov [rsp + 8], rax
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    js .check_uncaught
    jmp .run_audit_done
.run_audit_stdin:
    extern audit_emit_cstr0
    CSTRING rdi, "cpython.run_stdin"
    call audit_emit_cstr0       ; err: tested below
    test rax, rax
    js .check_uncaught
.run_audit_done:

    ; Only now, with site done and the audit events out, so that a SyntaxError
    ; goes to the sys.excepthook site may have set, and a codec it registered
    ; can decode the source.
    ;
    ; Load the file -> code object.  A .py is compiled here; anything else is
    ; read as marshalled bytecode.  With -c there is no file: the command is
    ; compiled in exec mode, exactly as `exec()` compiles a string.
    mov rdi, [rel cmd_source]
    test rdi, rdi
    jz .load_from_path
    cmp rdi, [rel stdin_buf]
    jne .load_command
    mov rsi, [rel stdin_len]
    CSTRING rdx, "<stdin>"
    extern code_from_source
    call code_from_source       ; err: tested at .have_code
    jmp .have_code
.load_command:
    push r13                    ; preserve builtins dict across the compile
    sub rsp, 8
    extern ap_strlen
    call ap_strlen
    mov r13, rax                ; the command's length
    ; Raw -c command bytes must be valid UTF-8 (matches CPython's run_command
    ; failing to encode surrogate-escaped undecodable argv bytes).
    mov rax, [rel cmd_source]
    CMP_SYM rax, main_repl_cmd
    je .cmd_utf8_ok
    CMP_SYM rax, main_runmodule_cmd
    je .cmd_utf8_ok
    CMP_SYM rax, main_runpath_cmd
    je .cmd_utf8_ok
    mov rdi, rax
    mov rsi, r13
    extern bytes_utf8_check
    call bytes_utf8_check
    cmp rax, -1
    je .cmd_utf8_ok
    add rsp, 8
    pop r13
    mov edi, 2
    lea rsi, [rel main_cmd_decode_err]
    mov edx, main_cmd_decode_err_len
    call sys_write
    mov rdi, [rel cmd_source]   ; encoding it raises the error to report
    call sys_decode_argv_cstr
    push rax
    push rax
    mov rdi, rsp
    mov esi, 1
    extern str_method_encode
    call str_method_encode      ; err: always 0, the text has a surrogate
    pop rdi
    pop rdi
    call obj_decref
    jmp .check_uncaught
.cmd_utf8_ok:
    ; It ends in a newline, whether it was given one or not.
    lea rdi, [r13 + 2]
    call ap_malloc
    push rax
    push rax
    mov rdi, rax
    mov rsi, [rel cmd_source]
    mov rcx, r13
    rep movsb
    mov word [rdi], 10
    CSTRING rdi, "<string>"
    call str_from_cstr_heap
    mov r12, rax                ; the filename compile_source records
    mov rdi, [rsp]
    lea rsi, [r13 + 1]
    mov rdx, r12
    mov ecx, CMODE_EXEC
    extern compile_source
    call compile_source
    mov r13, rax
    mov rdi, r12
    xor r12d, r12d              ; no code object yet, for the cleanup at exit
    call obj_decref
    pop rdi
    pop rdi
    call ap_free
    mov rax, r13
    add rsp, 8
    pop r13
    jmp .have_code
.load_from_path:
    mov rdi, rbx
    call code_from_path
.have_code:
    test rax, rax
    jz .load_failed
    mov r12, rax                ; r12 = code object

    ; The SyntaxWarnings the compile recorded, now emitted before running main.
    extern comp_flush_warnings
    call comp_flush_warnings

    ; Create execution frame
    ; frame_new(code, globals, builtins, locals)
    ; For module-level code, locals == globals
    mov rdi, r12                ; code
    mov rsi, r14                ; globals
    mov rdx, r13                ; builtins
    mov rcx, r14                ; locals = globals
    call frame_new
    mov rbx, rax                ; rbx = frame

    ; Execute the bytecode
    mov rdi, rbx
    call eval_frame
    ; rax = return value (ignore for module-level code)

    ; Clean up
    mov rdi, rbx
    call frame_free
.program_ran:
    CMP_SYM qword [rel cmd_source], main_repl_cmd
    je .check_uncaught
    cmp byte [rel main_sysflags + SF_INTERACTIVE], 0
    jne .enter_repl_after
    xor edi, edi
    call fileobj_fd_isatty
    test eax, eax
    jz .check_uncaught
    cmp byte [rel main_sysflags + SF_INSPECT], 0
    jne .enter_repl_after
    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .check_uncaught
    CSTRING rdi, "PYTHONINSPECT"
    call main_env_set
    jz .check_uncaught
.enter_repl_after:
    mov byte [rel main_repl_after_program], 1

    ; Check for unhandled exception
.check_uncaught:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .program_ok

    ; An uncaught SystemExit is the process status, not an error report --
    ; unless -i is about to drop into the interactive REPL, in which case
    ; CPython prints the SystemExit traceback and enters the REPL.
    cmp byte [rel main_repl_after_program], 0
    jne .not_system_exit
    push rdi
    lea rsi, [rel exc_SystemExit_type]
    extern exc_SystemExit_type
    extern exc_isinstance
    call exc_isinstance     ; err: a static type is never refused
    pop rdi
    test eax, eax
    jnz .system_exit

    ; Unhandled KeyboardInterrupt terminates via default SIGINT (-2) after
    ; printing the traceback and running teardown, matching CPython.
    push rdi
    extern exc_KeyboardInterrupt_type
    lea rsi, [rel exc_KeyboardInterrupt_type]
    call exc_isinstance     ; err: a static type is never refused
    pop rdi
    test eax, eax
    jz .not_system_exit
    mov byte [rel main_exit_sigint], 1
.not_system_exit:

    ; Print the traceback and the exception, CPython's shape.
    extern traceback_print
    ; Whatever is waiting on stdout goes out before the report does.  CPython
    ; flushes both streams in flush_io() on its way into the display routine,
    ; and it is what puts a program's output ahead of the traceback that ended
    ; it rather than after: the two streams are buffered differently, so
    ; without this the order through a pipe came out inverted.  The unraisable
    ; hook does NOT do it -- CPython's does not either.
    push rdi
    extern fileobj_flush_std
    call fileobj_flush_std
    pop rdi
    call main_run_excepthook

    ; DECREF the exception object before exiting
    mov rdi, [gs:ThreadState.current_exception]
    call obj_decref
    mov qword [gs:ThreadState.current_exception], 0
    cmp byte [rel main_repl_after_program], 0
    jne .run_repl

    ; Exit 1
    mov ebx, 1
    jmp .exit_cleanup

.program_ok:
    cmp byte [rel main_repl_after_program], 0
    je .exit_ok
.run_repl:
    mov byte [rel main_repl_after_program], 0
    lea rdi, [rel main_repl_inspect_cmd]
    mov esi, main_repl_inspect_cmd_len
    call main_run_startup
    jmp .check_uncaught

.system_exit:
    mov qword [gs:ThreadState.current_exception], 0
    call main_handle_system_exit
    mov ebx, eax
    jmp .exit_cleanup

.exit_ok:
    xor ebx, ebx

.exit_cleanup:
    ; While it is still whole: wait for the non-daemon threads and run the
    ; atexit callbacks, as Py_FinalizeEx does first.  After this no other
    ; thread runs Python again.
    extern interp_shutdown
    call interp_shutdown

    ; From here on the interpreter is coming apart, and the Python that still
    ; runs -- every __del__ the collection below fires -- is entitled to know
    ; it.  asyncio's loop.close() asks before touching its selector, and
    ; threading, logging and concurrent.futures all branch on the answer.
    extern interp_finalizing
    mov qword [rel interp_finalizing], 1

    ; Whatever is still waiting in stdout's buffer goes out first, and before
    ; the collection below: a __del__ that prints has to reach the same
    ; stream, in order, and a buffer abandoned at exit is output that was
    ; produced and never seen.
    call fileobj_flush_std

    ; Tear down __main__ and imported modules with full GC while sys and
    ; builtins are still alive (so __del__ finalizers on module globals and
    ; cyclic module graphs can still print, log, and inspect sys.is_finalizing).
    mov rdi, r14
    xor r14d, r14d
    extern interp_finalize_modules
    call interp_finalize_modules

    ; ...and flush again.  Those finalizers are the last Python that runs,
    ; and `print` from one of them lands in the buffer the flush above just
    ; emptied.  CPython flushes after finalization for the same reason.
    call fileobj_flush_std

    ; stdout could not be emptied.  No Python saw this failure -- the bytes
    ; never left the buffer -- so CPython reports it through the unraisable
    ; hook and then exits 120, OVERRIDING whatever status the program asked
    ; for: `print("x"); sys.exit(3)` down a closed pipe exits 120, not 3.
    ; Reported here, after the traceback of an uncaught exception, because that
    ; is the order CPython prints the two in, and while allocation is still
    ; safe -- the collection just above has already run arbitrary __del__s.
    extern stdout_flush_exc
    extern stdout_flush_stream
    mov rax, [rel stdout_flush_exc]
    test rax, rax
    jz .chk_flush_errno
    mov qword [rel stdout_flush_exc], 0
    mov rcx, [rel stdout_flush_stream]
    mov qword [rel stdout_flush_stream], 0
    push rax
    push rcx
    mov rdi, rax
    mov rsi, rcx
    test rsi, rsi
    jnz .have_fexc_stream
    extern sys_stdout_obj
    mov rsi, [rel sys_stdout_obj]
.have_fexc_stream:
    extern traceback_unraisable_default
    call traceback_unraisable_default
    pop rdi
    test rdi, rdi
    jz .fexc_drop_exc
    call obj_decref
.fexc_drop_exc:
    pop rdi
    call obj_decref
    mov ebx, 120
    jmp .no_flush_failure
.chk_flush_errno:
    extern stdout_flush_errno
    mov rax, [rel stdout_flush_errno]
    test rax, rax
    jz .no_flush_failure
    mov qword [rel stdout_flush_errno], 0   ; report it once
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    extern oserror_build
    call oserror_build        ; rax = a BrokenPipeError, owned
    test rax, rax
    jz .no_flush_failure
    push rax
    push rax                        ; twice: the call below stays aligned
    mov rdi, rax
    mov rsi, [rel sys_stdout_obj]
    call traceback_unraisable_default
    pop rdi
    pop rdi
    call obj_decref
    mov ebx, 120
.no_flush_failure:

    ; Break sys.modules cycle, now that no more Python can run: disable Python
    ; __del__ / generator finalizers before tearing down sys.__dict__ so user
    ; data stashed on sys (e.g. sys.x = obj) does not run after sys is cleared.
    extern rt_shutdown_done
    mov byte [rel rt_shutdown_done], 1
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .no_sys_module
    mov rdi, [rax + PyModuleObject.mod_dict]
    mov qword [rax + PyModuleObject.mod_dict], 0
    test rdi, rdi
    jz .no_sys_module
    push rdi
    call obj_decref
    pop rdi
    call obj_decref
.no_sys_module:

    ; DECREF owned objects.
    ;
    ; sys.modules goes first, and before the code object.  Freeing it cascades
    ; into every module dict -- __main__'s among them, which is the globals
    ; dict -- and those dicts hold strings that came out of the running code
    ; object's co_consts and co_names.  Releasing the code object first drove
    ; some of those to zero, and the module teardown then read freed memory:
    ; valgrind saw the invalid read in dict_dealloc, and libc's allocator
    ; noticed it as "unaligned fastbin chunk" once an unrelated change moved
    ; the heap around.  The missing INCREF behind it was in
    ; sre_match_groupdict_method and is fixed; this order is kept because
    ; dropping the users before the object they borrow from is right anyway,
    ; and it stops the next such bug from being a crash at teardown.
    INTERP_GET rdi, sys_modules
    call obj_decref

    test r14, r14
    jz .no_main_globals
    mov rdi, r14            ; globals dict (normally released by interp_finalize_modules)
    call obj_decref
.no_main_globals:
    test r12, r12
    jz .no_code                 ; the source did not compile
    mov rdi, r12
    call obj_decref
.no_code:

    ; DECREF builtins dict (after sys.modules cascade reduced its refcount)
    mov rdi, [rel builtins_dict_global]
    call obj_decref

    ; Drain frame pools
    call frame_pool_drain

    ; If terminated by an unhandled KeyboardInterrupt, re-raise SIGINT with
    ; SIG_DFL so waitpid observes -SIGINT (-2) as CPython does.
    cmp byte [rel main_exit_sigint], 0
    je .exit_return
    extern signal
    extern getpid
    extern kill
    mov edi, 2                  ; SIGINT
    xor esi, esi                ; SIG_DFL
    call signal
    call getpid
    mov edi, eax
    mov esi, 2                  ; SIGINT
    call kill
.exit_return:
    mov eax, ebx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.stdin_failed:
    CSTRING rdi, "Error: cannot read the program from standard input"
    call fatal_error

.unknown_short_opt:
    ; Report "Unknown option: -<c>\nusage: ..." and exit 2 (matching CPython).
    mov edi, edx
    call main_unknown_short_error

.unknown_long_opt:
    ; Report "unknown option <opt>\nusage: ..." and exit 2 (matching CPython).
    mov rdi, [r15 + 8]
    call main_unknown_long_error

.usage:
    ; A usage error exits 2, as CPython's does -- 1 is a program that ran and
    ; failed, and a caller that tells the two apart (script_helper does) reads
    ; a bad invocation as a failed run otherwise.
    CSTRING rdi, "usage: apython [option] ... [-c cmd | -m mod | file | -]; try `apython --help'"
    call main_usage_error

.load_failed:
    ; An error in the source is reported as one of the program's own is.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .program_ran
    ; CPython exits with code 2 when a script file cannot be opened.
    mov rdi, rbx
    mov rsi, [r15]
    call main_open_error
    mov ebx, 2
    jmp .exit_cleanup
END_FUNC main

;; main_open_error(rdi = path cstr, rsi = the program's name) -> nothing; says
;;   why errno kept it shut
MOE_PATH  equ 8
MOE_PROG  equ 16
MOE_ERRNO equ 24
MOE_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL main_open_error, MOE_FRAME
    mov [rbp - MOE_PATH], rdi
    mov [rbp - MOE_PROG], rsi
    call __errno_location
    mov eax, [rax]
    mov ecx, ENOENT                     ; the default
    test eax, eax
    cmovz eax, ecx
    mov [rbp - MOE_ERRNO], rax
    mov edi, eax
    call strerror
    mov r9, rax
    mov r8, [rbp - MOE_ERRNO]
    mov rcx, [rbp - MOE_PATH]
    mov rdx, [rbp - MOE_PROG]
    lea rsi, [rel main_cant_open_fmt]
    mov edi, 2
    xor eax, eax
    extern dprintf
    call dprintf wrt ..plt
    leave
    ret
END_FUNC main_open_error

;; main_str_prefix(rdi = s, rsi = prefix) -> eax = 1 if s starts with prefix
DEF_FUNC_LOCAL main_str_prefix
    xor ecx, ecx
.loop:
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .yes
    cmp al, [rdi + rcx]
    jne .no
    inc ecx
    jmp .loop
.yes:
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC main_str_prefix

;; main_validate_hash_pyc(rdi = val cstr) -> eax = 1 if default|always|never
DEF_FUNC_LOCAL main_validate_hash_pyc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rsi, [rel chbp_v_default]
    call ap_strcmp
    test eax, eax
    jz .ok
    mov rdi, rbx
    lea rsi, [rel chbp_v_always]
    call ap_strcmp
    test eax, eax
    jz .ok
    mov rdi, rbx
    lea rsi, [rel chbp_v_never]
    call ap_strcmp
    test eax, eax
    jz .ok
    xor eax, eax
    pop rbx
    leave
    ret
.ok:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC main_validate_hash_pyc

;; main_record_xw(ecx = 'W'|'X', rdx = arg cstr) -> void
DEF_FUNC_LOCAL main_record_xw
    cmp cl, 'W'
    jne .rec_x
    mov rcx, [rel main_wopt_count]
    cmp rcx, MAIN_OPT_MAX
    jae .done
    lea rsi, [rel main_wopts]
    mov [rsi + rcx * 8], rdx
    inc qword [rel main_wopt_count]
    jmp .done
.rec_x:
    mov rcx, [rel main_xopt_count]
    cmp rcx, MAIN_OPT_MAX
    jae .done
    lea rsi, [rel main_xopts]
    mov [rsi + rcx * 8], rdx
    inc qword [rel main_xopt_count]
    cmp dword [rdx], 'dev'              ; "dev\0"
    jne .chk_utf8
    mov byte [rel main_sysflags + SF_DEV_MODE], 1
    jmp .done
.chk_utf8:
    cmp dword [rdx], 'utf8'
    jne .chk_wde
    cmp byte [rdx + 4], 0
    je .utf8_on
    cmp byte [rdx + 4], '='
    jne .chk_wde
    cmp byte [rdx + 5], '0'
    je .utf8_chk_zero
    cmp byte [rdx + 5], '1'
    jne .utf8_bad
    cmp byte [rdx + 6], 0
    jne .utf8_bad
    jmp .utf8_on
.utf8_chk_zero:
    cmp byte [rdx + 6], 0
    jne .utf8_bad
    mov byte [rel main_utf8_override], 1
    mov byte [rel main_sysflags + SF_UTF8_MODE], 0
    jmp .done
.utf8_on:
    mov byte [rel main_utf8_override], 1
    mov byte [rel main_sysflags + SF_UTF8_MODE], 1
    jmp .done
.utf8_bad:
    CSTRING rdi, "invalid -X utf8 option value"
    call main_config_error
.chk_wde:
    push rdx
    sub rsp, 8
    mov rdi, rdx
    lea rsi, [rel xopt_warn_def_enc]
    call ap_strcmp
    add rsp, 8
    pop rdx
    test eax, eax
    jnz .chk_pyc_pref
    mov byte [rel main_sysflags + SF_WARN_DEF_ENC], 1
    jmp .done
.chk_pyc_pref:
    push rdx
    sub rsp, 8
    mov rdi, rdx
    lea rsi, [rel xopt_importtime]
    call main_str_prefix
    add rsp, 8
    pop rdx
    test eax, eax
    jz .chk_pyc_pref_real
    cmp byte [rdx + 10], 0
    je .importtime_on
    cmp byte [rdx + 10], '='
    jne .chk_pyc_pref_real
.importtime_on:
    mov byte [rel main_import_time], 1
    jmp .done
.chk_pyc_pref_real:
    push rdx
    sub rsp, 8
    mov rdi, rdx
    lea rsi, [rel xopt_pycache_pref]
    call main_str_prefix
    add rsp, 8
    pop rdx
    test eax, eax
    jz .chk_int_max
    ; "-X pycache_prefix" or "-X pycache_prefix=" resets to None; else sets str
    mov byte [rel main_pycache_override], 1
    cmp byte [rdx + 14], '='
    jne .pyc_reset
    cmp byte [rdx + 15], 0
    je .pyc_reset
    lea rax, [rdx + 15]
    mov [rel main_pycache_prefix], rax
    jmp .done
.pyc_reset:
    mov qword [rel main_pycache_prefix], 0
    jmp .done
.chk_int_max:
    push rdx
    sub rsp, 8
    mov rdi, rdx
    lea rsi, [rel xopt_no_debug_ranges]
    call ap_strcmp
    add rsp, 8
    pop rdx
    test eax, eax
    jnz .chk_int_max_real
    mov byte [rel main_no_debug_ranges], 1
    jmp .done
.chk_int_max_real:
    push rdx
    sub rsp, 8
    mov rdi, rdx
    lea rsi, [rel xopt_frozen_modules]
    call main_str_prefix
    add rsp, 8
    pop rdx
    test eax, eax
    jz .chk_int_max_val
    cmp byte [rdx + 14], 0
    je .frozen_on
    cmp byte [rdx + 14], '='
    jne .chk_int_max_val
    cmp byte [rdx + 15], 0
    je .frozen_on
    cmp word [rdx + 15], 'on'
    jne .frozen_chk_off
    cmp byte [rdx + 17], 0
    jne .frozen_bad
.frozen_on:
    mov byte [rel frozen_modules_disabled], 0
    jmp .done
.frozen_chk_off:
    cmp dword [rdx + 15], 'off'         ; "off\0"
    jne .frozen_bad
    mov byte [rel frozen_modules_disabled], 1
    jmp .done
.frozen_bad:
    CSTRING rdi, 'bad value for option -X frozen_modules (expected "on" or "off")'
    call main_config_error
.chk_int_max_val:
    push rdx
    sub rsp, 8
    mov rdi, rdx
    lea rsi, [rel xopt_int_max_str_digits]
    call main_str_prefix
    add rsp, 8
    pop rdx
    test eax, eax
    jz .done
    cmp byte [rdx + 18], '='
    jne .int_max_bad
    lea rdi, [rdx + 19]
    call main_parse_int_max
    test rdx, rdx
    jnz .int_max_bad
    extern sys_int_max_str_digits
    mov [rel sys_int_max_str_digits], rax
    mov rcx, [gs:ThreadState.interp]
    test rcx, rcx
    jz .int_max_set_flag
    mov [rcx + InterpState.int_max_str_digits], rax
.int_max_set_flag:
    mov byte [rel main_int_max_set], 1
    jmp .done
.int_max_bad:
    CSTRING rdi, "invalid -X int_max_str_digits value"
    call main_config_error
.done:
    leave
    ret
END_FUNC main_record_xw

;; main_is_dir_or_zip(rdi = path cstr) -> eax = 1 if directory or zip file, else 0
MDZ_STAT  equ 160                       ; struct stat (144 bytes)
MDZ_BUF   equ 176                       ; 4-byte magic buffer
MDZ_PATH  equ 184
MDZ_FRAME equ 192                       ; + 0 pushes = 192, 16-aligned
DEF_FUNC_LOCAL main_is_dir_or_zip, MDZ_FRAME
    mov [rbp - MDZ_PATH], rdi
    lea rsi, [rbp - MDZ_STAT]
    call stat
    test eax, eax
    jnz .no
    ; Linux x86-64 struct stat: st_mode is u32 at offset +24
    mov eax, [rbp - MDZ_STAT + 24]
    and eax, 0xF000
    cmp eax, 0x4000                     ; S_IFDIR
    je .yes
    cmp eax, 0x8000                     ; S_IFREG
    jne .no
    ; Check zip magic ("PK\x03\x04" or "PK\x05\x06")
    mov rdi, [rbp - MDZ_PATH]
    xor esi, esi                        ; O_RDONLY
    xor edx, edx
    call open
    test eax, eax
    js .no
    push rax
    sub rsp, 8
    mov edi, eax
    lea rsi, [rbp - MDZ_BUF]
    mov edx, 4
    call read
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call close
    add rsp, 8
    pop rcx
    cmp rcx, 4
    jne .no
    mov eax, [rbp - MDZ_BUF]
    cmp eax, 0x04034B50                 ; "PK\x03\x04"
    je .yes
    cmp eax, 0x06054B50                 ; "PK\x05\x06"
    je .yes
.no:
    xor eax, eax
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
END_FUNC main_is_dir_or_zip

;; ============================================================================
;; main_usage_error(rdi = the message) -> does not return; exits 2
;;
;; fatal_error's own status is 1, which is right for an interpreter that
;; started and could not go on.  A command line it could not parse is
;; CPython's exit 2, and the difference matters to a caller that distinguishes
;; a bad invocation from a program that ran and failed.
;; ============================================================================
MUE_MSG   equ 8
MUE_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL main_usage_error, MUE_FRAME
    mov [rbp - MUE_MSG], rdi
    mov edi, 2
    CSTRING rsi, "Error: "
    mov edx, 7
    call sys_write
    mov rdi, [rbp - MUE_MSG]
    call ap_strlen
    mov rdx, rax
    mov rsi, [rbp - MUE_MSG]
    mov edi, 2
    call sys_write
    mov edi, 2
    lea rsi, [rel main_nl]
    mov edx, 1
    call sys_write
    mov edi, 2
    call sys_exit_now
    ud2
END_FUNC main_usage_error

;; main_unknown_short_error(edi = char) -> noreturn (exits 2)
MUSE_BUF   equ 32
MUSE_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL main_unknown_short_error, MUSE_FRAME
    mov byte [rbp - MUSE_BUF], dil
    mov byte [rbp - MUSE_BUF + 1], 10
    mov edi, 2
    CSTRING rsi, "Unknown option: -"
    mov edx, 17
    call sys_write
    mov edi, 2
    lea rsi, [rbp - MUSE_BUF]
    mov edx, 2
    call sys_write
    mov edi, 2
    CSTRING rsi, `usage: apython [option] ... [-c cmd | -m mod | file | -] [arg] ...\n`
    mov edx, 67
    call sys_write
    mov edi, 2
    call sys_exit_now
    ud2
END_FUNC main_unknown_short_error

;; main_unknown_long_error(rdi = option cstr) -> noreturn (exits 2)
MULE_OPT   equ 8
MULE_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL main_unknown_long_error, MULE_FRAME
    mov [rbp - MULE_OPT], rdi
    mov edi, 2
    CSTRING rsi, "unknown option "
    mov edx, 15
    call sys_write
    mov rdi, [rbp - MULE_OPT]
    call ap_strlen
    mov rdx, rax
    mov rsi, [rbp - MULE_OPT]
    mov edi, 2
    call sys_write
    mov edi, 2
    lea rsi, [rel main_nl]
    mov edx, 1
    call sys_write
    mov edi, 2
    CSTRING rsi, `usage: apython [option] ... [-c cmd | -m mod | file | -] [arg] ...\n`
    mov edx, 67
    call sys_write
    mov edi, 2
    call sys_exit_now
    ud2
END_FUNC main_unknown_long_error

;; ============================================================================
;; main_read_stdin() -> rax = a NUL-terminated buffer, or 0
;;
;; The whole of standard input, for `apython -`.  It is read rather than
;; mapped because stdin is as likely to be a pipe as a file, and grown by
;; doubling because a pipe cannot be sized in advance.  The buffer is never
;; freed: it lives as long as the program compiled from it, which is as long
;; as the process.
;; ============================================================================
MRS_BUF  equ 8
MRS_CAP  equ 16
MRS_LEN  equ 24
MRS_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL main_read_stdin, MRS_FRAME
    mov edi, 65536
    mov [rbp - MRS_CAP], rdi
    call ap_malloc
    test rax, rax
    jz .mrs_fail
    mov [rbp - MRS_BUF], rax
    mov qword [rbp - MRS_LEN], 0
.mrs_loop:
    ; Always leave one byte for the terminator.
    mov rdx, [rbp - MRS_CAP]
    sub rdx, [rbp - MRS_LEN]
    dec rdx
    test rdx, rdx
    jg .mrs_have_room
    mov rdi, [rbp - MRS_BUF]
    mov rsi, [rbp - MRS_CAP]
    shl rsi, 1
    mov [rbp - MRS_CAP], rsi
    extern ap_realloc
    call ap_realloc
    test rax, rax
    jz .mrs_fail
    mov [rbp - MRS_BUF], rax
    jmp .mrs_loop
.mrs_have_room:
    mov rsi, [rbp - MRS_BUF]
    add rsi, [rbp - MRS_LEN]
    xor edi, edi                ; fd 0
    extern sys_read
    call sys_read
    test rax, rax
    jl .mrs_fail
    jz .mrs_done
    add [rbp - MRS_LEN], rax
    jmp .mrs_loop
.mrs_done:
    mov rax, [rbp - MRS_BUF]
    mov rcx, [rbp - MRS_LEN]
    mov byte [rax + rcx], 0
    mov [rel stdin_buf], rax
    mov [rel stdin_len], rcx
    leave
    ret
.mrs_fail:
    xor eax, eax
    leave
    ret
END_FUNC main_read_stdin

;; ============================================================================
;; main_sys_options() -> nothing; sys.warnoptions and sys._xoptions filled
;;
;; In CPython's order: "default" for -X dev, then PYTHONWARNINGS (unless -E),
;; then each -W, then -b's BytesWarning; warnings.py reads the list at import.
;; Each -X is a _xoptions key, holding the text after "=", or True.
;; ============================================================================
MSO_LIST  equ 8
MSO_XDICT equ 16
MSO_I     equ 24
MSO_CUR   equ 32
MSO_KEY   equ 40
MSO_FRAME equ 48
DEF_FUNC_LOCAL main_sys_options, MSO_FRAME
    extern str_new_heap
    mov rax, [rel sys_module_obj]
    mov rax, [rax + PyModuleObject.mod_dict]
    mov [rbp - MSO_XDICT], rax          ; the sys dict, briefly
    CSTRING rdi, "_xoptions"
    call str_from_cstr_heap
    mov [rbp - MSO_KEY], rax
    mov rdi, [rbp - MSO_XDICT]
    mov rsi, rax
    call dict_get_str
    mov [rbp - MSO_CUR], rax
    mov rdi, [rbp - MSO_KEY]
    call obj_decref
    CSTRING rdi, "warnoptions"
    call str_from_cstr_heap
    mov [rbp - MSO_KEY], rax
    mov rdi, [rbp - MSO_XDICT]
    mov rsi, rax
    call dict_get_str
    mov [rbp - MSO_LIST], rax
    mov rdi, [rbp - MSO_KEY]
    call obj_decref
    mov rax, [rbp - MSO_CUR]
    mov [rbp - MSO_XDICT], rax
    cmp qword [rbp - MSO_LIST], 0
    je .mso_out
    cmp qword [rbp - MSO_XDICT], 0
    je .mso_out

    cmp byte [rel main_sysflags + SF_DEV_MODE], 0
    je .mso_env
    mov rdi, [rbp - MSO_LIST]
    CSTRING rsi, "default"
    call mso_append_cstr

.mso_env:
    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .mso_w
    CSTRING rdi, "PYTHONWARNINGS"
    call getenv
    test rax, rax
    jz .mso_w
    mov [rbp - MSO_CUR], rax
.mso_env_item:
    mov rdi, [rbp - MSO_CUR]
    xor ecx, ecx
.mso_env_len:
    movzx eax, byte [rdi + rcx]
    test al, al
    jz .mso_env_have
    cmp al, ','
    je .mso_env_have
    inc rcx
    jmp .mso_env_len
.mso_env_have:
    mov [rbp - MSO_I], rcx
    test rcx, rcx
    jz .mso_env_next                    ; an empty item is skipped
    mov rsi, rcx
    call str_new_heap
    mov rdi, [rbp - MSO_LIST]
    mov rsi, rax
    call mso_append_owned
.mso_env_next:
    mov rax, [rbp - MSO_CUR]
    add rax, [rbp - MSO_I]
    cmp byte [rax], 0
    je .mso_w
    inc rax
    mov [rbp - MSO_CUR], rax
    jmp .mso_env_item

.mso_w:
    mov qword [rbp - MSO_I], 0
.mso_w_loop:
    mov rax, [rbp - MSO_I]
    cmp rax, [rel main_wopt_count]
    jae .mso_b
    lea rcx, [rel main_wopts]
    mov rsi, [rcx + rax * 8]
    mov rdi, [rbp - MSO_LIST]
    call mso_append_cstr
    inc qword [rbp - MSO_I]
    jmp .mso_w_loop

.mso_b:
    movzx eax, byte [rel main_sysflags + SF_BYTES_WARNING]
    test eax, eax
    jz .mso_x
    CSTRING rsi, "default::BytesWarning"
    cmp eax, 1
    je .mso_b_add
    CSTRING rsi, "error::BytesWarning"
.mso_b_add:
    mov rdi, [rbp - MSO_LIST]
    call mso_append_cstr

.mso_x:
    mov qword [rbp - MSO_I], 0
.mso_x_loop:
    mov rax, [rbp - MSO_I]
    cmp rax, [rel main_xopt_count]
    jae .mso_out
    lea rcx, [rel main_xopts]
    mov rdi, [rcx + rax * 8]
    mov [rbp - MSO_CUR], rdi
    ; key up to "=", the value after it or True
    xor ecx, ecx
.mso_x_scan:
    movzx eax, byte [rdi + rcx]
    test al, al
    jz .mso_x_have
    cmp al, '='
    je .mso_x_have
    inc rcx
    jmp .mso_x_scan
.mso_x_have:
    mov rsi, rcx
    push rcx
    sub rsp, 8
    call str_new_heap
    add rsp, 8
    pop rcx
    mov [rbp - MSO_KEY], rax
    mov rdi, [rbp - MSO_CUR]
    cmp byte [rdi + rcx], '='
    jne .mso_x_true
    lea rdi, [rdi + rcx + 1]
    call str_from_cstr_heap
    jmp .mso_x_store
.mso_x_true:
    extern bool_true
    lea rax, [rel bool_true]
    INCREF rax
.mso_x_store:
    mov [rbp - MSO_CUR], rax
    mov rdi, [rbp - MSO_XDICT]
    mov rsi, [rbp - MSO_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MSO_KEY]
    call obj_decref
    mov rdi, [rbp - MSO_CUR]
    call obj_decref
    inc qword [rbp - MSO_I]
    jmp .mso_x_loop
.mso_out:
    ; Populate sys.pycache_prefix if set via PYTHONPYCACHEPREFIX or -X pycache_prefix
    mov rax, [rel main_pycache_prefix]
    test rax, rax
    jz .mso_out_cleanup
    mov rdi, rax
    call str_from_cstr_heap
    mov [rbp - MSO_CUR], rax
    CSTRING rdi, "pycache_prefix"
    call str_from_cstr_heap
    mov [rbp - MSO_KEY], rax
    mov rdi, [rel sys_module_obj]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    mov rdx, [rbp - MSO_CUR]
    call dict_set_str
    mov rdi, [rbp - MSO_KEY]
    call obj_decref
    mov rdi, [rbp - MSO_CUR]
    call obj_decref
.mso_out_cleanup:
    mov rdi, [rbp - MSO_XDICT]
    test rdi, rdi
    jz .mso_out_list
    call obj_decref
.mso_out_list:
    mov rdi, [rbp - MSO_LIST]
    test rdi, rdi
    jz .mso_ret
    call obj_decref
.mso_ret:
    leave
    ret

END_FUNC main_sys_options

;; ============================================================================
;; mso_append_cstr(rdi = list, rsi = C string) -> nothing
;; ============================================================================
MAC_LIST  equ 8
MAC_STR   equ 16
MAC_FRAME equ 16
DEF_FUNC_LOCAL mso_append_cstr, MAC_FRAME
    mov [rbp - MAC_LIST], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov rdi, [rbp - MAC_LIST]
    mov rsi, rax
    call mso_append_owned
    leave
    ret
END_FUNC mso_append_cstr

;; ============================================================================
;; mso_append_owned(rdi = list, rsi = str, owned) -> nothing; reference spent
;; ============================================================================
DEF_FUNC_LOCAL mso_append_owned, MAC_FRAME
    mov [rbp - MAC_STR], rsi
    call list_append          ; err: startup, before any Python has run
    mov rdi, [rbp - MAC_STR]
    call obj_decref
    leave
    ret
END_FUNC mso_append_owned

;; ============================================================================
;; main_env_flags() -> nothing; main_sysflags updated from the environment
;;
;; PYTHONNOUSERSITE, PYTHONSAFEPATH and PYTHONDONTWRITEBYTECODE, each set
;; when the variable is set and not empty -- unless -E or -I said the
;; environment is not to be consulted.
;; ============================================================================
;; main_env_count(rdi = variable name) -> eax = parsed count (0 if unset/empty,
;; positive int value or 1 if non-numeric non-empty).
DEF_FUNC_LOCAL main_env_count
    extern getenv
    call getenv
    test rax, rax
    jz .zero
    movzx ecx, byte [rax]
    test cl, cl
    jz .zero
    xor edx, edx
    xor r8d, r8d
.digits:
    movzx ecx, byte [rax]
    sub ecx, '0'
    cmp ecx, 9
    ja .non_digit
    imul edx, edx, 10
    add edx, ecx
    inc r8d
    inc rax
    jmp .digits
.non_digit:
    test r8d, r8d
    jz .one
    test edx, edx
    jle .one
    cmp edx, 255
    jbe .ret_val
    mov edx, 255
.ret_val:
    mov eax, edx
    leave
    ret
.one:
    mov eax, 1
    leave
    ret
.zero:
    xor eax, eax
    leave
    ret
END_FUNC main_env_count

;; main_env_flags() -> nothing; updates main_sysflags from PYTHON* env vars
DEF_FUNC_LOCAL main_env_flags
    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .mef_out
    CSTRING rdi, "PYTHONNOUSERSITE"
    call main_env_set
    jz .mef_safe
    mov byte [rel main_sysflags + SF_NO_USER_SITE], 1
.mef_safe:
    CSTRING rdi, "PYTHONSAFEPATH"
    call main_env_set
    jz .mef_bc
    mov byte [rel main_sysflags + SF_SAFE_PATH], 1
.mef_bc:
    CSTRING rdi, "PYTHONDONTWRITEBYTECODE"
    call main_env_set
    jz .mef_dev
    mov byte [rel main_sysflags + SF_DONT_WRITE_BC], 1
    mov byte [rel main_no_bytecode], 1
.mef_dev:
    CSTRING rdi, "PYTHONDEVMODE"
    call main_env_set
    jz .mef_insp
    mov byte [rel main_sysflags + SF_DEV_MODE], 1
.mef_insp:
    CSTRING rdi, "PYTHONINSPECT"
    call main_env_set
    jz .mef_wde
    mov byte [rel main_sysflags + SF_INSPECT], 1
.mef_wde:
    CSTRING rdi, "PYTHONWARNDEFAULTENCODING"
    call main_env_set
    jz .mef_dbg
    mov byte [rel main_sysflags + SF_WARN_DEF_ENC], 1
.mef_dbg:
    CSTRING rdi, "PYTHONDEBUG"
    call main_env_count
    add [rel main_sysflags + SF_DEBUG], al
    CSTRING rdi, "PYTHONOPTIMIZE"
    call main_env_count
    add [rel main_sysflags + SF_OPTIMIZE], al
    CSTRING rdi, "PYTHONVERBOSE"
    call main_env_count
    add [rel main_sysflags + SF_VERBOSE], al
    ; PYTHONPYCACHEPREFIX (unless overridden by -X pycache_prefix)
    cmp byte [rel main_pycache_override], 0
    jne .mef_unbuf
    CSTRING rdi, "PYTHONPYCACHEPREFIX"
    call main_env_set
    jz .mef_unbuf
    mov [rel main_pycache_prefix], rax
.mef_unbuf:
    CSTRING rdi, "PYTHONNODEBUGRANGES"
    call main_env_set
    jz .mef_unbuf2
    mov byte [rel main_no_debug_ranges], 1
.mef_unbuf2:
    CSTRING rdi, "PYTHONUNBUFFERED"
    call main_env_set
    jz .mef_imptime
    mov byte [rel main_unbuffered], 1
.mef_imptime:
    CSTRING rdi, "PYTHONPROFILEIMPORTTIME"
    call main_env_set
    jz .mef_platlib
    mov byte [rel main_import_time], 1
.mef_platlib:
    CSTRING rdi, "PYTHONPLATLIBDIR"
    call main_env_set
    jz .mef_malloc
    mov [rel main_platlibdir], rax
.mef_malloc:
    call main_check_pythonmalloc
.mef_utf8:
    cmp byte [rel main_utf8_override], 0
    jne .mef_intmax
    CSTRING rdi, "PYTHONUTF8"
    call main_env_set
    jz .mef_intmax
    cmp byte [rax], '1'
    jne .mef_utf8_chk0
    cmp byte [rax + 1], 0
    jne .mef_utf8_bad
    mov byte [rel main_sysflags + SF_UTF8_MODE], 1
    mov byte [rel main_utf8_override], 1
    jmp .mef_intmax
.mef_utf8_chk0:
    cmp byte [rax], '0'
    jne .mef_utf8_bad
    cmp byte [rax + 1], 0
    jne .mef_utf8_bad
    mov byte [rel main_sysflags + SF_UTF8_MODE], 0
    mov byte [rel main_utf8_override], 1
    jmp .mef_intmax
.mef_utf8_bad:
    CSTRING rdi, "invalid PYTHONUTF8 environment variable value"
    call main_config_error
.mef_intmax:
    cmp byte [rel main_int_max_set], 0
    jne .mef_out
    CSTRING rdi, "PYTHONINTMAXSTRDIGITS"
    call main_env_set
    jz .mef_out
    mov rdi, rax
    call main_parse_int_max
    test rdx, rdx
    jnz .mef_intmax_bad
    mov [rel sys_int_max_str_digits], rax
    mov rcx, [gs:ThreadState.interp]
    test rcx, rcx
    jz .mef_intmax_flag
    mov [rcx + InterpState.int_max_str_digits], rax
.mef_intmax_flag:
    mov byte [rel main_int_max_set], 1
    jmp .mef_out
.mef_intmax_bad:
    CSTRING rdi, "invalid PYTHONINTMAXSTRDIGITS environment variable"
    call main_config_error
.mef_out:
    ; PEP 538: coerce legacy C/POSIX LC_CTYPE locale to C.UTF-8/C.utf8/UTF-8
    ; before querying nl_langinfo(CODESET) for PEP 540 / fsencoding.
    call main_coerce_c_locale

    ; Detect C/POSIX ASCII locale for both PEP 540 auto-UTF-8 mode and
    ; explicit -X utf8=0 / PYTHONUTF8=0 ASCII argv/fsencoding behavior.
    extern nl_langinfo
    mov edi, 14                         ; CODESET
    call nl_langinfo
    test rax, rax
    jz .mef_hash
    push rax
    sub rsp, 8
    mov rdi, rax
    CSTRING rsi, "ANSI_X3.4-1968"
    call ap_strcmp
    test eax, eax
    jz .mef_posix_hit
    mov rdi, [rsp + 8]
    CSTRING rsi, "ASCII"
    call ap_strcmp
    test eax, eax
    jz .mef_posix_hit
    mov rdi, [rsp + 8]
    CSTRING rsi, "US-ASCII"
    call ap_strcmp
    test eax, eax
    jnz .mef_posix_done
.mef_posix_hit:
    mov byte [rel main_posix_locale], 1
    cmp byte [rel main_utf8_override], 0
    jne .mef_posix_done
    mov byte [rel main_sysflags + SF_UTF8_MODE], 1
.mef_posix_done:
    add rsp, 8
    pop rax
.mef_hash:
    call main_init_hash_seed
    leave
    ret
END_FUNC main_env_flags

;; ============================================================================
;; main_check_pythonmalloc() -> void
;; Handle PYTHONMALLOC env var (malloc/malloc_debug -> libc, default/pymalloc/
;; pymalloc_debug/debug -> default pool, anything else -> fatal exit 1).
;; ============================================================================
DEF_FUNC_LOCAL main_check_pythonmalloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    CSTRING rdi, "PYTHONMALLOC"
    call main_env_set
    jz .done
    mov rbx, rax
    mov rdi, rbx
    CSTRING rsi, "malloc"
    call ap_strcmp
    test eax, eax
    jz .use_libc
    mov rdi, rbx
    CSTRING rsi, "malloc_debug"
    call ap_strcmp
    test eax, eax
    jz .use_libc
    mov rdi, rbx
    CSTRING rsi, "default"
    call ap_strcmp
    test eax, eax
    jz .done
    mov rdi, rbx
    CSTRING rsi, "pymalloc"
    call ap_strcmp
    test eax, eax
    jz .done
    mov rdi, rbx
    CSTRING rsi, "pymalloc_debug"
    call ap_strcmp
    test eax, eax
    jz .done
    mov rdi, rbx
    CSTRING rsi, "debug"
    call ap_strcmp
    test eax, eax
    jz .done
    mov edi, 2
    lea rsi, [rel msg_bad_pythonmalloc]
    mov edx, msg_bad_pythonmalloc_len
    call sys_write
    mov edi, 1
    mov eax, SYS_exit_group
    syscall
.use_libc:
    extern ap_force_libc_malloc
    mov byte [rel ap_force_libc_malloc], 1
.done:
    pop rbx
    leave
    ret
END_FUNC main_check_pythonmalloc

;; ============================================================================
;; main_coerce_c_locale() -> nothing
;; PEP 538 C locale coercion: if LC_CTYPE is "C" and LC_ALL is unset/empty and
;; PYTHONCOERCECLOCALE != "0", try C.UTF-8, C.utf8, UTF-8, export LC_CTYPE,
;; and emit warnings when PYTHONCOERCECLOCALE=warn.
;; ============================================================================
MCC_EN   equ 8
MCC_WARN equ 16
MCC_TGT  equ 24
MCC_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
extern setenv
DEF_FUNC_LOCAL main_coerce_c_locale, MCC_FRAME
    push rbx
    push r12
    mov qword [rbp - MCC_EN], 1
    mov qword [rbp - MCC_WARN], 0

    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .check_loc
    CSTRING rdi, "PYTHONCOERCECLOCALE"
    call getenv wrt ..plt
    test rax, rax
    jz .check_loc
    cmp byte [rax], 0
    je .check_loc
    mov rbx, rax
    mov rdi, rbx
    CSTRING rsi, "0"
    call ap_strcmp
    test eax, eax
    jnz .chk_warn
    mov qword [rbp - MCC_EN], 0
    jmp .check_loc
.chk_warn:
    mov rdi, rbx
    CSTRING rsi, "warn"
    call ap_strcmp
    test eax, eax
    jnz .check_loc
    mov qword [rbp - MCC_WARN], 1

.check_loc:
    ; Only act if current LC_CTYPE is "C"
    xor edi, edi                ; LC_CTYPE = 0
    xor esi, esi                ; query
    call setlocale wrt ..plt
    test rax, rax
    jz .done
    mov rdi, rax
    CSTRING rsi, "C"
    call ap_strcmp
    test eax, eax
    jnz .done

    ; If LC_ALL is set and non-empty, coercion cannot override it
    CSTRING rdi, "LC_ALL"
    call getenv wrt ..plt
    test rax, rax
    jz .lc_all_empty
    cmp byte [rax], 0
    jne .cannot_coerce
.lc_all_empty:
    cmp qword [rbp - MCC_EN], 0
    je .done

    lea r12, [rel mcc_targets]
.try_target:
    mov rbx, [r12]
    test rbx, rbx
    jz .restore_and_warn
    xor edi, edi                ; LC_CTYPE = 0
    mov rsi, rbx
    call setlocale wrt ..plt
    test rax, rax
    jz .next_target
    mov edi, 14                 ; CODESET
    call nl_langinfo wrt ..plt
    test rax, rax
    jz .next_target
    cmp byte [rax], 0
    je .next_target

    ; Candidate locale works! Export LC_CTYPE and re-apply LC_CTYPE from env.
    mov [rbp - MCC_TGT], rbx
    CSTRING rdi, "LC_CTYPE"
    mov rsi, rbx
    mov edx, 1                  ; overwrite
    call setenv wrt ..plt
    test eax, eax
    jnz .restore_and_warn

    cmp qword [rbp - MCC_WARN], 0
    je .reapply
    mov edi, 2
    lea rsi, [rel mcc_warn_prefix]
    mov edx, mcc_warn_prefix_len
    call sys_write
    mov rdi, [rbp - MCC_TGT]
    call ap_strlen
    mov rdx, rax
    mov edi, 2
    mov rsi, [rbp - MCC_TGT]
    call sys_write
    mov edi, 2
    lea rsi, [rel mcc_warn_suffix]
    mov edx, mcc_warn_suffix_len
    call sys_write
.reapply:
    xor edi, edi                ; LC_CTYPE = 0 (keep LC_NUMERIC in "C")
    CSTRING rsi, ""
    call setlocale wrt ..plt
    jmp .done

.next_target:
    add r12, 8
    jmp .try_target

.restore_and_warn:
    xor edi, edi
    CSTRING rsi, "C"
    call setlocale wrt ..plt
.cannot_coerce:
    cmp qword [rbp - MCC_WARN], 0
    je .done
    mov edi, 2
    lea rsi, [rel mcc_legacy_warn]
    mov edx, mcc_legacy_warn_len
    call sys_write
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC main_coerce_c_locale

;; main_find_xoption(rdi = name) -> pointer to suffix (NUL or '=') or 0
;; CPython reads the first matching option for configuration.
DEF_FUNC_LOCAL main_find_xoption
    push rbx
    push r12
    mov r12, rdi
    xor ebx, ebx
.next:
    cmp rbx, [rel main_xopt_count]
    jae .missing
    lea rax, [rel main_xopts]
    mov rdi, [rax + rbx*8]
    mov rsi, r12
    call main_str_prefix
    test eax, eax
    jz .advance
    mov al, [rdi + rcx]
    test al, al
    jz .found
    cmp al, '='
    je .found
.advance:
    inc rbx
    jmp .next
.found:
    lea rax, [rdi + rcx]
    jmp .done
.missing:
    xor eax, eax
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC main_find_xoption

;; main_parse_trace_frames(rdi = decimal cstr) -> count or -1
MPT_END equ 8
DEF_FUNC_LOCAL main_parse_trace_frames, 16
    lea rsi, [rbp - MPT_END]
    mov edx, 10
    extern strtol
    call strtol
    mov rcx, [rbp - MPT_END]
    cmp byte [rcx], 0
    jne .invalid
    cmp rax, 0x7fffffff
    ja .invalid
    leave
    ret
.invalid:
    mov rax, -1
    leave
    ret
END_FUNC main_parse_trace_frames

;; main_start_diagnostics() -> nothing; apply native diagnostic startup options
DEF_FUNC_LOCAL main_start_diagnostics
    push rbx
    push r12
    call main_start_perf
    xor ebx, ebx                           ; allocation traceback depth
    movzx r12d, byte [rel main_sysflags + SF_DEV_MODE]
    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .options
    CSTRING rdi, "PYTHONFAULTHANDLER"
    call main_env_set
    setnz al
    or r12b, al
    CSTRING rdi, "PYTHONTRACEMALLOC"
    call main_env_set
    jz .options
    mov rdi, rax
    call main_parse_trace_frames
    test rax, rax
    js .bad_env
    mov rbx, rax
.options:
    CSTRING rdi, "faulthandler"
    call main_find_xoption
    test rax, rax
    setnz al
    or r12b, al
    CSTRING rdi, "tracemalloc"
    call main_find_xoption
    test rax, rax
    jz .diagnostics
    mov ebx, 1
    cmp byte [rax], '='
    jne .diagnostics
    lea rdi, [rax + 1]
    call main_parse_trace_frames
    test rax, rax
    js .bad_option
    mov rbx, rax
.diagnostics:
    test r12d, r12d
    jz .tracing
    mov edi, 2
    mov esi, 1
    xor edx, edx
    extern faulthandler_enable_fd
    call faulthandler_enable_fd
    test eax, eax
    js .bad_faulthandler
.tracing:
    test rbx, rbx
    jz .done
    cmp rbx, 65535
    ja .outside_limit
    mov rdi, rbx
    extern tracemalloc_start
    call tracemalloc_start
.done:
    pop r12
    pop rbx
    leave
    ret
.bad_env:
    CSTRING rdi, "PYTHONTRACEMALLOC: invalid number of frames"
    jmp .error
.bad_option:
    CSTRING rdi, "-X tracemalloc=NFRAME: invalid number of frames"
    jmp .error
.outside_limit:
    CSTRING rdi, "ValueError: the number of frames must be in range [1; 65535]"
    jmp .error
.bad_faulthandler:
    CSTRING rdi, "cannot enable faulthandler"
.error:
    call main_config_error
    ud2
END_FUNC main_start_diagnostics

;; main_start_perf() -> nothing; -X perf, or PYTHONPERFSUPPORT set to a number
;;   other than 0, turns the perf trampolines on
MSP_END   equ 8
MSP_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL main_start_perf, MSP_FRAME
    CSTRING rdi, "perf"
    call main_find_xoption
    test rax, rax
    jnz .on
    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .out
    CSTRING rdi, "PYTHONPERFSUPPORT"
    call main_env_set
    jz .out
    mov rdi, rax
    lea rsi, [rbp - MSP_END]
    mov edx, 10
    call strtol wrt ..plt
    mov rcx, [rbp - MSP_END]
    cmp byte [rcx], 0
    jne .out
    test rax, rax
    jz .out
.on:
    extern perf_activate
    call perf_activate          ; err: eax, below
    test eax, eax
    js .failed
.out:
    leave
    ret
.failed:
    CSTRING rdi, "can't initialize the perf trampoline"
    call main_config_error
    ud2
END_FUNC main_start_perf

;; main_config_error(rdi = msg cstr) -> prints to stderr and exits 1
MCE_MSG   equ 8
MCE_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL main_config_error, MCE_FRAME
    mov [rbp - MCE_MSG], rdi
    call ap_strlen
    mov rdx, rax
    mov rsi, [rbp - MCE_MSG]
    mov edi, 2
    call sys_write
    mov edi, 2
    lea rsi, [rel main_nl]
    mov edx, 1
    call sys_write
    mov edi, 1
    call sys_exit_now
    ud2
END_FUNC main_config_error

;; main_parse_int_max(rdi = cstr) -> rax = val, rdx = 0 ok / -1 invalid
;; Accepts decimal integer == 0 or in [640, 2147483647].
DEF_FUNC_LOCAL main_parse_int_max
    xor eax, eax
    xor ecx, ecx
.mpim_loop:
    movzx r8d, byte [rdi]
    test r8d, r8d
    jz .mpim_end
    sub r8d, '0'
    cmp r8d, 9
    ja .mpim_bad
    imul rax, rax, 10
    add rax, r8
    cmp rax, 0x7fffffff
    ja .mpim_bad
    inc ecx
    inc rdi
    jmp .mpim_loop
.mpim_end:
    test ecx, ecx
    jz .mpim_bad
    test rax, rax
    jz .mpim_ok
    cmp rax, 640
    jb .mpim_bad
.mpim_ok:
    xor edx, edx
    leave
    ret
.mpim_bad:
    mov rdx, -1
    leave
    ret
END_FUNC main_parse_int_max

;; main_init_hash_seed() -> seeds 24-byte hash_secret and sets SF_HASH_RANDOM
DEF_FUNC_LOCAL main_init_hash_seed
    extern hash_secret
    extern getrandom
    cmp byte [rel main_sysflags + SF_IGNORE_ENV], 0
    jne .mihs_random
    cmp byte [rel main_force_hash_random], 0
    jne .mihs_random
    CSTRING rdi, "PYTHONHASHSEED"
    call main_env_set
    jz .mihs_random
    push rax
    sub rsp, 8
    mov rdi, rax
    CSTRING rsi, "random"
    call ap_strcmp
    test eax, eax
    jz .mihs_pop_random
    ; Parse decimal integer in [0, 4294967295]
    mov rdi, [rsp + 8]
    xor rax, rax
    xor ecx, ecx
.mihs_parse:
    movzx r8d, byte [rdi]
    test r8d, r8d
    jz .mihs_parsed
    sub r8d, '0'
    cmp r8d, 9
    ja .mihs_bad
    imul rax, rax, 10
    add rax, r8
    mov r9, 0xffffffff
    cmp rax, r9
    ja .mihs_bad
    inc ecx
    inc rdi
    jmp .mihs_parse
.mihs_parsed:
    test ecx, ecx
    jz .mihs_bad
    add rsp, 8
    pop rdi
    test rax, rax
    jnz .mihs_seeded
    ; PYTHONHASHSEED=0 disables hash randomization (24 zero bytes)
    lea rdi, [rel hash_secret]
    mov qword [rdi], 0
    mov qword [rdi + 8], 0
    mov qword [rdi + 16], 0
    mov byte [rel main_sysflags + SF_HASH_RANDOM], 0
    leave
    ret
.mihs_seeded:
    ; CPython lcg_urandom(seed, hash_secret, 24)
    lea rdi, [rel hash_secret]
    xor ecx, ecx
.mihs_lcg:
    imul eax, eax, 214013
    add eax, 2531011
    mov edx, eax
    shr edx, 16
    mov [rdi + rcx], dl
    inc ecx
    cmp ecx, 24
    jb .mihs_lcg
    mov byte [rel main_sysflags + SF_HASH_RANDOM], 1
    leave
    ret
.mihs_bad:
    add rsp, 8
    pop rdi
    CSTRING rdi, 'PYTHONHASHSEED must be "random" or an integer in range [0; 4294967295]'
    call main_config_error
.mihs_pop_random:
    add rsp, 8
    pop rax
.mihs_random:
    lea rdi, [rel hash_secret]
    mov esi, 24
    xor edx, edx
    call getrandom
    mov byte [rel main_sysflags + SF_HASH_RANDOM], 1
    leave
    ret
END_FUNC main_init_hash_seed

;; main_write_stderr_line(rdi = PyStrObject*) -> void
;; Writes str + '\n' to sys.stderr (or fd 2 fallback) and flushes.
MWSL_STR  equ 8
MWSL_ERR  equ 16
MWSL_KEY  equ 24
MWSL_METH equ 32
MWSL_ARG  equ 40
MWSL_KW   equ 48
MWSL_FRAME equ 48           ; + 0 pushes = 48, 16-aligned
global main_write_stderr_line
DEF_FUNC main_write_stderr_line, MWSL_FRAME
    mov [rbp - MWSL_STR], rdi
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .mwsl_fd2
    mov rax, [rax + PyModuleObject.mod_dict]
    test rax, rax
    jz .mwsl_fd2
    CSTRING rdi, "stderr"
    call str_from_cstr_heap
    mov [rbp - MWSL_KEY], rax
    mov rdi, [rel sys_module_obj]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get_str
    mov [rbp - MWSL_ERR], rax
    mov rdi, [rbp - MWSL_KEY]
    call obj_decref
    mov rax, [rbp - MWSL_ERR]
    test rax, rax
    jz .mwsl_fd2
    LOAD_NONE rcx
    cmp rax, rcx
    je .mwsl_drop_fd2
    ; Look up stderr.write
    CSTRING rdi, "write"
    call str_from_cstr_heap
    mov [rbp - MWSL_KEY], rax
    mov rdi, [rbp - MWSL_ERR]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - MWSL_METH], rax
    mov rdi, [rbp - MWSL_KEY]
    call obj_decref
    mov rax, [rbp - MWSL_METH]
    test rax, rax
    jz .mwsl_drop_fd2
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - MWSL_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rax, [rbp - MWSL_STR]
    mov [rbp - MWSL_ARG], rax
    mov rdi, [rbp - MWSL_METH]
    lea rsi, [rbp - MWSL_ARG]
    mov edx, 1
    extern obj_call_n
    call obj_call_n             ; err: tested immediately below
    ERR_NULL .mwsl_py_err
    DECREF_V rax, rcx
    ; Write newline
    lea rdi, [rel main_nl_str]
    call str_from_cstr_heap
    mov [rbp - MWSL_ARG], rax
    mov rdi, [rbp - MWSL_METH]
    lea rsi, [rbp - MWSL_ARG]
    mov edx, 1
    call obj_call_n             ; err: tested below after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - MWSL_ARG]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .mwsl_py_err
    DECREF_V rax, rcx
    mov rcx, [rbp - MWSL_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    mov rdi, [rbp - MWSL_METH]
    DECREF_V rdi, rcx
    mov rdi, [rbp - MWSL_ERR]
    DECREF_V rdi, rcx
    call fileobj_flush_std
    leave
    ret
.mwsl_py_err:
    mov rcx, [rbp - MWSL_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    mov rdi, [rbp - MWSL_METH]
    DECREF_V rdi, rcx
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .mwsl_drop_fd2
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.mwsl_drop_fd2:
    mov rdi, [rbp - MWSL_ERR]
    DECREF_V rdi, rcx
.mwsl_fd2:
    mov rax, [rbp - MWSL_STR]
    mov rdx, [rax + PyStrObject.ob_size]
    lea rsi, [rax + PyStrObject.data]
    mov edi, 2
    call sys_write
    mov edi, 2
    lea rsi, [rel newline_char]
    mov edx, 1
    call sys_write
    leave
    ret
END_FUNC main_write_stderr_line

;; ============================================================================
;; main_handle_system_exit(rdi = PyExceptionObject* owned) -> eax = exit status
;;
;; Consumes the owned SystemExit reference (caller has cleared
;; current_exception).  Follows CPython's _Py_HandleSystemExit:
;;   - Read `exc.code`; if absent or raising, discard that error and fall back
;;     to printing `exc`.
;;   - `None` -> status 0.
;;   - Any `int` (including `bool`, `IntEnum`, and custom `int` subclasses):
;;     status is value & 0xff when it fits signed int64, or 255 when wider
;;     than signed int64 (matching PyLong_AsLong overflow).
;;   - Anything else -> write str(val) + '\n' to stderr, status 1.
;; ============================================================================
MHSE_VAL   equ 8
MHSE_KEY   equ 16
MHSE_STR   equ 24
MHSE_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL main_handle_system_exit, MHSE_FRAME
    mov [rbp - MHSE_VAL], rdi

    call fileobj_flush_std

    CSTRING rdi, "code"
    call str_from_cstr_heap
    mov [rbp - MHSE_KEY], rax

    mov rdi, [rbp - MHSE_VAL]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared on failure -> fall back to exc
    mov rcx, rax
    mov rdi, [rbp - MHSE_KEY]
    mov [rbp - MHSE_KEY], rcx
    call obj_decref

    mov rax, [rbp - MHSE_KEY]
    test rax, rax
    jz .mhse_getattr_failed

    ; Replace owned exc with owned code.
    mov rdi, [rbp - MHSE_VAL]
    mov [rbp - MHSE_VAL], rax
    call obj_decref
    mov rax, [rbp - MHSE_VAL]
    jmp .mhse_check_val

.mhse_getattr_failed:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .mhse_fallback_val
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.mhse_fallback_val:
    mov rax, [rbp - MHSE_VAL]

.mhse_check_val:
    LOAD_NONE rcx
    cmp rax, rcx
    je .mhse_zero

    mov rdi, rax
    extern int_unwrap
    call int_unwrap
    cmp edx, INT_KIND_I64
    je .mhse_i64
    cmp edx, INT_KIND_GMP
    je .mhse_overflow

    ; Non-int value: print str(val) + '\n' to stderr and exit 1.
    mov rdi, [rbp - MHSE_VAL]
    extern obj_str
    call obj_str                ; err: 0 checked below
    ERR_NULL .mhse_print_err_clear
    mov [rbp - MHSE_STR], rax
    mov rdi, rax
    call main_write_stderr_line
    mov rdi, [rbp - MHSE_STR]
    call obj_decref
.mhse_print_err_clear:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .mhse_one
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.mhse_one:
    mov rdi, [rbp - MHSE_VAL]
    DECREF_V rdi, rcx
    mov eax, 1
    leave
    ret

.mhse_i64:
    mov [rbp - MHSE_KEY], rdi
    mov rdi, [rbp - MHSE_VAL]
    DECREF_V rdi, rcx
    mov rax, [rbp - MHSE_KEY]
    and eax, 0xff
    leave
    ret

.mhse_overflow:
    mov rdi, [rbp - MHSE_VAL]
    DECREF_V rdi, rcx
    mov eax, 0xff
    leave
    ret

.mhse_zero:
    mov rdi, [rbp - MHSE_VAL]
    DECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
END_FUNC main_handle_system_exit

;; main_run_excepthook(rdi = PyExceptionObject*) -> void
;; Audits sys.excepthook and invokes sys.excepthook(type, exc, tb), falling
;; back to traceback_print if sys isn't up or excepthook is unavailable.
MRE_EXC   equ 8
MRE_HOOK  equ 16
MRE_DFLT  equ 24
MRE_KEY   equ 32
MRE_ARGS  equ 56                ; 3 qwords at -56, -48, -40
MRE_KW    equ 64
MRE_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL main_run_excepthook, MRE_FRAME
    mov [rbp - MRE_EXC], rdi
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .mre_fallback
    mov rax, [rax + PyModuleObject.mod_dict]
    test rax, rax
    jz .mre_fallback

    ; Look up sys.excepthook (may be absent -> audit still runs with hook=None)
    CSTRING rdi, "excepthook"
    call str_from_cstr_heap
    mov [rbp - MRE_KEY], rax
    mov rdi, [rel sys_module_obj]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get_str
    mov [rbp - MRE_HOOK], rax
    mov rdi, [rbp - MRE_KEY]
    call obj_decref

    ; Clear current_exception during audit + hook execution
    mov qword [gs:ThreadState.current_exception], 0
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - MRE_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0

    ; Capture OWNED references to (exc_type, exc_val, exc_tb) before any audit
    ; callback can mutate exc.__traceback__ and free the original traceback.
    extern obj_incref
    mov rax, [rbp - MRE_EXC]
    mov rdx, [rax + PyObject.ob_type]
    mov [rbp - MRE_ARGS], rdx
    mov rdi, rdx
    call obj_incref
    mov rax, [rbp - MRE_EXC]
    mov [rbp - MRE_ARGS + 8], rax
    mov rdi, rax
    call obj_incref
    mov rax, [rbp - MRE_EXC]
    mov rcx, [rax + PyExceptionObject.exc_tb]
    test rcx, rcx
    jnz .mre_have_tb
    LOAD_NONE rcx
.mre_have_tb:
    mov [rbp - MRE_ARGS + 16], rcx
    mov rdi, rcx
    call obj_incref

    ; Audit sys.excepthook(hook_or_None, exc_type, exc_val, exc_tb)
    extern audit_emit_cstr4
    CSTRING rdi, "sys.excepthook"
    mov rsi, [rbp - MRE_HOOK]
    test rsi, rsi
    jnz .mre_audit_go
    LOAD_NONE rsi
.mre_audit_go:
    mov rdx, [rbp - MRE_ARGS]
    mov rcx, [rbp - MRE_ARGS + 8]
    mov r8, [rbp - MRE_ARGS + 16]
    call audit_emit_cstr4       ; err: RuntimeError suppresses; other exc is unraisable
    test rax, rax
    jns .mre_invoke
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    test rdi, rdi
    jz .mre_invoke
    ; RuntimeError suppresses exception reporting completely (CPython PyErr_PrintEx).
    push rdi
    sub rsp, 8
    mov rdi, [rdi + PyObject.ob_type]
    extern exc_RuntimeError_type
    lea rsi, [rel exc_RuntimeError_type]
    extern type_is_subtype
    call type_is_subtype
    add rsp, 8
    pop rdi
    test eax, eax
    jz .mre_audit_unraisable
    call obj_decref
    jmp .mre_cleanup
.mre_audit_unraisable:
    push rdi
    sub rsp, 8
    CSTRING rdi, "Exception ignored in audit hook"
    call str_from_cstr_heap
    mov [rsp], rax
    mov rdi, [rsp + 8]
    xor esi, esi
    mov rdx, rax
    extern traceback_print_unraisable_msg
    call traceback_print_unraisable_msg
    mov rdi, [rsp]
    call obj_decref
    add rsp, 8
    pop rdi
    call obj_decref

.mre_invoke:
    mov rdi, [rbp - MRE_HOOK]
    test rdi, rdi
    jz .mre_missing_hook
    ; Call sys.excepthook(exc_type, exc_val, exc_tb)
    lea rsi, [rbp - MRE_ARGS]
    mov edx, 3
    call obj_call_n             ; err: if hook raises, report it + original exc
    ERR_NULL .mre_hook_err
    DECREF_V rax, rcx
    jmp .mre_cleanup
.mre_hook_err:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    test rdi, rdi
    jz .mre_missing_hook
    push rdi
    sub rsp, 8
    call traceback_print
    add rsp, 8
    pop rdi
    call obj_decref
.mre_missing_hook:
    mov rdi, [rbp - MRE_EXC]
    call traceback_print
.mre_cleanup:
    mov rcx, [rbp - MRE_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    mov rdi, [rbp - MRE_HOOK]
    test rdi, rdi
    jz .mre_drop_args
    DECREF_V rdi, rcx
.mre_drop_args:
    mov rdi, [rbp - MRE_ARGS]
    call obj_decref
    mov rdi, [rbp - MRE_ARGS + 8]
    call obj_decref
    mov rdi, [rbp - MRE_ARGS + 16]
    call obj_decref
    mov rax, [rbp - MRE_EXC]
    mov [gs:ThreadState.current_exception], rax
    leave
    ret
.mre_fallback:
    mov rdi, [rbp - MRE_EXC]
    call traceback_print
    leave
    ret
END_FUNC main_run_excepthook

;; ============================================================================
;; main_env_set(rdi = variable name) -> ZF clear when it is set and non-empty
;; ============================================================================
DEF_FUNC_LOCAL main_env_set
    call getenv
    test rax, rax
    jz .mes_out
    cmp byte [rax], 0
.mes_out:
    leave
    ret
END_FUNC main_env_set

;; ============================================================================
;; main_run_startup(rdi = source, rsi = its length)
;;   -> eax = 0, or 1 with the exception in current_exception
;;
;; One startup statement -- `import site` and the like -- compiled and run in
;; a frame of its own with a namespace of its own, so that the binding lands
;; nowhere a program can see: CPython imports these from C and binds no name.
;; ============================================================================
MIS_CODE  equ 8
MIS_DICT  equ 16
MIS_SRC   equ 24
MIS_LEN   equ 32
MIS_FRAME equ 32
DEF_FUNC_LOCAL main_run_startup, MIS_FRAME
    mov [rbp - MIS_SRC], rdi
    mov [rbp - MIS_LEN], rsi
    CSTRING rdi, "<startup>"
    call str_from_cstr_heap
    mov [rbp - MIS_DICT], rax         ; the filename, briefly
    mov rdi, [rbp - MIS_SRC]
    mov rsi, [rbp - MIS_LEN]
    mov rdx, rax
    mov ecx, CMODE_EXEC
    call compile_source
    mov [rbp - MIS_CODE], rax
    mov rdi, [rbp - MIS_DICT]
    call obj_decref
    cmp qword [rbp - MIS_CODE], 0
    je .mis_failed

    call dict_new
    mov [rbp - MIS_DICT], rax
    lea rdi, [rel __builtins__cstr]
    call str_intern_cstr
    push rax
    sub rsp, 8
    mov rdi, [rbp - MIS_DICT]
    mov rsi, rax
    mov rdx, [rel builtins_dict_global]
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref

    mov rdi, [rbp - MIS_CODE]
    mov rsi, [rbp - MIS_DICT]
    mov rdx, [rel builtins_dict_global]
    mov rcx, [rbp - MIS_DICT]
    call frame_new
    push rax
    sub rsp, 8
    mov rdi, rax
    call eval_frame
    add rsp, 8
    pop rdi
    call frame_free
    mov rdi, [rbp - MIS_DICT]
    call obj_decref
    mov rdi, [rbp - MIS_CODE]
    call obj_decref

    xor eax, eax
    cmp qword [gs:ThreadState.current_exception], 0
    je .mis_out
.mis_failed:
    mov eax, 1
.mis_out:
    leave
    ret
END_FUNC main_run_startup

section .rodata
; The single-letter flags accepted: -E -I -S -s -B -u -b -d -i -q -v -O -P -R,
; and any repetition of them (-OO, -bb, -vv).  Each that has a field in
; sys.flags is counted there (main_flag_chars below); -E, -s, -S, -I and -P
; change what startup does, and the rest are reported but switch off
; machinery apython does not have.  An unknown flag is refused outright.
main_noop_flags: db "EISBubdqvOPRsix", 0
; The flags that are a field of sys.flags, and that field's index.
main_flag_chars: db "dOBsSEvbqP", 0
main_flag_index: db SF_DEBUG, SF_OPTIMIZE, SF_DONT_WRITE_BC, SF_NO_USER_SITE
                 db SF_NO_SITE, SF_IGNORE_ENV, SF_VERBOSE, SF_BYTES_WARNING
                 db SF_QUIET, SF_SAFE_PATH
main_nl: db 10
main_nl_str: db 10, 0

section .bss
global main_no_bytecode
main_no_bytecode: resb 1
global main_skip_first_line
main_skip_first_line: resb 1
global main_unbuffered
main_unbuffered: resb 1
global main_no_debug_ranges
main_no_debug_ranges: resb 1
main_utf8_override: resb 1
global main_posix_locale
main_posix_locale: resb 1
main_int_max_set: resb 1
main_force_hash_random: resb 1
main_pycache_override: resb 1
global main_import_time
main_import_time: resb 1
alignb 8
main_pycache_prefix: resq 1
global main_platlibdir
main_platlibdir: resq 1
global main_sysflags
main_sysflags: resb SYSFLAGS_COUNT     ; sys.flags, by SF_ index (macros.inc)
MAIN_OPT_MAX equ 32
alignb 8
main_wopts: resq MAIN_OPT_MAX          ; each -W argument, in order
main_wopt_count: resq 1
main_xopts: resq MAIN_OPT_MAX          ; each -X argument, in order
main_xopt_count: resq 1

section .rodata

; What -m and directory/zip runs invoke.
main_runmodule_cmd: db "import _runmodule; _runmodule.run()", 0
main_runpath_cmd:   db "import _runmodule; _runmodule.run_path()", 0
main_dash_c_tok:    db "-c", 0
main_cant_open_fmt: db "%s: can't open file '%s': [Errno %d] %s", 10, 0
version_flag:       db "--version", 0
help_env_flag:      db "--help-env", 0
help_xopt_flag:     db "--help-xoptions", 0
help_all_flag:      db "--help-all", 0
check_hash_pyc_flag: db "--check-hash-based-pycs", 0
check_hash_pyc_len  equ $ - check_hash_pyc_flag - 1
chbp_v_default:     db "default", 0
chbp_v_always:      db "always", 0
chbp_v_never:       db "never", 0
xopt_warn_def_enc:  db "warn_default_encoding", 0
xopt_importtime:    db "importtime", 0
xopt_no_debug_ranges: db "no_debug_ranges", 0
mcc_t_cutf8_u:      db "C.UTF-8", 0
mcc_t_cutf8_l:      db "C.utf8", 0
mcc_t_utf8:         db "UTF-8", 0
align 8
mcc_targets:
    dq mcc_t_cutf8_u
    dq mcc_t_cutf8_l
    dq mcc_t_utf8
    dq 0
mcc_warn_prefix:
    db "Python detected LC_CTYPE=C: LC_CTYPE coerced to "
mcc_warn_prefix_len equ $ - mcc_warn_prefix
mcc_warn_suffix:
    db " (set another locale or PYTHONCOERCECLOCALE=0 to disable this locale coercion behavior).", 10
mcc_warn_suffix_len equ $ - mcc_warn_suffix
mcc_legacy_warn:
    db "Python runtime initialized with LC_CTYPE=C (a locale with default ASCII encoding), "
    db "which may cause Unicode compatibility problems. Using C.UTF-8, C.utf8, or UTF-8 "
    db "(if available) as alternative Unicode-compatible locales is recommended.", 10
mcc_legacy_warn_len equ $ - mcc_legacy_warn
xopt_pycache_pref:  db "pycache_prefix", 0
msg_bad_pythonmalloc:
    db "Fatal Python error: preconfig_init_allocator: PYTHONMALLOC: unknown allocator", 10
    db "Python runtime state: preinitializing", 10
msg_bad_pythonmalloc_len equ $ - msg_bad_pythonmalloc
xopt_frozen_modules: db "frozen_modules", 0
xopt_int_max_str_digits: db "int_max_str_digits", 0
main_repl_cmd: db "__import__('_repl').interact(__import__('__main__').__dict__, True)"
main_repl_cmd_len equ $ - main_repl_cmd
    db 0
main_repl_inspect_cmd: db "__import__('_repl').interact(__import__('__main__').__dict__, False)"
main_repl_inspect_cmd_len equ $ - main_repl_inspect_cmd
    db 0
main_cmd_decode_err: db "Unable to decode the command from the command line:", 10
main_cmd_decode_err_len equ $ - main_cmd_decode_err

section .bss
global main_orig_argc
global main_orig_argv
; argc and argv as the process received them, for sys.orig_argv.
main_orig_argc: resq 1
main_orig_argv: resq 1
main_stdin_argv: resq 3
; The -c command, the -m bootstrap, or the text read from stdin; 0 when a
; file was named.
cmd_source: resq 1
; 1 when cmd_source came from standard input, which only changes the filename
; the traceback shows.
cmd_is_stdin: resq 1
; The stdin text, kept so it is not freed while the compile reads it.
stdin_buf: resq 1
stdin_len: resq 1
main_repl_after_program: resb 1
main_exit_sigint: resb 1
global frozen_modules_disabled
frozen_modules_disabled: resb 1         ; 0 = enabled (default), 1 = -X frozen_modules=off
alignb 8
global frozen_modules_override
frozen_modules_override: resq 1         ; 0 = config, >0 = force on, <0 = force off

section .rodata
help_flag: db "--help", 0
help_msg:
    db "usage: apython [option] ... [-c cmd | -m mod | file | -] [arg] ...", 10
    db "Options (and corresponding environment variables):", 10
    db "-b     : issue warnings about str(bytes_instance), str(bytearray_instance)", 10
    db "         and comparing bytes/bytearray with str (-bb: issue errors)", 10
    db "-B     : don't write .pyc files on import", 10
    db "-c cmd : program passed in as string (terminates option list)", 10
    db "-d     : turn on parser debugging output", 10
    db "-E     : ignore PYTHON* environment variables (such as PYTHONPATH)", 10
    db "-h     : print this help message and exit (also -? or --help)", 10
    db "-i     : inspect interactively after running script", 10
    db "-I     : isolate from the user's environment (implies -E, -P and -s)", 10
    db "-m mod : run library module as a script (terminates option list)", 10
    db "-O     : remove assert and __debug__-dependent statements (-OO: also docstrings)", 10
    db "-P     : don't prepend a potentially unsafe path to sys.path", 10
    db "-q     : don't print version and copyright messages on interactive startup", 10
    db "-R     : enable hash randomization", 10
    db "-s     : don't add user site directory to sys.path", 10
    db "-S     : don't imply 'import site' on initialization", 10
    db "-t     : trace executed bytecode opcodes to stderr", 10
    db "-u     : force the stdout and stderr streams to be unbuffered", 10
    db "-v     : verbose (trace import statements)", 10
    db "-V     : print the version number and exit (also --version; -VV for more)", 10
    db "-W arg : warning control; arg is action:message:category:module:lineno", 10
    db "-x     : skip first line of source, allowing use of non-Unix forms of #!cmd", 10
    db "-X opt : set implementation-specific option", 10
    db "--check-hash-based-pycs always|default|never:", 10
    db "    control how .pyc files with hash-based invalidation are validated", 10
    db "--help-env      : print help about environment variables and exit", 10
    db "--help-xoptions : print help about implementation-specific -X options and exit", 10
    db "--help-all      : print complete help information and exit", 10
    db "--dis [-x] src  : print bytecode compiled from src (-x: exec mode)", 10
    db "--selftest-{value,compile,alloc,sync} : run built-in self-test and exit", 10
    db 10
    db "Arguments:", 10
    db "file   : program read from .py or .pyc file", 10
    db "-      : program read from stdin", 10
    db "arg ...: arguments passed to program in sys.argv[1:]", 10
help_msg_len equ $ - help_msg

help_env_msg:
    db "Environment variables:", 10
    db "PYTHONBREAKPOINT  : callable invoked by breakpoint()", 10
    db "PYTHONCOERCECLOCALE: control C locale coercion (0, warn, or enabled)", 10
    db "PYTHONDEBUG       : turn on parser debugging output", 10
    db "PYTHONDEVMODE     : enable development mode", 10
    db "PYTHONDONTWRITEBYTECODE: do not write .pyc files on import", 10
    db "PYTHONFAULTHANDLER: dump Python traceback on fatal signals", 10
    db "PYTHONHASHSEED    : hash randomization seed ('random' or integer)", 10
    db "PYTHONHOME        : alternate <prefix> directory (or <prefix>:<exec_prefix>)", 10
    db "PYTHONINSPECT     : inspect interactively after running script", 10
    db "PYTHONINTMAXSTRDIGITS: limit the size of int<->str conversions", 10
    db "PYTHONIOENCODING  : encoding[:errors] used for stdin/stdout/stderr", 10
    db "PYTHONMALLOC      : set the Python memory allocator (default, pymalloc, malloc)", 10
    db "PYTHONNODEBUGRANGES: don't include extra location information in code objects", 10
    db "PYTHONNOUSERSITE  : do not add user site directory to sys.path", 10
    db "PYTHONOPTIMIZE    : remove assert and __debug__-dependent statements", 10
    db "PYTHONPATH        : ':'-separated list of directories prefixed to the default module search path", 10
    db "PYTHONPLATLIBDIR  : override sys.platlibdir", 10
    db 'PYTHONPERFSUPPORT: support the Linux "perf" profiler (-X perf)', 10
    db "PYTHONPROFILEIMPORTTIME: show how long each import takes (-X importtime)", 10
    db "PYTHONPYCACHEPREFIX: root directory for bytecode cache", 10
    db "PYTHONSAFEPATH    : do not prepend a potentially unsafe path to sys.path", 10
    db "PYTHONSTARTUP     : file executed on interactive startup", 10
    db "PYTHONTRACEMALLOC : trace Python allocations with this many frames", 10
    db "PYTHONUNBUFFERED  : force stdout and stderr to be unbuffered", 10
    db "PYTHONUTF8        : enable (1) or disable (0) UTF-8 mode", 10
    db "PYTHONVERBOSE     : trace import statements", 10
    db "PYTHONWARNDEFAULTENCODING: warn when encoding=None is used", 10
    db "PYTHONWARNINGS    : warning control", 10
help_env_msg_len equ $ - help_env_msg
help_xopt_msg:
    db "Implementation-specific -X options:", 10
    db "-X dev                : enable Python Development Mode", 10
    db "-X faulthandler       : dump Python traceback on fatal signals", 10
    db "-X frozen_modules=[on|off]: whether or not frozen modules should be used", 10
    db "-X importtime         : show how long each import takes", 10
    db "-X int_max_str_digits=N: limit the size of int<->str conversions", 10
    db "-X no_debug_ranges    : don't include extra location information in code objects", 10
    db "-X pycache_prefix=PATH: enable writing .pyc files to a parallel tree", 10
    db '-X perf               : support the Linux "perf" profiler; also PYTHONPERFSUPPORT=1', 10
    db "-X tracemalloc[=N]    : trace Python allocations, keeping N frames (default 1)", 10
    db "-X utf8[=0|1]         : enable/disable UTF-8 mode", 10
    db "-X warn_default_encoding: warn when encoding=None is used", 10
help_xopt_msg_len equ $ - help_xopt_msg

selftest_flag: db "--selftest-value", 0
selftest_compile_flag: db "--selftest-compile", 0
selftest_alloc_flag: db "--selftest-alloc", 0
selftest_sync_flag: db "--selftest-sync", 0
dis_flag: db "--dis", 0
version_msg: db "Python 3.12.16 (apython ", VERSION_STR, ")", 10
version_msg_len equ $ - version_msg
version_msg_vv: db "Python 3.12.16 (apython ", VERSION_STR, ") [NASM x86-64]", 10
version_msg_vv_len equ $ - version_msg_vv
__name__cstr: db "__name__", 0
__doc__cstr: db "__doc__", 0
__main__cstr: db "__main__", 0
__package__cstr: db "__package__", 0
__spec__cstr: db "__spec__", 0
__file__cstr: db "__file__", 0
__builtins__cstr: db "__builtins__", 0
newline_char: db 10
