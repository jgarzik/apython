; _tracemalloc records raw allocator blocks and copies the allocating thread's
; live source locations. The table owns only libc memory. Its leaf lock never
; covers Python API calls or a reference release, even when an allocation
; arrives under another runtime lock.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"


extern ap_malloc_raw, ap_free_raw, ap_realloc_raw
extern ap_memcpy
extern malloc, free
extern code_addr2line
extern tuple_new, list_new, dict_new, dict_get, dict_set
extern module_new, builtin_func_new, obj_decref
extern str_from_cstr_heap, str_new_heap
extern exc_TypeError_type, exc_ValueError_type, exc_MemoryError_type
extern exc_RuntimeError_type
extern ap_malloc, ap_free, ap_realloc
extern set_exception
extern none_singleton, bool_true, bool_false
extern obj_as_index

TM_BUCKETS equ 16384
TM_MAX_FRAMES equ 65535

struc Trace
    .next:      resq 1
    .address:   resq 1
    .size:      resq 1
    .storage:   resq 1
    .domain:    resq 1
    .nframe:    resd 1
    .total:     resd 1
    .frames:
endstruc

; Repeated after Trace. Filename bytes are followed by padding to a word.
struc TraceFrame
    .length:    resq 1
    .line:      resq 1
    .filename:
endstruc

section .bss
alignb 64
tm_buckets: resq TM_BUCKETS
tm_current: resq 1
tm_peak:    resq 1
tm_memory:  resq 1
tm_count:   resq 1
tm_lock:    resd 1
global tracemalloc_running
tracemalloc_running: resd 1

section .data
tm_limit: dq 1

section .rodata
tm_module: db "_tracemalloc", 0
tm_test_module: db "_testtracemalloc", 0
tm_start_name: db "start", 0
tm_stop_name: db "stop", 0
tm_clear_name: db "clear_traces", 0
tm_is_tracing_name: db "is_tracing", 0
tm_limit_name: db "get_traceback_limit", 0
tm_memory_name: db "get_tracemalloc_memory", 0
tm_usage_name: db "get_traced_memory", 0
tm_reset_peak_name: db "reset_peak", 0
tm_get_object_name: db "_get_object_traceback", 0
tm_get_traces_name: db "_get_traces", 0
tm_track_name: db "track", 0
tm_untrack_name: db "untrack", 0
tm_get_traceback_name: db "get_traceback", 0
tm_alloc0_name: db "check_alloc0", 0
tm_dict_ver_name: db "_dict_get_version", 0
align 8
tm_unknown_frame:
    dq 9, 0
    db "<unknown>"

section .text

;; A frame running its closure or generator prologue has yet to enter the
;; function body. Attribute allocations there to the caller.
%macro TM_SKIP_INCOMPLETE 2
    test %1, %1
    jz %2
    cmp byte [%1], OP_MAKE_CELL
    je %2
    cmp byte [%1], OP_COPY_FREE_VARS
    je %2
    cmp byte [%1], OP_RETURN_GENERATOR
    je %2
%endmacro

;; tm_find_link(rdi = allocation address, rsi = domain) -> rax = address of
;; bucket/link whose value is the matching Trace*, or NULL. Caller holds
;; tm_lock. The allocator's own blocks are domain 0; PyTraceMalloc_Track's
;; callers name others.
DEF_FUNC_BARE_LOCAL tm_find_link
    mov rax, rdi
    shr rax, 4
    mov rcx, rax
    shr rcx, 14
    xor rax, rcx
    and eax, TM_BUCKETS - 1
    lea rcx, [rel tm_buckets]
    lea rax, [rcx + rax*8]
.next:
    mov rcx, [rax]
    test rcx, rcx
    jz .done
    cmp [rcx + Trace.address], rdi
    jne .link
    cmp [rcx + Trace.domain], rsi
    je .done
.link:
    lea rax, [rcx + Trace.next]
    jmp .next
.done:
    ret
END_FUNC tm_find_link

