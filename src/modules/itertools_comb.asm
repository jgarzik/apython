; itertools_comb.asm - itertools' combinatoric iterators: product,
; permutations, combinations and combinations_with_replacement.
;
; Each is a set of indices into tuples it made of its inputs, and an advance
; function that moves them on.  Everything from the indices to the result is
; done under the object's lock and calls no user code.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "clinic.inc"
%include "itertools.inc"

extern mem_fits
extern mem_fits_values
extern it_build
extern it_clear
extern it_dealloc
extern it_int
extern it_iter_self
extern it_n
extern it_pair
extern it_pickle_warn
extern it_reduce
extern it_state
extern it_take
extern it_traverse
extern it_tuple1
extern obj_decref
extern type_type

extern ap_free
extern ap_malloc
extern clinic_bind
extern exc_MemoryError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern set_exception
extern tuple_from_iterable
extern tuple_new
extern tuple_type
extern val_from_i64
extern value_type

CB_POOL    equ IT_SLOT(0)       ; what is chosen from, a tuple; product: a tuple
                                ; of those, one for each place
CB_R       equ ItObj.x          ; how many are chosen
CB_STARTED equ ItObj.y          ; the indices stand for a result already given
CB_STOPPED equ ItObj.z
CB_PERM    equ ItObj.w          ; 1 for permutations, whose .buf is in two parts
; .buf has an index for each of the CB_R places.  permutations has one for each
; of the pool's items, the first CB_R being the result's, and after them CB_R
; counts of the swaps left at each place.

CB_MAX_INT64 equ 1 << 48        ; no such array can be had

section .text

;; cb_buffer(rdi = how many int64) -> rax = an array of them, all 0
;; Fails: 0
DEF_FUNC_LOCAL cb_buffer
    push rbx
    push r12
    mov rbx, rdi
    mov rax, CB_MAX_INT64
    cmp rdi, rax
    jae .too_many
    lea rdi, [rdi*8 + 8]
    call mem_fits
    ERR_NULL .out
    call ap_malloc
    xor ecx, ecx
.zero:
    cmp rcx, rbx
    jae .out
    mov qword [rax + rcx*8], 0
    inc rcx
    jmp .zero
.out:
    pop r12
    pop rbx
    leave
    ret
.too_many:
    SET_EXC exc_MemoryError_type, ""
    xor eax, eax
    jmp .out
END_FUNC cb_buffer

;; cb_make(rdi = the class, rsi = the pool whose reference it takes, rdx = r,
;;   rcx = how many int64) -> rax = an instance, its .buf all 0
;; Fails: 0
CBM_POOL  equ 8
CBM_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL cb_make, CBM_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - CBM_POOL], rsi
    mov r12, rdx
    mov r13, rcx
    mov rdi, rcx
    call cb_buffer
    ERR_NULL .fail
    push rax
    push rax
    mov rdi, rbx
    lea rsi, [rbp - CBM_POOL]
    mov edx, 1
    call it_build
    pop rcx
    pop rcx
    mov [rax + ItObj.buf], rcx
    mov [rax + ItObj.nbuf], r13
    mov [rax + CB_R], r12
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rdi, [rbp - CBM_POOL]
    call obj_decref
    xor eax, eax
    jmp .out
END_FUNC cb_make

;; itertools_product_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
PN_NARGS  equ 8
PN_POOLS  equ 16
PN_REPEAT equ 24
PN_FRAME  equ 24                ; + 5 pushes = 64, 16-aligned
DEF_FUNC_LOCAL itertools_product_new, PN_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, 1
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .have_repeat
    mov rsi, [rax + PyTupleObject.ob_size]
    sub r13, rsi
    lea rdi, [r12 + r13*8]      ; the keywords alone, as CPython passes them on
    lea rdx, [rel it_spec_product]
    lea rcx, [rbp - PN_REPEAT]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - PN_REPEAT]
    test rdi, rdi
    jz .have_repeat
    call it_n
    ERR_M1 .fail
    mov r14, rax
    test rax, rax
    js .negative
