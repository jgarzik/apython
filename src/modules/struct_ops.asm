; struct_ops.asm - pack/unpack engines for native `_struct` module.
;
; Implements:
;   - st_pack_into_buf(rdi=PyStructObject*, rsi=uint8_t* dst, rdx=Value* args, rcx=nargs)
;   - st_unpack_from_buf(rdi=PyStructObject*, rsi=const uint8_t* src) -> PyTupleObject*
;   - st_f64_to_f16 / st_f16_to_f64 (exact IEEE-754 binary16 in x86-64-v2)
;   - integer range validation with exact CPython issue 98248 messages

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "structmod.inc"

extern ap_memcpy
extern ap_memset
extern array_float_arg
extern bool_false
extern bool_true
extern bool_type
extern bytearray_type
extern bytes_from_data
extern bytes_new
extern bytes_type
extern exc_OverflowError_type
extern int_from_sm2
extern obj_as_index_object
extern obj_decref
extern dunder_operand_is_int
extern obj_is_true
extern set_exception
extern snprintf
extern st_error_type
extern tuple_new

section .text

;; ============================================================================
;; st_set_error(rdi = msg cstr) -> void (installs _struct.error)
;; ============================================================================
DEF_FUNC_LOCAL st_set_error
    mov rsi, rdi
    mov rdi, [rel st_error_type]
    call set_exception
    leave
    ret
END_FUNC st_set_error

;; ============================================================================
;; st_overflow(rdi = the item, rsi = the OverflowError's words) -> void
;;
;; An item that is an int is struct.error's to refuse; any other keeps its
;; OverflowError.
;; ============================================================================
SOV_MSG   equ 8
SOV_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL st_overflow, SOV_FRAME
    mov [rbp - SOV_MSG], rsi
    call dunder_operand_is_int
    test eax, eax
    jnz .is_int
    lea rdi, [rel exc_OverflowError_type]
    mov rsi, [rbp - SOV_MSG]
    call set_exception
    leave
    ret
.is_int:
    lea rdi, [rel st_e_too_large]
    call st_set_error
    leave
    ret
END_FUNC st_overflow

;; ============================================================================
;; st_int_range_err(edi = format letter, esi = size bytes (1,2,4,8), edx = unsigned)
;;   -> void (installs _struct.error with CPython issue 98248 message)
;; ============================================================================
SRE_BUF   equ 128               ; 128-byte snprintf buffer at [rbp - 128]
SRE_FRAME equ 128               ; + 0 pushes = 128, 16-aligned
DEF_FUNC_LOCAL st_int_range_err, SRE_FRAME
    mov ecx, edi                ; format char
    test edx, edx
    jnz .unsigned

    ; Signed ranges
    cmp esi, 1
    je .s8
    cmp esi, 2
    je .s16
    cmp esi, 4
    je .s32
    ; s64
    lea rdx, [rel st_e_rng_i64]
    jmp .fmt
.s8:
    lea rdx, [rel st_e_rng_i8]
    jmp .fmt
.s16:
    lea rdx, [rel st_e_rng_i16]
    jmp .fmt
.s32:
    lea rdx, [rel st_e_rng_i32]
    jmp .fmt

.unsigned:
    cmp esi, 1
    je .u8
    cmp esi, 2
    je .u16
    cmp esi, 4
    je .u32
    lea rdx, [rel st_e_rng_u64]
    jmp .fmt
.u8:
    lea rdx, [rel st_e_rng_u8]
    jmp .fmt
.u16:
    lea rdx, [rel st_e_rng_u16]
    jmp .fmt
.u32:
    lea rdx, [rel st_e_rng_u32]

.fmt:
    lea rdi, [rbp - SRE_BUF]
    mov esi, 128
    ; rdx = fmt, ecx = letter
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - SRE_BUF]
    call st_set_error
    leave
    ret
END_FUNC st_int_range_err

;; ============================================================================
;; st_extract_int(rdi = Value, esi = op (SC_I8..SC_U64), edx = letter)
;;   -> rax = i64/u64 bit pattern, edx = 1 ok / 0 error
;;
;; Fast-paths NaN-boxed SmallInt directly (no calls).  On non-SmallInt,
;; extracts via obj_as_index_object (preserving __index__ exceptions per
;; issue 98248, while converting missing-__index__ TypeError to struct.error).
;; ============================================================================
SEI_VAL   equ 8
SEI_OP    equ 16
SEI_CHAR  equ 24
SEI_OBJ   equ 32
SEI_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL st_extract_int, SEI_FRAME
    ; Ultra-fast path: SmallInt
    V_IS_INT rdi, rcx
    jb .slow_int
    V_TO_I64 rdi
    ; Check bounds for op in esi (SC_I8..SC_U64)
    cmp esi, SC_I64
    je .imm_ok
    cmp esi, SC_U64
    je .imm_u64
    cmp esi, SC_I32
    je .imm_i32
    cmp esi, SC_U32
    je .imm_u32
    cmp esi, SC_I16
    je .imm_i16
    cmp esi, SC_U16
    je .imm_u16
    cmp esi, SC_I8
    je .imm_i8
    ; SC_U8
    cmp rdi, 255
    ja .imm_range_u8
    jmp .imm_ok

