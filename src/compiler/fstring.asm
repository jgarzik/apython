; fstring.asm - f-string parsing
;
; An f-string is a sequence of literal pieces and replacement fields, and the
; fields hold ordinary Python expressions.  Rather than teach the tokenizer
; PEP 701's FSTRING_START/MIDDLE/END, each field's source span is tokenized on
; its own and APPENDED to the token array; the parser's cursor is then pointed
; at those tokens and the ordinary expression parser handles the rest.  The
; token array is what makes that cheap -- there is nowhere else to put them and
; nothing to restore afterwards but an index.
;
; The result is an AST_JOINEDSTR whose children alternate literal constants and
; AST_FORMATTEDVALUE nodes; codegen turns it into FORMAT_VALUE plus one
; BUILD_STRING.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_make
extern ast_mark
extern ast_obj
extern ast_push
extern buf_free
extern buf_init
extern buf_push_u8
extern comp_intern
extern comp_lex_span

extern ast_span_at
extern par_expr_star
extern par_finish_list
extern exc_SyntaxError_type
extern par_syntax_error


BP_NONE equ 0

; --- Named frame-layout constants ---
FS2_TOK   equ 16
FS2_MARK  equ 24
FS2_P     equ 32
FS2_END   equ 40
FS2_LINE  equ 48
FS2_RAW   equ 56
FS2_LBASE equ 64          ; where the line the f-string starts on begins
FS2_PSTART equ 72         ; where the literal run being accumulated started
FS2_NODE  equ 80
FS2_BUF   equ 112         ; a Buf lives here
FS2_SWARN equ 120         ; saved Comp.str_warned across nested f-strings
FS2_TOONEST equ 128       ; TF_STR_TOO_NESTED copied before Comp.tokens grows
FS2_MODE  equ 136         ; saved Comp.fstr_mode, likewise
FS2_FRAME equ 152         ; + 3 pushes = 176

section .text

;; ============================================================================
;; fs_pos(rdi = the f-string's packed line, rsi = a pointer into the source,
;;        rdx = where that line begins, r9 = Comp*)
;;   -> rax = line | (column << 32)
;;
;; Every piece of an f-string is at a column of its own, and the token the
;; parser has is the whole string.  So the pieces are placed from their source
;; pointers instead, against the line start the caller carries down.
;; ============================================================================
DEF_FUNC_BARE_LOCAL fs_pos
    sub rsp, 8                  ; entry 8 + 8: 16-aligned call
    call fs_walk                ; rsi = line delta, rdx = the line's start
    add rsp, 8
    mov rax, rcx
    sub rax, rdx
    shl rax, 32
    mov edi, edi
    add edi, esi                ; the line, plus the newlines walked over
    or  rax, rdi
    ret
END_FUNC fs_pos

;; ============================================================================
;; fs_walk(rsi = a pointer into the string, rdx = where its first line begins,
;;         r9 = Comp*)
;;   -> rcx = rsi, rsi = how many newlines are behind it, rdx = the start of
;;      the line it is on
;;
;; A triple-quoted f-string spans lines, and every piece of it is on the line
;; its own newlines put it on.  Both halves of a position need the same walk,
;; which goes on from where the last one ended: from the beginning each time,
;; an f-string of n fields takes n*n steps.
;; ============================================================================
DEF_FUNC_BARE_LOCAL fs_walk
    mov rcx, rsi
    xor eax, eax                ; newlines seen
    cmp rcx, rdx
    jbe .fw_ret
    mov rsi, rdx                ; scan cursor
    cmp rdx, [r9 + Comp.fs_base]
    jne .fw_forward
    mov eax, [r9 + Comp.fs_lines]
    mov rsi, [r9 + Comp.fs_at]
    mov r10, rdx
    mov rdx, [r9 + Comp.fs_start]
    cmp rcx, rsi
    jae .fw_loop
    cmp rcx, rdx
    jae .fw_ret                 ; behind it, and on the same line
.fw_back:                       ; on an earlier line: take back the newlines
    dec rsi
    cmp byte [rsi], 10
    jne .fw_back_next
    dec eax
.fw_back_next:
    cmp rsi, rcx
    ja .fw_back
    mov rdx, rcx
.fw_line_start:
    cmp rdx, r10
    jbe .fw_back_done
    cmp byte [rdx - 1], 10
    je .fw_back_done
    dec rdx
    jmp .fw_line_start
.fw_back_done:
    mov rsi, rcx
    jmp .fw_loop
.fw_forward:
    mov [r9 + Comp.fs_base], rdx
.fw_loop:
    cmp rsi, rcx
    jae .fw_done
    cmp byte [rsi], 10
    jne .fw_next
    inc eax
    lea rdx, [rsi + 1]          ; the line starts after it
.fw_next:
    inc rsi
    jmp .fw_loop
.fw_done:
    mov [r9 + Comp.fs_at], rcx
    mov [r9 + Comp.fs_start], rdx
    mov [r9 + Comp.fs_lines], rax
.fw_ret:
    mov esi, eax
    ret
END_FUNC fs_walk

;; ============================================================================
;; fs_end(rdi = Comp*, esi = a node, edx = the line, rcx = just past the node,
;;        r8 = where the line begins) -> nothing
;; The other half: a node built from source pointers has no token cursor to
;; end it, so its span is written here.
;; ============================================================================
DEF_FUNC_LOCAL fs_end
    push rbx
    push r12
    push rdi
    push rsi
    mov r12d, edx
    mov rsi, rcx
    mov rdx, r8
    mov r9, rdi
    call fs_walk                ; rsi = line delta, rdx = the line's start
    add r12d, esi
    mov rbx, rcx
    sub rbx, rdx
    pop rsi
    pop rdi
    call ast_span_at
    test rax, rax
    jz .out
    mov [rax + AstSpan.end_lineno], r12d
    mov [rax + AstSpan.end_col], ebx
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC fs_end


;; ============================================================================
;; fs_warn_brace(rdi = Comp*, rsi = a backslash with a brace after it,
;;               rdx = the f-string's packed line, rcx = where that line begins)
;;   -> nothing; a SyntaxWarning, each time: only other escapes have one for
;;      a whole literal piece (Comp.str_warned)
;; ============================================================================
FWB_AT    equ 8
FWB_FRAME equ 8                         ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL fs_warn_brace, FWB_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - FWB_AT], rsi
    mov rdi, rdx
    mov rdx, rcx
    mov r9, rbx
    call fs_pos
    mov edx, eax                        ; lineno
    mov rax, [rbp - FWB_AT]
    CSTRING rsi, "invalid escape sequence '\{'"
    cmp byte [rax + 1], '{'
    je .emit
    CSTRING rsi, "invalid escape sequence '\}'"
.emit:
    mov rdi, rbx
    extern comp_warn
    call comp_warn
    pop rbx
    leave
    ret
END_FUNC fs_warn_brace

;; ============================================================================
;; par_fstring_pieces(Comp *c, Token *t, uint64_t mark) -> rax = 1 ok, 0 error
;;
;; Appends this f-string token's literal pieces and replacement fields to the
;; pending list that mark opened.
;; ============================================================================
DEF_FUNC par_fstring_pieces, FS2_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - FS2_TOK], rsi
    mov [rbp - FS2_MARK], rdx
    mov eax, [rbx + Comp.str_warned]
    mov [rbp - FS2_SWARN], eax
    mov dword [rbx + Comp.str_warned], 0
    mov eax, [rbx + Comp.fstr_mode]
    mov [rbp - FS2_MODE], rax

    TOK_POS rsi
    mov [rbp - FS2_LINE], rcx
    ; Columns inside the string are measured from where its line begins, which
    ; is the token's own start less its column.
    mov rax, [rsi + Token.start]
    mov edx, [rsi + Token.col]
    sub rax, rdx
    mov [rbp - FS2_LBASE], rax
    movzx eax, word [rsi + Token.flags]
    xor ecx, ecx
    test eax, TF_STR_RAW
    setnz cl
    mov [rbp - FS2_RAW], rcx
    xor ecx, ecx
    test eax, TF_STR_TOO_NESTED
    setnz cl
    mov [rbp - FS2_TOONEST], rcx

    ; Find the text between the quotes, exactly as par_string_body does.
    mov r12, [rsi + Token.start]
    mov r13d, [rsi + Token.len]
    add r13, r12
