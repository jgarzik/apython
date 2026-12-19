; pyo/dict.asm - Dict type implementation
; Open-addressing hash table with perturbation probing

%include "opcodes.inc"
%include "macros.inc"
%include "object.inc"

extern exc_MemoryError_type
extern mem_has
extern obj_richcompare_bool
extern ap_malloc
extern gc_alloc
extern iter_traverse_one
extern iter_clear_one
extern gc_track
extern gc_dealloc
extern ap_free
extern ap_memcmp
extern obj_hash
extern obj_decref
extern str_type
extern str_hash
extern obj_incref
extern type_type
extern tuple_type

;; ============================================================================
;; dict_ver_refill() -> rax = first version of a fresh 4096-version block
;; ABI: preserve
;; Clobbers: rax
;; ============================================================================
global dict_ver_refill
DEF_FUNC_BARE dict_ver_refill
    mov eax, 0x1000
    lock xadd [rel dict_version_clock], rax
    inc rax
    mov [gs:ThreadState.ts_dict_ver], rax
    ret
END_FUNC dict_ver_refill

; Initial capacity (must be power of 2)
; DICT_INIT_CAP now lives in object.inc, shared with the subclass path

; Tombstone marker for deleted dict entries.
; When an entry is deleted, key_tag is set to this value so that
; linear probing continues past it (instead of stopping as at empty slots).
; Must never match a valid tag value.

;; ============================================================================
;; dict_new() -> PyDictObject*
;; Allocate a new empty dict with initial capacity 8
;; ============================================================================
DEF_FUNC dict_new, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    ; Header
    mov edi, PyDictObject_size
    lea rsi, [rel dict_type]
    call gc_alloc
    mov rbx, rax
    mov qword [rbx + PyDictObject.ob_size], 0
    DICT_STAMP_KEYS_VERSION rbx, rax
    mov qword [rbx + PyDictObject.dk_tombstones], 0
    mov qword [rbx + PyDictObject.dk_nentries], 0
    mov dword [rbx + PyDictObject.dk_kind], 1   ; vacuously all-str
    mov dword [rbx + PyDictObject.dk_flags], 0

    ; The shared empty table: no allocation, and the first insert resizes
    ; away from it before it can write anything.
    mov qword [rbx + PyDictObject.capacity], 1
    lea rax, [rel dict_empty_entries]
    mov [rbx + PyDictObject.entries], rax
    lea rax, [rel dict_empty_indices]
    mov [rbx + PyDictObject.dk_indices], rax

    ; NOT tracked yet.  A dict whose contents are all untrackable cannot be
    ; part of a cycle, and CPython does not track one: `gc.is_tracked({})` is
    ; False there and was True here.  dict_maybe_track puts it in a
    ; generation the moment something trackable goes in, which is the only
    ; way it can become part of one.
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dict_new

;; ============================================================================
;; dict_new_from_const_keys(rdi = keys tuple, rsi = vals Value*, rdx = count)
;;   -> rax = new PyDictObject*, or 0 on error
;; Fails: 0
;;
;; Fast constructor for BUILD_CONST_KEY_MAP. Steals all `count` references from
;; `vals[0..count-1]` (including releasing unstolen values on failure).
;; Allocates the right capacity once and inserts exact-str keys directly via
;; cached ob_hash without dict_reserve/dict_set_impl/OBJ_LOCK; falls back to
;; dict_set_steal_v on non-str keys or duplicate/colliding hashes.
;; ============================================================================
DNCK_KEYS  equ 8
DNCK_VALS  equ 16
DNCK_CNT   equ 24
DNCK_TRACK equ 32
DNCK_FRAME equ 40               ; + 5 pushes = 80, 16-aligned
global dict_new_from_const_keys
DEF_FUNC dict_new_from_const_keys, DNCK_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    test rdx, rdx
    jz .dnck_empty

    mov rax, [rdi + PyTupleObject.ob_item]
    mov [rbp - DNCK_KEYS], rax
    mov [rbp - DNCK_VALS], rsi
    mov [rbp - DNCK_CNT], rdx
    mov qword [rbp - DNCK_TRACK], 0

    ; Compute power-of-2 capacity >= DICT_INIT_CAP where count <= cap * 3 / 4.
    mov r12d, DICT_INIT_CAP
.dnck_cap:
    mov rax, r12
    shr rax, 2
    lea rax, [rax + rax*2]
    cmp rdx, rax
    jbe .dnck_alloc
    shl r12, 1
    jmp .dnck_cap

.dnck_alloc:
    mov edi, PyDictObject_size
    lea rsi, [rel dict_type]
    call gc_alloc
    mov rbx, rax
    mov qword [rbx + PyDictObject.ob_size], 0
    DICT_STAMP_KEYS_VERSION rbx, rax
    mov qword [rbx + PyDictObject.dk_tombstones], 0
    mov qword [rbx + PyDictObject.dk_nentries], 0
    mov dword [rbx + PyDictObject.dk_kind], 1
    mov dword [rbx + PyDictObject.dk_flags], 0

    mov rdi, rbx
    mov rsi, r12
    call dict_alloc_tables

    mov r13, [rbp - DNCK_CNT]
    mov r14, r12
    dec r14                         ; mask = cap - 1
    mov r8, [rbx + PyDictObject.dk_indices]
    mov r9, [rbx + PyDictObject.entries]
    mov r10, [rbp - DNCK_KEYS]
    mov r11, [rbp - DNCK_VALS]
    xor r15d, r15d                  ; index i = 0..count-1
    mov r12, r9                     ; entry_ptr = &entries[i]

.dnck_loop:
    cmp r15, r13
    jae .dnck_fast_done
    mov rsi, [r10 + r15*8]          ; key (borrowed from keys tuple)
    V_TEST_PTR rsi, rax
    ja .dnck_fallback
    IS_OBJ_TYPE rsi, str_type
    jne .dnck_fallback
    mov rdx, [rsi + PyStrObject.ob_hash]
    cmp rdx, -1
    je .dnck_hash_key
.dnck_have_hash:
    mov rcx, rdx
    mov rdi, rdx
    and rcx, r14
.dnck_probe:
    mov rax, [r8 + rcx*8]
    test rax, rax
    js .dnck_insert
    lea rax, [rax + rax*2]
    cmp rdx, [r9 + rax*8 + DictEntry.hash]
    je .dnck_fallback               ; duplicate key or hash collision
    DICT_PROBE_NEXT rcx, rdi, r14
    jmp .dnck_probe

.dnck_hash_key:
    push r8
    push r9
    push r10
    push r11
    mov rdi, rsi
    call str_hash                   ; caches ob_hash on exact str, never fails
    mov rdx, rax
    pop r11
    pop r10
    pop r9
    pop r8
    mov rsi, [r10 + r15*8]
    jmp .dnck_have_hash

.dnck_insert:
    mov [r8 + rcx*8], r15
    mov [r12 + DictEntry.hash], rdx
    mov [r12 + DictEntry.key], rsi
    INCREF_OBJ rsi, rax
    mov rax, [r11 + r15*8]          ; value (stolen from stack)
    mov [r12 + DictEntry.value], rax
    ; Track whether any value is GC-trackable (skip once already marked).
    cmp qword [rbp - DNCK_TRACK], 0
    jne .dnck_next
    V_TEST_PTR rax, rcx
    ja .dnck_next
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .dnck_next
    IS_TYPE rcx, tuple_type
    jne .dnck_mark_track
    cmp qword [rax - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    je .dnck_next
.dnck_mark_track:
    mov qword [rbp - DNCK_TRACK], 1
.dnck_next:
    inc r15
    add r12, DICT_ENTRY_SIZE
    jmp .dnck_loop

.dnck_fast_done:
    mov [rbx + PyDictObject.ob_size], r13
    mov [rbx + PyDictObject.dk_nentries], r13
    cmp qword [rbp - DNCK_TRACK], 0
    je .dnck_ret_ok
    mov rdi, rbx
    call gc_track
.dnck_ret_ok:
    mov rax, rbx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dnck_empty:
    call dict_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dnck_fallback:
    ; Commit prefix 0..r15-1 and finish r15..r13-1 via dict_set_steal_v.
    mov [rbx + PyDictObject.ob_size], r15
    mov [rbx + PyDictObject.dk_nentries], r15
    cmp qword [rbp - DNCK_TRACK], 0
    je .dnck_fb_loop
    mov rdi, rbx
    call gc_track
.dnck_fb_loop:
    cmp r15, r13
    jae .dnck_ret_ok
    mov rdi, rbx
    mov rax, [rbp - DNCK_KEYS]
    mov rsi, [rax + r15*8]
    mov rax, [rbp - DNCK_VALS]
    mov rdx, [rax + r15*8]
    call dict_set_steal_v
    ERR_M1 .dnck_fb_fail
    inc r15
    jmp .dnck_fb_loop

.dnck_fb_fail:
    ; Release unstolen values r15..r13-1 and the partial dict.
    mov r12, [rbp - DNCK_VALS]
.dnck_fail_loop:
    cmp r15, r13
    jae .dnck_fail_done
    mov rdi, [r12 + r15*8]
    DECREF_V rdi, rsi
    inc r15
    jmp .dnck_fail_loop
.dnck_fail_done:
    mov rdi, rbx
    call obj_decref
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_new_from_const_keys

;; ============================================================================
;; dict_copy_shallow(rdi = src dict) -> rax = a new dict, or 0
;;
;; BOTH TABLES ARE CLONED, not re-inserted.  The copy takes the source's
;; capacity, so the sparse index array transfers as it stands and not one key
;; is hashed or probed; the dense array is memcpy'd up to its high-water mark,
;; holes and all, which is what keeps the index array's dummies pointing at
;; the right slots and keeps insertion order.  CPython's clone_combined_dict_keys.
;;
;; Cloning takes one ap_memcpy per table and one pass bumping refcounts on
;; live entries, avoiding per-entry hashing, probing, and version bumps.
;;
;; The copy holds exactly what the source holds, so a NON-EMPTY one is
;; collector-tracked exactly when the source is and the bit needs no
;; re-derivation.  An EMPTY source yields an untracked copy however the source
;; itself is marked, which is CPython's answer as well -- PyDict_Copy returns a
;; plain PyDict_New() when ma_used is 0.  The two come apart because clear()
;; does not untrack: `d = {1: []}; d.clear()` leaves a dict that is still in a
;; generation and holds nothing, and a copy of it holds nothing either, so it
;; cannot be part of a cycle and there is nothing for the collector to walk.
;;
;; dict.copy() is this, and so is the namespace copy type_from_parts makes:
;; a class must not keep the caller's dict as its tp_dict, or `ns['x'] = 1`
;; after `type(n, b, ns)` would edit the live class.
;; ============================================================================
extern dict_clone_tables
DEF_FUNC dict_copy_shallow, 8   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi                ; src
    call dict_new
    test rax, rax
    jz .dcs_out
    mov r12, rax                ; dst

    ; An empty source needs no table at all: the shared one is already right.
    ; This also skips the tracking below, deliberately -- see the docblock.
    OBJ_LOCK rbx
    cmp qword [rbx + PyDictObject.ob_size], 0
    je .dcs_unlock_done

    mov rdi, r12
    mov rsi, rbx
    call dict_clone_tables      ; eax = 1 iff src is GC-tracked
    mov r13d, eax
    mov dword [r12 + PyDictObject.dk_flags], 0
    OBJ_UNLOCK rbx
    test r13d, r13d
    jz .dcs_done
    mov rdi, r12
    call gc_track
    jmp .dcs_done

.dcs_unlock_done:
    OBJ_UNLOCK rbx
.dcs_done:
    mov rax, r12
.dcs_out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_copy_shallow

;; ============================================================================
;; dict_release_tables(rdi = dict) -> void
;;
;; Point the dict back at the shared empty table, releasing whatever it owned
;; (matching CPython's dict_clear pointing ma_keys at Py_EMPTY_KEYS instead of
;; zeroing and retaining an oversized allocation).
;; ============================================================================
DEF_FUNC dict_release_tables, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyDictObject.entries]
    lea rax, [rel dict_empty_entries]
    cmp rdi, rax
    je .drt_done                        ; already shared; nothing to release
    call ap_free
    mov rdi, [rbx + PyDictObject.dk_indices]
    call ap_free
    inc qword [rbx + PyDictObject.dk_resizes]
    mov qword [rbx + PyDictObject.capacity], 1
    mov dword [rbx + PyDictObject.dk_kind], 1   ; no keys left to disprove it
    lea rax, [rel dict_empty_entries]
    mov [rbx + PyDictObject.entries], rax
    lea rax, [rel dict_empty_indices]
    mov [rbx + PyDictObject.dk_indices], rax
.drt_done:
    pop rbx
    leave
    ret
END_FUNC dict_release_tables

;; ============================================================================
;; dict_clear_all(rdi = dict) -> void
;; Empty a dict and release everything it held.
;;
;; The tables are DETACHED first, and only then walked.  Releasing a value runs
;; its __del__, which is arbitrary Python and may call clear() on this same
;; dict -- and a second call that still found these entries installed released
;; every one of them a second time, freeing objects the first call was in the
;; middle of.  CPython's PyDict_Clear installs the empty table before it drops
;; a single reference, for exactly this reason.  Nothing hands out a pointer to
;; the detached table, so the walk below needs no re-reading and no clearing.
;; ============================================================================
DCA_BASE    equ 8              ; the detached entry array, to free
DCA_CUR     equ 16             ; the cursor into it
DCA_INDICES equ 24             ; the detached index array, to free
DCA_COUNT   equ 32
DCA_VAL     equ 40
DCA_FRAME   equ 56             ; + 1 push = 64, 16-aligned
DEF_FUNC dict_clear_all, DCA_FRAME
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx

    mov rax, [rbx + PyDictObject.entries]
    mov rcx, [rbx + PyDictObject.dk_indices]
    mov rdx, [rbx + PyDictObject.capacity]
    mov [rbp - DCA_BASE], rax
    mov [rbp - DCA_CUR], rax
    mov [rbp - DCA_INDICES], rcx
    mov [rbp - DCA_COUNT], rdx

    lea rcx, [rel dict_empty_entries]
    cmp rax, rcx
    jne .dca_detach
    ; Already sharing the empty table: nothing of ours to release or free.
    mov qword [rbp - DCA_BASE], 0
    mov qword [rbp - DCA_COUNT], 0
    jmp .dca_reset

