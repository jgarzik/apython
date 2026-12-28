; parse_str.asm - string literals, for the source parser
;
; A string literal is where the tokenizer stops and the parser starts doing
; character work: the escapes, the \N{...} names, the UTF-8 the escapes emit,
; the implicit concatenation of adjacent literals, and the decision that a run
; of them contains an f-string.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_end_at
extern ast_make
extern ast_mark
extern ast_obj
extern ast_push
extern buf_free
extern buf_init
extern buf_push_u8
extern bytes_from_data
extern comp_error_span
extern comp_intern
extern comp_msg_cstr
extern comp_msg_i64
extern comp_msg_start
extern exc_SyntaxError_type
extern exc_UnicodeDecodeError_type
extern par_advance
extern par_finish_list
extern par_fstring_pieces
extern par_kind
extern par_peek
extern par_syntax_error
extern uniname_lookup

section .text

;; ============================================================================
;; par_utf8_emit(Buf *b, uint32_t cp) -> void
;; Append one code point as UTF-8.  \x, \u, \U and \N all funnel through here,
;; so a string literal's bytes and its code-point count agree by construction.
;; ============================================================================
DEF_FUNC_LOCAL par_utf8_emit, 16
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    cmp r12, 0x80
    jb .one
    cmp r12, 0x800
    jb .two
    cmp r12, 0x10000
    jb .three

    mov rsi, r12
    shr rsi, 18
    or esi, 0xf0
    mov rdi, rbx
    call buf_push_u8
    mov rsi, r12
    shr rsi, 12
    and esi, 0x3f
    or esi, 0x80
    mov rdi, rbx
    call buf_push_u8
    jmp .tail2
.three:
    mov rsi, r12
    shr rsi, 12
    or esi, 0xe0
    mov rdi, rbx
    call buf_push_u8
.tail2:
    mov rsi, r12
    shr rsi, 6
    and esi, 0x3f
    or esi, 0x80
    mov rdi, rbx
    call buf_push_u8
    jmp .tail1
.two:
    mov rsi, r12
    shr rsi, 6
    or esi, 0xc0
    mov rdi, rbx
    call buf_push_u8
.tail1:
    mov rsi, r12
    and esi, 0x3f
    or esi, 0x80
    mov rdi, rbx
    call buf_push_u8
    jmp .done
.one:
    mov rdi, rbx
    mov rsi, r12
    call buf_push_u8
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_utf8_emit

;; ============================================================================
;; par_hexval(int ch) -> eax = 0..15, or -1
;; ============================================================================
DEF_FUNC_BARE_LOCAL par_hexval
    mov eax, edi
    sub eax, '0'
    cmp eax, 9
    jbe .done
    mov eax, edi
    or eax, 0x20
    sub eax, 'a'
    cmp eax, 5
    ja .bad
    add eax, 10
.done:
    ret
.bad:
    mov eax, -1
    ret
END_FUNC par_hexval

;; ============================================================================
;; par_escape_one(Comp *c, Buf *out, const char *p, const char *end, int bytes,
;;                 const char *content) -> rax = the position just past the
;;                 escape, or 0 on error
;;
;; `p` points at the character AFTER the backslash.  Factored out of
;; par_string_body so that the literal parts of an f-string get the same
;; escapes: they had a private decoder that knew only \n, \t and \r, so
;; f"\x41" printed "x41" while "\x41" printed "A".
;; ============================================================================
PSE_COMP  equ 8
PSE_OUT   equ 16
PSE_P     equ 24
PSE_END   equ 32
PSE_BYTES equ 40
PSE_ACC   equ 48
PSE_CONT  equ 56          ; where the literal's content starts, for the message
PSE_ESC   equ 64          ; and where THIS escape's backslash is
PSE_WANT  equ 72          ; how many hex digits it wanted, for the message
PSE_FRAME equ 88          ; + 3 pushes = 112, 16-aligned
DEF_FUNC par_escape_one, PSE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - PSE_COMP], rdi
    mov [rbp - PSE_OUT], rsi
    mov [rbp - PSE_CONT], r9
    lea rax, [rdx - 1]                  ; the backslash itself
    mov [rbp - PSE_ESC], rax
    mov qword [rbp - PSE_WANT], 2
    mov [rbp - PSE_P], rdx
    mov [rbp - PSE_END], rcx
    mov [rbp - PSE_BYTES], r8

    mov r12, [rbp - PSE_P]
    cmp r12, [rbp - PSE_END]
    jae .pe_bad
    movzx eax, byte [r12]
    inc qword [rbp - PSE_P]

    cmp al, 10                          ; a backslash-newline vanishes
    je .pe_done
    cmp al, 'n'
    je .e_nl
    cmp al, 't'
    je .e_tab
    cmp al, 'r'
    je .e_cr
    cmp al, 92
    je .e_literal
    cmp al, 39
    je .e_literal
    cmp al, 34
    je .e_literal
    cmp al, '0'
    jb .e_unknown
    cmp al, '7'
    jbe .e_octal
    cmp al, 'a'
    je .e_bell
    cmp al, 'b'
    je .e_bs
    cmp al, 'f'
    je .e_ff
    cmp al, 'v'
    je .e_vt
    cmp al, 'x'
    je .e_hex2
    cmp al, 'u'
    je .e_hex4
    cmp al, 'U'
    je .e_hex8
    cmp al, 'N'
    je .e_named
