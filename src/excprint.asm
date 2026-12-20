;; ============================================================================
;; excprint.asm -- the exception report: what the default excepthook and the
;; unraisable hook print
;;
;; CPython's print_exception_recursive and its helpers (Python/pythonrun.c),
;; and _PyErr_WriteUnraisableMsg: the __cause__ / __context__ chain, each
;; exception's traceback, a syntax error's File/text/caret header, the
;; "module.qualname: message" line, and PEP 678 notes.  Rendering one
;; traceback entry -- the File line, the source line and its caret row -- is
;; traceback.asm's, alongside the location table it reads.
;;
;; Everything here runs while an exception is being REPORTED: it runs Python
;; (a __str__, a file's write, a getattr) with the reported exception taken
;; out of the global, and a step that fails drops its own error rather than
;; derailing the report.
;; ============================================================================

%include "object.inc"
%include "macros.inc"
%include "value.inc"

extern ap_strcmp
extern tb_lineno_of

; TB_LINENO dst -- dst = tb_lineno of the traceback in rbx, decoded on first
; read (TB_LINENO_LAZY).  Every other register keeps its value; two pushes
; keep the call's alignment as it was.
%macro TB_LINENO 1
%ifidni %1, rax
    push rdi
    push rdi
    mov rdi, rbx
    call tb_lineno_of
    pop rdi
    pop rdi
%else
    push rax
    push rdi
    mov rdi, rbx
    call tb_lineno_of
    pop rdi
    mov %1, rax
    pop rax
%endif
%endmacro
extern builtin_func_type
extern dict_get
extern exc_SyntaxError_type
extern exc_fetch
extern exc_isinstance
extern exc_restore
extern int_fits_i64
extern int_to_i64
extern list_type
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_repr
extern obj_str
extern str_from_cstr_heap
extern str_type
extern structseq_new
extern structseq_set
extern sys_module_obj
extern sys_unraisablehook_func
extern tuple_type
extern type_is_subtype
extern unraisable_args_type
extern tb_drop_pending
extern tb_print_repeated
extern tb_write_cstr
extern tb_write_dec
extern tb_write_source
extern tb_write_str

section .text

;; ============================================================================
;; traceback_print_unraisable(rdi = exception, rsi = the object it came out
;;                            of, or 0)
;;
;; Prints CPython's _PyErr_WriteUnraisableMsg format: a header naming the
;; object, followed by the exception's traceback and message (via
;; PyTraceBack_Print, without walking __cause__/__context__).  Used for
;; exceptions raised in __del__ and dropped-generator cleanups.
;;
;; The object is named by repr, and a repr can itself raise or recurse.  It is
;; called only when it is one of the shapes whose repr is a plain string --
;; the safe answer here is CPython's fallback, "<object repr() failed>".
;; ============================================================================
TPU_EXC   equ 8
TPU_OBJ   equ 16
TPU_MSG   equ 24
TPU_NAME  equ 32
TPU_SINK  equ 40
TPU_PRIOR equ 48
TPU_FRAME equ 48

;; traceback_unraisable_default(rdi = exception, rsi = object) -> void
global traceback_unraisable_default
DEF_FUNC_BARE traceback_unraisable_default
    xor edx, edx
    jmp traceback_unraisable_default_msg
END_FUNC traceback_unraisable_default

;; traceback_unraisable_default_msg(rdi = exception, rsi = object or 0,
;;                                  rdx = message str or 0) -> void
DEF_FUNC traceback_unraisable_default_msg, TPU_FRAME
    mov [rbp - TPU_EXC], rdi
    mov [rbp - TPU_OBJ], rsi
    mov [rbp - TPU_MSG], rdx

    ; Route the default unraisable report through sys.stderr when available so
    ; it stays ordered with buffered sys.stderr writes (and respects
    ; redirection).  If sys.stderr is unavailable, tb_write falls back to fd 2.
    mov rax, [gs:ThreadState.tb_output_sink]
    mov [rbp - TPU_PRIOR], rax
    mov qword [rbp - TPU_SINK], 0
    cmp qword [rel sys_module_obj], 0
    je .sink_ready
    CSTRING rdi, "stderr"
    call str_from_cstr_heap
    mov [rbp - TPU_NAME], rax
    mov rdi, [rel sys_module_obj]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - TPU_SINK], rax
    test rax, rax
    jz .sink_drop_name
    mov [gs:ThreadState.tb_output_sink], rax
.sink_drop_name:
    mov rdi, [rbp - TPU_NAME]
    call obj_decref
.sink_ready:
    cmp qword [rbp - TPU_MSG], 0
    jnz .message_text
    ; With neither a message nor an object there is nothing to put first.
    mov rax, [rbp - TPU_OBJ]
    test rax, rax
    jz .print
    LOAD_NONE rcx
    cmp rax, rcx
    je .print
    CSTRING rdi, "Exception ignored in: "
    call tb_write_cstr
    jmp .name
.message_text:
    mov rdi, [rbp - TPU_MSG]
    call tb_write_str
    CSTRING rdi, ":"
    call tb_write_cstr
    mov rax, [rbp - TPU_OBJ]
    test rax, rax
    jz .message_line
    LOAD_NONE rcx
    cmp rax, rcx
    je .message_line
    CSTRING rdi, " "
    call tb_write_cstr
.name:
    mov rdi, [rbp - TPU_EXC]
    mov rsi, [rbp - TPU_OBJ]
    call tb_unraisable_name
    jmp .print
.message_line:
    CSTRING rdi, `\n`
    call tb_write_cstr
.print:
    mov rdi, [rbp - TPU_EXC]
    mov qword [gs:ThreadState.tb_chain_suppress], 1
    call traceback_print
    mov qword [gs:ThreadState.tb_chain_suppress], 0
    mov rax, [rbp - TPU_PRIOR]
    mov [gs:ThreadState.tb_output_sink], rax
    mov rdi, [rbp - TPU_SINK]
    XDECREF_V rdi, rcx
    leave
    ret
END_FUNC traceback_unraisable_default_msg

;; tb_unraisable_name(rdi = the exception being reported, rsi = the object to
;; name) -> nothing -- writes "<repr>\n", or a stand-in when there is no
;; repr to be had.  The exception is only there to be put back: a repr can raise.
TUN_EXC   equ 8
TUN_REPR  equ 16
TUN_FRAME equ 16            ; + 0 pushes = 16
DEF_FUNC_LOCAL tb_unraisable_name, TUN_FRAME
    mov [rbp - TUN_EXC], rdi
    mov rdi, rsi
    call obj_repr               ; err: 0 checked below
    V_TEST_PTR rax, rdx
    ja .tpu_failed
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .tpu_failed_ref
    mov [rbp - TUN_REPR], rax
    mov rdi, rax
    call tb_write_str
    mov rdi, [rbp - TUN_REPR]
    call obj_decref
    jmp .tpu_newline

.tpu_failed_ref:
    mov rdi, rax
    call obj_decref
.tpu_failed:
    ; A repr that raised leaves ITS exception pending; the one being reported
    ; is what matters, so put that back.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tpu_failed_msg
    mov rax, [rbp - TUN_EXC]
    mov [gs:ThreadState.current_exception], rax
    call obj_decref
.tpu_failed_msg:
    CSTRING rdi, "<object repr() failed>"
    call tb_write_cstr

.tpu_newline:
    CSTRING rdi, `\n`
    call tb_write_cstr
    leave
    ret
END_FUNC tb_unraisable_name

