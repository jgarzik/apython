; pyo/memoryview_nd.asm - Multi-dimensional memoryview support and _from_flags
;
; Implements N-D / 0-D cast(format, shape=...), order-aware tobytes(),
; nested tolist(), N-D shape/strides tuples, tuple indexing/assignment
; (including 0-D mv[()]), N-D equality comparison, and memoryview._from_flags.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern ap_malloc
extern ap_free
extern ap_memcpy
extern bool_false
extern bool_true
extern bytes_new
extern ellipsis_singleton
extern exc_IndexError_type
extern exc_NotImplementedError_type
extern exc_OverflowError_type
extern exc_restore
extern exc_TypeError_type
extern exc_ValueError_type
extern list_append
extern list_new
extern list_type
extern mbuf_from_object
extern memoryview_alloc_shared
extern memoryview_compute_contig
extern memoryview_decode_ptr
extern memoryview_from_mbuf
extern memoryview_from_object
extern memoryview_set_released
extern memoryview_store_ptr
extern memoryview_type
extern mv_native_fmtchar
extern obj_as_index
extern obj_as_index_seq
extern obj_decref
extern obj_richcompare
extern PyBuffer_FillContiguousStrides
extern PyBuffer_ToContiguous
extern set_exception
extern slice_indices
extern slice_type
extern snprintf
extern tuple_new
extern tuple_type

section .text

;; ============================================================================
;; memoryview_from_flags_fn(rdi = args, rsi = nargs) -> PyMemoryViewObject* or 0
;; Fails: 0
;; Classmethod memoryview._from_flags(object, flags) for PEP 688.
;; args[0] = cls, args[1] = object, args[2] = flags.
;; ============================================================================
MFF_OBJ   equ 8
MFF_FLAGS equ 16
MFF_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global memoryview_from_flags_fn
DEF_FUNC memoryview_from_flags_fn, MFF_FRAME
    push rbx
    NO_KEYWORDS_RET "_from_flags() takes no keyword arguments", .mff_fail
    cmp rsi, 3
    jne .mff_arity
    mov rax, [rdi + ARG1]
    mov [rbp - MFF_OBJ], rax
    mov rdi, [rdi + ARG2]
    call obj_as_index
    ERR_M1 .mff_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .mff_overflow
    mov [rbp - MFF_FLAGS], eax

    ; If object is already a memoryview, share its managed buffer directly
    ; (matches CPython PyMemoryView_FromObjectAndFlags).
    mov rdi, [rbp - MFF_OBJ]
    V_TEST_PTR rdi, rax
    ja .mff_via_mbuf
    IS_OBJ_TYPE rdi, memoryview_type
    jne .mff_via_mbuf
    call memoryview_from_object ; err: result propagated directly
    pop rbx
    leave
    ret

.mff_via_mbuf:
    mov rdi, [rbp - MFF_OBJ]
    mov esi, [rbp - MFF_FLAGS]
    call mbuf_from_object
    ERR_NULL .mff_fail
    mov rbx, rax
    mov rdi, rbx
    call memoryview_from_mbuf   ; err: returned after mbuf decref
    mov rdi, rbx
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.mff_arity:
    SET_EXC exc_TypeError_type, "_from_flags() takes exactly 2 arguments"
    jmp .mff_fail
.mff_overflow:
    SET_EXC exc_OverflowError_type, "buffer flags out of range"
.mff_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC memoryview_from_flags_fn

;; ============================================================================
;; mv_is_byte_format(rdi = format cstr) -> eax = 1 if 'b'/'B'/'c', else 0
;; ABI: leaf
;; ============================================================================
DEF_FUNC_BARE_LOCAL mv_is_byte_format
    xor eax, eax
    test rdi, rdi
    jz .mbf_no
    mov rdx, rdi
    cmp byte [rdx], '@'
    jne .mbf_chk
    inc rdx
.mbf_chk:
    movzx ecx, byte [rdx]
    cmp byte [rdx + 1], 0
    jne .mbf_no
    cmp cl, 'B'
    je .mbf_yes
    cmp cl, 'b'
    je .mbf_yes
    cmp cl, 'c'
    je .mbf_yes
.mbf_no:
    ret
.mbf_yes:
    mov eax, 1
    ret
END_FUNC mv_is_byte_format

;; ============================================================================
;; memoryview_nd_cast(rdi = self, rsi = fmt_cstr, rdx = itemsize,
;;                    rcx = shape Value or 0) -> new PyMemoryViewObject* or 0
;; Fails: 0
;; ============================================================================
MNDC_SELF   equ 8
MNDC_FMT    equ 16
MNDC_SIZE   equ 24
MNDC_SHOBJ  equ 32
MNDC_NDIM   equ 40
MNDC_PROD   equ 48
MNDC_ZERO   equ 56
MNDC_DIMS   equ 568             ; int64[64] at [rbp-568..rbp-56]
MNDC_FRAME  equ 576             ; + 2 pushes (rbx, r12) = 592, 16-aligned
global memoryview_nd_cast
DEF_FUNC memoryview_nd_cast, MNDC_FRAME
    push rbx
    push r12
    mov [rbp - MNDC_SELF], rdi
    mov [rbp - MNDC_FMT], rsi
    mov [rbp - MNDC_SIZE], rdx
    mov [rbp - MNDC_SHOBJ], rcx

    ; Source must be C-contiguous (and not restricted, checked in alloc_shared)
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jz .mndc_not_contig

    ; Format compatibility: at least one side must be a byte format ('b'/'B'/'c')
    ; for every source ndim (including 1-D -> 1-D).
    mov rdi, [rdi + PyMemoryViewObject.mv_format]
    call mv_is_byte_format
    test eax, eax
    jnz .mndc_fmt_ok
    mov rdi, [rbp - MNDC_FMT]
    call mv_is_byte_format
    test eax, eax
    jnz .mndc_fmt_ok
    jmp .mndc_non_byte
