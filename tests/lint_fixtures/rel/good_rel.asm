; rel fixture: `[rel symbol]`, register operands, and a `[...]` inside a string

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_rel_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_rel_good
    mov rax, [rel lfx_rel_word2]
    mov rcx, [rdi]
    mov rdx, [rsi + 8]
    ret
END_FUNC lfx_rel_good

section .data
lfx_rel_word2: dq 0
lfx_rel_usage: db "usage: f [option]", 0
