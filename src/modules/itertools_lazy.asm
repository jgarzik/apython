; itertools_lazy.asm - itertools' iterators over other iterators, and tee.
;
; Their layout and the it_ helpers are in itertoolscore.asm.  Each __next__
; takes from its inputs in the order CPython's does, which programs can see.
; A __next__ that calls user code ends through itertools_stop.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "clinic.inc"
%include "itertools.inc"

extern it_args
extern it_build
extern it_call1
extern it_call2
extern it_clear
extern it_dealloc
extern it_index
extern it_iter_self
extern it_n
extern it_next
extern it_pair
extern it_pickle_warn
extern it_predicate
extern it_reduce
extern it_state
extern it_steal_tuple
extern it_swap
extern it_take
extern it_take_or_none
extern it_traverse
extern itertools_stop
extern obj_decref
extern type_type

extern call_iternext
extern clinic_bind
extern exc_OverflowError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern it_wrong_type
extern get_iterator
extern list_append
extern list_append_steal
extern list_new
extern list_type
extern obj_as_c_long
extern obj_binary_op
extern obj_call_n
extern obj_is_true
extern obj_richcompare_bool
extern set_exception
extern str_vformat
extern tuple_from_iterable
extern tuple_new
extern tuple_type
extern type_is_subtype
extern val_from_i64
extern value_type

section .text

;; it_pair_slots(rdi = iterator, rsi, rdx = two slots) -> rax = a tuple of them
;; Fails: 0
IPS_SECOND equ 8
IPS_FRAME  equ 8                ; + 1 push = 16, 16-aligned
DEF_FUNC it_pair_slots, IPS_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - IPS_SECOND], rdx
    call it_take_or_none
    mov rdi, rbx
    mov rsi, [rbp - IPS_SECOND]
    mov rbx, rax
    call it_take_or_none
    mov rdi, rbx
    mov rsi, rax
    call it_pair                ; err: 0 is this function's too
    pop rbx
    leave
    ret
END_FUNC it_pair_slots

;; it_truth(rdi = a Value whose reference it takes) -> rax = 1 if it is true,
;;   else 0
;; Fails: -1
DEF_FUNC_LOCAL it_truth
    push rbx
    push r12
    mov rbx, rdi
    call obj_is_true            ; err: -1 is this function's too
    mov r12, rax
    DECREF_V rbx, rcx
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_truth

;; it_optional(rdi = a parameter, 0 if it was not given) -> rax = it, owned, or
;;   0 for None
DEF_FUNC_BARE_LOCAL it_optional
    xor eax, eax
    IS_NONE rdi
    je .out
    mov rax, rdi
    test rdi, rdi
    jz .out
    INCREF_V rax, rcx
.out:
    ret
END_FUNC it_optional

;; ############################################################################
;; Types of a function and an iterator
;; ############################################################################

FI_FUNC equ IT_SLOT(0)
FI_IT   equ IT_SLOT(1)

%macro FUNC_AND_ITER 1
;; itertools_%1_new(rdi = class, rsi = args, rdx = how many) -> rax = an instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_%1_new, IN_FRAME   ; lint: callee-saved
    IT_POSITIONAL %1, 2, 2
    mov rdi, [r12 + ARG1]
    call get_iterator
    ERR_NULL .fail
    mov [rbp - IN_SLOTS + 8], rax
    mov rax, [r12]
    INCREF_V rax, rcx
    mov [rbp - IN_SLOTS], rax
    IT_BUILD IN_SLOTS, 2
    IT_NEW_OUT
END_FUNC itertools_%1_new

;; itertools_%1_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_%1_method_reduce, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    PAIR FI_FUNC, FI_IT
    mov rsi, rax
%ifnum IT_HAS_FLAG
    mov rdx, V_INT(0)
    cmp qword [rbx + ItObj.x], 0
    je .flag
    mov rdx, V_INT(1)
.flag:
    mov ecx, 1
%else
    xor ecx, ecx
%endif
    mov rdi, [rbx + PyObject.ob_type]
    call it_reduce              ; err: 0 is this function's too
.out:
    pop rbx
    leave
    ret
END_FUNC itertools_%1_method_reduce
%endmacro

%define IT_HAS_FLAG 1
FUNC_AND_ITER dropwhile
FUNC_AND_ITER takewhile
%undef IT_HAS_FLAG
FUNC_AND_ITER starmap
FUNC_AND_ITER filterfalse

;; itertools_flag_setstate(rdi = args) -> rax = None; dropwhile's and
;;   takewhile's __setstate__
;; Fails: 0
DEF_FUNC itertools_flag_setstate
    push rbx
    push r12
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, r12
    call obj_is_true
    ERR_M1 .fail
    mov [rbx + ItObj.x], rax
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools_flag_setstate

;; itertools_dropwhile_next(rdi = dropwhile) -> rax = the next item
;; Fails: 0?
DEF_FUNC_LOCAL itertools_dropwhile_next
    push rbx
    push r12
    mov rbx, rdi
.next:
    NEXT FI_IT
    test rax, rax
    jz .stop
    cmp qword [rbx + ItObj.x], 0
    jne .out
    mov r12, rax
    mov rdi, [rbx + FI_FUNC]    ; never replaced
    mov rsi, rax
    call it_call1
    ERR_NULL .drop
    mov rdi, rax
    call it_truth               ; err: -1 is below 0
    test rax, rax
    js .drop
    jz .start
    DECREF_V r12, rcx
    jmp .next
.start:
    mov qword [rbx + ItObj.x], 1
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    DECREF_V r12, rcx
.stop:
    call itertools_stop
    jmp .out
END_FUNC itertools_dropwhile_next

;; itertools_takewhile_next(rdi = takewhile) -> rax = the next item
;; Fails: 0?
DEF_FUNC_LOCAL itertools_takewhile_next
    push rbx
    push r12
    mov rbx, rdi
    xor eax, eax
    cmp qword [rbx + ItObj.x], 0
    jne .out
    NEXT FI_IT
    test rax, rax
    jz .stop
    mov r12, rax
    mov rdi, [rbx + FI_FUNC]
    mov rsi, rax
    call it_call1
    ERR_NULL .drop
    mov rdi, rax
    call it_truth               ; err: -1 is below 0
    test rax, rax
    js .drop
    jz .ended
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.ended:
    mov qword [rbx + ItObj.x], 1