.skip_prefix:
    movzx eax, byte [r12]
    cmp al, 39
    je .at_quote
    cmp al, 34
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
    mov rax, [rbp - FS2_RAW]            ; FSM_RAW
    cmp edx, 1
    jne .have_mode
    or eax, FSM_ONE_LINE
.have_mode:
    mov [rbx + Comp.fstr_mode], eax
    add r12, rdx
    cmp qword [rbp - FS2_TOONEST], 0
    jnz .have_quotes_end
    sub r13, rdx
.have_quotes_end:
    mov [rbp - FS2_P], r12
    mov [rbp - FS2_PSTART], r12
    mov [rbp - FS2_END], r13

    lea rdi, [rbp - FS2_BUF]
    mov esi, 1
    call buf_init

    mov rdi, rbx
    mov rsi, [rbp - FS2_TOK]
    mov rdx, r12
    mov rcx, r13
    extern par_check_utf8
    call par_check_utf8
    test eax, eax
    jz .fail

.scan:
    mov r12, [rbp - FS2_P]
    cmp r12, [rbp - FS2_END]
    jae .flush_last
    movzx eax, byte [r12]
    cmp al, '{'
    je .brace_open
    cmp al, '}'
    je .brace_close
    cmp al, 92                          ; backslash
    je .escape
    mov rdi, [rbp - FS2_BUF + 0]
    lea rdi, [rbp - FS2_BUF]
    mov esi, eax
    call buf_push_u8
    inc qword [rbp - FS2_P]
    jmp .scan

.escape:
    cmp qword [rbp - FS2_RAW], 0
    jne .raw_backslash
    ; Backslash before '{' or '}' is NOT a valid escape: keep the backslash
    ; (emitting SyntaxWarning once) and leave the brace for .scan to handle.
    lea rax, [r12 + 1]
    cmp rax, [rbp - FS2_END]
    jae .escape_ordinary
    movzx edx, byte [rax]
    cmp dl, '{'
    je .escape_brace_warn
    cmp dl, '}'
    jne .escape_ordinary
.escape_brace_warn:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - FS2_LINE]
    mov rcx, [rbp - FS2_LBASE]
    call fs_warn_brace
    jmp .raw_backslash
.escape_ordinary:
    ; The literal parts of an f-string take the ordinary escapes -- all of
    ; them.  A private decoder here knew only \n, \t and \r, so f"\x41"
    ; came out as "x41" while "\x41" came out as "A".
    mov rdi, rbx
    lea rsi, [rbp - FS2_BUF]
    mov rdx, [rbp - FS2_P]
    inc rdx                             ; past the backslash
    mov rcx, [rbp - FS2_END]
    xor r8d, r8d                        ; an f-string is never bytes
    mov r9, [rbp - FS2_PSTART]
    extern par_escape_one
    call par_escape_one
    test rax, rax
    jz .fail                            ; par_escape_one already recorded the error
    mov [rbp - FS2_P], rax
    jmp .scan
.raw_backslash:
    lea rdi, [rbp - FS2_BUF]
    mov esi, 92
    call buf_push_u8
    inc qword [rbp - FS2_P]
    jmp .scan

.brace_close:
    mov dword [rbx + Comp.str_warned], 0    ; a piece ends here
    ; `}}` is a literal brace; a lone `}` is an error, as in CPython.
    lea rax, [r12 + 1]
    cmp rax, [rbp - FS2_END]
    jae .bad_brace
    cmp byte [rax], '}'
    jne .bad_brace
    lea rdi, [rbp - FS2_BUF]
    mov esi, '}'
    call buf_push_u8
    add qword [rbp - FS2_P], 2
    jmp .scan

.brace_open:
    mov dword [rbx + Comp.str_warned], 0    ; a piece ends here
    ; `{{` is a literal brace.
    lea rax, [r12 + 1]
    cmp rax, [rbp - FS2_END]
    jae .brace_at_end
    cmp byte [rax], '{'
    jne .field
    lea rdi, [rbp - FS2_BUF]
    mov esi, '{'
    call buf_push_u8
    add qword [rbp - FS2_P], 2
    jmp .scan

.field:
    ; Flush whatever literal text came before it.
    call .flush
    test eax, eax
    jz .fail
    inc qword [rbp - FS2_P]             ; past the '{'
    mov rdi, rbx
    mov rsi, [rbp - FS2_TOK]
    lea rdx, [rbp - FS2_P]
    mov rcx, [rbp - FS2_END]
    mov r8, [rbp - FS2_LINE]
    mov r9, [rbp - FS2_LBASE]
    call par_fstring_field
    mov dword [rbx + Comp.str_warned], 0    ; and another begins
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rax, [rbp - FS2_P]
    mov [rbp - FS2_PSTART], rax         ; the next literal starts past the '}'
    jmp .scan

.flush_last:
    cmp qword [rbp - FS2_TOONEST], 0
    jnz .too_nested_tok
    call .flush
    test eax, eax
    jz .fail
    lea rdi, [rbp - FS2_BUF]
    call buf_free
    mov eax, 1
    jmp .ret
.too_nested_tok:
    mov rdi, rbx
    CSTRING rsi, "too many nested f-strings"
    call par_syntax_error
    jmp .fail

; Local: turn any pending literal bytes into a constant piece.
.flush:
    sub rsp, 8
    cmp qword [rbp - FS2_BUF + Buf.len], 0
    je .flush_none
    mov rdi, [rbp - FS2_BUF + Buf.data]
    mov rsi, [rbp - FS2_BUF + Buf.len]
    call comp_intern
    test rax, rax
    jz .flush_fail
    mov rdi, rbx
    mov rsi, rax
    call ast_obj
    mov [rbp - FS2_NODE], rax
    mov rdi, [rbp - FS2_LINE]
    mov rsi, [rbp - FS2_PSTART]
    mov rdx, [rbp - FS2_LBASE]
    mov r9, rbx
    call fs_pos
    mov rcx, rax
    mov r8, [rbp - FS2_NODE]
    mov rdi, rbx
    mov esi, AST_CONST
    xor edx, edx
    xor r9d, r9d
    call ast_make
    mov [rbp - FS2_NODE], rax
    mov rdi, rbx
    mov esi, eax
    mov rdx, [rbp - FS2_LINE]
    mov rcx, [rbp - FS2_P]
    mov r8, [rbp - FS2_LBASE]
    call fs_end
    mov rdi, rbx
    mov rsi, [rbp - FS2_NODE]
    call ast_push
    mov qword [rbp - FS2_BUF + Buf.len], 0
.flush_none:
    mov eax, 1
    add rsp, 8
    ret
.flush_fail:
    xor eax, eax
    add rsp, 8
    ret

.brace_at_end:
    ; `f'{'` -- the brace opens a field that the literal ends before.  CPython
    ; says what it wanted and points just past the brace, with the span
    ; ending where it begins.
    mov rax, r12
    inc rax
    sub rax, [rbp - FS2_LBASE]
    mov r8d, eax
    mov ecx, [rbp - FS2_LINE]
    mov r9d, ecx
    mov r10d, r8d
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "f-string: expecting '}'"
    extern comp_error_span
    call comp_error_span
    jmp .fail

.bad_brace:
    ; CPython says "f-string: single '}' is not allowed", and points AT the
    ; brace -- unlike the missing one above, which it points just past.
    mov rax, r12
    sub rax, [rbp - FS2_LBASE]
    mov r8d, eax
    mov ecx, [rbp - FS2_LINE]
    mov r9d, ecx
    mov r10d, r8d
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "f-string: single '}' is not allowed"
    call comp_error_span
.fail:
    lea rdi, [rbp - FS2_BUF]
    call buf_free
    xor eax, eax
.ret:
    mov ecx, [rbp - FS2_SWARN]
    mov [rbx + Comp.str_warned], ecx
    mov ecx, [rbp - FS2_MODE]
    mov [rbx + Comp.fstr_mode], ecx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_fstring_pieces

