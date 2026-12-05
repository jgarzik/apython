; pyo/int_arith.asm - integer arithmetic on sign-magnitude limb arrays
;
; Every integer is seen here as a VIEW: a pointer to 64-bit limbs, least
; significant first, and a signed limb count whose sign is the integer's.
; int_view (int.asm) builds one for any integer Value -- an immediate's
; magnitude goes in a scratch slot the caller lends -- so one implementation
; of each operation serves every size, from 2^50 to millions of bits.
;
; Each operation has two tiers:
;
;   - both operands at most one limb: registers only (int_small), one or two
;     instructions of arithmetic, and int_from_sm2 packs the answer;
;   - anything else: views, a result object allocated up front at the largest
;     size the answer can have, the limb kernels of int_limb.asm writing
;     straight into it, and int_finish trimming it -- to an immediate when the
;     answer turns out small.
;
; No operand is ever written.  An integer object is immutable from the moment
; int_finish or int_from_limbs returns it.

%include "macros.inc"
%include "object.inc"

extern int_type
extern bool_true
extern bool_false
extern int_view
extern int_alloc_cap
extern int_finish
extern int_from_limbs
extern int_from_sm2
extern int_dealloc
extern int_pos
extern int_hash_i64
extern int_cmp_result
extern val_from_i64
extern set_exception
extern exc_ZeroDivisionError_type
extern exc_ValueError_type
extern exc_OverflowError_type
extern exc_MemoryError_type
extern lmb_add_n
extern lmb_sub_n
extern lmb_add_1
extern lmb_sub_1
extern lmb_cmp
extern lmb_mul_1
extern lmb_mul_basecase
extern lmb_divrem_1
extern lmb_mod_1
extern lmb_lshift
extern lmb_rshift
extern __gmpn_mul
extern __gmpn_sqr
extern __gmpn_divrem_1
extern __gmpn_mod_1
extern __gmpn_tdiv_qr

section .rodata
align 8
ia_one: dq 1

section .text

; Frame shared by the *_general entry points: two scratch slots for the
; magnitudes of immediate operands, then four callee-saved pushes.
IA_SLOT_A equ 8
IA_SLOT_B equ 16
IA_FRAME  equ 16

; Open a frame and view both operands: r12/r13 = a's limbs and signed count,
; r14/rbx = b's.  A non-integer operand leaves through .notimpl.
%macro IA_ENTER2 0
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rsi
    lea r8, [rbp - IA_SLOT_A]
    call int_view
    test rax, rax
    jz .notimpl
    mov r12, rax
    mov r13, rdx
    mov rdi, rbx
    lea r8, [rbp - IA_SLOT_B]
    call int_view
    test rax, rax
    jz .notimpl
    mov r14, rax
    mov rbx, rdx
%endmacro

%macro IA_LEAVE 0
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
%endmacro

; NULL with nothing pending: NotImplemented.
%macro IA_NOTIMPL 0
.notimpl:
    xor eax, eax
    IA_LEAVE
%endmacro

; One operand of the one-limb tier: the Value in %1 (left untouched) becomes a
; magnitude in %2 and a sign mask in %3, or control leaves through %4 when it
; is not an exact int of exactly one limb.  A heap zero, a bool and a subclass
; instance all take the general path, where int_view sorts them out.
%macro INT_SMALL 4
    mov %2, %1
    shr %2, 48
    cmp %2, VH_INT_LO
    jb %%heap
    mov %2, %1
    sub %2, [rel v_int_bias]
    mov %3, %2
    sar %3, 63
    xor %2, %3
    sub %2, %3
    jmp %%done
%%heap:
    lea %2, [%1 - 1]
    cmp %2, [rel v_ptr_max_m1]
    ja %4
    lea %2, [rel int_type]
    cmp [%1 + PyObject.ob_type], %2
    jne %4
    movsxd %3, dword [%1 + PyIntObject.size]
    lea %2, [%3 + 1]
    test %2, -3
    jnz %4                      ; a count other than -1 or 1
    INT_OBJ_LIMBS %2, %1
    mov %2, [%2]
    sar %3, 63
%%done:
%endmacro

; One operand of the two-limb tier: the Value in %1 (left untouched) becomes a
; magnitude in %3:%2 and a sign mask in %4, or control leaves through %5 when
; it is not an exact int of one or two limbs.
%macro INT_LOAD2 5
    mov %2, %1
    shr %2, 48
    cmp %2, VH_INT_LO
    jb %%heap
    mov %2, %1
    sub %2, [rel v_int_bias]
    mov %4, %2
    sar %4, 63
    xor %2, %4
    sub %2, %4
    xor %3, %3
    jmp %%done
%%heap:
    lea %2, [%1 - 1]
    cmp %2, [rel v_ptr_max_m1]
    ja %5
    lea %2, [rel int_type]
    cmp [%1 + PyObject.ob_type], %2
    jne %5
    movsxd %4, dword [%1 + PyIntObject.size]
    lea %2, [%4 + 2]
    cmp %2, 4
    ja %5                       ; three limbs or more
    test %4, %4
    jz %5                       ; a heap zero
    INT_OBJ_LIMBS %3, %1
    mov %2, [%3]
    test %4, 1
    jnz %%one
    mov %3, [%3 + 8]
    jmp %%sign
%%one:
    xor %3, %3
%%sign:
    sar %4, 63
%%done:
%endmacro

; a + b for the two-limb tier: a = (r11:r10, r8), b = (rdx:rax, rcx).  A sum
; of three limbs leaves through %1 with rdi and rsi still the operands.
%macro IA_ADD_SMALL 1
    cmp r8, rcx
    jne %%differ
    add r10, rax
    adc r11, rdx
    jc %1
    jmp %%pack
%%differ:
    sub r10, rax
    sbb r11, rdx
    jnc %%pack
    not r10                     ; |a| < |b|: negate, and the sign is b's
    not r11
    add r10, 1
    adc r11, 0
    not r8
%%pack:
    mov rdi, r10
    mov rsi, r11
    mov rdx, r8
    jmp int_from_sm2
%endmacro

; The one-limb tier's front: a = (r10 magnitude, r11 sign mask), b = (rax,
; rdx).  rdi and rsi are untouched, for .general.
%macro IA_SMALL2 0
    INT_SMALL rdi, r10, r11, .general
    INT_SMALL rsi, rax, rdx, .general
%endmacro


