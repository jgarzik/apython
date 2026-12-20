; unicodedata.asm - the `unicodedata` module, over tables the tree already has.
;
; The Unicode character database in CPython is a C module over generated
; tables; here the tables were generated for other reasons and this is the
; module surface over them.  src/compiler/unicodename.asm holds the names
; `\N{...}` resolves and src/compiler/unicodecase.asm the per-character flags
; str.isdecimal() and friends read, both taken from a running CPython by
; `make regen` rather than transcribed.
;
; The property half -- category(), combining(), bidirectional(),
; east_asian_width(), mirrored(), numeric() and digit() -- needed tables
; nothing else in the tree wanted, and src/modules/unicodedataprops.asm is
; those, generated the same way from the same source.  Five of them are
; run-compressed, because the properties are enormously runny: 0x110000 code
; points collapse to 4007 rows for the general category and 229 for mirrored.
;
; decomposition() and normalize() are still absent, and they are the expensive
; pair: canonical AND compatibility decomposition, the composition exclusions
; and the Hangul algorithm.  Absent rather than approximated, so a program
; that needs one gets an AttributeError it can see rather than a confident
; wrong answer.
;
; The module existing at all is most of the value: `import unicodedata` was a
; ModuleNotFoundError, and a test module that imports it dies at collection
; with every one of its tests unrun -- 308 of them across CPython's suite.
; lib/_codecs.py and lib/re/_parser.py reach for lookup() and nothing else.

%include "macros.inc"
%include "object.inc"
%include "ucd.inc"

extern dict_set_str
extern dict_new
extern module_new
extern obj_decref
extern str_from_cstr_heap
extern str_new_heap
extern str_cp_at
extern str_type
extern bytes_type
extern uniname_lookup
extern uniname_name
extern udecimal_value
extern builtin_func_new
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_KeyError_type
extern set_exception
extern float_from_f64
extern udp_category_starts
extern udp_category_count
extern udp_category_strings
extern udp_bidi_starts
extern udp_bidi_count
extern udp_bidi_strings
extern udp_eaw_starts
extern udp_eaw_count
extern udp_eaw_strings
extern udp_combining_starts
extern udp_combining_count
extern udp_mirrored_starts
extern udp_mirrored_count
extern udp_digit_table
extern udp_digit_count
extern udp_numeric_table
extern udp_numeric_count

section .text

;; ============================================================================
;; ud_char_arg(rdi = args, rsi = nargs, rdx = the function's name, ecx = the
;;   most arguments it takes, 1 or 2) -> rax = the code point of the first
;; Fails: -1, the TypeError pending
;;
;; "A character" is a str of length exactly one, a subclass's too.
;; ============================================================================
UCA_NAME  equ 8
UCA_MAX   equ 16
UCA_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC ud_char_arg, UCA_FRAME
    mov [rbp - UCA_NAME], rdx
    mov [rbp - UCA_MAX], rcx
    test rsi, rsi
    jle .few
    cmp rsi, rcx
    ja .many
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .type
.is_str:
    cmp qword [rdi + PyStrObject.ob_length], 1
    jne .type
    xor esi, esi
    call str_cp_at
    leave
    ret
.type:
    mov r8, rdi
    mov rdx, [rbp - UCA_NAME]
    CSTRING rsi, "%s() argument must be a unicode character, not %T"
    CSTRING rcx, "%s() argument 1 must be a unicode character, not %T"
    cmp qword [rbp - UCA_MAX], 1
    cmovne rsi, rcx
    mov rcx, r8
    jmp .raise
.few:
    CSTRING r8, "%s expected at least 1 argument, got %d"
    jmp .count
.many:
    CSTRING r8, "%s expected at most 2 arguments, got %d"
.count:
    ; A module function of one argument is refused before it is called, so a
    ; wrong count gets here from a UCD method.
    mov rdx, [rbp - UCA_NAME]
    mov rcx, rsi
    CSTRING rsi, "UCD.%s() takes exactly one argument (%d given)"
    cmp qword [rbp - UCA_MAX], 1
    cmovne rsi, r8
