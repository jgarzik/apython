; binascii.asm - native `binascii` built-in module (CPython Modules/binascii.c).
;
; Implements all binary-to-ASCII and ASCII-to-binary conversions directly in
; x86-64-v2 assembly:
;   - Error(ValueError), Incomplete(Exception)
;   - b2a_hex / hexlify, a2b_hex / unhexlify
;   - b2a_base64, a2b_base64
;   - crc32 (via libz), crc_hqx
;   - b2a_qp, a2b_qp
;   - b2a_uu, a2b_uu

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"

extern PyObject_GetBuffer
extern PyBuffer_Release
extern ap_free
extern ap_malloc
extern ap_strcmp
extern builtin_func_new_checked
extern builtin_func_new_kw
extern bytearray_type
extern bytes_from_data
extern bytes_new
extern bytes_type
extern crc32
extern dict_new
extern dict_set_str
extern exc_Exception_type
extern exc_MemoryError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern math_bind_kw_named
extern module_new
extern obj_as_index
extern obj_as_index_object
extern obj_decref
extern obj_is_true
extern set_exception
extern set_type_error_with_name
extern snprintf
extern str_from_cstr_heap
extern str_type
extern tuple_new
extern type_from_parts

section .bss
alignb 8
ba_error_type:      resq 1
ba_incomplete_type: resq 1

section .text

;; ============================================================================
;; ba_set_error(rdi = msg cstr) -> void (installs binascii.Error)
;; ============================================================================
DEF_FUNC_LOCAL ba_set_error
    mov rsi, rdi
    mov rdi, [rel ba_error_type]
    call set_exception
    leave
    ret
END_FUNC ba_set_error

;; ============================================================================
;; ba_get_buffer(rdi = obj Value, rsi = Py_buffer* view, edx = allow_ascii_str)
;;   -> rax = data ptr (or 0 on error), rdx = byte len
;;
;; Fast-paths exact bytes, exact bytearray, and (when allow_ascii_str != 0)
;; str / str subclasses (O(1) ASCII check: ob_size == ob_length).  In those
;; fast paths view->obj is left 0 so ba_release_buffer is a no-op.
;; Otherwise exports via PyObject_GetBuffer(obj, view, PyBUF_SIMPLE).
;; Fails: 0
;; ============================================================================
BGB_OBJ   equ 8
BGB_VIEW  equ 16
BGB_ASCII equ 24
BGB_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ba_get_buffer, BGB_FRAME
    mov [rbp - BGB_OBJ], rdi
    mov [rbp - BGB_VIEW], rsi
    mov [rbp - BGB_ASCII], rdx
    mov qword [rsi + Py_buffer.obj], 0

    V_TEST_PTR rdi, rax
    ja .not_ptr
    mov rax, [rdi + PyObject.ob_type]

    ; Fast path: exact bytes
    IS_TYPE rax, bytes_type
    jne .chk_ba
    mov rdx, [rdi + PyBytesObject.ob_size]
    lea rax, [rdi + PyBytesObject.data]
    leave
    ret

.chk_ba:
    ; Fast path: exact bytearray
    IS_TYPE rax, bytearray_type
    jne .chk_str
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    test rax, rax
    jnz .ba_ret
    lea rax, [rel ba_empty_buf]
.ba_ret:
    leave
    ret

.chk_str:
    ; Check str / str subclass
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .try_buf
    cmp qword [rbp - BGB_ASCII], 0
    je .reject_str
    ; UTF-8 string is pure ASCII iff byte length == codepoint length
    mov rdx, [rdi + PyStrObject.ob_size]
    cmp rdx, [rdi + PyStrObject.ob_length]
    jne .non_ascii
    lea rax, [rdi + PyStrObject.data]
    leave
    ret

.non_ascii:
    FAIL exc_ValueError_type, "string argument should contain only ASCII characters", .fail

.reject_str:
    FAIL exc_TypeError_type, "a bytes-like object is required, not 'str'", .fail

.not_ptr:
    cmp qword [rbp - BGB_ASCII], 0
    jne .a2b_type_err
    lea rdi, [rel ba_e_notbytes]
    mov rsi, [rbp - BGB_OBJ]
    call set_type_error_with_name
    jmp .fail

.try_buf:
    mov rdi, [rbp - BGB_OBJ]
    mov rsi, [rbp - BGB_VIEW]
    mov edx, PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: eax == -1 checked immediately below
    cmp eax, -1
    je .buf_err
    mov rsi, [rbp - BGB_VIEW]
    mov rdx, [rsi + Py_buffer.len]
    mov rax, [rsi + Py_buffer.buf]
    test rax, rax
    jnz .buf_ok
    lea rax, [rel ba_empty_buf]
.buf_ok:
    leave
    ret

.buf_err:
    ; For a2b_* (allow_ascii_str != 0), CPython maps non-buffer and
    ; non-C-contiguous errors to TypeError("argument should be bytes, buffer
    ; or ASCII string, not '...'").
    cmp qword [rbp - BGB_ASCII], 0
    je .fail
    mov rax, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    XDECREF_V rax, rcx
.a2b_type_err:
    lea rdi, [rel ba_e_a2b_type]
    mov rsi, [rbp - BGB_OBJ]
    call set_type_error_with_name
.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC ba_get_buffer

;; ============================================================================
;; ba_release_buffer(rdi = Py_buffer* view) -> void
;; Releases view if view->obj != 0.
;; ============================================================================
DEF_FUNC_LOCAL ba_release_buffer
    cmp qword [rdi + Py_buffer.obj], 0
    je .done
    call PyBuffer_Release
.done:
    leave
    ret
END_FUNC ba_release_buffer

;; ============================================================================
;; ba_arg_u32_mask(rdi = Value) -> rax = uint32 masked value, edx = 1 ok / 0 err
;; Extracts obj.__index__() mod 2^32 for arbitrary-precision ints (CPython 'I'
;; crc32 / crc_hqx seed behavior).
;; ============================================================================
BAU_OBJ   equ 8
BAU_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ba_arg_u32_mask, BAU_FRAME
    call obj_as_index_object
    ERR_NULL .fail
    mov [rbp - BAU_OBJ], rax

    V_IS_INT rax, rcx
    jb .heap_int
    V_TO_I64 rax
    mov eax, eax                ; zero-extend low 32 bits (two's complement mod 2^32)
    mov edx, 1
    leave
    ret

.heap_int:
    mov ecx, dword [rax + PyIntObject.size]
    test ecx, ecx
    jz .zero
    mov rdx, [rax + PyIntObject.d]
    mov eax, dword [rdx]        ; low 32 bits of magnitude
    test ecx, ecx
    jns .dec_ret
    neg eax                     ; -(mag mod 2^32) mod 2^32
    jmp .dec_ret
.zero:
    xor eax, eax
.dec_ret:
    push rax
    sub rsp, 8
    mov rdi, [rbp - BAU_OBJ]
    call obj_decref
    add rsp, 8
    pop rax
    mov eax, eax
    mov edx, 1
    leave
    ret

.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC ba_arg_u32_mask

;; ============================================================================
;; ba_parse_one_kwbool(rdi = args, rsi = nargs, rdx = kw_name cstr,
;;                     rcx = fn_name cstr, r8d = default_bool)
;;   -> rax = data Value (or 0 on error), edx = 0 or 1
;;
;; Parses `(data, /, *, <kw_name>=<default_bool>)`.
;; Fast-paths nargs==1 with no kwargs in 4 instructions.
;; Fails: 0
;; ============================================================================
BPK_ARGS  equ 8
BPK_NARGS equ 16
BPK_KWSTR equ 24
BPK_FNSTR equ 32
BPK_DEF   equ 40
BPK_DATA  equ 48
BPK_OUT   equ 56
BPK_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL ba_parse_one_kwbool, BPK_FRAME
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jnz .has_kw
    cmp rsi, 1
    jne .bad_arity
    mov rax, [rdi]
    mov edx, r8d
    leave
    ret

.has_kw:
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - BPK_ARGS], rdi
    mov [rbp - BPK_NARGS], rsi
    mov [rbp - BPK_KWSTR], rdx
    mov [rbp - BPK_FNSTR], rcx
    mov [rbp - BPK_DEF], r8

    ; npos = nargs - len(kw_names)
    mov r9, [rax + PyTupleObject.ob_size]
    mov r10, rsi
    sub r10, r9                 ; r10 = npos
    cmp r10, 1
    jne .bad_arity_kw

    ; Validate each kwarg (must be at most 1 and match kw_name)
    cmp r9, 1
    jne .bad_kw_count
    mov rdx, [rax + PyTupleObject.ob_item]
    mov r11, [rdx]              ; kw name PyStrObject*
    lea rdi, [r11 + PyStrObject.data]
    mov rsi, [rbp - BPK_KWSTR]
    call ap_strcmp
    test eax, eax
    jnz .bad_kw_name

    mov rdi, [rbp - BPK_ARGS]
    mov rax, [rdi]
    mov [rbp - BPK_DATA], rax
    mov rdi, [rdi + ARG1]       ; kwarg value
    call obj_is_true
    ERR_M1 .fail
    mov edx, eax
    mov rax, [rbp - BPK_DATA]
    leave
    ret

.bad_kw_count:
    ; nkw == 0 is impossible when kw_names_pending != 0, so nkw >= 2 -> unknown kw
.bad_kw_name:
    FAIL exc_TypeError_type, "invalid keyword argument", .fail

.bad_arity:
.bad_arity_kw:
    FAIL exc_TypeError_type, "takes exactly one positional argument", .fail

.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC ba_parse_one_kwbool

;; ============================================================================
;; ba_sep_char(rdi = sep Value) -> rax = ASCII byte 0..127, or -1 on error
;; Matches CPython _Py_strhex_bytes_with_sep / bytes.hex separator validation.
;; Fails: -1
;; ============================================================================
BSC_ARG   equ 8
BSC_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ba_sep_char, BSC_FRAME
    mov [rbp - BSC_ARG], rdi
    V_TEST_PTR rdi, rax
    ja .no_len
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    IS_TYPE rax, bytes_type
    je .is_bytes
    ; Check length first (CPython order)
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .try_map
    mov rcx, [rcx + PySequenceMethods.sq_length]
    test rcx, rcx
    jnz .measure
.try_map:
    mov rcx, [rax + PyTypeObject.tp_as_mapping]
    test rcx, rcx
    jz .no_len
    mov rcx, [rcx + PyMappingMethods.mp_length]
    test rcx, rcx
    jz .no_len
.measure:
    call rcx
    ERR_M1 .fail
    cmp rax, 1
    jne .bad_len
    FAIL exc_TypeError_type, "sep must be str or bytes.", .fail

.is_bytes:
    cmp qword [rdi + PyBytesObject.ob_size], 1
    jne .bad_len
    movzx eax, byte [rdi + PyBytesObject.data]
    leave
    ret

.is_str:
    cmp qword [rdi + PyStrObject.ob_length], 1
    jne .bad_len
    mov rcx, [rdi + PyStrObject.ob_size]
    cmp rcx, 1
    je .str_ascii
    cmp rcx, 2
    jne .not_ascii
    ; Decode 2-byte UTF-8 sequence; accept Latin-1 (<= 0xff) as CPython does
    ; for _Py_strhex_bytes_with_sep.
    movzx eax, byte [rdi + PyStrObject.data]
    movzx edx, byte [rdi + PyStrObject.data + 1]
    and eax, 0x1f
    shl eax, 6
    and edx, 0x3f
    or eax, edx
    cmp eax, 0xff
    ja .not_ascii
    leave
    ret
.str_ascii:
    movzx eax, byte [rdi + PyStrObject.data]
    leave
    ret

.not_ascii:
    FAIL exc_ValueError_type, "sep must be ASCII.", .fail
.bad_len:
    FAIL exc_ValueError_type, "sep must be length 1.", .fail
.no_len:
    lea rdi, [rel ba_e_nolen]
    mov rsi, [rbp - BSC_ARG]
    call set_type_error_with_name
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ba_sep_char

;; ============================================================================
;; ba_b2a_hex_fn(rdi = args, rsi = nargs) -> rax = PyBytesObject* or 0
;; binascii.b2a_hex(data, sep=..., bytes_per_sep=1) / binascii.hexlify(...)
;; Fails: 0
;; ============================================================================
BHX_ARGS  equ 8
BHX_NARGS equ 16
BHX_OUT0  equ 24                ; data
BHX_OUT1  equ 32                ; sep (0 = not given)
BHX_OUT2  equ 40                ; bytes_per_sep (0 = not given)
BHX_PTR   equ 48
BHX_LEN   equ 56
BHX_SEP   equ 64
BHX_GRP   equ 72
BHX_RIGHT equ 80
BHX_RES   equ 88
BHX_VIEW  equ 192               ; 96-byte Py_buffer at [rbp - 192]
BHX_FRAME equ 192               ; + 2 pushes (rbx, r12) = 208, 16-aligned
DEF_FUNC_LOCAL ba_b2a_hex_fn, BHX_FRAME
    push rbx
    push r12

    ; Ultra-fast path: 1 positional arg, no kwargs
    cmp qword [gs:ThreadState.kw_names_pending], 0
    jne .parse_kw
    cmp rsi, 1
    jne .parse_kw
    mov rdi, [rdi]
    lea rsi, [rbp - BHX_VIEW]
    xor edx, edx
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - BHX_PTR], rax
    mov [rbp - BHX_LEN], rdx
    mov qword [rbp - BHX_SEP], -1
    jmp .encode_nosep

