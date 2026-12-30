; warningsmod.asm - native `_warnings` built-in module
;
; Implements CPython's C _warnings interface: warn(), warn_explicit(),
; _filters_mutated(), _acquire_lock(), _release_lock(), _warn_resource(),
; and module state (filters, _defaultaction, _onceregistry).

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "opcodes.inc"
%include "sync.inc"

extern str_data_cmp
extern ap_memcmp
extern dict_new
extern dict_get
extern dict_get_quiet
extern dict_set
extern dict_set_str
extern dict_clear_all
extern list_new
extern list_append
extern tuple_new
extern module_new
extern builtin_func_new
extern builtin_func_new_kw
extern str_from_cstr_heap
extern str_new_heap
extern obj_decref
extern obj_str
extern obj_is_true
extern obj_as_index
extern obj_call_n
extern obj_getattr_opt
extern obj_richcompare_bool
extern get_iterator_opt
extern import_module
extern int_to_i64
extern int_type
extern str_type
extern dict_type
extern tuple_type
extern list_type
extern type_type
extern bool_true
extern type_is_subtype
extern builtin_issubclass
extern math_bind_kw_named
extern set_exception
extern exc_install
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_AttributeError_type
extern exc_RuntimeError_type
extern exc_Warning_type
extern exc_UserWarning_type
extern exc_DeprecationWarning_type
extern exc_PendingDeprecationWarning_type
extern exc_ImportWarning_type
extern exc_ResourceWarning_type
extern code_addr2line
extern pc_is_dynload_path

section .text

;; ============================================================================
;; wm_bytes_contains(rdi = hay, rsi = hlen, rdx = needle, rcx = nlen) -> eax
;; Returns 1 if needle occurs in hay, else 0.
;; ============================================================================
DEF_FUNC_BARE_LOCAL wm_bytes_contains
    cmp rcx, rsi
    ja .no
    test rcx, rcx
    jz .yes
    sub rsi, rcx                ; last valid start index
    xor r8d, r8d
.outer:
    cmp r8, rsi
    ja .no
    xor r9d, r9d
.inner:
    cmp r9, rcx
    jae .yes
    lea r10, [r8 + r9]
    movzx eax, byte [rdi + r10]
    cmp al, byte [rdx + r9]
    jne .next
    inc r9
    jmp .inner
.next:
    inc r8
    jmp .outer
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC wm_bytes_contains

;; ============================================================================
;; wm_is_internal_filename(rdi = PyStrObject*, esi = skip_io) -> eax = 0 or 1
;; True for importlib/_bootstrap frames, lib/_sqlite3.py, and (when skip_io!=0)
;; lib/_io.py.
;; ============================================================================
WIF_STR   equ 8
WIF_SIO   equ 16
WIF_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL wm_is_internal_filename, WIF_FRAME
    test rdi, rdi
    jz .no
    mov [rbp - WIF_STR], rdi
    mov [rbp - WIF_SIO], rsi
    ; Check "importlib" and "_bootstrap"
    lea rdi, [rdi + PyStrObject.data]
    mov rax, [rbp - WIF_STR]
    mov rsi, [rax + PyStrObject.ob_size]
    lea rdx, [rel wm_s_importlib]
    mov ecx, 9
    call wm_bytes_contains
    test eax, eax
    jz .chk_sqlite
    mov rax, [rbp - WIF_STR]
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rax + PyStrObject.ob_size]
    lea rdx, [rel wm_s_bootstrap]
    mov ecx, 10
    call wm_bytes_contains
    test eax, eax
    jnz .yes
.chk_sqlite:
    mov rax, [rbp - WIF_STR]
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rax + PyStrObject.ob_size]
    lea rdx, [rel wm_s_sqlite3_py]
    call pc_is_dynload_path
    test eax, eax
    jnz .yes
    cmp qword [rbp - WIF_SIO], 0
    je .no
    mov rax, [rbp - WIF_STR]
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rax + PyStrObject.ob_size]
    lea rdx, [rel wm_s_io_py]
    call pc_is_dynload_path
    test eax, eax
    jnz .yes
.no:
    xor eax, eax
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
END_FUNC wm_is_internal_filename

;; ============================================================================
;; wm_matches_skip_prefixes(rdi = PyStrObject* filename, rsi = tuple or 0)
;;   -> eax = 1 if filename starts with any str prefix in tuple, else 0.
;; ============================================================================
WMP_FN    equ 8
WMP_TUP   equ 16
WMP_I     equ 24
WMP_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL wm_matches_skip_prefixes, WMP_FRAME
    test rsi, rsi
    jz .no
    test rdi, rdi
    jz .no
    mov [rbp - WMP_FN], rdi
    mov [rbp - WMP_TUP], rsi
    mov qword [rbp - WMP_I], 0
.loop:
    mov rcx, [rbp - WMP_TUP]
    mov rax, [rbp - WMP_I]
    cmp rax, [rcx + PyTupleObject.ob_size]
    jae .no
    mov rdx, [rcx + PyTupleObject.ob_item]
    mov rdx, [rdx + rax*8]      ; prefix PyStrObject*
    inc qword [rbp - WMP_I]
    mov r8, [rbp - WMP_FN]
    mov r9, [rdx + PyStrObject.ob_size]
    cmp r9, [r8 + PyStrObject.ob_size]
    ja .loop
    test r9, r9
    jz .yes
    lea rdi, [r8 + PyStrObject.data]
    lea rsi, [rdx + PyStrObject.data]
    mov rdx, r9
    call ap_memcmp
    test eax, eax
    jz .yes
    jmp .loop
.yes:
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC wm_matches_skip_prefixes

;; ============================================================================
;; wm_frame_lineno(rdi = PyFrame*) -> eax = lineno (int32)
;; ============================================================================
WFL_FRM   equ 8
WFL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL wm_frame_lineno, WFL_FRAME
    mov [rbp - WFL_FRM], rdi
    mov rax, [rdi + PyFrame.code]
    test rax, rax
    jz .one
    mov rsi, [rdi + PyFrame.disp_ip]
    test rsi, rsi
    jnz .have_ip
    mov rsi, [rdi + PyFrame.instr_ptr]
.have_ip:
    test rsi, rsi
    jz .first
    lea rdx, [rax + PyCodeObject.co_code]
    sub rsi, rdx
    js .first
    shr rsi, 1
    mov rdi, rax
    call code_addr2line
    test eax, eax
    jg .done
.first:
    mov rcx, [rbp - WFL_FRM]
    mov rcx, [rcx + PyFrame.code]
    mov eax, [rcx + PyCodeObject.co_firstlineno]
    jmp .done
.one:
    mov eax, 1
.done:
    leave
    ret
END_FUNC wm_frame_lineno

;; ============================================================================
;; wm_strip_py_suffix(rdi = owned PyStrObject*) -> rax = owned PyStrObject*
;; If s ends with ".py", returns a new str without the last 3 bytes (decrefs s).
;; Otherwise returns s unchanged.
;; ============================================================================
WSP_STR   equ 8
WSP_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL wm_strip_py_suffix, WSP_FRAME
    mov [rbp - WSP_STR], rdi
    V_TEST_PTR rdi, rax
    ja .keep
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .keep
    mov rcx, [rdi + PyStrObject.ob_size]
    cmp rcx, 3
    jb .keep
    lea rdx, [rdi + PyStrObject.data]
    cmp byte [rdx + rcx - 3], '.'
    jne .keep
    cmp byte [rdx + rcx - 2], 'p'
    jne .keep
    cmp byte [rdx + rcx - 1], 'y'
    jne .keep
    sub rcx, 3
    mov rdi, rdx
    mov rsi, rcx
    call str_new_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - WSP_STR]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
.keep:
    mov rax, [rbp - WSP_STR]
    leave
    ret
END_FUNC wm_strip_py_suffix

;; ============================================================================
;; wm_get_or_init_registry(rdi = dict) -> rax = owned registry dict (or 0)
;; Fails: 0
;; Looks up dict["__warningregistry__"]; creates and stores {} if absent.
;; ============================================================================
WGR_DICT  equ 8
WGR_KEY   equ 16
WGR_REG   equ 24
WGR_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL wm_get_or_init_registry, WGR_FRAME
    mov [rbp - WGR_DICT], rdi
    lea rdi, [rel wm_s_warnreg]
    call str_from_cstr_heap
    mov [rbp - WGR_KEY], rax
    mov rdi, [rbp - WGR_DICT]
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .fail_key
    test rax, rax
    jnz .have
    call dict_new
    mov [rbp - WGR_REG], rax
    mov rdi, [rbp - WGR_DICT]
    mov rsi, [rbp - WGR_KEY]
    mov rdx, rax
    call dict_set
    ERR_M1 .fail_both
    mov rdi, [rbp - WGR_KEY]
    call obj_decref
    mov rax, [rbp - WGR_REG]
    leave
    ret
.have:
    mov [rbp - WGR_REG], rax
    mov rdi, [rbp - WGR_KEY]
    call obj_decref
    mov rax, [rbp - WGR_REG]
    leave
    ret
.fail_both:
    mov rdi, [rbp - WGR_REG]
    call obj_decref
.fail_key:
    mov rdi, [rbp - WGR_KEY]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC wm_get_or_init_registry

;; ============================================================================
;; wm_find_caller(rdi = stacklevel, rsi = skip_prefixes or 0, edx = skip_io,
;;                rcx = out[4]: filename, lineno_i64, module, registry)
;;   -> eax = 1 on success, 0 on error
;; Fails: 0
;; ============================================================================
WFC_SL    equ 8
WFC_SKIP  equ 16
WFC_SIO   equ 24
WFC_OUT   equ 32
WFC_FRM   equ 40
WFC_GLB   equ 48
WFC_FN    equ 56
WFC_MOD   equ 64
WFC_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL wm_find_caller, WFC_FRAME
    mov [rbp - WFC_SL], rdi
    mov [rbp - WFC_SKIP], rsi
    mov [rbp - WFC_SIO], rdx
    mov [rbp - WFC_OUT], rcx

    mov rax, [gs:ThreadState.eval_saved_r12]
    mov [rbp - WFC_FRM], rax

    ; When skip_io != 0, first skip past lib/_io.py finalization frames so
    ; ResourceWarning attributes directly to the user site (or sys:1).
    cmp qword [rbp - WFC_SIO], 0
    je .walk_start
.skip_io_loop:
    mov rax, [rbp - WFC_FRM]
    test rax, rax
    jz .no_frame
    mov rcx, [rax + PyFrame.code]
    test rcx, rcx
    jz .walk_start
    mov rdi, [rcx + PyCodeObject.co_filename]
    test rdi, rdi
    jz .walk_start
    lea rdi, [rdi + PyStrObject.data]
    mov rsi, [rcx + PyCodeObject.co_filename]
    mov rsi, [rsi + PyStrObject.ob_size]
    lea rdx, [rel wm_s_io_py]
    call pc_is_dynload_path
    test eax, eax
    jz .walk_start
    mov rax, [rbp - WFC_FRM]
    mov rax, [rax + PyFrame.prev_frame]
    mov [rbp - WFC_FRM], rax
    jmp .skip_io_loop

