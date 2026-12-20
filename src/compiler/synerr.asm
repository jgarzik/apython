; synerr.asm - CPython's words for a source that does not parse
;
; The parser in parse.asm decides what is Python; it stops where it can go no
; further, which is seldom what CPython complains of.  CPython parses a source
; that fails a second time with rules added that match mistakes, and its
; messages, and the places they point at, come out of the order in which it
; tries them.  So a source parse.asm has refused is run here through the same
; grammar, synerr.gram, the same way, and what that finds replaces the error.
; Nothing here runs for a source that compiles.
;
; The grammar is a table (synerr_tables.asm) of rules made of four-byte
; instructions, and syn_body executes one rule.  A rule answers with a SynNode,
; which is no syntax tree: it holds what the messages ask about, and no more.
; Nodes, memos and lists come out of one Arena, emptied after each statement
; at the top of the file.
;
; What is here can also find nothing wrong, as some errors are the compiler's
; own: a limit, a string that does not decode.  Then the first error stands.
;
; Functions named syn_* take the Syn in rbx and preserve it.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "compiler.inc"
%include "tokenizer.inc"
%include "synerr.inc"

extern ap_free
extern ap_malloc
extern ap_memcpy
extern arena_alloc
extern arena_free
extern arena_init
extern buf_free
extern buf_init
extern buf_reserve
extern ce_str_utf8_replace
extern comp_filename_is_file
extern comp_msg_i64
extern comp_msg_start
extern exc_IndentationError_type
extern exc_SyntaxError_type
extern exc_TabError_type
extern lex_keyword
extern lex_soft
extern obj_decref
extern se_code
extern se_messages
extern se_r_eval
extern se_r_interactive
extern se_r_statement
extern se_rules
extern tk_source_free
extern tk_source_new
extern tk_source_next

section .data
; 1 while the program is compiled from its file, which CPython reads line by
; line where compile() is given a string.  Only the main thread does that.
global syn_source_is_file
syn_source_is_file: db 0
section .text

; How deeply rules may call each other.  CPython's parser stops at the same
; depth, with a MemoryError; here the parser's own error stands.
SYN_MAX_LEVEL equ 4000
SYN_TEXT_MAX  equ TS_ERRBUF_SIZE - 128  ; of what a message has put in it

struc SynTok
    .type:       resd 1         ; TK_*, or SE_KEYWORD + TOK_*
    .soft:       resd 1         ; TF_SOFT_* of a name
    .level:      resd 1         ; brackets open after it
    .lineno:     resd 1
    .col:        resd 1         ; in bytes; -1 for a token with no text
    .end_lineno: resd 1
    .end_col:    resd 1
    .len:        resd 1
    .start:      resq 1
    .memo:       resq 1         ; SynMemo list, of what begins at this token
endstruc

struc SynNode
    .kind:       resd 1         ; SEK_*
    .start:      resd 1         ; its first token and its last
    .end:        resd 1
    .pad:        resd 1
    .a:          resq 1         ; its parts; a SEQ's first SynCell
    .b:          resq 1         ; a SEQ's last SynCell
endstruc

struc SynCell
    .item:       resq 1
    .next:       resq 1
endstruc

struc SynMemo
    .rule:       resd 1
    .end:        resd 1         ; the token after it
    .node:       resq 1         ; 0 when the rule does not match here
    .next:       resq 1
endstruc

struc Syn
    .comp:       resq 1
    .it:         resq 1         ; TokIter*
    .src:        resq 1         ; the source, owned
    .srclen:     resq 1
    .toks:       resb Buf_size  ; SynTok[]: all that has been read
    .arena:      resb Arena_size
    .err:        resb CompErr_size
    .pos:        resd 1         ; the next token to match
    .error:      resd 1         ; 1 = every rule fails from here on
    .raised:     resd 1         ; 1 = .err is set
    .invalid:    resd 1         ; 1 = the invalid_ rules are on
    .level:      resd 1
    .giveup:     resd 1         ; 1 = no answer to be had
    .started:    resd 1         ; a token has been read since the last newline
                                ; that was put in (SINGLE)
    .pad:        resd 1
endstruc

; The SynTok numbered %2 into %1, both 64-bit registers and %1 not %2.
%macro SYN_TOK 2
    imul %1, %2, SynTok_size
    add %1, [rbx + Syn.toks + Buf.data]
%endmacro

%macro SYN_LAST_TOK 1           ; %1 = the last SynTok read
    mov %1, [rbx + Syn.toks + Buf.len]
    dec %1
    imul %1, %1, SynTok_size
    add %1, [rbx + Syn.toks + Buf.data]
%endmacro

section .rodata
align 8
syn_names:                      ; what CPython calls a node of each SEK_* kind
    dq .n0, .n0, .n1, .n0, .n0, .n2, .n3, .n4
    dq .n5, .n0, .n0, .n0, .n0, .n6, .n7, .n8
    dq .n9, .n0, .n10, .n11, .n12, .n13, .n14, .n15
    dq .n16, .n17, .n18, .n19, .n20, .n21, .n22, .n23
    dq .n24, .n25, .n0
.n0:  db "expression", 0
.n1:  db "name", 0
.n2:  db "starred", 0
.n3:  db "list", 0
.n4:  db "tuple", 0
.n5:  db "comparison", 0
.n6:  db "attribute", 0
.n7:  db "subscript", 0
.n8:  db "lambda", 0
.n9:  db "function call", 0
.n10: db "generator expression", 0
.n11: db "yield expression", 0
.n12: db "await expression", 0
.n13: db "list comprehension", 0
.n14: db "set comprehension", 0
.n15: db "dict comprehension", 0
.n16: db "dict literal", 0
.n17: db "set display", 0
.n18: db "f-string expression", 0
.n19: db "literal", 0
.n20: db "None", 0
.n21: db "False", 0
.n22: db "True", 0
.n23: db "ellipsis", 0
.n24: db "conditional expression", 0
.n25: db "named expression", 0
align 8
syn_ops:
    dq syn_body.op_fail, syn_body.op_alt, syn_body.op_alt_invalid
    dq syn_body.op_tok, syn_body.op_rule, syn_body.op_opt_tok
    dq syn_body.op_opt_rule, syn_body.op_star, syn_body.op_plus
    dq syn_body.op_gather, syn_body.op_fail, syn_body.op_and_tok
    dq syn_body.op_not_tok, syn_body.op_and_rule, syn_body.op_not_rule
    dq syn_body.op_force, syn_body.op_cut, syn_body.op_soft
    dq syn_body.op_and_soft, syn_body.op_ret, syn_body.op_node
    dq syn_body.op_error, syn_body.op_call
syn_calls:
    dq syn_c_target, syn_c_target, syn_c_target, syn_c_legacy
    dq syn_c_forgot_comma, syn_c_bare_genexp, syn_c_positional_after
    dq syn_c_barry, syn_c_conversion, syn_c_typevar, syn_c_typevar
    dq syn_c_number, syn_c_number, syn_c_string, syn_c_strings
    dq syn_c_or_pattern, syn_c_formatted
align 8
syn_dummy:                      ; a SynNode nothing asks about
    times SynNode_size db 0

section .text

;; ============================================================================
;; syn_alloc(rdi = bytes) -> rax = that much of the arena
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_alloc
    mov rsi, rdi
    lea rdi, [rbx + Syn.arena]
    jmp arena_alloc
END_FUNC syn_alloc

;; ============================================================================
;; syn_node(edi = SEK_*, esi = its first token, edx = its last, rcx, r8 = its
;;   parts) -> rax = a SynNode
;; ============================================================================
SYD_KIND  equ 8
SYD_START equ 16
SYD_END   equ 24
SYD_A     equ 32
SYD_B     equ 40
SYD_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL syn_node, SYD_FRAME
    mov [rbp - SYD_KIND], rdi
    mov [rbp - SYD_START], rsi
    mov [rbp - SYD_END], rdx
    mov [rbp - SYD_A], rcx
    mov [rbp - SYD_B], r8
    mov edi, SynNode_size
    call syn_alloc
    mov ecx, [rbp - SYD_KIND]
    mov [rax + SynNode.kind], ecx
    mov ecx, [rbp - SYD_START]
    mov [rax + SynNode.start], ecx
    mov ecx, [rbp - SYD_END]
    mov [rax + SynNode.end], ecx
    mov rcx, [rbp - SYD_A]
    mov [rax + SynNode.a], rcx
    mov rcx, [rbp - SYD_B]
    mov [rax + SynNode.b], rcx
    leave
    ret
END_FUNC syn_node

;; ============================================================================
;; syn_chars(rdi = a line, rsi = its length, rdx = bytes) -> rax = how many
;;   characters begin in that many, where one past the end is one character
;; Clobbers: rax, rcx, rdx, r8
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_chars
    xor eax, eax
    cmp rdx, rsi
    jbe .count
    mov rdx, rsi
    mov eax, 1
.count:
    xor ecx, ecx
.next:
    cmp rcx, rdx
    jae .done
    movzx r8d, byte [rdi + rcx]
    and r8d, 0xC0
    inc rcx
    cmp r8d, 0x80
    je .next
    inc rax
    jmp .next
.done:
    ret
