; rel fixture: a bare `[symbol]` absolute reference

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rel_bad() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_rel_bad
    mov rax, [lfx_rel_word]
    ret
END_FUNC lfx_rel_bad

section .data
lfx_rel_word: dq 0
