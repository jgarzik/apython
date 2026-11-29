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
extern ap_free
extern ap_malloc
extern ap_strlen
extern _bytes_decode_impl
extern builtin_func_new_checked
extern bytes_from_data
extern dict_new
extern dict_set_str
extern exc_Exception_type
extern exc_OSError_type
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
extern set_oserror
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern tuple_new
extern type_from_parts

; --- libc ---
extern __errno_location
extern bind_textdomain_codeset
extern bindtextdomain
extern dcgettext
extern dgettext
extern gettext
extern localeconv
extern nl_langinfo
extern setlocale
extern textdomain
extern wcscoll
extern wcsxfrm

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
;; loc_check_str_nonul(rdi = Value) -> rax = PyStrObject*, or 0 on error
;; Validates that rdi is a str (or subclass) with no embedded NUL bytes.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL loc_check_str_nonul, 8
    push rbx
    V_TEST_PTR rdi, rax
    ja .bad_type
    test rdi, rdi
    jz .bad_type
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_type
.is_str:
    mov rbx, rdi
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul
    mov rax, rbx
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "must be str", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC loc_check_str_nonul

;; ============================================================================
;; loc_str_to_wcs(rdi = PyStrObject*) -> rax = ap_malloc'd uint32_t*, or 0
;; Decodes UTF-8 PyStrObject into a NUL-terminated Linux wchar_t (UTF-32) array.
;; Rejects embedded NUL bytes with ValueError.
;; Fails: 0
;; ============================================================================
LSW_STR   equ 8
LSW_OUT   equ 16
LSW_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_str_to_wcs, LSW_FRAME
    push rbx
    push r12
    mov [rbp - LSW_STR], rdi
    mov r12, [rdi + PyStrObject.ob_size]
    lea rdi, [r12*4 + 4]                ; worst case: 1 wchar per byte + NUL
    call ap_malloc
    test rax, rax
    jz .fail
    mov [rbp - LSW_OUT], rax

    mov rbx, [rbp - LSW_STR]
    lea rsi, [rbx + PyStrObject.data]   ; src pointer
    lea r8, [rsi + r12]                 ; src end
    mov rdi, rax                        ; dst uint32_t*
.loop:
    cmp rsi, r8
    jae .done
    movzx eax, byte [rsi]
    test al, al
    jz .nul_err
    cmp al, 0x80
    jb .ascii
    cmp al, 0xE0
    jb .two
    cmp al, 0xF0
    jb .three
    ; 4-byte UTF-8
    lea rcx, [rsi + 4]
    cmp rcx, r8
    ja .one_fallback
    and eax, 0x07
    shl eax, 18
    movzx ecx, byte [rsi + 1]
    and ecx, 0x3F
    shl ecx, 12
    or eax, ecx
    movzx ecx, byte [rsi + 2]
    and ecx, 0x3F
    shl ecx, 6
    or eax, ecx
    movzx ecx, byte [rsi + 3]
    and ecx, 0x3F
    or eax, ecx
    add rsi, 4
    jmp .store
.three:
    lea rcx, [rsi + 3]
    cmp rcx, r8
    ja .one_fallback
    and eax, 0x0F
    shl eax, 12
    movzx ecx, byte [rsi + 1]
    and ecx, 0x3F
    shl ecx, 6
    or eax, ecx
    movzx ecx, byte [rsi + 2]
    and ecx, 0x3F
    or eax, ecx
    add rsi, 3
    jmp .store
.two:
    lea rcx, [rsi + 2]
    cmp rcx, r8
    ja .one_fallback
    and eax, 0x1F
    shl eax, 6
    movzx ecx, byte [rsi + 1]
    and ecx, 0x3F
    or eax, ecx
    add rsi, 2
    jmp .store
.one_fallback:
.ascii:
    inc rsi
.store:
    mov dword [rdi], eax
    add rdi, 4
    jmp .loop
.done:
    mov dword [rdi], 0
    mov rax, [rbp - LSW_OUT]
    pop r12
    pop rbx
    leave
    ret
.nul_err:
    mov rdi, [rbp - LSW_OUT]
    call ap_free
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC loc_str_to_wcs

