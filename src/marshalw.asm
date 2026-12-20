;; ============================================================================
;; marshalw.asm -- marshal, going out.
;;
;; src/marshal.asm reads a .pyc and answers marshal.loads(); this writes.
;; They share a format and nothing else: there is no output buffer on the read
;; side, no writers, and marshal_refs is an INDEXED ARRAY -- it answers "what
;; was object number 7" and cannot answer "have I written this object before",
;; which is the question FLAG_REF asks on the way out.  So the memo here is an
;; identity table of its own.
;;
;; A separate file because marshal.asm is large and because the two directions
;; share no code; posixdir.asm and posixid.asm sit beside posix.asm for the
;; same reason.
;;
;; Versions 0 to 4 of the format are all written: 0 and 1 have floats in
;; decimal, and what has been written is referred to from 3 on.
;; ============================================================================

%include "src/include/object.inc"
%include "src/include/macros.inc"
%include "src/include/value.inc"
%include "src/include/marshal.inc"

MARSHAL_TYPE_NULL             equ 0x30
MARSHAL_TYPE_NONE             equ 0x4e
MARSHAL_TYPE_FALSE            equ 0x46
MARSHAL_TYPE_TRUE             equ 0x54
MARSHAL_TYPE_STOPITER         equ 0x53
MARSHAL_TYPE_ELLIPSIS         equ 0x2e
MARSHAL_TYPE_INT              equ 0x69
MARSHAL_TYPE_FLOAT            equ 0x66
MARSHAL_TYPE_BINARY_FLOAT     equ 0x67
MARSHAL_TYPE_COMPLEX          equ 0x78
MARSHAL_TYPE_BINARY_COMPLEX   equ 0x79
MARSHAL_TYPE_LONG             equ 0x6c
MARSHAL_TYPE_STRING           equ 0x73
MARSHAL_TYPE_REF              equ 0x72
MARSHAL_TYPE_TUPLE            equ 0x28
MARSHAL_TYPE_CODE             equ 0x63
MARSHAL_TYPE_SET              equ 0x3c
MARSHAL_TYPE_LIST             equ 0x5b
MARSHAL_TYPE_DICT             equ 0x7b
MARSHAL_TYPE_FROZENSET        equ 0x3e
MARSHAL_TYPE_ASCII            equ 0x61
MARSHAL_TYPE_SMALL_TUPLE      equ 0x29
MARSHAL_TYPE_SHORT_ASCII      equ 0x7a
MARSHAL_TYPE_UNICODE          equ 0x75
MARSHAL_TYPE_INTERNED         equ 0x74
MARSHAL_TYPE_ASCII_INTERNED   equ 0x41
MARSHAL_TYPE_SHORT_ASCII_INTERNED equ 0x5a
MARSHAL_FLAG_REF              equ 0x80
MAX_MARSHAL_STACK_DEPTH       equ 2000
; A set's entries are sixteen bytes and a dict's twenty-four; the two share a
; header and nothing else.
MW_SET_ENTRY_KEY              equ 8

extern dict_get
extern ap_malloc
extern ap_realloc
extern snprintf_c
extern ap_free
extern ap_memcpy
extern obj_decref
extern bytes_from_data
extern str_is_interned
extern bool_true
extern bool_false
extern ellipsis_singleton
extern int_type
extern str_type
extern bytes_type
extern tuple_type
extern list_type
extern dict_type
extern set_type
extern frozenset_type
extern float_type
extern complex_type
extern code_type
extern exc_ValueError_type
extern exc_TypeError_type
extern set_exception
extern __gmpz_sizeinbase
extern __gmpz_getlimbn
extern code_despecialize_buf

section .bss
;; The output.  One buffer for the whole dump, grown by doubling; a nested
;; object writes into the same one, which is why these are globals rather
;; than a parameter threaded through every writer.

;; The FLAG_REF memo: object pointer -> the index it was written at.  A flat
;; array searched linearly.  CPython uses a hash table; this is a dump, the
;; arrays are short in every real case, and a wrong answer here is a wrong
;; FILE rather than a slow one.

section .text

;; ============================================================================
;; mw_reserve(rdi = how many more bytes) -> rax = 1 ok, 0 out of memory
;; ============================================================================
MWR_NEED  equ 8             ; the size the buffer must reach
MWR_CAP   equ 16            ; the capacity being asked for, across the realloc
MWR_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL mw_reserve, MWR_FRAME
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_len]
    add rax, rdi
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rax, [r11 + MarshalState.ts_mw_cap]
    jbe .mwr_ok
    mov [rbp - MWR_NEED], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_cap]
    test rax, rax
    jnz .mwr_grow
    mov eax, 256
.mwr_grow:
    add rax, rax
    cmp rax, [rbp - MWR_NEED]
    jb .mwr_grow
    mov [rbp - MWR_CAP], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.ts_mw_buf]
    mov rsi, rax
    call ap_realloc
    test rax, rax
    jz .mwr_fail
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_buf], rax
    mov rax, [rbp - MWR_CAP]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_cap], rax
.mwr_ok:
    mov eax, 1
    leave
    ret
.mwr_fail:
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_error], 1
    xor eax, eax
    leave
    ret
END_FUNC mw_reserve

;; ============================================================================
;; mw_byte(rdi = the byte) -> nothing
;; ============================================================================
MWV_VAL   equ 8             ; the value, across the reserve
MWV_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL mw_byte, MWV_FRAME
    mov [rbp - MWV_VAL], rdi
    mov edi, 1
    call mw_reserve
    test eax, eax
    jz .mwb_out
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_buf]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.ts_mw_len]
    mov rdx, [rbp - MWV_VAL]
    mov [rax + rcx], dl
    mov r11, [gs:ThreadState.ts_marshal]
    inc qword [r11 + MarshalState.ts_mw_len]
.mwb_out:
    leave
    ret
END_FUNC mw_byte

;; ============================================================================
;; mw_long(rdi = an int32) -> nothing; four bytes, little-endian
;; ============================================================================
DEF_FUNC_LOCAL mw_long, MWV_FRAME
    mov [rbp - MWV_VAL], rdi
    mov edi, 4
    call mw_reserve
    test eax, eax
    jz .mwl_out
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_buf]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.ts_mw_len]
    mov rdx, [rbp - MWV_VAL]
    mov [rax + rcx], edx
    mov r11, [gs:ThreadState.ts_marshal]
    add qword [r11 + MarshalState.ts_mw_len], 4
.mwl_out:
    leave
    ret
END_FUNC mw_long

;; ============================================================================
;; mw_short(rdi = a 15-bit digit) -> nothing; two bytes, little-endian
;; ============================================================================
DEF_FUNC_LOCAL mw_short, MWV_FRAME
    mov [rbp - MWV_VAL], rdi
    mov edi, 2
    call mw_reserve
    test eax, eax
    jz .mws_out
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_buf]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.ts_mw_len]
    mov rdx, [rbp - MWV_VAL]
    mov [rax + rcx], dx
    mov r11, [gs:ThreadState.ts_marshal]
    add qword [r11 + MarshalState.ts_mw_len], 2
.mws_out:
    leave
    ret
END_FUNC mw_short

;; ============================================================================
;; mw_long64(rdi = an int64) -> nothing; eight bytes, little-endian
;; ============================================================================
DEF_FUNC_LOCAL mw_long64, MWV_FRAME
    mov [rbp - MWV_VAL], rdi
    mov edi, 8
    call mw_reserve
    test eax, eax
    jz .mwq_out
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_buf]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.ts_mw_len]
    mov rdx, [rbp - MWV_VAL]
    mov [rax + rcx], rdx
    mov r11, [gs:ThreadState.ts_marshal]
    add qword [r11 + MarshalState.ts_mw_len], 8
.mwq_out:
    leave
    ret
END_FUNC mw_long64

;; ============================================================================
;; mw_bytes(rdi = the data, rsi = how many) -> nothing; the bytes alone, with
;;   no length in front -- every caller writes its own first
;; ============================================================================
MWB_DATA  equ 8
MWB_LEN   equ 16
MWB_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL mw_bytes, MWB_FRAME
    mov [rbp - MWB_DATA], rdi
    mov [rbp - MWB_LEN], rsi
    mov rdi, rsi
    call mw_reserve
    test eax, eax
    jz .mwbs_out
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.ts_mw_buf]
    mov r11, [gs:ThreadState.ts_marshal]
    add rdi, [r11 + MarshalState.ts_mw_len]
    mov rsi, [rbp - MWB_DATA]
    mov rdx, [rbp - MWB_LEN]
    call ap_memcpy
    mov rax, [rbp - MWB_LEN]
    mov r11, [gs:ThreadState.ts_marshal]
    add [r11 + MarshalState.ts_mw_len], rax
