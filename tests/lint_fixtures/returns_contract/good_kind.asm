; returns_contract fixture: a known `;; Returns:` kind

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rc_good() -> void
;; Returns: owned
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_rc_good
    ret
END_FUNC lfx_rc_good
