; set.asm - Set type implementation
; Hash table with open-addressing and linear probing (no values, keys only)

%include "macros.inc"
%include "object.inc"

extern exc_MemoryError_type
extern mem_has
extern set_exception
extern get_iterator_opt
extern list_type
extern tuple_type
extern ap_malloc
extern gc_alloc
extern gc_track
extern gc_dealloc
extern ap_free
extern obj_hash
extern obj_decref
extern obj_incref
extern str_type
extern str_char_table
extern obj_richcompare_bool
extern ap_memcpy
extern ap_memset
extern type_type
extern range_obj_type

; Set entry layout constants
SET_ENTRY_HASH    equ 0
SET_ENTRY_KEY     equ 8

; Initial capacity (must be power of 2)
SET_INIT_CAP equ 8

;; The capacity of the shared empty table below.  One slot, so the mask is
;; zero and a probe lands on that slot, finds it EMPTY and stops -- which is
;; the right answer for every lookup in an empty set.
SET_EMPTY_CAP equ 1

; SET_HASH_VALUE key, out -- the hash of a key Value, with the int case inline.
;
; Fast-paths small-int immediates inline without calling obj_hash: |n| < 2^50
; is below PYHASH_MODULUS, so an int immediate hashes to itself except -1
; (mapped to -2 because -1 is reserved for error).  Nothing in set
; can observe that fixup today -- every insert and every probe hashes through
; here, and set_resize reuses the stored hash -- but it is what keeps this and
; obj_hash from ever disagreeing about the same key, which is the invariant
; the entries rely on.
;
; This is set's parallel of dict_lookup's cached string hash: n-queens hashes
; nothing but ints, and the call was most of what `c in cols` cost.
%macro SET_HASH_VALUE 3         ; %1 = key Value (preserved), %2 = the hash out,
                                ; %3 = where an unhashable key goes
    V_IS_INT %1, %2
    jb %%slow
    mov %2, %1
    V_TO_I64 %2
    cmp %2, -1
    jne %%done
    mov %2, -2
    jmp %%done
%%slow:
    mov rdi, %1
    call obj_hash
    ERR_M1 %3
    mov %2, rax
%%done:
%endmacro

; Tombstone marker for deleted entries (must not collide with any tag)

;; ============================================================================
;; set_new() -> PySetObject* 
;; Allocate a new empty set with initial capacity 8
;; ============================================================================
DEF_FUNC_BARE set_new
    lea rdi, [rel set_type]
    jmp set_new_of_type
END_FUNC set_new

;; ============================================================================
;; set_new_of_type(rdi = set_type or frozenset_type) -> PySetObject*
;;
;; set and frozenset share the same layout and differ only in ob_type, so
;; binary operators pass the left operand's type and return the matching kind
;; (e.g. frozenset | frozenset -> frozenset).
;; ============================================================================
DEF_FUNC set_new_of_type
    push rbx
    push r12
    mov r12, rdi                ; the type to build

    ; Allocate set header (GC-tracked, reuses PyDictObject layout)
    mov edi, PySetObject_size
    mov rsi, r12
    call gc_alloc
    mov rbx, rax                ; rbx = set (ob_ref_local=1, ob_type set)

    mov qword [rbx + PySetObject.ob_size], 0
    mov qword [rbx + PySetObject.dk_version], 0
    mov qword [rbx + PySetObject.dk_tombstones], 0
    mov qword [rbx + PySetObject.set_finger], 0
    mov qword [rbx + PySetObject.set_hash], -1      ; no hash has been asked for yet

    ; Point at the shared empty table so empty sets and pre-reserved set
    ; literals pay zero initial table allocation (same pattern as
    ; dict_empty_entries in dict_new).
    mov qword [rbx + PySetObject.capacity], SET_EMPTY_CAP
    lea rax, [rel set_empty_entries]
    mov [rbx + PySetObject.entries], rax

    mov rdi, rbx
    call gc_track

    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_new_of_type

section .rodata
;; ============================================================================
;; The table every empty set points at.
;;
;; Avoids an initial ap_malloc/ap_memset for every empty set, binary-operator
;; temporary, and set literal that set_reserve immediately sizes to fit.
;;
;; The capacity is ONE, and that is what makes it safe rather than a special
;; case.  A read needs no arm: set_find_slot masks the hash to the single
;; slot, finds a NULL key with a zero hash -- an EMPTY, not a tombstone --
;; and answers miss, which is the right answer for every lookup in an empty
;; set.  A write cannot reach it either, because set_add's room test is
;; `(fill + 1) * 5 >= capacity * 3` and 3 is not more than 5, so the very
;; first insert resizes to a real table before it stores anything.
;;
;; It lives in .rodata, so "no write path can reach it" is enforced by the
;; page tables rather than by argument.  dict_empty_entries is the same
;; trick and the same reasoning.
;; ============================================================================
align 16
global set_empty_entries
set_empty_entries:
    times SET_ENTRY_SIZE / 8 dq 0

section .text

;; ============================================================================
;; set_result_type(rdi = a set or frozenset) -> rax = the type a derived set
;; should be built with: set_type or frozenset_type.
;;
;; CPython's rule for the operators and for copy(): the result takes the LEFT
;; operand's kind, and a subclass of either yields the plain base rather than
;; the subclass -- frozenset({1}).copy() is a frozenset, and F({1}).copy() for
;; a frozenset subclass F is a frozenset too.
;; ============================================================================
DEF_FUNC_BARE set_result_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, frozenset_type
    je .srt_frozen
    IS_TYPE rax, set_type
    je .srt_plain
    ; A subclass: which base does it descend from?  frozenset_type carries
    ; TYPE_FLAG_SET_SUBCLASS itself, so the flag cannot answer this; the MRO
    ; can.
    push rdi
    mov rdi, rax
    lea rsi, [rel frozenset_type]
    extern type_is_subtype
    call type_is_subtype
    pop rdi
    test eax, eax
    jnz .srt_frozen
.srt_plain:
    lea rax, [rel set_type]
    ret
.srt_frozen:
    lea rax, [rel frozenset_type]
    ret
END_FUNC set_result_type

;; ============================================================================
;; set_coerce_operand(rdi = the other operand, a Value)
;;   -> rax = an OWNED set-like pointer, or 0 with the exception pending
;;
;; set.union, .intersection, .difference and .symmetric_difference take any
;; iterable, where the operators take only a set.  All four read the argument
;; as a PyDictObject regardless, so `{1,2}.difference([1])` walked a list's
;; header as a hash table, found nothing occupied, and answered {1,2} -- a
;; silently wrong answer rather than a crash.  A set argument is handed back
;; INCREF'd so the caller can release its operand unconditionally.
;; Fails: 0
;; ============================================================================
SCO_ARG   equ 8         ; a one-Value args array for set_type_call
SCO_FRAME equ 16            ; + 0 pushes = 16, 16-aligned

DEF_FUNC set_coerce_operand, SCO_FRAME
    V_TEST_PTR rdi, rax
    ja .sco_build
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_SET_TYPE rax, rcx, .sco_build
    mov rax, rdi
    INCREF rax
    leave
    ret

.sco_build:
    mov [rbp - SCO_ARG], rdi
    lea rsi, [rbp - SCO_ARG]
    lea rdi, [rel set_type]
    mov edx, 1
    call set_type_call          ; err: its 0 is this function's own answer
    leave
    ret
END_FUNC set_coerce_operand

;; ============================================================================
;; frozenset_hash(rdi = self) -> rax = the hash
;;
;; frozenset_type.tp_hash was 0, so a frozenset could not be a dict key or a
;; set member -- the very things it exists for.  This is CPython's own
;; frozenset_hash, over the per-entry hashes the table already stores: XOR
;; makes it order-insensitive, which is what set equality requires of it.
;; ============================================================================
global frozenset_hash
DEF_FUNC frozenset_hash
    push rbx
    push r12
    push r13

    mov rbx, rdi

    ; Cached?  A frozenset's elements cannot change once it exists, so the
    ; fold below has exactly one answer and it is worth keeping: this used
    ; to walk the whole table on EVERY call, and the table is four to six
    ; times the element count, so `hash(f)` in a loop over a hundred-element
    ; frozenset read five hundred slots each time round.  Every use of a
    ; frozenset as a dict key or a set member goes through here.
    mov rax, [rbx + PySetObject.set_hash]
    cmp rax, -1
    jne .fsh_ret

    mov r12, [rbx + PySetObject.entries]
    mov r13, [rbx + PySetObject.capacity]
    xor r8d, r8d                ; the accumulator; nothing here calls out
    xor ecx, ecx

.fsh_loop:
    cmp rcx, r13
    jge .fsh_length
    imul rax, rcx, SET_ENTRY_SIZE
    add rax, r12
    cmp qword [rax + SET_ENTRY_KEY], 0      ; occupied?
    je .fsh_next

    ; h ^= ((h ^ 89869747) ^ (h << 16)) * 3644798167
    mov rdx, [rax + SET_ENTRY_HASH]
    mov rsi, rdx
    mov edi, 89869747
    xor rsi, rdi
    mov rdi, rdx
    shl rdi, 16
    xor rsi, rdi
    mov rdi, 3644798167
    imul rsi, rdi
    xor r8, rsi

.fsh_next:
    inc rcx
    jmp .fsh_loop

.fsh_length:
    ; Fold the size in, apply CPython's bit-mixing shifts, then scramble once more
    ; so hash(frozenset) matches collections.abc.Set._hash.
    mov rax, [rbx + PySetObject.ob_size]
    inc rax
    mov edi, 1927868237
    imul rax, rdi
    xor r8, rax

    mov rax, r8
    mov rdx, r8
    shr rax, 11
    shr rdx, 25
    xor r8, rax
    xor r8, rdx

    mov rax, r8
    mov edi, 69069
    imul rax, rdi
    mov edi, 907133923
    add rax, rdi

    cmp rax, -1                 ; -1 is the error sentinel everywhere else,
    jne .fsh_store              ; and the not-yet-computed one here
    mov eax, 590923713

.fsh_store:
    mov [rbx + PySetObject.set_hash], rax

.fsh_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC frozenset_hash

;; ============================================================================
;; set_keys_equal(rdi = a Value, rsi = b Value) -> eax = 1 if equal, 0 if not
;; Fails: -1
;;
;; Was an identity check plus a string compare, and nothing else: no
;; cross-type numeric equality, so 1.0 in {1} was False where the same
;; lookup in a dict succeeded, and no __eq__, so a user class could never
;; find its own key.  Set membership is PyObject_RichCompareBool, the same
;; as everywhere else.
;;
;; It took a (payload, tag) pair and packed both back, which was the only
;; reason set_find_slot unpacked them -- the entries hold Values and so does
;; the probe key.  Now it is only reached when the two Values DIFFER, which
;; rules out every int and every identity hit before the call is made.
;; ============================================================================
DEF_FUNC_LOCAL set_keys_equal
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 checked below
    cmp eax, -1
    je .ske_error
    leave
    ret

.ske_error:
    mov rax, -1                 ; with the exception pending
    leave
    ret
END_FUNC set_keys_equal

