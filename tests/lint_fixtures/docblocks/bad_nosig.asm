; docblocks fixture: a `;;` docblock with no `->` signature line

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_db_nosig: returns nothing
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_db_nosig
    ret
END_FUNC lfx_db_nosig
