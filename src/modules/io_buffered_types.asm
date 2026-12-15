; io_buffered_types.asm - _io.BufferedReader, BufferedWriter, BufferedRandom
;
; Type construction, Python method wrappers, properties, GC/dealloc hooks, and
; type tables for the three buffered stream classes backed by io_buffered.asm.

%include "macros.inc"
%include "object.inc"
%include "io.inc"

; --- from io.asm / io_bytesio.asm ---
extern dict_set
extern dict_set_str
extern io_bases1
extern io_add_method
extern io_add_property
extern io_unsupported_type
extern io_fileio_type
extern fileio_writable_buffer
extern im_modattr
extern im_n_module
extern im_n_init
extern im_n_read
extern im_n_readinto
extern im_n_write
extern im_n_seek
extern im_n_tell
extern im_n_truncate
extern im_n_close
extern im_n_flush
extern im_n_readable
extern im_n_writable
extern im_n_seekable
extern im_a_closed

; --- from io_buffered.asm ---
extern buf_lock_enter
extern buf_lock_leave
extern buf_check_init
extern buf_check_detached
extern buf_raw_is_closed
extern buf_raw_read_into
extern buf_raw_seek
extern buf_raw_tell
extern buf_raw_flush
extern buf_flush_unlocked
extern buf_discard_read_unlocked
extern buf_read_unlocked
extern buf_read1_unlocked
extern buf_peek_unlocked
extern buf_readline_unlocked
extern buf_write_unlocked
extern buf_check_raw_fast
extern buf_call_method_0
extern buf_call_method_1

; --- runtime / objects ---
extern ap_malloc
extern ap_free
extern ap_memcpy
extern add_new_staticmethod
extern dict_new
extern instance_new
extern obj_decref
extern obj_is_true
extern obj_as_index
extern obj_as_index_msg
extern obj_call_n
extern obj_repr
extern obj_getattr_raw
extern obj_getattr_opt
extern dunder_call_1
extern str_from_cstr_heap
extern str_concat
extern str_type
extern bytes_type
extern bool_true
extern bool_false
extern exc_ValueError_type
extern exc_TypeError_type
extern exc_MemoryError_type
extern exc_StopIteration_type
extern set_exception
extern set_no_attribute
extern exc_fetch
extern exc_restore
extern exc_set_context
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern gc_visit_inst_dict
extern math_bind_kw_named
extern rt_fork_gen
extern PyObject_GetBuffer
extern PyBuffer_Release

global io_make_buffered_types
global io_bufferedreader_type
global io_bufferedwriter_type
global io_bufferedrandom_type

IO_DEFAULT_BUF equ 8192

;; bt_get_finalizing(rdi = PyBufferedObject*) -> rax = bool
DEF_FUNC_LOCAL bt_get_finalizing
    lea rax, [rel bool_true]
    test dword [rdi + PyBufferedObject.b_flags], BUF_FINALIZING
    jnz .ret_bool
    lea rax, [rel bool_false]
.ret_bool:
    INCREF rax
    leave
    ret
END_FUNC bt_get_finalizing

;; bt_set_finalizing(rdi = PyBufferedObject*, rsi = val or 0) -> rax = 0 or -1
;; Fails: -1
DEF_FUNC_LOCAL bt_set_finalizing
    test rsi, rsi
    jz .no_del
    CMP_SYM rsi, bool_true
    je .set_true
    CMP_SYM rsi, bool_false
    je .set_false
    SET_EXC exc_TypeError_type, "attribute value type must be bool"
    mov rax, -1
    leave
    ret
.set_true:
    or dword [rdi + PyBufferedObject.b_flags], BUF_FINALIZING
    xor eax, eax
    leave
    ret
.set_false:
    and dword [rdi + PyBufferedObject.b_flags], ~BUF_FINALIZING
    xor eax, eax
    leave
    ret
.no_del:
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "cannot delete attribute"
    mov rax, -1
    leave
    ret
END_FUNC bt_set_finalizing

section .rodata

im_n_BufferedReader:    db "BufferedReader", 0
im_n_BufferedWriter:    db "BufferedWriter", 0
im_n_BufferedRandom:    db "BufferedRandom", 0
bt_n_read1:             db "read1", 0
bt_n_readinto1:         db "readinto1", 0
bt_n_peek:              db "peek", 0
bt_n_readline:          db "readline", 0
bt_n_detach:            db "detach", 0
bt_n_fileno:            db "fileno", 0
bt_n_isatty:            db "isatty", 0
bt_n_dealloc_warn:      db "_dealloc_warn", 0
bt_n_flush_and_close:   db "flush_and_close", 0
bt_n_repr:              db "__repr__", 0
bt_n_getstate:          db "__getstate__", 0
bt_a_doc:               db "__doc__", 0
bt_msg_size_or_none:    db "argument should be integer or None, not '", 1, "'", 0
bt_doc_br:              db "BufferedReader(raw, buffer_size=DEFAULT_BUFFER_SIZE)", 10, "--", 10, 10, "Create a new buffered reader using the given readable raw IO object.", 0
bt_doc_bw:              db "BufferedWriter(raw, buffer_size=DEFAULT_BUFFER_SIZE)", 10, "--", 10, 10, "A buffer for a writeable sequential RawIO object.", 0
bt_doc_brnd:            db "BufferedRandom(raw, buffer_size=DEFAULT_BUFFER_SIZE)", 10, "--", 10, 10, "A buffered interface to random access streams.", 0
bt_n_iter:              db "__iter__", 0
bt_n_next:              db "__next__", 0
bt_a_raw:               db "raw", 0
bt_a_name:              db "name", 0
bt_a_mode:              db "mode", 0
bt_a_finalizing:        db "_finalizing", 0

bt_kw_raw:              db "raw", 0
bt_kw_bufsize:          db "buffer_size", 0
bt_kw_fn:               db "Buffered", 0
align 8
bt_init_kwnames:
    dq bt_kw_raw
    dq bt_kw_bufsize
    dq 0

bt_msg_not_readable:    db "File or stream is not readable.", 0
bt_msg_not_writable:    db "File or stream is not writable.", 0
bt_msg_not_seekable:    db "File or stream is not seekable.", 0
bt_msg_bad_bufsize:     db "invalid buffer size", 0
bt_msg_bad_whence:      db "invalid whence value", 0
bt_msg_bad_read_n:      db "invalid number of bytes to read", 0
bt_msg_closed_seek:     db "seek of closed file", 0
bt_msg_closed_flush:    db "flush of closed file", 0
bt_msg_closed_ri:       db "readinto of closed file", 0
bt_msg_closed_op:       db "I/O operation on closed file.", 0
bt_msg_no_pickle:       db "cannot pickle buffered stream object", 0
bt_msg_str_to_bin:      db "a bytes-like object is required, not 'str'", 0
bt_msg_repr_lt:         db "<", 0
bt_msg_repr_dot:        db ".", 0
bt_msg_repr_name:       db " name=", 0
bt_msg_repr_gt:         db ">", 0
bt_a_mod:               db "__module__", 0
bt_a_qual:              db "__qualname__", 0

section .data
align 8
io_bufferedreader_type: dq 0
io_bufferedwriter_type: dq 0
io_bufferedrandom_type: dq 0
buffered_base_dealloc:  dq 0

section .text

;; ============================================================================
;; bt_parse_size_or_none(rdi = val) -> rax = size (None -> -1), or -2 on error
;; Fails: -2
;; ============================================================================
DEF_FUNC_LOCAL bt_parse_size_or_none, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    IS_NONE rbx
    je .bps_none
    V_IS_INT rbx, rax
    jae .bps_imm
    mov rdi, rbx
    lea rsi, [rel bt_msg_size_or_none]
    call obj_as_index_msg
    ERR_M1 .bps_err
    pop rbx
    leave
    ret
.bps_imm:
    mov rax, rbx
    V_TO_I64 rax
    pop rbx
    leave
    ret
.bps_none:
    mov rax, -1
    pop rbx
    leave
    ret
.bps_err:
    mov rax, -2
    pop rbx
    leave
    ret
END_FUNC bt_parse_size_or_none

;; ============================================================================
;; bt_new_common(rdi = args, rsi = nargs, rdx = expected base type) -> obj or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL bt_new_common, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov r12, rdx
    test rsi, rsi
    jz .bnc_argerr
    mov rbx, [rdi + ARG0]
    V_TEST_PTR rbx, rax
    ja .bnc_badtype
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel type_type]
    call type_is_subtype
    test eax, eax
    jz .bnc_badtype
    mov rdi, rbx
    mov rsi, r12
    call type_is_subtype
    test eax, eax
    jz .bnc_badtype
    mov rdi, rbx
    call instance_new
    ERR_NULL .bnc_fail
    mov qword [rax + PyBufferedObject.b_read_end], -1
    mov qword [rax + PyBufferedObject.b_write_pos], -1
    mov rcx, [rel rt_fork_gen]
    mov [rax + PyBufferedObject.b_fork_gen], rcx
    pop r12
    pop rbx
    leave
    ret
.bnc_badtype:
    SET_EXC exc_TypeError_type, "Buffered.__new__(X): X is not a subtype"
    jmp .bnc_fail
.bnc_argerr:
    SET_EXC exc_TypeError_type, "__new__(): not enough arguments"
.bnc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC bt_new_common

;; ============================================================================
;; br_new_fn(rdi = args, rsi = nargs) -> rax = BufferedReader or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL br_new_fn, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rdx, [rel io_bufferedreader_type]
    call bt_new_common
    ERR_NULL .fail
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC br_new_fn

;; ============================================================================
;; bw_new_fn(rdi = args, rsi = nargs) -> rax = BufferedWriter or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL bw_new_fn, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rdx, [rel io_bufferedwriter_type]
    call bt_new_common
    ERR_NULL .fail
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC bw_new_fn