.parse_kw:
    mov [rbp - BHX_ARGS], rdi
    mov [rbp - BHX_NARGS], rsi
    mov qword [rbp - BHX_OUT0], 0
    mov qword [rbp - BHX_OUT1], 0
    mov qword [rbp - BHX_OUT2], 0
    lea rdx, [rel ba_kw_b2a_hex]
    lea rcx, [rbp - BHX_OUT2]
    ; Wait: math_bind_kw_named stores out[0]=data, out[1]=sep, out[2]=bytes_per_sep
    ; at increasing addresses from rcx! So out[0] must be at lowest address.
    ; Layout: [rbp - BHX_OUT2] = slot 0 (data), [rbp - BHX_OUT1] = slot 1 (sep),
    ;         [rbp - BHX_OUT0] = slot 2 (bytes_per_sep).
    lea r8, [rel ba_n_b2a_hex]
    call math_bind_kw_named
    ERR_M1 .fail
    ; rax = npos
    cmp rax, 3
    jg .too_many
    mov rcx, [rbp - BHX_ARGS]
    xor r8d, r8d
.copy_pos:
    cmp r8, rax
    jge .check_req
    lea r9, [rbp - BHX_OUT2]
    cmp qword [r9 + r8*8], 0
    jne .dup_arg
    mov r10, [rcx + r8*8]
    mov [r9 + r8*8], r10
    inc r8
    jmp .copy_pos

.check_req:
    mov rdi, [rbp - BHX_OUT2]   ; slot 0 = data
    test rdi, rdi
    jz .missing_data

    ; Parse optional sep (slot 1 = [rbp - BHX_OUT1])
    mov qword [rbp - BHX_SEP], -1
    mov qword [rbp - BHX_GRP], 1
    mov qword [rbp - BHX_RIGHT], 1
    mov rdi, [rbp - BHX_OUT1]
    test rdi, rdi
    jz .no_sep_arg
    call ba_sep_char
    ERR_M1 .fail
    mov [rbp - BHX_SEP], rax

    ; Parse optional bytes_per_sep (slot 2 = [rbp - BHX_OUT0])
    mov rdi, [rbp - BHX_OUT0]
    test rdi, rdi
    jz .get_buf_sep
    call obj_as_index           ; err: checked via ERR_M1 below
    ERR_M1 .fail
    test rax, rax
    jz .disable_sep
    jg .bps_pos
    ; Negative: group from left; handle INT64_MIN safely
    mov qword [rbp - BHX_RIGHT], 0
    neg rax
    jns .bps_store
    mov rax, 0x7fffffffffffffff
    jmp .bps_store
.bps_pos:
    mov qword [rbp - BHX_RIGHT], 1
.bps_store:
    mov [rbp - BHX_GRP], rax
    jmp .get_buf_sep

.disable_sep:
    mov qword [rbp - BHX_SEP], -1
    jmp .get_buf_sep

.no_sep_arg:
    ; If bytes_per_sep was passed without sep, CPython still validates it via
    ; obj_as_index (or accepts int) and ignores it since sep is absent.
    mov rdi, [rbp - BHX_OUT0]
    test rdi, rdi
    jz .get_buf_sep
    call obj_as_index           ; err: checked via ERR_M1 below
    ERR_M1 .fail

.get_buf_sep:
    mov rdi, [rbp - BHX_OUT2]
    lea rsi, [rbp - BHX_VIEW]
    xor edx, edx
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - BHX_PTR], rax
    mov [rbp - BHX_LEN], rdx

    cmp qword [rbp - BHX_SEP], 0
    jge .encode_sep

.encode_nosep:
    mov r12, [rbp - BHX_LEN]    ; n
    lea rdi, [r12 + r12]        ; 2 * n
    call bytes_new
    mov rbx, rax
    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - BHX_PTR]
    lea r8, [rel ba_hex_lut2]
    mov rcx, r12
    test rcx, rcx
    jz .nosep_done
.nosep_loop:
    movzx eax, byte [rsi]
    movzx edx, word [r8 + rax*2]
    mov [rdi], dx
    inc rsi
    add rdi, 2
    dec rcx
    jnz .nosep_loop
.nosep_done:
    lea rdi, [rbp - BHX_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.encode_sep:
    mov r12, [rbp - BHX_LEN]    ; n
    test r12, r12
    jz .sep_empty
    ; Number of separators = (n - 1) / group
    lea rax, [r12 - 1]
    xor edx, edx
    div qword [rbp - BHX_GRP]   ; rax = nseps
    lea rdi, [r12 + r12]
    add rdi, rax                ; out_len = 2*n + nseps
    call bytes_new
    mov rbx, rax

    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - BHX_PTR]
    lea r8, [rel ba_hex_lut2]
    mov r9, [rbp - BHX_SEP]
    mov r10, [rbp - BHX_GRP]
    ; Compute initial countdown to first separator:
    ;   from_right: rem = n % group; first = rem if rem else group
    ;   from_left:  first = group
    mov r11, r10
    cmp qword [rbp - BHX_RIGHT], 0
    je .sep_have_cnt
    mov rax, r12
    xor edx, edx
    div r10
    test rdx, rdx
    jz .sep_have_cnt
    mov r11, rdx
.sep_have_cnt:
    mov rcx, r12
.sep_loop:
    movzx eax, byte [rsi]
    movzx edx, word [r8 + rax*2]
    mov [rdi], dx
    inc rsi
    add rdi, 2
    dec rcx
    jz .sep_done
    dec r11
    jnz .sep_loop
    mov [rdi], r9b
    inc rdi
    mov r11, r10
    jmp .sep_loop

.sep_empty:
    xor edi, edi
    call bytes_new
    mov rbx, rax