.walk_start:
    mov rax, [rbp - WFC_FRM]
    test rax, rax
    jz .no_frame

    ; Check if starting frame is internal (matching CPython's setup_context):
    ; if stacklevel <= 1 or is_internal_frame(f), step raw prev_frame links;
    ; otherwise skip internal and skip_file_prefixes frames at each step.
    cmp qword [rbp - WFC_SL], 1
    jle .raw_step
    mov rcx, [rax + PyFrame.code]
    test rcx, rcx
    jz .ext_step
    mov rdi, [rcx + PyCodeObject.co_filename]
    mov rsi, [rbp - WFC_SIO]
    call wm_is_internal_filename
    test eax, eax
    jnz .raw_step

.ext_step:
    dec qword [rbp - WFC_SL]
    cmp qword [rbp - WFC_SL], 0
    jle .have_frame
    mov rax, [rbp - WFC_FRM]
    test rax, rax
    jz .no_frame
    mov rax, [rax + PyFrame.prev_frame]
    mov [rbp - WFC_FRM], rax
.ext_skip:
    mov rax, [rbp - WFC_FRM]
    test rax, rax
    jz .no_frame
    mov rcx, [rax + PyFrame.code]
    test rcx, rcx
    jz .ext_step
    mov rdi, [rcx + PyCodeObject.co_filename]
    mov rsi, [rbp - WFC_SIO]
    call wm_is_internal_filename
    test eax, eax
    jnz .ext_next
    mov rax, [rbp - WFC_FRM]
    mov rcx, [rax + PyFrame.code]
    mov rdi, [rcx + PyCodeObject.co_filename]
    mov rsi, [rbp - WFC_SKIP]
    call wm_matches_skip_prefixes
    test eax, eax
    jz .ext_step
.ext_next:
    mov rax, [rbp - WFC_FRM]
    mov rax, [rax + PyFrame.prev_frame]
    mov [rbp - WFC_FRM], rax
    jmp .ext_skip

.raw_step:
    dec qword [rbp - WFC_SL]
    cmp qword [rbp - WFC_SL], 0
    jle .have_frame
    mov rax, [rbp - WFC_FRM]
    test rax, rax
    jz .no_frame
    mov rax, [rax + PyFrame.prev_frame]
    mov [rbp - WFC_FRM], rax
    jmp .raw_step

.have_frame:
    mov rax, [rbp - WFC_FRM]
    test rax, rax
    jz .no_frame
    mov rcx, [rax + PyFrame.globals]
    mov [rbp - WFC_GLB], rcx
    mov rdx, [rax + PyFrame.code]
    mov rdx, [rdx + PyCodeObject.co_filename]
    INCREF rdx
    mov [rbp - WFC_FN], rdx
    mov rdi, rax
    call wm_frame_lineno
    movsxd rax, eax
    mov rcx, [rbp - WFC_OUT]
    mov rdx, [rbp - WFC_FN]
    mov [rcx], rdx
    mov [rcx + 8], rax
    jmp .resolve_mod_reg

.no_frame:
    INTERP_GET rax, sys_module
    test rax, rax
    jz .no_frame_noglb
    mov rax, [rax + PyModuleObject.mod_dict]
.no_frame_noglb:
    mov [rbp - WFC_GLB], rax
    lea rdi, [rel wm_s_sys]
    call str_from_cstr_heap
    mov [rbp - WFC_FN], rax
    mov rcx, [rbp - WFC_OUT]
    mov [rcx], rax
    mov qword [rcx + 8], 1

.resolve_mod_reg:
    ; module = globals.get("__name__") or filename; strip ".py"
    mov rdi, [rbp - WFC_GLB]
    test rdi, rdi
    jz .mod_fallback
    lea rdi, [rel wm_s_dunder_name]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - WFC_GLB]
    mov rsi, rax
    call dict_get_quiet
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .mod_fallback
    ; If falsy (None or ""), fall back to filename
    mov [rbp - WFC_MOD], rax
    mov rdi, rax
    call obj_is_true
    ERR_M1 .fail_mod
    test eax, eax
    jnz .mod_have
    mov rdi, [rbp - WFC_MOD]
    DECREF_V rdi, rcx
.mod_fallback:
    mov rax, [rbp - WFC_FN]
    INCREF rax
    mov [rbp - WFC_MOD], rax
.mod_have:
    mov rdi, [rbp - WFC_MOD]
    call wm_strip_py_suffix
    mov [rbp - WFC_MOD], rax
    mov rcx, [rbp - WFC_OUT]
    mov [rcx + 16], rax

    ; registry = globals.setdefault("__warningregistry__", {})
    mov rdi, [rbp - WFC_GLB]
    test rdi, rdi
    jz .reg_none
    V_TEST_PTR rdi, rax
    ja .reg_none
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, dict_type
    jne .reg_none
    call wm_get_or_init_registry
    ERR_NULL .fail_fn_mod
    mov rcx, [rbp - WFC_OUT]
    mov [rcx + 24], rax
    mov eax, 1
    leave
    ret
.reg_none:
    LOAD_NONE rax
    INCREF rax
    mov rcx, [rbp - WFC_OUT]
    mov [rcx + 24], rax
    mov eax, 1
    leave
    ret
.fail_mod:
    mov rdi, [rbp - WFC_MOD]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WFC_FN]
    call obj_decref
    RET_NULL
    leave
    ret
.fail_fn_mod:
    mov rdi, [rbp - WFC_MOD]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WFC_FN]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC wm_find_caller

;; ============================================================================
;; wm_live_attr(rdi = attr_cstr, rsi = fallback_val, edx = is_filters)
;;   -> rax = owned Value (or 0 on error)
;; Fails: 0
;; Reads getattr(sys.modules["warnings"], attr_cstr), falling back when absent
;; or None.  When is_filters != 0, caches the last seen list in wm_last_filters.
;; ============================================================================
WLA_ATTR  equ 8
WLA_FB    equ 16
WLA_ISFLT equ 24
WLA_MOD   equ 32
WLA_KEY   equ 40
WLA_VAL   equ 48
WLA_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL wm_live_attr, WLA_FRAME
    mov [rbp - WLA_ATTR], rdi
    mov [rbp - WLA_FB], rsi
    mov [rbp - WLA_ISFLT], rdx

    INTERP_GET rax, sys_modules
    test rax, rax
    jz .use_fb
    lea rdi, [rel wm_s_warnings]
    call str_from_cstr_heap
    mov [rbp - WLA_KEY], rax
    INTERP_GET rdi, sys_modules
    mov rsi, rax
    call dict_get_quiet
    mov [rbp - WLA_MOD], rax
    mov rdi, [rbp - WLA_KEY]
    call obj_decref
    mov rax, [rbp - WLA_MOD]
    test rax, rax
    jz .use_fb
    LOAD_NONE rcx
    cmp rax, rcx
    je .dec_mod_fb

    mov rdi, [rbp - WLA_ATTR]
    call str_from_cstr_heap
    mov [rbp - WLA_KEY], rax
    mov rdi, [rbp - WLA_MOD]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked via current_exception after cleanup
    mov [rbp - WLA_VAL], rax
    mov rdi, [rbp - WLA_KEY]
    call obj_decref
    mov rdi, [rbp - WLA_MOD]
    DECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rax, [rbp - WLA_VAL]
    test rax, rax
    jz .use_fb
    cmp qword [rbp - WLA_ISFLT], 0
    je .ret_val
    LOAD_NONE rcx
    cmp rax, rcx
    je .ret_val
    ; Update per-interpreter wm_last_filters cache atomically; decref previous outside lock.
    INCREF_V rax, rcx
    RT_LOCK_GATED wm_state_lock
    mov rdx, [gs:ThreadState.interp]
    mov rdi, [rdx + InterpState.wm_last_filters]
    mov [rdx + InterpState.wm_last_filters], rax
    RT_UNLOCK_GATED wm_state_lock
    test rdi, rdi
    jz .ret_val
    DECREF_V rdi, rcx
.ret_val:
    mov rax, [rbp - WLA_VAL]
    leave
    ret
.dec_mod_fb:
    mov rdi, rax
    call obj_decref
.use_fb:
    cmp qword [rbp - WLA_ISFLT], 0
    je .fb_plain
    RT_LOCK_GATED wm_state_lock
    INTERP_GET rax, wm_last_filters
    test rax, rax
    jnz .fb_locked_inc
    mov rax, [rbp - WLA_FB]
.fb_locked_inc:
    INCREF_V rax, rcx
    RT_UNLOCK_GATED wm_state_lock
    leave
    ret
.fb_plain:
    mov rax, [rbp - WLA_FB]
    INCREF_V rax, rcx
    leave
    ret
.fail:
    mov rdi, [rbp - WLA_VAL]
    test rdi, rdi
    jz .fail_ret
    DECREF_V rdi, rcx
.fail_ret:
    RET_NULL
    leave
    ret
END_FUNC wm_live_attr

;; ============================================================================
;; wm_match_pattern(rdi = pattern Value, rsi = text PyStrObject*)
;;   -> eax = 1 match, 0 no match, -1 error
;; Fails: -1
;; ============================================================================
WMPAT_P   equ 8
WMPAT_TXT equ 16
WMPAT_KEY equ 24
WMPAT_FN  equ 32
WMPAT_ARG equ 40
WMPAT_FRAME equ 48              ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL wm_match_pattern, WMPAT_FRAME
    LOAD_NONE rax
    cmp rdi, rax
    je .yes
    mov [rbp - WMPAT_P], rdi
    mov [rbp - WMPAT_TXT], rsi
    lea rdi, [rel wm_s_match]
    call str_from_cstr_heap
    mov [rbp - WMPAT_KEY], rax
    mov rdi, [rbp - WMPAT_P]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked via current_exception after key decref
    mov [rbp - WMPAT_FN], rax
    mov rdi, [rbp - WMPAT_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_fn
    mov rax, [rbp - WMPAT_FN]
    test rax, rax
    jz .eq_fallback
    ; Call pattern.match(text)
    mov rcx, [rbp - WMPAT_TXT]
    mov [rbp - WMPAT_ARG], rcx
    mov rdi, rax
    lea rsi, [rbp - WMPAT_ARG]
    mov edx, 1
    call obj_call_n             ; err: ERR_NULL below after fn decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - WMPAT_FN]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_NULL .err
    LOAD_NONE rcx
    cmp rax, rcx
    je .res_no
    mov rdi, rax
    DECREF_V rdi, rcx
    jmp .yes
.res_no:
    mov rdi, rax
    call obj_decref
    xor eax, eax
    leave
    ret
.eq_fallback:
    mov rdi, [rbp - WMPAT_P]
    mov rsi, [rbp - WMPAT_TXT]
    mov edx, CMP_EQ
    call obj_richcompare_bool   ; err: returns -1 directly to caller
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
.fail_fn:
    mov rdi, [rbp - WMPAT_FN]
    test rdi, rdi
    jz .err
    DECREF_V rdi, rcx
.err:
    mov rax, -1
    leave
    ret
END_FUNC wm_match_pattern

;; ============================================================================
;; wm_unpack_filter5(rdi = item Value, rsi = out[5] Value*) -> eax = 1 ok, 0 err
;; Fails: 0
;; Unpacks a 5-element filter entry (tuple, list, or arbitrary iterable) into
;; out[0..4] as OWNED references.
;; ============================================================================
WUF_OUT   equ 8
WUF_ITER  equ 16
WUF_N     equ 24
WUF_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL wm_unpack_filter5, WUF_FRAME
    mov [rbp - WUF_OUT], rsi
    V_TEST_PTR rdi, rax
    ja .generic
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    je .tuple_fast
    IS_TYPE rax, list_type
    jne .generic
    cmp qword [rdi + PyListObject.ob_size], 5
    jne .bad_len
    mov rdx, [rdi + PyListObject.ob_item]
    jmp .copy5
.tuple_fast:
    cmp qword [rdi + PyTupleObject.ob_size], 5
    jne .bad_len
    mov rdx, [rdi + PyTupleObject.ob_item]
.copy5:
    xor ecx, ecx
.copy_loop:
    cmp ecx, 5
    jae .ok
    mov rax, [rdx + rcx*8]
    INCREF_V rax, r8
    mov [rsi + rcx*8], rax
    inc ecx
    jmp .copy_loop
