; saved_writes fixture: rbx written through its 32-bit name, `mov ebx, edi`
; selftest: xfail the write regex names only the 64-bit registers; `mov ebx, ...` zero-extends into rbx unseen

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
