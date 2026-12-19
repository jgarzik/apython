; builtins_pow.asm - pow(), and the modular exponentiation GMP does for it
;
; Implements pow(), including three-argument modular exponentiation via GMP.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

extern float_type
extern set_exception
extern __gmpz_add
extern __gmpz_clear
extern __gmpz_cmp_si
extern __gmpz_init
extern __gmpz_invert
extern __gmpz_neg
extern __gmpz_powm
extern __gmpz_set
extern __gmpz_set_si
extern ap_malloc
extern complex_type
extern dunder_lookup
extern exc_TypeError_type
extern exc_ValueError_type
extern int_is_integer
extern int_shrink
extern int_type
extern bool_type
extern obj_decref

section .text

;; ============================================================================
;; pow_is_plain_int(rdi = Value) -> eax = 1 for an int that is
;;   int or bool EXACTLY, 0 for a subclass or anything else
;;
;; int_is_integer accepts a subclass, which is right for arithmetic and wrong
;; for deciding whether the operator protocol can be skipped.
;; ============================================================================
DEF_FUNC_BARE_LOCAL pow_is_plain_int
    mov eax, 1
    V_IS_INT rdi, rcx
    jae .pipi_done
    V_TEST_PTR rdi, rcx
    ja .pipi_no
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel int_type]
    cmp rcx, rdx
    je .pipi_done
    lea rdx, [rel bool_type]
    cmp rcx, rdx
    je .pipi_done
.pipi_no:
    xor eax, eax
.pipi_done:
    ret
END_FUNC pow_is_plain_int

;; ============================================================================
;; builtin_pow_fn(rdi = args Value[], rsi = nargs) -> rax = a Value
;; Fails: 0
;; 2 args: base ** exp
;; 3 args: pow(base, exp, mod) — modular exponentiation
;; ============================================================================
global builtin_pow_fn
POW_BASE equ 8

POW_BTAG equ 16
POW_EXP  equ 24
POW_ETAG equ 32
POW_MOD  equ 40
POW_MTAG equ 48
POW_MB   equ 80             ; four mpz_t, 16 bytes each
POW_MEXP equ 96
POW_MMOD equ 112
POW_MRES equ 128
POW_KWV  equ 160            ; 3 Values [base, exp, mod] at -160..-144
POW_S1    equ 176           ; spill slots, by nesting depth
POW_S2    equ 184
POW_S3    equ 192
POW_S4    equ 200
POW_FRAME equ 200           ; 168 + 32 slots, + 3 pushes = 224, 16-aligned
DEF_FUNC builtin_pow_fn, POW_FRAME
    push rbx
    push r12
    push r13

    ; Parse optional keyword arguments: pow(base, exp, mod=None).
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .pow_no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rbx, rdi                ; args
    mov r12, rsi                ; total nargs
    mov r13, [rax + PyTupleObject.ob_size] ; n_kw
    mov r8, r12
    sub r8, r13                 ; n_pos
    cmp r8, 3
    ja .pow_error
    mov qword [rbp - POW_KWV], 0
    mov qword [rbp - POW_KWV + 8], 0
    mov qword [rbp - POW_KWV + 16], 0

    ; Fill positionals first
    xor ecx, ecx
.pow_kw_pos:
    cmp rcx, r8
    jge .pow_kw_pos_done
    mov rdx, [rbx + rcx*8]
    mov [rbp - POW_KWV + rcx*8], rdx
    inc rcx
    jmp .pow_kw_pos
.pow_kw_pos_done:

    ; Fill keywords
    xor ecx, ecx
.pow_kw_loop:
    cmp rcx, r13
    jge .pow_kw_done
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdx, [rdx + rcx*8]      ; kw name str
    mov r9, r8
    add r9, rcx
    mov r9, [rbx + r9*8]        ; kw value
    mov [rbp - POW_S1], rax
    mov [rbp - POW_S2], rcx
    mov [rbp - POW_S3], r8
    mov [rbp - POW_S4], r9
    lea rdi, [rdx + PyStrObject.data]
    CSTRING rsi, "base"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    jz .pow_kw_s0
    mov rax, [rbp - POW_S1]
    mov rcx, [rbp - POW_S2]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdx, [rdx + rcx*8]
    lea rdi, [rdx + PyStrObject.data]
    CSTRING rsi, "exp"
    call ap_strcmp
    test eax, eax
    jz .pow_kw_s1
    mov rax, [rbp - POW_S1]
    mov rcx, [rbp - POW_S2]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdx, [rdx + rcx*8]
    lea rdi, [rdx + PyStrObject.data]
    CSTRING rsi, "mod"
    call ap_strcmp
    test eax, eax
    jnz .pow_kw_bad
    mov edx, 2
    jmp .pow_kw_store