.imm_i8:
    cmp rdi, -128
    jl .imm_range_i8
    cmp rdi, 127
    jg .imm_range_i8
    jmp .imm_ok

.imm_i16:
    cmp rdi, -32768
    jl .imm_range_i16
    cmp rdi, 32767
    jg .imm_range_i16
    jmp .imm_ok

.imm_u16:
    cmp rdi, 65535
    ja .imm_range_u16
    jmp .imm_ok

.imm_i32:
    mov eax, edi
    cdqe
    cmp rax, rdi
    jne .imm_range_i32
    jmp .imm_ok

.imm_u32:
    mov rax, 0xffffffff
    cmp rdi, rax
    ja .imm_range_u32
    jmp .imm_ok

.imm_u64:
    test rdi, rdi
    jns .imm_ok
    cmp edx, 'P'                ; a pointer is taken from either sign
    jne .imm_range_u64

.imm_ok:
    mov rax, rdi
    mov edx, 1
    leave
    ret

.imm_range_i8:
    mov edi, edx
    mov esi, 1
    xor edx, edx
    call st_int_range_err
    jmp .fail
.imm_range_u8:
    mov edi, edx
    mov esi, 1
    mov edx, 1
    call st_int_range_err
    jmp .fail
.imm_range_i16:
    mov edi, edx
    mov esi, 2
    xor edx, edx
    call st_int_range_err
    jmp .fail
.imm_range_u16:
    mov edi, edx
    mov esi, 2
    mov edx, 1
    call st_int_range_err
    jmp .fail
.imm_range_i32:
    mov edi, edx
    mov esi, 4
    xor edx, edx
    call st_int_range_err
    jmp .fail
.imm_range_u32:
    mov edi, edx
    mov esi, 4
    mov edx, 1
    call st_int_range_err
    jmp .fail
.imm_range_u64:
    mov edi, edx
    mov esi, 8
    mov edx, 1
    call st_int_range_err
    jmp .fail

.slow_int:
    mov [rbp - SEI_VAL], rdi
    mov [rbp - SEI_OP], rsi
    mov [rbp - SEI_CHAR], rdx

    ; Check whether object is an int/bool or has nb_index before calling
    ; obj_as_index_object: if it has NO nb_index, raise struct.error directly
    ; ("required argument is not an integer"); if it HAS nb_index, let any
    ; exception from __index__() (ZeroDivisionError, bad return TypeError, etc.)
    ; propagate cleanly (CPython issue 98248).
    V_TEST_PTR rdi, rax
    ja .not_an_int              ; float / immediate non-int
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bool_type
    je .call_index
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .call_index
    mov rcx, [rax + PyTypeObject.tp_as_number]
    test rcx, rcx
    jz .not_an_int
    cmp qword [rcx + PyNumberMethods.nb_index], 0
    je .not_an_int

.call_index:
    mov rdi, [rbp - SEI_VAL]
    call obj_as_index_object
    ERR_NULL .fail
    mov [rbp - SEI_OBJ], rax

    ; Unpack Value returned by obj_as_index_object (owned ref if heap int)
    V_IS_INT rax, rcx
    jb .heap_int
    V_TO_I64 rax
    mov rdi, rax
    mov rsi, [rbp - SEI_OP]
    mov rdx, [rbp - SEI_CHAR]
    ; Re-use SmallInt range check
    jmp .check_i64_no_obj

.heap_int:
    ; Heap PyIntObject: check size (number of 64-bit limbs, signed)
    mov ecx, dword [rax + PyIntObject.size]
    test ecx, ecx
    jz .heap_zero
    cmp ecx, 1
    je .heap_pos1
    cmp ecx, -1
    je .heap_neg1
    ; |limbs| >= 2 -> definitely out of range for any <= 64-bit integer
    jmp .heap_range_err

.heap_zero:
    xor edi, edi
    jmp .heap_check_i64

.heap_pos1:
    mov rdx, [rax + PyIntObject.d]
    mov rdi, [rdx]              ; unsigned 64-bit magnitude
    mov rsi, [rbp - SEI_OP]
    cmp rsi, SC_U64
    je .heap_dec_ok             ; any 1-limb positive int fits u64!
    ; For signed i64 or smaller, must be <= 0x7fffffffffffffff
    test rdi, rdi
    js .heap_range_err
    jmp .heap_check_i64

.heap_neg1:
    mov rdx, [rax + PyIntObject.d]
    mov rdi, [rdx]              ; positive magnitude
    mov rsi, [rbp - SEI_OP]
    ; Any negative value fails unsigned ops
    cmp rsi, SC_U8
    je .heap_range_err
    cmp rsi, SC_U16
    je .heap_range_err
    cmp rsi, SC_U32
    je .heap_range_err
    cmp rsi, SC_U64
    jne .heap_neg1_signed
    cmp dword [rbp - SEI_CHAR], 'P'
    jne .heap_range_err
.heap_neg1_signed:
    ; Signed: fits i64 iff mag <= 0x8000000000000000
    mov rax, 0x8000000000000000
    cmp rdi, rax
    ja .heap_range_err
    neg rdi                     ; signed two's complement i64

.heap_check_i64:
    ; Decref heap int first, then range-check rdi as i64
    push rdi
    sub rsp, 8
    mov rdi, [rbp - SEI_OBJ]
    call obj_decref
    add rsp, 8
    pop rdi
    mov rsi, [rbp - SEI_OP]
    mov rdx, [rbp - SEI_CHAR]

