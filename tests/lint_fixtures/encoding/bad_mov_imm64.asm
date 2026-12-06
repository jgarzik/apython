; encoding fixture: a 64-bit mov of a 32-bit immediate

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_mov_imm64() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_mov_imm64
    mov rax, 5
    ret
END_FUNC lfx_enc_mov_imm64
