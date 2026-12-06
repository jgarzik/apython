; raise_wall fixture: PUBLISH_SP_VM outside a handler

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rw_pub() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_rw_pub
    PUBLISH_SP_VM
    ret
END_FUNC lfx_rw_pub