.drop:
    DECREF_V r12, rcx
.stop:
    call itertools_stop
    jmp .out
END_FUNC itertools_takewhile_next

;; itertools_filterfalse_next(rdi = filterfalse) -> rax = the next item
;; Fails: 0?
DEF_FUNC_LOCAL itertools_filterfalse_next
    push rbx
    push r12
    mov rbx, rdi
.next:
    NEXT FI_IT
    test rax, rax
    jz .stop
    mov r12, rax
    mov rdi, [rbx + FI_FUNC]
    mov rsi, rax
    call it_predicate           ; err: -1 is below 0
    test rax, rax
    js .drop
    jz .found
    DECREF_V r12, rcx
    jmp .next
.found:
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    DECREF_V r12, rcx
.stop:
    call itertools_stop
    jmp .out
END_FUNC itertools_filterfalse_next

;; itertools_starmap_next(rdi = starmap) -> rax = the next result
;; Fails: 0?
DEF_FUNC_LOCAL itertools_starmap_next
    push rbx
    push r12
    mov rbx, rdi
    NEXT FI_IT
    test rax, rax
    jz .stop
    mov r12, rax
    V_TEST_PTR rax, rcx
    ja .convert
    IS_OBJ_TYPE rax, tuple_type
    je .call
.convert:
    mov rdi, r12
    call tuple_from_iterable    ; err: 0 below
    xchg rax, r12
    DECREF_V rax, rcx
    test r12, r12
    jz .stop
.call:
    mov rdi, [rbx + FI_FUNC]
    mov rsi, [r12 + PyTupleObject.ob_item]
    mov rdx, [r12 + PyTupleObject.ob_size]
    call obj_call_n             ; err: 0 below
    xchg rax, r12
    DECREF_V rax, rcx
    mov rax, r12
    test rax, rax
    jz .stop
.out:
    pop r12
    pop rbx
    leave
    ret
.stop:
    call itertools_stop
    jmp .out
END_FUNC itertools_starmap_next

;; ############################################################################
;; compress
;; ############################################################################

CO_DATA      equ IT_SLOT(0)
CO_SELECTORS equ IT_SLOT(1)

;; itertools_compress_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_compress_new, IN_FRAME   ; lint: callee-saved
    IT_BIND it_spec_compress, IN_SLOTS
    mov rdi, [rbp - IN_SLOTS]
    call get_iterator
    ERR_NULL .fail
    mov [rbp - IN_SLOTS], rax
    mov rdi, [rbp - IN_SLOTS + 8]
    call get_iterator
    ERR_NULL .drop
    mov [rbp - IN_SLOTS + 8], rax
    IT_BUILD IN_SLOTS, 2
    IT_NEW_OUT
.drop:
    mov rdi, [rbp - IN_SLOTS]
    call obj_decref
    jmp .fail
END_FUNC itertools_compress_new

;; itertools_compress_next(rdi = compress) -> rax = the next item
;; Fails: 0?
DEF_FUNC_LOCAL itertools_compress_next
    push rbx
    push r12
    mov rbx, rdi
.next:
    NEXT CO_DATA
    test rax, rax
    jz .out
    mov r12, rax
    NEXT CO_SELECTORS
    test rax, rax
    jz .drop
    mov rdi, rax
    call it_truth               ; err: -1 is below 0
    test rax, rax
    js .drop
    jnz .found
    DECREF_V r12, rcx
    jmp .next
.found:
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    DECREF_V r12, rcx
    call itertools_stop
    jmp .out
END_FUNC itertools_compress_next

;; itertools_compress_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_compress_method_reduce, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    PAIR CO_DATA, CO_SELECTORS
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    xor ecx, ecx
    call it_reduce              ; err: 0 is this function's too
.out:
    pop rbx
    leave
    ret
END_FUNC itertools_compress_method_reduce

;; ############################################################################
;; cycle
;; ############################################################################

CY_IT    equ IT_SLOT(0)         ; 0 once it has run out
CY_SAVED equ IT_SLOT(1)         ; what it gave, a list
CY_INDEX equ ItObj.x            ; the next of .saved to give
CY_AGAIN equ ItObj.y            ; 1: .saved is whole already

;; itertools_cycle_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_cycle_new, IN_FRAME   ; lint: callee-saved
    IT_POSITIONAL cycle, 1, 1
    mov rdi, [r12]
    call get_iterator
    ERR_NULL .fail
    mov [rbp - IN_SLOTS], rax
    xor edi, edi
    call list_new
    mov [rbp - IN_SLOTS + 8], rax
    IT_BUILD IN_SLOTS, 2
    IT_NEW_OUT
END_FUNC itertools_cycle_new

;; itertools_cycle_next(rdi = cycle) -> rax = the next item
;; Fails: 0?
DEF_FUNC_LOCAL itertools_cycle_next
    push rbx
    push r12
    mov rbx, rdi
    cmp qword [rbx + CY_IT], 0
    je .again
    NEXT CY_IT
    test rax, rax
    jz .ended
    cmp qword [rbx + CY_AGAIN], 0
    jne .out
    mov r12, rax
    TAKE CY_SAVED
    test rax, rax
    jz .give
    push rax
    push rax
    mov rdi, rax
    mov rsi, r12
    call list_append            ; err: refused only while the list is sorted
    pop rdi
    pop rdi
    mov r8, rax
    push r8
    push r8
    call obj_decref
    pop r8
    pop r8
    test r8, r8
    jnz .drop
.give:
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    DECREF_V r12, rcx
    xor eax, eax
    jmp .out
.ended:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .out
    CLEAR CY_IT
.again:
    TAKE CY_SAVED
    mov r12, rax
    test rax, rax
    jz .out
    OBJ_LOCK2 rbx, r12
    xor eax, eax
    mov rdx, [r12 + PyListObject.ob_size]
    test rdx, rdx
    jz .have
    mov rcx, [rbx + CY_INDEX]
    cmp rcx, rdx
    jb .in_range                ; the list is ours, and a __setstate__'s too
    xor ecx, ecx
.in_range:
    mov rax, [r12 + PyListObject.ob_item]
    mov rax, [rax + rcx*8]
    inc rcx
    cmp rcx, rdx
    jb .store
    xor ecx, ecx
