; tokenize.asm - the _tokenize module: TokenizerIter, under Lib/tokenize.py.
;
; CPython's Parser/tokenizer.c as Python/Python-tokenize.c drives it: source
; comes a line at a time from a readline(), and each step answers one
; (type, string, (line, column), (line, column), text) tuple.  src/compiler/
; lex.asm is the compiler's own lexer and has a whole source to work on; this
; one is separate because what it answers, and where it gives up, is the C
; tokenizer's, errors and positions included.
;
; The scan state is the object.  buf <= cur <= inp <= limit bound one malloc'd
; buffer that always ends in a newline and a NUL.  It holds one line, or
; everything since the token or the f-string now being read began, and
; tk_reserve moves every pointer into it when it grows.
;
; Functions named tk_* take the object in rbx and preserve it.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "methodinit.inc"
%include "clinic.inc"

extern _bytes_decode_impl
extern ap_free
extern ap_malloc
extern ap_memcpy
extern bytes_from_data
extern cew_lookup_warn_explicit
extern clinic_bind
extern co_raise_surrogate_err
extern core_publish
extern core_publish_str
extern dict_new
extern exc_format
extern exc_IndentationError_type
extern exc_StopIteration_type
extern exc_SyntaxError_type
extern exc_SyntaxWarning_type
extern exc_TabError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_install
extern lex_cp_at
extern memchr
extern module_new
extern none_singleton
extern obj_call_n
extern obj_decref
extern obj_is_true
extern str_from_cstr_heap
extern str_new_heap
extern str_vformat
extern tuple_new
extern type_is_subtype
extern type_type
extern uflags_of
extern v_int_bias
extern value_type

; Token types, from Lib/token.py.
TK_ENDMARKER     equ 0
TK_NAME          equ 1
TK_NUMBER        equ 2
TK_STRING        equ 3
TK_NEWLINE       equ 4
TK_INDENT        equ 5
TK_DEDENT        equ 6
TK_COLON         equ 11
TK_DOT           equ 23
TK_NOTEQUAL      equ 28
TK_RARROW        equ 51
TK_ELLIPSIS      equ 52
TK_OP            equ 55
TK_AWAIT         equ 56
TK_ASYNC         equ 57
TK_FSTRING_START equ 61
TK_FSTRING_MIDDLE equ 62
TK_FSTRING_END   equ 63
TK_COMMENT       equ 64
TK_NL            equ 65
TK_ERRORTOKEN    equ 66

; TokIter.done: why there is nothing more to read.
TKD_OK       equ 0
TKD_EOF      equ 1              ; readline() has no more
TKD_ERROR    equ 2              ; an exception says
TKD_DECODE   equ 3              ; readline() or the decoding raised
TKD_DEDENT   equ 4              ; the rest are for tk_report to word
TKD_TABSPACE equ 5
TKD_TOODEEP  equ 6
TKD_LINECONT equ 7
TKD_UNENDED  equ 8              ; a string without its end: raised already

TK_MAX_INDENT  equ 100
TK_MAX_LEVEL   equ 200
TK_MAX_FSTRING equ 150          ; f-strings within f-strings, and the code around
TK_MAX_FIELDS  equ 3            ; a field in a field's format
TK_BUFSIZE     equ 8192

UF_PRINTABLE  equ 256
UF_XID_CONT   equ 512
UF_XID_START  equ 1024

struc TokMode                   ; row 0 is the code outside any f-string
    .fstring:     resd 1        ; 1 = reading the literal part, 0 = code
    .braces:      resd 1        ; brackets open since the f-string began
    .field:       resd 1        ; the .braces a field's "{" was at, -1 outside
    .in_spec:     resd 1        ; past a field's colon
    .quote:       resd 1
    .quote_size:  resd 1
    .raw:         resd 1
    .lineno:      resd 1        ; where the f-string began
    .start:       resq 1
    .line_start:  resq 1
endstruc

struc TokIter
    OB_HEAD
    .readline:    resq 1
    .encoding:    resq 1        ; a str, or 0 when readline() gives strs
    .buf:         resq 1
    .cur:         resq 1        ; the next byte to read
    .inp:         resq 1        ; the end of what has been read
    .limit:       resq 1        ; how far the buffer goes
    .start:       resq 1        ; the token being read, or 0
    .line_start:  resq 1
    .first_line:  resq 1        ; start of the line a string began on
    .tok_start:   resq 1        ; the token read, or 0 for one with no text
    .tok_end:     resq 1
    .last_line:   resq 1        ; the str last answered as a token's line
    .last_diff:   resq 1        ; bytes less characters, up to the last column
    .held:        resq 1        ; an exception for the next step to raise
    .char1:       resq 1        ; C strings for a message
    .char2:       resq 1
    .busy:        resd 1        ; 1 while a step runs
    .finished:    resd 1
    .done:        resd 1        ; TKD_*
    .lineno:      resd 1
    .first_lineno: resd 1       ; the line a string began on
    .last_lineno: resd 1
    .at_bol:      resd 1
    .pending:     resd 1        ; indents, or dedents when negative, to answer
    .indent:      resd 1
    .level:       resd 1        ; brackets open
    .extra:       resd 1        ; extra_tokens
    .comment_nl:  resd 1        ; a comment had its line to itself
    .implicit_nl: resd 1        ; the last line had no newline of its own
    .erred:       resd 1
    .mode:        resd 1        ; index into .modes
    .pad:         resd 1
    .indents:     resd TK_MAX_INDENT
    .alt_indents: resd TK_MAX_INDENT
    .paren_lines: resd TK_MAX_LEVEL
    .parens:      resb TK_MAX_LEVEL
    .modes:       resb TokMode_size * TK_MAX_FSTRING
endstruc

; What a byte can be.  The table starts at -1, which is end of file.
TKC_START equ 1                 ; an identifier's first
TKC_IDENT equ 2                 ; an identifier's other
TKC_DIGIT equ 4
TKC_HEX   equ 8
TKC_SPACE equ 16

section .rodata
tk_class:
    db 0
%assign i 0
%rep 256
    %assign f 0
    %if (i >= 'a' && i <= 'z') || (i >= 'A' && i <= 'Z') || i == '_' || i >= 128
        %assign f TKC_START | TKC_IDENT
    %endif
    %if i >= '0' && i <= '9'
        %assign f TKC_IDENT | TKC_DIGIT | TKC_HEX
    %elif (i >= 'a' && i <= 'f') || (i >= 'A' && i <= 'F')
        %assign f f | TKC_HEX
    %elif i == ' ' || i == 9 || i == 12
        %assign f TKC_SPACE
    %endif
    db f
    %assign i i + 1
%endrep

; The type of an operator of one character, and of one followed by "=".
%macro TK_OPS 1-*               ; character, type ...
%assign i 0
%rep 128
    %assign f TK_OP
    %rep %0 / 2
        %if i == %1
            %assign f %2
        %endif
        %rotate 2
    %endrep
    db f
    %assign i i + 1
%endrep
%endmacro
tk_one_char:
    TK_OPS '(',7, ')',8, '[',9, ']',10, ':',11, ',',12, ';',13, '+',14, \
           '-',15, '*',16, '/',17, '|',18, '&',19, '<',20, '>',21, '=',22, \
           '.',23, '%',24, '{',25, '}',26, '~',31, '^',32, '@',49, '!',54
tk_with_equal:
    TK_OPS '=',27, '!',28, '<',29, '>',30, '+',36, '-',37, '*',38, '/',39, \
           '%',40, '&',41, '|',42, '^',43, '@',50, ':',53

align 8
CLINIC_SPEC tk_spec_new, "tokenizeriter", 1, 1, 1, 2, "extra_tokens", "encoding"

section .text

; The next byte into rax, -1 at the end.  Clobbers what tk_nextc does.
%macro TK_NEXT 0
    mov rcx, [rbx + TokIter.cur]
    cmp rcx, [rbx + TokIter.inp]
    je %%slow
    movzx eax, byte [rcx]
    inc rcx
    mov [rbx + TokIter.cur], rcx
    jmp %%have
%%slow:
    call tk_nextc
%%have:
%endmacro

%macro TK_BACKUP 1              ; %1 = the 64-bit register with the last byte
    cmp %1, -1
    je %%end
    dec qword [rbx + TokIter.cur]
%%end:
%endmacro

%macro TK_IS 2                  ; register with a byte or -1, TKC_* -> flags
    lea rcx, [rel tk_class + 1]
    test byte [rcx + %1], %2
%endmacro

; Answer token type %1, whose text is from .start to .cur.
%macro TK_TOKEN 1
    mov edx, %1
    jmp .token
%endmacro

%macro TK_FAIL 1-3              ; a message for tk_error, and its arguments
    CSTRING rdi, %1
%if %0 > 1
    mov rsi, %2
%endif
%if %0 > 2
    mov rdx, %3
%endif
    call tk_error
    jmp .error
%endmacro

;; ============================================================================
;; tk_chars(rdi = UTF-8, rsi = how many bytes) -> rax = how many characters
;; Clobbers: rax, rcx, rdx
;; ============================================================================
DEF_FUNC_BARE_LOCAL tk_chars
    xor eax, eax
    xor ecx, ecx
.next:
    cmp rcx, rsi
    jge .done
    movzx edx, byte [rdi + rcx]
    and edx, 0xC0
    inc rcx
    cmp edx, 0x80
    je .next
    inc rax
    jmp .next
.done:
    ret
END_FUNC tk_chars

;; ============================================================================
;; tk_make_str(rdi = source text, rsi = its length) -> rax = a str
;; Fails: 0, with UnicodeDecodeError
;;
;; After an error the scan can go on from the middle of a character, and then a
;; token may begin or end inside one.  All else in the buffer is valid.
;; ============================================================================
TMS_BYTES equ 8
TMS_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tk_make_str, TMS_FRAME
    push r12
    movzx eax, byte [rdi]
    and eax, 0xC0
    movzx ecx, byte [rdi + rsi]
    and ecx, 0xC0
    cmp eax, 0x80
    je .decode
    cmp ecx, 0x80
    je .decode
    call str_new_heap
    pop r12
    leave
    ret
.decode:
    call bytes_from_data
    mov [rbp - TMS_BYTES], rax
    lea rdi, [rbp - TMS_BYTES]
    mov esi, 1
    call _bytes_decode_impl     ; err: its 0 is this one's, after the release
    mov r12, rax
    mov rdi, [rbp - TMS_BYTES]
    call obj_decref
    mov rax, r12
    pop r12
    leave
    ret
END_FUNC tk_make_str

;; ============================================================================
;; tk_raise(rdi = exception type, rsi = message str, rdx = the rest of its
;;   arguments, a tuple; both references are taken) -> nothing, with it pending
;; ============================================================================
TKR_ARGS  equ 16                ; the two
TKR_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tk_raise, TKR_FRAME
    push r12
    mov [rbp - TKR_ARGS], rsi
    mov [rbp - TKR_ARGS + 8], rdx
    lea rsi, [rbp - TKR_ARGS]
    mov edx, 2
    call obj_call_n             ; err: what it raised is what stays pending
    mov r12, rax
    mov rdi, [rbp - TKR_ARGS]
    call obj_decref
    mov rdi, [rbp - TKR_ARGS + 8]
    call obj_decref
    test r12, r12
    jz .out
    mov rdi, r12
    call exc_install
