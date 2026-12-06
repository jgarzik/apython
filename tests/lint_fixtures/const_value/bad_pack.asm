; const_value fixture: V_PACK_I64 of a compile-time constant

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_cv_pack() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_cv_pack
    mov ecx, 7
    V_PACK_I64 rcx, rax
    ret
END_FUNC lfx_cv_pack
