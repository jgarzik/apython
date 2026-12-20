; pyo/bytearray.asm - the bytearray type
;
; Unlike bytes (inline data), a bytearray keeps its data out of line in a
; growing allocation that doubles as it fills, with an export count that
; blocks resizing while buffer views are active.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
extern mem_fits
extern ap_memcmp
extern ap_memmove
extern ap_realloc
extern bytearray_mod
extern bytearray_range_msg
extern bytearray_repr
extern bytes_compare
extern byteslike_source
extern exc_BufferError_type
extern exc_IndexError_type
extern exc_MemoryError_type
extern exc_OverflowError_type
extern exc_ValueError_type
extern hash_not_implemented
extern int_is_integer
extern memoryview_iter_next
extern obj_as_index
extern obj_as_index_seq
extern set_exception
extern slice_indices_live
extern slice_type
section .text

extern ap_malloc
extern ap_free
extern ap_memcpy
extern gc_alloc
extern gc_track
extern type_type
extern exc_TypeError_type
extern obj_decref
extern v_int_bias

section .text

;; ============================================================================
;; bytearray_alloc_empty(rdi = type) -> rax = empty PyByteArrayObject*
;; Allocates an empty bytearray (or subclass) with ob_size=0, ob_cap=0,
;; ob_bytes=0, ob_exports=0 and any subclass tail zeroed.
;; ============================================================================
BAE_TYPE  equ 8
BAE_SIZE  equ 16
BAE_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL bytearray_alloc_empty, BAE_FRAME
    push rbx
    mov [rbp - BAE_TYPE], rdi
    mov rdx, rdi
    mov rdi, [rdx + PyTypeObject.tp_basicsize]
    cmp rdi, PyByteArrayObject_size
    jge .bae_size_ok
    mov edi, PyByteArrayObject_size
.bae_size_ok:
    mov [rbp - BAE_SIZE], rdi
    test qword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .bae_plain_alloc
    mov rsi, rdx
    call gc_alloc
    jmp .bae_alloc_done
.bae_plain_alloc:
    call ap_malloc
    INIT_OBJ_RC rax
    mov rdx, [rbp - BAE_TYPE]
    mov [rax + PyByteArrayObject.ob_type], rdx
.bae_alloc_done:
    mov rbx, rax
    mov qword [rbx + PyByteArrayObject.ob_size], 0
    mov qword [rbx + PyByteArrayObject.ob_cap], 0
    mov qword [rbx + PyByteArrayObject.ob_bytes], 0
    mov qword [rbx + PyByteArrayObject.ob_exports], 0
    mov rcx, [rbp - BAE_SIZE]
    sub rcx, PyByteArrayObject_size
    jle .bae_no_tail
    lea rdi, [rbx + PyByteArrayObject_size]
    xor eax, eax
.bae_zero_tail:
    mov [rdi], rax
    add rdi, 8
    sub rcx, 8
    jg .bae_zero_tail
.bae_no_tail:
    mov rdx, [rbp - BAE_TYPE]
    INCREF rdx
    test qword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_HAVE_GC
    jz .bae_no_track
    mov rdi, rbx
    call gc_track
.bae_no_track:
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC bytearray_alloc_empty

;; ============================================================================
;; bytearray_method_new(rdi = args including cls, rsi = total count) -> Value
;; Fails: 0
;; bytearray.__new__(cls, *args, **kwargs) ignores constructor args and returns
;; an empty instance; bytearray.__init__ populates it.
;; ============================================================================
global bytearray_method_new
DEF_FUNC bytearray_method_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .bdn_validate
    sub rdx, [rax + PyTupleObject.ob_size]
.bdn_validate:
    extern new_check_class
    lea rdi, [rel bytearray_type]
    mov rsi, rbx
    call new_check_class
    ERR_NULL .bdn_fail
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, rax
    call bytearray_alloc_empty
    jmp .bdn_out
.bdn_fail:
    mov qword [gs:ThreadState.kw_names_pending], 0
    xor eax, eax
.bdn_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC bytearray_method_new

;; ============================================================================
;; bytearray_init_from_args(rdi = self, rsi = args, rdx = nargs)
;;   -> eax = 1 on success, 0 on error
;; Fails: 0
;; Shared body for bytearray(...) and bytearray.__init__(self, ...).
;; ============================================================================
BIA_SELF  equ 8
BIA_BUF   equ 16
BIA_LEN   equ 24
BIA_BOUND equ 48            ; 3 Values: source, encoding, errors
BIA_ITER  equ 56
BIA_ITEM  equ 64
BIA_FRAME equ 72            ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL bytearray_init_from_args, BIA_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - BIA_SELF], rdi
    mov qword [rbp - BIA_ITER], 0

    ; Bind optional keyword arguments (source, encoding, errors).
    cmp rdx, 2
    jae .bia_bind
    cmp qword [gs:ThreadState.kw_names_pending], 0
    je .bia_bound
.bia_bind:
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rbp - BIA_BOUND]
    mov ecx, 1                  ; is_bytearray = 1
    extern bytes_bind_args
    call bytes_bind_args
    ERR_M1 .bia_fail
    mov rdx, rax
    lea rsi, [rbp - BIA_BOUND]
.bia_bound:
    ; Clear existing contents first (matches CPython: b.__init__(b) -> b'',
    ; and refuses if exported and non-empty).
    cmp qword [rbx + PyByteArrayObject.ob_size], 0
    je .bia_cleared
    push rsi
    push rdx
    mov rdi, rbx
    xor esi, esi
    call bytearray_resize
    pop rdx
    pop rsi
    test eax, eax
    jz .bia_fail
.bia_cleared:
    test rdx, rdx
    jz .bia_ok

    ; When initialized from a single general iterable (not int/index/str/bytes/
    ; bytearray/memoryview/buffer), append directly into self so a generator
    ; inspecting self (test_init_alloc) sees live growth and __alloc__() > len().
    cmp rdx, 1
    jne .bia_via_source
    mov rdi, [rsi]
    V_TEST_PTR rdi, rax
    ja .bia_via_source
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], \
        TYPE_FLAG_INT_SUBCLASS | TYPE_FLAG_STR_SUBCLASS | \
        TYPE_FLAG_BYTES_SUBCLASS | TYPE_FLAG_BYTEARRAY_SUBCLASS
    jnz .bia_via_source
    extern bool_type, memoryview_type
    IS_TYPE rax, bool_type
    je .bia_via_source
    IS_TYPE rax, memoryview_type
    je .bia_via_source
    mov rcx, [rax + PyTypeObject.tp_as_number]
    test rcx, rcx
    jz .bia_chk_buf
    cmp qword [rcx + PyNumberMethods.nb_index], 0
    jne .bia_via_source
.bia_chk_buf:
    cmp qword [rax + PyTypeObject.tp_as_buffer], 0
    jne .bia_via_source
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .bia_via_source         ; may define __buffer__ or custom __index__

    ; Direct streaming iteration into self.
    push rsi
    sub rsp, 8
    extern get_iterator_opt
    call get_iterator_opt
    add rsp, 8
    pop rsi
    ERR_PENDING .bia_fail
    test rax, rax
    jz .bia_not_iter
    mov [rbp - BIA_ITER], rax
.bia_iter_loop:
    mov rdi, [rbp - BIA_ITER]
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_iternext]
    call rax
    test rax, rax
    jz .bia_iter_eof
    mov [rbp - BIA_ITEM], rax
    mov rdi, rax
    extern bls_item_byte
    call bls_item_byte
    test eax, eax
    js .bia_iter_reject
    push rax
    sub rsp, 8
    mov rdi, [rbp - BIA_ITEM]
    DECREF_V rdi, rcx
    mov rdi, rbx
    mov rsi, [rbx + PyByteArrayObject.ob_size]
    inc rsi
    call bytearray_resize
    test eax, eax
    jz .bia_iter_resize_fail
    add rsp, 8
    pop rax
    mov rcx, [rbx + PyByteArrayObject.ob_size]
    dec rcx
    mov rdx, [rbx + PyByteArrayObject.ob_bytes]
    mov [rdx + rcx], al
    jmp .bia_iter_loop

.bia_iter_resize_fail:
    add rsp, 16
    jmp .bia_iter_cleanup_fail
.bia_iter_eof:
    mov rdi, [rbp - BIA_ITER]
    mov qword [rbp - BIA_ITER], 0
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .bia_fail
    jmp .bia_ok

.bia_iter_reject:
    cmp eax, -1
    je .bia_iter_bad_type
    push rax
    sub rsp, 8
    mov rdi, [rbp - BIA_ITEM]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    cmp eax, -3
    je .bia_iter_cleanup_fail
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel bytearray_range_msg]
    call set_exception
    jmp .bia_iter_cleanup_fail
.bia_iter_bad_type:
    CSTRING rdi, `'\x01' object cannot be interpreted as an integer`
    mov rsi, [rbp - BIA_ITEM]
    extern set_type_error_with_name
    call set_type_error_with_name
    mov rdi, [rbp - BIA_ITEM]
    DECREF_V rdi, rcx
.bia_iter_cleanup_fail:
    mov rdi, [rbp - BIA_ITER]
    test rdi, rdi
    jz .bia_fail
    mov qword [rbp - BIA_ITER], 0
    call obj_decref
    jmp .bia_fail

.bia_not_iter:
    mov rsi, [rsi]
    lea rdi, [rel bytearray_conv_msg]
    call set_type_error_with_name
    jmp .bia_fail

.bia_via_source:
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel bytearray_range_msg]
    lea rcx, [rel bytearray_enc_msg]
    lea r8, [rel bytearray_arity_msg]
    lea r9, [rel bytearray_conv_msg]
    call byteslike_source
    ERR_PENDING .bia_fail
    mov [rbp - BIA_BUF], rax
    mov [rbp - BIA_LEN], rdx

    mov rdi, rbx
    mov rsi, rdx
    call bytearray_resize
    test eax, eax
    jz .bia_free_fail
    mov rcx, [rbp - BIA_LEN]
    test rcx, rcx
    jz .bia_no_copy
    mov rdi, [rbx + PyByteArrayObject.ob_bytes]
    mov rsi, [rbp - BIA_BUF]
    mov rdx, rcx
    call ap_memcpy
.bia_no_copy:
    mov rdi, [rbp - BIA_BUF]
    test rdi, rdi
    jz .bia_ok
    call ap_free
.bia_ok:
    mov eax, 1
    pop rbx
    leave
    ret

