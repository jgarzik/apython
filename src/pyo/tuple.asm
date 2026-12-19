; pyo/tuple.asm - Tuple type implementation
; Each element is an 8-byte NaN-boxed Value in the ob_item array

%include "macros.inc"
%include "object.inc"

extern exc_TypeError_type
extern gc_alloc
extern gc_track
extern gc_track_pooled
extern gc_dealloc
extern ap_free
extern obj_decref
extern obj_hash
extern exc_IndexError_type
extern slice_type
extern slice_indices
extern ap_memcpy
extern type_type
extern obj_richcompare
extern obj_richcompare_bool
extern obj_as_index_seq
extern recursion_limit
extern exc_RecursionError_type
extern exc_OverflowError_type
extern exc_MemoryError_type

;; ============================================================================
;; tuple_new(int64_t size) -> PyTupleObject*
;; Allocate a tuple with room for 'size' 8-byte Value items, zero-filled.
;; Uses a single gc_alloc(PyTupleObject_size + size * 8) with ob_item pointing
;; directly at &tup[PyTupleObject_size] so header and items live inline in one
;; allocation while preserving PyTupleObject.ob_item compatibility.
;; ============================================================================
DEF_FUNC tuple_new
    push rbx
    push r12

    mov r12, rdi                ; r12 = size (item count)

    ; Try pool for small tuples (size 1-3)
    cmp r12, 1
    je .try_pool_1
    cmp r12, 2
    je .try_pool_2
    cmp r12, 3
    je .try_pool_3
    jmp .alloc_fresh
.try_pool_1:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 0]
    jmp .try_pool
.try_pool_2:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 16]
    jmp .try_pool
.try_pool_3:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 32]
.try_pool:
    mov rax, [rcx + TUPLE_POOL_HEAD]  ; head
    test rax, rax
    jz .alloc_fresh
    mov rdx, [rax]                      ; next link in dead header
    mov [rcx + TUPLE_POOL_HEAD], rdx
    dec dword [rcx + TUPLE_POOL_COUNT]
    TRACE_FREELIST_REUSE GC_HEAD_SIZE, PyTupleObject_size
    INIT_OBJ_RC_S rax, rdx
    mov rbx, rax
    mov [rbx + PyTupleObject.ob_size], r12
    mov qword [rbx + PyTupleObject.ob_hash], -1
    ; Zero inline items (size 1..3) and link into gen0 without GCS_COUNT++
    lea rdi, [rbx + PyTupleObject_size]
    xor eax, eax
    mov rcx, r12
.pool_zero_loop:
    mov [rdi], rax
    add rdi, 8
    dec rcx
    jnz .pool_zero_loop
    mov rdi, rbx
    call gc_track_pooled
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.alloc_fresh:
    ; Single allocation for header + inline item array
    lea rdi, [r12 * 8 + PyTupleObject_size]
    lea rsi, [rel tuple_type]
    call gc_alloc
    mov rbx, rax                ; rbx = new tuple (ob_ref_local=1, ob_type set)
    mov [rbx + PyTupleObject.ob_size], r12
    mov qword [rbx + PyTupleObject.ob_hash], -1  ; not computed

    test r12, r12
    jz .tn_empty
    lea rdi, [rbx + PyTupleObject_size]
    mov [rbx + PyTupleObject.ob_item], rdi
    xor eax, eax
    mov rcx, r12
.zero_payload_loop:
    mov [rdi], rax
    add rdi, 8
    dec rcx
    jnz .zero_payload_loop

    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.tn_empty:
    ; Empty tuple holds nothing and cannot form a cycle: leave untracked.
    mov qword [rbx + PyTupleObject.ob_item], 0
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC tuple_new

;; ============================================================================
;; tuple_new_from_stack(rdi = Value *items, rsi = int64_t count) -> PyTupleObject*
;; Allocate a tuple and steal 'count' Values from items[0..count-1] without
;; zero-filling first, tracking it in GC only after all slots are initialized.
;; ============================================================================
global tuple_new_from_stack
DEF_FUNC tuple_new_from_stack, 8        ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13

    mov r13, rdi                        ; r13 = items ptr
    mov r12, rsi                        ; r12 = count

    cmp r12, 2
    je .tfs_pool_2
    cmp r12, 1
    je .tfs_pool_1
    cmp r12, 3
    je .tfs_pool_3
    jmp .tfs_fresh
.tfs_pool_1:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 0]
    jmp .tfs_try_pool
.tfs_pool_2:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 16]
    jmp .tfs_try_pool
.tfs_pool_3:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 32]
.tfs_try_pool:
    mov rax, [rcx + TUPLE_POOL_HEAD]
    test rax, rax
    jz .tfs_fresh
    mov rdx, [rax]
    mov [rcx + TUPLE_POOL_HEAD], rdx
    dec dword [rcx + TUPLE_POOL_COUNT]
    TRACE_FREELIST_REUSE GC_HEAD_SIZE, PyTupleObject_size
    INIT_OBJ_RC_S rax, rdx
    mov rbx, rax
    mov [rbx + PyTupleObject.ob_size], r12
    mov qword [rbx + PyTupleObject.ob_hash], -1
    ; Copy 1..3 items directly into inline ob_item
    cmp r12, 2
    jne .tfs_pool_copy_gen
    mov rax, [r13]
    mov rdx, [r13 + 8]
    mov [rbx + PyTupleObject_size], rax
    mov [rbx + PyTupleObject_size + 8], rdx
    jmp .tfs_pool_track
