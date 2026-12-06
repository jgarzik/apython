; hand_inlined fixture: `xor eax, eax` then an epilogue in a `Fails: 0` function

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_hi_null() -> void
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_hi_null
    xor eax, eax
    ret
END_FUNC lfx_hi_null
