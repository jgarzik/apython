; itertoolscore.asm - the itertools module: what its iterators share, islice,
; and the module itself.
;
; itertools_lazy.asm has the iterators over other iterators and tee,
; itertools_comb.asm the combinatoric ones.
;
; All have one layout (itertools.inc): int64 state, then Values.  A __next__
; runs user code, which can reach the same iterator again, from this thread or
; another, and empty a slot.  So nothing is called through a borrowed slot:
; it_take gives a reference of its own, and it_swap replaces what is there,
; each under the object's lock.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "methodinit.inc"
%include "itertools.inc"

extern mn___copy__
extern mn___getattribute__
extern mn___iter__
extern mn___length_hint__
extern mn___next__
extern mn___reduce__
extern mn___repr__
extern mn___setstate__
extern mn___sizeof__
extern tuple_type
extern obj_decref
extern type_type

extern add_class_getitem
extern add_new_staticmethod
extern ap_free
extern builtin_func_new_checked
extern builtin_sub_alloc
extern call_iternext
extern core_publish
extern core_publish_str
extern deprecation_warn
extern dict_new
extern dict_set_str
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern exc_isinstance
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern gc_visit_subclass
extern get_iterator
extern list_new
extern module_new
extern new_from_slot
extern obj_as_index
extern obj_call_n
extern obj_is_true
extern set_exception
extern str_from_cstr_heap
extern str_intern_cstr
extern tuple_new
extern type_stamp_methods
extern value_type

section .text

;; ############################################################################
;; What every iterator here uses
;; ############################################################################

;; it_iter_self(rdi = an iterator) -> rax = it, owned
DEF_FUNC_BARE it_iter_self
    INCREF rdi
    mov rax, rdi
    ret
END_FUNC it_iter_self

;; it_take(rdi = iterator, esi = a slot) -> rax = the Value in it, owned, or 0
DEF_FUNC it_take
    OBJ_LOCK rdi
    mov rax, [rdi + rsi]
    test rax, rax
    jz .empty
    INCREF_V rax, rcx
.empty:
    OBJ_UNLOCK rdi
    leave
    ret
END_FUNC it_take

;; it_take_or_none(rdi = iterator, esi = a slot) -> rax = as it_take, None for 0
DEF_FUNC it_take_or_none
    call it_take
    test rax, rax
    jnz .out
    LOAD_NONE rax
.out:
    leave
    ret
END_FUNC it_take_or_none

;; it_swap(rdi = iterator, esi = a slot, rdx = a Value whose reference it
;;   takes, or 0) -> nothing; what was there is released
DEF_FUNC it_swap
    OBJ_LOCK rdi
    mov rax, [rdi + rsi]
    mov [rdi + rsi], rdx
    OBJ_UNLOCK rdi
    XDECREF_V rax, rcx
    leave
    ret
END_FUNC it_swap

;; it_next(rdi = iterator, esi = a slot) -> rax = the next item of the iterator
;;   in the slot, or 0 when there is none, or no iterator
;; Fails: 0?
DEF_FUNC it_next
    push rbx
    push r12
    call it_take
    mov rbx, rax
    test rax, rax
    jz .out
    mov rdi, rax
    call call_iternext          ; err: 0 is this function's too
    mov r12, rax
    DECREF_OBJ rbx, rcx
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_next

;; itertools_stop() -> rax = 0; a StopIteration that user code raised is
;;   dropped, so that it ends the iteration as running out does
DEF_FUNC itertools_stop
    extern clear_stopiteration
    call clear_stopiteration
    xor eax, eax
    leave
    ret
END_FUNC itertools_stop

;; it_call1(rdi = a callable, rsi = its argument) -> rax = the result
;; Fails: 0
IC1_ARG   equ 8
IC1_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC it_call1, IC1_FRAME
    mov [rbp - IC1_ARG], rsi
    lea rsi, [rbp - IC1_ARG]
    mov edx, 1
    call obj_call_n             ; err: 0 is this function's too
    leave
    ret
END_FUNC it_call1