.sep_done:
    lea rdi, [rbp - BHX_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.too_many:
    FAIL exc_TypeError_type, "b2a_hex() takes at most 3 arguments", .fail
.dup_arg:
    FAIL exc_TypeError_type, "argument given by name and position", .fail
.missing_data:
    FAIL exc_TypeError_type, "b2a_hex() missing required argument 'data' (pos 1)", .fail
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_b2a_hex_fn

;; ============================================================================
;; ba_a2b_hex_fn(rdi = args, rsi = nargs) -> rax = PyBytesObject* or 0
;; binascii.a2b_hex(hexstr, /) / binascii.unhexlify(hexstr, /)
;; Fails: 0
;; ============================================================================
AHX_PTR   equ 8
AHX_LEN   equ 16
AHX_VIEW  equ 112               ; 96-byte Py_buffer at [rbp - 112]
AHX_FRAME equ 112               ; + 2 pushes (rbx, r12) = 128, 16-aligned
DEF_FUNC_LOCAL ba_a2b_hex_fn, AHX_FRAME
    push rbx
    push r12

    mov rdi, [rdi]
    lea rsi, [rbp - AHX_VIEW]
    mov edx, 1                  ; allow ASCII str
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - AHX_PTR], rax
    mov [rbp - AHX_LEN], rdx

    test dl, 1
    jnz .odd_len

    mov r12, rdx
    shr r12, 1                  ; out_len = len / 2
    mov rdi, r12
    call bytes_new
    mov rbx, rax

    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - AHX_PTR]
    lea r8, [rel ba_hex_dec]
    mov rcx, r12
    test rcx, rcx
    jz .done
.loop:
    movzx eax, byte [rsi]
    movzx edx, byte [rsi + 1]
    movzx eax, byte [r8 + rax]
    movzx edx, byte [r8 + rdx]
    mov r9d, eax
    or r9d, edx
    test r9d, 0xf0
    jnz .bad_digit
    shl eax, 4
    or eax, edx
    mov [rdi], al
    add rsi, 2
    inc rdi
    dec rcx
    jnz .loop

.done:
    lea rdi, [rbp - AHX_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.bad_digit:
    mov rdi, rbx
    call obj_decref
    lea rdi, [rbp - AHX_VIEW]
    call ba_release_buffer
    lea rdi, [rel ba_e_nonhex]
    call ba_set_error
    jmp .fail

.odd_len:
    lea rdi, [rbp - AHX_VIEW]
    call ba_release_buffer
    lea rdi, [rel ba_e_oddhex]
    call ba_set_error
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_a2b_hex_fn

;; ============================================================================
;; ba_b2a_base64_fn(rdi = args, rsi = nargs) -> rax = PyBytesObject* or 0
;; binascii.b2a_base64(data, /, *, newline=True)
;; Fails: 0
;; ============================================================================
BB64_PTR   equ 8
BB64_LEN   equ 16
BB64_NL    equ 24
BB64_VIEW  equ 128              ; 96-byte Py_buffer at [rbp - 128]
BB64_FRAME equ 128              ; + 2 pushes (rbx, r12) = 144, 16-aligned
DEF_FUNC_LOCAL ba_b2a_base64_fn, BB64_FRAME
    push rbx
    push r12

    lea rdx, [rel ba_kw_newline]
    lea rcx, [rel ba_n_b2a_base64]
    mov r8d, 1                  ; default newline=True
    call ba_parse_one_kwbool
    ERR_NULL .fail
    mov [rbp - BB64_NL], rdx

    mov rdi, rax
    lea rsi, [rbp - BB64_VIEW]
    xor edx, edx
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - BB64_PTR], rax
    mov [rbp - BB64_LEN], rdx

    ; out_len = ((len + 2) / 3) * 4 + newline
    mov r12, rdx
    lea rax, [r12 + 2]
    xor edx, edx
    mov ecx, 3
    div rcx
    shl rax, 2
    add rax, [rbp - BB64_NL]
    mov rdi, rax
    call bytes_new
    mov rbx, rax

    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - BB64_PTR]
    lea r8, [rel ba_b64_enc]
    mov rcx, r12

    ; Main loop: 3 input bytes -> 4 output bytes
    cmp rcx, 3
    jb .tail
.loop3:
    movzx eax, byte [rsi]
    movzx edx, byte [rsi + 1]
    movzx r9d, byte [rsi + 2]
    shl eax, 16
    shl edx, 8
    or eax, edx
    or eax, r9d

    mov edx, eax
    shr edx, 18
    mov r9b, [r8 + rdx]
    mov [rdi], r9b

    mov edx, eax
    shr edx, 12
    and edx, 0x3f
    mov r9b, [r8 + rdx]
    mov [rdi + 1], r9b

    mov edx, eax
    shr edx, 6
    and edx, 0x3f
    mov r9b, [r8 + rdx]
    mov [rdi + 2], r9b

    and eax, 0x3f
    mov r9b, [r8 + rax]
    mov [rdi + 3], r9b

    add rsi, 3
    add rdi, 4
    sub rcx, 3
    cmp rcx, 3
    jae .loop3

.tail:
    test rcx, rcx
    jz .maybe_nl
    cmp rcx, 1
    je .tail1
    ; 2 bytes left
    movzx eax, byte [rsi]
    movzx edx, byte [rsi + 1]
    shl eax, 10
    shl edx, 2
    or eax, edx
    mov edx, eax
    shr edx, 12
    mov r9b, [r8 + rdx]
    mov [rdi], r9b
    mov edx, eax
    shr edx, 6
    and edx, 0x3f
    mov r9b, [r8 + rdx]
    mov [rdi + 1], r9b
    and eax, 0x3f
    mov r9b, [r8 + rax]
    mov [rdi + 2], r9b
    mov byte [rdi + 3], '='
    add rdi, 4
    jmp .maybe_nl

.tail1:
    movzx eax, byte [rsi]
    mov edx, eax
    shr edx, 2
    mov r9b, [r8 + rdx]
    mov [rdi], r9b
    and eax, 0x03
    shl eax, 4
    mov r9b, [r8 + rax]
    mov [rdi + 1], r9b
    mov word [rdi + 2], 0x3d3d  ; "=="
    add rdi, 4

.maybe_nl:
    cmp qword [rbp - BB64_NL], 0
    je .done
    mov byte [rdi], 0x0a

.done:
    lea rdi, [rbp - BB64_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_b2a_base64_fn

;; ============================================================================
;; ba_a2b_base64_fn(rdi = args, rsi = nargs) -> rax = PyBytesObject* or 0
;; binascii.a2b_base64(data, /, *, strict_mode=False)
;;
;; Uses a fast 4-char quad loop on clean base64 runs and drops into CPython's
;; exact byte-by-byte state machine on '=', whitespace/junk, or tail bytes.
;; Fails: 0
;; ============================================================================
AB64_PTR    equ 8
AB64_LEN    equ 16
AB64_STRICT equ 24
AB64_ALLOC  equ 32
AB64_OUT    equ 40
AB64_MSGBUF equ 176             ; 128-byte snprintf buffer at [rbp - 176]
AB64_VIEW   equ 272             ; 96-byte Py_buffer at [rbp - 272]
AB64_FRAME  equ 272             ; + 4 pushes (rbx, r12, r13, r14) = 304, 16-aligned
DEF_FUNC_LOCAL ba_a2b_base64_fn, AB64_FRAME
    push rbx
    push r12
    push r13
    push r14

    lea rdx, [rel ba_kw_strict]
    lea rcx, [rel ba_n_a2b_base64]
    xor r8d, r8d                ; default strict_mode=False
    call ba_parse_one_kwbool
    ERR_NULL .fail
    mov [rbp - AB64_STRICT], rdx

    mov rdi, rax
    lea rsi, [rbp - AB64_VIEW]
    mov edx, 1                  ; allow ASCII str
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - AB64_PTR], rax
    mov [rbp - AB64_LEN], rdx

    ; strict_mode rejects leading '='
    cmp qword [rbp - AB64_STRICT], 0
    je .alloc_out
    test rdx, rdx
    jz .alloc_out
    cmp byte [rax], '='
    je .err_leading_pad

.alloc_out:
    ; Max decoded size for n bytes is ((n + 3) / 4) * 3
    mov r12, [rbp - AB64_LEN]
    lea rax, [r12 + 3]
    shr rax, 2
    lea rax, [rax + rax*2]
    mov [rbp - AB64_ALLOC], rax
    mov rdi, rax
    call bytes_new
    mov rbx, rax
    mov [rbp - AB64_OUT], rax

    ; Register state:
    ;   rsi = current src ptr
    ;   r13 = src end ptr (ptr + len)
    ;   rdi = current dst ptr
    ;   r8  = ba_b64_dec LUT
    ;   r12d = quad_pos (0..3)
    ;   r14d = leftchar
    ;   r10d = pads
    ;   r11d = padding_started (0/1)
    mov rsi, [rbp - AB64_PTR]
    mov r13, rsi
    add r13, [rbp - AB64_LEN]
    lea rdi, [rbx + PyBytesObject.data]
    lea r8, [rel ba_b64_dec]
    xor r12d, r12d              ; quad_pos = 0
    xor r14d, r14d              ; leftchar = 0
    xor r10d, r10d              ; pads = 0
    xor r11d, r11d              ; padding_started = 0

.fast_check:
    ; Fast 4-char quad loop when quad_pos == 0 and !padding_started
    test r12d, r12d
    jnz .slow_loop
    test r11d, r11d
    jnz .slow_loop
