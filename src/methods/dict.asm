; methods/dict.asm - dict methods
;
; Methods are registered into each type's tp_dict by methods_init, in
; methods_init.asm.  A method is name(PyObject *self, PyObject **args,
; int64_t nargs); args are borrowed, the result is a new reference.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"

; External functions
extern dict_get
extern dict_set
extern obj_decref
extern str_intern_cstr
extern tuple_new
extern tuple_type
extern dict_copy_shallow
extern dict_new
extern obj_getattr_opt
extern obj_call_n
extern dict_del
extern set_exception
extern set_key_error
extern exc_TypeError_type
extern exc_KeyError_type
extern tuple_type_call
extern dict_type
extern ap_malloc
extern ap_memset
extern ap_memcpy
extern dict_release_tables
extern gc_track
extern rt_threaded

; Set entry layout constants (must match set.asm)

; --- moved to a sibling file by the split ---

extern dict_subscript

section .text

;; ############################################################################
;;                         DICT METHODS
;; ############################################################################

;; ============================================================================
;; dict_method_get(args, nargs) -> value or None
;; args[0]=self, args[1]=key, optionally args[2]=default
;; ============================================================================
DMG_ARGS  equ 8
DMG_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC dict_method_get, DMG_FRAME
    push rbx
    push r12

    NO_KEYWORDS_RET "dict.get() takes no keyword arguments", .dg_fail_bare
    cmp rsi, 2
    jl .dg_too_few
    cmp rsi, 3
    jg .dg_too_many

    mov rax, rdi            ; args
    mov rbx, [rax]          ; self (dict)
    mov r12, rsi            ; nargs
    mov [rbp - DMG_ARGS], rax

    ; dict_get(self, key)
    mov rdi, rbx
    mov rsi, [rax + ARG1]      ; key Value -- dict_get unpacks it itself, so
    call dict_get       ; decoding here would hand it a bare payload
    ERR_PENDING .dg_fail
    test rax, rax               ; a Value, and 0 is the only miss
    jnz .dg_found

    ; Not found - return default or None
    mov rcx, [rbp - DMG_ARGS]
    cmp r12, 3
    jl .dg_ret_none
    mov rax, [rcx + ARG2]     ; args[2], the default
    INCREF_V rax, rdx
    pop r12
    pop rbx
    leave
    ret

.dg_ret_none:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret

.dg_found:                  ; dict_get already returned an owned Value
    pop r12
    pop rbx
    leave
    ret

.dg_too_few:
    dec rsi
    CSTRING rdi, "get expected at least 1 argument, got "
    xor edx, edx
    extern set_type_error_counted
    call set_type_error_counted
    jmp .dg_fail_bare
.dg_too_many:
    dec rsi
    CSTRING rdi, "get expected at most 2 arguments, got "
    xor edx, edx
    call set_type_error_counted
.dg_fail:                   ; the key could not be hashed, or an __eq__ raised
.dg_fail_bare:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_method_get

;; ============================================================================
;; dict_method_keys(args, nargs) -> dict_keys view
;; args[0]=self
;; ============================================================================
extern dict_view_new
DEF_FUNC dict_method_keys
    mov rdi, [rdi]          ; self (dict)
    xor esi, esi            ; kind=0 (keys)
    extern dict_keys_view_type
    lea rdx, [rel dict_keys_view_type]
    call dict_view_new
    leave
    ret
END_FUNC dict_method_keys

;; ============================================================================
;; dict_method_values(args, nargs) -> dict_values view
;; args[0]=self
;; ============================================================================
DEF_FUNC dict_method_values
    mov rdi, [rdi]          ; self (dict)
    mov esi, 1              ; kind=1 (values)
    extern dict_values_view_type
    lea rdx, [rel dict_values_view_type]
    call dict_view_new
    leave
    ret
END_FUNC dict_method_values

;; ============================================================================
;; dict_method_items(args, nargs) -> dict_items view
;; args[0]=self
;; ============================================================================
DEF_FUNC dict_method_items
    mov rdi, [rdi]          ; self (dict)
    mov esi, 2              ; kind=2 (items)
    extern dict_items_view_type
    lea rdx, [rel dict_items_view_type]
    call dict_view_new
    leave
    ret
END_FUNC dict_method_items

;; ============================================================================
;; dict_method_pop(args, nargs) -> value
;; Fails: 0
;; args[0]=self, args[1]=key, optionally args[2]=default
;; ============================================================================
DEF_FUNC dict_method_pop, 8            ; 5 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r14, rdi            ; r14 = args
    mov rbx, [r14]          ; self
    mov r12, rsi            ; nargs
    mov r13, [r14 + ARG1]      ; args[1], the key Value

    ; An empty dict has no such key, whatever the key: CPython answers before
    ; it hashes, so `{}.pop([])` is a KeyError and `{}.pop([], 0)` is 0.
    extern dict_len
    mov rdi, rbx
    call dict_len
    test rax, rax
    jz .dpop2_not_found

    mov rdi, rbx
    mov rsi, r13
    extern dict_pop_key
    call dict_pop_key           ; err: rdx=-2 is error, checked below
    test rax, rax
    jnz .dpop2_got
    cmp rdx, -2
    je .dpop2_fail
    jmp .dpop2_not_found
.dpop2_got:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dpop2_not_found:
    cmp r12, 3
    jl .dpop2_error
    mov rax, [r14 + ARG2]     ; args[2], the default
    INCREF_V rax, rdx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dpop2_error:
    mov rdi, [r14 + ARG1]         ; the key Value, still in the argument array
    call set_key_error
.dpop2_fail:
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_method_pop

;; ============================================================================
;; dict_method_clear(args, nargs) -> None
;; args[0]=self
;; ============================================================================
DEF_FUNC dict_method_clear
    ; dict_clear_all detaches the tables before it releases anything, which is
    ; what makes clear() safe against a value's __del__ calling clear() again.
    extern dict_clear_all
    mov rdi, [rdi]              ; self (dict)
    call dict_clear_all

    RET_NONE
    leave
    ret
END_FUNC dict_method_clear

; CPython's PySequence_Fast hands a list or a tuple straight back rather than
; copying it, and dict.update's two materialisation points are exactly where
; it uses it.  A list and a tuple carry ob_size and ob_item at the same two
; offsets, which is the only reason one accessor serves both; NASM checks it
; here rather than leaving it to a reader.
%if PyTupleObject.ob_size != PyListObject.ob_size
    %error "list and tuple must agree on ob_size for du_as_sequence"
