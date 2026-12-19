; decimal_num.asm - native `_decimal`: decimal.Decimal.
;
; Most of it is one libmpdec function each, so a method is a two-instruction
; stub naming that function and the worker that has its shape: what operands it
; converts and whether it takes a context.  A worker passes every function the
; context and the status word; one that has no use for them does not look.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "clinic.inc"
%include "methodinit.inc"
%include "statictype.inc"
%include "decimal.inc"

extern add_new_staticmethod
extern ap_free
extern ap_malloc
extern clinic_bind
extern complex_from_doubles
extern complex_type
extern core_publish
extern core_publish_str
extern ctx_optional
extern dec_alloc
extern dec_clear
extern dec_context
extern dec_dealloc
extern dec_finish
extern dec_from_any
extern dec_from_float_exact
extern dec_is_float
extern dec_is_subtype
extern dec_max_settings
extern dec_mpd_to_int
extern dec_no_memory
extern dec_operand
extern dec_operand_needed
extern dec_set_triple
extern dec_signal
extern dec_ssize
extern dec_take_text
extern dec_text
extern dec_to_int
extern dec_traverse
extern dict_add_getset
extern dict_get
extern dict_new
extern dict_type
extern exc_format
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern float_from_f64
extern float_to_f64
extern float_type
extern float_type_call
extern gc_dealloc
extern import_module
extern instance_setattr
extern int_floordiv
extern int_is_integer
extern int_ten_power
extern int_times_power
extern loc_str_from_cstr
extern math_gcd
extern mbstowcs
extern new_check_class
extern notimpl_singleton
extern obj_call_n
extern object_hash
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern builtin_isinstance
extern str_from_cstr_heap
extern str_new
extern str_vformat
extern strlen
extern builtin_func_new_checked
extern dict_set_str
extern gc_alloc
extern gc_track
extern str_intern_cstr
extern str_type
extern tuple_new
extern type_stamp_methods
extern type_type
extern val_from_i64
extern mpd_adjexp
extern mpd_class
extern mpd_compare_total
extern mpd_compare_total_mag
extern mpd_del
extern mpd_free
extern mpd_iscanonical
extern mpd_isfinite
extern mpd_isinfinite
extern mpd_isnan
extern mpd_isnormal
extern mpd_isqnan
extern mpd_issigned
extern mpd_issnan
extern mpd_issubnormal
extern mpd_iszero
extern mpd_parse_fmt_str
extern mpd_qabs
extern mpd_qadd
extern mpd_qand
extern mpd_qcmp
extern mpd_qcompare
extern mpd_qcompare_signal
extern mpd_qcopy
extern mpd_qcopy_abs
extern mpd_qcopy_negate
extern mpd_qcopy_sign
extern mpd_qdiv
extern mpd_qdivint
extern mpd_qdivmod
extern mpd_qexp
extern mpd_qfma
extern mpd_qformat_spec
extern mpd_qget_ssize
extern mpd_qinvert
extern mpd_qln
extern mpd_qlog10
extern mpd_qlogb
extern mpd_qmax
extern mpd_qmax_mag
extern mpd_qmin
extern mpd_qmin_mag
extern mpd_qminus
extern mpd_qmul
extern mpd_qncopy
extern mpd_qnew
extern mpd_qnext_minus
extern mpd_qnext_plus
extern mpd_qnext_toward
extern mpd_qor
extern mpd_qplus
extern mpd_qpow
extern mpd_qpowmod
extern mpd_qquantize
extern mpd_qreduce
extern mpd_qrem
extern mpd_qrem_near
extern mpd_qrotate
extern mpd_qround_to_int
extern mpd_qround_to_intx
extern mpd_qscaleb
extern mpd_qshift
extern mpd_qsqrt
extern mpd_qsset_ssize
extern mpd_qsub
extern mpd_qxor
extern mpd_same_quantum
extern mpd_to_eng_size
extern mpd_to_sci
extern mpd_validate_lconv

extern mn___repr__
extern decimal_method_repr
extern mn___str__
extern decimal_method_str
extern mn___hash__
extern decimal_method_hash
extern mn___lt__
extern decimal_method_lt
extern mn___le__
extern decimal_method_le
extern mn___eq__
extern decimal_method_eq
extern mn___ne__
extern decimal_method_ne
extern mn___gt__
extern decimal_method_gt
extern mn___ge__
extern decimal_method_ge
extern mn___add__
extern decimal_method_add
extern mn___radd__
extern decimal_method_radd
extern mn___sub__
extern decimal_method_sub
extern mn___rsub__
extern decimal_method_rsub
extern mn___mul__
extern decimal_method_mul
extern mn___rmul__
extern decimal_method_rmul
extern mn___mod__
extern decimal_method_mod
extern mn___rmod__
extern decimal_method_rmod
extern mn___truediv__
extern decimal_method_truediv
extern mn___rtruediv__
extern decimal_method_rtruediv
extern mn___floordiv__
extern decimal_method_floordiv
extern mn___rfloordiv__
extern decimal_method_rfloordiv
extern mn___divmod__
extern decimal_method_divmod
extern mn___rdivmod__
extern decimal_method_rdivmod
extern mn___neg__
extern decimal_method_neg
extern mn___pos__
extern decimal_method_pos
extern mn___abs__
extern decimal_method_abs
extern mn___bool__
extern decimal_method_bool
extern mn___pow__
extern decimal_method_pow
extern mn___rpow__
extern decimal_method_rpow
extern mn___getattribute__
extern object_method_getattribute
extern mn___int__
extern mn___float__
extern mn___complex__
extern mn___format__
extern mn___round__
extern mn___ceil__
extern mn___floor__
extern mn___trunc__
extern mn___reduce__
extern add_method_to_dict_checked

section .text

;; ############################################################################
;;                       THE WORKERS
;; ############################################################################

;; dec_op1(rdi = f(result, a, settings, status), rsi = a Decimal,
;;         rdx = the Context) -> rax = the result
;; Fails: 0
DO_CTX    equ 8
DO_STATUS equ 16
DO_FRAME  equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dec_op1, DO_FRAME
    push rbx
    mov [rbp - DO_CTX], rdx
    mov qword [rbp - DO_STATUS], 0
    push rdi
    push rsi
    call dec_alloc
    pop rsi
    pop r8
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    add rsi, PyDecimal.mpd
    mov rdx, [rbp - DO_CTX]
    add rdx, PyDecContext.ctx
    lea rcx, [rbp - DO_STATUS]
    call r8
    mov rdi, rbx
    mov rsi, [rbp - DO_CTX]
    mov edx, [rbp - DO_STATUS]
    pop rbx
    leave
    jmp dec_finish
END_FUNC dec_op1

;; dec_op2(rdi = f(result, a, b, settings, status), rsi, rdx = Decimals,
;;         rcx = the Context) -> rax = the result
;; Fails: 0
DEF_FUNC_LOCAL dec_op2, DO_FRAME
    push rbx
    mov [rbp - DO_CTX], rcx
    mov qword [rbp - DO_STATUS], 0
    push rdi
    push rsi
    push rdx
    sub rsp, 8
    call dec_alloc
    add rsp, 8
    pop rdx
    pop rsi
    pop r9
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    add rsi, PyDecimal.mpd
    add rdx, PyDecimal.mpd
    mov rcx, [rbp - DO_CTX]
    add rcx, PyDecContext.ctx
    lea r8, [rbp - DO_STATUS]
    call r9
    mov rdi, rbx
    mov rsi, [rbp - DO_CTX]
    mov edx, [rbp - DO_STATUS]
    pop rbx
    leave
    jmp dec_finish
END_FUNC dec_op2

;; dec_op1_any(rdi = the function, rsi = a Value, rdx = the Context)
;;   -> rax = the result
;; Fails: 0
DOA_FN    equ 8
DOA_CTX   equ 16
DOA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dec_op1_any, DOA_FRAME
    push rbx
    mov [rbp - DOA_FN], rdi
    mov [rbp - DOA_CTX], rdx
    mov rdi, rsi
    mov rsi, rdx
    call dec_operand_needed
    ERR_NULL .out
    mov rbx, rax
    mov rdi, [rbp - DOA_FN]
    mov rsi, rax
    mov rdx, [rbp - DOA_CTX]
    call dec_op1                ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dec_op1_any

;; dec_op2_any(rdi = the function, rsi, rdx = Values, rcx = the Context)
;;   -> rax = the result
;; Fails: 0
DOB_FN    equ 8
DOB_CTX   equ 16
DOB_B     equ 24
DOB_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC dec_op2_any, DOB_FRAME
    push rbx
    push r12
    mov [rbp - DOB_FN], rdi
    mov [rbp - DOB_B], rdx
    mov [rbp - DOB_CTX], rcx
    mov rdi, rsi
    mov rsi, rcx
    call dec_operand_needed
    ERR_NULL .out
    mov rbx, rax
    mov rdi, [rbp - DOB_B]
    mov rsi, [rbp - DOB_CTX]
    call dec_operand_needed
    ERR_NULL .release
    mov r12, rax
    mov rdi, [rbp - DOB_FN]
    mov rsi, rbx
    mov rdx, r12
    mov rcx, [rbp - DOB_CTX]
    call dec_op2                ; err: 0 is the answer then
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rax, r12
.release:
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_op2_any

;; dec_op3_any(rdi = f(result, a, b, c, settings, status), rsi = an array of
;;   three Values, rdx = the Context) -> rax = the result
;; Fails: 0
DOC_FN     equ 8
DOC_CTX    equ 16
DOC_VALUES equ 24
DOC_C      equ 32               ; the operands, as Decimals: an upward array
DOC_B      equ 40
DOC_A      equ 48
DOC_STATUS equ 56
DOC_FRAME  equ 56               ; + 1 push = 64, 16-aligned
DEF_FUNC dec_op3_any, DOC_FRAME
    push rbx
    mov [rbp - DOC_FN], rdi
    mov [rbp - DOC_VALUES], rsi
    mov [rbp - DOC_CTX], rdx
    mov qword [rbp - DOC_STATUS], 0
    xor ebx, ebx
.convert:
    mov rax, [rbp - DOC_VALUES]
    mov rdi, [rax + rbx*8]
    mov rsi, [rbp - DOC_CTX]
    call dec_operand_needed
    ERR_NULL .release
    mov [rbp - DOC_A + rbx*8], rax
    inc ebx
    cmp ebx, 3
    jb .convert
    call dec_alloc
    push rax
    push rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, [rbp - DOC_A]
    add rsi, PyDecimal.mpd
    mov rdx, [rbp - DOC_B]
    add rdx, PyDecimal.mpd
    mov rcx, [rbp - DOC_C]
    add rcx, PyDecimal.mpd
    mov r8, [rbp - DOC_CTX]
    add r8, PyDecContext.ctx
    lea r9, [rbp - DOC_STATUS]
    call [rbp - DOC_FN]
    pop rdi
    pop rdi
    mov rsi, [rbp - DOC_CTX]
    mov edx, [rbp - DOC_STATUS]
    call dec_finish             ; err: 0 is the answer then
.release:
    mov [rbp - DOC_FN], rax
.next:
    test ebx, ebx
    jz .out
    dec ebx
    mov rdi, [rbp - DOC_A + rbx*8]
    call obj_decref
    jmp .next
.out:
    mov rax, [rbp - DOC_FN]
    pop rbx
    leave
    ret
END_FUNC dec_op3_any

;; dec_bool_any(rdi = f(a, settings), rsi = a Value, rdx = the Context)
;;   -> rax = True or False
;; Fails: 0
DEF_FUNC dec_bool_any, DOA_FRAME
    push rbx
    mov [rbp - DOA_FN], rdi
    mov [rbp - DOA_CTX], rdx
    mov rdi, rsi
    mov rsi, rdx
    call dec_operand_needed
    ERR_NULL .out
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, [rbp - DOA_CTX]
    add rsi, PyDecContext.ctx
    call [rbp - DOA_FN]
    mov rdi, rbx
    mov ebx, eax
    call obj_decref
    mov eax, ebx
    test eax, eax
    setnz al
    movzx eax, al
    RET_BOOL_RAX
.out:
    pop rbx
    leave
    ret
END_FUNC dec_bool_any