.mndc_fmt_ok:

    mov rcx, [rbp - MNDC_SHOBJ]
    test rcx, rcx
    jz .mndc_1d

    ; Validate shape is list or tuple
    V_TEST_PTR rcx, rax
    ja .mndc_bad_shape_type
    mov rax, [rcx + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rax, rdx
    je .mndc_shape_tuple
    lea rdx, [rel list_type]
    cmp rax, rdx
    jne .mndc_bad_shape_type
    mov r12, [rcx + PyListObject.ob_size]
    mov rbx, [rcx + PyListObject.ob_item]
    jmp .mndc_have_seq
.mndc_shape_tuple:
    mov r12, [rcx + PyTupleObject.ob_size]
    mov rbx, [rcx + PyTupleObject.ob_item]

.mndc_have_seq:
    cmp r12, PyBUF_MAX_NDIM
    jg .mndc_too_many_dims
    ; CPython forbids ND -> ND casts (only 1D -> ND, ND -> 1D, 0D <-> 1D)
    mov rdi, [rbp - MNDC_SELF]
    cmp qword [rdi + PyMemoryViewObject.mv_ndim], 1
    jle .mndc_ndim_ok
    cmp r12, 1
    jg .mndc_nd_to_nd
.mndc_ndim_ok:
    ; CPython refuses explicit shape on a zero-length view
    cmp qword [rdi + PyMemoryViewObject.mv_len], 0
    je .mndc_zero_src
    mov [rbp - MNDC_NDIM], r12
    test r12, r12
    jz .mndc_0d

    ; Parse each dimension in shape[0..ndim-1] (every element must be > 0)
    mov qword [rbp - MNDC_PROD], 1
    xor r8d, r8d
.mndc_dim_loop:
    cmp r8, r12
    jge .mndc_dims_done
    push r8
    sub rsp, 8
    mov rdi, [rbx + r8*8]
    call obj_as_index
    add rsp, 8
    pop r8
    ERR_M1 .mndc_fail
    ; Re-check self still live (element's __index__ could release self)
    mov rdi, [rbp - MNDC_SELF]
    MV_LIVE_OR rdi, .mndc_released
    test rax, rax
    jle .mndc_neg_dim
    mov [rbp - MNDC_DIMS + r8*8], rax
    mov rcx, [rbp - MNDC_PROD]
    imul rcx, rax
    jo .mndc_prod_overflow
    mov [rbp - MNDC_PROD], rcx
    inc r8
    jmp .mndc_dim_loop

.mndc_dims_done:
    mov rdi, [rbp - MNDC_SELF]
    ; product * itemsize must equal mv_len
    mov rax, [rbp - MNDC_PROD]
    imul rax, [rbp - MNDC_SIZE]
    jo .mndc_prod_overflow
    cmp rax, [rdi + PyMemoryViewObject.mv_len]
    jne .mndc_bad_prod
    jmp .mndc_build

.mndc_0d:
    ; 0-D cast requires mv_len == itemsize
    mov rdi, [rbp - MNDC_SELF]
    mov rax, [rbp - MNDC_SIZE]
    cmp rax, [rdi + PyMemoryViewObject.mv_len]
    jne .mndc_bad_prod
    jmp .mndc_build

.mndc_1d:
    ; No shape argument -> 1-D view of (mv_len / itemsize,)
    mov rdi, [rbp - MNDC_SELF]
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    xor edx, edx
    div qword [rbp - MNDC_SIZE]
    test rdx, rdx
    jnz .mndc_bad_len
    mov qword [rbp - MNDC_NDIM], 1
    mov [rbp - MNDC_DIMS], rax

.mndc_build:
    mov rdi, [rbp - MNDC_SELF]
    call memoryview_alloc_shared
    ERR_NULL .mndc_fail
    mov rbx, rax
    ; Free any N-D arrays or owned format string copied from self
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_ARRAYS
    jz .mndc_chk_fmt
    and qword [rbx + PyMemoryViewObject.mv_flags], ~MV_FLAG_OWNS_ARRAYS
    mov rdi, [rbx + PyMemoryViewObject.mv_shape]
    call ap_free
    mov qword [rbx + PyMemoryViewObject.mv_shape], 0
    mov qword [rbx + PyMemoryViewObject.mv_strides], 0
.mndc_chk_fmt:
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_FORMAT
    jz .mndc_set_meta
    and qword [rbx + PyMemoryViewObject.mv_flags], ~MV_FLAG_OWNS_FORMAT
    mov rdi, [rbx + PyMemoryViewObject.mv_format]
    mov qword [rbx + PyMemoryViewObject.mv_format], 0
    call ap_free

.mndc_set_meta:
    mov rax, [rbp - MNDC_SIZE]
    mov [rbx + PyMemoryViewObject.mv_itemsize], rax
    mov rax, [rbp - MNDC_FMT]
    mov [rbx + PyMemoryViewObject.mv_format], rax
    mov r12, [rbp - MNDC_NDIM]
    mov [rbx + PyMemoryViewObject.mv_ndim], r12
    mov qword [rbx + PyMemoryViewObject.mv_stride], 1

    test r12, r12
    jz .mndc_fin_0d
    cmp r12, 1
    je .mndc_fin_1d

    ; ndim > 1: allocate 2 * ndim * 8 bytes for shape + strides
    mov rdi, r12
    shl rdi, 4
    call ap_malloc
    mov [rbx + PyMemoryViewObject.mv_shape], rax
    lea rdx, [rax + r12*8]
    mov [rbx + PyMemoryViewObject.mv_strides], rdx
    or qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_OWNS_ARRAYS
    mov rdi, rax
    lea rsi, [rbp - MNDC_DIMS]
    mov rdx, r12
    shl rdx, 3
    call ap_memcpy
    mov edi, r12d
    mov rsi, [rbx + PyMemoryViewObject.mv_shape]
    mov rdx, [rbx + PyMemoryViewObject.mv_strides]
    mov rcx, [rbx + PyMemoryViewObject.mv_itemsize]
    mov r8b, 'C'
    call PyBuffer_FillContiguousStrides
    mov rdi, rbx
    call memoryview_compute_contig
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.mndc_fin_0d:
    mov qword [rbx + PyMemoryViewObject.mv_shape], 0
    mov qword [rbx + PyMemoryViewObject.mv_strides], 0
    or qword [rbx + PyMemoryViewObject.mv_flags], \
        MV_FLAG_C_CONTIG | MV_FLAG_F_CONTIG | MV_FLAG_ANY_CONTIG
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.mndc_fin_1d:
    mov rax, [rbp - MNDC_DIMS]
    mov [rbx + PyMemoryViewObject.mv_small_shape], rax
    lea rcx, [rbx + PyMemoryViewObject.mv_small_shape]
    mov [rbx + PyMemoryViewObject.mv_shape], rcx
    mov rax, [rbx + PyMemoryViewObject.mv_itemsize]
    mov [rbx + PyMemoryViewObject.mv_small_stride], rax
    lea rcx, [rbx + PyMemoryViewObject.mv_small_stride]
    mov [rbx + PyMemoryViewObject.mv_strides], rcx
    or qword [rbx + PyMemoryViewObject.mv_flags], \
        MV_FLAG_C_CONTIG | MV_FLAG_F_CONTIG | MV_FLAG_ANY_CONTIG
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.mndc_not_contig:
    SET_EXC exc_TypeError_type, "memoryview: casts are restricted to C-contiguous views"
    jmp .mndc_fail
.mndc_non_byte:
    SET_EXC exc_TypeError_type, "memoryview: cannot cast between two non-byte formats"
    jmp .mndc_fail
.mndc_nd_to_nd:
    SET_EXC exc_TypeError_type, "memoryview: cast must be 1D -> ND or ND -> 1D"
    jmp .mndc_fail
.mndc_zero_src:
    SET_EXC exc_TypeError_type, "memoryview: cannot cast view with zeros in shape or strides"
    jmp .mndc_fail
.mndc_bad_shape_type:
    SET_EXC exc_TypeError_type, "shape must be a list or a tuple"
    jmp .mndc_fail
.mndc_too_many_dims:
    SET_EXC exc_ValueError_type, "memoryview: number of dimensions must not exceed 64"
    jmp .mndc_fail
.mndc_neg_dim:
    SET_EXC exc_ValueError_type, "memoryview.cast(): elements of shape must be integers > 0"
    jmp .mndc_fail
.mndc_prod_overflow:
    SET_EXC exc_ValueError_type, "memoryview: product(shape) * itemsize > PY_SSIZE_T_MAX"
    jmp .mndc_fail
.mndc_bad_prod:
    SET_EXC exc_TypeError_type, "memoryview: product(shape) * itemsize != buffer size"
    jmp .mndc_fail
.mndc_bad_len:
    SET_EXC exc_TypeError_type, "memoryview: length is not a multiple of itemsize"
    jmp .mndc_fail
.mndc_released:
    call memoryview_set_released
.mndc_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC memoryview_nd_cast

;; ============================================================================
;; memoryview_nd_tobytes(rdi = self, sil = order 'C'/'F'/'A') -> bytes or 0
;; Fails: 0
;; ============================================================================
MNTB_SELF  equ 8
MNTB_ORDER equ 16
MNTB_OUT   equ 24
MNTB_VIEW  equ 120              ; Py_buffer (96 bytes)
MNTB_FRAME equ 128              ; + 0 pushes = 128, 16-aligned
global memoryview_nd_tobytes
DEF_FUNC memoryview_nd_tobytes, MNTB_FRAME
    mov [rbp - MNTB_SELF], rdi
    movzx eax, sil
    mov [rbp - MNTB_ORDER], rax

    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .mntb_unlock_released
    mov rax, [rdi + PyMemoryViewObject.mv_buf]
    mov [rbp - MNTB_VIEW + Py_buffer.buf], rax
    mov qword [rbp - MNTB_VIEW + Py_buffer.obj], 0
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    mov [rbp - MNTB_VIEW + Py_buffer.len], rax
    mov rax, [rdi + PyMemoryViewObject.mv_itemsize]
    mov [rbp - MNTB_VIEW + Py_buffer.itemsize], rax
    mov eax, dword [rdi + PyMemoryViewObject.mv_readonly]
    mov [rbp - MNTB_VIEW + Py_buffer.readonly], eax
    mov eax, dword [rdi + PyMemoryViewObject.mv_ndim]
    mov [rbp - MNTB_VIEW + Py_buffer.ndim], eax
    mov rax, [rdi + PyMemoryViewObject.mv_format]
    mov [rbp - MNTB_VIEW + Py_buffer.format], rax
    mov rax, [rdi + PyMemoryViewObject.mv_shape]
    mov [rbp - MNTB_VIEW + Py_buffer.shape], rax
    mov rax, [rdi + PyMemoryViewObject.mv_strides]
    mov [rbp - MNTB_VIEW + Py_buffer.strides], rax
    mov qword [rbp - MNTB_VIEW + Py_buffer.suboffsets], 0

    mov rdi, [rbp - MNTB_VIEW + Py_buffer.len]
    call bytes_new
    test rax, rax
    jz .mntb_unlock_fail
    mov [rbp - MNTB_OUT], rax

    lea rdi, [rax + PyBytesObject.data]
    lea rsi, [rbp - MNTB_VIEW]
    mov rdx, [rbp - MNTB_VIEW + Py_buffer.len]
    mov cl, byte [rbp - MNTB_ORDER]
    call PyBuffer_ToContiguous
    ERR_M1 .mntb_copy_err

    mov rdi, [rbp - MNTB_SELF]
    OBJ_UNLOCK rdi
    mov rax, [rbp - MNTB_OUT]
    leave
    ret
.mntb_copy_err:
    mov rdi, [rbp - MNTB_SELF]
    OBJ_UNLOCK rdi
    mov rdi, [rbp - MNTB_OUT]
    call obj_decref
    RET_NULL
    leave
    ret
.mntb_unlock_released:
    OBJ_UNLOCK rdi
    call memoryview_set_released
    RET_NULL
    leave
    ret
.mntb_unlock_fail:
    mov rdi, [rbp - MNTB_SELF]
    OBJ_UNLOCK rdi
    RET_NULL
    leave
    ret
END_FUNC memoryview_nd_tobytes

;; ============================================================================
;; memoryview_nd_shape_tuple(rdi = self) -> tuple or 0
;; memoryview_nd_strides_tuple(rdi = self) -> tuple or 0
;; Fails: 0
;; ============================================================================
MNST_SELF  equ 8
MNST_ARR   equ 16
MNST_TUP   equ 24
MNST_FRAME equ 24               ; + 1 push (rbx) = 32, 16-aligned
DEF_FUNC_LOCAL mv_i64_array_tuple, MNST_FRAME
    push rbx
    mov [rbp - MNST_SELF], rdi
    mov [rbp - MNST_ARR], rsi
    mov rbx, [rdi + PyMemoryViewObject.mv_ndim]
    mov rdi, rbx
    call tuple_new
    test rax, rax
    jz .mat_fail
    mov [rbp - MNST_TUP], rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rbp - MNST_ARR]
    xor ecx, ecx
.mat_loop:
    cmp rcx, rbx
    jge .mat_done
    mov rdx, [r9 + rcx*8]
    push rcx
    push r8
    push r9
    sub rsp, 8
    V_PACK_I64 rdx, rcx
    add rsp, 8
    pop r9
    pop r8
    pop rcx
    mov [r8 + rcx*8], rdx
    inc rcx
    jmp .mat_loop
.mat_done:
    mov rax, [rbp - MNST_TUP]
    pop rbx
    leave
    ret
.mat_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC mv_i64_array_tuple

;; memoryview_nd_shape_tuple(rdi = self) -> tuple or 0
;; Fails: 0
global memoryview_nd_shape_tuple
DEF_FUNC memoryview_nd_shape_tuple
    MV_LIVE_OR rdi, .mnsh_rel
    mov rsi, [rdi + PyMemoryViewObject.mv_shape]
    call mv_i64_array_tuple     ; err: result propagated directly
    leave
    ret
.mnsh_rel:
    call memoryview_set_released
    RET_NULL
    leave
    ret
END_FUNC memoryview_nd_shape_tuple

;; memoryview_nd_strides_tuple(rdi = self) -> tuple or 0
;; Fails: 0
global memoryview_nd_strides_tuple
DEF_FUNC memoryview_nd_strides_tuple
    MV_LIVE_OR rdi, .mnst_rel
    mov rsi, [rdi + PyMemoryViewObject.mv_strides]
    call mv_i64_array_tuple     ; err: result propagated directly
    leave
    ret
.mnst_rel:
    call memoryview_set_released
    RET_NULL
    leave
    ret
END_FUNC memoryview_nd_strides_tuple

;; ============================================================================
;; memoryview_nd_tolist(rdi = self) -> Value (scalar for 0-D, nested list for N-D)
;; Fails: 0
;; ============================================================================
MNLR_SELF  equ 8
MNLR_PTR   equ 16
MNLR_DIM   equ 24
MNLR_OUT   equ 32
MNLR_N     equ 40
MNLR_STRD  equ 48
MNLR_FRAME equ 56               ; + 1 push (rbx) = 64, 16-aligned
DEF_FUNC_LOCAL mv_nd_tolist_rec, MNLR_FRAME
    push rbx
    mov [rbp - MNLR_SELF], rdi
    mov [rbp - MNLR_PTR], rsi
    mov [rbp - MNLR_DIM], rdx

    cmp rdx, [rdi + PyMemoryViewObject.mv_ndim]
    jge .mnlr_scalar

    mov rax, [rdi + PyMemoryViewObject.mv_shape]
    mov rcx, [rax + rdx*8]
    mov [rbp - MNLR_N], rcx
    mov rax, [rdi + PyMemoryViewObject.mv_strides]
    mov rcx, [rax + rdx*8]
    mov [rbp - MNLR_STRD], rcx

    xor edi, edi
    call list_new
    test rax, rax
    jz .mnlr_fail
    mov [rbp - MNLR_OUT], rax

    xor ebx, ebx
.mnlr_loop:
    cmp rbx, [rbp - MNLR_N]
    jge .mnlr_done
    mov rdi, [rbp - MNLR_SELF]
    MV_LIVE_OR rdi, .mnlr_rel_drop
    mov rsi, [rbp - MNLR_PTR]
    mov rax, rbx
    imul rax, [rbp - MNLR_STRD]
    add rsi, rax
    mov rdx, [rbp - MNLR_DIM]
    inc rdx
    call mv_nd_tolist_rec
    ERR_NULL .mnlr_drop_fail
    mov rdi, [rbp - MNLR_OUT]
    mov rsi, rax
    push rsi
    sub rsp, 8
    call list_append            ; err: internal list cannot be under sort
    add rsp, 8
    pop rsi
    DECREF_V rsi, rcx
    inc rbx
    jmp .mnlr_loop
.mnlr_done:
    mov rax, [rbp - MNLR_OUT]
    pop rbx
    leave
    ret
.mnlr_scalar:
    call memoryview_decode_ptr  ; err: result propagated directly
    pop rbx
    leave
    ret
.mnlr_rel_drop:
    call memoryview_set_released
.mnlr_drop_fail:
    mov rdi, [rbp - MNLR_OUT]
    call obj_decref
.mnlr_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC mv_nd_tolist_rec

;; memoryview_nd_tolist(rdi = self) -> Value or 0
;; Fails: 0
global memoryview_nd_tolist
DEF_FUNC memoryview_nd_tolist
    MV_LIVE_OR rdi, .mntl_rel
    mov rsi, [rdi + PyMemoryViewObject.mv_buf]
    xor edx, edx
    call mv_nd_tolist_rec       ; err: result propagated directly
    leave
    ret
.mntl_rel:
    call memoryview_set_released
    RET_NULL
    leave
    ret
END_FUNC memoryview_nd_tolist

;; ============================================================================
;; mv_resolve_tuple_ptr(rdi = self, rsi = tuple key) -> rax = byte ptr or 0
;; Fails: 0
;; Validates tuple key against self's shape/strides, re-checking MV_LIVE_OR
;; after every element's __index__ call.
;; ============================================================================
MRTP_SELF  equ 8
MRTP_TUP   equ 16
MRTP_N     equ 24
MRTP_OFF   equ 32
MRTP_FRAME equ 40               ; + 1 push (rbx) = 48, 16-aligned
DEF_FUNC_LOCAL mv_resolve_tuple_ptr, MRTP_FRAME
    push rbx
    mov [rbp - MRTP_SELF], rdi
    mov [rbp - MRTP_TUP], rsi
    mov rcx, [rsi + PyTupleObject.ob_size]
    mov [rbp - MRTP_N], rcx
    mov rdx, [rdi + PyMemoryViewObject.mv_ndim]

    test rdx, rdx
    jz .mrtp_0d
    test rcx, rcx
    jz .mrtp_subview
    ; Classify slices in tuple keys (CPython):
    ;   all elements are slice -> NotImplementedError (multi-dim slicing)
    ;   mixed slice + non-slice -> TypeError (invalid slice key)
    mov r8, [rsi + PyTupleObject.ob_item]
    lea r9, [rel slice_type]
    xor eax, eax
    xor r11d, r11d              ; count of slice elements
.mrtp_chk_slice:
    cmp rax, rcx
    jge .mrtp_slice_classified
    mov r10, [r8 + rax*8]
    V_TEST_PTR r10, rdx
    ja .mrtp_chk_slice_next
    cmp [r10 + PyObject.ob_type], r9
    jne .mrtp_chk_slice_next
    inc r11
.mrtp_chk_slice_next:
    inc rax
    jmp .mrtp_chk_slice
.mrtp_slice_classified:
    test r11, r11
    jz .mrtp_chk_ndim
    cmp r11, rcx
    je .mrtp_slice_notimpl
    SET_EXC exc_TypeError_type, "memoryview: invalid slice key"
    jmp .mrtp_fail
.mrtp_chk_ndim:
    mov rdx, [rdi + PyMemoryViewObject.mv_ndim]
    cmp rcx, rdx
    jg .mrtp_too_many
    jl .mrtp_subview

    mov qword [rbp - MRTP_OFF], 0
    xor ebx, ebx
.mrtp_loop:
    cmp rbx, [rbp - MRTP_N]
    jge .mrtp_done
    mov rax, [rbp - MRTP_TUP]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rbx*8]
    ; Reject slices in tuple keys
    V_TEST_PTR rdi, rcx
    ja .mrtp_not_slice
    IS_OBJ_TYPE rdi, slice_type
    je .mrtp_slice_notimpl