.e_unknown:
    ; An unrecognised ASCII escape keeps the backslash and records at most one
    ; SyntaxWarning per string literal (matching CPython's warn_invalid_escape).
    push rax
    sub rsp, 8
    test al, 0x80
    jnz .e_unknown_nowarn
    cmp dword [rbx + Comp.str_warned], 0
    jne .e_unknown_nowarn
    mov dword [rbx + Comp.str_warned], 1
    ; Format "invalid escape sequence '\X'" into comp_msg_start buffer.
    push rax
    sub rsp, 8
    call comp_msg_start
    mov rdi, rax
    push rax
    sub rsp, 8
    CSTRING rsi, "invalid escape sequence '\"
    call comp_msg_cstr
    mov rcx, [rsp + 24]                 ; the escaped byte
    mov byte [rax], cl
    mov byte [rax + 1], 0x27            ; closing quote
    mov byte [rax + 2], 0
    add rsp, 8
    pop rsi                             ; message start
    add rsp, 16
    mov eax, [rbx + Comp.tok_idx]
    mov rdx, [rbx + Comp.tokens + Buf.data]
    imul rax, rax, Token_size
    add rdx, rax                        ; rdx = Token*
    mov r8d, [rdx + Token.lineno]
    mov ecx, [rdx + Token.col]
    mov r9d, [rdx + Token.len]
    add r9d, ecx                        ; end_col (single-line)
    push rdx
    sub rsp, 8
    mov rdi, rbx
    mov edx, r8d                        ; lineno
    extern comp_warn_span
    call comp_warn_span
    add rsp, 8
    pop rdx
.e_unknown_nowarn:
    mov rdi, [rbp - PSE_OUT]
    mov esi, 92
    call buf_push_u8
    add rsp, 8
    pop rax
.e_literal:
    mov rdi, [rbp - PSE_OUT]
    mov esi, eax
    call buf_push_u8
    jmp .pe_done
.e_nl:   mov eax, 10
         jmp .e_literal
.e_tab:  mov eax, 9
         jmp .e_literal
.e_cr:   mov eax, 13
         jmp .e_literal
.e_bell: mov eax, 7
         jmp .e_literal
.e_bs:   mov eax, 8
         jmp .e_literal
.e_ff:   mov eax, 12
         jmp .e_literal
.e_vt:   mov eax, 11
         jmp .e_literal

.e_octal:
    ; Up to three octal digits, counting the one already consumed.
    sub eax, '0'
    mov [rbp - PSE_ACC], rax
    mov ecx, 2
.oct_loop:
    mov r12, [rbp - PSE_P]
    cmp r12, [rbp - PSE_END]
    jae .oct_done
    movzx eax, byte [r12]
    cmp al, '0'
    jb .oct_done
    cmp al, '7'
    ja .oct_done
    sub eax, '0'
    mov rdx, [rbp - PSE_ACC]
    shl rdx, 3
    or rdx, rax
    mov [rbp - PSE_ACC], rdx
    inc qword [rbp - PSE_P]
    dec ecx
    jnz .oct_loop
.oct_done:
    ; Octal escape > 0o377 (255) emits a SyntaxWarning in Python 3.12 (at most
    ; one escape warning per literal).
    cmp qword [rbp - PSE_ACC], 255
    jbe .oct_emit
    cmp dword [rbx + Comp.str_warned], 0
    jne .oct_emit
    mov dword [rbx + Comp.str_warned], 1
    call comp_msg_start
    push rax
    push rax                            ; 16-byte aligned
    mov rdi, rax
    CSTRING rsi, "invalid octal escape sequence '\"
    call comp_msg_cstr
    mov r12, [rbp - PSE_ESC]
    inc r12                             ; first octal digit
.oct_wcopy:
    cmp r12, [rbp - PSE_P]
    jae .oct_wend
    mov cl, [r12]
    mov [rax], cl
    inc rax
    inc r12
    jmp .oct_wcopy
.oct_wend:
    mov byte [rax], 0x27                ; closing quote
    mov byte [rax + 1], 0
    pop rsi
    pop rdx
    mov eax, [rbx + Comp.tok_idx]
    mov rdx, [rbx + Comp.tokens + Buf.data]
    imul rax, rax, Token_size
    add rdx, rax                        ; rdx = Token*
    mov r8d, [rdx + Token.lineno]
    mov ecx, [rdx + Token.col]
    mov r9d, [rdx + Token.len]
    add r9d, ecx                        ; end_col (single-line)
    push rdx
    sub rsp, 8
    mov rdi, rbx
    mov edx, r8d                        ; lineno
    call comp_warn_span
    add rsp, 8
    pop rdx
.oct_emit:
    mov rdi, [rbp - PSE_OUT]
    mov rsi, [rbp - PSE_ACC]
    cmp qword [rbp - PSE_BYTES], 0
    jne .raw_byte
    call par_utf8_emit
    jmp .pe_done
.raw_byte:
    and esi, 0xff
    call buf_push_u8
    jmp .pe_done

.e_named:
    ; \N{NAME}.  In a bytes literal it is not an escape at all -- CPython
    ; leaves the backslash in place with a warning -- so only str takes it.
    cmp qword [rbp - PSE_BYTES], 0
    jne .e_unknown
    mov r12, [rbp - PSE_P]
    cmp r12, [rbp - PSE_END]
    jae .named_malformed
    cmp byte [r12], '{'
    jne .named_malformed
    inc r12
    mov r13, r12                        ; where the name starts
.named_scan:
    cmp r12, [rbp - PSE_END]
    jae .named_malformed
    cmp byte [r12], '}'
    je .named_close
    inc r12
    jmp .named_scan
.named_close:
    ; If sys.modules['unicodedata'] is explicitly None (blocked import), match
    ; CPython's compile-time SyntaxError instead of resolving from the static table.
    extern sys_modules_dict
    mov rax, [rel sys_modules_dict]
    test rax, rax
    jz .named_do_lookup
    push r12
    push r13
    CSTRING rdi, "unicodedata"
    extern str_from_cstr_heap
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rel sys_modules_dict]
    mov rsi, r12
    extern dict_get
    call dict_get               ; err: cleared below if key __eq__ raised
    mov r13, rax
    mov rdi, r12
    extern obj_decref
    call obj_decref
    mov rax, r13
    pop r13
    pop r12
    test rax, rax
    jz .named_chk_exc
    LOAD_NONE rcx
    cmp rax, rcx
    push r12
    push rax
    mov rdi, rax
    DECREF_V rdi, rcx
    pop rax
    pop r12
    LOAD_NONE rcx
    cmp rax, rcx
    je .named_no_mod
    jmp .named_do_lookup
