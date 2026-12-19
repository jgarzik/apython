; itertools_tee.asm - itertools.groupby and tee: the iterators that share what
; they read with one another.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "clinic.inc"
%include "itertools.inc"

extern it_args
extern it_build
extern it_c_int
extern it_call1
extern it_clear
extern it_dealloc
extern it_iter_self
extern it_n
extern it_next
extern it_pair
extern it_pair_slots
extern it_pickle_warn
extern it_reduce
extern it_state
extern it_swap
extern it_take
extern it_take_or_none
extern it_traverse
extern it_tuple1
extern it_tuple3
extern itertools_stop
extern obj_decref
extern type_type

extern call_iternext
extern clinic_bind
extern exc_RuntimeError_type
extern exc_ValueError_type
extern it_wrong_type
extern get_iterator
extern list_new
extern list_type
extern obj_richcompare_bool
extern set_exception
extern tuple_new
extern type_is_subtype
extern value_type

section .text

;; ############################################################################
;; groupby
;; ############################################################################

GB_IT     equ IT_SLOT(0)
GB_KEYFN  equ IT_SLOT(1)        ; None: an item is its own key
GB_TARGET equ IT_SLOT(2)        ; the key of the group last given; 0 before it
GB_KEY    equ IT_SLOT(3)        ; the item read ahead, its key and itself; 0
GB_VALUE  equ IT_SLOT(4)        ; when there is none
GB_GROUP  equ ItObj.x           ; counts the groups made: only the last is live

GR_PARENT equ IT_SLOT(0)
GR_TARGET equ IT_SLOT(1)
GR_GROUP  equ ItObj.x           ; its parent's count when it was made

;; itertools_groupby_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools_groupby_new, IN_FRAME   ; lint: callee-saved
    IT_BIND it_spec_groupby, IN_ARGS
    mov rdi, [rbp - IN_ARGS]
    call get_iterator
    ERR_NULL .fail
    mov [rbp - IN_SLOTS], rax
    LOAD_NONE rax
    mov rcx, [rbp - IN_ARGS + 8]
    test rcx, rcx
    cmovnz rax, rcx
    INCREF_V rax, rcx
    mov [rbp - IN_SLOTS + 8], rax
    xor ecx, ecx
    mov [rbp - IN_SLOTS + 16], rcx
    mov [rbp - IN_SLOTS + 24], rcx
    mov [rbp - IN_SLOTS + 32], rcx
    IT_BUILD IN_SLOTS, 5
    IT_NEW_OUT
END_FUNC itertools_groupby_new

;; gb_step(rdi = groupby) -> rax = 1; the next item is read ahead, 0 when there
;;   is none
;; Fails: 0?
DEF_FUNC_LOCAL gb_step, 8       ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    NEXT GB_IT
    test rax, rax
    jz .out
    mov r12, rax
    mov rdi, [rbx + GB_KEYFN]   ; never replaced
    IS_NONE rdi
    je .own_key
    mov rsi, rax
    call it_call1
    ERR_NULL .drop
    mov r13, rax
    jmp .store
.own_key:
    mov r13, rax
    INCREF_V r13, rcx
.store:
    PUT GB_VALUE, r12
    PUT GB_KEY, r13
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.drop:
    DECREF_V r12, rcx
    xor eax, eax
    jmp .out
END_FUNC gb_step

;; gb_same(rdi = groupby, rsi = iterator, rdx = its slot) -> rax = 1 if the key
;;   in the slot is the key read ahead, else 0; either one missing is 2
;; Fails: -1
GBS_IT    equ 8
GBS_SLOT  equ 16
GBS_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL gb_same, GBS_FRAME
    push rbx
    push r12
    mov [rbp - GBS_IT], rsi
    mov [rbp - GBS_SLOT], rdx
    mov esi, GB_KEY
    call it_take
    mov r12, rax
    mov rdi, [rbp - GBS_IT]
    mov rsi, [rbp - GBS_SLOT]
    call it_take
    mov rbx, rax
    test rax, rax
    jz .missing
    test r12, r12
    jz .missing
    mov rdi, rax
    mov rsi, r12
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 is this function's too
    jmp .have
.missing:
    mov eax, 2
