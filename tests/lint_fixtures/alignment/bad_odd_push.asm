; alignment fixture: a DEF_FUNC with no frame and one push, at a call

%include "macros.inc"

extern lfx_al_callee

section .text

;; ============================================================================
;; lfx_al_push() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_al_push
    push rbx
    call lfx_al_callee
    pop rbx
    leave
    ret
END_FUNC lfx_al_push
