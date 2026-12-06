; asm_init fixture: `section .text` instead

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_ai_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_ai_good
    ret
END_FUNC lfx_ai_good
