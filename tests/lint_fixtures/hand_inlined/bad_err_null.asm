; hand_inlined fixture: `call F / test rax, rax / jz` for ERR_NULL

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_hi_fallible() -> void
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_hi_fallible
    RET_NULL
END_FUNC lfx_hi_fallible

;; ============================================================================
;; lfx_hi_caller() -> void
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL lfx_hi_caller
    call lfx_hi_fallible
    test rax, rax
    jz .err
    leave
    ret
.err:
    RET_NULL
END_FUNC lfx_hi_caller