.dca_detach:
    mov qword [rbx + PyDictObject.dk_nentries], 0
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .dca_no_quiesce
    extern ic_read_quiesce
    call ic_read_quiesce
.dca_no_quiesce:
    lea rcx, [rel dict_empty_entries]
    mov [rbx + PyDictObject.entries], rcx
    lea rcx, [rel dict_empty_indices]
    mov [rbx + PyDictObject.dk_indices], rcx
    inc qword [rbx + PyDictObject.dk_resizes]
    mov qword [rbx + PyDictObject.capacity], 1
    mov dword [rbx + PyDictObject.dk_kind], 1   ; no keys left to disprove it

.dca_reset:
    cmp qword [rbx + PyDictObject.ob_size], 0
    je .dca_unlock_no_stamp
    mov qword [rbx + PyDictObject.ob_size], 0
    mov qword [rbx + PyDictObject.dk_nentries], 0
    mov qword [rbx + PyDictObject.dk_tombstones], 0
    DICT_STAMP_KEYS_VERSION rbx, rax
.dca_unlock_no_stamp:
    OBJ_UNLOCK rbx

.dca_loop:
    cmp qword [rbp - DCA_COUNT], 0
    je .dca_free
    dec qword [rbp - DCA_COUNT]
    mov rax, [rbp - DCA_CUR]
    mov rdi, [rax + DictEntry.key]
    test rdi, rdi
    jz .dca_next                    ; empty slot or tombstone
    mov rcx, [rax + DictEntry.value]
    mov [rbp - DCA_VAL], rcx
    DECREF_V rdi, rax
    mov rdi, [rbp - DCA_VAL]
    DECREF_V rdi, rax
.dca_next:
    add qword [rbp - DCA_CUR], DICT_ENTRY_SIZE
    jmp .dca_loop

.dca_free:
    cmp qword [rbp - DCA_BASE], 0
    je .dca_done
    mov rdi, [rbp - DCA_BASE]
    call ap_free
    mov rdi, [rbp - DCA_INDICES]
    call ap_free
.dca_done:
    pop rbx
    leave
    ret
END_FUNC dict_clear_all

;; ============================================================================
;; dict_alloc_tables(rdi=dict, rsi=capacity) -> void
;; Allocates the dense entry array (zeroed, so the unused tail reads as empty)
;; and the sparse index array (all DICT_IX_EMPTY).  Sets .capacity.
;; ============================================================================
DEF_FUNC dict_alloc_tables
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    inc qword [rbx + PyDictObject.dk_resizes]
    mov [rbx + PyDictObject.capacity], r12

    ; dense entries, zero-filled (capacity is a power of 2 >= 8, so
    ; capacity * DICT_ENTRY_SIZE is a multiple of 64 bytes).
    imul rdi, r12, DICT_ENTRY_SIZE
    call ap_malloc
    mov [rbx + PyDictObject.entries], rax
    imul rcx, r12, DICT_ENTRY_SIZE
    pxor xmm0, xmm0
    mov rdi, rax
    mov rdx, rcx
    and rdx, -64
    jz .dat_zero_tail
    add rdx, rdi
.dat_zero_64:
    movdqu [rdi], xmm0
    movdqu [rdi + 16], xmm0
    movdqu [rdi + 32], xmm0
    movdqu [rdi + 48], xmm0
    add rdi, 64
    cmp rdi, rdx
    jb .dat_zero_64
    and ecx, 63
    jz .dat_alloc_idx
.dat_zero_tail:
    test rcx, rcx
    jz .dat_alloc_idx
    xor eax, eax
.dat_zero_8:
    mov [rdi], rax
    add rdi, 8
    sub rcx, 8
    jg .dat_zero_8

.dat_alloc_idx:
    ; sparse indices, all DICT_IX_EMPTY (-1 = all 1-bits).
    lea rdi, [r12 * 8]
    call ap_malloc
    mov [rbx + PyDictObject.dk_indices], rax
    lea rcx, [r12 * 8]
    pcmpeqd xmm0, xmm0
    mov rdi, rax
    mov rdx, rcx
    and rdx, -64
    jz .dat_idx_tail
    add rdx, rdi
.dat_idx_64:
    movdqu [rdi], xmm0
    movdqu [rdi + 16], xmm0
    movdqu [rdi + 32], xmm0
    movdqu [rdi + 48], xmm0
    add rdi, 64
    cmp rdi, rdx
    jb .dat_idx_64
    and ecx, 63
    jz .dat_done
.dat_idx_tail:
    test rcx, rcx
    jz .dat_done
    mov rax, DICT_IX_EMPTY
.dat_idx_8:
    mov [rdi], rax
    add rdi, 8
    sub rcx, 8
    jg .dat_idx_8

.dat_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_alloc_tables

;; ============================================================================
;; dict_type_call(PyTypeObject *type, PyObject **args, int64_t nargs) -> PyDictObject*
;; Constructor: dict() or dict(mapping)
;; Fails: 0
;; ============================================================================
extern dict_method_update

DEF_FUNC_LOCAL dict_type_call, 8            ; 5 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rsi               ; args
    mov r12, rdx               ; nargs

    ; Check for keyword arguments
    mov r14, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0  ; clear immediately

    ; Determine positional arg count
    xor r13d, r13d             ; r13 = n_pos = nargs
    mov r13, r12
    test r14, r14
    jz .dtc_no_kw
    mov rax, [r14 + PyTupleObject.ob_size]
    sub r13, rax               ; r13 = n_pos = nargs - n_kw

