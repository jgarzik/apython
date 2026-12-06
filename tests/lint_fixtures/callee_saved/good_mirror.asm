; callee_saved fixture: pops mirroring the pushes, and a `; lint: callee-saved` opt-out

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_cs_good() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_cs_good
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    pop r12
    pop rbx
    leave
    ret
END_FUNC lfx_cs_good

;; ============================================================================
;; lfx_cs_waived() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_cs_waived           ; lint: callee-saved (returns rbx)
    push rbx
    push r12
    pop r12
    leave
    ret
END_FUNC lfx_cs_waived