.mwbs_out:
    leave
    ret
END_FUNC mw_bytes

;; mw_old_or_new(esi = the type code of a binary float or complex, edx = of one
;;   in decimal) -> esi = the one this version has
;; Keeps rdi.
;; ABI: leaf
DEF_FUNC_BARE_LOCAL mw_old_or_new
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_version], 1
    cmovle esi, edx
    ret
END_FUNC mw_old_or_new

;; mw_double(rdi = the bits of a double) -> nothing; eight bytes, or before
;;   version 2 a length of one byte and that many decimal digits
MDB_BUF   equ 32                ; "-1.2345678901234567e+300" and a NUL
MDB_FRAME equ 32                ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL mw_double, MDB_FRAME
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_version], 1
    jle .decimal
    leave
    jmp mw_long64
.decimal:
    movq xmm0, rdi
    ucomisd xmm0, xmm0
    jnp .number
    mov dword [rbp - MDB_BUF], "nan"    ; without the sign C would show
    mov eax, 3
    jmp .write
.number:
    lea rdi, [rbp - MDB_BUF]
    mov esi, MDB_BUF
    CSTRING rdx, "%.*g"
    mov ecx, 17
    call snprintf_c
.write:
    push rax
    push rax
    mov edi, eax
    call mw_byte
    pop rsi
    pop rsi
    lea rdi, [rbp - MDB_BUF]
    call mw_bytes
    leave
    ret
END_FUNC mw_double

;; ============================================================================
;; mw_memo_find(rdi = an object pointer) -> rax = its index + 1, or 0
;;
;; The FLAG_REF memo.  CPython keeps a hash table keyed by identity; this is a
;; flat array searched linearly, because a dump's shared objects are few and
;; a wrong answer here is a wrong FILE rather than a slow one.  The read side
;; cannot supply this: marshal_refs is an INDEXED ARRAY, answering "what was
;; object number 7", which is the opposite question.
;; ============================================================================
DEF_FUNC_LOCAL mw_memo_find, 16
    mov r11, [gs:ThreadState.ts_marshal]
    mov rsi, [r11 + MarshalState.ts_mw_memo]
    test rsi, rsi
    jz .mmf_no
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.ts_mw_memo_len]
    xor edx, edx
.mmf_loop:
    cmp rdx, rcx
    jae .mmf_no
    mov rax, rdx
    shl rax, 4                          ; sixteen bytes a pair; the scale
                                        ; factor only goes up to eight
    cmp [rsi + rax], rdi
    je .mmf_yes
    inc rdx
    jmp .mmf_loop
.mmf_yes:
    mov rax, [rsi + rax + 8]
    inc rax
    leave
    ret
.mmf_no:
    xor eax, eax
    leave
    ret
END_FUNC mw_memo_find

;; ============================================================================
;; mw_memo_add(rdi = an object pointer) -> nothing; remembers where it went
;; ============================================================================
MMA_OBJ   equ 8
MMA_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL mw_memo_add, MMA_FRAME
    mov [rbp - MMA_OBJ], rdi
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_memo_len]
    mov r11, [gs:ThreadState.ts_marshal]
    cmp rax, [r11 + MarshalState.ts_mw_memo_cap]
    jb .mma_room
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_memo_cap]
    test rax, rax
    jnz .mma_double
    mov eax, 16
    jmp .mma_alloc
.mma_double:
    add rax, rax
.mma_alloc:
    push rax
    push rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.ts_mw_memo]
    mov rsi, rax
    shl rsi, 4
    call ap_realloc
    pop rcx
    pop rcx
    test rax, rax
    jz .mma_fail
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_memo], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_memo_cap], rcx
.mma_room:
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_memo]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rcx, [r11 + MarshalState.ts_mw_memo_len]
    mov rsi, rcx
    shl rsi, 4
    add rax, rsi
    mov rdx, [rbp - MMA_OBJ]
    mov [rax], rdx
    ; The index a reference will name is how many objects have been memoised,
    ; which is the position CPython's w_ref assigns.
    mov [rax + 8], rcx
    mov r11, [gs:ThreadState.ts_marshal]
    inc qword [r11 + MarshalState.ts_mw_memo_len]
.mma_fail:
    leave
    ret
END_FUNC mw_memo_add

;; ============================================================================
;; mw_ref(rdi = the object, rsi = its type byte) -> rax = 1 when a back
;;   reference was written and the caller has nothing more to do
;;
;; CPython memoises every object big enough to be worth sharing -- which is
;; everything but the singletons and the small scalars -- and writes the type
;; byte with FLAG_REF set the first time.  Writing the byte is this
;; function's job either way, so a caller that comes here writes no byte of
;; its own.
;; ============================================================================
MWF_OBJ   equ 8
MWF_TYPE  equ 16
MWF_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL mw_ref, MWF_FRAME
    mov [rbp - MWF_OBJ], rdi
    mov [rbp - MWF_TYPE], rsi
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_version], 3
    jl .mwf_noref
    call mw_memo_find
    test rax, rax
    jz .mwf_first
    dec rax
    push rax
    push rax
    mov edi, MARSHAL_TYPE_REF
    call mw_byte
    pop rdi
    pop rcx
    call mw_long
    mov eax, 1
    leave
    ret
.mwf_first:
    mov rdi, [rbp - MWF_TYPE]
    or rdi, MARSHAL_FLAG_REF
    call mw_byte
    mov rdi, [rbp - MWF_OBJ]
    call mw_memo_add
    xor eax, eax
    leave
    ret
.mwf_noref:
    mov rdi, [rbp - MWF_TYPE]
    call mw_byte
    xor eax, eax
    leave
    ret
END_FUNC mw_ref

;; ============================================================================
;; mw_object(rdi = a Value) -> nothing; writes it, whatever it is
;;
;; The dispatch is on the OBJECT rather than on a byte, which is the one way
;; this is not a mirror of the reader.  A Value that is not a pointer is an
;; int or a float immediate and is settled first; everything else is a type
;; compare, and an EXACT type -- CPython refuses a subclass with
;; "unmarshallable object", because the reader would answer with the base and
;; the round trip would not hold.
;; ============================================================================
MWO_VAL   equ 8
MWO_OBJ   equ 16
MWO_I     equ 24
MWO_N     equ 32
MWO_DIGITS equ 40           ; the big-int fields, which need four more slots
MWO_ACC   equ 48
MWO_BIT   equ 56
MWO_FRAME equ 72            ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL mw_object, MWO_FRAME
    push rbx
    mov [rbp - MWO_VAL], rdi
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_error], 0
    jne .mwo_ret_now
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_depth]
    inc rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_depth], rax
    cmp rax, MAX_MARSHAL_STACK_DEPTH
    ja .mwo_too_deep

    ; An immediate: an int in +-2^50, or a float.
    V_TEST_PTR rdi, rcx
    jbe .mwo_pointer
    ; V_IS_INT answers in the CARRY flag, not in ZF: CF=0 means it is one.
    V_IS_INT rdi, rcx
    jb .mwo_immediate_float
    mov [rbp - MWO_OBJ], rdi
    V_TO_I64 rdi
    jmp .mwo_write_i64
.mwo_immediate_float:
    mov [rbp - MWO_OBJ], rdi
    mov rax, rdi
    V_TO_F64 rax
    jmp .mwo_write_float

.mwo_pointer:
    test rdi, rdi
    jz .mwo_null
    mov [rbp - MWO_OBJ], rdi
    mov rbx, rdi

    ; The singletons, which are identities rather than types.
    LOAD_NONE rax
    cmp rbx, rax
    je .mwo_none
    CMP_SYM rbx, bool_true
    je .mwo_true
    CMP_SYM rbx, bool_false
    je .mwo_false
    CMP_SYM rbx, ellipsis_singleton
    je .mwo_ellipsis
    ; StopIteration is the one exception class the marshal format encodes by
    ; dedicated type code; no other entry in the table is a singleton class.
    extern exc_StopIteration_type
    IS_TYPE rbx, exc_StopIteration_type
    je .mwo_stopiter

    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel int_type]
    cmp rax, rcx
    je .mwo_int
    IS_TYPE rax, float_type
    je .mwo_float
    IS_TYPE rax, complex_type
    je .mwo_complex
    IS_TYPE rax, str_type
    je .mwo_str
    IS_TYPE rax, bytes_type
    je .mwo_bytes
    IS_TYPE rax, tuple_type
    je .mwo_tuple
    IS_TYPE rax, list_type
    je .mwo_list
    IS_TYPE rax, dict_type
    je .mwo_dict
    IS_TYPE rax, set_type
    je .mwo_set
    IS_TYPE rax, frozenset_type
    je .mwo_frozenset
    IS_TYPE rax, code_type
    je .mwo_code
    ; Buffer-protocol objects (memoryview, bytearray, array.array, mmap, ...).
    extern memoryview_type
    IS_TYPE rax, memoryview_type
    je .mwo_memoryview
    mov rdi, rbx
    extern bytes_like_ptr_len
    call bytes_like_ptr_len
    test ecx, ecx
    jnz .mwo_buffer
    jmp .mwo_unmarshallable