;; ============================================================================
;; loc_wcs_to_str(rdi = const uint32_t*, rsi = count) -> rax = PyStrObject* or 0
;; Encodes a Linux wchar_t (UTF-32) buffer into a UTF-8 PyStrObject.
;; Fails: 0
;; ============================================================================
LWS_SRC   equ 8
LWS_CNT   equ 16
LWS_BUF   equ 24
LWS_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_wcs_to_str, LWS_FRAME
    mov [rbp - LWS_SRC], rdi
    mov [rbp - LWS_CNT], rsi
    lea rdi, [rsi*4 + 1]
    call ap_malloc
    test rax, rax
    jz .fail
    mov [rbp - LWS_BUF], rax

    mov rsi, [rbp - LWS_SRC]
    mov rcx, [rbp - LWS_CNT]
    mov rdi, rax
    xor r8d, r8d                        ; index
.loop:
    cmp r8, rcx
    jge .done
    mov eax, dword [rsi + r8*4]
    cmp eax, 0x80
    jb .b1
    cmp eax, 0x800
    jb .b2
    cmp eax, 0x10000
    jb .b3
    ; 4-byte UTF-8 (clamp invalid > 0x10FFFF to U+FFFD)
    cmp eax, 0x10FFFF
    jbe .b4_ok
    mov eax, 0xFFFD
    jmp .b3
.b4_ok:
    mov edx, eax
    shr edx, 18
    or edx, 0xF0
    mov byte [rdi], dl
    mov edx, eax
    shr edx, 12
    and edx, 0x3F
    or edx, 0x80
    mov byte [rdi + 1], dl
    mov edx, eax
    shr edx, 6
    and edx, 0x3F
    or edx, 0x80
    mov byte [rdi + 2], dl
    and eax, 0x3F
    or eax, 0x80
    mov byte [rdi + 3], al
    add rdi, 4
    jmp .next
.b3:
    mov edx, eax
    shr edx, 12
    or edx, 0xE0
    mov byte [rdi], dl
    mov edx, eax
    shr edx, 6
    and edx, 0x3F
    or edx, 0x80
    mov byte [rdi + 1], dl
    and eax, 0x3F
    or eax, 0x80
    mov byte [rdi + 2], al
    add rdi, 3
    jmp .next
.b2:
    mov edx, eax
    shr edx, 6
    or edx, 0xC0
    mov byte [rdi], dl
    and eax, 0x3F
    or eax, 0x80
    mov byte [rdi + 1], al
    add rdi, 2
    jmp .next
.b1:
    mov byte [rdi], al
    inc rdi
.next:
    inc r8
    jmp .loop
.done:
    mov rsi, rdi
    mov rdi, [rbp - LWS_BUF]
    sub rsi, rdi
    call str_new_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - LWS_BUF]
    call ap_free
    add rsp, 8
    pop rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC loc_wcs_to_str

;; ============================================================================
;; loc_strcoll_fn(rdi = args, rsi = nargs) -> rax = int Value or 0
;; _locale.strcoll(a, b) -> int
;; ============================================================================
LSC2_W1   equ 8
LSC2_W2   equ 16
LSC2_RES  equ 24
LSC2_FRAME equ 24                       ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL loc_strcoll_fn, LSC2_FRAME
    push rbx
    NO_KEYWORDS_RET "strcoll() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - LSC2_W1], 0
    mov qword [rbp - LSC2_W2], 0

    mov rdi, [rbx]
    call loc_check_str_nonul
    ERR_NULL .fail
    mov rdi, rax
    call loc_str_to_wcs
    ERR_NULL .fail
    mov [rbp - LSC2_W1], rax

    mov rdi, [rbx + 8]
    call loc_check_str_nonul
    ERR_NULL .free_w1
    mov rdi, rax
    call loc_str_to_wcs
    ERR_NULL .free_w1
    mov [rbp - LSC2_W2], rax

    RT_LOCK_GATED loc_lock
    mov rdi, [rbp - LSC2_W1]
    mov rsi, [rbp - LSC2_W2]
    call wcscoll wrt ..plt
    movsxd rbx, eax
    RT_UNLOCK_GATED loc_lock

    mov rdi, [rbp - LSC2_W2]
    call ap_free
    mov rdi, [rbp - LSC2_W1]
    call ap_free

    mov rdi, rbx
    call int_from_i64
    V_PACK rax, rdx
    pop rbx
    leave
    ret
.free_w1:
    mov rdi, [rbp - LSC2_W1]
    call ap_free
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC loc_strcoll_fn

