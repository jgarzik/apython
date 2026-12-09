; must_check fixture: a preceding `;; ===` docblock with `Fails: 0` must not
; bleed into an adjacent infallible function below the separator.

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_mc_banner() -> rax or 0
;; Fails: 0
;; ============================================================================
;; lfx_mc_infallible_below() -> rax
DEF_FUNC_BARE_LOCAL lfx_mc_infallible_below
    xor eax, eax
    ret
END_FUNC lfx_mc_infallible_below

;; ============================================================================
;; lfx_mc_adjacent_caller() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_mc_adjacent_caller
    call lfx_mc_infallible_below
    mov rdi, rax
    leave
    ret
END_FUNC lfx_mc_adjacent_caller
