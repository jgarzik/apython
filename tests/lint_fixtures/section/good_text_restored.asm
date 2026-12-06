; section fixture: data, then `section .text`, then the function

%include "macros.inc"

section .data

lfx_sec_word2: dq 0

section .text

;; ============================================================================
;; lfx_sec_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_sec_good
    ret
END_FUNC lfx_sec_good
