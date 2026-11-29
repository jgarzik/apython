; locale.asm - minimal native `_locale` module over libc.
;
; Provides the core POSIX locale primitives required by stdlib/locale.py:
;   - `_locale.setlocale(category, locale=None)` -> str
;   - `_locale.localeconv()` -> dict
;   - `_locale.Error` (subclass of Exception, __module__='locale')
;   - Constants: LC_CTYPE, LC_NUMERIC, LC_TIME, LC_COLLATE, LC_MONETARY,
;     LC_MESSAGES, LC_ALL, CHAR_MAX
;
; Remaining Phase 1 items (nl_langinfo, langinfo constants, strcoll, strxfrm)
; are tracked in ROADMAP.md.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"

ASM_INIT

; --- runtime / objects ---
extern ap_strlen
extern _bytes_decode_impl
extern builtin_func_new_checked
extern bytes_from_data
extern dict_new
extern dict_set_str
extern exc_Exception_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern int_fits_i64
extern int_from_i64
extern int_is_integer
extern list_append
extern list_new
extern module_new
extern none_singleton
extern obj_as_index
extern obj_dealloc
extern obj_decref
extern set_exception
extern str_from_cstr_heap
extern str_type
extern tuple_new
extern type_from_parts

; --- libc ---
extern setlocale
extern localeconv

; Linux x86-64 <locale.h> constants
LC_CTYPE_VAL    equ 0
LC_NUMERIC_VAL  equ 1
LC_TIME_VAL     equ 2
LC_COLLATE_VAL  equ 3
LC_MONETARY_VAL equ 4
LC_MESSAGES_VAL equ 5
LC_ALL_VAL      equ 6
CHAR_MAX_VAL    equ 127

; Linux x86-64 `struct lconv` field offsets (verified against <locale.h>)
LCONV_DECIMAL_POINT     equ 0
LCONV_THOUSANDS_SEP     equ 8
LCONV_GROUPING          equ 16
LCONV_INT_CURR_SYMBOL   equ 24
LCONV_CURRENCY_SYMBOL   equ 32
LCONV_MON_DECIMAL_POINT equ 40
LCONV_MON_THOUSANDS_SEP equ 48
LCONV_MON_GROUPING      equ 56
LCONV_POSITIVE_SIGN     equ 64
LCONV_NEGATIVE_SIGN     equ 72
LCONV_INT_FRAC_DIGITS   equ 80
LCONV_FRAC_DIGITS       equ 81
LCONV_P_CS_PRECEDES     equ 82
LCONV_P_SEP_BY_SPACE    equ 83
LCONV_N_CS_PRECEDES     equ 84
LCONV_N_SEP_BY_SPACE    equ 85
LCONV_P_SIGN_POSN       equ 86
LCONV_N_SIGN_POSN       equ 87

section .bss
alignb 64
loc_lock:       resd 1
alignb 8
loc_error_type: resq 1

section .text

;; ============================================================================
;; loc_str_from_cstr(rdi = const char *) -> rax = owned PyStrObject*, or 0
;; Decodes a C string into str (fast ASCII path; UTF-8 + surrogateescape for
;; non-ASCII bytes).
;; Fails: 0
;; ============================================================================
LSC_A0    equ 8
LSC_A1    equ 16
LSC_A2    equ 24
LSC_RES   equ 32
LSC_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_str_from_cstr, LSC_FRAME
    xor ecx, ecx
    xor edx, edx
.scan:
    movzx eax, byte [rdi + rcx]
    test al, al
    jz .scan_done
    or edx, eax
    inc rcx
    jmp .scan
.scan_done:
    test edx, 0x80
    jnz .non_ascii
    call str_from_cstr_heap
    leave
    ret