;; tm_forget_locked(rdi = allocation address, rsi = domain) -> nothing
DEF_FUNC_LOCAL tm_forget_locked
    call tm_find_link
    mov rdi, [rax]
    test rdi, rdi
    jz .done
    mov rcx, [rdi + Trace.next]
    mov [rax], rcx
    mov rcx, [rdi + Trace.size]
    sub [rel tm_current], rcx
    mov rcx, [rdi + Trace.storage]
    sub [rel tm_memory], rcx
    dec qword [rel tm_count]
    call free wrt ..plt
.done:
    leave
    ret
END_FUNC tm_forget_locked

;; tm_capture_locked(rdi = address, rsi = requested bytes, rdx = domain)
;;   -> nothing
;; The current thread owns its frame chain. Capture only published frames,
;; including when an allocation happens while a new frame is being set up.
TC_NFRAME equ 8
TC_TOTAL equ 16
TC_STORAGE equ 24
TC_DOMAIN equ 32
DEF_FUNC_LOCAL tm_capture_locked, 40
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rbx, rdi
    mov r12, rsi
    mov [rbp - TC_DOMAIN], rdx
    mov rsi, rdx
    call tm_forget_locked
    cmp dword [gs:ThreadState.ts_tracemalloc_pause], 0
    jne .done
    mov r13, [gs:ThreadState.eval_saved_r12]
    mov r14, [rel tm_limit]
    mov r15d, Trace_size
    xor ecx, ecx
    xor edx, edx
.size_frame:
    test r13, r13
    jz .size_ready
    mov rax, [r13 + PyFrame.disp_ip]
    TM_SKIP_INCOMPLETE rax, .size_next
    ; Skip internal frames of the Python _io stand-in so allocation traces match
    ; CPython's C _io module.
    mov rax, [r13 + PyFrame.code]
    mov rax, [rax + PyCodeObject.co_filename]
    push rcx
    push rdx
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rax + PyStrObject.ob_size]
    CSTRING rdx, "_io.py"
    extern pc_is_dynload_path
    call pc_is_dynload_path
    pop rdx
    pop rcx
    test eax, eax
    jnz .size_next
    inc edx
    cmp rcx, r14
    jae .size_next
    mov rax, [r13 + PyFrame.code]
    mov rax, [rax + PyCodeObject.co_filename]
    mov rax, [rax + PyStrObject.ob_size]
    add rax, TraceFrame_size + 7
    and rax, -8
    add r15, rax
    inc ecx
.size_next:
    mov r13, [r13 + PyFrame.prev_frame]
    cmp edx, TM_MAX_FRAMES
    jb .size_frame
.size_ready:
    mov [rbp - TC_NFRAME], rcx
    mov [rbp - TC_TOTAL], rdx
    mov [rbp - TC_STORAGE], r15
    mov rdi, r15
    call malloc wrt ..plt
    test rax, rax
    jz .done
    mov r14, rax
    mov [r14 + Trace.address], rbx
    mov [r14 + Trace.size], r12
    mov [r14 + Trace.storage], r15
    mov rax, [rbp - TC_DOMAIN]
    mov [r14 + Trace.domain], rax
    mov eax, [rbp - TC_NFRAME]
    mov [r14 + Trace.nframe], eax
    mov eax, [rbp - TC_TOTAL]
    mov [r14 + Trace.total], eax
    mov r13, [gs:ThreadState.eval_saved_r12]
    lea r15, [r14 + Trace.frames]
.copy_frame:
    cmp qword [rbp - TC_NFRAME], 0
    je .insert
    mov rsi, [r13 + PyFrame.disp_ip]
    TM_SKIP_INCOMPLETE rsi, .copy_next
    mov rax, [r13 + PyFrame.code]
    mov rax, [rax + PyCodeObject.co_filename]
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rax + PyStrObject.ob_size]
    CSTRING rdx, "_io.py"
    call pc_is_dynload_path
    test eax, eax
    jnz .copy_next
    mov rsi, [r13 + PyFrame.disp_ip]
    mov rdi, [r13 + PyFrame.code]
    sub rsi, rdi
    sub rsi, PyCodeObject.co_code
    shr rsi, 1
    call code_addr2line
    mov [r15 + TraceFrame.line], rax
    mov rsi, [r13 + PyFrame.code]
    mov rsi, [rsi + PyCodeObject.co_filename]
    mov rdx, [rsi + PyStrObject.ob_size]
    mov [r15 + TraceFrame.length], rdx
    add rsi, PyStrObject.data
    lea rdi, [r15 + TraceFrame.filename]
    call ap_memcpy
    mov rdx, [r15 + TraceFrame.length]
    lea r15, [r15 + rdx + TraceFrame_size + 7]
    and r15, -8
    dec qword [rbp - TC_NFRAME]
