; macro_type_tables fixture: a type-table macro laying out 21 qwords

%include "macros.inc"
%include "object.inc"

%macro LFX_MTT_TYPE 1
%1:
    dq 1                        ; ob_ref_local
    dq 0                        ; tp_name
    times 19 dq 0
%endmacro