.ok:
    mov eax, 1
    leave
    ret
.generic:
    call get_iterator_opt
    ERR_PENDING .fail
    test rax, rax
    jz .bad_len
    mov [rbp - WUF_ITER], rax
    mov qword [rbp - WUF_N], 0
.gen_loop:
    mov rdi, [rbp - WUF_ITER]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz .gen_done
    call rax
    test rax, rax
    jz .gen_done
    mov rcx, [rbp - WUF_N]
    cmp rcx, 5
    jae .gen_too_many
    mov rdx, [rbp - WUF_OUT]
    mov [rdx + rcx*8], rax
    inc qword [rbp - WUF_N]
    jmp .gen_loop
.gen_too_many:
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - WUF_ITER]
    call obj_decref
    jmp .gen_bad_cleanup
.gen_done:
    mov rdi, [rbp - WUF_ITER]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .gen_err_cleanup
    cmp qword [rbp - WUF_N], 5
    jne .gen_bad_cleanup
    mov eax, 1
    leave
    ret
.gen_bad_cleanup:
    SET_EXC exc_ValueError_type, "filter must be a 5-sequence"
.gen_err_cleanup:
    xor ecx, ecx
.clean_loop:
    cmp rcx, [rbp - WUF_N]
    jae .fail
    mov rdx, [rbp - WUF_OUT]
    mov rdi, [rdx + rcx*8]
    push rcx
    sub rsp, 8
    DECREF_V rdi, rax
    add rsp, 8
    pop rcx
    inc rcx
    jmp .clean_loop
.bad_len:
    FAIL exc_ValueError_type, "filter must be a 5-sequence", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC wm_unpack_filter5

;; ============================================================================
;; wm_find_action(rdi = text_str, rsi = category, rdx = module_str, rcx = lineno_i64)
;;   -> rax = owned action Value, or 0 on error
;; Fails: 0
;; ============================================================================
WFA_TXT   equ 8
WFA_CAT   equ 16
WFA_MOD   equ 24
WFA_LN    equ 32
WFA_FLTS  equ 40
WFA_ITER  equ 48
WFA_ITEM  equ 56
WFA_SLOT0 equ 96                ; 5 qwords at rbp-96 .. rbp-64
WFA_LNVAL equ 104
WFA_ARGS  equ 120               ; 2 qwords for issubclass call
WFA_FRAME equ 128               ; + 0 pushes = 128, 16-aligned
DEF_FUNC_LOCAL wm_find_action, WFA_FRAME
    mov [rbp - WFA_TXT], rdi
    mov [rbp - WFA_CAT], rsi
    mov [rbp - WFA_MOD], rdx
    mov [rbp - WFA_LN], rcx
    mov rax, rcx
    V_PACK_I64 rax, rdx
    mov [rbp - WFA_LNVAL], rax

    lea rdi, [rel wm_s_filters]
    mov rsi, [rel wm_filters]
    mov edx, 1
    call wm_live_attr
    ERR_NULL .fail_ln
    mov [rbp - WFA_FLTS], rax

    mov rdi, rax
    call get_iterator_opt
    ERR_PENDING .fail_flts
    test rax, rax
    jz .not_iter
    mov [rbp - WFA_ITER], rax

.loop:
    mov rdi, [rbp - WFA_ITER]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz .no_match
    call rax
    test rax, rax
    jz .no_match
    mov [rbp - WFA_ITEM], rax

    mov rdi, rax
    lea rsi, [rbp - WFA_SLOT0]
    call wm_unpack_filter5      ; err: checked below after item decref
    mov rdi, [rbp - WFA_ITEM]
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test eax, eax
    jz .fail_iter

    ; 1. msg pattern (slot 1)
    mov rdi, [rbp - WFA_SLOT0 + 8]
    mov rsi, [rbp - WFA_TXT]
    call wm_match_pattern
    ERR_M1 .fail_slots
    test eax, eax
    jz .next_slots

    ; 2. category (slot 2): None or issubclass(category, cat)
    mov rsi, [rbp - WFA_SLOT0 + 16]
    LOAD_NONE rax
    cmp rsi, rax
    je .chk_mod
    mov rdi, [rbp - WFA_CAT]
    mov [rbp - WFA_ARGS], rdi
    mov [rbp - WFA_ARGS + 8], rsi
    lea rdi, [rbp - WFA_ARGS]
    mov esi, 2
    call builtin_issubclass
    ERR_NULL .fail_slots
    lea rdx, [rel bool_true]
    cmp rax, rdx
    sete dl
    movzx edx, dl
    push rdx
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rax
    test eax, eax
    jz .next_slots

.chk_mod:
    ; 3. module pattern (slot 3)
    mov rdi, [rbp - WFA_SLOT0 + 24]
    mov rsi, [rbp - WFA_MOD]
    call wm_match_pattern
    ERR_M1 .fail_slots
    test eax, eax
    jz .next_slots

    ; 4. lineno (slot 4): ln == 0 or ln == lineno
    mov rdi, [rbp - WFA_SLOT0 + 32]
    mov rsi, V_INT(0)
    mov edx, CMP_EQ
    call obj_richcompare_bool
    ERR_M1 .fail_slots
    test eax, eax
    jnz .matched
    mov rdi, [rbp - WFA_SLOT0 + 32]
    mov rsi, [rbp - WFA_LNVAL]
    mov edx, CMP_EQ
    call obj_richcompare_bool
    ERR_M1 .fail_slots
    test eax, eax
    jnz .matched

.next_slots:
    xor ecx, ecx
.ns_loop:
    cmp ecx, 5
    jae .loop
    mov rdi, [rbp - WFA_SLOT0 + rcx*8]
    push rcx
    sub rsp, 8
    DECREF_V rdi, rax
    add rsp, 8
    pop rcx
    inc ecx
    jmp .ns_loop

.matched:
    ; Keep slot 0 (action), decref slots 1..4, iter, flts, lnval
    mov ecx, 1
.m_loop:
    cmp ecx, 5
    jae .m_done
    mov rdi, [rbp - WFA_SLOT0 + rcx*8]
    push rcx
    sub rsp, 8
    DECREF_V rdi, rax
    add rsp, 8
    pop rcx
    inc ecx
    jmp .m_loop
.m_done:
    mov rdi, [rbp - WFA_ITER]
    call obj_decref
    mov rdi, [rbp - WFA_FLTS]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WFA_LNVAL]
    DECREF_V rdi, rcx
    mov rax, [rbp - WFA_SLOT0]
    leave
    ret

.no_match:
    mov rdi, [rbp - WFA_ITER]
    call obj_decref
    mov rdi, [rbp - WFA_FLTS]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WFA_LNVAL]
    DECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_raw
    lea rdi, [rel wm_s_defaultaction]
    mov rsi, [rel wm_defaultaction]
    xor edx, edx
    call wm_live_attr           ; err: returns 0 directly to caller
    leave
    ret

.fail_slots:
    xor ecx, ecx
.fs_loop:
    cmp ecx, 5
    jae .fail_iter
    mov rdi, [rbp - WFA_SLOT0 + rcx*8]
    push rcx
    sub rsp, 8
    DECREF_V rdi, rax
    add rsp, 8
    pop rcx
    inc ecx
    jmp .fs_loop
.fail_iter:
    mov rdi, [rbp - WFA_ITER]
    call obj_decref
.fail_flts:
    mov rdi, [rbp - WFA_FLTS]
    DECREF_V rdi, rcx
.fail_ln:
    mov rdi, [rbp - WFA_LNVAL]
    DECREF_V rdi, rcx
.fail_raw:
    RET_NULL
    leave
    ret
.not_iter:
    SET_EXC exc_TypeError_type, "warnings.filters must be iterable"
    jmp .fail_flts
END_FUNC wm_find_action

;; ============================================================================
;; wm_already_warned(rdi = registry dict, rsi = key tuple, edx = should_set)
;;   -> eax = 1 if already warned, 0 if not, -1 on error
;; Fails: -1
;; ============================================================================
WAW_REG   equ 8
WAW_KEY   equ 16
WAW_SET   equ 24
WAW_VKEY  equ 32
WAW_VAL   equ 40
WAW_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL wm_already_warned, WAW_FRAME
    mov [rbp - WAW_REG], rdi
    mov [rbp - WAW_KEY], rsi
    mov [rbp - WAW_SET], rdx

    lea rdi, [rel wm_s_version]
    call str_from_cstr_heap
    mov [rbp - WAW_VKEY], rax
    mov rdi, [rbp - WAW_REG]
    mov rsi, rax
    call dict_get
    ERR_DICT_GET .fail_vkey
    test rax, rax
    jz .reset_ver

    ; Version must be exact int (not bool) equal to wm_filters_version
    mov [rbp - WAW_VAL], rax
    V_IS_INT rax, rcx
    jae .ver_imm
    V_TEST_PTR rax, rcx
    ja .ver_mismatch_dec
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, int_type
    jne .ver_mismatch_dec
    mov rdi, rax
    call int_to_i64
    cmp rax, [rel wm_filters_version]
    jne .ver_mismatch_dec
    jmp .ver_ok_dec
.ver_imm:
    V_TO_I64 rax
    cmp rax, [rel wm_filters_version]
    jne .ver_mismatch_dec
.ver_ok_dec:
    mov rdi, [rbp - WAW_VAL]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WAW_VKEY]
    call obj_decref

    ; Check registry.get(key)
    mov rdi, [rbp - WAW_REG]
    mov rsi, [rbp - WAW_KEY]
    call dict_get
    ERR_DICT_GET .err
    test rax, rax
    jz .not_seen
    mov [rbp - WAW_VAL], rax
    mov rdi, rax
    call obj_is_true            ; err: ERR_M1 below after val decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - WAW_VAL]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_M1 .err
    test eax, eax
    jnz .already
    jmp .not_seen

.ver_mismatch_dec:
    mov rdi, [rbp - WAW_VAL]
    DECREF_V rdi, rcx
.reset_ver:
    mov rdi, [rbp - WAW_REG]
    call dict_clear_all
    mov rax, [rel wm_filters_version]
    V_PACK_I64 rax, rcx
    mov [rbp - WAW_VAL], rax
    mov rdi, [rbp - WAW_REG]
    mov rsi, [rbp - WAW_VKEY]
    mov rdx, rax
    call dict_set               ; err: ERR_M1 below after key/val decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - WAW_VAL]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WAW_VKEY]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_M1 .err

.not_seen:
    cmp qword [rbp - WAW_SET], 0
    je .ret0
    mov rdi, [rbp - WAW_REG]
    mov rsi, [rbp - WAW_KEY]
    lea rdx, [rel bool_true]
    call dict_set
    ERR_M1 .err
.ret0:
    xor eax, eax
    leave
    ret
.already:
    mov eax, 1
    leave
    ret
.fail_vkey:
    mov rdi, [rbp - WAW_VKEY]
    call obj_decref
.err:
    mov rax, -1
    leave
    ret
END_FUNC wm_already_warned