.non_ascii:
    mov rsi, rcx
    call bytes_from_data
    test rax, rax
    jz .fail
    mov [rbp - LSC_A2], rax             ; arr[0] at lowest addr

    lea rdi, [rel lc_s_utf8]
    call str_from_cstr_heap
    mov [rbp - LSC_A1], rax             ; arr[1]

    lea rdi, [rel lc_s_surrogateescape]
    call str_from_cstr_heap
    mov [rbp - LSC_A0], rax             ; arr[2]

    lea rdi, [rbp - LSC_A2]
    mov esi, 3
    call _bytes_decode_impl             ; err: returned after releasing temp args
    mov [rbp - LSC_RES], rax

    mov rdi, [rbp - LSC_A2]
    call obj_decref
    mov rdi, [rbp - LSC_A1]
    call obj_decref
    mov rdi, [rbp - LSC_A0]
    call obj_decref

    mov rax, [rbp - LSC_RES]
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC loc_str_from_cstr

;; ============================================================================
;; loc_copy_grouping(rdi = const char *s) -> rax = owned PyListObject*, or 0
;; Mirrors CPython's copy_grouping(): empty -> [], else signed bytes up to and
;; including the terminating 0 or CHAR_MAX (127).
;; Fails: 0
;; ============================================================================
LCG_LIST  equ 8
LCG_VAL   equ 16
LCG_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_copy_grouping, LCG_FRAME
    push rbx
    push r12
    mov rbx, rdi

    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - LCG_LIST], rax

    movsx eax, byte [rbx]
    test eax, eax
    jz .done

    xor r12d, r12d
.loop:
    movsx edi, byte [rbx + r12]
    push rdi
    sub rsp, 8
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - LCG_VAL], rax
    mov rdi, [rbp - LCG_LIST]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_item
    mov rax, [rbp - LCG_VAL]
    DECREF_V rax, rcx
    add rsp, 8
    pop rdi
    test edi, edi
    jz .done
    cmp edi, CHAR_MAX_VAL
    je .done
    inc r12
    jmp .loop

.done:
    mov rax, [rbp - LCG_LIST]
    pop r12
    pop rbx
    leave
    ret

.fail_item:
    add rsp, 16
    mov rax, [rbp - LCG_VAL]
    DECREF_V rax, rcx
    mov rdi, [rbp - LCG_LIST]
    call obj_decref
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC loc_copy_grouping

;; ============================================================================
;; loc_setlocale_fn(rdi = args, rsi = nargs) -> rax = PyStrObject* or 0
;; _locale.setlocale(category, locale=None)
;; ============================================================================
LSL_CAT   equ 8
LSL_LOC   equ 16
LSL_RES   equ 24
LSL_NARGS equ 32
LSL_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL loc_setlocale_fn, LSL_FRAME
    push rbx
    NO_KEYWORDS_RET "setlocale() takes no keyword arguments", .fail
    mov rbx, rdi
    mov [rbp - LSL_NARGS], rsi
    mov qword [rbp - LSL_LOC], 0

    ; arg 1: category (int)
    mov rdi, [rbx]
    V_UNPACK rdi, rdx
    call int_is_integer
    test eax, eax
    jz .bad_cat_type
    mov rdi, [rbx]
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - LSL_CAT], rax
    mov rdi, [rbx]
    V_UNPACK rdi, rdx
    call int_fits_i64
    test eax, eax
    jz .cat_overflow

    ; optional arg 2: locale (str or None)
    cmp qword [rbp - LSL_NARGS], 2
    jl .do_call
    mov rdi, [rbx + 8]
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .do_call

    V_TEST_PTR rdi, rax
    ja .bad_loc_type
    test rdi, rdi
    jz .bad_loc_type
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .loc_is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_loc_type
.loc_is_str:
    mov rbx, rdi
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul
    lea rax, [rbx + PyStrObject.data]
    mov [rbp - LSL_LOC], rax

