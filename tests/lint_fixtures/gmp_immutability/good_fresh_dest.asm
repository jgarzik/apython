; gmp_immutability fixture: a mutating __gmpz_* into a fresh int_new_gmp result, and a read-only call on a borrowed one

%include "macros.inc"
%include "object.inc"

extern __gmpz_add
extern __gmpz_cmp
extern int_new_gmp

section .text

;; ============================================================================
;; lfx_gmp_good() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_gmp_good
    push rbx
    push r12
    mov rbx, rsi
    call int_new_gmp
    lea rdi, [rax + PyIntObject.mpz]
    lea rsi, [rbx + PyIntObject.mpz]
    mov rdx, rsi
    call __gmpz_add
    lea rdi, [rbx + PyIntObject.mpz]
    mov rsi, rdi
    call __gmpz_cmp
    pop r12
    pop rbx
    leave
    ret
END_FUNC lfx_gmp_good
