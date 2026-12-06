; duplicate_externs fixture: the same extern in two %ifdef arms and in a macro body

%include "macros.inc"

extern lfx_de_e

%ifdef LFX_DE_X
extern lfx_de_f
%else
extern lfx_de_f
%endif

%macro LFX_DE_M 0
extern lfx_de_e
%endmacro