;; ============================================================================
;; loc_strxfrm_fn(rdi = args, rsi = nargs) -> rax = PyStrObject* or 0
;; _locale.strxfrm(s) -> str
;; ============================================================================
LXF_WS    equ 8
LXF_BUF   equ 16
LXF_LEN   equ 24
LXF_ERR   equ 32
LXF_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_strxfrm_fn, LXF_FRAME
    NO_KEYWORDS_RET "strxfrm() takes no keyword arguments", .fail
    mov qword [rbp - LXF_WS], 0
    mov qword [rbp - LXF_BUF], 0

    mov rdi, [rdi]
    call loc_check_str_nonul
    ERR_NULL .fail
    mov rdi, rax
    call loc_str_to_wcs
    ERR_NULL .fail
    mov [rbp - LXF_WS], rax

    ; Query required wide-char count under loc_lock
    RT_LOCK_GATED loc_lock
    call __errno_location wrt ..plt
    mov dword [rax], 0
    xor edi, edi
    mov rsi, [rbp - LXF_WS]
    xor edx, edx
    call wcsxfrm wrt ..plt
    mov [rbp - LXF_LEN], rax
    call __errno_location wrt ..plt
    mov eax, dword [rax]
    mov [rbp - LXF_ERR], rax
    test eax, eax
    jnz .unlock_oserr

    mov rax, [rbp - LXF_LEN]
    lea rdi, [rax*4 + 4]
    call ap_malloc
    test rax, rax
    jz .unlock_fail
    mov [rbp - LXF_BUF], rax

    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbp - LXF_BUF]
    mov rsi, [rbp - LXF_WS]
    mov rdx, [rbp - LXF_LEN]
    inc rdx
    call wcsxfrm wrt ..plt
    mov [rbp - LXF_LEN], rax
    call __errno_location wrt ..plt
    mov eax, dword [rax]
    mov [rbp - LXF_ERR], rax
    test eax, eax
    jnz .unlock_oserr
    RT_UNLOCK_GATED loc_lock

    mov rdi, [rbp - LXF_BUF]
    mov rsi, [rbp - LXF_LEN]
    call loc_wcs_to_str                 ; err: returned directly after freeing buffers
    push rax
    sub rsp, 8
    mov rdi, [rbp - LXF_BUF]
    call ap_free
    mov rdi, [rbp - LXF_WS]
    call ap_free
    add rsp, 8
    pop rax
    leave
    ret

.unlock_oserr:
    RT_UNLOCK_GATED loc_lock
    mov rdi, [rbp - LXF_BUF]
    test rdi, rdi
    jz .os_no_buf
    call ap_free
.os_no_buf:
    mov rdi, [rbp - LXF_WS]
    call ap_free
    mov edi, dword [rbp - LXF_ERR]
    xor esi, esi
    call set_oserror
    jmp .fail
.unlock_fail:
    RT_UNLOCK_GATED loc_lock
    mov rdi, [rbp - LXF_WS]
    call ap_free
.fail:
    xor eax, eax
    leave
    ret
END_FUNC loc_strxfrm_fn