.do_call:
    RT_LOCK_GATED loc_lock
    mov edi, dword [rbp - LSL_CAT]
    mov rsi, [rbp - LSL_LOC]
    call setlocale wrt ..plt
    test rax, rax
    jz .set_failed
    mov rdi, rax
    call loc_str_from_cstr
    ERR_NULL .decode_failed
    mov [rbp - LSL_RES], rax
    RT_UNLOCK_GATED loc_lock
    mov rax, [rbp - LSL_RES]
    pop rbx
    leave
    ret

.decode_failed:
    RT_UNLOCK_GATED loc_lock
    jmp .fail

.set_failed:
    RT_UNLOCK_GATED loc_lock
    mov rdi, [rel loc_error_type]
    cmp qword [rbp - LSL_LOC], 0
    jz .query_err
    lea rsi, [rel lc_err_unsupported]
    call set_exception
    jmp .fail
.query_err:
    lea rsi, [rel lc_err_query]
    call set_exception
    jmp .fail

.bad_cat_type:
    FAIL exc_TypeError_type, "an integer is required", .fail
.cat_overflow:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .fail
.bad_loc_type:
    FAIL exc_TypeError_type, "setlocale() argument 2 must be str or None", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC loc_setlocale_fn

;; ============================================================================
;; loc_dict_set_str_field(rdi = dict, rsi = key cstr, rdx = val cstr) -> eax
;; Helper for localeconv(): sets dict[key] = loc_str_from_cstr(val).
;; Fails: -1
;; ============================================================================
LDS_DICT  equ 8
LDS_KEY   equ 16
LDS_VAL   equ 24
LDS_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_dict_set_str_field, LDS_FRAME
    mov [rbp - LDS_DICT], rdi
    mov [rbp - LDS_KEY], rsi
    mov rdi, rdx
    call loc_str_from_cstr
    ERR_NULL .fail
    mov [rbp - LDS_VAL], rax

    mov rdi, [rbp - LDS_KEY]
    call str_from_cstr_heap
    mov [rbp - LDS_KEY], rax

    mov rdi, [rbp - LDS_DICT]
    mov rsi, rax
    mov rdx, [rbp - LDS_VAL]
    call dict_set_str

    mov rdi, [rbp - LDS_KEY]
    call obj_decref
    mov rdi, [rbp - LDS_VAL]
    call obj_decref
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC loc_dict_set_str_field

;; ============================================================================
;; loc_dict_set_int_field(rdi = dict, rsi = key cstr, edx = signed int) -> void
;; Helper for localeconv(): sets dict[key] = int(val).
;; ============================================================================
LDI_DICT  equ 8
LDI_KEY   equ 16
LDI_VAL   equ 24
LDI_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_dict_set_int_field, LDI_FRAME
    mov [rbp - LDI_DICT], rdi
    mov [rbp - LDI_KEY], rsi
    movsxd rdi, edx
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - LDI_VAL], rax

    mov rdi, [rbp - LDI_KEY]
    call str_from_cstr_heap
    mov [rbp - LDI_KEY], rax

    mov rdi, [rbp - LDI_DICT]
    mov rsi, rax
    mov rdx, [rbp - LDI_VAL]
    call dict_set_str

    mov rdi, [rbp - LDI_KEY]
    call obj_decref
    mov rax, [rbp - LDI_VAL]
    DECREF_V rax, rcx
    leave
    ret
END_FUNC loc_dict_set_int_field

;; ============================================================================
;; loc_dict_set_grp_field(rdi = dict, rsi = key cstr, rdx = grp cstr) -> eax
;; Helper for localeconv(): sets dict[key] = loc_copy_grouping(grp).
;; Fails: -1
;; ============================================================================
LDG_DICT  equ 8
LDG_KEY   equ 16
LDG_VAL   equ 24
LDG_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_dict_set_grp_field, LDG_FRAME
    mov [rbp - LDG_DICT], rdi
    mov [rbp - LDG_KEY], rsi
    mov rdi, rdx
    call loc_copy_grouping
    ERR_NULL .fail
    mov [rbp - LDG_VAL], rax

    mov rdi, [rbp - LDG_KEY]
    call str_from_cstr_heap
    mov [rbp - LDG_KEY], rax

    mov rdi, [rbp - LDG_DICT]
    mov rsi, rax
    mov rdx, [rbp - LDG_VAL]
    call dict_set_str

    mov rdi, [rbp - LDG_KEY]
    call obj_decref
    mov rdi, [rbp - LDG_VAL]
    call obj_decref
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC loc_dict_set_grp_field

