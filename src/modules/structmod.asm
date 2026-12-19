; structmod.asm - native `_struct` built-in module (CPython Modules/_struct.c).
;
; Implements:
;   - _struct.error(Exception)
;   - _struct.Struct (immutable static basetype, weakrefable, GC-tracked)
;   - _struct.unpack_iterator (immutable static iterator, GC-tracked)
;   - Format compiler, thread-safe 100-entry format cache, and all module APIs:
;     calcsize, pack, pack_into, unpack, unpack_from, iter_unpack, _clearcache.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"
%include "structmod.inc"

extern PyBuffer_Release
extern PyObject_GetBuffer
extern add_method_to_dict_checked
extern add_method_to_dict_checked_kw
extern add_new_staticmethod
extern ap_free
extern ap_malloc
extern ap_realloc
extern builtin_func_new_checked
extern builtin_func_new_kw
extern builtin_next_fn
extern bytearray_type
extern bytes_new
extern bytes_type
extern descr_alloc
extern dict_get
extern dict_new
extern dict_set
extern dict_set_str
extern exc_Exception_type
extern exc_MemoryError_type
extern exc_TypeError_type
extern exc_UnicodeEncodeError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern gc_visit_inst_dict
extern getset_descr_new
extern math_bind_kw_named
extern module_new
extern obj_as_index
extern obj_decref
extern set_exception
extern set_type_error_with_name
extern snprintf
extern st_pack_into_buf
extern st_unpack_from_buf
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern tuple_new
extern type_call
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern val_from_i64

section .data
align 64
st_cache_lock: dd 0
align 8
st_cache_dict: dq 0

section .bss
alignb 8
global st_error_type
st_error_type: resq 1

section .text

;; ============================================================================
;; st_mod_set_error(rdi = msg cstr) -> void (installs _struct.error)
;; ============================================================================
DEF_FUNC_LOCAL st_mod_set_error
    mov rsi, rdi
    mov rdi, [rel st_error_type]
    call set_exception
    leave
    ret
END_FUNC st_mod_set_error

;; ============================================================================
;; st_get_ro_buf(rdi = obj Value, rsi = Py_buffer* view)
;;   -> rax = ptr (or 0 on error), rdx = byte len
;;
;; Fast-paths exact bytes and exact bytearray (leaving view->obj = 0).
;; Falls back to PyObject_GetBuffer(obj, view, PyBUF_SIMPLE).
;; Fails: 0
;; ============================================================================
SRB_VIEW  equ 8
SRB_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL st_get_ro_buf, SRB_FRAME
    mov [rbp - SRB_VIEW], rsi
    mov qword [rsi + Py_buffer.obj], 0

    V_TEST_PTR rdi, rax
    ja .general
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    jne .chk_ba
    mov rdx, [rdi + PyBytesObject.ob_size]
    lea rax, [rdi + PyBytesObject.data]
    leave
    ret

.chk_ba:
    IS_TYPE rax, bytearray_type
    jne .general
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    test rax, rax
    jnz .ba_ok
    lea rax, [rel st_empty_buf]
.ba_ok:
    leave
    ret

.general:
    mov edx, PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: eax == -1 checked below
    cmp eax, -1
    je .fail
    mov rsi, [rbp - SRB_VIEW]
    mov rdx, [rsi + Py_buffer.len]
    mov rax, [rsi + Py_buffer.buf]
    test rax, rax
    jnz .ok
    lea rax, [rel st_empty_buf]
.ok:
    leave
    ret

.fail:
    RET_NULL
    leave
    ret
END_FUNC st_get_ro_buf

;; ============================================================================
;; st_get_rw_buf(rdi = obj Value, rsi = Py_buffer* view)
;;   -> rax = ptr (or 0 on error), rdx = byte len
;;
;; Exports writable C-contiguous buffer for pack_into.  Matches CPython's
;; 'w*' arg parser, mapping buffer acquisition failures to TypeError
;; ("argument must be read-write bytes-like object, not ...").
;; Fails: 0
;; ============================================================================
SWB_OBJ   equ 8
SWB_VIEW  equ 16
SWB_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL st_get_rw_buf, SWB_FRAME
    mov [rbp - SWB_OBJ], rdi
    mov [rbp - SWB_VIEW], rsi
    mov qword [rsi + Py_buffer.obj], 0

    mov edx, PyBUF_WRITABLE
    call PyObject_GetBuffer     ; err: eax == -1 mapped to TypeError below
    cmp eax, -1
    jne .ok

    mov rax, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    XDECREF_V rax, rcx
    lea rdi, [rel st_e_rwbuf]
    mov rsi, [rbp - SWB_OBJ]
    call set_type_error_with_name
    RET_NULL
    leave
    ret

.ok:
    mov rsi, [rbp - SWB_VIEW]
    mov rdx, [rsi + Py_buffer.len]
    mov rax, [rsi + Py_buffer.buf]
    test rax, rax
    jnz .ret_ok
    lea rax, [rel st_empty_buf]
.ret_ok:
    leave
    ret
END_FUNC st_get_rw_buf

;; ============================================================================
;; st_release_buf(rdi = Py_buffer* view) -> void
;; ============================================================================
DEF_FUNC_LOCAL st_release_buf
    cmp qword [rdi + Py_buffer.obj], 0
    je .done
    call PyBuffer_Release
.done:
    leave
    ret
END_FUNC st_release_buf

