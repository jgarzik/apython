; pyo/list.asm - List type implementation
; Phase 9: dynamic array with amortized O(1) append

%include "macros.inc"
%include "object.inc"

extern exc_format
extern int_unwrap
extern exc_MemoryError_type
extern mem_fits_values
extern get_iterator_opt
extern int_is_integer
extern ap_malloc
extern gc_alloc
extern gc_track
extern gc_dealloc
extern ap_free
extern ap_realloc
extern ap_memmove
extern ap_memcpy
extern obj_decref
extern set_exception
extern exc_IndexError_type
extern slice_type
extern slice_indices_live
extern type_type
extern obj_richcompare
extern obj_richcompare_bool
extern obj_as_index_seq
extern recursion_limit
extern exc_RecursionError_type
extern str_type
extern str_char_table
extern set_list_sorting_error

;; ============================================================================
;; list_new(int64_t capacity) -> PyListObject*
;; Allocate a new empty list with given initial capacity
;; ============================================================================
LIST_POOL_MAX equ 80

;; ============================================================================
;; list_new(rdi = capacity) -> rax = PyListObject*, every slot zeroed
;; list_new_filled(rdi = n) -> rax = PyListObject* of capacity n, whose n
;;                             slots are UNINITIALISED
;;
;; Both go through list_new_from below; they differ only in where the zeroing
;; starts.  list_new_filled is for the four builders that write every one of
;; the n slots before anything can look -- copy, slice, concat, repeat -- and
;; on those the zeroing was pure waste: the array was filled with zeroes and
;; then immediately overwritten by an ap_memcpy of exactly the same length.
;;
;; The capacity is what was ASKED FOR, not max(n, something).  list_new_from
;; shares the static list_empty_items sentinel (allocated = 0) for a request of
;; ZERO so empty lists allocate no item buffer until first append/insert, while
;; list_new_filled(n) gets exactly n slots and zeroes nothing.
;; ============================================================================
DEF_FUNC_BARE list_new
    xor esi, esi                ; zero from slot 0: nothing is promised
    mov edx, 1                  ; track in GC
    jmp list_new_from
END_FUNC list_new

;; ============================================================================
;; list_new_untracked(rdi = capacity) -> rax = PyListObject* (NOT in GC lists)
;; For callers holding a lock (weakref_lock, subclass_lock, OBJ_LOCK) that must
;; not enter gc_track/gc_collect_gen while the lock is held.
;; ============================================================================
global list_new_untracked
DEF_FUNC_BARE list_new_untracked
    xor esi, esi
    xor edx, edx
    jmp list_new_from
END_FUNC list_new_untracked

;; ============================================================================
;; list_new_filled(rdi = n) -> rax = PyListObject*; see list_new above
;; ============================================================================
global list_new_filled
DEF_FUNC_BARE list_new_filled
    mov rsi, rdi                ; zero from slot n: the caller writes [0, n)
    mov edx, 1                  ; track in GC
    jmp list_new_from
END_FUNC list_new_filled

;; ============================================================================
;; list_new_filled_untracked(rdi = n) -> rax = PyListObject* (NOT in GC lists)
;; Caller must call gc_track after releasing its OBJ_LOCK.
;; ============================================================================
global list_new_filled_untracked
DEF_FUNC_BARE list_new_filled_untracked
    mov rsi, rdi
    xor edx, edx
    jmp list_new_from
END_FUNC list_new_filled_untracked

;; ============================================================================
;; list_new_from(rdi = capacity, rsi = first slot to zero, edx = track) -> rax
;;
;; The body the four entry points above share.  Not called from anywhere else.
;; ============================================================================
DEF_FUNC_LOCAL list_new_from
    push rbx
    push r12
    push r13
    push r14

    mov r14d, edx              ; r14d = whether to gc_track
    mov r13, rsi               ; r13 = first slot to zero
    mov r12, rdi               ; r12 = capacity

    ; Try this thread's list header pool first
    mov rdx, [gs:ThreadState.ts_self]
    mov rax, [rdx + ThreadState.ts_list_pool_head]
    test rax, rax
    jz .alloc_fresh
    ; Pop from pool: reuse dead header word 0 as next-link
    mov rcx, [rax]
    mov [rdx + ThreadState.ts_list_pool_head], rcx
    dec dword [rdx + ThreadState.ts_list_pool_count]
    TRACE_FREELIST_REUSE GC_HEAD_SIZE, PyListObject_size
    INIT_OBJ_RC_S rax, rcx ; reinit refcount
    mov rbx, rax
    jmp .init_fields

.alloc_fresh:
    ; Allocate PyListObject header (GC-tracked)
    mov edi, PyListObject_size
    lea rsi, [rel list_type]
    call gc_alloc
    mov rbx, rax               ; rbx = list (ob_ref_local=1, ob_type set)

.init_fields:
    mov qword [rbx + PyListObject.ob_size], 0
    mov [rbx + PyListObject.allocated], r12
    test r12, r12
    jnz .lnf_alloc_items
    ; Empty list: share static sentinel (non-NULL so ob_item==0 still means sorting).
    lea rax, [rel list_empty_items]
    mov [rbx + PyListObject.ob_item], rax
    jmp .lnf_no_zero

.lnf_alloc_items:
    ; Allocate the item array: capacity * 8, zeroed from first unpromised slot.
    mov rdi, r12
    shl rdi, 3
    call ap_malloc
    mov [rbx + PyListObject.ob_item], rax
    lea rdi, [rax + r13*8]
    mov rcx, r12
    sub rcx, r13               ; the slots the caller does not promise
    jbe .lnf_no_zero
    xor eax, eax
    cmp rcx, 4
    ja .lnf_zero_wide
    shl rcx, 3
    mov [rdi], rax
    mov [rdi + rcx - 8], rax
    cmp rcx, 16
    jbe .lnf_no_zero
    mov [rdi + 8], rax
    mov [rdi + rcx - 16], rax
    jmp .lnf_no_zero
.lnf_zero_wide:
    shl rcx, 3
    pxor xmm0, xmm0
    lea rdx, [rdi + rcx - 16]
.lnf_zero_loop:
    movdqu [rdi], xmm0
    add rdi, 16
    cmp rdi, rdx
    jb .lnf_zero_loop
    movdqu [rdx], xmm0
.lnf_no_zero:

    test r14d, r14d
    jz .lnf_no_track
    mov rdi, rbx
    call gc_track
.lnf_no_track:

    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_new_from

;; ============================================================================
;; list_copy(PyListObject *src) -> PyListObject* (shallow copy)
;; Creates a new list with same items, INCREFs each.
;; ============================================================================
DEF_FUNC list_copy, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi               ; src list
    OBJ_LOCK rbx
    mov r12, [rbx + PyListObject.ob_size]

    mov rdi, r12
    call list_new_filled_untracked
    mov r13, rax               ; new list
    mov [r13 + PyListObject.ob_size], r12

    test r12, r12
    jz .lc_unlock_done
    mov rdi, [r13 + PyListObject.ob_item]
    mov rsi, [rbx + PyListObject.ob_item]
    mov rdx, r12
    shl rdx, 3
    call ap_memcpy

    mov rax, [r13 + PyListObject.ob_item]
    xor ecx, ecx
    jmp .lc_incref_test
.lc_incref:
    mov rdi, [rax + rcx * 8]
    INCREF_V rdi, rsi
    inc rcx
.lc_incref_test:
    cmp rcx, r12
    jb .lc_incref

.lc_unlock_done:
    OBJ_UNLOCK rbx
    mov rdi, r13
    call gc_track
.lc_done:
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_copy

; Check 4 Values in xmm0 (2) and xmm1 (2) against xmm2 (all zeros).
; Top byte of every SmallInt (0xFF) and nearly every float is nonzero;
; pointers (and tiny positive floats) have top byte 0x00, setting bits 7/15.
%macro LIST_IMMEDIATE_GROUP 1
    pcmpeqb xmm0, xmm2
    pcmpeqb xmm1, xmm2
    por xmm0, xmm1
    pmovmskb %1, xmm0
    test %1, 0x8080
%endmacro

;; list_extend_from_list(rdi = dst list, rsi = src list) -> rax = 0, or -1 (sorting)
global list_extend_from_list
DEF_FUNC list_extend_from_list, 16  ; + 4 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                    ; dst
    mov r12, rsi                    ; src
    OBJ_LOCK2 rbx, r12

    cmp qword [rbx + PyListObject.ob_item], 0
    je .lefl_sorting
    mov r13, [r12 + PyListObject.ob_size]
    test r13, r13
    jz .lefl_done

    mov r14, [rbx + PyListObject.ob_size]
    add r14, r13
    cmp r14, [rbx + PyListObject.allocated]
    jbe .lefl_have_room

    mov rax, [rbx + PyListObject.allocated]
    shl rax, 1
    cmp rax, r14
    jae .lefl_cap
    mov rax, r14
.lefl_cap:
    mov rdi, rbx
    mov rsi, rax
    call list_grow_items
    ERR_NULL .lefl_no_memory

.lefl_have_room:
    mov rdi, [rbx + PyListObject.ob_item]
    mov rax, [rbx + PyListObject.ob_size]
    lea rdi, [rdi + rax*8]
    mov rsi, [r12 + PyListObject.ob_item]
    mov [rbx + PyListObject.ob_size], r14

    xor ecx, ecx
    cmp r13, 4
    jb .lefl_scalar
    lea r8, [r13 - 3]
    pxor xmm2, xmm2
.lefl_vec:
    movdqu xmm0, [rsi + rcx*8]
    movdqu xmm1, [rsi + rcx*8 + 16]
    movdqu [rdi + rcx*8], xmm0
    movdqu [rdi + rcx*8 + 16], xmm1
    LIST_IMMEDIATE_GROUP eax
    jnz .lefl_vec_incref
    add rcx, 4
    cmp rcx, r8
    jb .lefl_vec
    jmp .lefl_scalar

.lefl_vec_incref:
    lea r9, [rcx + 4]
.lefl_vi_loop:
    mov rax, [rdi + rcx*8]
    INCREF_V rax, rdx
    inc rcx
    cmp rcx, r9
    jb .lefl_vi_loop
    cmp rcx, r8
    jb .lefl_vec

.lefl_scalar:
    cmp rcx, r13
    jae .lefl_done
    mov rax, [rsi + rcx*8]
    mov [rdi + rcx*8], rax
    INCREF_V rax, rdx
    inc rcx
    jmp .lefl_scalar

.lefl_done:
    OBJ_UNLOCK2 rbx, r12
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lefl_no_memory:
    OBJ_UNLOCK2 rbx, r12
    jmp .lefl_refused
.lefl_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK2 rbx, r12
    call set_list_sorting_error
.lefl_refused:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_extend_from_list

;; ============================================================================
;; list_extend_from_dict(rdi = dst list, rsi = src dict, edx = kind) -> rax = 0
;;   kind: 0 = keys, 1 = values
;; Snapshot an exact dict's keys or values atomically under OBJ_LOCK2 so
;; free-threaded list(d) / list(d.keys()) / list(d.values()) / l.extend(d)
;; cannot race with concurrent dict mutations.
;; Fails: -1 (list is being sorted)
;; ============================================================================
LEFD_KIND  equ 8
LEFD_FRAME equ 16               ; + 4 pushes = 48, 16-aligned
global list_extend_from_dict
DEF_FUNC list_extend_from_dict, LEFD_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                    ; dst list
    mov r12, rsi                    ; src dict
    mov [rbp - LEFD_KIND], rdx
    OBJ_LOCK2 rbx, r12

    cmp qword [rbx + PyListObject.ob_item], 0
    je .lefd_sorting
    mov r13, [r12 + PyDictObject.ob_size]
    test r13, r13
    jz .lefd_done

    mov r14, [rbx + PyListObject.ob_size]
    add r14, r13
    cmp r14, [rbx + PyListObject.allocated]
    jbe .lefd_have_room

    mov rax, [rbx + PyListObject.allocated]
    shl rax, 1
    cmp rax, r14
    jae .lefd_cap
    mov rax, r14
.lefd_cap:
    mov rdi, rbx
    mov rsi, rax
    call list_grow_items
    ERR_NULL .lefd_no_memory

.lefd_have_room:
    mov r8, [rbx + PyListObject.ob_item]
    mov rax, [rbx + PyListObject.ob_size]
    lea r8, [r8 + rax*8]            ; write cursor
    mov rsi, [r12 + PyDictObject.entries]
    mov rcx, [r12 + PyDictObject.dk_nentries]
    mov r10, [rbp - LEFD_KIND]
    test rcx, rcx
    jz .lefd_store_size
.lefd_loop:
    ENTRY_CLASSIFY rsi, .lefd_next, .lefd_next
    test r10, r10
    jnz .lefd_val
    mov rdi, [rsi + DictEntry.key]
    jmp .lefd_put
.lefd_val:
    mov rdi, [rsi + DictEntry.value]
.lefd_put:
    mov [r8], rdi
    add r8, 8
    INCREF_V rdi, r9
.lefd_next:
    add rsi, DICT_ENTRY_SIZE
    dec rcx
    jnz .lefd_loop
.lefd_store_size:
    mov [rbx + PyListObject.ob_size], r14

.lefd_done:
    OBJ_UNLOCK2 rbx, r12
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lefd_no_memory:
    OBJ_UNLOCK2 rbx, r12
    jmp .lefd_refused
.lefd_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK2 rbx, r12
    call set_list_sorting_error
.lefd_refused:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_extend_from_dict

;; ============================================================================
;; list_extend_from_set(rdi = dst list, rsi = src set/frozenset) -> rax = 0
;; Snapshot an exact set or frozenset atomically under OBJ_LOCK2 so list(s),
;; sorted(s), and l.extend(s) allocate once and cannot race with concurrent
;; set mutations.
;; Fails: -1 (list is being sorted)
;; ============================================================================
global list_extend_from_set
DEF_FUNC list_extend_from_set
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                    ; dst list
    mov r12, rsi                    ; src set/frozenset
    OBJ_LOCK2 rbx, r12

    cmp qword [rbx + PyListObject.ob_item], 0
    je .lefs_sorting
    mov r13, [r12 + PySetObject.ob_size]
    test r13, r13
    jz .lefs_done

    mov r14, [rbx + PyListObject.ob_size]
    add r14, r13
    cmp r14, [rbx + PyListObject.allocated]
    jbe .lefs_have_room

    mov rax, [rbx + PyListObject.allocated]
    shl rax, 1
    cmp rax, r14
    jae .lefs_cap
    mov rax, r14
