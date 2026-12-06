; docblocks fixture: a signature docblock separated from its DEF_FUNC by frame `equ`s

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_db_good(rdi=x) -> rax
;; ============================================================================
LFX_DB_X  equ 8
; the frame
LFX_DB_FRAME equ 16

DEF_FUNC_LOCAL lfx_db_good, LFX_DB_FRAME
    mov [rbp - LFX_DB_X], rdi
    leave
    ret
END_FUNC lfx_db_good
