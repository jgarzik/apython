; structseq.asm - tuple-with-named-fields, the shape os.stat() returns
;
; A struct sequence is a tuple whose entries also have names, plus a tail of
; fields reachable only by name.  os.stat() returns one; so do os.uname(),
; os.terminal_size(), sys.version_info and its three siblings.
;
; The instance IS a tuple -- the PyTupleObject header sits at offset 0, so
; every piece of tuple code reads it unchanged, `isinstance(st, tuple)` is
; True, unpacking works, and tuple's own methods come through the MRO from
; tuple_type.tp_dict.  bool_type does exactly this one layer down: a static
; type whose tp_basicsize is its base's, with tp_base patched at init.
;
;     +0   ob_ref_local/shared/tid/mutex (16 bytes) }
;     +16  ob_type     }  PyTupleObject, read verbatim by tuple's code
;     +24  ob_size     }  = n_in_sequence, NOT the field count
;     +32  ob_hash     }
;     +40  ob_item -> Value[n_in_sequence]
;     +48  the named-only fields, one Value each
;
; ob_item is a separate allocation rather than inline storage, which is what
; makes the tail safe: nothing tuple does can reach past the 48-byte header.
; That is the difference from str and bytes, whose subclasses need
; TP_DICT_AT_TAIL because their data IS inline.
;
; Each type carries a StructSeqDesc pointer in one extra qword just past
; PyTypeObject, so tp_getattr, tp_repr and tp_dealloc can all find their own
; descriptor from the instance's type.  Without it every type would need
; three thunks whose only job was to name a table.
;
; NOT GC-tracked, and deliberately.  A struct sequence holds numbers and
; strings; it cannot be part of a cycle, and CPython's are not tracked
; either.  So: ap_malloc, no tp_traverse, no TYPE_FLAG_HAVE_GC -- and its own
; tp_dealloc, because tuple_dealloc would hand a 40-plus-tail object to the
; tuple free pool, from which it would come back out as a plain tuple.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"


extern ap_malloc
extern ap_free
extern cstr_data_cmp
extern ap_strcmp
extern obj_decref
extern obj_repr
extern str_from_cstr_heap
extern str_concat
extern tuple_type
extern type_type
extern exc_TypeError_type
extern set_exception
extern get_iterator_opt

section .text

;; ============================================================================
;; structseq_new(rdi = the type) -> rax = a zeroed instance, or 0
;;
;; ob_size is n_in_sequence, not the field count: the tail is reachable by
;; name only, and every tuple operation must see the shorter length.
;; ============================================================================
SSN_TYPE  equ 8
SSN_DESC  equ 16
SSN_OBJ   equ 24
SSN_FRAME equ 32            ; + 0 pushes = 32

DEF_FUNC structseq_new, SSN_FRAME
    mov [rbp - SSN_TYPE], rdi
    mov rax, [rdi + STRUCTSEQ_DESC]         ; the descriptor, just past the type
    mov [rbp - SSN_DESC], rax

    mov rdi, [rdi + PyTypeObject.tp_basicsize]
    call ap_malloc
    test rax, rax
    jz .ssn_out
    mov [rbp - SSN_OBJ], rax

    INIT_OBJ_RC rax
    mov rcx, [rbp - SSN_TYPE]
    mov [rax + PyObject.ob_type], rcx
    INCREF rcx
    mov qword [rax + PyTupleObject.ob_hash], -1

    mov rdx, [rbp - SSN_DESC]
    mov rdx, [rdx + StructSeqDesc.n_in_sequence]
    mov [rax + PyTupleObject.ob_size], rdx

    ; Zero the tail before anything can look at it: the fields are filled one
    ; at a time, and a repr or a dealloc in between must see NULLs.
    mov rcx, [rbp - SSN_TYPE]
    mov rcx, [rcx + PyTypeObject.tp_basicsize]
    lea rsi, [rax + PyTupleObject_size]
    sub rcx, PyTupleObject_size
.ssn_zero_tail:
    cmp rcx, 8
    jb .ssn_items
    mov qword [rsi], 0
    add rsi, 8
    sub rcx, 8
    jmp .ssn_zero_tail

.ssn_items:
    ; ap_malloc(0) is not a thing worth relying on, so an empty sequence still
    ; gets one word.
    lea rdi, [rdx*8]
    test rdi, rdi
    jnz .ssn_items_alloc
    mov edi, 8
.ssn_items_alloc:
    push rdx
    push rdx                    ; twice, to keep rsp 16-byte aligned
    call ap_malloc
    pop rdx
    pop rdx
    test rax, rax
    jz .ssn_no_items
    mov rcx, [rbp - SSN_OBJ]
    mov [rcx + PyTupleObject.ob_item], rax
    xor ecx, ecx
.ssn_zero_items:
    cmp rcx, rdx
    jge .ssn_done
    mov qword [rax + rcx*8], 0
    inc rcx
    jmp .ssn_zero_items

.ssn_no_items:
    mov rdi, [rbp - SSN_OBJ]
    call ap_free
    xor eax, eax
    jmp .ssn_out
.ssn_done:
    mov rax, [rbp - SSN_OBJ]
.ssn_out:
    leave
    ret
END_FUNC structseq_new

;; ============================================================================
;; structseq_set(rdi = obj, esi = field index, rdx = Value) -> void
;;
;; Takes over the caller's reference, so a builder reads as one line per
;; field.  Field indices below n_in_sequence land in the tuple, the rest in
;; the tail -- one numbering across both, as the descriptor lists them.
;; ============================================================================
DEF_FUNC_BARE structseq_set
    movsxd rsi, esi
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + STRUCTSEQ_DESC]
    mov rcx, [rax + StructSeqDesc.n_in_sequence]
    cmp rsi, rcx
    jge .sss_tail
    mov rax, [rdi + PyTupleObject.ob_item]
    mov [rax + rsi*8], rdx
    ret
.sss_tail:
    sub rsi, rcx
    lea rax, [rdi + PyTupleObject_size]
    mov [rax + rsi*8], rdx
    ret
END_FUNC structseq_set

;; ============================================================================
;; structseq_getattr(rdi = self, rsi = name str) -> rax = Value, or NULL
;;
;; NULL for an unknown name rather than a raise, so op_load_attr falls through
;; to the MRO's tp_dicts and tuple's index(), count() and __len__ still work.
;; That is the contract slice_getattr states and every other tp_getattr keeps.
;; ============================================================================
SSG_SELF  equ 8
SSG_NAME  equ 16
SSG_DESC  equ 24
SSG_FRAME equ 40            ; + 1 push = 48, 16-byte aligned

DEF_FUNC structseq_getattr, SSG_FRAME
    push rbx
    mov [rbp - SSG_SELF], rdi
    mov [rbp - SSG_NAME], rsi
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + STRUCTSEQ_DESC]
    mov [rbp - SSG_DESC], rax
    xor ebx, ebx