.tfs_pool_copy_gen:
    xor ecx, ecx
.tfs_pool_copy_loop:
    mov rax, [r13 + rcx * 8]
    mov [rbx + PyTupleObject_size + rcx * 8], rax
    inc rcx
    cmp rcx, r12
    jb .tfs_pool_copy_loop
.tfs_pool_track:
    mov rdi, rbx
    call gc_track_pooled
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tfs_fresh:
    lea rdi, [r12 * 8 + PyTupleObject_size]
    lea rsi, [rel tuple_type]
    call gc_alloc
    mov rbx, rax
    mov [rbx + PyTupleObject.ob_size], r12
    mov qword [rbx + PyTupleObject.ob_hash], -1
    test r12, r12
    jz .tfs_empty
    lea rdi, [rbx + PyTupleObject_size]
    mov [rbx + PyTupleObject.ob_item], rdi
    xor ecx, ecx
.tfs_fresh_copy:
    mov rax, [r13 + rcx * 8]
    mov [rdi + rcx * 8], rax
    inc rcx
    cmp rcx, r12
    jb .tfs_fresh_copy
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tfs_empty:
    mov qword [rbx + PyTupleObject.ob_item], 0
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tuple_new_from_stack

;; ============================================================================
;; tuple_getitem(PyTupleObject *tuple, int64_t index) -> rax = owned Value, or 0
;; sq_item: Return tuple element Value with bounds check and INCREF_V
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL tuple_getitem
    ; Handle negative index
    test rsi, rsi
    jns .positive
    add rsi, [rdi + PyTupleObject.ob_size]
.positive:
    ; Bounds check
    cmp rsi, [rdi + PyTupleObject.ob_size]
    jge .index_error
    test rsi, rsi
    jl .index_error
    mov rax, [rdi + PyTupleObject.ob_item]
    mov rax, [rax + rsi * 8]
    INCREF_V rax, rdx
    ret
.index_error:
    sub rsp, 8                  ; no frame here; the call wants rsp aligned
    SET_EXC exc_IndexError_type, "tuple index out of range"
    add rsp, 8
    ret                         ; rax = 0
END_FUNC tuple_getitem

;; ============================================================================
;; tuple_subscript(PyTupleObject *tuple, PyObject *key) -> rax = Value
;; mp_subscript: index with int or slice key (for BINARY_SUBSCR)
;; Returns Value in rax
;; Fails: 0
;; ============================================================================
DEF_FUNC tuple_subscript, 8
    push rbx
    mov rbx, rdi               ; save tuple

    ; Fast path: immediate int key
    V_IS_INT rsi, rdx
    jae .ts_smallint
    V_TEST_PTR rsi, rdx
    ja .ts_int
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    je .ts_slice

.ts_int:
    mov rdi, rsi               ; key Value
    lea rsi, [rel ts_index_msg] ; ...and the refusal names the container
    call obj_as_index_seq          ; int, bool, int subclass or __index__
    ERR_M1 .ts_fail
    mov rsi, rax               ; index
    jmp .ts_do_getitem
.ts_smallint:
    V_TO_I64 rsi
.ts_do_getitem:
    mov rdi, rbx
    call tuple_getitem         ; already returns a Value -- err: its 0 is this slot's own
    pop rbx
    leave
    ret

.ts_fail:
    RET_NULL
    pop rbx
    leave
    ret

.ts_slice:
    mov rdi, rbx
    ; rsi = slice
    call tuple_getslice         ; err: its 0 is this slot's own answer
    pop rbx
    leave
    ret

END_FUNC tuple_subscript

section .rodata
ts_index_msg: db `tuple indices must be integers or slices, not \x01`, 0
section .text

;; ============================================================================
;; tuple_len(PyTupleObject *tuple) -> int64_t
;; Return tuple->ob_size
;; ============================================================================
DEF_FUNC_BARE_LOCAL tuple_len
    mov rax, [rdi + PyTupleObject.ob_size]
    ret
END_FUNC tuple_len

;; tuple_dealloc(rdi = PyObject *self) -> void
;; DECREF_V each item, then free self or return to pool
TUPLE_POOL_MAX equ 2000

; Same (head, count) record shape as the frame pools, and the same reason to
; name the offset rather than write [rcx + 8].
TUPLE_POOL_HEAD  equ 0
TUPLE_POOL_COUNT equ 8

DEF_FUNC tuple_dealloc, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13

    mov rbx, rdi                ; rbx = tuple
    mov r12, [rbx + PyTupleObject.ob_size]  ; r12 = item count
    xor r13d, r13d              ; r13 = index

.decref_loop:
    cmp r13, r12
    jge .try_pool
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + r13 * 8]
    DECREF_V rdi, rsi
    inc r13
    jmp .decref_loop

