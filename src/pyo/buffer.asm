; pyo/buffer.asm - CPython-style buffer protocol (PyBufferProcs / Py_buffer)
;
; Implements PyObject_GetBuffer, PyBuffer_Release, PyBuffer_FillInfo,
; PyBuffer_IsContiguous, PyBuffer_FillContiguousStrides, _managed_buffer,
; PEP 688 _buffer_wrapper / slot_bf_getbuffer / slot_bf_releasebuffer,
; built-in __buffer__ / __release_buffer__ wrappers, and PyBufferProcs tables
; for bytes and bytearray.

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern ap_malloc
extern ap_free
extern ap_memcpy
extern gc_alloc
extern gc_track
extern gc_untrack
extern gc_dealloc
extern obj_incref
extern obj_decref
extern obj_as_index
extern obj_call_n
extern dunder_lookup
extern set_exception
extern set_type_error_with_name
extern traceback_print_unraisable
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_BufferError_type
extern exc_OverflowError_type
extern none_singleton
extern type_type
extern bytes_type
extern bytearray_type
extern memoryview_type
extern memoryview_from_mbuf
extern memoryview_from_buffer_restricted
extern memoryview_release_internal
extern memoryview_bf_getbuffer
extern array_bf_getbuffer
extern mmapbuf_bf_getbuffer

section .text

;; ============================================================================
;; PyObject_CheckBuffer(rdi = Value) -> eax = 1 if buffer exporter, 0 otherwise
;; ABI: leaf
;; ============================================================================
global PyObject_CheckBuffer
DEF_FUNC_BARE PyObject_CheckBuffer
    V_TEST_PTR rdi, rax
    ja .no
    test rdi, rdi
    jz .no
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_buffer]
    test rax, rax
    jz .no
    cmp qword [rax + PyBufferProcs.bf_getbuffer], 0
    je .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC PyObject_CheckBuffer

;; ============================================================================
;; PyBuffer_FillInfo(rdi = Py_buffer*, rsi = obj, rdx = buf, rcx = len,
;;                   r8d = readonly, r9d = flags) -> eax = 0 ok, -1 err
;; Fails: -1
;;
;; Fills a 1-D byte Py_buffer from (obj, buf, len, readonly), checking
;; PyBUF_WRITABLE and honoring PyBUF_FORMAT / PyBUF_ND / PyBUF_STRIDES.
;; ============================================================================
BFI_VIEW equ 8
BFI_OBJ  equ 16
BFI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global PyBuffer_FillInfo
DEF_FUNC PyBuffer_FillInfo, BFI_FRAME
    ; Check writable request against read-only exporter
    test r9d, PyBUF_WRITABLE
    jz .bfi_rw_ok
    test r8d, r8d
    jnz .bfi_readonly_err
.bfi_rw_ok:
    mov [rdi + Py_buffer.buf], rdx
    mov [rdi + Py_buffer.obj], rsi
    mov [rdi + Py_buffer.len], rcx
    mov qword [rdi + Py_buffer.itemsize], 1
    mov [rdi + Py_buffer.readonly], r8d
    mov dword [rdi + Py_buffer.ndim], 1
    mov qword [rdi + Py_buffer.suboffsets], 0
    mov qword [rdi + Py_buffer.internal], 0
    mov [rdi + Py_buffer.small_shape], rcx
    mov qword [rdi + Py_buffer.small_stride], 1

    ; format: "B" if PyBUF_FORMAT requested, else NULL
    xor eax, eax
    test r9d, PyBUF_FORMAT
    jz .bfi_store_fmt
    lea rax, [rel buf_fmt_B]
.bfi_store_fmt:
    mov [rdi + Py_buffer.format], rax

    ; shape: &view->small_shape if PyBUF_ND requested, else NULL
    xor eax, eax
    test r9d, PyBUF_ND
    jz .bfi_store_shape
    lea rax, [rdi + Py_buffer.small_shape]
.bfi_store_shape:
    mov [rdi + Py_buffer.shape], rax

    ; strides: &view->small_stride if (flags & PyBUF_STRIDES) == PyBUF_STRIDES
    xor eax, eax
    mov r10d, r9d
    and r10d, PyBUF_STRIDES
    cmp r10d, PyBUF_STRIDES
    jne .bfi_store_strides
    lea rax, [rdi + Py_buffer.small_stride]
.bfi_store_strides:
    mov [rdi + Py_buffer.strides], rax

    ; Own a reference to exporter obj (if non-NULL)
    test rsi, rsi
    jz .bfi_ok
    mov [rbp - BFI_VIEW], rdi
    mov [rbp - BFI_OBJ], rsi
    INCREF rsi
.bfi_ok:
    xor eax, eax
    leave
    ret
.bfi_readonly_err:
    mov qword [rdi + Py_buffer.obj], 0
    SET_EXC exc_BufferError_type, "Object is not writable."
    mov rax, -1
    leave
    ret
END_FUNC PyBuffer_FillInfo

;; ============================================================================
;; PyObject_GetBuffer(rdi = obj Value, rsi = Py_buffer*, edx = flags)
;;   -> eax = 0 on success, -1 on error
;; Fails: -1
;; ============================================================================
OGB_OBJ   equ 8
OGB_VIEW  equ 16
OGB_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global PyObject_GetBuffer
DEF_FUNC PyObject_GetBuffer, OGB_FRAME
    mov [rbp - OGB_OBJ], rdi
    mov [rbp - OGB_VIEW], rsi
    mov qword [rsi + Py_buffer.obj], 0
    V_TEST_PTR rdi, rax
    ja .ogb_not_buf
    test rdi, rdi
    jz .ogb_not_buf
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_buffer]
    test rax, rax
    jz .ogb_not_buf
    mov rcx, [rax + PyBufferProcs.bf_getbuffer]
    test rcx, rcx
    jz .ogb_not_buf
    call rcx                    ; (rdi=obj, rsi=view, edx=flags) -> eax=0/-1
    leave
    ret
.ogb_not_buf:
    mov rsi, [rbp - OGB_OBJ]
    CSTRING rdi, `a bytes-like object is required, not '\x01'`
    call set_type_error_with_name
    mov rax, -1
    leave
    ret