.lefs_cap:
    mov rdi, rbx
    mov rsi, rax
    call list_grow_items
    ERR_NULL .lefs_no_memory

.lefs_have_room:
    mov r8, [rbx + PyListObject.ob_item]
    mov rax, [rbx + PyListObject.ob_size]
    lea r8, [r8 + rax*8]            ; write cursor
    mov rsi, [r12 + PySetObject.entries]
    mov rcx, [r12 + PySetObject.capacity]
    test rcx, rcx
    jz .lefs_store_size
.lefs_loop:
    mov rdi, [rsi + SET_ENTRY_KEY]
    test rdi, rdi
    jz .lefs_next
    mov [r8], rdi
    add r8, 8
    INCREF_V rdi, r9
.lefs_next:
    add rsi, SET_ENTRY_SIZE
    dec rcx
    jnz .lefs_loop
.lefs_store_size:
    mov [rbx + PyListObject.ob_size], r14

.lefs_done:
    OBJ_UNLOCK2 rbx, r12
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lefs_no_memory:
    OBJ_UNLOCK2 rbx, r12
    jmp .lefs_refused
.lefs_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK2 rbx, r12
    call set_list_sorting_error
.lefs_refused:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_extend_from_set

;; ============================================================================
;; list_extend_from_array(rdi = list, rsi = Value[], rdx = count) -> rax = 0
;; Fails: -1
;; The one refusal is a list that is being sorted.
;;
;; Append count Values in one go: grow once, one ap_memcpy, one INCREF pass.
;; Every caller that knows its source's length wants this -- LIST_EXTEND from
;; a list or a tuple, list.extend of either, `+=`, and a list literal, which
;; is what `BUILD_LIST 0; LOAD_CONST tuple; LIST_EXTEND 1` compiles to.  They
;; each called list_append per element, so the destination re-checked its
;; capacity on every one and could realloc log(n) times for a source whose
;; size was sitting in a register.
;;
;; `l.extend(l)` and `l += l` hand this the destination's own array, which the
;; grow may move -- hence the flag.  The copy itself is safe either way: the
;; destination starts at ob_item + ob_size and the source at ob_item, and
;; with count == ob_size those two runs are adjacent, not overlapping.
;; ============================================================================
LEFA_SELF  equ 8
LEFA_FRAME equ 16               ; + 4 pushes = 48, 16-aligned
DEF_FUNC list_extend_from_array, LEFA_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r13, r13
    jz .lefa_done_unlocked

    OBJ_LOCK rbx
    ; The sorting sentinel, as every other way into a list checks it.
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lefa_sorting

    xor eax, eax
    cmp r12, [rbx + PyListObject.ob_item]
    sete al
    mov [rbp - LEFA_SELF], rax

    mov r14, [rbx + PyListObject.ob_size]
    add r14, r13                        ; r14 = the size afterwards
    cmp r14, [rbx + PyListObject.allocated]
    jbe .lefa_have_room

    ; Grow to max(2 * allocated, the new size) -- the same rule the slice
    ; assignment path uses, so a repeated extend still doubles.
    mov rax, [rbx + PyListObject.allocated]
    shl rax, 1
    cmp rax, r14
    jae .lefa_cap
    mov rax, r14
.lefa_cap:
    mov rdi, rbx
    mov rsi, rax
    call list_grow_items
    ERR_NULL .lefa_no_memory
    cmp qword [rbp - LEFA_SELF], 0
    je .lefa_have_room
    mov r12, rax                        ; the source moved with the array

.lefa_have_room:
    mov rdi, [rbx + PyListObject.ob_item]
    mov rax, [rbx + PyListObject.ob_size]
    lea rdi, [rdi + rax*8]
    mov rsi, r12
    mov rdx, r13
    shl rdx, 3
    call ap_memcpy
    mov [rbx + PyListObject.ob_size], r14

    ; One INCREF pass over what was copied.
    mov rax, [rbx + PyListObject.ob_item]
    mov rcx, r14
    sub rcx, r13
    lea rax, [rax + rcx*8]
    xor ecx, ecx
    jmp .lefa_incref_test
.lefa_incref:
    mov rdi, [rax + rcx*8]
    INCREF_V rdi, rsi
    inc rcx
.lefa_incref_test:
    cmp rcx, r13
    jb .lefa_incref

.lefa_done:
    OBJ_UNLOCK rbx
.lefa_done_unlocked:
    xor eax, eax
.lefa_ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lefa_no_memory:
    OBJ_UNLOCK rbx
    jmp .lefa_refused
.lefa_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK rbx
    call set_list_sorting_error
.lefa_refused:
    mov rax, -1
    jmp .lefa_ret
END_FUNC list_extend_from_array

;; ============================================================================
;; list_append(rdi=list, rsi=item Value) -> rax = 0
;; ABI: leaf
;; Fails: -1
;; Append item, growing if needed.  INCREFs the item.  Refuses a list that is
;; being sorted, and one the system has no room to grow.  A caller appending a
;; few items to a list it built itself has neither to check, and says so.
;; ============================================================================
DEF_FUNC_BARE list_append
    OBJ_LOCK rdi
    mov rcx, [rdi + PyListObject.ob_item]
    test rcx, rcx
    jz .la_slow
    mov rax, [rdi + PyListObject.ob_size]
    cmp rax, [rdi + PyListObject.allocated]
    jge .la_slow
    INCREF_V rsi, rdx
    mov [rcx + rax * 8], rsi
    inc rax
    mov [rdi + PyListObject.ob_size], rax
    OBJ_UNLOCK rdi
    xor eax, eax
    ret
.la_slow:
    xor edx, edx                ; steal = 0 (borrow + INCREF)
    jmp list_append_slow        ; enters with OBJ_LOCK rdi HELD
END_FUNC list_append

;; ============================================================================
;; list_append_steal(rdi=list, rsi=owned item Value) -> rax = 0
;; ABI: leaf
;; Fails: -1
;; Append item, stealing the caller's reference on success (0).  On error (-1), caller retains ownership of rsi.
;; ============================================================================
DEF_FUNC_BARE list_append_steal
    OBJ_LOCK rdi
    mov rcx, [rdi + PyListObject.ob_item]
    test rcx, rcx
    jz .las_slow
    mov rax, [rdi + PyListObject.ob_size]
    cmp rax, [rdi + PyListObject.allocated]
    jge .las_slow
    mov [rcx + rax * 8], rsi
    inc rax
    mov [rdi + PyListObject.ob_size], rax
    OBJ_UNLOCK rdi
    xor eax, eax
    ret
.las_slow:
    mov edx, 1                  ; steal = 1 (consume on success)
    jmp list_append_slow        ; enters with OBJ_LOCK rdi HELD
END_FUNC list_append_steal

;; ============================================================================
;; list_append_own(rdi = list, rsi = owned item Value) -> rax = 0
;; Fails: -1
;; Append an item and give up the reference to it either way, which is what
;; building a list of new objects wants.
;; ============================================================================
DEF_FUNC_BARE list_append_own
    OBJ_LOCK rdi
    mov rcx, [rdi + PyListObject.ob_item]
    test rcx, rcx
    jz .slow
    mov rax, [rdi + PyListObject.ob_size]
    cmp rax, [rdi + PyListObject.allocated]
    jge .slow
    mov [rcx + rax * 8], rsi
    inc rax
    mov [rdi + PyListObject.ob_size], rax
    OBJ_UNLOCK rdi
    xor eax, eax
    ret
.slow:
    jmp list_append_own_slow    ; enters with OBJ_LOCK rdi HELD
END_FUNC list_append_own

;; list_append_own_slow(rdi = list, rsi = owned item Value) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL list_append_own_slow, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rsi
    mov edx, 1
    call list_append_slow
    ERR_M1 .drop
.out:
    pop rbx
    leave
    ret
.drop:
    DECREF_V rbx, rcx
    mov rax, -1
    jmp .out
END_FUNC list_append_own_slow

;; ============================================================================
;; list_append_slow(rdi=list, rsi=item Value, edx=steal) -> rax = 0
;; Fails: -1
;; Cold path for list_append / list_append_steal / list_method_append.
;; Entered with OBJ_LOCK rdi HELD; always unlocks before returning.
;; ============================================================================
DEF_FUNC list_append_slow, 8    ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi                ; list
    mov r12, rsi                ; item Value
    mov r13d, edx               ; steal flag (0=borrow, 1=steal)

    cmp qword [rbx + PyListObject.ob_item], 0
    je .las_sorting

    ; Re-check capacity (or grow by doubling)
    mov rax, [rbx + PyListObject.ob_size]
    cmp rax, [rbx + PyListObject.allocated]
    jl .las_no_grow

    mov rsi, [rbx + PyListObject.allocated]
    shl rsi, 1                  ; new_cap = old * 2 (list_grow_items floors at 8)
    mov rdi, rbx
    call list_grow_items
    ERR_NULL .las_no_memory

.las_no_grow:
    mov rax, [rbx + PyListObject.ob_size]
    mov rcx, [rbx + PyListObject.ob_item]
    test r13d, r13d
    jnz .las_store
    INCREF_V r12, rdx
.las_store:
    mov [rcx + rax * 8], r12
    inc rax
    mov [rbx + PyListObject.ob_size], rax
    OBJ_UNLOCK rbx
    xor eax, eax
.las_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret

.las_no_memory:
    OBJ_UNLOCK rbx
    jmp .las_refused
.las_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK rbx
    call set_list_sorting_error
.las_refused:
    mov rax, -1
    jmp .las_ret
END_FUNC list_append_slow

;; ============================================================================
;; list_getitem(rdi = PyListObject*, rsi = index) -> rax = Value (owned) or 0
;; ============================================================================
DEF_FUNC_LOCAL list_getitem
    OBJ_LOCK rdi
    cmp qword [rdi + PyListObject.ob_item], 0
    je .lgi_sorting

    ; Handle negative index
    test rsi, rsi
    jns .positive
    add rsi, [rdi + PyListObject.ob_size]
.positive:

    ; Bounds check
    cmp rsi, [rdi + PyListObject.ob_size]
    jge .index_error
    test rsi, rsi
    jl .index_error

    ; Return item with INCREF
    mov rax, [rdi + PyListObject.ob_item]
    mov rax, [rax + rsi * 8]
    INCREF_V rax, rcx
    OBJ_UNLOCK rdi

    leave
    ret

.index_error:
    OBJ_UNLOCK rdi
    SET_EXC exc_IndexError_type, "list index out of range"
    xor eax, eax
    leave
    ret
.lgi_sorting:
    OBJ_UNLOCK rdi
    call set_list_sorting_error
    xor eax, eax
    leave
    ret
END_FUNC list_getitem

;; ============================================================================
;; list_setitem(rdi = PyListObject*, rsi = index, rdx = Value) -> rax = 0 or -1
;; ============================================================================
DEF_FUNC list_setitem, 8        ; 3 pushes -> 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi               ; list
    mov r12, rdx               ; new value Value
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lsi_sorting

    ; Handle negative index
    test rsi, rsi
    jns .positive
    add rsi, [rbx + PyListObject.ob_size]
.positive:

    ; Bounds check
    cmp rsi, [rbx + PyListObject.ob_size]
    jge .index_error
    test rsi, rsi
    jl .index_error

    ; Install new value under OBJ_LOCK, then release old value outside lock.
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + rsi * 8]
    INCREF_V r12, r13
    mov [rax + rsi * 8], r12
    OBJ_UNLOCK rbx
    DECREF_V rdi, rcx

    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lsi_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK rbx
    call set_list_sorting_error
    jmp .lsi_fail
.index_error:
    OBJ_UNLOCK rbx
    SET_EXC exc_IndexError_type, "list assignment index out of range"
.lsi_fail:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_setitem

;; ============================================================================
;; list_subscript(PyListObject *list, PyObject *key) -> rax = Value
;; Fails: 0
;; mp_subscript: index with int or slice key (for BINARY_SUBSCR)
;; ============================================================================
DEF_FUNC list_subscript, 8
    push rbx

    mov rbx, rdi               ; save list
    ; Check if list is being sorted (ob_item == NULL)
    cmp qword [rbx + PyListObject.ob_item], 0
    je .ls_sorting

    ; Fast path: immediate int key
    V_IS_INT rsi, rdx
    jae .ls_smallint
    V_TEST_PTR rsi, rdx
    ja .ls_index
    ; Check if key is a slice
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    je .ls_slice

.ls_index:
    ; obj_as_index_seq covers int, bool, an int subclass and __index__, and
    ; refuses anything else in the container's own words.
    mov rdi, rsi
    lea rsi, [rel ls_index_msg]
    call obj_as_index_seq
    ERR_M1 .ls_fail
    mov rsi, rax
    jmp .ls_do_getitem

.ls_smallint:
    V_TO_I64 rsi

.ls_do_getitem:

    ; Call list_getitem — already returns a Value
    mov rdi, rbx
    call list_getitem         ; err: its 0 is this function's own answer

    pop rbx
    leave
    ret

.ls_slice:
    ; Call list_getslice(list, slice)
    mov rdi, rbx
    ; rsi = slice (already set)
    call list_getslice        ; err: its 0 is this function's own answer
    pop rbx
    leave
    ret

.ls_sorting:
    call set_list_sorting_error
.ls_fail:
    RET_NULL
    pop rbx
    leave
    ret

END_FUNC list_subscript

section .rodata
ls_index_msg: db `list indices must be integers or slices, not \x01`, 0
section .text

;; ============================================================================
;; list_ass_subscript(rdi=list, rsi=key Value, rdx=value Value) -> rax = 0
;; Fails: -1
;; mp_ass_subscript: set with an int or slice key.
;; A value Value of 0 (NULL) means "delete".
;; ============================================================================
LAS_VTAG  equ 8
LAS_TEMP  equ 16       ; temp list from generic iterable (NULL if not used)
LAS_SRCLEN   equ 32    ; the two lengths, for the mismatch message: the
LAS_SLICELEN equ 40    ; registers holding them do not survive its unwind
LAS_OLDLEN   equ 48    ; old_len, across list_copy
LAS_RECYCLE  equ 56    ; the items a slice assignment displaced, released
LAS_RECN     equ 64    ; only once the list is whole again; and how many
LAS_FRAME equ 64            ; + 2 pushes = 80, 16-byte aligned
; Where rsp sits for the whole slice arm: the frame, rbx and r12, then r13,
; r14, r15 and the alignment pad.  The slice arm's error exit resets rsp to
; it, so a refusal found with temporaries still pushed needs no unwinding of
; its own.
LAS_SLICE_RSP equ LAS_FRAME + 48
DEF_FUNC list_ass_subscript, LAS_FRAME
    push rbx
    push r12

    mov rbx, rdi               ; list
    ; Check if list is being sorted (ob_item == NULL)
    cmp qword [rbx + PyListObject.ob_item], 0
    je .las_sorting
    mov r12, rdx               ; value (Value, or 0 for delete)

    ; Fast path: immediate int key
    V_IS_INT rsi, rcx
    jae .las_smallint
    V_TEST_PTR rsi, rcx
    ja .las_int
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    je .las_slice

