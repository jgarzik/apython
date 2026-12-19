; tokenizer.inc - the state of the tokenizer in src/modules/tokenize.asm, for
; that file and for src/compiler/synerr.asm, which reads a source with it.

%ifndef TOKENIZER_INC
%define TOKENIZER_INC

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
    .err_text:    resq 1        ; with .source, a str: what tk_error had to say
    .err_col:     resq 1        ; and where in the line, in characters
    .err_end:     resq 1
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
    .source:      resd 1        ; 1 = reads a C string and raises nothing: see
                                ; tk_source_new
    .indents:     resd TK_MAX_INDENT
    .alt_indents: resd TK_MAX_INDENT
    .paren_lines: resd TK_MAX_LEVEL
    .paren_cols:  resd TK_MAX_LEVEL     ; in bytes
    .parens:      resb TK_MAX_LEVEL
    .modes:       resb TokMode_size * TK_MAX_FSTRING
endstruc

%endif ; TOKENIZER_INC