.try_pool:
    ; Only pool exact tuple_type with inline ob_item (never subclasses)
    IS_OBJ_TYPE rbx, tuple_type
    jne .free_self
    lea rax, [rbx + PyTupleObject_size]
    cmp [rbx + PyTupleObject.ob_item], rax
    jne .free_self
    ; Try to pool small tuples (size 1-3)
    cmp r12, 2
    je .pool_2
    cmp r12, 1
    je .pool_1
    cmp r12, 3
    je .pool_3
    jmp .free_self
.pool_1:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 0]
    jmp .try_push
.pool_2:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 16]
    jmp .try_push
.pool_3:
    mov rcx, [gs:ThreadState.ts_self]
    lea rcx, [rcx + ThreadState.ts_tuple_pool + 32]
.try_push:
    cmp dword [rcx + TUPLE_POOL_COUNT], TUPLE_POOL_MAX
    jge .free_self
    ; obj_dealloc already untracked this GC object before calling tp_dealloc.
    ; Push to pool: reuse dead object header word at +0 as next-pointer
    mov rdx, [rcx + TUPLE_POOL_HEAD]
    mov [rbx], rdx
    mov [rcx + TUPLE_POOL_HEAD], rbx
    inc dword [rcx + TUPLE_POOL_COUNT]
    pop r13
    pop r12
    pop rbx
    leave
    ret

.free_self:
    mov rdi, [rbx + PyTupleObject.ob_item]
    test rdi, rdi
    jz .free_header
    lea rax, [rbx + PyTupleObject_size]
    cmp rdi, rax
    je .free_header             ; inline ob_item: freed with header
    call ap_free
.free_header:
    mov rdi, rbx
    call gc_dealloc

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tuple_dealloc

; tuple_repr is in src/repr.asm
extern tuple_repr

;; ============================================================================
;; tuple_hash(rdi = PyTupleObject *self) -> rax = int64 hash
;; CPython 3.12 xxHash64 tuple hash.
;; ============================================================================
TUPLE_XXPRIME_1 equ 0x9e3779b185ebca87
TUPLE_XXPRIME_2 equ 0xc2b2ae3d27d4eb4f
TUPLE_XXPRIME_5 equ 0x27d4eb2f165667c5
TUPLE_XXLEN_XOR equ 0x27d4eb2f1663b4b6  ; XXPRIME_5 ^ 3527539

DEF_FUNC_LOCAL tuple_hash
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi                ; rbx = tuple

    ; Check cached hash
    mov rax, [rbx + PyTupleObject.ob_hash]
    cmp rax, -1
    jne .cached

    mov r12, [rbx + PyTupleObject.ob_size]  ; r12 = item count
    xor r13d, r13d              ; r13 = index
    mov r14, TUPLE_XXPRIME_5    ; r14 = acc

.hash_loop:
    cmp r13, r12
    jge .finalize
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + r13 * 8]
    test rdi, rdi
    jz .skip_null
    V_IS_INT rdi, rsi
    jae .hash_smallint
    ; Pointer or float: call obj_hash on Value
    call obj_hash               ; rax = hash of item
    ERR_M1 .cached              ; unhashable item: -1 goes out, not cached
    jmp .hash_combine
.hash_smallint:
    V_TO_I64 rdi
    mov rax, rdi
    cmp rax, -1
    jne .hash_combine
    mov rax, -2                 ; hash(-1) == -2 in Python
.hash_combine:
    mov rcx, TUPLE_XXPRIME_2
    imul rax, rcx
    add r14, rax
    rol r14, 31
    mov rcx, TUPLE_XXPRIME_1
    imul r14, rcx
.skip_null:
    inc r13
    jmp .hash_loop

.finalize:
    mov rax, TUPLE_XXLEN_XOR
    xor rax, r12
    add rax, r14

    cmp rax, -1
    jne .store
    mov eax, 1546275796
.store:
    mov [rbx + PyTupleObject.ob_hash], rax

.cached:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tuple_hash

;; ============================================================================
;; tuple_getslice(PyTupleObject *tuple, PySliceObject *slice) -> PyTupleObject*
;; Creates a new tuple from a slice of the original (8-byte Value slots).
;; Fails: 0
;; ============================================================================
TGS_NEW   equ 48            ; the tuple being built
TGS_LEN   equ 56            ; its length
DEF_FUNC_LOCAL tuple_getslice
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24                ; [rbp - TGS_LEN]=slicelength, [rbp - TGS_NEW]=newtuple, align

    mov rbx, rdi               ; tuple
    mov r12, rsi               ; slice

    ; Get slice indices
    mov rdi, r12
    mov rsi, [rbx + PyTupleObject.ob_size]
    call slice_indices
    ERR_M1 .tgs_fail
    mov r13, rax               ; start
    mov r14, rdx               ; stop
    mov r15, rcx               ; step

    ; Compute slicelength
    test r15, r15
    jg .tgs_pos_step
    ; Negative step: if start <= stop, empty
    mov rax, r13
    sub rax, r14
    jle .tgs_empty
    dec rax
    mov rcx, r15
    neg rcx
    xor edx, edx
    div rcx
    inc rax
    jmp .tgs_have_len