.las_int:
    ; obj_as_index_seq covers int, bool, an int subclass and __index__, and
    ; refuses the rest in the container's own words.
    mov rdi, rsi
    lea rsi, [rel ls_index_msg]
    call obj_as_index_seq
    ERR_M1 .las_fail
    mov rsi, rax
    jmp .las_have_key
.las_smallint:
    V_TO_I64 rsi
.las_have_key:

    ; Check if this is a delete (value == NULL)
    test r12, r12
    jz .las_int_delete

    ; Call list_setitem — it takes the value as a Value
    mov rdi, rbx
    mov rdx, r12
    call list_setitem         ; err: its answer is this function's own

    pop r12
    pop rbx
    leave
    ret

.las_int_delete:
    ; Delete item at index rsi from list rbx under OBJ_LOCK
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lid_unlock_sorting
    test rsi, rsi
    jns .lid_positive
    add rsi, [rbx + PyListObject.ob_size]
.lid_positive:
    cmp rsi, [rbx + PyListObject.ob_size]
    jge .lid_unlock_index_error
    test rsi, rsi
    jl .lid_unlock_index_error

    mov rax, [rbx + PyListObject.ob_item]
    mov r12, [rax + rsi * 8]      ; old Value, released after OBJ_UNLOCK

    mov rcx, [rbx + PyListObject.ob_size]
    dec rcx
    mov r8, rcx
    sub r8, rsi

    mov rax, [rbx + PyListObject.ob_item]
    lea rdi, [rax + rsi * 8]
    lea r9, [rdi + 8]
    push rcx
    push rsi
    push r8
    mov rsi, r9
    shl r8, 3
    mov rcx, r8
    cld
    rep movsb
    pop r8
    pop rsi
    pop rcx

    mov [rbx + PyListObject.ob_size], rcx
    OBJ_UNLOCK rbx

    mov rdi, r12
    DECREF_V rdi, rax

    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.lid_unlock_sorting:
    OBJ_UNLOCK rbx
    jmp .las_sorting
.lid_unlock_index_error:
    OBJ_UNLOCK rbx
.lid_index_error:
    SET_EXC exc_IndexError_type, "list assignment index out of range"
    jmp .las_fail

.las_sorting:
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    jne .las_sorting_unlock
    mov qword [rbx + PyListObject.allocated], 0
.las_sorting_unlock:
    OBJ_UNLOCK rbx
    call set_list_sorting_error
.las_fail:
    ; The error exit of the int arm, and the tail of the slice arm's.
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret

.las_slice_no_memory:
    ; Nothing has moved yet: the array of displaced items only borrows them.
    OBJ_UNLOCK rbx
    mov rdi, [rbp - LAS_RECYCLE]
    call ap_free
.las_slice_fail:
    ; The error exit of the slice arm.  The temporary list -- a copy of self,
    ; or what a generic iterable was drained into -- is the one thing it can
    ; still be holding; the recycle array is only made once nothing below it
    ; can refuse.
    lea rsp, [rbp - LAS_SLICE_RSP]
    mov rdi, [rbp - LAS_TEMP]
    test rdi, rdi
    jz .las_slice_fail_pop
    mov qword [rbp - LAS_TEMP], 0
    call obj_decref
.las_slice_fail_pop:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    jmp .las_fail

.las_slice:
    ; Slice assignment: a[start:stop] = value
    ; rbx = list, rsi = slice key, r12 = value (new items)
    push r13
    push r14
    push r15
    sub rsp, 8             ; align

    mov qword [rbp - LAS_TEMP], 0  ; no temp list yet
    mov qword [rbp - LAS_RECYCLE], 0

    ; Get slice indices relative to list length
    mov rdi, rsi           ; slice
    ; The LIVE length: a bound's __index__ can empty this very list, so the
    ; clamp has to see the length it left behind, not the one from before.
    lea rsi, [rbx + PyListObject.ob_size]
    call slice_indices_live
    ERR_M1 .las_slice_fail
    ; rax = start, rdx = stop, rcx = step
    mov r13, rax           ; r13 = start
    mov r14, rdx           ; r14 = stop
    mov r15, rcx           ; r15 = step

    ; Check step
    test r15, r15
    jz .las_step_zero         ; step == 0 → ValueError
    cmp r15, 1
    jne .las_extended_step    ; step != 1 → extended slice

    ; Clamp: if stop < start, set stop = start
    cmp r14, r13
    jge .las_stop_ok
    mov r14, r13
.las_stop_ok:

    ; old_len = stop - start (number of items being replaced)
    mov rcx, r14
    sub rcx, r13           ; rcx = old_len

    ; Check if this is a deletion (value == NULL means del)
    test r12, r12
    jz .las_delete_slice

    ; Get new items from value (must be a pointer/iterable)
    ; r12 = value (the new items list/iterable Value)
    V_TEST_PTR r12, rcx
    ja .las_type_error         ; non-heap value (SmallInt etc.) → type error
    mov rax, [r12 + PyObject.ob_type]
    lea rdx, [rel list_type]
    cmp rax, rdx
    jne .las_try_tuple

    ; Value is a list — copy on self-assignment or when threaded (so source cannot resize)
    cmp r12, rbx
    je .las_list_copy
    cmp byte [rel rt_threaded], 0
    je .las_list_direct
.las_list_copy:
    mov [rbp - LAS_OLDLEN], rcx ; save old_len (clobbered by list_copy)
    mov rdi, r12
    call list_copy
    mov rcx, [rbp - LAS_OLDLEN] ; restore old_len
    mov r12, rax
    mov [rbp - LAS_TEMP], rax  ; store for cleanup at exit
.las_list_direct:
    mov r8, [r12 + PyListObject.ob_size]       ; r8 = new_len
    mov r9, [r12 + PyListObject.ob_item]       ; r9 = new payload ptr
    jmp .las_have_items

.las_try_tuple:
    extern tuple_type
    lea rdx, [rel tuple_type]
    cmp rax, rdx
    jne .las_try_generic

    ; Value is a tuple
    mov r8, [r12 + PyTupleObject.ob_size]
    mov r9, [r12 + PyTupleObject.ob_item]       ; payload ptr
    jmp .las_have_items

.las_try_generic:
    ; Generic iterable: iterate into a temp list, then use it.
    ; get_iterator_opt, not a tp_iter read: an object with __getitem__
    ; and no __iter__ is iterable, and the slot read rejected it.
    ; This is the one that made CPython's re parser fail on every `(?:...)`:
    ; its SubPattern has __len__ and __getitem__ and no __iter__, and
    ; _parser.py splices with `self.data[i:i+1] = p`.
    mov rdi, r12
    sub rsp, 8                  ; keep rsp 16-aligned across generic-iter calls
    push rcx                    ; old_len; the call below clobbers rcx
    call get_iterator_opt
    ERR_PENDING .las_slice_fail
    test rax, rax
    jz .las_type_error_pop
    push rax                    ; save iterator
    push rax                    ; reserve slot for temp list (32 bytes = aligned)

    ; Create temp list
    xor edi, edi
    call list_new
    mov [rsp], rax              ; [rsp] = the temp list
    mov rdi, rax
    mov rdx, [rsp + 8]
    mov rsi, rdx                ; its length is what is asked here, not r12's
    call list_extend_iter
    ERR_M1 .las_gen_raised
    pop r12                     ; the temp list becomes the value
    pop rdi                     ; the iterator, which is gone
    pop rcx                     ; old_len
    add rsp, 8                  ; drop alignment pad

    ; Use temp list as value — jump to list path
    mov r8, [r12 + PyListObject.ob_size]
    mov r9, [r12 + PyListObject.ob_item]       ; payload ptr
    mov [rbp - LAS_TEMP], r12      ; save for DECREF after copy
    jmp .las_have_items

.las_delete_slice:
    ; Deletion: new_len = 0, no new items to copy
    xor r8d, r8d               ; r8 = 0 (new_len)
    xor r9d, r9d               ; r9 = 0 (new payload ptr, unused)
    xor r10d, r10d             ; r10 = 0 (new tag ptr, unused)
    jmp .las_have_items

.las_gen_raised:
    mov rdi, [rsp]              ; the temp list
    call obj_decref
    jmp .las_slice_fail

.las_type_error_pop:
    ; Reachable when get_iterator_opt returns NULL for a non-iterable value;
    ; discard saved old_len and exit rather than falling into .las_have_items
    ; with r8/r9 unset.
    pop rcx                     ; discard saved old_len
    add rsp, 8                  ; drop alignment pad
    jmp .las_type_error

.las_have_items:
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .las_slice_unlock_sorting
    mov rax, [rbx + PyListObject.ob_size]
    cmp r13, rax
    cmova r13, rax
    cmp r14, rax
    cmova r14, rax
    cmp r14, r13
    cmovl r14, r13
    mov rcx, r14
    sub rcx, r13           ; old_len, from the live bounds

    ; Save new items info on stack
    push r8                ; [rsp+0] = new_len
    push r9                ; [rsp+0] = new_payload_ptr, [rsp+8] = new_len
    push r10               ; [rsp+0] = new_tag_ptr, [rsp+8] = new_payload_ptr
    push rcx               ; [rsp+0] = old_len

    ; 1. Move the displaced items aside.  They are released at the exit, once
    ; the list is whole: releasing them here ran each __del__ against a list
    ; that still held the item and was about to be shifted.
    mov [rbp - LAS_RECN], rcx
    test rcx, rcx
    jz .las_decref_done
    lea rdi, [rcx*8]
    call ap_malloc
    mov [rbp - LAS_RECYCLE], rax
    mov rdi, rax
    mov rsi, [rbx + PyListObject.ob_item]
    lea rsi, [rsi + r13*8]
    mov rdx, [rbp - LAS_RECN]
    shl rdx, 3
    call ap_memcpy
.las_decref_done:

    ; 2. Shift elements if old_len != new_len
    pop rcx                ; old_len
    pop r10                ; new_tag_ptr
    pop r9                 ; new_payload_ptr
    pop r8                 ; new_len

    mov rax, r8
    sub rax, rcx           ; delta = new_len - old_len
    test rax, rax
    jz .las_no_shift

    ; New list size
    mov rdi, [rbx + PyListObject.ob_size]
    add rdi, rax           ; new_size = ob_size + delta
    push rdi               ; save new_size
    push r8                ; save new_len
    push r9                ; save new_items_ptr
    push r10               ; save new_tag_ptr (caller-saved, clobbered by ap_realloc)
    push rax               ; save delta
    sub rsp, 8             ; alignment

    ; Ensure capacity
    cmp rdi, [rbx + PyListObject.allocated]
    jle .las_no_realloc

    ; Grow: at least new_size, double if bigger
    mov rsi, [rbx + PyListObject.allocated]
    shl rsi, 1             ; double
    cmp rdi, rsi
    jle .las_use_double
    mov rsi, rdi           ; use new_size if larger
.las_use_double:
    mov rdi, rbx
    call list_grow_items
    ERR_NULL .las_slice_no_memory

.las_no_realloc:
    add rsp, 8             ; alignment
    pop rax                ; delta
    pop r10                ; new_tag_ptr
    pop r9                 ; new_items_ptr
    pop r8                 ; new_len
    pop rdi                ; new_size

    ; Shift tail: memmove(items[start+new_len], items[stop], tail_count * 16)
    ; tail_count = ob_size - stop
    push r8
    push r9
    push r10
    push rdi               ; new_size

    mov rcx, [rbx + PyListObject.ob_size]
    sub rcx, r14           ; tail_count = ob_size - stop

    test rcx, rcx
    jz .las_shift_done

    ; Shift payloads
    mov rdi, [rbx + PyListObject.ob_item]
    ; dst = payloads + (start + new_len) * 8
    mov rax, r13
    add rax, r8
    lea rdi, [rdi + rax*8]
    ; src = payloads + stop * 8
    mov rsi, [rbx + PyListObject.ob_item]
    mov rax, r14
    lea rsi, [rsi + rax*8]
    shl rcx, 3                ; bytes = tail_count * 8
    mov rdx, rcx
    call ap_memmove

.las_shift_done:
    pop rdi                ; new_size
    mov [rbx + PyListObject.ob_size], rdi
    pop r10
    pop r9
    pop r8

.las_no_shift:
    ; Size stays the same, already correct

.las_copy_new:
    ; 3. Copy new items into [start..start+new_len), INCREF each
    test r8, r8
    jz .las_unlock_insert_done

    ; Bulk memcpy payloads: dst = list.ob_item + start*8, src = r9, len = new_len*8
    push r8                   ; save new_len [rsp+16]
    push r9                   ; save new_payload_ptr [rsp+8]
    push r10                  ; save new_tag_ptr [rsp+0]
    sub rsp, 8                ; three pushes: keep the call aligned
    mov rdi, [rbx + PyListObject.ob_item]
    mov rax, r13
    lea rdi, [rdi + rax*8]              ; dst = ob_item + start*8
    mov rsi, r9               ; src = new payloads ptr
    mov rdx, r8
    shl rdx, 3
    call ap_memcpy
    add rsp, 8
    mov r8, [rsp + 16]       ; restore new_len
    ; Restore all saved values for INCREF loop
    pop r10                   ; new_tag_ptr
    pop r9                    ; new_payload_ptr
    pop r8                    ; new_len
    ; Bulk INCREF all new items
    xor ecx, ecx
.las_incref_loop:
    cmp rcx, r8
    jge .las_unlock_insert_done
    mov rdi, [r9 + rcx * 8]
    INCREF_V rdi, rax
    inc rcx
    jmp .las_incref_loop

.las_unlock_insert_done:
    OBJ_UNLOCK rbx