.bia_free_fail:
    mov rdi, [rbp - BIA_BUF]
    test rdi, rdi
    jz .bia_fail
    call ap_free
.bia_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC bytearray_init_from_args

;; ============================================================================
;; bytearray_method_init(args, nargs) -> None
;; Fails: 0
;; bytearray.__init__(self, *args, **kwargs)
;; ============================================================================
global bytearray_method_init
DEF_FUNC bytearray_method_init
    test rsi, rsi
    jz .bdi_type
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .bdi_type
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BYTEARRAY_SUBCLASS
    jz .bdi_type
    mov rdx, rsi
    dec rdx
    lea rsi, [rdi + ARG1]
    mov rdi, rax
    call bytearray_init_from_args       ; err: returns 0 on error, checked below
    test eax, eax
    jz .bdi_fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.bdi_type:
    mov qword [gs:ThreadState.kw_names_pending], 0
    SET_EXC exc_TypeError_type, "descriptor '__init__' requires a 'bytearray' object"
.bdi_fail:
    RET_NULL
    leave
    ret
END_FUNC bytearray_method_init

;; ============================================================================
;; bytearray_type_call(type, args, nargs) -> (rax, edx) = a bytearray, heap ptr
;; Fails: 0
;; Constructor: bytearray(...)
;; ============================================================================
global bytearray_type_call
BA_ARGS  equ 8
BA_NARGS equ 16
BA_OBJ   equ 24
BA_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC bytearray_type_call, BA_FRAME
    ; rdi=type, rsi=args, rdx=nargs
    mov [rbp - BA_ARGS], rsi
    mov [rbp - BA_NARGS], rdx
    call bytearray_alloc_empty
    mov [rbp - BA_OBJ], rax
    mov rdi, rax

    ; bytearray(n): straight into its buffer, where the road below needs room
    ; for the bytes twice.
    cmp qword [rbp - BA_NARGS], 1
    jne .ba_source
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .ba_source
    mov rsi, [rbp - BA_ARGS]
    mov rsi, [rsi]
    V_IS_INT rsi, rcx
    jb .ba_source
    V_TO_I64 rsi
    test rsi, rsi
    jle .ba_source
    call bytearray_resize
    ERR_NULL .ba_fail
    mov rax, [rbp - BA_OBJ]
    mov rdi, [rax + PyByteArrayObject.ob_bytes]
    mov rdx, [rax + PyByteArrayObject.ob_size]
    xor esi, esi
    extern ap_memset
    call ap_memset
    mov rax, [rbp - BA_OBJ]
    leave
    ret

.ba_source:
    mov rsi, [rbp - BA_ARGS]
    mov rdx, [rbp - BA_NARGS]
    call bytearray_init_from_args       ; err: returns 0 on error, checked below
    test eax, eax
    jz .ba_fail
    mov rax, [rbp - BA_OBJ]
    leave
    ret
.ba_fail:
    mov rdi, [rbp - BA_OBJ]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC bytearray_type_call

;; ============================================================================
;; bytearray_resize(rdi = self, rsi = the new length) -> eax = 1 on success
;;
;; Grows the buffer to hold at least the new length, doubling so that n
;; appends cost O(n) copies in total, and never shrinks the allocation --
;; only ob_size moves down.  One byte past ob_size is always a NUL, so the
;; data pointer can be handed to anything expecting a C string.
;;
;; The bytes between the previous and new length are NOT initialised; the caller
;; fills them.  bytearray(n) zeroes them itself.
;; ============================================================================
; Several bytearray mutators move bytes with ap_memmove BEFORE they call
; bytearray_resize, and call it only to settle ob_size afterwards.  For those
; the guard inside resize fires too late -- the view's bytes have already
; shifted under it -- so they ask up front instead.
%macro BA_REFUSE_IF_EXPORTED 2  ; %1 = register holding the bytearray,
                                ; %2 = the caller's error exit
    cmp qword [%1 + PyByteArrayObject.ob_exports], 0
    jle %%ok
    FAIL exc_BufferError_type, "Existing exports of data: object cannot be re-sized", %2
%%ok:
%endmacro

;; bytearray_resize(rdi=self, rsi=new_size) -> eax = 1 on success, 0 on error
BRS_SELF  equ 8
BRS_NEW   equ 16
BRS_CAP   equ 24
BRS_FRAME equ 32            ; + 0 pushes = 32

DEF_FUNC bytearray_resize, BRS_FRAME
    mov [rbp - BRS_SELF], rdi
    mov [rbp - BRS_NEW], rsi

    ; A live memoryview points straight into ob_bytes, so a length change
    ; leaves it dangling.  CPython refuses one; there was nothing here to
    ; refuse it with, and `m = memoryview(ba); ba.extend(b'x'*200)` corrupted
    ; the heap outright.  The same length is always allowed, which is what
    ; keeps reverse() and a same-size slice assignment legal with a view out.
    ;
    ; SET_EXC, not RAISE: bytearray_ass_subscript holds an owned source buffer
    ; and an owned temp bytearray across this call, and a RAISE abandons the C
    ; stack and both of them.  The 0 return already means failure and cannot
    ; be confused with anything: the only other is mem_fits, which raises
    ; too.
    cmp rsi, [rdi + PyByteArrayObject.ob_size]
    je .brs_exports_ok
    cmp qword [rdi + PyByteArrayObject.ob_exports], 0
    jle .brs_exports_ok
    SET_EXC exc_BufferError_type, "Existing exports of data: object cannot be re-sized"
    xor eax, eax
    leave
    ret
.brs_exports_ok:
    mov rdi, [rbp - BRS_SELF]
    mov rsi, [rbp - BRS_NEW]
    mov rcx, [rdi + PyByteArrayObject.ob_cap]
    ; A fresh object has no buffer at all, and the NUL below has to go
    ; somewhere -- so allocate even when the requested length is 0.
    cmp qword [rdi + PyByteArrayObject.ob_bytes], 0
    je .brs_grow
    cmp rsi, rcx
    jbe .brs_fits
.brs_grow:

    ; Grow: at least double, and at least the requested size, with a floor
    ; so that a handful of appends does not reallocate every time.
    lea rax, [rcx + rcx]
    cmp rax, rsi
    jae .brs_have_cap
    mov rax, rsi
.brs_have_cap:
    cmp rax, 16
    jae .brs_cap_ok
    mov eax, 16
.brs_cap_ok:
    mov [rbp - BRS_CAP], rax
    lea rdi, [rax + 1]          ; + 1 for the NUL
    call mem_fits
    ERR_NULL .brs_fail
    mov rsi, rdi
    mov rdi, [rbp - BRS_SELF]
    mov rdi, [rdi + PyByteArrayObject.ob_bytes]
    call ap_realloc             ; ap_realloc(NULL, n) is malloc(n)
    mov rdi, [rbp - BRS_SELF]
    mov [rdi + PyByteArrayObject.ob_bytes], rax
    mov rcx, [rbp - BRS_CAP]
    mov [rdi + PyByteArrayObject.ob_cap], rcx

.brs_fits:
    mov rdi, [rbp - BRS_SELF]
    mov rsi, [rbp - BRS_NEW]
    mov [rdi + PyByteArrayObject.ob_size], rsi
    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    mov byte [rax + rsi], 0
    mov eax, 1
    leave
    ret

.brs_fail:
    xor eax, eax
    leave
    ret
END_FUNC bytearray_resize

;; ============================================================================
;; bytearray_data(rdi = self) -> rax = the buffer, never NULL
;;
;; An empty bytearray built by something other than the constructor could
;; have a NULL ob_bytes; every reader would then dereference it.  This hands
;; back a pointer to a static NUL instead.
;; ============================================================================
;; ============================================================================
;; bytearray_getitem(rdi = self, rsi = index) -> a Value, the byte as an int
;; Fails: 0
;; sq_item, the counterpart of bytes_getitem.
;; ============================================================================
DEF_FUNC_BARE_LOCAL bytearray_getitem
    OBJ_LOCK rdi
    test rsi, rsi
    jns .bag_positive
    add rsi, [rdi + PyByteArrayObject.ob_size]
.bag_positive:
    cmp rsi, [rdi + PyByteArrayObject.ob_size]
    jge .bag_unlock_index_error
    test rsi, rsi
    jl .bag_unlock_index_error

    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    test rax, rax
    jz .bag_unlock_index_error  ; empty: every index is out of range
    movzx eax, byte [rax + rsi]
    OBJ_UNLOCK rdi
    V_PACK_I64 rax, rdx
    ret

.bag_unlock_index_error:
    OBJ_UNLOCK rdi
.bag_index_error:
    sub rsp, 8                  ; no frame here: align the call
    SET_EXC exc_IndexError_type, "bytearray index out of range"
    add rsp, 8
    RET_NULL
    ret
END_FUNC bytearray_getitem

;; bytearray_data(rdi=self) -> rax = byte buffer (never NULL)
DEF_FUNC_BARE bytearray_data
    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    test rax, rax
    jnz .bad_have
    lea rax, [rel bytearray_empty_data]
.bad_have:
    ret
END_FUNC bytearray_data

;; ============================================================================
;; bytearray_index_arg(rdi = Value) -> rax = 0..255
;; Fails: -1
;;
;; The value side of `b[i] = v` and of append(): CPython takes any object with
;; __index__ and refuses anything outside a byte.
;; ============================================================================
DEF_FUNC_LOCAL bytearray_index_arg
    call obj_as_index
    ERR_M1 .bia_fail
    test rax, rax
    jl .bia_range
    cmp rax, 255
    jg .bia_range
    leave
    ret
.bia_range:
    SET_EXC exc_ValueError_type, "byte must be in range(0, 256)"
.bia_fail:
    mov rax, -1
    leave
    ret
END_FUNC bytearray_index_arg

;; ============================================================================
;; bytearray_new(rdi = data or NULL, rsi = length) -> rax = a new bytearray
;;
;; The one place a bytearray is built from a byte range.  Everything that
;; returns a new bytearray -- a slice, copy(), the concatenations -- goes
;; through it rather than repeating the allocate-resize-copy triple.
;; ============================================================================
BAN_SRC   equ 8
BAN_LEN   equ 16
BAN_OBJ   equ 24
BAN_FRAME equ 32            ; + 0 pushes = 32