END_FUNC syn_chars

;; ============================================================================
;; syn_line(edi = line number) -> rax = what an error there shows, rdx = its
;;   length
;;
;; A line of a file comes with its newline if it has one, as CPython reads it
;; again.  Else the line still being scanned does, and one before it does not.
;; ============================================================================
SYL_LINE  equ 8
SYL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL syn_line, SYL_FRAME
    mov [rbp - SYL_LINE], rdi
    xor esi, esi                ; 1 = with its newline
    mov rcx, [rbx + Syn.comp]
    cmp dword [rcx + Comp.mode], CMODE_EXEC
    jne .not_file
    mov rdi, [rcx + Comp.filename]
    call comp_filename_is_file
    mov esi, eax
    test eax, eax
    jnz .scan
.not_file:
    mov rcx, [rbx + Syn.it]
    cmp byte [rel syn_source_is_file], 0
    jne .scan                   ; standard input
    mov eax, [rcx + TokIter.lineno]
    cmp eax, [rbp - SYL_LINE]
    jg .scan
    mov rdx, [rcx + TokIter.inp]
    cmp rdx, [rcx + TokIter.buf]
    jbe .scan
    mov rax, [rcx + TokIter.line_start]
    sub rdx, rax
    leave
    ret
.scan:
    mov rax, [rbx + Syn.src]
    mov r8, [rbx + Syn.srclen]
    add r8, rax                 ; the end
    mov ecx, [rbp - SYL_LINE]
.skip:
    dec ecx
    jle .found
.find:
    cmp rax, r8
    jae .found
    inc rax
    cmp byte [rax - 1], 10
    jne .find
    jmp .skip
.found:
    mov rdx, rax
.measure:
    cmp rdx, r8
    jae .measured
    cmp byte [rdx], 10
    je .newline
    inc rdx
    jmp .measure
.newline:
    mov rcx, rdx
    sub rcx, [rbx + Syn.src]
    mov r8, [rbx + Syn.comp]
    cmp rcx, [r8 + Comp.srclen]
    jae .measured               ; syn_explain added it
    add rdx, rsi
.measured:
    sub rdx, rax
    leave
    ret
END_FUNC syn_line

;; ============================================================================
;; syn_record(rdi = exception type, rsi = message, edx = line, ecx = column,
;;   r8d = last line, r9d = last column, rax, r10 = the line's text and its
;;   length) -> nothing, with .err set to just that, in place of any other
;; ============================================================================
DEF_FUNC_LOCAL syn_record
    mov [rbx + Syn.err + CompErr.type], rdi
    mov [rbx + Syn.err + CompErr.msg], rsi
    mov [rbx + Syn.err + CompErr.lineno], edx
    mov [rbx + Syn.err + CompErr.col], ecx
    mov [rbx + Syn.err + CompErr.end_lineno], r8d
    mov [rbx + Syn.err + CompErr.end_col], r9d
    mov dword [rbx + Syn.err + CompErr.set], 1
    mov dword [rbx + Syn.err + CompErr.exact], 1
    mov dword [rbx + Syn.raised], 1
    mov dword [rbx + Syn.error], 1
    mov rdi, rax
    mov rsi, r10
    call ce_str_utf8_replace
    mov rdi, [rbx + Syn.err + CompErr.text]
    mov [rbx + Syn.err + CompErr.text], rax
    test rdi, rdi
    jz .out
    call obj_decref
.out:
    leave
    ret
END_FUNC syn_record

;; ============================================================================
;; syn_raise(rdi = exception type, rsi = message, edx = line, ecx = column,
;;   r8d = last line, r9d = last column) -> rax = 0, with .err set unless it
;;   was.  Columns count bytes from 1; 0 and -1 stand for themselves.
;; ============================================================================
SYR_TYPE  equ 8
SYR_MSG   equ 16
SYR_LINE  equ 24
SYR_COL   equ 32
SYR_ENDL  equ 40
SYR_END   equ 48
SYR_TEXT  equ 56
SYR_LEN   equ 64
SYR_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL syn_raise, SYR_FRAME
    cmp dword [rbx + Syn.raised], 0
    jne .out
    mov [rbp - SYR_TYPE], rdi
    mov [rbp - SYR_MSG], rsi
    mov [rbp - SYR_LINE], rdx
    mov [rbp - SYR_COL], rcx
    mov [rbp - SYR_ENDL], r8
    mov [rbp - SYR_END], r9
    mov edi, edx
    call syn_line
    mov [rbp - SYR_TEXT], rax
    mov [rbp - SYR_LEN], rdx
    mov rdi, rax
    mov rsi, rdx
    movsxd rdx, dword [rbp - SYR_COL]
    xor eax, eax
    test rdx, rdx
    jle .have_col
    call syn_chars
.have_col:
    mov [rbp - SYR_COL], rax
    ; CPython measures the last column on the first line too.
    movsxd rdx, dword [rbp - SYR_END]
    mov rax, rdx
    test rdx, rdx
    jle .have_end
    call syn_chars
.have_end:
    mov r9, rax
    mov r8, [rbp - SYR_ENDL]
    mov rcx, [rbp - SYR_COL]
    mov rdx, [rbp - SYR_LINE]
    mov rsi, [rbp - SYR_MSG]
    mov rdi, [rbp - SYR_TYPE]
    mov rax, [rbp - SYR_TEXT]
    mov r10, [rbp - SYR_LEN]
    call syn_record
.out:
    xor eax, eax
    leave
    ret
END_FUNC syn_raise

;; ============================================================================
;; syn_raise_tok(rdi = exception type, rsi = message, rdx = a SynTok*) ->
;;   rax = 0, with an error at that token
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_raise_tok
    mov rax, rdx
    mov ecx, [rax + SynTok.col]
    inc ecx
    jnz .have_col
    ; A token with no text is where the scan has got to.
    mov rdx, [rbx + Syn.it]
    mov r8, [rdx + TokIter.cur]
    cmp r8, [rdx + TokIter.buf]
    je .have_col
    ; CPython empties its buffer to read the next line of a file, unless a token
    ; has begun, so at the end of one the column is that of an empty buffer.
    cmp byte [rel syn_source_is_file], 0
    je .scanned
    cmp dword [rdx + TokIter.done], TKD_EOF
    jne .scanned
    mov r8, [rdx + TokIter.start]
    test r8, r8
    jz .have_col
    inc r8
    cmp r8, [rdx + TokIter.inp]
    jae .have_col               ; the end itself is not one that has begun
    mov r8, [rdx + TokIter.cur]
.scanned:
    mov rcx, r8
    sub rcx, [rdx + TokIter.line_start]
.have_col:
    mov r9d, [rax + SynTok.end_col]
    lea edx, [r9 + 1]
    cmp r9d, -1
    cmovne r9d, edx
    mov r8d, [rax + SynTok.end_lineno]
    mov edx, [rax + SynTok.lineno]
    jmp syn_raise
END_FUNC syn_raise_tok

;; ============================================================================
;; syn_first(rdi = a SynNode) -> eax = its first token
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_first
    cmp dword [rdi + SynNode.kind], SEK_SEQ
    jne .done
    mov rdi, [rdi + SynNode.a]
    mov rdi, [rdi + SynCell.item]
    jmp syn_first
.done:
    mov eax, [rdi + SynNode.start]
    ret
END_FUNC syn_first

;; ============================================================================
;; syn_last(rdi = a SynNode) -> eax = its last token, where a comprehension's
;;   is that of its last part
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_last
    mov eax, [rdi + SynNode.kind]
    cmp eax, SEK_SEQ
    je .seq
    cmp eax, SEK_COMPREHENSION
    je .comprehension
    mov eax, [rdi + SynNode.end]
    ret
.seq:
    mov rdi, [rdi + SynNode.b]
    mov rdi, [rdi + SynCell.item]
    jmp syn_last
.comprehension:
    mov rax, [rdi + SynNode.b]  ; its conditions, or else what it goes over
    cmp qword [rax + SynNode.a], 0
    jne .take
    mov rax, [rdi + SynNode.a]
.take:
    mov rdi, rax
    jmp syn_last
END_FUNC syn_last

;; ============================================================================
;; syn_raise_at(rsi = message, rdi, rdx = the SynNodes it starts and ends with)
;;   -> rax = 0, with a SyntaxError there
;; ============================================================================
SRA_MSG   equ 8
SRA_FIRST equ 16
SRA_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL syn_raise_at, SRA_FRAME
    mov [rbp - SRA_MSG], rsi
    call syn_first
    mov [rbp - SRA_FIRST], rax
    mov rdi, rdx
    call syn_last
    SYN_TOK r10, rax
    mov eax, [rbp - SRA_FIRST]
    SYN_TOK r11, rax
    mov edx, [r11 + SynTok.lineno]
    mov ecx, [r11 + SynTok.col]
    inc ecx
    mov r8d, [r10 + SynTok.end_lineno]
    mov r9d, [r10 + SynTok.end_col]
    inc r9d
    lea rdi, [rel exc_SyntaxError_type]
    mov rsi, [rbp - SRA_MSG]
    leave
    jmp syn_raise
END_FUNC syn_raise_at

