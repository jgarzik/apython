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
extern builtin_func_type
extern dict_get
extern exc_SyntaxError_type
extern exc_fetch
extern exc_isinstance
extern exc_restore
extern int_fits_i64
extern int_to_i64
extern list_type
extern none_singleton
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

    test rdx, rdx
    jnz .message
    CSTRING rdi, "Exception ignored in: "
    call tb_write_cstr
    jmp .name
.message:
    mov rax, [gs:ThreadState.tb_output_sink]
    mov [rbp - TPU_PRIOR], rax
    mov qword [rbp - TPU_SINK], 0
    extern sys_module_obj
    cmp qword [rel sys_module_obj], 0
    je .message_text
    CSTRING rdi, "stderr"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov [rbp - TPU_NAME], rax
    mov rdi, [rel sys_module_obj]
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - TPU_SINK], rax
    mov [gs:ThreadState.tb_output_sink], rax
    mov rdi, [rbp - TPU_NAME]
    call obj_decref
.message_text:
    mov rdi, [rbp - TPU_MSG]
    call tb_write_str
    CSTRING rdi, ":"
    call tb_write_cstr
    mov rax, [rbp - TPU_OBJ]
    test rax, rax
    jz .message_line
    lea rcx, [rel none_singleton]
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
    cmp qword [rbp - TPU_MSG], 0
    je .done
    mov rax, [rbp - TPU_PRIOR]
    mov [gs:ThreadState.tb_output_sink], rax
    mov rdi, [rbp - TPU_SINK]
    XDECREF_V rdi, rcx
.done:
    leave
    ret
END_FUNC traceback_unraisable_default_msg

;; tb_unraisable_name(rdi = the exception being reported, rsi = the object to
;; name, or 0) -> nothing -- writes "<repr>\n", or a stand-in when there is no
;; repr to be had.  The exception is only there to be put back: a repr can raise.
TUN_EXC   equ 8
TUN_FRAME equ 16            ; + 0 pushes = 16
DEF_FUNC_LOCAL tb_unraisable_name, TUN_FRAME
    mov [rbp - TUN_EXC], rdi
    mov rdi, rsi
    test rdi, rdi
    jz .tpu_unknown
    extern obj_repr
    call obj_repr               ; err: 0 checked below
    V_TEST_PTR rax, rdx
    ja .tpu_failed
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .tpu_failed_ref
    push rax
    mov rdi, rax
    call tb_write_str
    pop rdi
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
    jmp .tpu_newline

.tpu_unknown:
    CSTRING rdi, "<unknown>"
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
TPH_FRAME equ 72            ; + 1 push = 80, 16-aligned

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

    ; sys.unraisablehook, if sys is loaded and something replaced it.
    extern sys_module_obj
    mov rbx, [rel sys_module_obj]
    test rbx, rbx
    jz .tph_default
    CSTRING rdi, "unraisablehook"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    push rax
    mov rdi, rbx
    mov rsi, rax
    extern obj_getattr_opt
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov rbx, rax
    pop rdi
    call obj_decref
    test rbx, rbx
    jz .tph_default
    V_TEST_PTR rbx, rax
    ja .tph_default

    ; The default is this printer wearing a builtin's clothes; calling it
    ; would be a detour through a structseq and back.
    mov rax, [rbx + PyObject.ob_type]
    extern builtin_func_type
    lea rcx, [rel builtin_func_type]
    cmp rax, rcx
    jne .tph_call_hook
    extern sys_unraisablehook_func
    mov rax, [rbx + PyBuiltinObject.func_ptr]
    lea rcx, [rel sys_unraisablehook_func]
    cmp rax, rcx
    je .tph_drop_hook

.tph_call_hook:
    mov [rbp - TPH_HOOK], rbx
    ; The five-field structseq CPython passes.
    extern unraisable_args_type
    extern structseq_new
    extern structseq_set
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
    INCREF rdx
    call structseq_set

    ; The hook runs with no exception pending: it is ordinary Python, and the
    ; one being reported is an argument, not the current state.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - TPH_SAVED], rax
    mov qword [gs:ThreadState.current_exception], 0

    mov rax, [rbp - TPH_ARG]
    mov [rbp - TPH_ARGV], rax
    mov rdi, [rbp - TPH_HOOK]
    lea rsi, [rbp - TPH_ARGV]
    mov edx, 1
    extern obj_call_n
    call obj_call_n             ; err: a hook that raises is reported below
    push rax
    ; A hook that raises is reported against the HOOK, and the exception it
    ; was given is dropped -- CPython says "Exception ignored in
    ; sys.unraisablehook: <the hook>" and does not fall back to printing the
    ; original.  Reporting both would be reporting the same failure twice.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .tph_no_exc
    mov qword [gs:ThreadState.current_exception], 0
    push rdi
    CSTRING rdi, "Exception ignored in sys.unraisablehook: "
    call tb_write_cstr
    pop rdi
    push rdi
    mov rsi, [rbp - TPH_HOOK]
    call tb_unraisable_name
    pop rdi
    push rdi
    ; One exception, no chain -- the same rule as the default hook below.
    mov qword [gs:ThreadState.tb_chain_suppress], 1
    call traceback_print
    mov qword [gs:ThreadState.tb_chain_suppress], 0
    pop rdi
    call obj_decref
