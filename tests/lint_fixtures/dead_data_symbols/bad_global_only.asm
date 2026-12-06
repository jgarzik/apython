; dead_data_symbols fixture: a .rodata label named only by its own `global`

%include "macros.inc"

global lfx_dds_dead2

section .rodata

lfx_dds_dead2: db "x", 0