.pow_kw_s0:
    xor edx, edx
    jmp .pow_kw_store
.pow_kw_s1:
    mov edx, 1
.pow_kw_store:
    mov r9, [rbp - POW_S4]
    mov r8, [rbp - POW_S3]
    mov rcx, [rbp - POW_S2]
    mov rax, [rbp - POW_S1]
    cmp qword [rbp - POW_KWV + rdx*8], 0
    jne .pow_kw_dup
    mov [rbp - POW_KWV + rdx*8], r9
    inc rcx
    jmp .pow_kw_loop
.pow_kw_bad:
    SET_EXC exc_TypeError_type, "pow() got an unexpected keyword argument"
    jmp .pow_propagate
.pow_kw_dup:
    SET_EXC exc_TypeError_type, "argument for pow() given by name and position"
    jmp .pow_propagate
.pow_kw_done:
    cmp qword [rbp - POW_KWV], 0
    je .pow_missing_req
    cmp qword [rbp - POW_KWV + 8], 0
    je .pow_missing_req
    lea rdi, [rbp - POW_KWV]
    mov esi, 2
    cmp qword [rbp - POW_KWV + 16], 0
    je .pow_no_kw
    mov esi, 3
    jmp .pow_no_kw
.pow_missing_req:
    SET_EXC exc_TypeError_type, "pow() missing required argument"
    jmp .pow_propagate

.pow_no_kw:
    cmp rsi, 2
    je .pow_two
    cmp rsi, 3
    jne .pow_error
    ; pow(base, exp, None) is equivalent to 2-argument pow(base, exp).
    mov rax, [rdi + ARG2]
    LOAD_NONE rcx
    cmp rax, rcx
    je .pow_two
    jmp .pow_three

.pow_two:
    ; pow(base, exp) — extract operands and delegate to int_power/float path
    mov r12, [rdi]              ; args[0] = base Value
    mov r13, [rdi + ARG1]          ; args[1] = exp Value

    ; Both integers?  Delegate to int_power, which handles SmallInt, heap
    ; ints and int subclasses (and GMP overflow) itself.
    mov rdi, r12
    call int_is_integer
    test eax, eax
    jz .pow_reload_float
    mov rdi, r13
    call int_is_integer
    test eax, eax
    jz .pow_reload_float

    ; Two integers, but a SUBCLASS of int gets the protocol anyway: it may
    ; override __pow__ or __rpow__, and int_power would answer 8 for
    ; pow(2, PowRight(3)) where CPython answers PowRight.__rpow__.  A heap
    ; object whose type is neither int nor bool exactly is such a subclass.
    mov rdi, r12
    call pow_is_plain_int
    test eax, eax
    jz .pow_reload_float
    mov rdi, r13
    call pow_is_plain_int
    test eax, eax
    jz .pow_reload_float
    jmp .pow_two_int

.pow_reload_float:
    ; Not two integers: dispatch through obj_binary_op (the same protocol as
    ; `base ** exp`), covering float subclasses, complex, and user __pow__.
    mov rdi, r12
    mov rsi, r13
    mov edx, NB_POWER
    extern obj_binary_op
    call obj_binary_op          ; err: 0 returned directly to caller
    pop r13
    pop r12
    pop rbx
    leave
    ret

.pow_propagate:
    RET_NULL    ; a NULL Value, with the exception pending
    pop r13
    pop r12
    pop rbx
    leave
    ret

.pow_two_int:
    ; int ** int — call int_power(base Value, exp Value)
    extern int_power
    mov rdi, r12
    mov rsi, r13
    call int_power            ; err: the 0 is this builtin's own answer
    pop r13
    pop r12
    pop rbx
    leave
    ret

