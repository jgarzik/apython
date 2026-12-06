; hand_inlined fixture: the macros, and a comment line that splits a lookalike pair

%include "macros.inc"

extern bool_true

section .text

;; ============================================================================
;; lfx_hi_fallible2() -> void
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_hi_fallible2
    RET_NULL
END_FUNC lfx_hi_fallible2

;; ============================================================================
;; lfx_hi_good() -> void
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL lfx_hi_good
    LOAD_NONE rcx
    call lfx_hi_fallible2
    ERR_NULL .err
    lea rax, [rel bool_true]
    ; the comment says these are not one idiom
    leave
    ret
.err:
    RET_NULL
END_FUNC lfx_hi_good
