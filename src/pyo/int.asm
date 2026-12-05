; pyo/int.asm - Integer type: the type object, its protocol slots and the
; operations still written against GMP's mpz interface
;
; SmallInt immediate: inline 51-bit signed integer in [-2^50, 2^50); no heap
; allocation or refcounting needed.
;
; Anything wider is a PyIntObject: sign-magnitude 64-bit limbs behind a
; read-only mpz_t view (layout and rules in include/object.inc).  The object
; lifecycle is in int_obj.asm, the arithmetic in int_arith.asm over the limb
; loops of int_limb.asm, and float/decimal conversion in int_conv.asm.  What
; is left here reads its operands through that mpz_t view and builds its
; result with GMP: power, the int() constructor, attribute access.

%include "macros.inc"
%include "object.inc"

extern set_exception
extern ap_malloc
extern ap_free
extern str_from_cstr
extern str_from_cstr_heap
extern bool_true
extern bool_false
extern none_singleton
extern type_type

; GMP functions
extern bool_type
extern __gmpz_init
extern int_true_divide
extern __gmpz_set
extern __gmpz_set_si
extern __gmpz_setbit
extern __gmpz_fdiv_r_2exp
extern __gmpz_tstbit
extern __gmpz_add_ui
extern __gmpz_tdiv_qr
extern __gmpz_init_set_si
extern __gmpz_clear
extern __gmpz_get_si
extern __gmpz_get_ui
extern __gmpz_fits_slong_p
extern __gmpz_fits_ulong_p
extern __gmpz_tdiv_ui
extern __gmpz_get_str
extern __gmpz_add
extern __gmpz_sub
extern __gmpz_mul
extern __gmpz_fdiv_q
extern __gmpz_fdiv_r
extern __gmpz_neg
extern __gmpz_cmp
extern __gmpz_cmp_si
extern __gmpz_sizeinbase
extern __gmpz_set_str
extern __gmpz_and
extern __gmpz_ior
extern __gmpz_xor
extern __gmpz_com
extern __gmpz_mul_2exp
extern __gmpz_fdiv_q_2exp
extern __gmpz_pow_ui
extern __gmpz_get_d

extern strlen
extern exc_ValueError_type
extern exc_ZeroDivisionError_type
extern exc_OverflowError_type
extern float_from_f64
extern int_repr           ; pyo/int_str.asm
extern int_from_cstr_base ; pyo/int_str.asm
extern int_base_str       ; pyo/int_str.asm


extern int_alloc_raw
extern int_dealloc
extern int_shrink
extern int_unwrap
extern int_view
extern int_from_limbs
extern int_new_compact
extern smallint_to_pyint
extern int_add
extern int_sub
extern int_mul
extern int_mod
extern int_floordiv
extern int_neg
extern int_pos
extern int_abs
extern int_bool
extern int_invert
extern int_lshift
extern int_rshift
extern int_and
extern int_or
extern int_xor
extern int_compare
extern int_hash






;; ============================================================================
;; int_fits_i64(rdi = Value) -> eax = 1 when the value fits signed int64
;;
;; int_to_i64 truncates through __gmpz_get_si, so a count of 2**64 came back
;; as 0 and [0] * (2**64) quietly returned [] instead of raising.
;; ============================================================================
DEF_FUNC int_fits_i64
    V_IS_INT rdi, rax
    jae .ifi_yes
    V_TEST_PTR rdi, rax
    ja .ifi_yes                 ; not an int at all; the caller's type check
                                ; deals with that
    call int_unwrap             ; see int_to_i64
    cmp edx, INT_KIND_GMP
    jne .ifi_yes                ; INT_KIND_I64 fits; INT_KIND_NONE not an int
    lea rdi, [rdi + PyIntObject.mpz]
    call __gmpz_fits_slong_p wrt ..plt
    test eax, eax
    jz .ifi_no
.ifi_yes:
    mov eax, 1
    leave
    ret
.ifi_no:
    xor eax, eax
    leave
    ret
END_FUNC int_fits_i64

