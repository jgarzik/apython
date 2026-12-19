; clinic.inc - what a builtin takes, for clinic_bind (src/clinic.asm).
%ifndef CLINIC_INC
%define CLINIC_INC

struc ClinicSpec
    .fname:     resq 1  ; the name in the messages, a C string
    .posonly:   resq 1  ; how many parameters have no keyword
    .minpos:    resq 1  ; required parameters among the positional ones
    .maxpos:    resq 1  ; how many may be given by position
    .required:  resq 1  ; keyword-only parameters below this are required
    .total:     resq 1
    .names:             ; one C string for each parameter from .posonly up
endstruc

;; CLINIC_SPEC label, "fname", posonly, minpos, maxpos, required, "name"...
;; Data, in .rodata.  `required` is maxpos when no keyword-only parameter is.
%macro CLINIC_SPEC 6-*
align 8
%1: dq %%fname, %3, %4, %5, %6, %3 + %0 - 6
%assign %%i 0
%rotate 6
%rep %0 - 6
    dq %%n %+ %%i
    %assign %%i %%i + 1
%endrep
%assign %%i 0
%rep %0 - 6
%%n %+ %%i: db %1, 0
    %rotate 1
    %assign %%i %%i + 1
%endrep
%rotate 0
%%fname: db %{2}, 0
%endmacro
%endif ; CLINIC_INC