;; ============================================================================
;; st_parse_format(rdi = PyStructObject* target, rsi = format Value)
;;   -> eax = 1 ok / 0 error
;;
;; Parses format string/bytes into a fresh StructCode[] array, replacing any
;; previous compiled state on target only on success.
;; Fails: 0
;; ============================================================================
SPF_SELF   equ 8
SPF_FMTARG equ 16
SPF_PTR    equ 24
SPF_LEN    equ 32
SPF_ISSTR  equ 40
SPF_NATIVE equ 48
SPF_BIG    equ 56
SPF_CODES  equ 64
SPF_CAP    equ 72
SPF_NCODES equ 80
SPF_SIZE   equ 88
SPF_NARGS  equ 96
SPF_NEWFMT equ 104
SPF_FRAME  equ 112              ; + 4 pushes (rbx, r12, r13, r14) = 144, 16-aligned
DEF_FUNC_LOCAL st_parse_format, SPF_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SPF_SELF], rdi
    mov [rbp - SPF_FMTARG], rsi
    mov qword [rbp - SPF_CODES], 0
    mov qword [rbp - SPF_NEWFMT], 0

    ; Validate format argument: str (or subclass) or bytes (or subclass)
    V_TEST_PTR rsi, rax
    ja .bad_fmt_type
    mov rax, [rsi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .is_str
    IS_TYPE rax, bytes_type
    je .is_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .is_bytes
    jmp .bad_fmt_type

.is_str:
    mov rdx, [rsi + PyStrObject.ob_size]
    cmp rdx, [rsi + PyStrObject.ob_length]
    jne .non_ascii_str
    lea rax, [rsi + PyStrObject.data]
    mov [rbp - SPF_PTR], rax
    mov [rbp - SPF_LEN], rdx
    mov qword [rbp - SPF_ISSTR], 1
    jmp .scan_nul

.is_bytes:
    lea rax, [rsi + PyBytesObject.data]
    mov rdx, [rsi + PyBytesObject.ob_size]
    mov [rbp - SPF_PTR], rax
    mov [rbp - SPF_LEN], rdx
    mov qword [rbp - SPF_ISSTR], 0

.scan_nul:
    ; Embedded NUL check
    mov rdi, [rbp - SPF_PTR]
    mov rcx, [rbp - SPF_LEN]
    test rcx, rcx
    jz .nul_ok
.nul_loop:
    cmp byte [rdi], 0
    je .err_nul
    inc rdi
    dec rcx
    jnz .nul_loop
.nul_ok:

    ; Allocate initial StructCode array (8 entries)
    mov qword [rbp - SPF_CAP], 8
    mov qword [rbp - SPF_NCODES], 0
    mov qword [rbp - SPF_SIZE], 0
    mov qword [rbp - SPF_NARGS], 0
    mov edi, 8 * StructCode_size
    call ap_malloc
    test rax, rax
    jz .err_oom
    mov [rbp - SPF_CODES], rax

    ; Byte-order prefix
    mov qword [rbp - SPF_NATIVE], 1
    mov qword [rbp - SPF_BIG], 0
    mov r12, [rbp - SPF_PTR]
    mov r13, [rbp - SPF_LEN]
    xor ebx, ebx                ; i = 0
    test r13, r13
    jz .parse_done

    movzx eax, byte [r12]
    cmp al, '@'
    je .pref_at
    cmp al, '='
    je .pref_std_le
    cmp al, '<'
    je .pref_std_le
    cmp al, '>'
    je .pref_std_be
    cmp al, '!'
    je .pref_std_be
    jmp .parse_loop

.pref_at:
    mov ebx, 1
    jmp .parse_loop
.pref_std_le:
    mov qword [rbp - SPF_NATIVE], 0
    mov ebx, 1
    jmp .parse_loop
.pref_std_be:
    mov qword [rbp - SPF_NATIVE], 0
    mov qword [rbp - SPF_BIG], 1
    mov ebx, 1

.parse_loop:
    cmp rbx, r13
    jae .parse_done
    movzx eax, byte [r12 + rbx]
    ; Skip whitespace: ' ', '\t'(9)..'\r'(13)
    cmp al, ' '
    je .skip_ws
    cmp al, 9
    jb .not_ws
    cmp al, 13
    jbe .skip_ws
.not_ws:
    ; Optional decimal repeat count
    xor r14d, r14d              ; count = 0
    xor r8d, r8d                ; has_count = 0
.dig_loop:
    cmp rbx, r13
    jae .dig_end
    movzx eax, byte [r12 + rbx]
    sub eax, '0'
    cmp eax, 9
    ja .dig_end
    mov r8d, 1
    ; Check overflow: count <= (INT64_MAX - digit) / 10
    mov r9, 0x7fffffffffffffff
    sub r9, rax
    mov rax, r9
    xor edx, edx
    mov ecx, 10
    div rcx
    cmp r14, rax
    ja .err_too_long
    imul r14, r14, 10
    movzx eax, byte [r12 + rbx]
    sub eax, '0'
    add r14, rax
    inc rbx
    jmp .dig_loop

.dig_end:
    cmp rbx, r13
    jae .eof_after_dig
    test r8d, r8d
    jnz .have_count
    mov r14d, 1                 ; default repeat = 1
.have_count:
    movzx eax, byte [r12 + rbx] ; format char c
    inc rbx

    ; Map char al (+ native) -> op (r8d), csize (r9d), calign (r10d)
    mov r11d, eax               ; save letter in r11b
    cmp al, 'x'
    je .c_x
    cmp al, 'c'
    je .c_c
    cmp al, 'b'
    je .c_b
    cmp al, 'B'
    je .c_B
    cmp al, '?'
    je .c_bool
    cmp al, 'h'
    je .c_h
    cmp al, 'H'
    je .c_H
    cmp al, 'i'
    je .c_i
    cmp al, 'I'
    je .c_I
    cmp al, 'l'
    je .c_l
    cmp al, 'L'
    je .c_L
    cmp al, 'q'
    je .c_q
    cmp al, 'Q'
    je .c_Q
    cmp al, 'n'
    je .c_n
    cmp al, 'N'
    je .c_N
    cmp al, 'P'
    je .c_P
    cmp al, 'e'
    je .c_e
    cmp al, 'f'
    je .c_f
    cmp al, 'd'
    je .c_d
    cmp al, 's'
    je .c_s
    cmp al, 'p'
    je .c_p
    jmp .err_bad_char

.c_x:
    mov r8d, SC_PAD
    mov r9d, 1
    mov r10d, 1
    jmp .have_spec
.c_c:
    mov r8d, SC_CHAR
    mov r9d, 1
    mov r10d, 1
    jmp .have_spec
.c_b:
    mov r8d, SC_I8
    mov r9d, 1
    mov r10d, 1
    jmp .have_spec
.c_B:
    mov r8d, SC_U8
    mov r9d, 1
    mov r10d, 1
    jmp .have_spec
.c_bool:
    mov r8d, SC_BOOL
    mov r9d, 1
    mov r10d, 1
    jmp .have_spec
.c_h:
    mov r8d, SC_I16
    mov r9d, 2
    mov r10d, 2
    jmp .have_spec
.c_H:
    mov r8d, SC_U16
    mov r9d, 2
    mov r10d, 2
    jmp .have_spec
.c_i:
    mov r8d, SC_I32
    mov r9d, 4
    mov r10d, 4
    jmp .have_spec
.c_I:
    mov r8d, SC_U32
    mov r9d, 4
    mov r10d, 4
    jmp .have_spec
.c_l:
    cmp qword [rbp - SPF_NATIVE], 0
    je .c_i
    mov r8d, SC_I64
    mov r9d, 8
    mov r10d, 8
    jmp .have_spec
.c_L:
    cmp qword [rbp - SPF_NATIVE], 0
    je .c_I
    mov r8d, SC_U64
    mov r9d, 8
    mov r10d, 8
    jmp .have_spec
.c_q:
    mov r8d, SC_I64
    mov r9d, 8
    mov r10d, 8
    jmp .have_spec
.c_Q:
    mov r8d, SC_U64
    mov r9d, 8
    mov r10d, 8
    jmp .have_spec
.c_n:
    cmp qword [rbp - SPF_NATIVE], 0
    je .err_bad_char
    mov r8d, SC_I64
    mov r9d, 8
    mov r10d, 8
    jmp .have_spec
.c_N:
.c_P:
    cmp qword [rbp - SPF_NATIVE], 0
    je .err_bad_char
    mov r8d, SC_U64
    mov r9d, 8
    mov r10d, 8
    jmp .have_spec
.c_e:
    mov r8d, SC_F16
    mov r9d, 2
    mov r10d, 2
    jmp .have_spec
.c_f:
    mov r8d, SC_F32
    mov r9d, 4
    mov r10d, 4
    jmp .have_spec
.c_d:
    mov r8d, SC_F64
    mov r9d, 8
    mov r10d, 8
    jmp .have_spec
.c_s:
    mov r8d, SC_BYTES
    mov r9d, 1
    mov r10d, 1
    jmp .have_spec
.c_p:
    mov r8d, SC_PASCAL
    mov r9d, 1
    mov r10d, 1

.have_spec:
    ; Native alignment padding (even when repeat == 0, e.g. 'b0i' -> size 4)
    cmp qword [rbp - SPF_NATIVE], 0
    je .no_align
    cmp r10d, 1
    jbe .no_align
    mov rax, [rbp - SPF_SIZE]
    lea rcx, [r10 - 1]
    and rax, rcx                ; rem = size & (align - 1)
    jz .no_align
    mov rdx, r10
    sub rdx, rax                ; pad = align - rem
    mov rcx, 0x7fffffffffffffff
    sub rcx, [rbp - SPF_SIZE]
    cmp rdx, rcx
    ja .err_too_long

    ; Emit alignment SC_PAD entry (preserve r8, r9, r11 across grow)
    push r8
    push r9
    push r11
    push rdx
    call .ensure_cap
    test eax, eax
    pop rdx
    pop r11
    pop r9
    pop r8
    jz .err_oom
    mov rcx, [rbp - SPF_NCODES]
    imul rcx, rcx, StructCode_size
    add rcx, [rbp - SPF_CODES]
    mov byte [rcx + StructCode.op], SC_PAD
    mov byte [rcx + StructCode.big], 0
    mov byte [rcx + StructCode.letter], 'x'
    mov rax, [rbp - SPF_SIZE]
    mov [rcx + StructCode.offset], rax
    mov [rcx + StructCode.repeat], rdx
    inc qword [rbp - SPF_NCODES]
    add [rbp - SPF_SIZE], rdx

.no_align:
    ; Now emit the item itself
    cmp r8d, SC_PAD
    je .emit_pad
    cmp r8d, SC_BYTES
    je .emit_sp
    cmp r8d, SC_PASCAL
    je .emit_sp

    ; Scalar repeated r14 times, each csize (r9) bytes
    mov rcx, 0x7fffffffffffffff
    sub rcx, [rbp - SPF_SIZE]
    mov rax, rcx
    xor edx, edx
    div r9                      ; max count that fits
    cmp r14, rax
    ja .err_too_long
    mov rdx, r14
    imul rdx, r9                ; total bytes = count * csize
    test r14, r14
    jz .parse_loop              ; 0-count scalar consumes no bytes/args

    push r8
    push r11
    push rdx
    sub rsp, 8
    call .ensure_cap
    test eax, eax
    add rsp, 8
    pop rdx
    pop r11
    pop r8
    jz .err_oom
    mov rcx, [rbp - SPF_NCODES]
    imul rcx, rcx, StructCode_size
    add rcx, [rbp - SPF_CODES]
    mov [rcx + StructCode.op], r8b
    mov al, byte [rbp - SPF_BIG]
    mov [rcx + StructCode.big], al
    mov [rcx + StructCode.letter], r11b
    mov rax, [rbp - SPF_SIZE]
    mov [rcx + StructCode.offset], rax
    mov [rcx + StructCode.repeat], r14
    inc qword [rbp - SPF_NCODES]
    add [rbp - SPF_SIZE], rdx
    add [rbp - SPF_NARGS], r14
    jmp .parse_loop

.emit_pad:
    mov rcx, 0x7fffffffffffffff
    sub rcx, [rbp - SPF_SIZE]
    cmp r14, rcx
    ja .err_too_long
    test r14, r14
    jz .parse_loop
    call .ensure_cap
    test eax, eax
    jz .err_oom
    mov rcx, [rbp - SPF_NCODES]
    imul rcx, rcx, StructCode_size
    add rcx, [rbp - SPF_CODES]
    mov byte [rcx + StructCode.op], SC_PAD
    mov byte [rcx + StructCode.big], 0
    mov byte [rcx + StructCode.letter], 'x'
    mov rax, [rbp - SPF_SIZE]
    mov [rcx + StructCode.offset], rax
    mov [rcx + StructCode.repeat], r14
    inc qword [rbp - SPF_NCODES]
    add [rbp - SPF_SIZE], r14
    jmp .parse_loop

.emit_sp:
    mov rcx, 0x7fffffffffffffff
    sub rcx, [rbp - SPF_SIZE]
    cmp r14, rcx
    ja .err_too_long
    push r8
    push r11
    call .ensure_cap
    test eax, eax
    pop r11
    pop r8
    jz .err_oom
    mov rcx, [rbp - SPF_NCODES]
    imul rcx, rcx, StructCode_size
    add rcx, [rbp - SPF_CODES]
    mov [rcx + StructCode.op], r8b
    mov byte [rcx + StructCode.big], 0
    mov [rcx + StructCode.letter], r11b
    mov rax, [rbp - SPF_SIZE]
    mov [rcx + StructCode.offset], rax
    mov [rcx + StructCode.repeat], r14
    inc qword [rbp - SPF_NCODES]
    add [rbp - SPF_SIZE], r14
    inc qword [rbp - SPF_NARGS]
    jmp .parse_loop

.skip_ws:
    inc rbx
    jmp .parse_loop

.eof_after_dig:
    test r8d, r8d
    jnz .err_dangling_cnt

.parse_done:
    ; Build/retain exact str for target->s_fmt
    cmp qword [rbp - SPF_ISSTR], 0
    je .make_fmt_str
    mov rax, [rbp - SPF_FMTARG]
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .make_fmt_str
    INCREF rax
    mov [rbp - SPF_NEWFMT], rax
    jmp .commit

.make_fmt_str:
    mov rdi, [rbp - SPF_PTR]
    mov rsi, [rbp - SPF_LEN]
    call str_new_heap
    mov [rbp - SPF_NEWFMT], rax

.commit:
    ; Swap into target (freeing any previous state on re-init)
    mov rbx, [rbp - SPF_SELF]
    mov rdi, [rbx + PyStructObject.s_fmt]
    mov rax, [rbp - SPF_NEWFMT]
    mov [rbx + PyStructObject.s_fmt], rax
    test rdi, rdi
    jz .old_fmt_done
    call obj_decref
.old_fmt_done:
    mov rdi, [rbx + PyStructObject.s_codes]
    mov rax, [rbp - SPF_CODES]
    mov [rbx + PyStructObject.s_codes], rax
    test rdi, rdi
    jz .old_codes_done
    call ap_free
.old_codes_done:
    mov rax, [rbp - SPF_SIZE]
    mov [rbx + PyStructObject.s_size], rax
    mov rax, [rbp - SPF_NARGS]
    mov [rbx + PyStructObject.s_nargs], rax
    mov rax, [rbp - SPF_NCODES]
    mov [rbx + PyStructObject.s_ncodes], rax

    mov eax, 1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

; Local helper: ensure SPF_NCODES < SPF_CAP, doubling via ap_realloc.
.ensure_cap:
    mov rax, [rbp - SPF_NCODES]
    cmp rax, [rbp - SPF_CAP]
    jb .cap_ok
    mov rdx, [rbp - SPF_CAP]
    shl rdx, 1
    mov [rbp - SPF_CAP], rdx
    mov rdi, [rbp - SPF_CODES]
    imul rsi, rdx, StructCode_size
    call ap_realloc
    test rax, rax
    jz .cap_fail
    mov [rbp - SPF_CODES], rax
.cap_ok:
    mov eax, 1
    ret
.cap_fail:
    RET_NULL
    ret

.bad_fmt_type:
    lea rdi, [rel st_e_fmt_type]
    mov rsi, [rbp - SPF_FMTARG]
    call set_type_error_with_name
    jmp .fail_cleanup

.non_ascii_str:
    FAIL exc_UnicodeEncodeError_type, "'ascii' codec can't encode non-ASCII character in struct format", .fail_cleanup
.err_nul:
    lea rdi, [rel st_e_nul]
    call st_mod_set_error
    jmp .fail_cleanup
.err_bad_char:
    lea rdi, [rel st_e_badchar]
    call st_mod_set_error
    jmp .fail_cleanup
.err_too_long:
    lea rdi, [rel st_e_toolong]
    call st_mod_set_error
    jmp .fail_cleanup
.err_dangling_cnt:
    lea rdi, [rel st_e_dangling]
    call st_mod_set_error
    jmp .fail_cleanup
.err_oom:
    FAIL exc_MemoryError_type, "out of memory", .fail_cleanup

.fail_cleanup:
    mov rdi, [rbp - SPF_CODES]
    test rdi, rdi
    jz .fail_ret
    call ap_free
.fail_ret:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC st_parse_format

;; ============================================================================
;; st_alloc_exact() -> rax = new tracked PyStructObject* (uninitialized)
;; ============================================================================
DEF_FUNC_LOCAL st_alloc_exact, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov edi, PyStructObject_size
    lea rsi, [rel struct_type]
    call gc_alloc
    mov rbx, rax
    mov qword [rbx + PyStructObject.s_size], -1
    mov qword [rbx + PyStructObject.s_nargs], -1
    mov qword [rbx + PyStructObject.s_fmt], 0
    mov qword [rbx + PyStructObject.s_codes], 0
    mov qword [rbx + PyStructObject.s_ncodes], 0
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC st_alloc_exact

;; ============================================================================
;; st_cache_get(rdi = fmt Value) -> rax = owned PyStructObject* or 0 on error
;; Thread-safe 100-entry format cache for exact str/bytes keys.
;; Fails: 0
;; ============================================================================
SCG_FMT   equ 8
SCG_NEW   equ 16
SCG_OLD   equ 24
SCG_CACHE equ 32
SCG_FRESH equ 40
SCG_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL st_cache_get, SCG_FRAME
    mov [rbp - SCG_FMT], rdi
    mov qword [rbp - SCG_CACHE], 0
    mov qword [rbp - SCG_OLD], 0

    ; Only exact str or exact bytes can be safely looked up under the leaf lock
    V_TEST_PTR rdi, rax
    ja .miss_nocache
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .can_cache
    IS_TYPE rax, bytes_type
    jne .miss_nocache

.can_cache:
    mov qword [rbp - SCG_CACHE], 1
    RT_LOCK_GATED st_cache_lock
    mov rdi, [rel st_cache_dict]
    test rdi, rdi
    jz .unlock_miss
    mov rsi, [rbp - SCG_FMT]
    call dict_get               ; err: exact str/bytes hash/eq cannot fail
    test rax, rax
    jz .unlock_miss
    INCREF rax
    mov [rbp - SCG_NEW], rax
    RT_UNLOCK_GATED st_cache_lock
    mov rax, [rbp - SCG_NEW]
    leave
    ret

.unlock_miss:
    RT_UNLOCK_GATED st_cache_lock

.miss_nocache:
    call st_alloc_exact
    mov [rbp - SCG_NEW], rax
    mov rdi, rax
    mov rsi, [rbp - SCG_FMT]
    call st_parse_format        ; err: eax == 0 checked via ERR_NULL below
    ERR_NULL .parse_fail

    cmp qword [rbp - SCG_CACHE], 0
    je .ret_new

    ; Pre-check if cache needs a fresh dict; create outside lock if needed
    mov qword [rbp - SCG_FRESH], 0
    mov rax, [rel st_cache_dict]
    test rax, rax
    jz .alloc_fresh
    cmp qword [rax + PyDictObject.ob_size], 100
    jb .do_insert
.alloc_fresh:
    call dict_new
    mov [rbp - SCG_FRESH], rax

.do_insert:
    RT_LOCK_GATED st_cache_lock
    mov rdi, [rel st_cache_dict]
    test rdi, rdi
    jz .swap_dict
    cmp qword [rdi + PyDictObject.ob_size], 100
    jb .keep_dict
.swap_dict:
    mov rax, [rbp - SCG_FRESH]
    test rax, rax
    jz .keep_dict               ; another thread already grew/swapped
    mov [rbp - SCG_OLD], rdi
    mov [rel st_cache_dict], rax
    mov qword [rbp - SCG_FRESH], 0
    mov rdi, rax
.keep_dict:
    ; Avoid overwriting an entry inserted by a racing thread (would decref under lock)
    push rdi
    sub rsp, 8
    mov rsi, [rbp - SCG_FMT]
    call dict_get               ; err: exact str/bytes key cannot fail
    add rsp, 8
    pop rdi
    test rax, rax
    jnz .skip_insert
    mov rsi, [rbp - SCG_FMT]
    mov rdx, [rbp - SCG_NEW]
    call dict_set               ; err: exact str/bytes key cannot fail
.skip_insert:
    RT_UNLOCK_GATED st_cache_lock

    ; Free any swapped-out old cache or unused fresh dict outside the lock
    mov rdi, [rbp - SCG_OLD]
    test rdi, rdi
    jz .chk_unused_fresh
    call obj_decref
.chk_unused_fresh:
    mov rdi, [rbp - SCG_FRESH]
    test rdi, rdi
    jz .ret_new
    call obj_decref

.ret_new:
    mov rax, [rbp - SCG_NEW]
    leave
    ret

.parse_fail:
    mov rdi, [rbp - SCG_NEW]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC st_cache_get

;; ============================================================================
;; struct_clear(rdi = PyStructObject*) -> eax = 0
;; Idempotent clear for struct_dealloc, GC, and descr_sub_dealloc (including
;; any subclass __dict__ and __slots__ past PyStructObject_size).
;; ============================================================================
DEF_FUNC_LOCAL struct_clear, 8  ; + 3 pushes (rbx, r12, r13) = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rdi, [rbx + PyStructObject.s_fmt]
    mov qword [rbx + PyStructObject.s_fmt], 0
    test rdi, rdi
    jz .no_fmt
    call obj_decref
.no_fmt:
    mov rdi, [rbx + PyStructObject.s_codes]
    mov qword [rbx + PyStructObject.s_codes], 0
    mov qword [rbx + PyStructObject.s_ncodes], 0
    mov qword [rbx + PyStructObject.s_size], -1
    mov qword [rbx + PyStructObject.s_nargs], -1
    test rdi, rdi
    jz .tail
    call ap_free
.tail:
    ; Release any subclass __dict__ / __slots__ past PyStructObject_size
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PyStructObject_size
.tail_loop:
    cmp r13, r12
    jae .done
    mov rax, [rbx + r13]
    mov qword [rbx + r13], 0
    XDECREF_V rax, rcx
    add r13, 8
    jmp .tail_loop
.done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC struct_clear

;; ============================================================================
;; struct_traverse(rdi = self) -> void
;; Visits heap subclass type, instance __dict__ (via gc_visit_inst_dict for
;; DICT_FLAG_INST_PRIVATE), and any subclass __slots__ past PyStructObject_size.
;; ============================================================================
DEF_FUNC_LOCAL struct_traverse, 8 ; + 3 pushes (rbx, r12, r13) = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR rax
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PyStructObject_size
.vt_loop:
    cmp r13, r12
    jae .done
    mov rcx, [rbx + PyObject.ob_type]
    cmp r13, [rcx + PyTypeObject.tp_dictoffset]
    je .vt_dict
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    jmp .vt_next
.vt_dict:
    mov rdi, [rbx + r13]
    call gc_visit_inst_dict
.vt_next:
    add r13, 8
    jmp .vt_loop
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC struct_traverse

;; ============================================================================
;; struct_dealloc(rdi = PyStructObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL struct_dealloc, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call struct_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC struct_dealloc

;; ============================================================================
;; struct_method_new(rdi = args, rsi = nargs) -> rax = PyStructObject* or 0
;; Struct.__new__(cls, *args, **kwargs)
;; Fails: 0
;; ============================================================================
SDN_CLS   equ 8
SDN_FRAME equ 16                ; + 2 pushes (rbx, r12) = 32, 16-aligned
DEF_FUNC_LOCAL struct_method_new, SDN_FRAME
    push rbx
    push r12
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp rsi, 1
    jl .no_cls
    mov rbx, [rdi]              ; cls
    V_TEST_PTR rbx, rax
    ja .bad_cls
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .bad_cls
    mov rdi, rbx
    lea rsi, [rel struct_type]
    call type_is_subtype
    test eax, eax
    jz .not_sub

    mov [rbp - SDN_CLS], rbx
    mov rdi, rbx
    lea rsi, [rel struct_type]
    mov edx, PyStructObject_size
    call descr_alloc
    mov r12, rax
    mov qword [r12 + PyStructObject.s_size], -1
    mov qword [r12 + PyStructObject.s_nargs], -1
    mov qword [r12 + PyStructObject.s_fmt], 0
    mov qword [r12 + PyStructObject.s_codes], 0
    mov qword [r12 + PyStructObject.s_ncodes], 0

    ; Exact struct_type is not yet tracked by descr_alloc; subclasses already are.
    CMP_SYM qword [rbp - SDN_CLS], struct_type
    jne .done
    mov rdi, r12
    call gc_track
.done:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.no_cls:
    FAIL exc_TypeError_type, "Struct.__new__(): not enough arguments", .fail
.bad_cls:
    FAIL exc_TypeError_type, "Struct.__new__(X): X is not a type object", .fail
.not_sub:
    FAIL exc_TypeError_type, "Struct.__new__(X): X is not a subtype of Struct", .fail
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC struct_method_new

;; ============================================================================
;; struct_method_init(rdi = args, rsi = nargs) -> rax = None or 0
;; Struct.__init__(self, format)
;; Fails: 0
;; ============================================================================
SMI_ARGS  equ 8
SMI_OUT0  equ 16                ; format (1 kw slot)
SMI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL struct_method_init, SMI_FRAME
    mov [rbp - SMI_ARGS], rdi
    ; Fast path: no kwargs and nargs == 2
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .kw
    cmp rsi, 2
    jne .arity_err
    mov rdi, [rdi]              ; self
    mov rsi, [rbp - SMI_ARGS]
    mov rsi, [rsi + ARG1]       ; format
    jmp .do_init

.kw:
    ; args[0] is self; bind remaining args[1..nargs-1] against ["format"]
    cmp rsi, 1
    jl .arity_err
    mov qword [rbp - SMI_OUT0], 0
    add rdi, 8
    dec rsi
    lea rdx, [rel st_kw_format]
    lea rcx, [rbp - SMI_OUT0]
    lea r8, [rel st_n_Struct]
    call math_bind_kw_named
    ERR_M1 .fail
    ; rax = npos (after self)
    cmp rax, 1
    jg .too_many
    test rax, rax
    jz .chk_fmt
    cmp qword [rbp - SMI_OUT0], 0
    jne .dup_arg
    mov rcx, [rbp - SMI_ARGS]
    mov rcx, [rcx + ARG1]
    mov [rbp - SMI_OUT0], rcx
.chk_fmt:
    mov rsi, [rbp - SMI_OUT0]
    test rsi, rsi
    jz .missing_fmt
    mov rdi, [rbp - SMI_ARGS]
    mov rdi, [rdi]              ; self

.do_init:
    call st_parse_format        ; err: eax == 0 checked via ERR_NULL below
    ERR_NULL .fail
    LOAD_NONE rax
    INCREF rax
    leave
    ret

.arity_err:
    cmp rsi, 1
    jle .missing_fmt
.too_many:
    FAIL exc_TypeError_type, "Struct() takes at most 1 argument", .fail
.dup_arg:
    FAIL exc_TypeError_type, "argument for Struct() given by name ('format') and position (1)", .fail
.missing_fmt:
    FAIL exc_TypeError_type, "Struct() missing required argument 'format' (pos 1)", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC struct_method_init

;; ============================================================================
;; struct_get_format(rdi = PyStructObject*) -> rax = PyStrObject*
;; ============================================================================
DEF_FUNC_LOCAL struct_get_format
    mov rax, [rdi + PyStructObject.s_fmt]
    test rax, rax
    jz .empty
    INCREF rax
    leave
    ret
.empty:
    lea rdi, [rel st_empty_buf]
    xor esi, esi
    call str_new_heap
    leave
    ret
END_FUNC struct_get_format

;; ============================================================================
;; struct_get_size(rdi = PyStructObject*) -> rax = int Value
;; ============================================================================
DEF_FUNC_LOCAL struct_get_size
    mov rdi, [rdi + PyStructObject.s_size]
    call val_from_i64
    leave
    ret
END_FUNC struct_get_size

;; ============================================================================
;; st_pack_core(rdi = PyStructObject*, rsi = Value* items, rdx = nitems)
;;   -> rax = PyBytesObject* or 0
;; Fails: 0
;; ============================================================================
SPC_SELF  equ 8
SPC_ITEMS equ 16
SPC_N     equ 24
SPC_OUT   equ 32
SPC_BUF   equ 160               ; 128-byte snprintf buffer at [rbp - 160]
SPC_FRAME equ 160               ; + 0 pushes = 160, 16-aligned
DEF_FUNC_LOCAL st_pack_core, SPC_FRAME
    mov [rbp - SPC_SELF], rdi
    mov [rbp - SPC_ITEMS], rsi
    mov [rbp - SPC_N], rdx

    cmp rdx, [rdi + PyStructObject.s_nargs]
    jne .bad_nargs

    mov rdi, [rdi + PyStructObject.s_size]
    call bytes_new
    mov [rbp - SPC_OUT], rax

    mov rdi, [rbp - SPC_SELF]
    lea rsi, [rax + PyBytesObject.data]
    mov rdx, [rbp - SPC_ITEMS]
    mov rcx, [rbp - SPC_N]
    call st_pack_into_buf       ; err: eax == 0 checked via ERR_NULL below
    ERR_NULL .pack_fail

    mov rax, [rbp - SPC_OUT]
    leave
    ret

.pack_fail:
    mov rdi, [rbp - SPC_OUT]
    call obj_decref
    RET_NULL
    leave
    ret

.bad_nargs:
    mov rcx, [rdi + PyStructObject.s_nargs]
    mov r8, rdx
    lea rdi, [rbp - SPC_BUF]
    mov esi, 128
    lea rdx, [rel st_e_pack_nargs]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SPC_BUF]
    call st_mod_set_error
    RET_NULL
    leave
    ret
END_FUNC st_pack_core

;; ============================================================================
;; st_pack_into_core(rdi = PyStructObject*, rsi = buf Value, rdx = off Value,
;;                   rcx = Value* items, r8 = nitems) -> rax = None or 0
;; Fails: 0
;; ============================================================================
SPIC_SELF  equ 8
SPIC_BUF   equ 16
SPIC_OFF   equ 24
SPIC_ITEMS equ 32
SPIC_N     equ 40
SPIC_ORIG  equ 48
SPIC_VIEW  equ 144              ; 96-byte Py_buffer at [rbp - 144]
SPIC_MSG   equ 304              ; 160-byte snprintf buffer at [rbp - 304]
SPIC_FRAME equ 304              ; + 0 pushes = 304, 16-aligned
DEF_FUNC_LOCAL st_pack_into_core, SPIC_FRAME
    mov [rbp - SPIC_SELF], rdi
    mov [rbp - SPIC_BUF], rsi
    mov [rbp - SPIC_OFF], rdx
    mov [rbp - SPIC_ITEMS], rcx
    mov [rbp - SPIC_N], r8

    ; 1. Item count check first (CPython order)
    cmp r8, [rdi + PyStructObject.s_nargs]
    jne .bad_nargs

    ; 2. Writable buffer export
    mov rdi, rsi
    lea rsi, [rbp - SPIC_VIEW]
    call st_get_rw_buf
    ERR_NULL .fail
    ; rax = buf ptr, rdx = buflen
    push rax
    push rdx

    ; 3. Offset conversion & bounds check
    mov rdi, [rbp - SPIC_OFF]
    call obj_as_index           ; err: checked via ERR_M1 below
    ERR_M1 .fail_pop_rel
    mov [rbp - SPIC_ORIG], rax
    pop rdx                     ; buflen
    pop rcx                     ; buf ptr

    mov r8, rax                 ; adj_offset
    test r8, r8
    jns .off_nonneg
    add r8, rdx
    js .err_oob
.off_nonneg:
    mov rdi, [rbp - SPIC_SELF]
    mov r9, [rdi + PyStructObject.s_size]
    ; Check buflen - adj_offset >= s_size (also handles adj_offset > buflen)
    mov r10, rdx
    sub r10, r8
    cmp r10, r9
    jl .err_nospace

    ; 4. Pack directly into buf + adj_offset
    lea rsi, [rcx + r8]
    mov rdx, [rbp - SPIC_ITEMS]
    mov rcx, [rbp - SPIC_N]
    call st_pack_into_buf       ; err: eax == 0 checked via ERR_NULL below
    ERR_NULL .fail_rel

    lea rdi, [rbp - SPIC_VIEW]
    call st_release_buf
    LOAD_NONE rax
    INCREF rax
    leave
    ret

.err_oob:
    ; "offset %lld out of range for %lld-byte buffer"
    mov rcx, [rbp - SPIC_ORIG]
    mov r8, rdx
    lea rdi, [rbp - SPIC_MSG]
    mov esi, 160
    lea rdx, [rel st_e_off_oob]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SPIC_MSG]
    call st_mod_set_error
    jmp .fail_rel

