; functools_lru.asm - native `_functools._lru_cache_wrapper` and `_lru_list_elem`.
;
; Implements CPython's Modules/_functoolsmodule.c LRU cache wrapper in x86-64
; assembly:
;   - `_lru_cache_wrapper(user_function, maxsize, typed, cache_info_type)`
;   - Three modes: uncached (maxsize == 0), unbounded (maxsize is None), and
;     bounded doubly-linked LRU ring (maxsize > 0).
;   - Descriptor protocol (tp_descr_get / __get__) so `@lru_cache`
;     binds methods cleanly, plus instance `__dict__` (`tp_dictoffset`) for
;     `functools.update_wrapper`.
;   - Methods: `cache_info`, `cache_clear`, `__reduce__`, `__copy__`,
;     `__deepcopy__`, `__get__`.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"

ASM_INIT

extern add_method_to_dict_checked
extern ap_free
extern ap_malloc
extern bool_false
extern bool_true
extern dict_del_opt
extern dict_get
extern dict_new
extern dict_set
extern dict_set_str
extern exc_OverflowError_type
extern exc_TypeError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern getset_descr_new
extern instance_getattr
extern instance_setattr
extern int_fits_i64
extern int_is_integer
extern int_type
extern math_bind_kw_named
extern method_new
extern none_singleton
extern obj_as_index
extern obj_call_n
extern obj_dealloc
extern obj_decref
extern obj_hash
extern obj_is_true
extern set_exception
extern str_from_cstr_heap
extern str_type
extern tuple_new
extern type_is_subtype
extern type_stamp_methods
extern type_type

; PyLruElemObject (56 bytes, non-GC; owned by cache dict)
struc PyLruElemObject
    OB_HEAD
    .le_prev:       resq 1  ; +24  borrowed ring link
    .le_next:       resq 1  ; +32  borrowed ring link
    .le_key:        resq 1  ; +40  owned Value
    .le_result:     resq 1  ; +48  owned Value
endstruc

; PyLruCacheObject (104 bytes, GC-tracked)
; Note: lc_root_prev (+24) and lc_root_next (+32) sit at the EXACT same offsets
; as PyLruElemObject.le_prev (+24) and .le_next (+32), so `self` itself acts
; as the circular ring sentinel without pointer adjustment!
struc PyLruCacheObject
    OB_HEAD
    .lc_root_prev:  resq 1  ; +24  MRU end (or self when empty)
    .lc_root_next:  resq 1  ; +32  LRU/oldest end (or self when empty)
    .lc_func:       resq 1  ; +40  owned Value
    .lc_cache:      resq 1  ; +48  owned PyDictObject*
    .lc_info_type:  resq 1  ; +56  owned Value
    .lc_dict:       resq 1  ; +64  owned PyDictObject* or 0 (tp_dictoffset)
    .lc_maxsize:    resq 1  ; +72  -1 = None (infinite), 0 = uncached, >0 = bounded
    .lc_typed:      resq 1  ; +80  0 or 1
    .lc_hits:       resq 1  ; +88
    .lc_misses:     resq 1  ; +96
endstruc

section .text

;; ============================================================================
;; lru_elem_dealloc(rdi = PyLruElemObject*) -> void
;; ============================================================================
LED_SELF  equ 8
LED_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL lru_elem_dealloc, LED_FRAME
    mov [rbp - LED_SELF], rdi
    mov rax, [rdi + PyLruElemObject.le_key]
    mov qword [rdi + PyLruElemObject.le_key], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - LED_SELF]
    mov rax, [rdi + PyLruElemObject.le_result]
    mov qword [rdi + PyLruElemObject.le_result], 0
    XDECREF_V rax, rcx
    mov rdi, [rbp - LED_SELF]
    call ap_free
    leave
    ret
END_FUNC lru_elem_dealloc

;; ============================================================================
;; lru_detach_ring_locked(rdi = PyLruCacheObject*) -> rax = detached head or 0
;; Detaches all ring nodes while caller holds OBJ_LOCK (or in tp_clear/dealloc).
;; Clears le_prev = 0 on every node and terminates the le_next chain with 0 so
;; the caller can release the ring's owned refs outside OBJ_LOCK.
;; ============================================================================
DEF_FUNC_BARE lru_detach_ring_locked
    mov rax, [rdi + PyLruCacheObject.lc_root_next]
    test rax, rax
    jz .empty
    cmp rax, rdi
    je .empty
    mov rcx, rax
.walk:
    mov qword [rcx + PyLruElemObject.le_prev], 0
    mov rdx, [rcx + PyLruElemObject.le_next]
    cmp rdx, rdi
    je .term
    test rdx, rdx
    jz .done_walk
    mov rcx, rdx
    jmp .walk
.term:
    mov qword [rcx + PyLruElemObject.le_next], 0
.done_walk:
    mov [rdi + PyLruCacheObject.lc_root_prev], rdi
    mov [rdi + PyLruCacheObject.lc_root_next], rdi
    ret
.empty:
    mov [rdi + PyLruCacheObject.lc_root_prev], rdi
    mov [rdi + PyLruCacheObject.lc_root_next], rdi
    xor eax, eax
    ret
END_FUNC lru_detach_ring_locked

