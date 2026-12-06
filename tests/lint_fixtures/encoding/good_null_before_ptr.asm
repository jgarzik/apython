; encoding fixture: a NULL test ahead of V_TEST_PTR, which is the cheap fast path

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_null_before(rdi = Value) -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_null_before
    test rdi, rdi
    jz .out
    V_TEST_PTR rdi, rax
    ja .out
    mov rax, [rdi + PyObject.ob_type]
.out:
    ret
END_FUNC lfx_enc_null_before
