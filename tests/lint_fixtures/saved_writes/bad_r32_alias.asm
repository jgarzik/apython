; saved_writes fixture: rbx written through its 32-bit name, `mov ebx, edi`

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_sw_ebx() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_sw_ebx
    mov ebx, edi
    leave
    ret
END_FUNC lfx_sw_ebx