;; ============================================================================
;; wm_check_module_globals_loader(rdi = module_globals dict) -> eax = 1 ok, 0 err
;; Fails: 0
;; Validates __loader__ and __spec__.loader in module_globals (gh-86298).
;; ============================================================================
WMG_GLB   equ 8
WMG_SPEC  equ 16
WMG_LDR   equ 24
WMG_SLDR  equ 32
WMG_HSPEC equ 40
WMG_KEY   equ 48
WMG_ARGS  equ 64                ; 2 args for internal warn call
WMG_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL wm_check_module_globals_loader, WMG_FRAME
    mov [rbp - WMG_GLB], rdi
    mov qword [rbp - WMG_SPEC], 0
    mov qword [rbp - WMG_LDR], 0
    mov qword [rbp - WMG_SLDR], 0
    mov qword [rbp - WMG_HSPEC], 0

    lea rdi, [rel wm_s_dunder_spec]
    call str_from_cstr_heap
    mov [rbp - WMG_KEY], rax
    mov rdi, [rbp - WMG_GLB]
    mov rsi, rax
    call dict_get               ; err: checked via current_exception after key decref
    mov [rbp - WMG_SPEC], rax
    mov rdi, [rbp - WMG_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    cmp qword [rbp - WMG_SPEC], 0
    je .get_ldr
    mov qword [rbp - WMG_HSPEC], 1

.get_ldr:
    lea rdi, [rel wm_s_dunder_loader]
    call str_from_cstr_heap
    mov [rbp - WMG_KEY], rax
    mov rdi, [rbp - WMG_GLB]
    mov rsi, rax
    call dict_get               ; err: checked via current_exception after key decref
    mov [rbp - WMG_LDR], rax
    mov rdi, [rbp - WMG_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail

    ; Is loader absent or None?
    mov rax, [rbp - WMG_LDR]
    test rax, rax
    jz .ldr_is_none
    LOAD_NONE rcx
    cmp rax, rcx
    jne .ldr_present

.ldr_is_none:
    cmp qword [rbp - WMG_HSPEC], 0
    je .ok
    mov rax, [rbp - WMG_SPEC]
    LOAD_NONE rcx
    cmp rax, rcx
    je .err_val
    lea rdi, [rel wm_s_loader]
    call str_from_cstr_heap
    mov [rbp - WMG_KEY], rax
    mov rdi, [rbp - WMG_SPEC]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked via current_exception after key decref
    mov [rbp - WMG_SLDR], rax
    mov rdi, [rbp - WMG_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rax, [rbp - WMG_SLDR]
    test rax, rax
    jz .err_attr
    LOAD_NONE rcx
    cmp rax, rcx
    je .err_val
    jmp .ok

.ldr_present:
    cmp qword [rbp - WMG_HSPEC], 0
    je .warn_missing
    mov rax, [rbp - WMG_SPEC]
    LOAD_NONE rcx
    cmp rax, rcx
    je .warn_missing
    lea rdi, [rel wm_s_loader]
    call str_from_cstr_heap
    mov [rbp - WMG_KEY], rax
    mov rdi, [rbp - WMG_SPEC]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked via current_exception after key decref
    mov [rbp - WMG_SLDR], rax
    mov rdi, [rbp - WMG_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rax, [rbp - WMG_SLDR]
    test rax, rax
    jz .warn_missing
    cmp rax, [rbp - WMG_LDR]
    je .ok
    ; DeprecationWarning: __loader__ != __spec__.loader
    lea rdi, [rel wm_s_ldr_mismatch]
    jmp .emit_dep
.warn_missing:
    lea rdi, [rel wm_s_ldr_missing]
.emit_dep:
    call str_from_cstr_heap
    mov [rbp - WMG_ARGS], rax
    lea rcx, [rel exc_DeprecationWarning_type]
    mov [rbp - WMG_ARGS + 8], rcx
    lea rdi, [rbp - WMG_ARGS]
    mov esi, 2
    call wm_warn_fn             ; err: ERR_NULL below after msg decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - WMG_ARGS]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .fail
    mov rdi, rax
    DECREF_V rdi, rcx
    jmp .ok

.err_val:
    SET_EXC exc_ValueError_type, "Module globals is missing a __spec__.loader"
    jmp .fail
.err_attr:
    SET_EXC exc_AttributeError_type, "Module globals is missing a __spec__.loader"
    jmp .fail
.ok:
    mov eax, 1
    jmp .cleanup
.fail:
    xor eax, eax
.cleanup:
    push rax
    sub rsp, 8
    mov rdi, [rbp - WMG_SLDR]
    test rdi, rdi
    jz .c1
    DECREF_V rdi, rcx
.c1:
    mov rdi, [rbp - WMG_LDR]
    test rdi, rdi
    jz .c2
    DECREF_V rdi, rcx
.c2:
    mov rdi, [rbp - WMG_SPEC]
    test rdi, rdi
    jz .c3
    DECREF_V rdi, rcx
.c3:
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC wm_check_module_globals_loader

;; ============================================================================
;; wm_lazycache(rdi = filename, rsi = module_globals) -> void (best effort)
;; Calls linecache.lazycache(filename, module_globals) and clears any error.
;; ============================================================================
WLC_FN    equ 8
WLC_GLB   equ 16
WLC_MOD   equ 24
WLC_ATTR  equ 32
WLC_CALL  equ 40
WLC_ARGS  equ 56                ; 2 args
WLC_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL wm_lazycache, WLC_FRAME
    mov [rbp - WLC_FN], rdi
    mov [rbp - WLC_GLB], rsi
    lea rdi, [rel wm_s_linecache]
    call str_from_cstr_heap
    mov [rbp - WLC_ATTR], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call import_module          ; err: best-effort, swallowed below
    mov [rbp - WLC_MOD], rax
    mov rdi, [rbp - WLC_ATTR]
    call obj_decref
    cmp qword [rbp - WLC_MOD], 0
    je .swallow
    lea rdi, [rel wm_s_lazycache]
    call str_from_cstr_heap
    mov [rbp - WLC_ATTR], rax
    mov rdi, [rbp - WLC_MOD]
    mov rsi, rax
    call obj_getattr_opt        ; err: best-effort, swallowed below
    mov [rbp - WLC_CALL], rax
    mov rdi, [rbp - WLC_ATTR]
    call obj_decref
    mov rdi, [rbp - WLC_MOD]
    call obj_decref
    cmp qword [rbp - WLC_CALL], 0
    je .swallow
    mov rax, [rbp - WLC_FN]
    mov [rbp - WLC_ARGS], rax
    mov rax, [rbp - WLC_GLB]
    mov [rbp - WLC_ARGS + 8], rax
    mov rdi, [rbp - WLC_CALL]
    lea rsi, [rbp - WLC_ARGS]
    mov edx, 2
    call obj_call_n             ; err: best-effort, swallowed below
    push rax
    sub rsp, 8
    mov rdi, [rbp - WLC_CALL]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .swallow
    mov rdi, rax
    DECREF_V rdi, rcx
    leave
    ret
.swallow:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.done:
    leave
    ret
END_FUNC wm_lazycache

;; ============================================================================
;; wm_set_type_err(rdi = prefix_cstr, rsi = val, rdx = suffix_cstr) -> void
;; Formats "<prefix><tp_name(val)><suffix>" (bounded) and sets TypeError.
;; ============================================================================
WTE_PRE   equ 8
WTE_NAME  equ 16
WTE_SUF   equ 24
WTE_BUF   equ 208               ; 184-byte bounded message buffer
WTE_FRAME equ 208               ; + 0 pushes = 208, 16-aligned
DEF_FUNC_LOCAL wm_set_type_err, WTE_FRAME
    extern rbt_append_cstr
    extern float_type
    mov [rbp - WTE_PRE], rdi
    mov [rbp - WTE_SUF], rdx
    V_IS_INT rsi, rcx
    jae .is_int
    V_IS_FLOAT rsi, rcx
    jb .is_flt
    mov rax, [rsi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_name]
    jmp .have_name
.is_int:
    lea rax, [rel int_type]
    mov rax, [rax + PyTypeObject.tp_name]
    jmp .have_name
.is_flt:
    lea rax, [rel float_type]
    mov rax, [rax + PyTypeObject.tp_name]
.have_name:
    mov [rbp - WTE_NAME], rax
    lea rdi, [rbp - WTE_BUF]
    mov rsi, [rbp - WTE_PRE]
    call rbt_append_cstr
    mov rsi, [rbp - WTE_NAME]
    xor ecx, ecx
.copy_name:
    cmp ecx, 96
    jae .copy_suf
    movzx edx, byte [rsi + rcx]
    test dl, dl
    jz .copy_suf
    mov [rax + rcx], dl
    inc ecx
    jmp .copy_name
.copy_suf:
    add rax, rcx
    mov byte [rax], 0
    mov rdi, rax
    mov rsi, [rbp - WTE_SUF]
    call rbt_append_cstr
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - WTE_BUF]
    call set_exception
    leave
    ret
END_FUNC wm_set_type_err

;; ============================================================================
;; wm_check_warning_subclass(rdi = category Value) -> eax = 1 ok, 0 err
;; Fails: 0
;; Validates isinstance(category, type) and issubclass(category, Warning).
;; ============================================================================
WCW_CAT   equ 8
WCW_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL wm_check_warning_subclass, WCW_FRAME
    mov [rbp - WCW_CAT], rdi
    V_TEST_PTR rdi, rax
    ja .bad
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel type_type]
    call type_is_subtype
    test eax, eax
    jz .bad
    mov rdi, [rbp - WCW_CAT]
    lea rsi, [rel exc_Warning_type]
    call type_is_subtype
    test eax, eax
    jz .bad
    mov eax, 1
    leave
    ret
.bad:
    lea rdi, [rel wm_s_cat_err_pre]
    mov rsi, [rbp - WCW_CAT]
    lea rdx, [rel wm_s_squote]
    call wm_set_type_err
    RET_NULL
    leave
    ret
END_FUNC wm_check_warning_subclass

;; ============================================================================
;; wm_show_warning(rdi = WEC_PARAMS*) -> eax = 1 ok, 0 err
;; Fails: 0
;; Layout of WEC_PARAMS (8 qwords = 64 bytes):
;;   +0  message  (Warning instance, owned by caller)
;;   +8  category (type, borrowed/owned by caller)
;;   +16 filename (str)
;;   +24 lineno   (int Value)
;;   +32 text     (str)
;;   +40 source   (Value, None if omitted)
;; ============================================================================
WSW_P     equ 8
WSW_MOD   equ 16
WSW_KEY   equ 24
WSW_SHOW  equ 32
WSW_WCLS  equ 40
WSW_WMSG  equ 48
WSW_ARGS  equ 112               ; 7 qwords (56 bytes) at rbp-112 .. rbp-64
WSW_FRAME equ 112               ; + 0 pushes = 112, 16-aligned
DEF_FUNC_LOCAL wm_show_warning, WSW_FRAME
    mov [rbp - WSW_P], rdi
    mov qword [rbp - WSW_MOD], 0
    mov qword [rbp - WSW_SHOW], 0
    mov qword [rbp - WSW_WCLS], 0

    INTERP_GET rax, sys_modules
    test rax, rax
    jz .stderr_fallback
    lea rdi, [rel wm_s_warnings]
    call str_from_cstr_heap
    mov [rbp - WSW_KEY], rax
    INTERP_GET rdi, sys_modules
    mov rsi, rax
    call dict_get_quiet
    mov [rbp - WSW_MOD], rax
    mov rdi, [rbp - WSW_KEY]
    call obj_decref
    mov rax, [rbp - WSW_MOD]
    test rax, rax
    jz .stderr_fallback
    LOAD_NONE rcx
    cmp rax, rcx
    je .mod_none_fb

    ; Prefer warnings._showwarnmsg(warnings.WarningMessage(...))
    lea rdi, [rel wm_s_showwarnmsg]
    call str_from_cstr_heap
    mov [rbp - WSW_KEY], rax
    mov rdi, [rbp - WSW_MOD]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked via current_exception after key decref
    mov [rbp - WSW_SHOW], rax
    mov rdi, [rbp - WSW_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail

    lea rdi, [rel wm_s_WarningMessage]
    call str_from_cstr_heap
    mov [rbp - WSW_KEY], rax
    mov rdi, [rbp - WSW_MOD]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked via current_exception after key decref
    mov [rbp - WSW_WCLS], rax
    mov rdi, [rbp - WSW_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail

    mov rax, [rbp - WSW_SHOW]
    test rax, rax
    jz .try_showwarning
    LOAD_NONE rcx
    cmp rax, rcx
    je .try_showwarning
    mov rax, [rbp - WSW_WCLS]
    test rax, rax
    jz .try_showwarning
    LOAD_NONE rcx
    cmp rax, rcx
    je .try_showwarning

    ; Build WarningMessage(message, category, filename, lineno, None, None, source)
    mov rdx, [rbp - WSW_P]
    mov rax, [rdx]
    mov [rbp - WSW_ARGS], rax
    mov rax, [rdx + 8]
    mov [rbp - WSW_ARGS + 8], rax
    mov rax, [rdx + 16]
    mov [rbp - WSW_ARGS + 16], rax
    mov rax, [rdx + 24]
    mov [rbp - WSW_ARGS + 24], rax
    LOAD_NONE rax
    mov [rbp - WSW_ARGS + 32], rax
    mov [rbp - WSW_ARGS + 40], rax
    mov rax, [rdx + 40]
    mov [rbp - WSW_ARGS + 48], rax
    mov rdi, [rbp - WSW_WCLS]
    lea rsi, [rbp - WSW_ARGS]
    mov edx, 7
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - WSW_WMSG], rax

    mov [rbp - WSW_ARGS], rax
    mov rdi, [rbp - WSW_SHOW]
    lea rsi, [rbp - WSW_ARGS]
    mov edx, 1
    call obj_call_n             ; err: ERR_NULL below after wmsg decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - WSW_WMSG]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_NULL .fail
    mov rdi, rax
    DECREF_V rdi, rcx
    jmp .ok

.try_showwarning:
    ; Release previous attrs before trying warnings.showwarning
    mov rdi, [rbp - WSW_SHOW]
    test rdi, rdi
    jz .tsw1
    mov qword [rbp - WSW_SHOW], 0
    DECREF_V rdi, rcx
.tsw1:
    mov rdi, [rbp - WSW_WCLS]
    test rdi, rdi
    jz .tsw2
    mov qword [rbp - WSW_WCLS], 0
    DECREF_V rdi, rcx
.tsw2:
    lea rdi, [rel wm_s_showwarning]
    call str_from_cstr_heap
    mov [rbp - WSW_KEY], rax
    mov rdi, [rbp - WSW_MOD]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked via current_exception after key decref
    mov [rbp - WSW_SHOW], rax
    mov rdi, [rbp - WSW_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rax, [rbp - WSW_SHOW]
    test rax, rax
    jz .stderr_fallback
    LOAD_NONE rcx
    cmp rax, rcx
    je .stderr_fallback

    mov rdx, [rbp - WSW_P]
    mov rax, [rdx]
    mov [rbp - WSW_ARGS], rax
    mov rax, [rdx + 8]
    mov [rbp - WSW_ARGS + 8], rax
    mov rax, [rdx + 16]
    mov [rbp - WSW_ARGS + 16], rax
    mov rax, [rdx + 24]
    mov [rbp - WSW_ARGS + 24], rax
    LOAD_NONE rax
    mov [rbp - WSW_ARGS + 32], rax
    mov [rbp - WSW_ARGS + 40], rax
    mov rdi, [rbp - WSW_SHOW]
    lea rsi, [rbp - WSW_ARGS]
    mov edx, 6
    call obj_call_n             ; err: retries 4-arg form on TypeError below
    test rax, rax
    jnz .sw_ok
    ; On TypeError, retry 4-argument showwarning(message, category, filename, lineno)
    mov rcx, [gs:ThreadState.current_exception]
    test rcx, rcx
    jz .fail
    mov rdi, [rcx + PyObject.ob_type]
    lea rsi, [rel exc_TypeError_type]
    call type_is_subtype
    test eax, eax
    jz .fail
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    mov rdi, [rbp - WSW_SHOW]
    lea rsi, [rbp - WSW_ARGS]
    mov edx, 4
    call obj_call_n
    ERR_NULL .fail
.sw_ok:
    mov rdi, rax
    DECREF_V rdi, rcx
    jmp .ok

.mod_none_fb:
    mov rdi, rax
    mov qword [rbp - WSW_MOD], 0
    call obj_decref
.stderr_fallback:
    ; Best-effort write "<filename>:<lineno>: <Category>: <text>\n" to fd 2
    extern sys_write
    mov rdx, [rbp - WSW_P]
    mov rax, [rdx + 16]         ; filename
    V_TEST_PTR rax, rcx
    ja .ok
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .ok
    mov edi, 2
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call sys_write
    mov edi, 2
    lea rsi, [rel wm_s_colon]
    mov edx, 1
    call sys_write
    mov rdx, [rbp - WSW_P]
    mov rdi, [rdx + 24]
    call obj_str
    ERR_NULL .sf_clear
    push rax
    sub rsp, 8
    mov edi, 2
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call sys_write
    add rsp, 8
    pop rdi
    call obj_decref
    mov edi, 2
    lea rsi, [rel wm_s_colon_sp]
    mov edx, 2
    call sys_write
    mov rdx, [rbp - WSW_P]
    mov rax, [rdx + 8]          ; category type
    mov rsi, [rax + PyTypeObject.tp_name]
    test rsi, rsi
    jz .sf_text
    extern ap_strlen
    mov rdi, rsi
    push rsi
    sub rsp, 8
    call ap_strlen
    add rsp, 8
    pop rsi
    mov edi, 2
    mov rdx, rax
    call sys_write
.sf_text:
    mov edi, 2
    lea rsi, [rel wm_s_colon_sp]
    mov edx, 2
    call sys_write
    mov rdx, [rbp - WSW_P]
    mov rax, [rdx + 32]         ; text str
    mov edi, 2
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call sys_write
    mov edi, 2
    lea rsi, [rel wm_s_nl]
    mov edx, 1
    call sys_write
    jmp .ok
.sf_clear:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ok
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.ok:
    mov eax, 1
    jmp .cleanup
.fail:
    xor eax, eax
.cleanup:
    push rax
    sub rsp, 8
    mov rdi, [rbp - WSW_WCLS]
    test rdi, rdi
    jz .cl1
    DECREF_V rdi, rcx
.cl1:
    mov rdi, [rbp - WSW_SHOW]
    test rdi, rdi
    jz .cl2
    DECREF_V rdi, rcx
.cl2:
    mov rdi, [rbp - WSW_MOD]
    test rdi, rdi
    jz .cl3
    DECREF_V rdi, rcx
.cl3:
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC wm_show_warning

;; ============================================================================
;; wm_warn_explicit_core(rdi = WEC_IN[8]) -> rax = owned None or 0
;; Fails: 0
;; WEC_IN layout (borrowed inputs from caller):
;;   +0  message
;;   +8  category
;;   +16 filename
;;   +24 lineno (Value)
;;   +32 module (or 0 / None)
;;   +40 registry (or 0 / None)
;;   +48 module_globals (or 0 / None)
;;   +56 source (or 0 / None)
;; ============================================================================
WEC_IN    equ 8
WEC_MSG   equ 16                ; owned Warning instance
WEC_CAT   equ 24                ; owned category type
WEC_TXT   equ 32                ; owned text str
WEC_MOD   equ 40                ; owned module str
WEC_LN64  equ 48                ; int64 lineno
WEC_LNVAL equ 56                ; owned lineno Value
WEC_KEY3  equ 64                ; owned (text, category, lineno) tuple
WEC_KEY2  equ 72                ; owned (text, category) tuple
WEC_ACT   equ 80                ; owned action Value
WEC_ONCE  equ 88                ; owned onceregistry dict (if fetched)
WEC_REG   equ 96                ; borrowed registry dict or 0
WEC_MGLB  equ 104               ; borrowed module_globals dict or 0
WEC_SRC   equ 112               ; borrowed source Value
WEC_FN    equ 120               ; borrowed filename Value
WEC_SHOWP equ 176               ; 6 qwords (48 bytes) for wm_show_warning
WEC_CARG  equ 184               ; 1 qword arg for category(message)
WEC_FRAME equ 192               ; + 0 pushes = 192, 16-aligned
DEF_FUNC_LOCAL wm_warn_explicit_core, WEC_FRAME
    mov [rbp - WEC_IN], rdi
    mov qword [rbp - WEC_MSG], 0
    mov qword [rbp - WEC_CAT], 0
    mov qword [rbp - WEC_TXT], 0
    mov qword [rbp - WEC_MOD], 0
    mov qword [rbp - WEC_LNVAL], 0
    mov qword [rbp - WEC_KEY3], 0
    mov qword [rbp - WEC_KEY2], 0
    mov qword [rbp - WEC_ACT], 0
    mov qword [rbp - WEC_ONCE], 0

    mov rax, [rdi + 16]
    mov [rbp - WEC_FN], rax

    ; source defaults to None
    mov rax, [rdi + 56]
    test rax, rax
    jnz .have_src
    LOAD_NONE rax
.have_src:
    mov [rbp - WEC_SRC], rax

    ; Validate lineno is an int (immediate or int subclass)
    mov rax, [rdi + 24]
    V_IS_INT rax, rcx
    jae .ln_ok
    V_TEST_PTR rax, rcx
    ja .err_lineno
    push rax
    sub rsp, 8
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel int_type]
    call type_is_subtype
    add rsp, 8
    pop rcx
    test eax, eax
    jz .err_lineno
    mov rax, rcx
.ln_ok:
    INCREF_V rax, rcx
    mov [rbp - WEC_LNVAL], rax
    mov rdi, rax
    call int_to_i64
    mov [rbp - WEC_LN64], rax

    ; Validate registry is dict or None
    mov rdi, [rbp - WEC_IN]
    mov rax, [rdi + 40]
    test rax, rax
    jz .reg_null
    LOAD_NONE rcx
    cmp rax, rcx
    je .reg_null
    V_TEST_PTR rax, rcx
    ja .err_reg
    push rax
    sub rsp, 8
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel dict_type]
    call type_is_subtype
    add rsp, 8
    pop rcx
    test eax, eax
    jz .err_reg
    mov [rbp - WEC_REG], rcx
    jmp .chk_mglb