;; ============================================================================
;; brnd_new_fn(rdi = args, rsi = nargs) -> rax = BufferedRandom or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL brnd_new_fn, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rdx, [rel io_bufferedrandom_type]
    call bt_new_common
    ERR_NULL .fail
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC brnd_new_fn

;; ============================================================================
;; bt_check_raw_cap(rdi = raw, rsi = method name cstr, rdx = err msg cstr)
;;   -> rax = 0 ok, -1 with UnsupportedOperation or raw exception
;; Fails: -1
;; ============================================================================
BCRC_MSG  equ 8
BCRC_FRAME equ 8                ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL bt_check_raw_cap, BCRC_FRAME
    push rbx
    mov [rbp - BCRC_MSG], rdx
    call buf_call_method_0
    ERR_NULL .bcrc_fail
    mov rbx, rax
    mov rdi, rbx
    call obj_is_true            ; err: -1 checked below after decref
    mov rdx, rax
    push rdx
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdx
    cmp rdx, -1
    je .bcrc_fail
    test rdx, rdx
    jz .bcrc_unsup
    xor eax, eax
    pop rbx
    leave
    ret
.bcrc_unsup:
    mov rdi, [rel io_unsupported_type]
    mov rsi, [rbp - BCRC_MSG]
    call set_exception
.bcrc_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC bt_check_raw_cap

;; ============================================================================
;; bt_init_common(rdi = args, rsi = nargs, edx = mode_flags) -> None or 0
;; Fails: 0
;; mode_flags: BUF_READABLE | BUF_WRITABLE (if both set, also checks seekable)
;; ============================================================================
BIC_SELF   equ 8
BIC_RAW    equ 16
BIC_BSIZE  equ 24
BIC_FLAGS  equ 32
BIC_KW_SZ  equ 48
BIC_KW_RAW equ 56
BIC_FRAME  equ 64               ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL bt_init_common, BIC_FRAME
    push rbx
    push r12
    mov [rbp - BIC_FLAGS], rdx
    test rsi, rsi
    jz .bic_argerr
    mov rbx, [rdi + ARG0]
    mov [rbp - BIC_SELF], rbx

    ; Parse (raw, buffer_size=DEFAULT_BUFFER_SIZE)
    mov qword [rbp - BIC_RAW], 0
    mov qword [rbp - BIC_BSIZE], 0
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .bic_with_kw

    cmp rsi, 2
    jl .bic_missing_raw
    cmp rsi, 3
    jg .bic_too_many
    mov rax, [rdi + ARG1]
    mov [rbp - BIC_RAW], rax
    cmp rsi, 3
    jne .bic_have_args
    mov rax, [rdi + ARG2]
    mov [rbp - BIC_BSIZE], rax
    jmp .bic_have_args

.bic_with_kw:
    mov qword [rbp - BIC_KW_RAW], 0
    mov qword [rbp - BIC_KW_SZ], 0
    lea r12, [rdi + ARG1]
    mov rdi, r12
    dec rsi
    lea rdx, [rel bt_init_kwnames]
    lea rcx, [rbp - BIC_KW_RAW]
    lea r8, [rel bt_kw_fn]
    call math_bind_kw_named
    ERR_M1 .bic_fail
    cmp rax, 2
    jg .bic_too_many
    mov rcx, [rbp - BIC_KW_RAW]
    mov [rbp - BIC_RAW], rcx
    mov rcx, [rbp - BIC_KW_SZ]
    mov [rbp - BIC_BSIZE], rcx
    test rax, rax
    jz .bic_check_raw_present
    cmp qword [rbp - BIC_RAW], 0
    jne .bic_dup_raw
    mov rcx, [r12 + ARG0]
    mov [rbp - BIC_RAW], rcx
    cmp rax, 1
    je .bic_have_args
    cmp qword [rbp - BIC_BSIZE], 0
    jne .bic_dup_sz
    mov rcx, [r12 + ARG1]
    mov [rbp - BIC_BSIZE], rcx
.bic_check_raw_present:
    cmp qword [rbp - BIC_RAW], 0
    je .bic_missing_raw

.bic_have_args:
    ; Mark uninitialized while re-initializing
    and dword [rbx + PyBufferedObject.b_flags], ~BUF_OK

    ; Parse buffer_size (default 8192)
    mov rdi, [rbp - BIC_BSIZE]
    test rdi, rdi
    jz .bic_def_bsize
    call obj_as_index
    ERR_M1 .bic_fail
    test rax, rax
    jle .bic_bad_bsize
    mov ecx, 0x7fffffff
    cmp rax, rcx
    jg .bic_oom
    mov r12, rax
    jmp .bic_check_caps
.bic_def_bsize:
    mov r12d, IO_DEFAULT_BUF

.bic_check_caps:
    ; Check raw capabilities (fast path for exact FileIO!)
    mov rdi, [rbp - BIC_RAW]
    V_TEST_PTR rdi, rax
    ja .bic_slow_caps
    mov rax, [rdi + PyObject.ob_type]
    cmp rax, [rel io_fileio_type]
    jne .bic_slow_caps
    ; Check FileIO flags directly if open and no shadowed methods
    mov rax, [rdi + PyFileIOObject.inst_dict]
    test rax, rax
    jnz .bic_check_fio_fast
    jmp .bic_fio_caps_ok_check
.bic_check_fio_fast:
    cmp qword [rax + PyDictObject.ob_size], 1
    jg .bic_slow_caps
.bic_fio_caps_ok_check:
    ; Still use slow_caps if FileIO is closed (so closed error fires cleanly)
    test qword [rdi + PyFileIOObject.fio_flags], FIO_OPEN
    jz .bic_slow_caps
    mov rcx, [rbp - BIC_FLAGS]
    ; BufferedRandom checks seekable first
    cmp ecx, (BUF_READABLE | BUF_WRITABLE)
    je .bic_slow_caps
    test ecx, BUF_READABLE
    jz .bic_fio_chk_w
    test qword [rdi + PyFileIOObject.fio_flags], FIO_READABLE
    jz .bic_not_readable
    jmp .bic_alloc_buf
.bic_fio_chk_w:
    test qword [rdi + PyFileIOObject.fio_flags], FIO_WRITABLE
    jz .bic_not_writable
    jmp .bic_alloc_buf

.bic_slow_caps:
    mov rcx, [rbp - BIC_FLAGS]
    cmp ecx, (BUF_READABLE | BUF_WRITABLE)
    jne .bic_chk_rw
    mov rdi, [rbp - BIC_RAW]
    lea rsi, [rel im_n_seekable]
    lea rdx, [rel bt_msg_not_seekable]
    call bt_check_raw_cap
    ERR_M1 .bic_fail
.bic_chk_rw:
    test qword [rbp - BIC_FLAGS], BUF_READABLE
    jz .bic_chk_w
    mov rdi, [rbp - BIC_RAW]
    lea rsi, [rel im_n_readable]
    lea rdx, [rel bt_msg_not_readable]
    call bt_check_raw_cap
    ERR_M1 .bic_fail
.bic_chk_w:
    test qword [rbp - BIC_FLAGS], BUF_WRITABLE
    jz .bic_alloc_buf
    mov rdi, [rbp - BIC_RAW]
    lea rsi, [rel im_n_writable]
    lea rdx, [rel bt_msg_not_writable]
    call bt_check_raw_cap
    ERR_M1 .bic_fail

.bic_alloc_buf:
    mov rdi, r12
    call ap_malloc
    test rax, rax
    jz .bic_oom
    ; Free any previous buffer and release previous raw
    mov rcx, [rbx + PyBufferedObject.b_buf]
    mov [rbx + PyBufferedObject.b_buf], rax
    mov [rbx + PyBufferedObject.b_size], r12
    test rcx, rcx
    jz .bic_swap_raw
    mov rdi, rcx
    call ap_free
.bic_swap_raw:
    mov rax, [rbp - BIC_RAW]
    INCREF_V rax, rcx
    mov rdi, [rbx + PyBufferedObject.b_raw]
    mov [rbx + PyBufferedObject.b_raw], rax
    test rdi, rdi
    jz .bic_finish
    DECREF_V rdi, rcx
.bic_finish:
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1
    mov qword [rbx + PyBufferedObject.b_write_pos], -1
    mov qword [rbx + PyBufferedObject.b_write_end], 0
    mov qword [rbx + PyBufferedObject.b_owner], 0
    mov dword [rbx + PyBufferedObject.b_lock_word], 0
    mov rax, [rel rt_fork_gen]
    mov [rbx + PyBufferedObject.b_fork_gen], rax
    mov eax, [rbp - BIC_FLAGS]
    or eax, BUF_OK
    mov [rbx + PyBufferedObject.b_flags], eax
    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_raw]
    call buf_check_raw_fast
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.bic_not_readable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel bt_msg_not_readable]
    call set_exception
    jmp .bic_fail
.bic_not_writable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel bt_msg_not_writable]
    call set_exception
    jmp .bic_fail
.bic_bad_bsize:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_bad_bufsize]
    call set_exception
    jmp .bic_fail
.bic_oom:
    SET_EXC exc_MemoryError_type, "out of memory"
    jmp .bic_fail
.bic_dup_raw:
    SET_EXC exc_TypeError_type, "argument given by name ('raw') and position (1)"
    jmp .bic_fail
.bic_dup_sz:
    SET_EXC exc_TypeError_type, "argument given by name ('buffer_size') and position (2)"
    jmp .bic_fail
.bic_missing_raw:
    mov eax, [rbp - BIC_FLAGS]
    cmp eax, (BUF_READABLE | BUF_WRITABLE)
    je .bic_miss_rnd
    test eax, BUF_READABLE
    jnz .bic_miss_rd
    SET_EXC exc_TypeError_type, "BufferedWriter() missing required argument 'raw'"
    jmp .bic_fail
