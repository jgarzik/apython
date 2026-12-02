; pyo/memoryview.asm - the memoryview type
;
; A memoryview owns no backing storage: it borrows a buffer from a bytes or
; bytearray exporter and tracks export counts so release() can let the owner
; resize again.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
extern ap_strcmp
extern bool_false
extern bool_true
extern bytearray_export_acquired
extern bytearray_export_released
extern bytearray_type
extern bytes_compare
extern bytes_from_data
extern bytes_like_ptr_len
extern bytes_method_hex
extern bytes_type
extern exc_BufferError_type
extern exc_NotImplementedError_type
extern exc_ValueError_type
extern hash_not_implemented
extern int_is_integer
extern io_buffer_acquired
extern io_buffer_released
extern list_append
extern list_new
extern memoryview_iter_type
extern mv_format_H
extern mv_format_I
extern mv_format_L
extern mv_format_Q
extern none_singleton
extern obj_as_index
extern obj_dealloc
extern str_from_cstr_heap
extern str_type
extern tuple_new
;; ============================================================================
;; MV_LIVE_OR reg, label -- go to label when the view in reg has been released
;;
;; Every operation on a released view is refused, which is the whole point of
;; release(): it lets the buffer's owner resize again, so anything still
;; pointing into the previous buffer has to be refused rather than read.  One
;; compare and one branch, preserving every register -- and asked again after
;; anything that ran Python, because an __index__ or a __float__ can release
;; the very view it was called for.  The label is the function's own stub:
;; memoryview_set_released, then its error exit.
;; ============================================================================
%macro MV_LIVE_OR 2             ; %1 = register holding the view, %2 = label
    cmp qword [%1 + PyMemoryViewObject.mv_buf], MV_RELEASED
    je %2
%endmacro

section .text

extern ap_malloc
extern ap_free
extern ap_memcpy
extern type_type
extern obj_incref
extern obj_decref
extern set_exception
extern exc_TypeError_type
extern int_type
extern bool_type
extern exc_IndexError_type
extern int_to_i64
extern slice_type
extern slice_indices

section .text

;; ============================================================================
;; memoryview_type_call(type, args, nargs) -> PyMemoryViewObject*
;; Constructor: memoryview(bytes_obj)
;; ============================================================================
global memoryview_type_call
MV_ARG   equ 8              ; args[0] as it arrived, for the refusal
MV_BUF   equ 16             ; what a tp_as_buffer slot answered, held across
MV_LEN   equ 24             ;   the allocation and the acquire
MV_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
;; memoryview_type_call(type, args, nargs) -> (rax, edx) = a view, TAG_PTR
;; Fails: 0
DEF_FUNC memoryview_type_call, MV_FRAME
    ; rdi=type, rsi=args, rdx=nargs
    cmp rdx, 1
    jne .mv_nargs_error
    mov rdi, [rsi]                     ; arg0 payload
    mov [rbp - MV_ARG], rdi
    ; Must be a bytes-like object (reject all non-pointer tags)
    V_TEST_PTR_M [rsi], r11      ; args[0] a pointer?
    ja .mv_error
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    jne .mv_check_bytearray

.mv_from_bytes:
    ; rdi = the source, bytes or bytearray
    push rdi
    mov edi, PyMemoryViewObject_size
    call ap_malloc
    pop rdi                            ; source

    ; Init header
    INIT_OBJ_RC rax
    lea rcx, [rel memoryview_type]
    mov [rax + PyMemoryViewObject.ob_type], rcx
    mov qword [rax + PyMemoryViewObject.mv_exports], 0
    mov qword [rax + PyMemoryViewObject.mv_hash], -1
    mov [rax + PyMemoryViewObject.mv_source], rdi
    push rax                           ; save result
    push rdi                           ; save for INCREF
    INCREF rdi
    ; A bytearray source counts this view, so a later resize can refuse.  The
    ; BytesIO sites below already do the equivalent through io_buffer_*; this
    ; arm called neither, which is the hole.
    call bytearray_export_acquired
    pop rdi
    pop rax

    ; A bytes keeps its data inline and a bytearray does not, so the two
    ; cannot share one read -- which is what this did while the layouts
    ; happened to match.
    push rax
    push rdi
    call bytes_like_ptr_len            ; rax = data, r10 = length
    mov rcx, rax
    pop rdi
    pop rax
    mov [rax + PyMemoryViewObject.mv_buf], rcx
    mov [rax + PyMemoryViewObject.mv_len], r10

    ; A view starts out over single bytes, and is read-only exactly when its
    ; source is bytes (or a bytes subclass).
    mov qword [rax + PyMemoryViewObject.mv_itemsize], 1
    mov qword [rax + PyMemoryViewObject.mv_stride], 1
    lea rcx, [rel mv_format_B]
    mov [rax + PyMemoryViewObject.mv_format], rcx
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    je .mv_fb_ro
    lea rdx, [rel bytearray_type]
    cmp rcx, rdx
    je .mv_fb_rw
    push rax
    push rdi
    mov rdi, rcx
    lea rsi, [rel bytes_type]
    extern type_is_subtype
    call type_is_subtype
    mov ecx, eax
    pop rdi
    pop rax
    mov [rax + PyMemoryViewObject.mv_readonly], rcx
    jmp .mv_fb_ret
.mv_fb_ro:
    mov qword [rax + PyMemoryViewObject.mv_readonly], 1
    jmp .mv_fb_ret
.mv_fb_rw:
    mov qword [rax + PyMemoryViewObject.mv_readonly], 0
.mv_fb_ret:
    mov edx, TAG_PTR
    leave
    ret

.mv_check_bytearray:
    lea rcx, [rel bytearray_type]
    cmp rax, rcx
    je .mv_from_bytes
    lea rcx, [rel memoryview_type]
    cmp rax, rcx
    je .mv_from_view
    ; Subclasses of bytes or bytearray share the same layout.
    mov rdi, rax
    lea rsi, [rel bytes_type]
    call type_is_subtype
    test eax, eax
    jnz .mv_sub_bytes
    mov rdi, [rbp - MV_ARG]
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel bytearray_type]
    call type_is_subtype
    test eax, eax
    jnz .mv_sub_bytes
    jmp .mv_error
.mv_sub_bytes:
    mov rdi, [rbp - MV_ARG]
    jmp .mv_from_bytes

.mv_from_view:
    ; memoryview(memoryview) shares the same window, as CPython's does -- but
    ; there is no window to share once the original has been released.
    MV_LIVE_OR rdi, .mv_released
    push rdi
    mov edi, PyMemoryViewObject_size
    call ap_malloc
    pop rdi
    INIT_OBJ_RC rax
    lea rcx, [rel memoryview_type]
    mov [rax + PyMemoryViewObject.ob_type], rcx
    mov qword [rax + PyMemoryViewObject.mv_exports], 0
    mov qword [rax + PyMemoryViewObject.mv_hash], -1
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .mv_view_released_free
    mov rcx, [rdi + PyMemoryViewObject.mv_source]
    mov [rax + PyMemoryViewObject.mv_source], rcx
    test rcx, rcx
    jz .mv_view_no_src
    INCREF rcx
    push rax
    push rdi
    mov rdi, rcx
    call mv_source_acquired     ; a second view is a second export, on every
    pop rdi                     ; counter the dealloc will decrement
    pop rax
.mv_view_no_src:
    mov rcx, [rdi + PyMemoryViewObject.mv_buf]
    mov [rax + PyMemoryViewObject.mv_buf], rcx
    mov rcx, [rdi + PyMemoryViewObject.mv_len]
    mov [rax + PyMemoryViewObject.mv_len], rcx
    mov rcx, [rdi + PyMemoryViewObject.mv_itemsize]
    mov [rax + PyMemoryViewObject.mv_itemsize], rcx
    mov rcx, [rdi + PyMemoryViewObject.mv_format]
    mov [rax + PyMemoryViewObject.mv_format], rcx
    mov rcx, [rdi + PyMemoryViewObject.mv_readonly]
    mov [rax + PyMemoryViewObject.mv_readonly], rcx
    mov rcx, [rdi + PyMemoryViewObject.mv_stride]
    mov [rax + PyMemoryViewObject.mv_stride], rcx
    OBJ_UNLOCK rdi
    mov edx, TAG_PTR
    leave
    ret
.mv_view_released_free:
    OBJ_UNLOCK rdi
    mov rdi, rax
    call ap_free
    jmp .mv_released

.mv_nargs_error:
    mov rsi, rdx
    CSTRING rdx, " given)"
    CSTRING rdi, "memoryview() takes at most 1 argument ("
    extern set_type_error_counted
    call set_type_error_counted
    jmp .mv_fail

