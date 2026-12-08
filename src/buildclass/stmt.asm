; buildclass_stmt.asm - the `class` statement: __build_class__ and its helpers
;
; Implements the `class` statement: resolving bases through __mro_entries__,
; picking the metaclass, running __prepare__, executing the body in the
; returned namespace, and handing (name, bases, ns) to type_from_parts in
; buildclass.asm.
;
; bc_call_kw lives in buildclass.asm because type_from_parts calls it too, for
; __init_subclass__.

%include "macros.inc"
%include "object.inc"

; --- what buildclass.asm keeps ---
extern type_from_parts
extern bc_call_kw
extern bc_prepare_name

; --- the rest of the tree ---
extern ap_strcmp
extern builtins_dict_global
extern dict_new
extern eval_frame
extern exc_TypeError_type
extern exc_metatype
extern frame_free
extern frame_new
extern func_type
extern obj_decref
extern obj_getattr_opt
extern obj_incref
extern set_exception
extern str_from_cstr_heap
extern dict_type
extern dict_set
extern str_type
extern tuple_new
extern tuple_type
extern type_check_is_class
extern type_is_subtype
extern type_type
extern user_type_metatype

section .text

;; ============================================================================
;; bc_split_kwargs(names, Value *kwvals, PyObject **out) -> rax = 1 ok, 0 error
;;
;; Split a class statement's keywords into the metaclass and the rest:
;;   out[0] = the metaclass= value, borrowed, or 0
;;   out[1] = a tuple of the other names, owned
;;   out[2] = a tuple of their values, owned
;;
;; The two tuples are sized by a first pass, because they must be exactly as
;; long as what goes into them: one sized for the keywords INCLUDING metaclass
;; would end with a NULL slot, and whoever read it next would walk into the
;; hole.  Doing this as a function rather than inline keeps it away from the
;; four callee-saved registers __build_class__ has already spoken for.
;; ============================================================================
BSK_NAMES equ 8
BSK_VALS  equ 16
BSK_OUT   equ 24
BSK_N     equ 32
BSK_KEPT  equ 40
BSK_I     equ 48
BSK_FRAME equ 56          ; + 3 pushes = 80
DEF_FUNC_LOCAL bc_split_kwargs, BSK_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - BSK_NAMES], rdi
    mov [rbp - BSK_VALS], rsi
    mov [rbp - BSK_OUT], rdx
    mov qword [rdx], 0
    mov qword [rdx + 8], 0
    mov qword [rdx + 16], 0
    mov rax, [rdi + PyTupleObject.ob_size]
    mov [rbp - BSK_N], rax

    ; --- pass one: how many are not metaclass= ---
    mov qword [rbp - BSK_KEPT], 0
    mov qword [rbp - BSK_I], 0
.count:
    mov rax, [rbp - BSK_I]
    cmp rax, [rbp - BSK_N]
    jae .counted
    mov rdi, [rbp - BSK_NAMES]
    mov rdi, [rdi + PyTupleObject.ob_item]
    mov rdi, [rdi + rax*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "metaclass"
    call ap_strcmp
    test eax, eax
    je .count_next
    inc qword [rbp - BSK_KEPT]
.count_next:
    inc qword [rbp - BSK_I]
    jmp .count
.counted:

    mov rdi, [rbp - BSK_KEPT]
    call tuple_new
    test rax, rax
    jz .fail
    mov r12, rax
    mov rdi, [rbp - BSK_KEPT]
    call tuple_new
    test rax, rax
    jz .fail_names
    mov r13, rax

    ; --- pass two: fill them, and pick out the metaclass ---
    xor ebx, ebx                        ; the write index
    mov qword [rbp - BSK_I], 0
.fill:
    mov rax, [rbp - BSK_I]
    cmp rax, [rbp - BSK_N]
    jae .filled
    mov rdi, [rbp - BSK_NAMES]
    mov rdi, [rdi + PyTupleObject.ob_item]
    mov rdi, [rdi + rax*8]
    add rdi, PyStrObject.data
    CSTRING rsi, "metaclass"
    call ap_strcmp
    mov rcx, [rbp - BSK_I]
    mov rdx, [rbp - BSK_VALS]
    mov rdx, [rdx + rcx*8]              ; the value Value
    test eax, eax
    jne .keep
    mov rcx, [rbp - BSK_OUT]
    mov [rcx], rdx                      ; the metaclass, borrowed
    jmp .fill_next
.keep:
    mov rcx, [rbp - BSK_I]
    mov rax, [rbp - BSK_NAMES]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax + rcx*8]              ; the name
    INCREF rax
    mov rcx, [r12 + PyTupleObject.ob_item]
    mov [rcx + rbx*8], rax
    INCREF_V rdx, rax
    mov rcx, [r13 + PyTupleObject.ob_item]
    mov [rcx + rbx*8], rdx
    inc rbx
.fill_next:
    inc qword [rbp - BSK_I]
    jmp .fill
.filled:
    mov rcx, [rbp - BSK_OUT]
    mov [rcx + 8], r12
    mov [rcx + 16], r13
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fail_names:
    mov rdi, r12
    call obj_decref
.fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC bc_split_kwargs