.raise:
    lea rdi, [rel exc_TypeError_type]
    extern exc_format
    call exc_format
    mov rax, -1
    leave
    ret
END_FUNC ud_char_arg

;; ============================================================================
;; ud_default(rdi = args, rsi = nargs, rdx = what to say) -> rax = the second
;;   argument, owned: the answer for a character without the property
;; Fails: 0, a ValueError pending when there is no second argument
;; ============================================================================
DEF_FUNC ud_default
    cmp rsi, 2
    jne .raise
    mov rax, [rdi + ARG1]
    INCREF_V rax, rcx
    leave
    ret
.raise:
    lea rdi, [rel exc_ValueError_type]
    mov rsi, rdx
    call set_exception
    leave
    ret
END_FUNC ud_default

;; ============================================================================
;; ud_name_arg(rdi = a Value) -> rax = the bytes of a character's name,
;;   rdx = how many
;; Fails: 0, the TypeError pending when it is neither a str nor bytes-like
;; ============================================================================
UNA_VAL   equ 8
UNA_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC ud_name_arg, UNA_FRAME
    mov [rbp - UNA_VAL], rdi
    V_TEST_PTR rdi, rax
    ja .type
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .is_str
    IS_TYPE rax, str_type
    je .is_str
    IS_TYPE rax, bytes_type
    je .is_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .is_bytes
    extern bytes_like_ptr_len
    call bytes_like_ptr_len
    test ecx, ecx
    jz .type
    CSTRING rsi, "lookup() argument must be read-only bytes-like object, not %T"
    jmp .raise
.is_bytes:
    lea rax, [rdi + PyBytesObject.data]
    mov rdx, [rdi + PyBytesObject.ob_size]
    leave
    ret
.is_str:
    extern str_check_utf8
    call str_check_utf8
    ERR_M1 .fail
    mov rdi, [rbp - UNA_VAL]
    lea rax, [rdi + PyStrObject.data]
    mov rdx, [rdi + PyStrObject.ob_size]
    leave
    ret
.type:
    CSTRING rsi, "a bytes-like object is required, not '%T'"
.raise:
    lea rdi, [rel exc_TypeError_type]
    mov rdx, [rbp - UNA_VAL]
    call exc_format
.fail:
    RET_NULL
    leave
    ret
END_FUNC ud_name_arg