.named_chk_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .named_do_lookup
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .named_no_mod
.named_do_lookup:
    mov rdi, r13
    mov rsi, r12
    sub rsi, r13
    jz .named_malformed                 ; "\N{}", and the '}' is not part of it
    inc r12
    mov [rbp - PSE_P], r12
    call uniname_lookup
    cmp rax, -1
    je .named_unknown
    mov rsi, rax
    mov rdi, [rbp - PSE_OUT]
    call par_utf8_emit
    jmp .pe_done
.named_no_mod:
    inc r12
    mov [rbp - PSE_P], r12
    mov rdi, rbx
    mov rsi, [rbp - PSE_CONT]
    mov rdx, [rbp - PSE_ESC]
    mov rcx, r12
    sub rcx, rdx
    CSTRING r8, "\N escapes not supported (can't load unicodedata module)"
    mov r9d, 2
    call par_escape_error
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.named_unknown:
    ; r12 is one past the closing brace; the escape began two bytes before
    ; the `N`, which is what PSE_P pointed at on the way in.
    mov rdi, rbx
    mov rsi, [rbp - PSE_CONT]
    mov rdx, [rbp - PSE_ESC]
    mov rcx, r12
    sub rcx, rdx                        ; the escape's length
    CSTRING r8, "unknown Unicode character name"
    mov r9, [rbp - PSE_BYTES]
    call par_escape_error
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.named_malformed:
    mov rdi, rbx
    mov rsi, [rbp - PSE_CONT]
    mov rdx, [rbp - PSE_ESC]
    mov rcx, r12
    sub rcx, rdx
    CSTRING r8, "malformed \N character escape"
    mov r9, [rbp - PSE_BYTES]
    call par_escape_error
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret

.e_hex2:
    mov r13d, 2
    jmp .hex_common
.e_hex4:
    cmp qword [rbp - PSE_BYTES], 0
    je .e_hex4_str
    mov eax, 'u'
    jmp .e_unknown
.e_hex4_str:
    mov r13d, 4
    jmp .hex_common
.e_hex8:
    cmp qword [rbp - PSE_BYTES], 0
    je .e_hex8_str
    mov eax, 'U'
    jmp .e_unknown
.e_hex8_str:
    mov r13d, 8
.hex_common:
    mov [rbp - PSE_WANT], r13
    mov qword [rbp - PSE_ACC], 0
