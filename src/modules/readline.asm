; readline.asm - GNU readline bindings via dlopen("libreadline.so.8")
;
; Loaded lazily on `import readline` so processes that do not import readline
; incur no startup cost and do not open libreadline.  Degrades cleanly with
; ModuleNotFoundError if libreadline.so.8 / libreadline.so is absent.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern ap_strcmp
extern builtin_func_new_checked
extern dict_new
extern dict_set_str
extern dlopen
extern dlsym
extern exc_EOFError_type
extern exc_ImportError_type
extern exc_ModuleNotFoundError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern fileobj_fd_isatty
extern fileobj_flush_std
extern free
extern rt_attach_if_threaded
extern rt_detach_if_threaded
extern list_append
extern list_new
extern module_new
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern pthread_mutex_init
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern pthread_mutexattr_destroy
extern pthread_mutexattr_init
extern pthread_mutexattr_settype
extern set_exception
extern set_oserror
extern setlocale
extern stdin
extern stdout
extern str_from_cstr_heap
extern str_type
extern strdup
extern bytes_type
extern val_from_i64
extern rl_input_hook_fn

RTLD_LAZY equ 1
LC_CTYPE  equ 0

; Indices into rl_syms[] (each qword is a resolved dlsym address)
RLS_INITIALIZE       equ 0
RLS_PARSE_AND_BIND   equ 1
RLS_READ_INIT_FILE   equ 2
RLS_INSERT_TEXT      equ 3
RLS_REDISPLAY        equ 4
RLS_BIND_KEY         equ 5
RLS_BIND_KEY_IN_MAP  equ 6
RLS_INSERT           equ 7
RLS_COMPLETE         equ 8
RLS_VARIABLE_BIND    equ 9
RLS_COMP_MATCHES     equ 10
RLS_READLINE         equ 11
RLS_USING_HISTORY    equ 12
RLS_CLEAR_HISTORY    equ 13
RLS_ADD_HISTORY      equ 14
RLS_HISTORY_GET      equ 15
RLS_REMOVE_HISTORY   equ 16
RLS_REPLACE_HISTORY  equ 17
RLS_FREE_HIST_ENTRY  equ 18
RLS_READ_HISTORY     equ 19
RLS_WRITE_HISTORY    equ 20
RLS_APPEND_HISTORY   equ 21
RLS_HIST_TRUNCATE    equ 22
RLS_RL_NAME          equ 23
RLS_LINE_BUFFER      equ 24
RLS_COMP_TYPE        equ 25
RLS_WORD_BREAK       equ 26
RLS_ATTEMPT_COMP     equ 27
RLS_DISP_HOOK        equ 28
RLS_STARTUP_HOOK     equ 29
RLS_PRE_INPUT_HOOK   equ 30
RLS_INSTREAM         equ 31
RLS_OUTSTREAM        equ 32
RLS_VERSION          equ 33
RLS_LIB_VERSION      equ 34
RLS_APPEND_CHAR      equ 35
RLS_SUPPRESS_APPEND  equ 36
RLS_ATTEMPT_OVER     equ 37
RLS_EMACS_META       equ 38
RLS_HIST_BASE        equ 39
RLS_HIST_LENGTH      equ 40
RLS_COUNT            equ 41

section .rodata
rl_so_name8:   db "libreadline.so.8", 0
rl_so_name:    db "libreadline.so", 0
rl_app_name:   db "python", 0
rl_def_delims: db " ", 9, 10, "`~!@#$%^&*()-=+[{]}\|;:'", 34, ",<>/?", 0
rl_var_meta:   db "enable-meta-key", 0
rl_var_bpaste: db "enable-bracketed-paste", 0
rl_val_off:    db "off", 0
rl_empty_cstr: db 0
rl_mod_name:   db "readline", 0
rl_mod_doc:    db "Importing this module enables command line editing using GNU readline.", 0

; NUL-terminated names in RLS_* order
rl_sym_names:
    db "rl_initialize", 0
    db "rl_parse_and_bind", 0
    db "rl_read_init_file", 0
    db "rl_insert_text", 0
    db "rl_redisplay", 0
    db "rl_bind_key", 0
    db "rl_bind_key_in_map", 0
    db "rl_insert", 0
    db "rl_complete", 0
    db "rl_variable_bind", 0
    db "rl_completion_matches", 0
    db "readline", 0
    db "using_history", 0
    db "clear_history", 0
    db "add_history", 0
    db "history_get", 0
    db "remove_history", 0
    db "replace_history_entry", 0
    db "free_history_entry", 0
    db "read_history", 0
    db "write_history", 0
    db "append_history", 0
    db "history_truncate_file", 0
    db "rl_readline_name", 0
    db "rl_line_buffer", 0
    db "rl_completion_type", 0
    db "rl_completer_word_break_characters", 0
    db "rl_attempted_completion_function", 0
    db "rl_completion_display_matches_hook", 0
    db "rl_startup_hook", 0
    db "rl_pre_input_hook", 0
    db "rl_instream", 0
    db "rl_outstream", 0
    db "rl_readline_version", 0
    db "rl_library_version", 0
    db "rl_completion_append_character", 0
    db "rl_completion_suppress_append", 0
    db "rl_attempted_completion_over", 0
    db "emacs_meta_keymap", 0
    db "history_base", 0
    db "history_length", 0

section .data
rl_history_length: dq -1
rl_auto_history:   dq 1

section .bss
rl_handle:         resq 1
rl_syms:           resq RLS_COUNT
rl_delim_buf:      resq 1
rl_begidx:         resq 1
rl_endidx:         resq 1
rl_py_startup:     resq 1
rl_py_pre_input:   resq 1
rl_py_completer:   resq 1
rl_py_display:     resq 1
rl_mutex:          resb 40          ; initialized recursive in readline_module_create
rl_hook_mutex:     resb 40          ; leaf mutex protecting rl_py_* slots

section .text

;; ============================================================================
;; Helpers: extract C string from str (or str subclass), or optional path
;; ============================================================================

;; rl_expect_str(rdi = Value) -> rax = C string ptr (borrowed), or 0 with TypeError
DEF_FUNC_LOCAL rl_expect_str
    V_TEST_PTR rdi, rax
    ja .res_bad
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .res_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .res_bad
.res_ok:
    lea rax, [rdi + PyStrObject.data]
    leave
    ret
.res_bad:
    SET_EXC exc_TypeError_type, "argument must be str"
    xor eax, eax
    leave
    ret
END_FUNC rl_expect_str