;; ============================================================================
;; bc_prepare_namespace(meta, name, bases, fallback, kwnames, kwvalues)
;;   -> rax = the mapping, owned, with the fallback released; or 0 to keep
;;      the fallback
;; Fails: -1
;;
;; The namespace a class body executes in.  A metaclass that overrides
;; __prepare__ -- enum's EnumType, returning an _EnumDict that records every
;; member as it is stored -- gets that mapping used as the body's locals.
;; A failure leaves the fallback with the caller.
;; ============================================================================
BPN_META  equ 8
BPN_NAME  equ 16
BPN_BASES equ 24
BPN_FALL  equ 32
BPN_FN    equ 40
BPN_ARGS  equ 64
BPN_KWN   equ 80
BPN_KWV   equ 88
BPN_EXC   equ 96          ; current_exception before the call
BPN_EMPTY equ 104         ; the empty tuple made to stand for no bases, owned
BPN_FRAME equ 104         ; + 1 push = 112
DEF_FUNC_LOCAL bc_prepare_namespace, BPN_FRAME
    push rbx
    mov [rbp - BPN_META], rdi
    mov [rbp - BPN_NAME], rsi
    mov [rbp - BPN_BASES], rdx
    mov [rbp - BPN_FALL], rcx
    mov [rbp - BPN_KWN], r8
    mov [rbp - BPN_KWV], r9
    mov qword [rbp - BPN_EMPTY], 0

    ; __prepare__ is looked up on the metaclass as an attribute, so a
    ; classmethod arrives already bound.
    lea rdi, [rel bc_prepare_name]
    call str_from_cstr_heap
    test rax, rax
    jz .none
    mov rbx, rax
    mov rdi, [rbp - BPN_META]
    mov rsi, rbx
    call obj_getattr_opt        ; err: checked below after releasing name
    mov [rbp - BPN_FN], rax
    mov rdi, rbx
    call obj_decref
    cmp qword [rbp - BPN_FN], 0
    jne .have_fn
    cmp qword [gs:ThreadState.current_exception], 0
    jne .failed
    jmp .none
.have_fn:

    mov rax, [rbp - BPN_NAME]
    mov [rbp - BPN_ARGS], rax
    mov rax, [rbp - BPN_BASES]
    test rax, rax
    jnz .have_bases
    xor edi, edi
    call tuple_new
    mov [rbp - BPN_EMPTY], rax
.have_bases:
    mov [rbp - BPN_ARGS + 8], rax
    DUNDER_EXC_SAVE [rbp - BPN_EXC]
    mov rdi, [rbp - BPN_FN]
    lea rsi, [rbp - BPN_ARGS]
    mov edx, 2
    mov rcx, [rbp - BPN_KWN]
    mov r8, [rbp - BPN_KWV]
    call bc_call_kw             ; err: DUNDER_RAISED below tells a raise from a miss
    mov rbx, rax
    mov rdi, [rbp - BPN_FN]
    call obj_decref
    mov rdi, [rbp - BPN_EMPTY]
    test rdi, rdi
    jz .empty_released
    call obj_decref
.empty_released:
    test rbx, rbx
    jnz .have_ns
    ; A NULL means either "no usable __prepare__" or "it raised": return -1
    ; when an exception is pending so the caller propagates it.
    DUNDER_RAISED [rbp - BPN_EXC], .failed
    jmp .none
.have_ns:

    ; __prepare__ must return a mapping (not None or an arbitrary object),
    ; matching CPython's "<meta>.__prepare__() must return a mapping, not ...".
    V_TEST_PTR rbx, rcx
    ja .bad_prepare
    mov rcx, [rbx + PyObject.ob_type]
    cmp qword [rcx + PyTypeObject.tp_as_mapping], 0
    je .bad_prepare
    mov rdi, [rbp - BPN_FALL]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret

.bad_prepare:
    ; The metaclass names itself when it is a type; CPython writes
    ; "<metaclass>" for anything else, which is what `metaclass=BadMeta()`
    ; for a plain class gives.
    mov rdi, [rbp - BPN_META]
    mov rsi, rbx
    call bc_set_bad_prepare
    ; What it returned was ours, and is nobody's now.
    mov rcx, rbx
    DECREF_V rcx, rax
    jmp .failed
.none:
    xor eax, eax
    pop rbx
    leave
    ret
.failed:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC bc_prepare_namespace

;; ============================================================================
;; bc_set_bad_prepare(rdi = the metaclass, rsi = what __prepare__ returned)
;;   -> rax = 0, always, with CPython's TypeError pending
;;
;;   BadMeta.__prepare__() must return a mapping, not NoneType
;;   <metaclass>.__prepare__() must return a mapping, not NoneType
;;
;; The second form is CPython's when the metaclass is not a type -- there is
;; no tp_name to quote.
;; ============================================================================
BRP_META  equ 8
BRP_GOT   equ 16
BRP_BUF   equ 288
BRP_S1    equ 296           ; spill slots, by nesting depth
BRP_FRAME equ 304           ; 288 + 8 slots + 8 pad, + 0 pushes = 304, 16-aligned
DEF_FUNC_LOCAL bc_set_bad_prepare, BRP_FRAME
    mov [rbp - BRP_META], rdi
    mov [rbp - BRP_GOT], rsi

    ; Is the metaclass a type?  Asked FIRST, because type_check_is_class takes
    ; the object in rdi and the buffer wants rdi too.
    mov rdi, [rbp - BRP_META]
    call type_check_is_class
    lea rdi, [rbp - BRP_BUF]
    test eax, eax
    jz .brp_anon
    mov rcx, [rbp - BRP_META]
    mov rsi, [rcx + PyTypeObject.tp_name]
    jmp .brp_have_name
.brp_anon:
    CSTRING rsi, "<metaclass>"
.brp_have_name:
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, ".__prepare__() must return a mapping, not "
    call rbt_append_cstr
    mov rdi, rax
    ; value_type, not ob_type: an int or a float may be the Value itself, and
    ; reading a header off one gave "object" where CPython names the type.
    mov [rbp - BRP_S1], rdi
    mov rdi, [rbp - BRP_GOT]
    extern value_type
    call value_type
    mov rdi, [rbp - BRP_S1]
    test rax, rax
    jz .brp_unknown
    mov rsi, [rax + PyTypeObject.tp_name]
    jmp .brp_join
.brp_unknown:
    CSTRING rsi, "object"
.brp_join:
    call rbt_append_cstr
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - BRP_BUF]
    call set_exception
    leave
    ret
END_FUNC bc_set_bad_prepare

