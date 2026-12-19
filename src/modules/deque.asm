; deque.asm - native `_collectionscore` module: collections.deque and its two
; iterators.
;
; A deque is a ring buffer of Values whose capacity is a power of two (or no
; buffer at all).  Element i is at (dq_head + i) & (dq_cap - 1), so both ends
; move without moving the contents.  dq_state counts the changes of shape an
; iterator must notice; storing to an element is not one, nor is reverse().
;
; Every read or write of the fields is under the deque's OBJ_LOCK, and an
; element that leaves is released after the lock is dropped.  The operations
; that run Python per element (comparison, repr, +) work from a list snapshot
; or re-read the shape at each step.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"

extern add_class_getitem
extern ap_free
extern ap_malloc
extern ap_memcpy
extern bool_false
extern bool_true
extern binop_is_count
extern builtin_func_new
extern call_iternext
extern dict_add_builtin_func
extern dict_add_getset
extern dict_new
extern dict_set_str
extern exc_IndexError_type
extern exc_MemoryError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern get_iterator
extern instance_setattr
extern iter_clear_one
extern iter_self
extern iter_traverse_one
extern list_new_filled_untracked
extern list_richcompare
extern list_type
extern math_bind_kw_named
extern module_new
extern new_check_class
extern obj_as_index
extern obj_as_index_clamped_msg
extern obj_as_index_msg
extern obj_as_index_seq
extern obj_call_n
extern obj_decref
extern obj_repr
extern obj_richcompare_bool
extern obj_getattr_raw
extern seq_repeat_count
extern set_type_error_counted
extern set_type_error_with_name
extern set_value_error_with_repr2
extern snprintf
extern str_from_cstr_heap
extern str_new_heap
extern tuple_new
extern tuple_type
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern val_from_i64

struc PyDequeObject
    OB_HEAD
    .dq_count:      resq 1  ; +24  live elements
    .dq_buf:        resq 1  ; +32  Value[dq_cap], or 0
    .dq_head:       resq 1  ; +40  index of element 0
    .dq_cap:        resq 1  ; +48  a power of two, or 0
    .dq_maxlen:     resq 1  ; +56  -1 when unbounded
    .dq_state:      resq 1  ; +64  bumped when the shape changes
endstruc

; it_seq is where PyListIterObject has it, for iter_traverse_one/iter_clear_one.
struc PyDequeIterObject
    OB_HEAD
    .it_seq:        resq 1  ; +24  the deque
    .it_index:      resq 1  ; +32  the next element, from the end it walks from
    .it_state:      resq 1  ; +40  the deque's dq_state at the start
    .it_counter:    resq 1  ; +48  elements left
endstruc

DQ_MIN_CAP equ 8

; Branch to %2 unless the pointer in %1 is a deque.  Calls; %1 is callee-saved.
%macro DQ_REQUIRE 2
    V_TEST_PTR %1, rax
    ja %2
    IS_OBJ_TYPE %1, deque_type
    je %%ok
    mov rdi, [%1 + PyObject.ob_type]
    lea rsi, [rel deque_type]
    call type_is_subtype
    test eax, eax
    jz %2
%%ok:
%endmacro

section .text

;; ============================================================================
;; dq_grow(rdi = deque, locked) -> rax = 0
;; Fails: -1
;; Doubles the buffer and puts element 0 at its start.
;; ============================================================================
DQG_SELF  equ 8
DQG_CAP   equ 16
DQG_NEW   equ 24
DQG_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dq_grow, DQG_FRAME
    mov [rbp - DQG_SELF], rdi
    mov rax, [rdi + PyDequeObject.dq_cap]
    add rax, rax
    jnz .have_cap
    mov eax, DQ_MIN_CAP
.have_cap:
    mov [rbp - DQG_CAP], rax
    lea rdi, [rax*8]
    call ap_malloc
    test rax, rax
    jz .no_memory
    mov [rbp - DQG_NEW], rax

    ; The old buffer is full: [head, cap) then [0, head).
    mov rcx, [rbp - DQG_SELF]
    mov rsi, [rcx + PyDequeObject.dq_buf]
    test rsi, rsi
    jz .store
    mov rdi, rax
    mov r8, [rcx + PyDequeObject.dq_head]
    mov rdx, [rcx + PyDequeObject.dq_cap]
    sub rdx, r8
    shl rdx, 3
    lea rsi, [rsi + r8*8]
    call ap_memcpy
    mov rcx, [rbp - DQG_SELF]
    mov rdx, [rcx + PyDequeObject.dq_head]
    test rdx, rdx
    jz .free_old
    mov rdi, [rcx + PyDequeObject.dq_cap]
    sub rdi, rdx
    shl rdi, 3
    add rdi, [rbp - DQG_NEW]
    shl rdx, 3
    mov rsi, [rcx + PyDequeObject.dq_buf]
    call ap_memcpy
.free_old:
    mov rcx, [rbp - DQG_SELF]
    mov rdi, [rcx + PyDequeObject.dq_buf]
    call ap_free
.store:
    mov rcx, [rbp - DQG_SELF]
    mov rax, [rbp - DQG_NEW]
    mov [rcx + PyDequeObject.dq_buf], rax
    mov rax, [rbp - DQG_CAP]
    mov [rcx + PyDequeObject.dq_cap], rax
    mov qword [rcx + PyDequeObject.dq_head], 0
    xor eax, eax
    leave
    ret
.no_memory:
    SET_EXC exc_MemoryError_type, "out of memory"
    mov rax, -1
    leave
    ret
END_FUNC dq_grow

;; ============================================================================
;; dq_push_right(rdi = deque, rsi = item Value, reference taken) -> rax = 0
;; Fails: -1
;; At maxlen the element at the other end goes.
;; ============================================================================
%macro DEF_DQ_PUSH 2            ; %1 = right or left, %2 = 1 for left
DEF_FUNC_LOCAL dq_push_%1
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    OBJ_LOCK rbx
    inc qword [rbx + PyDequeObject.dq_state]
    mov rax, [rbx + PyDequeObject.dq_count]
    cmp rax, [rbx + PyDequeObject.dq_maxlen]
    je %%full
    cmp rax, [rbx + PyDequeObject.dq_cap]
    je %%grow
%%room:
    mov rcx, [rbx + PyDequeObject.dq_head]
    mov rdx, [rbx + PyDequeObject.dq_cap]
    dec rdx
%if %2
    dec rcx
    and rcx, rdx
    mov [rbx + PyDequeObject.dq_head], rcx
%else
    add rcx, rax
    and rcx, rdx
%endif
    mov rdx, [rbx + PyDequeObject.dq_buf]
    mov [rdx + rcx*8], r12
    inc rax
    mov [rbx + PyDequeObject.dq_count], rax
    OBJ_UNLOCK rbx
%%done:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
%%grow:
    mov rdi, rbx
    call dq_grow
    ERR_M1 %%fail
    mov rax, [rbx + PyDequeObject.dq_count]
    jmp %%room
%%full:
    test rax, rax
    jz %%drop                   ; maxlen 0 keeps nothing
    mov r8, [rbx + PyDequeObject.dq_buf]
    mov rdx, [rbx + PyDequeObject.dq_cap]
    dec rdx
    mov rcx, [rbx + PyDequeObject.dq_head]
%if %2
    lea r9, [rcx + rax - 1]
    and r9, rdx                 ; the last element, which goes
    dec rcx
    and rcx, rdx                ; the new first, perhaps the same slot
    mov [rbx + PyDequeObject.dq_head], rcx
%else
    mov r9, rcx                 ; the first element, which goes
    add rcx, rax
    and rcx, rdx                ; the new last, perhaps the same slot
    lea r10, [r9 + 1]
    and r10, rdx
    mov [rbx + PyDequeObject.dq_head], r10
%endif
    mov r10, [r8 + r9*8]
    mov [r8 + rcx*8], r12
    mov r12, r10
%%drop:
    OBJ_UNLOCK rbx
    DECREF_V r12, rcx
    jmp %%done
%%fail:
    OBJ_UNLOCK rbx
    DECREF_V r12, rcx
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC dq_push_%1
%endmacro

DEF_DQ_PUSH right, 0
;; dq_push_left(rdi = deque, rsi = item Value, reference taken) -> rax = 0
;; Fails: -1
DEF_DQ_PUSH left, 1

;; ============================================================================
;; dq_detach_all(rdi = deque) -> nothing; the deque is empty
;; Takes the buffer under the lock and releases the elements outside it.
;; ============================================================================
DEF_FUNC_LOCAL dq_detach_all, 8         ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
    OBJ_LOCK rdi
    inc qword [rdi + PyDequeObject.dq_state]
    mov rbx, [rdi + PyDequeObject.dq_buf]
    mov r12, [rdi + PyDequeObject.dq_head]
    mov r13, [rdi + PyDequeObject.dq_count]
    mov r14, [rdi + PyDequeObject.dq_cap]
    xor eax, eax
    mov [rdi + PyDequeObject.dq_buf], rax
    mov [rdi + PyDequeObject.dq_head], rax
    mov [rdi + PyDequeObject.dq_count], rax
    mov [rdi + PyDequeObject.dq_cap], rax
    OBJ_UNLOCK rdi
    dec r14
    xor r15d, r15d
.loop:
    cmp r15, r13
    jae .free
    lea rcx, [r12 + r15]
    and rcx, r14
    mov rax, [rbx + rcx*8]
    inc r15
    DECREF_V rax, rcx
    jmp .loop
