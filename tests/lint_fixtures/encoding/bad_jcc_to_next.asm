; encoding fixture: a conditional jump past nothing but labels

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_jcc_next(rdi = int) -> rax
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_jcc_next
    mov eax, 1
    test rdi, rdi
    jz .done
.other:
.done:
    ret
END_FUNC lfx_enc_jcc_next