;; ============================================================================
;; traceback_print_unraisable(rdi = exception, rsi = the object it came out of) -> nothing
;;
;; The interpreter's way in.  CPython routes this through sys.unraisablehook,
;; so a program can collect these rather than have them written to stderr --
;; which is also the only way a test can look at one, since the default report
;; names the object by repr and so carries an address.
;;
;; The hook is looked up by name every time, because the point of it is that
;; it can be replaced at any moment.  Anything that goes wrong on the way --
;; no sys module, no hook, a hook that raises -- falls back to printing, and
;; the exception the hook raised is dropped: there is nobody to give it to,
;; which is what made this an unraisable exception in the first place.
;; ============================================================================
TPH_EXC   equ 8
TPH_OBJ   equ 16
TPH_HOOK  equ 24
TPH_ARG   equ 32
TPH_SAVED equ 40
TPH_MSG   equ 48
TPH_ARGV  equ 56            ; one Value
TPH_TMP   equ 64            ; a temporary held across a call
TPH_HEXC  equ 72            ; the exception the hook raised
TPH_KW    equ 80            ; saved ThreadState.kw_names_pending across hook
TPH_FRAME equ 88            ; + 1 push = 96, 16-aligned

global traceback_print_unraisable
DEF_FUNC_BARE traceback_print_unraisable
    xor edx, edx
    jmp traceback_print_unraisable_msg
END_FUNC traceback_print_unraisable

;; traceback_print_unraisable_msg(rdi = exception, rsi = object or 0,
;;                                rdx = message str or 0) -> void
DEF_FUNC traceback_print_unraisable_msg, TPH_FRAME
    push rbx
    mov [rbp - TPH_EXC], rdi
    mov [rbp - TPH_OBJ], rsi
    mov [rbp - TPH_MSG], rdx
    mov qword [rbp - TPH_ARG], 0

    ; Attach the active Python frame when the unraisable exception has no
    ; traceback yet (matching CPython's _PyErr_WriteUnraisableMsg).
    cmp qword [rdi + PyExceptionObject.exc_tb], 0
    jne .tph_tb_ready
    mov rcx, [gs:ThreadState.eval_saved_r12]
.tph_tb_frame:
    test rcx, rcx
    jz .tph_tb_ready
    mov rsi, [rcx + PyFrame.code]
    test rsi, rsi
    jz .tph_tb_ready
    ; A stand-in's own frame is none of C's: the one that called it counts.
    mov [rbp - TPH_TMP], rcx
    mov rdi, rsi
    extern tb_is_standin
    call tb_is_standin
    mov rcx, [rbp - TPH_TMP]
    test eax, eax
    jz .tph_tb_visible
    mov rcx, [rcx + PyFrame.prev_frame]
    jmp .tph_tb_frame
.tph_tb_visible:
    mov rsi, [rcx + PyFrame.code]
    mov rdi, [rbp - TPH_EXC]
    mov rax, [rcx + PyFrame.disp_ip]
    test rax, rax
    jz .tph_tb_zero
    lea rdx, [rsi + PyCodeObject.co_code]
    sub rax, rdx
    mov rdx, rax
    jmp .tph_tb_call
.tph_tb_zero:
    xor edx, edx
.tph_tb_call:
    extern traceback_here
    call traceback_here
.tph_tb_ready:

    ; sys.unraisablehook, if sys is loaded and something replaced it.
    mov rbx, [rel sys_module_obj]
    test rbx, rbx
    jz .tph_default
    CSTRING rdi, "unraisablehook"
    call str_from_cstr_heap
    mov [rbp - TPH_TMP], rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov rbx, rax
    mov rdi, [rbp - TPH_TMP]
    call obj_decref
    test rbx, rbx
    jz .tph_default
    V_TEST_PTR rbx, rax
    ja .tph_default

    ; The default is this printer wearing a builtin's clothes; skip building
    ; the structseq only when no audit hooks are installed.
    extern audit_hook_count
    cmp qword [rel audit_hook_count], 0
    jne .tph_call_hook
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, builtin_func_type
    jne .tph_call_hook
    mov rax, [rbx + PyBuiltinObject.func_ptr]
    CMP_SYM rax, sys_unraisablehook_func
    je .tph_drop_hook

.tph_call_hook:
    mov [rbp - TPH_HOOK], rbx
    ; The five-field structseq CPython passes.
    lea rdi, [rel unraisable_args_type]
    call structseq_new
    test rax, rax
    jz .tph_drop_hook
    mov [rbp - TPH_ARG], rax

    mov rdi, rax
    xor esi, esi
    mov rdx, [rbp - TPH_EXC]
    mov rdx, [rdx + PyObject.ob_type]
    INCREF rdx
    call structseq_set
    mov rdi, [rbp - TPH_ARG]
    mov esi, 1
    mov rdx, [rbp - TPH_EXC]
    INCREF rdx
    call structseq_set
    mov rdi, [rbp - TPH_ARG]
    mov esi, 2
    mov rdx, [rbp - TPH_EXC]
    mov rdx, [rdx + PyExceptionObject.exc_tb]
    test rdx, rdx
    jnz .tph_have_tb
    LOAD_NONE rdx
.tph_have_tb:
    INCREF rdx
    call structseq_set
    mov rdi, [rbp - TPH_ARG]
    mov esi, 3
    mov rdx, [rbp - TPH_MSG]
    test rdx, rdx
    jnz .tph_have_msg
    LOAD_NONE rdx
.tph_have_msg:
    INCREF rdx
    call structseq_set
    mov rdi, [rbp - TPH_ARG]
    mov esi, 4
    mov rdx, [rbp - TPH_OBJ]
    test rdx, rdx
    jnz .tph_have_obj
    LOAD_NONE rdx
.tph_have_obj:
    INCREF_V rdx, rcx
    call structseq_set

    ; The hook runs with no exception pending: it is ordinary Python, and the
    ; one being reported is an argument, not the current state.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - TPH_SAVED], rax
    mov qword [gs:ThreadState.current_exception], 0
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - TPH_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov qword [rbp - TPH_TMP], 0

    CSTRING rdi, "sys.unraisablehook"
    mov rsi, [rbp - TPH_HOOK]
    mov rdx, [rbp - TPH_ARG]
    extern audit_emit_cstr2
    call audit_emit_cstr2       ; err: -1 leaves audit exception pending
    test rax, rax
    js .tph_check_exc

    mov rax, [rbp - TPH_ARG]
    mov [rbp - TPH_ARGV], rax
    mov rdi, [rbp - TPH_HOOK]
    lea rsi, [rbp - TPH_ARGV]
    mov edx, 1
    call obj_call_n             ; err: a hook that raises is reported below
    mov [rbp - TPH_TMP], rax
.tph_check_exc:
    ; A hook that raises is reported against the HOOK, and the exception it
    ; was given is dropped -- CPython says "Exception ignored in
    ; sys.unraisablehook: <the hook>" and does not fall back to printing the
    ; original.  Reporting both would be reporting the same failure twice.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tph_no_exc
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbp - TPH_HEXC], rdi
    CSTRING rdi, "Exception ignored in sys.unraisablehook"
    call str_from_cstr_heap
    mov [rbp - TPH_TMP], rax
    mov rdi, [rbp - TPH_HEXC]
    mov rsi, [rbp - TPH_HOOK]
    mov rdx, rax
    call traceback_unraisable_default_msg
    mov rdi, [rbp - TPH_TMP]
    call obj_decref
    mov qword [rbp - TPH_TMP], 0
    mov rdi, [rbp - TPH_HEXC]
    call obj_decref
