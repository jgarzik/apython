; bss_align fixture: `alignb` in .bss; `align` inside a struc is not .bss

%include "macros.inc"

struc LfxBssRec
    .a: resq 1
    align 8
endstruc

section .bss

alignb 16
lfx_bss_buf2: resq 4
