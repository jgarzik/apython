; lazy_publish fixture: PUBLISH_FRAME before the call, and a leaf handler that never calls

%include "macros.inc"

extern lfx_lp_callee

section .text

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC_BARE op_nop
    VPOP rax
    PUBLISH_FRAME
    call lfx_lp_callee
    DISPATCH
END_FUNC op_nop

;; ============================================================================
;; op_pop_top() -> void
;; ============================================================================
DEF_FUNC_BARE op_pop_top
    VPOP rax
    DISPATCH
END_FUNC op_pop_top
