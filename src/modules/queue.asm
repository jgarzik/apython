; queue.asm - native `_queue` module (`_queue.Empty` and `_queue.SimpleQueue`).
;
; Implements CPython's Modules/_queuemodule.c in x86-64 assembly:
;   - `_queue.Empty`: Exception subclass raised by non-blocking/timed-out get()
;   - `_queue.SimpleQueue`: GC-tracked, weakrefable, subclassable unbounded
;     reentrant FIFO queue backed by a power-of-2 circular Value ring buffer
;     and a POSIX sem_t item semaphore (sem_trywait / sem_wait / sem_clockwait
;     with ALLOW_THREADS_BEGIN/END and EINTR signal handling).

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"
%include "gil.inc"

ASM_INIT

extern __errno_location
extern add_class_getitem
extern add_method_to_dict_checked
extern ap_free
extern ap_malloc
extern bool_false
extern bool_true
extern clock_gettime
extern dict_new
extern dict_set_str
extern exc_Exception_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_install
extern exc_new
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern int_from_i64
extern math_bind_kw_named
extern math_to_double
extern module_new
extern none_singleton
extern obj_decref
extern obj_is_true
extern rt_detach
extern rt_reattach
extern rt_threaded
extern sem_clockwait
extern sem_destroy
extern sem_init
extern sem_post
extern sem_trywait
extern sem_wait
extern set_exception
extern signal_run_pending
extern str_from_cstr_heap
extern tuple_new
extern type_from_parts
extern type_stamp_methods
extern type_type

CLOCK_MONOTONIC equ 1
EINTR_ERRNO     equ 4
NS_PER_SEC      equ 1000000000
SEM_T_SIZE      equ 32
SQ_INIT_CAP     equ 8

; PySimpleQueueObject (64 bytes, GC-tracked)
struc PySimpleQueueObject
    .ob_ref_local:  resd 1  ; +0
    .ob_ref_shared: resd 1  ; +4
    .ob_tid:        resd 1  ; +8
    .ob_mutex:      resd 1  ; +12
    .ob_type:       resq 1  ; +16
    .sq_buf:        resq 1  ; +24  Value* ring buffer (power-of-2 cap) or 0
    .sq_head:       resq 1  ; +32  read index
    .sq_count:      resq 1  ; +40  number of live items
    .sq_cap:        resq 1  ; +48  capacity (power of 2) or 0
    .sq_sem:        resq 1  ; +56  sem_t* (32 bytes, heap allocated)
endstruc

section .bss
alignb 8
queue_empty_type: resq 1

section .text

;; ============================================================================
;; sq_raise_empty() -> 0 (with _queue.Empty() exception installed)
;; ============================================================================
DEF_FUNC_LOCAL sq_raise_empty
    mov rdi, [rel queue_empty_type]
    xor esi, esi
    call exc_new
    mov rdi, rax
    call exc_install
    xor eax, eax
    leave
    ret
END_FUNC sq_raise_empty

;; ============================================================================
;; sq_clear_fields(rdi = PySimpleQueueObject*) -> void
;; Safely drains the ring buffer and any subclass slots without holding OBJ_LOCK
;; across Python __del__ callbacks.
;; ============================================================================
SQCF_SELF  equ 8
SQCF_BUF   equ 16
SQCF_HEAD  equ 24
SQCF_COUNT equ 32
SQCF_CAP   equ 40
SQCF_FRAME equ 48                       ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sq_clear_fields, SQCF_FRAME
    push rbx
    push r12
    mov [rbp - SQCF_SELF], rdi

    ; Snapshot and detach ring buffer under OBJ_LOCK
    OBJ_LOCK rdi
    mov rax, [rdi + PySimpleQueueObject.sq_buf]
    mov [rbp - SQCF_BUF], rax
    mov rax, [rdi + PySimpleQueueObject.sq_head]
    mov [rbp - SQCF_HEAD], rax
    mov rax, [rdi + PySimpleQueueObject.sq_count]
    mov [rbp - SQCF_COUNT], rax
    mov rax, [rdi + PySimpleQueueObject.sq_cap]
    mov [rbp - SQCF_CAP], rax
    mov qword [rdi + PySimpleQueueObject.sq_buf], 0
    mov qword [rdi + PySimpleQueueObject.sq_head], 0
    mov qword [rdi + PySimpleQueueObject.sq_count], 0
    mov qword [rdi + PySimpleQueueObject.sq_cap], 0
    OBJ_UNLOCK rdi

    ; Release every popped Value outside lock
    mov rbx, [rbp - SQCF_BUF]
    test rbx, rbx
    jz .clear_tail
    mov r12, [rbp - SQCF_COUNT]
