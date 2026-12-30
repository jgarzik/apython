; modules/pickle_load.asm - the unpickler: opcodes to objects
;
; Throughout this file rbx is the PyUnpickler, kept across every call: "rbx =
; the unpickler" in a docblock is an argument.  A loader answers rax = 0, or
; -1 with the exception pending, and what it pops off the stack it owns.
;
; find_class(), persistent_load(), __setstate__ and the file's methods are
; Python, and may use the same unpickler again.  So no loader keeps a pointer
; into the stack, the memo or the input across a call that can run Python: the
; positions are read again, and each is checked.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "pickle.inc"

extern mem_fits
extern __errno_location
extern ap_free
extern ap_memcpy
extern ap_realloc
extern ap_strlen
extern audit_emit_cstr2
extern bool_false
extern bool_true
extern _bytes_decode_impl
extern builtin_setattr
extern bytearray_new
extern bytes_from_data
extern bytes_new
extern bytes_type
extern bytes_utf8_check
extern call_iternext
extern dict_get
extern dict_new
extern dict_set
extern dict_type
extern exc_AttributeError_type
extern exc_MemoryError_type
extern realloc
extern exc_EOFError_type
extern exc_NotImplementedError_type
extern exc_OverflowError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_UnicodeDecodeError_type
extern exc_ValueError_type
extern exc_format
extern float_from_f64
extern frozenset_type
extern int_fits_i64
extern int_from_bytes_native
extern int_from_cstr_base
extern int_to_i64
extern list_append_steal
extern list_extend_from_array
extern list_new
extern list_type
extern memoryview_from_object
extern int_is_integer
extern obj_as_index
extern obj_decref
extern obj_getattr_opt
extern obj_repr
extern pk_call0
extern pk_call1
extern pk_call2
extern pk_call_kw
extern pk_call_tuple
extern pk_deep_attribute
extern pk_dict_next
extern pk_drop_exc
extern pk_getattr
extern pk_import
extern pk_pair
extern pk_set_item
extern pk_split_path
extern PyBuffer_Release
extern PyObject_GetBuffer
extern set_exception
extern set_new
extern set_new_of_type
extern set_type
extern set_update_from_seq
extern snprintf
extern str_from_cstr_heap
extern str_intern
extern str_new_heap
extern str_new_slice
extern str_type
extern strtod_c
extern strtol
extern tuple_new_from_stack
extern tuple_type
extern type_is_subtype
extern unpickler_type
extern val_from_i64

UL_PREFETCH  equ 128 * 1024

section .text

;; ############################################################################
;;                       ERRORS
;; ############################################################################

;; ul_error(rdi = a message) -> rax = -1, always, with UnpicklingError
DEF_FUNC_LOCAL ul_error
    mov rsi, rdi
    mov rdi, [rel unpickling_err_type]
    call set_exception
    mov rax, -1
    leave
    ret
END_FUNC ul_error

%macro UL_ERROR 1               ; %1 = message; leaves rax = -1
    CSTRING rdi, %1
    call ul_error
%endmacro

;; ul_truncated() -> rax = -1, always
DEF_FUNC_LOCAL ul_truncated
    UL_ERROR "pickle data was truncated"
    leave
    ret
END_FUNC ul_truncated

;; ul_underflow(rbx = the unpickler) -> rax = -1, always
DEF_FUNC_LOCAL ul_underflow
    CSTRING rdi, "unpickling stack underflow"
    cmp dword [rbx + PyUnpickler.mark_set], 0
    je .raise
    CSTRING rdi, "unexpected MARK found"
.raise:
    leave
    jmp ul_error
END_FUNC ul_underflow

;; ############################################################################
;;                       INPUT
;; ############################################################################

;; ============================================================================
;; ul_set_input(rbx = the unpickler, rdi = a bytes-like Value) -> rax = its
;;   length; it is the input now, and all of it counts as passed by the file
;; Fails: -1
;; ============================================================================
USI_OBJ   equ 8
USI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC ul_set_input, USI_FRAME
    mov [rbp - USI_OBJ], rdi
    xor eax, eax
    mov [rbx + PyUnpickler.in], rax
    mov [rbx + PyUnpickler.in_len], rax
    mov [rbx + PyUnpickler.in_pos], rax
    mov [rbx + PyUnpickler.prefetched], rax
    lea rdi, [rbx + PyUnpickler.view]
    call PyBuffer_Release
    mov rdi, [rbp - USI_OBJ]
    lea rsi, [rbx + PyUnpickler.view]
    mov edx, PyBUF_CONTIG_RO
    call PyObject_GetBuffer
    ERR_M1 .fail
    mov rax, [rbx + PyUnpickler.view + Py_buffer.buf]
    mov [rbx + PyUnpickler.in], rax
    mov rax, [rbx + PyUnpickler.view + Py_buffer.len]
    mov [rbx + PyUnpickler.in_len], rax
    mov [rbx + PyUnpickler.prefetched], rax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_set_input

;; ============================================================================
;; ul_skip_consumed(rbx = the unpickler) -> rax = 0; what was used of a peek()
;;   is read, so the file is where the pickle is
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL ul_skip_consumed
    mov rdi, [rbx + PyUnpickler.in_pos]
    sub rdi, [rbx + PyUnpickler.prefetched]
    jle .ok
    call val_from_i64
    mov rsi, rax
    mov rdi, [rbx + PyUnpickler.read]
    call pk_call1
    ERR_NULL .fail
    DECREF_V rax, rcx
    mov rax, [rbx + PyUnpickler.in_pos]
    mov [rbx + PyUnpickler.prefetched], rax
.ok:
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_skip_consumed

;; ============================================================================
;; ul_from_file(rbx = the unpickler, rdi = n, or -1 for a line) -> rax = how
;;   many bytes the file gave; they are the input now
;; Fails: -1
;;
;; A peek() that brings enough leaves the file where it was, and the input
;; with nothing prefetched: ul_skip_consumed passes over what gets used.
;; ============================================================================
UFF_N     equ 8
UFF_LEN   equ 16
UFF_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ul_from_file, UFF_FRAME
    push r12
    mov [rbp - UFF_N], rdi
    call ul_skip_consumed
    ERR_M1 .fail
    cmp qword [rbp - UFF_N], -1
    je .line
    mov rdi, [rbx + PyUnpickler.peek]
    test rdi, rdi
    jz .read
    cmp qword [rbp - UFF_N], UL_PREFETCH
    jge .read
    mov rsi, V_INT(UL_PREFETCH)
    call pk_call1
    ERR_NULL .no_peek
    mov r12, rax
    mov rdi, rax
    call ul_set_input           ; err: seen once the data is released
    mov [rbp - UFF_LEN], rax
    DECREF_V r12, rcx
    mov rax, [rbp - UFF_LEN]
    ERR_M1 .fail
    mov qword [rbx + PyUnpickler.prefetched], 0
    mov rcx, [rbp - UFF_N]
    cmp rcx, rax
    jg .read
    mov rax, rcx
    jmp .done
.no_peek:
    ; A file may have a peek() that only says it has none.
    mov rax, [gs:ThreadState.current_exception]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_NotImplementedError_type]
    call type_is_subtype
    test eax, eax
    jz .fail
    call pk_drop_exc
    xor edi, edi
    xchg rdi, [rbx + PyUnpickler.peek]
    XDECREF_V rdi, rcx

.read:
    mov rdi, [rbp - UFF_N]
    call val_from_i64
    mov r12, rax
    mov rdi, [rbx + PyUnpickler.read]
    mov rsi, rax
    call pk_call1               ; err: seen once the count is released
    xchg r12, rax
    DECREF_V rax, rcx
    jmp .data
.line:
    mov rdi, [rbx + PyUnpickler.readline]
    call pk_call0               ; err: seen at .data
    mov r12, rax
.data:
    test r12, r12
    jz .fail
    mov rdi, r12
    call ul_set_input           ; err: returned once the data is released
    mov [rbp - UFF_LEN], rax
    DECREF_V r12, rcx
    mov rax, [rbp - UFF_LEN]
.done:
    pop r12
    leave
    ret
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_from_file

;; ============================================================================
;; ul_read(rbx = the unpickler, rdi = n) -> rax = the next n bytes, good until
;;   the next read and until Python runs
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL ul_read, 8       ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    mov rax, [rbx + PyUnpickler.in_pos]
    mov rcx, [rbx + PyUnpickler.in_len]
    sub rcx, rax
    cmp rdi, rcx
    jg .refill
    add [rbx + PyUnpickler.in_pos], rdi
    add rax, [rbx + PyUnpickler.in]
    ; An empty input can have no address at all.
    lea rcx, [rel ul_empty]
    cmovz rax, rcx
    pop r12
    leave
    ret
.refill:
    add rax, r12
    js .overflow
    cmp qword [rbx + PyUnpickler.read], 0
    je .truncated
    call ul_from_file
    ERR_M1 .fail
    cmp rax, r12
    jl .truncated
    mov [rbx + PyUnpickler.in_pos], r12
    mov rax, [rbx + PyUnpickler.in]
    pop r12
    leave
    ret
.overflow:
    UL_ERROR "read would overflow (invalid bytecode)"
    jmp .fail
.truncated:
    call ul_truncated
.fail:
    RET_NULL
    pop r12
    leave
    ret
END_FUNC ul_read

;; UL_READ n, label -> rax = the next n bytes; the label is taken on failure
;; %1 = a constant, or a register that a call preserves
%macro UL_READ 2
    mov rax, [rbx + PyUnpickler.in_pos]
    lea rcx, [rax + %1]
    cmp rcx, [rbx + PyUnpickler.in_len]
    ja %%slow
    mov [rbx + PyUnpickler.in_pos], rcx
    add rax, [rbx + PyUnpickler.in]
    jmp %%got
%%slow:
    mov rdi, %1
    call ul_read
    ERR_NULL %2
%%got:
%endmacro

;; ============================================================================
;; ul_read_size(rbx = the unpickler, edi = how many bytes it is: 1, 4 or 8)
;;   -> rax = the length read, unsigned; rdx = 0
;; Fails: rdx = -1
;; A length of eight bytes that is past the largest one comes back negative.
;; ============================================================================
DEF_FUNC_LOCAL ul_read_size, 8  ; + 1 push = 16, 16-aligned
    push r12
    mov r12d, edi
    call ul_read
    ERR_NULL .fail
    cmp r12d, 4
    ja .eight
    je .four
    movzx eax, byte [rax]
    jmp .done
.four:
    mov eax, [rax]
    jmp .done
.eight:
    mov rax, [rax]
.done:
    xor edx, edx
    pop r12
    leave
    ret
.fail:
    mov rdx, -1
    pop r12
    leave
    ret
END_FUNC ul_read_size

;; ============================================================================
;; ul_read_into(rbx = the unpickler, rdi = where, rsi = n) -> rax = 0
;; Fails: -1
;;
;; For a large read: what is in the input is copied, and the rest asked of the
;; file's readinto(), or its read() when it has none.
;; ============================================================================
URI_DST   equ 8
URI_LEFT  equ 16
URI_ARG   equ 24
URI_VIEW  equ 32
URI_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ul_read_into, URI_FRAME
    push r12
    mov [rbp - URI_DST], rdi
    mov [rbp - URI_LEFT], rsi
    mov r12, [rbx + PyUnpickler.in_len]
    sub r12, [rbx + PyUnpickler.in_pos]
    jle .file
    cmp r12, rsi
    cmovg r12, rsi
    mov rsi, [rbx + PyUnpickler.in]
    add rsi, [rbx + PyUnpickler.in_pos]
    mov rdx, r12
    call ap_memcpy
    add [rbx + PyUnpickler.in_pos], r12
    add [rbp - URI_DST], r12
    sub [rbp - URI_LEFT], r12
    jz .ok
.file:
    cmp qword [rbx + PyUnpickler.read], 0
    je .truncated
    call ul_skip_consumed
    ERR_M1 .fail
    cmp qword [rbx + PyUnpickler.readinto], 0
    jne .readinto

    mov rdi, [rbp - URI_LEFT]
    call val_from_i64
    mov rsi, rax
    mov rdi, [rbx + PyUnpickler.read]
    call pk_call1
    ERR_NULL .fail
    mov r12, rax
    V_TEST_PTR r12, rcx
    ja .not_bytes
    IS_OBJ_TYPE r12, bytes_type
    je .copy
    mov rdi, [r12 + PyObject.ob_type]
    lea rsi, [rel bytes_type]
    call type_is_subtype
    test eax, eax
    jz .not_bytes
.copy:
    mov rdx, [rbp - URI_LEFT]
    cmp [r12 + PyBytesObject.ob_size], rdx
    jl .short
    mov rdi, [rbp - URI_DST]
    lea rsi, [r12 + PyBytesObject.data]
    call ap_memcpy
    DECREF_V r12, rcx
.ok:
    xor eax, eax
    pop r12
    leave
    ret

.readinto:
    ; Into a bytearray of its own: a file may keep the view it is given.
    xor edi, edi
    mov rsi, [rbp - URI_LEFT]
    call bytearray_new
    mov [rbp - URI_ARG], rax
    ERR_NULL .fail
    mov rdi, rax
    call memoryview_from_object ; err: a bytearray always has a view
    mov [rbp - URI_VIEW], rax
    mov rdi, [rbx + PyUnpickler.readinto]
    mov rsi, rax
    call pk_call1               ; err: seen once the view is released
    mov r12, rax
    mov rdi, [rbp - URI_VIEW]
    call obj_decref
    test r12, r12
    jz .fail_array
    mov rdi, r12
    call int_is_integer
    test eax, eax
    jz .not_int
    mov rdi, r12
    call obj_as_index           ; err: seen once the count is released
    xchg r12, rax
    DECREF_V rax, rcx
    test r12, r12
    js .negative
    mov rdx, [rbp - URI_LEFT]
    cmp r12, rdx
    jl .short_array
    mov rcx, [rbp - URI_ARG]
    cmp [rcx + PyByteArrayObject.ob_size], rdx
    jl .short_array             ; the file resized what it was given
    mov rdi, [rbp - URI_DST]
    mov rsi, [rcx + PyByteArrayObject.ob_bytes]
    call ap_memcpy
    mov rdi, [rbp - URI_ARG]
    call obj_decref
    jmp .ok
