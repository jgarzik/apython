; field_widths fixture: a 64-bit immediate store to a `resd 1` field

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lfx_fw_bad_wq() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_fw_bad_wq
    mov qword [rdi + PyIntObject.ob_tid], 1
    ret
END_FUNC lfx_fw_bad_wq