;; ============================================================================
;; int_to_i64(rdi = Value) -> rax = int64_t
;; Extract integer value as C int64. Handles immediate ints, bool, compact
;; heap ints, GMP ints, and int subclasses.
;; ============================================================================
DEF_FUNC_BARE int_to_i64
    V_IS_INT rdi, rax
    jae .imm
    ; An int SUBCLASS wraps an int rather than being one -- buildclass gives
    ; it a PyInstanceObject layout, not room on the end of a PyIntObject -- so
    ; reading .compact here would read the wrapper's own header.  int_unwrap
    ; flattens bool, compact heap int, and int subclasses to INT_KIND_I64.
    call int_unwrap
    cmp edx, INT_KIND_I64
    je .smallint
    cmp edx, INT_KIND_GMP
    jne .not_int
    push rbp
    mov rbp, rsp
    lea rdi, [rdi + PyIntObject.mpz]
    call __gmpz_get_si wrt ..plt
    pop rbp
    ret
.not_int:
    xor eax, eax
    ret
.imm:
    mov rax, rdi
    V_TO_I64 rax
    ret
.smallint:
    mov rax, rdi
    ret
END_FUNC int_to_i64
;; ============================================================================
;; int_hash_i64(rdi: int64) -> rax: int64
;;
;; CPython's integer hash: sign(v) * (|v| mod PyHASH_MODULUS), with -1 mapped
;; to -2.  PyHASH_MODULUS is 2^61-1, so any |v| < 2^61-1 hashes to itself --
;; that fast path covers every immediate and almost every heap int.
;;
;; Shared by int_hash, obj_hash and builtin_hash so that all three agree; a
;; disagreement silently corrupts dict and set lookups.
;; ============================================================================
DEF_FUNC_BARE int_hash_i64
    mov rcx, rdi
    sar rcx, 63                 ; rcx = sign mask (0 or -1)
    mov rax, rdi
    xor rax, rcx
    sub rax, rcx                ; rax = |v| (INT64_MIN -> 2^63, unsigned)
    mov r8, PYHASH_MODULUS
    cmp rax, r8
    jb .ihi_small               ; |v| < modulus: the value is its own hash

    xor edx, edx
    div r8                      ; rdx = |v| mod modulus
    mov rax, rdx
    xor rax, rcx
    sub rax, rcx                ; reapply the sign
    jmp .ihi_fix

.ihi_small:
    mov rax, rdi
.ihi_fix:
    cmp rax, -1
    jne .ihi_done
    mov rax, -2
.ihi_done:
    ret
END_FUNC int_hash_i64






;; ============================================================================
;; int_floordiv(PyObject *a, PyObject *b) -> rax = Value
;; Fails: 0?
;; ============================================================================
FD_RTAG   equ 32            ; the right operand's tag, across a conversion call
FD_NEW    equ 40            ; the result object, across the GMP calls
FD_LOCALS equ 24            ; those two and the pad that keeps .gmp_path's
                            ; every call 16-aligned: with rbp and three
                            ; callee-saved pushes the frame is 32 bytes deep,
                            ; and 24 more is the next multiple of 16.  The two
                            ; `push`es these slots replace each flipped the
                            ; parity for a stretch of the body, and GMP is
                            ; called from both stretches -- __gmpz_cmp_si
                            ; below was reached eight bytes out on every
                            ; big-integer floor division.




;; ============================================================================
;; int_unwrap(rdi) -> rdi
;; If rdi is a PyIntSubclassObject, extract the int_value.
;; If rdi is a SmallInt or GMP int, leave unchanged.
;; ============================================================================
;; int_is_integer(rdi: Value) -> eax: 1 if this value is an int
;;
;; True for immediate int, bool, heap PyIntObject (compact or GMP), and int
;; subclasses; builtins should call this rather than testing V_IS_INT alone
;; so heap integers are accepted.
;; ============================================================================
DEF_FUNC_BARE int_is_integer
    V_IS_INT rdi, rax
    jae .iii_yes
    V_TEST_PTR rdi, rax
    ja .iii_no
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel int_type]
    cmp rax, rcx
    je .iii_yes
    lea rcx, [rel bool_type]
    cmp rax, rcx
    je .iii_yes
    mov rax, [rax + PyTypeObject.tp_flags]
    test rax, TYPE_FLAG_INT_SUBCLASS
    jnz .iii_yes
