; field_widths fixture: the same field read into a 32-bit register

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lfx_fw_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_fw_good
    mov eax, [rdi + PyIntObject.ob_tid]
    mov rcx, [rdi + PyIntObject.limbs]
    ret
END_FUNC lfx_fw_good
