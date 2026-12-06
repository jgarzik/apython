; tp_flags_writes fixture: an unlocked read-modify-write of tp_flags

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lfx_tpf_bad() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_tpf_bad
    or qword [rdi + PyTypeObject.tp_flags], 1
    ret
END_FUNC lfx_tpf_bad