END_FUNC PyObject_GetBuffer

;; ============================================================================
;; PyBuffer_Release(rdi = Py_buffer*) -> void
;; ============================================================================
BRL_VIEW  equ 8
BRL_OBJ   equ 16
BRL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global PyBuffer_Release
DEF_FUNC PyBuffer_Release, BRL_FRAME
    mov rsi, [rdi + Py_buffer.obj]
    test rsi, rsi
    jz .brl_done
    mov [rbp - BRL_VIEW], rdi
    mov [rbp - BRL_OBJ], rsi
    mov rax, [rsi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_buffer]
    test rax, rax
    jz .brl_drop
    mov rcx, [rax + PyBufferProcs.bf_releasebuffer]
    test rcx, rcx
    jz .brl_drop
    mov rdi, rsi                ; obj
    mov rsi, [rbp - BRL_VIEW]   ; view
    call rcx
.brl_drop:
    mov rdi, [rbp - BRL_VIEW]
    mov qword [rdi + Py_buffer.obj], 0
    mov rdi, [rbp - BRL_OBJ]
    call obj_decref
.brl_done:
    leave
    ret
END_FUNC PyBuffer_Release

;; ============================================================================
;; PyBuffer_FillContiguousStrides(edi = ndim, rsi = shape, rdx = strides,
;;                                rcx = itemsize, r8b = order) -> void
;; ============================================================================
global PyBuffer_FillContiguousStrides
DEF_FUNC_BARE PyBuffer_FillContiguousStrides
    test edi, edi
    jle .fcs_done
    cmp r8b, 'F'
    je .fcs_fortran
    ; C order: walk from ndim-1 down to 0
    movsxd r9, edi
    dec r9
    mov rax, rcx                ; sd = itemsize
.fcs_c_loop:
    mov [rdx + r9*8], rax
    imul rax, [rsi + r9*8]
    dec r9
    jns .fcs_c_loop
    ret
.fcs_fortran:
    ; Fortran order: walk from 0 to ndim-1
    xor r9d, r9d
    movsxd r10, edi
    mov rax, rcx                ; sd = itemsize
.fcs_f_loop:
    mov [rdx + r9*8], rax
    imul rax, [rsi + r9*8]
    inc r9
    cmp r9, r10
    jl .fcs_f_loop
.fcs_done:
    ret
END_FUNC PyBuffer_FillContiguousStrides

;; ============================================================================
;; PyBuffer_IsContiguous(rdi = Py_buffer*, sil = order 'C'/'F'/'A')
;;   -> eax = 1 if contiguous, 0 otherwise
;; ABI: leaf
;; ============================================================================
global PyBuffer_IsContiguous
DEF_FUNC_BARE PyBuffer_IsContiguous
    cmp qword [rdi + Py_buffer.suboffsets], 0
    jne .ic_no
    mov r8, [rdi + Py_buffer.strides]
    test r8, r8
    jz .ic_yes                  ; NULL strides implies contiguous
    mov edx, [rdi + Py_buffer.ndim]
    test edx, edx
    jle .ic_yes                 ; 0-D is always contiguous
    cmp qword [rdi + Py_buffer.len], 0
    je .ic_yes                  ; 0-length buffer is C- and F-contiguous
    mov r9, [rdi + Py_buffer.shape]
    test r9, r9
    jz .ic_yes
    cmp edx, 1
    jne .ic_nd
    ; 1-D fast path
    cmp qword [r9], 1
    jle .ic_yes
    mov rax, [rdi + Py_buffer.itemsize]
    cmp [r8], rax
    je .ic_yes
    jmp .ic_no
.ic_nd:
    cmp sil, 'F'
    je .ic_check_f
    ; Check C-contiguity (for 'C' and 'A')
    movsxd rcx, edx
    dec rcx
    mov rax, [rdi + Py_buffer.itemsize]
.ic_c_loop:
    mov r10, [r9 + rcx*8]       ; dim = shape[i]
    cmp r10, 1
    jle .ic_c_next
    cmp [r8 + rcx*8], rax
    jne .ic_c_fail
    imul rax, r10
.ic_c_next:
    dec rcx
    jns .ic_c_loop
    jmp .ic_yes
.ic_c_fail:
    cmp sil, 'A'
    jne .ic_no
.ic_check_f:
    xor ecx, ecx
    movsxd r11, edx
    mov rax, [rdi + Py_buffer.itemsize]
.ic_f_loop:
    mov r10, [r9 + rcx*8]
    cmp r10, 1
    jle .ic_f_next
    cmp [r8 + rcx*8], rax
    jne .ic_no
    imul rax, r10
.ic_f_next:
    inc rcx
    cmp rcx, r11
    jl .ic_f_loop
.ic_yes:
    mov eax, 1
    ret
.ic_no:
    xor eax, eax
    ret
END_FUNC PyBuffer_IsContiguous

;; ============================================================================
;; PyBuffer_ToContiguous(rdi = dst, rsi = Py_buffer*, rdx = len, cl = order)
;;   -> eax = 0 on success, -1 on error
;; Fails: -1
;; Copies src buffer into contiguous dst in 'C', 'F', or 'A' order.
;; ============================================================================
BTC_DST   equ 8
BTC_SRC   equ 16
BTC_LEN   equ 24
BTC_ORDER equ 32
BTC_IDX   equ 544               ; int64[64] odometer (512 bytes) at [rbp-544..-32]
BTC_FRAME equ 544               ; + 4 pushes (rbx, r12, r13, r14) = 576, 16-aligned
global PyBuffer_ToContiguous
DEF_FUNC PyBuffer_ToContiguous, BTC_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - BTC_DST], rdi
    mov [rbp - BTC_SRC], rsi
    mov [rbp - BTC_LEN], rdx
    movzx eax, cl
    mov [rbp - BTC_ORDER], rax

    cmp rdx, [rsi + Py_buffer.len]
    jne .btc_len_err
    test rdx, rdx
    jz .btc_ok

    ; Fast path: already contiguous in requested order
    mov rdi, rsi
    mov sil, byte [rbp - BTC_ORDER]
    call PyBuffer_IsContiguous
    test eax, eax
    jz .btc_strided
    mov rdi, [rbp - BTC_DST]
    mov rax, [rbp - BTC_SRC]
    mov rsi, [rax + Py_buffer.buf]
    mov rdx, [rbp - BTC_LEN]
    call ap_memcpy
    jmp .btc_ok