.store:
    mov [rbx + CY_INDEX], rcx
    INCREF_V rax, rcx
.have:
    OBJ_UNLOCK2 rbx, r12
    push rax
    push rax
    mov rdi, r12
    call obj_decref
    pop rax
    pop rax
    jmp .out
END_FUNC itertools_cycle_next

;; itertools_cycle_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_cycle_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    mov r12, [rbx + CY_AGAIN]
    TAKE CY_IT
    test rax, rax
    jnz .have_it
    mov r12d, 1
    TAKE CY_SAVED
    push rax
    push rax
    mov rdi, rax
    call get_iterator           ; err: a list has one
    pop rdi
    mov [rsp], rax
    call obj_decref
    pop rax
    mov rcx, [rbx + CY_INDEX]
    mov [rax + PyListIterObject.it_index], rcx
.have_it:
    mov rdi, rax
    call it_tuple1              ; err: passed on
    push rax
    push rax
    extern bool_true
    extern bool_false
    lea rax, [rel bool_true]
    lea rcx, [rel bool_false]
    test r12, r12
    cmovz rax, rcx
    INCREF rax
    push rax
    push rax
    TAKE_OR_NONE CY_SAVED
    pop rsi
    pop rsi
    mov rdi, rax
    call it_pair                ; err: passed on
    mov rdx, rax
    pop rsi
    pop rsi
    mov rdi, [rbx + PyObject.ob_type]
    mov ecx, 1
    call it_reduce              ; err: 0 is this function's too
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_cycle_method_reduce

;; itertools_cycle_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools_cycle_method_setstate, 8     ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, r12
    mov esi, 2
    mov edx, 2
    call it_state
    ERR_NULL .out
    mov rax, [r12 + PyTupleObject.ob_item]
    mov r13, [rax]
    mov r12, [rax + 8]
    V_TEST_PTR r13, rcx
    ja .not_list
    mov rax, [r13 + PyObject.ob_type]
    REQUIRE_LIST_TYPE rax, rcx, .not_list
    mov rdi, r12
    call it_c_int               ; err: rdx, below
    test edx, edx
    jnz .fail
    mov r12, rax
    INCREF r13
    PUT CY_SAVED, r13
    xor eax, eax
    test r12, r12
    setnz al
    mov [rbx + CY_AGAIN], rax
    mov qword [rbx + CY_INDEX], 0
    RET_NONE
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_list:
    CSTRING rdi, "argument 1 must be list, not %A"
    mov rsi, r13
    call it_wrong_type
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools_cycle_method_setstate

;; it_c_int(rdi = a Value) -> rax = it as a C int, edx = 0
;; Fails: edx = -1
DEF_FUNC it_c_int
    call obj_as_c_long          ; err: rdx, below
    test edx, edx
    jnz .out
    movsxd rcx, eax
    cmp rcx, rax
    je .out
    CSTRING rsi, "signed integer is greater than maximum"
    test rax, rax
    jns .refuse
    CSTRING rsi, "signed integer is less than minimum"
.refuse:
    lea rdi, [rel exc_OverflowError_type]
    call set_exception
    mov edx, -1
.out:
    leave
    ret
END_FUNC it_c_int

;; it_tuple1(rdi = a Value, or 0) -> rax = a tuple of it; the reference is taken
;; Fails: 0
IT1_V     equ 8
IT1_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC it_tuple1, IT1_FRAME
    mov [rbp - IT1_V], rdi
    lea rdi, [rbp - IT1_V]
    mov esi, 1
    call it_steal_tuple         ; err: 0 is this function's too
    leave
    ret
END_FUNC it_tuple1


;; ############################################################################
;; accumulate
;; ############################################################################

AC_IT      equ IT_SLOT(0)
AC_FUNC    equ IT_SLOT(1)       ; 0: add
AC_TOTAL   equ IT_SLOT(2)       ; 0 before the first item
AC_INITIAL equ IT_SLOT(3)       ; 0 for none, and once it is given

;; itertools_accumulate_new(rdi = class, rsi = args, rdx = how many) -> rax =
;;   an instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_accumulate_new, IN_FRAME   ; lint: callee-saved
    IT_BIND it_spec_accumulate, IN_ARGS
    mov rdi, [rbp - IN_ARGS]
    call get_iterator
    ERR_NULL .fail
    mov [rbp - IN_SLOTS], rax
    mov rdi, [rbp - IN_ARGS + 8]
    call it_optional
    mov [rbp - IN_SLOTS + 8], rax
    mov qword [rbp - IN_SLOTS + 16], 0
    mov rdi, [rbp - IN_ARGS + 16]
    call it_optional
    mov [rbp - IN_SLOTS + 24], rax
    IT_BUILD IN_SLOTS, 4
    IT_NEW_OUT
END_FUNC itertools_accumulate_new

;; itertools_accumulate_next(rdi = accumulate) -> rax = the next total
;; Fails: 0?
DEF_FUNC_LOCAL itertools_accumulate_next, 8     ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    cmp qword [rbx + AC_INITIAL], 0
    je .item
    TAKE AC_INITIAL
    mov r12, rax
    CLEAR AC_INITIAL
    test r12, r12
    jnz .keep
.item:
    NEXT AC_IT
    test rax, rax
    jz .out
    mov r12, rax
    TAKE AC_TOTAL
    test rax, rax
    jz .keep
    mov r13, rax
    mov rdi, [rbx + AC_FUNC]    ; never replaced
    test rdi, rdi
    jz .add
    mov rsi, rax
    mov rdx, r12
    call it_call2               ; err: 0 below
    jmp .have
.add:
    mov rdi, rax
    mov rsi, r12
    xor edx, edx                ; NB_ADD
    call obj_binary_op          ; err: 0 below
.have:
    xchg r12, rax
    DECREF_V rax, rcx
    DECREF_V r13, rcx
    test r12, r12
    jz .stop
.keep:
    mov rax, r12
    INCREF_V rax, rcx
    PUT AC_TOTAL, rax
    mov rax, r12
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.stop:
    call itertools_stop
    jmp .out
END_FUNC itertools_accumulate_next

