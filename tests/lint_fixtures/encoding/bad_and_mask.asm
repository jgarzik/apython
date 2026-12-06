; encoding fixture: a zero-extend spelled with and

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_and_mask() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_and_mask
    and rax, 0xffffffff
    ret
END_FUNC lfx_enc_and_mask