.out:
    pop r12
    leave
    ret
END_FUNC tk_raise

;; ============================================================================
;; tk_details(rdi = column, rsi = text str, whose reference is taken, rdx = the
;;   last line and column: 1 for the same again, 0 for None) -> rax = a tuple
;;   ("<string>", line, column, text, line, column) for a SyntaxError
;; ============================================================================
TKT_COL   equ 8
TKT_TEXT  equ 16
TKT_SAME  equ 24
TKT_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tk_details, TKT_FRAME
    push r12
    mov [rbp - TKT_COL], rdi
    mov [rbp - TKT_TEXT], rsi
    mov [rbp - TKT_SAME], rdx
    mov edi, 6
    call tuple_new
    mov r12, rax
    CSTRING rdi, "<string>"
    call str_from_cstr_heap
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov [rdx], rax
    mov eax, [rbx + TokIter.lineno]
    add rax, [rel v_int_bias]
    mov rcx, [rbp - TKT_COL]
    add rcx, [rel v_int_bias]
    mov [rdx + 8], rax
    mov [rdx + 16], rcx
    mov rsi, [rbp - TKT_TEXT]
    mov [rdx + 24], rsi
    cmp qword [rbp - TKT_SAME], 0
    jne .same
    LOAD_NONE rax
    mov rcx, rax
.same:
    mov [rdx + 32], rax
    mov [rdx + 40], rcx
    mov rax, r12
    pop r12
    leave
    ret
END_FUNC tk_details

;; ============================================================================
;; tk_error(rdi = format, rsi, rdx, rcx = its arguments) -> nothing, with a
;;   SyntaxError pending that points just before .cur
;;
;; After a first error it does nothing: a caller that goes on iterating gets
;; tk_report's words for the rest.  So a tk_ function that fails may leave
;; nothing pending, and its answer is what to look at.
;; ============================================================================
TKE_ARGS  equ 24                ; three
TKE_COL   equ 32
TKE_END   equ 40
TKE_MSG   equ 48
TKE_TYPE  equ 56
TKE_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL tk_error, TKE_FRAME
    mov r8, -1
    jmp tk_error_body
END_FUNC tk_error

;; ============================================================================
;; tk_error_at(rdi = format, rsi, rdx, rcx = its arguments, r8 = the column,
;;   r9 = the last one) -> nothing, with a SyntaxError pending
;; ============================================================================
DEF_FUNC_LOCAL tk_error_at, TKE_FRAME
tk_error_body:
    cmp dword [rbx + TokIter.done], TKD_ERROR
    je .out                     ; the first one stands
    mov [rbp - TKE_ARGS], rsi
    mov [rbp - TKE_ARGS + 8], rdx
    mov [rbp - TKE_ARGS + 16], rcx
    mov [rbp - TKE_COL], r8
    mov [rbp - TKE_END], r9
    lea rsi, [rbp - TKE_ARGS]
    call str_vformat            ; err: no object in it, so nothing can fail
    mov [rbp - TKE_MSG], rax
    cmp qword [rbp - TKE_COL], -1
    jne .have_column
    mov rdi, [rbx + TokIter.line_start]
    mov rsi, [rbx + TokIter.cur]
    sub rsi, rdi
    call tk_chars
    mov [rbp - TKE_COL], rax
    mov [rbp - TKE_END], rax
.have_column:
    mov rdi, [rbx + TokIter.line_start]
    xor esi, esi
.measure:
    movzx eax, byte [rdi + rsi]
    test eax, eax
    jz .measured
    cmp eax, 10
    je .measured
    inc rsi
    jmp .measure
.measured:
    call str_new_heap
    mov rdi, [rbp - TKE_COL]
    mov rsi, rax
    mov edx, 1
    call tk_details
    mov rdx, rax
    mov rcx, [rdx + PyTupleObject.ob_item]
    mov rax, [rbp - TKE_END]
    add rax, [rel v_int_bias]
    mov [rcx + 40], rax
    lea rdi, [rel exc_SyntaxError_type]
    mov rsi, [rbp - TKE_MSG]
    call tk_raise
    mov dword [rbx + TokIter.done], TKD_ERROR
.out:
    leave
    ret
END_FUNC tk_error_at

;; ============================================================================
;; tk_set_attribute(rdi = a new SyntaxError, rsi = a name, C string, rdx = a
;;   Value) -> nothing, with that attribute set
;; ============================================================================
TSA_EXC   equ 8
TSA_VAL   equ 16
TSA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tk_set_attribute, TSA_FRAME
    push r12
    mov [rbp - TSA_EXC], rdi
    mov [rbp - TSA_VAL], rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rbp - TSA_EXC]
    mov rsi, rax
    mov rdx, [rbp - TSA_VAL]
    mov rax, [rdi + PyObject.ob_type]
    call [rax + PyTypeObject.tp_setattr]    ; err: it takes each of these
    mov rdi, r12
    call obj_decref
    pop r12
    leave
    ret
END_FUNC tk_set_attribute

;; ============================================================================
;; tk_report() -> nothing, with what .done says raised.  For when a step ended
;;   in an error and nothing is pending.
;; ============================================================================
TKP_TYPE  equ 8
TKP_MSG   equ 16
TKP_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tk_report, TKP_FRAME
    push r12
    lea rdi, [rel exc_SyntaxError_type]
    mov eax, [rbx + TokIter.done]
    cmp eax, TKD_EOF
    je .end_of_file
    CSTRING rsi, "unexpected character after line continuation character"
    cmp eax, TKD_LINECONT
    je .have
    lea rdi, [rel exc_IndentationError_type]
    CSTRING rsi, "unindent does not match any outer indentation level"
    cmp eax, TKD_DEDENT
    je .have
    CSTRING rsi, "too many levels of indentation"
    cmp eax, TKD_TOODEEP
    je .have
    lea rdi, [rel exc_TabError_type]
    CSTRING rsi, "inconsistent use of tabs and spaces in indentation"
    cmp eax, TKD_TABSPACE
    je .have
    lea rdi, [rel exc_SyntaxError_type]
    CSTRING rsi, "unknown tokenization error"
.have:
    mov [rbp - TKP_TYPE], rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - TKP_MSG], rax
    ; The text is everything held but the newline, and the column its end.
    mov rdi, [rbx + TokIter.buf]
    mov rsi, [rbx + TokIter.inp]
    sub rsi, rdi
    mov r12, rsi
    jz .text
    dec rsi
.text:
    call str_new_heap
    mov rdi, [rbx + TokIter.buf]
    mov rsi, r12
    mov r12, rax
    call tk_chars
    mov rdi, rax
    mov rsi, r12
    xor edx, edx
    call tk_details
    mov rdi, [rbp - TKP_TYPE]
    mov rsi, [rbp - TKP_MSG]
    mov rdx, rax
    call tk_raise
    pop r12
    leave
    ret

.end_of_file:
    ; This one is raised bare and told where it is afterwards.
    SET_EXC exc_SyntaxError_type, "unexpected EOF in multi-line statement"
    mov r12, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
%macro TK_SET 1                 ; name; the value is in rdx
    mov rdi, r12
    CSTRING rsi, %1
    call tk_set_attribute
%endmacro
    mov edx, [rbx + TokIter.lineno]
    add rdx, [rel v_int_bias]
    TK_SET "lineno"
    mov edx, [rbx + TokIter.lineno]
    add rdx, [rel v_int_bias]
    TK_SET "end_lineno"
    mov rdx, [rbx + TokIter.inp]
    sub rdx, [rbx + TokIter.buf]
    add rdx, [rel v_int_bias]
    TK_SET "offset"
    CSTRING rdi, "<string>"
    call str_from_cstr_heap
    mov [rbp - TKP_MSG], rax
    mov rdx, rax
    TK_SET "filename"
    mov rdi, [rbp - TKP_MSG]
    call obj_decref
    mov [gs:ThreadState.current_exception], r12
    pop r12
    leave
    ret
END_FUNC tk_report

;; ============================================================================
;; tk_matches(rdi = exception type) -> eax = 1 if what is pending is one, and
;;   then it is not pending any more; else 0
;; ============================================================================
DEF_FUNC_LOCAL tk_matches, 8    ; + 1 push = 16, 16-aligned
    push r12
    mov r12, [gs:ThreadState.current_exception]
    mov rsi, rdi
    mov rdi, [r12 + PyObject.ob_type]
    call type_is_subtype
    test eax, eax
    jz .out
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, r12
    call obj_decref
    mov eax, 1
.out:
    pop r12
    leave
    ret
END_FUNC tk_matches

;; ============================================================================
;; tk_warn(rdi = format, rsi = its argument, a C string) -> rax = 0, with a
;;   SyntaxWarning given for the current line, or -1 (see tk_error)
;;
;; A filter that makes an error of it gets a SyntaxError with a position.
;; ============================================================================
TKW_ARGS  equ 32                ; warn_explicit's four
TKW_FMT   equ 40
TKW_ARG   equ 48
TKW_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL tk_warn, TKW_FRAME
    push r12
    mov [rbp - TKW_FMT], rdi
    mov [rbp - TKW_ARG], rsi
    call cew_lookup_warn_explicit
    test rax, rax
    jz .silent
    mov r12, rax
    mov rdi, [rbp - TKW_FMT]
    lea rsi, [rbp - TKW_ARG]
    call str_vformat            ; err: no object in it, so nothing can fail
    mov [rbp - TKW_ARGS], rax
    lea rax, [rel exc_SyntaxWarning_type]
    mov [rbp - TKW_ARGS + 8], rax
    CSTRING rdi, "<string>"
    call str_from_cstr_heap
    mov [rbp - TKW_ARGS + 16], rax
    mov eax, [rbx + TokIter.lineno]
    add rax, [rel v_int_bias]
    mov [rbp - TKW_ARGS + 24], rax
    mov rdi, r12
    lea rsi, [rbp - TKW_ARGS]
    mov edx, 4
    call obj_call_n             ; err: looked at once the arguments are released
    mov r12, rax
    mov rdi, [rbp - TKW_ARGS]
    call obj_decref
    mov rdi, [rbp - TKW_ARGS + 16]
    call obj_decref
    test r12, r12
    jz .raised
    XDECREF_V r12, rcx
.silent:
    xor eax, eax
    pop r12
    leave
    ret
.raised:
    lea rdi, [rel exc_SyntaxWarning_type]
    call tk_matches
    test eax, eax
    jz .fail
    mov rdi, [rbp - TKW_FMT]
    mov rsi, [rbp - TKW_ARG]
    call tk_error
.fail:
    mov dword [rbx + TokIter.done], TKD_ERROR
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC tk_warn