;; ============================================================================
;; builtin___build_class__(PyObject **args, int64_t nargs) -> rax = Value
;; __build_class__(body_func, class_name, *bases)
;;
;; 1. body_func = args[0], class_name = args[1]
;; 2. Create a class dict
;; 3. Execute body_func with class_dict as locals
;; 4. Create a new type object with class_dict as tp_dict
;; 5. Return the new type
;; ============================================================================
;; ============================================================================
;; bc_normalize_metatype(rdi = a metatype) -> rdi, with the interpreter's own
;; metatypes mapped to type_type
;;
;; user_type_metatype and exc_metatype are implementation detail: they exist
;; so an ordinary class and an exception class can carry different tp_call,
;; and no metaclass a program writes derives from either.  For the purpose of
;; "which metaclass is most derived" they are `type`.
;; ============================================================================
DEF_FUNC_BARE_LOCAL bc_normalize_metatype
    lea rax, [rel user_type_metatype]
    cmp rdi, rax
    je .bnm_type
    lea rax, [rel exc_metatype]
    cmp rdi, rax
    je .bnm_type
    ret
.bnm_type:
    lea rdi, [rel type_type]
    ret
END_FUNC bc_normalize_metatype

;; ============================================================================
;; builtin___build_class__(rdi = args, rsi = nargs) -> Value: the new class
;;
;; What every `class` statement compiles to a call of.  args[0] is the body's
;; code object wrapped in a function, args[1] its name, args[2:] the bases,
;; and the keywords arrive through kw_names_pending as they do for any
;; builtin.  In order: resolve the bases through __mro_entries__, split
;; `metaclass=` out of the keywords, pick the winning metatype, run its
;; __prepare__ for the namespace, execute the body in it, and hand name,
;; bases and namespace to type_from_parts -- or to the metaclass, when one
;; was given that is not a metatype we can build directly.
;;
;; Everything it builds on the way -- the two keyword tuples, the bases, the
;; bases as written, the namespace -- is kept in the frame and given back at
;; the one exit, .bc_out, which a refusal and a finished class both leave by.
;; A slot is zeroed where its reference is handed on, so the exit releases
;; exactly what is still held.
;; Fails: 0
;; ============================================================================
DEF_FUNC builtin___build_class__, 8            ; 5 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
; The frame word DEF_FUNC carves is [rbp-8] and the five pushes sit below it,
; at [rbp-16] to [rbp-48]; the 64 bytes carved after them are [rbp-56] to
; [rbp-112].  BCL_BASES was 48 -- the slot the caller's r15 is saved in -- so
; this function returned with r15 holding its bases tuple, or 0.
BCL_BASES equ 104       ; the bases tuple built from args[2:]
BCL_META  equ 56        ; the metaclass= keyword, or 0
BCL_NPOS  equ 64        ; positional arg count (nargs minus the keywords)
; bc_split_kwargs fills a three-slot scratch: the metaclass, then the class's
; own keyword names and values as two tuples.  Frame offsets count DOWN from
; rbp while the slots count up in address, so the lowest offset is out[2].
BCL_OMETA equ 88
BCL_OKWN  equ 80
BCL_OKWV  equ 72
; The bases AS WRITTEN, kept only when __mro_entries__ changed them, so they
; can be recorded as __orig_bases__ once the namespace exists.  96 rather than
; a lower number because the five pushes above occupy [rbp-16, rbp-48]: the
; carved space starts below them.
BCL_ORIG  equ 96
BCL_CELL  equ 112       ; __class__ cell returned by class body eval_frame, or 0
BCL_S1    equ 120           ; S1..S5: temporaries held across calls, by
BCL_S2    equ 128           ;   nesting depth, and argument arrays built for
BCL_S3    equ 136           ;   calls (at ascending addresses)
BCL_S4    equ 144
BCL_S5    equ 152
BCL_SUB   equ 112           ; 8 + 5 pushes (40) + 112 = 160, 16-aligned
; Where rsp sits once the prologue is done: the frame word, five pushes and
; BCL_SUB.
BCL_RSP   equ 8 + 40 + BCL_SUB
    sub rsp, BCL_SUB

    mov rbx, rdi            ; rbx = args
    xor r15d, r15d          ; no namespace yet
    mov qword [rbp - BCL_BASES], 0
    mov qword [rbp - BCL_META], 0
    mov qword [rbp - BCL_ORIG], 0
    mov qword [rbp - BCL_CELL], 0
    mov [rbp - BCL_NPOS], rsi
    mov qword [rbp - BCL_OKWN], 0
    mov qword [rbp - BCL_OKWV], 0

    ; Check nargs >= 2
    cmp rsi, 2
    jl .build_class_error

    ; `class C(metaclass=M)` passes M as a keyword in the trailing entries of
    ; the positional array with its name in kw_names_pending.  Split keywords
    ; off so metaclass= is handled as the metaclass rather than as a base.
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .bc_no_kwargs
    mov rcx, [rax + PyTupleObject.ob_size]
    sub [rbp - BCL_NPOS], rcx

    ; Every keyword but metaclass= belongs to the class, and is handed on to
    ; __prepare__, to the metaclass, and through it to __init_subclass__.
    mov rdi, rax
    mov rsi, [rbp - BCL_NPOS]
    lea rsi, [rbx + rsi*8]              ; where the keyword values start
    lea rdx, [rbp - BCL_OMETA]
    call bc_split_kwargs
    test eax, eax
    jz .build_class_error
    mov rax, [rbp - BCL_OMETA]
    mov [rbp - BCL_META], rax
.bc_no_kwargs:
    ; Consumed: anything we call from here on must not see them again.
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rsi, [rbp - BCL_NPOS]
    ; r12 will be used later for the type object

    ; Collect all positional base arguments into a tuple.
    xor eax, eax
    mov [rbp - BCL_BASES], rax
    cmp rsi, 3
    jl .bc_no_base
    mov [rbp - BCL_S1], rsi
    lea rdi, [rsi - 2]      ; nbases
    call tuple_new
    mov rsi, [rbp - BCL_S1]
    mov [rbp - BCL_BASES], rax
    mov r8, [rax + PyTupleObject.ob_item]
    xor r9, r9
