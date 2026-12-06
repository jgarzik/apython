; handler_alignment fixture: DEF_FUNC_BARE calling with no push, and DEF_FUNC with an 8-byte frame

%include "macros.inc"

extern lfx_ha_callee

section .text

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC_BARE op_nop
    call lfx_ha_callee
    DISPATCH
END_FUNC op_nop

;; ============================================================================
;; op_pop_top() -> void
;; ============================================================================
DEF_FUNC op_pop_top, 8
    call lfx_ha_callee
    leave
    DISPATCH
END_FUNC op_pop_top
