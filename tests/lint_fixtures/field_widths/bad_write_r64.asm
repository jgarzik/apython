; field_widths fixture: a 64-bit register store to a `resd 1` field

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lfx_fw_bad_wr64() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_fw_bad_wr64
    mov [rdi + PyIntObject.ob_tid], rax
    ret
END_FUNC lfx_fw_bad_wr64
