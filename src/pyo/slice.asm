; slice.asm - Slice type implementation
;
; PySliceObject layout (from object.inc):
;   +0  ob_ref_local (4), ob_ref_shared (4), ob_tid (4), ob_mutex (4)
;   +16 ob_type      (8 bytes)
;   +24 start        (8 bytes: Value)
;   +32 stop         (8 bytes: Value)
;   +40 step         (8 bytes: Value)
;   Total: 48 bytes

%include "macros.inc"
%include "object.inc"

extern set_exception
extern ap_malloc
extern gc_alloc
extern gc_track
extern gc_track_pooled
extern gc_dealloc
extern gc_untrack
extern ap_free
extern obj_incref
extern obj_dealloc
extern obj_decref
extern str_from_cstr
extern none_singleton
extern bool_type
extern exc_ValueError_type
extern int_type
extern type_type
extern exc_TypeError_type
extern obj_as_index_clamped_msg
extern ap_strcmp

;; ============================================================================
;; slice_new(rdi=start Value, rsi=stop Value, rdx=step Value) -> PySliceObject*
;; INCREFs all three args. Caller should pass none_singleton for missing values.
;; ============================================================================
SN_TEMPOBJ equ 8
DEF_FUNC slice_new, 8            ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi           ; start Value
    mov r12, rsi           ; stop Value
    mov r13, rdx           ; step Value

    ; Check this thread's slice pool first
    mov rdx, [gs:ThreadState.ts_self]
    mov rax, [rdx + ThreadState.ts_slice_pool_head]
    test rax, rax
    jz .alloc_fresh
    ; Pop from pool: reuse dead header word 0 as next-link
    mov rcx, [rax]
    mov [rdx + ThreadState.ts_slice_pool_head], rcx
    dec dword [rdx + ThreadState.ts_slice_pool_count]
    TRACE_FREELIST_REUSE GC_HEAD_SIZE, PySliceObject_size
    INIT_OBJ_RC rax  ; reinit refcount
    mov [rbp - SN_TEMPOBJ], rax
    INCREF_V rbx, rcx
    INCREF_V r12, rcx
    INCREF_V r13, rcx
    mov [rax + PySliceObject.start], rbx
    mov [rax + PySliceObject.stop], r12
    mov [rax + PySliceObject.step], r13
    mov rdi, rax
    call gc_track_pooled
    mov rax, [rbp - SN_TEMPOBJ]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.alloc_fresh:
    mov edi, PySliceObject_size
    lea rsi, [rel slice_type]
    call gc_alloc

    mov [rbp - SN_TEMPOBJ], rax

    INCREF_V rbx, rcx
    INCREF_V r12, rcx
    INCREF_V r13, rcx
    mov [rax + PySliceObject.start], rbx
    mov [rax + PySliceObject.stop], r12
    mov [rax + PySliceObject.step], r13

    ; Track in GC
    mov rdi, rax
    call gc_track
    mov rax, [rbp - SN_TEMPOBJ]

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC slice_new

;; ============================================================================
;; slice_dealloc(rdi = PySliceObject *self) -> void
;; ============================================================================
SLICE_POOL_MAX equ 16

DEF_FUNC slice_dealloc, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PySliceObject.start]
    DECREF_V rdi, rsi
    mov rdi, [rbx + PySliceObject.stop]
    DECREF_V rdi, rsi
    mov rdi, [rbx + PySliceObject.step]
    DECREF_V rdi, rsi

    ; obj_dealloc already untracked this GC object before calling tp_dealloc.
    ; Try to push to this thread's slice pool
    mov rdx, [gs:ThreadState.ts_self]
    cmp dword [rdx + ThreadState.ts_slice_pool_count], SLICE_POOL_MAX
    jge .free_it
    ; Push to pool: reuse dead header word 0 as next-pointer
    mov rcx, [rdx + ThreadState.ts_slice_pool_head]
    mov [rbx], rcx
    mov [rdx + ThreadState.ts_slice_pool_head], rbx
    inc dword [rdx + ThreadState.ts_slice_pool_count]
    pop rbx
    leave
    ret

.free_it:
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC slice_dealloc

;; ============================================================================
;; slice_pool_drain() -> nothing
;; Return all cached PySliceObject blocks on this thread's pool to gc_dealloc.
;; ============================================================================
global slice_pool_drain
DEF_FUNC slice_pool_drain
    push rbx
    sub rsp, 8
    mov rbx, [gs:ThreadState.ts_self]