.reg_null:
    mov qword [rbp - WEC_REG], 0

.chk_mglb:
    ; Validate module_globals is dict or None
    mov rdi, [rbp - WEC_IN]
    mov rax, [rdi + 48]
    test rax, rax
    jz .mglb_null
    LOAD_NONE rcx
    cmp rax, rcx
    je .mglb_null
    V_TEST_PTR rax, rcx
    ja .err_mglb
    push rax
    sub rsp, 8
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel dict_type]
    call type_is_subtype
    add rsp, 8
    pop rcx
    test eax, eax
    jz .err_mglb
    mov [rbp - WEC_MGLB], rcx
    jmp .chk_msg
.mglb_null:
    mov qword [rbp - WEC_MGLB], 0

.chk_msg:
    ; If isinstance(message, Warning): text = str(message), category = type(message)
    mov rdi, [rbp - WEC_IN]
    mov rax, [rdi]              ; message
    V_TEST_PTR rax, rcx
    ja .msg_not_warn
    push rax
    sub rsp, 8
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_Warning_type]
    call type_is_subtype
    add rsp, 8
    pop rcx
    test eax, eax
    jz .msg_not_warn
    ; message is already a Warning instance
    INCREF rcx
    mov [rbp - WEC_MSG], rcx
    mov rax, [rcx + PyObject.ob_type]
    INCREF rax
    mov [rbp - WEC_CAT], rax
    mov rdi, rcx
    call obj_str
    ERR_NULL .fail
    mov [rbp - WEC_TXT], rax
    jmp .resolve_module

