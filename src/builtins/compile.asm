; builtins_compile.asm - builtin compile() and AST/audit helpers
;
; Split from compile.asm to stay under the 100 KiB hand-written file cap.
; Owns builtin_compile_fn, co_ast_builder, and comp_audit_compile.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern str_data_cmp
extern audit_emit_cstr2
extern bytes_from_data
extern comp_decode_bytes_source
extern comp_decode_filename
extern comp_extract_source_buf
extern comp_note_caller_future
extern compile_ast_input
extern compile_ast_raw
extern compile_source_ex
extern dict_get
extern exc_TypeError_type
extern exc_UnicodeEncodeError_type
extern exc_ValueError_type
extern exc_install
extern import_module
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_is_true
extern set_exception
extern str_from_cstr_heap
extern str_type

;; ============================================================================
;; co_ast_builder() -> rax = _ast._from_raw, borrowed, or 0 with an exception
;;
;; Looked up lazily and cached for the life of the process, the way
;; builtin_open_fn caches _io.open.  It cannot be resolved at startup:
;; builtins are built before the import system can run, and _ast is an
;; ordinary module in lib/.
;; ============================================================================
section .data
co_from_raw: dq 0
section .rodata
co_ast_mod:  db "_ast", 0
co_ast_attr: db "_from_raw", 0
PYCF_ONLY_AST equ 0x400
PYCF_TYPE_COMMENTS equ 0x1000
PYCF_ALLOW_TOP_LEVEL_AWAIT equ 0x2000
section .text

;; ============================================================================
;; co_ast_builder() -> rax = borrowed _ast._from_raw callable, or 0 on error
;; ============================================================================
CAB_KEY   equ 8             ; the name being looked up
CAB_MOD   equ 16            ; the _ast module, while its dict is read
CAB_S1    equ 24            ; spill slots, by nesting depth
CAB_FRAME equ 32            ; 16 + 8 slots + 8 pad, + 0 pushes = 32, 16-aligned

DEF_FUNC_LOCAL co_ast_builder, CAB_FRAME
    mov rax, [rel co_from_raw]
    test rax, rax
    jnz .cab_out

    ; The import must not inherit this call's keywords; compile() has already
    ; consumed them, so there is nothing to park.
    lea rdi, [rel co_ast_mod]
    call str_from_cstr_heap
    mov [rbp - CAB_KEY], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call import_module          ; err: its 0 is tested below, once the name is released
    mov [rbp - CAB_MOD], rax
    mov rdi, [rbp - CAB_KEY]
    call obj_decref
    mov rax, [rbp - CAB_MOD]
    test rax, rax
    jz .cab_fail

    lea rdi, [rel co_ast_attr]
    call str_from_cstr_heap
    mov [rbp - CAB_KEY], rax
    mov rdi, [rbp - CAB_MOD]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rax
    call dict_get           ; err: a 0 goes to .cab_fail either way, with whatever is pending
    mov [rbp - CAB_S1], rax
    mov rdi, [rbp - CAB_KEY]
    call obj_decref
    mov rdi, [rbp - CAB_MOD]
    call obj_decref             ; sys.modules keeps the module alive
    mov rax, [rbp - CAB_S1]
    V_TEST_PTR rax, rdx
    ja .cab_fail
    mov [rel co_from_raw], rax      ; cache owns ref from dict_get
.cab_out:
    leave
    ret

.cab_fail:
    xor eax, eax
    leave
    ret
END_FUNC co_ast_builder

; compile()'s parameter names, in signature order: builtin_compile_fn
; gathers its keywords against these.
section .rodata
co_kw_source:   db "source", 0
co_kw_filename: db "filename", 0
co_kw_mode:     db "mode", 0
co_kw_flags:    db "flags", 0
co_kw_inherit:  db "dont_inherit", 0
co_kw_optimize: db "optimize", 0
co_kw_fv:       db "_feature_version", 0
align 8
co_kw_names:
    dq co_kw_source, co_kw_filename, co_kw_mode, co_kw_flags, co_kw_inherit
    dq co_kw_optimize, co_kw_fv
CO_NSLOTS equ 7
section .text

