; encoding fixture: NULL routed to its own label before the pointer test

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_null_first(rdi = Value) -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_null_first
    test rdi, rdi
    jz .null
    V_TEST_PTR rdi, rax
    ja .imm
    mov rax, [rdi + PyObject.ob_type]
.imm:
    ret
.null:
    xor eax, eax
    ret
END_FUNC lfx_enc_null_first
