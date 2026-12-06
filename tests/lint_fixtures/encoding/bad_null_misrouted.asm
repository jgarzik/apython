; encoding fixture: a NULL branch placed where NULL can no longer arrive

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_null_misrouted(rdi = Value) -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_null_misrouted
    V_TEST_PTR rdi, rax
    ja .imm
    test rdi, rdi
    jz .null
    mov rax, [rdi + PyObject.ob_type]
.imm:
    ret
.null:
    xor eax, eax
    ret
END_FUNC lfx_enc_null_misrouted