.tgs_pos_step:
    mov rax, r14
    sub rax, r13
    jle .tgs_empty
    dec rax
    xor edx, edx
    div r15
    inc rax
    jmp .tgs_have_len

.tgs_empty:
    xor eax, eax

.tgs_have_len:
    mov [rbp - TGS_LEN], rax          ; slicelength
    mov rdi, rax
    call tuple_new
    mov [rbp - TGS_NEW], rax          ; new tuple

    ; Fill items (payload + tag arrays)
    ; Fast path: step == 1 → contiguous memcpy + bulk INCREF
    cmp r15, 1
    jne .tgs_loop_start

    ; Copy payloads (contiguous)
    mov rsi, [rbx + PyTupleObject.ob_item]
    mov rax, r13
    lea rsi, [rsi + rax*8]              ; src payloads + start*8
    mov rdi, [rbp - TGS_NEW]
    mov rdi, [rdi + PyTupleObject.ob_item]  ; dst payloads
    mov rdx, [rbp - TGS_LEN]         ; slicelength
    shl rdx, 3
    call ap_memcpy

    ; Bulk INCREF all copied elements
    mov rcx, [rbp - TGS_LEN]         ; slicelength
    test rcx, rcx
    jz .tgs_done
    mov rdi, [rbp - TGS_NEW]
    mov rdi, [rdi + PyTupleObject.ob_item]
    xor edx, edx
.tgs_incref_loop:
    cmp rdx, rcx
    jge .tgs_done
    mov r8, [rdi + rdx * 8]
    INCREF_V r8, r9
    inc rdx
    jmp .tgs_incref_loop

.tgs_loop_start:
    xor ecx, ecx
.tgs_loop:
    cmp rcx, [rbp - TGS_LEN]
    jge .tgs_done
    ; src_idx = start + i * step
    mov rax, rcx
    imul rax, r15
    add rax, r13
    ; Load element from source
    mov rdx, [rbx + PyTupleObject.ob_item]
    mov rdx, [rdx + rax * 8]
    ; Store in new tuple
    mov rsi, [rbp - TGS_NEW]
    mov r9, [rsi + PyTupleObject.ob_item]
    mov [r9 + rcx * 8], rdx
    push rcx
    INCREF_V rdx, r8
    pop rcx
    inc rcx
    jmp .tgs_loop

.tgs_done:
    mov rax, [rbp - TGS_NEW]

    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tgs_fail:
    RET_NULL
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tuple_getslice

;; ============================================================================
;; tuple_contains(rdi=self, rsi=value Value) -> int (0 or 1)
;; Linear scan with identity then __eq__.
;; Fails: -1
;; ============================================================================
TCN_IDX   equ 8
TCN_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC tuple_contains, TCN_FRAME
    push rbx
    push r12
    push r13

    mov rbx, rdi               ; tuple
    mov r12, rsi               ; the value Value
    mov r13, [rbx + PyTupleObject.ob_size]
    mov qword [rbp - TCN_IDX], 0

.tc_loop:
    mov rcx, [rbp - TCN_IDX]
    cmp rcx, r13
    jge .tc_not_found
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + rcx * 8]   ; the element Value

    ; Membership is PyObject_RichCompareBool, not a word compare: it tries
    ; identity, then the element's __eq__, then the value's reflected one.
    ; Comparing the two Value words only ever found an identical object.
    mov rsi, r12
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 checked below
    cmp eax, -1
    je .tc_error
    test eax, eax
    jnz .tc_found

    inc qword [rbp - TCN_IDX]
    jmp .tc_loop

.tc_found:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tc_not_found:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret

.tc_error:
    ; sq_contains answers -1 with the exception pending.
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tuple_contains

;; ============================================================================
;; tuple_concat(PyTupleObject *a, PyObject *b) -> PyTupleObject*
;; Concatenate two tuples (8-byte Value slots).
;; Fails: 0
;; ============================================================================
DEF_FUNC tuple_concat
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi            ; rbx = tuple a
    mov r12, rsi            ; r12 = tuple b (Value)

    ; b is read as a tuple below.  An immediate's payload is not an address,
    ; and this worked on a list only by layout accident -- PyListObject
    ; happens to carry ob_size and ob_item at the same offsets.
    V_TEST_PTR r12, rcx
    ja .tc_type_error
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .tc_type_error

    mov r13, [rbx + PyTupleObject.ob_size]   ; r13 = len(a)
    mov r14, [r12 + PyTupleObject.ob_size]   ; r14 = len(b)

    ; Allocate new tuple
    lea rdi, [r13 + r14]
    call tuple_new
    push rax                ; save new tuple

    ; Copy items from a
    mov r9, [rbx + PyTupleObject.ob_item]       ; src items
    mov r11, [rsp]                              ; new tuple
    mov r11, [r11 + PyTupleObject.ob_item]      ; dst items
    xor ecx, ecx
.copy_a:
    cmp rcx, r13
    jge .copy_b_start
    mov rdx, [r9 + rcx * 8]
    mov [r11 + rcx * 8], rdx
    INCREF_V rdx, rax
    inc rcx
    jmp .copy_a

