; io_buffered.asm - Core engine for _io.BufferedReader / BufferedWriter / BufferedRandom
;
; Owns the per-stream non-reentrant owner-tracked lock, the dual fast-FileIO /
; generic-Python raw-stream bridge, and the unlocked buffered read/write/flush/
; readline/seek engines.  Type construction and Python method wrappers live in
; io_buffered_types.asm.

%include "macros.inc"
%include "object.inc"
%include "io.inc"
%include "attach.inc"
%include "errno.inc"

; --- from io.asm ---
extern io_fileio_type
extern io_unsupported_type
extern io_read_retry
extern io_write_retry
extern im_n_read
extern im_n_readinto
extern im_n_write
extern im_n_seek
extern im_n_tell
extern im_n_flush
extern im_a_closed

; --- runtime / objects ---
extern ap_malloc
extern ap_realloc
extern ap_free
extern ap_memcpy
extern ap_memmove
extern sys_lseek
extern signal_run_pending
extern eval_breaker
extern rt_threaded
extern rt_fork_gen
extern rt_fork_reinit_lock
extern interp_finalizing
extern rt_finalizing
extern write
extern _exit
extern set_exception
extern set_oserror
extern exc_new
extern exc_install
extern exc_ValueError_type
extern exc_TypeError_type
extern exc_OSError_type
extern exc_RuntimeError_type
extern exc_BlockingIOError_type
extern exc_MemoryError_type
extern obj_decref
extern obj_is_true
extern obj_as_index
extern obj_call_n
extern obj_repr
extern obj_getattr_raw
extern obj_getattr_opt
extern attr_miss_swallow
extern set_attribute_error
extern int_is_integer
extern str_from_cstr_heap
extern str_intern_cstr
extern str_concat
extern bytes_from_data
extern bytes_new
extern bytes_type
extern bytearray_new
extern bytearray_type
extern memoryview_from_object
extern memoryview_release_internal
extern dict_get
extern type_is_subtype

; --- exports to io_buffered_types.asm (and later io_text.asm) ---
global buf_lock_enter
global buf_lock_leave
global buf_check_init
global buf_check_detached
global buf_raw_is_closed
global buf_raw_read_into
global buf_raw_seek
global buf_raw_tell
global buf_raw_flush
global buf_flush_unlocked
global buf_discard_read_unlocked
global buf_read_unlocked
global buf_read1_unlocked
global buf_peek_unlocked
global buf_readline_unlocked
global buf_write_unlocked
global buf_check_raw_fast
global buf_call_method_0
global buf_call_method_1
global buf_call_method_2
global buf_read1_into_buf
global buf_write_raw_bytes
global buf_flush_native

section .rodata

buf_msg_uninit:         db "I/O operation on uninitialized object", 0
buf_msg_detached:       db "raw stream has been detached", 0
buf_msg_reentrant:      db "reentrant call inside ", 0
buf_msg_closed_read:    db "read of closed file", 0
buf_msg_closed_write:   db "write to closed file", 0
buf_msg_closed_flush:   db "flush of closed file", 0
buf_msg_closed_peek:    db "peek of closed file", 0
buf_msg_blocking:       db "write could not complete without blocking", 0
buf_msg_ri_type:        db "raw readinto() returned invalid type", 0
buf_msg_ri_len:         db "raw readinto() returned invalid length", 0
buf_msg_rd_type:        db "raw read() returned invalid type", 0
buf_msg_rd_toomuch:     db "raw read() returned too much data", 0
buf_msg_wr_type:        db "raw write() returned invalid type", 0
buf_msg_wr_len:         db "write() returned incorrect number of bytes", 0
buf_msg_bad_seek:       db "seek() returned an invalid position", 0
buf_msg_bad_tell:       db "tell() returned an invalid position", 0
buf_msg_oom:            db "out of memory", 0
buf_msg_not_readable:   db "read", 0
buf_msg_not_writable:   db "write", 0
buf_fatal_pre:          db "Fatal Python error: _enter_buffered_busy: could not acquire lock for "
buf_fatal_pre_len       equ $ - buf_fatal_pre
buf_fatal_fallback:     db "<buffered stream>"
buf_fatal_fallback_len  equ $ - buf_fatal_fallback
buf_fatal_post:         db " at interpreter shutdown, possibly due to daemon threads", 10
buf_fatal_post_len      equ $ - buf_fatal_post

; Method names checked in FileIO.__dict__ to verify unshadowed fast path
buf_m_read:             db "read", 0
buf_m_readinto:         db "readinto", 0
buf_m_write:            db "write", 0
buf_m_seek:             db "seek", 0
buf_m_tell:             db "tell", 0
buf_m_flush:            db "flush", 0
buf_m_close:            db "close", 0
buf_m_closed:           db "closed", 0
align 8
buf_fast_shadow_names:
    dq buf_m_read
    dq buf_m_readinto
    dq buf_m_write
    dq buf_m_seek
    dq buf_m_tell
    dq buf_m_flush
    dq buf_m_close
    dq buf_m_closed
    dq 0

section .text

;; ============================================================================
;; buf_check_init(rdi = self) -> rax = 0 ok, -1 with ValueError
;; Fails: -1
;; ============================================================================
DEF_FUNC_BARE buf_check_init
    test dword [rdi + PyBufferedObject.b_flags], BUF_OK
    jz .uninit
    xor eax, eax
    ret
.uninit:
    push rbp
    mov rbp, rsp
    and rsp, -16
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_uninit]
    call set_exception
    mov rax, -1
    leave
    ret
END_FUNC buf_check_init

;; ============================================================================
;; buf_check_detached(rdi = self) -> rax = raw ptr (borrowed), or 0 with exc
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE buf_check_detached
    test dword [rdi + PyBufferedObject.b_flags], BUF_OK
    jz .uninit
    mov rax, [rdi + PyBufferedObject.b_raw]
    test rax, rax
    jz .detached
    ret
.uninit:
    push rbp
    mov rbp, rsp
    and rsp, -16
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_uninit]
    call set_exception
    RET_NULL
    leave
    ret
.detached:
    push rbp
    mov rbp, rsp
    and rsp, -16
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_detached]
    call set_exception
    RET_NULL
    leave
    ret
END_FUNC buf_check_detached

;; ============================================================================
;; buf_check_raw_fast(rdi = self, rsi = raw) -> void
;; Probes whether raw is an exact FileIO with no shadowed I/O method in
;; inst_dict; sets BUF_FAST_FILEIO and snapshots b_raw_dict_ver if so.
;; ============================================================================
BCRF_SELF equ 8
BCRF_RAW  equ 16
BCRF_DICT equ 24
BCRF_FRAME equ 24               ; + 1 push = 32, 16-aligned
DEF_FUNC buf_check_raw_fast, BCRF_FRAME
    push rbx
    and dword [rdi + PyBufferedObject.b_flags], ~BUF_FAST_FILEIO
    mov qword [rdi + PyBufferedObject.b_raw_dict_ver], 0
    mov rax, [rsi + PyObject.ob_type]
    cmp rax, [rel io_fileio_type]
    jne .bcrf_done
    mov rcx, [rsi + PyFileIOObject.inst_dict]
    test rcx, rcx
    jz .bcrf_fast_nodict

    mov [rbp - BCRF_SELF], rdi
    mov [rbp - BCRF_RAW], rsi
    mov [rbp - BCRF_DICT], rcx
    lea rbx, [rel buf_fast_shadow_names]
.bcrf_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .bcrf_fast_dict
    call str_from_cstr_heap
    mov rdx, rax
    push rdx
    sub rsp, 8
    mov rdi, [rbp - BCRF_DICT]
    mov rsi, rdx
    call dict_get               ; err: str key hash/eq cannot fail
    mov r8, rax
    add rsp, 8
    pop rdi
    push r8
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop r8
    test r8, r8
    jnz .bcrf_done              ; shadowed method found -> slow path
    add rbx, 8
    jmp .bcrf_loop

.bcrf_fast_dict:
    mov rdi, [rbp - BCRF_SELF]
    mov rcx, [rbp - BCRF_DICT]
    mov rax, [rcx + PyDictObject.dk_version]
    mov [rdi + PyBufferedObject.b_raw_dict_ver], rax
    or dword [rdi + PyBufferedObject.b_flags], BUF_FAST_FILEIO
    jmp .bcrf_done

.bcrf_fast_nodict:
    or dword [rdi + PyBufferedObject.b_flags], BUF_FAST_FILEIO
.bcrf_done:
    pop rbx
    leave
    ret
END_FUNC buf_check_raw_fast

;; ============================================================================
;; buf_is_fast_fileio(rdi = self) -> eax = 1 if fast FileIO still valid, else 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL buf_is_fast_fileio
    test dword [rdi + PyBufferedObject.b_flags], BUF_FAST_FILEIO
    jz .no
    mov rcx, [rdi + PyBufferedObject.b_raw]
    test rcx, rcx
    jz .no
    mov rax, [rcx + PyFileIOObject.inst_dict]
    test rax, rax
    jz .check_nodict
    mov rdx, [rdi + PyBufferedObject.b_raw_dict_ver]
    cmp [rax + PyDictObject.dk_version], rdx
    jne .no
    mov eax, 1
    ret
.check_nodict:
    cmp qword [rdi + PyBufferedObject.b_raw_dict_ver], 0
    jne .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC buf_is_fast_fileio

;; ============================================================================
;; buf_reentrant_err(rdi = self) -> rax = -1 with RuntimeError pending
;; Fails: -1
;; ============================================================================
BRE_SELF  equ 8
BRE_REPR  equ 16
BRE_PRE   equ 24
BRE_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL buf_reentrant_err, BRE_FRAME
    push rbx
    mov [rbp - BRE_SELF], rdi
    call obj_repr               ; err: fallback to generic message on failure
    test rax, rax
    jnz .bre_have_repr
    ; Clear repr error and use generic RuntimeError
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .bre_generic
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.bre_generic:
    SET_EXC exc_RuntimeError_type, "reentrant call inside buffered stream"
    mov rax, -1
    pop rbx
    leave
    ret
