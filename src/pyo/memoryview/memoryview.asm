; pyo/memoryview.asm - the memoryview type
;
; A memoryview owns no backing storage: it borrows a buffer from a bytes or
; bytearray exporter and tracks export counts so release() can let the owner
; resize again.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
extern str_data_cmp
extern ap_strcmp
extern bool_false
extern bool_true
extern bufferwrapper_type
extern bytearray_type
extern bytes_compare
extern bytes_from_data
extern bytes_method_hex
extern bytes_type
extern exc_BufferError_type
extern exc_NotImplementedError_type
extern exc_ValueError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern mbuf_from_object
extern mbuf_from_raw_view
extern mbuf_release
extern memoryview_iter_type
extern mv_format_H
extern mv_format_I
extern mv_format_L
extern mv_format_Q
extern PyBuffer_IsContiguous
extern PyObject_CheckBuffer
extern str_from_cstr_heap
extern str_type
extern tuple_new

section .text

extern ap_malloc
extern ap_free
extern ap_memcpy
extern type_type
extern obj_decref
extern set_exception
extern exc_TypeError_type
extern exc_IndexError_type
extern slice_type
extern slice_indices

section .text

;; ============================================================================
;; memoryview_compute_contig(rdi = PyMemoryViewObject*) -> void
;; Recomputes MV_FLAG_C_CONTIG / MV_FLAG_F_CONTIG / MV_FLAG_ANY_CONTIG
;; from mv_ndim / mv_shape / mv_strides.
;; ============================================================================
MCC_MV    equ 8
MCC_VIEW  equ 104               ; temporary Py_buffer (96 bytes)
MCC_FRAME equ 112               ; + 0 pushes = 112, 16-aligned
global memoryview_compute_contig
DEF_FUNC memoryview_compute_contig, MCC_FRAME
    mov [rbp - MCC_MV], rdi
    and qword [rdi + PyMemoryViewObject.mv_flags], \
        ~(MV_FLAG_C_CONTIG | MV_FLAG_F_CONTIG | MV_FLAG_ANY_CONTIG)
    mov rax, [rdi + PyMemoryViewObject.mv_buf]
    mov [rbp - MCC_VIEW + Py_buffer.buf], rax
    mov qword [rbp - MCC_VIEW + Py_buffer.obj], 0
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    mov [rbp - MCC_VIEW + Py_buffer.len], rax
    mov rax, [rdi + PyMemoryViewObject.mv_itemsize]
    mov [rbp - MCC_VIEW + Py_buffer.itemsize], rax
    mov eax, dword [rdi + PyMemoryViewObject.mv_readonly]
    mov [rbp - MCC_VIEW + Py_buffer.readonly], eax
    mov eax, dword [rdi + PyMemoryViewObject.mv_ndim]
    mov [rbp - MCC_VIEW + Py_buffer.ndim], eax
    mov rax, [rdi + PyMemoryViewObject.mv_format]
    mov [rbp - MCC_VIEW + Py_buffer.format], rax
    mov rax, [rdi + PyMemoryViewObject.mv_shape]
    mov [rbp - MCC_VIEW + Py_buffer.shape], rax
    mov rax, [rdi + PyMemoryViewObject.mv_strides]
    mov [rbp - MCC_VIEW + Py_buffer.strides], rax
    mov qword [rbp - MCC_VIEW + Py_buffer.suboffsets], 0

    lea rdi, [rbp - MCC_VIEW]
    mov sil, 'C'
    call PyBuffer_IsContiguous
    test eax, eax
    jz .mcc_chk_f
    mov rdi, [rbp - MCC_MV]
    or qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG | MV_FLAG_ANY_CONTIG
.mcc_chk_f:
    lea rdi, [rbp - MCC_VIEW]
    mov sil, 'F'
    call PyBuffer_IsContiguous
    test eax, eax
    jz .mcc_done
    mov rdi, [rbp - MCC_MV]
    or qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_F_CONTIG | MV_FLAG_ANY_CONTIG
.mcc_done:
    leave
    ret
END_FUNC memoryview_compute_contig

;; ============================================================================
;; memoryview_from_mbuf(rdi = PyManagedBufferObject*) -> PyMemoryViewObject* or 0
;; Fails: 0
;; Builds a memoryview over mbuf->mb_master, taking a reference and export on mbuf.
;; ============================================================================
MFM_MBUF  equ 8
MFM_MV    equ 16
MFM_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global memoryview_from_mbuf
DEF_FUNC memoryview_from_mbuf, MFM_FRAME
    push rbx
    mov [rbp - MFM_MBUF], rdi
    mov edi, PyMemoryViewObject_size
    lea rsi, [rel memoryview_type]
    call gc_alloc
    mov rbx, rax
    mov [rbp - MFM_MV], rbx
    mov qword [rbx + PyMemoryViewObject.mv_mbuf], 0
    mov qword [rbx + PyMemoryViewObject.mv_exports], 0
    mov qword [rbx + PyMemoryViewObject.mv_hash], -1
    mov qword [rbx + PyMemoryViewObject.mv_flags], 0
    mov qword [rbx + PyMemoryViewObject.mv_shape], 0
    mov qword [rbx + PyMemoryViewObject.mv_strides], 0

    mov rdi, [rbp - MFM_MBUF]
    lea rsi, [rdi + PyManagedBufferObject.mb_master]
    mov rax, [rsi + Py_buffer.buf]
    mov [rbx + PyMemoryViewObject.mv_buf], rax
    mov rax, [rsi + Py_buffer.len]
    mov [rbx + PyMemoryViewObject.mv_len], rax
    mov rax, [rsi + Py_buffer.itemsize]
    test rax, rax
    jnz .mfm_isize_ok
    cmp qword [rsi + Py_buffer.format], 0
    jne .mfm_isize_ok
    mov eax, 1
.mfm_isize_ok:
    mov [rbx + PyMemoryViewObject.mv_itemsize], rax
    mov rax, [rsi + Py_buffer.format]
    test rax, rax
    jnz .mfm_fmt_ok
    lea rax, [rel mv_format_B]
.mfm_fmt_ok:
    mov [rbx + PyMemoryViewObject.mv_format], rax
    mov eax, [rsi + Py_buffer.readonly]
    mov [rbx + PyMemoryViewObject.mv_readonly], rax
    movsxd rcx, dword [rsi + Py_buffer.ndim]
    mov [rbx + PyMemoryViewObject.mv_ndim], rcx

    test rcx, rcx
    jz .mfm_dim0
    ; Treat NULL shape as 1-D (defensive against PyBUF_SIMPLE / incomplete exporters)
    cmp qword [rsi + Py_buffer.shape], 0
    je .mfm_force_dim1
    cmp rcx, 1
    je .mfm_dim1
    ; ndim > 1: allocate 2 * ndim * 8 bytes for shape + strides
    mov rdi, rcx
    shl rdi, 4
    call ap_malloc
    mov [rbx + PyMemoryViewObject.mv_shape], rax
    mov rcx, [rbx + PyMemoryViewObject.mv_ndim]
    lea rdx, [rax + rcx*8]
    mov [rbx + PyMemoryViewObject.mv_strides], rdx
    or qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_ARRAYS
    mov r8, [rbp - MFM_MBUF]
    lea r9, [r8 + PyManagedBufferObject.mb_master]
    mov rsi, [r9 + Py_buffer.shape]
    mov rdi, rax
    mov rdx, rcx
    shl rdx, 3
    call ap_memcpy
    mov r8, [rbp - MFM_MBUF]
    lea r9, [r8 + PyManagedBufferObject.mb_master]
    mov rcx, [rbx + PyMemoryViewObject.mv_ndim]
    mov rsi, [r9 + Py_buffer.strides]
    test rsi, rsi
    jz .mfm_fill_nd_strides
    mov rdi, [rbx + PyMemoryViewObject.mv_strides]
    mov rdx, rcx
    shl rdx, 3
    call ap_memcpy
    jmp .mfm_nd_contig
.mfm_fill_nd_strides:
    mov edi, ecx
    mov rsi, [rbx + PyMemoryViewObject.mv_shape]
    mov rdx, [rbx + PyMemoryViewObject.mv_strides]
    mov rcx, [rbx + PyMemoryViewObject.mv_itemsize]
    mov r8b, 'C'
    extern PyBuffer_FillContiguousStrides
    call PyBuffer_FillContiguousStrides
.mfm_nd_contig:
    mov qword [rbx + PyMemoryViewObject.mv_stride], 1
    jmp .mfm_attach

.mfm_dim0:
    mov qword [rbx + PyMemoryViewObject.mv_stride], 1
    jmp .mfm_attach

.mfm_force_dim1:
    mov qword [rbx + PyMemoryViewObject.mv_ndim], 1
.mfm_dim1:
    ; Populate inline small_shape / small_stride
    mov rax, [rsi + Py_buffer.shape]
    test rax, rax
    jz .mfm_d1_calc_shape
    mov rcx, [rax]
    jmp .mfm_d1_have_shape
.mfm_d1_calc_shape:
    xor ecx, ecx
    mov r8, [rbx + PyMemoryViewObject.mv_itemsize]
    test r8, r8
    jz .mfm_d1_have_shape
    mov rax, [rbx + PyMemoryViewObject.mv_len]
    xor edx, edx
    div r8
    mov rcx, rax
.mfm_d1_have_shape:
    mov [rbx + PyMemoryViewObject.mv_small_shape], rcx
    lea rax, [rbx + PyMemoryViewObject.mv_small_shape]
    mov [rbx + PyMemoryViewObject.mv_shape], rax

    mov rax, [rsi + Py_buffer.strides]
    test rax, rax
    jz .mfm_d1_def_stride
    mov rcx, [rax]
    jmp .mfm_d1_have_stride
.mfm_d1_def_stride:
    mov rcx, [rbx + PyMemoryViewObject.mv_itemsize]
.mfm_d1_have_stride:
    mov [rbx + PyMemoryViewObject.mv_small_stride], rcx
    lea rax, [rbx + PyMemoryViewObject.mv_small_stride]
    mov [rbx + PyMemoryViewObject.mv_strides], rax

    ; Compute 1D item stride = strides[0] / itemsize
    mov eax, 1
    mov r8, [rbx + PyMemoryViewObject.mv_itemsize]
    test r8, r8
    jz .mfm_d1_stride_ok
    mov rax, rcx
    cqo
    idiv r8
.mfm_d1_stride_ok:
    mov [rbx + PyMemoryViewObject.mv_stride], rax

.mfm_attach:
    mov rdi, rbx
    call memoryview_compute_contig
    ; If ndim > 1 and not C-contiguous, keep mv_stride = 0 for legacy checks
    cmp qword [rbx + PyMemoryViewObject.mv_ndim], 1
    jle .mfm_bind_mbuf
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jnz .mfm_bind_mbuf
    mov qword [rbx + PyMemoryViewObject.mv_stride], 0

.mfm_bind_mbuf:
    mov rdi, [rbp - MFM_MBUF]
%ifdef HELGRIND
    lea rax, [rdi + PyManagedBufferObject.mb_exports]
    HG_DISABLE_CHECKING rax, 8
%endif
    lock inc qword [rdi + PyManagedBufferObject.mb_exports]
    INCREF rdi
    mov [rbx + PyMemoryViewObject.mv_mbuf], rdi
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC memoryview_from_mbuf

;; ============================================================================
;; memoryview_alloc_shared(rdi = src PyMemoryViewObject*) -> new mv or 0
;; Fails: 0
;; Creates a new memoryview sharing src's PyManagedBufferObject and metadata.
;; Refuses restricted or released views.
;; ============================================================================
MAS_SRC      equ 8
MAS_NEW      equ 16
MAS_OWNS_FMT equ 24
MAS_FMT_LEN  equ 32
MAS_FRAME    equ 40             ; + 1 push (rbx) = 48, 16-aligned
global memoryview_alloc_shared
DEF_FUNC memoryview_alloc_shared, MAS_FRAME
    push rbx
    mov [rbp - MAS_SRC], rdi
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_RESTRICTED
    jnz .mas_restricted
    MV_LIVE_OR rdi, .mas_released

    mov edi, PyMemoryViewObject_size
    lea rsi, [rel memoryview_type]
    call gc_alloc
    mov rbx, rax
    mov [rbp - MAS_NEW], rbx
    mov qword [rbx + PyMemoryViewObject.mv_mbuf], 0
    mov qword [rbx + PyMemoryViewObject.mv_exports], 0
    mov qword [rbx + PyMemoryViewObject.mv_hash], -1
    mov qword [rbx + PyMemoryViewObject.mv_shape], 0
    mov qword [rbx + PyMemoryViewObject.mv_strides], 0

    mov rdi, [rbp - MAS_SRC]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .mas_unlock_released
    mov rcx, [rdi + PyMemoryViewObject.mv_mbuf]
    mov rax, [rdi + PyMemoryViewObject.mv_buf]
    mov [rbx + PyMemoryViewObject.mv_buf], rax
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    mov [rbx + PyMemoryViewObject.mv_len], rax
    mov rax, [rdi + PyMemoryViewObject.mv_itemsize]
    mov [rbx + PyMemoryViewObject.mv_itemsize], rax
    mov rax, [rdi + PyMemoryViewObject.mv_format]
    mov [rbx + PyMemoryViewObject.mv_format], rax
    mov rax, [rdi + PyMemoryViewObject.mv_readonly]
    mov [rbx + PyMemoryViewObject.mv_readonly], rax
    mov rax, [rdi + PyMemoryViewObject.mv_stride]
    mov [rbx + PyMemoryViewObject.mv_stride], rax
    mov rax, [rdi + PyMemoryViewObject.mv_ndim]
    mov [rbx + PyMemoryViewObject.mv_ndim], rax
    mov rax, [rdi + PyMemoryViewObject.mv_flags]
    mov rdx, rax
    and rdx, MV_FLAG_OWNS_FORMAT
    mov [rbp - MAS_OWNS_FMT], rdx
    and rax, ~(MV_FLAG_RESTRICTED | MV_FLAG_OWNS_ARRAYS | MV_FLAG_OWNS_FORMAT)
    mov [rbx + PyMemoryViewObject.mv_flags], rax
    mov [rbx + PyMemoryViewObject.mv_mbuf], rcx
    INCREF rcx