;; rl_expect_opt_path(rdi = Value, rsi = &owned_out) -> rax = cstr or 0 (None), -1 err
ROP_VAL   equ 8
ROP_OWN   equ 16
ROP_FRAME equ 16
DEF_FUNC_LOCAL rl_expect_opt_path, ROP_FRAME
    mov [rbp - ROP_VAL], rdi
    mov [rbp - ROP_OWN], rsi
    mov qword [rsi], 0
    test rdi, rdi
    jz .rop_null
    LOAD_NONE rax
    cmp rdi, rax
    je .rop_null
    V_TEST_PTR rdi, rax
    ja .rop_bad
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .rop_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .rop_str
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .rop_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .rop_bytes
    ; Try __fspath__()
    CSTRING rdi, "__fspath__"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - ROP_VAL]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .rop_chk_exc
    push rdi
    sub rsp, 8
    xor esi, esi
    xor edx, edx
    mov qword [gs:ThreadState.kw_names_pending], 0
    call obj_call_n             ; err: checked below after releasing method
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .rop_err
    mov rax, [rbp - ROP_OWN]
    mov [rax], rdi
    V_TEST_PTR rdi, rax
    ja .rop_bad
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .rop_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .rop_str
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .rop_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .rop_bytes
    jmp .rop_bad
.rop_chk_exc:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rop_err
.rop_bad:
    SET_EXC exc_TypeError_type, "expected str, bytes or os.PathLike object, or None"
.rop_err:
    mov rax, -1
    leave
    ret
.rop_str:
    lea rax, [rdi + PyStrObject.data]
    leave
    ret
.rop_bytes:
    lea rax, [rdi + PyBytesObject.data]
    leave
    ret
.rop_null:
    xor eax, eax
    leave
    ret
END_FUNC rl_expect_opt_path

;; rl_expect_cint(rdi = Value) -> rax = int64 in C int range, or 0 with pending exc
DEF_FUNC_LOCAL rl_expect_cint
    call obj_as_index
    ERR_M1 .reci_err
    movsxd rcx, eax
    cmp rax, rcx
    jne .reci_ovf
    leave
    ret
.reci_ovf:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C int"
.reci_err:
    xor eax, eax
    leave
    ret
END_FUNC rl_expect_cint

;; rl_get_hook_ref(rdi = &slot) -> rax = owned PyObject* or 0 (GIL must be held)
DEF_FUNC_LOCAL rl_get_hook_ref, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rdi, [rel rl_hook_mutex]
    call pthread_mutex_lock wrt ..plt
    mov rbx, [rbx]
    test rbx, rbx
    jz .rghr_unlock
    INCREF rbx
.rghr_unlock:
    lea rdi, [rel rl_hook_mutex]
    call pthread_mutex_unlock wrt ..plt
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC rl_get_hook_ref

;; rl_set_hook_slot(rdi = &slot, rsi = args, rdx = nargs) -> rax = None or 0
RSH_SLOT  equ 8
RSH_NEW   equ 16
RSH_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rl_set_hook_slot, RSH_FRAME
    push rbx
    push r12
    mov [rbp - RSH_SLOT], rdi
    cmp rdx, 1
    ja .rsh_arity
    test rdx, rdx
    jz .rsh_clear
    mov rax, [rsi]
    LOAD_NONE rcx
    cmp rax, rcx
    je .rsh_clear
    ; Check callable (type has tp_call or is a type/callable)
    V_TEST_PTR rax, rcx
    ja .rsh_not_call
    mov rcx, [rax + PyObject.ob_type]
    cmp qword [rcx + PyTypeObject.tp_call], 0
    je .rsh_not_call
    INCREF rax
    jmp .rsh_store
.rsh_clear:
    xor eax, eax
.rsh_store:
    mov [rbp - RSH_NEW], rax
    lea rdi, [rel rl_hook_mutex]
    call pthread_mutex_lock wrt ..plt
    mov rcx, [rbp - RSH_SLOT]
    mov r12, [rcx]
    mov rax, [rbp - RSH_NEW]
    mov [rcx], rax
    lea rdi, [rel rl_hook_mutex]
    call pthread_mutex_unlock wrt ..plt
    test r12, r12
    jz .rsh_ret
    mov rdi, r12
    call obj_decref
.rsh_ret:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.rsh_not_call:
    SET_EXC exc_TypeError_type, "set_hook() argument must be callable or None"
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.rsh_arity:
    SET_EXC exc_TypeError_type, "function takes at most 1 argument"
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_set_hook_slot

;; rl_clear_exc() -> clears any pending ThreadState.current_exception
DEF_FUNC_LOCAL rl_clear_exc
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .rce_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.rce_done:
    leave
    ret
END_FUNC rl_clear_exc

;; ============================================================================
;; C callbacks invoked by GNU readline (called while GIL is released!)
;; ============================================================================

;; rl_invoke_py_hook(rdi = &slot) -> eax = 0
RIPH_FRAME equ 8                ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL rl_invoke_py_hook, RIPH_FRAME
    push rbx
    mov rbx, rdi
    call rt_attach_if_threaded
    mov rdi, rbx
    call rl_get_hook_ref
    mov rbx, rax
    test rbx, rbx
    jz .riph_rel
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    mov qword [gs:ThreadState.kw_names_pending], 0
    call obj_call_n             ; err: cleared below (C callback cannot propagate)
    ERR_NULL .riph_err
    DECREF_V rax, rcx
    jmp .riph_drop_hook
.riph_err:
    call rl_clear_exc
.riph_drop_hook:
    mov rdi, rbx
    call obj_decref
.riph_rel:
    call rt_detach_if_threaded
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC rl_invoke_py_hook

;; rl_cb_startup() -> eax = 0
DEF_FUNC_LOCAL rl_cb_startup
    lea rdi, [rel rl_py_startup]
    call rl_invoke_py_hook
    leave
    ret
END_FUNC rl_cb_startup

;; rl_cb_pre_input() -> eax = 0
DEF_FUNC_LOCAL rl_cb_pre_input
    lea rdi, [rel rl_py_pre_input]
    call rl_invoke_py_hook
    leave
    ret
END_FUNC rl_cb_pre_input

