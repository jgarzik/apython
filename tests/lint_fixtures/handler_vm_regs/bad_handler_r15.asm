; handler_vm_regs fixture: an opcode handler writing pinned r15

%include "macros.inc"

section .text

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC_BARE op_nop
    mov r15, rax
    DISPATCH
END_FUNC op_nop
