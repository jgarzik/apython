; exports fixture: a comma-separated `global` naming an undefined symbol
; selftest: xfail the regex reads only `global NAME` alone on its line; NASM accepts a list and silently emits nothing for the missing name

%include "macros.inc"

global lfx_ex_real, lfx_ex_ghost2

section .data
lfx_ex_real: dq 0
