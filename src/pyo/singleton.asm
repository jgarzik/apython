; singleton.asm - The five immortal singletons and their types
;
; True, False, None, NotImplemented and Ellipsis.  Each is a pointer-identity
; value with a trivial tp_repr, no allocation and a refcount nothing decrements
; to zero, which is why they share a file rather than a protocol.

%include "value.inc"
%include "macros.inc"
%include "object.inc"

extern int_divmod
extern str_from_cstr
extern int_add
extern int_get_real
extern int_sub
extern int_mul
extern int_mod
extern int_power
extern int_neg
extern int_lshift
extern int_rshift
extern int_floordiv
extern int_true_divide
extern int_and
extern int_or
extern int_xor
extern int_type
extern int_compare
extern type_type

;; ============================================================================
;; bool_repr(PyObject *self) -> PyObject*
;; Returns "True" or "False" string
;; ============================================================================
DEF_FUNC_LOCAL bool_repr
    ; Check if this is True or False
    CMP_SYM rdi, bool_true
    je .is_true
    lea rdi, [rel bool_false_str]
    call str_from_cstr
    leave
    ret
.is_true:
    lea rdi, [rel bool_true_str]
    call str_from_cstr
    leave
    ret
END_FUNC bool_repr

;; ============================================================================
;; bool_hash(PyObject *self) -> int64
;; True -> 1, False -> 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL bool_hash
    CMP_SYM rdi, bool_true
    je .hash_true
    xor eax, eax           ; False -> hash 0
    ret
.hash_true:
    mov eax, 1              ; True -> hash 1
    ret
END_FUNC bool_hash

;; ============================================================================
;; bool_bool(PyObject *self) -> int
;; True -> 1, False -> 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL bool_bool
    CMP_SYM rdi, bool_true
    je .ret_true
    xor eax, eax
    ret
.ret_true:
    mov eax, 1
    ret
END_FUNC bool_bool

;; ============================================================================
;; bool_from_int(int value) -> PyObject*
;; Returns True if value != 0, else False
;; ============================================================================
DEF_FUNC_BARE_LOCAL bool_from_int
    test edi, edi
    jnz .true
    lea rax, [rel bool_false]
    ret
.true:
    lea rax, [rel bool_true]
    ret
END_FUNC bool_from_int

;; ============================================================================
;; Bool-specific bitwise: return bool when both args bool, else delegate to int
;; Calling convention: rdi = left Value, rsi = right Value -> rax = Value
;; ============================================================================

;; bool_and / bool_or / bool_xor (Value left, Value right) -> Value
;;
;; `True & False` is False, not 0.  The three bitwise operators are the only
;; ones bool narrows: everything else (+, -, *, <<) widens to int, which is why
;; bool's other slots are int's unchanged.
;;
;; int_and and friends unwrap the singletons to SmallInts and hand back a
;; SmallInt, so the narrowing has to happen here, and only when BOTH operands
;; were bools -- `True & 1` is 1, an int.
;;
;; CPython never compiles `True & False` as a runtime operation (its folder
;; settles it), so nothing running from a .pyc had reached this.

BB_FRAME equ 8                  ; + 1 push = 16, 16-aligned

; %1 = the int_* implementation to delegate to
%macro BOOL_BITWISE_BODY 1
    push rbx
    xor ebx, ebx
    lea rax, [rel bool_true]
    lea rcx, [rel bool_false]
    cmp rdi, rax
    je %%left_bool
    cmp rdi, rcx
    jne %%go
%%left_bool:
    cmp rsi, rax
    je %%both
    cmp rsi, rcx
    jne %%go
%%both:
    mov ebx, 1
%%go:
    call %1
    test ebx, ebx
    jz %%done
    V_TO_I64 rax
    mov edi, eax
    call bool_from_int          ; a pointer is its own Value
%%done:
    pop rbx
    leave
    ret
%endmacro

