; synerr.inc - what synerr.asm and the tables gen_synerr.py writes agree on.
; The generator has the same lists, and its output checks them against these.

%ifndef SYNERR_INC
%define SYNERR_INC

%macro SE_LIST 2-*              ; a prefix, then names numbered from 0
    %push
    %xdefine %$prefix %1
    %assign %$n 0
    %rep %0 - 1
        %rotate 1
        %$prefix %+ %1 equ %$n
        %assign %$n %$n + 1
    %endrep
    %pop
%endmacro

; What an instruction does.  Its slot is where the answer of a token or a rule
; goes, 0 for nowhere; "next alternative" is what each does on failure.
SE_LIST SEO_, END, ALT, ALT_INVALID, TOK, RULE, OPT_TOK, OPT_RULE, STAR, \
        PLUS, GATHER, DATA, AND_TOK, NOT_TOK, AND_RULE, NOT_RULE, FORCE, \
        CUT, SOFT, AND_SOFT, RET, NODE, ERROR, CALL

; SynNode.kind
SE_LIST SEK_, NODE, TOKEN, NAME, SEQ, JOIN, STARRED, LIST, TUPLE, COMPARE, \
        IN, ARGS, DOUBLESTAR, COMPREHENSION, ATTRIBUTE, SUBSCRIPT, LAMBDA, \
        CALL, OPERATION, GENERATOREXP, YIELD, AWAIT, LISTCOMP, SETCOMP, \
        DICTCOMP, DICT, SET, JOINEDSTR, LITERAL, NONE, FALSE, TRUE, \
        ELLIPSIS, IFEXP, NAMEDEXPR, PATTERN

; Where a SEO_ERROR points.
SE_LIST SEM_, LAST, NEXT, RANGE, FROM, KEY_END

; The functions of a SEO_CALL.
SE_LIST SEC_, TARGET_STAR, TARGET_FOR, TARGET_DEL, LEGACY, FORGOT_COMMA, \
        BARE_GENEXP, POSITIONAL_AFTER, BARRY, CONVERSION, TYPEVAR_TUPLE, \
        TYPEVAR_PARAM, ENSURE_REAL, ENSURE_IMAGINARY, STRING, STRINGS, \
        OR_PATTERN, FORMATTED

SE_KEYWORD equ 128              ; SynTok.type of a keyword is this + TOK_*

; The flags of a rule.
SEF_MEMO       equ 1
SEF_LEFT       equ 2            ; it starts with itself
SEF_NO_INVALID equ 4            ; no invalid_ rules within it

%endif