.pow_three:
    ; pow(base, exp, mod) -- modular exponentiation in GMP.
    ; Supports arbitrary-precision operands and negative exponents (modular
    ; inverse, Python 3.8+), checking for a zero modulus first.
    extern int_unwrap
    mov r13, rdi                ; args array
    mov rdi, [r13]
    call int_unwrap
    mov [rbp - POW_BASE], rdi
    mov [rbp - POW_BTAG], rdx
    mov rdi, [r13 + ARG1]
    call int_unwrap
    mov [rbp - POW_EXP], rdi
    mov [rbp - POW_ETAG], rdx
    mov rdi, [r13 + ARG2]
    call int_unwrap
    mov [rbp - POW_MOD], rdi
    mov [rbp - POW_MTAG], rdx

    ; A base that is not a plain int/bool (either non-int or an int subclass
    ; that may override __pow__) is asked for its own three-argument __pow__.
    cmp qword [rbp - POW_BTAG], INT_KIND_NONE
    je .pow_three_dunder
    mov rdi, [r13]
    call pow_is_plain_int
    test eax, eax
    jz .pow_three_dunder

.pow_three_gmp:
    ; With an int base, all three have to be ints, and CPython words that
    ; refusal specifically.
    cmp qword [rbp - POW_BTAG], INT_KIND_NONE
    je .pow_not_all_ints
    cmp qword [rbp - POW_ETAG], INT_KIND_NONE
    je .pow_not_all_ints
    cmp qword [rbp - POW_MTAG], INT_KIND_NONE
    je .pow_not_all_ints

    ; Into GMP.  The modulus is checked FIRST: pow(2, -1, 0) is about the
    ; third argument, not the second.
    lea rdi, [rbp - POW_MB]
    call __gmpz_init wrt ..plt
    lea rdi, [rbp - POW_MEXP]
    call __gmpz_init wrt ..plt
    lea rdi, [rbp - POW_MMOD]
    call __gmpz_init wrt ..plt
    lea rdi, [rbp - POW_MRES]
    call __gmpz_init wrt ..plt

    lea rdi, [rbp - POW_MB]
    mov rsi, [rbp - POW_BASE]
    mov edx, [rbp - POW_BTAG]
    call pow_load_mpz
    ERR_M1 .pow_fail_clear
    lea rdi, [rbp - POW_MEXP]
    mov rsi, [rbp - POW_EXP]
    mov edx, [rbp - POW_ETAG]
    call pow_load_mpz
    ERR_M1 .pow_fail_clear
    lea rdi, [rbp - POW_MMOD]
    mov rsi, [rbp - POW_MOD]
    mov edx, [rbp - POW_MTAG]
    call pow_load_mpz
    ERR_M1 .pow_fail_clear

    lea rdi, [rbp - POW_MMOD]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    jz .pow_zero_mod

    lea rdi, [rbp - POW_MEXP]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    js .pow_mod_inverse

    lea rdi, [rbp - POW_MRES]
    lea rsi, [rbp - POW_MB]
    lea rdx, [rbp - POW_MEXP]
    lea rcx, [rbp - POW_MMOD]
    call __gmpz_powm wrt ..plt
    jmp .pow_mod_sign

.pow_mod_inverse:
    ; A negative exponent: invert the base, then raise the inverse to |exp|.
    lea rdi, [rbp - POW_MRES]
    lea rsi, [rbp - POW_MB]
    lea rdx, [rbp - POW_MMOD]
    call __gmpz_invert wrt ..plt
    test eax, eax
    jz .pow_not_invertible
    lea rdi, [rbp - POW_MEXP]
    lea rsi, [rbp - POW_MEXP]
    call __gmpz_neg wrt ..plt
    lea rdi, [rbp - POW_MRES]
    lea rsi, [rbp - POW_MRES]
    lea rdx, [rbp - POW_MEXP]
    lea rcx, [rbp - POW_MMOD]
    call __gmpz_powm wrt ..plt

.pow_mod_sign:
    ; GMP's powm answers in [0, |mod|); Python's result carries the sign of
    ; the modulus, so a negative modulus needs the representative shifted
    ; down by |mod| unless the result is already zero.
    lea rdi, [rbp - POW_MMOD]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    jns .pow_mod_build
    lea rdi, [rbp - POW_MRES]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    jz .pow_mod_build
    lea rdi, [rbp - POW_MRES]
    lea rsi, [rbp - POW_MRES]
    lea rdx, [rbp - POW_MMOD]
    call __gmpz_add wrt ..plt