DEF_FUNC bytearray_new, BAN_FRAME
    mov [rbp - BAN_SRC], rdi
    mov [rbp - BAN_LEN], rsi
    mov edi, PyByteArrayObject_size
    call ap_malloc
    test rax, rax
    jz .ban_fail
    mov [rbp - BAN_OBJ], rax
    INIT_OBJ_RC rax
    lea rcx, [rel bytearray_type]
    mov [rax + PyByteArrayObject.ob_type], rcx
    mov qword [rax + PyByteArrayObject.ob_size], 0
    mov qword [rax + PyByteArrayObject.ob_cap], 0
    mov qword [rax + PyByteArrayObject.ob_bytes], 0
    mov qword [rax + PyByteArrayObject.ob_exports], 0
    INCREF rcx

    mov rdi, rax
    mov rsi, [rbp - BAN_LEN]
    call bytearray_resize
    test eax, eax
    jz .ban_fail_free

    mov rdx, [rbp - BAN_LEN]
    test rdx, rdx
    jz .ban_done
    mov rsi, [rbp - BAN_SRC]
    test rsi, rsi
    jz .ban_done                ; no source: the caller fills it
    mov rax, [rbp - BAN_OBJ]
    mov rdi, [rax + PyByteArrayObject.ob_bytes]
    call ap_memcpy
.ban_done:
    mov rax, [rbp - BAN_OBJ]
    leave
    ret
.ban_fail_free:
    mov rdi, [rbp - BAN_OBJ]
    call ap_free
.ban_fail:
    xor eax, eax
    leave
    ret
END_FUNC bytearray_new

;; ============================================================================
;; bytearray_subscript(rdi = self, rsi = key Value) -> rax = Value
;; Fails: 0
;;
;; An int gives the byte as an int; a slice gives a new BYTEARRAY, as CPython
;; does -- bytes gives bytes and bytearray gives bytearray.
;; ============================================================================
BSU_SELF  equ 8
BSU_KEY   equ 16
BSU_START equ 24
BSU_STEP  equ 32
BSU_LEN   equ 40
BSU_OUT   equ 48
BSU_KEYTAG equ 56
BSU_IDX   equ 64            ; the index, across bytearray_data
BSU_FRAME equ 64            ; + 0 pushes = 64, 16-aligned

DEF_FUNC bytearray_subscript, BSU_FRAME
    mov [rbp - BSU_SELF], rdi
    mov [rbp - BSU_KEY], rsi

    V_TEST_PTR rsi, rdx
    ja .bsu_int                 ; immediate: int index or non-pointer error
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    je .bsu_slice

.bsu_int:
    mov rdi, [rbp - BSU_KEY]
    lea rsi, [rel bsu_index_msg]
    call obj_as_index_seq
    ERR_M1 .bsu_fail
    mov rcx, [rbp - BSU_SELF]
    OBJ_LOCK rcx
    mov rdx, [rcx + PyByteArrayObject.ob_size]
    test rax, rax
    jns .bsu_have_index
    add rax, rdx                ; a negative index counts from the end
.bsu_have_index:
    test rax, rax
    jl .bsu_unlock_range
    cmp rax, rdx
    jge .bsu_unlock_range
    mov [rbp - BSU_IDX], rax
    mov rdi, rcx
    call bytearray_data
    mov rcx, [rbp - BSU_IDX]
    movzx eax, byte [rax + rcx]
    mov rcx, [rbp - BSU_SELF]
    OBJ_UNLOCK rcx
    V_PACK_I64 rax, rcx
    leave
    ret

.bsu_slice:
    mov rdi, [rbp - BSU_KEY]
    mov rcx, [rbp - BSU_SELF]
    lea rsi, [rcx + PyByteArrayObject.ob_size]
    call slice_indices_live     ; rax = start, rdx = stop, rcx = step
    ERR_M1 .bsu_fail
    mov r8, [rbp - BSU_SELF]
    OBJ_LOCK r8
    ; Re-clamp start/stop against live ob_size under OBJ_LOCK
    mov r9, [r8 + PyByteArrayObject.ob_size]
    test rcx, rcx
    js .bsu_clamp_neg
    cmp rax, r9
    cmovg rax, r9
    cmp rdx, r9
    cmovg rdx, r9
    jmp .bsu_clamped
.bsu_clamp_neg:
    cmp rax, r9
    jl .bsu_clamped
    lea rax, [r9 - 1]
.bsu_clamped:
    mov [rbp - BSU_START], rax
    mov [rbp - BSU_STEP], rcx
    mov rdi, rax
    mov rsi, rdx
    call slice_length
    mov [rbp - BSU_LEN], rax

    xor edi, edi
    mov rsi, rax
    call bytearray_new
    test rax, rax
    jz .bsu_unlock_fail
    mov [rbp - BSU_OUT], rax

    mov rdi, [rbp - BSU_SELF]
    call bytearray_data
    mov rsi, rax
    mov rdx, [rbp - BSU_OUT]
    mov rdx, [rdx + PyByteArrayObject.ob_bytes]
    mov r8, [rbp - BSU_START]
    mov r9, [rbp - BSU_STEP]
    xor ecx, ecx
.bsu_copy:
    cmp rcx, [rbp - BSU_LEN]
    jge .bsu_copied
    movzx eax, byte [rsi + r8]
    mov [rdx + rcx], al
    add r8, r9
    inc rcx
    jmp .bsu_copy
.bsu_copied:
    mov rcx, [rbp - BSU_SELF]
    OBJ_UNLOCK rcx
    mov rax, [rbp - BSU_OUT]
    leave
    ret

.bsu_unlock_fail:
    mov rcx, [rbp - BSU_SELF]
    OBJ_UNLOCK rcx
.bsu_fail:
    RET_NULL
    leave
    ret
.bsu_unlock_range:
    mov rcx, [rbp - BSU_SELF]
    OBJ_UNLOCK rcx
.bsu_range:
    FAIL exc_IndexError_type, "bytearray index out of range", .bsu_fail
END_FUNC bytearray_subscript

section .rodata
bsu_index_msg: db `bytearray indices must be integers or slices, not \x01`, 0
section .text

;; ============================================================================
;; slice_length(rdi = start, rsi = stop, rcx = step) -> rax = element count
;;
;; The count slice_indices does not return.  Shared by every bytearray slice
;; operation, each of which needs it before it can size a buffer.
;; ============================================================================
DEF_FUNC_BARE_LOCAL slice_length
    test rcx, rcx
    js .sln_negative
    mov rax, rsi
    sub rax, rdi                ; stop - start
    jle .sln_zero
    ; ceil(span / step)
    add rax, rcx
    dec rax
    xor edx, edx
    div rcx
    ret
.sln_negative:
    mov rax, rdi
    sub rax, rsi                ; start - stop
    jle .sln_zero
    mov r8, rcx
    neg r8
    add rax, r8
    dec rax
    xor edx, edx
    div r8
    ret
.sln_zero:
    xor eax, eax
    ret
END_FUNC slice_length

;; ============================================================================
;; bytearray_ass_subscript(rdi = self, rsi = key Value, rdx = value Value)
;;   -> rax = 0 on success
;; Fails: -1
;;
;; b[i] = v, b[i:j] = v, b[i:j:k] = v, and all three deletions -- a NULL value
;; Value means del, which is how mp_ass_subscript spells it everywhere.
;;
;; The simple-slice case is the one CPython's regex compiler needs
;; (`data[0:0] = ...`), and it is the only one that changes the length: the
;; tail is moved and the buffer grown or the size dropped.
;; ============================================================================
BAS_SELF  equ 8
BAS_KEY   equ 16
BAS_KTAG  equ 24
BAS_VAL   equ 32
BAS_SRC   equ 40            ; the replacement bytes
BAS_SLEN  equ 48            ; and how many
BAS_START equ 56
BAS_STOP  equ 64
BAS_STEP  equ 72
BAS_N     equ 80            ; the slice's element count
BAS_TMP   equ 88            ; a copy, when source and target are the same object
BAS_SPAN  equ 96            ; bytes the span gives up, across the two calls below
BAS_SAVE  equ 104           ; a scratch value held across one call
BAS_FRAME equ 104           ; + 1 push = 112, 16-aligned

DEF_FUNC bytearray_ass_subscript, BAS_FRAME
    push rbx
    mov [rbp - BAS_SELF], rdi
    mov [rbp - BAS_VAL], rdx
    mov qword [rbp - BAS_TMP], 0
    mov qword [rbp - BAS_SRC], 0        ; both are what the error exit releases
    mov [rbp - BAS_KEY], rsi

    V_TEST_PTR rsi, rcx
    ja .bas_int
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    je .bas_slice

;; --- b[i] = v, and del b[i] ------------------------------------------------
.bas_int:
    mov rdi, [rbp - BAS_KEY]
    lea rsi, [rel bsu_index_msg]
    call obj_as_index_seq
    ERR_M1 .bas_fail
    mov rbx, rax

    cmp qword [rbp - BAS_VAL], 0
    je .bas_del_one

    mov rdi, [rbp - BAS_VAL]
    call bytearray_index_arg    ; 0..255 (runs __index__ unlocked)
    ERR_M1 .bas_fail
    mov rcx, rax
    mov rdi, [rbp - BAS_SELF]
    OBJ_LOCK rdi
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    test rbx, rbx
    jns .bas_int_bounds
    add rbx, rdx
.bas_int_bounds:
    test rbx, rbx
    jl .bas_unlock_range
    cmp rbx, rdx
    jge .bas_unlock_range
    mov [rbp - BAS_SAVE], rcx
    call bytearray_data
    mov rcx, [rbp - BAS_SAVE]
    mov [rax + rbx], cl
    mov rdi, [rbp - BAS_SELF]
    OBJ_UNLOCK rdi
    xor eax, eax
    pop rbx
    leave
    ret

.bas_del_one:
    mov rdi, [rbp - BAS_SELF]
    OBJ_LOCK rdi
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    test rbx, rbx
    jns .bas_del_bounds
    add rbx, rdx
.bas_del_bounds:
    test rbx, rbx
    jl .bas_unlock_range
    cmp rbx, rdx
    jge .bas_unlock_range
    cmp qword [rdi + PyByteArrayObject.ob_exports], 0
    jg .bas_unlock_exported
    call bytearray_data
    mov rcx, [rbp - BAS_SELF]
    mov rdx, [rcx + PyByteArrayObject.ob_size]
    lea rdi, [rax + rbx]
    lea rsi, [rdi + 1]
    sub rdx, rbx
    dec rdx
    call ap_memmove
    mov rdi, [rbp - BAS_SELF]
    mov rsi, [rdi + PyByteArrayObject.ob_size]
    dec rsi
    call bytearray_resize
    mov rdi, [rbp - BAS_SELF]
    OBJ_UNLOCK rdi
    xor eax, eax
    pop rbx
    leave
    ret

