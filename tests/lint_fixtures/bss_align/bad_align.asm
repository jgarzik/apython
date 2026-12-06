; bss_align fixture: `align` inside section .bss

%include "macros.inc"

section .bss

align 16
lfx_bss_buf: resq 4