.drain_loop:
    test r12, r12
    jz .free_buf
    mov rcx, [rbp - SQCF_HEAD]
    mov rax, [rbx + rcx*8]
    mov qword [rbx + rcx*8], 0
    inc rcx
    mov rdx, [rbp - SQCF_CAP]
    dec rdx
    and rcx, rdx
    mov [rbp - SQCF_HEAD], rcx
    dec r12
    XDECREF_V rax, rdx
    jmp .drain_loop

.free_buf:
    mov rdi, rbx
    call ap_free

.clear_tail:
    ; Release any subclass __dict__/__slots__ past PySimpleQueueObject_size
    mov rbx, [rbp - SQCF_SELF]
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov rdx, PySimpleQueueObject_size
.tail_loop:
    cmp rdx, r12
    jae .done
    mov rax, [rbx + rdx]
    mov qword [rbx + rdx], 0
    push rdx
    sub rsp, 8
    XDECREF_V rax, rcx
    add rsp, 8
    pop rdx
    add rdx, 8
    jmp .tail_loop

.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC sq_clear_fields

;; ============================================================================
;; sq_clear_slot(rdi = PySimpleQueueObject*) -> int (0)
;; tp_clear slot.
;; ============================================================================
DEF_FUNC_LOCAL sq_clear_slot
    call sq_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC sq_clear_slot

;; ============================================================================
;; sq_dealloc(rdi = PySimpleQueueObject*) -> void
;; tp_dealloc slot.
;; ============================================================================
DEF_FUNC_LOCAL sq_dealloc, 0            ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call sq_clear_fields

    mov rdi, [rbx + PySimpleQueueObject.sq_sem]
    mov qword [rbx + PySimpleQueueObject.sq_sem], 0
    test rdi, rdi
    jz .free_obj
    push rdi
    sub rsp, 8
    call sem_destroy
    add rsp, 8
    pop rdi
    call ap_free

.free_obj:
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    mov rdi, r12
    call obj_decref
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC sq_dealloc

;; ============================================================================
;; sq_traverse(rdi = PySimpleQueueObject*) -> void
;; tp_traverse slot (apython GC ABI: visitor callback in r14).
;; ============================================================================
DEF_FUNC_LOCAL sq_traverse, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov r12, [rbx + PySimpleQueueObject.sq_buf]
    test r12, r12
    jz .v_type
    mov r13, [rbx + PySimpleQueueObject.sq_count]
    mov r8, [rbx + PySimpleQueueObject.sq_head]
    mov r9, [rbx + PySimpleQueueObject.sq_cap]
    dec r9                              ; mask = cap - 1
.buf_loop:
    test r13, r13
    jz .v_type
    mov rdi, [r12 + r8*8]
    push r8
    push r9
    VISIT_V rdi, rax
    pop r9
    pop r8
    inc r8
    and r8, r9
    dec r13
    jmp .buf_loop

.v_type:
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR rax
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PySimpleQueueObject_size
.tail_loop:
    cmp r13, r12
    jae .done
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    add r13, 8
    jmp .tail_loop

.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC sq_traverse