;; rl_cb_on_completion(rdi = const char *text, esi = int state) -> rax = malloc'd char* or NULL
;; Called synchronously from rl_completion_matches inside rl_cb_flex_complete (GIL already held).
ROC_TEXT  equ 8
ROC_STATE equ 16
ROC_ARG0  equ 32            ; args[0] = text str (lower addr)
ROC_ARG1  equ 24            ; args[1] = state int (higher addr)
ROC_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL rl_cb_on_completion, ROC_FRAME
    push rbx
    push r12
    mov [rbp - ROC_TEXT], rdi
    movsxd rax, esi
    mov [rbp - ROC_STATE], rax
    lea rdi, [rel rl_py_completer]
    call rl_get_hook_ref
    mov rbx, rax
    test rbx, rbx
    jz .roc_null

    ; Tell GNU readline not to fall back to filename completion
    mov rax, [rel rl_syms + RLS_ATTEMPT_OVER*8]
    mov dword [rax], 1

    mov rdi, [rbp - ROC_TEXT]
    call str_from_cstr_heap
    mov [rbp - ROC_ARG0], rax
    mov rcx, [rbp - ROC_STATE]
    V_PACK_I64 rcx, rdx
    mov [rbp - ROC_ARG1], rcx

    mov rdi, rbx
    lea rsi, [rbp - ROC_ARG0]
    mov edx, 2
    mov qword [gs:ThreadState.kw_names_pending], 0
    call obj_call_n             ; err: cleared below
    mov r12, rax
    mov rdi, [rbp - ROC_ARG0]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    test r12, r12
    jz .roc_clear_err
    LOAD_NONE rcx
    cmp r12, rcx
    je .roc_drop_null
    V_TEST_PTR r12, rax
    ja .roc_drop_null
    mov rax, [r12 + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .roc_dup
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .roc_drop_null
.roc_dup:
    lea rdi, [r12 + PyStrObject.data]
    call strdup wrt ..plt
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rax
    pop r12
    pop rbx
    leave
    ret
.roc_clear_err:
    call rl_clear_exc
    jmp .roc_null
.roc_drop_null:
    DECREF_V r12, rcx
.roc_null:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_cb_on_completion

;; rl_cb_flex_complete(rdi = const char *text, esi = int start, edx = int end) -> char **
RFC_TEXT  equ 8
RFC_START equ 16
RFC_END   equ 24
RFC_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rl_cb_flex_complete, RFC_FRAME
    mov [rbp - RFC_TEXT], rdi
    movsxd rax, esi
    mov [rbp - RFC_START], rax
    movsxd rax, edx
    mov [rbp - RFC_END], rax

    call rt_attach_if_threaded
    mov rax, [rel rl_syms + RLS_APPEND_CHAR*8]
    mov dword [rax], 0
    mov rax, [rel rl_syms + RLS_SUPPRESS_APPEND*8]
    mov dword [rax], 0

    ; Convert byte offsets [start, end) in rl_line_buffer to UTF-8 char offsets.
    mov rax, [rel rl_syms + RLS_LINE_BUFFER*8]
    mov rsi, [rax]
    mov r8, [rbp - RFC_START]
    mov r9, [rbp - RFC_END]
    xor ecx, ecx                ; byte idx
    xor r10d, r10d              ; char start
    xor r11d, r11d              ; char end
    test rsi, rsi
    jz .rfc_store_idx
.rfc_cnt_start:
    cmp rcx, r8
    jge .rfc_have_start
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .rfc_have_start
    and al, 0xC0
    cmp al, 0x80
    je .rfc_cs_next
    inc r10
.rfc_cs_next:
    inc rcx
    jmp .rfc_cnt_start
.rfc_have_start:
    mov r11, r10                ; char end starts at char start
.rfc_cnt_end:
    cmp rcx, r9
    jge .rfc_store_idx
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .rfc_store_idx
    and al, 0xC0
    cmp al, 0x80
    je .rfc_ce_next
    inc r11
.rfc_ce_next:
    inc rcx
    jmp .rfc_cnt_end
.rfc_store_idx:
    mov [rel rl_begidx], r10
    mov [rel rl_endidx], r11

    mov rdi, [rbp - RFC_TEXT]
    lea rsi, [rel rl_cb_on_completion]
    mov rax, [rel rl_syms + RLS_COMP_MATCHES*8]
    call rax
    push rax
    sub rsp, 8
    call rt_detach_if_threaded
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC rl_cb_flex_complete

;; rl_cb_display_matches(rdi = char **matches, esi = int num_matches, edx = int max_len) -> void
RDM_MATCHES equ 8
RDM_NUM     equ 16
RDM_MAX     equ 24
RDM_ARG2    equ 32          ; args[2] = max_len (highest)
RDM_ARG1    equ 40          ; args[1] = matches list
RDM_ARG0    equ 48          ; args[0] = substitution str (lowest)
RDM_FRAME   equ 48          ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL rl_cb_display_matches, RDM_FRAME
    push rbx
    push r12
    mov [rbp - RDM_MATCHES], rdi
    movsxd rax, esi
    mov [rbp - RDM_NUM], rax
    movsxd rax, edx
    mov [rbp - RDM_MAX], rax
    call rt_attach_if_threaded
    lea rdi, [rel rl_py_display]
    call rl_get_hook_ref
    mov rbx, rax
    test rbx, rbx
    jz .rdm_rel
    mov rdi, [rbp - RDM_NUM]
    call list_new
    mov [rbp - RDM_ARG1], rax
    xor r12d, r12d
.rdm_loop:
    cmp r12, [rbp - RDM_NUM]
    jge .rdm_call
    mov rcx, [rbp - RDM_MATCHES]
    mov rdi, [rcx + r12*8 + 8]  ; matches[i + 1]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - RDM_ARG1]
    mov rsi, rax
    call list_append            ; err: fresh list is never being sorted
    add rsp, 8
    pop rdi
    call obj_decref
    inc r12
    jmp .rdm_loop
.rdm_call:
    mov rcx, [rbp - RDM_MATCHES]
    mov rdi, [rcx]              ; matches[0] = substitution
    call str_from_cstr_heap
    mov [rbp - RDM_ARG0], rax
    mov rax, [rbp - RDM_MAX]
    V_PACK_I64 rax, rcx
    mov [rbp - RDM_ARG2], rax

    mov rdi, rbx
    lea rsi, [rbp - RDM_ARG0]
    mov edx, 3
    mov qword [gs:ThreadState.kw_names_pending], 0
    call obj_call_n             ; err: cleared below
    ERR_NULL .rdm_err
    DECREF_V rax, rcx
    jmp .rdm_cleanup
.rdm_err:
    call rl_clear_exc
.rdm_cleanup:
    mov rdi, [rbp - RDM_ARG0]
    call obj_decref
    mov rdi, [rbp - RDM_ARG1]
    call obj_decref
    mov rdi, rbx
    call obj_decref
.rdm_rel:
    call rt_detach_if_threaded
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_cb_display_matches

;; rl_stream_fileno(rdi = stream) -> rax = fd (>=0) or -1 (no exception left)
RSF_METH  equ 8
RSF_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL rl_stream_fileno, RSF_FRAME
    push rbx
    mov rbx, rdi
    CSTRING rdi, "fileno"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below
    mov [rbp - RSF_METH], rax
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, [rbp - RSF_METH]
    test rdi, rdi
    jz .rsf_fail
    xor esi, esi
    xor edx, edx
    mov qword [gs:ThreadState.kw_names_pending], 0
    call obj_call_n             ; err: cleared below
    push rax
    sub rsp, 8
    mov rdi, [rbp - RSF_METH]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .rsf_fail
    push rdi
    sub rsp, 8
    call obj_as_index           ; err: checked & cleared below
    mov rbx, rax
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rsf_fail
    mov rax, rbx
    pop rbx
    leave
    ret