.mv_error:
    ; Before refusing, ask the TYPE.  bytes, bytearray and memoryview each have
    ; an arm above because each needs its own export accounting and its own
    ; readonly answer; anything else that can hand over a run of bytes says so
    ; through tp_as_buffer, and array is the first.
    mov rdi, [rbp - MV_ARG]
    V_TEST_PTR rdi, rax
    ja .mv_really_error
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_buffer]
    test rax, rax
    jnz .mv_from_slot

.mv_really_error:
    ; PEP 688: a class written in Python exports through __buffer__.
    mov rdi, [rbp - MV_ARG]
    call memoryview_from_dunder_buffer
    test rax, rax
    jnz .mv_dunder_done
    test ecx, ecx
    jnz .mv_dunder_done         ; it raised: 0, with the exception pending
    mov rsi, [rbp - MV_ARG]
    CSTRING rdi, `memoryview: a bytes-like object is required, not '\x01'`
    extern set_type_error_with_name
    call set_type_error_with_name
    jmp .mv_fail
.mv_from_slot:
    ; The generic exporter road: a read-only view of one-byte items over
    ; whatever the slot points at.  Read-only because a buffer reached this way
    ; has told us where its bytes are and nothing about whether they may move
    ; -- array's can, when it grows -- so writing through the view is refused
    ; rather than silently aimed at a stale pointer.
    ;
    ; The buffer is fetched BEFORE the view is allocated, because the slot may
    ; decline: its ecx says whether it answered at all, and building a view
    ; around whatever was left in rax is how a declining exporter would have
    ; become a wild pointer.
    mov [rbp - MV_ARG], rdi
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_buffer]
    mov esi, BUF_GET
    call rcx                        ; rax = data, rdx = length, ecx = answered
    test ecx, ecx
    jz .mv_really_error
    mov [rbp - MV_BUF], rax
    mov [rbp - MV_LEN], rdx

    mov edi, PyMemoryViewObject_size
    call ap_malloc
    mov rdi, [rbp - MV_ARG]
    INIT_OBJ_RC rax
    lea rcx, [rel memoryview_type]
    mov [rax + PyMemoryViewObject.ob_type], rcx
    mov qword [rax + PyMemoryViewObject.mv_exports], 0
    mov qword [rax + PyMemoryViewObject.mv_hash], -1
    mov [rax + PyMemoryViewObject.mv_source], rdi
    push rax
    push rdi
    INCREF rdi                      ; the view holds its source
    pop rdi
    pop rax

    ; And the exporter counts it, so that a resize while this view is alive is
    ; refused rather than leaving the pointer below dangling.
    push rax
    push rax
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_buffer]
    mov esi, BUF_ACQUIRE
    call rcx
    ; Re-read (buf, len) now that the export count pins the exporter's buffer.
    mov rdi, [rbp - MV_ARG]
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_buffer]
    mov esi, BUF_GET
    call rcx
    mov [rbp - MV_BUF], rax
    mov [rbp - MV_LEN], rdx
    pop rax
    pop rax

    mov r10, [rbp - MV_BUF]
    mov r11, [rbp - MV_LEN]
    mov [rax + PyMemoryViewObject.mv_buf], r10
    mov [rax + PyMemoryViewObject.mv_len], r11

    ; The defaults, and then the exporter's own answer if it has one.  An
    ; array's items are not bytes: without asking, memoryview(array("i", [1,
    ; 2, 3])) had itemsize 1, format "B", length 12 and tolist() of the
    ; twelve bytes.  An exporter that does not implement BUF_GETINFO answers
    ; 0 and keeps exactly what was assumed of every exporter before the mode
    ; existed.
    mov qword [rax + PyMemoryViewObject.mv_itemsize], 1
    mov qword [rax + PyMemoryViewObject.mv_stride], 1
    lea rcx, [rel mv_format_B]
    mov [rax + PyMemoryViewObject.mv_format], rcx
    mov qword [rax + PyMemoryViewObject.mv_readonly], 1

    push rax
    push rax                        ; an even count keeps rsp 16-aligned
    mov rdi, [rbp - MV_ARG]
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_buffer]
    mov esi, BUF_GETINFO
    call rcx                        ; rax = format cstr or 0, rdx = itemsize,
                                    ; ecx = 1 when writable
    mov r10, rax
    mov r11, rdx
    mov r8d, ecx
    pop rax
    pop rax
    test r10, r10
    jz .mv_slot_defaults
    mov [rax + PyMemoryViewObject.mv_format], r10
    mov [rax + PyMemoryViewObject.mv_itemsize], r11
    ; mv_stride stays 1: it is a multiplier in ITEMS, and 1 is what
    ; c_contiguous answers with -- not a byte stride.
    xor ecx, ecx
    test r8d, r8d
    jnz .mv_slot_writable
    mov ecx, 1
.mv_slot_writable:
    mov [rax + PyMemoryViewObject.mv_readonly], rcx
.mv_slot_defaults:
    mov edx, TAG_PTR
    leave
    ret
.mv_dunder_done:
    test rax, rax
    jz .mv_dunder_raised
    mov edx, TAG_PTR
    leave
    ret
.mv_released:
    call memoryview_set_released
.mv_dunder_raised:
.mv_fail:
    RET_NULL                    ; nothing has been built on any path here
    leave
    ret
END_FUNC memoryview_type_call

;; ============================================================================
;; memoryview_from_dunder_buffer(rdi = an object Value) -> rax = an owned
;;   memoryview; or rax = 0 with ecx = 0 when its class has no __buffer__,
;;   or rax = 0 with ecx = 1 when __buffer__ raised or answered something
;;   that is not a memoryview (the exception is then pending)
;;
;; PEP 688's Python-level buffer protocol, which memoryview() and bytes() ask
;; after every C-level exporter has declined.  Only a heaptype can define it.
;; The view __buffer__ answers is handed on as it is, rather than wrapped in a
;; second one: every field a wrapper would copy is already right.
;; ============================================================================
MDB_OBJ   equ 8
MDB_ARGS  equ 32                ; [object, flags] at [rbp-32 .. rbp-16]
MDB_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
global memoryview_from_dunder_buffer
DEF_FUNC memoryview_from_dunder_buffer, MDB_FRAME
    mov [rbp - MDB_OBJ], rdi
    V_TEST_PTR rdi, rax
    ja .mdb_none
    test rdi, rdi
    jz .mdb_none
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .mdb_none
    mov rdi, rax
    lea rsi, [rel mv_dunder_buffer]
    extern dunder_lookup
    call dunder_lookup
    test rax, rax
    jz .mdb_none
    push rax
    sub rsp, 8
    mov rcx, [rbp - MDB_OBJ]
    mov [rbp - MDB_ARGS], rcx
    mov rcx, V_INT(0x11C)       ; PyBUF_FULL_RO, what CPython's memoryview asks
    mov [rbp - MDB_ARGS + 8], rcx
    mov rdi, rax
    lea rsi, [rbp - MDB_ARGS]
    mov edx, 2
    extern obj_call_n
    call obj_call_n             ; err: checked via ERR_NULL .mdb_raised below
    mov r8, rax
    add rsp, 8
    pop rdi
    push r8
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_NULL .mdb_raised
    V_TEST_PTR rax, rcx
    ja .mdb_wrong
    lea rcx, [rel memoryview_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .mdb_wrong_ptr
    xor ecx, ecx
    leave
    ret
.mdb_wrong_ptr:
    mov rdi, rax
    call obj_decref
    jmp .mdb_wrong_msg
.mdb_wrong:
    DECREF_V rax, rcx
.mdb_wrong_msg:
    extern set_exception
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "__buffer__ returned non-memoryview object"
    call set_exception
.mdb_raised:
    xor eax, eax
    mov ecx, 1
    leave
    ret
.mdb_none:
    xor eax, eax
    xor ecx, ecx
    leave
    ret
END_FUNC memoryview_from_dunder_buffer


;; ============================================================================
;; mv_source_acquired(rdi = the object a derived view is now sharing)
;;   -> nothing
;;
;; The three counts an exporter may keep, taken together: bytearray's own,
;; BytesIO's own, and tp_as_buffer's BUF_ACQUIRE.
;;
;; memoryview_dealloc_proper releases all three unconditionally, so a
;; constructor that took only the first two left the slot's count one BELOW
;; what was outstanding -- and the exporter then allowed a resize under a live
;; view.  All three DERIVED constructors did: a slice, a cast, and a view of a
;; view.  `array.array` is the exporter that shows it, and lib/_io.py's
;; readinto does `b = b.cast("B")`, so it is the ordinary path and not a
;; corner.
;; ============================================================================
MSA_FRAME equ 8                 ; + 1 push: rsp is 16-aligned at every call
DEF_FUNC_LOCAL mv_source_acquired, MSA_FRAME
    push rbx
    mov rbx, rdi
    call bytearray_export_acquired
    mov rdi, rbx
    call io_buffer_acquired
    mov rcx, [rbx + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_buffer]
    test rcx, rcx
    jz .msa_no_slot
    mov rdi, rbx
    mov esi, BUF_ACQUIRE
    call rcx
.msa_no_slot:
    pop rbx
    leave
    ret
END_FUNC mv_source_acquired

;; writable_buffer_acquire(rdi = validated writable buffer) -> void
;; The call holding the buffer keeps its argument alive. The export prevents
;; a resize or release while that call is using the raw pointer.
DEF_FUNC_BARE writable_buffer_acquire
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel memoryview_type]
    cmp rax, rcx
    je .wba_mv
    lea rcx, [rel bytearray_type]
    cmp rax, rcx
    je bytearray_export_acquired
    mov rcx, [rax + PyTypeObject.tp_as_buffer]
    test rcx, rcx
    jz bytearray_export_acquired
    mov esi, BUF_ACQUIRE
    jmp rcx
