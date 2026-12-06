; raise_wall fixture: RAISE inside an opcode handler file
; selftest: path src/opcodes/

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rw_handler() -> void
;; ============================================================================
DEF_FUNC_BARE lfx_rw_handler
    PUBLISH_FRAME
    RAISE exc_TypeError_type, lfx_rw_msg3
END_FUNC lfx_rw_handler

section .rodata
lfx_rw_msg3: db "bad", 0