;; ============================================================================
;; par_fstring_field(Comp *c, Token *t, uint64_t *p, const char *end, int line,
;;                   const char *line_start)
;;   -> rax = an AST_FORMATTEDVALUE node, 0 on error
;;
;; One replacement field, with *p just past its opening brace.  Scans to the
;; matching close, splitting off `!conv` and `:spec` at brace depth zero, then
;; tokenizes the expression's own span and parses it with the ordinary
;; expression parser.
;; ============================================================================
FF_TOK   equ 16
FF_P     equ 24
FF_END   equ 32
FF_LINE  equ 40
FF_ESTART equ 48
FF_EEND  equ 56
FF_CONV  equ 64
FF_SPEC  equ 72
FF_SSTART equ 80
FF_SEND  equ 88
FF_EXPR  equ 96
FF_SAVE  equ 104
FF_DEBUG equ 112
FF_WSEND equ 120         ; end of the run of spaces after a `=`
FF_LBASE equ 128         ; where the line the f-string starts on begins
FF_FSTART equ 136        ; the field's own '{'
FF_FEND  equ 144         ; just past its '}'
FF_NODE  equ 152
FF_DELIM equ 160         ; delimiter char ending the expression ('}', '!', ':', '=')
FF_START_TOK equ 168     ; saved token index of expression start
FF_UNTERM equ 176        ; what to report once the expression is found good:
                         ; 1 = no '}', 2 = nested too deep, 3 = something else
                         ; than '}' at FF_STOP, 4 = a newline at FF_STOP
FF_OLDTC equ 184         ; Comp.tok_count before comp_lex_span
FF_STOP  equ 192
FF_SKIP  equ 232         ; an FsSkip, at [rbp-232, rbp-192)
FF_NESTED equ 240        ; 1 = the spec has had a field of its own, 2 = it has
                         ; had its newline
FF_CUT    equ 248        ; this field's cut decision, saved across
                         ; parsing the expression
FF_FRAME equ 264         ; + 3 pushes = 280, 16-aligned
DEF_FUNC_LOCAL par_fstring_field, FF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - FF_TOK], rsi
    mov [rbp - FF_P], rdx
    mov [rbp - FF_END], rcx
    mov [rbp - FF_LINE], r8
    mov [rbp - FF_LBASE], r9
    mov rax, [rdx]
    dec rax                             ; the '{' the caller has just passed
    mov [rbp - FF_FSTART], rax
    mov qword [rbp - FF_CONV], 0
    mov qword [rbp - FF_SPEC], 0
    mov qword [rbp - FF_SSTART], 0
    mov qword [rbp - FF_DEBUG], 0
    mov qword [rbp - FF_DELIM], '}'
    mov qword [rbp - FF_UNTERM], 0

    cmp dword [rbx + Comp.fspec_depth], 2
    ja .too_deep

    mov rdx, [rbp - FF_P]
    mov r12, [rdx]
    mov [rbp - FF_ESTART], r12
    mov r13, [rbp - FF_END]
    xor ecx, ecx                        ; brace depth
    ; The FsSkip below carries only the error slot: this scan runs over a span
    ; the lexer has already accepted, so a literal inside it cannot be
    ; unterminated, and the line counting was done then.
    mov qword [rbp - FF_SKIP + FsSkip.nl], 0
    mov qword [rbp - FF_SKIP + FsSkip.lstart], 0
    mov qword [rbp - FF_SKIP + FsSkip.level], 0
    mov qword [rbp - FF_SKIP + FsSkip.err], FSE_OK

.scan:
    cmp r12, r13
    jae .scan_unterminated
    movzx eax, byte [r12]
.not_in_string:
    cmp al, 39
    je .open_quote
    cmp al, 34
    je .open_quote
    cmp al, '#'
    je .comment
    cmp al, 'A'
    jb .after_prefix_check
    cmp al, 'z'
    ja .after_prefix_check
    ; A letter may begin a prefixed literal -- rb'...', f"..." -- and the
    ; letters are not part of it.  fs_literal_at refuses anything that is not
    ; one or two letters followed by a quote, which is every identifier and
    ; the six punctuation bytes that sit between 'Z' and 'a'.
    mov rdi, r12
    mov rsi, r13
    push rcx
    push rcx                            ; pad: the call needs an even push list
    extern fs_literal_at
    call fs_literal_at
    pop rcx
    pop rcx
    test rax, rax
    jnz .prefixed_literal
    movzx eax, byte [r12]               ; fs_literal_at answered in rax
.after_prefix_check:
    cmp al, '{'
    je .deeper
    cmp al, '['
    je .deeper
    cmp al, '('
    je .deeper
    cmp al, '}'
    je .maybe_close
    cmp al, ']'
    je .shallower
    cmp al, ')'
    je .shallower
    test ecx, ecx
    jnz .advance
    cmp al, '!'
    je .maybe_conv
    cmp al, ':'
    je .spec_start
    cmp al, '='
    je .maybe_debug
    jmp .advance