.mwo_null:
    mov edi, MARSHAL_TYPE_NULL
    call mw_byte
    jmp .mwo_out
.mwo_none:
    mov edi, MARSHAL_TYPE_NONE
    call mw_byte
    jmp .mwo_out
.mwo_true:
    mov edi, MARSHAL_TYPE_TRUE
    call mw_byte
    jmp .mwo_out
.mwo_false:
    mov edi, MARSHAL_TYPE_FALSE
    call mw_byte
    jmp .mwo_out
.mwo_ellipsis:
    mov edi, MARSHAL_TYPE_ELLIPSIS
    call mw_byte
    jmp .mwo_out
.mwo_stopiter:
    mov edi, MARSHAL_TYPE_STOPITER
    call mw_byte
    jmp .mwo_out

.mwo_float:
    mov rax, [rbx + PyFloatObject.value]
.mwo_write_float:
    mov [rbp - MWO_N], rax
    mov rdi, [rbp - MWO_OBJ]
    mov esi, MARSHAL_TYPE_BINARY_FLOAT
    mov edx, MARSHAL_TYPE_FLOAT
    call mw_old_or_new
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rdi, [rbp - MWO_N]
    call mw_double
    jmp .mwo_out

.mwo_complex:
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_BINARY_COMPLEX
    mov edx, MARSHAL_TYPE_COMPLEX
    call mw_old_or_new
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rdi, [rbx + PyComplexObject.cval_real]
    call mw_double
    mov rdi, [rbx + PyComplexObject.cval_imag]
    call mw_double
    jmp .mwo_out

.mwo_int:
    ; What fits 32 bits is an 'i', and anything wider 15-bit digits, an 'l'.
    mov rdi, rbx
    INT_OBJ_I64 rdi, rax, .mwo_bigint
.mwo_write_i64:
    mov [rbp - MWO_N], rdi
    movsxd rax, edi
    cmp rax, rdi
    jne .mwo_write_i64_wide
    mov rdi, [rbp - MWO_OBJ]
    mov esi, MARSHAL_TYPE_INT
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rdi, [rbp - MWO_N]
    call mw_long
    jmp .mwo_out
.mwo_write_i64_wide:
    mov rdi, [rbp - MWO_OBJ]
    mov esi, MARSHAL_TYPE_LONG
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rdx, [rbp - MWO_N]
    mov rax, rdx
    neg rax
    cmovs rax, rdx
    mov [rbp - MWO_ACC], rax            ; the magnitude
    bsr rax, rax
    xor edx, edx
    mov ecx, 15
    div rcx
    lea edi, [rax + 1]                  ; how many digits
    mov eax, edi
    neg eax
    cmp qword [rbp - MWO_N], 0
    cmovl edi, eax
    call mw_long
.mwo_wide_digit:
    mov rdi, [rbp - MWO_ACC]
    and edi, 0x7fff
    call mw_short
    shr qword [rbp - MWO_ACC], 15
    jnz .mwo_wide_digit
    jmp .mwo_out

.mwo_bigint:
    ; CPython's 'l': a signed digit count, then that many 15-bit digits,
    ; least significant first.  The sign is the COUNT's, which is why the
    ; magnitude and the sign are read apart here.
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_LONG
    call mw_ref
    test eax, eax
    jnz .mwo_out
    ; mpz_sgn is a C macro rather than a function, so the sign is read where
    ; the macro reads it: mpz_t is {alloc:4, size:4, *d:8} and `size` is
    ; NEGATIVE for a negative number.
    movsxd rax, dword [rbx + PyIntObject.mpz + 4]
    mov [rbp - MWO_N], rax              ; the sign, for the count below
    lea rdi, [rbx + PyIntObject.mpz]
    mov esi, 2
    call __gmpz_sizeinbase              ; bits, rounded up
    add rax, 14
    xor edx, edx
    mov ecx, 15
    div rcx
    mov [rbp - MWO_DIGITS], rax
    mov rdi, rax
    cmp qword [rbp - MWO_N], 0
    jge .mwo_long_count
    neg rdi
.mwo_long_count:
    call mw_long

    ; The digits.  mpz_tstbit answers the INFINITE-PRECISION TWO'S COMPLEMENT
    ; bit, so a negative number's came out as the complement of its magnitude
    ; -- the header was right and the body was a different number.
    ; mpz_getlimbn is the accessor that reads the MAGNITUDE, which is what a
    ; sign-and-digits format wants, and it answers 0 past the end so the last
    ; digit needs no special case.
    mov qword [rbp - MWO_I], 0
.mwo_long_digit:
    mov rax, [rbp - MWO_I]
    cmp rax, [rbp - MWO_DIGITS]
    jae .mwo_out
    ; The digit starts at bit 15*k, which is limb 15*k/64, shift 15*k%64.
    mov rax, [rbp - MWO_I]
    imul rax, rax, 15
    mov [rbp - MWO_BIT], rax
    mov rsi, rax
    shr rsi, 6
    lea rdi, [rbx + PyIntObject.mpz]
    call __gmpz_getlimbn
    mov rcx, [rbp - MWO_BIT]
    and rcx, 63
    shr rax, cl
    mov [rbp - MWO_ACC], rax
    ; When fewer than fifteen bits are left in this limb, the rest are the
    ; low bits of the next one.
    cmp rcx, 64 - 15
    jbe .mwo_long_one_limb
    mov rsi, [rbp - MWO_BIT]
    shr rsi, 6
    inc rsi
    lea rdi, [rbx + PyIntObject.mpz]
    call __gmpz_getlimbn
    mov rcx, [rbp - MWO_BIT]
    and rcx, 63
    neg rcx
    add rcx, 64
    shl rax, cl
    or [rbp - MWO_ACC], rax
.mwo_long_one_limb:
    mov rdi, [rbp - MWO_ACC]
    and rdi, 0x7fff
    call mw_short
    inc qword [rbp - MWO_I]
    jmp .mwo_long_digit

.mwo_str:
    ; Version < 3: always non-interned TYPE_UNICODE ('u') with 4-byte length.
    ; Version 3: TYPE_UNICODE or TYPE_INTERNED with 4-byte length.
    ; Version >= 4: SHORT_ASCII / ASCII / UNICODE (and _INTERNED variants).
    mov qword [rbp - MWO_N], 0          ; 1 = the SHORT form's one-byte length
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_version], 3
    jge .mwo_str_v3plus
    mov esi, MARSHAL_TYPE_UNICODE
    jmp .mwo_str_ref
.mwo_str_v3plus:
    mov rdi, rbx
    call str_is_interned
    mov [rbp - MWO_I], rax              ; 1 = interned
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_version], 4
    jl .mwo_str_unicode
    mov rax, [rbx + PyStrObject.ob_size]
    cmp rax, [rbx + PyStrObject.ob_length]
    jne .mwo_str_unicode
    cmp rax, 256
    jae .mwo_str_ascii
    mov qword [rbp - MWO_N], 1
    mov esi, MARSHAL_TYPE_SHORT_ASCII
    cmp qword [rbp - MWO_I], 0
    je .mwo_str_ref
    mov esi, MARSHAL_TYPE_SHORT_ASCII_INTERNED
    jmp .mwo_str_ref
.mwo_str_ascii:
    mov esi, MARSHAL_TYPE_ASCII
    cmp qword [rbp - MWO_I], 0
    je .mwo_str_ref
    mov esi, MARSHAL_TYPE_ASCII_INTERNED
    jmp .mwo_str_ref
.mwo_str_unicode:
    mov esi, MARSHAL_TYPE_UNICODE
    cmp qword [rbp - MWO_I], 0
    je .mwo_str_ref
    mov esi, MARSHAL_TYPE_INTERNED
.mwo_str_ref:
    mov rdi, rbx
    call mw_ref
    test eax, eax
    jnz .mwo_out                        ; a back reference; nothing more
    mov rdi, [rbx + PyStrObject.ob_size]
    cmp qword [rbp - MWO_N], 0
    je .mwo_str_long_len
    call mw_byte
    jmp .mwo_str_data
.mwo_str_long_len:
    call mw_long
.mwo_str_data:
    lea rdi, [rbx + PyStrObject.data]
    mov rsi, [rbx + PyStrObject.ob_size]
    call mw_bytes
    jmp .mwo_out