.ssg_loop:
    mov rax, [rbp - SSG_DESC]
    cmp rbx, [rax + StructSeqDesc.n_fields]
    jge .ssg_missing
    mov rax, [rax + StructSeqDesc.fields]
    mov rcx, rbx
    shl rcx, 4                              ; StructSeqField_size
    mov rdi, [rax + rcx + StructSeqField.name]
    mov rsi, [rbp - SSG_NAME]
    lea rsi, [rsi + PyStrObject.data]
    call cstr_data_cmp
    test eax, eax
    jz .ssg_found
    inc rbx
    jmp .ssg_loop

.ssg_found:
    ; The field's own index, which is not the loop index: a descriptor may
    ; list its fields in any order.
    mov rax, [rbp - SSG_DESC]
    mov rcx, [rax + StructSeqDesc.fields]
    mov rdx, rbx
    shl rdx, 4
    mov rdx, [rcx + rdx + StructSeqField.index]
    mov rcx, [rax + StructSeqDesc.n_in_sequence]
    mov rdi, [rbp - SSG_SELF]
    cmp rdx, rcx
    jge .ssg_tail
    mov rax, [rdi + PyTupleObject.ob_item]
    mov rax, [rax + rdx*8]
    jmp .ssg_out
.ssg_tail:
    sub rdx, rcx
    lea rax, [rdi + PyTupleObject_size]
    mov rax, [rax + rdx*8]
    ; A named-only field the constructor never filled holds a zero Value, and
    ; zero is also what .ssg_missing answers for "no such attribute" -- so the
    ; field read as absent rather than unset.  The name IS on the descriptor;
    ; CPython answers None for one that was not supplied.
    test rax, rax
    jnz .ssg_out
    LOAD_NONE rax
.ssg_out:
    INCREF_V rax, rcx
    pop rbx
    leave
    ret

.ssg_missing:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC structseq_getattr

;; ============================================================================
;; structseq_repr(rdi = self) -> rax = str
;;
;; "os.stat_result(st_mode=33188, st_ino=..., ...)" -- the type's full dotted
;; tp_name, then the SEQUENCE fields only.  CPython's shows no more than
;; those, however many named-only ones follow.
;;
;; Built by repeated concatenation, which is quadratic in the field count and
;; entirely fine at twenty of them.
;; ============================================================================
SSR_SELF  equ 8
SSR_DESC  equ 16
SSR_ACC   equ 24
SSR_TMP   equ 32
SSR_FRAME equ 40            ; + 1 push = 48

DEF_FUNC structseq_repr, SSR_FRAME
    push rbx
    mov [rbp - SSR_SELF], rdi
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + STRUCTSEQ_DESC]
    mov [rbp - SSR_DESC], rax

    mov rdi, [rbp - SSR_SELF]
    mov rdi, [rdi + PyObject.ob_type]
    mov rdi, [rdi + PyTypeObject.tp_name]
    call str_from_cstr_heap
    mov [rbp - SSR_ACC], rax
    mov rdi, rax
    CSTRING rsi, "("
    call ssr_append_cstr
    mov [rbp - SSR_ACC], rax

    xor ebx, ebx
.ssr_loop:
    mov rax, [rbp - SSR_DESC]
    cmp rbx, [rax + StructSeqDesc.n_in_sequence]
    jge .ssr_close
    test rbx, rbx
    jz .ssr_name
    mov rdi, [rbp - SSR_ACC]
    CSTRING rsi, ", "
    call ssr_append_cstr
    mov [rbp - SSR_ACC], rax
.ssr_name:
    ; The field whose index is rbx, which the loop finds rather than assumes.
    mov rax, [rbp - SSR_DESC]
    mov rcx, [rax + StructSeqDesc.fields]
    xor edx, edx
.ssr_find:
    cmp rdx, [rax + StructSeqDesc.n_fields]
    jge .ssr_close              ; a descriptor missing a sequence index
    mov rsi, rdx
    shl rsi, 4
    cmp qword [rcx + rsi + StructSeqField.index], rbx
    je .ssr_have_field
    inc rdx
    jmp .ssr_find
.ssr_have_field:
    mov rsi, [rcx + rsi + StructSeqField.name]
    mov rdi, [rbp - SSR_ACC]
    call ssr_append_cstr
    mov [rbp - SSR_ACC], rax
    mov rdi, rax
    CSTRING rsi, "="
    call ssr_append_cstr
    mov [rbp - SSR_ACC], rax

    mov rdi, [rbp - SSR_SELF]
    mov rdi, [rdi + PyTupleObject.ob_item]
    mov rdi, [rdi + rbx*8]
    call obj_repr               ; err: 0 checked below
    ERR_NULL .ssr_fail
    mov rsi, rax
    mov rdi, [rbp - SSR_ACC]
    call ssr_append_obj         ; takes over the reference obj_repr returned
    mov [rbp - SSR_ACC], rax
    inc rbx
    jmp .ssr_loop

.ssr_close:
    mov rdi, [rbp - SSR_ACC]
    CSTRING rsi, ")"
    call ssr_append_cstr
    mov [rbp - SSR_ACC], rax
    pop rbx
    leave
    ret

.ssr_fail:
    mov rdi, [rbp - SSR_ACC]
    call obj_decref
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC structseq_repr

;; ssr_append_cstr(rdi = accumulator str, rsi = C string) -> rax = the new one
;; ssr_append_obj (rdi = accumulator str, rsi = a str) -> rax = the new one
;;
;; Both release the accumulator they were given and the piece appended, so a
;; caller keeps exactly one reference and the loop is one line per piece.
;; The accumulator is an argument rather than a frame slot the helper reaches
;; into: DEF_FUNC_LOCAL builds a frame of its own, so `[rbp - SSR_ACC]` inside
;; one of these read the helper's frame, not structseq_repr's.
DEF_FUNC_LOCAL ssr_append_cstr
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    call str_concat           ; err: both strs were built from C strings just above
    push rax
    push rax
    mov rdi, rbx
    call obj_decref             ; previous accumulator
    mov rdi, r12
    call obj_decref             ; the piece
    pop rax
    pop rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC ssr_append_cstr

;; ssr_append_obj(rdi = accum str, rsi = piece str) -> rax = new str (consumes both)
DEF_FUNC_LOCAL ssr_append_obj
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    call str_concat             ; rdi is the accumulator already -- err: obj_repr answered, and it answers a str
    push rax
    push rax
    mov rdi, rbx
    call obj_decref             ; previous accumulator
    mov rdi, r12
    call obj_decref             ; the piece
    pop rax
    pop rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC ssr_append_obj

;; ============================================================================
;; structseq_dealloc(rdi = self) -> void
;;
;; Its own, not tuple's: tuple_dealloc returns a small tuple to the free pool
;; by ob_size, and a struct sequence with three visible fields would come back
;; out of it as a plain three-tuple -- with a tail nothing knew was there.
;; ============================================================================
SSD_SELF  equ 8
SSD_N     equ 16
SSD_FRAME equ 16            ; + 2 pushes = 32