.not_int:
    mov rdi, r12
    DECREF_V rdi, rcx
    SET_EXC exc_TypeError_type, "an integer is required"
    jmp .fail_array
.negative:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail_array
    SET_EXC exc_ValueError_type, "readinto() returned negative size"
    jmp .fail_array
.short_array:
    call ul_truncated
.fail_array:
    mov rdi, [rbp - URI_ARG]
    call obj_decref
    jmp .fail

.not_bytes:
    mov rdi, r12
    extern value_type
    call value_type
    mov rdx, rax
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "read() returned non-bytes object (%R)"
    call exc_format
    DECREF_V r12, rcx
    jmp .fail
.short:
    DECREF_V r12, rcx
.truncated:
    call ul_truncated
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_read_into

;; ============================================================================
;; ul_readline(rbx = the unpickler) -> rax = the next line, newline and all,
;;   with a NUL after it; rdx = its length.  Good until the next ul_readline.
;; Fails: 0
;; ============================================================================
URL_LEN   equ 8
URL_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ul_readline, URL_FRAME
    push r12
    mov rsi, [rbx + PyUnpickler.in]
    mov rcx, [rbx + PyUnpickler.in_pos]
    mov r12, rcx
.scan:
    cmp rcx, [rbx + PyUnpickler.in_len]
    jge .refill
    cmp byte [rsi + rcx], 10
    lea rcx, [rcx + 1]
    jne .scan
    mov [rbx + PyUnpickler.in_pos], rcx
    sub rcx, r12
    add r12, rsi
.copy:
    ; r12 = the line, rcx = its length
    mov [rbp - URL_LEN], rcx
    inc rcx
    cmp rcx, [rbx + PyUnpickler.line_cap]
    jbe .room
    lea rsi, [rcx + rcx]
    mov [rbx + PyUnpickler.line_cap], rsi
    mov rdi, [rbx + PyUnpickler.line]
    call ap_realloc
    mov [rbx + PyUnpickler.line], rax
.room:
    mov rdi, [rbx + PyUnpickler.line]
    mov rsi, r12
    mov rdx, [rbp - URL_LEN]
    mov r12, rdi
    call ap_memcpy
    mov rax, r12
    mov rdx, [rbp - URL_LEN]
    mov byte [rax + rdx], 0
    pop r12
    leave
    ret
.refill:
    cmp qword [rbx + PyUnpickler.read], 0
    je .truncated
    mov rdi, -1
    call ul_from_file
    ERR_M1 .fail
    mov r12, [rbx + PyUnpickler.in]
    mov rcx, rax
    test rcx, rcx
    jz .truncated
    cmp byte [r12 + rcx - 1], 10
    jne .truncated
    mov [rbx + PyUnpickler.in_pos], rcx
    jmp .copy
.truncated:
    call ul_truncated
.fail:
    RET_NULL
    pop r12
    leave
    ret
END_FUNC ul_readline

;; UL_LINE least, label -> rax = a line, rdx = its length, at least that many
%macro UL_LINE 2
    call ul_readline
    ERR_NULL %2
    cmp rdx, %1
    jge %%long_enough
    call ul_truncated
    jmp %2
%%long_enough:
%endmacro

;; ############################################################################
;;                       THE STACK
;; ############################################################################

;; ============================================================================
;; ul_push(rbx = the unpickler, rdi = an owned Value) -> rax = 0; the stack has
;;   the reference
;; ============================================================================
ULP_VAL   equ 8
ULP_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ul_push, ULP_FRAME
    mov rax, [rbx + PyUnpickler.sp]
    cmp rax, [rbx + PyUnpickler.cap]
    jae .grow
.store:
    mov rcx, [rbx + PyUnpickler.stack]
    mov [rcx + rax*8], rdi
    inc qword [rbx + PyUnpickler.sp]
    xor eax, eax
    leave
    ret
.grow:
    mov [rbp - ULP_VAL], rdi
    lea rsi, [rax + rax + 16]
    mov [rbx + PyUnpickler.cap], rsi
    shl rsi, 3
    mov rdi, [rbx + PyUnpickler.stack]
    call ap_realloc
    mov [rbx + PyUnpickler.stack], rax
    mov rdi, [rbp - ULP_VAL]
    mov rax, [rbx + PyUnpickler.sp]
    jmp .store
END_FUNC ul_push

;; ul_pop(rbx = the unpickler) -> rax = the top of the stack, owned
;; Fails: 0
DEF_FUNC_LOCAL ul_pop
    mov rcx, [rbx + PyUnpickler.sp]
    cmp rcx, [rbx + PyUnpickler.fence]
    jle .underflow
    dec rcx
    mov [rbx + PyUnpickler.sp], rcx
    mov rax, [rbx + PyUnpickler.stack]
    mov rax, [rax + rcx*8]
    leave
    ret
.underflow:
    call ul_underflow
    RET_NULL
    leave
    ret
END_FUNC ul_pop

;; ul_clear_to(rbx = the unpickler, rdi = a position) -> rax = 0; the stack is
;;   no taller than that
DEF_FUNC ul_clear_to, 8         ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
.next:
    mov rcx, [rbx + PyUnpickler.sp]
    cmp rcx, r12
    jle .done
    dec rcx
    mov [rbx + PyUnpickler.sp], rcx
    mov rax, [rbx + PyUnpickler.stack]
    mov rdi, [rax + rcx*8]
    DECREF_V rdi, rcx
    jmp .next
.done:
    xor eax, eax
    pop r12
    leave
    ret
END_FUNC ul_clear_to

;; ul_drop_mark(rbx = the unpickler) -> nothing; the top mark is gone
;; ABI: leaf
DEF_FUNC_BARE_LOCAL ul_drop_mark
    mov rcx, [rbx + PyUnpickler.nmarks]
    dec rcx
    mov [rbx + PyUnpickler.nmarks], rcx
    xor eax, eax
    xor edx, edx
    test rcx, rcx
    jz .set
    mov rdx, [rbx + PyUnpickler.marks]
    mov rdx, [rdx + rcx*8 - 8]
    inc eax
.set:
    mov [rbx + PyUnpickler.mark_set], eax
    mov [rbx + PyUnpickler.fence], rdx
    ret
END_FUNC ul_drop_mark

;; ul_marker(rbx = the unpickler) -> rax = where the top mark was; it is gone
;; Fails: -1
DEF_FUNC_LOCAL ul_marker
    mov rcx, [rbx + PyUnpickler.nmarks]
    test rcx, rcx
    jle .none
    mov rax, [rbx + PyUnpickler.marks]
    mov r8, [rax + rcx*8 - 8]
    call ul_drop_mark           ; leaves r8
    mov rax, r8
    leave
    ret
.none:
    UL_ERROR "could not find MARK"
    leave
    ret
END_FUNC ul_marker

;; ============================================================================
;; ul_pop_tuple(rbx = the unpickler, rdi = a position) -> rax = a tuple of what
;;   is on the stack from there up, which is no longer
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL ul_pop_tuple
    cmp rdi, [rbx + PyUnpickler.fence]
    jl .underflow
    mov rsi, [rbx + PyUnpickler.sp]
    sub rsi, rdi
    jl .underflow
    ; Off the stack before the tuple is made: making it can start a collection,
    ; which must not find the references in both.
    mov [rbx + PyUnpickler.sp], rdi
    shl rdi, 3
    add rdi, [rbx + PyUnpickler.stack]
    call tuple_new_from_stack
    leave
    ret
.underflow:
    call ul_underflow
    RET_NULL
    leave
    ret
END_FUNC ul_pop_tuple

;; ul_pop_list(rbx = the unpickler, rdi = a position at or below the top)
;;   -> rax = a list of what is on the stack from there up, which is no longer
DEF_FUNC_LOCAL ul_pop_list, 0   ; + 2 pushes = 16, 16-aligned
    push r12
    push r13
    mov r12, rdi
    mov r13, [rbx + PyUnpickler.sp]
    sub r13, rdi
    mov rdi, r13
    call list_new
    mov [rbx + PyUnpickler.sp], r12
    shl r12, 3
    add r12, [rbx + PyUnpickler.stack]
    mov rdx, [rax + PyListObject.ob_item]
    xor ecx, ecx
.copy:
    cmp rcx, r13
    jae .done
    mov rsi, [r12 + rcx*8]
    mov [rdx + rcx*8], rsi
    inc rcx
    jmp .copy
.done:
    mov [rax + PyListObject.ob_size], r13
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_pop_list

;; UL_TOP reg, label -> reg = the top of the stack, borrowed; the label is
;; taken, with the exception pending, when there is none above the last mark
%macro UL_TOP 2
    mov %1, [rbx + PyUnpickler.sp]
    cmp %1, [rbx + PyUnpickler.fence]
    jg %%some
    call ul_underflow
    jmp %2
%%some:
    shl %1, 3
    add %1, [rbx + PyUnpickler.stack]
    mov %1, [%1 - 8]
%endmacro

;; ############################################################################
;;                       THE MEMO
;; ############################################################################

;; ============================================================================
;; ul_memo_put(rbx = the unpickler, rdi = an index, rsi = a Value) -> rax = 0
;; Fails: -1
;; ============================================================================
UMP_IDX   equ 8
UMP_VAL   equ 16
UMP_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC ul_memo_put, UMP_FRAME
    cmp rdi, [rbx + PyUnpickler.memo_cap]
    jae .grow
.store:
    INCREF_V rsi, rax
    mov rax, [rbx + PyUnpickler.memo]
    xchg rsi, [rax + rdi*8]
    test rsi, rsi
    jnz .replaced
    inc qword [rbx + PyUnpickler.memo_len]
    xor eax, eax
    leave
    ret
.replaced:
    DECREF_V rsi, rcx
    xor eax, eax
    leave
    ret
.grow:
    ; Grow to the index, as CPython allocates the table: a memo entry far
    ; past everything stored so far is slow, not an error.  An index whose
    ; doubled byte size would wrap the word is a MemoryError, not a crash.
    mov rax, 1 << 60
    cmp rdi, rax
    jae .too_large
    mov [rbp - UMP_IDX], rdi
    mov [rbp - UMP_VAL], rsi
    add rdi, rdi
    mov eax, 32
    cmp rdi, rax
    cmovb rdi, rax
    call ul_memo_resize
    test eax, eax
    js .out
    mov rdi, [rbp - UMP_IDX]
    mov rsi, [rbp - UMP_VAL]
    jmp .store
.too_large:
    SET_EXC exc_MemoryError_type, ""
    mov rax, -1
.out:
    leave
    ret
END_FUNC ul_memo_put

;; ul_memo_resize(rbx = the unpickler, rdi = more entries than it has)
;;   -> rax = 0, or -1 with MemoryError pending
;; libc realloc, not ap_realloc: a memo table that cannot fit is a
;; catchable MemoryError here, not a fatal_error in the allocator.
DEF_FUNC_LOCAL ul_memo_resize, 8      ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    lea rsi, [rdi*8]
    mov rdi, [rbx + PyUnpickler.memo]
    call realloc wrt ..plt
    test rax, rax
    jz .oom
    mov [rbx + PyUnpickler.memo], rax
    mov rcx, [rbx + PyUnpickler.memo_cap]
    mov [rbx + PyUnpickler.memo_cap], r12
    lea rdi, [rax + rcx*8]
    sub rcx, r12
    neg rcx
    xor eax, eax
    rep stosq
    xor eax, eax
    pop r12
    leave
    ret
.oom:
    SET_EXC exc_MemoryError_type, ""
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_memo_resize

;; ul_memo_push(rbx = the unpickler, rdi = an index) -> rax = 0; what the memo
;;   has there is on the stack
;; Fails: -1
DEF_FUNC_LOCAL ul_memo_push
    cmp rdi, [rbx + PyUnpickler.memo_cap]
    jae .none
    mov rax, [rbx + PyUnpickler.memo]
    mov rax, [rax + rdi*8]
    test rax, rax
    jz .none
    INCREF_V rax, rcx
    mov rdi, rax
    leave
    jmp ul_push
.none:
    mov rdx, rdi
    mov rdi, [rel unpickling_err_type]
    CSTRING rsi, "Memo value not found at index %d"
    call exc_format
    mov rax, -1
    leave
    ret
END_FUNC ul_memo_push

;; ############################################################################
;;                       SCALARS
;; ############################################################################

;; ul_none(rbx = the unpickler) -> rax = 0; NONE
DEF_FUNC_LOCAL ul_none
    LOAD_NONE rdi
    leave
    jmp ul_push
END_FUNC ul_none

;; ul_true(rbx = the unpickler) -> rax = 0; NEWTRUE
DEF_FUNC_LOCAL ul_true
    lea rdi, [rel bool_true]
    leave
    jmp ul_push
END_FUNC ul_true

;; ul_false(rbx = the unpickler) -> rax = 0; NEWFALSE
DEF_FUNC_LOCAL ul_false
    lea rdi, [rel bool_false]
    leave
    jmp ul_push
END_FUNC ul_false

;; UL_INT name, bytes, load -- BININT and its two unsigned forms
%macro UL_INT 3+
DEF_FUNC_LOCAL %1
    UL_READ %2, .fail
    %3
    V_PACK_I64 rax, rcx
    mov rdi, rax
    leave
    jmp ul_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC %1
%endmacro

UL_INT ul_binint, 4, movsxd rax, dword [rax]
UL_INT ul_binint1, 1, movzx eax, byte [rax]
UL_INT ul_binint2, 2, movzx eax, word [rax]