.bas_unlock_range:
    mov rdi, [rbp - BAS_SELF]
    OBJ_UNLOCK rdi
    jmp .bas_range
.bas_unlock_exported:
    mov rdi, [rbp - BAS_SELF]
    OBJ_UNLOCK rdi
    jmp .bas_span_exported

;; --- the slice forms -------------------------------------------------------
.bas_slice:
    mov rdi, [rbp - BAS_KEY]
    mov rcx, [rbp - BAS_SELF]
    lea rsi, [rcx + PyByteArrayObject.ob_size]      ; the LIVE length
    call slice_indices_live
    ERR_M1 .bas_fail
    mov [rbp - BAS_START], rax
    mov [rbp - BAS_STOP], rdx
    mov [rbp - BAS_STEP], rcx
    mov rdi, rax
    mov rsi, rdx
    call slice_length
    mov [rbp - BAS_N], rax

    ; The replacement, as a byte range.  A deletion has none.
    mov qword [rbp - BAS_SRC], 0
    mov qword [rbp - BAS_SLEN], 0
    cmp qword [rbp - BAS_VAL], 0
    je .bas_have_src

    ; Assigning a bytearray to a slice of ITSELF would read the buffer while
    ; moving it, so take a copy first.
    mov rdi, [rbp - BAS_VAL]
    cmp rdi, [rbp - BAS_SELF]
    jne .bas_src_from_value
    call bytearray_data
    mov rdi, rax
    mov rcx, [rbp - BAS_SELF]
    mov rsi, [rcx + PyByteArrayObject.ob_size]
    call bytearray_new
    test rax, rax
    jz .bas_fail
    mov [rbp - BAS_TMP], rax
    mov rdi, rax

.bas_src_from_value:
    ; Slice assignment accepts bytes, buffers, or iterables of ints (never
    ; int/bool/__index__ counts).  CPython also rejects objects with __index__
    ; even if they define __iter__.
    mov [rbp - BAS_VAL], rdi
    V_TEST_PTR rdi, rax
    ja .bas_call_bls
    mov rax, [rdi + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_as_number]
    test rcx, rcx
    jz .bas_call_bls
    cmp qword [rcx + PyNumberMethods.nb_index], 0
    jne .bas_slice_bad_type
.bas_call_bls:
    lea rdi, [rbp - BAS_VAL]
    mov rsi, -1                 ; iterable/buffer-only mode
    lea rdx, [rel bytearray_range_msg]
    lea rcx, [rel bytearray_enc_msg]
    lea r8, [rel bytearray_arity_msg]
    lea r9, [rel bytearray_slice_conv_msg]
    call byteslike_source
    ERR_PENDING .bas_fail
    mov [rbp - BAS_SRC], rax
    mov [rbp - BAS_SLEN], rdx

.bas_have_src:
    ; Lock self across re-clamp, export check, resize, and byte mutation.
    mov rcx, [rbp - BAS_SELF]
    OBJ_LOCK rcx
    mov rax, [rcx + PyByteArrayObject.ob_size]
    cmp qword [rbp - BAS_STEP], 1
    jne .bas_ext_reclamp
    cmp [rbp - BAS_START], rax
    jbe .bas_start_live
    mov [rbp - BAS_START], rax
.bas_start_live:
    cmp [rbp - BAS_STOP], rax
    jbe .bas_reclamped
    mov [rbp - BAS_STOP], rax
    jmp .bas_reclamped
.bas_ext_reclamp:
    mov rdx, [rbp - BAS_N]
    test rdx, rdx
    jz .bas_reclamped
    cmp [rbp - BAS_START], rax
    jae .bas_ext_stale
    dec rdx
    imul rdx, [rbp - BAS_STEP]
    add rdx, [rbp - BAS_START]
    cmp rdx, rax
    jb .bas_reclamped
.bas_ext_stale:
    mov qword [rbp - BAS_N], 0
.bas_reclamped:
    cmp qword [rbp - BAS_STEP], 1
    jne .bas_extended

;; --- b[i:j] = v: the only form that changes the length ---------------------
    mov r8, [rbp - BAS_STOP]
    mov r9, [rbp - BAS_START]
    cmp r8, r9
    jge .bas_span_ok
    mov r8, r9
.bas_span_ok:
    sub r8, r9
    mov rcx, [rbp - BAS_SELF]
    cmp qword [rcx + PyByteArrayObject.ob_exports], 0
    jle .bas_span_exports_ok
    mov rdx, [rcx + PyByteArrayObject.ob_size]
    sub rdx, r8
    add rdx, [rbp - BAS_SLEN]
    cmp rdx, [rcx + PyByteArrayObject.ob_size]
    je .bas_span_exports_ok
    jmp .bas_unlock_exported
.bas_span_exports_ok:
    mov [rbp - BAS_SPAN], r8
    mov rcx, [rbp - BAS_SLEN]
    mov rdi, [rbp - BAS_SELF]
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov rbx, rdx
    sub rbx, r8
    sub rbx, r9
    add rdx, rcx
    sub rdx, r8

    cmp rdx, [rdi + PyByteArrayObject.ob_size]
    jbe .bas_no_grow
    mov rsi, rdx
    push rdx
    push rcx
    call bytearray_resize
    pop rcx
    pop rdx
    test eax, eax
    jz .bas_unlock_fail
.bas_no_grow:
    mov rdi, [rbp - BAS_SELF]
    push rdx
    push rcx
    call bytearray_data
    pop rcx
    pop rdx
    mov rsi, rax
    mov r9, [rbp - BAS_START]
    lea rdi, [rax + r9]
    add rdi, rcx
    lea rsi, [rax + r9]
    add rsi, [rbp - BAS_SPAN]
    push rdx
    push rcx
    mov rdx, rbx
    call ap_memmove
    pop rcx
    pop rdx

    test rcx, rcx
    jz .bas_no_fill
    mov rdi, [rbp - BAS_SELF]
    push rdx
    push rcx
    call bytearray_data
    pop rcx
    pop rdx
    mov r9, [rbp - BAS_START]
    lea rdi, [rax + r9]
    mov rsi, [rbp - BAS_SRC]
    mov [rbp - BAS_SAVE], rdx
    mov rdx, rcx
    call ap_memcpy
    mov rdx, [rbp - BAS_SAVE]
.bas_no_fill:
    mov rdi, [rbp - BAS_SELF]
    mov rsi, rdx
    call bytearray_resize
    jmp .bas_unlock_done

;; --- b[i:j:k] = v, which must match the slice length exactly ---------------
.bas_extended:
    cmp qword [rbp - BAS_VAL], 0
    je .bas_ext_delete
    mov rax, [rbp - BAS_SLEN]
    test rax, rax
    jz .bas_ext_delete
    cmp rax, [rbp - BAS_N]
    jne .bas_unlock_ext_mismatch
    mov rdi, [rbp - BAS_SELF]
    call bytearray_data
    mov rdx, [rbp - BAS_SRC]
    mov r8, [rbp - BAS_START]
    mov r9, [rbp - BAS_STEP]
    xor ecx, ecx
.bas_ext_loop:
    cmp rcx, [rbp - BAS_N]
    jge .bas_unlock_done
    movzx esi, byte [rdx + rcx]
    mov [rax + r8], sil
    add r8, r9
    inc rcx
    jmp .bas_ext_loop

.bas_ext_delete:
    cmp qword [rbp - BAS_N], 0
    jle .bas_ext_delete_go
    mov rdi, [rbp - BAS_SELF]
    cmp qword [rdi + PyByteArrayObject.ob_exports], 0
    jg .bas_unlock_exported
.bas_ext_delete_go:
    mov rdi, [rbp - BAS_SELF]
    call bytearray_data
    mov rcx, [rbp - BAS_SELF]
    mov r10, [rcx + PyByteArrayObject.ob_size]
    mov r8, [rbp - BAS_START]
    mov r9, [rbp - BAS_STEP]
    test r9, r9
    jns .bas_extdel_ready
    mov rdx, [rbp - BAS_N]
    dec rdx
    jl .bas_extdel_ready
    imul rdx, r9
    add r8, rdx
    neg r9
.bas_extdel_ready:
    xor ecx, ecx
    xor rsi, rsi
    xor rdi, rdi
.bas_extdel_loop:
    cmp rsi, r10
    jge .bas_extdel_done
    cmp rcx, [rbp - BAS_N]
    jge .bas_extdel_keep
    cmp rsi, r8
    jne .bas_extdel_keep
    add r8, r9
    inc rcx
    inc rsi
    jmp .bas_extdel_loop
.bas_extdel_keep:
    movzx edx, byte [rax + rsi]
    mov [rax + rdi], dl
    inc rdi
    inc rsi
    jmp .bas_extdel_loop
.bas_extdel_done:
    mov rsi, rdi
    mov rdi, [rbp - BAS_SELF]
    call bytearray_resize

.bas_unlock_done:
    mov rdi, [rbp - BAS_SELF]
    OBJ_UNLOCK rdi
.bas_done:
    mov rdi, [rbp - BAS_SRC]
    test rdi, rdi
    jz .bas_no_src_free
    call ap_free
.bas_no_src_free:
    mov rdi, [rbp - BAS_TMP]
    test rdi, rdi
    jz .bas_ok
    call obj_decref
.bas_ok:
    xor eax, eax
    pop rbx
    leave
    ret

.bas_unlock_fail:
    mov rdi, [rbp - BAS_SELF]
    OBJ_UNLOCK rdi
    jmp .bas_fail
.bas_unlock_ext_mismatch:
    mov rdi, [rbp - BAS_SELF]
    OBJ_UNLOCK rdi
    jmp .bas_ext_mismatch

.bas_fail:
    ; The one error exit.  The replacement bytes and the copy made when the
    ; source is this same object are both released here, whichever exist.
    mov rdi, [rbp - BAS_SRC]
    test rdi, rdi
    jz .bas_fail_tmp
    call ap_free
.bas_fail_tmp:
    mov rdi, [rbp - BAS_TMP]
    test rdi, rdi
    jz .bas_fail_out
    call obj_decref
