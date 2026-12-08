; alignment fixture: frame 16; frame 8 plus one push; an equ frame; a `lint: pushes=1` annotation

%include "macros.inc"

extern lfx_al_callee

section .text

;; ============================================================================
;; lfx_al_16() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_al_16, 16
    call lfx_al_callee
    leave
    ret
END_FUNC lfx_al_16

;; ============================================================================
;; lfx_al_8p1() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_al_8p1, 8
    push rbx
    call lfx_al_callee
    pop rbx
    leave
    ret
END_FUNC lfx_al_8p1

LFX_AL_FRAME equ 8 + 8
;; ============================================================================
;; lfx_al_equ() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_al_equ, LFX_AL_FRAME
    call lfx_al_callee
    leave
    ret
END_FUNC lfx_al_equ

;; ============================================================================
;; lfx_al_ann() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_al_ann, 8           ; lint: pushes=1
    test rdi, rdi
    jz .out
    push rbx
    call lfx_al_callee
    pop rbx
.out:
    leave
    ret
END_FUNC lfx_al_ann

;; ============================================================================
;; lfx_al_bare_ok() -> void
;; ============================================================================
DEF_FUNC_BARE_LOCAL lfx_al_bare_ok
    test rdi, rdi
    jz .slow
    ret
.slow:
    sub rsp, 8
    call lfx_al_callee
    add rsp, 8
    ret
END_FUNC lfx_al_bare_ok

