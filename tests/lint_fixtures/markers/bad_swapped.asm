; markers fixture: two functions whose END_FUNC names are swapped

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_mk_swap_a() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_mk_swap_a
    ret
END_FUNC lfx_mk_swap_b

;; ============================================================================
;; lfx_mk_swap_b() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_mk_swap_b
    ret
END_FUNC lfx_mk_swap_a