.bic_miss_rd:
    SET_EXC exc_TypeError_type, "BufferedReader() missing required argument 'raw'"
    jmp .bic_fail
.bic_miss_rnd:
    SET_EXC exc_TypeError_type, "BufferedRandom() missing required argument 'raw'"
    jmp .bic_fail
.bic_too_many:
    mov eax, [rbp - BIC_FLAGS]
    cmp eax, (BUF_READABLE | BUF_WRITABLE)
    je .bic_tm_rnd
    test eax, BUF_READABLE
    jnz .bic_tm_rd
    SET_EXC exc_TypeError_type, "BufferedWriter() takes at most 2 arguments"
    jmp .bic_fail
.bic_tm_rd:
    SET_EXC exc_TypeError_type, "BufferedReader() takes at most 2 arguments"
    jmp .bic_fail
.bic_tm_rnd:
    SET_EXC exc_TypeError_type, "BufferedRandom() takes at most 2 arguments"
    jmp .bic_fail
.bic_argerr:
    SET_EXC exc_TypeError_type, "__init__() missing self"
.bic_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC bt_init_common

;; ============================================================================
;; br_init_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL br_init_fn, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov edx, BUF_READABLE
    call bt_init_common
    ERR_NULL .fail
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC br_init_fn

;; ============================================================================
;; bw_init_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL bw_init_fn, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov edx, BUF_WRITABLE
    call bt_init_common
    ERR_NULL .fail
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC bw_init_fn

;; ============================================================================
;; brnd_init_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL brnd_init_fn, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov edx, (BUF_READABLE | BUF_WRITABLE)
    call bt_init_common
    ERR_NULL .fail
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC brnd_init_fn

;; ============================================================================
;; Buffered.read(self, size=None) -> bytes or None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_read_fn, 16  ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "read() takes no keyword arguments", .brd_fail
    cmp rsi, 1
    jl .brd_arity
    cmp rsi, 2
    jg .brd_arity
    mov rbx, [rdi + ARG0]
    mov r12, -1
    cmp rsi, 2
    jne .brd_check
    mov rdi, [rdi + ARG1]
    call bt_parse_size_or_none  ; err: -2 + pending checked below
    cmp rax, -2
    jne .brd_check_neg
    cmp qword [gs:ThreadState.current_exception], 0
    jne .brd_fail
.brd_check_neg:
    cmp rax, -1
    jl .brd_bad_n
    mov r12, rax
.brd_check:
    mov rdi, rbx
    call buf_check_init
    ERR_M1 .brd_fail
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .brd_fail
    mov rdi, rbx
    mov rsi, r12
    call buf_read_unlocked      ; err: 0 propagated after unlock
    mov rdi, rbx
    call buf_lock_leave
    pop r12
    pop rbx
    leave
    ret
.brd_bad_n:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_bad_read_n]
    call set_exception
    jmp .brd_fail
.brd_arity:
    SET_EXC exc_TypeError_type, "read() takes at most 1 argument"
.brd_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_read_fn

;; ============================================================================
;; Buffered.read1(self, size=-1) -> bytes or None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_read1_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "read1() takes no keyword arguments", .br1f_fail
    cmp rsi, 1
    jl .br1f_arity
    cmp rsi, 2
    jg .br1f_arity
    mov rbx, [rdi + ARG0]
    mov r12, -1
    cmp rsi, 2
    jne .br1f_check
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .br1f_fail
    mov r12, rax
.br1f_check:
    mov rdi, rbx
    call buf_check_init
    ERR_M1 .br1f_fail
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .br1f_fail
    mov rdi, rbx
    mov rsi, r12
    call buf_read1_unlocked     ; err: 0 propagated after unlock
    mov rdi, rbx
    call buf_lock_leave
    pop r12
    pop rbx
    leave
    ret
.br1f_arity:
    SET_EXC exc_TypeError_type, "read1() takes at most 1 argument"
.br1f_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_read1_fn

;; ============================================================================
;; Buffered.peek(self, size=0) -> bytes or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_peek_fn, 16  ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "peek() takes no keyword arguments", .bpkf_fail
    cmp rsi, 1
    jl .bpkf_arity
    cmp rsi, 2
    jg .bpkf_arity
    mov rbx, [rdi + ARG0]
    xor r12d, r12d
    cmp rsi, 2
    jne .bpkf_check
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .bpkf_fail
    mov r12, rax
.bpkf_check:
    mov rdi, rbx
    call buf_check_init
    ERR_M1 .bpkf_fail
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .bpkf_fail
    mov rdi, rbx
    mov rsi, r12
    call buf_peek_unlocked      ; err: 0 propagated after unlock
    mov rdi, rbx
    call buf_lock_leave
    pop r12
    pop rbx
    leave
    ret
.bpkf_arity:
    SET_EXC exc_TypeError_type, "peek() takes at most 1 argument"
.bpkf_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_peek_fn

;; ============================================================================
;; bt_readinto_common(rdi = args, rsi = nargs, edx = is_read1) -> int/None or 0
;; Fails: 0
;; ============================================================================
BRC_SELF  equ 8
BRC_READ1 equ 16
BRC_WRIT  equ 24
BRC_NONE  equ 32
BRC_VIEW  equ 128               ; Py_buffer (96 bytes at -128..-32)
BRC_FRAME equ 128               ; + 2 pushes = 144, 16-aligned
DEF_FUNC_LOCAL bt_readinto_common, BRC_FRAME
    push rbx
    push r12
    mov [rbp - BRC_READ1], rdx
    NO_KEYWORDS_RET "readinto() takes no keyword arguments", .brc_fail
    cmp rsi, 2
    jne .brc_arity
    mov rbx, [rdi + ARG0]
    mov [rbp - BRC_SELF], rbx

    ; Check writable buffer arg
    mov r12, [rdi + ARG1]
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .brc_fail
    mov rdi, r12
    lea rsi, [rbp - BRC_VIEW]
    call fileio_writable_buffer
    ERR_M1 .brc_fail

    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .brc_rel_fail

    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .brc_unlock_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .brc_unlock_fail
    test eax, eax
    jnz .brc_unlock_closed

    cmp qword [rbx + PyBufferedObject.b_write_pos], 0
    jl .brc_no_flush
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .brc_unlock_fail
.brc_no_flush:

    mov qword [rbp - BRC_WRIT], 0
    mov qword [rbp - BRC_NONE], 0
    mov r12, [rbp - BRC_VIEW + Py_buffer.len] ; total dst capacity
    test r12, r12
    jz .brc_done_ok

    ; Step 1: drain existing readahead
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .brc_loop
    mov rax, [rbx + PyBufferedObject.b_pos]
    sub rcx, rax
    jle .brc_reset_rbuf
    cmp rcx, r12
    cmovg rcx, r12
    mov rdi, [rbp - BRC_VIEW + Py_buffer.buf]
    mov rsi, [rbx + PyBufferedObject.b_buf]
    add rsi, rax
    mov rdx, rcx
    add rax, rcx
    mov [rbx + PyBufferedObject.b_pos], rax
    mov [rbp - BRC_WRIT], rcx
    call ap_memcpy
    mov rax, [rbp - BRC_WRIT]
    cmp rax, r12
    jge .brc_done_ok
.brc_reset_rbuf:
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1

.brc_loop:
    mov rax, [rbp - BRC_WRIT]
    mov rdx, r12
    sub rdx, rax                ; remaining
    jle .brc_done_ok
    ; If remaining > b_size: read directly into caller buffer
    cmp rdx, [rbx + PyBufferedObject.b_size]
    jle .brc_via_buf
    mov rdi, rbx
    mov rsi, [rbp - BRC_VIEW + Py_buffer.buf]
    add rsi, rax
    call buf_raw_read_into      ; err: -1 / -2 checked below
    cmp rax, -2
    je .brc_eagain
    test rax, rax
    js .brc_unlock_fail
    jz .brc_done_ok
    add [rbp - BRC_WRIT], rax
    cmp qword [rbp - BRC_READ1], 0
    jne .brc_done_ok
    jmp .brc_loop

.brc_via_buf:
    ; For read1: if we already copied bytes from the buffer and remaining <= b_size,
    ; stop without issuing a raw read (matching CPython buffered_readinto_generic).
    cmp qword [rbp - BRC_READ1], 0
    je .brc_via_buf_do
    cmp qword [rbp - BRC_WRIT], 0
    jne .brc_done_ok
.brc_via_buf_do:
    mov rdi, rbx
    mov rsi, [rbx + PyBufferedObject.b_buf]
    mov rdx, [rbx + PyBufferedObject.b_size]
    call buf_raw_read_into      ; err: -1 / -2 checked below
    cmp rax, -2
    je .brc_eagain
    test rax, rax
    js .brc_unlock_fail
    jz .brc_done_ok
    mov rcx, r12
    sub rcx, [rbp - BRC_WRIT]   ; remaining
    cmp rax, rcx
    jle .brc_take_all
    ; Overshoot: keep excess in b_buf[rcx..rax)
    mov [rbx + PyBufferedObject.b_pos], rcx
    mov [rbx + PyBufferedObject.b_read_end], rax
    mov rax, rcx
.brc_take_all:
    mov rdi, [rbp - BRC_VIEW + Py_buffer.buf]
    add rdi, [rbp - BRC_WRIT]
    mov rsi, [rbx + PyBufferedObject.b_buf]
    mov rdx, rax
    add [rbp - BRC_WRIT], rax
    call ap_memcpy
    cmp qword [rbp - BRC_READ1], 0
    jne .brc_done_ok
    jmp .brc_loop

.brc_eagain:
    mov qword [rbp - BRC_NONE], 1
