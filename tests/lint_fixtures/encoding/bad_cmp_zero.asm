; encoding fixture: `cmp r, 0` where test would do

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_cmp_zero() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_cmp_zero
    cmp rax, 0
    ret
END_FUNC lfx_enc_cmp_zero