;; ============================================================================
;; sq_type_new(rdi = cls, rsi = args, rdx = nargs) -> PySimpleQueueObject* or 0
;; SimpleQueue()
;; ============================================================================
SQN_CLS   equ 8
SQN_SIZE  equ 16
SQN_OBJ   equ 24
SQN_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sq_type_new, SQN_FRAME
    mov [rbp - SQN_CLS], rdi
    ; Only enforce 0 args on exact SimpleQueue (subclasses may override __init__)
    lea rcx, [rel simplequeue_type]
    cmp rdi, rcx
    jne .alloc
    NO_KEYWORDS_RET "SimpleQueue() takes no keyword arguments", .fail
    test rdx, rdx
    jnz .bad_args

.alloc:
    mov rsi, [rbp - SQN_CLS]
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    cmp rdi, PySimpleQueueObject_size
    jae .sz_ok
    mov rdi, PySimpleQueueObject_size
.sz_ok:
    mov [rbp - SQN_SIZE], rdi
    call gc_alloc
    test rax, rax
    jz .fail
    mov [rbp - SQN_OBJ], rax

    ; Zero queue fields and any subclass tail slots
    mov ecx, 24
    mov rdx, [rbp - SQN_SIZE]
.zero_loop:
    cmp rcx, rdx
    jae .init_sem
    mov qword [rax + rcx], 0
    add rcx, 8
    jmp .zero_loop

.init_sem:
    mov edi, SEM_T_SIZE
    call ap_malloc
    test rax, rax
    jz .fail_obj
    mov rcx, [rbp - SQN_OBJ]
    mov [rcx + PySimpleQueueObject.sq_sem], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call sem_init
    test eax, eax
    jnz .fail_sem

    mov rdi, [rbp - SQN_CLS]
    test dword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .track
    INCREF rdi
.track:
    mov rdi, [rbp - SQN_OBJ]
    call gc_track
    mov rax, [rbp - SQN_OBJ]
    mov edx, TAG_PTR
    leave
    ret

.fail_sem:
    mov rdi, [rbp - SQN_OBJ]
    mov rdi, [rdi + PySimpleQueueObject.sq_sem]
    call ap_free
.fail_obj:
    mov rdi, [rbp - SQN_OBJ]
    call gc_dealloc
.fail:
    xor eax, eax
    leave
    ret
.bad_args:
    FAIL exc_TypeError_type, "SimpleQueue() takes no arguments", .fail
END_FUNC sq_type_new

;; ============================================================================
;; sq_push_item(rdi = PySimpleQueueObject*, rsi = item Value) -> int (0 or -1)
;; Thread-safe and reentrant append + sem_post.
;; ============================================================================
SQP_SELF  equ 8
SQP_ITEM  equ 16
SQP_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sq_push_item, SQP_FRAME
    push rbx
    mov [rbp - SQP_SELF], rdi
    mov [rbp - SQP_ITEM], rsi
    mov rbx, rdi

    OBJ_LOCK rbx
    mov rax, [rbx + PySimpleQueueObject.sq_count]
    mov rcx, [rbx + PySimpleQueueObject.sq_cap]
    cmp rax, rcx
    jb .have_space

    ; Grow circular buffer (8, 16, 32, ...)
    mov r8, rcx
    shl r8, 1
    test r8, r8
    jnz .alloc_buf
    mov r8d, SQ_INIT_CAP
.alloc_buf:
    lea rdi, [r8*8]
    push r8
    sub rsp, 8
    call ap_malloc
    add rsp, 8
    pop r8                              ; new_cap
    test rax, rax
    jz .oom

    ; Copy existing elements in FIFO order into [0..count-1]
    mov r9, [rbx + PySimpleQueueObject.sq_buf]
    mov r10, [rbx + PySimpleQueueObject.sq_count]
    test r9, r9
    jz .store_new_buf
    mov rdx, [rbx + PySimpleQueueObject.sq_head]
    mov r11, [rbx + PySimpleQueueObject.sq_cap]
    dec r11                             ; old_mask
    xor ecx, ecx
