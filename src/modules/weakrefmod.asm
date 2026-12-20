; weakrefmod.asm - the _weakref module
;
; weakref.py, _weakrefset.py and collections/__init__.py all import from here,
; so nothing downstream of collections could load without it: functools, enum,
; re, inspect, typing, dataclasses, copy.
;
; The references are real.  Rather than give every object a weakref list slot
; -- which would mean a new field in PyTypeObject and an edit to every static
; type table -- the links live in one side table keyed by the referent's
; address, and obj_dealloc consults it.  The table is empty in the common case
; and the check is one compare against a counter, so a program that never
; makes a weak reference pays nothing.
;
; The table owns its reference objects; a reference borrows its referent and
; has that pointer zeroed when the referent dies, before any callback runs.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"

extern str_type
extern dict_get
extern dict_get_str
extern dict_set_str
extern gc_alloc
extern gc_track
extern gc_dealloc
extern obj_incref
extern obj_decref
extern obj_hash
extern obj_richcompare
extern obj_richcompare_bool
extern type_is_subtype
extern hash_not_implemented
extern dict_new
extern dict_set
extern dict_del
extern dict_type
extern list_new
extern list_append
extern str_from_cstr_heap
extern str_new_heap
extern module_new
extern builtin_func_new
extern type_type
extern user_type_metatype
extern exc_metatype
extern func_type
extern builtin_func_type
extern builtin_method_type
extern method_type
extern gen_type
extern coro_type
extern async_gen_type
extern module_type
extern memoryview_type
extern code_type
extern file_type
extern io_bytesio_type
extern task_type
extern set_type
extern frozenset_type
extern deque_type
extern odict_type
extern int_type
extern float_type
extern tuple_type
extern bytes_type
extern set_exception
extern exc_TypeError_type
extern exc_ReferenceError_type
extern bool_true
extern bool_false
extern v_int_bias
extern obj_try_incref

%macro WR_LOCK 0
    RT_LOCK_GATED weakref_lock
%endmacro
%macro WR_UNLOCK 0
    RT_UNLOCK_GATED weakref_lock
%endmacro

WR_BLOOM_SIZE equ 2048
WR_BLOOM_MASK equ (WR_BLOOM_SIZE - 1)

section .bss
alignb 64
weakref_bucket_cnt: resd WR_BLOOM_SIZE

section .text

;; ============================================================================
;; weakref_reset_after_fork() -> nothing
;; Reset weakref_lock in a forked child.
;; ============================================================================
global weakref_reset_after_fork
DEF_FUNC_BARE weakref_reset_after_fork
    mov dword [rel weakref_lock], 0
    ret
END_FUNC weakref_reset_after_fork

;; ============================================================================
;; weakref_table_get() -> rax = the side table, creating it on first use
;; ============================================================================
DEF_FUNC_LOCAL weakref_table_get
    mov rax, [rel weakref_table]
    test rax, rax
    jnz .have
    call dict_new
    mov [rel weakref_table], rax
.have:
    leave
    ret
END_FUNC weakref_table_get

;; ============================================================================
;; weakref_chain(rdi = referent) -> rax = the list of references, or 0
;; ============================================================================
DEF_FUNC_LOCAL weakref_chain, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, rdi
    shr rax, 4
    and eax, WR_BLOOM_MASK
    lea rcx, [rel weakref_bucket_cnt]
    cmp dword [rcx + rax*4], 0
    je .none                    ; nothing in its bucket has an entry
    mov rax, [rel weakref_table]
    test rax, rax
    jz .none
    mov rdi, rax
    mov rsi, rbx
    add rsi, [rel v_int_bias]   ; a user address always fits an int immediate
    call dict_get_str
    test rax, rax
    jz .none
    ; Drop dict_get_str's extra ref under weakref_lock (table still owns >=1).
    push rax
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.none:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC weakref_chain

