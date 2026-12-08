; modules/syshooks.asm - sys.displayhook, sys.excepthook, sys.unraisablehook
;
; Companion to modules/sysmod.asm.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern sys_module_obj
extern builtins_dict_global
extern dict_get_str
extern dict_set
extern obj_getattr_opt
extern obj_call_n
extern obj_repr
extern obj_decref
extern value_type
extern type_is_subtype
extern str_from_cstr_heap
extern str_type
extern builtin_print
extern exc_isinstance
extern exc_TypeError_type
extern exc_RuntimeError_type
extern exc_BaseException_type
extern exc_UnicodeEncodeError_type
extern set_exception
extern traceback_type
extern traceback_print
extern traceback_unraisable_default_msg
extern tb_write_cstr

section .rodata
seh_not_exc_msg:
    db "TypeError: print_exception(): Exception expected for value, ", 0
seh_not_exc_end: db " found", 10, 0
sm_underscore:   db "_", 0

section .text

;; ============================================================================
;; sys_displayhook_func(args, nargs) -> Value: None
;; Fails: 0
;; ============================================================================
SDH_VAL   equ 8
SDH_REPR  equ 16
SDH_KW    equ 24
SDH_ENC   equ 32
SDH_TMP   equ 40
SDH_ARGS  equ 56            ; 2 qwords at -56, -48
SDH_FRAME equ 64            ; + 0 pushes = 64, 16-aligned
DEF_FUNC sys_displayhook_func, SDH_FRAME
    cmp rsi, 1
    jne .sdh_args
    mov rdi, [rdi]
    mov [rbp - SDH_VAL], rdi
    LOAD_NONE rax
    cmp rdi, rax
    je .sdh_none

    ; Verify sys.stdout is present and not None (CPython raises RuntimeError).
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .sdh_lost_stdout
    CSTRING rdi, "stdout"
    call str_from_cstr_heap
    mov [rbp - SDH_TMP], rax
    mov rdi, [rel sys_module_obj]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get_str
    mov rdx, rax
    mov rdi, [rbp - SDH_TMP]
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rdx
    test rdx, rdx
    jz .sdh_lost_stdout
    LOAD_NONE rcx
    cmp rdx, rcx
    je .sdh_lost_stdout_drop
    mov rdi, rdx
    DECREF_V rdi, rcx

    mov rdi, [rbp - SDH_VAL]
    call obj_repr               ; err: 0 checked below
    ERR_NULL .sdh_failed
    mov [rbp - SDH_REPR], rax

    ; Save/restore kw_names_pending across builtin_print.
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - SDH_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    lea rdi, [rbp - SDH_REPR]
    mov esi, 1
    call builtin_print          ; err: tested below, once the frame is tidy
    mov rcx, [rbp - SDH_KW]
    mov [gs:ThreadState.kw_names_pending], rcx

    test rax, rax
    jnz .sdh_printed

    ; If printing failed with UnicodeEncodeError, re-encode with
    ; backslashreplace using sys.stdout.encoding and retry.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .sdh_fail_repr
    lea rsi, [rel exc_UnicodeEncodeError_type]
    call exc_isinstance         ; err: static exception type never raises
    test eax, eax
    jz .sdh_fail_repr
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

    ; Fetch sys.stdout.encoding (fallback "ascii")
    mov qword [rbp - SDH_ENC], 0
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .sdh_enc_fallback
    CSTRING rdi, "stdout"
    call str_from_cstr_heap
    mov [rbp - SDH_TMP], rax
    mov rdi, [rel sys_module_obj]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get_str
    mov rdx, rax
    mov rdi, [rbp - SDH_TMP]
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rdx
    test rdx, rdx
    jz .sdh_enc_fallback
    mov [rbp - SDH_TMP], rdx
    CSTRING rdi, "encoding"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - SDH_TMP]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below
    mov [rbp - SDH_ENC], rax
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, [rbp - SDH_TMP]
    DECREF_V rdi, rcx
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .sdh_chk_enc
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.sdh_chk_enc:
    mov rax, [rbp - SDH_ENC]
    test rax, rax
    jz .sdh_enc_fallback
    V_TEST_PTR rax, rcx
    ja .sdh_enc_drop
    lea rcx, [rel str_type]
    cmp [rax + PyObject.ob_type], rcx
    je .sdh_have_enc
