; itertools.asm - Iterator builtins: enumerate, zip, map, filter, reversed, sorted
;
; Each iterator type has: type object, _new(), _iternext(), _dealloc(), iter_self
; Builtin signatures: func(PyObject **args, int64_t nargs) -> PyObject*

%include "macros.inc"
%include "object.inc"

extern ap_malloc
extern gc_alloc
extern gc_track
extern gc_dealloc
extern ap_free
extern obj_incref
extern iter_traverse_one
extern iter_clear_one
extern obj_decref
extern obj_is_true
extern exc_TypeError_type
extern exc_StopIteration_type
extern tuple_new
extern list_new
extern obj_richcompare_bool
extern set_exception
extern int_type
extern list_append
extern int_to_i64
extern list_method_sort
extern type_type

;; ============================================================================
;; Struct definitions (inline)
;; ============================================================================
;; EnumerateIterObject: +0 PyObject (24B), +24 it_iter, +32 it_count                (40B)
;; ZipIterObject:       +0 PyObject (24B), +24 it_iters, +32 it_count, +40 it_strict (48B)
;; MapIterObject:       +0 PyObject (24B), +24 it_func, +32 it_iters, +40 it_count   (48B)
;; FilterIterObject:    +0 PyObject (24B), +24 it_func, +32 it_iter                  (40B)
;; ReversedIterObject:  +0 PyObject (24B), +24 it_seq, +32 it_index                  (40B)

; Offsets (all iterator objects — derived from PyObject_size = 24)
%define IT_FIELD1       (PyObject_size)
%define IT_FIELD2       (PyObject_size + 8)
%define ITER_OBJ_SIZE   (PyObject_size + 16)

; Extended sizes for zip (with strict flag) and map (with array+count)
%define ZIP_OBJ_SIZE    (PyObject_size + 24)
%define ZIP_STRICT      (PyObject_size + 16)
%define MAP_FUNC        (PyObject_size)
%define MAP_ITERS       (PyObject_size + 8)
%define MAP_COUNT       (PyObject_size + 16)
%define MAP_OBJ_SIZE    (PyObject_size + 24)

;; ============================================================================
;; Common: iter_self(self) -> self with INCREF
;; tp_iter for all our iterator types: return self
;; ============================================================================
DEF_FUNC_BARE_LOCAL itertools_iter_self
    INCREF rdi
    mov rax, rdi
    ret
END_FUNC itertools_iter_self

;; ============================================================================
;; Helper: call_iternext(rdi=iterator) -> rax = Value or NULL
;; Tries tp_iternext first, falls back to __next__ for heaptypes.
;; Clears StopIteration from current_exception (normal exhaustion).
;; Leaves other exceptions (ZeroDivisionError etc.) for callers to propagate.
;; Fails: 0?
;; ============================================================================
extern dunder_next
DEF_FUNC call_iternext, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, rax
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jnz .ci_have

    ; tp_iternext NULL — try __next__ on heaptype
    mov rdx, [rcx + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .ci_null
    lea rsi, [rel dunder_next]
    call dunder_call_1          ; err: 0, absent or raised, falls through `jnz .ci_ret`
    test rax, rax
    jnz .ci_ret               ; got a value, return it

    ; NULL from __next__ — a StopIteration is exhaustion, anything else is
    ; left for the caller to propagate
.ci_check:
    call clear_stopiteration
    jmp .ci_null

.ci_have:
    call rax
    ; A builtin iterator ends the same way: `map(next, its)` returns NULL
    ; with the StopIteration its function raised still pending, and the
    ; contract above says the caller sees exhaustion, not an error.
    test rax, rax
    jz .ci_check
.ci_ret:
    pop rbx
    leave
    ret

.ci_null:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC call_iternext

;; ============================================================================
;; clear_stopiteration() -> nothing; a pending StopIteration is dropped.
;; An iternext that calls user code (map's function, filter's
;; predicate) ends when that code raises StopIteration, as CPython's does:
;; there the consumer clears it, and the consumers here -- list(), sorted(),
;; set(), `yield from`, unpacking -- read a NULL with an exception still
;; pending as an error, so the iterator clears it before handing NULL back.
;; Clobbers the caller-saved registers.
;; ============================================================================
DEF_FUNC_LOCAL clear_stopiteration
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .cs_done
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel exc_StopIteration_type]
    cmp rcx, rdx
    jne .cs_done
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rax
    call obj_decref
.cs_done:
    leave
    ret
END_FUNC clear_stopiteration

;; ============================================================================
;; get_iterator(rdi = obj payload, esi = obj tag) -> rax = iterator, owned,
;;   or 0 with an exception pending: the TypeError that says the object is
;;   not iterable, or whatever its __iter__ raised.
;;
;; get_iterator_opt, below, is the same walk for a caller with a message of
;; its own: 0 with NOTHING pending means "not iterable", and 0 with an
;; exception pending means __iter__ raised or answered a non-iterator.
;;
;; Both consult tp_iter, then __iter__ on a heaptype, then the legacy
;; __getitem__ sequence protocol -- an object with __getitem__ and no
;; __iter__ is iterable, and iter() synthesises a counter that stops at
;; IndexError.
;;
;; The _opt form exists because callers that iterate a user-supplied argument
;; supply their own TypeError wording ("set() argument is not iterable",
;; "list.extend() argument must be iterable", "can only assign an iterable")
;; while still supporting tp_iter, __iter__, and the __getitem__ protocol.
;;
;; Clobbers caller-saved regs.
;; Fails: 0
;; ============================================================================
DEF_FUNC get_iterator, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi                ; Value, kept for the error message
    call get_iterator_opt
    ERR_PENDING .gi_out         ; __iter__ raised: 0, as it stands
    test rax, rax
    jz .gi_not_iterable
.gi_out:
    pop rbx
    leave
    ret
.gi_not_iterable:
    ; CPython names the type: "'int' object is not iterable".
    mov rsi, rbx
    lea rdi, [rel gi_not_iterable_msg]
    extern set_type_error_with_name
    call set_type_error_with_name       ; answers 0, which is the result
    jmp .gi_out
END_FUNC get_iterator

section .rodata
gi_not_iterable_msg: db "'", 1, "' object is not iterable", 0
section .text