.check_i64_no_obj:
    cmp esi, SC_I64
    je .imm_ok
    cmp esi, SC_U64
    je .imm_u64
    cmp esi, SC_I32
    je .imm_i32
    cmp esi, SC_U32
    je .imm_u32
    cmp esi, SC_I16
    je .imm_i16
    cmp esi, SC_U16
    je .imm_u16
    cmp esi, SC_I8
    je .imm_i8
    cmp rdi, 255
    ja .imm_range_u8
    jmp .imm_ok

.heap_dec_ok:
    push rdi
    sub rsp, 8
    mov rdi, [rbp - SEI_OBJ]
    call obj_decref
    add rsp, 8
    pop rax
    mov edx, 1
    leave
    ret

.heap_range_err:
    cmp dword [rbp - SEI_CHAR], 'P'
    je .pointer_range
    mov rdi, [rbp - SEI_OBJ]
    call obj_decref
    mov rsi, [rbp - SEI_OP]
    mov rdx, [rbp - SEI_CHAR]
    cmp esi, SC_I8
    je .imm_range_i8
    cmp esi, SC_U8
    je .imm_range_u8
    cmp esi, SC_I16
    je .imm_range_i16
    cmp esi, SC_U16
    je .imm_range_u16
    cmp esi, SC_I32
    je .imm_range_i32
    cmp esi, SC_U32
    je .imm_range_u32
    cmp esi, SC_I64
    je .heap_range_i64
    jmp .imm_range_u64

.heap_range_i64:
    mov edi, edx
    mov esi, 8
    xor edx, edx
    call st_int_range_err
    jmp .fail

.pointer_range:
    mov rdi, [rbp - SEI_OBJ]
    mov eax, dword [rdi + PyIntObject.size]
    mov [rbp - SEI_OP], rax
    call obj_decref
    mov rdi, [rbp - SEI_VAL]
    cmp dword [rbp - SEI_OP], 0
    lea rsi, [rel st_e_c_long]
    lea rax, [rel st_e_c_ulong]
    cmovns rsi, rax
    call st_overflow
    jmp .fail

.not_an_int:
    lea rdi, [rel st_e_not_int]
    call st_set_error
.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC st_extract_int

;; ============================================================================
;; st_extract_f64(rdi = Value) -> rax = raw IEEE-754 f64 bits, edx = 1 ok / 0 err
;; Fast-paths NaN-boxed float and SmallInt; falls back to array_float_arg,
;; converting failure into _struct.error("required argument is not a float").
;; ============================================================================
DEF_FUNC_LOCAL st_extract_f64
    ; Fast path 1: NaN-boxed float
    V_IS_FLOAT rdi, rcx
    jne .chk_int
    mov rax, rdi
    V_TO_F64 rax
    mov edx, 1
    leave
    ret

.chk_int:
    ; Fast path 2: NaN-boxed SmallInt
    V_IS_INT rdi, rcx
    jb .slow_flt
    V_TO_I64 rdi
    cvtsi2sd xmm0, rdi
    movq rax, xmm0
    mov edx, 1
    leave
    ret

.slow_flt:
    call array_float_arg        ; err: eax == 0 mapped to struct.error below
    test eax, eax
    jz .not_flt
    movq rax, xmm0
    mov edx, 1
    leave
    ret

.not_flt:
    mov rax, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    XDECREF_V rax, rcx
    lea rdi, [rel st_e_not_flt]
    call st_set_error
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC st_extract_f64

;; ============================================================================
;; st_f64_to_f16(rdi = raw f64 bits) -> eax = uint16 binary16, and edx = 1, or
;;   0 when it is too large for one (nothing is raised)
;; Exact IEEE-754 binary64 -> binary16 conversion (round-to-nearest-even,
;; subnormals, signed zero, Inf, qNaN) in pure x86-64-v2.
;; ============================================================================
DEF_FUNC_LOCAL st_f64_to_f16
    mov r8, rdi
    shr r8, 63                  ; sign (0 or 1)
    shl r8d, 15                 ; r8d = sign << 15

    mov rcx, rdi
    shr rcx, 52
    and ecx, 0x7ff              ; exp (0..2047)

    mov rax, 0x000fffffffffffff
    mov rdx, rdi
    and rdx, rax                ; frac (52 bits)

    cmp ecx, 0x7ff
    je .inf_nan
    test ecx, ecx
    jz .zero                    ; zero or f64 subnormal -> signed 0.0

    ; Unbiased half exponent: he = (exp - 1023) + 15 = exp - 1008
    sub ecx, 1008
    cmp ecx, 31
    jge .ovf
    test ecx, ecx
    jle .subnormal

    ; Normal binary16 (1 <= he <= 30)
    mov r9, rdx
    shr r9, 42                  ; half_frac = frac >> 42 (10 bits)
    mov r10, 0x000003ffffffffff ; (1 << 42) - 1
    and rdx, r10                ; rem
    mov r11, 0x0000020000000000 ; mid = 1 << 41
    cmp rdx, r11
    jb .norm_pack
    ja .norm_inc
    ; Tie: round to even
    test r9b, 1
    jz .norm_pack