.fast_loop:
    lea rax, [rsi + 4]
    cmp rax, r13
    ja .slow_loop
    movzx eax, byte [rsi]
    movzx ecx, byte [rsi + 1]
    movzx edx, byte [rsi + 2]
    movzx r9d, byte [rsi + 3]
    movzx eax, byte [r8 + rax]
    movzx ecx, byte [r8 + rcx]
    movzx edx, byte [r8 + rdx]
    movzx r9d, byte [r8 + r9]
    ; All 4 valid iff ((eax | ecx | edx | r9d) & 0xc0) == 0
    push r10
    mov r10d, eax
    or r10d, ecx
    or r10d, edx
    or r10d, r9d
    test r10d, 0xc0
    pop r10
    jnz .slow_loop

    ; Pack 3 bytes:
    ;   out[0] = (eax << 2) | (ecx >> 4)
    ;   out[1] = (ecx << 4) | (edx >> 2)
    ;   out[2] = (edx << 6) | r9d
    shl eax, 18
    shl ecx, 12
    shl edx, 6
    or eax, ecx
    or eax, edx
    or eax, r9d
    mov ecx, eax
    shr ecx, 16
    mov [rdi], cl
    mov [rdi + 1], ah
    mov [rdi + 2], al
    add rsi, 4
    add rdi, 3
    jmp .fast_loop

.slow_loop:
    cmp rsi, r13
    jae .eof
    movzx eax, byte [rsi]
    inc rsi
    movzx ecx, byte [r8 + rax]
    cmp cl, 0xfe                ; '='
    je .is_pad
    cmp cl, 0xff                ; non-base64
    je .is_invalid

    ; Valid base64 digit in ecx (0..63)
    cmp qword [rbp - AB64_STRICT], 0
    je .digit_ok
    test r11d, r11d
    jnz .err_discontinuous
.digit_ok:
    xor r10d, r10d              ; pads = 0
    test r12d, r12d
    jz .qp0
    cmp r12d, 1
    je .qp1
    cmp r12d, 2
    je .qp2
    ; quad_pos == 3 -> emits byte, quad_pos = 0
    shl r14d, 6
    or r14d, ecx
    mov [rdi], r14b
    inc rdi
    xor r12d, r12d
    xor r14d, r14d
    jmp .fast_check

.qp0:
    mov r12d, 1
    mov r14d, ecx
    jmp .slow_loop

.qp1:
    mov r12d, 2
    shl r14d, 2
    mov eax, ecx
    shr eax, 4
    or eax, r14d
    mov [rdi], al
    inc rdi
    mov r14d, ecx
    and r14d, 0x0f
    jmp .slow_loop

.qp2:
    mov r12d, 3
    shl r14d, 4
    mov eax, ecx
    shr eax, 2
    or eax, r14d
    mov [rdi], al
    inc rdi
    mov r14d, ecx
    and r14d, 0x03
    jmp .slow_loop

.is_pad:
    mov r11d, 1                 ; padding_started = 1
    cmp qword [rbp - AB64_STRICT], 0
    je .pad_count
    test r12d, r12d
    jz .err_excess_pad
.pad_count:
    inc r10d
    cmp r12d, 2
    jb .slow_loop
    lea eax, [r12d + r10d]
    cmp eax, 4
    jb .slow_loop
    ; Complete padded quad terminates decode
    cmp qword [rbp - AB64_STRICT], 0
    je .finish
    cmp rsi, r13
    jb .err_excess_data
    jmp .finish

.is_invalid:
    cmp qword [rbp - AB64_STRICT], 0
    jne .err_only_b64
    jmp .slow_loop

.eof:
    cmp r12d, 1
    je .err_mod4_1
    test r12d, r12d
    jnz .err_bad_pad

.finish:
    ; Actual written byte count = rdi - &rbx->data
    lea rcx, [rbx + PyBytesObject.data]
    sub rdi, rcx                ; rdi = written
    mov rax, [rbp - AB64_ALLOC]
    sub rax, rdi                ; slack = alloc - written
    cmp rax, 64
    ja .shrink_copy
    mov [rbx + PyBytesObject.ob_size], rdi
    mov byte [rbx + PyBytesObject.data + rdi], 0
    lea rdi, [rbp - AB64_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.shrink_copy:
    mov rsi, rdi
    lea rdi, [rbx + PyBytesObject.data]
    call bytes_from_data
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    lea rdi, [rbp - AB64_VIEW]
    call ba_release_buffer
    mov rax, r12
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.err_leading_pad:
    lea rdi, [rbp - AB64_VIEW]
    call ba_release_buffer
    lea rdi, [rel ba_e_lead_pad]
    call ba_set_error
    jmp .fail

.err_excess_pad:
    lea r12, [rel ba_e_excess_pad]
    jmp .err_free_out
.err_excess_data:
    lea r12, [rel ba_e_excess_data]
    jmp .err_free_out
.err_discontinuous:
    lea r12, [rel ba_e_discont_pad]
    jmp .err_free_out
.err_only_b64:
    lea r12, [rel ba_e_only_b64]
    jmp .err_free_out
.err_bad_pad:
    lea r12, [rel ba_e_bad_pad]
    jmp .err_free_out

.err_mod4_1:
    ; data_chars = (written / 3) * 4 + 1
    lea rcx, [rbx + PyBytesObject.data]
    sub rdi, rcx
    mov rax, rdi
    xor edx, edx
    mov ecx, 3
    div rcx
    shl rax, 2
    inc rax
    mov rcx, rax
    lea rdi, [rbp - AB64_MSGBUF]
    mov esi, 128
    lea rdx, [rel ba_e_mod4_fmt]
    xor eax, eax
    call snprintf wrt ..plt
    lea r12, [rbp - AB64_MSGBUF]

.err_free_out:
    mov rdi, rbx
    call obj_decref
    lea rdi, [rbp - AB64_VIEW]
    call ba_release_buffer
    mov rdi, r12
    call ba_set_error
.fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_a2b_base64_fn

;; ============================================================================
;; ba_crc32_fn(rdi = args, rsi = nargs) -> rax = Value (uint32 int) or 0
;; binascii.crc32(data, crc=0, /)
;; Calls libz crc32 in chunks <= 2 GiB (handles >= 4 GiB buffers).
;; Fails: 0
;; ============================================================================
BC32_DATA  equ 8
BC32_SEED  equ 16
BC32_PTR   equ 24
BC32_LEN   equ 32
BC32_VIEW  equ 128              ; 96-byte Py_buffer at [rbp - 128]
BC32_FRAME equ 128              ; + 2 pushes (rbx, r12) = 144, 16-aligned
DEF_FUNC_LOCAL ba_crc32_fn, BC32_FRAME
    push rbx
    push r12

    mov rax, [rdi]
    mov [rbp - BC32_DATA], rax
    mov qword [rbp - BC32_SEED], 0
    cmp rsi, 2
    jne .got_seed
    mov rdi, [rdi + ARG1]
    call ba_arg_u32_mask
    test edx, edx
    jz .fail
    mov [rbp - BC32_SEED], rax

.got_seed:
    mov rdi, [rbp - BC32_DATA]
    lea rsi, [rbp - BC32_VIEW]
    xor edx, edx
    call ba_get_buffer
    ERR_NULL .fail
    mov rbx, rax                ; ptr
    mov r12, rdx                ; remaining len
    mov rax, [rbp - BC32_SEED]  ; running crc

    ; Skip thread detach for small buffers (< 4 KiB) to keep tight loops fast
    cmp r12, 4096
    jae .large

    mov rdi, rax
    mov rsi, rbx
    mov edx, r12d
    call crc32 wrt ..plt
    jmp .done

.large:
    mov [rbp - BC32_SEED], rax
    mov [rbp - BC32_PTR], rbx
    mov [rbp - BC32_LEN], r12
    ALLOW_THREADS_BEGIN
    mov rax, [rbp - BC32_SEED]
    mov rbx, [rbp - BC32_PTR]
    mov r12, [rbp - BC32_LEN]
.chunk_loop:
    test r12, r12
    jz .chunk_done
    mov rdx, r12
    mov rcx, 0x80000000
    cmp rdx, rcx
    jbe .do_chunk
    mov rdx, rcx
.do_chunk:
    push rdx
    sub rsp, 8
    mov rdi, rax
    mov rsi, rbx
    ; edx already holds chunk <= 0x80000000
    call crc32 wrt ..plt
    add rsp, 8
    pop rdx
    add rbx, rdx
    sub r12, rdx
    jmp .chunk_loop
.chunk_done:
    mov [rbp - BC32_SEED], rax
    ALLOW_THREADS_END
    mov rax, [rbp - BC32_SEED]

.done:
    mov ebx, eax                ; unsigned 32-bit result
    lea rdi, [rbp - BC32_VIEW]
    call ba_release_buffer
    mov rdi, rbx
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret

.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_crc32_fn

;; ============================================================================
;; ba_crc_hqx_fn(rdi = args, rsi = nargs) -> rax = Value (uint16 int) or 0
;; binascii.crc_hqx(data, crc, /)
;; Fails: 0
;; ============================================================================
BHQ_DATA  equ 8
BHQ_SEED  equ 16
BHQ_VIEW  equ 112               ; 96-byte Py_buffer at [rbp - 112]
BHQ_FRAME equ 112               ; + 0 pushes = 112, 16-aligned
DEF_FUNC_LOCAL ba_crc_hqx_fn, BHQ_FRAME
    mov rax, [rdi]
    mov [rbp - BHQ_DATA], rax
    mov rdi, [rdi + ARG1]
    call ba_arg_u32_mask
    test edx, edx
    jz .fail
    and eax, 0xffff
    mov [rbp - BHQ_SEED], rax

    mov rdi, [rbp - BHQ_DATA]
    lea rsi, [rbp - BHQ_VIEW]
    xor edx, edx
    call ba_get_buffer
    ERR_NULL .fail

    ; rax = ptr, rdx = len
    mov rsi, rax
    mov rcx, rdx
    mov eax, dword [rbp - BHQ_SEED]
    lea r8, [rel ba_hqx_table]
    test rcx, rcx
    jz .done
.loop:
    movzx edx, byte [rsi]
    mov r9d, eax
    shr r9d, 8
    xor r9d, edx
    and r9d, 0xff
    shl eax, 8
    xor ax, word [r8 + r9*2]
    inc rsi
    dec rcx
    jnz .loop
.done:
    and eax, 0xffff
    mov [rbp - BHQ_SEED], rax
    lea rdi, [rbp - BHQ_VIEW]
    call ba_release_buffer
    mov rdi, [rbp - BHQ_SEED]
    call val_from_i64
    leave
    ret

.fail:
    RET_NULL
    leave
    ret
END_FUNC ba_crc_hqx_fn

;; ============================================================================
;; ba_b2a_qp_fn(rdi = args, rsi = nargs) -> rax = PyBytesObject* or 0
;; binascii.b2a_qp(data, quotetabs=False, istext=True, header=False)
;; Fails: 0
;; ============================================================================
BQP_ARGS    equ 8
BQP_OUT3    equ 16              ; slot 3: header
BQP_OUT2    equ 24              ; slot 2: istext
BQP_OUT1    equ 32              ; slot 1: quotetabs
BQP_OUT0    equ 40              ; slot 0: data (lowest addr for math_bind_kw_named)
BQP_QTABS   equ 48
BQP_ISTEXT  equ 56
BQP_HEADER  equ 64
BQP_CRLF    equ 72
BQP_PTR     equ 80
BQP_LEN     equ 88
BQP_SCRATCH equ 96
BQP_VIEW    equ 192             ; 96-byte Py_buffer at [rbp - 192]
BQP_FRAME   equ 192             ; + 4 pushes (rbx, r12, r13, r14) = 224, 16-aligned
DEF_FUNC_LOCAL ba_b2a_qp_fn, BQP_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - BQP_ARGS], rdi
    mov qword [rbp - BQP_OUT0], 0
    mov qword [rbp - BQP_OUT1], 0
    mov qword [rbp - BQP_OUT2], 0
    mov qword [rbp - BQP_OUT3], 0

    lea rdx, [rel ba_kw_b2a_qp]
    lea rcx, [rbp - BQP_OUT0]
    lea r8, [rel ba_n_b2a_qp]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 4
    jg .too_many
    mov rcx, [rbp - BQP_ARGS]
    xor r8d, r8d