;; ============================================================================
;; loc_decode_nul_strings(rdi = const char *p, rsi = max_count) -> PyStrObject*
;; Joins glibc NUL-separated ERA / ALT_DIGITS strings with ';' (matching
;; CPython's decode_strings in Modules/_localemodule.c).
;; Fails: 0
;; ============================================================================
LDN_SRC   equ 8
LDN_MAX   equ 16
LDN_BUF   equ 24
LDN_FRAME equ 32                        ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL loc_decode_nul_strings, LDN_FRAME
    push rbx
    push r12
    mov [rbp - LDN_SRC], rdi
    mov [rbp - LDN_MAX], rsi

    ; First pass: compute total length (joining non-empty NUL-terminated chunks with ';')
    mov rbx, rdi
    xor r12d, r12d                      ; total bytes
    xor ecx, ecx                        ; chunk count
.pass1:
    cmp rcx, [rbp - LDN_MAX]
    jae .p1_done
    cmp byte [rbx], 0
    je .p1_done
    push rcx
    sub rsp, 8
    mov rdi, rbx
    call ap_strlen
    add rsp, 8
    pop rcx
    test rcx, rcx
    jz .p1_no_semi
    inc r12
.p1_no_semi:
    add r12, rax
    lea rbx, [rbx + rax + 1]
    inc rcx
    jmp .pass1
.p1_done:
    lea rdi, [r12 + 1]
    call ap_malloc
    test rax, rax
    jz .fail
    mov [rbp - LDN_BUF], rax

    ; Second pass: copy chunks separated by ';'
    mov rbx, [rbp - LDN_SRC]
    mov rdi, rax
    xor ecx, ecx
.pass2:
    cmp rcx, [rbp - LDN_MAX]
    jae .p2_done
    cmp byte [rbx], 0
    je .p2_done
    test rcx, rcx
    jz .p2_copy
    mov byte [rdi], ';'
    inc rdi
.p2_copy:
    movzx eax, byte [rbx]
    test al, al
    jz .p2_next
    mov byte [rdi], al
    inc rdi
    inc rbx
    jmp .p2_copy
.p2_next:
    inc rbx
    inc rcx
    jmp .pass2
.p2_done:
    mov byte [rdi], 0
    mov rdi, [rbp - LDN_BUF]
    call loc_str_from_cstr              ; err: returned directly after freeing buf
    push rax
    sub rsp, 8
    mov rdi, [rbp - LDN_BUF]
    call ap_free
    add rsp, 8
    pop rax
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
END_FUNC loc_decode_nul_strings

;; ============================================================================
;; loc_nl_langinfo_fn(rdi = args, rsi = nargs) -> rax = PyStrObject* or 0
;; _locale.nl_langinfo(item) -> str
;; ============================================================================
LNL_ITEM  equ 8
LNL_RES   equ 16
LNL_FRAME equ 16                        ; + 1 push = 24? Wait: +1 push = 24 -> use 24!
DEF_FUNC_LOCAL loc_nl_langinfo_fn, 24   ; + 1 push = 32, 16-aligned
    push rbx
    NO_KEYWORDS_RET "nl_langinfo() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, rbx
    V_UNPACK rdi, rdx
    call int_is_integer
    test eax, eax
    jz .bad_type
    mov rdi, rbx
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - LNL_ITEM], rax
    mov rdi, rbx
    V_UNPACK rdi, rdx
    call int_fits_i64
    test eax, eax
    jz .overflow

    ; Validate against the 56-entry allowlist table
    mov rax, [rbp - LNL_ITEM]
    lea rcx, [rel lc_langinfo_table]
.check_loop:
    mov rdx, [rcx]
    test rdx, rdx
    jz .unsupported
    cmp rax, [rcx + 8]
    je .allowed
    add rcx, 16
    jmp .check_loop

.allowed:
    RT_LOCK_GATED loc_lock
    mov edi, dword [rbp - LNL_ITEM]
    call nl_langinfo wrt ..plt
    test rax, rax
    jnz .non_null
    lea rax, [rel lc_s_empty]
.non_null:
    ; Glibc ERA (0x2002c) and ALT_DIGITS (0x2002f) are NUL-separated strings
    mov ecx, dword [rbp - LNL_ITEM]
    cmp ecx, 0x2002f                    ; ALT_DIGITS
    je .is_alt_digits
    cmp ecx, 0x2002c                    ; ERA
    je .is_era
.plain:
    mov rdi, rax
    call loc_str_from_cstr              ; err: returned directly after unlock
    jmp .done_decode
.is_alt_digits:
    cmp byte [rax], 0
    je .plain
    mov rdi, rax
    mov esi, 100
    call loc_decode_nul_strings         ; err: returned directly after unlock
    jmp .done_decode
.is_era:
    cmp byte [rax], 0
    je .plain
    mov rdi, rax
    mov esi, 0x7FFFFFFF
    call loc_decode_nul_strings         ; err: returned directly after unlock
.done_decode:
    mov [rbp - LNL_RES], rax
    RT_UNLOCK_GATED loc_lock
    mov rax, [rbp - LNL_RES]
    pop rbx
    leave
    ret

.bad_type:
    FAIL exc_TypeError_type, "an integer is required", .fail
.overflow:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .fail
.unsupported:
    FAIL exc_ValueError_type, "unsupported langinfo constant", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC loc_nl_langinfo_fn

