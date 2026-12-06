; syscall_numbers fixture: a file-local copy of a syscall number

%include "macros.inc"

SYS_getpid equ 39

;; ============================================================================
;; lfx_sn_equ() -> rax = pid
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_sn_equ
    mov eax, SYS_getpid
    syscall
    ret
END_FUNC lfx_sn_equ