;; it_call2(rdi = a callable, rsi, rdx = its arguments) -> rax = the result
;; Fails: 0
IC2_ARGS  equ 16
IC2_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC it_call2, IC2_FRAME
    mov [rbp - IC2_ARGS], rsi
    mov [rbp - IC2_ARGS + 8], rdx
    lea rsi, [rbp - IC2_ARGS]
    mov edx, 2
    call obj_call_n             ; err: 0 is this function's too
    leave
    ret
END_FUNC it_call2

;; it_predicate(rdi = a callable, or None or bool for the item's own truth,
;;   rsi = an item) -> rax = 1 if it holds, else 0
;; Fails: -1
DEF_FUNC it_predicate
    push rbx
    push r12
    extern bool_type
    IS_NONE rdi
    je .truth
    IS_TYPE rdi, bool_type
    je .truth
    call it_call1
    ERR_NULL .fail
    mov rbx, rax
    mov rdi, rax
    call obj_is_true            ; err: -1 is this function's too
    mov r12, rax
    DECREF_V rbx, rcx
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.truth:
    mov rdi, rsi
    call obj_is_true            ; err: -1 is this function's too
    jmp .out
.fail:
    mov rax, -1
    jmp .out
END_FUNC it_predicate

;; it_release(rdi = Values, rsi = how many) -> rax = 0; each is released, a 0
;;   passed over
DEF_FUNC_LOCAL it_release
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
.next:
    dec r12
    js .done
    mov rdi, [rbx + r12*8]
    XDECREF_V rdi, rcx
    jmp .next
.done:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_release

;; it_build(rdi = the class, rsi = its Values, rdx = how many) -> rax = an
;;   instance that holds them
;;
;; The references are taken.  Its int64 state is all 0.
DEF_FUNC it_build, 8            ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rsi
    mov r12, rdx
    call builtin_sub_alloc
    mov r13, rax
    xor ecx, ecx
.next:
    cmp rcx, r12
    jae .moved
    mov rdx, [rbx + rcx*8]
    mov [r13 + ItObj.v + rcx*8], rdx
    inc rcx
    jmp .next
.moved:
    mov [r13 + ItObj.nv], r12
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_build

;; it_steal_tuple(rdi = Values, rsi = how many) -> rax = a tuple of them
;; Fails: 0
;;
;; The references are taken.  A 0 among them is a call that failed on the way
;; to this one: the rest are released and the failure is passed on.
DEF_FUNC it_steal_tuple
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    xor ecx, ecx
.check:
    cmp rcx, r12
    jae .whole
    cmp qword [rbx + rcx*8], 0
    je .drop
    inc rcx
    jmp .check
.drop:
    mov rdi, rbx
    mov rsi, r12
    call it_release
    jmp .out
.whole:
    mov rdi, r12
    call tuple_new
    mov rdx, [rax + PyTupleObject.ob_item]
    xor ecx, ecx
.next:
    cmp rcx, r12
    jae .out
    mov rsi, [rbx + rcx*8]
    mov [rdx + rcx*8], rsi
    inc rcx
    jmp .next
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_steal_tuple

;; it_pair(rdi, rsi = two Values) -> rax = a tuple of them
;; Fails: 0
;;
;; As it_steal_tuple: the references are taken, and either may be 0.
IP_PAIR  equ 16
IP_FRAME equ 16                 ; + 0 pushes = 16, 16-aligned
DEF_FUNC it_pair, IP_FRAME
    mov [rbp - IP_PAIR], rdi
    mov [rbp - IP_PAIR + 8], rsi
    lea rdi, [rbp - IP_PAIR]
    mov esi, 2
    call it_steal_tuple         ; err: 0 is this function's too
    leave
    ret
END_FUNC it_pair

;; it_reduce(rdi = a callable, borrowed, rsi = its arguments, rdx = the state,
;;   ecx = 1 if there is one) -> rax = what __reduce__ answers
;; Fails: 0
;;
;; As it_steal_tuple: the last two references are taken, and either may be 0.
IRD_PARTS equ 24
IRD_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC it_reduce, IRD_FRAME
    INCREF rdi
    mov [rbp - IRD_PARTS], rdi
    mov [rbp - IRD_PARTS + 8], rsi
    mov [rbp - IRD_PARTS + 16], rdx
    lea rdi, [rbp - IRD_PARTS]
    lea esi, [rcx + 2]
    call it_steal_tuple         ; err: 0 is this function's too
    leave
    ret