.bas_fail_out:
    mov rax, -1
    pop rbx
    leave
    ret

.bas_range:
    FAIL exc_IndexError_type, "bytearray index out of range", .bas_fail

.bas_slice_bad_type:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel bytearray_slice_conv_msg]
    call set_exception
    jmp .bas_fail

.bas_span_exported:
    FAIL exc_BufferError_type, "Existing exports of data: object cannot be re-sized", .bas_fail

.bas_ext_mismatch:
    ; "attempt to assign bytes of size 3 to extended slice of size 2"
    sub rsp, 128
    mov rdi, rsp
    lea rsi, [rel bas_msg_size]
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - BAS_SLEN]
    extern msg_append_i64
    call msg_append_i64
    mov rdi, rax
    lea rsi, [rel bas_msg_to]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - BAS_N]
    call msg_append_i64
    lea rdi, [rel exc_ValueError_type]
    mov rsi, rsp
    call set_exception
    add rsp, 128
    jmp .bas_fail
END_FUNC bytearray_ass_subscript

;; ============================================================================
;; bytearray_contains(rdi = self, rsi = needle Value) -> eax = 0/1
;; Fails: -1
;;
;; An int looks for that byte; a bytes-like looks for the subsequence -- the
;; same two meanings `in` has for bytes.
;; ============================================================================
BCT_SELF  equ 8
BCT_VAL   equ 16
BCT_SRC   equ 24
BCT_SLEN  equ 32
BCT_FRAME equ 32            ; + 2 pushes = 48

DEF_FUNC bytearray_contains, BCT_FRAME
    push rbx
    push r12
    mov [rbp - BCT_SELF], rdi
    mov [rbp - BCT_VAL], rsi

    ; An int looks for the byte -- and "an int" is int_is_integer's answer,
    ; not a tag test: under INT_STRESS=1 every int is a heap object, and a
    ; pointer test sent them all down the bytes-like path.
    mov rdi, rsi
    call int_is_integer
    test eax, eax
    jz .bct_object
    ; A width obj_as_index would refuse as an index is simply out of range
    ; for a byte, and CPython says so rather than naming a C type.
    mov rdi, [rbp - BCT_VAL]
    V_TEST_PTR rdi, rdx
    ja .bct_narrow
    extern int_fits_i64
    call int_fits_i64
    test eax, eax
    jz .bct_range
.bct_narrow:
    mov rdi, [rbp - BCT_VAL]
    call obj_as_index
    ERR_M1 .bct_fail
    mov rdi, rax
    test rdi, rdi
    jl .bct_range
    cmp rdi, 255
    jg .bct_range
    mov rbx, rdi
    mov rdi, [rbp - BCT_SELF]
    OBJ_LOCK rdi
    mov r12, [rdi + PyByteArrayObject.ob_size]
    call bytearray_data
    xor ecx, ecx
.bct_byte_loop:
    cmp rcx, r12
    jge .bct_unlock_no
    movzx edx, byte [rax + rcx]
    cmp rdx, rbx
    je .bct_unlock_yes
    inc rcx
    jmp .bct_byte_loop
.bct_unlock_yes:
    mov rdi, [rbp - BCT_SELF]
    OBJ_UNLOCK rdi
    jmp .bct_yes
.bct_unlock_no:
    mov rdi, [rbp - BCT_SELF]
    OBJ_UNLOCK rdi
    jmp .bct_no

.bct_object:
    mov rdi, [rbp - BCT_VAL]
    extern PyObject_CheckBuffer
    call PyObject_CheckBuffer
    test eax, eax
    jz .bct_arg_type
    lea rdi, [rbp - BCT_VAL]
    mov esi, 1
    lea rdx, [rel bytearray_range_msg]
    lea rcx, [rel bytearray_enc_msg]
    lea r8, [rel bytearray_arity_msg]
    lea r9, [rel bytearray_conv_msg]
    call byteslike_source
    ERR_PENDING .bct_fail
    mov [rbp - BCT_SRC], rax
    mov [rbp - BCT_SLEN], rdx

    mov rdi, [rbp - BCT_SELF]
    OBJ_LOCK rdi
    mov r12, [rdi + PyByteArrayObject.ob_size]
    call bytearray_data
    mov rbx, rax
    mov r8, [rbp - BCT_SLEN]
    test r8, r8
    jz .bct_unlock_yes_free
    cmp r8, r12
    ja .bct_unlock_no_free
    xor ecx, ecx
.bct_scan:
    mov rax, r12
    sub rax, rcx
    cmp rax, r8
    jl .bct_unlock_no_free
    lea rdi, [rbx + rcx]
    mov rsi, [rbp - BCT_SRC]
    mov rdx, r8
    push rcx
    push r8
    call ap_memcmp
    pop r8
    pop rcx
    test eax, eax
    jz .bct_unlock_yes_free
    inc rcx
    jmp .bct_scan

.bct_unlock_yes_free:
    mov rdi, [rbp - BCT_SELF]
    OBJ_UNLOCK rdi
.bct_yes_free:
    mov rdi, [rbp - BCT_SRC]
    test rdi, rdi
    jz .bct_yes
    call ap_free
.bct_yes:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.bct_unlock_no_free:
    mov rdi, [rbp - BCT_SELF]
    OBJ_UNLOCK rdi
.bct_no_free:
    mov rdi, [rbp - BCT_SRC]
    test rdi, rdi
    jz .bct_no
    call ap_free
.bct_no:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.bct_range:
    FAIL exc_ValueError_type, "byte must be in range(0, 256)", .bct_fail
.bct_arg_type:
    mov rsi, [rbp - BCT_VAL]
    CSTRING rdi, `a bytes-like object is required, not '\x01'`
    call set_type_error_with_name
.bct_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC bytearray_contains

;; ============================================================================
;; The mutators.  Each takes (rdi = args Value[], rsi = nargs) with args[0] as
;; self, which is the method calling convention everywhere here.
;;
;; They share one shape: work out the new length, resize, then move bytes.
;; bytearray_resize never shrinks the allocation, so removing and re-adding
;; does not thrash.
;; ============================================================================
BAM_SELF  equ 8
BAM_ARG   equ 16
BAM_SRC   equ 24
BAM_SLEN  equ 32
BAM_OLD   equ 40
BAM_IDX   equ 48
BAM_FRAME equ 48            ; + 0 pushes = 48

;; bytearray_method_append(rdi=args, rsi=nargs) -> rax = None
;; Fails: 0
DEF_FUNC bytearray_method_append, BAM_FRAME
    cmp rsi, 2
    jne .bap_argerr
    mov rax, [rdi]
    mov [rbp - BAM_SELF], rax
    mov rdi, [rdi + ARG1]
    call bytearray_index_arg
    ERR_M1 .bap_oom
    mov [rbp - BAM_ARG], rax
    mov rdi, [rbp - BAM_SELF]
    OBJ_LOCK rdi
    mov rsi, [rdi + PyByteArrayObject.ob_size]
    mov [rbp - BAM_OLD], rsi
    inc rsi
    call bytearray_resize
    test eax, eax
    jz .bap_unlock_oom
    mov rdi, [rbp - BAM_SELF]
    call bytearray_data
    mov rcx, [rbp - BAM_OLD]
    mov rdx, [rbp - BAM_ARG]
    mov [rax + rcx], dl
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
    LOAD_NONE rax
    leave
    ret
.bap_unlock_oom:
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
.bap_oom:
    ; bytearray_resize's 0 now means "a live memoryview blocks this", with a
    ; BufferError already recorded -- raising a MemoryError over it would
    ; bury the real one.  Propagate the pending exception instead.
    xor eax, eax
    xor edx, edx
    leave
    ret
.bap_argerr:
    FAIL exc_TypeError_type, "append() takes exactly one argument", .bap_oom
END_FUNC bytearray_method_append

;; bytearray.extend(iterable) -- and the body sq_inplace_concat shares.
;;
;; bytearray_extend_from(rdi = self, rsi = a Value) -> eax = 1 on success
;; Fails: 0
DEF_FUNC_LOCAL bytearray_extend_from, BAM_FRAME
    mov [rbp - BAM_SELF], rdi
    mov [rbp - BAM_ARG], rsi
    ; byteslike_source with rsi = -1 accepts bytes-like buffers and iterables
    ; of ints only (rejecting SmallInt, heap int, bool, int subclasses, and
    ; __index__-only objects).
    lea rdi, [rbp - BAM_ARG]
    mov rsi, -1
    lea rdx, [rel bytearray_range_msg]
    lea rcx, [rel bytearray_enc_msg]
    lea r8, [rel bytearray_arity_msg]
    lea r9, [rel bytearray_extend_conv_msg]
    call byteslike_source
    ERR_PENDING .bef_fail_out
    mov [rbp - BAM_SRC], rax
    mov [rbp - BAM_SLEN], rdx

    mov rdi, [rbp - BAM_SELF]
    OBJ_LOCK rdi
    mov rsi, [rdi + PyByteArrayObject.ob_size]
    mov [rbp - BAM_OLD], rsi
    add rsi, rdx
    call bytearray_resize
    test eax, eax
    jz .bef_unlock_fail

    mov rcx, [rbp - BAM_SLEN]
    test rcx, rcx
    jz .bef_unlock_done
    mov rdi, [rbp - BAM_SELF]
    call bytearray_data
    mov rdi, rax
    add rdi, [rbp - BAM_OLD]
    mov rsi, [rbp - BAM_SRC]
    mov rdx, [rbp - BAM_SLEN]
    call ap_memcpy
.bef_unlock_done:
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
.bef_done:
    mov rdi, [rbp - BAM_SRC]
    test rdi, rdi
    jz .bef_ok
    call ap_free
.bef_ok:
    mov eax, 1
    leave
    ret
.bef_unlock_fail:
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
.bef_fail:
    mov rdi, [rbp - BAM_SRC]
    test rdi, rdi
    jz .bef_fail_out
    call ap_free
.bef_fail_out:
    RET_NULL
    leave
    ret
END_FUNC bytearray_extend_from

;; bytearray_method_extend(rdi=args, rsi=nargs) -> rax = None
;; Fails: 0
DEF_FUNC bytearray_method_extend, BAM_FRAME
    cmp rsi, 2
    jne .bex_argerr
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call bytearray_extend_from
    ERR_NULL .bex_oom
    LOAD_NONE rax
    leave
    ret