;; dec_same_quantum(rdi, rsi = Values, rdx = the Context) -> rax = a bool
;; Fails: 0
DSM_CTX   equ 8
DSM_B     equ 16
DSM_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC dec_same_quantum, DSM_FRAME
    push rbx
    push r12
    mov [rbp - DSM_B], rsi
    mov [rbp - DSM_CTX], rdx
    mov rsi, rdx
    call dec_operand_needed
    ERR_NULL .out
    mov rbx, rax
    mov rdi, [rbp - DSM_B]
    mov rsi, [rbp - DSM_CTX]
    call dec_operand_needed
    ERR_NULL .release
    mov r12, rax
    lea rdi, [rbx + PyDecimal.mpd]
    lea rsi, [rax + PyDecimal.mpd]
    call mpd_same_quantum
    mov rdi, r12
    mov r12d, eax
    call obj_decref
    mov eax, r12d
    test eax, eax
    setnz al
    movzx eax, al
    RET_BOOL_RAX
.release:
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_same_quantum

; Three of libmpdec's functions, taking the arguments the workers give.
;; dec_copy_sign_op(result, a, b, settings, status) -> eax
;; ABI: leaf
DEF_FUNC_BARE dec_copy_sign_op
    mov rcx, r8
    jmp mpd_qcopy_sign
END_FUNC dec_copy_sign_op
;; dec_copy_abs_op(result, a, settings, status) -> eax
;; ABI: leaf
DEF_FUNC_BARE dec_copy_abs_op
    mov rdx, rcx
    jmp mpd_qcopy_abs
END_FUNC dec_copy_abs_op
;; dec_copy_negate_op(result, a, settings, status) -> eax
;; ABI: leaf
DEF_FUNC_BARE dec_copy_negate_op
    mov rdx, rcx
    jmp mpd_qcopy_negate
END_FUNC dec_copy_negate_op

;; ############################################################################
;;                       OPERATORS
;; ############################################################################

;; dec_nb_binary(rdi = left, rsi = right, rdx = the function) -> rax = the result
;; Fails: 0?
DNB_LEFT  equ 8
DNB_RIGHT equ 16
DNB_FN    equ 24
DNB_CTX   equ 32
DNB_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dec_nb_binary, DNB_FRAME
    push rbx
    push r12
    mov [rbp - DNB_LEFT], rdi
    mov [rbp - DNB_RIGHT], rsi
    mov [rbp - DNB_FN], rdx
    call dec_context
    mov [rbp - DNB_CTX], rax
    mov rdi, [rbp - DNB_LEFT]
    mov rsi, [rbp - DNB_RIGHT]
    V_TEST_PTR rdi, rcx
    ja .convert
    IS_OBJ_TYPE rdi, decimal_type
    jne .convert
    V_TEST_PTR rsi, rcx
    ja .convert
    IS_OBJ_TYPE rsi, decimal_type
    jne .convert
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, [rbp - DNB_FN]
    mov rcx, rax
    pop r12
    pop rbx
    leave
    jmp dec_op2                 ; the caller holds both
.convert:
    mov rsi, rax
    call dec_operand            ; err: declined or raised, and both leave here
    test rax, rax
    jz .out                     ; declined, or raised
    mov rbx, rax
    mov rdi, [rbp - DNB_RIGHT]
    mov rsi, [rbp - DNB_CTX]
    call dec_operand            ; err: declined or raised, and both leave here
    test rax, rax
    jz .release                 ; declined, or raised
    mov r12, rax
    mov rdi, [rbp - DNB_FN]
    mov rsi, rbx
    mov rdx, r12
    mov rcx, [rbp - DNB_CTX]
    call dec_op2                ; err: 0 is the answer then
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rax, r12
.release:
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_nb_binary

;; dec_nb_unary(rdi = a Decimal, rdx = the function) -> rax = the result
;; Fails: 0
DEF_FUNC_LOCAL dec_nb_unary
    push rdi
    push rdx
    call dec_context
    pop rdi
    pop rsi
    mov rdx, rax
    leave
    jmp dec_op1
END_FUNC dec_nb_unary

%macro DEC_NB 4                 ; %1 = slot, %2 = function, %3 = worker
;; dec_nb_<slot>(rdi = left, rsi = right) -> rax = the result
;; Fails: 0?
DEF_FUNC_BARE_LOCAL dec_nb_%1
    lea rdx, [rel %2]
    jmp %3
END_FUNC dec_nb_%1
%endmacro
DEC_NB add, mpd_qadd, dec_nb_binary, "left"
DEC_NB subtract, mpd_qsub, dec_nb_binary, "left"
DEC_NB multiply, mpd_qmul, dec_nb_binary, "left"
DEC_NB remainder, mpd_qrem, dec_nb_binary, "left"
DEC_NB true_divide, mpd_qdiv, dec_nb_binary, "left"
DEC_NB floor_divide, mpd_qdivint, dec_nb_binary, "left"
DEC_NB negative, mpd_qminus, dec_nb_unary, ""
DEC_NB positive, mpd_qplus, dec_nb_unary, ""
DEC_NB absolute, mpd_qabs, dec_nb_unary, ""

;; dec_nb_power(rdi = base, rsi = exponent) -> rax = the power
;; Fails: 0?
DEF_FUNC_BARE_LOCAL dec_nb_power
    lea rdx, [rel mpd_qpow]
    jmp dec_nb_binary
END_FUNC dec_nb_power

;; dec_pow_args(rdi = args: base, exponent and modulus, rsi = 3) -> rax = the
;;   power, or NotImplemented
;; Fails: 0
DPA_ARGS   equ 8
DPA_CTX    equ 16
DPA_C      equ 24               ; the operands, as Decimals: an upward array
DPA_B      equ 32
DPA_A      equ 40
DPA_STATUS equ 48
DPA_FRAME  equ 56               ; + 1 push = 64, 16-aligned
DEF_FUNC dec_pow_args, DPA_FRAME
    push rbx
    mov [rbp - DPA_ARGS], rdi
    mov rax, [rdi + ARG2]
    IS_NONE rax
    je .two
    call dec_context
    mov [rbp - DPA_CTX], rax
    mov qword [rbp - DPA_STATUS], 0
    xor ebx, ebx
.convert:
    mov rax, [rbp - DPA_ARGS]
    mov rdi, [rax + rbx*8]
    mov rsi, [rbp - DPA_CTX]
    call dec_operand            ; err: declined or raised, and both leave here
    test rax, rax
    jz .refused
    mov [rbp - DPA_A + rbx*8], rax
    inc ebx
    cmp ebx, 3
    jb .convert
    call dec_alloc
    push rax
    push rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, [rbp - DPA_A]
    add rsi, PyDecimal.mpd
    mov rdx, [rbp - DPA_B]
    add rdx, PyDecimal.mpd
    mov rcx, [rbp - DPA_C]
    add rcx, PyDecimal.mpd
    mov r8, [rbp - DPA_CTX]
    add r8, PyDecContext.ctx
    lea r9, [rbp - DPA_STATUS]
    call mpd_qpowmod
    pop rdi
    pop rdi
    mov rsi, [rbp - DPA_CTX]
    mov edx, [rbp - DPA_STATUS]
    call dec_finish             ; err: 0 is the answer then
    jmp .release
.refused:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .release
    lea rax, [rel notimpl_singleton]
    INCREF rax
.release:
    mov [rbp - DPA_ARGS], rax
.next:
    test ebx, ebx
    jz .out
    dec ebx
    mov rdi, [rbp - DPA_A + rbx*8]
    call obj_decref
    jmp .next
.out:
    mov rax, [rbp - DPA_ARGS]
    pop rbx
    leave
    ret
.two:
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call dec_nb_power           ; err: told apart below
    test rax, rax
    jnz .done
    cmp qword [gs:ThreadState.current_exception], 0
    jne .done
    lea rax, [rel notimpl_singleton]
    INCREF rax
.done:
    pop rbx
    leave
    ret
END_FUNC dec_pow_args

;; dec_nb_divmod(rdi = left, rsi = right) -> rax = (quotient, remainder)
;; Fails: 0?
DEF_FUNC_LOCAL dec_nb_divmod, DNB_FRAME
    push rbx
    push r12
    mov [rbp - DNB_LEFT], rdi
    mov [rbp - DNB_RIGHT], rsi
    call dec_context
    mov [rbp - DNB_CTX], rax
    mov rdi, [rbp - DNB_LEFT]
    mov rsi, rax
    call dec_operand            ; err: declined or raised, and both leave here
    test rax, rax
    jz .out                     ; declined, or raised
    mov rbx, rax
    mov rdi, [rbp - DNB_RIGHT]
    mov rsi, [rbp - DNB_CTX]
    call dec_operand            ; err: declined or raised, and both leave here
    test rax, rax
    jz .release                 ; declined, or raised
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - DNB_CTX]
    call dec_divmod             ; err: 0 is the answer then
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rax, r12
.release:
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_nb_divmod

;; dec_divmod(rdi, rsi = Decimals, rdx = the Context) -> rax = (quotient,
;;   remainder)
;; Fails: 0
DDM_A      equ 8
DDM_B      equ 16
DDM_CTX    equ 24
DDM_STATUS equ 32
DDM_FRAME  equ 32               ; + 2 pushes = 48, 16-aligned
DEF_FUNC dec_divmod, DDM_FRAME
    push rbx
    push r12
    mov [rbp - DDM_A], rdi
    mov [rbp - DDM_B], rsi
    mov [rbp - DDM_CTX], rdx
    mov qword [rbp - DDM_STATUS], 0
    call dec_alloc
    mov rbx, rax
    call dec_alloc
    mov r12, rax
    lea rdi, [rbx + PyDecimal.mpd]
    lea rsi, [r12 + PyDecimal.mpd]
    mov rdx, [rbp - DDM_A]
    add rdx, PyDecimal.mpd
    mov rcx, [rbp - DDM_B]
    add rcx, PyDecimal.mpd
    mov r8, [rbp - DDM_CTX]
    add r8, PyDecContext.ctx
    lea r9, [rbp - DDM_STATUS]
    call mpd_qdivmod
    mov rdi, [rbp - DDM_CTX]
    mov esi, [rbp - DDM_STATUS]
    call dec_signal
    test eax, eax
    jnz .trapped
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], rbx
    mov [rcx + 8], r12
    pop r12
    pop rbx
    leave
    ret
.trapped:
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call obj_decref
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_divmod

;; dec_nb_bool(rdi = a Decimal) -> eax = 1 unless it is zero
DEF_FUNC_LOCAL dec_nb_bool
    add rdi, PyDecimal.mpd
    call mpd_iszero
    xor edx, edx
    test eax, eax
    setz dl
    mov eax, edx
    leave
    ret
END_FUNC dec_nb_bool

;; dec_nb_int(rdi = a Decimal) -> rax = int() of it
;; Fails: 0
DEF_FUNC_LOCAL dec_nb_int
    mov esi, RND_DOWN
    leave
    jmp dec_int_rounded
END_FUNC dec_nb_int

;; dec_int_rounded(rdi = a Decimal, esi = a rounding) -> rax = an int
;; Fails: 0
DEF_FUNC_LOCAL dec_int_rounded
    push rdi
    push rsi
    call dec_context
    mov rsi, rax
    pop rdx
    pop rdi
    leave
    jmp dec_to_int
END_FUNC dec_int_rounded

;; dec_nb_float(rdi = a Decimal) -> rax = float() of it
;; Fails: 0
;;
;; A coefficient below 2**53 and a power of ten up to 10**22 are both exact as
;; doubles, so one division or multiplication of them rounds just once.
DFL_STR   equ 8
DFL_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL dec_nb_float, DFL_FRAME
    push rbx
    mov rbx, rdi
    movzx eax, byte [rdi + PyDecimal.mpd + Mpd.flags]
    test eax, MPD_SPECIAL
    jnz .special
    cmp qword [rdi + PyDecimal.mpd + Mpd.len], 1
    jne .text
    mov rcx, [rdi + PyDecimal.mpd + Mpd.data]
    mov rcx, [rcx]
    mov rdx, rcx
    shr rdx, 53
    jnz .text
    mov rdx, [rdi + PyDecimal.mpd + Mpd.exp]
    lea r8, [rdx + 22]
    cmp r8, 44
    ja .text
    pxor xmm0, xmm0
    cvtsi2sd xmm0, rcx
    lea rcx, [rel dec_float_tens]
    test rdx, rdx
    js .divide
    mulsd xmm0, [rcx + rdx*8]
    jmp .sign