.iii_no:
    xor eax, eax
    ret
.iii_yes:
    mov eax, 1
    ret
END_FUNC int_is_integer


;; ============================================================================
;; int_binop_unpack(rdi = left Value, rsi = right Value)
;;   -> eax = 1, and rdi/edx = left payload+INT_KIND_*, rsi/ecx = right payload+INT_KIND_*
;;      eax = 0 when either operand is not an integer, in which case the caller
;;              returns a NULL Value -- this tree's NotImplemented.
;;
;; This is CPython's CHECK_BINOP, and it is the only place that decides what
;; int arithmetic accepts.  Every int nb_* binary slot enters through it, so
;; `1 + "a"` cannot hand GMP a foreign object's header as an mpz_t.  Both
;; operands come back flattened -- an int subclass is unwrapped and a heap int
;; that fits an int64 becomes (value, INT_KIND_I64) -- so the slots below
;; still take their int64 fast path.
;;
;; Callee-saved only; calls nothing outside this file, so the frame alignment
;; the SysV ABI wants at a libc call does not arise.
;; ============================================================================
DEF_FUNC_BARE int_binop_unpack
    push rbx
    push r12
    push r13
    mov rbx, rsi                ; rbx = right Value
    call int_unwrap             ; left Value -> (rdi, edx)
    test edx, edx
    jz .ibu_decline
    mov r12, rdi                ; r12 = unwrapped left
    mov r13d, edx               ; r13d = left INT_KIND_*
    mov rdi, rbx
    call int_unwrap             ; right Value -> (rdi, edx)
    test edx, edx
    jz .ibu_decline
    mov rsi, rdi                ; rsi/ecx = unwrapped right
    mov ecx, edx
    mov rdi, r12                ; rdi/edx = unwrapped left
    mov edx, r13d
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    ret

.ibu_decline:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
END_FUNC int_binop_unpack











;; ============================================================================
;; Right shift: int_rshift(PyObject *a, PyObject *b) -> rax = Value
;; Fails: 0?
;; ============================================================================
RS_NEW   equ 8              ; the result object, across the two GMP calls
RS_MPZ   equ 16             ; the shift count's mpz, across __gmpz_fits_slong_p
RS_FRAME equ 16             ; + 4 pushes = 48, 16-aligned.  Both slots were
                            ; a `push` before, and each left the GMP call it
                            ; spanned eight bytes out.

;; ============================================================================
;; Power: int_power(PyObject *a, PyObject *b) -> rax = Value
;; For small positive exponents, use GMP mpz_pow_ui
;; Fails: 0?
;; ============================================================================
IPW_ETAG  equ 8             ; the exponent's tag, across the GMP calls
IPW_BASED equ 16            ; the base as a double, likewise
IPW_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
; The widest result int_power will build: 2^34 bits is two gigabytes of digits,
; far past anything a program means to compute and far short of the size GMP
; aborts on.
IPW_MAX_BITS equ 1 << 34
DEF_FUNC int_power, IPW_FRAME
    call int_binop_unpack       ; rdi/edx = base, rsi/ecx = exponent, both ints
    test eax, eax
    jnz .operands_ok
    xor eax, eax                ; NULL Value = NotImplemented
    leave
    ret
.operands_ok:
    push rbx
    push r12
    push r13
    push r14

    mov r14d, edx           ; r14d = base_tag
    mov [rbp - IPW_ETAG], ecx   ; the exponent's tag, which the GMP calls
                                ; below clobber and .neg_exp still needs

    mov rbx, rdi           ; rbx = base
    mov r12, rsi           ; r12 = exponent

    ; The exponent's SIGN first, and from the value rather than from a
    ; truncated copy of it: mpz_get_si is undefined past int64, so the sign
    ; of 10**20 read back through it is whatever the low bits say.
    cmp ecx, INT_KIND_I64
    je .exp_smallint
    lea rdi, [r12 + PyIntObject.mpz]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    js .neg_exp
    ; Exponent is >= 0. Check if it fits in unsigned 64-bit for __gmpz_pow_ui;
    ; if >= 2**64, only bases 0, 1, -1 have representable answers.
    lea rdi, [r12 + PyIntObject.mpz]
    call __gmpz_fits_ulong_p wrt ..plt
    test eax, eax
    jz .exp_huge
    lea rdi, [r12 + PyIntObject.mpz]
    call __gmpz_get_ui wrt ..plt
    mov r13, rax
    jmp .pow_pos_exp