DEF_FUNC structseq_dealloc, SSD_FRAME
    push rbx
    push r12
    mov [rbp - SSD_SELF], rdi

    ; The visible entries, then their array.
    mov r12, [rdi + PyTupleObject.ob_size]
    mov rbx, [rdi + PyTupleObject.ob_item]
    test rbx, rbx
    jz .ssd_tail
    xor ecx, ecx
.ssd_items:
    cmp rcx, r12
    jge .ssd_free_items
    push rcx
    push rcx
    mov rdi, [rbx + rcx*8]
    DECREF_V rdi, rsi
    pop rcx
    pop rcx
    inc rcx
    jmp .ssd_items
.ssd_free_items:
    mov rdi, rbx
    call ap_free

.ssd_tail:
    ; The named-only fields, which the tuple length says nothing about.
    mov rdi, [rbp - SSD_SELF]
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_basicsize]
    sub rcx, PyTupleObject_size
    shr rcx, 3                  ; how many tail slots
    lea rbx, [rdi + PyTupleObject_size]
    xor r12d, r12d
.ssd_tail_loop:
    cmp r12, rcx
    jge .ssd_type
    push rcx
    push rcx
    mov rdi, [rbx + r12*8]
    DECREF_V rdi, rsi
    pop rcx
    pop rcx
    inc r12
    jmp .ssd_tail_loop

.ssd_type:
    mov rdi, [rbp - SSD_SELF]
    mov rdi, [rdi + PyObject.ob_type]
    call obj_decref             ; the instance held one, as every instance does
    mov rdi, [rbp - SSD_SELF]
    call ap_free
    pop r12
    pop rbx
    leave
    ret
END_FUNC structseq_dealloc

;; ============================================================================
;; structseq_init_type(rdi = the type)
;;
;; The two slots a static type cannot spell out for itself: tp_base, and the
;; tp_iter that init_iter_types patches into tuple_type at startup.  Slot
;; reads do not walk the MRO, so `for x in st` needs the pointer copied here
;; rather than inherited.  bool_init does the first of these for the same
;; reason.  Must run after init_iter_types.
;; ============================================================================
;; ============================================================================
;; structseq_type_new(rdi = the type, rsi = args, rdx = nargs) -> the instance
;;
;; `os.terminal_size((80, 24))` and every other struct sequence's constructor.
;; Without one, type_call walked to the base and used TUPLE's, which gc_allocs
;; -- and structseq_dealloc ap_frees, sixteen bytes off the block it was given
;; and never untracked.  A built-and-dropped terminal_size aborted the process
;; with "double free or corruption"; shutil.get_terminal_size() makes exactly
;; that call.
;; Fails: 0
;; ============================================================================
SSC_TYPE  equ 8
SSC_OBJ   equ 16
SSC_ITER  equ 24
SSC_I     equ 32
SSC_N     equ 40
SSC_EXC   equ 48            ; current_exception on entry, to tell a raising
                            ; __next__ from a clean exhaustion
SSC_MAX   equ 56            ; n_fields: the tail is constructible too
SSC_DICT  equ 64            ; optional 2nd arg: dict of tail fields, or 0
SSC_DESC  equ 72            ; StructSeqDesc*
SSC_FRAME equ 80            ; + 0 pushes = 80, 16-aligned

DEF_FUNC_LOCAL structseq_type_new, SSC_FRAME
    mov [rbp - SSC_TYPE], rdi
    mov qword [rbp - SSC_DICT], 0
    test rdx, rdx
    jz .ssc_argerr
    cmp rdx, 2
    jg .ssc_argerr
    cmp rdx, 2
    jne .ssc_no_dict
    mov rax, [rsi + ARG1]
    V_TEST_PTR rax, rcx
    ja .ssc_bad_dict
    extern dict_type
    extern type_is_subtype
    push rdi
    push rsi
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel dict_type]
    call type_is_subtype
    pop rsi
    pop rdi
    test eax, eax
    jz .ssc_bad_dict
    mov rax, [rsi + 8]
    mov [rbp - SSC_DICT], rax
.ssc_no_dict:
    ; TWO limits, not one.  n_in_sequence is the tuple's length and the
    ; MINIMUM; n_fields counts the named-only tail as well and is the
    ; maximum.  CPython accepts anything between them and leaves the rest
    ; None -- `time.struct_time(tt[:time._STRUCT_TM_ITEMS])` is the last line
    ; of _strptime.py and hands over all eleven -- and demanding exactly nine
    ; was every strptime call in the stdlib.
    mov rax, [rdi + STRUCTSEQ_DESC]
    mov [rbp - SSC_DESC], rax
    mov rcx, [rax + StructSeqDesc.n_fields]
    mov rax, [rax + StructSeqDesc.n_in_sequence]
    mov [rbp - SSC_N], rax
    mov [rbp - SSC_MAX], rcx

    ; The sequence is walked with the ordinary iterator protocol, so a list, a
    ; tuple and a generator all work -- as they do in CPython.
    mov rdi, [rsi]
    call get_iterator_opt       ; a Value; passing only the payload left the
    ERR_PENDING .ssc_fail
                                ; tag register holding whatever was in it
    test rax, rax
    jz .ssc_not_sequence
    mov [rbp - SSC_ITER], rax

    mov rdi, [rbp - SSC_TYPE]
    call structseq_new
    test rax, rax
    jz .ssc_fail_iter
    mov [rbp - SSC_OBJ], rax

    mov qword [rbp - SSC_I], 0
    DUNDER_EXC_SAVE [rbp - SSC_EXC]
.ssc_loop:
    mov rdi, [rbp - SSC_ITER]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz .ssc_bad_len
    call rax
    test rax, rax
    jz .ssc_iter_end            ; NULL: the sequence ended, or __next__ raised

    mov rcx, [rbp - SSC_I]
    cmp rcx, [rbp - SSC_MAX]
    jge .ssc_too_long_item
    mov rdx, rax
    mov rdi, [rbp - SSC_OBJ]
    mov esi, ecx
    call structseq_set          ; takes over the reference tp_iternext gave
    inc qword [rbp - SSC_I]
    jmp .ssc_loop

.ssc_iter_end:
    ; tp_iternext answers NULL for a clean exhaustion AND for a __next__ that
    ; raised.  Treating both as exhaustion built the object anyway and left
    ; the exception pending for whatever ran next -- or, when the count was
    ; short, replaced it with a length error.
    EXC_RAISED_SINCE [rbp - SSC_EXC], rax, .ssc_propagate

