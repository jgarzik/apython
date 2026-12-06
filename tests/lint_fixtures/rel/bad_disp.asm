; rel fixture: a bare `[symbol + 8]`, absolute with a displacement
; selftest: xfail the pattern only matches `[symbol]` alone; `[symbol + N]` is just as absolute

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rel_disp() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_rel_disp
    mov rax, [lfx_rel_pair + 8]
    ret
END_FUNC lfx_rel_disp

section .data
lfx_rel_pair: dq 0, 0