;; ============================================================================
;; syn_raise_from(rdi = a SynNode, rsi = message) -> rax = 0, with a
;;   SyntaxError from there to where the scan has got to
;; ============================================================================
DEF_FUNC_LOCAL syn_raise_from
    call syn_first
    SYN_TOK r11, rax
    mov rdi, [rbx + Syn.it]
    mov edx, [r11 + SynTok.lineno]
    mov ecx, [r11 + SynTok.col]
    inc ecx
    mov r8d, [rdi + TokIter.lineno]
    mov r9, [rdi + TokIter.cur]
    sub r9, [rdi + TokIter.line_start]
    lea rdi, [rel exc_SyntaxError_type]
    leave
    jmp syn_raise
END_FUNC syn_raise_from

;; ============================================================================
;; syn_format(rdi = template, rsi = text for its %s, rdx = the text's length,
;;   rcx = a number for its %d) -> rax = the message, in the thread's buffer
;; ============================================================================
DEF_FUNC_LOCAL syn_format
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    call comp_msg_start
    mov rdi, rax
.next:
    movzx eax, byte [r12]
    inc r12
    test eax, eax
    jz .done
    cmp eax, '%'
    je .insert
    mov [rdi], al
    inc rdi
    jmp .next
.insert:
    movzx eax, byte [r12]
    inc r12
    cmp eax, 'd'
    je .number
    mov rsi, r13
    mov rcx, r14
    cmp rcx, SYN_TEXT_MAX
    jbe .copy
    mov ecx, SYN_TEXT_MAX
.copy:
    rep movsb
    jmp .next
.number:
    mov rsi, r15
    call comp_msg_i64
    mov rdi, rax
    jmp .next
.done:
    mov byte [rdi], 0
    TS_LEA rax, ts_errbuf
    pop r15
    pop r14
    pop r13
    pop r12
    leave
    ret
END_FUNC syn_format

;; ============================================================================
;; syn_take_error() -> nothing, with .err what the tokenizer's own error says,
;;   in place of any other
;; ============================================================================
DEF_FUNC_LOCAL syn_take_error, 8        ; + 1 push = 16, 16-aligned
    push r12
    mov r12, [rbx + Syn.it]
    mov rax, [r12 + TokIter.err_text]
    lea rdi, [rel syn_whole]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call syn_format
    mov rsi, rax
    mov rax, [r12 + TokIter.line_start]
    xor r10d, r10d
.measure:
    movzx ecx, byte [rax + r10]
    test ecx, ecx
    jz .measured
    cmp ecx, 10
    je .measured
    inc r10
    jmp .measure
.measured:
    lea rdi, [rel exc_SyntaxError_type]
    mov edx, [r12 + TokIter.lineno]
    mov r8d, edx
    mov ecx, [r12 + TokIter.err_col]
    mov r9d, [r12 + TokIter.err_end]
    call syn_record
    pop r12
    leave
    ret
END_FUNC syn_take_error

;; ============================================================================
;; syn_unclosed() -> nothing, with a SyntaxError for the last bracket open
;; ============================================================================
DEF_FUNC_LOCAL syn_unclosed, 16 ; + 0 pushes = 16, 16-aligned
    mov rcx, [rbx + Syn.it]
    mov eax, [rcx + TokIter.level]
    lea rsi, [rcx + rax + TokIter.parens - 1]
    lea rdi, [rel syn_never_closed]
    mov edx, 1
    call syn_format
    mov rsi, rax
    mov rdi, [rbx + Syn.it]
    mov eax, [rdi + TokIter.level]
    dec eax
    mov edx, [rdi + TokIter.paren_lines + rax*4]
    mov ecx, [rdi + TokIter.paren_cols + rax*4]
    inc ecx
    mov r8d, edx
    xor r9d, r9d
    lea rdi, [rel exc_SyntaxError_type]
    call syn_raise
    leave
    ret
END_FUNC syn_unclosed

;; ============================================================================
;; syn_token_error() -> nothing, with the error that ended the tokens raised
;; ============================================================================
DEF_FUNC_LOCAL syn_token_error
    mov dword [rbx + Syn.error], 1
    mov rcx, [rbx + Syn.it]
    mov eax, [rcx + TokIter.done]
    cmp qword [rcx + TokIter.err_text], 0
    jne .its_own
    SYN_LAST_TOK rdx
    cmp eax, TKD_EOF
    je .end_of_file
    cmp eax, TKD_DEDENT
    je .dedent
    mov edx, [rcx + TokIter.lineno]
    mov r8d, edx
    xor r9d, r9d
    lea rdi, [rel exc_SyntaxError_type]
    cmp eax, TKD_LINECONT
    je .continuation
    mov ecx, 1
    lea rdi, [rel exc_TabError_type]
    CSTRING rsi, "inconsistent use of tabs and spaces in indentation"
    cmp eax, TKD_TABSPACE
    je .raise
    lea rdi, [rel exc_IndentationError_type]
    CSTRING rsi, "too many levels of indentation"
    cmp eax, TKD_TOODEEP
    je .raise
    mov dword [rbx + Syn.giveup], 1
    jmp .out
.continuation:
    mov rax, [rcx + TokIter.cur]
    sub rax, [rcx + TokIter.buf]
    mov ecx, eax
    CSTRING rsi, "unexpected character after line continuation character"
.raise:
    call syn_raise
    jmp .out
.dedent:
    lea rdi, [rel exc_IndentationError_type]
    CSTRING rsi, "unindent does not match any outer indentation level"
    call syn_raise_tok
    jmp .out
.end_of_file:
    cmp dword [rcx + TokIter.level], 0
    jne .unclosed
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "unexpected EOF while parsing"
    call syn_raise_tok
    jmp .out
.unclosed:
    call syn_unclosed
    jmp .out
.its_own:
    call syn_take_error
.out:
    leave
    ret
END_FUNC syn_token_error

;; ============================================================================
;; syn_fill() -> eax = 0 with one more token read, or -1 with .error set
;; ============================================================================
DEF_FUNC_LOCAL syn_fill, 8      ; + 1 push = 16, 16-aligned
    push r12
    mov rdi, [rbx + Syn.it]
    call tk_source_next
    mov r12d, eax
    ; The end of what was typed at a prompt ends its last line, and every
    ; block in it unless the caller asked for that to count as unfinished.
    mov rcx, [rbx + Syn.comp]
    cmp dword [rcx + Comp.mode], CMODE_SINGLE
    jne .started
    test eax, eax
    jnz .started
    cmp dword [rbx + Syn.started], 0
    je .started
    mov r12d, TK_NEWLINE
    mov dword [rbx + Syn.started], 0
    test dword [rcx + Comp.comp_flags], PYCF_DONT_IMPLY_DEDENT
    jnz .typed
    mov rdx, [rbx + Syn.it]
    mov eax, [rdx + TokIter.indent]
    neg eax
    jz .typed
    mov [rdx + TokIter.pending], eax
    mov dword [rdx + TokIter.indent], 0
    jmp .typed
.started:
    mov dword [rbx + Syn.started], 1
.typed:
    lea rdi, [rbx + Syn.toks]
    mov esi, 1
    call buf_reserve
    mov rdx, [rbx + Syn.it]
    mov [rax + SynTok.type], r12d
    xor ecx, ecx
    mov [rax + SynTok.soft], ecx
    mov [rax + SynTok.len], ecx
    mov [rax + SynTok.start], rcx
    mov [rax + SynTok.memo], rcx
    mov dword [rax + SynTok.col], -1
    mov dword [rax + SynTok.end_col], -1
    mov ecx, [rdx + TokIter.level]
    mov [rax + SynTok.level], ecx
    mov ecx, [rdx + TokIter.lineno]
    mov [rax + SynTok.end_lineno], ecx
    mov rsi, [rdx + TokIter.line_start]
    cmp r12d, TK_STRING
    je .string
    cmp r12d, TK_FSTRING_MIDDLE
    jne .have_line
.string:
    mov rsi, [rdx + TokIter.first_line]
    mov ecx, [rdx + TokIter.first_lineno]
.have_line:
    mov [rax + SynTok.lineno], ecx
    cmp r12d, TK_ERRORTOKEN
    je .error
    mov rdi, [rdx + TokIter.tok_start]
    test rdi, rdi
    jz .fine
    mov [rax + SynTok.start], rdi
    mov rcx, rdi
    sub rcx, rsi
    mov [rax + SynTok.col], ecx
    mov rcx, [rdx + TokIter.cur]
    sub rcx, [rdx + TokIter.line_start]
    mov [rax + SynTok.end_col], ecx
    mov rsi, [rdx + TokIter.tok_end]
    sub rsi, rdi
    mov [rax + SynTok.len], esi
    cmp r12d, TK_NAME
    jne .fine
    mov r12, rax
    call lex_keyword
    cmp eax, TOK_NAME
    je .name
    add eax, SE_KEYWORD
    mov [r12 + SynTok.type], eax
    jmp .fine
.name:
    mov rdi, [r12 + SynTok.start]
    mov esi, [r12 + SynTok.len]
    call lex_soft
    mov [r12 + SynTok.soft], eax
.fine:
    xor eax, eax
    pop r12
    leave
    ret
.error:
    call syn_token_error
    mov eax, -1
    pop r12
    leave
    ret
