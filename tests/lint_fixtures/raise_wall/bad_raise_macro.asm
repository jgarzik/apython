; raise_wall fixture: RAISE outside a handler

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rw_macro() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_rw_macro
    RAISE exc_TypeError_type, lfx_rw_msg1
END_FUNC lfx_rw_macro

section .rodata
lfx_rw_msg1: db "bad", 0