.mrtp_not_slice:
    xor esi, esi
    call obj_as_index_seq
    ERR_M1 .mrtp_fail
    ; __index__ may have released self
    mov rdi, [rbp - MRTP_SELF]
    MV_LIVE_OR rdi, .mrtp_released
    mov r8, [rdi + PyMemoryViewObject.mv_shape]
    mov rcx, [r8 + rbx*8]       ; shape[k]
    test rax, rax
    jns .mrtp_chk_hi
    add rax, rcx
.mrtp_chk_hi:
    test rax, rax
    js .mrtp_oob
    cmp rax, rcx
    jge .mrtp_oob
    mov r9, [rdi + PyMemoryViewObject.mv_strides]
    imul rax, [r9 + rbx*8]
    add [rbp - MRTP_OFF], rax
    inc rbx
    jmp .mrtp_loop

.mrtp_done:
    mov rdi, [rbp - MRTP_SELF]
    MV_LIVE_OR rdi, .mrtp_released
    mov rax, [rdi + PyMemoryViewObject.mv_buf]
    add rax, [rbp - MRTP_OFF]
    pop rbx
    leave
    ret

.mrtp_0d:
    test rcx, rcx
    jnz .mrtp_bad_0d
    mov rax, [rdi + PyMemoryViewObject.mv_buf]
    pop rbx
    leave
    ret