END_FUNC syn_fill

;; ============================================================================
;; syn_peek() -> eax = the type of the next token to match, r11 = its SynTok*;
;;   -1 when there is none to be had
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_peek
    mov eax, [rbx + Syn.pos]
    cmp rax, [rbx + Syn.toks + Buf.len]
    jb .have
    push rax
    call syn_fill
    pop rcx
    test eax, eax
    js .none
    mov eax, ecx
.have:
    SYN_TOK r11, rax
    mov eax, [r11 + SynTok.type]
.none:
    ret
END_FUNC syn_peek

;; ============================================================================
;; syn_take() -> rax = a SynNode for the next token, which is now matched
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_take
    mov esi, [rbx + Syn.pos]
    inc dword [rbx + Syn.pos]
    SYN_TOK rax, rsi
    mov eax, [rax + SynTok.type]
    mov edi, SEK_NAME
    cmp eax, TK_NAME
    je .have
    mov edi, SEK_LITERAL
    cmp eax, TK_NUMBER
    je .have
    mov edi, SEK_TOKEN
.have:
    mov edx, esi
    xor ecx, ecx
    xor r8d, r8d
    jmp syn_node
END_FUNC syn_take

;; ============================================================================
;; syn_append(rdi = a SEQ, rsi = an item) -> nothing
;; ============================================================================
SYA_SEQ   equ 8
SYA_ITEM  equ 16
SYA_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL syn_append, SYA_FRAME
    mov [rbp - SYA_SEQ], rdi
    mov [rbp - SYA_ITEM], rsi
    mov edi, SynCell_size
    call syn_alloc
    mov rcx, [rbp - SYA_ITEM]
    mov [rax + SynCell.item], rcx
    mov qword [rax + SynCell.next], 0
    mov rdi, [rbp - SYA_SEQ]
    mov rcx, [rdi + SynNode.b]
    mov [rdi + SynNode.b], rax
    test rcx, rcx
    jz .first
    mov [rcx + SynCell.next], rax
    leave
    ret
.first:
    mov [rdi + SynNode.a], rax
    leave
    ret
END_FUNC syn_append

;; ============================================================================
;; syn_repeat(edi = rule, esi = the token between two, or -1) -> rax = a SEQ of
;;   every match of it from here on, perhaps none; 0 after an error
;; ============================================================================
SYP_RULE  equ 8
SYP_SEP   equ 16
SYP_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL syn_repeat, SYP_FRAME
    push r12
    push r13
    mov [rbp - SYP_RULE], rdi
    mov [rbp - SYP_SEP], rsi
    mov edi, SEK_SEQ
    mov esi, [rbx + Syn.pos]
    mov edx, esi
    xor ecx, ecx
    xor r8d, r8d
    call syn_node
    mov r12, rax
.next:
    mov r13d, [rbx + Syn.pos]
    mov edi, [rbp - SYP_RULE]
    cmp dword [rbp - SYP_SEP], -1
    je .element
    cmp qword [r12 + SynNode.a], 0
    je .element
    call syn_peek
    cmp eax, [rbp - SYP_SEP]
    jne .ended
    inc dword [rbx + Syn.pos]
    mov edi, [rbp - SYP_RULE]
.element:
    call syn_rule
    test rax, rax
    jz .ended
    mov rdi, r12
    mov rsi, rax
    call syn_append
    jmp .next
.ended:
    mov [rbx + Syn.pos], r13d
    xor eax, eax
    cmp dword [rbx + Syn.error], 0
    cmove rax, r12
    pop r13
    pop r12
    leave
    ret
END_FUNC syn_repeat

;; ============================================================================
;; syn_rule(edi = rule) -> rax = the SynNode it answers with, the tokens it
;;   matched behind .pos; or 0, with .pos as it was
;; ============================================================================
SYU_RULE  equ 8
SYU_SAVED equ 16                ; .invalid, of a rule that turns it off
SYU_FRAME equ 24                ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL syn_rule, SYU_FRAME
    push r12
    push r13
    push r14
    mov [rbp - SYU_RULE], rdi
    xor eax, eax
    cmp dword [rbx + Syn.error], 0
    jne .out
    inc dword [rbx + Syn.level]
    cmp dword [rbx + Syn.level], SYN_MAX_LEVEL
    jge .too_deep
    mov eax, edi
    lea rcx, [rel se_rules]
    mov r14d, [rcx + rax*8 + 4] ; its flags
    test r14d, SEF_MEMO | SEF_LEFT
    jz .unmemoed

    call syn_peek
    xor edx, edx
    cmp eax, -1
    je .failed
    mov rax, [r11 + SynTok.memo]
.search:
    test rax, rax
    jz .unknown
    mov ecx, [rbp - SYU_RULE]
    cmp [rax + SynMemo.rule], ecx
    je .known
    mov rax, [rax + SynMemo.next]
    jmp .search
.known:
    mov rdx, [rax + SynMemo.node]
    test rdx, rdx
    jz .failed
    mov ecx, [rax + SynMemo.end]
    mov [rbx + Syn.pos], ecx
.failed:
    mov rax, rdx
    jmp .leave

.unknown:
    mov r13d, [rbx + Syn.pos]
    test r14d, SEF_LEFT
    jnz .left
    mov edi, [rbp - SYU_RULE]
    call syn_body
    mov r12, rax
    cmp dword [rbx + Syn.error], 0
    jne .leave
    call .remember
    mov rax, r12
    jmp .leave

.left:
    ; The rule as it begins with itself first finds no match there, then the
    ; one before, for as long as that takes it further.
    xor r12d, r12d
    call .remember
    mov r14, rax                ; the SynMemo
    mov [rax + SynMemo.end], r13d
.grow:
    mov [rbx + Syn.pos], r13d
    mov edi, [rbp - SYU_RULE]
    call syn_body
    cmp dword [rbx + Syn.error], 0
    jne .grow_error
    test rax, rax
    jz .grown
    mov ecx, [rbx + Syn.pos]
    cmp ecx, [r14 + SynMemo.end]
    jle .grown
    mov [r14 + SynMemo.node], rax
    mov [r14 + SynMemo.end], ecx
    jmp .grow
.grow_error:
    xor eax, eax
    jmp .leave
.grown:
    mov ecx, [r14 + SynMemo.end]
    mov [rbx + Syn.pos], ecx
    mov rax, [r14 + SynMemo.node]
    jmp .leave

.unmemoed:
    mov edi, [rbp - SYU_RULE]
    test r14d, SEF_NO_INVALID
    jnz .no_invalid
    call syn_body
    jmp .leave
.no_invalid:
    mov eax, [rbx + Syn.invalid]
    mov [rbp - SYU_SAVED], rax
    mov dword [rbx + Syn.invalid], 0
    call syn_body
    mov ecx, [rbp - SYU_SAVED]
    mov [rbx + Syn.invalid], ecx
.leave:
    dec dword [rbx + Syn.level]
.out:
    pop r14
    pop r13
    pop r12
    leave
    ret
.too_deep:
    mov dword [rbx + Syn.error], 1
    mov dword [rbx + Syn.giveup], 1
    xor eax, eax
    jmp .leave

; r12 = the answer, r13d = where the rule began -> rax = a SynMemo of it
.remember:
    push rbp                    ; only for rsp
    mov edi, SynMemo_size
    call syn_alloc
    pop rbp
    mov ecx, [rbp - SYU_RULE]
    mov [rax + SynMemo.rule], ecx
    mov ecx, [rbx + Syn.pos]
    mov [rax + SynMemo.end], ecx
    mov [rax + SynMemo.node], r12
    mov ecx, r13d
    SYN_TOK rdx, rcx
    mov rcx, [rdx + SynTok.memo]
    mov [rax + SynMemo.next], rcx
    mov [rdx + SynTok.memo], rax
    ret
END_FUNC syn_rule

;; ============================================================================
;; syn_body(edi = rule) -> as syn_rule, with no regard to its flags
;; ============================================================================
SYB_SLOTS equ 64                ; eight SynNode*, the first always 0
SYB_SLOT  equ 72
SYB_POS   equ 80
SYB_FRAME equ 80                ; + 4 pushes = 112, 16-aligned
DEF_FUNC_LOCAL syn_body, SYB_FRAME
    push r12
    push r13
    push r14
    push r15
    mov edi, edi
    lea rcx, [rel se_rules]
    mov eax, [rcx + rdi*8]
    lea r12, [rel se_code]
    lea r12, [r12 + rax*4]      ; the next instruction
    mov r14, r12                ; the next alternative
    mov r13d, [rbx + Syn.pos]   ; where the rule began
    xor r15d, r15d              ; 1 = past a "~"
    mov qword [rbp - SYB_SLOTS], 0
.next:
    movzx eax, byte [r12]
    movzx ecx, byte [r12 + 1]
    movzx edx, word [r12 + 2]
    add r12, 4
    mov [rbp - SYB_SLOT], rcx
    lea rsi, [rel syn_ops]
    jmp [rsi + rax*8]

.no:                            ; what was asked for is not there
    cmp dword [rbx + Syn.error], 0
    jne .op_fail
    test r15d, r15d
    jnz .op_fail
    mov r12, r14
    jmp .next