.hex_loop:
    test r13d, r13d
    jz .hex_done
    mov r12, [rbp - PSE_P]
    cmp r12, [rbp - PSE_END]
    jae .pe_bad
    movzx edi, byte [r12]
    call par_hexval
    cmp eax, -1
    je .pe_bad
    mov rdx, [rbp - PSE_ACC]
    shl rdx, 4
    or rdx, rax
    mov [rbp - PSE_ACC], rdx
    inc qword [rbp - PSE_P]
    dec r13d
    jmp .hex_loop
.hex_done:
    mov rsi, [rbp - PSE_ACC]
    cmp qword [rbp - PSE_BYTES], 0
    jne .hex_byte
    cmp rsi, 0x10FFFF
    ja .pe_illegal_cp
    mov rdi, [rbp - PSE_OUT]
    call par_utf8_emit
    jmp .pe_done
.pe_illegal_cp:
    mov rdi, rbx
    mov rsi, [rbp - PSE_CONT]
    mov rdx, [rbp - PSE_ESC]
    mov rcx, [rbp - PSE_P]
    sub rcx, rdx
    CSTRING r8, "illegal Unicode character"
    xor r9d, r9d
    call par_escape_error
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.hex_byte:
    mov rdi, [rbp - PSE_OUT]
    and esi, 0xff
    call buf_push_u8

.pe_done:
    mov rax, [rbp - PSE_P]
    pop r13
    pop r12
    pop rbx
    leave
    ret
.pe_bad:
    ; CPython's wording is the codec's, wrapped, and it names the escape it
    ; could not finish: \x wants two hex digits, \u four, \U eight.  The
    ; span it reports is the escape as WRITTEN -- the backslash, the letter
    ; and whatever digits were there -- which PSE_P has already walked to.
    mov rdi, rbx
    mov rsi, [rbp - PSE_CONT]
    mov rdx, [rbp - PSE_ESC]
    mov rcx, [rbp - PSE_P]
    sub rcx, rdx
    CSTRING r8, "truncated \xXX escape"
    cmp qword [rbp - PSE_WANT], 4
    jne .pe_bad_not_u
    CSTRING r8, "truncated \uXXXX escape"
.pe_bad_not_u:
    cmp qword [rbp - PSE_WANT], 8
    jne .pe_bad_have_why
    CSTRING r8, "truncated \UXXXXXXXX escape"
.pe_bad_have_why:
    mov r9, [rbp - PSE_BYTES]
    call par_escape_error
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_escape_one

;; ============================================================================
;; par_check_utf8(Comp *c, Token *t, const char *start, const char *end)
;;   -> eax = 1, what a string token has between its quotes is UTF-8, or 0 with
;;      the error recorded
;; ============================================================================
PCU_TOK   equ 8
PCU_START equ 16
PCU_END   equ 24
PCU_FRAME equ 24            ; + 1 push = 32, 16-aligned
global par_check_utf8
DEF_FUNC par_check_utf8, PCU_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PCU_TOK], rsi
    mov [rbp - PCU_START], rdx
    mov [rbp - PCU_END], rcx
    mov rdi, rdx
    mov rsi, rcx
    sub rsi, rdx
    extern bytes_utf8_check
    call bytes_utf8_check
    cmp rax, -1
    je .good
    mov rsi, [rbp - PCU_START]
    lea rdx, [rsi + rax]
    mov rax, [rbp - PCU_TOK]
    mov r8d, [rax + Token.lineno]
    mov r9d, [rax + Token.col]
    mov rdi, rbx
    mov rcx, [rbp - PCU_END]
    extern comp_error_bad_utf8
    call comp_error_bad_utf8
    mov rdi, [rbp - PCU_TOK]
    call par_token_end
    mov [rbx + Comp.err + CompErr.end_lineno], eax
    mov [rbx + Comp.err + CompErr.end_col], edx
    xor eax, eax
    pop rbx
    leave
    ret
.good:
    mov eax, 1
    pop rbx
    leave
    ret
END_FUNC par_check_utf8

;; ============================================================================
;; par_token_end(Token *t) -> eax = the line it ends on, edx = the column past it
;; ============================================================================
DEF_FUNC_BARE_LOCAL par_token_end
    mov eax, [rdi + Token.lineno]
    mov edx, [rdi + Token.col]
    mov rsi, [rdi + Token.start]
    mov ecx, [rdi + Token.len]
    add rcx, rsi
.byte:
    cmp rsi, rcx
    jae .done
    inc edx
    cmp byte [rsi], 10
    jne .next
    inc eax
    xor edx, edx
.next:
    inc rsi
    jmp .byte
.done:
    ret
END_FUNC par_token_end