.wba_mv:
    OBJ_LOCK rdi
    inc qword [rdi + PyMemoryViewObject.mv_exports]
    OBJ_UNLOCK rdi
.wba_done:
    ret
END_FUNC writable_buffer_acquire

;; writable_buffer_release(rdi = value passed to writable_buffer_acquire) -> void
DEF_FUNC_BARE writable_buffer_release
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel memoryview_type]
    cmp rax, rcx
    je .wbr_mv
    lea rcx, [rel bytearray_type]
    cmp rax, rcx
    je bytearray_export_released
    mov rcx, [rax + PyTypeObject.tp_as_buffer]
    test rcx, rcx
    jz bytearray_export_released
    mov esi, BUF_RELEASE
    jmp rcx
.wbr_mv:
    OBJ_LOCK rdi
    dec qword [rdi + PyMemoryViewObject.mv_exports]
    OBJ_UNLOCK rdi
.wbr_done:
    ret
END_FUNC writable_buffer_release

;; memoryview_dealloc_proper(rdi = PyMemoryViewObject*) -> void
DEF_FUNC memoryview_dealloc_proper, 8            ; 1 pushes, so rsp is 16-aligned
    push rdi                           ; save self
    mov rdi, [rdi + PyMemoryViewObject.mv_source]
    test rdi, rdi
    jz .mvd_no_source                  ; already released
    push rdi
    call bytearray_export_released
    call io_buffer_released
    ; A source reached through the slot counts its exports there.  Released
    ; before the decref below, because that may be the source's last reference.
    mov rdi, [rsp]
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_buffer]
    test rcx, rcx
    jz .mvd_no_slot
    mov esi, BUF_RELEASE
    call rcx
.mvd_no_slot:
    pop rdi
    call obj_decref
.mvd_no_source:
    pop rdi                            ; restore self
    call ap_free
    leave
    ret
END_FUNC memoryview_dealloc_proper

;; memoryview_set_released() -> rax = 0, always, with the ValueError pending
DEF_FUNC memoryview_set_released
    SET_EXC exc_ValueError_type, "operation forbidden on released memoryview object"
    xor eax, eax
    leave
    ret
END_FUNC memoryview_set_released

;; ============================================================================
;; memoryview_item_value(rdi = self, rsi = item index) -> rax = the item, as a
;;   complete Value
;;
;; Decodes one item according to the view's format code (unsigned/signed
;; integers, floats, bool, or single-byte char) and returns it as a complete
;; Value so callers do not assume every item is an integer.
;;
;; The signedness rule is the character's case, which is not a coincidence:
;; the struct module gives every signed code a lowercase letter and its
;; unsigned partner the uppercase one, and c/?/f/d are decided before it.
;; ============================================================================
MIV_SELF  equ 8
MIV_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC memoryview_item_value, MIV_FRAME
    mov r9, [rdi + PyMemoryViewObject.mv_itemsize]
    mov rcx, [rdi + PyMemoryViewObject.mv_format]
    movzx ecx, byte [rcx]
    MV_ITEM_ADDR rax, rdi, rsi, r8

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
    jmp .miv_int

.miv_int:
    V_PACK_I64 rax, rcx
    leave
    ret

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
    lea rax, [rel bool_true]
    leave
    ret
.miv_false:
    lea rax, [rel bool_false]
    leave
    ret

.miv_char:
    ; CPython's 'c' is a one-byte BYTES, not an int.
    mov rdi, rax                        ; the item's own address
    mov esi, 1
    extern bytes_from_data
    call bytes_from_data
    leave
    ret
END_FUNC memoryview_item_value

;; ============================================================================
;; mv_value_from_u64(rdi = an unsigned 64-bit value with its top bit set)
;;   -> rax = the value as a Value, or 0
;;
;; The magnitude is above 2**63, so it is not an i64 and not an immediate
;; either; GMP is the only place it fits.  Only reached for Q, L, N and P,
;; and only for the half of their range that a signed pack would answer
;; negative for.
;; ============================================================================
MVU_VAL   equ 8
MVU_M     equ 32            ; the mpz_t, which is 16 bytes
MVU_FRAME equ 56            ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL mv_value_from_u64, MVU_FRAME
    push rbx
    mov [rbp - MVU_VAL], rdi
    lea rdi, [rbp - MVU_M]
    extern __gmpz_init
    call __gmpz_init wrt ..plt
    sub rsp, 16
    lea rax, [rbp - MVU_VAL]
    mov [rsp], rax                      ; the seventh argument: the source
    lea rdi, [rbp - MVU_M]
    mov esi, 8                           ; eight "words"...
    mov edx, -1                          ; ...least significant first
    mov ecx, 1                           ; one byte each
    xor r8d, r8d                         ; endian, irrelevant at size 1
    xor r9d, r9d                         ; no nails
    extern __gmpz_import
    call __gmpz_import wrt ..plt
    add rsp, 16

    xor edi, edi
    extern int_new_compact
    call int_new_compact
    test rax, rax
    jz .mvu_fail
    mov rbx, rax
    extern int_promote_mpz
    INT_NEED_MPZ rbx
    lea rdi, [rbx + PyIntObject.mpz]
    lea rsi, [rbp - MVU_M]
    extern __gmpz_set
    call __gmpz_set wrt ..plt
    lea rdi, [rbp - MVU_M]
    extern __gmpz_clear
    call __gmpz_clear wrt ..plt
    mov rdi, rbx
    extern int_shrink
    call int_shrink
    pop rbx
    leave
    ret
.mvu_fail:
    lea rdi, [rbp - MVU_M]
    call __gmpz_clear wrt ..plt
    xor eax, eax
    pop rbx
    leave
    ret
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
DEF_FUNC memoryview_hash, 8            ; 1 pushes, so rsp is 16-aligned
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
    mov rcx, [rbx + PyMemoryViewObject.mv_format]
    movzx ecx, byte [rcx]
    cmp cl, 'B'
    je .mvh_ok
    cmp cl, 'b'
    je .mvh_ok
    cmp cl, 'c'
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
    push rbx
    push r12
    mov rbx, rdi
    OBJ_LOCK rbx
    MV_LIVE_OR rbx, .mab_unlock_released
    mov rdi, [rbx + PyMemoryViewObject.mv_len]
    extern bytes_new
    call bytes_new
    test rax, rax
    jz .mab_unlock_done
    mov r12, rax
    mov rdi, rbx
    lea rsi, [r12 + PyBytesObject.data]
    call memoryview_copy_out
    mov rax, r12
.mab_unlock_done:
    OBJ_UNLOCK rbx
    pop r12
    pop rbx
    leave
    ret
.mab_unlock_released:
    OBJ_UNLOCK rbx
    call memoryview_set_released
    pop r12
    pop rbx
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
MRC_LEFT  equ 8
MRC_RIGHT equ 16
MRC_TL    equ 24             ; the temporaries, to release
MRC_TR    equ 32
MRC_OP    equ 40
MRC_FRAME equ 48            ; 40 used + 8 pad = 48, 16-aligned
DEF_FUNC memoryview_richcompare, MRC_FRAME
    ; Memoryviews only support == and !=; ordering ops return NotImplemented.
    cmp edx, PY_EQ
    je .mrc_eqne
    cmp edx, PY_NE
    je .mrc_eqne
    RET_NULL
    leave
    ret