.mwo_bytes:
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_STRING
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rdi, [rbx + PyBytesObject.ob_size]
    call mw_long
    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbx + PyBytesObject.ob_size]
    call mw_bytes
    jmp .mwo_out

.mwo_tuple:
    mov rax, [rbx + PyTupleObject.ob_size]
    mov [rbp - MWO_N], rax
    mov rdi, rbx
    cmp rax, 256
    jae .mwo_long_tuple
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_version], 4
    jl .mwo_long_tuple
    mov esi, MARSHAL_TYPE_SMALL_TUPLE
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rdi, [rbp - MWO_N]
    call mw_byte
    jmp .mwo_items
.mwo_long_tuple:
    mov esi, MARSHAL_TYPE_TUPLE
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rax, [rbp - MWO_N]
    mov rdi, rax
    call mw_long
    jmp .mwo_items

.mwo_list:
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_LIST
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rax, [rbx + PyListObject.ob_size]
    mov [rbp - MWO_N], rax
    mov rdi, rax
    call mw_long

;; The items of a tuple or a list, which are laid out the same way: a
;; pointer to a Value[] and a count.
.mwo_items:
    mov qword [rbp - MWO_I], 0
.mwo_item_loop:
    mov rcx, [rbp - MWO_I]
    cmp rcx, [rbp - MWO_N]
    jae .mwo_out
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    call mw_object
    inc qword [rbp - MWO_I]
    jmp .mwo_item_loop

.mwo_dict:
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_DICT
    call mw_ref
    test eax, eax
    jnz .mwo_out
    ; A dict is written as key, value, key, value and terminated by a NULL,
    ; which is why there is no count.
    mov qword [rbp - MWO_I], 0
.mwo_dict_loop:
    OBJ_LOCK rbx
    mov rcx, [rbp - MWO_I]
    cmp rcx, [rbx + PyDictObject.capacity]
    jae .mwo_dict_unlock_done
    mov rax, [rbx + PyDictObject.entries]
    imul rdx, rcx, DictEntry_size
    add rax, rdx
    mov rdi, [rax + DictEntry.key]
    test rdi, rdi
    jz .mwo_dict_unlock_next
    mov rdx, [rax + DictEntry.value]
    mov [rbp - MWO_OBJ], rdx
    INCREF_V rdi, rcx
    INCREF_V rdx, rcx
    OBJ_UNLOCK rbx
    push rdi
    push rdi
    call mw_object
    pop rdi
    pop rdi
    DECREF_V rdi, rcx
    mov rdi, [rbp - MWO_OBJ]
    call mw_object
    mov rdi, [rbp - MWO_OBJ]
    DECREF_V rdi, rcx
    jmp .mwo_dict_next
.mwo_dict_unlock_next:
    OBJ_UNLOCK rbx
.mwo_dict_next:
    inc qword [rbp - MWO_I]
    jmp .mwo_dict_loop
.mwo_dict_unlock_done:
    OBJ_UNLOCK rbx
.mwo_dict_done:
    mov edi, MARSHAL_TYPE_NULL
    call mw_byte
    jmp .mwo_out

.mwo_set:
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_SET
    jmp .mwo_set_common
.mwo_frozenset:
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_FROZENSET
.mwo_set_common:
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rdi, [rbx + PySetObject.ob_size]
    call mw_long
    cmp qword [rbx + PySetObject.ob_size], 1
    ja .mwo_set_sorted
    mov qword [rbp - MWO_I], 0
.mwo_set_loop:
    OBJ_LOCK rbx
    mov rcx, [rbp - MWO_I]
    cmp rcx, [rbx + PySetObject.capacity]
    jae .mwo_set_unlock_out
    mov rax, [rbx + PySetObject.entries]
    mov rdx, rcx
    shl rdx, 4                          ; SET_ENTRY_SIZE, and not DictEntry's
    add rax, rdx
    mov rdi, [rax + MW_SET_ENTRY_KEY]
    test rdi, rdi
    jz .mwo_set_unlock_next
    mov [rbp - MWO_OBJ], rdi
    INCREF_V rdi, rcx
    OBJ_UNLOCK rbx
    call mw_object
    mov rdi, [rbp - MWO_OBJ]
    DECREF_V rdi, rcx
    jmp .mwo_set_next
.mwo_set_unlock_next:
    OBJ_UNLOCK rbx
.mwo_set_next:
    inc qword [rbp - MWO_I]
    jmp .mwo_set_loop
.mwo_set_unlock_out:
    OBJ_UNLOCK rbx
    jmp .mwo_out
.mwo_set_sorted:
    mov rdi, rbx
    call mw_write_set_sorted
    jmp .mwo_out

.mwo_memoryview:
    mov rdi, rbx
    extern memoryview_as_bytes
    call memoryview_as_bytes    ; err: 0 on released memoryview, recorded below
    ERR_NULL .mwo_exc_pending
    mov [rbp - MWO_OBJ], rax    ; temp PyBytesObject* (ours)
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_STRING
    call mw_ref
    test eax, eax
    jnz .mwo_mv_drop
    mov rax, [rbp - MWO_OBJ]
    mov rdi, [rax + PyBytesObject.ob_size]
    call mw_long
    mov rax, [rbp - MWO_OBJ]
    lea rdi, [rax + PyBytesObject.data]
    mov rsi, [rax + PyBytesObject.ob_size]
    call mw_bytes
.mwo_mv_drop:
    mov rdi, [rbp - MWO_OBJ]
    call obj_decref
    jmp .mwo_out

.mwo_buffer:
    ; rax = data ptr, r10 = length (from bytes_like_ptr_len)
    mov [rbp - MWO_OBJ], rax
    mov [rbp - MWO_N], r10
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_STRING
    call mw_ref
    test eax, eax
    jnz .mwo_out
    mov rdi, [rbp - MWO_N]
    call mw_long
    mov rdi, [rbp - MWO_OBJ]
    mov rsi, [rbp - MWO_N]
    call mw_bytes
    jmp .mwo_out

.mwo_code:
    mov rdi, rbx
    mov esi, MARSHAL_TYPE_CODE
    call mw_ref
    test eax, eax
    jnz .mwo_out
    call mw_code_fields

.mwo_out:
    mov r11, [gs:ThreadState.ts_marshal]
    dec qword [r11 + MarshalState.ts_mw_depth]
.mwo_ret_now:
    pop rbx
    leave
    ret

.mwo_too_deep:
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_error], 3
    jmp .mwo_out
.mwo_exc_pending:
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_error], 4
    jmp .mwo_out
.mwo_unmarshallable:
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_error], 2
    jmp .mwo_out
END_FUNC mw_object

;; ============================================================================
;; mw_set_pair_cmp(rdi = const Pair *a, rsi = const Pair *b) -> eax
;; Pair = { PyBytesObject *key_bytes, Value elem }
;; Lexicographic comparison of key_bytes for qsort (bpo-37596).
;; ============================================================================
DEF_FUNC_LOCAL mw_set_pair_cmp
    push rbx
    push r12
    mov rax, [rdi]              ; a->key_bytes
    mov rcx, [rsi]              ; b->key_bytes
    mov rbx, [rax + PyBytesObject.ob_size]
    mov r12, [rcx + PyBytesObject.ob_size]
    mov rdx, rbx
    cmp rdx, r12
    jbe .mspc_min_ok
    mov rdx, r12
.mspc_min_ok:
    lea rdi, [rax + PyBytesObject.data]
    lea rsi, [rcx + PyBytesObject.data]
    extern ap_memcmp
    call ap_memcmp
    test eax, eax
    jnz .mspc_done
    cmp rbx, r12
    jb .mspc_lt
    ja .mspc_gt
    xor eax, eax
    jmp .mspc_done
.mspc_lt:
    mov eax, -1
    jmp .mspc_done
.mspc_gt:
    mov eax, 1
.mspc_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC mw_set_pair_cmp