.copy_loop:
    cmp rcx, r10
    jae .free_old
    mov rsi, [r9 + rdx*8]
    mov [rax + rcx*8], rsi
    inc rdx
    and rdx, r11
    inc rcx
    jmp .copy_loop
.free_old:
    push rax
    push r8
    mov rdi, r9
    call ap_free
    pop r8
    pop rax
.store_new_buf:
    mov [rbx + PySimpleQueueObject.sq_buf], rax
    mov qword [rbx + PySimpleQueueObject.sq_head], 0
    mov [rbx + PySimpleQueueObject.sq_cap], r8

.have_space:
    mov rcx, [rbx + PySimpleQueueObject.sq_head]
    add rcx, [rbx + PySimpleQueueObject.sq_count]
    mov rdx, [rbx + PySimpleQueueObject.sq_cap]
    dec rdx
    and rcx, rdx
    mov r8, [rbx + PySimpleQueueObject.sq_buf]
    mov rax, [rbp - SQP_ITEM]
    INCREF_V rax, rdx
    mov [r8 + rcx*8], rax
    inc qword [rbx + PySimpleQueueObject.sq_count]
    OBJ_UNLOCK rbx

    mov rdi, [rbx + PySimpleQueueObject.sq_sem]
    call sem_post
    xor eax, eax
    pop rbx
    leave
    ret

.oom:
    OBJ_UNLOCK rbx
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC sq_push_item

;; ============================================================================
;; sq_pop_item(rdi = PySimpleQueueObject*) -> Value (owned)
;; Caller must already have acquired one token from sq_sem.
;; ============================================================================
DEF_FUNC_LOCAL sq_pop_item
    OBJ_LOCK rdi
    mov rcx, [rdi + PySimpleQueueObject.sq_head]
    mov r8, [rdi + PySimpleQueueObject.sq_buf]
    mov rax, [r8 + rcx*8]
    mov qword [r8 + rcx*8], 0
    inc rcx
    mov rdx, [rdi + PySimpleQueueObject.sq_cap]
    dec rdx
    and rcx, rdx
    mov [rdi + PySimpleQueueObject.sq_head], rcx
    dec qword [rdi + PySimpleQueueObject.sq_count]
    OBJ_UNLOCK rdi
    leave
    ret
END_FUNC sq_pop_item

;; ============================================================================
;; sq_m_put(rdi = args, rsi = nargs) -> None or 0
;; SimpleQueue.put(self, item, block=True, timeout=None)
;; ============================================================================
SMP_SELF  equ 8
SMP_ARGS  equ 16
SMP_KW2   equ 24                        ; timeout (out[2])
SMP_KW1   equ 32                        ; block   (out[1])
SMP_KW0   equ 40                        ; item    (out[0], lowest addr)
SMP_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL sq_m_put, SMP_FRAME
    mov rax, [rdi]
    mov [rbp - SMP_SELF], rax
    add rdi, 8
    dec rsi
    mov [rbp - SMP_ARGS], rdi
    mov qword [rbp - SMP_KW0], 0
    mov qword [rbp - SMP_KW1], 0
    mov qword [rbp - SMP_KW2], 0
    lea rdx, [rel sq_put_kwnames]
    lea rcx, [rbp - SMP_KW0]
    lea r8, [rel sq_n_put]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 3
    ja .too_many
    ; Fill positional args into KW0..KW2
    mov r8, [rbp - SMP_ARGS]
    xor ecx, ecx
.fill:
    cmp rcx, rax
    jae .chk_item
    cmp qword [rbp - SMP_KW0 + rcx*8], 0
    jne .dup
    mov rdx, [r8 + rcx*8]
    mov [rbp - SMP_KW0 + rcx*8], rdx
    inc rcx
    jmp .fill