;; ============================================================================
;; loc_getencoding_fn(rdi = args, rsi = nargs) -> rax = PyStrObject* or 0
;; _locale.getencoding() -> current LC_CTYPE codeset (fallback "utf-8")
;; ============================================================================
LGE_RES   equ 8
LGE_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL loc_getencoding_fn, LGE_FRAME
    NO_KEYWORDS_RET "getencoding() takes no keyword arguments", .fail
    RT_LOCK_GATED loc_lock
    mov edi, 14                         ; CODESET
    call nl_langinfo wrt ..plt
    test rax, rax
    jz .fallback
    cmp byte [rax], 0
    je .fallback
    mov rdi, rax
    call loc_str_from_cstr              ; err: returned directly after unlock
    jmp .done
.fallback:
    lea rdi, [rel lc_s_utf8]
    call str_from_cstr_heap
.done:
    mov [rbp - LGE_RES], rax
    RT_UNLOCK_GATED loc_lock
    mov rax, [rbp - LGE_RES]
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC loc_getencoding_fn

;; ============================================================================
;; loc_gettext_fn(rdi = args, rsi = nargs) -> PyStrObject* or 0
;; ============================================================================
DEF_FUNC_LOCAL loc_gettext_fn, 16
    NO_KEYWORDS_RET "gettext() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call loc_check_str_nonul
    ERR_NULL .fail
    lea rdi, [rax + PyStrObject.data]
    call gettext wrt ..plt
    mov rdi, rax
    call loc_str_from_cstr              ; err: returned directly to caller
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC loc_gettext_fn

;; ============================================================================
;; loc_dgettext_fn(rdi = args, rsi = nargs) -> PyStrObject* or 0
;; ============================================================================
LDGT_DOM   equ 8
LDGT_MSG   equ 16
LDGT_FRAME equ 24                       ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL loc_dgettext_fn, LDGT_FRAME
    push rbx
    NO_KEYWORDS_RET "dgettext() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - LDGT_DOM], 0
    mov rdi, [rbx]
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .have_dom
    call loc_check_str_nonul
    ERR_NULL .fail
    lea rax, [rax + PyStrObject.data]
    mov [rbp - LDGT_DOM], rax
.have_dom:
    mov rdi, [rbx + 8]
    call loc_check_str_nonul
    ERR_NULL .fail
    lea rsi, [rax + PyStrObject.data]
    mov rdi, [rbp - LDGT_DOM]
    call dgettext wrt ..plt
    mov rdi, rax
    call loc_str_from_cstr              ; err: returned directly to caller
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC loc_dgettext_fn

;; ============================================================================
;; loc_dcgettext_fn(rdi = args, rsi = nargs) -> PyStrObject* or 0
;; ============================================================================
LDC_DOM   equ 8
LDC_MSG   equ 16
LDC_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL loc_dcgettext_fn, LDC_FRAME
    push rbx
    NO_KEYWORDS_RET "dcgettext() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - LDC_DOM], 0
    mov rdi, [rbx]
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .have_dom
    call loc_check_str_nonul
    ERR_NULL .fail
    lea rax, [rax + PyStrObject.data]
    mov [rbp - LDC_DOM], rax
.have_dom:
    mov rdi, [rbx + 8]
    call loc_check_str_nonul
    ERR_NULL .fail
    lea rax, [rax + PyStrObject.data]
    mov [rbp - LDC_MSG], rax
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
    call int_is_integer
    test eax, eax
    jz .bad_cat
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .fail
    mov edx, eax
    mov rdi, [rbp - LDC_DOM]
    mov rsi, [rbp - LDC_MSG]
    call dcgettext wrt ..plt
    mov rdi, rax
    call loc_str_from_cstr              ; err: returned directly to caller
    pop rbx
    leave
    ret
.bad_cat:
    FAIL exc_TypeError_type, "an integer is required", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC loc_dcgettext_fn

;; ============================================================================
;; loc_textdomain_fn(rdi = args, rsi = nargs) -> PyStrObject* or 0
;; ============================================================================
DEF_FUNC_LOCAL loc_textdomain_fn, 16
    NO_KEYWORDS_RET "textdomain() takes no keyword arguments", .fail
    xor eax, eax
    test rsi, rsi
    jz .do_call
    mov rdi, [rdi]
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .do_call
    call loc_check_str_nonul
    ERR_NULL .fail
    lea rax, [rax + PyStrObject.data]
