; pyo/dict/ops.asm - dict binary merge (|, |=) and equality comparison
;
; Companion to pyo/dict/dict.asm (hash table core) and pyo/dict/views.asm.
; Owns dict_nb_or, dict_nb_ior, and dict_richcompare.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern dict_type
extern dict_tp_iter
extern dict_new
extern dict_copy_shallow
extern dict_reserve
extern dict_set
extern dict_get
extern dict_method_update
extern obj_decref
extern obj_richcompare_bool
extern set_exception
extern recursion_limit
extern exc_RecursionError_type

section .text

;; ============================================================================
;; dict_nb_or(rdi = left Value, rsi = right Value) -> rax = new dict (or 0)
;; Returns: owned
;; Merge two dicts (left | right). Right overrides left.
;; ============================================================================
DNO_LEFT  equ 8
DNO_RIGHT equ 16
DNO_NEW   equ 24
DNO_I     equ 32            ; entry index, across the calls
DNO_KEY   equ 40            ; the entry's key, owned until released
DNO_VAL   equ 48            ; ...and its value
DNO_RC    equ 56            ; dict_set's answer
DNO_ARGS  equ 72            ; 2-slot args array for dict_method_update (rbp-72, rbp-64)
DNO_FRAME equ 80            ; + 0 pushes = 80, 16-aligned

DEF_FUNC dict_nb_or, DNO_FRAME
    ; Both operands of `|` must be dicts; decline non-dicts with NULL so the
    ; binary protocol can still try a user class's __ror__.
    V_TEST_PTR rdi, rax         ; ja == not a pointer, so not a dict either
    ja .nb_or_decline
    V_TEST_PTR rsi, rax
    ja .nb_or_decline
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .nb_or_decline
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .nb_or_decline
    mov [rbp - DNO_LEFT], rdi       ; left dict
    mov [rbp - DNO_RIGHT], rsi      ; right dict

    ; Dicts inheriting dict.__iter__ clone directly; dict subclasses overriding
    ; __iter__ (e.g. OrderedDict) go through dict_method_update to honor their
    ; iteration order.
    mov rax, [rdi + PyObject.ob_type]
    CMP_SYM qword [rax + PyTypeObject.tp_iter], dict_tp_iter
    jne .dno_left_subclass
    call dict_copy_shallow
    ERR_NULL .nb_or_decline
    mov [rbp - DNO_NEW], rax
    jmp .dno_check_right

.dno_left_subclass:
    call dict_new
    mov [rbp - DNO_NEW], rax
    mov [rbp - DNO_ARGS], rax
    mov rcx, [rbp - DNO_LEFT]
    mov [rbp - DNO_ARGS + 8], rcx
    lea rdi, [rbp - DNO_ARGS]
    mov esi, 2
    call dict_method_update
    ERR_NULL .dno_raised
    DECREF_V rax, rcx

.dno_check_right:
    mov rsi, [rbp - DNO_RIGHT]
    mov rax, [rsi + PyObject.ob_type]
    CMP_SYM qword [rax + PyTypeObject.tp_iter], dict_tp_iter
    jne .dno_right_subclass

    ; Then room for the right half in one go, so the merge cannot rebuild
    ; the table underneath itself.
    mov rdi, [rbp - DNO_NEW]
    mov rsi, [rsi + PyDictObject.ob_size]
    call dict_reserve
    jmp .dno_copy_right_start

.dno_right_subclass:
    mov rax, [rbp - DNO_NEW]
    mov [rbp - DNO_ARGS], rax
    mov [rbp - DNO_ARGS + 8], rsi
    lea rdi, [rbp - DNO_ARGS]
    mov esi, 2
    call dict_method_update
    ERR_NULL .dno_raised
    DECREF_V rax, rcx
    jmp .dno_done