.divide:
    neg rdx
    divsd xmm0, [rcx + rdx*8]
.sign:
    test eax, MPD_NEG
    jz .positive
    xorpd xmm0, [rel dec_sign_bit]
.positive:
    pop rbx
    leave
    jmp float_from_f64
.special:
    test eax, MPD_SNAN
    jnz .signaling
    test eax, MPD_NAN
    jz .text
    CSTRING rdi, "nan"
    test eax, MPD_NEG
    jz .nan
    CSTRING rdi, "-nan"
.nan:
    call str_from_cstr_heap
    jmp .parse
.text:
    call dec_context
    mov rdi, rbx
    mov rsi, rax
    call dec_text
    ERR_NULL .out
.parse:
    mov [rbp - DFL_STR], rax
    lea rdi, [rel float_type]
    lea rsi, [rbp - DFL_STR]
    mov edx, 1
    call float_type_call        ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DFL_STR]
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.signaling:
    SET_EXC exc_ValueError_type, "cannot convert signaling NaN to float"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_nb_float

;; ############################################################################
;;                       COMPARING AND HASHING
;; ############################################################################

;; dec_richcompare(rdi = a Decimal, rsi = a Value, edx = PY_*) -> rax = a bool
;; Fails: 0?
DRC_OP     equ 8
DRC_CTX    equ 16
DRC_STATUS equ 24
DRC_SNAN   equ 32
DRC_FRAME  equ 32               ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dec_richcompare, DRC_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - DRC_OP], rdx
    mov qword [rbp - DRC_STATUS], 0
    call dec_context
    mov [rbp - DRC_CTX], rax
    V_TEST_PTR r12, rcx
    ja .convert
    IS_OBJ_TYPE r12, decimal_type
    jne .convert
    INCREF rbx
    INCREF r12
    jmp .compare
.convert:
    mov rdi, rbx
    mov rsi, r12
    mov edx, [rbp - DRC_OP]
    mov rcx, rax
    call dec_comparable         ; err: declined or raised, and both leave here
    test rax, rax
    jz .out                     ; declined, or raised
    mov rbx, rax
    mov r12, rdx
.compare:
    movzx eax, byte [rbx + PyDecimal.mpd + Mpd.flags]
    or al, [r12 + PyDecimal.mpd + Mpd.flags]
    and eax, MPD_SNAN
    mov [rbp - DRC_SNAN], rax
    lea rdi, [rbx + PyDecimal.mpd]
    lea rsi, [r12 + PyDecimal.mpd]
    lea rdx, [rbp - DRC_STATUS]
    call mpd_qcmp
    mov rdi, rbx
    mov ebx, eax
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov ecx, [rbp - DRC_OP]
    cmp ebx, MPD_INT_MAX
    je .unordered
    lea rdx, [rel dec_compare_masks]
    movzx edx, byte [rdx + rcx]
    inc ebx                     ; 0 less, 1 equal, 2 greater
    xor eax, eax
    bt edx, ebx
    setc al
    jmp .answer
.unordered:
    ; A signaling NaN always signals, and any NaN does when it is ordered.
    cmp qword [rbp - DRC_SNAN], 0
    jne .signal
    cmp ecx, PY_EQ
    je .no_order
    cmp ecx, PY_NE
    je .no_order
.signal:
    mov rdi, [rbp - DRC_CTX]
    mov esi, [rbp - DRC_STATUS]
    call dec_signal
    test eax, eax
    jnz .raised
.no_order:
    xor eax, eax
    cmp dword [rbp - DRC_OP], PY_NE
    sete al
.answer:
    RET_BOOL_RAX
    jmp .out
.raised:
    RET_NULL
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_richcompare

;; dec_comparable(rdi = a Decimal, rsi = a Value, edx = PY_*, rcx = the Context)
;;   -> rax, rdx = two Decimals, owned, that compare as they do
;; Fails: 0?
;; A float takes part exactly, with a FloatOperation unless it is only being
;; tested for equality; a Rational by multiplying the Decimal.
DCP_SELF  equ 8
DCP_OP    equ 16
DCP_CTX   equ 24
DCP_TMP   equ 32
DCP_ARGS  equ 48                ; isinstance()'s two
DCP_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL dec_comparable, DCP_FRAME
    push rbx
    push r12
    mov [rbp - DCP_SELF], rdi
    mov [rbp - DCP_OP], rdx
    mov [rbp - DCP_CTX], rcx
    mov rbx, rsi
    mov rdi, rsi
    mov rsi, rcx
    call dec_operand            ; err: declined or raised, and both leave here
    test rax, rax
    jnz .second
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rdi, rbx
    call dec_is_float
    test eax, eax
    jz .not_float
    mov eax, [rbp - DCP_OP]
    cmp eax, PY_EQ
    je .float
    cmp eax, PY_NE
    je .float
    mov rdi, [rbp - DCP_CTX]
    mov esi, DC_FLOAT_OP
    call dec_signal
    test eax, eax
    jnz .fail
.float:
    mov rdx, [rbp - DCP_CTX]
    or dword [rdx + PyDecContext.ctx + MpdCtx.status], DC_FLOAT_OP
    lea rdi, [rel decimal_type]
    mov rsi, rbx
    call dec_from_float_exact
    ERR_NULL .fail
.second:
    mov rdx, rax
    mov rax, [rbp - DCP_SELF]
    INCREF rax
    jmp .out
.not_float:
    V_TEST_PTR rbx, rax
    ja .declined
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel complex_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .not_complex
    mov eax, [rbp - DCP_OP]
    cmp eax, PY_EQ
    je .complex
    cmp eax, PY_NE
    jne .not_complex
.complex:
    pxor xmm1, xmm1
    ucomisd xmm1, [rbx + PyComplexObject.cval_imag]
    jne .declined
    jp .declined
    movsd xmm0, [rbx + PyComplexObject.cval_real]
    call float_from_f64
    mov rbx, rax
    lea rdi, [rel decimal_type]
    mov rsi, rax
    mov rdx, [rbp - DCP_CTX]
    or dword [rdx + PyDecContext.ctx + MpdCtx.status], DC_FLOAT_OP
    call dec_from_float_exact   ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rax
    mov rax, rbx
    test rax, rax
    jz .fail
    jmp .second
.not_complex:
    ; From here on Python code runs, which may change the context.
    mov rax, [rbp - DCP_CTX]
    INCREF rax
    mov [rbp - DCP_ARGS], rbx
    mov rax, [rel dec_rational]
    mov [rbp - DCP_ARGS + 8], rax
    lea rdi, [rbp - DCP_ARGS]
    mov esi, 2
    call builtin_isinstance
    ERR_NULL .drop_ctx
    mov r12, rax
    mov rdi, rax
    call obj_is_true            ; err: it is a bool
    xchg r12, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    test r12d, r12d
    jz .drop_ctx_declined
    mov rdi, rbx
    lea rsi, [rel dec_n_numerator]
    mov rdx, [rbp - DCP_CTX]
    call dec_from_attr
    ERR_NULL .drop_ctx
    mov r12, rax
    mov rax, [rbp - DCP_SELF]
    test byte [rax + PyDecimal.mpd + Mpd.flags], MPD_SPECIAL
    jz .scale
    INCREF rax
    jmp .both
.scale:
    mov rdi, rbx
    lea rsi, [rel dec_n_denominator]
    mov rdx, [rbp - DCP_CTX]
    call dec_from_attr
    ERR_NULL .drop_numerator
    mov rbx, rax
    mov rdi, [rbp - DCP_SELF]
    mov rsi, rax
    call dec_scaled             ; err: looked at below
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
    test rax, rax
    jz .drop_numerator
.both:
    mov [rbp - DCP_TMP], rax
    mov rdi, [rbp - DCP_CTX]
    call obj_decref             ; the current context still holds it, or raised
    mov rax, [rbp - DCP_TMP]
    mov rdx, r12
    jmp .out
.drop_numerator:
    mov rdi, r12
    call obj_decref
.drop_ctx:
    mov rdi, [rbp - DCP_CTX]
    call obj_decref
.fail:
    RET_NULL
    jmp .out
.drop_ctx_declined:
    mov rdi, [rbp - DCP_CTX]
    call obj_decref
.declined:
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_comparable

;; dec_from_attr(rdi = an object, rsi = an attribute's name, rdx = the Context)
;;   -> rax = that attribute as a Decimal
;; Fails: 0
DAT_CTX   equ 8
DAT_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dec_from_attr, DAT_FRAME
    push rbx
    mov [rbp - DAT_CTX], rdx
    call dec_getattr
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    call int_is_integer
    test eax, eax
    jz .not_int
    mov rdi, rbx
    mov rsi, [rbp - DAT_CTX]
    call dec_operand            ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rax
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.not_int:
    mov rdi, rbx
    DECREF_V rdi, rax
    SET_EXC exc_TypeError_type, "argument must be an integer"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_from_attr

;; dec_getattr(rdi = a Value, rsi = a C string) -> rax = that attribute
;; Fails: 0
DGA_OBJ   equ 8
DGA_NAME  equ 16
DGA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC dec_getattr, DGA_FRAME
    push rbx
    mov [rbp - DGA_OBJ], rdi
    mov [rbp - DGA_NAME], rsi
    mov rdi, rsi
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - DGA_OBJ]
    mov rsi, rax
    call obj_getattr_opt        ; err: looked at below
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
    test rax, rax
    jnz .out
    cmp qword [gs:ThreadState.current_exception], 0
    jne .out
    extern exc_AttributeError_type
    lea rdi, [rel exc_AttributeError_type]
    CSTRING rsi, "'%T' object has no attribute '%s'"
    mov rdx, [rbp - DGA_OBJ]
    mov rcx, [rbp - DGA_NAME]
    call exc_format             ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
END_FUNC dec_getattr

;; dec_scaled(rdi = a finite Decimal, rsi = another) -> rax = their product,
;;   exactly
;; Fails: 0
;; The exponent is put on afterwards, so that nothing overflows; mpd_qcmp takes
;; one that is out of range.
DSC_A      equ 8
DSC_B      equ 16
DSC_STATUS equ 24
DSC_FRAME  equ 32               ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dec_scaled, DSC_FRAME
    push rbx
    push r12
    mov [rbp - DSC_A], rdi
    mov [rbp - DSC_B], rsi
    mov qword [rbp - DSC_STATUS], 0
    add rdi, PyDecimal.mpd
    call mpd_qncopy
    test rax, rax
    jz .memory
    mov r12, rax
    mov qword [rax + Mpd.exp], 0
    call dec_alloc
    mov rbx, rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, r12
    mov rdx, [rbp - DSC_B]
    add rdx, PyDecimal.mpd
    lea rcx, [rel dec_max_settings]
    lea r8, [rbp - DSC_STATUS]
    call mpd_qmul
    mov rax, [rbp - DSC_A]
    mov rax, [rax + PyDecimal.mpd + Mpd.exp]
    mov [rbx + PyDecimal.mpd + Mpd.exp], rax
    mov rdi, r12
    call mpd_del
    mov rax, rbx
    cmp dword [rbp - DSC_STATUS], 0
    jne .inexact
.out:
    pop r12
    pop rbx
    leave
    ret
.inexact:
    mov rdi, rbx
    call obj_decref
    SET_EXC exc_ValueError_type, "exact conversion for comparison failed"
    RET_NULL
    jmp .out
.memory:
    call dec_no_memory
    jmp .out
END_FUNC dec_scaled

;; dec_hash(rdi = a Decimal) -> rax = its hash, which an equal int, float or
;;   Fraction has too
;; Fails: -1
DHS_STATUS   equ 8
DHS_SETTINGS equ 8 + MpdCtx_size
DHS_FRAME    equ 8 + MpdCtx_size ; + 3 pushes = 80, 16-aligned
DEF_FUNC_LOCAL dec_hash, DHS_FRAME
    push rbx
    push r12
    push r13
    mov rax, [rdi + PyDecimal.hash]
    cmp rax, -1
    jne .out
    mov rbx, rdi
    test byte [rdi + PyDecimal.mpd + Mpd.flags], MPD_SPECIAL
    jnz .special
    cmp qword [rdi + PyDecimal.mpd + Mpd.exp], 0
    jne .power
    cmp qword [rdi + PyDecimal.mpd + Mpd.len], 1
    jne .power
    ; One word, and no exponent: its value below 2**61 - 1
    mov rax, [rdi + PyDecimal.mpd + Mpd.data]
    mov rax, [rax]
    mov rcx, 0x1FFFFFFFFFFFFFFF
    xor edx, edx
    div rcx
    mov rax, rdx
    jmp .sign