.pow_mod_build:
    mov edi, PyIntObject_size
    call ap_malloc
    mov rbx, rax
    INIT_OBJ_RC rbx
    lea rcx, [rel int_type]
    mov [rbx + PyObject.ob_type], rcx
    lea rdi, [rbx + PyIntObject.mpz]
    call __gmpz_init wrt ..plt
    lea rdi, [rbx + PyIntObject.mpz]
    lea rsi, [rbp - POW_MRES]
    call __gmpz_set wrt ..plt
    call pow_clear_mpz
    mov rdi, rbx
    call int_shrink
    pop r13
    pop r12
    pop rbx
    leave
    ret

.pow_three_dunder:
    ; __pow__(self, exp, mod).  No nb_ slot can carry a third operand, so the
    ; name is looked up and called directly.
    mov rdi, [r13]
    V_TEST_PTR rdi, rax
    ja .pow_not_all_ints
    mov rdi, [rdi + PyObject.ob_type]

    ; complex is decided here and not by its __pow__: CPython's answer for a
    ; modulus is ValueError "complex modulo", and complex.__pow__ is the
    ; generated three-argument wrapper, which calls this -- so looking it up
    ; would be a recursion with no floor.
    IS_TYPE rdi, complex_type
    je .pow_complex_modulo
    mov [rbp - POW_S1], rdi
    lea rsi, [rel complex_type]
    extern type_is_subtype
    call type_is_subtype
    mov rdi, [rbp - POW_S1]
    test eax, eax
    jnz .pow_complex_modulo

    CSTRING rsi, "__pow__"
    call dunder_lookup
    V_TEST_PTR rax, rdx
    ja .pow_three_gmp
    ; int's and float's own __pow__, which a subclass inherits, come back here
    ; with three operands: calling one would be a recursion with no floor.
    ; int's goes straight to GMP modular pow, float's to its refusal.
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jz .pow_three_not_int_bi
    extern method_wrapper_type
    IS_TYPE rcx, method_wrapper_type
    je .pow_three_not_int_bi
    CMP_SYM qword [rax + PyBuiltinObject.func_owner], float_type
    je .pow_three_float_bi
    CMP_SYM qword [rax + PyBuiltinObject.func_owner], int_type
    jne .pow_three_not_int_bi
    mov rdi, rax
    call obj_decref
    jmp .pow_three_gmp
.pow_three_float_bi:
    mov rdi, rax
    call obj_decref
    jmp .pow_not_all_ints
.pow_three_not_int_bi:
    mov r12, rax                ; the function (owned)

    mov rax, [r12 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jnz .pow_do_dunder_call
    mov rdi, r12
    call obj_decref
    jmp .pow_not_all_ints
.pow_do_dunder_call:

    mov rdi, r12
    mov rsi, r13                ; original args[0..2] Value array
    mov edx, 3
    call rax
    mov [rbp - POW_S1], rax
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - POW_S1]
    test rax, rax
    jz .pow_propagate
    ; NotImplemented from a by-name call means the type declined; if all three
    ; operands are integers, fall back to GMP modular pow.
    extern notimpl_singleton
    CMP_SYM rax, notimpl_singleton
    je .pow_three_declined
    pop r13
    pop r12
    pop rbx
    leave
    ret
.pow_three_declined:
    mov rdi, rax
    call obj_decref
    jmp .pow_three_gmp

.pow_complex_modulo:
    FAIL exc_ValueError_type, "complex modulo", .pow_propagate

.pow_not_all_ints:
    mov rdi, r13
    call pow_set_ternary_type_error
    jmp .pow_propagate

.pow_not_invertible:
    SET_EXC exc_ValueError_type, "base is not invertible for the given modulus"
    jmp .pow_fail_clear

.pow_zero_mod:
    SET_EXC exc_ValueError_type, "pow() 3rd argument cannot be 0"
    ; fall through
.pow_fail_clear:
    ; The error exit for everything after the four mpz_t were initialised.
    call pow_clear_mpz
    jmp .pow_propagate

.pow_error:
    FAIL exc_TypeError_type, "pow() takes 2 or 3 arguments", .pow_propagate
END_FUNC builtin_pow_fn