;; ============================================================================
;; lru_free_detached_ring(rdi = PyLruElemObject* head or 0) -> void
;; Releases the ring's owned ref for every node in a detached le_next chain.
;; Must be called outside OBJ_LOCK.
;; ============================================================================
DEF_FUNC_LOCAL lru_free_detached_ring, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
.loop:
    test rbx, rbx
    jz .done
    mov rdi, rbx
    mov rbx, [rbx + PyLruElemObject.le_next]
    mov qword [rdi + PyLruElemObject.le_next], 0
    call obj_decref
    jmp .loop
.done:
    pop rbx
    leave
    ret
END_FUNC lru_free_detached_ring

;; ============================================================================
;; lru_cache_clear_fields(rdi = PyLruCacheObject*) -> void
;; Releases all owned Python references inside a PyLruCacheObject.
;; ============================================================================
LCC_SELF  equ 8
LCC_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL lru_cache_clear_fields, LCC_FRAME
    mov [rbp - LCC_SELF], rdi
    ; Detach ring nodes and release the ring's owned references first.
    call lru_detach_ring_locked
    mov rdi, rax
    call lru_free_detached_ring
    mov rdi, [rbp - LCC_SELF]

    mov rax, [rdi + PyLruCacheObject.lc_cache]
    mov qword [rdi + PyLruCacheObject.lc_cache], 0
    test rax, rax
    jz .no_cache
    mov rdi, rax
    call obj_decref
.no_cache:
    mov rdi, [rbp - LCC_SELF]
    mov rax, [rdi + PyLruCacheObject.lc_func]
    mov qword [rdi + PyLruCacheObject.lc_func], 0
    XDECREF_V rax, rcx

    mov rdi, [rbp - LCC_SELF]
    mov rax, [rdi + PyLruCacheObject.lc_info_type]
    mov qword [rdi + PyLruCacheObject.lc_info_type], 0
    XDECREF_V rax, rcx

    mov rdi, [rbp - LCC_SELF]
    mov rax, [rdi + PyLruCacheObject.lc_dict]
    mov qword [rdi + PyLruCacheObject.lc_dict], 0
    test rax, rax
    jz .done
    mov rdi, rax
    call obj_decref
.done:
    leave
    ret
END_FUNC lru_cache_clear_fields

;; ============================================================================
;; lru_cache_clear_slot(rdi = PyLruCacheObject*) -> int (0)
;; tp_clear slot.
;; ============================================================================
DEF_FUNC_LOCAL lru_cache_clear_slot
    call lru_cache_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC lru_cache_clear_slot

;; ============================================================================
;; lru_cache_dealloc(rdi = PyLruCacheObject*) -> void
;; tp_dealloc slot.
;; ============================================================================
DEF_FUNC_LOCAL lru_cache_dealloc, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call lru_cache_clear_fields
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC lru_cache_dealloc

;; ============================================================================
;; lru_cache_traverse(rdi = self) -> void
;; tp_traverse slot (apython GC ABI: visitor callback in r14).
;; ============================================================================
DEF_FUNC_LOCAL lru_cache_traverse, 0    ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi

    mov rdi, [rbx + PyLruCacheObject.lc_func]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyLruCacheObject.lc_cache]
    VISIT_PTR rdi
    mov rdi, [rbx + PyLruCacheObject.lc_info_type]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyLruCacheObject.lc_dict]
    VISIT_PTR rdi

    ; Walk the bounded LRU ring so non-GC PyLruElemObject key/result cycles
    ; are visible to the collector.
    mov r12, [rbx + PyLruCacheObject.lc_root_next]
.ring_loop:
    test r12, r12
    jz .done
    cmp r12, rbx
    je .done
    mov rdi, [r12 + PyLruElemObject.le_key]
    VISIT_V rdi, rax
    mov rdi, [r12 + PyLruElemObject.le_result]
    VISIT_V rdi, rax
    mov r12, [r12 + PyLruElemObject.le_next]
    jmp .ring_loop

.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC lru_cache_traverse

;; ============================================================================
;; lru_val_type(rdi = Value) -> rax = borrowed PyTypeObject*
;; Returns the exact PyTypeObject* of any encoded Value (immediate or pointer).
;; ============================================================================
DEF_FUNC_LOCAL lru_val_type
    V_IS_INT rdi, rcx
    jae .is_int
    V_IS_FLOAT rdi, rcx
    jb .is_float
    mov rax, [rdi + PyObject.ob_type]
    leave
    ret
.is_int:
    lea rax, [rel int_type]
    leave
    ret
.is_float:
    extern float_type
    lea rax, [rel float_type]
    leave
    ret
END_FUNC lru_val_type

;; ============================================================================
;; lru_make_key(rdi = args, rsi = npos, rdx = kwnames_or_0, rcx = typed)
;;   -> rax = owned cache key Value, or 0 on error
;; Mirrors CPython's lru_cache_make_key().
;; Fails: 0
;; ============================================================================
LMK_ARGS  equ 8
LMK_NPOS  equ 16
LMK_KW    equ 24
LMK_NKW   equ 32
LMK_TYPED equ 40
LMK_TUP   equ 48
LMK_FRAME equ 48                        ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL lru_make_key, LMK_FRAME
    push rbx
    push r12
    mov [rbp - LMK_ARGS], rdi
    mov [rbp - LMK_NPOS], rsi
    mov [rbp - LMK_KW], rdx
    mov [rbp - LMK_TYPED], rcx

    xor eax, eax
    test rdx, rdx
    jz .no_kw
    mov rax, [rdx + PyTupleObject.ob_size]
