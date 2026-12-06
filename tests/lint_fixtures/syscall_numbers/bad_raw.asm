; syscall_numbers fixture: a bare number loaded for `syscall`

%include "macros.inc"

;; ============================================================================
;; lfx_sn_raw() -> rax = pid
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_sn_raw
    mov eax, 39
    syscall
    ret
END_FUNC lfx_sn_raw