;; ============================================================================
;; weakref_slot_get(rdi = the referent, rsi = the name, unused) -> rax = Value
;;
;; __weakref__, which CPython answers from *tp_weaklistoffset: the HEAD of the
;; object's weak reference list, or None when there is none.  The links are in
;; the side table here rather than in a slot, and weakref_make keeps the chain
;; in CPython's order, so the head is entry zero.  The scan below still asks
;; for the first live callback-free entry, else the first live entry: an entry
;; whose count has reached zero is dying and not yet unlinked by ref_clear.
;;
;; Shaped as a tp_getattr because it is registered as a GS_NAMED getset on every
;; class that adds weak-referenceability; the name is not read.
;; ============================================================================
WSG_LIST  equ 8
WSG_FRAME equ 24            ; + 1 push = 32, 16-aligned
global weakref_slot_get
DEF_FUNC weakref_slot_get, WSG_FRAME
    push rbx
    V_TEST_PTR rdi, rax
    ja .wsg_none                ; an immediate has no weak references
    mov rbx, rdi
    WR_LOCK
    mov rdi, rbx
    call weakref_chain
    test rax, rax
    jz .wsg_none_unlock
    mov [rbp - WSG_LIST], rax
    ; Pass 1: prefer a live callback-free weakref (CPython's head).
    mov rcx, [rax + PyListObject.ob_size]
    mov rdx, [rax + PyListObject.ob_item]
    xor r8d, r8d
.wsg_pass1:
    cmp r8, rcx
    jge .wsg_pass2_init
    mov rbx, [rdx + r8*8]
    test rbx, rbx
    jz .wsg_p1_next
    cmp qword [rbx + PyWeakRefObject.wr_callback], 0
    jne .wsg_p1_next
    push rcx
    push rdx
    push r8
    sub rsp, 8
    mov rdi, rbx
    call obj_try_incref
    add rsp, 8
    pop r8
    pop rdx
    pop rcx
    test eax, eax
    jnz .wsg_found
.wsg_p1_next:
    inc r8
    jmp .wsg_pass1

.wsg_pass2_init:
    ; Pass 2: first live entry with any callback.
    mov rax, [rbp - WSG_LIST]
    mov rcx, [rax + PyListObject.ob_size]
    mov rdx, [rax + PyListObject.ob_item]
    xor r8d, r8d
.wsg_pass2:
    cmp r8, rcx
    jge .wsg_none_unlock
    mov rbx, [rdx + r8*8]
    test rbx, rbx
    jz .wsg_p2_next
    push rcx
    push rdx
    push r8
    sub rsp, 8
    mov rdi, rbx
    call obj_try_incref
    add rsp, 8
    pop r8
    pop rdx
    pop rcx
    test eax, eax
    jnz .wsg_found
.wsg_p2_next:
    inc r8
    jmp .wsg_pass2

.wsg_found:
    WR_UNLOCK
    mov rax, rbx
    pop rbx
    leave
    ret
.wsg_none_unlock:
    WR_UNLOCK
.wsg_none:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC weakref_slot_get

;; ============================================================================
;; weakref_detach_for(rdi = object about to be freed or collected)
;;   -> rax = owned PyListObject* of pinned weakrefs (wr_object cleared), or 0
;;
;; Pure leaf half of weakref_clear_for: acquires weakref_lock, pins live
;; weakrefs via obj_try_incref, clears wr_object, removes the weakref_table
;; entry, and unlocks.  Safe to call inside STW (never runs Python callbacks).
;; ============================================================================
WC_OBJ   equ 8
WC_LIST  equ 16
WC_IDX   equ 24
WC_EXC   equ 32
WC_GC    equ 40                 ; 1 when called from GC STW (skip cyclic trash wrs)
WC_KW    equ 48                 ; saved ThreadState.kw_names_pending across callback
WC_FRAME equ 48                 ; + 2 pushes = 64

;; weakref_detach_for_gc(rdi = obj) -> rax = WC_LIST or 0
global weakref_detach_for_gc
DEF_FUNC_BARE weakref_detach_for_gc
    mov esi, 1
    jmp weakref_detach_impl
END_FUNC weakref_detach_for_gc

;; weakref_detach_for(rdi = obj) -> rax = WC_LIST or 0
DEF_FUNC_BARE_LOCAL weakref_detach_for
    xor esi, esi
    jmp weakref_detach_impl
END_FUNC weakref_detach_for

;; weakref_detach_impl(rdi = obj, esi = from_gc) -> rax = WC_LIST or 0
DEF_FUNC_LOCAL weakref_detach_impl, WC_FRAME
    push rbx
    push r12
    ; Lock-free pre-filter: 99.9% of freed objects have no weakrefs in their
    ; hash bucket, avoiding global weakref_lock contention on every obj_dealloc.
    mov rax, rdi
    shr rax, 4
    and eax, WR_BLOOM_MASK
    lea rcx, [rel weakref_bucket_cnt]
    cmp dword [rcx + rax*4], 0
    je .wdf_fast_none

    mov [rbp - WC_OBJ], rdi
    mov [rbp - WC_GC], rsi

    ; When called outside GC STW, drain this thread's pending BRC merge queue
    ; first so any already-dead object owned by this thread that still holds a
    ; weakref to WC_OBJ (e.g. an exited Thread after join()) is finalized and
    ; unlinks its weakref before WC_OBJ fires callbacks.
    test esi, esi
    jnz .wdf_lock
    cmp qword [gs:ThreadState.ts_brc_len], 0
    je .wdf_lock
    extern brc_drain_if_safe
    call brc_drain_if_safe
.wdf_lock:
    WR_LOCK
    mov rdi, [rbp - WC_OBJ]
    call weakref_chain
    test rax, rax
    jz .wdf_none
    mov [rbp - WC_LIST], rax
    mov rdi, rax
    call obj_incref             ; hold it past the table entry going away

    mov rax, [rbp - WC_LIST]
    mov rbx, [rax + PyListObject.ob_size]
    mov r12, [rax + PyListObject.ob_item]
    xor ecx, ecx
.hold_loop:
    cmp rcx, rbx
    jge .hold_done
    mov rdi, [r12 + rcx*8]
    test rdi, rdi
    jz .hold_next
    ; If called from GC STW and this weakref itself is in the unreachable set,
    ; clear wr_object without scheduling its callback (Phase 5 ref_clear drops it).
    cmp qword [rbp - WC_GC], 0
    je .hold_pin
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .hold_pin
    test qword [rdi - GC_HEAD_SIZE + PyGC_Head.gc_prev], GC_PREV_MASK_COLLECTING
    jz .hold_pin
    mov qword [rdi + PyWeakRefObject.wr_object], 0
    mov qword [r12 + rcx*8], 0
    jmp .hold_next
.hold_pin:
    push rcx
    push rdi
    call obj_try_incref
    pop rdi
    pop rcx
    test eax, eax
    jz .hold_dying
    mov qword [rdi + PyWeakRefObject.wr_object], 0
    jmp .hold_next
.hold_dying:
    mov qword [r12 + rcx*8], 0
.hold_next:
    inc rcx
    jmp .hold_loop
.hold_done:

    mov rdi, [rel weakref_table]
    test rdi, rdi
    jz .no_entry
    mov rsi, [rbp - WC_OBJ]
    add rsi, [rel v_int_bias]
    call dict_del             ; err: an int key in a table of ints; its entry was found above
    mov rax, [rbp - WC_OBJ]
    shr rax, 4
    and eax, WR_BLOOM_MASK
    lea rcx, [rel weakref_bucket_cnt]
    lock dec dword [rcx + rax*4]
    mov rax, [rel weakref_table]
    mov rax, [rax + PyDictObject.ob_size]
    mov [rel weakref_live], rax
.no_entry:
    WR_UNLOCK
    mov rax, [rbp - WC_LIST]
    pop r12
    pop rbx
    leave
    ret
.wdf_none:
    WR_UNLOCK
.wdf_fast_none:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC weakref_detach_impl

;; ============================================================================
;; weakref_run_callbacks(rdi = WC_LIST from weakref_detach_for) -> nothing
;;
;; Invokes each weakref's callback strictly outside weakref_lock and STW,
;; then releases every pinned weakref and the list itself.
;; ============================================================================
global weakref_run_callbacks
DEF_FUNC weakref_run_callbacks, WC_FRAME
    push rbx
    push r12
    test rdi, rdi
    jz .wrc_done
    mov [rbp - WC_LIST], rdi
    ; Invoke callbacks from the head of the chain, as CPython's
    ; PyObject_ClearWeakRefs does.  weakref_make keeps CPython's order, so
    ; callback references run newest first.
    mov qword [rbp - WC_IDX], 0
.cb_loop:
    mov rcx, [rbp - WC_IDX]
    mov rax, [rbp - WC_LIST]
    cmp rcx, [rax + PyListObject.ob_size]
    jge .cb_done
    lea rdx, [rcx + 1]
    mov [rbp - WC_IDX], rdx
    mov rdx, [rax + PyListObject.ob_item]
    mov rbx, [rdx + rcx*8]
    test rbx, rbx
    jz .cb_loop
    RT_LOCK_GATED weakref_lock
    mov r12, [rbx + PyWeakRefObject.wr_callback]
    mov qword [rbx + PyWeakRefObject.wr_callback], 0
    RT_UNLOCK_GATED weakref_lock
    test r12, r12
    jz .cb_loop
    DUNDER_EXC_SAVE [rbp - WC_EXC]
    mov qword [gs:ThreadState.current_exception], 0
    mov rcx, [gs:ThreadState.kw_names_pending]
    mov [rbp - WC_KW], rcx
    mov qword [gs:ThreadState.kw_names_pending], 0
    INCREF rbx
    ; ref() takes any object for a callback; one that cannot be called is
    ; reported when the time comes to call it.
    V_TEST_PTR r12, rax
    ja .cb_uncallable
    mov rax, [r12 + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jnz .cb_call
.cb_uncallable:
    mov rsi, r12
    CSTRING rdi, `'\x01' object is not callable`
    extern set_type_error_with_name
    call set_type_error_with_name
    jmp .cb_no_result
.cb_call:
    sub rsp, 16
    mov [rsp], rbx
    mov rdi, r12
    mov rsi, rsp
    mov edx, 1
    call rax
    add rsp, 16
    XDECREF_V rax, rdx
.cb_no_result:
    mov rdi, rbx
    call obj_decref
    mov rdi, [gs:ThreadState.current_exception]
    mov rax, [rbp - WC_EXC]
    mov [gs:ThreadState.current_exception], rax
    test rdi, rdi
    jz .cb_restore_kw
    push rdi
    sub rsp, 8
    mov rsi, r12
    extern traceback_print_unraisable
    call traceback_print_unraisable
    add rsp, 8
    pop rdi
    call obj_decref
.cb_restore_kw:
    mov rax, [rbp - WC_KW]
    mov [gs:ThreadState.kw_names_pending], rax
.cb_drop_cb:
    mov rdi, r12
    DECREF_V rdi, rcx
    jmp .cb_loop

.cb_done:
    mov rax, [rbp - WC_LIST]
    mov rbx, [rax + PyListObject.ob_size]
    xor r12d, r12d
.rel_loop:
    cmp r12, rbx
    jge .rel_done
    mov rax, [rbp - WC_LIST]
    mov rax, [rax + PyListObject.ob_item]
    mov rdi, [rax + r12*8]
    test rdi, rdi
    jz .rel_next
    mov qword [rax + r12*8], 0
    call obj_decref
.rel_next:
    inc r12
    jmp .rel_loop
.rel_done:
    mov rdi, [rbp - WC_LIST]
    call obj_decref
.wrc_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC weakref_run_callbacks

;; ============================================================================
;; weakref_clear_for(rdi = object about to be freed) -> nothing
;; ============================================================================
DEF_FUNC weakref_clear_for
    call weakref_detach_for
    test rax, rax
    jz .wcf_done
    mov rdi, rax
    call weakref_run_callbacks
.wcf_done:
    leave
    ret
END_FUNC weakref_clear_for

;; ============================================================================
;; weakref_make(rdi = type, rsi = referent, rdx = callback or 0) -> rax = ref
;; ============================================================================
WM_TYPE  equ 8
WM_OBJ   equ 16
WM_CB    equ 24
WM_REF   equ 32
WM_S1     equ 64            ; spill slots, by nesting depth
WM_S2     equ 72
WM_S3     equ 80
WM_S4     equ 88
WM_FRAME  equ 88            ; 56 + 32 slots, + 1 push = 96, 16-aligned
;; weakref_make_shared(rdi = the referent) -> rax = the shared weakref, or 0.
;; The no-callback form, which is the one that is shared, reached by name for
;; a caller that wants what a set can hold on a class's behalf.
global weakref_make_shared
DEF_FUNC weakref_make_shared
    mov rsi, rdi
    lea rdi, [rel weakref_type]
    xor edx, edx
    call weakref_make
    leave
    ret
END_FUNC weakref_make_shared

;; weakref_make(rdi = type, rsi = referent, rdx = callback or 0) -> rax = PyWeakRefObject*
DEF_FUNC_LOCAL weakref_make, WM_FRAME
    push rbx
    mov [rbp - WM_TYPE], rdi
    mov [rbp - WM_OBJ], rsi
    mov [rbp - WM_CB], rdx

    ; Without a callback, exact weakref/proxy types are shared so
    ; `ref(x) is ref(x)`.  Subclasses are never deduplicated (matching CPython).
    test rdx, rdx
    jnz .fresh
    lea rcx, [rel weakref_type]
    cmp rdi, rcx
    je .reuse_try
    lea rcx, [rel proxy_type]
    cmp rdi, rcx
    je .reuse_try
    lea rcx, [rel callableproxy_type]
    cmp rdi, rcx
    jne .fresh
.reuse_try:
    WR_LOCK
    mov rdi, [rbp - WM_OBJ]
    call weakref_chain
    test rax, rax
    jz .reuse_unlock
    mov rcx, [rax + PyListObject.ob_size]
    mov rdx, [rax + PyListObject.ob_item]
    xor r8d, r8d
.reuse_scan:
    cmp r8, rcx
    jge .reuse_unlock
    mov rbx, [rdx + r8*8]
    test rbx, rbx
    jz .reuse_next
    cmp qword [rbx + PyWeakRefObject.wr_callback], 0
    jne .reuse_next
    mov rax, [rbx + PyObject.ob_type]
    cmp rax, [rbp - WM_TYPE]
    jne .reuse_next
    mov [rbp - WM_S1], rcx
    mov [rbp - WM_S2], rdx
    mov [rbp - WM_S3], r8
    mov rdi, rbx
    call obj_try_incref
    mov r8, [rbp - WM_S3]
    mov rdx, [rbp - WM_S2]
    mov rcx, [rbp - WM_S1]
    test eax, eax
    jz .reuse_next
    WR_UNLOCK
    mov rax, rbx
    pop rbx
    leave
    ret
.reuse_next:
    inc r8
    jmp .reuse_scan
.reuse_unlock:
    WR_UNLOCK

.fresh:
    ; A SUBCLASS is a heaptype: it carries TYPE_FLAG_HAVE_GC, so its instance
    ; has to come from gc_alloc and be tracked, and its body -- the instance
    ; dict and any __slots__ past our fields -- has to be zeroed before the
    ; collector can see it.  builtin_sub_alloc is what every other builtin
    ; subclass is built by and does all three.  ap_malloc here handed
    ; gc_dealloc a pointer sixteen bytes short of the block, and the first
    ; weakref.KeyedRef ever built corrupted the heap.
    mov rdi, [rbp - WM_TYPE]
    IS_TYPE rdi, weakref_type
    je .fresh_exact
    IS_TYPE rdi, proxy_type
    je .fresh_exact
    IS_TYPE rdi, callableproxy_type
    je .fresh_exact
    extern builtin_sub_alloc
    call builtin_sub_alloc      ; refcnt, ob_type, the type's reference, zeroed
    mov rbx, rax
    jmp .fields

.fresh_exact:
    mov rdi, [rdi + PyTypeObject.tp_basicsize]
    cmp rdi, PyWeakRefObject_size
    jae .size_ok
    mov edi, PyWeakRefObject_size
.size_ok:
    mov rsi, [rbp - WM_TYPE]
    call gc_alloc
    mov rbx, rax
    mov rax, [rbp - WM_TYPE]
    INCREF rax

.fields:
    mov rax, [rbp - WM_OBJ]
    mov [rbx + PyWeakRefObject.wr_object], rax
    mov rax, [rbp - WM_CB]
    mov [rbx + PyWeakRefObject.wr_callback], rax
    INCREF_V rax, rcx           ; any Value at all, or 0
    mov qword [rbx + PyWeakRefObject.wr_hash], -1

    ; A subclass may have an instance dict beyond our fields; zero it.
    mov rax, [rbp - WM_TYPE]
    mov rcx, [rax + PyTypeObject.tp_dictoffset]
    test rcx, rcx
    jz .no_dict
    mov qword [rbx + rcx], 0
.no_dict:

    ; Register in the side table under weakref_lock.
    WR_LOCK
    ; If callback-free exact weakref/proxy, re-check in case another thread raced.
    cmp qword [rbp - WM_CB], 0
    jne .reg_insert
    mov rax, [rbp - WM_TYPE]
    IS_TYPE rax, weakref_type
    je .reg_recheck_start
    IS_TYPE rax, proxy_type
    je .reg_recheck_start
    IS_TYPE rax, callableproxy_type
    jne .reg_insert
.reg_recheck_start:
    mov rdi, [rbp - WM_OBJ]
    call weakref_chain
    test rax, rax
    jz .reg_insert
    mov rcx, [rax + PyListObject.ob_size]
    mov rdx, [rax + PyListObject.ob_item]
    xor r8d, r8d
.reg_recheck:
    cmp r8, rcx
    jge .reg_insert
    mov rdi, [rdx + r8*8]
    test rdi, rdi
    jz .reg_recheck_next
    cmp qword [rdi + PyWeakRefObject.wr_callback], 0
    jne .reg_recheck_next
    mov r9, [rdi + PyObject.ob_type]
    cmp r9, [rbp - WM_TYPE]
    jne .reg_recheck_next
    mov [rbp - WM_S1], rcx
    mov [rbp - WM_S2], rdx
    mov [rbp - WM_S3], r8
    mov [rbp - WM_S4], rdi
    call obj_try_incref
    mov rdi, [rbp - WM_S4]
    mov r8, [rbp - WM_S3]
    mov rdx, [rbp - WM_S2]
    mov rcx, [rbp - WM_S1]
    test eax, eax
    jz .reg_recheck_next
    ; Another thread won the race: drop our unused allocation outside lock.
    mov qword [rbx + PyWeakRefObject.wr_object], 0
    mov [rbp - WM_S1], rdi
    WR_UNLOCK
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - WM_S1]
    pop rbx
    leave
    ret
.reg_recheck_next:
    inc r8
    jmp .reg_recheck

.reg_insert:
    call weakref_table_get
    mov [rbp - WM_REF], rax
    mov rdi, [rbp - WM_OBJ]
    call weakref_chain
    test rax, rax
    jnz .have_chain
    ; Mark referent's type so obj_dealloc knows instances may have weakrefs.
    mov rcx, [rbp - WM_OBJ]
    mov rcx, [rcx + PyObject.ob_type]
    lock or qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_WEAKREF
    xor edi, edi
    extern list_new_untracked
    call list_new_untracked
    mov [rbp - WM_S1], rax
    mov rdi, [rbp - WM_REF]
    mov rsi, [rbp - WM_OBJ]
    add rsi, [rel v_int_bias]
    mov rdx, [rbp - WM_S1]
    call dict_set_str
    mov rax, [rbp - WM_OBJ]
    shr rax, 4
    and eax, WR_BLOOM_MASK
    lea rcx, [rel weakref_bucket_cnt]
    lock inc dword [rcx + rax*4]
    mov rax, [rbp - WM_S1]
    mov [rbp - WM_S1], rax
    mov rdi, rax
    call obj_decref             ; the table holds it now (refcnt >= 2)
    mov rax, [rbp - WM_S1]
.have_chain:
    mov [rbp - WM_S1], rax
    mov rdi, rax
    mov rsi, rbx
    call list_append          ; err: a chain lives in the side table and is never handed to Python
    mov rdi, rbx
    call obj_decref             ; undo list_append's ref (refcnt >= 2)

    ; Move the new reference from the tail to CPython's position.  The chain
    ; starts with the "basic" references -- the callback-free exact ref, then
    ; the callback-free proxy -- and everything else goes right after them,
    ; newest first.  getweakrefs() and __weakref__ read this order.
    mov rax, [rbp - WM_S1]
    mov rdx, [rax + PyListObject.ob_item]   ; append may have moved it
    mov rcx, [rax + PyListObject.ob_size]
    dec rcx                     ; rcx = the new entry's index = old length
    xor r8d, r8d                ; r8 = its destination
    xor r10d, r10d              ; r10 = 1 when it is the basic proxy
    cmp qword [rbp - WM_CB], 0
    jne .pos_scan
    mov r9, [rbp - WM_TYPE]
    IS_TYPE r9, weakref_type
    je .pos_have                ; the basic ref is the head
    IS_TYPE r9, proxy_type
    je .pos_basic_proxy
    IS_TYPE r9, callableproxy_type
    jne .pos_scan
.pos_basic_proxy:
    mov r10d, 1
.pos_scan:
    test rcx, rcx
    jz .pos_have
    mov r9, [rdx]
    cmp qword [r9 + PyWeakRefObject.wr_callback], 0
    jne .pos_have
    IS_OBJ_TYPE r9, weakref_type
    jne .pos_after_ref
    mov r8d, 1                  ; after the basic ref
.pos_after_ref:
    test r10d, r10d
    jnz .pos_have               ; the basic proxy goes right after the ref
    cmp r8, rcx
    jae .pos_have
    mov r9, [rdx + r8*8]
    cmp qword [r9 + PyWeakRefObject.wr_callback], 0
    jne .pos_have
    IS_OBJ_TYPE r9, proxy_type
    je .pos_after_proxy
    IS_OBJ_TYPE r9, callableproxy_type
    jne .pos_have
.pos_after_proxy:
    inc r8                      ; and after the basic proxy
.pos_have:
    cmp rcx, r8
    jbe .pos_placed
    mov r9, [rdx + rcx*8 - 8]
    mov [rdx + rcx*8], r9
    dec rcx
    jmp .pos_have
.pos_placed:
    mov [rdx + r8*8], rbx

    mov rax, [rel weakref_table]
    mov rax, [rax + PyDictObject.ob_size]
    mov [rel weakref_live], rax
    WR_UNLOCK

    ; Track with GC outside WR_LOCK (gc_track may trigger collection).
    mov rdi, rbx
    call gc_track

    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC weakref_make

;; ============================================================================
;; ref_dealloc(rdi = PyWeakRefObject *self) -> void
;; ref_dealloc / ref_call / ref_repr / ref_hash / ref_richcompare
;; ============================================================================
DEF_FUNC_LOCAL ref_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    call ref_clear              ; the chain slot and the callback
    mov rdi, [rbx + PyObject.ob_type]
    test rdi, rdi
    jz .free
    call obj_decref
.free:
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC ref_dealloc

;; ref_deref(rdi = PyWeakRefObject *self) -> rax = referent Value or None Value
;; Calling a reference yields an owned referent (via obj_try_incref under
;; weakref_lock), or None once it is gone or dying.
DEF_FUNC ref_deref, 8               ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    WR_LOCK
    mov rax, [rbx + PyWeakRefObject.wr_object]
    test rax, rax
    jz .dead_unlock
    mov rbx, rax
    mov rdi, rax
    call obj_try_incref
    test eax, eax
    jz .dead_unlock
    WR_UNLOCK
    mov rax, rbx
    pop rbx
    leave
    ret
.dead_unlock:
    WR_UNLOCK
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC ref_deref

;; ============================================================================
;; wr_repr_build(rdi = the reference, rsi = its referent, owned, or 0 when it is
;;   dead, edx = 1 for a proxy) -> rax = PyStrObject*
;;
;;   <weakref at 0x..; to 'T' at 0x.. (name)>     name: the referent's __name__
;;   <weakref at 0x..; dead>                      looked up on its type, if a str
;;   <weakproxy at 0x.. to T at 0x..>             None stands in for a dead one
;;
;; Releases the referent.
;; ============================================================================
extern ap_strlen
extern ap_memcpy
extern ap_malloc
extern ap_free
extern dunder_lookup
extern dunder_bind
extern rbt_append_cstr
extern obj_repr_address
extern none_singleton
WRB_SELF  equ 8
WRB_OBJ   equ 16
WRB_PROXY equ 24
WRB_NAME  equ 32            ; owned str, or 0
WRB_TNLEN equ 40
WRB_BUF   equ 48
WRB_EXC   equ 56
WRB_FIXED equ 160           ; the text around the two names, addresses included
WRB_FRAME equ 72            ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL wr_repr_build, WRB_FRAME
    push rbx
    mov [rbp - WRB_SELF], rdi
    mov [rbp - WRB_PROXY], rdx
    mov qword [rbp - WRB_NAME], 0
    mov qword [rbp - WRB_TNLEN], 0
    test rsi, rsi
    jnz .wrb_have_obj
    test edx, edx
    jz .wrb_have_obj
    LOAD_NONE rsi
    INCREF rsi
.wrb_have_obj:
    mov [rbp - WRB_OBJ], rsi
    test rsi, rsi
    jz .wrb_measured
    mov rdi, [rsi + PyObject.ob_type]
    mov rdi, [rdi + PyTypeObject.tp_name]
    call ap_strlen
    mov [rbp - WRB_TNLEN], rax
    cmp qword [rbp - WRB_PROXY], 0
    jne .wrb_measured

    ; __name__ is for decoration: one that is missing, raises or is not a str
    ; is left out.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - WRB_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, [rbp - WRB_OBJ]
    mov rdi, [rdi + PyObject.ob_type]
    CSTRING rsi, "__name__"
    call dunder_lookup
    V_TEST_PTR rax, rcx
    ja .wrb_name_done           ; absent, or a number
    mov rdi, rax
    mov rsi, [rbp - WRB_OBJ]
    call dunder_bind            ; err: edx = 2, rax = 0, cleared just below
    ERR_NULL .wrb_name_done
    V_TEST_PTR rax, rcx
    ja .wrb_name_done           ; a number owns nothing worth releasing here
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .wrb_name_str
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .wrb_name_str
    mov rdi, rax
    call obj_decref
    jmp .wrb_name_done
.wrb_name_str:
    mov [rbp - WRB_NAME], rax
.wrb_name_done:
    mov rdi, [gs:ThreadState.current_exception]
    mov rax, [rbp - WRB_EXC]
    mov [gs:ThreadState.current_exception], rax
    test rdi, rdi
    jz .wrb_measured
    call obj_decref

.wrb_measured:
    mov rdi, [rbp - WRB_TNLEN]
    mov rax, [rbp - WRB_NAME]
    test rax, rax
    jz .wrb_sized
    add rdi, [rax + PyStrObject.ob_size]
.wrb_sized:
    add rdi, WRB_FIXED
    call ap_malloc
    mov [rbp - WRB_BUF], rax

    mov rdi, rax
    CSTRING rsi, "<weakref"
    CSTRING rax, "<weakproxy"
    cmp qword [rbp - WRB_PROXY], 0
    cmovne rsi, rax
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - WRB_SELF]
    call obj_repr_address       ; ends in '>', which each form below replaces
    lea rdi, [rax - 1]
    CSTRING rsi, " to "
    cmp qword [rbp - WRB_PROXY], 0
    jne .wrb_lead
    CSTRING rsi, "; dead>"
    cmp qword [rbp - WRB_OBJ], 0
    je .wrb_lead
    CSTRING rsi, "; to '"
