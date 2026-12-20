; cmathfun.inc - what the functions of cmathfun.asm report in eax.

%ifndef CMATHFUN_INC
%define CMATHFUN_INC

CF_EDOM   equ 1                 ; CPython's ValueError "math domain error"
CF_ERANGE equ 2                 ; and OverflowError "math range error"

%endif ; CMATHFUN_INC