;; ============================================================================
;; ul_not_int(rdi = the text, esi = the base) -> rax = -1, always
;; What int() says, unless something more exact is pending already.  Base 0
;; is reported as the base the text's prefix chose, and as 0 when the digits
;; are good and the leading zero is what is wrong.  Neither the text nor its
;; repr goes past 200.
;; ============================================================================
UNI_BASE  equ 8
UNI_TEXT  equ 16
UNI_MOST  equ 200
UNI_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ul_not_int, UNI_FRAME
    push r12
    cmp qword [gs:ThreadState.current_exception], 0
    jne .done
    mov r12, rdi
    test esi, esi
    jnz .have_base
    mov rax, rdi
.space:
    movzx ecx, byte [rax]
    inc rax
    cmp ecx, ' '
    je .space
    lea edx, [rcx - 9]
    cmp edx, 4                  ; tab to carriage return
    jbe .space
    cmp ecx, '+'
    je .signed
    cmp ecx, '-'
    jne .prefix
.signed:
    movzx ecx, byte [rax]
    inc rax
.prefix:
    mov esi, 10
    cmp ecx, '0'
    jne .have_base
    movzx ecx, byte [rax]
    or ecx, 0x20
    mov eax, 16
    cmp ecx, 'x'
    cmove esi, eax
    mov eax, 8
    cmp ecx, 'o'
    cmove esi, eax
    mov eax, 2
    cmp ecx, 'b'
    cmove esi, eax
    cmp esi, 10
    jne .have_base
    call int_from_cstr_base     ; err: not a number in base 10 either
    mov esi, 10
    test rax, rax
    jz .have_base
    DECREF_V rax, rcx
    xor esi, esi
.have_base:
    mov [rbp - UNI_BASE], rsi
    mov rdi, r12
    call ap_strlen
    mov esi, UNI_MOST
    cmp rax, rsi
    cmovb rsi, rax
    mov rdi, r12
    xor edx, edx
    call ul_text
    ERR_NULL .done
    mov r12, rax
    mov rdi, rax
    call obj_repr               ; err: seen once the text is released
    xchg r12, rax
    mov rdi, rax
    call obj_decref
    test r12, r12
    jz .done
    ; Its first 200 characters: up to the lead byte of the one after.
    mov rsi, [r12 + PyStrObject.ob_size]
    xor edx, edx                ; the byte
    xor ecx, ecx                ; the characters before it
.count:
    cmp rdx, rsi
    jae .cut
    movzx eax, byte [r12 + PyStrObject.data + rdx]
    and eax, 0xc0
    cmp eax, 0x80
    je .next
    cmp ecx, UNI_MOST
    je .cut
    inc ecx
.next:
    inc rdx
    jmp .count
.cut:
    mov rdi, r12
    xor esi, esi
    call str_new_slice
    mov [rbp - UNI_TEXT], rax
    mov rdi, r12
    call obj_decref
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "invalid literal for int() with base %d: %S"
    mov rdx, [rbp - UNI_BASE]
    mov rcx, [rbp - UNI_TEXT]
    call exc_format
    mov rdi, [rbp - UNI_TEXT]
    call obj_decref
.done:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_not_int

;; ============================================================================
;; ul_int(rbx = the unpickler) -> rax = 0; INT: a decimal line, and "01" and
;;   "00" are how protocol 1 spells True and False
;; Fails: -1
;; ============================================================================
UIN_LINE  equ 8
UIN_LEN   equ 16
UIN_END   equ 24
UIN_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ul_int, UIN_FRAME
    UL_LINE 2, .fail
    mov [rbp - UIN_LINE], rax
    mov [rbp - UIN_LEN], rdx
    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbp - UIN_LINE]
    lea rsi, [rbp - UIN_END]
    xor edx, edx
    call strtol wrt ..plt
    mov rcx, [rbp - UIN_END]
    mov [rbp - UIN_END], rax
    movzx ecx, byte [rcx]
    test ecx, ecx
    jz .whole
    cmp ecx, 10
    jne .long
.whole:
    call __errno_location wrt ..plt
    cmp dword [rax], 0
    jne .long
    mov rdi, [rbp - UIN_END]
    cmp qword [rbp - UIN_LEN], 3
    jne .number
    cmp rdi, 1
    ja .number
    lea rax, [rel bool_true]
    lea rcx, [rel bool_false]
    cmovne rax, rcx
    jmp .push
.number:
    call val_from_i64
.push:
    mov rdi, rax
    leave
    jmp ul_push
.long:
    mov rdi, [rbp - UIN_LINE]
    xor esi, esi
    call int_from_cstr_base     ; err: any failure is worded the same
    test rax, rax
    jnz .push
    call pk_drop_exc
    SET_EXC exc_ValueError_type, "could not convert string to int"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_int

;; ul_long(rbx = the unpickler) -> rax = 0; LONG: digits and an L
;; Fails: -1
DEF_FUNC_LOCAL ul_long, 8       ; + 1 push = 16, 16-aligned
    push r12
    UL_LINE 2, .fail
    mov r12, rax
    cmp byte [rax + rdx - 2], 'L'
    jne .parse
    mov byte [rax + rdx - 2], 0
.parse:
    mov rdi, rax
    xor esi, esi
    call int_from_cstr_base
    test rax, rax
    jz .not_int
    mov rdi, rax
    pop r12
    leave
    jmp ul_push
.not_int:
    mov rdi, r12
    xor esi, esi
    call ul_not_int
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_long

;; ul_counted_long(rbx = the unpickler, edi = 1 or 4) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_counted_long, 8       ; + 1 push = 16, 16-aligned
    push r12
    call ul_read_size           ; err: rdx says
    test rdx, rdx
    js .fail
    movsxd r12, eax
    test r12, r12
    js .negative
    mov rdi, r12
    call ul_read
    ERR_NULL .fail
    mov rdi, rax
    mov rsi, r12
    mov rdx, -1
    mov ecx, 1
    call int_from_bytes_native
    mov rdi, rax
    pop r12
    leave
    jmp ul_push
.negative:
    UL_ERROR "LONG pickle has negative byte count"
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_counted_long

;; ul_long1(rbx = the unpickler) -> rax = 0; LONG1
;; Fails: -1
DEF_FUNC_LOCAL ul_long1
    mov edi, 1
    leave
    jmp ul_counted_long
END_FUNC ul_long1

;; ul_long4(rbx = the unpickler) -> rax = 0; LONG4
;; Fails: -1
DEF_FUNC_LOCAL ul_long4
    mov edi, 4
    leave
    jmp ul_counted_long
END_FUNC ul_long4

;; ul_binfloat(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_binfloat
    UL_READ 8, .fail
    mov rax, [rax]
    bswap rax
    movq xmm0, rax
    call float_from_f64
    mov rdi, rax
    leave
    jmp ul_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_binfloat

;; ul_not_float(rdi = the text, esi = whether it is a number, but too large)
;;   -> rax = -1, always, with the ValueError or the OverflowError
UNF_TEXT  equ 8
UNF_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ul_not_float, UNF_FRAME
    push r12
    mov r12d, esi
    mov [rbp - UNF_TEXT], rdi
    call ap_strlen
    mov esi, UNI_MOST
    cmp rax, rsi
    cmovb rsi, rax
    mov rdi, [rbp - UNF_TEXT]
    lea rdx, [rel ul_replace]
    call ul_text
    ERR_NULL .done
    mov rdx, rax
    mov [rbp - UNF_TEXT], rax
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "could not convert string to float: '%S'"
    test r12d, r12d
    jz .raise
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "value too large to convert to float: '%S'"
.raise:
    call exc_format
    mov rdi, [rbp - UNF_TEXT]
    call obj_decref
.done:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_not_float

;; ============================================================================
;; ul_float(rbx = the unpickler) -> rax = 0; FLOAT: what repr() writes
;; Fails: -1
;;
;; strtod() takes more than CPython's parser: leading space, hexadecimal, and
;; a NaN with something in brackets.
;; ============================================================================
UFL_END   equ 8
UFL_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ul_float, UFL_FRAME
    push r12
    UL_LINE 2, .fail
    mov r12, rax
    movzx ecx, byte [rax]
    cmp cl, '+'
    je .signed
    cmp cl, '-'
    jne .first
.signed:
    movzx ecx, byte [rax + 1]
    inc rax
.first:
    cmp cl, ' '
    jbe .not_float
    cmp cl, '0'
    jne .parse
    movzx ecx, byte [rax + 1]
    or ecx, 0x20
    cmp ecx, 'x'
    jne .parse
    ; "0" and then an x that is not part of it
    jmp .trailing
.parse:
    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, r12
    lea rsi, [rbp - UFL_END]
    call strtod_c
    mov rcx, [rbp - UFL_END]
    cmp rcx, r12
    je .not_float
    movq rdx, xmm0
    btr rdx, 63
    mov rax, 0x7ff0000000000000
    cmp rdx, rax
    jne .finite
    ; Infinity, from "inf" or from digits that are too many.
    push rcx
    push rcx
    call __errno_location wrt ..plt
    pop rcx
    pop rcx
    cmp dword [rax], 0
    jne .too_large
.finite:
    cmp byte [rcx - 1], ')'
    je .trailing
    movzx ecx, byte [rcx]
    test ecx, ecx
    jz .whole
    cmp ecx, 10
    jne .trailing
.whole:
    call float_from_f64
    mov rdi, rax
    pop r12
    leave
    jmp ul_push
.trailing:
    SET_EXC exc_ValueError_type, "could not convert string to float"
    jmp .fail
.not_float:
    xor esi, esi
    jmp .raise
.too_large:
    mov esi, 1
.raise:
    mov rdi, r12
    call ul_not_float
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_float

;; ############################################################################
;;                       TEXT AND BYTES
;; ############################################################################

;; ul_too_long(rdi = the exception, rsi = what exceeds) -> rax = -1, always
DEF_FUNC_LOCAL ul_too_long
    mov rdx, rsi
    mov rcx, 0x7fffffffffffffff
    CSTRING rsi, "%s exceeds system's maximum size of %d bytes"
    call exc_format
    mov rax, -1
    leave
    ret
END_FUNC ul_too_long

;; ============================================================================
;; ul_decode(rbx = the unpickler, rdi = an owned bytes) -> rax = 0; it is on the
;;   stack, as a str unless the encoding is 'bytes'
;; Fails: -1
;; What Python 2 pickled as a str.
;; ============================================================================
UDE_ARGS  equ 24
UDE_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ul_decode, UDE_FRAME
    push r12
    mov r12, rdi
    mov [rbp - UDE_ARGS], rdi
    mov rax, [rbx + PyUnpickler.encoding]
    test rax, rax
    jnz .given
    ; The default: ASCII, strictly.
    mov rcx, [r12 + PyBytesObject.ob_size]
    lea rsi, [r12 + PyBytesObject.data]
.ascii:
    dec rcx
    js .as_text
    cmp byte [rsi + rcx], 0
    jge .ascii
    lea rdi, [rel ul_ascii]
    call str_from_cstr_heap
    mov [rbx + PyUnpickler.encoding], rax
.given:
    cmp qword [rax + PyStrObject.ob_size], 5
    jne .decode
    cmp dword [rax + PyStrObject.data], "byte"
    jne .decode
    cmp byte [rax + PyStrObject.data + 4], 's'
    jne .decode
    mov rdi, r12
    pop r12
    leave
    jmp ul_push
.as_text:
    mov rdi, rsi
    mov rsi, [r12 + PyBytesObject.ob_size]
    call str_new_heap
    jmp .decoded
.decode:
    mov [rbp - UDE_ARGS + 8], rax
    mov rax, [rbx + PyUnpickler.errors]
    mov [rbp - UDE_ARGS + 16], rax
    lea rdi, [rbp - UDE_ARGS]
    mov esi, 2
    cmp rax, 1
    sbb esi, -1
    call _bytes_decode_impl     ; err: seen once the bytes are released
.decoded:
    xchg r12, rax
    mov rdi, rax
    call obj_decref
    mov rdi, r12
    test rdi, rdi
    jz .fail
    pop r12
    leave
    jmp ul_push
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_decode

;; ul_string(rbx = the unpickler) -> rax = 0; STRING: a Python 2 repr()
;; Fails: -1
DEF_FUNC_LOCAL ul_string
    UL_LINE 1, .fail
    lea rsi, [rdx - 1]          ; without the newline
    cmp rsi, 2
    jl .unquoted
    movzx ecx, byte [rax]
    cmp cl, [rax + rsi - 1]
    jne .unquoted
    cmp cl, "'"
    je .quoted
    cmp cl, '"'
    jne .unquoted
.quoted:
    lea rdi, [rax + 1]
    sub rsi, 2
    call ul_unescape
    ERR_NULL .fail
    mov rdi, rax
    leave
    jmp ul_decode
.unquoted:
    UL_ERROR "the STRING opcode argument must be quoted"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_string

;; ============================================================================
;; ul_unescape(rdi = text, rsi = its length) -> rax = the bytes that a bytes
;;   literal of that text is, owned
;; Fails: 0
;; ============================================================================
UUE_FN    equ 8
UUE_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ul_unescape, UUE_FRAME
    push r12
    mov rcx, rsi
    xor edx, edx
.scan:
    dec rcx
    js .scanned
    cmp byte [rdi + rcx], '\'
    jne .scan
    inc edx
.scanned:
    mov r12d, edx
    call bytes_from_data
    test r12d, r12d
    jz .done
    mov r12, rax
    lea rdi, [rel ul_codecs]
    call str_from_cstr_heap
    mov [rbp - UUE_FN], rax
    mov rdi, rax
    call pk_import              ; err: seen once the name is released
    mov rdi, [rbp - UUE_FN]
    mov [rbp - UUE_FN], rax
    call obj_decref
    cmp qword [rbp - UUE_FN], 0
    je .fail
    lea rdi, [rel ul_escape_decode]
    call str_from_cstr_heap
    mov rsi, rax
    mov rdi, [rbp - UUE_FN]
    mov [rbp - UUE_FN], rax
    push rdi
    push rdi
    call pk_getattr             ; err: it is our own module
    pop rdi
    pop rcx
    push rax
    push rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - UUE_FN]
    call obj_decref
    pop rax
    pop rcx
    test rax, rax
    jz .fail
    mov [rbp - UUE_FN], rax
    mov rdi, rax
    mov rsi, r12
    call pk_call1               ; err: seen once the function is released
    mov rdi, [rbp - UUE_FN]
    mov [rbp - UUE_FN], rax
    DECREF_V rdi, rcx
    mov rdi, r12
    call obj_decref
    ; (the bytes, how much was used)
    mov rdi, [rbp - UUE_FN]
    test rdi, rdi
    jz .null
    mov rax, [rdi + PyTupleObject.ob_item]
    mov r12, [rax]
    INCREF r12
    call obj_decref
    mov rax, r12
