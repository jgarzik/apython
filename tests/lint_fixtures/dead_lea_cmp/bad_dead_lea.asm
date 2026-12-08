; Dead-scratch lea + cmp must be flagged by CFG liveness.
%include "macros.inc"

extern int_type

section .text

;; ============================================================================
;; lfx_dlc_bad(rdi = type) -> rax = 0 or 1
;; ============================================================================
DEF_FUNC_LOCAL lfx_dlc_bad
    lea rcx, [rel int_type]
    cmp rdi, rcx
    je .yes
    xor eax, eax
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
END_FUNC lfx_dlc_bad