.tph_no_exc:
    mov rax, [rbp - TPH_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rax, [rbp - TPH_SAVED]
    mov [gs:ThreadState.current_exception], rax
    mov rax, [rbp - TPH_TMP]
    XDECREF_V rax, rdx
.tph_hook_done:
    mov rdi, [rbp - TPH_ARG]
    call obj_decref
    mov rdi, [rbp - TPH_HOOK]
    call obj_decref
    pop rbx
    leave
    ret

.tph_drop_hook:
    mov rdi, rbx
    call obj_decref
.tph_default:
.tph_print:
    mov rdi, [rbp - TPH_EXC]
    mov rsi, [rbp - TPH_OBJ]
    mov rdx, [rbp - TPH_MSG]
    call traceback_unraisable_default_msg
    pop rbx
    leave
    ret
END_FUNC traceback_print_unraisable_msg

;; ============================================================================
;; The report's layout, per thread (CPython's exception_print_context): how
;; many exception groups deep it is -- EXC_INDENT is twice that, and any
;; depth draws the "| " margin -- and whether the group being drawn still
;; owes its closing rule.  The "seen" set that stops a cycle in the
;; __cause__ / __context__ chain is ThreadState.tb_seen.
;; ============================================================================
EG_MAX_WIDTH equ 15         ; PyErr_MAX_GROUP_WIDTH
EG_MAX_DEPTH equ 10         ; PyErr_MAX_GROUP_DEPTH
; CPython's Linux release build budgets 10000 C recursion entries and
; consumes two per cause/context link. The stack floor also bounds the
; walk on pthreads with smaller native stacks.
EXC_PRINT_MAX_DEPTH equ 5000

extern exc_BaseExceptionGroup_type
extern tb_write
extern tb_write_indent
extern tb_write_margin
extern tb_write_suggestion

;; ============================================================================
;; traceback_print(rdi = exception) -> nothing
;;
;; The report for an uncaught exception, through the current sink: CPython's
;; _PyErr_Display with a fresh context.  It runs Python -- the exception's own
;; __str__, a file's write -- and what is being reported is usually still the
;; exception in flight, so that is taken out of the global for the duration,
;; as everything that runs Python under a pending exception does (exc_fetch,
;; src/eval.asm).  A report can begin inside another (a __str__ that prints
;; one); the outer one's layout is put back afterwards.
;; ============================================================================
TPR_EXC   equ 8
TPR_SAVED equ 16
TPR_DEPTH equ 24
TPR_CLOSE equ 32
TPR_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC traceback_print, TPR_FRAME
    mov [rbp - TPR_EXC], rdi
    call exc_fetch
    mov [rbp - TPR_SAVED], rax
    mov rax, [gs:ThreadState.tb_eg_depth]
    mov [rbp - TPR_DEPTH], rax
    mov rax, [gs:ThreadState.tb_eg_close]
    mov [rbp - TPR_CLOSE], rax
    mov qword [gs:ThreadState.tb_eg_depth], 0
    mov qword [gs:ThreadState.tb_eg_close], 0
    mov qword [gs:ThreadState.tb_seen_n], 0
    mov rsi, [rbp - TPR_EXC]
    xor edx, edx
    call tb_print_one
    test eax, eax
    jz .restore
    ; A chain can contain thousands of contexts after recursive error
    ; handling. Keep the original traceback and omit the chain when the
    ; recursive formatter runs out of stack budget.
    mov qword [gs:ThreadState.tb_eg_depth], 0
    mov qword [gs:ThreadState.tb_eg_close], 0
    CSTRING rdi, `... (exception report truncated)\n`
    call tb_write_cstr
    mov rdi, [rbp - TPR_EXC]
    call tb_print_exc
.restore:
    mov rax, [rbp - TPR_DEPTH]
    mov [gs:ThreadState.tb_eg_depth], rax
    mov rax, [rbp - TPR_CLOSE]
    mov [gs:ThreadState.tb_eg_close], rax
    mov rdi, [rbp - TPR_SAVED]
    call exc_restore
    leave
    ret
END_FUNC traceback_print

;; ============================================================================
;; tb_print_one(rsi = exception, edx = report depth) -> eax = 1 at the
;; recursion limit, 0 after printing
;;
;; print_exception_recursive: the exception joins the seen set; its __cause__,
;; or failing that its __context__ unless suppressed, is reported first when
;; it has not been seen already -- which is what stops `raise e from e` and
;; longer cycles -- followed by the sentence linking the two; then the
;; exception itself, as a group or as one exception.  The unraisable hook
;; reports one exception and no chain (tb_chain_suppress).
;; ============================================================================
TPO_EXC   equ 8
TPO_DEPTH equ 16
TPO_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tb_print_one, TPO_FRAME
    test rsi, rsi
    jz .tpo_out
    mov [rbp - TPO_EXC], rsi
    cmp qword [gs:ThreadState.tb_chain_suppress], 0
    jne .tpo_single
    cmp edx, EXC_PRINT_MAX_DEPTH
    jae .tpo_limit
    cmp rsp, [gs:ThreadState.eval_stack_floor]
    jb .tpo_limit
    mov [rbp - TPO_DEPTH], edx

    mov rdi, rsi
    call tb_seen_add
    mov rax, [rbp - TPO_EXC]
    mov rdi, [rax + PyExceptionObject.exc_cause]
    test rdi, rdi
    jz .tpo_no_cause
    call tb_seen_has
    test eax, eax
    jnz .tpo_body               ; a cause already reported ends the chain here
    mov rax, [rbp - TPO_EXC]
    mov rdi, [rax + PyExceptionObject.exc_cause]
    lea rsi, [rel tpo_cause_msg]
    jmp .tpo_chain
.tpo_no_cause:
    cmp qword [rax + PyExceptionObject.exc_suppress], 0
    jne .tpo_body               ; `raise X from ...` suppresses the context
    mov rdi, [rax + PyExceptionObject.exc_context]
    test rdi, rdi
    jz .tpo_body
    call tb_seen_has
    test eax, eax
    jnz .tpo_body
    mov rax, [rbp - TPO_EXC]
    mov rdi, [rax + PyExceptionObject.exc_context]
    lea rsi, [rel tpo_context_msg]
.tpo_chain:
    mov edx, [rbp - TPO_DEPTH]
    call tb_print_chained
    test eax, eax
    jnz .tpo_limit

