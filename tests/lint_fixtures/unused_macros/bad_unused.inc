; unused_macros fixture: a header %macro and %define that nothing uses.

%ifndef BAD_UNUSED_INC
%define BAD_UNUSED_INC

%macro LFX_UM_NEVER_EXPANDED 0
    nop
%endmacro

%define LFX_UM_NEVER_READ 1

%endif ; BAD_UNUSED_INC
