; const_value fixture: V_INT(n) in range, and a run-time box of a constant too wide to fold

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_cv_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_cv_good
    mov rcx, V_INT(7)
    mov rax, V_INT(-1 << 49)
    mov rcx, 1125899906842624
    V_PACK_I64 rcx, rax
    ret
END_FUNC lfx_cv_good