;; ============================================================================
;; builtin_compile_fn(args, nargs) -> Value
;;   compile(source, filename, mode[, flags[, dont_inherit[, optimize]]])
;;
;; dont_inherit and optimize are accepted and ignored: there are no __future__
;; features to inherit here and no optimization levels to select.  flags is
;; read for one bit, PyCF_ONLY_AST, which is what ast.parse passes: with it
;; set the answer is the parse tree rather than a code object.
;;
;; A source that is neither str nor bytes may be an AST object, and
;; compile_ast_input in astload.asm is what compiles one.
;;
;; Every parameter may be passed by name, as CPython's are: ast.parse calls
;; compile(src, fn, mode, flags, _feature_version=n), and pytest's mark
;; expressions compile(tree, filename=..., mode="eval").  So the positional
;; arguments and the keywords are gathered into one six-slot array first, in
;; signature order, and everything below reads that.  A keyword not in the
;; signature -- _feature_version -- is ignored.  kw_names_pending is consumed
;; however this call ends, or it would name the next call's arguments.
;; ============================================================================

;; ============================================================================
;; comp_audit_compile(rdi = source Value, rsi = filename Value) -> eax = 0 or -1
;; Emits the CPython 3.12 "compile" audit event: text `str` sources are passed
;; as UTF-8 `bytes`, while `bytes` and AST sources are passed as-is.
;; Fails: -1
;; ============================================================================
CAC_FN    equ 8
CAC_TMP   equ 16
CAC_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC comp_audit_compile, CAC_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - CAC_FN], rsi
    mov qword [rbp - CAC_TMP], 0
    V_TEST_PTR rbx, rax
    ja .cac_emit
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .cac_emit
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, [rbx + PyStrObject.ob_size]
    call bytes_from_data
    mov [rbp - CAC_TMP], rax
    mov rbx, rax
.cac_emit:
    CSTRING rdi, "compile"
    mov rsi, rbx
    mov rdx, [rbp - CAC_FN]
    call audit_emit_cstr2       ; err: preserved across tmp decref below
    mov r12, rax
    mov rdi, [rbp - CAC_TMP]
    test rdi, rdi
    jz .cac_done
    call obj_decref
.cac_done:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_audit_compile