%endif
%if PyTupleObject.ob_item != PyListObject.ob_item
    %error "list and tuple must agree on ob_item for du_as_sequence"
%endif

;; ============================================================================
;; du_as_sequence(rdi = a Value) -> rax = an owned exact list or tuple, or 0
;;   with an exception pending
;;
;; A list or a tuple is already what the caller wants to index, so it comes
;; back with one more reference and nothing is built.  `dict(pairs)` was
;; copying the whole sequence AND allocating a fresh two-element tuple for
;; every pair in it, which is one allocation per element to read two words
;; that were already contiguous.
;; ============================================================================
DAS_ARG   equ 8                         ; also the one-Value argument array
DAS_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL du_as_sequence, DAS_FRAME
    mov [rbp - DAS_ARG], rdi
    V_TEST_PTR rdi, rax
    ja .das_build
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    je .das_keep
    extern list_type
    IS_TYPE rax, list_type
    jne .das_build
.das_keep:
    INCREF_V rdi, rax
    mov rax, rdi
    leave
    ret
.das_build:
    lea rsi, [rbp - DAS_ARG]
    lea rdi, [rel tuple_type]
    mov edx, 1
    call tuple_type_call      ; err: the 0 is this function's own answer
    leave
    ret
END_FUNC du_as_sequence

;; ============================================================================
;; dict_method_update(args, nargs) -> None
;; Fails: 0
;; args[0]=self; then either a mapping, or an iterable of key/value pairs,
;; and/or keyword arguments.  All three forms are ordinary Python; the old
;; code read args[1] as a PyDictObject unconditionally, so d.update(5)
;; dereferenced the payload, d.update([("a",1)]) read a list's fields as a
;; dict's, and d.update(a=1) treated the keyword's value as the mapping.
;; ============================================================================
DU_ARGS   equ 8
DU_SELF   equ 16
DU_NKW    equ 24
DU_NPOS   equ 32
DU_TMP    equ 40        ; materialised sequence, owned, or 0
DU_PAIRV  equ 48        ; scratch Value, so &it can be passed as an args array
DU_PAIR   equ 56        ; materialised pair, owned, or 0
DU_KWNAMES equ 64       ; the consumed kw_names_pending tuple, borrowed
DU_OTHER  equ 72        ; the positional argument, borrowed
DU_KEYV   equ 80        ; key and value, held across dict_set: both are
DU_VALV   equ 88        ;   borrowed from a table user code can empty
DU_ORIGN  equ 96        ; the source's dk_nentries when the walk started
DU_RC     equ 104       ; dict_set's answer, across the releases after it
DU_FRAME  equ 112           ; + 4 pushes = 144

DEF_FUNC dict_method_update, DU_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, [rdi]                  ; self
    mov [rbp - DU_ARGS], rdi
    mov [rbp - DU_SELF], rbx
    mov qword [rbp - DU_TMP], 0
    mov qword [rbp - DU_PAIR], 0

    ; Keyword arguments occupy the last n_kw slots and are named by
    ; kw_names_pending.  Consume it here so nothing downstream sees it.
    xor eax, eax
    mov [rbp - DU_KWNAMES], rax
    mov rcx, [gs:ThreadState.kw_names_pending]
    test rcx, rcx
    jz .du_have_nkw
    mov [rbp - DU_KWNAMES], rcx
    mov rax, [rcx + PyTupleObject.ob_size]
    mov qword [gs:ThreadState.kw_names_pending], 0
.du_have_nkw:
    mov [rbp - DU_NKW], rax
    sub rsi, rax
    mov [rbp - DU_NPOS], rsi        ; positional count, self included

    cmp rsi, 2
    jg .du_too_many
    jl .du_kwargs                   ; self only: nothing positional to merge

    ; ---- positional argument: a mapping, or an iterable of pairs ----------
    mov rdi, [rbp - DU_ARGS]
    mov r12, [rdi + ARG1]
    V_TEST_PTR r12, rax
    ja .du_from_pairs               ; an immediate is not a mapping; let the
                                    ; iterator protocol produce the TypeError
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, dict_type
    jne .du_from_pairs

    ; ---- other is a dict: walk its DENSE array ----------------------------
    ; Same dict is a no-op; empty dst with single-threaded non-IC-shared table
    ; clones both tables directly without re-hashing or probing.
    cmp rbx, r12
    je .du_kwargs
    cmp byte [rel rt_threaded], 0
    jne .du_dict_slow
    cmp qword [rbx + PyDictObject.ob_size], 0
    jne .du_dict_slow
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    jnz .du_dict_slow
    cmp qword [r12 + PyDictObject.ob_size], 0
    je .du_kwargs
    mov rdi, rbx
    mov rsi, r12
    call dict_clone_tables
    test eax, eax
    jz .du_kwargs
    cmp qword [rbx - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .du_kwargs
    mov rdi, rbx
    call gc_track
    jmp .du_kwargs

.du_dict_slow:
    ; Room for the whole of it first, so a hundred-key update does not
    ; rebuild the table five times on the way; then dk_nentries, which is the
    ; exact high-water mark, rather than capacity, which at the 3/4 load
    ; factor is a third more slots and after deletions is unbounded.
    extern dict_reserve
extern exc_MemoryError_type
    mov rdi, rbx
    mov rsi, [r12 + PyDictObject.ob_size]
    call dict_reserve
    mov rax, [r12 + PyDictObject.dk_nentries]
    mov [rbp - DU_ORIGN], rax
    xor r14d, r14d
.du_loop:
    OBJ_LOCK r12
    cmp r14, [r12 + PyDictObject.dk_nentries]
    jge .du_unlock_kwargs

    mov rax, [r12 + PyDictObject.entries]
    imul rcx, r14, DICT_ENTRY_SIZE
    add rax, rcx

    mov rdi, [rax + DictEntry.key]
    test rdi, rdi
    jz .du_unlock_next

    mov rdx, [rax + DictEntry.value]
    ; Pin both Values under OBJ_LOCK before releasing the lock for dict_set.
    mov [rbp - DU_KEYV], rdi
    mov [rbp - DU_VALV], rdx
    INCREF_V rdi, rcx
    INCREF_V rdx, rcx
    OBJ_UNLOCK r12
    mov rsi, rdi                    ; key Value
    mov rdi, rbx                    ; self
    call dict_set               ; err: tested once the pair is released
    mov [rbp - DU_RC], rax
    mov rdi, [rbp - DU_KEYV]
    DECREF_V rdi, rcx
    mov rdi, [rbp - DU_VALV]
    DECREF_V rdi, rcx
    cmp qword [rbp - DU_RC], 0
    jne .du_propagate               ; a key's __hash__ or __eq__ raised

    ; And say so, rather than carrying on over whatever is left.  CPython's
    ; dict_merge compares the source's dk_nentries against what it was after
    ; every insert, for the same reason and with this wording.
    mov rax, [r12 + PyDictObject.dk_nentries]
    cmp rax, [rbp - DU_ORIGN]
    jne .du_mutated
    jmp .du_next

.du_unlock_next:
    OBJ_UNLOCK r12
.du_next:
    inc r14
    jmp .du_loop
.du_unlock_kwargs:
    OBJ_UNLOCK r12
    jmp .du_kwargs

    ; ---- other is an iterable of (key, value) pairs -----------------------
.du_from_pairs:
    ; A mapping is anything with a keys() method -- that one test is how
    ; CPython tells the two shapes apart -- and it is read through keys() and
    ; indexing rather than as a sequence of pairs.  Without this, updating from
    ; a type's __dict__, which is a mappingproxy, reported that its elements
    ; were not two long.  enum builds its classes that way.
    mov [rbp - DU_OTHER], r12
    V_TEST_PTR r12, rax
    ja .du_as_pairs
    lea rdi, [rel du_keys_name]
    call str_intern_cstr
    test rax, rax
    jz .du_as_pairs
    mov r13, rax
    mov rdi, [rbp - DU_OTHER]
    mov rsi, r13
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - DU_PAIR], rax            ; the bound keys(), owned, or 0
    mov rdi, r13
    call obj_decref
    cmp qword [rbp - DU_PAIR], 0
    je .du_as_pairs

    xor esi, esi
    mov rdi, [rbp - DU_PAIR]
    xor edx, edx
    call obj_call_n             ; err: .du_propagate, below
    mov r14, rax
    mov rdi, [rbp - DU_PAIR]
    mov qword [rbp - DU_PAIR], 0
    DECREF_V rdi, rcx           ; a Value: `keys = 5` is an immediate
    test r14, r14
    jz .du_propagate                    ; keys() raised; it is already pending

    ; Materialise the key sequence, so any iterable of keys is accepted.
    mov [rbp - DU_PAIRV], r14
    lea rsi, [rbp - DU_PAIRV]
    lea rdi, [rel tuple_type]
    mov edx, 1
    call tuple_type_call      ; err: the 0 is tested below, once keys() is released
    mov [rbp - DU_TMP], rax
    mov rdi, r14
    DECREF_V rdi, rcx           ; a Value: keys() may have answered 42
    mov r12, [rbp - DU_TMP]
    test r12, r12
    jz .du_propagate                    ; keys() was not iterable
    mov r13, [r12 + PyTupleObject.ob_size]
    xor r14d, r14d
