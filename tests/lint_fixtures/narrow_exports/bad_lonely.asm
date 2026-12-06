; narrow_exports fixture: a global DEF_FUNC that no other file names

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_ne_lonely() -> void
;; ============================================================================
DEF_FUNC lfx_ne_lonely
    leave
    ret
END_FUNC lfx_ne_lonely