.sdh_enc_drop:
    mov rdi, rax
    DECREF_V rdi, rcx
.sdh_enc_fallback:
    CSTRING rdi, "ascii"
    call str_from_cstr_heap
    mov [rbp - SDH_ENC], rax
.sdh_have_enc:
    ; bytes = text.encode(encoding, 'backslashreplace')
    CSTRING rdi, "encode"
    call str_from_cstr_heap
    mov [rbp - SDH_TMP], rax
    mov rdi, [rbp - SDH_REPR]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below
    push rax
    sub rsp, 8
    mov rdi, [rbp - SDH_TMP]
    call obj_decref
    add rsp, 8
    pop rdi                     ; bound encode method
    test rdi, rdi
    jz .sdh_fail_enc
    mov [rbp - SDH_TMP], rdi
    mov rax, [rbp - SDH_ENC]
    mov [rbp - SDH_ARGS], rax
    CSTRING rdi, "backslashreplace"
    call str_from_cstr_heap
    mov [rbp - SDH_ARGS + 8], rax
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - SDH_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, [rbp - SDH_TMP]
    lea rsi, [rbp - SDH_ARGS]
    mov edx, 2
    call obj_call_n             ; err: tested below after cleanup
    mov rcx, [rbp - SDH_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    push rax
    sub rsp, 8
    mov rdi, [rbp - SDH_ARGS + 8]
    call obj_decref
    mov rdi, [rbp - SDH_TMP]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax                     ; encoded bytes or 0
    test rax, rax
    jz .sdh_fail_enc
    ; escaped_str = bytes.decode(encoding, 'strict')
    mov [rbp - SDH_TMP], rax
    CSTRING rdi, "decode"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - SDH_TMP]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call obj_decref
    mov rdi, [rbp - SDH_TMP]
    call obj_decref
    add rsp, 8
    pop rdi                     ; bound decode method
    test rdi, rdi
    jz .sdh_fail_enc
    mov [rbp - SDH_TMP], rdi
    mov rax, [rbp - SDH_ENC]
    mov [rbp - SDH_ARGS], rax
    CSTRING rdi, "strict"
    call str_from_cstr_heap
    mov [rbp - SDH_ARGS + 8], rax
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - SDH_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, [rbp - SDH_TMP]
    lea rsi, [rbp - SDH_ARGS]
    mov edx, 2
    call obj_call_n             ; err: tested below after cleanup
    mov rcx, [rbp - SDH_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    push rax
    sub rsp, 8
    mov rdi, [rbp - SDH_ARGS + 8]
    call obj_decref
    mov rdi, [rbp - SDH_TMP]
    DECREF_V rdi, rcx
    mov rdi, [rbp - SDH_ENC]
    call obj_decref
    add rsp, 8
    pop rax                     ; escaped str or 0
    test rax, rax
    jz .sdh_fail_repr
    ; Replace SDH_REPR with escaped str and retry builtin_print
    mov rdi, [rbp - SDH_REPR]
    mov [rbp - SDH_REPR], rax
    call obj_decref
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - SDH_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    lea rdi, [rbp - SDH_REPR]
    mov esi, 1
    call builtin_print          ; err: tested below after kw restore
    mov rcx, [rbp - SDH_KW]
    mov [gs:ThreadState.kw_names_pending], rcx
    test rax, rax
    jz .sdh_fail_repr

.sdh_printed:
    mov rdi, [rbp - SDH_REPR]
    call obj_decref

    ; builtins._ = value
    lea rdi, [rel sm_underscore]
    call str_from_cstr_heap
    push rax
    push rax                    ; pad
    mov rdi, [rel builtins_dict_global]
    mov rsi, rax
    mov rdx, [rbp - SDH_VAL]
    call dict_set               ; err: tested once the name is released
    mov [rbp - SDH_VAL], rax
    pop rdi
    pop rdi
    call obj_decref
    cmp qword [rbp - SDH_VAL], 0
    jne .sdh_failed

.sdh_none:
    RET_NONE
    leave
    ret

.sdh_lost_stdout_drop:
    mov rdi, rdx
    call obj_decref
.sdh_lost_stdout:
    SET_EXC exc_RuntimeError_type, "lost sys.stdout"
    jmp .sdh_failed
.sdh_fail_enc:
    mov rdi, [rbp - SDH_ENC]
    call obj_decref
.sdh_fail_repr:
    mov rdi, [rbp - SDH_REPR]
    call obj_decref
.sdh_failed:
    leave
    RET_NULL
    ret

.sdh_args:
    SET_EXC exc_TypeError_type, "displayhook() takes exactly one argument"
    leave
    ret
END_FUNC sys_displayhook_func

;; ============================================================================
;; sys_excepthook_func(rdi = args, rsi = nargs) -> rax = a Value
;; Fails: 0
;; ============================================================================
SEH_EXC    equ 8
SEH_TB     equ 16
SEH_PRIOR  equ 24
SEH_SINK   equ 32
SEH_NAME   equ 40
SEH_TYPE   equ 48
SEH_FRAME  equ 64               ; + 0 pushes = 64, 16-aligned
DEF_FUNC sys_excepthook_func, SEH_FRAME
    cmp rsi, 3
    jl .seh_args
    mov rax, [rdi + ARG1]          ; args[1], the exception
    mov [rbp - SEH_EXC], rax
    mov rax, [rdi + ARG2]         ; args[2], the traceback
    mov [rbp - SEH_TB], rax

    ; Fetch sys.stderr first so both normal reports and the non-exception
    ; TypeError diagnostic honor redirected sys.stderr (or sys.stderr = None).
    mov qword [rbp - SEH_SINK], 0
    cmp qword [rel sys_module_obj], 0
    je .seh_check_exc
    CSTRING rdi, "stderr"
    call str_from_cstr_heap
    mov [rbp - SEH_NAME], rax
    mov rdi, [rel sys_module_obj]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below; absent/error falls back to fd 2
    mov [rbp - SEH_SINK], rax
    mov rdi, [rbp - SEH_NAME]
    call obj_decref
    mov rax, [rbp - SEH_SINK]
    test rax, rax
    jz .seh_clear_sink_err
    LOAD_NONE rcx
    cmp rax, rcx
    je .seh_stderr_none
    jmp .seh_check_exc

.seh_clear_sink_err:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .seh_check_exc
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.seh_check_exc:
    mov rdi, [rbp - SEH_EXC]
    call value_type
    test rax, rax
    jz .seh_bad
    mov [rbp - SEH_TYPE], rax   ; save type for .seh_not_exc
    mov rdi, rax
    lea rsi, [rel exc_BaseException_type]
    call type_is_subtype
    test eax, eax
    jz .seh_not_exc

    ; Attach traceback if exception has none (CPython _PyErr_Display, bpo-18776).
    mov rax, [rbp - SEH_EXC]
    cmp qword [rax + PyExceptionObject.exc_tb], 0
    jne .seh_native
    mov rcx, [rbp - SEH_TB]
    V_TEST_PTR rcx, rdx
    ja .seh_native
    lea rdx, [rel traceback_type]
    cmp [rcx + PyObject.ob_type], rdx
    jne .seh_native
    INCREF rcx
    mov [rax + PyExceptionObject.exc_tb], rcx

.seh_native:
    mov rax, [gs:ThreadState.tb_output_sink]
    mov [rbp - SEH_PRIOR], rax
    mov rax, [rbp - SEH_SINK]
    mov [gs:ThreadState.tb_output_sink], rax
    mov rdi, [rbp - SEH_EXC]
    call traceback_print
    mov rax, [rbp - SEH_PRIOR]
    mov [gs:ThreadState.tb_output_sink], rax
    mov rdi, [rbp - SEH_SINK]
    XDECREF_V rdi, rcx
    LOAD_NONE rax
    leave
    ret

.seh_stderr_none:
    mov rdi, [rbp - SEH_SINK]
    call obj_decref
    LOAD_NONE rax
    leave
    ret

.seh_not_exc:
    mov rax, [gs:ThreadState.tb_output_sink]
    mov [rbp - SEH_PRIOR], rax
    mov rax, [rbp - SEH_SINK]
    mov [gs:ThreadState.tb_output_sink], rax
    lea rdi, [rel seh_not_exc_msg]
    call tb_write_cstr
    mov rdi, [rbp - SEH_TYPE]
    mov rdi, [rdi + PyTypeObject.tp_name]
    call tb_write_cstr
    lea rdi, [rel seh_not_exc_end]
    call tb_write_cstr
    mov rax, [rbp - SEH_PRIOR]
    mov [gs:ThreadState.tb_output_sink], rax
    mov rdi, [rbp - SEH_SINK]
    XDECREF_V rdi, rcx
    LOAD_NONE rax
    leave
    ret
.seh_bad:
    mov rdi, [rbp - SEH_SINK]
    XDECREF_V rdi, rcx
    SET_EXC exc_TypeError_type, "excepthook(): Exception expected for value"
    leave
    ret
.seh_args:
    SET_EXC exc_TypeError_type, "excepthook() takes exactly 3 arguments"
    leave
    ret
END_FUNC sys_excepthook_func

;; ============================================================================
;; sys_unraisablehook_func(rdi = args, rsi = nargs) -> rax = None Value
;; ============================================================================
UNH_EXC   equ 8
UNH_KEY   equ 16
UNH_ARG   equ 24
UNH_OBJ   equ 32
UNH_MSG   equ 40
UNH_S1    equ 56            ; spill slots, by nesting depth
UNH_FRAME equ 64            ; 48 + 8 slots + 8 pad, + 0 pushes = 64, 16-aligned
DEF_FUNC sys_unraisablehook_func, UNH_FRAME
    NO_KEYWORDS_RET "unraisablehook() takes no keyword arguments", .suh_fail
    mov qword [rbp - UNH_OBJ], 0
    cmp rsi, 1
    jne .suh_arity
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .suh_bad_type
    extern unraisable_args_type
    lea rax, [rel unraisable_args_type]
    cmp [rdi + PyObject.ob_type], rax
    jne .suh_bad_type
    mov [rbp - UNH_EXC], rdi
    mov [rbp - UNH_ARG], rdi

    CSTRING rdi, "object"
    call str_from_cstr_heap
    mov [rbp - UNH_KEY], rax
    mov rdi, [rbp - UNH_ARG]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below
    mov [rbp - UNH_S1], rax
    mov rdi, [rbp - UNH_KEY]
    call obj_decref
    mov rax, [rbp - UNH_S1]
    test rax, rax
    jz .suh_no_object
    V_TEST_PTR rax, rcx
    ja .suh_drop_object
    mov [rbp - UNH_OBJ], rax
    jmp .suh_no_object
.suh_drop_object:
    mov rdi, rax
    XDECREF_V rdi, rcx
.suh_no_object:

    CSTRING rdi, "exc_value"
    call str_from_cstr_heap
    mov [rbp - UNH_KEY], rax
    mov rdi, [rbp - UNH_EXC]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below
    mov [rbp - UNH_EXC], rax
    mov rdi, [rbp - UNH_KEY]
    call obj_decref
    mov rax, [rbp - UNH_EXC]
    test rax, rax
    jz .suh_done
    V_TEST_PTR rax, rcx
    ja .suh_drop
    CSTRING rdi, "err_msg"
    call str_from_cstr_heap
    mov [rbp - UNH_KEY], rax
    mov rdi, [rbp - UNH_ARG]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below
    mov [rbp - UNH_MSG], rax
    mov rdi, [rbp - UNH_KEY]
    call obj_decref
    xor edx, edx
    mov rax, [rbp - UNH_MSG]
    test rax, rax
    jz .suh_report
    V_TEST_PTR rax, rcx
    ja .suh_report
    lea rcx, [rel str_type]
    cmp [rax + PyObject.ob_type], rcx
    cmove rdx, rax
.suh_report:
    mov rdi, [rbp - UNH_EXC]
    mov rsi, [rbp - UNH_OBJ]
    call traceback_unraisable_default_msg
    mov rdi, [rbp - UNH_MSG]
    XDECREF_V rdi, rcx
.suh_drop:
    mov rdi, [rbp - UNH_EXC]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - UNH_OBJ]
    test rdi, rdi
    jz .suh_done
    call obj_decref
.suh_done:
    LOAD_NONE rax
    leave
    ret
.suh_arity:
    SET_EXC exc_TypeError_type, "unraisablehook() takes exactly one argument"
    jmp .suh_fail
.suh_bad_type:
    SET_EXC exc_TypeError_type, "sys.unraisablehook argument type must be UnraisableHookArgs"
.suh_fail:
    RET_NULL
    leave
    ret
END_FUNC sys_unraisablehook_func