.done:
    pop r12
    leave
    ret
.fail:
    mov rdi, r12
    call obj_decref
.null:
    RET_NULL
    pop r12
    leave
    ret
END_FUNC ul_unescape

;; ul_counted_string(rbx = the unpickler, edi = 1 or 4) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_counted_string, 8     ; + 1 push = 16, 16-aligned
    push r12
    call ul_read_size           ; err: rdx says
    test rdx, rdx
    js .fail
    mov r12, rax
    mov rdi, rax
    call ul_read
    ERR_NULL .fail
    mov rdi, rax
    mov rsi, r12
    call bytes_from_data
    mov rdi, rax
    pop r12
    leave
    jmp ul_decode
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_counted_string

;; ul_binstring1(rbx = the unpickler) -> rax = 0; SHORT_BINSTRING
;; Fails: -1
DEF_FUNC_LOCAL ul_binstring1
    mov edi, 1
    leave
    jmp ul_counted_string
END_FUNC ul_binstring1

;; ul_binstring4(rbx = the unpickler) -> rax = 0; BINSTRING
;; Fails: -1
DEF_FUNC_LOCAL ul_binstring4
    mov edi, 4
    leave
    jmp ul_counted_string
END_FUNC ul_binstring4

;; ============================================================================
;; ul_read_bytes(rbx = the unpickler, rdi = n) -> rax = a bytes of the next n
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL ul_read_bytes, 8 ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    mov rax, [rbx + PyUnpickler.in_len]
    sub rax, [rbx + PyUnpickler.in_pos]
    cmp rdi, rax
    jg .file
    mov rsi, rdi
    mov rdi, [rbx + PyUnpickler.in]
    add rdi, [rbx + PyUnpickler.in_pos]
    add [rbx + PyUnpickler.in_pos], rsi
    call bytes_from_data
    pop r12
    leave
    ret
.file:
    ; The length is the pickle's word.  Past any memory it is refused, and
    ; with nothing to read from it is already wrong.
    call mem_fits
    ERR_NULL .fail
    cmp qword [rbx + PyUnpickler.read], 0
    je .truncated
    mov rdi, r12
    call bytes_new
    xchg r12, rax
    lea rdi, [r12 + PyBytesObject.data]
    mov rsi, rax
    call ul_read_into
    ERR_M1 .fail_bytes
    mov rax, r12
    pop r12
    leave
    ret
.truncated:
    call ul_truncated
    jmp .fail
.fail_bytes:
    mov rdi, r12
    call obj_decref
.fail:
    RET_NULL
    pop r12
    leave
    ret
END_FUNC ul_read_bytes

;; ul_counted_bytes(rbx = the unpickler, edi = 1, 4 or 8) -> rax = 0
;; Fails: -1
UCB_HEAD equ 33                 ; what CPython's bytes adds to its contents
DEF_FUNC_LOCAL ul_counted_bytes
    call ul_read_size           ; err: rdx says
    test rdx, rdx
    js .fail
    test rax, rax
    js .too_long
    mov rcx, 0x7fffffffffffffff - UCB_HEAD
    cmp rax, rcx
    ja .too_large
    mov rdi, rax
    call ul_read_bytes
    ERR_NULL .fail
    mov rdi, rax
    leave
    jmp ul_push
.too_large:
    FAIL exc_OverflowError_type, "byte string is too large", .fail
.too_long:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "BINBYTES"
    call ul_too_long
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_counted_bytes

;; ul_binbytes1(rbx = the unpickler) -> rax = 0; SHORT_BINBYTES
;; Fails: -1
DEF_FUNC_LOCAL ul_binbytes1
    mov edi, 1
    leave
    jmp ul_counted_bytes
END_FUNC ul_binbytes1

;; ul_binbytes4(rbx = the unpickler) -> rax = 0; BINBYTES
;; Fails: -1
DEF_FUNC_LOCAL ul_binbytes4
    mov edi, 4
    leave
    jmp ul_counted_bytes
END_FUNC ul_binbytes4

;; ul_binbytes8(rbx = the unpickler) -> rax = 0; BINBYTES8
;; Fails: -1
DEF_FUNC_LOCAL ul_binbytes8
    mov edi, 8
    leave
    jmp ul_counted_bytes
END_FUNC ul_binbytes8

