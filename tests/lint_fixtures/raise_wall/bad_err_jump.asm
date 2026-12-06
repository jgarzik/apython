; raise_wall fixture: an ERR_*_JUMP outside a handler

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rw_jump() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_rw_jump
    call lfx_rw_jump
    ERR_NULL_JUMP
    leave
    ret
END_FUNC lfx_rw_jump
