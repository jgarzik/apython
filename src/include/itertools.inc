; itertools.inc - the one layout every itertools iterator has.
%ifndef ITERTOOLS_INC
%define ITERTOOLS_INC

struc ItObj
    OB_HEAD
    .nv:    resq 1              ; how many Values follow .v
    .buf:   resq 1              ; a malloc'd array of int64 the object owns, or 0
    .nbuf:  resq 1              ; its length
    .x:     resq 1              ; four words whose meaning is the type's
    .y:     resq 1
    .z:     resq 1
    .w:     resq 1
    .v:                         ; Values; 0 is C's NULL
endstruc

; A slot is named by its offset, which is what the it_ helpers take.
%define IT_SLOT(n) (ItObj.v + 8 * (n))
%define IT_SIZE(n) IT_SLOT(n)   ; an instance with n slots

; The slot helpers, on the iterator in rbx.
%macro TAKE 1                   ; -> rax = the Value in slot %1, owned, or 0
    mov rdi, rbx
    mov esi, %1
    call it_take
%endmacro

%macro TAKE_OR_NONE 1
    mov rdi, rbx
    mov esi, %1
    call it_take_or_none
%endmacro

%macro NEXT 1                   ; -> rax = the next item of slot %1's iterator
    mov rdi, rbx
    mov esi, %1
    call it_next                ; err: 0 ends this iterator too, raised or not
%endmacro

%macro PUT 2                    ; slot %1 = %2, whose reference it takes
    mov rdx, %2
    mov rdi, rbx
    mov esi, %1
    call it_swap
%endmacro

%macro CLEAR 1
    xor edx, edx
    mov rdi, rbx
    mov esi, %1
    call it_swap
%endmacro

; IT_TYPE label, name, slots, next, new, flags, repr[, call]
%macro IT_TYPE 7-8 0
align 8
global %1
%1:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq %2                       ; tp_name
    dq IT_SIZE(%3)              ; tp_basicsize
    dq it_dealloc               ; tp_dealloc
    dq %7                       ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq %8                       ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
%ifidn %4, 0                    ; not an iterator after all
    dq 0                        ; tp_iter
%else
    dq it_iter_self             ; tp_iter
%endif
    dq %4                       ; tp_iternext
    dq 0                        ; tp_init
    dq %5                       ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq %6 | TYPE_FLAG_HAVE_GC   ; tp_flags
    dq 0                        ; tp_bases
    dq it_traverse              ; tp_traverse
    dq it_clear                 ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
%endmacro

;; IT_POSITIONAL name, fewest, most -- the start of itertools_<name>_new
;;   (rdi = class, rsi = args, rdx = how many): rbx = the class, r12 = the
;;   arguments, r13 = how many by position.  `.fail` answers 0.
%macro IT_POSITIONAL 3
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rsi, rdx
    lea rdx, [rel itertools_%1_type]
    CSTRING rcx, %str(%1)
    mov r8d, %2
    mov r9d, %3
    call it_args
    ERR_M1 .fail
    mov r13, rax
%endmacro

;; IT_BIND spec, slots -- the same start, for a type that takes keywords:
;;   rbx = the class, and the parameters in the frame at `slots`
%macro IT_BIND 2
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel %1]
    lea rcx, [rbp - %2]
    call clinic_bind
    ERR_M1 .fail
%endmacro

;; IT_BUILD slots, n -- the end: an instance of the class in rbx
%macro IT_BUILD 2
    mov rdi, rbx
    lea rsi, [rbp - %1]
    mov edx, %2
    call it_build
%endmacro

%macro IT_NEW_OUT 0
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    jmp .out
%endmacro

IN_SLOTS equ 40                 ; up to five Values
IN_ARGS  equ 72                 ; up to four parameters
IN_FRAME equ 72                 ; + 3 pushes = 96, 16-aligned

;; PAIR slot, slot -> rax = a tuple of the two, None for a 0
%macro PAIR 2
    mov rdi, rbx
    mov esi, %1
    mov edx, %2
    call it_pair_slots          ; err: passed on
%endmacro

;; NAMED_TYPE name, slots, flags, repr -- itertools_<name>_type, in .data
%macro NAMED_TYPE 2-4 TYPE_FLAG_BASETYPE, 0     ; name, slots, flags, repr
section .rodata
it_tp_name_%1: db "itertools.", %str(%1), 0
section .data
IT_TYPE itertools_%1_type, it_tp_name_%1, %2, itertools_%1_next, itertools_%1_new, %3, %4
%endmacro

%endif ; ITERTOOLS_INC