.msg_not_warn:
    mov rdi, [rbp - WEC_IN]
    mov rax, [rdi + 8]          ; category
    mov rdi, rax
    call wm_check_warning_subclass
    ERR_NULL .fail
    mov rdi, [rbp - WEC_IN]
    mov rax, [rdi + 8]
    INCREF rax
    mov [rbp - WEC_CAT], rax
    ; text = str(message)
    mov rdi, [rdi]
    call obj_str
    ERR_NULL .fail
    mov [rbp - WEC_TXT], rax
    ; message = category(message)
    mov rdi, [rbp - WEC_IN]
    mov rax, [rdi]
    mov [rbp - WEC_CARG], rax
    mov rdi, [rbp - WEC_CAT]
    lea rsi, [rbp - WEC_CARG]
    mov edx, 1
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - WEC_MSG], rax

.resolve_module:
    mov rdi, [rbp - WEC_IN]
    mov rax, [rdi + 32]         ; module
    test rax, rax
    jz .mod_from_fn
    LOAD_NONE rcx
    cmp rax, rcx
    je .mod_from_fn
    INCREF_V rax, rcx
    mov [rbp - WEC_MOD], rax
    jmp .build_key3
.mod_from_fn:
    mov rdi, [rbp - WEC_FN]
    call obj_is_true
    ERR_M1 .fail
    test eax, eax
    jz .mod_unknown
    mov rax, [rbp - WEC_FN]
    INCREF_V rax, rcx
    mov rdi, rax
    call wm_strip_py_suffix
    mov [rbp - WEC_MOD], rax
    jmp .build_key3
.mod_unknown:
    lea rdi, [rel wm_s_unknown]
    call str_from_cstr_heap
    mov [rbp - WEC_MOD], rax

.build_key3:
    ; key = (text, category, lineno)
    mov edi, 3
    call tuple_new
    mov [rbp - WEC_KEY3], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - WEC_TXT]
    INCREF rdx
    mov [rcx], rdx
    mov rdx, [rbp - WEC_CAT]
    INCREF rdx
    mov [rcx + 8], rdx
    mov rdx, [rbp - WEC_LNVAL]
    INCREF_V rdx, r8
    mov [rcx + 16], rdx

    ; Early exit if registry already has key under current filters version
    mov rdi, [rbp - WEC_REG]
    test rdi, rdi
    jz .find_act
    mov rsi, [rbp - WEC_KEY3]
    xor edx, edx
    call wm_already_warned
    ERR_M1 .fail
    test eax, eax
    jnz .ok_none

.find_act:
    mov rdi, [rbp - WEC_TXT]
    mov rsi, [rbp - WEC_CAT]
    mov rdx, [rbp - WEC_MOD]
    mov rcx, [rbp - WEC_LN64]
    call wm_find_action
    ERR_NULL .fail
    mov [rbp - WEC_ACT], rax

    ; Check action is a str (CPython raises TypeError if non-str)
    V_TEST_PTR rax, rcx
    ja .bad_action_type
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .bad_action_type

    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel wm_s_ignore]
    call str_data_cmp
    test eax, eax
    jz .ok_none

    ; Validate module_globals loader and populate linecache (when provided)
    mov rdi, [rbp - WEC_MGLB]
    test rdi, rdi
    jz .chk_error_act
    call wm_check_module_globals_loader
    ERR_NULL .fail
    mov rdi, [rbp - WEC_FN]
    mov rsi, [rbp - WEC_MGLB]
    call wm_lazycache

.chk_error_act:
    mov rax, [rbp - WEC_ACT]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel wm_s_error]
    call str_data_cmp
    test eax, eax
    jnz .chk_always_act
    ; Raise message directly (exc_install steals an owned ref)
    mov rdi, [rbp - WEC_MSG]
    mov qword [rbp - WEC_MSG], 0
    call exc_install
    jmp .fail

.chk_always_act:
    mov rax, [rbp - WEC_ACT]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel wm_s_always]
    call str_data_cmp
    test eax, eax
    jz .do_show

    ; Record key in registry if present
    mov rdi, [rbp - WEC_REG]
    test rdi, rdi
    jz .chk_once_act
    mov rsi, [rbp - WEC_KEY3]
    lea rdx, [rel bool_true]
    call dict_set
    ERR_M1 .fail

.chk_once_act:
    mov rax, [rbp - WEC_ACT]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel wm_s_once]
    call str_data_cmp
    test eax, eax
    jnz .chk_mod_act
    ; key2 = (text, category)
    mov edi, 2
    call tuple_new
    mov [rbp - WEC_KEY2], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - WEC_TXT]
    INCREF rdx
    mov [rcx], rdx
    mov rdx, [rbp - WEC_CAT]
    INCREF rdx
    mov [rcx + 8], rdx

    mov rdi, [rbp - WEC_REG]
    test rdi, rdi
    jnz .once_have_reg
    lea rdi, [rel wm_s_onceregistry]
    mov rsi, [rel wm_onceregistry]
    xor edx, edx
    call wm_live_attr
    ERR_NULL .fail
    mov [rbp - WEC_ONCE], rax
    V_TEST_PTR rax, rcx
    ja .err_once_reg
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel dict_type]
    cmp rdi, rsi
    je .once_reg_ok
    call type_is_subtype
    test eax, eax
    jz .err_once_reg
    mov rax, [rbp - WEC_ONCE]
.once_reg_ok:
    mov rdi, rax
.once_have_reg:
    mov rsi, [rbp - WEC_KEY2]
    mov edx, 1
    call wm_already_warned
    ERR_M1 .fail
    test eax, eax
    jnz .ok_none
    jmp .do_show

.chk_mod_act:
    mov rax, [rbp - WEC_ACT]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel wm_s_module]
    call str_data_cmp
    test eax, eax
    jnz .chk_def_act
    mov rdi, [rbp - WEC_REG]
    test rdi, rdi
    jz .do_show
    mov edi, 2
    call tuple_new
    mov [rbp - WEC_KEY2], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - WEC_TXT]
    INCREF rdx
    mov [rcx], rdx
    mov rdx, [rbp - WEC_CAT]
    INCREF rdx
    mov [rcx + 8], rdx
    mov rdi, [rbp - WEC_REG]
    mov rsi, rax
    mov edx, 1
    call wm_already_warned
    ERR_M1 .fail
    test eax, eax
    jnz .ok_none
    jmp .do_show

.chk_def_act:
    mov rax, [rbp - WEC_ACT]
    lea rdi, [rax + PyStrObject.data]
    lea rsi, [rel wm_s_default]
    call str_data_cmp
    test eax, eax
    jnz .bad_action

.do_show:
    mov rax, [rbp - WEC_MSG]
    mov [rbp - WEC_SHOWP], rax
    mov rax, [rbp - WEC_CAT]
    mov [rbp - WEC_SHOWP + 8], rax
    mov rax, [rbp - WEC_FN]
    mov [rbp - WEC_SHOWP + 16], rax
    mov rax, [rbp - WEC_LNVAL]
    mov [rbp - WEC_SHOWP + 24], rax
    mov rax, [rbp - WEC_TXT]
    mov [rbp - WEC_SHOWP + 32], rax
    mov rax, [rbp - WEC_SRC]
    mov [rbp - WEC_SHOWP + 40], rax
    lea rdi, [rbp - WEC_SHOWP]
    call wm_show_warning
    ERR_NULL .fail

.ok_none:
    LOAD_NONE rax
    INCREF rax
    jmp .cleanup
.err_lineno:
    SET_EXC exc_TypeError_type, "lineno must be an integer"
    jmp .fail
.err_reg:
    SET_EXC exc_TypeError_type, "'registry' must be a dict or None"
    jmp .fail
.err_once_reg:
    SET_EXC exc_TypeError_type, "'warnings.onceregistry' must be a dict"
    jmp .fail
.err_mglb:
    SET_EXC exc_TypeError_type, "module_globals must be a dict"
    jmp .fail
.bad_action_type:
    SET_EXC exc_TypeError_type, "action must be a string"
    jmp .fail
.bad_action:
    SET_EXC exc_RuntimeError_type, "Unrecognized action in warnings.filters"
.fail:
    RET_NULL
.cleanup:
    push rax
    sub rsp, 8
    mov rdi, [rbp - WEC_ONCE]
    test rdi, rdi
    jz .c1
    DECREF_V rdi, rcx
.c1:
    mov rdi, [rbp - WEC_ACT]
    test rdi, rdi
    jz .c2
    DECREF_V rdi, rcx
.c2:
    mov rdi, [rbp - WEC_KEY2]
    test rdi, rdi
    jz .c3
    call obj_decref
.c3:
    mov rdi, [rbp - WEC_KEY3]
    test rdi, rdi
    jz .c4
    call obj_decref
.c4:
    mov rdi, [rbp - WEC_LNVAL]
    test rdi, rdi
    jz .c5
    DECREF_V rdi, rcx
.c5:
    mov rdi, [rbp - WEC_MOD]
    test rdi, rdi
    jz .c6
    DECREF_V rdi, rcx
.c6:
    mov rdi, [rbp - WEC_TXT]
    test rdi, rdi
    jz .c7
    call obj_decref
.c7:
    mov rdi, [rbp - WEC_CAT]
    test rdi, rdi
    jz .c8
    call obj_decref
.c8:
    mov rdi, [rbp - WEC_MSG]
    test rdi, rdi
    jz .c9
    DECREF_V rdi, rcx
.c9:
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC wm_warn_explicit_core

;; ============================================================================
;; wm_warn_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
;; _warnings.warn(message, category=None, stacklevel=1, source=None, *,
;;                skip_file_prefixes=())
;; ============================================================================
WWN_ARGS  equ 8
WWN_SL    equ 16
WWN_CAT   equ 24
WWN_SKIP  equ 32
WWN_OUT   equ 72                ; 5 qwords (40 bytes): msg, cat, sl, src, skip
WWN_CALL  equ 104               ; 4 qwords (32 bytes): fn, ln64, mod, reg
WWN_WEC   equ 168               ; 8 qwords (64 bytes): WEC_IN
WWN_LNVAL equ 176
WWN_FRAME equ 176               ; + 0 pushes = 176, 16-aligned
DEF_FUNC_LOCAL wm_warn_fn, WWN_FRAME
    mov [rbp - WWN_ARGS], rdi
    mov qword [rbp - WWN_OUT], 0
    mov qword [rbp - WWN_OUT + 8], 0
    mov qword [rbp - WWN_OUT + 16], 0
    mov qword [rbp - WWN_OUT + 24], 0
    mov qword [rbp - WWN_OUT + 32], 0

    lea rdx, [rel wm_warn_kw_names]
    lea rcx, [rbp - WWN_OUT]
    lea r8, [rel wm_n_warn]
    call math_bind_kw_named
    ERR_M1 .fail_raw
    ; rax = npos; at most 4 positional args (skip_file_prefixes is kw-only)
    cmp rax, 4
    ja .err_too_many
    xor ecx, ecx
.pos_loop:
    cmp rcx, rax
    jae .pos_done
    cmp qword [rbp - WWN_OUT + rcx*8], 0
    jne .err_dup
    mov rdx, [rbp - WWN_ARGS]
    mov r8, [rdx + rcx*8]
    mov [rbp - WWN_OUT + rcx*8], r8
    inc rcx
    jmp .pos_loop
.pos_done:
    cmp qword [rbp - WWN_OUT], 0
    je .err_no_msg

    ; Validate stacklevel (default 1)
    mov qword [rbp - WWN_SL], 1
    mov rdi, [rbp - WWN_OUT + 16]
    test rdi, rdi
    jz .chk_skip
    call obj_as_index
    ERR_M1 .fail_raw
    mov [rbp - WWN_SL], rax

