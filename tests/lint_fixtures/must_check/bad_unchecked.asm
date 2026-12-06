; must_check fixture: a call to a `Fails: 0` function, not checked

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_mc_fallible() -> rax or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_mc_fallible
    RET_NULL
END_FUNC lfx_mc_fallible

;; ============================================================================
;; lfx_mc_caller() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_mc_caller
    call lfx_mc_fallible
    mov rdi, rax
    leave
    ret
END_FUNC lfx_mc_caller