.bex_oom:
    ; bytearray_resize's 0 now means "a live memoryview blocks this", with a
    ; BufferError already recorded -- raising a MemoryError over it would
    ; bury the real one.  Propagate the pending exception instead.
    xor eax, eax
    xor edx, edx
    leave
    ret
.bex_argerr:
    FAIL exc_TypeError_type, "extend() takes exactly one argument", .bex_oom
END_FUNC bytearray_method_extend

;; bytearray_method_insert(rdi=args, rsi=nargs) -> rax = None
;; Fails: 0
DEF_FUNC bytearray_method_insert, BAM_FRAME
    cmp rsi, 3
    jne .bin_argerr
    mov rax, [rdi]
    mov [rbp - BAM_SELF], rax
    mov [rbp - BAM_ARG], rdi
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .idx_fail
    mov [rbp - BAM_IDX], rax
    mov rdi, [rbp - BAM_ARG]
    mov rdi, [rdi + ARG2]
    call bytearray_index_arg
    ERR_M1 .idx_fail
    mov [rbp - BAM_ARG], rax

    ; Clamp, as list.insert does: any index past either end lands at that end.
    mov rdi, [rbp - BAM_SELF]
    OBJ_LOCK rdi
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov rcx, [rbp - BAM_IDX]
    test rcx, rcx
    jns .bin_positive
    add rcx, rdx
    jns .bin_positive
    xor ecx, ecx
.bin_positive:
    cmp rcx, rdx
    jle .bin_have_idx
    mov rcx, rdx
.bin_have_idx:
    mov [rbp - BAM_IDX], rcx
    mov [rbp - BAM_OLD], rdx
    lea rsi, [rdx + 1]
    call bytearray_resize
    test eax, eax
    jz .bin_unlock_oom

    mov rdi, [rbp - BAM_SELF]
    call bytearray_data
    mov rcx, [rbp - BAM_IDX]
    lea rdi, [rax + rcx + 1]
    lea rsi, [rax + rcx]
    mov rdx, [rbp - BAM_OLD]
    sub rdx, rcx
    call ap_memmove
    mov rdi, [rbp - BAM_SELF]
    call bytearray_data
    mov rcx, [rbp - BAM_IDX]
    mov rdx, [rbp - BAM_ARG]
    mov [rax + rcx], dl
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
    LOAD_NONE rax
    leave
    ret
.bin_unlock_oom:
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
.bin_oom:
    ; bytearray_resize's 0 now means "a live memoryview blocks this", with a
    ; BufferError already recorded -- raising a MemoryError over it would
    ; bury the real one.  Propagate the pending exception instead.
    xor eax, eax
    xor edx, edx
    leave
    ret
.bin_argerr:
    FAIL exc_TypeError_type, "insert() takes exactly 2 arguments", .idx_fail
.idx_fail:                      ; not an index: the exception is pending
    RET_NULL
    leave
    ret
END_FUNC bytearray_method_insert

;; bytearray.pop([i]) -> the byte removed
;; Fails: 0
DEF_FUNC bytearray_method_pop, BAM_FRAME
    cmp rsi, 1
    jl .bpo_argerr
    cmp rsi, 2
    jg .bpo_argerr
    mov rax, [rdi]
    mov [rbp - BAM_SELF], rax
    mov qword [rbp - BAM_IDX], -1
    cmp rsi, 2
    jne .bpo_lock
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .bpo_fail
    mov [rbp - BAM_IDX], rax
.bpo_lock:
    mov rax, [rbp - BAM_SELF]
    OBJ_LOCK rax
    cmp qword [rax + PyByteArrayObject.ob_exports], 0
    jg .bpo_unlock_exported
    mov rdx, [rax + PyByteArrayObject.ob_size]
    test rdx, rdx
    jz .bpo_unlock_empty
    mov rcx, [rbp - BAM_IDX]
    test rcx, rcx
    jns .bpo_have_idx
    add rcx, rdx
.bpo_have_idx:
    test rcx, rcx
    jl .bpo_unlock_range
    cmp rcx, rdx
    jge .bpo_unlock_range
    mov [rbp - BAM_IDX], rcx
    mov [rbp - BAM_OLD], rdx

    mov rdi, [rbp - BAM_SELF]
    call bytearray_data
    mov rcx, [rbp - BAM_IDX]
    movzx edx, byte [rax + rcx]
    mov [rbp - BAM_ARG], rdx
    lea rdi, [rax + rcx]
    lea rsi, [rdi + 1]
    mov rdx, [rbp - BAM_OLD]
    sub rdx, rcx
    dec rdx
    call ap_memmove
    mov rdi, [rbp - BAM_SELF]
    mov rsi, [rbp - BAM_OLD]
    dec rsi
    call bytearray_resize
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
    mov rax, [rbp - BAM_ARG]
    V_PACK_I64 rax, rcx
    leave
    ret
.bpo_unlock_exported:
    OBJ_UNLOCK rax
    FAIL exc_BufferError_type, "Existing exports of data: object cannot be re-sized", .bpo_fail
.bpo_unlock_empty:
    OBJ_UNLOCK rax
.bpo_empty:
    FAIL exc_IndexError_type, "pop from empty bytearray", .bpo_fail
.bpo_unlock_range:
    OBJ_UNLOCK rax
.bpo_range:
    FAIL exc_IndexError_type, "pop index out of range", .bpo_fail
.bpo_argerr:
    SET_EXC exc_TypeError_type, "pop() takes at most 1 argument"
.bpo_fail:
    RET_NULL
    leave
    ret
END_FUNC bytearray_method_pop

;; bytearray_method_remove(rdi=args, rsi=nargs) -> rax = None
DEF_FUNC bytearray_method_remove, BAM_FRAME
    cmp rsi, 2
    jne .brm_argerr
    mov rax, [rdi]
    mov [rbp - BAM_SELF], rax
    mov rdi, [rdi + ARG1]
    call bytearray_index_arg
    ERR_M1 .brm_fail
    mov [rbp - BAM_ARG], rax

    mov rdi, [rbp - BAM_SELF]
    OBJ_LOCK rdi
    cmp qword [rdi + PyByteArrayObject.ob_exports], 0
    jg .brm_unlock_exported
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov [rbp - BAM_OLD], rdx
    call bytearray_data
    mov rcx, [rbp - BAM_ARG]
    xor esi, esi
.brm_scan:
    cmp rsi, [rbp - BAM_OLD]
    jge .brm_unlock_missing
    movzx edx, byte [rax + rsi]
    cmp rdx, rcx
    je .brm_found
    inc rsi
    jmp .brm_scan
.brm_found:
    lea rdi, [rax + rsi]
    push rsi
    lea rsi, [rdi + 1]
    mov rdx, [rbp - BAM_OLD]
    pop rcx
    sub rdx, rcx
    dec rdx
    call ap_memmove
    mov rdi, [rbp - BAM_SELF]
    mov rsi, [rbp - BAM_OLD]
    dec rsi
    call bytearray_resize
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
    LOAD_NONE rax
    leave
    ret
.brm_unlock_exported:
    OBJ_UNLOCK rdi
    FAIL exc_BufferError_type, "Existing exports of data: object cannot be re-sized", .brm_fail
.brm_unlock_missing:
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
.brm_missing:
    FAIL exc_ValueError_type, "value not found in bytearray", .brm_fail
.brm_argerr:
    SET_EXC exc_TypeError_type, "remove() takes exactly one argument"
.brm_fail:
    RET_NULL
    leave
    ret
END_FUNC bytearray_method_remove

;; bytearray_method_clear(rdi=args, rsi=nargs) -> rax = None
DEF_FUNC bytearray_method_clear, BAM_FRAME
    mov rdi, [rdi]
    mov [rbp - BAM_SELF], rdi
    OBJ_LOCK rdi
    xor esi, esi
    call bytearray_resize
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
    test eax, eax
    jz .bcl_failed
    LOAD_NONE rax
    leave
    ret
.bcl_failed:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC bytearray_method_clear

;; bytearray_method_reverse(rdi=args, rsi=nargs) -> rax = None
DEF_FUNC bytearray_method_reverse, BAM_FRAME
    mov rdi, [rdi]
    mov [rbp - BAM_SELF], rdi
    OBJ_LOCK rdi
    mov rsi, [rdi + PyByteArrayObject.ob_size]
    call bytearray_data
    xor ecx, ecx
    mov rdx, rsi
    dec rdx
.brv_loop:
    cmp rcx, rdx
    jge .brv_done
    movzx esi, byte [rax + rcx]
    movzx edi, byte [rax + rdx]
    mov [rax + rcx], dil
    mov [rax + rdx], sil
    inc rcx
    dec rdx
    jmp .brv_loop
.brv_done:
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
    LOAD_NONE rax
    leave
    ret
END_FUNC bytearray_method_reverse

;; bytearray_method_copy(rdi=args, rsi=nargs) -> rax = PyByteArrayObject*
DEF_FUNC bytearray_method_copy, BAM_FRAME
    mov rdi, [rdi]
    mov [rbp - BAM_SELF], rdi
    OBJ_LOCK rdi
    mov rsi, [rdi + PyByteArrayObject.ob_size]
    mov [rbp - BAM_SLEN], rsi
    call bytearray_data
    mov rdi, rax
    mov rsi, [rbp - BAM_SLEN]
    call bytearray_new
    mov rdi, [rbp - BAM_SELF]
    OBJ_UNLOCK rdi
    leave
    ret
END_FUNC bytearray_method_copy

;; ============================================================================
;; The operators: +, *, += and *=.
;;
;; sq_concat and sq_repeat build a new bytearray; the inplace pair mutate and
;; hand back the same object, which is what makes `b += x` in a loop O(n).
;; ============================================================================
BAO_SELF  equ 8
BAO_ARG   equ 16
BAO_SRC   equ 24
BAO_SLEN  equ 32
BAO_OUT   equ 40
BAO_OWNED equ 48
BAO_VIEW  equ 144           ; Py_buffer (96 bytes) at [rbp-144..rbp-48]
BAO_LEN   equ 152           ; self's length, across the copies
BAO_FRAME equ 160           ; + 0 pushes = 160, 16-aligned

