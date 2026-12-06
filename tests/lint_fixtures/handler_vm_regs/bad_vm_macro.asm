; handler_vm_regs fixture: a non-handler using a *_VM macro

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_vm_macro() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_vm_macro
    DECREF_V_VM rdi, rax
    leave
    ret
END_FUNC lfx_vm_macro