.rsf_fail:
    call rl_clear_exc
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC rl_stream_fileno

;; rl_try_input(rdi = stdin, rsi = stdout, rdx = prompt or 0)
;;   -> rax = PyStrObject* (owned), 1 = not a tty (caller falls back), 0 = error
RTI_STDIN  equ 8
RTI_STDOUT equ 16
RTI_PROMPT equ 24
RTI_METH   equ 32
RTI_FRAME  equ 32               ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL rl_try_input, RTI_FRAME
    push rbx
    push r12
    mov [rbp - RTI_STDIN], rdi
    mov [rbp - RTI_STDOUT], rsi
    mov [rbp - RTI_PROMPT], rdx

    call rl_stream_fileno       ; err: returns -1 with no exception -> .rti_fallback
    test rax, rax
    jnz .rti_fallback           ; must be fd 0
    mov rdi, [rbp - RTI_STDOUT]
    call rl_stream_fileno       ; err: returns -1 with no exception -> .rti_fallback
    cmp rax, 1
    jne .rti_fallback           ; must be fd 1

    xor edi, edi
    call fileobj_fd_isatty
    test eax, eax
    jz .rti_fallback
    mov edi, 1
    call fileobj_fd_isatty
    test eax, eax
    jz .rti_fallback

    ; Flush stdout before invoking readline
    call fileobj_flush_std
    CSTRING rdi, "flush"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - RTI_STDOUT]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below if absent
    mov [rbp - RTI_METH], rax
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, [rbp - RTI_METH]
    test rdi, rdi
    jz .rti_flush_done
    xor esi, esi
    xor edx, edx
    mov qword [gs:ThreadState.kw_names_pending], 0
    call obj_call_n             ; err: checked below
    mov rbx, rax
    mov rdi, [rbp - RTI_METH]
    DECREF_V rdi, rcx
    test rbx, rbx
    jz .rti_fail
    DECREF_V rbx, rcx
.rti_flush_done:
    call rl_clear_exc

    ; Prepare prompt C string
    lea r12, [rel rl_empty_cstr]
    mov rax, [rbp - RTI_PROMPT]
    test rax, rax
    jz .rti_have_prompt
    lea r12, [rax + PyStrObject.data]
.rti_have_prompt:
    ; Release GIL and serialize GNU readline calls across threads
    call rt_detach_if_threaded
    lea rdi, [rel rl_mutex]
    call pthread_mutex_lock wrt ..plt

    mov rax, [rel rl_syms + RLS_INSTREAM*8]
    mov rcx, [rel stdin]
    mov [rax], rcx
    mov rax, [rel rl_syms + RLS_OUTSTREAM*8]
    mov rcx, [rel stdout]
    mov [rax], rcx

    mov rdi, r12
    mov rax, [rel rl_syms + RLS_READLINE*8]
    call rax
    mov rbx, rax                ; malloc'd char* or NULL

    ; Auto-history while mutex is still held
    test rbx, rbx
    jz .rti_unlock
    cmp qword [rel rl_auto_history], 0
    je .rti_unlock
    cmp byte [rbx], 0
    je .rti_unlock
    mov rax, [rel rl_syms + RLS_HIST_LENGTH*8]
    mov ecx, [rax]
    test ecx, ecx
    jle .rti_add_hist
    mov rax, [rel rl_syms + RLS_HIST_BASE*8]
    add ecx, [rax]
    dec ecx
    mov edi, ecx
    mov rax, [rel rl_syms + RLS_HISTORY_GET*8]
    call rax
    test rax, rax
    jz .rti_add_hist
    mov rdi, [rax]
    test rdi, rdi
    jz .rti_add_hist
    mov rsi, rbx
    call ap_strcmp
    test eax, eax
    jz .rti_unlock              ; duplicate of last entry
.rti_add_hist:
    mov rdi, rbx
    mov rax, [rel rl_syms + RLS_ADD_HISTORY*8]
    call rax
.rti_unlock:
    lea rdi, [rel rl_mutex]
    call pthread_mutex_unlock wrt ..plt
    call rt_attach_if_threaded

    test rbx, rbx
    jz .rti_eof
    mov rdi, rbx
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    call free wrt ..plt
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.rti_eof:
    SET_EXC exc_EOFError_type, "EOF when reading a line"
.rti_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.rti_fallback:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
END_FUNC rl_try_input

;; ============================================================================
;; Python-callable readline module functions
;; ============================================================================

;; rl_parse_and_bind_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_parse_and_bind_fn
    cmp rsi, 1
    jne .rpab_arity
    mov rdi, [rdi]
    call rl_expect_str
    ERR_NULL .rpab_fail
    mov rdi, rax
    call strdup wrt ..plt
    test rax, rax
    jz .rpab_done
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rax, [rel rl_syms + RLS_PARSE_AND_BIND*8]
    call rax
    add rsp, 8
    pop rdi
    call free wrt ..plt
.rpab_done:
    RET_NONE
    leave
    ret
.rpab_arity:
    SET_EXC exc_TypeError_type, "parse_and_bind() takes exactly 1 argument"
.rpab_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_parse_and_bind_fn

;; rl_get_line_buffer_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_line_buffer_fn
    test rsi, rsi
    jne .rglb_arity
    mov rax, [rel rl_syms + RLS_LINE_BUFFER*8]
    mov rdi, [rax]
    test rdi, rdi
    jnz .rglb_str
    lea rdi, [rel rl_empty_cstr]
.rglb_str:
    call str_from_cstr_heap
    leave
    ret
.rglb_arity:
    SET_EXC exc_TypeError_type, "get_line_buffer() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_get_line_buffer_fn

;; rl_insert_text_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_insert_text_fn
    cmp rsi, 1
    jne .rit_arity
    mov rdi, [rdi]
    call rl_expect_str
    ERR_NULL .rit_fail
    mov rdi, rax
    mov rax, [rel rl_syms + RLS_INSERT_TEXT*8]
    call rax
    RET_NONE
    leave
    ret
.rit_arity:
    SET_EXC exc_TypeError_type, "insert_text() takes exactly 1 argument"
.rit_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_insert_text_fn

;; rl_redisplay_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_redisplay_fn
    test rsi, rsi
    jne .rrd_arity
    mov rax, [rel rl_syms + RLS_REDISPLAY*8]
    call rax
    RET_NONE
    leave
    ret
.rrd_arity:
    SET_EXC exc_TypeError_type, "redisplay() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_redisplay_fn

;; rl_read_init_file_fn(args, nargs) -> Value
RRIF_OWN   equ 8
RRIF_FRAME equ 16
DEF_FUNC_LOCAL rl_read_init_file_fn, RRIF_FRAME
    mov qword [rbp - RRIF_OWN], 0
    cmp rsi, 1
    ja .rrif_arity
    xor eax, eax
    test rsi, rsi
    jz .rrif_call
    mov rdi, [rdi]
    lea rsi, [rbp - RRIF_OWN]
    call rl_expect_opt_path
    cmp rax, -1
    je .rrif_fail