.have_repeat:
    test r14, r14
    cmovz r13, r14
    mov rax, r13
    mul r14
    jo .too_large
    mov rcx, 0x7fffffffffffffff / 8
    cmp rax, rcx
    ja .too_large
    mov rcx, CB_MAX_INT64
    cmp rax, rcx
    jae .no_memory
    mov r14, rax                ; places
    mov [rbp - PN_NARGS], r13

    mov rdi, r14
    call mem_fits_values
    ERR_NULL .fail
    call tuple_new
    mov r15, rax
    xor r13d, r13d
.pool:
    cmp r13, [rbp - PN_NARGS]
    jae .repeated
    mov rdi, [r12 + r13*8]
    call tuple_from_iterable
    ERR_NULL .drop
    mov rcx, [r15 + PyTupleObject.ob_item]
    mov [rcx + r13*8], rax
    inc r13
    jmp .pool
.repeated:
    cmp r13, r14
    jae .build
    mov rcx, [r15 + PyTupleObject.ob_item]
    mov rdx, r13
    sub rdx, [rbp - PN_NARGS]
    mov rax, [rcx + rdx*8]
    INCREF rax
    mov [rcx + r13*8], rax
    inc r13
    jmp .repeated
.build:
    mov rdi, rbx
    mov rsi, r15
    mov rdx, r14
    mov rcx, r14
    call cb_make                ; err: 0 is this function's too
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.drop:
    mov rdi, r15
    call obj_decref
    jmp .fail
.negative:
    SET_EXC exc_ValueError_type, "repeat argument cannot be negative"
    jmp .fail
.no_memory:
    SET_EXC exc_MemoryError_type, ""
    jmp .fail
.too_large:
    SET_EXC exc_OverflowError_type, "repeat argument too large"
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools_product_new

;; cb_args(rdi = args, rsi = how many, rdx = the spec, rcx = where the pool
;;   goes) -> rax = r, rdx = 1; rdx = 0 if r was not given
;; Fails: rdx = -1
CBA_OUT   equ 8
CBA_ARGS  equ 24
CBA_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cb_args, CBA_FRAME
    push rbx
    mov [rbp - CBA_OUT], rcx
    mov rbx, rdx
    lea rcx, [rbp - CBA_ARGS]
    call clinic_bind
    ERR_M1 .fail
    CMP_SYM rbx, it_spec_permutations
    je .pool                    ; which looks at r only after the iterable
    mov rdi, [rbp - CBA_ARGS + 8]
    call it_n
    ERR_M1 .fail
    mov rbx, rax
    mov rdi, [rbp - CBA_ARGS]
    call tuple_from_iterable
    ERR_NULL .fail
    mov rcx, [rbp - CBA_OUT]
    mov [rcx], rax
    jmp .given
.pool:
    mov rdi, [rbp - CBA_ARGS]
    call tuple_from_iterable
    ERR_NULL .fail
    mov rcx, [rbp - CBA_OUT]
    mov [rcx], rax
    xor edx, edx
    mov rdi, [rbp - CBA_ARGS + 8]
    test rdi, rdi
    jz .out
    IS_NONE rdi
    je .out
    extern pk_is_int
    call pk_is_int
    test eax, eax
    jz .not_int
    mov rdi, [rbp - CBA_ARGS + 8]
    call it_int                 ; err: rdx, below
    test rdx, rdx
    jnz .drop
    mov rbx, rax
.given:
    test rbx, rbx
    js .negative
    mov rax, rbx
    mov edx, 1
.out:
    pop rbx
    leave
    ret
.negative:
    SET_EXC exc_ValueError_type, "r must be non-negative"
    jmp .drop
.not_int:
    SET_EXC exc_TypeError_type, "Expected int as r"