;; ============================================================================
;; tk_reserve(rdi = bytes) -> nothing, with room for that many after .inp
;; ============================================================================
DEF_FUNC_LOCAL tk_reserve
    push r12
    push r13
    mov rax, [rbx + TokIter.inp]
    sub rax, [rbx + TokIter.buf]
    mov rcx, rax
    shr rcx, 1
    cmp rdi, rcx
    cmovb rdi, rcx
    add rdi, rax                ; the size it needs
    mov rcx, [rbx + TokIter.limit]
    sub rcx, [rbx + TokIter.buf]
    cmp rdi, rcx
    jbe .out
    mov r13, rdi
    call ap_malloc
    mov r12, rax
    mov rdi, rax
    mov rsi, [rbx + TokIter.buf]
    mov rdx, [rbx + TokIter.inp]
    sub rdx, rsi
    call ap_memcpy
    add r13, r12
    mov [rbx + TokIter.limit], r13
    mov rdi, [rbx + TokIter.buf]
    mov [rbx + TokIter.buf], r12
    sub r12, rdi                ; how far everything moved
    call ap_free
    add [rbx + TokIter.cur], r12
    add [rbx + TokIter.inp], r12
%macro TK_MOVE 1
    cmp qword [%1], 0
    je %%none
    add [%1], r12
%%none:
%endmacro
    TK_MOVE rbx + TokIter.start
    TK_MOVE rbx + TokIter.line_start
    TK_MOVE rbx + TokIter.first_line
    mov ecx, [rbx + TokIter.mode]
    lea rdx, [rbx + TokIter.modes]
.mode:
    dec ecx
    js .out
    add rdx, TokMode_size       ; row 0 has none
    add [rdx + TokMode.start], r12
    add [rdx + TokMode.line_start], r12
    jmp .mode
.out:
    pop r13
    pop r12
    leave
    ret
END_FUNC tk_reserve

;; ============================================================================
;; tk_check_text(rdi = a str) -> rax = 0 when it can be written as UTF-8
;; Fails: -1, with UnicodeEncodeError for its first surrogate
;; ============================================================================
DEF_FUNC_LOCAL tk_check_text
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
END_FUNC tk_check_text

;; ============================================================================
;; tk_readline() -> rax = 0, with what readline() answered added to the buffer;
;;   nothing is added once it has no more
;; Fails: -1
;; ============================================================================
TRL_ARGS  equ 24                ; decode's three
TRL_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tk_readline, TRL_FRAME
    push r12
    mov rdi, [rbx + TokIter.readline]
    lea rsi, [rbp - TRL_ARGS]
    xor edx, edx
    call obj_call_n
    ERR_NULL .raised            ; StopIteration is an end and not an error
    mov r12, rax
    mov rdi, rax
    call value_type
    mov rax, [rax + PyTypeObject.tp_flags]
    cmp qword [rbx + TokIter.encoding], 0
    je .expect_str
    test eax, TYPE_FLAG_BYTES_SUBCLASS
    jz .not_bytes
    mov [rbp - TRL_ARGS], r12
    mov rax, [rbx + TokIter.encoding]
    mov [rbp - TRL_ARGS + 8], rax
    CSTRING rdi, "replace"
    call str_from_cstr_heap
    mov [rbp - TRL_ARGS + 16], rax
    lea rdi, [rbp - TRL_ARGS]
    mov esi, 3
    call _bytes_decode_impl     ; err: looked at once the arguments are released
    mov r12, rax
    mov rdi, [rbp - TRL_ARGS]
    call obj_decref
    mov rdi, [rbp - TRL_ARGS + 16]
    call obj_decref
    test r12, r12
    jz .fail
    jmp .have_text
.expect_str:
    test eax, TYPE_FLAG_STR_SUBCLASS
    jz .not_str
.have_text:
    mov rdi, r12
    call tk_check_text
    ERR_M1 .drop
    mov rdi, [r12 + PyStrObject.ob_size]
    add rdi, 2                  ; a newline it may lack, and the NUL
    call tk_reserve
    mov rdi, [rbx + TokIter.inp]
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, [r12 + PyStrObject.ob_size]
    add [rbx + TokIter.inp], rdx
    call ap_memcpy
    mov rax, [rbx + TokIter.inp]
    mov byte [rax], 0
    mov rax, [rbx + TokIter.cur]
    mov [rbx + TokIter.line_start], rax
    mov rdi, r12
    call obj_decref
.finish:
    xor eax, eax
    pop r12
    leave
    ret
.raised:
    lea rdi, [rel exc_StopIteration_type]
    call tk_matches
    test eax, eax
    jnz .finish
    jmp .fail
.not_bytes:
    SET_EXC exc_TypeError_type, "readline() returned a non-bytes object"
    jmp .drop
.not_str:
    SET_EXC exc_TypeError_type, "readline() returned a non-string object"
.drop:
    XDECREF_V r12, rcx          ; anything at all can be what it returned
.fail:
    ; Nothing more can be read, and what there was is let go.
    mov dword [rbx + TokIter.erred], 1
    mov dword [rbx + TokIter.done], TKD_DECODE
    mov rax, [rbx + TokIter.buf]
    mov [rbx + TokIter.cur], rax
    mov [rbx + TokIter.inp], rax
    mov qword [rbx + TokIter.start], 0
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC tk_readline

;; ============================================================================
;; tk_nextc() -> rax = the next byte of the source, or -1: .done says why
;; ============================================================================
DEF_FUNC_BARE_LOCAL tk_nextc
    mov rcx, [rbx + TokIter.cur]
    cmp rcx, [rbx + TokIter.inp]
    je tk_next_line
    movzx eax, byte [rcx]
    inc rcx
    mov [rbx + TokIter.cur], rcx
    ret
END_FUNC tk_nextc

;; ============================================================================
;; tk_next_line() -> rax = the first byte of another line, or -1
;; ============================================================================
DEF_FUNC_LOCAL tk_next_line
    cmp dword [rbx + TokIter.done], TKD_OK
    jne .finish
    cmp qword [rbx + TokIter.start], 0
    jne .keep
    cmp dword [rbx + TokIter.mode], 0
    jne .keep
    mov rax, [rbx + TokIter.buf]
    mov [rbx + TokIter.cur], rax
    mov [rbx + TokIter.inp], rax
.keep:
    call tk_readline
    ERR_M1 .stop
    mov rcx, [rbx + TokIter.inp]
    cmp rcx, [rbx + TokIter.cur]
    je .end_of_file
    xor eax, eax
    cmp byte [rcx - 1], 10
    je .ended
    mov word [rcx], 10          ; a newline and a NUL
    inc qword [rbx + TokIter.inp]
    mov eax, 1
.ended:
    mov [rbx + TokIter.implicit_nl], eax
    inc dword [rbx + TokIter.lineno]
    mov rdi, [rbx + TokIter.cur]
    mov [rbx + TokIter.line_start], rdi
    xor esi, esi
    mov rdx, [rbx + TokIter.inp]
    sub rdx, rdi
    call memchr wrt ..plt
    test rax, rax
    jnz .null_byte
    leave
    jmp tk_nextc
.null_byte:
    CSTRING rdi, "source code cannot contain null bytes"
    call tk_error
    jmp .stop
.end_of_file:
    mov dword [rbx + TokIter.done], TKD_EOF
.stop:
    mov rax, [rbx + TokIter.inp]
    mov [rbx + TokIter.cur], rax
.finish:
    mov rax, -1
    leave
    ret
END_FUNC tk_next_line

;; ============================================================================
;; tk_continue() -> rax = 0, past a backslash's newline, or -1 with .done set
;; ============================================================================
DEF_FUNC_LOCAL tk_continue
    call tk_nextc
    cmp eax, 13
    jne .newline
    call tk_nextc
.newline:
    cmp eax, 10
    jne .other
    call tk_nextc
    cmp rax, -1
    je .end_of_file
    dec qword [rbx + TokIter.cur]
    xor eax, eax
    leave
    ret
.other:
    mov dword [rbx + TokIter.done], TKD_LINECONT
    mov rax, -1
    leave
    ret
.end_of_file:
    mov dword [rbx + TokIter.done], TKD_EOF
    mov rcx, [rbx + TokIter.inp]
    mov [rbx + TokIter.cur], rcx
    leave
    ret
END_FUNC tk_continue

;; ============================================================================
;; tk_digits() -> rax = the first byte after a run of digits that may have
;;   single underscores in it, or 0 with a SyntaxError
;; ============================================================================
DEF_FUNC_LOCAL tk_digits
.next:
    TK_NEXT
    TK_IS rax, TKC_DIGIT
    jnz .next
    cmp eax, '_'
    jne .out
    call tk_nextc
    TK_IS rax, TKC_DIGIT
    jnz .next
    TK_BACKUP rax
    CSTRING rdi, "invalid decimal literal"
    call tk_error
    xor eax, eax
.out:
    leave
    ret
END_FUNC tk_digits

