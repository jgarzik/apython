; tp_flags_writes fixture: `lock or`, and a plain read of tp_flags

%include "macros.inc"
%include "object.inc"

section .text

;; ============================================================================
;; lfx_tpf_good() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_tpf_good
    lock or qword [rdi + PyTypeObject.tp_flags], 1
    mov rax, [rdi + PyTypeObject.tp_flags]
    ret
END_FUNC lfx_tpf_good