.btc_strided:
    mov rbx, [rbp - BTC_SRC]
    mov r12d, [rbx + Py_buffer.ndim]
    cmp r12d, PyBUF_MAX_NDIM
    jg .btc_len_err
    ; Zero odometer[0..ndim-1]
    lea rdi, [rbp - BTC_IDX]
    mov ecx, r12d
    xor eax, eax
    rep stosq

    mov r13, [rbp - BTC_DST]    ; running dst pointer
    mov r14, [rbx + Py_buffer.buf] ; running src pointer

    ; Iterative N-D odometer: C/'A' increments dim ndim-1 fastest; 'F' dim 0 fastest
    cmp byte [rbp - BTC_ORDER], 'F'
    je .btc_f_copy

.btc_c_copy:
    mov rdi, r13
    mov rsi, r14
    mov rdx, [rbx + Py_buffer.itemsize]
    call ap_memcpy
    add r13, [rbx + Py_buffer.itemsize]

    ; Advance C-order odometer from dim = ndim - 1 down to 0
    mov ecx, r12d
    dec ecx
    mov r8, [rbx + Py_buffer.shape]
    mov r9, [rbx + Py_buffer.strides]
.btc_c_adv:
    test ecx, ecx
    js .btc_ok
    mov rax, [rbp - BTC_IDX + rcx*8]
    inc rax
    cmp rax, [r8 + rcx*8]
    jl .btc_c_step
    ; Wrap dim ecx back to 0: r14 -= (shape[ecx]-1) * strides[ecx]
    dec rax
    imul rax, [r9 + rcx*8]
    sub r14, rax
    mov qword [rbp - BTC_IDX + rcx*8], 0
    dec ecx
    jmp .btc_c_adv
.btc_c_step:
    mov [rbp - BTC_IDX + rcx*8], rax
    add r14, [r9 + rcx*8]
    jmp .btc_c_copy

.btc_f_copy:
    mov rdi, r13
    mov rsi, r14
    mov rdx, [rbx + Py_buffer.itemsize]
    call ap_memcpy
    add r13, [rbx + Py_buffer.itemsize]

    ; Advance Fortran-order odometer from dim = 0 up to ndim - 1
    xor ecx, ecx
    mov r8, [rbx + Py_buffer.shape]
    mov r9, [rbx + Py_buffer.strides]
.btc_f_adv:
    cmp ecx, r12d
    jge .btc_ok
    mov rax, [rbp - BTC_IDX + rcx*8]
    inc rax
    cmp rax, [r8 + rcx*8]
    jl .btc_f_step
    dec rax
    imul rax, [r9 + rcx*8]
    sub r14, rax
    mov qword [rbp - BTC_IDX + rcx*8], 0
    inc ecx
    jmp .btc_f_adv
.btc_f_step:
    mov [rbp - BTC_IDX + rcx*8], rax
    add r14, [r9 + rcx*8]
    jmp .btc_f_copy

.btc_ok:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.btc_len_err:
    SET_EXC exc_ValueError_type, "PyBuffer_ToContiguous: buffer length mismatch"
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC PyBuffer_ToContiguous

;; ============================================================================
;; buffer_copy_bytes(rdi = obj Value)
;;   -> rax = malloc'd copy (or 0 if len==0), rdx = len, ecx = 1 ok / 0 not buf / -1 err
;; Copies any buffer-protocol exporter (including strided/N-D/PEP 688) into a
;; newly ap_malloc'd byte buffer in C order and releases the buffer export.
;; ============================================================================
BCB_VIEW  equ 96                ; Py_buffer at [rbp-96..rbp-0]
BCB_DST   equ 104
BCB_LEN   equ 112
BCB_FRAME equ 112               ; + 0 pushes = 112, 16-aligned
global buffer_copy_bytes
DEF_FUNC buffer_copy_bytes, BCB_FRAME
    push rdi
    sub rsp, 8
    call PyObject_CheckBuffer
    add rsp, 8
    pop rdi
    test eax, eax
    jz .bcb_not_buf

    lea rsi, [rbp - BCB_VIEW]
    mov edx, PyBUF_FULL_RO
    call PyObject_GetBuffer
    ERR_M1 .bcb_err

    mov rax, [rbp - BCB_VIEW + Py_buffer.len]
    mov [rbp - BCB_LEN], rax
    test rax, rax
    jz .bcb_empty

    lea rdi, [rax + 8]
    call ap_malloc
    mov [rbp - BCB_DST], rax
    mov rdi, rax
    lea rsi, [rbp - BCB_VIEW]
    mov rdx, [rbp - BCB_LEN]
    mov cl, 'C'
    call PyBuffer_ToContiguous
    ERR_M1 .bcb_copy_err

    lea rdi, [rbp - BCB_VIEW]
    call PyBuffer_Release
    mov rax, [rbp - BCB_DST]
    mov rdx, [rbp - BCB_LEN]
    mov ecx, 1
    leave
    ret
.bcb_empty:
    lea rdi, [rbp - BCB_VIEW]
    call PyBuffer_Release
    xor eax, eax
    xor edx, edx
    mov ecx, 1
    leave
    ret
.bcb_copy_err:
    mov rdi, [rbp - BCB_DST]
    call ap_free
    lea rdi, [rbp - BCB_VIEW]
    call PyBuffer_Release
.bcb_err:
    xor eax, eax
    xor edx, edx
    mov ecx, -1
    leave
    ret
.bcb_not_buf:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    leave
    ret
END_FUNC buffer_copy_bytes