;; ============================================================================
;; tk_number_end(rdi = the byte after a number, already read, rsi = the
;;   number's kind, C string) -> rax = 0 when it may follow one, or -1
;;
;; A keyword that can come after a number gets a warning; any other letter is
;; an error.
;; ============================================================================
TNE_KIND  equ 8
TNE_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tk_number_end, TNE_FRAME
    cmp dword [rbx + TokIter.extra], 0
    jne .fine
    TK_IS rdi, TKC_IDENT
    jz .fine
    mov [rbp - TNE_KIND], rsi
    mov rdx, [rbx + TokIter.cur]    ; the buffer ends in a newline and a NUL
%macro TK_KEYWORD 2             ; first letter, the rest
    cmp edi, %1
    jne %%other
%assign %%i 0
%rep %strlen(%2)
    %assign %%i %%i + 1
    %substr %%ch %2 %%i
    cmp byte [rdx + %%i - 1], %%ch
    jne .other
%endrep
    movzx eax, byte [rdx + %strlen(%2)]
    TK_IS rax, TKC_IDENT
    jnz .other
    jmp .keyword
%%other:
%endmacro
    TK_KEYWORD 'a', "nd"
    TK_KEYWORD 'e', "lse"
    TK_KEYWORD 'f', "or"
    TK_KEYWORD 'o', "r"
    TK_KEYWORD 'n', "ot"
    cmp edi, 'i'
    jne .other
    movzx eax, byte [rdx]
    cmp eax, 'f'
    je .keyword
    cmp eax, 'n'
    je .keyword
    cmp eax, 's'
    je .keyword
.other:
    cmp edi, 128
    jae .fine
    dec qword [rbx + TokIter.cur]
    CSTRING rdi, "invalid %s literal"
    mov rsi, [rbp - TNE_KIND]
    call tk_error
    mov rax, -1
    leave
    ret
.keyword:
    dec qword [rbx + TokIter.cur]
    CSTRING rdi, "invalid %s literal"
    mov rsi, [rbp - TNE_KIND]
    call tk_warn
    test rax, rax
    jnz .out
    inc qword [rbx + TokIter.cur]
.fine:
    xor eax, eax
.out:
    leave
    ret
END_FUNC tk_number_end

;; ============================================================================
;; tk_hex(rdi = where, rsi = a code point) -> nothing, with it written there as
;;   four or more capital hex digits, a C string
;; Clobbers: rax, rcx
;; ============================================================================
DEF_FUNC_BARE_LOCAL tk_hex
    mov ecx, 12
    cmp esi, 0x10000
    jb .next
    mov ecx, 16
    cmp esi, 0x100000
    jb .next
    mov ecx, 20
.next:
    mov eax, esi
    shr eax, cl
    and eax, 15
    add eax, '0'
    cmp eax, '9'
    jbe .digit
    add eax, 'A' - '9' - 1
.digit:
    mov [rdi], al
    inc rdi
    sub ecx, 4
    jns .next
    mov byte [rdi], 0
    ret
END_FUNC tk_hex

;; ============================================================================
;; tk_check_identifier() -> rax = 0 when .start to .cur is an identifier, or
;;   -1, with a SyntaxError for the first character that does not belong
;; ============================================================================
TCI_WANT  equ 8                 ; what the next character has to be
TCI_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL tk_check_identifier, TCI_FRAME
    push r12
    push r13
    mov r12, [rbx + TokIter.start]
    mov qword [rbp - TCI_WANT], UF_XID_START
.next:
    cmp r12, [rbx + TokIter.cur]
    jae .fine
    cmp byte [r12], 0x80
    jb .ascii                   ; the scan has looked at it already
    mov rdi, r12
    mov rsi, [rbx + TokIter.inp]
    call lex_cp_at
    test edx, edx
    jz .not_text
    mov r13d, eax
    add r12, rdx
    mov edi, eax
    call uflags_of
    test eax, [rbp - TCI_WANT]
    jz .bad
    jmp .following
.ascii:
    inc r12
.following:
    mov qword [rbp - TCI_WANT], UF_XID_CONT
    jmp .next
.fine:
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
.not_text:
    mov rdi, [rbx + TokIter.start]
    mov rsi, [rbx + TokIter.cur]
    sub rsi, rdi
    call tk_make_str            ; err: which is what it is called for
    mov dword [rbx + TokIter.done], TKD_DECODE
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
.bad:
    mov [rbx + TokIter.cur], r12
    mov [rbp - TCI_WANT], rax
    lea rdi, [rbx + TokIter.char2]
    mov esi, r13d
    call tk_hex
    test dword [rbp - TCI_WANT], UF_PRINTABLE
    jz .unprintable
    ; The character itself: its bytes are the ones just passed.
    lea rcx, [r12 - 1]
.lead:
    movzx eax, byte [rcx]
    and eax, 0xC0
    cmp eax, 0x80
    jne .copy
    dec rcx
    jmp .lead
.copy:
    xor eax, eax
    mov [rbx + TokIter.char1], rax
    lea rdx, [rbx + TokIter.char1]
.byte:
    mov al, [rcx]
    mov [rdx], al
    inc rcx
    inc rdx
    cmp rcx, r12
    jb .byte
    CSTRING rdi, "invalid character '%s' (U+%s)"
    lea rsi, [rbx + TokIter.char1]
    lea rdx, [rbx + TokIter.char2]
    jmp .raise
.unprintable:
    CSTRING rdi, "invalid non-printable character U+%s"
    lea rsi, [rbx + TokIter.char2]
.raise:
    call tk_error
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC tk_check_identifier

;; ============================================================================
;; tk_indentation(rdi = column, rsi = the column with a tab worth one) ->
;;   rax = 0, with .pending saying how many levels that is in or out, or -1
;;   with .done set
;; ============================================================================
DEF_FUNC_BARE_LOCAL tk_indentation
    mov ecx, [rbx + TokIter.indent]
    cmp edi, [rbx + TokIter.indents + rcx*4]
    je .same
    jg .deeper
.out:
    test ecx, ecx
    jz .left
    cmp edi, [rbx + TokIter.indents + rcx*4]
    jge .left
    dec dword [rbx + TokIter.pending]
    dec ecx
    jmp .out
.left:
    mov [rbx + TokIter.indent], ecx
    mov eax, TKD_DEDENT
    cmp edi, [rbx + TokIter.indents + rcx*4]
    jne .bad
.same:
    mov eax, TKD_TABSPACE
    cmp esi, [rbx + TokIter.alt_indents + rcx*4]
    jne .bad
    xor eax, eax
    ret
.deeper:
    mov eax, TKD_TOODEEP
    cmp ecx, TK_MAX_INDENT - 1
    jge .bad
    mov eax, TKD_TABSPACE
    cmp esi, [rbx + TokIter.alt_indents + rcx*4]
    jle .bad
    inc ecx
    mov [rbx + TokIter.indent], ecx
    mov [rbx + TokIter.indents + rcx*4], edi
    mov [rbx + TokIter.alt_indents + rcx*4], esi
    inc dword [rbx + TokIter.pending]
    xor eax, eax
    ret
.bad:
    mov [rbx + TokIter.done], eax
    mov rax, [rbx + TokIter.inp]
    mov [rbx + TokIter.cur], rax
    mov rax, -1
    ret
END_FUNC tk_indentation

;; ============================================================================
;; tk_string(rdi = the opening quote, already read) -> rax = TK_STRING, with
;;   the scan past its end, or TK_ERRORTOKEN
;; ============================================================================
TST_C     equ 8
TST_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL tk_string, TST_FRAME
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13d, 1                 ; how many quotes end it
    xor r14d, r14d              ; how many have been seen in a row
    mov eax, [rbx + TokIter.lineno]
    mov [rbx + TokIter.first_lineno], eax
    mov rax, [rbx + TokIter.line_start]
    mov [rbx + TokIter.first_line], rax
    call tk_nextc
    cmp rax, r12
    jne .one
    call tk_nextc
    cmp rax, r12
    jne .empty
    mov r13d, 3
    jmp .begin
.empty:
    mov r14d, 1
.one:
    TK_BACKUP rax
    cmp r14d, r13d
    je .ended
.begin:
    mov eax, [rbx + TokIter.done]
    cmp eax, TKD_ERROR
    je .after_error
    cmp eax, TKD_DECODE
    jne .next
    call tk_nextc               ; after either, a string is one byte long
    jmp .ended
.after_error:
    call tk_nextc
    jmp .error
.more:
    cmp r14d, r13d
    je .ended
.next:
    TK_NEXT
    cmp rax, -1
    je .no_more
    cmp eax, 10
    je .newline
.inside:
    cmp rax, r12
    je .quote
    xor r14d, r14d
    cmp eax, '\'
    jne .next
    call tk_nextc               ; whatever it is, it ends nothing
    cmp eax, 13
    jne .next
    call tk_nextc
    jmp .next
.quote:
    inc r14d
    jmp .more
.newline:
    cmp r13d, 1
    jne .inside
    jmp .unended
.no_more:
    mov ecx, [rbx + TokIter.done]
    cmp ecx, TKD_ERROR
    je .error
    cmp ecx, TKD_DECODE
    je .error
.unended:
    ; Go back to the opening quote, and complain there.
    mov [rbp - TST_C], rax
    mov rax, [rbx + TokIter.start]
    inc rax
    mov [rbx + TokIter.cur], rax
    mov rax, [rbx + TokIter.first_line]
    mov [rbx + TokIter.line_start], rax
    mov esi, [rbx + TokIter.lineno]
    mov eax, [rbx + TokIter.first_lineno]
    mov [rbx + TokIter.lineno], eax
    mov ecx, [rbx + TokIter.mode]
    test ecx, ecx
    jz .plain
    imul ecx, ecx, TokMode_size
    lea rcx, [rbx + rcx + TokIter.modes]
    cmp [rcx + TokMode.quote], r12d
    jne .plain
    cmp [rcx + TokMode.quote_size], r13d
    jne .plain
    CSTRING rdi, "f-string: expecting '}'"
    call tk_error
    jmp .error
.plain:
    CSTRING rdi, "unterminated string literal (detected at line %d)"
    CSTRING rax, "unterminated triple-quoted string literal (detected at line %d)"
    cmp r13d, 3
    cmove rdi, rax
    call tk_error
    cmp qword [rbp - TST_C], 10
    je .error
    mov dword [rbx + TokIter.done], TKD_UNENDED
.error:
    mov eax, TK_ERRORTOKEN
    jmp .out
.ended:
    mov eax, TK_STRING
.out:
    pop r14
    pop r13
    pop r12
    leave
    ret
END_FUNC tk_string

;; ============================================================================
;; tk_fstring_start(rdi = the opening quote, already read) -> rax =
;;   TK_FSTRING_START, with a mode row for it, or TK_ERRORTOKEN
;; ============================================================================
DEF_FUNC_LOCAL tk_fstring_start
    push r12
    push r13
    mov r12, rdi
    mov r13d, 1
    mov eax, [rbx + TokIter.lineno]
    mov [rbx + TokIter.first_lineno], eax
    mov rax, [rbx + TokIter.line_start]
    mov [rbx + TokIter.first_line], rax
    call tk_nextc
    cmp rax, r12
    jne .one
    call tk_nextc
    cmp rax, r12
    jne .empty
    mov r13d, 3
    jmp .sized
.empty:
    TK_BACKUP rax
    mov rax, r12
.one:
    TK_BACKUP rax
.sized:
    mov eax, [rbx + TokIter.mode]
    inc eax
    cmp eax, TK_MAX_FSTRING
    jae .too_many
    mov [rbx + TokIter.mode], eax
    imul eax, eax, TokMode_size
    lea rcx, [rbx + rax + TokIter.modes]
    mov dword [rcx + TokMode.fstring], 1
    mov dword [rcx + TokMode.braces], 0
    mov dword [rcx + TokMode.field], -1
    mov dword [rcx + TokMode.in_spec], 0
    mov [rcx + TokMode.quote], r12d
    mov [rcx + TokMode.quote_size], r13d
    mov eax, [rbx + TokIter.lineno]
    mov [rcx + TokMode.lineno], eax
    mov rax, [rbx + TokIter.line_start]
    mov [rcx + TokMode.line_start], rax
    mov rax, [rbx + TokIter.start]
    mov [rcx + TokMode.start], rax
    ; The prefix is f, rf or fr.
    mov edx, 1
    movzx esi, byte [rax]
    or esi, 0x20
    cmp esi, 'r'
    je .raw
    movzx esi, byte [rax + 1]
    or esi, 0x20
    cmp esi, 'r'
    je .raw
    xor edx, edx
.raw:
    mov [rcx + TokMode.raw], edx
    mov eax, TK_FSTRING_START
    pop r13
    pop r12
    leave
    ret
.too_many:
    CSTRING rdi, "too many nested f-strings"
    call tk_error
    mov eax, TK_ERRORTOKEN
    pop r13
    pop r12
    leave
    ret
END_FUNC tk_fstring_start

%macro TK_BASED_DIGIT 1         ; byte in rax, tk_based's r12; go to %1 if it is not a digit
    cmp r12d, TKC_HEX
    je %%hex
    cmp rax, '0'
    jl %1
    cmp rax, r12
    jge %1
    jmp %%is
%%hex:
    TK_IS rax, TKC_HEX
    jz %1
%%is:
%endmacro

;; ============================================================================
;; tk_based(rdi = its kind, C string, rsi = the digits allowed, TKC_HEX or the
;;   first character past them) -> rax = the first byte after the digits of a
;;   hexadecimal, octal or binary literal whose prefix has been read, or 0 with
;;   a SyntaxError
;; ============================================================================
TBS_KIND  equ 8
TBS_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL tk_based, TBS_FRAME
    push r12
    push r13
    mov [rbp - TBS_KIND], rdi
    mov r12, rsi
    call tk_nextc
.group:
    cmp eax, '_'
    jne .first
    call tk_nextc
.first:
    TK_BASED_DIGIT .not_digit
.next:
    call tk_nextc
    TK_BASED_DIGIT .group_end
    jmp .next
.group_end:
    cmp eax, '_'
    je .group
    cmp r12d, TKC_HEX
    je .out
    TK_IS rax, TKC_DIGIT
    jnz .wrong_digit
.out:
    pop r13
    pop r12
    leave
    ret
.not_digit:
    cmp r12d, TKC_HEX
    je .invalid
    TK_IS rax, TKC_DIGIT
    jz .invalid
.wrong_digit:
    mov [rbx + TokIter.char1], rax
    CSTRING rdi, "invalid digit '%s' in %s literal"
    lea rsi, [rbx + TokIter.char1]
    mov rdx, [rbp - TBS_KIND]
    jmp .raise
.invalid:
    TK_BACKUP rax
    CSTRING rdi, "invalid %s literal"
    mov rsi, [rbp - TBS_KIND]
.raise:
    call tk_error
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
END_FUNC tk_based

;; ============================================================================
;; tk_number(rdi = its first digit, or "." with .cur at the digit after it) ->
;;   rax = TK_NUMBER, with the scan past it, or TK_ERRORTOKEN
;; ============================================================================
TNM_ZEROS equ 8
TNM_E     equ 16
TNM_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tk_number, TNM_FRAME
    push r12
    cmp edi, '.'
    je .fraction
    cmp edi, '0'
    jne .decimal
    call tk_nextc
    mov ecx, eax
    or ecx, 0x20
    cmp ecx, 'x'
    je .hex
    cmp ecx, 'o'
    je .octal
    cmp ecx, 'b'
    je .binary
    ; Zeros, and then nothing but zeros unless it is not an int.
.zeros:
    cmp eax, '_'
    jne .zero
    call tk_nextc
    TK_IS rax, TKC_DIGIT
    jnz .zero
    TK_BACKUP rax
    TK_FAIL "invalid decimal literal"
.zero:
    cmp eax, '0'
    jne .zeros_end
    call tk_nextc
    jmp .zeros
.zeros_end:
    mov rcx, [rbx + TokIter.cur]
    mov [rbp - TNM_ZEROS], rcx
    xor r12d, r12d
    TK_IS rax, TKC_DIGIT
    jz .leading
    mov r12d, 1
    call tk_digits
    test rax, rax
    jz .error
.leading:
    cmp eax, '.'
    je .fraction
    mov ecx, eax
    or ecx, 0x20
    cmp ecx, 'e'
    je .exponent
    cmp ecx, 'j'
    je .imaginary
    test r12d, r12d
    jz .decimal_end
    cmp dword [rbx + TokIter.extra], 0
    jne .decimal_end
    TK_BACKUP rax
    CSTRING rdi, "leading zeros in decimal integer literals are not permitted; use an 0o prefix for octal integers"
    mov rcx, [rbx + TokIter.line_start]
    mov r8, [rbx + TokIter.start]
    inc r8
    sub r8, rcx
    mov r9, [rbp - TNM_ZEROS]
    sub r9, rcx
    call tk_error_at
    jmp .error
.hex:
    CSTRING rdi, "hexadecimal"
    mov esi, TKC_HEX
    jmp .based
.octal:
    CSTRING rdi, "octal"
    mov esi, '8'
    jmp .based
.binary:
    CSTRING rdi, "binary"
    mov esi, '2'
.based:
    mov r12, rdi
    call tk_based
    test rax, rax
    jz .error
    mov rsi, r12
    jmp .finish

.decimal:
    call tk_digits
    test rax, rax
    jz .error
    cmp eax, '.'
    jne .exponent_maybe
.fraction:
    call tk_nextc
    TK_IS rax, TKC_DIGIT
    jz .exponent_maybe
    call tk_digits
    test rax, rax
    jz .error
.exponent_maybe:
    mov ecx, eax
    or ecx, 0x20
    cmp ecx, 'e'
    jne .imaginary_maybe
.exponent:
    mov [rbp - TNM_E], rax
    call tk_nextc
    cmp eax, '+'
    je .signed
    cmp eax, '-'
    je .signed
    TK_IS rax, TKC_DIGIT
    jnz .exponent_digits
    ; Not an exponent: the number ended before the "e".
    TK_BACKUP rax
    mov rdi, [rbp - TNM_E]
    CSTRING rsi, "decimal"
    call tk_number_end
    test rax, rax
    jnz .error
    dec qword [rbx + TokIter.cur]
    jmp .number
.signed:
    call tk_nextc
    TK_IS rax, TKC_DIGIT
    jnz .exponent_digits
    TK_BACKUP rax
    TK_FAIL "invalid decimal literal"
.exponent_digits:
    call tk_digits
    test rax, rax
    jz .error
.imaginary_maybe:
    mov ecx, eax
    or ecx, 0x20
    cmp ecx, 'j'
    jne .decimal_end
.imaginary:
    call tk_nextc
    CSTRING rsi, "imaginary"
    jmp .finish
.decimal_end:
    CSTRING rsi, "decimal"
.finish:
    mov r12, rax
    mov rdi, rax
    call tk_number_end
    test rax, rax
    jnz .error
    TK_BACKUP r12
.number:
    mov eax, TK_NUMBER
    pop r12
    leave
    ret
.error:
    mov eax, TK_ERRORTOKEN
    pop r12
    leave
    ret
END_FUNC tk_number

;; ============================================================================
;; tk_bracket(rdi = a bracket, rsi = TokMode*) -> rax = 0, with it opened or
;;   closed, or -1
;; ============================================================================
TBR_C     equ 8
TBR_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL tk_bracket, TBR_FRAME
    push r12
    mov r12, rsi
    mov [rbp - TBR_C], rdi
    mov [rbx + TokIter.char1], rdi
    lea rsi, [rbx + TokIter.char1]  ; what every message names
    mov ecx, [rbx + TokIter.level]
    cmp edi, '('
    je .open
    cmp edi, '['
    je .open
    cmp edi, '{'
    jne .close
.open:
    cmp ecx, TK_MAX_LEVEL
    jge .too_many
    mov [rbx + TokIter.parens + rcx], dil
    mov eax, [rbx + TokIter.lineno]
    mov [rbx + TokIter.paren_lines + rcx*4], eax
    inc dword [rbx + TokIter.level]
    cmp dword [rbx + TokIter.mode], 0
    je .fine
    inc dword [r12 + TokMode.braces]
    jmp .fine

.close:
    cmp dword [rbx + TokIter.mode], 0
    je .in_code
    cmp edi, '}'
    jne .in_code
    cmp dword [r12 + TokMode.braces], 0
    je .single
.in_code:
    test ecx, ecx
    jnz .match
    cmp dword [rbx + TokIter.extra], 0
    jne .closed
    CSTRING rdi, "unmatched '%s'"
    jmp .raise
.match:
    dec ecx
    mov [rbx + TokIter.level], ecx
    cmp dword [rbx + TokIter.extra], 0
    jne .closed
    movzx eax, byte [rbx + TokIter.parens + rcx]
    mov edx, ')'
    cmp eax, '('
    je .expected
    lea edx, [rax + 2]          ; "[" and "{" are two before their pairs
.expected:
    cmp edi, edx
    jne .mismatch
.closed:
    cmp dword [rbx + TokIter.mode], 0
    je .fine
    mov ecx, [r12 + TokMode.braces]
    dec ecx
    mov [r12 + TokMode.braces], ecx
    js .unmatched
    cmp edi, '}'
    jne .fine
    cmp ecx, [r12 + TokMode.field]
    jne .fine
    dec dword [r12 + TokMode.field]     ; the field ends, and the text goes on
    mov dword [r12 + TokMode.fstring], 1
    mov dword [r12 + TokMode.in_spec], 0
.fine:
    xor eax, eax
    pop r12
    leave
    ret

.mismatch:
    cmp eax, '{'
    jne .differ
    cmp dword [rbx + TokIter.mode], 0
    je .differ
    mov edx, [r12 + TokMode.braces]
    dec edx
    cmp edx, [r12 + TokMode.field]
    je .unmatched               ; it is the field's own brace that is open
.differ:
    mov [rbx + TokIter.char2], rax
    lea rdx, [rbx + TokIter.char2]
    mov ecx, [rbx + TokIter.paren_lines + rcx*4]
    CSTRING rdi, "closing parenthesis '%s' does not match opening parenthesis '%s'"
    cmp ecx, [rbx + TokIter.lineno]
    je .raise
    CSTRING rdi, "closing parenthesis '%s' does not match opening parenthesis '%s' on line %d"
    jmp .raise
.unmatched:
    CSTRING rdi, "f-string: unmatched '%s'"
    jmp .raise
.single:
    CSTRING rdi, "f-string: single '}' is not allowed"
    jmp .raise
.too_many:
    CSTRING rdi, "too many nested parentheses"
.raise:
    call tk_error
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC tk_bracket

;; ============================================================================
;; tk_code(rdi = TokMode*) -> rax = the type of the next token, read as code;
;;   its text is .tok_start to .tok_end
;; ============================================================================
TKN_COL     equ 8
TKN_ALT     equ 16
TKN_CONT    equ 24              ; the column of the first backslash, or 0
TKN_FRAME   equ 24              ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL tk_code, TKN_FRAME
    push r12
    push r13
    push r14
    mov r12, rdi
    xor eax, eax
    mov [rbx + TokIter.tok_start], rax
    mov [rbx + TokIter.tok_end], rax
.next_line:
    mov qword [rbx + TokIter.start], 0
    xor r14d, r14d              ; 1 = nothing but space and a comment
    cmp dword [rbx + TokIter.at_bol], 0
    je .indented

    xor eax, eax
    mov [rbx + TokIter.at_bol], eax
    mov [rbp - TKN_COL], rax
    mov [rbp - TKN_ALT], rax
    mov [rbp - TKN_CONT], rax
.space:
    TK_NEXT
    cmp eax, ' '
    je .one_column
    cmp eax, 9
    je .tab
    cmp eax, 12
    je .form_feed
    cmp eax, '\'
    jne .first
    ; The first backslash decides the indentation of what it joins.
    cmp qword [rbp - TKN_CONT], 0
    jne .join
    mov rax, [rbp - TKN_COL]
    mov [rbp - TKN_CONT], rax
.join:
    call tk_continue
    test rax, rax
    jz .space
    jmp .error
.tab:
    mov rax, [rbp - TKN_COL]
    and rax, -8
    add rax, 7
    mov [rbp - TKN_COL], rax
.one_column:
    inc qword [rbp - TKN_COL]
    inc qword [rbp - TKN_ALT]
    jmp .space
.form_feed:
    xor eax, eax
    mov [rbp - TKN_COL], rax
    mov [rbp - TKN_ALT], rax
    jmp .space
.first:
    TK_BACKUP rax
    cmp eax, '#'
    je .blank
    cmp eax, 10
    je .blank
    cmp eax, 13
    je .blank
    cmp dword [rbx + TokIter.level], 0
    jne .indented
    mov rdi, [rbp - TKN_COL]
    mov rsi, [rbp - TKN_ALT]
    mov rax, [rbp - TKN_CONT]
    test rax, rax
    cmovnz rdi, rax
    cmovnz rsi, rax
    call tk_indentation
    test rax, rax
    jnz .error
    jmp .indented
.blank:
    mov r14d, 1

.indented:
    mov rcx, [rbx + TokIter.cur]
    mov [rbx + TokIter.start], rcx
    mov eax, [rbx + TokIter.pending]
    test eax, eax
    jz .again
    mov edx, [rbx + TokIter.extra]
    js .dedent
    dec dword [rbx + TokIter.pending]
    mov eax, TK_INDENT
    test edx, edx
    jz .out
    mov rdx, [rbx + TokIter.buf]
    mov [rbx + TokIter.tok_start], rdx
    mov [rbx + TokIter.tok_end], rcx
    jmp .out
.dedent:
    inc dword [rbx + TokIter.pending]
    mov eax, TK_DEDENT
    test edx, edx
    jz .out
    mov [rbx + TokIter.tok_start], rcx
    mov [rbx + TokIter.tok_end], rcx
    jmp .out

.again:
    mov qword [rbx + TokIter.start], 0
.skip:
    TK_NEXT
    TK_IS rax, TKC_SPACE
    jnz .skip
    mov rcx, [rbx + TokIter.cur]
    dec rcx
    mov [rbx + TokIter.start], rcx
    mov r13, rax                ; the character, from here on

    cmp eax, '#'
    jne .not_comment
.comment:
    TK_NEXT
    mov r13, rax
    cmp rax, -1
    je .comment_end
    cmp eax, 10
    je .comment_end
    cmp eax, 13
    jne .comment
.comment_end:
    cmp dword [rbx + TokIter.extra], 0
    je .not_comment
    TK_BACKUP r13
    mov [rbx + TokIter.comment_nl], r14d
    TK_TOKEN TK_COMMENT

.not_comment:
    cmp r13, -1
    je .end_of_file
    TK_IS r13, TKC_START
    jz .not_name

    ; A name, unless it turns out to be a string's prefix.  What may still
    ; follow: one of b and f, one r, or u alone.
    xor edx, edx                ; 1 = seen b, 2 = r, 4 = u, 8 = f
.prefix:
    mov ecx, r13d
    or ecx, 0x20
    mov eax, 1
    mov esi, 1 | 4 | 8
    cmp ecx, 'b'
    je .prefix_letter
    mov eax, 8
    cmp ecx, 'f'
    je .prefix_letter
    mov eax, 2
    mov esi, 2 | 4
    cmp ecx, 'r'
    je .prefix_letter
    mov eax, 4
    mov esi, 1 | 2 | 4 | 8
    cmp ecx, 'u'
    jne .name
.prefix_letter:
    test edx, esi
    jnz .name
    or edx, eax
    mov [rbp - TKN_COL], rdx
    call tk_nextc
    mov r13, rax
    mov rdx, [rbp - TKN_COL]
    cmp eax, '"'
    je .prefixed
    cmp eax, "'"
    jne .prefix
.prefixed:
    test edx, 8
    jz .string
    mov rdi, r13
    call tk_fstring_start
    mov edx, eax
    jmp .token

.name:
    mov rax, r13
    xor r13d, r13d              ; every byte of it or'd together
.name_next:
    TK_IS rax, TKC_IDENT
    jz .name_end
    or r13d, eax
    TK_NEXT
    jmp .name_next
.name_end:
    TK_BACKUP rax
    test r13d, 0x80
    jz .name_fine
    cmp dword [rbx + TokIter.extra], 0
    jne .name_fine
    call tk_check_identifier
    test rax, rax
    jnz .error
.name_fine:
    mov rcx, [rbx + TokIter.start]
    mov rax, [rbx + TokIter.cur]
    sub rax, rcx
    cmp rax, 5
    jne .plain_name
    mov edx, TK_ASYNC
    cmp dword [rcx], 'asyn'
    jne .not_async
    cmp byte [rcx + 4], 'c'
    je .token
.not_async:
    mov edx, TK_AWAIT
    cmp dword [rcx], 'awai'
    jne .plain_name
    cmp byte [rcx + 4], 't'
    je .token
.plain_name:
    TK_TOKEN TK_NAME

.not_name:
    cmp r13d, 13
    jne .newline_maybe
    call tk_nextc
    mov r13, rax
.newline_maybe:
    cmp r13d, 10
    jne .not_newline
    mov dword [rbx + TokIter.at_bol], 1
    test r14d, r14d
    jnz .blank_line
    cmp dword [rbx + TokIter.level], 0
    jg .blank_line
    cmp dword [rbx + TokIter.comment_nl], 0
    je .newline
    cmp dword [rbx + TokIter.extra], 0
    jne .nl
.newline:
    mov rcx, [rbx + TokIter.start]
    mov rax, [rbx + TokIter.cur]
    dec rax                     ; without the "\n"
    mov [rbx + TokIter.tok_start], rcx
    mov [rbx + TokIter.tok_end], rax
    mov eax, TK_NEWLINE
    jmp .out
.blank_line:
    cmp dword [rbx + TokIter.extra], 0
    je .next_line
.nl:
    mov dword [rbx + TokIter.comment_nl], 0
    TK_TOKEN TK_NL

.not_newline:
    cmp r13d, '.'
    jne .not_dot
    call tk_nextc
    TK_BACKUP rax
    TK_IS rax, TKC_DIGIT
    jnz .number
    mov rcx, [rbx + TokIter.cur]    ; the line ends in a newline, so two fit
    cmp word [rcx], '..'
    je .ellipsis
    TK_TOKEN TK_DOT
.ellipsis:
    add qword [rbx + TokIter.cur], 2
    TK_TOKEN TK_ELLIPSIS

.not_dot:
    TK_IS r13, TKC_DIGIT
    jz .not_number
.number:
    mov rdi, r13
    call tk_number
    mov edx, eax
    jmp .token

.not_number:
    cmp r13d, '"'
    je .string
    cmp r13d, "'"
    je .string
    cmp r13d, '\'
    jne .operator
    call tk_continue
    test rax, rax
    jz .again
    jmp .error
.string:
    mov rdi, r13
    call tk_string
    mov edx, eax
    jmp .token

.operator:
    cmp r13d, ':'
    jne .two
    cmp dword [rbx + TokIter.mode], 0
    je .two
    mov ecx, [r12 + TokMode.field]
    test ecx, ecx
    js .two
    mov eax, [r12 + TokMode.braces]
    dec eax
    cmp eax, ecx
    jne .two
    mov dword [r12 + TokMode.fstring], 1    ; a format comes after it
    mov dword [r12 + TokMode.in_spec], 1
    TK_TOKEN TK_COLON

.two:
    call tk_nextc
    cmp r13d, 127
    ja .back                    ; an end of file, or what "\r" let through
    cmp eax, '='
    je .with_equal
    cmp eax, '>'
    je .before_greater
    cmp rax, r13
    jne .back
    mov edx, 35                 ; "**", and 46 with "="
    mov r14d, 46
    cmp eax, '*'
    je .doubled
    mov edx, 47
    mov r14d, 48
    cmp eax, '/'
    je .doubled
    mov edx, 33
    mov r14d, 44
    cmp eax, '<'
    jne .back
.doubled:
    mov rcx, [rbx + TokIter.cur]
    cmp byte [rcx], '='
    jne .token
    inc qword [rbx + TokIter.cur]
    mov edx, r14d
    jmp .token
.before_greater:
    mov edx, TK_RARROW
    cmp r13d, '-'
    je .token
    mov edx, TK_NOTEQUAL        ; "<>"
    cmp r13d, '<'
    je .token
    mov edx, 34
    mov r14d, 45
    cmp r13d, '>'
    je .doubled
    jmp .back
.with_equal:
    lea rcx, [rel tk_with_equal]
    movzx edx, byte [rcx + r13]
    cmp edx, TK_OP
    jne .token
.back:
    TK_BACKUP rax

    mov eax, r13d
    and eax, ~0x20              ; "[" with "{", and "]" with "}"
    cmp eax, '['
    je .bracket
    cmp eax, ']'
    je .bracket
    cmp r13d, '('
    je .bracket
    cmp r13d, ')'
    jne .single
.bracket:
    mov rdi, r13
    mov rsi, r12
    call tk_bracket
    test rax, rax
    jnz .error
.single:
    cmp r13d, 128
    jae .other
    cmp r13d, 127
    je .unprintable
    cmp r13d, ' '
    jb .unprintable
    lea rcx, [rel tk_one_char]
    movzx edx, byte [rcx + r13]
    jmp .token
.other:
    TK_TOKEN TK_OP
.unprintable:
    lea rdi, [rbx + TokIter.char1]
    mov esi, r13d
    call tk_hex
    lea rax, [rbx + TokIter.char1]
    TK_FAIL "invalid non-printable character U+%s", rax

.end_of_file:
    cmp dword [rbx + TokIter.level], 0
    jne .error
    cmp dword [rbx + TokIter.done], TKD_EOF
    jne .error
    xor eax, eax                ; TK_ENDMARKER
    jmp .out
.token:
    cmp edx, TK_ERRORTOKEN
    je .error
    mov rcx, [rbx + TokIter.start]
    mov rax, [rbx + TokIter.cur]
    mov [rbx + TokIter.tok_start], rcx
    mov [rbx + TokIter.tok_end], rax
    mov eax, edx
    jmp .out
.error:
    mov eax, TK_ERRORTOKEN
.out:
    pop r14
    pop r13
    pop r12
    leave
    ret
END_FUNC tk_code

;; ============================================================================
;; tk_text(rdi = TokMode*) -> rax = the type of the next token, read as the
;;   text of an f-string; its own text is .tok_start to .tok_end
;; ============================================================================
TKX_SPEC  equ 8
TKX_FRAME equ 16                ; + 4 pushes = 48, 16-aligned
DEF_FUNC_LOCAL tk_text, TKX_FRAME
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    xor r14d, r14d              ; quotes seen in a row
    xor r15d, r15d              ; 1 = after "\N{"
    mov rax, [rbx + TokIter.cur]
    mov [rbx + TokIter.start], rax
    mov eax, [rbx + TokIter.lineno]
    mov [rbx + TokIter.first_lineno], eax

    ; A field starts here: there is no text before it.
    call tk_nextc
    mov r13, rax
    cmp eax, '{'
    jne .not_field
    call tk_nextc
    TK_BACKUP rax
    dec qword [rbx + TokIter.cur]
    cmp eax, '{'
    je .at_end
    call .open_field
    test eax, eax
    jnz .too_deep
    mov rdi, r12
    call tk_code
    jmp .return
.not_field:
    TK_BACKUP r13
.at_end:
    xor r13d, r13d
.closing:
    call tk_nextc
    cmp eax, [r12 + TokMode.quote]
    jne .not_end
    inc r13d
    cmp r13d, [r12 + TokMode.quote_size]
    jb .closing
    dec dword [rbx + TokIter.mode]
    mov edx, TK_FSTRING_END
    jmp .token
.not_end:
    TK_BACKUP rax
    mov rax, [rbx + TokIter.line_start]
    mov [rbx + TokIter.first_line], rax

.more:
    cmp r14d, [r12 + TokMode.quote_size]
    je .ended
.next:
    TK_NEXT
    mov r13, rax
    mov ecx, [rbx + TokIter.done]
    cmp ecx, TKD_ERROR
    je .error
    cmp ecx, TKD_DECODE
    je .error
    xor ecx, ecx
    cmp dword [r12 + TokMode.in_spec], 0
    je .in_spec_known
    cmp dword [r12 + TokMode.field], 0
    setge cl
.in_spec_known:
    mov [rbp - TKX_SPEC], rcx
    cmp r13, -1
    je .unended
    cmp eax, 10
    jne .inside
    cmp dword [r12 + TokMode.quote_size], 1
    jne .inside
    test ecx, ecx
    jz .unended
    ; The line ends inside a format, and so does the format.
    dec qword [rbx + TokIter.cur]
    mov dword [r12 + TokMode.fstring], 0
    mov dword [r12 + TokMode.in_spec], 0
    jmp .middle

.inside:
    cmp eax, [r12 + TokMode.quote]
    jne .not_quote
    inc r14d
    jmp .more
.not_quote:
    xor r14d, r14d
    cmp eax, '{'
    je .open
    cmp eax, '}'
    je .close
    cmp eax, '\'
    jne .next

    call tk_nextc
    cmp eax, 13
    jne .escaped
    call tk_nextc
.escaped:
    mov r13, rax
    cmp eax, '{'
    je .escaped_brace
    cmp eax, '}'
    je .escaped_brace
    cmp eax, 'N'
    jne .next
    cmp dword [r12 + TokMode.raw], 0
    jne .next
    call tk_nextc
    cmp eax, '{'
    je .named
    TK_BACKUP rax
    jmp .next
.named:
    mov r15d, 1
    jmp .next
.escaped_brace:
    ; It escapes nothing, so the brace is read again as what it is.
    cmp dword [r12 + TokMode.raw], 0
    jne .brace_back
    mov [rbx + TokIter.char1], r13
    CSTRING rdi, "invalid escape sequence '\%s'"
    lea rsi, [rbx + TokIter.char1]
    call tk_warn
    test rax, rax
    jnz .error
.brace_back:
    dec qword [rbx + TokIter.cur]
    jmp .next

.open:
    call tk_nextc
    cmp eax, '{'
    jne .open_one
    cmp qword [rbp - TKX_SPEC], 0
    je .doubled
.open_one:
    TK_BACKUP rax
    dec qword [rbx + TokIter.cur]
    call .open_field
    test eax, eax
    jnz .too_deep
    mov dword [r12 + TokMode.in_spec], 0
    jmp .middle
.close:
    test r15d, r15d
    jnz .middle                 ; the end of "\N{...}"
    call tk_nextc
    cmp eax, '}'
    jne .close_one
    cmp qword [rbp - TKX_SPEC], 0
    jne .close_one
    cmp dword [r12 + TokMode.braces], 0
    jne .close_one
.doubled:
    ; "{{" and "}}" are one in the text, and both are passed.
    mov rcx, [rbx + TokIter.start]
    mov rax, [rbx + TokIter.cur]
    dec rax
    mov [rbx + TokIter.tok_start], rcx
    mov [rbx + TokIter.tok_end], rax
    mov eax, TK_FSTRING_MIDDLE
    jmp .return
.close_one:
    TK_BACKUP rax
    dec qword [rbx + TokIter.cur]
    mov dword [r12 + TokMode.fstring], 0
    jmp .middle

.ended:
    mov eax, [r12 + TokMode.quote_size]
    sub [rbx + TokIter.cur], rax    ; they are the next token
.middle:
    mov edx, TK_FSTRING_MIDDLE
.token:
    mov rcx, [rbx + TokIter.start]
    mov rax, [rbx + TokIter.cur]
    mov [rbx + TokIter.tok_start], rcx
    mov [rbx + TokIter.tok_end], rax
    mov eax, edx
    jmp .return

.unended:
    mov rax, [r12 + TokMode.start]
    inc rax
    mov [rbx + TokIter.cur], rax
    mov rax, [r12 + TokMode.line_start]
    mov [rbx + TokIter.line_start], rax
    mov esi, [rbx + TokIter.lineno]
    mov eax, [r12 + TokMode.lineno]
    mov [rbx + TokIter.lineno], eax
    CSTRING rdi, "unterminated f-string literal (detected at line %d)"
    cmp dword [r12 + TokMode.quote_size], 3
    jne .unended_raise
    CSTRING rdi, "unterminated triple-quoted f-string literal (detected at line %d)"
    call tk_error
    cmp r13d, 10
    je .error
    mov dword [rbx + TokIter.done], TKD_UNENDED
    jmp .error
.too_deep:
    CSTRING rdi, "f-string: expressions nested too deeply"
.unended_raise:
    call tk_error
.error:
    mov eax, TK_ERRORTOKEN
.return:
    pop r15
    pop r14
    pop r13
    pop r12
    leave
    ret

; -> eax = 1 when that is one field too many.  Otherwise code comes next.
.open_field:
    mov ecx, [r12 + TokMode.field]
    inc ecx
    mov [r12 + TokMode.field], ecx
    mov eax, 1
    cmp ecx, TK_MAX_FIELDS
    jge .opened
    xor eax, eax
    mov [r12 + TokMode.fstring], eax
.opened:
    ret
END_FUNC tk_text

;; ============================================================================
;; tk_columns(rdi = a str, rsi = from, rdx = to, byte offsets) -> rax = how many
;;   characters that is
;; ============================================================================
DEF_FUNC_BARE_LOCAL tk_columns
    mov rax, rdx
    sub rax, rsi
    mov rcx, [rdi + PyStrObject.ob_size]
    cmp rcx, [rdi + PyStrObject.ob_length]
    je .out                     ; ASCII
    test rsi, rsi
    js .out
    inc rcx                     ; a token may take in the newline added to it
    cmp rdx, rcx
    jg .out
    lea rdi, [rdi + rsi + PyStrObject.data]
    mov rsi, rax
    jmp tk_chars
.out:
    ret
END_FUNC tk_columns

;; ============================================================================
;; tk_pair(rdi, rsi = two small ints) -> rax = a tuple of them
;; ============================================================================
TPR_A     equ 8
TPR_B     equ 16
TPR_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL tk_pair, TPR_FRAME
    add rdi, [rel v_int_bias]
    add rsi, [rel v_int_bias]
    mov [rbp - TPR_A], rdi
    mov [rbp - TPR_B], rsi
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - TPR_A]
    mov [rcx], rdx
    mov rdx, [rbp - TPR_B]
    mov [rcx + 8], rdx
    leave
    ret