.norm_inc:
    inc r9
    cmp r9, 0x400
    jb .norm_pack
    xor r9d, r9d
    inc ecx
    cmp ecx, 31
    jge .ovf
.norm_pack:
    shl ecx, 10
    or ecx, r9d
    or ecx, r8d
    mov eax, ecx
    mov edx, 1
    leave
    ret

.subnormal:
    ; sig = (1 << 52) | frac; shift = 43 - he (he <= 0 -> shift >= 43)
    mov r9, 0x0010000000000000
    or rdx, r9                  ; rdx = 53-bit significand
    mov eax, 43
    sub eax, ecx                ; eax = shift (>= 43)
    cmp eax, 54
    jg .zero                    ; strictly < 2^-25 -> underflows to signed 0

    mov ecx, eax                ; cl = shift (43..54)
    mov r9, rdx
    shr r9, cl                  ; half_frac = sig >> shift

    ; mid = 1 << (shift - 1), mask = (1 << shift) - 1
    mov r10d, 1
    shl r10, cl
    dec r10                     ; mask
    and rdx, r10                ; rem = sig & mask
    mov r11d, 1
    dec ecx
    shl r11, cl                 ; mid = 1 << (shift - 1)
    cmp rdx, r11
    jb .sub_pack
    ja .sub_inc
    test r9b, 1
    jz .sub_pack
.sub_inc:
    inc r9                      ; if r9 carries to 0x400, that's exact smallest normal!
.sub_pack:
    mov eax, r9d
    or eax, r8d
    mov edx, 1
    leave
    ret

.inf_nan:
    test rdx, rdx
    jz .is_inf
    ; qNaN: preserve sign, set quiet bit (0x7e00) + top payload bits
    shr rdx, 42
    and edx, 0x01ff
    mov eax, 0x7e00
    or eax, edx
    or eax, r8d
    mov edx, 1
    leave
    ret

.is_inf:
    mov eax, 0x7c00
    or eax, r8d
    mov edx, 1
    leave
    ret

.zero:
    mov eax, r8d
    mov edx, 1
    leave
    ret

.ovf:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC st_f64_to_f16

;; ============================================================================
;; st_f16_to_f64(edi = uint16 binary16) -> rax = raw IEEE-754 f64 bits
;; Leaf pure x86-64-v2 conversion.
;; ============================================================================
DEF_FUNC_BARE_LOCAL st_f16_to_f64
    mov eax, edi
    and eax, 0x8000
    shl rax, 48                 ; sign << 63

    mov ecx, edi
    shr ecx, 10
    and ecx, 0x1f               ; exp (0..31)

    mov edx, edi
    and edx, 0x03ff             ; frac (10 bits)

    cmp ecx, 31
    je .inf_nan
    test ecx, ecx
    jz .zero_sub

    ; Normal: d_exp = exp + 1008, d_frac = frac << 42
    add ecx, 1008
    shl rcx, 52
    shl rdx, 42
    or rax, rcx
    or rax, rdx
    ret

.zero_sub:
    test edx, edx
    jz .done                    ; signed zero already in rax
    ; Subnormal: normalize via bsr
    bsr ecx, edx                ; cl = highest set bit (0..9)
    mov r8d, 999
    add r8d, ecx                ; d_exp = 999 + cl
    shl r8, 52
    mov r9d, 52
    sub r9d, ecx
    mov ecx, r9d
    shl rdx, cl
    mov r10, 0x000fffffffffffff
    and rdx, r10
    or rax, r8
    or rax, rdx
    ret

.inf_nan:
    test edx, edx
    jz .is_inf
    mov rcx, 0x7ff8000000000000
    shl rdx, 42
    or rax, rcx
    or rax, rdx
    ret
.is_inf:
    mov rcx, 0x7ff0000000000000
    or rax, rcx
.done:
    ret
END_FUNC st_f16_to_f64

;; ============================================================================
;; st_pack_into_buf(rdi = PyStructObject*, rsi = uint8_t* dst,
;;                  rdx = Value* args, rcx = nargs) -> eax = 1 ok / 0 error
;;
;; Caller has already verified nargs == self->s_nargs and dst has >= s_size bytes.
;; Fails: 0
;; ============================================================================
SPB_SELF   equ 8
SPB_DST    equ 16
SPB_ARGS   equ 24
SPB_NCODES equ 32
SPB_FRAME  equ 32               ; + 4 pushes (rbx, r12, r13, r14) = 64, 16-aligned
global st_pack_into_buf
DEF_FUNC st_pack_into_buf, SPB_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SPB_SELF], rdi
    mov [rbp - SPB_DST], rsi
    mov [rbp - SPB_ARGS], rdx
    mov rax, [rdi + PyStructObject.s_ncodes]
    mov [rbp - SPB_NCODES], rax

    ; Register state across loop:
    ;   rbx = StructCode* cursor
    ;   r12 = remaining codes count
    ;   r13 = args* cursor (advances by 8 per item)
    ;   r14 = dst byte cursor (updated from code.offset or incremented)
    mov rbx, [rdi + PyStructObject.s_codes]
    mov r12, rax
    mov r13, rdx

