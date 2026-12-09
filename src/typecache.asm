; typecache.asm - one answer for "what does this class call that name?"
;
; Resolving an attribute through a class means walking its MRO and probing
; each tp_dict, and MRO_NEXT is an out-of-line call to type_mro_next -- so a
; lookup of depth d costs d function calls and d hash-and-probes.  Nothing
; about the answer changes between two lookups unless the class or one of its
; bases is written to, and tp_version already says exactly that: it is stamped
; fresh by type_refresh_attr_flags, which runs at class creation and from
; type_setattr and pushes its answer down every subclass.
;
; So the cache needs no invalidation of its own.  A stale entry fails the
; version compare and is simply overwritten; there is no list to walk when a
; class changes and no way to miss one.  Versions come from a single global
; counter, so an entry can never be matched by a different class that happens
; to reuse a freed address.
;
; A profile of an attribute-heavy object benchmark put 32% of its instructions
; in dict_lookup and 8% in type_mro_next, nearly all of it reached from this
; walk -- and that benchmark's classes carry a property, which sets
; TYPE_FLAG_MRO_HAS_DATA_DESCR and so forces the descriptor-first order on
; every attribute, not just the one that is a descriptor.
;
; Only a type that HAS a version is cached, which means heap types.  A static
; type reads zero there and keeps walking: its dict is filled during startup
; by methods/init.asm, in writes that go nowhere near type_setattr, so a
; version handed out before that finished would be a promise the tree does not
; keep.  Giving the builtins versions is worth doing and wants an explicit
; "startup is over" point to do it at.

%include "macros.inc"
%include "object.inc"

extern dict_get_mro
extern type_mro_next
extern obj_decref
extern ic_membarrier_ok
extern ic_read_quiesce

; TC_SLOTS, TC_MASK, TC_VERSION..TC_SHIFT live in src/include/object.inc.
TC_LOCK_CNT  equ 64             ; 64 cache-line-padded bucket locks
TC_LOCK_MASK equ TC_LOCK_CNT - 1
TC_LOCK_STRIDE equ 64

; Acquire/release the bucket lock for slot index in %1 (not rax/rdi).
; Preserves all registers; no-op while rt_threaded == 0.
%macro TC_LOCK_SLOT 1
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
    push rdi
    push rax
    mov rdi, %1
    and rdi, TC_LOCK_MASK
    shl rdi, 6
    lea rax, [rel type_cache_locks]
    add rdi, rax
    extern rt_mutex_lock_p
    call rt_mutex_lock_p
    pop rax
    pop rdi
%%skip:
%endmacro

%macro TC_UNLOCK_SLOT 1
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je %%skip
    push rdi
    push rax
    mov rdi, %1
    and rdi, TC_LOCK_MASK
    shl rdi, 6
    lea rax, [rel type_cache_locks]
    add rdi, rax
    extern rt_mutex_unlock_p
    call rt_mutex_unlock_p
    pop rax
    pop rdi
%%skip:
%endmacro

section .bss
alignb 64
global type_cache
type_cache: resb TC_SLOTS * TC_ENTRY
alignb 64
type_cache_locks: resb TC_LOCK_CNT * TC_LOCK_STRIDE

section .text

;; ============================================================================
;; type_cache_quiesce() -> nothing
;;
;; Barrier for type_setattr in free-threaded mode: after bumping tp_version,
;; acquire and release each of the 64 bucket locks so every concurrent reader
;; that observed the old version has finished INCREFing its cached value
;; before tp_dict mutation can DECREF/free the displaced entry.
;; ============================================================================
global type_cache_quiesce
DEF_FUNC type_cache_quiesce
    extern rt_threaded
    cmp byte [rel rt_threaded], 0
    je .tcq_done
    ; Drain lock-free asymmetric-RCU readers in type_lookup_cached first.
    cmp byte [rel ic_membarrier_ok], 0
    je .tcq_locks
    call ic_read_quiesce
.tcq_locks:
    push rbx
    push r12
    lea rbx, [rel type_cache_locks]
    xor r12d, r12d
.tcq_loop:
    cmp r12d, TC_LOCK_CNT
    jae .tcq_out
    mov rdi, rbx
    extern rt_mutex_lock_p
    call rt_mutex_lock_p
    mov rdi, rbx
    extern rt_mutex_unlock_p
    call rt_mutex_unlock_p
    add rbx, TC_LOCK_STRIDE
    inc r12d
    jmp .tcq_loop
.tcq_out:
    pop r12
    pop rbx
