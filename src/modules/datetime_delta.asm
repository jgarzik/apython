; datetime_delta.asm - datetime.timedelta: days, seconds and microseconds,
; kept normalized.
;
; Arithmetic that can leave 64 bits goes through a Python int of microseconds.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"
%include "clinic.inc"
%include "datetime.inc"

extern bool_false
extern bool_true
extern add_new_staticmethod
extern builtin_sub_alloc
extern clinic_bind
extern core_publish
extern core_publish_str
extern dict_add_member
extern dict_new
extern dt_call_method
extern exc_ValueError_type
extern tuple_type
extern dt_compared
extern dt_is_int
extern dt_put_cstr
extern dt_put_digits
extern dt_put_int
extern dt_put2
extern dt_type_is
extern dunder_operand_any
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_format
extern float_from_f64
extern float_int
extern float_method_as_integer_ratio
extern float_to_f64
extern float_type
extern gc_dealloc
extern gc_visit_subclass
extern instance_setattr
extern int_add
extern int_compare
extern int_fits_i64
extern int_floordiv
extern int_mod
extern int_mul
extern int_neg
extern int_to_i64
extern int_true_divide
extern int_type
extern mn___add__
extern mn___radd__
extern mn___sub__
extern mn___rsub__
extern mn___mul__
extern mn___rmul__
extern mn___mod__
extern mn___rmod__
extern mn___divmod__
extern mn___rdivmod__
extern mn___floordiv__
extern mn___rfloordiv__
extern mn___truediv__
extern mn___rtruediv__
extern mn___neg__
extern mn___pos__
extern mn___abs__
extern mn___bool__
extern new_check_class
extern obj_decref
extern obj_hash
extern str_new
extern str_vformat
extern tuple_new
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern val_from_i64

section .text

;; ############################################################################
;;                       BUILDING ONE
;; ############################################################################

;; delta_make(rdi = type, rsi = days, rdx = seconds, rcx = microseconds)
;;   -> rax = a new timedelta of that type, normalized
;; Fails: 0
DMA_SECS  equ 8
DMA_US    equ 16
DMA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC delta_make, DMA_FRAME
    push rbx
    mov rbx, rsi
    mov rsi, rdx
    cmp rcx, 1000000
    jb .us_ok
    mov rax, rcx
    cqo
    mov r8d, 1000000
    idiv r8
    test rdx, rdx
    jns .us_floor
    add rdx, r8
    dec rax
.us_floor:
    add rsi, rax
    mov rcx, rdx
.us_ok:
    cmp rsi, DT_DAY_SECONDS
    jb .secs_ok
    mov rax, rsi
    cqo
    mov r8d, DT_DAY_SECONDS
    idiv r8
    test rdx, rdx
    jns .secs_floor
    add rdx, r8
    dec rax
.secs_floor:
    add rbx, rax
    mov rsi, rdx
.secs_ok:
    lea rax, [rbx + DT_MAX_DELTA]
    cmp rax, 2 * DT_MAX_DELTA
    ja .range
    mov [rbp - DMA_SECS], rsi
    mov [rbp - DMA_US], rcx
    call builtin_sub_alloc
    mov rcx, [rbp - DMA_SECS]
    mov rdx, [rbp - DMA_US]
    mov [rax + PyDelta.days], rbx
    mov [rax + PyDelta.seconds], rcx
    mov [rax + PyDelta.microseconds], rdx
.out:
    pop rbx
    leave
    ret
.range:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "days=%d; must have magnitude <= %d"
    mov rdx, rbx
    mov ecx, DT_MAX_DELTA
    call exc_format
    RET_NULL
    jmp .out
END_FUNC delta_make

;; delta_to_us(rdi = a timedelta) -> rax = it in microseconds, an int, owned
DTU_TMP   equ 8
DTU_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL delta_to_us, DTU_FRAME
    push rbx
    mov rbx, rdi
    imul rax, [rdi + PyDelta.days], DT_DAY_SECONDS
    add rax, [rdi + PyDelta.seconds]
    imul rdi, rax, 1000000
    jo .big
    add rdi, [rbx + PyDelta.microseconds]
    jo .big
    call val_from_i64
    pop rbx
    leave
    ret
.big:
    mov rdi, rax
    call val_from_i64
    mov [rbp - DTU_TMP], rax
    mov rdi, rax
    mov rsi, V_INT(1000000)
    call int_mul                ; err: two ints always multiply
    mov rdi, [rbp - DTU_TMP]
    mov [rbp - DTU_TMP], rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - DTU_TMP]
    DT_INT rsi, [rbx + PyDelta.microseconds]
    call int_add                ; err: and always add
    mov rbx, rax
    mov rdi, [rbp - DTU_TMP]
    DECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC delta_to_us

