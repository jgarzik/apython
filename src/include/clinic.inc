; clinic.inc - what a builtin takes, for clinic_bind (src/clinic.asm).
%ifndef CLINIC_INC
%define CLINIC_INC

struc ClinicSpec
    .fname:     resq 1  ; what the messages start with, "pop()" or "function"
    .forname:   resq 1  ; after "keyword argument for": "pop()", "this function"
    .posonly:   resq 1  ; how many parameters have no keyword
    .minpos:    resq 1  ; required parameters among the positional ones
    .maxpos:    resq 1  ; how many may be given by position
    .required:  resq 1  ; keyword-only parameters below this are required
    .total:     resq 1
    .names:             ; one C string for each parameter from .posonly up
endstruc

;; CLINIC_SPEC label, "fname", posonly, minpos, maxpos, required, "name"...
;; Data, in .rodata.  `required` is maxpos when no keyword-only parameter is.
;; "" for fname is a PyArg_ParseTupleAndKeywords format that names no function.
%macro CLINIC_SPEC 6-*
align 8
%1: dq %%fname, %%forname, %3, %4, %5, %6, %3 + %0 - 6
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
%ifidn %2, ""
%%fname: db "function", 0
%%forname: db "this function", 0
%else
%%fname:
%%forname: db %2, "()", 0
%endif
%endmacro
%endif ; CLINIC_INC
