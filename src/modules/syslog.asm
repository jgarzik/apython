; syslog.asm - native `syslog` module over libc <syslog.h>.
;
; Implements CPython 3.12's `syslog` extension:
;   - openlog(ident=..., logoption=0, facility=LOG_USER)
;   - syslog([priority,] message)
;   - closelog()
;   - setlogmask(maskpri)
;   - LOG_MASK(pri), LOG_UPTO(pri)
;   - LOG_* priority, option, and facility constants

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"


extern ap_strcmp
extern ap_strlen
extern audit_emit_cstr0
extern audit_emit_cstr1
extern audit_emit_cstr2
extern audit_emit_cstr3
extern builtin_func_new_checked
extern builtin_func_new_kw
extern dict_get_str
extern dict_new
extern dict_set_str
extern exc_TypeError_type
extern exc_UnicodeEncodeError_type
extern exc_ValueError_type
extern exc_install
extern list_type
extern module_new
extern obj_as_index
extern obj_call_n
extern obj_decref
extern set_exception
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern sys_module_obj

; --- libc <syslog.h> ---
extern closelog
extern openlog
extern setlogmask
extern syslog

; Linux <sys/syslog.h> constants
SYSLOG_LOG_EMERG    equ 0
SYSLOG_LOG_ALERT    equ 1
SYSLOG_LOG_CRIT     equ 2
SYSLOG_LOG_ERR      equ 3
SYSLOG_LOG_WARNING  equ 4
SYSLOG_LOG_NOTICE   equ 5
SYSLOG_LOG_INFO     equ 6
SYSLOG_LOG_DEBUG    equ 7

SYSLOG_LOG_PID      equ 1
SYSLOG_LOG_CONS     equ 2
SYSLOG_LOG_ODELAY   equ 4
SYSLOG_LOG_NDELAY   equ 8
SYSLOG_LOG_NOWAIT   equ 16
SYSLOG_LOG_PERROR   equ 32

SYSLOG_LOG_KERN     equ 0
SYSLOG_LOG_USER     equ 8
SYSLOG_LOG_MAIL     equ 16
SYSLOG_LOG_DAEMON   equ 24
SYSLOG_LOG_AUTH     equ 32
SYSLOG_LOG_SYSLOG   equ 40
SYSLOG_LOG_LPR      equ 48
SYSLOG_LOG_NEWS     equ 56
SYSLOG_LOG_UUCP     equ 64
SYSLOG_LOG_CRON     equ 72
SYSLOG_LOG_AUTHPRIV equ 80
SYSLOG_LOG_LOCAL0   equ 128
SYSLOG_LOG_LOCAL1   equ 136
SYSLOG_LOG_LOCAL2   equ 144
SYSLOG_LOG_LOCAL3   equ 152
SYSLOG_LOG_LOCAL4   equ 160
SYSLOG_LOG_LOCAL5   equ 168
SYSLOG_LOG_LOCAL6   equ 176
SYSLOG_LOG_LOCAL7   equ 184


section .bss
alignb 64
syslog_lock:      resd 1
alignb 4
syslog_is_open:   resd 1
alignb 8
syslog_ident_obj: resq 1                ; owned PyStrObject* kept alive for libc openlog(3)

section .text

;; ============================================================================
;; syslog_check_utf8(rdi = PyStrObject*) -> rax = 0 ok, -1 UnicodeEncodeError
;; Rejects lone surrogates (WTF-8 0xED 0xA0..0xBF xx) matching PyUnicode_AsUTF8.
;; Fails: -1
;; ============================================================================
SCU_ARGS  equ 40                        ; 5 Values at [rbp-40 .. rbp-8]
SCU_FRAME equ 48                        ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL syslog_check_utf8, SCU_FRAME
    push rbx
    push r12
    mov rbx, rdi
    lea rsi, [rdi + PyStrObject.data]
    mov rcx, [rdi + PyStrObject.ob_size]
    xor edx, edx                        ; byte offset
    xor r12d, r12d                      ; codepoint index