;; ============================================================================
;; par_string_body(Comp *c, Token *t, Buf *out) -> rax = 1 ok, 0 error
;;
;; Decodes one string token into `out`.  The token still carries its prefix and
;; quotes, so the span is found here rather than in the lexer -- the lexer's job
;; was to find where the literal ended, which is a different question from what
;; it means.
;;
;; In a raw literal a backslash stays in the output but still escapes a quote
;; for the purposes of finding the end, which is why r"\" is unterminated in
;; Python as well.
;; ============================================================================
PB_TOK   equ 16
PB_OUT   equ 24
PB_P     equ 32
PB_END   equ 40
PB_RAW   equ 48
PB_BYTES equ 56
PB_CONTENT equ 64        ; the first byte after the opening quotes
PB_FRAME equ 72          ; + 3 pushes = 96
DEF_FUNC_LOCAL par_string_body, PB_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - PB_TOK], rsi
    mov [rbp - PB_OUT], rdx
    movzx eax, word [rsi + Token.flags]
    xor ecx, ecx
    test eax, TF_STR_WARNED
    setnz cl
    mov [rbx + Comp.str_warned], ecx

    xor ecx, ecx
    test eax, TF_STR_RAW
    setnz cl
    mov [rbp - PB_RAW], rcx
    xor ecx, ecx
    test eax, TF_STR_BYTES
    setnz cl
    mov [rbp - PB_BYTES], rcx

    mov r12, [rsi + Token.start]
    mov r13d, [rsi + Token.len]
    add r13, r12                        ; one past the literal

    ; Skip the prefix letters, then the opening quote run.
.skip_prefix:
    movzx eax, byte [r12]
    cmp al, 39                          ; '
    je .at_quote
    cmp al, 34                          ; "
    je .at_quote
    inc r12
    jmp .skip_prefix
.at_quote:
    movzx ecx, byte [r12]
    mov edx, 1
    lea rax, [r12 + 2]
    cmp rax, r13
    jae .have_quotes
    movzx eax, byte [r12 + 1]
    cmp eax, ecx
    jne .have_quotes
    movzx eax, byte [r12 + 2]
    cmp eax, ecx
    jne .have_quotes
    mov edx, 3
.have_quotes:
    add r12, rdx
    sub r13, rdx                        ; drop the closing quote run
    mov [rbp - PB_P], r12
    mov [rbp - PB_CONTENT], r12
    mov [rbp - PB_END], r13

    ; Validate raw source bytes of str literals as strict UTF-8 so invalid
    ; byte sequences in in-memory compile(b"'\xff'", ...) raise SyntaxError.
    cmp qword [rbp - PB_BYTES], 0
    jne .loop
    mov rdi, rbx
    mov rsi, [rbp - PB_TOK]
    mov rdx, r12
    mov rcx, r13
    call par_check_utf8
    test eax, eax
    jz .failed

.loop:
    mov r12, [rbp - PB_P]
    cmp r12, [rbp - PB_END]
    jae .ok
    movzx eax, byte [r12]
    cmp qword [rbp - PB_BYTES], 0
    je .not_nonascii
    test al, 0x80
    jnz .non_ascii_bytes
.not_nonascii:
    cmp al, 92                          ; backslash
    je .escape
    mov rdi, [rbp - PB_OUT]
    mov esi, eax
    call buf_push_u8
    inc qword [rbp - PB_P]
    jmp .loop

.escape:
    cmp qword [rbp - PB_RAW], 0
    je .real_escape
    ; Raw: the backslash is data, and so is whatever follows it.
    mov rdi, [rbp - PB_OUT]
    mov esi, 92
    call buf_push_u8
    inc qword [rbp - PB_P]
    jmp .loop

.real_escape:
    ; In a bytes literal, a backslash cannot escape a raw non-ASCII byte either.
    cmp qword [rbp - PB_BYTES], 0
    je .real_escape_go
    mov rax, [rbp - PB_P]
    inc rax
    cmp rax, [rbp - PB_END]
    jae .real_escape_go
    test byte [rax], 0x80
    jnz .non_ascii_bytes
.real_escape_go:
    ; The escape decoder is shared with the literal parts of f-strings.
    mov rdi, rbx
    mov rsi, [rbp - PB_OUT]
    mov rdx, [rbp - PB_P]
    inc rdx                             ; past the backslash
    mov rcx, [rbp - PB_END]
    mov r8, [rbp - PB_BYTES]
    mov r9, [rbp - PB_CONTENT]
    call par_escape_one
    test rax, rax
    jz .failed
    mov [rbp - PB_P], rax
    jmp .loop

.ok:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret
.failed:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.non_ascii_bytes:
    mov rdi, rbx
    CSTRING rsi, "bytes can only contain ASCII literal characters"
    call par_syntax_error
    jmp .failed
END_FUNC par_string_body