.no_kw:
    mov [rbp - LMK_NKW], rax

    ; Fast path: !typed && nkw == 0
    test rcx, rcx
    jnz .general
    test rax, rax
    jnz .general

    cmp rsi, 1
    jne .pos_tuple
    ; Single positional arg: unwrap exact str or exact int
    mov rax, [rdi]
    V_IS_INT rax, rdx
    jae .ret_scalar
    V_TEST_PTR rax, rdx
    ja .pos_tuple
    test rax, rax
    jz .pos_tuple
    mov rdx, [rax + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rdx, rcx
    je .ret_scalar
    lea rcx, [rel int_type]
    cmp rdx, rcx
    je .ret_scalar
    jmp .pos_tuple

.ret_scalar:
    INCREF_V rax, rdx
    pop r12
    pop rbx
    leave
    ret

.pos_tuple:
    mov rdi, [rbp - LMK_NPOS]
    call tuple_new
    mov [rbp - LMK_TUP], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    mov r12, [rbp - LMK_ARGS]
    xor ecx, ecx
.pt_loop:
    cmp rcx, [rbp - LMK_NPOS]
    jae .ret_tup
    mov rax, [r12 + rcx*8]
    INCREF_V rax, rdx
    mov [rbx + rcx*8], rax
    inc rcx
    jmp .pt_loop

.general:
    ; key_size = npos + (nkw ? 2*nkw + 1 : 0) + (typed ? npos + nkw : 0)
    mov rdi, [rbp - LMK_NPOS]
    mov rax, [rbp - LMK_NKW]
    test rax, rax
    jz .sz_no_kw
    lea rdi, [rdi + rax*2 + 1]
.sz_no_kw:
    cmp qword [rbp - LMK_TYPED], 0
    je .sz_done
    add rdi, [rbp - LMK_NPOS]
    add rdi, [rbp - LMK_NKW]
.sz_done:
    call tuple_new
    mov [rbp - LMK_TUP], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    xor r12d, r12d                      ; write cursor

    ; 1. Positional args
    mov r8, [rbp - LMK_ARGS]
    xor ecx, ecx
.g_pos:
    cmp rcx, [rbp - LMK_NPOS]
    jae .g_kw
    mov rax, [r8 + rcx*8]
    INCREF_V rax, rdx
    mov [rbx + r12*8], rax
    inc r12
    inc rcx
    jmp .g_pos

.g_kw:
    mov r9, [rbp - LMK_NKW]
    test r9, r9
    jz .g_typed
    ; Sentinel kwd_mark
    lea rax, [rel lru_kwd_mark]
    INCREF rax
    mov [rbx + r12*8], rax
    inc r12

    mov r8, [rbp - LMK_KW]
    mov r8, [r8 + PyTupleObject.ob_item] ; kw name ptrs
    mov r10, [rbp - LMK_ARGS]
    mov rax, [rbp - LMK_NPOS]
    lea r10, [r10 + rax*8]              ; kw value ptrs
    xor ecx, ecx
.g_kw_loop:
    cmp rcx, r9
    jae .g_typed
    mov rax, [r8 + rcx*8]
    INCREF rax
    mov [rbx + r12*8], rax
    inc r12
    mov rax, [r10 + rcx*8]
    INCREF_V rax, rdx
    mov [rbx + r12*8], rax
    inc r12
    inc rcx
    jmp .g_kw_loop

.g_typed:
    cmp qword [rbp - LMK_TYPED], 0
    je .ret_tup
    ; Append type(v) for each positional and keyword value
    mov r9, [rbp - LMK_NPOS]
    add r9, [rbp - LMK_NKW]
    xor ecx, ecx
.g_type_loop:
    cmp rcx, r9
    jae .ret_tup
    push rcx
    push r9
    mov r8, [rbp - LMK_ARGS]
    mov rdi, [r8 + rcx*8]
    call lru_val_type
    INCREF rax
    mov [rbx + r12*8], rax
    inc r12
    pop r9
    pop rcx
    inc rcx
    jmp .g_type_loop

.ret_tup:
    mov rax, [rbp - LMK_TUP]
    pop r12
    pop rbx
    leave
    ret
END_FUNC lru_make_key

;; ============================================================================
;; lru_cache_call(rdi = PyLruCacheObject*, rsi = args, rdx = nargs) -> Value
;; tp_call slot.
;; Fails: 0
;; ============================================================================
LCALL_SELF  equ 8
LCALL_ARGS  equ 16
LCALL_NARGS equ 24
LCALL_KW    equ 32
LCALL_NPOS  equ 40
LCALL_KEY   equ 48
LCALL_RES   equ 56
LCALL_LINK  equ 64
LCALL_CACHE equ 72
LCALL_OLD   equ 80
LCALL_FRAME equ 88                      ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL lru_cache_call, LCALL_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - LCALL_SELF], rdi
    mov [rbp - LCALL_ARGS], rsi
    mov [rbp - LCALL_NARGS], rdx
    mov qword [rbp - LCALL_CACHE], 0
    mov qword [rbp - LCALL_OLD], 0

    ; Capture and clear kw_names_pending immediately
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - LCALL_KW], rax

    ; Compute npos = nargs - nkw
    mov rcx, rdx
    test rax, rax
    jz .have_npos
    sub rcx, [rax + PyTupleObject.ob_size]
