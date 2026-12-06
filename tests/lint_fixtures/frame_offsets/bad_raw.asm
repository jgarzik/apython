; frame_offsets fixture: a raw `[rbp - 8]`

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_fo_bad() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_fo_bad, 16
    mov [rbp - 8], rdi
    leave
    ret
END_FUNC lfx_fo_bad