.spd_loop:
    mov rdi, [rbx + ThreadState.ts_slice_pool_head]
    test rdi, rdi
    jz .spd_done
    mov rax, [rdi]
    mov [rbx + ThreadState.ts_slice_pool_head], rax
    call gc_dealloc
    jmp .spd_loop
.spd_done:
    mov dword [rbx + ThreadState.ts_slice_pool_count], 0
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC slice_pool_drain

;; ============================================================================
;; slice_richcompare(rdi = left Value, rsi = right Value, edx = op) -> Value
;;
;; Compares two slices lexicographically as the tuple (start, stop, step),
;; matching CPython for both equality and ordering (e.g. slice(1) < slice(2)
;; is True and slice(1,2,3) == slice(1,2,3) is True).
;;
;; A NULL Value declines, the way every other tp_richcompare here does.
;; ============================================================================
SLC_T1    equ 8
SLC_T2    equ 16
SLC_OP    equ 24
SLC_FRAME equ 40            ; + 1 push = 48, 16-aligned

DEF_FUNC slice_richcompare, SLC_FRAME
    push rbx
    mov [rbp - SLC_OP], rdx

    ; Both operands must be slices; anything else declines, so the protocol
    ; can try the other side and then report the pair.
    V_TEST_PTR rdi, rax
    ja .slc_decline
    V_TEST_PTR rsi, rax
    ja .slc_decline
    test rdi, rdi
    jz .slc_decline
    test rsi, rsi
    jz .slc_decline
    lea rcx, [rel slice_type]
    cmp [rdi + PyObject.ob_type], rcx
    jne .slc_decline
    cmp [rsi + PyObject.ob_type], rcx
    jne .slc_decline

    mov rbx, rsi
    call .slc_make_tuple            ; rdi = the left slice
    mov [rbp - SLC_T1], rax
    mov rdi, rbx
    call .slc_make_tuple
    mov [rbp - SLC_T2], rax

    mov rdi, [rbp - SLC_T1]
    mov rsi, [rbp - SLC_T2]
    mov rdx, [rbp - SLC_OP]
    extern tuple_richcompare
    call tuple_richcompare    ; err: its 0, declined or raised, is this slot's own answer
    mov rbx, rax
    mov rdi, [rbp - SLC_T1]
    call obj_decref
    mov rdi, [rbp - SLC_T2]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret

.slc_decline:
    xor eax, eax                    ; a NULL Value = NotImplemented
    pop rbx
    leave
    ret

;; .slc_make_tuple(rdi = a slice) -> rax = a new (start, stop, step) tuple
.slc_make_tuple:
    push rdi
    mov edi, 3
    extern tuple_new
    call tuple_new
    pop rdi
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rdi + PySliceObject.start]
    mov [rcx], rdx
    INCREF_V rdx, rsi
    mov rdx, [rdi + PySliceObject.stop]
    mov [rcx + 8], rdx
    INCREF_V rdx, rsi
    mov rdx, [rdi + PySliceObject.step]
    mov [rcx + 16], rdx
    INCREF_V rdx, rsi
    ret
END_FUNC slice_richcompare

;; ============================================================================
;; slice_hash(rdi = self) -> rax = the hash
;;
;; A slice has been hashable since 3.12, and hashes as its (start, stop, step)
;; tuple does -- which is also what it compares as, so equal slices hash equal.
;; ============================================================================
SH_TUP   equ 8
SH_HASH  equ 16
SH_FRAME equ 16                 ; + 0 pushes = 16, 16-aligned
DEF_FUNC slice_hash, SH_FRAME
    call slice_richcompare.slc_make_tuple
    mov [rbp - SH_TUP], rax
    mov rdi, rax
    extern obj_hash
    call obj_hash               ; err: the tuple's -1, with the exception, is the slice's
    mov [rbp - SH_HASH], rax
    mov rdi, [rbp - SH_TUP]
    call obj_decref
    mov rax, [rbp - SH_HASH]
    leave
    ret
END_FUNC slice_hash

