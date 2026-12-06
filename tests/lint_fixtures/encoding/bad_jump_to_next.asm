; encoding fixture: an unconditional jump to the very next instruction

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_jump_next(rdi = int) -> rax
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_jump_next
    mov eax, 1
    test rdi, rdi
    jz .done
    mov eax, 2
    jmp .done
.done:
    ret
END_FUNC lfx_enc_jump_next