.wrb_lead:
    call rbt_append_cstr
    mov rbx, rax
    cmp qword [rbp - WRB_OBJ], 0
    je .wrb_finish

    mov rsi, [rbp - WRB_OBJ]
    mov rsi, [rsi + PyObject.ob_type]
    mov rsi, [rsi + PyTypeObject.tp_name]
    mov rdi, rbx
    mov rdx, [rbp - WRB_TNLEN]
    call ap_memcpy
    add rbx, [rbp - WRB_TNLEN]
    cmp qword [rbp - WRB_PROXY], 0
    jne .wrb_address
    mov byte [rbx], 0x27        ; a closing quote
    inc rbx
.wrb_address:
    mov rdi, rbx
    mov rsi, [rbp - WRB_OBJ]
    call obj_repr_address
    mov rbx, rax
    cmp qword [rbp - WRB_NAME], 0
    je .wrb_finish
    lea rdi, [rbx - 1]
    CSTRING rsi, " ("
    call rbt_append_cstr
    mov rbx, rax
    mov rsi, [rbp - WRB_NAME]
    mov rdx, [rsi + PyStrObject.ob_size]
    lea rsi, [rsi + PyStrObject.data]
    mov rdi, rbx
    call ap_memcpy
    mov rax, [rbp - WRB_NAME]
    add rbx, [rax + PyStrObject.ob_size]
    mov word [rbx], ")>"
    add rbx, 2

.wrb_finish:
    mov rdi, [rbp - WRB_BUF]
    mov rsi, rbx
    sub rsi, rdi
    call str_new_heap
    mov rbx, rax
    mov rdi, [rbp - WRB_BUF]
    call ap_free
    mov rdi, [rbp - WRB_NAME]
    test rdi, rdi
    jz .wrb_no_name
    call obj_decref
.wrb_no_name:
    mov rdi, [rbp - WRB_OBJ]
    test rdi, rdi
    jz .wrb_out
    call obj_decref
.wrb_out:
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC wr_repr_build

;; wr_referent_or_null(rdi = a reference or proxy) -> rax = OWNED referent, or 0
;; when it is dead; nothing is raised
DEF_FUNC_LOCAL wr_referent_or_null, 8   ; + 1 push = 16, 16-aligned
    push rbx
    WR_LOCK
    mov rbx, [rdi + PyWeakRefObject.wr_object]
    test rbx, rbx
    jz .wron_out
    mov rdi, rbx
    call obj_try_incref
    test eax, eax
    jnz .wron_out
    xor ebx, ebx
.wron_out:
    WR_UNLOCK
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC wr_referent_or_null

;; ref_repr(rdi = PyWeakRefObject *self) -> rax = PyStrObject*
DEF_FUNC_LOCAL ref_repr, 8              ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call wr_referent_or_null
    mov rsi, rax
    mov rdi, rbx
    xor edx, edx
    call wr_repr_build
    pop rbx
    leave
    ret
END_FUNC ref_repr

;; ref_hash(rdi = PyWeakRefObject *self) -> rax = hash int64, or -1 on error
;; A live reference hashes as its referent and caches the result, so it keeps
;; the same hash after the referent dies.
DEF_FUNC_LOCAL ref_hash
    push rbx
    push r12
    mov rbx, rdi
    mov rax, [rbx + PyWeakRefObject.wr_hash]
    cmp rax, -1
    jne .cached
    WR_LOCK
    mov r12, [rbx + PyWeakRefObject.wr_object]
    test r12, r12
    jz .dead_unlock
    mov rdi, r12
    call obj_try_incref
    test eax, eax
    jz .dead_unlock
    WR_UNLOCK
    mov rdi, r12
    call obj_hash               ; err: a -1 is stored as "not cached" and handed up
    mov [rbx + PyWeakRefObject.wr_hash], rax
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rax
.cached:
    pop r12
    pop rbx
    leave
    ret
.dead_unlock:
    WR_UNLOCK
.dead:
    SET_EXC exc_TypeError_type, "weak object has gone away"
    mov rax, -1                 ; tp_hash: -1 with the exception pending
    pop r12
    pop rbx
    leave
    ret
END_FUNC ref_hash

;; ref_richcompare(rdi = self, rsi = other, edx = op) -> rax = bool or NotImplemented Value
;; Two live references compare as their referents do; a dead one only ever
;; equals itself.
RC_SELF  equ 8
RC_OTHER equ 16
RC_OP    equ 24
RC_O1    equ 32
RC_O2    equ 40
RC_FRAME equ 48             ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL ref_richcompare, RC_FRAME
    push rbx
    push r12
    mov [rbp - RC_SELF], rdi
    mov [rbp - RC_OTHER], rsi
    mov [rbp - RC_OP], rdx
    cmp edx, CMP_EQ
    je .eq_or_ne
    cmp edx, CMP_NE
    je .eq_or_ne
    ; Ordering ops are not supported: signal NotImplemented via NULL.
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.eq_or_ne:
    V_TEST_PTR rsi, rax
    ja .rc_notimpl
    mov rdi, [rsi + PyObject.ob_type]
    lea rsi, [rel weakref_type]
    cmp rdi, rsi
    je .rc_both_refs
    call type_is_subtype
    test eax, eax
    jz .rc_notimpl
.rc_both_refs:

    mov qword [rbp - RC_O1], 0
    mov qword [rbp - RC_O2], 0
    WR_LOCK
    mov rax, [rbp - RC_SELF]
    mov rbx, [rax + PyWeakRefObject.wr_object]
    test rbx, rbx
    jz .rc_unlock
    mov rdi, rbx
    call obj_try_incref
    test eax, eax
    jz .rc_unlock
    mov [rbp - RC_O1], rbx
    mov rax, [rbp - RC_OTHER]
    mov r12, [rax + PyWeakRefObject.wr_object]
    test r12, r12
    jz .rc_unlock
    mov rdi, r12
    call obj_try_incref
    test eax, eax
    jz .rc_unlock
    mov [rbp - RC_O2], r12
.rc_unlock:
    WR_UNLOCK

    mov rdi, [rbp - RC_O1]
    mov rsi, [rbp - RC_O2]
    test rdi, rdi
    jz .rc_release_ident
    test rsi, rsi
    jz .rc_release_ident
    mov rdx, [rbp - RC_OP]
    call obj_richcompare        ; err: 0 with exception pending returned directly
    mov rbx, rax
    mov rdi, [rbp - RC_O1]
    call obj_decref
    mov rdi, [rbp - RC_O2]
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.rc_notimpl:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.rc_release_ident:
    mov rdi, [rbp - RC_O1]
    test rdi, rdi
    jz .rc_rel2
    call obj_decref
.rc_rel2:
    mov rdi, [rbp - RC_O2]
    test rdi, rdi
    jz .by_identity
    call obj_decref
.by_identity:
    mov rax, [rbp - RC_SELF]
    cmp rax, [rbp - RC_OTHER]
    jne .not_equal
.equal:
    cmp qword [rbp - RC_OP], CMP_EQ
    je .true
    jmp .false
.not_equal:
    cmp qword [rbp - RC_OP], CMP_EQ
    je .false
.true:
    lea rax, [rel bool_true]
    jmp .out_ptr
.false:
    lea rax, [rel bool_false]
.out_ptr:
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC ref_richcompare

;; ============================================================================
;; ref(object[, callback]) -- tp_new for ReferenceType and its subclasses
;; ============================================================================

;; ============================================================================
;; weakref_check_referent(rdi = the referent Value) -> rax = the object
;; Fails: 0
;;
;; CPython refuses a weak reference to most builtin types: `weakref.ref([])`
;; is a TypeError, not a reference.  That is what a zero tp_weaklistoffset
;; means, and it is load-bearing -- WeakValueDictionary relies on the refusal
;; to reject a value it could never observe dying.  Every one of them was
;; accepted here, so the failure surfaced much later, as a dictionary that
;; quietly never dropped anything.
;;
;; The links live in a side table rather than in a per-object slot (see the
;; file header), so there is no offset to test.  This answers the same
;; question from the type instead.
;; ============================================================================
DEF_FUNC_LOCAL weakref_check_referent, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    ; An immediate is an int or a float, and CPython refuses both -- but it
    ; names the type, so resolve it rather than falling into a generic
    ; message.
    V_IS_INT rdi, rax
    jae .wcr_refuse_int
    V_IS_FLOAT rdi, rax
    jb .wcr_refuse_float
    test rdi, rdi
    jz .wcr_refuse_null
    mov rbx, rdi
    mov rdi, [rdi + PyObject.ob_type]
    call weakref_referenceable
    test eax, eax
    jz .wcr_refuse
    mov rax, rbx
    pop rbx
    leave
    ret
.wcr_refuse:
    mov rsi, [rbx + PyObject.ob_type]
    jmp .wcr_raise
.wcr_refuse_int:
    lea rsi, [rel int_type]
    jmp .wcr_raise
.wcr_refuse_float:
    lea rsi, [rel float_type]
    jmp .wcr_raise
.wcr_refuse_null:
    xor esi, esi
.wcr_raise:
    lea rdi, [rel wcr_message]
    extern set_type_error_with_typename
    call set_type_error_with_typename
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC weakref_check_referent

section .rodata
wcr_message: db "cannot create weak reference to '", 1, "' object", 0

;; The static types CPython gives a weaklist slot.  Everything else static --
;; int, str, list, dict, tuple, the iterators, the descriptors, the exception
;; types -- refuses, and so does `object` itself.
align 8
weakref_allowed_types:
    dq deque_type
    extern itertools__tee_type
    dq itertools__tee_type
    dq odict_type
    dq set_type
    dq frozenset_type
    dq type_type
    dq user_type_metatype
    dq exc_metatype
    dq func_type
    dq builtin_func_type
    dq builtin_method_type
    dq method_type
    dq gen_type
    dq coro_type
    dq async_gen_type
    dq module_type
    dq memoryview_type
    dq code_type
    dq file_type
    dq io_bytesio_type
extern array_type
    dq array_type
extern pycontext_type
    dq pycontext_type
extern partial_type
    dq partial_type
extern lru_cache_type
    dq lru_cache_type
extern simplequeue_type
    dq simplequeue_type
extern et_element_type
    dq et_element_type
extern sre_pattern_type
    dq sre_pattern_type
extern generic_alias_type
    dq generic_alias_type
extern picklebuf_type
    dq picklebuf_type
extern struct_type
    dq struct_type
extern zoneinfo_type
    dq zoneinfo_type
extern thread_lock_type
    dq thread_lock_type
extern thread_rlock_type
    dq thread_rlock_type
extern thread_local_type
    dq thread_local_type
extern thread_localdummy_type
    dq thread_localdummy_type
    dq task_type
    dq 0

;; The three whose instances keep their value inline and variable-sized.  A
;; heaptype over one of them cannot be given a weaklist word at a fixed
;; offset, so CPython does not, and `class I(int): pass` is not
;; weak-referenceable even though `class L(list): pass` is.
align 8
weakref_varsize_types:
    dq int_type
    dq tuple_type
    dq bytes_type
    dq 0
section .text

;; ============================================================================
;; weakref_referenceable(rdi = a type) -> eax = 1 when its instances can be
;;                                        weakly referenced
;;
;; CPython's rule, which lives in type_new_set_attrs: a heaptype is given a
;; __weakref__ word unless it declares __slots__ without naming it, or its
;; layout base keeps its value inline and variable-sized.  Once any level in
;; the chain has the word, every type below it inherits one.
;; ============================================================================
WRR_ADDS  equ 8
WRR_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC weakref_referenceable, WRR_FRAME
    push rbx
    mov rbx, rdi

    ; A __weakref__ named in __slots__ settles it, at any level.
    lea rsi, [rel wrr_weakref_name]
    extern dunder_exists
    call dunder_exists
    test eax, eax
    jnz .wrr_yes

    ; Walk down to the first static ancestor, noting whether any heaptype on
    ; the way would have been given the word.
    mov qword [rbp - WRR_ADDS], 0
.wrr_walk:
    test rbx, rbx
    jz .wrr_from_adds
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .wrr_static
    ; DECLARED __slots__, not HAS_SLOTS.  The latter means "this class has no
    ; instance dict", which a __slots__ naming '__dict__' leaves clear -- so
    ; such a class read as slot-free here and its instances were
    ; weak-referenceable, where CPython refuses them: naming '__dict__' does not
    ; excuse a __slots__ from suppressing the weakref word.
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_DECLARED_SLOTS
    jnz .wrr_next
    mov qword [rbp - WRR_ADDS], 1