.op_fail:
    mov [rbx + Syn.pos], r13d
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    leave
    ret

.op_alt_invalid:
    lea r14, [r12 + rdx*4 - 4]
    mov [rbx + Syn.pos], r13d
    cmp dword [rbx + Syn.invalid], 0
    jne .next
    mov r12, r14
    jmp .next
.op_alt:
    lea r14, [r12 + rdx*4 - 4]
    mov [rbx + Syn.pos], r13d
    xor r15d, r15d
    jmp .next

.op_tok:
    call .matches
    jne .no
.take:
    mov rcx, [rbp - SYB_SLOT]
    test rcx, rcx
    jz .skip
    call syn_take
    jmp .store
.skip:
    inc dword [rbx + Syn.pos]
    jmp .next
.store:
    mov rcx, [rbp - SYB_SLOT]
    mov [rbp + rcx*8 - SYB_SLOTS], rax
    mov qword [rbp - SYB_SLOTS], 0
    jmp .next
.op_opt_tok:
    call .matches
    je .take
    xor eax, eax
    cmp dword [rbx + Syn.error], 0
    je .store
    jmp .op_fail
.op_and_tok:
    call .matches
    je .next
    jmp .no
.op_not_tok:
    call .matches
    je .no
    cmp dword [rbx + Syn.error], 0
    je .next
    jmp .op_fail

.op_rule:
    mov edi, edx
    call syn_rule
    test rax, rax
    jnz .store
    jmp .no
.op_opt_rule:
    mov edi, edx
    call syn_rule
    cmp dword [rbx + Syn.error], 0
    je .store
    jmp .op_fail
.op_and_rule:
    call .look
    test rax, rax
    jnz .next
    jmp .no
.op_not_rule:
    call .look
    cmp dword [rbx + Syn.error], 0
    jne .op_fail
    test rax, rax
    jz .next
    jmp .no

.op_star:
    mov edi, edx
    mov esi, -1
    call syn_repeat
    test rax, rax
    jnz .store
    jmp .no
.op_plus:
    mov edi, edx
    mov esi, -1
    call syn_repeat
.some:
    test rax, rax
    jz .no
    cmp qword [rax + SynNode.a], 0
    jne .store
    jmp .no
.op_gather:
    mov edi, edx
    movzx esi, word [r12 + 2]
    add r12, 4
    call syn_repeat
    jmp .some

.op_force:
    movzx eax, word [r12 + 2]   ; what to say without it
    add r12, 4
    mov [rbp - SYB_POS], rax
    call .matches
    je .skip
    cmp dword [rbx + Syn.error], 0
    jne .op_fail
    mov edx, [r11 + SynTok.lineno]
    mov ecx, [r11 + SynTok.col]
    inc ecx
    mov r8d, [r11 + SynTok.end_lineno]
    mov r9d, [r11 + SynTok.end_col]
    inc r9d
    mov rax, [rbp - SYB_POS]
    lea rsi, [rel se_messages]
    mov rsi, [rsi + rax*8]
    lea rdi, [rel exc_SyntaxError_type]
    call syn_raise
    jmp .op_fail
.op_cut:
    mov r15d, 1
    jmp .next

.op_soft:
    call .is_soft
    jnz .take
    jmp .no
.op_and_soft:
    call .is_soft
    jnz .next
    jmp .no

.op_ret:
    mov rax, [rbp + rcx*8 - SYB_SLOTS]
    test rax, rax
    jnz .out
    lea rax, [rel syn_dummy]
    jmp .out
.op_node:
    ; It ends with the last token that has something to show.
    mov eax, [rbx + Syn.pos]
.shown:
    dec eax
    js .shown_end
    SYN_TOK rcx, rax
    mov ecx, [rcx + SynTok.type]
    cmp ecx, TK_ENDMARKER
    je .shown
    cmp ecx, TK_NEWLINE
    jb .shown_end
    cmp ecx, TK_DEDENT
    jbe .shown
.shown_end:
    movzx edi, dl
    mov r8d, edx
    shr r8d, 12
    mov r8, [rbp + r8*8 - SYB_SLOTS]
    mov ecx, edx
    shr ecx, 8
    and ecx, 15
    mov rcx, [rbp + rcx*8 - SYB_SLOTS]
    mov edx, eax
    mov esi, r13d
    call syn_node
    jmp .out

.op_error:
    mov edi, ecx
    mov esi, edx
    movzx edx, byte [r12 + 1]
    movzx ecx, word [r12 + 2]
    lea r8, [rbp - SYB_SLOTS]
    call syn_raise_op
    jmp .op_fail
.op_call:
    mov esi, edx
    and edx, 15
    shr esi, 4
    mov rdi, [rbp + rdx*8 - SYB_SLOTS]
    mov rsi, [rbp + rsi*8 - SYB_SLOTS]
    mov edx, ecx
    lea rax, [rel syn_calls]
    call [rax + rcx*8]
    test rax, rax
    jnz .out
    jmp .op_fail                ; as in CPython, no other alternative then

; edx = a type -> ZF set when the next token is one; r11 = its SynTok*
.matches:
    push rdx
    call syn_peek
    pop rdx
    cmp eax, edx
    ret
; edx = TF_SOFT_* bits -> ZF clear when the next token is such a name
.is_soft:
    push rdx
    call syn_peek
    pop rdx
    cmp eax, TK_NAME
    jne .not_soft
    test [r11 + SynTok.soft], edx
    ret
.not_soft:
    xor eax, eax                ; ZF set
    ret
; edx = a rule -> rax = its answer, with .pos where it was
.look:
    push rbp                    ; only for rsp
    mov eax, [rbx + Syn.pos]
    mov [rbp - SYB_POS], rax
    mov edi, edx
    call syn_rule
    pop rbp
    mov ecx, [rbp - SYB_POS]
    mov [rbx + Syn.pos], ecx
    ret
END_FUNC syn_body

;; ============================================================================
;; syn_raise_op(edi = SEM_*, esi = message number, edx = 1 for an
;;   IndentationError, ecx = a | b << 4 | c << 8 | what << 12, r8 = the slots
;;   those three index) -> rax = 0, with the error raised
;;
;; what: the message names nothing, the kind of c, its text, or its line.
;; ============================================================================
SYO_MODE  equ 8
SYO_TYPE  equ 16
SYO_A     equ 24
SYO_B     equ 32
SYO_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL syn_raise_op, SYO_FRAME
    mov [rbp - SYO_MODE], rdi
    lea rax, [rel exc_SyntaxError_type]
    lea rdi, [rel exc_IndentationError_type]
    test edx, edx
    cmovnz rax, rdi
    mov [rbp - SYO_TYPE], rax
    mov eax, ecx
    and eax, 15
    mov rax, [r8 + rax*8]
    mov [rbp - SYO_A], rax
    mov eax, ecx
    shr eax, 4
    and eax, 15
    mov rax, [r8 + rax*8]
    mov [rbp - SYO_B], rax
    lea rdi, [rel se_messages]
    mov rdi, [rdi + rsi*8]
    mov rax, rdi
    mov edx, ecx
    shr ecx, 12
    jz .have_message
    shr edx, 8
    and edx, 15
    mov r8, [r8 + rdx*8]
    cmp ecx, 1
    je .kind
    mov eax, [r8 + SynNode.start]
    SYN_TOK r9, rax
    mov rsi, [r9 + SynTok.start]
    mov edx, [r9 + SynTok.len]
    mov ecx, [r9 + SynTok.lineno]
    jmp .format
.kind:
    mov ecx, [r8 + SynNode.kind]
    lea rsi, [rel syn_names]
    mov rsi, [rsi + rcx*8]
    xor edx, edx
.measure:
    cmp byte [rsi + rdx], 0
    je .format
    inc edx
    jmp .measure
.format:
    call syn_format
.have_message:
    mov rsi, rax
    mov eax, [rbp - SYO_MODE]
    cmp eax, SEM_NEXT
    je .next
    cmp eax, SEM_RANGE
    je .range
    cmp eax, SEM_FROM
    je .from
    cmp eax, SEM_KEY_END
    je .key_end
    SYN_LAST_TOK rdx
.token:
    mov rdi, [rbp - SYO_TYPE]
    call syn_raise_tok
    leave
    ret
.next:
    mov [rbp - SYO_B], rsi
    call syn_peek
    mov rsi, [rbp - SYO_B]
    mov rdx, r11
    cmp eax, -1
    jne .token
    xor eax, eax                ; reading it raised something itself
    leave
    ret
.range:
    mov rdi, [rbp - SYO_A]
    mov rdx, [rbp - SYO_B]
    call syn_raise_at
    leave
    ret
.from:
    mov rdi, [rbp - SYO_A]
    call syn_raise_from
    leave
    ret
.key_end:
    mov rdi, [rbp - SYO_A]
    mov eax, [rdi + SynNode.start]
    SYN_TOK r10, rax
    mov eax, [rdi + SynNode.end]
    SYN_TOK r11, rax
    mov edx, [r10 + SynTok.lineno]
    mov ecx, [r11 + SynTok.end_col]
    mov r8d, [r11 + SynTok.end_lineno]
    xor r9d, r9d
    mov rdi, [rbp - SYO_TYPE]
    call syn_raise
    leave
    ret