.copy_b_start:
    mov r9, [r12 + PyTupleObject.ob_item]       ; src items
    mov r11, [rsp]
    mov r11, [r11 + PyTupleObject.ob_item]      ; dst items
    xor ecx, ecx
.copy_b:
    cmp rcx, r14
    jge .concat_done
    mov rdx, [r9 + rcx * 8]
    lea rsi, [r13 + rcx]        ; dest index
    mov [r11 + rsi * 8], rdx
    INCREF_V rdx, rax
    inc rcx
    jmp .copy_b

.concat_done:
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.tc_type_error:
    mov rsi, r12
    CSTRING rdi, `can only concatenate tuple (not "\x01") to tuple`
    extern set_type_error_with_name
    call set_type_error_with_name
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tuple_concat

;; ============================================================================
;; tuple_repeat(PyTupleObject *tuple, PyObject *count) -> PyTupleObject*
;; Repeat a tuple (8-byte Value slots).
;; Fails: 0?
;; ============================================================================
DEF_FUNC tuple_repeat
    push rbx
    push r12
    push r13
    push r14

    mov rbx, rdi            ; rbx = tuple
    ; Non-count right operand: decline rather than raise so op_binary_op can
    ; try the right operand's __rmul__ before reporting a TypeError.
    mov rdi, rsi
    mov r12, rsi            ; the count operand, across the call
    extern binop_is_count
    call binop_is_count
    mov rsi, r12
    test eax, eax
    jz .trep_decline
    extern seq_repeat_count
    call seq_repeat_count    ; __index__ counts, and one too big to be an
    ERR_M1 .trep_decline
    mov r12, rax             ; index is refused rather than truncated

    test r12, r12
    jg .rep_positive
    xor r12d, r12d
.rep_positive:
    ; t * 1 is t itself.  CPython returns the same object, and seq_tests
    ; asserts id(s) == id(s*1); only an exact tuple qualifies, since a
    ; subclass instance is not interchangeable with a plain tuple.
    cmp r12, 1
    jne .rep_not_one
    IS_OBJ_TYPE rbx, tuple_type
    jne .rep_not_one
    mov rax, rbx
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.rep_not_one:
    mov r13, [rbx + PyTupleObject.ob_size]   ; r13 = len(tuple)
    mov r14, r13
    imul r14, r12            ; r14 = total items
    jo .trep_overflow        ; the product wrapped; (1,) * (2**61) wrapped
    cmp r14, 0x10000000      ; 256M items, as list_repeat caps at
    ja .trep_toobig

    ; Allocate new tuple
    mov rdi, r14
    call tuple_new
    push rax                ; save new tuple

    ; Copy tuple r12 times
    mov r9, [rbx + PyTupleObject.ob_item]       ; src items
    mov r11, [rsp]                              ; new tuple
    mov r11, [r11 + PyTupleObject.ob_item]      ; dst items
    xor ecx, ecx            ; repeat counter
    xor r8d, r8d            ; dest index
.rep_outer:
    cmp rcx, r12
    jge .rep_done
    push rcx
    xor edx, edx
.rep_inner:
    cmp rdx, r13
    jge .rep_inner_done
    mov rdi, [r9 + rdx * 8]
    mov [r11 + r8 * 8], rdi
    INCREF_V rdi, rax
    inc r8
    inc rdx
    jmp .rep_inner
.rep_inner_done:
    pop rcx
    inc rcx
    jmp .rep_outer

.rep_done:
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.trep_toobig:
    ; Too large to allocate is a MemoryError in CPython; only a count that
    ; does not fit an index is an OverflowError.  list and bytes have said so
    ; since they were written; tuple sent both cases to the one label.
    extern set_exception
    SET_EXC exc_MemoryError_type, ""
.trep_decline:
    xor eax, eax
    xor edx, edx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.trep_overflow:
    FAIL exc_OverflowError_type, "too many items for tuple repetition", .trep_decline
END_FUNC tuple_repeat

;; ============================================================================
;; tuple_richcompare(left, right, op, left_tag, right_tag) -> (rax, edx)
;; Compare two tuples. Returns bool (rax, edx).
;; Supports EQ, NE, LT, LE, GT, GE (lexicographic for ordering).
;; Fails: 0?
;; ============================================================================
TRC_LEFT     equ 8
TRC_RIGHT    equ 16
TRC_OP       equ 24
TRC_IDX      equ 32
TRC_MINLEN   equ 40
TRC_FRAME    equ 48            ; + 0 pushes = 48, 16-aligned

; Comparing two structures that reach each other -- a=[]; a.append(a);
; b=[]; b.append(b); a==b -- recursed until the machine stack ran out; the
; identity fast path inside only catches a==a.  The body is wrapped so its
; several exits need not each be touched.
DEF_FUNC tuple_richcompare
    C_RECURSION_ENTER .trc_too_deep
    call tuple_richcompare_inner
    C_RECURSION_LEAVE
    leave
    ret
.trc_too_deep:
    C_RECURSION_LEAVE
    SET_EXC exc_RecursionError_type, "maximum recursion depth exceeded in comparison"
    leave
    ret                         ; rax = 0, with it pending
