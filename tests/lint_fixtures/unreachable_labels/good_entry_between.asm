; unreachable_labels fixture: an unnamed label reached through a named one
; above it, and an unnamed label control falls into

%include "macros.inc"

;; ============================================================================
;; lfx_ul_good(rdi = x) -> rax = x or 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_ul_good
    test rdi, rdi
    jz .zero
    mov rax, rdi
    ret
.zero:
.zero_body:
    xor eax, eax
.fallen_into:
    ret
END_FUNC lfx_ul_good