;; ============================================================================
;; slice_repr(PySliceObject *self) -> PyStrObject*
;; ============================================================================
SR_RES   equ 8
SR_FRAME equ 8                  ; + 3 pushes = 32, 16-aligned
DEF_FUNC slice_repr, SR_FRAME
    push rbx
    push r12
    push r13

    ; CPython prints all three fields, always: slice(1) is slice(None, 1,
    ; None).  This answered the fixed string "slice(...)", so no slice ever
    ; printed its own contents.  The tuple that tp_richcompare and tp_hash
    ; already build is exactly the text wanted -- repr((None, 1, None)) is
    ; "(None, 1, None)" -- so the repr is the word and that tuple.
    call slice_richcompare.slc_make_tuple
    mov rbx, rax
    mov rdi, rbx
    extern obj_repr
    call obj_repr               ; err: 0 checked below
    test rax, rax
    jz .sr_fail
    mov r12, rax                    ; "(start, stop, step)"

    lea rdi, [rel slice_repr_str]
    call str_from_cstr
    mov r13, rax                    ; "slice"

    mov rdi, r13
    mov rsi, r12
    extern str_concat
    call str_concat           ; err: the repr of a tuple is a str

    mov [rbp - SR_RES], rax
    mov rdi, r13
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - SR_RES]

    ; obj_str hands its caller (rax, rdx), and builtin_print reads that tag to
    ; decide whether there is anything to print.  The decrefs above are calls,
    ; so the tag has to be set after them, not before.
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sr_fail:
    mov rdi, rbx
    call obj_decref
    xor eax, eax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC slice_repr

;; ============================================================================
;; pyobj_to_i64(PyObject *obj) -> int64 in rax
;; Converts SmallInt or GMP int to int64. For None, returns special sentinel.
;; Fails: -1
;; ============================================================================
DEF_FUNC_BARE pyobj_to_i64
    ; rdi = Value
    V_IS_INT rdi, rax
    jae .smallint_val
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .is_none
    V_TEST_PTR rdi, rax
    ja .not_an_index
    ; An int subclass WRAPS an int rather than being one, so unwrap first.
    extern int_unwrap
    push rbp
    mov rbp, rsp
    call int_unwrap
    pop rbp
    cmp edx, INT_KIND_I64
    je .smallint
    cmp edx, INT_KIND_GMP
    jne .not_an_index
    ; GMP int: check if it fits in i64, clamp if not
    push rbp
    mov rbp, rsp
    sub rsp, 8                   ; align rsp across __gmpz_* calls
    push rdi                     ; save obj ptr
    lea rdi, [rdi + PyIntObject.mpz]
    extern __gmpz_fits_slong_p
    call __gmpz_fits_slong_p wrt ..plt
    test eax, eax
    jz .gmp_clamp               ; doesn't fit → clamp
    pop rdi                      ; restore obj ptr
    add rsp, 8
    lea rdi, [rdi + PyIntObject.mpz]
    extern __gmpz_get_si
    call __gmpz_get_si wrt ..plt
    leave
    ret
.gmp_clamp:
    ; Value too large for i64 — clamp based on sign
    pop rdi                      ; restore obj ptr
    add rsp, 8
    lea rdi, [rdi + PyIntObject.mpz]
    extern __gmpz_cmp_si
    xor esi, esi               ; compare with 0
    call __gmpz_cmp_si wrt ..plt
    test eax, eax
    js .gmp_clamp_neg
    mov rax, 0x7ffffffffffffffe  ; positive: clamp to near-maxsize (not sentinel)
    leave
    ret
.gmp_clamp_neg:
    mov rax, 0x8000000000000001  ; negative: clamp to near-minsize
    leave
    ret
.smallint_val:
    mov rax, rdi
    V_TO_I64 rax
    ret
.smallint:
    mov rax, rdi
    ret
.is_none:
    mov rax, 0x7fffffffffffffff  ; sentinel for "not specified"
    ret
.not_an_index:
    lea rsi, [rel slice_index_msg]
    sub rsp, 8                  ; a call, so the refusal can be seen
    call obj_as_index_clamped_msg   ; err: its -1 is this function's own
    add rsp, 8
    ret
END_FUNC pyobj_to_i64

section .rodata
slice_index_msg:
    db "slice indices must be integers or None or have an __index__ method", 0
section .text

;; ============================================================================
;; slice_indices(PySliceObject *slice, int64 length)
;;   -> (start, stop, step) in rax, rdx, rcx
;; slice_indices_live(PySliceObject *slice, int64 *length)
;;   -> the same, reading the length AFTER the bounds are resolved
;; Fails: -1
;;
;; A start of -1 is an answer (a downward walk over nothing), so a failure is
;; -1 in rax AND an exception pending: a bound that is not an index, a bound
;; whose __index__ raised, or a step of zero.
;;
;; Resolves None, handles negatives, clamps to bounds -- CPython's
;; PySlice_Unpack followed by PySlice_AdjustIndices, and the order of those
;; two is the point.
;;
;; A bound may be any object with __index__, so resolving one RUNS PYTHON
;; CODE, and that code can empty the very container being sliced.  CPython
;; splits the work for exactly this reason: Unpack converts, then the caller
;; reads the length, then AdjustIndices clamps.  This function does all three,
;; so it has to convert all three bounds before it looks at the length --
;; which the `_live` entry point then loads through a pointer to the
;; container's own size field.
;;
;; The plain entry point is for the immutable sequences and for
;; slice.indices(n), where the length is a number and cannot change.
;;
;; A caller that uses the `_live` form must also RE-READ its data pointer
;; afterwards: a list that shrank may have been reallocated, leaving any
;; earlier pointer stale (cf. CPython issue #27863, e.g. `e[0:10:X()] = []`
;; where X.__index__ empties e).
;; ============================================================================
SLI_LENP  equ 8             ; the live length pointer, or 0
SLI_SNONE equ 16            ; start was None
SLI_TNONE equ 24            ; stop was None
SLI_FRAME equ 40            ; + 5 pushes = 80, 16-aligned
DEF_FUNC slice_indices, SLI_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r14, rsi                ; the length, already known
    mov qword [rbp - SLI_LENP], 0
    jmp sli_body