.brc_done_ok:
    mov rdi, rbx
    call buf_lock_leave
    lea rdi, [rbp - BRC_VIEW]
    call PyBuffer_Release
    mov rax, [rbp - BRC_WRIT]
    test rax, rax
    jnz .brc_pack_int
    cmp qword [rbp - BRC_NONE], 0
    je .brc_pack_int
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.brc_pack_int:
    V_PACK_I64 rax, rcx
    pop r12
    pop rbx
    leave
    ret

.brc_unlock_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_closed_ri]
    call set_exception
.brc_unlock_fail:
    mov rdi, rbx
    call buf_lock_leave
.brc_rel_fail:
    lea rdi, [rbp - BRC_VIEW]
    call PyBuffer_Release
    jmp .brc_fail
.brc_arity:
    SET_EXC exc_TypeError_type, "readinto() takes exactly one argument"
.brc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC bt_readinto_common

;; ============================================================================
;; buf_readinto_fn(rdi = args, rsi = nargs) -> rax = int/None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_readinto_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    xor edx, edx
    call bt_readinto_common
    ERR_NULL .fail
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_readinto_fn

;; ============================================================================
;; buf_readinto1_fn(rdi = args, rsi = nargs) -> rax = int/None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_readinto1_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov edx, 1
    call bt_readinto_common
    ERR_NULL .fail
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_readinto1_fn

;; ============================================================================
;; Buffered.readline(self, size=-1) -> bytes or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_readline_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    NO_KEYWORDS_RET "readline() takes no keyword arguments", .brlf_fail
    cmp rsi, 1
    jl .brlf_arity
    cmp rsi, 2
    jg .brlf_arity
    mov rbx, [rdi + ARG0]
    mov r12, -1
    cmp rsi, 2
    jne .brlf_check
    mov rdi, [rdi + ARG1]
    call bt_parse_size_or_none  ; err: -2 + pending checked below
    cmp rax, -2
    jne .brlf_have_lim
    cmp qword [gs:ThreadState.current_exception], 0
    jne .brlf_fail
.brlf_have_lim:
    mov r12, rax
.brlf_check:
    mov rdi, rbx
    call buf_check_init
    ERR_M1 .brlf_fail
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .brlf_fail
    mov rdi, rbx
    mov rsi, r12
    call buf_readline_unlocked  ; err: 0 propagated after unlock
    mov rdi, rbx
    call buf_lock_leave
    pop r12
    pop rbx
    leave
    ret
.brlf_arity:
    SET_EXC exc_TypeError_type, "readline() takes at most 1 argument"
.brlf_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_readline_fn

;; ============================================================================
;; buf_tp_iter(rdi = self) -> rax = owned self or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_tp_iter, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call buf_check_detached
    ERR_NULL .bti_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bti_fail
    test eax, eax
    jnz .bti_closed
    INCREF rbx
    mov rax, rbx
    pop rbx
    leave
    ret
.bti_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_closed_op]
    call set_exception
.bti_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_tp_iter

;; ============================================================================
;; buf_iter_fn(rdi = args, rsi = nargs) -> rax = self or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_iter_fn, 8   ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "__iter__() takes no keyword arguments", .bif_fail
    cmp rsi, 1
    jne .bif_arity
    mov rdi, [rdi + ARG0]
    call buf_tp_iter
    ERR_NULL .bif_fail
    pop rbx
    leave
    ret
.bif_arity:
    SET_EXC exc_TypeError_type, "__iter__() takes no arguments"
.bif_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_iter_fn

;; ============================================================================
;; buf_tp_iternext(rdi = self) -> rax = bytes or 0 (EOF or error)
;; Fails: 0?
;; ============================================================================
DEF_FUNC_LOCAL buf_tp_iternext, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    ; Subclass check: delegate to self.readline() so overrides work
    mov rax, [rbx + PyObject.ob_type]
    cmp rax, [rel io_bufferedreader_type]
    je .btn_fast
    cmp rax, [rel io_bufferedrandom_type]
    je .btn_fast
    mov rdi, rbx
    lea rsi, [rel bt_n_readline]
    call dunder_call_1
    ERR_NULL .btn_fail
    mov rbx, rax
    mov rdi, rbx
    call obj_is_true            ; err: -1 checked below
    cmp rax, -1
    je .btn_sub_drop
    test eax, eax
    jz .btn_sub_eof
    mov rax, rbx
    pop rbx
    leave
    ret
.btn_sub_eof:
    mov rdi, rbx
    DECREF_V rdi, rcx
    RET_NULL
    pop rbx
    leave
    ret
.btn_sub_drop:
    mov rdi, rbx
    DECREF_V rdi, rcx
    jmp .btn_fail

.btn_fast:
    mov rdi, rbx
    call buf_check_init
    ERR_M1 .btn_fail
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .btn_fail
    mov rdi, rbx
    mov rsi, -1
    call buf_readline_unlocked  ; err: 0 checked after unlock
    mov rdi, rbx
    call buf_lock_leave
    test rax, rax
    jz .btn_fail
    cmp qword [rax + PyBytesObject.ob_size], 0
    je .btn_eof
    pop rbx
    leave
    ret
.btn_eof:
    mov rdi, rax
    call obj_decref
.btn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_tp_iternext

;; ============================================================================
;; buf_next_fn(rdi = args, rsi = nargs) -> rax = bytes or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_next_fn, 8   ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "__next__() takes no keyword arguments", .bnf_fail
    cmp rsi, 1
    jne .bnf_arity
    mov rdi, [rdi + ARG0]
    call buf_tp_iternext
    ERR_PENDING .bnf_fail
    test rax, rax
    jz .bnf_stop
    pop rbx
    leave
    ret
.bnf_stop:
    SET_EXC exc_StopIteration_type, ""
    jmp .bnf_fail
.bnf_arity:
    SET_EXC exc_TypeError_type, "__next__() takes no arguments"
.bnf_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_next_fn

;; ============================================================================
;; Buffered.write(self, b) -> int or 0
;; Fails: 0
;; ============================================================================
BWF_SELF  equ 8
BWF_ARG   equ 16
BWF_VIEW  equ 112               ; Py_buffer (96 bytes at -112..-16)
BWF_FRAME equ 120               ; + 1 push = 128, 16-aligned
DEF_FUNC_LOCAL buf_write_fn, BWF_FRAME
    push rbx
    NO_KEYWORDS_RET "write() takes no keyword arguments", .bwf_fail
    cmp rsi, 2
    jne .bwf_arity
    mov rbx, [rdi + ARG0]
    mov [rbp - BWF_SELF], rbx
    mov rax, [rdi + ARG1]
    mov [rbp - BWF_ARG], rax

    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .bwf_fail

    ; Reject str explicitly with clean message, and fast-path exact bytes
    mov rax, [rbp - BWF_ARG]
    V_TEST_PTR rax, rcx
    ja .bwf_getbuf
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, bytes_type
    je .bwf_fast_bytes
    IS_TYPE rcx, str_type
    je .bwf_bad_str

.bwf_getbuf:
    mov rdi, [rbp - BWF_ARG]
    lea rsi, [rbp - BWF_VIEW]
    xor edx, edx                ; PyBUF_SIMPLE
    call PyObject_GetBuffer
    ERR_M1 .bwf_fail

    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .bwf_rel_fail
    mov rdi, rbx
    mov rsi, [rbp - BWF_VIEW + Py_buffer.buf]
    mov rdx, [rbp - BWF_VIEW + Py_buffer.len]
    call buf_write_unlocked     ; err: -1 checked after unlock + release
    mov rdi, rbx
    call buf_lock_leave
    push rax
    sub rsp, 8
    lea rdi, [rbp - BWF_VIEW]
    call PyBuffer_Release
    add rsp, 8
    pop rax
    test rax, rax
    js .bwf_fail
    V_PACK_I64 rax, rcx
    pop rbx
    leave
    ret

.bwf_fast_bytes:
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .bwf_fail
    mov rcx, [rbp - BWF_ARG]
    mov rdi, rbx
    lea rsi, [rcx + PyBytesObject.data]
    mov rdx, [rcx + PyBytesObject.ob_size]
    call buf_write_unlocked     ; err: -1 checked after unlock
    mov rdi, rbx
    call buf_lock_leave
    test rax, rax
    js .bwf_fail
    V_PACK_I64 rax, rcx
    pop rbx
    leave
    ret

.bwf_rel_fail:
    lea rdi, [rbp - BWF_VIEW]
    call PyBuffer_Release
    jmp .bwf_fail
.bwf_bad_str:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel bt_msg_str_to_bin]
    call set_exception
    jmp .bwf_fail
.bwf_arity:
    SET_EXC exc_TypeError_type, "write() takes exactly one argument"
.bwf_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_write_fn

;; ============================================================================
;; Buffered.flush(self) -> None or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_flush_fn, 8  ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "flush() takes no keyword arguments", .bfl_fail
    cmp rsi, 1
    jne .bfl_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .bfl_fail
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .bfl_fail
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .bfl_unlock_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bfl_unlock_fail
    test eax, eax
    jnz .bfl_unlock_closed
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .bfl_unlock_fail
    mov rdi, rbx
    call buf_raw_flush
    ERR_M1 .bfl_unlock_fail
    mov rdi, rbx
    call buf_lock_leave
    RET_NONE
    pop rbx
    leave
    ret
.bfl_unlock_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_closed_flush]
    call set_exception
.bfl_unlock_fail:
    mov rdi, rbx
    call buf_lock_leave
    jmp .bfl_fail
.bfl_arity:
    SET_EXC exc_TypeError_type, "flush() takes no arguments"
.bfl_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_flush_fn

;; ============================================================================
;; Buffered.tell(self) -> int or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_tell_fn, 8   ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "tell() takes no keyword arguments", .btl_fail
    cmp rsi, 1
    jne .btl_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .btl_fail
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .btl_fail
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .btl_unlock_fail
    mov rdi, rbx
    call buf_raw_tell
    ERR_M1 .btl_unlock_fail
    ; Adjust by pending write bytes (+), or unread readahead (-)
    mov rcx, [rbx + PyBufferedObject.b_write_pos]
    test rcx, rcx
    js .btl_check_read
    add rax, [rbx + PyBufferedObject.b_write_end]
    sub rax, rcx
    jmp .btl_done
