; section fixture: a function defined while .data is current

%include "macros.inc"

section .data

lfx_sec_word: dq 0

;; ============================================================================
;; lfx_sec_bad() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_sec_bad
    ret
END_FUNC lfx_sec_bad