.power:
    mov qword [rbp - DHS_STATUS], 0
    COPY_SETTINGS rbp - DHS_SETTINGS, dec_max_settings
    call mpd_qnew
    test rax, rax
    jz .memory
    mov r12, rax                ; 10 ** exponent, or its inverse
    call mpd_qnew
    test rax, rax
    jz .memory_power
    mov r13, rax
    mov rdi, rax
    mov rsi, [rbx + PyDecimal.mpd + Mpd.exp]
    mov rax, rsi
    neg rax
    cmovns rsi, rax
    lea rdx, [rbp - DHS_SETTINGS]
    lea rcx, [rbp - DHS_STATUS]
    call mpd_qsset_ssize
    lea rsi, [rel dec_c_ten]
    lea rax, [rel dec_c_tenth]
    cmp qword [rbx + PyDecimal.mpd + Mpd.exp], 0
    cmovl rsi, rax
    mov rdi, r12
    mov rdx, r13
    lea rcx, [rel dec_c_prime]
    lea r8, [rbp - DHS_SETTINGS]
    lea r9, [rbp - DHS_STATUS]
    call mpd_qpowmod
    mov rdi, r13
    lea rsi, [rbx + PyDecimal.mpd]
    lea rdx, [rbp - DHS_STATUS]
    call mpd_qcopy
    mov qword [r13 + Mpd.exp], 0
    and byte [r13 + Mpd.flags], ~MPD_NEG
    ; The product may be longer than any Decimal.
    add qword [rbp - DHS_SETTINGS + MpdCtx.prec], 21
    add qword [rbp - DHS_SETTINGS + MpdCtx.emax], 21
    sub qword [rbp - DHS_SETTINGS + MpdCtx.emin], 21
    mov rdi, r13
    mov rsi, r13
    mov rdx, r12
    lea rcx, [rbp - DHS_SETTINGS]
    lea r8, [rbp - DHS_STATUS]
    call mpd_qmul
    mov rdi, r13
    mov rsi, r13
    lea rdx, [rel dec_c_prime]
    lea rcx, [rbp - DHS_SETTINGS]
    lea r8, [rbp - DHS_STATUS]
    call mpd_qrem
    mov rdi, r13
    lea rsi, [rbp - DHS_STATUS]
    call mpd_qget_ssize
    mov rdi, r13
    mov r13, rax
    call mpd_del
    mov rdi, r12
    call mpd_del
    mov rax, r13
    test dword [rbp - DHS_STATUS], DC_MALLOC
    jnz .memory
.sign:
    test byte [rbx + PyDecimal.mpd + Mpd.flags], MPD_NEG
    jz .positive
    neg rax
.positive:
    cmp rax, -1
    jne .keep
    mov rax, -2
.keep:
    mov [rbx + PyDecimal.hash], rax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.special:
    test byte [rdi + PyDecimal.mpd + Mpd.flags], MPD_SNAN
    jnz .signaling
    test byte [rdi + PyDecimal.mpd + Mpd.flags], MPD_NAN
    jnz .identity
    mov eax, 314159
    jmp .sign
.identity:
    call object_hash            ; a NaN hashes by what it is, not what it says
    jmp .positive
.signaling:
    SET_EXC exc_TypeError_type, "Cannot hash a signaling NaN value"
    jmp .fail
.memory_power:
    mov rdi, r12
    call mpd_del
.memory:
    call dec_no_memory
.fail:
    mov rax, -1
    jmp .out
END_FUNC dec_hash

;; ############################################################################
;;                       TEXT
;; ############################################################################

;; dec_str(rdi = a Decimal) -> rax = str() of it
;; Fails: 0
DEF_FUNC_LOCAL dec_str, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dec_context
    mov rdi, rbx
    mov rsi, rax
    pop rbx
    leave
    jmp dec_text
END_FUNC dec_str

;; dec_repr(rdi = a Decimal) -> rax = "Decimal('...')"
;; Fails: 0
DRE_STR   equ 8
DRE_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL dec_repr, DRE_FRAME
    push rbx
    call dec_str
    ERR_NULL .out
    mov [rbp - DRE_STR], rax
    CSTRING rdi, "Decimal('%S')"
    lea rsi, [rbp - DRE_STR]
    call str_vformat            ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DRE_STR]
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dec_repr

;; dec_method_format(rdi = args: self, the format and an optional dict, rsi = nargs)
;;   -> rax = str
;; Fails: 0
;; The dict stands in for localeconv().
DFM_SPEC   equ MpdSpec_size
DFM_ARGS   equ MpdSpec_size + 8
DFM_NARGS  equ MpdSpec_size + 16
DFM_CTX    equ MpdSpec_size + 24
DFM_COPY   equ MpdSpec_size + 32 ; the format, when its fill is a NUL
DFM_SEP    equ MpdSpec_size + 40 ; three strs held while .sep, .dot and
DFM_DOT    equ MpdSpec_size + 48 ;   .grouping point into them
DFM_GROUP  equ MpdSpec_size + 56
DFM_STATUS equ MpdSpec_size + 64
DFM_FRAME  equ MpdSpec_size + 64 ; + 2 pushes = 128, 16-aligned
DEF_FUNC_LOCAL dec_method_format, DFM_FRAME
    push rbx
    push r12
    mov [rbp - DFM_ARGS], rdi
    mov [rbp - DFM_NARGS], rsi
    xor eax, eax
    mov [rbp - DFM_COPY], rax
    mov [rbp - DFM_DOT], rax
    mov [rbp - DFM_SEP], rax
    mov [rbp - DFM_GROUP], rax
    mov [rbp - DFM_STATUS], rax
    xor ebx, ebx                ; the answer
    call dec_context
    mov [rbp - DFM_CTX], rax
    mov rax, [rbp - DFM_ARGS]
    mov r12, [rax + ARG1]
    V_TEST_PTR r12, rax
    ja .not_str
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .not_str
    lea rsi, [r12 + PyStrObject.data]
    mov rdi, [r12 + PyStrObject.ob_size]
    test rdi, rdi
    jz .parse
    cmp byte [rsi], 0
    jne .parse
    inc rdi
    call ap_malloc
    mov [rbp - DFM_COPY], rax
    mov rcx, [r12 + PyStrObject.ob_size]
    inc rcx
    mov rdi, rax
    lea rsi, [r12 + PyStrObject.data]
    rep movsb
    mov rsi, [rbp - DFM_COPY]
    mov byte [rsi], '_'
.parse:
    lea rdi, [rbp - DFM_SPEC]
    mov rdx, [rbp - DFM_CTX]
    mov edx, [rdx + PyDecContext.capitals]
    call mpd_parse_fmt_str
    test eax, eax
    jz .fallback
    cmp qword [rbp - DFM_COPY], 0
    je .filled
    mov word [rbp - DFM_SPEC + MpdSpec.fill], 0xFF ; no UTF-8 text has it
.filled:
    cmp qword [rbp - DFM_NARGS], 3
    jae .override
    lea rdi, [rbp - DFM_SPEC + MpdSpec.dot]
    lea rsi, [rbp - DFM_DOT]
    call dec_locale_mark
    ERR_M1 .release
    lea rdi, [rbp - DFM_SPEC + MpdSpec.sep]
    lea rsi, [rbp - DFM_SEP]
    call dec_locale_mark
    ERR_M1 .release
    jmp .format
.override:
    mov rax, [rbp - DFM_ARGS]
    mov r12, [rax + ARG2]
    V_TEST_PTR r12, rax
    ja .not_dict
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .not_dict
    mov rdi, r12
    lea rsi, [rel dec_n_decimal_point]
    lea rdx, [rbp - DFM_DOT]
    lea rcx, [rbp - DFM_SPEC + MpdSpec.dot]
    call dec_override_mark
    ERR_M1 .release
    mov rdi, r12
    lea rsi, [rel dec_n_thousands_sep]
    lea rdx, [rbp - DFM_SEP]
    lea rcx, [rbp - DFM_SPEC + MpdSpec.sep]
    call dec_override_mark
    ERR_M1 .release
    mov rdi, r12
    lea rsi, [rel dec_n_grouping]
    lea rdx, [rbp - DFM_GROUP]
    lea rcx, [rbp - DFM_SPEC + MpdSpec.grouping]
    call dec_override_mark
    ERR_M1 .release
    lea rdi, [rbp - DFM_SPEC]
    call mpd_validate_lconv
    test eax, eax
    js .bad_override
.format:
    mov rdi, [rbp - DFM_ARGS]
    mov rdi, [rdi]
    add rdi, PyDecimal.mpd
    lea rsi, [rbp - DFM_SPEC]
    mov rdx, [rbp - DFM_CTX]
    add rdx, PyDecContext.ctx
    lea rcx, [rbp - DFM_STATUS]
    call mpd_qformat_spec
    test rax, rax
    jz .refused
    mov r12, rax
    mov rdi, rax
    call strlen wrt ..plt
    cmp qword [rbp - DFM_COPY], 0
    je .text
    lea rcx, [r12 - 1]
.fill:
    inc rcx
    cmp byte [rcx], 0
    je .text
    cmp byte [rcx], 0xFF
    jne .fill
    mov byte [rcx], 0
    jmp .fill
.text:
    mov rdi, r12
    mov rsi, rax
    call dec_take_text          ; err: 0 is the answer then
    mov rbx, rax
.release:
    mov rdi, [rbp - DFM_DOT]
    XDECREF_V rdi, rax
    mov rdi, [rbp - DFM_SEP]
    XDECREF_V rdi, rax
    mov rdi, [rbp - DFM_GROUP]
    XDECREF_V rdi, rax
    mov rdi, [rbp - DFM_COPY]
    test rdi, rdi
    jz .out
    call ap_free
.out:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.not_str:
    FAIL exc_TypeError_type, "format arg must be str", .release
.not_dict:
    FAIL exc_TypeError_type, "optional argument must be a dict", .release
.bad_override:
    FAIL exc_ValueError_type, "invalid override dict", .release
.refused:
    test dword [rbp - DFM_STATUS], DC_MALLOC
    jnz .memory
    FAIL exc_ValueError_type, "format specification exceeds internal limits of _decimal", .release
.memory:
    call dec_no_memory
    jmp .release
.fallback:
    mov rdi, [rbp - DFM_ARGS]
    mov rdi, [rdi]
    mov rsi, r12
    mov rdx, [rbp - DFM_CTX]
    call dec_format_python      ; err: 0 is the answer then
    mov rbx, rax
    jmp .release
END_FUNC dec_method_format

;; dec_locale_mark(rdi = where a char* the locale gave is, rsi = where to keep a
;;   str) -> rax = 0; one that is not ASCII is replaced by its UTF-8
;; Fails: -1
DLM_WIDE  equ 16
DLM_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dec_locale_mark, DLM_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rsi, [rdi]
    movzx eax, byte [rsi]
    test eax, eax
    jz .keep
    test eax, 0x80
    jnz .decode
    cmp byte [rsi + 1], 0
    je .keep
.decode:
    lea rdi, [rbp - DLM_WIDE]
    mov edx, 2
    call mbstowcs wrt ..plt
    cmp rax, 1
    jne .bad
    mov rdi, [rbx]
    call loc_str_from_cstr
    ERR_NULL .fail
    mov [r12], rax
    add rax, PyStrObject.data
    mov [rbx], rax
.keep:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.bad:
    SET_EXC exc_ValueError_type, "invalid decimal point or unsupported combination of LC_CTYPE and LC_NUMERIC"
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_locale_mark