.copy_pos:
    cmp r8, rax
    jge .check_args
    lea r9, [rbp - BQP_OUT0]
    cmp qword [r9 + r8*8], 0
    jne .dup_arg
    mov r10, [rcx + r8*8]
    mov [r9 + r8*8], r10
    inc r8
    jmp .copy_pos

.check_args:
    cmp qword [rbp - BQP_OUT0], 0
    je .missing_data

    ; Defaults: quotetabs=0, istext=1, header=0
    mov qword [rbp - BQP_QTABS], 0
    mov qword [rbp - BQP_ISTEXT], 1
    mov qword [rbp - BQP_HEADER], 0

    mov rdi, [rbp - BQP_OUT1]
    test rdi, rdi
    jz .chk_istext
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - BQP_QTABS], rax
.chk_istext:
    mov rdi, [rbp - BQP_OUT2]
    test rdi, rdi
    jz .chk_header
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - BQP_ISTEXT], rax
.chk_header:
    mov rdi, [rbp - BQP_OUT3]
    test rdi, rdi
    jz .get_buf
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - BQP_HEADER], rax

.get_buf:
    mov rdi, [rbp - BQP_OUT0]
    lea rsi, [rbp - BQP_VIEW]
    xor edx, edx
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - BQP_PTR], rax
    mov [rbp - BQP_LEN], rdx

    ; Detect CRLF presence in data
    mov qword [rbp - BQP_CRLF], 0
    mov rsi, rax
    mov rcx, rdx
    cmp rcx, 2
    jb .alloc_scratch
    dec rcx
.scan_crlf:
    cmp word [rsi], 0x0a0d      ; '\r', '\n' little-endian
    je .found_crlf
    inc rsi
    dec rcx
    jnz .scan_crlf
    jmp .alloc_scratch
.found_crlf:
    mov qword [rbp - BQP_CRLF], 1

.alloc_scratch:
    ; Worst case output <= 4*n + 16 bytes
    mov rax, [rbp - BQP_LEN]
    shl rax, 2
    add rax, 16
    mov rdi, rax
    call ap_malloc
    test rax, rax
    jz .oom
    mov [rbp - BQP_SCRATCH], rax

    ; Register state:
    ;   rsi = data ptr
    ;   r12 = n
    ;   rbx = i (index into data)
    ;   rdi = out cursor
    ;   r13 = linelen
    ;   r14 = ba_hex_upper
    mov rsi, [rbp - BQP_PTR]
    mov r12, [rbp - BQP_LEN]
    xor ebx, ebx
    mov rdi, rax
    xor r13d, r13d
    lea r14, [rel ba_hex_upper]

.loop:
    cmp rbx, r12
    jae .done
    movzx eax, byte [rsi + rbx] ; b

    ; istext newline handling
    cmp qword [rbp - BQP_ISTEXT], 0
    je .not_nl
    cmp al, 0x0d
    je .is_cr
    cmp al, 0x0a
    je .is_lf
    jmp .not_nl

.is_cr:
    lea rcx, [rbx + 1]
    cmp rcx, r12
    jae .raw_cr
    cmp byte [rsi + rcx], 0x0a
    jne .raw_cr
    ; CRLF -> emit nl
    cmp qword [rbp - BQP_CRLF], 0
    je .emit_lf_2
    mov word [rdi], 0x0a0d
    add rdi, 2
    jmp .nl_reset_2
.emit_lf_2:
    mov byte [rdi], 0x0a
    inc rdi
.nl_reset_2:
    xor r13d, r13d
    add rbx, 2
    jmp .loop

.raw_cr:
    mov [rdi], al
    inc rdi
    inc rbx
    jmp .loop

.is_lf:
    cmp qword [rbp - BQP_CRLF], 0
    je .emit_lf_1
    mov word [rdi], 0x0a0d
    add rdi, 2
    jmp .nl_reset_1
.emit_lf_1:
    mov byte [rdi], 0x0a
    inc rdi
.nl_reset_1:
    xor r13d, r13d
    inc rbx
    jmp .loop

.not_nl:
    ; Decide (width in edx, escape_flag in r8d: 0=literal, 1=escape)
    cmp al, 0x20
    je .chk_ws
    cmp al, 0x09
    je .chk_ws
    jmp .chk_other

.chk_ws:
    cmp qword [rbp - BQP_QTABS], 0
    jne .need_esc
    ; Scan ahead over spaces/tabs to see if at line/data end
    lea rcx, [rbx + 1]
.ws_scan:
    cmp rcx, r12
    jae .need_esc               ; at EOF -> escape
    movzx r9d, byte [rsi + rcx]
    cmp r9b, 0x20
    je .ws_next
    cmp r9b, 0x09
    je .ws_next
    ; Non-ws at rcx: check if istext newline
    cmp qword [rbp - BQP_ISTEXT], 0
    je .lit_char
    cmp r9b, 0x0a
    je .need_esc
    cmp r9b, 0x0d
    jne .lit_char
    lea r10, [rcx + 1]
    cmp r10, r12
    jae .lit_char
    cmp byte [rsi + r10], 0x0a
    je .need_esc
    jmp .lit_char
.ws_next:
    inc rcx
    jmp .ws_scan

.chk_other:
    ; header && b == '_' -> escape
    cmp al, 0x5f
    jne .chk_dot
    cmp qword [rbp - BQP_HEADER], 0
    jne .need_esc
    jmp .lit_char

.chk_dot:
    ; b == '.' && linelen == 0 && (i+1 >= n || data[i+1] in (0x0a, 0x0d, 0x00))
    cmp al, 0x2e
    jne .chk_printable
    test r13, r13
    jnz .lit_char
    lea rcx, [rbx + 1]
    cmp rcx, r12
    jae .need_esc
    movzx r9d, byte [rsi + rcx]
    cmp r9b, 0x0a
    je .need_esc
    cmp r9b, 0x0d
    je .need_esc
    test r9b, r9b
    jz .need_esc
    jmp .lit_char

.chk_printable:
    ; 0x21 <= b <= 0x3c || 0x3e <= b <= 0x7e
    cmp al, 0x21
    jb .need_esc
    cmp al, 0x3d
    je .need_esc
    cmp al, 0x7e
    ja .need_esc

.lit_char:
    mov edx, 1                  ; width = 1
    xor r8d, r8d                ; escape = 0
    jmp .check_wrap

.need_esc:
    mov edx, 3                  ; width = 3
    mov r8d, 1                  ; escape = 1

.check_wrap:
    ; at_line_end: i+1 >= n || (istext && (data[i+1]==\n || (data[i+1]==\r && i+2<n && data[i+2]==\n)))
    mov r9d, 75                 ; limit = 75 unless at_line_end -> 76
    lea rcx, [rbx + 1]
    cmp rcx, r12
    jae .at_end
    cmp qword [rbp - BQP_ISTEXT], 0
    je .have_limit
    movzx r10d, byte [rsi + rcx]
    cmp r10b, 0x0a
    je .at_end
    cmp r10b, 0x0d
    jne .have_limit
    lea r11, [rcx + 1]
    cmp r11, r12
    jae .have_limit
    cmp byte [rsi + r11], 0x0a
    jne .have_limit
.at_end:
    mov r9d, 76
.have_limit:
    lea r10, [r13 + rdx]
    cmp r10, r9
    jle .emit_char
    ; Soft line break: '=' + nl
    mov byte [rdi], '='
    inc rdi
    cmp qword [rbp - BQP_CRLF], 0
    je .soft_lf
    mov word [rdi], 0x0a0d
    add rdi, 2
    jmp .soft_reset
