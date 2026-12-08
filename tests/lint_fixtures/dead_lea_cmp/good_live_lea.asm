; Live scratch register after cmp and macro forms (IS_TYPE / CMP_SYM) are allowed.
%include "macros.inc"

extern int_type

section .text

;; ============================================================================
;; lfx_dlc_live(rdi = type) -> rax = int_type
;; ============================================================================
DEF_FUNC_LOCAL lfx_dlc_live
    lea rcx, [rel int_type]
    cmp rdi, rcx
    je .ret_it
    xor eax, eax
    leave
    ret
.ret_it:
    mov rax, rcx
    leave
    ret
END_FUNC lfx_dlc_live

;; ============================================================================
;; lfx_dlc_macro(rdi = type) -> rax = 0 or 1
;; ============================================================================
DEF_FUNC_LOCAL lfx_dlc_macro
    IS_TYPE rdi, int_type
    je .yes
    xor eax, eax
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
END_FUNC lfx_dlc_macro
