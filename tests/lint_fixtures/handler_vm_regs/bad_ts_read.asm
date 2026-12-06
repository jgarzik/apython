; handler_vm_regs fixture: a non-handler reading [r15 + ThreadState.*] unset

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_vm_read() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_vm_read
    mov rax, [r15 + ThreadState.ts_self]
    ret
END_FUNC lfx_vm_read