.soft_lf:
    mov byte [rdi], 0x0a
    inc rdi
.soft_reset:
    xor r13d, r13d

.emit_char:
    test r8d, r8d
    jnz .emit_esc
    cmp al, 0x20
    jne .emit_raw
    cmp qword [rbp - BQP_HEADER], 0
    je .emit_raw
    mov byte [rdi], '_'
    inc rdi
    jmp .adv
.emit_raw:
    mov [rdi], al
    inc rdi
    jmp .adv
.emit_esc:
    mov byte [rdi], '='
    mov ecx, eax
    shr ecx, 4
    mov r9b, [r14 + rcx]
    mov [rdi + 1], r9b
    and eax, 0x0f
    mov r9b, [r14 + rax]
    mov [rdi + 2], r9b
    add rdi, 3
.adv:
    add r13, rdx
    inc rbx
    jmp .loop

.done:
    mov rsi, rdi
    mov rdi, [rbp - BQP_SCRATCH]
    sub rsi, rdi                ; written len
    call bytes_from_data
    mov rbx, rax
    mov rdi, [rbp - BQP_SCRATCH]
    call ap_free
    lea rdi, [rbp - BQP_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.oom:
    lea rdi, [rbp - BQP_VIEW]
    call ba_release_buffer
    FAIL exc_MemoryError_type, "out of memory", .fail
.too_many:
    FAIL exc_TypeError_type, "b2a_qp() takes at most 4 arguments", .fail
.dup_arg:
    FAIL exc_TypeError_type, "argument given by name and position", .fail
.missing_data:
    FAIL exc_TypeError_type, "b2a_qp() missing required argument 'data' (pos 1)", .fail
.fail:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_b2a_qp_fn

;; ============================================================================
;; ba_a2b_qp_fn(rdi = args, rsi = nargs) -> rax = PyBytesObject* or 0
;; binascii.a2b_qp(data, header=False)
;; Fails: 0
;; ============================================================================
AQP_ARGS    equ 8
AQP_OUT1    equ 16              ; slot 1: header
AQP_OUT0    equ 24              ; slot 0: data (lowest addr)
AQP_HEADER  equ 32
AQP_PTR     equ 40
AQP_LEN     equ 48
AQP_SCRATCH equ 56
AQP_VIEW    equ 160             ; 96-byte Py_buffer at [rbp - 160]
AQP_FRAME   equ 160             ; + 2 pushes (rbx, r12) = 176, 16-aligned
DEF_FUNC_LOCAL ba_a2b_qp_fn, AQP_FRAME
    push rbx
    push r12

    mov [rbp - AQP_ARGS], rdi
    mov qword [rbp - AQP_OUT0], 0
    mov qword [rbp - AQP_OUT1], 0

    lea rdx, [rel ba_kw_a2b_qp]
    lea rcx, [rbp - AQP_OUT0]
    lea r8, [rel ba_n_a2b_qp]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 2
    jg .too_many
    mov rcx, [rbp - AQP_ARGS]
    xor r8d, r8d
.copy_pos:
    cmp r8, rax
    jge .check_args
    lea r9, [rbp - AQP_OUT0]
    cmp qword [r9 + r8*8], 0
    jne .dup_arg
    mov r10, [rcx + r8*8]
    mov [r9 + r8*8], r10
    inc r8
    jmp .copy_pos

.check_args:
    cmp qword [rbp - AQP_OUT0], 0
    je .missing_data
    mov qword [rbp - AQP_HEADER], 0
    mov rdi, [rbp - AQP_OUT1]
    test rdi, rdi
    jz .get_buf
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - AQP_HEADER], rax

.get_buf:
    mov rdi, [rbp - AQP_OUT0]
    lea rsi, [rbp - AQP_VIEW]
    mov edx, 1                  ; allow ASCII str
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - AQP_PTR], rax
    mov [rbp - AQP_LEN], rdx

    lea rdi, [rdx + 1]
    call ap_malloc
    test rax, rax
    jz .oom
    mov [rbp - AQP_SCRATCH], rax

    mov rsi, [rbp - AQP_PTR]
    mov r12, [rbp - AQP_LEN]
    xor ebx, ebx                ; i
    mov rdi, rax                ; out
    lea r8, [rel ba_hex_dec]
    mov r9, [rbp - AQP_HEADER]

.loop:
    cmp rbx, r12
    jae .done
    movzx eax, byte [rsi + rbx]
    cmp al, '='
    je .is_eq
    test r9, r9
    jz .copy_lit
    cmp al, '_'
    jne .copy_lit
    mov byte [rdi], ' '
    inc rdi
    inc rbx
    jmp .loop

.copy_lit:
    mov [rdi], al
    inc rdi
    inc rbx
    jmp .loop

.is_eq:
    inc rbx
    cmp rbx, r12
    jae .done                   ; trailing '=' dropped
    movzx eax, byte [rsi + rbx]
    cmp al, 0x0a                ; '=\n'
    je .skip_one
    cmp al, 0x0d                ; '=\r...' skip through '\n' or EOF
    je .skip_cr
    cmp al, '='                 ; '==' -> '='
    je .eq_eq
    ; Try two hex digits
    lea rcx, [rbx + 1]
    cmp rcx, r12
    jae .lit_eq
    movzx ecx, byte [rsi + rcx]
    movzx eax, byte [r8 + rax]
    movzx ecx, byte [r8 + rcx]
    mov edx, eax
    or edx, ecx
    test edx, 0xf0
    jnz .lit_eq
    shl eax, 4
    or eax, ecx
    mov [rdi], al
    inc rdi
    add rbx, 2
    jmp .loop

.lit_eq:
    mov byte [rdi], '='
    inc rdi
    jmp .loop

.eq_eq:
    mov byte [rdi], '='
    inc rdi
.skip_one:
    inc rbx
    jmp .loop

.skip_cr:
    cmp rbx, r12
    jae .done
    cmp byte [rsi + rbx], 0x0a
    je .skip_one
    inc rbx
    jmp .skip_cr

.done:
    mov rsi, rdi
    mov rdi, [rbp - AQP_SCRATCH]
    sub rsi, rdi
    call bytes_from_data
    mov rbx, rax
    mov rdi, [rbp - AQP_SCRATCH]
    call ap_free
    lea rdi, [rbp - AQP_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.oom:
    lea rdi, [rbp - AQP_VIEW]
    call ba_release_buffer
    FAIL exc_MemoryError_type, "out of memory", .fail
.too_many:
    FAIL exc_TypeError_type, "a2b_qp() takes at most 2 arguments", .fail
.dup_arg:
    FAIL exc_TypeError_type, "argument given by name and position", .fail
.missing_data:
    FAIL exc_TypeError_type, "a2b_qp() missing required argument 'data' (pos 1)", .fail
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_a2b_qp_fn

;; ============================================================================
;; ba_b2a_uu_fn(rdi = args, rsi = nargs) -> rax = PyBytesObject* or 0
;; binascii.b2a_uu(data, /, *, backtick=False)
;; Fails: 0
;; ============================================================================
BUU_PTR   equ 8
BUU_LEN   equ 16
BUU_BT    equ 24
BUU_VIEW  equ 128               ; 96-byte Py_buffer at [rbp - 128]
BUU_FRAME equ 128               ; + 2 pushes (rbx, r12) = 144, 16-aligned
DEF_FUNC_LOCAL ba_b2a_uu_fn, BUU_FRAME
    push rbx
    push r12

    lea rdx, [rel ba_kw_backtick]
    lea rcx, [rel ba_n_b2a_uu]
    xor r8d, r8d                ; default backtick=False
    call ba_parse_one_kwbool
    ERR_NULL .fail
    mov [rbp - BUU_BT], rdx

    mov rdi, rax
    lea rsi, [rbp - BUU_VIEW]
    xor edx, edx
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - BUU_PTR], rax
    mov [rbp - BUU_LEN], rdx

    cmp rdx, 45
    ja .too_long

    ; out_len = 1 + ((len + 2) / 3) * 4 + 1
    mov r12, rdx
    lea rax, [r12 + 2]
    xor edx, edx
    mov ecx, 3
    div rcx
    shl rax, 2
    add rax, 2
    mov rdi, rax
    call bytes_new
    mov rbx, rax

    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - BUU_PTR]
    mov r8, [rbp - BUU_BT]      ; backtick flag (0 or 1)
    mov r9d, 0x20
    test r8, r8
    jz .bt_zero_ok
    mov r9d, 0x60               ; char for zero value
.bt_zero_ok:
    ; Length byte
    mov eax, r12d
    test eax, eax
    jz .len_zero
    add eax, 0x20
    jmp .len_store
.len_zero:
    mov eax, r9d
.len_store:
    mov [rdi], al
    inc rdi

    mov rcx, r12
.loop:
    test rcx, rcx
    jz .finish
    movzx eax, byte [rsi]
    shl eax, 16
    cmp rcx, 1
    jbe .got3
    movzx edx, byte [rsi + 1]
    shl edx, 8
    or eax, edx
    cmp rcx, 2
    jbe .got3
    movzx edx, byte [rsi + 2]
    or eax, edx
.got3:
    ; Emit 4 6-bit groups (shifts 18, 12, 6, 0)
    mov r10d, 18
.emit4:
    mov edx, eax
    push rcx
    mov ecx, r10d
    shr edx, cl
    pop rcx
    and edx, 0x3f
    jz .is_z
    add edx, 0x20
    jmp .store_ch
.is_z:
    mov edx, r9d
.store_ch:
    mov [rdi], dl
    inc rdi
    sub r10d, 6
    jge .emit4

    add rsi, 3
    sub rcx, 3
    jg .loop