.comment:
    ; A comment runs to the end of the line, and everything in it is text:
    ; CPython's own test_fstring has `{ # the following operation it's` inside
    ; a triple-quoted f-string, and the apostrophe there opened a nested
    ; literal that then ran to the end of the token.  The lexer's scanner has
    ; always skipped comments; this one had never needed to, because before
    ; PEP 701 a field could not span a line and so could not hold one.
    inc r12
    cmp r12, r13
    jae .unterminated
    cmp byte [r12], 10
    jne .comment
    jmp .scan

.prefixed_literal:
    mov r12, rax
    jmp .skip_literal

.open_quote:
    xor edx, edx                        ; no prefix, so no flags
.skip_literal:
    ; A nested literal is skipped whole by the same scanner the lexer uses:
    ; backslashes escape (so f"{ "a\"b" }" does not end at the escaped quote),
    ; triple quotes run to their matching three, and nested f-strings bring
    ; their own replacement fields.
    push rcx
    push rcx                            ; pad
    mov rdi, r12
    mov rsi, r13
    mov ecx, edx
    lea rdx, [rbp - FF_SKIP]
    extern fs_skip_literal
    call fs_skip_literal
    pop rcx
    pop rcx
    test rax, rax
    jz .skip_lit_fail
    mov r12, rax
    jmp .scan
.skip_lit_fail:
    cmp qword [rbp - FF_SKIP + FsSkip.err], FSE_TOO_NESTED
    je .too_nested
    jmp .unterminated
.deeper:
    inc ecx
    jmp .advance
.shallower:
    test ecx, ecx
    jz .unmatched_close
    dec ecx
    jmp .advance
.unmatched_close:
    mov rdi, rbx
    CSTRING rsi, "f-string: unmatched ')'"
    cmp al, ')'
    je .uc_emit
    CSTRING rsi, "f-string: unmatched ']'"
.uc_emit:
    call par_syntax_error
    jmp .fail
.maybe_close:
    test ecx, ecx
    jz .close
    dec ecx
.advance:
    inc r12
    jmp .scan

.maybe_conv:
    ; `!=` is a comparison, not a conversion.
    lea rax, [r12 + 1]
    cmp rax, r13
    jae .conv_at_end
    cmp byte [rax], '='
    je .advance
.conv_at_end:
    ; After a `=` the expression's end is already recorded; overwriting it
    ; here made `f"{x = !s}"` print "x = =5".
    cmp qword [rbp - FF_DEBUG], 0
    jne .conv_keep_end
    mov [rbp - FF_EEND], r12
    mov qword [rbp - FF_DELIM], '!'
.conv_keep_end:
    ; Check empty expression before reporting conversion/eof errors (f'{!}', f'{!').
    mov rdi, [rbp - FF_ESTART]
    mov rsi, [rbp - FF_EEND]
    call fs_span_is_empty
    test eax, eax
    jnz .empty_expr

    inc r12                             ; past '!'
    cmp r12, r13
    jae .unterminated
    movzx eax, byte [r12]
    cmp al, '}'
    je .missing_conv
    cmp al, ':'
    je .missing_conv
    cmp al, ' '
    je .conv_leading_ws
    cmp al, 9
    je .conv_leading_ws
    cmp al, 10
    je .conv_leading_ws
    ; Check identifier start (A-Z, a-z, _, or non-ASCII >= 0x80)
    call fs_is_ident_start
    test eax, eax
    jz .conv_non_ident

    mov rdx, r12                        ; rdx = start of conversion identifier
.conv_ident_loop:
    inc r12
    cmp r12, r13
    jae .unterminated
    movzx eax, byte [r12]
    call fs_is_ident_cont
    test eax, eax
    jnz .conv_ident_loop

    mov rcx, r12
    sub rcx, rdx                        ; rcx = identifier length
    cmp rcx, 1
    jne .bad_conv_ident
    movzx eax, byte [rdx]
    mov edx, 1
    cmp al, 's'
    je .have_conv
    mov edx, 2
    cmp al, 'r'
    je .have_conv
    mov edx, 3
    cmp al, 'a'
    je .have_conv
    mov rdx, r12
    dec rdx
    jmp .bad_conv_ident

.have_conv:
    mov [rbp - FF_CONV], rdx
    mov rdi, r12
    mov rsi, r13
    call fs_skip_blanks
    mov r12, rdi
    cmp eax, -1
    je .unterminated
    cmp al, ':'
    je .spec_after_conv
    cmp al, '}'
    je .close_with_end
    jmp .expect_colon_or_rbrace

.conv_leading_ws:
    ; Whitespace immediately after '!': if only ws before '}'/':' -> missing;
    ; if EOF -> unterminated; else CPython's "exclamanation mark" message.
    inc r12
    cmp r12, r13
    jae .unterminated
    movzx eax, byte [r12]
    cmp al, ' '
    je .conv_leading_ws
    cmp al, 9
    je .conv_leading_ws
    cmp al, 10
    je .conv_leading_ws
    cmp al, '}'
    je .missing_conv
    cmp al, ':'
    je .missing_conv
    mov rdi, rbx
    CSTRING rsi, "f-string: conversion type must come right after the exclamanation mark"
    call par_syntax_error
    jmp .fail

.conv_non_ident:
    lea rax, [r12 + 1]
    cmp rax, r13
    jae .unterminated
    mov rdi, rbx
    CSTRING rsi, "f-string: invalid conversion character"
    call par_syntax_error
    jmp .fail

.bad_conv_ident:
    ; rdx = ident start, rcx = ident length.
    push rdx
    push rcx
    extern comp_msg_start, comp_msg_cstr
    call comp_msg_start
    pop rcx
    pop rsi
    push rax                            ; save message start
    sub rsp, 8                          ; keep 16-byte alignment across calls
    push rsi                            ; save ident start
    push rcx                            ; save ident length
    mov rdi, rax
    CSTRING rsi, "f-string: invalid conversion character '"
    call comp_msg_cstr
    pop rcx
    pop rsi
    cmp rcx, 64
    jbe .bci_len_ok
    mov ecx, 64
.bci_len_ok:
    mov rdi, rax
    rep movsb
    mov byte [rdi], 0
    CSTRING rsi, "': expected 's', 'r', or 'a'"
    call comp_msg_cstr
    add rsp, 8
    pop rsi                             ; message start
    mov rdi, rbx
    call par_syntax_error
    jmp .fail

.missing_conv:
    mov rdi, rbx
    CSTRING rsi, "f-string: missing conversion character"
    call par_syntax_error
    jmp .fail

.expect_colon_or_rbrace:
    mov rdi, rbx
    CSTRING rsi, "f-string: expecting ':' or '}'"
    call par_syntax_error
    jmp .fail

.maybe_debug:
    ; `{x=}` prints the expression text as well as its value; `==`, `<=`,
    ; `>=` and `!=` are comparisons and must not be mistaken for it.
    lea rax, [r12 + 1]
    cmp rax, r13
    jae .debug_chk_prev
    cmp byte [rax], '='
    je .skip_two
.debug_chk_prev:
    mov rax, r12
    cmp rax, [rbp - FF_ESTART]
    jbe .debug_here
    movzx edx, byte [rax - 1]
    cmp dl, '='
    je .advance
    cmp dl, '!'
    je .advance
    cmp dl, '<'
    je .advance
    cmp dl, '>'
    je .advance
.debug_here:
    mov qword [rbp - FF_DEBUG], 1
    mov qword [rbp - FF_DELIM], '='
    mov [rbp - FF_EEND], r12
    mov rdi, [rbp - FF_ESTART]
    mov rsi, r12
    call fs_span_is_empty
    test eax, eax
    jnz .empty_expr
    inc r12
    ; What is blank up to the '}', ':' or '!' belongs to the text that is
    ; shown, less its comments (par_fstring_debug_text).  A format spec
    ; after the = cuts the debug text at the first ! or : (CPython
    ; 3.12.12); without one the whole expression is shown.
    mov rdi, r12
    mov rsi, r13
    call fs_skip_blanks
    mov r12, rdi
    cmp al, ':'
    jne .debug_no_cut
    mov dword [rbp - FF_CUT], 1
    jmp .debug_cut_done
.debug_no_cut:
    mov dword [rbp - FF_CUT], 0
.debug_cut_done:
    cmp eax, -1
    je .debug_ended
    cmp al, '}'
    je .debug_close
    cmp al, ':'
    je .debug_spec
    cmp al, '!'
    je .debug_conv
    jmp .bad_conv
.debug_ended:
    test edx, edx
    jnz .unterminated
    jmp .debug_unterm
.debug_close:
    mov [rbp - FF_WSEND], r12
    jmp .close_with_end
.debug_spec:
    mov [rbp - FF_WSEND], r12
    jmp .spec_after_conv
.debug_conv:
    mov [rbp - FF_WSEND], r12
    jmp .maybe_conv
.skip_two:
    add r12, 2
    jmp .scan

.spec_start:
    mov [rbp - FF_EEND], r12
    mov qword [rbp - FF_DELIM], ':'
    mov rdi, [rbp - FF_ESTART]
    mov rsi, r12
    call fs_span_is_empty
    test eax, eax
    jnz .empty_expr
.spec_after_conv:
    inc r12
    mov [rbp - FF_SSTART], r12
    mov qword [rbp - FF_NESTED], 0
.spec_scan:
    cmp r12, r13
    jae .unterminated
    movzx eax, byte [r12]
    cmp al, '{'
    je .spec_deeper
    cmp al, '}'
    je .spec_maybe_close
    cmp al, 10
    je .spec_newline
.spec_next:
    inc r12
    jmp .spec_scan
.spec_newline:
    ; Between single quotes a newline ends the text of the spec, and then only
    ; fields and the '}' may follow; after a field it is the f-string's own.
    test dword [rbx + Comp.fstr_mode], FSM_ONE_LINE
    jz .spec_next
    mov [rbp - FF_STOP], r12
    mov qword [rbp - FF_UNTERM], 4
    cmp qword [rbp - FF_NESTED], 0
    jne .parse_expr_span
    mov qword [rbp - FF_UNTERM], 0
    mov [rbp - FF_SEND], r12
.spec_blank:
    inc r12
    cmp r12, r13
    jae .unterminated
    movzx eax, byte [r12]
    cmp al, '}'
    je .close_expr_done
    mov qword [rbp - FF_NESTED], 2      ; or more fields, with nothing between
    cmp al, '{'
    je .spec_deeper
    cmp al, ' '
    je .spec_blank
    lea ecx, [rax - 9]
    cmp ecx, 13 - 9                     ; tab, newline, form feed, return
    jbe .spec_blank
    mov [rbp - FF_STOP], r12
    mov qword [rbp - FF_UNTERM], 3
    jmp .parse_expr_span
.spec_deeper:
    ; A nested field inside a spec is a field, not a brace to count: f"{v:{"}"}}"
    ; has a `}` inside a string inside it, so a simple depth counter would close
    ; the spec early.  The quote argument is 0 because nothing here knows which
    ; quote opened the enclosing f-string, and it only checks whether the
    ; f-string ENDED -- which the lexer has already ruled out for this span.
    lea rdi, [r12 + 1]
    mov rsi, r13
    lea rdx, [rbp - FF_SKIP]
    xor ecx, ecx
    xor r8d, r8d
    extern fs_scan_field
    call fs_scan_field
    test rax, rax
    jz .spec_nested_fail
    mov r12, rax
    cmp qword [rbp - FF_NESTED], 2
    je .spec_after_field
    mov qword [rbp - FF_NESTED], 1
    jmp .spec_scan
.spec_after_field:
    mov [rbp - FF_SEND], r12
    dec r12
    jmp .spec_blank
.spec_nested_fail:
    cmp qword [rbp - FF_SKIP + FsSkip.err], FSE_TOO_NESTED
    je .spec_too_nested
    lea rax, [r12 + 1]
    mov [rbp - FF_ESTART], rax
    mov [rbp - FF_EEND], r13
    mov qword [rbp - FF_UNTERM], 1
    jmp .parse_expr_span
.spec_too_nested:
    ; Keep the outer expression span [FF_ESTART, FF_EEND) intact so any syntax
    ; error inside it reports before "too many nested f-strings".
    mov qword [rbp - FF_UNTERM], 2
    jmp .parse_expr_span
.debug_unterm:
    mov qword [rbp - FF_UNTERM], 1
    jmp .parse_expr_span
.scan_unterminated:
    mov rdi, [rbp - FF_ESTART]
    mov rsi, r13
    call fs_span_is_empty
    test eax, eax
    jnz .unterminated
    mov [rbp - FF_EEND], r13
    mov qword [rbp - FF_UNTERM], 1
    jmp .parse_expr_span
.spec_maybe_close:
    ; Every nested field is consumed whole above, so the only `}` that reaches
    ; here is the one that ends the spec (note fs_scan_field clobbers rcx, so
    ; no caller-side brace counter lives in rcx).
.spec_done:
    mov [rbp - FF_SEND], r12
    jmp .close_expr_done

.close:
    mov [rbp - FF_EEND], r12
.close_with_end:
.close_expr_done:
    inc r12
    mov rdx, [rbp - FF_P]
    mov [rdx], r12                      ; hand the cursor back past the '}'
    mov [rbp - FF_FEND], r12

    ; --- the expression ---
    ; Compute exact line number & line start at FF_ESTART so multiline
    ; f-strings stamp AST nodes with the expression's own line, not the
    ; f-string opening quote's line.
.parse_expr_span:
    mov rsi, [rbp - FF_ESTART]
    mov rdx, [rbp - FF_LBASE]
    mov r9, rbx
    call fs_walk                        ; rsi = line delta, rdx = expr line start
    mov ecx, [rbp - FF_LINE]
    add ecx, esi                        ; exact line number at FF_ESTART
    mov r8, rdx                         ; exact line start at FF_ESTART
    mov rax, [rbx + Comp.tokens + Buf.len]
    mov [rbp - FF_OLDTC], rax
    mov rdi, rbx
    mov rsi, [rbp - FF_ESTART]
    mov rdx, [rbp - FF_EEND]
    call comp_lex_span
    cmp rax, -1
    je .expr_lex_fail
    mov r12, rax

    mov eax, [rbx + Comp.tok_idx]
    mov [rbp - FF_SAVE], rax
    mov [rbx + Comp.tok_idx], r12d
    mov [rbp - FF_START_TOK], r12

    extern par_kind, par_advance, pf_yield
.expr_skip_nl0:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    jne .expr_chk_empty
    mov rdi, rbx
    call par_advance
    jmp .expr_skip_nl0
.expr_chk_empty:
    cmp eax, TOK_ENDMARKER
    je .expr_empty_restore
    cmp eax, TOK_DOUBLESTAR
    je .expr_doublestar_err
    cmp eax, TOK_LAMBDA
    je .expr_lambda_err
    cmp eax, TOK_YIELD
    mov rdi, rbx
    mov esi, BP_WALRUS
    jne .expr_not_yield
    call pf_yield
    jmp .expr_parsed
.expr_not_yield:
    call par_expr_star
.expr_parsed:
    test rax, rax
    jz .expr_failed
    mov [rbp - FF_EXPR], rax

    ; Support unparenthesized tuple expressions like f"{3,}" and f"{1, 2}".
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    jne .expr_check_end
    mov rdi, rbx
    call ast_mark
    mov r12, rax                        ; pending list mark
    mov rdi, rbx
    mov rsi, [rbp - FF_EXPR]
    call ast_push
.expr_tuple_loop:
    mov rdi, rbx
    call par_advance                    ; consume ','
.expr_tuple_nl:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    jne .expr_tuple_chk
    mov rdi, rbx
    call par_advance
    jmp .expr_tuple_nl
.expr_tuple_chk:
    cmp eax, TOK_ENDMARKER
    je .expr_tuple_finish
    cmp eax, TOK_LAMBDA
    je .expr_lambda_err
    mov rdi, rbx
    mov esi, BP_WALRUS
    call par_expr_star
    test rax, rax
    jz .expr_failed
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_COMMA
    je .expr_tuple_loop
.expr_tuple_finish:
    mov rdi, [rbp - FF_LINE]
    mov rsi, [rbp - FF_ESTART]
    mov rdx, [rbp - FF_LBASE]
    mov r9, rbx
    call fs_pos
    mov rdi, rbx
    mov esi, AST_TUPLE
    mov rdx, rax
    mov rcx, r12
    call par_finish_list
    test rax, rax
    jz .expr_restore_fail
    mov [rbp - FF_EXPR], rax

.expr_check_end:
    mov rdi, rbx
    call par_kind
    cmp eax, TOK_NEWLINE
    jne .expr_check_eof
    mov rdi, rbx
    call par_advance
    jmp .expr_check_end
.expr_check_eof:
    cmp eax, TOK_ENDMARKER
    je .expr_eof_ok
    ; If the unexpected token can start an expression (e.g. f'{6 0}'), CPython
    ; reports the missing-comma hint rather than the f-string delimiter hint.
    extern prule_table
    lea rcx, [rel prule_table]
    imul rax, rax, PRule_size
    cmp qword [rcx + rax + PRule.prefix], 0
    je .expr_eof_delim
    ; Span from start of parsed expression through unexpected next token
    extern par_peek
    mov rdi, rbx
    call par_peek
    mov r9d, [rax + Token.lineno]
    mov r10d, [rax + Token.col]
    add r10d, [rax + Token.len]
    push r9
    push r10
    mov rdi, rbx
    mov rsi, [rbp - FF_EXPR]
    extern ast_at
    call ast_at
    pop r10
    pop r9
    mov ecx, [rax + AstNode.lineno]
    mov r8d, [rax + AstNode.col]
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "invalid syntax. Perhaps you forgot a comma?"
    call comp_error_span
    jmp .expr_restore_fail
.expr_eof_delim:
    mov rdi, rbx
    CSTRING rsi, "f-string: expecting '=', or '!', or ':', or '}'"
    call par_syntax_error
    jmp .expr_restore_fail
.expr_eof_ok:
    cmp qword [rbp - FF_UNTERM], 0
    je .expr_ok
    mov rdx, [rbp - FF_SAVE]
    mov [rbx + Comp.tok_idx], edx
    cmp qword [rbp - FF_UNTERM], 2
    je .too_nested
    jb .unterminated
    mov rsi, [rbp - FF_STOP]
    mov rdx, [rbp - FF_LBASE]
    mov r9, rbx
    call fs_walk                        ; rsi = lines down, rdx = its beginning
    cmp qword [rbp - FF_UNTERM], 4
    je .spec_cut_off
    mov ecx, [rbp - FF_LINE]
    add ecx, esi
    mov r9d, ecx
    mov rsi, [rbp - FF_STOP]
    mov r8, rsi
    sub r8, rdx
    mov r10d, r8d
.stop_word:
    inc r10d                            ; a name is one token
    movzx eax, byte [rsi]
    call fs_is_ident_cont
    test eax, eax
    jz .stop_span
    inc rsi
    cmp rsi, [rbp - FF_END]
    jae .stop_span
    movzx eax, byte [rsi]
    call fs_is_ident_cont
    test eax, eax
    jnz .stop_word
.stop_span:
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    CSTRING rdx, "f-string: expecting '}', or format specs"
    call comp_error_span
    jmp .fail
.spec_cut_off:
    ; CPython's tokenizer says this, of the f-string's first character.
    mov r12d, [rbp - FF_LINE]
    add r12d, esi
    call comp_msg_start
    mov [rbp - FF_STOP], rax
    mov rdi, rax
    CSTRING rsi, "unterminated f-string literal (detected at line "
    call comp_msg_cstr
    mov rdi, rax
    mov esi, r12d
    extern comp_msg_i64
    call comp_msg_i64
    mov rdi, rax
    CSTRING rsi, ")"
    call comp_msg_cstr
    mov rdx, [rbp - FF_STOP]
    mov ecx, [rbp - FF_LINE]
    mov r8d, [rbp - FF_LINE + 4]        ; where the token is, packed with it
    mov r9d, ecx
    mov r10d, r8d
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    call comp_error_span
    jmp .fail
.too_nested:
    mov rdi, rbx
    CSTRING rsi, "too many nested f-strings"
    call par_syntax_error
    jmp .fail

.expr_lex_fail:
    mov rdi, [rbx + Comp.err + CompErr.msg]
    test rdi, rdi
    jz .fail
    CSTRING rsi, "invalid syntax"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    jnz .fail
    mov rax, [rbx + Comp.tokens + Buf.len]
    cmp rax, [rbp - FF_OLDTC]
    jbe .expr_lex_start_err
    CSTRING rax, "f-string: expecting '=', or '!', or ':', or '}'"
    mov [rbx + Comp.err + CompErr.msg], rax
    jmp .fail
.expr_lex_start_err:
    CSTRING rax, "f-string: expecting a valid expression after '{'"
    mov [rbx + Comp.err + CompErr.msg], rax
    jmp .fail

.expr_lambda_err:
    mov rdi, rbx
    CSTRING rsi, "f-string: lambda expressions are not allowed without parentheses"
    call par_syntax_error
    jmp .expr_restore_fail

.expr_doublestar_err:
    mov rdi, rbx
    CSTRING rsi, "f-string: expecting a valid expression after '{'"
    call par_syntax_error
    jmp .expr_restore_fail

.expr_empty_restore:
    mov rdx, [rbp - FF_SAVE]
    mov [rbx + Comp.tok_idx], edx
    cmp qword [rbp - FF_UNTERM], 0
    jne .unterminated
    jmp .empty_expr

.expr_failed:
    ; Upgrade generic parser errors inside a field expression to CPython's
    ; f-string message (e.g. f'{.}', f'{+;}', f'{+ lambda:None}', f'{3:{{>10}').
    mov rdi, [rbx + Comp.err + CompErr.msg]
    test rdi, rdi
    jz .expr_restore_fail
    CSTRING rsi, "invalid syntax"
    call ap_strcmp
    test eax, eax
    jnz .expr_restore_fail
.expr_upgrade_msg:
    CSTRING rax, "f-string: expecting a valid expression after '{'"
    mov [rbx + Comp.err + CompErr.msg], rax
.expr_restore_fail:
    mov rdx, [rbp - FF_SAVE]
    mov [rbx + Comp.tok_idx], edx
    jmp .fail

.expr_ok:
    mov rdx, [rbp - FF_SAVE]
    mov [rbx + Comp.tok_idx], edx

    ; --- `{x=}` prefixes the source text of the expression ---
    cmp qword [rbp - FF_DEBUG], 0
    je .no_debug
    ; Restore this field's cut decision: a nested `=` field may have
    ; overwritten Comp.fstr_cut while the expression was parsed.
    mov eax, [rbp - FF_CUT]
    mov [rbx + Comp.fstr_cut], eax
    mov rdi, rbx
    mov rsi, [rbp - FF_ESTART]
    mov rdx, [rbp - FF_EEND]
    mov rcx, [rbp - FF_LINE]
    mov r8, [rbp - FF_WSEND]
    mov r9, [rbp - FF_LBASE]
    mov r10, [rbp - FF_START_TOK]
    call par_fstring_debug_text
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    cmp qword [rbp - FF_CONV], 0
    jne .no_debug
    ; `=` implies !r only when there is no format spec.  With one, CPython
    ; formats the value itself: f"{x=:.2f}" is x=1.50, where repr()ing first
    ; hands ".2f" a str and raises.
    cmp qword [rbp - FF_SSTART], 0
    jne .no_debug
    mov qword [rbp - FF_CONV], 2        ; `{x=}` implies !r
.no_debug:

    ; --- the format spec, itself an f-string ---
    cmp qword [rbp - FF_SSTART], 0
    je .build
    mov rdi, rbx
    call ast_mark
    mov r12, rax
    mov rdi, rbx
    mov rsi, [rbp - FF_SSTART]
    mov rdx, [rbp - FF_SEND]
    mov rcx, [rbp - FF_LINE]
    mov r8, [rbp - FF_LBASE]
    call par_fstring_spec
    test eax, eax
    jz .fail
    mov rdi, [rbp - FF_LINE]
    mov rsi, [rbp - FF_SSTART]
    dec rsi                             ; the spec begins at its ':'
    mov rdx, [rbp - FF_LBASE]
    mov r9, rbx
    call fs_pos
    mov rdi, rbx
    mov esi, AST_JOINEDSTR
    mov rdx, rax
    mov rcx, r12
    call par_finish_list
    test rax, rax
    jz .fail
    mov [rbp - FF_SPEC], rax
    mov rdi, rbx
    mov esi, eax
    mov rdx, [rbp - FF_LINE]
    mov rcx, [rbp - FF_SEND]            ; up to, not past, the closing '}'
    mov r8, [rbp - FF_LBASE]
    call fs_end

.build:
    mov rdi, [rbp - FF_LINE]
    mov rsi, [rbp - FF_FSTART]
    mov rdx, [rbp - FF_LBASE]
    mov r9, rbx
    call fs_pos
    mov rcx, rax
    mov rdi, rbx
    mov esi, AST_FORMATTEDVALUE
    mov rdx, [rbp - FF_CONV]
    mov r8, [rbp - FF_EXPR]
    mov r9, [rbp - FF_SPEC]
    call ast_make
    test rax, rax
    jz .ret
    mov [rbp - FF_NODE], rax
    mov rdi, rbx
    mov esi, eax
    mov rdx, [rbp - FF_LINE]
    mov rcx, [rbp - FF_FEND]
    mov r8, [rbp - FF_LBASE]
    call fs_end
    mov rax, [rbp - FF_NODE]
    jmp .ret

.too_deep:
    mov rdi, rbx
    CSTRING rsi, "f-string: expressions nested too deeply"
    call par_syntax_error
    jmp .fail
.empty_expr:
    call comp_msg_start
    push rax
    sub rsp, 8
    mov rdi, rax
    CSTRING rsi, "f-string: valid expression required before '"
    call comp_msg_cstr
    mov rcx, [rbp - FF_DELIM]
    mov byte [rax], cl
    mov byte [rax + 1], 0x27            ; closing single quote
    mov byte [rax + 2], 0
    add rsp, 8
    pop rdx                             ; rdx = message
    ; Compute exact (lineno, col) of the delimiter at FF_EEND
    mov r12, [rbp - FF_EEND]
    mov rcx, [rbp - FF_LINE]
    mov r8, [rbp - FF_LBASE]
    mov rsi, [rbp - FF_FSTART]
.ee_pos:
    cmp rsi, r12
    jae .ee_have_pos
    cmp byte [rsi], 10
    jne .ee_next
    inc rcx
    lea r8, [rsi + 1]
.ee_next:
    inc rsi
    jmp .ee_pos
.ee_have_pos:
    mov rax, r12
    sub rax, r8
    mov r8d, eax                        ; col of delimiter
    mov r9d, ecx                        ; end_lineno = lineno
    lea r10d, [r8d + 1]                 ; end_col = col + 1
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    call comp_error_span
    jmp .fail
.unterminated:
    mov rdi, rbx
    CSTRING rsi, "f-string: expecting '}'"
    call par_syntax_error
    jmp .fail
.bad_conv:
    mov rdi, rbx
    CSTRING rsi, "f-string: invalid conversion character"
    call par_syntax_error
.fail:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_fstring_field

;; Helper: fs_is_ident_start(eax = byte) -> eax = 1/0
DEF_FUNC_BARE_LOCAL fs_is_ident_start
    cmp al, 0x80
    jae .yes
    cmp al, '_'
    je .yes
    or al, 0x20
    cmp al, 'a'
    jb .no
    cmp al, 'z'
    ja .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC fs_is_ident_start

;; Helper: fs_is_ident_cont(eax = byte) -> eax = 1/0
DEF_FUNC_BARE_LOCAL fs_is_ident_cont
    cmp al, '0'
    jb .chk_start
    cmp al, '9'
    jbe .yes
.chk_start:
    jmp fs_is_ident_start
.yes:
    mov eax, 1
    ret
END_FUNC fs_is_ident_cont

;; fs_skip_blanks(rdi = where, rsi = the end) -> rdi = the first byte that is
;;   no blank, eax = that byte; or rdi = rsi, eax = -1, and edx = 1 when it was
;;   in a comment that the end came
;; Clobbers: rax, rdx, rdi
;; Blanks are spaces, tabs, newlines, form feeds, lines continued by a
;; backslash, and comments: what the tokenizer passes over in a field.
DEF_FUNC_BARE fs_skip_blanks
.next:
    xor edx, edx
    cmp rdi, rsi
    jae .at_end
    movzx eax, byte [rdi]
    cmp al, ' '
    je .step
    cmp al, '#'
    je .comment
    cmp al, 92
    je .continued
    cmp al, 11
    je .found                   ; a vertical tab is none
    lea edx, [rax - 9]
    cmp edx, 13 - 9             ; tab, newline, form feed, return
    ja .found
.step:
    inc rdi
    jmp .next
.continued:
    lea rdx, [rdi + 1]
    cmp rdx, rsi
    jae .found
    cmp byte [rdx], 10
    jne .found
    add rdi, 2
    jmp .next
.comment:
    inc rdi
    cmp rdi, rsi
    jae .in_comment
    cmp byte [rdi], 10
    jne .comment
    jmp .step
.in_comment:
    mov edx, 1
.at_end:
    mov eax, -1
.found:
    ret
END_FUNC fs_skip_blanks

;; fs_span_is_empty(rdi = start, rsi = end) -> eax = 1 when it is all blanks
DEF_FUNC_LOCAL fs_span_is_empty
    call fs_skip_blanks
    cmp eax, -1
    sete al
    movzx eax, al
    leave
    ret
END_FUNC fs_span_is_empty

;; ============================================================================
;; par_fstring_spec(Comp *c, const char *start, const char *end, int line,
;;                  const char *line_start)
;;   -> rax = 1 ok, 0 error
;; A format spec is itself an f-string: `f"{x:{width}}"` is legal.  The pieces
;; go onto the pending list the caller opened.
;; ============================================================================
FSP_P     equ 16
FSP_END   equ 24
FSP_LINE  equ 32
FSP_LBASE equ 40
FSP_PSTART equ 48
FSP_NODE  equ 56
FSP_BUF   equ 88
FSP_LOOSE equ 96          ; whether there has been a newline: then blanks go
FSP_FRAME equ 104         ; + 3 pushes = 128
DEF_FUNC_LOCAL par_fstring_spec, FSP_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - FSP_P], rsi
    mov [rbp - FSP_PSTART], rsi
    mov [rbp - FSP_END], rdx
    mov [rbp - FSP_LINE], rcx
    mov [rbp - FSP_LBASE], r8
    mov qword [rbp - FSP_LOOSE], 0
    lea rdi, [rbp - FSP_BUF]
    mov esi, 1
    call buf_init
.scan:
    mov r12, [rbp - FSP_P]
    cmp r12, [rbp - FSP_END]
    jae .flush_last
    movzx eax, byte [r12]
    cmp al, '{'
    je .field
    cmp al, 92
    je .spec_escape
    cmp al, 10
    je .spec_newline
.spec_byte:
    lea rdi, [rbp - FSP_BUF]
    mov esi, eax
    call buf_push_u8
    inc qword [rbp - FSP_P]
    jmp .scan
.spec_newline:
    ; par_fstring_field let one through between single quotes: what is blank
    ; from there to each field that follows is no part of the spec.
    test dword [rbx + Comp.fstr_mode], FSM_ONE_LINE
    jz .spec_byte
    call .flush
    test eax, eax
    jz .fail
    mov qword [rbp - FSP_LOOSE], 1
.spec_blank:
    mov r12, [rbp - FSP_P]
    cmp r12, [rbp - FSP_END]
    jae .flush_last
    cmp byte [r12], '{'
    je .scan
    inc qword [rbp - FSP_P]
    jmp .spec_blank
.spec_escape:
    ; CPython decodes the escapes of a spec in a raw f-string too.  Before a brace, the spec's own '}' among them, it is no escape.
    lea rax, [r12 + 1]
    cmp rax, [rbp - FSP_END]
    jae .spec_esc_brace
    movzx edx, byte [rax]
    cmp dl, '{'
    je .spec_esc_brace
    cmp dl, '}'
    jne .spec_esc_one
.spec_esc_brace:
    test dword [rbx + Comp.fstr_mode], FSM_RAW
    jnz .spec_esc_kept
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - FSP_LINE]
    mov rcx, [rbp - FSP_LBASE]
    call fs_warn_brace
.spec_esc_kept:
    mov eax, 92
    jmp .spec_byte
.spec_esc_one:
    mov rdi, rbx
    lea rsi, [rbp - FSP_BUF]
    mov rdx, r12
    inc rdx
    mov rcx, [rbp - FSP_END]
    cmp byte [rdx], 'N'
    jne .spec_esc_to
    test dword [rbx + Comp.fstr_mode], FSM_RAW
    jz .spec_esc_to
    lea rcx, [rdx + 1]                  ; the brace of a raw one is a field's
.spec_esc_to:
    xor r8d, r8d
    mov r9, [rbp - FSP_PSTART]
    mov dword [rbx + Comp.esc_unicode], 1
    call par_escape_one
    mov dword [rbx + Comp.esc_unicode], 0
    test rax, rax
    jz .fail
    mov [rbp - FSP_P], rax
    jmp .scan
.field:
    call .flush
    test eax, eax
    jz .fail
    inc qword [rbp - FSP_P]
    inc dword [rbx + Comp.fspec_depth]
    mov rdi, rbx
    xor esi, esi
    lea rdx, [rbp - FSP_P]
    mov rcx, [rbp - FSP_END]
    mov r8, [rbp - FSP_LINE]
    mov r9, [rbp - FSP_LBASE]
    call par_fstring_field
    mov dword [rbx + Comp.str_warned], 0    ; and another begins
    dec dword [rbx + Comp.fspec_depth]
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_push
    mov rax, [rbp - FSP_P]
    mov [rbp - FSP_PSTART], rax
    cmp qword [rbp - FSP_LOOSE], 0
    jne .spec_blank
    jmp .scan
.flush_last:
    call .flush
    test eax, eax
    jz .fail
    lea rdi, [rbp - FSP_BUF]
    call buf_free
    mov eax, 1
    jmp .ret

.flush:
    sub rsp, 8
    cmp qword [rbp - FSP_BUF + Buf.len], 0
    je .flush_none
    mov rdi, [rbp - FSP_BUF + Buf.data]
    mov rsi, [rbp - FSP_BUF + Buf.len]
    call comp_intern
    test rax, rax
    jz .flush_fail
    mov rdi, rbx
    mov rsi, rax
    call ast_obj
    mov [rbp - FSP_NODE], rax
    mov rdi, [rbp - FSP_LINE]
    mov rsi, [rbp - FSP_PSTART]
    mov rdx, [rbp - FSP_LBASE]
    mov r9, rbx
    call fs_pos
    mov rcx, rax
    mov r8, [rbp - FSP_NODE]
    mov rdi, rbx
    mov esi, AST_CONST
    xor edx, edx
    xor r9d, r9d
    call ast_make
    mov [rbp - FSP_NODE], rax
    mov rdi, rbx
    mov esi, eax
    mov rdx, [rbp - FSP_LINE]
    mov rcx, [rbp - FSP_P]
    mov r8, [rbp - FSP_LBASE]
    call fs_end
    mov rdi, rbx
    mov rsi, [rbp - FSP_NODE]
    call ast_push
    mov qword [rbp - FSP_BUF + Buf.len], 0
.flush_none:
    mov eax, 1
    add rsp, 8
    ret
.flush_fail:
    xor eax, eax
    add rsp, 8
    ret

.fail:
    lea rdi, [rbp - FSP_BUF]
    call buf_free
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_fstring_spec

;; ============================================================================
;; par_fstring_debug_text(Comp *c, const char *start, const char *end,
;;                        int line, const char *wsend, const char *line_start)
;;   -> rax = an AST_CONST holding "<source>=", or 0
;; What `f"{x=}"` prints before the value: the source without its comments.
;; r10 = the first of the tokens the expression was read as.
;; ============================================================================
FD_START equ 16
FD_END   equ 24
FD_LINE  equ 32
FD_WSEND equ 40           ; end of the spaces after the `=`
FD_LBASE equ 48           ; where the f-string's line begins
FD_NODE  equ 56
FD_TOK   equ 64
FD_BUF   equ 96           ; a Buf lives here, so it comes last
FD_DEPTH equ 128          ; bracket depth, for the `!`/`:` cut
FD_CUT   equ 136          ; buf length at the cut, or -1
FD_TOKPTR equ 144         ; current token pointer
DEF_FUNC_LOCAL par_fstring_debug_text, 160    ; the Buf at FD_BUF is 32 of it
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - FD_START], rsi
    mov [rbp - FD_END], rdx
    mov [rbp - FD_LINE], rcx
    mov [rbp - FD_WSEND], r8
    mov [rbp - FD_LBASE], r9
    mov [rbp - FD_TOK], r10
    lea rdi, [rbp - FD_BUF]
    mov esi, 1
    call buf_init
    mov r12, [rbp - FD_START]
    mov qword [rbp - FD_DEPTH], 0
    mov qword [rbp - FD_CUT], -1
    ; Token pointer for the expression's first token: string and
    ; f-string tokens are skipped whole, so a `!` or `:` inside one
    ; never cuts and a `#` inside one still does.
    mov rax, [rbp - FD_TOK]
    shl rax, TOKEN_SHIFT
    add rax, [rbx + Comp.tokens + Buf.data]
    mov [rbp - FD_TOKPTR], rax