;; ============================================================================
;; bytes_bf_getbuffer(rdi = PyBytesObject*, rsi = Py_buffer*, edx = flags)
;;   -> eax = 0 ok, -1 err
;; Fails: -1
;; ============================================================================
global bytes_bf_getbuffer
DEF_FUNC bytes_bf_getbuffer
    mov r9d, edx                ; flags
    mov rcx, [rdi + PyBytesObject.ob_size]
    lea rdx, [rdi + PyBytesObject.data]
    mov r8d, 1                  ; readonly = 1
    xchg rdi, rsi               ; rdi = view, rsi = obj
    call PyBuffer_FillInfo      ; err: return code propagated directly to caller
    leave
    ret
END_FUNC bytes_bf_getbuffer

;; ============================================================================
;; bytearray_bf_getbuffer(rdi = PyByteArrayObject*, rsi = Py_buffer*,
;;                        edx = flags) -> eax = 0 ok, -1 err
;; Fails: -1
;; ============================================================================
BAB_OBJ   equ 8
BAB_VIEW  equ 16
BAB_FLAGS equ 24
BAB_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global bytearray_bf_getbuffer
DEF_FUNC bytearray_bf_getbuffer, BAB_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BAB_OBJ], rdi
    mov [rbp - BAB_VIEW], rsi
    mov [rbp - BAB_FLAGS], edx
    OBJ_LOCK rbx
    mov rdx, [rbx + PyByteArrayObject.ob_bytes]
    test rdx, rdx
    jnz .bab_have_ptr
    lea rdx, [rel buf_empty_byte]
.bab_have_ptr:
    mov rcx, [rbx + PyByteArrayObject.ob_size]
    inc qword [rbx + PyByteArrayObject.ob_exports]
    OBJ_UNLOCK rbx
    ; FillInfo cannot fail because readonly == 0
    mov rdi, [rbp - BAB_VIEW]
    mov rsi, rbx
    xor r8d, r8d                ; readonly = 0
    mov r9d, [rbp - BAB_FLAGS]
    call PyBuffer_FillInfo      ; err: readonly=0 never fails
    pop rbx
    leave
    ret
END_FUNC bytearray_bf_getbuffer

;; ============================================================================
;; bytearray_bf_releasebuffer(rdi = PyByteArrayObject*, rsi = Py_buffer*) -> void
;; ============================================================================
global bytearray_bf_releasebuffer
DEF_FUNC bytearray_bf_releasebuffer, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    cmp qword [rbx + PyByteArrayObject.ob_exports], 0
    jle .bar_done
    dec qword [rbx + PyByteArrayObject.ob_exports]
.bar_done:
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret
END_FUNC bytearray_bf_releasebuffer

;; ============================================================================
;; Managed Buffer (_PyManagedBufferObject)
;; ============================================================================

;; mbuf_release(rdi = PyManagedBufferObject*) -> void
global mbuf_release
DEF_FUNC mbuf_release, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test qword [rbx + PyManagedBufferObject.mb_flags], MB_RELEASED
    jnz .mr_done
    or qword [rbx + PyManagedBufferObject.mb_flags], MB_RELEASED
    lea rdi, [rbx + PyManagedBufferObject.mb_master]
    call PyBuffer_Release
.mr_done:
    pop rbx
    leave
    ret
END_FUNC mbuf_release

;; mbuf_traverse(rdi = PyManagedBufferObject*, r14 = visitproc) -> void
DEF_FUNC_LOCAL mbuf_traverse, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyManagedBufferObject.mb_master + Py_buffer.obj]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC mbuf_traverse

;; mbuf_clear(rdi = PyManagedBufferObject*) -> void
DEF_FUNC_LOCAL mbuf_clear
    call mbuf_release
    leave
    ret
END_FUNC mbuf_clear

;; mbuf_dealloc(rdi = PyManagedBufferObject*) -> void
DEF_FUNC_LOCAL mbuf_dealloc, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call mbuf_release
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC mbuf_dealloc

;; mbuf_alloc() -> rax = fresh zeroed PyManagedBufferObject* (untracked yet)
DEF_FUNC_LOCAL mbuf_alloc, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov edi, PyManagedBufferObject_size
    lea rsi, [rel mbuf_type]
    call gc_alloc
    mov rbx, rax
    ; Zero payload past 24-byte header (112 bytes = 14 qwords)
    lea rdi, [rbx + PyManagedBufferObject.mb_exports]
    mov ecx, (PyManagedBufferObject_size - 24) / 8
    xor eax, eax
    rep stosq
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC mbuf_alloc

;; ============================================================================
;; mbuf_from_object(rdi = obj Value, esi = flags) -> rax = mbuf or 0
;; Fails: 0
;; ============================================================================
MFO_OBJ   equ 8
MFO_FLAGS equ 16
MFO_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global mbuf_from_object
DEF_FUNC mbuf_from_object, MFO_FRAME
    push rbx
    mov [rbp - MFO_OBJ], rdi
    mov [rbp - MFO_FLAGS], esi
    call mbuf_alloc
    mov rbx, rax
    mov rdi, [rbp - MFO_OBJ]
    lea rsi, [rbx + PyManagedBufferObject.mb_master]
    mov edx, [rbp - MFO_FLAGS]
    call PyObject_GetBuffer
    ERR_M1 .mfo_fail
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
.mfo_fail:
    mov rdi, rbx
    call gc_dealloc
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC mbuf_from_object

;; ============================================================================
;; mbuf_from_buffer_proc(rdi = obj, esi = flags, rdx = bf_getbuffer)
;;   -> rax = mbuf or 0
;; Fails: 0
;; ============================================================================
MFP_OBJ   equ 8
MFP_FLAGS equ 16
MFP_PROC  equ 24
MFP_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global mbuf_from_buffer_proc
DEF_FUNC mbuf_from_buffer_proc, MFP_FRAME
    push rbx
    mov [rbp - MFP_OBJ], rdi
    mov [rbp - MFP_FLAGS], esi
    mov [rbp - MFP_PROC], rdx
    call mbuf_alloc
    mov rbx, rax
    mov rdi, [rbp - MFP_OBJ]
    lea rsi, [rbx + PyManagedBufferObject.mb_master]
    mov edx, [rbp - MFP_FLAGS]
    mov rcx, [rbp - MFP_PROC]
    call rcx
    test eax, eax
    js .mfp_fail
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
.mfp_fail:
    mov rdi, rbx
    call gc_dealloc
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC mbuf_from_buffer_proc