;; ============================================================================
;; get_iterator_opt(rdi = Value) -> rax = iterator, owned, or 0.
;; Fails: 0?
;; ============================================================================
DEF_FUNC get_iterator_opt, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx

    ; Immediates and NULL cannot be iterated (int, float, NULL)
    V_TEST_PTR rdi, rax
    ja .no_iter

    mov rax, [rdi + PyObject.ob_type]
    test rax, rax
    jz .no_iter
    mov rcx, rax                   ; save type
    mov rax, [rax + PyTypeObject.tp_iter]
    test rax, rax
    jnz .have_iter

    ; tp_iter NULL — try __iter__ on heaptype (same as op_get_iter)
    mov rdx, [rcx + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .no_iter
    mov rbx, rdi                   ; save obj for __getitem__ fallback
    extern dunder_iter
    lea rsi, [rel dunder_iter]
    extern dunder_call_1
    ; Snapshot rather than test for non-NULL: inside an except block
    ; current_exception holds the active exception, so a plain test would
    ; misread an absent __iter__ as a raise and skip the __getitem__ fallback.
    DUNDER_EXC_SAVE r10
    push r10
    sub rsp, 8
    call dunder_call_1          ; err: 0, absent or raised, falls through `jnz .validate_iter`
    add rsp, 8
    pop r10
    test rax, rax
    jnz .validate_iter

    ; __iter__ returned NULL: did it raise, or is there no __iter__ at all?
    DUNDER_RAISED r10, .iter_exc_pending

    ; __iter__ not found — try __getitem__ sequence protocol
    mov rdi, rbx
    jmp .try_getitem

.have_iter:
    call rax
    ERR_NULL .iter_failed       ; tp_iter raised
    ; rax = iterator — validate it has iternext

.validate_iter:
    ; rax = iterator object. Validate it has tp_iternext or __next__.
    mov rbx, rax                   ; save iterator
    ; __iter__ can answer anything, an immediate included, and an immediate
    ; has no ob_type to read: `__iter__ = lambda s: 5` was a segfault here.
    V_TEST_PTR rax, rcx
    ja .iter_bad_value
    mov rcx, [rax + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_iternext]
    test rdx, rdx
    jnz .iter_ok                   ; has tp_iternext, good

    ; No tp_iternext — check for __next__ on heaptype
    mov rdx, [rcx + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .iter_bad                   ; not a heaptype and no tp_iternext

    ; Check if __next__ exists via dunder_lookup
    mov rdi, rcx                   ; type
    lea rsi, [rel dunder_next]
    extern dunder_exists
    call dunder_exists
    test eax, eax
    jz .iter_bad                   ; no __next__ found
    ; Has __next__, good

.iter_ok:
    mov rax, rbx                   ; restore iterator
    pop rbx
    leave
    ret

.iter_bad:
    ; The type is kept across the DECREF and the object is not: naming it
    ; afterwards would read ob_type out of the block just freed.
    mov rax, [rbx + PyObject.ob_type]
    push rax
    push rax                    ; twice, to keep rsp 16-byte aligned
    mov rdi, rbx
    call obj_decref
    pop rsi
    pop rsi
    CSTRING rdi, `iter() returned non-iterator of type '\x01'`
    extern set_type_error_with_typename
    call set_type_error_with_typename
    jmp .iter_failed

.iter_bad_value:
    mov rdi, rbx
    extern value_type
    call value_type             ; int or float; there is nothing to release
    mov rsi, rax
    CSTRING rdi, `iter() returned non-iterator of type '\x01'`
    call set_type_error_with_typename
    jmp .iter_failed

.try_getitem:
    ; rdi = original object. Check if it has __getitem__ on heaptype.
    mov rcx, [rdi + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .no_iter
    mov rbx, rdi                   ; save obj
    mov rdi, rcx                   ; type
    extern dunder_getitem
    lea rsi, [rel dunder_getitem]
    call dunder_exists
    test eax, eax
    jz .no_iter                    ; no __getitem__
    ; Has __getitem__ — create seq_iter
    mov rdi, rbx                   ; obj
    call seq_iter_new
    pop rbx
    leave
    ret

.no_iter:
    ; Not iterable.  No exception: the caller names the argument.
    xor eax, eax
    pop rbx
    leave
    ret

.iter_exc_pending:
.iter_failed:
    ; __iter__ raised, or handed back something that is not an iterator.  The
    ; exception is pending, and 0 with one pending is this function's failure.
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC get_iterator_opt

;; ============================================================================
;; ENUMERATE
;; ============================================================================

;; ============================================================================
;; enum_parse_start(rdi = Value) -> rax = owned exact int Value, or 0
;; Fails: 0?
;; If 0 with current_exception == 0, the value is not an integer (caller checks
;; iterable first and raises TypeError).  If 0 with current_exception != 0,
;; __index__ itself raised and the caller propagates it.
;; ============================================================================
DEF_FUNC_LOCAL enum_parse_start, 8      ; + 1 push = 16, 16-aligned
    push rbx
    V_IS_INT rdi, rax
    jae .eps_smallint
    V_TEST_PTR rdi, rax
    ja .eps_not_int
    mov rbx, rdi
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel int_type]
    cmp rax, rcx
    je .eps_exact_int
    extern bool_type
    lea rcx, [rel bool_type]
    cmp rax, rcx
    je .eps_bool
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .eps_int_sub
    mov rcx, [rax + PyTypeObject.tp_as_number]
    test rcx, rcx
    jz .eps_not_int
    mov rcx, [rcx + PyNumberMethods.nb_index]
    test rcx, rcx
    jz .eps_not_int
    mov rdi, rbx
    call rcx                    ; returns owned int (or subclass) Value, or 0
    test rax, rax
    jz .eps_not_int             ; exception pending if __index__ raised
    V_IS_INT rax, rdx
    jae .eps_done
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel int_type]
    cmp rcx, rdx
    je .eps_done
    ; Normalize int subclass / bool returned by __index__ to exact int.
    mov rbx, rax
    mov rdi, rbx
    mov rsi, V_INT(0)
    extern int_add
    call int_add
    push rax
    push rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    pop rax
    pop rcx
    jmp .eps_done
.eps_int_sub:
    mov rdi, rbx
    mov rsi, V_INT(0)
    call int_add
    jmp .eps_done
.eps_bool:
    mov rax, V_INT(0)
    lea rcx, [rel bool_true]
    cmp rbx, rcx
    jne .eps_done
    mov rax, V_INT(1)
    jmp .eps_done
.eps_exact_int:
    INCREF rbx
    mov rax, rbx
    jmp .eps_done
.eps_smallint:
    mov rax, rdi
    jmp .eps_done
.eps_not_int:
    xor eax, eax
.eps_done:
    pop rbx
    leave
    ret
END_FUNC enum_parse_start

EN_ARGS    equ 8
EN_NPOS    equ 16
EN_START   equ 24     ; owned exact int Value (SmallInt or PyIntObject*)
EN_ITER    equ 32     ; local: iterable pointer
EN_TYPE    equ 40     ; class to instantiate (enumerate_iter_type or subclass)
; The start= argument as it arrived, for the message when it is not an
; integer: the refusal named no type at all, and carried a literal %s.
EN_BADVAL  equ 48
EN_S1     equ 64            ; spill slots, by nesting depth
EN_S2     equ 72
EN_S3     equ 80
EN_S4     equ 88
EN_S5     equ 96
EN_S6     equ 104
EN_FRAME  equ 104           ; 56 + 48 slots, + 3 pushes = 128, 16-aligned

;; builtin_enumerate_for_type(rdi = args, rsi = nargs, rdx = cls) -> obj or 0
;; Fails: 0
DEF_FUNC_LOCAL builtin_enumerate_for_type, EN_FRAME
    push rbx
    push r12
    push r13
.en_body:
    mov [rbp - EN_ARGS], rdi    ; save args
    mov [rbp - EN_TYPE], rdx    ; save target class
    mov r12, rsi                ; nargs (total including kwargs)
    mov rax, V_INT(0)           ; default start = 0 (SmallInt Value)
    mov [rbp - EN_START], rax
    mov qword [rbp - EN_ITER], 0       ; init iterable ptr to 0 (used to detect kwarg case)

    ; Check for kwargs
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jnz .enum_parse_kw

    ; No kwargs — positional only path
    mov [rbp - EN_NPOS], r12
    cmp r12, 1
    jl .enum_error
    cmp r12, 2
    jg .enum_error

    ; Save iterable Value to local (args[0])
    mov rbx, [rbp - EN_ARGS]
    mov rax, [rbx]              ; args[0] = the iterable Value
    mov [rbp - EN_ITER], rax

    cmp r12, 2
    jne .enum_get_iter

    ; start = index(args[1]) (positional, arbitrary-precision int Value)
    mov rdi, [rbx + ARG1]
    mov [rbp - EN_BADVAL], rdi
    call enum_parse_start
    ERR_PENDING .enum_fail
    test rax, rax
    jz .enum_type_error
    mov [rbp - EN_START], rax
    jmp .enum_get_iter

.enum_parse_kw:
    ; rax = kw_names tuple
    mov rcx, [rax + PyTupleObject.ob_size]   ; n_kw
    mov r8, r12
    sub r8, rcx                              ; n_pos (original, for offset calculations)
    mov [rbp - EN_NPOS], r8                  ; will be updated if iterable= found

    ; Validate: n_pos must be 0 or 1
    cmp r8, 2
    jge .enum_error

    ; Iterate kwarg names
    ; r8 = original n_pos (DO NOT MODIFY during loop - used for offset calc)
    ; [rbp - EN_NPOS] = effective n_pos (updated when iterable= found)
    xor r9d, r9d
.enum_kw_loop:
    cmp r9, rcx
    jge .enum_kw_done

    ; Get kwarg name string ptr from tuple
    mov r10, [rax + PyTupleObject.ob_item]        ; kw names payloads
    mov r10, [r10 + r9*8]

    ; Compute value offset in args: (original_n_pos + kw_idx) * 8
    ; Use r8 (original n_pos), NOT [rbp - EN_NPOS] which may have been updated
    mov r11, r8
    add r11, r9
    shl r11, 3

    ; Compare with "start"
    mov [rbp - EN_S1], rax
    mov [rbp - EN_S2], rcx
    mov [rbp - EN_S3], r8
    mov [rbp - EN_S4], r9
    mov [rbp - EN_S5], r11
    lea rdi, [r10 + PyStrObject.data]
    CSTRING rsi, "start"
    call ap_strcmp
    mov r10d, eax
    mov r11, [rbp - EN_S5]
    mov r9, [rbp - EN_S4]
    mov r8, [rbp - EN_S3]
    mov rcx, [rbp - EN_S2]
    mov rax, [rbp - EN_S1]
    test r10d, r10d
    jnz .enum_kw_try_iterable

    ; Found "start" — extract owned exact int Value
    mov [rbp - EN_S1], rax
    mov [rbp - EN_S2], rcx
    mov [rbp - EN_S3], r8
    mov [rbp - EN_S4], r9
    mov rbx, [rbp - EN_ARGS]
    mov rdi, [rbx + r11]           ; the value Value
    mov [rbp - EN_BADVAL], rdi
    call enum_parse_start
    ERR_PENDING .enum_fail
    test rax, rax
    jz .enum_type_error
    mov [rbp - EN_S5], rax
    mov [rbp - EN_S6], rax
    mov rdi, [rbp - EN_START]
    XDECREF_V rdi, rcx
    mov rax, [rbp - EN_S6]
    mov rcx, [rbp - EN_S5]
    mov [rbp - EN_START], rax
    mov r9, [rbp - EN_S4]
    mov r8, [rbp - EN_S3]
    mov rcx, [rbp - EN_S2]
    mov rax, [rbp - EN_S1]
    jmp .enum_kw_next

.enum_kw_try_iterable:
    ; Compare with "iterable"
    ; NOTE: r10 was clobbered by strcmp result above, must reload from tuple
    mov [rbp - EN_S1], rax
    mov [rbp - EN_S2], rcx
    mov [rbp - EN_S3], r8
    mov [rbp - EN_S4], r9
    mov [rbp - EN_S5], r11
    ; Reload r10 = kwarg name string ptr from tuple
    mov r10, [rax + PyTupleObject.ob_item]        ; kw names payloads
    mov r10, [r10 + r9*8]
    lea rdi, [r10 + PyStrObject.data]
    CSTRING rsi, "iterable"
    call ap_strcmp
    mov r10d, eax
    mov r11, [rbp - EN_S5]
    mov r9, [rbp - EN_S4]
    mov r8, [rbp - EN_S3]
    mov rcx, [rbp - EN_S2]
    mov rax, [rbp - EN_S1]
    test r10d, r10d
    jnz .enum_kw_unknown

    ; Found \"iterable\" — original n_pos must be 0 (no positional iterable)
    cmp r8, 1
    jge .enum_error

    ; Save iterable Value to locals (do NOT overwrite args - that corrupts value stack!)
    mov rbx, [rbp - EN_ARGS]
    mov r10, [rbx + r11]           ; the iterable Value
    mov [rbp - EN_ITER], r10
    ; Mark that we now have 1 effective positional (but don't change r8!)
    mov qword [rbp - EN_NPOS], 1
    jmp .enum_kw_next

.enum_kw_unknown:
    ; Unknown kwarg — raise TypeError
    jmp .enum_error

.enum_kw_next:
    inc r9
    jmp .enum_kw_loop

.enum_kw_done:
    mov qword [gs:ThreadState.kw_names_pending], 0

    ; Validate: must have exactly 1 effective positional (the iterable)
    mov rax, [rbp - EN_NPOS]
    cmp rax, 1
    jne .enum_error

    ; If iterable= kwarg was found, EN_ITER is already set.
    ; Otherwise (positional iterable), copy from args[0].
    ; Check if EN_ITER is still 0 (unset).
    cmp qword [rbp - EN_ITER], 0
    jne .enum_get_iter
    ; No iterable= kwarg — iterable is positional args[0]
    mov rbx, [rbp - EN_ARGS]
    mov rax, [rbx]              ; args[0] = the iterable Value
    mov [rbp - EN_ITER], rax

.enum_get_iter:
    ; Get iterator from saved iterable (locals, not args - args on value stack)
    mov rdi, [rbp - EN_ITER]
    call get_iterator
    ERR_NULL .enum_fail
    mov rbx, rax                  ; rbx = underlying iterator

    ; Allocate EnumerateIterObject (exact or subclass via descr_alloc)
    mov rdi, [rbp - EN_TYPE]
    lea rsi, [rel enumerate_iter_type]
    mov edx, ITER_OBJ_SIZE
    extern descr_alloc
    call descr_alloc

    ; Fill fields (transfers ownership of rbx and EN_START)
    mov [rax + IT_FIELD1], rbx       ; it_iter
    mov r13, [rbp - EN_START]
    mov [rax + IT_FIELD2], r13       ; it_count (owned exact int Value)
    mov qword [rbp - EN_START], 0

    ; Exact enumerate_iter_type needs gc_track here; builtin_sub_alloc
    ; already tracked subclass instances.
    lea rcx, [rel enumerate_iter_type]
    cmp [rbp - EN_TYPE], rcx
    jne .enum_tracked
    mov [rbp - EN_S1], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - EN_S1]
.enum_tracked:
    pop r13
    pop r12
    pop rbx
    leave
    ret

.enum_type_error:
    mov qword [gs:ThreadState.kw_names_pending], 0
    ; CPython builds the iterator before it looks at start=, so an argument
    ; that is wrong in both ways is reported as the iterable it is not:
    ; enumerate(True, True) is "'bool' object is not iterable" there.
    mov rdi, [rbp - EN_ITER]
    test rdi, rdi
    jnz .enum_te_have_iterable
    mov rax, [rbp - EN_ARGS]
    mov rdi, [rax]
    mov [rbp - EN_ITER], rdi
.enum_te_have_iterable:
    mov rdi, [rbp - EN_ITER]
    call get_iterator                   ; 0 if it is not one
    ERR_NULL .enum_fail
    mov rdi, rax
    call obj_decref
    mov rsi, [rbp - EN_BADVAL]
    CSTRING rdi, `'\x01' object cannot be interpreted as an integer`
    call set_type_error_with_name
    jmp .enum_fail

.enum_error:
    mov qword [gs:ThreadState.kw_names_pending], 0
    SET_EXC exc_TypeError_type, "enumerate() requires 1 or 2 arguments"
.enum_fail:
    mov rdi, [rbp - EN_START]
    XDECREF_V rdi, rcx
    xor eax, eax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_enumerate_for_type

;; enumerate_iternext(self) -> PyObject* (2-tuple) or NULL
DEF_FUNC_LOCAL enumerate_iternext, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi            ; self

    ; Call underlying iterator's iternext
    mov rdi, [rbx + IT_FIELD1]       ; it_iter
    call call_iternext          ; err: 0 propagates both exhaustion and exception
    test rax, rax
    jz .enum_exhausted
    mov r12, rax             ; r12 = value Value from iternext

    ; Current count Value (ownership transfers to tuple[0]); compute next count.
    mov r13, [rbx + IT_FIELD2]       ; r13 = owned count Value
    V_IS_INT r13, rcx
    jb .enum_inc_gmp
    mov rdi, r13
    V_TO_I64 rdi
    inc rdi
    extern val_from_i64
    call val_from_i64
    jmp .enum_have_next
.enum_inc_gmp:
    mov rdi, r13
    mov rsi, V_INT(1)
    call int_add
.enum_have_next:
    mov [rbx + IT_FIELD2], rax       ; store next owned count Value

    ; Create 2-tuple
    mov edi, 2
    call tuple_new
    ; Fill: tuple[0] = count, tuple[1] = value
    mov r8, [rax + PyTupleObject.ob_item]
    mov [r8], r13            ; slot 0 (owned count Value)
    mov [r8 + 8], r12        ; slot 1

    pop r13
    pop r12
    pop rbx
    leave
    ret

.enum_exhausted:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC enumerate_iternext

;; enumerate_dealloc(self)

;; ============================================================================
;; The traverse/clear pairs for the wrapper iterators.
;;
;; All wrapper iterators are GC-tracked so reference cycles through them are
;; collected.  enumerate and reversed hold one owned pointer at IT_FIELD1 (+24)
;; and a raw integer at IT_FIELD2 (+32), so they reuse iter_traverse_one and
;; iter_clear_one unchanged.  The other three need their own:
;;
;;   filter  two owned pointers, and the first is legitimately NULL for
;;           filter(None, xs), so a clear must not read 0 as "already done"
;;   zip     an ap_malloc'd array of iterators, walked by a count
;;   map     an array as well, plus a Value -- not a pointer -- for the
;;           function, which needs VISIT_V and DECREF_V rather than the
;;           pointer forms
;;
;; A clear has to leave the object safe for the dealloc that follows: every
;; field it releases is zeroed, and the array pointer with them, which is why
;; each dealloc's NULL checks matter.  ap_free is NULL-safe.
;; ============================================================================

;; filter_traverse(rdi = self) -> nothing
DEF_FUNC_LOCAL filter_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + IT_FIELD1]  ; the function, or NULL for filter(None, xs)
    V_TEST_PTR rdi, rax         ; a Value: only a pointer is the collector's
    ja .ft_iter
    VISIT_PTR rdi