;; ============================================================================
;; mw_write_set_sorted(rdi = PySetObject *) -> nothing
;; Writes elements of a set/frozenset in deterministic lexicographic order of
;; their independently marshalled bytes (CPython bpo-37596), so output is
;; identical across PYTHONHASHSEED values even with backreferences.
;; ============================================================================
MWS_SET   equ 8
MWS_ITEMS equ 16            ; Pair* { key_bytes, elem }
MWS_COUNT equ 24
MWS_I     equ 32
MWS_ERR   equ 40
MWS_SAVE  equ 120           ; 9 saved writer globals [rbp-120 .. rbp-56]
MWS_FRAME equ 120           ; + 2 pushes = 136... wait: 120 + 16 = 136 -> make 128!
DEF_FUNC_LOCAL mw_write_set_sorted, 128
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - MWS_SET], rdi
    mov qword [rbp - MWS_ITEMS], 0
    mov qword [rbp - MWS_COUNT], 0
    mov qword [rbp - MWS_ERR], 0

    ; Snapshot all live elements under OBJ_LOCK (INCREF'd).
    OBJ_LOCK rbx
    mov r12, [rbx + PySetObject.ob_size]
    test r12, r12
    jz .mws_unlock_empty
    mov rdi, r12
    shl rdi, 4                  ; n * 16 bytes
    call ap_malloc
    mov [rbp - MWS_ITEMS], rax
    xor ecx, ecx                ; slot index
    xor edx, edx                ; output count
    mov rsi, [rbx + PySetObject.capacity]
    mov r8, [rbx + PySetObject.entries]
.mws_snap:
    cmp rcx, rsi
    jae .mws_snap_done
    cmp rdx, r12
    jae .mws_snap_done
    mov r9, rcx
    shl r9, 4
    mov r10, [r8 + r9 + MW_SET_ENTRY_KEY]
    test r10, r10
    jz .mws_snap_next
    INCREF_V r10, r11
    mov r9, rdx
    shl r9, 4
    mov qword [rax + r9], 0     ; key_bytes = NULL
    mov [rax + r9 + 8], r10     ; elem
    inc rdx
.mws_snap_next:
    inc rcx
    jmp .mws_snap
.mws_snap_done:
    mov [rbp - MWS_COUNT], rdx
    OBJ_UNLOCK rbx

    ; Save parent writer state on stack.
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_buf]
    mov [rbp - MWS_SAVE], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_len]
    mov [rbp - MWS_SAVE + 8], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_cap]
    mov [rbp - MWS_SAVE + 16], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_error]
    mov [rbp - MWS_SAVE + 24], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_memo]
    mov [rbp - MWS_SAVE + 32], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_memo_len]
    mov [rbp - MWS_SAVE + 40], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_memo_cap]
    mov [rbp - MWS_SAVE + 48], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_version]
    mov [rbp - MWS_SAVE + 56], rax
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_depth]
    mov [rbp - MWS_SAVE + 64], rax

    ; Dump each element independently to obtain its sort key.
    mov qword [rbp - MWS_I], 0
.mws_key_loop:
    mov rcx, [rbp - MWS_I]
    cmp rcx, [rbp - MWS_COUNT]
    jae .mws_keys_done
    call mw_begin
    mov rax, [rbp - MWS_SAVE + 56]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_version], rax
    mov rax, [rbp - MWS_SAVE + 64]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_depth], rax
    mov rax, [rbp - MWS_ITEMS]
    mov rcx, [rbp - MWS_I]
    shl rcx, 4
    mov rdi, [rax + rcx + 8]
    call mw_object
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_mw_error]
    mov [rbp - MWS_ERR], rax
    call mw_end
    test rax, rax
    jz .mws_keys_done
    mov rdx, [rbp - MWS_ITEMS]
    mov rcx, [rbp - MWS_I]
    shl rcx, 4
    mov [rdx + rcx], rax
    inc qword [rbp - MWS_I]
    jmp .mws_key_loop

.mws_keys_done:
    ; Restore parent writer state.
    mov rax, [rbp - MWS_SAVE]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_buf], rax
    mov rax, [rbp - MWS_SAVE + 8]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_len], rax
    mov rax, [rbp - MWS_SAVE + 16]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_cap], rax
    mov rax, [rbp - MWS_SAVE + 24]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_error], rax
    mov rax, [rbp - MWS_SAVE + 32]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_memo], rax
    mov rax, [rbp - MWS_SAVE + 40]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_memo_len], rax
    mov rax, [rbp - MWS_SAVE + 48]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_memo_cap], rax
    mov rax, [rbp - MWS_SAVE + 56]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_version], rax
    mov rax, [rbp - MWS_SAVE + 64]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_depth], rax

    mov rax, [rbp - MWS_ERR]
    test rax, rax
    jz .mws_sort
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_error], rax
    jmp .mws_cleanup

.mws_sort:
    mov rdi, [rbp - MWS_ITEMS]
    mov rsi, [rbp - MWS_COUNT]
    mov edx, 16
    lea rcx, [rel mw_set_pair_cmp]
    extern qsort
    call qsort wrt ..plt

    ; Write elements in deterministic sorted order into parent stream.
    mov qword [rbp - MWS_I], 0
.mws_write_loop:
    mov rcx, [rbp - MWS_I]
    cmp rcx, [rbp - MWS_COUNT]
    jae .mws_cleanup
    mov rax, [rbp - MWS_ITEMS]
    shl rcx, 4
    mov rdi, [rax + rcx + 8]
    call mw_object
    inc qword [rbp - MWS_I]
    jmp .mws_write_loop

.mws_cleanup:
    mov qword [rbp - MWS_I], 0
.mws_free_loop:
    mov rcx, [rbp - MWS_I]
    cmp rcx, [rbp - MWS_COUNT]
    jae .mws_free_arr
    mov rax, [rbp - MWS_ITEMS]
    shl rcx, 4
    mov rdi, [rax + rcx]
    test rdi, rdi
    jz .mws_no_key
    call obj_decref
.mws_no_key:
    mov rax, [rbp - MWS_ITEMS]
    mov rcx, [rbp - MWS_I]
    shl rcx, 4
    mov rdi, [rax + rcx + 8]
    DECREF_V rdi, rdx
    inc qword [rbp - MWS_I]
    jmp .mws_free_loop
.mws_free_arr:
    mov rdi, [rbp - MWS_ITEMS]
    test rdi, rdi
    jz .mws_done
    call ap_free
    jmp .mws_done
.mws_unlock_empty:
    OBJ_UNLOCK rbx
.mws_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC mw_write_set_sorted

;; ============================================================================
;; mw_code_fields(rbx = the code object) -> nothing
;;
;; The seventeen fields, in the order the reader takes them.  That order is
;; the format: mdo_code in marshal.asm read backwards is this function, and
;; the two must be edited together or a .pyc written here will not load.
;;
;; co_code is not a field of PyCodeObject here -- the bytecode lives INLINE
;; at the end of the object, with co_code_len saying how much -- so it is
;; written as a bytes object built for the purpose rather than passed along.
;; ============================================================================
MCF_BUF   equ 8
MCF_LEN   equ 16
MCF_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL mw_code_fields, MCF_FRAME
    mov edi, [rbx + PyCodeObject.co_argcount]
    call mw_long
    mov edi, [rbx + PyCodeObject.co_posonlyargcount]
    call mw_long
    mov edi, [rbx + PyCodeObject.co_kwonlyargcount]
    call mw_long
    mov edi, [rbx + PyCodeObject.co_stacksize]
    call mw_long
    mov edi, [rbx + PyCodeObject.co_flags]
    call mw_long

    ; co_code, as bytes.  The code is stored INLINE in the code object, so
    ; there is no bytes object to hand over and one is built here.
    ;
    ; It is written UNFLAGGED -- straight through mw_byte rather than through
    ; mw_ref -- because it is a temporary.  Memoising it puts its address in
    ; the table and then frees it, and the next code object's temporary is
    ; allocated at the same address; mw_memo_find matched, and the inner code
    ; object of `class A(property)` was handed the OUTER one's bytecode.  It
    ; read back as a valid code object running the wrong instructions, which
    ; is how it surfaced: a class body that stored its own docstring onto
    ; `property.__doc__`.  Nothing is lost by not memoising it -- no two code
    ; objects share one co_code, so the entry could never have been hit.
    mov edi, MARSHAL_TYPE_STRING
    call mw_byte
    movsxd rdi, dword [rbx + PyCodeObject.co_code_len]
    mov [rbp - MCF_LEN], rdi
    call mw_long
    mov rdi, [rbp - MCF_LEN]
    test rdi, rdi
    jle .mcf_code_done
    ; Copy and despecialize co_code so quickened opcodes and inline-cache
    ; pointers never leak into marshaled bytecode.
    call ap_malloc
    mov [rbp - MCF_BUF], rax
    mov rdi, rax
    lea rsi, [rbx + PyCodeObject.co_code]
    mov rdx, [rbp - MCF_LEN]
    call ap_memcpy
    mov rdi, [rbp - MCF_BUF]
    mov rsi, [rbp - MCF_LEN]
    call code_despecialize_buf
    mov rdi, [rbp - MCF_BUF]
    mov rsi, [rbp - MCF_LEN]
    call mw_bytes
    mov rdi, [rbp - MCF_BUF]
    call ap_free