.las_insert_done:
    ; Release what the assignment displaced, now that the list is whole.
    mov r14, [rbp - LAS_RECYCLE]
    test r14, r14
    jz .las_no_recycle
    xor r13d, r13d
.las_recycle_loop:
    cmp r13, [rbp - LAS_RECN]
    jae .las_recycle_free
    mov rdi, [r14 + r13*8]
    XDECREF_V rdi, rsi
    inc r13
    jmp .las_recycle_loop
.las_recycle_free:
    mov rdi, r14
    call ap_free
.las_no_recycle:
    ; DECREF temp list if generic iterable path created one
    mov rdi, [rbp - LAS_TEMP]
    test rdi, rdi
    jz .las_no_temp
    call obj_decref
.las_no_temp:
    xor eax, eax                ; assigned; see list_setitem for why this is set
    add rsp, 8             ; undo alignment
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.las_step_zero:
    extern exc_ValueError_type
    FAIL exc_ValueError_type, "slice step cannot be zero", .las_slice_fail

;; Extended slice assignment: a[start:stop:step] = iterable (step != 0, step != 1)
;; Registers on entry: rbx=list, r12=value, r13=start, r14=stop, r15=step
.las_extended_step:
    ; Compute slicelength
    test r15, r15
    js .ext_neg_step

    ; step > 0: slicelength = (stop - start - 1) / step + 1 if stop > start, else 0
    mov rax, r14
    sub rax, r13
    jle .ext_empty
    dec rax
    xor edx, edx
    idiv r15
    inc rax
    jmp .ext_have_len

.ext_neg_step:
    ; step < 0: slicelength = (start - stop - 1) / (-step) + 1 if start > stop, else 0
    mov rax, r13
    sub rax, r14
    jle .ext_empty
    dec rax
    mov rcx, r15
    neg rcx
    xor edx, edx
    idiv rcx
    inc rax
    jmp .ext_have_len

.ext_empty:
    xor eax, eax

.ext_have_len:
    mov r14, rax           ; r14 = slicelength (repurpose, stop no longer needed)

    ; Check for deletion (del a[::step])
    test r12, r12
    jz .ext_delete

    ; Get replacement items from r12 (value Value)
    V_TEST_PTR r12, rcx
    ja .las_type_error

    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, list_type
    je .ext_from_list
    IS_TYPE rax, tuple_type
    je .ext_from_tuple

.ext_from_iterable:
    ; Anything else iterable, materialised into a temp list: CPython accepts
    ; any iterable for an extended slice and counts it before comparing
    ; lengths.
    mov rdi, r12
    call get_iterator_opt
    ERR_PENDING .las_slice_fail
    test rax, rax
    jz .las_type_error
    push rax                    ; the iterator
    push rax                    ; the temp list's slot, keeping rsp aligned
    xor edi, edi
    call list_new
    mov [rsp], rax              ; [rsp] = the temp list
    mov rdi, rax
    mov rdx, [rsp + 8]
    mov rsi, rdx                ; its length is what is asked here, not r12's
    call list_extend_iter
    ERR_M1 .las_gen_raised
    pop r12                     ; the temp list becomes the value
    pop rdi                     ; the iterator, which is gone
    mov [rbp - LAS_TEMP], r12   ; released at the shared exit
    ; The iteration ran Python, which may have shrunk this list under the
    ; slice the bounds were clamped to.  A slice that no longer fits selects
    ; nothing; the length check below then refuses the assignment.
    test r14, r14
    jz .ext_bounds_ok
    mov rax, [rbx + PyListObject.ob_size]
    cmp r13, rax
    jae .ext_bounds_stale
    mov rcx, r14
    dec rcx
    imul rcx, r15
    add rcx, r13                ; the last index the slice touches
    cmp rcx, rax
    jb .ext_bounds_ok
.ext_bounds_stale:
    xor r14d, r14d
.ext_bounds_ok:
    mov r8, [r12 + PyListObject.ob_size]
    mov r12, [r12 + PyListObject.ob_item]
    jmp .ext_check_len

.ext_from_list:
    cmp r12, rbx
    je .ext_list_copy
    cmp byte [rel rt_threaded], 0
    je .ext_list_direct
.ext_list_copy:
    mov rdi, r12
    extern list_copy
    call list_copy
    mov r12, rax               ; r12 = temp copy list
    mov [rbp - LAS_TEMP], rax  ; store for cleanup at exit
.ext_list_direct:
    mov r8, [r12 + PyListObject.ob_size]
    mov r12, [r12 + PyListObject.ob_item]
    jmp .ext_check_len

.ext_from_tuple:
    mov r8, [r12 + PyTupleObject.ob_size]
    mov r12, [r12 + PyTupleObject.ob_item]

.ext_check_len:
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .las_slice_unlock_sorting
    ; Re-verify bounds under OBJ_LOCK in case another thread shrunk rbx
    test r14, r14
    jz .ext_locked_bounds_ok
    mov rax, [rbx + PyListObject.ob_size]
    cmp r13, rax
    jae .ext_locked_stale
    mov rcx, r14
    dec rcx
    imul rcx, r15
    add rcx, r13
    cmp rcx, rax
    jb .ext_locked_bounds_ok
.ext_locked_stale:
    xor r14d, r14d
.ext_locked_bounds_ok:
    mov [rbp - LAS_SRCLEN], r8
    mov [rbp - LAS_SLICELEN], r14
    cmp r8, r14
    jne .ext_unlock_len_mismatch

    test r14, r14
    jz .las_unlock_insert_done

    lea rdi, [r14*8]
    call ap_malloc
    mov [rbp - LAS_RECYCLE], rax
    mov [rbp - LAS_RECN], r14
    mov r8, rax                ; the recycle cursor

.ext_loop:
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r13 * 8]      ; old Value
    mov [r8], rdi
    add r8, 8

    mov rdi, [r12]
    INCREF_V rdi, rsi
    mov [rax + r13 * 8], rdi

    add r13, r15
    add r12, 8
    dec r14
    jnz .ext_loop

    jmp .las_unlock_insert_done

;; Extended slice deletion: del a[start:stop:step]
.ext_delete:
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .las_slice_unlock_sorting
    test r14, r14
    jz .las_unlock_insert_done
    mov rax, [rbx + PyListObject.ob_size]
    cmp r13, rax
    jae .las_unlock_insert_done
    mov rcx, r14
    dec rcx
    imul rcx, r15
    add rcx, r13
    cmp rcx, rax
    jae .las_unlock_insert_done

    lea rdi, [r14*8]
    call ap_malloc
    mov [rbp - LAS_RECYCLE], rax
    mov [rbp - LAS_RECN], r14
    mov rdx, rax
    mov rcx, r13
    mov r8, r14
.ext_del_decref:
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + rcx * 8]
    mov [rdx], rdi
    add rdx, 8
    add rcx, r15
    dec r8
    jnz .ext_del_decref

    mov rcx, r13
    mov r8, r15
    test r15, r15
    jns .ext_del_pos
    mov rax, r14
    dec rax
    imul rax, r15
    add rcx, rax
    neg r8
.ext_del_pos:
    mov r10, [rbx + PyListObject.ob_size]
    mov r11, [rbx + PyListObject.ob_item]
    xor r9d, r9d
    mov rdi, r14
    xor esi, esi
.ext_compact_loop:
    cmp rsi, r10
    jge .ext_compact_done
    cmp rsi, rcx
    jne .ext_compact_copy
    test rdi, rdi
    jz .ext_compact_copy
    add rcx, r8
    dec rdi
    inc rsi
    jmp .ext_compact_loop
.ext_compact_copy:
    cmp rsi, r9
    je .ext_compact_nocopy
    push rcx
    mov rax, [r11 + rsi * 8]
    mov [r11 + r9 * 8], rax
    pop rcx
.ext_compact_nocopy:
    inc rsi
    inc r9
    jmp .ext_compact_loop
.ext_compact_done:
    mov [rbx + PyListObject.ob_size], r9
    jmp .las_unlock_insert_done

.las_slice_unlock_sorting:
    mov qword [rbx + PyListObject.allocated], 0
    OBJ_UNLOCK rbx
    call set_list_sorting_error
    jmp .las_slice_fail

.ext_unlock_len_mismatch:
    OBJ_UNLOCK rbx
.ext_len_mismatch:
    ; The materialised iterable is ours: `L[::2] = G()` for any generic
    ; iterable leaked the temp list built to hold it every time the lengths
    ; disagreed.  The slice arm's exit releases it.
    ; "attempt to assign sequence of size 3 to extended slice of size 2".
    ; The two numbers were known thirty lines up and gone by here; naming them
    ; also needed an int-to-decimal helper another file could reach, which
    ; until msg_append_i64 there was not one of.
    sub rsp, 128
    mov rdi, rsp
    lea rsi, [rel las_msg_size]
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - LAS_SRCLEN]
    extern msg_append_i64
    call msg_append_i64
    mov rdi, rax
    lea rsi, [rel las_msg_to]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - LAS_SLICELEN]
    call msg_append_i64
    lea rdi, [rel exc_ValueError_type]
    mov rsi, rsp
    call set_exception
    jmp .las_slice_fail         ; which resets rsp and releases the temp list

.las_type_error:
    extern exc_TypeError_type
    FAIL exc_TypeError_type, "can only assign an iterable", .las_slice_fail
END_FUNC list_ass_subscript

;; ============================================================================
;; list_len(PyObject *self) -> int64_t
;; ABI: leaf
;; Clobbers: rax
;; ============================================================================
DEF_FUNC_BARE_LOCAL list_len
%ifdef HELGRIND
    OBJ_LOCK rdi
    mov rax, [rdi + PyListObject.ob_size]
    OBJ_UNLOCK rdi
%else
    mov rax, [rdi + PyListObject.ob_size]
%endif
    ret
END_FUNC list_len

;; ============================================================================
;; list_contains(rdi = list, rsi = the value Value) -> eax = 0 / 1
;; Fails: -1
;; sq_contains: linear scan with identity check then __eq__ protocol
;; ============================================================================
LC_LIST    equ 8
LC_VALUE   equ 16    ; the value being searched for, as a Value
LC_IDX     equ 32
LC_SIZE    equ 40
LC_FRAME   equ 48           ; + 0 pushes = 48
DEF_FUNC list_contains, LC_FRAME
    mov [rbp - LC_LIST], rdi   ; list
    mov [rbp - LC_VALUE], rsi  ; the value Value
    mov rax, [rdi + PyListObject.ob_size]
    mov [rbp - LC_SIZE], rax
    mov qword [rbp - LC_IDX], 0

.loop:
    mov rax, [rbp - LC_IDX]
    mov r8, [rbp - LC_LIST]
    OBJ_LOCK r8
    mov rdx, [r8 + PyListObject.ob_size]
    cmp rax, rdx
    jge .lc_unlock_not_found

    mov rcx, [r8 + PyListObject.ob_item]
    mov rdi, [rcx + rax * 8]        ; the element Value
    mov rsi, [rbp - LC_VALUE]

    VALUE_EQ_FAST rdi, rsi, rdx, .lc_unlock_found, .lc_unlock_next
    ; Slow __eq__: pin element under OBJ_LOCK before unlocking
    INCREF_V rdi, rdx
    OBJ_UNLOCK r8
    push rdi
    push rdi                        ; 16-byte align
    mov edx, PY_EQ
    call obj_richcompare_bool       ; err: checked below after dropping pin
    mov rcx, rax
    pop rdi
    pop rdi
    push rcx
    push rcx
    DECREF_V rdi, rdx
    pop rax
    pop rax
    cmp eax, -1
    je .contains_error
    test eax, eax
    jnz .found
    jmp .lc_next

.lc_unlock_next:
    OBJ_UNLOCK r8
.lc_next:
    inc qword [rbp - LC_IDX]
    jmp .loop

.lc_unlock_found:
    OBJ_UNLOCK r8
.found:
    mov eax, 1
    leave
    ret

.lc_unlock_not_found:
    OBJ_UNLOCK r8
.not_found:
    xor eax, eax
    leave
    ret

.contains_error:
    mov rax, -1                 ; an element's __eq__ raised
    leave
    ret
END_FUNC list_contains

; ZF means both vectors contain only immediate Values. Raw pointers have
; a zero high byte. Some encoded floats do too and take the scalar path.
; xmm2 is zero. Bits 7 and 15 of pmovmskb correspond to the high bytes.
;; ============================================================================
;; list_dealloc(rdi = PyListObject*) -> void
;; DECREF all items, free items array, free or pool list header
;; ============================================================================
DEF_FUNC list_dealloc, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi
    mov r12, [rbx + PyListObject.ob_size]
    xor r13d, r13d

    cmp r12, 8
    jb .dealloc_loop
    mov rdx, [rbx + PyListObject.ob_item]
    V_TEST_PTR_M [rdx], rsi
    jbe .dealloc_loop
    lea rcx, [r12 - 3]
    pxor xmm2, xmm2
.dealloc_group:
    movdqu xmm0, [rdx + r13*8]
    movdqu xmm1, [rdx + r13*8 + 16]
    LIST_IMMEDIATE_GROUP esi
    jnz .dealloc_loop
    add r13, 4
    cmp r13, rcx
    jb .dealloc_group

.dealloc_loop:
    cmp r13, r12
    jge .free_items
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r13 * 8]
    XDECREF_V rdi, rsi
    inc r13
    jmp .dealloc_loop

.free_items:
    cmp qword [rbx + PyListObject.allocated], 0
    je .skip_free_items
    mov rdi, [rbx + PyListObject.ob_item]
    call ap_free
.skip_free_items:

    ; Try to pool list header in this thread's freelist
    mov rdx, [gs:ThreadState.ts_self]
    cmp dword [rdx + ThreadState.ts_list_pool_count], LIST_POOL_MAX
    jge .free_header
    ; Untrack from GC before pooling
    mov rdi, rbx
    extern gc_untrack
    call gc_untrack
    ; Push to pool: reuse dead header word 0 as next-pointer
    mov rdx, [gs:ThreadState.ts_self]
    mov rcx, [rdx + ThreadState.ts_list_pool_head]
    mov [rbx], rcx
    mov [rdx + ThreadState.ts_list_pool_head], rbx
    inc dword [rdx + ThreadState.ts_list_pool_count]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.free_header:
    mov rdi, rbx
    call gc_dealloc

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_dealloc