.err_nospace:
    cmp qword [rbp - SPIC_ORIG], 0
    jl .err_nospace_neg
    ; "pack_into requires a buffer of at least %lld bytes for packing %lld bytes at offset %lld (actual buffer size is %lld)"
    lea rcx, [r8 + r9]
    ; rcx = needed, r8 = s_size, r9 = offset, [rsp] = buflen
    push rdx                    ; arg 7 (buflen) on stack
    sub rsp, 8                  ; 16-align
    mov r10, r8                 ; offset
    mov r8, r9                  ; s_size
    mov r9, r10                 ; offset
    lea rdi, [rbp - SPIC_MSG]
    mov esi, 160
    lea rdx, [rel st_e_pi_space]
    xor eax, eax
    call snprintf wrt ..plt
    add rsp, 16
    lea rdi, [rbp - SPIC_MSG]
    call st_mod_set_error
    jmp .fail_rel

.err_nospace_neg:
    mov rcx, r9
    mov r8, [rbp - SPIC_ORIG]
    lea rdi, [rbp - SPIC_MSG]
    mov esi, 160
    lea rdx, [rel st_e_pi_neg]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SPIC_MSG]
    call st_mod_set_error
    jmp .fail_rel

.bad_nargs:
    mov rcx, [rdi + PyStructObject.s_nargs]
    ; r8 already holds nitems
    lea rdi, [rbp - SPIC_MSG]
    mov esi, 160
    lea rdx, [rel st_e_pi_nargs]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SPIC_MSG]
    call st_mod_set_error
    jmp .fail

