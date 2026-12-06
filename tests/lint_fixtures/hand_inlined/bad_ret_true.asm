; hand_inlined fixture: `lea rax, [rel bool_true]` then an epilogue

%include "macros.inc"

extern bool_true

section .text

;; ============================================================================
;; lfx_hi_true() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_hi_true
    lea rax, [rel bool_true]
    ret
END_FUNC lfx_hi_true
