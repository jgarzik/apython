; lazy_publish fixture: a handler calling before PUBLISH_FRAME

%include "macros.inc"

extern lfx_lp_callee

section .text

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC_BARE op_nop
    call lfx_lp_callee
    DISPATCH
END_FUNC op_nop