;; ============================================================================
;; pf_string(Comp *c) -> node
;;
;; Adjacent string literals concatenate: "a" "b" is one constant, not two.  The
;; whole run is consumed here, which is why it happens in the prefix handler
;; rather than as an infix operator -- there is no operator to speak of.
;; ============================================================================
PS2_LINE  equ 16
PS2_BYTES equ 24
PS2_UNI   equ 32
PS2_BUF   equ 72         ; a Buf lives here
PS2_TMP   equ 88         ; a temporary held across a call
PS2_FRAME equ 88         ; + 1 push = 96, 16-aligned
global pf_string
DEF_FUNC pf_string, PS2_FRAME
    push rbx
    mov rbx, rdi

    call par_peek
    TOK_POS rax
    mov [rbp - PS2_LINE], rcx
    movzx edx, word [rax + Token.flags]
    mov ecx, edx
    and ecx, TF_STR_BYTES
    mov [rbp - PS2_BYTES], rcx
    xor ecx, ecx
    test edx, TF_STR_UNICODE
    setnz cl
    mov [rbp - PS2_UNI], rcx

    ; Adjacent literals concatenate even when only some of them are f-strings,
    ; so the whole run is checked before deciding which shape to build.
    mov rdi, rbx
    call par_run_has_fstring
    test eax, eax
    jnz .fstring_run

    lea rdi, [rbp - PS2_BUF]
    mov esi, 1
    call buf_init

.piece:
    mov rdi, rbx
    call par_peek
    mov rsi, rax
    ; Mixing bytes and str in one concatenation is an error, not a coercion.
    movzx ecx, word [rsi + Token.flags]
    and ecx, TF_STR_BYTES
    cmp rcx, [rbp - PS2_BYTES]
    jne .mixed
    mov rdi, rbx
    lea rdx, [rbp - PS2_BUF]
    call par_string_body
    test eax, eax
    jz .fail
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_STRING
    je .piece

    mov rdi, [rbp - PS2_BUF + Buf.data]
    mov rsi, [rbp - PS2_BUF + Buf.len]
    cmp qword [rbp - PS2_BYTES], 0
    jne .make_bytes
    ; comp_intern, not str_new_heap: this is where a plain string LITERAL
    ; becomes an object, and comp_intern is what decides whether it is shared.
    ; comp_intern's docblock claimed every string went through it; this call
    ; site was the counterexample, and an intern table it never reached is a
    ; table that does nothing for constants.
    call comp_intern
    jmp .have_object
.make_bytes:
    call bytes_from_data
.have_object:
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_obj
    mov r8, rax

    mov [rbp - PS2_TMP], r8
    lea rdi, [rbp - PS2_BUF]
    call buf_free
    mov r8, [rbp - PS2_TMP]

    mov rdi, rbx
    mov esi, AST_CONST
    mov rdx, [rbp - PS2_UNI]
    mov rcx, [rbp - PS2_LINE]
    xor r9d, r9d
    call ast_make
    pop rbx
    leave
    ret

.mixed:
    mov rdi, rbx
    CSTRING rsi, "cannot mix bytes and nonbytes literals"
    call par_syntax_error
.fail:
    lea rdi, [rbp - PS2_BUF]
    call buf_free
    xor eax, eax
    pop rbx
    leave
    ret
    jmp .fstring_unreachable
.fstring_run:
    mov rdi, rbx
    call ast_mark
    mov [rbp - PS2_BYTES], rax
.frun_loop:
    mov rdi, rbx
    call par_peek
    mov rsi, rax
    mov rdi, rbx
    mov rdx, [rbp - PS2_BYTES]
    call par_fstring_piece_any
    test eax, eax
    jz .fail2
    mov rdi, rbx
    call par_advance
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_STRING
    je .frun_loop
    mov rdi, rbx
    mov esi, AST_JOINEDSTR
    mov rdx, [rbp - PS2_LINE]
    mov rcx, [rbp - PS2_BYTES]
    call par_finish_list
    pop rbx
    leave
    ret
.fail2:
    xor eax, eax
    pop rbx
    leave
    ret
.fstring_unreachable:
END_FUNC pf_string

;; ============================================================================
;; par_run_has_fstring(Comp *c) -> rax = 1 when any literal in the adjacent run
;; carries the f prefix.
;; ============================================================================
DEF_FUNC_BARE_LOCAL par_run_has_fstring
    mov eax, [rdi + Comp.tok_idx]
    mov rdx, [rdi + Comp.tokens + Buf.data]
    mov rcx, [rdi + Comp.tokens + Buf.len]
.loop:
    cmp rax, rcx
    jae .no
    mov r8, rax
    shl r8, TOKEN_SHIFT
    movzx r9d, word [rdx + r8 + Token.kind]
    cmp r9d, TOK_STRING
    jne .no
    movzx r9d, word [rdx + r8 + Token.flags]
    test r9d, TF_STR_FMT
    jnz .yes
    inc rax
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC par_run_has_fstring