;; ============================================================================
;; mbuf_from_raw_view(rdi = Py_buffer*) -> rax = non-owning mbuf (master.obj=0)
;; Used for restricted memoryviews passed to __release_buffer__.
;; ============================================================================
MFR_SRC   equ 8
MFR_FRAME equ 8                 ; + 1 push (rbx) = 16, 16-aligned
global mbuf_from_raw_view
DEF_FUNC mbuf_from_raw_view, MFR_FRAME
    push rbx
    mov [rbp - MFR_SRC], rdi
    call mbuf_alloc
    mov rbx, rax
    lea rdi, [rbx + PyManagedBufferObject.mb_master]
    mov rsi, [rbp - MFR_SRC]
    mov edx, Py_buffer_size
    call ap_memcpy
    ; Do NOT own master.obj so releasing this restricted view does not
    ; double-release the exporter's buffer.
    mov qword [rbx + PyManagedBufferObject.mb_master + Py_buffer.obj], 0
    ; Rebind inline small_shape / small_stride pointers if they pointed into src
    mov rsi, [rbp - MFR_SRC]
    lea rcx, [rsi + Py_buffer.small_shape]
    cmp [rbx + PyManagedBufferObject.mb_master + Py_buffer.shape], rcx
    jne .mfr_chk_stride
    lea rcx, [rbx + PyManagedBufferObject.mb_master + Py_buffer.small_shape]
    mov [rbx + PyManagedBufferObject.mb_master + Py_buffer.shape], rcx
.mfr_chk_stride:
    lea rcx, [rsi + Py_buffer.small_stride]
    cmp [rbx + PyManagedBufferObject.mb_master + Py_buffer.strides], rcx
    jne .mfr_track
    lea rcx, [rbx + PyManagedBufferObject.mb_master + Py_buffer.small_stride]
    mov [rbx + PyManagedBufferObject.mb_master + Py_buffer.strides], rcx
.mfr_track:
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC mbuf_from_raw_view

;; ============================================================================
;; PEP 688 _buffer_wrapper + slot_bf_getbuffer / slot_bf_releasebuffer
;; ============================================================================

;; bufferwrapper_traverse(rdi = bw, r14 = visitproc) -> void
DEF_FUNC_LOCAL bufferwrapper_traverse, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyBufferWrapperObject.bw_mv]
    VISIT_PTR rdi
    mov rdi, [rbx + PyBufferWrapperObject.bw_obj]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC bufferwrapper_traverse

;; bufferwrapper_clear(rdi = bw) -> void
;; Releases the export bw holds on bw_mv before dropping bw_mv so GC cycle
;; breaking never deallocates a memoryview with a dangling export count.
DEF_FUNC_LOCAL bufferwrapper_clear, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyBufferWrapperObject.bw_mv]
    test rdi, rdi
    jz .bwc_obj
    mov qword [rbx + PyBufferWrapperObject.bw_mv], 0
    push rdi
    sub rsp, 8
    xor esi, esi
    extern memoryview_bf_releasebuffer
    call memoryview_bf_releasebuffer
    mov rdi, [rsp + 8]
    call obj_decref
    add rsp, 8
    pop rdi                     ; discard saved mv slot
.bwc_obj:
    mov rdi, [rbx + PyBufferWrapperObject.bw_obj]
    test rdi, rdi
    jz .bwc_done
    mov qword [rbx + PyBufferWrapperObject.bw_obj], 0
    call obj_decref
.bwc_done:
    pop rbx
    leave
    ret
END_FUNC bufferwrapper_clear

;; bufferwrapper_dealloc(rdi = bw) -> void
DEF_FUNC_LOCAL bufferwrapper_dealloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call bufferwrapper_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC bufferwrapper_dealloc

;; bufferwrapper_releasebuf(rdi = PyBufferWrapperObject*, rsi = Py_buffer*) -> void
BWR_BW    equ 8
BWR_VIEW  equ 16
BWR_MV    equ 24
BWR_OBJ   equ 32
BWR_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL bufferwrapper_releasebuf, BWR_FRAME
    mov [rbp - BWR_BW], rdi
    mov [rbp - BWR_VIEW], rsi
    mov rax, [rdi + PyBufferWrapperObject.bw_mv]
    mov [rbp - BWR_MV], rax
    mov rcx, [rdi + PyBufferWrapperObject.bw_obj]
    mov [rbp - BWR_OBJ], rcx
    test rax, rax
    jz .bwr_clear
    ; Release the memoryview's export count before calling Python __release_buffer__
    mov rdx, [rax + PyObject.ob_type]
    mov rdx, [rdx + PyTypeObject.tp_as_buffer]
    test rdx, rdx
    jz .bwr_chk_py
    mov rdx, [rdx + PyBufferProcs.bf_releasebuffer]
    test rdx, rdx
    jz .bwr_chk_py
    mov rdi, rax
    mov rsi, [rbp - BWR_VIEW]
    call rdx
