; callee_saved fixture: a return path that pops r12 but not rbx

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_cs_bad() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_cs_bad
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    pop r12
    leave
    ret
END_FUNC lfx_cs_bad
