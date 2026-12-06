; abi_contracts fixture: `ABI: leaf` writing callee-saved rbx

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_abi_rbx() -> void
;; ABI: leaf
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_abi_rbx
    mov rbx, rdi
    ret
END_FUNC lfx_abi_rbx
