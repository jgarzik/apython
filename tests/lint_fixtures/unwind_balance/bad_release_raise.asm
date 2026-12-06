; unwind_balance fixture: a handler that pops, releases, and RAISEs without republishing r13
; selftest: path src/opcodes/

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_ub_bad() -> void
;; ============================================================================
DEF_FUNC_BARE lfx_ub_bad
    PUBLISH_FRAME
    VPOP rdi
    DECREF_REG rdi
    RAISE exc_TypeError_type, lfx_ub_msg
END_FUNC lfx_ub_bad

section .rodata
lfx_ub_msg: db "bad", 0
