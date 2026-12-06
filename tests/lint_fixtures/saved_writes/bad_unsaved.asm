; saved_writes fixture: rbx written without being saved

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_sw_bad() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_sw_bad
    mov rbx, rdi
    leave
    ret
END_FUNC lfx_sw_bad