.scan:
    cmp rdx, rcx
    jae .ok
    movzx eax, byte [rsi + rdx]
    cmp eax, 0x80
    jb .adv1
    cmp eax, 0xE0
    jb .adv2
    cmp eax, 0xF0
    jae .adv4
    ; 3-byte UTF-8/WTF-8: check 0xED 0xA0..0xBF
    cmp eax, 0xED
    jne .adv3
    lea r8, [rdx + 2]
    cmp r8, rcx
    jae .adv3
    movzx eax, byte [rsi + rdx + 1]
    cmp eax, 0xA0
    jb .adv3
    cmp eax, 0xBF
    jbe .surrogate
.adv3:
    add rdx, 3
    inc r12
    jmp .scan
.adv4:
    add rdx, 4
    inc r12
    jmp .scan
.adv2:
    add rdx, 2
    inc r12
    jmp .scan
.adv1:
    inc rdx
    inc r12
    jmp .scan
.ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.surrogate:
    lea rdi, [rel sl_s_utf8]
    call str_from_cstr_heap
    mov [rbp - SCU_ARGS], rax
    mov [rbp - SCU_ARGS + 8], rbx
    mov rdi, r12
    call val_from_i64
    mov [rbp - SCU_ARGS + 16], rax
    lea rdi, [r12 + 1]
    call val_from_i64
    mov [rbp - SCU_ARGS + 24], rax
    lea rdi, [rel sl_s_surrogates]
    call str_from_cstr_heap
    mov [rbp - SCU_ARGS + 32], rax

    lea rdi, [rel exc_UnicodeEncodeError_type]
    lea rsi, [rbp - SCU_ARGS]
    mov edx, 5
    call obj_call_n                     ; err: checked below after releasing temp args
    mov rbx, rax
    mov rdi, [rbp - SCU_ARGS]
    call obj_decref
    mov rdi, [rbp - SCU_ARGS + 16]
    DECREF_V rdi, rcx
    mov rdi, [rbp - SCU_ARGS + 24]
    DECREF_V rdi, rcx
    mov rdi, [rbp - SCU_ARGS + 32]
    call obj_decref
    test rbx, rbx
    jz .err_ret
    mov rdi, rbx
    call exc_install
.err_ret:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC syslog_check_utf8