.tpo_body:
    mov rdi, [rbp - TPO_EXC]
    lea rsi, [rel exc_BaseExceptionGroup_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .tpo_single
    mov rdi, [rbp - TPO_EXC]
    mov edx, [rbp - TPO_DEPTH]
    call tb_print_group
    jmp .tpo_done
.tpo_single:
    mov rdi, [rbp - TPO_EXC]
    call tb_print_exc
.tpo_out:
    xor eax, eax
.tpo_done:
    leave
    ret
.tpo_limit:
    mov eax, 1
    leave
    ret
END_FUNC tb_print_one

;; tb_seen_add(rdi = exception) -> nothing; it joins the report's seen set.
;; The set is a short array. The recursion limit still bounds the walk if a
;; cycle starts after the array fills.
DEF_FUNC_BARE_LOCAL tb_seen_add
    mov rcx, [gs:ThreadState.tb_seen_n]
    cmp rcx, TB_SEEN_MAX
    jae .tsa_out
    mov [gs:ThreadState.tb_seen + rcx*8], rdi
    inc rcx
    mov [gs:ThreadState.tb_seen_n], rcx
.tsa_out:
    ret
END_FUNC tb_seen_add

;; tb_seen_has(rdi = exception) -> eax = 1 when it is in the seen set
DEF_FUNC_BARE_LOCAL tb_seen_has
    mov rcx, [gs:ThreadState.tb_seen_n]
    xor edx, edx
.tsh_scan:
    cmp rdx, rcx
    jge .tsh_no
    cmp [gs:ThreadState.tb_seen + rdx*8], rdi
    je .tsh_yes
    inc rdx
    jmp .tsh_scan
.tsh_yes:
    mov eax, 1
    ret
.tsh_no:
    xor eax, eax
    ret
END_FUNC tb_seen_has

;; ============================================================================
;; tb_print_chained(rdi = the cause or context, rsi = the linking sentence,
;;                  edx = report depth) -> eax = 1 at the recursion limit
;;
;; print_chained: the linked exception's whole report, then the sentence
;; between two blank lines, each under the margin.  Reporting it may draw
;; and close groups of its own, so whether the group around it still owes
;; its closing rule is put back afterwards.
;; ============================================================================
TPC_MSG   equ 8
TPC_CLOSE equ 16
TPC_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tb_print_chained, TPC_FRAME
    mov [rbp - TPC_MSG], rsi
    mov rax, [gs:ThreadState.tb_eg_close]
    mov [rbp - TPC_CLOSE], rax
    mov rsi, rdi
    inc edx
    call tb_print_one
    mov rdx, [rbp - TPC_CLOSE]
    mov [gs:ThreadState.tb_eg_close], rdx
    test eax, eax
    jnz .tpc_done
    call tb_write_margin
    CSTRING rdi, `\n`
    call tb_write_cstr
    call tb_write_margin
    mov rdi, [rbp - TPC_MSG]
    call tb_write_cstr
    call tb_write_margin
    CSTRING rdi, `\n`
    call tb_write_cstr
    xor eax, eax
.tpc_done:
    leave
    ret
END_FUNC tb_print_chained

;; ============================================================================
;; tb_print_group(rdi = an exception group, edx = report depth) -> eax = 1
;; at the recursion limit, 0 after printing
;;
;; print_exception_group.  Past EG_MAX_DEPTH levels it prints one elision
;; line.  Otherwise the group itself (its traceback headed "Exception Group
;; Traceback", marked "+ " at the top level), then each member under a
;; numbered separator one level deeper -- the first separator also opens the
;; frame with "+-" -- and past EG_MAX_WIDTH members a "..." separator and a
;; count of the rest.  The last member closes the frame, unless a group
;; nested at its end already did.
;; ============================================================================
TPG_EXC   equ 8
TPG_NUM   equ 16            ; members in the tuple
TPG_N     equ 24            ; separators to draw
TPG_I     equ 32
TPG_LAST  equ 40
TPG_DEPTH equ 48
TPG_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL tb_print_group, TPG_FRAME
    mov [rbp - TPG_EXC], rdi
    mov [rbp - TPG_DEPTH], edx
    cmp qword [gs:ThreadState.tb_eg_depth], EG_MAX_DEPTH
    jle .tpg_draw
    call tb_write_margin
    CSTRING rdi, `... (max_group_depth is 10)\n`
    call tb_write_cstr
    jmp .tpg_out

.tpg_draw:
    cmp qword [gs:ThreadState.tb_eg_depth], 0
    jne .tpg_self
    mov qword [gs:ThreadState.tb_eg_depth], 1
.tpg_self:
    mov rdi, [rbp - TPG_EXC]
    call tb_print_exc

    mov rax, [rbp - TPG_EXC]
    mov rax, [rax + PyExceptionGroupObject.eg_exceptions]
    xor ecx, ecx
    test rax, rax
    jz .tpg_have_num
    mov rdx, [rax + PyObject.ob_type]
    IS_TYPE rdx, tuple_type
    jne .tpg_have_num
    mov rcx, [rax + PyTupleObject.ob_size]
.tpg_have_num:
    mov [rbp - TPG_NUM], rcx
    cmp rcx, EG_MAX_WIDTH
    jle .tpg_have_n
    mov ecx, EG_MAX_WIDTH + 1
.tpg_have_n:
    mov [rbp - TPG_N], rcx
    mov qword [gs:ThreadState.tb_eg_close], 0
    mov qword [rbp - TPG_I], 0

.tpg_loop:
    mov rcx, [rbp - TPG_I]
    cmp rcx, [rbp - TPG_N]
    jge .tpg_done
    xor eax, eax
    lea rdx, [rcx + 1]
    cmp rdx, [rbp - TPG_N]
    jne .tpg_not_last
    mov eax, 1
    mov qword [gs:ThreadState.tb_eg_close], 1   ; may be closed by a nested call
.tpg_not_last:
    mov [rbp - TPG_LAST], rax

    ; "+-+---------------- 1 ----------------", or "  +----..." after the first.
    mov rdi, [gs:ThreadState.tb_eg_depth]
    add rdi, rdi
    call tb_write_indent
    cmp qword [rbp - TPG_I], 0
    jne .tpg_sep_cont
    CSTRING rdi, "+-"
    jmp .tpg_sep_lead
.tpg_sep_cont:
    CSTRING rdi, "  "
.tpg_sep_lead:
    call tb_write_cstr
    cmp qword [rbp - TPG_I], EG_MAX_WIDTH
    jge .tpg_sep_more
    CSTRING rdi, "+---------------- "
    call tb_write_cstr
    mov rdi, [rbp - TPG_I]
    inc rdi
    call tb_write_dec
    CSTRING rdi, ` ----------------\n`
    call tb_write_cstr
    jmp .tpg_member
.tpg_sep_more:
    CSTRING rdi, `+---------------- ... ----------------\n`
    call tb_write_cstr

.tpg_member:
    inc qword [gs:ThreadState.tb_eg_depth]
    cmp qword [rbp - TPG_I], EG_MAX_WIDTH
    jge .tpg_rest
    mov rax, [rbp - TPG_EXC]
    mov rax, [rax + PyExceptionGroupObject.eg_exceptions]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - TPG_I]
    mov rsi, [rax + rcx*8]
    V_TEST_PTR rsi, rcx
    ja .tpg_after
    mov edx, [rbp - TPG_DEPTH]
    inc edx
    call tb_print_one
    test eax, eax
    jnz .tpg_limit
    jmp .tpg_after
.tpg_rest:
    ; "and 985 more exceptions"
    call tb_write_margin
    CSTRING rdi, "and "
    call tb_write_cstr
    mov rdi, [rbp - TPG_NUM]
    sub rdi, EG_MAX_WIDTH
    call tb_write_dec
    CSTRING rdi, " more exception"
    call tb_write_cstr
    mov rax, [rbp - TPG_NUM]
    sub rax, EG_MAX_WIDTH
    cmp rax, 1
    jle .tpg_rest_nl
    CSTRING rdi, "s"
    call tb_write_cstr
.tpg_rest_nl:
    CSTRING rdi, `\n`
    call tb_write_cstr

.tpg_after:
    cmp qword [rbp - TPG_LAST], 0
    je .tpg_next
    cmp qword [gs:ThreadState.tb_eg_close], 0
    je .tpg_next
    mov rdi, [gs:ThreadState.tb_eg_depth]
    add rdi, rdi
    call tb_write_indent
    CSTRING rdi, `+------------------------------------\n`
    call tb_write_cstr
    mov qword [gs:ThreadState.tb_eg_close], 0
.tpg_next:
    dec qword [gs:ThreadState.tb_eg_depth]
    inc qword [rbp - TPG_I]
    jmp .tpg_loop

.tpg_done:
    cmp qword [gs:ThreadState.tb_eg_depth], 1
    jne .tpg_out
    mov qword [gs:ThreadState.tb_eg_depth], 0
.tpg_out:
    xor eax, eax
    leave
    ret
.tpg_limit:
    mov eax, 1
    leave
    ret
END_FUNC tb_print_group

;; ============================================================================
;; tb_print_notes(rdi = the exception) -> nothing
;;
;; print_exception_notes, after the exception line.  __notes__ is a real
;; attribute lookup, as CPython's is; one that raises anything but
;; AttributeError is reported as a note, "Ignored error getting __notes__:
;; <repr of the error>".  A list or tuple is iterated: each note's str() is
;; printed a line at a time under the margin (splitlines with ends kept) and
;; followed by a newline, and a str() that raises prints "<note str() failed>".
;; Anything else -- a str, bytes, None, an object -- is printed by its repr,
;; or "<__notes__ repr() failed>".  CPython iterates any sequence; a sequence
;; other than a list or a tuple takes the repr path here, because calling a
;; Python __getitem__ from inside a report is the one thing this avoids.
;;
;; Each item is held while its str() runs: a __str__ may empty the list.
;; ============================================================================
TPN_EXC   equ 8
TPN_NOTES equ 16            ; owned
TPN_IDX   equ 24
TPN_TMP   equ 32            ; owned: the name, a str, a repr
TPN_ITEM  equ 40            ; owned while its str() runs
TPN_FRAME equ 48            ; + 0 pushes = 48, 16-aligned


DEF_FUNC_LOCAL tb_print_notes, TPN_FRAME
    mov [rbp - TPN_EXC], rdi
    mov qword [rbp - TPN_NOTES], 0
    CSTRING rdi, "__notes__"
    call str_from_cstr_heap
    test rax, rax
    jz .tpn_drop
    mov [rbp - TPN_TMP], rax
    mov rdi, [rbp - TPN_EXC]
    mov rsi, rax
    call obj_getattr_opt        ; err: absent is 0; an error is reported below
    mov [rbp - TPN_NOTES], rax
    mov rdi, [rbp - TPN_TMP]
    call obj_decref
    cmp qword [rbp - TPN_NOTES], 0
    jne .tpn_have

    ; Absent, or the lookup raised: the error is the note.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tpn_out
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbp - TPN_ITEM], rdi
    call obj_repr               ; err: dropped below
    mov [rbp - TPN_TMP], rax
    mov rdi, [rbp - TPN_ITEM]
    call obj_decref
    cmp qword [rbp - TPN_TMP], 0
    je .tpn_drop
    call tb_write_margin
    CSTRING rdi, "Ignored error getting __notes__: "
    call tb_write_cstr
    mov rdi, [rbp - TPN_TMP]
    call tb_write_str
    mov rdi, [rbp - TPN_TMP]
    call obj_decref
    CSTRING rdi, `\n`
    call tb_write_cstr
    jmp .tpn_out

