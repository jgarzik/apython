; alignment fixture: a DEF_FUNC_BARE that pushes mid-body, pops, and then calls misaligned

%include "macros.inc"

extern lfx_al_callee

section .text

;; ============================================================================
;; lfx_al_bare_mid() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_al_bare_mid
    test rdi, rdi
    jz .cold
    ret
.cold:
    push rbx
    push r12
    call lfx_al_callee
    pop r12
    pop rbx
    ret
END_FUNC lfx_al_bare_mid
