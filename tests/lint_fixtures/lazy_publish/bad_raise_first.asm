; lazy_publish fixture: a handler RAISEing before PUBLISH_FRAME

%include "macros.inc"

section .text

;; ============================================================================
;; op_nop() -> void
;; ============================================================================
DEF_FUNC_BARE op_nop
    RAISE exc_TypeError_type, lfx_lp_msg
END_FUNC op_nop

section .rodata
lfx_lp_msg: db "bad", 0