%ifdef HELGRIND
    lea rax, [rcx + PyManagedBufferObject.mb_exports]
    HG_DISABLE_CHECKING rax, 8
%endif
    lock inc qword [rcx + PyManagedBufferObject.mb_exports]
    mov r8, [rdi + PyMemoryViewObject.mv_shape]
    mov r9, [rdi + PyMemoryViewObject.mv_strides]
    OBJ_UNLOCK rdi

    mov rcx, [rbx + PyMemoryViewObject.mv_ndim]
    test rcx, rcx
    jz .mas_track
    cmp rcx, 1
    jne .mas_copy_nd
    mov rax, [r8]
    mov [rbx + PyMemoryViewObject.mv_small_shape], rax
    lea rax, [rbx + PyMemoryViewObject.mv_small_shape]
    mov [rbx + PyMemoryViewObject.mv_shape], rax
    mov rax, [r9]
    mov [rbx + PyMemoryViewObject.mv_small_stride], rax
    lea rax, [rbx + PyMemoryViewObject.mv_small_stride]
    mov [rbx + PyMemoryViewObject.mv_strides], rax
    jmp .mas_track
.mas_copy_nd:
    push r8
    push r9
    mov rdi, rcx
    shl rdi, 4
    call ap_malloc
    pop r9
    pop r8
    mov [rbx + PyMemoryViewObject.mv_shape], rax
    mov rcx, [rbx + PyMemoryViewObject.mv_ndim]
    lea rdx, [rax + rcx*8]
    mov [rbx + PyMemoryViewObject.mv_strides], rdx
    or qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_ARRAYS
    push r9
    sub rsp, 8
    mov rdi, rax
    mov rsi, r8
    mov rdx, rcx
    shl rdx, 3
    call ap_memcpy
    add rsp, 8
    pop rsi
    mov rdi, [rbx + PyMemoryViewObject.mv_strides]
    mov rdx, [rbx + PyMemoryViewObject.mv_ndim]
    shl rdx, 3
    call ap_memcpy
.mas_track:
    cmp qword [rbp - MAS_OWNS_FMT], 0
    je .mas_do_track
    mov rdi, [rbx + PyMemoryViewObject.mv_format]
    test rdi, rdi
    jz .mas_do_track
    extern ap_strlen
    call ap_strlen
    inc rax
    mov [rbp - MAS_FMT_LEN], rax
    mov rdi, rax
    call ap_malloc
    mov rsi, [rbx + PyMemoryViewObject.mv_format]
    mov [rbx + PyMemoryViewObject.mv_format], rax
    or qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_FORMAT
    mov rdi, rax
    mov rdx, [rbp - MAS_FMT_LEN]
    call ap_memcpy
.mas_do_track:
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
.mas_unlock_released:
    OBJ_UNLOCK rdi
    mov rdi, rbx
    call gc_dealloc
.mas_released:
    call memoryview_set_released
    RET_NULL
    pop rbx
    leave
    ret
.mas_restricted:
    SET_EXC exc_ValueError_type, "cannot create new view on restricted memoryview"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC memoryview_alloc_shared

;; ============================================================================
;; memoryview_from_object(rdi = obj Value) -> PyMemoryViewObject* or 0
;; Fails: 0
;; ============================================================================
MFO_MV_OBJ   equ 8
MFO_MV_FRAME equ 24             ; + 1 push (rbx) = 32, 16-aligned
global memoryview_from_object
DEF_FUNC memoryview_from_object, MFO_MV_FRAME
    push rbx
    mov [rbp - MFO_MV_OBJ], rdi
    V_TEST_PTR rdi, rax
    ja .mfo_not_buf
    IS_OBJ_TYPE rdi, memoryview_type
    je .mfo_from_mv

    call PyObject_CheckBuffer
    test eax, eax
    jz .mfo_not_buf
    mov rdi, [rbp - MFO_MV_OBJ]
    mov esi, PyBUF_FULL_RO
    call mbuf_from_object
    ERR_NULL .mfo_fail
    mov rbx, rax
    mov rdi, rbx
    call memoryview_from_mbuf   ; err: result returned directly after mbuf decref
    mov rdi, rbx
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.mfo_from_mv:
    call memoryview_alloc_shared ; err: result returned directly to caller
    pop rbx
    leave
    ret
.mfo_not_buf:
    mov rsi, [rbp - MFO_MV_OBJ]
    CSTRING rdi, `memoryview: a bytes-like object is required, not '\x01'`
    extern set_type_error_with_name
    call set_type_error_with_name
.mfo_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC memoryview_from_object

;; ============================================================================
;; memoryview_from_buffer_restricted(rdi = Py_buffer*) -> PyMemoryViewObject* or 0
;; Fails: 0
;; ============================================================================
global memoryview_from_buffer_restricted
DEF_FUNC memoryview_from_buffer_restricted, 8 ; + 1 push = 16, 16-aligned
    push rbx
    call mbuf_from_raw_view
    mov rbx, rax
    mov rdi, rbx
    call memoryview_from_mbuf   ; err: checked via test rax, rax below
    ERR_NULL .mfr_drop
    or qword [rax + PyMemoryViewObject.mv_flags], MV_FLAG_RESTRICTED
.mfr_drop:
    push rax
    sub rsp, 8
    mov rdi, rbx
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
END_FUNC memoryview_from_buffer_restricted

;; ============================================================================
;; memoryview_type_call(type, args, nargs) -> PyMemoryViewObject* or 0
;; Fails: 0
;; Supports memoryview(object) and memoryview(object=...).
;; ============================================================================
MVTC_ARGS  equ 8
MVTC_KW0   equ 16
MVTC_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
global memoryview_type_call
DEF_FUNC memoryview_type_call, MVTC_FRAME
    mov [rbp - MVTC_ARGS], rsi
    mov qword [rbp - MVTC_KW0], 0
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel mv_init_kwnames]
    lea rcx, [rbp - MVTC_KW0]
    lea r8, [rel mv_fn_init]
    extern math_bind_kw_named
    call math_bind_kw_named
    ERR_M1 .mv_fail
    cmp rax, 1
    ja .mv_too_many
    test rax, rax
    jz .mv_chk_kw
    cmp qword [rbp - MVTC_KW0], 0
    jne .mv_dup_kw
    mov rcx, [rbp - MVTC_ARGS]
    mov rdi, [rcx]
    jmp .mv_do_call
.mv_chk_kw:
    mov rdi, [rbp - MVTC_KW0]
    test rdi, rdi
    jz .mv_missing
.mv_do_call:
    call memoryview_from_object ; err: result returned directly to caller
    leave
    ret
.mv_missing:
    SET_EXC exc_TypeError_type, "memoryview() missing required argument 'object' (pos 1)"
    jmp .mv_fail
.mv_dup_kw:
    SET_EXC exc_TypeError_type, "argument for memoryview() given by name and position"
    jmp .mv_fail
.mv_too_many:
    mov rsi, rax
    CSTRING rdx, " given)"
    CSTRING rdi, "memoryview() takes at most 1 argument ("
    extern set_type_error_counted
    call set_type_error_counted
.mv_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_type_call

;; ============================================================================
;; memoryview_bf_getbuffer(rdi = mv, rsi = Py_buffer*, edx = flags)
;;   -> eax = 0 ok, -1 err
;; Fails: -1
;; ============================================================================
MVB_SELF  equ 8
MVB_VIEW  equ 16
MVB_FLAGS equ 24
MVB_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global memoryview_bf_getbuffer
DEF_FUNC memoryview_bf_getbuffer, MVB_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - MVB_SELF], rdi
    mov [rbp - MVB_VIEW], rsi
    mov [rbp - MVB_FLAGS], edx

    MV_LIVE_OR rbx, .mvb_released
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_RESTRICTED
    jnz .mvb_restricted

    ; Writable check
    test edx, PyBUF_WRITABLE
    jz .mvb_chk_contig
    cmp qword [rbx + PyMemoryViewObject.mv_readonly], 0
    jne .mvb_not_writable

.mvb_chk_contig:
    mov eax, edx
    and eax, PyBUF_C_CONTIGUOUS
    cmp eax, PyBUF_C_CONTIGUOUS
    je .mvb_need_c
    mov eax, edx
    and eax, PyBUF_F_CONTIGUOUS
    cmp eax, PyBUF_F_CONTIGUOUS
    je .mvb_need_f
    mov eax, edx
    and eax, PyBUF_ANY_CONTIGUOUS
    cmp eax, PyBUF_ANY_CONTIGUOUS
    je .mvb_need_any
    mov eax, edx
    and eax, PyBUF_STRIDES
    cmp eax, PyBUF_STRIDES
    je .mvb_fill
.mvb_need_c:
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jnz .mvb_fill
    SET_EXC exc_BufferError_type, "memoryview: underlying buffer is not C-contiguous"
    jmp .mvb_err
.mvb_need_f:
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_F_CONTIG
    jnz .mvb_fill
    SET_EXC exc_BufferError_type, "memoryview: underlying buffer is not Fortran contiguous"
    jmp .mvb_err
.mvb_need_any:
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_ANY_CONTIG
    jnz .mvb_fill
    SET_EXC exc_BufferError_type, "memoryview: underlying buffer is not contiguous"
    jmp .mvb_err

.mvb_fill:
    ; PyBUF_SIMPLE / PyBUF_WRITABLE without PyBUF_ND cannot combine with PyBUF_FORMAT
    test edx, PyBUF_ND
    jnz .mvb_flags_ok
    test edx, PyBUF_FORMAT
    jnz .mvb_fmt_without_nd
.mvb_flags_ok:
    OBJ_LOCK rbx
    MV_LIVE_OR rbx, .mvb_unlock_released
    inc qword [rbx + PyMemoryViewObject.mv_exports]
    OBJ_UNLOCK rbx

    mov rdi, [rbp - MVB_VIEW]
    mov edx, [rbp - MVB_FLAGS]
    mov rax, [rbx + PyMemoryViewObject.mv_buf]
    mov [rdi + Py_buffer.buf], rax
    mov [rdi + Py_buffer.obj], rbx
    mov rax, [rbx + PyMemoryViewObject.mv_len]
    mov [rdi + Py_buffer.len], rax
    mov rax, [rbx + PyMemoryViewObject.mv_itemsize]
    mov [rdi + Py_buffer.itemsize], rax
    mov eax, dword [rbx + PyMemoryViewObject.mv_readonly]
    mov [rdi + Py_buffer.readonly], eax
    mov eax, dword [rbx + PyMemoryViewObject.mv_ndim]
    mov [rdi + Py_buffer.ndim], eax
    mov qword [rdi + Py_buffer.suboffsets], 0
    mov qword [rdi + Py_buffer.internal], 0

    xor eax, eax
    test edx, PyBUF_FORMAT
    jz .mvb_set_fmt
    mov rax, [rbx + PyMemoryViewObject.mv_format]
.mvb_set_fmt:
    mov [rdi + Py_buffer.format], rax

    xor eax, eax
    test edx, PyBUF_ND
    jnz .mvb_have_nd
    ; Without PyBUF_ND, expose a flat 1-D view (shape = NULL, ndim = 1)
    mov dword [rdi + Py_buffer.ndim], 1
    jmp .mvb_set_shape
.mvb_have_nd:
    mov rax, [rbx + PyMemoryViewObject.mv_shape]
.mvb_set_shape:
    mov [rdi + Py_buffer.shape], rax

    xor eax, eax
    mov ecx, edx
    and ecx, PyBUF_STRIDES
    cmp ecx, PyBUF_STRIDES
    jne .mvb_set_strides
    mov rax, [rbx + PyMemoryViewObject.mv_strides]
.mvb_set_strides:
    mov [rdi + Py_buffer.strides], rax

    INCREF rbx
    xor eax, eax
    pop rbx
    leave
    ret

.mvb_fmt_without_nd:
    SET_EXC exc_BufferError_type, "memoryview: cannot cast to unsigned bytes if the format flag is present"
    jmp .mvb_err
.mvb_unlock_released:
    OBJ_UNLOCK rbx
.mvb_released:
    call memoryview_set_released
    jmp .mvb_err
.mvb_restricted:
    SET_EXC exc_ValueError_type, "cannot create new view on restricted memoryview"
    jmp .mvb_err
.mvb_not_writable:
    SET_EXC exc_BufferError_type, "memoryview: underlying buffer is not writable"
.mvb_err:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC memoryview_bf_getbuffer

;; ============================================================================
;; memoryview_bf_releasebuffer(rdi = mv, rsi = Py_buffer*) -> void
;; ============================================================================
global memoryview_bf_releasebuffer
DEF_FUNC memoryview_bf_releasebuffer, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    cmp qword [rbx + PyMemoryViewObject.mv_exports], 0
    jle .mvbr_done
    dec qword [rbx + PyMemoryViewObject.mv_exports]
.mvbr_done:
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
END_FUNC memoryview_bf_releasebuffer