.btl_check_read:
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .btl_done
    sub rax, rcx
    add rax, [rbx + PyBufferedObject.b_pos]
    test rax, rax
    jns .btl_done
    xor eax, eax
.btl_done:
    mov rdi, rbx
    call buf_lock_leave
    V_PACK_I64 rax, rcx
    pop rbx
    leave
    ret
.btl_unlock_fail:
    mov rdi, rbx
    call buf_lock_leave
    jmp .btl_fail
.btl_arity:
    SET_EXC exc_TypeError_type, "tell() takes no arguments"
.btl_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_tell_fn

;; ============================================================================
;; Buffered.seek(self, pos, whence=0) -> int or 0
;; Fails: 0
;; ============================================================================
BSK_POS   equ 8
BSK_WH    equ 16
BSK_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL buf_seek_fn, BSK_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "seek() takes no keyword arguments", .bsk_fail
    cmp rsi, 2
    jl .bsk_arity
    cmp rsi, 3
    jg .bsk_arity
    mov rbx, [rdi + ARG0]
    mov r12, rdi
    mov [rbp - BSK_WH], rsi     ; save nargs
    mov rdi, rbx
    call buf_check_init
    ERR_M1 .bsk_fail

    mov rdi, [r12 + ARG1]
    call obj_as_index
    ERR_M1 .bsk_fail
    mov [rbp - BSK_POS], rax

    cmp qword [rbp - BSK_WH], 3
    jne .bsk_def_wh
    mov rdi, [r12 + ARG2]
    call obj_as_index
    ERR_M1 .bsk_fail
    mov [rbp - BSK_WH], rax
    jmp .bsk_val_wh
.bsk_def_wh:
    mov qword [rbp - BSK_WH], 0
.bsk_val_wh:
    mov rax, [rbp - BSK_WH]
    test rax, rax
    js .bsk_bad_wh
    cmp rax, 2
    jg .bsk_bad_wh

    ; Match CPython: check detached/closed and raw.seekable() before taking
    ; the buffer lock so reentrant seekable() callbacks cannot deadlock.
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .bsk_fail
    mov r12, rax
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bsk_fail
    test eax, eax
    jnz .bsk_closed
    mov rdi, r12
    lea rsi, [rel im_n_seekable]
    lea rdx, [rel bt_msg_not_seekable]
    call bt_check_raw_cap
    ERR_M1 .bsk_fail

    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .bsk_fail
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .bsk_unlock_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bsk_unlock_fail
    test eax, eax
    jnz .bsk_unlock_closed

    ; Flush dirty writes if any
    cmp qword [rbx + PyBufferedObject.b_write_pos], 0
    jl .bsk_no_flush
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .bsk_unlock_fail
.bsk_no_flush:
    ; Adjust SEEK_CUR by unread readahead
    mov rsi, [rbp - BSK_POS]
    mov rdx, [rbp - BSK_WH]
    cmp rdx, 1
    jne .bsk_do_seek
    mov rcx, [rbx + PyBufferedObject.b_read_end]
    test rcx, rcx
    js .bsk_do_seek
    sub rsi, rcx
    add rsi, [rbx + PyBufferedObject.b_pos]
.bsk_do_seek:
    mov rdi, rbx
    call buf_raw_seek
    ERR_M1 .bsk_unlock_fail
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], -1
    mov rdi, rbx
    call buf_lock_leave
    V_PACK_I64 rax, rcx
    pop r12
    pop rbx
    leave
    ret
.bsk_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_closed_seek]
    call set_exception
    jmp .bsk_fail
.bsk_unlock_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_closed_seek]
    call set_exception
.bsk_unlock_fail:
    mov rdi, rbx
    call buf_lock_leave
    jmp .bsk_fail
.bsk_bad_wh:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_bad_whence]
    call set_exception
    jmp .bsk_fail
.bsk_arity:
    SET_EXC exc_TypeError_type, "seek() takes 1 or 2 arguments"
.bsk_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_seek_fn

;; ============================================================================
;; Buffered.truncate(self, pos=None) -> int or 0
;; Fails: 0
;; ============================================================================
BTR_POS   equ 8
BTR_HAS   equ 16
BTR_PVAL  equ 24
BTR_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL buf_truncate_fn, BTR_FRAME
    push rbx
    NO_KEYWORDS_RET "truncate() takes no keyword arguments", .btr_fail
    cmp rsi, 1
    jl .btr_arity
    cmp rsi, 2
    jg .btr_arity
    mov rbx, [rdi + ARG0]
    mov qword [rbp - BTR_HAS], 0
    cmp rsi, 2
    jne .btr_check
    mov rax, [rdi + ARG1]
    IS_NONE rax
    je .btr_check
    mov [rbp - BTR_POS], rax
    mov qword [rbp - BTR_HAS], 1

.btr_check:
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .btr_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .btr_fail
    test eax, eax
    jnz .btr_closed
    test dword [rbx + PyBufferedObject.b_flags], BUF_WRITABLE
    jz .btr_not_writable

    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .btr_fail
    ; Discard unread readahead (rewinding raw) and flush pending writes
    mov rdi, rbx
    call buf_discard_read_unlocked
    ERR_M1 .btr_unlock_fail
    mov rdi, rbx
    call buf_flush_unlocked
    ERR_M1 .btr_unlock_fail

    cmp qword [rbp - BTR_HAS], 0
    jne .btr_call_pos
    ; pos is None: use raw.tell()
    mov rdi, rbx
    call buf_raw_tell
    ERR_M1 .btr_unlock_fail
    V_PACK_I64 rax, rcx
    mov [rbp - BTR_PVAL], rax
    mov rdi, [rbx + PyBufferedObject.b_raw]
    lea rsi, [rel im_n_truncate]
    mov rdx, rax
    call buf_call_method_1      ; err: checked after decref + unlock
    mov rcx, [rbp - BTR_PVAL]
    push rax
    sub rsp, 8
    DECREF_V rcx, rdx
    add rsp, 8
    pop rax
    mov rdi, rbx
    call buf_lock_leave
    pop rbx
    leave
    ret

.btr_call_pos:
    mov rdi, [rbx + PyBufferedObject.b_raw]
    lea rsi, [rel im_n_truncate]
    mov rdx, [rbp - BTR_POS]
    call buf_call_method_1      ; err: 0 propagated after unlock
    mov rdi, rbx
    call buf_lock_leave
    pop rbx
    leave
    ret

.btr_unlock_fail:
    mov rdi, rbx
    call buf_lock_leave
    jmp .btr_fail
.btr_closed:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bt_msg_closed_op]
    call set_exception
    jmp .btr_fail
.btr_not_writable:
    mov rdi, [rel io_unsupported_type]
    lea rsi, [rel bt_msg_not_writable]
    call set_exception
    jmp .btr_fail
.btr_arity:
    SET_EXC exc_TypeError_type, "truncate() takes at most 1 argument"
.btr_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_truncate_fn

;; ============================================================================
;; Buffered._dealloc_warn(self, source) -> None
;; Forwards to raw._dealloc_warn(source) if present, ignoring errors.
;; ============================================================================
BDW_SELF  equ 8
BDW_SRC   equ 16
BDW_NAME  equ 24
BDW_METH  equ 32
BDW_ARGS  equ 48                ; 1-slot argv at -48
BDW_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL buf_dealloc_warn_fn, BDW_FRAME
    push rbx
    cmp rsi, 2
    jl .bdw_done
    mov rbx, [rdi + ARG0]
    mov rax, [rdi + ARG1]
    mov [rbp - BDW_SELF], rbx
    mov [rbp - BDW_SRC], rax
    mov rcx, [rbx + PyBufferedObject.b_raw]
    test rcx, rcx
    jz .bdw_done
    lea rdi, [rel bt_n_dealloc_warn]
    call str_from_cstr_heap
    mov [rbp - BDW_NAME], rax
    mov rdi, [rbx + PyBufferedObject.b_raw]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared on failure
    mov [rbp - BDW_METH], rax
    mov rdi, [rbp - BDW_NAME]
    call obj_decref
    mov rbx, [rbp - BDW_METH]
    test rbx, rbx
    jz .bdw_clear_exc
    mov rax, [rbp - BDW_SRC]
    mov [rbp - BDW_ARGS], rax
    mov rdi, rbx
    lea rsi, [rbp - BDW_ARGS]
    mov edx, 1
    call obj_call_n             ; err: ignored
    push rax
    sub rsp, 8
    mov rdi, rbx
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .bdw_clear_exc
    DECREF_V rax, rcx
.bdw_clear_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .bdw_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.bdw_done:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC buf_dealloc_warn_fn

;; ============================================================================
;; Buffered.close(self) -> None or 0
;; Fails: 0
;; Calls self.flush() unlocked (so subclass overrides can lock), then closes
;; raw in a finally-equivalent block preserving flush's exception if raw.close
;; succeeds.
;; ============================================================================
BCL_SELF  equ 8
BCL_EXC   equ 16
BCL_NAME  equ 24
BCL_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL buf_close_fn, BCL_FRAME
    push rbx
    NO_KEYWORDS_RET "close() takes no keyword arguments", .bcl_fail
    cmp rsi, 1
    jne .bcl_arity
    mov rbx, [rdi + ARG0]
    mov [rbp - BCL_SELF], rbx
    mov rdi, rbx
    call buf_check_init
    ERR_M1 .bcl_fail

    cmp qword [rbx + PyBufferedObject.b_raw], 0
    je .bcl_none
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bcl_fail
    test eax, eax
    jnz .bcl_none

    ; Check _finalizing -> call _dealloc_warn(self)
    lea rdi, [rel bt_a_finalizing]
    call str_from_cstr_heap
    mov [rbp - BCL_NAME], rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared if absent
    push rax
    sub rsp, 8
    mov rdi, [rbp - BCL_NAME]
    call obj_decref
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .bcl_clear_fin_exc
    push rdi
    sub rsp, 8
    call obj_is_true            ; err: -1 treated as falsy below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdx
    cmp rdx, 1
    jne .bcl_do_flush
    mov rdi, rbx
    lea rsi, [rel bt_n_dealloc_warn]
    mov rdx, rbx
    call buf_call_method_1      ; err: ignored
    ERR_NULL .bcl_clear_fin_exc
    DECREF_V rax, rcx
    jmp .bcl_do_flush