.drop:
    mov rcx, [rbp - CBA_OUT]
    mov rdi, [rcx]
    call obj_decref
.fail:
    mov rdx, -1
    jmp .out
END_FUNC cb_args

CBN_POOL  equ 8
CBN_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned

;; itertools_combinations_new(rdi = class, rsi = args, rdx = how many) -> rax =
;;   an instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_combinations_new, CBN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel it_spec_combinations]
    lea rcx, [rbp - CBN_POOL]
    call cb_args                ; err: rdx, below
    test rdx, rdx
    js .fail
    mov r12, rax
    mov rdi, rbx
    mov rsi, [rbp - CBN_POOL]
    mov r13, [rsi + PyTupleObject.ob_size]
    mov rdx, r12
    mov rcx, r12
    call cb_make
    ERR_NULL .out
    xor ecx, ecx
    cmp r12, r13
    setg cl
    mov [rax + CB_STOPPED], rcx ; more than there are
    mov rdx, [rax + ItObj.buf]
    xor ecx, ecx
.next:
    cmp rcx, r12
    jae .out
    mov [rdx + rcx*8], rcx
    inc rcx
    jmp .next
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools_combinations_new

;; itertools_combinations_with_replacement_new(rdi = class, rsi = args, rdx =
;;   how many) -> rax = an instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_combinations_with_replacement_new, CBN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel it_spec_cwr]
    lea rcx, [rbp - CBN_POOL]
    call cb_args                ; err: rdx, below
    test rdx, rdx
    js .fail
    mov r12, rax
    mov rdi, rbx
    mov rsi, [rbp - CBN_POOL]
    mov r13, [rsi + PyTupleObject.ob_size]
    mov rdx, r12
    mov rcx, r12
    call cb_make
    ERR_NULL .out
    test r13, r13
    jnz .out
    test r12, r12
    jz .out
    mov qword [rax + CB_STOPPED], 1     ; some, of nothing
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools_combinations_with_replacement_new

;; itertools_permutations_new(rdi = class, rsi = args, rdx = how many) -> rax =
;;   an instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_permutations_new, CBN_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel it_spec_permutations]
    lea rcx, [rbp - CBN_POOL]
    call cb_args                ; err: rdx, below
    test rdx, rdx
    js .fail
    mov rsi, [rbp - CBN_POOL]
    mov r13, [rsi + PyTupleObject.ob_size]
    mov r12, rax
    test edx, edx
    cmovz r12, r13
    mov rdi, rbx
    mov rdx, r12
    lea rcx, [r12 + r13]
    mov rax, CB_MAX_INT64
    cmp r12, rax
    cmovae rcx, r12             ; and the sum cannot have wrapped round
    call cb_make
    ERR_NULL .out
    xor ecx, ecx
    cmp r12, r13
    setg cl
    mov [rax + CB_STOPPED], rcx
    mov qword [rax + CB_PERM], 1
    mov rdx, [rax + ItObj.buf]
    xor ecx, ecx
.index:
    cmp rcx, r13
    jae .indexed
    mov [rdx + rcx*8], rcx
    inc rcx
    jmp .index
.indexed:
    lea rdx, [rdx + r13*8]
    xor ecx, ecx
.count:
    cmp rcx, r12
    jae .out
    mov rsi, r13
    sub rsi, rcx
    mov [rdx + rcx*8], rsi
    inc rcx
    jmp .count
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools_permutations_new

;; ############################################################################
;; The next indices
;;
;; Each: (rdi = the iterator's .buf, rsi = r, rdx = the pool's items, rcx = how
;; many) -> eax = 1, or 0 when those were the last.  Leaves.
;; ############################################################################

;; cb_step_product(rdi, rsi, rdx, rcx) -> eax, as above
;; ABI: leaf
DEF_FUNC_BARE_LOCAL cb_step_product
.place:
    dec rsi
    js .last
    mov rcx, [rdx + rsi*8]
    mov rax, [rdi + rsi*8]
    inc rax
    cmp rax, [rcx + PyTupleObject.ob_size]
    jb .found
    mov qword [rdi + rsi*8], 0
    jmp .place