.ft_iter:
    mov rdi, [rbx + IT_FIELD2]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC filter_traverse

;; filter_clear(rdi = self) -> nothing
DEF_FUNC_LOCAL filter_clear, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + IT_FIELD1]
    test rdi, rdi
    jz .fc_iter
    mov qword [rbx + IT_FIELD1], 0
    XDECREF_V rdi, rax
.fc_iter:
    mov rdi, [rbx + IT_FIELD2]
    test rdi, rdi
    jz .fc_done
    mov qword [rbx + IT_FIELD2], 0
    call obj_decref
.fc_done:
    pop rbx
    leave
    ret
END_FUNC filter_clear

;; iters_array_traverse(rdi = self) -> nothing
;; zip: an iterator array at IT_FIELD1 (+24) walked by a count at IT_FIELD2 (+32).
DEF_FUNC_LOCAL iters_array_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    push r12
    push r13
    mov rbx, [rdi + IT_FIELD1]
    mov r12, [rdi + IT_FIELD2]
    test rbx, rbx
    jz .iat_done
    xor r13d, r13d
.iat_loop:
    cmp r13, r12
    jge .iat_done
    mov rdi, [rbx + r13 * 8]
    VISIT_PTR rdi
    inc r13
    jmp .iat_loop
.iat_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC iters_array_traverse

;; iters_array_clear(rdi = self) -> nothing
IAC_S1    equ 16            ; spill slots, by nesting depth
IAC_FRAME equ 24            ; 8 + 8 slots + 8 pad, + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL iters_array_clear, IAC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, [rbx + IT_FIELD1]
    mov r13, [rbx + IT_FIELD2]
    test r12, r12
    jz .iac_done
    ; Unhook first, so a decref that re-enters cannot walk the array again.
    mov qword [rbx + IT_FIELD1], 0
    mov qword [rbx + IT_FIELD2], 0
    xor ecx, ecx
.iac_loop:
    cmp rcx, r13
    jge .iac_free
    mov [rbp - IAC_S1], rcx
    mov rdi, [r12 + rcx * 8]
    call obj_decref
    mov rcx, [rbp - IAC_S1]
    inc rcx
    jmp .iac_loop
.iac_free:
    mov rdi, r12
    call ap_free
.iac_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC iters_array_clear

;; map_traverse(rdi = self) -> nothing
;; map: a Value function at MAP_FUNC (+24), then iterator array (+32) and count (+40).
DEF_FUNC_LOCAL map_traverse      ; + 4 pushes = 32, 16-aligned at every VISIT call
    push rbx
    push r12
    push r13
    push r15                    ; loop index (r14 is the visit callback)
    mov rbx, rdi
    mov rax, [rbx + MAP_FUNC]
    VISIT_V rax, rcx
    mov r12, [rbx + MAP_ITERS]
    mov r13, [rbx + MAP_COUNT]
    test r12, r12
    jz .mt_done
    xor r15d, r15d
.mt_loop:
    cmp r15, r13
    jge .mt_done
    mov rdi, [r12 + r15 * 8]
    VISIT_PTR rdi
    inc r15
    jmp .mt_loop
.mt_done:
    pop r15
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC map_traverse

;; map_clear(rdi = self) -> nothing
MC_S1     equ 16            ; spill slots, by nesting depth
MC_FRAME  equ 24            ; 8 + 8 slots + 8 pad, + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL map_clear, MC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rax, [rbx + MAP_FUNC]
    test rax, rax
    jz .mc_iters
    mov qword [rbx + MAP_FUNC], 0
    DECREF_V rax, rcx
.mc_iters:
    mov r12, [rbx + MAP_ITERS]
    mov r13, [rbx + MAP_COUNT]
    test r12, r12
    jz .mc_done
    mov qword [rbx + MAP_ITERS], 0
    mov qword [rbx + MAP_COUNT], 0
    xor ecx, ecx
.mc_loop:
    cmp rcx, r13
    jge .mc_free
    mov [rbp - MC_S1], rcx
    mov rdi, [r12 + rcx * 8]
    call obj_decref
    mov rcx, [rbp - MC_S1]
    inc rcx
    jmp .mc_loop
.mc_free:
    mov rdi, r12
    call ap_free
.mc_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC map_clear

;; enumerate_clear(rdi = self) -> nothing
;; Releases both IT_FIELD1 (iterator) and IT_FIELD2 (owned int Value).
;; Also called by descr_sub_dealloc for Python subclasses of enumerate.
DEF_FUNC_LOCAL enumerate_clear, 8       ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + IT_FIELD1]
    mov qword [rbx + IT_FIELD1], 0
    test rdi, rdi
    jz .ec_count
    call obj_decref
.ec_count:
    mov rdi, [rbx + IT_FIELD2]
    mov qword [rbx + IT_FIELD2], 0
    XDECREF_V rdi, rcx
    pop rbx
    leave
    ret
END_FUNC enumerate_clear

;; enumerate_dealloc(rdi = self) -> nothing
DEF_FUNC_LOCAL enumerate_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; Release iterator and owned count Value
    call enumerate_clear

    ; Free self
    mov rdi, rbx
    call gc_dealloc

    pop rbx
    leave
    ret
END_FUNC enumerate_dealloc

;; ============================================================================
;; ZIP
;; ============================================================================

;; builtin_zip(args, nargs) -> ZipIterObject*
;; Fails: 0
;; Supports strict= kwarg (PEP 618)
extern ap_strcmp
extern exc_ValueError_type
extern bool_true
ZP_ARGS    equ 8
ZP_NARGS   equ 16
ZP_NPOS    equ 24
ZP_STRICT  equ 32
ZP_TYPE    equ 40
ZP_S1      equ 48            ; spill slots, by nesting depth
ZP_S2      equ 56
ZP_S3      equ 64
ZP_S4      equ 72
ZP_FRAME   equ 80            ; 40 + 32 slots + 8 pad, + 4 pushes = 112, 16-aligned
DEF_FUNC_LOCAL builtin_zip_for_type, ZP_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - ZP_ARGS], rdi     ; save args
    mov [rbp - ZP_NARGS], rsi    ; save nargs
    mov [rbp - ZP_TYPE], rdx     ; save target class
    mov qword [rbp - ZP_STRICT], 0

    ; Check for strict= kwarg
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .zip_no_kw

    ; Parse kwargs
    mov rcx, [rax + PyTupleObject.ob_size]   ; n_kw
    mov r12, rsi
    sub r12, rcx                              ; n_pos
    mov [rbp - ZP_NPOS], r12

    ; Iterate kwarg names
    xor r9d, r9d
.zip_kw_loop:
    cmp r9, rcx
    jge .zip_kw_done

    ; Get kwarg name string ptr from tuple
    mov r10, [rax + PyTupleObject.ob_item]        ; kw names payloads
    mov r10, [r10 + r9*8]

    ; Compute value offset: (n_pos + kw_idx) * 8
    mov r11, r12
    add r11, r9
    shl r11, 3

    ; Compare with "strict"
    mov [rbp - ZP_S1], rax
    mov [rbp - ZP_S2], rcx
    mov [rbp - ZP_S3], r9
    mov [rbp - ZP_S4], r11
    lea rdi, [r10 + PyStrObject.data]
    CSTRING rsi, "strict"
    call ap_strcmp
    mov r10d, eax
    mov r11, [rbp - ZP_S4]
    mov r9, [rbp - ZP_S3]
    mov rcx, [rbp - ZP_S2]
    mov rax, [rbp - ZP_S1]
    test r10d, r10d
    jnz .zip_bad_kw

    ; Extract strict value: compare against bool_true
    mov rdi, [rbp - ZP_ARGS]
    mov r10, [rdi + r11]            ; payload
    lea r8, [rel bool_true]
    cmp r10, r8
    sete r10b
    movzx r10d, r10b
    mov [rbp - ZP_STRICT], r10

.zip_kw_next:
    inc r9
    jmp .zip_kw_loop

.zip_bad_kw:
    mov qword [gs:ThreadState.kw_names_pending], 0
    SET_EXC exc_TypeError_type, "zip() got an unexpected keyword argument"
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.zip_kw_done:
    mov qword [gs:ThreadState.kw_names_pending], 0
    jmp .zip_have_npos

.zip_no_kw:
    mov r12, [rbp - ZP_NARGS]
    mov [rbp - ZP_NPOS], r12

.zip_have_npos:
    mov r12, [rbp - ZP_NPOS]       ; r12 = n_pos (number of iterables)
    mov rbx, [rbp - ZP_ARGS]       ; rbx = args

    ; Handle zero positional args: zip() returns empty iterator
    test r12, r12
    jz .zip_zero

    ; Allocate array of iterator pointers: n_pos * 8
    lea rdi, [r12 * 8]
    call ap_malloc
    mov r13, rax             ; r13 = iterator array

    ; For each positional arg, get its iterator
    xor r14d, r14d          ; i = 0
.zip_iter_loop:
    cmp r14, r12
    jge .zip_create

    mov rax, r14
    shl rax, 3                  ; one Value per slot
    mov rdi, [rbx + rax]
    mov [rbp - ZP_S1], r13
    mov [rbp - ZP_S2], r14
    call get_iterator
    ERR_NULL .zip_iter_failed
    mov r14, [rbp - ZP_S2]
    mov r13, [rbp - ZP_S1]
    mov [r13 + r14 * 8], rax    ; store iterator

    inc r14
    jmp .zip_iter_loop

.zip_create:
    ; Allocate ZipIterObject (exact or subclass via descr_alloc)
    mov rdi, [rbp - ZP_TYPE]
    lea rsi, [rel zip_iter_type]
    mov edx, ZIP_OBJ_SIZE
    call descr_alloc

    mov [rax + IT_FIELD1], r13       ; it_iters (array ptr)
    mov [rax + IT_FIELD2], r12       ; it_count
    mov rcx, [rbp - ZP_STRICT]
    mov [rax + ZIP_STRICT], rcx      ; strict flag
    ; Exact zip_iter_type needs gc_track here; builtin_sub_alloc already
    ; tracked subclass instances.
    lea rcx, [rel zip_iter_type]
    cmp [rbp - ZP_TYPE], rcx
    jne .zip_create_tracked
    mov [rbp - ZP_S1], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - ZP_S1]