.tpn_have:
    mov rax, [rbp - TPN_NOTES]
    V_TEST_PTR rax, rcx
    ja .tpn_repr
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel list_type]
    call type_is_subtype
    test eax, eax
    jnz .tpn_seq
    mov rax, [rbp - TPN_NOTES]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel tuple_type]
    call type_is_subtype
    test eax, eax
    jz .tpn_repr

.tpn_seq:
    ; list and tuple share ob_size at +24 and ob_item at +40, and a subclass
    ; keeps both.  The size is read again each time round: a note's __str__
    ; can shrink the list.
    mov qword [rbp - TPN_IDX], 0
.tpn_loop:
    mov rax, [rbp - TPN_NOTES]
    mov rcx, [rbp - TPN_IDX]
    cmp rcx, [rax + PyListObject.ob_size]
    jge .tpn_out
    mov rax, [rax + PyListObject.ob_item]
    mov rdi, [rax + rcx*8]
    mov [rbp - TPN_ITEM], rdi
    INCREF_V rdi, rcx
    mov rdi, [rbp - TPN_ITEM]
    call obj_str                ; err: reported below
    mov [rbp - TPN_TMP], rax
    mov rdi, [rbp - TPN_ITEM]
    DECREF_V rdi, rcx
    cmp qword [rbp - TPN_TMP], 0
    jne .tpn_lines
    call tb_drop_pending
    CSTRING rdi, "<note str() failed>"
    call tb_write_cstr
    jmp .tpn_note_end
.tpn_lines:
    mov rdi, [rbp - TPN_TMP]
    call tb_write_lines
    mov rdi, [rbp - TPN_TMP]
    call obj_decref
.tpn_note_end:
    CSTRING rdi, `\n`
    call tb_write_cstr
    inc qword [rbp - TPN_IDX]
    jmp .tpn_loop

.tpn_repr:
    call tb_write_margin
    mov rdi, [rbp - TPN_NOTES]
    call obj_repr               ; err: reported below
    ERR_NULL .tpn_repr_failed
    mov [rbp - TPN_TMP], rax
    mov rdi, rax
    call tb_write_str
    mov rdi, [rbp - TPN_TMP]
    call obj_decref
    jmp .tpn_repr_nl
.tpn_repr_failed:
    call tb_drop_pending
    CSTRING rdi, "<__notes__ repr() failed>"
    call tb_write_cstr
.tpn_repr_nl:
    CSTRING rdi, `\n`
    call tb_write_cstr
    jmp .tpn_out

.tpn_drop:
    call tb_drop_pending
.tpn_out:
    mov rdi, [rbp - TPN_NOTES]
    XDECREF_V rdi, rcx
    leave
    ret
END_FUNC tb_print_notes

;; ============================================================================
;; tb_write_lines(rdi = a str) -> nothing
;;
;; The str a line at a time, each under the margin, line ends kept --
;; str.splitlines(True) as print_exception_notes uses it: \n, \r, \r\n, \v,
;; \f, \x1c-\x1e, and U+0085, U+2028 and U+2029 in their UTF-8 forms.
;; ============================================================================
TWL_FRAME equ 8             ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL tb_write_lines, TWL_FRAME
    push rbx                    ; the line's start
    push r12                    ; the cursor
    push r13                    ; one past the end
    lea rbx, [rdi + PyStrObject.data]
    mov r13, [rdi + PyStrObject.ob_size]
    add r13, rbx
    mov r12, rbx
.twl_scan:
    cmp r12, r13
    jae .twl_tail
    movzx eax, byte [r12]
    cmp al, 13
    je .twl_cr
    cmp al, 10
    je .twl_end1
    cmp al, 11
    je .twl_end1
    cmp al, 12
    je .twl_end1
    cmp al, 0x1c
    jb .twl_next
    cmp al, 0x1e
    jbe .twl_end1
    cmp al, 0xC2
    je .twl_c2
    cmp al, 0xE2
    je .twl_e2
.twl_next:
    inc r12
    jmp .twl_scan
.twl_cr:
    lea rax, [r12 + 1]
    cmp rax, r13
    jae .twl_end1
    cmp byte [rax], 10
    jne .twl_end1
    add r12, 2                  ; \r\n is one line end
    jmp .twl_emit
.twl_c2:
    lea rax, [r12 + 1]
    cmp rax, r13
    jae .twl_next
    cmp byte [rax], 0x85
    jne .twl_next
    add r12, 2
    jmp .twl_emit
.twl_e2:
    lea rax, [r12 + 2]
    cmp rax, r13
    jae .twl_next
    cmp byte [r12 + 1], 0x80
    jne .twl_next
    movzx eax, byte [r12 + 2]
    cmp al, 0xA8
    jb .twl_next
    cmp al, 0xA9
    ja .twl_next
    add r12, 3
    jmp .twl_emit
.twl_end1:
    inc r12
.twl_emit:
    call tb_write_margin
    mov rdi, rbx
    mov rsi, r12
    sub rsi, rbx
    call tb_write
    mov rbx, r12
    jmp .twl_scan
.twl_tail:
    cmp rbx, r13
    jae .twl_out
    call tb_write_margin
    mov rdi, rbx
    mov rsi, r13
    sub rsi, rbx
    call tb_write
.twl_out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tb_write_lines

;; ============================================================================
;; tb_print_exc(rdi = exception) -> nothing
;;
;; print_exception: the traceback (headed "Exception Group Traceback" for a
;; group, the header marked "+ " at the group's top level, every entry under
;; the margin), then a syntax error's location block, the message line, and
;; the notes.
;; ============================================================================
TP_EXC   equ 8
TP_TB    equ 16
TP_TMP   equ 24
TP_LASTC equ 32          ; code object of the previous entry
TP_LASTL equ 40          ; line number of the previous entry
TP_CNT   equ 48          ; length of the current run of identical entries
TP_MSG   equ 56          ; a syntax error's msg, printed in place of str(exc)
TP_EG    equ 64          ; the exception is a group
TP_FRAME equ 72            ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL tb_print_exc, TP_FRAME
    push rbx
    mov [rbp - TP_EXC], rdi
    lea rsi, [rel exc_BaseExceptionGroup_type]
    call exc_isinstance         ; err: a static type is never refused
    mov [rbp - TP_EG], rax