;; ============================================================================
;; set_find_slot(rdi = the set, rsi = the key Value, rdx = its hash)
;;   -> rax = entry ptr, rdx = 1 if the key is there, 0 if the slot is free
;; Fails: 0
;;
;; Internal helper used by set_add, set_contains and set_remove.  It fails
;; when a key's __eq__ raises, and holds nothing when it does.
;;
;; A slot freed by set_remove holds a TOMBSTONE: key 0, hash -1.  The probe
;; cannot stop there -- the key it is looking for may sit further along the
;; run that the tombstone is part of -- but the slot is reusable, and this
;; remembers the first one and hands it back if the probe reaches a slot that
;; was never used at all.
;;
;; Skipping tombstones without remembering them meant every insert consumed a
;; fresh EMPTY slot, so a set that is added to and removed from in equal
;; measure only ever filled up.  With few distinct keys -- which all land in
;; one narrow band of slots -- the dead entries piled into a single
;; linear-probe run and every later add walked the whole of it: n-queens with
;; three such sets ran 500x slower than CPython and grew the tables without
;; bound.  dict never had this; its probe has always remembered the first
;; reusable slot (dl_probe's DL_FREE).
;; ============================================================================
SFS_FREE    equ 8               ; first tombstone seen on this probe, or 0
SFS_VER     equ 16              ; dk_version saved across __eq__ unlock
SFS_KEY     equ 24              ; pinned stored key Value across __eq__
SFS_FRAME   equ 24              ; 24 + 5 pushes keeps rsp 16-aligned
DEF_FUNC_LOCAL set_find_slot
    sub rsp, SFS_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi                ; set
    mov r12, rsi                ; the key, a Value
    mov r13, rdx                ; hash

    ; Leaf lock acquired here; returned HELD on non-NULL, UNLOCKED on NULL (error).
    OBJ_LOCK rbx

.sfs_restart:
    mov qword [rbp - SFS_FREE], 0   ; no reusable slot seen yet

    ; Keep everything the probe loop needs in registers (entry array, mask, key,
    ; and hash) and load each slot's key once per probe.
    mov r14, [rbx + PySetObject.entries]
    mov r15, [rbx + PySetObject.capacity]
    dec r15                     ; mask

    ; i = (i * 5 + 1 + perturb) & mask, perturb >>= 5 -- dict's recurrence.
    ;
    ; Pure linear probing clusters badly when keys collide (an int hashes to
    ; itself, so multiples of table capacity all map to slot 0 and form a long
    ; contiguous run).
    ;
    ; CPython's set does not use its dict's recurrence either.  It walks
    ; LINEAR_PROBES (9) consecutive entries before each jump, on the argument
    ; in setobject.c's header: a set entry is a contiguous sixteen bytes, so
    ; ten of them are two and a half cache lines and one predictable stride,
    ; where a dict's compact layout would chase ten scattered entries.  That
    ; argument assumes the keys are SCATTERED to begin with.  Ours are not:
    ; an int hash is the identity, so a set of small ints -- which is most
    ; sets, and is exactly what n-queens' three diagonal sets hold -- packs
    ; into one dense band at the bottom of the table.  A linear run walks
    ; that band; a jump leaves it at once.
    ;
    ; The run length was swept over the whole set harness and the macro
    ; suite.  m_nqueens, which is 23% set code and was the largest single
    ; loss in the suite, reads 351ms at a run of 0, 380 at 1, 417 at 2, 443
    ; at 3, 486 at 5 and 532 at CPython's 9 -- monotone, with no interior
    ; optimum to look for.  The set harness agrees or is indifferent on every
    ; case and prefers 0 sharply where collisions are the measurement:
    ; st_in_collide 1.57x at 9 against 4.33x at 0.
    ;
    ; r8 = perturb.  It is the only extra state, and the recurrence is
    ; full-period without it -- 5i+1 over a power of two reaches every slot --
    ; which is what makes a miss terminate once the load factor guarantees an
    ; empty one.
    mov r8, r13                 ; perturb = hash
    mov rcx, r13
    and rcx, r15                ; i = hash & mask

.find_loop:
    ; entry = entries + slot * SET_ENTRY_SIZE.  SET_ENTRY_SIZE is 16, which no
    ; index scale reaches, but two lea do -- and without imul's latency in the
    ; middle of the recurrence.
    lea rdx, [rcx + rcx]
    lea rax, [r14 + rdx*8]

    mov rdi, [rax + SET_ENTRY_KEY]
    test rdi, rdi
    jz .find_vacant

    ; Hash match?
    cmp r13, [rax + SET_ENTRY_HASH]
    jne .find_next

    ; Both stored and probe keys are Values, so bit-equality answers for every
    ; small int, interned str, and identity hit in one `cmp` without calling
    ; set_keys_equal / obj_richcompare_bool.
    cmp rdi, r12
    je .found_existing

    ; Different Values still need the real question asked: 1.0 == 1, and a
    ; user class decides for itself.  Release OBJ_LOCK across __eq__, pinning
    ; the stored key so another thread or __eq__ cannot free it.
    mov rdx, [rbx + PySetObject.dk_version]
    mov [rbp - SFS_VER], rdx
    mov [rbp - SFS_KEY], rdi
    INCREF_V rdi, rdx
    push rcx                    ; save slot
    push rax                    ; save entry ptr
    push r8                     ; perturb; caller-saved, and the walk needs it
    push r8                     ; pad, so the call stays 16-aligned
    OBJ_UNLOCK rbx
    mov rsi, r12                ; b = the lookup key
    call set_keys_equal         ; err: checked below after dropping pinned key
    push rax                    ; save equality result (-1/0/1)
    push rax                    ; alignment pad
    mov rdi, [rbp - SFS_KEY]
    DECREF_V rdi, rcx
    pop rax                     ; pad
    pop rax                     ; equality result
    cmp eax, -1
    je .sfs_raised              ; already UNLOCKED
    mov edi, eax                ; save equality result (survives pops)
    pop r8                      ; pad
    pop r8
    pop rax                     ; entry ptr
    pop rcx                     ; slot

    OBJ_LOCK rbx
    mov rdx, [rbp - SFS_VER]
    cmp rdx, [rbx + PySetObject.dk_version]
    jne .sfs_restart
    cmp r14, [rbx + PySetObject.entries]
    jne .sfs_restart
    test edi, edi
    jnz .found_existing
    jmp .find_next

.find_vacant:
    ; A zero key is a tombstone when the hash says so, and a never-used slot
    ; otherwise.  Remember the FIRST tombstone and keep probing: stopping
    ; here would insert a duplicate of a key that is still live further along
    ; the run.
    cmp qword [rax + SET_ENTRY_HASH], ENTRY_TOMBSTONE_HASH
    jne .found_empty
    cmp qword [rbp - SFS_FREE], 0
    jne .find_next
    mov [rbp - SFS_FREE], rax

.find_next:
    shr r8, PERTURB_SHIFT
    lea rcx, [rcx + rcx*4]      ; i * 5
    add rcx, r8
    inc rcx
    and rcx, r15
    jmp .find_loop

.found_empty:
    ; A never-used slot ends the probe: the key is not in the table.  If a
    ; tombstone was passed on the way, hand that one back instead, so the
    ; insert reuses a dead slot rather than consuming a live one.
    mov rdx, [rbp - SFS_FREE]
    test rdx, rdx
    cmovnz rax, rdx
    xor edx, edx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sfs_raised:
    ; A key's __eq__ raised.  The four words saved around the call are still
    ; on the stack; nothing here is owned.
    add rsp, 32
    RET_NULL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.found_existing:
    ; rax = entry ptr, rdx = 1 (existing)
    mov edx, 1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_find_slot

;; ============================================================================
;; set_resize_to(rdi = set, rsi = the new capacity) -> eax = 1, or 0 with the
;;   set as it was when there is no memory for more
;; Rebuild the table at the capacity asked for, rehashing nothing: every
;; entry carries the hash it was stored with.
;; ============================================================================
SRT_FRAME equ 8             ; + 5 pushes = 48, 16-aligned
DEF_FUNC_LOCAL set_resize_to, SRT_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi                ; set
    mov r14, rsi                ; the capacity asked for
    imul rdi, rsi, SET_ENTRY_SIZE
    call mem_has
    test eax, eax
    jz .out

    ; Save old entries and capacity
    mov r12, [rbx + PySetObject.entries]    ; old entries
    mov r13, [rbx + PySetObject.capacity]   ; old capacity

    mov [rbx + PySetObject.capacity], r14
    mov qword [rbx + PySetObject.dk_tombstones], 0  ; rehash clears tombstones
    mov qword [rbx + PySetObject.set_finger], 0     ; and the table it indexed is gone

    ; Allocate new entries array
    imul rdi, r14, SET_ENTRY_SIZE
    call ap_malloc
    mov r15, rax                ; r15 = new entries

    ; Zero new entries
    mov rdi, r15
    xor esi, esi
    imul rdx, r14, SET_ENTRY_SIZE
    call ap_memset

    ; Store new entries pointer
    mov [rbx + PySetObject.entries], r15

    ; Rehash: walk old entries by pointer and re-insert live entries via
    ; CPython's set_insert_clean (no tombstones or duplicates in new table).
    mov rdi, [rbx + PySetObject.ob_size]    ; live entries remaining
    test rdi, rdi
    jz .rehash_done
    mov r9, r12                             ; old entry ptr
    mov r10, r13
    shl r10, 4                              ; old_cap * SET_ENTRY_SIZE
    add r10, r12                            ; old end ptr
    mov rdx, r14
    dec rdx                                 ; new mask

.rehash_loop:
    cmp r9, r10
    jae .rehash_done
    mov rsi, [r9 + SET_ENTRY_KEY]
    test rsi, rsi
    jz .rehash_next
    mov r11, [r9 + SET_ENTRY_HASH]          ; hash
    mov r8, r11                             ; perturb = hash
    mov rcx, r11
    and rcx, rdx                            ; i = hash & new mask

.rehash_probe:
    mov rax, rcx
    shl rax, 4
    add rax, r15                            ; new entry ptr
    cmp qword [rax + SET_ENTRY_KEY], 0      ; occupied?
    je .rehash_insert

    shr r8, PERTURB_SHIFT
    lea rcx, [rcx + rcx*4 + 1]
    add rcx, r8
    and rcx, rdx
    jmp .rehash_probe

.rehash_insert:
    mov [rax + SET_ENTRY_HASH], r11
    mov [rax + SET_ENTRY_KEY], rsi
    dec rdi
    jz .rehash_done

.rehash_next:
    add r9, SET_ENTRY_SIZE
    jmp .rehash_loop

.rehash_done:
    ; Free the previous entries array -- unless it is the shared empty table, which
    ; lives in .rodata and belongs to no set.
    CMP_SYM r12, set_empty_entries
    je .rehash_freed
    mov rdi, r12
    call ap_free
.rehash_freed:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_resize_to

;; ============================================================================
;; set_resize(rdi = set) -> eax = 1, or 0 as set_resize_to
;;
;; Rebuild at the size the LIVE count asks for: CPython's
;; `used > 50000 ? used*2 : used*4`, rounded up to the next power of two.
;;
;; Sizing from the live count (rather than doubling the current capacity)
;; handles both growth and churn: a genuinely full table grows, while a
;; tombstone-heavy table (add/discard churn with flat ob_size, e.g. n-queens)
;; reclaims tombstones without unbounded growth.
;; ============================================================================
DEF_FUNC_BARE_LOCAL set_resize
    mov rsi, [rdi + PySetObject.ob_size]
    mov rax, rsi
    add rsi, rsi                ; used * 2
    cmp rax, 50000
    ja .srz_round
    add rsi, rsi                ; used * 4, below CPython's cutover
.srz_round:
    ; The smallest power of two STRICTLY greater than that, so a set is at
    ; most a quarter full the moment it has been rebuilt.
    mov eax, SET_INIT_CAP
.srz_grow:
    cmp rax, rsi
    ja .srz_go
    add rax, rax
    jmp .srz_grow
.srz_go:
    mov rsi, rax
    jmp set_resize_to
END_FUNC set_resize

;; ============================================================================
;; set_reserve(rdi = set, rsi = how many more elements are coming) -> void
;;
;; Grow ONCE, so that a bulk build of a known size does not rebuild the table
;; on the way.  Every bulk path started at eight slots and rehashed at 7, 14,
;; 28, 56...: BUILD_SET (which is handed the element count), both
;; constructors, update, copy and all four binary operators.  dict_reserve
;; does the same job for dicts and for the same reason.
;;
;; The table holds ob_size + tombstones below three fifths of capacity, so
;; the room needed is that many slots rounded up to a power of two -- the
;; same test set_add applies, negated.  A set that already has the room is
;; left alone.
;; ============================================================================
global set_reserve
DEF_FUNC set_reserve, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    mov rax, [rbx + PySetObject.ob_size]
    add rax, [rbx + PySetObject.dk_tombstones]
    add rax, rsi
    lea rax, [rax + rax*4]      ; what the table will hold, times five
    mov rcx, [rbx + PySetObject.capacity]
    mov rdx, rcx
    lea rdx, [rdx + rdx*2]      ; capacity * 3
    cmp rax, rdx
    jl .srv_done                ; the room is already there
    cmp rcx, SET_INIT_CAP
    jae .srv_grow
    mov ecx, SET_INIT_CAP
.srv_grow:
    mov rdx, rcx
    lea rdx, [rdx + rdx*2]
    cmp rax, rdx
    jl .srv_resize
    add rcx, rcx
    jmp .srv_grow
.srv_resize:
    mov rdi, rbx
    mov rsi, rcx
    call set_resize_to
.srv_done:
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
END_FUNC set_reserve

;; ============================================================================
;; set_clone_into(rdi = a fresh empty set, rsi = the source set) -> rax = 0
;; Fails: -1
;;
;; Copy the source's table wholesale instead of re-inserting its elements.
;; The destination takes the source's CAPACITY, so the entry array transfers
;; verbatim -- tombstones included, because in a flat table an entry's slot IS
;; its probe position and a tombstone is what keeps a chain alive.  Not one
;; key is hashed and not one slot is probed.
;;
;; Used by copy() and the self-half of `a | b` to avoid per-element
;; hashing, probing, and resizing (same approach as dict_copy_shallow).
;;
;; The caller owns the destination's type; this touches only the table.
;; ============================================================================
global set_clone_into
DEF_FUNC set_clone_into, 16             ; + 4 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                ; dst
    mov r12, rsi                ; src
    OBJ_LOCK2 rbx, r12

    cmp qword [r12 + PySetObject.ob_size], 0
    je .sci_done                ; nothing to carry; the default table is right

    mov rdi, [r12 + PySetObject.capacity]
    shl rdi, 4                  ; * SET_ENTRY_SIZE
    call mem_has
    test eax, eax
    jz .sci_no_memory

    ; Free the destination's current table and allocate directly; the memcpy
    ; below overwrites every byte so zeroing and re-probing are unnecessary.
    lea rax, [rel set_empty_entries]
    mov rdi, [rbx + PySetObject.entries]
    cmp rdi, rax
    je .sci_alloc               ; the shared table is not ours to free
    call ap_free
.sci_alloc:
    mov r13, [r12 + PySetObject.capacity]
    mov rdi, r13
    shl rdi, 4                  ; * SET_ENTRY_SIZE
    call ap_malloc
    mov [rbx + PySetObject.entries], rax
    mov [rbx + PySetObject.capacity], r13
    mov qword [rbx + PySetObject.set_finger], 0
    mov qword [rbx + PySetObject.set_hash], -1

    mov rdi, rax
    mov rsi, [r12 + PySetObject.entries]
    mov rdx, r13
    shl rdx, 4
    call ap_memcpy

    mov rax, [r12 + PySetObject.ob_size]
    mov [rbx + PySetObject.ob_size], rax
    mov rax, [r12 + PySetObject.dk_tombstones]
    mov [rbx + PySetObject.dk_tombstones], rax
    inc qword [rbx + PySetObject.dk_version]

    ; One reference for each key the copy now holds.  A tombstone carries a
    ; zero key and owns nothing.  ob_size is exactly how many live keys are
    ; in there and nothing here can call out, so the count is the bound: the
    ; empty tail of the table is never touched.
    mov r13, [rbx + PySetObject.entries]
    mov r14, [rbx + PySetObject.ob_size]
.sci_loop:
    test r14, r14
    jz .sci_done
    mov rax, [r13 + SET_ENTRY_KEY]
    add r13, SET_ENTRY_SIZE
    test rax, rax
    jz .sci_loop
    dec r14
    INCREF_V rax, rcx
    jmp .sci_loop

.sci_done:
    OBJ_UNLOCK2 rbx, r12
    xor eax, eax
.sci_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sci_no_memory:
    OBJ_UNLOCK2 rbx, r12
    SET_EXC exc_MemoryError_type, ""
    mov rax, -1
    jmp .sci_out
END_FUNC set_clone_into

;; ============================================================================
;; set_add(rdi=set, rsi=key Value) -> rax = 0
;; ABI: leaf
;; Fails: -1
;; Add key to set (borrows key; INCREFs on insert).  Fails (-1) when key
;; cannot be hashed or __eq__ raises.
;; ============================================================================
DEF_FUNC_BARE set_add
    xor edx, edx
    jmp set_add_fast_st
END_FUNC set_add

;; ============================================================================
;; set_add_steal(rdi=set, rsi=owned key Value) -> rax = 0
;; ABI: leaf
;; Fails: -1
;; Add key to set, stealing caller's reference on success (0).  If the key is
;; already present, releases the duplicate stolen key after OBJ_UNLOCK.  On
;; error (-1), caller retains ownership of key.
;; ============================================================================
DEF_FUNC_BARE set_add_steal
    mov edx, 1
    jmp set_add_fast_st
END_FUNC set_add_steal

;; ============================================================================
;; set_add_fast_st(rdi=set, rsi=key Value, edx=steal) -> rax = 0
;; Fails: -1
;; Single-threaded leaf fast path for immediate ints and prehashed exact str
;; keys when the table has room and no tombstones.  Falls through to
;; set_add_impl on resize, tombstones, hash collisions with distinct keys,
;; stolen string duplicates, or threaded mode.
;; ============================================================================
DEF_FUNC_BARE_LOCAL set_add_fast_st
%ifndef HELGRIND
    cmp byte [rel rt_threaded], 0
    jne set_add_impl
    cmp qword [rdi + PySetObject.dk_tombstones], 0
    jne set_add_impl
    mov r10, [rdi + PySetObject.capacity]
    lea r9, [r10 + r10*2]               ; capacity * 3
    mov rax, [rdi + PySetObject.ob_size]
    inc rax
    lea rax, [rax + rax*4]              ; (ob_size + 1) * 5
    cmp rax, r9
    jge set_add_impl                    ; needs resize (also catches cap == 1)

    V_IS_INT rsi, rax
    jae .saf_int

    V_TEST_PTR rsi, rax
    ja set_add_impl
    IS_OBJ_TYPE rsi, str_type
    jne set_add_impl
    mov r8, [rsi + PyStrObject.ob_hash]
    cmp r8, -1
    je set_add_impl

    dec r10                             ; mask
    mov r9, [rdi + PySetObject.entries]
    mov r11, r8                         ; perturb
    mov rcx, r8
    and rcx, r10                        ; slot
.saf_str_probe:
    mov rax, rcx
    shl rax, 4
    add rax, r9
    cmp qword [rax + SET_ENTRY_KEY], 0
    je .saf_str_ins
    cmp [rax + SET_ENTRY_HASH], r8
    je .saf_str_hit
    shr r11, PERTURB_SHIFT
    lea rcx, [rcx + rcx*4 + 1]
    add rcx, r11
    and rcx, r10
    jmp .saf_str_probe
.saf_str_hit:
    cmp [rax + SET_ENTRY_KEY], rsi
    jne set_add_impl
    test edx, edx
    jnz set_add_impl                    ; stolen duplicate str -> DECREF on slow path
    xor eax, eax
    ret
.saf_str_ins:
    mov [rax + SET_ENTRY_HASH], r8
    mov [rax + SET_ENTRY_KEY], rsi
    test edx, edx
    jnz .saf_str_owned
    INCREF_OBJ rsi, rcx
.saf_str_owned:
    inc qword [rdi + PySetObject.ob_size]
    inc qword [rdi + PySetObject.dk_version]
    xor eax, eax
    ret

.saf_int:
    mov r8, rsi
    V_TO_I64 r8
    cmp r8, -1
    jne .saf_int_h
    mov r8, -2
.saf_int_h:
    dec r10                             ; mask
    mov r9, [rdi + PySetObject.entries]
    mov r11, r8                         ; perturb
    mov rcx, r8
    and rcx, r10                        ; slot
.saf_int_probe:
    mov rax, rcx
    shl rax, 4
    add rax, r9
    cmp qword [rax + SET_ENTRY_KEY], 0
    je .saf_int_ins
    cmp [rax + SET_ENTRY_HASH], r8
    je .saf_int_hit
    shr r11, PERTURB_SHIFT
    lea rcx, [rcx + rcx*4 + 1]
    add rcx, r11
    and rcx, r10
    jmp .saf_int_probe
.saf_int_hit:
    cmp [rax + SET_ENTRY_KEY], rsi
    jne set_add_impl
    xor eax, eax
    ret
.saf_int_ins:
    mov [rax + SET_ENTRY_HASH], r8
    mov [rax + SET_ENTRY_KEY], rsi
    inc qword [rdi + PySetObject.ob_size]
    inc qword [rdi + PySetObject.dk_version]
    xor eax, eax
    ret
%else
    jmp set_add_impl
%endif
END_FUNC set_add_fast_st

;; ============================================================================
;; set_add_prehashed(rdi=set, rsi=key Value, rdx=hash) -> rax = 0
;; Fails: -1
;; Insert a key whose hash is already known (e.g. from dict entries) without
;; invoking __hash__ again.
;; ============================================================================
global set_add_prehashed
DEF_FUNC_BARE set_add_prehashed
%ifndef HELGRIND
    cmp byte [rel rt_threaded], 0
    jne .sap_slow
    cmp qword [rdi + PySetObject.dk_tombstones], 0
    jne .sap_slow
    mov r10, [rdi + PySetObject.capacity]
    lea r9, [r10 + r10*2]               ; capacity * 3
    mov rax, [rdi + PySetObject.ob_size]
    inc rax
    lea rax, [rax + rax*4]              ; (ob_size + 1) * 5
    cmp rax, r9
    jge .sap_slow
    dec r10                             ; mask
    mov r9, [rdi + PySetObject.entries]
    mov r11, rdx                        ; perturb
    mov rcx, rdx
    and rcx, r10                        ; slot
.sap_probe:
    mov rax, rcx
    shl rax, 4
    add rax, r9
    cmp qword [rax + SET_ENTRY_KEY], 0
    je .sap_ins
    cmp [rax + SET_ENTRY_HASH], rdx
    je .sap_hit
    shr r11, PERTURB_SHIFT
    lea rcx, [rcx + rcx*4 + 1]
    add rcx, r11
    and rcx, r10
    jmp .sap_probe
.sap_hit:
    cmp [rax + SET_ENTRY_KEY], rsi
    jne .sap_slow
    xor eax, eax
    ret
.sap_ins:
    mov [rax + SET_ENTRY_HASH], rdx
    mov [rax + SET_ENTRY_KEY], rsi
    INCREF_V rsi, rcx
    inc qword [rdi + PySetObject.ob_size]
    inc qword [rdi + PySetObject.dk_version]
    xor eax, eax
    ret
.sap_slow:
%endif
    xor ecx, ecx                ; steal = 0
    jmp set_add_core
END_FUNC set_add_prehashed

;; set_update_from_set(rdi = destination set, rsi = source set) -> rax = 0
;; Fails: -1
;; Reuse each entry's hash. Pin the key before releasing the source lock
;; because probing the destination can call Python and mutate either set.
DEF_FUNC_BARE set_update_from_set
    mov edx, 1
    jmp set_apply_set
END_FUNC set_update_from_set

;; set_toggle_from_set(rdi = fresh destination, rsi = distinct source) -> rax = 0
;; Fails: -1
DEF_FUNC_BARE set_toggle_from_set
    mov edx, 1 | SAD_TOGGLE
    jmp set_apply_set
END_FUNC set_toggle_from_set

;; set_apply_set(rdi = destination set, rsi = source set, edx = insertion flags) -> 0
;; Fails: -1
SAS_FLAGS equ 8
DEF_FUNC_LOCAL set_apply_set, 8      ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15
    cmp rdi, rsi
    je .done
    mov [rbp - SAS_FLAGS], edx
    mov rbx, rdi
    mov r12, rsi
    cmp byte [rel rt_threaded], 0
    jne .reserve
    cmp qword [rbx + PySetObject.ob_size], 0
    jne .reserve
    call set_clone_into         ; err: -1 is this one's too
    jmp .out

.reserve:
    test byte [rbp - SAS_FLAGS], SAD_TOGGLE
    jnz .walk
    mov rsi, [r12 + PySetObject.ob_size]
    call set_reserve
.walk:
    mov r14, [r12 + PySetObject.ob_size]
    xor r13d, r13d
    ; Reserve already covered the full source for a plain union. While the
    ; first slot can settle each immediate key, no comparison callback can
    ; change either table and no per-key capacity check is needed.
    test byte [rbp - SAS_FLAGS], SAD_TOGGLE
    jnz .loop
    cmp byte [rel rt_threaded], 0
    jne .loop
    mov rax, [rbx + PySetObject.ob_size]
    add rax, r14
    cmp rax, [rbx + PySetObject.capacity]
    jae .loop                   ; there was no memory for that: add says so
    mov r8, [rbx + PySetObject.entries]
    mov r9, [rbx + PySetObject.capacity]
    dec r9
    mov r10, [r12 + PySetObject.entries]
    xor r11d, r11d
.prefix:
    test r14, r14
    jz .prefix_done
    mov r15, [r10 + SET_ENTRY_KEY]
    test r15, r15
    jz .prefix_next
    V_IS_INT r15, rax
    jb .prefix_done
    mov rdx, [r10 + SET_ENTRY_HASH]
    mov rax, rdx
    and rax, r9
    shl rax, 4                  ; SET_ENTRY_SIZE
    add rax, r8
    mov rcx, [rax + SET_ENTRY_KEY]
    test rcx, rcx
    jz .prefix_vacant
    cmp rcx, r15
    jne .prefix_done
    cmp rdx, [rax + SET_ENTRY_HASH]
    jne .prefix_done
    jmp .prefix_consumed
.prefix_vacant:
    cmp qword [rax + SET_ENTRY_HASH], ENTRY_TOMBSTONE_HASH
    je .prefix_done
    mov [rax + SET_ENTRY_HASH], rdx
    mov [rax + SET_ENTRY_KEY], r15
    inc r11
.prefix_consumed:
    dec r14
.prefix_next:
    inc r13
    add r10, SET_ENTRY_SIZE
    jmp .prefix
.prefix_done:
    test r11, r11
    jz .loop
    add [rbx + PySetObject.ob_size], r11
    inc qword [rbx + PySetObject.dk_version]
.loop:
    test r14, r14
    jz .done
    OBJ_LOCK r12
    cmp r13, [r12 + PySetObject.capacity]
    jae .unlock_done
    mov rax, [r12 + PySetObject.entries]
    lea rcx, [r13 + r13]
    mov r15, [rax + rcx*8 + SET_ENTRY_KEY]
    test r15, r15
    jz .unlock_next
    mov rdx, [rax + rcx*8 + SET_ENTRY_HASH]
    dec r14
    INCREF_V r15, rcx
    OBJ_UNLOCK r12
    mov rdi, rbx
    mov rsi, r15
    mov ecx, [rbp - SAS_FLAGS]   ; includes transfer of the pinned key
    call set_add_core
    ERR_M1 .failed
    jmp .next
.unlock_next:
    OBJ_UNLOCK r12
.next:
    inc r13
    jmp .loop
.unlock_done:
    OBJ_UNLOCK r12
.done:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.failed:
    DECREF_V r15, rcx
    mov rax, -1
    jmp .out
END_FUNC set_apply_set

;; ============================================================================
;; set_add_impl(rdi=set, rsi=key Value, edx=steal) -> rax = 0
;; Fails: -1
;; Shared core for set_add (0) and set_add_steal (1).
;; ============================================================================
DEF_FUNC_LOCAL set_add_impl, 8      ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx               ; steal
    SET_HASH_VALUE r12, rdx, .sai_fail      ; rdx = hash
    mov rdi, rbx
    mov rsi, r12
    mov ecx, r13d               ; steal
    pop r13
    pop r12
    pop rbx
    leave
    jmp set_add_core
.sai_fail:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_add_impl

;; ============================================================================
;; set_add_core(rdi=set, rsi=key Value, rdx=hash, ecx=steal) -> rax = 0
;; Fails: -1
;; ============================================================================
SAD_STEAL equ 8
SAD_TOGGLE equ 2
SAD_FRAME equ 16            ; + 4 pushes = 48, 16-aligned
DEF_FUNC_LOCAL set_add_core, SAD_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                ; set
    mov r12, rsi                ; the key, a Value
    mov r13, rdx                ; hash
    mov [rbp - SAD_STEAL], rcx

    ; Find slot (acquires OBJ_LOCK rbx; returns HELD on non-NULL, UNLOCKED on NULL)
    mov rdi, rbx                ; set
    mov rsi, r12                ; the key
    mov rdx, r13                ; hash
    call set_find_slot
    ERR_NULL .sad_fail
    ; rax = entry ptr, edx = 1 if existing, 0 if empty; OBJ_LOCK rbx is HELD

    test edx, edx
    jnz .sad_existing           ; key already exists

    ; Ensure room under OBJ_LOCK rbx (handles fresh shared empty table too:
    ; (0 + 0 + 1)*5 = 5 >= 1*3 = 3 always triggers resize).
    mov rcx, [rbx + PySetObject.ob_size]
    add rcx, [rbx + PySetObject.dk_tombstones]
    inc rcx
    lea rcx, [rcx + rcx*4]      ; (fill + 1) * 5
    mov rdx, [rbx + PySetObject.capacity]
    lea rdx, [rdx + rdx*2]      ; capacity * 3
    cmp rcx, rdx
    jl .sad_insert

    mov rdi, rbx
    call set_resize
    test eax, eax
    jz .sad_no_memory
    ; Fresh table has no tombstones and no duplicates; pure integer probe.
    mov r14, [rbx + PySetObject.entries]
    mov rdx, [rbx + PySetObject.capacity]
    dec rdx                     ; mask
    mov r8, r13                 ; perturb = hash
    mov rcx, r13
    and rcx, rdx                ; i = hash & mask
.sad_clean_probe:
    lea rax, [rcx + rcx]
    lea rax, [r14 + rax*8]
    cmp qword [rax + SET_ENTRY_KEY], 0
    je .sad_insert
    shr r8, PERTURB_SHIFT
    lea rcx, [rcx + rcx*4]
    add rcx, r8
    inc rcx
    and rcx, rdx
    jmp .sad_clean_probe

.sad_insert:
    ; --- Insert new entry ---
    cmp qword [rax + SET_ENTRY_HASH], ENTRY_TOMBSTONE_HASH
    jne .fresh_slot
    dec qword [rbx + PySetObject.dk_tombstones]
.fresh_slot:
    mov [rax + SET_ENTRY_HASH], r13
    test byte [rbp - SAD_STEAL], 1
    jnz .sad_key_owned
    INCREF_V r12, rcx
.sad_key_owned:
    mov [rax + SET_ENTRY_KEY], r12
    inc qword [rbx + PySetObject.ob_size]
    inc qword [rbx + PySetObject.dk_version]

    OBJ_UNLOCK rbx
.done:
    xor eax, eax
.sad_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sad_existing:
    test byte [rbp - SAD_STEAL], SAD_TOGGLE
    jnz .sad_toggle
    OBJ_UNLOCK rbx
.sad_release_pin:
    test byte [rbp - SAD_STEAL], 1
    jz .done
    DECREF_V r12, rcx           ; release stolen duplicate key outside lock
    jmp .done
.sad_toggle:
    ; An existing entry cancels the incoming key. Release both references
    ; once the tombstone is visible and the result is unlocked.
    mov r14, [rax + SET_ENTRY_KEY]
    mov qword [rax + SET_ENTRY_KEY], 0
    mov qword [rax + SET_ENTRY_HASH], ENTRY_TOMBSTONE_HASH
    dec qword [rbx + PySetObject.ob_size]
    inc qword [rbx + PySetObject.dk_tombstones]
    inc qword [rbx + PySetObject.dk_version]
    OBJ_UNLOCK rbx
    DECREF_V r14, rcx
    jmp .sad_release_pin
.sad_no_memory:
    OBJ_UNLOCK rbx
    SET_EXC exc_MemoryError_type, ""
.sad_fail:
    mov rax, -1                 ; unhashable, or __eq__ raised; nothing was stored
    jmp .sad_out
END_FUNC set_add_core

;; ============================================================================
;; set_update_from_dict(rdi=dst_set, rsi=exact dict) -> rax = 0 on ok, -1 on err
;; Fails: -1
;; Copies keys from an exact dict reusing each entry's cached me_hash so
;; __hash__ is never called a second time. Snapshots (hash, key) under the
;; dict's OBJ_LOCK first so neither lock-ordering nor __eq__ reentrancy hazards
;; can occur.
;; ============================================================================
SUD_SET   equ 8
SUD_BUF   equ 16
SUD_CNT   equ 24
SUD_ERR   equ 32
SUD_FRAME equ 48            ; + 4 pushes = 80, 16-aligned
global set_update_from_dict
DEF_FUNC set_update_from_dict, SUD_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SUD_SET], rdi
    mov rbx, rsi                ; src dict
    mov qword [rbp - SUD_BUF], 0
    mov qword [rbp - SUD_CNT], 0
    mov qword [rbp - SUD_ERR], 0

    OBJ_LOCK rbx
    mov r12, [rbx + PyDictObject.dk_nentries]
    mov r13, [rbx + PyDictObject.entries]
    test r12, r12
    jz .sud_unlock_empty
    mov rdi, r12
    shl rdi, 4                  ; nentries * 16 bytes (hash + key)
    call ap_malloc
    mov [rbp - SUD_BUF], rax
    mov r14, rax                ; write cursor
    xor ecx, ecx                ; live count
    xor r8d, r8d                ; index
