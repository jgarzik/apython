; Named ARG1..ARG15 slots and non-args pointer offsets are allowed.
%include "macros.inc"

section .text

;; ============================================================================
;; lfx_arg_good(rdi = args, rsi = nargs) -> Value
;; ============================================================================
DEF_FUNC_LOCAL lfx_arg_good
    mov rbx, rdi
    mov rax, [rbx + ARG1]
    mov rcx, [rbx + ARG2]
    leave
    ret
END_FUNC lfx_arg_good

;; ============================================================================
;; lfx_non_arg(rdi = buf) -> Value
;; ============================================================================
DEF_FUNC_LOCAL lfx_non_arg
    mov rax, [rdi + 8]
    leave
    ret
END_FUNC lfx_non_arg