;; itertools_accumulate_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
;;
;; A first value, or a total of None, which pickle would take for no state, is
;; put back in front of the input.
DEF_FUNC itertools_accumulate_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    TAKE AC_INITIAL
    test rax, rax
    jz .started
    mov rdi, rax
    mov rsi, rbx
    call ac_chain_back          ; err: passed on
    mov rdi, rax
    call ac_pair_func           ; err: passed on
    mov rsi, rax
    LOAD_NONE rdx
    jmp .state
.started:
    TAKE AC_TOTAL
    IS_NONE rax
    je .none_total
    mov r12, rax
    TAKE_OR_NONE AC_IT
    mov rdi, rax
    call ac_pair_func           ; err: passed on
    mov rsi, rax
    mov rdx, r12
    test rdx, rdx
    jnz .state
    LOAD_NONE rdx
.state:
    mov rdi, [rbx + PyObject.ob_type]
    mov ecx, 1
    call it_reduce              ; err: 0 is this function's too
.out:
    pop r12
    pop rbx
    leave
    ret
.none_total:                    ; islice(type(chain((None,), it), func), 1, None)
    mov rdi, rax
    mov rsi, rbx
    call ac_chain_back          ; err: passed on
    mov rdi, rax
    call ac_pair_func
    ERR_NULL .out
    mov r12, rax
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, [rax + PyTupleObject.ob_item]
    mov edx, 2
    call obj_call_n             ; err: passed on
    xchg rax, r12
    mov rdi, rax
    call obj_decref
    mov rdi, r12
    mov rsi, V_INT(1)
    LOAD_NONE rdx
    call it_tuple3              ; err: passed on
    mov rsi, rax
    extern itertools_islice_type
    lea rdi, [rel itertools_islice_type]
    xor ecx, ecx
    call it_reduce              ; err: 0 is this function's too
    jmp .out
END_FUNC itertools_accumulate_method_reduce