.code_loop:
    test r12, r12
    jz .done
    mov r14, [rbp - SPB_DST]
    add r14, [rbx + StructCode.offset]
    movzx eax, byte [rbx + StructCode.op]

    cmp eax, SC_PAD
    je .op_pad
    cmp eax, SC_BYTES
    je .op_bytes
    cmp eax, SC_PASCAL
    je .op_pascal

    ; Repeated scalar items (repeat may be 0)
    mov rcx, [rbx + StructCode.repeat]
    test rcx, rcx
    jz .next_code

    ; Fast dispatch for the hot scalar types before general repeat loop
    cmp eax, SC_I32
    je .loop_i32
    cmp eax, SC_I64
    je .loop_i64
    cmp eax, SC_F64
    je .loop_f64
    cmp eax, SC_U32
    je .loop_u32
    cmp eax, SC_U64
    je .loop_u64
    cmp eax, SC_I16
    je .loop_i16
    cmp eax, SC_U16
    je .loop_u16
    cmp eax, SC_I8
    je .loop_i8
    cmp eax, SC_U8
    je .loop_u8
    cmp eax, SC_F32
    je .loop_f32
    cmp eax, SC_F16
    je .loop_f16
    cmp eax, SC_BOOL
    je .loop_bool
    cmp eax, SC_CHAR
    je .loop_char
    jmp .next_code

; --- Pad ('x') ---
.op_pad:
    mov rdx, [rbx + StructCode.repeat]
    test rdx, rdx
    jz .next_code
    mov rdi, r14
    xor esi, esi
    call ap_memset
    jmp .next_code

; --- Bytes ('s') ---
.op_bytes:
    mov rax, [r13]
    add r13, 8
    V_TEST_PTR rax, rcx
    ja .err_bytes_arg
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, bytes_type
    je .s_is_bytes
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .s_is_bytes
    IS_TYPE rcx, bytearray_type
    je .s_is_ba
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BYTEARRAY_SUBCLASS
    jnz .s_is_ba
    jmp .err_bytes_arg
.s_is_bytes:
    lea rsi, [rax + PyBytesObject.data]
    mov rcx, [rax + PyBytesObject.ob_size]
    jmp .s_copy
.s_is_ba:
    mov rsi, [rax + PyByteArrayObject.ob_bytes]
    mov rcx, [rax + PyByteArrayObject.ob_size]
.s_copy:
    mov rdx, [rbx + StructCode.repeat] ; field width
    cmp rcx, rdx
    jbe .s_len_ok
    mov rcx, rdx                ; truncate to width
.s_len_ok:
    push rdx
    push rcx
    test rcx, rcx
    jz .s_pad
    mov rdi, r14
    mov rdx, rcx
    call ap_memcpy
.s_pad:
    pop rcx
    pop rdx
    sub rdx, rcx                ; trailing zero bytes
    jz .next_code
    lea rdi, [r14 + rcx]
    xor esi, esi
    call ap_memset
    jmp .next_code

; --- Pascal string ('p') ---
.op_pascal:
    mov rax, [r13]
    add r13, 8
    V_TEST_PTR rax, rcx
    ja .err_pascal_arg
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, bytes_type
    je .p_is_bytes
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .p_is_bytes
    IS_TYPE rcx, bytearray_type
    je .p_is_ba
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BYTEARRAY_SUBCLASS
    jnz .p_is_ba
    jmp .err_pascal_arg
.p_is_bytes:
    lea rsi, [rax + PyBytesObject.data]
    mov rcx, [rax + PyBytesObject.ob_size]
    jmp .p_write
.p_is_ba:
    mov rsi, [rax + PyByteArrayObject.ob_bytes]
    mov rcx, [rax + PyByteArrayObject.ob_size]
.p_write:
    mov rdx, [rbx + StructCode.repeat]
    test rdx, rdx
    jz .next_code
    dec rdx                     ; max payload = width - 1
    cmp rcx, rdx
    jbe .p_cap_ok
    mov rcx, rdx
.p_cap_ok:
    mov rax, rcx
    cmp rax, 255
    jbe .p_lenbyte_ok
    mov eax, 255
.p_lenbyte_ok:
    mov [r14], al
    inc r14
    push rdx
    push rcx
    test rcx, rcx
    jz .p_pad
    mov rdi, r14
    mov rdx, rcx
    call ap_memcpy
.p_pad:
    pop rcx
    pop rdx
    sub rdx, rcx
    jz .next_code
    lea rdi, [r14 + rcx]
    xor esi, esi
    call ap_memset
    jmp .next_code