;; ============================================================================
;; co_raise_surrogate_err(rdi = str_obj, rsi = cp_pos) -> rax = 0
;; Raises UnicodeEncodeError('utf-8', str_obj, pos, end, 'surrogates not
;; allowed'), end being where the run of surrogates that starts at pos stops.
;; ============================================================================
CRS_ARGS  equ 40            ; 5 Values at [rbp-40 .. rbp-8]
CRS_FRAME equ 48            ; + 2 pushes = 64, 16-aligned
DEF_FUNC co_raise_surrogate_err, CRS_FRAME
    push rbx
    push r12
    mov rbx, rdi                ; str_obj
    mov r12, rsi                ; cp_pos
    CSTRING rdi, "utf-8"
    call str_from_cstr_heap
    mov [rbp - CRS_ARGS], rax
    mov [rbp - CRS_ARGS + 8], rbx
    mov rax, r12
    V_PACK_I64 rax, rcx
    mov [rbp - CRS_ARGS + 16], rax
    ; To the byte the surrogate starts at, then over the run of them.
    lea rsi, [rbx + PyStrObject.data]
    xor ecx, ecx                ; code points started so far, less one
    dec rcx
.crs_seek:
    mov al, [rsi]
    and al, 0xC0
    cmp al, 0x80
    je .crs_seek_next
    inc rcx
    cmp rcx, r12
    je .crs_run
.crs_seek_next:
    inc rsi
    jmp .crs_seek
.crs_run:
    inc rcx
    add rsi, 3
    cmp byte [rsi], 0xED        ; the NUL at the end stops this too
    jne .crs_end
    cmp byte [rsi + 1], 0xA0
    jae .crs_run
.crs_end:
    mov rax, rcx
    V_PACK_I64 rax, rcx
    mov [rbp - CRS_ARGS + 24], rax
    CSTRING rdi, "surrogates not allowed"
    call str_from_cstr_heap
    mov [rbp - CRS_ARGS + 32], rax
    lea rdi, [rel exc_UnicodeEncodeError_type]
    lea rsi, [rbp - CRS_ARGS]
    mov edx, 5
    call obj_call_n             ; err: checked below after releasing arg strs
    mov rbx, rax
    mov rdi, [rbp - CRS_ARGS]
    call obj_decref
    mov rdi, [rbp - CRS_ARGS + 32]
    call obj_decref
    test rbx, rbx
    jz .crs_done
    mov rdi, rbx
    call exc_install
.crs_done:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC co_raise_surrogate_err

;; ============================================================================
;; str_check_utf8(rdi = a str) -> rax = 0 when it can be written as UTF-8
;; Fails: -1, with UnicodeEncodeError for its first surrogate
;; ============================================================================
DEF_FUNC str_check_utf8
    mov rcx, [rdi + PyStrObject.ob_size]
    cmp rcx, [rdi + PyStrObject.ob_length]
    je .fine                    ; ASCII
    lea rdx, [rdi + PyStrObject.data]
    add rcx, rdx
    mov rsi, -1                 ; the character's index
.next:
    cmp rdx, rcx
    jae .fine
    movzx eax, byte [rdx]
    inc rdx
    mov r8d, eax
    and r8d, 0xC0
    cmp r8d, 0x80
    je .next
    inc rsi
    cmp eax, 0xED
    jne .next
    cmp byte [rdx], 0xA0
    jb .next
    call co_raise_surrogate_err ; err: it always raises
    mov rax, -1
    leave
    ret
.fine:
    xor eax, eax
    leave
    ret
END_FUNC str_check_utf8

;; ============================================================================
;; comp_check_source(rdi = the source object, rsi = its characters,
;;                   rdx = how many bytes, ecx = 1 for a bytes-like)
;;   -> rax = 1
;; Fails: 0
;;
;; What compile(), exec() and eval() refuse before they parse anything: a NUL
;; in either kind, and in a str a surrogate, which UTF-8 cannot spell.
;; ============================================================================
CKS_LEN   equ 8
CKS_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
global comp_check_source
DEF_FUNC comp_check_source, CKS_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - CKS_LEN], rdx
    test ecx, ecx
    jnz .nul                            ; a bytes-like is decoded later
    cmp rdx, [rbx + PyStrObject.ob_length]
    je .nul                             ; pure ASCII has no surrogates
    xor ecx, ecx                        ; byte offset
    xor r8d, r8d                        ; code-point index
.scan:
    cmp rcx, rdx
    jae .nul
    movzx eax, byte [r12 + rcx]
    mov r9d, eax
    and r9d, 0xC0
    cmp r9d, 0x80
    je .next                            ; inside a character
    inc r8
    cmp al, 0xED
    jne .next
    cmp byte [r12 + rcx + 1], 0xA0
    jb .next
    mov rdi, rbx
    lea rsi, [r8 - 1]
    call co_raise_surrogate_err         ; err: its 0 is ours
    jmp .out
.next:
    inc rcx
    jmp .scan
.nul:
    mov rdi, r12
    mov rsi, [rbp - CKS_LEN]
    extern comp_check_nul_str
    call comp_check_nul_str             ; err: its 0 is ours
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_check_source

