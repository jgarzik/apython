; tailjumps fixture: a tail jump after `leave`, from DEF_FUNC_BARE, and to a NORETURN target

%include "macros.inc"

extern raise_exception

section .text

;; ============================================================================
;; lfx_tj_target2() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_tj_target2
    ret
END_FUNC lfx_tj_target2

;; ============================================================================
;; lfx_tj_leave() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_tj_leave
    leave
    jmp lfx_tj_target2
END_FUNC lfx_tj_leave

;; ============================================================================
;; lfx_tj_bare() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_tj_bare
    jmp lfx_tj_target2
END_FUNC lfx_tj_bare

;; ============================================================================
;; lfx_tj_noret() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_tj_noret
    jmp raise_exception
END_FUNC lfx_tj_noret