;; dec_override_mark(rdi = a dict, rsi = a key, rdx = where to keep a str, rcx =
;;   where its text goes) -> rax = 0, with nothing changed if it is not there
;; Fails: -1
DOM_KEEP  equ 8
DOM_TEXT  equ 16
DOM_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dec_override_mark, DOM_FRAME
    push rbx
    push r12
    mov [rbp - DOM_KEEP], rdx
    mov [rbp - DOM_TEXT], rcx
    mov rbx, rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call dict_get               ; err: looked at below
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    test rbx, rbx
    jz .absent
    mov rax, [rbp - DOM_KEEP]
    mov [rax], rbx
    V_TEST_PTR rbx, rax
    ja .not_str
    mov rax, [rbx + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .not_str
    add rbx, PyStrObject.data
    mov rax, [rbp - DOM_TEXT]
    mov [rax], rbx
.done:
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
.absent:
    cmp qword [gs:ThreadState.current_exception], 0
    je .done
    jmp .fail
.not_str:
    SET_EXC exc_TypeError_type, "bad argument type for built-in operation"
.fail:
    mov rax, -1
    jmp .out
END_FUNC dec_override_mark

;; dec_format_python(rdi = a Decimal, rsi = a format, rdx = the Context)
;;   -> rax = str: what _pydecimal makes of a format libmpdec does not know
;; Fails: 0
DFP_SELF  equ 8
DFP_CTX   equ 16
DFP_FMT   equ 24
DFP_STR   equ 32
DFP_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dec_format_python, DFP_FRAME
    push rbx
    push r12
    mov [rbp - DFP_SELF], rdi
    mov [rbp - DFP_FMT], rsi
    mov [rbp - DFP_CTX], rdx
    lea rdi, [rel dec_n_pydecimal]
    call dec_import
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel dec_n_decimal_cls]
    call dec_getattr            ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    test rbx, rbx
    jz .fail
    mov rdi, [rbp - DFP_SELF]
    call dec_str
    mov [rbp - DFP_STR], rax
    ERR_NULL .drop_class
    mov rdi, rbx
    lea rsi, [rbp - DFP_STR]
    mov edx, 1
    call obj_call_n             ; err: 0 is the answer then
    mov r12, rax
    mov rdi, [rbp - DFP_STR]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    test rax, rax
    jz .out
    mov rdi, r12
    lea rsi, [rel dec_n_format]
    call dec_getattr            ; err: 0 is the answer then
    mov rdi, r12
    mov r12, rax
    call obj_decref
    test r12, r12
    jz .fail
    mov rdi, r12
    lea rsi, [rbp - DFP_FMT]    ; the format, then the context above it
    mov edx, 2
    call obj_call_n             ; err: 0 is the answer then
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rax, r12
    test rax, rax
    jnz .out
    ; Its ValueError is not worded for this module.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .fail
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_ValueError_type]
    call type_is_subtype
    test eax, eax
    jz .fail
    SET_EXC exc_ValueError_type, "invalid format string"
    jmp .fail
.drop_class:
    mov rdi, rbx
    call obj_decref
.fail:
    RET_NULL
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_format_python

;; dec_import(rdi = a module's name, a C string) -> rax = the module
;; Fails: 0
DEF_FUNC dec_import, 8          ; + 1 push = 16, 16-aligned
    push rbx
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call import_module          ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dec_import

;; ############################################################################
;;                       METHODS
;; ############################################################################

;; dec_bind(rdi = args, self included, rsi = nargs, rdx = a ClinicSpec, rcx =
;;   slots) -> rax = 0
;; Fails: -1
DEF_FUNC_BARE_LOCAL dec_bind
    add rdi, 8
    dec rsi
    jmp clinic_bind
END_FUNC dec_bind

;; dec_va_unary(rdi = args: self and an optional context, rsi = nargs, rdx = the
;;   function) -> rax = the result
;; Fails: 0
DVA_FN    equ 8
DVA_SLOT1 equ 16                ; out[1]
DVA_SLOT0 equ 24                ; out[0], the lowest address
DVA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dec_va_unary, DVA_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DVA_FN], rdx
    lea rdx, [rel dec_ctx_spec]
    lea rcx, [rbp - DVA_SLOT0]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DVA_SLOT0]
    call ctx_optional
    ERR_NULL .fail
    mov rdi, [rbp - DVA_FN]
    mov rsi, [rbx]
    mov rdx, rax
    pop rbx
    leave
    jmp dec_op1
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_va_unary

;; dec_va_binary(rdi = args: self, other and an optional context, rsi = nargs,
;;   rdx = the function) -> rax = the result
;; Fails: 0
DEF_FUNC_LOCAL dec_va_binary, DVA_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DVA_FN], rdx
    lea rdx, [rel dec_other_spec]
    lea rcx, [rbp - DVA_SLOT0]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DVA_SLOT1]
    call ctx_optional
    ERR_NULL .fail
    mov rdi, [rbp - DVA_FN]
    mov rsi, [rbx]
    mov rdx, [rbp - DVA_SLOT0]
    mov rcx, rax
    pop rbx
    leave
    jmp dec_op2_any
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_va_binary

;; dec_va_bool(as dec_va_unary) -> rax = a bool
;; Fails: 0
DEF_FUNC_LOCAL dec_va_bool, DVA_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DVA_FN], rdx
    lea rdx, [rel dec_ctx_spec]
    lea rcx, [rbp - DVA_SLOT0]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DVA_SLOT0]
    call ctx_optional
    ERR_NULL .fail
    mov rdi, [rbp - DVA_FN]
    mov rsi, [rbx]
    mov rdx, rax
    pop rbx
    leave
    jmp dec_bool_any
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_va_bool

;; dec_flag(rdi = args, rdx = f(a)) -> rax = a bool
DEF_FUNC_LOCAL dec_flag
    mov rdi, [rdi]
    add rdi, PyDecimal.mpd
    call rdx
    test eax, eax
    setnz al
    movzx eax, al
    RET_BOOL_RAX
    leave
    ret
END_FUNC dec_flag

%macro DEC_METHOD 3             ; %1 = name, %2 = function, %3 = worker
;; dec_method_<name>(rdi = args, rsi = nargs) -> rax = the worker's answer
;; Fails: 0
DEF_FUNC_BARE_LOCAL dec_method_%1
    lea rdx, [rel %2]
    jmp %3
END_FUNC dec_method_%1
%endmacro
DEC_METHOD exp, mpd_qexp, dec_va_unary
DEC_METHOD ln, mpd_qln, dec_va_unary
DEC_METHOD log10, mpd_qlog10, dec_va_unary
DEC_METHOD next_minus, mpd_qnext_minus, dec_va_unary
DEC_METHOD next_plus, mpd_qnext_plus, dec_va_unary
DEC_METHOD normalize, mpd_qreduce, dec_va_unary
DEC_METHOD sqrt, mpd_qsqrt, dec_va_unary
DEC_METHOD logb, mpd_qlogb, dec_va_unary
DEC_METHOD logical_invert, mpd_qinvert, dec_va_unary
DEC_METHOD compare, mpd_qcompare, dec_va_binary
DEC_METHOD compare_signal, mpd_qcompare_signal, dec_va_binary
DEC_METHOD max, mpd_qmax, dec_va_binary
DEC_METHOD max_mag, mpd_qmax_mag, dec_va_binary
DEC_METHOD min, mpd_qmin, dec_va_binary
DEC_METHOD min_mag, mpd_qmin_mag, dec_va_binary
DEC_METHOD next_toward, mpd_qnext_toward, dec_va_binary
DEC_METHOD rotate, mpd_qrotate, dec_va_binary
DEC_METHOD scaleb, mpd_qscaleb, dec_va_binary
DEC_METHOD shift, mpd_qshift, dec_va_binary
DEC_METHOD remainder_near, mpd_qrem_near, dec_va_binary
DEC_METHOD logical_and, mpd_qand, dec_va_binary
DEC_METHOD logical_or, mpd_qor, dec_va_binary
DEC_METHOD logical_xor, mpd_qxor, dec_va_binary
DEC_METHOD compare_total, mpd_compare_total, dec_va_binary
DEC_METHOD compare_total_mag, mpd_compare_total_mag, dec_va_binary
DEC_METHOD copy_sign, dec_copy_sign_op, dec_va_binary
DEC_METHOD is_finite, mpd_isfinite, dec_flag
DEC_METHOD is_infinite, mpd_isinfinite, dec_flag
DEC_METHOD is_nan, mpd_isnan, dec_flag
DEC_METHOD is_qnan, mpd_isqnan, dec_flag
DEC_METHOD is_snan, mpd_issnan, dec_flag
DEC_METHOD is_signed, mpd_issigned, dec_flag
DEC_METHOD is_zero, mpd_iszero, dec_flag
DEC_METHOD is_canonical, mpd_iscanonical, dec_flag
DEC_METHOD is_normal, mpd_isnormal, dec_va_bool
DEC_METHOD is_subnormal, mpd_issubnormal, dec_va_bool

;; dec_method_copy_abs(rdi = args) -> rax = its magnitude
;; Fails: 0
DEF_FUNC_BARE_LOCAL dec_method_copy_abs
    mov rdi, [rdi]
    lea rdx, [rel dec_copy_abs_op]
    jmp dec_nb_unary
END_FUNC dec_method_copy_abs

;; dec_method_copy_negate(rdi = args) -> rax = it with the other sign
;; Fails: 0
DEF_FUNC_BARE_LOCAL dec_method_copy_negate
    mov rdi, [rdi]
    lea rdx, [rel dec_copy_negate_op]
    jmp dec_nb_unary
END_FUNC dec_method_copy_negate

;; dec_method_same_quantum(rdi = args: self, other and an optional context, rsi =
;;   nargs) -> rax = a bool
;; Fails: 0
DEF_FUNC_LOCAL dec_method_same_quantum, DVA_FRAME
    push rbx
    mov rbx, rdi
    lea rdx, [rel dec_other_spec]
    lea rcx, [rbp - DVA_SLOT0]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DVA_SLOT1]
    call ctx_optional
    ERR_NULL .fail
    mov rdi, [rbx]
    mov rsi, [rbp - DVA_SLOT0]
    mov rdx, rax
    pop rbx
    leave
    jmp dec_same_quantum
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_method_same_quantum

;; dec_method_fma(rdi = args: self, other, third and an optional context, rsi =
;;   nargs) -> rax = self * other + third
;; Fails: 0
DMF_CTX   equ 8                 ; out[2]
DMF_THIRD equ 16                ; out[1]
DMF_OTHER equ 24                ; out[0]
DMF_SELF  equ 32                ; the operands' array starts here
DMF_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dec_method_fma, DMF_FRAME
    mov rax, [rdi]
    mov [rbp - DMF_SELF], rax
    lea rdx, [rel dec_fma_spec]
    lea rcx, [rbp - DMF_OTHER]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DMF_CTX]
    call ctx_optional
    ERR_NULL .fail
    lea rdi, [rel mpd_qfma]
    lea rsi, [rbp - DMF_SELF]
    mov rdx, rax
    call dec_op3_any            ; err: 0 is the answer then
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC dec_method_fma

;; dec_method_number_class(rdi = args: self and an optional context, rsi = nargs)
;;   -> rax = str
;; Fails: 0
DEF_FUNC_LOCAL dec_method_number_class, DVA_FRAME
    push rbx
    mov rbx, rdi
    lea rdx, [rel dec_ctx_spec]
    lea rcx, [rbp - DVA_SLOT0]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DVA_SLOT0]
    call ctx_optional
    ERR_NULL .fail
    mov rdi, [rbx]
    add rdi, PyDecimal.mpd
    lea rsi, [rax + PyDecContext.ctx]
    call mpd_class
    mov rdi, rax
    call str_from_cstr_heap
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC dec_method_number_class

;; dec_method_to_eng_string(rdi = args: self and an optional context, rsi = nargs)
;;   -> rax = str
;; Fails: 0
DEF_FUNC_LOCAL dec_method_to_eng_string, DVA_FRAME
    push rbx
    mov rbx, rdi
    lea rdx, [rel dec_ctx_spec]
    lea rcx, [rbp - DVA_SLOT0]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DVA_SLOT0]
    call ctx_optional
    ERR_NULL .fail
    mov rdi, [rbx]
    mov rsi, rax
    pop rbx
    leave
    jmp dec_eng_text
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_method_to_eng_string

;; dec_eng_text(rdi = a Decimal, rsi = the Context, for its capitals) -> rax =
;;   str, with an exponent that is a multiple of three
;; Fails: 0
DET_TEXT  equ 8
DET_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC dec_eng_text, DET_FRAME
    mov edx, [rsi + PyDecContext.capitals]
    lea rsi, [rdi + PyDecimal.mpd]
    lea rdi, [rbp - DET_TEXT]
    call mpd_to_eng_size
    mov rdi, [rbp - DET_TEXT]
    mov rsi, rax
    leave
    jmp dec_take_text
