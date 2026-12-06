; field_widths fixture: the 64-bit read spelled with an explicit `qword` size keyword
; selftest: xfail the operand regex wants `[` right after the comma, so `qword [...]` is never examined

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lfx_fw_qword() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_fw_qword
    mov rax, qword [rdi + PyIntObject.ob_tid]
    ret
END_FUNC lfx_fw_qword