.chk_skip:
    ; Validate skip_file_prefixes (tuple of str)
    mov qword [rbp - WWN_SKIP], 0
    mov rax, [rbp - WWN_OUT + 32]
    test rax, rax
    jz .chk_cat
    V_TEST_PTR rax, rcx
    ja .err_skip_type
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, tuple_type
    jne .err_skip_type
    mov rdx, [rax + PyTupleObject.ob_size]
    test rdx, rdx
    jz .chk_cat
    ; Verify every element is a str (or str subclass)
    mov r8, [rax + PyTupleObject.ob_item]
    xor ecx, ecx
.skip_elem_chk:
    cmp rcx, rdx
    jae .skip_valid
    mov r9, [r8 + rcx*8]
    V_TEST_PTR r9, r10
    ja .err_skip_elem
    mov r10, [r9 + PyObject.ob_type]
    lea r11, [rel str_type]
    cmp r10, r11
    je .skip_elem_next
    push rax
    push rcx
    push rdx
    push r8
    mov rdi, r10
    mov rsi, r11
    call type_is_subtype
    mov r10d, eax
    pop r8
    pop rdx
    pop rcx
    pop rax
    test r10d, r10d
    jz .err_skip_elem
.skip_elem_next:
    inc rcx
    jmp .skip_elem_chk
.skip_valid:
    mov [rbp - WWN_SKIP], rax
    cmp qword [rbp - WWN_SL], 2
    jge .chk_cat
    mov qword [rbp - WWN_SL], 2

.chk_cat:
    ; Resolve category: if isinstance(message, Warning) -> type(message);
    ; else if category is None/omitted -> UserWarning; else check Warning subclass.
    mov rax, [rbp - WWN_OUT]    ; message
    V_TEST_PTR rax, rcx
    ja .cat_not_warn
    push rax
    sub rsp, 8
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_Warning_type]
    call type_is_subtype
    add rsp, 8
    pop rcx
    test eax, eax
    jz .cat_not_warn
    mov rax, [rcx + PyObject.ob_type]
    mov [rbp - WWN_CAT], rax
    jmp .find_caller
.cat_not_warn:
    mov rax, [rbp - WWN_OUT + 8]
    test rax, rax
    jz .cat_default
    LOAD_NONE rcx
    cmp rax, rcx
    je .cat_default
    mov rdi, rax
    call wm_check_warning_subclass
    ERR_NULL .fail_raw
    mov rax, [rbp - WWN_OUT + 8]
    mov [rbp - WWN_CAT], rax
    jmp .find_caller
.cat_default:
    lea rax, [rel exc_UserWarning_type]
    mov [rbp - WWN_CAT], rax

.find_caller:
    mov rdi, [rbp - WWN_SL]
    mov rsi, [rbp - WWN_SKIP]
    xor edx, edx
    lea rcx, [rbp - WWN_CALL]
    call wm_find_caller
    ERR_NULL .fail_raw

    mov rax, [rbp - WWN_CALL + 8]
    V_PACK_I64 rax, rcx
    mov [rbp - WWN_LNVAL], rax

    ; Populate WEC_IN and invoke wm_warn_explicit_core
    mov rax, [rbp - WWN_OUT]
    mov [rbp - WWN_WEC], rax
    mov rax, [rbp - WWN_CAT]
    mov [rbp - WWN_WEC + 8], rax
    mov rax, [rbp - WWN_CALL]
    mov [rbp - WWN_WEC + 16], rax
    mov rax, [rbp - WWN_LNVAL]
    mov [rbp - WWN_WEC + 24], rax
    mov rax, [rbp - WWN_CALL + 16]
    mov [rbp - WWN_WEC + 32], rax
    mov rax, [rbp - WWN_CALL + 24]
    mov [rbp - WWN_WEC + 40], rax
    mov qword [rbp - WWN_WEC + 48], 0
    mov rax, [rbp - WWN_OUT + 24]
    mov [rbp - WWN_WEC + 56], rax

    lea rdi, [rbp - WWN_WEC]
    call wm_warn_explicit_core  ; err: returns 0 directly after temp cleanup
    push rax
    sub rsp, 8
    mov rdi, [rbp - WWN_LNVAL]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WWN_CALL]
    call obj_decref
    mov rdi, [rbp - WWN_CALL + 16]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WWN_CALL + 24]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret

.err_too_many:
    FAIL exc_TypeError_type, "warn() takes at most 4 positional arguments", .fail_raw
.err_dup:
    FAIL exc_TypeError_type, "warn() got multiple values for argument", .fail_raw
.err_no_msg:
    FAIL exc_TypeError_type, "warn() missing required argument 'message'", .fail_raw
.err_skip_type:
    lea rdi, [rel wm_s_skip_err_pre]
    mov rsi, [rbp - WWN_OUT + 32]
    lea rdx, [rel wm_s_empty]
    call wm_set_type_err
    jmp .fail_raw
.err_skip_elem:
    FAIL exc_TypeError_type, "Found non-str in skip_file_prefixes.", .fail_raw
.fail_raw:
    RET_NULL
    leave
    ret
END_FUNC wm_warn_fn

;; ============================================================================
;; wm_warn_resource_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
;; _warnings._warn_resource(message, source) -- ResourceWarning skipping _io.py.
;; ============================================================================
WWR_MSG   equ 8
WWR_SRC   equ 16
WWR_CALL  equ 48                ; 4 qwords: fn, ln64, mod, reg
WWR_WEC   equ 112               ; 8 qwords: WEC_IN
WWR_LNVAL equ 120
WWR_FRAME equ 128               ; + 0 pushes = 128, 16-aligned
DEF_FUNC_LOCAL wm_warn_resource_fn, WWR_FRAME
    NO_KEYWORDS_RET "_warn_resource() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .err_arity
    mov rax, [rdi]
    mov [rbp - WWR_MSG], rax
    mov rax, [rdi + ARG1]
    mov [rbp - WWR_SRC], rax

    mov edi, 1
    xor esi, esi
    mov edx, 1                  ; skip_io = 1
    lea rcx, [rbp - WWR_CALL]
    call wm_find_caller
    ERR_NULL .fail

    mov rax, [rbp - WWR_CALL + 8]
    V_PACK_I64 rax, rcx
    mov [rbp - WWR_LNVAL], rax

    mov rax, [rbp - WWR_MSG]
    mov [rbp - WWR_WEC], rax
    lea rax, [rel exc_ResourceWarning_type]
    mov [rbp - WWR_WEC + 8], rax
    mov rax, [rbp - WWR_CALL]
    mov [rbp - WWR_WEC + 16], rax
    mov rax, [rbp - WWR_LNVAL]
    mov [rbp - WWR_WEC + 24], rax
    mov rax, [rbp - WWR_CALL + 16]
    mov [rbp - WWR_WEC + 32], rax
    mov rax, [rbp - WWR_CALL + 24]
    mov [rbp - WWR_WEC + 40], rax
    mov qword [rbp - WWR_WEC + 48], 0
    mov rax, [rbp - WWR_SRC]
    mov [rbp - WWR_WEC + 56], rax

    lea rdi, [rbp - WWR_WEC]
    call wm_warn_explicit_core  ; err: returns 0 directly after temp cleanup
    push rax
    sub rsp, 8
    mov rdi, [rbp - WWR_LNVAL]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WWR_CALL]
    call obj_decref
    mov rdi, [rbp - WWR_CALL + 16]
    DECREF_V rdi, rcx
    mov rdi, [rbp - WWR_CALL + 24]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret
.err_arity:
    FAIL exc_TypeError_type, "_warn_resource() takes exactly 2 arguments", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC wm_warn_resource_fn

;; ============================================================================
;; wm_warn_explicit_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
;; _warnings.warn_explicit(message, category, filename, lineno, module=None,
;;                         registry=None, module_globals=None, source=None)
;; ============================================================================
WWE_ARGS  equ 8
WWE_OUT   equ 72                ; 8 qwords (64 bytes)
WWE_FRAME equ 80                ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL wm_warn_explicit_fn, WWE_FRAME
    mov [rbp - WWE_ARGS], rdi
    xor ecx, ecx
.zloop:
    cmp ecx, 8
    jae .zdone
    mov qword [rbp - WWE_OUT + rcx*8], 0
    inc ecx
    jmp .zloop
.zdone:
    lea rdx, [rel wm_warn_explicit_kw_names]
    lea rcx, [rbp - WWE_OUT]
    lea r8, [rel wm_n_warn_explicit]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 8
    ja .err_too_many
    xor ecx, ecx
.pos_loop:
    cmp rcx, rax
    jae .pos_done
    cmp qword [rbp - WWE_OUT + rcx*8], 0
    jne .err_dup
    mov rdx, [rbp - WWE_ARGS]
    mov r8, [rdx + rcx*8]
    mov [rbp - WWE_OUT + rcx*8], r8
    inc rcx
    jmp .pos_loop
.pos_done:
    cmp qword [rbp - WWE_OUT], 0
    je .err_req
    cmp qword [rbp - WWE_OUT + 8], 0
    je .err_req
    cmp qword [rbp - WWE_OUT + 16], 0
    je .err_req
    cmp qword [rbp - WWE_OUT + 24], 0
    je .err_req

    lea rdi, [rbp - WWE_OUT]
    call wm_warn_explicit_core  ; err: returns 0 directly to caller
    leave
    ret
.err_too_many:
    FAIL exc_TypeError_type, "warn_explicit() takes at most 8 arguments", .fail
.err_dup:
    FAIL exc_TypeError_type, "warn_explicit() got multiple values for argument", .fail
.err_req:
    FAIL exc_TypeError_type, "warn_explicit() missing required positional arguments", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC wm_warn_explicit_fn

;; ============================================================================
;; wm_filters_mutated_fn(rdi = args, rsi = nargs) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL wm_filters_mutated_fn
    NO_KEYWORDS_RET "_filters_mutated() takes no keyword arguments", .fail
    test rsi, rsi
    jnz .err_arity
    lock inc qword [rel wm_filters_version]
    ; Refresh cached wm_last_filters from warnings.filters if present
    lea rdi, [rel wm_s_filters]
    mov rsi, [rel wm_filters]
    mov edx, 1
    call wm_live_attr
    ERR_NULL .fail
    mov rdi, rax
    DECREF_V rdi, rcx
    RET_NONE
    leave
    ret
.err_arity:
    FAIL exc_TypeError_type, "_filters_mutated() takes no arguments", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC wm_filters_mutated_fn

;; ============================================================================
;; wm_acquire_lock_fn(rdi = args, rsi = nargs) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL wm_acquire_lock_fn
    NO_KEYWORDS_RET "_acquire_lock() takes no keyword arguments", .fail
    test rsi, rsi
    jnz .err_arity
    RET_NONE
    leave
    ret
.err_arity:
    FAIL exc_TypeError_type, "_acquire_lock() takes no arguments", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC wm_acquire_lock_fn

;; ============================================================================
;; wm_release_lock_fn(rdi = args, rsi = nargs) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL wm_release_lock_fn
    NO_KEYWORDS_RET "_release_lock() takes no keyword arguments", .fail
    test rsi, rsi
    jnz .err_arity
    RET_NONE
    leave
    ret
.err_arity:
    FAIL exc_TypeError_type, "_release_lock() takes no arguments", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC wm_release_lock_fn