; --- Char ('c') ---
.loop_char:
    push rcx
    sub rsp, 8
    mov rax, [r13]
    add r13, 8
    V_TEST_PTR rax, rdx
    ja .err_char_pop
    mov rdx, [rax + PyObject.ob_type]
    IS_TYPE rdx, bytes_type
    je .c_ok_type
    test qword [rdx + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jz .err_char_pop
.c_ok_type:
    cmp qword [rax + PyBytesObject.ob_size], 1
    jne .err_char_pop
    mov al, [rax + PyBytesObject.data]
    mov [r14], al
    inc r14
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_char
    jmp .next_code
.err_char_pop:
    add rsp, 8
    pop rcx
    lea rdi, [rel st_e_char]
    call st_set_error
    jmp .fail

; --- Bool ('?') ---
.loop_bool:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    call obj_is_true
    ERR_M1 .fail_pop
    mov [r14], al
    inc r14
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_bool
    jmp .next_code

; --- Int8 ('b') ---
.loop_i8:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    mov esi, SC_I8
    movzx edx, byte [rbx + StructCode.letter]
    call st_extract_int
    test edx, edx
    jz .fail_pop
    mov [r14], al
    inc r14
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_i8
    jmp .next_code

; --- UInt8 ('B') ---
.loop_u8:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    mov esi, SC_U8
    movzx edx, byte [rbx + StructCode.letter]
    call st_extract_int
    test edx, edx
    jz .fail_pop
    mov [r14], al
    inc r14
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_u8
    jmp .next_code

; --- Int16 ('h') ---
.loop_i16:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    mov esi, SC_I16
    movzx edx, byte [rbx + StructCode.letter]
    call st_extract_int
    test edx, edx
    jz .fail_pop
    cmp byte [rbx + StructCode.big], 0
    je .w16_i
    rol ax, 8
.w16_i:
    mov [r14], ax
    add r14, 2
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_i16
    jmp .next_code

; --- UInt16 ('H') ---
.loop_u16:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    mov esi, SC_U16
    movzx edx, byte [rbx + StructCode.letter]
    call st_extract_int
    test edx, edx
    jz .fail_pop
    cmp byte [rbx + StructCode.big], 0
    je .w16_u
    rol ax, 8
.w16_u:
    mov [r14], ax
    add r14, 2
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_u16
    jmp .next_code

; --- Int32 ('i', std 'l') ---
.loop_i32:
    ; Fast inline SmallInt check for the hottest code
    mov rdi, [r13]
    V_IS_INT rdi, rdx
    jb .i32_slow
    V_TO_I64 rdi
    mov eax, edi
    cdqe
    cmp rax, rdi
    jne .i32_slow
    add r13, 8
    cmp byte [rbx + StructCode.big], 0
    je .w32_i_fast
    bswap eax
.w32_i_fast:
    mov [r14], eax
    add r14, 4
    dec rcx
    jnz .loop_i32
    jmp .next_code
.i32_slow:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    mov esi, SC_I32
    movzx edx, byte [rbx + StructCode.letter]
    call st_extract_int
    test edx, edx
    jz .fail_pop
    cmp byte [rbx + StructCode.big], 0
    je .w32_i
    bswap eax
.w32_i:
    mov [r14], eax
    add r14, 4
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_i32
    jmp .next_code

; --- UInt32 ('I', std 'L') ---
.loop_u32:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    mov esi, SC_U32
    movzx edx, byte [rbx + StructCode.letter]
    call st_extract_int
    test edx, edx
    jz .fail_pop
    cmp byte [rbx + StructCode.big], 0
    je .w32_u
    bswap eax
.w32_u:
    mov [r14], eax
    add r14, 4
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_u32
    jmp .next_code

; --- Int64 ('q', native 'l', 'n') ---
.loop_i64:
    mov rdi, [r13]
    V_IS_INT rdi, rdx
    jb .i64_slow
    V_TO_I64 rdi
    add r13, 8
    cmp byte [rbx + StructCode.big], 0
    je .w64_i_fast
    bswap rdi
.w64_i_fast:
    mov [r14], rdi
    add r14, 8
    dec rcx
    jnz .loop_i64
    jmp .next_code
.i64_slow:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    mov esi, SC_I64
    movzx edx, byte [rbx + StructCode.letter]
    call st_extract_int
    test edx, edx
    jz .fail_pop
    cmp byte [rbx + StructCode.big], 0
    je .w64_i
    bswap rax
.w64_i:
    mov [r14], rax
    add r14, 8
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_i64
    jmp .next_code

; --- UInt64 ('Q', native 'L', 'N', 'P') ---
.loop_u64:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    mov esi, SC_U64
    movzx edx, byte [rbx + StructCode.letter]
    call st_extract_int
    test edx, edx
    jz .fail_pop
    cmp byte [rbx + StructCode.big], 0
    je .w64_u
    bswap rax
.w64_u:
    mov [r14], rax
    add r14, 8
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_u64
    jmp .next_code

; --- Float16 ('e') ---
.loop_f16:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    call st_extract_f64
    test edx, edx
    jz .fail_pop
    mov rdi, rax
    call st_f64_to_f16
    test edx, edx
    jz .f16_ovf
    cmp byte [rbx + StructCode.big], 0
    je .w16_f
    rol ax, 8
.w16_f:
    mov [r14], ax
    add r14, 2
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_f16
    jmp .next_code

; --- Float32 ('f') ---
.loop_f32:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    call st_extract_f64
    test edx, edx
    jz .fail_pop
    movq xmm0, rax
    cvtsd2ss xmm1, xmm0
    movd edx, xmm1
    ; Check overflow: finite double narrowed to +/-Inf float
    mov r8, 0x7ff0000000000000
    and rax, r8
    cmp rax, r8
    je .f32_ok                  ; input was already Inf/NaN
    mov eax, edx
    and eax, 0x7f800000
    cmp eax, 0x7f800000
    jne .f32_ok
    cmp byte [rbx + StructCode.native], 0
    je .f32_ovf                 ; the C conversion gives an infinity
.f32_ok:
    cmp byte [rbx + StructCode.big], 0
    je .w32_f
    bswap edx
.w32_f:
    mov [r14], edx
    add r14, 4
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_f32
    jmp .next_code

.f16_ovf:
    lea rsi, [rel st_e_f16_ovf]
    jmp .flt_ovf
.f32_ovf:
    lea rsi, [rel st_e_f32_ovf]
.flt_ovf:
    mov rdi, [r13 - 8]
    call st_overflow
    jmp .fail_pop

; --- Float64 ('d') ---
.loop_f64:
    mov rax, [r13]
    V_IS_FLOAT rax, rdx
    jne .f64_slow
    V_TO_F64 rax
    add r13, 8
    cmp byte [rbx + StructCode.big], 0
    je .w64_f_fast
    bswap rax
.w64_f_fast:
    mov [r14], rax
    add r14, 8
    dec rcx
    jnz .loop_f64
    jmp .next_code
.f64_slow:
    push rcx
    sub rsp, 8
    mov rdi, [r13]
    add r13, 8
    call st_extract_f64
    test edx, edx
    jz .fail_pop
    cmp byte [rbx + StructCode.big], 0
    je .w64_f
    bswap rax
.w64_f:
    mov [r14], rax
    add r14, 8
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_f64

.next_code:
    add rbx, StructCode_size
    dec r12
    jmp .code_loop

.done:
    mov eax, 1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.err_bytes_arg:
    lea rdi, [rel st_e_bytes]
    call st_set_error
    jmp .fail
.err_pascal_arg:
    lea rdi, [rel st_e_pascal]
    call st_set_error
    jmp .fail
.fail_pop:
    add rsp, 8
    pop rcx
.fail:
    ; What was not reached is left as zeros.
    mov rcx, [rbp - SPB_SELF]
    mov rcx, [rcx + PyStructObject.s_size]
    add rcx, [rbp - SPB_DST]
    sub rcx, r14
    jle .zeroed
    mov rdi, r14
    xor eax, eax
    rep stosb
.zeroed:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC st_pack_into_buf

;; ============================================================================
;; st_unpack_from_buf(rdi = PyStructObject*, rsi = const uint8_t* src)
;;   -> rax = PyTupleObject* (owned) or 0 on error
;;
;; Caller has verified src has at least self->s_size bytes (and s_size >= 0).
;; Fails: 0
;; ============================================================================
SUB_SELF  equ 8
SUB_SRC   equ 16
SUB_TUP   equ 24
SUB_FRAME equ 32                ; + 4 pushes (rbx, r12, r13, r14) = 64, 16-aligned
global st_unpack_from_buf
DEF_FUNC st_unpack_from_buf, SUB_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - SUB_SELF], rdi
    mov [rbp - SUB_SRC], rsi

    mov rdi, [rdi + PyStructObject.s_nargs]
    call tuple_new
    mov [rbp - SUB_TUP], rax
    mov r13, [rax + PyTupleObject.ob_item] ; Value* dst cursor

    mov rdi, [rbp - SUB_SELF]
    mov rbx, [rdi + PyStructObject.s_codes]
    mov r12, [rdi + PyStructObject.s_ncodes]