.copy:
    cmp r12, [rbp - FD_END]
    jae .finish
    ; Advance past tokens r12 has left, then test whether r12 is inside
    ; a string or f-string token.
    mov rax, [rbp - FD_TOKPTR]
.adv_tok:
    cmp word [rax + Token.kind], TOK_ENDMARKER
    je .scan_byte
    lea rdx, [rax + Token.start]
    mov ecx, [rax + Token.len]
    add rdx, rcx
    cmp r12, rdx
    jb .scan_byte
    add rax, Token_size
    mov [rbp - FD_TOKPTR], rax
    jmp .adv_tok
.scan_byte:
    cmp word [rax + Token.kind], TOK_STRING
    je .in_token
    cmp word [rax + Token.kind], TOK_FSTRING
    jne .scan_plain
.in_token:
    mov rdx, r12
    sub rdx, [rax + Token.start]
    mov ecx, [rax + Token.len]
    cmp rdx, rcx
    jae .scan_plain
    ; Inside a string token: copy verbatim, except a `#` cuts.
    movzx esi, byte [r12]
    cmp sil, '#'
    je .cut_hash
    jmp .copy_byte
.scan_plain:
    movzx esi, byte [r12]
    cmp sil, '#'
    je .cut_hash
    cmp sil, '('
    je .open_bracket
    cmp sil, '['
    je .open_bracket
    cmp sil, '{'
    je .open_bracket
    cmp sil, ')'
    je .close_bracket
    cmp sil, ']'
    je .close_bracket
    cmp sil, '}'
    je .close_bracket
    cmp sil, '!'
    je .maybe_cut
    cmp sil, ':'
    je .maybe_cut
    jmp .copy_byte