.ssc_exhausted:
    ; Short of the minimum is an error; short of the maximum is not.  A tail
    ; field nobody supplied stays the zero structseq_new left there, and
    ; structseq_getattr already answers None for one.
    mov rcx, [rbp - SSC_I]
    cmp rcx, [rbp - SSC_N]
    jl .ssc_too_short
    mov rdi, [rbp - SSC_ITER]
    call obj_decref

    ; If optional dict 2nd arg was provided, fill any unset tail fields from it.
    cmp qword [rbp - SSC_DICT], 0
    je .ssc_ret_ok
    push rbx
    push r12
    xor ebx, ebx
.ssc_dict_loop:
    mov r12, [rbp - SSC_DESC]
    cmp rbx, [r12 + StructSeqDesc.n_fields]
    jge .ssc_dict_done
    mov rcx, [r12 + StructSeqDesc.fields]
    mov rax, rbx
    shl rax, 4
    mov rdx, [rcx + rax + StructSeqField.index]
    cmp rdx, [rbp - SSC_I]              ; don't overwrite fields already set by seq
    jl .ssc_dict_next
    push rdx
    sub rsp, 8
    mov rdi, [rcx + rax + StructSeqField.name]
    call str_from_cstr_heap
    mov r12, rax                        ; key str (owned)
    mov rdi, [rbp - SSC_DICT]
    mov rsi, r12
    extern dict_get
    call dict_get                       ; err: str key lookup in dict
    mov rcx, rax                        ; val Value (owned) or 0
    push rcx
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rdx                             ; val Value (owned) or 0
    add rsp, 8
    pop rsi                             ; field index
    test rdx, rdx
    jz .ssc_dict_next
    mov rdi, [rbp - SSC_OBJ]
    call structseq_set                  ; takes over owned val ref
.ssc_dict_next:
    inc rbx
    jmp .ssc_dict_loop
.ssc_dict_done:
    pop r12
    pop rbx

.ssc_ret_ok:
    mov rax, [rbp - SSC_OBJ]
    leave
    ret

.ssc_too_long_item:
    ; The item that tripped the limit is owned and goes no further.
    mov rdi, rax
    DECREF_V rdi, rcx
.ssc_too_long:
    ; Keep counting, so the message can say how many were actually there --
    ; which is the half of it that tells the caller what to change.  A bound
    ; keeps an endless iterator from spinning here for ever.
    inc qword [rbp - SSC_I]
    mov rax, [rbp - SSC_I]
    cmp rax, [rbp - SSC_MAX]
    ja .ssc_bad_len             ; one over is enough to report
.ssc_drain:
    mov rdi, [rbp - SSC_ITER]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz .ssc_bad_len
    call rax
    ERR_PENDING .ssc_propagate
    test rax, rax
    jz .ssc_bad_len
    mov rdi, rax
    DECREF_V rdi, rcx
    inc qword [rbp - SSC_I]
    jmp .ssc_drain

.ssc_bad_len:
    ; Too many.  The bound to name is n_fields, and the wording is "at most"
    ; -- unless the two counts are equal, in which case there is no range to
    ; describe and CPython says "a": os.terminal_size takes a 2-sequence and
    ; nothing else.  Pick the word BEFORE overwriting the count with it.
    mov rax, [rbp - SSC_MAX]
    lea rcx, [rel ssq_takes_atmost]
    cmp rax, [rbp - SSC_N]
    jne .ssc_bad_len_word
    lea rcx, [rel ssq_takes]
.ssc_bad_len_word:
    mov [rbp - SSC_N], rax
    jmp .ssc_len_error
.ssc_too_short:
    ; Too few, and the minimum is already in SSC_N.
    mov rax, [rbp - SSC_MAX]
    lea rcx, [rel ssq_takes_atleast]
    cmp rax, [rbp - SSC_N]
    jne .ssc_len_error
    lea rcx, [rel ssq_takes]
.ssc_len_error:
    push rcx                    ; across the two decrefs below
    push rcx                    ; twice, to keep rsp 16-byte aligned
    mov rdi, [rbp - SSC_OBJ]
    call obj_decref
    mov rdi, [rbp - SSC_ITER]
    call obj_decref
    pop rcx
    pop rcx
    mov rdi, [rbp - SSC_TYPE]
    mov rsi, [rbp - SSC_N]
    mov rdx, [rbp - SSC_I]
    call structseq_set_length
    jmp .ssc_fail
.ssc_propagate:
    mov rdi, [rbp - SSC_OBJ]
    call obj_decref
    mov rdi, [rbp - SSC_ITER]
    call obj_decref
    xor eax, eax
    xor edx, edx
    leave
    ret

.ssc_fail_iter:
    mov rdi, [rbp - SSC_ITER]
    call obj_decref
.ssc_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.ssc_not_sequence:
    FAIL exc_TypeError_type, "constructor requires a sequence", .ssc_fail
.ssc_bad_dict:
    FAIL exc_TypeError_type, "constructor takes a dict as second argument", .ssc_fail
.ssc_argerr:
    test rdx, rdx
    jz .ssc_missing
    CSTRING rdi, "structseq() takes at most 2 arguments ("
    mov rsi, rdx
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
    jmp .ssc_fail
.ssc_missing:
    FAIL exc_TypeError_type, "structseq() missing required argument 'sequence' (pos 1)", .ssc_fail
END_FUNC structseq_type_new

;; structseq_set_length(rdi = type, rsi = wanted, rdx = given,
;;                      rcx = the connective, one of the three ssq_takes_*)
;;   -> rax = 0, always, with the TypeError pending
;; "os.terminal_size() takes a 2-sequence (3-sequence given)", or the "at
;; least" / "at most" wording where the field count and the sequence length
;; differ.
DEF_FUNC_LOCAL structseq_set_length
    push rbx
    push r12
    push r13
    push r13                    ; twice, to keep rsp 16-byte aligned
    mov rbx, rsi
    mov r12, rdx
    mov r13, rcx
    mov rsi, [rdi + PyTypeObject.tp_name]
    TS_LEA rdi, ts_errbuf
    mov edx, 60
    call ssq_copy
    mov rdi, rax
    mov rsi, r13
    mov edx, 32
    call ssq_copy
    mov rdi, rax
    mov rsi, rbx
    call ssq_append_i64
    mov rdi, rax
    lea rsi, [rel ssq_seq_open]
    mov edx, 20
    call ssq_copy
    mov rdi, rax
    mov rsi, r12
    call ssq_append_i64
    mov rdi, rax
    lea rsi, [rel ssq_seq_close]
    mov edx, 20
    call ssq_copy
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    pop r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC structseq_set_length

;; ssq_copy(rdi = dest, rsi = src, rdx = max) -> rax = pointer to NUL
DEF_FUNC_LOCAL ssq_copy         ; (rdi = dest, rsi = src, rdx = max) -> the NUL
    xor ecx, ecx
.sqc_loop:
    cmp rcx, rdx
    jge .sqc_done
    mov al, [rsi + rcx]
    test al, al
    jz .sqc_done
    mov [rdi + rcx], al
    inc rcx
    jmp .sqc_loop
