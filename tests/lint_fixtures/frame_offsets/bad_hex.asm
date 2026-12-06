; frame_offsets fixture: a raw frame offset written in hex, `[rbp - 0x10]`

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_fo_hex() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_fo_hex, 16
    mov [rbp - 0x10], rdi
    leave
    ret
END_FUNC lfx_fo_hex