.have_npos:
    mov [rbp - LCALL_NPOS], rcx

    ; Case 1: uncached (maxsize == 0)
    cmp qword [rbx + PyLruCacheObject.lc_maxsize], 0
    je .uncached

    ; Build cache key
    mov rdi, [rbp - LCALL_ARGS]
    mov rsi, [rbp - LCALL_NPOS]
    mov rdx, [rbp - LCALL_KW]
    mov rcx, [rbx + PyLruCacheObject.lc_typed]
    call lru_make_key
    ERR_NULL .fail
    mov [rbp - LCALL_KEY], rax

    ; Validate key is hashable before calling user function (matches CPython)
    mov rdi, rax
    call obj_hash
    ERR_M1 .fail_key

    ; Snapshot an owned reference to lc_cache under OBJ_LOCK so a concurrent
    ; cache_clear() cannot free the dict during dict_get.
    OBJ_LOCK rbx
    mov rax, [rbx + PyLruCacheObject.lc_cache]
    INCREF rax
    mov [rbp - LCALL_CACHE], rax
    OBJ_UNLOCK rbx

    ; Case 2: infinite (maxsize < 0)
    cmp qword [rbx + PyLruCacheObject.lc_maxsize], 0
    jl .infinite

    ; Case 3: bounded (maxsize > 0)
    mov rdi, [rbp - LCALL_CACHE]
    mov rsi, [rbp - LCALL_KEY]
    call dict_get                       ; owned PyLruElemObject* or 0
    ERR_DICT_GET .fail_key_cache
    test rax, rax
    jz .bounded_miss

    ; Hit! Move link to MRU end under OBJ_LOCK (le_result is immutable)
    mov [rbp - LCALL_LINK], rax
    OBJ_LOCK rbx
    ; Verify link is still in ring (le_prev != 0; cleared under OBJ_LOCK on evict/clear)
    mov rcx, [rax + PyLruElemObject.le_prev]
    test rcx, rcx
    jz .b_hit_res
    mov rdx, [rax + PyLruElemObject.le_next]
    test rdx, rdx
    jz .b_hit_res
    ; Extract link: prev->next = next; next->prev = prev
    mov [rcx + PyLruElemObject.le_next], rdx
    mov [rdx + PyLruElemObject.le_prev], rcx
    ; Append at MRU end (before root = rbx): last = root->prev
    mov rcx, [rbx + PyLruCacheObject.lc_root_prev]
    mov [rcx + PyLruElemObject.le_next], rax
    mov [rbx + PyLruCacheObject.lc_root_prev], rax
    mov [rax + PyLruElemObject.le_prev], rcx
    mov [rax + PyLruElemObject.le_next], rbx
.b_hit_res:
    inc qword [rbx + PyLruCacheObject.lc_hits]
    mov rcx, [rax + PyLruElemObject.le_result]
    INCREF_V rcx, rdx
    mov [rbp - LCALL_RES], rcx
    OBJ_UNLOCK rbx

    mov rdi, [rbp - LCALL_LINK]
    call obj_decref
    mov rdi, [rbp - LCALL_CACHE]
    call obj_decref
    mov rax, [rbp - LCALL_KEY]
    DECREF_V rax, rcx
    mov rax, [rbp - LCALL_RES]
    pop rbx
    leave
    ret