.free:
    test rbx, rbx
    jz .done
    mov rdi, rbx
    call ap_free
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dq_detach_all

;; ============================================================================
;; dq_snapshot(rdi = deque) -> rax = a new PyListObject of its elements
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL dq_snapshot, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
.retry:
    mov r12, [rbx + PyDequeObject.dq_count]
    mov rdi, r12
    call list_new_filled_untracked
    test rax, rax
    jz .out
    mov r13, rax
    OBJ_LOCK rbx
    cmp r12, [rbx + PyDequeObject.dq_count]
    jne .moved
    mov rdi, [r13 + PyListObject.ob_item]
    mov rsi, [rbx + PyDequeObject.dq_buf]
    mov rcx, [rbx + PyDequeObject.dq_head]
    mov r8, [rbx + PyDequeObject.dq_cap]
    dec r8
    xor r9d, r9d
.copy:
    cmp r9, r12
    jae .copied
    mov rax, [rsi + rcx*8]
    INCREF_V rax, rdx
    mov [rdi + r9*8], rax
    inc rcx
    and rcx, r8
    inc r9
    jmp .copy
.copied:
    mov [r13 + PyListObject.ob_size], r12
    OBJ_UNLOCK rbx
    mov rdi, r13
    call gc_track
    mov rax, r13
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.moved:
    ; Another thread changed the length: start again with the new one.
    OBJ_UNLOCK rbx
    mov qword [r13 + PyListObject.ob_size], 0
    mov rdi, r13
    call gc_track
    mov rdi, r13
    call obj_decref
    jmp .retry
END_FUNC dq_snapshot

;; ============================================================================
;; dq_extend(rdi = deque, rsi = iterable Value, rdx = dq_push_right or _left)
;;   -> rax = 0
;; Fails: -1
;; ============================================================================
DQE_PUSH  equ 8
DQE_OWNED equ 16            ; what the loop reads from
DQE_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dq_extend, DQE_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - DQE_PUSH], rdx
    cmp rdi, rsi
    je .self
    V_TEST_PTR rsi, rax
    ja .iterator
    mov rax, rsi
    IS_OBJ_TYPE rsi, tuple_type
    je .sequence
    IS_OBJ_TYPE rsi, list_type
    jne .iterator
.sequence:
    ; The two keep ob_size and ob_item at the same offsets.
    INCREF_OBJ rax, rcx
    jmp .have_sequence
.self:
    call dq_snapshot
    ERR_NULL .fail
.have_sequence:
    mov r12, rax
    xor r13d, r13d
.seq_loop:
    OBJ_LOCK r12
    cmp r13, [r12 + PyListObject.ob_size]
    jae .seq_end
    mov rax, [r12 + PyListObject.ob_item]
    mov rsi, [rax + r13*8]
    INCREF_V rsi, rax
    OBJ_UNLOCK r12
    inc r13
    mov rdi, rbx
    call [rbp - DQE_PUSH]
    ERR_M1 .drop_fail
    jmp .seq_loop
.seq_end:
    OBJ_UNLOCK r12
.drop:
    mov rdi, r12
    call obj_decref
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret

.iterator:
    mov rdi, rsi
    call get_iterator
    ERR_NULL .fail
    mov r12, rax
.iter_loop:
    mov rdi, r12
    call call_iternext
    ERR_PENDING .drop_fail
    test rax, rax
    jz .drop
    mov rdi, rbx
    mov rsi, rax
    call [rbp - DQE_PUSH]
    ERR_M1 .drop_fail
    jmp .iter_loop

.drop_fail:
    mov rdi, r12
    call obj_decref
.fail:
    mov rax, -1
    jmp .out
END_FUNC dq_extend

;; ============================================================================
;; dq_rotate_locked(rdi = deque, locked; rsi = steps to the right) -> nothing
;; ============================================================================
DEF_FUNC_BARE_LOCAL dq_rotate_locked
    mov rcx, [rdi + PyDequeObject.dq_count]
    cmp rcx, 1
    jbe .done
    inc qword [rdi + PyDequeObject.dq_state]
    ; The remainder, brought to the shorter way round: (-count/2, count/2].
    mov rax, rsi
    cqo
    idiv rcx
    mov rsi, rdx
    mov rax, rcx
    shr rax, 1
    cmp rsi, rax
    jle .not_long_right
    sub rsi, rcx
.not_long_right:
    neg rax
    cmp rsi, rax
    jge .reduced
    add rsi, rcx
.reduced:
    mov r8, [rdi + PyDequeObject.dq_buf]
    mov r9, [rdi + PyDequeObject.dq_cap]
    dec r9
    mov rax, [rdi + PyDequeObject.dq_head]
    test rsi, rsi
    js .left
.right:
    jz .store
    dec rax
    and rax, r9
    lea r10, [rax + rcx]
    and r10, r9
    mov r10, [r8 + r10*8]
    mov [r8 + rax*8], r10
    dec rsi
    jmp .right
.left:
    lea r10, [rax + rcx]
    and r10, r9
    mov r11, [r8 + rax*8]
    mov [r8 + r10*8], r11
    inc rax
    and rax, r9
    inc rsi
    jnz .left
.store:
    mov [rdi + PyDequeObject.dq_head], rax
.done:
    ret
END_FUNC dq_rotate_locked

;; ============================================================================
;; dq_new_exact(rdi = maxlen or -1) -> rax = an empty deque
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL dq_new_exact, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov edi, PyDequeObject_size
    lea rsi, [rel deque_type]
    call gc_alloc
    test rax, rax
    jz .out
    xor ecx, ecx
    mov [rax + PyDequeObject.dq_count], rcx
    mov [rax + PyDequeObject.dq_buf], rcx
    mov [rax + PyDequeObject.dq_head], rcx
    mov [rax + PyDequeObject.dq_cap], rcx
    mov [rax + PyDequeObject.dq_state], rcx
    mov [rax + PyDequeObject.dq_maxlen], rbx
    mov rbx, rax
    mov rdi, rax
    call gc_track
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dq_new_exact

;; ============================================================================
;; dq_alloc(rdi = type) -> rax = an empty deque
;; Fails: 0
;; ============================================================================
DTN_TYPE  equ 8
DTN_SIZE  equ 16
DTN_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dq_alloc, DTN_FRAME
    push rbx
    mov [rbp - DTN_TYPE], rdi
    mov rsi, rdi
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    mov [rbp - DTN_SIZE], rdi
    call gc_alloc
    test rax, rax
    jz .out
    mov rbx, rax
    ; The fields, and whatever a subclass keeps after them.
    xor ecx, ecx
    mov edx, PyObject_size
.zero:
    mov [rax + rdx], rcx
    add rdx, 8
    cmp rdx, [rbp - DTN_SIZE]
    jb .zero
    mov qword [rax + PyDequeObject.dq_maxlen], -1
    mov rdi, [rbp - DTN_TYPE]
    test dword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .track
    INCREF_OBJ rdi, rcx
.track:
    mov rdi, rbx
    call gc_track
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dq_alloc

;; ============================================================================
;; deque_tp_new(rdi = type, rsi = args, rdx = nargs) -> rax = the deque
;; Fails: 0
;; The whole construction: only deque itself is called through this slot.
;; ============================================================================
DTC_ARGS  equ 8
DTC_NARGS equ 16
DTC_KW    equ 24
DTC_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL deque_tp_new, DTC_FRAME
    push rbx
    mov [rbp - DTC_ARGS], rsi
    mov [rbp - DTC_NARGS], rdx
    xor eax, eax
    xchg rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - DTC_KW], rax     ; an allocation may run a finalizer
    call dq_alloc
    ERR_NULL .out
    mov rbx, rax
    mov rax, [rbp - DTC_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, rbx
    mov rsi, [rbp - DTC_ARGS]
    mov rdx, [rbp - DTC_NARGS]
    call dq_init
    ERR_M1 .drop
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.drop:
    mov rdi, rbx
    call obj_decref
    RET_NULL
    jmp .out
END_FUNC deque_tp_new

;; deque_method_new(args = (cls, ...), nargs) -> rax = an empty deque
;; Fails: 0
DEF_FUNC_LOCAL deque_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel deque_type]
    call new_check_class
    ERR_NULL .out
    mov qword [gs:ThreadState.kw_names_pending], 0  ; __init__ reads them
    mov rdi, rax
    call dq_alloc               ; err: its 0 is this function's own
.out:
    leave
    ret
END_FUNC deque_method_new

;; ============================================================================
;; dq_init(rdi = deque, rsi = args, rdx = nargs) -> rax = 0
;; Fails: -1
;; args is ([iterable[, maxlen]]), without self.
;; ============================================================================
DMI_ARGS   equ 8
DMI_MAXLEN equ 16           ; out[1]
DMI_ITER   equ 24           ; out[0], the lowest address
DMI_FRAME  equ 40           ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL dq_init, DMI_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    mov [rbp - DMI_ARGS], rdi
    xor eax, eax
    mov [rbp - DMI_MAXLEN], rax
    mov [rbp - DMI_ITER], rax
    cmp rsi, 2
    ja .too_many
    lea rdx, [rel dq_kwnames]
    lea rcx, [rbp - DMI_ITER]
    lea r8, [rel dq_n_deque]
    call math_bind_kw_named
    ERR_M1 .fail
    mov rdx, [rbp - DMI_ARGS]
    xor ecx, ecx
.positional:
    cmp rcx, rax
    jae .bound
    cmp qword [rbp - DMI_ITER + rcx*8], 0
    jne .twice
    mov r8, [rdx + rcx*8]
    mov [rbp - DMI_ITER + rcx*8], r8
    inc rcx
    jmp .positional