.wrr_next:
    mov rbx, [rbx + PyTypeObject.tp_base]
    jmp .wrr_walk

.wrr_static:
    lea rcx, [rel weakref_allowed_types]
.wrr_allow_loop:
    mov rax, [rcx]
    test rax, rax
    jz .wrr_check_varsize
    cmp rax, rbx
    je .wrr_yes
    add rcx, 8
    jmp .wrr_allow_loop

.wrr_check_varsize:
    lea rcx, [rel weakref_varsize_types]
.wrr_var_loop:
    mov rax, [rcx]
    test rax, rax
    jz .wrr_from_adds
    cmp rax, rbx
    je .wrr_no
    add rcx, 8
    jmp .wrr_var_loop

.wrr_from_adds:
    mov rax, [rbp - WRR_ADDS]
    pop rbx
    leave
    ret
.wrr_yes:
    mov eax, 1
    pop rbx
    leave
    ret
.wrr_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC weakref_referenceable

section .rodata
wrr_weakref_name: db "__weakref__", 0
rc_too_many: db "__new__ expected at most 2 arguments, got ", 0
section .text

;; ref_construct(rdi = type, rsi = args, rdx = nargs) -> rax = ref Value or 0
WRC_NARGS equ 8
WRC_FRAME equ 40            ; + 1 push = 48, and the two pushes below keep it
DEF_FUNC_LOCAL ref_construct, WRC_FRAME
    ; rdi = type, rsi = args, rdx = nargs
    push rbx
    mov rbx, rdi

    ; Only the POSITIONAL arguments count.  A keyword's value sits in the same
    ; array with its name parked in kw_names_pending, so a subclass written
    ; `MyRef(ob, callback=None, value=42)` -- which is how CPython's own
    ; test_weakref writes one -- handed `value`'s 24 to weakref_make as the
    ; callback and INCREF'd an int immediate as a pointer.  CPython's
    ; weakref___new__ unpacks the positional tuple and ignores the keywords
    ; entirely; ref.__init__ is what refuses them, and a subclass overriding
    ; __init__ is therefore free to have keywords of its own.  __new__ is
    ; expected to consume the global, and type_call hands __init__ its own copy.
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .rc_no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    sub rdx, [rax + PyTupleObject.ob_size]
    ; ref ITSELF takes none.  CPython raises that from ref.__init__, which
    ; this tree's type_call does not reach for a static type -- the builtin
    ; constructor in tp_new is the whole of the call there -- so the refusal
    ; is made here, and only for ref itself.  A subclass still gets CPython's
    ; answer either way: its own __init__ if it has one, and ref.__init__,
    ; which refuses, if it does not.
    lea rcx, [rel weakref_type]
    cmp rbx, rcx
    je .bad_kw
.rc_no_kw:
    mov [rbp - WRC_NARGS], rdx
    cmp rdx, 1
    jl .bad_few
    cmp rdx, 2
    jg .bad_many

    push rdx                    ; nargs, across the check
    push rsi
    mov rdi, [rsi]
    call weakref_check_referent ; refuses by naming the type
    pop rsi
    pop rdx
    ERR_NULL .rc_fail
    mov rdi, rax
    xor ecx, ecx
    cmp rdx, 2
    jl .no_cb
    mov rcx, [rsi + 8]
    LOAD_NONE rax
    cmp rcx, rax
    jne .have_cb
    xor ecx, ecx
.have_cb:
.no_cb:
    mov rsi, rdi
    mov rdx, rcx
    mov rdi, rbx
    call weakref_make
    pop rbx
    leave
    ret
.bad_few:
    FAIL exc_TypeError_type, "__new__ expected at least 1 argument, got 0", .rc_fail
.bad_kw:
    FAIL exc_TypeError_type, "ref() takes no keyword arguments", .rc_fail
.bad_many:
    ; CPython counts them in the message, and a caller that passed three has
    ; to be told it passed three.
    extern set_type_error_counted
    lea rdi, [rel rc_too_many]
    mov rsi, [rbp - WRC_NARGS]
    xor edx, edx
    call set_type_error_counted
.rc_fail:
    RET_NULL                    ; tp_new: rax = 0 and edx = 0
    pop rbx
    leave
    ret
END_FUNC ref_construct

;; ============================================================================
;; ref_method_new(args, nargs) -> Value    -- weakref.ref.__new__
;;
;; ref keeps its constructor in tp_new, so ref.__dict__ had no __new__ and
;; `super().__new__(cls, ob, cb)` in a subclass reached object.__new__, which
;; refuses the extra arguments.  weakref.KeyedRef is written exactly that way,
;; and WeakValueDictionary is built on it.
;; ============================================================================
extern new_from_slot
DEF_FUNC ref_method_new
    mov rdx, rsi                ; nargs
    mov rsi, rdi                ; args
    lea rdi, [rel weakref_type]
    call new_from_slot          ; err: its 0 is this __new__'s own
    leave
    ret
END_FUNC ref_method_new

;; ============================================================================
;; ref_method_call(rdi = args, rsi = nargs) -> rax = Value, the referent or None
;;
;; ref keeps its dereference in tp_call, so ref.__dict__ had no __call__ and a
;; subclass's `super().__call__()` found nothing -- which is how CPython's own
;; test_weakref writes a subclass that logs each deref.  It calls REF's slot
;; and not the argument's type's, so a subclass that overrides __call__ does
;; not re-enter itself.
;; ============================================================================
DEF_FUNC ref_method_call
    mov rdi, [rdi]
    call ref_deref
    leave
    ret
END_FUNC ref_method_call

;; ============================================================================
;; ref_method_init(args, nargs) -> None    -- weakref.ref.__init__
;;
;; A no-op that ACCEPTS the constructor's arguments.  ref builds itself in
;; __new__, so there is nothing left to initialise -- but weakref.KeyedRef's
;; __init__ ends in `super().__init__(ob, callback)`, and without an entry
;; here that reaches object.__init__, which refuses the two extra arguments.
;; CPython's ref has the same do-nothing tp_init for the same reason.
;; ============================================================================
DEF_FUNC ref_method_init
    ; ref itself takes no keywords -- `ref(o, callback=cb)` is a TypeError in
    ; CPython, raised HERE rather than in __new__, which is why a subclass
    ; that overrides __init__ never sees this refusal.
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .rdi_kwerror
    cmp rsi, 1
    jl .rdi_error
    cmp rsi, 3
    jg .rdi_error
    RET_NONE
    leave
    ret
.rdi_error:
    SET_EXC exc_TypeError_type, "ref.__init__() takes 1 or 2 arguments"
    leave
    ret
.rdi_kwerror:
    mov qword [gs:ThreadState.kw_names_pending], 0
    SET_EXC exc_TypeError_type, "ref() takes no keyword arguments"
    leave
    ret
END_FUNC ref_method_init

;; ============================================================================
;; ref_traverse(rdi = a ref) -> nothing; the collector's visit of what it owns
;;
;; A ref owns exactly one thing: its callback.  wr_object is BORROWED -- the
;; whole point of a weak reference -- so it is not visited and not released.
;;
;; This and ref_clear exist for the SUBCLASS.  type_from_parts reads a builtin
;; base's tp_clear to decide what a subclass's dealloc must do: with one it
;; gets descr_sub_dealloc, which runs the clear and then instance_dealloc for
;; the instance dict, the __slots__ and the class reference; without one it
;; gets builtin_sub_dealloc, which frees the block and leaks everything else
;; -- and weakref.KeyedRef, which is what WeakValueDictionary stores, carries
;; a key in an instance dict.
;; ============================================================================
DEF_FUNC_LOCAL ref_traverse, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyWeakRefObject.wr_callback]
    VISIT_V rax, rcx
    mov rdi, rbx
    mov esi, PyWeakRefObject_size
    extern gc_visit_subclass
    call gc_visit_subclass
    pop rbx
    leave
    ret
END_FUNC ref_traverse

;; ============================================================================
;; ref_unlink(rdi = a ref) -> nothing; it refers to nothing from here on
;;
;; weakref_lock is held by the caller.
;; ============================================================================
DEF_FUNC_LOCAL ref_unlink, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyWeakRefObject.wr_object]
    mov qword [rbx + PyWeakRefObject.wr_object], 0
    test rdi, rdi
    jz .ru_unlinked
    call weakref_chain
    test rax, rax
    jz .ru_unlinked
    mov rcx, [rax + PyListObject.ob_size]
    mov rdx, [rax + PyListObject.ob_item]
    xor r8d, r8d
.ru_scan:
    cmp r8, rcx
    jge .ru_unlinked
    cmp [rdx + r8*8], rbx
    je .ru_hit
    inc r8
    jmp .ru_scan
.ru_hit:
    ; Close the gap in order.  A hole left here was scanned by every later
    ; creation, so a live referent whose references kept dying made
    ; weakref.ref() quadratic and grew its chain without bound.
    dec rcx
    mov [rax + PyListObject.ob_size], rcx
.ru_shift:
    cmp r8, rcx
    jae .ru_shifted
    mov r9, [rdx + r8*8 + 8]
    mov [rdx + r8*8], r9
    inc r8
    jmp .ru_shift
.ru_shifted:
    mov qword [rdx + rcx*8], 0
.ru_unlinked:
    pop rbx
    leave
    ret
END_FUNC ref_unlink

;; ============================================================================
;; weakref_trash_clear(rdi = an unreachable object) -> nothing
;;
;; A reference that is itself garbage is cleared before any finalizer runs,
;; so a __del__ in the same garbage cannot reach a live object through one
;; whose callback is never going to be called.  Safe inside STW.
;; ============================================================================
DEF_FUNC weakref_trash_clear, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel ref_traverse]
    cmp [rax + PyTypeObject.tp_traverse], rcx
    jne .done                   ; neither a ref, a proxy nor a subclass of one
    mov rbx, rdi
    WR_LOCK
    mov rdi, rbx
    call ref_unlink
    WR_UNLOCK
.done:
    pop rbx
    leave
    ret
END_FUNC weakref_trash_clear

;; ============================================================================
;; ref_clear(rdi = a ref) -> nothing; the callback released and the field zeroed
;;
;; The other half of the pair above.  Zeroing as it goes is what keeps
;; descr_sub_dealloc from releasing the callback a second time.
;; ============================================================================
DEF_FUNC ref_clear
    push rbx
    push r12
    mov rbx, rdi

    ; Unlink from referent's chain and detach callback under weakref_lock,
    ; then release callback strictly outside the lock.
    WR_LOCK
    mov rdi, rbx
    call ref_unlink
    mov r12, [rbx + PyWeakRefObject.wr_callback]
    mov qword [rbx + PyWeakRefObject.wr_callback], 0
    WR_UNLOCK

    DECREF_V r12, rcx           ; any Value at all, or 0
    pop r12
    pop rbx
    leave
    ret
END_FUNC ref_clear

;; ============================================================================
;; proxy objects: the same structure, forwarding attribute access
;; ============================================================================
;; proxy_referent(rdi = the proxy) -> rax = OWNED referent, or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_referent, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    WR_LOCK
    mov rax, [rbx + PyWeakRefObject.wr_object]
    test rax, rax
    jz .dead_unlock
    mov rbx, rax
    mov rdi, rax
    call obj_try_incref
    test eax, eax
    jz .dead_unlock
    WR_UNLOCK
    mov rax, rbx
    pop rbx
    leave
    ret
.dead_unlock:
    WR_UNLOCK
    SET_EXC exc_ReferenceError_type, "weakly-referenced object no longer exists"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC proxy_referent

;; proxy_getattr(rdi = proxy, rsi = name) -> rax = attr Value or 0
DEF_FUNC_LOCAL proxy_getattr
    push rbx
    push r12
    mov rbx, rsi
    call proxy_referent
    ERR_NULL .none              ; 0 with the ReferenceError pending
    mov r12, rax                ; owned referent
    mov rdi, r12
    mov rsi, rbx
    extern obj_getattr_raw
    call obj_getattr_raw        ; err: told apart below
    test rax, rax
    jnz .have
    ; Absent is an answer here, not "look on the type": the proxy type's own
    ; dict names every slot there is, whatever the referent has.
    cmp qword [gs:ThreadState.current_exception], 0
    je .absent
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .raised
.absent:
    mov rdi, r12
    mov rsi, rbx
    xor edx, edx
    extern set_attribute_error
    call set_attribute_error
.raised:
    xor eax, eax
.have:
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rax
    pop r12
    pop rbx
    leave
    ret
.none:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_getattr

;; proxy_length(rdi = proxy) -> rax = len(referent), or -1 raising
PL_ARG   equ 8
PL_RES   equ 16
PL_FRAME equ 24                 ; + 1 push (rbx) = 32, 16-aligned
DEF_FUNC_LOCAL proxy_length, PL_FRAME
    push rbx
    call proxy_referent
    ERR_NULL .pl_fail
    mov rbx, rax
    mov [rbp - PL_ARG], rax
    lea rdi, [rbp - PL_ARG]
    mov esi, 1
    extern builtin_len
    call builtin_len            ; err: 0 tested below after dropping referent
    mov [rbp - PL_RES], rax
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - PL_RES]
    test rdi, rdi
    jz .pl_fail
    extern obj_as_index
    call obj_as_index
    ERR_M1 .pl_drop_res
    mov rbx, rax
    mov rdi, [rbp - PL_RES]
    DECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
.pl_drop_res:
    mov rdi, [rbp - PL_RES]
    DECREF_V rdi, rcx
.pl_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC proxy_length

;; proxy_setattr(rdi = proxy, rsi = name, rdx = value) -> rax = 0 or -1
DEF_FUNC_LOCAL proxy_setattr, 8               ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rsi
    mov r12, rdx
    call proxy_referent
    ERR_NULL .fail
    mov r13, rax                        ; owned referent
    mov rdi, r13
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_setattr]
    test rax, rax
    jz .no_setattr
    mov rsi, rbx
    mov rdx, r12
    call rax
    push rax
    sub rsp, 8
    mov rdi, r13
    call obj_decref
    add rsp, 8
    pop rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.no_setattr:
    mov rdi, r13
    call obj_decref
    SET_EXC exc_TypeError_type, "proxy object does not support attribute assignment"
.fail:
    mov rax, -1                 ; tp_setattr: -1 with the exception pending
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_setattr

;; proxy_repr(rdi = proxy) -> rax = PyStrObject*, about the proxy itself
DEF_FUNC_LOCAL proxy_repr, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call wr_referent_or_null
    mov rsi, rax
    mov rdi, rbx
    mov edx, 1
    call wr_repr_build
    pop rbx
    leave
    ret
