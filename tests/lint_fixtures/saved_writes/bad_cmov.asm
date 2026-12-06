; saved_writes fixture: rbx written by a cmov, unsaved
; selftest: xfail cmovcc/xchg/sar/bswap/setcc are not in the write-opcode list

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_sw_cmov() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_sw_cmov
    test rdi, rdi
    cmovz rbx, rsi
    leave
    ret
END_FUNC lfx_sw_cmov