;; bytearray_concat(rdi = self, rsi = the other Value) -> a new bytearray
;; Fails: 0?
DEF_FUNC bytearray_concat, BAO_FRAME
    mov [rbp - BAO_SELF], rdi
    mov [rbp - BAO_ARG], rsi
    ; A bytes-like only.  byteslike_source is the CONSTRUCTOR's rule and takes
    ; any iterable of ints, so using it here made `bytearray(b"ab") + [1, 2]`
    ; succeed where CPython raises.  extend() keeps the looser rule.
    mov rdi, rsi
    call PyObject_CheckBuffer
    test eax, eax
    jz .bco_not_impl
    mov rdi, [rbp - BAO_ARG]
    lea rsi, [rbp - BAO_VIEW]
    xor edx, edx                ; PyBUF_SIMPLE
    extern PyObject_GetBuffer
    call PyObject_GetBuffer     ; err: cleared and converted to TypeError below
    test eax, eax
    jns .bco_buf_ok
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .bco_not_impl
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .bco_not_impl
.bco_buf_ok:
    mov rax, [rbp - BAO_VIEW + Py_buffer.buf]
    mov [rbp - BAO_SRC], rax
    mov rax, [rbp - BAO_VIEW + Py_buffer.len]
    mov [rbp - BAO_SLEN], rax
    mov qword [rbp - BAO_OWNED], 0

    mov rdi, [rbp - BAO_SELF]
    OBJ_LOCK rdi
    mov rsi, [rdi + PyByteArrayObject.ob_size]
    add rsi, [rbp - BAO_SLEN]
    xor edi, edi
    call bytearray_new
    test rax, rax
    jz .bco_unlock_fail
    mov [rbp - BAO_OUT], rax

    mov rdi, [rbp - BAO_SELF]
    mov r8, [rdi + PyByteArrayObject.ob_size]
    mov [rbp - BAO_LEN], r8
    call bytearray_data
    mov r8, [rbp - BAO_LEN]
    mov rsi, rax
    mov rax, [rbp - BAO_OUT]
    mov rdi, [rax + PyByteArrayObject.ob_bytes]
    mov rdx, r8
    call ap_memcpy
    mov r8, [rbp - BAO_LEN]
    mov rdi, [rbp - BAO_SELF]
    OBJ_UNLOCK rdi
    mov rax, [rbp - BAO_OUT]
    mov rdi, [rax + PyByteArrayObject.ob_bytes]
    add rdi, r8
    mov rsi, [rbp - BAO_SRC]
    mov rdx, [rbp - BAO_SLEN]
    call ap_memcpy
    lea rdi, [rbp - BAO_VIEW]
    extern PyBuffer_Release
    call PyBuffer_Release
.bco_done:
    mov rax, [rbp - BAO_OUT]
    leave
    ret
.bco_unlock_fail:
    mov rdi, [rbp - BAO_SELF]
    OBJ_UNLOCK rdi
    lea rdi, [rbp - BAO_VIEW]
    call PyBuffer_Release
    jmp .bco_fail
.bco_not_impl:
    ; CPython's bytearray_concat RAISES rather than declining, and names
    ; both types: "can't concat NoneType to bytearray".  Declining left the
    ; generic operand message, which says nothing about bytearray's rule.
    mov rsi, [rbp - BAO_ARG]
    CSTRING rdi, `can't concat \x01 to bytearray`
    call set_type_error_with_name
.bco_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC bytearray_concat

;; bytearray_repeat(rdi = self, rsi = the count Value) -> a new bytearray
;; Fails: 0?
DEF_FUNC bytearray_repeat, BAO_FRAME
    mov [rbp - BAO_SELF], rdi
    mov [rbp - BAO_ARG], rsi        ; the count Value, across binop_is_count
    ; sq_repeat is handed two VALUES, not a count -- op_binary_op packs both
    ; operands before the call, as bytes_repeat's own V_UNPACK shows.
    ;
    ; The count goes through the three checks bytes_repeat and list_repeat
    ; both make, none of which this one had.  It called obj_as_index straight
    ; away, so a non-int with an __index__ was accepted where CPython raises;
    ; int_to_i64 truncated a count past 2^63 rather than refusing it, which is
    ; how bytearray(b'x') * (2**70) answered bytearray(b''); and the product
    ; was neither checked for overflow nor capped, so bytearray(b'xy') *
    ; (2**40) went to the allocator and aborted the process.
    ; Not a count at all: DECLINE rather than raise, so the protocol carries
    ; on to the right operand's __rmul__, as the other four sequences do.
    mov rdi, rsi
    extern binop_is_count
    call binop_is_count
    test eax, eax
    jz .brp_fail
    mov rsi, [rbp - BAO_ARG]
    extern seq_repeat_count
    call seq_repeat_count           ; takes __index__, and refuses a count
    ERR_M1 .brp_fail
    mov rsi, rax                    ; too big to be an index

    mov rdi, [rbp - BAO_SELF]
    OBJ_LOCK rdi
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov [rbp - BAO_SLEN], rdx
    mov rax, rsi
    test rax, rax
    jns .brp_count_ok
    xor eax, eax
.brp_count_ok:
    mov [rbp - BAO_ARG], rax
    imul rax, rdx
    jo .brp_unlock_toobig
    mov rsi, rax
    xor edi, edi
    call bytearray_new
    test rax, rax
    jz .brp_unlock_fail
    mov [rbp - BAO_OUT], rax

    mov rdi, [rbp - BAO_SELF]
    call bytearray_data
    mov r9, rax
    mov rax, [rbp - BAO_OUT]
    mov r10, [rax + PyByteArrayObject.ob_bytes]
    xor ecx, ecx
.brp_loop:
    cmp rcx, [rbp - BAO_ARG]
    jge .brp_unlock_done
    mov rax, rcx
    imul rax, [rbp - BAO_SLEN]
    lea rdi, [r10 + rax]
    mov rsi, r9
    mov rdx, [rbp - BAO_SLEN]
    push rcx
    push r9
    push r10
    push r10
    call ap_memcpy
    pop r10
    pop r10
    pop r9
    pop rcx
    inc rcx
    jmp .brp_loop
.brp_unlock_done:
    mov rdi, [rbp - BAO_SELF]
    OBJ_UNLOCK rdi
.brp_done:
    mov rax, [rbp - BAO_OUT]
    leave
    ret
.brp_unlock_toobig:
    mov rdi, [rbp - BAO_SELF]
    OBJ_UNLOCK rdi
    jmp .brp_toobig
.brp_unlock_fail:
    mov rdi, [rbp - BAO_SELF]
    OBJ_UNLOCK rdi
.brp_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.brp_toobig:
    FAIL exc_MemoryError_type, "", .brp_fail
.brp_overflow:
    FAIL exc_OverflowError_type, "repeated bytes are too long", .brp_fail
END_FUNC bytearray_repeat

;; bytearray_inplace_concat(rdi = self, rsi = the other Value) -> self, with a new reference
;; Fails: 0?
DEF_FUNC bytearray_inplace_concat, BAO_FRAME
    mov [rbp - BAO_SELF], rdi
    ; As sq_concat: a bytes-like only.
    mov [rbp - BAO_ARG], rsi
    mov rdi, rsi
    call PyObject_CheckBuffer
    test eax, eax
    jz .bic2_not_impl
    mov rdi, [rbp - BAO_ARG]
    lea rsi, [rbp - BAO_VIEW]
    xor edx, edx                ; PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: cleared and converted to TypeError below
    test eax, eax
    jns .bic2_buf_ok
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .bic2_not_impl
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .bic2_not_impl
.bic2_buf_ok:
    mov r10, [rbp - BAO_VIEW + Py_buffer.len]
    lea rdi, [rbp - BAO_VIEW]
    push r10
    sub rsp, 8
    call PyBuffer_Release
    add rsp, 8
    pop r10
    ; Refused here rather than deeper down: bytearray_extend_from reports the
    ; block with a 0 return, and op_binary_op reads a slot's NULL as
    ; "declined" and reports "unsupported operand type(s)" -- burying the
    ; BufferError.  Only when there is actually something to append; `ba +=
    ; b""` changes no length and stays legal, as it does in CPython.
    test r10, r10
    jz .bic2_do_extend
    mov rdi, [rbp - BAO_SELF]
    BA_REFUSE_IF_EXPORTED rdi, .bic2_fail
.bic2_do_extend:
    mov rdi, [rbp - BAO_SELF]
    mov rsi, [rbp - BAO_ARG]
    call bytearray_extend_from
    ERR_NULL .bic2_fail
    mov rax, [rbp - BAO_SELF]
    INCREF rax
    leave
    ret
.bic2_not_impl:
    ; The same refusal sq_concat gives, and for the same reason: declining
    ; leaves the generic operand message, which says nothing about
    ; bytearray's rule.
    mov rsi, [rbp - BAO_ARG]
    CSTRING rdi, `can't concat \x01 to bytearray`
    call set_type_error_with_name
.bic2_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC bytearray_inplace_concat

;; bytearray_inplace_repeat(rdi = self, rsi = the count Value) -> self, with a new reference
;; Fails: 0?
DEF_FUNC bytearray_inplace_repeat, BAO_FRAME
    mov [rbp - BAO_SELF], rdi
    ; The same funnel sq_repeat uses.  obj_as_index took anything with an
    ; __index__ but truncated a count past 2^63, so `b *= 2**64` emptied the
    ; bytearray, and it named the argument rather than saying what a count
    ; has to be.  A decline, so `b *= R()` still reaches R.__rmul__.
    mov [rbp - BAO_ARG], rsi
    mov rdi, rsi
    call binop_is_count
    test eax, eax
    jz .bir_fail
    mov rsi, [rbp - BAO_ARG]
    call seq_repeat_count
    ERR_M1 .bir_fail
    mov rsi, rax
    mov [rbp - BAO_ARG], rsi
    mov rdi, [rbp - BAO_SELF]
    OBJ_LOCK rdi
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov [rbp - BAO_SLEN], rdx
    test rsi, rsi
    jg .bir_grow
    mov rdi, [rbp - BAO_SELF]
    xor esi, esi
    call bytearray_resize
    test eax, eax
    jz .bir_unlock_fail
    jmp .bir_unlock_done
.bir_grow:
    mov rax, rsi
    imul rax, rdx
    jo .bir_unlock_toobig
    mov rdi, [rbp - BAO_SELF]
    mov rsi, rax
    call bytearray_resize
    test eax, eax
    jz .bir_unlock_fail
    mov rdi, [rbp - BAO_SELF]
    call bytearray_data
    mov r10, rax
    mov ecx, 1