END_FUNC tk_pair

;; ============================================================================
;; tk_iternext(rdi = a TokenizerIter) -> rax = the next token's tuple, or 0 at
;;   the end
;; Fails: 0
;; ============================================================================
TIN_COL     equ 8
TIN_END     equ 16
TIN_LINE    equ 24              ; the line numbers
TIN_ENDLINE equ 32
TIN_BYTE    equ 40              ; the token's offset in its line, or -1
TIN_TRAIL   equ 48              ; 1 = after the last line
TIN_FIRST   equ 56
TIN_FRAME   equ 56              ; + 5 pushes = 96, 16-aligned
DEF_FUNC_LOCAL tk_iternext, TIN_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    xor r13d, r13d              ; the token's text
    xor r14d, r14d              ; its line
    ; readline() can get back here, and so can another thread.
    xor eax, eax
    mov edx, 1
    lock cmpxchg [rbx + TokIter.busy], edx
    jnz .busy

    mov eax, [rbx + TokIter.mode]
    imul eax, eax, TokMode_size
    lea rdi, [rbx + rax + TokIter.modes]
    cmp dword [rdi + TokMode.fstring], 0
    jne .text
    call tk_code
    jmp .scanned
.text:
    call tk_text
.scanned:
    mov r12d, eax
    cmp dword [rbx + TokIter.erred], 0
    jne .error
    cmp eax, TK_ERRORTOKEN
    je .error
    cmp dword [rbx + TokIter.finished], 0
    jne .finished
    ; The line after an indented one can be what is wrong, and then there are
    ; dedents to answer first.  CPython has this exception wait as well.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .nothing_held
    mov [rbx + TokIter.held], rax
    mov qword [gs:ThreadState.current_exception], 0