;; ac_chain_back(rdi = a Value whose reference it takes, rsi = an accumulate)
;;   -> rax = chain((value,), the accumulate's iterator)
;; Fails: 0
ACB_SLOTS equ 16
ACB_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ac_chain_back, ACB_FRAME
    push rbx
    push r12
    mov rbx, rsi
    call it_tuple1              ; err: passed on
    mov r12, rax
    TAKE_OR_NONE AC_IT
    mov rdi, r12
    mov rsi, rax
    call it_pair
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    call get_iterator           ; err: a tuple has one
    mov [rbp - ACB_SLOTS], rax
    mov qword [rbp - ACB_SLOTS + 8], 0
    mov rdi, rbx
    call obj_decref
    lea rdi, [rel itertools_chain_type]
    lea rsi, [rbp - ACB_SLOTS]
    mov edx, 2
    call it_build
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC ac_chain_back

;; ac_pair_func(rdi = a Value whose reference it takes, or 0, rbx = an
;;   accumulate) -> rax = (it, the function)
;; Fails: 0
DEF_FUNC_LOCAL ac_pair_func, 8  ; lint: callee-saved
    push r12                    ; + 1 push = 16, 16-aligned
    mov r12, rdi
    TAKE_OR_NONE AC_FUNC
    mov rdi, r12
    mov rsi, rax
    call it_pair                ; err: 0 is this function's too
    pop r12
    leave
    ret
END_FUNC ac_pair_func

;; itertools_accumulate_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools_accumulate_method_setstate
    push rbx
    push r12
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    INCREF_V r12, rcx
    PUT AC_TOTAL, r12
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_accumulate_method_setstate

;; it_tuple3(rdi, rsi, rdx = Values, or 0) -> rax = a tuple of them; the
;;   references are taken
;; Fails: 0
IT3_V     equ 24
IT3_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC it_tuple3, IT3_FRAME
    mov [rbp - IT3_V], rdi
    mov [rbp - IT3_V + 8], rsi
    mov [rbp - IT3_V + 16], rdx
    lea rdi, [rbp - IT3_V]
    mov esi, 3
    call it_steal_tuple         ; err: 0 is this function's too
    leave
    ret
END_FUNC it_tuple3

;; ############################################################################
;; chain
;; ############################################################################

CH_SOURCE equ IT_SLOT(0)        ; the iterator of iterables; 0 when done
CH_ACTIVE equ IT_SLOT(1)        ; the one being read, or 0

;; itertools_chain_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_chain_new, IN_FRAME   ; lint: callee-saved
    IT_POSITIONAL chain, 0, 0x7fffffff
    mov rdi, r13
    call tuple_new
    xor ecx, ecx
    mov rdx, [rax + PyTupleObject.ob_item]
.next:
    cmp rcx, r13
    jae .filled
    mov rsi, [r12 + rcx*8]
    INCREF_V rsi, rdi
    mov [rdx + rcx*8], rsi
    inc rcx
    jmp .next
.filled:
    mov r12, rax
    mov rdi, rax
    call get_iterator           ; err: a tuple has one
    mov [rbp - IN_SLOTS], rax
    mov qword [rbp - IN_SLOTS + 8], 0
    mov rdi, r12
    call obj_decref
    IT_BUILD IN_SLOTS, 2
    IT_NEW_OUT
END_FUNC itertools_chain_new

;; itertools_chain_from_iterable(rdi = args: the class, an iterable) -> rax =
;;   an instance
;; Fails: 0
CFI_SLOTS equ 16
CFI_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC itertools_chain_from_iterable, CFI_FRAME
    push rbx
    mov rbx, [rdi]
    mov rdi, [rdi + ARG1]
    call get_iterator
    ERR_NULL .out
    mov [rbp - CFI_SLOTS], rax
    mov qword [rbp - CFI_SLOTS + 8], 0
    mov rdi, rbx
    lea rsi, [rbp - CFI_SLOTS]
    mov edx, 2
    call it_build
.out:
    pop rbx
    leave
    ret
END_FUNC itertools_chain_from_iterable

;; itertools_chain_next(rdi = chain) -> rax = the next item
;; Fails: 0?
DEF_FUNC_LOCAL itertools_chain_next
    push rbx
    push r12
    mov rbx, rdi
.active:
    cmp qword [rbx + CH_ACTIVE], 0
    je .source
    NEXT CH_ACTIVE
    test rax, rax
    jnz .out
    cmp qword [gs:ThreadState.current_exception], 0
    jne .out
    CLEAR CH_ACTIVE
.source:
    NEXT CH_SOURCE
    test rax, rax
    jz .done
    mov r12, rax
    mov rdi, rax
    call get_iterator           ; err: 0 below
    xchg rax, r12
    DECREF_V rax, rcx
    test r12, r12
    jz .done
    PUT CH_ACTIVE, r12
    jmp .active
.done:
    CLEAR CH_SOURCE
    call itertools_stop
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_chain_next

;; itertools_chain_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_chain_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    xor r12d, r12d
    TAKE CH_SOURCE
    test rax, rax
    jz .build
    mov r12, rax
    TAKE CH_ACTIVE
    mov rdi, r12
    test rax, rax
    jz .alone
    mov rsi, rax
    call it_pair                ; err: passed on
    jmp .state
.alone:
    call it_tuple1              ; err: passed on
.state:
    mov r12, rax
    test rax, rax
    jz .out
.build:
    xor edi, edi
    call tuple_new
    mov rsi, rax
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
END_FUNC itertools_chain_method_reduce

;; it_is_iterator(rdi = a Value) -> eax = 1 if it has a __next__, else 0
DEF_FUNC_LOCAL it_is_iterator
    call value_type
    cmp qword [rax + PyTypeObject.tp_iternext], 0
    setne al
    movzx eax, al
    leave
    ret
END_FUNC it_is_iterator

;; itertools_chain_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools_chain_method_setstate, 8     ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, r12
    mov esi, 1
    mov edx, 2
    call it_state
    ERR_NULL .out
    mov rcx, [r12 + PyTupleObject.ob_item]
    xor r13d, r13d
    cmp qword [r12 + PyTupleObject.ob_size], 2
    mov r12, [rcx]
    jb .have_both
    mov r13, [rcx + 8]
.have_both:
    mov rdi, r12
    call it_is_iterator
    test eax, eax
    jz .refuse
    test r13, r13
    jz .store
    mov rdi, r13
    call it_is_iterator
    test eax, eax
    jz .refuse
    INCREF r13
.store:
    INCREF r12
    PUT CH_SOURCE, r12
    PUT CH_ACTIVE, r13
    RET_NONE
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.refuse:
    SET_EXC exc_TypeError_type, "Arguments must be iterators."
    xor eax, eax
    jmp .out
END_FUNC itertools_chain_method_setstate

;; ############################################################################
;; count
;; ############################################################################

CN_VALUE equ IT_SLOT(0)         ; the next value, when .x is not used
CN_STEP  equ IT_SLOT(1)
CN_NEXT  equ ItObj.x            ; the next value while CN_FAST is 1: an int, and
CN_FAST  equ ItObj.y            ; the step 1
CN_LAST  equ 0x7fffffffffffffff

;; it_is_number(rdi = a Value) -> eax = 1 if PyNumber_Check() says so, else 0
DEF_FUNC_LOCAL it_is_number
    extern complex_type
    extern bool_type
    V_TEST_PTR rdi, rax
    ja .yes
    mov rax, [rdi + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .yes
    IS_TYPE rax, bool_type
    je .yes
    mov rcx, [rax + PyTypeObject.tp_as_number]
    test rcx, rcx
    jz .no
    mov rdx, [rcx + PyNumberMethods.nb_index]
    or rdx, [rcx + PyNumberMethods.nb_int]
    or rdx, [rcx + PyNumberMethods.nb_float]
    jnz .yes
    mov rdi, rax
    lea rsi, [rel complex_type]
    call type_is_subtype
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC it_is_number

;; it_small_int(rdi = a Value, or 0) -> rax = it as an int64, edx = 1; edx = 0
;;   if it is not an int, or not one that small
DEF_FUNC_LOCAL it_small_int
    push rbx
    push r12
    extern int_fits_i64
    extern int_to_i64
    extern pk_is_int
    mov rbx, rdi
    test rdi, rdi
    jz .no
    call pk_is_int
    test eax, eax
    jz .no
    mov rdi, rbx
    call int_fits_i64
    test eax, eax
    jz .no
    mov rdi, rbx
    call int_to_i64
    mov edx, 1
    jmp .out
.no:
    xor edx, edx
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_small_int

;; itertools_count_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_count_new, IN_FRAME   ; lint: callee-saved
    IT_BIND it_spec_count, IN_ARGS
    mov rdi, [rbp - IN_ARGS]
    test rdi, rdi
    jnz .have_start
    mov rdi, V_INT(0)
    mov [rbp - IN_ARGS], rdi
.have_start:
    call it_is_number
    test eax, eax
    jz .refuse
    mov rdi, [rbp - IN_ARGS + 8]
    test rdi, rdi
    jnz .have_step
    mov rdi, V_INT(1)
    mov [rbp - IN_ARGS + 8], rdi
.have_step:
    call it_is_number
    test eax, eax
    jz .refuse

    xor r12d, r12d              ; whether int64s will do
    mov rdi, [rbp - IN_ARGS + 8]
    INCREF_V rdi, rcx
    mov [rbp - IN_SLOTS + 8], rdi
    call it_small_int
    test edx, edx
    jz .slow
    cmp rax, 1
    jne .slow
    mov rdi, [rbp - IN_ARGS]
    call it_small_int
    test edx, edx
    jz .slow
    mov r12d, 1
    mov r13, rax
    mov qword [rbp - IN_SLOTS], 0
    jmp .build
.slow:
    mov rdi, [rbp - IN_ARGS]
    INCREF_V rdi, rcx
    mov [rbp - IN_SLOTS], rdi
    xor r13d, r13d
.build:
    IT_BUILD IN_SLOTS, 2
    mov [rax + CN_NEXT], r13
    mov [rax + CN_FAST], r12
    IT_NEW_OUT
.refuse:
    SET_EXC exc_TypeError_type, "a number is required"
    jmp .fail
END_FUNC itertools_count_new

;; itertools_count_next(rdi = count) -> rax = the next value
;; Fails: 0
;;
;; Two threads never get the same one: the int64 is stepped under the lock, and
;; a sum made outside it is stored only if the value it is of is still there.
DEF_FUNC_LOCAL itertools_count_next, 8  ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
.again:
    OBJ_LOCK rbx
    cmp qword [rbx + CN_FAST], 0
    je .slow
    mov rdi, [rbx + CN_NEXT]
    mov rcx, CN_LAST
    cmp rdi, rcx
    je .last
    inc qword [rbx + CN_NEXT]
    OBJ_UNLOCK rbx
    call val_from_i64
    jmp .out
.last:
    OBJ_UNLOCK rbx
    call val_from_i64
    OBJ_LOCK rbx
    cmp qword [rbx + CN_FAST], 0
    je .was_switched
    mov [rbx + CN_VALUE], rax
    mov qword [rbx + CN_FAST], 0
    OBJ_UNLOCK rbx
    jmp .again
.was_switched:
    OBJ_UNLOCK rbx
    DECREF_V rax, rcx
    jmp .again
.slow:
    mov r12, [rbx + CN_VALUE]
    test r12, r12
    jz .empty
    INCREF_V r12, rcx
    OBJ_UNLOCK rbx
    mov rdi, r12
    mov rsi, [rbx + CN_STEP]    ; never replaced
    xor edx, edx                ; NB_ADD
    call obj_binary_op
    ERR_NULL .drop
    mov r13, rax
    OBJ_LOCK rbx
    cmp [rbx + CN_VALUE], r12
    jne .raced
    mov [rbx + CN_VALUE], r13
    OBJ_UNLOCK rbx
    DECREF_V r12, rcx           ; the slot's reference; ours is the answer
    mov rax, r12
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.raced:
    OBJ_UNLOCK rbx
    DECREF_V r13, rcx
    DECREF_V r12, rcx
    jmp .again
.drop:
    DECREF_V r12, rcx
    xor eax, eax
    jmp .out
.empty:
    OBJ_UNLOCK rbx
    xor eax, eax
    jmp .out
END_FUNC itertools_count_next

;; cn_value(rdi = count) -> rax = its next value, owned
DEF_FUNC_LOCAL cn_value, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    TAKE CN_VALUE
    test rax, rax
    jnz .out
    mov rdi, [rbx + CN_NEXT]
    call val_from_i64
.out:
    pop rbx
    leave
    ret
END_FUNC cn_value

;; itertools_count_repr(rdi = count) -> rax = its repr
;; Fails: 0
CR_ARGS  equ 24
CR_FRAME equ 32                 ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL itertools_count_repr, CR_FRAME
    push rbx
    push r12
    mov rbx, rdi
    call cn_value
    mov r12, rax
    mov [rbp - CR_ARGS + 8], rax
    mov rdi, [rbx + PyObject.ob_type]
    extern type_short_name
    call type_short_name
    mov [rbp - CR_ARGS], rax
    mov rdi, [rbx + CN_STEP]
    mov [rbp - CR_ARGS + 16], rdi
    call it_small_int
    CSTRING rdi, "%s(%R, %R)"
    test edx, edx
    jz .format
    cmp rax, 1
    jne .format
    CSTRING rdi, "%s(%R)"       ; a step that is the int 1 goes unsaid
.format:
    lea rsi, [rbp - CR_ARGS]
    call str_vformat            ; err: 0 is this function's too
    mov rbx, rax
    DECREF_V r12, rcx
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_count_repr

;; itertools_count_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_count_method_reduce, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, rbx
    call cn_value
    mov rdi, rax
    cmp qword [rbx + CN_FAST], 0
    jne .alone
    mov rsi, [rbx + CN_STEP]
    INCREF_V rsi, rcx
    call it_pair                ; err: passed on
    jmp .build
.alone:
    call it_tuple1              ; err: passed on
.build:
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    xor ecx, ecx
    call it_reduce              ; err: 0 is this function's too
.out:
    pop rbx
    leave
    ret
END_FUNC itertools_count_method_reduce

;; ############################################################################
;; repeat
;; ############################################################################

RP_ELEMENT equ IT_SLOT(0)
RP_LEFT    equ ItObj.x          ; -1 without end

;; itertools_repeat_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_repeat_new, IN_FRAME   ; lint: callee-saved
    IT_BIND it_spec_repeat, IN_ARGS
    mov r12, -1
    mov rdi, [rbp - IN_ARGS + 8]
    test rdi, rdi
    jz .build
    call it_n
    ERR_M1 .fail
    xor r12d, r12d
    test rax, rax
    cmovns r12, rax
.build:
    mov rax, [rbp - IN_ARGS]
    INCREF_V rax, rcx
    mov [rbp - IN_SLOTS], rax
    IT_BUILD IN_SLOTS, 1
    mov [rax + RP_LEFT], r12
    IT_NEW_OUT
END_FUNC itertools_repeat_new

;; itertools_repeat_next(rdi = repeat) -> rax = the element, or 0
;; Fails: 0?
DEF_FUNC_LOCAL itertools_repeat_next
    OBJ_LOCK rdi
    xor eax, eax
    mov rcx, [rdi + RP_LEFT]
    test rcx, rcx
    jz .out
    js .give
    dec rcx
    mov [rdi + RP_LEFT], rcx
.give:
    mov rax, [rdi + RP_ELEMENT]
    INCREF_V rax, rcx
.out:
    OBJ_UNLOCK rdi
    leave
    ret
END_FUNC itertools_repeat_next

;; itertools_repeat_repr(rdi = repeat) -> rax = its repr
;; Fails: 0
RR_ARGS  equ 24
RR_FRAME equ 32                 ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL itertools_repeat_repr, RR_FRAME
    mov rcx, [rdi + RP_ELEMENT]
    mov [rbp - RR_ARGS + 8], rcx
    mov rcx, [rdi + RP_LEFT]
    mov [rbp - RR_ARGS + 16], rcx
    mov rdi, [rdi + PyObject.ob_type]
    call type_short_name
    mov [rbp - RR_ARGS], rax
    mov rcx, [rbp - RR_ARGS + 16]
    CSTRING rdi, "%s(%R)"
    cmp rcx, -1
    je .format
    CSTRING rdi, "%s(%R, %d)"
.format:
    lea rsi, [rbp - RR_ARGS]
    call str_vformat            ; err: 0 is this function's too
    leave
    ret
END_FUNC itertools_repeat_repr

;; itertools_repeat_method_length_hint(rdi = args) -> rax = how many are left
;; Fails: 0
DEF_FUNC itertools_repeat_method_length_hint
    mov rdi, [rdi]
    mov rdi, [rdi + RP_LEFT]
    cmp rdi, -1
    je .endless
    call val_from_i64
    leave
    ret
.endless:
    SET_EXC exc_TypeError_type, "len() of unsized object"
    RET_NULL
    leave
    ret
END_FUNC itertools_repeat_method_length_hint

;; itertools_repeat_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_repeat_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    TAKE_OR_NONE RP_ELEMENT
    mov r12, rax
    mov rdi, [rbx + RP_LEFT]
    test rdi, rdi
    js .alone
    call val_from_i64
    mov rdi, r12
    mov rsi, rax
    call it_pair                ; err: passed on
    jmp .build
.alone:
    mov rdi, r12
    call it_tuple1              ; err: passed on
.build:
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    xor ecx, ecx
    call it_reduce              ; err: 0 is this function's too
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_repeat_method_reduce

;; ############################################################################
;; batched, pairwise
;; ############################################################################

BA_IT equ IT_SLOT(0)
BA_N  equ ItObj.x
BA_TUPLE_MAX equ 4096           ; a longer batch is gathered in a list, so that
                                ; only what arrives takes memory

;; itertools_batched_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_batched_new, IN_FRAME   ; lint: callee-saved
    IT_BIND it_spec_batched, IN_ARGS
    mov rdi, [rbp - IN_ARGS + 8]
    call it_n
    ERR_M1 .fail
    mov r12, rax
    test rax, rax
    jle .refuse
    mov rdi, [rbp - IN_ARGS]
    call get_iterator
    ERR_NULL .fail
    mov [rbp - IN_SLOTS], rax
    IT_BUILD IN_SLOTS, 1
    mov [rax + BA_N], r12
    IT_NEW_OUT
.refuse:
    SET_EXC exc_ValueError_type, "n must be at least one"
    jmp .fail
END_FUNC itertools_batched_new

;; itertools_batched_next(rdi = batched) -> rax = the next batch
;; Fails: 0?
DEF_FUNC_LOCAL itertools_batched_next
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    xor eax, eax
    cmp qword [rbx + BA_IT], 0
    je .out
    mov r14, [rbx + BA_N]
    xor r13d, r13d
    cmp r14, BA_TUPLE_MAX
    ja .long
    mov rdi, r14
    call tuple_new
    mov r12, rax
.next:
    NEXT BA_IT
    test rax, rax
    jz .ended
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov [rcx + r13*8], rax
    inc r13
    cmp r13, r14
    jb .next
.whole:
    mov rax, r12
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ended:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .drop
    test r13, r13
    jz .drop
    mov rdi, r13                ; a shorter last one
    call tuple_new
    mov rsi, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + PyTupleObject.ob_item]
.move:
    dec r13
    mov rcx, [rsi + r13*8]
    mov [rdi + r13*8], rcx
    mov qword [rsi + r13*8], 0
    jnz .move
    xchg r12, rax
    mov rdi, rax
    call obj_decref
    jmp .whole
.drop:
    mov rdi, r12
    call obj_decref
    CLEAR BA_IT
    xor eax, eax
    jmp .out

.long:
    xor edi, edi
    call list_new
    mov r12, rax
.long_next:
    NEXT BA_IT
    test rax, rax
    jz .long_ended
    mov rdi, r12
    mov rsi, rax
    call list_append_steal      ; err: nothing else has the list
    inc r13
    cmp r13, r14
    jb .long_next
.long_whole:
    mov rdi, r12
    call tuple_from_iterable    ; err: 0 is this function's too
    xchg rax, r12
    mov rdi, rax
    call obj_decref
    jmp .whole
.long_ended:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .drop
    test r13, r13
    jz .drop
    jmp .long_whole
END_FUNC itertools_batched_next

PW_IT  equ IT_SLOT(0)
PW_OLD equ IT_SLOT(1)

;; itertools_pairwise_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_pairwise_new, IN_FRAME   ; lint: callee-saved
    IT_POSITIONAL pairwise, 1, 1
    mov rdi, [r12]
    call get_iterator
    ERR_NULL .fail
    mov [rbp - IN_SLOTS], rax
    mov qword [rbp - IN_SLOTS + 8], 0
    IT_BUILD IN_SLOTS, 2
    IT_NEW_OUT
END_FUNC itertools_pairwise_new

;; itertools_pairwise_next(rdi = pairwise) -> rax = the next pair
;; Fails: 0?
DEF_FUNC_LOCAL itertools_pairwise_next
    push rbx
    push r12
    mov rbx, rdi
    cmp qword [rbx + PW_IT], 0
    je .none
    TAKE PW_OLD
    test rax, rax
    jnz .have_old
    NEXT PW_IT
    test rax, rax
    jz .ended
    mov r12, rax
    INCREF_V rax, rcx
    PUT PW_OLD, rax
    mov rax, r12
.have_old:
    mov r12, rax
    NEXT PW_IT                  ; 0 also when a call from the last one ended it
    test rax, rax
    jz .drop
    push rax
    push rax
    INCREF_V rax, rcx
    PUT PW_OLD, rax
    pop rsi
    pop rsi
    mov rdi, r12
    call it_pair                ; err: 0 is this function's too
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    DECREF_V r12, rcx
.ended:
    CLEAR PW_IT
    CLEAR PW_OLD
.none:
    xor eax, eax
    jmp .out
END_FUNC itertools_pairwise_next

;; ############################################################################
;; zip_longest
;; ############################################################################

ZL_ITS    equ IT_SLOT(0)        ; a tuple of iterators; None is one that ended
ZL_FILL   equ IT_SLOT(1)
ZL_ACTIVE equ ItObj.x           ; how many have not ended

;; itertools_zip_longest_new(rdi = class, rsi = args, rdx = how many) -> rax =
;;   an instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_zip_longest_new, IN_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - IN_ARGS], rdi
    mov rbx, rsi
    mov r13, rdx
    LOAD_NONE rcx
    mov [rbp - IN_ARGS + 8], rcx
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .have_fill
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rcx, [rax + PyTupleObject.ob_size]
    test rcx, rcx
    jz .have_fill
    cmp rcx, 1
    jne .refuse
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax]
    add rdi, PyStrObject.data
    CSTRING rsi, "fillvalue"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    jnz .refuse
    dec r13
    mov rax, [rbx + r13*8]
    mov [rbp - IN_ARGS + 8], rax
