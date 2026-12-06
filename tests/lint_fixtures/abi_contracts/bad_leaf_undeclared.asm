; abi_contracts fixture: a leaf writing a register its Clobbers omits

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_abi_undecl() -> void
;; ABI: leaf
;; Clobbers: rax
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_abi_undecl
    mov eax, 1
    mov edx, 2
    ret
END_FUNC lfx_abi_undecl