;; ============================================================================
;; syslog_get_argv() -> rax = owned PyStrObject* (basename of sys.argv[0]) or 0
;; Swallows lookup misses, returning 0 so openlog(NULL, ...) lets libc decide.
;; ============================================================================
SGA_KEY   equ 8
SGA_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL syslog_get_argv, SGA_FRAME
    push rbx
    push r12
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .none
    mov rbx, [rax + PyModuleObject.mod_dict]
    test rbx, rbx
    jz .none

    lea rdi, [rel sl_s_argv]
    call str_from_cstr_heap
    test rax, rax
    jz .none
    mov [rbp - SGA_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    call dict_get_str
    mov r12, rax
    mov rdi, [rbp - SGA_KEY]
    call obj_decref
    test r12, r12
    jz .none
    V_TEST_PTR r12, rax
    ja .none
    IS_OBJ_TYPE r12, list_type
    jne .none
    cmp qword [r12 + PyListObject.ob_size], 0
    jle .none
    mov rax, [r12 + PyListObject.ob_item]
    mov rbx, [rax]                      ; sys.argv[0]
    V_TEST_PTR rbx, rax
    ja .none
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .none
.is_str:
    mov rcx, [rbx + PyStrObject.ob_size]
    test rcx, rcx
    jle .none
    ; Find last '/' in sys.argv[0]
    lea rsi, [rbx + PyStrObject.data]
    mov rdx, rcx
.find_slash:
    dec rdx
    cmp byte [rsi + rdx], '/'
    je .found_slash
    test rdx, rdx
    jnz .find_slash
    ; No slash: keep sys.argv[0]
    INCREF rbx
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.found_slash:
    inc rdx
    lea rdi, [rsi + rdx]
    mov rsi, rcx
    sub rsi, rdx
    call str_new_heap
    pop r12
    pop rbx
    leave
    ret
.none:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC syslog_get_argv

;; ============================================================================
;; syslog_do_openlog(rdi = owned PyStrObject* or 0, rsi = logopt_i64,
;;                   rdx = facility_i64) -> rax = 0 ok, -1 error
;; Takes ownership of rdi in all paths (decrefs on error).
;; Fails: -1
;; ============================================================================
SDO_IDENT equ 8
SDO_OPT   equ 16
SDO_FAC   equ 24
SDO_VOPT  equ 32
SDO_VFAC  equ 40
SDO_FRAME equ 48                        ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL syslog_do_openlog, SDO_FRAME
    push rbx
    push r12
    mov [rbp - SDO_IDENT], rdi
    mov [rbp - SDO_OPT], rsi
    mov [rbp - SDO_FAC], rdx

    test rdi, rdi
    jz .utf8_ok
    call syslog_check_utf8
    ERR_M1 .fail_ident
.utf8_ok:
    ; Emit audit("syslog.openlog", ident_or_None, logopt, facility)
    mov rdi, [rbp - SDO_OPT]
    call val_from_i64
    mov [rbp - SDO_VOPT], rax
    mov rdi, [rbp - SDO_FAC]
    call val_from_i64
    mov [rbp - SDO_VFAC], rax

    lea rdi, [rel sl_ev_openlog]
    mov rsi, [rbp - SDO_IDENT]
    test rsi, rsi
    jnz .have_audit_ident
    LOAD_NONE rsi
.have_audit_ident:
    mov rdx, [rbp - SDO_VOPT]
    mov rcx, [rbp - SDO_VFAC]
    call audit_emit_cstr3               ; err: checked below after releasing boxed ints
    mov r12, rax

    mov rdi, [rbp - SDO_VOPT]
    DECREF_V rdi, rcx
    mov rdi, [rbp - SDO_VFAC]
    DECREF_V rdi, rcx
    test r12, r12
    js .fail_ident

    mov r12, [rbp - SDO_IDENT]
    xor ebx, ebx                        ; ident_cstr = NULL
    test r12, r12
    jz .do_call
    lea rbx, [r12 + PyStrObject.data]
.do_call:
    RT_LOCK_GATED syslog_lock
    mov rdi, rbx
    mov esi, dword [rbp - SDO_OPT]
    mov edx, dword [rbp - SDO_FAC]
    call openlog wrt ..plt
    mov dword [rel syslog_is_open], 1
    mov rbx, [rel syslog_ident_obj]
    mov [rel syslog_ident_obj], r12
    RT_UNLOCK_GATED syslog_lock

    test rbx, rbx
    jz .done_ok
    mov rdi, rbx
    call obj_decref
.done_ok:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.fail_ident:
    mov rdi, [rbp - SDO_IDENT]
    test rdi, rdi
    jz .ret_err
    call obj_decref
.ret_err:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC syslog_do_openlog

;; ============================================================================
;; syslog_openlog_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; syslog.openlog(ident=..., logoption=0, facility=LOG_USER)
;; ============================================================================
SOL_ARGS   equ 8
SOL_NARGS  equ 16
SOL_KWN    equ 24
SOL_NPOS   equ 32
SOL_HIDENT equ 40
SOL_IDENT  equ 48
SOL_HOPT   equ 56
SOL_OPT    equ 64
SOL_HFAC   equ 72
SOL_FAC    equ 80
SOL_FRAME  equ 80                       ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL syslog_openlog_fn, SOL_FRAME
    push rbx
    push r12
    mov [rbp - SOL_ARGS], rdi
    mov [rbp - SOL_NARGS], rsi
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - SOL_KWN], rax

    mov qword [rbp - SOL_HIDENT], 0
    mov qword [rbp - SOL_IDENT], 0
    mov qword [rbp - SOL_HOPT], 0
    mov qword [rbp - SOL_OPT], 0
    mov qword [rbp - SOL_HFAC], 0
    mov qword [rbp - SOL_FAC], SYSLOG_LOG_USER

    ; npos = nargs - nkw
    xor ecx, ecx
    test rax, rax
    jz .got_nkw
    mov rcx, [rax + PyTupleObject.ob_size]
