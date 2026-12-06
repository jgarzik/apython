; handler_alignment fixture: a DEF_FUNC handler with no frame at a call

%include "macros.inc"

extern lfx_ha_callee

section .text

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC op_nop
    call lfx_ha_callee
    leave
    DISPATCH
END_FUNC op_nop
