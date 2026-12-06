; no_raw_ob_head fixture: the same struc using OB_HEAD

%include "macros.inc"
%include "object.inc"

struc LfxObj
    OB_HEAD
    .payload:       resq 1
endstruc