.tcq_done:
    leave
    ret
END_FUNC type_cache_quiesce

;; ============================================================================
;; type_cache_clear() -> nothing
;;
;; Empty every slot.  The cache is an invisible optimisation, so a test that
;; changes a class and asks whether the change took effect has to be able to
;; empty it -- test_type_cache and test_descr both call sys._clear_type_cache,
;; and there was no way to.
;;
;; TC_NAME is the one OWNED field, so it is released rather than just
;; overwritten; zeroing TC_VERSION is what makes a slot unused, and the rest
;; is never read once it is.
;; ============================================================================
DEF_FUNC type_cache_clear
    push rbx
    push r12
    lea rbx, [rel type_cache]
    xor r12d, r12d
.tcc_loop:
    cmp r12, TC_SLOTS
    jge .tcc_done
    TC_LOCK_SLOT r12
    mov rax, r12
    shl rax, TC_SHIFT
    add rax, rbx
    xor edi, edi
    cmp qword [rax + TC_VERSION], 0
    je .tcc_unlock
    inc qword [rax + TC_SEQ]            ; odd: writer active
    mov qword [rax + TC_VERSION], 0
    mov rdi, [rax + TC_NAME]
    mov qword [rax + TC_NAME], 0
    inc qword [rax + TC_SEQ]            ; even: stable
.tcc_unlock:
    TC_UNLOCK_SLOT r12
    test rdi, rdi
    jz .tcc_next
    call obj_decref
.tcc_next:
    inc r12
    jmp .tcc_loop
.tcc_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_cache_clear

;; ============================================================================
;; type_lookup_cached(rdi = a type, rsi = an interned name)
;;   -> rax = owned Value (0 = not found), rcx = the owner
;;
;; What the MRO walk it replaces returns: the value found in the first
;; tp_dict along the MRO that has the name, and the type whose dict that
;; was.  The reference is OWNED.
;;
;; A negative answer (rax = 0) is cached too.
;;
;; Fast single-threaded hit path runs bare (zero frame setup, zero stack
;; spills, single tp_version read) and tail-jumps to type_lookup_cached_slow
;; on misses, unversioned types, or when rt_threaded != 0.
;; ============================================================================
DEF_FUNC_BARE type_lookup_cached
    cmp byte [rel rt_threaded], 0
    jne .tlc_mt_fast
    mov eax, [rdi + PyTypeObject.tp_version]
    test eax, eax
    jz type_lookup_cached_slow

    ; slot = ((type >> 4) * 31 ^ (name >> 4)) & TC_MASK
    mov rcx, rdi
    shr rcx, 4
    mov rdx, rsi
    shr rdx, 4
    imul rcx, rcx, 31
    xor rcx, rdx
    and rcx, TC_MASK
    shl rcx, TC_SHIFT
    lea r8, [rel type_cache]
    add r8, rcx

    cmp [r8 + TC_VERSION], rax
    jne type_lookup_cached_slow
    cmp [r8 + TC_TYPE], rdi
    jne type_lookup_cached_slow
    cmp [r8 + TC_NAME], rsi
    jne type_lookup_cached_slow
    mov rax, [r8 + TC_VALUE]
    mov rcx, [r8 + TC_OWNER]
    INCREF_V rax, rdx
    ret

.tlc_mt_fast:
    ; Lock-free asymmetric-RCU + seqlock read path under Linux membarrier.
    ; Under HELGRIND (ic_membarrier_ok == 0), fall back to TC_LOCK_SLOT.
    cmp byte [rel ic_membarrier_ok], 0
    je type_lookup_cached_slow
    mov eax, [rdi + PyTypeObject.tp_version]
    test eax, eax
    jz type_lookup_cached_slow

    ; slot = ((type >> 4) * 31 ^ (name >> 4)) & TC_MASK
    mov rcx, rdi
    shr rcx, 4
    mov rdx, rsi
    shr rdx, 4
    imul rcx, rcx, 31
    xor rcx, rdx
    and rcx, TC_MASK
    shl rcx, TC_SHIFT
    lea r8, [rel type_cache]
    add r8, rcx

    ; Enter asymmetric-RCU read section (zero atomics; paired with
    ; type_cache_quiesce -> ic_read_quiesce via SYS_membarrier).
    inc dword [gs:ThreadState.ts_ic_active]
    mov r10, [r8 + TC_SEQ]
    test r10b, 1
    jnz .tlc_mt_miss                    ; writer in progress
    cmp [r8 + TC_VERSION], rax
    jne .tlc_mt_miss
    cmp [r8 + TC_TYPE], rdi
    jne .tlc_mt_miss
    cmp [r8 + TC_NAME], rsi
    jne .tlc_mt_miss
    mov r9, [r8 + TC_VALUE]
    mov r11, [r8 + TC_OWNER]
    ; Verify seqlock unchanged (x86-64 TSO guarantees load-load order) and
    ; tp_version still matches (type_setattr clears tp_version before quiesce).
    cmp [r8 + TC_SEQ], r10
    jne .tlc_mt_miss
    cmp [rdi + PyTypeObject.tp_version], eax
    jne .tlc_mt_miss
    INCREF_V r9, rdx                    ; preserve r9, r11 while ts_ic_active > 0
    dec dword [gs:ThreadState.ts_ic_active]
    mov rax, r9
    mov rcx, r11
    ret