END_FUNC proxy_repr

;; proxy_str(rdi = PyWeakRefObject*) -> rax = PyStrObject* or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_str, 8     ; + 1 push = 16, 16-aligned
    push rbx
    call proxy_referent
    ERR_NULL .fail
    mov rbx, rax
    mov rdi, rax
    extern obj_str
    call obj_str                ; err: 0 returned after cleanup
    push rax
    sub rsp, 8
    mov rdi, rbx
    call obj_decref
    add rsp, 8
    pop rax
.fail:
    pop rbx
    leave
    ret
END_FUNC proxy_str

;; proxy_call(rdi = proxy, rsi = args, rdx = nargs) -> rax = result Value or 0
DEF_FUNC_LOCAL proxy_call, 8                  ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rsi
    mov r12, rdx
    call proxy_referent
    ERR_NULL .fail
    mov r13, rax
    mov rdi, r13
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_call]
    test rax, rax
    jz .not_callable
    mov rsi, rbx
    mov rdx, r12
    call rax
    push rax
    push rdx
    mov rdi, r13
    call obj_decref
    pop rdx
    pop rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_callable:
    mov rdi, r13
    call obj_decref
    SET_EXC exc_TypeError_type, "proxy object is not callable"
.fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_call

;; ============================================================================
;; Module functions
;; wr_proxy_func(rdi = args, rsi = nargs) -> rax = proxy Value or 0
;; ============================================================================
WPF_S1    equ 8             ; spill slots, by nesting depth
WPF_FRAME equ 8             ; 0 + 8 slots, + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL wr_proxy_func, WPF_FRAME
    push rbx
    ; proxy(object[, callback])
    cmp rsi, 1
    jl .bad
    mov rbx, rdi
    mov [rbp - WPF_S1], rsi ; nargs, across the check
    mov rdi, [rbx]
    call weakref_check_referent ; refuses by naming the type
    mov rsi, [rbp - WPF_S1]
    ERR_NULL .fail
    mov rdi, rax
    ; A callable referent gets CallableProxyType, as CPython does.
    mov rax, [rdi + PyObject.ob_type]
    cmp qword [rax + PyTypeObject.tp_call], 0
    je .plain
    lea rax, [rel callableproxy_type]
    jmp .have_type
.plain:
    lea rax, [rel proxy_type]
.have_type:
    mov r8, rax
    xor ecx, ecx
    cmp rsi, 2
    jl .no_cb
    mov rcx, [rbx + ARG1]
    LOAD_NONE rax
    cmp rcx, rax
    jne .no_cb
    xor ecx, ecx
.no_cb:
    mov rsi, rdi
    mov rdx, rcx
    mov rdi, r8
    call weakref_make
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
.bad:
    SET_EXC exc_TypeError_type, "cannot create weak proxy to this object"
    pop rbx
    leave
    ret
END_FUNC wr_proxy_func

;; wr_getweakrefcount_func(rdi = args, rsi = nargs) -> rax = int Value
DEF_FUNC_LOCAL wr_getweakrefcount_func, 8     ; + 1 push = 16, 16-aligned
    push rbx
    cmp rsi, 1
    jne .arity
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .zero
    mov rbx, rdi
    WR_LOCK
    mov rdi, rbx
    call weakref_chain
    test rax, rax
    jz .zero_unlock
    mov rcx, [rax + PyListObject.ob_size]
    mov rdx, [rax + PyListObject.ob_item]
    xor eax, eax
    xor r8d, r8d
.count_loop:
    cmp r8, rcx
    jge .counted
    cmp qword [rdx + r8*8], 0
    je .count_next
    inc rax
.count_next:
    inc r8
    jmp .count_loop
.counted:
    mov rbx, rax
    WR_UNLOCK
    mov rax, rbx
    add rax, [rel v_int_bias]
    pop rbx
    leave
    ret
.zero_unlock:
    WR_UNLOCK
.zero:
    mov rax, [rel v_int_bias]
    pop rbx
    leave
    ret
.arity:
    CSTRING rdi, "_weakref.getweakrefcount() takes exactly one argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC wr_getweakrefcount_func

;; wr_getweakrefs_func(rdi = args, rsi = nargs) -> rax = list Value
WGR_RES   equ 8
WGR_S1    equ 24            ; spill slots, by nesting depth
WGR_S2    equ 32
WGR_S3    equ 40
WGR_S4    equ 48
WGR_FRAME equ 64            ; 16 + 40 slots + 8 pad, + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL wr_getweakrefs_func, WGR_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .arity
    mov r12, [rdi]
    V_TEST_PTR r12, rax
    ja .empty
    xor edi, edi
    call list_new
    mov [rbp - WGR_RES], rax
    WR_LOCK
    mov rdi, r12
    call weakref_chain
    test rax, rax
    jz .copied_unlock
    mov rbx, rax
    mov rcx, [rbx + PyListObject.ob_size]
    mov rdx, [rbx + PyListObject.ob_item]
    ; Pass 1: standard callback-free exact weakref.ref sits at the head
    ; (matching CPython's PyWeakref_NewRef head insertion).
    xor r8d, r8d
.copy_p1:
    cmp r8, rcx
    jge .copy_p2_init
    mov rsi, [rdx + r8*8]
    test rsi, rsi
    jz .copy_p1_next
    cmp qword [rsi + PyWeakRefObject.wr_callback], 0
    jne .copy_p1_next
    lea rax, [rel weakref_type]
    cmp [rsi + PyObject.ob_type], rax
    jne .copy_p1_next
    mov [rbp - WGR_S1], rcx
    mov [rbp - WGR_S2], rdx
    mov [rbp - WGR_S3], r8
    mov [rbp - WGR_S4], rsi
    mov rdi, rsi
    call obj_try_incref
    mov rsi, [rbp - WGR_S4]
    test eax, eax
    jz .copy_p1_skip
    mov rdi, [rbp - WGR_RES]
    mov [rbp - WGR_S4], rsi
    call list_append            ; err: a list built here is not being sorted
    mov rdi, [rbp - WGR_S4]
    call obj_decref
.copy_p1_skip:
    mov r8, [rbp - WGR_S3]
    mov rdx, [rbp - WGR_S2]
    mov rcx, [rbp - WGR_S1]
.copy_p1_next:
    inc r8
    jmp .copy_p1

.copy_p2_init:
    ; Pass 2: all remaining live entries (subclass refs, proxies, callback refs).
    mov rcx, [rbx + PyListObject.ob_size]
    mov rdx, [rbx + PyListObject.ob_item]
    xor r8d, r8d
.copy:
    cmp r8, rcx
    jge .copied_unlock
    mov rsi, [rdx + r8*8]
    test rsi, rsi
    jz .copy_next               ; a slot a dead reference left behind
    cmp qword [rsi + PyWeakRefObject.wr_callback], 0
    jne .copy_p2_take
    lea rax, [rel weakref_type]
    cmp [rsi + PyObject.ob_type], rax
    je .copy_next               ; already emitted in pass 1
.copy_p2_take:
    mov [rbp - WGR_S1], rcx
    mov [rbp - WGR_S2], rdx
    mov [rbp - WGR_S3], r8
    mov [rbp - WGR_S4], rsi
    mov rdi, rsi
    call obj_try_incref
    mov rsi, [rbp - WGR_S4]
    test eax, eax
    jz .copy_skip
    mov rdi, [rbp - WGR_RES]
    mov [rbp - WGR_S4], rsi
    call list_append            ; err: a list built here is not being sorted
    mov rdi, [rbp - WGR_S4]
    call obj_decref             ; drop our temporary try_incref ref (still >= 1 in list)
.copy_skip:
    mov r8, [rbp - WGR_S3]
    mov rdx, [rbp - WGR_S2]
    mov rcx, [rbp - WGR_S1]
.copy_next:
    inc r8
    jmp .copy
.copied_unlock:
    WR_UNLOCK
    mov rax, [rbp - WGR_RES]
    pop r12
    pop rbx
    leave
    ret
.empty:
    xor edi, edi
    call list_new
    pop r12
    pop rbx
    leave
    ret
.arity:
    CSTRING rdi, "_weakref.getweakrefs() takes exactly one argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC wr_getweakrefs_func

;; ============================================================================
;; wr_remove_dead_func(args, nargs) -> rax = None
;; Fails: 0
;;
;; _remove_dead_weakref(dict, key): drop dict[key] if it is a reference whose
;; referent has gone.  WeakValueDictionary calls this from its callback.
;;
;; Exactly two arguments, and the first a dict.  It asked only that the first
;; be a pointer, so None went to dict_get as a table, and a longer call was
;; taken as a shorter one.
;; ============================================================================
WRD_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL wr_remove_dead_func, WRD_FRAME
    push rbx
    cmp rsi, 2
    jne .wrd_arity
    mov rbx, rdi
    mov rdi, [rbx]
    V_TEST_PTR rdi, rax
    ja .wrd_not_dict
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .wrd_dict
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .wrd_not_dict
.wrd_dict:
    mov rsi, [rbx + ARG1]
    push rdi
    push rsi
    call dict_get       ; err: tested once the two arguments are popped
    pop rsi
    pop rdi
    ERR_PENDING .wrd_fail
    test rax, rax
    jz .none_pop
    V_TEST_PTR rax, rcx
    ja .none_pop
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel weakref_type]
    cmp rcx, rdx
    je .wrd_is_ref
    push rdi
    push rsi
    push rax
    sub rsp, 8
    mov rdi, rcx
    mov rsi, rdx
    call type_is_subtype
    mov ecx, eax
    add rsp, 8
    pop rax
    pop rsi
    pop rdi
    test ecx, ecx
    jz .none_pop_drop
.wrd_is_ref:
    cmp qword [rax + PyWeakRefObject.wr_object], 0
    jne .none_pop_drop
    ; Keep our owned ref to rax across dict_del_if_val so its address cannot
    ; be reused (ABA) while verifying the slot still points to this dead ref.
    push rax
    sub rsp, 8
    mov rdx, rax
    extern dict_del_if_val
    call dict_del_if_val
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call obj_decref             ; drop owned ref from dict_get
    add rsp, 8
    pop rcx
    test rcx, rcx
    js .wrd_fail
    jmp .none_pop
.none_pop_drop:
    mov rdi, rax
    call obj_decref
.none_pop:
    RET_NONE
    pop rbx
    leave
    ret
.wrd_not_dict:
    mov rsi, [rbx]
    CSTRING rdi, `_remove_dead_weakref() argument 1 must be dict, not \x02`
    call set_type_error_with_name
    jmp .wrd_fail
.wrd_arity:
    CSTRING rdi, "_remove_dead_weakref expected 2 arguments, got "
    xor edx, edx                ; rsi is still the count
    call set_type_error_counted
.wrd_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC wr_remove_dead_func

;; ============================================================================
;; Module construction
;; ============================================================================

%macro WR_ADD_TYPE 2
    lea rdi, [rel %2]
    call str_from_cstr_heap
    mov [rbp - WRM_S1], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel %1]
    call dict_set
    mov rdi, [rbp - WRM_S1]
    call obj_decref
%endmacro

;; weakref_module_create() -> rax = PyModuleObject*
WRM_S1    equ 24            ; spill slots, by nesting depth
WRM_FRAME equ 32            ; 16 + 8 slots + 8 pad, + 2 pushes = 48, 16-aligned
DEF_FUNC weakref_module_create, WRM_FRAME
    push rbx
    push r12

    call dict_new
    mov r12, rax

    MODULE_ADD_FUNC wr_proxy_func,           wrm_proxy
    MODULE_ADD_FUNC wr_getweakrefcount_func, wrm_getweakrefcount
    MODULE_ADD_FUNC wr_getweakrefs_func,     wrm_getweakrefs
    MODULE_ADD_FUNC wr_remove_dead_func,     wrm_remove_dead

    WR_ADD_TYPE weakref_type,       wrm_ref
    WR_ADD_TYPE weakref_type,       wrm_ReferenceType
    WR_ADD_TYPE proxy_type,         wrm_ProxyType
    WR_ADD_TYPE callableproxy_type, wrm_CallableProxyType

    ; Install __reversed__ on proxy_type and callableproxy_type so reversed(p) works.
    call proxy_install_methods

    lea rdi, [rel wrm_name]
    call str_from_cstr_heap
    mov [rbp - WRM_S1], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - WRM_S1]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx

    pop r12
    pop rbx
    leave
    ret
END_FUNC weakref_module_create

section .bss
alignb 64
weakref_lock:  resd 1
               resb 60

section .data
align 8
weakref_table: dq 0
global weakref_live
weakref_live:  dq 0
extern notimpl_singleton

align 8
section .rodata
wrm_ref_name:   db "weakref.ReferenceType", 0
wrm_proxy_name: db "weakref.ProxyType", 0
wrm_cproxy_name: db "weakref.CallableProxyType", 0

section .data
align 8
global weakref_type
weakref_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq wrm_ref_name             ; tp_name
    dq PyWeakRefObject_size     ; tp_basicsize
    dq ref_dealloc              ; tp_dealloc
    dq ref_repr                 ; tp_repr
    dq ref_repr                 ; tp_str
    dq ref_hash                 ; tp_hash
    dq ref_deref                ; tp_call — calling a reference derefs it
    dq ref_getattr              ; tp_getattr (__callback__)
    dq 0                        ; tp_setattr
    dq ref_richcompare          ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq ref_construct            ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                        ; tp_bases
    dq ref_traverse             ; tp_traverse
    dq ref_clear                ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
proxy_seq_methods:
    dq proxy_length             ; sq_length
    dq 0                        ; sq_concat
    dq 0                        ; sq_repeat
    dq 0                        ; sq_item
    dq 0                        ; sq_ass_item
    dq proxy_contains           ; sq_contains
    dq 0                        ; sq_inplace_concat
    dq 0                        ; sq_inplace_repeat

align 8
proxy_mapping_methods:
    dq proxy_length             ; mp_length
    dq proxy_subscript          ; mp_subscript
    dq proxy_ass_subscript      ; mp_ass_subscript