.du_key_loop:
    cmp r14, r13
    jge .du_keys_done
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rsi, [rax + r14 * 8]            ; the key Value
    mov rdi, [rbp - DU_OTHER]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .du_not_mapping
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .du_not_mapping
    call rax                            ; other[key] -> Value
    test rax, rax
    jz .du_propagate                    ; the lookup raised
    mov [rbp - DU_PAIRV], rax
    mov rdx, rax
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rsi, [rax + r14 * 8]            ; the key again
    mov rdi, [rbp - DU_SELF]
    call dict_set               ; err: tested once the value is released
    mov [rbp - DU_RC], rax
    mov rdi, [rbp - DU_PAIRV]
    DECREF_V rdi, rsi
    cmp qword [rbp - DU_RC], 0
    jne .du_propagate
    inc r14
    jmp .du_key_loop
.du_not_mapping:
    SET_EXC exc_TypeError_type, "object is not subscriptable"
    jmp .du_propagate

.du_mutated:
    extern exc_RuntimeError_type
    SET_EXC exc_RuntimeError_type, "dict mutated during update"
    ; fall through: the exception is pending, which is what .du_propagate is for

.du_propagate:
    ; Something we called raised, and the exception is already pending.
    ; Falling through to the success tail returned None and left it to surface
    ; at whatever ran next, with the dict half updated.
    call .du_release
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Local: drop the owned temporaries, whichever of them are live.
.du_release:
    mov rdi, [rbp - DU_TMP]
    test rdi, rdi
    jz .du_rel_pair
    mov qword [rbp - DU_TMP], 0
    call obj_decref
.du_rel_pair:
    mov rdi, [rbp - DU_PAIR]
    test rdi, rdi
    jz .du_rel_done
    mov qword [rbp - DU_PAIR], 0
    call obj_decref
.du_rel_done:
    ret

.du_keys_done:
    mov rdi, [rbp - DU_TMP]
    mov qword [rbp - DU_TMP], 0
    call obj_decref
    mov rbx, [rbp - DU_SELF]
    jmp .du_kwargs

.du_as_pairs:
    mov rdi, [rbp - DU_OTHER]
    call du_as_sequence             ; raises for a non-iterable
    mov [rbp - DU_TMP], rax
    mov r12, rax
    ; ...but an iterable whose __next__ raises returns NULL rather than
    ; raising from here, and reading ob_size off that dereferences 0.
    test rax, rax
    jz .du_propagate
    mov r13, [r12 + PyTupleObject.ob_size]
    mov rdi, rbx
    mov rsi, r13
    call dict_reserve               ; the pair count is known; take it once
    xor r14d, r14d
.du_pair_loop:
    ; The bound is re-read, not the r13 the reserve was sized from.  A tuple
    ; source cannot change, but 8010506 made an exact LIST source be read
    ; where it lies rather than snapshotted -- and dict_set below runs
    ; __hash__ and __eq__, which can shorten that list.  Indexing ob_item to
    ; a stale length reads freed slots.
    cmp r14, [r12 + PyTupleObject.ob_size]
    jge .du_pairs_done
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rax, [rax + r14 * 8]
    mov [rbp - DU_PAIRV], rax
    ; An element that is not iterable at all has CPython's own message,
    ; naming which element it was.  Left to tuple() below it came back as
    ; "'int' object is not iterable", which says nothing about the dict.
    mov rdi, rax
    V_TEST_PTR rdi, rcx
    ja .du_not_a_sequence
    ; A pair that is already a list or a tuple is read where it lies.  A pair
    ; of any other shape still has to be materialised, and still has to be
    ; refused BY NAME when it is not iterable at all -- CPython's message
    ; says which element it was, and tuple() below would say only
    ; "'int' object is not iterable".
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    je .du_pair_direct
    lea rcx, [rel list_type]
    cmp rax, rcx
    je .du_pair_direct
    extern get_iterator_opt
    call get_iterator_opt
    ERR_PENDING .du_propagate   ; the pair's __iter__ raised
    test rax, rax
    jz .du_not_a_sequence
    mov rdi, rax
    call obj_decref
    ; Materialise the pair, so any two-element iterable is accepted.
    lea rsi, [rbp - DU_PAIRV]
    lea rdi, [rel tuple_type]
    mov edx, 1
    call tuple_type_call      ; err: .du_pair_have tests the 0
    jmp .du_pair_have