.sud_snap:
    cmp r8, r12
    jge .sud_snap_done
    imul r9, r8, DICT_ENTRY_SIZE
    mov r10, [r13 + r9 + DictEntry.key]
    test r10, r10
    jz .sud_snap_next
    mov r11, [r13 + r9 + DictEntry.hash]
    INCREF_V r10, rdx
    mov [r14], r11
    mov [r14 + 8], r10
    add r14, 16
    inc rcx
.sud_snap_next:
    inc r8
    jmp .sud_snap
.sud_snap_done:
    mov [rbp - SUD_CNT], rcx
    OBJ_UNLOCK rbx

    test rcx, rcx
    jz .sud_cleanup
    mov rdi, [rbp - SUD_SET]
    mov rsi, rcx
    call set_reserve

    mov r12, [rbp - SUD_BUF]
    mov r13, [rbp - SUD_CNT]
    xor r14d, r14d
.sud_add_loop:
    cmp r14, r13
    jge .sud_cleanup
    mov rax, r14
    shl rax, 4
    mov rdi, [rbp - SUD_SET]
    mov rsi, [r12 + rax + 8]    ; key
    mov rdx, [r12 + rax]        ; cached hash
    call set_add_prehashed
    ERR_M1 .sud_add_err
    inc r14
    jmp .sud_add_loop