.bre_have_repr:
    mov [rbp - BRE_REPR], rax
    lea rdi, [rel buf_msg_reentrant]
    call str_from_cstr_heap
    mov [rbp - BRE_PRE], rax
    mov rdi, rax
    mov rsi, [rbp - BRE_REPR]
    call str_concat             ; err: 0 checked after releasing operands
    mov rbx, rax
    mov rdi, [rbp - BRE_PRE]
    call obj_decref
    mov rdi, [rbp - BRE_REPR]
    call obj_decref
    test rbx, rbx
    jz .bre_fail
    lea rdi, [rel exc_RuntimeError_type]
    mov rsi, rbx
    call exc_new
    mov rdi, rbx
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .bre_fail
    call exc_install
.bre_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_reentrant_err

;; ============================================================================
;; buf_lock_enter(rdi = self) -> rax = 0 ok, -1 with RuntimeError/signal exc
;; Fails: -1
;; Fast path when single-threaded (3 instructions); owner-tracked futex lock
;; with fork reset, reentrancy detection, and ALLOW_THREADS when threaded.
;; ============================================================================
BLE_SELF  equ 8
BLE_TS    equ 16
BLE_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC buf_lock_enter, BLE_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [gs:ThreadState.ts_self]

    cmp byte [rel rt_threaded], 0
    jne .ble_threaded

    ; Single-threaded fast path
    mov rax, [rbx + PyBufferedObject.b_owner]
    test rax, rax
    jnz .ble_st_held
    mov [rbx + PyBufferedObject.b_owner], r12
    mov dword [rbx + PyBufferedObject.b_lock_word], 1
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.ble_st_held:
    cmp rax, r12
    je .ble_reentrant
    ; Post-fork leftover owner from dead thread -> reset
    mov rcx, [rel rt_fork_gen]
    cmp [rbx + PyBufferedObject.b_fork_gen], rcx
    jne .ble_st_reset
    cmp qword [rel interp_finalizing], 0
    jne .ble_finalizing
    cmp qword [rel rt_finalizing], 0
    jne .ble_finalizing
    jmp .ble_reentrant
.ble_st_reset:
    mov [rbx + PyBufferedObject.b_fork_gen], rcx
    mov [rbx + PyBufferedObject.b_owner], r12
    mov dword [rbx + PyBufferedObject.b_lock_word], 1
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.ble_threaded:
%ifdef HELGRIND
    ; b_owner is read unlocked on purpose: only its own thread can match it.
    lea rax, [rbx + PyBufferedObject.b_owner]
    HG_DISABLE_CHECKING rax, 8
    lea rax, [rbx + PyBufferedObject.b_lock_word]
    HG_DISABLE_CHECKING rax, 4
%endif
    ; Reset lock state after fork if generation changed
    mov rax, [rel rt_fork_gen]
    cmp [rbx + PyBufferedObject.b_fork_gen], rax
    je .ble_gen_ok
    RT_LOCK rt_fork_reinit_lock
    mov rax, [rel rt_fork_gen]
    cmp [rbx + PyBufferedObject.b_fork_gen], rax
    je .ble_reinit_done
    mov qword [rbx + PyBufferedObject.b_owner], 0
    mov dword [rbx + PyBufferedObject.b_lock_word], 0
    mov [rbx + PyBufferedObject.b_fork_gen], rax
.ble_reinit_done:
    RT_UNLOCK rt_fork_reinit_lock
.ble_gen_ok:
    ; Check same-thread reentrancy first
    cmp [rbx + PyBufferedObject.b_owner], r12
    je .ble_reentrant

    ; Try uncontended CAS 0 -> 1
    xor eax, eax
    mov edx, 1
    lock cmpxchg [rbx + PyBufferedObject.b_lock_word], edx
    jz .ble_acquired

    ; Contended: check reentrancy again, then check shutdown deadlock
    cmp [rbx + PyBufferedObject.b_owner], r12
    je .ble_reentrant
    cmp qword [rel interp_finalizing], 0
    jne .ble_finalizing
    cmp qword [rel rt_finalizing], 0
    jne .ble_finalizing

    mov [rbp - BLE_SELF], rbx
    mov [rbp - BLE_TS], r12
.ble_wait_loop:
    mov eax, 2
    xchg [rbx + PyBufferedObject.b_lock_word], eax
    test eax, eax
    jz .ble_acquired
    cmp [rbx + PyBufferedObject.b_owner], r12
    je .ble_reentrant
    ALLOW_THREADS_BEGIN
    lea rdi, [rbx + PyBufferedObject.b_lock_word]
    mov esi, FUTEX_WAIT_PRIVATE
    mov edx, 2
    xor r10d, r10d
    mov eax, SYS_futex
    syscall
    ALLOW_THREADS_END
    cmp rax, -EINTR
    jne .ble_wait_loop
    call signal_run_pending
    test eax, eax
    jz .ble_wait_loop
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret

.ble_acquired:
%ifdef HELGRIND
    lea rax, [rbx + PyBufferedObject.b_lock_word]
    HG_HAPPENS_AFTER rax
%endif
    mov [rbx + PyBufferedObject.b_owner], r12
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.ble_finalizing:
    mov rdi, rbx
    call obj_repr               ; err: fallback to static label on failure
    mov r12, rax
    mov edi, 2
    lea rsi, [rel buf_fatal_pre]
    mov edx, buf_fatal_pre_len
    call write
    test r12, r12
    jz .ble_fin_fb
    mov edi, 2
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, [r12 + PyStrObject.ob_size]
    call write
    jmp .ble_fin_post
.ble_fin_fb:
    mov edi, 2
    lea rsi, [rel buf_fatal_fallback]
    mov edx, buf_fatal_fallback_len
    call write
.ble_fin_post:
    mov edi, 2
    lea rsi, [rel buf_fatal_post]
    mov edx, buf_fatal_post_len
    call write
    mov edi, 1
    call _exit

.ble_reentrant:
    mov rdi, rbx
    call buf_reentrant_err      ; err: returns -1 with RuntimeError
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_lock_enter

;; ============================================================================
;; buf_lock_leave(rdi = self) -> void
;; Preserves rax (return value) so callers can unlock around returns cleanly.
;; ============================================================================
DEF_FUNC_BARE buf_lock_leave
    mov qword [rdi + PyBufferedObject.b_owner], 0
    cmp byte [rel rt_threaded], 0
    jne .bll_threaded
    mov dword [rdi + PyBufferedObject.b_lock_word], 0
    ret
.bll_threaded:
    push rax
%ifdef HELGRIND
    lea rax, [rdi + PyBufferedObject.b_lock_word]
    HG_HAPPENS_BEFORE rax
%endif
    xor eax, eax
    xchg [rdi + PyBufferedObject.b_lock_word], eax
    cmp eax, 2
    je .bll_wake
    pop rax
    ret
.bll_wake:
    push rbp
    mov rbp, rsp
    and rsp, -16
    push rcx
    push rdx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    lea rdi, [rdi + PyBufferedObject.b_lock_word]
    mov esi, FUTEX_WAKE_PRIVATE
    mov edx, 1
    xor r10d, r10d
    mov eax, SYS_futex
    syscall
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    leave
    pop rax
    ret
END_FUNC buf_lock_leave

;; ============================================================================
;; buf_getattr_required(rdi = obj, rsi = name cstr) -> rax = Value or 0
;; Fails: 0
;; Look up a required attribute on obj, raising AttributeError (or preserving
;; a __getattr__ AttributeError / other exception) if missing.
;; ============================================================================
BGR_OBJ   equ 8
BGR_NAME  equ 16
BGR_VAL   equ 24
BGR_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL buf_getattr_required, BGR_FRAME
    mov [rbp - BGR_OBJ], rdi
    mov rdi, rsi
    call str_intern_cstr
    mov [rbp - BGR_NAME], rax
    mov rdi, [rbp - BGR_OBJ]
    mov rsi, rax
    call obj_getattr_raw        ; err: checked below before releasing name
    mov [rbp - BGR_VAL], rax
    test rax, rax
    jz .bgr_miss
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .bgr_ok
    call attr_miss_swallow
.bgr_ok:
    mov rdi, [rbp - BGR_NAME]
    call obj_decref
    mov rax, [rbp - BGR_VAL]
    leave
    ret
.bgr_miss:
    cmp qword [gs:ThreadState.attr_error_pending], 0
    jne .bgr_set_attr_err
    cmp qword [gs:ThreadState.current_exception], 0
    jne .bgr_drop_fail
.bgr_set_attr_err:
    mov rdi, [rbp - BGR_OBJ]
    mov rsi, [rbp - BGR_NAME]
    xor edx, edx
    call set_attribute_error
.bgr_drop_fail:
    mov rdi, [rbp - BGR_NAME]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC buf_getattr_required

;; ============================================================================
;; buf_call_method_0(rdi = obj, rsi = name cstr) -> rax = Value or 0
;; buf_call_method_1(rdi = obj, rsi = name cstr, rdx = arg0) -> rax = Value or 0
;; buf_call_method_2(rdi = obj, rsi = name cstr, rdx = arg0, rcx = arg1) -> rax
;; Fails: 0
;; ============================================================================
BCM_ARG0  equ 8
BCM_ARG1  equ 16
BCM_METH  equ 24
BCM_ARGS  equ 48                ; 2-slot argv at -48..-32
BCM_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC buf_call_method_0, BCM_FRAME
    push rbx
    call buf_getattr_required
    ERR_NULL .bcm0_fail
    mov rbx, rax
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: returned to caller after decref
    mov [rbp - BCM_METH], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - BCM_METH]
    pop rbx
    leave
    ret
.bcm0_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_call_method_0