.maybe_cut:
    cmp dword [rbx + Comp.fstr_cut], 0
    je .copy_byte
    cmp qword [rbp - FD_DEPTH], 0
    jne .copy_byte
    ; Record the cut: the last top-level `!` wins, and a `:` sets it
    ; only when no `!` has yet.  Keep copying; the cut is applied at
    ; the end.
    cmp sil, ':'
    jne .cut_bang
    cmp qword [rbp - FD_CUT], -1
    jne .copy_byte
.cut_bang:
    mov rax, [rbp - FD_BUF + Buf.len]
    mov [rbp - FD_CUT], rax
    jmp .copy_byte
.open_bracket:
    inc qword [rbp - FD_DEPTH]
    jmp .copy_byte
.close_bracket:
    cmp qword [rbp - FD_DEPTH], 0
    je .copy_byte
    dec qword [rbp - FD_DEPTH]
.copy_byte:
    lea rdi, [rbp - FD_BUF]
    call buf_push_u8
    inc r12
    jmp .copy
.cut:
    jmp .ws_done
.cut_hash:
    ; Skip the comment to the newline; an `=` past it is still a marker.
    inc r12
    cmp r12, [rbp - FD_END]
    jae .cut
    cmp byte [r12], 10
    jne .cut_hash
    ; The newline itself is part of the text.
    movzx esi, byte [r12]
    jmp .copy_byte