;; ============================================================================
;; wm_make_filter(rdi = action_cstr, rsi = cat_type, rdx = mod_cstr_or_0)
;;   -> rax = owned 5-tuple (action, None, cat, mod_or_None, 0)
;; ============================================================================
WMF_ACT   equ 8
WMF_CAT   equ 16
WMF_MOD   equ 24
WMF_TUP   equ 32
WMF_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL wm_make_filter, WMF_FRAME
    mov [rbp - WMF_ACT], rdi
    mov [rbp - WMF_CAT], rsi
    mov [rbp - WMF_MOD], rdx

    mov edi, 5
    call tuple_new
    mov [rbp - WMF_TUP], rax

    mov rdi, [rbp - WMF_ACT]
    call str_from_cstr_heap
    mov rcx, [rbp - WMF_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax

    LOAD_NONE rax
    INCREF rax
    mov [rcx + 8], rax

    mov rax, [rbp - WMF_CAT]
    INCREF rax
    mov [rcx + 16], rax

    mov rdi, [rbp - WMF_MOD]
    test rdi, rdi
    jz .mod_none
    call str_from_cstr_heap
    mov rcx, [rbp - WMF_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 24], rax
    jmp .set_ln
.mod_none:
    LOAD_NONE rax
    INCREF rax
    mov [rcx + 24], rax
.set_ln:
    mov rax, V_INT(0)
    mov [rcx + 32], rax
    mov rax, [rbp - WMF_TUP]
    leave
    ret
END_FUNC wm_make_filter

;; ============================================================================
;; wm_add_kw_func(rdi = dict, rsi = fn_ptr, rdx = name_cstr) -> void
;; ============================================================================
WAK_DICT  equ 8
WAK_NAME  equ 16
WAK_FN    equ 24
WAK_KEY   equ 32
WAK_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL wm_add_kw_func, WAK_FRAME
    mov [rbp - WAK_DICT], rdi
    mov [rbp - WAK_NAME], rdx
    mov rdi, rsi
    mov rsi, rdx
    call builtin_func_new_kw
    mov [rbp - WAK_FN], rax
    mov rdi, [rbp - WAK_NAME]
    call str_from_cstr_heap
    mov [rbp - WAK_KEY], rax
    mov rdi, [rbp - WAK_DICT]
    mov rsi, rax
    mov rdx, [rbp - WAK_FN]
    call dict_set_str
    mov rdi, [rbp - WAK_KEY]
    call obj_decref
    mov rdi, [rbp - WAK_FN]
    call obj_decref
    leave
    ret
END_FUNC wm_add_kw_func

;; ============================================================================
;; warnings_module_create() -> rax = PyModuleObject* (_warnings)
;; ============================================================================
WMC_FILT  equ 8
WMC_DEF   equ 16
WMC_ONCE  equ 24
WMC_KEY   equ 32
WMC_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
global warnings_module_create
DEF_FUNC warnings_module_create, WMC_FRAME
    push rbx
    push r12

    mov qword [rel wm_filters_version], 1

    call dict_new
    mov r12, rax

    ; Register functions
    mov rdi, r12
    lea rsi, [rel wm_warn_fn]
    lea rdx, [rel wm_n_warn]
    call wm_add_kw_func

    mov rdi, r12
    lea rsi, [rel wm_warn_explicit_fn]
    lea rdx, [rel wm_n_warn_explicit]
    call wm_add_kw_func

    MODULE_ADD_FUNC wm_warn_resource_fn, wm_n_warn_resource
    MODULE_ADD_FUNC wm_filters_mutated_fn, wm_n_filters_mutated
    MODULE_ADD_FUNC wm_acquire_lock_fn, wm_n_acquire_lock
    MODULE_ADD_FUNC wm_release_lock_fn, wm_n_release_lock

    ; Build default filters list (matching CPython's init_filters)
    xor edi, edi
    call list_new
    mov [rbp - WMC_FILT], rax

    lea rdi, [rel wm_s_default]
    lea rsi, [rel exc_DeprecationWarning_type]
    lea rdx, [rel wm_s_dunder_main]
    call wm_make_filter
    push rax
    sub rsp, 8
    mov rdi, [rbp - WMC_FILT]
    mov rsi, rax
    call list_append          ; err: fresh list not being sorted
    add rsp, 8
    pop rdi
    call obj_decref

    lea rdi, [rel wm_s_ignore]
    lea rsi, [rel exc_DeprecationWarning_type]
    xor edx, edx
    call wm_make_filter
    push rax
    sub rsp, 8
    mov rdi, [rbp - WMC_FILT]
    mov rsi, rax
    call list_append          ; err: fresh list not being sorted
    add rsp, 8
    pop rdi
    call obj_decref

    lea rdi, [rel wm_s_ignore]
    lea rsi, [rel exc_PendingDeprecationWarning_type]
    xor edx, edx
    call wm_make_filter
    push rax
    sub rsp, 8
    mov rdi, [rbp - WMC_FILT]
    mov rsi, rax
    call list_append          ; err: fresh list not being sorted
    add rsp, 8
    pop rdi
    call obj_decref

    lea rdi, [rel wm_s_ignore]
    lea rsi, [rel exc_ImportWarning_type]
    xor edx, edx
    call wm_make_filter
    push rax
    sub rsp, 8
    mov rdi, [rbp - WMC_FILT]
    mov rsi, rax
    call list_append          ; err: fresh list not being sorted
    add rsp, 8
    pop rdi
    call obj_decref

    lea rdi, [rel wm_s_ignore]
    lea rsi, [rel exc_ResourceWarning_type]
    xor edx, edx
    call wm_make_filter
    push rax
    sub rsp, 8
    mov rdi, [rbp - WMC_FILT]
    mov rsi, rax
    call list_append          ; err: fresh list not being sorted
    add rsp, 8
    pop rdi
    call obj_decref

    ; Store filters in module dict and module globals (decref any prior refs)
    mov rax, [rbp - WMC_FILT]
    INCREF rax
    INCREF rax
    RT_LOCK_GATED wm_state_lock
    mov rdi, [rel wm_filters]
    mov [rel wm_filters], rax
    mov rdx, [gs:ThreadState.interp]
    mov rsi, [rdx + InterpState.wm_last_filters]
    mov [rdx + InterpState.wm_last_filters], rax
    RT_UNLOCK_GATED wm_state_lock
    push rsi
    sub rsp, 8
    test rdi, rdi
    jz .wmc_no_old_filt
    DECREF_V rdi, rcx
.wmc_no_old_filt:
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .wmc_no_old_last
    DECREF_V rdi, rcx
.wmc_no_old_last:

    lea rdi, [rel wm_s_filters]
    call str_from_cstr_heap
    mov [rbp - WMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - WMC_FILT]
    call dict_set_str
    mov rdi, [rbp - WMC_KEY]
    call obj_decref
    mov rdi, [rbp - WMC_FILT]
    call obj_decref

    ; _defaultaction = "default"
    lea rdi, [rel wm_s_default]
    call str_from_cstr_heap
    mov [rbp - WMC_DEF], rax
    INCREF rax
    RT_LOCK_GATED wm_state_lock
    mov rdi, [rel wm_defaultaction]
    mov [rel wm_defaultaction], rax
    RT_UNLOCK_GATED wm_state_lock
    test rdi, rdi
    jz .wmc_no_old_def
    DECREF_V rdi, rcx
.wmc_no_old_def:
    lea rdi, [rel wm_s_u_defaultaction]
    call str_from_cstr_heap
    mov [rbp - WMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - WMC_DEF]
    call dict_set_str
    mov rdi, [rbp - WMC_KEY]
    call obj_decref
    mov rdi, [rbp - WMC_DEF]
    call obj_decref

    ; _onceregistry = {}
    call dict_new
    mov [rbp - WMC_ONCE], rax
    INCREF rax
    RT_LOCK_GATED wm_state_lock
    mov rdi, [rel wm_onceregistry]
    mov [rel wm_onceregistry], rax
    RT_UNLOCK_GATED wm_state_lock
    test rdi, rdi
    jz .wmc_no_old_once
    DECREF_V rdi, rcx
.wmc_no_old_once:
    lea rdi, [rel wm_s_u_onceregistry]
    call str_from_cstr_heap
    mov [rbp - WMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - WMC_ONCE]
    call dict_set_str
    mov rdi, [rbp - WMC_KEY]
    call obj_decref
    mov rdi, [rbp - WMC_ONCE]
    call obj_decref

    ; Create module object
    lea rdi, [rel wm_mod_name]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    push rax
    sub rsp, 8
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC warnings_module_create

section .bss
alignb 4
wm_state_lock:      resd 1
alignb 8
wm_filters:         resq 1
wm_defaultaction:   resq 1
wm_onceregistry:    resq 1
wm_filters_version: resq 1

section .rodata
wm_mod_name:            db "_warnings", 0
wm_n_warn:              db "warn", 0
wm_n_warn_explicit:     db "warn_explicit", 0
wm_n_warn_resource:     db "_warn_resource", 0
wm_n_filters_mutated:   db "_filters_mutated", 0
wm_n_acquire_lock:      db "_acquire_lock", 0
wm_n_release_lock:      db "_release_lock", 0

wm_kw_message:          db "message", 0
wm_kw_category:         db "category", 0
wm_kw_stacklevel:       db "stacklevel", 0
wm_kw_source:           db "source", 0
wm_kw_skip_prefixes:    db "skip_file_prefixes", 0
wm_kw_filename:         db "filename", 0
wm_kw_lineno:           db "lineno", 0
wm_kw_module:           db "module", 0
wm_kw_registry:         db "registry", 0
wm_kw_module_globals:   db "module_globals", 0

align 8
wm_warn_kw_names:
    dq wm_kw_message, wm_kw_category, wm_kw_stacklevel, wm_kw_source
    dq wm_kw_skip_prefixes, 0

wm_warn_explicit_kw_names:
    dq wm_kw_message, wm_kw_category, wm_kw_filename, wm_kw_lineno
    dq wm_kw_module, wm_kw_registry, wm_kw_module_globals, wm_kw_source, 0

wm_s_warnings:          db "warnings", 0
wm_s_filters:           db "filters", 0
wm_s_defaultaction:     db "defaultaction", 0
wm_s_onceregistry:      db "onceregistry", 0
wm_s_u_defaultaction:   db "_defaultaction", 0
wm_s_u_onceregistry:    db "_onceregistry", 0
wm_s_default:           db "default", 0
wm_s_ignore:            db "ignore", 0
wm_s_error:             db "error", 0
wm_s_always:            db "always", 0
wm_s_once:              db "once", 0
wm_s_module:            db "module", 0
wm_s_version:           db "version", 0
wm_s_match:             db "match", 0
wm_s_sys:               db "sys", 0
wm_s_dunder_name:       db "__name__", 0
wm_s_dunder_main:       db "__main__", 0
wm_s_dunder_spec:       db "__spec__", 0
wm_s_dunder_loader:     db "__loader__", 0
wm_s_loader:            db "loader", 0
wm_s_warnreg:           db "__warningregistry__", 0
wm_s_unknown:           db "<unknown>", 0
wm_s_importlib:         db "importlib", 0
wm_s_bootstrap:         db "_bootstrap", 0
wm_s_sqlite3_py:        db "_sqlite3.py", 0
wm_s_io_py:             db "_io.py", 0
wm_s_linecache:         db "linecache", 0
wm_s_lazycache:         db "lazycache", 0
wm_s_showwarnmsg:       db "_showwarnmsg", 0
wm_s_WarningMessage:    db "WarningMessage", 0
wm_s_showwarning:       db "showwarning", 0
wm_s_ldr_missing:       db "Module globals is missing a __spec__.loader", 0
wm_s_ldr_mismatch:      db "Module globals; __loader__ != __spec__.loader", 0
wm_s_cat_err_pre:       db "category must be a Warning subclass, not '", 0
wm_s_skip_err_pre:      db "warn() argument 'skip_file_prefixes' must be tuple, not ", 0
wm_s_squote:            db "'", 0
wm_s_empty:             db 0
wm_s_colon:             db ":"
wm_s_colon_sp:          db ": "
wm_s_nl:                db 10