.bcl_clear_fin_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .bcl_do_flush
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.bcl_do_flush:
    ; Exact buffered types with no shadowed 'flush' hold buf_lock across BOTH
    ; flush and raw.close() so concurrent writers block until closed (Issue #31976).
    mov rax, [rbx + PyObject.ob_type]
    cmp rax, [rel io_bufferedreader_type]
    je .bcl_maybe_locked
    cmp rax, [rel io_bufferedwriter_type]
    je .bcl_maybe_locked
    cmp rax, [rel io_bufferedrandom_type]
    jne .bcl_sub_flush
.bcl_maybe_locked:
    mov rcx, [rbx + PyBufferedObject.inst_dict]
    test rcx, rcx
    jnz .bcl_sub_flush

    ; Locked exact close path: flush + raw.close under buf_lock
    mov rdi, rbx
    call buf_lock_enter
    ERR_M1 .bcl_fail
    mov qword [rbp - BCL_EXC], 0
    cmp qword [rbx + PyBufferedObject.b_raw], 0
    je .bcl_lk_done_none
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bcl_lk_unlock_fail
    test eax, eax
    jnz .bcl_lk_done_none
    mov rdi, rbx
    call buf_flush_unlocked     ; err: saved in BCL_EXC across raw.close
    test rax, rax
    js .bcl_lk_save_exc
    mov rdi, rbx
    call buf_raw_flush          ; err: saved in BCL_EXC across raw.close
    test rax, rax
    jns .bcl_lk_close_raw
.bcl_lk_save_exc:
    call exc_fetch
    mov [rbp - BCL_EXC], rax
.bcl_lk_close_raw:
    mov rdi, [rbx + PyBufferedObject.b_raw]
    test rdi, rdi
    jz .bcl_lk_finish_exc
    lea rsi, [rel im_n_close]
    call buf_call_method_0      ; err: chains BCL_EXC as __context__ if raises
    ERR_NULL .bcl_lk_raw_raised
    DECREF_V rax, rcx
.bcl_lk_finish_exc:
    mov rdi, rbx
    call buf_lock_leave
    mov rdi, [rbp - BCL_EXC]
    test rdi, rdi
    jz .bcl_none
    call exc_restore
    jmp .bcl_fail
.bcl_lk_raw_raised:
    mov rdi, rbx
    call buf_lock_leave
    jmp .bcl_raw_raised
.bcl_lk_done_none:
    mov rdi, rbx
    call buf_lock_leave
    jmp .bcl_none
.bcl_lk_unlock_fail:
    mov rdi, rbx
    call buf_lock_leave
    jmp .bcl_fail

.bcl_sub_flush:
    ; Subclass or instance with dict: call self.flush() unlocked, then raw.close()
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0      ; err: saved in BCL_EXC across raw.close()
    mov qword [rbp - BCL_EXC], 0
    test rax, rax
    jnz .bcl_flush_ok
    call exc_fetch
    mov [rbp - BCL_EXC], rax
    jmp .bcl_close_raw
.bcl_flush_ok:
    DECREF_V rax, rcx

.bcl_close_raw:
    mov rdi, [rbx + PyBufferedObject.b_raw]
    test rdi, rdi
    jz .bcl_finish_exc
    lea rsi, [rel im_n_close]
    call buf_call_method_0      ; err: chains BCL_EXC as __context__ if raises
    ERR_NULL .bcl_raw_raised
    DECREF_V rax, rcx
.bcl_finish_exc:
    mov rdi, [rbp - BCL_EXC]
    test rdi, rdi
    jz .bcl_none
    call exc_restore
    jmp .bcl_fail
.bcl_raw_raised:
    mov rsi, [rbp - BCL_EXC]
    test rsi, rsi
    jz .bcl_fail
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .bcl_drop_old_exc
    call exc_set_context
.bcl_drop_old_exc:
    mov rdi, [rbp - BCL_EXC]
    call obj_decref
    jmp .bcl_fail
.bcl_none:
    RET_NONE
    pop rbx
    leave
    ret
.bcl_arity:
    SET_EXC exc_TypeError_type, "close() takes no arguments"
.bcl_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_close_fn

;; ============================================================================
;; Buffered.detach(self) -> raw or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_detach_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "detach() takes no keyword arguments", .bdt_fail
    cmp rsi, 1
    jne .bdt_arity
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .bdt_fail
    mov rdi, rbx
    lea rsi, [rel im_n_flush]
    call buf_call_method_0
    ERR_NULL .bdt_fail
    DECREF_V rax, rcx
    mov rax, [rbx + PyBufferedObject.b_raw]
    test rax, rax
    jz .bdt_detached
    mov qword [rbx + PyBufferedObject.b_raw], 0
    or dword [rbx + PyBufferedObject.b_flags], BUF_DETACHED
    and dword [rbx + PyBufferedObject.b_flags], ~BUF_FAST_FILEIO
    pop rbx
    leave
    ret
.bdt_detached:
    mov rdi, rbx
    call buf_check_detached     ; err: sets ValueError
    jmp .bdt_fail
.bdt_arity:
    SET_EXC exc_TypeError_type, "detach() takes no arguments"
.bdt_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_detach_fn

;; ============================================================================
;; buf_fileno_fn(rdi = args, rsi = nargs) -> rax = int or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_fileno_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "fileno() takes no keyword arguments", .bfn_fail
    cmp rsi, 1
    jne .bfn_arity
    mov rdi, [rdi + ARG0]
    call buf_check_detached
    ERR_NULL .bfn_fail
    mov rdi, rax
    lea rsi, [rel bt_n_fileno]
    call buf_call_method_0
    ERR_NULL .bfn_fail
    pop rbx
    leave
    ret
.bfn_arity:
    SET_EXC exc_TypeError_type, "fileno() takes no arguments"
.bfn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_fileno_fn

;; ============================================================================
;; buf_isatty_fn(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_isatty_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "isatty() takes no keyword arguments", .bit_fail
    cmp rsi, 1
    jne .bit_arity
    mov rdi, [rdi + ARG0]
    call buf_check_detached
    ERR_NULL .bit_fail
    mov rdi, rax
    lea rsi, [rel bt_n_isatty]
    call buf_call_method_0
    ERR_NULL .bit_fail
    pop rbx
    leave
    ret
.bit_arity:
    SET_EXC exc_TypeError_type, "isatty() takes no arguments"
.bit_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_isatty_fn

;; ============================================================================
;; buf_seekable_fn(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_seekable_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "seekable() takes no keyword arguments", .bskf_fail
    cmp rsi, 1
    jne .bskf_arity
    mov rdi, [rdi + ARG0]
    call buf_check_detached
    ERR_NULL .bskf_fail
    mov rdi, rax
    lea rsi, [rel im_n_seekable]
    call buf_call_method_0
    ERR_NULL .bskf_fail
    pop rbx
    leave
    ret
.bskf_arity:
    SET_EXC exc_TypeError_type, "seekable() takes no arguments"
.bskf_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_seekable_fn

;; ============================================================================
;; buf_readable_true_fn(rdi = args, rsi = nargs) -> rax = True or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_readable_true_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "readable() takes no keyword arguments", .brt_fail
    cmp rsi, 1
    jne .brt_arity
    mov rdi, [rdi + ARG0]
    call buf_check_detached
    ERR_NULL .brt_fail
    RET_TRUE
    pop rbx
    leave
    ret
.brt_arity:
    SET_EXC exc_TypeError_type, "readable() takes no arguments"
.brt_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_readable_true_fn

;; ============================================================================
;; buf_readable_false_fn(rdi = args, rsi = nargs) -> rax = False or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_readable_false_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "readable() takes no keyword arguments", .brf_fail
    cmp rsi, 1
    jne .brf_arity
    RET_FALSE
    pop rbx
    leave
    ret
.brf_arity:
    SET_EXC exc_TypeError_type, "readable() takes no arguments"
.brf_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_readable_false_fn

;; ============================================================================
;; buf_writable_true_fn(rdi = args, rsi = nargs) -> rax = True or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_writable_true_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "writable() takes no keyword arguments", .bwt_fail
    cmp rsi, 1
    jne .bwt_arity
    mov rdi, [rdi + ARG0]
    call buf_check_detached
    ERR_NULL .bwt_fail
    RET_TRUE
    pop rbx
    leave
    ret
.bwt_arity:
    SET_EXC exc_TypeError_type, "writable() takes no arguments"
.bwt_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_writable_true_fn

;; ============================================================================
;; buf_writable_false_fn(rdi = args, rsi = nargs) -> rax = False or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_writable_false_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "writable() takes no keyword arguments", .bwff_fail
    cmp rsi, 1
    jne .bwff_arity
    RET_FALSE
    pop rbx
    leave
    ret
.bwff_arity:
    SET_EXC exc_TypeError_type, "writable() takes no arguments"
.bwff_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_writable_false_fn

;; ============================================================================
;; buf_raw_get_fn(rdi = args, rsi = nargs) -> rax = raw or None
;; ============================================================================
DEF_FUNC_LOCAL buf_raw_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rax, [rbx + PyBufferedObject.b_raw]
    test rax, rax
    jz .brg_none
    INCREF_V rax, rcx
    pop rbx
    leave
    ret
.brg_none:
    RET_NONE
    pop rbx
    leave
    ret
END_FUNC buf_raw_get_fn

;; ============================================================================
;; buf_closed_get_fn(rdi = args, rsi = nargs) -> rax = bool or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_closed_get_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG0]
    mov rdi, rbx
    call buf_check_detached
    ERR_NULL .bcg_fail
    mov rdi, rbx
    call buf_raw_is_closed
    ERR_M1 .bcg_fail
    test eax, eax
    jnz .bcg_true
    RET_FALSE
    pop rbx
    leave
    ret
.bcg_true:
    RET_TRUE
    pop rbx
    leave
    ret
.bcg_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_closed_get_fn

;; ============================================================================
;; buf_name_get_fn(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_name_get_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rdi, [rdi + ARG0]
    call buf_check_detached
    ERR_NULL .bng_fail
    mov rbx, rax
    lea rdi, [rel bt_a_name]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    call obj_getattr_raw        ; err: 0 handled below
    test rax, rax
    jnz .bng_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .bng_drop_fail
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call set_no_attribute
.bng_drop_fail:
    mov rdi, r12
    call obj_decref
    jmp .bng_fail
.bng_ok:
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.bng_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_name_get_fn

;; ============================================================================
;; buf_mode_get_fn(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_mode_get_fn, 16 ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rdi, [rdi + ARG0]
    call buf_check_detached
    ERR_NULL .bmg_fail
    mov rbx, rax
    lea rdi, [rel bt_a_mode]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, r12
    call obj_getattr_raw        ; err: 0 handled below
    test rax, rax
    jnz .bmg_ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .bmg_drop_fail
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call set_no_attribute
.bmg_drop_fail:
    mov rdi, r12
    call obj_decref
    jmp .bmg_fail
.bmg_ok:
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.bmg_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC buf_mode_get_fn

;; ============================================================================
;; Buffered.__getstate__(self) -> TypeError
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL buf_getstate_fn, 8 ; + 1 push = 16, 16-aligned
    push rbx
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel bt_msg_no_pickle]
    call set_exception
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_getstate_fn

;; ============================================================================
;; Buffered.__repr__(self) -> "<mod.qual name=...>" or "<mod.qual>"
;; Fails: 0
;; ============================================================================
BRP_SELF  equ 8
BRP_ACC   equ 16
BRP_PART  equ 24
BRP_NAME  equ 32
BRP_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL buf_repr_fn, BRP_FRAME
    push rbx
    NO_KEYWORDS_RET "__repr__() takes no keyword arguments", .brp_fail
    cmp rsi, 1
    jne .brp_arity
    mov rbx, [rdi + ARG0]
    mov [rbp - BRP_SELF], rbx

    ; Build "<" + type.__module__ + "." + type.__qualname__
    lea rdi, [rel bt_msg_repr_lt]
    call str_from_cstr_heap
    mov [rbp - BRP_ACC], rax

    lea rdi, [rel bt_a_mod]
    call str_from_cstr_heap
    mov [rbp - BRP_PART], rax
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, rax
    call obj_getattr_raw        ; err: checked after decref
    mov rbx, rax
    mov rdi, [rbp - BRP_PART]
    call obj_decref
    test rbx, rbx
    jz .brp_drop_acc
    mov rdi, [rbp - BRP_ACC]
    mov rsi, rbx
    call str_concat             ; err: checked after decrefs
    mov [rbp - BRP_PART], rax
    mov rdi, [rbp - BRP_ACC]
    call obj_decref
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - BRP_PART]
    test rax, rax
    jz .brp_fail
    mov [rbp - BRP_ACC], rax

    lea rdi, [rel bt_msg_repr_dot]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - BRP_ACC]
    mov rsi, rbx
    call str_concat             ; err: checked after decrefs
    mov [rbp - BRP_PART], rax
    mov rdi, [rbp - BRP_ACC]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - BRP_PART]
    test rax, rax
    jz .brp_fail
    mov [rbp - BRP_ACC], rax

    lea rdi, [rel bt_a_qual]
    call str_from_cstr_heap
    mov [rbp - BRP_PART], rax
    mov rcx, [rbp - BRP_SELF]
    mov rdi, [rcx + PyObject.ob_type]
    mov rsi, rax
    call obj_getattr_raw        ; err: checked after decref
    mov rbx, rax
    mov rdi, [rbp - BRP_PART]
    call obj_decref
    test rbx, rbx
    jz .brp_drop_acc
    mov rdi, [rbp - BRP_ACC]
    mov rsi, rbx
    call str_concat             ; err: checked after decrefs
    mov [rbp - BRP_PART], rax
    mov rdi, [rbp - BRP_ACC]
    call obj_decref
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - BRP_PART]
    test rax, rax
    jz .brp_fail
    mov [rbp - BRP_ACC], rax

    ; Try self.name; if it fails, clear exception and omit name=
    lea rdi, [rel bt_a_name]
    call str_from_cstr_heap
    mov [rbp - BRP_PART], rax
    mov rdi, [rbp - BRP_SELF]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared if absent/raises
    mov [rbp - BRP_NAME], rax
    mov rdi, [rbp - BRP_PART]
    call obj_decref
    mov rdi, [rbp - BRP_NAME]
    test rdi, rdi
    jz .brp_no_name
    call obj_repr               ; err: cleared if repr fails
    mov rbx, rax
    mov rdi, [rbp - BRP_NAME]
    DECREF_V rdi, rcx
    test rbx, rbx
    jz .brp_no_name
    mov [rbp - BRP_NAME], rbx

    lea rdi, [rel bt_msg_repr_name]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - BRP_ACC]
    mov rsi, rbx
    call str_concat             ; err: checked after decrefs
    mov [rbp - BRP_PART], rax
    mov rdi, [rbp - BRP_ACC]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - BRP_PART]
    test rax, rax
    jz .brp_drop_name
    mov [rbp - BRP_ACC], rax

    mov rdi, rax
    mov rsi, [rbp - BRP_NAME]
    call str_concat             ; err: checked after decrefs
    mov [rbp - BRP_PART], rax
    mov rdi, [rbp - BRP_ACC]
    call obj_decref
    mov rdi, [rbp - BRP_NAME]
    call obj_decref
    mov rax, [rbp - BRP_PART]
    test rax, rax
    jz .brp_fail
    mov [rbp - BRP_ACC], rax
    jmp .brp_close_gt

