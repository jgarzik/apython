; encoding fixture: a jump that skips an instruction, and a label it does not name

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_jump_over(rdi = int) -> rax
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_jump_over
    mov eax, 1
    test rdi, rdi
    jz .done
.two:
    mov eax, 2
.done:
    ret
END_FUNC lfx_enc_jump_over