END_FUNC dec_eng_text

;; dec_rounding(rdi = a Value) -> rax = the RND_* it names
;; Fails: -1
DEF_FUNC dec_rounding, 8        ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    lea r12, [rel dec_rounding_names]
    xor eax, eax
.same:
    cmp rbx, [r12 + rax*8]
    je .out
    inc eax
    cmp eax, RND_COUNT
    jb .same
    V_TEST_PTR rbx, rax
    ja .bad
    mov rax, [rbx + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .bad
    xor r13d, r13d
.equal:
    mov rdi, [r12 + r13*8]
    mov rcx, [rbx + PyStrObject.ob_size]
    cmp rcx, [rdi + PyStrObject.ob_size]
    jne .next
    add rdi, PyStrObject.data
    lea rsi, [rbx + PyStrObject.data]
    repe cmpsb
    mov eax, r13d
    je .out
.next:
    inc r13d
    cmp r13d, RND_COUNT
    jb .equal
.bad:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel dec_bad_rounding]
    extern set_exception
    call set_exception
    mov rax, -1
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_rounding

;; dec_settings(rdi = 48 bytes for them, rsi = the Context, rdx = a rounding, or
;;   None or 0 for the context's) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL dec_settings, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    COPY_SETTINGS rdi, rsi + PyDecContext.ctx
    xor eax, eax
    test rdx, rdx
    jz .out
    IS_NONE rdx
    je .out
    mov rdi, rdx
    call dec_rounding
    ERR_M1 .out
    mov [rbx + MpdCtx.round], eax
    xor eax, eax
.out:
    pop rbx
    leave
    ret
END_FUNC dec_settings

;; dec_method_quantize(rdi = args: self, exp, and an optional rounding and context,
;;   rsi = nargs) -> rax = self with exp's exponent
;; Fails: 0
DMQ_CTX      equ 8              ; out[2]
DMQ_ROUND    equ 16             ; out[1]
DMQ_EXP      equ 24             ; out[0]
DMQ_STATUS   equ 32
DMQ_SETTINGS equ 32 + MpdCtx_size
DMQ_FRAME    equ 32 + MpdCtx_size ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL dec_method_quantize, DMQ_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov qword [rbp - DMQ_STATUS], 0
    cmp rsi, 2
    jne .bind
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .bind
    mov rax, [rdi + ARG1]
    mov [rbp - DMQ_EXP], rax
    call dec_context
    mov [rbp - DMQ_CTX], rax
    mov qword [rbp - DMQ_ROUND], 0
    jmp .have_context
.bind:
    lea rdx, [rel dec_quantize_spec]
    lea rcx, [rbp - DMQ_EXP]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DMQ_CTX]
    call ctx_optional
    ERR_NULL .fail
    mov [rbp - DMQ_CTX], rax
.have_context:
    lea rdi, [rbp - DMQ_SETTINGS]
    mov rsi, rax
    mov rdx, [rbp - DMQ_ROUND]
    call dec_settings
    ERR_M1 .fail
    mov rbx, [rbx]              ; the caller holds self
    mov rdi, [rbp - DMQ_EXP]
    mov rsi, [rbp - DMQ_CTX]
    call dec_operand_needed
    ERR_NULL .fail
    mov r12, rax
    call dec_alloc
    xchg rbx, rax
    lea rdi, [rbx + PyDecimal.mpd]
    lea rsi, [rax + PyDecimal.mpd]
    lea rdx, [r12 + PyDecimal.mpd]
    lea rcx, [rbp - DMQ_SETTINGS]
    lea r8, [rbp - DMQ_STATUS]
    call mpd_qquantize
    mov rdi, r12
    call obj_decref
    mov rdi, rbx
    mov rsi, [rbp - DMQ_CTX]
    mov edx, [rbp - DMQ_STATUS]
    pop r12
    pop rbx
    leave
    jmp dec_finish
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_method_quantize

;; dec_va_integral(rdi = args: self, and an optional rounding and context, rsi =
;;   nargs, rdx = the function) -> rax = self rounded to a whole number
;; Fails: 0
DVI_CTX      equ 8              ; out[1]
DVI_ROUND    equ 16             ; out[0]
DVI_STATUS   equ 24
DVI_FN       equ 32
DVI_SETTINGS equ 32 + MpdCtx_size
DVI_FRAME    equ 40 + MpdCtx_size ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL dec_va_integral, DVI_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DVI_FN], rdx
    mov qword [rbp - DVI_STATUS], 0
    lea rdx, [rel dec_integral_spec]
    lea rcx, [rbp - DVI_ROUND]
    call dec_bind
    ERR_M1 .fail
    mov rdi, [rbp - DVI_CTX]
    call ctx_optional
    ERR_NULL .fail
    mov [rbp - DVI_CTX], rax
    lea rdi, [rbp - DVI_SETTINGS]
    mov rsi, rax
    mov rdx, [rbp - DVI_ROUND]
    call dec_settings
    ERR_M1 .fail
    mov rbx, [rbx]
    call dec_alloc
    xchg rbx, rax
    lea rdi, [rbx + PyDecimal.mpd]
    lea rsi, [rax + PyDecimal.mpd]
    lea rdx, [rbp - DVI_SETTINGS]
    lea rcx, [rbp - DVI_STATUS]
    call [rbp - DVI_FN]
    mov rdi, rbx
    mov rsi, [rbp - DVI_CTX]
    mov edx, [rbp - DVI_STATUS]
    pop rbx
    leave
    jmp dec_finish
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dec_va_integral
DEC_METHOD to_integral, mpd_qround_to_int, dec_va_integral
DEC_METHOD to_integral_exact, mpd_qround_to_intx, dec_va_integral

;; dec_method_round(rdi = args: self and an optional number of digits, rsi = nargs)
;;   -> rax = an int, or a Decimal when digits are given
;; Fails: 0
DMR_CTX    equ 8
DMR_STATUS equ 16
DMR_WORD   equ 24
DMR_ONE    equ 24 + Mpd_size    ; 1 with the exponent wanted
DMR_FRAME  equ 32 + Mpd_size    ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL dec_method_round, DMR_FRAME
    push rbx
    push r12
    mov rbx, rdi
    cmp rsi, 2
    jae .digits
    mov rdi, [rdi]
    mov esi, RND_HALF_EVEN
    pop r12
    pop rbx
    leave
    jmp dec_int_rounded
.digits:
    call dec_context
    mov [rbp - DMR_CTX], rax
    mov rdi, [rbx + ARG1]
    call int_is_integer
    test eax, eax
    jz .not_int
    mov rdi, [rbx + ARG1]
    call dec_ssize              ; err: told by edx
    test edx, edx
    jnz .fail
    neg rax
    jno .have_exponent
    mov rax, MPD_SSIZE_MAX
.have_exponent:
    mov [rbp - DMR_ONE + Mpd.exp], rax
    mov qword [rbp - DMR_STATUS], 0
    mov qword [rbp - DMR_WORD], 1
    mov qword [rbp - DMR_ONE + Mpd.flags], MPD_STATIC | MPD_CONST_DATA
    mov qword [rbp - DMR_ONE + Mpd.digits], 1
    mov qword [rbp - DMR_ONE + Mpd.len], 1
    mov qword [rbp - DMR_ONE + Mpd.alloc], 1
    lea rax, [rbp - DMR_WORD]
    mov [rbp - DMR_ONE + Mpd.data], rax
    call dec_alloc
    mov r12, rax
    lea rdi, [rax + PyDecimal.mpd]
    mov rsi, [rbx]
    add rsi, PyDecimal.mpd
    lea rdx, [rbp - DMR_ONE]
    mov rcx, [rbp - DMR_CTX]
    add rcx, PyDecContext.ctx
    lea r8, [rbp - DMR_STATUS]
    call mpd_qquantize
    mov rdi, r12
    mov rsi, [rbp - DMR_CTX]
    mov edx, [rbp - DMR_STATUS]
    pop r12
    pop rbx
    leave
    jmp dec_finish
.not_int:
    SET_EXC exc_TypeError_type, "optional arg must be an integer"
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_method_round

%macro DEC_INT_METHOD 2         ; %1 = name, %2 = rounding
;; dec_method_<name>(rdi = args) -> rax = the int that rounding gives
;; Fails: 0
DEF_FUNC_BARE_LOCAL dec_method_%1
    mov rdi, [rdi]
    mov esi, %2
    jmp dec_int_rounded
END_FUNC dec_method_%1
%endmacro
DEC_INT_METHOD ceil, RND_CEILING
DEC_INT_METHOD floor, RND_FLOOR
DEC_INT_METHOD trunc, RND_DOWN
DEC_INT_METHOD int, RND_DOWN

;; dec_method_float(rdi = args) -> rax = float() of self
;; Fails: 0
DEF_FUNC_BARE_LOCAL dec_method_float
    mov rdi, [rdi]
    jmp dec_nb_float
END_FUNC dec_method_float

;; dec_method_complex(rdi = args) -> rax = complex() of self
;; Fails: 0
DEF_FUNC_LOCAL dec_method_complex, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rdi, [rdi]
    call dec_nb_float
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    call float_to_f64
    sub rsp, 16
    movsd [rsp], xmm0
    DECREF_V rbx, rax
    movsd xmm0, [rsp]
    add rsp, 16
    pxor xmm1, xmm1
    call complex_from_doubles
.out:
    pop rbx
    leave
    ret
END_FUNC dec_method_complex

;; dec_method_itself(rdi = args) -> rax = self
;; ABI: leaf
DEF_FUNC_BARE_LOCAL dec_method_itself
    mov rax, [rdi]
    INCREF rax
    ret
END_FUNC dec_method_itself

;; dec_get_real(rdi = a Decimal) -> rax = it
;; ABI: leaf
DEF_FUNC_BARE_LOCAL dec_get_real
    mov rax, rdi
    INCREF rax
    ret
END_FUNC dec_get_real

;; dec_small(rdi = a coefficient of one word) -> rax = it, a new Decimal
DEF_FUNC dec_small
    push rdi
    push rdi
    call dec_alloc
    pop rsi
    pop rsi
    mov rdi, rax
    xor edx, edx
    call dec_set_triple
    leave
    ret
END_FUNC dec_small

;; dec_get_imag(rdi = a Decimal) -> rax = Decimal(0)
DEF_FUNC_BARE_LOCAL dec_get_imag
    xor edi, edi
    jmp dec_small
END_FUNC dec_get_imag

;; dec_method_radix(rdi = args) -> rax = Decimal(10)
DEF_FUNC_BARE_LOCAL dec_method_radix
    mov edi, 10
    jmp dec_small
END_FUNC dec_method_radix

;; dec_method_adjusted(rdi = args) -> rax = the exponent of the first digit, an int
DEF_FUNC_LOCAL dec_method_adjusted
    mov rdi, [rdi]
    xor eax, eax
    test byte [rdi + PyDecimal.mpd + Mpd.flags], MPD_SPECIAL
    jnz .have
    add rdi, PyDecimal.mpd
    call mpd_adjexp
.have:
    mov rdi, rax
    leave
    jmp val_from_i64
END_FUNC dec_method_adjusted

;; dec_method_as_tuple(rdi = args) -> rax = DecimalTuple(sign, digits, exponent)
;; Fails: 0
DMT_EXP   equ 8                 ; the call's arguments, an upward array
DMT_DIG   equ 16
DMT_SIGN  equ 24
DMT_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dec_method_as_tuple, DMT_FRAME
    push rbx
    push r12
    mov rbx, [rdi]
    movzx edi, byte [rbx + PyDecimal.mpd + Mpd.flags]
    and edi, MPD_NEG
    call val_from_i64
    mov [rbp - DMT_SIGN], rax
    test byte [rbx + PyDecimal.mpd + Mpd.flags], MPD_INF
    jnz .infinity
    ; The digits, as text
    xor r12d, r12d
    cmp qword [rbx + PyDecimal.mpd + Mpd.len], 0
    je .digits                  ; a NaN with no payload
    lea rdi, [rbx + PyDecimal.mpd]
    call mpd_qncopy
    test rax, rax
    jz .memory
    mov r12, rax
    mov qword [rax + Mpd.exp], 0
    and byte [rax + Mpd.flags], MPD_STATIC | MPD_DATAFLAGS
    mov rdi, rax
    mov esi, 1
    call mpd_to_sci
    mov rdi, r12
    mov r12, rax
    call mpd_del
    test r12, r12
    jz .memory
    mov rdi, r12
    call strlen wrt ..plt
    mov rdi, rax
    jmp .tuple
