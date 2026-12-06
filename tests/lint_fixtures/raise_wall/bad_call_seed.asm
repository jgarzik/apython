; raise_wall fixture: `call raise_exception` outside a handler

%include "macros.inc"

extern raise_exception

section .text

;; ============================================================================
;; lfx_rw_seed() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_rw_seed
    call raise_exception
    ret
END_FUNC lfx_rw_seed