;; delta_from_us(rdi = an int of microseconds, borrowed, rsi = type) -> rax =
;;   a timedelta of it
;; Fails: 0
DFU_TYPE  equ 8
DFU_VAL   equ 16
DFU_REST  equ 24
DFU_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL delta_from_us, DFU_FRAME
    push rbx
    mov [rbp - DFU_VAL], rdi
    mov [rbp - DFU_TYPE], rsi
    call int_fits_i64
    test eax, eax
    jz .big
    mov rdi, [rbp - DFU_VAL]
    call int_to_i64
    mov rcx, rax
    xor edx, edx
.make:
    xor esi, esi
    mov rdi, [rbp - DFU_TYPE]
    call delta_make             ; err: 0 is the answer then
.out:
    pop rbx
    leave
    ret
.big:
    mov rdi, [rbp - DFU_VAL]
    mov rsi, V_INT(1000000)
    call int_mod                ; err: an int and a nonzero int
    mov rdi, rax
    call int_to_i64
    mov [rbp - DFU_REST], rax
    mov rdi, [rbp - DFU_VAL]
    mov rsi, V_INT(1000000)
    call int_floordiv           ; err: as above
    mov rbx, rax
    mov rdi, rax
    call int_fits_i64
    mov [rbp - DFU_VAL], rax
    mov rdi, rbx
    call int_to_i64
    mov rdi, rbx
    mov rbx, rax
    DECREF_V rdi, rcx
    cmp dword [rbp - DFU_VAL], 0
    je .overflow
    ; The days have to be a C int before they are looked at.
    mov rax, rbx
    cqo
    mov ecx, DT_DAY_SECONDS
    idiv rcx
    movsxd rcx, eax
    cmp rcx, rax
    jne .overflow
    mov rdx, rbx
    mov rcx, [rbp - DFU_REST]
    jmp .make
.overflow:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C int"
    RET_NULL
    jmp .out
END_FUNC delta_from_us

;; delta_is_int(rdi = Value) -> eax = 1 for an int or a subclass's instance
DEF_FUNC_BARE_LOCAL delta_is_int
    V_IS_INT rdi, rax
    jb .object
    mov eax, 1
    ret
.object:
    lea rsi, [rel int_type]
    jmp dt_type_is
END_FUNC delta_is_int

;; delta_is_float(rdi = Value) -> eax = 1 for a float or a subclass's instance
DEF_FUNC_BARE_LOCAL delta_is_float
    V_IS_FLOAT rdi, rax
    jae .object
    mov eax, 1
    ret
.object:
    lea rsi, [rel float_type]
    jmp dt_type_is
END_FUNC delta_is_float

;; delta_construct(rdi = type, rsi = arguments, rdx = how many) -> rax = a
;;   timedelta
;; Fails: 0
;; Every argument is turned into microseconds; what a float leaves below one
;; is added up apart and rounded, ties to even, once at the end.
DCO_TYPE  equ 8
DCO_SUM   equ 16                ; an int, owned
DCO_LEFT  equ 24                ; a double
DCO_FRAC  equ 32                ; a double
DCO_TMP   equ 40
DCO_SLOTS equ 96                ; days, seconds, microseconds, milliseconds,
                                ; minutes, hours, weeks
DCO_FRAME equ 96                ; + 2 pushes = 112, 16-aligned
DEF_FUNC_LOCAL delta_construct, DCO_FRAME
    push rbx
    push r12
    mov [rbp - DCO_TYPE], rdi
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel delta_spec]
    lea rcx, [rbp - DCO_SLOTS]
    call clinic_bind
    ERR_M1 .none
    mov rax, V_INT(0)
    mov [rbp - DCO_SUM], rax
    mov qword [rbp - DCO_LEFT], 0
    lea r12, [rel delta_parts]
.part:
    mov rax, [r12]
    mov rbx, [rbp - DCO_SLOTS + rax*8]
    test rbx, rbx
    jz .next
    mov rdi, rbx
    call delta_is_int
    test eax, eax
    jz .not_int
    mov rdi, rbx
    call .accumulate
    jmp .next
.not_int:
    mov rdi, rbx
    call delta_is_float
    test eax, eax
    jz .bad_type
    mov rdi, rbx
    call float_to_f64
    roundsd xmm1, xmm0, 3       ; toward zero
    subsd xmm0, xmm1
    movsd [rbp - DCO_FRAC], xmm0
    mov rdi, rbx
    call float_int
    ERR_NULL .fail
    mov [rbp - DCO_TMP], rax
    mov rdi, rax
    call .accumulate
    mov rdi, [rbp - DCO_TMP]
    DECREF_V rdi, rcx
    cvtsi2sd xmm0, qword [r12 + 8]
    mulsd xmm0, [rbp - DCO_FRAC]
    cvttsd2si rdi, xmm0         ; below one week of microseconds
    cvtsi2sd xmm1, rdi
    subsd xmm0, xmm1
    addsd xmm0, [rbp - DCO_LEFT]
    movsd [rbp - DCO_LEFT], xmm0
    test rdi, rdi
    jz .next
    call .add_i64
