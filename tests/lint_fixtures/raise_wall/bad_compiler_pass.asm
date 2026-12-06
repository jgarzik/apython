; raise_wall fixture: SET_EXC inside a src/compiler/ pass
; selftest: path src/compiler/

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rw_pass() -> void
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL lfx_rw_pass
    SET_EXC exc_SyntaxError_type, lfx_rw_msg2
    RET_NULL
END_FUNC lfx_rw_pass

section .rodata
lfx_rw_msg2: db "bad", 0