.exp_huge:
    ; Positive exponent >= 2**64: 0**e -> 0, 1**e -> 1, (-1)**e -> +-1 by parity,
    ; and any |base| >= 2 exceeds IPW_MAX_BITS -> MemoryError.
    cmp r14d, INT_KIND_I64
    je .exp_huge_i64
    lea rdi, [rbx + PyIntObject.mpz]
    mov esi, 2
    call __gmpz_sizeinbase wrt ..plt
    cmp rax, 1
    ja .ptb_raise
    lea rdi, [rbx + PyIntObject.mpz]
    call __gmpz_get_si wrt ..plt
    mov rbx, rax
.exp_huge_i64:
    test rbx, rbx
    jz .exp_huge_ret_base       ; 0 ** (positive) == 0
    cmp rbx, 1
    je .exp_huge_ret_base       ; 1 ** (positive) == 1
    cmp rbx, -1
    jne .ptb_raise              ; |base| >= 2 -> MemoryError
    lea rdi, [r12 + PyIntObject.mpz]
    xor esi, esi
    call __gmpz_tstbit wrt ..plt
    test eax, eax
    jnz .exp_huge_ret_base      ; odd exponent -> -1
    mov ebx, 1                  ; even exponent -> 1
.exp_huge_ret_base:
    mov rax, rbx
    jmp .pow_fits
.exp_smallint:
    mov r13, r12
    ; Negative exponent: return float (int ** -n = 1/int**n)
    test r13, r13
    js .neg_exp

.pow_pos_exp:

    ; Repeated squaring in int64, while it fits.  Without this `i ** 2` cost
    ; two ap_mallocs, two __gmpz_inits, a __gmpz_pow_ui and an int_shrink --
    ; malloc and free were 32% of an `i ** 2` loop.
    ;
    ; Every imul is checked, and a bail lands in the GMP path below with the
    ; base and exponent untouched in rbx/r13, so nothing has to be undone.
    ; The base is squared only when another bit remains, so an overflow in the
    ; final squaring -- whose value would never have been used -- cannot send a
    ; result that fitted to GMP.
    cmp r14d, INT_KIND_I64
    jne .pow_wide
    cmp r13, 64
    jae .pow_wide          ; any base except 0 and +-1 overflows below 64,
                           ; and GMP settles those three quickly
    mov eax, 1                      ; result
    mov rsi, rbx           ; b, the running square
    mov rdi, r13           ; e, the remaining exponent
.pow_loop:
    test rdi, rdi
    jz .pow_fits
    test dil, 1
    jz .pow_square
    imul rax, rsi
    jo .pow_wide
.pow_square:
    shr rdi, 1
    jz .pow_fits
    imul rsi, rsi
    jo .pow_wide
    jmp .pow_loop
.pow_fits:
    V_PACK_I64 rax, rdx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.pow_wide:
    ; Convert base to GMP if needed
    ; r14d = base_tag from int_unwrap
    xor ecx, ecx
    cmp r14d, INT_KIND_I64
    jne .base_gmp
    mov rdi, rbx
    call smallint_to_pyint
    mov rbx, rax
    mov cl, 1