.dno_copy_right_start:
    ; Single-threaded fast prefix: reuse right's cached hashes without dict_set.
    mov rdi, [rbp - DNO_NEW]
    mov rsi, [rbp - DNO_RIGHT]
    extern dict_merge_fast_st
    call dict_merge_fast_st
    mov rcx, rax
.dno_copy_right:
    mov rdi, [rbp - DNO_RIGHT]
    OBJ_LOCK rdi
    cmp rcx, [rdi + PyDictObject.dk_nentries]
    jge .dno_unlock_done

    imul rax, rcx, DICT_ENTRY_SIZE
    add rax, [rdi + PyDictObject.entries]
    mov rsi, [rax + DictEntry.key]
    test rsi, rsi                        ; occupied?
    jz .dno_unlock_next
    mov rdx, [rax + DictEntry.value]
    INCREF_V rsi, r8
    INCREF_V rdx, r8
    OBJ_UNLOCK rdi

    mov [rbp - DNO_I], rcx
    mov [rbp - DNO_KEY], rsi
    mov [rbp - DNO_VAL], rdx
    mov rdi, [rbp - DNO_NEW]
    call dict_set               ; err: tested below after releasing key/val
    mov [rbp - DNO_RC], rax
    mov rdi, [rbp - DNO_VAL]
    DECREF_V rdi, rcx
    mov rdi, [rbp - DNO_KEY]
    DECREF_V rdi, rcx
    mov rcx, [rbp - DNO_I]
    cmp qword [rbp - DNO_RC], 0
    jne .dno_raised
    inc rcx
    jmp .dno_copy_right

.dno_unlock_next:
    OBJ_UNLOCK rdi
    inc rcx
    jmp .dno_copy_right
.dno_unlock_done:
    OBJ_UNLOCK rdi

.dno_done:
    mov rax, [rbp - DNO_NEW]
    leave
    ret
.dno_raised:
    ; A key's __eq__ raised while the right side was copied in.
    mov rdi, [rbp - DNO_NEW]
    call obj_decref
.nb_or_decline:
    xor eax, eax                ; NULL Value = NotImplemented
    leave
    ret
END_FUNC dict_nb_or

;; ============================================================================
;; dict_nb_ior(rdi = left Value, rsi = right Value) -> rax = left dict (or 0)
;; Returns: owned
;; In-place merge (|=). Accepts dict or any mapping/iterable accepted by update.
;; Fails: 0?
;; ============================================================================
DIO_LEFT  equ 8
DIO_RIGHT equ 16
DIO_ARGS  equ 32       ; args[0] at rbp-32, args[1] at rbp-24
DIO_I     equ 40       ; entry index, across the calls
DIO_KEY   equ 48       ; the entry's key, owned until released
DIO_VAL   equ 56       ; ...and its value
DIO_RC    equ 64       ; dict_set's answer
DIO_FRAME equ 64       ; + 0 pushes = 64, 16-aligned

DEF_FUNC dict_nb_ior, DIO_FRAME
    ; The LEFT operand must be a dict; the right can be anything dict.update
    ; takes -- a mapping, something with keys(), or an iterable of pairs.
    V_TEST_PTR rdi, rax         ; ja == not a pointer, so not a dict either
    ja .nb_ior_decline
    V_TEST_PTR rsi, rax
    ja .nb_ior_other
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .nb_ior_decline
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .nb_ior_other
    lea rcx, [rel dict_tp_iter]
    cmp [rax + PyTypeObject.tp_iter], rcx
    jne .nb_ior_other
    mov [rbp - DIO_LEFT], rdi       ; left dict
    mov [rbp - DIO_RIGHT], rsi      ; right dict

    ; Room for the whole right half first, then merge fast prefix + tail.
    mov rdi, [rbp - DIO_LEFT]
    mov rsi, [rbp - DIO_RIGHT]
    mov rsi, [rsi + PyDictObject.ob_size]
    call dict_reserve
    mov rdi, [rbp - DIO_LEFT]
    mov rsi, [rbp - DIO_RIGHT]
    call dict_merge_fast_st
    mov rcx, rax