;; ============================================================================
;; list_pool_drain() -> nothing
;; Return all cached PyListObject headers on this thread's pool to gc_dealloc.
;; ============================================================================
global list_pool_drain
DEF_FUNC list_pool_drain
    push rbx
    sub rsp, 8
    mov rbx, [gs:ThreadState.ts_self]
.lpd_loop:
    mov rdi, [rbx + ThreadState.ts_list_pool_head]
    test rdi, rdi
    jz .lpd_done
    mov rax, [rdi]
    mov [rbx + ThreadState.ts_list_pool_head], rax
    call gc_dealloc
    jmp .lpd_loop
.lpd_done:
    mov dword [rbx + ThreadState.ts_list_pool_count], 0
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC list_pool_drain

; list_repr is in src/repr.asm
extern list_repr

;; ============================================================================
;; list_bool(PyObject *self) -> int (0/1)
;; ABI: leaf
;; Clobbers: rax
;; ============================================================================
DEF_FUNC_BARE_LOCAL list_bool
    OBJ_LOCK rdi
    mov rax, [rdi + PyListObject.ob_size]
    OBJ_UNLOCK rdi
    test rax, rax
    setne al
    movzx eax, al
    ret
END_FUNC list_bool

;; ============================================================================
;; list_getslice(PyListObject *list, PySliceObject *slice) -> PyListObject*
;; Fails: 0
;; Creates a new list from a slice of the original.
;; ============================================================================
DEF_FUNC_LOCAL list_getslice
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8                 ; align

    mov rbx, rdi               ; list
    mov r12, rsi               ; slice

    ; Get slice indices
    mov rdi, r12               ; slice
    lea rsi, [rbx + PyListObject.ob_size]  ; the LIVE length; see above
    call slice_indices_live
    ERR_M1 .lgs_fail
    ; rax = start, rdx = stop, rcx = step
    mov r13, rax               ; r13 = start
    mov r14, rdx               ; r14 = stop
    mov r15, rcx               ; r15 = step

    ; Compute slicelength under OBJ_LOCK (re-clamping if list shrunk concurrently)
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lgs_unlock_sorting
    mov rax, [rbx + PyListObject.ob_size]
    test r15, r15
    jg .lgs_pos_clamp
    ; step < 0: valid start is in [-1, ob_size-1], stop in [-1, ob_size-1]
    cmp r13, rax
    jl .lgs_neg_step
    lea r13, [rax - 1]
    jmp .lgs_neg_step
.lgs_pos_clamp:
    cmp r13, rax
    cmovg r13, rax
    cmp r14, rax
    cmovg r14, rax
    jmp .lgs_pos_step
.lgs_neg_step:
    ; Negative step: if start <= stop, empty
    mov rax, r13
    sub rax, r14               ; start - stop
    jle .lgs_empty
    dec rax                    ; start - stop - 1
    mov rcx, r15
    neg rcx                    ; abs(step)
    xor edx, edx
    div rcx                    ; (start-stop-1) / abs(step)
    inc rax                    ; +1
    jmp .lgs_have_len

.lgs_pos_step:
    mov rax, r14
    sub rax, r13               ; stop - start
    jle .lgs_empty
    dec rax                    ; stop - start - 1
    xor edx, edx
    div r15                    ; (stop-start-1) / step
    inc rax                    ; +1
    jmp .lgs_have_len

.lgs_empty:
    xor eax, eax

.lgs_have_len:
    ; rax = slicelength
    push rax                   ; save slicelength
    sub rsp, 8                 ; one push so far: keep the call aligned
    mov rdi, rax
    call list_new_filled_untracked ; tracked after OBJ_UNLOCK below
    add rsp, 8
    push rax                   ; save the new list

    ; Fill items: for i = 0..slicelength-1, idx = start + i*step
    ; Set new list size to slicelength (capacity already >= slicelength)
    mov rcx, [rsp + 8]        ; slicelength
    mov rdi, [rsp]             ; new list
    mov [rdi + PyListObject.ob_size], rcx

    ; Fast path: step == 1 → contiguous memcpy + bulk INCREF
    cmp r15, 1
    je .lgs_memcpy_fwd
    ; Fast path: step == -1 → contiguous memcpy + reverse + bulk INCREF
    cmp r15, -1
    je .lgs_reversed
    jmp .lgs_loop_start

.lgs_reversed:
    ; For step=-1: source is contiguous [stop+1 .. start] (slicelength elements)
    ; Copy forward, then reverse in place
    mov rax, r14               ; stop
    inc rax                    ; stop+1 = source start index
    ; Copy payloads
    mov rsi, [rbx + PyListObject.ob_item]
    mov rcx, rax
    lea rsi, [rsi + rcx*8]              ; src payloads + (stop+1)*8
    mov rdi, [rsp]            ; new list
    mov rdi, [rdi + PyListObject.ob_item]  ; dst payloads
    push rax                   ; save source start index
    push rax                   ; (twice: an even count keeps the call aligned)
    mov rdx, [rsp + 24]       ; slicelength (rsp+16=new list, rsp+24=slicelength)
    shl rdx, 3
    call ap_memcpy

    pop rax                    ; restore source start index
    pop rax

    ; Reverse in place: a[::-1] is the forward block, turned round.
    mov rsi, [rsp + 8]        ; slicelength
    mov rdi, [rsp]            ; new list
    mov rdi, [rdi + PyListObject.ob_item]
    call list_reverse_values
.lgs_rev_done:
    ; Bulk INCREF (reuse common path)
    jmp .lgs_incref_start

.lgs_memcpy_fwd:
    ; Copy payloads (contiguous)
    mov rsi, [rbx + PyListObject.ob_item]
    mov rax, r13
    lea rsi, [rsi + rax*8]              ; src payloads
    mov rdi, [rsp]            ; new list
    mov rdi, [rdi + PyListObject.ob_item]  ; dst payloads
    mov rdx, [rsp + 8]        ; slicelength
    shl rdx, 3
    call ap_memcpy

    ; Bulk INCREF all copied elements
.lgs_incref_start:
    mov rcx, [rsp + 8]        ; slicelength
    test rcx, rcx
    jz .lgs_done
    mov rdi, [rsp]             ; new list
    mov rdi, [rdi + PyListObject.ob_item]
    xor edx, edx
.lgs_incref_loop:
    cmp rdx, rcx
    jge .lgs_done
    mov r8, [rdi + rdx * 8]
    INCREF_V r8, r9
    inc rdx
    jmp .lgs_incref_loop

.lgs_loop_start:
    xor ecx, ecx              ; i = 0
.lgs_loop:
    cmp rcx, [rsp + 8]        ; slicelength
    jge .lgs_done
    ; idx = start + i * step
    mov rax, rcx
    imul rax, r15              ; i * step
    add rax, r13               ; start + i * step
    ; Get item from source list
    mov rdx, [rbx + PyListObject.ob_item]
    mov r8, [rdx + rax * 8]       ; item Value
    INCREF_V r8, r9
    ; Store item into new list
    mov rdi, [rsp]             ; new list
    mov rdi, [rdi + PyListObject.ob_item]
    mov [rdi + rcx * 8], r8
    inc rcx
    jmp .lgs_loop

.lgs_done:
    OBJ_UNLOCK rbx
    pop rbx                    ; new list (preserve across gc_track)
    add rsp, 8                 ; discard slicelength
    mov rdi, rbx
    call gc_track
    mov rax, rbx

    add rsp, 8                 ; undo alignment
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lgs_unlock_sorting:
    OBJ_UNLOCK rbx
    call set_list_sorting_error
.lgs_fail:
    RET_NULL                    ; a bound was not an index
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_getslice

;; ============================================================================
;; list_reverse_values(rdi = Value[], rsi = n) -> void
;;
;; Reverse a run of Values in place.  No refcount traffic: the array owns
;; exactly what it owned before.
;;
;; Four elements an iteration, two from each end: a 16-byte load holds two
;; Values, pshufd exchanges them, and the two halves are stored crosswise.
;; The scalar loop that was here moved two, and gcc vectorises CPython's
;; reverse_slice the same way, which is the whole of why list.reverse() was
;; half CPython's speed on a thousand-element list.
;; ============================================================================
global list_reverse_values
DEF_FUNC_BARE list_reverse_values
    cmp rsi, 2
    jb .lrv_done
    lea rdx, [rdi + rsi*8]      ; one past the last

.lrv_wide:
    lea rax, [rdi + 32]         ; the two 16-byte windows must not overlap
    cmp rax, rdx
    ja .lrv_narrow
    movdqu xmm0, [rdi]
    movdqu xmm1, [rdx - 16]
    pshufd xmm0, xmm0, 0x4E     ; swap the two Values within each window
    pshufd xmm1, xmm1, 0x4E
    movdqu [rdi], xmm1
    movdqu [rdx - 16], xmm0
    add rdi, 16
    sub rdx, 16
    jmp .lrv_wide

.lrv_narrow:
    sub rdx, 8                  ; the last element
.lrv_loop:
    cmp rdi, rdx
    jae .lrv_done
    mov rax, [rdi]
    mov rcx, [rdx]
    mov [rdi], rcx
    mov [rdx], rax
    add rdi, 8
    sub rdx, 8
    jmp .lrv_loop
.lrv_done:
    ret
END_FUNC list_reverse_values

;; ============================================================================
;; list_incref_range(rdi = Value[], rsi = count) -> void
;;
;; One reference for each element of a run.  A Value that is not a pointer
;; owns nothing and is skipped, which is the whole of INCREF_V.  The array
;; pointer and the end are in registers, so the loop is a load, a test, an
;; increment and a compare.
;; ============================================================================
DEF_FUNC_LOCAL list_incref_range
    test rsi, rsi
    jz .lir_done
    lea rsi, [rdi + rsi*8]
.lir_loop:
    mov rax, [rdi]
    INCREF_V rax, rcx
    add rdi, 8
    cmp rdi, rsi
    jb .lir_loop
.lir_done:
    leave
    ret
END_FUNC list_incref_range

;; ============================================================================
;; list_incref_range_by(rdi = Value[], rsi = count, rdx = n) -> void
;;
;; n references for each element, in one addition rather than n increments --
;; CPython's _Py_RefcntAdd, and for the same caller: a repeat puts every
;; source element into the result exactly n times.
;; ============================================================================
DEF_FUNC_LOCAL list_incref_range_by
    test rsi, rsi
    jz .lirb_done
    lea rsi, [rdi + rsi*8]
.lirb_loop:
    mov rax, [rdi]
    lea rcx, [rax - 1]
    cmp rcx, [rel v_ptr_max_m1]
    ja .lirb_next
    push rdi
    push rsi
    mov rdi, rax
    mov rsi, rdx
    extern obj_addref_bulk
    call obj_addref_bulk
    pop rsi
    pop rdi
.lirb_next:
    add rdi, 8
    cmp rdi, rsi
    jb .lirb_loop
.lirb_done:
    leave
    ret
END_FUNC list_incref_range_by

;; ============================================================================
;; list_concat(PyListObject *a, PyObject *b) -> PyListObject*
;; Fails: 0?
;; Concatenate two lists: [1,2] + [3,4] -> [1,2,3,4]
;; ============================================================================
LCC_NEW   equ 8                 ; the new list, across the two memcpys
LCC_FRAME equ 16                ; + 4 pushes = 48, 16-aligned
DEF_FUNC list_concat, LCC_FRAME
    BINOP_REQUIRE_LEFT list_type, TYPE_FLAG_LIST_SUBCLASS, 1
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi            ; rbx = list a
    mov r12, rsi            ; r12 = list b (Value)

    ; b is read as a list below.  An immediate's payload is not an address,
    ; and this worked on a tuple only by layout accident -- PyTupleObject
    ; happens to carry ob_size and ob_item at the same offsets.
    V_TEST_PTR r12, rcx
    ja .lc_type_error
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_LIST_TYPE rax, rcx, .lc_type_error

    ; Get sizes & copy under OBJ_LOCK2 (handles a == b safely)
    OBJ_LOCK2 rbx, r12
    mov r13, [rbx + PyListObject.ob_size]   ; r13 = len(a)
    mov r14, [r12 + PyListObject.ob_size]   ; r14 = len(b)

    lea rdi, [r13 + r14]
    call mem_fits_values
    ERR_NULL .lc_no_memory
    call list_new_filled_untracked
    mov [rbp - LCC_NEW], rax

    lea rcx, [r13 + r14]
    mov [rax + PyListObject.ob_size], rcx

    test r13, r13
    jz .lc_skip_a
    mov rdi, [rbp - LCC_NEW]
    mov rdi, [rdi + PyListObject.ob_item]
    mov rsi, [rbx + PyListObject.ob_item]
    mov rdx, r13
    shl rdx, 3
    call ap_memcpy
.lc_skip_a:
    test r14, r14
    jz .lc_skip_b
    mov rdi, [rbp - LCC_NEW]
    mov rdi, [rdi + PyListObject.ob_item]
    lea rdi, [rdi + r13*8]
    mov rsi, [r12 + PyListObject.ob_item]
    mov rdx, r14
    shl rdx, 3
    call ap_memcpy
.lc_skip_b:
    mov rdi, [rbp - LCC_NEW]
    mov rdi, [rdi + PyListObject.ob_item]
    lea rsi, [r13 + r14]
    call list_incref_range
    OBJ_UNLOCK2 rbx, r12
    mov rdi, [rbp - LCC_NEW]
    call gc_track

    mov rax, [rbp - LCC_NEW]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lc_no_memory:
    OBJ_UNLOCK2 rbx, r12
    jmp .lc_fail
.lc_type_error:
    mov rsi, r12
    CSTRING rdi, `can only concatenate list (not "\x01") to list`
    extern set_type_error_with_name
    call set_type_error_with_name
.lc_fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_concat