.copy_next:
    mov r13, [r13 + PyFrame.prev_frame]
    jmp .copy_frame
.insert:
    mov rdi, rbx
    mov rsi, [rbp - TC_DOMAIN]
    call tm_find_link
    mov qword [r14 + Trace.next], 0
    mov [rax], r14
    add [rel tm_current], r12
    mov rax, [rel tm_current]
    cmp rax, [rel tm_peak]
    jbe .memory
    mov [rel tm_peak], rax
.memory:
    mov rax, [rbp - TC_STORAGE]
    add [rel tm_memory], rax
    inc qword [rel tm_count]
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_capture_locked

;; tracemalloc_record(rdi = address, rsi = size) -> rax = address
;; Used for a fresh allocation and when a Python freelist reissues a block.
DEF_FUNC tracemalloc_record
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    RT_LOCK tm_lock
    cmp dword [rel tracemalloc_running], 0
    je .unlock
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call tm_capture_locked
.unlock:
    RT_UNLOCK tm_lock
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC tracemalloc_record

;; tracemalloc_malloc(rdi = size) -> rax = allocation, called from ap_malloc
DEF_FUNC tracemalloc_malloc, 8
    push rbx
    mov rbx, rdi
    call ap_malloc_raw
    cmp dword [gs:ThreadState.ts_tracemalloc_pause], 0
    jne .done
    mov rdi, rax
    mov rsi, rbx
    call tracemalloc_record
.done:
    pop rbx
    leave
    ret
END_FUNC tracemalloc_malloc

;; tracemalloc_free(rdi = address) -> nothing, called from ap_free
DEF_FUNC tracemalloc_free, 8
    push rbx
    mov rbx, rdi
    test rdi, rdi
    jz .release
    RT_LOCK tm_lock
    mov rdi, rbx
    xor esi, esi
    call tm_forget_locked
    RT_UNLOCK tm_lock
.release:
    mov rdi, rbx
    pop rbx
    leave
    jmp ap_free_raw
END_FUNC tracemalloc_free

;; tracemalloc_realloc(rdi = old address, rsi = size) -> rax = allocation
;; Keep the lock across the raw resize so a new allocator client cannot
;; insert an entry for a moved block's old address before we remove it.
TR_RESIZED equ 8
DEF_FUNC tracemalloc_realloc, 8
    push rbx
    mov rbx, rsi
    RT_LOCK tm_lock
    mov [rbp - TR_RESIZED], rdi
    call ap_realloc_raw
    mov rdi, [rbp - TR_RESIZED]
    mov [rbp - TR_RESIZED], rax
    test rdi, rdi
    jz .record
    xor esi, esi
    call tm_forget_locked
.record:
    cmp dword [rel tracemalloc_running], 0
    je .done
    cmp dword [gs:ThreadState.ts_tracemalloc_pause], 0
    jne .done
    mov rdi, [rbp - TR_RESIZED]
    mov rsi, rbx
    xor edx, edx
    call tm_capture_locked
.done:
    RT_UNLOCK tm_lock
    mov rax, [rbp - TR_RESIZED]
    pop rbx
    leave
    ret
END_FUNC tracemalloc_realloc

;; tm_delete_chain(rdi = Trace*) -> nothing
DEF_FUNC_LOCAL tm_delete_chain, 8
    push rbx
.next:
    test rdi, rdi
    jz .done
    mov rbx, [rdi + Trace.next]
    call free wrt ..plt
    mov rdi, rbx
    jmp .next
.done:
    pop rbx
    leave
    ret
END_FUNC tm_delete_chain