.next:
    add r12, 24
    cmp r12, delta_parts_end
    jb .part

    movsd xmm0, [rbp - DCO_LEFT]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    je .rounded
    roundsd xmm2, xmm0, 0       ; to the nearest even
    cvttsd2si rbx, xmm2
    subsd xmm2, xmm0
    andpd xmm2, [rel delta_abs_mask]
    ucomisd xmm2, [rel delta_f_half]
    jne .round
    ; Halfway: it is the sum that has to come out even.
    mov rdi, [rbp - DCO_SUM]
    mov rsi, V_INT(2)
    call int_mod                ; err: an int and a nonzero int
    xor ebx, ebx
    mov rcx, V_INT(1)
    cmp rax, rcx
    sete bl
    cvtsi2sd xmm1, rbx
    movsd xmm0, [rbp - DCO_LEFT]
    addsd xmm0, xmm1
    mulsd xmm0, [rel delta_f_half]
    roundsd xmm0, xmm0, 0
    cvttsd2si rax, xmm0
    add rax, rax
    sub rax, rbx
    mov rbx, rax
.round:
    mov rdi, rbx
    call .add_i64
.rounded:
    mov rdi, [rbp - DCO_SUM]
    mov rsi, [rbp - DCO_TYPE]
    call delta_from_us          ; err: 0 is the answer then
    mov rbx, rax
.release:
    mov rdi, [rbp - DCO_SUM]
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.none:
    RET_NULL
    jmp .out
.bad_type:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "unsupported type for timedelta %s component: %T"
    mov rdx, [r12 + 16]
    mov rcx, rbx
    call exc_format
.fail:
    xor ebx, ebx
    jmp .release

;; .accumulate(rdi = an int; r12 = its row of delta_parts) -> nothing
.accumulate:
    sub rsp, 8
    DT_INT rsi, [r12 + 8]
    call int_mul                ; err: two ints always multiply
    mov rdi, rax
    call .add
    add rsp, 8
    ret
;; .add_i64(rdi = a number) -> nothing
.add_i64:
    sub rsp, 8
    call val_from_i64
    mov rdi, rax
    call .add
    add rsp, 8
    ret
;; .add(rdi = an int, taken) -> nothing
.add:
    push rbx
    mov rbx, rdi
    mov rsi, rdi
    mov rdi, [rbp - DCO_SUM]
    call int_add                ; err: two ints always add
    xchg rax, [rbp - DCO_SUM]
    mov rdi, rax
    DECREF_V rdi, rcx
    DECREF_V rbx, rcx
    pop rbx
    ret
END_FUNC delta_construct

;; delta_new(rdi = args, rsi = how many) -> rax = timedelta.__new__()'s answer
;; Fails: 0
DNW_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL delta_new, DNW_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel timedelta_type]
    call new_check_class
    ERR_NULL .out
    mov rdi, rax
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call delta_construct        ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_new

;; ############################################################################
;;                       ARITHMETIC
;; ############################################################################

;; delta_two(rdi, rsi = Values) -> eax = 1 if both are timedeltas
DTW_OTHER equ 8
DTW_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL delta_two, DTW_FRAME
    mov [rbp - DTW_OTHER], rsi
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, [rbp - DTW_OTHER]
    lea rsi, [rel timedelta_type]
    call dt_type_is
.out:
    leave
    ret
END_FUNC delta_two

;; delta_add(rdi, rsi = Values) -> rax = their sum
;; Fails: 0?
DEF_FUNC_LOCAL delta_add
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call delta_two
    test eax, eax
    jz .declined
    mov rsi, [rbx + PyDelta.days]
    add rsi, [r12 + PyDelta.days]
    mov rdx, [rbx + PyDelta.seconds]
    add rdx, [r12 + PyDelta.seconds]
    mov rcx, [rbx + PyDelta.microseconds]
    add rcx, [r12 + PyDelta.microseconds]
    lea rdi, [rel timedelta_type]
    pop r12
    pop rbx
    leave
    jmp delta_make
.declined:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_add

;; delta_subtract(rdi, rsi = Values) -> rax = their difference
;; Fails: 0?
DEF_FUNC_LOCAL delta_subtract
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call delta_two
    test eax, eax
    jz .declined
    mov rsi, [rbx + PyDelta.days]
    sub rsi, [r12 + PyDelta.days]
    mov rdx, [rbx + PyDelta.seconds]
    sub rdx, [r12 + PyDelta.seconds]
    mov rcx, [rbx + PyDelta.microseconds]
    sub rcx, [r12 + PyDelta.microseconds]
    lea rdi, [rel timedelta_type]
    pop r12
    pop rbx
    leave
    jmp delta_make
.declined:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_subtract

;; delta_negative(rdi = a timedelta) -> rax = minus it
;; Fails: 0
DEF_FUNC_BARE_LOCAL delta_negative
    xor esi, esi
    sub rsi, [rdi + PyDelta.days]
    xor edx, edx
    sub rdx, [rdi + PyDelta.seconds]
    xor ecx, ecx
    sub rcx, [rdi + PyDelta.microseconds]
    lea rdi, [rel timedelta_type]
    jmp delta_make