END_FUNC syn_raise_op

; The functions of the grammar's actions, and their helpers.  Each of the
; syn_c_ ones takes rdi, rsi = its arguments, SynNode* or 0, and edx = SEC_*,
; and answers with a SynNode, or 0 when there is no match after all.

;; ============================================================================
;; syn_bad_target(rdi = a SynNode, esi = SEC_TARGET_*) -> rax = the first part
;;   of it that cannot be assigned to, iterated into, or deleted; or 0
;; ============================================================================
DEF_FUNC_LOCAL syn_bad_target
    push r12
    push r13
    mov r13d, esi
    mov eax, [rdi + SynNode.kind]
    cmp eax, SEK_LIST
    je .items
    cmp eax, SEK_TUPLE
    je .items
    cmp eax, SEK_STARRED
    je .starred
    cmp eax, SEK_COMPARE
    je .compare
    cmp eax, SEK_NAME
    je .none
    cmp eax, SEK_SUBSCRIPT
    je .none
    cmp eax, SEK_ATTRIBUTE
    je .none
.itself:
    mov rax, rdi
    jmp .out
.starred:
    cmp esi, SEC_TARGET_DEL
    je .itself
    mov rdi, [rdi + SynNode.a]
    call syn_bad_target
    jmp .out
.compare:
    ; "a in b" of a for loop has been read as one.
    cmp esi, SEC_TARGET_FOR
    jne .itself
    mov rax, [rdi + SynNode.b]
    mov rax, [rax + SynNode.a]
    mov rax, [rax + SynCell.item]
    cmp dword [rax + SynNode.kind], SEK_IN
    jne .none
    mov rdi, [rdi + SynNode.a]
    call syn_bad_target
    jmp .out
.items:
    mov rax, [rdi + SynNode.b]
    xor r12d, r12d
    test rax, rax
    jz .one
    cmp dword [rax + SynNode.kind], SEK_JOIN
    je .in_parentheses
    mov r12, [rax + SynNode.a]
.one:
    mov rdi, [rdi + SynNode.a]
    jmp .first
.in_parentheses:
    mov rdi, [rax + SynNode.a]
    mov rax, [rax + SynNode.b]
    test rax, rax
    jz .first
    mov r12, [rax + SynNode.a]
.first:
    test rdi, rdi
    jz .rest
    call syn_bad_target
    test rax, rax
    jnz .out
.rest:
    test r12, r12
    jz .none
    mov rdi, [r12 + SynCell.item]
    mov r12, [r12 + SynCell.next]
    mov esi, r13d
    call syn_bad_target
    test rax, rax
    jz .rest
    jmp .out
.none:
    xor eax, eax
.out:
    pop r13
    pop r12
    leave
    ret
END_FUNC syn_bad_target

;; ============================================================================
;; syn_c_target -> rax = 0; a SyntaxError when the node is no target
;; ============================================================================
SCT_KIND  equ 8
SCT_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL syn_c_target, SCT_FRAME
    push r12
    mov [rbp - SCT_KIND], rdx
    mov esi, edx
    call syn_bad_target
    test rax, rax
    jz .out
    mov r12, rax
    mov ecx, [rax + SynNode.kind]
    lea rsi, [rel syn_names]
    mov rsi, [rsi + rcx*8]
    xor edx, edx
.measure:
    cmp byte [rsi + rdx], 0
    je .measured
    inc edx
    jmp .measure
.measured:
    CSTRING rdi, "cannot assign to %s"
    CSTRING rax, "cannot delete %s"
    cmp dword [rbp - SCT_KIND], SEC_TARGET_DEL
    cmove rdi, rax
    call syn_format
    mov rsi, rax
    mov rdi, r12
    mov rdx, r12
    call syn_raise_at
.out:
    pop r12
    leave
    ret
END_FUNC syn_c_target

;; ============================================================================
;; syn_is_legacy(rdi = a SynNode) -> eax = 1 when it is the name of a
;;   statement Python 2 had, r11 = its SynTok*
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_is_legacy
    xor eax, eax
    cmp dword [rdi + SynNode.kind], SEK_NAME
    jne .done
    mov ecx, [rdi + SynNode.start]
    SYN_TOK r11, rcx
    mov rdx, [r11 + SynTok.start]
    cmp dword [r11 + SynTok.len], 4
    je .exec
    cmp dword [r11 + SynTok.len], 5
    jne .done
    cmp dword [rdx], 'prin'
    jne .done
    cmp byte [rdx + 4], 't'
    sete al
    ret
.exec:
    cmp dword [rdx], 'exec'
    sete al
.done:
    ret
END_FUNC syn_is_legacy

;; ============================================================================
;; syn_c_legacy -> rax = 0; a SyntaxError when the first is print or exec
;; ============================================================================
SCL_A     equ 8
SCL_B     equ 16
SCL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL syn_c_legacy, SCL_FRAME
    mov [rbp - SCL_A], rdi
    mov [rbp - SCL_B], rsi
    call syn_is_legacy
    test eax, eax
    jz .out
    CSTRING rdi, "Missing parentheses in call to '%s'. Did you mean %s(...)?"
    mov rsi, [r11 + SynTok.start]
    mov edx, [r11 + SynTok.len]
    call syn_format
    mov rsi, rax
    mov rdi, [rbp - SCL_A]
    mov rdx, [rbp - SCL_B]
    call syn_raise_at
.out:
    xor eax, eax
    leave
    ret
END_FUNC syn_c_legacy

;; ============================================================================
;; syn_c_forgot_comma -> rax = 0; a SyntaxError within brackets, for two
;;   expressions in a row
;; ============================================================================
DEF_FUNC_LOCAL syn_c_forgot_comma, SCL_FRAME
    mov [rbp - SCL_A], rdi
    mov [rbp - SCL_B], rsi
    call syn_is_legacy
    test eax, eax
    jnz .out
    mov eax, [rbx + Syn.pos]
    dec eax
    SYN_TOK rcx, rax
    cmp dword [rcx + SynTok.level], 0
    je .out
    CSTRING rsi, "invalid syntax. Perhaps you forgot a comma?"
    mov rdi, [rbp - SCL_A]
    mov rdx, [rbp - SCL_B]
    call syn_raise_at
.out:
    xor eax, eax
    leave
    ret
END_FUNC syn_c_forgot_comma

;; ============================================================================
;; syn_args(rdi = an ARGS) -> eax = how many positional arguments it has, rdx =
;;   the last, ecx = 1 when there is a "**" among the others
;; Clobbers: rax, rcx, rdx, rsi, rdi, r8, r9
;;
;; A "*x" after a keyword is in the list of keywords, and is positional.
;; ============================================================================
DEF_FUNC_BARE_LOCAL syn_args
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    mov rsi, [rdi + SynNode.b]
    xor r9d, r9d                ; a second list of those
    mov rdi, [rdi + SynNode.a]
    test rdi, rdi
    jz .keywords
    mov rdi, [rdi + SynNode.a]
.positional:
    test rdi, rdi
    jz .keywords
    inc eax
    mov rdx, [rdi + SynCell.item]
    mov rdi, [rdi + SynCell.next]
    jmp .positional
.keywords:
    test rsi, rsi
    jz .done
    cmp dword [rsi + SynNode.kind], SEK_JOIN
    jne .list
    mov r9, [rsi + SynNode.b]
    mov rsi, [rsi + SynNode.a]
.list:
    mov rsi, [rsi + SynNode.a]
.keyword:
    test rsi, rsi
    jz .second
    mov rdi, [rsi + SynCell.item]
    mov rsi, [rsi + SynCell.next]
    mov r8d, [rdi + SynNode.kind]
    cmp r8d, SEK_DOUBLESTAR
    je .unpacking
    cmp r8d, SEK_STARRED
    jne .keyword
    inc eax
    mov rdx, rdi
    jmp .keyword
.unpacking:
    mov ecx, 1
    jmp .keyword
.second:
    mov rsi, r9
    xor r9d, r9d
    jmp .keywords
.done:
    ret
END_FUNC syn_args

;; ============================================================================
;; syn_c_bare_genexp -> rax = 0; a SyntaxError when the arguments before the
;;   "for" are more than the one it belongs to
;; ============================================================================
DEF_FUNC_LOCAL syn_c_bare_genexp, 16    ; + 0 pushes = 16, 16-aligned
    mov r11, rsi
    call syn_args
    cmp eax, 1
    jle .out
    mov rdi, rdx
    mov rdx, r11
    CSTRING rsi, "Generator expression must be parenthesized"
    call syn_raise_at
.out:
    xor eax, eax
    leave
    ret
END_FUNC syn_c_bare_genexp

;; ============================================================================
;; syn_c_positional_after -> rax = 0, with a SyntaxError
;; ============================================================================
DEF_FUNC_LOCAL syn_c_positional_after
    call syn_args
    CSTRING rsi, "positional argument follows keyword argument"
    CSTRING rax, "positional argument follows keyword argument unpacking"
    test ecx, ecx
    cmovnz rsi, rax
    lea rdi, [rel exc_SyntaxError_type]
    SYN_LAST_TOK rdx
    call syn_raise_tok
    leave
    ret