align 8
proxy_number_methods:
    dq proxy_nb_add             ; nb_add
    dq proxy_nb_sub             ; nb_subtract
    dq proxy_nb_mul             ; nb_multiply
    dq proxy_nb_mod             ; nb_remainder
    dq proxy_nb_divmod          ; nb_divmod
    dq proxy_nb_pow             ; nb_power
    dq proxy_nb_neg             ; nb_negative
    dq proxy_nb_pos             ; nb_positive
    dq proxy_nb_abs             ; nb_absolute
    dq proxy_nb_bool            ; nb_bool
    dq proxy_nb_invert          ; nb_invert
    dq proxy_nb_lshift          ; nb_lshift
    dq proxy_nb_rshift          ; nb_rshift
    dq proxy_nb_and             ; nb_and
    dq proxy_nb_xor             ; nb_xor
    dq proxy_nb_or              ; nb_or
    dq proxy_nb_int             ; nb_int
    dq proxy_nb_float           ; nb_float
    dq proxy_nb_floordiv        ; nb_floor_divide
    dq proxy_nb_truediv         ; nb_true_divide
    dq proxy_nb_index           ; nb_index
    dq proxy_nb_iadd            ; nb_iadd
    dq proxy_nb_isub            ; nb_isub
    dq proxy_nb_imul            ; nb_imul
    dq proxy_nb_imod            ; nb_irem
    dq proxy_nb_ipow            ; nb_ipow
    dq proxy_nb_ilshift         ; nb_ilshift
    dq proxy_nb_irshift         ; nb_irshift
    dq proxy_nb_iand            ; nb_iand
    dq proxy_nb_ixor            ; nb_ixor
    dq proxy_nb_ior             ; nb_ior
    dq proxy_nb_ifloordiv       ; nb_ifloor_divide
    dq proxy_nb_itruediv        ; nb_itrue_divide
    dq proxy_nb_matmul          ; nb_matmul
    dq proxy_nb_imatmul         ; nb_imatmul

align 8
global proxy_type
proxy_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq wrm_proxy_name
    dq PyWeakRefObject_size
    dq ref_dealloc
    dq proxy_repr
    dq proxy_str
    dq hash_not_implemented     ; tp_hash — a proxy is unhashable
    dq 0                        ; tp_call
    dq proxy_getattr
    dq proxy_setattr
    dq proxy_richcompare        ; tp_richcompare
    dq proxy_iter               ; tp_iter
    dq proxy_iternext           ; tp_iternext
    dq 0
    dq 0
    dq proxy_number_methods     ; tp_as_number
    dq proxy_seq_methods        ; tp_as_sequence
    dq proxy_mapping_methods    ; tp_as_mapping
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_HAVE_GC        ; tp_flags
    dq 0
    dq ref_traverse             ; tp_traverse
    dq ref_clear                ; tp_clear
    dq 0
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global callableproxy_type
callableproxy_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq wrm_cproxy_name
    dq PyWeakRefObject_size
    dq ref_dealloc
    dq proxy_repr
    dq proxy_str
    dq hash_not_implemented     ; tp_hash — a proxy is unhashable
    dq proxy_call
    dq proxy_getattr
    dq proxy_setattr
    dq proxy_richcompare        ; tp_richcompare
    dq proxy_iter               ; tp_iter
    dq proxy_iternext           ; tp_iternext
    dq 0
    dq 0
    dq proxy_number_methods     ; tp_as_number
    dq proxy_seq_methods        ; tp_as_sequence
    dq proxy_mapping_methods    ; tp_as_mapping
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_HAVE_GC        ; tp_flags
    dq 0
    dq ref_traverse             ; tp_traverse
    dq ref_clear                ; tp_clear
    dq 0
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .text

;; ============================================================================
;; ref_getattr(rdi = PyWeakRefObject*, rsi = name PyStrObject*) -> Value or 0
;; Exposes __callback__ on weakref objects (returns callback or None).
;; Fails: 0?
;; ============================================================================
DEF_FUNC_LOCAL ref_getattr, 8
    push rbx
    mov rbx, rdi
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__callback__"
    extern str_data_cmp
    call str_data_cmp
    test eax, eax
    jnz .rg_miss
    RT_LOCK_GATED weakref_lock
    mov rax, [rbx + PyWeakRefObject.wr_callback]
    test rax, rax
    jnz .rg_have
    LOAD_NONE rax
.rg_have:
    INCREF_V rax, rcx
    RT_UNLOCK_GATED weakref_lock
    pop rbx
    leave
    ret
.rg_miss:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ref_getattr

;; ============================================================================
;; proxy_unwrap(rdi = Value) -> rax = unwrapped Value, edx = 1 owned / 0 borrowed / -1 err
;; Fails: -1 (in edx)
;; ============================================================================
DEF_FUNC_LOCAL proxy_unwrap, 8
    push rbx
    mov rbx, rdi
    V_TEST_PTR rdi, rax
    ja .pu_keep
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, proxy_type
    je .pu_deref
    IS_TYPE rax, callableproxy_type
    jne .pu_keep
.pu_deref:
    call proxy_referent
    ERR_NULL .pu_err
    mov edx, 1
    pop rbx
    leave
    ret
.pu_keep:
    mov rax, rbx
    xor edx, edx
    pop rbx
    leave
    ret
.pu_err:
    xor eax, eax
    mov edx, -1
    pop rbx
    leave
    ret
END_FUNC proxy_unwrap

;; ============================================================================
;; proxy_subscript(rdi = proxy, rsi = key) -> Value or 0
;; Fails: 0
;; ============================================================================
PSUB_KEY   equ 8
PSUB_REF   equ 16
PSUB_FRAME equ 16               ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL proxy_subscript, PSUB_FRAME
    push rbx
    push r12
    mov [rbp - PSUB_KEY], rsi
    call proxy_referent
    ERR_NULL .psub_fail
    mov [rbp - PSUB_REF], rax
    mov rbx, rax
    mov rcx, [rbx + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_as_mapping]
    test rdx, rdx
    jz .psub_dunder
    mov rax, [rdx + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .psub_dunder
    mov rdi, rbx
    mov rsi, [rbp - PSUB_KEY]
    call rax
    jmp .psub_done
.psub_dunder:
    ; Check tp_as_sequence->sq_item if available, else __getitem__ via dunder_call_2
    mov rdi, rbx
    mov rsi, [rbp - PSUB_KEY]
    extern dunder_getitem
    lea rdx, [rel dunder_getitem]
    extern dunder_call_2
    call dunder_call_2          ; err: 0 checked below
    test rax, rax
    jnz .psub_done
    cmp qword [gs:ThreadState.current_exception], 0
    jne .psub_done
    SET_EXC exc_TypeError_type, "object is not subscriptable"
.psub_done:
    mov r12, rax
    mov rdi, [rbp - PSUB_REF]
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.psub_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_subscript

;; ============================================================================
;; proxy_ass_subscript(rdi = proxy, rsi = key, rdx = val or 0 for del) -> 0 or -1
;; Fails: -1
;; ============================================================================
PASS_KEY   equ 8
PASS_VAL   equ 16
PASS_REF   equ 24
PASS_FRAME equ 32               ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL proxy_ass_subscript, PASS_FRAME
    push rbx
    push r12
    mov [rbp - PASS_KEY], rsi
    mov [rbp - PASS_VAL], rdx
    call proxy_referent
    ERR_NULL .pass_fail
    mov [rbp - PASS_REF], rax
    mov rbx, rax
    mov rcx, [rbx + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_as_mapping]
    test rdx, rdx
    jz .pass_dunder
    mov rax, [rdx + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .pass_dunder
    mov rdi, rbx
    mov rsi, [rbp - PASS_KEY]
    mov rdx, [rbp - PASS_VAL]
    call rax
    mov r12, rax
    jmp .pass_done
.pass_dunder:
    mov rdx, [rbp - PASS_VAL]
    test rdx, rdx
    jz .pass_del_dunder
    mov rdi, rbx
    mov rsi, [rbp - PASS_KEY]
    extern dunder_setitem
    lea rcx, [rel dunder_setitem]
    extern dunder_call_3
    call dunder_call_3          ; err: tested below
    test rax, rax
    jz .pass_set_err
    DECREF_V rax, rcx
    xor r12d, r12d
    jmp .pass_done
.pass_set_err:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pass_m1
    SET_EXC exc_TypeError_type, "object does not support item assignment"
    jmp .pass_m1
.pass_del_dunder:
    mov rdi, rbx
    mov rsi, [rbp - PASS_KEY]
    CSTRING rdx, "__delitem__"
    call dunder_call_2          ; err: tested below
    test rax, rax
    jz .pass_del_err
    DECREF_V rax, rcx
    xor r12d, r12d
    jmp .pass_done
.pass_del_err:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pass_m1
    SET_EXC exc_TypeError_type, "object does not support item deletion"
.pass_m1:
    mov r12, -1
.pass_done:
    mov rdi, [rbp - PASS_REF]
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.pass_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_ass_subscript

;; ============================================================================
;; proxy_contains(rdi = proxy, rsi = item) -> 1, 0, or -1
;; Fails: -1
;; ============================================================================
PCON_ITEM  equ 8
PCON_ITER  equ 16
PCON_ARG   equ 24
PCON_FRAME equ 32               ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL proxy_contains, PCON_FRAME
    push rbx
    push r12
    mov rbx, rsi
    mov [rbp - PCON_ITEM], rsi
    call proxy_referent
    ERR_NULL .pcon_fail
    mov r12, rax
    mov rdi, r12
    mov rsi, rbx
    mov rcx, [r12 + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_as_sequence]
    test rdx, rdx
    jz .pcon_dunder
    mov rax, [rdx + PySequenceMethods.sq_contains]
    test rax, rax
    jz .pcon_dunder
    call rax
    jmp .pcon_done
.pcon_dunder:
    mov rdi, r12
    mov rsi, rbx
    extern dunder_contains
    lea rdx, [rel dunder_contains]
    call dunder_call_2          ; err: tested below
    test rax, rax
    jz .pcon_no_dunder
    mov rbx, rax
    mov rdi, rax
    extern obj_is_true
    call obj_is_true            ; err: preserved across decref below
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    jmp .pcon_done
.pcon_no_dunder:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pcon_err
    ; Fallback to iteration protocol (__iter__ / sequence __getitem__), matching Python `in`.
    mov [rbp - PCON_ARG], r12
    lea rdi, [rbp - PCON_ARG]
    mov esi, 1
    extern builtin_iter_fn
    call builtin_iter_fn        ; err: 0 checked below
    ERR_NULL .pcon_err
    mov [rbp - PCON_ITER], rax
.pcon_iter_loop:
    mov rdi, [rbp - PCON_ITER]
    extern call_iternext
    call call_iternext          ; err: 0 checked below via current_exception
    test rax, rax
    jz .pcon_iter_end
    mov rbx, rax                ; owned elem
    ; Identity short-circuit (for pointers, handles NaN containment too)
    cmp rbx, [rbp - PCON_ITEM]
    jne .pcon_iter_cmp
    V_TEST_PTR rbx, rcx
    ja .pcon_iter_cmp
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - PCON_ITER]
    DECREF_V rdi, rcx
    mov eax, 1
    jmp .pcon_done
.pcon_iter_cmp:
    mov rdi, rbx
    mov rsi, [rbp - PCON_ITEM]
    mov edx, CMP_EQ
    call obj_richcompare_bool   ; err: -1 handled below after decref
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    js .pcon_iter_err
    jnz .pcon_iter_found
    jmp .pcon_iter_loop
.pcon_iter_found:
    mov rdi, [rbp - PCON_ITER]
    DECREF_V rdi, rcx
    mov eax, 1
    jmp .pcon_done
.pcon_iter_end:
    mov rdi, [rbp - PCON_ITER]
    DECREF_V rdi, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pcon_err
    xor eax, eax
    jmp .pcon_done
.pcon_iter_err:
    mov rdi, [rbp - PCON_ITER]
    DECREF_V rdi, rcx
.pcon_err:
    mov rax, -1
.pcon_done:
    push rax
    sub rsp, 8
    mov rdi, r12
    call obj_decref
    add rsp, 8
    pop rax
    pop r12
    pop rbx
    leave
    ret
.pcon_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_contains

;; ============================================================================
;; proxy_iter(rdi = proxy) -> iterator Value or 0
;; Fails: 0
;; ============================================================================
PI_ARG   equ 8
PI_FRAME equ 16                 ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL proxy_iter, PI_FRAME
    push rbx
    push r12
    call proxy_referent
    ERR_NULL .pit_fail
    mov rbx, rax
    mov [rbp - PI_ARG], rax
    lea rdi, [rbp - PI_ARG]
    mov esi, 1
    call builtin_iter_fn        ; err: 0 returned after dropping referent
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.pit_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_iter

;; ============================================================================
;; proxy_iternext(rdi = proxy) -> next Value or 0 (exhausted/exception)
;; Fails: 0?
;; ============================================================================
DEF_FUNC_LOCAL proxy_iternext, 16
    push rbx
    push r12
    call proxy_referent
    ERR_NULL .pin_fail
    mov rbx, rax
    mov rcx, [rbx + PyObject.ob_type]
    mov rax, [rcx + PyTypeObject.tp_iternext]
    test rax, rax
    jz .pin_dunder
    mov rdi, rbx
    call rax
    mov r12, rax
    jmp .pin_done
.pin_dunder:
    mov rdi, rbx
    extern dunder_next
    lea rsi, [rel dunder_next]
    extern dunder_call_1
    call dunder_call_1          ; err: 0 (exhausted/raised) returned after decref
    mov r12, rax
    test rax, rax
    jnz .pin_done
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pin_done
    SET_EXC exc_TypeError_type, "Weakref proxy referenced a non-iterator"
.pin_done:
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.pin_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_iternext

;; ============================================================================
;; proxy_method_reversed(rdi = args, rsi = nargs) -> reversed(referent) or 0
;; Fails: 0
;; ============================================================================
PDR_ARG   equ 8
PDR_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL proxy_method_reversed, PDR_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .pdr_arity
    mov rdi, [rdi]
    call proxy_referent
    ERR_NULL .pdr_fail
    mov rbx, rax
    mov [rbp - PDR_ARG], rax
    lea rdi, [rbp - PDR_ARG]
    mov esi, 1
    extern builtin_reversed
    call builtin_reversed       ; err: 0 returned after dropping referent
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.pdr_arity:
    SET_EXC exc_TypeError_type, "__reversed__() takes no arguments"
.pdr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_method_reversed

;; ============================================================================
;; proxy_richcompare(rdi = a, rsi = b, edx = op) -> bool Value or 0
;; Unwraps proxy operands and delegates to referent's tp_richcompare.
;; Fails: 0?
;; ============================================================================
PRC_A     equ 8
PRC_OA    equ 16
PRC_B     equ 24
PRC_OB    equ 32
PRC_OP    equ 40
PRC_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL proxy_richcompare, PRC_FRAME
    push rbx
    push r12
    mov [rbp - PRC_B], rsi
    mov [rbp - PRC_OP], rdx
    call proxy_unwrap           ; err: edx == -1 tested below
    test edx, edx
    js .prc_fail
    mov [rbp - PRC_A], rax
    mov [rbp - PRC_OA], rdx
    mov rdi, [rbp - PRC_B]
    call proxy_unwrap           ; err: edx == -1 tested below
    test edx, edx
    js .prc_drop_a_fail
    mov [rbp - PRC_B], rax
    mov [rbp - PRC_OB], rdx
    mov rdi, [rbp - PRC_A]
    mov rsi, [rbp - PRC_B]
    mov rdx, [rbp - PRC_OP]
    call obj_richcompare_bool   ; err: -1 tested below
    mov r12, rax
    cmp qword [rbp - PRC_OA], 0
    je .prc_no_a
    mov rdi, [rbp - PRC_A]
    call obj_decref
.prc_no_a:
    cmp qword [rbp - PRC_OB], 0
    je .prc_no_b
    mov rdi, [rbp - PRC_B]
    call obj_decref
.prc_no_b:
    test r12, r12
    js .prc_fail
    jnz .prc_true
    RET_FALSE
    pop r12
    pop rbx
    leave
    ret
.prc_true:
    RET_TRUE
    pop r12
    pop rbx
    leave
    ret
.prc_drop_a_fail:
    cmp qword [rbp - PRC_OA], 0
    je .prc_fail
    mov rdi, [rbp - PRC_A]
    call obj_decref
.prc_fail:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_richcompare

;; ============================================================================
;; proxy_binop_common(rdi = a, rsi = b, rdx = PyNumberMethods slot offset) -> Value or 0
;; Unwraps proxy operands and calls a's or b's PyNumberMethods slot.
;; Fails: 0?
;; ============================================================================
PBO_A     equ 8
PBO_OA    equ 16
PBO_B     equ 24
PBO_OB    equ 32
PBO_SLOT  equ 40
PBO_RES   equ 48
PBO_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL proxy_binop_common, PBO_FRAME
    push rbx
    push r12
    mov [rbp - PBO_B], rsi
    mov [rbp - PBO_SLOT], rdx
    call proxy_unwrap           ; err: edx == -1 tested below
    test edx, edx
    js .pbo_fail
    mov [rbp - PBO_A], rax
    mov [rbp - PBO_OA], rdx
    mov rdi, [rbp - PBO_B]
    call proxy_unwrap           ; err: edx == -1 tested below
    test edx, edx
    js .pbo_drop_a_fail
    mov [rbp - PBO_B], rax
    mov [rbp - PBO_OB], rdx
    mov qword [rbp - PBO_RES], 0

    ; Try left operand's nb slot
    mov rdi, [rbp - PBO_A]
    call proxy_get_nb
    test rax, rax
    jz .pbo_try_right
    mov rcx, [rbp - PBO_SLOT]
    mov rax, [rax + rcx]
    test rax, rax
    jz .pbo_try_right
    mov rdi, [rbp - PBO_A]
    mov rsi, [rbp - PBO_B]
    call rax
    mov [rbp - PBO_RES], rax
    test rax, rax
    jnz .pbo_done
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pbo_done

.pbo_try_right:
    mov rdi, [rbp - PBO_B]
    call proxy_get_nb
    test rax, rax
    jz .pbo_done
    mov rcx, [rbp - PBO_SLOT]
    mov rax, [rax + rcx]
    test rax, rax
    jz .pbo_done
    mov rdi, [rbp - PBO_A]
    mov rsi, [rbp - PBO_B]
    call rax
    mov [rbp - PBO_RES], rax

.pbo_done:
    cmp qword [rbp - PBO_OA], 0
    je .pbo_no_a
    mov rdi, [rbp - PBO_A]
    call obj_decref
.pbo_no_a:
    cmp qword [rbp - PBO_OB], 0
    je .pbo_no_b
    mov rdi, [rbp - PBO_B]
    call obj_decref
.pbo_no_b:
    mov rax, [rbp - PBO_RES]
    pop r12
    pop rbx
    leave
    ret
.pbo_drop_a_fail:
    cmp qword [rbp - PBO_OA], 0
    je .pbo_fail
    mov rdi, [rbp - PBO_A]
    call obj_decref
.pbo_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_binop_common

;; proxy_get_nb(rdi = Value) -> rax = PyNumberMethods* or 0
DEF_FUNC_BARE_LOCAL proxy_get_nb
    V_TEST_INT_M rdi, rax
    jae .pgn_int
    test rdi, rdi
    jz .pgn_null
    V_TEST_PTR rdi, rax
    ja .pgn_float
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_number]
    ret
