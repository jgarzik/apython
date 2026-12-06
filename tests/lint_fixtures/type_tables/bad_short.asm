; type_tables fixture: a static type table 21 qwords long

%include "macros.inc"
%include "object.inc"

section .data

lfx_tt_short_type:
    dq 1                        ; ob_ref_local
    times 20 dq 0