.found:
    mov [rdi + rsi*8], rax
    mov eax, 1
    ret
.last:
    xor eax, eax
    ret
END_FUNC cb_step_product

;; cb_step_combinations(rdi, rsi, rdx, rcx) -> eax, as above
;; ABI: leaf
DEF_FUNC_BARE_LOCAL cb_step_combinations
    sub rcx, rsi                ; the highest index at place i is i + this
    mov rdx, rsi
.place:
    dec rdx
    js .last
    lea rax, [rdx + rcx]
    cmp [rdi + rdx*8], rax
    je .place
    mov rax, [rdi + rdx*8]
.rest:
    inc rax
    mov [rdi + rdx*8], rax
    inc rdx
    cmp rdx, rsi
    jb .rest
    mov eax, 1
    ret
.last:
    xor eax, eax
    ret
END_FUNC cb_step_combinations

;; cb_step_cwr(rdi, rsi, rdx, rcx) -> eax, as above
;; ABI: leaf
DEF_FUNC_BARE_LOCAL cb_step_cwr
    dec rcx
    mov rdx, rsi
.place:
    dec rdx
    js .last
    mov rax, [rdi + rdx*8]
    cmp rax, rcx
    je .place
    inc rax
.rest:
    mov [rdi + rdx*8], rax
    inc rdx
    cmp rdx, rsi
    jb .rest
    mov eax, 1
    ret
.last:
    xor eax, eax
    ret
END_FUNC cb_step_cwr

;; cb_step_permutations(rdi, rsi, rdx, rcx) -> eax, as above
;; ABI: leaf
DEF_FUNC_BARE_LOCAL cb_step_permutations
    lea r8, [rdi + rcx*8]       ; the counts
.place:
    dec rsi
    js .last
    mov rax, [rdi + rsi*8]
    dec qword [r8 + rsi*8]
    jz .rotate
    mov rdx, rcx                ; swap with the count'th from the end
    sub rdx, [r8 + rsi*8]
    mov r9, [rdi + rdx*8]
    mov [rdi + rdx*8], rax
    mov [rdi + rsi*8], r9
    mov eax, 1
    ret
.rotate:                        ; back to ascending order from here on
    lea rdx, [rsi + 1]
.shift:
    cmp rdx, rcx
    jae .shifted
    mov r9, [rdi + rdx*8]
    mov [rdi + rdx*8 - 8], r9
    inc rdx
    jmp .shift
.shifted:
    mov [rdi + rcx*8 - 8], rax
    mov rdx, rcx
    sub rdx, rsi
    mov [r8 + rsi*8], rdx
    jmp .place
.last:
    xor eax, eax
    ret
END_FUNC cb_step_permutations

;; cb_next(rdi = iterator, rsi = its step function) -> rax = the next result
;; Fails: 0?
DEF_FUNC_LOCAL cb_next
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r13, rsi
    xor eax, eax
    cmp qword [rbx + CB_STOPPED], 0
    jne .out
    mov r14, [rbx + CB_POOL]    ; never replaced, but the collector empties it
    test r14, r14
    jz .out
    mov rdi, [rbx + CB_R]
    call tuple_new
    mov r12, rax

    OBJ_LOCK rbx
    cmp qword [rbx + CB_STOPPED], 0
    jne .stop
    cmp qword [rbx + CB_STARTED], 0
    jne .step
    mov qword [rbx + CB_STARTED], 1
    jmp .give
.step:
    mov rdi, [rbx + ItObj.buf]
    mov rsi, [rbx + CB_R]
    mov rdx, [r14 + PyTupleObject.ob_item]
    mov rcx, [r14 + PyTupleObject.ob_size]
    call r13
    test eax, eax
    jz .stop