;; ============================================================================
;; ud_undefined_name(rdi = a name's bytes, rsi = how many) -> rax = 0, the
;;   KeyError pending
;; ============================================================================
DEF_FUNC ud_undefined_name
    cmp rsi, 256
    ja .long
    call str_new_heap           ; a copy, which ends in a NUL
    push rax
    push rax
    lea rdx, [rax + PyStrObject.data]
    lea rdi, [rel exc_KeyError_type]
    CSTRING rsi, "undefined character name '%s'"
    call exc_format
    pop rdi
    pop rcx
    call obj_decref
    RET_NULL
    leave
    ret
.long:
    SET_EXC exc_KeyError_type, "name too long"
    leave
    ret
END_FUNC ud_undefined_name

;; ============================================================================
;; ud_char_str(edi = a code point) -> rax = the one-character str
;; ============================================================================
UCS_BUF   equ 8
UCS_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC ud_char_str, UCS_FRAME
    mov eax, edi
    lea rdi, [rbp - UCS_BUF]
    extern ucase_utf8_put
    call ucase_utf8_put
    lea rdi, [rbp - UCS_BUF]
    mov esi, ecx
    call str_new_heap
    leave
    ret
END_FUNC ud_char_str

;; ============================================================================
;; unicodedata.lookup(name) -> the character with that name
;;
;; uniname_lookup is the same search `\N{...}` uses, aliases and the
;; algorithmic CJK family included, and its answer is the same one -- so the
;; two cannot drift.
;; ============================================================================
UDL_NAME  equ 8
UDL_LEN   equ 16
UDL_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL unicodedata_lookup, UDL_FRAME
    mov rdi, [rdi]
    call ud_name_arg
    ERR_NULL .udl_out
    mov rdi, rax
    mov rsi, rdx
    mov [rbp - UDL_NAME], rdi
    mov [rbp - UDL_LEN], rsi
    call uniname_lookup
    cmp rax, -1
    jne .udl_have_cp

    ; Fallback: Unicode Named Sequences (unicodedata.lookup only, not \N{...}).
    mov rsi, [rbp - UDL_LEN]
    test rsi, rsi
    jle .udl_miss
    cmp rsi, 255
    ja .udl_miss
    mov rdi, [rbp - UDL_NAME]
    extern uniname_named_seqs
    lea r8, [rel uniname_named_seqs]
.udl_seq_loop:
    movzx eax, byte [r8]
    test eax, eax
    jz .udl_miss
    movzx r9d, byte [r8 + 1]    ; utf8_len
    cmp rax, rsi
    jne .udl_seq_skip
    xor ecx, ecx
.udl_seq_cmp:
    cmp rcx, rax
    jae .udl_seq_hit
    movzx edx, byte [rdi + rcx]
    cmp dl, 'a'
    jb .udl_seq_up
    cmp dl, 'z'
    ja .udl_seq_up
    sub dl, 32
.udl_seq_up:
    cmp dl, byte [r8 + 2 + rcx]
    jne .udl_seq_skip
    inc rcx
    jmp .udl_seq_cmp
.udl_seq_skip:
    lea r8, [r8 + 2 + rax]
    add r8, r9
    jmp .udl_seq_loop
.udl_seq_hit:
    lea rdi, [r8 + 2 + rax]
    mov rsi, r9
    call str_new_heap
    leave
    ret

.udl_have_cp:
    mov edi, eax
    call ud_char_str
    leave
    ret
.udl_miss:
    mov rdi, [rbp - UDL_NAME]
    mov rsi, [rbp - UDL_LEN]
    call ud_undefined_name
.udl_out:
    leave
    ret
END_FUNC unicodedata_lookup

;; ============================================================================
;; unicodedata.name(chr[, default]) -> the character's name
;;
;; A character with no name is a ValueError, unless a default was given.  An
;; ALIAS is not a name: `lookup('LF')` is U+000A and `name('\n')` raises,
;; which is why uniname_name stops where the aliases begin.
;; ============================================================================
UDN_BUF   equ 152           ; UN_BUFSZ, which uniname_name decodes into
UDN_ARGS  equ 160
UDN_NARGS equ 168
UDN_FRAME equ 176           ; + 0 pushes = 176, 16-aligned
DEF_FUNC unicodedata_name, UDN_FRAME
    mov [rbp - UDN_ARGS], rdi
    mov [rbp - UDN_NARGS], rsi
    CSTRING rdx, "name"
    mov ecx, 2
    call ud_char_arg
    ERR_M1 .udn_fail

    mov rdi, rax
    lea rsi, [rbp - UDN_BUF]
    mov edx, 128
    call uniname_name
    cmp rax, -1
    je .udn_none

    mov rsi, rax
    lea rdi, [rbp - UDN_BUF]
    call str_new_heap
    leave
    ret

.udn_none:
    mov rdi, [rbp - UDN_ARGS]
    mov rsi, [rbp - UDN_NARGS]
    CSTRING rdx, "no such name"
    call ud_default              ; err: 0 is this function's own
    leave
    ret
.udn_fail:
    RET_NULL
    leave
    ret
END_FUNC unicodedata_name

;; ============================================================================
;; unicodedata.decimal(chr[, default]) -> the digit's value
;;
;; udecimal_value is the derivation str.isdecimal()'s own flag table already
;; supports, and it is exact against the committed table -- all 680 decimal
;; code points agree with CPython.
;; ============================================================================
UDD_ARGS  equ 8
UDD_NARGS equ 16
UDD_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC unicodedata_decimal, UDD_FRAME
    mov [rbp - UDD_ARGS], rdi
    mov [rbp - UDD_NARGS], rsi
    CSTRING rdx, "decimal"
    mov ecx, 2
    call ud_char_arg
    ERR_M1 .udd_fail
    mov edi, eax
    call udecimal_value
    cmp eax, -1
    je .udd_none
    movsxd rdi, eax
    call val_from_i64
    leave
    ret

.udd_none:
    mov rdi, [rbp - UDD_ARGS]
    mov rsi, [rbp - UDD_NARGS]
    CSTRING rdx, "not a decimal"
    call ud_default              ; err: 0 is this function's own
    leave
    ret
.udd_fail:
    RET_NULL
    leave
    ret
END_FUNC unicodedata_decimal

;; ============================================================================
;; udp_run_lookup(rdi = the table, rsi = its row count, edx = a code point)
;;   -> eax = the row's value
;;
;; A binary search over (dd start, dd value) rows for the LAST row whose start
;; is at or below the code point: the value holds until the next row begins.
;; Row 0 always starts at 0, so the search cannot fall off the front.
;; ============================================================================
DEF_FUNC_BARE udp_run_lookup
    xor r8, r8                  ; lo
    mov r9, rsi                 ; hi, exclusive
.url_loop:
    mov rax, r9
    sub rax, r8
    cmp rax, 1
    jle .url_done
    lea rcx, [r8 + r9]
    shr rcx, 1                  ; mid
    mov eax, [rdi + rcx * 8]
    cmp eax, edx
    ja .url_high
    mov r8, rcx
    jmp .url_loop
.url_high:
    mov r9, rcx
    jmp .url_loop
.url_done:
    mov eax, [rdi + r8 * 8 + 4]
    ret
END_FUNC udp_run_lookup

;; ============================================================================
;; udp_sparse_lookup(rdi = the table, rsi = its row count, edx = a code point,
;;                   ecx = the row's size in 8-byte units)
;;   -> rax = the row's address, or 0 when the code point is not in it
;;
;; The same search over a table that is SPARSE rather than runny -- digit and
;; numeric carry a row per code point that has the property and nothing for
;; the rest -- so a miss is a real miss.
;; ============================================================================
DEF_FUNC_BARE_LOCAL udp_sparse_lookup
    xor r8, r8
    mov r9, rsi
.usl_loop:
    cmp r8, r9
    jae .usl_miss
    lea r10, [r8 + r9]
    shr r10, 1
    mov rax, r10
    imul rax, rcx
    mov eax, [rdi + rax * 8]
    cmp eax, edx
    je .usl_hit
    jb .usl_up
    mov r9, r10
    jmp .usl_loop
.usl_up:
    lea r8, [r10 + 1]
    jmp .usl_loop
.usl_hit:
    mov rax, r10
    imul rax, rcx
    lea rax, [rdi + rax * 8]
    ret
.usl_miss:
    xor eax, eax
    ret
END_FUNC udp_sparse_lookup

;; ============================================================================
;; ud_eaw_wide(edi = a code point) -> eax = 1 when its East Asian Width is W
;; (wide) or F (fullwidth), the two that take two terminal columns.  What the
;; traceback printer measures a caret row with, as CPython's
;; _PyPegen_calculate_display_width asks unicodedata.east_asian_width.
;; ============================================================================
global ud_eaw_wide
DEF_FUNC ud_eaw_wide
    mov edx, edi
    lea rdi, [rel udp_eaw_starts]
    mov rsi, [rel udp_eaw_count]
    call udp_run_lookup
    lea rcx, [rel udp_eaw_strings]
    mov rcx, [rcx + rax * 8]
    xor eax, eax
    cmp byte [rcx + 1], 0
    jne .uew_out
    cmp byte [rcx], 'W'
    je .uew_yes
    cmp byte [rcx], 'F'
    jne .uew_out
.uew_yes:
    mov eax, 1
.uew_out:
    leave
    ret
END_FUNC ud_eaw_wide

UCD_STR_PROP unicodedata_category, "category", udp_category
UCD_STR_PROP unicodedata_bidirectional, "bidirectional", udp_bidi
UCD_STR_PROP unicodedata_east_asian_width, "east_asian_width", udp_eaw
UCD_INT_PROP unicodedata_combining, "combining", udp_combining
UCD_INT_PROP unicodedata_mirrored, "mirrored", udp_mirrored

;; ============================================================================
;; unicodedata.digit(chr[, default]) -> the character's digit value
;;
;; Sparse rather than runny: the eight hundred and eight code points that have
;; one, and a real miss for everything else.  Wider than decimal() -- the
;; superscripts and the circled digits are digits and not decimals.
;; ============================================================================
UDG_ARGS  equ 8
UDG_NARGS equ 16
UDG_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC unicodedata_digit, UDG_FRAME
    mov [rbp - UDG_ARGS], rdi
    mov [rbp - UDG_NARGS], rsi
    CSTRING rdx, "digit"
    mov ecx, 2
    call ud_char_arg
    ERR_M1 .udg_fail
    mov edx, eax
    lea rdi, [rel udp_digit_table]
    mov rsi, [rel udp_digit_count]
    mov ecx, 1                  ; one 8-byte row
    call udp_sparse_lookup
    test rax, rax
    jz .udg_none
    movsxd rdi, dword [rax + 4]
    call val_from_i64
    leave
    ret
.udg_none:
    mov rdi, [rbp - UDG_ARGS]
    mov rsi, [rbp - UDG_NARGS]
    CSTRING rdx, "not a digit"
    call ud_default              ; err: 0 is this function's own
    leave
    ret
.udg_fail:
    RET_NULL
    leave
    ret
END_FUNC unicodedata_digit

;; ============================================================================
;; unicodedata.numeric(chr[, default]) -> the character's numeric value
;;
;; A float, as CPython's is -- but stored as an exact numerator and
;; denominator, because the UCD's values include 1/3 and 1/7 and a generator
;; that wrote the float would be writing a rounding.
;; ============================================================================
UDNM_ARGS  equ 8
UDNM_NARGS equ 16
UDNM_FRAME equ 16           ; + 0 pushes = 16, 16-aligned
DEF_FUNC unicodedata_numeric, UDNM_FRAME
    mov [rbp - UDNM_ARGS], rdi
    mov [rbp - UDNM_NARGS], rsi
    CSTRING rdx, "numeric"
    mov ecx, 2
    call ud_char_arg
    ERR_M1 .udnm_fail
    mov edx, eax
    lea rdi, [rel udp_numeric_table]
    mov rsi, [rel udp_numeric_count]
    mov ecx, 3                  ; three 8-byte units: cp, numerator, denominator
    call udp_sparse_lookup
    test rax, rax
    jz .udnm_none
    cvtsi2sd xmm0, qword [rax + 8]
    cvtsi2sd xmm1, qword [rax + 16]
    divsd xmm0, xmm1
    call float_from_f64         ; double in xmm0 -> NaN-boxed float Value in rax
    leave
    ret
.udnm_none:
    mov rdi, [rbp - UDNM_ARGS]
    mov rsi, [rbp - UDNM_NARGS]
    CSTRING rdx, "not a numeric character"
    call ud_default              ; err: 0 is this function's own
    leave
    ret
.udnm_fail:
    RET_NULL
    leave
    ret
END_FUNC unicodedata_numeric

;; ============================================================================
;; unicodedata_module_create() -> the module
;; ============================================================================
UMC_S1    equ 40            ; spill slots, by nesting depth
UMC_S2    equ 48
UMC_FRAME equ 48            ; 32 + 16 slots, + 2 pushes = 64, 16-aligned
DEF_FUNC unicodedata_module_create, UMC_FRAME
    push rbx
    push r12
    call dict_new
    mov r12, rax                ; MODULE_ADD_FUNC reads the dict from r12

    MODULE_ADD_FUNC unicodedata_lookup,  ud_n_lookup
    MODULE_ADD_FUNC unicodedata_name,    ud_n_name
    MODULE_ADD_FUNC unicodedata_decimal, ud_n_decimal
    MODULE_ADD_FUNC unicodedata_digit,   ud_n_digit
    MODULE_ADD_FUNC unicodedata_numeric, ud_n_numeric
    MODULE_ADD_FUNC unicodedata_category, ud_n_category
    MODULE_ADD_FUNC unicodedata_combining, ud_n_combining
    MODULE_ADD_FUNC unicodedata_mirrored, ud_n_mirrored
    MODULE_ADD_FUNC unicodedata_bidirectional, ud_n_bidirectional
    MODULE_ADD_FUNC unicodedata_east_asian_width, ud_n_eaw
    ; The two that need the normalization tables, which are their own file:
    ; src/modules/unicodenorm.asm over src/modules/unicodenorm_tables.asm.
    extern unicodedata_normalize
    MODULE_ADD_FUNC unicodedata_normalize, ud_n_normalize
    extern unicodedata_decomposition
    MODULE_ADD_FUNC unicodedata_decomposition, ud_n_decomposition
    extern unicodedata_is_normalized
    MODULE_ADD_FUNC unicodedata_is_normalized, ud_n_is_normalized

    ; The version the tables were generated from, which is the honest answer:
    ; gen_unicodename.py writes it into its own header from the CPython it
    ; ran under.
    lea rdi, [rel ud_n_version]
    call str_from_cstr_heap
    mov rbx, rax
    lea rdi, [rel ud_v_version]
    call str_from_cstr_heap
    mov rdi, r12
    mov rsi, rbx
    mov rdx, rax
    mov [rbp - UMC_S1], rax
    call dict_set_str
    mov rdi, [rbp - UMC_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref

    ; The frozen 3.2 copy, as an attribute rather than as a module of its own:
    ; `from unicodedata import ucd_3_2_0` is how stringprep reaches it, and
    ; CPython registers it nowhere either.
    extern ucd32_object_create
    call ucd32_object_create
    test rax, rax
    jz .no_ucd32
    mov rbx, rax
    lea rdi, [rel ud_n_ucd32]
    call str_from_cstr_heap
    mov [rbp - UMC_S1], rax
    mov [rbp - UMC_S2], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - UMC_S2]
    mov rax, [rbp - UMC_S1]
    call obj_decref
    mov rdi, rbx
    call obj_decref
.no_ucd32:
    lea rdi, [rel ud_n_UCD]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, r12
    mov rsi, rax
    extern ucd_type
    lea rdx, [rel ucd_type]
    call dict_set_str
    mov rdi, rbx
    call obj_decref

    lea rdi, [rel ud_name]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC unicodedata_module_create

section .rodata
ud_name:       db "unicodedata", 0
ud_n_lookup:   db "lookup", 0
ud_n_normalize: db "normalize", 0
ud_n_ucd32:    db "ucd_3_2_0", 0
ud_n_UCD:      db "UCD", 0
ud_n_decomposition: db "decomposition", 0
ud_n_is_normalized: db "is_normalized", 0
ud_n_name:     db "name", 0
ud_n_decimal:  db "decimal", 0
ud_n_digit:    db "digit", 0
ud_n_numeric:  db "numeric", 0
ud_n_category: db "category", 0
ud_n_combining: db "combining", 0
ud_n_mirrored: db "mirrored", 0
ud_n_bidirectional: db "bidirectional", 0
ud_n_eaw:      db "east_asian_width", 0
ud_n_version:  db "unidata_version", 0
ud_v_version:  db "15.0.0", 0

section .text