.mcf_code_done:

    mov rdi, [rbx + PyCodeObject.co_consts]
    call mw_object
    mov rdi, [rbx + PyCodeObject.co_names]
    call mw_object
    mov rdi, [rbx + PyCodeObject.co_localsplusnames]
    call mw_object
    mov rdi, [rbx + PyCodeObject.co_localspluskinds]
    call mw_object
    mov rdi, [rbx + PyCodeObject.co_filename]
    call mw_object
    mov rdi, [rbx + PyCodeObject.co_name]
    call mw_object
    mov rdi, [rbx + PyCodeObject.co_qualname]
    call mw_object
    mov edi, [rbx + PyCodeObject.co_firstlineno]
    call mw_long
    mov rdi, [rbx + PyCodeObject.co_linetable]
    call mw_object
    mov rdi, [rbx + PyCodeObject.co_exceptiontable]
    call mw_object
    leave
    ret
END_FUNC mw_code_fields

;; ============================================================================
;; mw_begin() -> nothing; starts a dump
;;
;; One dump's lifetime.  The buffer and the memo are globals because a nested
;; object writes into the same ones; this and mw_end are what make a dump a
;; unit, and they are what a caller must bracket every top-level write with.
;; ============================================================================
DEF_FUNC_LOCAL mw_begin, 16
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_buf], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_len], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_cap], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_error], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_memo], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_memo_len], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_memo_cap], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_version], 4
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_depth], 0
    leave
    ret
END_FUNC mw_begin

;; ============================================================================
;; mw_end() -> rax = the bytes written, owned, or 0 when something refused
;; ============================================================================
MWE_OUT   equ 8
MWE_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL mw_end, MWE_FRAME
    mov qword [rbp - MWE_OUT], 0
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_error], 0
    jne .mwe_free
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.ts_mw_buf]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rsi, [r11 + MarshalState.ts_mw_len]
    call bytes_from_data
    mov [rbp - MWE_OUT], rax
.mwe_free:
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.ts_mw_buf]
    test rdi, rdi
    jz .mwe_no_buf
    call ap_free
.mwe_no_buf:
    mov r11, [gs:ThreadState.ts_marshal]
    mov rdi, [r11 + MarshalState.ts_mw_memo]
    test rdi, rdi
    jz .mwe_no_memo
    call ap_free
.mwe_no_memo:
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_buf], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_memo], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_cap], 0
    mov r11, [gs:ThreadState.ts_marshal]
    mov qword [r11 + MarshalState.ts_mw_memo_cap], 0
    mov rax, [rbp - MWE_OUT]
    leave
    ret
END_FUNC mw_end

;; ============================================================================
;; marshal_dumps_fn(rdi = the argument array, rsi = how many)
;;   -> rax = the bytes, as a Value
;;
;; marshal.dumps(value, version=4).
;; ============================================================================
MDS_VAL   equ 8             ; the object, across mw_begin
MDS_VER   equ 16            ; version Value (owned if heap int, or immediate)
MDS_VI64  equ 24            ; parsed integer version
MDS_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global marshal_dumps_fn
DEF_FUNC marshal_dumps_fn, MDS_FRAME
    ENSURE_MARSHAL
    test rsi, rsi
    jz .mds_args
    cmp rsi, 2
    ja .mds_args
    mov rax, [rdi]
    mov [rbp - MDS_VAL], rax
    mov rax, V_INT(4)
    mov [rbp - MDS_VER], rax
    mov qword [rbp - MDS_VI64], 4
    cmp rsi, 2
    jb .mds_audit
    mov rdi, [rdi + 8]
    extern obj_as_index
    call obj_as_index
    ERR_M1 .mds_oom
    mov [rbp - MDS_VI64], rax
    mov rdi, rax
    call val_from_i64
    mov [rbp - MDS_VER], rax
.mds_audit:
    extern audit_emit_cstr2
    CSTRING rdi, "marshal.dumps"
    mov rsi, [rbp - MDS_VAL]
    mov rdx, [rbp - MDS_VER]
    call audit_emit_cstr2       ; err: preserved across ver decref below
    push rax
    sub rsp, 8
    mov rdi, [rbp - MDS_VER]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_M1 .mds_oom
    call mw_begin
    mov rax, [rbp - MDS_VI64]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_version], rax
    mov rdi, [rbp - MDS_VAL]
    call mw_object
    call mw_end
    test rax, rax
    jz .mds_failed
    leave
    ret
.mds_failed:
    ; mw_error 2 = unmarshallable, 3 = recursion limit, 4 = exc pending, 1 = oom
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_error], 2
    je .mds_unmarsh
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_error], 3
    je .mds_too_deep
    jmp .mds_oom
.mds_unmarsh:
    SET_EXC exc_ValueError_type, "unmarshallable object"
    jmp .mds_oom
.mds_too_deep:
    SET_EXC exc_ValueError_type, "too deeply nested"
.mds_oom:
    xor eax, eax
    xor edx, edx
    leave
    ret
.mds_args:
    FAIL exc_TypeError_type, "dumps() takes 1 or 2 arguments", .mds_oom
END_FUNC marshal_dumps_fn

;; ============================================================================
;; marshal_dump_fn(value, file, version=4) -> None
;;
;; marshal.dump().  The file is anything with a .write that takes bytes,
;; which is what CPython's accepts once its own fast path for a real file
;; object declines -- and the only kind this has.
;; ============================================================================
extern obj_getattr_opt
extern obj_call_n
extern set_no_attribute
extern str_intern_cstr
MDP_ARGS  equ 24            ; the one Value handed to .write; see the note on
                            ; an argument array growing upward
MDP_FILE  equ 32
MDP_BYTES equ 40
MDP_NAME  equ 48
MDP_VER   equ 56
MDP_VI64  equ 64
MDP_FRAME equ 72            ; + 1 push = 80, 16-aligned
global marshal_dump_fn
DEF_FUNC marshal_dump_fn, MDP_FRAME
    push rbx
    ENSURE_MARSHAL
    cmp rsi, 2
    jb .mdp_args
    cmp rsi, 3
    ja .mdp_args
    mov rbx, rdi
    mov rax, [rbx + 8]
    mov [rbp - MDP_FILE], rax
    mov rax, V_INT(4)
    mov [rbp - MDP_VER], rax
    mov qword [rbp - MDP_VI64], 4
    cmp rsi, 3
    jb .mdp_audit
    mov rdi, [rbx + 16]
    call obj_as_index
    ERR_M1 .mdp_propagate
    mov [rbp - MDP_VI64], rax
    mov rdi, rax
    call val_from_i64
    mov [rbp - MDP_VER], rax
.mdp_audit:
    CSTRING rdi, "marshal.dumps"
    mov rsi, [rbx]
    mov rdx, [rbp - MDP_VER]
    call audit_emit_cstr2       ; err: preserved across ver decref below
    push rax
    sub rsp, 8
    mov rdi, [rbp - MDP_VER]
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_M1 .mdp_propagate

    call mw_begin
    mov rax, [rbp - MDP_VI64]
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_mw_version], rax
    mov rdi, [rbx]
    call mw_object
    call mw_end
    test rax, rax
    jz .mdp_failed
    mov [rbp - MDP_BYTES], rax
    mov [rbp - MDP_ARGS], rax

    ; obj_getattr_opt takes the name as a str and runs the descriptor
    ; protocol, which is what turns file.write into a BOUND method --
    ; obj_getattr_str_opt beside it answers only str attributes and would
    ; call this absent.
    CSTRING rdi, "write"
    call str_intern_cstr
    test rax, rax
    jz .mdp_release
    mov [rbp - MDP_NAME], rax
    mov rdi, [rbp - MDP_FILE]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    push rax
    mov rdi, [rbp - MDP_NAME]
    call obj_decref                     ; ours; the intern table keeps one
    pop rax
    pop rcx
    test rax, rax
    jz .mdp_no_write
    mov [rbp - MDP_FILE], rax           ; the bound method, ours
    mov rdi, rax
    lea rsi, [rbp - MDP_ARGS]
    mov edx, 1
    call obj_call_n             ; err: .mdp_propagate, below
    push rax
    push rax
    mov rdi, [rbp - MDP_FILE]
    DECREF_V rdi, rcx                   ; a Value: `write = 5` is an immediate
    mov rdi, [rbp - MDP_BYTES]
    call obj_decref
    pop rax
    pop rcx
    test rax, rax
    jz .mdp_propagate
    ; .write answers the byte count, an int immediate as often as not, so
    ; this has to go through the Value-aware decref rather than a raw one.
    mov rdi, rax
    DECREF_V rdi, rsi
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret

.mdp_no_write:
    ; CPython's dump() reaches .write with a plain getattr, so a file without
    ; one fails as an ordinary AttributeError naming the type -- not as a
    ; TypeError of marshal's own.
    mov rdi, [rbp - MDP_BYTES]
    call obj_decref
    mov rdi, [rbp - MDP_FILE]
    mov rsi, [rbp - MDP_NAME]
    xor edx, edx
    call set_no_attribute
    jmp .mdp_propagate
