; no_split_value fixture: a deleted TAG_* constant in code

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_nsv_tag() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_nsv_tag
    mov edx, TAG_PTR
    ret
END_FUNC lfx_nsv_tag