.chk_item:
    mov rsi, [rbp - SMP_KW0]
    test rsi, rsi
    jz .missing
    ; Validate block truthiness if provided (matches clinic bool converter)
    mov rdi, [rbp - SMP_KW1]
    test rdi, rdi
    jz .do_push
    call obj_is_true
    ERR_M1 .fail
.do_push:
    mov rdi, [rbp - SMP_SELF]
    mov rsi, [rbp - SMP_KW0]
    call sq_push_item
    test eax, eax
    jnz .fail
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.too_many:
    FAIL exc_TypeError_type, "put() takes at most 3 arguments", .fail
.dup:
    FAIL exc_TypeError_type, "put() got multiple values for argument", .fail
.missing:
    FAIL exc_TypeError_type, "put() missing required argument 'item'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sq_m_put

;; ============================================================================
;; sq_m_put_nowait(rdi = args, rsi = nargs) -> None or 0
;; SimpleQueue.put_nowait(self, item)
;; ============================================================================
SPN_SELF  equ 8
SPN_ARGS  equ 16
SPN_KW0   equ 24
SPN_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sq_m_put_nowait, SPN_FRAME
    mov rax, [rdi]
    mov [rbp - SPN_SELF], rax
    add rdi, 8
    dec rsi
    mov [rbp - SPN_ARGS], rdi
    mov qword [rbp - SPN_KW0], 0
    lea rdx, [rel sq_put_nowait_kwnames]
    lea rcx, [rbp - SPN_KW0]
    lea r8, [rel sq_n_put_nowait]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 1
    ja .too_many
    test rax, rax
    jz .chk
    cmp qword [rbp - SPN_KW0], 0
    jne .dup
    mov rcx, [rbp - SPN_ARGS]
    mov rax, [rcx]
    mov [rbp - SPN_KW0], rax
.chk:
    mov rsi, [rbp - SPN_KW0]
    test rsi, rsi
    jz .missing
    mov rdi, [rbp - SPN_SELF]
    call sq_push_item
    test eax, eax
    jnz .fail
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.too_many:
    FAIL exc_TypeError_type, "put_nowait() takes exactly 1 argument", .fail
.dup:
    FAIL exc_TypeError_type, "put_nowait() got multiple values for argument 'item'", .fail
.missing:
    FAIL exc_TypeError_type, "put_nowait() missing required argument 'item'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sq_m_put_nowait

;; ============================================================================
;; sq_m_get(rdi = args, rsi = nargs) -> Value or 0
;; SimpleQueue.get(self, block=True, timeout=None)
;; ============================================================================
SMG_SELF    equ 8
SMG_ARGS    equ 16
SMG_KW1     equ 24                      ; timeout (out[1])
SMG_KW0     equ 32                      ; block   (out[0], lowest addr)
SMG_BLOCK   equ 40                      ; 0 or 1
SMG_HASTMO  equ 48                      ; 0 = infinite, 1 = deadline in SMG_TS
SMG_TMO_NS  equ 56                      ; timeout in nanoseconds (int64)
SMG_TS      equ 72                      ; struct timespec (16 bytes: -72 tv_sec, -64 tv_nsec)
SMG_ERR     equ 80                      ; saved errno
SMG_FRAME   equ 88                      ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL sq_m_get, SMG_FRAME
    push rbx
    mov rbx, [rdi]
    mov [rbp - SMG_SELF], rbx
    add rdi, 8
    dec rsi
    mov [rbp - SMG_ARGS], rdi
    mov qword [rbp - SMG_KW0], 0
    mov qword [rbp - SMG_KW1], 0
    lea rdx, [rel sq_get_kwnames]
    lea rcx, [rbp - SMG_KW0]
    lea r8, [rel sq_n_get]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 2
    ja .too_many
    mov r8, [rbp - SMG_ARGS]
    xor ecx, ecx