;; ============================================================================
;; par_fstring_piece_any(Comp *c, Token *t, uint64_t mark) -> 1 ok, 0 error
;; One literal of a run, whether or not it is an f-string.
;; ============================================================================
PFA_TOK   equ 16
PFA_MARK  equ 24
PFA_NODE  equ 32
PFA_BUF   equ 64
PFA_FRAME equ 72          ; + 1 push = 80
DEF_FUNC_LOCAL par_fstring_piece_any, PFA_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PFA_TOK], rsi
    mov [rbp - PFA_MARK], rdx
    movzx eax, word [rsi + Token.flags]
    test eax, TF_STR_BYTES
    jnz .mixed
    test eax, TF_STR_FMT
    jnz .fstring

    ; A plain literal inside an f-string run becomes one constant piece.
    lea rdi, [rbp - PFA_BUF]
    mov esi, 1
    call buf_init
    mov rdi, rbx
    mov rsi, [rbp - PFA_TOK]
    lea rdx, [rbp - PFA_BUF]
    call par_string_body
    test eax, eax
    jz .fail
    cmp qword [rbp - PFA_BUF + Buf.len], 0
    jne .have_text
    ; No text, no piece -- but a tree says where a merged one begins and ends,
    ; so _ast_build gets this one, and drops it after.
    cmp dword [rbx + Comp.want_ast], 0
    je .empty_plain
.have_text:
    mov rdi, [rbp - PFA_BUF + Buf.data]
    mov rsi, [rbp - PFA_BUF + Buf.len]
    call comp_intern
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_obj
    mov r8, rax
    mov rcx, [rbp - PFA_TOK]
    movzx edx, word [rcx + Token.flags]
    test edx, TF_STR_UNICODE
    setnz dl
    movzx edx, dl
    TOK_POS rcx
    mov rdi, rbx
    mov esi, AST_CONST
    xor r9d, r9d
    call ast_make
    ; The piece ends at its OWN token, and the cursor is still on it -- this
    ; runs before par_advance, so the default end came from the token BEFORE
    ; it.  In `f'a {x} ' 'b'` that put the second piece's end back on the
    ; first piece's line.
    mov [rbp - PFA_NODE], rax
    mov rdi, rbx
    mov esi, eax
    mov edx, [rbx + Comp.tok_idx]
    inc edx
    call ast_end_at
    mov rdi, rbx
    mov rsi, [rbp - PFA_NODE]
    call ast_push
.empty_plain:
    lea rdi, [rbp - PFA_BUF]
    call buf_free
    mov eax, 1
    pop rbx
    leave
    ret

.fstring:
    mov rdi, rbx
    mov rsi, [rbp - PFA_TOK]
    mov rdx, [rbp - PFA_MARK]
    call par_fstring_pieces
    pop rbx
    leave
    ret
.mixed:
    ; This is reached before PFA_BUF has been initialised, so it must not fall
    ; into .fail -- buf_free on an uninitialised stack word freed whatever
    ; address happened to be there.
    mov rdi, rbx
    CSTRING rsi, "cannot mix bytes and nonbytes literals"
    call par_syntax_error
    xor eax, eax
    pop rbx
    leave
    ret
.fail:
    lea rdi, [rbp - PFA_BUF]
    call buf_free
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC par_fstring_piece_any


;; ============================================================================
;; par_escape_error(rdi = Comp*, rsi = the literal's content, rdx = the
;;                  backslash, rcx = the escape's length, r8 = the reason,
;;                  r9 = non-zero for a bytes literal) -> rax = 0, always
;;
;; CPython does not report a bad escape itself: it hands the literal to the
;; unicode_escape codec and wraps whatever that says, so the message names the
;; codec, the position WITHIN the literal, and the codec's own reason --
;;   (unicode error) 'unicodeescape' codec can't decode bytes in position 0-7:
;;   unknown Unicode character name
;; A bytes literal goes through a different path and gets a different shape:
;;   (value error) invalid \x escape at position 0
;; The span is the whole string token either way, which is what the parser is
;; looking at when this is called.
;; ============================================================================
PEE_COMP  equ 8
PEE_POS   equ 16
PEE_LEN   equ 24
PEE_WHY   equ 32
PEE_BYTES equ 40
PEE_MSG   equ 48            ; the message buffer
PEE_TOK   equ 56
PEE_CONT  equ 64            ; the literal's content start
PEE_ESC   equ 72            ; the backslash of this escape
PEE_FRAME equ 88            ; + 3 pushes = 104, 16-aligned
DEF_FUNC_LOCAL par_escape_error, PEE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - PEE_COMP], rdi
    mov [rbp - PEE_CONT], rsi
    mov [rbp - PEE_ESC], rdx
    sub rdx, rsi
    mov [rbp - PEE_POS], rdx            ; the position within the content
    mov [rbp - PEE_LEN], rcx
    mov [rbp - PEE_WHY], r8
    mov [rbp - PEE_BYTES], r9
    test r9, r9
    jnz .pee_counted
    ; The codec gets the content with each character past ASCII written as an
    ; escape of ten, and a backslash before one of them as one of six.
    lea rdx, [rsi + rdx]                ; the backslash
.pee_count:
    cmp rsi, rdx
    jae .pee_counted
    movzx eax, byte [rsi]
    inc rsi
    cmp al, 92
    jne .pee_plain
    movzx eax, byte [rsi]
    test al, al
    js .pee_backslash
    inc rsi                             ; what it escapes is ASCII
    jmp .pee_count
