; no_split_value fixture: native Value macros (V_PACK_I64 is not V_PACK); a banned name only in a comment

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_nsv_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_nsv_good
    mov rcx, V_INT(3)
    V_PACK_I64 rax, rcx
    INCREF_V rax, rcx           ; once V_PACK
    ret
END_FUNC lfx_nsv_good