;; ============================================================================
;; buf_call_method_1(rdi = obj, rsi = name cstr, rdx = arg0) -> rax = Value or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC buf_call_method_1, BCM_FRAME
    push rbx
    mov [rbp - BCM_ARG0], rdx
    call buf_getattr_required
    ERR_NULL .bcm1_fail
    mov rbx, rax
    mov rax, [rbp - BCM_ARG0]
    mov [rbp - BCM_ARGS], rax
    mov rdi, rbx
    lea rsi, [rbp - BCM_ARGS]
    mov edx, 1
    call obj_call_n             ; err: returned to caller after decref
    mov [rbp - BCM_METH], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - BCM_METH]
    pop rbx
    leave
    ret
.bcm1_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_call_method_1

;; ============================================================================
;; buf_call_method_2(rdi = obj, rsi = name cstr, rdx = arg0, rcx = arg1) -> rax
;; Fails: 0
;; ============================================================================
DEF_FUNC buf_call_method_2, BCM_FRAME
    push rbx
    mov [rbp - BCM_ARG0], rdx
    mov [rbp - BCM_ARG1], rcx
    call buf_getattr_required
    ERR_NULL .bcm2_fail
    mov rbx, rax
    mov rax, [rbp - BCM_ARG0]
    mov [rbp - BCM_ARGS], rax
    mov rax, [rbp - BCM_ARG1]
    mov [rbp - BCM_ARGS + 8], rax
    mov rdi, rbx
    lea rsi, [rbp - BCM_ARGS]
    mov edx, 2
    call obj_call_n             ; err: returned to caller after decref
    mov [rbp - BCM_METH], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - BCM_METH]
    pop rbx
    leave
    ret
.bcm2_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_call_method_2

;; ============================================================================
;; buf_raise_blocking_io(rdi = characters_written) -> rax = -1 (exc installed)
;; Fails: -1
;; Raises BlockingIOError(EAGAIN, "write could not complete without blocking", n)
;; ============================================================================
BBI_WR    equ 8
BBI_MSG   equ 16
BBI_ARGS  equ 48                ; 3-slot argv at -48..-24
BBI_FRAME equ 48                ; + 1 push = 64? 48+16? Wait: 1 push = 56 -> use 56
BBI_FRAME_A equ 56              ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL buf_raise_blocking_io, BBI_FRAME_A
    push rbx
    mov [rbp - BBI_WR], rdi
    lea rdi, [rel buf_msg_blocking]
    call str_from_cstr_heap
    mov [rbp - BBI_MSG], rax
    mov rcx, V_INT(11)
    mov [rbp - BBI_ARGS], rcx
    mov [rbp - BBI_ARGS + 8], rax
    mov rax, [rbp - BBI_WR]
    V_PACK_I64 rax, rcx
    mov [rbp - BBI_ARGS + 16], rax
    lea rdi, [rel exc_BlockingIOError_type]
    lea rsi, [rbp - BBI_ARGS]
    mov edx, 3
    call obj_call_n             ; err: if constructing fails, exc already set
    mov rbx, rax
    mov rax, [rbp - BBI_ARGS + 16]
    DECREF_V rax, rcx
    mov rdi, [rbp - BBI_MSG]
    call obj_decref
    test rbx, rbx
    jz .bbi_done
    mov rdi, rbx
    call exc_install
.bbi_done:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_raise_blocking_io

;; ============================================================================
;; buf_raw_is_closed(rdi = self) -> eax = 1 closed, 0 open, -1 error
;; Fails: -1
;; ============================================================================
BRIC_NAME equ 8
BRIC_VAL  equ 16
BRIC_FRAME equ 16               ; + 1 push = 32? No: 16 + 8 = 24 -> use 24!
BRIC_FRAME_A equ 24             ; + 1 push = 32, 16-aligned
DEF_FUNC buf_raw_is_closed, BRIC_FRAME_A
    push rbx
    mov rbx, rdi
    call buf_is_fast_fileio
    test eax, eax
    jz .bric_slow
    mov rax, [rbx + PyBufferedObject.b_raw]
    test qword [rax + PyFileIOObject.fio_flags], FIO_OPEN
    setz al
    movzx eax, al
    pop rbx
    leave
    ret
.bric_slow:
    mov rdi, [rbx + PyBufferedObject.b_raw]
    lea rsi, [rel im_a_closed]
    call buf_getattr_required
    ERR_NULL .bric_ret_err
    mov [rbp - BRIC_VAL], rax
    mov rdi, rax
    call obj_is_true            ; err: -1 propagated to caller after decref
    mov rbx, rax
    mov rdi, [rbp - BRIC_VAL]
    DECREF_V rdi, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
.bric_ret_err:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_raw_is_closed

;; ============================================================================
;; buf_raw_read_into(rdi = self, rsi = dst_ptr, rdx = n)
;;   -> rax = bytes read (>= 0), -1 on exception, -2 on non-blocking None/EAGAIN
;; Fails: -1
;; Fast FileIO reads directly via io_read_retry(fd, dst_ptr, n).
;; Custom raw uses raw.readinto(memoryview(bytearray(n))) or raw.read(n).
;; ============================================================================
BRRI_SELF  equ 8
BRRI_DST   equ 16
BRRI_N     equ 24
BRRI_BA    equ 32
BRRI_MV    equ 40
BRRI_METH  equ 48
BRRI_NAME  equ 56
BRRI_ARGS  equ 72               ; 1-slot argv at -72
BRRI_FRAME equ 72               ; + 1 push = 80, 16-aligned
DEF_FUNC buf_raw_read_into, BRRI_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BRRI_SELF], rdi
    mov [rbp - BRRI_DST], rsi
    mov [rbp - BRRI_N], rdx

    call buf_is_fast_fileio
    test eax, eax
    jz .brri_slow

    ; Fast exact FileIO path
    mov rax, [rbx + PyBufferedObject.b_raw]
    test qword [rax + PyFileIOObject.fio_flags], FIO_OPEN
    jz .brri_fast_closed
    mov rdi, [rax + PyFileIOObject.fio_fd]
    mov rsi, [rbp - BRRI_DST]
    mov rdx, [rbp - BRRI_N]
    call io_read_retry
    test rax, rax
    jns .brri_ret
    cmp rax, -EAGAIN
    je .brri_eagain
    cmp rax, -EINTR
    je .brri_err                ; signal handler raised; exc already pending
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .brri_err
.brri_fast_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_read]
    call set_exception
    jmp .brri_err

.brri_slow:
    ; Check if raw has readinto
    lea rdi, [rel im_n_readinto]
    call str_from_cstr_heap
    mov [rbp - BRRI_NAME], rax
    mov rdi, [rbx + PyBufferedObject.b_raw]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked below
    mov [rbp - BRRI_METH], rax
    mov rdi, [rbp - BRRI_NAME]
    call obj_decref
    mov rax, [rbp - BRRI_METH]
    test rax, rax
    jz .brri_no_readinto

    ; Call raw.readinto(memoryview(bytearray(n)))
    xor edi, edi
    mov rsi, [rbp - BRRI_N]
    call bytearray_new
    test rax, rax
    jz .brri_drop_meth_oom
    mov [rbp - BRRI_BA], rax
    mov rdi, rax
    call memoryview_from_object
    ERR_NULL .brri_drop_ba_meth
    mov [rbp - BRRI_MV], rax

    mov [rbp - BRRI_ARGS], rax
    mov rdi, [rbp - BRRI_METH]
    lea rsi, [rbp - BRRI_ARGS]
    mov edx, 1
    call obj_call_n             ; err: checked after releasing mv/meth
    mov rbx, rax                ; rbx = return value of readinto
    mov rdi, [rbp - BRRI_MV]
    call memoryview_release_internal ; err: owned temporary view always releases cleanly
    mov rdi, [rbp - BRRI_MV]
    call obj_decref
    mov rdi, [rbp - BRRI_METH]
    DECREF_V rdi, rcx

    test rbx, rbx
    jz .brri_drop_ba_err
    IS_NONE rbx
    je .brri_drop_ba_eagain

    ; Validate integer in [0, n]
    mov rdi, rbx
    call int_is_integer
    test eax, eax
    jz .brri_bad_ri_type
    mov rdi, rbx
    call obj_as_index
    ERR_M1 .brri_drop_res_ba
    mov [rbp - BRRI_METH], rax  ; reuse slot for got count
    mov rdi, rbx
    DECREF_V rdi, rcx

    mov rax, [rbp - BRRI_METH]
    test rax, rax
    js .brri_bad_ri_len
    cmp rax, [rbp - BRRI_N]
    jg .brri_bad_ri_len

    test rax, rax
    jz .brri_ri_copied
    mov rdi, [rbp - BRRI_DST]
    mov rcx, [rbp - BRRI_BA]
    mov rsi, [rcx + PyByteArrayObject.ob_bytes]
    mov rdx, rax
    call ap_memcpy
.brri_ri_copied:
    mov rdi, [rbp - BRRI_BA]
    call obj_decref
    mov rax, [rbp - BRRI_METH]
    jmp .brri_ret

.brri_no_readinto:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .brri_err
    ; Fallback to raw.read(n)
    mov rdx, [rbp - BRRI_N]
    V_PACK_I64 rdx, rcx
    mov [rbp - BRRI_METH], rdx  ; hold packed n across call
    mov rdi, [rbx + PyBufferedObject.b_raw]
    lea rsi, [rel im_n_read]
    call buf_call_method_1      ; err: checked after decref
    mov rbx, rax
    mov rax, [rbp - BRRI_METH]
    DECREF_V rax, rcx
    test rbx, rbx
    jz .brri_err
    IS_NONE rbx
    je .brri_eagain
    ; Validate bytes or bytearray
    V_TEST_PTR rbx, rax
    ja .brri_bad_rd_type
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    je .brri_rd_bytes
    IS_TYPE rax, bytearray_type
    je .brri_rd_ba
    mov rdi, rax
    lea rsi, [rel bytes_type]
    call type_is_subtype
    test eax, eax
    jnz .brri_rd_bytes
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel bytearray_type]
    call type_is_subtype
    test eax, eax
    jnz .brri_rd_ba
    jmp .brri_bad_rd_type

