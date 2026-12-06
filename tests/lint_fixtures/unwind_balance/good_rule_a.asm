; unwind_balance fixture: pop and RAISE, leaving the release to the unwinder
; selftest: path src/opcodes/

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_ub_good_a() -> void
;; ============================================================================
DEF_FUNC_BARE lfx_ub_good_a
    PUBLISH_FRAME
    VPOP rdi
    RAISE exc_TypeError_type, lfx_ub_msg3
END_FUNC lfx_ub_good_a

section .rodata
lfx_ub_msg3: db "bad", 0