.fail_pop_rel:
    add rsp, 16
.fail_rel:
    lea rdi, [rbp - SPIC_VIEW]
    call st_release_buf
.fail:
    RET_NULL
    leave
    ret
END_FUNC st_pack_into_core

;; ============================================================================
;; st_unpack_core(rdi = PyStructObject*, rsi = buf Value) -> rax = tuple or 0
;; Fails: 0
;; ============================================================================
SUC_SELF  equ 8
SUC_RES   equ 16
SUC_VIEW  equ 112               ; 96-byte Py_buffer at [rbp - 112]
SUC_MSG   equ 240               ; 128-byte snprintf buffer at [rbp - 240]
SUC_FRAME equ 240               ; + 0 pushes = 240, 16-aligned
DEF_FUNC_LOCAL st_unpack_core, SUC_FRAME
    mov [rbp - SUC_SELF], rdi
    mov rdi, rsi
    lea rsi, [rbp - SUC_VIEW]
    call st_get_ro_buf
    ERR_NULL .fail

    mov rdi, [rbp - SUC_SELF]
    cmp rdx, [rdi + PyStructObject.s_size]
    jne .bad_len

    mov rsi, rax
    call st_unpack_from_buf     ; err: 0 propagated in rax after release
    mov [rbp - SUC_RES], rax
    lea rdi, [rbp - SUC_VIEW]
    call st_release_buf
    mov rax, [rbp - SUC_RES]
    leave
    ret