.brri_rd_bytes:
    mov rdx, [rbx + PyBytesObject.ob_size]
    cmp rdx, [rbp - BRRI_N]
    jg .brri_bad_rd_len
    mov [rbp - BRRI_METH], rdx
    test rdx, rdx
    jz .brri_rd_done
    mov rdi, [rbp - BRRI_DST]
    lea rsi, [rbx + PyBytesObject.data]
    call ap_memcpy
    jmp .brri_rd_done

.brri_rd_ba:
    mov rdx, [rbx + PyByteArrayObject.ob_size]
    cmp rdx, [rbp - BRRI_N]
    jg .brri_bad_rd_len
    mov [rbp - BRRI_METH], rdx
    test rdx, rdx
    jz .brri_rd_done
    mov rdi, [rbp - BRRI_DST]
    mov rsi, [rbx + PyByteArrayObject.ob_bytes]
    call ap_memcpy
.brri_rd_done:
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - BRRI_METH]
    jmp .brri_ret

.brri_bad_rd_type:
    mov rdi, rbx
    DECREF_V rdi, rcx
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel buf_msg_rd_type]
    call set_exception
    jmp .brri_err
.brri_bad_rd_len:
    mov rdi, rbx
    call obj_decref
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel buf_msg_rd_toomuch]
    call set_exception
    jmp .brri_err
.brri_bad_ri_type:
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rdi, [rbp - BRRI_BA]
    call obj_decref
    ; Chain OSError("raw readinto() returned invalid type") from TypeError(...)
    CSTRING rdi, "raw readinto() returned non-integer"
    call str_from_cstr_heap
    mov rbx, rax
    lea rdi, [rel exc_TypeError_type]
    mov rsi, rbx
    call exc_new
    mov [rbp - BRRI_NAME], rax  ; TypeError cause
    mov rdi, rbx
    call obj_decref
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel buf_msg_ri_type]
    call set_exception
    mov rcx, [gs:ThreadState.current_exception]
    mov rax, [rbp - BRRI_NAME]
    test rcx, rcx
    jz .brri_drop_cause
    test rax, rax
    jz .brri_err
    mov [rcx + PyExceptionObject.exc_cause], rax
    mov qword [rcx + PyExceptionObject.exc_suppress], 1
    INCREF rax
    mov [rcx + PyExceptionObject.exc_context], rax
    jmp .brri_err
.brri_drop_cause:
    test rax, rax
    jz .brri_err
    mov rdi, rax
    call obj_decref
    jmp .brri_err
.brri_bad_ri_len:
    mov rdi, [rbp - BRRI_BA]
    call obj_decref
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel buf_msg_ri_len]
    call set_exception
    jmp .brri_err
.brri_drop_res_ba:
    mov rdi, rbx
    DECREF_V rdi, rcx
.brri_drop_ba_err:
    mov rdi, [rbp - BRRI_BA]
    call obj_decref
    jmp .brri_err
.brri_drop_ba_eagain:
    mov rdi, [rbp - BRRI_BA]
    call obj_decref
    jmp .brri_eagain
.brri_drop_ba_meth:
    mov rdi, [rbp - BRRI_BA]
    call obj_decref
    mov rdi, [rbp - BRRI_METH]
    DECREF_V rdi, rcx
    jmp .brri_err
.brri_drop_meth_oom:
    mov rdi, [rbp - BRRI_METH]
    DECREF_V rdi, rcx
    lea rdi, [rel exc_MemoryError_type]
    lea rsi, [rel buf_msg_oom]
    call set_exception
    jmp .brri_err
.brri_eagain:
    mov rax, -2
    jmp .brri_ret
.brri_err:
    mov rax, -1
.brri_ret:
    pop rbx
    leave
    ret
END_FUNC buf_raw_read_into

;; ============================================================================
;; buf_raw_write(rdi = self, rsi = src_ptr, rdx = n)
;;   -> rax = bytes written (>= 0), -1 on exception, -2 on EAGAIN / None
;; Fails: -1
;; ============================================================================
BRW_SELF  equ 8
BRW_SRC   equ 16
BRW_N     equ 24
BRW_OBJ   equ 32
BRW_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL buf_raw_write, BRW_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BRW_SELF], rdi
    mov [rbp - BRW_SRC], rsi
    mov [rbp - BRW_N], rdx

    call buf_is_fast_fileio
    test eax, eax
    jz .brw_slow

    mov rax, [rbx + PyBufferedObject.b_raw]
    test qword [rax + PyFileIOObject.fio_flags], FIO_OPEN
    jz .brw_fast_closed
    mov rdi, [rax + PyFileIOObject.fio_fd]
    mov rsi, [rbp - BRW_SRC]
    mov rdx, [rbp - BRW_N]
    call io_write_retry
    test rax, rax
    jns .brw_ret
    cmp rax, -EAGAIN
    je .brw_eagain
    cmp rax, -EINTR
    je .brw_err
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .brw_err
.brw_fast_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_write]
    call set_exception
    jmp .brw_err

.brw_slow:
    mov rdi, [rbp - BRW_SRC]
    mov rsi, [rbp - BRW_N]
    call bytes_from_data
    mov [rbp - BRW_OBJ], rax
    mov rdi, [rbx + PyBufferedObject.b_raw]
    lea rsi, [rel im_n_write]
    mov rdx, rax
    call buf_call_method_1      ; err: checked after decref
    mov rbx, rax
    mov rdi, [rbp - BRW_OBJ]
    call obj_decref
    test rbx, rbx
    jz .brw_err
    IS_NONE rbx
    je .brw_eagain
    mov rdi, rbx
    call int_is_integer
    test eax, eax
    jz .brw_bad_type
    mov rdi, rbx
    call obj_as_index
    ERR_M1 .brw_drop_err
    mov [rbp - BRW_OBJ], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - BRW_OBJ]
    test rax, rax
    js .brw_bad_len
    cmp rax, [rbp - BRW_N]
    jg .brw_bad_len
    jmp .brw_ret

.brw_bad_type:
    mov rdi, rbx
    DECREF_V rdi, rcx
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel buf_msg_wr_type]
    call set_exception
    jmp .brw_err
.brw_bad_len:
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel buf_msg_wr_len]
    call set_exception
    jmp .brw_err
.brw_drop_err:
    mov rdi, rbx
    DECREF_V rdi, rcx
.brw_err:
    mov rax, -1
    jmp .brw_ret
.brw_eagain:
    mov rax, -2
.brw_ret:
    pop rbx
    leave
    ret
END_FUNC buf_raw_write

;; ============================================================================
;; buf_raw_seek(rdi = self, rsi = pos, rdx = whence) -> rax = new_pos or -1
;; Fails: -1
;; ============================================================================
BRSK_POS  equ 8
BRSK_WH   equ 16
BRSK_PVAL equ 24
BRSK_WVAL equ 32
BRSK_FRAME equ 40               ; + 1 push = 48, 16-aligned
DEF_FUNC buf_raw_seek, BRSK_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BRSK_POS], rsi
    mov [rbp - BRSK_WH], rdx

    call buf_is_fast_fileio
    test eax, eax
    jz .brsk_slow
    mov rax, [rbx + PyBufferedObject.b_raw]
    test qword [rax + PyFileIOObject.fio_flags], FIO_OPEN
    jz .brsk_fast_closed
    mov rdi, [rax + PyFileIOObject.fio_fd]
    mov rsi, [rbp - BRSK_POS]
    mov rdx, [rbp - BRSK_WH]
    call sys_lseek
    test rax, rax
    jns .brsk_ret
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .brsk_err
.brsk_fast_closed:
    SET_EXC exc_ValueError_type, "seek of closed file"
    jmp .brsk_err

.brsk_slow:
    mov rax, [rbp - BRSK_POS]
    V_PACK_I64 rax, rcx
    mov [rbp - BRSK_PVAL], rax
    mov rax, [rbp - BRSK_WH]
    V_PACK_I64 rax, rcx
    mov [rbp - BRSK_WVAL], rax
    mov rdi, [rbx + PyBufferedObject.b_raw]
    lea rsi, [rel im_n_seek]
    mov rdx, [rbp - BRSK_PVAL]
    mov rcx, [rbp - BRSK_WVAL]
    call buf_call_method_2      ; err: checked after decrefs
    mov rbx, rax
    mov rax, [rbp - BRSK_PVAL]
    DECREF_V rax, rcx
    mov rax, [rbp - BRSK_WVAL]
    DECREF_V rax, rcx
    test rbx, rbx
    jz .brsk_err
    mov rdi, rbx
    call obj_as_index
    ERR_M1 .brsk_drop_err
    mov [rbp - BRSK_POS], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - BRSK_POS]
    test rax, rax
    js .brsk_bad_pos
    jmp .brsk_ret
.brsk_bad_pos:
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel buf_msg_bad_seek]
    call set_exception
    jmp .brsk_err
.brsk_drop_err:
    mov rdi, rbx
    DECREF_V rdi, rcx
.brsk_err:
    mov rax, -1
.brsk_ret:
    pop rbx
    leave
    ret
END_FUNC buf_raw_seek

;; ============================================================================
;; buf_raw_tell(rdi = self) -> rax = pos (>= 0) or -1
;; Fails: -1
;; ============================================================================
DEF_FUNC buf_raw_tell, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call buf_is_fast_fileio
    test eax, eax
    jz .brt_slow
    mov rax, [rbx + PyBufferedObject.b_raw]
    test qword [rax + PyFileIOObject.fio_flags], FIO_OPEN
    jz .brt_fast_closed
    mov rdi, [rax + PyFileIOObject.fio_fd]
    xor esi, esi
    mov edx, 1                  ; SEEK_CUR
    call sys_lseek
    test rax, rax
    jns .brt_ret
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .brt_err
.brt_fast_closed:
    SET_EXC exc_ValueError_type, "I/O operation on closed file."
    jmp .brt_err

.brt_slow:
    mov rdi, [rbx + PyBufferedObject.b_raw]
    lea rsi, [rel im_n_tell]
    call buf_call_method_0
    ERR_NULL .brt_err
    mov rbx, rax
    mov rdi, rbx
    call obj_as_index
    ERR_M1 .brt_drop_err
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    js .brt_bad_pos
    jmp .brt_ret