END_FUNC tuple_richcompare

;; tuple_richcompare_inner(rdi = left, rsi = right, edx = op) -> comparison Value or 0
DEF_FUNC_LOCAL tuple_richcompare_inner, TRC_FRAME
    ; Verify right is a pointer and a tuple.  A subclass counts: this asked for
    ; the exact type, so T([1,2]) == T([1,2]) was False and sorted() over a
    ; mixed list raised -- both sides declined and the protocol ran out.  It
    ; is the one comparison in the family that was not using the macro.
    V_TEST_PTR rsi, r8
    ja .trc_not_impl
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, r9, .trc_not_impl

    mov [rbp - TRC_LEFT], rdi
    mov [rbp - TRC_RIGHT], rsi
    mov [rbp - TRC_OP], edx

    ; Get lengths
    mov rcx, [rdi + PyTupleObject.ob_size]   ; left_len
    mov r8, [rsi + PyTupleObject.ob_size]    ; right_len

    ; min_len = min(left_len, right_len).  Read once, unlike list's, which
    ; re-reads both every iteration: an element's __eq__ can empty a list and
    ; cannot shorten a tuple.
    mov rax, rcx
    cmp rax, r8
    jle .trc_have_min
    mov rax, r8
.trc_have_min:
    mov [rbp - TRC_MINLEN], rax

    ; Compare elements 0..min_len-1
    mov qword [rbp - TRC_IDX], 0

.trc_elem_loop:
    mov rax, [rbp - TRC_IDX]
    cmp rax, [rbp - TRC_MINLEN]
    jge .trc_elements_equal

    ; Get left[i] and right[i], as Values
    mov rcx, [rbp - TRC_LEFT]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdi, [rcx + rax * 8]
    mov rcx, [rbp - TRC_RIGHT]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rsi, [rcx + rax * 8]
    ; The two questions a Value can answer without calling anything; see
    ; VALUE_EQ_FAST.  For tuples of small integers this is the whole
    ; comparison, which is what CPython's per-element `if (vitem == witem)`
    ; buys it.
    VALUE_EQ_FAST rdi, rsi, rdx, .trc_elem_next, .trc_elem_differ
    mov edx, PY_EQ
    call obj_richcompare_bool   ; err: -1 checked below
    cmp eax, -1
    je .trc_error
    test eax, eax
    jz .trc_elem_differ             ; first differing element

.trc_elem_next:
    inc qword [rbp - TRC_IDX]
    jmp .trc_elem_loop

.trc_elem_differ:
    ; Elements at index i differ.
    ; For EQ: return False. For NE: return True.
    ; For ordering: compare these elements with the requested op.
    mov ecx, [rbp - TRC_OP]
    cmp ecx, PY_EQ
    je .trc_return_false
    cmp ecx, PY_NE
    je .trc_return_true

    mov rax, [rbp - TRC_IDX]
    mov rcx, [rbp - TRC_LEFT]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdi, [rcx + rax * 8]
    mov rcx, [rbp - TRC_RIGHT]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rsi, [rcx + rax * 8]
    ; Return the dunder's Value. The equality scan above uses bools.
    mov edx, [rbp - TRC_OP]
    call obj_richcompare        ; err: propagate directly
    leave
    ret

.trc_error:
    ; The element comparison raised; obj_richcompare_bool left it pending.
    RET_NULL
    leave
    ret

.trc_elements_equal:
    ; All min_len elements are equal.
    ; Result depends on lengths and comparison op.
    mov rcx, [rbp - TRC_LEFT]
    mov rcx, [rcx + PyTupleObject.ob_size]    ; left_len
    mov r8, [rbp - TRC_RIGHT]
    mov r8, [r8 + PyTupleObject.ob_size]      ; right_len
    mov edx, [rbp - TRC_OP]

    cmp edx, PY_EQ
    je .trc_len_eq
    cmp edx, PY_NE
    je .trc_len_ne
    cmp edx, PY_LT
    je .trc_len_lt
    cmp edx, PY_LE
    je .trc_len_le
    cmp edx, PY_GT
    je .trc_len_gt
    ; PY_GE
    cmp rcx, r8
    jge .trc_return_true
    jmp .trc_return_false

.trc_len_eq:
    cmp rcx, r8
    je .trc_return_true
    jmp .trc_return_false
.trc_len_ne:
    cmp rcx, r8
    jne .trc_return_true
    jmp .trc_return_false
.trc_len_lt:
    cmp rcx, r8
    jl .trc_return_true
    jmp .trc_return_false
.trc_len_le:
    cmp rcx, r8
    jle .trc_return_true
    jmp .trc_return_false
.trc_len_gt:
    cmp rcx, r8
    jg .trc_return_true
    jmp .trc_return_false

.trc_return_true:
    mov eax, 1
    RET_BOOL_RAX
    leave
    ret

.trc_return_false:
    xor eax, eax
    RET_BOOL_RAX
    leave
    ret

.trc_not_impl:
    ; Return NotImplemented (NULL) so COMPARE_OP can try right operand
    RET_NULL
    leave
    ret