.bound:
    mov rdi, [rbp - DMI_MAXLEN]
    mov rax, -1
    test rdi, rdi
    jz .have_maxlen
    IS_NONE rdi
    je .have_maxlen
    CSTRING rsi, "an integer is required"
    call obj_as_index_msg
    ERR_M1 .fail
    test rax, rax
    js .negative
.have_maxlen:
    mov [rbx + PyDequeObject.dq_maxlen], rax
    cmp qword [rbx + PyDequeObject.dq_count], 0
    je .empty
    mov rdi, rbx
    call dq_detach_all
.empty:
    mov rsi, [rbp - DMI_ITER]
    test rsi, rsi
    jz .done
    mov rdi, rbx
    lea rdx, [rel dq_push_right]
    call dq_extend
    ERR_M1 .fail
.done:
    xor eax, eax
    pop rbx
    leave
    ret
.negative:
    FAIL exc_ValueError_type, "maxlen must be non-negative", .fail
.twice:
    FAIL exc_TypeError_type, "argument for deque() given by name and position", .fail
.too_many:
    mov qword [gs:ThreadState.kw_names_pending], 0
    CSTRING rdi, "deque() takes at most 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dq_init

;; deque_method_init(args = (self, [iterable, [maxlen]]), nargs) -> None
;; Fails: 0
DEF_FUNC_LOCAL deque_method_init
    lea rdx, [rsi - 1]
    lea rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call dq_init
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC deque_method_init

;; ============================================================================
;; deque_clear(rdi = deque) -> rax = 0; tp_clear
;; ============================================================================
DEF_FUNC_LOCAL deque_clear, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    call dq_detach_all
    ; What a subclass keeps after the fields.
    mov r12d, PyDequeObject_size
    mov rax, [rbx + PyObject.ob_type]
    mov r13, [rax + PyTypeObject.tp_basicsize]
.tail:
    cmp r12, r13
    jae .done
    xor eax, eax
    xchg rax, [rbx + r12]
    add r12, 8
    DECREF_V rax, rcx
    jmp .tail
.done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC deque_clear

;; ============================================================================
;; deque_dealloc(rdi = deque) -> nothing
;; ============================================================================
DEF_FUNC_LOCAL deque_dealloc
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call deque_clear
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    mov rdi, r12
    call obj_decref
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC deque_dealloc

;; ============================================================================
;; deque_traverse(rdi = deque, r14 = the visitor) -> nothing
;; ============================================================================
DEF_FUNC_LOCAL deque_traverse, 8        ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    xor r12d, r12d
.elements:
    cmp r12, [rbx + PyDequeObject.dq_count]
    jae .fields
    mov rcx, [rbx + PyDequeObject.dq_head]
    add rcx, r12
    mov rdx, [rbx + PyDequeObject.dq_cap]
    dec rdx
    and rcx, rdx
    mov rax, [rbx + PyDequeObject.dq_buf]
    mov rdi, [rax + rcx*8]
    inc r12
    VISIT_V rdi, rax
    jmp .elements
.fields:
    mov r13, [rbx + PyObject.ob_type]
    test dword [r13 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR r13
    mov r12d, PyDequeObject_size
.tail:
    cmp r12, [r13 + PyTypeObject.tp_basicsize]
    jae .done
    mov rdi, [rbx + r12]
    add r12, 8
    VISIT_V rdi, rax
    jmp .tail
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC deque_traverse

;; deque_len(rdi = deque) -> rax = its length
DEF_FUNC_BARE_LOCAL deque_len
    mov rax, [rdi + PyDequeObject.dq_count]
    ret
END_FUNC deque_len

;; ============================================================================
;; deque_item(rdi = deque, rsi = int64 index) -> rax = the element, owned
;; Fails: 0
;; sq_item: a negative index has already had the length added to it, if it is
;; going to.
;; ============================================================================
DEF_FUNC_LOCAL deque_item
    OBJ_LOCK rdi
    cmp rsi, [rdi + PyDequeObject.dq_count]
    jae .range
    add rsi, [rdi + PyDequeObject.dq_head]
    mov rax, [rdi + PyDequeObject.dq_cap]
    dec rax
    and rsi, rax
    mov rax, [rdi + PyDequeObject.dq_buf]
    mov rax, [rax + rsi*8]
    INCREF_V rax, rcx
    OBJ_UNLOCK rdi
    leave
    ret
.range:
    OBJ_UNLOCK rdi
    SET_EXC exc_IndexError_type, "deque index out of range"
    leave
    ret
END_FUNC deque_item

;; ============================================================================
;; deque_subscript(rdi = deque, rsi = key Value) -> rax = the element, owned
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL deque_subscript, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    V_IS_INT rsi, rax
    jb .convert
    mov rax, rsi
    V_TO_I64 rax
.index:
    test rax, rax
    jns .positive
    add rax, [rbx + PyDequeObject.dq_count]
.positive:
    mov rdi, rbx
    mov rsi, rax
    call deque_item             ; err: its 0 is this function's own
.out:
    pop rbx
    leave
    ret
.convert:
    mov rdi, rsi
    lea rsi, [rel dq_m_index]
    call obj_as_index_seq
    ERR_M1 .fail
    jmp .index
.fail:
    RET_NULL
    jmp .out
END_FUNC deque_subscript

;; ============================================================================
;; deque_ass_item(rdi = deque, rsi = int64 index, rdx = Value, or 0 to delete)
;;   -> eax = 0
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL deque_ass_item, 8        ; + 1 push = 16, 16-aligned
    push rbx
    INCREF_V rdx, rcx
    mov rbx, rdx
    OBJ_LOCK rdi
    mov rax, [rdi + PyDequeObject.dq_count]
    cmp rsi, rax
    jae .range
    test rbx, rbx
    jz .delete
    add rsi, [rdi + PyDequeObject.dq_head]
    mov rax, [rdi + PyDequeObject.dq_cap]
    dec rax
    and rsi, rax
    mov rax, [rdi + PyDequeObject.dq_buf]
    xchg rbx, [rax + rsi*8]
    jmp .release

.delete:
    ; Close the gap from the nearer end.
    inc qword [rdi + PyDequeObject.dq_state]
    mov r8, [rdi + PyDequeObject.dq_buf]
    mov r9, [rdi + PyDequeObject.dq_cap]
    dec r9
    mov r10, [rdi + PyDequeObject.dq_head]
    lea rcx, [r10 + rsi]
    and rcx, r9                 ; rcx = the gap
    mov rbx, [r8 + rcx*8]
    dec qword [rdi + PyDequeObject.dq_count]
    lea rdx, [rsi + rsi]
    cmp rdx, rax
    jae .from_right
.from_left:
    test rsi, rsi
    jz .left_done
    lea rdx, [rcx - 1]
    and rdx, r9
    mov rax, [r8 + rdx*8]
    mov [r8 + rcx*8], rax
    mov rcx, rdx
    dec rsi
    jmp .from_left
.left_done:
    inc r10
    and r10, r9
    mov [rdi + PyDequeObject.dq_head], r10
    jmp .release
.from_right:
    sub rax, rsi
    dec rax                     ; elements after the gap
.right_loop:
    test rax, rax
    jz .release
    lea rdx, [rcx + 1]
    and rdx, r9
    mov r11, [r8 + rdx*8]
    mov [r8 + rcx*8], r11
    mov rcx, rdx
    dec rax
    jmp .right_loop

.release:
    OBJ_UNLOCK rdi
    DECREF_V rbx, rcx
    xor eax, eax
    pop rbx
    leave
    ret
.range:
    OBJ_UNLOCK rdi
    DECREF_V rbx, rcx
    SET_EXC exc_IndexError_type, "deque index out of range"
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC deque_ass_item

;; ============================================================================
;; deque_ass_subscript(rdi = deque, rsi = key Value, rdx = Value or 0)
;;   -> eax = 0
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL deque_ass_subscript
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rdx
    mov rdi, rsi
    lea rsi, [rel dq_m_index]
    call obj_as_index_seq
    ERR_M1 .out
    test rax, rax
    jns .positive
    add rax, [rbx + PyDequeObject.dq_count]
.positive:
    mov rdi, rbx
    mov rsi, rax
    mov rdx, r12
    call deque_ass_item         ; err: its -1 is this function's own
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC deque_ass_subscript

;; ============================================================================
;; dq_find(rdi = deque, rsi = needle Value, rdx = start, rcx = stop,
;;         r8 = 1 to count every match) -> rax = index or count, edx = found
;; Fails: -1, with edx = 2 when the deque changed under it and nothing is
;;        pending, so each caller can name its own exception
;; ============================================================================
DQF_STATE equ 8
DQF_STOP  equ 16
DQF_COUNT equ 24            ; matches so far, or -1 to stop at the first
DQF_FRAME equ 32            ; + 4 pushes = 64, 16-aligned
DEF_FUNC_LOCAL dq_find, DQF_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov [rbp - DQF_STOP], rcx
    dec r8
    mov [rbp - DQF_COUNT], r8
    mov rax, [rbx + PyDequeObject.dq_state]
    mov [rbp - DQF_STATE], rax
.loop:
    OBJ_LOCK rbx
    mov rax, [rbp - DQF_STATE]
    cmp rax, [rbx + PyDequeObject.dq_state]
    jne .changed_locked
    cmp r13, [rbp - DQF_STOP]
    jge .exhausted
    cmp r13, [rbx + PyDequeObject.dq_count]
    jge .exhausted
    mov rcx, [rbx + PyDequeObject.dq_head]
    add rcx, r13
    mov rax, [rbx + PyDequeObject.dq_cap]
    dec rax
    and rcx, rax
    mov rax, [rbx + PyDequeObject.dq_buf]
    mov r14, [rax + rcx*8]
    INCREF_V r14, rax
    OBJ_UNLOCK rbx
    VALUE_EQ_FAST r14, r12, rax, .equal, .differs
    mov rdi, r14
    mov rsi, r12
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 is told from 0 and 1 below
    push rax
    sub rsp, 8
    DECREF_V r14, rcx
    add rsp, 8
    pop rax
    test eax, eax
    js .raised
    jz .next
    jmp .matched
.differs:
    DECREF_V r14, rcx
.next:
    inc r13
    jmp .loop
.equal:
    DECREF_V r14, rcx
.matched:
    cmp qword [rbp - DQF_COUNT], 0
    jl .found
    inc qword [rbp - DQF_COUNT]
    jmp .next
.found:
    mov rax, r13
    mov edx, 1
    jmp .out
.exhausted:
    OBJ_UNLOCK rbx
    mov rax, [rbp - DQF_COUNT]
    xor edx, edx
    jmp .out
.changed_locked:
    OBJ_UNLOCK rbx
    mov edx, 2
    mov rax, -1
    jmp .out
.raised:
    mov rax, -1
    xor edx, edx
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dq_find

;; dq_mutated() -> rax = -1, with RuntimeError pending
;; Fails: -1
DEF_FUNC_LOCAL dq_mutated
    SET_EXC exc_RuntimeError_type, "deque mutated during iteration"
    mov rax, -1
    leave
    ret
END_FUNC dq_mutated

;; ============================================================================
;; deque_contains(rdi = deque, rsi = Value) -> eax = 0 or 1
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL deque_contains
    xor edx, edx
    mov rcx, 0x7fffffffffffffff
    xor r8d, r8d
    call dq_find                ; err: edx tells its answers apart
    cmp edx, 2
    je .changed
    cmp rax, -1
    je .maybe_absent
    mov eax, 1
    leave
    ret
.maybe_absent:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .raised
    xor eax, eax
.raised:
    leave
    ret
.changed:
    call dq_mutated             ; err: its -1 is this function's own
    leave
    ret
END_FUNC deque_contains

;; ============================================================================
;; deque_concat(rdi = deque, rsi = other Value) -> rax = a new deque
;; Fails: 0
;; ============================================================================
DEF_FUNC deque_concat                   ; lint: exported (a DEF_SEQ_DUNDER names it)
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    DQ_REQUIRE r12, .not_deque
    mov rdi, rbx
    call dq_copy
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    lea rdx, [rel dq_push_right]
    call dq_extend
    ERR_M1 .drop
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    mov rdi, rbx
    call obj_decref
    RET_NULL
    jmp .out
.not_deque:
    CSTRING rdi, `can only concatenate deque (not "\x01") to deque`
    mov rsi, r12
    call set_type_error_with_name
    jmp .out
END_FUNC deque_concat

;; ============================================================================
;; dq_copy(rdi = deque) -> rax = a copy, through the constructor of a subclass
;; Fails: 0
;; ============================================================================
DQC_A1    equ 8
DQC_A0    equ 16
DQC_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dq_copy, DQC_FRAME
    push rbx
    push r12
    mov rbx, rdi
    IS_OBJ_TYPE rbx, deque_type
    jne .subclass
    mov rdi, [rbx + PyDequeObject.dq_maxlen]
    call dq_new_exact
    ERR_NULL .out
    mov r12, rax
    mov rdi, rbx
    call dq_snapshot
    ERR_NULL .drop
    mov rbx, rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel dq_push_right]
    call dq_extend              ; err: checked once the snapshot is dropped
    push rax
    push rax
    mov rdi, rbx
    call obj_decref
    pop rax
    pop rax
    test rax, rax
    js .drop
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    mov rdi, r12
    call obj_decref
    RET_NULL
    jmp .out

