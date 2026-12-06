; hand_inlined fixture: `lea REG, [rel none_singleton]` for LOAD_NONE

%include "macros.inc"

extern none_singleton

section .text

;; ============================================================================
;; lfx_hi_none() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_hi_none
    lea rcx, [rel none_singleton]
    mov rax, rcx
    ret
END_FUNC lfx_hi_none