END_FUNC it_reduce

;; it_pickle_warn() -> rax = 1
;; Fails: 0
DEF_FUNC it_pickle_warn
    CSTRING rdi, "Pickle, copy, and deepcopy support will be removed from itertools in Python 3.14."
    call deprecation_warn
    mov eax, eax
    leave
    ret
END_FUNC it_pickle_warn

;; it_int(rdi = a Value) -> rax = it as an int64, rdx = 0
;; Fails: rdx = -1
;;
;; PyLong_AsSsize_t: an int, and not whatever has __index__.
DEF_FUNC it_int
    extern pk_as_number
    call pk_as_number           ; err: rdx is this function's too
    leave
    ret
END_FUNC it_int

;; it_n(rdi = a Value) -> rax = it as an int64
;; Fails: -1
;;
;; Argument Clinic's `n`: whatever has __index__.
DEF_FUNC it_n
    call obj_as_index           ; err: -1 is this function's too
    leave
    ret
END_FUNC it_n

;; it_args(rdi = the class, rsi = how many arguments, keyword values included,
;;   rdx = the type its __new__ is of, rcx = the type's name, r8 = the fewest,
;;   r9 = the most) -> rax = how many were given by position
;; Fails: -1
;;
;; For a type that takes no keywords.  A subclass with an __init__ of its own
;; may be given some, which are for that.
IAR_NAME  equ 8
IAR_FEW   equ 16
IAR_MOST  equ 24
IAR_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC it_args, IAR_FRAME
    mov [rbp - IAR_NAME], rcx
    mov [rbp - IAR_FEW], r8
    mov [rbp - IAR_MOST], r9
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .count
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp qword [rax + PyTupleObject.ob_size], 0
    je .count
    cmp rdi, rdx
    je .keywords
    mov rcx, [rdi + PyTypeObject.tp_init]
    cmp rcx, [rdx + PyTypeObject.tp_init]
    je .keywords
    sub rsi, [rax + PyTupleObject.ob_size]
.count:
    mov rax, rsi
    cmp rsi, [rbp - IAR_FEW]
    jb .too_few
    cmp rsi, [rbp - IAR_MOST]
    ja .too_many
    leave
    ret
.keywords:
    CSTRING rsi, "%s() takes no keyword arguments"
    jmp .refuse
.too_few:
    CSTRING rax, "%s expected at least %d argument%s, got %d"
    mov rcx, [rbp - IAR_FEW]
    jmp .wrong_count
.too_many:
    CSTRING rax, "%s expected at most %d argument%s, got %d"
    mov rcx, [rbp - IAR_MOST]
.wrong_count:
    mov r9, rsi
    mov rsi, rax
    cmp rcx, [rbp - IAR_FEW]
    jne .plural
    cmp rcx, [rbp - IAR_MOST]
    jne .plural
    CSTRING rsi, "%s expected %d argument%s, got %d"
.plural:
    CSTRING r8, "s"
    cmp rcx, 1
    jne .refuse
    CSTRING r8, ""
.refuse:
    lea rdi, [rel exc_TypeError_type]
    mov rdx, [rbp - IAR_NAME]
    call exc_format
    mov rax, -1
    leave
    ret
END_FUNC it_args

;; it_state(rdi = a state, rsi = the fewest items, rdx = the most) -> rax = 1
;; Fails: 0
IST_MOST  equ 8
IST_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC it_state, IST_FRAME
    mov [rbp - IST_MOST], rdx
    V_TEST_PTR rdi, rax
    ja .not_tuple
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .not_tuple
    mov r9, [rdi + PyTupleObject.ob_size]
    mov rcx, rsi
    CSTRING rdx, "at least"
    cmp r9, rsi
    jl .wrong_count
    mov rcx, [rbp - IST_MOST]
    CSTRING rdx, "at most"
    cmp r9, rcx
    jg .wrong_count
    mov eax, 1
    leave
    ret