.nothing_held:

    mov rdi, [rbx + TokIter.tok_start]
    mov rsi, [rbx + TokIter.tok_end]
    sub rsi, rdi                ; both are 0 for a token with no text
    jnz .text_at
    lea rdi, [rel tk_empty]
.text_at:
    call tk_make_str
    ERR_NULL .error
    mov r13, rax

    xor eax, eax
    test r12d, r12d
    jz .trailing
    cmp r12d, TK_DEDENT
    jne .have_trail
    cmp dword [rbx + TokIter.done], TKD_EOF
    jne .have_trail
.trailing:
    mov eax, 1
.have_trail:
    mov [rbp - TIN_TRAIL], rax
    mov rdi, [rbx + TokIter.line_start]
    mov eax, [rbx + TokIter.lineno]
    mov [rbp - TIN_ENDLINE], rax
    cmp r12d, TK_FSTRING_MIDDLE
    je .string
    cmp r12d, TK_STRING
    jne .have_line
.string:
    mov rdi, [rbx + TokIter.first_line]
    mov eax, [rbx + TokIter.first_lineno]
.have_line:
    mov [rbp - TIN_LINE], rax
    mov [rbp - TIN_FIRST], rdi
    mov qword [rbp - TIN_COL], -1
    mov qword [rbp - TIN_END], -1

    cmp qword [rbp - TIN_TRAIL], 0
    je .in_source
    cmp dword [rbx + TokIter.extra], 0
    je .in_source
    lea rdi, [rel tk_empty]
    xor esi, esi
    call str_new_heap
    mov r14, rax
    mov eax, [rbp - TIN_LINE]
    mov [rbx + TokIter.last_lineno], eax
    inc eax
    mov [rbp - TIN_LINE], rax
    mov [rbp - TIN_ENDLINE], rax
    mov qword [rbp - TIN_COL], 0
    mov qword [rbp - TIN_END], 0
    jmp .build