END_FUNC delta_negative

;; delta_positive(rdi = a timedelta) -> rax = a timedelta equal to it
;; Fails: 0
DEF_FUNC_BARE_LOCAL delta_positive
    mov rsi, [rdi + PyDelta.days]
    mov rdx, [rdi + PyDelta.seconds]
    mov rcx, [rdi + PyDelta.microseconds]
    lea rdi, [rel timedelta_type]
    jmp delta_make
END_FUNC delta_positive

;; delta_abs(rdi = a timedelta) -> rax = its magnitude
;; Fails: 0
DEF_FUNC_BARE_LOCAL delta_abs
    cmp qword [rdi + PyDelta.days], 0
    jl delta_negative
    jmp delta_positive
END_FUNC delta_abs

;; delta_bool(rdi = a timedelta) -> eax = 1 unless it is zero
;; ABI: leaf
DEF_FUNC_BARE_LOCAL delta_bool
    mov rcx, [rdi + PyDelta.days]
    or rcx, [rdi + PyDelta.seconds]
    or rcx, [rdi + PyDelta.microseconds]
    xor eax, eax
    test rcx, rcx
    setnz al
    ret
END_FUNC delta_bool

;; delta_divide_nearest(rdi, rsi = ints) -> rax = the first over the second,
;;   rounded to an int, ties to even
;; Fails: 0
DDN_A     equ 8
DDN_B     equ 16
DDN_OWN   equ 40                ; three ints owned here, or 0
DDN_Q     equ DDN_OWN
DDN_NEGA  equ DDN_OWN - 8
DDN_NEGB  equ DDN_OWN - 16
DDN_TWICE equ 48                ; owned, or 0
DDN_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL delta_divide_nearest, DDN_FRAME
    push rbx
    mov [rbp - DDN_A], rdi
    mov [rbp - DDN_B], rsi
    xor eax, eax
    mov [rbp - DDN_Q], rax
    mov [rbp - DDN_NEGA], rax
    mov [rbp - DDN_NEGB], rax
    mov [rbp - DDN_TWICE], rax
    mov rdi, rsi
    mov rsi, V_INT(0)
    mov edx, PY_LT
    call int_compare            ; err: two ints always compare
    CMP_SYM rax, bool_true
    jne .positive
    mov rdi, [rbp - DDN_A]
    call int_neg
    mov [rbp - DDN_NEGA], rax
    mov [rbp - DDN_A], rax
    mov rdi, [rbp - DDN_B]
    call int_neg
    mov [rbp - DDN_NEGB], rax
    mov [rbp - DDN_B], rax
.positive:
    mov rdi, [rbp - DDN_A]
    mov rsi, [rbp - DDN_B]
    call int_floordiv
    ERR_NULL .out
    mov [rbp - DDN_Q], rax
    mov rdi, [rbp - DDN_A]
    mov rsi, [rbp - DDN_B]
    call int_mod
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    mov rsi, rax
    call int_add                ; err: two ints always add
    mov [rbp - DDN_TWICE], rax
    DECREF_V rbx, rcx
    mov rdi, [rbp - DDN_TWICE]
    mov rsi, [rbp - DDN_B]
    mov edx, PY_GT
    call int_compare            ; err: two ints always compare
    CMP_SYM rax, bool_true
    je .up
    mov rdi, [rbp - DDN_TWICE]
    mov rsi, [rbp - DDN_B]
    mov edx, PY_EQ
    call int_compare            ; err: two ints always compare
    CMP_SYM rax, bool_true
    jne .down
    mov rdi, [rbp - DDN_Q]
    mov rsi, V_INT(2)
    call int_mod                ; err: an int and a nonzero int
    mov rcx, V_INT(0)
    cmp rax, rcx
    je .down
.up:
    mov rdi, [rbp - DDN_Q]
    mov rsi, V_INT(1)
    call int_add                ; err: two ints always add
    jmp .out
.down:
    xor eax, eax
    xchg rax, [rbp - DDN_Q]
.out:
    mov rbx, rax
    mov rdi, [rbp - DDN_Q]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - DDN_NEGA]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - DDN_NEGB]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - DDN_TWICE]
    XDECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC delta_divide_nearest

;; delta_by_int(rdi = a timedelta, rsi = an int, rdx = int_mul, int_floordiv or
;;              delta_divide_nearest) -> rax = a timedelta
;; Fails: 0
DBI_INT   equ 8
DBI_OP    equ 16
DBI_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL delta_by_int, DBI_FRAME
    push rbx
    mov [rbp - DBI_INT], rsi
    mov [rbp - DBI_OP], rdx
    call delta_to_us
    mov rbx, rax
    mov rdi, rax
    mov rsi, [rbp - DBI_INT]
    call [rbp - DBI_OP]         ; err: looked at once the operand is released
    xchg rbx, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    test rbx, rbx
    jz .fail
    mov rdi, rbx
    lea rsi, [rel timedelta_type]
    call delta_from_us          ; err: 0 is the answer then
    xchg rbx, rax
    mov rdi, rax
    DECREF_V rdi, rcx