.brt_bad_pos:
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel buf_msg_bad_tell]
    call set_exception
    jmp .brt_err
.brt_drop_err:
    mov rdi, rbx
    DECREF_V rdi, rcx
.brt_err:
    mov rax, -1
.brt_ret:
    pop rbx
    leave
    ret
END_FUNC buf_raw_tell

;; ============================================================================
;; buf_raw_flush(rdi = self) -> rax = 0 ok, -1 err
;; Fails: -1
;; ============================================================================
DEF_FUNC buf_raw_flush, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call buf_is_fast_fileio
    test eax, eax
    jz .brfl_slow
    mov rax, [rbx + PyBufferedObject.b_raw]
    test qword [rax + PyFileIOObject.fio_flags], FIO_OPEN
    jz .brfl_fast_closed
    xor eax, eax
    pop rbx
    leave
    ret
.brfl_fast_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_flush]
    call set_exception
    mov rax, -1
    pop rbx
    leave
    ret
.brfl_slow:
    mov rdi, [rbx + PyBufferedObject.b_raw]
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .brfl_err
    DECREF_V rax, rcx
    xor eax, eax
    pop rbx
    leave
    ret
.brfl_err:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_raw_flush

;; ============================================================================
;; buf_flush_unlocked(rdi = self) -> rax = 0 ok, -1 err (may raise BlockingIOError)
;; Fails: -1
;; Drains dirty write window b_buf[b_write_pos .. b_write_end) to raw.
;; Caller MUST hold buf_lock_enter(self).
;; ============================================================================
DEF_FUNC buf_flush_unlocked, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
.bfu_loop:
    mov rcx, [rbx + PyBufferedObject.b_write_pos]
    test rcx, rcx
    js .bfu_ok
    mov rdx, [rbx + PyBufferedObject.b_write_end]
    sub rdx, rcx
    jle .bfu_reset
    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_buf]
    add rsi, rcx
    call buf_raw_write          ; err: -1 or -2 checked below
    cmp rax, -2
    je .bfu_eagain
    test rax, rax
    js .bfu_fail
    add [rbx + PyBufferedObject.b_write_pos], rax
    mov rcx, [rbx + PyBufferedObject.b_write_pos]
    cmp rcx, [rbx + PyBufferedObject.b_write_end]
    jge .bfu_reset
    test qword [rel eval_breaker], EB_SIGNAL
    jz .bfu_loop
    call signal_run_pending
    test eax, eax
    jnz .bfu_fail
    jmp .bfu_loop
.bfu_reset:
    mov qword [rbx + PyBufferedObject.b_write_pos], -1
    mov qword [rbx + PyBufferedObject.b_write_end], 0
.bfu_ok:
    xor eax, eax
    pop rbx
    leave
    ret
.bfu_eagain:
    ; Compact remaining unwritten bytes to offset 0 before raising
    mov rcx, [rbx + PyBufferedObject.b_write_pos]
    test rcx, rcx
    jz .bfu_raise_block
    mov rdx, [rbx + PyBufferedObject.b_write_end]
    sub rdx, rcx
    mov rdi, [rbx + PyBufferedObject.b_buf]
    lea rsi, [rdi + rcx]
    mov qword [rbx + PyBufferedObject.b_write_pos], 0
    mov [rbx + PyBufferedObject.b_write_end], rdx
    call ap_memmove
.bfu_raise_block:
    xor edi, edi
    call buf_raise_blocking_io  ; err: always returns -1
.bfu_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_flush_unlocked

;; ============================================================================
;; buf_discard_read_unlocked(rdi = self) -> rax = 0 ok, -1 err
;; Fails: -1
;; For BufferedRandom before writing: seeks raw back by unread readahead and
;; clears the read window.
;; ============================================================================
DEF_FUNC buf_discard_read_unlocked, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .bdru_ok
    mov rax, [rbx + PyBufferedObject.b_pos]
    sub rax, rcx                ; rax = -(unread bytes) <= 0
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1
    test rax, rax
    jz .bdru_ok
    mov rdi, rbx
    mov rsi, rax
    mov edx, 1                  ; SEEK_CUR
    call buf_raw_seek
    ERR_M1 .bdru_fail
.bdru_ok:
    xor eax, eax
    pop rbx
    leave
    ret
.bdru_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_discard_read_unlocked

;; ============================================================================
;; buf_read_unlocked(rdi = self, rsi = n) -> rax = owned bytes or None, or 0 err
;; Fails: 0
;; n < 0 reads until EOF.  Caller MUST hold buf_lock_enter(self).
;; ============================================================================
BRU_SELF   equ 8
BRU_N      equ 16
BRU_OUT    equ 24               ; growable malloc buffer for multi-chunk reads
BRU_CAP    equ 32
BRU_HAVE   equ 40
BRU_EAGAIN equ 48               ; 1 if last raw read returned None
BRU_FRAME  equ 48               ; + 2 pushes = 64, 16-aligned
DEF_FUNC buf_read_unlocked, BRU_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - BRU_SELF], rdi
    mov [rbp - BRU_N], rsi

    call buf_check_detached
    ERR_NULL .bru_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bru_fail
    test eax, eax
    jnz .bru_closed

    ; If BufferedRandom has pending writes, flush them first
    cmp qword [rbx + PyBufferedObject.b_write_pos], 0
    jl .bru_no_flush
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .bru_fail
.bru_no_flush:

    mov r12, [rbp - BRU_N]
    test r12, r12
    js .bru_read_all
    jz .bru_empty

    ; Check available bytes in read buffer
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .bru_no_avail
    mov rax, [rbx + PyBufferedObject.b_pos]
    sub rcx, rax                ; rcx = avail
    cmp r12, rcx
    jg .bru_need_more

    ; --- Hot path 1: fully satisfied from b_buf! ---
    mov rdi, [rbx + PyBufferedObject.b_buf]
    add rdi, rax
    add rax, r12
    mov [rbx + PyBufferedObject.b_pos], rax
    mov rsi, r12
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret

.bru_no_avail:
    xor ecx, ecx
.bru_need_more:
    ; --- Hot path 2: avail == 0 and n <= b_size -> single refill into b_buf! ---
    test rcx, rcx
    jnz .bru_multi
    cmp r12, [rbx + PyBufferedObject.b_size]
    jg .bru_multi

    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_buf]
    mov rdx, [rbx + PyBufferedObject.b_size]
    call buf_raw_read_into      ; err: -1 / -2 checked below
    cmp rax, -2
    je .bru_ret_none
    test rax, rax
    js .bru_fail
    jz .bru_empty
    cmp rax, r12
    jge .bru_refill_enough

    ; Partial read (< n): keep reading into multi-chunk loop!
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov [rbx + PyBufferedObject.b_read_end], rax
    jmp .bru_multi

.bru_refill_enough:
    ; Fast return: take r12 bytes from b_buf[0..r12), keep b_buf[r12..rax)
    mov [rbx + PyBufferedObject.b_pos], r12
    mov [rbx + PyBufferedObject.b_read_end], rax
    mov rdi, [rbx + PyBufferedObject.b_buf]
    mov rsi, r12
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret

.bru_multi:
    ; General bounded read for n > avail: growable buffer capped at n
    mov qword [rbp - BRU_EAGAIN], 0
    mov rax, [rbx + PyBufferedObject.b_size]
    cmp r12, rax
    cmovl rax, r12
    cmp rax, 64
    jge .bru_m_cap_ok
    mov eax, 64
.bru_m_cap_ok:
    mov [rbp - BRU_CAP], rax
    mov rdi, rax
    call ap_malloc
    mov [rbp - BRU_OUT], rax
    mov qword [rbp - BRU_HAVE], 0

    ; Drain existing readahead first
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .bru_m_loop
    mov rax, [rbx + PyBufferedObject.b_pos]
    sub rcx, rax
    jle .bru_m_clear_rbuf
    mov rdi, [rbp - BRU_OUT]
    mov rsi, [rbx + PyBufferedObject.b_buf]
    add rsi, rax
    mov rdx, rcx
    mov [rbp - BRU_HAVE], rcx
    call ap_memcpy
.bru_m_clear_rbuf:
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1

.bru_m_loop:
    mov rax, [rbp - BRU_HAVE]
    cmp rax, r12
    jge .bru_m_finish
    mov rdx, r12
    sub rdx, rax                ; rdx = remaining needed

    ; If remaining < b_size, read b_size into b_buf so we keep readahead
    cmp rdx, [rbx + PyBufferedObject.b_size]
    jge .bru_m_direct

    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_buf]
    mov rdx, [rbx + PyBufferedObject.b_size]
    call buf_raw_read_into      ; err: -1 / -2 checked below
    cmp rax, -2
    je .bru_m_eagain
    test rax, rax
    js .bru_m_fail
    jz .bru_m_finish

    ; take = min(got, remaining)
    mov rcx, r12
    sub rcx, [rbp - BRU_HAVE]
    cmp rax, rcx
    jle .bru_m_take_all
    ; Overshoot: save remainder in b_buf[rcx..rax)
    mov [rbx + PyBufferedObject.b_pos], rcx
    mov [rbx + PyBufferedObject.b_read_end], rax
    mov rax, rcx
.bru_m_take_all:
    ; Ensure BRU_OUT has room for BRU_HAVE + rax
    push rax
    sub rsp, 8
    mov rsi, [rbp - BRU_HAVE]
    add rsi, rax
    cmp rsi, [rbp - BRU_CAP]
    jle .bru_m_copy_small
    mov rdi, [rbp - BRU_OUT]
    mov [rbp - BRU_CAP], rsi
    call ap_realloc
    mov [rbp - BRU_OUT], rax
.bru_m_copy_small:
    add rsp, 8
    pop rdx                     ; rdx = take
    mov rdi, [rbp - BRU_OUT]
    add rdi, [rbp - BRU_HAVE]
    mov rsi, [rbx + PyBufferedObject.b_buf]
    add [rbp - BRU_HAVE], rdx
    call ap_memcpy
    jmp .bru_m_loop