;; ============================================================================
;; pow_load_mpz(rdi = an initialised mpz_t, rsi = payload, edx = INT_KIND_*)
;;   -> rax = 0
;; Fails: -1
;; Sets the mpz from an int in either representation.
;; ============================================================================
DEF_FUNC_LOCAL pow_load_mpz
    cmp edx, INT_KIND_I64
    je .plm_small
    mov rax, rsi
    mov rdx, [rax + PyObject.ob_type]
    lea rcx, [rel int_type]
    cmp rdx, rcx
    je .plm_is_int
    test qword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz .plm_bad
.plm_is_int:
    mov rax, rsi
    add rax, PyIntObject.mpz
    mov rsi, rax
    call __gmpz_set wrt ..plt
    xor eax, eax
    leave
    ret
.plm_small:
    call __gmpz_set_si wrt ..plt
    xor eax, eax
    leave
    ret
.plm_bad:
    SET_EXC exc_TypeError_type, "pow() arguments must be numeric"
    mov rax, -1
    leave
    ret
END_FUNC pow_load_mpz

;; ============================================================================
;; pow_clear_mpz() -> void -- releases the four mpz_t in builtin_pow_fn's frame.
;;
;; Reads its CALLER's frame through the saved rbp, because DEF_FUNC gives it
;; one of its own.  Four calls in a row otherwise, at every exit and at both
;; raises.
;; ============================================================================
DEF_FUNC_LOCAL pow_clear_mpz
    push rbx
    sub rsp, 8
    mov rbx, [rbp]              ; the caller's rbp
    lea rdi, [rbx - POW_MB]
    call __gmpz_clear wrt ..plt
    lea rdi, [rbx - POW_MEXP]
    call __gmpz_clear wrt ..plt
    lea rdi, [rbx - POW_MMOD]
    call __gmpz_clear wrt ..plt
    lea rdi, [rbx - POW_MRES]
    call __gmpz_clear wrt ..plt
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC pow_clear_mpz

;; ============================================================================
;; pow_is_float(rdi = Value) -> eax = 1 if float (or float subclass), else 0
;; ============================================================================
DEF_FUNC_LOCAL pow_is_float
    V_IS_FLOAT rdi, rax
    jb .pif_yes
    V_TEST_PTR rdi, rax
    ja .pif_no
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_FLOAT_SUBCLASS
    jnz .pif_yes
.pif_no:
    xor eax, eax
    leave
    ret
.pif_yes:
    mov eax, 1
    leave
    ret
END_FUNC pow_is_float

;; ============================================================================
;; pow_set_ternary_type_error(rdi = args Value[3]) -> void
;; Matches CPython: if any operand is a float, float_pow reports
;; "pow() 3rd argument not allowed unless all arguments are integers";
;; otherwise ternary_op1 reports "unsupported operand type(s) for ** or pow(): ...".
;; ============================================================================
PST_T0    equ 8
PST_T1    equ 16
PST_T2    equ 24
PST_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL pow_set_ternary_type_error, PST_FRAME
    push rbx
    mov rbx, rdi

    mov rdi, [rbx]
    call pow_is_float
    test eax, eax
    jnz .pst_float_msg
    mov rdi, [rbx + ARG1]
    call pow_is_float
    test eax, eax
    jnz .pst_float_msg
    mov rdi, [rbx + ARG2]
    call pow_is_float
    test eax, eax
    jz .pst_unsupported

.pst_float_msg:
    SET_EXC exc_TypeError_type, "pow() 3rd argument not allowed unless all arguments are integers"
    pop rbx
    leave
    ret

.pst_unsupported:
    extern value_type
    mov rdi, [rbx]
    call value_type
    mov rax, [rax + PyTypeObject.tp_name]
    mov [rbp - PST_T0], rax
    mov rdi, [rbx + ARG1]
    call value_type
    mov rax, [rax + PyTypeObject.tp_name]
    mov [rbp - PST_T1], rax
    mov rdi, [rbx + ARG2]
    call value_type
    mov rax, [rax + PyTypeObject.tp_name]
    mov [rbp - PST_T2], rax

    TS_LEA rdi, ts_errbuf
    mov esi, 256
    CSTRING rdx, "unsupported operand type(s) for ** or pow(): '%s', '%s', '%s'"
    mov rcx, [rbp - PST_T0]
    mov r8, [rbp - PST_T1]
    mov r9, [rbp - PST_T2]
    xor eax, eax
    extern snprintf
    call snprintf wrt ..plt

    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    pop rbx
    leave
    ret
END_FUNC pow_set_ternary_type_error