.have:
    mov [rbp - GBS_IT], rax
    XDECREF_V rbx, rcx
    XDECREF_V r12, rcx
    mov rax, [rbp - GBS_IT]
    pop r12
    pop rbx
    leave
    ret
END_FUNC gb_same

;; itertools_groupby_next(rdi = groupby) -> rax = (key, group)
;; Fails: 0?
DEF_FUNC_LOCAL itertools_groupby_next
    push rbx
    push r12
    mov rbx, rdi
    lock inc qword [rbx + GB_GROUP]
.look:
    cmp qword [rbx + GB_KEY], 0
    je .step                    ; nothing read ahead
    cmp qword [rbx + GB_TARGET], 0
    je .found
    mov rdi, rbx
    mov rsi, rbx
    mov edx, GB_TARGET
    call gb_same                ; err: -1 is below 0
    test rax, rax
    js .stop
    jz .found
.step:
    mov rdi, rbx
    call gb_step                ; err: 0 ends it too
    test rax, rax
    jnz .look
.stop:
    call itertools_stop
.out:
    pop r12
    pop rbx
    leave
    ret
.found:
    TAKE_OR_NONE GB_KEY
    mov r12, rax
    INCREF_V rax, rcx
    PUT GB_TARGET, rax
    mov rdi, rbx
    mov rsi, r12
    lea rdx, [rel itertools__grouper_type]
    call gr_make
    mov rdi, r12
    mov rsi, rax
    call it_pair                ; err: 0 is this function's too
    jmp .out
END_FUNC itertools_groupby_next

;; itertools_groupby_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools_groupby_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    xor r12d, r12d
    cmp qword [rbx + GB_TARGET], 0
    je .no_state
    cmp qword [rbx + GB_KEY], 0
    je .no_state
    cmp qword [rbx + GB_VALUE], 0
    je .no_state
    TAKE_OR_NONE GB_KEY
    push rax
    push rax
    TAKE_OR_NONE GB_VALUE
    mov [rsp], rax
    TAKE_OR_NONE GB_TARGET
    mov rdx, rax
    pop rsi
    pop rdi
    call it_tuple3
    ERR_NULL .out
    mov r12, rax
.no_state:
    PAIR GB_IT, GB_KEYFN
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
END_FUNC itertools_groupby_method_reduce

;; itertools_groupby_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools_groupby_method_setstate
    push rbx
    push r12
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    call it_pickle_warn
    ERR_NULL .out
    mov rdi, r12
    mov esi, 3
    mov edx, 3
    call it_state
    ERR_NULL .out
    mov r12, [r12 + PyTupleObject.ob_item]
%macro FROM_STATE 2             ; %1 = slot, %2 = where in the state
    mov rax, [r12 + 8 * %2]
    INCREF_V rax, rcx
    PUT %1, rax
%endmacro
    FROM_STATE GB_KEY, 0
    FROM_STATE GB_VALUE, 1
    FROM_STATE GB_TARGET, 2
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools_groupby_method_setstate