.tlc_mt_miss:
    dec dword [gs:ThreadState.ts_ic_active]
    jmp type_lookup_cached_slow
END_FUNC type_lookup_cached

TLC_TYPE    equ 8
TLC_NAME    equ 16
TLC_SLOT    equ 24
TLC_VER     equ 32
TLC_OLDNAME equ 40              ; the name this fill displaces, to release
TLC_RESVAL  equ 48              ; the answer Value, across that release
TLC_RESOWN  equ 56
TLC_IDX     equ 64              ; slot index (0..TC_SLOTS-1) for bucket lock
TLC_FRAME   equ 72              ; 72 + 3 pushes = 96, 16-aligned

;; ============================================================================
;; type_lookup_cached_slow(rdi = a type, rsi = an interned name)
;;   -> rax = owned Value (0 = not found), rcx = the owner
;; Handles cache misses, unversioned types, and free-threaded lookups.
;; ============================================================================
DEF_FUNC_LOCAL type_lookup_cached_slow, TLC_FRAME
    push rbx
    push r12
    push r13

    mov rbx, rdi                        ; the type
    mov r12, rsi                        ; the name
    mov [rbp - TLC_TYPE], rdi
    mov [rbp - TLC_NAME], rsi

    ; Quick unversioned check, and in free-threaded mode bypass type_cache_locks
    ; for static immutable builtin types (their tp_dicts never mutate after init,
    ; so dict_get_mro_nolock is 100% lock-free and avoids bucket contention).
    mov rax, [rdi + PyTypeObject.tp_flags]
    cmp byte [rel rt_threaded], 0
    je .tlc_check_ver
    test rax, TYPE_FLAG_HEAPTYPE
    jz .tlc_walk_only
.tlc_check_ver:
    mov eax, [rdi + PyTypeObject.tp_version]
    test eax, eax
    jz .tlc_walk_only

    ; slot = (type >> 4) ^ (name >> 4), folded
    mov rcx, rdi
    shr rcx, 4
    mov rdx, rsi
    shr rdx, 4
    imul rcx, rcx, 31
    xor rcx, rdx
    and rcx, TC_MASK
    mov [rbp - TLC_IDX], rcx
    mov r8, rcx                         ; r8 = slot index
    shl rcx, TC_SHIFT
    lea r13, [rel type_cache]
    add r13, rcx
    mov [rbp - TLC_SLOT], r13

    ; Lock bucket, read live tp_version under lock, and test hit.
    TC_LOCK_SLOT r8
    mov eax, [rbx + PyTypeObject.tp_version]
    test eax, eax
    jz .tlc_unlock_walk_only
    mov [rbp - TLC_VER], rax

    cmp [r13 + TC_VERSION], rax
    jne .tlc_miss_unlock
    cmp [r13 + TC_TYPE], rbx
    jne .tlc_miss_unlock
    cmp [r13 + TC_NAME], r12
    jne .tlc_miss_unlock
    mov rax, [r13 + TC_VALUE]
    INCREF_V rax, rdx
    mov rcx, [r13 + TC_OWNER]
    TC_UNLOCK_SLOT r8
    jmp .tlc_out

.tlc_unlock_walk_only:
    TC_UNLOCK_SLOT r8
    jmp .tlc_walk_only