.dio_loop:
    mov rdi, [rbp - DIO_RIGHT]
    OBJ_LOCK rdi
    cmp rcx, [rdi + PyDictObject.dk_nentries]
    jge .dio_unlock_done

    imul rax, rcx, DICT_ENTRY_SIZE
    add rax, [rdi + PyDictObject.entries]
    mov rsi, [rax + DictEntry.key]
    test rsi, rsi                        ; occupied?
    jz .dio_unlock_next
    mov rdx, [rax + DictEntry.value]
    INCREF_V rsi, r8
    INCREF_V rdx, r8
    OBJ_UNLOCK rdi

    mov [rbp - DIO_I], rcx
    mov [rbp - DIO_KEY], rsi
    mov [rbp - DIO_VAL], rdx
    mov rdi, [rbp - DIO_LEFT]
    call dict_set               ; err: tested below after releasing key/val
    mov [rbp - DIO_RC], rax
    mov rdi, [rbp - DIO_VAL]
    DECREF_V rdi, rcx
    mov rdi, [rbp - DIO_KEY]
    DECREF_V rdi, rcx
    mov rcx, [rbp - DIO_I]
    cmp qword [rbp - DIO_RC], 0
    jne .nb_ior_failed
    inc rcx
    jmp .dio_loop

.dio_unlock_next:
    OBJ_UNLOCK rdi
    inc rcx
    jmp .dio_loop
.dio_unlock_done:
    OBJ_UNLOCK rdi

.dio_done:
    ; Return left dict with INCREF (caller will DECREF both operands)
    mov rax, [rbp - DIO_LEFT]
    INCREF rax
    leave
    ret
.nb_ior_other:
    ; Anything else goes through dict.update, which already accepts a mapping,
    ; the keys() protocol, or an iterable of key/value pairs.
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .nb_ior_decline
    mov [rbp - DIO_LEFT], rdi
    mov [rbp - DIO_ARGS], rdi
    mov [rbp - DIO_ARGS + 8], rsi
    lea rdi, [rbp - DIO_ARGS]
    mov esi, 2
    call dict_method_update
    ERR_NULL .nb_ior_failed     ; update raised: 0 WITH it pending is a failure
    DECREF_V rax, rcx           ; update answers None
    mov rax, [rbp - DIO_LEFT]
    INCREF rax
    leave
    ret

.nb_ior_failed:
    xor eax, eax
    xor edx, edx
    leave
    ret

.nb_ior_decline:
    xor eax, eax                ; NULL Value = NotImplemented
    leave
    ret
END_FUNC dict_nb_ior

;; ============================================================================
;; dict_richcompare(rdi = left Value, rsi = right Value, edx = op) -> rax = Value
;; Returns: owned
;;
;; Only supports Py_EQ (2) and Py_NE (3).
;; Two dicts are equal if they have the same size and all key-value pairs match.
;; Fails: 0?
;; ============================================================================
DRC_LEFT  equ 8
DRC_RIGHT equ 16
DRC_OP    equ 24
DRC_LVAL  equ 32            ; the left value, held for the turn
DRC_RVAL  equ 40            ; the right value, held for the turn
DRC_KEY   equ 48            ; the key, held for the turn
DRC_IDX   equ 56
DRC_RES   equ 64            ; the comparison's verdict, across the releases
DRC_FRAME equ 80            ; + 0 pushes = 80

DEF_FUNC dict_richcompare
    C_RECURSION_ENTER .drc_too_deep
    call dict_richcompare_inner
    C_RECURSION_LEAVE
    leave
    ret
.drc_too_deep:
    C_RECURSION_LEAVE
    SET_EXC exc_RecursionError_type, "maximum recursion depth exceeded in comparison"
    leave
    ret                         ; rax = 0, with it pending
