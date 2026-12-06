; abi_contracts fixture: `ABI: preserve` modifying rcx without saving it

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_abi_pres() -> void
;; ABI: preserve
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_abi_pres
    mov ecx, 1
    ret
END_FUNC lfx_abi_pres
