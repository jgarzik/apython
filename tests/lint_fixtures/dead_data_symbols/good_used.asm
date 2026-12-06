; dead_data_symbols fixture: a .bss label that code reads

%include "macros.inc"

section .text

;; ============================================================================
;; lfx_dds_reader() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_dds_reader
    mov rax, [rel lfx_dds_live]
    ret
END_FUNC lfx_dds_reader

section .bss

alignb 8
lfx_dds_live: resq 1