.tph_no_exc:
    mov rax, [rbp - TPH_SAVED]
    mov [gs:ThreadState.current_exception], rax
    pop rax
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
;; traceback_print(rdi = exception)
;; Prints the CPython-shaped report for an uncaught exception, on stderr.
;; ============================================================================

;; ============================================================================
;; tb_print_notes(rdi = the exception) -> nothing
;;
;; PEP 678's notes, one per line, immediately after the exception line -- which
;; is where CPython's print_exception_notes puts them.  tb_print_one recurses
;; for the cause and context chain, so a note on a chained exception prints at
;; its own level with nothing further to do.
;;
;; __notes__ is read straight out of the instance dict rather than through
;; exc_getattr.  This runs while an exception is being REPORTED: a getattr walk
;; could reach a class attribute that is not this exception's, and could run
;; Python and raise a second one underneath the first.  For the same reason
;; current_exception is put back exactly as it was -- a note whose str() raises
;; is skipped, not allowed to derail the report it is part of.
;;
;; A list or a tuple is iterated; anything else is printed as its repr, which
;; is what CPython's _safe_string arrives at for the same case.  list and tuple
;; share ob_size at +24 and ob_item at +40, so one loop serves both.
;; ============================================================================
TPN_NOTES equ 8
TPN_IDX   equ 16
TPN_N     equ 24
TPN_TMP   equ 32
TPN_EXC   equ 40            ; current_exception on entry, put back on the way out
TPN_FRAME equ 48            ; + 0 pushes = 48, 16-aligned

extern list_type
extern obj_repr
extern type_is_subtype

DEF_FUNC_LOCAL tb_print_notes, TPN_FRAME
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - TPN_EXC], rax
    mov qword [rbp - TPN_NOTES], 0

    mov rax, [rdi + PyExceptionObject.exc_dict]
    test rax, rax
    jz .tpn_out
    mov [rbp - TPN_TMP], rax
    CSTRING rdi, "__notes__"
    call str_from_cstr_heap
    test rax, rax
    jz .tpn_out
    mov [rbp - TPN_IDX], rax                ; the name, owned, briefly
    mov rdi, [rbp - TPN_TMP]
    mov rsi, rax
    call dict_get           ; err: a failure is dropped at .tpn_miss, once the name is released
    mov [rbp - TPN_NOTES], rax
    mov rdi, [rbp - TPN_IDX]
    call obj_decref

    mov rax, [rbp - TPN_NOTES]
    test rax, rax
    jz .tpn_miss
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
    ; A SUBCLASS of either is one, and keeps both offsets -- type_from_parts
    ; puts a subclass's own fields after tp_basicsize.  CPython iterates any
    ; sequence that is not a str or bytes; anything more exotic than these two
    ; takes the repr path here, because asking a Python __getitem__ from
    ; inside an exception report is the one thing this must not do.
    mov rax, [rbp - TPN_NOTES]
    mov rcx, [rax + PyListObject.ob_size]
    mov [rbp - TPN_N], rcx
    mov qword [rbp - TPN_IDX], 0
.tpn_loop:
    mov rcx, [rbp - TPN_IDX]
    cmp rcx, [rbp - TPN_N]
    jge .tpn_out
    mov rax, [rbp - TPN_NOTES]
    mov rax, [rax + PyListObject.ob_item]
    mov rdi, [rax + rcx*8]
    call obj_str                ; err: 0 checked below
    test rax, rax
    jz .tpn_next                            ; str() raised; skip this note
    mov [rbp - TPN_TMP], rax
    mov rdi, rax
    call tb_write_str
    mov rdi, [rbp - TPN_TMP]
    call obj_decref
    CSTRING rdi, `\n`
    call tb_write_cstr
.tpn_next:
    inc qword [rbp - TPN_IDX]
    jmp .tpn_loop