END_FUNC slice_indices


;; ============================================================================
;; slice_indices_live(PySliceObject *slice, int64 *length)
;;   -> (start, stop, step) in rax, rdx, rcx
;; Fails: -1
;;
;; The same body, sharing it from `sli_body`: the only difference is that the
;; length is loaded through the pointer once every bound is resolved.  See the
;; block above slice_indices for why that matters.
;; ============================================================================
global slice_indices_live
DEF_FUNC slice_indices_live, SLI_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - SLI_LENP], rsi   ; read it once the bounds are resolved
    xor r14d, r14d
sli_body:
    mov rbx, rdi                ; slice


    ; --- convert, which is where user code may run -------------------------
    ; step (default 1)
    mov rdi, [rbx + PySliceObject.step]
    IS_NONE rdi, rcx
    je .step_is_none
    call pyobj_to_i64
    ERR_M1 .sli_fail
    jmp .have_step
.step_is_none:
    mov eax, 1
.have_step:
    ; A zero step reaches `neg rcx` and then `div rcx` in every caller's
    ; slice loop: "abc"[::0] and [10,11][10:0:0] were SIGFPE.  One check
    ; here covers all six callers.
    test rax, rax
    jz .step_is_zero
    mov r15, rax                ; r15 = step

    ; start
    mov qword [rbp - SLI_SNONE], 0
    mov rdi, [rbx + PySliceObject.start]
    IS_NONE rdi, rcx
    je .start_is_none
    call pyobj_to_i64
    ERR_M1 .sli_fail
    mov r12, rax
    jmp .have_start
.start_is_none:
    mov qword [rbp - SLI_SNONE], 1
    xor r12d, r12d
.have_start:

    ; stop
    mov qword [rbp - SLI_TNONE], 0
    mov rdi, [rbx + PySliceObject.stop]
    IS_NONE rdi, rcx
    je .stop_is_none
    call pyobj_to_i64
    ERR_M1 .sli_fail
    mov r13, rax
    jmp .have_stop
.stop_is_none:
    mov qword [rbp - SLI_TNONE], 1
    xor r13d, r13d
.have_stop:

    ; --- the length, now that nothing more can run -------------------------
    mov rcx, [rbp - SLI_LENP]
    test rcx, rcx
    jz .have_length
    mov r14, [rcx]
.have_length:

    ; --- clamp -------------------------------------------------------------
    ; start: default 0 for a positive step, length - 1 for a negative one
    cmp qword [rbp - SLI_SNONE], 0
    je .start_given
    test r15, r15
    js .start_default_neg
    xor r12d, r12d
    jmp .start_done
.start_default_neg:
    mov r12, r14
    dec r12
    jmp .start_done
.start_given:
    test r12, r12
    jns .start_high
    add r12, r14                ; start += length
    test r12, r12
    jns .start_high
    ; Still below the start of the sequence.  The lower bound is 0 for a
    ; positive step and -1 for a negative one -- -1 is "one before the first
    ; index", which is where a downward walk stops.
    xor r12d, r12d
    test r15, r15
    jns .start_done
    mov r12, -1
    jmp .start_done
.start_high:
    cmp r12, r14
    jl .start_done
    ; At or past the end: length for a positive step, length - 1 for a
    ; negative one.
    mov r12, r14
    test r15, r15
    jns .start_done
    dec r12
.start_done:

    ; stop: default length for a positive step, -1 for a negative one
    cmp qword [rbp - SLI_TNONE], 0
    je .stop_given
    test r15, r15
    js .stop_default_neg
    mov r13, r14
    jmp .stop_done
.stop_default_neg:
    mov r13, -1
    jmp .stop_done
