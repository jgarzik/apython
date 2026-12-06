; saved_writes fixture: a saved write, a `; lint: callee-saved` opt-out, and an opcode handler

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_sw_good() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_sw_good
    push rbx
    mov rbx, rdi
    pop rbx
    leave
    ret
END_FUNC lfx_sw_good

;; ============================================================================
;; lfx_sw_waived() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_sw_waived           ; lint: callee-saved (returns in rbx)
    mov rbx, rdi
    ret
END_FUNC lfx_sw_waived

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC_BARE op_nop
    add rbx, 2
    DISPATCH
END_FUNC op_nop