.finish:
    mov byte [rdi], 0x0a
    lea rdi, [rbp - BUU_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.too_long:
    lea rdi, [rbp - BUU_VIEW]
    call ba_release_buffer
    lea rdi, [rel ba_e_uu_len]
    call ba_set_error
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_b2a_uu_fn

;; ============================================================================
;; ba_a2b_uu_fn(rdi = args, rsi = nargs) -> rax = PyBytesObject* or 0
;; binascii.a2b_uu(data, /)
;; Fails: 0
;; ============================================================================
AUU_PTR   equ 8
AUU_LEN   equ 16
AUU_VIEW  equ 112               ; 96-byte Py_buffer at [rbp - 112]
AUU_FRAME equ 112               ; + 2 pushes (rbx, r12) = 128, 16-aligned
DEF_FUNC_LOCAL ba_a2b_uu_fn, AUU_FRAME
    push rbx
    push r12

    mov rdi, [rdi]
    lea rsi, [rbp - AUU_VIEW]
    mov edx, 1                  ; allow ASCII str
    call ba_get_buffer
    ERR_NULL .fail
    mov [rbp - AUU_PTR], rax
    mov [rbp - AUU_LEN], rdx

    test rdx, rdx
    jz .empty

    movzx r12d, byte [rax]
    sub r12d, 0x20
    and r12d, 0x3f              ; bin_len (0..63)

    mov rdi, r12
    call bytes_new
    mov rbx, rax

    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - AUU_PTR]
    inc rsi
    mov rcx, [rbp - AUU_LEN]
    dec rcx                     ; ascii_len
    xor r8d, r8d                ; leftbits
    xor r9d, r9d                ; leftchar
    mov r10, r12                ; remaining bin_len

.loop:
    test r10, r10
    jz .check_trail
    xor eax, eax                ; this_ch = 0
    dec rcx
    jl .got_ch                  ; ascii_len went < 0 -> pad with 0
    movzx eax, byte [rsi]
    inc rsi
    cmp al, 0x0a
    je .zero_ch
    cmp al, 0x0d
    je .zero_ch
    cmp al, 0x20
    jb .illegal
    cmp al, 0x60
    ja .illegal
    sub eax, 0x20
    and eax, 0x3f
    jmp .got_ch
.zero_ch:
    xor eax, eax
.got_ch:
    shl r9d, 6
    or r9d, eax
    add r8d, 6
    cmp r8d, 8
    jb .loop
    sub r8d, 8
    mov eax, r9d
    push rcx
    mov ecx, r8d
    shr eax, cl
    mov edx, 1
    shl edx, cl
    dec edx
    and r9d, edx
    pop rcx
    mov [rdi], al
    inc rdi
    dec r10
    jmp .loop

.check_trail:
    test rcx, rcx
    jle .done
.trail_loop:
    movzx eax, byte [rsi]
    inc rsi
    cmp al, 0x20
    je .trail_ok
    cmp al, 0x60
    je .trail_ok
    cmp al, 0x0a
    je .trail_ok
    cmp al, 0x0d
    je .trail_ok
    jmp .trailing
.trail_ok:
    dec rcx
    jnz .trail_loop
    jmp .done

.empty:
    xor edi, edi
    call bytes_new
    mov rbx, rax
.done:
    lea rdi, [rbp - AUU_VIEW]
    call ba_release_buffer
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.illegal:
    lea r12, [rel ba_e_uu_char]
    jmp .err_free
.trailing:
    lea r12, [rel ba_e_uu_trail]
.err_free:
    mov rdi, rbx
    call obj_decref
    lea rdi, [rbp - AUU_VIEW]
    call ba_release_buffer
    mov rdi, r12
    call ba_set_error
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC ba_a2b_uu_fn

;; ============================================================================
;; ba_make_exc_type(rdi = name cstr, rsi = base PyTypeObject*) -> rax = PyTypeObject*
;; Builds binascii.<name> subclass of <base>.
;; ============================================================================
BME_BASE  equ 8
BME_NAME  equ 16
BME_BASES equ 24
BME_NS    equ 32
BME_KEY   equ 40
BME_VAL   equ 48
BME_RES   equ 56
BME_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL ba_make_exc_type, BME_FRAME
    mov [rbp - BME_BASE], rsi
    call str_from_cstr_heap
    mov [rbp - BME_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - BME_BASES], rax
    mov rcx, [rbp - BME_BASE]
    INCREF rcx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    call dict_new
    mov [rbp - BME_NS], rax

    ; __module__ = "binascii"
    lea rdi, [rel ba_n_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - BME_KEY], rax
    lea rdi, [rel ba_n_module]
    call str_from_cstr_heap
    mov [rbp - BME_VAL], rax
    mov rdi, [rbp - BME_NS]
    mov rsi, [rbp - BME_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - BME_KEY]
    call obj_decref
    mov rdi, [rbp - BME_VAL]
    call obj_decref

    ; __qualname__ = name
    lea rdi, [rel ba_n_dunder_qname]
    call str_from_cstr_heap
    mov [rbp - BME_KEY], rax
    mov rdi, [rbp - BME_NS]
    mov rsi, rax
    mov rdx, [rbp - BME_NAME]
    call dict_set_str
    mov rdi, [rbp - BME_KEY]
    call obj_decref

    mov rdi, [rbp - BME_NAME]
    mov rsi, [rbp - BME_BASES]
    mov rdx, [rbp - BME_NS]
    call type_from_parts
    mov [rbp - BME_RES], rax

    mov rdi, [rbp - BME_NAME]
    call obj_decref
    mov rdi, [rbp - BME_BASES]
    call obj_decref

    mov rax, [rbp - BME_RES]
    leave
    ret
END_FUNC ba_make_exc_type

;; ============================================================================
;; ba_add_fn(rdi = dict, rsi = name cstr, rdx = fn ptr, rcx = modname str,
;;           r8 = min_args, r9 = max_args; r8=-1 means kw-accepting) -> void
;; ============================================================================
BAF_DICT  equ 8
BAF_NAME  equ 16
BAF_MOD   equ 24
BAF_VAL   equ 32
BAF_KEY   equ 40
BAF_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL ba_add_fn, BAF_FRAME
    mov [rbp - BAF_DICT], rdi
    mov [rbp - BAF_NAME], rsi
    mov [rbp - BAF_MOD], rcx

    cmp r8, -1
    je .make_kw
    mov rdi, rdx
    ; rsi already name
    mov rdx, r8
    mov rcx, r9
    call builtin_func_new_checked
    jmp .wire
.make_kw:
    mov rdi, rdx
    ; rsi already name
    call builtin_func_new_kw

.wire:
    mov rcx, [rbp - BAF_MOD]
    INCREF rcx
    mov [rax + PyBuiltinObject.func_module], rcx
    mov [rbp - BAF_VAL], rax

    mov rdi, [rbp - BAF_NAME]
    call str_from_cstr_heap
    mov [rbp - BAF_KEY], rax
    mov rdi, [rbp - BAF_DICT]
    mov rsi, rax
    mov rdx, [rbp - BAF_VAL]
    call dict_set_str
    mov rdi, [rbp - BAF_KEY]
    call obj_decref
    mov rdi, [rbp - BAF_VAL]
    call obj_decref
    leave
    ret
END_FUNC ba_add_fn

;; ============================================================================
;; binascii_module_create() -> rax = PyModuleObject* (binascii)
;; ============================================================================
BM_MODNAME equ 8
BM_KEY     equ 16
BM_FRAME   equ 16               ; + 2 pushes (rbx, r12) = 32, 16-aligned
global binascii_module_create
DEF_FUNC binascii_module_create, BM_FRAME
    push rbx
    push r12

    call dict_new
    mov r12, rax

    lea rdi, [rel ba_n_module]
    call str_from_cstr_heap
    mov [rbp - BM_MODNAME], rax

    ; Error(ValueError)
    cmp qword [rel ba_error_type], 0
    jne .have_err
    lea rdi, [rel ba_n_Error]
    lea rsi, [rel exc_ValueError_type]
    call ba_make_exc_type
    mov [rel ba_error_type], rax
.have_err:
    mov rbx, [rel ba_error_type]
    lea rdi, [rel ba_n_Error]
    call str_from_cstr_heap
    mov [rbp - BM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - BM_KEY]
    call obj_decref

    ; Incomplete(Exception)
    cmp qword [rel ba_incomplete_type], 0
    jne .have_inc
    lea rdi, [rel ba_n_Incomplete]
    lea rsi, [rel exc_Exception_type]
    call ba_make_exc_type
    mov [rel ba_incomplete_type], rax