.tp_header:
    mov rdi, [rbp - TP_EXC]
    mov rax, [rdi + PyExceptionObject.exc_tb]
    test rax, rax
    jz .tp_body
    mov [rbp - TP_TB], rax

    ; Honor sys.tracebacklimit (default 1000; <= 0 suppresses header & frames).
    mov ebx, 1000
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .tp_apply_limit
    mov rax, [rax + PyModuleObject.mod_dict]
    test rax, rax
    jz .tp_apply_limit
    push rax
    sub rsp, 8
    CSTRING rdi, "tracebacklimit"
    extern str_intern_cstr
    call str_intern_cstr
    mov rsi, rax
    add rsp, 8
    pop rdi                     ; sys.__dict__
    test rsi, rsi
    jz .tp_apply_limit
    push rsi
    sub rsp, 8
    call dict_get               ; err: cleared if pending
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tp_lim_clr
    test rax, rax
    jz .tp_apply_limit
    push rax
    sub rsp, 8
    mov rdi, rax
    extern int_is_integer
    call int_is_integer
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jz .tp_lim_drop
    push rax
    sub rsp, 8
    mov rdi, rax
    extern int_unwrap
    call int_unwrap
    cmp edx, INT_KIND_I64
    je .tp_lim_i64
    cmp edx, INT_KIND_GMP
    jne .tp_lim_done
    ; Overflow past i64: positive clamps to INT64_MAX (unlimited), negative to 0.
    mov eax, [rdi + PyIntObject.size]
    test eax, eax
    js .tp_lim_neg
    mov rbx, 0x7fffffffffffffff
    jmp .tp_lim_done
.tp_lim_neg:
    xor ebx, ebx
    jmp .tp_lim_done
.tp_lim_i64:
    mov rbx, rdi
.tp_lim_done:
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .tp_lim_clr
    jmp .tp_apply_limit
.tp_lim_drop:
    DECREF_V rax, rcx
    jmp .tp_apply_limit
.tp_lim_clr:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tp_apply_limit
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    mov ebx, 1000
.tp_apply_limit:
    test rbx, rbx
    jle .tp_body                ; limit <= 0: omit header and frames entirely
    ; Count depth of linked traceback and skip outermost (depth - limit) frames.
    mov rax, [rbp - TP_TB]
    xor ecx, ecx
.tp_cnt_loop:
    test rax, rax
    jz .tp_cnt_done
    inc rcx
    mov rax, [rax + PyTracebackObject.tb_next]
    jmp .tp_cnt_loop
.tp_cnt_done:
    cmp rcx, rbx
    jle .tp_lim_ok
    sub rcx, rbx
    mov rax, [rbp - TP_TB]
.tp_skip_loop:
    test rcx, rcx
    jz .tp_skip_done
    mov rax, [rax + PyTracebackObject.tb_next]
    dec rcx
    jmp .tp_skip_loop
.tp_skip_done:
    mov [rbp - TP_TB], rax
.tp_lim_ok:
    mov qword [rbp - TP_LASTC], 0
    mov qword [rbp - TP_LASTL], -1
    mov qword [rbp - TP_CNT], 0
    ; The header's margin is "+ " for a group at the top level, where it
    ; opens the frame the members hang from; elsewhere the ordinary margin.
    cmp qword [rbp - TP_EG], 0
    je .tp_hdr_plain
    cmp qword [gs:ThreadState.tb_eg_depth], 1
    jne .tp_hdr_plain
    mov edi, 2
    call tb_write_indent
    CSTRING rdi, "+ "
    call tb_write_cstr
    jmp .tp_hdr_text
.tp_hdr_plain:
    call tb_write_margin
.tp_hdr_text:
    cmp qword [rbp - TP_EG], 0
    je .tp_hdr_tb
    CSTRING rdi, `Exception Group Traceback (most recent call last):\n`
    jmp .tp_hdr_write
.tp_hdr_tb:
    CSTRING rdi, `Traceback (most recent call last):\n`
.tp_hdr_write:
    call tb_write_cstr

.tp_frame:
    mov rbx, [rbp - TP_TB]
    test rbx, rbx
    jz .tp_tail_repeat

    ; Collapse a run of identical frames the way CPython does: print the
    ; first three, then "[Previous line repeated N more times]".  Without it
    ; a RecursionError printed a thousand copies of one line.
    mov rax, [rbx + PyTracebackObject.tb_code]
    cmp rax, [rbp - TP_LASTC]
    jne .tp_newrun
    TB_LINENO rax
    cmp rax, [rbp - TP_LASTL]
    je .tp_samerun
.tp_newrun:
    mov rdi, [rbp - TP_CNT]
    cmp rdi, TB_RECURSIVE_CUTOFF
    jle .tp_run_reset
    call tb_print_repeated
.tp_run_reset:
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov [rbp - TP_LASTC], rax
    TB_LINENO rax
    mov [rbp - TP_LASTL], rax
    mov qword [rbp - TP_CNT], 0
.tp_samerun:
    inc qword [rbp - TP_CNT]
    cmp qword [rbp - TP_CNT], TB_RECURSIVE_CUTOFF
    jg .tp_next

    call tb_write_margin
    CSTRING rdi, `  File "`
    call tb_write_cstr
    mov rax, [rbx + PyTracebackObject.tb_code]
    test rax, rax
    jz .tp_noname
    mov rdi, [rax + PyCodeObject.co_filename]
    call tb_write_str
    CSTRING rdi, `", line `
    call tb_write_cstr
    TB_LINENO rdi
    call tb_write_dec
    CSTRING rdi, ", in "
    call tb_write_cstr
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov rdi, [rax + PyCodeObject.co_name]
    call tb_write_str
    CSTRING rdi, `\n`
    call tb_write_cstr
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov rdi, [rax + PyCodeObject.co_filename]
    TB_LINENO rsi
    mov rdx, rax
    mov rcx, [rbx + PyTracebackObject.tb_lasti]
    test rcx, rcx
    js .tp_neg_lasti
    sar rcx, 1                      ; byte offset -> code units
.tp_neg_lasti:
    call tb_write_source
    jmp .tp_next
.tp_noname:
    CSTRING rdi, `?", line ?\n`
    call tb_write_cstr
.tp_next:
    mov rax, [rbx + PyTracebackObject.tb_next]
    mov [rbp - TP_TB], rax
    jmp .tp_frame

.tp_tail_repeat:
    mov rdi, [rbp - TP_CNT]
    cmp rdi, TB_RECURSIVE_CUTOFF
    jle .tp_body
    call tb_print_repeated

.tp_body:
    ; A syntax error shows where it happened before it says what it was, the
    ; way CPython does: the file and line, the source of that line, and a caret
    ; under the column.  Its args carry (msg, (filename, lineno, offset, text)).
    mov rdi, [rbp - TP_EXC]
    call tb_syntax_header
    mov [rbp - TP_MSG], rax     ; msg in place of str(exc), owned, or 0

    ; "TypeName: str(exc)", with the colon omitted when str(exc) is empty.
    call tb_write_margin
    mov rdi, [rbp - TP_EXC]
    mov rdi, [rdi + PyObject.ob_type]
    call tb_write_exc_typename

    mov rdi, [rbp - TP_MSG]
    test rdi, rdi
    jz .tp_str_exc
    ; A message of None prints nothing after the type (print_exception_message).
    LOAD_NONE rcx
    cmp rdi, rcx
    je .tp_msg_done
    call obj_str                ; err: 0 checked below
    jmp .tp_have_str
.tp_str_exc:
    mov rdi, [rbp - TP_EXC]
    call obj_str                ; err: 0 checked below
.tp_have_str:
    test rax, rax
    jz .tp_str_failed
    mov [rbp - TP_TMP], rax
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .tp_release
    cmp qword [rax + PyStrObject.ob_size], 0
    je .tp_release
    CSTRING rdi, ": "
    call tb_write_cstr
    mov rdi, [rbp - TP_TMP]
    call tb_write_str
.tp_release:
    mov rdi, [rbp - TP_TMP]
    call obj_decref
    jmp .tp_newline