.bad_len:
    mov rcx, [rdi + PyStructObject.s_size]
    lea rdi, [rbp - SUC_MSG]
    mov esi, 128
    lea rdx, [rel st_e_unpack_len]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SUC_VIEW]
    call st_release_buf
    lea rdi, [rbp - SUC_MSG]
    call st_mod_set_error
.fail:
    RET_NULL
    leave
    ret
END_FUNC st_unpack_core

;; ============================================================================
;; st_unpack_from_core(rdi = PyStructObject*, rsi = buf Value, rdx = off Value or 0)
;;   -> rax = tuple or 0
;; Fails: 0
;; ============================================================================
SUFC_SELF  equ 8
SUFC_OFF   equ 16
SUFC_ORIG  equ 24
SUFC_RES   equ 32
SUFC_VIEW  equ 128              ; 96-byte Py_buffer at [rbp - 128]
SUFC_MSG   equ 288              ; 160-byte snprintf buffer at [rbp - 288]
SUFC_FRAME equ 288              ; + 0 pushes = 288, 16-aligned
DEF_FUNC_LOCAL st_unpack_from_core, SUFC_FRAME
    mov [rbp - SUFC_SELF], rdi
    mov [rbp - SUFC_OFF], rdx

    mov rdi, rsi
    lea rsi, [rbp - SUFC_VIEW]
    call st_get_ro_buf
    ERR_NULL .fail
    ; rax = ptr, rdx = buflen
    push rax
    push rdx

    xor eax, eax                ; default offset = 0
    mov rdi, [rbp - SUFC_OFF]
    test rdi, rdi
    jz .got_off
    call obj_as_index           ; err: checked via ERR_M1 below
    ERR_M1 .fail_pop_rel
.got_off:
    mov [rbp - SUFC_ORIG], rax
    pop rdx                     ; buflen
    pop rcx                     ; ptr

    mov r8, rax
    test r8, r8
    jns .off_nonneg
    add r8, rdx
    js .err_oob
.off_nonneg:
    mov rdi, [rbp - SUFC_SELF]
    mov r9, [rdi + PyStructObject.s_size]
    test r9, r9
    js .err_nospace             ; uninitialized struct (s_size == -1)
    mov r10, rdx
    sub r10, r8
    cmp r10, r9
    jl .err_nospace

    lea rsi, [rcx + r8]
    call st_unpack_from_buf     ; err: 0 propagated in rax after release
    mov [rbp - SUFC_RES], rax
    lea rdi, [rbp - SUFC_VIEW]
    call st_release_buf
    mov rax, [rbp - SUFC_RES]
    leave
    ret

.err_oob:
    mov rcx, [rbp - SUFC_ORIG]
    mov r8, rdx
    lea rdi, [rbp - SUFC_MSG]
    mov esi, 160
    lea rdx, [rel st_e_off_oob]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SUFC_MSG]
    call st_mod_set_error
    jmp .fail_rel

.err_nospace:
    cmp qword [rbp - SUFC_ORIG], 0
    jl .err_neg
    lea rcx, [r8 + r9]
    push rdx
    sub rsp, 8
    mov r10, r8
    mov r8, r9
    mov r9, r10
    lea rdi, [rbp - SUFC_MSG]
    mov esi, 160
    lea rdx, [rel st_e_uf_space]
    xor eax, eax
    call snprintf wrt ..plt
    add rsp, 16
    lea rdi, [rbp - SUFC_MSG]
    call st_mod_set_error
    jmp .fail_rel

.err_neg:
    mov rcx, r9
    mov r8, [rbp - SUFC_ORIG]
    lea rdi, [rbp - SUFC_MSG]
    mov esi, 160
    lea rdx, [rel st_e_uf_neg]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SUFC_MSG]
    call st_mod_set_error
    jmp .fail_rel

.fail_pop_rel:
    add rsp, 16
.fail_rel:
    lea rdi, [rbp - SUFC_VIEW]
    call st_release_buf
.fail:
    RET_NULL
    leave
    ret
END_FUNC st_unpack_from_core

;; ============================================================================
;; st_iter_unpack_core(rdi = PyStructObject*, rsi = buf Value)
;;   -> rax = PyUnpackIterObject* or 0
;; Fails: 0
;; ============================================================================
SIU_SELF  equ 8
SIU_BUF   equ 16
SIU_ITER  equ 24
SIU_MSG   equ 160               ; 128-byte snprintf buffer at [rbp - 160]
SIU_FRAME equ 160               ; + 0 pushes = 160, 16-aligned
DEF_FUNC_LOCAL st_iter_unpack_core, SIU_FRAME
    mov [rbp - SIU_SELF], rdi
    mov [rbp - SIU_BUF], rsi

    mov rax, [rdi + PyStructObject.s_size]
    test rax, rax
    jz .err_zero

    ; Allocate unpack_iterator
    mov edi, PyUnpackIterObject_size
    lea rsi, [rel unpackiter_type]
    call gc_alloc
    mov [rbp - SIU_ITER], rax
    mov qword [rax + PyUnpackIterObject.ui_struct], 0
    mov qword [rax + PyUnpackIterObject.ui_pos], 0
    mov qword [rax + PyUnpackIterObject.ui_end], 0
    mov qword [rax + PyUnpackIterObject.ui_view + Py_buffer.obj], 0
    mov rdi, rax
    call gc_track

    ; Export buffer via PyObject_GetBuffer(buf, &it->ui_view, PyBUF_SIMPLE)
    mov rdi, [rbp - SIU_BUF]
    mov rax, [rbp - SIU_ITER]
    lea rsi, [rax + PyUnpackIterObject.ui_view]
    mov edx, PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: eax == -1 checked below
    cmp eax, -1
    je .fail_iter

    ; Check buffer length is a multiple of s_size (if s_size > 0)
    mov rcx, [rbp - SIU_SELF]
    mov r8, [rcx + PyStructObject.s_size]
    mov rax, [rbp - SIU_ITER]
    mov r9, [rax + PyUnpackIterObject.ui_view + Py_buffer.len]
    test r8, r8
    jle .init_ok                ; uninitialized s_size == -1 (matches CPython)
    mov rax, r9
    xor edx, edx
    div r8
    test rdx, rdx
    jnz .err_mult

.init_ok:
    mov rax, [rbp - SIU_ITER]
    mov rcx, [rbp - SIU_SELF]
    INCREF rcx
    mov [rax + PyUnpackIterObject.ui_struct], rcx
    mov [rax + PyUnpackIterObject.ui_end], r9
    leave
    ret

.err_mult:
    mov rcx, r8
    lea rdi, [rbp - SIU_MSG]
    mov esi, 128
    lea rdx, [rel st_e_iter_mult]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SIU_MSG]
    call st_mod_set_error
    jmp .fail_iter

.err_zero:
    lea rdi, [rel st_e_iter_zero]
    call st_mod_set_error
    RET_NULL
    leave
    ret

.fail_iter:
    mov rdi, [rbp - SIU_ITER]
    call obj_decref
    RET_NULL
    leave
    ret
END_FUNC st_iter_unpack_core

;; ============================================================================
;; unpackiter_clear(rdi = PyUnpackIterObject*) -> eax = 0
;; ============================================================================
DEF_FUNC_LOCAL unpackiter_clear, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    lea rdi, [rbx + PyUnpackIterObject.ui_view]
    call st_release_buf
    mov rdi, [rbx + PyUnpackIterObject.ui_struct]
    mov qword [rbx + PyUnpackIterObject.ui_struct], 0
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC unpackiter_clear