.dtc_no_kw:
    ; dict() with no pos args (may have kwargs)
    test r13, r13
    jz .dtc_no_pos

    ; dict(arg) - one positional arg (may also have kwargs)
    cmp r13, 1
    jne .dtc_nargs_error

    ; Fast-path copy for dict and dict subclasses that inherit dict.__iter__
    ; (matching CPython's PyDict_Check && tp_iter == dict_iter); subclasses
    ; overriding __iter__ (e.g. OrderedDict) go through dict_method_update.
    mov rdi, [rbx]             ; args[0]
    V_TEST_PTR rdi, rax
    ja .dtc_try_iterable
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .dtc_try_iterable
    CMP_SYM qword [rax + PyTypeObject.tp_iter], dict_tp_iter
    jne .dtc_try_iterable

    ; dict(other_dict) is a copy, and dict_copy_shallow is what a copy is:
    ; both tables cloned, nothing re-hashed.  The loop that was here walked
    ; every slot and called dict_set per entry, with a three-register push
    ; bracket around each call.
    call dict_copy_shallow
    mov r15, rax
    test rax, rax
    jz .dtc_error
    ; Fall through to add kwargs if present
    jmp .dtc_add_kwargs

.dtc_try_iterable:
    ; Not a dict.  "A mapping, or an iterable of pairs" is exactly what
    ; dict.update means, so it is decided in one place: build an empty dict and
    ; update it.  Doing it again here is how the constructor came to accept
    ; pairs and reject a mappingproxy while update accepted both.
    call dict_new
    mov r15, rax
    sub rsp, 16                         ; (self, args[0]): keeps rsp 16-aligned
    mov [rsp], r15
    mov rax, [rbx]                      ; args[0]
    mov [rsp + 8], rax
    mov rdi, rsp
    mov esi, 2
    call dict_method_update             ; kw_names_pending is already cleared
    add rsp, 16
    ERR_NULL .dtc_update_failed         ; update left its exception pending
    mov rdi, rax
    DECREF_V rdi, rsi                   ; the None it returns
    jmp .dtc_add_kwargs

.dtc_no_pos:
    ; No positional args — create empty dict (kwargs will be added below)
    call dict_new
    mov r15, rax

.dtc_add_kwargs:
    ; Add keyword arguments if present
    test r14, r14
    jz .dtc_return_dict

    ; r14 = kw_names tuple, rbx = args, r13 was n_pos (now reuse)
    ; kwargs start at args[n_pos] — reload n_pos
    mov rax, r12               ; total nargs
    mov rcx, [r14 + PyTupleObject.ob_size]
    sub rax, rcx               ; rax = n_pos
    mov r13, rcx               ; r13 = n_kw
    mov rcx, rax               ; rcx = n_pos (index into args)

    ; kw_names.ob_item has the key strings, args[n_pos + i] has values
    mov rax, [r14 + PyTupleObject.ob_item]      ; keys payload array
    xor r8d, r8d              ; kw index
.dtc_kw_loop:
    cmp r8, r13
    jge .dtc_return_dict

    push r8
    push rcx
    push rax
    push rdx

    ; key from kw_names tuple items
    mov r9, [r14 + PyTupleObject.ob_item]
    mov rsi, [r9 + r8*8]         ; key Value

    ; value from args: index = n_pos + kw_index
    add rcx, r8                   ; rcx = n_pos + kw_index
    shl rcx, 3                    ; one Value per arg slot
    mov rdx, [rbx + rcx]         ; value Value

    ; dict_set(dict, key Value, value Value)
    mov rdi, r15
    call dict_set
    ERR_M1 .dtc_kw_raised

    pop rdx
    pop rax
    pop rcx
    pop r8
    inc r8
    jmp .dtc_kw_loop

.dtc_return_dict:
    mov rax, r15
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dtc_nargs_error:
    mov rsi, r13
    CSTRING rdi, "dict expected at most 1 argument, got "
    xor edx, edx
    extern set_type_error_counted
    call set_type_error_counted
    jmp .dtc_propagate

.dtc_error:
    ; Reached both when the argument is the wrong TYPE and when reading it
    ; RAISED -- dict_method_update answers 0 for either, as the comment at
    ; .dtc_try_iterable says.  Substituting a type error over a pending
    ; exception threw the real one away: dict(map(f, xs)) for an f that raises
    ; reported "dict() argument must be a mapping or iterable".
    cmp qword [gs:ThreadState.current_exception], 0
    jne .dtc_propagate
    extern exc_TypeError_type
    extern set_exception
    SET_EXC exc_TypeError_type, "dict() argument must be a mapping or iterable"

.dtc_propagate:
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.dtc_kw_raised:                 ; a keyword collided with a key that would not compare
    add rsp, 32                 ; the four loop registers
.dtc_update_failed:
    mov rdi, r15                ; the dict that was being built
    call obj_decref
    jmp .dtc_error
END_FUNC dict_type_call


%ifdef EXC_STRICT
;; ============================================================================
;; dict_get_str(rdi=dict, rsi=key) -> rax = owned value Value, or 0
;; Returns: owned
;; dict_set_str(rdi=dict, rsi=key, rdx=value Value) -> rax = 0
;;
;; The lookup and the store for a caller that CANNOT fail, and calling one of
;; these is the claim that it cannot.  Two things must both hold:
;;
;;   - the key is an exact str (a literal, an interned name, a co_names
;;     entry) or an int immediate, so hashing it runs no Python; and
;;   - the DICT is the runtime's own at that moment: one the caller has just
;;     built, a module's or a type's table before anything can reach it, an
;;     internal registry.
;;
;; The second matters as much as the first.  A str probing a dict Python can
;; reach -- an instance __dict__, module globals, kwargs, a class namespace,
;; sys.modules -- still runs a FOREIGN key's __eq__ when the hashes collide,
;; and that can raise.  Such a caller wants dict_get / dict_set and a check.
;;
;; In an ordinary build these are the same code as the checked entries, by
;; address.  Under `make EXC_STRICT=1` they trap when the lookup does report
;; a failure, so a wrong claim stops the strict suite instead of being lost.
;; ============================================================================
DEF_FUNC dict_get_str
    call dict_get           ; err: trapped below, which is the point
    test rax, rax
    jnz .dgs_ok
    cmp rdx, -2
    jne .dgs_ok
    ud2
.dgs_ok:
    leave
    ret
END_FUNC dict_get_str
%else
    global dict_get_str:function
dict_get_str:
%endif
;; ============================================================================
;; dict_get(rdi=dict, rsi=key Value) -> rax = owned value Value, or 0 when absent
;; Returns: owned
;; Fails: 0?
;;
;; The returned value is OWNED (INCREF'd under OBJ_LOCK before unlocking).
;; 0 alone is "absent"; 0 with an exception pending is a key that cannot be
;; hashed, or a stored key whose __eq__ raised when its hash collided with
;; this one -- which a str key into a dict Python can reach is not safe from.
;; dict_get_str above is for the caller that IS.
;;
;; When it answers 0, rdx says which 0: -1 for absent, -2 for a failure.  A
;; miss is the COMMON answer on an attribute or a global lookup, and
;; ERR_PENDING would pay a load from the thread state on every one of them;
;; ERR_DICT_GET (macros.inc) reads the register instead.  It is also the
;; check to use where an exception may ALREADY be pending -- a report being
;; written, a frame being torn down -- since it does not ask.
;; ============================================================================
DEF_FUNC dict_get, 8            ; + 1 push = 16, 16-aligned
    ; One push, not two: this is on the path of every global load and every
    ; attribute lookup, and the frame carries the alignment instead.
    push rbx
    mov rbx, rdi
    call dict_lookup            ; rax = entries index (locked), -1 (locked), or -2 (unlocked)
    test rax, rax
    js .dgr_miss
    mov rcx, [rbx + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    mov rax, [rcx + rax + DictEntry.value]
    INCREF_V rax, rdx
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
.dgr_miss:                      ; absent, or 0 with the exception pending
    mov rdx, rax                ; -1 or -2: which of the two
    cmp rax, -1
    jne .dgr_unlocked
    OBJ_UNLOCK rbx
.dgr_unlocked:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dict_get

    global dict_get_quiet:function
dict_get_quiet:
;; dict_get_mro(rdi=dict, rsi=key Value) -> rax = owned Value or 0
DEF_FUNC dict_get_mro, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dict_lookup            ; rax = entries index (locked), -1 (locked), or -2 (unlocked)
    test rax, rax
    js .dgm_miss
    mov rcx, [rbx + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    mov rax, [rcx + rax + DictEntry.value]
    INCREF_V rax, rdx
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
.dgm_miss:
    cmp rax, -1
    jne .dgm_clear_exc
    OBJ_UNLOCK rbx
    jmp .dgm_absent
.dgm_clear_exc:
    xor edi, edi                ; drop what the key's __eq__ raised (already unlocked)
    extern exc_restore
    call exc_restore
.dgm_absent:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dict_get_mro

;; ============================================================================
;; dict_get_mro_nolock(rdi = immutable all-str dict, rsi = str key) -> rax =
;;   owned Value, or 0 if absent
;;
;; Lock-free lookup for static immutable builtin type tp_dicts (which never
;; mutate after methods_init).  Avoids OBJ_LOCK contention across threads
;; calling methods like list.append / dict.get on private containers.
;; ============================================================================
global dict_get_mro_nolock
DEF_FUNC_BARE dict_get_mro_nolock
    cmp dword [rdi + PyDictObject.dk_kind], 0
    je dict_get_mro
    mov r8, [rsi + PyStrObject.ob_hash]
    cmp r8, -1
    je dict_get_mro
    mov r9, [rdi + PyDictObject.dk_indices]
    mov r10, [rdi + PyDictObject.entries]
    mov r11, [rdi + PyDictObject.capacity]
    dec r11                             ; mask
    mov rdx, r8                         ; perturb = hash
    mov rcx, r8
    and rcx, r11                        ; slot = hash & mask
.dgmn_probe:
    mov rax, [r9 + rcx*8]
    test rax, rax
    js .dgmn_no_entry
    lea rax, [rax + rax*2]
    lea rax, [r10 + rax*8]              ; DictEntry*
    cmp r8, [rax + DictEntry.hash]
    jne .dgmn_next
    cmp [rax + DictEntry.key], rsi
    je .dgmn_hit
    ; Same hash, different string object (rare non-interned str): slow path
    jmp dict_get_mro
.dgmn_no_entry:
    cmp rax, DICT_IX_EMPTY
    je .dgmn_miss
.dgmn_next:
    DICT_PROBE_NEXT rcx, rdx, r11
    jmp .dgmn_probe
.dgmn_hit:
    mov rax, [rax + DictEntry.value]
    INCREF_V rax, rdx
    ret
.dgmn_miss:
    xor eax, eax
    ret
END_FUNC dict_get_mro_nolock

;; ============================================================================
;; dict_lookup(rdi = dict, rsi = key Value) -> rax = entries index, or -1,
;;   or -2 with the exception pending when the key cannot be hashed or a
;;   key's __eq__ raised
;;   rdx = the indices slot the key hashes to (where an insert would go, or
;;         the first dummy on the probe path), r8 = hash
;; The one probe loop; every read path goes through it.
;;
;; -2 and not the tree's usual "-1 and something pending": a miss is the
;; common answer on every namespace probe, and telling it from a failure
;; must not cost a load from the thread state.  So it has no `Fails:` line,
;; and its four callers, all in this file, compare the register.
;;
;; TWO probe loops, chosen once on entry, as CPython 3.12 does.  Loop
;; invariants (index array, entry array, key, slot, and mask) stay in
;; registers so an interned-name hit on the first probe is one indexed load
;; and one pointer compare.
;;
;; The str loop is entered only when the probe key is an exact str AND the
;; dict's dk_kind says every key in it is one, so it can compare bytes
;; without first asking what the STORED key is.  Everything else -- an int, a
;; tuple, an object, or a str probe into a dict that has seen a non-str key --
;; takes the generic loop, which asks obj_richcompare_bool.  A str probing a
;; mixed dict gets a correct but slower answer, which is the trade CPython
;; makes with its third loop and this does not.
;;
;; Both loops check pointer identity first, making interned attribute names,
;; globals, and keywords hit in a single register compare.
;;
;; There is no probe counter.  Every slot that is not EMPTY was claimed by an
;; insert, so the non-empty count is dk_nentries, which dict_set holds at
;; three quarters of capacity -- a quarter of the table is always EMPTY and
;; the walk always ends.
;; ============================================================================
DL_HASH  equ 8
DL_FREE  equ 16
DL_IX    equ 24            ; the candidate index, across a comparison call
DL_DICT  equ 32            ; ... and the dict, to see whether it moved
DL_CMPKEY equ 40           ; ... and the key that was compared (owned across unlock)
DL_PERT  equ 48            ; the probe recurrence's remaining hash bits
DL_NENT  equ 56            ; dk_nentries snapshot across __eq__ unlock
DL_SIZE  equ 64            ; ob_size snapshot across __eq__ unlock
DL_FRAME equ 72            ; + 5 pushes = 112, 16-aligned

; rbx = dk_indices, r12 = entries, r13 = the key, r14 = slot, r15 = mask
%macro DL_SETUP 0
    mov rbx, [rdi + PyDictObject.dk_indices]
    mov r12, [rdi + PyDictObject.entries]
    mov r15, [rdi + PyDictObject.capacity]
    dec r15                     ; the mask
    mov r14, [rbp - DL_HASH]
    mov [rbp - DL_PERT], r14     ; the whole hash, folded in a step at a time
    and r14, r15                 ; the first slot
    mov qword [rbp - DL_FREE], -1
%endmacro

; i = (i*5 + perturb + 1) & mask, with perturb shifted down each step.  The
; first slot uses the hash's LOW bits only; this is what brings the high ones
; into play.  Linear probing does not, and with an identity hash for integers
; the fixed probe order is the same order consecutive keys arrive in, which
; is the case CPython's own comment calls deadly.
%macro DL_ADVANCE 0
    mov rax, [rbp - DL_PERT]
    DICT_PROBE_NEXT r14, rax, r15
    mov [rbp - DL_PERT], rax
%endmacro

; The entry at index %2, without the 3-cycle `imul reg, reg, 24`.
%macro DL_ENTRY 2               ; %1 = dst, %2 = index
    lea %1, [%2 + %2*2]
    lea %1, [r12 + %1*8]
%endmacro

;; dict_lookup(rdi=dict, rsi=key Value) -> rax = idx/-1/-2, rdx = slot, r8 = hash
DEF_FUNC dict_lookup, DL_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r13, rsi                ; the key, held for the whole call
    mov [rbp - DL_DICT], rdi

    ; --- the hash, and which loop -----------------------------------------
    V_IS_INT rsi, rax
    jae .dl_int_key
    V_TEST_PTR rsi, rax
    ja .dl_hash_generic         ; a float immediate has no cached hash
    IS_OBJ_TYPE rsi, str_type
    jne .dl_hash_generic
    ; The hash is cached in the string itself, so the indirect obj_hash call
    ; is pure overhead once it has been taken.  -1 is the "not yet" sentinel;
    ; compute/cache it via str_hash and STILL enter .dls_probe when dk_kind!=0.
    mov rax, [rsi + PyStrObject.ob_hash]
    cmp rax, -1
    je .dl_str_hash
.dl_str_have_hash:
    mov [rbp - DL_HASH], rax
    OBJ_LOCK rdi
    cmp dword [rdi + PyDictObject.dk_kind], 0
    je .dl_generic_setup        ; a key of some other type is in the table
    DL_SETUP
    jmp .dls_probe

.dl_str_hash:
    mov rdi, rsi
    call str_hash               ; exact str: never fails, caches ob_hash
    mov rdi, [rbp - DL_DICT]
    jmp .dl_str_have_hash

.dl_int_key:
    mov rax, rsi
    V_TO_I64 rax
    cmp rax, -1
    jne .dl_have_hash
    mov rax, -2
    jmp .dl_have_hash

.dl_hash_generic:
    push rdi
    push rdi                    ; twice: rsp keeps its alignment
    mov rdi, rsi
    call obj_hash
    ERR_M1 .dl_unhashable
    pop rdi
    pop rdi
.dl_have_hash:
    mov [rbp - DL_HASH], rax
    OBJ_LOCK rdi
.dl_generic_setup:
    DL_SETUP
    jmp .dlg_probe

;; --- str against str, in a table of nothing but strs ----------------------
.dls_probe:
    mov rax, [rbx + r14*8]      ; the index stored at this slot
    test rax, rax
    js .dls_no_entry            ; EMPTY (-1) or DUMMY (-2)
    DL_ENTRY rcx, rax
    mov rdx, [rbp - DL_HASH]
    cmp rdx, [rcx + DictEntry.hash]
    jne .dls_next
    mov rdi, [rcx + DictEntry.key]
    cmp rdi, r13
    je .dl_out_found            ; the same object, which interning makes the
                                ; common case for a name
    ; Length, then bytes -- CPython's unicode_eq, in Objects/stringlib/eq.h.
    ; Nothing here can run Python, so the table cannot move underneath it.
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, [r13 + PyStrObject.ob_size]
    jne .dls_next
    mov [rbp - DL_IX], rax
    lea rdi, [rdi + PyStrObject.data]
    lea rsi, [r13 + PyStrObject.data]
    call ap_memcmp
    test eax, eax
    jnz .dls_next
    mov rax, [rbp - DL_IX]
    jmp .dl_out_found
.dls_no_entry:
    cmp rax, DICT_IX_EMPTY
    je .dl_miss
    cmp qword [rbp - DL_FREE], -1   ; the first dummy is where an insert goes
    jne .dls_next
    mov [rbp - DL_FREE], r14
.dls_next:
    DL_ADVANCE
    jmp .dls_probe

;; --- everything else ------------------------------------------------------
.dlg_probe:
    mov rax, [rbx + r14*8]
    test rax, rax
    js .dlg_no_entry
    DL_ENTRY rcx, rax
    mov rdx, [rbp - DL_HASH]
    cmp rdx, [rcx + DictEntry.hash]
    jne .dlg_next
    mov rdi, [rcx + DictEntry.key]
    cmp rdi, r13
    je .dl_out_found            ; identical Values are equal, whatever they are
    ; Release OBJ_LOCK across obj_richcompare_bool (__eq__ is arbitrary Python).
    ; Pin the stored key with INCREF_V so concurrent deletion cannot UAF it.
    mov [rbp - DL_IX], rax
    mov [rbp - DL_CMPKEY], rdi
    mov rcx, [rbp - DL_DICT]
    mov rax, [rcx + PyDictObject.dk_nentries]
    mov [rbp - DL_NENT], rax
    mov rax, [rcx + PyDictObject.ob_size]
    mov [rbp - DL_SIZE], rax
    INCREF_V rdi, rax
    OBJ_UNLOCK rcx
    mov rsi, r13
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 checked below
    push rax
    sub rsp, 8
    mov rdi, [rbp - DL_CMPKEY]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    cmp eax, -1
    je .dl_error

    ; Reacquire OBJ_LOCK and revalidate structural state (entries, dk_indices,
    ; dk_nentries, ob_size, and the compared entry's key).  Value-only updates
    ; in place (which bump dk_version without altering keys/slots) must NOT
    ; restart, or a colliding __eq__ that overwrites existing keys livelocks.
    mov rcx, [rbp - DL_DICT]
    OBJ_LOCK rcx
    cmp r12, [rcx + PyDictObject.entries]
    jne .dl_restart
    cmp rbx, [rcx + PyDictObject.dk_indices]
    jne .dl_restart
    mov rdx, [rbp - DL_IX]
    cmp rdx, [rbx + r14*8]
    jne .dl_restart
    DL_ENTRY r8, rdx
    mov rdx, [rbp - DL_CMPKEY]
    cmp rdx, [r8 + DictEntry.key]
    jne .dl_restart

    ; On a True match whose slot and key are intact, return immediately even
    ; if __eq__ deleted/inserted a different key (changing ob_size/dk_nentries).
    test eax, eax
    jz .dl_check_probe_struct
    mov rax, [rbp - DL_IX]
    jmp .dl_out_found
.dl_check_probe_struct:
    mov rdx, [rbp - DL_NENT]
    cmp rdx, [rcx + PyDictObject.dk_nentries]
    jne .dl_restart
    mov rdx, [rbp - DL_SIZE]
    cmp rdx, [rcx + PyDictObject.ob_size]
    jne .dl_restart
    jmp .dlg_next

.dl_restart:
    mov rdi, [rbp - DL_DICT]
    DL_SETUP
    jmp .dlg_probe
.dlg_no_entry:
    cmp rax, DICT_IX_EMPTY
    je .dl_miss
    cmp qword [rbp - DL_FREE], -1
    jne .dlg_next
    mov [rbp - DL_FREE], r14
.dlg_next:
    DL_ADVANCE
    jmp .dlg_probe

.dl_miss:
    ; An insert goes into the first dummy seen, else this empty slot.
    mov rcx, [rbp - DL_FREE]
    cmp rcx, -1
    je .dl_out_miss
    mov r14, rcx
.dl_out_miss:
    mov rax, -1
.dl_out_found:
    mov rdx, r14
    mov r8, [rbp - DL_HASH]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dl_unhashable:
    add rsp, 16                 ; the two copies of the dict pushed around obj_hash
.dl_error:
    ; The key could not be hashed, or a key's __eq__ raised; the exception is
    ; pending.  Nothing here is owned.
    mov rax, -2
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_lookup

;; ============================================================================
;; dict_get_index(rdi=dict, rsi=key) -> rax = the dense index, or -1
;; Fails: -1
;;
;; Like dict_get, but answers the index into the DENSE array, which the
;; LOAD_GLOBAL inline cache caches: it never moves except on a resize, and
;; the cache is already guarded by dk_version.
;;
;; A failure is -1 with the exception pending and rdx = -2 (rdx = -1 beside a
;; plain miss), which ERR_DICT_IDX reads so a global that lives in builtins
;; does not cost a load from the thread state.
;; ============================================================================
DEF_FUNC dict_get_index, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dict_lookup
    test rax, rax
    js .dgir_miss
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
.dgir_miss:
    mov rdx, rax                ; -1 or -2: which of the two
    cmp rax, -1
    jne .dgir_unlocked
    OBJ_UNLOCK rbx
.dgir_unlocked:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dict_get_index

;; ============================================================================
;; dict_get_with_index(rdi=dict, rsi=key) ->
;;   hit:  rax = owned Value (!= 0), rdx = dense index (>= 0), rcx = stored key
;;   miss: rax = 0, rdx = -1, rcx = dict->dk_version (captured under OBJ_LOCK)
;;   err:  rax = 0, rdx = -2, rcx = 0 (exception pending)
;;
;; Atomic locked lookup returning both the owned value and the dense entry
;; index (or the exact dk_version on miss) for free-threaded IC installation.
;; ============================================================================
global dict_get_with_index
DEF_FUNC dict_get_with_index, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dict_lookup                 ; rax = index (locked), -1 (locked), or -2 (unlocked)
    test rax, rax
    js .dgwi_miss
    mov rdx, rax                     ; rdx = dense index
    imul rax, rax, DICT_ENTRY_SIZE
    add rax, [rbx + PyDictObject.entries]
    mov rcx, [rax + DictEntry.key]   ; stored key ptr (for pointer identity check)
    mov rax, [rax + DictEntry.value] ; value
    INCREF_V rax, r8
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
.dgwi_miss:
    mov rdx, rax                     ; -1 or -2
    xor ecx, ecx
    cmp rax, -1
    jne .dgwi_unlocked
    mov rcx, [rbx + PyDictObject.dk_keys_version]
    OBJ_UNLOCK rbx
.dgwi_unlocked:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dict_get_with_index

;; ============================================================================
;; dict_resize_to(rdi=PyDictObject *dict, rsi=capacity) -> eax = 1, or 0 with
;;   the dict as it was when there is no memory for that many
;; Reallocate tables to rsi capacity and rehash all live entries
;; ============================================================================
DR_DICT  equ 8
DR_OLDE  equ 16
DR_OLDN  equ 24
DR_FRAME equ 32            ; + 4 pushes = 64, 16-aligned
DEF_FUNC_LOCAL dict_resize_to, DR_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi                ; the capacity asked for
    imul rdi, rsi, DICT_ENTRY_SIZE + 8
    call mem_has
    test eax, eax
    jz .dr_out
    mov [rbp - DR_DICT], rbx
    mov rax, [rbx + PyDictObject.entries]
    mov [rbp - DR_OLDE], rax
    mov rax, [rbx + PyDictObject.dk_nentries]
    mov [rbp - DR_OLDN], rax
    ; If this dict has lock-free IC readers (globals/builtins), hide entries
    ; via dk_nentries = 0 and quiesce all reader stripes before swapping/freeing
    ; tables; keep dk_nentries == 0 until the new dense array is fully copied.
    mov qword [rbx + PyDictObject.dk_nentries], 0
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .dr_no_quiesce
    call ic_read_quiesce
.dr_no_quiesce:
    ; r12, not rcx: ap_free below is a call and rcx is caller-saved.
    mov rdi, [rbx + PyDictObject.dk_indices]
    CMP_SYM rdi, dict_empty_indices
    je .dr_alloc
    call ap_free
.dr_alloc:
    mov rdi, rbx
    mov rsi, r12
    call dict_alloc_tables

    ; Re-append the live entries in their existing order, dropping holes.
    ; Track new dense count in r14 and publish dk_nentries only after all
    ; entries are copied so concurrent IC readers never see partial entries.
    mov r14, [rbx + PyDictObject.dk_tombstones]
    mov qword [rbx + PyDictObject.dk_tombstones], 0
    mov r12, [rbp - DR_OLDN]
    test r12, r12
    jz .dr_empty_done
    test r14, r14
    jz .dr_dense_fast

    ; General path (table had tombstones): compact live entries into new_entries.
    mov rax, [rbp - DR_OLDE]        ; src entry ptr
    imul r12, r12, DICT_ENTRY_SIZE
    add r12, rax                    ; src end ptr
    mov r10, [rbx + PyDictObject.dk_indices]
    mov r11, [rbx + PyDictObject.entries] ; dst entry ptr
    mov r9, [rbx + PyDictObject.capacity]
    dec r9                          ; mask
    xor r14d, r14d                  ; index into new dense array
.dr_loop:
    cmp rax, r12
    jae .dr_done
    mov rcx, [rax + DictEntry.key]
    test rcx, rcx
    jz .dr_next
    mov r13, [rax + DictEntry.hash]
    mov rdx, r13
    and rdx, r9                     ; slot
    mov r8, r13                     ; perturb
.dr_probe:
    cmp qword [r10 + rdx*8], DICT_IX_EMPTY
    je .dr_place
    DICT_PROBE_NEXT rdx, r8, r9
    jmp .dr_probe
.dr_place:
    mov [r10 + rdx*8], r14
    mov [r11 + DictEntry.hash], r13
    mov [r11 + DictEntry.key], rcx
    mov rcx, [rax + DictEntry.value]
    mov [r11 + DictEntry.value], rcx
    add r11, DICT_ENTRY_SIZE
    inc r14
.dr_next:
    add rax, DICT_ENTRY_SIZE
    jmp .dr_loop

.dr_dense_fast:
    ; Zero tombstones: old entries[0..old_n) are already dense, so bulk-copy
    ; them once and only populate dk_indices.
    mov rdi, [rbx + PyDictObject.entries]
    mov rsi, [rbp - DR_OLDE]
    imul rdx, r12, DICT_ENTRY_SIZE
    extern ap_memcpy
    call ap_memcpy
    mov rax, [rbx + PyDictObject.entries]
    mov r10, [rbx + PyDictObject.dk_indices]
    mov r9, [rbx + PyDictObject.capacity]
    dec r9                          ; mask
    xor r14d, r14d
.dr_df_loop:
    mov r13, [rax + DictEntry.hash]
    mov rdx, r13
    and rdx, r9
    mov r8, r13
.dr_df_probe:
    cmp qword [r10 + rdx*8], DICT_IX_EMPTY
    je .dr_df_place
    DICT_PROBE_NEXT rdx, r8, r9
    jmp .dr_df_probe
.dr_df_place:
    mov [r10 + rdx*8], r14
    add rax, DICT_ENTRY_SIZE
    inc r14
    cmp r14, r12
    jb .dr_df_loop
    jmp .dr_done

.dr_empty_done:
    xor r14d, r14d
.dr_done:
    HG_HAPPENS_BEFORE rbx
    mov [rbx + PyDictObject.dk_nentries], r14
    mov rdi, [rbp - DR_OLDE]
    CMP_SYM rdi, dict_empty_entries
    je .dr_rebuilt
    call ap_free
.dr_rebuilt:
    mov eax, 1
.dr_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_resize_to

;; ============================================================================
;; dict_resize(rdi = dict) -> eax = 1, or 0 with the dict as it was when there
;;   is no memory for more
;;
;; Rebuild at whatever capacity the live count warrants: double it when the
;; dict is at least half full, and otherwise keep it, which compacts a table
;; that is mostly holes.  The floor matters because a dict growing away from
;; the shared empty table has capacity one, and doubling that is two.
;; ============================================================================
DEF_FUNC_BARE_LOCAL dict_resize
    mov rsi, [rdi + PyDictObject.capacity]
    mov rax, rsi
    shr rax, 1
    cmp [rdi + PyDictObject.ob_size], rax
    jl .drz_same
    shl rsi, 1
.drz_same:
    cmp rsi, DICT_INIT_CAP
    jae dict_resize_to
    mov esi, DICT_INIT_CAP
    jmp dict_resize_to
END_FUNC dict_resize

;; ============================================================================
;; dict_reserve(rdi = dict, rsi = how many more entries are coming) -> void
;;
;; Grow ONCE, so that a bulk insert of a known size does not rebuild the
;; table on the way.  Building a hundred-key dict from an empty one resized
;; five times, rehashing everything each time; CPython presizes in exactly
;; the same places -- dict_merge, BUILD_MAP, dict.fromkeys -- and for exactly
;; this reason.
;;
;; The table holds dk_nentries at three quarters of capacity, so the room
;; needed is that many slots rounded up to a power of two.  A dict that
;; already has the room is left alone, which is what makes it safe to call on
;; the shared empty table with nothing coming.
;; ============================================================================
DEF_FUNC dict_reserve, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    mov rax, [rbx + PyDictObject.ob_size]
    add rax, [rbx + PyDictObject.dk_tombstones]
    add rax, rsi
    mov rcx, [rbx + PyDictObject.capacity]
    mov rdx, rcx
    shr rdx, 2
    lea rdx, [rdx + rdx*2]      ; capacity * 3/4
    cmp rax, rdx
    jbe .drv_done               ; the room is already there
    cmp rcx, DICT_INIT_CAP
    jae .drv_grow
    mov ecx, DICT_INIT_CAP
.drv_grow:
    mov rdx, rcx
    shr rdx, 2
    lea rdx, [rdx + rdx*2]
    cmp rax, rdx
    jbe .drv_resize
    shl rcx, 1
    jmp .drv_grow
.drv_resize:
    mov rdi, rbx
    mov rsi, rcx
    call dict_resize_to
.drv_done:
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
END_FUNC dict_reserve

; dict_set's frame, here because dict_maybe_track sits between this and it.
DS_DICT  equ 8
DS_KEY   equ 16
DS_VAL   equ 24
DS_STEAL equ 32            ; bit 0 = steal val, bit 1 = steal key
DS_FRAME equ 40            ; + 3 pushes = 64, 16-aligned
; DICT_FULL_AT count, capacity reg, label
; On to the label when a table of that capacity does not hold count entries.
; Clobbers rax, rcx.
%macro DICT_FULL_AT 3
    lea rax, [%1]
    mov rcx, %2
    shr rcx, 2
    lea rcx, [rcx + rcx*2]      ; capacity * 3/4
    cmp rax, rcx
    ja %3
%endmacro

;; dict_append_string_entries(rdi = reserved destination, rsi = source) -> source index
;; Fast prefix of DICT_UPDATE. Matching hashes and shared dictionaries use
;; the general merge, which handles overwrites and equality.
DEF_FUNC dict_append_string_entries, 8   ; + 5 pushes = 48, 16-aligned
    xor eax, eax
    cmp byte [rel rt_threaded], 0
    jne .decline
    cmp dword [rdi + PyDictObject.dk_flags], 0
    jne .decline
    cmp dword [rsi + PyDictObject.dk_flags], 0
    jne .decline
    cmp dword [rdi + PyDictObject.dk_kind], 0
    je .decline
    cmp dword [rsi + PyDictObject.dk_kind], 0
    je .decline
    cmp qword [rsi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .decline
    cmp qword [rdi + PyDictObject.dk_tombstones], 0
    jne .decline

    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, [rsi + PyDictObject.entries]
    mov r13, [rsi + PyDictObject.dk_nentries]
    mov r14, [rdi + PyDictObject.capacity]
    mov r15, [rdi + PyDictObject.dk_nentries]
    xor r10d, r10d
    DICT_FULL_AT r15 + r13, r14, .done  ; no memory for that: dict_set says so
    dec r14
    mov r8, [rdi + PyDictObject.dk_indices]
    mov r9, [rdi + PyDictObject.entries]
.loop:
    cmp r10, r13
    jae .done
    mov rsi, [r12 + DictEntry.key]
    test rsi, rsi
    jz .next
    mov rdx, [r12 + DictEntry.hash]
    mov rcx, rdx
    mov r11, rdx
    and rcx, r14
.probe:
    mov rax, [r8 + rcx*8]
    test rax, rax
    js .insert
    lea rax, [rax + rax*2]
    cmp rdx, [r9 + rax*8 + DictEntry.hash]
    je .done
    DICT_PROBE_NEXT rcx, r11, r14
    jmp .probe
.insert:
    mov [r8 + rcx*8], r15
    lea rax, [r15 + r15*2]
    lea rax, [r9 + rax*8]
    mov [rax + DictEntry.hash], rdx
    mov [rax + DictEntry.key], rsi
    INCREF_OBJ rsi, rcx
    mov rsi, [r12 + DictEntry.value]
    mov [rax + DictEntry.value], rsi
    INCREF_V rsi, rcx
    inc r15
.next:
    inc r10
    add r12, DICT_ENTRY_SIZE
    jmp .loop
.done:
    mov rdx, r15
    sub rdx, [rbx + PyDictObject.dk_nentries]
    jz .unchanged
    mov [rbx + PyDictObject.dk_nentries], r15
    add [rbx + PyDictObject.ob_size], rdx
    DICT_STAMP_KEYS_VERSION rbx, rax
.unchanged:
    mov rax, r10
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
.decline:
    leave
    ret
END_FUNC dict_append_string_entries

;; ============================================================================
;; dict_merge_fast_st(rdi = reserved dst dict, rsi = src dict) -> rax = next idx
;; Fast single-threaded prefix for dict | dict and dict |= dict when dst has no
;; tombstones or IC flags and src is untracked (no GC-trackable entries).
;; Reuses src's cached hashes and handles overwrites when keys are identical
;; immediate ints or identical pointers (interned strs). Bails out and returns
;; the first unhandled source index so the caller's general loop finishes it.
;; ============================================================================
global dict_merge_fast_st
DEF_FUNC dict_merge_fast_st, 8          ; + 5 pushes = 48, 16-aligned
    xor eax, eax
    cmp byte [rel rt_threaded], 0
    jne .dmf_decline
    cmp rdi, rsi
    je .dmf_decline
    cmp dword [rdi + PyDictObject.dk_flags], 0
    jne .dmf_decline
    cmp dword [rsi + PyDictObject.dk_flags], 0
    jne .dmf_decline
    cmp qword [rdi + PyDictObject.dk_tombstones], 0
    jne .dmf_decline
    cmp qword [rsi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .dmf_decline

    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi                        ; dst
    mov r12, [rsi + PyDictObject.entries]
    mov r13, [rsi + PyDictObject.dk_nentries]
    ; If src may contain non-str keys, clear dst's str-only flag up front.
    cmp dword [rsi + PyDictObject.dk_kind], 0
    jne .dmf_kind_ok
    mov dword [rbx + PyDictObject.dk_kind], 0
.dmf_kind_ok:
    mov r14, [rbx + PyDictObject.capacity]
    mov r15, [rbx + PyDictObject.dk_nentries]
    xor r10d, r10d
    DICT_FULL_AT r15 + r13, r14, .dmf_done  ; no memory for that: dict_set says so
    dec r14                             ; mask
    mov r8, [rbx + PyDictObject.dk_indices]
    mov r9, [rbx + PyDictObject.entries]
    xor r10d, r10d                      ; src index
.dmf_loop:
    cmp r10, r13
    jae .dmf_done
    mov rsi, [r12 + DictEntry.key]
    test rsi, rsi
    jz .dmf_next
    ; Only handle immediate ints or exact strs directly (no Python __eq__).
    V_IS_INT rsi, rax
    jae .dmf_key_ok
    V_TEST_PTR rsi, rax
    ja .dmf_done
    IS_OBJ_TYPE rsi, str_type
    jne .dmf_done
.dmf_key_ok:
    mov rdx, [r12 + DictEntry.hash]
    mov rcx, rdx
    mov r11, rdx
    and rcx, r14
.dmf_probe:
    mov rax, [r8 + rcx*8]
    test rax, rax
    js .dmf_insert
    lea rax, [rax + rax*2]
    lea rdi, [r9 + rax*8]
    cmp [rdi + DictEntry.key], rsi
    je .dmf_overwrite
    cmp [rdi + DictEntry.hash], rdx
    je .dmf_done                        ; same hash, distinct key -> general loop
    DICT_PROBE_NEXT rcx, r11, r14
    jmp .dmf_probe

.dmf_overwrite:
    ; Exact key identity hit: replace value in place.
    mov rax, [r12 + DictEntry.value]
    mov rcx, [rdi + DictEntry.value]
    cmp rax, rcx
    je .dmf_next
    ; Bail to general path if old value is a heap pointer (DECREF might run __del__).
    V_TEST_PTR rcx, rdx
    jbe .dmf_done
    INCREF_V rax, rdx
    mov [rdi + DictEntry.value], rax
    jmp .dmf_next

.dmf_insert:
    mov [r8 + rcx*8], r15
    lea rax, [r15 + r15*2]
    lea rax, [r9 + rax*8]
    mov [rax + DictEntry.hash], rdx
    mov [rax + DictEntry.key], rsi
    INCREF_V rsi, rcx
    mov rsi, [r12 + DictEntry.value]
    mov [rax + DictEntry.value], rsi
    INCREF_V rsi, rcx
    inc r15
.dmf_next:
    inc r10
    add r12, DICT_ENTRY_SIZE
    jmp .dmf_loop

.dmf_done:
    mov rdx, r15
    sub rdx, [rbx + PyDictObject.dk_nentries]
    mov [rbx + PyDictObject.dk_nentries], r15
    add [rbx + PyDictObject.ob_size], rdx
    test r10, r10
    jz .dmf_unchanged
    DICT_STAMP_KEYS_VERSION rbx, rax
.dmf_unchanged:
    mov rax, r10
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
.dmf_decline:
    leave
    ret
END_FUNC dict_merge_fast_st

;; ============================================================================
;; dict_maybe_track(rdi=dict, rsi=key Value, rdx=value Value) -> void
;;
;; CPython's _PyDict_MaybeUntrack, from the other end: it untracks during a
;; collection, and this never tracks in the first place until there is a
;; reason to.  Either is what makes `gc.is_tracked({})` and
;; `gc.is_tracked({1: 2})` False -- a dict of numbers and strings cannot be
;; part of a cycle, so walking it during every collection buys nothing.
;;
;; "Trackable" is CPython's _PyObject_GC_MAY_BE_TRACKED: an immediate is not,
;; a str or bytes is not, and a tuple counts only while it is tracked itself.
;; gc_track is idempotent, so this is safe to call on every insertion.
;; ============================================================================
DEF_FUNC_BARE dict_maybe_track
    cmp qword [rdi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .dmt_ret                ; already in a generation
    test dword [rdi + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    jnz .dmt_ret                ; private instance __dict__: owner traverses inline
    ; Check key (rsi): immediates and non-GC types (str, bytes, None, bool) are not trackable.
    V_TEST_PTR rsi, rcx
    ja .dmt_check_val
    mov rcx, [rsi + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .dmt_check_val
    IS_TYPE rcx, tuple_type
    jne .dmt_do_track
    cmp qword [rsi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .dmt_do_track
.dmt_check_val:
    ; Check value (rdx).
    V_TEST_PTR rdx, rcx
    ja .dmt_ret
    mov rcx, [rdx + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .dmt_ret
    IS_TYPE rcx, tuple_type
    jne .dmt_do_track
    cmp qword [rdx - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    je .dmt_ret
.dmt_do_track:
    jmp gc_track
.dmt_ret:
    ret
END_FUNC dict_maybe_track

%ifdef EXC_STRICT
;; dict_set_str(rdi=dict, rsi=key, rdx=value Value) -> rax = 0
;; The strict build's own copy: see dict_get_str.
DEF_FUNC dict_set_str
    call dict_set           ; err: trapped below, which is the point
    test rax, rax
    jz .dss_ok
    ud2
.dss_ok:
    leave
    ret
END_FUNC dict_set_str
%else
    global dict_set_str:function
dict_set_str:
%endif
;; ============================================================================
;; dict_set(rdi=dict, rsi=key Value, rdx=value Value) -> rax = 0
;; ABI: leaf
;; Fails: -1
;;
;; Insert or update a key-value pair (borrows key and value; INCREFs stored
;; refs).  -1 with exception pending means unhashable key or raising __eq__;
;; nothing was stored.  dict_set_str above is for callers that cannot meet
;; either.
;; ============================================================================
DEF_FUNC_BARE dict_set
    xor ecx, ecx
    jmp dict_set_impl
END_FUNC dict_set

;; ============================================================================
;; dict_set_steal_v(rdi=dict, rsi=key Value, rdx=owned value Value) -> rax = 0
;; ABI: leaf
;; Fails: -1
;;
;; Insert or update a key-value pair, borrowing key and stealing value on
;; success (0).  On error (-1), caller retains ownership of value.
;; ============================================================================
DEF_FUNC_BARE dict_set_steal_v
    mov ecx, 1
    jmp dict_set_impl
END_FUNC dict_set_steal_v

;; ============================================================================
;; dict_set_steal_kv(rdi=dict, rsi=owned key, rdx=owned val) -> rax = 0
;; ABI: leaf
;; Fails: -1
;;
;; Insert or update a key-value pair, stealing both key and value on success
;; (0).  On update of an existing key, the duplicate stolen key and previous
;; value are released after OBJ_UNLOCK.  On error (-1), caller retains both.
;; ============================================================================
DEF_FUNC_BARE dict_set_steal_kv
%ifndef HELGRIND
    ; Single-threaded fast path for inserting a new prehashed str key into an
    ; all-str dict with room and no tombstones (e.g. dict comprehensions and
    ; d[k] = v).  Handles collisions with distinct hashes inline; duplicates,
    ; resizes, trackable values on untracked dicts, and tombstones fall through.
    cmp byte [rel rt_threaded], 0
    jne .dskv_slow
    cmp dword [rdi + PyDictObject.dk_kind], 0
    je .dskv_slow
    V_TEST_PTR rsi, rax
    ja .dskv_slow
    IS_OBJ_TYPE rsi, str_type
    jne .dskv_slow
    mov r8, [rsi + PyStrObject.ob_hash]
    cmp r8, -1
    je .dskv_slow
    cmp qword [rdi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .dskv_gc_ok
    V_TEST_PTR rdx, rax
    ja .dskv_gc_ok
    IS_OBJ_TYPE rdx, str_type
    jne .dskv_slow
.dskv_gc_ok:
    cmp qword [rdi + PyDictObject.dk_tombstones], 0
    jne .dskv_slow
    mov r10, [rdi + PyDictObject.capacity]
    mov r9, r10
    shr r9, 2
    lea r9, [r9 + r9*2]         ; capacity * 3/4
    mov rax, [rdi + PyDictObject.dk_nentries]
    inc rax
    cmp rax, r9
    jg .dskv_slow
    dec r10                     ; mask = capacity - 1
    mov r9, [rdi + PyDictObject.dk_indices]
    mov r11, r8                 ; perturb
    mov rax, r8
    and rax, r10                ; slot
.dskv_probe:
    mov rcx, [r9 + rax*8]
    cmp rcx, DICT_IX_EMPTY
    je .dskv_insert
    imul rcx, rcx, DICT_ENTRY_SIZE
    add rcx, [rdi + PyDictObject.entries]
    cmp [rcx + DictEntry.hash], r8
    je .dskv_slow
    DICT_PROBE_NEXT rax, r11, r10
    jmp .dskv_probe
.dskv_insert:
    mov rcx, [rdi + PyDictObject.dk_nentries]
    imul r10, rcx, DICT_ENTRY_SIZE
    add r10, [rdi + PyDictObject.entries]
    mov [r10 + DictEntry.hash], r8
    mov [r10 + DictEntry.key], rsi
    mov [r10 + DictEntry.value], rdx
    mov [r9 + rax*8], rcx
    lea r10, [rcx + 1]
    mov [rdi + PyDictObject.dk_nentries], r10
    inc qword [rdi + PyDictObject.ob_size]
    mov rax, [gs:ThreadState.ts_dict_ver]
    test rax, 0xfff
    jz .dskv_ver_refill
    inc rax
    mov [gs:ThreadState.ts_dict_ver], rax
    mov [rdi + PyDictObject.dk_version], rax
    mov [rdi + PyDictObject.dk_keys_version], rax
    xor eax, eax
    ret
.dskv_ver_refill:
    sub rsp, 8
    call dict_ver_refill
    add rsp, 8
    mov [rdi + PyDictObject.dk_version], rax
    mov [rdi + PyDictObject.dk_keys_version], rax
    xor eax, eax
    ret
.dskv_slow:
%endif
    mov ecx, 3
    jmp dict_set_impl
END_FUNC dict_set_steal_kv

;; ============================================================================
;; dict_set_impl(rdi=dict, rsi=key, rdx=val, ecx=steal_flags) -> rax = 0
;; Fails: -1
;; Shared core for dict_set (0), dict_set_steal_v (1), dict_set_steal_kv (3).
;; ============================================================================
DEF_FUNC_LOCAL dict_set_impl, DS_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - DS_DICT], rdi
    mov [rbp - DS_KEY], rsi
    mov [rbp - DS_VAL], rdx
    mov [rbp - DS_STEAL], rcx

    ; Anything trackable going in is what makes the dict itself trackable.
    ; Skip the call once the dict is already tracked.
    cmp qword [rdi - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .ds_tracked
    call dict_maybe_track
    mov rdi, [rbp - DS_DICT]
    mov rsi, [rbp - DS_KEY]
    mov rdx, [rbp - DS_VAL]
.ds_tracked:

    call dict_lookup            ; rax = index or -1, rdx = slot, r8 = hash
    mov rbx, [rbp - DS_DICT]
    test rax, rax
    js .ds_insert

    ; Update in place: the key keeps its position, as in CPython.
    mov rcx, [rbx + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rcx, rax
    mov r12, [rcx + DictEntry.value]    ; old value, released after OBJ_UNLOCK
    mov rsi, [rbp - DS_VAL]
    cmp r12, rsi
    je .ds_same_val
    test byte [rbp - DS_STEAL], 1
    jnz .ds_upd_val_owned
    INCREF_V rsi, rax
.ds_upd_val_owned:
%ifdef HELGRIND
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    jz .ds_upd_hg_done
    lea rax, [rcx + DictEntry.value]
    HG_DISABLE_CHECKING rax, 8
.ds_upd_hg_done:
    HG_HAPPENS_BEFORE rbx
%endif
    mov [rcx + DictEntry.value], rsi
    DICT_STAMP_VERSION rbx, rax
    OBJ_UNLOCK rbx
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .ds_upd_direct_decref
    mov rdi, r12
    extern ic_retire_val
    call ic_retire_val
    jmp .ds_upd_after_val
.ds_upd_direct_decref:
    DECREF_V r12, rax
.ds_upd_after_val:
    test byte [rbp - DS_STEAL], 2
    jz .ds_done
    mov rdi, [rbp - DS_KEY]
    DECREF_V rdi, rax                   ; release duplicate stolen key outside lock
    jmp .ds_done

.ds_same_val:
    ; PEP 509: setting a key to the identical object (same pointer/immediate)
    ; must not bump dk_version. Release any stolen duplicate refs outside lock.
    OBJ_UNLOCK rbx
    test byte [rbp - DS_STEAL], 1
    jz .ds_same_key
    DECREF_V r12, rax
.ds_same_key:
    test byte [rbp - DS_STEAL], 2
    jz .ds_done
    mov rdi, [rbp - DS_KEY]
    DECREF_V rdi, rax
    jmp .ds_done

.ds_insert:
    cmp rax, -1
    jne .ds_raised              ; -2: already unlocked by dict_lookup
    mov r12, rdx                ; the indices slot to claim
    mov r13, r8                 ; hash

    ; A key that is not an exact str ends the str probe loop's licence, for
    ; good.  Only an INSERT can do it: a lookup that misses changes nothing,
    ; and a delete leaves the remaining keys as they were.  CPython rebuilds
    ; the whole table here; one word is enough for the one bit we use.
    cmp dword [rbx + PyDictObject.dk_kind], 0
    je .ds_kind_known
    mov rax, [rbp - DS_KEY]
    V_TEST_PTR rax, rcx
    ja .ds_not_str
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .ds_kind_known
.ds_not_str:
    mov dword [rbx + PyDictObject.dk_kind], 0
.ds_kind_known:
    ; Room for one more entry? Count ob_size + dk_tombstones so popitem()
    ; shrinking dk_nentries cannot let DICT_IX_DUMMY fill dk_indices.
    mov rax, [rbx + PyDictObject.ob_size]
    add rax, [rbx + PyDictObject.dk_tombstones]
    inc rax
    mov rcx, [rbx + PyDictObject.capacity]
    mov rdx, rcx
    shr rdx, 2
    lea rdx, [rdx + rdx*2]      ; capacity * 3/4
    cmp rax, rdx
    jle .ds_have_room

    mov rdi, rbx
    call dict_resize
    test eax, eax
    jz .ds_no_memory

    ; The slot is stale after a rebuild, and the replacement is found by
    ; PROBING FOR AN EMPTY ONE rather than by looking the key up again.
    ;
    ; Re-running dict_lookup here would invoke user __hash__/__eq__, which can
    ; clear() the dict back to read-only dict_empty_entries (capacity 1) and
    ; cause writes into .rodata or an infinite resize loop.
    ;
    ; Nothing needs looking up.  The key is known absent -- the lookup at the
    ; top of this function missed -- and dict_resize runs no user code, so it
    ; is absent still.  What is wanted is a free slot for a hash already in
    ; hand, and that is a comparison-free walk of the same recurrence
    ; dict_lookup and dict_resize_to use.  CPython's insertdict does exactly
    ; this: find_empty_slot, not a second lookup.  A rebuilt table has no
    ; dummies in it, so EMPTY is the only thing to look for.
    mov rcx, [rbx + PyDictObject.capacity]
    dec rcx                     ; mask
    mov r12, r13
    and r12, rcx                ; slot
    mov r8, r13                 ; perturb
.ds_empty_probe:
    mov rsi, [rbx + PyDictObject.dk_indices]
    cmp qword [rsi + r12*8], DICT_IX_EMPTY
    je .ds_have_room
    DICT_PROBE_NEXT r12, r8, rcx
    jmp .ds_empty_probe

.ds_have_room:
    mov rax, [rbx + PyDictObject.dk_nentries]
    mov rcx, [rbx + PyDictObject.entries]
    imul rdx, rax, DICT_ENTRY_SIZE
    add rcx, rdx
    mov [rcx + DictEntry.hash], r13
    mov r8d, [rbp - DS_STEAL]
    mov rdx, [rbp - DS_KEY]
    mov [rcx + DictEntry.key], rdx
    test r8d, 2
    jnz .ds_key_owned
    INCREF_V rdx, rsi
.ds_key_owned:
    mov rdx, [rbp - DS_VAL]
    mov [rcx + DictEntry.value], rdx
    test r8d, 1
    jnz .ds_val_owned
    INCREF_V rdx, rsi
.ds_val_owned:

    ; point the sparse slot at it
    mov rcx, [rbx + PyDictObject.dk_indices]
    mov [rcx + r12*8], rax
    HG_HAPPENS_BEFORE rbx
    inc qword [rbx + PyDictObject.dk_nentries]
    inc qword [rbx + PyDictObject.ob_size]

.ds_bump:
    DICT_STAMP_KEYS_VERSION rbx, rax
    OBJ_UNLOCK rbx
.ds_done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.ds_no_memory:
    OBJ_UNLOCK rbx
    SET_EXC exc_MemoryError_type, ""
.ds_raised:
    ; A key's __eq__ or __hash__ raised.  Nothing was stored; caller keeps refs.
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_set_impl

;; ============================================================================
;; dict_setdefault(rdi=dict, rsi=key Value, rdx=default Value) -> rax = Value
;; Fails: 0
;;
;; Single-pass setdefault: hashes and probes once under OBJ_LOCK.  On hit,
;; returns an owned reference to the existing value; on miss, inserts default
;; and returns an owned reference to it.
;; ============================================================================
DSD_DICT  equ 8
DSD_KEY   equ 16
DSD_DEF   equ 24
DSD_FRAME equ 40            ; + 3 pushes = 64, 16-aligned
DEF_FUNC dict_setdefault, DSD_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - DSD_DICT], rdi
    mov [rbp - DSD_KEY], rsi
    mov [rbp - DSD_DEF], rdx

    call dict_lookup            ; rax = index or -1/-2, rdx = slot, r8 = hash
    mov rbx, [rbp - DSD_DICT]
    test rax, rax
    js .dsd_miss

    ; Hit: pin existing value under OBJ_LOCK and return.
    mov rcx, [rbx + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    mov r12, [rcx + rax + DictEntry.value]
    INCREF_V r12, rdx
    OBJ_UNLOCK rbx
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dsd_miss:
    cmp rax, -1
    jne .dsd_raised             ; -2: already unlocked by dict_lookup
    mov r12, rdx                ; indices slot
    mov r13, r8                 ; hash

    ; Update dk_kind if key is not an exact str.
    cmp dword [rbx + PyDictObject.dk_kind], 0
    je .dsd_kind_known
    mov rax, [rbp - DSD_KEY]
    V_TEST_PTR rax, rcx
    ja .dsd_not_str
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .dsd_kind_known
.dsd_not_str:
    mov dword [rbx + PyDictObject.dk_kind], 0
.dsd_kind_known:

    ; Room for one more, counting deleted slots as dict_set_impl does.
    mov rax, [rbx + PyDictObject.ob_size]
    add rax, [rbx + PyDictObject.dk_tombstones]
    inc rax
    mov rcx, [rbx + PyDictObject.capacity]
    mov rdx, rcx
    shr rdx, 2
    lea rdx, [rdx + rdx*2]      ; capacity * 3/4
    cmp rax, rdx
    jle .dsd_have_room

    mov rdi, rbx
    call dict_resize
    test eax, eax
    jz .dsd_no_memory
    mov rcx, [rbx + PyDictObject.capacity]
    dec rcx
    mov r12, r13
    and r12, rcx
    mov r8, r13
.dsd_empty_probe:
    mov rsi, [rbx + PyDictObject.dk_indices]
    cmp qword [rsi + r12*8], DICT_IX_EMPTY
    je .dsd_have_room
    DICT_PROBE_NEXT r12, r8, rcx
    jmp .dsd_empty_probe

.dsd_have_room:
    mov rax, [rbx + PyDictObject.dk_nentries]
    mov rcx, [rbx + PyDictObject.entries]
    imul rdx, rax, DICT_ENTRY_SIZE
    add rcx, rdx
    mov [rcx + DictEntry.hash], r13
    mov rdx, [rbp - DSD_KEY]
    mov [rcx + DictEntry.key], rdx
    INCREF_V rdx, rsi
    mov rdx, [rbp - DSD_DEF]
    mov [rcx + DictEntry.value], rdx
    ; Two refs: one owned by the dict entry, one returned to caller.
    INCREF_V rdx, rsi
    INCREF_V rdx, rsi

    mov rcx, [rbx + PyDictObject.dk_indices]
    mov [rcx + r12*8], rax
    HG_HAPPENS_BEFORE rbx
    inc qword [rbx + PyDictObject.dk_nentries]
    inc qword [rbx + PyDictObject.ob_size]
    DICT_STAMP_KEYS_VERSION rbx, rax
    OBJ_UNLOCK rbx

    ; Track dict outside OBJ_LOCK if still untracked.
    cmp qword [rbx - GC_HEAD_SIZE + PyGC_Head.gc_next], 0
    jne .dsd_ret_def
    mov rdi, rbx
    mov rsi, [rbp - DSD_KEY]
    mov rdx, [rbp - DSD_DEF]
    call dict_maybe_track
.dsd_ret_def:
    mov rax, [rbp - DSD_DEF]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.dsd_no_memory:
    OBJ_UNLOCK rbx
    SET_EXC exc_MemoryError_type, ""
.dsd_raised:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_setdefault

;; ============================================================================
;; dict_dealloc(rdi=PyDictObject *self) -> void
;; Free all entries, then free dict
;; ============================================================================
DEF_FUNC dict_dealloc                   ; 4 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r13, [rbx + PyDictObject.dk_nentries]
    test r13, r13
    jz .dde_done
    mov r12, [rbx + PyDictObject.entries]
    imul r13, r13, DICT_ENTRY_SIZE
    add r13, r12
    mov r14, [rel v_ptr_max_m1]
.dde_loop:
    mov rdi, [r12 + DictEntry.key]
    lea rsi, [rdi - 1]
    cmp rsi, r14
    jbe .dde_key_ptr
.dde_after_key:
    mov rdi, [r12 + DictEntry.value]
    lea rsi, [rdi - 1]
    cmp rsi, r14
    jbe .dde_val_ptr
.dde_next:
    add r12, DICT_ENTRY_SIZE
    cmp r12, r13
    jb .dde_loop
    jmp .dde_done
.dde_key_ptr:
    DECREF_OBJ rdi, rsi
    jmp .dde_after_key
.dde_val_ptr:
    DECREF_OBJ rdi, rsi
    jmp .dde_next
.dde_done:
    mov rdi, [rbx + PyDictObject.entries]
    CMP_SYM rdi, dict_empty_entries
    je .dde_no_idx              ; the shared table; both halves are static
    test rdi, rdi
    jz .dde_no_entries
    call ap_free
.dde_no_entries:
    mov rdi, [rbx + PyDictObject.dk_indices]
    test rdi, rdi
    jz .dde_no_idx
    call ap_free
.dde_no_idx:
    ; gc_dealloc counts a free; an instance's own dict was never counted.
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_INST_PRIVATE
    jz .dde_counted
    inc qword [gs:ThreadState.ts_gen0_count]
.dde_counted:
    mov rdi, rbx
    call gc_dealloc
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_dealloc

;; ============================================================================
;; dict_len(PyObject *self) -> int64_t
;; Returns ob_size (number of items)
;; ============================================================================
DEF_FUNC_BARE dict_len
%ifdef HELGRIND
    OBJ_LOCK rdi
    mov rax, [rdi + PyDictObject.ob_size]
    OBJ_UNLOCK rdi
%else
    mov rax, [rdi + PyDictObject.ob_size]
%endif
    ret
END_FUNC dict_len

;; ============================================================================
;; dict_subscript(rdi = dict, rsi = key Value) -> rax = the value, as a Value
;; mp_subscript: look up the key; a dict SUBCLASS with a __missing__ answers
;; its own misses, and anything else raises KeyError naming the key.
;; Fails: 0
;; ============================================================================
DSUB_DICT  equ 8
DSUB_FRAME equ 24           ; + 1 push = 32, 16-aligned
DEF_FUNC dict_subscript, DSUB_FRAME
    push rbx

    mov [rbp - DSUB_DICT], rdi ; the mapping, for __missing__ below
    mov rbx, rsi               ; save the key Value for the error message
    call dict_get          ; both take a key Value (returns owned Value)
    ERR_PENDING .ds_missing_raised
    test rax, rax              ; a Value, and 0 is the only miss
    jz .key_error
    pop rbx
    leave
    ret

.key_error:
    ; A dict SUBCLASS gets to answer for itself first.  CPython's
    ; dict_subscript asks __missing__ on any mapping that is not exactly a
    ; dict, and collections.defaultdict is only the best-known user of it:
    ; urllib.parse.quote builds a memoising dict subclass exactly this way, so
    ; quoting any character that was not already cached raised KeyError.
    mov rax, [rbp - DSUB_DICT]
    mov rax, [rax + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .plain_key_error

    mov rdi, [rbp - DSUB_DICT]
    mov rsi, rbx
    CSTRING rdx, "__missing__"
    extern dunder_call_2
    call dunder_call_2          ; err: 0, absent or raised, falls through `jnz .ds_missing_answered`
    test rax, rax
    jnz .ds_missing_answered
    ; 0 is "no __missing__" or "it raised"; only the first falls through to
    ; the KeyError this lookup was always going to give.
    cmp qword [gs:ThreadState.current_exception], 0
    jne .ds_missing_raised

.plain_key_error:
    ; The key itself is the argument, as in CPython: d["k"] reports
    ; KeyError('k'), not a fixed "key not found".  rbx already holds it.
    mov rdi, rbx               ; the key Value, saved on entry
    extern set_key_error
    call set_key_error
    jmp .ds_missing_raised

.ds_missing_answered:
    ; dunder_call_2 returns a packed Value, which matches this function's
    ; return convention directly (no unpacking).
    pop rbx
    leave
    ret

.ds_missing_raised:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dict_subscript

;; ============================================================================
;; dict_ass_subscript(rdi=dict, rsi=key Value, rdx=value Value) -> rax = 0
;; A value Value of 0 (NULL) means "delete this key".
;; mp_ass_subscript: set key=value or delete key from dict
;; Fails: -1
;; ============================================================================
DEF_FUNC_BARE dict_ass_subscript
    ; A NULL Value is 0 and no real Value is, so this test needs no tag
    test rdx, rdx
    jz .das_delete
    jmp dict_set
.das_delete:
    jmp dict_del
END_FUNC dict_ass_subscript

;; ============================================================================
;; dict_del_opt(rdi=dict, rsi=key Value) -> 0 on success, -1 on a miss
;; dict_del(rdi=dict, rsi=key Value) -> 0 on success; KeyError on a miss
;; Fails: -1
;;
;; For dict_del every -1 is a failure with the exception pending.  For
;; dict_del_opt -1 alone is "it was never there", and -1 with an exception
;; pending is a key's __eq__ that raised.
;;
;; Delete key from dict.  DECREFs both key and value.
;;
;; The two entry points differ only on a miss: dict_del raises KeyError, while
;; dict_del_opt returns -1 silently (so DELETE_NAME can fall back from locals
;; to globals and raise NameError).
;; ============================================================================
DD_DICT  equ 8
DD_KEYV  equ 16
DD_QUIET equ 24             ; answer -1 instead of raising
DD_VAL   equ 32             ; the value, held while the key is released
DD_EXPECT equ 40            ; if non-zero, only delete when entry.value == DD_EXPECT
DD_FRAME equ 48             ; + 2 pushes = 64
global dict_del_opt
DEF_FUNC dict_del_opt, DD_FRAME
    push rbx
    push r12
    mov [rbp - DD_DICT], rdi
    mov [rbp - DD_KEYV], rsi
    mov qword [rbp - DD_QUIET], 1
    mov qword [rbp - DD_EXPECT], 0
    jmp dict_del.dd_body
END_FUNC dict_del_opt

;; dict_del_if_val(rdi=dict, rsi=key Value, rdx=expected Value) -> rax = 0 (or -1 on error)
;; Atomically delete key only if its current stored Value equals expected.
;; Missing key or mismatched value is a no-op returning 0.
global dict_del_if_val
DEF_FUNC dict_del_if_val, DD_FRAME
    push rbx
    push r12
    mov [rbp - DD_DICT], rdi
    mov [rbp - DD_KEYV], rsi
    mov qword [rbp - DD_QUIET], 2
    mov [rbp - DD_EXPECT], rdx
    jmp dict_del.dd_body
END_FUNC dict_del_if_val

;; dict_del(rdi=dict, rsi=key Value) -> rax = 0
;; Fails: -1
;; The other entry to the body above: a miss is a KeyError.
DEF_FUNC dict_del, DD_FRAME
    push rbx
    push r12
    mov [rbp - DD_DICT], rdi
    mov [rbp - DD_KEYV], rsi
    mov qword [rbp - DD_QUIET], 0
    mov qword [rbp - DD_EXPECT], 0
.dd_body:

    call dict_lookup            ; rax = index or -1, rdx = slot
    mov rbx, [rbp - DD_DICT]
    test rax, rax
    js .dd_missing
    mov r12, rdx                ; the slot to mark dummy

    ; Hole the dense entry.  It keeps its position so the surrounding order
    ; is preserved; the index array forgets it.
    mov rcx, [rbx + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rcx, rax
    mov rdi, [rcx + DictEntry.key]
    mov rsi, [rcx + DictEntry.value]
    mov rdx, [rbp - DD_EXPECT]
    test rdx, rdx
    jz .dd_do_del
    cmp rsi, rdx
    jne .dd_mismatch
.dd_do_del:
    mov [rbp - DD_VAL], rsi
    mov qword [rcx + DictEntry.key], 0
    mov qword [rcx + DictEntry.value], 0
    mov qword [rcx + DictEntry.hash], ENTRY_TOMBSTONE_HASH

    ; EVERY change to the table is made before either reference is released.
    ;
    ; A DECREF can invoke __del__, which may clear() this dict and redirect
    ; dk_indices to read-only dict_empty_indices; updating dk_indices, counts,
    ; and version before releasing either reference keeps the table consistent.
    mov rcx, [rbx + PyDictObject.dk_indices]
    mov qword [rcx + r12*8], DICT_IX_DUMMY
    dec qword [rbx + PyDictObject.ob_size]
    inc qword [rbx + PyDictObject.dk_tombstones]
    DICT_STAMP_KEYS_VERSION rbx, rax
    OBJ_UNLOCK rbx
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .dd_release
    mov r12, rdi
    call ic_read_quiesce
    mov rdi, r12

.dd_release:
    ; The table no longer refers to either of these, so whatever a __del__
    ; does with the dict from here finds it consistent.
    DECREF_V rdi, rax
    mov rdi, [rbp - DD_VAL]
    DECREF_V rdi, rax
.dd_done:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.dd_mismatch:
    OBJ_UNLOCK rbx
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.dd_missing:
    cmp rax, -1
    jne .dd_fail                ; -2: __eq__ raised (already unlocked)
    OBJ_UNLOCK rbx
    mov rax, [rbp - DD_QUIET]
    test rax, rax
    jz .dd_raise
    cmp rax, 2
    je .dd_done                 ; dict_del_if_val: already deleted concurrently
.dd_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
.dd_raise:
    mov rdi, [rbp - DD_KEYV]
    call set_key_error
    jmp .dd_fail
END_FUNC dict_del

; dict_repr is in src/repr.asm
extern dict_repr

;; ============================================================================
;; dict_tp_iter(PyDictObject *dict) -> PyDictIterObject*
;; Create a new dict key iterator.
;; rdi = dict
;; ============================================================================
DTI_RES   equ 8             ; the new iterator
DTI_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC dict_tp_iter, DTI_FRAME
    push rbx

    mov rbx, rdi               ; save dict

    ; gc_alloc, not ap_malloc: the iterator holds the dict, and a dict holding
    ; its own iterator or its own view is a cycle only the collector can break.
    mov edi, PyDictIterObject_size
    lea rsi, [rel dict_iter_type]
    call gc_alloc

    mov [rax + PyDictIterObject.it_dict], rbx
    mov qword [rax + PyDictIterObject.it_index], 0
    mov qword [rax + PyDictIterObject.it_kind], 0  ; 0 = keys
    ; Snapshot ob_size and dk_keys_version under lock: ob_size catches size
    ; changes, dk_keys_version catches delete+insert key changes without
    ; rejecting in-place value rebinds (which bump only dk_version).
    OBJ_LOCK rbx
    mov rcx, [rbx + PyDictObject.ob_size]
    mov rdx, [rbx + PyDictObject.dk_keys_version]
    OBJ_UNLOCK rbx
    mov [rax + PyDictIterObject.it_version], rcx
    mov [rax + PyDictIterObject.it_keys_version], rdx

    ; INCREF the dict
    mov [rbp - DTI_RES], rax
    mov rdi, rbx
    call obj_incref
    mov rdi, [rbp - DTI_RES]
    call gc_track
    mov rax, [rbp - DTI_RES]

    pop rbx
    leave
    ret
END_FUNC dict_tp_iter

;; ============================================================================
;; dict_iter_next(PyDictIterObject *self) -> (rax=key, edx=key_tag) or 0 (NULL Value)
;; Return next key, or 0 (NULL Value) if exhausted.
;; Scans entries for next non-empty slot.
;; rdi = iterator
;; Fails: 0?
;; ============================================================================
extern exc_RuntimeError_type

DEF_FUNC_BARE dict_iter_next
    ; Mutation detection: lock underlying dict while scanning
    mov r11, [rdi + PyDictIterObject.it_dict]         ; dict
    test r11, r11
    jz .di_done                 ; already dropped, or cleared by the collector
    OBJ_LOCK r11
    mov rcx, [r11 + PyDictObject.ob_size]
    cmp rcx, [rdi + PyDictIterObject.it_version]
    jne .di_mutation_error
    mov rcx, [r11 + PyDictObject.dk_keys_version]
    cmp rcx, [rdi + PyDictIterObject.it_keys_version]
    jne .di_keys_mutation_error

    mov r10, [rdi + PyDictIterObject.it_kind]         ; 0=keys, 1=values, 2=items
    mov rcx, [rdi + PyDictIterObject.it_index]        ; current index
    mov rdx, [r11 + PyDictObject.capacity]            ; capacity
    mov rsi, [r11 + PyDictObject.entries]             ; entries ptr

.di_scan:
    cmp rcx, rdx
    jge .di_exhausted

    ; Check if entry at index has a key (key_tag != NULL Value)
    imul rax, rcx, DictEntry_size
    add rax, rsi
    ENTRY_CLASSIFY rax, .di_skip, .di_skip

    ; Found a valid entry — advance index
    inc rcx
    mov [rdi + PyDictIterObject.it_index], rcx

    ; Branch on kind
    cmp r10, 1
    je .di_return_value
    ja .di_return_item

    ; kind=0: return key
    mov rax, [rax + DictEntry.key]
    INCREF_V rax, rdx
    OBJ_UNLOCK r11
    ret

.di_return_value:
    ; kind=1: return value
    mov rax, [rax + DictEntry.value]
    INCREF_V rax, rdx
    OBJ_UNLOCK r11
    ret

.di_return_item:
    ; kind=2: pin both key and value under lock, unlock, then allocate 2-tuple
    push rbx
    push r12
    mov rbx, [rax + DictEntry.key]
    INCREF_V rbx, rdx
    mov r12, [rax + DictEntry.value]
    INCREF_V r12, rdx
    OBJ_UNLOCK r11

    mov edi, 2
    extern tuple_new
    sub rsp, 8                  ; no frame: 2 pushes + 8 keeps the call aligned
    call tuple_new
    add rsp, 8
    mov r9, [rax + PyTupleObject.ob_item]
    mov [r9], rbx
    mov [r9 + 8], r12

    pop r12
    pop rbx
    ret

.di_skip:
    inc rcx
    jmp .di_scan

.di_exhausted:
    mov [rdi + PyDictIterObject.it_index], rcx
    OBJ_UNLOCK r11
    xor eax, eax
    xchg [rdi + PyDictIterObject.it_dict], rax
    test rax, rax
    jz .di_done
    push rdi
    mov rdi, rax
    call obj_decref
    pop rdi
.di_done:
    RET_NULL
    ret

.di_mutation_error:
    OBJ_UNLOCK r11
    sub rsp, 8                  ; no frame here; the call wants rsp aligned
    SET_EXC exc_RuntimeError_type, "dictionary changed size during iteration"
    add rsp, 8
    RET_NULL
    ret

.di_keys_mutation_error:
    OBJ_UNLOCK r11
    sub rsp, 8                  ; no frame here; the call wants rsp aligned
    SET_EXC exc_RuntimeError_type, "dictionary keys changed during iteration"
    add rsp, 8
    RET_NULL
    ret
END_FUNC dict_iter_next

;; ============================================================================
;; dict_iter_dealloc(rdi=PyDictIterObject *self) -> void
;; ============================================================================
DEF_FUNC_LOCAL dict_iter_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF the dict
    mov rdi, [rbx + PyDictIterObject.it_dict]
    call obj_decref

    ; Free self
    mov rdi, rbx
    call gc_dealloc

    pop rbx
    leave
    ret
END_FUNC dict_iter_dealloc

;; ============================================================================
;; dict_iter_self(PyObject *self) -> self with INCREF
;; ============================================================================
DEF_FUNC_BARE_LOCAL dict_iter_self
    INCREF rdi
    mov rax, rdi
    ret
END_FUNC dict_iter_self

;; ============================================================================
;; dict_contains(rdi=dict, rsi=key, edx=key_tag) -> int (0 or 1)
;; Fails: -1
;; For the 'in' operator: checks if key exists in dict.
;; ============================================================================
DEF_FUNC dict_contains, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dict_lookup            ; rax = entries index (locked), -1 (locked), or -2 (unlocked)
    cmp rax, -2
    je .dc_raised
    OBJ_UNLOCK rbx
    cmp rax, -1
    setne al
    movzx eax, al
    pop rbx
    leave
    ret
.dc_raised:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dict_contains

;; dict_pop_key(rdi=dict, rsi=key Value) -> rax = owned value Value, or 0
;;   rdx = -1 on miss, -2 on error (exception pending).  Atomic lookup+delete.
DPK_VAL   equ 8
DPK_FRAME equ 24                ; + 3 pushes = 48, 16-aligned
global dict_pop_key
DEF_FUNC dict_pop_key, DPK_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    call dict_lookup
    test rax, rax
    js .dpk_miss
    mov r12, rdx                ; indices slot
    mov rcx, [rbx + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    add rcx, rax
    mov r13, [rcx + DictEntry.key]
    mov rax, [rcx + DictEntry.value]
    mov [rbp - DPK_VAL], rax    ; owned value to return
    mov qword [rcx + DictEntry.key], 0
    mov qword [rcx + DictEntry.value], 0
    mov qword [rcx + DictEntry.hash], ENTRY_TOMBSTONE_HASH
    mov rcx, [rbx + PyDictObject.dk_indices]
    mov qword [rcx + r12*8], DICT_IX_DUMMY
    dec qword [rbx + PyDictObject.ob_size]
    inc qword [rbx + PyDictObject.dk_tombstones]
    DICT_STAMP_KEYS_VERSION rbx, rax
    OBJ_UNLOCK rbx
    test dword [rbx + PyDictObject.dk_flags], DICT_FLAG_IC_SHARED
    je .dpk_no_quiesce
    call ic_read_quiesce
.dpk_no_quiesce:
    DECREF_V r13, rcx           ; release key outside lock
    mov rax, [rbp - DPK_VAL]
    pop r13
    pop r12
    pop rbx
    leave
    ret
.dpk_miss:
    mov rdx, rax                ; -1 or -2
    cmp rax, -1
    jne .dpk_unlocked
    OBJ_UNLOCK rbx
.dpk_unlocked:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_pop_key


; dict_nb_or, dict_nb_ior, dict_richcompare live in pyo/dict/ops.asm
extern dict_nb_or
extern dict_nb_ior
extern dict_richcompare

;; ============================================================================
;; dict_reversed(args, nargs) -> PyDictIterObject* (reverse key iterator)
;; Called as dict.__reversed__(self).
;; args[0] = dict (self), nargs = 1
;; ============================================================================
DRV_RES   equ 8             ; the new iterator
DRV_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC dict_reversed, DRV_FRAME
    push rbx
    ; args[0] = self (dict)
    mov rax, [rdi]             ; dict payload

    mov rbx, rax               ; rbx = dict

    mov edi, PyDictIterObject_size
    lea rsi, [rel dict_rev_iter_type]
    call gc_alloc

    mov [rax + PyDictIterObject.it_dict], rbx
    mov qword [rax + PyDictIterObject.it_kind], 0  ; 0 = keys
    ; Snapshot capacity and SIZE together under OBJ_LOCK so it_index is
    ; consistent with the table size.
    OBJ_LOCK rbx
    mov rcx, [rbx + PyDictObject.capacity]
    dec rcx
    mov [rax + PyDictIterObject.it_index], rcx
    mov rcx, [rbx + PyDictObject.ob_size]
    mov rdx, [rbx + PyDictObject.dk_keys_version]
    OBJ_UNLOCK rbx
    mov [rax + PyDictIterObject.it_version], rcx
    mov [rax + PyDictIterObject.it_keys_version], rdx

    ; INCREF the dict
    mov [rbp - DRV_RES], rax
    mov rdi, rbx
    call obj_incref
    mov rdi, [rbp - DRV_RES]
    call gc_track
    mov rax, [rbp - DRV_RES]

    pop rbx
    leave
    ret
END_FUNC dict_reversed

;; ============================================================================
;; dict_rev_iter_next(PyDictIterObject *self) -> (rax=key, edx=key_tag) or NULL
;; Like dict_iter_next but scans backwards (decrements index).
;; Fails: 0?
;; ============================================================================
DEF_FUNC_BARE_LOCAL dict_rev_iter_next
    ; Mutation detection: lock underlying dict while scanning
    mov r11, [rdi + PyDictIterObject.it_dict]
    test r11, r11
    jz .dri_done                ; already dropped, or cleared by the collector
    OBJ_LOCK r11
    mov rcx, [r11 + PyDictObject.ob_size]
    cmp rcx, [rdi + PyDictIterObject.it_version]
    jne .dri_mutation_error

    mov rcx, [rdi + PyDictIterObject.it_index]        ; current index
    mov rsi, [r11 + PyDictObject.entries]             ; entries ptr

.dri_scan:
    test rcx, rcx
    js .dri_exhausted           ; index < 0 → done

    ; Check if entry at index has a valid key
    imul rax, rcx, DictEntry_size
    add rax, rsi
    ENTRY_CLASSIFY rax, .dri_skip, .dri_skip

    ; Found a valid entry — save decremented index
    dec rcx
    mov [rdi + PyDictIterObject.it_index], rcx

    mov r10, [rdi + PyDictIterObject.it_kind]
    cmp r10, 1
    je .dri_return_value
    ja .dri_return_item

    ; Return key
    mov rax, [rax + DictEntry.key]
    INCREF_V rax, rdx
    OBJ_UNLOCK r11
    ret

.dri_return_value:
    mov rax, [rax + DictEntry.value]
    INCREF_V rax, rdx
    OBJ_UNLOCK r11
    ret

.dri_return_item:
    push rbx
    push r12
    mov rbx, [rax + DictEntry.key]
    INCREF_V rbx, rdx
    mov r12, [rax + DictEntry.value]
    INCREF_V r12, rdx
    OBJ_UNLOCK r11
    mov edi, 2
    sub rsp, 8                  ; no frame: 2 pushes + 8 keeps the call aligned
    call tuple_new
    add rsp, 8
    mov r9, [rax + PyTupleObject.ob_item]
    mov [r9], rbx
    mov [r9 + 8], r12
    pop r12
    pop rbx
    ret

.dri_skip:
    dec rcx
    jmp .dri_scan

.dri_exhausted:
    mov [rdi + PyDictIterObject.it_index], rcx
    OBJ_UNLOCK r11
    xor eax, eax
    xchg [rdi + PyDictIterObject.it_dict], rax
    test rax, rax
    jz .dri_done
    push rdi
    mov rdi, rax
    call obj_decref
    pop rdi
.dri_done:
    RET_NULL
    ret

.dri_mutation_error:
    OBJ_UNLOCK r11
    sub rsp, 8                  ; no frame here; the call wants rsp aligned
    SET_EXC exc_RuntimeError_type, "dictionary changed size during iteration"
    add rsp, 8
    RET_NULL
    ret
END_FUNC dict_rev_iter_next

;; ============================================================================
;; Data section
;; ============================================================================
section .data

global dict_version_clock
dict_version_clock: dq 0x1000

; dict_repr_str removed - repr now in src/repr.asm
section .rodata
dict_iter_name: db "dict_keyiterator", 0
dict_value_iter_name: db "dict_valueiterator", 0
dict_item_iter_name: db "dict_itemiterator", 0
dict_rev_iter_name: db "dict_reversekeyiterator", 0

dict_name_str: db "dict", 0

section .data
; Dict mapping methods
align 8
global dict_mapping_methods
dict_mapping_methods:
    dq dict_len                 ; mp_length
    dq dict_subscript           ; mp_subscript
    dq dict_ass_subscript       ; mp_ass_subscript

; Dict number methods (for | operator)
align 8
dict_number_methods:
    dq 0                        ; nb_add          +0
    dq 0                        ; nb_subtract     +8
    dq 0                        ; nb_multiply     +16
    dq 0                        ; nb_remainder    +24
    dq 0                        ; nb_divmod       +32
    dq 0                        ; nb_power        +40
    dq 0                        ; nb_negative     +48
    dq 0                        ; nb_positive     +56
    dq 0                        ; nb_absolute     +64
    dq 0                        ; nb_bool         +72
    dq 0                        ; nb_invert       +80
    dq 0                        ; nb_lshift       +88
    dq 0                        ; nb_rshift       +96
    dq 0                        ; nb_and          +104
    dq 0                        ; nb_xor          +112
    dq dict_nb_or               ; nb_or           +120 (dict merge |)
    dq 0                        ; nb_int          +128
    dq 0                        ; nb_float        +136
    dq 0                        ; nb_floor_divide +144
    dq 0                        ; nb_true_divide  +152
    dq 0                        ; nb_index        +160
    ; Inplace slots
    dq 0                        ; nb_iadd         +168
    dq 0                        ; nb_isub         +176
    dq 0                        ; nb_imul         +184
    dq 0                        ; nb_irem         +192
    dq 0                        ; nb_ipow         +200
    dq 0                        ; nb_ilshift      +208
    dq 0                        ; nb_irshift      +216
    dq 0                        ; nb_iand         +224
    dq 0                        ; nb_ixor         +232
    dq dict_nb_ior              ; nb_ior          +240 (dict inplace merge |=)
    dq 0                        ; nb_ifloor_divide +248
    dq 0                        ; nb_itrue_divide +256
    dq 0 ; nb_matmul
    dq 0 ; nb_imatmul

; Dict sequence methods (for 'in' operator)
align 8
global dict_sequence_methods
dict_sequence_methods:
    dq dict_len                 ; sq_length
    dq 0                        ; sq_concat
    dq 0                        ; sq_repeat
    dq 0                        ; sq_item
    dq 0                        ; sq_ass_item
    dq dict_contains            ; sq_contains
    dq 0                        ; sq_inplace_concat
    dq 0                        ; sq_inplace_repeat

; Dict type object
align 8
global dict_type
dict_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq dict_name_str            ; tp_name
    dq PyDictObject_size        ; tp_basicsize
    dq dict_dealloc             ; tp_dealloc
    dq dict_repr                ; tp_repr
    dq dict_repr                ; tp_str
    extern hash_not_implemented
    dq hash_not_implemented     ; tp_hash (raises TypeError)
    dq 0                ; tp_call  (instances are not callable)
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq dict_richcompare         ; tp_richcompare
    dq dict_tp_iter             ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq dict_type_call       ; tp_new  (constructor)
    dq dict_number_methods      ; tp_as_number
    dq dict_sequence_methods    ; tp_as_sequence (for 'in' operator)
    dq dict_mapping_methods     ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_DICT_SUBCLASS | TYPE_FLAG_MAPPING ; tp_flags
    dq 0                        ; tp_bases
    dq dict_traverse                        ; tp_traverse
    dq dict_clear_gc                        ; tp_clear
    dq 0          ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Dict key iterator type
align 8
global dict_iter_type
dict_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq dict_iter_name           ; tp_name
    dq PyDictIterObject_size    ; tp_basicsize
    dq dict_iter_dealloc        ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq dict_iter_self           ; tp_iter (return self)
    dq dict_iter_next           ; tp_iternext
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
    dq iter_clear_one                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; The values and items iterators differ from the keys iterator in nothing
; but their name, which is what `type(iter(d.items())).__name__` answers
; and what a default repr prints.  One shared type called them all
; dict_keyiterator.
align 8
global dict_value_iter_type
dict_value_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq dict_value_iter_name           ; tp_name
    dq PyDictIterObject_size    ; tp_basicsize
    dq dict_iter_dealloc        ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq dict_iter_self           ; tp_iter (return self)
    dq dict_iter_next           ; tp_iternext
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
    dq iter_clear_one                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global dict_item_iter_type
dict_item_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq dict_item_iter_name           ; tp_name
    dq PyDictIterObject_size    ; tp_basicsize
    dq dict_iter_dealloc        ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq dict_iter_self           ; tp_iter (return self)
    dq dict_iter_next           ; tp_iternext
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
    dq iter_clear_one                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Dict reverse key iterator type
align 8
global dict_rev_iter_type
dict_rev_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq dict_rev_iter_name       ; tp_name
    dq PyDictIterObject_size    ; tp_basicsize
    dq dict_iter_dealloc        ; tp_dealloc (reuse forward iter dealloc)
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq dict_iter_self           ; tp_iter (return self)
    dq dict_rev_iter_next       ; tp_iternext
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
    dq iter_clear_one                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set


section .rodata

;; ============================================================================
;; The table every empty dict points at.
;;
;; Empty dicts point at this shared immortal table (matching CPython's
;; Py_EMPTY_KEYS) so creating `{}` or an empty **kwargs / instance __dict__
;; allocates no hash tables until the first insert.
;;
;; The capacity is ONE, and that is what makes it safe rather than a special
;; case.  Reads need no arm at all: dict_lookup masks the hash to the single
;; slot, finds DICT_IX_EMPTY and answers miss.  Writes cannot reach it
;; either, because dict_set's room test is `dk_nentries + 1 > capacity*3/4`
;; and 3/4 of one is zero, so the very first insert resizes to a real table
;; before it stores anything.
;;
;; It lives in .rodata, so "no write path can reach it" is enforced by the
;; page tables rather than by argument.
;; ============================================================================
align 8
global dict_empty_indices
dict_empty_indices:
    dq DICT_IX_EMPTY
global dict_empty_entries
dict_empty_entries:
    times DICT_ENTRY_SIZE / 8 dq 0

section .text



;; ============================================================================
;; GC traverse and clear.  These lived in gc.asm, which left the collector
;; holding the reference graph of every type in the system; a type's own
;; file is the only place that knows which of its fields are owned.
;; ============================================================================

;; ============================================================================
;; dict_traverse(rdi=PyDictObject *self) -> void
;; ============================================================================

DEF_FUNC dict_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    push r12
    push r13

    mov rbx, rdi
    mov r12, [rbx + PyDictObject.entries]
    mov r13, [rbx + PyDictObject.dk_nentries]
    test r13, r13
    jz .done
    cmp dword [rbx + PyDictObject.dk_kind], 0
    je .loop

    ; Every key is a str: nothing to visit.  A deleted entry's value is 0.
.str_loop:
    mov rdi, [r12 + DictEntry.value]
    VISIT_V rdi, rsi
    add r12, DICT_ENTRY_SIZE
    dec r13
    jnz .str_loop
    jmp .done

.loop:
    dec r13
    ; Check for empty/tombstone
    ENTRY_CLASSIFY r12, .next, .next

    ; Visit key
    mov rdi, [r12 + DictEntry.key]

    VISIT_V rdi, rsi
    ; Visit value
    mov rdi, [r12 + DictEntry.value]

    VISIT_V rdi, rsi

.next:
    add r12, DICT_ENTRY_SIZE
    test r13, r13
    jnz .loop
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC dict_traverse

;; dict_clear_gc(rdi=PyDictObject *self) -> void
DEF_FUNC_BARE dict_clear_gc
    jmp dict_clear_all
END_FUNC dict_clear_gc