;; bool_and(rdi = left, rsi = right) -> Value
global bool_and
DEF_FUNC bool_and, BB_FRAME
    BOOL_BITWISE_BODY int_and
END_FUNC bool_and

;; bool_or(rdi = left, rsi = right) -> Value
global bool_or
DEF_FUNC bool_or, BB_FRAME
    BOOL_BITWISE_BODY int_or
END_FUNC bool_or

;; bool_xor(rdi = left, rsi = right) -> Value
global bool_xor
DEF_FUNC bool_xor, BB_FRAME
    BOOL_BITWISE_BODY int_xor
END_FUNC bool_xor

;; ============================================================================
;; Bool unary: +True -> 1 (int), abs(True) -> 1 (int)
;; For bool, payload is already 0 or 1, just change tag to SmallInt
;; Calling convention for unary: rdi=payload (but ignored since we
;; know we're called from bool's number methods, so tag is bool)
;; ============================================================================

;; ============================================================================
;; bool_positive: +False -> 0, +True -> 1
;; True and False are heap singletons, so rdi is a PyObject* (bool_true or
;; bool_false), not a 0/1 integer payload.
;; ============================================================================
DEF_FUNC_BARE_LOCAL bool_positive
    lea rcx, [rel bool_true]
    xor eax, eax
    cmp rdi, rcx
    sete al
    V_PACK_I64 rax, rcx
    ret
END_FUNC bool_positive

;; ============================================================================
;; bool_absolute: abs(False) -> 0, abs(True) -> 1
;; ============================================================================
DEF_FUNC_BARE_LOCAL bool_absolute
    lea rcx, [rel bool_true]
    xor eax, eax
    cmp rdi, rcx
    sete al
    V_PACK_I64 rax, rcx
    ret
END_FUNC bool_absolute

;; ============================================================================
;; bool_getattr(self, name_str) -> rax = Value
;; Handles .real and .imag for bool; returns SmallInt
;; rdi = self (either bool payload 0/1, or heap ptr bool singleton ptr)
;; rsi = name string
;; ============================================================================
DEF_FUNC_LOCAL bool_getattr
    push rbx
    push r12
    mov rbx, rdi           ; self (payload or ptr)
    mov r12, rsi           ; name string

    ; Compare name against "real"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "real"
    extern str_data_cmp
    call str_data_cmp
    test eax, eax
    jz .real

    ; Compare name against "imag"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "imag"
    call str_data_cmp
    test eax, eax
    jz .imag

    ; numerator and denominator, which int carries too: numbers.py and
    ; fractions.py ask a bool for all four, and bool does not reach
    ; int_getattr -- op_load_attr walks tp_dicts once this returns NULL, and
    ; neither name lives in one.
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "numerator"
    call str_data_cmp
    test eax, eax
    jz .real                    ; True.numerator is 1, as True.real is

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "denominator"
    call str_data_cmp
    test eax, eax
    jz .denominator

    ; None of the four — return NULL (attr not found)
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.real:
    ; True.real -> 1, False.real -> 0 (as SmallInt)
    ; rbx is either 0/1 (bool) or ptr to bool_true/bool_false (heap ptr)
    ; Detect: if rbx <= 1, it's bool payload; else it's a pointer
    cmp rbx, 1
    jbe .real_tag_bool
    ; heap ptr: compare with bool_true singleton
    CMP_SYM rbx, bool_true
    je .real_one
    mov rax, V_INT(0)
    pop r12
    pop rbx
    leave
    ret
.real_one:
    mov rax, V_INT(1)
    pop r12
    pop rbx
    leave
    ret
.real_tag_bool:
    mov rax, rbx               ; 0 or 1
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.imag:
    ; True.imag -> 0, False.imag -> 0 (as SmallInt)
    mov rax, V_INT(0)
    pop r12
    pop rbx
    leave
    ret

.denominator:
    mov rax, V_INT(1)
    pop r12
    pop rbx
    leave
    ret
