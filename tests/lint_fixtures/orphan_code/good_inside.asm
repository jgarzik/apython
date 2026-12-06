; orphan_code fixture: the stub inside the function; a struc and a %macro
; body at file scope are not code

%include "macros.inc"

%macro LFX_OC_ZERO 0
    xor eax, eax
%endmacro

struc LfxOcPair
    .a: resq 1
    .b: resq 1
endstruc

;; ============================================================================
;; lfx_oc_good() -> rax = 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_oc_good
    test rdi, rdi
    jz .stub
    ret
.stub:
    LFX_OC_ZERO
    ret
END_FUNC lfx_oc_good