;; ============================================================================
;; loc_localeconv_fn(rdi = args, rsi = nargs) -> rax = dict or 0
;; _locale.localeconv()
;; ============================================================================
DEF_FUNC_LOCAL loc_localeconv_fn        ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "localeconv() takes no keyword arguments", .fail

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    RT_LOCK_GATED loc_lock
    call localeconv wrt ..plt
    mov rbx, rax

    ; String fields
    mov rdi, r12
    lea rsi, [rel lc_k_decimal_point]
    mov rdx, [rbx + LCONV_DECIMAL_POINT]
    call loc_dict_set_str_field
    ERR_M1 .fail_locked

    mov rdi, r12
    lea rsi, [rel lc_k_thousands_sep]
    mov rdx, [rbx + LCONV_THOUSANDS_SEP]
    call loc_dict_set_str_field
    ERR_M1 .fail_locked

    mov rdi, r12
    lea rsi, [rel lc_k_int_curr_symbol]
    mov rdx, [rbx + LCONV_INT_CURR_SYMBOL]
    call loc_dict_set_str_field
    ERR_M1 .fail_locked

    mov rdi, r12
    lea rsi, [rel lc_k_currency_symbol]
    mov rdx, [rbx + LCONV_CURRENCY_SYMBOL]
    call loc_dict_set_str_field
    ERR_M1 .fail_locked

    mov rdi, r12
    lea rsi, [rel lc_k_mon_decimal_point]
    mov rdx, [rbx + LCONV_MON_DECIMAL_POINT]
    call loc_dict_set_str_field
    ERR_M1 .fail_locked

    mov rdi, r12
    lea rsi, [rel lc_k_mon_thousands_sep]
    mov rdx, [rbx + LCONV_MON_THOUSANDS_SEP]
    call loc_dict_set_str_field
    ERR_M1 .fail_locked

    mov rdi, r12
    lea rsi, [rel lc_k_positive_sign]
    mov rdx, [rbx + LCONV_POSITIVE_SIGN]
    call loc_dict_set_str_field
    ERR_M1 .fail_locked

    mov rdi, r12
    lea rsi, [rel lc_k_negative_sign]
    mov rdx, [rbx + LCONV_NEGATIVE_SIGN]
    call loc_dict_set_str_field
    ERR_M1 .fail_locked

    ; Grouping lists
    mov rdi, r12
    lea rsi, [rel lc_k_grouping]
    mov rdx, [rbx + LCONV_GROUPING]
    call loc_dict_set_grp_field
    ERR_M1 .fail_locked

    mov rdi, r12
    lea rsi, [rel lc_k_mon_grouping]
    mov rdx, [rbx + LCONV_MON_GROUPING]
    call loc_dict_set_grp_field
    ERR_M1 .fail_locked

    ; Signed char integer fields
    mov rdi, r12
    lea rsi, [rel lc_k_int_frac_digits]
    movsx edx, byte [rbx + LCONV_INT_FRAC_DIGITS]
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_k_frac_digits]
    movsx edx, byte [rbx + LCONV_FRAC_DIGITS]
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_k_p_cs_precedes]
    movsx edx, byte [rbx + LCONV_P_CS_PRECEDES]
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_k_p_sep_by_space]
    movsx edx, byte [rbx + LCONV_P_SEP_BY_SPACE]
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_k_n_cs_precedes]
    movsx edx, byte [rbx + LCONV_N_CS_PRECEDES]
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_k_n_sep_by_space]
    movsx edx, byte [rbx + LCONV_N_SEP_BY_SPACE]
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_k_p_sign_posn]
    movsx edx, byte [rbx + LCONV_P_SIGN_POSN]
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_k_n_sign_posn]
    movsx edx, byte [rbx + LCONV_N_SIGN_POSN]
    call loc_dict_set_int_field

    RT_UNLOCK_GATED loc_lock
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.fail_locked:
    RT_UNLOCK_GATED loc_lock
    mov rdi, r12
    call obj_decref
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC loc_localeconv_fn