.brp_no_name:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .brp_close_gt
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.brp_close_gt:
    lea rdi, [rel bt_msg_repr_gt]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, [rbp - BRP_ACC]
    mov rsi, rbx
    call str_concat             ; err: returned directly after decrefs
    mov [rbp - BRP_PART], rax
    mov rdi, [rbp - BRP_ACC]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - BRP_PART]
    pop rbx
    leave
    ret
.brp_drop_name:
    mov rdi, [rbp - BRP_NAME]
    call obj_decref
    jmp .brp_fail
.brp_drop_acc:
    mov rdi, [rbp - BRP_ACC]
    call obj_decref
    jmp .brp_fail
.brp_arity:
    SET_EXC exc_TypeError_type, "__repr__() takes no arguments"
.brp_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC buf_repr_fn

;; ============================================================================
;; GC / dealloc hooks shared by BufferedReader, BufferedWriter, BufferedRandom
;; ============================================================================
;; buffered_traverse(rdi = self, r14 = visitproc) -> rax = 0
DEF_FUNC_LOCAL buffered_traverse, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyBufferedObject.inst_dict]
    call gc_visit_inst_dict
    mov rdi, [rbx + PyBufferedObject.b_raw]
    VISIT_V rdi, rax
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .btrv_done
    VISIT_PTR rax
.btrv_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC buffered_traverse

;; buffered_clear(rdi = self) -> rax = 0
DEF_FUNC_LOCAL buffered_clear, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyBufferedObject.inst_dict]
    test rdi, rdi
    jz .bclr_raw
    mov qword [rbx + PyBufferedObject.inst_dict], 0
    call obj_decref
.bclr_raw:
    mov rdi, [rbx + PyBufferedObject.b_raw]
    test rdi, rdi
    jz .bclr_done
    mov qword [rbx + PyBufferedObject.b_raw], 0
    DECREF_V rdi, rcx
.bclr_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC buffered_clear

;; buffered_dealloc(rdi = self) -> void
DEF_FUNC_LOCAL buffered_dealloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyBufferedObject.b_buf]
    test rdi, rdi
    jz .bdl_raw
    mov qword [rbx + PyBufferedObject.b_buf], 0
    call ap_free
.bdl_raw:
    mov rdi, [rbx + PyBufferedObject.b_raw]
    test rdi, rdi
    jz .bdl_zero
    mov qword [rbx + PyBufferedObject.b_raw], 0
    DECREF_V rdi, rcx
.bdl_zero:
    mov qword [rbx + PyBufferedObject.b_size], 0
    mov qword [rbx + PyBufferedObject.b_pos], 0
    mov qword [rbx + PyBufferedObject.b_read_end], 0
    mov qword [rbx + PyBufferedObject.b_write_pos], 0
    mov qword [rbx + PyBufferedObject.b_write_end], 0
    mov qword [rbx + PyBufferedObject.b_owner], 0
    mov qword [rbx + PyBufferedObject.b_fork_gen], 0
    mov qword [rbx + PyBufferedObject.b_raw_dict_ver], 0
    mov dword [rbx + PyBufferedObject.b_flags], 0
    mov dword [rbx + PyBufferedObject.b_lock_word], 0
    mov rdi, rbx
    pop rbx
    leave
    jmp [rel buffered_base_dealloc]
END_FUNC buffered_dealloc