;; ============================================================================
;; list_repeat(PyListObject *list, PyObject *count) -> PyListObject*
;; Fails: 0?
;; Repeat a list: [1,2] * 3 -> [1,2,1,2,1,2]
;; ============================================================================
LRP_NEW   equ 8                 ; the new list, across the copies
LRP_DONE  equ 16                ; how much of it is written
LRP_FRAME equ 16                ; + 4 pushes = 48, 16-aligned
DEF_FUNC list_repeat, LRP_FRAME
    BINOP_REQUIRE_LEFT list_type, TYPE_FLAG_LIST_SUBCLASS, 1
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi            ; rbx = list
    ; Not a count at all: DECLINE rather than raise, so the protocol carries
    ; on to the right operand's __rmul__.  This raised, and `[1] * R()` for an
    ; R with an __rmul__ never reached it.  op_binary_op words the failure
    ; when nothing else answers either.
    mov rdi, rsi
    push rsi
    push rsi                    ; twice: rsp keeps its alignment
    extern binop_is_count
    call binop_is_count
    pop rsi
    pop rsi
    test eax, eax
    jz .rep_decline
    extern seq_repeat_count
    call seq_repeat_count    ; __index__ counts, and one too big to be an
    ERR_M1 .rep_decline
    mov r12, rax             ; index is refused rather than truncated

    ; Clamp negative to 0
    test r12, r12
    jg .rep_positive
    xor r12d, r12d
.rep_positive:

    OBJ_LOCK rbx
    mov r13, [rbx + PyListObject.ob_size]   ; r13 = len(list)
    mov r14, r13
    imul r14, r12                            ; r14 = total items
    jo .rep_unlock_overflow
    mov rdi, r14
    call mem_fits_values
    ERR_NULL .rep_unlock_decline

    call list_new_filled_untracked
    mov [rbp - LRP_NEW], rax
    mov [rax + PyListObject.ob_size], r14
    test r14, r14
    jz .rep_unlock_done

    mov rdi, [rax + PyListObject.ob_item]
    mov rsi, [rbx + PyListObject.ob_item]
    mov rdx, r13
    shl rdx, 3
    call ap_memcpy

    mov rdi, [rbx + PyListObject.ob_item]
    mov rsi, r13
    mov rdx, r12
    call list_incref_range_by
    OBJ_UNLOCK rbx

    mov [rbp - LRP_DONE], r13
.rep_double:
    mov rcx, [rbp - LRP_DONE]
    cmp rcx, r14
    jae .rep_done
    mov rdx, rcx
    mov rax, r14
    sub rax, rcx
    cmp rdx, rax
    cmova rdx, rax
    mov rdi, [rbp - LRP_NEW]
    mov rdi, [rdi + PyListObject.ob_item]
    mov rsi, rdi
    lea rdi, [rdi + rcx*8]
    add [rbp - LRP_DONE], rdx
    shl rdx, 3
    call ap_memcpy
    jmp .rep_double

.rep_unlock_done:
    OBJ_UNLOCK rbx
.rep_done:
    mov rdi, [rbp - LRP_NEW]
    call gc_track
    mov rax, [rbp - LRP_NEW]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.rep_unlock_decline:
    OBJ_UNLOCK rbx
    jmp .rep_decline
.rep_unlock_overflow:
    OBJ_UNLOCK rbx
    jmp .rep_overflow

.rep_decline:
    xor eax, eax
    xor edx, edx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.rep_overflow:
    extern exc_OverflowError_type
    FAIL exc_OverflowError_type, "too many items for list repetition", .rep_decline
END_FUNC list_repeat

;; ============================================================================
;; list_inplace_concat(left, right) -> rax = left, with a new reference
;; Fails: 0?
;; nb_iadd / sq_inplace_concat: extend left list in-place with right iterable
;; Returns (left, heap ptr) — same object.
;; ============================================================================
LIC_SELF   equ 8
; The right operand as it ARRIVED.  The refusal names its type, and the
; (payload, tag) pair it was unpacked into does not survive the fast paths:
; .lic_list reuses r13 for a length, so the tag read there was a size.
LIC_RIGHT  equ 32
LIC_FRAME  equ 56            ; + 3 pushes = 80, 16-aligned
DEF_FUNC list_inplace_concat, LIC_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - LIC_RIGHT], rsi
    mov rbx, rdi              ; left = self (list)
    ; Check if list is being sorted (ob_item == NULL)
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lic_sorting
    mov r12, rsi              ; right (iterable Value)
    mov [rbp - LIC_SELF], rdi

    ; Check right type for fast paths
    V_TEST_PTR r12, rcx
    ja .lic_type_error         ; non-pointer → error

    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, list_type
    je .lic_list
    IS_TYPE rax, tuple_type
    je .lic_tuple
    extern dict_type
    IS_TYPE rax, dict_type
    je .lic_dict_keys
    extern dict_keys_view_type
    IS_TYPE rax, dict_keys_view_type
    je .lic_dict_view_keys
    extern dict_values_view_type
    IS_TYPE rax, dict_values_view_type
    je .lic_dict_view_vals
    jmp .lic_generic

.lic_dict_view_keys:
    mov r12, [r12 + PyDictViewObject.dv_dict]
.lic_dict_keys:
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call list_extend_from_dict
    ERR_M1 .lic_fail
    jmp .lic_done

.lic_dict_view_vals:
    mov rdi, rbx
    mov rsi, [r12 + PyDictViewObject.dv_dict]
    mov edx, 1
    call list_extend_from_dict
    ERR_M1 .lic_fail
    jmp .lic_done

    ; Both shapes are a contiguous Value array and a size; only the field
    ; offsets differ.  list_extend_from_array grows once and copies once, and
    ; it is the same helper LIST_EXTEND and list.extend use -- `l += l`
    ; included, which is why it handles a source that is the destination's
    ; own array.
.lic_list:
    mov rdi, rbx
    mov rsi, r12
    call list_extend_from_list
    ERR_M1 .lic_fail
    jmp .lic_done

.lic_tuple:
    mov rdx, [r12 + PyTupleObject.ob_size]
    mov rsi, [r12 + PyTupleObject.ob_item]

.lic_from_array:
    mov rdi, rbx
    call list_extend_from_array
    ERR_M1 .lic_fail
    jmp .lic_done

.lic_generic:
    ; get_iterator_opt, not a tp_iter read: an object with __getitem__
    ; and no __iter__ is iterable, and the slot read rejected it.
    mov rdi, r12
    call get_iterator_opt
    ERR_PENDING .lic_fail
    test rax, rax
    jz .lic_type_error
    mov rdi, rbx
    mov rsi, r12
    mov rdx, rax
    call list_extend_iter
    ERR_M1 .lic_fail

.lic_done:
    ; Return (self, heap ptr) — INCREF self
    INCREF rbx
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lic_sorting:
    call set_list_sorting_error
.lic_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lic_type_error:
    ; `L += x` is L.extend(x), so what it needs of x is that it be ITERABLE --
    ; and that is what CPython says when it is not: "'N' object is not
    ; iterable".  The concatenation wording belongs to `L + x`, where the
    ; right operand has to be a list and not merely iterable; this reported
    ; the wrong requirement for the wrong operator.
    ;
    mov rsi, [rbp - LIC_RIGHT]
    CSTRING rdi, `'\x01' object is not iterable`
    call set_type_error_with_name
    jmp .lic_fail
END_FUNC list_inplace_concat

;; ============================================================================
;; list_inplace_repeat(left, right) -> rax = left, with a new reference
;; Fails: 0?
;; nb_imul / sq_inplace_repeat: repeat left list in-place by right integer
;; Returns (left, heap ptr) — same object.
;; ============================================================================
LIR_NEWSIZE equ 8             ; the grown size, across ap_realloc
LIR_OLDSIZE equ 16
LIR_FRAME   equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC list_inplace_repeat, LIR_FRAME
    ; The count must be an integer, or something with an __index__: `[1] *
    ; Index()` is a list of three in CPython and this declined it, and the
    ; caller then reported the failure as an unsupported `*`.  Anything else
    ; still declines, so a right operand with an __rmul__ of its own is still
    ; asked -- which is the order CPython's PyNumber_InPlaceMultiply keeps.
    ; Checked before the pushes, so the decline is a bare leave/ret.
    push rdi                    ; save the left Value (both are leaves, so the
    mov rdi, rsi                ; odd rsp across the calls is harmless)
    call int_is_integer
    pop rdi
    test eax, eax
    jnz .lir_have_count
    push rdi
    mov rdi, rsi
    call binop_is_count
    pop rdi
    test eax, eax
    jz .lir_decline
.lir_have_count:
    push rbx
    push r12
    push r13

    mov rbx, rdi              ; self (list)
    ; Check if list is being sorted (ob_item == NULL)
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lir_sorting

    ; The same funnel sq_repeat uses.  int_to_i64 truncated, so `a *= 2**64`
    ; emptied the list instead of refusing.
    call seq_repeat_count
    ERR_M1 .lir_fail
    mov r12, rax              ; r12 = count

    ; Handle count <= 0: clear list
    test r12, r12
    jle .lir_clear

    ; count == 1: no-op
    cmp r12, 1
    je .lir_done

    ; count >= 2: replicate items under OBJ_LOCK
    OBJ_LOCK rbx
    cmp qword [rbx + PyListObject.ob_item], 0
    je .lir_unlock_sorting
    mov rax, [rbx + PyListObject.ob_size]
    mov [rbp - LIR_OLDSIZE], rax
    test rax, rax
    jz .lir_unlock_done

    mov r13, rax
    imul rax, r12
    jo .lir_unlock_toobig
    mov [rbp - LIR_NEWSIZE], rax
    mov rdi, rax
    call mem_fits_values
    ERR_NULL .lir_unlock_toobig
    mov rax, [rbp - LIR_NEWSIZE]

    mov rdi, [rbx + PyListObject.ob_item]
    mov rsi, rax
    shl rsi, 3
    call ap_realloc
    mov [rbx + PyListObject.ob_item], rax
    mov rax, [rbp - LIR_NEWSIZE]
    mov [rbx + PyListObject.ob_size], rax
    mov [rbx + PyListObject.allocated], rax

    mov rax, [rbx + PyListObject.ob_item]
    mov ecx, 1
.lir_copy_outer:
    cmp rcx, r12
    jge .lir_unlock_done
    push rcx

    mov rdx, rcx
    imul rdx, r13

    xor ecx, ecx
.lir_copy_inner:
    cmp rcx, r13
    jge .lir_copy_next
    mov r9, [rax + rcx * 8]
    mov [rax + rdx * 8], r9
    INCREF_V r9, r10
    inc rdx
    inc rcx
    jmp .lir_copy_inner

.lir_copy_next:
    pop rcx
    inc rcx
    jmp .lir_copy_outer

.lir_unlock_done:
    OBJ_UNLOCK rbx
    jmp .lir_done

.lir_unlock_toobig:
    OBJ_UNLOCK rbx
    jmp .lir_toobig

.lir_unlock_sorting:
    OBJ_UNLOCK rbx
    jmp .lir_sorting

.lir_clear:
    mov rdi, rbx
    call list_clear                 ; detaches before it releases

.lir_done:
    INCREF rbx
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lir_toobig:
    SET_EXC exc_MemoryError_type, ""
    jmp .lir_fail
.lir_sorting:
    call set_list_sorting_error
.lir_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lir_decline:
    ; Reached before the pushes, so there is no mirror to unwind.
    xor eax, eax                ; NULL Value = NotImplemented
    leave
    ret
END_FUNC list_inplace_repeat

;; ============================================================================
;; obj_length_hint(rdi = iterable Value) -> rax = hint >= 0, 0 without one
;; Fails: -1
;; ============================================================================
DEF_FUNC_BARE obj_length_hint
    xor esi, esi
    jmp obj_length_hint_or
END_FUNC obj_length_hint