.subclass:
    mov [rbp - DQC_A0], rbx
    mov edx, 1
    mov rdi, [rbx + PyDequeObject.dq_maxlen]
    test rdi, rdi
    js .call
    call val_from_i64
    mov [rbp - DQC_A1], rax
    mov edx, 2
.call:
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rbp - DQC_A0]
    call obj_call_n
    ERR_NULL .out
    mov r12, rax
    DQ_REQUIRE r12, .not_deque
    mov rax, r12
    jmp .out
.not_deque:
    mov rdx, [rbx + PyObject.ob_type]
    mov rdx, [rdx + PyTypeObject.tp_name]
    mov rcx, r12
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s() must return a deque, not %T"
    call exc_format
    DECREF_V r12, rcx
    RET_NULL
    jmp .out
END_FUNC dq_copy

;; ============================================================================
;; deque_inplace_repeat(rdi = deque, rsi = count Value) -> rax = it, owned
;; Fails: 0?
;; Declines, with nothing pending, a count that is not an index.
;; ============================================================================
DEF_FUNC deque_inplace_repeat           ; lint: exported (a DEF_SEQ_DUNDER names it)
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call binop_is_count
    test eax, eax
    jz .refused
    mov rsi, r12
    call seq_repeat_count
    ERR_M1 .refused
    mov r12, rax
    mov rcx, [rbx + PyDequeObject.dq_count]
    test rcx, rcx
    jz .self
    test r12, r12
    jle .clear
    cmp r12, 1
    je .self
    mov rax, r12
    mul rcx
    jo .no_memory
    shr rax, 60
    jnz .maybe_bounded
.repeat:
    mov rdi, r12
    call dq_repeat_tail
    ERR_M1 .fail
.self:
    INCREF_OBJ rbx, rcx
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.clear:
    mov rdi, rbx
    call dq_detach_all
    jmp .self
.maybe_bounded:
    cmp qword [rbx + PyDequeObject.dq_maxlen], 0
    jge .repeat
.no_memory:
    SET_EXC exc_MemoryError_type, ""
.refused:
.fail:
    RET_NULL
    jmp .out
END_FUNC deque_inplace_repeat

;; dq_repeat_tail(rbx = deque, rdi = count >= 2) -> rax = 0
;; Fails: -1
;; Appends the elements count - 1 times over.
DEF_FUNC_LOCAL dq_repeat_tail
    push r12
    push r13
    mov r12, rdi
    mov rax, [rbx + PyDequeObject.dq_maxlen]
    mov rcx, [rbx + PyDequeObject.dq_count]
    test rax, rax
    js .unbounded
    test rcx, rcx
    jz .unbounded
    ; Once the copies cover maxlen, one more leaves the same elements.
    xor edx, edx
    div rcx
    add rax, 2
    cmp r12, rax
    cmova r12, rax
.unbounded:
    mov rdi, rbx
    call dq_snapshot
    ERR_NULL .fail
    mov r13, rax
.loop:
    dec r12
    jz .done
    mov rdi, rbx
    mov rsi, r13
    lea rdx, [rel dq_push_right]
    call dq_extend
    ERR_M1 .drop
    jmp .loop
.done:
    mov rdi, r13
    call obj_decref
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
.drop:
    mov rdi, r13
    call obj_decref
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC dq_repeat_tail

;; ============================================================================
;; deque_repeat(rdi = deque, rsi = count Value) -> rax = a new deque
;; Fails: 0?
;; ============================================================================
DEF_FUNC deque_repeat                   ; lint: exported (a DEF_SEQ_DUNDER names it)
    push rbx
    push r12
    mov r12, rsi
    call dq_copy
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call deque_inplace_repeat   ; err: 0 is passed on once the copy is dropped
    push rax
    push rax
    mov rdi, rbx
    call obj_decref             ; the result holds its own reference to it
    pop rax
    pop rax
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC deque_repeat

;; ============================================================================
;; deque_inplace_concat(rdi = deque, rsi = iterable Value) -> rax = it, owned
;; Fails: 0
;; ============================================================================
DEF_FUNC deque_inplace_concat, 8        ; lint: exported (a DEF_SEQ_DUNDER names it)
    push rbx
    mov rbx, rdi
    lea rdx, [rel dq_push_right]
    call dq_extend
    ERR_M1 .fail
    INCREF_OBJ rbx, rcx
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    jmp .out
END_FUNC deque_inplace_concat

;; ============================================================================
;; deque_richcompare(rdi = left, rsi = right, edx = op) -> rax = a bool Value
;; Fails: 0?
;; ============================================================================
DEF_FUNC_LOCAL deque_richcompare, 8     ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    DQ_REQUIRE rbx, .declined
    DQ_REQUIRE r12, .declined
    ; Unequal lengths settle == and !=.
    mov rax, [rbx + PyDequeObject.dq_count]
    cmp rax, [r12 + PyDequeObject.dq_count]
    je .elements
    cmp r13d, PY_EQ
    je .false
    cmp r13d, PY_NE
    je .true
.elements:
    mov rdi, rbx
    call dq_snapshot
    ERR_NULL .out
    mov r14, rax
    mov rdi, r12
    call dq_snapshot
    ERR_NULL .drop_left
    mov r15, rax
    mov rdi, r14
    mov rsi, r15
    mov edx, r13d
    call list_richcompare       ; err: its answer is this function's own
    mov rbx, rax
    mov rdi, r15
    call obj_decref
    mov rdi, r14
    call obj_decref
    mov rax, rbx
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.drop_left:
    mov rdi, r14
    call obj_decref
