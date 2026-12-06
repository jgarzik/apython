; handler_alignment fixture: a DEF_FUNC_BARE handler with an odd push at a call

%include "macros.inc"

extern lfx_ha_callee

section .text

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC_BARE op_nop
    push rbx
    call lfx_ha_callee
    pop rbx
    DISPATCH
END_FUNC op_nop
