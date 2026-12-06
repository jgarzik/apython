; unwind_balance fixture: pop, release, republish r13, then RAISE (rule B)
; selftest: path src/opcodes/

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_ub_good_b() -> void
;; ============================================================================
DEF_FUNC_BARE lfx_ub_good_b
    PUBLISH_FRAME
    VPOP rdi
    DECREF_REG rdi
    PUBLISH_SP_VM
    RAISE exc_TypeError_type, lfx_ub_msg2
END_FUNC lfx_ub_good_b

section .rodata
lfx_ub_msg2: db "bad", 0
