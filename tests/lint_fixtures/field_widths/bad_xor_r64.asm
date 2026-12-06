; field_widths fixture: a 64-bit read through an opcode outside mov/add/sub/or/and/cmp/test
; selftest: xfail only mov/add/sub/or/and/cmp/test are examined; xor/imul/adc/sbb/cmovcc reads pass

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lfx_fw_xor() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_fw_xor
    xor rax, [rdi + PyIntObject.ob_tid]
    ret
END_FUNC lfx_fw_xor