.tp_str_failed:
    ; A __str__ that raises is reported in place of the text, and the error
    ; it raised is dropped (print_exception_message).
    call tb_drop_pending
    CSTRING rdi, ": <exception str() failed>"
    call tb_write_cstr

.tp_msg_done:
.tp_newline:
    mov rdi, [rbp - TP_MSG]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - TP_EXC]
    call tb_write_suggestion        ; "Did you mean", on the same line
    CSTRING rdi, `\n`
    call tb_write_cstr
    mov rdi, [rbp - TP_EXC]
    call tb_print_notes
    pop rbx
    leave
    ret
END_FUNC tb_print_exc

section .rodata
tpo_cause_msg:   db "The above exception was the direct cause of the following exception:", 10, 0
tpo_context_msg: db "During handling of the above exception, another exception occurred:", 10, 0
section .text


;; ============================================================================
;; tb_write_exc_typename(rdi = an exception's type) -> nothing; written
;;
;; CPython's print_exception_message: the class's __module__ and a dot unless
;; that is "__main__" or "builtins", then its __qualname__ --
;; "subprocess.CalledProcessError", "json.decoder.JSONDecodeError", plain
;; "ValueError".  A __module__ that is missing or not a str is written as
;; "<unknown>.", as CPython does.  A __qualname__ that cannot be read falls
;; back to tp_name (CPython reads ht_qualname directly, which cannot fail).
;; ============================================================================
TWN_TYPE  equ 8
TWN_KEY   equ 16
TWN_MOD   equ 24
TWN_QUAL  equ 32
TWN_FRAME equ 32
DEF_FUNC_LOCAL tb_write_exc_typename, TWN_FRAME
    mov [rbp - TWN_TYPE], rdi
    mov qword [rbp - TWN_MOD], 0
    mov qword [rbp - TWN_QUAL], 0
    CSTRING rdi, "__module__"
    call twn_get_str
    mov [rbp - TWN_MOD], rax
    test rax, rax
    jnz .twn_have_mod
    CSTRING rdi, "<unknown>."
    call tb_write_cstr
    jmp .twn_qual
.twn_have_mod:
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "__main__"
    call ap_strcmp
    test eax, eax
    jz .twn_qual
    mov rax, [rbp - TWN_MOD]
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "builtins"
    call ap_strcmp
    test eax, eax
    jz .twn_qual
    mov rdi, [rbp - TWN_MOD]
    call tb_write_str
    CSTRING rdi, "."
    call tb_write_cstr
.twn_qual:
    CSTRING rdi, "__qualname__"
    call twn_get_str
    mov [rbp - TWN_QUAL], rax
    test rax, rax
    jz .twn_plain
    mov rdi, rax
    call tb_write_str
    jmp .twn_release
.twn_plain:
    mov rax, [rbp - TWN_TYPE]
    mov rdi, [rax + PyTypeObject.tp_name]
    call tb_write_cstr
.twn_release:
    mov rdi, [rbp - TWN_MOD]
    test rdi, rdi
    jz .twn_no_mod
    call obj_decref
.twn_no_mod:
    mov rdi, [rbp - TWN_QUAL]
    test rdi, rdi
    jz .twn_out
    call obj_decref
.twn_out:
    leave
    ret

;; twn_get_str(rdi = attribute name C string) -> rax = that attribute of
;; [rbp - TWN_TYPE] when it is an exact str, owned, else 0.  A local
;; subroutine on tb_write_exc_typename's frame, reached by `call` from it.
twn_get_str:
    sub rsp, 8
    call str_from_cstr_heap
    mov [rbp - TWN_KEY], rax
    mov rdi, [rbp - TWN_TYPE]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - TWN_KEY]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .tgs_miss
    V_TEST_PTR rax, rcx
    ja .tgs_drop
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    je .tgs_out
.tgs_drop:
    mov rdi, rax
    DECREF_V rdi, rcx
    xor eax, eax
    jmp .tgs_out
.tgs_miss:
    call tb_drop_pending        ; a lookup that raised is a miss, not an error
    xor eax, eax
.tgs_out:
    add rsp, 8
    ret
END_FUNC tb_write_exc_typename