.do_call:
    mov rdi, rax
    call textdomain wrt ..plt
    test rax, rax
    jz .ret_none
    mov rdi, rax
    call loc_str_from_cstr              ; err: returned directly to caller
    leave
    ret
.ret_none:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC loc_textdomain_fn

;; ============================================================================
;; loc_bindtextdomain_fn(rdi = args, rsi = nargs) -> PyStrObject* or None
;; ============================================================================
LBT_DOM   equ 8
LBT_DIR   equ 16
LBT_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL loc_bindtextdomain_fn, LBT_FRAME
    push rbx
    NO_KEYWORDS_RET "bindtextdomain() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - LBT_DIR], 0
    push rsi
    sub rsp, 8
    mov rdi, [rbx]
    call loc_check_str_nonul            ; err: checked via test rcx, rcx below
    mov rcx, rax
    add rsp, 8
    pop rsi
    test rcx, rcx
    jz .fail
    lea rax, [rcx + PyStrObject.data]
    mov [rbp - LBT_DOM], rax
    cmp rsi, 2
    jl .do_call
    mov rdi, [rbx + 8]
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .do_call
    call loc_check_str_nonul
    ERR_NULL .fail
    lea rax, [rax + PyStrObject.data]
    mov [rbp - LBT_DIR], rax
.do_call:
    mov rdi, [rbp - LBT_DOM]
    mov rsi, [rbp - LBT_DIR]
    call bindtextdomain wrt ..plt
    test rax, rax
    jz .ret_none
    mov rdi, rax
    call loc_str_from_cstr              ; err: returned directly to caller
    pop rbx
    leave
    ret
.ret_none:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC loc_bindtextdomain_fn

;; ============================================================================
;; loc_bind_textdomain_codeset_fn(rdi = args, rsi = nargs) -> PyStrObject* or None
;; ============================================================================
LBC_DOM   equ 8
LBC_CS    equ 16
LBC_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL loc_bind_textdomain_codeset_fn, LBC_FRAME
    push rbx
    NO_KEYWORDS_RET "bind_textdomain_codeset() takes no keyword arguments", .fail
    mov rbx, rdi
    mov qword [rbp - LBC_CS], 0
    push rsi
    sub rsp, 8
    mov rdi, [rbx]
    call loc_check_str_nonul            ; err: checked via test rcx, rcx below
    mov rcx, rax
    add rsp, 8
    pop rsi
    test rcx, rcx
    jz .fail
    lea rax, [rcx + PyStrObject.data]
    mov [rbp - LBC_DOM], rax
    cmp rsi, 2
    jl .do_call
    mov rdi, [rbx + 8]
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .do_call
    call loc_check_str_nonul
    ERR_NULL .fail
    lea rax, [rax + PyStrObject.data]
    mov [rbp - LBC_CS], rax
.do_call:
    mov rdi, [rbp - LBC_DOM]
    mov rsi, [rbp - LBC_CS]
    call bind_textdomain_codeset wrt ..plt
    test rax, rax
    jz .ret_none
    mov rdi, rax
    call loc_str_from_cstr              ; err: returned directly to caller
    pop rbx
    leave
    ret
.ret_none:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC loc_bind_textdomain_codeset_fn

;; ============================================================================
;; loc_add_func(rdi = dict, rsi = name cstr, rdx = fn, ecx = min, r8d = max) -> void
;; ============================================================================
LAF_DICT  equ 8
LAF_NAME  equ 16
LAF_VAL   equ 24
LAF_KEY   equ 32
LAF_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL loc_add_func, LAF_FRAME
    mov [rbp - LAF_DICT], rdi
    mov [rbp - LAF_NAME], rsi
    mov rdi, rdx
    ; rsi already = name cstr
    mov edx, ecx
    mov ecx, r8d
    call builtin_func_new_checked
    mov [rbp - LAF_VAL], rax
    mov rdi, [rbp - LAF_NAME]
    call str_from_cstr_heap
    mov [rbp - LAF_KEY], rax
    mov rdi, [rbp - LAF_DICT]
    mov rsi, rax
    mov rdx, [rbp - LAF_VAL]
    call dict_set_str
    mov rdi, [rbp - LAF_KEY]
    call obj_decref
    mov rdi, [rbp - LAF_VAL]
    call obj_decref
    leave
    ret