.code_loop:
    test r12, r12
    jz .done
    mov r14, [rbp - SUB_SRC]
    add r14, [rbx + StructCode.offset]
    movzx eax, byte [rbx + StructCode.op]

    cmp eax, SC_PAD
    je .next_code
    cmp eax, SC_BYTES
    je .op_bytes
    cmp eax, SC_PASCAL
    je .op_pascal

    mov rcx, [rbx + StructCode.repeat]
    test rcx, rcx
    jz .next_code

    cmp eax, SC_I32
    je .loop_i32
    cmp eax, SC_I64
    je .loop_i64
    cmp eax, SC_F64
    je .loop_f64
    cmp eax, SC_U32
    je .loop_u32
    cmp eax, SC_U64
    je .loop_u64
    cmp eax, SC_I16
    je .loop_i16
    cmp eax, SC_U16
    je .loop_u16
    cmp eax, SC_I8
    je .loop_i8
    cmp eax, SC_U8
    je .loop_u8
    cmp eax, SC_F32
    je .loop_f32
    cmp eax, SC_F16
    je .loop_f16
    cmp eax, SC_BOOL
    je .loop_bool
    cmp eax, SC_CHAR
    je .loop_char
    jmp .next_code

; --- Bytes ('s') ---
.op_bytes:
    mov rdi, r14
    mov rsi, [rbx + StructCode.repeat]
    call bytes_from_data
    mov [r13], rax
    add r13, 8
    jmp .next_code

; --- Pascal ('p') ---
.op_pascal:
    mov rcx, [rbx + StructCode.repeat]
    test rcx, rcx
    jz .p_empty
    dec rcx
    movzx eax, byte [r14]
    cmp rax, rcx
    jbe .p_len_ok
    mov rax, rcx
.p_len_ok:
    lea rdi, [r14 + 1]
    mov rsi, rax
    call bytes_from_data
    mov [r13], rax
    add r13, 8
    jmp .next_code
.p_empty:
    xor edi, edi
    call bytes_new
    mov [r13], rax
    add r13, 8
    jmp .next_code

; --- Char ('c') ---
.loop_char:
    push rcx
    sub rsp, 8
    mov rdi, r14
    mov esi, 1
    call bytes_from_data
    mov [r13], rax
    add r13, 8
    inc r14
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_char
    jmp .next_code