;; ============================================================================
;; tb_syntax_header(rdi = PyObject *exc) -> rax = the message to print in place
;; of str(exc), owned, or 0 to print the exception as any other
;;
;; CPython's print_exception_file_and_line.  A syntax error's location is read
;; from its attributes (parse_syntax_error): msg, filename (None is
;; "<string>"), lineno and offset, which must be ints (offset may be None),
;; end_lineno and end_offset, which may also be missing, and text.  If any of
;; that fails -- lineno None is the usual case -- nothing is printed here and
;; the exception reports as any other, str() and all.  Otherwise this prints
;; the File line and the text with its carets, and the caller prints msg on
;; the message line instead of str(exc).
;;
;; print_error_text works on the UTF-8 bytes of the text, as CPython's does:
;; the offset is 1-based; leading spaces, tabs and form feeds come off the
;; text and the offset with them; the offset is clipped to the length; a text
;; with embedded newlines is printed from the line the offset falls on; and a
;; caret left of the text is not printed.  end_offset sets how many carets.
;; ============================================================================
SH_EXC    equ 8
SH_MSG    equ 16            ; msg, owned
SH_FILE   equ 24            ; filename, owned (0 for None: "<string>")
SH_TEXT   equ 32            ; text, owned, or 0
SH_LINENO equ 40
SH_OFF    equ 48
SH_ENDL   equ 56
SH_ENDO   equ 64
SH_REP    equ 72            ; caret repetitions
SH_P      equ 80            ; the text being printed, a byte pointer
SH_LEN    equ 88
SH_TMP    equ 96
SH_FRAME  equ 96            ; + 0 pushes = 96, 16-aligned
DEF_FUNC tb_syntax_header, SH_FRAME
    mov [rbp - SH_EXC], rdi
    mov qword [rbp - SH_MSG], 0
    mov qword [rbp - SH_FILE], 0
    mov qword [rbp - SH_TEXT], 0
    lea rsi, [rel exc_SyntaxError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .sh_none

    CSTRING rsi, "msg"
    call sh_attr
    test rax, rax
    jz .sh_fail
    mov [rbp - SH_MSG], rax

    CSTRING rsi, "filename"
    call sh_attr
    test rax, rax
    jz .sh_fail
    LOAD_NONE rcx
    cmp rax, rcx
    jne .sh_have_file
    mov rdi, rax
    call obj_decref
    xor eax, eax
.sh_have_file:
    mov [rbp - SH_FILE], rax

    CSTRING rsi, "lineno"
    xor edx, edx                ; None is not a line
    call sh_attr_int
    test edx, edx
    jz .sh_fail
    mov [rbp - SH_LINENO], rax

    CSTRING rsi, "offset"
    mov edx, 1                  ; None is -1
    call sh_attr_int
    test edx, edx
    jz .sh_fail
    mov [rbp - SH_OFF], rax

    CSTRING rsi, "end_lineno"
    mov edx, 2                  ; missing or None is lineno
    call sh_attr_int
    test edx, edx
    jz .sh_fail
    cmp edx, 2
    jne .sh_endl
    mov rax, [rbp - SH_LINENO]
.sh_endl:
    mov [rbp - SH_ENDL], rax

    CSTRING rsi, "end_offset"
    mov edx, 3                  ; missing or None is -1
    call sh_attr_int
    test edx, edx
    jz .sh_fail
    mov [rbp - SH_ENDO], rax

    CSTRING rsi, "text"
    call sh_attr
    test rax, rax
    jz .sh_fail
    LOAD_NONE rcx
    cmp rax, rcx
    jne .sh_have_text
    mov rdi, rax
    call obj_decref
    xor eax, eax
.sh_have_text:
    mov [rbp - SH_TEXT], rax

    ; "  File "<filename>", line <lineno>", under the margin; the text and
    ; its carets have none (print_error_text).
    call tb_write_margin
    CSTRING rdi, `  File "`
    call tb_write_cstr
    mov rdi, [rbp - SH_FILE]
    test rdi, rdi
    jnz .sh_file_obj
    CSTRING rdi, "<string>"
    call tb_write_cstr
    jmp .sh_file_done
.sh_file_obj:
    call tb_write_obj_str
.sh_file_done:
    CSTRING rdi, `", line `
    call tb_write_cstr
    mov rdi, [rbp - SH_LINENO]
    call tb_write_dec
    CSTRING rdi, `\n`
    call tb_write_cstr

    ; The text, when it is a str.
    mov rax, [rbp - SH_TEXT]
    test rax, rax
    jz .sh_done
    V_TEST_PTR rax, rcx
    ja .sh_done
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .sh_done
    mov rcx, [rax + PyStrObject.ob_size]          ; line_size, in bytes
    ; An error that ends on a later line is highlighted to the end of this
    ; one; and no more carets than the text has room for.
    mov rdx, [rbp - SH_ENDL]
    cmp rdx, [rbp - SH_LINENO]
    jle .sh_endo_same
    mov [rbp - SH_ENDO], rcx
.sh_endo_same:
    lea rdx, [rcx + 1]
    cmp [rbp - SH_ENDO], rdx
    jle .sh_endo_ok
    mov [rbp - SH_ENDO], rdx
.sh_endo_ok:

    ; print_error_text.  The repetitions come from the offsets as given.
    mov qword [rbp - SH_REP], 1
    mov rdx, [rbp - SH_ENDO]
    test rdx, rdx
    jle .sh_rep_done
    cmp rdx, [rbp - SH_OFF]
    jle .sh_rep_done
    sub rdx, [rbp - SH_OFF]
    mov [rbp - SH_REP], rdx
.sh_rep_done:
    lea rsi, [rax + PyStrObject.data]
    dec qword [rbp - SH_OFF]                     ; 1-based to 0-based
.sh_strip:
    mov dl, [rsi]
    cmp dl, ' '
    je .sh_strip_one
    cmp dl, 9
    je .sh_strip_one
    cmp dl, 12
    jne .sh_stripped
.sh_strip_one:
    inc rsi
    dec qword [rbp - SH_OFF]
    jmp .sh_strip
.sh_stripped:
    ; strlen, then without a trailing newline.
    xor ecx, ecx
.sh_strlen:
    cmp byte [rsi + rcx], 0
    je .sh_strlen_done
    inc rcx
    jmp .sh_strlen
.sh_strlen_done:
    test rcx, rcx
    jz .sh_len_ok
    cmp byte [rsi + rcx - 1], 10
    jne .sh_len_ok
    dec rcx
.sh_len_ok:
    mov [rbp - SH_LEN], rcx
    cmp [rbp - SH_OFF], rcx
    jle .sh_clip_ok
    mov [rbp - SH_OFF], rcx
.sh_clip_ok:
    ; Skip past newlines embedded before the offset.
.sh_nl:
    xor ecx, ecx
.sh_nl_find:
    mov dl, [rsi + rcx]
    test dl, dl
    jz .sh_nl_done
    cmp dl, 10
    je .sh_nl_found
    inc rcx
    jmp .sh_nl_find
.sh_nl_found:
    cmp rcx, [rbp - SH_OFF]
    jge .sh_nl_done
    inc rcx
    add rsi, rcx
    sub [rbp - SH_LEN], rcx
    sub [rbp - SH_OFF], rcx
    jmp .sh_nl
.sh_nl_done:
    mov [rbp - SH_P], rsi
    CSTRING rdi, "    "
    call tb_write_cstr
    mov rdi, [rbp - SH_P]
    call tb_write_cstr
    mov rax, [rbp - SH_P]
    add rax, [rbp - SH_LEN]
    cmp byte [rax], 10
    je .sh_text_nl
    CSTRING rdi, `\n`
    call tb_write_cstr
.sh_text_nl:
    cmp qword [rbp - SH_OFF], 0
    jl .sh_done
    CSTRING rdi, "    "
    call tb_write_cstr
.sh_pad:
    dec qword [rbp - SH_OFF]
    js .sh_carets
    CSTRING rdi, " "
    call tb_write_cstr
    jmp .sh_pad
.sh_carets:
    cmp qword [rbp - SH_REP], 0
    jle .sh_caret_end
    CSTRING rdi, "^"
    call tb_write_cstr
    dec qword [rbp - SH_REP]
    jmp .sh_carets
.sh_caret_end:
    CSTRING rdi, `\n`
    call tb_write_cstr

.sh_done:
    ; The message line shows msg rather than str(exc).
    mov rax, [rbp - SH_MSG]
    mov qword [rbp - SH_MSG], 0
    jmp .sh_out
.sh_fail:
.sh_none:
    xor eax, eax
.sh_out:
    mov [rbp - SH_TMP], rax
    mov rdi, [rbp - SH_MSG]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SH_FILE]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SH_TEXT]
    XDECREF_V rdi, rcx
    mov rax, [rbp - SH_TMP]
    leave
    ret

;; sh_attr(rsi = attribute name C string) -> rax = that attribute of
;; [rbp - SH_EXC], owned, or 0 with nothing pending.  A local subroutine on
;; tb_syntax_header's frame, reached by `call` from it.
sh_attr:
    sub rsp, 8
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - SH_TMP], rax
    mov rdi, [rbp - SH_EXC]
    mov rsi, rax
    call obj_getattr_opt        ; err: dropped below
    push rax
    sub rsp, 8
    mov rdi, [rbp - SH_TMP]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jnz .sha_out
    call tb_drop_pending
    xor eax, eax
.sha_out:
    add rsp, 8
    ret

;; sh_attr_int(rsi = attribute name C string, edx = what a missing or None
;; attribute means: 0 = failure, 1 = None is -1 and missing fails, 2 = both
;; mean "use lineno", 3 = both are -1) -> rax = the value, edx = 0 on
;; failure, else edx = 1 (or 2 for "use lineno").  An int the size of a C
;; ssize_t; anything else fails, as PyLong_AsSsize_t does.
sh_attr_int:
    push rdx
    call sh_attr
    pop rdx
    test rax, rax
    jz .shi_missing
    LOAD_NONE rcx
    cmp rax, rcx
    je .shi_none
    V_IS_INT rax, rcx
    jae .shi_imm
    push rdx
    push rax
    mov rdi, rax
    call int_fits_i64
    pop rdi
    pop rdx
    test eax, eax
    jz .shi_bad_obj
    push rdi
    sub rsp, 8
    call int_to_i64
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    mov edx, 1
    ret
.shi_imm:
    V_TO_I64 rax
    mov edx, 1
    ret
.shi_bad_obj:
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    xor edx, edx
    ret
.shi_none:
    ; None is a singleton: dropping the reference cannot free it.
    DECREF_V rax, rcx
    jmp .shi_absent
.shi_missing:
    cmp edx, 1
    je .shi_fail
.shi_absent:
    test edx, edx
    jz .shi_fail
    cmp edx, 2
    je .shi_lineno
    mov rax, -1
    mov edx, 1
    ret
.shi_lineno:
    mov edx, 2
    ret
.shi_fail:
    xor edx, edx
    ret
END_FUNC tb_syntax_header

;; ============================================================================
;; tb_write_obj_str(rdi = any object) -> nothing; writes str(it), or nothing
;; if str() raises (the error is dropped).
;; ============================================================================
TWO_TMP   equ 8
TWO_FRAME equ 16
DEF_FUNC_LOCAL tb_write_obj_str, TWO_FRAME
    call obj_str                ; err: dropped below
    ERR_NULL .two_fail
    mov [rbp - TWO_TMP], rax
    mov rdi, rax
    call tb_write_str
    mov rdi, [rbp - TWO_TMP]
    call obj_decref
    leave
    ret
.two_fail:
    call tb_drop_pending
    leave
    ret
END_FUNC tb_write_obj_str