.zip_create_tracked:

    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.zip_iter_failed:
    ; An argument that is not iterable, or whose __iter__ raised.  The r14
    ; iterators already built are this frame's, and so is the array.
    mov r14, [rbp - ZP_S2]
    mov r13, [rbp - ZP_S1]
    xor ebx, ebx                ; the argument array is finished with
.zip_release:
    cmp rbx, r14
    jae .zip_released
    mov rdi, [r13 + rbx*8]
    call obj_decref
    inc rbx
    jmp .zip_release
.zip_released:
    mov rdi, r13
    call ap_free
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.zip_zero:
    ; Create a zip with 0 iterators (will immediately exhaust)
    mov rdi, [rbp - ZP_TYPE]
    lea rsi, [rel zip_iter_type]
    mov edx, ZIP_OBJ_SIZE
    call descr_alloc

    mov qword [rax + IT_FIELD1], 0   ; NULL iters array
    mov qword [rax + IT_FIELD2], 0   ; 0 iterators
    mov qword [rax + ZIP_STRICT], 0  ; not strict
    lea rcx, [rel zip_iter_type]
    cmp [rbp - ZP_TYPE], rcx
    jne .zip_zero_tracked
    mov [rbp - ZP_S1], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - ZP_S1]
.zip_zero_tracked:

    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_zip_for_type

ZN_SAVED_EXC equ 8
ZN_S1     equ 16            ; spill slots, by nesting depth
ZN_FRAME  equ 24            ; 8 + 16 slots, + 5 pushes = 64, 16-aligned

;; zip_iternext(self) -> PyObject* (tuple) or NULL
DEF_FUNC_LOCAL zip_iternext, ZN_FRAME     ; 5 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi            ; self
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - ZN_SAVED_EXC], rax ; saved exception for distinguishing StopIteration from errors
    mov r12, [rbx + IT_FIELD2]   ; it_count
    mov r13, [rbx + IT_FIELD1]   ; it_iters array

    ; Zero iterators = exhausted
    test r12, r12
    jz .zip_exhausted

    ; Create result tuple of size it_count
    mov rdi, r12
    call tuple_new
    mov r14, rax             ; r14 = result tuple

    ; For each iterator, call iternext
    xor r15d, r15d          ; i = 0
.zip_next_loop:
    cmp r15, r12
    jge .zip_done

    mov rdi, [r13 + r15 * 8]    ; iterator[i]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .zip_partial_cleanup

    ; Store the item Value in the tuple
    mov r8, [r14 + PyTupleObject.ob_item]
    mov [r8 + r15 * 8], rax

    inc r15
    jmp .zip_next_loop

.zip_done:
    mov rax, r14
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.zip_partial_cleanup:
    ; One iterator exhausted at index r15, so slots 0..r15-1 hold this round's
    ; items and the rest remain zeroed from tuple_new.  Releasing the tuple is
    ; the whole cleanup: tuple_dealloc walks those slots and DECREF_Vs each
    ; (NULL is a no-op), so do not DECREF 0..r15-1 separately.
    mov rdi, r14
    call obj_decref

    ; If the iterator raised a real exception (not StopIteration), propagate it
    ; immediately instead of turning it into a strict-mode length ValueError.
    mov rax, [rbp - ZN_SAVED_EXC]
    cmp rax, [gs:ThreadState.current_exception]
    jne .zip_exhausted

    ; Check strict flag — if set, verify all iterators exhausted
    cmp qword [rbx + ZIP_STRICT], 0
    jz .zip_exhausted

    ; r15 = index of iterator that returned NULL
    ; If r15 > 0: iterators 0..r15-1 already returned items this round,
    ;   so they are longer than iterator r15 → always error
    test r15, r15
    jnz .zip_strict_mismatch

    ; r15 == 0: first iterator exhausted. Check others for remaining items.
    mov r14d, 1
.zip_strict_check:
    cmp r14, r12
    jge .zip_exhausted       ; all exhausted — OK

    mov rdi, [r13 + r14 * 8]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jnz .zip_strict_decref_err  ; non-NULL = this one is longer
    mov rax, [rbp - ZN_SAVED_EXC]
    cmp rax, [gs:ThreadState.current_exception]
    jne .zip_exhausted

    inc r14
    jmp .zip_strict_check

.zip_strict_decref_err:
    ; DECREF the extra value we got from the longer iterator
    mov rdi, rax
    mov [rbp - ZN_S1], r14
    DECREF_V rdi, rsi
    mov r14, [rbp - ZN_S1]
    mov r15, r14                ; the index of the LONGER one
    mov r14d, 1
    jmp .zip_strict_build
.zip_strict_mismatch:
    ; r15 already holds the index of the SHORTER one.
    xor r14d, r14d

.zip_strict_build:
    ; CPython says WHICH argument and in which direction:
    ;   zip() argument 2 is shorter than argument 1
    ;   zip() argument 3 is shorter than arguments 1-2
    ; and the same two shapes for "longer".  This said "zip() has arguments
    ; with different lengths" whichever happened -- and the index and the
    ; direction are both in hand at the raise, so it was wording rather than
    ; machinery.  The plural arrives with the third argument.
    TS_LEA rdi, ts_errbuf
    extern rbt_append_cstr
    CSTRING rsi, "zip() argument "
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [r15 + 1]
    extern msg_append_i64
    call msg_append_i64
    mov rdi, rax
    test r14d, r14d
    jz .zip_msg_shorter
    CSTRING rsi, " is longer than argument"
    jmp .zip_msg_joined
.zip_msg_shorter:
    CSTRING rsi, " is shorter than argument"
.zip_msg_joined:
    call rbt_append_cstr
    mov rdi, rax
    cmp r15, 1
    je .zip_msg_one
    CSTRING rsi, "s 1-"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, r15
    call msg_append_i64
    jmp .zip_msg_done
.zip_msg_one:
    CSTRING rsi, " 1"
    call rbt_append_cstr
.zip_msg_done:

    ; Set exception without longjmp — return NULL so callers can clean up
    extern exc_from_cstr
    lea rdi, [rel exc_ValueError_type]
    TS_LEA rsi, ts_errbuf
    call exc_from_cstr
    ; rax = exception object
    mov [rbp - ZN_S1], rax
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .zip_strict_no_prev
    call obj_decref
.zip_strict_no_prev:
    mov rax, [rbp - ZN_S1]
    mov [gs:ThreadState.current_exception], rax
    ; Fall through to .zip_exhausted which returns NULL

.zip_exhausted:
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC zip_iternext

section .bss
;; Where zip(strict=True) composes its refusal.  A raise follows immediately,
;; so nothing outlives the call.
section .text

;; zip_dealloc(rdi = self) -> nothing
ZD_S1     equ 16            ; spill slots, by nesting depth
ZD_FRAME  equ 24            ; 8 + 8 slots + 8 pad, + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL zip_dealloc, ZD_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov r12, [rbx + IT_FIELD2]   ; count
    mov r13, [rbx + IT_FIELD1]   ; iters array

    ; DECREF each iterator
    test r13, r13
    jz .zip_dealloc_free

    xor ecx, ecx
.zip_dealloc_loop:
    cmp rcx, r12
    jge .zip_free_array
    mov [rbp - ZD_S1], rcx
    mov rdi, [r13 + rcx * 8]
    call obj_decref
    mov rcx, [rbp - ZD_S1]
    inc rcx
    jmp .zip_dealloc_loop

.zip_free_array:
    mov rdi, r13
    call ap_free

.zip_dealloc_free:
    mov rdi, rbx
    call gc_dealloc

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC zip_dealloc

;; ============================================================================
;; MAP
;; ============================================================================

;; builtin_map_for_type(rdi = args, rsi = nargs, rdx = cls) -> MapIterObject*
;; Fails: 0
;; nargs>=2: map(func, iterable1, ..., iterableN)
BM_TYPE   equ 8
BM_S1     equ 16            ; spill slots, by nesting depth
BM_S2     equ 24
BM_FRAME  equ 32            ; 8 + 16 slots + 8 pad, + 4 pushes = 64, 16-aligned
DEF_FUNC_LOCAL builtin_map_for_type, BM_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - BM_TYPE], rdx
    mov rbx, rdi            ; args
    mov r12, rsi            ; nargs

    ; Reject keywords unless a subclass overrides __init__.
    mov rax, rdx
    NO_KEYWORDS_TP_INIT_RET map_iter_type, "map() takes no keyword arguments", .map_fail
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .map_no_kw
    sub r12, [rax + PyTupleObject.ob_size]
    mov qword [gs:ThreadState.kw_names_pending], 0
.map_no_kw:

    cmp r12, 2
    jl .map_error

    ; INCREF func (only if refcounted)
    mov r13, [rbx]          ; r13 = func Value
    V_TEST_PTR r13, rax
    ja .map_have_func
    INCREF r13
.map_have_func:

    ; Number of iterables = nargs - 1
    lea r14, [r12 - 1]      ; r14 = iter_count

    ; Allocate array of iterator pointers: iter_count * 8
    lea rdi, [r14 * 8]
    call ap_malloc
    mov [rbp - BM_S1], rax ; save iters array ptr

    ; For each iterable arg[1..nargs-1], get its iterator
    xor ecx, ecx            ; i = 0
.map_iter_loop:
    cmp rcx, r14
    jge .map_create

    lea rax, [rcx + 1]
    shl rax, 3                  ; one Value per slot
    mov rdi, [rbx + rax]        ; args[i+1]
    mov [rbp - BM_S2], rcx
    call get_iterator
    ERR_NULL .map_iter_failed
    mov rcx, [rbp - BM_S2]
    mov rdx, [rbp - BM_S1]              ; iters array ptr
    mov [rdx + rcx * 8], rax    ; store iterator
    inc rcx
    jmp .map_iter_loop

.map_create:
    mov rbx, [rbp - BM_S1] ; rbx = iters array ptr

    ; Allocate MapIterObject (exact or subclass via descr_alloc)
    mov rdi, [rbp - BM_TYPE]
    lea rsi, [rel map_iter_type]
    mov edx, MAP_OBJ_SIZE
    call descr_alloc

    mov [rax + MAP_FUNC], r13        ; it_func
    mov [rax + MAP_ITERS], rbx       ; it_iters (array ptr)
    mov [rax + MAP_COUNT], r14       ; it_count
    lea rcx, [rel map_iter_type]
    cmp [rbp - BM_TYPE], rcx
    jne .map_tracked
    mov [rbp - BM_S1], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - BM_S1]
.map_tracked:

    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.map_iter_failed:
    ; An argument that is not iterable, or whose __iter__ raised.  The
    ; iterators built so far, the array and the function are this frame's.
    mov r12, [rbp - BM_S2] ; how many were built
    mov rbx, [rbp - BM_S1] ; the array
    xor r14d, r14d
.map_release:
    cmp r14, r12
    jae .map_released
    mov rdi, [rbx + r14*8]
    call obj_decref
    inc r14
    jmp .map_release
.map_released:
    mov rdi, rbx
    call ap_free
    DECREF_V r13, rcx           ; the function
    jmp .map_fail

.map_error:
    SET_EXC exc_TypeError_type, "map() must have at least two arguments."
.map_fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_map_for_type