.rrif_call:
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rax, [rel rl_syms + RLS_READ_INIT_FILE*8]
    call rax
    mov ecx, eax
    add rsp, 8
    pop rsi                     ; filename cstr or 0
    test ecx, ecx
    jnz .rrif_oserr
    lea rdi, [rel rl_var_bpaste]
    lea rsi, [rel rl_val_off]
    mov rax, [rel rl_syms + RLS_VARIABLE_BIND*8]
    call rax
    mov rdi, [rbp - RRIF_OWN]
    XDECREF_V rdi, rcx
    RET_NONE
    leave
    ret
.rrif_oserr:
    mov edi, ecx
    call set_oserror
    jmp .rrif_fail
.rrif_arity:
    SET_EXC exc_TypeError_type, "read_init_file() takes at most 1 argument"
.rrif_fail:
    mov rdi, [rbp - RRIF_OWN]
    XDECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
END_FUNC rl_read_init_file_fn

;; rl_read_history_file_fn(args, nargs) -> Value
RRHF_OWN   equ 8
RRHF_FRAME equ 16
DEF_FUNC_LOCAL rl_read_history_file_fn, RRHF_FRAME
    mov qword [rbp - RRHF_OWN], 0
    cmp rsi, 1
    ja .rrhf_arity
    xor eax, eax
    test rsi, rsi
    jz .rrhf_call
    mov rdi, [rdi]
    lea rsi, [rbp - RRHF_OWN]
    call rl_expect_opt_path
    cmp rax, -1
    je .rrhf_fail
.rrhf_call:
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rax, [rel rl_syms + RLS_READ_HISTORY*8]
    call rax
    mov ecx, eax
    add rsp, 8
    pop rsi
    test ecx, ecx
    jnz .rrhf_oserr
    mov rdi, [rbp - RRHF_OWN]
    XDECREF_V rdi, rcx
    RET_NONE
    leave
    ret
.rrhf_oserr:
    mov edi, ecx
    call set_oserror
    jmp .rrhf_fail
.rrhf_arity:
    SET_EXC exc_TypeError_type, "read_history_file() takes at most 1 argument"
.rrhf_fail:
    mov rdi, [rbp - RRHF_OWN]
    XDECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
END_FUNC rl_read_history_file_fn

;; rl_write_history_file_fn(args, nargs) -> Value
RWHF_OWN   equ 8
RWHF_PATH  equ 16
RWHF_FRAME equ 16
DEF_FUNC_LOCAL rl_write_history_file_fn, RWHF_FRAME
    mov qword [rbp - RWHF_OWN], 0
    cmp rsi, 1
    ja .rwhf_arity
    xor eax, eax
    test rsi, rsi
    jz .rwhf_call
    mov rdi, [rdi]
    lea rsi, [rbp - RWHF_OWN]
    call rl_expect_opt_path
    cmp rax, -1
    je .rwhf_fail
.rwhf_call:
    mov [rbp - RWHF_PATH], rax
    mov rdi, rax
    mov rax, [rel rl_syms + RLS_WRITE_HISTORY*8]
    call rax
    test eax, eax
    jnz .rwhf_oserr
    mov rsi, [rel rl_history_length]
    test rsi, rsi
    js .rwhf_ok
    mov rdi, [rbp - RWHF_PATH]
    mov rax, [rel rl_syms + RLS_HIST_TRUNCATE*8]
    call rax
    test eax, eax
    jnz .rwhf_oserr
.rwhf_ok:
    mov rdi, [rbp - RWHF_OWN]
    XDECREF_V rdi, rcx
    RET_NONE
    leave
    ret
.rwhf_oserr:
    mov edi, eax
    mov rsi, [rbp - RWHF_PATH]
    call set_oserror
    jmp .rwhf_fail
.rwhf_arity:
    SET_EXC exc_TypeError_type, "write_history_file() takes at most 1 argument"
.rwhf_fail:
    mov rdi, [rbp - RWHF_OWN]
    XDECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
END_FUNC rl_write_history_file_fn

;; rl_append_history_file_fn(args, nargs) -> Value
RAHF_OWN   equ 8
RAHF_PATH  equ 16
RAHF_NELT  equ 24
RAHF_ARGS  equ 32
RAHF_NARGS equ 40
RAHF_FRAME equ 48
DEF_FUNC_LOCAL rl_append_history_file_fn, RAHF_FRAME
    mov [rbp - RAHF_ARGS], rdi
    mov [rbp - RAHF_NARGS], rsi
    mov qword [rbp - RAHF_OWN], 0
    mov qword [rbp - RAHF_PATH], 0
    cmp rsi, 1
    jb .rahf_arity
    cmp rsi, 2
    ja .rahf_arity
    mov rdi, [rdi]
    call rl_expect_cint
    ERR_PENDING .rahf_fail
    test rax, rax
    js .rahf_neg
    mov [rbp - RAHF_NELT], rax
    cmp qword [rbp - RAHF_NARGS], 2
    jb .rahf_call
    mov rax, [rbp - RAHF_ARGS]
    mov rdi, [rax + ARG1]
    lea rsi, [rbp - RAHF_OWN]
    call rl_expect_opt_path
    cmp rax, -1
    je .rahf_fail
    mov [rbp - RAHF_PATH], rax
.rahf_call:
    mov edi, [rbp - RAHF_NELT]
    mov rsi, [rbp - RAHF_PATH]
    mov rax, [rel rl_syms + RLS_APPEND_HISTORY*8]
    call rax
    test eax, eax
    jnz .rahf_oserr
    mov rsi, [rel rl_history_length]
    test rsi, rsi
    js .rahf_ok
    mov rdi, [rbp - RAHF_PATH]
    mov rax, [rel rl_syms + RLS_HIST_TRUNCATE*8]
    call rax
    test eax, eax
    jnz .rahf_oserr
.rahf_ok:
    mov rdi, [rbp - RAHF_OWN]
    XDECREF_V rdi, rcx
    RET_NONE
    leave
    ret
.rahf_oserr:
    mov edi, eax
    mov rsi, [rbp - RAHF_PATH]
    call set_oserror
    jmp .rahf_fail
.rahf_neg:
    SET_EXC exc_ValueError_type, "nelements must be positive"
    jmp .rahf_fail
.rahf_arity:
    SET_EXC exc_TypeError_type, "append_history_file() takes 1 or 2 arguments"
.rahf_fail:
    mov rdi, [rbp - RAHF_OWN]
    XDECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
END_FUNC rl_append_history_file_fn

;; rl_get_history_length_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_history_length_fn
    test rsi, rsi
    jne .rghl_arity
    mov rdi, [rel rl_history_length]
    call val_from_i64
    leave
    ret