.tlc_miss_unlock:
    TC_UNLOCK_SLOT r8
    mov rdi, [rbp - TLC_TYPE]
    mov rsi, [rbp - TLC_NAME]
    call tc_walk                        ; rax = owned Value (or 0), rcx = owner
    mov [rbp - TLC_RESVAL], rax
    mov [rbp - TLC_RESOWN], rcx
    mov r13, [rbp - TLC_SLOT]
    mov r8, [rbp - TLC_IDX]
    mov qword [rbp - TLC_OLDNAME], 0

    ; Re-lock bucket and verify tp_version did not change during tc_walk.
    TC_LOCK_SLOT r8
    mov r9d, [rbx + PyTypeObject.tp_version]
    cmp r9, [rbp - TLC_VER]
    jne .tlc_skip_fill

    mov rax, [rbp - TLC_RESVAL]
    mov rcx, [rbp - TLC_RESOWN]
    inc qword [r13 + TC_SEQ]            ; odd: writer active (x86-64 TSO store-store)
    mov [r13 + TC_VALUE], rax
    mov [r13 + TC_OWNER], rcx
    mov [r13 + TC_TYPE], rbx

    mov r10, [r13 + TC_NAME]
    mov [rbp - TLC_OLDNAME], r10
    INCREF r12
    mov [r13 + TC_NAME], r12
    mov [r13 + TC_VERSION], r9
    inc qword [r13 + TC_SEQ]            ; even: stable snapshot published

.tlc_skip_fill:
    TC_UNLOCK_SLOT r8
    mov rdi, [rbp - TLC_OLDNAME]
    test rdi, rdi
    jz .tlc_filled
    call obj_decref
.tlc_filled:
    mov rax, [rbp - TLC_RESVAL]
    mov rcx, [rbp - TLC_RESOWN]
    jmp .tlc_out

.tlc_walk_only:
    mov rdi, [rbp - TLC_TYPE]
    mov rsi, [rbp - TLC_NAME]
    call tc_walk

.tlc_out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC type_lookup_cached_slow

;; ============================================================================
;; tc_walk(rdi = type, rsi = name) -> rax = owned Value (or 0), rcx = the owner
;;
;; Pins an owned reference to tp_mro when present so __bases__ mutation during
;; a dict key's __eq__ cannot switch or free the MRO mid-walk.
;; ============================================================================
TCW_ORIGIN equ 8
TCW_NAME   equ 16
TCW_MRO    equ 24
TCW_IDX    equ 32
TCW_FRAME  equ 48                       ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL tc_walk, TCW_FRAME
    push rbx
    push r12
    mov [rbp - TCW_ORIGIN], rdi
    mov [rbp - TCW_NAME], rsi
    mov r12, rsi
    mov rbx, rdi

    mov rdi, [rbx + PyTypeObject.tp_mro]
    test rdi, rdi
    jz .tcw_chain_loop
    mov [rbp - TCW_MRO], rdi
    extern obj_incref
    call obj_incref
    mov qword [rbp - TCW_IDX], 0
.tcw_mro_loop:
    mov rax, [rbp - TCW_MRO]
    mov rcx, [rbp - TCW_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jge .tcw_mro_miss
    inc qword [rbp - TCW_IDX]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rbx, [rdx + rcx*8]
    mov rdi, [rbx + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tcw_mro_loop
    mov rsi, r12
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tcw_mro_locked
    extern dict_get_mro_nolock
    call dict_get_mro_nolock
    jmp .tcw_mro_check
.tcw_mro_locked:
    call dict_get_mro
.tcw_mro_check:
    test rax, rax
    jz .tcw_mro_loop
    push rax
    sub rsp, 8
    mov rdi, [rbp - TCW_MRO]
    call obj_decref
    add rsp, 8
    pop rax
    mov rcx, rbx
    pop r12
    pop rbx
    leave
    ret
.tcw_mro_miss:
    mov rdi, [rbp - TCW_MRO]
    call obj_decref
    jmp .tcw_not_found

.tcw_chain_loop:
    test rbx, rbx
    jz .tcw_not_found
    mov rdi, [rbx + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .tcw_next
    mov rsi, r12
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .tcw_locked
    call dict_get_mro_nolock
    jmp .tcw_check
.tcw_locked:
    call dict_get_mro
.tcw_check:
    test rax, rax
    jnz .tcw_found
.tcw_next:
    mov rdi, [rbp - TCW_ORIGIN]
    mov rsi, rbx
    call type_mro_next
    mov rbx, rax
    jmp .tcw_chain_loop

.tcw_found:
    mov rcx, rbx                        ; the dict that answered
    pop r12
    pop rbx
    leave
    ret

.tcw_not_found:
    xor eax, eax
    xor ecx, ecx
    pop r12
    pop rbx
    leave
    ret
END_FUNC tc_walk