.declined:
    RET_NULL
    jmp .out
.true:
    RET_TRUE
    jmp .out
.false:
    RET_FALSE
    jmp .out
END_FUNC deque_richcompare

;; ============================================================================
;; deque_repr(rdi = deque) -> rax = str: "deque([1, 2], maxlen=3)"
;; Fails: 0
;; ============================================================================
DRP_TAIL  equ 48            ; ", maxlen=N)" or ")"
DRP_FRAME equ 56            ; + 5 pushes = 96, 16-aligned
DEF_FUNC_LOCAL deque_repr, DRP_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    extern repr_check_active
    call repr_check_active
    test eax, eax
    jnz .recursive
    mov rdi, rbx
    extern repr_push
    call repr_push
    ERR_M1 .fail
    mov rdi, rbx
    call dq_snapshot
    ERR_NULL .pop_fail
    mov r12, rax
    mov rdi, rax
    call obj_repr               ; err: checked once the snapshot is dropped
    mov r13, rax
    mov rdi, r12
    call obj_decref
    extern repr_pop
    call repr_pop
    test r13, r13
    jz .fail

    mov word [rbp - DRP_TAIL], ')'
    mov r14d, 1
    mov rcx, [rbx + PyDequeObject.dq_maxlen]
    test rcx, rcx
    js .have_tail
    lea rdi, [rbp - DRP_TAIL]
    mov esi, 40
    CSTRING rdx, ", maxlen=%ld)"
    xor eax, eax
    call snprintf wrt ..plt
    movsxd r14, eax
.have_tail:
    ; name ( body tail
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, [rdi + PyTypeObject.tp_name]
    extern arp_short_name
    call arp_short_name
    mov rbx, rsi
    mov rdi, rsi
    extern ap_strlen
    call ap_strlen
    mov r12, rax
    lea rdi, [rax + r14 + 1]
    add rdi, [r13 + PyStrObject.ob_size]
    call ap_malloc
    test rax, rax
    jz .no_memory
    mov r15, rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call ap_memcpy
    mov byte [r15 + r12], '('
    lea rdi, [r15 + r12 + 1]
    lea rsi, [r13 + PyStrObject.data]
    mov rdx, [r13 + PyStrObject.ob_size]
    call ap_memcpy
    mov rdi, [r13 + PyStrObject.ob_size]
    lea rbx, [r12 + rdi + 1]
    lea rdi, [r15 + rbx]
    lea rsi, [rbp - DRP_TAIL]
    mov rdx, r14
    call ap_memcpy
    mov rdi, r15
    lea rsi, [rbx + r14]
    call str_new_heap           ; err: 0 is passed on once the buffer is freed
    mov rbx, rax
    mov rdi, r15
    call ap_free
    mov rdi, r13
    call obj_decref
    mov rax, rbx
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.recursive:
    CSTRING rdi, "[...]"
    call str_from_cstr_heap
    jmp .out
.no_memory:
    mov rdi, r13
    call obj_decref
    SET_EXC exc_MemoryError_type, "out of memory"
    jmp .fail
.pop_fail:
    call repr_pop
.fail:
    RET_NULL
    jmp .out
END_FUNC deque_repr

;; ############################################################################
;;                       THE METHODS: (rdi = args, rsi = nargs)
;; Arity and the receiver's type are checked by builtin_func_call.
;; ############################################################################

%macro DEF_DQ_APPEND 2          ; %1 = the name, %2 = the push
DEF_FUNC_LOCAL deque_method_%1
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    INCREF_V rsi, rax
    call dq_push_%2
    ERR_M1 %%fail
    RET_NONE
    leave
    ret
%%fail:
    RET_NULL
    leave
    ret
END_FUNC deque_method_%1
%endmacro
;; deque_method_append(args = (self, x), nargs) -> None
;; Fails: 0
DEF_DQ_APPEND append, right
;; deque_method_appendleft(args = (self, x), nargs) -> None
;; Fails: 0
DEF_DQ_APPEND appendleft, left

%macro DEF_DQ_EXTEND 2
DEF_FUNC_LOCAL deque_method_%1
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    lea rdx, [rel dq_push_%2]
    call dq_extend
    ERR_M1 %%fail
    RET_NONE
    leave
    ret
%%fail:
    RET_NULL
    leave
    ret
END_FUNC deque_method_%1
%endmacro
;; deque_method_extend(args = (self, iterable), nargs) -> None
;; Fails: 0
DEF_DQ_EXTEND extend, right
;; deque_method_extendleft(args = (self, iterable), nargs) -> None
;; Fails: 0
DEF_DQ_EXTEND extendleft, left

%macro DEF_DQ_POP 2             ; %1 = the name, %2 = 1 for the left end
DEF_FUNC_LOCAL deque_method_%1
    mov rdi, [rdi]
    OBJ_LOCK rdi
    mov rcx, [rdi + PyDequeObject.dq_count]
    test rcx, rcx
    jz %%empty
    dec rcx
    mov [rdi + PyDequeObject.dq_count], rcx
    inc qword [rdi + PyDequeObject.dq_state]
    mov rdx, [rdi + PyDequeObject.dq_cap]
    dec rdx
    mov rsi, [rdi + PyDequeObject.dq_head]
%if %2
    lea rcx, [rsi + 1]
    and rcx, rdx
    mov [rdi + PyDequeObject.dq_head], rcx
%else
    add rsi, rcx
    and rsi, rdx
%endif
    mov rax, [rdi + PyDequeObject.dq_buf]
    mov rax, [rax + rsi*8]
    OBJ_UNLOCK rdi
    leave
    ret
%%empty:
    OBJ_UNLOCK rdi
    SET_EXC exc_IndexError_type, "pop from an empty deque"
    leave
    ret
END_FUNC deque_method_%1
%endmacro
;; deque_method_pop(args = (self,), nargs) -> the last element
;; Fails: 0
DEF_DQ_POP pop, 0
;; deque_method_popleft(args = (self,), nargs) -> the first element
;; Fails: 0
DEF_DQ_POP popleft, 1

;; deque_method_clear(args = (self,), nargs) -> None
DEF_FUNC_LOCAL deque_method_clear
    mov rdi, [rdi]
    call dq_detach_all
    RET_NONE
    leave
    ret
END_FUNC deque_method_clear

;; deque_method_copy(args = (self,), nargs) -> a copy
;; Fails: 0
DEF_FUNC_LOCAL deque_method_copy
    mov rdi, [rdi]
    call dq_copy                ; err: its 0 is this function's own
    leave
    ret
END_FUNC deque_method_copy

;; deque_method_count(args = (self, x), nargs) -> int
;; Fails: 0
DEF_FUNC_LOCAL deque_method_count
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    xor edx, edx
    mov rcx, 0x7fffffffffffffff
    mov r8d, 1
    call dq_find                ; err: edx and the sign tell its answers apart
    cmp edx, 2
    je .changed
    test rax, rax
    js .fail
    mov rdi, rax
    call val_from_i64
    leave
    ret
.changed:
    call dq_mutated             ; err: the RuntimeError it leaves pending
.fail:
    RET_NULL
    leave
    ret
END_FUNC deque_method_count

;; ============================================================================
;; deque_method_index(args = (self, x[, start[, stop]]), nargs) -> int
;; Fails: 0
;; ============================================================================
DMX_ARGS  equ 8
DMX_NARGS equ 16
DMX_START equ 24
DMX_STOP  equ 32
DMX_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL deque_method_index, DMX_FRAME
    push rbx
    cmp rsi, 2
    jb .too_few
    cmp rsi, 4
    ja .too_many
    mov rbx, [rdi]
    mov [rbp - DMX_ARGS], rdi
    mov [rbp - DMX_NARGS], rsi
    mov qword [rbp - DMX_START], 0
    mov rax, 0x7fffffffffffffff
    mov [rbp - DMX_STOP], rax
    cmp rsi, 3
    jb .bounds
    mov rdi, [rdi + ARG2]
    lea rsi, [rel dq_m_slice]
    call obj_as_index_clamped_msg
    ERR_M1 .fail
    mov [rbp - DMX_START], rax
    cmp qword [rbp - DMX_NARGS], 4
    jb .bounds
    mov rdi, [rbp - DMX_ARGS]
    mov rdi, [rdi + ARG3]
    lea rsi, [rel dq_m_slice]
    call obj_as_index_clamped_msg
    ERR_M1 .fail
    mov [rbp - DMX_STOP], rax
.bounds:
    mov rdx, [rbp - DMX_START]
    mov rcx, [rbp - DMX_STOP]
    mov r8, [rbx + PyDequeObject.dq_count]
    xor eax, eax
    test rdx, rdx
    jns .start_ok
    add rdx, r8
    cmovs rdx, rax
.start_ok:
    test rcx, rcx
    jns .stop_ok
    add rcx, r8
    cmovs rcx, rax
.stop_ok:
    mov rdi, [rbp - DMX_ARGS]
    mov rsi, [rdi + ARG1]
    mov rdi, rbx
    xor r8d, r8d
    call dq_find                ; err: edx and the sign tell its answers apart
    cmp edx, 2
    je .changed
    test rax, rax
    js .absent
    mov rdi, rax
    call val_from_i64
.out:
    pop rbx
    leave
    ret
.absent:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rsi, [rbp - DMX_ARGS]
    mov rsi, [rsi + ARG1]
    CSTRING rdi, ""
    CSTRING rdx, " is not in deque"
    call set_value_error_with_repr2
    jmp .out
.changed:
    call dq_mutated             ; err: the RuntimeError it leaves pending
.fail:
    RET_NULL
    jmp .out
.too_few:
    SET_EXC exc_TypeError_type, "index() takes at least 1 argument (0 given)"
    jmp .out
.too_many:
    dec rsi
    CSTRING rdi, "index() takes at most 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    jmp .out
END_FUNC deque_method_index

;; ============================================================================
;; deque_method_remove(args = (self, x), nargs) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL deque_method_remove, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    xor edx, edx
    mov rcx, 0x7fffffffffffffff
    xor r8d, r8d
    call dq_find                ; err: edx and the sign tell its answers apart
    cmp edx, 2
    je .changed
    test rax, rax
    js .absent
    mov rdi, [rbx]
    mov rsi, rax
    xor edx, edx
    call deque_ass_item
    ERR_M1 .fail
    RET_NONE
.out:
    pop rbx
    leave
    ret
.absent:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rsi, [rbx + ARG1]
    CSTRING rdi, ""
    CSTRING rdx, " is not in deque"
    call set_value_error_with_repr2
    jmp .out
.changed:
    SET_EXC exc_IndexError_type, "deque mutated during iteration"
.fail:
    RET_NULL
    jmp .out
END_FUNC deque_method_remove

;; ============================================================================
;; deque_method_insert(args = (self, index, x), nargs) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL deque_method_insert, 8   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    cmp rsi, 3
    jne .arity
    mov rbx, [rdi]
    mov r12, [rdi + ARG2]
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .fail
    mov r13, rax
    INCREF_V r12, rcx
    OBJ_LOCK rbx
    mov rax, [rbx + PyDequeObject.dq_count]
    cmp rax, [rbx + PyDequeObject.dq_maxlen]
    je .full
    cmp rax, [rbx + PyDequeObject.dq_cap]
    jne .room
    mov rdi, rbx
    call dq_grow
    ERR_M1 .unlock_fail
    mov rax, [rbx + PyDequeObject.dq_count]
.room:
    ; Clamp as list.insert does.
    test r13, r13
    jns .not_negative
    xor ecx, ecx
    add r13, rax
    cmovs r13, rcx
.not_negative:
    cmp r13, rax
    cmovg r13, rax
    inc qword [rbx + PyDequeObject.dq_state]
    mov r8, [rbx + PyDequeObject.dq_buf]
    mov r9, [rbx + PyDequeObject.dq_cap]
    dec r9
    mov r10, [rbx + PyDequeObject.dq_head]
    lea rcx, [r13 + r13]
    cmp rcx, rax
    jae .open_right
    ; Nearer the left: step the first r13 elements down one.
    dec r10
    and r10, r9
    mov [rbx + PyDequeObject.dq_head], r10
    mov rcx, r10
    mov rdx, r13
.down:
    test rdx, rdx
    jz .store
    lea rsi, [rcx + 1]
    and rsi, r9
    mov rdi, [r8 + rsi*8]
    mov [r8 + rcx*8], rdi
    mov rcx, rsi
    dec rdx
    jmp .down
.open_right:
    lea rcx, [r10 + rax]
    and rcx, r9
    mov rdx, rax
    sub rdx, r13
.up:
    test rdx, rdx
    jz .store
    lea rsi, [rcx - 1]
    and rsi, r9
    mov rdi, [r8 + rsi*8]
    mov [r8 + rcx*8], rdi
    mov rcx, rsi
    dec rdx
    jmp .up
.store:
    mov [r8 + rcx*8], r12
    inc rax
    mov [rbx + PyDequeObject.dq_count], rax
    OBJ_UNLOCK rbx
    RET_NONE
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.full:
    OBJ_UNLOCK rbx
    DECREF_V r12, rcx
    SET_EXC exc_IndexError_type, "deque already at its maximum size"
    jmp .out
.unlock_fail:
    OBJ_UNLOCK rbx
    DECREF_V r12, rcx
.fail:
    RET_NULL
    jmp .out
.arity:
    dec rsi
    CSTRING rdi, "insert() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    jmp .out
END_FUNC deque_method_insert

;; deque_method_rotate(args = (self[, n]), nargs) -> None
;; Fails: 0
DEF_FUNC_LOCAL deque_method_rotate, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov eax, 1
    cmp rsi, 2
    jb .have
    ja .arity
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .fail
.have:
    mov rdi, rbx
    mov rsi, rax
    OBJ_LOCK rbx
    call dq_rotate_locked
    OBJ_UNLOCK rbx
    RET_NONE
.out:
    pop rbx
    leave
    ret
.arity:
    dec rsi
    CSTRING rdi, "deque.rotate expected at most 1 argument, got "
    xor edx, edx
    call set_type_error_counted
.fail:
    RET_NULL
    jmp .out
END_FUNC deque_method_rotate

;; deque_method_reverse(args = (self,), nargs) -> None
DEF_FUNC_LOCAL deque_method_reverse
    mov rdi, [rdi]
    OBJ_LOCK rdi
    mov r8, [rdi + PyDequeObject.dq_buf]
    mov r9, [rdi + PyDequeObject.dq_cap]
    dec r9
    mov rax, [rdi + PyDequeObject.dq_head]
    mov rcx, [rdi + PyDequeObject.dq_count]
    lea rdx, [rax + rcx - 1]
    and rdx, r9
    shr rcx, 1
    jz .done
.swap:
    mov r10, [r8 + rax*8]
    mov r11, [r8 + rdx*8]
    mov [r8 + rax*8], r11
    mov [r8 + rdx*8], r10
    inc rax
    and rax, r9
    dec rdx
    and rdx, r9
    dec rcx
    jnz .swap
.done:
    OBJ_UNLOCK rdi
    RET_NONE
    leave
    ret
END_FUNC deque_method_reverse

;; ============================================================================
;; deque_method_reduce(args = (self,), nargs)
;;   -> (type, () or ((), maxlen), state, iterator)
;; Fails: 0
;; ============================================================================
DMR_SELF  equ 8
DMR_STATE equ 16
DMR_ITER  equ 24
DMR_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL deque_method_reduce, DMR_FRAME
    push rbx
    push r12
    mov rbx, [rdi]
    mov [rbp - DMR_SELF], rbx
    ; self.__getstate__(), which a subclass may have replaced.
    lea rdi, [rel dq_n_getstate]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_raw        ; err: checked once the name is dropped
    mov [rbp - DMR_STATE], rax
    mov rdi, r12
    call obj_decref
    mov rdi, [rbp - DMR_STATE]
    test rdi, rdi
    jz .fail
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: checked once the method is dropped
    mov rdi, [rbp - DMR_STATE]
    mov [rbp - DMR_STATE], rax
    DECREF_V rdi, rcx
    cmp qword [rbp - DMR_STATE], 0
    je .fail
    mov rdi, rbx
    call get_iterator
    ERR_NULL .drop_state
    mov [rbp - DMR_ITER], rax
    xor edi, edi
    call tuple_new
    test rax, rax
    jz .drop_iter
    mov r12, rax
    cmp qword [rbx + PyDequeObject.dq_maxlen], 0
    jl .have_args
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .drop_args
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], r12
    mov r12, rax
    mov rdi, [rbx + PyDequeObject.dq_maxlen]
    call val_from_i64
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov [rcx + 8], rax
.have_args:
    mov edi, 4
    call tuple_new
    test rax, rax
    jz .drop_args
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbx + PyObject.ob_type]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
    mov [rcx + 8], r12
    mov rdx, [rbp - DMR_STATE]
    mov [rcx + 16], rdx
    mov rdx, [rbp - DMR_ITER]
    mov [rcx + 24], rdx
