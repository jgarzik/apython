; orphan_code fixture: a shared error stub left after END_FUNC

%include "macros.inc"

;; ============================================================================
;; lfx_oc_bad() -> rax = 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_oc_bad
    test rdi, rdi
    jz lfx_oc_stub
    ret
END_FUNC lfx_oc_bad

lfx_oc_stub:
    xor eax, eax
    ret