END_FUNC bool_getattr

;; ============================================================================
;; bool_invert(rdi = bool Value) -> rax = int Value (-2 for True, -1 for False)
;;
;; Emits Python 3.12's DeprecationWarning on bitwise inversion of bool.
;; Fails: 0
;; ============================================================================
BI_SELF  equ 8
BI_FRAME equ 16                 ; + 0 pushes = 16, 16-aligned
global bool_invert
DEF_FUNC bool_invert, BI_FRAME
    mov [rbp - BI_SELF], rdi
    CSTRING rdi, "Bitwise inversion '~' on bool is deprecated and will be removed in Python 3.16. This returns the bitwise inversion of the underlying int object and is usually not what you expect from negating a bool. Use the 'not' operator for boolean negation or ~int(x) if you really want the bitwise inversion of the underlying int."
    extern deprecation_warn
    call deprecation_warn       ; err: 0 means warning raised an exception
    test eax, eax
    jz .bi_fail
    mov rdi, [rbp - BI_SELF]
    CMP_SYM rdi, bool_true
    je .bi_true
    mov rax, V_INT(-1)
    leave
    ret
.bi_true:
    mov rax, V_INT(-2)
    leave
    ret
.bi_fail:
    RET_NULL
    leave
    ret
END_FUNC bool_invert

section .rodata

bool_true_str:  db "True", 0
bool_false_str: db "False", 0
bool_name_str:  db "bool", 0

section .data
; Bool number methods
align 8
bool_number_methods:
    dq int_add              ; nb_add (inherited from int)
    dq int_sub              ; nb_subtract
    dq int_mul              ; nb_multiply
    dq int_mod              ; nb_remainder
    dq int_divmod           ; nb_divmod
    dq int_power            ; nb_power
    dq int_neg              ; nb_negative
    dq bool_positive        ; nb_positive
    dq bool_absolute        ; nb_absolute
    dq bool_bool            ; nb_bool
    dq bool_invert          ; nb_invert
    dq int_lshift           ; nb_lshift
    dq int_rshift           ; nb_rshift
    dq bool_and             ; nb_and
    dq bool_xor             ; nb_xor
    dq bool_or              ; nb_or
    dq 0                    ; nb_int
    dq 0                    ; nb_float
    dq int_floordiv         ; nb_floor_divide
    dq int_true_divide      ; nb_true_divide
    dq int_get_real         ; nb_index: 0 or 1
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

; Bool type object
align 8
global bool_type
bool_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq bool_name_str        ; tp_name
    dq PyIntObject_size     ; tp_basicsize (bool is subtype of int)
    dq 0                    ; tp_dealloc
    dq bool_repr            ; tp_repr
    dq bool_repr            ; tp_str
    dq bool_hash            ; tp_hash
    dq 0                    ; tp_call
    dq bool_getattr         ; tp_getattr
    dq 0                    ; tp_setattr
    dq int_compare          ; tp_richcompare (inherit from int)
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq 0                    ; tp_new
    dq bool_number_methods  ; tp_as_number
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    dq 0                    ; tp_base (set to int_type in bool_init)
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_FINAL          ; tp_flags -- CPython gives this type no
                                ; Py_TPFLAGS_BASETYPE
    dq 0                    ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; True and False are integers of one limb and of none: static, immortal, and
; laid out as any heap integer is (see pyo/int_obj.asm).
align 8
global bool_true
bool_true:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq bool_type                ; ob_type
    dd 0                        ; alloc
    dd 1                        ; size: one limb, positive
    dq bool_true + PyIntObject.limbs
    dq 1, 0, 0                  ; the limbs

align 8
global bool_false
bool_false:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq bool_type                ; ob_type
    dd 0                        ; alloc
    dd 0                        ; size: zero
    dq bool_false + PyIntObject.limbs
    dq 0, 0, 0