.fill:
    cmp rcx, rax
    jae .parse_block
    cmp qword [rbp - SMG_KW0 + rcx*8], 0
    jne .dup
    mov rdx, [r8 + rcx*8]
    mov [rbp - SMG_KW0 + rcx*8], rdx
    inc rcx
    jmp .fill

.parse_block:
    mov qword [rbp - SMG_BLOCK], 1
    mov rdi, [rbp - SMG_KW0]
    test rdi, rdi
    jz .parse_timeout
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - SMG_BLOCK], rax

.parse_timeout:
    mov qword [rbp - SMG_HASTMO], 0
    cmp qword [rbp - SMG_BLOCK], 0
    je .try_fast
    mov rdi, [rbp - SMG_KW1]
    test rdi, rdi
    jz .try_fast
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .try_fast

    ; Convert timeout to double seconds
    call math_to_double
    ERR_M1 .fail
    ; Reject NaN
    ucomisd xmm0, xmm0
    jp .nan_timeout
    ; Reject negative timeout
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jb .neg_timeout
    ; Reject +Inf or timeout >= 9.2e9 seconds (int64 ns overflow)
    movsd xmm1, [rel sq_max_timeout_sec]
    ucomisd xmm0, xmm1
    jae .overflow_timeout
    ; Convert seconds -> nanoseconds (round up)
    mulsd xmm0, [rel sq_ns_per_sec_f64]
    cvttsd2si rax, xmm0
    cvtsi2sd xmm1, rax
    ucomisd xmm0, xmm1
    jbe .tmo_ok
    inc rax
.tmo_ok:
    mov [rbp - SMG_TMO_NS], rax
    mov qword [rbp - SMG_HASTMO], 1

.try_fast:
    ; Fast non-blocking acquire without detaching runtime thread
    mov rdi, [rbx + PySimpleQueueObject.sq_sem]
    call sem_trywait
    test eax, eax
    jz .pop
    cmp qword [rbp - SMG_BLOCK], 0
    je .raise_empty
    cmp qword [rbp - SMG_HASTMO], 0
    je .wait_loop
    cmp qword [rbp - SMG_TMO_NS], 0
    je .raise_empty

    ; Compute CLOCK_MONOTONIC deadline = now + tmo_ns
    mov edi, CLOCK_MONOTONIC
    lea rsi, [rbp - SMG_TS]
    call clock_gettime
    mov rax, [rbp - SMG_TMO_NS]
    xor edx, edx
    mov ecx, NS_PER_SEC
    div rcx                             ; rax = sec, rdx = nsec
    add [rbp - SMG_TS], rax
    add rdx, [rbp - SMG_TS + 8]
    cmp rdx, NS_PER_SEC
    jb .dl_ok
    sub rdx, NS_PER_SEC
    inc qword [rbp - SMG_TS]
.dl_ok:
    mov [rbp - SMG_TS + 8], rdx

.wait_loop:
    ALLOW_THREADS_BEGIN
    cmp qword [rbp - SMG_HASTMO], 0
    je .wait_forever
    mov rdi, [rbx + PySimpleQueueObject.sq_sem]
    mov esi, CLOCK_MONOTONIC
    lea rdx, [rbp - SMG_TS]
    call sem_clockwait
    jmp .waited
.wait_forever:
    mov rdi, [rbx + PySimpleQueueObject.sq_sem]
    call sem_wait
.waited:
    mov dword [rbp - SMG_ERR], 0
    test eax, eax
    jz .reattach
    call __errno_location
    mov eax, [rax]
    mov [rbp - SMG_ERR], eax
    mov eax, -1
.reattach:
    ALLOW_THREADS_END                   ; rax survives
    test eax, eax
    jz .pop
    cmp dword [rbp - SMG_ERR], EINTR_ERRNO
    jne .raise_empty
    call signal_run_pending
    test eax, eax
    jz .wait_loop
    jmp .fail                           ; signal handler raised

.pop:
    mov rdi, rbx
    call sq_pop_item
    pop rbx
    leave
    ret