.digits:
    xor edi, edi
.tuple:
    push rdi
    push rdi
    call tuple_new
    pop rcx
    pop rcx
    mov [rbp - DMT_DIG], rax
    mov rdx, [rax + PyTupleObject.ob_item]
.digit:
    test rcx, rcx
    jz .digits_done
    movzx eax, byte [r12 + rcx - 1]
    mov rsi, V_INT(-48)
    add rax, rsi
    mov [rdx + rcx*8 - 8], rax
    dec rcx
    jmp .digit
.digits_done:
    test r12, r12
    jz .exponent
    mov rdi, r12
    call [rel mpd_free]
.exponent:
    movzx eax, byte [rbx + PyDecimal.mpd + Mpd.flags]
    CSTRING rdi, "n"
    test eax, MPD_NAN
    jnz .letter
    CSTRING rdi, "N"
    test eax, MPD_SNAN
    jnz .letter
    mov rdi, [rbx + PyDecimal.mpd + Mpd.exp]
    call val_from_i64
    jmp .call
.infinity:
    mov edi, 1
    call tuple_new
    mov [rbp - DMT_DIG], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rax, V_INT(0)
    mov [rdx], rax
    CSTRING rdi, "F"
.letter:
    call str_from_cstr_heap
.call:
    mov [rbp - DMT_EXP], rax
    mov rdi, [rel dec_tuple_type]
    lea rsi, [rbp - DMT_SIGN]
    mov edx, 3
    call obj_call_n             ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DMT_DIG]
    call obj_decref
    mov rdi, [rbp - DMT_EXP]
    DECREF_V rdi, rax
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.memory:
    call dec_no_memory
    jmp .out
END_FUNC dec_method_as_tuple

;; dec_method_as_integer_ratio(rdi = args) -> rax = (numerator, denominator), in
;;   lowest terms
;; Fails: 0
DIR_EXP   equ 8
DIR_DEN   equ 16                ; the argument list of gcd(), upward
DIR_NUM   equ 24
DIR_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dec_method_as_integer_ratio, DIR_FRAME
    push rbx
    push r12
    mov rbx, [rdi]
    test byte [rbx + PyDecimal.mpd + Mpd.flags], MPD_SPECIAL
    jnz .special
    xor eax, eax
    mov [rbp - DIR_NUM], rax
    mov [rbp - DIR_DEN], rax
    lea rdi, [rbx + PyDecimal.mpd]
    call mpd_iszero
    xor ecx, ecx
    test eax, eax
    cmovz rcx, [rbx + PyDecimal.mpd + Mpd.exp]
    mov [rbp - DIR_EXP], rcx
    lea rdi, [rbx + PyDecimal.mpd]
    call mpd_qncopy
    test rax, rax
    jz .memory
    mov r12, rax
    mov qword [rax + Mpd.exp], 0
    mov rdi, rax
    call dec_mpd_to_int         ; err: looked at once its copy is freed
    mov [rbp - DIR_NUM], rax
    mov rdi, r12
    call mpd_del
    cmp qword [rbp - DIR_NUM], 0
    je .fail
    mov rsi, [rbp - DIR_EXP]
    test rsi, rsi
    js .fraction
    mov rdi, [rbp - DIR_NUM]
    call int_times_power
    mov [rbp - DIR_NUM], rax
    ERR_NULL .fail
    mov rax, V_INT(1)
    mov [rbp - DIR_DEN], rax
    jmp .pair
.fraction:
    mov rdi, rsi
    neg rdi
    call int_ten_power
    mov [rbp - DIR_DEN], rax
    ERR_NULL .fail
    lea rdi, [rbp - DIR_NUM]
    mov esi, 2
    call math_gcd
    ERR_NULL .fail
    mov r12, rax
    mov rdi, [rbp - DIR_NUM]
    mov rsi, rax
    call int_floordiv           ; err: it divides evenly
    xchg rax, [rbp - DIR_NUM]
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - DIR_DEN]
    mov rsi, r12
    call int_floordiv           ; err: it divides evenly
    xchg rax, [rbp - DIR_DEN]
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rdi, r12
    DECREF_V rdi, rcx
.pair:
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - DIR_NUM]
    mov [rcx], rdx
    mov rdx, [rbp - DIR_DEN]
    mov [rcx + 8], rdx
    jmp .out
.special:
    test byte [rbx + PyDecimal.mpd + Mpd.flags], MPD_INF
    jnz .infinity
    SET_EXC exc_ValueError_type, "cannot convert NaN to integer ratio"
    RET_NULL
    jmp .out
.infinity:
    SET_EXC exc_OverflowError_type, "cannot convert Infinity to integer ratio"
    RET_NULL
    jmp .out
.memory:
    call dec_no_memory
.fail:
    mov rdi, [rbp - DIR_NUM]
    XDECREF_V rdi, rax
    mov rdi, [rbp - DIR_DEN]
    XDECREF_V rdi, rax
    RET_NULL
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_method_as_integer_ratio

;; dec_method_reduce(rdi = args) -> rax = (type, (str,))
;; Fails: 0
DEF_FUNC_LOCAL dec_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    mov rdi, rbx
    call dec_str
    ERR_NULL .out
    mov r12, rax
    mov edi, 1
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], r12
    mov r12, rax
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbx + PyObject.ob_type]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
    mov [rcx + 8], r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_method_reduce

;; dec_method_sizeof(rdi = args) -> rax = the bytes it takes, an int
DEF_FUNC_LOCAL dec_method_sizeof
    mov rdx, [rdi]
    mov rax, [rdx + PyObject.ob_type]
    mov rdi, [rax + PyTypeObject.tp_basicsize]
    test byte [rdx + PyDecimal.mpd + Mpd.flags], MPD_DATAFLAGS
    jnz .have
    mov rax, [rdx + PyDecimal.mpd + Mpd.alloc]
    lea rdi, [rdi + rax*8]
.have:
    leave
    jmp val_from_i64
END_FUNC dec_method_sizeof

;; dec_c_from_float(rdi = args: the class and a number) -> rax = a Decimal of
;;   that class
;; Fails: 0
DCF_ARG   equ 8
DCF_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL dec_c_from_float, DCF_FRAME
    push rbx
    mov rbx, rdi
    call dec_context
    lea rdi, [rel decimal_type]
    mov rsi, [rbx + ARG1]
    mov rdx, rax
    call dec_from_float_exact
    ERR_NULL .out
    mov rdi, [rbx]
    CMP_SYM rdi, decimal_type
    je .out
    mov [rbp - DCF_ARG], rax
    lea rsi, [rbp - DCF_ARG]
    mov edx, 1
    call obj_call_n             ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DCF_ARG]
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dec_c_from_float

;; ############################################################################
;;                       THE TYPE
;; ############################################################################

;; dec_construct(rdi = Decimal or a subclass, rsi = args, rdx = nargs)
;;   -> rax = a Decimal of that type
;; Fails: 0
DCN_TYPE  equ 8
DCN_CTX   equ 16                ; out[1]
DCN_VALUE equ 24                ; out[0], the lowest address
DCN_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dec_construct, DCN_FRAME
    mov [rbp - DCN_TYPE], rdi
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel dec_new_spec]
    lea rcx, [rbp - DCN_VALUE]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - DCN_CTX]
    call ctx_optional
    ERR_NULL .fail
    mov rdi, [rbp - DCN_TYPE]
    mov rsi, [rbp - DCN_VALUE]
    mov rdx, rax
    leave
    jmp dec_from_any
.fail:
    RET_NULL
    leave
    ret
END_FUNC dec_construct

;; dec_new(rdi = args, the class first, rsi = nargs) -> rax = Decimal.__new__()'s
;;   answer
;; Fails: 0
DEF_FUNC_LOCAL dec_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel decimal_type]
    call new_check_class
    ERR_NULL .out
    mov rdi, rax
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call dec_construct          ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_new

;; dec_init_type() -> nothing; fills in the type's dict
DEF_FUNC dec_init_type
    push rbx
    push r12
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel dec_new]
    call add_new_staticmethod
    xor r12d, r12d
.method:
    lea rax, [rel dec_methods]
    mov rdi, rbx
    mov rsi, [rax + r12]
    mov rdx, [rax + r12 + 8]
    mov rcx, [rax + r12 + 16]
    mov r8, [rax + r12 + 24]
    call add_method_to_dict_checked
    add r12d, 32
    cmp r12d, dec_methods_end - dec_methods
    jb .method
    ADD_CLASSMETHOD_N dec_n_from_float, dec_c_from_float, 2, 2
    DEC_GETSET dec_n_real, dec_get_real
    DEC_GETSET dec_n_imag, dec_get_imag
    xor r12d, r12d
.dunder:
    lea rax, [rel dec_dunders]
    mov rdi, rbx
    mov rsi, [rax + r12]
    mov rdx, [rax + r12 + 8]
    mov rcx, [rax + r12 + 16]
    mov r8, [rax + r12 + 24]
    call add_method_to_dict_checked
    add r12d, 32
    cmp r12d, dec_dunders_end - dec_dunders
    jb .dunder
    CSTRING rdi, "__module__"
    CSTRING rsi, "decimal"
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel decimal_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop r12
    pop rbx
    leave
    ret
END_FUNC dec_init_type

section .rodata
CLINIC_SPEC dec_ctx_spec, "", 0, 0, 1, 1, "context"
CLINIC_SPEC dec_other_spec, "", 0, 1, 2, 2, "other", "context"
CLINIC_SPEC dec_fma_spec, "", 0, 2, 3, 3, "other", "third", "context"
CLINIC_SPEC dec_quantize_spec, "", 0, 1, 3, 3, "exp", "rounding", "context"
CLINIC_SPEC dec_integral_spec, "", 0, 0, 2, 2, "rounding", "context"
CLINIC_SPEC dec_new_spec, "", 0, 0, 2, 2, "value", "context"

align 16
dec_sign_bit:   dq 0x8000000000000000, 0
dec_float_tens:
    dq 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11
    dq 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
;; For each PY_*, a bit for less, equal and greater
dec_compare_masks: db 1, 3, 2, 5, 4, 6