; --- Bool ('?') ---
.loop_bool:
    cmp byte [r14], 0
    je .b_false
    lea rax, [rel bool_true]
    jmp .b_store
.b_false:
    lea rax, [rel bool_false]
.b_store:
    INCREF rax
    mov [r13], rax
    add r13, 8
    inc r14
    dec rcx
    jnz .loop_bool
    jmp .next_code

; --- Int8 ('b') ---
.loop_i8:
    movsx rax, byte [r14]
    V_PACK_I64 rax, rdx
    mov [r13], rax
    add r13, 8
    inc r14
    dec rcx
    jnz .loop_i8
    jmp .next_code

; --- UInt8 ('B') ---
.loop_u8:
    movzx eax, byte [r14]
    V_PACK_I64 rax, rdx
    mov [r13], rax
    add r13, 8
    inc r14
    dec rcx
    jnz .loop_u8
    jmp .next_code

; --- Int16 ('h') ---
.loop_i16:
    movzx eax, word [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r16_i
    rol ax, 8
.r16_i:
    movsx rax, ax
    V_PACK_I64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 2
    dec rcx
    jnz .loop_i16
    jmp .next_code

; --- UInt16 ('H') ---
.loop_u16:
    movzx eax, word [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r16_u
    rol ax, 8
.r16_u:
    V_PACK_I64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 2
    dec rcx
    jnz .loop_u16
    jmp .next_code

; --- Int32 ('i', std 'l') ---
.loop_i32:
    mov eax, dword [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r32_i
    bswap eax
.r32_i:
    cdqe
    V_PACK_I64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 4
    dec rcx
    jnz .loop_i32
    jmp .next_code

; --- UInt32 ('I', std 'L') ---
.loop_u32:
    mov eax, dword [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r32_u
    bswap eax
.r32_u:
    mov eax, eax
    V_PACK_I64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 4
    dec rcx
    jnz .loop_u32
    jmp .next_code

; --- Int64 ('q', native 'l', 'n') ---
.loop_i64:
    mov rax, [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r64_i
    bswap rax
.r64_i:
    V_PACK_I64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 8
    dec rcx
    jnz .loop_i64
    jmp .next_code

; --- UInt64 ('Q', native 'L', 'N', 'P') ---
.loop_u64:
    mov rax, [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r64_u
    bswap rax
.r64_u:
    test rax, rax
    js .u64_wide
    V_PACK_I64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 8
    dec rcx
    jnz .loop_u64
    jmp .next_code
.u64_wide:
    push rcx
    sub rsp, 8
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    call int_from_sm2
    mov [r13], rax
    add r13, 8
    add r14, 8
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_u64
    jmp .next_code

; --- Float16 ('e') ---
.loop_f16:
    push rcx
    sub rsp, 8
    movzx edi, word [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r16_f
    rol di, 8
.r16_f:
    call st_f16_to_f64
    V_FROM_F64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 2
    add rsp, 8
    pop rcx
    dec rcx
    jnz .loop_f16
    jmp .next_code

; --- Float32 ('f') ---
.loop_f32:
    mov eax, dword [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r32_f
    bswap eax
.r32_f:
    movd xmm0, eax
    cvtss2sd xmm0, xmm0
    movq rax, xmm0
    V_FROM_F64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 4
    dec rcx
    jnz .loop_f32
    jmp .next_code

; --- Float64 ('d') ---
.loop_f64:
    mov rax, [r14]
    cmp byte [rbx + StructCode.big], 0
    je .r64_f
    bswap rax
.r64_f:
    V_FROM_F64 rax, rdx
    mov [r13], rax
    add r13, 8
    add r14, 8
    dec rcx
    jnz .loop_f64

.next_code:
    add rbx, StructCode_size
    dec r12
    jmp .code_loop

.done:
    mov rax, [rbp - SUB_TUP]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC st_unpack_from_buf

section .rodata
st_e_not_int:   db "required argument is not an integer", 0
st_e_too_large: db "int too large to convert", 0
st_e_c_long:    db "Python int too large to convert to C long", 0
st_e_c_ulong:   db "Python int too large to convert to C unsigned long", 0
st_e_f16_ovf:   db "float too large to pack with e format", 0
st_e_f32_ovf:   db "float too large to pack with f format", 0
st_e_not_flt:   db "required argument is not a float", 0
st_e_char:      db "char format requires a bytes object of length 1", 0
st_e_bytes:     db "argument for 's' must be a bytes object", 0
st_e_pascal:    db "argument for 'p' must be a bytes object", 0
st_e_rng_i8:    db "'%c' format requires -128 <= number <= 127", 0
st_e_rng_u8:    db "'%c' format requires 0 <= number <= 255", 0
st_e_rng_i16:   db "'%c' format requires -32768 <= number <= 32767", 0
st_e_rng_u16:   db "'%c' format requires 0 <= number <= 65535", 0
st_e_rng_i32:   db "'%c' format requires -2147483648 <= number <= 2147483647", 0
st_e_rng_u32:   db "'%c' format requires 0 <= number <= 4294967295", 0
st_e_rng_i64:   db "'%c' format requires -9223372036854775808 <= number <= 9223372036854775807", 0
st_e_rng_u64:   db "'%c' format requires 0 <= number <= 18446744073709551615", 0