.bru_m_direct:
    ; Read directly into BRU_OUT (capped to 1 MiB per chunk so read(10**9) won't OOM)
    mov ecx, 1048576
    cmp rdx, rcx
    cmovg rdx, rcx
    mov rsi, [rbp - BRU_HAVE]
    add rsi, rdx
    cmp rsi, [rbp - BRU_CAP]
    jle .bru_m_dir_read
    mov rax, [rbp - BRU_CAP]
    add rax, rax
    cmp rax, rsi
    cmovl rax, rsi
    cmp rax, r12
    cmovg rax, r12
    mov [rbp - BRU_CAP], rax
    mov rdi, [rbp - BRU_OUT]
    mov rsi, rax
    push rdx
    sub rsp, 8
    call ap_realloc
    add rsp, 8
    pop rdx
    mov [rbp - BRU_OUT], rax
.bru_m_dir_read:
    mov rdi, rbx
    mov rsi, [rbp - BRU_OUT]
    add rsi, [rbp - BRU_HAVE]
    call buf_raw_read_into      ; err: -1 / -2 checked below
    cmp rax, -2
    je .bru_m_eagain
    test rax, rax
    js .bru_m_fail
    jz .bru_m_finish
    add [rbp - BRU_HAVE], rax
    jmp .bru_m_loop

.bru_m_eagain:
    mov qword [rbp - BRU_EAGAIN], 1
.bru_m_finish:
    mov rsi, [rbp - BRU_HAVE]
    test rsi, rsi
    jnz .bru_m_make_bytes
    mov rdi, [rbp - BRU_OUT]
    call ap_free
    cmp qword [rbp - BRU_EAGAIN], 0
    jne .bru_ret_none
    jmp .bru_empty
.bru_m_make_bytes:
    mov rdi, [rbp - BRU_OUT]
    call bytes_from_data
    mov r12, rax
    mov rdi, [rbp - BRU_OUT]
    call ap_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.bru_m_fail:
    mov rdi, [rbp - BRU_OUT]
    call ap_free
    jmp .bru_fail

.bru_read_all:
    ; n < 0: drain readahead, then read until EOF / EAGAIN
    mov qword [rbp - BRU_EAGAIN], 0
    mov rax, [rbx + PyBufferedObject.b_size]
    cmp rax, 8192
    jge .bru_ra_cap
    mov eax, 8192
.bru_ra_cap:
    mov [rbp - BRU_CAP], rax
    mov rdi, rax
    call ap_malloc
    mov [rbp - BRU_OUT], rax
    mov qword [rbp - BRU_HAVE], 0

    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .bru_ra_loop
    mov rax, [rbx + PyBufferedObject.b_pos]
    sub rcx, rax
    jle .bru_ra_clear
    cmp rcx, [rbp - BRU_CAP]
    jle .bru_ra_drain
    mov rdi, [rbp - BRU_OUT]
    mov rsi, rcx
    mov [rbp - BRU_CAP], rcx
    push rcx
    sub rsp, 8
    call ap_realloc
    add rsp, 8
    pop rcx
    mov [rbp - BRU_OUT], rax
.bru_ra_drain:
    mov rdi, [rbp - BRU_OUT]
    mov rsi, [rbx + PyBufferedObject.b_buf]
    add rsi, [rbx + PyBufferedObject.b_pos]
    mov rdx, rcx
    mov [rbp - BRU_HAVE], rcx
    call ap_memcpy
.bru_ra_clear:
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1

.bru_ra_loop:
    mov rdx, [rbp - BRU_CAP]
    sub rdx, [rbp - BRU_HAVE]
    cmp rdx, 4096
    jge .bru_ra_read
    mov rsi, [rbp - BRU_CAP]
    add rsi, rsi
    mov [rbp - BRU_CAP], rsi
    mov rdi, [rbp - BRU_OUT]
    call ap_realloc
    mov [rbp - BRU_OUT], rax
    mov rdx, [rbp - BRU_CAP]
    sub rdx, [rbp - BRU_HAVE]
.bru_ra_read:
    ; Cap single read chunk at 1 MiB
    mov ecx, 1048576
    cmp rdx, rcx
    cmovg rdx, rcx
    mov rdi, rbx
    mov rsi, [rbp - BRU_OUT]
    add rsi, [rbp - BRU_HAVE]
    call buf_raw_read_into      ; err: -1 / -2 checked below
    cmp rax, -2
    je .bru_m_eagain
    test rax, rax
    js .bru_m_fail
    jz .bru_m_finish
    add [rbp - BRU_HAVE], rax
    jmp .bru_ra_loop

.bru_empty:
    xor edi, edi
    call bytes_new
    pop r12
    pop rbx
    leave
    ret
.bru_ret_none:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.bru_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_read]
    call set_exception
.bru_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_read_unlocked

;; ============================================================================
;; buf_read1_unlocked(rdi = self, rsi = size) -> rax = owned bytes or None, or 0
;; Fails: 0
;; Makes at most ONE raw read.  Caller MUST hold buf_lock_enter(self).
;; ============================================================================
DEF_FUNC buf_read1_unlocked, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    call buf_check_detached
    ERR_NULL .br1_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .br1_fail
    test eax, eax
    jnz .br1_closed

    cmp qword [rbx + PyBufferedObject.b_write_pos], 0
    jl .br1_no_flush
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .br1_fail
.br1_no_flush:

    test r12, r12
    jns .br1_have_size
    mov r12, [rbx + PyBufferedObject.b_size]
.br1_have_size:
    test r12, r12
    jz .br1_empty

    ; If buffered bytes exist, return from buffer without touching raw!
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .br1_refill
    mov rax, [rbx + PyBufferedObject.b_pos]
    sub rcx, rax
    jle .br1_refill
    cmp r12, rcx
    cmovg r12, rcx
    mov rdi, [rbx + PyBufferedObject.b_buf]
    add rdi, rax
    add rax, r12
    mov [rbx + PyBufferedObject.b_pos], rax
    mov rsi, r12
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret

.br1_refill:
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1
    ; If size >= b_size, read directly into a fresh bytes object (capped at 1 MiB)
    cmp r12, [rbx + PyBufferedObject.b_size]
    jl .br1_via_buf
    mov ecx, 1048576
    cmp r12, rcx
    cmovg r12, rcx
    mov rdi, r12
    call ap_malloc
    mov r8, rax
    push r8
    sub rsp, 8
    mov rdi, rbx
    mov rsi, r8
    mov rdx, r12
    call buf_raw_read_into      ; err: -1 / -2 checked below
    add rsp, 8
    pop r8
    cmp rax, -2
    je .br1_free_none
    test rax, rax
    js .br1_free_fail
    push r8
    sub rsp, 8
    mov rdi, r8
    mov rsi, rax
    call bytes_from_data
    mov r12, rax
    add rsp, 8
    pop rdi
    call ap_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.br1_free_none:
    mov rdi, r8
    call ap_free
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.br1_free_fail:
    mov rdi, r8
    call ap_free
    jmp .br1_fail

.br1_via_buf:
    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_buf]
    mov rdx, [rbx + PyBufferedObject.b_size]
    call buf_raw_read_into      ; err: -1 / -2 checked below
    cmp rax, -2
    je .br1_ret_none
    test rax, rax
    js .br1_fail
    jz .br1_empty
    cmp r12, rax
    cmovg r12, rax
    mov [rbx + PyBufferedObject.b_pos], r12
    mov [rbx + PyBufferedObject.b_read_end], rax
    mov rdi, [rbx + PyBufferedObject.b_buf]
    mov rsi, r12
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret
.br1_ret_none:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.br1_empty:
    xor edi, edi
    call bytes_new
    pop r12
    pop rbx
    leave
    ret
.br1_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_read]
    call set_exception
.br1_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_read1_unlocked

;; ============================================================================
;; buf_peek_unlocked(rdi = self, rsi = size) -> rax = owned bytes or 0
;; Fails: 0
;; Caller MUST hold buf_lock_enter(self).
;; ============================================================================
DEF_FUNC buf_peek_unlocked, 16  ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    call buf_check_detached
    ERR_NULL .bpk_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bpk_fail
    test eax, eax
    jnz .bpk_closed

    cmp qword [rbx + PyBufferedObject.b_write_pos], 0
    jl .bpk_no_flush
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .bpk_fail
.bpk_no_flush:

    ; want = clamp(size, 0, b_size)
    test r12, r12
    jns .bpk_clamp_hi
    xor r12d, r12d
.bpk_clamp_hi:
    cmp r12, [rbx + PyBufferedObject.b_size]
    cmovg r12, [rbx + PyBufferedObject.b_size]

    ; Compute have = readahead
    xor ecx, ecx
    mov rdx, [rbx + PyBufferedObject.b_read_end]
    test rdx, rdx
    js .bpk_have_set
    mov rax, [rbx + PyBufferedObject.b_pos]
    mov rcx, rdx
    sub rcx, rax
    jns .bpk_have_set
    xor ecx, ecx
.bpk_have_set:
    test rcx, rcx
    jle .bpk_refill
    cmp rcx, r12
    jge .bpk_return_buf

.bpk_refill:
    ; Compact existing readahead to offset 0, then read up to b_size - have
    test rcx, rcx
    jz .bpk_compacted
    mov rax, [rbx + PyBufferedObject.b_pos]
    test rax, rax
    jz .bpk_compacted
    mov rdi, [rbx + PyBufferedObject.b_buf]
    lea rsi, [rdi + rax]
    mov rdx, rcx
    push rcx
    sub rsp, 8
    call ap_memmove
    add rsp, 8
    pop rcx
.bpk_compacted:
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov [rbx + PyBufferedObject.b_read_end], rcx
    mov rdx, [rbx + PyBufferedObject.b_size]
    sub rdx, rcx
    jle .bpk_return_buf
    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_buf]
    add rsi, rcx
    push rcx
    sub rsp, 8
    call buf_raw_read_into      ; err: -1 / -2 checked below
    add rsp, 8
    pop rcx
    cmp rax, -2
    je .bpk_return_buf          ; EAGAIN: return whatever is buffered
    test rax, rax
    js .bpk_fail
    add rcx, rax
    mov [rbx + PyBufferedObject.b_read_end], rcx

