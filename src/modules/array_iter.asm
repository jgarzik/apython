; array_iter.asm - array.array's iterator
;
; It reads the array's storage itself: a subclass that defines __getitem__ is
; not asked, and neither is its __len__.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern array_item_value
extern exc_TypeError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern int_unwrap
extern iter_clear_one
extern iter_self
extern iter_traverse_one
extern obj_as_index
extern obj_decref
extern set_exception
extern type_type

section .text

;; ============================================================================
;; array_tp_iter(rdi = the array) -> rax = an iterator over it
;; ============================================================================
AIT_SELF  equ 8
AIT_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global array_tp_iter
DEF_FUNC array_tp_iter, AIT_FRAME
    mov [rbp - AIT_SELF], rdi
    mov edi, PyListIterObject_size
    lea rsi, [rel array_iter_type]
    call gc_alloc
    mov rcx, [rbp - AIT_SELF]
    INCREF rcx
    mov [rax + PyListIterObject.it_seq], rcx
    mov qword [rax + PyListIterObject.it_index], 0
    mov [rbp - AIT_SELF], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - AIT_SELF]
    leave
    ret
END_FUNC array_tp_iter

;; ============================================================================
;; array_iter_next(rdi = the iterator) -> rax = the next item, or 0 at the end
;; ============================================================================
DEF_FUNC_LOCAL array_iter_next      ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rdi + PyListIterObject.it_seq]
    test r12, r12
    jz .at_end
    OBJ_LOCK r12
    mov rsi, [rbx + PyListIterObject.it_index]
    cmp rsi, [r12 + PyArrayObject.ob_size]
    jge .exhausted
    inc qword [rbx + PyListIterObject.it_index]
    mov rdi, r12
    call array_item_value
    OBJ_UNLOCK r12
    pop r12
    pop rbx
    leave
    ret
.exhausted:
    ; The array is let go: the items it gains from here on are not walked.
    xor edi, edi
    xchg rdi, [rbx + PyListIterObject.it_seq]
    OBJ_UNLOCK r12
    test rdi, rdi
    jz .at_end                     ; another thread has done it
    call obj_decref
.at_end:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC array_iter_next

;; array_iter_dealloc(rdi = the iterator) -> nothing
DEF_FUNC_LOCAL array_iter_dealloc, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rdi + PyListIterObject.it_seq]
    test rdi, rdi
    jz .free
    call obj_decref
.free:
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC array_iter_dealloc

;; ============================================================================
;; array_iter_setstate(rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
;;
;; The index to go on from, kept between the start and the end.
;; ============================================================================
AIS_SELF  equ 8
AIS_STATE equ 16
AIS_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global array_iter_setstate
DEF_FUNC array_iter_setstate, AIS_FRAME
    mov rax, [rdi]
    mov [rbp - AIS_SELF], rax
    mov rdi, [rdi + ARG1]
    mov [rbp - AIS_STATE], rdi
    ; An int, and not an object that only has an __index__.
    V_IS_INT rdi, rax
    jae .is_int
    V_TEST_PTR rdi, rax
    ja .not_an_int
    call int_unwrap
    test edx, edx
    jz .not_an_int
.is_int:
    mov rdi, [rbp - AIS_STATE]
    call obj_as_index
    ERR_M1 .fail
    mov rdx, [rbp - AIS_SELF]
    mov rcx, [rdx + PyListIterObject.it_seq]
    test rcx, rcx
    jz .done                    ; exhausted already
    test rax, rax
    jns .from_start
    xor eax, eax
.from_start:
    cmp rax, [rcx + PyArrayObject.ob_size]
    jle .store
    mov rax, [rcx + PyArrayObject.ob_size]
.store:
    mov [rdx + PyListIterObject.it_index], rax
.done:
    LOAD_NONE rax
    leave
    ret
.not_an_int:
    FAIL exc_TypeError_type, "an integer is required", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC array_iter_setstate

section .rodata
array_iter_name: db "array.arrayiterator", 0

section .data
align 8
global array_iter_type
array_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq array_iter_name          ; tp_name
    dq PyListIterObject_size    ; tp_basicsize
    dq array_iter_dealloc       ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq iter_self                ; tp_iter
    dq array_iter_next          ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC        ; tp_flags
    dq 0                        ; tp_bases
    dq iter_traverse_one        ; tp_traverse
    dq iter_clear_one           ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
