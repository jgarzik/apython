; abi_contracts fixture: a bare leaf within its Clobbers, and a preserve that saves what it writes

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_abi_leaf() -> void
;; ABI: leaf
;; Clobbers: rax, flags
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_abi_leaf
    mov eax, 1
    ret
END_FUNC lfx_abi_leaf

;; ============================================================================
;; lfx_abi_keep() -> void
;; ABI: preserve
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_abi_keep
    push rcx
    mov ecx, 1
    pop rcx
    ret
END_FUNC lfx_abi_keep