.have_fill:
    mov rdi, r13
    call tuple_new
    mov r12, rax
    mov [rbp - IN_ARGS + 16], rax
    xor ecx, ecx
.next:
    mov [rbp - IN_ARGS + 24], rcx
    cmp rcx, r13
    jae .build
    mov rdi, [rbx + rcx*8]
    call get_iterator
    ERR_NULL .drop
    mov rdx, [r12 + PyTupleObject.ob_item]
    mov rcx, [rbp - IN_ARGS + 24]
    mov [rdx + rcx*8], rax
    inc rcx
    jmp .next
.build:
    mov [rbp - IN_SLOTS], r12
    mov rax, [rbp - IN_ARGS + 8]
    INCREF_V rax, rcx
    mov [rbp - IN_SLOTS + 8], rax
    mov rbx, [rbp - IN_ARGS]
    IT_BUILD IN_SLOTS, 2
    mov [rax + ZL_ACTIVE], r13
    IT_NEW_OUT
.drop:
    mov rdi, r12
    call obj_decref
    jmp .fail
.refuse:
    SET_EXC exc_TypeError_type, "zip_longest() got an unexpected keyword argument"
    jmp .fail
END_FUNC itertools_zip_longest_new

;; itertools_zip_longest_next(rdi = zip_longest) -> rax = the next tuple
;; Fails: 0?
ZLN_IT    equ 8
ZLN_FRAME equ 8                 ; + 5 pushes = 48, 16-aligned
DEF_FUNC_LOCAL itertools_zip_longest_next, ZLN_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    xor eax, eax
    cmp qword [rbx + ZL_ACTIVE], 0
    je .out
    mov r14, [rbx + ZL_ITS]     ; never replaced, but the collector empties it
    test r14, r14
    jz .out
    mov rdi, [r14 + PyTupleObject.ob_size]
    call tuple_new
    mov r12, rax
    xor r13d, r13d
