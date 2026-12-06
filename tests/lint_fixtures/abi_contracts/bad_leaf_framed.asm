; abi_contracts fixture: `ABI: leaf` on a framed DEF_FUNC

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_abi_framed() -> void
;; ABI: leaf
;; ============================================================================
DEF_FUNC_LOCAL lfx_abi_framed
    xor eax, eax
    leave
    ret
END_FUNC lfx_abi_framed