.have_inc:
    mov rbx, [rel ba_incomplete_type]
    lea rdi, [rel ba_n_Incomplete]
    call str_from_cstr_heap
    mov [rbp - BM_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    call dict_set_str
    mov rdi, [rbp - BM_KEY]
    call obj_decref

    ; Register functions
    mov rdi, r12
    lea rsi, [rel ba_n_b2a_hex]
    lea rdx, [rel ba_b2a_hex_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8, -1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_hexlify]
    lea rdx, [rel ba_b2a_hex_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8, -1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_a2b_hex]
    lea rdx, [rel ba_a2b_hex_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8d, 1
    mov r9d, 1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_unhexlify]
    lea rdx, [rel ba_a2b_hex_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8d, 1
    mov r9d, 1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_b2a_base64]
    lea rdx, [rel ba_b2a_base64_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8, -1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_a2b_base64]
    lea rdx, [rel ba_a2b_base64_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8, -1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_crc32]
    lea rdx, [rel ba_crc32_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8d, 1
    mov r9d, 2
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_crc_hqx]
    lea rdx, [rel ba_crc_hqx_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8d, 2
    mov r9d, 2
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_b2a_qp]
    lea rdx, [rel ba_b2a_qp_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8, -1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_a2b_qp]
    lea rdx, [rel ba_a2b_qp_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8, -1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_b2a_uu]
    lea rdx, [rel ba_b2a_uu_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8, -1
    call ba_add_fn

    mov rdi, r12
    lea rsi, [rel ba_n_a2b_uu]
    lea rdx, [rel ba_a2b_uu_fn]
    mov rcx, [rbp - BM_MODNAME]
    mov r8d, 1
    mov r9d, 1
    call ba_add_fn

    mov rdi, [rbp - BM_MODNAME]
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - BM_MODNAME]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC binascii_module_create

section .rodata

ba_empty_buf:     db 0

ba_n_module:      db "binascii", 0
ba_n_dunder_mod:  db "__module__", 0
ba_n_dunder_qname: db "__qualname__", 0
ba_n_Error:       db "Error", 0
ba_n_Incomplete:  db "Incomplete", 0
ba_n_b2a_hex:     db "b2a_hex", 0
ba_n_hexlify:     db "hexlify", 0
ba_n_a2b_hex:     db "a2b_hex", 0
ba_n_unhexlify:   db "unhexlify", 0
ba_n_b2a_base64:  db "b2a_base64", 0
ba_n_a2b_base64:  db "a2b_base64", 0
ba_n_crc32:       db "crc32", 0
ba_n_crc_hqx:     db "crc_hqx", 0
ba_n_b2a_qp:      db "b2a_qp", 0
ba_n_a2b_qp:      db "a2b_qp", 0
ba_n_b2a_uu:      db "b2a_uu", 0
ba_n_a2b_uu:      db "a2b_uu", 0

ba_kw_data:       db "data", 0
ba_kw_sep:        db "sep", 0
ba_kw_bps:        db "bytes_per_sep", 0
ba_kw_newline:    db "newline", 0
ba_kw_strict:     db "strict_mode", 0
ba_kw_quotetabs:  db "quotetabs", 0
ba_kw_istext:     db "istext", 0
ba_kw_header:     db "header", 0
ba_kw_backtick:   db "backtick", 0

ba_e_notbytes:    db `a bytes-like object is required, not '\x01'`, 0
ba_e_a2b_type:    db `argument should be bytes, buffer or ASCII string, not '\x01'`, 0
ba_e_nolen:       db `object of type '\x01' has no len()`, 0
ba_e_oddhex:      db "Odd-length string", 0
ba_e_nonhex:      db "Non-hexadecimal digit found", 0
ba_e_lead_pad:    db "Leading padding not allowed", 0
ba_e_excess_pad:  db "Excess padding not allowed", 0
ba_e_excess_data: db "Excess data after padding", 0
ba_e_discont_pad: db "Discontinuous padding not allowed", 0
ba_e_only_b64:    db "Only base64 data is allowed", 0
ba_e_bad_pad:     db "Incorrect padding", 0
ba_e_mod4_fmt:    db "Invalid base64-encoded string: number of data characters (%lld) cannot be 1 more than a multiple of 4", 0
ba_e_uu_len:      db "At most 45 bytes at once", 0
ba_e_uu_char:     db "Illegal char", 0
ba_e_uu_trail:    db "Trailing garbage", 0

align 8
ba_kw_b2a_hex:
    dq ba_kw_data, ba_kw_sep, ba_kw_bps, 0

align 8
ba_kw_b2a_qp:
    dq ba_kw_data, ba_kw_quotetabs, ba_kw_istext, ba_kw_header, 0

align 8
ba_kw_a2b_qp:
    dq ba_kw_data, ba_kw_header, 0

ba_hex_upper:
    db "0123456789ABCDEF"

ba_b64_enc:
    db "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

align 16
ba_hex_lut2:
    db "000102030405060708090a0b0c0d0e0f"
    db "101112131415161718191a1b1c1d1e1f"
    db "202122232425262728292a2b2c2d2e2f"
    db "303132333435363738393a3b3c3d3e3f"
    db "404142434445464748494a4b4c4d4e4f"
    db "505152535455565758595a5b5c5d5e5f"
    db "606162636465666768696a6b6c6d6e6f"
    db "707172737475767778797a7b7c7d7e7f"
    db "808182838485868788898a8b8c8d8e8f"
    db "909192939495969798999a9b9c9d9e9f"
    db "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf"
    db "b0b1b2b3b4b5b6b7b8b9babbbcbdbebf"
    db "c0c1c2c3c4c5c6c7c8c9cacbcccdcecf"
    db "d0d1d2d3d4d5d6d7d8d9dadbdcdddedf"
    db "e0e1e2e3e4e5e6e7e8e9eaebecedeeef"
    db "f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff"

align 16
ba_hex_dec:
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff

align 16
ba_b64_dec:
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x3e, 0xff, 0xff, 0xff, 0x3f
    db 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x3b, 0x3c, 0x3d, 0xff, 0xff, 0xff, 0xfe, 0xff, 0xff
    db 0xff, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e
    db 0x0f, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28
    db 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f, 0x30, 0x31, 0x32, 0x33, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff
    db 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff

align 16
ba_hqx_table:
    dw 0x0000, 0x1021, 0x2042, 0x3063, 0x4084, 0x50a5, 0x60c6, 0x70e7
    dw 0x8108, 0x9129, 0xa14a, 0xb16b, 0xc18c, 0xd1ad, 0xe1ce, 0xf1ef
    dw 0x1231, 0x0210, 0x3273, 0x2252, 0x52b5, 0x4294, 0x72f7, 0x62d6
    dw 0x9339, 0x8318, 0xb37b, 0xa35a, 0xd3bd, 0xc39c, 0xf3ff, 0xe3de
    dw 0x2462, 0x3443, 0x0420, 0x1401, 0x64e6, 0x74c7, 0x44a4, 0x5485
    dw 0xa56a, 0xb54b, 0x8528, 0x9509, 0xe5ee, 0xf5cf, 0xc5ac, 0xd58d
    dw 0x3653, 0x2672, 0x1611, 0x0630, 0x76d7, 0x66f6, 0x5695, 0x46b4
    dw 0xb75b, 0xa77a, 0x9719, 0x8738, 0xf7df, 0xe7fe, 0xd79d, 0xc7bc
    dw 0x48c4, 0x58e5, 0x6886, 0x78a7, 0x0840, 0x1861, 0x2802, 0x3823
    dw 0xc9cc, 0xd9ed, 0xe98e, 0xf9af, 0x8948, 0x9969, 0xa90a, 0xb92b
    dw 0x5af5, 0x4ad4, 0x7ab7, 0x6a96, 0x1a71, 0x0a50, 0x3a33, 0x2a12
    dw 0xdbfd, 0xcbdc, 0xfbbf, 0xeb9e, 0x9b79, 0x8b58, 0xbb3b, 0xab1a
    dw 0x6ca6, 0x7c87, 0x4ce4, 0x5cc5, 0x2c22, 0x3c03, 0x0c60, 0x1c41
    dw 0xedae, 0xfd8f, 0xcdec, 0xddcd, 0xad2a, 0xbd0b, 0x8d68, 0x9d49
    dw 0x7e97, 0x6eb6, 0x5ed5, 0x4ef4, 0x3e13, 0x2e32, 0x1e51, 0x0e70
    dw 0xff9f, 0xefbe, 0xdfdd, 0xcffc, 0xbf1b, 0xaf3a, 0x9f59, 0x8f78
    dw 0x9188, 0x81a9, 0xb1ca, 0xa1eb, 0xd10c, 0xc12d, 0xf14e, 0xe16f
    dw 0x1080, 0x00a1, 0x30c2, 0x20e3, 0x5004, 0x4025, 0x7046, 0x6067
    dw 0x83b9, 0x9398, 0xa3fb, 0xb3da, 0xc33d, 0xd31c, 0xe37f, 0xf35e
    dw 0x02b1, 0x1290, 0x22f3, 0x32d2, 0x4235, 0x5214, 0x6277, 0x7256
    dw 0xb5ea, 0xa5cb, 0x95a8, 0x8589, 0xf56e, 0xe54f, 0xd52c, 0xc50d
    dw 0x34e2, 0x24c3, 0x14a0, 0x0481, 0x7466, 0x6447, 0x5424, 0x4405
    dw 0xa7db, 0xb7fa, 0x8799, 0x97b8, 0xe75f, 0xf77e, 0xc71d, 0xd73c
    dw 0x26d3, 0x36f2, 0x0691, 0x16b0, 0x6657, 0x7676, 0x4615, 0x5634
    dw 0xd94c, 0xc96d, 0xf90e, 0xe92f, 0x99c8, 0x89e9, 0xb98a, 0xa9ab
    dw 0x5844, 0x4865, 0x7806, 0x6827, 0x18c0, 0x08e1, 0x3882, 0x28a3
    dw 0xcb7d, 0xdb5c, 0xeb3f, 0xfb1e, 0x8bf9, 0x9bd8, 0xabbb, 0xbb9a
    dw 0x4a75, 0x5a54, 0x6a37, 0x7a16, 0x0af1, 0x1ad0, 0x2ab3, 0x3a92
    dw 0xfd2e, 0xed0f, 0xdd6c, 0xcd4d, 0xbdaa, 0xad8b, 0x9de8, 0x8dc9
    dw 0x7c26, 0x6c07, 0x5c64, 0x4c45, 0x3ca2, 0x2c83, 0x1ce0, 0x0cc1
    dw 0xef1f, 0xff3e, 0xcf5d, 0xdf7c, 0xaf9b, 0xbfba, 0x8fd9, 0x9ff8
    dw 0x6e17, 0x7e36, 0x4e55, 0x5e74, 0x2e93, 0x3eb2, 0x0ed1, 0x1ef0
