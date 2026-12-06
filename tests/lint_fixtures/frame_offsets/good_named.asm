; frame_offsets fixture: a named rbp slot; rsp-relative scratch stays raw

%include "macros.inc"

section .text

LFX_FO_SLOT equ 8
;; ============================================================================
;; lfx_fo_good() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_fo_good, 16
    mov [rbp - LFX_FO_SLOT], rdi
    mov [rsp + 8], rsi
    leave
    ret
END_FUNC lfx_fo_good
