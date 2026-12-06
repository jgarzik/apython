; dead_vocab fixture: the single-word Value vocabulary

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_dv_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_dv_good
    mov rax, rdi                ; rax = the 64-bit Value
    ret
END_FUNC lfx_dv_good