.sud_add_err:
    mov qword [rbp - SUD_ERR], -1
.sud_cleanup:
    mov r12, [rbp - SUD_BUF]
    test r12, r12
    jz .sud_ret
    mov r13, [rbp - SUD_CNT]
    xor r14d, r14d
.sud_decref_loop:
    cmp r14, r13
    jge .sud_free_buf
    mov rax, r14
    shl rax, 4
    mov rdi, [r12 + rax + 8]
    DECREF_V rdi, rsi
    inc r14
    jmp .sud_decref_loop
.sud_free_buf:
    mov rdi, r12
    call ap_free
.sud_ret:
    mov rax, [rbp - SUD_ERR]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sud_unlock_empty:
    OBJ_UNLOCK rbx
    xor eax, eax
    jmp .sud_ret
END_FUNC set_update_from_dict

;; ============================================================================
;; set_update_from_ascii_str(rdi = dst set, rsi = exact ASCII PyStrObject*)
;;   -> rax = 0 on ok, -1 on error (exception pending)
;; Fails: -1
;; Deduplicates ASCII bytes via a 128-bit register bitmask, reserves exact
;; unique capacity once, and inserts immortal str_char_table entries directly.
;; ============================================================================
SUAS_BUF   equ 128
SUAS_FRAME equ 136                  ; + 5 pushes = 176, 16-aligned
global set_update_from_ascii_str
DEF_FUNC set_update_from_ascii_str, SUAS_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov r12, rdi                    ; dst set
    mov rcx, [rsi + PyStrObject.ob_size]
    test rcx, rcx
    jz .suas_done
    lea rsi, [rsi + PyStrObject.data]
    lea rbx, [rbp - SUAS_BUF]
    xor r13d, r13d                  ; unique count (0..128)
    xor r14d, r14d                  ; bitmask 0..63
    xor r15d, r15d                  ; bitmask 64..127
    xor edx, edx
.suas_scan:
    movzx eax, byte [rsi + rdx]
    test al, 0x80
    jnz .suas_raw_fallback
    cmp al, 64
    jae .suas_hi
    bts r14, rax
    jc .suas_next
    mov [rbx + r13], al
    inc r13
    jmp .suas_next
.suas_hi:
    bts r15, rax
    jc .suas_next
    mov [rbx + r13], al
    inc r13
.suas_next:
    inc rdx
    cmp rdx, rcx
    jb .suas_scan

    test r13, r13
    jz .suas_done
    mov rdi, r12
    mov rsi, r13
    call set_reserve

    xor r14d, r14d
    lea r15, [rel str_char_table]
.suas_add:
    movzx eax, byte [rbx + r14]
    shl eax, 6                      ; * STR_CHAR_STRIDE (64)
    lea rsi, [r15 + rax]
    mov rdi, r12
    call set_add
    ERR_M1 .suas_err
    inc r14
    cmp r14, r13
    jb .suas_add
    jmp .suas_done

.suas_raw_fallback:
    ; Malformed UTF-8 with ob_size == ob_length (every byte is 1 cp, some >= 0x80):
    ; insert each 1-byte str via str_new so it matches str_iter_next.
    mov rbx, rsi                    ; data ptr
    mov r13, rcx                    ; byte length
    xor r14d, r14d                  ; index
.suas_raw_loop:
    lea rdi, [rbx + r14]
    mov esi, 1
    extern str_new
    call str_new
    mov r15, rax
    mov rdi, r12
    mov rsi, r15
    call set_add                    ; err: checked via ERR_M1 after obj_decref
    push rax
    sub rsp, 8
    mov rdi, r15
    call obj_decref
    add rsp, 8
    pop rax
    ERR_M1 .suas_err
    inc r14
    cmp r14, r13
    jb .suas_raw_loop

.suas_done:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.suas_err:
    mov rax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_update_from_ascii_str