.bwr_chk_py:
    ; Call Python __release_buffer__ directly only when mv's underlying obj != bw->obj
    ; (otherwise dropping mv below triggers mv's own release -> bf_releasebuffer)
    mov rax, [rbp - BWR_MV]
    mov rdx, [rax + PyMemoryViewObject.mv_mbuf]
    xor r8d, r8d
    test rdx, rdx
    jz .bwr_cmp_obj
    mov r8, [rdx + PyManagedBufferObject.mb_master + Py_buffer.obj]
.bwr_cmp_obj:
    mov rcx, [rbp - BWR_OBJ]
    test rcx, rcx
    jz .bwr_drop_mv
    cmp r8, rcx
    je .bwr_drop_mv
    mov rax, [rcx + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_buffer]
    test rax, rax
    jz .bwr_drop_mv
    lea rdx, [rel slot_bf_releasebuffer]
    cmp [rax + PyBufferProcs.bf_releasebuffer], rdx
    jne .bwr_drop_mv
    mov rdi, rcx
    mov rsi, [rbp - BWR_VIEW]
    call releasebuffer_call_python
.bwr_drop_mv:
    ; Clear bw_mv before bufferwrapper_clear so bufferwrapper_clear does not
    ; release the export a second time.
    mov rax, [rbp - BWR_BW]
    mov qword [rax + PyBufferWrapperObject.bw_mv], 0
    mov rdi, [rbp - BWR_MV]
    call obj_decref
.bwr_clear:
    mov rdi, [rbp - BWR_BW]
    call bufferwrapper_clear
    leave
    ret
END_FUNC bufferwrapper_releasebuf

;; ============================================================================
;; slot_bf_getbuffer(rdi = self, rsi = Py_buffer*, edx = flags) -> eax = 0 / -1
;; Fails: -1
;; ============================================================================
SBG_SELF  equ 8
SBG_VIEW  equ 16
SBG_FLAGS equ 24
SBG_RET   equ 32
SBG_ARGS  equ 48                ; [self, flags_val] at [rbp-48..rbp-32]
SBG_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
global slot_bf_getbuffer
DEF_FUNC slot_bf_getbuffer, SBG_FRAME
    mov [rbp - SBG_SELF], rdi
    mov [rbp - SBG_VIEW], rsi
    mov [rbp - SBG_FLAGS], edx
    mov qword [rbp - SBG_RET], 0

    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel buf_dunder_buffer]
    call dunder_lookup
    test rax, rax
    jz .sbg_not_buf

    ; Pack flags as SmallInt Value (flags is 32-bit int, fits in SmallInt)
    movsxd rcx, dword [rbp - SBG_FLAGS]
    V_PACK_I64 rcx, r8
    mov rdx, [rbp - SBG_SELF]
    mov [rbp - SBG_ARGS], rdx
    mov [rbp - SBG_ARGS + 8], rcx

    push rax                    ; save method callable
    sub rsp, 8
    mov rdi, rax
    lea rsi, [rbp - SBG_ARGS]
    mov edx, 2
    call obj_call_n             ; err: checked below after decref
    mov r8, rax
    add rsp, 8
    pop rdi
    push r8
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_NULL .sbg_fail

    mov [rbp - SBG_RET], rax
    V_TEST_PTR rax, rcx
    ja .sbg_bad_ret
    lea rcx, [rel memoryview_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .sbg_bad_ret

    ; Acquire buffer from returned memoryview with requested flags
    mov rdi, rax
    mov rsi, [rbp - SBG_VIEW]
    mov edx, [rbp - SBG_FLAGS]
    call PyObject_GetBuffer
    ERR_M1 .sbg_fail_ret

    ; Wrap in _buffer_wrapper so PyBuffer_Release runs __release_buffer__
    mov edi, PyBufferWrapperObject_size
    lea rsi, [rel bufferwrapper_type]
    call gc_alloc
    mov rcx, [rbp - SBG_RET]
    mov [rax + PyBufferWrapperObject.bw_mv], rcx  ; transfers SBG_RET ref
    mov qword [rbp - SBG_RET], 0
    mov rdx, [rbp - SBG_SELF]
    mov [rax + PyBufferWrapperObject.bw_obj], rdx
    push rax
    sub rsp, 8
    INCREF rdx
    mov rdi, [rsp + 8]
    call gc_track
    ; view->obj currently holds an extra ref to ret (from PyObject_GetBuffer);
    ; replace view->obj with wrapper (transferring wrapper's initial ref) and
    ; drop the extra ref to ret.
    mov rdi, [rbp - SBG_VIEW]
    mov rsi, [rdi + Py_buffer.obj]
    mov rax, [rsp + 8]
    mov [rdi + Py_buffer.obj], rax
    mov rdi, rsi
    call obj_decref
    add rsp, 8
    pop rax
    xor eax, eax
    leave
    ret

.sbg_bad_ret:
    mov rdi, [rbp - SBG_RET]
    mov qword [rbp - SBG_RET], 0
    DECREF_V rdi, rcx
    SET_EXC exc_TypeError_type, "__buffer__ returned non-memoryview object"
    mov rax, -1
    leave
    ret
.sbg_not_buf:
    mov rsi, [rbp - SBG_SELF]
    CSTRING rdi, `a bytes-like object is required, not '\x01'`
    call set_type_error_with_name
    mov rax, -1
    leave
    ret
.sbg_fail_ret:
    mov rdi, [rbp - SBG_RET]
    test rdi, rdi
    jz .sbg_fail
    call obj_decref
.sbg_fail:
    mov rax, -1
    leave
    ret
END_FUNC slot_bf_getbuffer

;; ============================================================================
;; releasebuffer_call_python(rdi = self, rsi = Py_buffer*) -> void
;; Stashes any pending exception, invokes self.__release_buffer__(mv),
;; reports any new exception via traceback_print_unraisable, restores stashed.
;; ============================================================================
RCP_SELF  equ 8
RCP_VIEW  equ 16
RCP_EXC   equ 24
RCP_MV    equ 32
RCP_ISBW  equ 40
RCP_ARGS  equ 56                ; [self, mv]
RCP_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL releasebuffer_call_python, RCP_FRAME
    mov [rbp - RCP_SELF], rdi
    mov [rbp - RCP_VIEW], rsi
    ; Save active exception
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - RCP_EXC], rax
    mov qword [gs:ThreadState.current_exception], 0

    ; Check whether view->obj is _buffer_wrapper
    mov rax, [rsi + Py_buffer.obj]
    xor ecx, ecx
    test rax, rax
    jz .rcp_not_bw
    lea rdx, [rel bufferwrapper_type]
    cmp [rax + PyObject.ob_type], rdx
    jne .rcp_not_bw
    mov ecx, 1
    mov [rbp - RCP_ISBW], rcx
    mov rdx, [rax + PyBufferWrapperObject.bw_mv]
    test rdx, rdx
    jz .rcp_restore
    mov [rbp - RCP_MV], rdx
    INCREF rdx
    jmp .rcp_invoke

.rcp_not_bw:
    mov qword [rbp - RCP_ISBW], 0
    mov rdi, [rbp - RCP_VIEW]
    call memoryview_from_buffer_restricted ; err: checked via test rax, rax below
    test rax, rax
    jz .rcp_unraisable_no_mv
    mov [rbp - RCP_MV], rax

.rcp_invoke:
    mov rdi, [rbp - RCP_SELF]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel buf_dunder_release_buffer]
    call dunder_lookup
    test rax, rax
    jz .rcp_after_call

    mov rcx, [rbp - RCP_SELF]
    mov [rbp - RCP_ARGS], rcx
    mov rcx, [rbp - RCP_MV]
    mov [rbp - RCP_ARGS + 8], rcx

    push rax
    sub rsp, 8
    mov rdi, rax
    lea rsi, [rbp - RCP_ARGS]
    mov edx, 2
    call obj_call_n             ; err: handled as unraisable below
    mov r8, rax
    add rsp, 8
    pop rdi
    push r8
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .rcp_call_err
    DECREF_V rax, rcx
    jmp .rcp_after_call