.sqc_done:
    lea rax, [rdi + rcx]
    mov byte [rax], 0
    leave
    ret
END_FUNC ssq_copy

;; ssq_append_i64(rdi = dest, rsi = value) -> rax = pointer to NUL
DEF_FUNC_LOCAL ssq_append_i64   ; (rdi = dest, rsi = value) -> the NUL
    mov rax, rsi
    TS_LEA r8, ts_numbuf
    add r8, 24
    mov byte [r8], 0
    mov r9d, 10
.sqa_loop:
    xor edx, edx
    div r9
    dec r8
    add dl, '0'
    mov [r8], dl
    test rax, rax
    jnz .sqa_loop
.sqa_copy:
    mov al, [r8]
    mov [rdi], al
    test al, al
    jz .sqa_done
    inc r8
    inc rdi
    jmp .sqa_copy
.sqa_done:
    mov rax, rdi
    leave
    ret
END_FUNC ssq_append_i64

;; structseq_init_type(rdi = PyTypeObject *type) -> void
;; ============================================================================
;; structseq_reduce(rdi = Value *args, rsi = nargs) -> rax = Value (owned)
;; __reduce__ for all structseq types: returns
;;   (type(self), (plain_tuple_of_sequence_items, dict_of_tail_fields))
;; so copy.copy, copy.deepcopy, and pickle round-trip struct_time, stat_result,
;; etc. faithfully (matching CPython's structseq_reduce).
;; Fails: 0
;; ============================================================================
SSRED_SELF  equ 8
SSRED_DESC  equ 16
SSRED_SEQ   equ 24
SSRED_DICT  equ 32
SSRED_PAIR  equ 40
SSRED_FRAME equ 48            ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL structseq_reduce, SSRED_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .ssr_arity
    mov rbx, [rdi]
    mov [rbp - SSRED_SELF], rbx
    mov rax, [rbx + PyObject.ob_type]
    mov rax, [rax + STRUCTSEQ_DESC]
    mov [rbp - SSRED_DESC], rax

    ; 1. Plain tuple of the n_in_sequence items
    mov rdi, [rax + StructSeqDesc.n_in_sequence]
    extern tuple_new
    call tuple_new
    mov [rbp - SSRED_SEQ], rax
    mov r12, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - SSRED_DESC]
    mov rcx, [rcx + StructSeqDesc.n_in_sequence]
    mov r8, [rbx + PyTupleObject.ob_item]
    xor edx, edx
.ssr_seq_loop:
    cmp rdx, rcx
    jge .ssr_dict
    mov rax, [r8 + rdx*8]
    test rax, rax
    jnz .ssr_seq_have
    LOAD_NONE rax
.ssr_seq_have:
    INCREF_V rax, r9
    mov [r12 + rdx*8], rax
    inc rdx
    jmp .ssr_seq_loop

.ssr_dict:
    ; 2. Dict of named tail fields (index >= n_in_sequence)
    extern dict_new
    call dict_new
    mov [rbp - SSRED_DICT], rax
    xor r12d, r12d
.ssr_tail_loop:
    mov rax, [rbp - SSRED_DESC]
    cmp r12, [rax + StructSeqDesc.n_fields]
    jge .ssr_build_ret
    mov rcx, [rax + StructSeqDesc.fields]
    mov rdx, r12
    shl rdx, 4
    mov r8, [rcx + rdx + StructSeqField.index]
    mov r9, [rax + StructSeqDesc.n_in_sequence]
    cmp r8, r9
    jl .ssr_tail_next
    ; Load value from tail slot (index - n_in_sequence)
    sub r8, r9
    mov rbx, [rbp - SSRED_SELF]
    mov rax, [rbx + PyTupleObject_size + r8*8]
    test rax, rax
    jnz .ssr_tail_val
    LOAD_NONE rax
.ssr_tail_val:
    push rax
    sub rsp, 8
    mov rdi, [rcx + rdx + StructSeqField.name]
    call str_from_cstr_heap
    mov rbx, rax                        ; key str (owned)
    add rsp, 8
    pop rdx                             ; val Value (borrowed; dict_set_str INCREFs)
    mov rdi, [rbp - SSRED_DICT]
    mov rsi, rbx
    extern dict_set_str
    call dict_set_str
    mov rdi, rbx
    call obj_decref
.ssr_tail_next:
    inc r12
    jmp .ssr_tail_loop

.ssr_build_ret:
    ; Build inner pair (seq_tuple, tail_dict)
    mov edi, 2
    call tuple_new
    mov [rbp - SSRED_PAIR], rax
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - SSRED_SEQ]
    mov [rcx], rdx                      ; transfer ownership
    mov rdx, [rbp - SSRED_DICT]
    mov [rcx + 8], rdx                  ; transfer ownership

    ; Build outer pair (type(self), (seq_tuple, tail_dict))
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rbx, [rbp - SSRED_SELF]
    mov rdx, [rbx + PyObject.ob_type]
    INCREF rdx
    mov [rcx], rdx
    mov rdx, [rbp - SSRED_PAIR]
    mov [rcx + 8], rdx                  ; transfer ownership
    pop r12
    pop rbx
    leave
    ret

.ssr_arity:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    pop r12
    pop rbx
    leave
    ret
END_FUNC structseq_reduce

;; structseq_disallow_new(rdi = PyTypeObject *cls, ...) -> 0 (TypeError)
DEF_FUNC_LOCAL structseq_disallow_new
    mov rsi, rdi
    CSTRING rdi, `cannot create '\x01' instances`
    extern set_type_error_with_typename
    call set_type_error_with_typename
    xor eax, eax
    leave
    ret
END_FUNC structseq_disallow_new

;; ============================================================================
;; structseq_init_type(rdi = PyTypeObject *type) -> void
;; ============================================================================
SSI_TYPE   equ 8
SSI_DESC   equ 16
SSI_DICT   equ 24
SSI_NAMED  equ 32
SSI_TUP    equ 40
SSI_I      equ 48
SSI_FRAME  equ 56           ; + 3 pushes = 80, 16-aligned
DEF_FUNC structseq_init_type, SSI_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - SSI_TYPE], rdi
    mov rax, [rdi + STRUCTSEQ_DESC]
    mov [rbp - SSI_DESC], rax

    ; Not an acceptable base.  CPython's PyStructSequence_InitType2 asks for no
    ; Py_TPFLAGS_BASETYPE, so none of these twelve can be subclassed there, and
    ; all twelve could be here.  What came out was not merely something CPython
    ; would not have let you make: the subclass has no STRUCTSEQ_DESC word of
    ; its own and type_from_parts zero-fills it, so structseq_getattr and
    ; structseq_dealloc read a NULL desc off the instance.
    ;
    ; Set here rather than in the twelve tables because every one of them
    ; passes through this function at start-up -- and TYPE_FLAG_FINAL is the
    ; INVERSE of CPython's flag, so this is one line rather than an audit.
    ; type_cpython_flags already reports CPY_TPFLAGS_BASETYPE from the absence
    ; of FINAL, so __flags__ comes right with it.
    or qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_FINAL
    lea rax, [rel tuple_type]
    mov [rdi + PyTypeObject.tp_base], rax
    ; Preserve an explicit tp_new (such as structseq_disallow_new on
    ; non-instantiable types like sys.flags and sys.version_info).
    cmp qword [rdi + PyTypeObject.tp_new], 0
    jne .ssi_has_new
    lea rcx, [rel structseq_type_new]
    mov [rdi + PyTypeObject.tp_new], rcx