END_FUNC loc_add_func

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

    ; Additional functions: strcoll, strxfrm, nl_langinfo, getencoding, gettext*
    mov rdi, r12
    CSTRING rsi, "strcoll"
    lea rdx, [rel loc_strcoll_fn]
    mov ecx, 2
    mov r8d, 2
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "strxfrm"
    lea rdx, [rel loc_strxfrm_fn]
    mov ecx, 1
    mov r8d, 1
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "nl_langinfo"
    lea rdx, [rel loc_nl_langinfo_fn]
    mov ecx, 1
    mov r8d, 1
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "getencoding"
    lea rdx, [rel loc_getencoding_fn]
    xor ecx, ecx
    xor r8d, r8d
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "gettext"
    lea rdx, [rel loc_gettext_fn]
    mov ecx, 1
    mov r8d, 1
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "dgettext"
    lea rdx, [rel loc_dgettext_fn]
    mov ecx, 2
    mov r8d, 2
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "dcgettext"
    lea rdx, [rel loc_dcgettext_fn]
    mov ecx, 3
    mov r8d, 3
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "textdomain"
    lea rdx, [rel loc_textdomain_fn]
    xor ecx, ecx
    mov r8d, 1
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "bindtextdomain"
    lea rdx, [rel loc_bindtextdomain_fn]
    mov ecx, 1
    mov r8d, 2
    call loc_add_func

    mov rdi, r12
    CSTRING rsi, "bind_textdomain_codeset"
    lea rdx, [rel loc_bind_textdomain_codeset_fn]
    mov ecx, 1
    mov r8d, 2
    call loc_add_func

    ; Export all 56 Linux glibc <langinfo.h> constants
    lea rbx, [rel lc_langinfo_table]
.li_const_loop:
    mov rsi, [rbx]
    test rsi, rsi
    jz .li_const_done
    mov rdi, r12
    mov edx, dword [rbx + 8]
    call loc_dict_set_int_field
    add rbx, 16
    jmp .li_const_loop
.li_const_done:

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
lc_s_empty:             db 0

; 56 Linux glibc <langinfo.h> constants exported by CPython 3.12 _locale
lc_li_CODESET:     db "CODESET", 0
lc_li_RADIXCHAR:   db "RADIXCHAR", 0
lc_li_THOUSEP:     db "THOUSEP", 0
lc_li_ABDAY_1:     db "ABDAY_1", 0
lc_li_ABDAY_2:     db "ABDAY_2", 0
lc_li_ABDAY_3:     db "ABDAY_3", 0
lc_li_ABDAY_4:     db "ABDAY_4", 0
lc_li_ABDAY_5:     db "ABDAY_5", 0
lc_li_ABDAY_6:     db "ABDAY_6", 0
lc_li_ABDAY_7:     db "ABDAY_7", 0
lc_li_DAY_1:       db "DAY_1", 0
lc_li_DAY_2:       db "DAY_2", 0
lc_li_DAY_3:       db "DAY_3", 0
lc_li_DAY_4:       db "DAY_4", 0
lc_li_DAY_5:       db "DAY_5", 0
lc_li_DAY_6:       db "DAY_6", 0
lc_li_DAY_7:       db "DAY_7", 0
lc_li_ABMON_1:     db "ABMON_1", 0
lc_li_ABMON_2:     db "ABMON_2", 0
lc_li_ABMON_3:     db "ABMON_3", 0
lc_li_ABMON_4:     db "ABMON_4", 0
lc_li_ABMON_5:     db "ABMON_5", 0
lc_li_ABMON_6:     db "ABMON_6", 0
lc_li_ABMON_7:     db "ABMON_7", 0
lc_li_ABMON_8:     db "ABMON_8", 0
lc_li_ABMON_9:     db "ABMON_9", 0
lc_li_ABMON_10:    db "ABMON_10", 0
lc_li_ABMON_11:    db "ABMON_11", 0
lc_li_ABMON_12:    db "ABMON_12", 0
lc_li_MON_1:       db "MON_1", 0
lc_li_MON_2:       db "MON_2", 0
lc_li_MON_3:       db "MON_3", 0
lc_li_MON_4:       db "MON_4", 0
lc_li_MON_5:       db "MON_5", 0
lc_li_MON_6:       db "MON_6", 0
lc_li_MON_7:       db "MON_7", 0
lc_li_MON_8:       db "MON_8", 0
lc_li_MON_9:       db "MON_9", 0
lc_li_MON_10:      db "MON_10", 0
lc_li_MON_11:      db "MON_11", 0
lc_li_MON_12:      db "MON_12", 0
lc_li_AM_STR:      db "AM_STR", 0
lc_li_PM_STR:      db "PM_STR", 0
lc_li_D_T_FMT:     db "D_T_FMT", 0
lc_li_D_FMT:       db "D_FMT", 0
lc_li_T_FMT:       db "T_FMT", 0
lc_li_T_FMT_AMPM:  db "T_FMT_AMPM", 0
lc_li_ERA:         db "ERA", 0
lc_li_ERA_D_FMT:   db "ERA_D_FMT", 0
lc_li_ALT_DIGITS:  db "ALT_DIGITS", 0
lc_li_ERA_D_T_FMT: db "ERA_D_T_FMT", 0
lc_li_ERA_T_FMT:   db "ERA_T_FMT", 0
lc_li__DATE_FMT:   db "_DATE_FMT", 0
lc_li_CRNCYSTR:    db "CRNCYSTR", 0
lc_li_YESEXPR:     db "YESEXPR", 0
lc_li_NOEXPR:      db "NOEXPR", 0