.rcp_call_err:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .rcp_after_call
    mov qword [gs:ThreadState.current_exception], 0
    mov rsi, [rbp - RCP_SELF]
    push rdi
    sub rsp, 8
    call traceback_print_unraisable
    add rsp, 8
    pop rdi
    call obj_decref

.rcp_after_call:
    ; If we created a temporary restricted memoryview, force-release it now
    cmp qword [rbp - RCP_ISBW], 0
    jne .rcp_drop_mv
    mov rdi, [rbp - RCP_MV]
    call memoryview_release_internal ; err: restricted temp view has no exports
.rcp_drop_mv:
    mov rdi, [rbp - RCP_MV]
    call obj_decref
    jmp .rcp_restore

.rcp_unraisable_no_mv:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .rcp_restore
    mov qword [gs:ThreadState.current_exception], 0
    mov rsi, [rbp - RCP_SELF]
    push rdi
    sub rsp, 8
    call traceback_print_unraisable
    add rsp, 8
    pop rdi
    call obj_decref

.rcp_restore:
    mov rax, [rbp - RCP_EXC]
    mov [gs:ThreadState.current_exception], rax
    leave
    ret
END_FUNC releasebuffer_call_python

;; ============================================================================
;; releasebuffer_maybe_call_super(rdi = self, rsi = Py_buffer*) -> void
;; Walks MRO past type(self) for the first C bf_releasebuffer != slot_bf_releasebuffer
;; and calls it.
;; ============================================================================
RMS_SELF  equ 8
RMS_VIEW  equ 16
RMS_FRAME equ 16                ; + 2 pushes (rbx, r12) = 32, 16-aligned
DEF_FUNC_LOCAL releasebuffer_maybe_call_super, RMS_FRAME
    push rbx
    push r12
    mov [rbp - RMS_SELF], rdi
    mov [rbp - RMS_VIEW], rsi
    mov rbx, [rdi + PyObject.ob_type]
    mov r12, rbx                ; MRO cursor
.rms_loop:
    MRO_NEXT r12, rbx           ; clobbers rax
    test r12, r12
    jz .rms_done
    mov rax, [r12 + PyTypeObject.tp_as_buffer]
    test rax, rax
    jz .rms_loop
    mov rcx, [rax + PyBufferProcs.bf_releasebuffer]
    test rcx, rcx
    jz .rms_loop
    lea rdx, [rel slot_bf_releasebuffer]
    cmp rcx, rdx
    je .rms_loop
    mov rdi, [rbp - RMS_SELF]
    mov rsi, [rbp - RMS_VIEW]
    call rcx
.rms_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC releasebuffer_maybe_call_super

;; ============================================================================
;; slot_bf_releasebuffer(rdi = self, rsi = Py_buffer*) -> void
;; ============================================================================
SBR_SELF  equ 8
SBR_VIEW  equ 16
SBR_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global slot_bf_releasebuffer
DEF_FUNC slot_bf_releasebuffer, SBR_FRAME
    mov [rbp - SBR_SELF], rdi
    mov [rbp - SBR_VIEW], rsi
    call releasebuffer_call_python
    mov rdi, [rbp - SBR_SELF]
    mov rsi, [rbp - SBR_VIEW]
    call releasebuffer_maybe_call_super
    leave
    ret
END_FUNC slot_bf_releasebuffer

;; ============================================================================
;; Built-in __buffer__(self, flags) / __release_buffer__(self, view) wrappers
;; ============================================================================

;; wrap_buffer_common(rdi = args, rsi = nargs, rdx = bf_getbuffer) -> mv or 0
;; Fails: 0
WBC_SELF  equ 8
WBC_PROC  equ 16
WBC_FLAGS equ 24
WBC_FRAME equ 24                ; + 1 push (rbx) = 32, 16-aligned
global wrap_buffer_common
DEF_FUNC wrap_buffer_common, WBC_FRAME
    push rbx
    mov [rbp - WBC_PROC], rdx
    NO_KEYWORDS_RET "__buffer__() takes no keyword arguments", .wbc_fail
    cmp rsi, 2
    jne .wbc_arity
    mov rax, [rdi]
    mov [rbp - WBC_SELF], rax
    mov rdi, [rdi + 8]
    call obj_as_index
    ERR_M1 .wbc_fail
    ; Must fit in C int (INT_MIN..INT_MAX)
    movsxd rcx, eax
    cmp rax, rcx
    jne .wbc_overflow
    mov [rbp - WBC_FLAGS], eax

    mov rdi, [rbp - WBC_SELF]
    mov esi, [rbp - WBC_FLAGS]
    mov rdx, [rbp - WBC_PROC]
    call mbuf_from_buffer_proc
    ERR_NULL .wbc_fail
    mov rbx, rax
    mov rdi, rbx
    call memoryview_from_mbuf   ; err: checked after decref
    mov rdi, rbx
    push rax
    sub rsp, 8
    call obj_decref             ; memoryview_from_mbuf took its own ref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.wbc_arity:
    SET_EXC exc_TypeError_type, "__buffer__() takes exactly one argument"
    jmp .wbc_fail