.stop_given:
    test r13, r13
    jns .stop_high
    add r13, r14
    test r13, r13
    jns .stop_high
    xor r13d, r13d
    test r15, r15
    jns .stop_done
    mov r13, -1
    jmp .stop_done
.stop_high:
    cmp r13, r14
    jl .stop_done
    mov r13, r14
    test r15, r15
    jns .stop_done
    dec r13
.stop_done:

    mov rax, r12
    mov rdx, r13
    mov rcx, r15

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.step_is_zero:
    SET_EXC exc_ValueError_type, "slice step cannot be zero"
.sli_fail:
    mov rax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC slice_indices_live

;; ============================================================================
;; slice_getattr(PySliceObject *self, PyObject *name) -> (rax, edx) fat value
;; Returns start, stop, step attributes.
;; rdi = self, rsi = name (PyStrObject*)
;; ============================================================================
DEF_FUNC slice_getattr
    push rbx
    push r12
    mov rbx, rdi               ; rbx = self (slice object)
    mov r12, rsi               ; r12 = name string

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "start"
    call ap_strcmp
    test eax, eax
    jz .sg_start

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "stop"
    call ap_strcmp
    test eax, eax
    jz .sg_stop

    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "step"
    call ap_strcmp
    test eax, eax
    jz .sg_step

    ; Unknown attribute.  Every other tp_getattr signals "not found" with a
    ; NULL return and lets the caller decide; raising here meant
    ; hasattr(slice(1,2), "indices") propagated the AttributeError instead of
    ; answering False, and getattr(s, "x", default) could not reach its
    ; default -- raise_exception never comes back.
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.sg_start:
    mov rax, [rbx + PySliceObject.start]
    INCREF_V rax, rdx
    pop r12
    pop rbx
    leave
    ret

.sg_stop:
    mov rax, [rbx + PySliceObject.stop]
    INCREF_V rax, rdx
    pop r12
    pop rbx
    leave
    ret

.sg_step:
    mov rax, [rbx + PySliceObject.step]
    INCREF_V rax, rdx
    pop r12
    pop rbx
    leave
    ret
END_FUNC slice_getattr

;; ============================================================================
;; smi_cmp_zero(rdi = int Value) -> eax = <0, 0, or >0
;; ============================================================================
DEF_FUNC_LOCAL smi_cmp_zero
    call int_unwrap
    cmp edx, INT_KIND_GMP
    je .scz_gmp
    test rdi, rdi
    js .scz_neg
    jz .scz_zero
    mov eax, 1
    leave
    ret
.scz_neg:
    mov eax, -1
    leave
    ret
.scz_zero:
    xor eax, eax
    leave
    ret
.scz_gmp:
    lea rdi, [rdi + PyIntObject.mpz]
    xor esi, esi
    call __gmpz_cmp_si wrt ..plt
    leave
    ret
END_FUNC smi_cmp_zero

;; ============================================================================
;; smi_clamp_bound(rdi = val [owned], rsi = length, rdx = lower, rcx = upper)
;;   -> rax = clamped int Value [owned]
;; Consumes rdi; borrows rsi, rdx, rcx.
;; ============================================================================
SMCB_VAL   equ 8
SMCB_LEN   equ 16
SMCB_LOW   equ 24
SMCB_HIGH  equ 32
SMCB_FRAME equ 32           ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL smi_clamp_bound, SMCB_FRAME
    mov [rbp - SMCB_VAL], rdi
    mov [rbp - SMCB_LEN], rsi
    mov [rbp - SMCB_LOW], rdx
    mov [rbp - SMCB_HIGH], rcx
    call smi_cmp_zero
    test eax, eax
    jns .smcb_nonneg
    ; val < 0: val += length; if val < lower: val = lower
    mov rdi, [rbp - SMCB_VAL]
    mov rsi, [rbp - SMCB_LEN]
    extern int_add
    call int_add
    push rax
    sub rsp, 8
    mov rdi, [rbp - SMCB_VAL]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    mov [rbp - SMCB_VAL], rax
    mov rdi, rax
    mov rsi, [rbp - SMCB_LOW]
    xor edx, edx                ; PY_LT = 0
    extern int_compare
    call int_compare
    extern bool_true
    lea rcx, [rel bool_true]
    cmp rax, rcx
    jne .smcb_done
    mov rdi, [rbp - SMCB_VAL]
    DECREF_V rdi, rcx
    mov rax, [rbp - SMCB_LOW]
    INCREF_V rax, rcx
    leave
    ret