.rghl_arity:
    SET_EXC exc_TypeError_type, "get_history_length() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_get_history_length_fn

;; rl_set_history_length_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_set_history_length_fn
    cmp rsi, 1
    jne .rshl_arity
    mov rdi, [rdi]
    call rl_expect_cint
    ERR_PENDING .rshl_fail
    mov [rel rl_history_length], rax
    RET_NONE
    leave
    ret
.rshl_arity:
    SET_EXC exc_TypeError_type, "set_history_length() takes exactly 1 argument"
.rshl_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_set_history_length_fn

;; rl_clear_history_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_clear_history_fn
    test rsi, rsi
    jne .rch_arity
    mov rax, [rel rl_syms + RLS_CLEAR_HISTORY*8]
    call rax
    RET_NONE
    leave
    ret
.rch_arity:
    SET_EXC exc_TypeError_type, "clear_history() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_clear_history_fn

;; rl_get_current_history_length_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_current_history_length_fn
    test rsi, rsi
    jne .rgchl_arity
    mov rax, [rel rl_syms + RLS_HIST_LENGTH*8]
    movsxd rdi, dword [rax]
    call val_from_i64
    leave
    ret
.rgchl_arity:
    SET_EXC exc_TypeError_type, "get_current_history_length() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_get_current_history_length_fn

;; rl_get_history_item_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_history_item_fn
    cmp rsi, 1
    jne .rghi_arity
    mov rdi, [rdi]
    call rl_expect_cint
    ERR_PENDING .rghi_fail
    mov edi, eax
    mov rax, [rel rl_syms + RLS_HISTORY_GET*8]
    call rax
    test rax, rax
    jz .rghi_none
    mov rdi, [rax]
    test rdi, rdi
    jz .rghi_none
    call str_from_cstr_heap
    leave
    ret
.rghi_none:
    RET_NONE
    leave
    ret
.rghi_arity:
    SET_EXC exc_TypeError_type, "get_history_item() takes exactly 1 argument"
.rghi_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_get_history_item_fn

;; rl_remove_history_item_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_remove_history_item_fn
    cmp rsi, 1
    jne .rrhi_arity
    mov rdi, [rdi]
    call rl_expect_cint
    ERR_PENDING .rrhi_fail
    test rax, rax
    js .rrhi_neg
    mov edi, eax
    mov rax, [rel rl_syms + RLS_REMOVE_HISTORY*8]
    call rax
    test rax, rax
    jz .rrhi_missing
    mov rdi, rax
    mov rax, [rel rl_syms + RLS_FREE_HIST_ENTRY*8]
    call rax
    RET_NONE
    leave
    ret
.rrhi_neg:
    SET_EXC exc_ValueError_type, "History index cannot be negative"
    jmp .rrhi_fail
.rrhi_missing:
    SET_EXC exc_ValueError_type, "No history item at position"
    jmp .rrhi_fail
.rrhi_arity:
    SET_EXC exc_TypeError_type, "remove_history_item() takes exactly 1 argument"
.rrhi_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_remove_history_item_fn

;; rl_replace_history_item_fn(args, nargs) -> Value
RRPL_POS   equ 8
RRPL_ARGS  equ 16
RRPL_FRAME equ 16
DEF_FUNC_LOCAL rl_replace_history_item_fn, RRPL_FRAME
    cmp rsi, 2
    jne .rrpl_arity
    mov [rbp - RRPL_ARGS], rdi
    mov rdi, [rdi]
    call rl_expect_cint
    ERR_PENDING .rrpl_fail
    test rax, rax
    js .rrpl_neg
    mov [rbp - RRPL_POS], rax
    mov rax, [rbp - RRPL_ARGS]
    mov rdi, [rax + ARG1]
    call rl_expect_str
    ERR_NULL .rrpl_fail
    mov edi, [rbp - RRPL_POS]
    mov rsi, rax
    xor edx, edx
    mov rax, [rel rl_syms + RLS_REPLACE_HISTORY*8]
    call rax
    test rax, rax
    jz .rrpl_missing
    mov rdi, rax
    mov rax, [rel rl_syms + RLS_FREE_HIST_ENTRY*8]
    call rax
    RET_NONE
    leave
    ret
.rrpl_neg:
    SET_EXC exc_ValueError_type, "History index cannot be negative"
    jmp .rrpl_fail
.rrpl_missing:
    SET_EXC exc_ValueError_type, "No history item at position"
    jmp .rrpl_fail
.rrpl_arity:
    SET_EXC exc_TypeError_type, "replace_history_item() takes exactly 2 arguments"
.rrpl_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_replace_history_item_fn

;; rl_add_history_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_add_history_fn
    cmp rsi, 1
    jne .rah_arity
    mov rdi, [rdi]
    call rl_expect_str
    ERR_NULL .rah_fail
    mov rdi, rax
    mov rax, [rel rl_syms + RLS_ADD_HISTORY*8]
    call rax
    RET_NONE
    leave
    ret
.rah_arity:
    SET_EXC exc_TypeError_type, "add_history() takes exactly 1 argument"
.rah_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_add_history_fn

;; rl_set_auto_history_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_set_auto_history_fn
    cmp rsi, 1
    jne .rsah_arity
    mov rdi, [rdi]
    call obj_is_true
    ERR_M1 .rsah_fail
    mov [rel rl_auto_history], rax
    RET_NONE
    leave
    ret
.rsah_arity:
    SET_EXC exc_TypeError_type, "set_auto_history() takes exactly 1 argument"
.rsah_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_set_auto_history_fn

;; rl_set_startup_hook_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_set_startup_hook_fn
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel rl_py_startup]
    call rl_set_hook_slot
    leave
    ret
END_FUNC rl_set_startup_hook_fn

;; rl_set_pre_input_hook_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_set_pre_input_hook_fn
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel rl_py_pre_input]
    call rl_set_hook_slot
    leave
    ret
END_FUNC rl_set_pre_input_hook_fn

;; rl_set_completer_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_set_completer_fn
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel rl_py_completer]
    call rl_set_hook_slot
    leave
    ret
END_FUNC rl_set_completer_fn

;; rl_get_completer_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_completer_fn
    test rsi, rsi
    jne .rgc_arity
    lea rdi, [rel rl_py_completer]
    call rl_get_hook_ref
    test rax, rax
    jz .rgc_none
    leave
    ret
.rgc_none:
    RET_NONE
    leave
    ret
.rgc_arity:
    SET_EXC exc_TypeError_type, "get_completer() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_get_completer_fn

;; rl_get_completion_type_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_completion_type_fn
    test rsi, rsi
    jne .rgct_arity
    mov rax, [rel rl_syms + RLS_COMP_TYPE*8]
    movsxd rdi, dword [rax]
    call val_from_i64
    leave
    ret