.next:
    cmp r13, [r14 + PyTupleObject.ob_size]
    jae .whole
    OBJ_LOCK rbx
    mov rax, [r14 + PyTupleObject.ob_item]
    mov r15, [rax + r13*8]
    INCREF r15
    OBJ_UNLOCK rbx
    IS_NONE r15
    je .fill
    mov rdi, r15
    call call_iternext          ; err: 0 below
    mov [rbp - ZLN_IT], rax
    mov rdi, r15
    call obj_decref
    mov rax, [rbp - ZLN_IT]
    test rax, rax
    jz .ended
.store:
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov [rcx + r13*8], rax
    inc r13
    jmp .next
.ended:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .stop
    LOAD_NONE rcx
    OBJ_LOCK rbx
    mov r15, rcx
    cmp qword [rbx + ZL_ACTIVE], 1
    jle .last                   ; which stays, as a pickle shows
    mov rax, [r14 + PyTupleObject.ob_item]
    mov r15, [rax + r13*8]
    cmp r15, rcx                ; a call from its own __next__ was here first
    je .counted
    mov [rax + r13*8], rcx
    dec qword [rbx + ZL_ACTIVE]
    jmp .counted
.last:
    mov qword [rbx + ZL_ACTIVE], 0
.counted:
    OBJ_UNLOCK rbx
    mov rdi, r15
    call obj_decref
    cmp qword [rbx + ZL_ACTIVE], 0
    je .stop