.wrong_count:
    cmp rsi, [rbp - IST_MOST]
    jne .plural
    CSTRING rdx, "exactly"
.plural:
    CSTRING r8, "s"
    cmp rcx, 1
    jne .refuse
    CSTRING r8, ""
.refuse:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "function takes %s %d argument%s (%d given)"
    call exc_format
    leave
    ret
.not_tuple:
    SET_EXC exc_TypeError_type, "state is not a tuple"
    RET_NULL
    leave
    ret
END_FUNC it_state

;; it_wrong_type(rdi = a message with %A for the type, rsi = the Value that has
;;   it) -> rax = 0, always, with the TypeError pending
DEF_FUNC it_wrong_type
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    call value_type
    lea rdi, [rel exc_TypeError_type]
    mov rsi, rbx
    mov rdx, rax
    call exc_format
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_wrong_type

;; it_traverse(rdi = iterator, r14 = the visit callback) -> nothing
DEF_FUNC it_traverse
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rdi + ItObj.nv]
.next:
    dec r12
    js .done
    mov rdi, [rbx + ItObj.v + r12*8]
    VISIT_V rdi, rax
    jmp .next
.done:
    mov rdi, rbx
    ; A subclass's own words start where its built-in base's Values end.
    mov rax, [rbx + ItObj.nv]
    lea rsi, [ItObj.v + rax*8]
    call gc_visit_subclass
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_traverse

;; it_clear(rdi = iterator) -> eax = 0
DEF_FUNC it_clear
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rdi + ItObj.nv]
.next:
    dec r12
    js .done
    lea rsi, [ItObj.v + r12*8]
    mov rdi, rbx
    xor edx, edx
    call it_swap
    jmp .next
.done:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_clear

;; it_dealloc(rdi = iterator) -> nothing
DEF_FUNC it_dealloc
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rdi + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call it_clear
    mov rdi, [rbx + ItObj.buf]
    test rdi, rdi
    jz .no_buffer
    call ap_free
.no_buffer:
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .out
    mov rdi, r12
    call obj_decref
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC it_dealloc

;; ############################################################################
;; islice
;; ############################################################################

IS_IT   equ IT_SLOT(0)          ; the iterator; 0 when done with it
IS_STEP equ ItObj.z             ; .x: the next index to yield; .y: the next that
                                ; the iterator gives
IS_STOP equ ItObj.w             ; -1 for None

;; ============================================================================
;; islice_parse_index(rdi = Value) -> rax = i64, rdx = 0 ok / 1 invalid / -1 exc
;; Converts an islice index via __index__. Converts TypeError/OverflowError into
;; rdx = 1 (caller raises the context-specific ValueError); propagates any other
;; exception from __index__ with rdx = -1.
;; ============================================================================
DEF_FUNC_LOCAL islice_parse_index
    call obj_as_index
    ERR_PENDING .ipi_exc
    xor edx, edx
    leave
    ret
.ipi_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ipi_bad
    lea rsi, [rel exc_TypeError_type]
    call exc_isinstance             ; err: static type
    test eax, eax
    jnz .ipi_clear_bad
    mov rdi, [gs:ThreadState.current_exception]
    lea rsi, [rel exc_OverflowError_type]
    call exc_isinstance             ; err: static type
    test eax, eax
    jnz .ipi_clear_bad
    mov rax, -1
    mov rdx, -1
    leave
    ret
.ipi_clear_bad:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ipi_bad:
    mov rax, -1
    mov edx, 1
    leave
    ret
END_FUNC islice_parse_index