.got_nkw:
    mov rdx, rsi
    sub rdx, rcx
    cmp rdx, 3
    jg .too_many_pos
    mov [rbp - SOL_NPOS], rdx

    ; Positional args 0..npos-1
    test rdx, rdx
    jz .parse_kw
    mov rax, [rdi]
    mov [rbp - SOL_IDENT], rax
    mov qword [rbp - SOL_HIDENT], 1
    cmp rdx, 2
    jl .parse_kw
    mov rax, [rdi + ARG1]
    mov [rbp - SOL_OPT], rax
    mov qword [rbp - SOL_HOPT], 1
    cmp rdx, 3
    jl .parse_kw
    mov rax, [rdi + ARG2]
    mov [rbp - SOL_FAC], rax
    mov qword [rbp - SOL_HFAC], 1

.parse_kw:
    mov rbx, [rbp - SOL_KWN]
    test rbx, rbx
    jz .args_done
    mov r12, [rbx + PyTupleObject.ob_size]
    test r12, r12
    jz .args_done
    xor ebx, ebx                        ; kw index
.kw_loop:
    cmp rbx, r12
    jge .args_done
    mov rax, [rbp - SOL_KWN]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax + rbx*8]              ; kw name PyStrObject*
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel sl_kw_ident]
    call ap_strcmp
    test eax, eax
    jz .kw_is_ident

    mov rax, [rbp - SOL_KWN]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax + rbx*8]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel sl_kw_logoption]
    call ap_strcmp
    test eax, eax
    jz .kw_is_opt

    mov rax, [rbp - SOL_KWN]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax + rbx*8]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel sl_kw_facility]
    call ap_strcmp
    test eax, eax
    jz .kw_is_fac
    jmp .bad_kw

.kw_is_ident:
    cmp qword [rbp - SOL_HIDENT], 0
    jne .dup_kw
    mov rax, [rbp - SOL_NPOS]
    add rax, rbx
    mov rcx, [rbp - SOL_ARGS]
    mov rax, [rcx + rax*8]
    mov [rbp - SOL_IDENT], rax
    mov qword [rbp - SOL_HIDENT], 1
    jmp .kw_next

.kw_is_opt:
    cmp qword [rbp - SOL_HOPT], 0
    jne .dup_kw
    mov rax, [rbp - SOL_NPOS]
    add rax, rbx
    mov rcx, [rbp - SOL_ARGS]
    mov rax, [rcx + rax*8]
    mov [rbp - SOL_OPT], rax
    mov qword [rbp - SOL_HOPT], 1
    jmp .kw_next

.kw_is_fac:
    cmp qword [rbp - SOL_HFAC], 0
    jne .dup_kw
    mov rax, [rbp - SOL_NPOS]
    add rax, rbx
    mov rcx, [rbp - SOL_ARGS]
    mov rax, [rcx + rax*8]
    mov [rbp - SOL_FAC], rax
    mov qword [rbp - SOL_HFAC], 1

.kw_next:
    inc rbx
    jmp .kw_loop