.fill:
    TAKE_OR_NONE ZL_FILL
    jmp .store
.whole:
    mov rax, r12
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.stop:
    mov qword [rbx + ZL_ACTIVE], 0
    mov rdi, r12
    call obj_decref
    xor eax, eax
    jmp .out
END_FUNC itertools_zip_longest_next

;; itertools_zip_longest_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_zip_longest_method_reduce, 8 ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    mov r13, [rbx + ZL_ITS]
    mov rdi, [r13 + PyTupleObject.ob_size]
    call tuple_new
    mov r12, rax
    xor edi, edi
    call tuple_new              ; stands for an iterator that ended
    push rax
    push rax
    OBJ_LOCK rbx
    mov rsi, [r13 + PyTupleObject.ob_item]
    mov rdi, [r12 + PyTupleObject.ob_item]
    mov rcx, [r12 + PyTupleObject.ob_size]
.next:
    dec rcx
    js .filled
    mov rax, [rsi + rcx*8]
    IS_NONE rax
    jne .store
    mov rax, [rsp]
.store:
    INCREF rax
    mov [rdi + rcx*8], rax
    jmp .next
.filled:
    OBJ_UNLOCK rbx
    pop rdi
    pop rdi
    call obj_decref
    TAKE_OR_NONE ZL_FILL
    mov rdx, rax
    mov rsi, r12
    mov rdi, [rbx + PyObject.ob_type]
    mov ecx, 1
    call it_reduce              ; err: 0 is this function's too
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_zip_longest_method_reduce

;; itertools_zip_longest_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools_zip_longest_method_setstate
    push rbx
    push r12
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    INCREF_V r12, rcx
    PUT ZL_FILL, r12
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_zip_longest_method_setstate

section .rodata
CLINIC_SPEC it_spec_compress, "compress", 0, 2, 2, 2, "data", "selectors"
CLINIC_SPEC it_spec_accumulate, "accumulate", 0, 1, 2, 2, "iterable", "func", "initial"
CLINIC_SPEC it_spec_count, "count", 0, 0, 2, 2, "start", "step"
CLINIC_SPEC it_spec_repeat, "repeat", 0, 1, 2, 2, "object", "times"
CLINIC_SPEC it_spec_batched, "batched", 0, 2, 2, 2, "iterable", "n"

NAMED_TYPE dropwhile, 2
NAMED_TYPE takewhile, 2
NAMED_TYPE starmap, 2
NAMED_TYPE filterfalse, 2
NAMED_TYPE compress, 2
NAMED_TYPE cycle, 2
NAMED_TYPE accumulate, 4
NAMED_TYPE chain, 2
NAMED_TYPE count, 2, TYPE_FLAG_BASETYPE, itertools_count_repr
NAMED_TYPE repeat, 1, TYPE_FLAG_BASETYPE, itertools_repeat_repr
NAMED_TYPE batched, 1
NAMED_TYPE pairwise, 2
NAMED_TYPE zip_longest, 2
