; alignment fixture: a DEF_FUNC with an 8-byte frame and no pushes, at a call

%include "macros.inc"

extern lfx_al_callee

section .text

;; ============================================================================
;; lfx_al_bad() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_al_bad, 8
    call lfx_al_callee
    leave
    ret
END_FUNC lfx_al_bad