.base_gmp:
    ; Refuse a result too wide to build, BEFORE asking GMP to build it.
    ; __gmpz_pow_ui reaches __gmp_overflow_in_mpz on a size it cannot
    ; represent, and that raises SIGFPE and kills the process -- there is no
    ; error return to check afterwards.  `Decimal(10**19).sqrt()` at
    ; decimal's MAX_PREC asks for one, which is how test_decimal took the
    ; whole sweep down with it.
    ;
    ; CPython reaches MemoryError by failing the allocation; this reaches the
    ; same answer without trying, since the width is known from the base's
    ; and the exponent's.
    push rcx
    push rcx                            ; twice: one push flips the parity
    lea rdi, [rbx + PyIntObject.mpz]
    mov esi, 2
    call __gmpz_sizeinbase wrt ..plt    ; the base's width in bits
    pop rcx
    pop rcx
    ; 0, 1 and -1 answer in one bit however large the exponent is, and every
    ; other base needs at least two -- so this one compare is the whole
    ; special case, and `1 ** 10**19` stays 1 rather than becoming a refusal.
    cmp rax, 1
    jbe .pow_size_ok
    mul r13                             ; rdx:rax = bits * exponent
    test rdx, rdx
    jnz .pow_too_big
    ; Through a register: a 64-bit immediate does not fit in a cmp, and NASM
    ; truncates rather than refusing, so `cmp rax, 1 << 34` compared against
    ; zero and refused 2 ** 64.
    mov rdx, IPW_MAX_BITS
    cmp rax, rdx
    ja .pow_too_big
.pow_size_ok:

    push rcx
    call int_alloc_raw
    push rax
    INIT_OBJ_RC_S rax, rcx
    lea rcx, [rel int_type]
    mov [rax + PyObject.ob_type], rcx
    lea rdi, [rax + PyIntObject.mpz]
    call __gmpz_init wrt ..plt
    mov rax, [rsp]
    lea rdi, [rax + PyIntObject.mpz]
    lea rsi, [rbx + PyIntObject.mpz]
    mov rdx, r13           ; exponent (unsigned)
    call __gmpz_pow_ui wrt ..plt
    pop rax
    pop rcx
    test cl, cl
    jz .pow_done
    push rax
    sub rsp, 8              ; the lone push above flips the parity, and
                            ;   int_dealloc reaches __gmpz_clear
    mov rdi, rbx
    call int_dealloc
    add rsp, 8
    pop rax
.pow_done:
    mov rdi, rax
    call int_shrink
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.pow_too_big:
    test cl, cl
    jz .ptb_raise
    mov rdi, rbx                        ; the base this path converted
    call int_dealloc
.ptb_raise:
    pop r14
    pop r13
    pop r12
    pop rbx
    extern exc_MemoryError_type
    SET_EXC exc_MemoryError_type, "integer result too large to represent"
    leave
    ret                         ; rax = 0, with it pending

.neg_exp:
    ; int ** negative -> float: delegate to float_pow, which handles all IEEE
    ; edge cases (0 ** -n ZeroDivisionError, subnormals like 2 ** -1074 without
    ; intermediate overflow, huge exponents, etc.) in O(1).
    ;
    ; Both operands become doubles through float_to_f64, which is where the
    ; CORRECT conversion lives: it renders the integer to a decimal string and
    ; lets strtod round it to nearest even, as CPython's PyLong_AsDouble does.
    ; This path used GMP's mpz_get_d, which TRUNCATES toward zero, so an
    ; integer sitting between two doubles picked the lower neighbour and the
    ; reciprocal of the wrong neighbour is a different float: (10**30) ** -1
    ; answered 1e-30 where CPython says 9.999999999999999e-31.  float_to_f64
    ; also handles an exponent past int64 without the magnitude and sign
    ; damage mpz_get_si would do.
    cmp r14d, INT_KIND_I64
    je .neg_exp_base_i64
    mov rdi, rbx
    extern float_to_f64
    call float_to_f64
    jmp .neg_exp_have_base
.neg_exp_base_i64:
    cvtsi2sd xmm0, rbx
.neg_exp_have_base:
    movsd [rbp - IPW_BASED], xmm0
    ; The exponent, as the object rather than the int64 r13 holds when it fit.
    cmp dword [rbp - IPW_ETAG], INT_KIND_I64
    je .neg_exp_exp_i64
    mov rdi, r12
    call float_to_f64
    jmp .neg_exp_have_exp
.neg_exp_exp_i64:
    cvtsi2sd xmm0, r12
