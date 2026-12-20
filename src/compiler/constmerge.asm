; constmerge.asm - one object for equal constants
;
; CPython keeps a dict per compilation from a constant's KEY to the one object
; that stands for it (merge_consts_recursive in compile.c), so that equal
; constants share a co_consts slot within a code object and an identity across
; the code objects of one module.  This is that dict.
;
; The key has to tell apart what == does not: 1, 1.0 and True, 0.0 and -0.0,
; and the same inside a tuple.  It is
;
;   int, str, None, ...     itself
;   bytes, bool             (type, value); a bare bytes key could be compared
;                           with a str one, which is a warning under -b
;   float                   (type, its bits)
;   complex                 (type, the bits of each half)
;   tuple                   a tuple of its items' keys
;   frozenset               (type, a frozenset of its items' keys)
;   anything else           (type, address)

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "compiler.inc"
%include "threadstate.inc"

extern tuple_new
extern dict_new
extern dict_get
extern dict_set
extern obj_decref
extern val_from_i64
extern set_new_of_type
extern set_add
extern float_type
extern int_type
extern str_type
extern bytes_type
extern bool_type
extern tuple_type
extern frozenset_type
extern complex_type
extern none_type
extern ellipsis_type

; How deeply constants may nest and still be merged.  Hashing and comparing a
; key recurse with it.
CM_MAX_NEST equ 100

section .text

;; ============================================================================
;; cm_own_key(rdi = Value) -> eax = 1 when a constant is its own key
;; ============================================================================
DEF_FUNC_BARE_LOCAL cm_own_key
    V_TEST_PTR rdi, rax
    ja .ok_imm
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .ok_yes
    IS_TYPE rax, int_type
    je .ok_yes
    IS_TYPE rax, none_type
    je .ok_yes
    IS_TYPE rax, ellipsis_type
    je .ok_yes
.ok_no:
    xor eax, eax
    ret
.ok_imm:
    V_IS_FLOAT rdi, rax
    jb .ok_no
.ok_yes:
    mov eax, 1
    ret
END_FUNC cm_own_key

;; ============================================================================
;; cm_key(rdi = Value, esi = nesting depth) -> rax = its key, or 0
;; Returns: owned
;; Fails: 0
;; 0 with nothing pending is a constant too deeply nested to merge.
;; ============================================================================
CMK_VAL   equ 8
CMK_DEPTH equ 16
CMK_KEY   equ 24
CMK_SET   equ 32
CMK_FRAME equ 40            ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL cm_key, CMK_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - CMK_VAL], rdi
    mov [rbp - CMK_DEPTH], rsi
    call cm_own_key
    test eax, eax
    jnz .cmk_self
    mov rdi, [rbp - CMK_VAL]
    V_TEST_PTR rdi, rax
    ja .cmk_float
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    je .cmk_tuple
    IS_TYPE rax, frozenset_type
    je .cmk_frozenset
    IS_TYPE rax, complex_type
    je .cmk_complex
    IS_TYPE rax, float_type
    je .cmk_float

    ; (type, value), or (type, address).
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .cmk_fail
    mov [rbp - CMK_KEY], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rdi, [rbp - CMK_VAL]
    mov rax, [rdi + PyObject.ob_type]
    INCREF rax
    mov [rbx], rax
    IS_TYPE rax, bytes_type
    je .cmk_by_value
    IS_TYPE rax, bool_type
    je .cmk_by_value
    call val_from_i64
    mov [rbx + 8], rax
    jmp .cmk_have
.cmk_by_value:
    INCREF rdi
    mov [rbx + 8], rdi
    jmp .cmk_have

.cmk_float:
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .cmk_fail
    mov [rbp - CMK_KEY], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    lea rax, [rel float_type]
    INCREF rax
    mov [rbx], rax
    mov rdi, [rbp - CMK_VAL]
    extern float_to_f64
    call float_to_f64
    movq rdi, xmm0              ; its bits, wherever it is kept
    ucomisd xmm0, xmm0
    jnp .cmk_float_bits
    mov rdi, [rbp - CMK_VAL]    ; a NaN equals only itself: its address,
    not rdi                     ; turned into the bits of no other float