;; ============================================================================
;; islice_new(rdi = cls, rsi = args, rdx = nargs) -> rax = an islice
;; Fails: 0
;; ============================================================================
ISN_CLS   equ 8
ISN_ARGS  equ 16
ISN_NARGS equ 24
ISN_START equ 32
ISN_STOP  equ 40
ISN_STEP  equ 48
ISN_IT    equ 56
ISN_FRAME equ 56            ; + 1 push (rbx) = 64, 16-aligned
DEF_FUNC_LOCAL islice_new, ISN_FRAME
    push rbx
    mov [rbp - ISN_CLS], rdi
    mov [rbp - ISN_ARGS], rsi
    mov [rbp - ISN_NARGS], rdx

    mov rsi, rdx
    lea rdx, [rel itertools_islice_type]
    CSTRING rcx, "islice"
    mov r8d, 2
    mov r9d, 4
    call it_args
    ERR_M1 .isn_fail
    mov rdx, rax
    mov [rbp - ISN_NARGS], rdx

    mov qword [rbp - ISN_START], 0
    mov qword [rbp - ISN_STOP], -1
    mov qword [rbp - ISN_STEP], 1

    mov rsi, [rbp - ISN_ARGS]
    cmp rdx, 2
    jne .isn_34

    ; 2-arg form: islice(iterable, stop)
    mov rdi, [rsi + ARG1]
    IS_NONE rdi
    je .isn_check_indices
    call islice_parse_index
    test rdx, rdx
    js .isn_fail
    jnz .isn_bad_stop
    cmp rax, -1
    je .isn_bad_stop
    mov [rbp - ISN_STOP], rax
    jmp .isn_check_indices

.isn_34:
    ; 3/4-arg form: islice(iterable, start, stop[, step])
    mov rdi, [rsi + ARG1]
    IS_NONE rdi
    je .isn_parse_stop34
    call islice_parse_index
    test rdx, rdx
    js .isn_fail
    mov [rbp - ISN_START], rax

.isn_parse_stop34:
    mov rsi, [rbp - ISN_ARGS]
    mov rdi, [rsi + ARG2]
    IS_NONE rdi
    je .isn_check_indices
    call islice_parse_index
    test rdx, rdx
    js .isn_fail
    jnz .isn_bad_stop
    cmp rax, -1
    je .isn_bad_stop
    mov [rbp - ISN_STOP], rax

.isn_check_indices:
    cmp qword [rbp - ISN_START], 0
    jl .isn_bad_idx
    cmp qword [rbp - ISN_STOP], -1
    jl .isn_bad_idx

.isn_parse_step:
    cmp qword [rbp - ISN_NARGS], 4
    jb .isn_have_args
    mov rsi, [rbp - ISN_ARGS]
    mov rdi, [rsi + ARG3]
    IS_NONE rdi
    je .isn_have_args
    call islice_parse_index
    test rdx, rdx
    js .isn_fail
    jnz .isn_bad_step
    cmp rax, 1
    jl .isn_bad_step
    mov [rbp - ISN_STEP], rax

.isn_have_args:
    mov rsi, [rbp - ISN_ARGS]
    mov rdi, [rsi]
    call get_iterator
    ERR_NULL .isn_fail
    mov [rbp - ISN_IT], rax
    mov rdi, [rbp - ISN_CLS]
    lea rsi, [rbp - ISN_IT]
    mov edx, 1
    call it_build
    mov rcx, [rbp - ISN_START]
    mov [rax + ItObj.x], rcx
    mov rcx, [rbp - ISN_STOP]
    mov [rax + IS_STOP], rcx
    mov rcx, [rbp - ISN_STEP]
    mov [rax + IS_STEP], rcx
    pop rbx
    leave
    ret

.isn_bad_stop:
    SET_EXC exc_ValueError_type, "Stop argument for islice() must be None or an integer: 0 <= x <= sys.maxsize."
    jmp .isn_fail
.isn_bad_idx:
    SET_EXC exc_ValueError_type, "Indices for islice() must be None or an integer: 0 <= x <= sys.maxsize."
    jmp .isn_fail
.isn_bad_step:
    SET_EXC exc_ValueError_type, "Step for islice() must be a positive integer or None."
.isn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC islice_new