.out:
    pop r12
    pop rbx
    leave
    ret
.drop_args:
    mov rdi, r12
    call obj_decref
.drop_iter:
    mov rdi, [rbp - DMR_ITER]
    call obj_decref
.drop_state:
    mov rdi, [rbp - DMR_STATE]
    DECREF_V rdi, rcx
.fail:
    RET_NULL
    jmp .out
END_FUNC deque_method_reduce

;; deque_method_sizeof(args = (self,), nargs) -> the bytes it occupies
DEF_FUNC_LOCAL deque_method_sizeof
    mov rax, [rdi]
    mov rdi, [rax + PyDequeObject.dq_cap]
    shl rdi, 3
    mov rax, [rax + PyObject.ob_type]
    add rdi, [rax + PyTypeObject.tp_basicsize]
    call val_from_i64
    leave
    ret
END_FUNC deque_method_sizeof

%macro DEF_DQ_SUBSCR 3          ; %1 = the name, %2 = the slot, %3 = kind
DEF_FUNC_LOCAL deque_method_%1
%if %3 == 2
    mov rdx, [rdi + ARG2]
%else
    xor edx, edx
%endif
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call %2                     ; err: told apart below
%if %3 == 1
    test eax, eax
    js %%fail
    RET_BOOL_RAX
%elif %3 >= 2
    ERR_M1 %%fail
    RET_NONE
%endif
    leave
    ret
%if %3 != 0
%%fail:
    RET_NULL
    leave
    ret
%endif
END_FUNC deque_method_%1
%endmacro
;; deque_method_getitem(args = (self, i), nargs) -> the element
;; Fails: 0
DEF_DQ_SUBSCR getitem, deque_subscript, 0
;; deque_method_contains(args = (self, x), nargs) -> bool
;; Fails: 0
DEF_DQ_SUBSCR contains, deque_contains, 1
;; deque_method_setitem(args = (self, i, x), nargs) -> None
;; Fails: 0
DEF_DQ_SUBSCR setitem, deque_ass_subscript, 2
;; deque_method_delitem(args = (self, i), nargs) -> None
;; Fails: 0
DEF_DQ_SUBSCR delitem, deque_ass_subscript, 3

