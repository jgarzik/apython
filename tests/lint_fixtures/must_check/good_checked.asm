; must_check fixture: the call checked with ERR_NULL, and one waived with `err:`

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_mc_fallible2() -> rax or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_mc_fallible2
    RET_NULL
END_FUNC lfx_mc_fallible2

;; ============================================================================
;; lfx_mc_caller2() -> void
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL lfx_mc_caller2
    call lfx_mc_fallible2
    ERR_NULL .err
    call lfx_mc_fallible2       ; err: checked by the caller of this one
    leave
    ret
.err:
    RET_NULL
END_FUNC lfx_mc_caller2