.fail:
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC delta_by_int

;; delta_by_float(rdi = a timedelta, rsi = a float, rdx = 0 to multiply, 1 to
;;                divide) -> rax = a timedelta
;; Fails: 0
DBF_FLOAT equ 8
DBF_RATIO equ 16
DBF_DIV   equ 24
DBF_US    equ 32
DBF_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL delta_by_float, DBF_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DBF_FLOAT], rsi
    mov [rbp - DBF_DIV], rdx
    ; A subclass of float has its own as_integer_ratio() asked.
    V_IS_FLOAT rsi, rcx
    jb .plain
    mov rcx, [rsi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .plain
    mov rdi, rsi
    mov esi, DTN_as_integer_ratio
    xor edx, edx
    xor ecx, ecx
    call dt_call_method
    ERR_NULL .out
    mov [rbp - DBF_RATIO], rax
    mov rdi, rax
    call delta_check_ratio      ; err: rax is negative then
    test rax, rax
    js .refused
    jmp .have_ratio
.plain:
    lea rdi, [rbp - DBF_FLOAT]
    mov esi, 1
    call float_method_as_integer_ratio
    ERR_NULL .out
    mov [rbp - DBF_RATIO], rax
.have_ratio:
    mov rdi, rbx
    call delta_to_us
    mov [rbp - DBF_US], rax
    mov rdi, rax
    mov rcx, [rbp - DBF_RATIO]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdx, [rbp - DBF_DIV]
    mov rsi, [rcx + rdx*8]
    call int_mul                ; err: two ints always multiply
    mov rbx, rax
    mov rdi, [rbp - DBF_US]
    DECREF_V rdi, rcx
    mov rdi, rbx
    mov rcx, [rbp - DBF_RATIO]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdx, [rbp - DBF_DIV]
    xor edx, 1
    mov rsi, [rcx + rdx*8]
    call delta_divide_nearest   ; err: looked at once these are released
    xchg rbx, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - DBF_RATIO]
    call obj_decref
    xor eax, eax
    test rbx, rbx
    jz .out
    mov rdi, rbx
    lea rsi, [rel timedelta_type]
    call delta_from_us          ; err: 0 is the answer then
    xchg rbx, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.refused:
    mov rdi, [rbp - DBF_RATIO]
    DECREF_V rdi, rcx
    RET_NULL
    jmp .out
END_FUNC delta_by_float

;; delta_check_ratio(rdi = what an as_integer_ratio() gave) -> rax = 0 if it is
;;   two ints in a tuple
;; Fails: -1
DEF_FUNC_LOCAL delta_check_ratio, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rsi, [rel tuple_type]
    call dt_type_is
    test eax, eax
    jz .not_tuple
    cmp qword [rbx + PyTupleObject.ob_size], 2
    jne .not_two
    mov rbx, [rbx + PyTupleObject.ob_item]
    mov rdi, [rbx]
    call dt_is_int
    test eax, eax
    jz .not_ints
    mov rdi, [rbx + 8]
    call dt_is_int
    test eax, eax
    jz .not_ints
    xor eax, eax
.out:
    pop rbx
    leave
    ret
.not_tuple:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "unexpected return type from as_integer_ratio(): expected tuple, got '%T'"
    mov rdx, rbx
    call exc_format
    jmp .fail
.not_two:
    FAIL exc_ValueError_type, "as_integer_ratio() must return a 2-tuple", .fail
.not_ints:
    SET_EXC exc_TypeError_type, "non-integer arguments in division"
.fail:
    mov rax, -1
    jmp .out
END_FUNC delta_check_ratio

;; delta_by_delta(rdi, rsi = timedeltas, rdx = int_floordiv, int_mod or
;;                int_true_divide) -> rax = what that gives for the two as
;;   microseconds
;; Fails: 0
DBD_LEFT  equ 8
DBD_RIGHT equ 16
DBD_OP    equ 24
DBD_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL delta_by_delta, DBD_FRAME
    push rbx
    mov rbx, rsi
    mov [rbp - DBD_OP], rdx
    call delta_to_us
    mov [rbp - DBD_LEFT], rax
    mov rdi, rbx
    call delta_to_us
    mov [rbp - DBD_RIGHT], rax
    mov rdi, [rbp - DBD_LEFT]
    mov rsi, rax
    call [rbp - DBD_OP]         ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DBD_LEFT]
    DECREF_V rdi, rcx
    mov rdi, [rbp - DBD_RIGHT]
    DECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC delta_by_delta

;; delta_multiply(rdi, rsi = Values) -> rax = their product
;; Fails: 0?
DEF_FUNC_LOCAL delta_multiply
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jnz .ordered
    xchg rbx, r12
.ordered:
    mov rdi, r12
    call delta_is_int
    test eax, eax
    jnz .int
    mov rdi, r12
    call delta_is_float
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call delta_by_float         ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
.int:
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rel int_mul]
    call delta_by_int           ; err: 0 is the answer then
    jmp .out
