; encoding fixture: the short forms, a `; lint: flags` waiver, and a 64-bit immediate past 2^31

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_enc_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_enc_good
    xor eax, eax
    mov eax, 5
    test rax, rax
    mov eax, eax
    mov ecx, 0                  ; lint: flags (keeps ZF)
    mov rdx, 0x80000000
    ret
END_FUNC lfx_enc_good
