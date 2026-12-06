; handler_vm_regs fixture: a non-handler that loads r15 itself, and a handler that only reads it

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_vm_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_vm_good
    push r15
    mov r15, [gs:ThreadState.ts_self]
    mov rax, [r15 + ThreadState.ts_self]
    DECREF_V_VM rdi, rax
    pop r15
    ret
END_FUNC lfx_vm_good

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC_BARE op_nop
    mov rax, [r15 + ThreadState.ts_self]
    DISPATCH
END_FUNC op_nop