END_FUNC delta_multiply

;; delta_floordiv(rdi, rsi = Values) -> rax = an int for two timedeltas, a
;;   timedelta for one and an int
;; Fails: 0?
DEF_FUNC_LOCAL delta_floordiv
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, r12
    call delta_is_int
    test eax, eax
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rel int_floordiv]
    jz .delta
    call delta_by_int           ; err: 0 is the answer then
    jmp .out
.delta:
    call delta_two
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rel int_floordiv]
    call delta_by_delta         ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_floordiv

;; delta_truediv(rdi, rsi = Values) -> rax = a float for two timedeltas, a
;;   timedelta for one and a number
;; Fails: 0?
DEF_FUNC_LOCAL delta_truediv
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call delta_two
    test eax, eax
    jnz .delta
    mov rdi, rbx
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, r12
    call delta_is_int
    test eax, eax
    jnz .int
    mov rdi, r12
    call delta_is_float
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1
    call delta_by_float         ; err: 0 is the answer then
.out:
    pop r12
    pop rbx
    leave
    ret
.int:
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rel delta_divide_nearest]
    call delta_by_int           ; err: 0 is the answer then
    jmp .out
.delta:
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rel int_true_divide]
    call delta_by_delta         ; err: 0 is the answer then
    jmp .out
END_FUNC delta_truediv

;; delta_remainder(rdi, rsi = Values) -> rax = the first modulo the second
;; Fails: 0?
DEF_FUNC_LOCAL delta_remainder
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call delta_two
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rel int_mod]
    call delta_by_delta
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel timedelta_type]
    call delta_from_us          ; err: 0 is the answer then
    xchg rbx, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_remainder

;; delta_divmod(rdi, rsi = Values) -> rax = the pair (floor quotient, remainder)
;; Fails: 0?
DDM_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL delta_divmod, DDM_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    call delta_two
    test eax, eax
    jz .out
    mov rdi, rbx
    mov rsi, r12
    call delta_floordiv
    ERR_NULL .out
    mov r13, rax
    mov rdi, rbx
    mov rsi, r12
    call delta_remainder
    ERR_NULL .drop
    mov rbx, rax
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], r13
    mov [rcx + 8], rbx
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.drop:
    DECREF_V r13, rcx
    RET_NULL
    jmp .out
END_FUNC delta_divmod

;; delta_richcompare(rdi = a timedelta, rsi = Value, edx = PY_*) -> rax = bool,
;;   or 0 for another type
;; Fails: 0?
DRC_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL delta_richcompare, DRC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    mov rdi, rsi
    lea rsi, [rel timedelta_type]
    call dt_type_is
    test eax, eax
    jz .out
    mov rdi, [rbx + PyDelta.days]
    sub rdi, [r12 + PyDelta.days]
    jnz .told
    mov rdi, [rbx + PyDelta.seconds]
    sub rdi, [r12 + PyDelta.seconds]
    jnz .told
    mov rdi, [rbx + PyDelta.microseconds]
    sub rdi, [r12 + PyDelta.microseconds]
.told:
    mov esi, r13d
    call dt_compared            ; rdi fits in edi: days stay below 2**31
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_richcompare

;; delta_state(rdi = a timedelta) -> rax = (days, seconds, microseconds)
DEF_FUNC_LOCAL delta_state, 8           ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov edi, 3
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    DT_INT rdx, [rbx + PyDelta.days]
    mov [rcx], rdx
    DT_INT rdx, [rbx + PyDelta.seconds]
    mov [rcx + 8], rdx
    DT_INT rdx, [rbx + PyDelta.microseconds]
    mov [rcx + 16], rdx
    pop rbx
    leave
    ret
END_FUNC delta_state

;; delta_hash(rdi = a timedelta) -> rax = the hash of its state
DEF_FUNC_LOCAL delta_hash
    push rbx
    push r12
    mov rbx, rdi
    mov rax, [rbx + PyDelta.hash]
    test rax, rax
    jnz .out
    call delta_state
    mov r12, rax
    mov rdi, rax
    call obj_hash               ; err: a tuple of ints has a hash
    mov [rbx + PyDelta.hash], rax
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_hash

;; ############################################################################
;;                       TEXT
;; ############################################################################

;; delta_repr(rdi = a timedelta) -> rax = str
;; Fails: 0
DRP_ARGS  equ 16                ; of the format
DRP_BUF   equ 112
DRP_FRAME equ 112               ; + 2 pushes = 128, 16-aligned
DEF_FUNC_LOCAL delta_repr, DRP_FRAME
    push rbx
    push r12
    mov rbx, rdi
    lea rdi, [rbp - DRP_BUF]
    xor r12d, r12d              ; which field
.field:
    mov rax, [rbx + PyDelta.days + r12*8]
    test rax, rax
    jz .next
    lea rcx, [rbp - DRP_BUF]
    cmp rdi, rcx
    je .name
    mov word [rdi], ', '
    add rdi, 2