;; islice_next(rdi = islice) -> rax = the next item
;; Fails: 0?
DEF_FUNC_LOCAL islice_next, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
.skip:
    mov rax, [rbx + ItObj.y]
    cmp rax, [rbx + ItObj.x]
    jge .there
    NEXT IS_IT
    test rax, rax
    jz .done
    DECREF_V rax, rcx
    OBJ_LOCK rbx
    inc qword [rbx + ItObj.y]
    OBJ_UNLOCK rbx
    jmp .skip
.there:
    mov rcx, [rbx + IS_STOP]
    cmp rcx, -1
    je .pull
    cmp rax, rcx
    jge .done
.pull:
    NEXT IS_IT
    test rax, rax
    jz .done
    OBJ_LOCK rbx
    inc qword [rbx + ItObj.y]
    mov rcx, [rbx + IS_STOP]
    mov rdx, [rbx + ItObj.x]
    add rdx, [rbx + IS_STEP]
    jo .past
    cmp rcx, -1
    je .store
    cmp rdx, rcx
    jle .store
.past:
    mov rdx, rcx                ; no further than the stop
    cmp rcx, -1
    jne .store
    mov rdx, 0x7fffffffffffffff
.store:
    mov [rbx + ItObj.x], rdx
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
.done:
    CLEAR IS_IT
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC islice_next

;; islice_method_reduce(rdi = args) -> rax = (type, (it, next, stop, step), taken)
;; Fails: 0
IR_PARTS equ 32
IR_FRAME equ 40                 ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL islice_method_reduce, IR_FRAME
    push rbx
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    TAKE IS_IT
    test rax, rax
    jz .empty
    mov [rbp - IR_PARTS], rax
    mov rdi, [rbx + ItObj.x]
    call val_from_i64
    mov [rbp - IR_PARTS + 8], rax
    LOAD_NONE rax
    mov rdi, [rbx + IS_STOP]
    cmp rdi, -1
    je .have_stop
    call val_from_i64
.have_stop:
    mov [rbp - IR_PARTS + 16], rax
    mov rdi, [rbx + IS_STEP]
    call val_from_i64
    mov [rbp - IR_PARTS + 24], rax
    mov rdi, [rbx + ItObj.y]
    call val_from_i64
    mov r8, rax
    mov esi, 4
    jmp .build
.empty:                         ; (type, (iter([]), 0), 0)
    xor edi, edi
    call list_new
    push rax
    push rax
    mov rdi, rax
    call get_iterator           ; err: a list has one
    mov rdi, [rsp]
    mov [rsp], rax
    call obj_decref
    pop rax
    pop rcx
    mov [rbp - IR_PARTS], rax
    mov r8, V_INT(0)
    mov [rbp - IR_PARTS + 8], r8
    mov esi, 2
.build:
    push r8
    push r8
    lea rdi, [rbp - IR_PARTS]
    call it_steal_tuple         ; err: passed on
    pop rdx
    pop rdx
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    mov ecx, 1
    call it_reduce              ; err: 0 is this function's too
.out:
    pop rbx
    leave
    ret
END_FUNC islice_method_reduce

;; islice_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL islice_method_setstate
    push rbx
    push r12
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, r12
    call it_int                 ; err: rdx, below
    test rdx, rdx
    jnz .fail
    mov [rbx + ItObj.y], rax
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    jmp .out
END_FUNC islice_method_setstate

;; ############################################################################
;; The module
;; ############################################################################