;; ============================================================================
;; set_update_from_range(rdi = dst set, rsi = exact range_obj_type) -> rax
;;   0 = updated, 1 = declined (wide/non-immediate bounds), -1 = error
;; Fails: -1
;; Presizes once and inserts immediate-int range elements directly without
;; allocating a range iterator or resizing mid-flight.
;; ============================================================================
global set_update_from_range
DEF_FUNC set_update_from_range, 8   ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    cmp qword [rsi + PyRangeObject.wide], 0
    jne .sufr_decline
    V_TEST_INT_M [rsi + PyRangeObject.vstart], rcx
    jb .sufr_decline
    V_TEST_INT_M [rsi + PyRangeObject.vstop], rcx
    jb .sufr_decline

    mov rbx, rdi                    ; dst set
    mov r12, rsi                    ; range object
    mov rdi, rsi
    lea rax, [rel range_obj_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    call [rax + PySequenceMethods.sq_length]
    mov r14, rax                    ; len (fits int64; immediate bounds)
    test r14, r14
    jz .sufr_ok

    mov rdi, rbx
    mov rsi, r14
    call set_reserve

    mov r10, [r12 + PyRangeObject.vstart]   ; current encoded Value
    mov r11, [r12 + PyRangeObject.start]    ; current raw i64
    mov r15, [r12 + PyRangeObject.step]     ; stride (applies to both)
    mov r13, r14                            ; remaining count

%ifndef HELGRIND
    cmp byte [rel rt_threaded], 0
    jne .sufr_general
    cmp qword [rbx + PySetObject.ob_size], 0
    jne .sufr_general
    cmp qword [rbx + PySetObject.dk_tombstones], 0
    jne .sufr_general

    cmp r14, [rbx + PySetObject.capacity]
    jae .sufr_general                       ; no memory for that: set_add says so

    ; Fresh empty set + strictly unique immediate ints from range (step != 0).
    mov r8, [rbx + PySetObject.entries]
    mov r9, [rbx + PySetObject.capacity]
    dec r9                                  ; mask
.sufr_fast_loop:
    mov rdx, r11
    cmp rdx, -1
    jne .sufr_hash_ok
    mov rdx, -2
.sufr_hash_ok:
    mov rcx, rdx
    and rcx, r9                             ; slot
    mov rax, rcx
    shl rax, 4
    add rax, r8
    cmp qword [rax + SET_ENTRY_KEY], 0
    je .sufr_place
    mov rdi, rdx                            ; perturb
.sufr_probe:
    shr rdi, PERTURB_SHIFT
    lea rcx, [rcx + rcx*4 + 1]
    add rcx, rdi
    and rcx, r9
    mov rax, rcx
    shl rax, 4
    add rax, r8
    cmp qword [rax + SET_ENTRY_KEY], 0
    jne .sufr_probe
.sufr_place:
    mov [rax + SET_ENTRY_HASH], rdx
    mov [rax + SET_ENTRY_KEY], r10
    add r10, r15
    add r11, r15
    dec r13
    jnz .sufr_fast_loop

    add [rbx + PySetObject.ob_size], r14
    inc qword [rbx + PySetObject.dk_version]
    jmp .sufr_ok
%endif

.sufr_general:
    mov r12, r10                            ; callee-saved current Value
.sufr_gen_loop:
    mov rdi, rbx
    mov rsi, r12
    call set_add
    ERR_M1 .sufr_err
    add r12, r15
    dec r13
    jnz .sufr_gen_loop

.sufr_ok:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sufr_decline:
    mov eax, 1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sufr_err:
    mov rax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_update_from_range

;; ============================================================================
;; set_update_from_seq(rdi = dst set, rsi = exact list/tuple, edx = is_list)
;;   -> rax = 0 on ok, -1 on error (exception pending)
;; Fails: -1
;; Walks an exact list or tuple directly without allocating an iterator or
;; temporary tuple copy.
;; ============================================================================
global set_update_from_seq
DEF_FUNC set_update_from_seq, 8     ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi                    ; dst set
    mov r12, rsi                    ; seq (exact list or tuple)
    mov r15d, edx                   ; is_list

    test r15d, r15d
    jnz .sufs_list_len
    mov rsi, [r12 + PyTupleObject.ob_size]
    jmp .sufs_have_len
.sufs_list_len:
    OBJ_LOCK r12
    mov rsi, [r12 + PyListObject.ob_size]
    OBJ_UNLOCK r12
.sufs_have_len:
    test rsi, rsi
    jz .sufs_ok
    mov rdi, rbx
    call set_reserve

    ; Single-threaded immediate-int prefix: set_reserve already ensured enough
    ; capacity for the full sequence, and immediate ints cannot run user code
    ; or mutate a list.  Breaks to the general loop at the first non-int or
    ; non-identical hash collision.
    xor r14d, r14d                  ; start index for general tail
%ifndef HELGRIND
    cmp byte [rel rt_threaded], 0
    jne .sufs_general
    cmp qword [rbx + PySetObject.dk_tombstones], 0
    jne .sufs_general
    test r15d, r15d
    jnz .sufs_pfx_list
    mov r13, [r12 + PyTupleObject.ob_size]
    mov rdi, [r12 + PyTupleObject.ob_item]
    jmp .sufs_pfx_run
.sufs_pfx_list:
    mov r13, [r12 + PyListObject.ob_size]
    mov rdi, [r12 + PyListObject.ob_item]
.sufs_pfx_run:
    mov rax, [rbx + PySetObject.ob_size]
    add rax, r13
    cmp rax, [rbx + PySetObject.capacity]
    jae .sufs_general               ; no memory for that: set_add says so
    mov r8, [rbx + PySetObject.entries]
    mov r9, [rbx + PySetObject.capacity]
    dec r9                          ; mask
    xor r10d, r10d                  ; added count
.sufs_pfx_loop:
    cmp r14, r13
    jae .sufs_pfx_commit
    mov rsi, [rdi + r14 * 8]
    V_IS_INT rsi, rax
    jb .sufs_pfx_commit
    mov rdx, rsi
    V_TO_I64 rdx
    cmp rdx, -1
    jne .sufs_pfx_h
    mov rdx, -2
.sufs_pfx_h:
    mov r11, rdx                    ; perturb
    mov rcx, rdx
    and rcx, r9                     ; slot
.sufs_pfx_probe:
    mov rax, rcx
    shl rax, 4
    add rax, r8
    cmp qword [rax + SET_ENTRY_KEY], 0
    je .sufs_pfx_ins
    cmp [rax + SET_ENTRY_HASH], rdx
    je .sufs_pfx_hit
    shr r11, PERTURB_SHIFT
    lea rcx, [rcx + rcx*4 + 1]
    add rcx, r11
    and rcx, r9
    jmp .sufs_pfx_probe
.sufs_pfx_hit:
    cmp [rax + SET_ENTRY_KEY], rsi
    jne .sufs_pfx_commit
    inc r14
    jmp .sufs_pfx_loop
.sufs_pfx_ins:
    mov [rax + SET_ENTRY_HASH], rdx
    mov [rax + SET_ENTRY_KEY], rsi
    inc r10
    inc r14
    jmp .sufs_pfx_loop
.sufs_pfx_commit:
    test r10, r10
    jz .sufs_pfx_check_done
    add [rbx + PySetObject.ob_size], r10
    inc qword [rbx + PySetObject.dk_version]
.sufs_pfx_check_done:
    cmp r14, r13
    jae .sufs_ok
%endif

.sufs_general:
    test r15d, r15d
    jnz .sufs_list

    ; Exact tuple (immutable), resuming at index r14
    mov r13, [r12 + PyTupleObject.ob_size]
    mov r15, [r12 + PyTupleObject.ob_item]
.sufs_tup_loop:
    cmp r14, r13
    jae .sufs_ok
    mov rdi, rbx
    mov rsi, [r15 + r14 * 8]
    call set_add
    ERR_M1 .sufs_err
    inc r14
    jmp .sufs_tup_loop

.sufs_list:
.sufs_list_loop:
    OBJ_LOCK r12
    cmp r14, [r12 + PyListObject.ob_size]
    jge .sufs_list_unlock_ok
    mov rax, [r12 + PyListObject.ob_item]
    test rax, rax
    jz .sufs_list_unlock_ok
    mov r13, [rax + r14 * 8]
    INCREF_V r13, rcx
    OBJ_UNLOCK r12
    mov rdi, rbx
    mov rsi, r13
    call set_add_steal
    ERR_M1 .sufs_list_err
    inc r14
    jmp .sufs_list_loop

.sufs_list_unlock_ok:
    OBJ_UNLOCK r12
.sufs_ok:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sufs_list_err:
    mov rdi, r13
    DECREF_V rdi, rcx
.sufs_err:
    mov rax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_update_from_seq

;; ============================================================================
;; set_contains_prehashed(rdi = set, rsi = key Value, rdx = hash) -> eax = 0/1
;; Fails: -1
;; Like set_contains, but reuses a cached hash (e.g. from another set's entry).
;; ============================================================================
global set_contains_prehashed
DEF_FUNC_BARE set_contains_prehashed
    cmp byte [rel rt_threaded], 0
    jne set_contains_prehashed_slow
    mov rax, [rdi + PySetObject.capacity]
    dec rax
    and rax, rdx
    shl rax, 4                  ; SET_ENTRY_SIZE
    add rax, [rdi + PySetObject.entries]
    mov rcx, [rax + SET_ENTRY_KEY]
    test rcx, rcx
    jz .vacant
    cmp rcx, rsi
    jne set_contains_prehashed_slow
    cmp rdx, [rax + SET_ENTRY_HASH]
    jne set_contains_prehashed_slow
    mov eax, 1
    ret
.vacant:
    cmp qword [rax + SET_ENTRY_HASH], ENTRY_TOMBSTONE_HASH
    je set_contains_prehashed_slow
    xor eax, eax
    ret
END_FUNC set_contains_prehashed

;; set_contains_prehashed_slow(rdi = set, rsi = key, rdx = hash) -> 0 or 1
;; Fails: -1
DEF_FUNC_LOCAL set_contains_prehashed_slow, 8      ; + 1 push = 16-aligned
    push rbx
    mov rbx, rdi
    call set_find_slot
    ERR_NULL .scp_fail
    OBJ_UNLOCK rbx
    mov eax, edx
    pop rbx
    leave
    ret
.scp_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC set_contains_prehashed_slow

;; ============================================================================
;; set_contains(rdi = the set, rsi = the key Value) -> eax = 0 or 1
;; Fails: -1
;;
;; A SET is unhashable, but `set() in {1, 2}` is False in CPython rather
;; than a TypeError: its set_contains retries with a frozenset built from
;; the key, because that is the only thing the set could be holding.  A
;; frozenset built here is the same test done up front.
;; ============================================================================
SCT_TMP   equ 8             ; the frozenset standing in for a set key, or 0
SCT_KEY   equ 16            ; the key Value being looked up
SCT_RES   equ 24            ; the answer, across the frozenset's release
SCT_FRAME equ 32            ; + 4 pushes = 64, 16-aligned
DEF_FUNC set_contains, SCT_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov qword [rbp - SCT_TMP], 0
    V_TEST_PTR rsi, rax
    ja .sct_not_set
    ; The retry belongs to an UNHASHABLE set-like, which is what CPython's
    ; TypeError-and-retry amounts to: set and its subclasses have tp_hash 0,
    ; a frozenset has one of its own, and a subclass that DEFINES __hash__ is
    ; hashable and has to be looked up as itself.  The exact-type compare
    ; this replaces raised "unhashable type" for every set subclass.
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_SET_SUBCLASS
    jz .sct_not_set
    mov rcx, [rax + PyTypeObject.tp_hash]
    test rcx, rcx
    jz .sct_unhashable
    lea rdx, [rel hash_not_implemented]
    cmp rcx, rdx
    jne .sct_not_set
.sct_unhashable:
    mov [rbp - SCT_KEY], rsi
    mov rbx, rdi                ; the set, across the call
    lea rsi, [rbp - SCT_KEY]
    lea rdi, [rel frozenset_type]
    mov edx, 1
    call frozenset_type_call    ; err: tested below
    mov rdi, rbx
    test rax, rax
    jz .sct_failed
    mov [rbp - SCT_TMP], rax
    mov rsi, rax
.sct_not_set:

    mov rbx, rdi                ; set
    mov r12, rsi                ; the key, a Value

    SET_HASH_VALUE r12, r13, .sct_raised    ; r13 = hash

    ; Find slot.  A lookup never resizes: set_add's room-making belongs to
    ; the insert, and a membership test that rehashed the table would move
    ; every element out from under any iterator walking it.
    mov rdi, rbx                ; set
    mov rsi, r12                ; the key
    mov rdx, r13                ; hash
    call set_find_slot
    ERR_NULL .sct_raised
    ; rax = entry ptr, edx = 1 if found, 0 if empty slot; OBJ_LOCK rbx HELD
    mov eax, edx                ; return 1 if found, 0 if not
    OBJ_UNLOCK rbx

    ; The frozenset built for a set key, if there was one.
    mov rdi, [rbp - SCT_TMP]
    test rdi, rdi
    jz .sct_out
    mov [rbp - SCT_RES], rax
    call obj_decref
    mov rax, [rbp - SCT_RES]
.sct_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sct_raised:
    mov rdi, [rbp - SCT_TMP]
    test rdi, rdi
    jz .sct_failed
    call obj_decref
.sct_failed:
    ; This answered 0, "not there", over the exception a failed frozenset()
    ; had left pending.
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

END_FUNC set_contains

;; ============================================================================
;; set_richcompare(rdi = self, rsi = other, edx = op) -> comparison Value
;; Fails: 0?
;; ============================================================================
SRC_KEY   equ 8
SRC_FRAME equ 16            ; + 4 pushes = 48, 16-aligned
DEF_FUNC set_richcompare, SRC_FRAME
    push rbx
    push r12
    push r13
    push r14

    ; Check that other is a set, frozenset, or a subclass of either: both
    ; static types carry TYPE_FLAG_SET_SUBCLASS and subclasses inherit it.
    V_TEST_PTR rsi, r8
    ja .src_not_impl
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_SET_SUBCLASS
    jz .src_not_impl

.src_is_set:
    cmp edx, PY_EQ
    je .src_eq
    cmp edx, PY_NE
    je .src_ne
    cmp edx, PY_LE
    je .src_le
    cmp edx, PY_GE
    je .src_ge
    cmp edx, PY_LT
    je .src_lt
    cmp edx, PY_GT
    je .src_gt
    jmp .src_not_impl

.src_eq:
    ; Check lengths
    mov rax, [rdi + PySetObject.ob_size]
    cmp rax, [rsi + PySetObject.ob_size]
    jne .src_false

    ; Two operands that have both been hashed and whose hashes differ cannot
    ; be equal, and that is one compare where the walk below is a lookup per
    ; element.  Only a frozenset ever caches a hash, so the two -1 tests are
    ; the type test as well: a mutable set leaves the field at -1 for life
    ; and simply falls through.  CPython's set_richcompare does exactly this
    ; and for the same reason -- a dict keyed by frozensets asks this
    ; question on every collision.
    mov rax, [rdi + PySetObject.set_hash]
    cmp rax, -1
    je .src_eq_walk
    mov rcx, [rsi + PySetObject.set_hash]
    cmp rcx, -1
    je .src_eq_walk
    cmp rax, rcx
    jne .src_false
.src_eq_walk:
    mov rbx, rdi
    mov r12, rsi
    jmp .src_walk

.src_le:
    mov rax, [rdi + PySetObject.ob_size]
    cmp rax, [rsi + PySetObject.ob_size]
    ja .src_false
    mov rbx, rdi
    mov r12, rsi
    jmp .src_walk

.src_ge:
    mov rax, [rsi + PySetObject.ob_size]
    cmp rax, [rdi + PySetObject.ob_size]
    ja .src_false
    mov rbx, rsi
    mov r12, rdi

.src_walk:
    ; Every key in rbx must be in r12. Save the source hash and pin the key
    ; under the lock. A destination comparison can run Python after unlock.
    mov r13, [rbx + PySetObject.ob_size]
    xor r14d, r14d
.src_loop:
    test r13, r13
    jz .src_true
    OBJ_LOCK rbx
    cmp r14, [rbx + PySetObject.capacity]
    jae .src_unlock_true
    mov rax, [rbx + PySetObject.entries]
    lea rcx, [r14 + r14]
    mov rsi, [rax + rcx*8 + SET_ENTRY_KEY]
    test rsi, rsi
    jz .src_unlock_next
    mov rdx, [rax + rcx*8 + SET_ENTRY_HASH]
    dec r13
    INCREF_V rsi, rcx
    OBJ_UNLOCK rbx
    mov [rbp - SRC_KEY], rsi
    mov rdi, r12
    call set_contains_prehashed
    ERR_M1 .src_raised
    mov rdi, [rbp - SRC_KEY]
    test eax, eax
    jz .src_missing
    DECREF_V rdi, rcx
    jmp .src_next
.src_unlock_next:
    OBJ_UNLOCK rbx
.src_next:
    inc r14
    jmp .src_loop
.src_unlock_true:
    OBJ_UNLOCK rbx
    jmp .src_true
.src_missing:
    DECREF_V rdi, rcx
    jmp .src_false

.src_lt:
    ; self < other: proper subset (self <= other AND len(self) < len(other))
    mov rax, [rdi + PySetObject.ob_size]
    cmp rax, [rsi + PySetObject.ob_size]
    jge .src_false             ; not strictly smaller → false
    jmp .src_le                ; then check subset

.src_gt:
    ; self > other: proper superset (self >= other AND len(self) > len(other))
    mov rax, [rdi + PySetObject.ob_size]
    cmp rax, [rsi + PySetObject.ob_size]
    jle .src_false             ; not strictly larger → false
    jmp .src_ge                ; then check superset

.src_ne:
    ; PY_NE = not PY_EQ
    push rdi
    push rsi
    mov edx, PY_EQ
    call set_richcompare        ; err: a 0 goes out through .src_not_impl below
    pop rsi
    pop rdi
    ; Negate: if bool_true → return bool_false, vice versa
    test rax, rax
    jz .src_not_impl           ; NULL result → propagate
    CMP_SYM rax, bool_true
    je .src_false              ; EQ was True → NE is False

.src_true:
    extern bool_true
    RET_TRUE
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.src_false:
    RET_FALSE
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.src_raised:
    ; A key's __eq__ raised part way through a walk; the key is still held.
    mov rdi, [rbp - SRC_KEY]
    DECREF_V rdi, rcx
.src_not_impl:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_richcompare

;; ============================================================================
;; set_contains_sq(self, key) -> int (0/1)
;; sq_contains wrapper for the sequence methods (for "in" operator)
;; ============================================================================
DEF_FUNC_BARE_LOCAL set_contains_sq
    jmp set_contains
END_FUNC set_contains_sq

;; ============================================================================
;; set_remove(set, key) -> int (0=ok, -1=not found)
;; Remove a key from the set
;; Fails: -1
;; -1 alone is "not there"; -1 with an exception pending is an unhashable
;; key or an __eq__ that raised.
;;
;; Delegates probing to set_find_slot so insertion and removal always follow
;; the exact same probe sequence, tombstone handling, and restart-after-__eq__
;; guard.
;; ============================================================================
SRM_TMP   equ 8             ; temporary frozenset for an unhashable set key, or 0
SRM_KEY   equ 16            ; key Value passed to frozenset_type_call
SRM_FRAME equ 32            ; + 4 pushes = 64, 16-aligned
DEF_FUNC set_remove, SRM_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov qword [rbp - SRM_TMP], 0
    V_TEST_PTR rsi, rax
    ja .sr_not_set
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_SET_SUBCLASS
    jz .sr_not_set
    mov rcx, [rax + PyTypeObject.tp_hash]
    test rcx, rcx
    jz .sr_unhashable
    lea rdx, [rel hash_not_implemented]
    cmp rcx, rdx
    jne .sr_not_set
.sr_unhashable:
    mov [rbp - SRM_KEY], rsi
    mov rbx, rdi                ; the set, across the call
    lea rsi, [rbp - SRM_KEY]
    lea rdi, [rel frozenset_type]
    mov edx, 1
    call frozenset_type_call    ; err: tested below
    mov rdi, rbx
    test rax, rax
    jz .sr_not_found
    mov [rbp - SRM_TMP], rax
    mov rsi, rax
.sr_not_set:

    mov rbx, rdi                ; set
    mov r12, rsi                ; the key, a Value

    SET_HASH_VALUE r12, r13, .sr_not_found  ; r13 = hash

    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call set_find_slot          ; rax = entry, edx = 1 if present; OBJ_LOCK rbx HELD
    ERR_NULL .sr_not_found      ; -1, with the exception pending (already unlocked)
    test edx, edx
    jz .sr_unlock_not_found

    ; Tombstone under OBJ_LOCK, then release key outside lock.
    mov r14, [rax + SET_ENTRY_KEY]
    mov qword [rax + SET_ENTRY_KEY], 0
    mov qword [rax + SET_ENTRY_HASH], ENTRY_TOMBSTONE_HASH
    dec qword [rbx + PySetObject.ob_size]
    inc qword [rbx + PySetObject.dk_tombstones]
    inc qword [rbx + PySetObject.dk_version]
    OBJ_UNLOCK rbx
    DECREF_V r14, rsi
    xor eax, eax                ; 0 = removed
    jmp .sr_done

.sr_unlock_not_found:
    OBJ_UNLOCK rbx
.sr_not_found:
    mov rax, -1

.sr_done:
    mov rdi, [rbp - SRM_TMP]
    test rdi, rdi
    jz .sr_out
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
.sr_out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_remove

;; ============================================================================
;; set_dealloc(rdi = PyObject *self) -> void
;; Free all entries, then free set
;; ============================================================================
DEF_FUNC set_dealloc, 8         ; + 5 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi                ; self (set)
    mov r12, [rbx + PySetObject.entries]    ; the base, for the free below
    mov r13, [rbx + PySetObject.ob_size]    ; live keys still to release
    mov r15, r12                             ; the walking pointer
    mov r14, [rbx + PySetObject.capacity]
    shl r14, 4
    add r14, r12                             ; one past the end

    test r13, r13
    jz .dealloc_entries_done

.dealloc_chunk:
    ; Skip 4 empty/tombstone slots at a time (sets are <= 60% full, typically
    ; ~25% after growth), keeping the live-count check off the empty path.
    lea rax, [r15 + 4 * SET_ENTRY_SIZE]
    cmp rax, r14
    ja .dealloc_loop
    mov rdi, [r15 + SET_ENTRY_KEY]
    or rdi, [r15 + SET_ENTRY_SIZE + SET_ENTRY_KEY]
    or rdi, [r15 + 2 * SET_ENTRY_SIZE + SET_ENTRY_KEY]
    or rdi, [r15 + 3 * SET_ENTRY_SIZE + SET_ENTRY_KEY]
    jnz .dealloc_loop
    mov r15, rax
    jmp .dealloc_chunk

.dealloc_loop:
    ; Stop when the last live key has been released rather than at the end
    ; of the table.  The capacity end pointer is the backstop in case a __del__
    ; reached from DECREF_V mutates the set.
    cmp r15, r14
    jae .dealloc_entries_done

    mov rdi, [r15 + SET_ENTRY_KEY]
    add r15, SET_ENTRY_SIZE
    test rdi, rdi                            ; empty or tombstone?
    jz .dealloc_chunk
    DECREF_V rdi, rsi
    dec r13
    jnz .dealloc_chunk

.dealloc_entries_done:
    ; Free entries array, unless it is the shared one
    CMP_SYM r12, set_empty_entries
    je .dealloc_freed
    mov rdi, r12
    call ap_free
.dealloc_freed:

    ; Free set object itself (GC-aware)
    mov rdi, rbx
    call gc_dealloc

    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_dealloc

;; ============================================================================
;; set_type_call(self, args, nargs) -> new set
;; Constructor: set() or set(iterable)
;; self = set_type, args = arg array, nargs = count
;; Fails: 0
;; ============================================================================
extern exc_TypeError_type

STC_KEY   equ 8             ; the element, until set_add_steal takes it
STC_EXC   equ 16            ; current_exception before the iteration started
STC_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC set_type_call, STC_FRAME
    NO_KEYWORDS_RET "set() takes no keyword arguments", .stc_fail_bare
    push rbx
    push r12

    ; nargs can be 0 or 1
    test rdx, rdx
    je .stc_empty
    cmp rdx, 1
    jne .stc_error

    ; set(iterable): create set, iterate and add
    mov r12, [rsi]          ; args[0]

    ; Only a heap pointer can be iterable
    V_TEST_PTR r12, rcx
    ja .stc_not_iterable

    call set_new
    mov rbx, rax            ; rbx = new set

    ; A set source is CLONED -- its table copies wholesale, so no key is
    ; hashed and no slot probed.  A list or a tuple knows how many elements
    ; are coming, so the room is taken once instead of rehashing at 7, 14,
    ; 28, 56 on the way.
    mov rax, [r12 + PyObject.ob_type]
    ; A set or a frozenset -- or a SUBCLASS of either.  Both static types
    ; carry TYPE_FLAG_SET_SUBCLASS and every subclass inherits it, so one
    ; test asks the whole question; the two exact-pointer compares this
    ; replaces sent a subclass down the generic iterator path, where its own
    ; __iter__ was asked.  CPython never asks: PyAnySet_Check sends every one
    ; of them to the table.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_SET_SUBCLASS
    jnz .stc_clone
    extern dict_type
    IS_TYPE rax, dict_type
    je .stc_from_dict
    IS_TYPE rax, list_type
    je .stc_from_list
    IS_TYPE rax, tuple_type
    je .stc_from_tuple
    IS_TYPE rax, range_obj_type
    je .stc_from_range
    IS_TYPE rax, str_type
    jne .stc_sized_done
    mov rcx, [r12 + PyStrObject.ob_size]
    cmp rcx, [r12 + PyStrObject.ob_length]
    jne .stc_sized_done
    mov rdi, rbx
    mov rsi, r12
    call set_update_from_ascii_str
    ERR_M1 .stc_iter_raised
    jmp .stc_done
.stc_from_range:
    mov rdi, rbx
    mov rsi, r12
    call set_update_from_range
    ERR_M1 .stc_iter_raised
    test eax, eax
    jnz .stc_sized_done
    jmp .stc_done
.stc_from_list:
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1
    call set_update_from_seq
    ERR_M1 .stc_iter_raised
    jmp .stc_done
.stc_from_tuple:
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call set_update_from_seq
    ERR_M1 .stc_iter_raised
    jmp .stc_done
.stc_from_dict:
    mov rdi, rbx
    mov rsi, r12
    call set_update_from_dict
    ERR_M1 .stc_iter_raised
    jmp .stc_done
.stc_clone:
    ; Straight to the return, NOT to the exception check below.  That check
    ; reads a snapshot DUNDER_EXC_SAVE takes further down, on the iterator
    ; path; jumping into it from here read whatever was in the frame slot, so
    ; `set(s)` compared current_exception against stack garbage and, whenever
    ; an exception happened to be in flight -- a __del__ running while a
    ; frame unwinds -- decided the construction had raised, dropped the
    ; finished set and returned NULL.
    mov rdi, rbx
    mov rsi, r12
    call set_clone_into
    ERR_M1 .stc_iter_raised
    jmp .stc_done
.stc_sized_done:

    ; Get iterator: tp_iter(iterable)
    ; get_iterator_opt, not tp_iter: an object with __getitem__ and no
    ; __iter__ is iterable, and reading the slot rejects it.
    mov rdi, r12
    call get_iterator_opt
    ERR_PENDING .stc_iter_raised
    test rax, rax
    jz .stc_not_iterable_decref_set
    mov r12, rax            ; r12 = iterator

    DUNDER_EXC_SAVE [rbp - STC_EXC]
.stc_iter_loop:
    ; Get next: tp_iternext(iterator)
    mov rdi, r12
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .stc_iter_done

    ; Add to set (steal-on-success; on -1, .stc_add_raised releases it)
    mov rdi, rbx            ; set
    mov rsi, rax            ; key Value
    mov [rbp - STC_KEY], rax
    call set_add_steal
    ERR_M1 .stc_add_raised
    jmp .stc_iter_loop

.stc_iter_done:
    ; DECREF iterator
    mov rdi, r12
    call obj_decref
    ; NULL is exhaustion and a raise alike.  Read as exhaustion, a raising
    ; __getitem__ or __next__ produced a short set and a stranded exception.
    EXC_RAISED_SINCE [rbp - STC_EXC], rcx, .stc_iter_raised

.stc_done:
    mov rax, rbx            ; return new set
    pop r12
    pop rbx
    leave
    ret

.stc_empty:
    call set_new
    pop r12
    pop rbx
    leave
    ret

.stc_add_raised:
    mov rdi, [rbp - STC_KEY]
    DECREF_V rdi, rsi           ; the element
    mov rdi, r12
    call obj_decref             ; the iterator
.stc_iter_raised:
    mov rdi, rbx                ; the partly built set
    call obj_decref
    xor eax, eax                ; a NULL Value, with the exception pending
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret

.stc_not_iterable_decref_set:
    ; set was already allocated but iterable has no tp_iter — free set
    mov rdi, rbx
    call obj_decref

.stc_not_iterable:
    mov rsi, r12                ; args[0]: the iterator never replaced it
    CSTRING rdi, `'\x01' object is not iterable`
    extern set_type_error_with_name
    call set_type_error_with_name
.stc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

.stc_error:
    mov rsi, rdx
    CSTRING rdi, "set expected at most 1 argument, got "
    xor edx, edx
    extern set_type_error_counted
    call set_type_error_counted
    jmp .stc_fail
.stc_fail_bare:                 ; refused before anything was saved
    RET_NULL
    leave
    ret
END_FUNC set_type_call

; set_repr is in src/repr.asm
extern set_repr

;; ============================================================================
;; set_len(PyObject *self) -> int64_t
;; Returns ob_size (number of items)
;; ============================================================================
DEF_FUNC_BARE_LOCAL set_len
%ifdef HELGRIND
    OBJ_LOCK rdi
    mov rax, [rdi + PySetObject.ob_size]
    OBJ_UNLOCK rdi
%else
    mov rax, [rdi + PySetObject.ob_size]
%endif
    ret
END_FUNC set_len

;; ============================================================================
;; set_tp_iter(set) -> SetIterObject*
;; Create a new set iterator.
;; rdi = set
;; ============================================================================
DEF_FUNC_LOCAL set_tp_iter, 8            ; 1 push, so rsp is 16-aligned
    push rbx

    mov rbx, rdi               ; save set

    ; Reuse PyDictIterObject layout (GC-tracked so cycles through set_iterator collect)
    mov edi, PyDictIterObject_size
    call gc_alloc

    INIT_OBJ_RC rax
    lea rcx, [rel set_iter_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + PyDictIterObject.it_dict], rbx     ; store set ptr
    mov qword [rax + PyDictIterObject.it_index], 0
    mov qword [rax + PyDictIterObject.it_kind], 0
    ; The size when iteration began.  A set that grows or shrinks under a
    ; `for` walks a rebuilt entry array with a stale index; nothing checked,
    ; so `for x in s: s.add(2)` quietly finished with whatever it happened to
    ; visit where CPython raises.
    OBJ_LOCK rbx
    mov rcx, [rbx + PySetObject.ob_size]
    OBJ_UNLOCK rbx
    mov [rax + PyDictIterObject.it_version], rcx

    ; INCREF the set and track iterator with cyclic GC
    push rax
    push rax
    mov rdi, rbx
    call obj_incref
    mov rdi, [rsp]
    call gc_track
    pop rax
    pop rax

    pop rbx
    leave
    ret
END_FUNC set_tp_iter

;; ============================================================================
;; set_iter_next(iter) -> PyObject* or NULL
;; Return next key, or NULL if exhausted.
;; Scans entries for next non-empty slot.
;; rdi = iterator
;; Fails: 0?
;; ============================================================================
DEF_FUNC_BARE_LOCAL set_iter_next
    mov r11, [rdi + PyDictIterObject.it_dict]      ; set
    test r11, r11
    jz .si_done                 ; already dropped, or cleared by the collector
    OBJ_LOCK r11
    mov rcx, [r11 + PySetObject.ob_size]
    cmp rcx, [rdi + PyDictIterObject.it_version]
    jne .si_unlock_mutation_error
    mov rcx, [rdi + PyDictIterObject.it_index]      ; current index
    mov rdx, [r11 + PySetObject.capacity]          ; capacity
    mov rsi, [r11 + PySetObject.entries]           ; entries ptr

.si_scan:
    cmp rcx, rdx
    jge .si_exhausted

    ; Check if entry at index has a key
    imul rax, rcx, SET_ENTRY_SIZE
    add rax, rsi
    mov r8, [rax + SET_ENTRY_KEY]
    SET_ENTRY_CLASSIFY rax, .si_skip, .si_skip

    ; Found a valid entry -- pin key under OBJ_LOCK, then unlock
    inc rcx
    mov [rdi + PyDictIterObject.it_index], rcx
    mov rax, r8
    INCREF_V rax, rdx
    OBJ_UNLOCK r11
    ret

.si_skip:
    inc rcx
    jmp .si_scan

.si_exhausted:
    mov [rdi + PyDictIterObject.it_index], rcx
    OBJ_UNLOCK r11
    xor eax, eax
    xchg [rdi + PyDictIterObject.it_dict], rax
    test rax, rax
    jz .si_done
    push rdi
    mov rdi, rax
    call obj_decref
    pop rdi
.si_done:
    RET_NULL
    ret

.si_unlock_mutation_error:
    OBJ_UNLOCK r11
.si_mutation_error:
    extern exc_RuntimeError_type
    sub rsp, 8                  ; no frame here; the call wants rsp aligned
    SET_EXC exc_RuntimeError_type, "Set changed size during iteration"
    add rsp, 8
    RET_NULL
    ret
END_FUNC set_iter_next

;; ============================================================================
;; set_iter_dealloc(rdi = PyObject *self) -> void
;; ============================================================================
DEF_FUNC_LOCAL set_iter_dealloc, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    extern gc_untrack
    call gc_untrack

    ; DECREF the set (may be NULL after exhaustion or tp_clear)
    xor eax, eax
    xchg [rbx + PyDictIterObject.it_dict], rax
    test rax, rax
    jz .sid_free
    mov rdi, rax
    call obj_decref
.sid_free:
    ; Free self (GC-aware)
    mov rdi, rbx
    call gc_dealloc

    pop rbx
    leave
    ret
END_FUNC set_iter_dealloc

;; ============================================================================
;; set_iter_traverse(rdi = set_iter, r14 = visit) -> void
;; ============================================================================
DEF_FUNC_LOCAL set_iter_traverse
    mov rdi, [rdi + PyDictIterObject.it_dict]
    test rdi, rdi
    jz .sit_done
    VISIT_V rdi, rsi
.sit_done:
    leave
    ret
END_FUNC set_iter_traverse

;; ============================================================================
;; set_iter_clear(rdi = set_iter) -> void
;; ============================================================================
DEF_FUNC_LOCAL set_iter_clear
    xor eax, eax
    xchg [rdi + PyDictIterObject.it_dict], rax
    test rax, rax
    jz .sic_done
    mov rdi, rax
    call obj_decref
.sic_done:
    leave
    ret
END_FUNC set_iter_clear

;; ============================================================================
;; set_iter_self(PyObject *self) -> self with INCREF
;; ============================================================================
DEF_FUNC_BARE_LOCAL set_iter_self
    INCREF rdi
    mov rax, rdi
    ret
END_FUNC set_iter_self

;; ============================================================================
;; frozenset_type_call(self, args, nargs) -> frozenset
;; Same as set_type_call but creates frozenset (reuses set_new, sets ob_type)
;; rdi = self (frozenset_type), rsi = args (8-byte Values), rdx = nargs
;; Fails: 0
;; ============================================================================
global frozenset_type_call
FTC_KEY   equ 8             ; the element, until set_add_steal takes it
FTC_EXC   equ 16            ; current_exception before the iteration started
FTC_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC frozenset_type_call, FTC_FRAME
    NO_KEYWORDS_RET "frozenset() takes no keyword arguments", .ftc_fail_bare
    push rbx
    push r12

    ; nargs can be 0 or 1
    test rdx, rdx
    je .ftc_empty
    cmp rdx, 1
    jne .ftc_error

    ; frozenset(iterable): create set, iterate and add, then set type
    mov r12, [rsi]          ; args[0]
    V_TEST_PTR r12, rcx
    ja .ftc_not_iterable

    ; frozenset(f) is idempotent: return f itself rather than copying, matching
    ; CPython's make_new_set.  Exact type only, since a subclass may carry
    ; extra state.
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, frozenset_type
    jne .ftc_build
    INCREF r12
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.ftc_build:
    call set_new
    mov rbx, rax

    ; A set source is cloned and a sized one is presized, exactly as in
    ; set_type_call above.
    mov rax, [r12 + PyObject.ob_type]
    ; A set or a frozenset -- or a SUBCLASS of either.  Both static types
    ; carry TYPE_FLAG_SET_SUBCLASS and every subclass inherits it, so one
    ; test asks the whole question; the two exact-pointer compares this
    ; replaces sent a subclass down the generic iterator path, where its own
    ; __iter__ was asked.  CPython never asks: PyAnySet_Check sends every one
    ; of them to the table.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_SET_SUBCLASS
    jnz .ftc_clone
    IS_TYPE rax, dict_type
    je .ftc_from_dict
    IS_TYPE rax, list_type
    je .ftc_from_list
    IS_TYPE rax, tuple_type
    je .ftc_from_tuple
    IS_TYPE rax, range_obj_type
    je .ftc_from_range
    IS_TYPE rax, str_type
    jne .ftc_sized_done
    mov rcx, [r12 + PyStrObject.ob_size]
    cmp rcx, [r12 + PyStrObject.ob_length]
    jne .ftc_sized_done
    mov rdi, rbx
    mov rsi, r12
    call set_update_from_ascii_str
    ERR_M1 .ftc_iter_raised
    jmp .ftc_done
.ftc_from_range:
    mov rdi, rbx
    mov rsi, r12
    call set_update_from_range
    ERR_M1 .ftc_iter_raised
    test eax, eax
    jnz .ftc_sized_done
    jmp .ftc_done
.ftc_from_list:
    mov rdi, rbx
    mov rsi, r12
    mov edx, 1
    call set_update_from_seq
    ERR_M1 .ftc_iter_raised
    jmp .ftc_done
.ftc_from_tuple:
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call set_update_from_seq
    ERR_M1 .ftc_iter_raised
    jmp .ftc_done
.ftc_from_dict:
    mov rdi, rbx
    mov rsi, r12
    call set_update_from_dict
    ERR_M1 .ftc_iter_raised
    jmp .ftc_done
.ftc_clone:
    mov rdi, rbx
    mov rsi, r12
    call set_clone_into
    ERR_M1 .ftc_iter_raised
    jmp .ftc_done               ; past the exception check; see .stc_clone
.ftc_sized_done:

    ; Get iterator
    ; get_iterator_opt, not tp_iter: an object with __getitem__ and no
    ; __iter__ is iterable, and reading the slot rejects it.
    mov rdi, r12
    call get_iterator_opt
    ERR_PENDING .ftc_iter_raised
    test rax, rax
    jz .ftc_not_iterable_decref
    mov r12, rax

    DUNDER_EXC_SAVE [rbp - FTC_EXC]
.ftc_iter_loop:
    mov rdi, r12
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .ftc_iter_done

    mov rdi, rbx
    mov rsi, rax
    mov [rbp - FTC_KEY], rax
    call set_add_steal
    ERR_M1 .ftc_add_raised
    jmp .ftc_iter_loop

.ftc_iter_done:
    mov rdi, r12
    call obj_decref
    ; NULL is exhaustion and a raise alike.  Read as exhaustion, a raising
    ; __getitem__ or __next__ produced a short set and a stranded exception.
    EXC_RAISED_SINCE [rbp - FTC_EXC], rcx, .ftc_iter_raised

.ftc_done:
    ; Set type to frozenset_type
    lea rax, [rel frozenset_type]
    mov [rbx + PyObject.ob_type], rax
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.ftc_empty:
    call set_new
    lea rcx, [rel frozenset_type]
    mov [rax + PyObject.ob_type], rcx
    pop r12
    pop rbx
    leave
    ret

.ftc_add_raised:
    mov rdi, [rbp - FTC_KEY]
    DECREF_V rdi, rsi           ; the element
    mov rdi, r12
    call obj_decref             ; the iterator
.ftc_iter_raised:
    mov rdi, rbx                ; the partly built set
    call obj_decref
    xor eax, eax                ; a NULL Value, with the exception pending
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret

.ftc_not_iterable_decref:
    mov rdi, rbx
    call obj_decref
.ftc_not_iterable:
    mov rsi, r12                ; args[0]: the iterator never replaced it
    CSTRING rdi, `'\x01' object is not iterable`
    call set_type_error_with_name
.ftc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.ftc_error:
    mov rsi, rdx
    CSTRING rdi, "frozenset expected at most 1 argument, got "
    xor edx, edx
    call set_type_error_counted
    jmp .ftc_fail
.ftc_fail_bare:                 ; refused before anything was saved
    RET_NULL
    leave
    ret
END_FUNC frozenset_type_call


;; ============================================================================
;; Set number method wrappers (nb_* convention -> set_method_* convention)
;; nb_* calling convention: rdi=left, rsi=right, rdx=ltag, rcx=rtag
;; set_method calling convention: rdi=args_array, rsi=nargs
;; ============================================================================

extern set_method_union
extern set_method_intersection
extern set_method_difference
extern set_method_symmetric_difference

SNB_FRAME equ 32            ; + 0 pushes = 32

;; set_nb_or(left, right, ltag, rtag) -> new set (union)
; The two operands, laid out as the args array the method form expects.
SNB_LEFT  equ 32
SNB_RIGHT equ 24

; Both operands of a set operator must be sets (unlike set.union(iterable),
; which accepts any iterable): non-set operands must decline rather than
; being passed to helpers expecting a PySetObject.
;
; Declining with a NULL Value rather than raising is what lets the protocol try
; the other operand and then a user class's __ror__.
%macro SET_NB_REQUIRE_BOTH 0
    V_TEST_PTR rdi, rax         ; ja == not a pointer, so not a set either
    ja %%bad
    V_TEST_PTR rsi, rax
    ja %%bad
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_SET_TYPE rax, rcx, %%bad
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_SET_TYPE rax, rcx, %%bad
    jmp %%ok
%%bad:
    xor eax, eax                ; NULL Value = NotImplemented
    leave
    ret
%%ok:
%endmacro
;; set_nb_or(rdi = left, rsi = right) -> rax = new set Value (union) or 0
DEF_FUNC_LOCAL set_nb_or, SNB_FRAME
    SET_NB_REQUIRE_BOTH
    mov [rbp - SNB_LEFT], rdi         ; args[0] = left
    mov [rbp - SNB_RIGHT], rsi         ; args[1] = right
    lea rdi, [rbp - SNB_LEFT]
    mov esi, 2
    call set_method_union  ; err: returned as is -- 0 WITH an exception pending is a failure to the dispatch, not NotImplemented
    leave
    ret
END_FUNC set_nb_or

;; set_nb_and(left, right, ltag, rtag) -> new set (intersection)
DEF_FUNC_LOCAL set_nb_and, SNB_FRAME
    SET_NB_REQUIRE_BOTH
    mov [rbp - SNB_LEFT], rdi         ; args[0] = left
    mov [rbp - SNB_RIGHT], rsi         ; args[1] = right
    lea rdi, [rbp - SNB_LEFT]
    mov esi, 2
    call set_method_intersection  ; err: returned as is -- 0 WITH an exception pending is a failure to the dispatch, not NotImplemented
    leave
    ret
END_FUNC set_nb_and

;; ============================================================================
;; The in-place set operators.
;;
;; Mutate the receiver in place so all aliases see the update. Intersection,
;; difference and symmetric difference compute a binary result and swap it
;; into the receiver. Union adds to the receiver through set_update_from_set.
;;
;; frozenset does NOT get these -- it shares set_number_methods, so each one
;; asks set_result_type what kind the receiver is and declines for a frozen
;; one.  CPython's frozenset has no `__iand__` either, and `fs &= t` rebinds
;; there too.
;; ============================================================================
%macro DEF_SET_INPLACE 2        ; %1 = name suffix, %2 = the binary form
DEF_FUNC set_nb_i%1, SNB_FRAME
    SET_NB_REQUIRE_BOTH         ; both are sets, or NotImplemented
    mov [rbp - SNB_LEFT], rdi
    mov [rbp - SNB_RIGHT], rsi

    ; An immutable receiver has nothing to mutate: hand back NotImplemented
    ; and let the protocol fall back to the binary form and rebind.
    call set_result_type
    lea rcx, [rel frozenset_type]
    cmp rax, rcx
    je %%decline

    mov rdi, [rbp - SNB_LEFT]
    mov rsi, [rbp - SNB_RIGHT]
    call %2                     ; the binary form: an owned set, as a Value
    test rax, rax
    jz %%decline                ; NULL: it raised, or it declined

    mov rdi, [rbp - SNB_LEFT]
    mov rsi, rax                ; takes over the temporary's reference
    call set_swap_storage       ; -> rax = the receiver, one new reference
    leave
    ret
%%decline:
    xor eax, eax                ; a NULL Value is NotImplemented here
    leave
    ret
END_FUNC set_nb_i%1
%endmacro

DEF_SET_INPLACE and, set_nb_and
DEF_SET_INPLACE sub, set_nb_sub
DEF_SET_INPLACE xor, set_nb_xor

;; set_nb_ior(rdi = receiver, rsi = operand) -> rax = owned receiver or 0
;; Fails: 0?
DEF_FUNC set_nb_ior, SNB_FRAME
    SET_NB_REQUIRE_BOTH
    mov [rbp - SNB_LEFT], rdi
    mov [rbp - SNB_RIGHT], rsi
    call set_result_type
    IS_TYPE rax, frozenset_type
    je .decline
    mov rdi, [rbp - SNB_LEFT]
    mov rsi, [rbp - SNB_RIGHT]
    call set_update_from_set
    ERR_M1 .decline
    mov rax, [rbp - SNB_LEFT]
    INCREF rax
    leave
    ret
.decline:
    RET_NULL
    leave
    ret
END_FUNC set_nb_ior

;; ============================================================================
;; set_swap_storage(rdi = the set to mutate,
;;                  rsi = a fresh set holding the answer, whose reference this
;;                        takes over)
;;   -> rax = the mutated set, with a reference of its own
;;
;; set and frozenset reuse the dict header, of which a set uses four words.
;; Swapping them moves the answer into the caller's object and the previous
;; table into the temporary, so ordinary set dealloc releases the previous
;; keys without duplicating teardown code here.
;; ============================================================================
DEF_FUNC set_swap_storage, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    push r12
    sub rsp, 8                  ; 8 + 16 = 24; + the pushed rbp = aligned
    mov rbx, rdi
    mov r12, rsi
    OBJ_LOCK rbx

    mov rax, [rbx + PySetObject.ob_size]
    mov rcx, [r12 + PySetObject.ob_size]
    mov [rbx + PySetObject.ob_size], rcx
    mov [r12 + PySetObject.ob_size], rax

    mov rax, [rbx + PySetObject.capacity]
    mov rcx, [r12 + PySetObject.capacity]
    mov [rbx + PySetObject.capacity], rcx
    mov [r12 + PySetObject.capacity], rax

    mov rax, [rbx + PySetObject.entries]
    mov rcx, [r12 + PySetObject.entries]
    mov [rbx + PySetObject.entries], rcx
    mov [r12 + PySetObject.entries], rax

    mov rax, [rbx + PySetObject.dk_tombstones]
    mov rcx, [r12 + PySetObject.dk_tombstones]
    mov [rbx + PySetObject.dk_tombstones], rcx
    mov [r12 + PySetObject.dk_tombstones], rax

    ; The pop cursor indexes the table, so it travels with it.
    mov rax, [rbx + PySetObject.set_finger]
    mov rcx, [r12 + PySetObject.set_finger]
    mov [rbx + PySetObject.set_finger], rcx
    mov [r12 + PySetObject.set_finger], rax

    ; A cached hash describes the ELEMENTS, and both objects just got a
    ; different set of them.  Neither is a frozenset today -- only `|=` and
    ; its siblings come through here, and those are mutable-set operators --
    ; but a stale hash is the kind of thing that is discovered years later
    ; by a dict lookup that cannot find a key it is holding.
    mov qword [rbx + PySetObject.set_hash], -1
    mov qword [r12 + PySetObject.set_hash], -1

    ; The version counter belongs to the object, not to the table, so it does
    ; not travel -- but it does have to move, or an iterator that is mid-walk
    ; will not notice that the set changed under it.
    inc qword [rbx + PySetObject.dk_version]
    OBJ_UNLOCK rbx

    DECREF_REG r12              ; releases the previous table and its keys
    mov rax, rbx
    INCREF rax
    add rsp, 8
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_swap_storage

;; set_nb_sub(left, right, ltag, rtag) -> new set (difference)
DEF_FUNC_LOCAL set_nb_sub, SNB_FRAME
    SET_NB_REQUIRE_BOTH
    mov [rbp - SNB_LEFT], rdi         ; args[0] = left
    mov [rbp - SNB_RIGHT], rsi         ; args[1] = right
    lea rdi, [rbp - SNB_LEFT]
    mov esi, 2
    call set_method_difference  ; err: returned as is -- 0 WITH an exception pending is a failure to the dispatch, not NotImplemented
    leave
    ret
END_FUNC set_nb_sub

;; set_nb_xor(left, right, ltag, rtag) -> new set (symmetric_difference)
DEF_FUNC_LOCAL set_nb_xor, SNB_FRAME
    SET_NB_REQUIRE_BOTH
    mov [rbp - SNB_LEFT], rdi         ; args[0] = left
    mov [rbp - SNB_RIGHT], rsi         ; args[1] = right
    lea rdi, [rbp - SNB_LEFT]
    mov esi, 2
    call set_method_symmetric_difference  ; err: returned as is -- 0 WITH an exception pending is a failure to the dispatch, not NotImplemented
    leave
    ret
END_FUNC set_nb_xor


;; ============================================================================
;; Data section
;; ============================================================================
section .rodata

; set_repr_str removed - repr now in src/repr.asm
set_iter_name: db "set_iterator", 0

set_name_str: db "set", 0
frozenset_name_str: db "frozenset", 0

section .data
; Set number methods (for |, &, -, ^ operators)
align 8
set_number_methods:
    dq 0                        ; nb_add          +0
    dq set_nb_sub               ; nb_subtract     +8  (set difference -)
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
    dq set_nb_and               ; nb_and          +104 (set intersection &)
    dq set_nb_xor               ; nb_xor          +112 (set symmetric_difference ^)
    dq set_nb_or                ; nb_or           +120 (set union |)
    dq 0                        ; nb_int          +128
    dq 0                        ; nb_float        +136
    dq 0                        ; nb_floor_divide +144
    dq 0                        ; nb_true_divide  +152
    dq 0                        ; nb_index        +160
    dq 0                        ; nb_iadd         +168
    dq set_nb_isub            ; nb_isub         +176
    dq 0                        ; nb_imul         +184
    dq 0                        ; nb_irem         +192
    dq 0                        ; nb_ipow         +200
    dq 0                        ; nb_ilshift      +208
    dq 0                        ; nb_irshift      +216
    dq set_nb_iand            ; nb_iand         +224
    dq set_nb_ixor            ; nb_ixor         +232
    dq set_nb_ior            ; nb_ior          +240
    dq 0                        ; nb_ifloor_divide +248
    dq 0                        ; nb_itrue_divide +256
    dq 0 ; nb_matmul
    dq 0 ; nb_imatmul

; Set sequence methods (for sq_contains -> "in" operator, and sq_length -> len())
align 8
global set_seq_methods
set_seq_methods:
    dq set_len                  ; sq_length       +0
    dq 0                        ; sq_concat       +8
    dq 0                        ; sq_repeat       +16
    dq 0                        ; sq_item          +24
    dq 0                        ; sq_ass_item      +32
    dq set_contains_sq          ; sq_contains      +40
    dq 0                        ; sq_inplace_concat +48
    dq 0                        ; sq_inplace_repeat +56

; Set type object
align 8
global set_type
set_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq set_name_str             ; tp_name
    dq PySetObject_size        ; tp_basicsize 
    dq set_dealloc              ; tp_dealloc
    dq set_repr                 ; tp_repr
    dq set_repr                 ; tp_str
    extern hash_not_implemented
    dq hash_not_implemented     ; tp_hash (raises TypeError)
    dq 0                ; tp_call  (instances are not callable)
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq set_richcompare          ; tp_richcompare
    dq set_tp_iter              ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq set_type_call        ; tp_new  (constructor)
    dq set_number_methods       ; tp_as_number
    dq set_seq_methods          ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_SET_SUBCLASS ; tp_flags
    dq 0                        ; tp_bases
    dq set_traverse                        ; tp_traverse
    dq set_clear_gc                        ; tp_clear
    dq 0         ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Frozenset type object
align 8
global frozenset_type
frozenset_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq frozenset_name_str       ; tp_name
    dq PySetObject_size        ; tp_basicsize 
    dq set_dealloc              ; tp_dealloc (same as set)
    dq set_repr                 ; tp_repr (handles both set and frozenset)
    dq set_repr                 ; tp_str
    dq frozenset_hash           ; tp_hash
    dq 0                ; tp_call  (instances are not callable)
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq set_richcompare          ; tp_richcompare
    dq set_tp_iter              ; tp_iter (reuse set iter)
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq frozenset_type_call  ; tp_new  (constructor)
    dq set_number_methods       ; tp_as_number
    dq set_seq_methods          ; tp_as_sequence (reuse set methods)
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_SET_SUBCLASS ; tp_flags
    dq 0                        ; tp_bases
    dq set_traverse                        ; tp_traverse
    dq set_clear_gc                        ; tp_clear
    dq 0         ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; Set iterator type
align 8
global set_iter_type
set_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq set_iter_name            ; tp_name
    dq PyDictIterObject_size    ; tp_basicsize
    dq set_iter_dealloc         ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq set_iter_self            ; tp_iter (return self)
    dq set_iter_next            ; tp_iternext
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
    dq set_iter_traverse        ; tp_traverse
    dq set_iter_clear           ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .text

;; ============================================================================
;; GC traverse and clear: kept beside the type definition since only this
;; file knows which set fields hold owned references.
;; ============================================================================

;; ============================================================================
;; ---- set_traverse / set_clear ----
;; set_traverse(rdi = set, r14 = visit) -> void
;; Set entries are 16 bytes (hash + key Value), distinct from DictEntry (24 bytes).
;; ============================================================================
SET_ENTRY_KEY_GC     equ 8

DEF_FUNC_LOCAL set_traverse, 16       ; + 4 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13
    push r15

    mov rbx, rdi
    mov r12, [rbx + PySetObject.entries]   ; set reuses PyDictObject layout for header
    mov r13, [rbx + PySetObject.capacity]
    ; r15, not r14: r14 is where the collector left the visit callback, and
    ; VISIT_V calls through it.
    mov r15, [rbx + PySetObject.ob_size]   ; live keys still to visit
.st_loop:
    ; The capacity is the backstop; the live count is what usually ends this.
    test r15, r15
    jz .st_done
    test r13, r13
    jz .st_done
    dec r13
    mov rdi, [r12 + SET_ENTRY_KEY_GC]
    add r12, SET_ENTRY_SIZE
    test rdi, rdi                           ; empty or tombstone?
    jz .st_loop
    dec r15
    VISIT_V rdi, rsi
    jmp .st_loop
.st_done:
    pop r15
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_traverse

;; set_clear_gc(rdi = set) -> void
;; Empty a set and release everything it held: tp_clear, and clear().
;;
;; The table is DETACHED first and only then walked (as dict_clear_all and
;; list_clear do), because releasing a key can invoke __del__, which may
;; call add() and resize the set.
SCG_BASE  equ 8                 ; the detached table, to free
SCG_FRAME equ 16                ; + 4 pushes = 48, 16-aligned
global set_clear_gc
DEF_FUNC set_clear_gc, SCG_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi
    OBJ_LOCK rbx
    mov r12, [rbx + PySetObject.entries]
    mov r13, [rbx + PySetObject.capacity]
    mov r14, [rbx + PySetObject.ob_size]   ; live keys still to release
    mov qword [rbx + PySetObject.ob_size], 0
    inc qword [rbx + PySetObject.dk_version]
    lea rax, [rel set_empty_entries]
    cmp r12, rax
    je .sc_unlock_done                      ; the shared table holds nothing
    mov [rbp - SCG_BASE], r12
    mov [rbx + PySetObject.entries], rax
    mov qword [rbx + PySetObject.capacity], SET_EMPTY_CAP
    mov qword [rbx + PySetObject.dk_tombstones], 0
    mov qword [rbx + PySetObject.set_finger], 0
    mov qword [rbx + PySetObject.set_hash], -1
    OBJ_UNLOCK rbx
.sc_loop:
    test r14, r14
    jz .sc_free
    test r13, r13
    jz .sc_free
    dec r13
    mov rdi, [r12 + SET_ENTRY_KEY_GC]
    add r12, SET_ENTRY_SIZE
    test rdi, rdi                           ; empty or tombstone?
    jz .sc_loop
    dec r14
    DECREF_V rdi, rsi
    jmp .sc_loop
.sc_free:
    mov rdi, [rbp - SCG_BASE]
    call ap_free
    jmp .sc_done
.sc_unlock_done:
    OBJ_UNLOCK rbx
.sc_done:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_clear_gc