.name:
    lea rsi, [rel delta_field_names]
    mov rsi, [rsi + r12*8]
    call dt_put_cstr
    mov byte [rdi], '='
    inc rdi
    mov rsi, [rbx + PyDelta.days + r12*8]
    call dt_put_int
.next:
    inc r12d
    cmp r12d, 3
    jb .field
    lea rcx, [rbp - DRP_BUF]
    cmp rdi, rcx
    jne .filled
    mov byte [rdi], '0'
    inc rdi
.filled:
    mov byte [rdi], 0
    mov rax, [rbx + PyObject.ob_type]
    mov [rbp - DRP_ARGS], rax
    lea rax, [rbp - DRP_BUF]
    mov [rbp - DRP_ARGS + 8], rax
    CSTRING rdi, "%N(%s)"
    lea rsi, [rbp - DRP_ARGS]
    call str_vformat            ; err: 0 is the answer then
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_repr

;; delta_str(rdi = a timedelta) -> rax = str, as "1 day, 2:03:04.000005"
DSR_BUF   equ 64
DSR_FRAME equ 64                ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL delta_str, DSR_FRAME
    push rbx
    push r12
    mov rbx, rdi
    lea rdi, [rbp - DSR_BUF]
    mov rsi, [rbx + PyDelta.days]
    test rsi, rsi
    jz .time
    call dt_put_int
    CSTRING rsi, " day, "
    mov rax, [rbx + PyDelta.days]
    cmp rax, 1
    je .days
    cmp rax, -1
    je .days
    CSTRING rsi, " days, "
.days:
    call dt_put_cstr
.time:
    mov eax, [rbx + PyDelta.seconds]
    xor edx, edx
    mov ecx, 3600
    div ecx
    mov r12d, edx
    mov esi, eax
    call dt_put_int
    mov byte [rdi], ':'
    inc rdi
    mov eax, r12d
    xor edx, edx
    mov ecx, 60
    div ecx
    mov r12d, edx
    mov esi, eax
    call dt_put2
    mov byte [rdi], ':'
    inc rdi
    mov esi, r12d
    call dt_put2
    mov esi, [rbx + PyDelta.microseconds]
    test esi, esi
    jz .done
    mov byte [rdi], '.'
    inc rdi
    mov ecx, 6
    call dt_put_digits
.done:
    mov rsi, rdi
    lea rdi, [rbp - DSR_BUF]
    sub rsi, rdi
    call str_new
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_str

;; ############################################################################
;;                       METHODS
;; ############################################################################

;; delta_total_seconds(rdi = args) -> rax = the whole of it in seconds, a float
;; Fails: 0
DEF_FUNC_LOCAL delta_total_seconds, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rdi, [rdi]
    call delta_to_us
    mov rbx, rax
    mov rdi, rax
    mov rsi, V_INT(1000000)
    call int_true_divide        ; err: 0 is the answer then
    xchg rbx, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC delta_total_seconds

;; delta_reduce(rdi = args) -> rax = (type, (days, seconds, microseconds))
DEF_FUNC_LOCAL delta_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    mov rdi, rbx
    call delta_state
    mov r12, rax
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbx + PyObject.ob_type]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
    mov [rcx + 8], r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC delta_reduce

;; delta_traverse(rdi = a timedelta, r14 = visit) -> eax = 0
;; Only an instance of a subclass is tracked, and only the class adds to it.
DEF_FUNC_LOCAL delta_traverse
    mov esi, PyDelta_size
    call gc_visit_subclass
    xor eax, eax
    leave
    ret
END_FUNC delta_traverse

;; delta_clear(rdi = a timedelta) -> eax = 0; there is nothing to let go of
;; ABI: leaf
DEF_FUNC_BARE_LOCAL delta_clear
    xor eax, eax
    ret
END_FUNC delta_clear

;; timedelta_init_type() -> nothing; fills in the type's dict
%macro DELTA_CONST 4            ; %1 = name, %2 = days, %3 = seconds, %4 = us
    lea rdi, [rel timedelta_type]
    mov rsi, %2
    mov edx, %3
    mov ecx, %4
    call delta_make             ; err: each of these is in range
    mov r12, rax
    CSTRING rdi, %1
    mov rsi, rax
    mov rdx, rbx
    call core_publish
    mov rdi, r12
    call obj_decref
%endmacro

;; timedelta_init_type() -> nothing; fills in the type's dict
DEF_FUNC timedelta_init_type
    push rbx
    push r12
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel delta_new]
    call add_new_staticmethod
    xor r12d, r12d