;; ============================================================================
;; int_addsub_views(rdi = ap, rsi = an, rdx = bp, rcx = bn) -> rax = a + b
;; Signed counts.  To subtract, the caller negates bn.
;; ============================================================================
AS_OBJ   equ 8                  ; the result object
AS_FRAME equ 16
DEF_FUNC int_addsub_views, AS_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi                ; ap
    mov r13, rsi                ; an
    mov r14, rdx                ; bp
    mov rbx, rcx                ; bn
    ; a is the operand with at least as many limbs
    mov rax, r13
    neg rax
    cmovs rax, r13              ; |an|
    mov rdx, rbx
    neg rdx
    cmovs rdx, rbx              ; |bn|
    cmp rax, rdx
    jae .ordered
    xchg r12, r14
    xchg r13, rbx
    xchg rax, rdx
.ordered:
    test rdx, rdx
    jz .b_zero
    mov rcx, r13
    xor rcx, rbx
    js .subtract

    ; ---- same sign: |a| + |b|, one limb of headroom for the carry ---------
    ; A limb of headroom only when a carry out of the top is possible: the
    ; two top limbs overflow by themselves, or a's top limb is all ones.
    mov rdi, rax
    mov rcx, [r12 + rax*8 - 8]
    cmp rax, rdx
    jne .a_longer
    add rcx, [r14 + rdx*8 - 8]
    jc .headroom
.a_longer:
    cmp rcx, -1
    jne .exact
.headroom:
    inc rdi
.exact:
    call int_alloc_cap
    mov [rbp - AS_OBJ], rax
    mov rdi, rdx                ; rp
    mov rsi, r12
    mov rdx, r14
    mov rcx, rbx
    neg rcx
    cmovs rcx, rbx              ; |bn|
    mov rbx, rcx
    call lmb_add_n
    mov rcx, rax                ; carry
    mov rax, r13
    neg rax
    cmovs rax, r13              ; |an|
    mov r14, rax
    mov rdi, [rbp - AS_OBJ]
    INT_OBJ_LIMBS rdi, rdi
    sub rax, rbx                ; limbs of a past b's
    jz .add_top
    lea rsi, [r12 + rbx*8]
    lea rdi, [rdi + rbx*8]
    mov rdx, rax
    call lmb_add_1
    mov rcx, rax
    mov rdi, [rbp - AS_OBJ]
    INT_OBJ_LIMBS rdi, rdi
.add_top:
    test rcx, rcx
    jz .add_sized
    mov [rdi + r14*8], rcx      ; a carry always has its headroom
.add_sized:
    lea rsi, [r14 + rcx]        ; the count, with the carry limb if it is set
    jmp .finish

.subtract:
    ; ---- opposite signs: larger magnitude minus smaller --------------------
    cmp rax, rdx
    jne .sub_go
    mov rdi, r12
    mov rsi, r14
    mov rdx, rax
    call lmb_cmp
    test eax, eax
    jz .zero
    jns .sub_go
    xchg r12, r14
    xchg r13, rbx
.sub_go:
    mov rdi, r13
    neg rdi
    cmovs rdi, r13              ; |an|
    call int_alloc_cap
    mov [rbp - AS_OBJ], rax
    mov rdi, rdx
    mov rsi, r12
    mov rdx, r14
    mov rcx, rbx
    neg rcx
    cmovs rcx, rbx
    mov rbx, rcx                ; |bn|
    call lmb_sub_n
    mov rcx, rax                ; borrow
    mov rax, r13
    neg rax
    cmovs rax, r13
    mov r14, rax                ; |an|
    sub rax, rbx
    jz .sub_done
    mov rdi, [rbp - AS_OBJ]
    INT_OBJ_LIMBS rdi, rdi
    lea rdi, [rdi + rbx*8]
    lea rsi, [r12 + rbx*8]
    mov rdx, rax
    call lmb_sub_1
.sub_done:
    mov rsi, r14
.finish:
    ; rsi = the magnitude's limb count; the sign is a's
    test r13, r13
    jns .finish_pos
    neg rsi
.finish_pos:
    mov rdi, [rbp - AS_OBJ]
    call int_finish
    IA_LEAVE
.b_zero:
    mov rdi, r12
    mov rsi, r13
    call int_from_limbs
    IA_LEAVE
.zero:
    mov rax, V_INT(0)
    IA_LEAVE
END_FUNC int_addsub_views