.mrtp_bad_0d:
    SET_EXC exc_TypeError_type, "invalid indexing of 0-dim memory"
    jmp .mrtp_fail
.mrtp_too_many:
    TS_LEA rdi, ts_errbuf
    mov esi, 256
    CSTRING rdx, "cannot index %ld-dimension view with %ld-element tuple"
    mov rax, [rbp - MRTP_SELF]
    mov rcx, [rax + PyMemoryViewObject.mv_ndim]
    mov rax, [rbp - MRTP_TUP]
    mov r8, [rax + PyTupleObject.ob_size]
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_TypeError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .mrtp_fail
.mrtp_subview:
    SET_EXC exc_NotImplementedError_type, "multi-dimensional sub-views are not implemented"
    jmp .mrtp_fail
.mrtp_slice_notimpl:
    SET_EXC exc_NotImplementedError_type, "multi-dimensional slicing is not implemented"
    jmp .mrtp_fail
.mrtp_oob:
    TS_LEA rdi, ts_errbuf
    mov esi, 256
    CSTRING rdx, "index out of bounds on dimension %ld"
    lea rcx, [rbx + 1]
    xor eax, eax
    call snprintf
    lea rdi, [rel exc_IndexError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .mrtp_fail
.mrtp_released:
    call memoryview_set_released
.mrtp_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC mv_resolve_tuple_ptr

;; ============================================================================
;; mv_nd_slice_dim0(rdi = self, rsi = slice) -> new N-D PyMemoryViewObject* or 0
;; Fails: 0
;; Slices an N-D memoryview (ndim > 1) along dimension 0, matching CPython's
;; init_slice() on dimension 0.
;; ============================================================================
MNS0_SELF  equ 8
MNS0_KEY   equ 16
MNS0_NEW   equ 24
MNS0_START equ 32
MNS0_STEP  equ 40
MNS0_COUNT equ 48
MNS0_FRAME equ 48               ; + 2 pushes (rbx, r12) = 64, 16-aligned
DEF_FUNC_LOCAL mv_nd_slice_dim0, MNS0_FRAME
    push rbx
    push r12
    mov [rbp - MNS0_SELF], rdi
    mov [rbp - MNS0_KEY], rsi

    ; Pin shared mbuf before slice_indices runs (gh-92888)
    call memoryview_alloc_shared
    ERR_NULL .mns0_fail
    mov [rbp - MNS0_NEW], rax
    mov rbx, rax

    mov rdi, [rbp - MNS0_KEY]
    mov rcx, [rbx + PyMemoryViewObject.mv_shape]
    mov rsi, [rcx]              ; shape[0]
    call slice_indices          ; rax=start, rdx=stop, rcx=step
    ERR_M1 .mns0_drop_fail
    test rcx, rcx
    jz .mns0_drop_fail
    mov [rbp - MNS0_START], rax
    mov [rbp - MNS0_STEP], rcx

    ; Compute slicelength
    sub rdx, rax                ; stop - start
    test rcx, rcx
    js .mns0_neg_step
    test rdx, rdx
    jle .mns0_zero
    add rdx, rcx
    dec rdx
    jmp .mns0_div
.mns0_neg_step:
    test rdx, rdx
    jge .mns0_zero
    add rdx, rcx
    inc rdx
.mns0_div:
    mov rax, rdx
    cqo
    idiv rcx
    jmp .mns0_have_cnt
.mns0_zero:
    xor eax, eax
.mns0_have_cnt:
    mov [rbp - MNS0_COUNT], rax

    ; Update new view's shape[0], strides[0], buf, and len
    mov r12, [rbx + PyMemoryViewObject.mv_shape]
    mov r8, [r12]               ; old shape[0]
    mov [r12], rax              ; new shape[0] = slicelength
    mov r9, [rbx + PyMemoryViewObject.mv_strides]
    mov r10, [r9]               ; old strides[0]
    mov rcx, [rbp - MNS0_STEP]
    imul rcx, r10
    mov [r9], rcx               ; new strides[0] = old strides[0] * step

    ; new buf = old buf + start * old_strides[0] (when slicelength > 0)
    test rax, rax
    jz .mns0_set_len
    mov rcx, [rbp - MNS0_START]
    imul rcx, r10
    add [rbx + PyMemoryViewObject.mv_buf], rcx

.mns0_set_len:
    ; new len = (old_len / old_shape[0]) * slicelength
    test r8, r8
    jz .mns0_len_zero
    mov rax, [rbx + PyMemoryViewObject.mv_len]
    xor edx, edx
    div r8
    imul rax, [rbp - MNS0_COUNT]
    jmp .mns0_store_len
.mns0_len_zero:
    xor eax, eax
.mns0_store_len:
    mov [rbx + PyMemoryViewObject.mv_len], rax

    mov rdi, rbx
    call memoryview_compute_contig
    mov qword [rbx + PyMemoryViewObject.mv_stride], 1
    test qword [rbx + PyMemoryViewObject.mv_flags], MV_FLAG_C_CONTIG
    jnz .mns0_ret
    mov qword [rbx + PyMemoryViewObject.mv_stride], 0
.mns0_ret:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.mns0_drop_fail:
    mov rdi, [rbp - MNS0_NEW]
    call obj_decref
.mns0_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC mv_nd_slice_dim0

;; ============================================================================
;; memoryview_nd_subscr_get(rdi = self, rsi = key Value) -> Value or 0
;; Fails: 0
;; Handles 0-D views, N-D views (ndim > 1), and tuple keys on 1-D views.
;; ============================================================================
MNSG_SELF  equ 8
MNSG_KEY   equ 16
MNSG_FRAME equ 16               ; + 0 pushes = 16, 16-aligned
global memoryview_nd_subscr_get
DEF_FUNC memoryview_nd_subscr_get, MNSG_FRAME
    mov [rbp - MNSG_SELF], rdi
    mov [rbp - MNSG_KEY], rsi
    MV_LIVE_OR rdi, .mnsg_rel

    V_TEST_PTR rsi, rax
    ja .mnsg_non_tuple
    IS_OBJ_TYPE rsi, tuple_type
    jne .mnsg_non_tuple

    call mv_resolve_tuple_ptr
    ERR_NULL .mnsg_fail
    mov rdi, [rbp - MNSG_SELF]
    mov rsi, rax
    call memoryview_decode_ptr  ; err: result propagated directly
    leave
    ret

.mnsg_non_tuple:
    cmp qword [rdi + PyMemoryViewObject.mv_ndim], 0
    je .mnsg_0d_key
    ; ndim > 1 with non-tuple key
    V_TEST_PTR rsi, rax
    ja .mnsg_chk_idx
    IS_OBJ_TYPE rsi, slice_type
    je .mnsg_slice_dim0
    CMP_SYM rsi, ellipsis_singleton
    je .mnsg_bad_key
.mnsg_chk_idx:
    ; Integer / __index__ key -> NotImplementedError; other types -> TypeError
    mov rdi, rsi
    call obj_as_index
    ERR_M1 .mnsg_idx_err
    SET_EXC exc_NotImplementedError_type, "multi-dimensional sub-views are not implemented"
    jmp .mnsg_fail
.mnsg_idx_err:
    ; Keep TypeError/IndexError/etc. from obj_as_index
    jmp .mnsg_fail
.mnsg_slice_dim0:
    call mv_nd_slice_dim0       ; err: result propagated directly
    leave
    ret
.mnsg_0d_key:
    ; 0-D memoryview[Ellipsis] returns a new 0-D view sharing mbuf
    CMP_SYM rsi, ellipsis_singleton
    jne .mnsg_bad_0d
    call memoryview_alloc_shared ; err: result propagated directly
    leave
    ret
.mnsg_bad_key:
    SET_EXC exc_TypeError_type, "memoryview: invalid slice key"
    jmp .mnsg_fail
.mnsg_bad_0d:
    SET_EXC exc_TypeError_type, "invalid indexing of 0-dim memory"
    jmp .mnsg_fail
.mnsg_rel:
    call memoryview_set_released
.mnsg_fail:
    RET_NULL
    leave
    ret
END_FUNC memoryview_nd_subscr_get

;; ============================================================================
;; memoryview_nd_subscr_set(rdi = self, rsi = key Value, rdx = val Value)
;;   -> rax = 0 ok, -1 err
;; Fails: -1
;; ============================================================================
MNSS_SELF  equ 8
MNSS_KEY   equ 16
MNSS_VAL   equ 24
MNSS_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
global memoryview_nd_subscr_set
DEF_FUNC memoryview_nd_subscr_set, MNSS_FRAME
    mov [rbp - MNSS_SELF], rdi
    mov [rbp - MNSS_KEY], rsi
    mov [rbp - MNSS_VAL], rdx
    MV_LIVE_OR rdi, .mnss_rel
    cmp qword [rdi + PyMemoryViewObject.mv_readonly], 0
    jne .mnss_ro

    V_TEST_PTR rsi, rax
    ja .mnss_non_tuple
    IS_OBJ_TYPE rsi, tuple_type
    jne .mnss_non_tuple

    call mv_resolve_tuple_ptr
    ERR_NULL .mnss_fail
    mov rdi, [rbp - MNSS_SELF]
    mov rsi, rax
    mov rdx, [rbp - MNSS_VAL]
    call memoryview_store_ptr   ; err: return code propagated directly
    leave
    ret

.mnss_non_tuple:
    cmp qword [rdi + PyMemoryViewObject.mv_ndim], 0
    je .mnss_0d_key
    V_TEST_PTR rsi, rax
    ja .mnss_subview
    IS_OBJ_TYPE rsi, slice_type
    je .mnss_slice_ni
.mnss_subview:
    SET_EXC exc_NotImplementedError_type, "multi-dimensional sub-views are not implemented"
    jmp .mnss_fail
.mnss_slice_ni:
    SET_EXC exc_NotImplementedError_type, "multi-dimensional slicing is not implemented"
    jmp .mnss_fail
.mnss_0d_key:
    CMP_SYM rsi, ellipsis_singleton
    jne .mnss_bad_0d
    mov rsi, [rdi + PyMemoryViewObject.mv_buf]
    mov rdx, [rbp - MNSS_VAL]
    call memoryview_store_ptr   ; err: return code propagated directly
    leave
    ret
.mnss_bad_0d:
    SET_EXC exc_TypeError_type, "invalid indexing of 0-dim memory"
    jmp .mnss_fail
.mnss_ro:
    SET_EXC exc_TypeError_type, "cannot modify read-only memory"
    jmp .mnss_fail
.mnss_rel:
    call memoryview_set_released
.mnss_fail:
    mov rax, -1
    leave
    ret
END_FUNC memoryview_nd_subscr_set

;; ============================================================================
;; memoryview_nd_eq(rdi = left mv, rsi = right Value, edx = PY_EQ / PY_NE)
;;   -> rax = bool Value (or 0 on NotImplemented/error)
;; Fails: 0?
;; General memoryview equality across all dimensions, formats, and buffer
;; exporters. Returns 0 with no exception pending when right is not a buffer.
;; ============================================================================
MNEQ_L     equ 8
MNEQ_R     equ 16
MNEQ_OP    equ 24
MNEQ_NDIM  equ 32
MNEQ_LV    equ 40
MNEQ_RV    equ 48
MNEQ_TMP   equ 56               ; owned temporary memoryview for non-mv right
MNEQ_IDX   equ 576              ; int64[64] odometer (512 bytes)
MNEQ_FRAME equ 576              ; + 4 pushes (rbx, r12, r13, r14) = 608, 16-aligned
global memoryview_nd_eq
DEF_FUNC memoryview_nd_eq, MNEQ_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - MNEQ_L], rdi
    mov [rbp - MNEQ_R], rsi
    mov [rbp - MNEQ_OP], edx
    mov qword [rbp - MNEQ_TMP], 0

    ; Released left view equals only itself.
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jz .mneq_l_live
    cmp rdi, rsi
    je .mneq_equal
    jmp .mneq_unequal