;; map_iternext(self) -> rax = Value or NULL
;; Supports multiple iterables: calls func(next(it1), next(it2), ...)
;; IMPORTANT: Do not clobber r12 before calling tp_call, because func_call
;; reads r12 expecting the eval loop's current frame pointer.
MI_ARGS    equ 16     ; pointer to the Value args array on the stack
MI_ASIZE   equ 24     ; bytes reserved for it
MI_FRAME   equ 32           ; + 4 pushes = 64
DEF_FUNC_LOCAL map_iternext, MI_FRAME
    push rbx
    push r13
    push r14
    push r15

    mov rbx, rdi                     ; self
    mov r14, [rbx + MAP_COUNT]       ; iter count
    mov r15, [rbx + MAP_ITERS]       ; iters array

    ; Allocate the args array on the stack: count Values, 16-byte aligned
    lea rax, [r14*8 + 15]
    and rax, -16
    sub rsp, rax
    mov [rbp - MI_ARGS], rsp         ; save args base
    mov [rbp - MI_ASIZE], rax

    ; For each iterator, get next value
    xor r13d, r13d                   ; i = 0
.map_next_loop:
    cmp r13, r14
    jge .map_call_func

    mov rdi, [r15 + r13 * 8]        ; iterator[i]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .map_partial_cleanup

    ; Store the item Value in the args array
    mov rcx, r13
    shl rcx, 3
    mov r8, [rbp - MI_ARGS]
    mov [r8 + rcx], rax

    inc r13
    jmp .map_next_loop

.map_call_func:
    ; obj_call_n, not the tp_call slot: `map(0, [1])` read a small integer's
    ; Value as a type pointer, and a type with no tp_call called through a
    ; NULL.  CPython refuses it here, on the first next(), and names it.  A
    ; failure comes back as a NULL Value, which the arguments are released
    ; around exactly as a result is.
    mov rdi, [rbx + MAP_FUNC]       ; func, as a Value
    mov rsi, [rbp - MI_ARGS]         ; args pointer
    mov rdx, r14                     ; nargs = count
    extern obj_call_n
    call obj_call_n             ; err: the 0 falls through `jnz .map_called` below
    test rax, rax
    jnz .map_called
    call clear_stopiteration         ; func raised StopIteration: map ends
    xor eax, eax
.map_called:
    push rax                         ; save result Value
    sub rsp, 8                       ; keep stack aligned

    ; DECREF each arg
    xor r13d, r13d
.map_decref_loop:
    cmp r13, r14
    jge .map_decref_done
    mov rcx, r13
    shl rcx, 3
    mov r8, [rbp - MI_ARGS]
    mov rdi, [r8 + rcx]
    push r13
    DECREF_V rdi, rsi
    pop r13
    inc r13
    jmp .map_decref_loop

.map_decref_done:
    add rsp, 8
    pop rax                          ; restore result Value

    ; Deallocate the args array from the stack
    add rsp, [rbp - MI_ASIZE]

    pop r15
    pop r14
    pop r13
    pop rbx
    leave
    ret

.map_partial_cleanup:
    ; One iterator exhausted at index r13. DECREF items 0..r13-1
    xor ecx, ecx
.map_cleanup_loop:
    cmp rcx, r13
    jge .map_cleanup_done
    push rcx
    mov rax, rcx
    shl rax, 3
    mov r8, [rbp - MI_ARGS]
    mov rdi, [r8 + rax]
    DECREF_V rdi, rsi
    pop rcx
    inc rcx
    jmp .map_cleanup_loop

.map_cleanup_done:
    ; Deallocate the args array from the stack
    add rsp, [rbp - MI_ASIZE]

    RET_NULL
    pop r15
    pop r14
    pop r13
    pop rbx
    leave
    ret
END_FUNC map_iternext

;; map_dealloc(rdi = self) -> nothing
MD_S1     equ 16            ; spill slots, by nesting depth
MD_FRAME  equ 24            ; 8 + 8 slots + 8 pad, + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL map_dealloc, MD_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi

    ; DECREF func.  DECREF_V, not obj_decref: MAP_FUNC holds a VALUE, and
    ; map(1, [1]) stores an int immediate there -- which the constructor was
    ; careful not to INCREF and which this released as a pointer.  map_clear
    ; and map_traverse beside it already use the Value-aware forms; this one
    ; did not, and the crash was in the collector rather than in map.
    mov rdi, [rbx + MAP_FUNC]
    DECREF_V rdi, rax

    ; DECREF each iterator in array
    mov r12, [rbx + MAP_COUNT]
    mov r13, [rbx + MAP_ITERS]
    xor ecx, ecx
.map_dealloc_loop:
    cmp rcx, r12
    jge .map_free_array
    mov [rbp - MD_S1], rcx
    mov rdi, [r13 + rcx * 8]
    call obj_decref
    mov rcx, [rbp - MD_S1]
    inc rcx
    jmp .map_dealloc_loop

.map_free_array:
    mov rdi, r13
    call ap_free

    ; Free self
    mov rdi, rbx
    call gc_dealloc

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC map_dealloc

;; ============================================================================
;; FILTER
;; ============================================================================

;; builtin_filter_for_type(rdi = args, rsi = nargs, rdx = cls) -> FilterIterObject*
;; Fails: 0
;; nargs=2: filter(func_or_none, iterable)
BF_TYPE   equ 8
BF_S1     equ 16            ; spill slots, by nesting depth
BF_FRAME  equ 24            ; 8 + 8 slots + 8 pad, + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL builtin_filter_for_type, BF_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - BF_TYPE], rdx
    mov rbx, rdi            ; args
    mov r12, rsi            ; nargs

    ; Reject keywords unless a subclass overrides __init__.
    mov rax, rdx
    NO_KEYWORDS_TP_INIT_RET filter_iter_type, "filter() takes no keyword arguments", .filter_fail
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .filter_no_kw
    sub r12, [rax + PyTupleObject.ob_size]
    mov qword [gs:ThreadState.kw_names_pending], 0
.filter_no_kw:

    cmp r12, 2
    jne .filter_error

    ; Check if func is None
    mov r13, [rbx]          ; r13 = func_or_none
    LOAD_NONE rax
    cmp r13, rax
    je .filter_none_func

    ; A VALUE, not a pointer: `filter(0, xs)` is an ordinary call -- CPython
    ; refuses the 0 on the first next(), not here -- and INCREF on a small
    ; integer's Value writes through the number.
    mov rax, r13
    INCREF_V rax, rcx
    jmp .filter_get_iter

.filter_none_func:
    xor r13d, r13d          ; it_func = NULL for identity/truthiness

.filter_get_iter:
    ; Get iterator from args[1]
    mov rdi, [rbx + ARG1]
    call get_iterator
    ERR_NULL .filter_iter_failed
    mov rbx, rax             ; rbx = underlying iterator

    ; Allocate FilterIterObject (exact or subclass via descr_alloc)
    mov rdi, [rbp - BF_TYPE]
    lea rsi, [rel filter_iter_type]
    mov edx, ITER_OBJ_SIZE
    call descr_alloc

    mov [rax + IT_FIELD1], r13       ; it_func (or NULL)
    mov [rax + IT_FIELD2], rbx       ; it_iter
    lea rcx, [rel filter_iter_type]
    cmp [rbp - BF_TYPE], rcx
    jne .filter_tracked
    mov [rbp - BF_S1], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - BF_S1]
.filter_tracked:

    pop r13
    pop r12
    pop rbx
    leave
    ret

.filter_error:
    CSTRING rdi, "filter expected 2 arguments, got "
    mov rsi, r12
    xor edx, edx
    extern set_type_error_counted
    call set_type_error_counted
    jmp .filter_fail
.filter_iter_failed:
    XDECREF_V r13, rcx          ; the function, or 0 for filter(None, ...)
.filter_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_filter_for_type

;; filter_iternext(self) -> rax = Value or NULL
;; IMPORTANT: Do not clobber r12 before calling tp_call, because func_call
;; reads r12 expecting the eval loop's current frame pointer.
DEF_FUNC_LOCAL filter_iternext
    push rbx
    push r13
    push r14
    push r15

    mov rbx, rdi            ; self

.filter_loop:
    ; Get next item from underlying iterator
    mov rdi, [rbx + IT_FIELD2]       ; it_iter
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .filter_exhausted
    mov r13, rax             ; r13 = item Value (we own ref)

    ; Check if func is NULL (identity/truthiness test)
    mov r14, [rbx + IT_FIELD1]   ; it_func
    test r14, r14
    jz .filter_identity

    ; Call func(item) and test truthiness of result.  obj_call_n, not the
    ; tp_call slot: `filter(0, [1])` read a small integer's Value as a type
    ; pointer, and a type with no tp_call called through a NULL.  CPython
    ; refuses it here, on the first next(), and names it.
    sub rsp, 16             ; one Value; 16 keeps rsp aligned
    mov [rsp], r13          ; args[0] = item Value
    mov rdi, r14             ; func, as a Value
    mov rsi, rsp             ; &args[0]
    mov edx, 1
    call obj_call_n
    add rsp, 16             ; pop args
    ERR_NULL .filter_call_failed
    mov r14, rax             ; r14 = result Value

    ; Test truthiness of result
    mov rdi, r14
    call obj_is_true         ; err: tested below, once the result is released
    mov r15, rax             ; save truthiness

    ; DECREF result
    DECREF_V r14, rsi

    mov rax, r15             ; restore truthiness
    ERR_M1 .filter_call_failed  ; __bool__ raised: as the call raising
    test eax, eax
    jnz .filter_accept

    ; Not truthy: DECREF item, continue
    DECREF_V r13, rsi
    jmp .filter_loop

.filter_identity:
    ; Test truthiness of item itself
    mov rdi, r13
    call obj_is_true
    ERR_M1 .filter_call_failed
    test eax, eax
    jnz .filter_accept

    ; Not truthy: DECREF item, continue
    DECREF_V r13, rsi
    jmp .filter_loop

.filter_accept:
    mov rax, r13             ; item Value
    pop r15
    pop r14
    pop r13
    pop rbx
    leave
    ret

.filter_call_failed:
    ; The exception is recorded; release the item and hand NULL back, which
    ; is what a raising iternext looks like -- unless it is StopIteration,
    ; which ends the filter instead.
    DECREF_V r13, rsi
    call clear_stopiteration
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop rbx
    leave
    ret

.filter_exhausted:
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop rbx
    leave
    ret
END_FUNC filter_iternext

;; filter_dealloc(rdi = self) -> nothing
DEF_FUNC_LOCAL filter_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF func (if not NULL).  A Value, so a non-pointer is nobody's.
    mov rdi, [rbx + IT_FIELD1]
    test rdi, rdi
    jz .filter_dealloc_iter
    XDECREF_V rdi, rax

.filter_dealloc_iter:
    ; DECREF iterator
    mov rdi, [rbx + IT_FIELD2]
    call obj_decref

    ; Free self
    mov rdi, rbx
    call gc_dealloc

    pop rbx
    leave
    ret
END_FUNC filter_dealloc

;; ============================================================================
;; REVERSED
;; ============================================================================

;; builtin_reversed(args, nargs) -> ReversedIterObject*
;; Fails: 0
;; nargs=1: reversed(sequence)

BR_S1     equ 16            ; spill slots, by nesting depth
BR_FRAME  equ 24            ; 8 + 8 slots + 8 pad, + 3 pushes = 48, 16-aligned
DEF_FUNC builtin_reversed, BR_FRAME
    push rbx
    push r12
    push r13

    NO_KEYWORDS_RET "reversed() takes no keyword arguments", .rev_fail

    mov rbx, rdi            ; args
    mov r12, rsi            ; nargs

    cmp r12, 1
    jne .rev_error

    mov r12, [rbx]          ; r12 = sequence

    ; Only a heap pointer can be reversed
    V_TEST_PTR r12, rax
    ja .rev_type_error

    ; Check for range_obj_type — use specialized __reversed__
    mov rax, [r12 + PyObject.ob_type]
    extern range_obj_type
    lea rcx, [rel range_obj_type]
    cmp rax, rcx
    je .rev_range

    ; Check for __reversed__ dunder (heaptypes and builtins)
    ; First use dunder_lookup to see if __reversed__ exists
    mov rdi, [r12 + PyObject.ob_type]
    lea rsi, [rel .dunder_reversed_name]
    extern dunder_lookup
    call dunder_lookup
    test rax, rax               ; owned Value; 0 is the miss
    jz .rev_no_dunder      ; not found at all

    ; Found __reversed__.  Setting it to None blocks reversal.
    IS_NONE rax, rcx
    je .rev_type_error
    DECREF_V rax, rcx