.give:
    mov r8, [rbx + ItObj.buf]
    mov r9, [rbx + CB_R]
    mov r10, [r14 + PyTupleObject.ob_item]
    mov r11, [r12 + PyTupleObject.ob_item]
    xor ecx, ecx
    CMP_SYM r13, cb_step_product
    je .product
.item:
    cmp rcx, r9
    jae .whole
    mov rax, [r8 + rcx*8]
    mov rax, [r10 + rax*8]
    INCREF_V rax, rdx
    mov [r11 + rcx*8], rax
    inc rcx
    jmp .item
.product:
    cmp rcx, r9
    jae .whole
    mov rdx, [r10 + rcx*8]
    mov rax, [r8 + rcx*8]
    cmp rax, [rdx + PyTupleObject.ob_size]
    jae .stop                   ; an empty pool, which only a first result meets
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov rax, [rdx + rax*8]
    INCREF_V rax, rdx
    mov [r11 + rcx*8], rax
    inc rcx
    jmp .product
.whole:
    OBJ_UNLOCK rbx
    mov rax, r12
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.stop:
    mov qword [rbx + CB_STOPPED], 1
    OBJ_UNLOCK rbx
    mov rdi, r12
    call obj_decref
    xor eax, eax
    jmp .out
END_FUNC cb_next

%macro CB_NEXT 2
;; itertools_%1_next(rdi = iterator) -> rax = the next result
;; Fails: 0?
DEF_FUNC_BARE_LOCAL itertools_%1_next
    lea rsi, [rel %2]
    jmp cb_next
END_FUNC itertools_%1_next
%endmacro
CB_NEXT product, cb_step_product
CB_NEXT permutations, cb_step_permutations
CB_NEXT combinations, cb_step_combinations
CB_NEXT combinations_with_replacement, cb_step_cwr

;; ############################################################################
;; Pickling
;; ############################################################################

;; itertools_comb_method_sizeof(rdi = args) -> rax = how many bytes it takes
;; Fails: 0
DEF_FUNC itertools_comb_method_sizeof
    mov rdi, [rdi]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_basicsize]
    mov rcx, [rdi + ItObj.nbuf]
    lea rdi, [rax + rcx*8]
    call val_from_i64
    leave
    ret
END_FUNC itertools_comb_method_sizeof

;; cb_int_tuple(rdi = int64s, rsi = how many) -> rax = a tuple of them
DEF_FUNC_LOCAL cb_int_tuple, 8  ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call tuple_new
    mov r13, rax
.next:
    dec r12
    js .out
    mov rdi, [rbx + r12*8]
    call val_from_i64
    mov rcx, [r13 + PyTupleObject.ob_item]
    mov [rcx + r12*8], rax
    jmp .next
.out:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC cb_int_tuple

;; itertools_product_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_product_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    cmp qword [rbx + CB_STOPPED], 0
    jne .over
    xor r12d, r12d
    cmp qword [rbx + CB_STARTED], 0
    je .build
    mov rdi, [rbx + ItObj.buf]
    mov rsi, [rbx + CB_R]
    call cb_int_tuple
    mov r12, rax
.build:
    TAKE CB_POOL
    mov rsi, rax
.reduce:
    mov rdi, [rbx + PyObject.ob_type]
    mov rdx, r12
    xor ecx, ecx
    test r12, r12
    setnz cl
    call it_reduce              ; err: 0 is this function's too
.out:
    pop r12
    pop rbx
    leave
    ret
.over:
    xor r12d, r12d
    xor edi, edi
    call tuple_new
    mov rdi, rax
    call it_tuple1              ; err: passed on
    mov rsi, rax
    jmp .reduce
END_FUNC itertools_product_method_reduce