.smcb_nonneg:
    ; val >= 0: if val > upper: val = upper
    mov rdi, [rbp - SMCB_VAL]
    mov rsi, [rbp - SMCB_HIGH]
    mov edx, 4                  ; PY_GT = 4
    call int_compare
    lea rcx, [rel bool_true]
    cmp rax, rcx
    jne .smcb_done
    mov rdi, [rbp - SMCB_VAL]
    DECREF_V rdi, rcx
    mov rax, [rbp - SMCB_HIGH]
    INCREF_V rax, rcx
    leave
    ret
.smcb_done:
    mov rax, [rbp - SMCB_VAL]
    leave
    ret
END_FUNC smi_clamp_bound

;; ============================================================================
;; smi_bound_index(rdi = slice bound Value, not None) -> rax = owned int Value
;; Fails: 0
;; Like obj_as_index_object, but uses CPython's slice-bound TypeError wording
;; when the object is neither an int nor provides __index__.
;; ============================================================================
DEF_FUNC_LOCAL smi_bound_index
    V_IS_INT rdi, rcx
    jae .sbi_ok
    V_TEST_PTR rdi, rcx
    ja .sbi_bad
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .sbi_ok
    lea rcx, [rel bool_type]
    cmp rax, rcx
    je .sbi_ok
    mov rcx, [rax + PyTypeObject.tp_as_number]
    test rcx, rcx
    jz .sbi_bad
    cmp qword [rcx + PyNumberMethods.nb_index], 0
    jz .sbi_bad
.sbi_ok:
    call obj_as_index_object    ; err: 0 propagates to caller
    leave
    ret
.sbi_bad:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel slice_index_msg]
    call set_exception
    xor eax, eax
    leave
    ret
END_FUNC smi_bound_index

;; ============================================================================
;; slice.indices(length) -> (start, stop, step)
;;
;; Supports arbitrary-precision start, stop, step, and length (CPython issue
;; #14794) using obj_as_index_object + int_add/int_sub/int_compare.
;; Fails: 0
;; ============================================================================
SMI_SELF    equ 8
SMI_LEN     equ 16
SMI_STEP    equ 24
SMI_START   equ 32
SMI_STOP    equ 40
SMI_LOWER   equ 48
SMI_UPPER   equ 56
SMI_STEPNEG equ 64
SMI_FRAME   equ 64          ; + 0 pushes = 64, 16-aligned

DEF_FUNC slice_method_indices, SMI_FRAME
    cmp rsi, 2
    jne .smi_arity
    mov rax, [rdi]
    mov [rbp - SMI_SELF], rax
    mov qword [rbp - SMI_LEN], 0
    mov qword [rbp - SMI_STEP], 0
    mov qword [rbp - SMI_START], 0
    mov qword [rbp - SMI_STOP], 0
    mov qword [rbp - SMI_LOWER], 0
    mov qword [rbp - SMI_UPPER], 0
    mov qword [rbp - SMI_STEPNEG], 0

    mov rdi, [rdi + 8]
    extern obj_as_index_object
    call obj_as_index_object
    ERR_NULL .smi_failed
    mov [rbp - SMI_LEN], rax
    mov rdi, rax
    call smi_cmp_zero
    test eax, eax
    js .smi_negative

    ; step (default 1)
    mov rcx, [rbp - SMI_SELF]
    mov rdi, [rcx + PySliceObject.step]
    IS_NONE rdi, rax
    je .smi_step_none
    call smi_bound_index
    ERR_NULL .smi_failed
    mov [rbp - SMI_STEP], rax
    jmp .smi_have_step
.smi_step_none:
    mov edi, 1
    call val_from_i64
    mov [rbp - SMI_STEP], rax
.smi_have_step:
    mov rdi, [rbp - SMI_STEP]
    call smi_cmp_zero
    test eax, eax
    jz .smi_zero_step
    js .smi_neg_step

    ; positive step: lower = 0, upper = length
    xor edi, edi
    call val_from_i64
    mov [rbp - SMI_LOWER], rax
    mov rax, [rbp - SMI_LEN]
    INCREF_V rax, rcx
    mov [rbp - SMI_UPPER], rax
    jmp .smi_do_start

.smi_neg_step:
    ; negative step: lower = -1, upper = length - 1
    mov qword [rbp - SMI_STEPNEG], 1
    mov rdi, -1
    call val_from_i64
    mov [rbp - SMI_LOWER], rax
    mov edi, 1
    call val_from_i64
    push rax
    sub rsp, 8
    mov rdi, [rbp - SMI_LEN]
    mov rsi, rax
    extern int_sub
    call int_sub
    mov [rbp - SMI_UPPER], rax
    add rsp, 8
    pop rdi
    DECREF_V rdi, rcx

.smi_do_start:
    mov rcx, [rbp - SMI_SELF]
    mov rdi, [rcx + PySliceObject.start]
    IS_NONE rdi, rax
    je .smi_start_none
    call smi_bound_index
    ERR_NULL .smi_failed
    mov rdi, rax
    mov rsi, [rbp - SMI_LEN]
    mov rdx, [rbp - SMI_LOWER]
    mov rcx, [rbp - SMI_UPPER]
    call smi_clamp_bound
    mov [rbp - SMI_START], rax
    jmp .smi_do_stop
.smi_start_none:
    mov rax, [rbp - SMI_LOWER]
    cmp qword [rbp - SMI_STEPNEG], 0
    je .smi_start_set
    mov rax, [rbp - SMI_UPPER]
.smi_start_set:
    INCREF_V rax, rcx
    mov [rbp - SMI_START], rax

.smi_do_stop:
    mov rcx, [rbp - SMI_SELF]
    mov rdi, [rcx + PySliceObject.stop]
    IS_NONE rdi, rax
    je .smi_stop_none
    call smi_bound_index
    ERR_NULL .smi_failed
    mov rdi, rax
    mov rsi, [rbp - SMI_LEN]
    mov rdx, [rbp - SMI_LOWER]
    mov rcx, [rbp - SMI_UPPER]
    call smi_clamp_bound
    mov [rbp - SMI_STOP], rax
    jmp .smi_build_tuple
.smi_stop_none:
    mov rax, [rbp - SMI_UPPER]
    cmp qword [rbp - SMI_STEPNEG], 0
    je .smi_stop_set
    mov rax, [rbp - SMI_LOWER]
.smi_stop_set:
    INCREF_V rax, rcx
    mov [rbp - SMI_STOP], rax

.smi_build_tuple:
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .smi_failed
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - SMI_START]
    mov [rcx], rdx
    mov qword [rbp - SMI_START], 0
    mov rdx, [rbp - SMI_STOP]
    mov [rcx + 8], rdx
    mov qword [rbp - SMI_STOP], 0
    mov rdx, [rbp - SMI_STEP]
    mov [rcx + 16], rdx
    mov qword [rbp - SMI_STEP], 0
    push rax
    sub rsp, 8
    mov rdi, [rbp - SMI_LEN]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SMI_LOWER]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SMI_UPPER]
    XDECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret

.smi_zero_step:
    FAIL exc_ValueError_type, "slice step cannot be zero", .smi_failed
.smi_negative:
    FAIL exc_ValueError_type, "length should not be negative", .smi_failed
.smi_arity:
    dec rsi                     ; self does not count
    lea rdi, [rel smi_arity_msg]
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
    xor eax, eax
    leave
    ret
.smi_failed:
    mov rdi, [rbp - SMI_LEN]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SMI_STEP]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SMI_START]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SMI_STOP]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SMI_LOWER]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SMI_UPPER]
    XDECREF_V rdi, rcx
    xor eax, eax
    leave
    ret

section .rodata
smi_arity_msg: db "slice.indices() takes exactly one argument (", 0
section .text
END_FUNC slice_method_indices

;; The three fields as getset descriptors, so they are on the TYPE as well as
;; on the instance.  slice_getattr answers them for an instance and is faster,
;; but `hasattr(slice, "start")` and dir(slice) go through the type's dict.
%macro DEF_SLICE_GETTER 1
DEF_FUNC slice_get_%1
    mov rax, [rdi + PySliceObject.%1]
    INCREF_V rax, rdx
    leave
    ret
END_FUNC slice_get_%1
%endmacro
DEF_SLICE_GETTER start
DEF_SLICE_GETTER stop
DEF_SLICE_GETTER step

;; ============================================================================
;; slice_type_call(self, args, nargs) -> (rax, edx)
;; slice(stop), slice(start, stop), slice(start, stop, step)
;; rdi = self (slice_type), rsi = args (8-byte Values), rdx = nargs
;; Fails: 0
;; ============================================================================
DEF_FUNC slice_type_call, 8            ; 1 push, so rsp is 16-aligned
    push rbx

    NO_KEYWORDS_RET "slice() takes no keyword arguments", .stc_done

    mov rbx, rsi               ; rbx = args ptr

    cmp rdx, 1
    je .stc_one
    cmp rdx, 2
    je .stc_two
    cmp rdx, 3
    je .stc_three
    test rdx, rdx
    jz .stc_too_few
    jmp .stc_error

.stc_one:
    ; slice(stop) → slice(None, stop, None)
    lea rdi, [rel none_singleton]  ; start = None
    mov rsi, [rbx]                 ; args[0] = stop Value
    lea rdx, [rel none_singleton]  ; step = None
    call slice_new
    jmp .stc_done