.bounded_miss:
    ; Release initial cache snapshot before running arbitrary user code
    mov rdi, [rbp - LCALL_CACHE]
    mov qword [rbp - LCALL_CACHE], 0
    call obj_decref

    ; Call user function unlocked
    mov rax, [rbp - LCALL_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, [rbx + PyLruCacheObject.lc_func]
    mov rsi, [rbp - LCALL_ARGS]
    mov rdx, [rbp - LCALL_NARGS]
    call obj_call_n                     ; err: checked after clearing kw_names_pending
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rax, rax
    jz .fail_key
    mov [rbp - LCALL_RES], rax

    ; Grab current lc_cache snapshot under OBJ_LOCK
    OBJ_LOCK rbx
    mov rax, [rbx + PyLruCacheObject.lc_cache]
    INCREF rax
    mov [rbp - LCALL_CACHE], rax
    OBJ_UNLOCK rbx

    ; Re-check if key was inserted reentrantly during func call
    mov rdi, [rbp - LCALL_CACHE]
    mov rsi, [rbp - LCALL_KEY]
    call dict_get
    ERR_DICT_GET .fail_key_res_cache
    test rax, rax
    jz .bounded_store
    ; Already inserted reentrantly: just release temp ref and count miss
    mov rdi, rax
    call obj_decref
    OBJ_LOCK rbx
    inc qword [rbx + PyLruCacheObject.lc_misses]
    OBJ_UNLOCK rbx
    mov rdi, [rbp - LCALL_CACHE]
    call obj_decref
    mov rax, [rbp - LCALL_KEY]
    DECREF_V rax, rcx
    mov rax, [rbp - LCALL_RES]
    pop rbx
    leave
    ret

.bounded_store:
    ; Always allocate a fresh immutable PyLruElemObject (never reuse evicted
    ; nodes in place, so concurrent hit threads reading le_result are race-free).
    mov edi, PyLruElemObject_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel lru_elem_type]
    mov [rax + PyObject.ob_type], rcx
    mov qword [rax + PyLruElemObject.le_prev], 0
    mov qword [rax + PyLruElemObject.le_next], 0
    mov rdx, [rbp - LCALL_KEY]
    INCREF_V rdx, rcx
    mov [rax + PyLruElemObject.le_key], rdx
    mov rdx, [rbp - LCALL_RES]
    INCREF_V rdx, rcx
    mov [rax + PyLruElemObject.le_result], rdx
    mov [rbp - LCALL_LINK], rax

    mov rdi, [rbp - LCALL_CACHE]
    mov rsi, [rbp - LCALL_KEY]
    mov rdx, rax
    call dict_set
    ERR_M1 .b_new_err

    ; Link into MRU end and optionally evict LRU oldest under OBJ_LOCK.
    ; The ring holds its own owned ref on every linked node.
    mov qword [rbp - LCALL_OLD], 0
    OBJ_LOCK rbx
    inc qword [rbx + PyLruCacheObject.lc_misses]
    mov rax, [rbp - LCALL_CACHE]
    cmp rax, [rbx + PyLruCacheObject.lc_cache]
    jne .b_store_unlock                 ; cache_clear() ran concurrently; do not link stale node
    mov rax, [rbp - LCALL_LINK]
    INCREF rax                          ; ring's owned reference
    mov rcx, [rbx + PyLruCacheObject.lc_root_prev]
    mov [rcx + PyLruElemObject.le_next], rax
    mov [rbx + PyLruCacheObject.lc_root_prev], rax
    mov [rax + PyLruElemObject.le_prev], rcx
    mov [rax + PyLruElemObject.le_next], rbx

    ; Evict oldest if dict size exceeds maxsize
    mov rcx, [rbp - LCALL_CACHE]
    mov rcx, [rcx + PyDictObject.ob_size]
    cmp rcx, [rbx + PyLruCacheObject.lc_maxsize]
    jle .b_store_unlock
    mov rdx, [rbx + PyLruCacheObject.lc_root_next]
    cmp rdx, rbx
    je .b_store_unlock
    cmp rdx, rax
    je .b_store_unlock
    ; Unlink oldest; ring's owned ref transfers to [rbp - LCALL_OLD]
    mov r8, [rdx + PyLruElemObject.le_next]
    mov [rbx + PyLruCacheObject.lc_root_next], r8
    mov [r8 + PyLruElemObject.le_prev], rbx
    mov qword [rdx + PyLruElemObject.le_prev], 0
    mov qword [rdx + PyLruElemObject.le_next], 0
    mov [rbp - LCALL_OLD], rdx
.b_store_unlock:
    OBJ_UNLOCK rbx

    ; Delete evicted key from cache dict outside OBJ_LOCK, then drop ring ref
    mov rdx, [rbp - LCALL_OLD]
    test rdx, rdx
    jz .b_store_done
    mov rdi, [rbp - LCALL_CACHE]
    mov rsi, [rdx + PyLruElemObject.le_key]
    call dict_del_opt                   ; err: -1 without exc means already removed
    mov rdi, [rbp - LCALL_OLD]
    call obj_decref
    ERR_PENDING .b_new_err

.b_store_done:
    mov rdi, [rbp - LCALL_LINK]
    call obj_decref                     ; dict + ring hold their own refs
    mov rdi, [rbp - LCALL_CACHE]
    call obj_decref
    mov rax, [rbp - LCALL_KEY]
    DECREF_V rax, rcx
    mov rax, [rbp - LCALL_RES]
    pop rbx
    leave
    ret

.b_new_err:
    mov rdi, [rbp - LCALL_LINK]
    call obj_decref
    jmp .fail_key_res_cache

.infinite:
    mov rdi, [rbp - LCALL_CACHE]
    mov rsi, [rbp - LCALL_KEY]
    call dict_get
    ERR_DICT_GET .fail_key_cache
    test rax, rax
    jz .inf_miss
    mov [rbp - LCALL_RES], rax
    OBJ_LOCK rbx
    inc qword [rbx + PyLruCacheObject.lc_hits]
    OBJ_UNLOCK rbx
    mov rdi, [rbp - LCALL_CACHE]
    call obj_decref
    mov rax, [rbp - LCALL_KEY]
    DECREF_V rax, rcx
    mov rax, [rbp - LCALL_RES]
    pop rbx
    leave
    ret