;; tm_clear_locked() -> nothing
DEF_FUNC_LOCAL tm_clear_locked
    push rbx
    push r12
    lea rbx, [rel tm_buckets]
    lea r12, [rbx + TM_BUCKETS * 8]
.next:
    mov rdi, [rbx]
    mov qword [rbx], 0
    call tm_delete_chain
    add rbx, 8
    cmp rbx, r12
    jb .next
    mov qword [rel tm_current], 0
    mov qword [rel tm_peak], 0
    mov qword [rel tm_memory], 0
    mov qword [rel tm_count], 0
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_clear_locked

;; tracemalloc_start(rdi = validated frame limit) -> nothing
DEF_FUNC tracemalloc_start
    RT_LOCK tm_lock
    cmp dword [rel tracemalloc_running], 0
    jne .done
    mov [rel tm_limit], rdi
    mov dword [rel tracemalloc_running], 1
.done:
    RT_UNLOCK tm_lock
    leave
    ret
END_FUNC tracemalloc_start

;; tracemalloc_fork_prepare() -> nothing
;; A traced resize can wait on the allocator leaf lock. Fork takes this
;; lock after the world is stopped, and releases it on all three exits.
DEF_FUNC tracemalloc_fork_prepare
    RT_LOCK tm_lock
    leave
    ret
END_FUNC tracemalloc_fork_prepare

;; tracemalloc_fork_done() -> nothing, release the tracker lock after fork
DEF_FUNC tracemalloc_fork_done
    RT_UNLOCK tm_lock
    leave
    ret
END_FUNC tracemalloc_fork_done

;; tm_duplicate(rdi = Trace*) -> a detached libc copy or NULL on exhaustion
DEF_FUNC_LOCAL tm_duplicate, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + Trace.storage]
    call malloc wrt ..plt
    test rax, rax
    jz .done
    mov rdi, rax
    mov rsi, rbx
    mov rdx, [rbx + Trace.storage]
    call ap_memcpy
    mov qword [rax + Trace.next], 0
.done:
    pop rbx
    leave
    ret
END_FUNC tm_duplicate

;; tm_render_frames(rdi = copied trace) -> owned ((filename, lineno), ...)
DEF_FUNC_LOCAL tm_render_frames, 8
    push rbx
    push r12
    push r13
    push r14
    push r15
    lea r12, [rdi + Trace.frames]
    mov r13d, [rdi + Trace.nframe]
    test r13d, r13d
    jnz .allocate
    lea r12, [rel tm_unknown_frame]
    mov r13d, 1
.allocate:
    mov rdi, r13
    call tuple_new
    mov rbx, rax
    mov r15, [rax + PyTupleObject.ob_item]
.next:
    mov edi, 2
    call tuple_new
    mov [r15], rax
    mov r14, [rax + PyTupleObject.ob_item]
    lea rdi, [r12 + TraceFrame.filename]
    mov rsi, [r12 + TraceFrame.length]
    call str_new_heap
    mov [r14], rax
    mov rdi, [r12 + TraceFrame.line]
    call val_from_i64
    mov [r14 + 8], rax
    mov rdx, [r12 + TraceFrame.length]
    lea r12, [r12 + rdx + TraceFrame_size + 7]
    and r12, -8
    add r15, 8
    dec r13d
    jnz .next
    mov rax, rbx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_render_frames

%macro TM_ARITY 2
    NO_KEYWORDS_RET "tracemalloc function takes no keyword arguments", %2
    cmp rsi, %1
    je %%ok
    FAIL exc_TypeError_type, "tracemalloc function: wrong number of arguments", %2
%%ok:
%endmacro

;; start([nframe]) -> None
DEF_FUNC_LOCAL tm_start
    NO_KEYWORDS_RET "start() takes no keyword arguments", .fail
    cmp rsi, 1
    ja .arity
    je .decode
    mov edi, 1
    jmp .start
.decode:
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .fail
    lea rcx, [rax - 1]
    cmp rcx, TM_MAX_FRAMES - 1
    ja .range
    mov rdi, rax
.start:
    call tracemalloc_start
    RET_NONE
    leave
    ret