END_FUNC dict_richcompare

;; dict_richcompare_inner(the same arguments) -> rax = Value
;; The comparison itself; the wrapper above only bounds the recursion.
DEF_FUNC_LOCAL dict_richcompare_inner, DRC_FRAME
    ; rdi = left Value, rsi = right Value, edx = op (PY_EQ=2, PY_NE=3)
    mov [rbp - DRC_LEFT], rdi
    mov [rbp - DRC_RIGHT], rsi
    mov [rbp - DRC_OP], edx

    ; Admit dict subclasses as well (matching CPython's PyDict_Check).
    V_TEST_PTR rsi, rcx
    ja .drc_not_impl
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, dict_type
    je .drc_right_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .drc_not_impl
.drc_right_ok:

    ; Only handle EQ (2) and NE (3)
    cmp edx, 2
    je .drc_do_eq
    cmp edx, 3
    je .drc_do_eq

.drc_not_impl:
    ; Unsupported op — return NotImplemented (NULL)
    RET_NULL
    leave
    ret

.drc_do_eq:
    ; Compare sizes
    mov rdi, [rbp - DRC_LEFT]
    mov rsi, [rbp - DRC_RIGHT]
    mov rax, [rdi + PyDictObject.ob_size]
    mov rcx, [rsi + PyDictObject.ob_size]
    cmp rax, rcx
    jne .drc_not_equal

    ; Same size — check all key-value pairs from left exist in right with same
    ; value. Fast single-threaded prefix probes right directly with left's
    ; cached DictEntry.hash and compares identical non-float values inline,
    ; falling back to the general locked + owned-ref path on any non-trivial entry.
    mov qword [rbp - DRC_IDX], 0
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    jne .drc_loop
    mov r8, [rdi + PyDictObject.entries]
    mov r9, [rdi + PyDictObject.dk_nentries]
    test r9, r9
    jz .drc_equal
    mov r10, [rsi + PyDictObject.dk_indices]
    mov r11, [rsi + PyDictObject.entries]
    mov rcx, [rsi + PyDictObject.capacity]
    dec rcx                         ; right mask
    xor edx, edx                    ; index into left->entries
.drc_fast_loop:
    cmp rdx, r9
    jae .drc_equal
    mov rax, [r8 + DictEntry.key]
    test rax, rax
    jz .drc_fast_next
    ; Probe right->dk_indices with cached hash for an exact key identity hit.
    push rdx
    push rcx
    mov rdi, [r8 + DictEntry.hash]  ; hash
    mov rsi, rdi                    ; perturb
    and rdi, rcx                    ; slot
.drc_fast_probe:
    mov rdx, [r10 + rdi*8]
    cmp rdx, DICT_IX_EMPTY
    je .drc_fast_miss
    cmp rdx, DICT_IX_DUMMY
    je .drc_fast_pnext
    lea rdx, [rdx + rdx*2]
    cmp [r11 + rdx*8 + DictEntry.key], rax
    je .drc_fast_hit
    mov rdx, [r11 + rdx*8 + DictEntry.hash]
    cmp rdx, [r8 + DictEntry.hash]
    je .drc_fast_fallback           ; same hash, distinct key -> general path
.drc_fast_pnext:
    DICT_PROBE_NEXT rdi, rsi, rcx
    jmp .drc_fast_probe
.drc_fast_miss:
    ; Key is not in right if exact key equality is identity-complete (int imm).
    V_IS_INT rax, rdi
    jb .drc_fast_fallback
    pop rcx
    pop rdx
    jmp .drc_not_equal
.drc_fast_hit:
    mov rdi, [r8 + DictEntry.value]
    mov rsi, [r11 + rdx*8 + DictEntry.value]
    cmp rdi, rsi
    jne .drc_fast_fallback
    ; Identical 64-bit Values: equal unless float NaN.
    V_IS_FLOAT rdi, rax
    jb .drc_fast_fallback
    pop rcx
    pop rdx
.drc_fast_next:
    add r8, DICT_ENTRY_SIZE
    inc rdx
    jmp .drc_fast_loop
.drc_fast_fallback:
    pop rcx
    pop rdx
    mov [rbp - DRC_IDX], rdx

.drc_loop:
    mov rdi, [rbp - DRC_LEFT]
    OBJ_LOCK rdi
    mov rax, [rbp - DRC_IDX]
    cmp rax, [rdi + PyDictObject.dk_nentries]
    jge .drc_unlock_equal
    mov rcx, [rdi + PyDictObject.entries]
    test rcx, rcx
    jz .drc_unlock_equal            ; emptied under us: nothing left to walk
    imul rax, rax, DICT_ENTRY_SIZE
    add rax, rcx

    ; Occupied? An empty slot and a tombstone both have a NULL key.
    mov rsi, [rax + DictEntry.key]
    test rsi, rsi
    jz .drc_unlock_next

    ; Hold the key and the left value for the turn.
    mov [rbp - DRC_KEY], rsi
    INCREF_V rsi, rcx
    mov r11, [rax + DictEntry.value]
    mov [rbp - DRC_LVAL], r11
    INCREF_V r11, rax
    OBJ_UNLOCK rdi

    ; Look the key up in the right dict (dict_get returns an owned Value or 0).
    mov rdi, [rbp - DRC_RIGHT]
    mov rsi, [rbp - DRC_KEY]
    call dict_get
    ERR_PENDING .drc_lookup_raised
    mov [rbp - DRC_RVAL], rax
    test rax, rax
    jz .drc_not_equal_rel           ; key not in right

    ; Compare values with Python equality via obj_richcompare_bool.
    mov rdi, [rbp - DRC_LVAL]
    mov rsi, [rbp - DRC_RVAL]
    mov edx, 2                      ; PY_EQ
    call obj_richcompare_bool   ; err: -1 handled by caller

    ; Release the turn's references before acting on the answer.
    mov [rbp - DRC_RES], eax
    mov rdi, [rbp - DRC_KEY]
    DECREF_V rdi, rax
    mov rdi, [rbp - DRC_LVAL]
    DECREF_V rdi, rax
    mov rdi, [rbp - DRC_RVAL]
    DECREF_V rdi, rax

    mov eax, [rbp - DRC_RES]
    test eax, eax
    js .drc_raised                  ; -1: the comparison raised
    jz .drc_not_equal
    jmp .drc_next

.drc_unlock_next:
    OBJ_UNLOCK rdi
.drc_next:
    inc qword [rbp - DRC_IDX]
    jmp .drc_loop

.drc_not_equal_rel:
    mov rdi, [rbp - DRC_KEY]
    DECREF_V rdi, rax
    mov rdi, [rbp - DRC_LVAL]
    DECREF_V rdi, rax
    jmp .drc_not_equal

.drc_lookup_raised:
    mov rdi, [rbp - DRC_KEY]
    DECREF_V rdi, rax
    mov rdi, [rbp - DRC_LVAL]
    DECREF_V rdi, rax
.drc_raised:
    RET_NULL
    leave
    ret

.drc_not_equal:
    cmp dword [rbp - DRC_OP], 3     ; NE?
    je .drc_ret_true
    xor eax, eax                    ; False
    RET_BOOL_RAX
    leave
    ret

.drc_unlock_equal:
    OBJ_UNLOCK rdi
.drc_equal:
    cmp dword [rbp - DRC_OP], 3     ; NE?
    je .drc_ret_false
.drc_ret_true:
    mov eax, 1                      ; True
    RET_BOOL_RAX
    leave
    ret

.drc_ret_false:
    xor eax, eax                    ; False
    RET_BOOL_RAX
    leave
    ret
END_FUNC dict_richcompare_inner