;; ============================================================================
;; unpackiter_traverse(rdi = self) -> void
;; ============================================================================
DEF_FUNC_LOCAL unpackiter_traverse, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyUnpackIterObject.ui_struct]
    VISIT_PTR rdi
    mov rdi, [rbx + PyUnpackIterObject.ui_view + Py_buffer.obj]
    VISIT_PTR rdi
    pop rbx
    leave
    ret
END_FUNC unpackiter_traverse

;; ============================================================================
;; unpackiter_dealloc(rdi = PyUnpackIterObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL unpackiter_dealloc, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call unpackiter_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC unpackiter_dealloc

;; ============================================================================
;; unpackiter_iter(rdi = self) -> rax = self (owned)
;; ============================================================================
DEF_FUNC_BARE_LOCAL unpackiter_iter
    mov rax, rdi
    INCREF rax
    ret
END_FUNC unpackiter_iter

;; ============================================================================
;; unpackiter_next(rdi = PyUnpackIterObject*) -> rax = tuple or 0 (StopIteration)
;; ============================================================================
DEF_FUNC_LOCAL unpackiter_next, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyUnpackIterObject.ui_struct]
    test rdi, rdi
    jz .exhausted
    mov rcx, [rdi + PyStructObject.s_size]
    test rcx, rcx
    jle .exhausted_clear
    mov rdx, [rbx + PyUnpackIterObject.ui_pos]
    cmp rdx, [rbx + PyUnpackIterObject.ui_end]
    jae .exhausted_clear

    lea rax, [rdx + rcx]
    mov [rbx + PyUnpackIterObject.ui_pos], rax
    mov rsi, [rbx + PyUnpackIterObject.ui_view + Py_buffer.buf]
    add rsi, rdx
    call st_unpack_from_buf     ; err: 0 returned directly to caller
    pop rbx
    leave
    ret

.exhausted_clear:
    mov rdi, rbx
    call unpackiter_clear
.exhausted:
    ; Return NULL without exception -> StopIteration in eval/iter protocol
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC unpackiter_next

;; ============================================================================
;; unpackiter_method_iter(rdi = args, rsi = nargs) -> rax = self (owned)
;; ============================================================================
DEF_FUNC_BARE_LOCAL unpackiter_method_iter
    mov rax, [rdi]
    INCREF rax
    ret
END_FUNC unpackiter_method_iter

;; ============================================================================
;; unpackiter_length_hint(rdi = args, rsi = nargs) -> rax = int Value
;; ============================================================================
DEF_FUNC_LOCAL unpackiter_length_hint
    mov rcx, [rdi]              ; self
    mov rdx, [rcx + PyUnpackIterObject.ui_struct]
    test rdx, rdx
    jz .zero
    mov r8, [rdx + PyStructObject.s_size]
    test r8, r8
    jle .zero
    mov rax, [rcx + PyUnpackIterObject.ui_end]
    sub rax, [rcx + PyUnpackIterObject.ui_pos]
    jle .zero
    xor edx, edx
    div r8
    mov rdi, rax
    call val_from_i64
    leave
    ret
.zero:
    mov rax, V_INT(0)
    leave
    ret
END_FUNC unpackiter_length_hint

;; ============================================================================
;; Struct methods: pack, pack_into, unpack, unpack_from, iter_unpack
;; ============================================================================

;; struct_method_pack(rdi = args, rsi = nargs) -> rax = bytes or 0
;; Fails: 0
DEF_FUNC_LOCAL struct_method_pack
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .no_kw
    mov rcx, [rdi]              ; self
    lea rdx, [rsi - 1]          ; nitems
    lea rsi, [rdi + ARG1]       ; items
    mov rdi, rcx
    call st_pack_core           ; err: 0 returned directly
    leave
    ret
.no_kw:
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_TypeError_type, "Struct.pack() takes no keyword arguments", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC struct_method_pack