;; deque_get_maxlen(rdi = deque) -> int or None
DEF_FUNC deque_get_maxlen               ; lint: exported (GEN_GETSET externs it)
    mov rdi, [rdi + PyDequeObject.dq_maxlen]
    test rdi, rdi
    js .none
    call val_from_i64
    leave
    ret
.none:
    RET_NONE
    leave
    ret
END_FUNC deque_get_maxlen

;; ############################################################################
;;                       THE ITERATORS
;; ############################################################################

;; ============================================================================
;; dq_iter_make(rdi = deque, rsi = the iterator type) -> rax = an iterator
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL dq_iter_make, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov edi, PyDequeIterObject_size
    call gc_alloc
    test rax, rax
    jz .out
    INCREF_OBJ rbx, rcx
    mov [rax + PyDequeIterObject.it_seq], rbx
    mov qword [rax + PyDequeIterObject.it_index], 0
    OBJ_LOCK rbx
    mov rcx, [rbx + PyDequeObject.dq_state]
    mov [rax + PyDequeIterObject.it_state], rcx
    mov rcx, [rbx + PyDequeObject.dq_count]
    mov [rax + PyDequeIterObject.it_counter], rcx
    OBJ_UNLOCK rbx
    mov rbx, rax
    mov rdi, rax
    call gc_track
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC dq_iter_make

;; deque_tp_iter(rdi = deque) -> rax = an iterator from the left
;; Fails: 0
DEF_FUNC_BARE_LOCAL deque_tp_iter
    lea rsi, [rel deque_iter_type]
    jmp dq_iter_make
END_FUNC deque_tp_iter

;; deque_method_reversed(args = (self,), nargs) -> an iterator from the right
;; Fails: 0
DEF_FUNC_BARE_LOCAL deque_method_reversed
    mov rdi, [rdi]
    lea rsi, [rel deque_rev_iter_type]
    jmp dq_iter_make
END_FUNC deque_method_reversed

%macro DEF_DQ_ITERNEXT 2        ; %1 = the type prefix, %2 = 1 from the right
DEF_FUNC_LOCAL %1_next
    mov rsi, [rdi + PyDequeIterObject.it_seq]
    test rsi, rsi
    jz %%exhausted
    OBJ_LOCK rsi
    mov rax, [rsi + PyDequeObject.dq_state]
    cmp rax, [rdi + PyDequeIterObject.it_state]
    jne %%changed
    cmp qword [rdi + PyDequeIterObject.it_counter], 0
    je %%unlock
    dec qword [rdi + PyDequeIterObject.it_counter]
    mov rcx, [rdi + PyDequeIterObject.it_index]
    inc qword [rdi + PyDequeIterObject.it_index]
%if %2
    not rcx
    add rcx, [rsi + PyDequeObject.dq_count]
%endif
    add rcx, [rsi + PyDequeObject.dq_head]
    mov rdx, [rsi + PyDequeObject.dq_cap]
    dec rdx
    and rcx, rdx
    mov rax, [rsi + PyDequeObject.dq_buf]
    mov rax, [rax + rcx*8]
    INCREF_V rax, rcx
    OBJ_UNLOCK rsi
    leave
    ret
%%unlock:
    OBJ_UNLOCK rsi
%%exhausted:
    RET_NULL
    leave
    ret
%%changed:
    mov qword [rdi + PyDequeIterObject.it_counter], 0
    OBJ_UNLOCK rsi
    SET_EXC exc_RuntimeError_type, "deque mutated during iteration"
    leave
    ret
END_FUNC %1_next
%endmacro
;; deque_iter_next(rdi = iterator) -> rax = the next element, owned
;; Fails: 0?
DEF_DQ_ITERNEXT deque_iter, 0
;; deque_rev_iter_next(rdi = iterator) -> rax = the next element, owned
;; Fails: 0?
DEF_DQ_ITERNEXT deque_rev_iter, 1

;; dq_iter_dealloc(rdi = iterator) -> nothing
DEF_FUNC_LOCAL dq_iter_dealloc, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, [rbx + PyDequeIterObject.it_seq]
    call obj_decref
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC dq_iter_dealloc

;; ============================================================================
;; dq_iter_new(rdi = type, rsi = args, rdx = nargs) -> rax = an iterator over
;;   args[0], args[1] steps in
;; Fails: 0
;; ============================================================================
DIN_TYPE  equ 8
DIN_STEPS equ 16
DIN_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dq_iter_new, DIN_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "deque iterator takes no keyword arguments", .fail
    mov [rbp - DIN_TYPE], rdi
    mov qword [rbp - DIN_STEPS], 0
    test rdx, rdx
    jz .too_few
    cmp rdx, 2
    ja .too_many
    mov rbx, [rsi]
    cmp rdx, 2
    jb .one
    mov r12, [rsi + ARG1]
.one:
    push rdx
    push rdx
    DQ_REQUIRE rbx, .not_deque
    pop rdx
    pop rdx
    cmp rdx, 2
    jb .make
    mov rdi, r12
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - DIN_STEPS], rax
.make:
    mov rdi, rbx
    mov rsi, [rbp - DIN_TYPE]
    call dq_iter_make
    ERR_NULL .out
    ; Step over the elements already taken.
    mov rcx, [rbp - DIN_STEPS]
    test rcx, rcx
    jle .out
    cmp rcx, [rax + PyDequeIterObject.it_counter]
    cmovg rcx, [rax + PyDequeIterObject.it_counter]
    add [rax + PyDequeIterObject.it_index], rcx
    sub [rax + PyDequeIterObject.it_counter], rcx
.out:
    pop r12
    pop rbx
    leave
    ret
.not_deque:
    pop rdx
    pop rdx
    CSTRING rdi, `argument 1 must be collections.deque, not \x01`
    mov rsi, rbx
    call set_type_error_with_name
    jmp .out
.too_few:
    SET_EXC exc_TypeError_type, "function takes at least 1 argument (0 given)"
    jmp .out
.too_many:
    mov rsi, rdx
    CSTRING rdi, "function takes at most 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.fail:
    RET_NULL
    jmp .out
END_FUNC dq_iter_new

;; dq_iter_length_hint(args = (self,), nargs) -> the elements left
DEF_FUNC_LOCAL dq_iter_length_hint
    mov rdi, [rdi]
    mov rdi, [rdi + PyDequeIterObject.it_counter]
    call val_from_i64
    leave
    ret
END_FUNC dq_iter_length_hint

;; ============================================================================
;; dq_iter_reduce(args = (self,), nargs) -> (type, (deque, steps taken))
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL dq_iter_reduce
    push rbx
    push r12
    mov rbx, [rdi]
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .out
    mov r12, rax
    mov rdx, [rbx + PyDequeIterObject.it_seq]
    INCREF_OBJ rdx, rcx
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], rdx
    mov rdi, [rdx + PyDequeObject.dq_count]
    sub rdi, [rbx + PyDequeIterObject.it_counter]
    call val_from_i64
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, r12
    xor edx, edx
    xor ecx, ecx
    extern ir_reduce_tuple
    call ir_reduce_tuple
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dq_iter_reduce

;; ############################################################################
;;                       THE MODULE
;; ############################################################################

;; ADD_DUNDER name, impl, nargs -- a dunder the generators in methods/object.asm
;; DQ_DICT -- put a new dict in rbx, and the static __new__ the type needs
%macro DQ_FINISH 2              ; %1 = the type, %2 = its name in the module
    lea rdi, [rel %1]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    lea rdi, [rel %2]
    lea rsi, [rel %1]
    mov rdx, r12
    call core_publish
%endmacro

;; core_publish(rdi = name, rsi = object, rdx = dict) -> nothing
DEF_FUNC core_publish
    push rbx
    push r12
    push rsi
    push rdx
    call str_from_cstr_heap
    mov rbx, rax
    pop rdi
    pop rdx
    mov rsi, rax
    call dict_set_str
    mov rdi, rbx
    call obj_decref
    pop r12
    pop rbx
    leave
    ret
END_FUNC core_publish

;; core_publish_str(rdi = name, rsi = text, rdx = dict) -> nothing
CPS_DICT  equ 8
CPS_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC core_publish_str, CPS_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - CPS_DICT], rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov rdi, rbx
    mov rbx, rax
    mov rsi, rax
    mov rdx, [rbp - CPS_DICT]
    call core_publish
    mov rdi, rbx
    call obj_decref
    pop rbx
    leave
    ret
END_FUNC core_publish_str