.ssi_has_new:
    mov rcx, [rax + PyTypeObject.tp_iter]
    mov [rdi + PyTypeObject.tp_iter], rcx
    mov rcx, [rax + PyTypeObject.tp_hash]
    mov [rdi + PyTypeObject.tp_hash], rcx
    mov rcx, [rax + PyTypeObject.tp_richcompare]
    mov [rdi + PyTypeObject.tp_richcompare], rcx
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    mov [rdi + PyTypeObject.tp_as_sequence], rcx
    mov rcx, [rax + PyTypeObject.tp_as_mapping]
    mov [rdi + PyTypeObject.tp_as_mapping], rcx

    ; Populate tp_dict if not already initialized
    cmp qword [rdi + PyTypeObject.tp_dict], 0
    jne .ssi_done
    call dict_new
    mov [rbp - SSI_DICT], rax
    mov rdi, [rbp - SSI_TYPE]
    mov [rdi + PyTypeObject.tp_dict], rax

    ; Register getset descriptors for every named field in desc->fields, and
    ; count how many sequence positions (0 .. n_in_sequence-1) are genuinely
    ; named (not shadowed by an earlier tail field with the same name, as
    ; stat_result does for float st_atime/st_mtime/st_ctime over slots 7..9).
    mov qword [rbp - SSI_NAMED], 0
    xor ebx, ebx
.ssi_field_loop:
    mov r12, [rbp - SSI_DESC]
    cmp rbx, [r12 + StructSeqDesc.n_fields]
    jge .ssi_meta
    mov r13, [r12 + StructSeqDesc.fields]
    mov rax, rbx
    shl rax, 4
    mov rcx, [r13 + rax + StructSeqField.index]
    cmp rcx, [r12 + StructSeqDesc.n_in_sequence]
    jge .ssi_add_getset
    ; Check whether an earlier row already used this field's name (shadowed tail)
    mov rdi, [r13 + rax + StructSeqField.name]
    xor r8d, r8d
.ssi_chk_dup:
    cmp r8, rbx
    jge .ssi_is_named_seq
    mov r9, r8
    shl r9, 4
    mov rsi, [r13 + r9 + StructSeqField.name]
    push rdi
    push r8
    call ap_strcmp
    pop r8
    pop rdi
    test eax, eax
    jz .ssi_add_getset                  ; duplicate name -> unnamed sequence slot
    inc r8
    jmp .ssi_chk_dup
.ssi_is_named_seq:
    inc qword [rbp - SSI_NAMED]
.ssi_add_getset:
    mov r12, [rbp - SSI_DESC]
    mov r13, [r12 + StructSeqDesc.fields]
    mov rax, rbx
    shl rax, 4
    mov rdi, [rbp - SSI_DICT]
    mov rsi, [r13 + rax + StructSeqField.name]
    lea rdx, [rel structseq_getattr]
    extern dict_add_getattr
    call dict_add_getattr
    inc rbx
    jmp .ssi_field_loop

.ssi_meta:
    ; n_sequence_fields = desc->n_in_sequence
    ; n_unnamed_fields  = n_in_sequence - n_named_seq
    ; n_fields          = desc->n_fields
    mov r12, [rbp - SSI_DESC]
    mov rbx, [r12 + StructSeqDesc.n_in_sequence]
    sub rbx, [rbp - SSI_NAMED]          ; rbx = n_unnamed_fields

    ; Store n_sequence_fields
    CSTRING rdi, "n_sequence_fields"
    call str_from_cstr_heap
    mov r13, rax
    mov rdx, [r12 + StructSeqDesc.n_in_sequence]
    V_PACK_I64 rdx, rcx
    mov rdi, [rbp - SSI_DICT]
    mov rsi, r13
    call dict_set_str
    mov rdi, r13
    call obj_decref

    ; Store n_unnamed_fields
    CSTRING rdi, "n_unnamed_fields"
    call str_from_cstr_heap
    mov r13, rax
    mov rdx, rbx
    V_PACK_I64 rdx, rcx
    mov rdi, [rbp - SSI_DICT]
    mov rsi, r13
    call dict_set_str
    mov rdi, r13
    call obj_decref

    ; Store n_fields = desc->n_fields
    CSTRING rdi, "n_fields"
    call str_from_cstr_heap
    mov r13, rax
    mov rdx, [r12 + StructSeqDesc.n_fields]
    V_PACK_I64 rdx, rcx
    mov rdi, [rbp - SSI_DICT]
    mov rsi, r13
    call dict_set_str
    mov rdi, r13
    call obj_decref

    ; Build __match_args__ tuple of the n_named_seq sequence field names in index order
    mov rdi, [rbp - SSI_NAMED]
    call tuple_new
    mov [rbp - SSI_TUP], rax
    mov qword [rbp - SSI_I], 0          ; next tuple slot
    xor ebx, ebx                        ; seq index 0 .. n_in_sequence-1
.ssi_ma_seq:
    mov r12, [rbp - SSI_DESC]
    cmp rbx, [r12 + StructSeqDesc.n_in_sequence]
    jge .ssi_ma_store
    ; Find field with index == rbx whose name wasn't shadowed earlier
    xor r13d, r13d
.ssi_ma_find:
    cmp r13, [r12 + StructSeqDesc.n_fields]
    jge .ssi_ma_next_seq
    mov rcx, [r12 + StructSeqDesc.fields]
    mov rax, r13
    shl rax, 4
    cmp [rcx + rax + StructSeqField.index], rbx
    jne .ssi_ma_next_f
    ; Check if shadowed by an earlier row with the same name
    mov rdi, [rcx + rax + StructSeqField.name]
    xor r8d, r8d
.ssi_ma_dup:
    cmp r8, r13
    jge .ssi_ma_take
    mov r9, r8
    shl r9, 4
    mov rsi, [rcx + r9 + StructSeqField.name]
    push rcx
    push rdi
    push r8
    sub rsp, 8
    call ap_strcmp
    add rsp, 8
    pop r8
    pop rdi
    pop rcx
    test eax, eax
    jz .ssi_ma_next_seq                 ; shadowed -> skip unnamed slot
    inc r8
    jmp .ssi_ma_dup