.bpk_return_buf:
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .bpk_empty
    mov rax, [rbx + PyBufferedObject.b_pos]
    sub rcx, rax
    jle .bpk_empty
    mov rdi, [rbx + PyBufferedObject.b_buf]
    add rdi, rax
    mov rsi, rcx
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret
.bpk_empty:
    xor edi, edi
    call bytes_new
    pop r12
    pop rbx
    leave
    ret
.bpk_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_peek]
    call set_exception
.bpk_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_peek_unlocked

;; ============================================================================
;; buf_scan_lf(rdi = buf, rsi = start, rdx = end) -> rax = idx of '\n' or -1
;; SSE2 pcmpeqb + pmovmskb + tzcnt for >= 16 bytes, scalar tail.
;; ============================================================================
DEF_FUNC_BARE_LOCAL buf_scan_lf
    mov r8, rsi
    lea r9, [r8 + 16]
    cmp r9, rdx
    ja .bsl_scalar
    mov eax, 0x0a0a0a0a
    movd xmm1, eax
    pshufd xmm1, xmm1, 0
.bsl_vec:
    movdqu xmm0, [rdi + r8]
    pcmpeqb xmm0, xmm1
    pmovmskb eax, xmm0
    test eax, eax
    jnz .bsl_hit_vec
    add r8, 16
    lea r9, [r8 + 16]
    cmp r9, rdx
    jbe .bsl_vec
.bsl_scalar:
    cmp r8, rdx
    jge .bsl_none
    cmp byte [rdi + r8], 10
    je .bsl_hit
    inc r8
    jmp .bsl_scalar
.bsl_hit_vec:
    tzcnt eax, eax
    add rax, r8
    ret
.bsl_hit:
    mov rax, r8
    ret
.bsl_none:
    mov rax, -1
    ret
END_FUNC buf_scan_lf

;; ============================================================================
;; buf_readline_unlocked(rdi = self, rsi = limit) -> rax = owned bytes or 0
;; Fails: 0
;; limit < 0 means unlimited.  Caller MUST hold buf_lock_enter(self).
;; ============================================================================
BRL_SELF  equ 8
BRL_LIMIT equ 16
BRL_OUT   equ 24
BRL_CAP   equ 32
BRL_HAVE  equ 40
BRL_FRAME equ 48                ; + 2 pushes = 64, 16-aligned
DEF_FUNC buf_readline_unlocked, BRL_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - BRL_SELF], rdi
    mov [rbp - BRL_LIMIT], rsi

    call buf_check_detached
    ERR_NULL .brl_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .brl_fail
    test eax, eax
    jnz .brl_closed

    cmp qword [rbx + PyBufferedObject.b_write_pos], 0
    jl .brl_no_flush
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .brl_fail
.brl_no_flush:

    mov r12, [rbp - BRL_LIMIT]
    test r12, r12
    jz .brl_empty

    ; Fast path: search existing readahead for '\n' (or limit)
    mov rdx, [rbx + PyBufferedObject.b_read_end]
    test rdx, rdx
    js .brl_slow
    mov rsi, [rbx + PyBufferedObject.b_pos]
    cmp rsi, rdx
    jge .brl_slow
    ; Clamp end by limit if limit > 0
    test r12, r12
    js .brl_fast_scan
    lea rax, [rsi + r12]
    cmp rax, rdx
    jge .brl_fast_scan
    ; Limit fits inside current buffer -> search [rsi, rsi+r12), return either way!
    mov rdi, [rbx + PyBufferedObject.b_buf]
    mov rdx, rax
    call buf_scan_lf
    cmp rax, -1
    je .brl_fast_lim
    lea r12, [rax + 1]
    sub r12, [rbx + PyBufferedObject.b_pos]
.brl_fast_lim:
    mov rsi, [rbx + PyBufferedObject.b_pos]
    mov rdi, [rbx + PyBufferedObject.b_buf]
    add rdi, rsi
    add rsi, r12
    mov [rbx + PyBufferedObject.b_pos], rsi
    mov rsi, r12
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret

.brl_fast_scan:
    mov rdi, [rbx + PyBufferedObject.b_buf]
    call buf_scan_lf
    cmp rax, -1
    je .brl_slow
    mov rsi, [rbx + PyBufferedObject.b_pos]
    lea rcx, [rax + 1]
    mov [rbx + PyBufferedObject.b_pos], rcx
    sub rcx, rsi
    mov rdi, [rbx + PyBufferedObject.b_buf]
    add rdi, rsi
    mov rsi, rcx
    call bytes_from_data
    pop r12
    pop rbx
    leave
    ret

.brl_slow:
    mov qword [rbp - BRL_OUT], 0
    mov qword [rbp - BRL_CAP], 0
    mov qword [rbp - BRL_HAVE], 0

.brl_loop:
    ; Ensure readahead has bytes
    mov rdx, [rbx + PyBufferedObject.b_read_end]
    test rdx, rdx
    js .brl_refill
    mov rsi, [rbx + PyBufferedObject.b_pos]
    cmp rsi, rdx
    jl .brl_scan_chunk

.brl_refill:
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1
    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_buf]
    mov rdx, [rbx + PyBufferedObject.b_size]
    call buf_raw_read_into      ; err: -1 / -2 checked below
    cmp rax, -2
    je .brl_finish
    test rax, rax
    js .brl_fail_free
    jz .brl_finish
    mov [rbx + PyBufferedObject.b_read_end], rax
    xor esi, esi
    mov rdx, rax

.brl_scan_chunk:
    ; [rsi, rdx) in b_buf
    mov r12, [rbp - BRL_LIMIT]
    test r12, r12
    js .brl_chunk_scan_lf
    mov rax, r12
    sub rax, [rbp - BRL_HAVE]   ; remaining allowed
    jle .brl_finish
    lea rcx, [rsi + rax]
    cmp rcx, rdx
    cmovl rdx, rcx
.brl_chunk_scan_lf:
    mov rdi, [rbx + PyBufferedObject.b_buf]
    push rdx
    sub rsp, 8
    call buf_scan_lf
    add rsp, 8
    pop rdx
    xor r12d, r12d              ; r12 = found_lf flag
    cmp rax, -1
    je .brl_take_chunk
    lea rdx, [rax + 1]
    mov r12d, 1
.brl_take_chunk:
    mov rsi, [rbx + PyBufferedObject.b_pos]
    mov rcx, rdx
    sub rcx, rsi                ; rcx = take len
    ; If nothing accumulated yet and we hit LF (or limit), slice directly!
    cmp qword [rbp - BRL_HAVE], 0
    jne .brl_append
    test r12d, r12d
    jnz .brl_direct_slice
    mov rax, [rbp - BRL_LIMIT]
    test rax, rax
    js .brl_append
    cmp rcx, rax
    jl .brl_append
.brl_direct_slice:
    mov [rbx + PyBufferedObject.b_pos], rdx
    mov rdi, [rbx + PyBufferedObject.b_buf]
    add rdi, rsi
    mov rsi, rcx
    call bytes_from_data
    jmp .brl_ret_free_out

.brl_append:
    mov [rbx + PyBufferedObject.b_pos], rdx
    ; Ensure BRL_OUT has room for BRL_HAVE + rcx
    mov rax, [rbp - BRL_HAVE]
    add rax, rcx
    cmp rax, [rbp - BRL_CAP]
    jle .brl_copy_in
    mov r8, [rbp - BRL_CAP]
    test r8, r8
    jnz .brl_grow
    mov r8d, 256
.brl_grow:
    add r8, r8
    cmp r8, rax
    jl .brl_grow
    mov [rbp - BRL_CAP], r8
    push rcx
    push rsi
    mov rdi, [rbp - BRL_OUT]
    mov rsi, r8
    call ap_realloc
    pop rsi
    pop rcx
    mov [rbp - BRL_OUT], rax
.brl_copy_in:
    mov rdi, [rbp - BRL_OUT]
    add rdi, [rbp - BRL_HAVE]
    add [rbp - BRL_HAVE], rcx
    mov rax, [rbx + PyBufferedObject.b_buf]
    lea rsi, [rax + rsi]
    mov rdx, rcx
    call ap_memcpy
    test r12d, r12d
    jnz .brl_finish
    mov rax, [rbp - BRL_LIMIT]
    test rax, rax
    js .brl_loop
    cmp [rbp - BRL_HAVE], rax
    jl .brl_loop

.brl_finish:
    mov rsi, [rbp - BRL_HAVE]
    test rsi, rsi
    jz .brl_empty_free
    mov rdi, [rbp - BRL_OUT]
    call bytes_from_data
.brl_ret_free_out:
    mov r12, rax
    mov rdi, [rbp - BRL_OUT]
    test rdi, rdi
    jz .brl_done
    call ap_free
.brl_done:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.brl_empty_free:
    mov rdi, [rbp - BRL_OUT]
    test rdi, rdi
    jz .brl_empty
    call ap_free
.brl_empty:
    xor edi, edi
    call bytes_new
    pop r12
    pop rbx
    leave
    ret
.brl_fail_free:
    mov rdi, [rbp - BRL_OUT]
    test rdi, rdi
    jz .brl_fail
    call ap_free
    jmp .brl_fail
.brl_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_read]
    call set_exception
.brl_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_readline_unlocked

;; ============================================================================
;; buf_write_unlocked(rdi = self, rsi = data_ptr, rdx = data_len)
;;   -> rax = bytes written (>= 0), or -1 on exception
;; Fails: -1
;; Caller MUST hold buf_lock_enter(self).
;; ============================================================================
BWU_SELF  equ 8
BWU_DATA  equ 16
BWU_LEN   equ 24
BWU_SENT  equ 32
BWU_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC buf_write_unlocked, BWU_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BWU_SELF], rdi
    mov [rbp - BWU_DATA], rsi
    mov [rbp - BWU_LEN], rdx

    call buf_check_detached
    ERR_NULL .bwu_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bwu_fail
    test eax, eax
    jnz .bwu_closed

    ; If BufferedRandom has unread readahead, discard + rewind raw first
    cmp qword [rbx + PyBufferedObject.b_read_end], 0
    jl .bwu_no_discard
    mov rdi, rbx
    call buf_discard_read_unlocked
    ERR_M1 .bwu_fail