;; ============================================================================
;; memoryview_release_internal(rdi = mv) -> eax = 0 ok, -1 err
;; Fails: -1
;; ============================================================================
MVRI_BUF   equ 64
MVRI_ALLOC equ 72               ; + 1 push (rbx) = 80, 16-aligned
global memoryview_release_internal
DEF_FUNC memoryview_release_internal, MVRI_ALLOC
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .mvri_unlock_ok
    mov rcx, [rbx + PyMemoryViewObject.mv_exports]
    test rcx, rcx
    jnz .mvri_unlock_exported
    or qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    mov qword [rbx + PyMemoryViewObject.mv_buf], MV_RELEASED
    mov rax, [rbx + PyMemoryViewObject.mv_mbuf]
    mov qword [rbx + PyMemoryViewObject.mv_mbuf], 0
    OBJ_UNLOCK rbx
    test rax, rax
    jz .mvri_ok
    mov rbx, rax                ; mbuf
%ifdef HELGRIND
    lea rax, [rbx + PyManagedBufferObject.mb_exports]
    HG_DISABLE_CHECKING rax, 8
    HG_HAPPENS_BEFORE rbx
%endif
    mov rcx, -1
    lock xadd [rbx + PyManagedBufferObject.mb_exports], rcx
    dec rcx
    test rcx, rcx
    jg .mvri_drop_mbuf
    HG_HAPPENS_AFTER rbx
    HG_HAPPENS_FORGET rbx
    mov rdi, rbx
    call mbuf_release
.mvri_drop_mbuf:
    mov rdi, rbx
    call obj_decref
.mvri_ok:
    xor eax, eax
    pop rbx
    leave
    ret
.mvri_unlock_ok:
    OBJ_UNLOCK rbx
    xor eax, eax
    pop rbx
    leave
    ret
.mvri_unlock_exported:
    OBJ_UNLOCK rbx
    lea rdi, [rbp - MVRI_BUF]
    mov esi, MVRI_BUF
    CSTRING rdx, "memoryview has %ld exported buffer%s"
    CSTRING r8, ""
    CSTRING r9, "s"
    cmp rcx, 1
    cmovne r8, r9
    xor eax, eax
    extern snprintf
    call snprintf wrt ..plt
    lea rsi, [rbp - MVRI_BUF]
    lea rdi, [rel exc_BufferError_type]
    call set_exception
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC memoryview_release_internal

;; ============================================================================
;; GC traverse / clear / dealloc for memoryview
;; ============================================================================
;; memoryview_traverse(rdi = PyMemoryViewObject*, r14 = visitproc) -> void
DEF_FUNC_LOCAL memoryview_traverse, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyMemoryViewObject.mv_mbuf]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC memoryview_traverse

;; memoryview_clear(rdi = PyMemoryViewObject*) -> void
DEF_FUNC_LOCAL memoryview_clear, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    cmp qword [rbx + PyMemoryViewObject.mv_exports], 0
    jne .mvc_clr_done
    call memoryview_release_internal ; err: exports==0 cannot fail
.mvc_clr_done:
    pop rbx
    leave
    ret
END_FUNC memoryview_clear

;; memoryview_dealloc_proper(rdi = PyMemoryViewObject*) -> void
DEF_FUNC memoryview_dealloc_proper, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call memoryview_release_internal ; err: dealloc refcount==0 has no exports
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_ARRAYS
    jz .mvd_free_fmt
    mov rdi, [rbx + PyMemoryViewObject.mv_shape]
    test rdi, rdi
    jz .mvd_free_fmt
    mov qword [rbx + PyMemoryViewObject.mv_shape], 0
    mov qword [rbx + PyMemoryViewObject.mv_strides], 0
    call ap_free
.mvd_free_fmt:
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_FORMAT
    jz .mvd_free
    mov rdi, [rbx + PyMemoryViewObject.mv_format]
    test rdi, rdi
    jz .mvd_free
    mov qword [rbx + PyMemoryViewObject.mv_format], 0
    call ap_free
.mvd_free:
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC memoryview_dealloc_proper

;; memoryview_set_released() -> rax = 0, always, with the ValueError pending
global memoryview_set_released
DEF_FUNC memoryview_set_released
    SET_EXC exc_ValueError_type, "operation forbidden on released memoryview object"
    xor eax, eax
    leave
    ret
END_FUNC memoryview_set_released

;; ============================================================================
;; mv_native_fmtchar(rdi = format cstr) -> eax = format char, or 0 if unsupported
;; ABI: leaf
;; Clobbers: rax, rcx, rdx
;; ============================================================================
global mv_native_fmtchar
DEF_FUNC_BARE mv_native_fmtchar
    xor eax, eax
    test rdi, rdi
    jz .mnf_done
    mov rdx, rdi
    cmp byte [rdx], '@'
    jne .mnf_char
    inc rdx
.mnf_char:
    movzx ecx, byte [rdx]
    test cl, cl
    jz .mnf_done
    cmp byte [rdx + 1], 0
    jne .mnf_done
    lea rdx, [rel mv_format_table]
.mnf_scan:
    movzx eax, byte [rdx]
    test al, al
    jz .mnf_done
    cmp al, cl
    je .mnf_done
    add rdx, 16
    jmp .mnf_scan
.mnf_done:
    ret
END_FUNC mv_native_fmtchar

;; ============================================================================
;; memoryview_item_value(rdi = self, rsi = item index) -> rax = Value
;; Fails: 0
;; memoryview_decode_ptr(rdi = self, rsi = byte ptr) -> rax = Value
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE memoryview_item_value
    MV_ITEM_ADDR rsi, rdi, rsi, r8
    jmp memoryview_decode_ptr
END_FUNC memoryview_item_value

;; memoryview_decode_ptr(rdi = self, rsi = byte ptr) -> rax = Value
;; Fails: 0
MIV_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
global memoryview_decode_ptr
DEF_FUNC memoryview_decode_ptr, MIV_FRAME
    mov r9, [rdi + PyMemoryViewObject.mv_itemsize]
    test r9, r9
    jz .miv_zero
    mov rdi, [rdi + PyMemoryViewObject.mv_format]
    call mv_native_fmtchar
    test eax, eax
    jz .miv_unsupported
    mov ecx, eax
    mov rax, rsi

    cmp cl, 'e'
    je .miv_f16
    cmp cl, 'f'
    je .miv_f32
    cmp cl, 'd'
    je .miv_f64
    cmp cl, '?'
    je .miv_bool
    cmp cl, 'c'
    je .miv_char

    cmp cl, 'a'
    jb .miv_unsigned

    ; Signed.
    cmp r9, 1
    je .miv_s1
    cmp r9, 2
    je .miv_s2
    cmp r9, 4
    je .miv_s4
    mov rax, [rax]
    jmp .miv_int
.miv_s1:
    movsx rax, byte [rax]
    jmp .miv_int
.miv_s2:
    movsx rax, word [rax]
    jmp .miv_int
.miv_s4:
    movsxd rax, dword [rax]
    jmp .miv_int

.miv_unsigned:
    cmp r9, 1
    je .miv_u1
    cmp r9, 2
    je .miv_u2
    cmp r9, 4
    je .miv_u4
    ; Eight bytes unsigned is the one width that does not fit an i64: a Q of
    ; all-ones is 18446744073709551615, not -1, and packing it as signed would
    ; be a wrong ANSWER rather than an overflow.
    mov rax, [rax]
    test rax, rax
    js .miv_big
    jmp .miv_int
.miv_u1:
    movzx eax, byte [rax]
    jmp .miv_int
.miv_u2:
    movzx eax, word [rax]
    jmp .miv_int
.miv_u4:
    mov eax, [rax]                      ; a 32-bit load zero-extends

.miv_int:
    V_PACK_I64 rax, rcx
    leave
    ret

.miv_zero:
    xor eax, eax
    jmp .miv_int

.miv_big:
    mov rdi, rax
    call mv_value_from_u64
    leave
    ret

.miv_f16:
    movzx edi, word [rax]
    call mv_f16_to_f64
    V_FROM_F64 rax, rcx
    leave
    ret

.miv_f32:
    movss xmm0, [rax]
    cvtss2sd xmm0, xmm0
    movq rax, xmm0
    V_FROM_F64 rax, rcx
    leave
    ret

.miv_f64:
    mov rax, [rax]
    V_FROM_F64 rax, rcx
    leave
    ret

.miv_bool:
    movzx eax, byte [rax]
    test eax, eax
    jz .miv_false
    RET_TRUE
    leave
    ret
.miv_false:
    RET_FALSE
    leave
    ret

.miv_char:
    ; CPython's 'c' is a one-byte BYTES, not an int.
    mov rdi, rax                        ; the item's own address
    mov esi, 1
    call bytes_from_data
    leave
    ret
.miv_unsupported:
    SET_EXC exc_NotImplementedError_type, "memoryview: format not supported"
    RET_NULL
    leave
    ret
END_FUNC memoryview_decode_ptr

;; ============================================================================
;; mv_value_from_u64(rdi = an unsigned 64-bit value with its top bit set)
;;   -> rax = the value as a Value
;;
;; The magnitude is at least 2**63, so it is a 1-limb positive heap integer.
;; ============================================================================
DEF_FUNC_BARE_LOCAL mv_value_from_u64
    xor esi, esi
    xor edx, edx
    extern int_from_sm2
    jmp int_from_sm2
END_FUNC mv_value_from_u64

;; ============================================================================
;; memoryview_hash(rdi = self) -> rax = the hash
;;
;; A view over a READ-ONLY buffer hashes as the bytes it holds, which is what
;; makes one usable as a dict key without copying; one over a writable buffer
;; cannot, because the value would change under the table.  This answered
;; "unhashable type: 'memoryview'" for both, which is neither.
;; ============================================================================
;; memoryview_hash(rdi = self) -> rax = the hash
;; Fails: -1
DEF_FUNC_LOCAL memoryview_hash, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    ; A cached hash survives release(), matching CPython's memory_hash.
    mov rax, [rbx + PyMemoryViewObject.mv_hash]
    cmp rax, -1
    jne .mvh_ret
    MV_LIVE_OR rbx, .mvh_released
    cmp qword [rbx + PyMemoryViewObject.mv_readonly], 0
    je .mvh_writable
    ; CPython restricts hashing to the byte-shaped formats, and it is not
    ; fussiness: the hash is over the raw bytes, so two views that compare
    ; EQUAL under a wider format -- which compares items -- would have to hash
    ; the same, and over the raw bytes they need not.
    mov rdi, [rbx + PyMemoryViewObject.mv_format]
    call mv_native_fmtchar
    cmp al, 'B'
    je .mvh_ok
    cmp al, 'b'
    je .mvh_ok
    cmp al, 'c'
    jne .mvh_badfmt
.mvh_ok:
    mov rdi, rbx
    call memoryview_as_bytes
    ERR_NULL .mvh_fail
    push rax
    sub rsp, 8
    mov rdi, rax
    extern bytes_hash
    call bytes_hash
    mov rcx, rax
    add rsp, 8
    pop rdi
    push rcx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    mov [rbx + PyMemoryViewObject.mv_hash], rax
.mvh_ret:
    pop rbx
    leave
    ret
.mvh_badfmt:
    FAIL exc_ValueError_type, \
        "memoryview: hashing is restricted to formats 'B', 'b' or 'c'", .mvh_fail
.mvh_writable:
    FAIL exc_ValueError_type, "cannot hash writable memoryview object", .mvh_fail
.mvh_released:
    call memoryview_set_released
.mvh_fail:
    mov rax, -1                 ; tp_hash: -1 with the exception pending
    pop rbx
    leave
    ret
END_FUNC memoryview_hash

;; ============================================================================
;; memoryview_as_bytes(rdi = self) -> rax = a new bytes with the view's items
;; laid out contiguously, or 0.  What tobytes(), hex() and every comparison
;; need, and the only way a strided view can hand its contents to anything
;; that reads a pointer and a length.
;; ============================================================================
global memoryview_as_bytes
;; memoryview_as_bytes(rdi = self) -> rax = a new bytes
;; Fails: 0
;; for a released view.
DEF_FUNC memoryview_as_bytes
    mov sil, 'C'
    extern memoryview_nd_tobytes
    call memoryview_nd_tobytes  ; err: result propagated directly
    leave
    ret
END_FUNC memoryview_as_bytes

;; ============================================================================
;; memoryview_richcompare(rdi = left Value, rsi = right Value, edx = op) -> rax, rdx = result or 0
;;
;; bytes_compare over the shared (pointer, length) reader is the whole of it
;; for a contiguous view.  A strided one has no pointer to give, so it is
;; copied out first -- either side may be one, since a comparison between two
;; views reaches here twice.
;; ============================================================================
;; memoryview_richcompare(rdi = left, rsi = right, edx = op) -> rax = bool Value or 0
;; Fails: 0?
;; Returns 0 with no exception pending for NotImplemented (ordering ops or
;; non-buffer right operand).
DEF_FUNC_LOCAL memoryview_richcompare
    ; Memoryviews only support == and !=; ordering ops return NotImplemented.
    cmp edx, PY_EQ
    je .mrc_eqne
    cmp edx, PY_NE
    je .mrc_eqne
    RET_NULL
    leave
    ret
.mrc_eqne:
    ; Ensure rdi is a memoryview (caller may pass non-mv on left via reflected op).
    V_TEST_PTR rdi, rax
    ja .mrc_swap
    IS_OBJ_TYPE rdi, memoryview_type
    je .mrc_have_mv
.mrc_swap:
    xchg rdi, rsi