;; struct_method_pack_into(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL struct_method_pack_into
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .no_kw
    cmp rsi, 3
    jl .too_few
    mov r9, rdi
    mov rdi, [r9]               ; self
    mov r10, [r9 + ARG1]        ; buffer
    mov rdx, [r9 + ARG2]        ; offset
    lea rcx, [r9 + ARG3]        ; items
    lea r8, [rsi - 3]           ; nitems
    mov rsi, r10
    call st_pack_into_core      ; err: 0 returned directly
    leave
    ret
.too_few:
    lea rdi, [rsi - 1]
    call st_pack_into_too_few
    jmp .fail
.no_kw:
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_TypeError_type, "Struct.pack_into() takes no keyword arguments", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC struct_method_pack_into

;; struct_method_unpack(rdi = args, rsi = nargs) -> rax = tuple or 0
;; Fails: 0
DEF_FUNC_LOCAL struct_method_unpack
    mov rcx, [rdi]              ; self
    mov rsi, [rdi + ARG1]       ; buffer
    mov rdi, rcx
    call st_unpack_core         ; err: 0 returned directly
    leave
    ret
END_FUNC struct_method_unpack

;; struct_method_unpack_from(rdi = args, rsi = nargs) -> rax = tuple or 0
;; Struct.unpack_from(self, /, buffer, offset=0)
;; Fails: 0
SMUF_ARGS  equ 8
SMUF_OUT1  equ 16               ; slot 1: offset
SMUF_OUT0  equ 24               ; slot 0: buffer (lowest addr)
SMUF_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL struct_method_unpack_from, SMUF_FRAME
    mov [rbp - SMUF_ARGS], rdi
    ; Fast path: no kwargs
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .kw
    cmp rsi, 2
    je .fast2
    cmp rsi, 3
    je .fast3
    jmp .bad_arity
.fast2:
    mov rcx, [rdi]
    mov rsi, [rdi + ARG1]
    xor edx, edx
    mov rdi, rcx
    call st_unpack_from_core    ; err: 0 returned directly
    leave
    ret
.fast3:
    mov rcx, [rdi]
    mov rsi, [rdi + ARG1]
    mov rdx, [rdi + ARG2]
    mov rdi, rcx
    call st_unpack_from_core    ; err: 0 returned directly
    leave
    ret

.kw:
    cmp rsi, 1
    jl .bad_arity
    mov qword [rbp - SMUF_OUT0], 0
    mov qword [rbp - SMUF_OUT1], 0
    add rdi, 8
    dec rsi
    lea rdx, [rel st_kw_unpack_from]
    lea rcx, [rbp - SMUF_OUT0]
    lea r8, [rel st_n_unpack_from]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 2
    jg .too_many
    mov rcx, [rbp - SMUF_ARGS]
    add rcx, 8
    xor r8d, r8d
.copy_pos:
    cmp r8, rax
    jge .chk_req
    lea r9, [rbp - SMUF_OUT0]
    cmp qword [r9 + r8*8], 0
    jne .dup
    mov r10, [rcx + r8*8]
    mov [r9 + r8*8], r10
    inc r8
    jmp .copy_pos
.chk_req:
    mov rsi, [rbp - SMUF_OUT0]
    test rsi, rsi
    jz .missing_buf
    mov rdx, [rbp - SMUF_OUT1]
    mov rdi, [rbp - SMUF_ARGS]
    mov rdi, [rdi]
    call st_unpack_from_core    ; err: 0 returned directly
    leave
    ret

.bad_arity:
    cmp rsi, 1
    jle .missing_buf
.too_many:
    FAIL exc_TypeError_type, "unpack_from() takes at most 2 arguments", .fail
.dup:
    FAIL exc_TypeError_type, "argument given by name and position", .fail
.missing_buf:
    FAIL exc_TypeError_type, "unpack_from() missing required argument 'buffer' (pos 1)", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC struct_method_unpack_from

;; struct_method_iter_unpack(rdi = args, rsi = nargs) -> rax = iterator or 0
;; Fails: 0
DEF_FUNC_LOCAL struct_method_iter_unpack
    mov rcx, [rdi]              ; self
    mov rsi, [rdi + ARG1]       ; buffer
    mov rdi, rcx
    call st_iter_unpack_core    ; err: 0 returned directly
    leave
    ret
END_FUNC struct_method_iter_unpack

;; ============================================================================
;; Module-level functions: calcsize, pack, pack_into, unpack, unpack_from,
;;                         iter_unpack, _clearcache
;; ============================================================================

;; st_fn_calcsize(rdi = args, rsi = nargs) -> rax = int Value or 0
;; Fails: 0
DEF_FUNC_LOCAL st_fn_calcsize, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rdi, [rdi]
    call st_cache_get
    ERR_NULL .fail
    mov rbx, rax
    mov rdi, [rbx + PyStructObject.s_size]
    call val_from_i64
    push rax
    sub rsp, 8
    mov rdi, rbx
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC st_fn_calcsize

;; st_fn_pack(rdi = args, rsi = nargs) -> rax = bytes or 0
;; Fails: 0
SFP_ARGS  equ 8
SFP_NARGS equ 16
SFP_ST    equ 24
SFP_RES   equ 32
SFP_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL st_fn_pack, SFP_FRAME
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .no_kw
    cmp rsi, 1
    jl .no_fmt
    mov [rbp - SFP_ARGS], rdi
    mov [rbp - SFP_NARGS], rsi
    mov rdi, [rdi]
    call st_cache_get
    ERR_NULL .fail
    mov [rbp - SFP_ST], rax
    mov rdi, rax
    mov rsi, [rbp - SFP_ARGS]
    add rsi, 8
    mov rdx, [rbp - SFP_NARGS]
    dec rdx
    call st_pack_core           ; err: 0 propagated in rax after decref
    mov [rbp - SFP_RES], rax
    mov rdi, [rbp - SFP_ST]
    call obj_decref
    mov rax, [rbp - SFP_RES]
    leave
    ret
.no_kw:
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_TypeError_type, "_struct.pack() takes no keyword arguments", .fail
.no_fmt:
    FAIL exc_TypeError_type, "pack expected at least 1 argument, got 0", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC st_fn_pack

;; st_pack_into_too_few(rdi = how many of buffer and offset were given)
;;   -> nothing; struct.error is pending
DEF_FUNC_LOCAL st_pack_into_too_few
    CSTRING rax, "pack_into expected buffer argument"
    test rdi, rdi
    jz .raise
    CSTRING rax, "pack_into expected offset argument"
.raise:
    mov rdi, rax
    call st_mod_set_error
    leave
    ret
END_FUNC st_pack_into_too_few

;; st_fn_pack_into(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
SFPI_ARGS  equ 8
SFPI_NARGS equ 16
SFPI_ST    equ 24
SFPI_RES   equ 32
SFPI_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL st_fn_pack_into, SFPI_FRAME
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .no_kw
    cmp rsi, 3
    jl .too_few
    mov [rbp - SFPI_ARGS], rdi
    mov [rbp - SFPI_NARGS], rsi
    mov rdi, [rdi]
    call st_cache_get
    ERR_NULL .fail
    mov [rbp - SFPI_ST], rax
    mov r9, [rbp - SFPI_ARGS]
    mov rdi, rax
    mov rsi, [r9 + ARG1]        ; buffer
    mov rdx, [r9 + ARG2]        ; offset
    lea rcx, [r9 + ARG3]        ; items
    mov r8, [rbp - SFPI_NARGS]
    sub r8, 3
    call st_pack_into_core      ; err: 0 propagated in rax after decref
    mov [rbp - SFPI_RES], rax
    mov rdi, [rbp - SFPI_ST]
    call obj_decref
    mov rax, [rbp - SFPI_RES]
    leave
    ret
.no_kw:
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_TypeError_type, "_struct.pack_into() takes no keyword arguments", .fail
.too_few:
    test rsi, rsi
    jz .no_fmt
    mov [rbp - SFPI_NARGS], rsi
    mov rdi, [rdi]
    call st_cache_get           ; a bad format is reported first
    ERR_NULL .fail
    mov rdi, rax
    call obj_decref
    mov rdi, [rbp - SFPI_NARGS]
    dec rdi
    call st_pack_into_too_few
    jmp .fail
.no_fmt:
    FAIL exc_TypeError_type, "missing format argument", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC st_fn_pack_into

;; st_fn_unpack(rdi = args, rsi = nargs) -> rax = tuple or 0
;; Fails: 0
SFU_BUF   equ 8
SFU_ST    equ 16
SFU_RES   equ 24
SFU_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL st_fn_unpack, SFU_FRAME
    mov rax, [rdi + ARG1]
    mov [rbp - SFU_BUF], rax
    mov rdi, [rdi]
    call st_cache_get
    ERR_NULL .fail
    mov [rbp - SFU_ST], rax
    mov rdi, rax
    mov rsi, [rbp - SFU_BUF]
    call st_unpack_core         ; err: 0 propagated in rax after decref
    mov [rbp - SFU_RES], rax
    mov rdi, [rbp - SFU_ST]
    call obj_decref
    mov rax, [rbp - SFU_RES]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC st_fn_unpack

;; st_fn_unpack_from(rdi = args, rsi = nargs) -> rax = tuple or 0
;; _struct.unpack_from(format, /, buffer, offset=0)
;; Fails: 0
SFUF_ARGS  equ 8
SFUF_OUT1  equ 16               ; slot 1: offset
SFUF_OUT0  equ 24               ; slot 0: buffer (lowest addr)
SFUF_ST    equ 32
SFUF_RES   equ 40
SFUF_FRAME equ 48               ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL st_fn_unpack_from, SFUF_FRAME
    mov [rbp - SFUF_ARGS], rdi
    ; Fast path: no kwargs
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .kw
    cmp rsi, 2
    je .fast2
    cmp rsi, 3
    je .fast3
    jmp .bad_arity
.fast2:
    mov rax, [rdi + ARG1]
    mov [rbp - SFUF_OUT0], rax
    mov qword [rbp - SFUF_OUT1], 0
    jmp .run
.fast3:
    mov rax, [rdi + ARG1]
    mov [rbp - SFUF_OUT0], rax
    mov rax, [rdi + ARG2]
    mov [rbp - SFUF_OUT1], rax
    jmp .run

.kw:
    ; npos must be >= 1 for positional-only format
    mov rax, [gs:ThreadState.kw_names_pending]
    mov rcx, [rax + PyTupleObject.ob_size]
    mov rdx, rsi
    sub rdx, rcx
    cmp rdx, 1
    jl .missing_fmt

    mov qword [rbp - SFUF_OUT0], 0
    mov qword [rbp - SFUF_OUT1], 0
    add rdi, 8
    dec rsi
    lea rdx, [rel st_kw_unpack_from]
    lea rcx, [rbp - SFUF_OUT0]
    lea r8, [rel st_n_unpack_from]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 2
    jg .too_many
    mov rcx, [rbp - SFUF_ARGS]
    add rcx, 8
    xor r8d, r8d
.copy_pos:
    cmp r8, rax
    jge .chk_buf
    lea r9, [rbp - SFUF_OUT0]
    cmp qword [r9 + r8*8], 0
    jne .dup
    mov r10, [rcx + r8*8]
    mov [r9 + r8*8], r10
    inc r8
    jmp .copy_pos
.chk_buf:
    cmp qword [rbp - SFUF_OUT0], 0
    je .missing_buf

.run:
    mov rdi, [rbp - SFUF_ARGS]
    mov rdi, [rdi]              ; format
    call st_cache_get
    ERR_NULL .fail
    mov [rbp - SFUF_ST], rax
    mov rdi, rax
    mov rsi, [rbp - SFUF_OUT0]
    mov rdx, [rbp - SFUF_OUT1]
    call st_unpack_from_core    ; err: 0 propagated in rax after decref
    mov [rbp - SFUF_RES], rax
    mov rdi, [rbp - SFUF_ST]
    call obj_decref
    mov rax, [rbp - SFUF_RES]
    leave
    ret

.bad_arity:
    test rsi, rsi
    jz .missing_fmt
    cmp rsi, 1
    je .missing_buf
.too_many:
    FAIL exc_TypeError_type, "unpack_from() takes at most 3 arguments", .fail
.dup:
    FAIL exc_TypeError_type, "argument given by name and position", .fail
.missing_fmt:
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_TypeError_type, "unpack_from() missing required argument 'format' (pos 1)", .fail
.missing_buf:
    FAIL exc_TypeError_type, "unpack_from() missing required argument 'buffer' (pos 2)", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC st_fn_unpack_from

;; st_fn_iter_unpack(rdi = args, rsi = nargs) -> rax = iterator or 0
;; Fails: 0
SFIU_BUF   equ 8
SFIU_ST    equ 16
SFIU_RES   equ 24
SFIU_FRAME equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL st_fn_iter_unpack, SFIU_FRAME
    mov rax, [rdi + ARG1]
    mov [rbp - SFIU_BUF], rax
    mov rdi, [rdi]
    call st_cache_get
    ERR_NULL .fail
    mov [rbp - SFIU_ST], rax
    mov rdi, rax
    mov rsi, [rbp - SFIU_BUF]
    call st_iter_unpack_core    ; err: 0 propagated in rax after decref
    mov [rbp - SFIU_RES], rax
    mov rdi, [rbp - SFIU_ST]
    call obj_decref
    mov rax, [rbp - SFIU_RES]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC st_fn_iter_unpack

;; st_fn_clearcache(rdi = args, rsi = nargs) -> rax = None
DEF_FUNC_LOCAL st_fn_clearcache, 8 ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax
    RT_LOCK_GATED st_cache_lock
    mov rdi, [rel st_cache_dict]
    mov [rel st_cache_dict], rbx
    RT_UNLOCK_GATED st_cache_lock
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
END_FUNC st_fn_clearcache

;; ============================================================================
;; st_make_error_type() -> rax = PyTypeObject* (_struct.error)
;; ============================================================================
SME_NAME  equ 8
SME_BASES equ 16
SME_NS    equ 24
SME_KEY   equ 32
SME_VAL   equ 40
SME_RES   equ 48
SME_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL st_make_error_type, SME_FRAME
    lea rdi, [rel st_n_error]
    call str_from_cstr_heap
    mov [rbp - SME_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - SME_BASES], rax
    lea rcx, [rel exc_Exception_type]
    INCREF rcx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    call dict_new
    mov [rbp - SME_NS], rax

    lea rdi, [rel st_n_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - SME_KEY], rax
    lea rdi, [rel st_n_module]
    call str_from_cstr_heap
    mov [rbp - SME_VAL], rax
    mov rdi, [rbp - SME_NS]
    mov rsi, [rbp - SME_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - SME_KEY]
    call obj_decref
    mov rdi, [rbp - SME_VAL]
    call obj_decref

    lea rdi, [rel st_n_dunder_qname]
    call str_from_cstr_heap
    mov [rbp - SME_KEY], rax
    mov rdi, [rbp - SME_NS]
    mov rsi, rax
    mov rdx, [rbp - SME_NAME]
    call dict_set_str
    mov rdi, [rbp - SME_KEY]
    call obj_decref

    mov rdi, [rbp - SME_NAME]
    mov rsi, [rbp - SME_BASES]
    mov rdx, [rbp - SME_NS]
    call type_from_parts
    mov [rbp - SME_RES], rax

    mov rdi, [rbp - SME_NAME]
    call obj_decref
    mov rdi, [rbp - SME_BASES]
    call obj_decref

    mov rax, [rbp - SME_RES]
    leave
    ret
END_FUNC st_make_error_type

;; ============================================================================
;; st_add_fn(rdi = dict, rsi = name cstr, rdx = fn ptr, rcx = modname str,
;;           r8 = min_args, r9 = max_args; r8=-1 means kw-accepting) -> void
;; ============================================================================
SAF_DICT  equ 8
SAF_NAME  equ 16
SAF_MOD   equ 24
SAF_VAL   equ 32
SAF_KEY   equ 40
SAF_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL st_add_fn, SAF_FRAME
    mov [rbp - SAF_DICT], rdi
    mov [rbp - SAF_NAME], rsi
    mov [rbp - SAF_MOD], rcx

    cmp r8, -1
    je .make_kw
    mov rdi, rdx
    mov rdx, r8
    mov rcx, r9
    call builtin_func_new_checked
    jmp .wire
.make_kw:
    mov rdi, rdx
    call builtin_func_new_kw

.wire:
    mov rcx, [rbp - SAF_MOD]
    INCREF rcx
    mov [rax + PyBuiltinObject.func_module], rcx
    mov [rbp - SAF_VAL], rax

    mov rdi, [rbp - SAF_NAME]
    call str_from_cstr_heap
    mov [rbp - SAF_KEY], rax
    mov rdi, [rbp - SAF_DICT]
    mov rsi, rax
    mov rdx, [rbp - SAF_VAL]
    call dict_set_str
    mov rdi, [rbp - SAF_KEY]
    call obj_decref
    mov rdi, [rbp - SAF_VAL]
    call obj_decref
    leave
    ret
END_FUNC st_add_fn

;; ============================================================================
;; struct_module_create() -> rax = PyModuleObject* (_struct)
;; ============================================================================
SMC_MODNAME equ 8
SMC_KEY     equ 16
SMC_VAL     equ 24
SMC_FRAME   equ 32              ; + 2 pushes (rbx, r12) = 48, 16-aligned
global struct_module_create
DEF_FUNC struct_module_create, SMC_FRAME
    push rbx
    push r12

    ; 1. Initialize unpackiter_type.tp_dict (once)
    lea rax, [rel unpackiter_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .types_ready

    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel st_n_dunder_iter]
    lea rdx, [rel unpackiter_method_iter]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel st_n_dunder_next]
    lea rdx, [rel builtin_next_fn]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    mov rdi, rbx
    lea rsi, [rel st_n_lenhint]
    lea rdx, [rel unpackiter_length_hint]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked
    lea rax, [rel unpackiter_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 2. Initialize struct_type.tp_dict
    call dict_new
    mov rbx, rax

    ; Read-only getsets: format, size
    lea rdi, [rel st_n_format]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    lea rdi, [rel struct_get_format]
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov [rbp - SMC_VAL], rax
    lea rcx, [rel struct_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, rbx
    mov rsi, [rbp - SMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rdi, [rbp - SMC_VAL]
    call obj_decref

    lea rdi, [rel st_n_size]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    lea rdi, [rel struct_get_size]
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov [rbp - SMC_VAL], rax
    lea rcx, [rel struct_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, rbx
    mov rsi, [rbp - SMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rdi, [rbp - SMC_VAL]
    call obj_decref

    ; __new__ (staticmethod) and __init__ (kw-accepting)
    mov rdi, rbx
    lea rsi, [rel struct_method_new]
    call add_new_staticmethod

    mov rdi, rbx
    lea rsi, [rel st_n_dunder_init]
    lea rdx, [rel struct_method_init]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    ; Methods: pack, pack_into, unpack, unpack_from, iter_unpack
    mov rdi, rbx
    lea rsi, [rel st_n_pack]
    lea rdx, [rel struct_method_pack]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel st_n_pack_into]
    lea rdx, [rel struct_method_pack_into]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel st_n_unpack]
    lea rdx, [rel struct_method_unpack]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel st_n_unpack_from]
    lea rdx, [rel struct_method_unpack_from]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    mov rdi, rbx
    lea rsi, [rel st_n_iter_unpack]
    lea rdx, [rel struct_method_iter_unpack]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    CSTRING rdi, "__module__"
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    lea rdi, [rel st_n_module]
    call str_from_cstr_heap
    mov [rbp - SMC_VAL], rax
    mov rdi, rbx
    mov rsi, [rbp - SMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rdi, [rbp - SMC_VAL]
    call obj_decref

    lea rax, [rel struct_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

.types_ready:
    ; 3. Build _struct module dict
    call dict_new
    mov r12, rax

    lea rdi, [rel st_n_module]
    call str_from_cstr_heap
    mov [rbp - SMC_MODNAME], rax

    ; __doc__
    lea rdi, [rel st_n_dunder_doc]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    lea rdi, [rel st_s_doc]
    call str_from_cstr_heap
    mov [rbp - SMC_VAL], rax
    mov rdi, r12
    mov rsi, [rbp - SMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rdi, [rbp - SMC_VAL]
    call obj_decref

    ; error(Exception)
    cmp qword [rel st_error_type], 0
    jne .have_err
    call st_make_error_type
    mov [rel st_error_type], rax
.have_err:
    mov rbx, [rel st_error_type]
    lea rdi, [rel st_n_error]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref

    ; Struct type
    lea rdi, [rel st_n_Struct]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel struct_type]
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref

    ; Module functions
    mov rdi, r12
    lea rsi, [rel st_n_calcsize]
    lea rdx, [rel st_fn_calcsize]
    mov rcx, [rbp - SMC_MODNAME]
    mov r8d, 1
    mov r9d, 1
    call st_add_fn

    mov rdi, r12
    lea rsi, [rel st_n_pack]
    lea rdx, [rel st_fn_pack]
    mov rcx, [rbp - SMC_MODNAME]
    mov r8, -1
    call st_add_fn

    mov rdi, r12
    lea rsi, [rel st_n_pack_into]
    lea rdx, [rel st_fn_pack_into]
    mov rcx, [rbp - SMC_MODNAME]
    mov r8, -1
    call st_add_fn

    mov rdi, r12
    lea rsi, [rel st_n_unpack]
    lea rdx, [rel st_fn_unpack]
    mov rcx, [rbp - SMC_MODNAME]
    mov r8d, 2
    mov r9d, 2
    call st_add_fn

    mov rdi, r12
    lea rsi, [rel st_n_unpack_from]
    lea rdx, [rel st_fn_unpack_from]
    mov rcx, [rbp - SMC_MODNAME]
    mov r8, -1
    call st_add_fn

    mov rdi, r12
    lea rsi, [rel st_n_iter_unpack]
    lea rdx, [rel st_fn_iter_unpack]
    mov rcx, [rbp - SMC_MODNAME]
    mov r8d, 2
    mov r9d, 2
    call st_add_fn

    mov rdi, r12
    lea rsi, [rel st_n_clearcache]
    lea rdx, [rel st_fn_clearcache]
    mov rcx, [rbp - SMC_MODNAME]
    xor r8d, r8d
    xor r9d, r9d
    call st_add_fn

    mov rdi, [rbp - SMC_MODNAME]
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - SMC_MODNAME]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC struct_module_create

section .data

align 8
global struct_type
struct_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq st_tp_name                       ; tp_name
    dq PyStructObject_size              ; tp_basicsize
    dq struct_dealloc                   ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init (in tp_dict)
    dq type_call                        ; tp_new (routes through __new__ + __init__)
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_WEAKREF | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                                ; tp_bases
    dq struct_traverse                  ; tp_traverse
    dq struct_clear                     ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

align 8
unpackiter_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq st_iter_tp_name                  ; tp_name
    dq PyUnpackIterObject_size          ; tp_basicsize
    dq unpackiter_dealloc               ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq unpackiter_iter                  ; tp_iter
    dq unpackiter_next                  ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new (disallows direct instantiation)
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC                ; tp_flags
    dq 0                                ; tp_bases
    dq unpackiter_traverse              ; tp_traverse
    dq unpackiter_clear                 ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set

section .rodata

st_empty_buf:     db 0

st_tp_name:       db "_struct.Struct", 0
st_iter_tp_name:  db "_struct.unpack_iterator", 0

st_n_module:      db "_struct", 0
st_n_dunder_mod:  db "__module__", 0
st_n_dunder_doc:  db "__doc__", 0
st_n_dunder_qname: db "__qualname__", 0
st_n_dunder_init: db "__init__", 0
st_n_dunder_iter: db "__iter__", 0
st_n_dunder_next: db "__next__", 0
st_n_error:       db "error", 0
st_n_Struct:      db "Struct", 0
st_n_format:      db "format", 0
st_n_size:        db "size", 0
st_n_calcsize:    db "calcsize", 0
st_n_pack:        db "pack", 0
st_n_pack_into:   db "pack_into", 0
st_n_unpack:      db "unpack", 0
st_n_unpack_from: db "unpack_from", 0
st_n_iter_unpack: db "iter_unpack", 0
st_n_clearcache:  db "_clearcache", 0
st_n_lenhint:     db "__length_hint__", 0

st_kw_str_format: db "format", 0
st_kw_str_buffer: db "buffer", 0
st_kw_str_offset: db "offset", 0

align 8
st_kw_format:
    dq st_kw_str_format, 0

align 8
st_kw_unpack_from:
    dq st_kw_str_buffer, st_kw_str_offset, 0

st_s_doc:         db "Functions to convert between Python values and C structs represented as Python bytes objects.", 0
st_e_fmt_type:    db `Struct() argument 1 must be a str or bytes object, not \x01`, 0
st_e_rwbuf:       db `argument must be read-write bytes-like object, not \x01`, 0
st_e_nul:         db "embedded null character", 0
st_e_badchar:     db "bad char in struct format", 0
st_e_toolong:     db "total struct size too long", 0
st_e_dangling:    db "repeat count given without format specifier", 0
st_e_pack_nargs:  db "pack expected %lld items for packing (got %lld)", 0
st_e_pi_nargs:    db "pack_into expected %lld items for packing (got %lld)", 0
st_e_unpack_len:  db "unpack requires a buffer of %lld bytes", 0
st_e_off_oob:     db "offset %lld out of range for %lld-byte buffer", 0
st_e_pi_space:    db "pack_into requires a buffer of at least %llu bytes for packing %lld bytes at offset %lld (actual buffer size is %lld)", 0
st_e_pi_neg:      db "no space to pack %lld bytes at offset %lld", 0
st_e_uf_space:    db "unpack_from requires a buffer of at least %llu bytes for unpacking %lld bytes at offset %lld (actual buffer size is %lld)", 0
st_e_uf_neg:      db "not enough data to unpack %lld bytes at offset %lld", 0
st_e_iter_zero:   db "cannot iteratively unpack with a struct of length 0", 0
st_e_iter_mult:   db "iterative unpacking requires a buffer of a multiple of %lld bytes", 0