.du_pair_direct:
    INCREF_V rdi, rax
    mov rax, rdi
.du_pair_have:
    mov [rbp - DU_PAIR], rax
    test rax, rax
    jz .du_propagate
    cmp qword [rax + PyTupleObject.ob_size], 2
    jne .du_bad_pair
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rsi, [rcx]                  ; key Value
    mov rdx, [rcx + 8]              ; value Value
    ; DU_PAIR holds the pair itself, but a pair that is a LIST keeps its
    ; elements somewhere the same user code can empty -- and these two are
    ; borrowed out of it.  Held for the call, as in the dict branch above.
    mov [rbp - DU_KEYV], rsi
    mov [rbp - DU_VALV], rdx
    INCREF_V rsi, rcx
    INCREF_V rdx, rcx
    mov rdi, [rbp - DU_SELF]
    call dict_set               ; err: tested once the pair is released
    mov [rbp - DU_RC], rax
    mov rdi, [rbp - DU_KEYV]
    DECREF_V rdi, rcx
    mov rdi, [rbp - DU_VALV]
    DECREF_V rdi, rcx
    cmp qword [rbp - DU_RC], 0
    jne .du_propagate
    mov rdi, [rbp - DU_PAIR]
    mov qword [rbp - DU_PAIR], 0
    call obj_decref
    inc r14
    jmp .du_pair_loop
.du_pairs_done:
    mov rdi, [rbp - DU_TMP]
    mov qword [rbp - DU_TMP], 0
    call obj_decref
    mov rbx, [rbp - DU_SELF]

    ; ---- keyword arguments -------------------------------------------------
.du_kwargs:
    mov r13, [rbp - DU_NKW]
    test r13, r13
    jz .du_done
    mov r12, [rbp - DU_KWNAMES]
    xor r14d, r14d
.du_kw_loop:
    cmp r14, r13
    jge .du_done
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rsi, [rax + r14 * 8]        ; keyword name str, already a Value
    mov rax, [rbp - DU_NPOS]
    add rax, r14                    ; value slot = n_pos + kw index
    mov rcx, [rbp - DU_ARGS]
    mov rdx, [rcx + rax * 8]        ; value Value
    mov rdi, [rbp - DU_SELF]
    call dict_set
    ERR_M1 .du_propagate
    inc r14
    jmp .du_kw_loop

.du_done:
    RET_NONE
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.du_not_a_sequence:
    call .du_release
    mov rsi, r14
    CSTRING rdx, " to a sequence"
    CSTRING rdi, "cannot convert dictionary update sequence element #"
    call set_type_error_counted
    jmp .du_propagate

.du_bad_pair:
    ; "element #0 has length 3; 2 is required": two numbers, so the first
    ; goes into a buffer here and set_value_error_counted appends the
    ; second.
    mov r13, [rax + PyTupleObject.ob_size]
    call .du_release
    sub rsp, 128
    mov rdi, rsp
    CSTRING rsi, "dictionary update sequence element #"
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, r14
    extern msg_append_i64
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, " has length "
    call rbt_append_cstr
    mov rdi, rsp
    mov rsi, r13
    CSTRING rdx, "; 2 is required"
    extern set_value_error_counted
    call set_value_error_counted
    add rsp, 128
    jmp .du_propagate

.du_too_many:
    SET_EXC exc_TypeError_type, "update expected at most 1 argument"
    jmp .du_propagate
END_FUNC dict_method_update

;; ============================================================================
;; dict_clone_tables(rdi = empty dst dict, rsi = non-empty src dict) -> eax
;;
;; Clones src's dense entries and sparse indices into an empty dst without
;; re-hashing, probing, or redundant zeroing of overwritten regions.  Returns
;; eax = 1 iff src is currently GC-tracked so the caller can call gc_track(dst)
;; after releasing any OBJ_LOCK on src.
;; ============================================================================
DEF_FUNC dict_clone_tables, 8           ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi                        ; dst
    mov r12, rsi                        ; src
    mov r13, [r12 + PyDictObject.capacity]
    mov r14, [r12 + PyDictObject.dk_nentries]

    ; Release any leftover table from a prior clear()/reserve() on dst.
    mov rdi, rbx
    call dict_release_tables

    mov [rbx + PyDictObject.capacity], r13

    ; Allocate dense entries, fuse [0, nentries) copy + INCREF in one pass,
    ; and zero only the unused tail [nentries, capacity).
    imul rdi, r13, DICT_ENTRY_SIZE
    call ap_malloc
    mov [rbx + PyDictObject.entries], rax
    mov r15, rax

    mov rdi, r15
    mov rsi, [r12 + PyDictObject.entries]
    mov rcx, r14
    mov r8, [rel v_ptr_max_m1]
    test rcx, rcx
    jz .dct_zero_tail
.dct_copy_loop:
    mov rax, [rsi + DictEntry.hash]
    mov [rdi + DictEntry.hash], rax
    mov rax, [rsi + DictEntry.key]
    mov [rdi + DictEntry.key], rax
    lea rdx, [rax - 1]
    cmp rdx, r8
    jbe .dct_key_ptr
.dct_after_key:
    mov rax, [rsi + DictEntry.value]
    mov [rdi + DictEntry.value], rax
    lea rdx, [rax - 1]
    cmp rdx, r8
    jbe .dct_val_ptr
.dct_after_val:
    add rsi, DICT_ENTRY_SIZE
    add rdi, DICT_ENTRY_SIZE
    dec rcx
    jnz .dct_copy_loop
    jmp .dct_zero_tail
.dct_key_ptr:
    INCREF_OBJ rax, rdx
    jmp .dct_after_key
.dct_val_ptr:
    INCREF_OBJ rax, rdx
    jmp .dct_after_val