;; ============================================================================
;; builtin_compile_fn(args, nargs) -> Value
;;   compile(source, filename, mode[, flags[, dont_inherit[, optimize]]])
;; Fails: 0
;; ============================================================================
CO_ARGS   equ 8
CO_NARGS  equ 16
CO_MODE   equ 24
CO_FLAGS  equ 32
CO_NPOS   equ 40
CO_RAW    equ 48         ; the raw tree, while _ast._from_raw runs on it
CO_KWNAMES equ 56        ; the pending keyword names, while they are scanned
CO_KWI    equ 64
CO_SRC    equ 72         ; the source bytes, str or bytes: only the two
CO_SRCLEN equ 80         ;   fields differ, and the offsets differ with them
CO_KWJ    equ 88         ; which signature name a keyword is being tried at
CO_SLOTS  equ 152        ; the seven arguments, at -152 .. -104
CO_OLDOPT equ 160        ; saved ThreadState.comp_optimize_override
CO_NEWOPT equ 168        ; parsed optimize override (0 = inherit, 1/2/3 = 0/1/2)
CO_OLDFUT equ 176        ; saved ThreadState.comp_inherit_future
CO_DONTINH equ 184       ; parsed dont_inherit boolean (0/1)
CO_DEC    equ 192        ; decoded PyStrObject* for PEP 263 bytes source, or 0
CO_ISBYTES equ 200       ; 1 if source was bytes, 0 otherwise
CO_OWNFN  equ 208        ; owned PyStrObject* filename from comp_decode_filename
CO_FV     equ 216        ; parsed _feature_version (minor, default 12)
CO_S1     equ 240           ; spill slots, by nesting depth
CO_FRAME  equ 248           ; 232 + 16 slots, + 3 pushes = 272, 16-aligned
DEF_FUNC builtin_compile_fn, CO_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - CO_ARGS], rdi
    mov [rbp - CO_NARGS], rsi
    mov qword [rbp - CO_FLAGS], 0
    mov qword [rbp - CO_NEWOPT], 0
    mov qword [rbp - CO_DONTINH], 0
    mov qword [rbp - CO_DEC], 0
    mov qword [rbp - CO_ISBYTES], 0
    mov qword [rbp - CO_OWNFN], 0
    mov rax, [gs:ThreadState.comp_optimize_override]
    mov [rbp - CO_OLDOPT], rax
    mov rax, [gs:ThreadState.comp_inherit_future]
    mov [rbp - CO_OLDFUT], rax
    xor eax, eax
.co_clear:
    mov qword [rbp - CO_SLOTS + rax*8], 0
    inc eax
    cmp eax, CO_NSLOTS
    jb .co_clear

    ; The keywords sit after the positional arguments and are named in order
    ; by kw_names_pending.
    mov [rbp - CO_NPOS], rsi
    mov qword [rbp - CO_KWNAMES], 0
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .co_positional
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - CO_KWNAMES], rax
    mov rcx, [rax + PyTupleObject.ob_size]
    sub [rbp - CO_NPOS], rcx

.co_positional:
    mov rcx, [rbp - CO_NPOS]
    cmp rcx, 6                          ; _feature_version is keyword-only
    ja .bad_nargs
    mov rdx, [rbp - CO_ARGS]
    xor eax, eax
.co_copy_pos:
    cmp rax, rcx
    jae .co_keywords
    mov r8, [rdx + rax*8]
    mov [rbp - CO_SLOTS + rax*8], r8
    inc rax
    jmp .co_copy_pos

.co_keywords:
    ; Each keyword against each signature name.  The index lives in the frame
    ; because ap_strcmp is a call.
    cmp qword [rbp - CO_KWNAMES], 0
    je .co_have_args
    mov qword [rbp - CO_KWI], 0
.co_kw_loop:
    mov rax, [rbp - CO_KWNAMES]
    mov rcx, [rbp - CO_KWI]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .co_have_args
    mov qword [rbp - CO_KWJ], 0
.co_kw_name:
    mov rax, [rbp - CO_KWNAMES]
    mov rcx, [rbp - CO_KWI]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdx, [rax + rcx*8]
    lea rdi, [rdx + PyStrObject.data]
    lea rax, [rel co_kw_names]
    mov rcx, [rbp - CO_KWJ]
    mov rsi, [rax + rcx*8]
    call str_data_cmp
    test eax, eax
    jz .co_kw_match
    inc qword [rbp - CO_KWJ]
    cmp qword [rbp - CO_KWJ], CO_NSLOTS
    jb .co_kw_name
    jmp .co_kw_next                     ; not compile()'s: ignored
.co_kw_match:
    mov rcx, [rbp - CO_KWJ]
    cmp qword [rbp - CO_SLOTS + rcx*8], 0
    jne .bad_dup_arg
    mov rax, [rbp - CO_NPOS]
    add rax, [rbp - CO_KWI]
    mov rdx, [rbp - CO_ARGS]
    mov rax, [rdx + rax*8]
    mov [rbp - CO_SLOTS + rcx*8], rax
.co_kw_next:
    inc qword [rbp - CO_KWI]
    jmp .co_kw_loop