.in_source:
    ; Tokens of one line share its str, and count their columns from the last.
    xor r15d, r15d              ; 1 = another line
    mov eax, [rbx + TokIter.lineno]
    cmp eax, [rbx + TokIter.last_lineno]
    je .same_line
    mov rsi, [rbx + TokIter.inp]
    sub rsi, rdi
    jle .sized
    movsxd rax, dword [rbx + TokIter.implicit_nl]
    sub rsi, rax
.sized:
    call str_new_heap
    mov rdi, [rbx + TokIter.last_line]
    mov [rbx + TokIter.last_line], rax
    mov qword [rbx + TokIter.last_diff], 0
    test rdi, rdi
    jz .replaced
    call obj_decref
.replaced:
    mov r15d, 1
.same_line:
    mov r14, [rbx + TokIter.last_line]
    test r14, r14
    jz .nothing                 ; there was no source at all
    INCREF r14
    mov eax, [rbp - TIN_LINE]
    mov [rbx + TokIter.last_lineno], eax

    mov rdx, -1
    mov rax, [rbx + TokIter.tok_start]
    test rax, rax
    jz .have_byte
    sub rax, [rbp - TIN_FIRST]
    js .have_byte
    mov rdx, rax
    mov [rbp - TIN_BYTE], rdx
    test r15d, r15d
    jz .from_last
    mov rdi, r14
    xor esi, esi
    call tk_columns
    mov [rbp - TIN_COL], rax
    mov rdx, [rbp - TIN_BYTE]
    mov rcx, rdx
    sub rcx, rax
    mov [rbx + TokIter.last_diff], rcx
    jmp .have_byte