section .text
;; bool_init() -> void
;; Initialize True/False singletons' mpz values and set bool_type.tp_base.
DEF_FUNC bool_init

    ; Set bool_type.tp_base = int_type
    lea rax, [rel int_type]
    mov [rel bool_type + PyTypeObject.tp_base], rax

    leave
    ret
END_FUNC bool_init

;; ============================================================================
;; (was src/pyo/none.asm)
;; ============================================================================

section .text


;; ============================================================================
;; none_repr(PyObject *self) -> PyObject*
;; Returns a new string "None"
;; ============================================================================
DEF_FUNC_BARE_LOCAL none_repr
    lea rdi, [rel none_str]
    jmp str_from_cstr
END_FUNC none_repr

;; ============================================================================
;; none_hash(PyObject *self) -> int64
;; Returns a fixed hash value for None
;; ============================================================================
DEF_FUNC_BARE_LOCAL none_hash
    mov eax, 0x48fa9b36             ; arbitrary fixed hash
    ret
END_FUNC none_hash

;; ============================================================================
;; none_bool(PyObject *self) -> int
;; None is always falsy
;; ============================================================================
DEF_FUNC_BARE_LOCAL none_bool
    xor eax, eax
    ret
END_FUNC none_bool


;; ============================================================================
;; singleton_type_call(rdi = the type, rsi = args, rdx = nargs)
;;   -> (rax = the singleton, rdx = heap ptr), or (0, 0) with a TypeError
;;      pending for any argument at all
;; Fails: 0
;;
;; `NoneType()`, `EllipsisType()` and `NotImplementedType()` answer their own
;; singleton -- `type(None)() is None` -- and take no arguments at all.
;;
;; With no tp_new all three fell through to the ordinary class-construction
;; path, which ALLOCATED a fresh two-word object of that type.  It was not the
;; singleton, so `type(None)() is None` was False; it had no tp_dealloc, so
;; nothing ever freed it; and its type carries no tp_flags, no tp_dict and no
;; tp_basicsize beyond the header, so the heap fell over at shutdown.
;; ============================================================================
DEF_FUNC_LOCAL singleton_type_call
    ; The message is spelled out per type rather than taken from tp_name,
    ; because CPython's is: ellipsis_new says "EllipsisType" where the type
    ; itself is called "ellipsis".
    lea rax, [rel none_singleton]
    lea r8, [rel stc_none_msg]
    lea rcx, [rel none_type]
    cmp rdi, rcx
    je .stc_have
    lea rax, [rel notimpl_singleton]
    lea r8, [rel stc_notimpl_msg]
    lea rcx, [rel notimpl_type]
    cmp rdi, rcx
    je .stc_have
    lea rax, [rel ellipsis_singleton]
    lea r8, [rel stc_ellipsis_msg]
.stc_have:
    ; A keyword argument arrives in the same array with its name parked in
    ; kw_names_pending, so the count covers both forms.
    test rdx, rdx
    jnz .stc_takes_none
    INCREF rax
    leave
    ret
.stc_takes_none:
    mov rsi, r8
    extern exc_TypeError_type
    lea rdi, [rel exc_TypeError_type]
    extern set_exception
    call set_exception
    RET_NULL
    leave
    ret
section .rodata
stc_none_msg:     db "NoneType takes no arguments", 0
stc_notimpl_msg:  db "NotImplementedType takes no arguments", 0
stc_ellipsis_msg: db "EllipsisType takes no arguments", 0
section .text
END_FUNC singleton_type_call

section .rodata

; NoneType name and repr string
none_name_str: db "NoneType", 0
none_str:      db "None", 0