.mneq_l_live:

    ; Acquire a memoryview for non-memoryview buffer exporters.
    V_TEST_PTR rsi, rax
    ja .mneq_not_buf
    IS_OBJ_TYPE rsi, memoryview_type
    je .mneq_r_is_mv

    mov rdi, rsi
    call memoryview_from_object
    ERR_NULL .mneq_not_buf_clear
    mov [rbp - MNEQ_TMP], rax
    mov [rbp - MNEQ_R], rax
    mov rsi, rax
    mov rdi, [rbp - MNEQ_L]
    ; right.__buffer__() may have released left.
    test qword [rdi + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .mneq_unequal
    jmp .mneq_both_live

.mneq_r_is_mv:
    ; Released right view cannot equal a live left view.
    test qword [rsi + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .mneq_unequal

.mneq_both_live:
    ; Compare ndim and shape[0..ndim-1]
    mov rcx, [rdi + PyMemoryViewObject.mv_ndim]
    cmp rcx, [rsi + PyMemoryViewObject.mv_ndim]
    jne .mneq_unequal
    mov [rbp - MNEQ_NDIM], rcx
    test rcx, rcx
    jz .mneq_chk_fmts

    mov r8, [rdi + PyMemoryViewObject.mv_shape]
    mov r9, [rsi + PyMemoryViewObject.mv_shape]
    xor eax, eax
.mneq_sh_loop:
    cmp rax, rcx
    jge .mneq_chk_fmts
    mov r10, [r8 + rax*8]
    cmp r10, [r9 + rax*8]
    jne .mneq_unequal
    inc rax
    jmp .mneq_sh_loop

.mneq_chk_fmts:
    ; Unknown / unsupported formats compare unequal (matches CPython).
    mov rdi, [rbp - MNEQ_L]
    mov rdi, [rdi + PyMemoryViewObject.mv_format]
    call mv_native_fmtchar
    test eax, eax
    jz .mneq_unequal
    mov rdi, [rbp - MNEQ_R]
    mov rdi, [rdi + PyMemoryViewObject.mv_format]
    call mv_native_fmtchar
    test eax, eax
    jz .mneq_unequal

    mov rdi, [rbp - MNEQ_L]
    cmp qword [rbp - MNEQ_NDIM], 0
    je .mneq_cmp_0d

    ; Empty views with matching shape and supported formats are equal
    cmp qword [rdi + PyMemoryViewObject.mv_len], 0
    je .mneq_equal

    ; Odometer walk over all elements comparing decoded values
    lea rdi, [rbp - MNEQ_IDX]
    mov ecx, [rbp - MNEQ_NDIM]
    xor eax, eax
    rep stosq

    mov rbx, [rbp - MNEQ_L]
    mov r12, [rbp - MNEQ_R]
    mov r13, [rbx + PyMemoryViewObject.mv_buf]
    mov r14, [r12 + PyMemoryViewObject.mv_buf]

.mneq_elem_loop:
    mov rdi, rbx
    mov rsi, r13
    call memoryview_decode_ptr
    ERR_NULL .mneq_fail
    mov [rbp - MNEQ_LV], rax

    mov rdi, r12
    mov rsi, r14
    call memoryview_decode_ptr
    ERR_NULL .mneq_drop_l
    mov [rbp - MNEQ_RV], rax

    mov rdi, [rbp - MNEQ_LV]
    mov rsi, rax
    mov edx, PY_EQ
    call obj_richcompare        ; err: checked via test rdi, rdi after decrefs below
    mov r8, rax
    mov rdi, [rbp - MNEQ_LV]
    push r8
    sub rsp, 8
    DECREF_V rdi, rcx
    mov rdi, [rbp - MNEQ_RV]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .mneq_fail
    CMP_SYM rdi, bool_true
    sete r8b
    push r8
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop r8
    test r8b, r8b
    jz .mneq_unequal

    ; Advance odometer from dim = ndim - 1 down to 0
    mov ecx, [rbp - MNEQ_NDIM]
    dec ecx
    mov r8, [rbx + PyMemoryViewObject.mv_shape]
    mov r9, [rbx + PyMemoryViewObject.mv_strides]
    mov r10, [r12 + PyMemoryViewObject.mv_strides]
.mneq_adv:
    test ecx, ecx
    js .mneq_equal
    mov rax, [rbp - MNEQ_IDX + rcx*8]
    inc rax
    cmp rax, [r8 + rcx*8]
    jl .mneq_step
    dec rax
    mov rdx, rax
    imul rdx, [r9 + rcx*8]
    sub r13, rdx
    imul rax, [r10 + rcx*8]
    sub r14, rax
    mov qword [rbp - MNEQ_IDX + rcx*8], 0
    dec ecx
    jmp .mneq_adv
.mneq_step:
    mov [rbp - MNEQ_IDX + rcx*8], rax
    add r13, [r9 + rcx*8]
    add r14, [r10 + rcx*8]
    jmp .mneq_elem_loop

.mneq_cmp_0d:
    mov rsi, [rdi + PyMemoryViewObject.mv_buf]
    call memoryview_decode_ptr
    ERR_NULL .mneq_fail
    mov [rbp - MNEQ_LV], rax
    mov rdi, [rbp - MNEQ_R]
    mov rsi, [rdi + PyMemoryViewObject.mv_buf]
    call memoryview_decode_ptr
    ERR_NULL .mneq_drop_l
    mov [rbp - MNEQ_RV], rax
    mov rdi, [rbp - MNEQ_LV]
    mov rsi, rax
    mov edx, PY_EQ
    call obj_richcompare        ; err: checked via test rdi, rdi after decrefs below
    mov r8, rax
    mov rdi, [rbp - MNEQ_LV]
    push r8
    sub rsp, 8
    DECREF_V rdi, rcx
    mov rdi, [rbp - MNEQ_RV]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .mneq_fail
    CMP_SYM rdi, bool_true
    sete r8b
    push r8
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop r8
    test r8b, r8b
    jnz .mneq_equal
    jmp .mneq_unequal

.mneq_not_buf_clear:
    xor edi, edi
    call exc_restore
.mneq_not_buf:
    RET_NULL
    jmp .mneq_ret_val

.mneq_equal:
    cmp dword [rbp - MNEQ_OP], PY_EQ
    je .mneq_ret_true
    jmp .mneq_ret_false
.mneq_unequal:
    cmp dword [rbp - MNEQ_OP], PY_EQ
    je .mneq_ret_false
.mneq_ret_true:
    lea rax, [rel bool_true]
    INCREF rax
    jmp .mneq_ret_val
.mneq_ret_false:
    lea rax, [rel bool_false]
    INCREF rax
    jmp .mneq_ret_val
.mneq_drop_l:
    mov rdi, [rbp - MNEQ_LV]
    DECREF_V rdi, rcx
.mneq_fail:
    RET_NULL
.mneq_ret_val:
    mov rbx, rax
    mov rdi, [rbp - MNEQ_TMP]
    test rdi, rdi
    jz .mneq_no_tmp
    call obj_decref
.mneq_no_tmp:
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC memoryview_nd_eq