.mrc_have_mv:
    ; Fast path: live 1-D C-contiguous 'B' memoryview against bytes, bytearray,
    ; or another live 1-D C-contiguous 'B' memoryview -> raw bytes_compare.
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .mrc_general
    cmp qword [rdi + PyMemoryViewObject.mv_ndim], 1
    jne .mrc_general
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jz .mrc_general
    mov rax, [rdi + PyMemoryViewObject.mv_format]
    test rax, rax
    jz .mrc_general
    cmp byte [rax], 'B'
    jne .mrc_general
    cmp byte [rax + 1], 0
    jne .mrc_general

    V_TEST_PTR rsi, rax
    ja .mrc_general
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    je .mrc_bytes_cmp
    IS_TYPE rax, bytearray_type
    je .mrc_bytes_cmp
    IS_TYPE rax, memoryview_type
    jne .mrc_general
    test qword [rsi + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .mrc_general
    cmp qword [rsi + PyMemoryViewObject.mv_ndim], 1
    jne .mrc_general
    test qword [rsi + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jz .mrc_general
    mov rax, [rsi + PyMemoryViewObject.mv_format]
    test rax, rax
    jz .mrc_general
    cmp byte [rax], 'B'
    jne .mrc_general
    cmp byte [rax + 1], 0
    jne .mrc_general
.mrc_bytes_cmp:
    call bytes_compare          ; err: result propagated directly
    leave
    ret
.mrc_general:
    extern memoryview_nd_eq
    call memoryview_nd_eq       ; err: result propagated directly
    leave
    ret
END_FUNC memoryview_richcompare


;; ============================================================================
;; memoryview_getattr(rdi = self, rsi = name str) -> rax = Value, or NULL
;;
;; tp_getattr was 0, so a memoryview had no attributes and no methods at all.
;; _pyio reads nbytes and readonly, calls tobytes and cast, and uses `with
;; memoryview(b) as view:` around every readinto.
;;
;; NULL for an unknown name rather than a raise, so op_load_attr falls through
;; to the MRO's tp_dicts -- the contract every other tp_getattr keeps.
;; ============================================================================
MVG_SELF  equ 8
MVG_NAME  equ 16
MVG_FRAME equ 32            ; + 0 pushes = 32

%macro MVG_NAME_IS 2            ; %1 = the C string, %2 = the label
    mov rdi, [rbp - MVG_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, %1
    call str_data_cmp
    test eax, eax
    jz %2
%endmacro

;; memoryview_getattr(rdi = self, rsi = name str) -> rax = Value, or NULL
;; Fails: 0?
;; A released view refuses every attribute that reads through it.
DEF_FUNC memoryview_getattr, MVG_FRAME
    mov [rbp - MVG_SELF], rdi
    mov [rbp - MVG_NAME], rsi

    MVG_NAME_IS "nbytes",       .mvg_nbytes
    MVG_NAME_IS "itemsize",     .mvg_itemsize
    MVG_NAME_IS "format",       .mvg_format
    MVG_NAME_IS "readonly",     .mvg_readonly
    MVG_NAME_IS "obj",          .mvg_obj
    MVG_NAME_IS "ndim",         .mvg_ndim
    MVG_NAME_IS "shape",        .mvg_shape
    MVG_NAME_IS "strides",      .mvg_strides
    MVG_NAME_IS "suboffsets",   .mvg_suboffsets
    ; Contiguous unless the view has a non-unit stride (e.g. `mv[::2]` or
    ; `mv[::-1]`).
    MVG_NAME_IS "c_contiguous", .mvg_c_contig
    MVG_NAME_IS "f_contiguous", .mvg_f_contig
    MVG_NAME_IS "contiguous",   .mvg_contiguous

    ; Not an attribute of ours: the methods live in tp_dict.
    RET_NULL
    leave
    ret

.mvg_c_contig:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jnz .mvg_true
    RET_FALSE
    leave
    ret

.mvg_f_contig:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_F_CONTIG
    jnz .mvg_true
    RET_FALSE
    leave
    ret

.mvg_contiguous:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_ANY_CONTIG
    jnz .mvg_true
    RET_FALSE
    leave
    ret

.mvg_nbytes:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    mov rdi, [rbp - MVG_SELF]
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    jmp .mvg_int

.mvg_itemsize:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    mov rdi, [rbp - MVG_SELF]
    mov rax, [rdi + PyMemoryViewObject.mv_itemsize]
    jmp .mvg_int

.mvg_ndim:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    mov rax, [rdi + PyMemoryViewObject.mv_ndim]
.mvg_int:
    V_PACK_I64 rax, rcx
    leave
    ret

.mvg_format:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    mov rdi, [rbp - MVG_SELF]
    mov rdi, [rdi + PyMemoryViewObject.mv_format]
    call str_from_cstr_heap
    leave
    ret

.mvg_readonly:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    mov rdi, [rbp - MVG_SELF]
    cmp qword [rdi + PyMemoryViewObject.mv_readonly], 0
    jne .mvg_true
    lea rax, [rel bool_false]
    jmp .mvg_bool_out
.mvg_true:
    lea rax, [rel bool_true]
.mvg_bool_out:
    INCREF rax
    leave
    ret

.mvg_obj:
    mov rdi, [rbp - MVG_SELF]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .mvg_unlock_released
    mov rcx, [rdi + PyMemoryViewObject.mv_mbuf]
    mov rax, [rcx + PyManagedBufferObject.mb_master + Py_buffer.obj]
    test rax, rax
    jz .mvg_unlock_none
    ; Unwrap PEP 688 _buffer_wrapper so .obj returns the original exporter
    lea rdx, [rel bufferwrapper_type]
    cmp [rax + PyObject.ob_type], rdx
    jne .mvg_obj_inc
    mov rax, [rax + PyBufferWrapperObject.bw_obj]
    test rax, rax
    jz .mvg_unlock_none
.mvg_obj_inc:
    INCREF rax
    OBJ_UNLOCK rdi
    leave
    ret
.mvg_unlock_none:
    OBJ_UNLOCK rdi
.mvg_none:
    LOAD_NONE rax
    leave
    ret
.mvg_unlock_released:
    OBJ_UNLOCK rdi
    jmp .mvg_released

.mvg_shape:
    mov rdi, [rbp - MVG_SELF]
    extern memoryview_nd_shape_tuple
    call memoryview_nd_shape_tuple ; err: result propagated directly
    leave
    ret

.mvg_strides:
    mov rdi, [rbp - MVG_SELF]
    extern memoryview_nd_strides_tuple
    call memoryview_nd_strides_tuple ; err: result propagated directly
    leave
    ret

.mvg_released:
    call memoryview_set_released
    RET_NULL
    leave
    ret

.mvg_suboffsets:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    xor edi, edi
    call tuple_new
    leave
    ret
END_FUNC memoryview_getattr

;; ============================================================================
;; memoryview_repr(rdi = self) -> a str
;;
;; tp_repr was 0, so printing one reached obj_repr's fallback and raised
;; "build_string expects str".
;; ============================================================================
DEF_FUNC_LOCAL memoryview_repr
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .mvr_released
    CSTRING rdi, "<memory>"
    call str_from_cstr_heap
    leave
    ret
.mvr_released:
    CSTRING rdi, "<released memory>"
    call str_from_cstr_heap
    leave
    ret
END_FUNC memoryview_repr

;; ============================================================================
;; The methods.  Each takes (rdi = args Value[], rsi = nargs), args[0] = self.
;; ============================================================================
MVM_SELF  equ 8
MVM_ARG   equ 16
MVM_TMP   equ 24
MVM_FRAME equ 32            ; + 0 pushes = 32

;; memoryview.tobytes(order='C'): (rdi = args, rsi = nargs) -> rax = a new bytes
;; Fails: 0
DEF_FUNC memoryview_method_tobytes, MVM_FRAME
    test rsi, rsi
    jz .mvt_argerr
    mov rax, [rdi]
    mov [rbp - MVM_SELF], rax
    lea rax, [rdi + ARG1]
    mov [rbp - MVM_ARG], rax
    mov qword [rbp - MVM_TMP], 0
    mov rdi, rax
    dec rsi
    lea rdx, [rel mv_tobytes_kwnames]
    lea rcx, [rbp - MVM_TMP]
    lea r8, [rel mv_fn_tobytes]
    call math_bind_kw_named
    ERR_M1 .mvt_fail
    cmp rax, 1
    ja .mvt_argerr
    test rax, rax
    jz .mvt_chk_order
    cmp qword [rbp - MVM_TMP], 0
    jne .mvt_argerr
    mov rcx, [rbp - MVM_ARG]
    mov rax, [rcx]
    mov [rbp - MVM_TMP], rax
.mvt_chk_order:
    mov rcx, [rbp - MVM_TMP]
    mov sil, 'C'
    test rcx, rcx
    jz .mvt_order_ok
    LOAD_NONE rdx
    cmp rcx, rdx
    je .mvt_order_ok
    V_TEST_PTR rcx, rax
    ja .mvt_order_type
    mov rax, [rcx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .mvt_order_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .mvt_order_type
.mvt_order_str:
    cmp qword [rcx + PyStrObject.ob_size], 1
    jne .mvt_order_val
    movzx eax, byte [rcx + PyStrObject.data]
    mov sil, al
    cmp al, 'C'
    je .mvt_order_ok
    cmp al, 'F'
    je .mvt_order_ok
    cmp al, 'A'
    jne .mvt_order_val
.mvt_order_ok:
    mov rdi, [rbp - MVM_SELF]
    call memoryview_nd_tobytes
    ERR_NULL .mvt_fail
    leave
    ret
.mvt_order_type:
    FAIL exc_TypeError_type, "tobytes() argument 'order' must be str or None", .mvt_fail
.mvt_order_val:
    FAIL exc_ValueError_type, "order must be 'C', 'F' or 'A'", .mvt_fail
.mvt_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.mvt_argerr:
    FAIL exc_TypeError_type, "tobytes() takes at most 1 argument", .mvt_fail
END_FUNC memoryview_method_tobytes

;; ============================================================================
;; memoryview_method_toreadonly(rdi = args Value[], rsi = nargs)
;;   -> (rax = a read-only view over the same window, rdx = heap ptr)
;;
;; _pyio hands a caller a view of its buffer this way, and without it the
;; caller could write through it.  The copy is memoryview(memoryview)'s, with
;; the one field changed.
;; ============================================================================
;; memoryview.toreadonly(): (rdi = args, rsi = nargs) -> rax = a read-only view
;; Fails: 0
DEF_FUNC memoryview_method_toreadonly, MVM_FRAME
    test rsi, rsi
    jz .mvro_argerr
    mov rdi, [rdi]
    call memoryview_alloc_shared
    ERR_NULL .mvro_fail
    mov qword [rax + PyMemoryViewObject.mv_readonly], 1
    leave
    ret
.mvro_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.mvro_argerr:
    FAIL exc_TypeError_type, "toreadonly() takes no arguments", .mvro_fail
END_FUNC memoryview_method_toreadonly

;; memoryview.release(): (rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
DEF_FUNC memoryview_method_release
    cmp rsi, 1
    jne .mvrl_argerr
    mov rdi, [rdi]
    call memoryview_release_internal
    ERR_M1 .mvrl_fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.mvrl_argerr:
    SET_EXC exc_TypeError_type, "release() takes no arguments"
.mvrl_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_release

;; __enter__ hands the view back; __exit__ releases it.  `with memoryview(b)
;; as view:` is how _pyio wraps every readinto.
;; memoryview.__enter__(): (rdi = args, rsi = nargs) -> rax = the view
;; Fails: 0
DEF_FUNC memoryview_method_enter, MVM_FRAME
    test rsi, rsi
    jz .mve_argerr
    mov rax, [rdi]
    MV_LIVE_OR rax, .mve_released
    INCREF rax
    leave
    ret
.mve_argerr:
    SET_EXC exc_TypeError_type, "__enter__() takes no arguments"
    jmp .mve_fail
.mve_released:
    call memoryview_set_released
.mve_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_enter

;; memoryview.__exit__(*exc): (rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
DEF_FUNC memoryview_method_exit, MVM_FRAME
    test rsi, rsi
    jz .mvx_argerr
    mov esi, 1
    call memoryview_method_release    ; err: forward the result unchanged
    leave
    ret
.mvx_argerr:
    SET_EXC exc_TypeError_type, "__exit__() takes three arguments"
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_exit

;; memoryview.cast(fmt) -- what re._compiler._bytes_to_codes calls with 'I'.
MVC_SELF  equ 8
MVC_STR   equ 32
MVC_ARGS  equ 40
MVC_KW1   equ 48            ; shape  (out[1])
MVC_KW0   equ 56            ; format (out[0], lowest addr)
MVC_FRAME equ 64            ; + 0 pushes = 64, 16-aligned

;; memoryview.cast(format, shape=...): (rdi = args, rsi = nargs) -> rax = a new view
;; Fails: 0
DEF_FUNC memoryview_method_cast, MVC_FRAME
    test rsi, rsi
    jz .mvc_argerr
    mov rax, [rdi]
    mov [rbp - MVC_SELF], rax
    lea rax, [rdi + ARG1]
    mov [rbp - MVC_ARGS], rax
    mov qword [rbp - MVC_KW0], 0
    mov qword [rbp - MVC_KW1], 0

    mov rdi, rax
    dec rsi
    lea rdx, [rel mv_cast_kwnames]
    lea rcx, [rbp - MVC_KW0]
    lea r8, [rel mv_fn_cast]
    call math_bind_kw_named
    ERR_M1 .mvc_fail
    cmp rax, 2
    ja .mvc_too_many
    mov r8, [rbp - MVC_ARGS]
    xor ecx, ecx
.mvc_pos_fill:
    cmp rcx, rax
    jae .mvc_pos_done
    cmp qword [rbp - MVC_KW0 + rcx*8], 0
    jne .mvc_dup_kw
    mov rdx, [r8 + rcx*8]
    mov [rbp - MVC_KW0 + rcx*8], rdx
    inc rcx
    jmp .mvc_pos_fill
.mvc_pos_done:
    mov rcx, [rbp - MVC_KW0]
    test rcx, rcx
    jz .mvc_argerr
    mov [rbp - MVC_STR], rcx
    mov rdi, [rbp - MVC_SELF]
    MV_LIVE_OR rdi, .mvc_released
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jz .mvc_not_contiguous

    ; Validate format string (single native char, optional '@' prefix)
    mov rcx, [rbp - MVC_STR]
    V_TEST_PTR rcx, rax
    ja .mvc_badfmt_type
    mov rax, [rcx + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .mvc_badfmt_type
    xor r9d, r9d                        ; 1 when '@' prefix is present
    cmp qword [rcx + PyStrObject.ob_size], 1
    je .mvc_len1
    cmp qword [rcx + PyStrObject.ob_size], 2
    jne .mvc_badfmt
    cmp byte [rcx + PyStrObject.data], '@'
    jne .mvc_badfmt
    mov r9d, 1
    movzx eax, byte [rcx + PyStrObject.data + 1]
    jmp .mvc_lookup
.mvc_len1:
    movzx eax, byte [rcx + PyStrObject.data]
.mvc_lookup:
    lea rcx, [rel mv_format_table]
.mvc_scan:
    movzx edx, byte [rcx]
    test dl, dl
    jz .mvc_badfmt
    cmp dl, al
    je .mvc_row
    add rcx, 16
    jmp .mvc_scan
.mvc_row:
    movzx edx, byte [rcx + 1]           ; itemsize
    mov rsi, [rcx + 8]                  ; format cstr ("X")
    sub rsi, r9                         ; "@X" when '@' prefix was passed
    mov rdi, [rbp - MVC_SELF]
    mov rcx, [rbp - MVC_KW1]            ; shape Value or 0
    extern memoryview_nd_cast
    call memoryview_nd_cast             ; err: result propagated directly
    leave
    ret

.mvc_not_contiguous:
    FAIL exc_TypeError_type, "memoryview: casts are restricted to C-contiguous views", .mvc_fail
.mvc_badfmt_type:
    FAIL exc_TypeError_type, "cast() argument 'format' must be str", .mvc_fail
.mvc_badfmt:
    FAIL exc_ValueError_type, "memoryview: destination format must be a native single character format prefixed with an optional '@'", .mvc_fail
.mvc_badlen:
    FAIL exc_TypeError_type, "memoryview: length is not a multiple of itemsize", .mvc_fail
.mvc_dup_kw:
    SET_EXC exc_TypeError_type, "argument for cast() given by name and position"
    jmp .mvc_fail
.mvc_too_many:
    SET_EXC exc_TypeError_type, "cast() takes at most 2 arguments"
    jmp .mvc_fail
.mvc_argerr:
    SET_EXC exc_TypeError_type, "cast() takes at least 1 argument"
    jmp .mvc_fail
.mvc_released:
    call memoryview_set_released
.mvc_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_cast

;; memoryview.tolist() and .hex()

;; memoryview.tolist(): (rdi = args, rsi = nargs) -> rax = Value (scalar or nested list)
;; Fails: 0
DEF_FUNC memoryview_method_tolist
    cmp rsi, 1
    jne .mvtl_argerr
    mov rdi, [rdi]
    extern memoryview_nd_tolist
    call memoryview_nd_tolist   ; err: result propagated directly
    leave
    ret
.mvtl_argerr:
    SET_EXC exc_TypeError_type, "tolist() takes no arguments"
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_tolist

;; ============================================================================
;; memoryview iteration.  tp_iter was 0, so `for b in mv` and list(mv) both
;; failed -- and _pyio iterates a view in more than one place.  The index is
;; checked against the current length each time, as the bytes iterator does.
;; ============================================================================
;; memoryview_tp_iter(rdi = self) -> rax = a new iterator
;; Fails: 0
DEF_FUNC_LOCAL memoryview_tp_iter, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    MV_LIVE_OR rbx, .mvi_released
    mov rax, [rbx + PyMemoryViewObject.mv_ndim]
    test rax, rax
    jz .mvi_0d
    cmp rax, 1
    jne .mvi_nd
    mov edi, PyBytesIterObject_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel memoryview_iter_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + PyBytesIterObject.it_seq], rbx
    mov qword [rax + PyBytesIterObject.it_index], 0
    INCREF rbx
    pop rbx
    leave
    ret
.mvi_0d:
    SET_EXC exc_TypeError_type, "invalid indexing of 0-dim memory"
    RET_NULL
    pop rbx
    leave
    ret
.mvi_nd:
    SET_EXC exc_NotImplementedError_type, "multi-dimensional sub-views are not implemented"
    RET_NULL
    pop rbx
    leave
    ret
.mvi_released:
    call memoryview_set_released
    pop rbx
    leave
    ret
END_FUNC memoryview_tp_iter

;; ============================================================================
;; memoryview_method_hex(rdi = args, rsi = nargs) -> rax = Value
;;
;; Through a temporary bytes, as bytearray's read-only methods do, for the
;; same reason: bytes_method_hex reads a bytes layout.  The separator and
;; the group size go through with it -- they were dropped here, so
;; `memoryview(b"abcd").hex(":")` answered without any separators.
;; ============================================================================
MVH_TMP   equ 8
MVH_ARGS  equ 40            ; three Values: the temporary bytes and the two
                            ; optional arguments, ending here
MVH_NARGS equ 48
MVH_FRAME equ 64            ; + 0 pushes = 64, 16-aligned

;; memoryview.hex([sep[, n]]): (rdi = args, rsi = nargs) -> rax = a str
;; Fails: 0
DEF_FUNC memoryview_method_hex, MVH_FRAME
    test rsi, rsi
    jz .mvh_argerr
    cmp rsi, 3
    ja .mvh_too_many
    lea rdx, [rsi - 1]          ; how many beyond self
    lea rsi, [rdi + ARG1]          ; and where they start
    mov rdi, [rdi]
    MV_LIVE_OR rdi, .mvh_released
    call memoryview_method_hex_self   ; err: its 0 is this method's own answer
    leave
    ret
.mvh_argerr:
    SET_EXC exc_TypeError_type, "hex() takes no arguments"
    jmp .mvh_fail
.mvh_too_many:
    SET_EXC exc_TypeError_type, "hex() takes at most 2 arguments"
    jmp .mvh_fail
.mvh_released:
    call memoryview_set_released
.mvh_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_hex

;; memoryview_method_hex_self(rdi = the view, rsi = the extra arguments,
;;   rdx = how many) -> rax = a str
;; Fails: 0
DEF_FUNC_LOCAL memoryview_method_hex_self, MVH_FRAME
    ; rdi = the memoryview, rsi = the arguments beyond self, rdx = how many.
    mov [rbp - MVH_NARGS], rdx
    xor eax, eax
    cmp rdx, 1
    jb .mvhs_have_extra
    mov rax, [rsi]
.mvhs_have_extra:
    mov [rbp - MVH_ARGS + 8], rax
    xor eax, eax
    cmp rdx, 2
    jb .mvhs_have_extra2
    mov rax, [rsi + 8]
.mvhs_have_extra2:
    mov [rbp - MVH_ARGS + 16], rax
    call memoryview_as_bytes
    ERR_NULL .mvhs_fail
    mov [rbp - MVH_TMP], rax
    mov [rbp - MVH_ARGS], rax
    lea rdi, [rbp - MVH_ARGS]
    mov rsi, [rbp - MVH_NARGS]
    inc rsi                     ; plus the temporary bytes standing in for self
    call bytes_method_hex       ; err: its 0 is this method's own, after the release
    push rax
    push rax
    mov rdi, [rbp - MVH_TMP]
    call obj_decref
    pop rax
    pop rax
    leave
    ret
.mvhs_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC memoryview_method_hex_self

;; ============================================================================
;; memoryview_iter_next(rdi = PyBytesIterObject*) -> rax = item Value or 0
;; ============================================================================
DEF_FUNC_BARE memoryview_iter_next
    OBJ_LOCK rdi
    mov rax, [rdi + PyBytesIterObject.it_seq]
    OBJ_LOCK rax
    test qword [rax + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .mvin_unlock_done
    cmp qword [rax + PyMemoryViewObject.mv_ndim], 1
    jne .mvin_unlock_bad_ndim
    mov rcx, [rdi + PyBytesIterObject.it_index]
    push rdi
    push rax
    mov r8, [rax + PyMemoryViewObject.mv_shape]
    test r8, r8
    jz .mvin_div_len
    mov rax, [r8]
    jmp .mvin_have_len
.mvin_div_len:
    mov r8, [rax + PyMemoryViewObject.mv_itemsize]
    test r8, r8
    jz .mvin_zero_len
    mov rax, [rax + PyMemoryViewObject.mv_len]
    xor edx, edx
    div r8                      ; the item count
    jmp .mvin_have_len
.mvin_zero_len:
    xor eax, eax
.mvin_have_len:
    mov rdi, [rsp]              ; the view (keep saved on stack for unlock)
    cmp rcx, rax
    jge .mvin_pop_done
    mov rsi, rcx
    sub rsp, 8                  ; no frame: 2 pushes + 8 keeps the call aligned
    call memoryview_item_value  ; err: checked via test rax, rax below
    add rsp, 8
    pop r8                      ; the view
    OBJ_UNLOCK r8
    pop rdi                     ; the iterator
    test rax, rax
    jz .mvin_err_unlock
    inc qword [rdi + PyBytesIterObject.it_index]
.mvin_err_unlock:
    OBJ_UNLOCK rdi
    ret
.mvin_unlock_bad_ndim:
    mov rcx, [rax + PyMemoryViewObject.mv_ndim]
    OBJ_UNLOCK rax
    OBJ_UNLOCK rdi
    push rbp
    mov rbp, rsp
    test rcx, rcx
    jz .mvin_0d_err
    SET_EXC exc_NotImplementedError_type, "multi-dimensional sub-views are not implemented"
    xor eax, eax
    leave
    ret
.mvin_0d_err:
    SET_EXC exc_TypeError_type, "invalid indexing of 0-dim memory"
    xor eax, eax
    leave
    ret
.mvin_pop_done:
    pop rax
    pop rdi
.mvin_unlock_done:
    OBJ_UNLOCK rax
    OBJ_UNLOCK rdi
.mvin_done:
    xor eax, eax
    ret
END_FUNC memoryview_iter_next




;; ============================================================================
;; memoryview_subscript(obj, key) -> PyMemoryViewObject* (slice)
;; ============================================================================
MS_OBJ   equ 8
MS_KEY   equ 16
MS_START equ 24
MS_COUNT equ 32
MS_STEP  equ 40
MS_NEW   equ 48
MS_IDX   equ 56             ; an int key, across memoryview_nitems
MS_FRAME equ 64             ; + 0 pushes = 64, 16-aligned
;; memoryview_subscript(rdi = self, rsi = key Value) -> rax = an item Value or a new view
;; Fails: 0
DEF_FUNC_LOCAL memoryview_subscript, MS_FRAME
    mov [rbp - MS_OBJ], rdi
    MV_LIVE_OR rdi, .ms_released
    mov [rbp - MS_KEY], rsi

    ; 0-D / N-D views and tuple keys go through memoryview_nd_subscr_get
    cmp qword [rdi + PyMemoryViewObject.mv_ndim], 1
    jne .ms_nd
    V_TEST_PTR rsi, rdx
    ja .ms_not_tuple
    extern tuple_type
    lea rcx, [rel tuple_type]
    cmp [rsi + PyObject.ob_type], rcx
    je .ms_nd
.ms_not_tuple:

    V_IS_INT rsi, rdx
    jae .ms_int_imm
    V_TEST_PTR rsi, rdx         ; a float key is neither: classify
    ja .ms_type_error           ; fully before dereferencing, or raw
                                ; f64 bits get used as an address
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    jne .ms_int_index_heap

    ; --- 1-D slice ---
    ; Allocate the shared view BEFORE slice_indices runs so the new slice keeps
    ; mbuf pinned if a slice bound's __index__ calls self.release() (gh-92888).
    mov rdi, [rbp - MS_OBJ]
    call memoryview_alloc_shared
    ERR_NULL .ms_fail
    mov [rbp - MS_NEW], rax

    mov rdi, rax                       ; read item count from pinned new view
    call memoryview_nitems
    mov rsi, rax
    mov rdi, [rbp - MS_KEY]            ; slice obj
    call slice_indices                 ; rax=start, rdx=stop, rcx=step
    ERR_M1 .ms_slice_drop

    mov [rbp - MS_STEP], rcx
    mov [rbp - MS_START], rax
    sub rdx, rax                       ; the span
    test rcx, rcx
    js .ms_count_negative
    test rdx, rdx
    jle .ms_count_zero
    add rdx, rcx
    dec rdx
    jmp .ms_count_div
.ms_count_negative:
    test rdx, rdx
    jge .ms_count_zero
    add rdx, rcx
    inc rdx
.ms_count_div:
    mov rax, rdx
    cqo
    idiv rcx
    mov rdx, rax
    jmp .ms_have_count
.ms_count_zero:
    xor edx, edx
.ms_have_count:
    mov [rbp - MS_COUNT], rdx

    mov rax, [rbp - MS_NEW]
    mov rcx, [rax + PyMemoryViewObject.mv_itemsize]
    push rcx
    mov rdx, [rbp - MS_START]
    MV_ITEM_ADDR rcx, rax, rdx, r8
    mov [rax + PyMemoryViewObject.mv_buf], rcx
    pop rcx
    mov rdx, [rbp - MS_COUNT]
    mov [rax + PyMemoryViewObject.mv_small_shape], rdx
    imul rdx, rcx
    mov [rax + PyMemoryViewObject.mv_len], rdx
    mov rdx, [rbp - MS_STEP]
    imul rdx, [rax + PyMemoryViewObject.mv_stride]
    mov [rax + PyMemoryViewObject.mv_stride], rdx
    imul rdx, rcx
    mov [rax + PyMemoryViewObject.mv_small_stride], rdx
    push rax
    sub rsp, 8
    mov rdi, rax
    call memoryview_compute_contig
    add rsp, 8
    pop rax
    leave
    ret
.ms_slice_drop:
    mov rdi, [rbp - MS_NEW]
    call obj_decref
    jmp .ms_fail
.ms_nd:
    extern memoryview_nd_subscr_get
    call memoryview_nd_subscr_get ; err: result propagated directly
    leave
    ret

.ms_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret

.ms_int_imm:
    V_TO_I64 rsi
.ms_int_index:
    ; rsi = the index, as an i64
    mov rdi, [rbp - MS_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ms_int_unlock_released
    mov [rbp - MS_IDX], rsi
    call memoryview_nitems             ; rax = item count
    mov rsi, [rbp - MS_IDX]
    mov rcx, rax
    test rsi, rsi
    jns .ms_check_bounds
    add rsi, rcx
.ms_check_bounds:
    test rsi, rsi
    jl .ms_int_unlock_index
    cmp rsi, rcx
    jge .ms_int_unlock_index
    mov rdi, [rbp - MS_OBJ]
    call memoryview_item_value  ; err: result propagated directly
    mov rdi, [rbp - MS_OBJ]
    OBJ_UNLOCK rdi
    leave
    ret
.ms_int_unlock_released:
    OBJ_UNLOCK rdi
    jmp .ms_released
.ms_int_unlock_index:
    mov rdi, [rbp - MS_OBJ]
    OBJ_UNLOCK rdi
    jmp .ms_index_error

.ms_int_index_heap:
    mov rdi, rsi
    ; obj_as_index_seq handles int subclasses and custom __index__ objects
    ; without truncating large ints through __gmpz_get_si.
    lea rsi, [rel ms_index_msg]
    extern obj_as_index_seq
    call obj_as_index_seq
    ERR_M1 .ms_fail
    mov rsi, rax
    mov rdi, [rbp - MS_OBJ]
    MV_LIVE_OR rdi, .ms_released       ; the key's __index__ ran
    jmp .ms_int_index

.ms_index_error:
    FAIL exc_IndexError_type, "index out of bounds on dimension 1", .ms_fail

.ms_step_error:
    FAIL exc_NotImplementedError_type, "memoryview: only step 1 is supported", .ms_fail

.ms_type_error:
    FAIL exc_TypeError_type, "memoryview: invalid slice key", .ms_fail
.ms_released:
    call memoryview_set_released
    jmp .ms_fail
END_FUNC memoryview_subscript

section .rodata
ms_index_msg: db "memoryview: invalid slice key", 0
section .text

;; ============================================================================
;; memoryview_nitems(rdi = self) -> rax = the length in ITEMS
;; ============================================================================
DEF_FUNC_BARE_LOCAL memoryview_nitems
    mov rax, [rdi + PyMemoryViewObject.mv_shape]
    test rax, rax
    jz .mvn_div
    mov rax, [rax]
    ret
.mvn_div:
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    mov r8, [rdi + PyMemoryViewObject.mv_itemsize]
    test r8, r8
    jz .mvn_zero
    cmp r8, 1
    je .mvn_done
    push rdx
    xor edx, edx
    div r8
    pop rdx
.mvn_done:
    ret
.mvn_zero:
    xor eax, eax
    ret
END_FUNC memoryview_nitems

;; ============================================================================
;; memoryview_store_ptr(rdi = self, rsi = byte_ptr, rdx = val Value)
;;   -> rax = 0 ok, -1 err
;; Fails: -1
;; Encodes val per self->mv_format and writes to byte_ptr, re-checking
;; MV_LIVE_OR under OBJ_LOCK after any Python conversion (__index__/__float__/__bool__).
;; ============================================================================
MSP_OBJ   equ 8
MSP_PTR   equ 16
MSP_VAL   equ 24
MSP_FMT   equ 32
MSP_IOBJ  equ 40
MSP_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
global memoryview_store_ptr
DEF_FUNC memoryview_store_ptr, MSP_FRAME
    mov [rbp - MSP_OBJ], rdi
    mov [rbp - MSP_PTR], rsi
    mov [rbp - MSP_VAL], rdx
    mov qword [rbp - MSP_IOBJ], 0
    mov rdi, [rdi + PyMemoryViewObject.mv_format]
    call mv_native_fmtchar
    test eax, eax
    jz .msp_unsupported
    mov [rbp - MSP_FMT], rax
    mov ecx, eax

    cmp cl, 'e'
    je .msp_put_float
    cmp cl, 'f'
    je .msp_put_float
    cmp cl, 'd'
    je .msp_put_float
    cmp cl, 'c'
    je .msp_put_char
    cmp cl, '?'
    je .msp_put_bool

    mov rdi, [rbp - MSP_VAL]
    extern obj_as_index_object
    call obj_as_index_object
    ERR_NULL .msp_fail
    mov [rbp - MSP_IOBJ], rax
    mov rdi, [rbp - MSP_OBJ]
    MV_LIVE_OR rdi, .msp_drop_released

    mov rdi, [rbp - MSP_IOBJ]
    extern int_unwrap
    call int_unwrap
    cmp edx, INT_KIND_GMP
    je .msp_int_gmp
    ; INT_KIND_I64: rdi = signed 64-bit integer
    mov rax, rdi
    mov rdi, [rbp - MSP_OBJ]
    mov r9, [rdi + PyMemoryViewObject.mv_itemsize]
    mov rcx, [rbp - MSP_FMT]
    cmp cl, 'a'
    jb .msp_range_unsigned
    ; Signed integer format
    cmp r9, 8
    je .msp_range_ok
    mov edx, 1
    lea rcx, [r9 * 8 - 1]
    shl rdx, cl
    cmp rax, rdx
    jge .msp_drop_range
    neg rdx
    cmp rax, rdx
    jl .msp_drop_range
    jmp .msp_range_ok
.msp_range_unsigned:
    test rax, rax
    jl .msp_drop_range
    cmp r9, 8
    je .msp_range_ok
    mov edx, 1
    lea rcx, [r9 * 8]
    shl rdx, cl
    cmp rax, rdx
    jge .msp_drop_range
    jmp .msp_range_ok
.msp_int_gmp:
    ; GMP int: only unsigned 8-byte formats ('Q', 'L', 'N') can accept values >= 2**63
    mov rdx, [rbp - MSP_OBJ]
    cmp qword [rdx + PyMemoryViewObject.mv_itemsize], 8
    jne .msp_drop_range
    mov rcx, [rbp - MSP_FMT]
    cmp cl, 'a'
    jae .msp_drop_range
    ; rdi = PyIntObject*
    push rdi
    sub rsp, 8
    lea rdi, [rdi + PyIntObject.mpz]
    extern __gmpz_fits_ulong_p
    call __gmpz_fits_ulong_p wrt ..plt
    add rsp, 8
    pop rdi
    test eax, eax
    jz .msp_drop_range
    lea rdi, [rdi + PyIntObject.mpz]
    extern __gmpz_get_ui
    call __gmpz_get_ui wrt ..plt
.msp_range_ok:
    mov rdi, [rbp - MSP_IOBJ]
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    mov qword [rbp - MSP_IOBJ], 0

    mov rdi, [rbp - MSP_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .msp_unlock_released
    mov rsi, [rbp - MSP_PTR]
    mov rcx, [rdi + PyMemoryViewObject.mv_itemsize]
    test rcx, rcx
    jz .msp_unlock_ok
    cmp rcx, 1
    je .msp_s1
    cmp rcx, 2
    je .msp_s2
    cmp rcx, 4
    je .msp_s4
    mov [rsi], rax
    jmp .msp_unlock_ok
.msp_s1:
    mov [rsi], al
    jmp .msp_unlock_ok
.msp_s2:
    mov [rsi], ax
    jmp .msp_unlock_ok
.msp_s4:
    mov [rsi], eax
.msp_unlock_ok:
    mov rdi, [rbp - MSP_OBJ]
    OBJ_UNLOCK rdi
    xor eax, eax
    leave
    ret
.msp_drop_released:
    mov rdi, [rbp - MSP_IOBJ]
    DECREF_V rdi, rcx
    jmp .msp_released
.msp_drop_range:
    mov rdi, [rbp - MSP_IOBJ]
    DECREF_V rdi, rcx
    jmp .msp_value_range
.msp_unlock_released:
    OBJ_UNLOCK rdi
.msp_released:
    call memoryview_set_released
.msp_fail:
    mov rax, -1
    leave
    ret
.msp_put_float:
    mov rdi, [rbp - MSP_VAL]
    extern math_to_double
    call math_to_double
    ERR_M1 .msp_fail
    test eax, eax
    jz .msp_value_type
    mov rdi, [rbp - MSP_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .msp_unlock_released
    mov rsi, [rbp - MSP_PTR]
    mov rcx, [rbp - MSP_FMT]
    cmp cl, 'd'
    je .msp_f64
    cmp cl, 'e'
    je .msp_f16
    cvtsd2ss xmm0, xmm0
    movss [rsi], xmm0
    jmp .msp_unlock_ok
.msp_f16:
    movq rdi, xmm0
    push rsi
    sub rsp, 8
    call mv_f64_to_f16          ; err: checked via test eax, eax below
    add rsp, 8
    pop rsi
    test eax, eax
    js .msp_f16_ovf
    mov [rsi], ax
    jmp .msp_unlock_ok
.msp_f16_ovf:
    mov rdi, [rbp - MSP_OBJ]
    OBJ_UNLOCK rdi
    extern exc_OverflowError_type
    FAIL exc_OverflowError_type, "float too large to pack with e format", .msp_fail
.msp_f64:
    movsd [rsi], xmm0
    jmp .msp_unlock_ok
.msp_put_bool:
    mov rdi, [rbp - MSP_VAL]
    extern obj_is_true
    call obj_is_true
    ERR_M1 .msp_fail
    mov rdi, [rbp - MSP_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .msp_unlock_released
    mov rsi, [rbp - MSP_PTR]
    mov [rsi], al
    jmp .msp_unlock_ok
.msp_put_char:
    mov rax, [rbp - MSP_VAL]
    V_TEST_PTR rax, rcx
    ja .msp_value_type
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    jne .msp_value_type
    cmp qword [rax + PyBytesObject.ob_size], 1
    jne .msp_value_range
    movzx r10d, byte [rax + PyBytesObject.data]
    mov rdi, [rbp - MSP_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .msp_unlock_released
    mov rsi, [rbp - MSP_PTR]
    mov [rsi], r10b
    jmp .msp_unlock_ok
.msp_value_range:
    TS_LEA rdi, ts_errbuf
    CSTRING rsi, "memoryview: invalid value for format '"
    mov edx, 38
    call ap_memcpy
    TS_LEA rdi, ts_errbuf
    mov al, byte [rbp - MSP_FMT]
    mov [rdi + 38], al
    mov byte [rdi + 39], "'"
    mov byte [rdi + 40], 0
    mov rsi, rdi
    lea rdi, [rel exc_ValueError_type]
    call set_exception
    jmp .msp_fail
.msp_value_type:
    FAIL exc_TypeError_type, "memoryview: invalid type for assignment", .msp_fail
.msp_unsupported:
    FAIL exc_NotImplementedError_type, "memoryview: format not supported", .msp_fail
END_FUNC memoryview_store_ptr

;; ============================================================================
;; memoryview_ass_subscript(rdi = self, rsi = key Value, rdx = value Value)
;; Fails: -1
;; ============================================================================
MA_OBJ    equ 8
MA_KEY    equ 16
MA_VAL    equ 24
MA_START  equ 32
MA_COUNT  equ 40
MA_STEP   equ 48
MA_SRC    equ 56
MA_I      equ 64
MA_VIEW   equ 168           ; Py_buffer (96 bytes) at [rbp-168..rbp-72]
MA_IDX    equ 176           ; an int key, across memoryview_nitems
MA_TMP    equ 184           ; contiguous snapshot buffer for strided/overlap copy
MA_BYTES  equ 192           ; total byte count (MA_COUNT * itemsize)
MA_FRAME  equ 192           ; + 0 pushes = 192, 16-aligned

;; memoryview_ass_subscript(rdi = self, rsi = key Value, rdx = value Value) -> rax = 0 / -1
;; Fails: -1
DEF_FUNC_LOCAL memoryview_ass_subscript, MA_FRAME
    mov [rbp - MA_OBJ], rdi
    mov [rbp - MA_KEY], rsi
    mov [rbp - MA_VAL], rdx
    MV_LIVE_OR rdi, .ma_released
    test rdx, rdx
    jz .ma_del_error
    cmp qword [rdi + PyMemoryViewObject.mv_readonly], 0
    jne .ma_readonly

    ; 0-D / N-D views and tuple keys go through memoryview_nd_subscr_set
    cmp qword [rdi + PyMemoryViewObject.mv_ndim], 1
    jne .ma_nd
    V_TEST_PTR rsi, rax
    ja .ma_not_tuple
    lea rcx, [rel tuple_type]
    cmp [rsi + PyObject.ob_type], rcx
    je .ma_nd
.ma_not_tuple:

    mov rsi, [rbp - MA_KEY]
    V_TEST_PTR rsi, rax
    jbe .ma_maybe_slice
.ma_int_key:
    mov rdi, [rbp - MA_KEY]
    xor esi, esi
    call obj_as_index_seq
    ERR_M1 .ma_fail
    mov rsi, rax
    mov rdi, [rbp - MA_OBJ]
    MV_LIVE_OR rdi, .ma_released       ; the key's __index__ ran
    mov [rbp - MA_IDX], rsi
    call memoryview_nitems
    mov rsi, [rbp - MA_IDX]
    mov rcx, rax
    test rsi, rsi
    jns .ma_bounds
    add rsi, rcx
.ma_bounds:
    test rsi, rsi
    jl .ma_index_error
    cmp rsi, rcx
    jge .ma_index_error
    mov rdi, [rbp - MA_OBJ]
    MV_ITEM_ADDR rsi, rdi, rsi, r8
    mov rdx, [rbp - MA_VAL]
    call memoryview_store_ptr   ; err: return code propagated directly
    leave
    ret
.ma_nd:
    extern memoryview_nd_subscr_set
    call memoryview_nd_subscr_set ; err: return code propagated directly
    leave
    ret
.ma_ok:
    xor eax, eax
    leave
    ret

.ma_maybe_slice:
    test rsi, rsi
    jz .ma_key_type
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, slice_type
    je .ma_is_slice
    jmp .ma_int_key
.ma_is_slice:

    mov rdi, [rbp - MA_OBJ]
    call memoryview_nitems
    mov rsi, rax
    mov rdi, [rbp - MA_KEY]
    call slice_indices                 ; rax=start, rdx=stop, rcx=step
    ERR_M1 .ma_fail
    mov rdi, [rbp - MA_OBJ]
    MV_LIVE_OR rdi, .ma_released       ; a bound's __index__ ran
    ; The count for a step of any sign, as memoryview_subscript computes it.
    mov [rbp - MA_STEP], rcx
    mov [rbp - MA_START], rax
    sub rdx, rax
    test rcx, rcx
    js .ma_count_negative
    test rdx, rdx
    jle .ma_count_zero
    add rdx, rcx
    dec rdx
    jmp .ma_count_div
.ma_count_negative:
    test rdx, rdx
    jge .ma_count_zero
    add rdx, rcx
    inc rdx
.ma_count_div:
    mov rax, rdx
    cqo
    idiv rcx
    mov rdx, rax
    jmp .ma_have_count
.ma_count_zero:
    xor edx, edx
.ma_have_count:
    mov [rbp - MA_COUNT], rdx

    ; Acquire the source buffer via PyObject_GetBuffer BEFORE locking self,
    ; avoiding lock inversion / self-deadlock when the exporter (e.g. array)
    ; takes OBJ_LOCK inside bf_getbuffer.
    mov rdi, [rbp - MA_VAL]
    call PyObject_CheckBuffer
    test eax, eax
    jz .ma_value_type
    mov rdi, [rbp - MA_VAL]
    lea rsi, [rbp - MA_VIEW]
    mov edx, PyBUF_FULL_RO
    extern PyObject_GetBuffer
    call PyObject_GetBuffer
    ERR_M1 .ma_fail
    mov qword [rbp - MA_TMP], 0

    mov rdi, [rbp - MA_OBJ]
    MV_LIVE_OR rdi, .ma_slice_rel_released
    cmp dword [rbp - MA_VIEW + Py_buffer.ndim], 1
    jne .ma_slice_rel_size
    mov rax, [rdi + PyMemoryViewObject.mv_itemsize]
    cmp rax, [rbp - MA_VIEW + Py_buffer.itemsize]
    jne .ma_slice_rel_size
    mov rdx, [rbp - MA_COUNT]
    imul rdx, rax
    mov [rbp - MA_BYTES], rdx
    cmp [rbp - MA_VIEW + Py_buffer.len], rdx
    jne .ma_slice_rel_size

    ; Formats must match (canonicalizing optional '@' prefix).
    mov rdi, [rdi + PyMemoryViewObject.mv_format]
    call mv_native_fmtchar
    mov r8d, eax
    mov rdi, [rbp - MA_VIEW + Py_buffer.format]
    test rdi, rdi
    jnz .ma_have_rfmt
    lea rdi, [rel mv_format_B]
.ma_have_rfmt:
    call mv_native_fmtchar
    test r8d, r8d
    jz .ma_fmt_strcmp
    cmp eax, r8d
    jne .ma_slice_rel_size
    jmp .ma_fmt_ok
.ma_fmt_strcmp:
    mov rdi, [rbp - MA_OBJ]
    mov rdi, [rdi + PyMemoryViewObject.mv_format]
    mov rsi, [rbp - MA_VIEW + Py_buffer.format]
    test rsi, rsi
    jnz .ma_fmt_sc
    lea rsi, [rel mv_format_B]
.ma_fmt_sc:
    call ap_strcmp
    test eax, eax
    jnz .ma_slice_rel_size
.ma_fmt_ok:
    cmp qword [rbp - MA_COUNT], 0
    je .ma_slice_rel_ok

    ; Fast path when both destination and source are C-contiguous: ap_memmove
    ; handles overlapping regions without allocating a snapshot buffer.
    mov rdi, [rbp - MA_OBJ]
    cmp qword [rbp - MA_STEP], 1
    jne .ma_copy_via_tmp
    cmp qword [rdi + PyMemoryViewObject.mv_stride], 1
    jne .ma_copy_via_tmp
    lea rdi, [rbp - MA_VIEW]
    mov sil, 'C'
    call PyBuffer_IsContiguous
    test eax, eax
    jz .ma_copy_via_tmp

    mov rdi, [rbp - MA_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ma_slice_unlock_released
    mov rax, [rbp - MA_START]
    MV_ITEM_ADDR rdi, rdi, rax, r8
    mov rsi, [rbp - MA_VIEW + Py_buffer.buf]
    mov rdx, [rbp - MA_BYTES]
    extern ap_memmove
    call ap_memmove
    jmp .ma_slice_unlock_ok

.ma_copy_via_tmp:
    ; Snapshot source into a contiguous buffer before writing so strided RHS
    ; and self-overlapping strided slices never corrupt unread bytes.
    mov rdi, [rbp - MA_BYTES]
    call ap_malloc
    mov [rbp - MA_TMP], rax
    mov [rbp - MA_SRC], rax
    mov rdi, rax
    lea rsi, [rbp - MA_VIEW]
    mov rdx, [rbp - MA_BYTES]
    mov cl, 'C'
    extern PyBuffer_ToContiguous
    call PyBuffer_ToContiguous
    ERR_M1 .ma_tmp_fail

    mov rdi, [rbp - MA_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ma_slice_unlock_released
    cmp qword [rbp - MA_STEP], 1
    jne .ma_write_strided
    cmp qword [rdi + PyMemoryViewObject.mv_stride], 1
    jne .ma_write_strided
    mov rax, [rbp - MA_START]
    MV_ITEM_ADDR rdi, rdi, rax, r8
    mov rsi, [rbp - MA_SRC]
    mov rdx, [rbp - MA_BYTES]
    call ap_memcpy
    jmp .ma_slice_unlock_ok

.ma_write_strided:
    ; One item at a time: the destination items are mv_stride apart, and for
    ; a slice with a step of its own they are that many further again.  The
    ; snapshot in MA_SRC is contiguous.
    mov qword [rbp - MA_I], 0
.ma_write_loop:
    mov rcx, [rbp - MA_I]
    cmp rcx, [rbp - MA_COUNT]
    jge .ma_slice_unlock_ok
    mov rdi, [rbp - MA_OBJ]
    mov rax, [rbp - MA_STEP]
    imul rax, rcx
    add rax, [rbp - MA_START]
    MV_ITEM_ADDR rdi, rdi, rax, r8
    mov rax, [rbp - MA_OBJ]
    mov rdx, [rax + PyMemoryViewObject.mv_itemsize]
    mov rsi, [rbp - MA_I]
    imul rsi, rdx
    add rsi, [rbp - MA_SRC]
    call ap_memcpy
    inc qword [rbp - MA_I]
    jmp .ma_write_loop
.ma_slice_unlock_ok:
    mov rdi, [rbp - MA_OBJ]
    OBJ_UNLOCK rdi
    mov rdi, [rbp - MA_TMP]
    test rdi, rdi
    jz .ma_slice_rel_ok
    call ap_free
.ma_slice_rel_ok:
    lea rdi, [rbp - MA_VIEW]
    extern PyBuffer_Release
    call PyBuffer_Release
    jmp .ma_ok
.ma_tmp_fail:
    mov rdi, [rbp - MA_TMP]
    call ap_free
    lea rdi, [rbp - MA_VIEW]
    call PyBuffer_Release
    jmp .ma_fail
.ma_slice_unlock_released:
    mov rdi, [rbp - MA_OBJ]
    OBJ_UNLOCK rdi
    mov rdi, [rbp - MA_TMP]
    test rdi, rdi
    jz .ma_slice_rel_released
    call ap_free
.ma_slice_rel_released:
    lea rdi, [rbp - MA_VIEW]
    call PyBuffer_Release
    jmp .ma_released
.ma_slice_rel_size:
    lea rdi, [rbp - MA_VIEW]
    call PyBuffer_Release
    jmp .ma_size_error

.ma_del_error:
    FAIL exc_TypeError_type, "cannot delete memory", .ma_fail
.ma_readonly:
    FAIL exc_TypeError_type, "cannot modify read-only memory", .ma_fail
.ma_index_error:
    FAIL exc_IndexError_type, "index out of bounds on dimension 1", .ma_fail
.ma_value_range:
    FAIL exc_ValueError_type, "memoryview: invalid value for format 'B'", .ma_fail
.ma_value_type:
    FAIL exc_TypeError_type, "memoryview: invalid type for assignment", .ma_fail
.ma_size_error:
    FAIL exc_ValueError_type, "memoryview assignment: lvalue and rvalue have different structures", .ma_fail
.ma_step_error:
    FAIL exc_NotImplementedError_type, "memoryview: only step 1 is supported", .ma_fail
.ma_key_type:
    SET_EXC exc_TypeError_type, "memoryview: invalid slice key"
    jmp .ma_fail
.ma_released:
    call memoryview_set_released
.ma_fail:
    mov rax, -1
    leave
    ret
END_FUNC memoryview_ass_subscript

;; ============================================================================
;; memoryview_len(obj) -> int64
;; ============================================================================
;; len() counts ITEMS, so a view cast to 'I' is a quarter as long as its
;; bytes; and a released view answers no questions at all.
;; memoryview_len(rdi = self) -> rax = the length in items
;; Fails: -1
DEF_FUNC_LOCAL memoryview_len
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ml_unlock_released
    cmp qword [rdi + PyMemoryViewObject.mv_ndim], 0
    je .ml_unlock_0d
    mov rax, [rdi + PyMemoryViewObject.mv_shape]
    mov rax, [rax]
    OBJ_UNLOCK rdi
    leave
    ret
.ml_unlock_0d:
    OBJ_UNLOCK rdi
    SET_EXC exc_TypeError_type, "0-dim memory has no length"
    mov rax, -1
    leave
    ret
.ml_unlock_released:
    OBJ_UNLOCK rdi
.ml_released:
    call memoryview_set_released
    mov rax, -1
    leave
    ret
END_FUNC memoryview_len

;; The by-name half of the two slots above.  A slot with no matching entry in
;; tp_dict answers hasattr() and getattr() wrong, and _pyio reaches
;; __setitem__ through the abstract base classes rather than the syntax.
;; memoryview.__getitem__: (rdi = args, rsi = nargs) -> rax = Value
;; Fails: 0
DEF_FUNC memoryview_method_getitem
    REQUIRE_SELF memoryview_type, "__getitem__"
    cmp rsi, 2
    jne .mdg_bad
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call memoryview_subscript ; err: its 0 is this method's own answer
    leave
    ret
.mdg_bad:
    SET_EXC exc_TypeError_type, "expected exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_getitem

;; memoryview.__setitem__: (rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
DEF_FUNC memoryview_method_setitem
    REQUIRE_SELF memoryview_type, "__setitem__"
    cmp rsi, 3
    jne .mds_bad
    mov rdx, [rdi + ARG2]
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call memoryview_ass_subscript
    ERR_M1 .mds_fail
    LOAD_NONE rax
    leave
    ret
.mds_bad:
    SET_EXC exc_TypeError_type, "expected exactly two arguments"
.mds_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_setitem

;; memoryview.__delitem__: (rdi = args, rsi = nargs) -> rax = 0 (always raises TypeError)
;; Fails: 0
DEF_FUNC memoryview_method_delitem
    REQUIRE_SELF memoryview_type, "__delitem__"
    cmp rsi, 2
    jne .mdd_bad
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    xor edx, edx                ; val = 0 -> delete
    call memoryview_ass_subscript
    ERR_M1 .mdd_fail
    LOAD_NONE rax
    leave
    ret
.mdd_bad:
    SET_EXC exc_TypeError_type, "expected exactly one argument"
.mdd_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_delitem

;; memoryview.__len__: (rdi = args, rsi = nargs) -> rax = an int Value
;; Fails: 0
DEF_FUNC memoryview_method_len
    REQUIRE_SELF memoryview_type, "__len__"
    test rsi, rsi
    jz .mdl_bad
    mov rdi, [rdi]
    call memoryview_len
    ERR_M1 .mdl_fail
    mov rdx, rax
    V_PACK_I64 rdx, rcx
    mov rax, rdx
    leave
    ret
.mdl_bad:
    SET_EXC exc_TypeError_type, "__len__() takes no arguments"
.mdl_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_method_len

;; ============================================================================
;; Type object
;; ============================================================================
;; ============================================================================
;; memoryview_sq_item(rdi = self, rsi = the item index) -> rax = the item Value,
;;   or 0 with an IndexError pending
;;
;; The sequence protocol's single-item read.  It was 0, so `reversed(mv)` was
;; "'memoryview' object is not reversible" -- builtin_reversed asks for
;; sq_item, and a mapping's mp_subscript is not it.  CPython's memoryview
;; carries both for the same reason.
;;
;; The index arrives already adjusted for a negative, as sq_item's does.
;; ============================================================================
MSQ_SELF  equ 8
MSQ_IDX   equ 16            ; the index, across the two calls
MSQ_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
;; memoryview_sq_item(rdi = self, rsi = the item index) -> rax = the item Value
;; Fails: 0
DEF_FUNC_LOCAL memoryview_sq_item, MSQ_FRAME
    ; Frame slots, not pushes: a lone push before a call leaves it eight bytes
    ; out of alignment, and everything under it inherits that.
    mov [rbp - MSQ_SELF], rdi
    mov [rbp - MSQ_IDX], rsi
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .msqi_unlock_released
    mov rax, [rdi + PyMemoryViewObject.mv_ndim]
    test rax, rax
    jz .msqi_unlock_0d
    cmp rax, 1
    jne .msqi_unlock_nd
    mov rdi, [rbp - MSQ_SELF]
    call memoryview_nitems
    mov rsi, [rbp - MSQ_IDX]
    test rsi, rsi
    jl .msqi_unlock_range
    cmp rsi, rax
    jge .msqi_unlock_range
    mov rdi, [rbp - MSQ_SELF]
    call memoryview_item_value  ; err: result propagated directly
    mov rdi, [rbp - MSQ_SELF]
    OBJ_UNLOCK rdi
    leave
    ret
.msqi_unlock_0d:
    OBJ_UNLOCK rdi
    SET_EXC exc_TypeError_type, "invalid indexing of 0-dim memory"
    RET_NULL
    leave
    ret
.msqi_unlock_nd:
    OBJ_UNLOCK rdi
    SET_EXC exc_NotImplementedError_type, "multi-dimensional sub-views are not implemented"
    RET_NULL
    leave
    ret
.msqi_unlock_range:
    mov rdi, [rbp - MSQ_SELF]
    OBJ_UNLOCK rdi
.msqi_range:
    SET_EXC exc_IndexError_type, "index out of bounds"
    RET_NULL
    leave
    ret
.msqi_unlock_released:
    OBJ_UNLOCK rdi
.msqi_released:
    call memoryview_set_released
    leave
    ret
END_FUNC memoryview_sq_item

section .rodata

align 8
mv_name_str:  db "memoryview", 0

section .data
align 8
memoryview_seq_methods:
    dq memoryview_len       ; +0: sq_length
    dq 0                    ; +8: sq_concat
    dq 0                    ; +16: sq_repeat
    dq memoryview_sq_item   ; +24: sq_item
    dq 0                    ; +32: sq_ass_item
    dq 0                    ; +40: sq_contains
    dq 0                    ; +48: sq_inplace_concat
    dq 0                    ; +56: sq_inplace_repeat

align 8
memoryview_mapping_methods:
    dq memoryview_len       ; +0: mp_length
    dq memoryview_subscript ; +8: mp_subscript
    dq memoryview_ass_subscript ; +16: mp_ass_subscript

align 8
global memoryview_type
memoryview_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                     ; ob_type
    dq mv_name_str                   ; tp_name
    dq PyMemoryViewObject_size       ; tp_basicsize
    dq memoryview_dealloc_proper     ; tp_dealloc
    dq memoryview_repr               ; tp_repr
    dq memoryview_repr               ; tp_str
    ; Unhashable while the buffer is writable, which is the only kind that
    ; reaches here in practice; a 0 would fall through to the object address.
    dq memoryview_hash               ; tp_hash (read-only views only)
    dq 0                             ; tp_call (set by add_builtin_type)
    dq memoryview_getattr            ; tp_getattr
    dq 0                             ; tp_setattr
    dq memoryview_richcompare        ; tp_richcompare (bytes_compare, over a
                                     ; copy when the view is strided)
    dq memoryview_tp_iter            ; tp_iter
    dq 0                             ; tp_iternext
    dq 0                             ; tp_init
    dq 0                             ; tp_new
    dq 0                             ; tp_as_number
    dq memoryview_seq_methods        ; tp_as_sequence
    dq memoryview_mapping_methods    ; tp_as_mapping
    dq 0                             ; tp_base
    dq 0                             ; tp_dict
    dq 0                             ; tp_mro
    dq TYPE_FLAG_FINAL | TYPE_FLAG_HAVE_GC | TYPE_FLAG_WEAKREF | TYPE_FLAG_SEQUENCE ; tp_flags
    dq 0                             ; tp_bases
    dq memoryview_traverse      ; tp_traverse
    dq memoryview_clear         ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq memoryview_as_buffer     ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
align 8
memoryview_as_buffer:
    dq memoryview_bf_getbuffer
    dq memoryview_bf_releasebuffer
; The one-character format codes a view can carry, and the itemsize each one
; means in NATIVE terms -- which is the only mode cast() has, so `l` and `L`
; are eight bytes here as they are on any LP64 CPython.
;
; This table and memoryview_item_value / memoryview_ass_subscript share the
; same supported format set and must be updated together; each code (such as
; signed `b` vs unsigned `B`) carries its own entry and distinct `.format`.
; Every string is preceded by '@' so label - 1 holds "@<fmt>\0" for cast("@X").
global mv_format_B
db "@"
mv_format_c: db "c", 0
db "@"
mv_format_b: db "b", 0
db "@"
mv_format_B: db "B", 0
db "@"
mv_format_bool: db "?", 0
db "@"
mv_format_h: db "h", 0
db "@"
mv_format_H: db "H", 0
db "@"
mv_format_i: db "i", 0
db "@"
mv_format_I: db "I", 0
db "@"
mv_format_l: db "l", 0
db "@"
mv_format_L: db "L", 0
db "@"
mv_format_q: db "q", 0
db "@"
mv_format_Q: db "Q", 0
db "@"
mv_format_n: db "n", 0
db "@"
mv_format_N: db "N", 0
db "@"
mv_format_e: db "e", 0
db "@"
mv_format_f: db "f", 0
db "@"
mv_format_d: db "d", 0
db "@"
mv_format_P: db "P", 0

align 8
; One row per accepted code: the character, its itemsize, and the string the
; view reports.  Terminated by a zero character.
mv_format_table:
    db 'c', 1, 0, 0, 0, 0, 0, 0
    dq mv_format_c
    db 'b', 1, 0, 0, 0, 0, 0, 0
    dq mv_format_b
    db 'B', 1, 0, 0, 0, 0, 0, 0
    dq mv_format_B
    db '?', 1, 0, 0, 0, 0, 0, 0
    dq mv_format_bool
    db 'h', 2, 0, 0, 0, 0, 0, 0
    dq mv_format_h
    db 'H', 2, 0, 0, 0, 0, 0, 0
    dq mv_format_H
    db 'i', 4, 0, 0, 0, 0, 0, 0
    dq mv_format_i
    db 'I', 4, 0, 0, 0, 0, 0, 0
    dq mv_format_I
    db 'l', 8, 0, 0, 0, 0, 0, 0
    dq mv_format_l
    db 'L', 8, 0, 0, 0, 0, 0, 0
    dq mv_format_L
    db 'q', 8, 0, 0, 0, 0, 0, 0
    dq mv_format_q
    db 'Q', 8, 0, 0, 0, 0, 0, 0
    dq mv_format_Q
    db 'n', 8, 0, 0, 0, 0, 0, 0
    dq mv_format_n
    db 'N', 8, 0, 0, 0, 0, 0, 0
    dq mv_format_N
    db 'e', 2, 0, 0, 0, 0, 0, 0
    dq mv_format_e
    db 'f', 4, 0, 0, 0, 0, 0, 0
    dq mv_format_f
    db 'd', 8, 0, 0, 0, 0, 0, 0
    dq mv_format_d
    db 'P', 8, 0, 0, 0, 0, 0, 0
    dq mv_format_P
    db 0, 0, 0, 0, 0, 0, 0, 0
    dq 0

section .rodata

section .text

;; ============================================================================
;; mv_f16_to_f64(edi = uint16_t binary16) -> rax = IEEE-754 binary64 bit pattern
;; ============================================================================
DEF_FUNC_BARE_LOCAL mv_f16_to_f64
    movzx eax, di
    mov r8d, eax
    shr r8d, 15
    shl r8, 63                  ; r8 = sign << 63
    mov ecx, eax
    shr ecx, 10
    and ecx, 0x1F               ; ecx = exp5
    and eax, 0x3FF              ; eax = frac10
    test ecx, ecx
    jz .f16_zero_sub
    cmp ecx, 31
    je .f16_inf_nan
    ; Normal: exp64 = exp5 + 1008, frac64 = frac10 << 42
    add ecx, 1008
    shl rcx, 52
    shl rax, 42
    or rax, rcx
    or rax, r8
    ret
.f16_zero_sub:
    test eax, eax
    jnz .f16_subnorm
    mov rax, r8                 ; +-0.0
    ret
.f16_subnorm:
    bsr ecx, eax                ; highest set bit in 0..9
    mov edx, 10
    sub edx, ecx                ; shift = 10 - bsr (1..10)
    mov ecx, edx
    shl eax, cl
    and eax, 0x3FF              ; strip implicit leading 1
    mov ecx, 1009               ; 1023 - 14
    sub ecx, edx                ; exp64 = 1009 - shift
    shl rcx, 52
    shl rax, 42
    or rax, rcx
    or rax, r8
    ret
.f16_inf_nan:
    mov ecx, 0x7FF
    shl rcx, 52
    test eax, eax
    jz .f16_inf
    shl rax, 42
    mov edx, 1
    shl rdx, 51                 ; quiet NaN bit
    or rax, rdx
.f16_inf:
    or rax, rcx
    or rax, r8
    ret
END_FUNC mv_f16_to_f64

;; ============================================================================
;; mv_f64_to_f16(rdi = IEEE-754 binary64 bit pattern) -> eax = uint16_t or -1
;; Fails: -1 (overflow for finite float >= 65520.0)
;; ============================================================================
DEF_FUNC_BARE_LOCAL mv_f64_to_f16
    mov rax, rdi
    shr rax, 48
    and eax, 0x8000             ; r8d = sign16 (bit 15)
    mov r8d, eax
    mov rcx, rdi
    shr rcx, 52
    and ecx, 0x7FF              ; ecx = exp11
    mov r9, 0x000FFFFFFFFFFFFF
    and r9, rdi                 ; r9 = frac52
    cmp ecx, 0x7FF
    je .f64_inf_nan
    sub ecx, 1023               ; ecx = unbiased e
    cmp ecx, 15
    jg .f64_ovf
    cmp ecx, -14
    jl .f64_subnorm
    ; Normal half-float: round-to-nearest-even at bit 42.
    mov rax, r9
    shr rax, 42                 ; mant10
    mov rdx, 0x000003FFFFFFFFFF ; (1<<42) - 1
    and r9, rdx                 ; rem42
    mov r10, 0x0000020000000000 ; 1<<41 (halfway)
    cmp r9, r10
    jb .f64_norm_pack
    ja .f64_norm_inc
    test eax, 1
    jz .f64_norm_pack
.f64_norm_inc:
    inc eax
    cmp eax, 1024
    jl .f64_norm_pack
    xor eax, eax
    inc ecx
    cmp ecx, 15
    jg .f64_ovf
.f64_norm_pack:
    add ecx, 15
    shl ecx, 10
    or eax, ecx
    or eax, r8d
    ret
.f64_subnorm:
    cmp ecx, -25
    jl .f64_underflow
    ; mant64 = (1<<52) | frac52, shift = 28 - e (43..53)
    mov rax, 0x0010000000000000
    or r9, rax
    mov edx, 28
    sub edx, ecx                ; shift in 43..53
    mov ecx, edx
    mov rax, r9
    shr rax, cl                 ; q = mant64 >> shift
    mov r10d, 1
    shl r10, cl
    dec r10
    and r9, r10                 ; rem = mant64 & ((1<<shift)-1)
    dec ecx
    mov r10d, 1
    shl r10, cl                 ; half = 1 << (shift-1)
    cmp r9, r10
    jb .f64_sub_pack
    ja .f64_sub_inc
    test eax, 1
    jz .f64_sub_pack
.f64_sub_inc:
    inc eax
.f64_sub_pack:
    or eax, r8d                 ; q==1024 naturally sets exp=1, frac=0!
    ret
.f64_underflow:
    mov eax, r8d                ; +-0.0
    ret
.f64_inf_nan:
    test r9, r9
    jnz .f64_nan
    mov eax, r8d
    or eax, 0x7C00
    ret
.f64_nan:
    shr r9, 42
    mov eax, r8d
    or eax, 0x7E00
    or eax, r9d
    ret
.f64_ovf:
    mov eax, -1
    ret
END_FUNC mv_f64_to_f16

section .rodata
mv_fn_tobytes: db "tobytes", 0
mv_fn_cast:    db "cast", 0
mv_fn_init:    db "memoryview", 0
mv_kw_order:   db "order", 0
mv_kw_format:  db "format", 0
mv_kw_shape:   db "shape", 0
mv_kw_object:  db "object", 0

section .data
align 8
mv_tobytes_kwnames:
    dq mv_kw_order, 0
mv_cast_kwnames:
    dq mv_kw_format, mv_kw_shape, 0
mv_init_kwnames:
    dq mv_kw_object, 0

section .text
