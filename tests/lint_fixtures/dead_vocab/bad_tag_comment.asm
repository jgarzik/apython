; dead_vocab fixture: pre-NaN-box vocabulary in a comment

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_dv_bad() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_dv_bad
    mov rax, rdi                ; rax = payload, edx = tag
    ret
END_FUNC lfx_dv_bad