.ssi_ma_take:
    call str_from_cstr_heap
    mov rcx, [rbp - SSI_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdx, [rbp - SSI_I]
    mov [rcx + rdx*8], rax              ; transfer owned str
    inc qword [rbp - SSI_I]
    jmp .ssi_ma_next_seq
.ssi_ma_next_f:
    inc r13
    jmp .ssi_ma_find
.ssi_ma_next_seq:
    inc rbx
    jmp .ssi_ma_seq

.ssi_ma_store:
    CSTRING rdi, "__match_args__"
    call str_from_cstr_heap
    mov r13, rax
    mov rdi, [rbp - SSI_DICT]
    mov rsi, r13
    mov rdx, [rbp - SSI_TUP]
    call dict_set_str
    mov rdi, r13
    call obj_decref
    mov rdi, [rbp - SSI_TUP]
    call obj_decref

    ; Register __reduce__
    mov rdi, [rbp - SSI_DICT]
    CSTRING rsi, "__reduce__"
    lea rdx, [rel structseq_reduce]
    extern dict_add_builtin_func
    call dict_add_builtin_func

    mov rdi, [rbp - SSI_TYPE]
    mov esi, SL_REPR
    mov eax, SL_REPR | SL_NEW
    CMP_SYM qword [rdi + PyTypeObject.tp_new], structseq_disallow_new
    cmovne esi, eax
    extern type_add_slots
    call type_add_slots
    mov rdi, [rbp - SSI_TYPE]
    mov esi, 1
    extern type_fields_to_members
    call type_fields_to_members

.ssi_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC structseq_init_type

;; ============================================================================
;; sys.version_info -- the first struct sequence, and the one that proves the
;; mechanism.  It was a bare 5-tuple, so .major was an AttributeError and
;; type(sys.version_info).__name__ was 'tuple'.
;; ============================================================================
section .rodata

ssq_takes:         db "() takes a ", 0
ssq_takes_atleast: db "() takes an at least ", 0
ssq_takes_atmost:  db "() takes an at most ", 0
ssq_seq_open:  db "-sequence (", 0
ssq_seq_close: db "-sequence given)", 0

section .bss

section .rodata

vi_name:        db "sys.version_info", 0
vi_f_major:     db "major", 0
vi_f_minor:     db "minor", 0
vi_f_micro:     db "micro", 0
vi_f_release:   db "releaselevel", 0
vi_f_serial:    db "serial", 0

align 8
vi_fields:
    dq vi_f_major,   0
    dq vi_f_minor,   1
    dq vi_f_micro,   2
    dq vi_f_release, 3
    dq vi_f_serial,  4

align 8
vi_desc:
    dq 5                        ; n_in_sequence
    dq 5                        ; n_fields
    dq vi_fields

section .data
align 8
global version_info_type
version_info_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq vi_name                  ; tp_name -- the full dotted name, as CPython's
    dq PyTupleObject_size       ; tp_basicsize: no named-only tail
    dq structseq_dealloc        ; tp_dealloc (NOT tuple's: it pools by size)
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash          } all four copied from
    dq 0                        ; tp_call          } tuple_type by
    dq structseq_getattr        ; tp_getattr       } structseq_init_type,
    dq 0                        ; tp_setattr       } which must run first
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq structseq_disallow_new   ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags -- no HAVE_GC: it owns no cycles
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq vi_desc                  ; STRUCTSEQ_DESC, one qword past the type

;; ============================================================================
;; sys.asyncgen_hooks -- what sys.get_asyncgen_hooks() answers with
;;
;; PEP 525's pair.  It has to be a struct sequence rather than a namespace
;; because CPython's own event loop restores it by splatting --
;; `sys.set_asyncgen_hooks(*old_agen_hooks)` -- while reading the halves by
;; name elsewhere, so it must be BOTH a two-tuple and named.
;; ============================================================================
section .rodata

agh_name:       db "asyncgen_hooks", 0
agh_f_first:    db "firstiter", 0
agh_f_final:    db "finalizer", 0

align 8
agh_fields:
    dq agh_f_first, 0
    dq agh_f_final, 1

align 8
agh_desc:
    dq 2                        ; n_in_sequence
    dq 2                        ; n_fields
    dq agh_fields

section .data
align 8
global asyncgen_hooks_type
asyncgen_hooks_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq agh_name                 ; tp_name
    dq PyTupleObject_size       ; tp_basicsize: no named-only tail
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash          } copied from tuple_type
    dq 0                        ; tp_call          } by structseq_init_type,
    dq structseq_getattr        ; tp_getattr       } which must run first
    dq 0                        ; tp_setattr       }
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags -- no HAVE_GC: it owns no cycles
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq agh_desc                 ; STRUCTSEQ_DESC, one qword past the type

;; ============================================================================
;; sys.UnraisableHookArgs -- what sys.unraisablehook is handed
;;
;; Five fields, in CPython's order.  err_msg is always None here: it is the
;; string CPython puts in front of "Exception ignored", and the two callers --
;; a __del__ and a generator being finalised -- both use the plain form.
;; ============================================================================
section .rodata
uh_name:        db "UnraisableHookArgs", 0
uh_f_type:      db "exc_type", 0
uh_f_value:     db "exc_value", 0
uh_f_tb:        db "exc_traceback", 0
uh_f_errmsg:    db "err_msg", 0
uh_f_object:    db "object", 0

align 8
uh_fields:
    dq uh_f_type,   0
    dq uh_f_value,  1
    dq uh_f_tb,     2
    dq uh_f_errmsg, 3
    dq uh_f_object, 4

align 8
uh_desc:
    dq 5                        ; n_in_sequence
    dq 5                        ; n_fields
    dq uh_fields

section .data
align 8
global unraisable_args_type
unraisable_args_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq uh_name                  ; tp_name
    dq PyTupleObject_size       ; tp_basicsize: no named-only tail
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq structseq_getattr        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq uh_desc                  ; STRUCTSEQ_DESC, one qword past the type

section .text

;; ============================================================================
;; sys.float_info, sys.int_info and sys.hash_info.  All three were absent --
;; sysmod.asm carried "Skip for now" where each should have been -- and the
;; numeric stdlib reads them.  Their values are filled in by sys_module_init.
;; ============================================================================

;; sys.float_info
section .rodata

float_info_name: db "sys.float_info", 0
float_info_f0: db "max", 0
float_info_f1: db "max_exp", 0
float_info_f2: db "max_10_exp", 0
float_info_f3: db "min", 0
float_info_f4: db "min_exp", 0
float_info_f5: db "min_10_exp", 0
float_info_f6: db "dig", 0
float_info_f7: db "mant_dig", 0
float_info_f8: db "epsilon", 0
float_info_f9: db "radix", 0
float_info_f10: db "rounds", 0

align 8
float_info_fields:
    dq float_info_f0, 0
    dq float_info_f1, 1
    dq float_info_f2, 2
    dq float_info_f3, 3
    dq float_info_f4, 4
    dq float_info_f5, 5
    dq float_info_f6, 6
    dq float_info_f7, 7
    dq float_info_f8, 8
    dq float_info_f9, 9
    dq float_info_f10, 10