section .data
; NoneType number methods (only nb_bool is set)
align 8
none_number_methods:
    dq 0                    ; nb_add
    dq 0                    ; nb_subtract
    dq 0                    ; nb_multiply
    dq 0                    ; nb_remainder
    dq 0                    ; nb_divmod
    dq 0                    ; nb_power
    dq 0                    ; nb_negative
    dq 0                    ; nb_positive
    dq 0                    ; nb_absolute
    dq none_bool            ; nb_bool
    dq 0                    ; nb_invert
    dq 0                    ; nb_lshift
    dq 0                    ; nb_rshift
    dq 0                    ; nb_and
    dq 0                    ; nb_xor
    dq 0                    ; nb_or
    dq 0                    ; nb_int
    dq 0                    ; nb_float
    dq 0                    ; nb_floor_divide
    dq 0                    ; nb_true_divide
    dq 0                    ; nb_index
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

; NoneType type object
align 8
global none_type
none_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq none_name_str        ; tp_name
    dq PyObject_size        ; tp_basicsize
    dq 0                    ; tp_dealloc (never deallocated)
    dq none_repr            ; tp_repr
    dq none_repr            ; tp_str
    dq none_hash            ; tp_hash
    dq 0                    ; tp_call
    dq 0                    ; tp_getattr
    dq 0                    ; tp_setattr
    dq 0                    ; tp_richcompare
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq singleton_type_call                     ; tp_new
    dq none_number_methods  ; tp_as_number
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    dq 0                    ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_FINAL      ; tp_flags
    dq 0                    ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; None singleton - immortal object, never freed
align 8
global none_singleton
none_singleton:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq none_type            ; ob_type

;; ============================================================================
;; NotImplementedType and NotImplemented singleton
;; ============================================================================

section .text
;; ============================================================================
;; notimpl_repr(PyObject *self) -> PyObject*
;; ============================================================================
DEF_FUNC_BARE_LOCAL notimpl_repr
    lea rdi, [rel notimpl_repr_str]
    jmp str_from_cstr
END_FUNC notimpl_repr

section .rodata
notimpl_name_str: db "NotImplementedType", 0
notimpl_repr_str: db "NotImplemented", 0

