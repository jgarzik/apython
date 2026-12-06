; sre_template.asm - the replacement-template mini-language
;
; Implements Match.expand() and the string/bytes replacement form of
; Pattern.sub()/subn(), expanding `\1`, `\g<name>`, and template escapes.
;
; A parsed template is an ordinary list whose elements are either a str -- a
; literal run -- or an int, the number of a group to substitute.  That is the
; same shape re._parser.parse_template builds, and it lets sub() parse once
; and expand per match, as CPython's does.
;
; The syntax is _parser.parse_template's, which is NOT the pattern syntax:
;   \g<name>  \g<7>     a group, by name or by number
;   \1 .. \99            a group, by number
;   \0, \012             an octal character (three octal digits after a \0..\7
;                        are an octal escape, not a two-digit group)
;   \n \t \r \v \f \a \b \\   the fixed escapes; \b is a backspace here, not a
;                        word boundary
;   \<anything else>     an ASCII letter is an error, anything else keeps the
;                        backslash and the character both

%include "macros.inc"
%include "object.inc"
%include "sre.inc"

extern dict_get_quiet
extern dict_get
extern set_exception
extern ap_malloc
extern ap_free
extern obj_decref
extern sre_new_slice
extern str_type
extern bytes_type
extern bool_false
extern str_method_isidentifier
extern exc_TypeError_type
extern ap_strcmp
extern sp_arg_i64
extern PyObject_GetBuffer
extern PyBuffer_Release
extern list_new
extern list_append
extern str_method_join
extern sre_match_get_group_str
extern obj_as_index
extern exc_IndexError_type
extern exc_ValueError_type
extern exc_MemoryError_type
extern exc_new
extern str_from_cstr_heap
extern obj_getattr_opt
extern obj_call_n
extern sys_modules_dict
extern v_int_bias

section .text

;; ============================================================================
;; tp_set_error(rdi = the message prefix, rsi = extra bytes, rdx = a number, a
;;              length or a character, ecx = how to finish the message,
;;              r8 = the template, r9 = the position)
;;   -> rax = 0, always, with the exception pending
;;
;;   ecx = 0   the prefix alone                    "missing <"
;;   ecx = 1   the prefix and rdx as a number      "invalid group reference 99"
;;   ecx = 2   the prefix and rsi/rdx quoted       "bad character in group name '1a'"
;;   ecx = 3   the prefix and rdx as an escape     "bad escape \q"
;;
;; With r8 = 0 the message carries no position and the class is IndexError,
;; which is what CPython raises for an unknown group name.
;;
;; The class is re.error, which is defined in Python: it is fetched out of
;; sys.modules the moment it is needed, which is always after `import re`,
;; because a template is only ever parsed through re.sub, re.subn or
;; Match.expand.  Constructing it there rather than here is also what appends
;; " at position N" -- re.error does that itself, out of the pattern and
;; offset it is handed.  With no `re` in sys.modules the message stands on its
;; own as a ValueError.
;; ============================================================================
TPE_MODE  equ 8
TPE_TMPL  equ 16
TPE_POS   equ 24
TPE_MSG   equ 32
TPE_DIGITS equ 56            ; 24 bytes, for the decimal of mode 1
TPE_TMP   equ 64             ; a temporary held across a call
TPE_RE    equ 72             ; the owned `re` module
TPE_ARGS  equ 96             ; three Values
TPE_BUF   equ 96 + 384
TPE_FRAME equ TPE_BUF + 8     ; + 1 push = TPE_BUF + 16

DEF_FUNC_LOCAL tp_set_error, TPE_FRAME
    push rbx
    mov [rbp - TPE_MODE], rcx
    mov [rbp - TPE_TMPL], r8
    mov [rbp - TPE_POS], r9

    ; The prefix.
    lea rbx, [rbp - TPE_BUF]
    xor eax, eax
.tpe_prefix:
    cmp eax, 180
    jge .tpe_prefix_done
    mov r10b, [rdi + rax]
    test r10b, r10b
    jz .tpe_prefix_done
    mov [rbx + rax], r10b
    inc eax
    jmp .tpe_prefix
.tpe_prefix_done:
    add rbx, rax

    mov rcx, [rbp - TPE_MODE]
    cmp rcx, 1
    je .tpe_number
    cmp rcx, 2
    je .tpe_quoted
    cmp rcx, 3
    je .tpe_escape
    jmp .tpe_finish

.tpe_number:
    mov byte [rbx], ' '
    inc rbx
    mov rax, rdx
    lea rcx, [rbp - TPE_DIGITS]
    mov r10d, 10
    xor r8, r8                  ; digits written
.tpe_num_loop:
    xor rdx, rdx
    div r10
    add dl, '0'
    mov [rcx + r8], dl
    inc r8
    test rax, rax
    jnz .tpe_num_loop
.tpe_num_copy:
    dec r8
    mov dl, [rcx + r8]
    mov [rbx], dl
    inc rbx
    test r8, r8
    jnz .tpe_num_copy
    jmp .tpe_finish

.tpe_quoted:
    mov byte [rbx], ' '
    mov byte [rbx + 1], 39      ; '
    add rbx, 2
    cmp rdx, 40
    jbe .tpe_quote_len_ok
    mov edx, 40