;; ============================================================================
;; bt_build_type(rdi = _BufferedIOBase, rsi = name cstr, rdx = new_fn,
;;               rcx = init_fn, r8d = mode_flags, r9 = doc cstr) -> rax = type
;; ============================================================================
BBT_BASES equ 8
BBT_NS    equ 16
BBT_NAME  equ 24
BBT_NEW   equ 32
BBT_INIT  equ 40
BBT_FLAGS equ 48
BBT_MOD   equ 56
BBT_ATTR  equ 64
BBT_DOC   equ 72
BBT_FRAME equ 88                ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL bt_build_type, BBT_FRAME
    push rbx
    mov [rbp - BBT_NAME], rsi
    mov [rbp - BBT_NEW], rdx
    mov [rbp - BBT_INIT], rcx
    mov [rbp - BBT_FLAGS], r8
    mov [rbp - BBT_DOC], r9

    call io_bases1
    mov [rbp - BBT_BASES], rax

    call dict_new
    mov rbx, rax
    mov [rbp - BBT_NS], rax

    mov rdi, rbx
    mov rsi, [rbp - BBT_NEW]
    call add_new_staticmethod

    ; __init__ (accepts kwargs)
    mov rdi, rbx
    lea rsi, [rel im_n_init]
    mov rdx, [rbp - BBT_INIT]
    extern dict_add_builtin_func_kw
    call dict_add_builtin_func_kw

    ; Common methods
    IO_METHOD im_n_seek,            buf_seek_fn
    IO_METHOD im_n_tell,            buf_tell_fn
    IO_METHOD im_n_truncate,        buf_truncate_fn
    IO_METHOD im_n_flush,           buf_flush_fn
    IO_METHOD im_n_close,           buf_close_fn
    IO_METHOD bt_n_flush_and_close, buf_close_fn
    IO_METHOD bt_n_detach,          buf_detach_fn
    IO_METHOD bt_n_fileno,          buf_fileno_fn
    IO_METHOD bt_n_isatty,          buf_isatty_fn
    IO_METHOD im_n_seekable,        buf_seekable_fn
    IO_METHOD bt_n_dealloc_warn,    buf_dealloc_warn_fn
    IO_METHOD bt_n_repr,            buf_repr_fn
    IO_METHOD bt_n_getstate,        buf_getstate_fn

    ; Common properties
    IO_PROPERTY bt_a_raw,           buf_raw_get_fn
    IO_PROPERTY im_a_closed,        buf_closed_get_fn
    IO_PROPERTY bt_a_name,          buf_name_get_fn
    IO_PROPERTY bt_a_mode,          buf_mode_get_fn

    ; Reader methods
    test qword [rbp - BBT_FLAGS], BUF_READABLE
    jz .bbt_not_readable
    IO_METHOD im_n_read,            buf_read_fn
    IO_METHOD bt_n_read1,           buf_read1_fn
    IO_METHOD bt_n_peek,            buf_peek_fn
    IO_METHOD im_n_readinto,        buf_readinto_fn
    IO_METHOD bt_n_readinto1,       buf_readinto1_fn
    IO_METHOD bt_n_readline,        buf_readline_fn
    IO_METHOD bt_n_iter,            buf_iter_fn
    IO_METHOD bt_n_next,            buf_next_fn
    IO_METHOD im_n_readable,        buf_readable_true_fn
    jmp .bbt_check_writable
.bbt_not_readable:
    IO_METHOD im_n_readable,        buf_readable_false_fn

.bbt_check_writable:
    test qword [rbp - BBT_FLAGS], BUF_WRITABLE
    jz .bbt_not_writable
    IO_METHOD im_n_write,           buf_write_fn
    IO_METHOD im_n_writable,        buf_writable_true_fn
    jmp .bbt_finalize
.bbt_not_writable:
    IO_METHOD im_n_writable,        buf_writable_false_fn

.bbt_finalize:
    lea rdi, [rel im_n_module]
    call str_from_cstr_heap
    mov [rbp - BBT_MOD], rax
    lea rdi, [rel im_modattr]
    call str_from_cstr_heap
    mov [rbp - BBT_ATTR], rax
    mov rdi, rbx
    mov rsi, [rbp - BBT_MOD]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - BBT_ATTR]
    call obj_decref
    mov rdi, [rbp - BBT_MOD]
    call obj_decref

    lea rdi, [rel bt_a_doc]
    call str_from_cstr_heap
    mov [rbp - BBT_MOD], rax
    mov rdi, [rbp - BBT_DOC]
    call str_from_cstr_heap
    mov [rbp - BBT_ATTR], rax
    mov rdi, rbx
    mov rsi, [rbp - BBT_MOD]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - BBT_ATTR]
    call obj_decref
    mov rdi, [rbp - BBT_MOD]
    call obj_decref

    extern dict_add_getset
    mov rdi, rbx
    CSTRING rsi, "_finalizing"
    lea rdx, [rel bt_get_finalizing]
    lea rcx, [rel bt_set_finalizing]
    call dict_add_getset

    mov rdi, [rbp - BBT_NAME]
    call str_from_cstr_heap
    mov [rbp - BBT_NAME], rax
    mov rdi, rax
    mov rsi, [rbp - BBT_BASES]
    mov rdx, [rbp - BBT_NS]
    call type_from_parts
    mov rbx, rax
    mov rdi, rbx
    call type_stamp_methods
    mov rdi, [rbp - BBT_NAME]
    call obj_decref
    mov rdi, [rbp - BBT_BASES]
    call obj_decref

    mov qword [rbx + PyTypeObject.tp_basicsize], PyBufferedObject_size
    cmp qword [rel buffered_base_dealloc], 0
    jne .bbt_have_dealloc
    mov rax, [rbx + PyTypeObject.tp_dealloc]
    mov [rel buffered_base_dealloc], rax
.bbt_have_dealloc:
    lea rax, [rel buffered_dealloc]
    mov [rbx + PyTypeObject.tp_dealloc], rax
    lea rax, [rel buffered_traverse]
    mov [rbx + PyTypeObject.tp_traverse], rax
    lea rax, [rel buffered_clear]
    mov [rbx + PyTypeObject.tp_clear], rax
    test qword [rbp - BBT_FLAGS], BUF_READABLE
    jz .bbt_done
    lea rax, [rel buf_tp_iter]
    mov [rbx + PyTypeObject.tp_iter], rax
    lea rax, [rel buf_tp_iternext]
    mov [rbx + PyTypeObject.tp_iternext], rax
.bbt_done:
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC bt_build_type

;; ============================================================================
;; io_make_buffered_types(rdi = _BufferedIOBase, rsi = mod_dict) -> void
;; Builds BufferedReader, BufferedWriter, BufferedRandom and installs them in
;; mod_dict.
;; ============================================================================
MBT_BASE  equ 8
MBT_DICT  equ 16
MBT_KEY   equ 24
MBT_TYPE  equ 32
MBT_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC io_make_buffered_types, MBT_FRAME
    push rbx
    mov [rbp - MBT_BASE], rdi
    mov [rbp - MBT_DICT], rsi

    ; BufferedReader
    lea rsi, [rel im_n_BufferedReader]
    lea rdx, [rel br_new_fn]
    lea rcx, [rel br_init_fn]
    mov r8d, BUF_READABLE
    lea r9, [rel bt_doc_br]
    call bt_build_type
    mov [rel io_bufferedreader_type], rax
    mov [rbp - MBT_TYPE], rax
    lea rdi, [rel im_n_BufferedReader]
    call str_from_cstr_heap
    mov [rbp - MBT_KEY], rax
    mov rdi, [rbp - MBT_DICT]
    mov rsi, rax
    mov rdx, [rbp - MBT_TYPE]
    call dict_set               ; err: str key into fresh module dict cannot fail
    mov rdi, [rbp - MBT_TYPE]
    call obj_decref
    mov rdi, [rbp - MBT_KEY]
    call obj_decref

    ; BufferedWriter
    mov rdi, [rbp - MBT_BASE]
    lea rsi, [rel im_n_BufferedWriter]
    lea rdx, [rel bw_new_fn]
    lea rcx, [rel bw_init_fn]
    mov r8d, BUF_WRITABLE
    lea r9, [rel bt_doc_bw]
    call bt_build_type
    mov [rel io_bufferedwriter_type], rax
    mov [rbp - MBT_TYPE], rax
    lea rdi, [rel im_n_BufferedWriter]
    call str_from_cstr_heap
    mov [rbp - MBT_KEY], rax
    mov rdi, [rbp - MBT_DICT]
    mov rsi, rax
    mov rdx, [rbp - MBT_TYPE]
    call dict_set               ; err: str key into fresh module dict cannot fail
    mov rdi, [rbp - MBT_TYPE]
    call obj_decref
    mov rdi, [rbp - MBT_KEY]
    call obj_decref

    ; BufferedRandom
    mov rdi, [rbp - MBT_BASE]
    lea rsi, [rel im_n_BufferedRandom]
    lea rdx, [rel brnd_new_fn]
    lea rcx, [rel brnd_init_fn]
    mov r8d, (BUF_READABLE | BUF_WRITABLE)
    lea r9, [rel bt_doc_brnd]
    call bt_build_type
    mov [rel io_bufferedrandom_type], rax
    mov [rbp - MBT_TYPE], rax
    lea rdi, [rel im_n_BufferedRandom]
    call str_from_cstr_heap
    mov [rbp - MBT_KEY], rax
    mov rdi, [rbp - MBT_DICT]
    mov rsi, rax
    mov rdx, [rbp - MBT_TYPE]
    call dict_set               ; err: str key into fresh module dict cannot fail
    mov rdi, [rbp - MBT_TYPE]
    call obj_decref
    mov rdi, [rbp - MBT_KEY]
    call obj_decref

    pop rbx
    leave
    ret
END_FUNC io_make_buffered_types