section .text
;; ============================================================================
;; notimpl_bool(rdi = self) -> rax = 1 (True), or -1 if DeprecationWarning raised
;;
;; Emits DeprecationWarning when NotImplemented is evaluated in a boolean
;; context (Python 3.9+, issue #35712).
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL notimpl_bool
    CSTRING rdi, "NotImplemented should not be used in a boolean context"
    call deprecation_warn       ; err: 0 means warning raised an exception -> -1
    test eax, eax
    jz .nb_raised
    mov eax, 1
    leave
    ret
.nb_raised:
    mov rax, -1
    leave
    ret
END_FUNC notimpl_bool

section .data
align 8
notimpl_number_methods:
    dq 0                        ; nb_add
    dq 0                        ; nb_subtract
    dq 0                        ; nb_multiply
    dq 0                        ; nb_remainder
    dq 0                        ; nb_divmod
    dq 0                        ; nb_power
    dq 0                        ; nb_negative
    dq 0                        ; nb_positive
    dq 0                        ; nb_absolute
    dq notimpl_bool             ; nb_bool
    dq 0                        ; nb_invert
    dq 0                        ; nb_lshift
    dq 0                        ; nb_rshift
    dq 0                        ; nb_and
    dq 0                        ; nb_xor
    dq 0                        ; nb_or
    dq 0                        ; nb_int
    dq 0                        ; nb_reserved
    dq 0                        ; nb_float
    dq 0                        ; nb_floor_divide
    dq 0                        ; nb_true_divide
    dq 0                        ; nb_index
    dq 0                        ; nb_matrix_multiply
    dq 0                        ; nb_inplace_add
    dq 0                        ; nb_inplace_subtract
    dq 0                        ; nb_inplace_multiply
    dq 0                        ; nb_inplace_remainder
    dq 0                        ; nb_inplace_power
    dq 0                        ; nb_inplace_lshift
    dq 0                        ; nb_inplace_rshift
    dq 0                        ; nb_inplace_and
    dq 0                        ; nb_inplace_xor
    dq 0                        ; nb_inplace_or
    dq 0                        ; nb_inplace_floor_divide
    dq 0                        ; nb_inplace_true_divide
    dq 0                        ; nb_inplace_matrix_multiply

; NotImplementedType type object
align 8
global notimpl_type
notimpl_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq notimpl_name_str     ; tp_name
    dq PyObject_size        ; tp_basicsize
    dq 0                    ; tp_dealloc (never deallocated)
    dq notimpl_repr         ; tp_repr
    dq notimpl_repr         ; tp_str
    dq 0                    ; tp_hash
    dq 0                    ; tp_call
    dq 0                    ; tp_getattr
    dq 0                    ; tp_setattr
    dq 0                    ; tp_richcompare
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq singleton_type_call                     ; tp_new
    dq notimpl_number_methods                  ; tp_as_number
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    dq 0                    ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_FINAL      ; tp_flags
    dq 0                    ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; NotImplemented singleton - immortal object, never freed
align 8
global notimpl_singleton
notimpl_singleton:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq notimpl_type         ; ob_type

;; ============================================================================
;; EllipsisType and Ellipsis singleton
;; ============================================================================

section .text
;; ============================================================================
;; ellipsis_repr(PyObject *self) -> PyObject*
;; ============================================================================
DEF_FUNC_BARE_LOCAL ellipsis_repr
    lea rdi, [rel ellipsis_repr_str]
    jmp str_from_cstr
END_FUNC ellipsis_repr

section .rodata
ellipsis_name_str: db "ellipsis", 0
ellipsis_repr_str: db "Ellipsis", 0

section .data
; EllipsisType type object
align 8
global ellipsis_type
ellipsis_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq ellipsis_name_str    ; tp_name
    dq PyObject_size        ; tp_basicsize
    dq 0                    ; tp_dealloc (never deallocated)
    dq ellipsis_repr        ; tp_repr
    dq ellipsis_repr        ; tp_str
    dq 0                    ; tp_hash
    dq 0                    ; tp_call
    dq 0                    ; tp_getattr
    dq 0                    ; tp_setattr
    dq 0                    ; tp_richcompare
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq singleton_type_call                     ; tp_new
    dq 0                    ; tp_as_number
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    dq 0                    ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_FINAL      ; tp_flags
    dq 0                    ; tp_bases
    dq 0                    ; tp_traverse
    dq 0                    ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Ellipsis singleton - immortal object, never freed
align 8
global ellipsis_singleton
ellipsis_singleton:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq ellipsis_type        ; ob_type

;; ============================================================================
;; The __new__ thunks for the three singleton types.
;;
;; `NoneType()`, `NotImplementedType()` and `EllipsisType()` all work, because
;; the constructor is in tp_new -- but `NoneType.__new__` resolved along the
;; MRO to object.__new__ and was refused, which is what `copy.copy` and every
;; pickle of one reach for.  One thunk apiece rather than one shared: the
;; slot called has to be the OWNER's, and there are three owners.
;; ============================================================================
section .text

extern new_from_slot

;; ============================================================================
;; none_method_new(args, nargs) -> Value    -- NoneType.__new__
;; ============================================================================
DEF_FUNC none_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel none_type]
    call new_from_slot          ; err: its 0 is this __new__'s own
    leave
    ret
END_FUNC none_method_new

;; ============================================================================
;; notimpl_method_new(args, nargs) -> Value  -- NotImplementedType.__new__
;; ============================================================================
DEF_FUNC notimpl_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel notimpl_type]
    call new_from_slot          ; err: its 0 is this __new__'s own
    leave
    ret
END_FUNC notimpl_method_new

;; ============================================================================
;; ellipsis_method_new(args, nargs) -> Value  -- EllipsisType.__new__
;; ============================================================================
DEF_FUNC ellipsis_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel ellipsis_type]
    call new_from_slot          ; err: its 0 is this __new__'s own
    leave
    ret
END_FUNC ellipsis_method_new