.cmk_float_bits:
    call val_from_i64
    mov [rbx + 8], rax
    jmp .cmk_have

.cmk_complex:
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .cmk_fail
    mov [rbp - CMK_KEY], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    lea rax, [rel complex_type]
    INCREF rax
    mov [rbx], rax
    mov rdi, [rbp - CMK_VAL]
    mov rdi, [rdi + PyComplexObject.cval_real]
    call val_from_i64
    mov [rbx + 8], rax
    mov rdi, [rbp - CMK_VAL]
    mov rdi, [rdi + PyComplexObject.cval_imag]
    call val_from_i64
    mov [rbx + 16], rax
    jmp .cmk_have

.cmk_tuple:
    ; A tuple of nothing but ints and strs, which co_names always is, is its
    ; own key.
    mov r12, [rdi + PyTupleObject.ob_size]
    mov rbx, [rdi + PyTupleObject.ob_item]
    xor r13d, r13d
.cmk_plain:
    cmp r13, r12
    jae .cmk_self
    mov rdi, [rbx + r13*8]
    call cm_own_key
    inc r13
    test eax, eax
    jnz .cmk_plain

    cmp qword [rbp - CMK_DEPTH], CM_MAX_NEST
    jae .cmk_fail
    mov rdi, r12
    call tuple_new
    test rax, rax
    jz .cmk_fail
    mov [rbp - CMK_KEY], rax
    xor r13d, r13d
.cmk_item:
    cmp r13, r12
    jae .cmk_have
    mov rdi, [rbx + r13*8]
    mov rsi, [rbp - CMK_DEPTH]
    inc rsi
    call cm_key
    ERR_NULL .cmk_drop
    mov rcx, [rbp - CMK_KEY]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + r13*8], rax
    inc r13
    jmp .cmk_item

.cmk_frozenset:
    cmp qword [rbp - CMK_DEPTH], CM_MAX_NEST
    jae .cmk_fail
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .cmk_fail
    mov [rbp - CMK_KEY], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    lea rax, [rel frozenset_type]
    INCREF rax
    mov [rbx], rax
    lea rdi, [rel frozenset_type]
    call set_new_of_type
    test rax, rax
    jz .cmk_drop
    mov [rbx + 8], rax
    mov [rbp - CMK_SET], rax
    mov rdi, [rbp - CMK_VAL]
    mov r12, [rdi + PySetObject.capacity]
    mov rbx, [rdi + PySetObject.entries]
.cmk_member:
    dec r12
    js .cmk_have
    mov rdi, [rbx + SET_ENTRY_KEY]
    add rbx, SET_ENTRY_SIZE
    test rdi, rdi
    jz .cmk_member
    mov rsi, [rbp - CMK_DEPTH]
    inc rsi
    call cm_key
    ERR_NULL .cmk_drop
    mov r13, rax
    mov rdi, [rbp - CMK_SET]
    mov rsi, rax
    call set_add                ; err: tested once the key is released
    push rax
    sub rsp, 8
    mov rdi, r13
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .cmk_member

.cmk_drop:
    mov rdi, [rbp - CMK_KEY]
    call obj_decref
.cmk_fail:
    xor eax, eax
    jmp .cmk_ret
.cmk_self:
    mov rax, [rbp - CMK_VAL]
    INCREF_V rax, rcx
    jmp .cmk_ret
.cmk_have:
    mov rax, [rbp - CMK_KEY]
.cmk_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cm_key

