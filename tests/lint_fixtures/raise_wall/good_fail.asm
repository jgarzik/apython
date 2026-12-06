; raise_wall fixture: FAIL and ERR_NULL (record and return), plus raise_exception named only in a comment/string

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rw_ok() -> void
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL lfx_rw_ok
    call lfx_rw_ok              ; not raise_exception
    ERR_NULL .err
    FAIL exc_TypeError_type, lfx_rw_msg4, .err
.err:
    RET_NULL
END_FUNC lfx_rw_ok

section .rodata
lfx_rw_msg4: db "RAISE raise_exception", 0
