; gmp_immutability fixture: a mutating __gmpz_* writing into a borrowed int

%include "macros.inc"
%include "object.inc"

extern __gmpz_add

section .text

;; ============================================================================
;; lfx_gmp_bad() -> void
;; ============================================================================
DEF_FUNC_LOCAL lfx_gmp_bad
    lea rdi, [rsi + PyIntObject.mpz]
    mov rsi, rdi
    mov rdx, rdi
    call __gmpz_add
    leave
    ret
END_FUNC lfx_gmp_bad
