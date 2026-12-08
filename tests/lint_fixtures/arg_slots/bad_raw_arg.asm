; Raw [reg + 8] / [reg + 16] indexing on an args pointer must be flagged.
%include "macros.inc"

section .text

;; ============================================================================
;; lfx_arg_bad(rdi = args, rsi = nargs) -> Value
;; ============================================================================
DEF_FUNC_LOCAL lfx_arg_bad
    mov rbx, rdi
    mov rax, [rbx + 8]
    leave
    ret
END_FUNC lfx_arg_bad