END_FUNC tuple_richcompare_inner

;; tuple_from_iterable(rdi = Value, borrowed) -> rax = a tuple of it, owned
;; Fails: 0
TFI_ARG   equ 8
TFI_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC tuple_from_iterable, TFI_FRAME
    mov [rbp - TFI_ARG], rdi
    lea rdi, [rel tuple_type]
    lea rsi, [rbp - TFI_ARG]
    mov edx, 1
    call tuple_type_call        ; err: its 0 is this function's own
    leave
    ret
END_FUNC tuple_from_iterable

;; ============================================================================
;; tuple_type_call(rdi = PyTypeObject *type, rsi = Value *args, rdx = nargs) -> rax = tuple Value
;; Constructor: tuple() or tuple(iterable)
;; Fails: 0
;; ============================================================================
TTC_LIST    equ 8       ; temp list
TTC_ITER    equ 16      ; iterator
TTC_EXC     equ 24      ; current_exception on entry, to tell "raised" from
                        ; "already being handled"
TTC_FRAME   equ 32          ; + 4 pushes = 64, 16-aligned

DEF_FUNC tuple_type_call, TTC_FRAME
    NO_KEYWORDS_RET "tuple() takes no keyword arguments", .ttc_fail_bare
    push rbx
    push r12
    push r13
    push r14
    DUNDER_EXC_SAVE [rbp - TTC_EXC]

    mov r12, rsi            ; args
    mov r13, rdx            ; nargs

    ; tuple() — no args: return empty tuple
    test r13, r13
    jz .ttc_empty

    ; tuple(iterable) — exactly 1 arg
    cmp r13, 1
    jne .ttc_error

    ; tuple(t) is t.  A tuple is immutable, so CPython hands an exact one
    ; straight back rather than copying it.  Both halves have to be exact: a
    ; subclass constructor must build its own object, and a tuple subclass
    ; instance must not escape from tuple() as itself.  rdi still holds the
    ; type -- nothing above has touched it.
    lea rax, [rel tuple_type]
    cmp rdi, rax
    jne .ttc_build
    mov rcx, [r12]              ; args[0]
    V_TEST_PTR rcx, rdx
    ja .ttc_build
    cmp [rcx + PyObject.ob_type], rax
    jne .ttc_build
    INCREF rcx
    mov rax, rcx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ttc_build:
    ; Create empty list, iterate into it, convert to tuple
    xor edi, edi
    extern list_new
    call list_new
    mov [rbp - TTC_LIST], rax
    mov rbx, rax            ; rbx = temp list

    ; Get iterator from arg
    mov rdi, [r12]          ; args[0]
    extern get_iterator
    call get_iterator
    ERR_NULL .ttc_exc_cleanup
    mov [rbp - TTC_ITER], rax

    ; Iterate and append to list
.ttc_loop:
    mov rdi, [rbp - TTC_ITER]
    extern call_iternext
    call call_iternext          ; err: .ttc_done checks EXC_RAISED_SINCE
    test rax, rax
    jz .ttc_done

    push rax                ; save item Value
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    extern list_append
    call list_append          ; err: a list built here is not being sorted
    add rsp, 8
    pop rdi                 ; item Value
    DECREF_V rdi, rsi
    jmp .ttc_loop

.ttc_done:
    ; DECREF iterator
    mov rdi, [rbp - TTC_ITER]
    call obj_decref

    ; Did iternext raise, or was something already being handled?  Inside an
    ; `except` block current_exception is the exception being handled, so a
    ; bare test made tuple(x) there re-raise it.
    EXC_RAISED_SINCE [rbp - TTC_EXC], rax, .ttc_exc_cleanup

    ; Convert list to tuple
    mov rcx, [rbx + PyListObject.ob_size]
    mov rsi, [rbx + PyListObject.ob_item]       ; list items
    push rbx                ; save list for DECREF

    mov rdi, rcx
    push rcx
    push rsi
    push rsi                ; keep the stack balanced (pair of pushes)
    extern tuple_new
    call tuple_new
    pop rsi
    pop rsi                 ; list items
    pop rcx                 ; count
    mov r12, rax             ; r12 = new tuple
    mov r11, [r12 + PyTupleObject.ob_item]

    ; Copy items from list to tuple, INCREF each
    xor edx, edx
.ttc_copy_loop:
    cmp rdx, rcx
    jge .ttc_copy_done
    push rcx
    push rdx
    push rsi
    push rsi                ; keep the stack balanced (pair of pushes)
    push r11

    mov rdi, [rsi + rdx * 8]      ; Value from list
    mov [r11 + rdx * 8], rdi
    INCREF_V rdi, r9

    pop r11
    pop rsi
    pop rsi
    pop rdx
    pop rcx
    inc rdx
    jmp .ttc_copy_loop

.ttc_copy_done:
    ; DECREF the temp list
    pop rdi                 ; temp list
    call obj_decref

    mov rax, r12
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ttc_exc_cleanup:
    ; DECREF the temp list, return NULL
    mov rdi, rbx
    call obj_decref