; ITERTOOLS_TYPES macro -- the macro, with each type's name, __reduce__ and
; __setstate__, 0 for none, in the order the module gives them.
%macro ITERTOOLS_TYPES 1
    %1 accumulate, itertools_accumulate_method_reduce, itertools_accumulate_method_setstate
    %1 batched, 0, 0
    %1 chain, itertools_chain_method_reduce, itertools_chain_method_setstate
    %1 combinations, itertools_comb_method_reduce, itertools_combinations_method_setstate
    %1 combinations_with_replacement, itertools_comb_method_reduce, itertools_combinations_with_replacement_method_setstate
    %1 compress, itertools_compress_method_reduce, 0
    %1 count, itertools_count_method_reduce, 0
    %1 cycle, itertools_cycle_method_reduce, itertools_cycle_method_setstate
    %1 dropwhile, itertools_dropwhile_method_reduce, itertools_flag_setstate
    %1 filterfalse, itertools_filterfalse_method_reduce, 0
    %1 groupby, itertools_groupby_method_reduce, itertools_groupby_method_setstate
    %1 islice, islice_method_reduce, islice_method_setstate
    %1 pairwise, 0, 0
    %1 permutations, itertools_comb_method_reduce, itertools_permutations_method_setstate
    %1 product, itertools_product_method_reduce, itertools_product_method_setstate
    %1 repeat, itertools_repeat_method_reduce, 0
    %1 starmap, itertools_starmap_method_reduce, 0
    %1 takewhile, itertools_takewhile_method_reduce, itertools_flag_setstate
    %1 zip_longest, itertools_zip_longest_method_reduce, itertools_zip_longest_method_setstate
    %1 _grouper, itertools__grouper_method_reduce, 0
    %1 _tee, itertools__tee_method_reduce, itertools__tee_method_setstate
%endmacro

%macro IT_DEFINE_NEW 3
;; itertools_%1_method_new(rdi = args, rsi = how many) -> rax = an instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_%1_method_new
    mov rdx, rsi
    mov rsi, rdi
%ifnidn %1, islice
    extern itertools_%1_type
%endif
    lea rdi, [rel itertools_%1_type]
    call new_from_slot          ; err: 0 is this function's too
    leave
    ret
END_FUNC itertools_%1_method_new
%endmacro
ITERTOOLS_TYPES IT_DEFINE_NEW
IT_DEFINE_NEW _tee_dataobject, 0, 0

; The type's dict is in rbx.
%macro IT_COMMON_METHODS 2      ; %1 = the type, %2 = its __reduce__, or 0
    mov rdi, rbx
    lea rsi, [rel itertools_%1_method_new]
    call add_new_staticmethod
    CSTRING rdi, "__module__"
    CSTRING rsi, "itertools"
    mov rdx, rbx
    call core_publish_str
%ifnidn %1, _tee
    extern object_method_getattribute
    ADD_FN_N mn___getattribute__, object_method_getattribute, 2, 2
%endif
%ifnidn %2, 0
%ifnidn %1, islice
    extern %2
%endif
    ADD_FN_N mn___reduce__, %2, 1, 1
%endif
%endmacro

%macro IT_INIT_TYPE 3
    call dict_new
    mov rbx, rax
    IT_COMMON_METHODS %1, %2
    ADD_DUNDER mn___iter__, itertools_%1_method_iter, 1
    ADD_DUNDER mn___next__, itertools_%1_method_next, 1
%ifnidn %3, 0
%ifnidn %1, islice
    extern %3
%endif
    ADD_FN_N mn___setstate__, %3, 2, 2