.inf_miss:
    mov rdi, [rbp - LCALL_CACHE]
    mov qword [rbp - LCALL_CACHE], 0
    call obj_decref

    mov rax, [rbp - LCALL_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, [rbx + PyLruCacheObject.lc_func]
    mov rsi, [rbp - LCALL_ARGS]
    mov rdx, [rbp - LCALL_NARGS]
    call obj_call_n                     ; err: checked after clearing kw_names_pending
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rax, rax
    jz .fail_key
    mov [rbp - LCALL_RES], rax

    OBJ_LOCK rbx
    mov rax, [rbx + PyLruCacheObject.lc_cache]
    INCREF rax
    mov [rbp - LCALL_CACHE], rax
    OBJ_UNLOCK rbx

    mov rdi, [rbp - LCALL_CACHE]
    mov rsi, [rbp - LCALL_KEY]
    mov rdx, [rbp - LCALL_RES]
    call dict_set
    ERR_M1 .fail_key_res_cache

    OBJ_LOCK rbx
    inc qword [rbx + PyLruCacheObject.lc_misses]
    OBJ_UNLOCK rbx
    mov rdi, [rbp - LCALL_CACHE]
    call obj_decref
    mov rax, [rbp - LCALL_KEY]
    DECREF_V rax, rcx
    mov rax, [rbp - LCALL_RES]
    pop rbx
    leave
    ret

.uncached:
    OBJ_LOCK rbx
    inc qword [rbx + PyLruCacheObject.lc_misses]
    OBJ_UNLOCK rbx
    mov rax, [rbp - LCALL_KW]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, [rbx + PyLruCacheObject.lc_func]
    mov rsi, [rbp - LCALL_ARGS]
    mov rdx, [rbp - LCALL_NARGS]
    call obj_call_n                     ; err: propagated directly after clearing kw_names_pending
    mov qword [gs:ThreadState.kw_names_pending], 0
    pop rbx
    leave
    ret

.fail_key_res_cache:
    mov rdi, [rbp - LCALL_CACHE]
    test rdi, rdi
    jz .fail_key_res
    call obj_decref
.fail_key_res:
    mov rax, [rbp - LCALL_RES]
    DECREF_V rax, rcx
    jmp .fail_key
.fail_key_cache:
    mov rdi, [rbp - LCALL_CACHE]
    test rdi, rdi
    jz .fail_key
    call obj_decref
.fail_key:
    mov rax, [rbp - LCALL_KEY]
    DECREF_V rax, rcx
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC lru_cache_call

;; ============================================================================
;; lru_cache_type_new(rdi = cls, rsi = args, rdx = nargs)
;;   -> (PyLruCacheObject*, heap ptr) or (0, 0)
;; tp_new slot: _lru_cache_wrapper(user_function, maxsize, typed, cache_info_type)
;; ============================================================================
LCN_CLS    equ 8
LCN_ARGS   equ 16
LCN_NPOS   equ 24
LCN_KW0    equ 32                       ; user_function (at rbp - 56..32)
LCN_KW1    equ 40
LCN_KW2    equ 48
LCN_KW3    equ 56                       ; lowest addr: [rbp-56]=kw0, -48=kw1, -40=kw2, -32=kw3
LCN_MAXSZ  equ 64
LCN_TYPED  equ 72
LCN_CACHE  equ 80
LCN_FRAME  equ 88                       ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL lru_cache_type_new, LCN_FRAME
    push rbx
    mov [rbp - LCN_CLS], rdi
    mov [rbp - LCN_ARGS], rsi
    xor eax, eax
    mov [rbp - LCN_KW0], rax
    mov [rbp - LCN_KW1], rax
    mov [rbp - LCN_KW2], rax
    mov [rbp - LCN_KW3], rax

    ; Bind kwargs via math_bind_kw_named(args, nargs, kwnames, out_arr, fn_name)
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel lru_new_kwnames]
    lea rcx, [rbp - LCN_KW3]
    lea r8, [rel lru_n_wrapper]
    call math_bind_kw_named
    ERR_M1 .fail
    mov [rbp - LCN_NPOS], rax
    cmp rax, 4
    ja .too_many

    ; Merge positional args 0..npos-1 into [rbp - LCN_KW3 + i*8]
    mov rbx, [rbp - LCN_ARGS]
    xor ecx, ecx
.merge:
    cmp rcx, [rbp - LCN_NPOS]
    jae .merge_done
    lea rdx, [rbp - LCN_KW3]
    cmp qword [rdx + rcx*8], 0
    jne .dup_arg
    mov rax, [rbx + rcx*8]
    mov [rdx + rcx*8], rax
    inc rcx
    jmp .merge
.merge_done:

    ; Check all 4 required args are present
    cmp qword [rbp - LCN_KW3], 0
    je .missing
    cmp qword [rbp - LCN_KW2], 0
    je .missing
    cmp qword [rbp - LCN_KW1], 0
    je .missing
    cmp qword [rbp - LCN_KW0], 0
    je .missing

    ; 1. Validate user_function is callable
    mov rax, [rbp - LCN_KW3]
    V_TEST_PTR rax, rcx
    ja .not_callable
    mov rcx, [rax + PyObject.ob_type]
    cmp qword [rcx + PyTypeObject.tp_call], 0
    je .not_callable

    ; 2. Validate maxsize (None or integer)
    mov rdi, [rbp - LCN_KW2]
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .maxsz_none
    call int_is_integer
    test eax, eax
    jz .bad_maxsz
    mov rdi, [rbp - LCN_KW2]
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - LCN_MAXSZ], rax
    mov rdi, [rbp - LCN_KW2]
    call int_fits_i64
    test eax, eax
    jz .maxsz_overflow
    mov rax, [rbp - LCN_MAXSZ]
    test rax, rax
    jns .parse_typed
    mov qword [rbp - LCN_MAXSZ], 0      ; negative maxsize clamps to 0
    jmp .parse_typed
.maxsz_none:
    mov qword [rbp - LCN_MAXSZ], -1