.from_last:
    mov rax, rdx
    sub rax, [rbx + TokIter.last_diff]
    mov [rbp - TIN_COL], rax
.have_byte:
    mov [rbp - TIN_BYTE], rdx
    mov rdx, [rbx + TokIter.tok_end]
    test rdx, rdx
    jz .adjust
    sub rdx, [rbx + TokIter.line_start]
    js .adjust
    mov rax, [rbp - TIN_LINE]
    cmp rax, [rbp - TIN_ENDLINE]
    jne .spans
    mov rdi, r14
    mov rsi, [rbp - TIN_BYTE]
    call tk_columns
    mov rcx, [rbx + TokIter.tok_end]
    sub rcx, [rbx + TokIter.tok_start]
    sub rcx, rax
    add [rbx + TokIter.last_diff], rcx
    add rax, [rbp - TIN_COL]
    mov [rbp - TIN_END], rax
    jmp .adjust
.spans:
    mov rdi, [rbx + TokIter.line_start]
    mov rsi, rdx
    mov r15, rdx
    call tk_chars
    mov [rbp - TIN_END], rax
    sub r15, rax
    add [rbx + TokIter.last_diff], r15

.adjust:
    ; What the tokenize module was before it had this under it.
    cmp dword [rbx + TokIter.extra], 0
    je .build
    cmp r12d, TK_NEWLINE
    je .newline
    cmp r12d, TK_NL
    je .nl
    cmp r12d, TK_DEDENT
    jbe .build
    cmp r12d, TK_OP
    jb .operator
    cmp r12d, TK_AWAIT
    je .name
    cmp r12d, TK_ASYNC
    jne .build
.name:
    mov r12d, TK_NAME
    jmp .build
.operator:
    mov r12d, TK_OP
    jmp .build
.newline:
    inc qword [rbp - TIN_END]
    cmp dword [rbx + TokIter.implicit_nl], 0
    jne .build                  ; its text is empty already
    lea rdi, [rel tk_lf]
    mov esi, 1
    mov rax, [rbx + TokIter.start]
    cmp byte [rax], 13
    jne .replace_text
    lea rdi, [rel tk_crlf]
    mov esi, 2
    jmp .replace_text
.nl:
    cmp dword [rbx + TokIter.implicit_nl], 0
    je .build
    lea rdi, [rel tk_empty]
    xor esi, esi
.replace_text:
    call str_new_heap
    mov rdi, r13
    mov r13, rax
    call obj_decref

.build:
    mov edi, 5
    call tuple_new
    mov r15, rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov eax, r12d
    add rax, [rel v_int_bias]
    mov [rcx], rax
    mov [rcx + 8], r13
    mov [rcx + 32], r14
    mov rdi, [rbp - TIN_LINE]
    mov rsi, [rbp - TIN_COL]
    call tk_pair
    mov rcx, [r15 + PyTupleObject.ob_item]
    mov [rcx + 16], rax
    mov rdi, [rbp - TIN_ENDLINE]
    mov rsi, [rbp - TIN_END]
    call tk_pair
    mov rcx, [r15 + PyTupleObject.ob_item]
    mov [rcx + 24], rax
    mov rax, r15
    test r12d, r12d
    jnz .release
    mov dword [rbx + TokIter.finished], 1
    jmp .release

.nothing:
    mov dword [rbx + TokIter.finished], 1
    mov rdi, r13
    call obj_decref
    xor eax, eax
    jmp .release
.finished:
    SET_EXC exc_StopIteration_type, "EOF"
    jmp .none
.error:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .none
    xor eax, eax
    xchg rax, [rbx + TokIter.held]
    mov [gs:ThreadState.current_exception], rax
    test rax, rax
    jnz .none
    call tk_report
.none:
    RET_NULL
.release:
    mov dword [rbx + TokIter.busy], 0
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.busy:
    SET_EXC exc_ValueError_type, "TokenizerIter already executing"
    RET_NULL
    jmp .out
END_FUNC tk_iternext

;; ============================================================================
;; tk_iter(rdi = self) -> rax = self
;; ============================================================================
DEF_FUNC_BARE_LOCAL tk_iter
    mov rax, rdi
    INCREF rax
    ret
END_FUNC tk_iter

;; ============================================================================
;; tk_dealloc(rdi = a TokenizerIter) -> nothing
;; ============================================================================
DEF_FUNC_LOCAL tk_dealloc, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + TokIter.readline]
    XDECREF_V rdi, rcx
    mov rdi, [rbx + TokIter.encoding]
    test rdi, rdi
    jz .no_encoding
    call obj_decref
.no_encoding:
    mov rdi, [rbx + TokIter.last_line]
    test rdi, rdi
    jz .no_line
    call obj_decref
.no_line:
    mov rdi, [rbx + TokIter.held]
    test rdi, rdi
    jz .no_exception
    call obj_decref
.no_exception:
    mov rdi, [rbx + TokIter.buf]
    call ap_free
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC tk_dealloc

;; ============================================================================
;; tk_new(rdi = type, rsi = args, rdx = nargs) -> rax =
;;   TokenizerIter(readline, /, *, extra_tokens, encoding='utf-8')
;; Fails: 0
;; ============================================================================
TNW_READ  equ 24                ; three slots
TNW_EXTRA equ 16
TNW_ENC   equ 8
TNW_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL tk_new, TNW_FRAME
    push rbx
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel tk_spec_new]
    lea rcx, [rbp - TNW_READ]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - TNW_EXTRA]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - TNW_EXTRA], rax
    mov rdi, [rbp - TNW_ENC]
    test rdi, rdi
    jz .checked
    call value_type
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .not_str
    mov rcx, [rbp - TNW_ENC]
    lea rdi, [rcx + PyStrObject.data]
    xor esi, esi
    mov rdx, [rcx + PyStrObject.ob_size]
    call memchr wrt ..plt
    test rax, rax
    jnz .has_nul
.checked:
    mov edi, TokIter_size
    call ap_malloc
    mov rbx, rax
    ; The tables past .modes' first row are written before they are read.
    lea rdi, [rbx + PyObject.ob_type]
    xor eax, eax
    mov ecx, (TokIter.indents - PyObject.ob_type) / 8
    rep stosq
    mov [rbx + TokIter.indents], eax
    mov [rbx + TokIter.alt_indents], eax
    mov qword [rbx + TokIter.modes + TokMode.fstring], rax  ; and .braces
    mov qword [rbx + TokIter.modes + TokMode.field], rax    ; and .in_spec
    INIT_OBJ_RC rbx
    lea rax, [rel tk_iter_type]
    mov [rbx + PyObject.ob_type], rax
    mov dword [rbx + TokIter.at_bol], 1
    mov eax, [rbp - TNW_EXTRA]
    mov [rbx + TokIter.extra], eax
    mov rdi, [rbp - TNW_READ]
    mov [rbx + TokIter.readline], rdi
    INCREF_V rdi, rcx
    mov rdi, [rbp - TNW_ENC]
    test rdi, rdi
    jz .no_encoding
    mov [rbx + TokIter.encoding], rdi
    INCREF rdi
.no_encoding:
    mov edi, TK_BUFSIZE
    call ap_malloc
    mov byte [rax], 0
    mov [rbx + TokIter.buf], rax
    mov [rbx + TokIter.cur], rax
    mov [rbx + TokIter.inp], rax
    mov [rbx + TokIter.line_start], rax
    add rax, TK_BUFSIZE
    mov [rbx + TokIter.limit], rax
    mov rax, rbx
    pop rbx
    leave
    ret
.not_str:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "tokenizeriter() argument 'encoding' must be str, not %T"
    mov rdx, [rbp - TNW_ENC]
    call exc_format
    jmp .fail
.has_nul:
    SET_EXC exc_ValueError_type, "embedded null character"
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC tk_new

;; ============================================================================
;; tokenize_module_create() -> rax = the _tokenize module
;; ============================================================================
DEF_FUNC tokenize_module_create
    push rbx
    push r12
    lea rax, [rel tk_iter_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .type_ready
    call dict_new
    mov rbx, rax
    CSTRING rdi, "__module__"
    CSTRING rsi, "_tokenize"
    mov rdx, rbx
    call core_publish_str
    lea rax, [rel tk_iter_type]
    mov [rax + PyTypeObject.tp_dict], rbx
.type_ready:
    call dict_new
    mov rbx, rax
    CSTRING rdi, "TokenizerIter"
    lea rsi, [rel tk_iter_type]
    mov rdx, rbx
    call core_publish
    CSTRING rdi, "_tokenize"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call module_new
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC tokenize_module_create

section .rodata
tk_empty:     db 0
tk_lf:        db 10, 0
tk_crlf:      db 13, 10, 0
tk_type_name: db "_tokenize.TokenizerIter", 0

section .data
align 8
tk_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq tk_type_name             ; tp_name
    dq TokIter_size             ; tp_basicsize
    dq tk_dealloc               ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq tk_iter                  ; tp_iter
    dq tk_iternext              ; tp_iternext
    dq 0                        ; tp_init
    dq tk_new                   ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_FINAL          ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
