; syscall_numbers fixture: the name from syscall.inc

%include "macros.inc"
%include "syscall.inc"

;; ============================================================================
;; lfx_sn_good() -> rax = pid
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_sn_good
    mov eax, SYS_getpid
    syscall
    ret
END_FUNC lfx_sn_good