;; ============================================================================
;; comp_merge_const(rdi = Comp *c, rsi = a constant, borrowed)
;;   -> rax = the Value that stands for it, borrowed
;;
;; Either the constant itself or an equal one met earlier, which Comp.const_cache
;; keeps alive until comp_free.  The items of a tuple are merged first, in
;; place.  A constant that cannot be keyed stands for itself, and so does every
;; constant once memory has run out: nothing here is an error.
;; ============================================================================
CMC_VAL   equ 8
CMC_KEY   equ 16
CMC_RES   equ 24
CMC_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC comp_merge_const, CMC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - CMC_VAL], rsi
    V_TEST_PTR rsi, rax
    ja .cmc_self
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .cmc_look
    IS_TYPE rax, bytes_type
    je .cmc_look
    IS_TYPE rax, int_type
    je .cmc_look
    IS_TYPE rax, float_type
    je .cmc_look
    IS_TYPE rax, complex_type
    je .cmc_look
    IS_TYPE rax, frozenset_type
    je .cmc_look
    IS_TYPE rax, tuple_type
    jne .cmc_self               ; a singleton, or code

    ; The items of a tuple.  The stack floor stands in for a depth: this is
    ; the one recursion here that a key's own limit does not bound.
    cmp rsp, [gs:ThreadState.eval_stack_floor]
    jb .cmc_self
    mov r12, [rsi + PyTupleObject.ob_size]
    mov r13, [rsi + PyTupleObject.ob_item]
.cmc_item:
    dec r12
    js .cmc_look
    mov rdi, rbx
    mov rsi, [r13 + r12*8]
    call comp_merge_const
    mov rdi, [r13 + r12*8]
    cmp rax, rdi
    je .cmc_item
    INCREF_V rax, rcx
    mov [r13 + r12*8], rax
    DECREF_V rdi, rcx
    jmp .cmc_item

.cmc_look:
    cmp qword [rbx + Comp.const_cache], 0
    jne .cmc_have_dict
    call dict_new
    test rax, rax
    jz .cmc_clear
    mov [rbx + Comp.const_cache], rax
.cmc_have_dict:
    mov rdi, [rbp - CMC_VAL]
    xor esi, esi
    call cm_key
    ERR_NULL .cmc_clear         ; cleared there, and the constant not merged
    mov [rbp - CMC_KEY], rax
    mov rdi, [rbx + Comp.const_cache]
    mov rsi, rax
    call dict_get               ; err: cleared with the rest below
    mov [rbp - CMC_RES], rax
    test rax, rax
    jz .cmc_first
    mov rdi, rax
    DECREF_V rdi, rcx           ; the cache still holds it
    jmp .cmc_drop_key
.cmc_first:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .cmc_keep
    mov rdi, [rbx + Comp.const_cache]
    mov rsi, [rbp - CMC_KEY]
    mov rdx, [rbp - CMC_VAL]
    call dict_set               ; err: cleared below
.cmc_keep:
    mov rax, [rbp - CMC_VAL]
    mov [rbp - CMC_RES], rax
.cmc_drop_key:
    mov rdi, [rbp - CMC_KEY]
    DECREF_V rdi, rcx
    call cm_clear
    mov rax, [rbp - CMC_RES]
    jmp .cmc_ret

.cmc_clear:
    call cm_clear
.cmc_self:
    mov rax, [rbp - CMC_VAL]
.cmc_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC comp_merge_const

;; ============================================================================
;; comp_merge_owned(rdi = Comp *c, rsi = an object, owned)
;;   -> rax = the object that stands for it
;; Returns: owned
;; comp_merge_const for a caller that holds a reference: it is exchanged for
;; one to whatever comes back.
;; ============================================================================
DEF_FUNC comp_merge_owned, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rsi
    call comp_merge_const
    cmp rax, rbx
    je .cmo_done
    INCREF_V rax, rcx
    xchg rbx, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rax, rbx
.cmo_done:
    pop rbx
    leave
    ret
END_FUNC comp_merge_owned

;; ============================================================================
;; cm_clear() -> nothing
;; Drop a pending exception: a constant that could not be merged is not the
;; program's error.
;; ============================================================================
DEF_FUNC_LOCAL cm_clear
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .cc_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.cc_done:
    leave
    ret
END_FUNC cm_clear