.pgn_int:
    extern int_number_methods
    lea rax, [rel int_number_methods]
    ret
.pgn_float:
    extern float_number_methods
    lea rax, [rel float_number_methods]
    ret
.pgn_null:
    xor eax, eax
    ret
END_FUNC proxy_get_nb

%macro PROXY_BINOP 2
DEF_FUNC_BARE proxy_nb_%1
    mov edx, PyNumberMethods.nb_%2
    jmp proxy_binop_common
END_FUNC proxy_nb_%1
%endmacro

PROXY_BINOP add,       add
PROXY_BINOP sub,       subtract
PROXY_BINOP mul,       multiply
PROXY_BINOP mod,       remainder
PROXY_BINOP divmod,    divmod
PROXY_BINOP lshift,    lshift
PROXY_BINOP rshift,    rshift
PROXY_BINOP and,       and
PROXY_BINOP xor,       xor
PROXY_BINOP or,        or
PROXY_BINOP floordiv,  floor_divide
PROXY_BINOP truediv,   true_divide
PROXY_BINOP matmul,    matmul
PROXY_BINOP iadd,      iadd
PROXY_BINOP isub,      isub
PROXY_BINOP imul,      imul
PROXY_BINOP imod,      irem
PROXY_BINOP ilshift,   ilshift
PROXY_BINOP irshift,   irshift
PROXY_BINOP iand,      iand
PROXY_BINOP ixor,      ixor
PROXY_BINOP ior,       ior
PROXY_BINOP ifloordiv, ifloor_divide
PROXY_BINOP itruediv,  itrue_divide
PROXY_BINOP imatmul,   imatmul

;; proxy_nb_pow(rdi = a, rsi = b) -> Value or 0
DEF_FUNC_BARE_LOCAL proxy_nb_pow
    mov edx, PyNumberMethods.nb_power
    jmp proxy_binop_common
END_FUNC proxy_nb_pow

;; proxy_nb_ipow(rdi = a, rsi = b) -> Value or 0
DEF_FUNC_BARE_LOCAL proxy_nb_ipow
    mov edx, PyNumberMethods.nb_ipow
    jmp proxy_binop_common
END_FUNC proxy_nb_ipow

;; proxy_unary_common(rdi = proxy, rsi = PyNumberMethods slot offset) -> Value or 0
DEF_FUNC_LOCAL proxy_unary_common, 16
    push rbx
    push r12
    mov rbx, rsi
    call proxy_referent
    ERR_NULL .puc_fail
    mov r12, rax
    mov rcx, [r12 + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_as_number]
    test rdx, rdx
    jz .puc_null
    mov rax, [rdx + rbx]
    test rax, rax
    jz .puc_null
    mov rdi, r12
    call rax
    jmp .puc_done
.puc_null:
    xor eax, eax
.puc_done:
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.puc_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_unary_common

%macro PROXY_UNARY 2
DEF_FUNC_BARE proxy_nb_%1
    mov esi, PyNumberMethods.nb_%2
    jmp proxy_unary_common
END_FUNC proxy_nb_%1
%endmacro

PROXY_UNARY neg,    negative
PROXY_UNARY pos,    positive
PROXY_UNARY abs,    absolute
PROXY_UNARY invert, invert
PROXY_UNARY int,    int
PROXY_UNARY float,  float
PROXY_UNARY index,  index

;; proxy_nb_bool(rdi = proxy) -> 1, 0, or -1
DEF_FUNC_LOCAL proxy_nb_bool, 8
    push rbx
    call proxy_referent
    ERR_NULL .pnb_fail
    mov rbx, rax
    mov rdi, rax
    call obj_is_true            ; err: -1 preserved across decref below
    push rax
    sub rsp, 8
    mov rdi, rbx
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.pnb_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC proxy_nb_bool

;; ============================================================================
;; ref_method_eq / ref_method_ne(rdi = args, rsi = nargs) -> Value or 0
;; Direct __eq__/__ne__ wrappers on weakref.ref (used by WeakMethod.__eq__/__ne__).
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL ref_method_eq
    cmp rsi, 2
    jne .rde_arity
    mov rax, [rdi]
    mov rsi, [rdi + ARG1]
    mov rdi, rax
    mov edx, CMP_EQ
    call ref_richcompare        ; err: 0 with exception vs NotImplemented checked below
    test rax, rax
    jnz .rde_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rde_ret
    lea rax, [rel notimpl_singleton]
    INCREF rax
.rde_ret:
    leave
    ret
.rde_arity:
    SET_EXC exc_TypeError_type, "__eq__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC ref_method_eq

;; ref_method_ne(rdi = args, rsi = nargs) -> Value or 0
;; Fails: 0
DEF_FUNC_LOCAL ref_method_ne
    cmp rsi, 2
    jne .rdn_arity
    mov rax, [rdi]
    mov rsi, [rdi + ARG1]
    mov rdi, rax
    mov edx, CMP_NE
    call ref_richcompare        ; err: 0 with exception vs NotImplemented checked below
    test rax, rax
    jnz .rdn_ret
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rdn_ret
    lea rax, [rel notimpl_singleton]
    INCREF rax
.rdn_ret:
    leave
    ret
.rdn_arity:
    SET_EXC exc_TypeError_type, "__ne__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC ref_method_ne

;; proxy_method_index(rdi = args, rsi = nargs) -> int Value or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_index, 8
    push rbx
    cmp rsi, 1
    jne .pdi_arity
    mov rdi, [rdi]
    call proxy_referent
    ERR_NULL .pdi_fail
    mov rbx, rax
    mov rcx, [rbx + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_as_number]
    test rdx, rdx
    jz .pdi_not_int
    mov rax, [rdx + PyNumberMethods.nb_index]
    test rax, rax
    jz .pdi_not_int
    mov rdi, rbx
    call rax
    push rax
    sub rsp, 8
    mov rdi, rbx
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.pdi_not_int:
    mov rsi, rbx
    CSTRING rdi, `'\x01' object cannot be interpreted as an integer`
    call set_type_error_with_name
    mov rdi, rbx
    call obj_decref
    jmp .pdi_fail
.pdi_arity:
    SET_EXC exc_TypeError_type, "__index__() takes no arguments"
.pdi_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC proxy_method_index

;; proxy_method_bytes(rdi = args, rsi = nargs) -> bytes Value or 0
;; Fails: 0
PDB_ARG   equ 8
PDB_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL proxy_method_bytes, PDB_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .pdb_arity
    mov rdi, [rdi]
    call proxy_referent
    ERR_NULL .pdb_fail
    mov rbx, rax
    mov [rbp - PDB_ARG], rax
    lea rdi, [rel bytes_type]
    lea rsi, [rbp - PDB_ARG]
    mov edx, 1
    extern bytes_type_call
    call bytes_type_call        ; err: 0 returned after dropping referent
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.pdb_arity:
    SET_EXC exc_TypeError_type, "__bytes__() takes no arguments"
.pdb_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_method_bytes