;; gr_make(rdi = groupby, rsi = the group's key, rdx = the class) -> rax = the
;;   groupby's live group
GRM_SLOTS equ 16
GRM_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL gr_make, GRM_FRAME
    push rbx
    mov rbx, rdi
    INCREF rdi
    INCREF_V rsi, rcx
    mov [rbp - GRM_SLOTS], rdi
    mov [rbp - GRM_SLOTS + 8], rsi
    mov rdi, rdx
    lea rsi, [rbp - GRM_SLOTS]
    mov edx, 2
    call it_build
    mov ecx, 1
    lock xadd [rbx + GB_GROUP], rcx
    inc rcx
    mov [rax + GR_GROUP], rcx
    pop rbx
    leave
    ret
END_FUNC gr_make

;; itertools__grouper_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools__grouper_new, IN_FRAME   ; lint: callee-saved
    IT_POSITIONAL _grouper, 2, 2
    mov rdi, [r12]
    call value_type
    mov rdi, rax
    lea rsi, [rel itertools_groupby_type]
    call type_is_subtype
    test eax, eax
    jz .refuse
    mov rdi, [r12]
    mov rsi, [r12 + ARG1]
    mov rdx, rbx
    call gr_make
    IT_NEW_OUT
.refuse:
    CSTRING rdi, "_grouper() argument 1 must be itertools.groupby, not %A"
    mov rsi, [r12]
    call it_wrong_type
    jmp .fail
END_FUNC itertools__grouper_new

;; itertools__grouper_next(rdi = _grouper) -> rax = the group's next item
;; Fails: 0?
DEF_FUNC_LOCAL itertools__grouper_next
    push rbx
    push r12
    mov r12, rdi
    mov rbx, [rdi + GR_PARENT]  ; never replaced, but the collector empties it
    test rbx, rbx
    jz .stop
    mov rax, [rdi + GR_GROUP]
    cmp rax, [rbx + GB_GROUP]
    jne .stop                   ; the groupby has moved on
    cmp qword [rbx + GB_VALUE], 0
    jne .look
    mov rdi, rbx
    call gb_step                ; err: 0 ends it too
    test rax, rax
    jz .stop
.look:
    mov rdi, rbx
    mov rsi, r12
    mov edx, GR_TARGET
    call gb_same                ; err: -1 is not 1
    cmp rax, 1
    jne .stop
    OBJ_LOCK rbx
    mov r12, [rbx + GB_VALUE]   ; 0 when a call from __eq__ took it
    mov qword [rbx + GB_VALUE], 0
    mov rdi, [rbx + GB_KEY]
    mov qword [rbx + GB_KEY], 0
    OBJ_UNLOCK rbx
    XDECREF_V rdi, rcx
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.stop:
    call itertools_stop
    jmp .out
END_FUNC itertools__grouper_next

;; itertools__grouper_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools__grouper_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    mov rcx, [rbx + GR_PARENT]
    mov rax, [rbx + GR_GROUP]
    cmp rax, [rcx + GB_GROUP]
    jne .over
    PAIR GR_PARENT, GR_TARGET
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    jmp .build
.over:                          ; (iter, ((),))
    xor edi, edi
    call tuple_new
    mov rdi, rax
    call it_tuple1              ; err: passed on
    mov r12, rax
    extern async_import_attr
    CSTRING rdi, "builtins"
    CSTRING rsi, "iter"
    call async_import_attr
    ERR_NULL .drop
    mov rdi, rax
    mov rsi, r12
    mov r12, rax
    xor ecx, ecx
    call it_reduce              ; err: 0 is this function's too
    push rax
    push rax
    mov rdi, r12
    call obj_decref
    pop rax
    pop rax
    jmp .out
.build:
    xor ecx, ecx
    call it_reduce              ; err: 0 is this function's too
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    mov rdi, r12
    call obj_decref
    xor eax, eax
    jmp .out
END_FUNC itertools__grouper_method_reduce

;; ############################################################################
;; tee
;; ############################################################################

; What the branches of a tee share: a list of these, each with up to
; TD_CELLS items of the one iterator.
TD_CELLS  equ 57
TD_IT     equ IT_SLOT(0)
TD_NEXT   equ IT_SLOT(1)        ; the next _tee_dataobject, or 0
TD_VALUES equ IT_SLOT(2)
TD_READ   equ ItObj.x           ; how many of .values are there
TD_INSIDE equ ItObj.y           ; 1 while the iterator is asked for one

TE_DATA   equ IT_SLOT(0)
TE_INDEX  equ ItObj.x

;; td_make(rdi = an iterator, or any Value _tee_dataobject() is given) -> rax = a _tee_dataobject of it, owned
TDM_SLOTS equ 16
TDM_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL td_make, TDM_FRAME
    INCREF_V rdi, rcx
    mov [rbp - TDM_SLOTS], rdi
    mov qword [rbp - TDM_SLOTS + 8], 0
    lea rdi, [rel itertools__tee_dataobject_type]
    lea rsi, [rbp - TDM_SLOTS]
    mov edx, 2
    call it_build
    leave
    ret
END_FUNC td_make

;; td_add(rdi = _tee_dataobject, rsi = a Value whose reference it takes) ->
;;   nothing
DEF_FUNC_BARE_LOCAL td_add
    mov rcx, [rdi + TD_READ]
    mov [rdi + TD_VALUES + rcx*8], rsi
    inc qword [rdi + TD_READ]
    inc qword [rdi + ItObj.nv]  ; now the collector sees it
    ret
END_FUNC td_add

;; td_item(rdi = _tee_dataobject, rsi = an index) -> rax = that item, read from
;;   the iterator if no branch has yet
;; Fails: 0?
DEF_FUNC_LOCAL td_item
    push rbx
    push r12
    mov rbx, rdi
    OBJ_LOCK rbx
    cmp rsi, [rbx + TD_READ]
    jae .read
    mov rax, [rbx + TD_VALUES + rsi*8]
    test rax, rax               ; 0 once the collector has emptied it
    jz .have
    INCREF_V rax, rcx
.have:
    OBJ_UNLOCK rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.read:
    V_TEST_PTR_M [rbx + TD_IT], rax
    ja .not_iterator
    mov rax, [rbx + TD_INSIDE]
    mov qword [rbx + TD_INSIDE], 1
    OBJ_UNLOCK rbx
    test rax, rax
    jnz .inside
    NEXT TD_IT
    OBJ_LOCK rbx
    mov qword [rbx + TD_INSIDE], 0
    test rax, rax
    jz .ended
    mov r12, rax
    INCREF_V rax, rcx
    mov rdi, rbx
    mov rsi, rax
    call td_add
    OBJ_UNLOCK rbx
    mov rax, r12
    jmp .out
.ended:
    OBJ_UNLOCK rbx
    jmp .out
.not_iterator:                  ; _tee_dataobject(5, [], None)
    OBJ_UNLOCK rbx
    CSTRING rdi, "'%A' object is not an iterator"
    mov rsi, [rbx + TD_IT]
    call it_wrong_type
    jmp .out
.inside:
    SET_EXC exc_RuntimeError_type, "cannot re-enter the tee iterator"
    xor eax, eax
    jmp .out
END_FUNC td_item

;; td_next(rdi = _tee_dataobject) -> rax = the one after it, owned
DEF_FUNC_LOCAL td_next
    push rbx
    push r12
    mov rbx, rdi
    TAKE TD_NEXT
    test rax, rax
    jnz .out
    mov rdi, [rbx + TD_IT]      ; never replaced
    call td_make
    mov r12, rax
    OBJ_LOCK rbx
    mov rcx, [rbx + TD_NEXT]
    test rcx, rcx
    jnz .raced
    INCREF rax
    mov [rbx + TD_NEXT], rax
    OBJ_UNLOCK rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.raced:                         ; another thread's is there
    INCREF rcx
    OBJ_UNLOCK rbx
    mov rbx, rcx
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    jmp .out
END_FUNC td_next

;; itertools__tee_dataobject_new(rdi = class, rsi = args, rdx = how many) ->
;;   rax = an instance
;; Fails: 0
DEF_FUNC_LOCAL itertools__tee_dataobject_new, IN_FRAME
    push rbx
    push r12
    push r13
    mov r12, rsi
    mov rsi, rdx
    lea rdx, [rel itertools__tee_dataobject_type]
    CSTRING rcx, "teedataobject"
    mov r8d, 3
    mov r9d, 3
    call it_args
    ERR_M1 .fail
    mov rdi, [r12 + ARG1]
    call value_type
    REQUIRE_LIST_TYPE rax, rcx, .not_list
    mov rdi, [r12]
    call td_make
    mov r13, rax
    mov rbx, [r12 + ARG1]
    ; As many as fit; a longer list is refused below.
    OBJ_LOCK rbx
    mov r8, [rbx + PyListObject.ob_size]
    mov r9, [rbx + PyListObject.ob_item]
    xor edx, edx
.next:
    cmp rdx, r8
    jae .copied
    cmp rdx, TD_CELLS
    jae .copied
    mov rsi, [r9 + rdx*8]
    INCREF_V rsi, rcx
    mov rdi, r13
    call td_add
    inc rdx
    jmp .next
.copied:
    OBJ_UNLOCK rbx
    mov r12, [r12 + ARG2]
    cmp r8, TD_CELLS
    ja .invalid
    IS_NONE r12
    je .whole
    cmp r8, TD_CELLS            ; one after it, only when it is full
    jne .invalid
    mov rdi, r12
    call value_type
    IS_TYPE rax, itertools__tee_dataobject_type
    jne .invalid
    INCREF r12
    mov [r13 + TD_NEXT], r12
.whole:
    mov rax, r13
    IT_NEW_OUT
.invalid:
    mov rdi, r13
    call obj_decref
    SET_EXC exc_ValueError_type, "Invalid arguments"
    jmp .fail
.not_list:
    CSTRING rdi, "teedataobject() argument 2 must be list, not %A"
    mov rsi, [r12 + ARG1]
    call it_wrong_type
    jmp .fail
END_FUNC itertools__tee_dataobject_new

;; itertools__tee_dataobject_method_reduce(rdi = args) -> rax = the pickled
;;   form
;; Fails: 0
DEF_FUNC itertools__tee_dataobject_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    mov edi, TD_CELLS
    call list_new
    mov r12, rax
    OBJ_LOCK rbx
    mov rcx, [rbx + TD_READ]
    mov [r12 + PyListObject.ob_size], rcx
    mov rdi, [r12 + PyListObject.ob_item]
.next:
    dec rcx
    js .copied
    mov rax, [rbx + TD_VALUES + rcx*8]
    INCREF_V rax, rdx
    mov [rdi + rcx*8], rax
    jmp .next
.copied:
    OBJ_UNLOCK rbx
    TAKE_OR_NONE TD_NEXT
    push rax
    push rax
    TAKE_OR_NONE TD_IT
    mov rdi, rax
    mov rsi, r12
    pop rdx
    pop rdx
    call it_tuple3              ; err: passed on
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    xor ecx, ecx
    call it_reduce              ; err: 0 is this function's too
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC itertools__tee_dataobject_method_reduce

;; te_make(rdi = a _tee_dataobject whose reference it takes, rsi = an index) ->
;;   rax = a _tee there
TEM_SLOT  equ 8
TEM_INDEX equ 16
TEM_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL te_make, TEM_FRAME
    mov [rbp - TEM_SLOT], rdi
    mov [rbp - TEM_INDEX], rsi
    lea rdi, [rel itertools__tee_type]
    lea rsi, [rbp - TEM_SLOT]
    mov edx, 1
    call it_build
    mov rcx, [rbp - TEM_INDEX]
    mov [rax + TE_INDEX], rcx
    leave
    ret
END_FUNC te_make

;; te_copy(rdi = _tee) -> rax = another at the same place
DEF_FUNC_LOCAL te_copy
    OBJ_LOCK rdi
    mov rax, [rdi + TE_DATA]
    INCREF rax
    mov rsi, [rdi + TE_INDEX]
    OBJ_UNLOCK rdi
    mov rdi, rax
    call te_make
    leave
    ret
END_FUNC te_copy

;; te_of(rdi = a Value) -> rax = a _tee of what it gives; a copy, of a _tee
;; Fails: 0
DEF_FUNC_LOCAL te_of
    push rbx
    push r12
    call get_iterator
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    IS_OBJ_TYPE rax, itertools__tee_type
    je .copy
    call td_make
    mov rdi, rax
    xor esi, esi
    call te_make
    jmp .have
.copy:
    call te_copy
.have:
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC te_of

;; itertools__tee_new(rdi = class, rsi = args, rdx = how many) -> rax = an
;;   instance
;; Fails: 0
DEF_FUNC_LOCAL itertools__tee_new, IN_FRAME   ; lint: callee-saved
    IT_POSITIONAL _tee, 1, 1
    mov rdi, [r12]
    call te_of                  ; err: 0 is this function's too
    IT_NEW_OUT
END_FUNC itertools__tee_new

;; itertools__tee_next(rdi = _tee) -> rax = the next item
;; Fails: 0?
DEF_FUNC_LOCAL itertools__tee_next, 8   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
.again:
    OBJ_LOCK rbx
    mov r12, [rbx + TE_DATA]
    test r12, r12
    jz .cleared
    INCREF r12
    mov r13, [rbx + TE_INDEX]
    OBJ_UNLOCK rbx
    cmp r13, TD_CELLS
    jae .jump
    mov rdi, r12
    mov rsi, r13
    call td_item                ; err: 0 is this function's too
    test rax, rax
    jz .drop_data
    OBJ_LOCK rbx
    cmp [rbx + TE_DATA], r12
    jne .moved
    inc r13
    mov [rbx + TE_INDEX], r13
.moved:
    OBJ_UNLOCK rbx
.drop_data:
    mov r13, rax
    mov rdi, r12
    call obj_decref
    mov rax, r13
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.cleared:
    OBJ_UNLOCK rbx
    xor eax, eax
    jmp .out
.jump:
    mov rdi, r12
    call td_next
    OBJ_LOCK rbx
    cmp [rbx + TE_DATA], r12
    jne .jumped                 ; by another thread
    mov [rbx + TE_DATA], rax
    mov qword [rbx + TE_INDEX], 0
    mov rax, r12                ; the reference that slot had
.jumped:
    OBJ_UNLOCK rbx
    mov rdi, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    jmp .again
END_FUNC itertools__tee_next

;; itertools__tee_method_copy(rdi = args) -> rax = another at the same place
DEF_FUNC itertools__tee_method_copy
    mov rdi, [rdi]
    call te_copy
    leave
    ret
END_FUNC itertools__tee_method_copy

;; itertools__tee_method_reduce(rdi = args) -> rax = the pickled form
;; Fails: 0
DEF_FUNC itertools__tee_method_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    call it_pickle_warn
    ERR_NULL .out
    mov r12, [rbx + TE_INDEX]
    xor edi, edi
    call tuple_new
    mov rdi, rax
    call it_tuple1              ; err: passed on
    push rax
    push rax
    TAKE_OR_NONE TE_DATA
    mov rdi, rax
    mov rsi, r12
    V_PACK_I64 rsi, rcx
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
END_FUNC itertools__tee_method_reduce

;; itertools__tee_method_setstate(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC itertools__tee_method_setstate, 8      ; + 3 pushes = 32, 16-aligned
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
    mov rdi, r13
    call value_type
    IS_TYPE rax, itertools__tee_dataobject_type
    jne .not_data
    mov rdi, r12
    call it_c_int               ; err: rdx, below
    test edx, edx
    jnz .fail
    cmp rax, TD_CELLS
    ja .range                   ; or below 0
    mov r12, rax
    INCREF r13
    OBJ_LOCK rbx
    mov rdi, [rbx + TE_DATA]
    mov [rbx + TE_DATA], r13
    mov [rbx + TE_INDEX], r12
    OBJ_UNLOCK rbx
    call obj_decref
    RET_NONE
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_data:
    CSTRING rdi, "argument 1 must be itertools._tee_dataobject, not %A"
    mov rsi, r13
    call it_wrong_type
    jmp .fail
.range:
    SET_EXC exc_ValueError_type, "Index out of range"
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools__tee_method_setstate

;; itertools_tee(rdi = args, rsi = how many) -> rax = a tuple of iterators
;; Fails: 0
DEF_FUNC itertools_tee, 8       ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, [rdi]
    mov r12d, 2
    cmp rsi, 2
    jb .have_n
    mov rdi, [rdi + ARG1]
    call it_n
    ERR_M1 .fail
    mov r12, rax
    test rax, rax
    js .negative
.have_n:
    mov rdi, r12
    call tuple_new
    mov r13, rax
    test r12, r12
    jz .out
    mov rdi, rbx
    call te_of
    ERR_NULL .drop
    mov rbx, rax
.next:                          ; from the last down, as none can be read yet
    dec r12
    mov rcx, [r13 + PyTupleObject.ob_item]
    mov [rcx + r12*8], rbx
    jz .whole
    mov rdi, rbx
    call te_copy
    mov rbx, rax
    jmp .next
.whole:
    mov rax, r13
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.drop:
    mov rdi, r13
    call obj_decref
    jmp .fail
.negative:
    SET_EXC exc_ValueError_type, "n must be >= 0"
.fail:
    xor eax, eax
    jmp .out
END_FUNC itertools_tee

section .rodata
CLINIC_SPEC it_spec_groupby, "groupby", 0, 1, 2, 2, "iterable", "key"
NAMED_TYPE groupby, 5
NAMED_TYPE _grouper, 2, TYPE_FLAG_FINAL
NAMED_TYPE _tee, 1, TYPE_FLAG_FINAL
section .rodata
it_tp_name__tee_dataobject: db "itertools._tee_dataobject", 0
section .data
IT_TYPE itertools__tee_dataobject_type, it_tp_name__tee_dataobject, 2 + TD_CELLS, 0, itertools__tee_dataobject_new, TYPE_FLAG_FINAL, 0
