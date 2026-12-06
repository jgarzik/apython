; returns_contract fixture: an unknown `;; Returns:` kind

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rc_bad() -> void
;; Returns: banana
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_rc_bad
    ret
END_FUNC lfx_rc_bad