.parse_typed:
    mov rdi, [rbp - LCN_KW1]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - LCN_TYPED], rax

    call dict_new
    test rax, rax
    jz .fail
    mov [rbp - LCN_CACHE], rax

    mov edi, PyLruCacheObject_size
    mov rsi, [rbp - LCN_CLS]
    call gc_alloc
    test rax, rax
    jz .fail_cache

    mov [rax + PyLruCacheObject.lc_root_prev], rax
    mov [rax + PyLruCacheObject.lc_root_next], rax
    mov rcx, [rbp - LCN_KW3]
    INCREF_V rcx, rdx
    mov [rax + PyLruCacheObject.lc_func], rcx
    mov rcx, [rbp - LCN_CACHE]
    mov [rax + PyLruCacheObject.lc_cache], rcx
    mov rcx, [rbp - LCN_KW0]
    INCREF_V rcx, rdx
    mov [rax + PyLruCacheObject.lc_info_type], rcx
    mov qword [rax + PyLruCacheObject.lc_dict], 0
    mov rcx, [rbp - LCN_MAXSZ]
    mov [rax + PyLruCacheObject.lc_maxsize], rcx
    mov rcx, [rbp - LCN_TYPED]
    mov [rax + PyLruCacheObject.lc_typed], rcx
    mov qword [rax + PyLruCacheObject.lc_hits], 0
    mov qword [rax + PyLruCacheObject.lc_misses], 0

    mov rbx, rax
    mov rdi, rax
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret

.fail_cache:
    mov rdi, [rbp - LCN_CACHE]
    call obj_decref
    jmp .fail
.too_many:
    FAIL exc_TypeError_type, "lru_cache() takes at most 4 arguments", .fail
.dup_arg:
    FAIL exc_TypeError_type, "lru_cache() got multiple values for argument", .fail
.missing:
    FAIL exc_TypeError_type, "lru_cache() missing required argument", .fail
.not_callable:
    FAIL exc_TypeError_type, "the first argument must be callable", .fail
.bad_maxsz:
    FAIL exc_TypeError_type, "maxsize should be integer or None", .fail
.maxsz_overflow:
    FAIL exc_OverflowError_type, "Python int too large to convert to C ssize_t", .fail
.fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC lru_cache_type_new

;; ============================================================================
;; lru_m_cache_info(rdi = args, rsi = nargs) -> _CacheInfo instance or 0
;; ============================================================================
LCI_A3    equ 8                         ; args[3] = currsize
LCI_A2    equ 16                        ; args[2] = maxsize or None
LCI_A1    equ 24                        ; args[1] = misses
LCI_A0    equ 32                        ; args[0] = hits (at lowest addr rbp - 32)
LCI_RES   equ 40
LCI_S1    equ 48            ; spill slots, by nesting depth
LCI_S2    equ 56
LCI_S3    equ 64
LCI_S4    equ 72
LCI_FRAME equ 72            ; 40 + 32 slots, + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL lru_m_cache_info, LCI_FRAME
    push rbx
    NO_KEYWORDS_RET "cache_info() takes no keyword arguments", .fail
    mov rbx, [rdi]

    OBJ_LOCK rbx
    mov rdi, [rbx + PyLruCacheObject.lc_hits]
    mov rsi, [rbx + PyLruCacheObject.lc_misses]
    mov rdx, [rbx + PyLruCacheObject.lc_maxsize]
    mov rax, [rbx + PyLruCacheObject.lc_cache]
    mov rcx, [rax + PyDictObject.ob_size]
    mov [rbp - LCI_S1], rcx
    mov [rbp - LCI_S2], rdx
    mov [rbp - LCI_S3], rsi
    mov [rbp - LCI_S4], rdi
    OBJ_UNLOCK rbx

    mov rdi, [rbp - LCI_S4]
    call val_from_i64
    mov [rbp - LCI_A0], rax

    mov rdi, [rbp - LCI_S3]
    call val_from_i64
    mov [rbp - LCI_A1], rax

    mov rdi, [rbp - LCI_S2]
    test rdi, rdi
    js .maxsz_is_none
    call val_from_i64
    mov [rbp - LCI_A2], rax
    jmp .do_curr
.maxsz_is_none:
    lea rax, [rel none_singleton]
    INCREF rax
    mov [rbp - LCI_A2], rax

.do_curr:
    mov rdi, [rbp - LCI_S1]
    call val_from_i64
    mov [rbp - LCI_A3], rax

    mov rdi, [rbx + PyLruCacheObject.lc_info_type]
    lea rsi, [rbp - LCI_A0]
    mov edx, 4
    call obj_call_n                     ; err: checked after releasing temp args
    mov [rbp - LCI_RES], rax

    mov rax, [rbp - LCI_A0]
    DECREF_V rax, rcx
    mov rax, [rbp - LCI_A1]
    DECREF_V rax, rcx
    mov rax, [rbp - LCI_A2]
    DECREF_V rax, rcx
    mov rax, [rbp - LCI_A3]
    DECREF_V rax, rcx

    mov rax, [rbp - LCI_RES]
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC lru_m_cache_info

;; ============================================================================
;; lru_m_cache_clear(rdi = args, rsi = nargs) -> None
;; ============================================================================
LMC_OLD   equ 8
LMC_RING  equ 16
LMC_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL lru_m_cache_clear, LMC_FRAME
    push rbx
    NO_KEYWORDS_RET "cache_clear() takes no keyword arguments", .fail
    mov rbx, [rdi]
    call dict_new
    test rax, rax
    jz .fail
    mov [rbp - LMC_OLD], rax            ; temporarily hold new_dict across detach
    OBJ_LOCK rbx
    mov rdi, rbx
    call lru_detach_ring_locked
    mov [rbp - LMC_RING], rax
    mov qword [rbx + PyLruCacheObject.lc_hits], 0
    mov qword [rbx + PyLruCacheObject.lc_misses], 0
    mov rax, [rbp - LMC_OLD]            ; new_dict
    mov rdi, [rbx + PyLruCacheObject.lc_cache]
    mov [rbx + PyLruCacheObject.lc_cache], rax
    mov [rbp - LMC_OLD], rdi            ; old_dict
    OBJ_UNLOCK rbx
    mov rdi, [rbp - LMC_RING]
    call lru_free_detached_ring
    mov rdi, [rbp - LMC_OLD]
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    LOAD_NONE rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC lru_m_cache_clear

