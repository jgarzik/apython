; docblocks fixture: a function with only a `;` comment above it

%include "macros.inc"

section .text

; not a docblock
DEF_FUNC_BARE_LOCAL lfx_db_none
    ret
END_FUNC lfx_db_none