.mdp_release:
    mov rdi, [rbp - MDP_BYTES]
    call obj_decref
.mdp_propagate:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.mdp_failed:
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_error], 2
    je .mdp_unmarsh
    mov r11, [gs:ThreadState.ts_marshal]
    cmp qword [r11 + MarshalState.ts_mw_error], 3
    je .mdp_too_deep
    jmp .mdp_propagate
.mdp_unmarsh:
    FAIL exc_ValueError_type, "unmarshallable object", .mdp_propagate
.mdp_too_deep:
    FAIL exc_ValueError_type, "too deeply nested", .mdp_propagate
.mdp_args:
    FAIL exc_TypeError_type, "dump() takes 2 or 3 arguments", .mdp_propagate
END_FUNC marshal_dump_fn

;; ============================================================================
;; marshal_load_fn(rdi = the argument array, rsi = how many)
;;   -> rax = the object the stream named, as a Value
;;
;; marshal.load(file).  Reads incrementally through file.readinto (preferred,
;; matching CPython's r_string) or file.read(n), leaving the stream positioned
;; immediately after the loaded object so consecutive objects and interleaved
;; data work.
;; ============================================================================
extern marshal_load_stream
MDL_ARG0  equ 8
MDL_READ  equ 16
MDL_RI    equ 24
MDL_FILE  equ 32
MDL_NAME  equ 40
MDL_RES   equ 48
MDL_FRAME equ 64            ; + 0 pushes = 64, 16-aligned
global marshal_load_fn
DEF_FUNC marshal_load_fn, MDL_FRAME
    mov qword [rbp - MDL_READ], 0
    mov qword [rbp - MDL_RI], 0
    cmp rsi, 1
    jne .mdl_args
    mov rdi, [rdi]

    mov [rbp - MDL_FILE], rdi
    extern audit_emit_cstr0
    CSTRING rdi, "marshal.load"
    call audit_emit_cstr0
    ERR_M1 .mdl_fail

    ; Resolve file.read (required).
    CSTRING rdi, "read"
    call str_intern_cstr
    test rax, rax
    jz .mdl_fail
    mov [rbp - MDL_NAME], rax
    mov rdi, [rbp - MDL_FILE]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    push rax
    mov rdi, [rbp - MDL_NAME]
    call obj_decref
    pop rax
    pop rcx
    test rax, rax
    jz .mdl_no_read
    mov [rbp - MDL_READ], rax

    ; Validate file.read(0) returns a bytes-like object (matching CPython).
    xor edi, edi
    extern val_from_i64
    call val_from_i64
    mov [rbp - MDL_ARG0], rax
    mov rdi, [rbp - MDL_READ]
    lea rsi, [rbp - MDL_ARG0]
    mov edx, 1
    call obj_call_n             ; err: 0 checked below after releasing arg0
    mov [rbp - MDL_RES], rax
    mov rdi, [rbp - MDL_ARG0]
    DECREF_V rdi, rcx
    mov rdi, [rbp - MDL_RES]
    test rdi, rdi
    jz .mdl_cleanup_fail
    call bytes_like_ptr_len
    push rcx
    sub rsp, 8
    mov rdi, [rbp - MDL_RES]
    DECREF_V rdi, rax
    add rsp, 8
    pop rcx
    test ecx, ecx
    jz .mdl_bad_read_type

    ; Resolve optional file.readinto.
    CSTRING rdi, "readinto"
    call str_intern_cstr
    test rax, rax
    jz .mdl_cleanup_fail
    mov [rbp - MDL_NAME], rax
    mov rdi, [rbp - MDL_FILE]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked below for pending exception
    push rax
    push rax
    mov rdi, [rbp - MDL_NAME]
    call obj_decref
    pop rax
    pop rcx
    mov [rbp - MDL_RI], rax
    test rax, rax
    jnz .mdl_stream
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mdl_cleanup_fail

.mdl_stream:
    mov rdi, [rbp - MDL_READ]
    mov rsi, [rbp - MDL_RI]
    call marshal_load_stream    ; err: 0 propagates after releasing methods
    mov [rbp - MDL_RES], rax
    mov rdi, [rbp - MDL_READ]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - MDL_RI]
    XDECREF_V rdi, rcx
    mov rax, [rbp - MDL_RES]
    leave
    ret

.mdl_bad_read_type:
    SET_EXC exc_TypeError_type, "file.read() returned non-bytes"
    jmp .mdl_cleanup_fail
.mdl_no_read:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .mdl_fail
    mov rdi, [rbp - MDL_FILE]
    mov rsi, [rbp - MDL_NAME]
    xor edx, edx
    call set_no_attribute
    jmp .mdl_fail
.mdl_cleanup_fail:
    mov rdi, [rbp - MDL_READ]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - MDL_RI]
    XDECREF_V rdi, rcx
.mdl_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.mdl_args:
    CSTRING rdi, "marshal.load() takes exactly one argument ("
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
    jmp .mdl_fail
END_FUNC marshal_load_fn

;; ============================================================================
;; pyc_cache_path(rdi = a source path as a C string)
;;   -> rax = the cache path, in a static buffer, or 0 when there is none
;;
;; "<dir>/foo.py" becomes "<dir>/__pycache__/foo.apython-312.pyc".  Anything
;; not ending in ".py" has no cache path: a sourceless .pyc IS its own cache
;; file, and the finder hands over other things besides.
;;
;; The answer lives in one static buffer, so a caller that needs to keep it
;; must copy.  pycw_dirlen is left holding the offset of the '/' after
;; "__pycache__", which is where the directory name ends for the mkdir.
;; ============================================================================
PCP_SRC   equ 8
PCP_LEN   equ 16
PCP_STEM  equ 24
PCP_TMP   equ 32            ; a temporary held across a call
PCP_FRAME equ 40            ; + 1 push = 48, 16-aligned
global pyc_cache_path
DEF_FUNC pyc_cache_path, PCP_FRAME
    push rbx
    ENSURE_MARSHAL
    mov [rbp - PCP_SRC], rdi
    test rdi, rdi
    jz .pcp_no
    call ap_strlen
    mov [rbp - PCP_LEN], rax
    cmp rax, 4
    jb .pcp_no
    cmp rax, PYCW_PATHMAX
    ja .pcp_no
    mov rdi, [rbp - PCP_SRC]
    mov ecx, dword [rdi + rax - 3]
    and ecx, 0x00ffffff
    cmp ecx, 0x0079702e                 ; ".py", little-endian
    jne .pcp_no

    ; Split at the last '/': everything before it is the directory, and what
    ; follows is the stem the cache file is named for.
    mov rcx, [rbp - PCP_LEN]
    mov qword [rbp - PCP_STEM], 0
.pcp_scan:
    test rcx, rcx
    jz .pcp_scanned
    dec rcx
    mov rdi, [rbp - PCP_SRC]
    cmp byte [rdi + rcx], '/'
    jne .pcp_scan
    inc rcx
    mov [rbp - PCP_STEM], rcx
.pcp_scanned:

    extern ts_get_path_scratch
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYCW]
    mov rsi, [rbp - PCP_SRC]
    mov rdx, [rbp - PCP_STEM]
    call ap_memcpy
    mov rbx, [rbp - PCP_STEM]
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYCW]
    add rdi, rbx
    lea rsi, [rel pycw_dirname]
    mov edx, pycw_dirname_len
    call ap_memcpy
    add rbx, pycw_dirname_len
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_pycw_dirlen], rbx

    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYCW]
    mov byte [rdi + rbx], '/'
    inc rbx
    mov rdx, [rbp - PCP_LEN]
    sub rdx, [rbp - PCP_STEM]
    sub rdx, 3                          ; the stem, without its ".py"
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYCW]
    add rdi, rbx
    mov rsi, [rbp - PCP_SRC]
    add rsi, [rbp - PCP_STEM]
    mov [rbp - PCP_TMP], rdx
    call ap_memcpy
    mov rdx, [rbp - PCP_TMP]
    add rbx, rdx
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYCW]
    add rdi, rbx
    lea rsi, [rel pycw_suffix]
    mov edx, pycw_suffix_len + 1        ; the NUL too
    call ap_memcpy
    add rbx, pycw_suffix_len
    cmp rbx, PYCW_PATHMAX
    ja .pcp_no
    mov r11, [gs:ThreadState.ts_marshal]
    mov [r11 + MarshalState.ts_pycw_len], rbx
    call ts_get_path_scratch
    lea rax, [rax + TS_PATH_PYCW]
    pop rbx
    leave
    ret
.pcp_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC pyc_cache_path

