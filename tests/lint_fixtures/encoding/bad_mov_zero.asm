; encoding fixture: `mov r, 0` where xor would do

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_mov_zero() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_mov_zero
    mov eax, 0
    ret
END_FUNC lfx_enc_mov_zero