.raise_empty:
    call sq_raise_empty
    pop rbx
    leave
    ret
.too_many:
    FAIL exc_TypeError_type, "get() takes at most 2 arguments", .fail
.dup:
    FAIL exc_TypeError_type, "get() got multiple values for argument", .fail
.nan_timeout:
    FAIL exc_ValueError_type, "cannot convert float NaN to integer", .fail
.neg_timeout:
    FAIL exc_ValueError_type, "'timeout' must be a non-negative number", .fail
.overflow_timeout:
    FAIL exc_OverflowError_type, "timeout value is too large", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sq_m_get

;; ============================================================================
;; sq_m_get_nowait(rdi = args, rsi = nargs) -> Value or 0
;; SimpleQueue.get_nowait(self)
;; ============================================================================
DEF_FUNC_LOCAL sq_m_get_nowait, 8       ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "get_nowait() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, [rbx + PySimpleQueueObject.sq_sem]
    call sem_trywait
    test eax, eax
    jnz .empty
    mov rdi, rbx
    call sq_pop_item
    pop rbx
    leave
    ret
.empty:
    call sq_raise_empty
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sq_m_get_nowait

;; ============================================================================
;; sq_m_empty(rdi = args, rsi = nargs) -> bool
;; SimpleQueue.empty(self)
;; ============================================================================
DEF_FUNC_LOCAL sq_m_empty
    NO_KEYWORDS_RET "empty() takes no keyword arguments", .fail
    mov rcx, [rdi]
    OBJ_LOCK rcx
    mov rdx, [rcx + PySimpleQueueObject.sq_count]
    OBJ_UNLOCK rcx
    lea rax, [rel bool_true]
    test rdx, rdx
    jz .ret_bool
    lea rax, [rel bool_false]
.ret_bool:
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sq_m_empty

;; ============================================================================
;; sq_m_qsize(rdi = args, rsi = nargs) -> int
;; SimpleQueue.qsize(self)
;; ============================================================================
DEF_FUNC_LOCAL sq_m_qsize
    NO_KEYWORDS_RET "qsize() takes no keyword arguments", .fail
    mov rcx, [rdi]
    OBJ_LOCK rcx
    mov rdi, [rcx + PySimpleQueueObject.sq_count]
    OBJ_UNLOCK rcx
    call int_from_i64
    V_PACK rax, rdx
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sq_m_qsize

;; ============================================================================
;; queue_make_empty_type() -> PyTypeObject* (_queue.Empty(Exception)) or 0
;; ============================================================================
QME_NAME  equ 8
QME_BASES equ 16
QME_NS    equ 24
QME_KEY   equ 32
QME_VAL   equ 40
QME_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL queue_make_empty_type, QME_FRAME
    lea rdi, [rel sq_n_Empty]
    call str_from_cstr_heap
    mov [rbp - QME_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - QME_BASES], rax
    lea rcx, [rel exc_Exception_type]
    INCREF rcx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    call dict_new
    mov [rbp - QME_NS], rax

    lea rdi, [rel sq_n_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - QME_KEY], rax
    lea rdi, [rel sq_n_module]
    call str_from_cstr_heap
    mov [rbp - QME_VAL], rax
    mov rdi, [rbp - QME_NS]
    mov rsi, [rbp - QME_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - QME_KEY]
    call obj_decref
    mov rdi, [rbp - QME_VAL]
    call obj_decref

    lea rdi, [rel sq_n_dunder_qname]
    call str_from_cstr_heap
    mov [rbp - QME_KEY], rax
    mov rdi, [rbp - QME_NS]
    mov rsi, rax
    mov rdx, [rbp - QME_NAME]
    call dict_set_str
    mov rdi, [rbp - QME_KEY]
    call obj_decref

    mov rdi, [rbp - QME_NAME]
    mov rsi, [rbp - QME_BASES]
    mov rdx, [rbp - QME_NS]
    call type_from_parts
    push rax
    sub rsp, 8
    mov rdi, [rbp - QME_NAME]
    call obj_decref
    mov rdi, [rbp - QME_BASES]
    call obj_decref
    mov rdi, [rbp - QME_NS]
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
END_FUNC queue_make_empty_type