.member:
    mov rdi, rbx
    lea rsi, [rel delta_field_names]
    mov rsi, [rsi + r12*8]
    lea rdx, [r12*8 + PyDelta.days]
    lea rcx, [rel timedelta_type]
    mov r8d, MD_I64_RO
    call dict_add_member
    inc r12d
    cmp r12d, 3
    jb .member
    ADD_FN_N delta_n_total, delta_total_seconds, 1, 1
    ADD_FN_N mn___getattribute__, object_method_getattribute, 2, 2
    ADD_FN_N delta_n_reduce, delta_reduce, 1, 1
    DT_COMMON_DUNDERS timedelta
    ADD_DUNDER mn___add__, timedelta_method_add, 2
    ADD_DUNDER mn___radd__, timedelta_method_radd, 2
    ADD_DUNDER mn___sub__, timedelta_method_sub, 2
    ADD_DUNDER mn___rsub__, timedelta_method_rsub, 2
    ADD_DUNDER mn___mul__, timedelta_method_mul, 2
    ADD_DUNDER mn___rmul__, timedelta_method_rmul, 2
    ADD_DUNDER mn___mod__, timedelta_method_mod, 2
    ADD_DUNDER mn___rmod__, timedelta_method_rmod, 2
    ADD_DUNDER mn___divmod__, timedelta_method_divmod, 2
    ADD_DUNDER mn___rdivmod__, timedelta_method_rdivmod, 2
    ADD_DUNDER mn___floordiv__, timedelta_method_floordiv, 2
    ADD_DUNDER mn___rfloordiv__, timedelta_method_rfloordiv, 2
    ADD_DUNDER mn___truediv__, timedelta_method_truediv, 2
    ADD_DUNDER mn___rtruediv__, timedelta_method_rtruediv, 2
    ADD_DUNDER mn___neg__, timedelta_method_neg, 1
    ADD_DUNDER mn___pos__, timedelta_method_pos, 1
    ADD_DUNDER mn___abs__, timedelta_method_abs, 1
    ADD_DUNDER mn___bool__, timedelta_method_bool, 1
    CSTRING rdi, "__doc__"
    lea rsi, [rel delta_doc]
    mov rdx, rbx
    call core_publish_str
    DELTA_CONST "resolution", 0, 0, 1
    DELTA_CONST "min", -DT_MAX_DELTA, 0, 0
    DELTA_CONST "max", DT_MAX_DELTA, DT_DAY_SECONDS - 1, 999999
    lea rdi, [rel timedelta_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop r12
    pop rbx
    leave
    ret
END_FUNC timedelta_init_type

section .rodata
CLINIC_SPEC delta_spec, "__new__", 0, 0, 7, 7, "days", "seconds", "microseconds", "milliseconds", "minutes", "hours", "weeks"

;; In the order the arguments are added up: slot, microseconds in one, name.
align 8
delta_parts:
    dq 2, 1, delta_p_us
    dq 3, 1000, delta_p_ms
    dq 1, 1000000, delta_p_seconds
    dq 4, 60000000, delta_p_minutes
    dq 5, 3600000000, delta_p_hours
    dq 0, 86400000000, delta_p_days
    dq 6, 604800000000, delta_p_weeks
delta_parts_end:
delta_field_names: dq delta_p_days, delta_p_seconds, delta_p_us
delta_f_half:    dq 0.5
align 16
delta_abs_mask:  dq 0x7FFFFFFFFFFFFFFF, 0
delta_p_days:    db "days", 0
delta_p_seconds: db "seconds", 0
delta_p_us:      db "microseconds", 0
delta_p_ms:      db "milliseconds", 0
delta_p_minutes: db "minutes", 0
delta_p_hours:   db "hours", 0
delta_p_weeks:   db "weeks", 0

delta_doc:
    db "Difference between two datetime values.", 10, 10
    db "timedelta(days=0, seconds=0, microseconds=0, milliseconds=0, "
    db "minutes=0, hours=0, weeks=0)", 10, 10
    db "All arguments are optional and default to 0.", 10
    db "Arguments may be integers or floats, and may be positive or negative.", 0

delta_tp_name:    db "datetime.timedelta", 0
delta_n_total:    db "total_seconds", 0
delta_n_reduce:   db "__reduce__", 0

section .data
align 8
delta_numbers:
istruc PyNumberMethods
    at PyNumberMethods.nb_add,          dq delta_add
    at PyNumberMethods.nb_subtract,     dq delta_subtract
    at PyNumberMethods.nb_multiply,     dq delta_multiply
    at PyNumberMethods.nb_remainder,    dq delta_remainder
    at PyNumberMethods.nb_divmod,       dq delta_divmod
    at PyNumberMethods.nb_negative,     dq delta_negative
    at PyNumberMethods.nb_positive,     dq delta_positive
    at PyNumberMethods.nb_absolute,     dq delta_abs
    at PyNumberMethods.nb_bool,         dq delta_bool
    at PyNumberMethods.nb_floor_divide, dq delta_floordiv
    at PyNumberMethods.nb_true_divide,  dq delta_truediv
iend

DT_TYPE timedelta_type, delta_tp_name, PyDelta_size, gc_dealloc, delta_repr, delta_str, delta_hash, delta_richcompare, delta_construct, delta_numbers, 0, TYPE_FLAG_BASETYPE, delta_traverse, delta_clear