.tpn_repr:
    mov rdi, [rbp - TPN_NOTES]
    call obj_repr               ; err: 0 checked below
    test rax, rax
    jz .tpn_out
    mov [rbp - TPN_TMP], rax
    mov rdi, rax
    call tb_write_str
    mov rdi, [rbp - TPN_TMP]
    call obj_decref
    CSTRING rdi, `\n`
    call tb_write_cstr

.tpn_miss:
    ; No notes -- or the exception's dict could not be searched, and a report
    ; prints what it can.  The exception being reported is still the pending
    ; one here, so only something NEW is dropped: .tpn_out is about to write
    ; the old one back over it.
    mov rdi, [gs:ThreadState.current_exception]
    cmp rdi, [rbp - TPN_EXC]
    je .tpn_out
    test rdi, rdi
    jz .tpn_out
    call obj_decref
.tpn_out:
    mov rdi, [rbp - TPN_NOTES]
    XDECREF_V rdi, rcx
    mov rax, [rbp - TPN_EXC]
    mov [gs:ThreadState.current_exception], rax
    leave
    ret
END_FUNC tb_print_notes

TP_EXC   equ 8
TP_TB    equ 16
TP_TMP   equ 24
TP_LASTC equ 32          ; code object of the previous entry
TP_LASTL equ 40          ; line number of the previous entry
TP_CNT   equ 48          ; length of the current run of identical entries
TP_MSG   equ 56          ; a syntax error's msg, printed in place of str(exc)
TP_FRAME equ 72            ; + 1 push = 80, 16-aligned
;; traceback_print(rdi = exception) -> nothing
TPR_EXC   equ 8
TPR_SAVED equ 16
DEF_FUNC traceback_print, 16
    ; The report runs Python -- the exception's own __str__, a file's write --
    ; and what is being reported is usually still the exception in flight.
    ; It is taken out of the global for the duration, as everything that runs
    ; Python under a pending exception does (exc_fetch, src/eval.asm); callers
    ; that go on to release current_exception find it where they left it.
    mov [rbp - TPR_EXC], rdi
    extern exc_fetch
    extern exc_restore
    call exc_fetch
    mov [rbp - TPR_SAVED], rax
    mov qword [gs:ThreadState.tb_seen_n], 0
    mov rsi, [rbp - TPR_EXC]
    xor edi, edi
    call tb_print_one
    mov rdi, [rbp - TPR_SAVED]
    call exc_restore
    leave
    ret
END_FUNC traceback_print

;; ============================================================================
;; tb_print_one(rsi = exception) -> eax = 1 if printed, 0 if NULL or cycle
;; The body of traceback_print; tb_seen guards against a cycle in the
;; __cause__ / __context__ chain, which `raise e from e` otherwise turns
;; into unbounded recursion.
;; ============================================================================
DEF_FUNC tb_print_one, TP_FRAME
    push rbx
    mov rdi, rsi
    test rdi, rdi
    jz .tp_out
    mov [rbp - TP_EXC], rdi

    ; Already reported? then this is a cycle; stop here.
    mov rcx, [gs:ThreadState.tb_seen_n]
    xor edx, edx
.tp_seen_scan:
    cmp rdx, rcx
    jge .tp_seen_add
    cmp [gs:ThreadState.tb_seen + rdx*8], rdi
    je .tp_skip
    inc rdx
    jmp .tp_seen_scan
.tp_seen_add:
    cmp rcx, TB_SEEN_MAX
    jae .tp_seen_done
    mov [gs:ThreadState.tb_seen + rcx*8], rdi
    inc rcx
    mov [gs:ThreadState.tb_seen_n], rcx
.tp_seen_done:

    ; The unraisable hook reports one exception, not a chain -- see the flag.
    cmp qword [gs:ThreadState.tb_chain_suppress], 0
    jne .tp_header

    ; A __cause__ or __context__ is reported first, then the linking sentence.
    mov rax, [rdi + PyExceptionObject.exc_cause]
    test rax, rax
    jnz .tp_cause
    ; `raise X from ...` suppresses the implicit context.
    cmp qword [rdi + PyExceptionObject.exc_suppress], 0
    jne .tp_header
    mov rax, [rdi + PyExceptionObject.exc_context]
    test rax, rax
    jz .tp_header
    mov rsi, rax
    call tb_print_one
    test eax, eax
    jz .tp_header
    CSTRING rdi, `\nDuring handling of the above exception, another exception occurred:\n\n`
    call tb_write_cstr
    jmp .tp_header
.tp_cause:
    mov rsi, rax
    call tb_print_one
    test eax, eax
    jz .tp_header
    CSTRING rdi, `\nThe above exception was the direct cause of the following exception:\n\n`
    call tb_write_cstr

