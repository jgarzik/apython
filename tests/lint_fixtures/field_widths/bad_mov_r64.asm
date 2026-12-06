; field_widths fixture: a `resd 1` field read into a 64-bit register

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lfx_fw_bad() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_fw_bad
    mov rax, [rdi + PyIntObject.ob_tid]
    ret
END_FUNC lfx_fw_bad