;; ============================================================================
;; queue_module_create() -> PyModuleObject* (_queue)
;; ============================================================================
QMC_KEY   equ 8
QMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global queue_module_create
DEF_FUNC queue_module_create, QMC_FRAME
    push rbx
    push r12

    ; 1. Populate simplequeue_type.tp_dict
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel sq_n_put]
    lea rdx, [rel sq_m_put]
    mov ecx, 1
    mov r8, -6                  ; max_args=4, accepts keywords (-(4+2))
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel sq_n_put_nowait]
    lea rdx, [rel sq_m_put_nowait]
    mov ecx, 1
    mov r8, -4                  ; max_args=2, accepts keywords (-(2+2))
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel sq_n_get]
    lea rdx, [rel sq_m_get]
    mov ecx, 1
    mov r8, -5                  ; max_args=3, accepts keywords (-(3+2))
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel sq_n_get_nowait]
    lea rdx, [rel sq_m_get_nowait]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel sq_n_empty]
    lea rdx, [rel sq_m_empty]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel sq_n_qsize]
    lea rdx, [rel sq_m_qsize]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    call add_class_getitem

    lea rax, [rel simplequeue_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 2. Create _queue.Empty(Exception)
    call queue_make_empty_type
    test rax, rax
    jz .fail
    mov [rel queue_empty_type], rax
    INCREF rax                          ; keep global ref

    ; 3. Build _queue module dict
    call dict_new
    mov r12, rax

    lea rdi, [rel sq_n_Empty]
    call str_from_cstr_heap
    mov [rbp - QMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rel queue_empty_type]
    call dict_set_str
    mov rdi, [rbp - QMC_KEY]
    call obj_decref
    mov rdi, [rel queue_empty_type]
    call obj_decref

    lea rdi, [rel sq_n_SimpleQueue]
    call str_from_cstr_heap
    mov [rbp - QMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel simplequeue_type]
    call dict_set_str
    mov rdi, [rbp - QMC_KEY]
    call obj_decref

    lea rdi, [rel sq_n_module]
    call str_from_cstr_heap
    mov [rbp - QMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - QMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC queue_module_create

section .data
align 8
global simplequeue_type
simplequeue_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq sq_tp_name                       ; tp_name
    dq PySimpleQueueObject_size         ; tp_basicsize
    dq sq_dealloc                       ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq sq_type_new                      ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in queue_module_create)
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                                ; tp_bases
    dq sq_traverse                      ; tp_traverse
    dq sq_clear_slot                    ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer

section .rodata
align 8
sq_ns_per_sec_f64:  dq 1.0e9
sq_max_timeout_sec: dq 9.2e9

sq_n_module:        db "_queue", 0
sq_tp_name:         db "_queue.SimpleQueue", 0
sq_n_SimpleQueue:   db "SimpleQueue", 0
sq_n_Empty:         db "Empty", 0
sq_n_put:           db "put", 0
sq_n_put_nowait:    db "put_nowait", 0
sq_n_get:           db "get", 0
sq_n_get_nowait:    db "get_nowait", 0
sq_n_empty:         db "empty", 0
sq_n_qsize:         db "qsize", 0
sq_n_dunder_mod:    db "__module__", 0
sq_n_dunder_qname:  db "__qualname__", 0
sq_kw_item:         db "item", 0
sq_kw_block:        db "block", 0
sq_kw_timeout:      db "timeout", 0

align 8
sq_put_kwnames:
    dq sq_kw_item, sq_kw_block, sq_kw_timeout, 0

sq_put_nowait_kwnames:
    dq sq_kw_item, 0

sq_get_kwnames:
    dq sq_kw_block, sq_kw_timeout, 0