.co_have_args:
    ; source, filename and mode are required.
    cmp qword [rbp - CO_SLOTS], 0
    je .bad_nargs
    cmp qword [rbp - CO_SLOTS + 8], 0
    je .bad_nargs
    cmp qword [rbp - CO_SLOTS + 16], 0
    je .bad_nargs

    ; flags, by position or by name.  obj_as_index can reach a heap integer
    ; and clobber every caller-saved register, which under INT_STRESS=1 is
    ; every value of eight or more -- so nothing is held in one across it.
    mov rdi, [rbp - CO_SLOTS + 24]
    test rdi, rdi
    jz .co_have_flags
    call obj_as_index
    ERR_M1 .propagate
    mov rcx, ~0x1FE7610
    test rax, rcx
    jnz .bad_flags
    mov [rbp - CO_FLAGS], rax
.co_have_flags:
    ; optimize (slot 5): default -1 (use interpreter's -O), or 0/1/2.
    ; Kept in CO_NEWOPT until after the audit callback so hooks never inherit it.
    mov rdi, [rbp - CO_SLOTS + 40]
    test rdi, rdi
    jz .co_opt_default
    call obj_as_index
    ERR_M1 .propagate
    cmp rax, -1
    jl .bad_optimize
    cmp rax, 2
    jg .bad_optimize
    inc rax                             ; -1->0, 0->1, 1->2, 2->3
    mov [rbp - CO_NEWOPT], rax
    jmp .co_have_opt
.co_opt_default:
    mov qword [rbp - CO_NEWOPT], 0
.co_have_opt:
    ; _feature_version (slot 6, keyword-only): -1 or omitted => 12.
    mov qword [rbp - CO_FV], 12
    mov rdi, [rbp - CO_SLOTS + 48]
    test rdi, rdi
    jz .co_have_fv
    call obj_as_index
    ERR_M1 .propagate
    test rax, rax
    jl .co_have_fv
    mov [rbp - CO_FV], rax
.co_have_fv:
    mov rbx, [rbp - CO_SLOTS]           ; source
    mov r12, [rbp - CO_SLOTS + 8]       ; filename
    mov r13, [rbp - CO_SLOTS + 16]      ; mode

    ; All three are Values, and an int or float immediate has no ob_type to
    ; read -- compile(1, "a", "exec") dereferenced the number.  V_TEST_PTR
    ; rejects NULL and both immediate kinds in one compare.
    V_TEST_PTR rbx, rax
    ja .bad_source
    mov rdi, rbx
    lea rsi, [rbp - CO_SRCLEN]
    call comp_extract_source_buf        ; err: rax==0 && rdx!=0 jumps to .propagate
    test rax, rax
    jnz .co_got_buf
    test rdx, rdx
    jnz .propagate
    ; Perhaps an AST object; compile_ast_input decides once filename/mode pass.
    mov qword [rbp - CO_SRC], 0
    jmp .co_have_src
.co_got_buf:
    mov [rbp - CO_SRC], rax
    mov [rbp - CO_ISBYTES], rdx
.co_have_src:
    mov rdi, r12
    call comp_decode_filename
    ERR_NULL .propagate
    mov [rbp - CO_OWNFN], rax
    mov r12, rax
    lea rcx, [rel str_type]
    V_TEST_PTR r13, rax
    ja .bad_mode
    mov rax, [r13 + PyObject.ob_type]
    cmp rax, rcx
    jne .bad_mode

    ; "eval", "exec" or "single".  Interactive echo is not reproducible here --
    ; apython has no PRINT_EXPR -- so "single" compiles as "exec", and differs
    ; only in the AST root PyCF_ONLY_AST hands back.
    mov ecx, CMODE_EXEC
    cmp qword [r13 + PyStrObject.ob_size], 4
    jne .check_single
    mov eax, [r13 + PyStrObject.data]
    cmp eax, 'eval'
    je .mode_eval
    cmp eax, 'exec'
    je .have_mode
    jmp .unsupported_mode
.mode_eval:
    mov ecx, CMODE_EVAL
    jmp .have_mode
.check_single:
    cmp qword [r13 + PyStrObject.ob_size], 9
    jne .check_single6
    ; "func_type": `(int, str) -> bool`, the stub-file signature form.
    mov eax, [r13 + PyStrObject.data]
    cmp eax, 'func'
    jne .unsupported_mode
    cmp byte [r13 + PyStrObject.data + 4], '_'
    jne .unsupported_mode
    mov eax, [r13 + PyStrObject.data + 5]
    cmp eax, 'type'
    jne .unsupported_mode
    mov ecx, CMODE_FUNC_TYPE
    jmp .have_mode
.check_single6:
    cmp qword [r13 + PyStrObject.ob_size], 6
    jne .unsupported_mode
    mov eax, [r13 + PyStrObject.data]
    cmp eax, 'sing'
    jne .unsupported_mode
    mov eax, [r13 + PyStrObject.data + 2]
    cmp eax, 'ngle'
    jne .unsupported_mode
    mov ecx, CMODE_SINGLE
.have_mode:
    mov [rbp - CO_MODE], rcx
    mov rdi, [rbp - CO_SLOTS + 32]       ; dont_inherit
    test rdi, rdi
    jz .co_audit
    call obj_is_true
    ERR_M1 .propagate
    mov [rbp - CO_DONTINH], rax
.co_audit:
    ; Emit the compile audit event BEFORE publishing per-invocation optimize or
    ; future flags to ThreadState so audit hooks cannot observe or clobber them.
    mov rdi, rbx
    mov rsi, r12
    call comp_audit_compile
    ERR_M1 .propagate

    ; Re-save outer ThreadState settings in case the audit hook updated anything,
    ; then publish this compile()'s future flags and optimize override.
    mov rax, [gs:ThreadState.comp_optimize_override]
    mov [rbp - CO_OLDOPT], rax
    mov rax, [gs:ThreadState.comp_inherit_future]
    mov [rbp - CO_OLDFUT], rax
    cmp qword [rbp - CO_DONTINH], 0
    jne .co_no_inherit
    call comp_note_caller_future
    jmp .co_future_flags
.co_no_inherit:
    mov qword [gs:ThreadState.comp_inherit_future], 0
.co_future_flags:
    mov rax, [rbp - CO_FLAGS]
    and eax, CO_FUTURE_ANNOTATIONS | CO_FUTURE_BARRY_AS_BDFL | PYCF_ALLOW_TOP_LEVEL_AWAIT | PYCF_DONT_IMPLY_DEDENT | PYCF_ALLOW_INCOMPLETE_INPUT
    or [gs:ThreadState.comp_inherit_future], rax
    mov rax, [rbp - CO_NEWOPT]
    mov [gs:ThreadState.comp_optimize_override], rax

    cmp qword [rbp - CO_SRC], 0
    jne .co_text
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, [rbp - CO_MODE]
    mov r8, [rbp - CO_FLAGS]
    call compile_ast_input
    test rax, rax
    jz .propagate
    jmp .co_ret_ok
.co_text:
    mov rdi, rbx
    mov rsi, [rbp - CO_SRC]
    mov rdx, [rbp - CO_SRCLEN]
    mov rcx, [rbp - CO_ISBYTES]
    call comp_check_source
    ERR_NULL .propagate
    cmp qword [rbp - CO_ISBYTES], 0
    je .co_text_ready
    mov rdi, [rbp - CO_SRC]
    mov rsi, [rbp - CO_SRCLEN]
    mov rdx, r12
    xor ecx, ecx
    call comp_decode_bytes_source
    ERR_NULL .propagate
    cmp rax, 1
    je .co_text_ready
    mov [rbp - CO_DEC], rax
    lea rcx, [rax + PyStrObject.data]
    mov [rbp - CO_SRC], rcx
    mov rcx, [rax + PyStrObject.ob_size]
    mov [rbp - CO_SRCLEN], rcx
.co_text_ready:
    mov rdi, [rbp - CO_SRC]
    mov rsi, [rbp - CO_SRCLEN]
    mov rdx, r12
    mov rcx, [rbp - CO_MODE]
    test qword [rbp - CO_FLAGS], PYCF_ONLY_AST
    jnz .co_only_ast
    cmp qword [rbp - CO_MODE], CMODE_FUNC_TYPE
    je .func_type_needs_ast
    xor r8d, r8d
    mov r9, [rbp - CO_FV]
    call compile_source_ex
    test rax, rax
    jz .propagate
.co_ret_ok:
    mov [rbp - CO_S1], rax
    mov rdi, [rbp - CO_DEC]
    test rdi, rdi
    jz .co_done_no_dec
    call obj_decref
.co_done_no_dec:
    mov rdi, [rbp - CO_OWNFN]
    test rdi, rdi
    jz .co_done_no_fn
    call obj_decref
.co_done_no_fn:
    mov rax, [rbp - CO_S1]
    mov rcx, [rbp - CO_OLDOPT]
    mov [gs:ThreadState.comp_optimize_override], rcx
    mov rcx, [rbp - CO_OLDFUT]
    mov [gs:ThreadState.comp_inherit_future], rcx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.propagate:
    mov rdi, [rbp - CO_DEC]
    test rdi, rdi
    jz .co_prop_no_dec
    call obj_decref
.co_prop_no_dec:
    mov rdi, [rbp - CO_OWNFN]
    test rdi, rdi
    jz .co_prop_no_fn
    call obj_decref
.co_prop_no_fn:
    mov rcx, [rbp - CO_OLDOPT]
    mov [gs:ThreadState.comp_optimize_override], rcx
    mov rcx, [rbp - CO_OLDFUT]
    mov [gs:ThreadState.comp_inherit_future], rcx
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret

.co_only_ast:
    ; The parse tree, not a code object.  _ast is imported here rather than at
    ; startup for the reason builtin_open_fn gives about _io: builtins are
    ; built before the import system can run.
    xor r8d, r8d
    test qword [rbp - CO_FLAGS], PYCF_TYPE_COMMENTS
    jz .co_no_tc
    mov r8d, 1
.co_no_tc:
    mov r9, [rbp - CO_FV]
    call compile_ast_raw
    test rax, rax
    jz .propagate
    mov [rbp - CO_S1], rax
    call co_ast_builder
    test rax, rax
    jz .co_no_builder
    mov rdi, rax
    mov rsi, [rbp - CO_S1]
    mov [rbp - CO_RAW], rsi
    lea rsi, [rbp - CO_RAW]
    mov edx, 1
    ; The walk is Python and recurses with the tree.
    sub qword [gs:ThreadState.recursion_depth], COMP_PY_LEVELS
    call obj_call_n             ; err: .propagate, below
    add qword [gs:ThreadState.recursion_depth], COMP_PY_LEVELS
    mov [rbp - CO_S1], rax
    mov rdi, [rbp - CO_RAW]
    call obj_decref
    mov rax, [rbp - CO_S1]
    test rax, rax
    jz .propagate               ; a pointer is its own Value, as compile_source's
    jmp .co_ret_ok
.co_no_builder:
    mov rdi, [rbp - CO_S1]
    call obj_decref
    jmp .propagate

    ; The argument refusals.  Nothing is held at any of them -- every
    ; argument is the caller's -- so each records its exception and leaves
    ; through .propagate, as a failed compile does.
.bad_nargs:
    FAIL exc_TypeError_type, "compile() takes 3 to 6 arguments", .propagate
.bad_source:
    FAIL exc_TypeError_type, "compile() arg 1 must be a string, bytes or AST object", .propagate
.bad_filename:
    FAIL exc_TypeError_type, "compile() arg 2 must be a string", .propagate
.bad_mode:
    CSTRING rdi, `compile() argument 'mode' must be str, not \x02`
    mov rsi, r13
    extern set_type_error_with_name
    call set_type_error_with_name
    jmp .propagate
.unsupported_mode:
    FAIL exc_ValueError_type, "compile() mode must be 'exec', 'eval' or 'single'", .propagate
.func_type_needs_ast:
    FAIL exc_ValueError_type, "compile() mode 'func_type' requires flag PyCF_ONLY_AST", .propagate
.bad_optimize:
    FAIL exc_ValueError_type, "compile(): invalid optimize value", .propagate
.bad_flags:
    FAIL exc_ValueError_type, "compile(): unrecognised flags", .propagate
.bad_dup_arg:
    FAIL exc_TypeError_type, "argument for compile() given by name and position", .propagate
END_FUNC builtin_compile_fn