.bwu_no_discard:

    mov rdx, [rbp - BWU_LEN]
    test rdx, rdx
    jz .bwu_ret_zero

    ; --- Fast path: fits in b_buf without flushing! ---
    mov rcx, [rbx + PyBufferedObject.b_write_pos]
    test rcx, rcx
    jns .bwu_have_wbuf
    mov qword [rbx + PyBufferedObject.b_write_pos], 0
    mov qword [rbx + PyBufferedObject.b_write_end], 0
.bwu_have_wbuf:
    mov rax, [rbx + PyBufferedObject.b_write_end]
    lea r8, [rax + rdx]
    cmp r8, [rbx + PyBufferedObject.b_size]
    jg .bwu_overflow

    mov rdi, [rbx + PyBufferedObject.b_buf]
    add rdi, rax
    mov rsi, [rbp - BWU_DATA]
    mov [rbx + PyBufferedObject.b_write_end], r8
    call ap_memcpy
    mov rax, [rbp - BWU_LEN]
    pop rbx
    leave
    ret

.bwu_overflow:
    ; Flush existing buffered bytes first
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .bwu_fail

    ; If incoming data fits inside b_buf now (<= b_size), buffer it!
    mov rdx, [rbp - BWU_LEN]
    cmp rdx, [rbx + PyBufferedObject.b_size]
    jg .bwu_direct_write

    mov rdi, [rbx + PyBufferedObject.b_buf]
    mov rsi, [rbp - BWU_DATA]
    mov qword [rbx + PyBufferedObject.b_write_pos], 0
    mov [rbx + PyBufferedObject.b_write_end], rdx
    call ap_memcpy
    mov rax, [rbp - BWU_LEN]
    pop rbx
    leave
    ret

.bwu_direct_write:
    ; Larger than b_size: write directly to raw in a loop
    mov qword [rbp - BWU_SENT], 0
.bwu_dw_loop:
    mov rax, [rbp - BWU_SENT]
    mov rdx, [rbp - BWU_LEN]
    sub rdx, rax
    jle .bwu_dw_done
    mov rdi, rbx
    mov rsi, [rbp - BWU_DATA]
    add rsi, rax
    call buf_raw_write          ; err: -1 / -2 checked below
    cmp rax, -2
    je .bwu_dw_eagain
    test rax, rax
    js .bwu_fail
    add [rbp - BWU_SENT], rax
    mov rcx, [rbp - BWU_SENT]
    cmp rcx, [rbp - BWU_LEN]
    jge .bwu_dw_done
    test qword [rel eval_breaker], EB_SIGNAL
    jz .bwu_dw_loop
    call signal_run_pending
    test eax, eax
    jnz .bwu_fail
    jmp .bwu_dw_loop
.bwu_dw_done:
    mov rax, [rbp - BWU_LEN]
    pop rbx
    leave
    ret
.bwu_dw_eagain:
    ; Buffer up to b_size of the remaining bytes before raising BlockingIOError
    mov rax, [rbp - BWU_SENT]
    mov rdx, [rbp - BWU_LEN]
    sub rdx, rax
    mov rcx, [rbx + PyBufferedObject.b_size]
    cmp rdx, rcx
    cmovg rdx, rcx
    test rdx, rdx
    jz .bwu_dw_raise
    mov rdi, [rbx + PyBufferedObject.b_buf]
    mov rsi, [rbp - BWU_DATA]
    add rsi, rax
    mov qword [rbx + PyBufferedObject.b_write_pos], 0
    mov [rbx + PyBufferedObject.b_write_end], rdx
    add [rbp - BWU_SENT], rdx
    call ap_memcpy
.bwu_dw_raise:
    mov rdi, [rbp - BWU_SENT]
    call buf_raise_blocking_io  ; err: returns -1
    jmp .bwu_fail

.bwu_ret_zero:
    xor eax, eax
    pop rbx
    leave
    ret
.bwu_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_write]
    call set_exception
.bwu_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_write_unlocked

;; ============================================================================
;; buf_read1_into_buf(rdi = PyBufferedObject*, rsi = dst, rdx = max_len)
;;   -> rax = bytes read (>= 0), -1 error, -2 EAGAIN/None
;; Fails: -1
;; Native TextIOWrapper bridge: reads up to max_len bytes with at most one raw
;; read, directly into dst without allocating a temporary PyBytesObject.
;; ============================================================================
BRIB_DST  equ 8
BRIB_MAX  equ 16
BRIB_FRAME equ 16               ; + 2 pushes = 32, 16-aligned
DEF_FUNC buf_read1_into_buf, BRIB_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - BRIB_DST], rsi
    mov [rbp - BRIB_MAX], rdx

    call buf_check_init
    ERR_M1 .brib_fail
    test dword [rbx + PyBufferedObject.b_flags], BUF_READABLE
    jz .brib_not_readable
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .brib_fail

    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .brib_unlock_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .brib_unlock_fail
    test eax, eax
    jnz .brib_unlock_closed

    cmp qword [rbx + PyBufferedObject.b_write_pos], 0
    jl .brib_no_flush
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .brib_unlock_fail
.brib_no_flush:

    mov r12, [rbp - BRIB_MAX]
    test r12, r12
    jle .brib_ret_zero

    ; Satisfy from readahead if non-empty
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .brib_refill
    mov rax, [rbx + PyBufferedObject.b_pos]
    sub rcx, rax
    jle .brib_refill
    cmp r12, rcx
    cmovg r12, rcx
    mov rdi, [rbp - BRIB_DST]
    mov rsi, [rbx + PyBufferedObject.b_buf]
    add rsi, rax
    add rax, r12
    mov [rbx + PyBufferedObject.b_pos], rax
    mov rdx, r12
    call ap_memcpy
    mov rdi, rbx
    call buf_lock_leave
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.brib_refill:
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1
    ; If max_len >= b_size, read directly into dst!
    cmp r12, [rbx + PyBufferedObject.b_size]
    jl .brib_via_buf
    mov rdi, rbx
    mov rsi, [rbp - BRIB_DST]
    mov rdx, r12
    call buf_raw_read_into      ; err: -1 / -2 propagated after unlock
    mov rdi, rbx
    call buf_lock_leave
    pop r12
    pop rbx
    leave
    ret

.brib_via_buf:
    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_buf]
    mov rdx, [rbx + PyBufferedObject.b_size]
    call buf_raw_read_into      ; err: -1 / -2 checked below
    test rax, rax
    jle .brib_unlock_ret        ; 0 (EOF), -1 (err), -2 (EAGAIN)
    cmp r12, rax
    cmovg r12, rax
    mov [rbx + PyBufferedObject.b_pos], r12
    mov [rbx + PyBufferedObject.b_read_end], rax
    mov rdi, [rbp - BRIB_DST]
    mov rsi, [rbx + PyBufferedObject.b_buf]
    mov rdx, r12
    call ap_memcpy
    mov rax, r12
.brib_unlock_ret:
    mov rdi, rbx
    call buf_lock_leave
    pop r12
    pop rbx
    leave
    ret
.brib_ret_zero:
    xor eax, eax
    jmp .brib_unlock_ret
.brib_not_readable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel buf_msg_not_readable]
    call set_exception
    jmp .brib_fail
.brib_unlock_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_read]
    call set_exception
.brib_unlock_fail:
    mov rdi, rbx
    call buf_lock_leave
.brib_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_read1_into_buf

;; ============================================================================
;; buf_write_raw_bytes(rdi = PyBufferedObject*, rsi = src, rdx = len)
;;   -> rax = bytes written (>= 0) or -1 err
;; Fails: -1
;; Native TextIOWrapper bridge: writes raw bytes directly to buffered stream.
;; ============================================================================
BWRB_SRC  equ 8
BWRB_LEN  equ 16
BWRB_FRAME equ 16               ; + 1 push = 24? Use 24!
BWRB_FRAME_A equ 24             ; + 1 push = 32, 16-aligned
DEF_FUNC buf_write_raw_bytes, BWRB_FRAME_A
    push rbx
    mov rbx, rdi
    mov [rbp - BWRB_SRC], rsi
    mov [rbp - BWRB_LEN], rdx
    call buf_check_init
    ERR_M1 .bwrb_fail
    test dword [rbx + PyBufferedObject.b_flags], BUF_WRITABLE
    jz .bwrb_not_writable
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .bwrb_fail
    mov rdi, rbx
    mov rsi, [rbp - BWRB_SRC]
    mov rdx, [rbp - BWRB_LEN]
    call buf_write_unlocked     ; err: -1 propagated after unlock
    mov rdi, rbx
    call buf_lock_leave
    pop rbx
    leave
    ret
.bwrb_not_writable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel buf_msg_not_writable]
    call set_exception
.bwrb_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_write_raw_bytes

;; ============================================================================
;; buf_flush_native(rdi = PyBufferedObject*) -> rax = 0 ok, -1 err
;; Fails: -1
;; Native TextIOWrapper bridge: flushes buffered stream directly.
;; ============================================================================
DEF_FUNC buf_flush_native, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call buf_check_detached
    ERR_NULL .bfn_fail
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .bfn_fail
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .bfn_unlock_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bfn_unlock_fail
    test eax, eax
    jnz .bfn_unlock_closed
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .bfn_unlock_fail
    mov rdi, rbx
    call buf_raw_flush
    ERR_M1 .bfn_unlock_fail
    mov rdi, rbx
    call buf_lock_leave
    xor eax, eax
    pop rbx
    leave
    ret
.bfn_unlock_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel buf_msg_closed_flush]
    call set_exception
.bfn_unlock_fail:
    mov rdi, rbx
    call buf_lock_leave
.bfn_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC buf_flush_native