;; ul_bytearray8(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_bytearray8, 8 ; + 1 push = 16, 16-aligned
    push r12
    mov edi, 8
    call ul_read_size           ; err: rdx says
    test rdx, rdx
    js .fail
    test rax, rax
    js .too_long
    mov rdi, rax
    call ul_read_bytes
    ERR_NULL .fail
    mov r12, rax
    lea rdi, [rax + PyBytesObject.data]
    mov rsi, [rax + PyBytesObject.ob_size]
    call bytearray_new          ; err: seen once the bytes are released
    xchg r12, rax
    mov rdi, rax
    call obj_decref
    test r12, r12
    jz .fail
    mov rdi, r12
    pop r12
    leave
    jmp ul_push
.too_long:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "BYTEARRAY8"
    call ul_too_long
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_bytearray8

;; ul_next_buffer(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_next_buffer
    mov rdi, [rbx + PyUnpickler.buffers]
    test rdi, rdi
    jz .not_given
    call call_iternext
    ERR_PENDING .fail
    test rax, rax
    jz .too_few
    mov rdi, rax
    leave
    jmp ul_push
.not_given:
    UL_ERROR "pickle stream refers to out-of-band data but no *buffers* argument was given"
    leave
    ret
.too_few:
    UL_ERROR "not enough out-of-band buffers"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_next_buffer

;; ul_readonly_buffer(rbx = the unpickler) -> rax = 0; what is on top of the
;;   stack is a read-only view of what was
;; Fails: -1
DEF_FUNC_LOCAL ul_readonly_buffer
    UL_TOP rdi, .fail
    call memoryview_from_object
    ERR_NULL .fail
    mov rdi, rax
    cmp qword [rax + PyMemoryViewObject.mv_readonly], 0
    jne .drop
    mov qword [rax + PyMemoryViewObject.mv_readonly], 1
    mov rcx, [rbx + PyUnpickler.sp]
    mov rdx, [rbx + PyUnpickler.stack]
    xchg rdi, [rdx + rcx*8 - 8]
.drop:
    DECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_readonly_buffer

;; ============================================================================
;; ul_unicode(rbx = the unpickler) -> rax = 0; UNICODE: raw-unicode-escape
;; Fails: -1
;;
;; Every byte is a code point but for \uXXXX and \UXXXXXXXX, where the
;; backslash is not itself escaped by one before it.
;; ============================================================================
UUN_LINE  equ 8
UUN_LEN   equ 16
UUN_BUF   equ 24
UUN_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ul_unicode, UUN_FRAME
    UL_LINE 1, .fail
    dec rdx
    mov [rbp - UUN_LINE], rax
    mov [rbp - UUN_LEN], rdx
    lea rdi, [rdx + rdx + 1]    ; a byte is two bytes of UTF-8 at most
    extern ap_malloc
    call ap_malloc
    mov [rbp - UUN_BUF], rax
    mov rdi, rax
    mov rsi, [rbp - UUN_LINE]
    mov rdx, rsi
    add rdx, [rbp - UUN_LEN]
.next:
    cmp rsi, rdx
    jae .ended
    movzx eax, byte [rsi]
    inc rsi
    cmp al, '\'
    je .backslash
.one:
    test al, al
    js .two
    mov [rdi], al
    inc rdi
    jmp .next
.two:
    mov ecx, eax
    shr ecx, 6
    or ecx, 0xc0
    mov [rdi], cl
    and al, 0x3f
    or al, 0x80
    mov [rdi + 1], al
    add rdi, 2
    jmp .next

.backslash:
    ; It and whatever follows are themselves, unless that is a u or a U.
    mov [rdi], al
    inc rdi
    cmp rsi, rdx
    jae .ended
    movzx eax, byte [rsi]
    inc rsi
    mov ecx, 4
    cmp al, 'u'
    je .escape
    mov ecx, 8
    cmp al, 'U'
    jne .one
.escape:
    dec rdi                     ; the backslash goes after all
    mov r10, rsi
    xor r8d, r8d
.digit:
    cmp rsi, rdx
    jae .bad_escape
    movzx eax, byte [rsi]
    lea r9d, [rax - '0']
    cmp r9d, 10
    jb .value
    or eax, 0x20
    lea r9d, [rax - 'a' + 10]
    cmp r9d, 10
    jb .bad_escape
    cmp r9d, 16
    jae .bad_escape
.value:
    inc rsi
    shl r8d, 4
    or r8d, r9d
    dec ecx
    jnz .digit
    mov eax, r8d
    cmp eax, 0x80
    jb .one
    cmp eax, 0x800
    jae .wide
    mov ecx, eax
    shr ecx, 6
    or ecx, 0xc0
    mov [rdi], cl
    and al, 0x3f
    or al, 0x80
    mov [rdi + 1], al
    add rdi, 2
    jmp .next
.wide:
    cmp eax, 0x10ffff
    ja .bad_escape
    mov ecx, eax
    cmp eax, 0x10000
    jae .astral
    shr ecx, 12
    or ecx, 0xe0
    mov [rdi], cl
    inc rdi
    jmp .last_two
.astral:
    shr ecx, 18
    or ecx, 0xf0
    mov [rdi], cl
    mov ecx, eax
    shr ecx, 12
    and ecx, 0x3f
    or ecx, 0x80
    mov [rdi + 1], cl
    add rdi, 2
.last_two:
    mov ecx, eax
    shr ecx, 6
    and ecx, 0x3f
    or ecx, 0x80
    mov [rdi], cl
    and al, 0x3f
    or al, 0x80
    mov [rdi + 1], al
    add rdi, 2
    jmp .next

.ended:
    mov rsi, rdi
    mov rdi, [rbp - UUN_BUF]
    sub rsi, rdi
    call str_new_heap
    mov rdi, [rbp - UUN_BUF]
    mov [rbp - UUN_BUF], rax
    call ap_free
    mov rdi, [rbp - UUN_BUF]
    leave
    jmp ul_push

.bad_escape:
    ; Rare enough for the codec itself to say what is wrong with it.
    mov rdi, [rbp - UUN_BUF]
    call ap_free
    mov rdi, [rbp - UUN_LINE]
    mov rsi, [rbp - UUN_LEN]
    lea rdx, [rel ul_raw_escape]
    xor ecx, ecx
    call ul_decode_as
    ERR_NULL .fail
    mov rdi, rax
    leave
    jmp ul_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_unicode

;; ============================================================================
;; ul_decode_as(rdi = data, rsi = its length, rdx = an encoding, rcx = an error
;;              handler or 0, both C strings) -> rax = the str, owned
;; Fails: 0
;; ============================================================================
UDA_ARGS  equ 24                ; the bytes, the encoding, the errors
UDA_ERR   equ 32
UDA_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ul_decode_as, UDA_FRAME
    push r12
    mov [rbp - UDA_ARGS + 8], rdx
    mov [rbp - UDA_ERR], rcx
    call bytes_from_data
    mov [rbp - UDA_ARGS], rax
    mov rdi, [rbp - UDA_ARGS + 8]
    call str_from_cstr_heap
    mov [rbp - UDA_ARGS + 8], rax
    mov qword [rbp - UDA_ARGS + 16], 0
    mov rdi, [rbp - UDA_ERR]
    mov esi, 2
    test rdi, rdi
    jz .call
    call str_from_cstr_heap
    mov [rbp - UDA_ARGS + 16], rax
    mov esi, 3
.call:
    lea rdi, [rbp - UDA_ARGS]
    call _bytes_decode_impl     ; err: returned once the arguments are released
    mov r12, rax
    mov rdi, [rbp - UDA_ARGS]
    call obj_decref
    mov rdi, [rbp - UDA_ARGS + 8]
    call obj_decref
    mov rdi, [rbp - UDA_ARGS + 16]
    call obj_decref             ; which takes 0
    mov rax, r12
    pop r12
    leave
    ret
END_FUNC ul_decode_as

;; ul_text(rdi = UTF-8, rsi = its length, rdx = an error handler or 0)
;;   -> rax = a str, owned
;; Fails: 0
DEF_FUNC ul_text, 8       ; + 3 pushes = 32, 16-aligned
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    call bytes_utf8_check
    cmp rax, -1
    jne .not_valid
    mov rdi, r12
    mov rsi, r13
    call str_new_heap
    jmp .done
.not_valid:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rel ul_utf8]
    mov rcx, r14
    call ul_decode_as           ; err: passed on
.done:
    pop r14
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_text

;; ul_counted_unicode(rbx = the unpickler, edi = 1, 4 or 8) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_counted_unicode, 8    ; + 1 push = 16, 16-aligned
    push r12
    call ul_read_size           ; err: rdx says
    test rdx, rdx
    js .fail
    test rax, rax
    js .too_long
    mov r12, rax
    mov rdi, rax
    call ul_read
    ERR_NULL .fail
    mov rdi, rax
    mov rsi, r12
    lea rdx, [rel ul_surrogatepass]
    call ul_text
    ERR_NULL .fail
    mov rdi, rax
    pop r12
    leave
    jmp ul_push
.too_long:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "BINUNICODE"
    call ul_too_long
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_counted_unicode

;; ul_unicode1(rbx = the unpickler) -> rax = 0; SHORT_BINUNICODE
;; Fails: -1
DEF_FUNC_LOCAL ul_unicode1
    mov edi, 1
    leave
    jmp ul_counted_unicode
END_FUNC ul_unicode1

;; ul_unicode4(rbx = the unpickler) -> rax = 0; BINUNICODE
;; Fails: -1
DEF_FUNC_LOCAL ul_unicode4
    mov edi, 4
    leave
    jmp ul_counted_unicode
END_FUNC ul_unicode4

;; ul_unicode8(rbx = the unpickler) -> rax = 0; BINUNICODE8
;; Fails: -1
DEF_FUNC_LOCAL ul_unicode8
    mov edi, 8
    leave
    jmp ul_counted_unicode
END_FUNC ul_unicode8

;; ############################################################################
;;                       CONTAINERS
;; ############################################################################

;; ul_tuple_n(rbx = the unpickler, rdi = how many) -> rax = 0; the top that many
;;   are a tuple
;; Fails: -1
DEF_FUNC_LOCAL ul_tuple_n
    mov rax, [rbx + PyUnpickler.sp]
    sub rax, rdi
    mov rdi, rax
    call ul_pop_tuple
    ERR_NULL .fail
    mov rdi, rax
    leave
    jmp ul_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_tuple_n

%macro UL_TUPLE 2               ; %1 = name, %2 = how many
DEF_FUNC_LOCAL %1
    mov edi, %2
    leave
    jmp ul_tuple_n
END_FUNC %1
%endmacro
UL_TUPLE ul_tuple0, 0
UL_TUPLE ul_tuple1, 1
UL_TUPLE ul_tuple2, 2
UL_TUPLE ul_tuple3, 3

;; ul_tuple(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_tuple
    call ul_marker
    ERR_M1 .fail
    mov rdi, rax
    call ul_pop_tuple
    ERR_NULL .fail
    mov rdi, rax
    leave
    jmp ul_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_tuple

;; ul_empty_list(rbx = the unpickler) -> rax = 0; EMPTY_LIST
DEF_FUNC_LOCAL ul_empty_list
    xor edi, edi
    call list_new
    mov rdi, rax
    leave
    jmp ul_push
END_FUNC ul_empty_list

;; ul_empty_dict(rbx = the unpickler) -> rax = 0; EMPTY_DICT
DEF_FUNC_LOCAL ul_empty_dict
    call dict_new
    mov rdi, rax
    leave
    jmp ul_push
END_FUNC ul_empty_dict

;; ul_empty_set(rbx = the unpickler) -> rax = 0; EMPTY_SET
DEF_FUNC_LOCAL ul_empty_set
    call set_new
    mov rdi, rax
    leave
    jmp ul_push
END_FUNC ul_empty_set

;; ul_list(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_list
    call ul_marker
    ERR_M1 .fail
    mov rdi, rax
    call ul_pop_list
    mov rdi, rax
    leave
    jmp ul_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_list

;; ============================================================================
;; ul_fill(rbx = the unpickler, rdi = an exact dict or anything with a
;;         __setitem__, rsi = a position) -> rax = 0; the pairs on the stack
;;   from there up are in it, and still on the stack
;; Fails: -1
;; ============================================================================
UFI_OBJ   equ 8
UFI_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ul_fill, UFI_FRAME
    push r12
    mov [rbp - UFI_OBJ], rdi
    mov r12, rsi
.pair:
    lea rax, [r12 + 2]
    cmp rax, [rbx + PyUnpickler.sp]
    jg .ok
    mov rcx, [rbx + PyUnpickler.stack]
    mov rsi, [rcx + r12*8]
    mov rdx, [rcx + r12*8 + 8]
    mov r12, rax
    mov rdi, [rbp - UFI_OBJ]
    V_TEST_PTR rdi, rax
    ja .generic
    IS_OBJ_TYPE rdi, dict_type
    jne .generic
    call dict_set
    ERR_M1 .fail
    jmp .pair
.generic:
    call pk_set_item
    ERR_M1 .fail
    jmp .pair
.ok:
    xor eax, eax
    pop r12
    leave
    ret
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_fill

;; ul_dict(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_dict, 0       ; + 2 pushes = 16, 16-aligned
    push r12
    push r13
    call ul_marker
    ERR_M1 .fail
    mov r12, rax
    mov rcx, [rbx + PyUnpickler.sp]
    sub rcx, rax
    test ecx, 1
    jnz .odd
    call dict_new
    mov r13, rax
    mov rdi, rax
    mov rsi, r12
    call ul_fill
    ERR_M1 .fail_dict
    mov rdi, r12
    call ul_clear_to
    mov rdi, r13
    pop r13
    pop r12
    leave
    jmp ul_push
.odd:
    UL_ERROR "odd number of items for DICT"
    jmp .fail
.fail_dict:
    mov rdi, r13
    call obj_decref
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_dict

;; ul_frozenset(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_frozenset, 0  ; + 2 pushes = 16, 16-aligned
    push r12
    push r13
    call ul_marker
    ERR_M1 .fail
    mov rdi, rax
    call ul_pop_tuple
    ERR_NULL .fail
    mov r12, rax
    lea rdi, [rel frozenset_type]
    call set_new_of_type
    mov r13, rax
    mov rdi, rax
    mov rsi, r12
    xor edx, edx
    call set_update_from_seq    ; err: seen once the items are released
    xchg r12, rax
    mov rdi, rax
    call obj_decref
    mov rdi, r13
    test r12, r12
    js .fail_set
    pop r13
    pop r12
    leave
    jmp ul_push
.fail_set:
    call obj_decref
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_frozenset

;; ============================================================================
;; ul_call_each(rbx = the unpickler, rdi = an owned callable, rsi = a position)
;;   -> rax = 0; it has been called with each thing on the stack from there up,
;;   which is gone
;; Fails: -1
;; ============================================================================
UCE_FN    equ 8
UCE_POS   equ 16
UCE_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ul_call_each, UCE_FRAME
    push r12
    mov [rbp - UCE_FN], rdi
    mov [rbp - UCE_POS], rsi
    mov r12, rsi
.next:
    cmp r12, [rbx + PyUnpickler.sp]
    jge .ok
    mov rax, [rbx + PyUnpickler.stack]
    mov rsi, [rax + r12*8]
    inc r12
    mov rdi, [rbp - UCE_FN]
    call pk_call1
    ERR_NULL .fail
    DECREF_V rax, rcx
    jmp .next
.ok:
    xor r12d, r12d
.release:
    mov rdi, [rbp - UCE_POS]
    call ul_clear_to
    mov rdi, [rbp - UCE_FN]
    DECREF_V rdi, rcx
    mov rax, r12
    pop r12
    leave
    ret
.fail:
    mov r12, -1
    jmp .release
END_FUNC ul_call_each

;; UL_BELOW label -- rdi = a position; on to the next line with r12 = it and
;; r13 = what is just below, or to the label with the stack's own complaint
%macro UL_BELOW 1
    cmp rdi, [rbx + PyUnpickler.sp]
    jg %%under
    cmp rdi, [rbx + PyUnpickler.fence]
    jg %%some
%%under:
    call ul_underflow
    jmp %1
%%some:
    mov r12, rdi
    mov rax, [rbx + PyUnpickler.stack]
    mov r13, [rax + rdi*8 - 8]
%endmacro

;; ============================================================================
;; ul_do_append(rbx = the unpickler, rdi = a position) -> rax = 0; what is on
;;   the stack from there up is appended to what is just below
;; Fails: -1
;; ============================================================================
UDO_FN    equ 8
UDO_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ul_do_append, UDO_FRAME
    push r12
    push r13
    UL_BELOW .fail
    cmp r12, [rbx + PyUnpickler.sp]
    je .ok
    V_TEST_PTR r13, rax
    ja .extend
    IS_OBJ_TYPE r13, list_type
    jne .extend
    mov rdx, [rbx + PyUnpickler.sp]
    sub rdx, r12
    cmp rdx, 1
    je .one
    mov rdi, r13
    mov rax, [rbx + PyUnpickler.stack]
    lea rsi, [rax + r12*8]
    call list_extend_from_array
    ERR_M1 .fail
    mov rdi, r12
    call ul_clear_to
    jmp .ok
.one:
    call ul_pop
    ERR_NULL .fail
    mov r12, rax
    mov rdi, r13
    mov rsi, rax
    call list_append_steal
    ERR_M1 .fail_item
.ok:
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
.fail_item:
    DECREF_V r12, rcx
    jmp .fail

.extend:
    mov rdi, r13
    mov rsi, [rel PKN(extend)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .append
    mov [rbp - UDO_FN], rax
    mov rdi, r12
    call ul_pop_list
    mov r13, rax
    mov rdi, [rbp - UDO_FN]
    mov rsi, rax
    call pk_call1               ; err: seen once the function is released
    mov r12, rax
    mov rdi, r13
    call obj_decref
    mov rdi, [rbp - UDO_FN]
    DECREF_V rdi, rcx
    test r12, r12
    jz .fail
    DECREF_V r12, rcx
    jmp .ok
.append:
    ; PEP 307 asks for both methods; an object may still have only this one.
    mov rdi, r13
    mov rsi, [rel PKN(append)]
    call pk_getattr
    ERR_NULL .fail
    mov rdi, rax
    mov rsi, r12
    pop r13
    pop r12
    leave
    jmp ul_call_each
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_do_append

;; ul_append(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_append
    mov rdi, [rbx + PyUnpickler.sp]
    dec rdi
    leave
    jmp ul_do_append
END_FUNC ul_append

;; ul_appends(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_appends
    call ul_marker
    ERR_M1 .fail
    mov rdi, rax
    leave
    jmp ul_do_append
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_appends

;; ul_do_setitems(rbx = the unpickler, rdi = a position) -> rax = 0; the pairs on
;;   the stack from there up are put into what is just below
;; Fails: -1
DEF_FUNC_LOCAL ul_do_setitems, 0        ; + 2 pushes = 16, 16-aligned
    push r12
    push r13
    UL_BELOW .fail
    mov rax, [rbx + PyUnpickler.sp]
    sub rax, r12
    test eax, 1
    jnz .odd
    mov rdi, r13
    mov rsi, r12
    call ul_fill                ; err: returned once the pairs are gone
    mov r13, rax
    mov rdi, r12
    call ul_clear_to
    mov rax, r13
    pop r13
    pop r12
    leave
    ret
.odd:
    UL_ERROR "odd number of items for SETITEMS"
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_do_setitems

;; ul_setitem(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_setitem
    mov rdi, [rbx + PyUnpickler.sp]
    sub rdi, 2
    leave
    jmp ul_do_setitems
END_FUNC ul_setitem

;; ul_setitems(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_setitems
    call ul_marker
    ERR_M1 .fail
    mov rdi, rax
    leave
    jmp ul_do_setitems
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_setitems

;; ul_additems(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_additems, 0   ; + 2 pushes = 16, 16-aligned
    push r12
    push r13
    call ul_marker
    ERR_M1 .fail
    mov rdi, rax
    UL_BELOW .fail
    cmp r12, [rbx + PyUnpickler.sp]
    je .ok
    V_TEST_PTR r13, rax
    ja .add
    mov rdi, [r13 + PyObject.ob_type]
    lea rsi, [rel set_type]
    call type_is_subtype
    test eax, eax
    jz .add
    mov rdi, r12
    call ul_pop_tuple
    ERR_NULL .fail
    mov r12, rax
    mov rdi, r13
    mov rsi, rax
    xor edx, edx
    call set_update_from_seq    ; err: returned once the items are released
    mov r13, rax
    mov rdi, r12
    call obj_decref
    mov rax, r13
    pop r13
    pop r12
    leave
    ret
.add:
    mov rdi, r13
    mov rsi, [rel PKN(add)]
    call pk_getattr
    ERR_NULL .fail
    mov rdi, rax
    mov rsi, r12
    pop r13
    pop r12
    leave
    jmp ul_call_each
.ok:
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_additems

;; ############################################################################
;;                       GLOBALS AND CALLS
;; ############################################################################

;; ============================================================================
;; ul_global_named(rbx = the unpickler, rdi = a module's name, rsi = a name in
;;                 it) -> rax = what self.find_class gives, owned
;; Fails: 0
;; ============================================================================
UGN_MOD   equ 8
UGN_NAME  equ 16
UGN_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ul_global_named, UGN_FRAME
    push r12
    IS_OBJ_TYPE rbx, unpickler_type
    jne .method
    pop r12
    leave
    jmp ul_find_class
.method:
    mov [rbp - UGN_MOD], rdi
    mov [rbp - UGN_NAME], rsi
    mov rdi, rbx
    mov rsi, [rel PKN(find_class)]
    call pk_getattr
    ERR_NULL .done
    mov r12, rax
    mov rdi, rax
    mov rsi, [rbp - UGN_MOD]
    mov rdx, [rbp - UGN_NAME]
    call pk_call2               ; err: returned once the method is released
    xchg r12, rax
    DECREF_V rax, rcx
    mov rax, r12
.done:
    pop r12
    leave
    ret
END_FUNC ul_global_named

;; ============================================================================
;; ul_new_names(rbx = the unpickler, rdi, rsi = two slots, a module's name and a
;;              global's, owned) -> rax = 0; both hold what Python 3 calls them
;; Fails: -1
;; ============================================================================
UNN_MOD   equ 8
UNN_NAME  equ 16
UNN_KEY   equ 24
UNN_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ul_new_names, UNN_FRAME
    push r12
    mov [rbp - UNN_MOD], rdi
    mov [rbp - UNN_NAME], rsi
    mov rdi, [rdi]
    mov rsi, [rsi]
    call pk_pair
    mov [rbp - UNN_KEY], rax
    LOAD_PKS rdi, name_2to3
    mov rsi, rax
    call dict_get               ; err: seen once the key is released
    mov r12, rax
    mov rdi, [rbp - UNN_KEY]
    call obj_decref
    test r12, r12
    jz .by_module
    V_TEST_PTR r12, rax
    ja .not_pair
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .not_pair
    cmp qword [r12 + PyTupleObject.ob_size], 2
    jne .not_pair
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdx, [rax]
    mov rcx, [rax + 8]
    V_TEST_PTR rdx, rax
    ja .not_strs
    V_TEST_PTR rcx, rax
    ja .not_strs
    mov rax, [rdx + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rsi, .not_strs
    mov rax, [rcx + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rsi, .not_strs
    INCREF rdx
    INCREF rcx
    mov rax, [rbp - UNN_MOD]
    mov rdi, [rax]
    mov [rax], rdx
    mov rax, [rbp - UNN_NAME]
    mov rdx, [rax]
    mov [rax], rcx
    mov [rbp - UNN_KEY], rdx
    DECREF_V rdi, rcx
    mov rdi, [rbp - UNN_KEY]
    DECREF_V rdi, rcx
    jmp .ok

.by_module:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    LOAD_PKS rdi, import_2to3
    mov rsi, [rbp - UNN_MOD]
    mov rsi, [rsi]
    call dict_get
    ERR_PENDING .fail
    test rax, rax
    jz .done
    mov r12, rax
    V_TEST_PTR r12, rcx
    ja .not_str
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rsi, .not_str
    INCREF r12
    mov rax, [rbp - UNN_MOD]
    mov rdi, [rax]
    mov [rax], r12
    DECREF_V rdi, rcx
.ok:
    DECREF_V r12, rcx
.done:
    xor eax, eax
    pop r12
    leave
    ret

.not_pair:
    CSTRING rsi, "_compat_pickle.NAME_MAPPING values should be 2-tuples, not %T"
    mov rdx, r12
    jmp .raise
.not_strs:
    CSTRING rsi, "_compat_pickle.NAME_MAPPING values should be pairs of str, not (%T, %T)"
    jmp .raise
.not_str:
    CSTRING rsi, "_compat_pickle.IMPORT_MAPPING values should be strings, not %T"
    mov rdx, r12
.raise:
    lea rdi, [rel exc_RuntimeError_type]
    call exc_format
    DECREF_V r12, rcx
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_new_names

;; ============================================================================
;; ul_find_class(rbx = the unpickler, rdi = a module's name, rsi = a name in it)
;;   -> rax = the object, owned
;; Fails: 0
;; ============================================================================
ULF_MOD   equ 8
ULF_NAME  equ 16
ULF_MODULE equ 24
ULF_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC ul_find_class, ULF_FRAME
    push r12
    mov [rbp - ULF_MOD], rdi
    mov [rbp - ULF_NAME], rsi
    xor r12d, r12d              ; the answer
    INCREF_V rdi, rax
    INCREF_V rsi, rax
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel ul_audit]
    call audit_emit_cstr2
    ERR_M1 .release
    cmp dword [rbx + PyUnpickler.proto], 3
    jge .names
    cmp dword [rbx + PyUnpickler.fix_imports], 0
    je .names
    lea rdi, [rbp - ULF_MOD]
    lea rsi, [rbp - ULF_NAME]
    call ul_new_names
    ERR_M1 .release
.names:
    mov rdi, [rbp - ULF_MOD]
    call pk_import
    ERR_NULL .release
    mov [rbp - ULF_MODULE], rax
    mov rdx, [rbp - ULF_NAME]
    V_TEST_PTR rdx, rcx
    ja .name_not_str
    mov rcx, [rdx + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rsi, .name_not_str
    cmp dword [rbx + PyUnpickler.proto], 4
    jge .dotted
    mov rdi, rax
    mov rsi, [rbp - ULF_NAME]
    call obj_getattr_opt
    ERR_PENDING .release_module
    mov r12, rax
    jmp .looked
.dotted:
    mov rdi, rax
    mov rsi, [rbp - ULF_NAME]
    call pk_split_path
    ERR_NULL .release_module
    push rax
    push rax
    mov rdi, [rbp - ULF_MODULE]
    mov rsi, rax
    call pk_deep_attribute      ; err: seen once the path is released
    mov r12, rax
    pop rdi
    pop rcx
    push rdx
    push rdx
    call obj_decref
    pop rdi
    pop rcx
    XDECREF_V rdi, rcx
    test r12, r12
    jnz .release_module
    cmp qword [gs:ThreadState.current_exception], 0
    jne .release_module
.looked:
    test r12, r12
    jnz .release_module
    lea rdi, [rel exc_AttributeError_type]
    CSTRING rsi, "Can't get attribute %R on %R"
    mov rdx, [rbp - ULF_NAME]
    mov rcx, [rbp - ULF_MODULE]
    call exc_format
    jmp .release_module
.name_not_str:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "attribute name must be string, not '%T'"
    call exc_format
.release_module:
    mov rdi, [rbp - ULF_MODULE]
    DECREF_V rdi, rcx
.release:
    mov rdi, [rbp - ULF_MOD]
    DECREF_V rdi, rcx
    mov rdi, [rbp - ULF_NAME]
    DECREF_V rdi, rcx
    mov rax, r12
    pop r12
    leave
    ret
END_FUNC ul_find_class

;; ul_ascii_line(rbx = the unpickler, edi = the least length) -> rax = a line
;;   without its newline, as a str, owned
;; Fails: 0
DEF_FUNC_LOCAL ul_ascii_line, 8 ; + 1 push = 16, 16-aligned
    push r12
    mov r12d, edi
    UL_LINE r12, .fail
    mov rdi, rax
    lea rsi, [rdx - 1]
    mov rcx, rsi
.check:
    dec rcx
    js .ascii
    cmp byte [rdi + rcx], 0
    jge .check
    lea rdx, [rel ul_ascii]
    xor ecx, ecx
    call ul_decode_as           ; err: not ASCII, and the codec says where
    pop r12
    leave
    ret
.ascii:
    call str_new_heap
    pop r12
    leave
    ret
.fail:
    RET_NULL
    pop r12
    leave
    ret
END_FUNC ul_ascii_line

;; ul_utf8_line(rbx = the unpickler) -> rax = as ul_ascii_line, of at least 2
;; Fails: 0
DEF_FUNC_LOCAL ul_utf8_line
    UL_LINE 2, .fail
    mov rdi, rax
    lea rsi, [rdx - 1]
    xor edx, edx
    leave
    jmp ul_text
.fail:
    RET_NULL
    leave
    ret
END_FUNC ul_utf8_line

;; ul_global(rbx = the unpickler) -> rax = 0; GLOBAL: two lines
;; Fails: -1
DEF_FUNC_LOCAL ul_global, 0     ; + 2 pushes = 16, 16-aligned
    push r12
    push r13
    call ul_utf8_line
    ERR_NULL .fail
    mov r12, rax
    call ul_utf8_line
    ERR_NULL .fail_module
    mov r13, rax
    mov rdi, r12
    mov rsi, rax
    call ul_global_named        ; err: seen once the name is released
    xchg r13, rax
    mov rdi, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    test r13, r13
    jz .fail
    mov rdi, r13
    pop r13
    pop r12
    leave
    jmp ul_push
.fail_module:
    mov rdi, r12
    call obj_decref
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_global

;; ul_stack_global(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_stack_global, 0       ; + 2 pushes = 16, 16-aligned
    push r12
    push r13
    call ul_pop
    ERR_NULL .fail
    mov r12, rax                ; the name
    call ul_pop
    ERR_NULL .fail_name
    mov r13, rax                ; the module's
    V_TEST_PTR r12, rax
    ja .not_str
    V_TEST_PTR r13, rax
    ja .not_str
    IS_OBJ_TYPE r12, str_type
    jne .not_str
    IS_OBJ_TYPE r13, str_type
    jne .not_str
    mov rdi, r13
    mov rsi, r12
    call ul_global_named        ; err: seen once the names are released
    xchg r13, rax
    mov rdi, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    test r13, r13
    jz .fail
    mov rdi, r13
    pop r13
    pop r12
    leave
    jmp ul_push
.not_str:
    UL_ERROR "STACK_GLOBAL requires str"
    DECREF_V r13, rcx
.fail_name:
    DECREF_V r12, rcx
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_stack_global

;; ============================================================================
;; ul_extension(rbx = the unpickler, edi = 1, 2 or 4) -> rax = 0; EXT: a number
;;   that copyreg.add_extension gave a global
;; Fails: -1
;; ============================================================================
ULE_CODE  equ 8
ULE_KEY   equ 16
ULE_PAIR  equ 24
ULE_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ul_extension, ULE_FRAME
    push r12
    mov r12d, edi
    call ul_read
    ERR_NULL .fail
    movzx edi, byte [rax]
    cmp r12d, 1
    je .code
    movzx edi, word [rax]
    cmp r12d, 2
    je .code
    movsxd rdi, dword [rax]
.code:
    test rdi, rdi
    jle .bad_code
    mov [rbp - ULE_CODE], rdi
    call val_from_i64
    mov [rbp - ULE_KEY], rax    ; an immediate: 31 bits
    LOAD_PKS rdi, ext_cache
    mov rsi, rax
    call dict_get
    ERR_PENDING .fail
    test rax, rax
    jnz .push
    LOAD_PKS rdi, inverted
    mov rsi, [rbp - ULE_KEY]
    call dict_get
    ERR_PENDING .fail
    test rax, rax
    jz .unknown
    mov [rbp - ULE_PAIR], rax
    V_TEST_PTR rax, rcx
    ja .bad_pair
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rcx, rdx, .bad_pair
    cmp qword [rax + PyTupleObject.ob_size], 2
    jne .bad_pair
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax]
    mov rsi, [rax + 8]
    V_TEST_PTR rdi, rax
    ja .bad_pair
    V_TEST_PTR rsi, rax
    ja .bad_pair
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .bad_pair
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .bad_pair
    call ul_global_named        ; err: seen once the pair is released
    mov r12, rax
    mov rdi, [rbp - ULE_PAIR]
    call obj_decref
    test r12, r12
    jz .fail
    LOAD_PKS rdi, ext_cache
    mov rsi, [rbp - ULE_KEY]
    mov rdx, r12
    call dict_set               ; err: an int key
    mov rax, r12
.push:
    mov rdi, rax
    pop r12
    leave
    jmp ul_push
.bad_code:
    UL_ERROR "EXT specifies code <= 0"
    jmp .fail
.unknown:
    CSTRING rsi, "unregistered extension code %d"
    jmp .raise
.bad_pair:
    mov rdi, [rbp - ULE_PAIR]
    DECREF_V rdi, rcx
    CSTRING rsi, "_inverted_registry[%d] isn't a 2-tuple of strings"
.raise:
    lea rdi, [rel exc_ValueError_type]
    mov rdx, [rbp - ULE_CODE]
    call exc_format
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_extension

%macro UL_EXT 2                 ; %1 = name, %2 = how many bytes
DEF_FUNC_LOCAL %1
    mov edi, %2
    leave
    jmp ul_extension
END_FUNC %1
%endmacro
UL_EXT ul_ext1, 1
UL_EXT ul_ext2, 2
UL_EXT ul_ext4, 4

;; ul_persistent(rbx = the unpickler, rdi = an owned id) -> rax = 0; the object
;;   it stands for is on the stack
;; Fails: -1
DEF_FUNC_LOCAL ul_persistent, 8 ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    mov rdi, [rbx + PyUnpickler.pers_func]
    mov rsi, [rbx + PyUnpickler.pers_self]
    test rsi, rsi
    jz .function
    mov rdx, r12
    call pk_call2               ; err: seen once the id is released
    jmp .called
.function:
    mov rsi, r12
    call pk_call1               ; err: seen once the id is released
.called:
    xchg r12, rax
    DECREF_V rax, rcx
    mov rdi, r12
    test rdi, rdi
    jz .fail
    pop r12
    leave
    jmp ul_push
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_persistent

;; ul_no_persistent() -> rax = -1, always
DEF_FUNC_LOCAL ul_no_persistent
    UL_ERROR "A load persistent id instruction was encountered, but no persistent_load function was specified."
    leave
    ret
END_FUNC ul_no_persistent

;; ul_persid(rbx = the unpickler) -> rax = 0; PERSID: the id is a line
;; Fails: -1
DEF_FUNC_LOCAL ul_persid
    cmp qword [rbx + PyUnpickler.pers_func], 0
    je .none
    mov edi, 1
    call ul_ascii_line
    ERR_NULL .failed
    mov rdi, rax
    leave
    jmp ul_persistent
.none:
    leave
    jmp ul_no_persistent
.failed:
    mov rax, [gs:ThreadState.current_exception]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_UnicodeDecodeError_type]
    call type_is_subtype
    test eax, eax
    jz .fail
    call pk_drop_exc
    UL_ERROR "persistent IDs in protocol 0 must be ASCII strings"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_persid

;; ul_binpersid(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_binpersid
    cmp qword [rbx + PyUnpickler.pers_func], 0
    je .none
    call ul_pop
    ERR_NULL .fail
    mov rdi, rax
    leave
    jmp ul_persistent
.none:
    leave
    jmp ul_no_persistent
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_binpersid

;; ============================================================================
;; ul_instantiate(rdi = an owned callable, rsi = an owned tuple) -> rax = the
;;   instance, owned; both are released
;; Fails: 0
;;
;; Python 2 pickled an instance of an old-style class as its class and the
;; arguments __getinitargs__ gave.  With none of either, __init__ is not run.
;; ============================================================================
UIS_CLS   equ 8
UIS_ARGS  equ 16
UIS_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ul_instantiate, UIS_FRAME
    push r12
    mov [rbp - UIS_CLS], rdi
    mov [rbp - UIS_ARGS], rsi
    cmp qword [rsi + PyTupleObject.ob_size], 0
    jne .call
    V_TEST_PTR rdi, rax
    ja .call
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .call
    mov rsi, [rel PKN(getinitargs)]
    call obj_getattr_opt
    ERR_PENDING .release
    test rax, rax
    jz .new
    DECREF_V rax, rcx
.call:
    mov rdi, [rbp - UIS_CLS]
    mov rsi, [rbp - UIS_ARGS]
    call pk_call_tuple          ; err: returned once both are released
    jmp .release
.new:
    mov rdi, [rbp - UIS_CLS]
    mov rsi, [rel PKN(new)]
    call pk_getattr
    ERR_NULL .release
    mov r12, rax
    mov rdi, rax
    mov rsi, [rbp - UIS_CLS]
    call pk_call1               ; err: returned once both are released
    xchg r12, rax
    DECREF_V rax, rcx
    mov rax, r12
.release:
    mov r12, rax
    mov rdi, [rbp - UIS_CLS]
    DECREF_V rdi, rcx
    mov rdi, [rbp - UIS_ARGS]
    call obj_decref
    mov rax, r12
    pop r12
    leave
    ret
END_FUNC ul_instantiate

;; ul_obj(rbx = the unpickler) -> rax = 0; OBJ: a mark, a class, its arguments
;; Fails: -1
DEF_FUNC_LOCAL ul_obj, 8        ; + 1 push = 16, 16-aligned
    push r12
    call ul_marker
    ERR_M1 .fail
    lea rdi, [rax + 1]
    cmp rdi, [rbx + PyUnpickler.sp]
    jg .underflow
    call ul_pop_tuple
    ERR_NULL .fail
    mov r12, rax
    call ul_pop
    ERR_NULL .fail_args
    mov rdi, rax
    mov rsi, r12
    call ul_instantiate
    ERR_NULL .fail
    mov rdi, rax
    pop r12
    leave
    jmp ul_push
.underflow:
    call ul_underflow
    jmp .fail
.fail_args:
    mov rdi, r12
    call obj_decref
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_obj

;; ============================================================================
;; ul_inst(rbx = the unpickler) -> rax = 0; INST: a mark, the arguments, and the
;;   class in two lines
;; Fails: -1
;; ============================================================================
ULI_POS   equ 8
ULI_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ul_inst, ULI_FRAME
    push r12
    push r13
    call ul_marker
    ERR_M1 .fail
    mov [rbp - ULI_POS], rax
    mov edi, 2
    call ul_ascii_line
    ERR_NULL .fail
    mov r12, rax
    mov edi, 2
    call ul_ascii_line
    ERR_NULL .fail_module
    mov r13, rax
    mov rdi, r12
    mov rsi, rax
    call ul_global_named        ; err: seen once the names are released
    xchg r13, rax
    mov rdi, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    test r13, r13
    jz .fail
    mov rdi, [rbp - ULI_POS]
    call ul_pop_tuple
    ERR_NULL .fail_class
    mov rdi, r13
    mov rsi, rax
    call ul_instantiate
    ERR_NULL .fail
    mov rdi, rax
    pop r13
    pop r12
    leave
    jmp ul_push
.fail_class:
    DECREF_V r13, rcx
    jmp .fail
.fail_module:
    mov rdi, r12
    call obj_decref
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_inst

;; ul_reduce(rbx = the unpickler) -> rax = 0; REDUCE: a callable and a tuple
;; Fails: -1
DEF_FUNC_LOCAL ul_reduce, 0     ; + 2 pushes = 16, 16-aligned
    push r12
    push r13
    call ul_pop
    ERR_NULL .fail
    mov r12, rax
    call ul_pop
    ERR_NULL .fail_args
    mov r13, rax
    V_TEST_PTR r12, rax
    ja .not_tuple
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .not_tuple
    mov rdi, r13
    mov rsi, r12
    call pk_call_tuple          ; err: seen once both are released
    xchg r13, rax
    DECREF_V rax, rcx
    mov rdi, r12
    call obj_decref
    test r13, r13
    jz .fail
    mov rdi, r13
    pop r13
    pop r12
    leave
    jmp ul_push
.not_tuple:
    SET_EXC exc_TypeError_type, "argument list must be a tuple"
    DECREF_V r13, rcx
.fail_args:
    DECREF_V r12, rcx
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_reduce

;; ============================================================================
;; ul_make_new(rbx = the unpickler, edi = whether there are keywords) -> rax = 0
;; Fails: -1
;; NEWOBJ and NEWOBJ_EX: cls.__new__(cls, *args, **kwargs).
;; ============================================================================
UMN_KW    equ 8
UMN_ARGS  equ 16
UMN_CLS   equ 24
UMN_NAME  equ 32
UMN_FN    equ 40
UMN_ALL   equ 48
UMN_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL ul_make_new, UMN_FRAME
    push r12
    xor eax, eax
    mov [rbp - UMN_KW], rax
    mov [rbp - UMN_ARGS], rax
    mov [rbp - UMN_CLS], rax
    xor r12d, r12d              ; the instance
    CSTRING rax, "NEWOBJ"
    test edi, edi
    jz .named
    CSTRING rax, "NEWOBJ_EX"
    mov [rbp - UMN_NAME], rax
    call ul_pop
    ERR_NULL .release
    mov [rbp - UMN_KW], rax
    jmp .pop
.named:
    mov [rbp - UMN_NAME], rax
.pop:
    call ul_pop
    ERR_NULL .release
    mov [rbp - UMN_ARGS], rax
    call ul_pop
    ERR_NULL .release
    mov [rbp - UMN_CLS], rax
    mov rcx, rax
    V_TEST_PTR rcx, rax
    ja .not_type
    mov rax, [rcx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .not_type
    mov rcx, [rbp - UMN_ARGS]
    V_TEST_PTR rcx, rax
    ja .not_tuple
    mov rax, [rcx + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rdx, .not_tuple
    mov rcx, [rbp - UMN_KW]
    test rcx, rcx
    jz .checked
    V_TEST_PTR rcx, rax
    ja .not_dict
    mov rax, [rcx + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rdx, .not_dict
.checked:
    mov rdi, [rbp - UMN_CLS]
    mov rsi, [rel PKN(new)]
    call pk_getattr
    ERR_NULL .release
    mov [rbp - UMN_FN], rax
    cmp qword [rbp - UMN_KW], 0
    jne .all
    mov rcx, [rbp - UMN_ARGS]
    cmp qword [rcx + PyTupleObject.ob_size], 0
    jne .all
    mov rdi, rax
    mov rsi, [rbp - UMN_CLS]
    call pk_call1               ; err: 0 is the answer then
    mov r12, rax
    jmp .called
.all:
    ; (cls, *args)
    mov rcx, [rbp - UMN_ARGS]
    mov rdi, [rcx + PyTupleObject.ob_size]
    inc rdi
    extern tuple_new
    call tuple_new
    mov [rbp - UMN_ALL], rax
    mov rdi, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - UMN_CLS]
    INCREF rcx
    mov [rdi], rcx
    mov rcx, [rbp - UMN_ARGS]
    mov rsi, [rcx + PyTupleObject.ob_item]
    mov rcx, [rcx + PyTupleObject.ob_size]
.copy:
    dec rcx
    js .call
    mov rdx, [rsi + rcx*8]
    INCREF_V rdx, r8
    mov [rdi + rcx*8 + 8], rdx
    jmp .copy
.call:
    mov rdi, [rbp - UMN_FN]
    mov rsi, rax
    mov rdx, [rbp - UMN_KW]
    call pk_call_kw             ; err: 0 is the answer then
    mov r12, rax
    mov rdi, [rbp - UMN_ALL]
    call obj_decref
.called:
    mov rdi, [rbp - UMN_FN]
    DECREF_V rdi, rcx
.release:
    mov rdi, [rbp - UMN_KW]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - UMN_ARGS]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - UMN_CLS]
    XDECREF_V rdi, rcx
    mov rdi, r12
    test rdi, rdi
    jz .fail
    pop r12
    leave
    jmp ul_push
.fail:
    mov rax, -1
    pop r12
    leave
    ret
.not_type:
    CSTRING rsi, "%s class argument must be a type, not %T"
    jmp .raise
.not_tuple:
    CSTRING rsi, "%s args argument must be a tuple, not %T"
    jmp .raise
.not_dict:
    CSTRING rsi, "%s kwargs argument must be a dict, not %T"
.raise:
    mov rdi, [rel unpickling_err_type]
    mov rdx, [rbp - UMN_NAME]
    call exc_format
    jmp .release
END_FUNC ul_make_new

;; ul_newobj(rbx = the unpickler) -> rax = 0; NEWOBJ
;; Fails: -1
DEF_FUNC_LOCAL ul_newobj
    xor edi, edi
    leave
    jmp ul_make_new
END_FUNC ul_newobj

;; ul_newobj_ex(rbx = the unpickler) -> rax = 0; NEWOBJ_EX
;; Fails: -1
DEF_FUNC_LOCAL ul_newobj_ex
    mov edi, 1
    leave
    jmp ul_make_new
END_FUNC ul_newobj_ex

;; ============================================================================
;; ul_build(rbx = the unpickler) -> rax = 0; BUILD: a state for the object under
;;   it, which keeps its place on the stack
;; Fails: -1
;; ============================================================================
ULB_STATE equ 8
ULB_SLOTS equ 16
ULB_DICT  equ 24
ULB_POS   equ 32
ULB_KEY   equ 56                ; three words: an object, a name and a value
ULB_INST  equ 64
ULB_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL ul_build, ULB_FRAME
    push r12
    xor eax, eax
    mov [rbp - ULB_STATE], rax
    mov [rbp - ULB_SLOTS], rax
    mov [rbp - ULB_DICT], rax
    mov [rbp - ULB_INST], rax
    mov rax, [rbx + PyUnpickler.sp]
    sub rax, 2
    cmp rax, [rbx + PyUnpickler.fence]
    jl .underflow
    call ul_pop
    ERR_NULL .fail
    mov [rbp - ULB_STATE], rax
    mov rax, [rbx + PyUnpickler.sp]
    mov rcx, [rbx + PyUnpickler.stack]
    mov r12, [rcx + rax*8 - 8]
    INCREF_V r12, rax
    mov [rbp - ULB_INST], r12
    mov rdi, r12
    mov rsi, [rel PKN(setstate)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .default
    mov r12, rax
    mov rdi, rax
    mov rsi, [rbp - ULB_STATE]
    call pk_call1               ; err: seen once the method is released
    xchg r12, rax
    DECREF_V rax, rcx
    test r12, r12
    jz .fail
    DECREF_V r12, rcx
    jmp .ok

.default:
    ; (the __dict__, the __slots__), or the first alone.
    mov rcx, [rbp - ULB_STATE]
    V_TEST_PTR rcx, rax
    ja .not_dict
    mov rax, [rcx + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rdx, .one_state
    cmp qword [rcx + PyTupleObject.ob_size], 2
    jne .one_state
    mov rax, [rcx + PyTupleObject.ob_item]
    mov rdx, [rax]
    INCREF_V rdx, rsi
    mov [rbp - ULB_STATE], rdx
    mov rdx, [rax + 8]
    INCREF_V rdx, rsi
    mov [rbp - ULB_SLOTS], rdx
    mov rdi, rcx
    call obj_decref
.one_state:
    mov rcx, [rbp - ULB_STATE]
    IS_NONE rcx
    je .slots
    V_TEST_PTR rcx, rax
    ja .not_dict
    mov rax, [rcx + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rdx, .not_dict
    mov rdi, [rbp - ULB_INST]
    mov rsi, [rel PKN(dict)]
    call pk_getattr
    ERR_NULL .fail
    mov [rbp - ULB_DICT], rax
    mov qword [rbp - ULB_POS], 0
.item:
    mov rdi, [rbp - ULB_STATE]
    mov rsi, [rbp - ULB_POS]
    call pk_dict_next
    test rax, rax
    jz .slots
    mov [rbp - ULB_POS], rcx
    mov [rbp - ULB_KEY + 16], rdx
    mov r12, rax
    ; The keys of an instance's dict are interned.
    V_TEST_PTR r12, rax
    ja .key
    IS_OBJ_TYPE r12, str_type
    jne .key
    mov rdi, r12
    call str_intern
    xchg r12, rax
    mov rdi, rax
    call obj_decref
.key:
    mov rdi, [rbp - ULB_DICT]
    mov rsi, r12
    mov rdx, [rbp - ULB_KEY + 16]
    V_TEST_PTR rdi, rax
    ja .set_generic
    IS_OBJ_TYPE rdi, dict_type
    jne .set_generic
    call dict_set               ; err: seen once the pair is released
    jmp .set
.set_generic:
    call pk_set_item            ; err: seen once the pair is released
.set:
    xchg r12, rax
    DECREF_V rax, rcx
    mov rdi, [rbp - ULB_KEY + 16]
    DECREF_V rdi, rcx
    test r12, r12
    jz .item
    jmp .fail

.slots:
    mov rcx, [rbp - ULB_SLOTS]
    test rcx, rcx
    jz .ok
    V_TEST_PTR rcx, rax
    ja .slots_not_dict
    mov rax, [rcx + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rdx, .slots_not_dict
    mov qword [rbp - ULB_POS], 0
.slot:
    mov rdi, [rbp - ULB_SLOTS]
    mov rsi, [rbp - ULB_POS]
    call pk_dict_next
    test rax, rax
    jz .ok
    mov [rbp - ULB_POS], rcx
    mov [rbp - ULB_KEY + 8], rax
    mov [rbp - ULB_KEY + 16], rdx
    mov rax, [rbp - ULB_INST]
    mov [rbp - ULB_KEY], rax
    lea rdi, [rbp - ULB_KEY]
    mov esi, 3
    call builtin_setattr        ; err: seen once the pair is released
    mov r12, rax
    mov rdi, [rbp - ULB_KEY + 8]
    DECREF_V rdi, rcx
    mov rdi, [rbp - ULB_KEY + 16]
    DECREF_V rdi, rcx
    test r12, r12
    jnz .slot                   ; None is immortal
    jmp .fail

.ok:
    xor r12d, r12d
.release:
    mov rdi, [rbp - ULB_STATE]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - ULB_SLOTS]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - ULB_DICT]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - ULB_INST]
    XDECREF_V rdi, rcx
    mov rax, r12
    pop r12
    leave
    ret
.not_dict:
    UL_ERROR "state is not a dictionary"
    jmp .fail
.slots_not_dict:
    UL_ERROR "slot state is not a dictionary"
    jmp .fail
.underflow:
    call ul_underflow
.fail:
    mov r12, -1
    jmp .release
END_FUNC ul_build

;; ############################################################################
;;                       THE STACK'S OWN OPCODES
;; ############################################################################

;; ul_mark(rbx = the unpickler) -> rax = 0
DEF_FUNC_LOCAL ul_mark
    mov rcx, [rbx + PyUnpickler.nmarks]
    cmp rcx, [rbx + PyUnpickler.marks_cap]
    jae .grow
.store:
    mov rax, [rbx + PyUnpickler.sp]
    mov rdx, [rbx + PyUnpickler.marks]
    mov [rdx + rcx*8], rax
    inc qword [rbx + PyUnpickler.nmarks]
    mov [rbx + PyUnpickler.fence], rax
    mov dword [rbx + PyUnpickler.mark_set], 1
    xor eax, eax
    leave
    ret
.grow:
    lea rsi, [rcx + rcx + 20]
    mov [rbx + PyUnpickler.marks_cap], rsi
    shl rsi, 3
    mov rdi, [rbx + PyUnpickler.marks]
    call ap_realloc
    mov [rbx + PyUnpickler.marks], rax
    mov rcx, [rbx + PyUnpickler.nmarks]
    jmp .store
END_FUNC ul_mark

;; ul_pop_op(rbx = the unpickler) -> rax = 0; POP: the top, or the mark on top
;; Fails: -1
DEF_FUNC_LOCAL ul_pop_op
    mov rcx, [rbx + PyUnpickler.nmarks]
    test rcx, rcx
    jle .object
    mov rax, [rbx + PyUnpickler.marks]
    mov rax, [rax + rcx*8 - 8]
    cmp rax, [rbx + PyUnpickler.sp]
    jne .object
    call ul_drop_mark
    jmp .ok
.object:
    call ul_pop
    ERR_NULL .fail
    DECREF_V rax, rcx
.ok:
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_pop_op

;; ul_pop_mark(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_pop_mark
    call ul_marker
    ERR_M1 .fail
    mov rdi, rax
    leave
    jmp ul_clear_to
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_pop_mark

;; ul_dup(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_dup
    UL_TOP rdi, .fail
    INCREF_V rdi, rax
    leave
    jmp ul_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_dup

;; ============================================================================
;; ul_index_line(rbx = the unpickler) -> rax = the number on the next line;
;;   rdx = 0
;; Fails: rdx = -1
;; ============================================================================
DEF_FUNC_LOCAL ul_index_line, 8 ; + 1 push = 16, 16-aligned
    push r12
    UL_LINE 2, .fail
    mov r12, rax
    mov rdi, rax
    mov esi, 10
    call int_from_cstr_base
    test rax, rax
    jz .not_int
    mov r12, rax
    mov rdi, rax
    call int_fits_i64
    test eax, eax
    jz .too_large
    mov rdi, r12
    call int_to_i64
    xchg r12, rax
    DECREF_V rax, rcx
    mov rax, r12
    xor edx, edx
    pop r12
    leave
    ret
.too_large:
    DECREF_V r12, rcx
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C ssize_t"
    jmp .fail
.not_int:
    mov rdi, r12
    mov esi, 10
    call ul_not_int
.fail:
    mov rdx, -1
    pop r12
    leave
    ret
END_FUNC ul_index_line

;; ul_get(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_get
    call ul_index_line          ; err: rdx says
    test rdx, rdx
    js .fail
    mov rdi, rax
    leave
    jmp ul_memo_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_get

;; UL_MEMO name, bytes, load -- BINGET and LONG_BINGET
%macro UL_MEMO 3+
DEF_FUNC_LOCAL %1
    UL_READ %2, .fail
    %3
    leave
    jmp ul_memo_push
.fail:
    mov rax, -1
    leave
    ret
END_FUNC %1
%endmacro
UL_MEMO ul_binget, 1, movzx edi, byte [rax]
UL_MEMO ul_long_binget, 4, mov edi, [rax]

;; UL_STORE name, bytes, load -- BINPUT and LONG_BINPUT
%macro UL_STORE 3+
DEF_FUNC_LOCAL %1
    UL_READ %2, .fail
    %3
    UL_TOP rsi, .fail
    leave
    jmp ul_memo_put
.fail:
    mov rax, -1
    leave
    ret
END_FUNC %1
%endmacro
UL_STORE ul_binput, 1, movzx edi, byte [rax]
UL_STORE ul_long_binput, 4, mov edi, [rax]

;; ul_put(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_put
    ; An empty stack is complained of before a bad number is, but after a line
    ; that is not there.
    mov rax, [rbx + PyUnpickler.sp]
    cmp rax, [rbx + PyUnpickler.fence]
    jle .empty
    call ul_index_line          ; err: rdx says
    test rdx, rdx
    js .fail
    test rax, rax
    js .negative
    mov rdi, rax
    UL_TOP rsi, .fail
    leave
    jmp ul_memo_put
.negative:
    SET_EXC exc_ValueError_type, "negative PUT argument"
    jmp .fail
.empty:
    UL_LINE 2, .fail
    call ul_underflow
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_put

;; ul_memoize(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_memoize
    UL_TOP rsi, .fail
    mov rdi, [rbx + PyUnpickler.memo_len]
    leave
    jmp ul_memo_put
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_memoize

;; ul_proto(rbx = the unpickler) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_proto
    UL_READ 1, .fail
    movzx edx, byte [rax]
    cmp edx, PK_HIGHEST
    ja .unsupported
    mov [rbx + PyUnpickler.proto], edx
    xor eax, eax
    leave
    ret
.unsupported:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "unsupported pickle protocol: %d"
    call exc_format
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_proto

;; ul_frame(rbx = the unpickler) -> rax = 0; FRAME: the whole frame is in the
;;   input, and none of it is used
;; Fails: -1
DEF_FUNC_LOCAL ul_frame, 8      ; + 1 push = 16, 16-aligned
    push r12
    UL_READ 8, .fail
    mov r12, [rax]
    test r12, r12
    js .too_long
    mov rdi, r12
    call ul_read
    ERR_NULL .fail
    sub [rbx + PyUnpickler.in_pos], r12
    xor eax, eax
    pop r12
    leave
    ret
.too_long:
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "FRAME length exceeds system's maximum of %d bytes"
    mov rdx, 0x7fffffffffffffff
    call exc_format
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_frame

;; ul_bad_key(rbx = the unpickler) -> rax = -1, always
;; The byte just read is no opcode.
UBK_BUF   equ 16
UBK_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ul_bad_key, UBK_FRAME
    mov rax, [rbx + PyUnpickler.in]
    mov rcx, [rbx + PyUnpickler.in_pos]
    movzx ecx, byte [rax + rcx - 1]
    cmp ecx, 0x20
    jb .hex
    cmp ecx, 0x7e
    ja .hex
    cmp ecx, "'"
    je .hex
    cmp ecx, '\'
    je .hex
    mov [rbp - UBK_BUF], ecx    ; and its NUL
    jmp .raise
.hex:
    lea rdi, [rbp - UBK_BUF]
    mov esi, UBK_BUF
    CSTRING rdx, "\x%02x"
    xor eax, eax
    call snprintf wrt ..plt
.raise:
    mov rdi, [rel unpickling_err_type]
    CSTRING rsi, "invalid load key, '%s'."
    lea rdx, [rbp - UBK_BUF]
    call exc_format
    mov rax, -1
    leave
    ret
END_FUNC ul_bad_key

;; ============================================================================
;; ul_load(rbx = the unpickler) -> rax = the object the next pickle in the input
;;   is of, owned
;; Fails: 0
;; ============================================================================
DEF_FUNC ul_load
    call pk_ensure_state
    ERR_M1 .fail
    xor eax, eax
    mov [rbx + PyUnpickler.nmarks], rax
    mov [rbx + PyUnpickler.mark_set], eax
    mov [rbx + PyUnpickler.fence], rax
    mov [rbx + PyUnpickler.proto], eax
    xor edi, edi
    call ul_clear_to
    jmp .next
align 16
.next:
    mov rax, [rbx + PyUnpickler.in_pos]
    cmp rax, [rbx + PyUnpickler.in_len]
    jge .refill
    mov rcx, [rbx + PyUnpickler.in]
    movzx ecx, byte [rcx + rax]
    inc rax
    mov [rbx + PyUnpickler.in_pos], rax
.opcode:
    cmp ecx, OP_STOP
    je .stop
    lea rdx, [rel ul_opcodes]
    call [rdx + rcx*8]
    test rax, rax
    jns .next
.fail:
    RET_NULL
    leave
    ret
.refill:
    mov edi, 1
    call ul_read
    ERR_NULL .no_opcode
    movzx ecx, byte [rax]
    jmp .opcode
.no_opcode:
    ; Where an opcode should be, the end of the data is the end of the file.
    mov rax, [gs:ThreadState.current_exception]
    mov rdi, [rax + PyObject.ob_type]
    mov rsi, [rel unpickling_err_type]
    call type_is_subtype
    test eax, eax
    jz .fail
    call pk_drop_exc
    SET_EXC exc_EOFError_type, "Ran out of input"
    jmp .fail
.stop:
    call ul_skip_consumed
    ERR_M1 .fail
    leave
    jmp ul_pop
END_FUNC ul_load

section .rodata
ul_empty:         db 0
ul_ascii:         db "ASCII", 0
ul_utf8:          db "utf-8", 0
ul_surrogatepass: db "surrogatepass", 0
ul_replace:       db "replace", 0
ul_raw_escape:    db "raw-unicode-escape", 0
ul_codecs:        db "_codecs", 0
ul_escape_decode: db "escape_decode", 0
ul_audit:         db "pickle.find_class", 0

section .data
align 8
; A loader for each byte; what is no opcode has ul_bad_key.
ul_opcodes:
    times 40 dq ul_bad_key
    dq ul_mark                    ; MARK
    dq ul_tuple0                  ; EMPTY_TUPLE
    times 6 dq ul_bad_key
    dq ul_pop_op                  ; POP
    dq ul_pop_mark                ; POP_MARK
    dq ul_dup                     ; DUP
    times 15 dq ul_bad_key
    dq ul_binbytes4               ; BINBYTES
    dq ul_binbytes1               ; SHORT_BINBYTES
    times 2 dq ul_bad_key
    dq ul_float                   ; FLOAT
    dq ul_binfloat                ; BINFLOAT
    times 1 dq ul_bad_key
    dq ul_int                     ; INT
    dq ul_binint                  ; BININT
    dq ul_binint1                 ; BININT1
    dq ul_long                    ; LONG
    dq ul_binint2                 ; BININT2
    dq ul_none                    ; NONE
    times 1 dq ul_bad_key
    dq ul_persid                  ; PERSID
    dq ul_binpersid               ; BINPERSID
    dq ul_reduce                  ; REDUCE
    dq ul_string                  ; STRING
    dq ul_binstring4              ; BINSTRING
    dq ul_binstring1              ; SHORT_BINSTRING
    dq ul_unicode                 ; UNICODE
    times 1 dq ul_bad_key
    dq ul_unicode4                ; BINUNICODE
    times 4 dq ul_bad_key
    dq ul_empty_list              ; EMPTY_LIST
    times 3 dq ul_bad_key
    dq ul_append                  ; APPEND
    dq ul_build                   ; BUILD
    dq ul_global                  ; GLOBAL
    dq ul_dict                    ; DICT
    dq ul_appends                 ; APPENDS
    times 1 dq ul_bad_key
    dq ul_get                     ; GET
    dq ul_binget                  ; BINGET
    dq ul_inst                    ; INST
    dq ul_long_binget             ; LONG_BINGET
    times 1 dq ul_bad_key
    dq ul_list                    ; LIST
    times 2 dq ul_bad_key
    dq ul_obj                     ; OBJ
    dq ul_put                     ; PUT
    dq ul_binput                  ; BINPUT
    dq ul_long_binput             ; LONG_BINPUT
    dq ul_setitem                 ; SETITEM
    dq ul_tuple                   ; TUPLE
    dq ul_setitems                ; SETITEMS
    times 7 dq ul_bad_key
    dq ul_empty_dict              ; EMPTY_DICT
    times 2 dq ul_bad_key
    dq ul_proto                   ; PROTO
    dq ul_newobj                  ; NEWOBJ
    dq ul_ext1                    ; EXT1
    dq ul_ext2                    ; EXT2
    dq ul_ext4                    ; EXT4
    dq ul_tuple1                  ; TUPLE1
    dq ul_tuple2                  ; TUPLE2
    dq ul_tuple3                  ; TUPLE3
    dq ul_true                    ; NEWTRUE
    dq ul_false                   ; NEWFALSE
    dq ul_long1                   ; LONG1
    dq ul_long4                   ; LONG4
    dq ul_unicode1                ; SHORT_BINUNICODE
    dq ul_unicode8                ; BINUNICODE8
    dq ul_binbytes8               ; BINBYTES8
    dq ul_empty_set               ; EMPTY_SET
    dq ul_additems                ; ADDITEMS
    dq ul_frozenset               ; FROZENSET
    dq ul_newobj_ex               ; NEWOBJ_EX
    dq ul_stack_global            ; STACK_GLOBAL
    dq ul_memoize                 ; MEMOIZE
    dq ul_frame                   ; FRAME
    dq ul_bytearray8              ; BYTEARRAY8
    dq ul_next_buffer             ; NEXT_BUFFER
    dq ul_readonly_buffer         ; READONLY_BUFFER
    times 103 dq ul_bad_key