.rgct_arity:
    SET_EXC exc_TypeError_type, "get_completion_type() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_get_completion_type_fn

;; rl_get_begidx_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_begidx_fn
    test rsi, rsi
    jne .rgbi_arity
    mov rdi, [rel rl_begidx]
    call val_from_i64
    leave
    ret
.rgbi_arity:
    SET_EXC exc_TypeError_type, "get_begidx() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_get_begidx_fn

;; rl_get_endidx_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_endidx_fn
    test rsi, rsi
    jne .rgei_arity
    mov rdi, [rel rl_endidx]
    call val_from_i64
    leave
    ret
.rgei_arity:
    SET_EXC exc_TypeError_type, "get_endidx() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_get_endidx_fn

;; rl_set_completer_delims_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_set_completer_delims_fn, 8    ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    cmp rsi, 1
    jne .rscd_arity
    mov rdi, [rdi]
    call rl_expect_str
    ERR_NULL .rscd_fail
    mov rdi, rax
    call strdup wrt ..plt
    test rax, rax
    jz .rscd_done
    mov rbx, rax
    call rt_detach_if_threaded
    lea rdi, [rel rl_mutex]
    call pthread_mutex_lock wrt ..plt
    mov rdi, [rel rl_delim_buf]
    mov [rel rl_delim_buf], rbx
    mov rcx, [rel rl_syms + RLS_WORD_BREAK*8]
    mov [rcx], rbx
    test rdi, rdi
    jz .rscd_no_old
    call free wrt ..plt
.rscd_no_old:
    lea rdi, [rel rl_mutex]
    call pthread_mutex_unlock wrt ..plt
    call rt_attach_if_threaded
.rscd_done:
    RET_NONE
    pop rbx
    leave
    ret
.rscd_arity:
    SET_EXC exc_TypeError_type, "set_completer_delims() takes exactly 1 argument"
.rscd_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC rl_set_completer_delims_fn

;; rl_get_completer_delims_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_get_completer_delims_fn
    test rsi, rsi
    jne .rgcd_arity
    mov rax, [rel rl_syms + RLS_WORD_BREAK*8]
    mov rdi, [rax]
    test rdi, rdi
    jnz .rgcd_str
    lea rdi, [rel rl_empty_cstr]
.rgcd_str:
    call str_from_cstr_heap
    leave
    ret
.rgcd_arity:
    SET_EXC exc_TypeError_type, "get_completer_delims() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC rl_get_completer_delims_fn

;; rl_set_completion_display_matches_hook_fn(args, nargs) -> Value
DEF_FUNC_LOCAL rl_set_completion_display_matches_hook_fn
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel rl_py_display]
    call rl_set_hook_slot
    ERR_NULL .rscdm_fail
    mov rcx, [rel rl_syms + RLS_DISP_HOOK*8]
    cmp qword [rel rl_py_display], 0
    je .rscdm_clear
    lea rdx, [rel rl_cb_display_matches]
    mov [rcx], rdx
    leave
    ret
.rscdm_clear:
    mov qword [rcx], 0
    leave
    ret
.rscdm_fail:
    xor eax, eax
    leave
    ret
END_FUNC rl_set_completion_display_matches_hook_fn

;; ============================================================================
;; Module initialization: readline_module_create() -> PyModuleObject* or 0
;; Fails: 0
;; ============================================================================
RLM_LOCALE equ 8
RLM_ATTR   equ 24               ; pthread_mutexattr_t (4 bytes; 16 bytes reserved)
RLM_FRAME  equ 32               ; + 2 pushes = 48, 16-aligned
global readline_module_create
DEF_FUNC readline_module_create, RLM_FRAME
    push rbx
    push r12
    mov qword [rbp - RLM_LOCALE], 0

    cmp qword [rel rl_handle], 0
    jne .rlm_loaded
    ; Initialize rl_mutex as PTHREAD_MUTEX_RECURSIVE (1) so callbacks invoked
    ; inside readline() can safely call set_completer_delims without deadlocking.
    lea rdi, [rbp - RLM_ATTR]
    call pthread_mutexattr_init wrt ..plt
    lea rdi, [rbp - RLM_ATTR]
    mov esi, 1                  ; PTHREAD_MUTEX_RECURSIVE
    call pthread_mutexattr_settype wrt ..plt
    lea rdi, [rel rl_mutex]
    lea rsi, [rbp - RLM_ATTR]
    call pthread_mutex_init wrt ..plt
    lea rdi, [rbp - RLM_ATTR]
    call pthread_mutexattr_destroy wrt ..plt
    lea rdi, [rel rl_so_name8]
    mov esi, RTLD_LAZY
    call dlopen wrt ..plt
    test rax, rax
    jnz .rlm_opened
    lea rdi, [rel rl_so_name]
    mov esi, RTLD_LAZY
    call dlopen wrt ..plt
    test rax, rax
    jz .rlm_not_found
.rlm_opened:
    mov [rel rl_handle], rax

    ; Resolve all RLS_COUNT symbols from libreadline
    lea rbx, [rel rl_sym_names]
    xor r12d, r12d
.rlm_sym_loop:
    cmp r12d, RLS_COUNT
    jge .rlm_setup
    mov rdi, [rel rl_handle]
    mov rsi, rbx
    call dlsym wrt ..plt
    test rax, rax
    jz .rlm_bad_sym
    lea rcx, [rel rl_syms]
    mov [rcx + r12*8], rax
    ; Advance rbx past NUL terminator
.rlm_next_name:
    mov al, [rbx]
    inc rbx
    test al, al
    jnz .rlm_next_name
    inc r12d
    jmp .rlm_sym_loop

.rlm_setup:
    ; Save LC_CTYPE around rl_initialize() (GNU readline overrides it).
    mov edi, LC_CTYPE
    xor esi, esi
    call setlocale wrt ..plt
    test rax, rax
    jz .rlm_no_locale
    mov rdi, rax
    call strdup wrt ..plt
    mov [rbp - RLM_LOCALE], rax