.arity:
    FAIL exc_TypeError_type, "start() takes at most 1 argument", .fail
.range:
    FAIL exc_ValueError_type, "the number of frames must be in range [1; 65535]", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_start

%macro TM_STATE_MUTATOR 2
DEF_FUNC_LOCAL %1
    TM_ARITY 0, .fail
    RT_LOCK tm_lock
    %2
    RT_UNLOCK tm_lock
    lea rax, [rel none_singleton]
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC %1
%endmacro

%macro TM_STOP 0
    mov dword [rel tracemalloc_running], 0
    call tm_clear_locked
%endmacro

%macro TM_CLEAR 0
    call tm_clear_locked
%endmacro

%macro TM_RESET_PEAK 0
    mov rax, [rel tm_current]
    mov [rel tm_peak], rax
%endmacro

TM_STATE_MUTATOR tm_stop, TM_STOP
TM_STATE_MUTATOR tm_clear, TM_CLEAR
TM_STATE_MUTATOR tm_reset_peak, TM_RESET_PEAK

;; is_tracing() -> bool
DEF_FUNC_LOCAL tm_is_tracing
    TM_ARITY 0, .fail
    lea rax, [rel bool_false]
    lea rcx, [rel bool_true]
    cmp dword [rel tracemalloc_running], 0
    cmovne rax, rcx
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_is_tracing

;; get_traceback_limit() -> int
DEF_FUNC_LOCAL tm_get_limit
    TM_ARITY 0, .fail
    mov rdi, [rel tm_limit]
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_get_limit

;; get_tracemalloc_memory() -> int
DEF_FUNC_LOCAL tm_get_memory
    TM_ARITY 0, .fail
    mov rdi, [rel tm_memory]
    add rdi, TM_BUCKETS * 8
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_get_memory

;; get_traced_memory() -> (current, peak)
DEF_FUNC_LOCAL tm_get_usage, 8
    push rbx
    push r12
    push r13
    TM_ARITY 0, .fail
    RT_LOCK tm_lock
    mov r12, [rel tm_current]
    mov r13, [rel tm_peak]
    RT_UNLOCK tm_lock
    inc dword [gs:ThreadState.ts_tracemalloc_pause]
    mov edi, 2
    call tuple_new
    mov rbx, rax
    mov rdi, r12
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rdi, r13
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    dec dword [gs:ThreadState.ts_tracemalloc_pause]
    mov rax, rbx
    jmp .done
.fail:
    xor eax, eax
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_get_usage

;; tm_traceback_of(rdi = address, rsi = domain) -> owned frames or None
;; Fails: 0
DEF_FUNC_LOCAL tm_traceback_of, 8
    push rbx
    RT_LOCK tm_lock
    call tm_find_link
    mov rdi, [rax]
    test rdi, rdi
    jz .unlock_missing
    call tm_duplicate
    mov rbx, rax
    RT_UNLOCK tm_lock
    test rbx, rbx
    jz .oom
    inc dword [gs:ThreadState.ts_tracemalloc_pause]
    mov rdi, rbx
    call tm_render_frames
    xchg rbx, rax
    dec dword [gs:ThreadState.ts_tracemalloc_pause]
    mov rdi, rax
    call free wrt ..plt
    mov rax, rbx
    jmp .done
.unlock_missing:
    RT_UNLOCK tm_lock
    LOAD_NONE rax
    jmp .done
.oom:
    FAIL exc_MemoryError_type, "cannot copy allocation trace", .fail
.fail:
    xor eax, eax
.done:
    pop rbx
    leave
    ret
END_FUNC tm_traceback_of