.dct_zero_tail:
    mov rdx, r13
    sub rdx, r14
    jbe .dct_no_zero
    ; rdi already points to dst->entries + r14 * DICT_ENTRY_SIZE
    imul rdx, rdx, DICT_ENTRY_SIZE
    xor esi, esi
    call ap_memset
.dct_no_zero:

    ; Allocate and copy sparse index table as-is.
    lea rdi, [r13 * 8]
    call ap_malloc
    mov [rbx + PyDictObject.dk_indices], rax
    mov rdi, rax
    mov rsi, [r12 + PyDictObject.dk_indices]
    lea rdx, [r13 * 8]
    call ap_memcpy

    mov [rbx + PyDictObject.dk_nentries], r14
    mov rax, [r12 + PyDictObject.dk_tombstones]
    mov [rbx + PyDictObject.dk_tombstones], rax
    mov rax, [r12 + PyDictObject.ob_size]
    mov [rbx + PyDictObject.ob_size], rax
    mov eax, [r12 + PyDictObject.dk_kind]
    mov [rbx + PyDictObject.dk_kind], eax
    DICT_STAMP_KEYS_VERSION rbx, rax

.dct_done:
    xor eax, eax
    cmp qword [r12 - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    setne al
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_clone_tables

;; ============================================================================
;; dict_method_setdefault(args, nargs) -> value
;; ABI: leaf
;; Fails: 0
;; args[0]=self, args[1]=key, optional args[2]=default (None).
;; Tail-jumps into single-pass dict_setdefault.
;; ============================================================================
extern dict_setdefault
DEF_FUNC_BARE dict_method_setdefault
    mov rax, rdi            ; args
    mov rdi, [rax]          ; self (dict)
    mov rdx, rsi            ; nargs
    mov rsi, [rax + ARG1]      ; key Value
    cmp rdx, 3
    jl .dms_none
    mov rdx, [rax + ARG2]     ; default Value
    jmp dict_setdefault
.dms_none:
    LOAD_NONE rdx
    jmp dict_setdefault
END_FUNC dict_method_setdefault

;; ============================================================================
;; dict_method_copy(args, nargs) -> new dict (shallow copy)
;; args[0]=self
;; ============================================================================
DEF_FUNC dict_method_copy
    mov rdi, [rdi]          ; self (dict)
    call dict_copy_shallow
    leave
    ret
END_FUNC dict_method_copy

;; ============================================================================
;; dict_classmethod_fromkeys(args, nargs) -> new dict
;; Fails: 0
;; args[0]=cls (type), args[1]=iterable, optional args[2]=value (default None)
;; Creates dict from iterable keys with given value.
;; ============================================================================
DFK_ITER  equ 8
DFK_DICT  equ 16
DFK_VAL   equ 24
DFK_EXACT equ 32            ; 1 when result is exact dict_type, else 0
DFK_EXC   equ 40            ; current_exception before the iteration started
DFK_CLS   equ 48            ; args[0]: the class the result must be
DFK_FRAME equ 56            ; + 3 pushes = 80, 16-aligned

DEF_FUNC dict_classmethod_fromkeys, DFK_FRAME
    push rbx
    push r12
    push r13
    mov rax, [rdi]                 ; args[0] = cls
    mov [rbp - DFK_CLS], rax

    ; Default value = None
    LOAD_NONE rax
    mov [rbp - DFK_VAL], rax

    ; If nargs >= 3, use args[2] as value
    cmp rsi, 3
    jl .dfk_check_fast
    mov rax, [rdi + ARG2]            ; args[2] Value
    mov [rbp - DFK_VAL], rax

.dfk_check_fast:
    ; Fast path: dict.fromkeys(source, val) on exact dict/set/frozenset reuses
    ; each entry's cached hash without invoking __hash__ again.
    mov rax, [rbp - DFK_CLS]
    IS_TYPE rax, dict_type
    jne .dfk_get_iter
    mov rbx, [rdi + ARG1]             ; args[1] = iterable
    V_TEST_PTR rbx, rax
    ja .dfk_get_iter
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .dfk_fast_dict
    extern set_type
    lea rcx, [rel set_type]
    cmp rax, rcx
    je .dfk_fast_set
    extern frozenset_type
    lea rcx, [rel frozenset_type]
    cmp rax, rcx
    je .dfk_fast_set
    IS_TYPE rax, list_type
    je .dfk_fast_list
    IS_TYPE rax, tuple_type
    jne .dfk_get_iter
    mov rdi, rbx
    mov rsi, [rbp - DFK_VAL]
    xor edx, edx                   ; tuple (immutable)
    call dict_fromkeys_seq         ; err: 0 sentinel returned directly to caller
    pop r13
    pop r12
    pop rbx
    leave
    ret
.dfk_fast_list:
    mov rdi, rbx
    mov rsi, [rbp - DFK_VAL]
    mov edx, 1                     ; list (mutable)
    call dict_fromkeys_seq         ; err: 0 sentinel returned directly to caller
    pop r13
    pop r12
    pop rbx
    leave
    ret
.dfk_fast_set:
    mov rdi, rbx
    mov rsi, [rbp - DFK_VAL]
    mov edx, 1                     ; source is set/frozenset (16-byte entries)
    call dict_fromkeys_table       ; err: 0 sentinel returned directly to caller
    pop r13
    pop r12
    pop rbx
    leave
    ret
.dfk_fast_dict:
    mov rdi, rbx
    mov rsi, [rbp - DFK_VAL]
    xor edx, edx                   ; source is dict (24-byte entries)
    call dict_fromkeys_table       ; err: 0 sentinel returned directly to caller
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dfk_get_iter:
    ; Get iterator from args[1] (iterable)
    ; One Value per argument slot, so args[1] is at +8 and args[2] at +16.
    mov rax, rdi                   ; save args ptr
    mov rdi, [rax + ARG1]            ; args[1], the iterable
    extern get_iterator
    call get_iterator
    ERR_NULL .dfk_no_iter
    mov [rbp - DFK_ITER], rax

    ; The result must be of the class this was called ON: D.fromkeys() answers
    ; a D, not a dict, and every dict subclass in the stdlib -- defaultdict,
    ; OrderedDict, Counter -- is reached that way.  An exact dict takes the
    ; direct constructor; anything else is built by calling the class with no
    ; arguments, which is what CPython does, and is why a subclass whose
    ; __init__ demands one cannot be fromkeys'd there either.
    mov rax, [rbp - DFK_CLS]
    IS_TYPE rax, dict_type
    je .dfk_exact
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call obj_call_n
    ERR_NULL .dfk_ctor_failed
    mov qword [rbp - DFK_EXACT], 0
    V_TEST_PTR rax, rcx
    ja .dfk_not_a_dict
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel dict_type]
    cmp rcx, rdx
    jne .dfk_have_dict
    mov qword [rbp - DFK_EXACT], 1
    jmp .dfk_have_dict