.neg_exp_have_exp:
    movq rsi, xmm0
    V_FROM_F64 rsi, rax
    mov rdi, [rbp - IPW_BASED]
    V_FROM_F64 rdi, rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    extern float_pow
    jmp float_pow
END_FUNC int_power


;; ============================================================================
;; int_getattr(rdi = self Value, rsi = name str) -> rax = Value, or NULL
;;
;; real, imag, numerator and denominator.  numbers.py and fractions.py reach
;; for all four on a plain int, and every one of them was an AttributeError:
;; only bool and complex had this chain, so `(5).real` raised while
;; `True.real` did not.
;;
;; Not a getset descriptor -- getset_descr_new is a stub whose accessors are
;; NULL and which nothing in the tree invokes.  bool_getattr and
;; complex_getattr do exactly this, for exactly these names.  Returning NULL
;; rather than raising is what lets bit_length() and __eq__ coexist with it:
;; op_load_attr falls through to the MRO's tp_dicts.
;;
;; The argument is a Value, so all three shapes of int arrive here -- an
;; immediate, a heap int and a subclass instance -- and .real has to hand
;; back a plain int for the last of them, as CPython does.
;; ============================================================================
IG_SELF   equ 8
IG_NAME   equ 16
IG_FRAME  equ 16            ; + 0 pushes = 16