;; _get_object_traceback(obj) -> frames or None
DEF_FUNC_LOCAL tm_get_object
    TM_ARITY 1, .fail
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .missing
    mov rax, [rdi + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .lookup
    sub rdi, GC_HEAD_SIZE
.lookup:
    xor esi, esi
    call tm_traceback_of
    ERR_NULL .fail
    leave
    ret
.missing:
    RET_NONE
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_get_object

;; tm_args_key(rdi = args, rsi = nargs, edx = how many of them to decode)
;;   -> fills [rcx], [rcx + 8], ... with the decoded integers; rax = 0
;; Fails: -1
;;
;; PyTraceMalloc_Track's arguments as _testcapi parses them: a domain, an
;; address and, for a track, a size. They are plain integers; anything with
;; __index__ is accepted, as PyArg_ParseTuple's "I" and "n" accept it.
DEF_FUNC_LOCAL tm_args_key, 8
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rcx
    lea r13, [rdi + rdx*8]
.next:
    cmp rbx, r13
    jae .ok
    mov rdi, [rbx]
    call obj_as_index
    ERR_M1 .fail
    mov [r12], rax
    add rbx, 8
    add r12, 8
    jmp .next
.ok:
    xor eax, eax
    jmp .done
.fail:
    mov rax, -1
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_args_key

;; _testtracemalloc.track(domain, ptr, size[, release_gil]) -> None
;; PyTraceMalloc_Track: record a block an extension allocated itself, with
;; the caller's frames. A second track of the same (domain, ptr) replaces the
;; first. RuntimeError when not tracing, as _testcapi reports CPython's -2.
;; There is no GIL to release, so release_gil is accepted and ignored.
TK_SIZE equ 8                           ; decoded upward from TK_DOMAIN
TK_PTR equ 16
TK_DOMAIN equ 24
TK_FRAME equ 32
DEF_FUNC_LOCAL tm_track, TK_FRAME
    NO_KEYWORDS_RET "track() takes no keyword arguments", .fail
    lea rax, [rsi - 3]
    cmp rax, 1
    ja .arity
    mov edx, 3
    lea rcx, [rbp - TK_DOMAIN]
    call tm_args_key
    ERR_M1 .fail
    RT_LOCK tm_lock
    cmp dword [rel tracemalloc_running], 0
    je .stopped
    mov rdi, [rbp - TK_PTR]
    mov rsi, [rbp - TK_SIZE]
    mov rdx, [rbp - TK_DOMAIN]
    call tm_capture_locked
    RT_UNLOCK tm_lock
    RET_NONE
    leave
    ret
.stopped:
    RT_UNLOCK tm_lock
    FAIL exc_RuntimeError_type, "PyTraceMalloc_Track error", .fail
.arity:
    FAIL exc_TypeError_type, "track() takes 3 or 4 arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_track

;; _testtracemalloc.untrack(domain, ptr[, release_gil]) -> None
;; PyTraceMalloc_Untrack: forget a block, whether or not it was tracked.
;; RuntimeError when not tracing, as _testcapi reports CPython's -2.
TU_PTR equ 8                            ; decoded upward from TU_DOMAIN
TU_DOMAIN equ 16
TU_FRAME equ 16
DEF_FUNC_LOCAL tm_untrack, TU_FRAME
    NO_KEYWORDS_RET "untrack() takes no keyword arguments", .fail
    lea rax, [rsi - 2]
    cmp rax, 1
    ja .arity
    mov edx, 2
    lea rcx, [rbp - TU_DOMAIN]
    call tm_args_key
    ERR_M1 .fail
    RT_LOCK tm_lock
    cmp dword [rel tracemalloc_running], 0
    je .stopped
    mov rdi, [rbp - TU_PTR]
    mov rsi, [rbp - TU_DOMAIN]
    call tm_forget_locked
    RT_UNLOCK tm_lock
    RET_NONE
    leave
    ret
.stopped:
    RT_UNLOCK tm_lock
    FAIL exc_RuntimeError_type, "PyTraceMalloc_Untrack error", .fail
.arity:
    FAIL exc_TypeError_type, "untrack() takes 2 or 3 arguments", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_untrack

;; _testtracemalloc.get_traceback(domain, ptr) -> frames or None
;; _PyTraceMalloc_GetTraceback: the frames recorded for (domain, ptr).
DEF_FUNC_LOCAL tm_get_traceback, TU_FRAME
    TM_ARITY 2, .fail
    mov edx, 2
    lea rcx, [rbp - TU_DOMAIN]
    call tm_args_key
    ERR_M1 .fail
    mov rdi, [rbp - TU_PTR]
    mov rsi, [rbp - TU_DOMAIN]
    call tm_traceback_of
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_get_traceback

;; _testtracemalloc.check_alloc0() -> None
;; A zero-byte request through every allocator entry, traced or not: what
;; _testcapi.test_pymem_alloc0 asks of PyMem_Malloc(0) and its siblings,
;; asked of the funnel every allocation here goes through.
DEF_FUNC_LOCAL tm_check_alloc0
    TM_ARITY 0, .fail
    xor edi, edi
    call ap_malloc
    mov rdi, rax
    call ap_free
    xor edi, edi
    xor esi, esi
    call ap_realloc                     ; realloc(NULL, 0)
    mov rdi, rax
    xor esi, esi
    call ap_realloc                     ; realloc(p, 0)
    mov rdi, rax
    call ap_free
    RET_NONE
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC tm_check_alloc0

;; tm_copy_table() -> rax = copied chain, rdx = count, or rdx = -1 on OOM
DEF_FUNC_LOCAL tm_copy_table
    push rbx
    push r12
    push r13
    push r14
    xor r13d, r13d
    RT_LOCK tm_lock
    mov r14, [rel tm_count]
    test r14, r14
    jz .release
    lea rbx, [rel tm_buckets]
.bucket:
    mov r12, [rbx]
.next:
    test r12, r12
    jz .advance
    mov rdi, r12
    call tm_duplicate
    test rax, rax
    jz .oom
    mov [rax + Trace.next], r13
    mov r13, rax
    mov r12, [r12 + Trace.next]
    jmp .next
.advance:
    add rbx, 8
    lea rax, [rel tm_buckets + TM_BUCKETS * 8]
    cmp rbx, rax
    jb .bucket
    jmp .release
.oom:
    mov r14, -1
.release:
    RT_UNLOCK tm_lock
    mov rax, r13
    mov rdx, r14
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_copy_table

;; tm_snapshot_row(rdi = trace, rsi = memo) -> owned (domain, size, frames, depth)
;; Fails: 0
DEF_FUNC_LOCAL tm_snapshot_row
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    call tm_render_frames
    mov rbx, rax
    mov rdi, r13
    mov rsi, rbx
    call dict_get
    ERR_DICT_GET .drop
    test rax, rax
    jz .insert
    mov r14, rax
    mov rdi, rbx
    call obj_decref
    mov rbx, r14
    jmp .row
.insert:
    mov rdi, r13
    mov rsi, rbx
    mov rdx, rbx
    call dict_set
    ERR_M1 .drop
.row:
    mov edi, 4
    call tuple_new
    mov r14, rax
    mov rax, [rax + PyTupleObject.ob_item]
    mov [rax + 16], rbx
    mov rdi, [r12 + Trace.domain]
    call val_from_i64
    mov rcx, [r14 + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rdi, [r12 + Trace.size]
    call val_from_i64
    mov rcx, [r14 + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov edi, [r12 + Trace.total]
    call val_from_i64
    mov rcx, [r14 + PyTupleObject.ob_item]
    mov [rcx + 24], rax
    mov rax, r14
    jmp .done
.drop:
    mov rdi, rbx
    call obj_decref
    xor eax, eax
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_snapshot_row

;; _get_traces() -> list of (domain, size, frames, depth)
DEF_FUNC_LOCAL tm_get_traces, 8
    push rbx
    push r12
    push r13
    push r14
    push r15
    TM_ARITY 0, .fail
    call tm_copy_table
    mov rbx, rax
    test rdx, rdx
    js .oom
    inc dword [gs:ThreadState.ts_tracemalloc_pause]
    mov rdi, rdx
    call list_new
    mov r12, rax
    test rbx, rbx
    jz .empty
    call dict_new
    mov r13, rax
    mov r14, [r12 + PyListObject.ob_item]
    xor r15d, r15d
.next:
    mov rdi, rbx
    mov rsi, r13
    call tm_snapshot_row
    ERR_NULL .drop
    mov [r14 + r15*8], rax
    inc r15
    mov [r12 + PyListObject.ob_size], r15
    mov rdi, rbx
    mov rbx, [rbx + Trace.next]
    call free wrt ..plt
    test rbx, rbx
    jnz .next
    mov rdi, r13
    call obj_decref
.empty:
    dec dword [gs:ThreadState.ts_tracemalloc_pause]
    mov rax, r12
    jmp .done
.drop:
    mov rdi, r13
    call obj_decref
    mov rdi, r12
    call obj_decref
    dec dword [gs:ThreadState.ts_tracemalloc_pause]
    mov rdi, rbx
    call tm_delete_chain
    jmp .fail
.oom:
    mov rdi, rbx
    call tm_delete_chain
    FAIL exc_MemoryError_type, "cannot copy allocation traces", .fail
.fail:
    xor eax, eax
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_get_traces

;; tm_module_from(rdi = module name, rsi = owned namespace) -> the module
;; Consumes the namespace reference; the module holds its own.
DEF_FUNC_LOCAL tm_module_from, 8
    push rbx
    push r12
    push r13
    mov r12, rsi
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rbx
    mov rsi, r12
    call module_new
    mov r13, rax
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tm_module_from

;; tracemalloc_module_create() -> the _tracemalloc module
DEF_FUNC tracemalloc_module_create, 8
    push rbx
    push r12
    push r13
    call dict_new
    mov r12, rax
    MODULE_ADD_FUNC tm_start, tm_start_name
    MODULE_ADD_FUNC tm_stop, tm_stop_name
    MODULE_ADD_FUNC tm_clear, tm_clear_name
    MODULE_ADD_FUNC tm_is_tracing, tm_is_tracing_name
    MODULE_ADD_FUNC tm_get_limit, tm_limit_name
    MODULE_ADD_FUNC tm_get_memory, tm_memory_name
    MODULE_ADD_FUNC tm_get_usage, tm_usage_name
    MODULE_ADD_FUNC tm_reset_peak, tm_reset_peak_name
    MODULE_ADD_FUNC tm_get_object, tm_get_object_name
    MODULE_ADD_FUNC tm_get_traces, tm_get_traces_name
    lea rdi, [rel tm_module]
    mov rsi, r12
    call tm_module_from
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC tracemalloc_module_create

;; ============================================================================
;; tm_dict_get_version(rdi = args, rsi = nargs) -> Value (int)
;; Fails: 0
;; Return PyDictObject.dk_version for a dict (or dict subclass), exposed as
;; _testcapi.dict_get_version (PEP 509).
;; ============================================================================
DEF_FUNC_LOCAL tm_dict_get_version
    cmp rsi, 1
    jne .dgv_arity
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .dgv_type
    mov rax, [rdi + PyObject.ob_type]
    extern dict_type
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .dgv_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jz .dgv_type
.dgv_ok:
    mov rdi, [rdi + PyDictObject.dk_version]
    call val_from_i64
    leave
    ret
.dgv_arity:
    SET_EXC exc_TypeError_type, "dict_get_version() takes exactly one argument"
    leave
    ret
.dgv_type:
    SET_EXC exc_TypeError_type, "dict_get_version() argument must be dict"
    leave
    ret
END_FUNC tm_dict_get_version

;; testtracemalloc_module_create() -> the _testtracemalloc module
;;
;; PyTraceMalloc_Track's side of the table, which CPython reaches only from C
;; and lib/_testcapi.py re-exports under _testcapi's names.  A module of its
;; own so that _tracemalloc's surface stays CPython's.
DEF_FUNC testtracemalloc_module_create, 8
    push rbx
    push r12
    push r13
    call dict_new
    mov r12, rax
    MODULE_ADD_FUNC tm_track, tm_track_name
    MODULE_ADD_FUNC tm_untrack, tm_untrack_name
    MODULE_ADD_FUNC tm_get_traceback, tm_get_traceback_name
    MODULE_ADD_FUNC tm_check_alloc0, tm_alloc0_name
    MODULE_ADD_FUNC tm_dict_get_version, tm_dict_ver_name
    lea rdi, [rel tm_test_module]
    mov rsi, r12
    call tm_module_from
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC testtracemalloc_module_create
