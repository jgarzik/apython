; no_split_value fixture: a deleted split-value macro in code

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_nsv_bad() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_nsv_bad
    INCREF_VAL rax, rdx
    ret
END_FUNC lfx_nsv_bad