.rev_call_dunder:
    ; Call __reversed__ via dunder_call_1
    mov rdi, r12
    lea rsi, [rel .dunder_reversed_name]
    call dunder_call_1
    ERR_PENDING .rev_fail       ; __reversed__ raised: its exception, not ours
    test rax, rax
    jnz .rev_dunder_ok      ; got a result
    jmp .rev_type_error     ; no such method after all

.rev_dunder_ok:
    pop r13
    pop r12
    pop rbx
    leave
    ret

section .rodata
.dunder_reversed_name: db "__reversed__", 0
section .text

.rev_range:
    ; reversed(range) — use range_obj_reversed
    mov rdi, r12
    extern range_obj_reversed
    call range_obj_reversed
    pop r13
    pop r12
    pop rbx
    leave
    ret

.rev_no_dunder:
    ; No __reversed__ — check sequence protocol (__len__ + __getitem__)
    mov rax, [r12 + PyObject.ob_type]

    ; Try sq_length from tp_as_sequence (builtins like list, tuple, str)
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .rev_try_heap_len
    mov rcx, [rcx + PySequenceMethods.sq_length]
    test rcx, rcx
    jz .rev_try_heap_len
    ; Require sq_item as well as sq_length: a heaptype with __len__ and
    ; __getitem__ gets sq_length from slot wiring without sq_item and is
    ; handled via the heaptype dunder path below.
    mov rdx, [rax + PyTypeObject.tp_as_sequence]
    mov rdx, [rdx + PySequenceMethods.sq_item]
    test rdx, rdx
    jz .rev_try_heap_len
    mov rdi, r12
    call rcx
    ERR_M1 .rev_fail
    jmp .rev_have_len

.rev_try_heap_len:
    ; Heaptype: check for __len__ and __getitem__
    mov rdx, [rax + PyTypeObject.tp_flags]
    test rdx, TYPE_FLAG_HEAPTYPE
    jz .rev_try_ob_size

    ; Check __len__ exists
    mov [rbp - BR_S1], rax ; save type
    mov rdi, rax            ; type
    extern dunder_len
    lea rsi, [rel dunder_len]
    call dunder_exists
    test eax, eax
    mov rcx, [rbp - BR_S1] ; restore type
    jz .rev_type_error      ; no __len__

    ; Check __getitem__ exists
    mov rdi, rcx            ; type
    lea rsi, [rel dunder_getitem]
    call dunder_exists
    test eax, eax
    jz .rev_type_error      ; no __getitem__

    ; Call __len__ to get length
    mov rdi, r12
    lea rsi, [rel dunder_len]
    call dunder_call_1
    ERR_PENDING .rev_fail       ; __len__ raised
    mov rdi, rax
    call int_to_i64
    jmp .rev_have_len

.rev_try_ob_size:
    ; No __reversed__, no sequence protocol: not reversible.  Reading ob_size
    ; off whatever this is made reversed(None) and reversed(True) return an
    ; empty iterator instead of raising.
    jmp .rev_type_error

.rev_have_len:
    ; rax = length
    mov r13, rax             ; r13 = length
    dec r13                  ; it_index = length - 1

    ; INCREF the sequence
    INCREF r12

    ; Allocate ReversedIterObject
    mov edi, ITER_OBJ_SIZE
    lea rsi, [rel reversed_iter_type]
    call gc_alloc

    mov [rax + IT_FIELD1], r12       ; it_seq
    mov [rax + IT_FIELD2], r13       ; it_index
    ; gc_track only after every field is set: it can trigger a
    ; collection, and the traverse would walk uninitialised words.
    mov [rbp - BR_S1], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - BR_S1]

    pop r13
    pop r12
    pop rbx
    leave
    ret

.rev_error:
    CSTRING rdi, "reversed expected 1 argument, got "
    xor edx, edx
    call set_type_error_counted
    jmp .rev_fail

.rev_type_error:
    mov rsi, r12
    CSTRING rdi, `'\x01' object is not reversible`
    call set_type_error_with_name
.rev_fail:
    RET_NULL    ; nothing is owned: the sequence is the caller's
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_reversed

;; reversed_iternext(self) -> rax = Value or NULL
RI_EXC   equ 8
RI_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL reversed_iternext, RI_FRAME
    push rbx

    mov rbx, rdi            ; self

    ; Check if index < 0
    mov rax, [rbx + IT_FIELD2]   ; it_index
    test rax, rax
    js .revi_exhausted
    ; iter_clear_one is this type's tp_clear, so the sequence can already be
    ; gone; and it is dropped at exhaustion below.  Either way a NULL here
    ; means exhausted, not something to dereference.
    cmp qword [rbx + IT_FIELD1], 0
    je .revi_done

    DUNDER_EXC_SAVE [rbp - RI_EXC]

    ; Get item at index using sq_item or __getitem__
    mov rdi, [rbx + IT_FIELD1]   ; it_seq
    mov rsi, [rbx + IT_FIELD2]   ; index
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .revi_try_getitem
    mov rcx, [rcx + PySequenceMethods.sq_item]
    test rcx, rcx
    jz .revi_try_getitem
    call rcx
    test rax, rax
    jz .revi_check_exc
    jmp .revi_got_item

.revi_try_getitem:
    ; Heaptype: call __getitem__(seq, index)
    mov rdi, [rbx + IT_FIELD1]   ; seq
    mov rsi, [rbx + IT_FIELD2]   ; index (raw i64)
    V_PACK_I64 rsi, rcx
    lea rdx, [rel dunder_getitem]
    extern dunder_call_2
    call dunder_call_2          ; err: 0, absent or raised, goes to .revi_check_exc
    test rax, rax
    jz .revi_check_exc          ; __getitem__ failed

.revi_got_item:
    ; Decrement index
    dec qword [rbx + IT_FIELD2]

    pop rbx
    leave
    ret

.revi_check_exc:
    DUNDER_RAISED [rbp - RI_EXC], .revi_raised
    jmp .revi_exhausted
.revi_raised:
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .revi_exhausted
    mov rcx, [rax + PyObject.ob_type]
    extern exc_IndexError_type
    lea rdx, [rel exc_IndexError_type]
    cmp rcx, rdx
    je .revi_clear_exc
    lea rdx, [rel exc_StopIteration_type]
    cmp rcx, rdx
    je .revi_clear_exc
    ; Non-exhaustion exception: propagate without clearing IT_FIELD1
    jmp .revi_done
.revi_clear_exc:
    push rax
    sub rsp, 8
    mov rdi, [rbp - RI_EXC]
    test rdi, rdi
    jz .revi_no_restore
    call obj_incref
.revi_no_restore:
    mov rcx, [rbp - RI_EXC]
    mov [gs:ThreadState.current_exception], rcx
    add rsp, 8
    pop rdi
    call obj_decref
.revi_exhausted:
    mov qword [rbx + IT_FIELD2], -1
    xor eax, eax
    xchg [rbx + IT_FIELD1], rax
    test rax, rax
    jz .revi_done
    mov rdi, rax
    call obj_decref
.revi_done:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC reversed_iternext

;; reversed_dealloc(rdi = self) -> nothing
DEF_FUNC_LOCAL reversed_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF the sequence (may be NULL after exhaustion or tp_clear)
    mov rdi, [rbx + IT_FIELD1]
    test rdi, rdi
    jz .revd_free
    call obj_decref
.revd_free:
    ; Free self
    mov rdi, rbx
    call gc_dealloc

    pop rbx
    leave
    ret
END_FUNC reversed_dealloc

;; ============================================================================
;; SORTED
;; ============================================================================

;; builtin_sorted(args, nargs) -> PyListObject*
;; Fails: 0
;; nargs=1: sorted(iterable) -> new sorted list
; sorted() frame layout: fixed-size args buffer for list_method_sort
; Up to 7 slots (list + 6 kwargs) = 56 bytes (-72..-24); >6 kwargs heap-allocated.
SO_ARGS       equ 8
SO_NARGS      equ 16
SO_SORT_BUF   equ 72     ; base of sort args buffer (slots at -72, -64, ..., -24)
SO_EXC        equ 80     ; the exception pending before iteration began
SO_KW         equ 88     ; consumed kw_names_pending tuple (borrowed from CALL)
SO_ALLOC_BUF  equ 96     ; heap buffer if n_kw > 6, else 0
SO_FRAME      equ 104       ; + 3 pushes = 128, 16-aligned.  It said "+ 0
                            ; pushes" and there are three below, so every call
                            ; in this body was eight bytes out -- including
                            ; list.sort, whose comparisons reach int_compare
                            ; and so GMP.
DEF_FUNC builtin_sorted, SO_FRAME
    push rbx                    ; before DUNDER_EXC_SAVE, not after: a push
    push r12                    ; that follows any other instruction is a push
    push r13                    ; lint.py's check_alignment cannot count
    DUNDER_EXC_SAVE [rbp - SO_EXC]

    mov [rbp - SO_ARGS], rdi    ; save original args
    mov [rbp - SO_NARGS], rsi   ; save original nargs
    mov qword [rbp - SO_ALLOC_BUF], 0

    ; Consume kw_names_pending immediately so iterating args[0] (e.g. map(),
    ; generators, or __iter__) cannot observe sorted()'s pending kwargs.
    ; key= and reverse= are keyword-only, so exactly one POSITIONAL argument
    ; is allowed -- the keyword values arrive in the same array and have to
    ; be discounted.  `sorted([], 1)` sorted the [] and dropped the 1.
    mov rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - SO_KW], rax
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rax, rax
    jz .sorted_npos_is_nargs
    mov rax, [rax + PyTupleObject.ob_size]
.sorted_npos_is_nargs:
    neg rax
    add rax, rsi                ; positional count
    cmp rax, 1
    jne .sorted_error

    ; Get iterator from args[0]
    mov rax, rdi
    mov rdi, [rax]              ; args[0]
    call get_iterator
    ERR_NULL .sorted_fail
    mov rbx, rax               ; rbx = iterator

    ; Create new empty list
    xor edi, edi
    call list_new
    mov r12, rax               ; r12 = new list

.sorted_loop:
    mov rdi, rbx
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .sorted_done_iter

    push rax
    sub rsp, 8
    mov rdi, r12
    mov rsi, rax
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rsp + 8]
    DECREF_V rdi, rsi
    add rsp, 16
    jmp .sorted_loop

.sorted_done_iter:
    mov rdi, rbx
    call obj_decref

    ; call_iternext answers NULL both for a clean exhaustion and for a
    ; __next__ that raised something other than StopIteration -- it clears
    ; StopIteration itself and leaves anything else pending.  list() checks;
    ; sorted() did not, so sorted(x) quietly returned a partial result while
    ; the exception waited to surface somewhere unrelated.  The comparison is
    ; against the value saved on entry, not against 0: current_exception is
    ; also the exception *being handled*, so inside an `except` block a bare
    ; test made sorted() re-raise it.
    EXC_RAISED_SINCE [rbp - SO_EXC], rax, .sorted_propagate

    ; Build args for list_method_sort
    mov rax, [rbp - SO_KW]
    test rax, rax
    jz .sorted_no_kw

    mov rcx, [rax + PyTupleObject.ob_size]  ; n_kw
    mov r13, rcx
    lea rbx, [rbp - SO_SORT_BUF]
    cmp r13, 6
    jbe .sorted_have_buf
    lea rdi, [r13 + 1]
    shl rdi, 3
    call ap_malloc
    mov rbx, rax
    mov [rbp - SO_ALLOC_BUF], rax