align 8
lc_langinfo_table:
    dq lc_li_CODESET,     0x0000e
    dq lc_li_RADIXCHAR,   0x10000
    dq lc_li_THOUSEP,     0x10001
    dq lc_li_ABDAY_1,     0x20000
    dq lc_li_ABDAY_2,     0x20001
    dq lc_li_ABDAY_3,     0x20002
    dq lc_li_ABDAY_4,     0x20003
    dq lc_li_ABDAY_5,     0x20004
    dq lc_li_ABDAY_6,     0x20005
    dq lc_li_ABDAY_7,     0x20006
    dq lc_li_DAY_1,       0x20007
    dq lc_li_DAY_2,       0x20008
    dq lc_li_DAY_3,       0x20009
    dq lc_li_DAY_4,       0x2000a
    dq lc_li_DAY_5,       0x2000b
    dq lc_li_DAY_6,       0x2000c
    dq lc_li_DAY_7,       0x2000d
    dq lc_li_ABMON_1,     0x2000e
    dq lc_li_ABMON_2,     0x2000f
    dq lc_li_ABMON_3,     0x20010
    dq lc_li_ABMON_4,     0x20011
    dq lc_li_ABMON_5,     0x20012
    dq lc_li_ABMON_6,     0x20013
    dq lc_li_ABMON_7,     0x20014
    dq lc_li_ABMON_8,     0x20015
    dq lc_li_ABMON_9,     0x20016
    dq lc_li_ABMON_10,    0x20017
    dq lc_li_ABMON_11,    0x20018
    dq lc_li_ABMON_12,    0x20019
    dq lc_li_MON_1,       0x2001a
    dq lc_li_MON_2,       0x2001b
    dq lc_li_MON_3,       0x2001c
    dq lc_li_MON_4,       0x2001d
    dq lc_li_MON_5,       0x2001e
    dq lc_li_MON_6,       0x2001f
    dq lc_li_MON_7,       0x20020
    dq lc_li_MON_8,       0x20021
    dq lc_li_MON_9,       0x20022
    dq lc_li_MON_10,      0x20023
    dq lc_li_MON_11,      0x20024
    dq lc_li_MON_12,      0x20025
    dq lc_li_AM_STR,      0x20026
    dq lc_li_PM_STR,      0x20027
    dq lc_li_D_T_FMT,     0x20028
    dq lc_li_D_FMT,       0x20029
    dq lc_li_T_FMT,       0x2002a
    dq lc_li_T_FMT_AMPM,  0x2002b
    dq lc_li_ERA,         0x2002c
    dq lc_li_ERA_D_FMT,   0x2002e
    dq lc_li_ALT_DIGITS,  0x2002f
    dq lc_li_ERA_D_T_FMT, 0x20030
    dq lc_li_ERA_T_FMT,   0x20031
    dq lc_li__DATE_FMT,   0x2006c
    dq lc_li_CRNCYSTR,    0x4000f
    dq lc_li_YESEXPR,     0x50000
    dq lc_li_NOEXPR,      0x50001
    dq 0, 0
