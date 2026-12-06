; narrow_exports fixture: DEF_FUNC_LOCAL, and a global with a `; lint: exported` waiver

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_ne_local() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_ne_local
    leave
    ret
END_FUNC lfx_ne_local

;; ============================================================================
;; lfx_ne_waived() -> void
;; ============================================================================
DEF_FUNC_BARE lfx_ne_waived           ; lint: exported (a header macro externs it)
    ret
END_FUNC lfx_ne_waived