.tp_header:
    mov rdi, [rbp - TP_EXC]
    mov rax, [rdi + PyExceptionObject.exc_tb]
    test rax, rax
    jz .tp_body
    mov [rbp - TP_TB], rax
    mov qword [rbp - TP_LASTC], 0
    mov qword [rbp - TP_LASTL], -1
    mov qword [rbp - TP_CNT], 0
    CSTRING rdi, `Traceback (most recent call last):\n`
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
    mov rax, [rbx + PyTracebackObject.tb_lineno]
    cmp rax, [rbp - TP_LASTL]
    je .tp_samerun
.tp_newrun:
    mov rdi, [rbp - TP_CNT]
    cmp rdi, TB_RECURSIVE_CUTOFF
    jle .tp_run_reset
    push rbx
    call tb_print_repeated
    pop rbx
.tp_run_reset:
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov [rbp - TP_LASTC], rax
    mov rax, [rbx + PyTracebackObject.tb_lineno]
    mov [rbp - TP_LASTL], rax
    mov qword [rbp - TP_CNT], 0
.tp_samerun:
    inc qword [rbp - TP_CNT]
    cmp qword [rbp - TP_CNT], TB_RECURSIVE_CUTOFF
    jg .tp_next

    push rbx
    CSTRING rdi, `  File "`
    call tb_write_cstr
    pop rbx
    mov rax, [rbx + PyTracebackObject.tb_code]
    test rax, rax
    jz .tp_noname
    push rbx
    mov rdi, [rax + PyCodeObject.co_filename]
    call tb_write_str
    pop rbx
    push rbx
    CSTRING rdi, `", line `
    call tb_write_cstr
    pop rbx
    push rbx
    mov rdi, [rbx + PyTracebackObject.tb_lineno]
    call tb_write_dec
    pop rbx
    push rbx
    CSTRING rdi, ", in "
    call tb_write_cstr
    pop rbx
    push rbx
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov rdi, [rax + PyCodeObject.co_name]
    call tb_write_str
    pop rbx
    push rbx
    CSTRING rdi, `\n`
    call tb_write_cstr
    pop rbx
    mov rax, [rbx + PyTracebackObject.tb_code]
    mov rdi, [rax + PyCodeObject.co_filename]
    mov rsi, [rbx + PyTracebackObject.tb_lineno]
    mov rdx, rax
    mov rcx, [rbx + PyTracebackObject.tb_lasti]
    test rcx, rcx
    js .tp_neg_lasti
    sar rcx, 1                      ; byte offset -> code units
.tp_neg_lasti:
    push rbx
    call tb_write_source
    pop rbx
    jmp .tp_next
.tp_noname:
    push rbx
    CSTRING rdi, `?", line ?\n`
    call tb_write_cstr
    pop rbx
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
    mov rdi, [rbp - TP_EXC]
    mov rdi, [rdi + PyObject.ob_type]
    call tb_write_exc_typename

    mov rdi, [rbp - TP_MSG]
    test rdi, rdi
    jz .tp_str_exc
    ; A message of None prints nothing after the type (print_exception_message).
    lea rcx, [rel none_singleton]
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
    lea rdx, [rel str_type]
    cmp rcx, rdx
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
    jmp .tp_msg_done

.tp_msg_done:
.tp_newline:
    mov rdi, [rbp - TP_MSG]
    XDECREF_V rdi, rcx
    CSTRING rdi, `\n`
    call tb_write_cstr
    mov rdi, [rbp - TP_EXC]
    call tb_print_notes
    mov eax, 1                      ; something was printed
    pop rbx
    leave
    ret
.tp_skip:
.tp_out:
    xor eax, eax                    ; nothing printed: NULL, or a cycle
    pop rbx
    leave
    ret
END_FUNC tb_print_one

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
    extern obj_getattr_opt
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
    lea rcx, [rel none_singleton]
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
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    jne .sh_have_text
    mov rdi, rax
    call obj_decref
    xor eax, eax
.sh_have_text:
    mov [rbp - SH_TEXT], rax

    ; "  File "<filename>", line <lineno>"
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
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .shi_none
    V_IS_INT rax, rcx
    jae .shi_imm
    push rdx
    push rax
    mov rdi, rax
    extern int_fits_i64
    call int_fits_i64
    pop rdi
    pop rdx
    test eax, eax
    jz .shi_bad_obj
    push rdi
    sub rsp, 8
    extern int_to_i64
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
DEF_FUNC tb_write_obj_str, TWO_FRAME
    call obj_str                ; err: dropped below
    test rax, rax
    jz .two_fail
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
