; exports fixture: a `global` whose symbol is never defined

%include "macros.inc"

global lfx_ex_ghost

section .text

;; ============================================================================
;; lfx_ex_here() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_ex_here
    ret
END_FUNC lfx_ex_here