align 8
float_info_desc:
    dq 11
    dq 11
    dq float_info_fields

section .data
align 8
global float_info_type
float_info_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq float_info_name          ; tp_name
    dq PyTupleObject_size       ; tp_basicsize: no named-only tail
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash          } copied from tuple_type by
    dq 0                        ; tp_call          } structseq_init_type, which
    dq structseq_getattr        ; tp_getattr       } must run first
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags -- no HAVE_GC
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq float_info_desc          ; STRUCTSEQ_DESC, one qword past the type

;; sys.int_info
section .rodata

int_info_name: db "sys.int_info", 0
int_info_f0: db "bits_per_digit", 0
int_info_f1: db "sizeof_digit", 0
int_info_f2: db "default_max_str_digits", 0
int_info_f3: db "str_digits_check_threshold", 0

align 8
int_info_fields:
    dq int_info_f0, 0
    dq int_info_f1, 1
    dq int_info_f2, 2
    dq int_info_f3, 3

align 8
int_info_desc:
    dq 4
    dq 4
    dq int_info_fields

section .data
align 8
global int_info_type
int_info_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq int_info_name            ; tp_name
    dq PyTupleObject_size       ; tp_basicsize: no named-only tail
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash          } copied from tuple_type by
    dq 0                        ; tp_call          } structseq_init_type, which
    dq structseq_getattr        ; tp_getattr       } must run first
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags -- no HAVE_GC
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq int_info_desc            ; STRUCTSEQ_DESC, one qword past the type

;; sys.hash_info
section .rodata

hash_info_name: db "sys.hash_info", 0
hash_info_f0: db "width", 0
hash_info_f1: db "modulus", 0
hash_info_f2: db "inf", 0
hash_info_f3: db "nan", 0
hash_info_f4: db "imag", 0
hash_info_f5: db "algorithm", 0
hash_info_f6: db "hash_bits", 0
hash_info_f7: db "seed_bits", 0
hash_info_f8: db "cutoff", 0

align 8
hash_info_fields:
    dq hash_info_f0, 0
    dq hash_info_f1, 1
    dq hash_info_f2, 2
    dq hash_info_f3, 3
    dq hash_info_f4, 4
    dq hash_info_f5, 5
    dq hash_info_f6, 6
    dq hash_info_f7, 7
    dq hash_info_f8, 8

align 8
hash_info_desc:
    dq 9
    dq 9
    dq hash_info_fields

section .data
align 8
global hash_info_type
hash_info_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq hash_info_name           ; tp_name
    dq PyTupleObject_size       ; tp_basicsize: no named-only tail
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash          } copied from tuple_type by
    dq 0                        ; tp_call          } structseq_init_type, which
    dq structseq_getattr        ; tp_getattr       } must run first
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags -- no HAVE_GC
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq hash_info_desc           ; STRUCTSEQ_DESC, one qword past the type

section .rodata
align 8
global float_info_v0
float_info_v0: dq 0x7FEFFFFFFFFFFFFF    ; 1.7976931348623157e+308
global float_info_v3
float_info_v3: dq 0x0010000000000000    ; 2.2250738585072014e-308
global float_info_v8
float_info_v8: dq 0x3CB0000000000000    ; 2.220446049250313e-16
global hash_info_v5
hash_info_v5: db "siphash13", 0

;; ============================================================================
;; sys.thread_info.  Three fields, as CPython's is: the thread library, how
;; a lock is implemented, and the library's version -- "pthread",
;; "semaphore", and whatever confstr says (thread_info_version,
;; src/modules/thread.asm).
;; ============================================================================
section .rodata

thread_info_name: db "sys.thread_info", 0
thread_info_f0: db "name", 0
thread_info_f1: db "lock", 0
thread_info_f2: db "version", 0
global thread_info_v0
thread_info_v0: db "pthread", 0
global thread_info_v1
thread_info_v1: db "semaphore", 0

align 8
thread_info_fields:
    dq thread_info_f0, 0
    dq thread_info_f1, 1
    dq thread_info_f2, 2

align 8
thread_info_desc:
    dq 3
    dq 3
    dq thread_info_fields

section .data
align 8
global thread_info_type
thread_info_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq thread_info_name         ; tp_name
    dq PyTupleObject_size       ; tp_basicsize: no named-only tail
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash          } copied from tuple_type by
    dq 0                        ; tp_call          } structseq_init_type, which
    dq structseq_getattr        ; tp_getattr       } must run first
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags -- no HAVE_GC
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq thread_info_desc         ; STRUCTSEQ_DESC, one qword past the type

section .rodata

;; ============================================================================
;; sys.flags.  _pyio reads sys.flags.utf8_mode and .dev_mode at module level,
;; so without it the module could not be imported at all.  The values are the
;; ones that describe this interpreter, not CPython's defaults copied over:
;; hash_randomization is 0 because str_hash is an unseeded FNV-1a, and
;; int_max_str_digits matches what sys.get_int_max_str_digits() reports.
;; ============================================================================

;; sys.flags
section .rodata

flags_name: db "sys.flags", 0
flags_f0: db "debug", 0
flags_f1: db "inspect", 0
flags_f2: db "interactive", 0
flags_f3: db "optimize", 0
flags_f4: db "dont_write_bytecode", 0
flags_f5: db "no_user_site", 0
flags_f6: db "no_site", 0
flags_f7: db "ignore_environment", 0
flags_f8: db "verbose", 0
flags_f9: db "bytes_warning", 0
flags_f10: db "quiet", 0
flags_f11: db "hash_randomization", 0
flags_f12: db "isolated", 0
flags_f13: db "dev_mode", 0
flags_f14: db "utf8_mode", 0
flags_f15: db "warn_default_encoding", 0
flags_f16: db "safe_path", 0
flags_f17: db "int_max_str_digits", 0

align 8
flags_fields:
    dq flags_f0, 0
    dq flags_f1, 1
    dq flags_f2, 2
    dq flags_f3, 3
    dq flags_f4, 4
    dq flags_f5, 5
    dq flags_f6, 6
    dq flags_f7, 7
    dq flags_f8, 8
    dq flags_f9, 9
    dq flags_f10, 10
    dq flags_f11, 11
    dq flags_f12, 12
    dq flags_f13, 13
    dq flags_f14, 14
    dq flags_f15, 15
    dq flags_f16, 16
    dq flags_f17, 17

align 8
flags_desc:
    dq 18
    dq 18
    dq flags_fields

section .data
align 8
global flags_type
flags_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq flags_name               ; tp_name
    dq PyTupleObject_size       ; tp_basicsize
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash          } copied from tuple_type by
    dq 0                        ; tp_call          } structseq_init_type
    dq structseq_getattr        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq structseq_disallow_new   ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq flags_desc               ; STRUCTSEQ_DESC