.dfk_exact:
    mov qword [rbp - DFK_EXACT], 1
    call dict_new
.dfk_have_dict:
    mov [rbp - DFK_DICT], rax
    test rax, rax
    jz .dfk_ctor_failed

    DUNDER_EXC_SAVE [rbp - DFK_EXC]
.dfk_loop:
    ; Get next key from iterator
    mov rdi, [rbp - DFK_ITER]
    extern call_iternext
    call call_iternext          ; err: .dfk_done checks EXC_RAISED_SINCE
    test rax, rax
    jz .dfk_done                   ; iterator exhausted

    ; rax = key Value (OWNED: the iterator handed it over, and the dict takes its own)
    mov rsi, rax
    mov rbx, rsi

    ; Exact dict uses fast dict_set; subclasses dispatch through mp_ass_subscript
    ; (honouring overridden __setitem__, e.g. OrderedDict).
    mov rdi, [rbp - DFK_DICT]
    mov rdx, [rbp - DFK_VAL]
    cmp qword [rbp - DFK_EXACT], 0
    jne .dfk_fast_setitem
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_mapping]
    test rcx, rcx
    jz .dfk_no_setitem
    mov rcx, [rcx + PyMappingMethods.mp_ass_subscript]
    test rcx, rcx
    jz .dfk_no_setitem
    call rcx
    jmp .dfk_after_setitem
.dfk_no_setitem:
    DECREF_V rbx, rax
    SET_EXC exc_TypeError_type, "object does not support item assignment"
    jmp .dfk_set_failed
.dfk_fast_setitem:
    call dict_set              ; err: tested once the key is released
.dfk_after_setitem:
    mov r12, rax
    DECREF_V rbx, rax
    test r12, r12
    jnz .dfk_set_failed            ; unhashable, or a key's __eq__/__setitem__ raised

    jmp .dfk_loop

.dfk_done:
    ; DECREF iterator
    mov rdi, [rbp - DFK_ITER]
    call obj_decref

    ; call_iternext answers NULL for a clean exhaustion and for a __next__
    ; that raised anything but StopIteration, which it leaves pending.
    ; Without the distinction dict.fromkeys(G()) for a raising __getitem__
    ; answered a short dict and stranded the exception.
    EXC_RAISED_SINCE [rbp - DFK_EXC], rcx, .dfk_raised

    mov rax, [rbp - DFK_DICT]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dfk_set_failed:
    mov rdi, [rbp - DFK_ITER]
    call obj_decref
.dfk_raised:
    mov rdi, [rbp - DFK_DICT]
    call obj_decref
.dfk_no_iter:
    xor eax, eax                ; a NULL Value, with the exception pending
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dfk_not_a_dict:
    DECREF_V rax, rcx
    mov rdi, [rbp - DFK_ITER]
    call obj_decref
    SET_EXC exc_TypeError_type, \
        "object does not support item assignment"
    jmp .dfk_no_iter

.dfk_ctor_failed:
    ; The class refused to build, and said why.
    mov rdi, [rbp - DFK_ITER]
    call obj_decref
    xor eax, eax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_classmethod_fromkeys

;; ============================================================================
;; dict_fromkeys_table(rdi = exact dict/set/frozenset, rsi = val Value,
;;                     edx = 0 if dict else 1 if set/frozenset) -> new dict
;; Fails: 0
;;
;; Reuses cached key hashes from an exact dict/set/frozenset so __hash__ is
;; never called again. Keys in the source table are already unique.
;; ============================================================================
DFKT_DICT equ 8
DFKT_VAL  equ 16
DFKT_BUF  equ 24
DFKT_CNT  equ 32
DFKT_FRAME equ 48           ; + 4 pushes = 80, 16-aligned
DEF_FUNC_LOCAL dict_fromkeys_table, DFKT_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                   ; source container
    mov [rbp - DFKT_VAL], rsi
    mov r14d, edx                  ; is_set flag
    mov qword [rbp - DFKT_BUF], 0
    mov qword [rbp - DFKT_CNT], 0

    call dict_new
    mov [rbp - DFKT_DICT], rax

    ; Snapshot (hash, key) pairs under source OBJ_LOCK
    OBJ_LOCK rbx
    test r14d, r14d
    jnz .dfkt_src_set
    mov r12, [rbx + PyDictObject.dk_nentries]
    mov r13, [rbx + PyDictObject.entries]
    mov r14d, DICT_ENTRY_SIZE
    jmp .dfkt_src_ready
.dfkt_src_set:
    mov r12, [rbx + PySetObject.capacity]
    mov r13, [rbx + PySetObject.entries]
    mov r14d, SET_ENTRY_SIZE
.dfkt_src_ready:
    test r12, r12
    jz .dfkt_unlock_empty
    mov rdi, r12
    shl rdi, 4
    call ap_malloc
    mov [rbp - DFKT_BUF], rax
    mov r9, rax                    ; write cursor
    xor ecx, ecx                   ; live count
    xor r8d, r8d                   ; index
.dfkt_snap:
    cmp r8, r12
    jge .dfkt_snap_done
    mov rax, r8
    imul rax, r14
    mov r10, [r13 + rax + 8]       ; key Value (offset +8 in both DictEntry and SetEntry)
    test r10, r10
    jz .dfkt_snap_next
    mov r11, [r13 + rax]           ; cached hash (offset +0 in both)
    INCREF_V r10, rdx
    mov [r9], r11
    mov [r9 + 8], r10
    add r9, 16
    inc rcx
.dfkt_snap_next:
    inc r8
    jmp .dfkt_snap
.dfkt_snap_done:
    mov [rbp - DFKT_CNT], rcx
    OBJ_UNLOCK rbx

    test rcx, rcx
    jz .dfkt_free_buf

    mov rbx, [rbp - DFKT_DICT]
    mov rdi, rbx
    mov rsi, rcx
    call dict_reserve

    ; Insert each unique (hash, key) directly into the fresh dict
    mov r12, [rbp - DFKT_BUF]
    mov r13, [rbp - DFKT_CNT]
    mov rax, [rbx + PyDictObject.capacity]
    shr rax, 2
    lea rax, [rax + rax*2]
    cmp r13, rax
    ja .dfkt_no_memory
    xor r14d, r14d