.finish:
    ; A recorded cut truncates the text and drops the `=`.
    cmp qword [rbp - FD_CUT], -1
    je .done
    mov rax, [rbp - FD_CUT]
    mov [rbp - FD_BUF + Buf.len], rax
    jmp .ws_done
.done:
    lea rdi, [rbp - FD_BUF]
    mov esi, '='
    call buf_push_u8
    ; ...and the whitespace/newlines that followed it, skipping #...\n comments.
    mov r12, [rbp - FD_END]
    inc r12
.copy_ws:
    cmp r12, [rbp - FD_WSEND]
    jae .ws_done
    movzx esi, byte [r12]
    cmp sil, '#'
    je .skip_ws_comment
    lea rdi, [rbp - FD_BUF]
    call buf_push_u8
    inc r12
    jmp .copy_ws
.skip_ws_comment:
    inc r12
    cmp r12, [rbp - FD_WSEND]
    jae .ws_done
    cmp byte [r12], 10
    jne .skip_ws_comment
    jmp .copy_ws
.ws_done:
    mov rdi, [rbp - FD_BUF + Buf.data]
    mov rsi, [rbp - FD_BUF + Buf.len]
    call comp_intern
    test rax, rax
    jz .fail
    mov rdi, rbx
    mov rsi, rax
    call ast_obj
    mov r8, rax
    mov [rbp - FD_NODE], rax
    ; The text CPython emits for `{x=}` is at the expression, not at the
    ; string: it spans `x=` and whatever spaces follow, which is exactly the
    ; source this copied.
    mov rdi, [rbp - FD_LINE]
    mov rsi, [rbp - FD_START]
    mov rdx, [rbp - FD_LBASE]
    mov r9, rbx
    call fs_pos
    mov rcx, rax
    mov r8, [rbp - FD_NODE]
    mov rdi, rbx
    mov esi, AST_CONST
    xor edx, edx
    xor r9d, r9d
    call ast_make
    mov r12, rax
    mov rdi, rbx
    mov esi, eax
    mov rdx, [rbp - FD_LINE]
    mov rcx, [rbp - FD_WSEND]
    mov r8, [rbp - FD_LBASE]
    call fs_end
    lea rdi, [rbp - FD_BUF]
    call buf_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.fail:
    lea rdi, [rbp - FD_BUF]
    call buf_free
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC par_fstring_debug_text
