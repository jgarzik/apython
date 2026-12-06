; no_raw_ob_head fixture: an object structure pasting the header fields by hand

%include "macros.inc"

struc LfxRawObj
    .ob_ref_local:  resd 1
    .ob_ref_shared: resd 1
    .ob_tid:        resd 1
    .ob_mutex:      resd 1
    .ob_type:       resq 1
    .payload:       resq 1
endstruc