.tpe_quote_len_ok:
    ; Bytes templates format non-ASCII / control bytes with \xHH escapes
    ; (matching Python's %a in re._parser), while str templates copy UTF-8.
    mov rax, [rbp - TPE_TMPL]
    test rax, rax
    jz .tpe_quote_str
    mov rax, [rax + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .tpe_quote_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .tpe_quote_str

    xor eax, eax
    lea r9, [rel tpe_hex_digits]
.tpe_quote_bytes:
    cmp rax, rdx
    jge .tpe_quote_bytes_done
    movzx ecx, byte [rsi + rax]
    cmp ecx, 0x20
    jb .tpe_qb_hex
    cmp ecx, 0x7f
    jae .tpe_qb_hex
    cmp ecx, 92                 ; backslash
    je .tpe_qb_esc
    cmp ecx, 39                 ; single quote
    je .tpe_qb_esc
    mov [rbx], cl
    inc rbx
    jmp .tpe_qb_next
.tpe_qb_esc:
    mov byte [rbx], 92
    mov [rbx + 1], cl
    add rbx, 2
    jmp .tpe_qb_next
.tpe_qb_hex:
    mov byte [rbx], 92          ; backslash
    mov byte [rbx + 1], 'x'
    mov r10d, ecx
    shr r10d, 4
    mov r10b, [r9 + r10]
    mov [rbx + 2], r10b
    and ecx, 0x0f
    mov cl, [r9 + rcx]
    mov [rbx + 3], cl
    add rbx, 4
.tpe_qb_next:
    inc rax
    jmp .tpe_quote_bytes
.tpe_quote_bytes_done:
    mov byte [rbx], 39
    inc rbx
    jmp .tpe_finish

.tpe_quote_str:
    xor eax, eax
.tpe_quote_copy:
    cmp rax, rdx
    jge .tpe_quote_close
    mov r10b, [rsi + rax]
    mov [rbx + rax], r10b
    inc rax
    jmp .tpe_quote_copy
.tpe_quote_close:
    add rbx, rax
    mov byte [rbx], 39
    inc rbx
    jmp .tpe_finish

.tpe_escape:
    mov byte [rbx], ' '
    mov byte [rbx + 1], 92      ; backslash
    mov [rbx + 2], dl
    add rbx, 3

.tpe_finish:
    mov byte [rbx], 0
    lea rdi, [rbp - TPE_BUF]
    call str_from_cstr_heap
    mov [rbp - TPE_MSG], rax

    ; re.error, if `re` is loaded and there is a position to report.
    cmp qword [rbp - TPE_TMPL], 0
    je .tpe_index
    mov rax, [rel sys_modules_dict]
    test rax, rax
    jz .tpe_plain
    CSTRING rdi, "re"
    call str_from_cstr_heap
    mov [rbp - TPE_TMP], rax
    mov rdi, [rel sys_modules_dict]
    mov rsi, rax
    call dict_get_quiet
    mov rbx, rax
    mov rdi, [rbp - TPE_TMP]
    call obj_decref
    V_TEST_PTR rbx, rdx
    ja .tpe_plain

    mov [rbp - TPE_RE], rbx     ; save owned `re` module
    CSTRING rdi, "error"
    call str_from_cstr_heap
    mov [rbp - TPE_TMP], rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov rbx, rax
    mov rdi, [rbp - TPE_TMP]
    call obj_decref             ; drop "error" str
    mov rdi, [rbp - TPE_RE]
    call obj_decref             ; drop owned `re` module
    test rbx, rbx
    jz .tpe_plain
    V_TEST_PTR rbx, rax
    ja .tpe_plain

    ; error(msg, template, pos)
    mov rax, [rbp - TPE_MSG]
    mov [rbp - TPE_ARGS], rax
    mov rax, [rbp - TPE_TMPL]
    mov [rbp - TPE_ARGS + 8], rax
    mov rax, [rbp - TPE_POS]
    add rax, [rel v_int_bias]
    mov [rbp - TPE_ARGS + 16], rax
    mov rdi, rbx
    lea rsi, [rbp - TPE_ARGS]
    mov edx, 3
    call obj_call_n             ; err: .tpe_plain, below
    mov [rbp - TPE_TMP], rax
    mov rdi, rbx
    call obj_decref             ; the error class
    mov rax, [rbp - TPE_TMP]
    V_TEST_PTR rax, rdx
    ja .tpe_plain
    mov rdi, [rbp - TPE_MSG]
    call obj_decref
    mov rdi, [rbp - TPE_TMP]
    jmp .tpe_install

.tpe_index:
    lea rdi, [rel exc_IndexError_type]
    mov rsi, [rbp - TPE_MSG]
    call exc_new
    mov [rbp - TPE_TMP], rax
    mov rdi, [rbp - TPE_MSG]
    call obj_decref
    mov rdi, [rbp - TPE_TMP]
    jmp .tpe_install

.tpe_plain:
    ; No `re` in sys.modules, or it has no error: the message on its own.
    lea rdi, [rel exc_ValueError_type]
    mov rsi, [rbp - TPE_MSG]
    call exc_new
    mov [rbp - TPE_TMP], rax
    mov rdi, [rbp - TPE_MSG]
    call obj_decref
    mov rdi, [rbp - TPE_TMP]
.tpe_install:                   ; rdi = the exception, owned
    extern exc_install
    call exc_install
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC tp_set_error

;; ============================================================================
;; sre_template_parse(rdi = the template, rsi = pattern) -> rax = a list
;; Fails: 0
;;
;; Literal runs become str -- or bytes, for a bytes template -- elements, and
;; group references become int elements; element 0 is always a literal.
;; Which kind the pieces are is the template's own, and it is the only
;; difference between the two: the escape syntax is identical, and a bytes
;; template is scanned as bytes because that is what it already does.  Group
;; references are checked against the pattern whatever the kinds.
;; A template that does not parse is re.error -- or IndexError, for a group
;; name the pattern does not have -- pending, with nothing left allocated.
;; ============================================================================
TP_TMPL   equ 8
TP_PAT    equ 16
TP_DATA   equ 24
TP_LEN    equ 32
TP_BUF    equ 40
TP_BLEN   equ 48
TP_LIST   equ 56
TP_POS    equ 64
TP_NGROUP equ 72
TP_SCRATCH equ 80
TP_ISBYTES equ 88           ; the template's kind, which the pieces take
TP_ERRPOS equ 96            ; where an error message says it went wrong
TP_NAMEP  equ 104           ; a group name's bytes, for the message
TP_NAMEL  equ 112
TP_VIEW   equ 112 + Py_buffer_size
TP_FRAME  equ ((TP_VIEW + 15) & ~15)

DEF_FUNC sre_template_parse, TP_FRAME
    mov [rbp - TP_TMPL], rdi
    mov [rbp - TP_PAT], rsi
    mov qword [rbp - TP_BUF], 0
    mov qword [rbp - TP_LIST], 0
    mov qword [rbp - TP_VIEW + Py_buffer.obj], 0

    mov eax, [rsi + SRE_PatternObject.groups]
    mov [rbp - TP_NGROUP], rax

    ; The pieces take the TEMPLATE's kind, not the pattern's: CPython's
    ; parse_template builds its literals from the replacement it scans, so a
    ; str replacement for a bytes pattern parses to str pieces, and the
    ; mismatch surfaces only when a substitution joins them.  The caller has
    ; already refused anything that is neither a str nor a bytes.
    ; bytes keeps its data at +32 and str at +48; ob_size is at +24 in
    ; both.
    xor ecx, ecx
    mov rax, [rdi + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rax, rdx
    je .tp_str_data
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .tp_str_data
    lea rdx, [rel bytes_type]
    cmp rax, rdx
    je .tp_kind_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .tp_kind_bytes
    ; Any other bytes-like buffer (bytearray, memoryview, array): PyObject_GetBuffer.
    mov qword [rbp - TP_ISBYTES], 1
    lea rsi, [rbp - TP_VIEW]
    xor edx, edx                ; PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: negative return checked below
    test eax, eax
    js .tp_fail
    mov rax, [rbp - TP_VIEW + Py_buffer.buf]
    mov [rbp - TP_DATA], rax
    mov rax, [rbp - TP_VIEW + Py_buffer.len]
    mov [rbp - TP_LEN], rax
    jmp .tp_alloc_buf
.tp_kind_bytes:
    mov qword [rbp - TP_ISBYTES], 1
    lea rax, [rdi + PyBytesObject.data]
    jmp .tp_have_data
.tp_str_data:
    mov qword [rbp - TP_ISBYTES], 0
    lea rax, [rdi + PyStrObject.data]
.tp_have_data:
    mov [rbp - TP_DATA], rax
    mov rax, [rdi + PyStrObject.ob_size]
    mov [rbp - TP_LEN], rax
.tp_alloc_buf:

    ; A literal is never longer than its source, except that an octal escape
    ; can name a code point above 127 and so take two UTF-8 bytes where it
    ; took four in the source.  Twice the length is comfortably enough.
    lea rdi, [rax + rax + 8]
    call ap_malloc
    test rax, rax
    jz .tp_oom
    mov [rbp - TP_BUF], rax
    mov qword [rbp - TP_BLEN], 0

    xor edi, edi
    call list_new
    test rax, rax
    jz .tp_oom
    mov [rbp - TP_LIST], rax

    mov qword [rbp - TP_POS], 0
.tp_loop:
    mov rcx, [rbp - TP_POS]
    cmp rcx, [rbp - TP_LEN]
    jge .tp_done
    mov rdx, [rbp - TP_DATA]
    movzx eax, byte [rdx + rcx]
    cmp al, '\'
    je .tp_escape
    call .tp_emit
    inc qword [rbp - TP_POS]
    jmp .tp_loop

.tp_done:
    call .tp_flush
    mov rax, [rbp - TP_LIST]
    mov [rbp - TP_SCRATCH], rax
    mov rdi, [rbp - TP_BUF]
    call ap_free
    cmp qword [rbp - TP_VIEW + Py_buffer.obj], 0
    je .tp_done_ret
    lea rdi, [rbp - TP_VIEW]
    call PyBuffer_Release
.tp_done_ret:
    mov rax, [rbp - TP_SCRATCH]
    leave
    ret

;; --- the escape sequences -------------------------------------------------
.tp_escape:
    ; rcx = the index of the backslash
    inc rcx
    cmp rcx, [rbp - TP_LEN]
    jge .tp_trailing
    movzx eax, byte [rdx + rcx]
    mov [rbp - TP_POS], rcx     ; the escape character's own index
    mov [rbp - TP_ERRPOS], rcx  ; and where a message about it points

    cmp al, 'g'
    je .tp_gref
    cmp al, '0'
    je .tp_octal
    cmp al, '1'
    jb .tp_fixed
    cmp al, '9'
    jbe .tp_digit

.tp_fixed:
    cmp al, 'n'
    je .tp_fix_n
    cmp al, 't'
    je .tp_fix_t
    cmp al, 'r'
    je .tp_fix_r
    cmp al, 'v'
    je .tp_fix_v
    cmp al, 'f'
    je .tp_fix_f
    cmp al, 'a'
    je .tp_fix_a
    cmp al, 'b'
    je .tp_fix_b
    cmp al, '\'
    je .tp_fix_bs

    ; An ASCII letter with no meaning is an error; anything else keeps both
    ; characters, so that r'\.' stays a backslash and a dot.
    mov cl, al
    or  cl, 0x20
    cmp cl, 'a'
    jb .tp_keep_both
    cmp cl, 'z'
    jbe .tp_bad_escape
.tp_keep_both:
    push rax
    mov al, '\'
    call .tp_emit
    pop rax
    call .tp_emit
    inc qword [rbp - TP_POS]
    jmp .tp_loop

.tp_fix_n:
    mov al, 10
    jmp .tp_fix_emit
.tp_fix_t:
    mov al, 9
    jmp .tp_fix_emit
.tp_fix_r:
    mov al, 13
    jmp .tp_fix_emit
.tp_fix_v:
    mov al, 11
    jmp .tp_fix_emit
.tp_fix_f:
    mov al, 12
    jmp .tp_fix_emit
.tp_fix_a:
    mov al, 7
    jmp .tp_fix_emit
.tp_fix_b:
    mov al, 8
    jmp .tp_fix_emit
.tp_fix_bs:
    mov al, '\'
.tp_fix_emit:
    call .tp_emit
    inc qword [rbp - TP_POS]
    jmp .tp_loop

;; \0 opens an octal escape of up to three digits in total.
.tp_octal:
    xor r8d, r8d                ; the value
    mov r9d, 1                  ; digits taken, counting the 0
.tp_oct_more:
    cmp r9d, 3
    jge .tp_oct_done
    mov rcx, [rbp - TP_POS]
    inc rcx
    cmp rcx, [rbp - TP_LEN]
    jge .tp_oct_done
    mov rdx, [rbp - TP_DATA]
    movzx eax, byte [rdx + rcx]
    cmp al, '0'
    jb .tp_oct_done
    cmp al, '7'
    ja .tp_oct_done
    sub al, '0'
    shl r8d, 3
    movzx eax, al
    or  r8d, eax
    mov [rbp - TP_POS], rcx
    inc r9d
    jmp .tp_oct_more
.tp_oct_done:
    mov eax, r8d
    call .tp_emit_cp
    inc qword [rbp - TP_POS]
    jmp .tp_loop

;; \1..\9 is a group number -- unless three octal digits follow the
;; backslash, which is an octal escape instead.
.tp_digit:
    movzx r8d, al
    sub r8d, '0'                ; the first digit
    mov r10d, 1                 ; how many digits taken

    mov rcx, [rbp - TP_POS]
    inc rcx
    cmp rcx, [rbp - TP_LEN]
    jge .tp_dig_have
    mov rdx, [rbp - TP_DATA]
    movzx eax, byte [rdx + rcx]
    cmp al, '0'
    jb .tp_dig_have
    cmp al, '9'
    ja .tp_dig_have
    ; A second digit.  Both it and the first must be octal, and a third octal
    ; digit must follow, for this to be an octal escape rather than a group.
    movzx r9d, al
    sub r9d, '0'
    mov [rbp - TP_POS], rcx
    mov r10d, 2
    cmp r8d, 7
    ja .tp_dig_two
    cmp r9d, 7
    ja .tp_dig_two
    inc rcx
    cmp rcx, [rbp - TP_LEN]
    jge .tp_dig_two
    movzx eax, byte [rdx + rcx]
    cmp al, '0'
    jb .tp_dig_two
    cmp al, '7'
    ja .tp_dig_two
    ; Three octal digits.
    movzx eax, al
    sub eax, '0'
    mov [rbp - TP_POS], rcx
    mov ecx, r8d
    shl ecx, 6
    mov edx, r9d
    shl edx, 3
    or  ecx, edx
    or  ecx, eax
    cmp ecx, 0o377
    ja .tp_octal_overflow
    mov eax, ecx
    call .tp_emit_cp
    inc qword [rbp - TP_POS]
    jmp .tp_loop

.tp_dig_two:
    imul r8d, r8d, 10
    add r8d, r9d
.tp_dig_have:
    mov eax, r8d
    call .tp_addgroup
    inc qword [rbp - TP_POS]
    jmp .tp_loop

;; \g<name> or \g<number>
.tp_gref:
    mov rcx, [rbp - TP_POS]
    inc rcx
    cmp rcx, [rbp - TP_LEN]
    jge .tp_missing_lt
    mov rdx, [rbp - TP_DATA]
    cmp byte [rdx + rcx], '<'
    jne .tp_missing_lt
    inc rcx
    mov r9, rcx                 ; the name's first byte
    mov [rbp - TP_ERRPOS], rcx
    mov [rbp - TP_NAMEP], rcx
.tp_gref_scan:
    cmp rcx, [rbp - TP_LEN]
    jge .tp_gref_ran_out
    cmp byte [rdx + rcx], '>'
    je .tp_gref_end
    inc rcx
    jmp .tp_gref_scan
.tp_gref_ran_out:
    ; No '>' at all.  An empty name is "missing group name"; a name that
    ; started is "missing >, unterminated name".  CPython reports both at the
    ; name's own position.
    cmp rcx, r9
    je .tp_bad_name
    jmp .tp_unterminated

.tp_gref_end:
    mov [rbp - TP_POS], rcx     ; the '>' itself; the tail step passes it
    mov r10, rcx
    sub r10, r9                 ; the name's length
    mov [rbp - TP_NAMEL], r10
    test r10, r10
    jz .tp_bad_name

    ; All digits: a number, not a name.
    mov r8, r9
    xor r11d, r11d              ; the accumulated number
.tp_gref_digits:
    cmp r8, rcx
    jge .tp_gref_number
    movzx eax, byte [rdx + r8]
    cmp al, '0'
    jb .tp_gref_byname
    cmp al, '9'
    ja .tp_gref_byname
    imul r11d, r11d, 10
    movzx eax, al
    sub eax, '0'
    add r11d, eax
    inc r8
    jmp .tp_gref_digits
.tp_gref_number:
    mov eax, r11d
    call .tp_addgroup
    inc qword [rbp - TP_POS]
    jmp .tp_loop

.tp_gref_byname:
    ; A name that is not an identifier never had a chance of being a group:
    ; CPython says so rather than calling it unknown.
    ; A byte at or above 0x80 is part of a non-ASCII identifier, which Python
    ; allows: `(?P<\u00e9>a)` is a legal group name.  Only the ASCII range is
    ; classified here; anything else is left to the groupindex lookup, which
    ; is the real answer to whether the name exists.
    mov r8, [rbp - TP_NAMEP]
    add r8, [rbp - TP_DATA]
    movzx eax, byte [r8]
    cmp al, 0x80
    jb .tp_head_ascii
    cmp qword [rbp - TP_ISBYTES], 0
    jne .tp_bad_char            ; bytes template group names are ASCII-only
    jmp .tp_name_head_ok
.tp_head_ascii:
    cmp al, '_'
    je .tp_name_head_ok
    mov cl, al
    or  cl, 0x20
    cmp cl, 'a'
    jb .tp_bad_char
    cmp cl, 'z'
    ja .tp_bad_char
.tp_name_head_ok:
    mov r11d, 1
.tp_name_scan:
    cmp r11, [rbp - TP_NAMEL]
    jge .tp_name_ok
    movzx eax, byte [r8 + r11]
    cmp al, 0x80
    jb .tp_scan_ascii
    cmp qword [rbp - TP_ISBYTES], 0
    jne .tp_bad_char
    jmp .tp_name_next
.tp_scan_ascii:
    cmp al, '_'
    je .tp_name_next
    cmp al, '0'
    jb .tp_bad_char
    cmp al, '9'
    jbe .tp_name_next
    mov cl, al
    or  cl, 0x20
    cmp cl, 'a'
    jb .tp_bad_char
    cmp cl, 'z'
    ja .tp_bad_char
.tp_name_next:
    inc r11
    jmp .tp_name_scan
.tp_name_ok:

    ; Build the group name str and validate with str.isidentifier() so
    ; non-ASCII non-identifier characters (e.g. '©') raise re.error rather
    ; than IndexError.
    mov rdi, [rbp - TP_DATA]
    add rdi, r9
    mov rsi, r10
    xor edx, edx
    call sre_new_slice
    test rax, rax
    jz .tp_oom
    mov [rbp - TP_SCRATCH], rax ; save name str
    sub rsp, 16
    mov [rsp], rax
    mov rdi, rsp
    mov esi, 1
    call str_method_isidentifier
    add rsp, 16
    lea rcx, [rel bool_false]
    cmp rax, rcx
    je .tp_bad_ident
    mov rdi, rax
    call obj_decref
    mov rdi, [rbp - TP_PAT]
    mov rdi, [rdi + SRE_PatternObject.groupindex]
    test rdi, rdi
    jz .tp_unknown_name_drop
    mov rsi, [rbp - TP_SCRATCH] ; the name, ours
    push rsi
    sub rsp, 8
    call dict_get       ; err: tested at .tp_name_miss, once the name is released
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    call obj_decref             ; the name string
    add rsp, 8
    pop rax
    test rax, rax
    jz .tp_name_miss
    push rax
    sub rsp, 8
    mov rdi, rax
    call obj_as_index           ; err: tested below, after releasing dict_get ref
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_M1 .tp_raised
    call .tp_addgroup
    inc qword [rbp - TP_POS]
    jmp .tp_loop

;; --- the buffer, and the pieces it becomes --------------------------------

;; .tp_emit(al = one byte)
.tp_emit:
    mov rdx, [rbp - TP_BUF]
    mov rcx, [rbp - TP_BLEN]
    mov [rdx + rcx], al
    inc qword [rbp - TP_BLEN]
    ret

;; .tp_emit_cp(eax = a code point, 0..255) -- UTF-8, so an octal escape above
;; 127 is one character and not one byte.
.tp_emit_cp:
    cmp eax, 0x80
    jb .tp_emit
    ; In a BYTES template an escape is one raw byte, not a code point:
    ; `re.sub(b'(a)', b'\\377', b'a')` is b'\xff', where UTF-8 encoding it
    ; gave b'\xc3\xbf'.  The str template is the one that encodes.
    cmp qword [rbp - TP_ISBYTES], 0
    jne .tp_emit
    push rax
    shr eax, 6
    or  al, 0xC0
    call .tp_emit
    pop rax
    and al, 0x3F
    or  al, 0x80
    jmp .tp_emit

;; .tp_flush -- the pending literal, if any, becomes the next list element.
;; The FIRST element is always a literal, even an empty one: it is CPython's
;; template literal, whose kind is the kind the expansion joins in, and which
;; is always the expansion's item 0 -- the index a mismatch is reported at
;; counts it.
;; Reached by `call`, so rsp arrives 8 below alignment; the sub/add pair is
;; what keeps every call below it on a 16-byte boundary.
.tp_flush:
    sub rsp, 8
    cmp qword [rbp - TP_BLEN], 0
    jne .tp_flush_some
    mov rax, [rbp - TP_LIST]
    cmp qword [rax + PyListObject.ob_size], 0
    jne .tp_flush_none
.tp_flush_some:
    mov rdi, [rbp - TP_BUF]
    mov rsi, [rbp - TP_BLEN]
    mov edx, [rbp - TP_ISBYTES]
    call sre_new_slice
    test rax, rax
    jz .tp_oom
    push rax
    sub rsp, 8
    mov rdi, [rbp - TP_LIST]
    mov rsi, rax
    call list_append          ; err: a list built here is not being sorted
    add rsp, 8
    pop rdi
    call obj_decref
    mov qword [rbp - TP_BLEN], 0
.tp_flush_none:
    add rsp, 8
    ret

;; .tp_addgroup(eax = group number) -- flush the literal, then record it.
.tp_addgroup:
    cmp rax, [rbp - TP_NGROUP]
    ja .tp_bad_group
    push rax                    ; and this restores the 16-byte alignment
    call .tp_flush
    pop rax
    push rax
    V_PACK_I64 rax, rcx
    mov rsi, rax
    mov rdi, [rbp - TP_LIST]
    call list_append          ; err: a list built here is not being sorted
    pop rax
    ret

;; --- the ways it can go wrong ---------------------------------------------
;; Every one of these abandons the frame, so the buffer and the list have to
;; go first or a loop that keeps catching the error keeps leaking them.
.tp_release:
    sub rsp, 8
    mov rdi, [rbp - TP_BUF]
    test rdi, rdi
    jz .tp_release_list
    mov qword [rbp - TP_BUF], 0
    call ap_free
.tp_release_list:
    mov rdi, [rbp - TP_LIST]
    test rdi, rdi
    jz .tp_released
    mov qword [rbp - TP_LIST], 0
    call obj_decref
.tp_released:
    add rsp, 8
    ret

.tp_bad_group:
    ; rax is the group number the template asked for.
    mov [rbp - TP_SCRATCH], rax
    call .tp_release
    CSTRING rdi, "invalid group reference"
    xor esi, esi
    mov rdx, [rbp - TP_SCRATCH]
    mov ecx, 1
    mov r8, [rbp - TP_TMPL]
    mov r9, [rbp - TP_ERRPOS]
    call tp_set_error
    jmp .tp_fail

.tp_bad_ident:
    mov rdi, rax
    call obj_decref
    mov rdi, [rbp - TP_SCRATCH]
    call obj_decref
.tp_bad_char:
    call .tp_release
    CSTRING rdi, "bad character in group name"
    mov rsi, [rbp - TP_NAMEP]
    add rsi, [rbp - TP_DATA]
    mov rdx, [rbp - TP_NAMEL]
    mov ecx, 2
    mov r8, [rbp - TP_TMPL]
    mov r9, [rbp - TP_ERRPOS]
    call tp_set_error
    jmp .tp_fail

.tp_octal_overflow:
    ; Build "octal escape value \XYZ outside of range 0-0o377" on the stack.
    ; TP_ERRPOS points to the first digit (right after '\').
    sub rsp, 64
    mov rdi, rsp
    lea rsi, [rel tp_oct_pfx]
    mov ecx, 20
    rep movsb
    mov rdx, [rbp - TP_DATA]
    mov rcx, [rbp - TP_ERRPOS]
    mov al, [rdx + rcx]
    mov [rdi], al
    mov al, [rdx + rcx + 1]
    mov [rdi + 1], al
    mov al, [rdx + rcx + 2]
    mov [rdi + 2], al
    add rdi, 3
    lea rsi, [rel tp_oct_sfx]
    mov ecx, 26                 ; " outside of range 0-0o377\0"
    rep movsb
    call .tp_release
    mov rdi, rsp
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8, [rbp - TP_TMPL]
    mov r9, [rbp - TP_ERRPOS]
    dec r9                      ; position of '\'
    call tp_set_error
    add rsp, 64
    jmp .tp_fail

.tp_unknown_name_drop:
    mov rdi, [rbp - TP_SCRATCH]
    call obj_decref
.tp_unknown_name:
    ; The one CPython leaves as an IndexError, and the one with no position.
    call .tp_release
    CSTRING rdi, "unknown group name"
    mov rsi, [rbp - TP_NAMEP]
    add rsi, [rbp - TP_DATA]
    mov rdx, [rbp - TP_NAMEL]
    mov ecx, 2
    xor r8d, r8d                ; no template: an IndexError, as CPython has it
    xor r9d, r9d
    call tp_set_error
    jmp .tp_fail

.tp_bad_name:
    call .tp_release
    CSTRING rdi, "missing group name"
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8, [rbp - TP_TMPL]
    mov r9, [rbp - TP_ERRPOS]
    call tp_set_error
    jmp .tp_fail

.tp_missing_lt:
    call .tp_release
    CSTRING rdi, "missing <"
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8, [rbp - TP_TMPL]
    mov r9, [rbp - TP_ERRPOS]
    inc r9                      ; just past the 'g'
    call tp_set_error
    jmp .tp_fail

.tp_unterminated:
    call .tp_release
    CSTRING rdi, "missing >, unterminated name"
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8, [rbp - TP_TMPL]
    mov r9, [rbp - TP_ERRPOS]
    call tp_set_error
    jmp .tp_fail

.tp_trailing:
    ; rcx is one past the trailing backslash, which is what the message points
    ; at; .tp_release does not preserve it.
    dec rcx
    mov [rbp - TP_SCRATCH], rcx
    call .tp_release
    CSTRING rdi, "bad escape (end of pattern)"
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8, [rbp - TP_TMPL]
    mov r9, [rbp - TP_SCRATCH]
    call tp_set_error
    jmp .tp_fail

.tp_bad_escape:
    ; al is the escape character; the position is the backslash before it.
    movzx eax, al
    mov [rbp - TP_SCRATCH], rax
    call .tp_release
    CSTRING rdi, "bad escape"
    xor esi, esi
    mov rdx, [rbp - TP_SCRATCH]
    mov ecx, 3
    mov r8, [rbp - TP_TMPL]
    mov r9, [rbp - TP_ERRPOS]
    dec r9
    call tp_set_error
    jmp .tp_fail
.tp_oom:
    call .tp_release
    SET_EXC exc_MemoryError_type, "out of memory"
.tp_fail:                       ; the buffer and the list are released
    cmp qword [rbp - TP_VIEW + Py_buffer.obj], 0
    je .tp_fail_ret
    lea rdi, [rbp - TP_VIEW]
    call PyBuffer_Release
.tp_fail_ret:
    RET_NULL
    leave
    ret
.tp_raised:
    call .tp_release
    jmp .tp_fail
.tp_name_miss:                  ; no such group, or groupindex could not be searched
    cmp qword [gs:ThreadState.current_exception], 0
    je .tp_unknown_name
    jmp .tp_raised
END_FUNC sre_template_parse


;; ============================================================================
;; sre_template_expand(rdi = a parsed template, rsi = a match) -> rax = str
;; Fails: 0
;;
;; A group that did not match contributes nothing, as in expand_template.
;; The pieces are joined in the TEMPLATE's kind -- that of its element 0,
;; always a literal -- which is CPython's: a str template over a bytes match
;; fails in the join, "sequence item 1: expected str instance, bytes found",
;; at the first group that matched, and comes back a str when none did.
;; ============================================================================
TE_TMPL   equ 8
TE_MATCH  equ 16
TE_OUT    equ 24
TE_SEP    equ 32
TE_IDX    equ 40
TE_ISBYTES equ 48           ; the template's kind: the join takes it
TE_FRAME  equ 64            ; + 0 pushes = 64

DEF_FUNC sre_template_expand, TE_FRAME
    mov [rbp - TE_TMPL], rdi
    mov [rbp - TE_MATCH], rsi
    mov qword [rbp - TE_OUT], 0
    mov qword [rbp - TE_SEP], 0
    ; The join's kind is the template's: its element 0 is always a literal.
    xor eax, eax
    mov rcx, [rdi + PyListObject.ob_item]
    mov rcx, [rcx]
    mov rcx, [rcx + PyObject.ob_type]
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    sete al
    mov [rbp - TE_ISBYTES], rax

    xor edi, edi
    call list_new
    test rax, rax
    jz .te_oom
    mov [rbp - TE_OUT], rax

    mov qword [rbp - TE_IDX], 0
.te_loop:
    mov rdi, [rbp - TE_TMPL]
    mov rcx, [rbp - TE_IDX]
    cmp rcx, [rdi + PyListObject.ob_size]
    jge .te_join
    mov rdx, [rdi + PyListObject.ob_item]
    mov rax, [rdx + rcx*8]

    ; A str is a literal; anything else is the int naming a group.
    V_TEST_PTR rax, rcx
    ja .te_group
    ; A literal piece is a str -- or a bytes, for a bytes template.  Testing
    ; only for str sent every bytes literal down the group branch, where it
    ; was read as an index.
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    je .te_literal
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    jne .te_group
.te_literal:

    mov rdi, [rbp - TE_OUT]
    mov rsi, rax
    call list_append            ; takes its own reference -- err: a list built here is not being sorted
    jmp .te_next

.te_group:
    mov rdi, rax
    call obj_as_index           ; boxed whenever INT_STRESS=1 is on
    ERR_M1 .te_fail
    mov rsi, rax
    mov rdi, [rbp - TE_MATCH]
    call sre_match_get_group_str
    ERR_NULL .te_fail
    ; None is an ordinary singleton and so arrives with heap ptr like any other
    ; pointer -- the tag says nothing about which object it is.
    LOAD_NONE rcx
    cmp rax, rcx
    jne .te_group_have
    mov rdi, rax
    call obj_decref             ; the reference get_group_str just took
    ; Unmatched: no piece at all, so the join's item numbers stay CPython's.
    jmp .te_next
.te_group_have:
    mov [rbp - TE_SEP], rax     ; borrow the slot: it is free until the join
    mov rdi, [rbp - TE_OUT]
    mov rsi, rax
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - TE_SEP]
    call obj_decref
    mov qword [rbp - TE_SEP], 0

.te_next:
    inc qword [rbp - TE_IDX]
    jmp .te_loop

.te_join:
    ; "".join(pieces) -- or b"".join, for a bytes pattern.
    lea rdi, [rel te_nothing]
    xor esi, esi
    mov edx, [rbp - TE_ISBYTES]
    call sre_new_slice
    test rax, rax
    jz .te_oom
    mov [rbp - TE_SEP], rax

    sub rsp, 16
    mov [rsp], rax
    mov rax, [rbp - TE_OUT]
    mov [rsp + 8], rax
    mov rdi, rsp
    mov esi, 2
    cmp qword [rbp - TE_ISBYTES], 0
    jne .te_join_bytes
    call str_method_join
    ERR_NULL .te_fail
    jmp .te_joined
.te_join_bytes:
    extern bytes_method_join
    call bytes_method_join
    ERR_NULL .te_fail
.te_joined:
    add rsp, 16
    mov [rbp - TE_IDX], rax

    mov rdi, [rbp - TE_SEP]
    call obj_decref
    mov rdi, [rbp - TE_OUT]
    call obj_decref
    mov rax, [rbp - TE_IDX]
    leave
    ret

.te_oom:
    SET_EXC exc_MemoryError_type, "out of memory"
.te_fail:
    ; The exception is pending; the pieces gathered so far and the separator
    ; are this frame's.
    mov rdi, [rbp - TE_OUT]
    test rdi, rdi
    jz .te_fail_sep
    call obj_decref
.te_fail_sep:
    mov rdi, [rbp - TE_SEP]
    test rdi, rdi
    jz .te_fail_out
    call obj_decref
.te_fail_out:
    RET_NULL
    leave
    ret

section .rodata
tpe_hex_digits: db "0123456789abcdef"
te_nothing: db 0
tp_oct_pfx: db "octal escape value \"
tp_oct_sfx: db " outside of range 0-0o377", 0
section .text
END_FUNC sre_template_expand

;; ============================================================================
;; sp_parse_spe(rdi = user_args, rsi = user_nargs, rdx = &out_pos,
;;              rcx = &out_endpos) -> rax = string Value (or 0 on error)
;;
;; Parses (string, pos=0, endpos=sys.maxsize) positionally or by keyword for
;; Pattern.{match,search,fullmatch,findall,finditer,scanner}.
;; Fails: 0
;; ============================================================================
SPE_ARGS   equ 8
SPE_NPOS   equ 16
SPE_OUTP   equ 24
SPE_OUTE   equ 32
SPE_STR    equ 40
SPE_POS    equ 48
SPE_END    equ 56
SPE_HAVE   equ 64
SPE_I      equ 72
SPE_FRAME  equ 80           ; + 2 pushes (rbx, r12) = 96, 16-aligned
global sp_parse_spe
DEF_FUNC sp_parse_spe, SPE_FRAME
    push rbx
    push r12
    mov [rbp - SPE_ARGS], rdi
    mov [rbp - SPE_NPOS], rsi
    mov [rbp - SPE_OUTP], rdx
    mov [rbp - SPE_OUTE], rcx
    mov qword [rbp - SPE_HAVE], 0

    mov r12, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test r12, r12
    jz .spe_pos
    mov rax, [r12 + PyTupleObject.ob_size]
    sub [rbp - SPE_NPOS], rax

.spe_pos:
    mov rax, [rbp - SPE_NPOS]
    cmp rax, 3
    ja .spe_toomany
    mov rbx, [rbp - SPE_ARGS]
    test rax, rax
    jz .spe_kw
    mov rcx, [rbx]
    mov [rbp - SPE_STR], rcx
    or qword [rbp - SPE_HAVE], 1
    cmp rax, 2
    jb .spe_kw
    mov rcx, [rbx + 8]
    mov [rbp - SPE_POS], rcx
    or qword [rbp - SPE_HAVE], 2
    cmp rax, 3
    jb .spe_kw
    mov rcx, [rbx + 16]
    mov [rbp - SPE_END], rcx
    or qword [rbp - SPE_HAVE], 4

.spe_kw:
    test r12, r12
    jz .spe_finish
    mov qword [rbp - SPE_I], 0
.spe_kw_loop:
    mov rcx, [rbp - SPE_I]
    cmp rcx, [r12 + PyTupleObject.ob_size]
    jae .spe_finish
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "string"
    call ap_strcmp
    mov rcx, [rbp - SPE_I]
    test eax, eax
    jz .spe_kw_str
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "pos"
    call ap_strcmp
    mov rcx, [rbp - SPE_I]
    test eax, eax
    jz .spe_kw_pos
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "endpos"
    call ap_strcmp
    mov rcx, [rbp - SPE_I]
    test eax, eax
    jnz .spe_badkw
    test qword [rbp - SPE_HAVE], 4
    jnz .spe_dup
    mov rdx, [rbp - SPE_NPOS]
    add rdx, rcx
    mov rbx, [rbp - SPE_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - SPE_END], rax
    or qword [rbp - SPE_HAVE], 4
    jmp .spe_kw_next
.spe_kw_str:
    test qword [rbp - SPE_HAVE], 1
    jnz .spe_dup
    mov rdx, [rbp - SPE_NPOS]
    add rdx, rcx
    mov rbx, [rbp - SPE_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - SPE_STR], rax
    or qword [rbp - SPE_HAVE], 1
    jmp .spe_kw_next
.spe_kw_pos:
    test qword [rbp - SPE_HAVE], 2
    jnz .spe_dup
    mov rdx, [rbp - SPE_NPOS]
    add rdx, rcx
    mov rbx, [rbp - SPE_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - SPE_POS], rax
    or qword [rbp - SPE_HAVE], 2
.spe_kw_next:
    inc qword [rbp - SPE_I]
    jmp .spe_kw_loop

.spe_finish:
    test qword [rbp - SPE_HAVE], 1
    jz .spe_missing
    xor eax, eax
    test qword [rbp - SPE_HAVE], 2
    jz .spe_store_pos
    mov rdi, [rbp - SPE_POS]
    call sp_arg_i64
    ERR_M1 .spe_fail
.spe_store_pos:
    mov rdx, [rbp - SPE_OUTP]
    mov [rdx], rax
    mov rax, 0x7fffffffffffffff
    test qword [rbp - SPE_HAVE], 4
    jz .spe_store_end
    mov rdi, [rbp - SPE_END]
    call sp_arg_i64
    ERR_M1 .spe_fail
.spe_store_end:
    mov rdx, [rbp - SPE_OUTE]
    mov [rdx], rax
    mov rax, [rbp - SPE_STR]
    pop r12
    pop rbx
    leave
    ret
.spe_toomany:
    FAIL exc_TypeError_type, "takes at most 3 arguments", .spe_fail
.spe_missing:
    FAIL exc_TypeError_type, "missing required argument 'string'", .spe_fail
.spe_badkw:
    FAIL exc_TypeError_type, "got an unexpected keyword argument", .spe_fail
.spe_dup:
    FAIL exc_TypeError_type, "got multiple values for argument", .spe_fail
.spe_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC sp_parse_spe

;; ============================================================================
;; sp_parse_split(rdi = user_args, rsi = user_nargs, rdx = &out_maxsplit)
;;   -> rax = string Value (or 0 on error)
;; Fails: 0
;; ============================================================================
SPS_ARGS   equ 8
SPS_NPOS   equ 16
SPS_OUTM   equ 24
SPS_STR    equ 32
SPS_MAX    equ 40
SPS_HAVE   equ 48
SPS_I      equ 56
SPS_FRAME  equ 64           ; + 2 pushes = 80, 16-aligned
global sp_parse_split
DEF_FUNC sp_parse_split, SPS_FRAME
    push rbx
    push r12
    mov [rbp - SPS_ARGS], rdi
    mov [rbp - SPS_NPOS], rsi
    mov [rbp - SPS_OUTM], rdx
    mov qword [rbp - SPS_HAVE], 0

    mov r12, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test r12, r12
    jz .sps_pos
    mov rax, [r12 + PyTupleObject.ob_size]
    sub [rbp - SPS_NPOS], rax

.sps_pos:
    mov rax, [rbp - SPS_NPOS]
    cmp rax, 2
    ja .sps_toomany
    mov rbx, [rbp - SPS_ARGS]
    test rax, rax
    jz .sps_kw
    mov rcx, [rbx]
    mov [rbp - SPS_STR], rcx
    or qword [rbp - SPS_HAVE], 1
    cmp rax, 2
    jb .sps_kw
    mov rcx, [rbx + 8]
    mov [rbp - SPS_MAX], rcx
    or qword [rbp - SPS_HAVE], 2

.sps_kw:
    test r12, r12
    jz .sps_finish
    mov qword [rbp - SPS_I], 0
.sps_kw_loop:
    mov rcx, [rbp - SPS_I]
    cmp rcx, [r12 + PyTupleObject.ob_size]
    jae .sps_finish
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "string"
    call ap_strcmp
    mov rcx, [rbp - SPS_I]
    test eax, eax
    jz .sps_kw_str
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "maxsplit"
    call ap_strcmp
    mov rcx, [rbp - SPS_I]
    test eax, eax
    jnz .sps_badkw
    test qword [rbp - SPS_HAVE], 2
    jnz .sps_dup
    mov rdx, [rbp - SPS_NPOS]
    add rdx, rcx
    mov rbx, [rbp - SPS_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - SPS_MAX], rax
    or qword [rbp - SPS_HAVE], 2
    jmp .sps_kw_next
.sps_kw_str:
    test qword [rbp - SPS_HAVE], 1
    jnz .sps_dup
    mov rdx, [rbp - SPS_NPOS]
    add rdx, rcx
    mov rbx, [rbp - SPS_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - SPS_STR], rax
    or qword [rbp - SPS_HAVE], 1
.sps_kw_next:
    inc qword [rbp - SPS_I]
    jmp .sps_kw_loop

.sps_finish:
    test qword [rbp - SPS_HAVE], 1
    jz .sps_missing
    xor eax, eax
    test qword [rbp - SPS_HAVE], 2
    jz .sps_store_max
    mov rdi, [rbp - SPS_MAX]
    call sp_arg_i64
    ERR_M1 .sps_fail
.sps_store_max:
    mov rdx, [rbp - SPS_OUTM]
    mov [rdx], rax
    mov rax, [rbp - SPS_STR]
    pop r12
    pop rbx
    leave
    ret
.sps_toomany:
    FAIL exc_TypeError_type, "split() takes at most 2 arguments", .sps_fail
.sps_missing:
    FAIL exc_TypeError_type, "split() missing required argument 'string'", .sps_fail
.sps_badkw:
    FAIL exc_TypeError_type, "split() got an unexpected keyword argument", .sps_fail
.sps_dup:
    FAIL exc_TypeError_type, "split() got multiple values for argument", .sps_fail
.sps_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC sp_parse_split

;; ============================================================================
;; sp_parse_sub(rdi = user_args, rsi = user_nargs, rdx = &out_string,
;;              rcx = &out_count) -> rax = repl Value (or 0 on error)
;; Fails: 0
;; ============================================================================
SPB_ARGS   equ 8
SPB_NPOS   equ 16
SPB_OUTS   equ 24
SPB_OUTC   equ 32
SPB_REPL   equ 40
SPB_STR    equ 48
SPB_CNT    equ 56
SPB_HAVE   equ 64
SPB_I      equ 72
SPB_FRAME  equ 80           ; + 2 pushes = 96, 16-aligned
global sp_parse_sub
DEF_FUNC sp_parse_sub, SPB_FRAME
    push rbx
    push r12
    mov [rbp - SPB_ARGS], rdi
    mov [rbp - SPB_NPOS], rsi
    mov [rbp - SPB_OUTS], rdx
    mov [rbp - SPB_OUTC], rcx
    mov qword [rbp - SPB_HAVE], 0

    mov r12, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test r12, r12
    jz .spb_pos
    mov rax, [r12 + PyTupleObject.ob_size]
    sub [rbp - SPB_NPOS], rax

.spb_pos:
    mov rax, [rbp - SPB_NPOS]
    cmp rax, 3
    ja .spb_toomany
    mov rbx, [rbp - SPB_ARGS]
    test rax, rax
    jz .spb_kw
    mov rcx, [rbx]
    mov [rbp - SPB_REPL], rcx
    or qword [rbp - SPB_HAVE], 1
    cmp rax, 2
    jb .spb_kw
    mov rcx, [rbx + 8]
    mov [rbp - SPB_STR], rcx
    or qword [rbp - SPB_HAVE], 2
    cmp rax, 3
    jb .spb_kw
    mov rcx, [rbx + 16]
    mov [rbp - SPB_CNT], rcx
    or qword [rbp - SPB_HAVE], 4

.spb_kw:
    test r12, r12
    jz .spb_finish
    mov qword [rbp - SPB_I], 0
.spb_kw_loop:
    mov rcx, [rbp - SPB_I]
    cmp rcx, [r12 + PyTupleObject.ob_size]
    jae .spb_finish
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "repl"
    call ap_strcmp
    mov rcx, [rbp - SPB_I]
    test eax, eax
    jz .spb_kw_repl
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "string"
    call ap_strcmp
    mov rcx, [rbp - SPB_I]
    test eax, eax
    jz .spb_kw_str
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "count"
    call ap_strcmp
    mov rcx, [rbp - SPB_I]
    test eax, eax
    jnz .spb_badkw
    test qword [rbp - SPB_HAVE], 4
    jnz .spb_dup
    mov rdx, [rbp - SPB_NPOS]
    add rdx, rcx
    mov rbx, [rbp - SPB_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - SPB_CNT], rax
    or qword [rbp - SPB_HAVE], 4
    jmp .spb_kw_next
.spb_kw_repl:
    test qword [rbp - SPB_HAVE], 1
    jnz .spb_dup
    mov rdx, [rbp - SPB_NPOS]
    add rdx, rcx
    mov rbx, [rbp - SPB_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - SPB_REPL], rax
    or qword [rbp - SPB_HAVE], 1
    jmp .spb_kw_next
.spb_kw_str:
    test qword [rbp - SPB_HAVE], 2
    jnz .spb_dup
    mov rdx, [rbp - SPB_NPOS]
    add rdx, rcx
    mov rbx, [rbp - SPB_ARGS]
    mov rax, [rbx + rdx*8]
    mov [rbp - SPB_STR], rax
    or qword [rbp - SPB_HAVE], 2
.spb_kw_next:
    inc qword [rbp - SPB_I]
    jmp .spb_kw_loop

.spb_finish:
    test qword [rbp - SPB_HAVE], 1
    jz .spb_missing
    test qword [rbp - SPB_HAVE], 2
    jz .spb_missing
    xor eax, eax
    test qword [rbp - SPB_HAVE], 4
    jz .spb_store_cnt
    mov rdi, [rbp - SPB_CNT]
    call sp_arg_i64
    ERR_M1 .spb_fail
.spb_store_cnt:
    mov rdx, [rbp - SPB_OUTC]
    mov [rdx], rax
    mov rax, [rbp - SPB_STR]
    mov rdx, [rbp - SPB_OUTS]
    mov [rdx], rax
    mov rax, [rbp - SPB_REPL]
    pop r12
    pop rbx
    leave
    ret
.spb_toomany:
    FAIL exc_TypeError_type, "sub() takes at most 3 arguments", .spb_fail
.spb_missing:
    FAIL exc_TypeError_type, "sub() missing required argument", .spb_fail
.spb_badkw:
    FAIL exc_TypeError_type, "sub() got an unexpected keyword argument", .spb_fail
.spb_dup:
    FAIL exc_TypeError_type, "sub() got multiple values for argument", .spb_fail
.spb_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC sp_parse_sub