END_FUNC syn_c_positional_after

;; ============================================================================
;; syn_c_barry -> rax = the node, when the operator for "not equal" is the one
;;   in force (PEP 401)
;; ============================================================================
DEF_FUNC_LOCAL syn_c_barry
    mov eax, [rdi + SynNode.start]
    SYN_TOK rcx, rax
    mov rcx, [rcx + SynTok.start]
    mov rdx, [rbx + Syn.comp]
    cmp dword [rdx + Comp.future_barry], 0
    jne .barry
    cmp byte [rcx], '!'
    jne .none
.fine:
    mov rax, rdi
    leave
    ret
.barry:
    cmp byte [rcx], '<'
    je .fine
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "with Barry as BDFL, use '<>' instead of '!='"
    SYN_LAST_TOK rdx
    call syn_raise_tok
.none:
    xor eax, eax
    leave
    ret
END_FUNC syn_c_barry

;; ============================================================================
;; syn_c_conversion -> rax = the second, a field's conversion; a SyntaxError
;;   unless it directly follows the first, the "!"
;; ============================================================================
DEF_FUNC_LOCAL syn_c_conversion
    mov eax, [rdi + SynNode.start]
    SYN_TOK rcx, rax
    mov eax, [rsi + SynNode.start]
    SYN_TOK rdx, rax
    mov eax, [rcx + SynTok.lineno]
    cmp eax, [rdx + SynTok.lineno]
    jne .apart
    mov eax, [rcx + SynTok.end_col]
    cmp eax, [rdx + SynTok.col]
    jne .apart
    mov rax, rsi
    leave
    ret
.apart:
    mov rdx, rsi
    CSTRING rsi, "f-string: conversion type must come right after the exclamanation mark"  ; sic
    call syn_raise_at
    leave
    ret
END_FUNC syn_c_conversion

;; ============================================================================
;; syn_c_formatted -> rax = a node for an f-string's field; a SyntaxError when
;;   it has a conversion other than s, r or a
;; ============================================================================
DEF_FUNC_LOCAL syn_c_formatted, 8       ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    test rdi, rdi
    jz .fine
    mov eax, [rdi + SynNode.start]
    SYN_TOK rcx, rax
    mov rsi, [rcx + SynTok.start]
    mov edx, [rcx + SynTok.len]
    cmp edx, 1
    jne .bad
    movzx eax, byte [rsi]
    cmp eax, 's'
    je .fine
    cmp eax, 'r'
    je .fine
    cmp eax, 'a'
    je .fine
.bad:
    CSTRING rdi, "f-string: invalid conversion character '%s': expected 's', 'r', or 'a'"
    call syn_format
    mov rsi, rax
    mov rdi, r12
    mov rdx, r12
    call syn_raise_at
    jmp .out
.fine:
    lea rax, [rel syn_dummy]
.out:
    pop r12
    leave
    ret
END_FUNC syn_c_formatted

;; ============================================================================
;; syn_c_typevar -> rax = 0, with a SyntaxError for what follows the colon of a
;;   type parameter that can have nothing there
;; ============================================================================
DEF_FUNC_LOCAL syn_c_typevar
    cmp dword [rsi + SynNode.kind], SEK_TUPLE
    je .tuple
    CSTRING rsi, "cannot use bound with TypeVarTuple"
    CSTRING rax, "cannot use bound with ParamSpec"
    jmp .have
.tuple:
    CSTRING rsi, "cannot use constraints with TypeVarTuple"
    CSTRING rax, "cannot use constraints with ParamSpec"
.have:
    cmp edx, SEC_TYPEVAR_PARAM
    cmove rsi, rax
    call syn_raise_from
    leave
    ret
END_FUNC syn_c_typevar

;; ============================================================================
;; syn_c_number -> rax = the node, a half of a pattern's complex number; a
;;   SyntaxError when it belongs in the other
;; ============================================================================
DEF_FUNC_LOCAL syn_c_number
    mov eax, [rdi + SynNode.start]
    SYN_TOK rcx, rax
    mov eax, [rcx + SynTok.len]
    add rax, [rcx + SynTok.start]
    movzx eax, byte [rax - 1]
    or eax, 0x20
    xor ecx, ecx
    cmp eax, 'j'
    sete cl                     ; 1 = imaginary
    xor eax, eax
    cmp edx, SEC_ENSURE_IMAGINARY
    sete al
    cmp eax, ecx
    jne .wrong
    mov rax, rdi
    leave
    ret
.wrong:
    CSTRING rsi, "real number required in complex literal"
    CSTRING rcx, "imaginary number required in complex literal"
    test eax, eax
    cmovnz rsi, rcx
    mov rdx, rdi
    call syn_raise_at
    leave
    ret
END_FUNC syn_c_number

;; ============================================================================
;; syn_c_string -> rax = a node for a string literal, whose .a is 1 for bytes;
;;   a SyntaxError for bytes that are not ASCII
;; ============================================================================
DEF_FUNC_LOCAL syn_c_string
    mov esi, [rdi + SynNode.start]
    SYN_TOK rcx, rsi
    mov rax, [rcx + SynTok.start]
    mov r8d, [rcx + SynTok.len]
    add r8, rax
    xor ecx, ecx
.prefix:
    movzx edx, byte [rax]
    inc rax
    cmp edx, '"'
    je .text
    cmp edx, "'"
    je .text
    or edx, 0x20
    cmp edx, 'b'
    jne .prefix
    mov ecx, 1
    jmp .prefix
.text:
    test ecx, ecx
    jz .fine
.next:
    cmp rax, r8
    jae .fine
    inc rax
    cmp byte [rax - 1], 0x80
    jb .next
    CSTRING rsi, "bytes can only contain ASCII literal characters"
    mov rdx, rdi
    call syn_raise_at
    leave
    ret
.fine:
    mov edi, SEK_LITERAL
    mov edx, esi
    xor r8d, r8d
    call syn_node
    leave
    ret
END_FUNC syn_c_string

;; ============================================================================
;; syn_c_strings -> rax = a node for literals in a row; a SyntaxError when some
;;   are bytes and some are not
;; ============================================================================
DEF_FUNC_LOCAL syn_c_strings
    mov esi, [rdi + SynNode.start]
    mov rcx, [rdi + SynNode.a]
    xor eax, eax                ; 1 = bytes seen, 2 = text, 4 = an f-string
.next:
    mov rdi, [rcx + SynCell.item]
    mov edx, 2 | 4
    cmp dword [rdi + SynNode.kind], SEK_JOINEDSTR
    je .have
    mov edx, 2
    cmp qword [rdi + SynNode.a], 0
    je .have
    mov edx, 1
.have:
    or eax, edx
    mov rcx, [rcx + SynCell.next]
    test rcx, rcx
    jnz .next
    mov edx, eax
    and edx, 3
    cmp edx, 3
    je .mixed
    mov edx, [rdi + SynNode.end]
    mov edi, SEK_LITERAL
    mov ecx, SEK_JOINEDSTR
    test eax, 4
    cmovnz edi, ecx
    xor ecx, ecx
    xor r8d, r8d
    call syn_node
    leave
    ret
.mixed:
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "cannot mix bytes and nonbytes literals"
    SYN_LAST_TOK rdx
    call syn_raise_tok
    leave
    ret
END_FUNC syn_c_strings

;; ============================================================================
;; syn_c_or_pattern -> rax = the one pattern in a list, or a node for them all
;; ============================================================================
DEF_FUNC_LOCAL syn_c_or_pattern, 16     ; + 0 pushes = 16, 16-aligned
    mov rcx, [rdi + SynNode.a]
    cmp qword [rcx + SynCell.next], 0
    mov rax, [rcx + SynCell.item]
    je .out
    mov [rbp - SCL_A], rdi
    call syn_last
    mov rdi, [rbp - SCL_A]
    mov edx, eax
    mov esi, [rdi + SynNode.start]
    mov edi, SEK_PATTERN
    xor ecx, ecx
    xor r8d, r8d
    call syn_node
.out:
    leave
    ret
END_FUNC syn_c_or_pattern

;; ============================================================================
;; syn_forget() -> nothing, with the arena empty and no memo on any token from
;;   .pos on, the only ones that are looked at again
;; ============================================================================
DEF_FUNC_LOCAL syn_forget
    mov eax, [rbx + Syn.pos]
    mov rcx, [rbx + Syn.toks + Buf.len]
.next:
    cmp rax, rcx
    jae .free
    SYN_TOK rdx, rax
    mov qword [rdx + SynTok.memo], 0
    inc rax
    jmp .next
.free:
    mov rax, [rbx + Syn.arena + Arena.chunks]
    test rax, rax
    jz .out
    cmp qword [rax], 0
    jne .several
    add rax, 16                 ; an only chunk can be used again
    mov [rbx + Syn.arena + Arena.cur], rax
    jmp .out
.several:
    lea rdi, [rbx + Syn.arena]
    call arena_free
.out:
    leave
    ret
END_FUNC syn_forget