;; ============================================================================
;; pyc_write_cache(rdi = the source path as a C string, rsi = the code object)
;;   -> nothing.  Every failure is silent.
;;
;; What stops lib/ being recompiled from source on every start.  The layout is
;; CPython's: "<dir>/__pycache__/<stem>.apython-312.pyc", a sixteen-byte header
;; of magic / flags / source mtime / source size, then the marshalled code --
;; the same header pyc_read_file validates, read from the other side.
;;
;; The bytes go to a temporary beside the target and are renamed into place, so
;; a reader never sees a half-written file, and two interpreters starting at
;; once cannot interleave into one.  Nothing here reports: a read-only
;; directory is the ordinary case for a system install, and CPython is silent
;; about it too.
;; ============================================================================
extern sys_open
extern sys_write
extern sys_close
extern sys_stat
extern sys_mkdir
extern sys_unlink
extern sys_rename
extern ap_strlen
extern sys_module_obj

PYCW_MAGIC       equ 0x0a0d0dcb
PYCW_STAT_SIZE   equ 144
PYCW_ST_SIZE     equ 48
PYCW_ST_MODE     equ 24
PYCW_ST_MTIME    equ 88
PYCW_PATHMAX     equ 4000

PW_SRC    equ 8
PW_CODE   equ 16
PW_TMP    equ 24            ; a temporary held across a call
PW_CLEN   equ 48            ; the cache path's full length
PW_BYTES  equ 56            ; the marshalled code, as a bytes object
PW_FD     equ 64
PW_STAT   equ 64 + PYCW_STAT_SIZE
PW_FRAME  equ PW_STAT + 8   ; + 1 push = 224, 16-aligned
global pyc_write_cache
DEF_FUNC pyc_write_cache, PW_FRAME
    push rbx
    ENSURE_MARSHAL
    mov [rbp - PW_SRC], rdi
    mov [rbp - PW_CODE], rsi
    test rdi, rdi
    jz .pw_out
    test rsi, rsi
    jz .pw_out

    ; sys.dont_write_bytecode, read here rather than cached: a program may set
    ; it, and -B is only the initial value.
    mov rax, [rel sys_module_obj]
    test rax, rax
    jz .pw_out
    mov rdi, [rax + PyModuleObject.mod_dict]
    test rdi, rdi
    jz .pw_out
    CSTRING rsi, "dont_write_bytecode"
    mov [rbp - PW_TMP], rdi
    mov rdi, rsi
    call str_intern_cstr
    mov rdi, [rbp - PW_TMP]
    test rax, rax
    jz .pw_out
    mov rsi, rax
    push rax
    push rax
    call dict_get                   ; err: tested below, once the name is released
    pop rcx
    pop rdi
    push rax
    push rax
    call obj_decref                     ; the interned name; ours only
    pop rax
    pop rcx
    test rax, rax
    jnz .pw_flag_found
    cmp qword [gs:ThreadState.current_exception], 0
    je .pw_have_flag                    ; absent means write
    ; sys's dict could not be searched.  A cache entry is an optimisation:
    ; drop the error with it, as every other failure in here is dropped.
    xor edi, edi
    extern exc_restore
    call exc_restore
    jmp .pw_out
.pw_flag_found:
    lea rcx, [rel bool_false]
    cmp rax, rcx
    je .pw_have_flag            ; bool_false is immortal
    DECREF_V rax, rcx
    jmp .pw_out
.pw_have_flag:

    mov rdi, [rbp - PW_SRC]
    call pyc_cache_path
    test rax, rax
    jz .pw_out
    mov r11, [gs:ThreadState.ts_marshal]
    mov rax, [r11 + MarshalState.ts_pycw_len]
    mov [rbp - PW_CLEN], rax

    ; The source's mtime, size and MODE.  The first two are what the header
    ; records and what a reader compares against; the third is what the cache
    ; file is created with, because CPython gives the .pyc the source's
    ; permissions rather than the umask's default.
    mov rdi, [rbp - PW_SRC]
    lea rsi, [rbp - PW_STAT]
    call sys_stat
    test rax, rax
    js .pw_out

    ; The directory, which usually exists; EEXIST is the ordinary answer.
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYCW]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rbx, [r11 + MarshalState.ts_pycw_dirlen]
    mov byte [rdi + rbx], 0
    mov esi, 0o777
    call sys_mkdir
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYCW]
    mov r11, [gs:ThreadState.ts_marshal]
    mov rbx, [r11 + MarshalState.ts_pycw_dirlen]
    mov byte [rdi + rbx], '/'

    ; The temporary: the target plus ".<tid>", renamed into place at the end.
    ; The kernel's thread id is unique across processes as well as threads.
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYTMP]
    lea rsi, [rax + TS_PATH_PYCW]
    mov rdx, [rbp - PW_CLEN]
    call ap_memcpy
    mov eax, SYS_gettid
    syscall
    mov rbx, [rbp - PW_CLEN]
    mov r8, rax
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYTMP]
    mov rax, r8
    mov byte [rdi + rbx], '.'
    inc rbx
    mov ecx, 8
.pw_pid:
    mov rdx, rax
    shr rdx, 28
    and edx, 15
    add dl, '0'
    cmp dl, '9'
    jbe .pw_pid_digit
    add dl, 'a' - '0' - 10
.pw_pid_digit:
    mov [rdi + rbx], dl
    inc rbx
    shl rax, 4
    dec ecx
    jnz .pw_pid
    mov byte [rdi + rbx], 0

    ; The payload.  mw_begin/mw_end are the same pair marshal.dumps uses, so
    ; an unmarshallable code object simply produces nothing here.
    call mw_begin
    mov rdi, [rbp - PW_CODE]
    call mw_object
    call mw_end
    test rax, rax
    jz .pw_out
    mov [rbp - PW_BYTES], rax

    ; The mode is the source's, with the write bit forced on and the execute
    ; bits masked off -- CPython's _bootstrap_external does exactly this, so
    ; that a read-only source still yields a .pyc that can be replaced.
    mov edx, dword [rbp - PW_STAT + PYCW_ST_MODE]
    or edx, 0o200
    and edx, 0o666
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYTMP]
    mov esi, 0o1101                     ; O_WRONLY|O_CREAT|O_TRUNC
    call sys_open
    test rax, rax
    js .pw_free
    mov [rbp - PW_FD], rax

PYCW_HDR_MAGIC equ 0
PYCW_HDR_FLAGS equ 4
PYCW_HDR_MTIME equ 8
PYCW_HDR_SIZE  equ 12
PYCW_HDR_LEN   equ 16
    ; The header (on the stack: 16 bytes, keeping rsp 16-aligned).
    sub rsp, PYCW_HDR_LEN
    mov dword [rsp + PYCW_HDR_MAGIC], PYCW_MAGIC
    mov dword [rsp + PYCW_HDR_FLAGS], 0
    mov rax, [rbp - PW_STAT + PYCW_ST_MTIME]
    mov dword [rsp + PYCW_HDR_MTIME], eax
    mov rax, [rbp - PW_STAT + PYCW_ST_SIZE]
    mov dword [rsp + PYCW_HDR_SIZE], eax

    mov rdi, [rbp - PW_FD]
    mov rsi, rsp
    mov edx, PYCW_HDR_LEN
    call sys_write
    add rsp, PYCW_HDR_LEN
    cmp rax, PYCW_HDR_LEN
    jne .pw_close_fail

    mov rbx, [rbp - PW_BYTES]
    mov rdi, [rbp - PW_FD]
    lea rsi, [rbx + PyBytesObject.data]
    mov rdx, [rbx + PyBytesObject.ob_size]
    call sys_write
    cmp rax, [rbx + PyBytesObject.ob_size]
    jne .pw_close_fail

    mov rdi, [rbp - PW_FD]
    call sys_close
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYTMP]
    lea rsi, [rax + TS_PATH_PYCW]
    call sys_rename
    test rax, rax
    jns .pw_free
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYTMP]
    call sys_unlink
    jmp .pw_free

.pw_close_fail:
    mov rdi, [rbp - PW_FD]
    call sys_close
    call ts_get_path_scratch
    lea rdi, [rax + TS_PATH_PYTMP]
    call sys_unlink
.pw_free:
    mov rdi, [rbp - PW_BYTES]
    call obj_decref
.pw_out:
    pop rbx
    leave
    ret
END_FUNC pyc_write_cache

section .rodata
pycw_dirname:     db "__pycache__", 0
pycw_dirname_len  equ $ - pycw_dirname - 1
; The tag is this interpreter's, not CPython's.  import.asm READS both and
; writes only this one: bytecode from our compiler under CPython's tag would
; be picked up by a python3 running in the same tree, and the sweeps in tests/
; measure apython against exactly such a shared tree.
pycw_suffix:      db ".apython-312.pyc", 0
pycw_suffix_len   equ $ - pycw_suffix - 1

section .bss

section .text