.mrc_eqne:
    mov [rbp - MRC_LEFT], rdi
    mov [rbp - MRC_RIGHT], rsi
    mov [rbp - MRC_OP], rdx
    mov qword [rbp - MRC_TL], 0
    mov qword [rbp - MRC_TR], 0

    mov rdi, [rbp - MRC_LEFT]
    call mrc_substitute
    test rax, rax
    jz .mrc_left_done
    mov [rbp - MRC_TL], rax
    mov [rbp - MRC_LEFT], rax
.mrc_left_done:
    mov rdi, [rbp - MRC_RIGHT]
    call mrc_substitute
    test rax, rax
    jz .mrc_right_done
    mov [rbp - MRC_TR], rax
    mov [rbp - MRC_RIGHT], rax
.mrc_right_done:

    mov rdi, [rbp - MRC_LEFT]
    mov rsi, [rbp - MRC_RIGHT]
    mov rdx, [rbp - MRC_OP]
    call bytes_compare
    push rax
    push rdx
    mov rdi, [rbp - MRC_TL]
    test rdi, rdi
    jz .mrc_no_tl
    call obj_decref
.mrc_no_tl:
    mov rdi, [rbp - MRC_TR]
    test rdi, rdi
    jz .mrc_no_tr
    call obj_decref
.mrc_no_tr:
    pop rdx
    pop rax
    leave
    ret
END_FUNC memoryview_richcompare

;; mrc_substitute(rdi = a Value) -> rax = a bytes standing in for it, owned,
;; or 0 when it is not a strided memoryview and can be compared as it is.
DEF_FUNC_LOCAL mrc_substitute
    V_TEST_PTR rdi, rcx
    ja .mrs_no
    test rdi, rdi
    jz .mrs_no
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel memoryview_type]
    cmp rcx, rdx
    jne .mrs_no
    cmp qword [rdi + PyMemoryViewObject.mv_buf], MV_RELEASED
    je .mrs_no
    cmp qword [rdi + PyMemoryViewObject.mv_stride], 1
    je .mrs_no
    call memoryview_as_bytes  ; err: a released view was turned away just above
    leave
    ret
.mrs_no:
    xor eax, eax
    leave
    ret
END_FUNC mrc_substitute

;; ============================================================================
;; memoryview_copy_out(rdi = self, rsi = destination) -> rax = bytes written
;;
;; The view's items laid out contiguously, which is what tobytes(), bytes(),
;; hex() and every comparison want.  A contiguous view is one memcpy; a
;; strided one is a walk, because there is no contiguous run to copy.
;; ============================================================================
MCO_SELF equ 8
MCO_DST  equ 16
MCO_I    equ 24
MCO_N    equ 32
MCO_FRAME equ 48            ; 32 used + 16 pad = 48, 16-aligned
global memoryview_copy_out
DEF_FUNC memoryview_copy_out, MCO_FRAME
    mov [rbp - MCO_SELF], rdi
    mov [rbp - MCO_DST], rsi

    cmp qword [rdi + PyMemoryViewObject.mv_stride], 1
    jne .mco_strided
    mov rdx, [rdi + PyMemoryViewObject.mv_len]
    test rdx, rdx
    jz .mco_done_len
    mov rdi, rsi
    mov rsi, [rbp - MCO_SELF]
    mov rsi, [rsi + PyMemoryViewObject.mv_buf]
    call ap_memcpy
    jmp .mco_done_len

.mco_strided:
    call memoryview_nitems
    mov [rbp - MCO_N], rax
    mov qword [rbp - MCO_I], 0
.mco_loop:
    mov rcx, [rbp - MCO_I]
    cmp rcx, [rbp - MCO_N]
    jge .mco_done_len
    mov rdi, [rbp - MCO_SELF]
    MV_ITEM_ADDR rsi, rdi, rcx, r8
    mov rdx, [rdi + PyMemoryViewObject.mv_itemsize]
    mov rdi, [rbp - MCO_DST]
    mov rax, [rbp - MCO_I]
    imul rax, rdx
    add rdi, rax
    push rdx
    call ap_memcpy
    pop rdx
    inc qword [rbp - MCO_I]
    jmp .mco_loop

.mco_done_len:
    mov rdi, [rbp - MCO_SELF]
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    leave
    ret
END_FUNC memoryview_copy_out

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
    call ap_strcmp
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
    MVG_NAME_IS "c_contiguous", .mvg_contiguous
    MVG_NAME_IS "f_contiguous", .mvg_contiguous
    MVG_NAME_IS "contiguous",   .mvg_contiguous

    ; Not an attribute of ours: the methods live in tp_dict.
    RET_NULL
    leave
    V_PACK rax, rdx
    ret

.mvg_contiguous:
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    mov rdi, [rbp - MVG_SELF]
    cmp qword [rdi + PyMemoryViewObject.mv_stride], 1
    je .mvg_true
    RET_FALSE
    leave
    V_PACK rax, rdx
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
    mov eax, 1
.mvg_int:
    V_PACK_I64 rax, rcx
    mov edx, TAG_PTR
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
    mov edx, TAG_PTR
    leave
    ret

.mvg_obj:
    ; A released view has no .obj to report, and CPython refuses rather than
    ; answering None -- the source is exactly what release() let go of.
    mov rdi, [rbp - MVG_SELF]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .mvg_unlock_released
    mov rax, [rdi + PyMemoryViewObject.mv_source]
    test rax, rax
    jz .mvg_unlock_none
    INCREF rax
    OBJ_UNLOCK rdi
    mov edx, TAG_PTR
    leave
    ret
.mvg_unlock_none:
    OBJ_UNLOCK rdi
.mvg_none:
    LOAD_NONE rax
    mov edx, TAG_PTR
    leave
    ret
.mvg_unlock_released:
    OBJ_UNLOCK rdi
    jmp .mvg_released

.mvg_shape:
    ; One dimension, so a 1-tuple of the item count.
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .mvg_none
    mov [rbp - MVG_NAME], rax          ; the name is finished with
    mov rdi, [rbp - MVG_SELF]
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    xor edx, edx
    div qword [rdi + PyMemoryViewObject.mv_itemsize]
    V_PACK_I64 rax, rcx
    mov rcx, [rbp - MVG_NAME]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rax, [rbp - MVG_NAME]
    mov edx, TAG_PTR
    leave
    ret

.mvg_strides:
    ; The distance between items, in BYTES: the item size times the view's own
    ; stride, which an extended slice sets.  Reporting the item size alone
    ; made `memoryview(b)[::2].strides` (1,) where CPython says (2,) -- and
    ; the whole point of the field is to say how far apart the items are.
    mov rdi, [rbp - MVG_SELF]
    MV_LIVE_OR rdi, .mvg_released
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .mvg_none
    mov [rbp - MVG_NAME], rax
    mov rdi, [rbp - MVG_SELF]
    mov rax, [rdi + PyMemoryViewObject.mv_itemsize]
    imul rax, [rdi + PyMemoryViewObject.mv_stride]
    V_PACK_I64 rax, rcx
    mov rcx, [rbp - MVG_NAME]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rax, [rbp - MVG_NAME]
    mov edx, TAG_PTR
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
    mov edx, TAG_PTR
    leave
    ret
END_FUNC memoryview_getattr