;; name, function, least arguments, most
align 8
dec_methods:
    dq dec_s_exp, dec_method_exp, 1, BUILTIN_MAX_KW(2)
    dq dec_s_ln, dec_method_ln, 1, BUILTIN_MAX_KW(2)
    dq dec_s_log10, dec_method_log10, 1, BUILTIN_MAX_KW(2)
    dq dec_s_next_minus, dec_method_next_minus, 1, BUILTIN_MAX_KW(2)
    dq dec_s_next_plus, dec_method_next_plus, 1, BUILTIN_MAX_KW(2)
    dq dec_s_normalize, dec_method_normalize, 1, BUILTIN_MAX_KW(2)
    dq dec_s_sqrt, dec_method_sqrt, 1, BUILTIN_MAX_KW(2)
    dq dec_s_logb, dec_method_logb, 1, BUILTIN_MAX_KW(2)
    dq dec_s_logical_invert, dec_method_logical_invert, 1, BUILTIN_MAX_KW(2)
    dq dec_s_number_class, dec_method_number_class, 1, BUILTIN_MAX_KW(2)
    dq dec_s_to_eng_string, dec_method_to_eng_string, 1, BUILTIN_MAX_KW(2)
    dq dec_s_is_normal, dec_method_is_normal, 1, BUILTIN_MAX_KW(2)
    dq dec_s_is_subnormal, dec_method_is_subnormal, 1, BUILTIN_MAX_KW(2)
    dq dec_s_compare, dec_method_compare, 1, BUILTIN_MAX_KW(3)
    dq dec_s_compare_signal, dec_method_compare_signal, 1, BUILTIN_MAX_KW(3)
    dq dec_s_max, dec_method_max, 1, BUILTIN_MAX_KW(3)
    dq dec_s_max_mag, dec_method_max_mag, 1, BUILTIN_MAX_KW(3)
    dq dec_s_min, dec_method_min, 1, BUILTIN_MAX_KW(3)
    dq dec_s_min_mag, dec_method_min_mag, 1, BUILTIN_MAX_KW(3)
    dq dec_s_next_toward, dec_method_next_toward, 1, BUILTIN_MAX_KW(3)
    dq dec_s_rotate, dec_method_rotate, 1, BUILTIN_MAX_KW(3)
    dq dec_s_scaleb, dec_method_scaleb, 1, BUILTIN_MAX_KW(3)
    dq dec_s_shift, dec_method_shift, 1, BUILTIN_MAX_KW(3)
    dq dec_s_remainder_near, dec_method_remainder_near, 1, BUILTIN_MAX_KW(3)
    dq dec_s_logical_and, dec_method_logical_and, 1, BUILTIN_MAX_KW(3)
    dq dec_s_logical_or, dec_method_logical_or, 1, BUILTIN_MAX_KW(3)
    dq dec_s_logical_xor, dec_method_logical_xor, 1, BUILTIN_MAX_KW(3)
    dq dec_s_compare_total, dec_method_compare_total, 1, BUILTIN_MAX_KW(3)
    dq dec_s_compare_total_mag, dec_method_compare_total_mag, 1, BUILTIN_MAX_KW(3)
    dq dec_s_copy_sign, dec_method_copy_sign, 1, BUILTIN_MAX_KW(3)
    dq dec_s_same_quantum, dec_method_same_quantum, 1, BUILTIN_MAX_KW(3)
    dq dec_s_quantize, dec_method_quantize, 1, BUILTIN_MAX_KW(4)
    dq dec_s_fma, dec_method_fma, 1, BUILTIN_MAX_KW(4)
    dq dec_s_to_integral, dec_method_to_integral, 1, BUILTIN_MAX_KW(3)
    dq dec_s_to_integral_exact, dec_method_to_integral_exact, 1, BUILTIN_MAX_KW(3)
    dq dec_s_to_integral_value, dec_method_to_integral, 1, BUILTIN_MAX_KW(3)
    dq dec_s_is_finite, dec_method_is_finite, 1, 1
    dq dec_s_is_infinite, dec_method_is_infinite, 1, 1
    dq dec_s_is_nan, dec_method_is_nan, 1, 1
    dq dec_s_is_qnan, dec_method_is_qnan, 1, 1
    dq dec_s_is_snan, dec_method_is_snan, 1, 1
    dq dec_s_is_signed, dec_method_is_signed, 1, 1
    dq dec_s_is_zero, dec_method_is_zero, 1, 1
    dq dec_s_is_canonical, dec_method_is_canonical, 1, 1
    dq dec_s_adjusted, dec_method_adjusted, 1, 1
    dq dec_s_radix, dec_method_radix, 1, 1
    dq dec_s_copy_abs, dec_method_copy_abs, 1, 1
    dq dec_s_copy_negate, dec_method_copy_negate, 1, 1
    dq dec_s_as_tuple, dec_method_as_tuple, 1, 1
    dq dec_s_as_integer_ratio, dec_method_as_integer_ratio, 1, 1
    dq dec_s_canonical, dec_method_itself, 1, 1
    dq dec_s_conjugate, dec_method_itself, 1, 1
dec_methods_end:
dec_dunders:
    dq mn___repr__, decimal_method_repr, 1, 1
    dq mn___str__, decimal_method_str, 1, 1
    dq mn___hash__, decimal_method_hash, 1, 1
    dq mn___lt__, decimal_method_lt, 2, 2
    dq mn___le__, decimal_method_le, 2, 2
    dq mn___eq__, decimal_method_eq, 2, 2
    dq mn___ne__, decimal_method_ne, 2, 2
    dq mn___gt__, decimal_method_gt, 2, 2
    dq mn___ge__, decimal_method_ge, 2, 2
    dq mn___add__, decimal_method_add, 2, 2
    dq mn___radd__, decimal_method_radd, 2, 2
    dq mn___sub__, decimal_method_sub, 2, 2
    dq mn___rsub__, decimal_method_rsub, 2, 2
    dq mn___mul__, decimal_method_mul, 2, 2
    dq mn___rmul__, decimal_method_rmul, 2, 2
    dq mn___mod__, decimal_method_mod, 2, 2
    dq mn___rmod__, decimal_method_rmod, 2, 2
    dq mn___truediv__, decimal_method_truediv, 2, 2
    dq mn___rtruediv__, decimal_method_rtruediv, 2, 2
    dq mn___floordiv__, decimal_method_floordiv, 2, 2
    dq mn___rfloordiv__, decimal_method_rfloordiv, 2, 2
    dq mn___divmod__, decimal_method_divmod, 2, 2
    dq mn___rdivmod__, decimal_method_rdivmod, 2, 2
    dq mn___neg__, decimal_method_neg, 1, 1
    dq mn___pos__, decimal_method_pos, 1, 1
    dq mn___abs__, decimal_method_abs, 1, 1
    dq mn___bool__, decimal_method_bool, 1, 1
    dq mn___pow__, decimal_method_pow, 2, 3
    dq mn___rpow__, decimal_method_rpow, 2, 3
    dq mn___getattribute__, object_method_getattribute, 2, 2
    dq mn___int__, dec_method_int, 1, 1
    dq mn___float__, dec_method_float, 1, 1
    dq mn___complex__, dec_method_complex, 1, 1
    dq mn___format__, dec_method_format, 2, 3
    dq mn___round__, dec_method_round, 1, 2
    dq mn___ceil__, dec_method_ceil, 1, 1
    dq mn___floor__, dec_method_floor, 1, 1
    dq mn___trunc__, dec_method_trunc, 1, 1
    dq dec_d_copy, dec_method_itself, 1, 1
    dq dec_d_deepcopy, dec_method_itself, 2, 2
    dq mn___reduce__, dec_method_reduce, 1, 1
    dq dec_d_sizeof, dec_method_sizeof, 1, 1
dec_dunders_end:

;; mpd_t constants for the hash: 2**61 - 1, ten, and ten's inverse modulo that
align 8
dec_c_prime: dq MPD_STATIC | MPD_CONST_DATA, 0, 19, 1, 1, dec_w_prime
dec_c_ten:   dq MPD_STATIC | MPD_CONST_DATA, 0, 2, 1, 1, dec_w_ten
dec_c_tenth: dq MPD_STATIC | MPD_CONST_DATA, 0, 19, 1, 1, dec_w_tenth
dec_w_prime: dq 2305843009213693951
dec_w_ten:   dq 10
dec_w_tenth: dq 2075258708292324556

dec_s_adjusted: db "adjusted", 0
dec_s_as_integer_ratio: db "as_integer_ratio", 0
dec_s_as_tuple: db "as_tuple", 0
dec_s_canonical: db "canonical", 0
dec_s_compare: db "compare", 0
dec_s_compare_signal: db "compare_signal", 0
dec_s_compare_total: db "compare_total", 0
dec_s_compare_total_mag: db "compare_total_mag", 0
dec_s_conjugate: db "conjugate", 0
dec_s_copy_abs: db "copy_abs", 0
dec_s_copy_negate: db "copy_negate", 0
dec_s_copy_sign: db "copy_sign", 0
dec_s_exp: db "exp", 0
dec_s_fma: db "fma", 0
dec_s_is_canonical: db "is_canonical", 0
dec_s_is_finite: db "is_finite", 0
dec_s_is_infinite: db "is_infinite", 0
dec_s_is_nan: db "is_nan", 0
dec_s_is_normal: db "is_normal", 0
dec_s_is_qnan: db "is_qnan", 0
dec_s_is_signed: db "is_signed", 0
dec_s_is_snan: db "is_snan", 0
dec_s_is_subnormal: db "is_subnormal", 0
dec_s_is_zero: db "is_zero", 0
dec_s_ln: db "ln", 0
dec_s_log10: db "log10", 0
dec_s_logb: db "logb", 0
dec_s_logical_and: db "logical_and", 0
dec_s_logical_invert: db "logical_invert", 0
dec_s_logical_or: db "logical_or", 0
dec_s_logical_xor: db "logical_xor", 0
dec_s_max: db "max", 0
dec_s_max_mag: db "max_mag", 0
dec_s_min: db "min", 0
dec_s_min_mag: db "min_mag", 0
dec_s_next_minus: db "next_minus", 0
dec_s_next_plus: db "next_plus", 0
dec_s_next_toward: db "next_toward", 0
dec_s_normalize: db "normalize", 0
dec_s_number_class: db "number_class", 0
dec_s_quantize: db "quantize", 0
dec_s_radix: db "radix", 0
dec_s_remainder_near: db "remainder_near", 0
dec_s_rotate: db "rotate", 0
dec_s_same_quantum: db "same_quantum", 0
dec_s_scaleb: db "scaleb", 0
dec_s_shift: db "shift", 0
dec_s_sqrt: db "sqrt", 0
dec_s_to_eng_string: db "to_eng_string", 0
dec_s_to_integral: db "to_integral", 0
dec_s_to_integral_exact: db "to_integral_exact", 0
dec_s_to_integral_value: db "to_integral_value", 0

dec_d_copy: db "__copy__", 0
dec_d_deepcopy: db "__deepcopy__", 0
dec_d_sizeof: db "__sizeof__", 0
dec_n_from_float:     db "from_float", 0
dec_n_real:           db "real", 0
dec_n_imag:           db "imag", 0
dec_n_numerator:      db "numerator", 0
dec_n_denominator:    db "denominator", 0
dec_n_decimal_point:  db "decimal_point", 0
dec_n_thousands_sep:  db "thousands_sep", 0
dec_n_grouping:       db "grouping", 0
dec_n_pydecimal:      db "_pydecimal", 0
dec_n_decimal_cls:    db "Decimal", 0
dec_n_format:         db "__format__", 0
dec_tp_name:          db "decimal.Decimal", 0
dec_bad_rounding:
    db "valid values for rounding are:", 10
    db "  [ROUND_CEILING, ROUND_FLOOR, ROUND_UP, ROUND_DOWN,", 10
    db "   ROUND_HALF_UP, ROUND_HALF_DOWN, ROUND_HALF_EVEN,", 10
    db "   ROUND_05UP]", 0

section .data
align 8
dec_numbers:
istruc PyNumberMethods
    at PyNumberMethods.nb_add,          dq dec_nb_add
    at PyNumberMethods.nb_subtract,     dq dec_nb_subtract
    at PyNumberMethods.nb_multiply,     dq dec_nb_multiply
    at PyNumberMethods.nb_remainder,    dq dec_nb_remainder
    at PyNumberMethods.nb_divmod,       dq dec_nb_divmod
    at PyNumberMethods.nb_power,        dq dec_nb_power
    at PyNumberMethods.nb_negative,     dq dec_nb_negative
    at PyNumberMethods.nb_positive,     dq dec_nb_positive
    at PyNumberMethods.nb_absolute,     dq dec_nb_absolute
    at PyNumberMethods.nb_bool,         dq dec_nb_bool
    at PyNumberMethods.nb_int,          dq dec_nb_int
    at PyNumberMethods.nb_float,        dq dec_nb_float
    at PyNumberMethods.nb_floor_divide, dq dec_nb_floor_divide
    at PyNumberMethods.nb_true_divide,  dq dec_nb_true_divide
iend

TYPE_BEGIN decimal_type, dec_tp_name, PyDecimal_size
TYPE_SLOT tp_dealloc, dec_dealloc
TYPE_SLOT tp_repr, dec_repr
TYPE_SLOT tp_str, dec_str
TYPE_SLOT tp_hash, dec_hash
TYPE_SLOT tp_setattr, instance_setattr
TYPE_SLOT tp_richcompare, dec_richcompare
TYPE_SLOT tp_new, dec_construct
TYPE_SLOT tp_as_number, dec_numbers
TYPE_SLOT tp_flags, TYPE_FLAG_BASETYPE | TYPE_FLAG_OWN_FORMAT | TYPE_FLAG_MRO_HAS_DATA_DESCR
TYPE_SLOT tp_traverse, dec_traverse
TYPE_SLOT tp_clear, dec_clear
TYPE_END

section .bss
alignb 8
global dec_rational
dec_rational:       resq 1      ; numbers.Rational
global dec_tuple_type
dec_tuple_type:     resq 1      ; DecimalTuple
global dec_rounding_names
dec_rounding_names: resq RND_COUNT      ; by RND_*, interned