%endif
    IT_MORE %1
    lea rdi, [rel itertools_%1_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
%endmacro

%macro IT_MORE 1                ; what only one or a few have
%ifidn %1, chain
    extern itertools_chain_from_iterable
    ADD_CLASSMETHOD_N it_n_from_iterable, itertools_chain_from_iterable, 2, 2
    mov rdi, rbx
    call add_class_getitem
%elifidn %1, _tee
    extern itertools__tee_method_copy
    ADD_FN_N mn___copy__, itertools__tee_method_copy, 1, 1
%elifidn %1, repeat
    extern itertools_repeat_method_length_hint
    ADD_FN_N mn___length_hint__, itertools_repeat_method_length_hint, 1, 1
    ADD_DUNDER mn___repr__, itertools_repeat_method_repr, 1
%elifidn %1, count
    ADD_DUNDER mn___repr__, itertools_count_method_repr, 1
%elifidn %1, product
    IT_SIZEOF
%elifidn %1, permutations
    IT_SIZEOF
%elifidn %1, combinations
    IT_SIZEOF
%elifidn %1, combinations_with_replacement
    IT_SIZEOF
%endif
%endmacro

%macro IT_SIZEOF 0
    extern itertools_comb_method_sizeof
    ADD_FN_N mn___sizeof__, itertools_comb_method_sizeof, 1, 1
%endmacro

;; it_init_types() -> nothing; gives the types their dictionaries
DEF_FUNC_LOCAL it_init_types, 8 ; + 1 push = 16, 16-aligned
    push rbx
    ITERTOOLS_TYPES IT_INIT_TYPE
    call dict_new
    mov rbx, rax
    IT_COMMON_METHODS _tee_dataobject, itertools__tee_dataobject_method_reduce
    lea rdi, [rel itertools__tee_dataobject_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC it_init_types

%macro IT_PUBLISH 3
    lea rsi, [rel itertools_%1_type]
    mov rdi, [rsi + PyTypeObject.tp_name]
    add rdi, 10                 ; past "itertools."
    mov rdx, rbx
    call core_publish
%endmacro

;; itertools_module_create() -> rax = the itertools module
DEF_FUNC itertools_module_create
    push rbx
    push r12
    cmp qword [rel itertools_count_type + PyTypeObject.tp_dict], 0
    jne .types_ready
    call it_init_types
.types_ready:
    call dict_new
    mov rbx, rax
    ITERTOOLS_TYPES IT_PUBLISH
    IT_PUBLISH _tee_dataobject, 0, 0
    extern itertools_tee
    ADD_FN_N it_n_tee, itertools_tee, 1, 2
    CSTRING rdi, "__doc__"
    lea rsi, [rel it_module_doc]
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "itertools"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call module_new
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_module_create

section .rodata
it_n_from_iterable: db "from_iterable", 0
it_n_tee:           db "tee", 0
it_tp_name_islice:  db "itertools.islice", 0
it_module_doc:
    db "Functional tools for creating and using iterators.", 10
    db 10
    db "Infinite iterators:", 10
    db "count(start=0, step=1) --> start, start+step, start+2*step, ...", 10
    db "cycle(p) --> p0, p1, ... plast, p0, p1, ...", 10
    db "repeat(elem [,n]) --> elem, elem, elem, ... endlessly or up to n times", 10
    db 10
    db "Iterators terminating on the shortest input sequence:", 10
    db "accumulate(p[, func]) --> p0, p0+p1, p0+p1+p2", 10
    db "batched(p, n) --> [p0, p1, ..., p_n-1], [p_n, p_n+1, ..., p_2n-1], ...", 10
    db "chain(p, q, ...) --> p0, p1, ... plast, q0, q1, ...", 10
    db "chain.from_iterable([p, q, ...]) --> p0, p1, ... plast, q0, q1, ...", 10
    db "compress(data, selectors) --> (d[0] if s[0]), (d[1] if s[1]), ...", 10
    db "dropwhile(predicate, seq) --> seq[n], seq[n+1], starting when predicate fails", 10
    db "groupby(iterable[, keyfunc]) --> sub-iterators grouped by value of keyfunc(v)", 10
    db "filterfalse(predicate, seq) --> elements of seq where predicate(elem) is False", 10
    db "islice(seq, [start,] stop [, step]) --> elements from", 10
    db "       seq[start:stop:step]", 10
    db "pairwise(s) --> (s[0],s[1]), (s[1],s[2]), (s[2], s[3]), ...", 10
    db "starmap(fun, seq) --> fun(*seq[0]), fun(*seq[1]), ...", 10
    db "tee(it, n=2) --> (it1, it2 , ... itn) splits one iterator into n", 10
    db "takewhile(predicate, seq) --> seq[0], seq[1], until predicate fails", 10
    db "zip_longest(p, q, ...) --> (p[0], q[0]), (p[1], q[1]), ...", 10
    db 10
    db "Combinatoric generators:", 10
    db "product(p, q, ... [repeat=1]) --> cartesian product", 10
    db "permutations(p[, r])", 10
    db "combinations(p, r)", 10
    db "combinations_with_replacement(p, r)", 10
    db 0
section .data
IT_TYPE itertools_islice_type, it_tp_name_islice, 1, islice_next, islice_new, TYPE_FLAG_BASETYPE, 0