;; ============================================================================
;; int_add(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; A NULL with nothing pending is NotImplemented.
;; ============================================================================
DEF_FUNC_BARE int_add
    INT_LOAD2 rdi, r10, r11, r8, .general
    INT_LOAD2 rsi, rax, rdx, rcx, .general
    IA_ADD_SMALL .general
.general:
    jmp int_add_general
END_FUNC int_add

;; ============================================================================
;; int_sub(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; ============================================================================
DEF_FUNC_BARE int_sub
    INT_LOAD2 rdi, r10, r11, r8, .general
    INT_LOAD2 rsi, rax, rdx, rcx, .general
    not rcx                     ; a - b = a + (-b); a zero's sign is unread
    IA_ADD_SMALL .general
.general:
    jmp int_sub_general
END_FUNC int_sub

;; ============================================================================
;; int_add_general(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; ============================================================================
DEF_FUNC int_add_general, IA_FRAME
    IA_ENTER2
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    call int_addsub_views
    IA_LEAVE
    IA_NOTIMPL
END_FUNC int_add_general

;; ============================================================================
;; int_sub_general(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; ============================================================================
DEF_FUNC int_sub_general, IA_FRAME
    IA_ENTER2
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    neg rcx
    call int_addsub_views
    IA_LEAVE
    IA_NOTIMPL
END_FUNC int_sub_general

;; ============================================================================
;; int_mul(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; Fails: 0?
;; ============================================================================
DEF_FUNC_BARE int_mul
    IA_SMALL2
    xor r11, rdx                ; the product's sign
    mul r10                     ; rdx:rax = the full product
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r11
    jmp int_from_sm2
.general:
    jmp int_mul_general
END_FUNC int_mul

;; ============================================================================
;; int_mul_general(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; Fails: 0?
;; ============================================================================
DEF_FUNC int_mul_general, IA_FRAME
    IA_ENTER2
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    call int_mul_views          ; err: the NULL goes back to the caller as it is
    IA_LEAVE
    IA_NOTIMPL
END_FUNC int_mul_general

;; ============================================================================
;; int_mul_views(rdi = ap, rsi = an, rdx = bp, rcx = bn) -> rax = a * b
;; Fails: 0
;; ============================================================================
MG_OBJ   equ 8                  ; the result object
MG_SIGN  equ 16                 ; the product's sign mask
MG_BUF   equ 64                 ; INT_INLINE_MAX + 1 limbs, at most five
MG_FRAME equ 64
DEF_FUNC int_mul_views, MG_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rbx, rcx
    test r13, r13
    jz .zero
    test rbx, rbx
    jz .zero
    mov rax, r13
    xor rax, rbx
    sar rax, 63
    mov [rbp - MG_SIGN], rax
    mov rax, r13
    neg rax
    cmovs rax, r13
    mov r13, rax                ; |an|
    mov rax, rbx
    neg rax
    cmovs rax, rbx
    mov rbx, rax                ; |bn|
    cmp r13, rbx
    jae .ordered
    xchg r12, r14
    xchg r13, rbx
.ordered:
    lea rdi, [r13 + rbx]
    cmp rdi, INT_INLINE_MAX + 1
    je .on_stack                ; one limb over inline, and the top is often zero
    cmp rdi, INT_MAX_LIMBS
    ja .too_big
    call int_alloc_cap
    mov [rbp - MG_OBJ], rax
    mov rdi, rdx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    mov r8, rbx
    cmp rbx, INT_MUL_GMP_MIN
    jb .basecase
    cmp r12, r14
    jne .gmp_mul
    cmp r13, rbx
    jne .gmp_mul
    call __gmpn_sqr wrt ..plt   ; (rp, ap, n): the same operand twice
    jmp .multiplied
.gmp_mul:
    call __gmpn_mul wrt ..plt
    jmp .multiplied
.basecase:
    call lmb_mul_basecase
.multiplied:
    mov rax, [rbp - MG_SIGN]
    lea rsi, [r13 + rbx]
    xor rsi, rax
    sub rsi, rax                ; signed count; int_finish trims a zero top
    mov rdi, [rbp - MG_OBJ]
    call int_finish
    IA_LEAVE
.on_stack:
    lea rdi, [rbp - MG_BUF]
    mov rsi, r12
    mov rdx, r13
    mov rcx, r14
    mov r8, rbx
    call lmb_mul_basecase
    mov rax, [rbp - MG_SIGN]
    lea rsi, [r13 + rbx]
    xor rsi, rax
    sub rsi, rax
    lea rdi, [rbp - MG_BUF]
    call int_from_limbs         ; trims, and allocates what the value needs
    IA_LEAVE
.zero:
    mov rax, V_INT(0)
    IA_LEAVE
.too_big:
    SET_EXC exc_MemoryError_type, "integer result too large to represent"
    xor eax, eax
    IA_LEAVE
END_FUNC int_mul_views

;; ============================================================================
;; int_divmod_views(rdi = ap, rsi = an, rdx = bp, rcx = bn, r8 = which)
;;   -> rax = a // b, rdx = a % b, floored as Python floors them
;; Fails: 0 in rax and in rdx, nothing pending: the divisor is zero, and the
;;   caller raises with its own message.
;;
;; `which` is 1 for the quotient, 2 for the remainder, 3 for both; the one not
;; asked for comes back as 0 (never a NULL that means failure: at least one of
;; the two asked-for results is always a Value).
;; ============================================================================
DV_WHICH equ 8
DV_QOBJ  equ 16
DV_ROBJ  equ 24
DV_QN    equ 32                 ; the quotient's limb count
DV_REM   equ 40                 ; a one-limb remainder
DV_SIGNS equ 48                 ; an ^ bn: bit 63 set when the signs differ
DV_FRAME equ 48
DEF_FUNC int_divmod_views, DV_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rbx, rcx
    mov [rbp - DV_WHICH], r8
    xor eax, eax
    mov [rbp - DV_QOBJ], rax
    mov [rbp - DV_ROBJ], rax
    test rbx, rbx
    jz .zero_div
    test r13, r13
    jz .both_zero
    mov rax, r13
    xor rax, rbx
    mov [rbp - DV_SIGNS], rax
    mov rax, r13
    neg rax
    cmovs rax, r13              ; A = |an|
    mov rdx, rbx
    neg rdx
    cmovs rdx, rbx              ; B = |bn|
    cmp rax, rdx
    jb .small_dividend
    cmp rdx, 1
    jne .long

    ; ---- one-limb divisor ---------------------------------------------------
    mov r13, rax                ; A; r13's sign is in DV_SIGNS with rbx's
    test qword [rbp - DV_WHICH], 1
    jz .mod_1
    ; A limbs are enough even for the floor's +1: a remainder means |b| >= 2,
    ; so the quotient is below half of 2^(64 A).
    mov rdi, rax
    call int_alloc_cap
    mov [rbp - DV_QOBJ], rax
    mov rdi, rdx
    cmp r13, INT_DIV1_GMP_MIN
    jb .div_1_native
    xor esi, esi
    mov rdx, r12
    mov rcx, r13
    mov r8, [r14]
    call __gmpn_divrem_1 wrt ..plt  ; (qp, 0, np, nn, d): a precomputed inverse
    jmp .have_rem_1
.div_1_native:
    mov rsi, r12
    mov rdx, r13
    mov rcx, [r14]
    call lmb_divrem_1
    jmp .have_rem_1
.mod_1:
    mov rdi, r12
    mov rsi, r13
    mov rdx, [r14]
    cmp r13, INT_MOD1_GMP_MIN
    jb .mod_1_native
    call __gmpn_mod_1 wrt ..plt
    jmp .have_rem_1
.mod_1_native:
    call lmb_mod_1
.have_rem_1:
    ; rax = the remainder's magnitude
    mov [rbp - DV_REM], rax
    test rax, rax
    jz .q_sign_1
    cmp qword [rbp - DV_SIGNS], 0
    jge .q_sign_1
    ; signs differ and it did not divide: q += 1, r = |b| - r
    mov rcx, [r14]
    sub rcx, rax
    mov [rbp - DV_REM], rcx
    mov rdi, [rbp - DV_QOBJ]
    test rdi, rdi
    jz .q_sign_1
    INT_OBJ_LIMBS rdi, rdi
    mov rsi, rdi
    mov rdx, r13
    mov ecx, 1
    call lmb_add_1
.q_sign_1:
    mov rdi, [rbp - DV_QOBJ]
    test rdi, rdi
    jz .r_1
    mov rsi, r13
    cmp qword [rbp - DV_SIGNS], 0
    jge .q_finish_1
    neg rsi
.q_finish_1:
    call int_finish
    mov [rbp - DV_QOBJ], rax
.r_1:
    xor edx, edx
    test qword [rbp - DV_WHICH], 2
    jz .out
    mov rdi, [rbp - DV_REM]
    xor esi, esi
    mov rdx, rbx
    sar rdx, 63                 ; the remainder takes the divisor's sign
    call int_from_sm2
    mov rdx, rax
    jmp .out

    ; ---- divisor of two limbs or more ---------------------------------------
.long:
    mov r13, rax                ; A
    mov rax, rbx
    sar rax, 63
    push rax                    ; b's sign mask, the remainder's
    push rdx                    ; B
    mov rbx, rdx
    lea rdi, [r13 + 2]
    sub rdi, rbx                ; A - B + 1, and one for the floor's carry
    mov [rbp - DV_QN], rdi
    call int_alloc_cap
    mov [rbp - DV_QOBJ], rax
    mov rdi, rbx
    call int_alloc_cap
    mov [rbp - DV_ROBJ], rax
    mov rdi, [rbp - DV_QOBJ]
    INT_OBJ_LIMBS rdi, rdi
    mov rax, [rbp - DV_QN]
    mov qword [rdi + rax*8 - 8], 0
    mov rsi, [rbp - DV_ROBJ]
    INT_OBJ_LIMBS rsi, rsi
    xor edx, edx
    mov rcx, r12
    mov r8, r13
    mov r9, r14
    sub rsp, 8
    push rbx                    ; dn, the seventh argument: at [rsp] for the call
    call __gmpn_tdiv_qr wrt ..plt
    add rsp, 16
    ; is the remainder zero?
    mov rdi, [rbp - DV_ROBJ]
    INT_OBJ_LIMBS rdi, rdi
    mov rcx, rbx
.rem_scan:
    cmp qword [rdi + rcx*8 - 8], 0
    jne .rem_nonzero
    dec rcx
    jnz .rem_scan
    jmp .long_signs
.rem_nonzero:
    cmp qword [rbp - DV_SIGNS], 0
    jge .long_signs
    ; r = |b| - r, q += 1
    mov rsi, r14
    mov rdx, rdi
    mov rcx, rbx
    call lmb_sub_n
    mov rdi, [rbp - DV_QOBJ]
    INT_OBJ_LIMBS rdi, rdi
    mov rsi, rdi
    mov rdx, [rbp - DV_QN]
    mov ecx, 1
    call lmb_add_1
.long_signs:
    mov rdi, [rbp - DV_QOBJ]
    mov rsi, [rbp - DV_QN]
    cmp qword [rbp - DV_SIGNS], 0
    jge .long_q
    neg rsi
.long_q:
    call int_finish
    mov [rbp - DV_QOBJ], rax
    mov rdi, [rbp - DV_ROBJ]
    pop rsi                     ; B
    pop rax                     ; b's sign mask
    xor rsi, rax
    sub rsi, rax
    call int_finish
    mov [rbp - DV_ROBJ], rax
    ; drop whichever was not asked for
    test qword [rbp - DV_WHICH], 1
    jnz .long_keep_q
    mov rdi, [rbp - DV_QOBJ]
    DECREF_V rdi, rax
    mov qword [rbp - DV_QOBJ], 0
.long_keep_q:
    test qword [rbp - DV_WHICH], 2
    jnz .long_keep_r
    mov rdi, [rbp - DV_ROBJ]
    DECREF_V rdi, rax
    mov qword [rbp - DV_ROBJ], 0
.long_keep_r:
    mov rax, [rbp - DV_QOBJ]
    mov rdx, [rbp - DV_ROBJ]
    jmp .ret

    ; ---- |a| has fewer limbs than |b|: q is 0 or -1 --------------------------
.small_dividend:
    cmp qword [rbp - DV_SIGNS], 0
    jl .sd_differ
    mov rdi, r12
    mov rsi, r13
    call int_from_limbs         ; r = a
    mov rdx, rax
    mov rax, V_INT(0)
    jmp .ret_which
.sd_differ:
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    call int_addsub_views       ; r = a + b
    mov rdx, rax
    mov rax, V_INT(-1)
.ret_which:
    ; rax = q (an immediate), rdx = r (may be a heap int)
    test qword [rbp - DV_WHICH], 2
    jnz .ret
    mov [rbp - DV_QOBJ], rax
    mov rdi, rdx
    DECREF_V rdi, rax
    mov rax, [rbp - DV_QOBJ]
    xor edx, edx
    jmp .ret
.both_zero:
    mov rax, V_INT(0)
    mov rdx, rax
    jmp .ret
.zero_div:
    xor eax, eax
    xor edx, edx
    jmp .ret
.out:
    mov rax, [rbp - DV_QOBJ]
.ret:
    lea rsp, [rbp - DV_FRAME - 32]
    IA_LEAVE
END_FUNC int_divmod_views

; a // b and a % b for a of up to two limbs and b of one: a = (r11:r10, r8),
; b = (rcx, r9), b != 0 -> the quotient in (r11:rax, r8), the remainder in
; (rdx, r9).  With a remainder the divisor is at least 2, so the +1 that
; floors a negative quotient cannot carry out.
%macro IA_DIVMOD_SMALL2 0
    xor edx, edx
    test r11, r11
    jz %%low
    mov rax, r11
    div rcx
    mov r11, rax
%%low:
    mov rax, r10
    div rcx
    xor r8, r9                  ; the quotient's sign
    jz %%same
    test rdx, rdx
    jz %%same
    add rax, 1
    adc r11, 0
    sub rcx, rdx
    mov rdx, rcx                ; r = |b| - r
%%same:
%endmacro

;; ============================================================================
;; int_floordiv(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; Fails: 0?
;; ============================================================================
DEF_FUNC_BARE int_floordiv
    INT_LOAD2 rdi, r10, r11, r8, .general
    INT_SMALL rsi, rcx, r9, .general
    test rcx, rcx
    jz .general                 ; a zero divisor raises there
    IA_DIVMOD_SMALL2
    mov rdi, rax
    mov rsi, r11
    mov rdx, r8
    jmp int_from_sm2
.general:
    mov edx, 1
    jmp int_divmod_general
END_FUNC int_floordiv

;; ============================================================================
;; int_mod(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; Fails: 0?
;; ============================================================================
DEF_FUNC_BARE int_mod
    INT_LOAD2 rdi, r10, r11, r8, .general
    INT_SMALL rsi, rcx, r9, .general
    test rcx, rcx
    jz .general
    IA_DIVMOD_SMALL2
    mov rdi, rdx
    xor esi, esi
    mov rdx, r9
    jmp int_from_sm2
.general:
    mov edx, 2
    jmp int_divmod_general
END_FUNC int_mod

;; ============================================================================
;; int_divmod_general(rdi = a Value, rsi = b Value, edx = which)
;;   -> rax = the quotient (which = 1 or 3) or the remainder (which = 2), and
;;      rdx = the remainder when which = 3; NULL in rax for NotImplemented
;; Fails: 0?
;; ============================================================================
DG_WHICH equ 24
DG_FRAME equ 32
DEF_FUNC int_divmod_general, DG_FRAME
    mov [rbp - DG_WHICH], rdx
    IA_ENTER2
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    mov r8, [rbp - DG_WHICH]
    call int_divmod_views       ; err: 0 in both is a zero divisor, raised below
    mov rcx, rax
    or rcx, rdx
    jz .zero_div
    cmp qword [rbp - DG_WHICH], 2
    jne .done
    mov rax, rdx
.done:
    IA_LEAVE
.zero_div:
    cmp qword [rbp - DG_WHICH], 2
    je .zero_mod
    SET_EXC exc_ZeroDivisionError_type, "integer division or modulo by zero"
    xor eax, eax
    IA_LEAVE
.zero_mod:
    SET_EXC exc_ZeroDivisionError_type, "integer modulo by zero"
    xor eax, eax
    IA_LEAVE
    IA_NOTIMPL
END_FUNC int_divmod_general

;; ============================================================================
;; int_bitop_views(rdi = ap, rsi = an, rdx = bp, rcx = bn, r8 = op)
;;   -> rax = a & b (op 0), a | b (op 1) or a ^ b (op 2)
;;
;; Python defines these on two's complement with the sign extended forever;
;; the limbs are sign-magnitude.  Each operand is converted on the fly -- a
;; negative x is ~(|x| - 1), which needs only a borrow carried up the limbs --
;; over one limb more than the longer operand, so the top limb of the result
;; is pure sign.  A negative result is converted back in place.
;; ============================================================================
BV_OBJ   equ 8
BV_LEN   equ 16                 ; limbs in the result
BV_OP    equ 24
BV_FRAME equ 32
DEF_FUNC int_bitop_views, BV_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rbx, rcx
    mov [rbp - BV_OP], r8
    mov rax, r13
    or rax, rbx
    js .signed                  ; a negative operand: two's complement, below
    ; ---- both non-negative: the limbs are the bits ---------------------------
    cmp r13, rbx
    jae .pos_ordered
    xchg r12, r14
    xchg r13, rbx               ; a is the longer
.pos_ordered:
    test rbx, rbx
    jz .pos_zero                ; x op 0
    mov rdi, r13
    cmp qword [rbp - BV_OP], 0
    cmove rdi, rbx              ; AND is no longer than the shorter
    mov [rbp - BV_LEN], rdi
    call int_alloc_cap
    mov [rbp - BV_OBJ], rax
    xor ecx, ecx
    mov rax, [rbp - BV_OP]
    cmp eax, 1
    jb .pos_and
    je .pos_or
.pos_xor:
    mov rax, [r12 + rcx*8]
    xor rax, [r14 + rcx*8]
    mov [rdx + rcx*8], rax
    inc rcx
    cmp rcx, rbx
    jb .pos_xor
    jmp .pos_tail
.pos_or:
    mov rax, [r12 + rcx*8]
    or rax, [r14 + rcx*8]
    mov [rdx + rcx*8], rax
    inc rcx
    cmp rcx, rbx
    jb .pos_or
.pos_tail:
    cmp rcx, r13                ; the longer operand's remaining limbs, as they are
    jae .pos_finish
    mov rax, [r12 + rcx*8]
    mov [rdx + rcx*8], rax
    inc rcx
    jmp .pos_tail
.pos_and:
    mov rax, [r12 + rcx*8]
    and rax, [r14 + rcx*8]
    mov [rdx + rcx*8], rax
    inc rcx
    cmp rcx, rbx
    jb .pos_and
.pos_finish:
    mov rdi, [rbp - BV_OBJ]
    mov rsi, [rbp - BV_LEN]
    call int_finish
    IA_LEAVE
.pos_zero:
    mov rax, V_INT(0)
    cmp qword [rbp - BV_OP], 0
    je .pos_ret                 ; x & 0
    mov rdi, r12
    mov rsi, r13
    call int_from_limbs         ; x | 0, x ^ 0
.pos_ret:
    IA_LEAVE
.signed:
    mov rax, r13
    neg rax
    cmovs rax, r13
    mov rdx, rbx
    neg rdx
    cmovs rdx, rbx
    cmp rax, rdx
    cmovb rax, rdx
    lea rdi, [rax + 1]
    mov [rbp - BV_LEN], rdi
    call int_alloc_cap
    mov [rbp - BV_OBJ], rax
    mov rdi, rdx                ; rp
    ; a: r8 = limbs left, r10 = sign mask, r9 = borrow
    mov r8, r13
    mov r10, r13
    sar r10, 63
    xor r8, r10
    sub r8, r10                 ; |an|
    mov r9, r10
    neg r9                      ; borrow starts at 1 for a negative operand
    ; b: rsi = limbs left, r11 = sign mask, r13 = borrow
    mov rsi, rbx
    mov r11, rbx
    sar r11, 63
    xor rsi, r11
    sub rsi, r11
    mov r13, r11
    neg r13
    mov rcx, [rbp - BV_LEN]
    mov rbx, [rbp - BV_OP]
.loop:
    xor eax, eax
    test r8, r8
    jz .a_done
    mov rax, [r12]
    add r12, 8
    dec r8
.a_done:
    sub rax, r9
    mov r9d, 0                  ; lint: flags -- the borrow out of this limb
    setc r9b
    xor rax, r10
    xor edx, edx
    test rsi, rsi
    jz .b_done
    mov rdx, [r14]
    add r14, 8
    dec rsi
.b_done:
    sub rdx, r13
    mov r13d, 0                 ; lint: flags -- the borrow out of this limb
    setc r13b
    xor rdx, r11
    cmp ebx, 1
    jb .op_and
    je .op_or
    xor rax, rdx
    jmp .store
.op_and:
    and rax, rdx
    jmp .store
.op_or:
    or rax, rdx
.store:
    mov [rdi], rax
    add rdi, 8
    dec rcx
    jnz .loop
    ; rax = the top limb: all ones when the result is negative
    mov rsi, [rbp - BV_LEN]
    test rax, rax
    jns .finish
    ; magnitude = ~r + 1
    mov rdi, [rbp - BV_OBJ]
    INT_OBJ_LIMBS rdi, rdi
    mov rcx, rsi
    mov edx, 1
.negate:
    mov rax, [rdi]
    not rax
    add rax, rdx
    mov [rdi], rax
    mov edx, 0                  ; lint: flags -- the carry into the next limb
    setc dl
    add rdi, 8
    dec rcx
    jnz .negate
    neg rsi
.finish:
    mov rdi, [rbp - BV_OBJ]
    call int_finish
    IA_LEAVE
END_FUNC int_bitop_views

; The three bitwise operators' two-limb tier.  Each operand becomes two's
; complement over 128 bits with its sign mask as a third, infinite, word; the
; instruction is applied to all three; and the result is turned back.  A
; negative result of magnitude exactly 2^128 comes back as zero limbs, and
; goes to the general path instead.
%macro IA_BITOP 2               ; %1 = instruction, %2 = op index for the views
    INT_LOAD2 rdi, r10, r11, r8, .general
    INT_LOAD2 rsi, rax, rdx, rcx, .general
    xor r10, r8
    xor r11, r8
    sub r10, r8
    sbb r11, r8
    xor rax, rcx
    xor rdx, rcx
    sub rax, rcx
    sbb rdx, rcx
    %1 r10, rax
    %1 r11, rdx
    %1 r8, rcx
    xor r10, r8
    xor r11, r8
    sub r10, r8
    sbb r11, r8
    test r8, r8
    jz .pack
    mov rax, r10
    or rax, r11
    jz .general
.pack:
    mov rdi, r10
    mov rsi, r11
    mov rdx, r8
    jmp int_from_sm2
.general:
    mov edx, %2
    jmp int_bitop_general
%endmacro

;; ============================================================================
;; int_and(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; ============================================================================
DEF_FUNC_BARE int_and
    IA_BITOP and, 0
END_FUNC int_and

;; ============================================================================
;; int_or(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; ============================================================================
DEF_FUNC_BARE int_or
    IA_BITOP or, 1
END_FUNC int_or

;; ============================================================================
;; int_xor(rdi = a Value, rsi = b Value) -> rax = Value, or NULL
;; ============================================================================
DEF_FUNC_BARE int_xor
    IA_BITOP xor, 2
END_FUNC int_xor

;; ============================================================================
;; int_bitop_general(rdi = a Value, rsi = b Value, edx = op) -> rax = Value,
;;   or NULL for NotImplemented
;; ============================================================================
BG_OP    equ 24
BG_FRAME equ 32
DEF_FUNC int_bitop_general, BG_FRAME
    mov [rbp - BG_OP], rdx
    IA_ENTER2
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    mov r8, [rbp - BG_OP]
    call int_bitop_views
    IA_LEAVE
    IA_NOTIMPL
END_FUNC int_bitop_general

;; ============================================================================
;; int_invert(rdi = operand Value) -> rax = Value
;; ~x = (-x) + (-1)
;; ============================================================================
IV_FRAME equ 16
DEF_FUNC int_invert, IV_FRAME
    lea r8, [rbp - IA_SLOT_A]
    call int_view
    test rax, rax
    jz .ret
    mov rdi, rax
    mov rsi, rdx
    neg rsi
    lea rdx, [rel ia_one]
    mov rcx, -1
    call int_addsub_views
.ret:
    leave
    ret
END_FUNC int_invert

;; ============================================================================
;; int_neg(rdi = operand Value) -> rax = Value
;; ============================================================================
DEF_FUNC int_neg, IV_FRAME
    lea r8, [rbp - IA_SLOT_A]
    call int_view
    test rax, rax
    jz .ret
    mov rdi, rax
    mov rsi, rdx
    neg rsi
    call int_from_limbs
.ret:
    leave
    ret
END_FUNC int_neg

;; ============================================================================
;; int_abs(rdi = operand Value) -> rax = Value
;; ============================================================================
AB_SELF  equ 16
AB_FRAME equ 16
DEF_FUNC int_abs, AB_FRAME
    mov [rbp - AB_SELF], rdi
    lea r8, [rbp - IA_SLOT_A]
    call int_view
    test rax, rax
    jz .ret
    test rdx, rdx
    js .negative
    mov rdi, [rbp - AB_SELF]
    call int_pos                ; the same exact int, or a fresh one for a
    leave                       ; bool or a subclass instance
    ret
.negative:
    mov rdi, rax
    mov rsi, rdx
    neg rsi
    call int_from_limbs
.ret:
    leave
    ret
END_FUNC int_abs

;; ============================================================================
;; int_lshift(rdi = a Value, rsi = count Value) -> rax = Value, or NULL
;; Fails: 0?
;; ============================================================================
DEF_FUNC_BARE int_lshift
    INT_LOAD2 rdi, r10, r11, r8, .general
    INT_SMALL rsi, rcx, rdx, .general
    test rdx, rdx
    jnz .general                ; a negative count raises there
    cmp rcx, 127
    ja .general
    cmp ecx, 64
    jae .by_limb
    mov rax, r11
    shld r11, r10, cl
    shl r10, cl
    mov r9, r11
    shr r9, cl
    cmp r9, rax
    jne .general                ; bits left the second limb
    jmp .pack
.by_limb:
    test r11, r11
    jnz .general
    mov r11, r10
    shl r11, cl                 ; the count modulo 64
    mov r9, r11
    shr r9, cl
    cmp r9, r10
    jne .general
    xor r10d, r10d
.pack:
    mov rdi, r10
    mov rsi, r11
    mov rdx, r8
    jmp int_from_sm2
.general:
    jmp int_lshift_general
END_FUNC int_lshift

;; ============================================================================
;; int_lshift_general(rdi = a Value, rsi = count Value) -> rax = Value, or NULL
;; Fails: 0?
;; ============================================================================
DEF_FUNC int_lshift_general, IA_FRAME
    IA_ENTER2
    test rbx, rbx
    js .negative
    xor edx, edx
    test r13, r13
    jz .go                      ; 0 << anything
    test rbx, rbx
    jz .go                      ; a << 0
    cmp rbx, 1
    ja .too_wide
    mov rdx, [r14]
.go:
    mov rdi, r12
    mov rsi, r13
    call int_lshift_views          ; err: the NULL goes back to the caller as it is
    IA_LEAVE
.negative:
    SET_EXC exc_ValueError_type, "negative shift count"
    xor eax, eax
    IA_LEAVE
.too_wide:
    SET_EXC exc_OverflowError_type, "too many digits in integer"
    xor eax, eax
    IA_LEAVE
    IA_NOTIMPL
END_FUNC int_lshift_general

;; ============================================================================
;; int_lshift_views(rdi = ap, rsi = an, rdx = count) -> rax = a << count
;; Fails: 0
;; ============================================================================
LS_OBJ   equ 8
LS_LIMBS equ 16                 ; whole limbs in the count
LS_FRAME equ 16
DEF_FUNC int_lshift_views, LS_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov rcx, rdx
    test r13, r13
    jz .zero
    test rcx, rcx
    jz .copy
    mov rax, rcx
    shr rax, 6
    mov [rbp - LS_LIMBS], rax
    mov rdx, r13
    neg rdx
    cmovs rdx, r13              ; |an|
    cmp rax, INT_MAX_LIMBS
    ja .too_wide
    mov rbx, rdx                ; |an|
    mov r14, rcx
    and r14d, 63                ; bits
    lea rdi, [rax + rdx]
    test r14, r14
    jz .cap_known
    mov r8, [r12 + rdx*8 - 8]
    mov ecx, 64
    sub ecx, r14d
    shr r8, cl                  ; the bits that leave the top limb
    cmp r8, 1
    sbb rdi, -1                 ; and one limb for them, when there are any
.cap_known:
    cmp rdi, INT_MAX_LIMBS
    ja .too_wide
    call int_alloc_cap
    mov [rbp - LS_OBJ], rax
    ; the whole limbs shifted in are zero
    mov rdi, rdx
    mov rcx, [rbp - LS_LIMBS]
    xor eax, eax
    rep stosq
    ; rdi = where a's limbs land
    test r14, r14
    jz .limbs_only
    mov rsi, r12
    mov rdx, rbx
    mov rcx, r14
    push rdi
    sub rsp, 8
    call lmb_lshift
    add rsp, 8
    pop rdi
    mov rsi, [rbp - LS_LIMBS]
    add rsi, rbx
    test rax, rax
    jz .signed
    mov [rdi + rbx*8], rax      ; the bits that left the top limb
    inc rsi
    jmp .signed
.limbs_only:
    mov rsi, r12
    mov rcx, rbx
    rep movsq
    mov rsi, [rbp - LS_LIMBS]
    add rsi, rbx
.signed:
    test r13, r13
    jns .finish
    neg rsi
.finish:
    mov rdi, [rbp - LS_OBJ]
    call int_finish
    IA_LEAVE
.copy:
    mov rdi, r12
    mov rsi, r13
    call int_from_limbs
    IA_LEAVE
.zero:
    mov rax, V_INT(0)
    IA_LEAVE
.too_wide:
    SET_EXC exc_OverflowError_type, "too many digits in integer"
    xor eax, eax
    IA_LEAVE
END_FUNC int_lshift_views

;; ============================================================================
;; int_rshift(rdi = a Value, rsi = count Value) -> rax = Value, or NULL
;; Fails: 0?
;;
;; A right shift floors.  For a negative operand that is the ceiling of the
;; magnitude's quotient, so a single bit shifted out adds one.
;; ============================================================================
DEF_FUNC_BARE int_rshift
    INT_LOAD2 rdi, r10, r11, r8, .general
    INT_SMALL rsi, rcx, rdx, .general
    test rdx, rdx
    jnz .general
    cmp rcx, 127
    ja .all_out
    mov r9, -1
    shl r9, cl
    not r9                      ; a mask of the count modulo 64 low bits
    cmp ecx, 64
    jae .by_limb
    and r9, r10                 ; the bits shifted out
    shrd r10, r11, cl
    shr r11, cl
    jmp .floor
.by_limb:
    and r9, r11
    or r9, r10
    mov r10, r11
    shr r10, cl
    xor r11d, r11d
.floor:
    test r9, r9
    jz .pack
    test r8, r8
    jz .pack
    add r10, 1                  ; a negative operand rounds away from zero
    adc r11, 0
.pack:
    mov rdi, r10
    mov rsi, r11
    mov rdx, r8
    jmp int_from_sm2
.all_out:
    mov rdi, r8
    neg rdi                     ; 1 for a negative operand: the answer is -1
    xor esi, esi
    mov rdx, r8
    jmp int_from_sm2
.general:
    jmp int_rshift_general
END_FUNC int_rshift

;; ============================================================================
;; int_rshift_general(rdi = a Value, rsi = count Value) -> rax = Value, or NULL
;; Fails: 0?
;; ============================================================================
DEF_FUNC int_rshift_general, IA_FRAME
    IA_ENTER2
    test rbx, rbx
    js .negative
    xor edx, edx
    test rbx, rbx
    jz .go                      ; a >> 0
    mov rdx, -1                 ; a count of two limbs shifts everything out
    cmp rbx, 1
    ja .go
    mov rdx, [r14]
.go:
    mov rdi, r12
    mov rsi, r13
    call int_rshift_views
    IA_LEAVE
.negative:
    SET_EXC exc_ValueError_type, "negative shift count"
    xor eax, eax
    IA_LEAVE
    IA_NOTIMPL
END_FUNC int_rshift_general

;; ============================================================================
;; int_rshift_views(rdi = ap, rsi = an, rdx = count) -> rax = a >> count
;;
;; A right shift floors.  For a negative operand that is the ceiling of the
;; magnitude's quotient, so a single set bit shifted out adds one.
;; ============================================================================
RS_OBJ   equ 8
RS_LOST  equ 16                 ; non-zero when a set bit was shifted out
RS_FRAME equ 16
DEF_FUNC int_rshift_views, RS_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov rcx, rdx
    test r13, r13
    jz .zero
    test rcx, rcx
    jz .copy
    mov rax, rcx
    shr rax, 6                  ; whole limbs
    mov rdx, r13
    neg rdx
    cmovs rdx, r13              ; |an|
    cmp rax, rdx
    jae .all_out
    mov r14, rcx
    and r14d, 63                ; bits
    ; any set bit among the limbs dropped whole?
    xor r8d, r8d
    xor ecx, ecx
.lost_scan:
    cmp rcx, rax
    jae .lost_done
    or r8, [r12 + rcx*8]
    inc rcx
    jmp .lost_scan
.lost_done:
    mov [rbp - RS_LOST], r8
    lea r12, [r12 + rax*8]      ; the limbs that stay
    sub rdx, rax
    mov rbx, rdx                ; their count
    mov rdi, r13
    shr rdi, 63
    add rdi, rdx                ; a negative operand's floor may carry a limb out
    call int_alloc_cap
    mov [rbp - RS_OBJ], rax
    mov rdi, rdx
    test r14, r14
    jz .limbs_only
    mov rsi, r12
    mov rdx, rbx
    mov rcx, r14
    call lmb_rshift
    or [rbp - RS_LOST], rax
    jmp .round
.limbs_only:
    mov rsi, r12
    mov rcx, rbx
    rep movsq
.round:
    mov rdi, [rbp - RS_OBJ]
    INT_OBJ_LIMBS rdi, rdi
    mov rsi, rbx
    test r13, r13
    jns .finish
    mov qword [rdi + rbx*8], 0
    cmp qword [rbp - RS_LOST], 0
    je .neg_finish
    mov rsi, rdi
    lea rdx, [rbx + 1]
    mov ecx, 1
    call lmb_add_1
    lea rsi, [rbx + 1]
.neg_finish:
    neg rsi
.finish:
    mov rdi, [rbp - RS_OBJ]
    call int_finish
    IA_LEAVE
.all_out:
    ; every bit shifted out: 0, or -1 for a negative operand
    mov rax, V_INT(0)
    test r13, r13
    jns .all_ret
    mov rax, V_INT(-1)
.all_ret:
    IA_LEAVE
.copy:
    mov rdi, r12
    mov rsi, r13
    call int_from_limbs
    IA_LEAVE
.zero:
    mov rax, V_INT(0)
    IA_LEAVE
END_FUNC int_rshift_views

;; ============================================================================
;; int_cmp_views(rdi = ap, rsi = an, rdx = bp, rcx = bn) -> eax = -1, 0 or 1
;; The signed counts order two integers by themselves unless they are equal.
;; ============================================================================
DEF_FUNC_BARE int_cmp_views
    cmp rsi, rcx
    jne .by_count
    mov r8, rsi                 ; the shared signed count
    mov rax, rsi
    neg rax
    cmovs rax, rsi              ; limbs
.limb:
    test rax, rax
    jz .equal
    mov r9, [rdi + rax*8 - 8]
    cmp r9, [rdx + rax*8 - 8]
    jne .differ
    dec rax
    jmp .limb
.differ:
    mov eax, 1
    mov ecx, -1
    cmovb eax, ecx
    test r8, r8
    jns .ret
    neg eax                     ; both negative: the larger magnitude is less
.ret:
    ret
.equal:
    xor eax, eax
    ret
.by_count:
    mov eax, 1
    mov edx, -1
    cmovl eax, edx
    ret
END_FUNC int_cmp_views

;; ============================================================================
;; int_compare(rdi = a Value, rsi = b Value, edx = PY_LT..PY_GE)
;;   -> rax = bool Value, or NULL for NotImplemented
;; ============================================================================
CP_OP    equ 24
CP_FRAME equ 32
DEF_FUNC_BARE int_compare
    mov r9d, edx
    INT_LOAD2 rdi, r10, r11, r8, .general
    INT_LOAD2 rsi, rax, rdx, rcx, .general
    cmp r8, rcx
    jne .by_sign
    cmp r11, rdx
    jne .by_magnitude
    cmp r10, rax
    je .equal
.by_magnitude:
    setb al                     ; |a| < |b|
    movzx eax, al
    and r8d, 1
    xor eax, r8d                ; ... which is a < b unless both are negative
    mov ecx, 2
    sub ecx, eax                ; int_cmp_result's column: 1 less, 2 greater
    jmp .have
.by_sign:
    mov ecx, 2
    mov eax, 1
    cmovl ecx, eax              ; the negative one is the lesser
    jmp .have
.equal:
    mov ecx, 3
.have:
    lea rax, [rel int_cmp_result]
    lea rax, [rax + r9*4]
    cmp byte [rax + rcx], 0
    lea rax, [rel bool_false]
    lea rdx, [rel bool_true]
    cmovne rax, rdx
    ret
.general:
    mov edx, r9d
    jmp int_compare_general
END_FUNC int_compare

;; ============================================================================
;; int_compare_general(rdi = a Value, rsi = b Value, edx = PY_LT..PY_GE)
;;   -> rax = bool Value, or NULL for NotImplemented
;; ============================================================================
DEF_FUNC int_compare_general, CP_FRAME
    mov [rbp - CP_OP], rdx
    IA_ENTER2
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    call int_cmp_views
    ; int_cmp_result's column: 1 = less, 2 = greater, 3 = equal
    mov ecx, 3
    test eax, eax
    jz .have
    mov ecx, 1
    js .have
    mov ecx, 2
.have:
    mov rdx, [rbp - CP_OP]
    lea rax, [rel int_cmp_result]
    lea rax, [rax + rdx*4]
    movzx eax, byte [rax + rcx]
    lea rdx, [rel bool_false]
    lea rcx, [rel bool_true]
    test eax, eax
    mov rax, rdx
    cmovnz rax, rcx
    IA_LEAVE
    IA_NOTIMPL
END_FUNC int_compare_general

;; ============================================================================
;; int_hash(rdi = Value) -> rax = the hash
;; sign(v) * (|v| mod 2^61-1), with -1 mapped to -2.
;; ============================================================================
HS_FRAME equ 16
DEF_FUNC int_hash, HS_FRAME
    lea r8, [rbp - IA_SLOT_A]
    call int_view
    test rax, rax
    jz .zero
    mov rsi, rax
    mov r8, rdx                 ; signed count
    mov rcx, rdx
    neg rcx
    cmovs rcx, rdx
    xor edx, edx
    test rcx, rcx
    jz .signed
    mov r9, PYHASH_MODULUS
    cmp rcx, INT_HASH_GMP_MIN
    jb .native
    push r8
    sub rsp, 8
    mov rdi, rsi
    mov rsi, rcx
    mov rdx, r9
    call __gmpn_mod_1 wrt ..plt
    add rsp, 8
    pop r8
    mov rdx, rax
    jmp .signed
.native:
    ; 2^64 = 8 and 2^61 = 1 modulo 2^61-1, so a step is shifts and adds.  The
    ; running value h stays <= 2^61: (h << 3) wraps to 0 exactly when h is
    ; 2^61, and h >> 58 is then the 8 it should have been.
.loop:
    mov rax, [rsi + rcx*8 - 8]
    mov r10, rax
    shr r10, 61
    and rax, r9
    add rax, r10                ; the limb, folded: <= P + 7
    mov r10, rdx
    shr r10, 58
    add rax, r10
    shl rdx, 3
    and rdx, r9
    add rdx, rax                ; 8h + limb, <= 2P + 15
    mov rax, rdx
    shr rax, 61
    and rdx, r9
    add rdx, rax                ; folded once more: <= 2^61
    dec rcx
    jnz .loop
    cmp rdx, r9
    jb .signed
    sub rdx, r9
.signed:
    mov rax, rdx
    test r8, r8
    jns .fix
    neg rax
.fix:
    cmp rax, -1
    jne .ret
    mov rax, -2
.ret:
    leave
    ret
.zero:
    xor eax, eax
    leave
    ret
END_FUNC int_hash

;; ============================================================================
;; int_bool(rdi = Value) -> eax = 0 or 1
;; ============================================================================
DEF_FUNC int_bool, HS_FRAME
    lea r8, [rbp - IA_SLOT_A]
    call int_view
    xor ecx, ecx
    test rax, rax
    jz .ret
    test rdx, rdx
    setnz cl
.ret:
    mov eax, ecx
    leave
    ret
END_FUNC int_bool