.bc_base_copy:
    lea rcx, [r9 + 2]
    cmp rcx, rsi
    jge .bc_bases_written
    mov rdx, [rbx + rcx*8]
    mov [r8 + r9*8], rdx
    mov [rbp - BCL_S1], rsi
    mov [rbp - BCL_S2], r8
    mov [rbp - BCL_S3], r9
    INCREF_V rdx, rcx
    mov r9, [rbp - BCL_S3]
    mov r8, [rbp - BCL_S2]
    mov rsi, [rbp - BCL_S1]
    inc r9
    jmp .bc_base_copy

.bc_bases_written:
    ; PEP 560 runs over the bases AS WRITTEN.  `__mro_entries__` is handed the
    ; whole original tuple -- typing's NamedTuple asserts it can find itself
    ; in there -- so the tuple has to be complete before any of them is
    ; replaced, which is why this is a second pass and not part of the copy.
    mov rdi, [rbp - BCL_BASES]
    call bc_resolve_bases
    test rax, rax
    jz .bc_bases_failed
    mov rcx, [rbp - BCL_BASES]
    mov [rbp - BCL_BASES], rax
    cmp rax, rcx
    jne .bc_bases_substituted
    ; Nothing was replaced, and bc_resolve_bases answered the original
    ; increfed -- so there are two references and one of them is ours.
    mov rdi, rcx
    call obj_decref
    jmp .bc_no_base
.bc_bases_substituted:
    ; The written tuple survives as __orig_bases__; this reference becomes
    ; that one.  It is released once the namespace has taken a copy.
    mov [rbp - BCL_ORIG], rcx
    jmp .bc_no_base

.bc_bases_failed:
    ; Either a non-class base (reported below) or an exception raised by
    ; __mro_entries__ (already pending, so propagate it without overwriting).
    cmp qword [gs:ThreadState.current_exception], 0
    jne .bc_fail
    jmp .build_class_base_error