;; itertools_comb_method_reduce(rdi = args) -> rax = the pickled form, for the
;;   other three
;; Fails: 0
DEF_FUNC itertools_comb_method_reduce, 8        ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    xor r12d, r12d
    cmp qword [rbx + CB_STARTED], 0
    je .pool
    cmp qword [rbx + CB_STOPPED], 0
    jne .over
    cmp qword [rbx + CB_PERM], 0
    jne .permutations
    mov rdi, [rbx + ItObj.buf]
    mov rsi, [rbx + CB_R]
    call cb_int_tuple
    mov r12, rax
    jmp .pool
.permutations:
    mov rdi, [rbx + ItObj.buf]
    mov rsi, [rbx + ItObj.nbuf]
    sub rsi, [rbx + CB_R]
    lea r13, [rdi + rsi*8]
    call cb_int_tuple
    mov r12, rax
    mov rdi, r13
    mov rsi, [rbx + CB_R]
    call cb_int_tuple
    mov rdi, r12
    mov rsi, rax
    call it_pair
    ERR_NULL .out
    mov r12, rax
.pool:
    TAKE CB_POOL
    jmp .build
.over:
    xor edi, edi
    call tuple_new
.build:
    mov r13, rax
    mov rdi, [rbx + CB_R]
    call val_from_i64
    mov rdi, r13
    mov rsi, rax
    call it_pair                ; err: passed on
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    mov rdx, r12
    xor ecx, ecx
    test r12, r12
    setnz cl
    call it_reduce              ; err: 0 is this function's too
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_comb_method_reduce

;; cb_indices(rdi = a Value, rsi = how many, rdx = where they go, rcx = the
;;   least, r8 = the most at the first place, r9 = how that changes by place)
;;   -> eax = 1
;; Fails: 0
;;
;; Reads the indices out of a tuple.  One out of range is brought into it.
CBI_LEAST equ 8
CBI_MOST  equ 16
CBI_BY    equ 24
CBI_FRAME equ 24                ; + 5 pushes = 64, 16-aligned
DEF_FUNC_LOCAL cb_indices, CBI_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - CBI_LEAST], rcx
    mov [rbp - CBI_MOST], r8
    mov [rbp - CBI_BY], r9
    xor r14d, r14d
.next:
    cmp r14, r12
    jae .done
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + r14*8]
    call it_int                 ; err: rdx, below
    test rdx, rdx
    jnz .fail
    mov rcx, [rbp - CBI_MOST]
    cmp rax, rcx
    cmovg rax, rcx
    mov rcx, [rbp - CBI_LEAST]
    cmp rax, rcx
    cmovl rax, rcx
    mov [r13 + r14*8], rax
    mov rcx, [rbp - CBI_BY]
    add [rbp - CBI_MOST], rcx
    inc r14
    jmp .next
.done:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    jmp .out
END_FUNC cb_indices

;; cb_state(rdi = a state, rsi = how many items it must have) -> eax = 1
;; Fails: 0
DEF_FUNC_LOCAL cb_state
    V_TEST_PTR rdi, rax
    ja .refuse
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .refuse
    cmp [rdi + PyTupleObject.ob_size], rsi
    jne .refuse
    mov eax, 1
    leave
    ret
.refuse:
    SET_EXC exc_ValueError_type, "invalid arguments"
    RET_NULL
    leave
    ret
END_FUNC cb_state

;; itertools_product_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools_product_method_setstate, 8   ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, r12
    mov rsi, [rbx + CB_R]
    call cb_state
    ERR_NULL .out
    xor r13d, r13d
    mov r14, [rbx + CB_POOL]
.next:
    cmp r13, [rbx + CB_R]
    jae .ready
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + r13*8]
    call it_int                 ; err: rdx, below
    test rdx, rdx
    jnz .fail
    mov rcx, [r14 + PyTupleObject.ob_item]
    mov rcx, [rcx + r13*8]
    mov rcx, [rcx + PyTupleObject.ob_size]
    dec rcx
    js .empty
    cmp rax, rcx
    cmovg rax, rcx
    xor ecx, ecx
    test rax, rax
    cmovs rax, rcx
    mov rcx, [rbx + ItObj.buf]
    mov [rcx + r13*8], rax
    inc r13
    jmp .next