;; ============================================================================
;; syn_pass() -> eax = 1 when the source is all right, 0 when it is not or an
;;   error was met: .error then says which
;; ============================================================================
DEF_FUNC_LOCAL syn_pass
    mov dword [rbx + Syn.pos], 0
    mov dword [rbx + Syn.level], 0
    call syn_forget
    mov rax, [rbx + Syn.comp]
    mov eax, [rax + Comp.mode]
    mov edi, [rel se_r_eval]
    cmp eax, CMODE_EVAL
    je .one
    mov edi, [rel se_r_interactive]
    cmp eax, CMODE_SINGLE
    je .one
.statement:
    mov edi, [rel se_r_statement]
    call syn_rule
    test rax, rax
    jz .ended
    call syn_forget
    jmp .statement
.ended:
    cmp dword [rbx + Syn.error], 0
    jne .no
    call syn_peek
    cmp eax, TK_ENDMARKER
    jne .no
    mov eax, 1
    leave
    ret
.one:
    call syn_rule
    test rax, rax
    setnz al
    movzx eax, al
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC syn_pass

;; ============================================================================
;; syn_scan_rest() -> nothing
;;
;; Reads what no rule got to.  An error of the tokenizer there is preferred to
;; the parser's, and so is a bracket left open on a line before it.
;; ============================================================================
DEF_FUNC_LOCAL syn_scan_rest
    push r12
    push r13
    mov r12, [rbx + Syn.it]
    SYN_LAST_TOK rax
    mov r13d, [rax + SynTok.lineno]
.next:
    mov rdi, r12
    call tk_source_next
    test eax, eax               ; TK_ENDMARKER
    jz .out
    cmp eax, TK_ERRORTOKEN
    jne .next
    cmp dword [r12 + TokIter.mode], 0
    jne .out                    ; within an f-string the parser's error stands
    cmp qword [r12 + TokIter.err_text], 0
    jne .its_own
    mov eax, [r12 + TokIter.level]
    test eax, eax
    jz .out
    cmp r13d, [r12 + TokIter.paren_lines + rax*4 - 4]
    jle .out
    mov dword [rbx + Syn.raised], 0
    call syn_unclosed
    jmp .out
.its_own:
    call syn_take_error
.out:
    pop r13
    pop r12
    leave
    ret
END_FUNC syn_scan_rest

;; ============================================================================
;; syn_find() -> nothing, with .raised and .err set to what is wrong
;; ============================================================================
SYI_LAST  equ 8                 ; how many tokens the first pass read
SYI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL syn_find, SYI_FRAME
    call syn_pass
    test eax, eax
    jnz .right
    mov rax, [rbx + Syn.toks + Buf.len]
    mov [rbp - SYI_LAST], rax
    mov rcx, [rbx + Syn.comp]
    test dword [rcx + Comp.comp_flags], PYCF_ALLOW_INCOMPLETE_INPUT
    jz .again
    mov rcx, [rbx + Syn.it]
    mov eax, [rcx + TokIter.done]
    cmp eax, TKD_EOF
    je .incomplete
    cmp eax, TKD_UNENDED
    jne .again
.incomplete:
    mov dword [rbx + Syn.raised], 0
    mov dword [rbx + Syn.giveup], 0
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "incomplete input"
    SYN_LAST_TOK rdx
    call syn_raise_tok
    jmp .out
.again:
    cmp dword [rbx + Syn.error], 0
    jne .judge
    mov dword [rbx + Syn.invalid], 1
    call syn_pass
.judge:
    cmp dword [rbx + Syn.raised], 0
    jne .raised
    cmp dword [rbx + Syn.giveup], 0
    jne .out
    mov rax, [rbp - SYI_LAST]
    dec rax
    SYN_TOK rdx, rax
    mov eax, [rdx + SynTok.type]
    CSTRING rsi, "unexpected indent"
    cmp eax, TK_INDENT
    je .indentation
    CSTRING rsi, "unexpected unindent"
    cmp eax, TK_DEDENT
    je .indentation
    mov rax, rdx
    mov edx, [rax + SynTok.lineno]
    mov ecx, [rax + SynTok.col]
    inc ecx
    mov r8d, [rax + SynTok.end_lineno]
    mov r9d, [rax + SynTok.end_col]
    inc r9d
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "invalid syntax"
    call syn_raise
    call syn_scan_rest
    jmp .out
.indentation:
    lea rdi, [rel exc_IndentationError_type]
    SYN_LAST_TOK rdx
    call syn_raise_tok
    jmp .out
.right:
    ; What is typed at a prompt ends with its first statement, and only blank
    ; lines and comments can follow.
    mov rcx, [rbx + Syn.comp]
    cmp dword [rcx + Comp.mode], CMODE_SINGLE
    jne .out
    mov rcx, [rbx + Syn.it]
    mov rcx, [rcx + TokIter.cur]
    mov rdx, [rbx + Syn.src]
    add rdx, [rbx + Syn.srclen]
.blank:
    cmp rcx, rdx
    jae .out
    movzx eax, byte [rcx]
    inc rcx
    cmp eax, '#'
    je .comment
    cmp eax, ' '
    je .blank
    cmp eax, 9                  ; a tab, newline or form feed
    je .blank
    cmp eax, 10
    je .blank
    cmp eax, 12
    je .blank
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "multiple statements found while compiling a single statement"
    SYN_LAST_TOK rdx
    call syn_raise_tok
    jmp .out
.comment:
    cmp rcx, rdx
    jae .out
    inc rcx
    cmp byte [rcx - 1], 10
    jne .comment
    jmp .blank
.raised:
    mov rcx, [rbx + Syn.it]
    cmp dword [rcx + TokIter.done], TKD_OK
    jne .out
    call syn_scan_rest
.out:
    leave
    ret
END_FUNC syn_find

;; ============================================================================
;; syn_explain(rdi = Comp*, whose source has an error) -> nothing, with the
;;   error CPython gives for it in place of that one
;; ============================================================================
SYE_COMP  equ 8
SYE_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC syn_explain, SYE_FRAME
    push rbx
    mov [rbp - SYE_COMP], rdi
    ; A limit, or a text that does not decode, CPython raises as it meets it,
    ; and so does parse.asm.  An error in what parsed can still be in what
    ; CPython's parser refuses.
    cmp dword [rdi + Comp.want_tc], 0
    jne .out
    cmp dword [rdi + Comp.mode], CMODE_FUNC_TYPE
    je .out
    cmp qword [rdi + Comp.src], 0
    je .out                     ; an AST object was the source
    mov rax, [rdi + Comp.err + CompErr.type]
    IS_TYPE rax, exc_SyntaxError_type
    je .syntax
    IS_TYPE rax, exc_IndentationError_type
    je .syntax
    IS_TYPE rax, exc_TabError_type
    jne .out
.syntax:
    mov rax, [rdi + Comp.err + CompErr.msg]
    cmp byte [rax], '('
    je .out
    cmp dword [rax], 'Exce'
    je .out

    mov edi, Syn_size
    call ap_malloc
    mov rbx, rax
    mov rdi, rax
    xor eax, eax
    mov ecx, Syn_size / 8
    rep stosq
    mov rdi, [rbp - SYE_COMP]
    mov [rbx + Syn.comp], rdi
    mov rdi, [rdi + Comp.srclen]
    add rdi, 16
    call ap_malloc
    mov [rbx + Syn.src], rax
    mov rdi, rax
    mov rcx, [rbp - SYE_COMP]
    mov rsi, [rcx + Comp.src]
    mov rdx, [rcx + Comp.srclen]
    call ap_memcpy
    mov rcx, [rbp - SYE_COMP]
    mov rdx, [rcx + Comp.srclen]
    mov rdi, [rbx + Syn.src]
    cmp dword [rcx + Comp.mode], CMODE_EXEC
    jne .ended
    test rdx, rdx
    jz .newline
    cmp byte [rdi + rdx - 1], 10
    je .ended
.newline:
    mov byte [rdi + rdx], 10
    inc rdx
.ended:
    mov [rbx + Syn.srclen], rdx
    xor eax, eax
    mov [rdi + rdx], rax
    mov rsi, rdx
    call tk_source_new
    mov [rbx + Syn.it], rax
    lea rdi, [rbx + Syn.toks]
    mov esi, SynTok_size
    call buf_init
    lea rdi, [rbx + Syn.arena]
    call arena_init

    call syn_find
    cmp dword [rbx + Syn.giveup], 0
    jne .unsaid
    cmp dword [rbx + Syn.raised], 0
    je .unsaid
    lea rsi, [rbx + Syn.err]
    mov rdi, [rbp - SYE_COMP]
    lea rdi, [rdi + Comp.err]
    mov ecx, CompErr_size / 8
    rep movsq
    jmp .free
.unsaid:
    mov rdi, [rbx + Syn.err + CompErr.text]
    test rdi, rdi
    jz .free
    call obj_decref
.free:
    mov rdi, [rbx + Syn.it]
    call tk_source_free
    lea rdi, [rbx + Syn.arena]
    call arena_free
    lea rdi, [rbx + Syn.toks]
    call buf_free
    mov rdi, [rbx + Syn.src]
    call ap_free
    mov rdi, rbx
    call ap_free
.out:
    pop rbx
    leave
    ret
END_FUNC syn_explain

section .rodata
syn_whole: db "%s", 0
syn_never_closed: db "'%s' was never closed", 0