.rlm_no_locale:
    mov rax, [rel rl_syms + RLS_RL_NAME*8]
    lea rcx, [rel rl_app_name]
    mov [rax], rcx

    mov rax, [rel rl_syms + RLS_USING_HISTORY*8]
    call rax

    mov edi, 9                  ; '\t'
    mov rsi, [rel rl_syms + RLS_INSERT*8]
    mov rax, [rel rl_syms + RLS_BIND_KEY*8]
    call rax

    mov edi, 9                  ; ESC-TAB -> rl_complete
    mov rsi, [rel rl_syms + RLS_COMPLETE*8]
    mov rdx, [rel rl_syms + RLS_EMACS_META*8]
    mov rax, [rel rl_syms + RLS_BIND_KEY_IN_MAP*8]
    call rax

    mov edi, 27                 ; ESC-ESC -> rl_complete
    mov rsi, [rel rl_syms + RLS_COMPLETE*8]
    mov rdx, [rel rl_syms + RLS_EMACS_META*8]
    mov rax, [rel rl_syms + RLS_BIND_KEY_IN_MAP*8]
    call rax

    mov rax, [rel rl_syms + RLS_STARTUP_HOOK*8]
    lea rcx, [rel rl_cb_startup]
    mov [rax], rcx
    mov rax, [rel rl_syms + RLS_PRE_INPUT_HOOK*8]
    lea rcx, [rel rl_cb_pre_input]
    mov [rax], rcx
    mov rax, [rel rl_syms + RLS_ATTEMPT_COMP*8]
    lea rcx, [rel rl_cb_flex_complete]
    mov [rax], rcx

    lea rdi, [rel rl_def_delims]
    call strdup wrt ..plt
    mov [rel rl_delim_buf], rax
    mov rcx, [rel rl_syms + RLS_WORD_BREAK*8]
    mov [rcx], rax

    ; Avoid emitting "\x1b[1034h" when stdout is not a tty (issue #19884).
    mov edi, 1
    call fileobj_fd_isatty
    test eax, eax
    jnz .rlm_init_rl
    lea rdi, [rel rl_var_meta]
    lea rsi, [rel rl_val_off]
    mov rax, [rel rl_syms + RLS_VARIABLE_BIND*8]
    call rax
.rlm_init_rl:
    mov rax, [rel rl_syms + RLS_INITIALIZE*8]
    call rax
    lea rdi, [rel rl_var_bpaste]
    lea rsi, [rel rl_val_off]
    mov rax, [rel rl_syms + RLS_VARIABLE_BIND*8]
    call rax

    mov rdi, [rbp - RLM_LOCALE]
    test rdi, rdi
    jz .rlm_loaded
    mov rsi, rdi
    mov edi, LC_CTYPE
    call setlocale wrt ..plt
    mov rdi, [rbp - RLM_LOCALE]
    call free wrt ..plt

.rlm_loaded:
    lea rax, [rel rl_try_input]
    mov [rel rl_input_hook_fn], rax

    call dict_new
    mov rbx, rax                ; module dict

%macro RL_ADD_FUNC 4
    lea rdi, [rel %1]
    CSTRING rsi, %2
    mov edx, %3
    mov ecx, %4
    call builtin_func_new_checked
    push rax
    sub rsp, 8
    CSTRING rdi, %2
    call str_from_cstr_heap
    mov [rsp], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rsp + 8]
    call dict_set_str
    mov rdi, [rsp]
    call obj_decref
    mov rdi, [rsp + 8]
    add rsp, 16
    call obj_decref
%endmacro

    RL_ADD_FUNC rl_parse_and_bind_fn, "parse_and_bind", 1, 1
    RL_ADD_FUNC rl_get_line_buffer_fn, "get_line_buffer", 0, 0
    RL_ADD_FUNC rl_insert_text_fn, "insert_text", 1, 1
    RL_ADD_FUNC rl_redisplay_fn, "redisplay", 0, 0
    RL_ADD_FUNC rl_read_init_file_fn, "read_init_file", 0, 1
    RL_ADD_FUNC rl_read_history_file_fn, "read_history_file", 0, 1
    RL_ADD_FUNC rl_write_history_file_fn, "write_history_file", 0, 1
    RL_ADD_FUNC rl_append_history_file_fn, "append_history_file", 1, 2
    RL_ADD_FUNC rl_get_history_length_fn, "get_history_length", 0, 0
    RL_ADD_FUNC rl_set_history_length_fn, "set_history_length", 1, 1
    RL_ADD_FUNC rl_clear_history_fn, "clear_history", 0, 0
    RL_ADD_FUNC rl_get_current_history_length_fn, "get_current_history_length", 0, 0
    RL_ADD_FUNC rl_get_history_item_fn, "get_history_item", 1, 1
    RL_ADD_FUNC rl_remove_history_item_fn, "remove_history_item", 1, 1
    RL_ADD_FUNC rl_replace_history_item_fn, "replace_history_item", 2, 2
    RL_ADD_FUNC rl_add_history_fn, "add_history", 1, 1
    RL_ADD_FUNC rl_set_auto_history_fn, "set_auto_history", 1, 1
    RL_ADD_FUNC rl_set_startup_hook_fn, "set_startup_hook", 0, 1
    RL_ADD_FUNC rl_set_pre_input_hook_fn, "set_pre_input_hook", 0, 1
    RL_ADD_FUNC rl_set_completer_fn, "set_completer", 0, 1
    RL_ADD_FUNC rl_get_completer_fn, "get_completer", 0, 0
    RL_ADD_FUNC rl_get_completion_type_fn, "get_completion_type", 0, 0
    RL_ADD_FUNC rl_get_begidx_fn, "get_begidx", 0, 0
    RL_ADD_FUNC rl_get_endidx_fn, "get_endidx", 0, 0
    RL_ADD_FUNC rl_set_completer_delims_fn, "set_completer_delims", 1, 1
    RL_ADD_FUNC rl_get_completer_delims_fn, "get_completer_delims", 0, 0
    RL_ADD_FUNC rl_set_completion_display_matches_hook_fn, "set_completion_display_matches_hook", 0, 1

    ; _READLINE_VERSION and _READLINE_RUNTIME_VERSION
    mov rax, [rel rl_syms + RLS_VERSION*8]
    movsxd rdi, dword [rax]
    call val_from_i64
    mov r12, rax
    CSTRING rdi, "_READLINE_VERSION"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref

    CSTRING rdi, "_READLINE_RUNTIME_VERSION"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref
    DECREF_V r12, rcx

    ; _READLINE_LIBRARY_VERSION
    mov rax, [rel rl_syms + RLS_LIB_VERSION*8]
    mov rdi, [rax]
    test rdi, rdi
    jnz .rlm_have_lver
    lea rdi, [rel rl_empty_cstr]
.rlm_have_lver:
    call str_from_cstr_heap
    mov r12, rax
    CSTRING rdi, "_READLINE_LIBRARY_VERSION"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, r12
    call obj_decref

    ; Create module first, then set __doc__ (module_new initializes __doc__ = None).
    lea rdi, [rel rl_mod_name]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call module_new
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref

    lea rdi, [rel rl_mod_doc]
    call str_from_cstr_heap
    mov r12, rax
    CSTRING rdi, "__doc__"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, r12
    call obj_decref

    mov rdi, rbx
    call obj_decref
    add rsp, 8
    pop rax
    pop r12
    pop rbx
    leave
    ret

.rlm_not_found:
    SET_EXC exc_ModuleNotFoundError_type, "No module named 'readline'"
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.rlm_bad_sym:
    mov qword [rel rl_handle], 0
    SET_EXC exc_ImportError_type, "libreadline is missing a required symbol"
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC readline_module_create