.sorted_have_buf:
    mov [rbx], r12            ; args[0] = list
    mov rsi, [rbp - SO_NARGS]
    sub rsi, r13              ; n_pos

    xor r9d, r9d
.sorted_kw_copy:
    cmp r9, r13
    jge .sorted_kw_copy_done
    mov rax, [rbp - SO_ARGS]
    mov r10, rsi
    add r10, r9
    shl r10, 3
    lea r8, [r9 + 1]
    shl r8, 3
    mov r11, [rax + r10]
    mov [rbx + r8], r11
    inc r9
    jmp .sorted_kw_copy
.sorted_kw_copy_done:
    mov rax, [rbp - SO_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, rbx
    lea rsi, [r13 + 1]        ; nargs = 1 + n_kw
    call list_method_sort       ; err: tested at .sorted_return
    mov rdi, [rbp - SO_ALLOC_BUF]
    test rdi, rdi
    jz .sorted_return
    mov rbx, rax
    call ap_free
    mov rax, rbx
    jmp .sorted_return

.sorted_no_kw:
    mov [rbp - SO_SORT_BUF], r12
    lea rdi, [rbp - SO_SORT_BUF]
    mov esi, 1
    call list_method_sort       ; err: tested at .sorted_return

.sorted_return:
    ; list_method_sort answers None on success and a NULL Value with the
    ; exception pending on failure -- a comparison that raised, or a key=
    ; that did.  Handing the list back regardless made sorted() answer a
    ; half-sorted list where L.sort() over the same items correctly raised,
    ; and left the exception to surface at interpreter exit.
    test rax, rax
    jz .sorted_sort_raised
    DECREF_V rax, rdx

    mov rax, r12

    pop r13
    pop r12
    pop rbx
    leave
    ret

.sorted_error:
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rsi, rax
    CSTRING rdi, "sorted expected 1 argument, got "
    xor edx, edx
    call set_type_error_counted
    jmp .sorted_fail
.sorted_propagate:              ; the iterable raised part-way
.sorted_sort_raised:
    mov rdi, r12                ; the list we built and were about to return
    call obj_decref
.sorted_fail:
    xor eax, eax                ; a NULL Value, with the exception pending
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC builtin_sorted

;; ============================================================================
;; Type call wrappers: tp_call(callable, args, nargs) -> builtin_*(args, nargs)
;; ============================================================================
DEF_FUNC_BARE enumerate_type_call
    mov rax, rdi                ; cls
    mov rdi, rsi                ; args
    mov rsi, rdx                ; nargs
    mov rdx, rax                ; cls
    jmp builtin_enumerate_for_type
END_FUNC enumerate_type_call

; range, zip, map, filter and reversed are types in CPython, not functions:
; `Sequence.register(range)` and `Iterator.register(zip)` in _collections_abc
; both fail outright if they are anything else, and `isinstance(x, range)`
; needs a type to test against.  The object types already existed; these
; wrappers are what let the name be bound to the type instead of the
; constructor function.
;; range_type_call(rdi = type, rsi = args, rdx = nargs) -> rax = PyRangeObject* or 0
DEF_FUNC_BARE range_type_call
    mov rdi, rsi
    mov rsi, rdx
    extern builtin_range
    jmp builtin_range
END_FUNC range_type_call

;; zip_type_call(rdi = type, rsi = args, rdx = nargs) -> rax = ZipIterObject* or 0
DEF_FUNC_BARE zip_type_call
    mov rax, rdi                ; cls
    mov rdi, rsi                ; args
    mov rsi, rdx                ; nargs
    mov rdx, rax                ; cls
    jmp builtin_zip_for_type
END_FUNC zip_type_call

;; map_type_call(rdi = type, rsi = args, rdx = nargs) -> rax = MapIterObject* or 0
DEF_FUNC_BARE map_type_call
    mov rax, rdi                ; cls
    mov rdi, rsi                ; args
    mov rsi, rdx                ; nargs
    mov rdx, rax                ; cls
    jmp builtin_map_for_type
END_FUNC map_type_call

;; filter_type_call(rdi = type, rsi = args, rdx = nargs) -> rax = FilterIterObject* or 0
DEF_FUNC_BARE filter_type_call
    mov rax, rdi                ; cls
    mov rdi, rsi                ; args
    mov rsi, rdx                ; nargs
    mov rdx, rax                ; cls
    jmp builtin_filter_for_type
END_FUNC filter_type_call

extern new_from_slot

;; enumerate_method_new(rdi = args, rsi = nargs) -> Value or 0
DEF_FUNC enumerate_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel enumerate_iter_type]
    call new_from_slot          ; err: 0 returned directly to caller
    leave
    ret
END_FUNC enumerate_method_new

;; zip_method_new(rdi = args, rsi = nargs) -> Value or 0
DEF_FUNC zip_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel zip_iter_type]
    call new_from_slot          ; err: 0 returned directly to caller
    leave
    ret
END_FUNC zip_method_new

;; map_method_new(rdi = args, rsi = nargs) -> Value or 0
DEF_FUNC map_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel map_iter_type]
    call new_from_slot          ; err: 0 returned directly to caller
    leave
    ret
END_FUNC map_method_new

;; filter_method_new(rdi = args, rsi = nargs) -> Value or 0
DEF_FUNC filter_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel filter_iter_type]
    call new_from_slot          ; err: 0 returned directly to caller
    leave
    ret
END_FUNC filter_method_new

;; reversed_type_call(rdi = type, rsi = args, rdx = nargs) -> rax = ReversedIterObject* or 0
DEF_FUNC_BARE reversed_type_call
    mov rdi, rsi
    mov rsi, rdx
    jmp builtin_reversed
END_FUNC reversed_type_call

;; ============================================================================
;; Sequence iterator (__getitem__ protocol)
;; Layout: +0 PyObject (24B), +24 it_obj (source), +32 it_index (i64) (40B)
;; ============================================================================

;; seq_iter_new(rdi=obj) -> seq_iter_type instance
;; obj must be INCREFed by caller (we take ownership)
global seq_iter_new
SIN_S1    equ 16            ; spill slots, by nesting depth
SIN_FRAME equ 24            ; 8 + 8 slots + 8 pad, + 1 push = 32, 16-aligned
DEF_FUNC seq_iter_new, SIN_FRAME
    push rbx
    mov rbx, rdi                   ; save obj

    ; gc_alloc, not ap_malloc: this iterator holds the object it walks, and an
    ; object holding its own iterator is a cycle only the collector can break.
    mov rdi, ITER_OBJ_SIZE
    lea rsi, [rel seq_iter_type]
    call gc_alloc
    INCREF rbx
    mov [rax + IT_FIELD1], rbx     ; it_obj
    mov qword [rax + IT_FIELD2], 0 ; it_index = 0
    mov [rbp - SIN_S1], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - SIN_S1]

    pop rbx
    leave
    ret
END_FUNC seq_iter_new

;; ============================================================================
;; The two-argument iter(): iter(callable, sentinel).
;;
;; Calls callable() repeatedly until it equals sentinel
;; (e.g. `for chunk in iter(lambda: f.read(4096), b"")`).
;;
;; Layout: +0 PyObject (24B), +24 callable (owned), +32 sentinel (owned Value) (40B)
;; ============================================================================
CI_CALL equ IT_FIELD1
CI_SENT equ IT_FIELD2

;; callable_iter_new(rdi = the callable, rsi = the sentinel Value) -> the iterator
CIN2_S1   equ 8             ; spill slots, by nesting depth
CIN2_FRAME equ 16           ; 0 + 8 slots + 8 pad, + 2 pushes = 32, 16-aligned
DEF_FUNC callable_iter_new, CIN2_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, ITER_OBJ_SIZE
    lea rsi, [rel callable_iter_type]
    call gc_alloc
    INCREF rbx
    mov [rax + CI_CALL], rbx
    mov rdi, r12
    INCREF_V rdi, rcx
    mov [rax + CI_SENT], r12
    mov [rbp - CIN2_S1], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - CIN2_S1]
    pop r12
    pop rbx
    leave
    ret
END_FUNC callable_iter_new

;; callable_iter_iternext(self) -> rax = a Value, or 0 for exhaustion
;;
;; Exhaustion is a NULL return with no exception pending, which is what every
;; other builtin iterator here does; a real error returns NULL with one set.
;; RAISE is wrong either way -- it tail-jumps into the unwinder, and a builtin
;; has no Python frame of its own for it to stop at.
CIN_SELF  equ 8
CIN_RES   equ 16
CIN_CALL  equ 24
CIN_SENT  equ 32
CIN_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL callable_iter_iternext, CIN_FRAME
    mov [rbp - CIN_SELF], rdi
    mov rdi, [rdi + CI_CALL]
    test rdi, rdi
    jz .cin_exhausted           ; already finished; stay finished

    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jz .cin_not_callable
    ; Hold a local reference on the callable across the call so re-entrant
    ; exhaustion cannot free it while it is running.
    INCREF rdi
    mov [rbp - CIN_CALL], rdi
    xor esi, esi                ; no arguments
    xor edx, edx
    call rax
    mov [rbp - CIN_RES], rax
    mov rdi, [rbp - CIN_CALL]
    call obj_decref
    mov rax, [rbp - CIN_RES]
    test rax, rax
    jz .cin_call_failed         ; the callable raised

    ; If the callable re-entrantly exhausted this iterator (gh-101892),
    ; discard its return value and report exhaustion.
    mov rcx, [rbp - CIN_SELF]
    cmp qword [rcx + CI_CALL], 0
    je .cin_reached

    ; Hold a local reference on the sentinel across == in case __eq__
    ; re-entrantly exhausts this iterator.
    mov rsi, [rcx + CI_SENT]
    INCREF_V rsi, rdx
    mov [rbp - CIN_SENT], rsi

    ; CPython compares with ==, not identity, and a comparison that itself
    ; raises propagates.
    mov rdi, rax
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 checked below
    mov [rbp - CIN_CALL], rax
    mov rdi, [rbp - CIN_SENT]
    DECREF_V rdi, rcx
    mov rax, [rbp - CIN_CALL]
    cmp eax, -1
    je .cin_cmp_failed
    test eax, eax
    jnz .cin_reached
    mov rcx, [rbp - CIN_SELF]
    cmp qword [rcx + CI_CALL], 0
    je .cin_reached

    mov rax, [rbp - CIN_RES]    ; tp_iternext hands back a Value, not a pair
    leave
    ret

.cin_call_failed:
    ; StopIteration raised by the callable permanently exhausts the iterator.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .cin_failed
    extern exc_isinstance
    lea rsi, [rel exc_StopIteration_type]
    call exc_isinstance         ; err: static exc type cannot fail
    test eax, eax
    jz .cin_failed
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .cin_clear_and_exhaust

.cin_reached:
    ; The sentinel came back (or re-entrant exhaustion occurred).  Drop the
    ; value, release the callable so a second next() cannot call it again, and
    ; report exhaustion.
    mov rdi, [rbp - CIN_RES]
    DECREF_V rdi, rsi
.cin_clear_and_exhaust:
    mov rax, [rbp - CIN_SELF]
    mov rdi, [rax + CI_CALL]
    mov qword [rax + CI_CALL], 0
    test rdi, rdi
    jz .cin_exhausted
    call obj_decref
.cin_exhausted:
    ; A builtin tp_iternext reports clean exhaustion as NULL with NOTHING
    ; pending -- setting StopIteration here made `list(it)` propagate it
    ; instead of stopping.  next() is what turns the NULL into the exception.
    xor eax, eax
    xor edx, edx
    leave
    ret

