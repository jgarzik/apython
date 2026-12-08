; alignment fixture: a DEF_FUNC_BARE that calls with no push (rsp 8 mod 16)

%include "macros.inc"

extern lfx_al_callee

section .text

;; ============================================================================
;; lfx_al_bare() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_al_bare
    call lfx_al_callee
    ret
END_FUNC lfx_al_bare
