; tailjumps fixture: a DEF_FUNC tail-jumping to a function without `leave`

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_tj_target() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_tj_target
    ret
END_FUNC lfx_tj_target

;; ============================================================================
;; lfx_tj_bad() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_tj_bad
    mov eax, 1
    jmp lfx_tj_target
END_FUNC lfx_tj_bad