;; ============================================================================
;; collectionscore_module_create() -> rax = the module
;; ============================================================================
DEF_FUNC collectionscore_module_create
    push rbx
    push r12
    call dict_new
    mov r12, rax

    call dict_new
    mov rbx, rax
    ADD_FN_N dq_n_append, deque_method_append, 2, 2
    ADD_FN_N dq_n_appendleft, deque_method_appendleft, 2, 2
    ADD_FN_N dq_n_clear, deque_method_clear, 1, 1
    ADD_FN_N dq_n_copy, deque_method_copy, 1, 1
    ADD_FN_N dq_n_dunder_copy, deque_method_copy, 1, 1
    ADD_FN_N dq_n_count, deque_method_count, 2, 2
    ADD_FN_N dq_n_extend, deque_method_extend, 2, 2
    ADD_FN_N dq_n_extendleft, deque_method_extendleft, 2, 2
    ADD_FN dq_n_index, deque_method_index
    ADD_FN dq_n_insert, deque_method_insert
    ADD_FN_N dq_n_pop, deque_method_pop, 1, 1
    ADD_FN_N dq_n_popleft, deque_method_popleft, 1, 1
    ADD_FN_N dq_n_remove, deque_method_remove, 2, 2
    ADD_FN_N dq_n_reverse, deque_method_reverse, 1, 1
    ADD_FN dq_n_rotate, deque_method_rotate
    ADD_FN_N dq_n_reduce, deque_method_reduce, 1, 1
    ADD_FN_N dq_n_reversed, deque_method_reversed, 1, 1
    ADD_FN_N dq_n_sizeof, deque_method_sizeof, 1, 1
    ADD_FN_N dq_n_getitem, deque_method_getitem, 2, 2
    ADD_FN_N dq_n_setitem, deque_method_setitem, 3, 3
    ADD_FN_N dq_n_delitem, deque_method_delitem, 2, 2
    ADD_FN_N dq_n_contains, deque_method_contains, 2, 2
    ADD_FN_NK dq_n_init, deque_method_init, 1, -1
    ADD_DUNDER dq_n_len, deque_method_len, 1
    ADD_DUNDER dq_n_iter, deque_method_iter, 1
    ADD_DUNDER dq_n_repr, deque_method_repr, 1
    ADD_DUNDER dq_n_add, deque_method_add, 2
    ADD_DUNDER dq_n_iadd, deque_method_iadd, 2
    ADD_DUNDER dq_n_mul, deque_method_mul, 2
    ADD_DUNDER dq_n_rmul, deque_method_rmul, 2
    ADD_DUNDER dq_n_imul, deque_method_imul, 2
    ADD_DUNDER dq_n_eq, deque_method_eq, 2
    ADD_DUNDER dq_n_ne, deque_method_ne, 2
    ADD_DUNDER dq_n_lt, deque_method_lt, 2
    ADD_DUNDER dq_n_le, deque_method_le, 2
    ADD_DUNDER dq_n_gt, deque_method_gt, 2
    ADD_DUNDER dq_n_ge, deque_method_ge, 2
    GEN_GETSET dq_n_maxlen, deque_get_maxlen
    mov rdi, rbx
    call add_class_getitem
    mov rdi, rbx
    lea rsi, [rel deque_method_new]
    extern add_new_staticmethod
    call add_new_staticmethod
    lea rdi, [rel dq_n_dunder_module]
    lea rsi, [rel dq_n_collections]
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel dq_n_hash]
    LOAD_NONE rsi
    mov rdx, rbx
    call core_publish
    lea rdi, [rel dq_n_doc]
    lea rsi, [rel dq_doc]
    mov rdx, rbx
    call core_publish_str
    DQ_FINISH deque_type, dq_n_deque

    call dict_new
    mov rbx, rax
    ADD_DUNDER dq_n_iter, deque_iter_method_iter, 1
    ADD_DUNDER dq_n_next, deque_iter_method_next, 1
    ADD_FN_N dq_n_length_hint, dq_iter_length_hint, 1, 1
    ADD_FN_N dq_n_reduce, dq_iter_reduce, 1, 1
    DQ_FINISH deque_iter_type, dq_n_iter_type

    call dict_new
    mov rbx, rax
    ADD_DUNDER dq_n_iter, deque_rev_iter_method_iter, 1
    ADD_DUNDER dq_n_next, deque_rev_iter_method_next, 1
    ADD_FN_N dq_n_length_hint, dq_iter_length_hint, 1, 1
    ADD_FN_N dq_n_reduce, dq_iter_reduce, 1, 1
    DQ_FINISH deque_rev_iter_type, dq_n_rev_iter_type

    mov rdi, r12
    extern odict_types_init
    call odict_types_init

    lea rdi, [rel dq_n_module]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    push rax
    push rax
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call obj_decref
    pop rax
    pop rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC collectionscore_module_create

section .data
align 8
deque_seq_methods:
    dq deque_len                        ; sq_length
    dq deque_concat                     ; sq_concat
    dq deque_repeat                     ; sq_repeat
    dq deque_item                       ; sq_item
    dq 0                                ; sq_ass_item
    dq deque_contains                   ; sq_contains
    dq deque_inplace_concat             ; sq_inplace_concat
    dq deque_inplace_repeat             ; sq_inplace_repeat

deque_map_methods:
    dq deque_len                        ; mp_length
    dq deque_subscript                  ; mp_subscript
    dq deque_ass_subscript              ; mp_ass_subscript

extern hash_not_implemented
align 8
global deque_type
deque_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq dq_tp_name                       ; tp_name
    dq PyDequeObject_size               ; tp_basicsize
    dq deque_dealloc                    ; tp_dealloc
    dq deque_repr                       ; tp_repr
    dq deque_repr                       ; tp_str
    dq hash_not_implemented             ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq instance_setattr                 ; tp_setattr
    dq deque_richcompare                ; tp_richcompare
    dq deque_tp_iter                    ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq deque_tp_new                     ; tp_new
    dq 0                                ; tp_as_number
    dq deque_seq_methods                ; tp_as_sequence
    dq deque_map_methods                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_SEQUENCE ; tp_flags
    dq 0                                ; tp_bases
    dq deque_traverse                   ; tp_traverse
    dq deque_clear                      ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

align 8
global deque_iter_type
deque_iter_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq dq_iter_tp_name                  ; tp_name
    dq PyDequeIterObject_size           ; tp_basicsize
    dq dq_iter_dealloc                  ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq iter_self                        ; tp_iter
    dq deque_iter_next                  ; tp_iternext
    dq 0                                ; tp_init
    dq dq_iter_new                      ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC                ; tp_flags
    dq 0                                ; tp_bases
    dq iter_traverse_one                ; tp_traverse
    dq iter_clear_one                   ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

align 8
global deque_rev_iter_type
deque_rev_iter_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq dq_rev_iter_tp_name              ; tp_name
    dq PyDequeIterObject_size           ; tp_basicsize
    dq dq_iter_dealloc                  ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq iter_self                        ; tp_iter
    dq deque_rev_iter_next              ; tp_iternext
    dq 0                                ; tp_init
    dq dq_iter_new                      ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC                ; tp_flags
    dq 0                                ; tp_bases
    dq iter_traverse_one                ; tp_traverse
    dq iter_clear_one                   ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

section .rodata
dq_tp_name:           db "collections.deque", 0
dq_iter_tp_name:      db "collections._deque_iterator", 0
dq_rev_iter_tp_name:  db "collections._deque_reverse_iterator", 0
dq_doc:               db "deque([iterable[, maxlen]]) --> deque object", 10, 10
                      db "A list-like sequence optimized for data accesses near its endpoints.", 0
dq_m_index:           db "sequence index must be integer, not '", 1, "'", 0
dq_m_slice:           db "slice indices must be integers or have an __index__ method", 0
dq_n_append:          db "append", 0
dq_n_appendleft:      db "appendleft", 0
dq_n_clear:           db "clear", 0
dq_n_copy:            db "copy", 0
dq_n_dunder_copy:     db "__copy__", 0
dq_n_count:           db "count", 0
dq_n_extend:          db "extend", 0
dq_n_extendleft:      db "extendleft", 0
dq_n_index:           db "index", 0
dq_n_insert:          db "insert", 0
dq_n_pop:             db "pop", 0
dq_n_popleft:         db "popleft", 0
dq_n_remove:          db "remove", 0
dq_n_reverse:         db "reverse", 0
dq_n_rotate:          db "rotate", 0
dq_n_maxlen:          db "maxlen", 0
dq_n_reduce:          db "__reduce__", 0
dq_n_reversed:        db "__reversed__", 0
dq_n_sizeof:          db "__sizeof__", 0
dq_n_getitem:         db "__getitem__", 0
dq_n_setitem:         db "__setitem__", 0
dq_n_delitem:         db "__delitem__", 0
dq_n_contains:        db "__contains__", 0
dq_n_init:            db "__init__", 0
dq_n_len:             db "__len__", 0
dq_n_iter:            db "__iter__", 0
dq_n_next:            db "__next__", 0
dq_n_repr:            db "__repr__", 0
dq_n_add:             db "__add__", 0
dq_n_iadd:            db "__iadd__", 0
dq_n_mul:             db "__mul__", 0
dq_n_rmul:            db "__rmul__", 0
dq_n_imul:            db "__imul__", 0
dq_n_eq:              db "__eq__", 0
dq_n_ne:              db "__ne__", 0
dq_n_lt:              db "__lt__", 0
dq_n_le:              db "__le__", 0
dq_n_gt:              db "__gt__", 0
dq_n_ge:              db "__ge__", 0
dq_n_hash:            db "__hash__", 0
dq_n_doc:             db "__doc__", 0
dq_n_length_hint:     db "__length_hint__", 0
dq_n_module:          db "_collectionscore", 0
dq_n_deque:           db "deque", 0
dq_n_iter_type:       db "_deque_iterator", 0
dq_n_rev_iter_type:   db "_deque_reverse_iterator", 0
dq_n_kw_iterable:     db "iterable", 0

align 8
dq_kwnames:
    dq dq_n_kw_iterable, dq_n_maxlen, 0
dq_n_getstate:        db "__getstate__", 0
dq_n_collections:     db "collections", 0
dq_n_dunder_module:   db "__module__", 0