.bir_loop:
    cmp rcx, [rbp - BAO_ARG]
    jge .bir_unlock_done
    mov rax, rcx
    imul rax, [rbp - BAO_SLEN]
    lea rdi, [r10 + rax]
    mov rsi, r10
    mov rdx, [rbp - BAO_SLEN]
    push rcx
    push r10
    call ap_memcpy
    pop r10
    pop rcx
    inc rcx
    jmp .bir_loop
.bir_unlock_done:
    mov rdi, [rbp - BAO_SELF]
    OBJ_UNLOCK rdi
.bir_done:
    mov rax, [rbp - BAO_SELF]
    INCREF rax
    leave
    ret
.bir_unlock_toobig:
    mov rdi, [rbp - BAO_SELF]
    OBJ_UNLOCK rdi
    jmp .bir_toobig
.bir_unlock_fail:
    mov rdi, [rbp - BAO_SELF]
    OBJ_UNLOCK rdi
.bir_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.bir_toobig:
    FAIL exc_MemoryError_type, "", .bir_fail
END_FUNC bytearray_inplace_repeat




;; ============================================================================
;; bytearray_dealloc(rdi=self) -> void
;; ============================================================================
;; The buffer is a separate allocation now, so freeing the object is not
;; enough.  ob_bytes is NULL for an object whose constructor failed part way.
DEF_FUNC_LOCAL bytearray_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyByteArrayObject.ob_bytes]
    test rdi, rdi
    jz .bad_no_buf
    call ap_free
    mov qword [rbx + PyByteArrayObject.ob_bytes], 0
.bad_no_buf:
    mov rdi, rbx
    pop rbx
    leave
    jmp ap_free
END_FUNC bytearray_dealloc

;; ============================================================================
;; bytearray_len(obj) -> int64
;; ============================================================================
DEF_FUNC_BARE_LOCAL bytearray_len
    OBJ_LOCK rdi
    mov rax, [rdi + PyByteArrayObject.ob_size]
    OBJ_UNLOCK rdi
    ret
END_FUNC bytearray_len

;; ============================================================================
;; bytearray_tp_iter(rdi=self) -> rax = PyBytesIterObject*
;; A bytearray was not iterable at all, so `for b in ba` and every stdlib
;; census that does type(iter(bytearray())) stopped here.  Same shape as the
;; bytes iterator; the index is checked against the current length each time,
;; so a bytearray that shrinks under the iterator just ends early.
;; ============================================================================
DEF_FUNC bytearray_tp_iter, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov edi, PyBytesIterObject_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel bytearray_iter_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rax + PyBytesIterObject.it_seq], rbx
    mov qword [rax + PyBytesIterObject.it_index], 0
    INCREF rbx
    pop rbx
    leave
    ret
END_FUNC bytearray_tp_iter

;; bytearray_iter_next(rdi=iter) -> rax = Value (byte int) or 0
DEF_FUNC_BARE_LOCAL bytearray_iter_next
    mov r11, [rdi + PyBytesIterObject.it_seq]
    test r11, r11
    jz .exhausted
    OBJ_LOCK r11
    mov rcx, [rdi + PyBytesIterObject.it_index]
    cmp rcx, [r11 + PyByteArrayObject.ob_size]
    jge .unlock_exhausted_mark
    mov rax, [r11 + PyByteArrayObject.ob_bytes]
    movzx eax, byte [rax + rcx]
    add rax, [rel v_int_bias]
    inc qword [rdi + PyBytesIterObject.it_index]
    OBJ_UNLOCK r11
    ret
.unlock_exhausted_mark:
    OBJ_UNLOCK r11
.exhausted_mark:
    xor eax, eax
    xchg [rdi + PyBytesIterObject.it_seq], rax
    test rax, rax
    jz .exhausted
    push rdi
    mov rdi, rax
    call obj_decref
    pop rdi
.exhausted:
    xor eax, eax
    ret
END_FUNC bytearray_iter_next

;; bytearray_iter_self(rdi=iter) -> rax = iter (INCREF'd)
DEF_FUNC_LOCAL bytearray_iter_self
    INCREF rdi
    mov rax, rdi
    leave
    ret
END_FUNC bytearray_iter_self

;; bytearray_iter_dealloc(rdi=iter) -> void
DEF_FUNC_LOCAL bytearray_iter_dealloc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyBytesIterObject.it_seq]
    test rdi, rdi
    jz .free
    call obj_decref
.free:
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC bytearray_iter_dealloc

;; ============================================================================
;; Type object
;; ============================================================================
section .rodata

align 8
ba_name_str:  db "bytearray", 0

section .data
align 8
align 8
bytearray_mapping_methods:
    dq bytearray_len            ; mp_length       +0
    dq bytearray_subscript      ; mp_subscript    +8
    dq bytearray_ass_subscript  ; mp_ass_subscript +16

align 8
bytearray_seq_methods:
    dq bytearray_len       ; +0: sq_length
    dq bytearray_concat    ; +8: sq_concat
    dq bytearray_repeat    ; +16: sq_repeat
    ; sq_item is what reversed() looks for: it walks a sequence backwards
    ; through sq_length and sq_item, and declines outright when either is 0.
    ; mp_subscript covers indexing itself, but not that.
    dq bytearray_getitem   ; +24: sq_item
    dq 0                   ; +32: sq_ass_item (mp_ass_subscript covers it)
    dq bytearray_contains  ; +40: sq_contains
    dq bytearray_inplace_concat ; +48
    dq bytearray_inplace_repeat ; +56

align 8
; bytearray's only numeric slot: `%`.  Everything else it does through
; tp_as_sequence.
bytearray_number_methods:
    dq 0                        ; nb_add          +0
    dq 0                        ; nb_subtract     +8
    dq 0                        ; nb_multiply     +16
    dq bytearray_mod            ; nb_remainder    +24
    times 32 dq 0               ; through nb_imatmul

align 8
global bytearray_type
bytearray_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                    ; ob_type
    dq ba_name_str                  ; tp_name
    dq PyByteArrayObject_size       ; tp_basicsize (the data is out of line)
    dq bytearray_dealloc            ; tp_dealloc
    dq bytearray_repr               ; tp_repr
    dq bytearray_repr               ; tp_str
    ; Mutable, therefore unhashable.  A 0 here is not the same thing: obj_hash
    ; falls through to the object's ADDRESS, so `{bytearray(b"ab"): 1}` was
    ; accepted and the key could never be found again.
    dq hash_not_implemented         ; tp_hash
    dq 0                            ; tp_call (set by add_builtin_type)
    dq 0                            ; tp_getattr
    dq 0                            ; tp_setattr
    dq bytes_compare                ; tp_richcompare (shared with bytes)
    dq bytearray_tp_iter            ; tp_iter
    dq 0                            ; tp_iternext
    dq 0                            ; tp_init
    dq 0                            ; tp_new
    dq bytearray_number_methods     ; tp_as_number (just nb_remainder)
    dq bytearray_seq_methods        ; tp_as_sequence
    dq bytearray_mapping_methods    ; tp_as_mapping
    dq 0                            ; tp_base
    dq 0                            ; tp_dict
    dq 0                            ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_BYTEARRAY_SUBCLASS           ; tp_flags (allow subclassing)
    dq 0                            ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    extern bytearray_as_buffer
    dq bytearray_as_buffer      ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
; test for it.
align 8
global bytearray_empty_data
bytearray_empty_data: db 0

align 8
section .rodata
ba_iter_name_str: db "bytearray_iterator", 0

align 8
mv_iter_name_str: db "memory_iterator", 0

section .data
align 8
global memoryview_iter_type
memoryview_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                    ; ob_type
    dq mv_iter_name_str             ; tp_name
    dq PyBytesIterObject_size       ; tp_basicsize
    dq bytearray_iter_dealloc       ; tp_dealloc (the same shape)
    dq 0                            ; tp_repr
    dq 0                            ; tp_str
    dq 0                            ; tp_hash
    dq 0                            ; tp_call
    dq 0                            ; tp_getattr
    dq 0                            ; tp_setattr
    dq 0                            ; tp_richcompare
    dq bytearray_iter_self          ; tp_iter
    dq memoryview_iter_next         ; tp_iternext
    dq 0                            ; tp_init
    dq 0                            ; tp_new
    dq 0                            ; tp_as_number
    dq 0                            ; tp_as_sequence
    dq 0                            ; tp_as_mapping
    dq 0                            ; tp_base
    dq 0                            ; tp_dict
    dq 0                            ; tp_mro
    dq 0                            ; tp_flags
    dq 0                            ; tp_bases
    dq 0                            ; tp_traverse
    dq 0                            ; tp_clear
    dq 0                            ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global bytearray_iter_type
bytearray_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                    ; ob_type
    dq ba_iter_name_str             ; tp_name
    dq PyBytesIterObject_size       ; tp_basicsize
    dq bytearray_iter_dealloc       ; tp_dealloc
    dq 0                            ; tp_repr
    dq 0                            ; tp_str
    dq 0                            ; tp_hash
    dq 0                            ; tp_call
    dq 0                            ; tp_getattr
    dq 0                            ; tp_setattr
    dq 0                            ; tp_richcompare
    dq bytearray_iter_self          ; tp_iter
    dq bytearray_iter_next          ; tp_iternext
    dq 0                            ; tp_init
    dq 0                            ; tp_new
    dq 0                            ; tp_as_number
    dq 0                            ; tp_as_sequence
    dq 0                            ; tp_as_mapping
    dq 0                            ; tp_base
    dq 0                            ; tp_dict
    dq 0                            ; tp_mro
    dq 0                            ; tp_flags
    dq 0                            ; tp_bases
    dq 0                            ; tp_traverse
    dq 0                            ; tp_clear
    dq 0                            ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
; The extended-slice assignment's two-part message, and the constructor's.
; The \x01 is raise_type_error_with_name's placeholder for the argument's type.
bas_msg_size: db "attempt to assign bytes of size ", 0
bas_msg_to:   db " to extended slice of size ", 0
bytearray_enc_msg: db `bytearray() argument 'encoding' must be str, not \x01`, 0
bytearray_arity_msg: db "bytearray() takes at most 3 arguments (", 0
bytearray_conv_msg: db `cannot convert '\x01' object to bytearray`, 0
global bytearray_extend_conv_msg
bytearray_extend_conv_msg: db `can't extend bytearray with \x01`, 0
bytearray_slice_conv_msg: db "can assign only bytes, buffers, or iterables of ints in range(0, 256)", 0