.cin_cmp_failed:
    mov rdi, [rbp - CIN_RES]
    DECREF_V rdi, rsi
.cin_failed:
    xor eax, eax
    xor edx, edx
    leave
    ret

.cin_not_callable:
    SET_EXC exc_TypeError_type, "iter(v, w): v must be callable"
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC callable_iter_iternext

;; callable_iter_reduce(rdi = args Value[], rsi = nargs)
;;   -> rax = (iter, (callable, sentinel)) or (iter, ((),))
;; Fails: 0
CIR_SELF  equ 8
CIR_ITER  equ 16
CIR_RES   equ 24
CIR_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global callable_iter_reduce
DEF_FUNC callable_iter_reduce, CIR_FRAME
    mov qword [rbp - CIR_ITER], 0
    NO_KEYWORDS_RET "__reduce__() takes no keyword arguments", .cir_fail
    cmp rsi, 1
    jne .cir_args
    mov rax, [rdi]
    mov [rbp - CIR_SELF], rax

    ; Look up builtins.iter BEFORE inspecting CI_CALL so a mutating builtins
    ; lookup that exhausts this iterator is reflected in the result.
    extern ir_iter_builtin
    call ir_iter_builtin
    test rax, rax
    jz .cir_fail
    mov [rbp - CIR_ITER], rax   ; owned Value

    mov rax, [rbp - CIR_SELF]
    cmp qword [rax + CI_CALL], 0
    je .cir_exhausted

    mov edi, 2
    call tuple_new
    test rax, rax
    jz .cir_fail
    mov rcx, [rbp - CIR_SELF]
    mov rdx, [rcx + CI_CALL]
    INCREF rdx
    mov r8, [rcx + CI_SENT]
    INCREF_V r8, r9
    mov r9, [rax + PyTupleObject.ob_item]
    mov [r9], rdx
    mov [r9 + 8], r8
    jmp .cir_wrap

.cir_exhausted:
    xor edi, edi
    call tuple_new
    test rax, rax
    jz .cir_fail
    mov rdi, rax
    extern ir_one_tuple
    call ir_one_tuple
    test rax, rax
    jz .cir_fail

.cir_wrap:
    mov rdi, [rbp - CIR_ITER]
    mov rsi, rax
    xor edx, edx
    xor ecx, ecx
    extern ir_reduce_tuple
    call ir_reduce_tuple
    mov [rbp - CIR_RES], rax
    mov rdi, [rbp - CIR_ITER]
    DECREF_V rdi, rcx
    mov rax, [rbp - CIR_RES]
    leave
    ret

.cir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
.cir_fail:
    mov rdi, [rbp - CIR_ITER]
    XDECREF_V rdi, rcx
    RET_NULL
    leave
    ret
END_FUNC callable_iter_reduce

;; callable_iter_traverse(rdi = self) -> nothing
DEF_FUNC_LOCAL callable_iter_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + CI_CALL]
    VISIT_PTR rdi
    mov rdi, [rbx + CI_SENT]
    VISIT_V rdi, rcx
    pop rbx
    leave
    ret
END_FUNC callable_iter_traverse

;; callable_iter_clear(rdi = self) -> nothing
DEF_FUNC_LOCAL callable_iter_clear, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + CI_CALL]
    mov qword [rbx + CI_CALL], 0
    test rdi, rdi
    jz .cic_sent
    call obj_decref
.cic_sent:
    mov rdi, [rbx + CI_SENT]
    mov qword [rbx + CI_SENT], 0
    XDECREF_V rdi, rcx
    pop rbx
    leave
    ret
END_FUNC callable_iter_clear

;; callable_iter_dealloc(rdi = self) -> nothing
DEF_FUNC_LOCAL callable_iter_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    call callable_iter_clear    ; drops the callable and the sentinel
    mov rdi, rbx
    call gc_dealloc             ; untracks AND frees; ap_free here too was a
                                ; double free
    pop rbx
    leave
    ret
END_FUNC callable_iter_dealloc

;; seq_iter_iternext(self) -> rax = Value or NULL
;; Calls self.it_obj.__getitem__(self.it_index); catches IndexError as exhaustion.
SI_EXC   equ 8
SI_IDX   equ 16
SI_FRAME equ 24            ; + 1 push = 32, 16-aligned

DEF_FUNC_LOCAL seq_iter_iternext, SI_FRAME
    push rbx
    mov rbx, rdi                   ; self

    ; Already exhausted (or cleared by GC)?
    cmp qword [rbx + IT_FIELD1], 0
    je .si_exhausted

    ; Check PY_SSIZE_T_MAX overflow before incrementing (matching CPython's seqiter_iternext)
    mov rsi, [rbx + IT_FIELD2]
    mov rax, 0x7FFFFFFFFFFFFFFF
    cmp rsi, rax
    je .si_overflow

    ; Snapshot first.  current_exception is also the exception BEING HANDLED,
    ; so inside an `except` block this saw one on the very first item, decided
    ; it was not an IndexError, and reported exhaustion: sorted(seq) answered
    ; [] for an object with __getitem__ and no __iter__.  And when the handled
    ; exception WAS an IndexError, the clear below threw it away.
    DUNDER_EXC_SAVE [rbp - SI_EXC]

    ; Call __getitem__(it_obj, it_index)
    mov rsi, [rbx + IT_FIELD2]
    V_PACK_I64 rsi, rcx
    mov [rbp - SI_IDX], rsi
    mov rdi, [rbx + IT_FIELD1]     ; obj
    lea rdx, [rel dunder_getitem]
    call dunder_call_2          ; err: 0, absent or raised, goes to .si_check_exc
    push rax
    sub rsp, 8
    mov rdi, [rbp - SI_IDX]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .si_check_exc               ; NULL — check for IndexError

    ; Got a value — increment index
    inc qword [rbx + IT_FIELD2]
    pop rbx
    leave
    ret
.si_overflow:
    extern exc_OverflowError_type
    SET_EXC exc_OverflowError_type, "iter index too large"
    xor eax, eax
    pop rbx
    leave
    ret

.si_check_exc:
    ; Only an exception THIS call raised counts; anything that was already
    ; pending belongs to whoever is handling it.
    DUNDER_RAISED [rbp - SI_EXC], .si_raised
    jmp .si_drop_seq
.si_raised:
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .si_drop_seq                ; no exception, clean exhaustion
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel exc_IndexError_type]
    cmp rcx, rdx
    je .si_clear_exc               ; IndexError → normal exhaustion
    lea rdx, [rel exc_StopIteration_type]
    cmp rcx, rdx
    je .si_clear_exc               ; StopIteration → normal exhaustion
    ; Other exception — leave it, do not drop IT_FIELD1, return NULL
    jmp .si_exhausted

.si_clear_exc:
    ; Put back what was being handled when this call started, with a
    ; reference of its own: installing the IndexError released the global's
    ; old one, so storing the bare pointer back would leave the global
    ; holding a reference nobody owns.
    push rax
    sub rsp, 8
    mov rdi, [rbp - SI_EXC]
    test rdi, rdi
    jz .si_no_restore
    call obj_incref
.si_no_restore:
    mov rcx, [rbp - SI_EXC]
    mov [gs:ThreadState.current_exception], rcx
    add rsp, 8
    pop rdi
    call obj_decref
.si_drop_seq:
    ; Drop the underlying sequence on exhaustion (matches CPython seqiter_iternext):
    ; subsequent next() and __setstate__ stay exhausted and pickle reduces to
    ; (iter, ((),)).
    xor eax, eax
    xchg [rbx + IT_FIELD1], rax
    test rax, rax
    jz .si_exhausted
    mov rdi, rax
    call obj_decref
.si_exhausted:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC seq_iter_iternext

;; seq_iter_dealloc(rdi = self) -> nothing
DEF_FUNC_LOCAL seq_iter_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF the source object (may be NULL after exhaustion or tp_clear)
    mov rdi, [rbx + IT_FIELD1]
    test rdi, rdi
    jz .sid_free
    call obj_decref
.sid_free:
    ; Free self
    mov rdi, rbx
    call gc_dealloc

    pop rbx
    leave
    ret
END_FUNC seq_iter_dealloc

;; ============================================================================
;; Data section - type name strings and type objects
;; ============================================================================
section .rodata

enumerate_iter_name: db "enumerate", 0
zip_iter_name:       db "zip", 0
map_iter_name:       db "map", 0
filter_iter_name:    db "filter", 0
reversed_iter_name:  db "reversed", 0
seq_iter_name:       db "iterator", 0
callable_iter_name:  db "callable_iterator", 0
list_rev_iter_name:  db "list_reverseiterator", 0

section .data
; Enumerate iterator type
align 8
global enumerate_iter_type
enumerate_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq enumerate_iter_name      ; tp_name
    dq ITER_OBJ_SIZE            ; tp_basicsize
    dq enumerate_dealloc        ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq itertools_iter_self      ; tp_iter (return self)
    dq enumerate_iternext       ; tp_iternext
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
    dq iter_traverse_one                        ; tp_traverse
    dq enumerate_clear                          ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Zip iterator type
align 8
global zip_iter_type
zip_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq zip_iter_name            ; tp_name
    dq ZIP_OBJ_SIZE             ; tp_basicsize
    dq zip_dealloc              ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq itertools_iter_self      ; tp_iter
    dq zip_iternext             ; tp_iternext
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
    dq iters_array_traverse                        ; tp_traverse
    dq iters_array_clear                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Map iterator type
align 8
global map_iter_type
map_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq map_iter_name            ; tp_name
    dq MAP_OBJ_SIZE             ; tp_basicsize
    dq map_dealloc              ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq itertools_iter_self      ; tp_iter
    dq map_iternext             ; tp_iternext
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
    dq map_traverse                        ; tp_traverse
    dq map_clear                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Filter iterator type
align 8
global filter_iter_type
filter_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq filter_iter_name         ; tp_name
    dq ITER_OBJ_SIZE            ; tp_basicsize
    dq filter_dealloc           ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq itertools_iter_self      ; tp_iter
    dq filter_iternext          ; tp_iternext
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
    dq filter_traverse                        ; tp_traverse
    dq filter_clear                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Sequence iterator type (__getitem__ protocol)
align 8
align 8
global callable_iter_type
callable_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq callable_iter_name       ; tp_name
    dq ITER_OBJ_SIZE            ; tp_basicsize
    dq callable_iter_dealloc    ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq itertools_iter_self      ; tp_iter
    dq callable_iter_iternext   ; tp_iternext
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
    dq callable_iter_traverse   ; tp_traverse
    dq callable_iter_clear      ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global seq_iter_type
seq_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq seq_iter_name            ; tp_name
    dq ITER_OBJ_SIZE            ; tp_basicsize
    dq seq_iter_dealloc         ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq itertools_iter_self      ; tp_iter
    dq seq_iter_iternext        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC                        ; tp_flags
    dq 0                        ; tp_bases
    dq iter_traverse_one                        ; tp_traverse
    dq iter_clear_one                           ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Reversed iterator type
align 8
global reversed_iter_type
reversed_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq reversed_iter_name       ; tp_name
    dq ITER_OBJ_SIZE            ; tp_basicsize
    dq reversed_dealloc         ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq itertools_iter_self      ; tp_iter
    dq reversed_iternext        ; tp_iternext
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
    dq iter_traverse_one                        ; tp_traverse
    dq iter_clear_one                           ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; List reverse iterator type (distinct from generic reversed so exhausted
; __reduce__ yields (reversed, ([],)) and type(reversed([])) matches CPython).
align 8
global list_rev_iter_type
list_rev_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq list_rev_iter_name       ; tp_name
    dq ITER_OBJ_SIZE            ; tp_basicsize
    dq reversed_dealloc         ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq itertools_iter_self      ; tp_iter
    dq reversed_iternext        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq iter_traverse_one        ; tp_traverse
    dq iter_clear_one           ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