;; ============================================================================
;; obj_length_hint_or(rdi = iterable Value, rsi = what to answer without a
;;   hint) -> rax = that, or the hint, >= 0
;; Fails: -1
;; CPython's PyObject_LengthHint: checks sq_length /
;; mp_length first (suppressing TypeError and falling through), then
;; __length_hint__ (propagating exceptions, rejecting non-int / negative,
;; ignoring NotImplemented).
;; ============================================================================
OLH_OBJ   equ 8
OLH_EXC   equ 16
OLH_DEF   equ 24
OLH_HINT  equ 32
OLH_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC obj_length_hint_or, OLH_FRAME
    mov [rbp - OLH_OBJ], rdi
    mov [rbp - OLH_DEF], rsi
    DUNDER_EXC_SAVE [rbp - OLH_EXC]

    V_TEST_PTR rdi, rax
    ja .olh_zero
    mov rcx, [rdi + PyObject.ob_type]
    mov rax, [rcx + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .olh_try_mp
    mov rax, [rax + PySequenceMethods.sq_length]
    test rax, rax
    jnz .olh_call_len
.olh_try_mp:
    mov rax, [rcx + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .olh_try_hint
    mov rax, [rax + PyMappingMethods.mp_length]
    test rax, rax
    jz .olh_try_hint
.olh_call_len:
    mov rdi, [rbp - OLH_OBJ]
    call rax
    test rax, rax
    jge .olh_clamp
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .olh_try_hint
    extern exc_isinstance
    lea rsi, [rel exc_TypeError_type]
    call exc_isinstance         ; err: static exc type cannot fail
    test eax, eax
    jz .olh_fail
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.olh_try_hint:
    mov rdi, [rbp - OLH_OBJ]
    CSTRING rsi, "__length_hint__"
    extern dunder_call_1
    call dunder_call_1          ; err: 0 checked via EXC_RAISED_SINCE below
    test rax, rax
    jz .olh_hint_none
    extern notimpl_singleton
    CMP_SYM rax, notimpl_singleton
    je .olh_hint_drop
    mov [rbp - OLH_HINT], rax
    mov rdi, rax
    call int_is_integer
    test eax, eax
    jz .olh_hint_not_int
    mov rdi, [rbp - OLH_HINT]
    call int_unwrap
    mov [rbp - OLH_EXC], rdi
    mov [rbp - OLH_DEF], rdx
    mov rdi, [rbp - OLH_HINT]
    DECREF_V rdi, rcx
    cmp dword [rbp - OLH_DEF], INT_KIND_I64
    jne .olh_hint_huge
    mov rax, [rbp - OLH_EXC]
    test rax, rax
    js .olh_hint_neg
    jmp .olh_clamp
.olh_hint_drop:
    mov rdi, rax
    call obj_decref
    jmp .olh_zero
.olh_hint_none:
    ; No __length_hint__, or one whose TypeError means as much.
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .olh_zero
    cmp rdi, [rbp - OLH_EXC]
    je .olh_zero
    lea rsi, [rel exc_TypeError_type]
    call exc_isinstance         ; err: static exc type cannot fail
    test eax, eax
    jz .olh_fail
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.olh_zero:
    mov rax, [rbp - OLH_DEF]
    leave
    ret
.olh_clamp:
    leave
    ret
.olh_hint_not_int:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "__length_hint__ must be an integer, not %T"
    mov rdx, [rbp - OLH_HINT]
    call exc_format
    mov rdi, [rbp - OLH_HINT]
    DECREF_V rdi, rcx
    jmp .olh_fail
.olh_hint_huge:
    FAIL exc_OverflowError_type, "Python int too large to convert to C ssize_t", .olh_fail
.olh_hint_neg:
    SET_EXC exc_ValueError_type, "__length_hint__() should return >= 0"
.olh_fail:
    mov rax, -1
    leave
    ret
END_FUNC obj_length_hint_or

;; ============================================================================
;; list_extend_iter(rdi = list, rsi = iterable Value, rdx = its iterator, owned)
;;   -> rax = 0
;; Fails: -1
;; Append everything the iterator has.  What the iterable says its length is
;; counts only for refusing one there is no room for, and a length the list
;; could not have is ignored, as in CPython: the iterable may be lying.
;; ============================================================================
LEI_ITEM  equ 8
LEI_EXC   equ 16
LEI_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC list_extend_iter, LEI_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rdx
    mov rdi, rsi
    call obj_length_hint
    ERR_M1 .fail
    add rax, [rbx + PyListObject.ob_size]
    jo .start
    mov rdi, rax
    call mem_fits_values
    ERR_NULL .fail
.start:
    DUNDER_EXC_SAVE [rbp - LEI_EXC]
.loop:
    mov rdi, r12
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    test rax, rax
    jz .exhausted
    call rax                    ; a Value, or 0 at the end and on an error
    test rax, rax
    jz .exhausted
    mov [rbp - LEI_ITEM], rax
    mov rdi, rbx
    mov rsi, rax
    call list_append_steal
    ERR_M1 .append_failed
    jmp .loop

.exhausted:
    mov rdi, r12
    call obj_decref
    xor eax, eax
    EXC_RAISED_SINCE [rbp - LEI_EXC], rcx, .raised
.out:
    pop r12
    pop rbx
    leave
    ret
.append_failed:
    mov rdi, [rbp - LEI_ITEM]
    DECREF_V rdi, rsi
.fail:
    mov rdi, r12
    call obj_decref
.raised:
    mov rax, -1
    jmp .out
END_FUNC list_extend_iter

;; ============================================================================
;; list_from_iterable(rdi = iterable Value) -> rax = PyListObject*, or 0
;; Fails: 0
;; Build a new list from any iterable, taking bulk fast paths for exact built-in
;; containers (list, tuple, ASCII str, dict/views, set/frozenset, range).
;; Shared by list(iterable) and sorted(iterable).
;; ============================================================================
LFI_ITER    equ 8       ; iterator object (generic fallback)
LFI_EXC     equ 16      ; current_exception on entry
LFI_SRC     equ 24      ; iterable Value across fallback calls
LFI_ITEM    equ 32      ; what is being appended
LFI_FRAME   equ 40      ; + 3 pushes = 64, 16-aligned
global list_from_iterable
DEF_FUNC list_from_iterable, LFI_FRAME
    push rbx
    push r12
    push r13
    DUNDER_EXC_SAVE [rbp - LFI_EXC]
    mov [rbp - LFI_SRC], rdi

    ; Exact built-in containers need no iterator: copy/fill directly.
    V_TEST_PTR rdi, rax
    ja .lfi_make_list
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, list_type
    je .lfi_from_list
    IS_TYPE rax, tuple_type
    je .lfi_from_tuple
    IS_TYPE rax, str_type
    jne .lfi_check_other
    mov r13, [rdi + PyStrObject.ob_size]
    cmp r13, [rdi + PyStrObject.ob_length]
    jne .lfi_make_list
    ; Exact ASCII str: verify no raw high-bit bytes (malformed UTF-8 with
    ; ob_size == ob_length), then fill directly from immortal str_char_table.
    mov rbx, rdi
    test r13, r13
    jz .lfi_empty
    lea rsi, [rbx + PyStrObject.data]
    xor ecx, ecx
    mov rdx, 0x8080808080808080
.lfi_chk_w:
    lea rax, [rcx + 8]
    cmp rax, r13
    ja .lfi_chk_b
    test [rsi + rcx], rdx
    jnz .lfi_str_nonascii
    add rcx, 8
    jmp .lfi_chk_w
.lfi_chk_b:
    cmp rcx, r13
    jae .lfi_str_ascii_ok
    test byte [rsi + rcx], 0x80
    jnz .lfi_str_nonascii
    inc rcx
    jmp .lfi_chk_b
.lfi_str_nonascii:
    mov rdi, rbx
    jmp .lfi_make_list
.lfi_str_ascii_ok:
    mov rdi, r13
    call list_new_filled
    mov [rax + PyListObject.ob_size], r13
    mov rdx, [rax + PyListObject.ob_item]
    lea rsi, [rbx + PyStrObject.data]
    lea rdi, [rel str_char_table]
    xor ecx, ecx
.lfi_ascii_loop:
    movzx r8d, byte [rsi + rcx]
    shl r8d, 6
    lea r9, [rdi + r8]
    mov [rdx + rcx * 8], r9
    inc rcx
    cmp rcx, r13
    jb .lfi_ascii_loop
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lfi_from_tuple:
    mov r13, [rdi + PyTupleObject.ob_size]
    mov rbx, [rdi + PyTupleObject.ob_item]
    jmp .lfi_from_array
.lfi_from_list:
    call list_copy
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lfi_from_dict_view_keys:
    mov rdi, [rdi + PyDictViewObject.dv_dict]
.lfi_from_dict_keys:
    xor r13d, r13d
    jmp .lfi_from_dict_do
.lfi_from_dict_view_vals:
    mov rdi, [rdi + PyDictViewObject.dv_dict]
    mov r13d, 1
.lfi_from_dict_do:
    mov rbx, rdi                    ; src dict
    xor edi, edi
    call list_new
    mov r12, rax                    ; dst list
    mov rdi, r12
    mov rsi, rbx
    mov edx, r13d
    call list_extend_from_dict
    ERR_M1 .lfi_bulk_fail
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lfi_from_set:
    mov rbx, rdi                    ; src set/frozenset
    xor edi, edi
    call list_new
    mov r12, rax                    ; dst list
    mov rdi, r12
    mov rsi, rbx
    call list_extend_from_set
    ERR_M1 .lfi_bulk_fail
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lfi_bulk_fail:
    mov rdi, r12
    call obj_decref
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lfi_check_other:
    IS_TYPE rax, dict_type
    je .lfi_from_dict_keys
    IS_TYPE rax, dict_keys_view_type
    je .lfi_from_dict_view_keys
    IS_TYPE rax, dict_values_view_type
    je .lfi_from_dict_view_vals
    extern set_type
    IS_TYPE rax, set_type
    je .lfi_from_set
    extern frozenset_type
    IS_TYPE rax, frozenset_type
    je .lfi_from_set
    extern range_obj_type
    IS_TYPE rax, range_obj_type
    jne .lfi_make_list
    ; With immediate bounds, every yielded value fits the immediate encoding
    ; and the length fits int64. The stride applies unchanged to encoded ints.
    cmp qword [rdi + PyRangeObject.wide], 0
    jne .lfi_make_list
    V_TEST_INT_M [rdi + PyRangeObject.vstart], rcx
    jb .lfi_make_list
    V_TEST_INT_M [rdi + PyRangeObject.vstop], rcx
    jb .lfi_make_list
    mov rbx, rdi
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    call [rax + PySequenceMethods.sq_length]
    mov r13, rax
    mov rdi, rax
    call mem_fits_values
    ERR_NULL .lfi_fail
    call list_new_filled
    mov rcx, r13
    test rcx, rcx
    jz .lfi_range_done
    mov rdx, [rax + PyListObject.ob_item]
    mov rsi, [rbx + PyRangeObject.vstart]
    mov r8, [rbx + PyRangeObject.step]
.lfi_range_fill:
    mov [rdx], rsi
    add rsi, r8
    add rdx, 8
    dec rcx
    jnz .lfi_range_fill
    mov [rax + PyListObject.ob_size], r13
.lfi_range_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.lfi_from_array:
    mov rdi, r13
    call list_new_filled
    test r13, r13
    jz .lfi_array_done
    mov rdx, [rax + PyListObject.ob_item]
    xor ecx, ecx
    cmp r13, 8
    jb .lfi_array_copy
    V_TEST_PTR_M [rbx], rdi
    jbe .lfi_array_copy
    lea r8, [r13 - 3]
    pxor xmm2, xmm2
.lfi_array_group:
    movdqu xmm0, [rbx + rcx*8]
    movdqu xmm1, [rbx + rcx*8 + 16]
    movdqu [rdx + rcx*8], xmm0
    movdqu [rdx + rcx*8 + 16], xmm1
    LIST_IMMEDIATE_GROUP edi
    jnz .lfi_array_copy
    add rcx, 4
    cmp rcx, r8
    jb .lfi_array_group
    cmp rcx, r13
    je .lfi_array_filled
.lfi_array_copy:
    mov rsi, [rbx + rcx*8]
    mov [rdx + rcx*8], rsi
    INCREF_V rsi, rdi
    inc rcx
    cmp rcx, r13
    jb .lfi_array_copy
.lfi_array_filled:
    mov [rax + PyListObject.ob_size], r13
.lfi_array_done:
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lfi_make_list:
    ; Acquire the iterator before asking the original iterable for capacity.
    ; Both steps can run Python, and iterator errors take precedence.
    mov rdi, [rbp - LFI_SRC]
    extern get_iterator
    call get_iterator
    ERR_NULL .lfi_fail
    mov [rbp - LFI_ITER], rax

    ; Propagate a length or __length_hint__ error before allocating the list,
    ; and refuse one there is no room for before taking anything.
    mov rdi, [rbp - LFI_SRC]
    call obj_length_hint
    ERR_M1 .lfi_length_hint_failed
    mov rdi, rax
    call mem_fits_values
    ERR_NULL .lfi_length_hint_failed
    mov r13d, 1048576           ; a hint may be wrong: believe it up to here
    cmp rdi, r13
    cmovb r13, rdi
    mov rdi, r13
    call list_new
    mov rbx, rax            ; rbx = new list

    ; Iterate and append (call_iternext handles heaptype __next__)
.lfi_loop:
    mov rdi, [rbp - LFI_ITER]
    extern call_iternext
    call call_iternext          ; err: .lfi_done checks EXC_RAISED_SINCE
    test rax, rax
    jz .lfi_done            ; StopIteration

    ; Append item to list, transferring iternext's owned reference
    mov [rbp - LFI_ITEM], rax
    mov rdi, rbx
    mov rsi, rax
    call list_append_steal
    ERR_M1 .lfi_append_failed
    jmp .lfi_loop

.lfi_done:
    mov rdi, [rbp - LFI_ITER]
    call obj_decref

    EXC_RAISED_SINCE [rbp - LFI_EXC], rax, .lfi_exc_cleanup

    mov rax, rbx            ; return the list
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lfi_append_failed:
    mov rdi, [rbp - LFI_ITEM]
    DECREF_V rdi, rsi
    mov rdi, [rbp - LFI_ITER]
    call obj_decref
.lfi_exc_cleanup:
    mov rdi, rbx
    call obj_decref
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lfi_empty:
    xor edi, edi
    call list_new
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lfi_length_hint_failed:
    mov rdi, [rbp - LFI_ITER]
    call obj_decref
.lfi_fail:
    RET_NULL
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_from_iterable

;; ============================================================================
;; list_type_call(PyTypeObject *type, PyObject **args, int64_t nargs) -> PyListObject*
;; Fails: 0
;; Constructor: list() or list(iterable)
;; ============================================================================
DEF_FUNC_BARE list_type_call
    ; Reject keyword arguments
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jnz .ltc_kwarg_error

    ; list() — no args: return empty list
    test rdx, rdx
    jz .ltc_empty

    ; list(iterable) — exactly 1 arg
    cmp rdx, 1
    jne .ltc_error
    mov rdi, [rsi]
    jmp list_from_iterable

.ltc_empty:
    xor edi, edi
    jmp list_new

.ltc_error:
    push rbp
    mov rbp, rsp
    mov rsi, rdx
    CSTRING rdi, "list expected at most 1 argument, got "
    xor edx, edx
    extern set_type_error_counted
    call set_type_error_counted
    RET_NULL
    leave
    ret

.ltc_kwarg_error:
    push rbp
    mov rbp, rsp
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_TypeError_type, "list() takes no keyword arguments", .ltc_kw_fail
.ltc_kw_fail:
    RET_NULL
    leave
    ret
END_FUNC list_type_call

;; ============================================================================
;; Data section
;; ============================================================================
section .rodata

list_name_str: db "list", 0
section .data
; list_repr_str removed - repr now in src/repr.asm

; List number methods (just bool)
align 8
list_number_methods:
    dq 0                    ; nb_add -- concatenation is sq_concat, as in
                            ; CPython, so that PyNumber_Add can ask the RIGHT
                            ; operand before falling back to it
    dq 0                    ; nb_subtract
    dq 0                    ; nb_multiply -- repetition is sq_repeat (CPython)
    dq 0                    ; nb_remainder
    dq 0                    ; nb_divmod
    dq 0                    ; nb_power
    dq 0                    ; nb_negative
    dq 0                    ; nb_positive
    dq 0                    ; nb_absolute
    dq list_bool            ; nb_bool
    dq 0                    ; nb_invert
    dq 0                    ; nb_lshift
    dq 0                    ; nb_rshift
    dq 0                    ; nb_and
    dq 0                    ; nb_xor
    dq 0                    ; nb_or
    dq 0                    ; nb_int
    dq 0                    ; nb_float
    dq 0                    ; nb_floor_divide
    dq 0                    ; nb_true_divide
    dq 0                    ; nb_index
    dq 0                        ; nb_iadd -- `l += x` is sq_inplace_concat, as
                                ; in CPython.  Through nb_iadd it ran ahead of
                                ; the reflected half, so `l += obj` for an obj
                                ; with only an __radd__ reported that the obj
                                ; was not iterable instead of asking it.
    dq 0                        ; nb_isub         +176
    dq 0                        ; nb_imul -- `l *= n` is sq_inplace_repeat (CPython)
    dq 0                        ; nb_irem         +192
    dq 0                        ; nb_ipow         +200
    dq 0                        ; nb_ilshift      +208
    dq 0                        ; nb_irshift      +216
    dq 0                        ; nb_iand         +224
    dq 0                        ; nb_ixor         +232
    dq 0                        ; nb_ior          +240
    dq 0                        ; nb_ifloor_divide +248
    dq 0                        ; nb_itrue_divide +256
    dq 0 ; nb_matmul
    dq 0 ; nb_imatmul

; List sequence methods
align 8
list_sequence_methods:
    dq list_len             ; sq_length
    dq list_concat          ; sq_concat
    dq list_repeat          ; sq_repeat
    dq list_getitem         ; sq_item
    dq list_setitem         ; sq_ass_item
    dq list_contains        ; sq_contains
    dq list_inplace_concat  ; sq_inplace_concat
    dq list_inplace_repeat  ; sq_inplace_repeat

section .text

;; ============================================================================
;; list_richcompare(left, right, op) -> (rax, edx)
;; Fails: 0?
;; Compare two lists and return the comparison Value.
;; Supports EQ, NE, LT, LE, GT, GE (lexicographic for ordering).
;; ============================================================================
; Comparing two structures that reach each other -- a=[]; a.append(a);
; b=[]; b.append(b); a==b -- recursed until the machine stack ran out; the
; identity fast path inside only catches a==a.  The body is wrapped so its
; several exits need not each be touched.
DEF_FUNC list_richcompare
    C_RECURSION_ENTER .lrc_too_deep
    call list_richcompare_inner   ; err: its answer is this function's own
    C_RECURSION_LEAVE
    leave
    ret
.lrc_too_deep:
    C_RECURSION_LEAVE
    SET_EXC exc_RecursionError_type, "maximum recursion depth exceeded in comparison"
    RET_NULL
    leave
    ret
END_FUNC list_richcompare

LRC_LEFT     equ 8
LRC_RIGHT    equ 16
LRC_OP       equ 24
LRC_IDX      equ 32
LRC_RES      equ 40
LRC_FRAME    equ 48         ; + 0 pushes = 48, 16-aligned

;; list_richcompare_inner(rdi = left, rsi = right Value, edx = op) -> rax = comparison Value or 0
;; CPython's list_richcompare, followed exactly: both sizes are re-read on
;; every iteration because an element's __eq__ can mutate or clear either
;; list (bpo-38588). If the index has run off the end of what remains, the
;; *current* sizes are compared instead, so [X()] == [Y()] (where each __eq__
;; empties the other list) returns True.
;; Fails: 0?
DEF_FUNC_LOCAL list_richcompare_inner, LRC_FRAME
    ; Verify right is a list; anything else is NotImplemented.
    V_TEST_PTR rsi, rax
    ja .lrc_not_impl
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_LIST_TYPE rax, r9, .lrc_not_impl

    mov [rbp - LRC_LEFT], rdi
    mov [rbp - LRC_RIGHT], rsi
    mov [rbp - LRC_OP], rdx
    mov qword [rbp - LRC_IDX], 0

    ; Lengths that differ settle == and != without looking at an element,
    ; which is CPython's first line here too.  It is not merely a shortcut:
    ; the loop below cannot reach this answer cheaply, because it compares
    ; min(len) elements first and only then falls out to the size compare.
    mov edx, [rbp - LRC_OP]
    cmp edx, PY_EQ
    je .lrc_len_shortcut
    cmp edx, PY_NE
    jne .lrc_elem_loop
.lrc_len_shortcut:
    mov rax, [rdi + PyListObject.ob_size]
    cmp rax, [rsi + PyListObject.ob_size]
    jne .lrc_ran_out            ; which compares the sizes for this op

.lrc_elem_loop:
    mov rax, [rbp - LRC_IDX]
    mov r8, [rbp - LRC_LEFT]
    mov r9, [rbp - LRC_RIGHT]
    OBJ_LOCK2 r8, r9
    mov r10, [r8 + PyListObject.ob_size]
    cmp r10, [r9 + PyListObject.ob_size]
    cmovg r10, [r9 + PyListObject.ob_size]
    cmp rax, r10
    jge .lrc_unlock_ran_out

    ; Keep both arrays pinned while scanning an identical prefix. Stop at
    ; the first mismatch so any Python comparison still runs unlocked.
    mov r11, [r8 + PyListObject.ob_item]
    mov rcx, [r9 + PyListObject.ob_item]
.lrc_scan:
    mov rdi, [r11 + rax * 8]
    mov rsi, [rcx + rax * 8]
    cmp rdi, rsi
    jne .lrc_mismatch
    inc rax
    cmp rax, r10
    jl .lrc_scan
    jmp .lrc_unlock_ran_out

.lrc_mismatch:
    mov [rbp - LRC_IDX], rax
    mov rdx, rdi
    and rdx, rsi
    cmp rdx, [rel v_int_lo]
    jae .lrc_unlock_differ
    INCREF_V rdi, rdx
    INCREF_V rsi, rdx
    OBJ_UNLOCK2 r8, r9
    push rdi
    push rsi
    mov edx, PY_EQ
    call obj_richcompare_bool       ; err: checked below after dropping pins
    mov [rbp - LRC_RES], rax
    pop rdi                         ; pinned rsi (rsp now 8-aligned)
    sub rsp, 8
    DECREF_V rdi, rdx
    add rsp, 8
    pop rdi                         ; pinned rdi (rsp now 16-aligned)
    DECREF_V rdi, rdx
    mov rax, [rbp - LRC_RES]
    cmp eax, -1
    je .lrc_error
    test eax, eax
    jz .lrc_differ

.lrc_next:
    inc qword [rbp - LRC_IDX]
    jmp .lrc_elem_loop

.lrc_unlock_ran_out:
    OBJ_UNLOCK2 r8, r9
    jmp .lrc_ran_out

.lrc_unlock_differ:
    OBJ_UNLOCK2 r8, r9
.lrc_differ:
    mov rax, [rbp - LRC_IDX]
    mov r8, [rbp - LRC_LEFT]
    mov r9, [rbp - LRC_RIGHT]
    OBJ_LOCK2 r8, r9
    cmp rax, [r8 + PyListObject.ob_size]
    jge .lrc_unlock_ran_out
    cmp rax, [r9 + PyListObject.ob_size]
    jge .lrc_unlock_ran_out

    mov edx, [rbp - LRC_OP]
    cmp edx, PY_EQ
    je .lrc_unlock_false
    cmp edx, PY_NE
    je .lrc_unlock_true

    mov rcx, [r8 + PyListObject.ob_item]
    mov rdi, [rcx + rax * 8]
    mov rcx, [r9 + PyListObject.ob_item]
    mov rsi, [rcx + rax * 8]
    INCREF_V rdi, rcx
    INCREF_V rsi, rcx
    OBJ_UNLOCK2 r8, r9
    push rdi
    push rsi
    ; The ordering dunder's result belongs to the caller. Only the
    ; preceding equality checks need truth coercion.
    mov edx, [rbp - LRC_OP]
    call obj_richcompare            ; err: return the result after dropping pins
    mov [rbp - LRC_RES], rax
    pop rdi                         ; pinned rsi (rsp now 8-aligned)
    sub rsp, 8
    DECREF_V rdi, rdx
    add rsp, 8
    pop rdi                         ; pinned rdi (rsp now 16-aligned)
    DECREF_V rdi, rdx
    mov rax, [rbp - LRC_RES]
    leave
    ret
.lrc_unlock_false:
    OBJ_UNLOCK2 r8, r9
    jmp .lrc_return_false
.lrc_unlock_true:
    OBJ_UNLOCK2 r8, r9
    jmp .lrc_return_true

.lrc_ran_out:
    ; No element decided it: compare the current lengths.
    mov rcx, [rbp - LRC_LEFT]
    mov rcx, [rcx + PyListObject.ob_size]
    mov r8, [rbp - LRC_RIGHT]
    mov r8, [r8 + PyListObject.ob_size]
    mov rdx, [rbp - LRC_OP]

    cmp edx, PY_EQ
    je .lrc_len_eq
    cmp edx, PY_NE
    je .lrc_len_ne
    cmp edx, PY_LT
    je .lrc_len_lt
    cmp edx, PY_LE
    je .lrc_len_le
    cmp edx, PY_GT
    je .lrc_len_gt
    cmp rcx, r8                 ; PY_GE
    jge .lrc_return_true
    jmp .lrc_return_false

.lrc_len_eq:
    cmp rcx, r8
    je .lrc_return_true
    jmp .lrc_return_false
.lrc_len_ne:
    cmp rcx, r8
    jne .lrc_return_true
    jmp .lrc_return_false
.lrc_len_lt:
    cmp rcx, r8
    jl .lrc_return_true
    jmp .lrc_return_false
.lrc_len_le:
    cmp rcx, r8
    jle .lrc_return_true
    jmp .lrc_return_false
.lrc_len_gt:
    cmp rcx, r8
    jg .lrc_return_true
    jmp .lrc_return_false

.lrc_return_true:
    mov eax, 1
    RET_BOOL_RAX
    leave
    ret

.lrc_return_false:
    xor eax, eax
    RET_BOOL_RAX
    leave
    ret

.lrc_not_impl:
    RET_NULL
    leave
    ret

.lrc_error:
    RET_NULL                    ; an element's comparison raised
    leave
    ret
END_FUNC list_richcompare_inner

section .data

; List mapping methods
align 8
list_mapping_methods:
    dq list_len             ; mp_length
    dq list_subscript       ; mp_subscript
    dq list_ass_subscript   ; mp_ass_subscript

; List type object
align 8
global list_type
list_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq list_name_str        ; tp_name
    dq PyListObject_size    ; tp_basicsize
    dq list_dealloc         ; tp_dealloc
    dq list_repr            ; tp_repr
    dq list_repr            ; tp_str
    extern hash_not_implemented
    dq hash_not_implemented ; tp_hash (raises TypeError)
    dq 0                ; tp_call  (instances are not callable)
    dq 0                    ; tp_getattr
    dq 0                    ; tp_setattr
    dq list_richcompare     ; tp_richcompare
    dq 0                    ; tp_iter (set by iter_obj.asm)
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq list_type_call       ; tp_new  (constructor)
    dq list_number_methods  ; tp_as_number
    dq list_sequence_methods ; tp_as_sequence
    dq list_mapping_methods ; tp_as_mapping
    dq 0                    ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_LIST_SUBCLASS | TYPE_FLAG_SEQUENCE ; tp_flags
    dq 0                    ; tp_bases
    dq list_traverse                        ; tp_traverse
    dq list_clear                        ; tp_clear
    dq 0       ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .text

;; ============================================================================
;; GC traverse and clear: kept beside the type definition since only this
;; file knows which list fields hold owned references.
;; ============================================================================

;; ============================================================================
;; TRAVERSE AND CLEAR FUNCTIONS
;; ============================================================================
; Convention: tp_traverse(rdi=obj, r14=visit_callback)
;             tp_clear(rdi=obj)
; The VISIT_* macros use r14 as the callback.

;; ============================================================================
;; list_traverse(rdi = PyListObject*, r14 = visitproc) -> void
;; ============================================================================
DEF_FUNC_LOCAL list_traverse
    push rbx
    push r12
    push r13
    push r15

    mov rbx, rdi                       ; obj
    mov r12, [rbx + PyListObject.ob_item]       ; payloads
    mov r13, [rbx + PyListObject.ob_size]
    test r13, r13
    jz .done

.loop:
    dec r13
    mov rdi, [r12]
    VISIT_V rdi, rsi
    add r12, 8
    test r13, r13
    jnz .loop
.done:
    pop r15
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_traverse

;; list_clear(rdi = list) -> void
;; Empty a list and release everything it held.  tp_clear, and what clear(),
;; __init__ and `l *= 0` all mean.
;;
;; The array is DETACHED first and only then walked.  Releasing an item runs
;; its __del__, which is arbitrary Python: a second clear() that still found
;; these items installed released every one of them again, and an append()
;; could realloc the array out from under the walk.  CPython's list_clear
;; takes the array away before it drops a single reference, for this reason;
;; dict_clear_all (src/pyo/dict.asm) is the same function for dicts.
;;
;; A list being sorted has ob_size 0 and is left alone.
DEF_FUNC list_clear
    push rbx
    push r12
    push r13
    push r15

    mov rbx, rdi
    OBJ_LOCK rbx
    mov r13, [rbx + PyListObject.ob_size]
    test r13, r13
    jz .unlock_done

    mov r15, [rbx + PyListObject.ob_item]       ; the detached array
    lea rax, [rel list_empty_items]
    mov [rbx + PyListObject.ob_item], rax
    mov qword [rbx + PyListObject.allocated], 0
    mov qword [rbx + PyListObject.ob_size], 0
    OBJ_UNLOCK rbx
    mov r12, r15
.loop:
    mov rdi, [r12]
    DECREF_V rdi, rsi
    add r12, 8
    dec r13
    jnz .loop

    mov rdi, r15
    call ap_free
    jmp .done
.unlock_done:
    OBJ_UNLOCK rbx
.done:
    pop r15
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_clear

;; ============================================================================
;; list_grow_items(rdi = PyListObject*, rsi = new_cap) -> rax = new ob_item
;; Fails: 0, the list as it was
;; Allocates fresh item buffer if allocated == 0 (static list_empty_items),
;; otherwise reallocates ob_item. Floors new_cap at 8. Caller holds OBJ_LOCK.
;; ============================================================================
global list_grow_items
DEF_FUNC list_grow_items
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    cmp r12, 8
    jae .lgi_cap_ok
    mov r12d, 8
.lgi_cap_ok:
    mov rdi, r12
    call mem_fits_values
    ERR_NULL .lgi_out
    cmp qword [rbx + PyListObject.allocated], 0
    je .lgi_fresh
    mov [rbx + PyListObject.allocated], r12
    mov rdi, [rbx + PyListObject.ob_item]
    mov rsi, r12
    shl rsi, 3
    call ap_realloc
    mov [rbx + PyListObject.ob_item], rax
    pop r12
    pop rbx
    leave
    ret
.lgi_fresh:
    mov [rbx + PyListObject.allocated], r12
    mov rdi, r12
    shl rdi, 3
    call ap_malloc
    mov [rbx + PyListObject.ob_item], rax
.lgi_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC list_grow_items

section .rodata
las_msg_size: db "attempt to assign sequence of size ", 0
las_msg_to:   db " to extended slice of size ", 0

section .bss
alignb 8
global list_empty_items
list_empty_items: resq 1