;; ============================================================================
;; loc_make_error_type() -> rax = heap exception class locale.Error(Exception)
;; ============================================================================
LME_NAME  equ 8
LME_BASES equ 16
LME_NS    equ 24
LME_KEY   equ 32
LME_VAL   equ 40
LME_RES   equ 48
LME_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL loc_make_error_type, LME_FRAME
    lea rdi, [rel lc_n_Error]
    call str_from_cstr_heap
    mov [rbp - LME_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - LME_BASES], rax
    lea rcx, [rel exc_Exception_type]
    INCREF rcx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    call dict_new
    mov [rbp - LME_NS], rax

    ; __module__ = "locale" (matches CPython's PyErr_NewException("locale.Error", ...))
    lea rdi, [rel lc_n_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - LME_KEY], rax
    lea rdi, [rel lc_n_locale]
    call str_from_cstr_heap
    mov [rbp - LME_VAL], rax
    mov rdi, [rbp - LME_NS]
    mov rsi, [rbp - LME_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - LME_KEY]
    call obj_decref
    mov rdi, [rbp - LME_VAL]
    call obj_decref

    ; __qualname__ = "Error"
    lea rdi, [rel lc_n_dunder_qname]
    call str_from_cstr_heap
    mov [rbp - LME_KEY], rax
    mov rdi, [rbp - LME_NS]
    mov rsi, rax
    mov rdx, [rbp - LME_NAME]
    call dict_set_str
    mov rdi, [rbp - LME_KEY]
    call obj_decref

    mov rdi, [rbp - LME_NAME]
    mov rsi, [rbp - LME_BASES]
    mov rdx, [rbp - LME_NS]
    call type_from_parts
    mov [rbp - LME_RES], rax

    mov rdi, [rbp - LME_NAME]
    call obj_decref
    mov rdi, [rbp - LME_BASES]
    call obj_decref
    mov rdi, [rbp - LME_NS]
    call obj_decref

    mov rax, [rbp - LME_RES]
    leave
    ret
END_FUNC loc_make_error_type

;; ============================================================================
;; locale_module_create() -> rax = PyModuleObject*, or 0 on error
;; ============================================================================
LMC_KEY   equ 8
LMC_VAL   equ 16
LMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global locale_module_create
DEF_FUNC locale_module_create, LMC_FRAME
    push rbx
    push r12

    call loc_make_error_type
    test rax, rax
    jz .fail
    mov [rel loc_error_type], rax
    INCREF rax

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; Error
    lea rdi, [rel lc_n_Error]
    call str_from_cstr_heap
    mov [rbp - LMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rel loc_error_type]
    call dict_set_str
    mov rdi, [rbp - LMC_KEY]
    call obj_decref
    mov rdi, [rel loc_error_type]
    call obj_decref

    ; setlocale(category, locale=None)
    lea rdi, [rel loc_setlocale_fn]
    lea rsi, [rel lc_n_setlocale]
    mov edx, 1
    mov ecx, 2
    call builtin_func_new_checked
    mov [rbp - LMC_VAL], rax
    lea rdi, [rel lc_n_setlocale]
    call str_from_cstr_heap
    mov [rbp - LMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - LMC_VAL]
    call dict_set_str
    mov rdi, [rbp - LMC_KEY]
    call obj_decref
    mov rdi, [rbp - LMC_VAL]
    call obj_decref

    ; localeconv()
    lea rdi, [rel loc_localeconv_fn]
    lea rsi, [rel lc_n_localeconv]
    xor edx, edx
    xor ecx, ecx
    call builtin_func_new_checked
    mov [rbp - LMC_VAL], rax
    lea rdi, [rel lc_n_localeconv]
    call str_from_cstr_heap
    mov [rbp - LMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - LMC_VAL]
    call dict_set_str
    mov rdi, [rbp - LMC_KEY]
    call obj_decref
    mov rdi, [rbp - LMC_VAL]
    call obj_decref

    ; Constants
    mov rdi, r12
    lea rsi, [rel lc_n_LC_CTYPE]
    mov edx, LC_CTYPE_VAL
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_n_LC_NUMERIC]
    mov edx, LC_NUMERIC_VAL
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_n_LC_TIME]
    mov edx, LC_TIME_VAL
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_n_LC_COLLATE]
    mov edx, LC_COLLATE_VAL
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_n_LC_MONETARY]
    mov edx, LC_MONETARY_VAL
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_n_LC_MESSAGES]
    mov edx, LC_MESSAGES_VAL
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_n_LC_ALL]
    mov edx, LC_ALL_VAL
    call loc_dict_set_int_field

    mov rdi, r12
    lea rsi, [rel lc_n_CHAR_MAX]
    mov edx, CHAR_MAX_VAL
    call loc_dict_set_int_field

    ; Wrap dict in PyModuleObject
    lea rdi, [rel lc_n_module]
    call str_from_cstr_heap
    mov [rbp - LMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - LMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC locale_module_create

section .rodata
lc_n_module:           db "_locale", 0
lc_n_locale:           db "locale", 0
lc_n_Error:            db "Error", 0
lc_n_setlocale:        db "setlocale", 0
lc_n_localeconv:       db "localeconv", 0
lc_n_LC_CTYPE:         db "LC_CTYPE", 0
lc_n_LC_NUMERIC:       db "LC_NUMERIC", 0
lc_n_LC_TIME:          db "LC_TIME", 0
lc_n_LC_COLLATE:       db "LC_COLLATE", 0
lc_n_LC_MONETARY:      db "LC_MONETARY", 0
lc_n_LC_MESSAGES:      db "LC_MESSAGES", 0
lc_n_LC_ALL:           db "LC_ALL", 0
lc_n_CHAR_MAX:         db "CHAR_MAX", 0
lc_n_dunder_mod:       db "__module__", 0
lc_n_dunder_qname:     db "__qualname__", 0
lc_s_utf8:             db "utf-8", 0
lc_s_surrogateescape:  db "surrogateescape", 0

lc_err_unsupported:    db "unsupported locale setting", 0
lc_err_query:          db "locale query failed", 0

lc_k_decimal_point:     db "decimal_point", 0
lc_k_thousands_sep:     db "thousands_sep", 0
lc_k_grouping:          db "grouping", 0
lc_k_int_curr_symbol:   db "int_curr_symbol", 0
lc_k_currency_symbol:   db "currency_symbol", 0
lc_k_mon_decimal_point: db "mon_decimal_point", 0
lc_k_mon_thousands_sep: db "mon_thousands_sep", 0
lc_k_mon_grouping:      db "mon_grouping", 0
lc_k_positive_sign:     db "positive_sign", 0
lc_k_negative_sign:     db "negative_sign", 0
lc_k_int_frac_digits:   db "int_frac_digits", 0
lc_k_frac_digits:       db "frac_digits", 0
lc_k_p_cs_precedes:     db "p_cs_precedes", 0
lc_k_p_sep_by_space:    db "p_sep_by_space", 0
lc_k_n_cs_precedes:     db "n_cs_precedes", 0
lc_k_n_sep_by_space:    db "n_sep_by_space", 0
lc_k_p_sign_posn:       db "p_sign_posn", 0
lc_k_n_sign_posn:       db "n_sign_posn", 0