.stc_two:
    ; slice(start, stop) → slice(start, stop, None)
    mov rdi, [rbx]             ; args[0] = start Value
    mov rsi, [rbx + 8]         ; args[1] = stop Value
    lea rdx, [rel none_singleton]  ; step = None
    call slice_new
    jmp .stc_done

.stc_three:
    ; slice(start, stop, step)
    mov rdi, [rbx]             ; args[0] = start Value
    mov rsi, [rbx + 8]         ; args[1] = stop Value
    mov rdx, [rbx + 16]        ; args[2] = step Value
    call slice_new
    jmp .stc_done

.stc_done:
    pop rbx
    leave
    ret

.stc_too_few:
    xor esi, esi
    CSTRING rdi, "slice expected at least 1 argument, got "
    xor edx, edx
    call set_type_error_counted
    RET_NULL
    jmp .stc_done

.stc_error:
    mov rsi, rdx
    CSTRING rdi, "slice expected at most 3 arguments, got "
    xor edx, edx
    call set_type_error_counted
    RET_NULL
    jmp .stc_done
END_FUNC slice_type_call

;; ============================================================================
;; Data
;; ============================================================================
section .data

slice_name_str: db "slice", 0
slice_repr_str: db "slice", 0

align 8
global slice_type
slice_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type              ; ob_type
    dq slice_name_str         ; tp_name
    dq PySliceObject_size     ; tp_basicsize
    dq slice_dealloc          ; tp_dealloc
    dq slice_repr             ; tp_repr
    dq slice_repr             ; tp_str
    dq slice_hash             ; tp_hash
    dq 0                ; tp_call  (instances are not callable)
    dq slice_getattr          ; tp_getattr
    dq 0                      ; tp_setattr
    dq slice_richcompare      ; tp_richcompare
    dq 0                      ; tp_iter
    dq 0                      ; tp_iternext
    dq 0                      ; tp_init
    dq slice_type_call      ; tp_new  (constructor)
    dq 0                      ; tp_as_number
    dq 0                      ; tp_as_sequence
    dq 0                      ; tp_as_mapping
    dq 0                      ; tp_base
    dq 0                      ; tp_dict
    dq 0                      ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL  ; tp_flags -- no Py_TPFLAGS_BASETYPE
    dq 0                      ; tp_bases
    dq slice_traverse                        ; tp_traverse
    dq slice_clear_gc                        ; tp_clear
    dq 0           ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .text

;; ============================================================================
;; GC traverse and clear: kept beside the type definition since only this
;; file knows which slice fields hold owned references.
;; ============================================================================

;; ============================================================================
;; ---- slice_traverse / slice_clear ----
;; slice_traverse(rdi = PySliceObject *self, r14 = visit) -> void
;; ============================================================================
DEF_FUNC slice_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PySliceObject.start]
    VISIT_V rdi, rsi
    mov rdi, [rbx + PySliceObject.stop]
    VISIT_V rdi, rsi
    mov rdi, [rbx + PySliceObject.step]
    VISIT_V rdi, rsi

    pop rbx
    leave
    ret
END_FUNC slice_traverse

;; slice_clear_gc(rdi = PySliceObject *self) -> void
DEF_FUNC slice_clear_gc, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PySliceObject.start]
    mov qword [rbx + PySliceObject.start], 0
    DECREF_V rdi, rsi

    mov rdi, [rbx + PySliceObject.stop]
    mov qword [rbx + PySliceObject.stop], 0
    DECREF_V rdi, rsi

    mov rdi, [rbx + PySliceObject.step]
    mov qword [rbx + PySliceObject.step], 0
    DECREF_V rdi, rsi

    pop rbx
    leave
    ret
END_FUNC slice_clear_gc

extern new_from_slot

;; ============================================================================
;; slice_dunder_new(args, nargs) -> Value    -- slice.__new__
;;
;; slice keeps its constructor in tp_new and had no entry of its own in
;; tp_dict, so `slice.__new__` resolved along the MRO to object.__new__ and
;; was refused.  That is every `super().__new__(cls, ...)` in a subclass, and
;; every copy, deepcopy and pickle of one, since the reduce protocol
;; reconstructs through __new__.  The slot called is the OWNER's, so a Python
;; subclass defining __new__ does not re-enter itself.
;; ============================================================================
DEF_FUNC slice_dunder_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel slice_type]
    call new_from_slot          ; err: its 0 is this __new__'s own
    leave
    ret
END_FUNC slice_dunder_new