;; ============================================================================
;; memoryview_repr(rdi = self, edx = tag) -> a str
;;
;; tp_repr was 0, so printing one reached obj_repr's fallback and raised
;; "build_string expects str".
;; ============================================================================
DEF_FUNC memoryview_repr
    cmp qword [rdi + PyMemoryViewObject.mv_buf], MV_RELEASED
    je .mvr_released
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
    lea rax, [rdi + 8]
    mov [rbp - MVM_ARG], rax
    mov qword [rbp - MVM_TMP], 0
    mov rdi, rax
    dec rsi
    lea rdx, [rel mv_tobytes_kwnames]
    lea rcx, [rbp - MVM_TMP]
    lea r8, [rel mv_fn_tobytes]
    extern math_bind_kw_named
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
    test rcx, rcx
    jz .mvt_order_ok
    lea rdx, [rel none_singleton]
    cmp rcx, rdx
    je .mvt_order_ok
    V_TEST_PTR rcx, rax
    ja .mvt_order_type
    mov rax, [rcx + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rax, rdx
    je .mvt_order_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .mvt_order_type
.mvt_order_str:
    cmp qword [rcx + PyStrObject.ob_size], 1
    jne .mvt_order_val
    movzx eax, byte [rcx + PyStrObject.data]
    cmp al, 'C'
    je .mvt_order_ok
    cmp al, 'F'
    je .mvt_order_ok
    cmp al, 'A'
    jne .mvt_order_val
.mvt_order_ok:
    mov rdi, [rbp - MVM_SELF]
    call memoryview_as_bytes
    ERR_NULL .mvt_fail
    mov edx, TAG_PTR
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
;;   -> (rax = a read-only view over the same window, rdx = TAG_PTR)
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
    mov [rbp - MVM_SELF], rdi
    MV_LIVE_OR rdi, .mvro_released
    mov rdi, [rbp - MVM_SELF]
    mov rsi, rdi
    lea rdi, [rel memoryview_type]
    mov edx, 1                      ; nargs
    lea rsi, [rbp - MVM_SELF]
    call memoryview_type_call   ; err: checked via test rax, rax after V_UNPACK ; err: the 0 is tested just below, after the unpack
    V_UNPACK rax, rdx
    test rax, rax
    jz .mvro_fail
    mov qword [rax + PyMemoryViewObject.mv_readonly], 1
    mov edx, TAG_PTR
    leave
    ret
.mvro_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.mvro_argerr:
    FAIL exc_TypeError_type, "toreadonly() takes no arguments", .mvro_fail
.mvro_released:
    call memoryview_set_released
    jmp .mvro_fail
END_FUNC memoryview_method_toreadonly

;; memoryview.release(): (rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
;; Releasing twice is allowed. An outstanding export keeps the view live.
MVR_FRAME equ 64
DEF_FUNC memoryview_method_release, MVR_FRAME
    test rsi, rsi
    jz .mvrl_argerr
    mov rdi, [rdi]
    ; Atomically check state/exports and detach mv_source under OBJ_LOCK;
    ; release exporter counts and DECREF source after unlocking.
    OBJ_LOCK rdi
    ; Releasing twice is not an error, as CPython has it.
    cmp qword [rdi + PyMemoryViewObject.mv_buf], MV_RELEASED
    je .mvrl_unlock_done
    mov rcx, [rdi + PyMemoryViewObject.mv_exports]
    test rcx, rcx
    jnz .mvrl_unlock_exported
    mov qword [rdi + PyMemoryViewObject.mv_buf], MV_RELEASED
    mov rax, [rdi + PyMemoryViewObject.mv_source]
    mov qword [rdi + PyMemoryViewObject.mv_source], 0
    OBJ_UNLOCK rdi
    test rax, rax
    jz .mvrl_done
    push rax                    ; io_buffer_released returns in rax, so the
    push rax                    ; source has to survive the calls; and a pad
    mov rdi, rax
    call bytearray_export_released
    mov rdi, [rsp]
    call io_buffer_released     ; a BytesIO counts its live views
    ; And tp_as_buffer's own count, which the dealloc releases and this did
    ; not -- so `m.release()` and `with memoryview(a):` left an array pinned
    ; for good, and the append after them was a BufferError where CPython
    ; allows it.  mv_source was zeroed above, so the dealloc will not release
    ; it a second time.
    mov rdi, [rsp]
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_as_buffer]
    test rcx, rcx
    jz .mvrl_no_slot
    mov esi, BUF_RELEASE
    call rcx
.mvrl_no_slot:
    pop rdi
    pop rdi
    call obj_decref
.mvrl_done:
    LOAD_NONE rax
    mov edx, TAG_PTR
    leave
    ret
.mvrl_unlock_done:
    OBJ_UNLOCK rdi
    jmp .mvrl_done
.mvrl_unlock_exported:
    OBJ_UNLOCK rdi
    jmp .mvrl_exported
.mvrl_argerr:
    SET_EXC exc_TypeError_type, "release() takes no arguments"
    jmp .mvrl_fail
.mvrl_exported:
    lea rdi, [rbp - MVR_FRAME]
    mov esi, MVR_FRAME
    CSTRING rdx, "memoryview has %ld exported buffer%s"
    CSTRING r8, ""
    CSTRING r9, "s"
    cmp rcx, 1
    cmovne r8, r9
    xor eax, eax
    extern snprintf
    call snprintf wrt ..plt
    lea rsi, [rbp - MVR_FRAME]
    lea rdi, [rel exc_BufferError_type]
    extern set_exception
    call set_exception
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
    mov edx, TAG_PTR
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
MVC_FMT   equ 16
MVC_SIZE  equ 24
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
    lea rax, [rdi + 8]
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

    ; A cast reinterprets a contiguous run of bytes, so a strided view has
    ; nothing to cast; CPython refuses it with this wording.
    mov rdi, [rbp - MVC_SELF]
    cmp qword [rdi + PyMemoryViewObject.mv_stride], 1
    jne .mvc_not_contiguous

    ; One character, and only the unsigned formats: those are what
    ; memoryview_item_value reads, and what CPython's own callers use here.
    mov rcx, [rbp - MVC_STR]
    V_TEST_PTR rcx, rax
    ja .mvc_badfmt
    mov rax, [rcx + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rax, rdx
    jne .mvc_badfmt
    cmp qword [rcx + PyStrObject.ob_size], 1
    je .mvc_len1
    cmp qword [rcx + PyStrObject.ob_size], 2
    jne .mvc_badfmt
    cmp byte [rcx + PyStrObject.data], '@'
    jne .mvc_badfmt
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
    movzx esi, byte [rcx + 1]           ; the itemsize
    mov rdx, [rcx + 8]                  ; the string the view reports
.mvc_have_fmt:
    mov [rbp - MVC_SIZE], rsi
    mov [rbp - MVC_FMT], rdx

    ; The byte length must divide evenly, as CPython requires.
    mov rdi, [rbp - MVC_SELF]
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    xor edx, edx
    div qword [rbp - MVC_SIZE]
    test rdx, rdx
    jnz .mvc_badlen

    mov edi, PyMemoryViewObject_size
    call ap_malloc
    test rax, rax
    jz .mvc_badlen
    INIT_OBJ_RC rax
    lea rcx, [rel memoryview_type]
    mov [rax + PyMemoryViewObject.ob_type], rcx
    mov qword [rax + PyMemoryViewObject.mv_exports], 0
    mov qword [rax + PyMemoryViewObject.mv_hash], -1
    mov rdi, [rbp - MVC_SELF]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .mvc_released_free
    mov rcx, [rdi + PyMemoryViewObject.mv_source]
    mov [rax + PyMemoryViewObject.mv_source], rcx
    test rcx, rcx
    jz .mvc_no_src
    INCREF rcx
    push rax
    push rdi
    mov rdi, rcx
    call mv_source_acquired
    pop rdi
    pop rax
.mvc_no_src:
    mov rcx, [rdi + PyMemoryViewObject.mv_buf]
    mov [rax + PyMemoryViewObject.mv_buf], rcx
    mov rcx, [rdi + PyMemoryViewObject.mv_len]
    mov [rax + PyMemoryViewObject.mv_len], rcx
    mov rcx, [rdi + PyMemoryViewObject.mv_readonly]
    mov [rax + PyMemoryViewObject.mv_readonly], rcx
    OBJ_UNLOCK rdi
    mov rcx, [rbp - MVC_SIZE]
    mov [rax + PyMemoryViewObject.mv_itemsize], rcx
    mov rcx, [rbp - MVC_FMT]
    mov [rax + PyMemoryViewObject.mv_format], rcx
    ; cast() is refused on a non-contiguous view below, so this is always 1.
    mov qword [rax + PyMemoryViewObject.mv_stride], 1
    mov edx, TAG_PTR
    leave
    ret
.mvc_released_free:
    OBJ_UNLOCK rdi
    mov rdi, rax
    call ap_free
    jmp .mvc_released

.mvc_not_contiguous:
    FAIL exc_TypeError_type, "memoryview: casts are restricted to C-contiguous views", .mvc_fail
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
MVL_SELF  equ 8
MVL_OUT   equ 16
MVL_N     equ 24
MVL_FRAME equ 32            ; + 1 push = 40

;; memoryview.tolist(): (rdi = args, rsi = nargs) -> rax = a list
;; Fails: 0
DEF_FUNC memoryview_method_tolist, 40
    push rbx
    test rsi, rsi
    jz .mvtl_argerr
    mov rdi, [rdi]
    mov [rbp - MVL_SELF], rdi
    MV_LIVE_OR rdi, .mvtl_released
    mov rdi, [rbp - MVL_SELF]
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    xor edx, edx
    div qword [rdi + PyMemoryViewObject.mv_itemsize]
    mov [rbp - MVL_N], rax
    xor edi, edi
    call list_new
    test rax, rax
    jz .mvtl_fail
    mov [rbp - MVL_OUT], rax
    xor ebx, ebx
.mvtl_loop:
    cmp rbx, [rbp - MVL_N]
    jge .mvtl_done
    mov rdi, [rbp - MVL_SELF]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .mvtl_unlock_released
    mov rsi, rbx
    call memoryview_item_value
    mov rdi, [rbp - MVL_SELF]
    OBJ_UNLOCK rdi
    mov rsi, rax
    mov rdi, [rbp - MVL_OUT]
    push rsi
    push rsi
    call list_append          ; err: a list built here is not being sorted
    pop rsi
    pop rsi
    DECREF_V rsi, rcx           ; V_PACK may have boxed it
    inc rbx
    jmp .mvtl_loop
.mvtl_unlock_released:
    OBJ_UNLOCK rdi
    mov rdi, [rbp - MVL_OUT]
    call obj_decref
    jmp .mvtl_released
.mvtl_done:
    mov rax, [rbp - MVL_OUT]
    mov edx, TAG_PTR
    pop rbx
    leave
    ret
.mvtl_fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.mvtl_argerr:
    FAIL exc_TypeError_type, "tolist() takes no arguments", .mvtl_fail
.mvtl_released:
    call memoryview_set_released
    jmp .mvtl_fail
END_FUNC memoryview_method_tolist

;; ============================================================================
;; memoryview iteration.  tp_iter was 0, so `for b in mv` and list(mv) both
;; failed -- and _pyio iterates a view in more than one place.  The index is
;; checked against the current length each time, as the bytes iterator does.
;; ============================================================================
;; memoryview_tp_iter(rdi = self) -> rax = a new iterator
;; Fails: 0
DEF_FUNC memoryview_tp_iter, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    MV_LIVE_OR rbx, .mvi_released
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
    lea rsi, [rdi + 8]          ; and where they start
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
DEF_FUNC memoryview_method_hex_self, MVH_FRAME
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
    mov edx, TAG_PTR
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
    cmp qword [rax + PyMemoryViewObject.mv_buf], MV_RELEASED
    je .mvin_unlock_done
    mov rcx, [rdi + PyBytesIterObject.it_index]
    mov rdx, [rax + PyMemoryViewObject.mv_len]
    push rdi
    push rax
    mov r8, [rax + PyMemoryViewObject.mv_itemsize]
    mov rax, rdx
    xor edx, edx
    div r8                      ; the item count
    mov rdi, [rsp]              ; the view (keep saved on stack for unlock)
    cmp rcx, rax
    jge .mvin_pop_done
    mov rsi, rcx
    call memoryview_item_value
    pop r8                      ; the view
    OBJ_UNLOCK r8
    pop rdi                     ; the iterator
    inc qword [rdi + PyBytesIterObject.it_index]
    OBJ_UNLOCK rdi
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
MS_FRAME equ 48             ; 40 used + 8 pad = 48, + 0 pushes
;; memoryview_subscript(rdi = self, rsi = key Value) -> rax = an item Value or a new view
;; Fails: 0
DEF_FUNC memoryview_subscript, MS_FRAME
    ; A view indexes in ITEMS, not bytes.  They are the same thing until
    ; cast() has been called, which is why the byte length stood in for the
    ; item count here and the count was one divide away from being wrong.
    mov [rbp - MS_OBJ], rdi
    MV_LIVE_OR rdi, .ms_released
    V_UNPACK rsi, rdx           ; key Value -> (payload, tag)
    mov [rbp - MS_KEY], rsi

    cmp edx, TAG_SMALLINT
    je .ms_int_index
    cmp edx, TAG_PTR            ; a float key is neither: classify
    jne .ms_type_error          ; fully before dereferencing, or raw
                                ; f64 bits get used as an address
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    jne .ms_int_index_heap

    ; --- slice ---
    mov rdi, [rbp - MS_OBJ]            ; the length slice_indices clamps
    call memoryview_nitems             ; against is the VIEW's, in items
    mov rsi, rax
    mov rdi, [rbp - MS_KEY]            ; slice obj
    call slice_indices                 ; rax=start, rdx=stop, rcx=step
    ERR_M1 .ms_fail
    ; A bound's __index__ is Python, and can release this very view.
    mov rdi, [rbp - MS_OBJ]
    MV_LIVE_OR rdi, .ms_released

    ; The item count for a step of any sign: ceil((stop - start) / step),
    ; clamped at zero, which is what range() answers for the same three.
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

    mov edi, PyMemoryViewObject_size
    call ap_malloc
    test rax, rax
    jz .ms_fail

    INIT_OBJ_RC rax
    lea rcx, [rel memoryview_type]
    mov [rax + PyMemoryViewObject.ob_type], rcx
    mov qword [rax + PyMemoryViewObject.mv_exports], 0
    mov qword [rax + PyMemoryViewObject.mv_hash], -1

    ; Lock source view across live check, field copy, and source export acquire
    ; so release() cannot free or detach the source concurrently.
    mov rdi, [rbp - MS_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ms_slice_released_free
    mov rcx, [rdi + PyMemoryViewObject.mv_itemsize]
    mov [rax + PyMemoryViewObject.mv_itemsize], rcx
    mov rdx, [rdi + PyMemoryViewObject.mv_format]
    mov [rax + PyMemoryViewObject.mv_format], rdx
    mov rdx, [rdi + PyMemoryViewObject.mv_readonly]
    mov [rax + PyMemoryViewObject.mv_readonly], rdx

    push rcx
    mov rdx, [rbp - MS_START]
    MV_ITEM_ADDR rcx, rdi, rdx, r8
    mov [rax + PyMemoryViewObject.mv_buf], rcx
    pop rcx
    mov rdx, [rbp - MS_COUNT]
    imul rdx, rcx
    mov [rax + PyMemoryViewObject.mv_len], rdx
    mov rdx, [rbp - MS_STEP]
    imul rdx, [rdi + PyMemoryViewObject.mv_stride]
    mov [rax + PyMemoryViewObject.mv_stride], rdx

    mov rcx, [rdi + PyMemoryViewObject.mv_source]
    mov [rax + PyMemoryViewObject.mv_source], rcx
    test rcx, rcx
    jz .ms_no_source
    INCREF rcx
    push rax
    push rdi                    ; keep source view for unlock + 16-align
    mov rdi, rcx
    call mv_source_acquired
    pop rdi
    pop rax
.ms_no_source:
    OBJ_UNLOCK rdi
    mov edx, TAG_PTR
    leave
    V_PACK rax, rdx
    ret
.ms_slice_released_free:
    OBJ_UNLOCK rdi
    mov rdi, rax
    call ap_free
    jmp .ms_released

.ms_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret

.ms_int_index:
    ; rsi = the index, as an i64
    mov rdi, [rbp - MS_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ms_int_unlock_released
    push rsi
    call memoryview_nitems             ; rax = item count
    pop rsi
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
    call memoryview_item_value
    mov rdi, [rbp - MS_OBJ]
    OBJ_UNLOCK rdi
    mov edx, TAG_PTR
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
    mov edx, TAG_PTR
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
DEF_FUNC_BARE memoryview_nitems
    mov rax, [rdi + PyMemoryViewObject.mv_len]
    mov r8, [rdi + PyMemoryViewObject.mv_itemsize]
    cmp r8, 1
    je .mvn_done
    push rdx
    xor edx, edx
    div r8
    pop rdx
.mvn_done:
    ret
END_FUNC memoryview_nitems

;; ============================================================================
;; memoryview_ass_subscript(rdi = self, rsi = key Value, rdx = value Value)
;;
;; mp_ass_subscript was 0, so a view over a bytearray was read-only in
;; practice -- and readinto(), which is the whole reason _pyio takes a view,
;; is nothing but writes through one.
;;
;; A slice assignment must be the same size: a view cannot resize its owner.
;; ============================================================================
MA_OBJ    equ 8
MA_KEY    equ 16
MA_VAL    equ 24
MA_START  equ 32
MA_COUNT  equ 40
MA_STEP   equ 48
MA_SRC    equ 56
MA_I      equ 64
MA_FMT    equ 72            ; the format character, kept across the range checks
MA_FRAME  equ 80            ; 72 used + 8 pad = 80, + 0 pushes

;; memoryview_ass_subscript(rdi = self, rsi = key Value, rdx = value Value) -> rax = 0
;; Fails: -1
DEF_FUNC memoryview_ass_subscript, MA_FRAME
    mov [rbp - MA_OBJ], rdi
    mov [rbp - MA_KEY], rsi
    mov [rbp - MA_VAL], rdx
    MV_LIVE_OR rdi, .ma_released
    test rdx, rdx
    jz .ma_del_error
    cmp qword [rdi + PyMemoryViewObject.mv_readonly], 0
    jne .ma_readonly

    mov rsi, [rbp - MA_KEY]
    V_TEST_PTR rsi, rax
    jbe .ma_maybe_slice
.ma_int_key:
    ; An item assignment: one integer, range-checked like bytearray's.
    mov rdi, [rbp - MA_KEY]
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .ma_fail
    mov rsi, rax
    mov rdi, [rbp - MA_OBJ]
    MV_LIVE_OR rdi, .ma_released       ; the key's __index__ ran
    push rsi
    call memoryview_nitems
    pop rsi
    mov rcx, rax
    test rsi, rsi
    jns .ma_bounds
    add rsi, rcx
.ma_bounds:
    test rsi, rsi
    jl .ma_index_error
    cmp rsi, rcx
    jge .ma_index_error
    mov [rbp - MA_START], rsi

    ; The encode side of the format table: dispatches on the view's format code
    ; to validate and store signed/unsigned ints, floats, bools, or chars.
    mov rdi, [rbp - MA_OBJ]
    mov rcx, [rdi + PyMemoryViewObject.mv_format]
    movzx ecx, byte [rcx]
    mov [rbp - MA_FMT], rcx

    cmp cl, 'e'
    je .ma_put_float
    cmp cl, 'f'
    je .ma_put_float
    cmp cl, 'd'
    je .ma_put_float
    cmp cl, 'c'
    je .ma_put_char
    cmp cl, '?'
    je .ma_put_bool

    mov rdi, [rbp - MA_VAL]
    V_UNPACK rdi, rdx
    call int_is_integer         ; not a tag test: a heap int, a bool and an
    test eax, eax               ; int subclass are all integers here
    jz .ma_value_type
    mov rdi, [rbp - MA_VAL]
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .ma_fail
    ; The value's __index__ ran, and may have released the view: the write
    ; below goes through its buffer pointer.
    mov rdi, [rbp - MA_OBJ]
    MV_LIVE_OR rdi, .ma_released

    ; The range is the format's, not the byte's.  An eight-byte field takes
    ; whatever obj_as_index answered, which is already an i64.
    mov rdi, [rbp - MA_OBJ]
    mov r9, [rdi + PyMemoryViewObject.mv_itemsize]
    cmp r9, 8
    je .ma_range_ok
    mov rcx, [rbp - MA_FMT]
    cmp cl, 'a'
    jb .ma_range_unsigned
    ; Signed: -(1 << (8n-1)) .. (1 << (8n-1)) - 1
    mov edx, 1
    lea rcx, [r9 * 8 - 1]
    shl rdx, cl                 ; 1 << (8n - 1)
    cmp rax, rdx
    jge .ma_value_range
    neg rdx
    cmp rax, rdx
    jl .ma_value_range
    jmp .ma_range_ok
.ma_range_unsigned:
    test rax, rax
    jl .ma_value_range
    mov edx, 1
    lea rcx, [r9 * 8]
    shl rdx, cl                 ; 1 << 8n
    cmp rax, rdx
    jge .ma_value_range
.ma_range_ok:

    mov rdi, [rbp - MA_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ma_unlock_released
    mov rcx, [rbp - MA_START]
    MV_ITEM_ADDR rsi, rdi, rcx, r8
    mov rcx, [rdi + PyMemoryViewObject.mv_itemsize]
.ma_store_sized:
    cmp rcx, 1
    je .ma_store1
    cmp rcx, 2
    je .ma_store2
    cmp rcx, 4
    je .ma_store4
    mov [rsi], rax
    jmp .ma_unlock_ok
.ma_store1:
    mov [rsi], al
    jmp .ma_unlock_ok
.ma_store2:
    mov [rsi], ax
    jmp .ma_unlock_ok
.ma_store4:
    mov [rsi], eax
.ma_unlock_ok:
    mov rdi, [rbp - MA_OBJ]
    OBJ_UNLOCK rdi
.ma_ok:
    xor eax, eax
    leave
    ret
.ma_unlock_released:
    OBJ_UNLOCK rdi
    jmp .ma_released

.ma_put_float:
    mov rdi, [rbp - MA_VAL]
    extern math_to_double
    call math_to_double         ; xmm0, eax = 0 when it is not a number
    ERR_M1 .ma_fail
    test eax, eax
    jz .ma_value_type
    mov rdi, [rbp - MA_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ma_unlock_released ; a __float__ ran
    mov rcx, [rbp - MA_START]
    MV_ITEM_ADDR rsi, rdi, rcx, r8
    mov rcx, [rbp - MA_FMT]
    cmp cl, 'd'
    je .ma_put_f64
    cmp cl, 'e'
    je .ma_put_f16
    cvtsd2ss xmm0, xmm0
    movss [rsi], xmm0
    jmp .ma_unlock_ok
.ma_put_f16:
    movq rdi, xmm0
    push rsi
    sub rsp, 8
    call mv_f64_to_f16          ; err: checked via test/js below after pop rsi
    add rsp, 8
    pop rsi
    test eax, eax
    js .ma_unlock_f16_ovf
    mov [rsi], ax
    jmp .ma_unlock_ok
.ma_unlock_f16_ovf:
    mov rdi, [rbp - MA_OBJ]
    OBJ_UNLOCK rdi
    extern exc_OverflowError_type
    FAIL exc_OverflowError_type, "float too large to pack with e format", .ma_fail
.ma_put_f64:
    movsd [rsi], xmm0
    jmp .ma_unlock_ok

.ma_put_bool:
    mov rdi, [rbp - MA_VAL]
    extern obj_is_true
    call obj_is_true
    ERR_M1 .ma_fail
    mov rdi, [rbp - MA_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ma_unlock_released ; a __bool__ ran
    mov rcx, [rbp - MA_START]
    push rax
    MV_ITEM_ADDR rsi, rdi, rcx, r8
    pop rax
    mov [rsi], al
    jmp .ma_unlock_ok

.ma_put_char:
    ; 'c' takes a one-byte bytes, as CPython's does.
    mov rax, [rbp - MA_VAL]
    V_TEST_PTR rax, rcx
    ja .ma_value_type
    test rax, rax
    jz .ma_value_type
    mov rcx, [rax + PyObject.ob_type]
    extern bytes_type
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    jne .ma_value_type
    cmp qword [rax + PyBytesObject.ob_size], 1
    jne .ma_value_range
    movzx r10d, byte [rax + PyBytesObject.data]
    mov rdi, [rbp - MA_OBJ]
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ma_unlock_released
    mov rcx, [rbp - MA_START]
    MV_ITEM_ADDR rsi, rdi, rcx, r8
    mov [rsi], r10b
    jmp .ma_unlock_ok

.ma_maybe_slice:
    test rsi, rsi
    jz .ma_key_type
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel slice_type]
    cmp rax, rcx
    je .ma_is_slice
    ; A tuple of all slice objects is multidimensional slice assignment -> NotImplementedError.
    extern tuple_type
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    jne .ma_int_key
    mov rcx, [rsi + PyTupleObject.ob_size]
    test rcx, rcx
    jz .ma_int_key
    mov r8, [rsi + PyTupleObject.ob_item]
    lea r9, [rel slice_type]
    xor edx, edx
.ma_tup_chk:
    cmp rdx, rcx
    jge .ma_multi_slice_ni
    mov rax, [r8 + rdx*8]
    V_TEST_PTR rax, r10
    ja .ma_int_key
    test rax, rax
    jz .ma_int_key
    cmp [rax + PyObject.ob_type], r9
    jne .ma_int_key
    inc rdx
    jmp .ma_tup_chk
.ma_multi_slice_ni:
    FAIL exc_NotImplementedError_type, "memoryview: sub-view assignment not implemented", .ma_fail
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

    ; Lock destination view and (if pointer) source bytes-like object in
    ; ascending address order across live check, pointer/len read, and copy.
    mov r11, [rbp - MA_VAL]
    V_TEST_PTR r11, rcx
    ja .ma_value_type
    test r11, r11
    jz .ma_value_type
    mov rdi, [rbp - MA_OBJ]
    OBJ_LOCK2 rdi, r11
    MV_LIVE_OR rdi, .ma_slice_unlock_released
    mov rdi, r11
    call bytes_like_ptr_len            ; rax = data, r10 = length, ecx = ok
    test ecx, ecx
    jz .ma_slice_unlock_type
    mov [rbp - MA_SRC], rax
    mov rdi, [rbp - MA_OBJ]
    mov rdx, [rbp - MA_COUNT]
    imul rdx, [rdi + PyMemoryViewObject.mv_itemsize]
    cmp r10, rdx
    jne .ma_slice_unlock_size

    ; Contiguous fast path: use ap_memmove so overlapping slice assignments
    ; like m[2:5] = m[0:3] do not corrupt unread source bytes.
    mov rcx, [rbp - MA_COUNT]
    test rcx, rcx
    jz .ma_slice_unlock_ok
    cmp qword [rbp - MA_STEP], 1
    jne .ma_write_strided
    cmp qword [rdi + PyMemoryViewObject.mv_stride], 1
    jne .ma_write_strided
    mov rax, [rbp - MA_START]
    MV_ITEM_ADDR rdi, rdi, rax, r8
    mov rsi, [rbp - MA_SRC]
    extern ap_memmove
    call ap_memmove
    jmp .ma_slice_unlock_ok
.ma_write_strided:
    ; One item at a time: the destination items are mv_stride apart, and for
    ; a slice with a step of its own they are that many further again.  The
    ; SOURCE is contiguous either way.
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
    mov r11, [rbp - MA_VAL]
    OBJ_UNLOCK2 rdi, r11
    jmp .ma_ok
.ma_slice_unlock_released:
    mov rdi, [rbp - MA_OBJ]
    mov r11, [rbp - MA_VAL]
    OBJ_UNLOCK2 rdi, r11
    jmp .ma_released
.ma_slice_unlock_type:
    mov rdi, [rbp - MA_OBJ]
    mov r11, [rbp - MA_VAL]
    OBJ_UNLOCK2 rdi, r11
    jmp .ma_value_type
.ma_slice_unlock_size:
    mov rdi, [rbp - MA_OBJ]
    mov r11, [rbp - MA_VAL]
    OBJ_UNLOCK2 rdi, r11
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
DEF_FUNC memoryview_len
    OBJ_LOCK rdi
    MV_LIVE_OR rdi, .ml_unlock_released
    call memoryview_nitems
    OBJ_UNLOCK rdi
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
DEF_FUNC memoryview_dunder_getitem
    REQUIRE_SELF memoryview_type, "__getitem__"
    cmp rsi, 2
    jne .mdg_bad
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call memoryview_subscript ; err: its 0 is this method's own answer
    leave
    ret
.mdg_bad:
    SET_EXC exc_TypeError_type, "expected exactly one argument"
    xor eax, eax
    leave
    ret
END_FUNC memoryview_dunder_getitem

;; memoryview.__setitem__: (rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
DEF_FUNC memoryview_dunder_setitem
    REQUIRE_SELF memoryview_type, "__setitem__"
    cmp rsi, 3
    jne .mds_bad
    mov rdx, [rdi + 16]
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call memoryview_ass_subscript
    ERR_M1 .mds_fail
    LOAD_NONE rax
    mov edx, TAG_PTR
    leave
    ret
.mds_bad:
    SET_EXC exc_TypeError_type, "expected exactly two arguments"
.mds_fail:
    xor eax, eax
    leave
    ret
END_FUNC memoryview_dunder_setitem

;; memoryview.__len__: (rdi = args, rsi = nargs) -> rax = an int Value
;; Fails: 0
DEF_FUNC memoryview_dunder_len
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
    xor eax, eax
    leave
    ret
END_FUNC memoryview_dunder_len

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
    mov rdi, [rbp - MSQ_SELF]
    call memoryview_nitems
    mov rsi, [rbp - MSQ_IDX]
    test rsi, rsi
    jl .msqi_unlock_range
    cmp rsi, rax
    jge .msqi_unlock_range
    mov rdi, [rbp - MSQ_SELF]
    call memoryview_item_value
    mov rdi, [rbp - MSQ_SELF]
    OBJ_UNLOCK rdi
    mov edx, TAG_PTR
    leave
    ret
.msqi_unlock_range:
    mov rdi, [rbp - MSQ_SELF]
    OBJ_UNLOCK rdi
.msqi_range:
    SET_EXC exc_IndexError_type, "index out of bounds"
    xor eax, eax
    leave
    ret
.msqi_unlock_released:
    OBJ_UNLOCK rdi
.msqi_released:
    call memoryview_set_released
    leave
    ret
END_FUNC memoryview_sq_item

section .data

align 8
mv_name_str:  db "memoryview", 0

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
    dq TYPE_FLAG_FINAL          ; tp_flags -- CPython gives this type no
                                ; Py_TPFLAGS_BASETYPE
    dq 0                             ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer

section .rodata
; The one-character format codes a view can carry, and the itemsize each one
; means in NATIVE terms -- which is the only mode cast() has, so `l` and `L`
; are eight bytes here as they are on any LP64 CPython.
;
; This table and memoryview_item_value / memoryview_ass_subscript share the
; same supported format set and must be updated together; each code (such as
; signed `b` vs unsigned `B`) carries its own entry and distinct `.format`.
;
; `e`, the half-float, is the one native code CPython accepts that this does
; not: its decode is a bit layout rather than a load, and nothing in the
; corpus asks for it.
global mv_format_B
mv_format_c: db "c", 0
mv_format_b: db "b", 0
mv_format_B: db "B", 0
mv_format_bool: db "?", 0
mv_format_h: db "h", 0
mv_format_H: db "H", 0
mv_format_i: db "i", 0
mv_format_I: db "I", 0
mv_format_l: db "l", 0
mv_format_L: db "L", 0
mv_format_q: db "q", 0
mv_format_Q: db "Q", 0
mv_format_n: db "n", 0
mv_format_N: db "N", 0
mv_format_e: db "e", 0
mv_format_f: db "f", 0
mv_format_d: db "d", 0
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
mv_dunder_buffer: db "__buffer__", 0

section .text

;; ============================================================================
;; mv_f16_to_f64(edi = uint16_t binary16) -> rax = IEEE-754 binary64 bit pattern
;; ============================================================================
DEF_FUNC_BARE mv_f16_to_f64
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
DEF_FUNC_BARE mv_f64_to_f16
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

;; ============================================================================
;; builtin_dunder_buffer(rdi = args, rsi = nargs) -> memoryview Value or 0
;; PEP 688 __buffer__(self, flags) for bytes, bytearray, memoryview, array.
;; Fails: 0
;; ============================================================================
BDB_SELF  equ 8
BDB_FLAGS equ 16
BDB_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global builtin_dunder_buffer
DEF_FUNC builtin_dunder_buffer, BDB_FRAME
    NO_KEYWORDS_RET "__buffer__() takes no keyword arguments", .bdb_fail
    cmp rsi, 2
    jne .bdb_arity
    mov rax, [rdi]
    mov [rbp - BDB_SELF], rax
    mov rdi, [rdi + 8]
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .bdb_fail
    mov [rbp - BDB_FLAGS], rax

    lea rdi, [rel memoryview_type]
    lea rsi, [rbp - BDB_SELF]
    mov edx, 1
    call memoryview_type_call   ; err: checked via test rax, rax after V_UNPACK
    V_UNPACK rax, rdx
    test rax, rax
    jz .bdb_fail
    ; If PyBUF_WRITABLE (bit 0) was requested and the view is read-only,
    ; release/decref the view and raise BufferError.
    test qword [rbp - BDB_FLAGS], 1
    jz .bdb_ret
    cmp qword [rax + PyMemoryViewObject.mv_readonly], 0
    je .bdb_ret
    mov rdi, rax
    call obj_decref
    extern exc_BufferError_type
    SET_EXC exc_BufferError_type, "Object is not writable."
    jmp .bdb_fail
.bdb_ret:
    mov edx, TAG_PTR
    leave
    V_PACK rax, rdx
    ret
.bdb_arity:
    SET_EXC exc_TypeError_type, "__buffer__() takes exactly one argument"
.bdb_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC builtin_dunder_buffer

section .rodata
mv_fn_tobytes: db "tobytes", 0
mv_fn_cast:    db "cast", 0
mv_kw_order:   db "order", 0
mv_kw_format:  db "format", 0
mv_kw_shape:   db "shape", 0

section .data
align 8
mv_tobytes_kwnames:
    dq mv_kw_order, 0
mv_cast_kwnames:
    dq mv_kw_format, mv_kw_shape, 0

section .text
