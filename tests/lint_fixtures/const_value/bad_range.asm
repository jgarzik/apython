; const_value fixture: V_INT() of a constant outside the immediate range

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_cv_range() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_cv_range
    mov rax, V_INT(1 << 51)
    ret
END_FUNC lfx_cv_range