.ttc_fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ttc_empty:
    xor edi, edi
    call tuple_new
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ttc_error:
    mov rsi, r13
    CSTRING rdi, "tuple expected at most 1 argument, got "
    xor edx, edx
    extern set_type_error_counted
    call set_type_error_counted
    jmp .ttc_fail

.ttc_fail_bare:                 ; refused before anything was saved
    RET_NULL
    leave
    ret
END_FUNC tuple_type_call

;; ============================================================================
;; tuple_pool_drain() -> nothing
;; Return all cached 1/2/3-tuples (headers + item arrays) on this thread's
;; pool to ap_free / gc_dealloc.
;; ============================================================================
global tuple_pool_drain
DEF_FUNC tuple_pool_drain
    push rbx
    push r12
    push r13
    sub rsp, 8
    mov r12, [gs:ThreadState.ts_self]
    xor r13d, r13d
.tpd_bucket:
    cmp r13d, 3
    jae .tpd_done
    mov rax, r13
    shl rax, 4
    lea rbx, [r12 + ThreadState.ts_tuple_pool + rax]
.tpd_loop:
    mov rdi, [rbx + TUPLE_POOL_HEAD]
    test rdi, rdi
    jz .tpd_next
    mov rax, [rdi]
    mov [rbx + TUPLE_POOL_HEAD], rax
    push rdi
    push rdi
    lea rax, [rdi + PyTupleObject_size]
    mov rdi, [rdi + PyTupleObject.ob_item]
    test rdi, rdi
    jz .tpd_no_items
    cmp rdi, rax
    je .tpd_no_items
    call ap_free
.tpd_no_items:
    pop rdi
    pop rdi
    call gc_dealloc
    jmp .tpd_loop
.tpd_next:
    mov dword [rbx + TUPLE_POOL_COUNT], 0
    inc r13d
    jmp .tpd_bucket
.tpd_done:
    add rsp, 8
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tuple_pool_drain

section .rodata

tuple_name_str: db "tuple", 0
section .data
; tuple_repr_str removed - repr now in src/repr.asm

; Tuple sequence methods
align 8
tuple_sequence_methods:
    dq tuple_len            ; sq_length
    dq tuple_concat         ; sq_concat
    dq tuple_repeat         ; sq_repeat
    dq tuple_getitem        ; sq_item
    dq 0                    ; sq_ass_item
    dq tuple_contains       ; sq_contains
    dq 0                    ; sq_inplace_concat
    dq 0                    ; sq_inplace_repeat

; Tuple mapping methods
align 8
tuple_mapping_methods:
    dq tuple_len            ; mp_length
    dq tuple_subscript      ; mp_subscript
    dq 0                    ; mp_ass_subscript

; tuple type object
align 8
global empty_tuple_singleton
empty_tuple_singleton:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq tuple_type               ; ob_type
    dq 0                        ; ob_size = 0
    dq -1                       ; ob_hash (computed on demand)
    dq 0                        ; ob_item = NULL

align 8
global tuple_type
tuple_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq tuple_name_str       ; tp_name
    dq PyTupleObject_size    ; tp_basicsize (header)
    dq tuple_dealloc        ; tp_dealloc
    dq tuple_repr           ; tp_repr
    dq tuple_repr           ; tp_str
    dq tuple_hash           ; tp_hash
    dq 0                ; tp_call  (instances are not callable)
    dq 0                    ; tp_getattr
    dq 0                    ; tp_setattr
    dq tuple_richcompare    ; tp_richcompare
    dq 0                    ; tp_iter (set by init_iter_types)
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq tuple_type_call      ; tp_new  (constructor)
    dq 0                    ; tp_as_number
    dq tuple_sequence_methods ; tp_as_sequence
    dq tuple_mapping_methods ; tp_as_mapping
    dq 0                    ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_TUPLE_SUBCLASS | TYPE_FLAG_SEQUENCE ; tp_flags
    dq 0                    ; tp_bases
    dq tuple_traverse                        ; tp_traverse
    dq 0                                  ; tp_clear -- see tuple_traverse
    dq 0        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .text

;; ============================================================================
;; GC traverse and clear: kept beside the type definition since only this
;; file knows which tuple fields hold owned references.
;; ============================================================================

;; ============================================================================
;; ---- tuple_traverse ----
;; tuple_traverse(rdi = PyTupleObject *self, r14 = visit) -> void
;; ============================================================================
DEF_FUNC_LOCAL tuple_traverse
    push rbx
    push r12
    push r13
    push r15

    mov rbx, rdi
    mov r13, [rbx + PyTupleObject.ob_size]
    mov r12, [rbx + PyTupleObject.ob_item]       ; payloads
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
END_FUNC tuple_traverse

;; No tuple_clear, as CPython has none.  A tuple is immutable, so every cycle
;; through one also runs through a mutable object whose own tp_clear breaks it.
;; Emptying a tuple instead tears its items out from under a reader that is
;; still running: a code object's co_consts is a tuple, and a generator
;; suspended on that code is closed -- its finally run -- later in the same
;; collection, where LOAD_CONST indexes the emptied tuple and reads freed
;; objects.  tests/test_gc_suspended_generator_consts.py is the shape.