.args_done:
    ; Convert logoption if supplied
    xor ebx, ebx
    cmp qword [rbp - SOL_HOPT], 0
    je .opt_ready
    mov rdi, [rbp - SOL_OPT]
    call obj_as_index                   ; err: checked via current_exception below (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rbx, rax
.opt_ready:
    mov [rbp - SOL_OPT], rbx

    ; Convert facility if supplied
    mov r12, SYSLOG_LOG_USER
    cmp qword [rbp - SOL_HFAC], 0
    je .fac_ready
    mov rdi, [rbp - SOL_FAC]
    call obj_as_index                   ; err: checked via current_exception below (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov r12, rax
.fac_ready:
    mov [rbp - SOL_FAC], r12

    ; Validate ident if supplied, else derive from sys.argv[0]
    cmp qword [rbp - SOL_HIDENT], 0
    je .default_ident
    mov rbx, [rbp - SOL_IDENT]
    V_TEST_PTR rbx, rax
    ja .bad_ident
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .ident_is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_ident
.ident_is_str:
    INCREF rbx
    jmp .call_do_open

.default_ident:
    call syslog_get_argv
    mov rbx, rax

.call_do_open:
    mov rdi, rbx
    mov rsi, [rbp - SOL_OPT]
    mov rdx, [rbp - SOL_FAC]
    call syslog_do_openlog
    ERR_M1 .fail

    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.too_many_pos:
    FAIL exc_TypeError_type, "openlog() takes at most 3 positional arguments", .fail
.bad_kw:
    FAIL exc_TypeError_type, "openlog() got an unexpected keyword argument", .fail
.dup_kw:
    FAIL exc_TypeError_type, "openlog() got multiple values for argument", .fail
.bad_ident:
    FAIL exc_TypeError_type, "openlog() argument 'ident' must be str", .fail
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC syslog_openlog_fn

;; ============================================================================
;; syslog_syslog_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; syslog.syslog([priority,] message)
;; ============================================================================
SSL_PRI   equ 8
SSL_MSG   equ 16
SSL_VPRI  equ 24
SSL_FRAME equ 32                        ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL syslog_syslog_fn, SSL_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "syslog() takes no keyword arguments", .fail

    cmp rsi, 1
    je .one_arg
    cmp rsi, 2
    jne .bad_arity

    ; 2 args: priority, message
    mov rbx, [rdi + ARG1]
    mov [rbp - SSL_MSG], rbx
    mov rdi, [rdi]
    call obj_as_index                   ; err: checked via current_exception below (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov [rbp - SSL_PRI], rax
    jmp .check_msg

.one_arg:
    mov qword [rbp - SSL_PRI], SYSLOG_LOG_INFO
    mov rbx, [rdi]
    mov [rbp - SSL_MSG], rbx

.check_msg:
    mov rbx, [rbp - SSL_MSG]
    V_TEST_PTR rbx, rax
    ja .bad_msg
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_msg
.is_str:
    mov rdi, rbx
    call syslog_check_utf8
    ERR_M1 .fail

    ; Reject embedded NUL bytes (matches Clinic `message: str`)
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul

    ; Emit audit("syslog.syslog", priority, message)
    mov rdi, [rbp - SSL_PRI]
    call val_from_i64
    mov [rbp - SSL_VPRI], rax
    lea rdi, [rel sl_ev_syslog]
    mov rsi, rax
    mov rdx, rbx
    call audit_emit_cstr2               ; err: checked below after releasing boxed int
    mov r12, rax
    mov rdi, [rbp - SSL_VPRI]
    DECREF_V rdi, rcx
    test r12, r12
    js .fail

    ; Implicit openlog() if not yet open
    cmp dword [rel syslog_is_open], 0
    jne .already_open
    call syslog_get_argv
    mov rdi, rax
    xor esi, esi
    mov edx, SYSLOG_LOG_USER
    call syslog_do_openlog
    ERR_M1 .fail
.already_open:
    RT_LOCK_GATED syslog_lock
    mov edi, dword [rbp - SSL_PRI]
    lea rsi, [rel sl_fmt_s]
    lea rdx, [rbx + PyStrObject.data]
    xor eax, eax                        ; SysV ABI: 0 XMM args for variadic syslog()
    call syslog wrt ..plt
    RT_UNLOCK_GATED syslog_lock

    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.bad_arity:
    FAIL exc_TypeError_type, "syslog.syslog requires 1 to 2 arguments", .fail
.bad_msg:
    FAIL exc_TypeError_type, "syslog() argument must be str", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC syslog_syslog_fn

;; ============================================================================
;; syslog_closelog_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; syslog.closelog()
;; ============================================================================
DEF_FUNC_LOCAL syslog_closelog_fn, 8    ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "closelog() takes no keyword arguments", .fail

    lea rdi, [rel sl_ev_closelog]
    call audit_emit_cstr0
    ERR_M1 .fail

    xor ebx, ebx
    RT_LOCK_GATED syslog_lock
    cmp dword [rel syslog_is_open], 0
    je .unlock
    call closelog wrt ..plt
    mov dword [rel syslog_is_open], 0
    mov rbx, [rel syslog_ident_obj]
    mov qword [rel syslog_ident_obj], 0
.unlock:
    RT_UNLOCK_GATED syslog_lock

    test rbx, rbx
    jz .done
    mov rdi, rbx
    call obj_decref
.done:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC syslog_closelog_fn

;; ============================================================================
;; syslog_setlogmask_fn(rdi = args, rsi = nargs) -> rax = int Value or 0
;; syslog.setlogmask(maskpri, /)
;; ============================================================================
SLM_MASK  equ 8
SLM_VMASK equ 16
SLM_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL syslog_setlogmask_fn, SLM_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "setlogmask() takes no keyword arguments", .fail

    mov rdi, [rdi]
    call obj_as_index                   ; err: checked via current_exception below (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov [rbp - SLM_MASK], rax

    mov rdi, rax
    call val_from_i64
    mov [rbp - SLM_VMASK], rax
    lea rdi, [rel sl_ev_setlogmask]
    mov rsi, rax
    call audit_emit_cstr1               ; err: checked below after releasing boxed int
    mov r12, rax
    mov rdi, [rbp - SLM_VMASK]
    DECREF_V rdi, rcx
    test r12, r12
    js .fail

    mov edi, dword [rbp - SLM_MASK]
    call setlogmask wrt ..plt
    movsxd rdi, eax
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC syslog_setlogmask_fn

;; ============================================================================
;; syslog_log_mask_fn(rdi = args, rsi = nargs) -> rax = int Value or 0
;; syslog.LOG_MASK(pri, /)
;; ============================================================================
DEF_FUNC_LOCAL syslog_log_mask_fn, 0
    NO_KEYWORDS_RET "LOG_MASK() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call obj_as_index                   ; err: checked via current_exception below (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC syslog_log_mask_fn

;; ============================================================================
;; syslog_log_upto_fn(rdi = args, rsi = nargs) -> rax = int Value or 0
;; syslog.LOG_UPTO(pri, /)
;; ============================================================================
DEF_FUNC_LOCAL syslog_log_upto_fn, 0
    NO_KEYWORDS_RET "LOG_UPTO() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call obj_as_index                   ; err: checked via current_exception below (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    lea ecx, [eax + 1]
    mov eax, 1
    shl eax, cl
    dec eax
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC syslog_log_upto_fn

;; ============================================================================
;; syslog_module_create() -> rax = PyModuleObject* or 0
;; ============================================================================
SLMC_KEY   equ 8
SLMC_VAL   equ 16
SLMC_FRAME equ 16                       ; + 2 pushes = 32, 16-aligned
global syslog_module_create
DEF_FUNC syslog_module_create, SLMC_FRAME
    push rbx
    push r12

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; openlog(ident=..., logoption=0, facility=LOG_USER)
    lea rdi, [rel syslog_openlog_fn]
    lea rsi, [rel sl_n_openlog]
    call builtin_func_new_kw
    mov [rbp - SLMC_VAL], rax
    lea rdi, [rel sl_n_openlog]
    call str_from_cstr_heap
    mov [rbp - SLMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SLMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SLMC_KEY]
    call obj_decref
    mov rdi, [rbp - SLMC_VAL]
    call obj_decref

    ; syslog([priority,] message)
    lea rdi, [rel syslog_syslog_fn]
    lea rsi, [rel sl_n_syslog]
    mov edx, 1
    mov ecx, 2
    call builtin_func_new_checked
    mov [rbp - SLMC_VAL], rax
    lea rdi, [rel sl_n_syslog]
    call str_from_cstr_heap
    mov [rbp - SLMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SLMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SLMC_KEY]
    call obj_decref
    mov rdi, [rbp - SLMC_VAL]
    call obj_decref

    ; closelog()
    lea rdi, [rel syslog_closelog_fn]
    lea rsi, [rel sl_n_closelog]
    xor edx, edx
    xor ecx, ecx
    call builtin_func_new_checked
    mov [rbp - SLMC_VAL], rax
    lea rdi, [rel sl_n_closelog]
    call str_from_cstr_heap
    mov [rbp - SLMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SLMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SLMC_KEY]
    call obj_decref
    mov rdi, [rbp - SLMC_VAL]
    call obj_decref

    ; setlogmask(maskpri, /)
    lea rdi, [rel syslog_setlogmask_fn]
    lea rsi, [rel sl_n_setlogmask]
    mov edx, 1
    mov ecx, 1
    call builtin_func_new_checked
    mov [rbp - SLMC_VAL], rax
    lea rdi, [rel sl_n_setlogmask]
    call str_from_cstr_heap
    mov [rbp - SLMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SLMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SLMC_KEY]
    call obj_decref
    mov rdi, [rbp - SLMC_VAL]
    call obj_decref

    ; LOG_MASK(pri, /)
    lea rdi, [rel syslog_log_mask_fn]
    lea rsi, [rel sl_n_log_mask]
    mov edx, 1
    mov ecx, 1
    call builtin_func_new_checked
    mov [rbp - SLMC_VAL], rax
    lea rdi, [rel sl_n_log_mask]
    call str_from_cstr_heap
    mov [rbp - SLMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SLMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SLMC_KEY]
    call obj_decref
    mov rdi, [rbp - SLMC_VAL]
    call obj_decref

    ; LOG_UPTO(pri, /)
    lea rdi, [rel syslog_log_upto_fn]
    lea rsi, [rel sl_n_log_upto]
    mov edx, 1
    mov ecx, 1
    call builtin_func_new_checked
    mov [rbp - SLMC_VAL], rax
    lea rdi, [rel sl_n_log_upto]
    call str_from_cstr_heap
    mov [rbp - SLMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SLMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SLMC_KEY]
    call obj_decref
    mov rdi, [rbp - SLMC_VAL]
    call obj_decref

    ; Add all LOG_* integer constants from table
    lea rbx, [rel syslog_const_table]
.const_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .consts_done
    call str_from_cstr_heap
    mov [rbp - SLMC_KEY], rax
    mov rdi, [rbx + 8]
    call val_from_i64
    mov [rbp - SLMC_VAL], rax
    mov rdi, r12
    mov rsi, [rbp - SLMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - SLMC_KEY]
    call obj_decref
    mov rdi, [rbp - SLMC_VAL]
    DECREF_V rdi, rcx
    add rbx, 16
    jmp .const_loop

.consts_done:
    lea rdi, [rel sl_n_module]
    call str_from_cstr_heap
    mov [rbp - SLMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - SLMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC syslog_module_create

section .rodata
sl_n_module:     db "syslog", 0
sl_n_openlog:    db "openlog", 0
sl_n_syslog:     db "syslog", 0
sl_n_closelog:   db "closelog", 0
sl_n_setlogmask: db "setlogmask", 0
sl_n_log_mask:   db "LOG_MASK", 0
sl_n_log_upto:   db "LOG_UPTO", 0

sl_kw_ident:     db "ident", 0
sl_kw_logoption: db "logoption", 0
sl_kw_facility:  db "facility", 0

sl_ev_openlog:    db "syslog.openlog", 0
sl_ev_syslog:     db "syslog.syslog", 0
sl_ev_closelog:   db "syslog.closelog", 0
sl_ev_setlogmask: db "syslog.setlogmask", 0

sl_s_utf8:       db "utf-8", 0
sl_s_surrogates: db "surrogates not allowed", 0
sl_s_argv:       db "argv", 0
sl_fmt_s:        db "%s", 0

sl_c_emerg:    db "LOG_EMERG", 0
sl_c_alert:    db "LOG_ALERT", 0
sl_c_crit:     db "LOG_CRIT", 0
sl_c_err:      db "LOG_ERR", 0
sl_c_warning:  db "LOG_WARNING", 0
sl_c_notice:   db "LOG_NOTICE", 0
sl_c_info:     db "LOG_INFO", 0
sl_c_debug:    db "LOG_DEBUG", 0

sl_c_pid:      db "LOG_PID", 0
sl_c_cons:     db "LOG_CONS", 0
sl_c_odelay:   db "LOG_ODELAY", 0
sl_c_ndelay:   db "LOG_NDELAY", 0
sl_c_nowait:   db "LOG_NOWAIT", 0
sl_c_perror:   db "LOG_PERROR", 0

sl_c_kern:     db "LOG_KERN", 0
sl_c_user:     db "LOG_USER", 0
sl_c_mail:     db "LOG_MAIL", 0
sl_c_daemon:   db "LOG_DAEMON", 0
sl_c_auth:     db "LOG_AUTH", 0
sl_c_syslog:   db "LOG_SYSLOG", 0
sl_c_lpr:      db "LOG_LPR", 0
sl_c_news:     db "LOG_NEWS", 0
sl_c_uucp:     db "LOG_UUCP", 0
sl_c_cron:     db "LOG_CRON", 0
sl_c_authpriv: db "LOG_AUTHPRIV", 0
sl_c_local0:   db "LOG_LOCAL0", 0
sl_c_local1:   db "LOG_LOCAL1", 0
sl_c_local2:   db "LOG_LOCAL2", 0
sl_c_local3:   db "LOG_LOCAL3", 0
sl_c_local4:   db "LOG_LOCAL4", 0
sl_c_local5:   db "LOG_LOCAL5", 0
sl_c_local6:   db "LOG_LOCAL6", 0
sl_c_local7:   db "LOG_LOCAL7", 0

align 8
syslog_const_table:
    dq sl_c_emerg,    SYSLOG_LOG_EMERG
    dq sl_c_alert,    SYSLOG_LOG_ALERT
    dq sl_c_crit,     SYSLOG_LOG_CRIT
    dq sl_c_err,      SYSLOG_LOG_ERR
    dq sl_c_warning,  SYSLOG_LOG_WARNING
    dq sl_c_notice,   SYSLOG_LOG_NOTICE
    dq sl_c_info,     SYSLOG_LOG_INFO
    dq sl_c_debug,    SYSLOG_LOG_DEBUG
    dq sl_c_pid,      SYSLOG_LOG_PID
    dq sl_c_cons,     SYSLOG_LOG_CONS
    dq sl_c_odelay,   SYSLOG_LOG_ODELAY
    dq sl_c_ndelay,   SYSLOG_LOG_NDELAY
    dq sl_c_nowait,   SYSLOG_LOG_NOWAIT
    dq sl_c_perror,   SYSLOG_LOG_PERROR
    dq sl_c_kern,     SYSLOG_LOG_KERN
    dq sl_c_user,     SYSLOG_LOG_USER
    dq sl_c_mail,     SYSLOG_LOG_MAIL
    dq sl_c_daemon,   SYSLOG_LOG_DAEMON
    dq sl_c_auth,     SYSLOG_LOG_AUTH
    dq sl_c_syslog,   SYSLOG_LOG_SYSLOG
    dq sl_c_lpr,      SYSLOG_LOG_LPR
    dq sl_c_news,     SYSLOG_LOG_NEWS
    dq sl_c_uucp,     SYSLOG_LOG_UUCP
    dq sl_c_cron,     SYSLOG_LOG_CRON
    dq sl_c_authpriv, SYSLOG_LOG_AUTHPRIV
    dq sl_c_local0,   SYSLOG_LOG_LOCAL0
    dq sl_c_local1,   SYSLOG_LOG_LOCAL1
    dq sl_c_local2,   SYSLOG_LOG_LOCAL2
    dq sl_c_local3,   SYSLOG_LOG_LOCAL3
    dq sl_c_local4,   SYSLOG_LOG_LOCAL4
    dq sl_c_local5,   SYSLOG_LOG_LOCAL5
    dq sl_c_local6,   SYSLOG_LOG_LOCAL6
    dq sl_c_local7,   SYSLOG_LOG_LOCAL7
    dq 0, 0