.empty:
    mov qword [rbx + CB_STOPPED], 1
    jmp .none
.ready:
    mov qword [rbx + CB_STARTED], 1
.none:
    RET_NONE
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools_product_method_setstate

%macro CB_SETSTATE 2            ; %1 = type, %2 = how the highest index changes
                                ; from place to place
;; itertools_%1_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools_%1_method_setstate
    push rbx
    push r12
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, r12
    mov rsi, [rbx + CB_R]
    call cb_state
    ERR_NULL .out
    mov r9d, %2
    mov r8, [rbx + CB_POOL]
    mov r8, [r8 + PyTupleObject.ob_size]
%if %2
    sub r8, [rbx + CB_R]
%else
    dec r8
%endif
    cmp qword [rbx + CB_STOPPED], 0
    jne .none                   ; there may be no such index
    mov rdi, r12
    mov rsi, [rbx + CB_R]
    mov rdx, [rbx + ItObj.buf]
    xor ecx, ecx
    call cb_indices
    ERR_NULL .out
    mov qword [rbx + CB_STARTED], 1
.none:
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_%1_method_setstate
%endmacro
CB_SETSTATE combinations, 1
CB_SETSTATE combinations_with_replacement, 0

;; itertools_permutations_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools_permutations_method_setstate, 8      ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, r12
    mov esi, 2
    mov edx, 2
    call it_state
    ERR_NULL .out
    mov r13, [r12 + PyTupleObject.ob_item]
    xor r14d, r14d
.tuple:
    mov r15, [r13 + r14*8]
    mov rdi, r15
    call value_type
    REQUIRE_TUPLE_TYPE rax, rcx, .not_tuple
    inc r14
    cmp r14, 2
    jb .tuple
    mov r14, [rbx + CB_POOL]
    mov r14, [r14 + PyTupleObject.ob_size]
    mov rdi, [r13]
    mov rsi, r14
    call cb_state
    ERR_NULL .out
    mov rdi, [r13 + 8]
    mov rsi, [rbx + CB_R]
    call cb_state
    ERR_NULL .out
    cmp qword [rbx + CB_STOPPED], 0
    jne .none                   ; there may be no such index
    mov rdi, [r13]
    mov rsi, r14
    mov rdx, [rbx + ItObj.buf]
    xor ecx, ecx
    lea r8, [r14 - 1]
    xor r9d, r9d
    call cb_indices
    ERR_NULL .out
    mov rdi, [r13 + 8]
    mov rsi, [rbx + CB_R]
    mov rdx, [rbx + ItObj.buf]
    lea rdx, [rdx + r14*8]
    mov ecx, 1
    mov r8, r14
    mov r9, -1
    call cb_indices
    ERR_NULL .out
    mov qword [rbx + CB_STARTED], 1
.none:
    RET_NONE
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_tuple:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "argument %d must be tuple, not %T"
    lea rdx, [r14 + 1]
    mov rcx, r15
    call exc_format
    xor eax, eax
    jmp .out
END_FUNC itertools_permutations_method_setstate

section .rodata
CLINIC_SPEC it_spec_product, "product", 0, 0, 1, 1, "repeat"
CLINIC_SPEC it_spec_combinations, "combinations", 0, 2, 2, 2, "iterable", "r"
CLINIC_SPEC it_spec_cwr, "combinations_with_replacement", 0, 2, 2, 2, "iterable", "r"
CLINIC_SPEC it_spec_permutations, "permutations", 0, 1, 2, 2, "iterable", "r"
NAMED_TYPE product, 1
NAMED_TYPE permutations, 1
NAMED_TYPE combinations, 1
NAMED_TYPE combinations_with_replacement, 1