.pee_backslash:
    add qword [rbp - PEE_POS], 5
    jmp .pee_count
.pee_plain:
    cmp al, 0x80
    jb .pee_count
    cmp al, 0xC0
    jae .pee_lead
    dec qword [rbp - PEE_POS]
    jmp .pee_count
.pee_lead:
    add qword [rbp - PEE_POS], 9
    jmp .pee_count
.pee_counted:

    call comp_msg_start
    mov [rbp - PEE_MSG], rax
    mov rdi, rax
    cmp qword [rbp - PEE_BYTES], 2
    je .pee_raw_unicode
    cmp qword [rbp - PEE_BYTES], 0
    jne .pee_bytes
    CSTRING rsi, "(unicode error) 'unicodeescape' codec can't decode bytes in position "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - PEE_POS]
    call comp_msg_i64
    mov rdi, rax
    CSTRING rsi, "-"
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - PEE_POS]
    add rsi, [rbp - PEE_LEN]
    dec rsi
    call comp_msg_i64
    mov rdi, rax
    CSTRING rsi, ": "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - PEE_WHY]
    call comp_msg_cstr
    jmp .pee_have_msg

.pee_raw_unicode:
    CSTRING rsi, "(unicode error) "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - PEE_WHY]
    call comp_msg_cstr
    jmp .pee_have_msg

.pee_bytes:
    CSTRING rsi, "(value error) invalid \x escape at position "
    call comp_msg_cstr
    mov rdi, rax
    mov rsi, [rbp - PEE_POS]
    call comp_msg_i64

.pee_have_msg:
    ; The span is the whole string token, which is the one the parser is on.
    mov rdi, rbx
    call par_peek
    mov [rbp - PEE_TOK], rax
    mov rdi, rax
    call par_token_end
    mov r9d, eax
    mov r10d, edx
    mov rdi, [rbp - PEE_TOK]
    mov ecx, [rdi + Token.lineno]
    mov r8d, [rdi + Token.col]
    ; An f-string's pieces are decoded once its closing quotes are read.
    test word [rdi + Token.flags], TF_STR_FMT
    jz .pee_spanned
    mov rax, [rdi + Token.start]
    mov esi, [rdi + Token.len]
    movzx edi, byte [rax + rsi - 1]
    mov ecx, r9d
    lea r8d, [r10d - 1]
    cmp [rax + rsi - 2], dil
    jne .pee_spanned
    cmp [rax + rsi - 3], dil
    jne .pee_spanned
    sub r8d, 2
.pee_spanned:
    mov rdx, [rbp - PEE_MSG]            ; the message
    mov rdi, rbx
    cmp dword [rbx + Comp.esc_unicode], 0
    je .pee_syntax
    ; A bad escape in a format spec surfaces as the bare UnicodeDecodeError
    ; CPython lets out, with its five arguments, not the SyntaxError a
    ; literal's escape gets.
    call .pee_build_unicode
    mov [rbx + Comp.err + CompErr.u_exc], rax
    lea rsi, [rel exc_UnicodeDecodeError_type]
    mov dword [rbx + Comp.err + CompErr.set], 1
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.pee_syntax:
    lea rsi, [rel exc_SyntaxError_type]
    call comp_error_span
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.pee_build_unicode:
    sub rsp, 8
    lea rdi, [rel exc_UnicodeDecodeError_type]
    xor esi, esi
    extern exc_new
    call exc_new
    mov r12, rax
    mov edi, 5
    extern tuple_new
    call tuple_new
    mov r13, rax
    lea rdi, [rel .pee_enc]
    extern str_from_cstr
    call str_from_cstr
    mov r8, [r13 + PyTupleObject.ob_item]
    mov [r8], rax
    ; The decoded object is the escape itself, not the whole literal.
    mov rdi, [rbp - PEE_ESC]
    mov rsi, [rbp - PEE_LEN]

    call bytes_from_data
    mov r8, [r13 + PyTupleObject.ob_item]
    mov [r8 + 8], rax
    mov rdi, [rbp - PEE_POS]
    extern val_from_i64
    call val_from_i64
    mov r8, [r13 + PyTupleObject.ob_item]
    mov [r8 + 16], rax
    mov rdi, [rbp - PEE_POS]
    add rdi, [rbp - PEE_LEN]
    call val_from_i64
    mov r8, [r13 + PyTupleObject.ob_item]
    mov [r8 + 24], rax
    mov rdi, [rbp - PEE_WHY]
    call str_from_cstr
    mov r8, [r13 + PyTupleObject.ob_item]
    mov [r8 + 32], rax
    mov [r12 + PyExceptionObject.exc_args], r13
    mov rax, r12
    add rsp, 8
    ret
.pee_enc: db "unicodeescape", 0
END_FUNC par_escape_error