.dfkt_ins_loop:
    cmp r14, r13
    jge .dfkt_ins_done
    mov rax, r14
    shl rax, 4
    mov r8, [r12 + rax]            ; hash
    mov rsi, [r12 + rax + 8]       ; owned key Value (stolen into dict)

    ; Track dict with GC if key or val is trackable
    cmp qword [rbx - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .dfkt_tracked
    push r8
    push rsi
    mov rdi, rbx
    mov rdx, [rbp - DFKT_VAL]
    extern dict_maybe_track
    call dict_maybe_track
    pop rsi
    pop r8
.dfkt_tracked:

    ; Update dk_kind if key is not exact str
    cmp dword [rbx + PyDictObject.dk_kind], 0
    je .dfkt_kind_ok
    V_TEST_PTR rsi, rax
    ja .dfkt_clear_kind
    mov rax, [rsi + PyObject.ob_type]
    extern str_type
    IS_TYPE rax, str_type
    je .dfkt_kind_ok
.dfkt_clear_kind:
    mov dword [rbx + PyDictObject.dk_kind], 0
.dfkt_kind_ok:

    ; Probe dk_indices (guaranteed no duplicates and no tombstones)
    mov r9, [rbx + PyDictObject.dk_indices]
    mov r10, [rbx + PyDictObject.capacity]
    dec r10                        ; mask
    mov r11, r8                    ; perturb = hash
    mov rcx, r8
    and rcx, r10                   ; slot = hash & mask
.dfkt_probe:
    cmp qword [r9 + rcx*8], -1
    je .dfkt_place
    DICT_PROBE_NEXT rcx, r11, r10
    jmp .dfkt_probe
.dfkt_place:
    mov rax, [rbx + PyDictObject.dk_nentries]
    mov [r9 + rcx*8], rax          ; dk_indices[slot] = idx
    inc qword [rbx + PyDictObject.dk_nentries]
    inc qword [rbx + PyDictObject.ob_size]
    imul rax, rax, DICT_ENTRY_SIZE
    add rax, [rbx + PyDictObject.entries]
    mov [rax + DictEntry.hash], r8
    mov [rax + DictEntry.key], rsi ; steal owned ref from snapshot
    mov rdx, [rbp - DFKT_VAL]
    INCREF_V rdx, rcx
    mov [rax + DictEntry.value], rdx
    inc r14
    jmp .dfkt_ins_loop

.dfkt_ins_done:
.dfkt_free_buf:
    mov rdi, [rbp - DFKT_BUF]
    test rdi, rdi
    jz .dfkt_ret
    extern ap_free
    call ap_free
.dfkt_ret:
    mov rax, [rbp - DFKT_DICT]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.dfkt_unlock_empty:
    OBJ_UNLOCK rbx
    jmp .dfkt_ret
.dfkt_no_memory:
    ; The table could not grow.  Give back the keys not stolen, and the dict.
    dec r13
    js .dfkt_keys_given
    mov rax, r13
    shl rax, 4
    mov rdi, [r12 + rax + 8]
    DECREF_V rdi, rax
    jmp .dfkt_no_memory
.dfkt_keys_given:
    mov rdi, rbx
    call obj_decref
    mov qword [rbp - DFKT_DICT], 0
    SET_EXC exc_MemoryError_type, ""
    jmp .dfkt_free_buf
END_FUNC dict_fromkeys_table

;; ============================================================================
;; dict_fromkeys_seq(rdi = exact list/tuple, rsi = val Value,
;;                   edx = 1 if list else 0 if tuple) -> new dict, or 0
;; Fails: 0
;; Presizes the destination dict once and iterates ob_item directly without
;; allocating an iterator object.
;; ============================================================================
DFKS_DICT equ 8
DFKS_VAL  equ 16
DFKS_KEY  equ 24
DFKS_FRAME equ 32               ; + 4 pushes = 64, 16-aligned
DEF_FUNC_LOCAL dict_fromkeys_seq, DFKS_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov r12, rdi                    ; src list/tuple
    mov [rbp - DFKS_VAL], rsi
    mov r14d, edx                   ; is_list

    call dict_new
    mov rbx, rax
    mov [rbp - DFKS_DICT], rax

    test r14d, r14d
    jnz .dfks_list_len
    mov rsi, [r12 + PyTupleObject.ob_size]
    jmp .dfks_have_len
.dfks_list_len:
    OBJ_LOCK r12
    mov rsi, [r12 + PyListObject.ob_size]
    OBJ_UNLOCK r12
.dfks_have_len:
    test rsi, rsi
    jz .dfks_done
    mov rdi, rbx
    call dict_reserve

    test r14d, r14d
    jnz .dfks_list

    ; Exact tuple (immutable)
    mov r13, [r12 + PyTupleObject.ob_size]
    mov r14, [r12 + PyTupleObject.ob_item]
    xor r12d, r12d
.dfks_tup_loop:
    cmp r12, r13
    jae .dfks_done
    mov rdi, rbx
    mov rsi, [r14 + r12*8]
    mov rdx, [rbp - DFKS_VAL]
    call dict_set
    ERR_M1 .dfks_err
    inc r12
    jmp .dfks_tup_loop

.dfks_list:
    xor r13d, r13d
.dfks_list_loop:
    OBJ_LOCK r12
    cmp r13, [r12 + PyListObject.ob_size]
    jge .dfks_list_unlock_done
    mov rax, [r12 + PyListObject.ob_item]
    test rax, rax
    jz .dfks_list_unlock_done
    mov r14, [rax + r13*8]
    INCREF_V r14, rcx
    OBJ_UNLOCK r12
    mov [rbp - DFKS_KEY], r14
    mov rdi, rbx
    mov rsi, r14
    mov rdx, [rbp - DFKS_VAL]
    call dict_set                   ; err: tested after releasing key
    mov r14, rax
    mov rdi, [rbp - DFKS_KEY]
    DECREF_V rdi, rcx
    test r14, r14
    jnz .dfks_err
    inc r13
    jmp .dfks_list_loop

.dfks_list_unlock_done:
    OBJ_UNLOCK r12
.dfks_done:
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.dfks_err:
    mov rdi, rbx
    call obj_decref
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_fromkeys_seq

;; ============================================================================
;; dict_method_popitem(args, nargs) -> (key, value) tuple
;; Fails: 0
;; args[0]=self. Removes and returns last inserted item.
;; ============================================================================
DEF_FUNC dict_method_popitem
    push rbx
    push r12
    push r13
    push r14

    mov rbx, [rdi]          ; self (dict)
    OBJ_LOCK rbx

    ; Check if dict is empty
    cmp qword [rbx + PyDictObject.ob_size], 0
    je .dpopitem_unlock_empty

    mov r12, [rbx + PyDictObject.dk_nentries]
.dpopitem_scan:
    dec r12
    js .dpopitem_unlock_empty
    mov rax, [rbx + PyDictObject.entries]
    imul rcx, r12, DICT_ENTRY_SIZE
    add rax, rcx
    mov r13, [rax + DictEntry.key]      ; a Value; 0 is a hole
    test r13, r13
    jz .dpopitem_scan
    mov r14, [rax + DictEntry.value]
    mov r8, [rax + DictEntry.hash]

    ; Atomically remove entry under OBJ_LOCK (transfer key/value ownership to tuple)
    mov qword [rax + DictEntry.key], 0
    mov qword [rax + DictEntry.value], 0
    mov qword [rax + DictEntry.hash], ENTRY_TOMBSTONE_HASH
    ; Find r12 in dk_indices using its stored hash (pure integer probe, leaf)
    mov r9, [rbx + PyDictObject.capacity]
    dec r9                              ; mask
    mov rcx, r8
    and rcx, r9                         ; slot
    mov r10, [rbx + PyDictObject.dk_indices]
.dpopitem_find_ix:
    cmp [r10 + rcx*8], r12
    je .dpopitem_clear_ix
    DICT_PROBE_NEXT rcx, r8, r9
    jmp .dpopitem_find_ix
.dpopitem_clear_ix:
    mov qword [r10 + rcx*8], DICT_IX_DUMMY
    mov [rbx + PyDictObject.dk_nentries], r12
    dec qword [rbx + PyDictObject.ob_size]
    inc qword [rbx + PyDictObject.dk_tombstones]
    DICT_STAMP_KEYS_VERSION rbx, rax
    OBJ_UNLOCK rbx
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .dpopitem_no_quiesce
    extern ic_read_quiesce
    call ic_read_quiesce
.dpopitem_no_quiesce:

    ; Build (key, value) 2-tuple; owns r13 and r14 directly
    mov edi, 2
    call tuple_new
    mov r9, [rax + PyTupleObject.ob_item]
    mov [r9], r13
    mov [r9 + 8], r14
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dpopitem_unlock_empty:
    OBJ_UNLOCK rbx
.dpopitem_empty:
    SET_EXC exc_KeyError_type, "popitem(): dictionary is empty"
.dpopitem_fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_method_popitem

section .rodata
du_keys_name:   db "keys", 0

section .text

;; ============================================================================
;; dict's subscript dunders, which lived in methods/object.asm
;; ============================================================================

;; dict_method_getitem(rdi = args, rsi = nargs) -> rax = item Value, or 0 on error
DEF_FUNC_BARE dict_method_getitem
    REQUIRE_SELF_BARE dict_type, "__getitem__"
    ; The same guards its two siblings carry.  builtin_func_call validates
    ; neither the count nor the type for these -- add_method_to_dict registers
    ; them with no min or max -- so dict.__getitem__(5, "a") handed the
    ; immediate 5 to dict_get as a pointer and dereferenced it, and
    ; d.__getitem__() read args[1] off the end of the argument array.
    cmp rsi, 2
    jne .ddg_error
    mov rax, [rdi]              ; self
    V_TEST_PTR rax, rcx
    ja .ddg_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_DICT_TYPE rcx, rdx, .ddg_error
    mov rsi, [rdi + ARG1]          ; the key Value
    mov rdi, rax
    jmp dict_subscript
.ddg_error:
    sub rsp, 8                  ; a bare function: align the call
    SET_EXC exc_TypeError_type, "descriptor '__getitem__' requires a 'dict' object"
    add rsp, 8
    xor eax, eax
    ret
END_FUNC dict_method_getitem

;; dict_method_setitem(rdi = args, rsi = nargs) -> rax = None Value, or 0 on error
DEF_FUNC dict_method_setitem
    REQUIRE_SELF dict_type, "__setitem__"
    cmp rsi, 3
    jne .dds_error
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .dds_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_DICT_TYPE rcx, rdx, .dds_error
    mov rsi, [rdi + ARG1]
    mov rdx, [rdi + ARG2]
    mov rdi, rax
    call dict_set
    ERR_M1 .dds_fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.dds_error:
    SET_EXC exc_TypeError_type, "object does not support item assignment"
.dds_fail:
    xor eax, eax
    leave
    ret
END_FUNC dict_method_setitem

;; dict_method_delitem(rdi = args, rsi = nargs) -> rax = None Value, or 0 on error
DEF_FUNC dict_method_delitem
    REQUIRE_SELF dict_type, "__delitem__"
    cmp rsi, 2
    jne .ddd_error
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .ddd_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_DICT_TYPE rcx, rdx, .ddd_error
    mov rsi, [rdi + ARG1]
    mov rdi, rax
    call dict_del
    ERR_M1 .ddd_fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.ddd_error:
    SET_EXC exc_TypeError_type, "object does not support item deletion"
.ddd_fail:
    xor eax, eax
    leave
    ret
END_FUNC dict_method_delitem

;; dict_method_contains(rdi = args, rsi = nargs) -> rax = bool Value, or 0 on error
;; Calls dict_contains directly so dict subclasses overriding __contains__ can
;; delegate to dict.__contains__(self, key) without recursing through sq_contains.
;; Fails: 0
global dict_method_contains
DEF_FUNC dict_method_contains
    REQUIRE_SELF dict_type, "__contains__"
    cmp rsi, 2
    jne .ddc_error
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .ddc_error
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_DICT_TYPE rcx, rdx, .ddc_error
    mov rsi, [rdi + ARG1]
    mov rdi, rax
    extern dict_contains
    call dict_contains
    movsxd rax, eax
    ERR_M1 .ddc_fail
    test eax, eax
    jz .ddc_false
    RET_TRUE
    leave
    ret
.ddc_false:
    RET_FALSE
    leave
    ret
.ddc_error:
    SET_EXC exc_TypeError_type, "descriptor '__contains__' requires a 'dict' object"
.ddc_fail:
    RET_NULL
    leave
    ret
END_FUNC dict_method_contains
