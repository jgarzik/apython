; alignment fixture: a DEF_FUNC_BARE that calls with no push (rsp 8 mod 16)
; selftest: xfail by design: check_alignment judges only DEF_FUNC / DEF_FUNC_LOCAL prologues; a bare function pushes and subs mid-body, so tests/align_probe.py judges it from the binary (a prologue rule gave 103 false positives)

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