.wbc_overflow:
    SET_EXC exc_OverflowError_type, "buffer flags out of range"
.wbc_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC wrap_buffer_common

;; bytes_dunder_buffer(rdi = args, rsi = nargs) -> memoryview or 0
;; Fails: 0
global bytes_dunder_buffer
DEF_FUNC_BARE bytes_dunder_buffer
    lea rdx, [rel bytes_bf_getbuffer]
    jmp wrap_buffer_common
END_FUNC bytes_dunder_buffer

;; bytearray_dunder_buffer(rdi = args, rsi = nargs) -> memoryview or 0
;; Fails: 0
global bytearray_dunder_buffer
DEF_FUNC_BARE bytearray_dunder_buffer
    lea rdx, [rel bytearray_bf_getbuffer]
    jmp wrap_buffer_common
END_FUNC bytearray_dunder_buffer

;; memoryview_dunder_buffer(rdi = args, rsi = nargs) -> memoryview or 0
;; Fails: 0
global memoryview_dunder_buffer
DEF_FUNC_BARE memoryview_dunder_buffer
    lea rdx, [rel memoryview_bf_getbuffer]
    jmp wrap_buffer_common
END_FUNC memoryview_dunder_buffer

;; array_dunder_buffer(rdi = args, rsi = nargs) -> memoryview or 0
;; Fails: 0
global array_dunder_buffer
DEF_FUNC_BARE array_dunder_buffer
    lea rdx, [rel array_bf_getbuffer]
    jmp wrap_buffer_common
END_FUNC array_dunder_buffer

;; mmapbuf_dunder_buffer(rdi = args, rsi = nargs) -> memoryview or 0
;; Fails: 0
global mmapbuf_dunder_buffer
DEF_FUNC_BARE mmapbuf_dunder_buffer
    lea rdx, [rel mmapbuf_bf_getbuffer]
    jmp wrap_buffer_common
END_FUNC mmapbuf_dunder_buffer

;; ============================================================================
;; wrap_releasebuffer(rdi = args, rsi = nargs) -> None or 0
;; Fails: 0
;; Built-in __release_buffer__(self, buffer) slot wrapper.
;; ============================================================================
WRB_SELF  equ 8
WRB_MV    equ 16
WRB_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global wrap_releasebuffer
DEF_FUNC wrap_releasebuffer, WRB_FRAME
    NO_KEYWORDS_RET "__release_buffer__() takes no keyword arguments", .wrb_fail
    cmp rsi, 2
    jne .wrb_arity
    mov rax, [rdi]
    mov [rbp - WRB_SELF], rax
    mov rdx, [rdi + 8]
    V_TEST_PTR rdx, rcx
    ja .wrb_not_mv
    lea rcx, [rel memoryview_type]
    cmp [rdx + PyObject.ob_type], rcx
    jne .wrb_not_mv
    mov [rbp - WRB_MV], rdx

    ; Check mv->mv_flags & MV_FLAG_RELEASED first?
    ; Follow CPython wrap_releasebuffer (typeobject.c:8236):
    ;   if (mview->view.obj == NULL) return None;  // e.g. restricted view
    ;   if (mview->view.obj != self) raise ValueError;
    ;   if (mview->flags & RELEASED) raise ValueError;
    ;   call mview.release()
    mov rax, [rdx + PyMemoryViewObject.mv_mbuf]
    test rax, rax
    jz .wrb_already_released_chk
    mov rcx, [rax + PyManagedBufferObject.mb_master + Py_buffer.obj]
    test rcx, rcx
    jz .wrb_ret_none
    cmp rcx, [rbp - WRB_SELF]
    jne .wrb_wrong_obj
    test qword [rdx + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .wrb_already_released
    mov rdi, rdx
    call memoryview_release_internal
    ERR_M1 .wrb_fail
    jmp .wrb_ret_none

.wrb_already_released_chk:
    ; mv_mbuf == 0 means the view was already released
    test qword [rdx + PyMemoryViewObject.mv_flags], MV_FLAG_RELEASED
    jnz .wrb_already_released
.wrb_ret_none:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.wrb_arity:
    SET_EXC exc_TypeError_type, "__release_buffer__() takes exactly one argument"
    jmp .wrb_fail
.wrb_not_mv:
    SET_EXC exc_TypeError_type, "expected a memoryview object"
    jmp .wrb_fail
.wrb_wrong_obj:
    SET_EXC exc_ValueError_type, "memoryview's buffer is not this object"
    jmp .wrb_fail
.wrb_already_released:
    SET_EXC exc_ValueError_type, "memoryview's buffer has already been released"
.wrb_fail:
    xor eax, eax
    leave
    ret
END_FUNC wrap_releasebuffer

section .rodata
align 8
buf_fmt_B:                 db "B", 0
buf_empty_byte:            db 0
buf_dunder_buffer:         db "__buffer__", 0
buf_dunder_release_buffer: db "__release_buffer__", 0
mbuf_type_name:            db "managedbuffer", 0
bw_type_name:              db "_buffer_wrapper", 0

align 8
global bytes_as_buffer
bytes_as_buffer:
    dq bytes_bf_getbuffer
    dq 0

align 8
global bytearray_as_buffer
bytearray_as_buffer:
    dq bytearray_bf_getbuffer
    dq bytearray_bf_releasebuffer

align 8
bufferwrapper_as_buffer:
    dq 0
    dq bufferwrapper_releasebuf

section .data
align 8
global mbuf_type
mbuf_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq mbuf_type_name           ; tp_name
    dq PyManagedBufferObject_size ; tp_basicsize
    dq mbuf_dealloc             ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq mbuf_traverse            ; tp_traverse
    dq mbuf_clear               ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global bufferwrapper_type
bufferwrapper_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq bw_type_name             ; tp_name
    dq PyBufferWrapperObject_size ; tp_basicsize
    dq bufferwrapper_dealloc    ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL ; tp_flags
    dq 0                        ; tp_bases
    dq bufferwrapper_traverse   ; tp_traverse
    dq bufferwrapper_clear      ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq bufferwrapper_as_buffer  ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
