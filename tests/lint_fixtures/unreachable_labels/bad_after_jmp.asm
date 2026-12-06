; unreachable_labels fixture: an arm no branch names, after a jmp

%include "macros.inc"

;; ============================================================================
;; lfx_ul_bad(rdi = x) -> rax = x or 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_ul_bad
    test rdi, rdi
    jz .zero
    mov rax, rdi
    jmp .out
.dead:
    mov rax, -1
.zero:
    xor eax, eax
.out:
    ret
END_FUNC lfx_ul_bad
