; abi_contracts fixture: an unknown ABI kind

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_abi_bogus() -> void
;; ABI: bogus
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_abi_bogus
    ret
END_FUNC lfx_abi_bogus