;; ============================================================================
;; Slot wrappers for weakref.ProxyType & weakref.CallableProxyType tp_dict
;; ============================================================================
%macro PROXY_UNARY_WRAP 2
;; proxy_method_%1(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_%1
    NO_KEYWORDS_RET "wrapper takes no keyword arguments", .fail
    mov rdi, [rdi + ARG0]
    call %2                     ; err: 0 propagated directly
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_%1
%endmacro

%macro PROXY_BINOP_WRAP 2
;; proxy_method_%1(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_%1
    NO_KEYWORDS_RET "wrapper takes no keyword arguments", .fail
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    call %2                     ; err: 0 propagated directly
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_%1
%endmacro

%macro PROXY_RBINOP_WRAP 2
;; proxy_method_%1(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_%1
    NO_KEYWORDS_RET "wrapper takes no keyword arguments", .fail
    mov rax, [rdi + ARG0]
    mov rdi, [rdi + ARG1]
    mov rsi, rax
    call %2                     ; err: 0 propagated directly
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_%1
%endmacro

%macro PROXY_CMP_WRAP 2
;; proxy_method_%1(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_%1
    NO_KEYWORDS_RET "wrapper takes no keyword arguments", .fail
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    mov edx, %2
    call proxy_richcompare      ; err: 0 propagated directly
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_%1
%endmacro

PROXY_UNARY_WRAP neg,    proxy_nb_neg
PROXY_UNARY_WRAP pos,    proxy_nb_pos
PROXY_UNARY_WRAP abs,    proxy_nb_abs
PROXY_UNARY_WRAP invert, proxy_nb_invert
PROXY_UNARY_WRAP int,    proxy_nb_int
PROXY_UNARY_WRAP float,  proxy_nb_float
PROXY_UNARY_WRAP repr,   proxy_repr
PROXY_UNARY_WRAP str,    proxy_str
PROXY_UNARY_WRAP iter,   proxy_iter

PROXY_BINOP_WRAP add,       proxy_nb_add
PROXY_BINOP_WRAP sub,       proxy_nb_sub
PROXY_BINOP_WRAP mul,       proxy_nb_mul
PROXY_BINOP_WRAP mod,       proxy_nb_mod
PROXY_BINOP_WRAP divmod,    proxy_nb_divmod
PROXY_BINOP_WRAP pow,       proxy_nb_pow
PROXY_BINOP_WRAP lshift,    proxy_nb_lshift
PROXY_BINOP_WRAP rshift,    proxy_nb_rshift
PROXY_BINOP_WRAP and,       proxy_nb_and
PROXY_BINOP_WRAP xor,       proxy_nb_xor
PROXY_BINOP_WRAP or,        proxy_nb_or
PROXY_BINOP_WRAP floordiv,  proxy_nb_floordiv
PROXY_BINOP_WRAP truediv,   proxy_nb_truediv
PROXY_BINOP_WRAP matmul,    proxy_nb_matmul
PROXY_BINOP_WRAP iadd,      proxy_nb_iadd
PROXY_BINOP_WRAP isub,      proxy_nb_isub
PROXY_BINOP_WRAP imul,      proxy_nb_imul
PROXY_BINOP_WRAP imod,      proxy_nb_imod
PROXY_BINOP_WRAP ipow,      proxy_nb_ipow
PROXY_BINOP_WRAP ilshift,   proxy_nb_ilshift
PROXY_BINOP_WRAP irshift,   proxy_nb_irshift
PROXY_BINOP_WRAP iand,      proxy_nb_iand
PROXY_BINOP_WRAP ixor,      proxy_nb_ixor
PROXY_BINOP_WRAP ior,       proxy_nb_ior
PROXY_BINOP_WRAP ifloordiv, proxy_nb_ifloordiv
PROXY_BINOP_WRAP itruediv,  proxy_nb_itruediv
PROXY_BINOP_WRAP imatmul,   proxy_nb_imatmul
PROXY_BINOP_WRAP getitem,   proxy_subscript
PROXY_BINOP_WRAP getattribute, proxy_getattr

PROXY_RBINOP_WRAP radd,      proxy_nb_add
PROXY_RBINOP_WRAP rsub,      proxy_nb_sub
PROXY_RBINOP_WRAP rmul,      proxy_nb_mul
PROXY_RBINOP_WRAP rmod,      proxy_nb_mod
PROXY_RBINOP_WRAP rdivmod,   proxy_nb_divmod
PROXY_RBINOP_WRAP rpow,      proxy_nb_pow
PROXY_RBINOP_WRAP rlshift,   proxy_nb_lshift
PROXY_RBINOP_WRAP rrshift,   proxy_nb_rshift
PROXY_RBINOP_WRAP rand,      proxy_nb_and
PROXY_RBINOP_WRAP rxor,      proxy_nb_xor
PROXY_RBINOP_WRAP ror,       proxy_nb_or
PROXY_RBINOP_WRAP rfloordiv, proxy_nb_floordiv
PROXY_RBINOP_WRAP rtruediv,  proxy_nb_truediv
PROXY_RBINOP_WRAP rmatmul,   proxy_nb_matmul

PROXY_CMP_WRAP lt, PY_LT
PROXY_CMP_WRAP le, PY_LE
PROXY_CMP_WRAP eq, PY_EQ
PROXY_CMP_WRAP ne, PY_NE
PROXY_CMP_WRAP gt, PY_GT
PROXY_CMP_WRAP ge, PY_GE

;; proxy_method_bool(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_bool
    NO_KEYWORDS_RET "__bool__() takes no keyword arguments", .fail
    mov rdi, [rdi + ARG0]
    call proxy_nb_bool
    ERR_M1 .fail
    lea rcx, [rel bool_true]
    test eax, eax
    jnz .ret_b
    lea rcx, [rel bool_false]
.ret_b:
    mov rax, rcx
    INCREF rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_bool

;; proxy_method_len(rdi = args, rsi = nargs) -> rax = int or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_len
    NO_KEYWORDS_RET "__len__() takes no keyword arguments", .fail
    mov rdi, [rdi + ARG0]
    call proxy_length
    ERR_M1 .fail
    mov rdi, rax
    call val_from_i64
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_len

;; proxy_method_contains(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_contains
    NO_KEYWORDS_RET "__contains__() takes no keyword arguments", .fail
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    call proxy_contains
    ERR_M1 .fail
    lea rcx, [rel bool_true]
    test eax, eax
    jnz .ret_b
    lea rcx, [rel bool_false]
.ret_b:
    mov rax, rcx
    INCREF rax
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_contains

;; proxy_method_setitem(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_setitem
    NO_KEYWORDS_RET "__setitem__() takes no keyword arguments", .fail
    mov rdx, [rdi + ARG2]
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    call proxy_ass_subscript
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_setitem

;; proxy_method_delitem(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_delitem
    NO_KEYWORDS_RET "__delitem__() takes no keyword arguments", .fail
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    xor edx, edx
    call proxy_ass_subscript
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_delitem

;; proxy_method_setattr(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_setattr
    NO_KEYWORDS_RET "__setattr__() takes no keyword arguments", .fail
    mov rdx, [rdi + ARG2]
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    call proxy_setattr
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_setattr

;; proxy_method_delattr(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_delattr
    NO_KEYWORDS_RET "__delattr__() takes no keyword arguments", .fail
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    xor edx, edx
    call proxy_setattr
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC proxy_method_delattr

;; proxy_method_next(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_next
    NO_KEYWORDS_RET "__next__() takes no keyword arguments", .fail
    mov rdi, [rdi + ARG0]
    call proxy_iternext
    ERR_PENDING .fail
    test rax, rax
    jnz .ret_v
    extern exc_StopIteration_type
    SET_EXC exc_StopIteration_type, ""
.fail:
    RET_NULL
.ret_v:
    leave
    ret
END_FUNC proxy_method_next

;; proxy_method_call(rdi = args, rsi = nargs) -> rax = Value or 0
;; CallableProxyType.__call__(self, *args, **kwargs)
;; Fails: 0
DEF_FUNC_LOCAL proxy_method_call
    mov rdx, rsi
    dec rdx
    lea rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    call proxy_call             ; err: 0 propagated directly
    leave
    ret
END_FUNC proxy_method_call

;; proxy_populate_dict(rdi = tp_dict) -> nothing
DEF_FUNC_LOCAL proxy_populate_dict, 8 ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    lea r12, [rel proxy_common_methods]
    extern add_method_to_dict_checked
.loop:
    mov rsi, [r12]
    test rsi, rsi
    jz .after_table
    mov rdx, [r12 + 8]
    mov ecx, [r12 + 16]
    mov r8d, [r12 + 20]
    mov rdi, rbx
    call add_method_to_dict_checked
    add r12, 24
    jmp .loop
.after_table:
    CSTRING rdi, "__hash__"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rsp + 8]
    call obj_decref
    add rsp, 16
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC proxy_populate_dict

;; proxy_install_methods() -> nothing; installs dunders on weakref and proxy types
DEF_FUNC_LOCAL proxy_install_methods, 8
    push rbx
    ; Install __eq__, __ne__, and __callback__ on weakref_type.
    mov rbx, [rel weakref_type + PyTypeObject.tp_dict]
    test rbx, rbx
    jz .pim_proxies
    mov rdi, rbx
    CSTRING rsi, "__eq__"
    lea rdx, [rel ref_method_eq]
    extern dict_add_builtin_func
    call dict_add_builtin_func
    mov rdi, rbx
    CSTRING rsi, "__ne__"
    lea rdx, [rel ref_method_ne]
    call dict_add_builtin_func
    extern dict_add_getattr
    mov rdi, rbx
    CSTRING rsi, "__callback__"
    lea rdx, [rel ref_getattr]
    call dict_add_getattr
    lea rdi, [rel weakref_type]
    extern type_stamp_methods
    call type_stamp_methods
    lea rdi, [rel weakref_type]
    extern type_bump_version
    call type_bump_version

.pim_proxies:
    call dict_new
    mov rbx, rax
    mov rdi, rbx
    call proxy_populate_dict
    mov rdi, rbx
    CSTRING rsi, "__reversed__"
    lea rdx, [rel proxy_method_reversed]
    call dict_add_builtin_func
    mov rdi, rbx
    CSTRING rsi, "__bytes__"
    lea rdx, [rel proxy_method_bytes]
    call dict_add_builtin_func
    mov [rel proxy_type + PyTypeObject.tp_dict], rbx
    lea rdi, [rel proxy_type]
    call type_stamp_methods
    lea rdi, [rel proxy_type]
    call type_bump_version

    call dict_new
    mov rbx, rax
    mov rdi, rbx
    call proxy_populate_dict
    extern add_method_to_dict_checked_kw
    mov rdi, rbx
    CSTRING rsi, "__call__"
    lea rdx, [rel proxy_method_call]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw
    mov [rel callableproxy_type + PyTypeObject.tp_dict], rbx
    lea rdi, [rel callableproxy_type]
    call type_stamp_methods
    lea rdi, [rel callableproxy_type]
    call type_bump_version
    pop rbx
    leave
    ret
END_FUNC proxy_install_methods

section .rodata
%macro PM_STR 2
pm_n_%1: db %2, 0
%endmacro
PM_STR abs,          "__abs__"
PM_STR add,          "__add__"
PM_STR and,          "__and__"
PM_STR bool,         "__bool__"
PM_STR contains,     "__contains__"
PM_STR delattr,      "__delattr__"
PM_STR delitem,      "__delitem__"
PM_STR divmod,       "__divmod__"
PM_STR eq,           "__eq__"
PM_STR float,        "__float__"
PM_STR floordiv,     "__floordiv__"
PM_STR ge,           "__ge__"
PM_STR getattribute, "__getattribute__"
PM_STR getitem,      "__getitem__"
PM_STR gt,           "__gt__"
PM_STR iadd,         "__iadd__"
PM_STR iand,         "__iand__"
PM_STR ifloordiv,    "__ifloordiv__"
PM_STR ilshift,      "__ilshift__"
PM_STR imatmul,      "__imatmul__"
PM_STR imod,         "__imod__"
PM_STR imul,         "__imul__"
PM_STR index,        "__index__"
PM_STR int,          "__int__"
PM_STR invert,       "__invert__"
PM_STR ior,          "__ior__"
PM_STR ipow,         "__ipow__"
PM_STR irshift,      "__irshift__"
PM_STR isub,         "__isub__"
PM_STR iter,         "__iter__"
PM_STR itruediv,     "__itruediv__"
PM_STR ixor,         "__ixor__"
PM_STR le,           "__le__"
PM_STR len,          "__len__"
PM_STR lshift,       "__lshift__"
PM_STR lt,           "__lt__"
PM_STR matmul,       "__matmul__"
PM_STR mod,          "__mod__"
PM_STR mul,          "__mul__"
PM_STR ne,           "__ne__"
PM_STR neg,          "__neg__"
PM_STR next,         "__next__"
PM_STR or,           "__or__"
PM_STR pos,          "__pos__"
PM_STR pow,          "__pow__"
PM_STR radd,         "__radd__"
PM_STR rand,         "__rand__"
PM_STR rdivmod,      "__rdivmod__"
PM_STR repr,         "__repr__"
PM_STR rfloordiv,    "__rfloordiv__"
PM_STR rlshift,      "__rlshift__"
PM_STR rmatmul,      "__rmatmul__"
PM_STR rmod,         "__rmod__"
PM_STR rmul,         "__rmul__"
PM_STR ror,          "__ror__"
PM_STR rpow,         "__rpow__"
PM_STR rrshift,      "__rrshift__"
PM_STR rshift,       "__rshift__"
PM_STR rsub,         "__rsub__"
PM_STR rtruediv,     "__rtruediv__"
PM_STR rxor,         "__rxor__"
PM_STR setattr,      "__setattr__"
PM_STR setitem,      "__setitem__"
PM_STR str,          "__str__"
PM_STR sub,          "__sub__"
PM_STR truediv,      "__truediv__"
PM_STR xor,          "__xor__"

align 8
proxy_common_methods:
%macro PM_ENT 4
    dq pm_n_%1, proxy_method_%2
    dd %3, %4
%endmacro
    PM_ENT abs,          abs,          1, 1
    PM_ENT add,          add,          2, 2
    PM_ENT and,          and,          2, 2
    PM_ENT bool,         bool,         1, 1
    PM_ENT contains,     contains,     2, 2
    PM_ENT delattr,      delattr,      2, 2
    PM_ENT delitem,      delitem,      2, 2
    PM_ENT divmod,       divmod,       2, 2
    PM_ENT eq,           eq,           2, 2
    PM_ENT float,        float,        1, 1
    PM_ENT floordiv,     floordiv,     2, 2
    PM_ENT ge,           ge,           2, 2
    PM_ENT getattribute, getattribute, 2, 2
    PM_ENT getitem,      getitem,      2, 2
    PM_ENT gt,           gt,           2, 2
    PM_ENT iadd,         iadd,         2, 2
    PM_ENT iand,         iand,         2, 2
    PM_ENT ifloordiv,    ifloordiv,    2, 2
    PM_ENT ilshift,      ilshift,      2, 2
    PM_ENT imatmul,      imatmul,      2, 2
    PM_ENT imod,         imod,         2, 2
    PM_ENT imul,         imul,         2, 2
    PM_ENT index,        index,        1, 1
    PM_ENT int,          int,          1, 1
    PM_ENT invert,       invert,       1, 1
    PM_ENT ior,          ior,          2, 2
    PM_ENT ipow,         ipow,         2, 2
    PM_ENT irshift,      irshift,      2, 2
    PM_ENT isub,         isub,         2, 2
    PM_ENT iter,         iter,         1, 1
    PM_ENT itruediv,     itruediv,     2, 2
    PM_ENT ixor,         ixor,         2, 2
    PM_ENT le,           le,           2, 2
    PM_ENT len,          len,          1, 1
    PM_ENT lshift,       lshift,       2, 2
    PM_ENT lt,           lt,           2, 2
    PM_ENT matmul,       matmul,       2, 2
    PM_ENT mod,          mod,          2, 2
    PM_ENT mul,          mul,          2, 2
    PM_ENT ne,           ne,           2, 2
    PM_ENT neg,          neg,          1, 1
    PM_ENT next,         next,         1, 1
    PM_ENT or,           or,           2, 2
    PM_ENT pos,          pos,          1, 1
    PM_ENT pow,          pow,          2, 2
    PM_ENT radd,         radd,         2, 2
    PM_ENT rand,         rand,         2, 2
    PM_ENT rdivmod,      rdivmod,      2, 2
    PM_ENT repr,         repr,         1, 1
    PM_ENT rfloordiv,    rfloordiv,    2, 2
    PM_ENT rlshift,      rlshift,      2, 2
    PM_ENT rmatmul,      rmatmul,      2, 2
    PM_ENT rmod,         rmod,         2, 2
    PM_ENT rmul,         rmul,         2, 2
    PM_ENT ror,          ror,          2, 2
    PM_ENT rpow,         rpow,         2, 2
    PM_ENT rrshift,      rrshift,      2, 2
    PM_ENT rshift,       rshift,       2, 2
    PM_ENT rsub,         rsub,         2, 2
    PM_ENT rtruediv,     rtruediv,     2, 2
    PM_ENT rxor,         rxor,         2, 2
    PM_ENT setattr,      setattr,      3, 3
    PM_ENT setitem,      setitem,      3, 3
    PM_ENT str,          str,          1, 1
    PM_ENT sub,          sub,          2, 2
    PM_ENT truediv,      truediv,      2, 2
    PM_ENT xor,          xor,          2, 2
    dq 0, 0, 0

wrm_name:              db "_weakref", 0
wrm_proxy:             db "proxy", 0
wrm_getweakrefcount:   db "getweakrefcount", 0
wrm_getweakrefs:       db "getweakrefs", 0
wrm_remove_dead:       db "_remove_dead_weakref", 0
wrm_ref:               db "ref", 0
wrm_ReferenceType:     db "ReferenceType", 0
wrm_ProxyType:         db "ProxyType", 0
wrm_CallableProxyType: db "CallableProxyType", 0