.bc_no_base:

    mov r13, [rbx]          ; r13 = body_func (args[0])
    mov r14, [rbx + ARG1]     ; r14 = class_name (args[1])

    ; Neither was checked, and both are dereferenced below: a function's code
    ; object off args[0], a str's characters off args[1].  `__build_class__
    ; (None, None)` read the None singleton's header as a code pointer.
    ; CPython names each refusal separately, and `class` statements never
    ; reach either -- this is the builtin called by hand.
    V_TEST_PTR r13, rax
    ja .bc_func_error
    mov rax, [r13 + PyObject.ob_type]
    lea rcx, [rel func_type]
    cmp rax, rcx
    jne .bc_func_error
    V_TEST_PTR r14, rax
    ja .bc_name_error
    mov rax, [r14 + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .bc_name_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bc_name_error
.bc_name_ok:

    ; A metaclass is inherited: `class D(C)` where type(C) is M gives D the
    ; metatype M as well.  CPython's rule is a winner among the explicit
    ; metaclass and every base's type -- the one that is a subclass of all the
    ; others, and a TypeError when no such one exists.
    ;
    ; The three built-in metatypes stand in for `type` and are not in any user
    ; metaclass's MRO, so each is normalised to type_type before subtype
    ; comparisons (otherwise a plain base yields user_type_metatype and hides a
    ; user metaclass such as ABCMeta).
    mov r8, [rbp - BCL_META]                ; the winner so far
    test r8, r8
    jz .bc_meta_default
    ; An explicit metaclass= may be any callable, not necessarily a type (e.g.
    ; `class D(object, metaclass=f)`).  Skip the subtype scan for non-types and
    ; call it directly below.
    mov [rbp - BCL_S1], r8
    mov rdi, r8
    call type_check_is_class
    mov r8, [rbp - BCL_S1]
    test eax, eax
    jz .bc_meta_scan_done
    jmp .bc_meta_have_winner
.bc_meta_default:
    ; No metaclass= keyword: CPython starts from type(bases[0]), not from
    ; type, so a first base whose type is not a metatype at all -- an
    ; instance of some class -- makes that class the metaclass.
    lea r8, [rel type_type]
    mov rcx, [rbp - BCL_BASES]
    test rcx, rcx
    jz .bc_meta_have_winner
    cmp qword [rcx + PyTupleObject.ob_size], 0
    je .bc_meta_have_winner
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdi, [rcx]
    V_TEST_PTR rdi, rax
    ja .bc_meta_have_winner
    mov rdi, [rdi + PyObject.ob_type]
    call bc_normalize_metatype
    mov r8, rdi
.bc_meta_have_winner:
    mov rcx, [rbp - BCL_BASES]
    test rcx, rcx
    jz .bc_meta_scan_done
    mov r9, [rcx + PyTupleObject.ob_size]
    mov r10, [rcx + PyTupleObject.ob_item]
    xor r11d, r11d
.bc_meta_scan:
    cmp r11, r9
    jge .bc_meta_scan_done
    mov rdi, [r10 + r11*8]
    test rdi, rdi
    jz .bc_meta_scan_next
    V_TEST_PTR rdi, rax
    ja .bc_meta_scan_imm
    mov rdi, [rdi + PyObject.ob_type]       ; the base's metatype
    jmp .bc_meta_scan_have
.bc_meta_scan_imm:
    ; Immediate non-pointer base (e.g. `class X(C, int()): pass`): its type
    ; (int/float) still participates in metaclass conflict checking.
    mov [rbp - BCL_S1], r8
    mov [rbp - BCL_S2], r9
    mov [rbp - BCL_S3], r10
    mov [rbp - BCL_S4], r11
    call value_type
    mov r11, [rbp - BCL_S4]
    mov r10, [rbp - BCL_S3]
    mov r9, [rbp - BCL_S2]
    mov r8, [rbp - BCL_S1]
    test rax, rax
    jz .bc_meta_scan_next
    mov rdi, rax
.bc_meta_scan_have:
    call bc_normalize_metatype
    cmp rdi, r8
    je .bc_meta_scan_next

    ; The winner already derives from this one: nothing to do.
    mov [rbp - BCL_S1], r8
    mov [rbp - BCL_S2], r9
    mov [rbp - BCL_S3], r10
    mov [rbp - BCL_S4], r11
    mov [rbp - BCL_S5], rdi
    mov rsi, rdi
    mov rdi, r8
    call type_is_subtype
    mov rdi, [rbp - BCL_S5]
    mov r11, [rbp - BCL_S4]
    mov r10, [rbp - BCL_S3]
    mov r9, [rbp - BCL_S2]
    mov r8, [rbp - BCL_S1]
    test eax, eax
    jnz .bc_meta_scan_next

    ; This one derives from the winner: it becomes the winner.
    mov [rbp - BCL_S1], r8
    mov [rbp - BCL_S2], r9
    mov [rbp - BCL_S3], r10
    mov [rbp - BCL_S4], r11
    mov [rbp - BCL_S5], rdi
    mov rsi, r8
    call type_is_subtype
    mov rdi, [rbp - BCL_S5]
    mov r11, [rbp - BCL_S4]
    mov r10, [rbp - BCL_S3]
    mov r9, [rbp - BCL_S2]
    mov r8, [rbp - BCL_S1]
    test eax, eax
    jz .bc_meta_conflict
    mov r8, rdi
.bc_meta_scan_next:
    inc r11
    jmp .bc_meta_scan

.bc_meta_conflict:
    FAIL exc_TypeError_type, "metaclass conflict: the metaclass of a derived class must be a (non-strict) subclass of the metaclasses of all its bases", .bc_fail

.bc_meta_scan_done:
    ; The three built-in metatypes go through type_from_parts as before --
    ; they have no __new__ of their own to run.
    lea rax, [rel type_type]
    cmp r8, rax
    je .bc_metaclass_settled
    lea rax, [rel user_type_metatype]
    cmp r8, rax
    je .bc_metaclass_settled
    lea rax, [rel exc_metatype]
    cmp r8, rax
    je .bc_metaclass_settled
    mov [rbp - BCL_META], r8

.bc_metaclass_settled:

    ; The namespace the body executes in.  A metaclass may supply its own
    ; through __prepare__, and that has to happen BEFORE the body runs --
    ; enum's EnumType returns an _EnumDict whose __setitem__ records each
    ; member, so with a plain dict every enum class fails on _member_names.
    ; Which metaclass it is has to be settled first, which is why the scan
    ; above moved ahead of the body.
    call dict_new
    mov r15, rax            ; r15 = class_dict
    cmp qword [rbp - BCL_META], 0
    je .bc_ns_ready
    mov rdi, [rbp - BCL_META]
    mov rsi, r14            ; the class name
    mov rdx, [rbp - BCL_BASES]
    mov rcx, r15            ; the plain dict, freed if __prepare__ supplies one
    mov r8, [rbp - BCL_OKWN]
    mov r9, [rbp - BCL_OKWV]
    call bc_prepare_namespace
    ERR_M1 .bc_fail             ; r15 is still the fallback, and the exit's
    test rax, rax
    jz .bc_ns_ready
    mov r15, rax
.bc_ns_ready:

    ; Execute body function with class_dict as locals
    ; frame_new(code, globals, builtins, locals)
    extern func_get_code
    mov rdi, r13
    call func_get_code
    mov rdi, rax
    mov rsi, [r13 + PyFuncObject.func_globals]  ; globals from body func
    mov rdx, [rel builtins_dict_global]         ; builtins dict
    mov rcx, r15                                ; class_dict as locals
    call frame_new
    mov r12, rax            ; r12 = new frame
    mov rdi, [r12 + PyFrame.code]
    call obj_decref         ; release the snapshot now owned by the frame

    ; Store body function in frame for COPY_FREE_VARS (closure support)
    mov [r12 + PyFrame.func_obj], r13

    ; eval_frame(frame)
    mov rdi, r12
    call eval_frame
    test rax, rax
    jnz .bc_body_ok
    cmp qword [gs:ThreadState.current_exception], 0
    je .bc_body_ok
    ; The frame goes here; the namespace and the rest at the exit.
    mov rdi, r12
    call frame_free
    jmp .bc_fail
.bc_body_ok:
    ; Keep the class body return value (the __class__ cell when the body uses
    ; super() / __class__, else None) so we can validate that the metaclass
    ; populated it with the returned class object (CPython builtin___build_class__).
    mov [rbp - BCL_CELL], rax

    ; Free the frame
    mov rdi, r12
    call frame_free

    ; PEP 560's other half: when the bases were substituted, the ones AS
    ; WRITTEN are recorded in the namespace.  `typing` reads __orig_bases__
    ; throughout -- NamedTuple, TypedDict and every generic alias base -- and
    ; nothing here set it; only types.new_class did.  It goes in after the
    ; body has run and before the metaclass sees the namespace, which is
    ; where CPython puts it.
    cmp qword [rbp - BCL_ORIG], 0
    je .bc_orig_done
    test r15, r15
    jz .bc_orig_release
    ; Only a real dict is written into.  A metaclass __prepare__ may answer
    ; any mapping, and going through the generic protocol here would run user
    ; code between the body and the metaclass call; type.__prepare__ answers
    ; a dict, which is every class the substitution can apply to.
    lea rax, [rel dict_type]
    cmp [r15 + PyObject.ob_type], rax
    jne .bc_orig_release
    CSTRING rdi, "__orig_bases__"
    call str_from_cstr_heap
    test rax, rax
    jz .bc_orig_release
    mov [rbp - BCL_S1], rax
    mov rdi, r15
    mov rsi, rax
    mov rdx, [rbp - BCL_ORIG]
    call dict_set               ; err: tested once the key is released
    mov rdi, [rbp - BCL_S1]
    mov [rbp - BCL_S1], rax ; the verdict, across the release
    call obj_decref
    mov rax, [rbp - BCL_S1]
    ERR_M1 .bc_fail             ; the namespace is the body's: a key of its
                                ; own refused the comparison
.bc_orig_release:
    mov rdi, [rbp - BCL_ORIG]
    mov qword [rbp - BCL_ORIG], 0
    call obj_decref
.bc_orig_done:

    ; With a metaclass, CPython calls meta(name, bases, ns) rather than
    ; building the type itself -- that is what runs M.__new__ and
    ; M.__init__, and what makes type(C) be M.
    cmp qword [rbp - BCL_META], 0
    je .bc_no_metaclass
    mov rdi, [rbp - BCL_META]
    ; CPython requires a callable here, not necessarily a type:
    ; `class D(metaclass=f)` for a plain function binds D to f's return value.

    ; meta(name, bases, ns, **kwds)
    mov rcx, [rbp - BCL_BASES]
    test rcx, rcx
    jnz .bc_meta_have_bases
    mov [rbp - BCL_S1], rdi
    xor edi, edi
    call tuple_new
    mov [rbp - BCL_BASES], rax
    mov rdi, [rbp - BCL_S1]
.bc_meta_have_bases:
    mov [rbp - BCL_S4], r14                      ; name
    mov rcx, [rbp - BCL_BASES]
    mov [rbp - BCL_S3], rcx                  ; bases
    mov [rbp - BCL_S2], r15                 ; namespace
    lea rsi, [rbp - BCL_S4]
    mov edx, 3
    mov rcx, [rbp - BCL_OKWN]
    mov r8, [rbp - BCL_OKWV]
    call bc_call_kw             ; err: its 0 is this function's answer too
    ; Kept as a Value, not unpacked: a metaclass that is not a type may answer
    ; anything, including an immediate.  Unpacking here and re-packing in the
    ; epilogue with a hardcoded heap ptr turned a returned 42 into a pointer to
    ; address 42.  A class is a pointer, and a pointer is its own Value, so
    ; the ordinary case is unchanged.
    ;
    ; The metaclass took its own reference to the namespace -- type.__new__
    ; increfs before type_from_parts consumes it -- so ours is not the
    ; class's, and the exit releases it with the bases.
    test rax, rax
    jz .bc_out
    ; Validate __classcell__ when the class body returned a PyCellObject.
    mov rcx, [rbp - BCL_CELL]
    V_TEST_PTR rcx, rdx
    ja .bc_out
    extern cell_type
    lea rdx, [rel cell_type]
    cmp [rcx + PyObject.ob_type], rdx
    jne .bc_out
    mov rdx, [rcx + PyCellObject.ob_ref]
    test rdx, rdx
    jz .bc_cell_missing
    cmp rdx, rax
    jne .bc_cell_wrong
    jmp .bc_out

.bc_cell_missing:
    ; Only raise RuntimeError if the metaclass returned a type (matching
    ; CPython's `if (PyType_Check(cls))` in builtin___build_class__): a
    ; metaclass returning None / delaying class creation is allowed.
    V_TEST_PTR rax, rcx
    ja .bc_out
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .bc_out
    mov rdi, rax
    DECREF_V rdi, rcx
    extern exc_RuntimeError_type
    FAIL exc_RuntimeError_type, "__class__ not set defining class. Was __classcell__ propagated to type.__new__?", .bc_fail

.bc_cell_wrong:
    mov rdi, rax
    DECREF_V rdi, rcx
    FAIL exc_TypeError_type, "__class__ set to wrong class defining class", .bc_fail

.bc_no_metaclass:
    ; Build the heaptype from (name, bases, namespace); the three-argument
    ; type() reaches the same code.  The class keywords go through the pending
    ; pair: type_from_parts calls __init_subclass__ and has no other way to
    ; know them.
    mov rax, [rbp - BCL_OKWN]
    mov [gs:ThreadState.class_kwnames_pending], rax
    mov rax, [rbp - BCL_OKWV]
    mov [gs:ThreadState.class_kwvalues_pending], rax
    mov rdi, r14
    mov rsi, [rbp - BCL_BASES]
    mov rdx, r15
    call type_from_parts        ; err: its 0 is this function's answer too
    xor r15d, r15d              ; consumed, whichever way that went
    mov qword [gs:ThreadState.class_kwnames_pending], 0
    mov qword [gs:ThreadState.class_kwvalues_pending], 0
    ; A class is a pointer and a pointer is its own Value, so what came back
    ; is the answer as it stands -- as is the 0 of a refusal.
    jmp .bc_out

.build_class_error:
    FAIL exc_TypeError_type, "__build_class__: not enough arguments", .bc_fail

.bc_func_error:
    FAIL exc_TypeError_type, "__build_class__: func must be a function", .bc_fail

.bc_name_error:
    FAIL exc_TypeError_type, "__build_class__: name is not a string", .bc_fail

.build_class_base_error:
    SET_EXC exc_TypeError_type, "bases must be types"

.bc_fail:
    xor eax, eax
.bc_out:
    ; rax is the answer: the class, whatever a metaclass returned, or 0 with
    ; the exception pending.  rbx carries it across the releases -- the
    ; argument array it held is not read again.
    lea rsp, [rbp - BCL_RSP]
    mov rbx, rax
    mov rdi, [rbp - BCL_OKWN]
    test rdi, rdi
    jz .bc_out_kwn
    call obj_decref
.bc_out_kwn:
    mov rdi, [rbp - BCL_OKWV]
    test rdi, rdi
    jz .bc_out_kwv
    call obj_decref
.bc_out_kwv:
    mov rdi, [rbp - BCL_BASES]
    test rdi, rdi
    jz .bc_out_bases
    call obj_decref
.bc_out_bases:
    mov rdi, [rbp - BCL_ORIG]
    test rdi, rdi
    jz .bc_out_orig
    call obj_decref
.bc_out_orig:
    mov rdi, [rbp - BCL_CELL]
    XDECREF_V rdi, rcx
    test r15, r15
    jz .bc_out_ns
    mov rdi, r15
    call obj_decref
.bc_out_ns:
    mov rax, rbx
    add rsp, BCL_SUB   ; must match the sub above: the epilogue unwinds
                       ; the locals by hand before popping the registers
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin___build_class__

;; ============================================================================
;; bc_resolve_bases(rdi = the bases as written) -> rax = the bases to use
;;
;; CPython's update_bases.  Every base that is already a class stands for
;; itself; anything else is asked what it stands for, and is handed the
;; ORIGINAL tuple -- unchanged, however many replacements have happened
;; already -- because that is what the answer may be computed from.
;;
;; Returns an owned reference: the original tuple, increfed, when nothing
;; needed replacing, or a fresh one.  0 with no exception means some base is
;; neither a class nor able to name one, which the caller reports.
;; ============================================================================
BRB_ORIG  equ 8
BRB_OUT   equ 16
BRB_N     equ 24
BRB_SCRAT equ 32            ; per-base: the class itself, or its entries tuple
BRB_TOTAL equ 40            ; how many real bases those add up to
BRB_ASKED equ 48            ; 1 once any base's __mro_entries__ has run
BRB_FRAME equ 64            ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL bc_resolve_bases, BRB_FRAME
    push rbx
    push r12
    mov [rbp - BRB_ORIG], rdi
    mov rax, [rdi + PyTupleObject.ob_size]
    mov [rbp - BRB_N], rax
    mov qword [rbp - BRB_OUT], 0
    mov qword [rbp - BRB_SCRAT], 0
    mov qword [rbp - BRB_TOTAL], 0
    mov qword [rbp - BRB_ASKED], 0

    ; A first pass that only asks: is any of them not a class?  The common
    ; case allocates nothing.
    xor ebx, ebx
.brb_scan:
    cmp rbx, [rbp - BRB_N]
    jge .brb_all_classes
    mov rax, [rbp - BRB_ORIG]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    call type_check_is_class
    test eax, eax
    jz .brb_needs_work
    inc rbx
    jmp .brb_scan

.brb_all_classes:
    mov rax, [rbp - BRB_ORIG]
    mov rdi, rax
    push rax
    call obj_incref
    pop rax
    pop r12
    pop rbx
    leave
    ret

.brb_needs_work:
    ; An __mro_entries__ result may have any length (0, 1, or multiple classes,
    ; e.g. typing.List[T] returns (list, Generic)), so results cannot be written
    ; in place over a tuple sized like the input.
    ;
    ; Two passes, over a SCRATCH tuple, because __mro_entries__ is user code
    ; and must run exactly once per base.  Each scratch slot holds either the
    ; class itself or the entries tuple that base stood for -- the two are
    ; told apart by ob_type, and a class is never a tuple -- and the second
    ; pass splices them into a tuple of the size they add up to.
    mov rdi, [rbp - BRB_N]
    call tuple_new
    test rax, rax
    jz .brb_fail
    mov [rbp - BRB_SCRAT], rax
    xor rbx, rbx
.brb_fill:
    cmp rbx, [rbp - BRB_N]
    jge .brb_splice
    mov rax, [rbp - BRB_ORIG]
    mov rax, [rax + PyTupleObject.ob_item]
    mov r12, [rax + rbx*8]
    mov rdi, r12
    call type_check_is_class
    test eax, eax
    jz .brb_ask
    mov rdi, r12
    call obj_incref
    mov rax, [rbp - BRB_SCRAT]
    mov rax, [rax + PyTupleObject.ob_item]
    mov [rax + rbx*8], r12
    inc qword [rbp - BRB_TOTAL]
    inc rbx
    jmp .brb_fill
.brb_ask:
    mov rdi, r12
    mov rsi, [rbp - BRB_ORIG]
    call bc_mro_entries
    test rax, rax
    jz .brb_fail_out
    or [rbp - BRB_ASKED], rdx
    mov rcx, [rbp - BRB_SCRAT]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + rbx*8], rax      ; bc_mro_entries hands over its reference
    mov rcx, [rax + PyTupleObject.ob_size]
    add [rbp - BRB_TOTAL], rcx
    inc rbx
    jmp .brb_fill

.brb_splice:
    mov rdi, [rbp - BRB_TOTAL]
    call tuple_new
    test rax, rax
    jz .brb_fail_out
    mov [rbp - BRB_OUT], rax
    xor rbx, rbx                ; index into the scratch
    xor r12, r12                ; index into the output
.brb_splice_loop:
    cmp rbx, [rbp - BRB_N]
    jge .brb_done
    mov rax, [rbp - BRB_SCRAT]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    lea rcx, [rel tuple_type]
    cmp [rdi + PyObject.ob_type], rcx
    je .brb_splice_entries
    ; a class: one base
    call obj_incref
    mov rax, [rbp - BRB_SCRAT]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    mov rax, [rbp - BRB_OUT]
    mov rax, [rax + PyTupleObject.ob_item]
    mov [rax + r12*8], rdi
    inc r12
    inc rbx
    jmp .brb_splice_loop
.brb_splice_entries:
    ; an entries tuple: as many bases as it holds, in order
    push rbx
    push r12
    xor ebx, ebx
.brb_entry_loop:
    mov rax, [rbp - BRB_SCRAT]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rcx, [rsp + 8]          ; the scratch index
    mov rdi, [rax + rcx*8]      ; the entries tuple
    cmp rbx, [rdi + PyTupleObject.ob_size]
    jge .brb_entry_done
    mov rax, [rdi + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    INCREF_V rdi, rcx
    mov rax, [rbp - BRB_OUT]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rcx, [rsp]              ; the output index
    mov [rax + rcx*8], rdi
    inc qword [rsp]
    inc rbx
    jmp .brb_entry_loop
.brb_entry_done:
    pop r12
    pop rbx
    inc rbx
    jmp .brb_splice_loop

.brb_done:
    mov rdi, [rbp - BRB_SCRAT]
    call obj_decref             ; releases the classes and the entries tuples
    ; Nothing had an __mro_entries__ -- only bases kept as they are -- so the
    ; bases are the ones written, and the caller must see the same tuple:
    ; that is what tells it not to record __orig_bases__, which CPython sets
    ; only when update_bases changed something.
    cmp qword [rbp - BRB_ASKED], 0
    jne .brb_changed
    mov rdi, [rbp - BRB_OUT]
    call obj_decref
    mov rdi, [rbp - BRB_ORIG]
    call obj_incref
    mov rax, [rbp - BRB_ORIG]
    pop r12
    pop rbx
    leave
    ret
.brb_changed:
    mov rax, [rbp - BRB_OUT]
    pop r12
    pop rbx
    leave
    ret

.brb_fail_out:
    mov rdi, [rbp - BRB_SCRAT]
    test rdi, rdi
    jz .brb_fail
    call obj_decref
    mov rdi, [rbp - BRB_OUT]
    test rdi, rdi
    jz .brb_fail
    call obj_decref
.brb_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC bc_resolve_bases

;; ============================================================================
;; bc_mro_entries(rdi = a base that is not a class, rsi = the bases tuple)
;;   -> rax = its entries tuple, owned, or 0; edx = 1 when an __mro_entries__
;;      produced it, 0 when the base had none and is kept as written
;;
;; PEP 560's __mro_entries__.  A base that is not a type is asked what it
;; stands for, and answers a TUPLE -- of any length.  `class C[T]` compiles to
;; a base of Generic[T], which answers one; typing.List[T] answers two, the
;; origin and Generic; a proxy may legitimately answer none.
;;
;; Returns the whole tuple rather than a single class, because __mro_entries__
;; may expand a base to 0, 1, or multiple classes (e.g. typing.List[T] returns
;; (list, Generic)).
;;
;; A non-tuple answer is CPython's own error, and is raised rather than
;; discarded -- it is a mistake in the object, not an object that declines.
;; So 0 comes back two ways: with an exception pending -- that one, or
;; whatever __mro_entries__ itself raised -- or with none, for a base that is
;; not an object at all.
;; ============================================================================
BME_BASES equ 8
BME_RES   equ 16
BME_ARG   equ 24
BME_S1    equ 48            ; spill slots, by nesting depth
BME_FRAME equ 56            ; 40 + 8 slots + 8 pad, + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL bc_mro_entries, BME_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BME_BASES], rsi

    test rbx, rbx
    jz .bme_no
    V_TEST_PTR rbx, rax
    ja .bme_keep                ; non-pointer immediate has no __mro_entries__: keep as-is

    CSTRING rdi, "__mro_entries__"
    extern str_intern_cstr
    call str_intern_cstr
    test rax, rax
    jz .bme_no
    mov [rbp - BME_S1], rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov rdi, [rbp - BME_S1]
    mov [rbp - BME_S1], rax
    call obj_decref
    mov rax, [rbp - BME_S1]
    test rax, rax
    jz .bme_clear_and_no
    mov [rbp - BME_RES], rax

    mov rax, [rbp - BME_BASES]
    mov [rbp - BME_ARG], rax
    mov rdi, [rbp - BME_RES]
    V_TEST_PTR rdi, rax
    ja .bme_uncallable          ; an int or a float has no tp_call to read
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jz .bme_uncallable
    lea rsi, [rbp - BME_ARG]
    mov edx, 1
    call rax
    mov [rbp - BME_S1], rax
    mov rdi, [rbp - BME_RES]
    call obj_decref
    mov rax, [rbp - BME_S1]
    test rax, rax
    jz .bme_no

    ; It has to be a tuple; what is IN it is the caller's business, and
    ; type_from_parts words a non-class base the way CPython does.
    mov rbx, rax
    V_TEST_PTR rbx, rax
    ja .bme_not_tuple
    lea rcx, [rel tuple_type]
    cmp [rbx + PyObject.ob_type], rcx
    jne .bme_not_tuple
    mov rax, rbx
    mov edx, 1                  ; an __mro_entries__ answered
    pop rbx
    leave
    ret

.bme_not_tuple:
    mov rcx, rbx
    DECREF_V rcx, rax           ; what it answered may be an immediate
    SET_EXC exc_TypeError_type, "__mro_entries__ must return a tuple"
    jmp .bme_no
.bme_uncallable:
    ; CPython calls it and reports what the call does: "'int' object is not
    ; callable".
    CSTRING rdi, `'\x01' object is not callable`
    mov rsi, [rbp - BME_RES]
    extern set_type_error_with_name
    call set_type_error_with_name
    mov rdi, [rbp - BME_RES]
    DECREF_V rdi, rcx
    jmp .bme_no
.bme_clear_and_no:
    ; No __mro_entries__ is not an error: CPython's update_bases keeps such a
    ; base as it is, and the metaclass decides what to make of it.
    ; zope.interface's `class IElement(Interface)`, where Interface is an
    ; InterfaceClass INSTANCE, is the reason that matters: type(Interface)
    ; is the metaclass, and it builds another instance.  type.__new__ still
    ; refuses a non-class base, in type_from_parts, in CPython's words.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .bme_keep
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.bme_keep:
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .bme_no
    INCREF_V rbx, rcx
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], rbx
    xor edx, edx                ; kept as written
    pop rbx
    leave
    ret
.bme_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC bc_mro_entries