;; ============================================================================
;; lru_m_get(rdi = args, rsi = nargs) -> self or bound method
;; __get__(self, obj, objtype=None)
;; ============================================================================
DEF_FUNC_LOCAL lru_m_get
    NO_KEYWORDS_RET "__get__() takes no keyword arguments", .fail
    mov rax, [rdi + 8]                  ; obj
    lea rcx, [rel none_singleton]
    cmp rax, rcx
    je .unbound
    test rax, rax
    jz .unbound
    mov rsi, rax
    mov rdi, [rdi]
    call method_new
    leave
    ret
.unbound:
    mov rax, [rdi]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC lru_m_get

;; ============================================================================
;; lru_tp_descr_get(rdi = lru, rsi = obj_or_0, rdx = owner) -> rax Value
;; ============================================================================
DEF_FUNC_BARE lru_tp_descr_get
    test rsi, rsi
    jz .ltdg_self
    jmp method_new
.ltdg_self:
    mov rax, rdi
    INCREF rax
    ret
END_FUNC lru_tp_descr_get

;; ============================================================================
;; lru_m_copy(rdi = args, rsi = nargs) -> self
;; __copy__(self) / __deepcopy__(self, memo)
;; ============================================================================
DEF_FUNC_LOCAL lru_m_copy
    NO_KEYWORDS_RET "__copy__() takes no keyword arguments", .fail
    mov rax, [rdi]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC lru_m_copy

;; ============================================================================
;; lru_m_reduce(rdi = args, rsi = nargs) -> self.__qualname__ or 0
;; __reduce__(self) -> getattr(self, "__qualname__")
;; ============================================================================
LMR_SELF  equ 8
LMR_NAME  equ 16
LMR_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL lru_m_reduce, LMR_FRAME
    NO_KEYWORDS_RET "__reduce__() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - LMR_SELF], rax
    lea rdi, [rel lru_n_qualname]
    call str_from_cstr_heap
    mov [rbp - LMR_NAME], rax
    mov rdi, [rbp - LMR_SELF]
    mov rsi, rax
    call instance_getattr               ; err: propagated as return value (0 on AttributeError)
    push rax
    sub rsp, 8
    mov rdi, [rbp - LMR_NAME]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC lru_m_reduce

;; ============================================================================
;; lru_init_type() -> void
;; Populates lru_cache_type.tp_dict once during functools_module_create.
;; ============================================================================
global lru_init_type
DEF_FUNC lru_init_type, 8               ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel lru_n_cache_info]
    lea rdx, [rel lru_m_cache_info]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lru_n_cache_clear]
    lea rdx, [rel lru_m_cache_clear]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lru_n_get]
    lea rdx, [rel lru_m_get]
    mov ecx, 2
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lru_n_reduce]
    lea rdx, [rel lru_m_reduce]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lru_n_copy]
    lea rdx, [rel lru_m_copy]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel lru_n_deepcopy]
    lea rdx, [rel lru_m_copy]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    lea rax, [rel lru_cache_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    pop rbx
    leave
    ret
END_FUNC lru_init_type

section .data
align 8
; Immortal sentinel object delimiting positional args from kwargs in cache keys
lru_kwd_mark:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    extern object_type
    dq object_type                      ; ob_type

align 8
lru_elem_type:
    dq 0x00000000FFFFFFFF
    dq 0
    dq type_type
    dq lru_elem_tp_name
    dq PyLruElemObject_size
    dq lru_elem_dealloc
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global lru_cache_type
lru_cache_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq lru_tp_name                      ; tp_name
    dq PyLruCacheObject_size            ; tp_basicsize
    dq lru_cache_dealloc                ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq lru_cache_call                   ; tp_call
    dq instance_getattr                 ; tp_getattr
    dq instance_setattr                 ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq lru_cache_type_new               ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in lru_init_type)
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC                ; tp_flags
    dq 0                                ; tp_bases
    dq lru_cache_traverse               ; tp_traverse
    dq lru_cache_clear_slot             ; tp_clear
    dq PyLruCacheObject.lc_dict         ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq lru_tp_descr_get         ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
lru_elem_tp_name:   db "functools._lru_list_elem", 0
lru_tp_name:        db "functools._lru_cache_wrapper", 0
lru_n_wrapper:      db "_lru_cache_wrapper", 0
lru_n_cache_info:   db "cache_info", 0
lru_n_cache_clear:  db "cache_clear", 0
lru_n_get:          db "__get__", 0
lru_n_reduce:       db "__reduce__", 0
lru_n_qualname:     db "__qualname__", 0
lru_n_copy:         db "__copy__", 0
lru_n_deepcopy:     db "__deepcopy__", 0

lru_kw_func:        db "user_function", 0
lru_kw_maxsize:     db "maxsize", 0
lru_kw_typed:       db "typed", 0
lru_kw_info_type:   db "cache_info_type", 0

align 8
lru_new_kwnames:
    dq lru_kw_func, lru_kw_maxsize, lru_kw_typed, lru_kw_info_type, 0