extern ap_strcmp
DEF_FUNC int_getattr, IG_FRAME
    mov [rbp - IG_SELF], rdi
    mov [rbp - IG_NAME], rsi

    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "real"
    call ap_strcmp
    test eax, eax
    jz .ig_self_value

    mov rdi, [rbp - IG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "numerator"
    call ap_strcmp
    test eax, eax
    jz .ig_self_value

    mov rdi, [rbp - IG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "imag"
    call ap_strcmp
    test eax, eax
    jz .ig_zero

    mov rdi, [rbp - IG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "denominator"
    call ap_strcmp
    test eax, eax
    jz .ig_one

    RET_NULL
    leave
    ret

.ig_self_value:
    mov rdi, [rbp - IG_SELF]
    call int_get_real
    leave
    ret

.ig_zero:
    mov rdi, [rbp - IG_SELF]
    call int_get_imag
    leave
    ret

.ig_one:
    mov rdi, [rbp - IG_SELF]
    call int_get_denominator
    leave
    ret
END_FUNC int_getattr

;; ============================================================================
;; int_get_real(rdi = self Value) -> rax = Value
;;
;; The getter behind int.real and int.numerator, reached both from the
;; tp_getattr chain above and from the getset descriptor in int_type.tp_dict.
;; An exact int answers with itself; a subclass answers with its value, so
;; that type(I(5).real) is int.
;; ============================================================================
DEF_FUNC int_get_real
    V_TEST_PTR rdi, rax
    ja .ig_self_out             ; an immediate is already a plain int
    ; Compare the TYPE, not the family flag: int_type carries
    ; TYPE_FLAG_INT_SUBCLASS itself, so that a subclass inherits it, and an
    ; exact heap int took the unwrapping path below.  int_unwrap reduced it
    ; to a SmallInt payload and V_PACK boxed it again -- a fresh object, so
    ; `v.real is v` was False for any v outside +-2^50, and the extra
    ; reference on top of that leaked one int per read.
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel int_type]
    cmp rax, rcx
    je .ig_self_out
    ; Anything else -- a bool, an int subclass instance -- unwraps to the
    ; plain int it holds.  True.__abs__() and True.__index__() are 1 in
    ; CPython, not True; True.real goes through bool_getattr and never gets
    ; here.  int_unwrap leaves a non-int alone, so the fallthrough is safe.
    call int_unwrap             ; rdi/edx = the plain int it wraps
    cmp edx, INT_KIND_I64
    je .ig_wrapped_i64
    ; A GMP pointer or non-int Value here is BORROWED: take a reference.
    mov rax, rdi
    INCREF_V rax, rcx
    leave
    ret
.ig_wrapped_i64:
    call val_from_i64
    leave
    ret
.ig_self_out:
    mov rax, rdi
    INCREF_V rax, rcx
    leave
    ret
END_FUNC int_get_real

;; ============================================================================
;; int_get_imag(rdi = self Value) -> rax = Value.  Always 0.
;; ============================================================================
DEF_FUNC int_get_imag
    mov rax, V_INT(0)
    leave
    ret
END_FUNC int_get_imag

;; ============================================================================
;; int_get_denominator(rdi = self Value) -> rax = Value.  Always 1.
;; ============================================================================
DEF_FUNC int_get_denominator
    mov rax, V_INT(1)
    leave
    ret
END_FUNC int_get_denominator


;; ============================================================================
;; int_float(rdi = operand Value) -> rax = a float Value
;; nb_float: what float(n) and n.__float__() both want.
;; Fails: 0
;; ============================================================================
DEF_FUNC int_float
    extern float_to_f64
    call float_to_f64
    movq rax, xmm0
    ; An integer too wide for a double is an OverflowError here, and only
    ; here: float_to_f64 is also what a COMPARISON goes through, and
    ; `10**400 > 1.0` has an answer.  CPython draws the line in the same
    ; place -- long_as_double raises, long_richcompare does not.
    mov rcx, rax
    mov rdx, 0x7FFFFFFFFFFFFFFF
    and rcx, rdx
    mov rdx, 0x7FF0000000000000
    cmp rcx, rdx
    jae .if_overflow
    V_FROM_F64 rax, rdx
    leave
    ret
.if_overflow:
    SET_EXC exc_OverflowError_type, "int too large to convert to float"
    leave
    ret
END_FUNC int_float


;; ============================================================================
;; Data
;; ============================================================================
section .data

align 8
one_double: dq 0x3ff0000000000000  ; 1.0

int_name_str: db "int", 0

section .data

align 8
global int_number_methods
int_number_methods:
    dq int_add              ; nb_add          +0
    dq int_sub              ; nb_subtract     +8
    dq int_mul              ; nb_multiply     +16
    dq int_mod              ; nb_remainder    +24
    dq 0                    ; nb_divmod       +32
    dq int_power            ; nb_power        +40
    dq int_neg              ; nb_negative     +48
    dq int_pos              ; nb_positive     +56
    dq int_abs              ; nb_absolute     +64
    dq int_bool             ; nb_bool         +72
    dq int_invert           ; nb_invert       +80
    dq int_lshift           ; nb_lshift       +88
    dq int_rshift           ; nb_rshift       +96
    dq int_and              ; nb_and          +104
    dq int_xor              ; nb_xor          +112
    dq int_or               ; nb_or           +120
    dq int_get_real         ; nb_int          +128 (an int is its own int)
    dq int_float            ; nb_float        +136
    dq int_floordiv         ; nb_floor_divide +144
    dq int_true_divide      ; nb_true_divide  +152
    dq int_get_real         ; nb_index        +160 (an int is its own index)
    dq 0                        ; nb_iadd         +168
    dq 0                        ; nb_isub         +176
    dq 0                        ; nb_imul         +184
    dq 0                        ; nb_irem         +192
    dq 0                        ; nb_ipow         +200
    dq 0                        ; nb_ilshift      +208
    dq 0                        ; nb_irshift      +216
    dq 0                        ; nb_iand         +224
    dq 0                        ; nb_ixor         +232
    dq 0                        ; nb_ior          +240
    dq 0                        ; nb_ifloor_divide +248
    dq 0                        ; nb_itrue_divide +256
    dq 0 ; nb_matmul
    dq 0 ; nb_imatmul

align 8
global int_type
int_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq int_name_str         ; tp_name
    dq PyIntObject_size     ; tp_basicsize
    dq int_dealloc          ; tp_dealloc
    dq int_repr             ; tp_repr
    dq int_repr             ; tp_str
    dq int_hash             ; tp_hash
    dq 0                    ; tp_call
    dq int_getattr          ; tp_getattr (.real/.imag/.numerator/.denominator)
    dq 0                    ; tp_setattr
    dq int_compare          ; tp_richcompare
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq 0                    ; tp_new
    dq int_number_methods   ; tp_as_number
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    dq 0                    ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_INT_SUBCLASS ; tp_flags
    dq 0                    ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
