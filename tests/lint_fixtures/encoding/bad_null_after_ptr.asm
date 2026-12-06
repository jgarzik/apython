; encoding fixture: a NULL test V_TEST_PTR has already made

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_null_after(rdi = Value) -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_null_after
    V_TEST_PTR rdi, rax
    ja .out
    test rdi, rdi
    jz .out
    mov rax, [rdi + PyObject.ob_type]
.out:
    ret
END_FUNC lfx_enc_null_after
