; modules/pickle_save.asm - the pickler: objects to opcodes
;
; The order of every check and every opcode is CPython's save() and what it
; calls, so a pickle is the same bytes.  Throughout this file rbx is the
; PyPickler, kept across every call: "rbx = the pickler" in a docblock is an
; argument.  A function that can fail answers -1 with the exception pending.
;
; A callback -- persistent_id, __reduce_ex__, write() -- may use the same
; pickler again, so nothing here keeps a pointer into the output or the memo
; across a call that can run Python.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "sync.inc"
%include "pickle.inc"

extern ap_free
extern ap_malloc
extern ap_memcpy
extern ap_realloc
extern bool_false
extern bool_true
extern builtin_callable
extern bytearray_type
extern bytes_from_data
extern bytes_latin1_to_str
extern bytes_type
extern bytes_utf8_check
extern call_iternext
extern dict_get
extern dict_new
extern dict_pop_key
extern dict_set
extern dict_type
extern ellipsis_singleton
extern ellipsis_type
extern exc_OverflowError_type
extern exc_RecursionError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern float_repr
extern float_to_f64
extern float_type
extern frozenset_type
extern func_type
extern get_iterator
extern import_module
extern int_fits_i64
extern int_method_bit_length
extern int_repr
extern int_to_bytes_native
extern int_to_i64
extern int_type
extern list_new
extern list_type
extern none_type
extern notimpl_singleton
extern notimpl_type
extern obj_as_c_long
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern obj_str
extern picklebuf_type
extern pk_call1
extern pk_call_kw
extern pk_deep_attribute
extern pk_drop_exc
extern pk_getattr
extern pk_get_item_absent_ok
extern pk_import
extern pk_is_iterator
extern pk_pair
extern pk_split_path
extern pk_call0
extern snprintf
extern PyBuffer_IsContiguous
extern set_exception
extern set_type
extern str_type
extern sys_modules_dict
extern tuple_new
extern tuple_type
extern type_is_subtype
extern type_type
extern val_from_i64

section .text

;; ############################################################################
;;                       OUTPUT
;; ############################################################################

;; ============================================================================
;; pk_grow(rbx = the pickler, rdi = n) -> nothing; n more bytes fit, in an open
;;   frame when there is framing
;; ============================================================================
DEF_FUNC_LOCAL pk_grow, 8       ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    cmp dword [rbx + PyPickler.framing], 0
    je .room
    cmp qword [rbx + PyPickler.frame_start], -1
    jne .room
    lea rdi, [r12 + PK_FRAME_HEAD]
    call pk_reserve
    mov rax, [rbx + PyPickler.out_len]
    mov [rbx + PyPickler.frame_start], rax
    lea rcx, [rax + PK_FRAME_HEAD + PK_FRAME_TARGET]
    mov [rbx + PyPickler.frame_lim], rcx
    add rax, PK_FRAME_HEAD
    mov [rbx + PyPickler.out_len], rax
    jmp .done
.room:
    mov rdi, r12
    call pk_reserve
.done:
    mov rax, [rbx + PyPickler.out_cap]
    mov [rbx + PyPickler.out_lim], rax
    pop r12
    leave
    ret
END_FUNC pk_grow

;; pk_reserve(rbx = the pickler, rdi = n) -> nothing; the buffer has n bytes free
DEF_FUNC_LOCAL pk_reserve
    add rdi, [rbx + PyPickler.out_len]
    cmp rdi, [rbx + PyPickler.out_cap]
    jbe .done
    mov rsi, rdi
    shr rsi, 1
    add rsi, rdi
    mov eax, 512
    cmp rsi, rax
    cmovb rsi, rax
    mov [rbx + PyPickler.out_cap], rsi
    add rsi, 8                  ; pk_commit reads a few past the end
    mov rdi, [rbx + PyPickler.out]
    call ap_realloc
    mov [rbx + PyPickler.out], rax
.done:
    leave
    ret
END_FUNC pk_reserve

;; PK_ROOM n -> rax = where the next n bytes go; the caller adds to out_len
;; %1 = a constant, or a register that a call preserves
%macro PK_ROOM 1
    mov rax, [rbx + PyPickler.out_len]
    add rax, %1
    cmp rax, [rbx + PyPickler.out_lim]
    jbe %%fits
    mov rdi, %1
    call pk_grow
%%fits:
    mov rax, [rbx + PyPickler.out]
    add rax, [rbx + PyPickler.out_len]
%endmacro

;; pk_op(rbx = the pickler, edi = an opcode) -> nothing
DEF_FUNC_LOCAL pk_op
    mov rax, [rbx + PyPickler.out_len]
    inc rax
    cmp rax, [rbx + PyPickler.out_lim]
    ja .slow
.store:
    mov [rbx + PyPickler.out_len], rax
    add rax, [rbx + PyPickler.out]
    mov [rax - 1], dil
    leave
    ret
.slow:
    push rdi
    push rdi
    mov edi, 1
    call pk_grow
    pop rdi
    pop rdi
    mov rax, [rbx + PyPickler.out_len]
    inc rax
    jmp .store
END_FUNC pk_op

%macro PK_OP 1                  ; %1 = OP_*
    mov edi, %1
    call pk_op
%endmacro

;; ============================================================================
;; pk_write(rbx = the pickler, rsi = bytes, rdx = how many) -> nothing
;; ============================================================================
PKW_SRC   equ 8
PKW_LEN   equ 16
PKW_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_write, PKW_FRAME
    mov rax, [rbx + PyPickler.out_len]
    add rax, rdx
    cmp rax, [rbx + PyPickler.out_lim]
    ja .slow
.copy:
    mov rdi, [rbx + PyPickler.out]
    add rdi, [rbx + PyPickler.out_len]
    add [rbx + PyPickler.out_len], rdx
    cmp rdx, 16
    ja .long
    cmp rdx, 8
    jb .short
    mov rax, [rsi]
    mov rcx, [rsi + rdx - 8]
    mov [rdi], rax
    mov [rdi + rdx - 8], rcx
    leave
    ret
.short:
    test edx, edx
    jz .done
.byte:
    mov al, [rsi + rdx - 1]
    mov [rdi + rdx - 1], al
    dec edx
    jnz .byte
.done:
    leave
    ret
.long:
    leave
    jmp ap_memcpy
.slow:
    mov [rbp - PKW_SRC], rsi
    mov [rbp - PKW_LEN], rdx
    mov rdi, rdx
    call pk_grow
    mov rsi, [rbp - PKW_SRC]
    mov rdx, [rbp - PKW_LEN]
    jmp .copy
END_FUNC pk_write

;; pk_write_str(rbx = the pickler, rdi = a str, kept) -> nothing
DEF_FUNC_LOCAL pk_write_str
    lea rsi, [rdi + PyStrObject.data]
    mov rdx, [rdi + PyStrObject.ob_size]
    leave
    jmp pk_write
END_FUNC pk_write_str

;; ============================================================================
;; pk_commit(rbx = the pickler) -> nothing; the open frame is closed
;;
;; A frame of under PK_FRAME_MIN bytes is not worth its header, which goes.
;; ============================================================================
DEF_FUNC_LOCAL pk_commit
    cmp dword [rbx + PyPickler.framing], 0
    je .done
    mov rax, [rbx + PyPickler.frame_start]
    cmp rax, -1
    je .done
    mov rdx, [rbx + PyPickler.out_len]
    sub rdx, rax
    sub rdx, PK_FRAME_HEAD
    mov rdi, [rbx + PyPickler.out]
    add rdi, rax
    cmp rdx, PK_FRAME_MIN
    jb .drop_header
    mov byte [rdi], OP_FRAME
    mov [rdi + 1], rdx
    jmp .closed
.drop_header:
    mov eax, [rdi + PK_FRAME_HEAD]  ; under four bytes; the rest is not counted
    mov [rdi], eax
    sub qword [rbx + PyPickler.out_len], PK_FRAME_HEAD
.closed:
    mov qword [rbx + PyPickler.frame_start], -1
    mov qword [rbx + PyPickler.frame_lim], -1
    mov qword [rbx + PyPickler.out_lim], 0
.done:
    leave
    ret
END_FUNC pk_commit

;; ============================================================================
;; pk_take_bytes(rbx = the pickler) -> rax = the output so far, as a bytes
;; ============================================================================
DEF_FUNC pk_take_bytes
    call pk_commit
    mov rdi, [rbx + PyPickler.out]
    xor esi, esi
    xchg rsi, [rbx + PyPickler.out_len]
    call bytes_from_data
    leave
    ret
END_FUNC pk_take_bytes

;; ============================================================================
;; pk_flush(rbx = the pickler) -> rax = 0; the output so far is in the file
;; Fails: -1
;; ============================================================================
PKF_DATA  equ 8
PKF_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC pk_flush, PKF_FRAME
    call pk_take_bytes
    mov [rbp - PKF_DATA], rax
    mov rdi, [rbx + PyPickler.write]
    mov rsi, rax
    call pk_call1               ; err: seen once the data is released
    mov rdi, [rbp - PKF_DATA]
    mov [rbp - PKF_DATA], rax
    call obj_decref
    mov rdi, [rbp - PKF_DATA]
    test rdi, rdi
    jz .fail
    DECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC pk_flush

;; ============================================================================
;; pk_write_bytes(rbx = the pickler, rdi = the header's bytes, as an integer,
;;                esi = the header's length, at most 8, rdx = data, rcx = its
;;                length, r8 = a bytes-like object of the same bytes, or 0)
;;   -> rax = 0
;; Fails: -1
;;
;; Data the size of a frame goes outside one, and straight to the file, so
;; that a reader can ask the file for it in one piece.
;; ============================================================================
PWB_HEAD  equ 8
PWB_HLEN  equ 16
PWB_DATA  equ 24
PWB_LEN   equ 32
PWB_OBJ   equ 40
PWB_FRAMING equ 48
PWB_MADE  equ 56
PWB_FRAME equ 64                ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL pk_write_bytes, PWB_FRAME
    mov [rbp - PWB_HEAD], rdi
    mov [rbp - PWB_HLEN], rsi
    mov [rbp - PWB_DATA], rdx
    mov [rbp - PWB_LEN], rcx
    mov [rbp - PWB_OBJ], r8
    cmp rcx, PK_FRAME_TARGET
    jae .large
    lea rsi, [rbp - PWB_HEAD]
    mov rdx, [rbp - PWB_HLEN]
    call pk_write
    mov rsi, [rbp - PWB_DATA]
    mov rdx, [rbp - PWB_LEN]
    call pk_write
    xor eax, eax
    leave
    ret

.large:
    call pk_commit
    xor eax, eax
    xchg eax, [rbx + PyPickler.framing]
    mov [rbp - PWB_FRAMING], rax
    lea rsi, [rbp - PWB_HEAD]
    mov rdx, [rbp - PWB_HLEN]
    call pk_write
    cmp qword [rbx + PyPickler.write], 0
    jne .to_file
    mov rsi, [rbp - PWB_DATA]
    mov rdx, [rbp - PWB_LEN]
    call pk_write
    jmp .framing

.to_file:
    call pk_flush
    ERR_M1 .fail
    mov qword [rbp - PWB_MADE], 0
    mov rsi, [rbp - PWB_OBJ]
    test rsi, rsi
    jnz .have
    mov rdi, [rbp - PWB_DATA]
    mov rsi, [rbp - PWB_LEN]
    call bytes_from_data
    mov [rbp - PWB_MADE], rax
    mov rsi, rax
.have:
    mov rdi, [rbx + PyPickler.write]
    call pk_call1               ; err: seen once the copy is released
    mov [rbp - PWB_OBJ], rax
    mov rdi, [rbp - PWB_MADE]
    test rdi, rdi
    jz .written
    call obj_decref
.written:
    mov rdi, [rbp - PWB_OBJ]
    test rdi, rdi
    jz .fail
    DECREF_V rdi, rcx
.framing:
    mov rax, [rbp - PWB_FRAMING]
    mov [rbx + PyPickler.framing], eax
    mov qword [rbx + PyPickler.out_lim], 0
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC pk_write_bytes

;; ############################################################################
;;                       THE MEMO
;; ############################################################################

PK_HASH_MUL equ 0x9E3779B97F4A7C15

;; PK_MEMO_SLOT obj, entry, scratch -- entry = where obj is, or the empty entry
;; where it would go.  The table always has an empty one.
%macro PK_MEMO_SLOT 3
    mov %3, PK_HASH_MUL
    imul %3, %1
    mov rcx, [rbx + PyPickler.memo_shift]
    shr %3, cl
    shl %3, 4
    mov %2, [rbx + PyPickler.memo]
    add %2, %3
%%probe:
    cmp [%2 + PkMemo.key], %1
    je %%found
    cmp qword [%2 + PkMemo.key], 0
    je %%found
    add %2, PkMemo_size
    ; Past the last entry is the first.
    mov %3, %2
    sub %3, [rbx + PyPickler.memo]
    shr %3, 4
    shr %3, 1
    ; memo_max is half the table
    cmp %3, [rbx + PyPickler.memo_max]
    jb %%probe
    mov %2, [rbx + PyPickler.memo]
    jmp %%probe
%%found:
%endmacro

;; pk_memo_find(rbx = the pickler, rdi = an object) -> rax = its number, or -1
;; ABI: leaf
DEF_FUNC_BARE_LOCAL pk_memo_find
    cmp qword [rbx + PyPickler.memo_used], 0
    je .absent
    PK_MEMO_SLOT rdi, rdx, rax
    cmp qword [rdx + PkMemo.key], 0
    je .absent
    mov rax, [rdx + PkMemo.idx]
    ret
.absent:
    mov rax, -1
    ret
END_FUNC pk_memo_find

;; ============================================================================
;; pk_memo_set(rbx = the pickler, rdi = an object, rsi = its number) -> nothing
;; ============================================================================
PMS_OBJ   equ 8
PMS_IDX   equ 16
PMS_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC pk_memo_set, PMS_FRAME
    mov rax, [rbx + PyPickler.memo_used]
    cmp rax, [rbx + PyPickler.memo_max]
    jae .grow
.find:
    PK_MEMO_SLOT rdi, rdx, rax
    mov [rdx + PkMemo.idx], rsi
    cmp qword [rdx + PkMemo.key], 0
    jne .done
    INCREF_V rdi, rax
    mov [rdx + PkMemo.key], rdi
    inc qword [rbx + PyPickler.memo_used]
.done:
    leave
    ret
.grow:
    mov [rbp - PMS_OBJ], rdi
    mov [rbp - PMS_IDX], rsi
    call pk_memo_grow
    mov rdi, [rbp - PMS_OBJ]
    mov rsi, [rbp - PMS_IDX]
    jmp .find
END_FUNC pk_memo_set

;; pk_memo_grow(rbx = the pickler) -> nothing; the table is four times the size
PMG_LEFT  equ 8
PMG_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_memo_grow, PMG_FRAME
    push r12
    push r13
    mov r12, [rbx + PyPickler.memo]
    mov r13, r12
    mov ecx, 60                 ; sixteen entries to begin with
    test r12, r12
    jz .sized
    mov rcx, [rbx + PyPickler.memo_shift]
    sub ecx, 2
.sized:
    mov [rbx + PyPickler.memo_shift], rcx
    mov eax, 1
    mov edx, 63
    sub edx, ecx
    mov ecx, edx
    shl rax, cl                 ; half the table
    mov [rbx + PyPickler.memo_max], rax
    shl rax, 5
    mov [rbp - PMG_LEFT], rax
    mov rdi, rax
    call ap_malloc
    mov [rbx + PyPickler.memo], rax
    mov rdi, rax
    mov rcx, [rbp - PMG_LEFT]
    shr rcx, 3
    xor eax, eax
    rep stosq

    mov r8, [rbx + PyPickler.memo_used]
    test r8, r8
    jz .moved
.move:
    mov rdi, [r12 + PkMemo.key]
    test rdi, rdi
    jz .next
    PK_MEMO_SLOT rdi, rdx, rax
    mov [rdx + PkMemo.key], rdi
    mov rax, [r12 + PkMemo.idx]
    mov [rdx + PkMemo.idx], rax
    dec r8
    jz .moved
.next:
    add r12, PkMemo_size
    jmp .move
.moved:
    mov rdi, r13
    test rdi, rdi
    jz .done
    call ap_free
.done:
    pop r13
    pop r12
    leave
    ret
END_FUNC pk_memo_grow

;; ============================================================================
;; pk_memo_clear(rbx = the pickler) -> nothing; the memo is empty
;;
;; The table is taken out first: releasing what it holds can run Python.
;; ============================================================================
PMC_TABLE equ 8
PMC_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC pk_memo_clear, PMC_FRAME
    push r12
    push r13
    xor r12d, r12d
    xchg r12, [rbx + PyPickler.memo]
    xor r13d, r13d
    xchg r13, [rbx + PyPickler.memo_used]
    mov qword [rbx + PyPickler.memo_max], 0
    mov [rbp - PMC_TABLE], r12
    test r12, r12
    jz .done
    test r13, r13
    jz .free
.loop:
    mov rdi, [r12 + PkMemo.key]
    add r12, PkMemo_size
    test rdi, rdi
    jz .loop
    DECREF_V rdi, rcx
    dec r13
    jnz .loop
.free:
    mov rdi, [rbp - PMC_TABLE]
    call ap_free
.done:
    pop r13
    pop r12
    leave
    ret
END_FUNC pk_memo_clear

;; pk_text_op(rbx = the pickler, edi = an opcode, rsi = a number) -> nothing
;; The opcode, the number in decimal and a newline.
PTO_STR   equ 8
PTO_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_text_op, PTO_FRAME
    mov [rbp - PTO_STR], rsi
    call pk_op
    mov rdi, [rbp - PTO_STR]
    call val_from_i64
    mov rdi, rax
    call int_repr               ; err: an immediate int always has one
    mov [rbp - PTO_STR], rax
    mov rdi, rax
    call pk_write_str
    PK_OP 10
    mov rdi, [rbp - PTO_STR]
    call obj_decref
    leave
    ret
END_FUNC pk_text_op

;; pk_memo_op(rbx = the pickler, rdi = a number, esi = the text opcode,
;;            edx = the one-byte one, ecx = the four-byte one) -> nothing
DEF_FUNC_LOCAL pk_memo_op, 8    ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    cmp dword [rbx + PyPickler.bin], 0
    je .text
    cmp r12, 256
    jae .wide
    mov edi, edx
    call pk_op
    mov edi, r12d
    call pk_op
    jmp .done
.wide:
    mov edi, ecx
    call pk_op
    PK_ROOM 4
    mov [rax], r12d
    add qword [rbx + PyPickler.out_len], 4
.done:
    pop r12
    leave
    ret
.text:
    mov edi, esi
    mov rsi, r12
    call pk_text_op
    jmp .done
END_FUNC pk_memo_op

;; pk_memo_get(rbx = the pickler, rdi = the number of an object) -> nothing
;; The opcode that fetches it.
DEF_FUNC_LOCAL pk_memo_get
    mov esi, OP_GET
    mov edx, OP_BINGET
    mov ecx, OP_LONG_BINGET
    leave
    jmp pk_memo_op
END_FUNC pk_memo_get

;; ============================================================================
;; pk_memoize(rbx = the pickler, rdi = an object) -> nothing
;;
;; CPython's memo_put: the object takes the next number, and the opcode that
;; stores it under that number is written.
;; ============================================================================
DEF_FUNC_LOCAL pk_memoize, 8    ; + 1 push = 16, 16-aligned
    push r12
    cmp dword [rbx + PyPickler.fast], 0
    jne .done
    mov r12, [rbx + PyPickler.memo_used]
    mov rsi, r12
    call pk_memo_set
    cmp dword [rbx + PyPickler.proto], 4
    jl .numbered
    PK_OP OP_MEMOIZE
.done:
    pop r12
    leave
    ret
.numbered:
    mov rdi, r12
    mov esi, OP_PUT
    mov edx, OP_BINPUT
    mov ecx, OP_LONG_BINPUT
    call pk_memo_op
    jmp .done
END_FUNC pk_memoize

;; ############################################################################
;;                       FAST MODE
;; ############################################################################

;; ============================================================================
;; pk_fast_enter(rbx = the pickler, rdi = a container) -> rax = 0
;; Fails: -1
;;
;; With no memo, a container that holds itself would never end.  From
;; PK_FAST_LIMIT deep on, the containers being saved are remembered.
;; ============================================================================
PFE_KEY   equ 8
PFE_ADDR  equ 32                ; "0x", 16 digits and a NUL
PFE_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL pk_fast_enter, PFE_FRAME
    push r12
    cmp dword [rbx + PyPickler.fast], 0
    je .ok
    inc qword [rbx + PyPickler.fast_nesting]
    cmp qword [rbx + PyPickler.fast_nesting], PK_FAST_LIMIT
    jl .ok
    mov r12, rdi
    cmp qword [rbx + PyPickler.fast_memo], 0
    jne .have
    call dict_new
    mov [rbx + PyPickler.fast_memo], rax
.have:
    mov rdi, r12
    call val_from_i64
    mov [rbp - PFE_KEY], rax
    mov rdi, [rbx + PyPickler.fast_memo]
    mov rsi, rax
    call dict_get               ; err: an int key
    test rax, rax
    jnz .cycle
    mov rdi, [rbx + PyPickler.fast_memo]
    mov rsi, [rbp - PFE_KEY]
    LOAD_NONE rdx
    call dict_set               ; err: an int key
    mov rdi, [rbp - PFE_KEY]
    DECREF_V rdi, rcx
.ok:
    xor eax, eax
    pop r12
    leave
    ret
.cycle:
    DECREF_V rax, rcx
    mov rdi, [rbp - PFE_KEY]
    DECREF_V rdi, rcx
    lea rdi, [rbp - PFE_ADDR]
    mov esi, 24
    CSTRING rdx, "%p"
    mov rcx, r12
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "fast mode: can't pickle cyclic objects including object type %T at %s"
    mov rdx, r12
    lea rcx, [rbp - PFE_ADDR]
    call exc_format
    mov qword [rbx + PyPickler.fast_nesting], -1
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_fast_enter

;; pk_fast_leave(rbx = the pickler, rdi = a container, rsi = the answer so far)
;;   -> rax = rsi; what pk_fast_enter noted is forgotten
PFL_RET   equ 8
PFL_KEY   equ 16
PFL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_fast_leave, PFL_FRAME
    mov rax, rsi
    cmp dword [rbx + PyPickler.fast], 0
    je .done
    mov rcx, [rbx + PyPickler.fast_nesting]
    dec qword [rbx + PyPickler.fast_nesting]
    cmp rcx, PK_FAST_LIMIT
    jl .done
    mov [rbp - PFL_RET], rsi
    cmp qword [rbx + PyPickler.fast_memo], 0
    je .keep
    call val_from_i64
    mov [rbp - PFL_KEY], rax
    mov rdi, [rbx + PyPickler.fast_memo]
    mov rsi, rax
    call dict_pop_key           ; err: an int key, so only absent
    XDECREF_V rax, rcx
    mov rdi, [rbp - PFL_KEY]
    DECREF_V rdi, rcx
.keep:
    mov rax, [rbp - PFL_RET]
.done:
    leave
    ret
END_FUNC pk_fast_leave

;; ############################################################################
;;                       SCALARS
;; ############################################################################

;; pk_save_i32(rbx = the pickler, rdi = an int64 that fits an int32) -> rax = 0
DEF_FUNC_LOCAL pk_save_i32, 8   ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    cmp dword [rbx + PyPickler.bin], 0
    je .text
    PK_ROOM 5
    cmp r12d, 0xffff
    ja .four                    ; unsigned: a negative number is one of these
    cmp r12d, 0xff
    ja .two
    mov byte [rax], OP_BININT1
    mov [rax + 1], r12b
    add qword [rbx + PyPickler.out_len], 2
    jmp .done
.two:
    mov byte [rax], OP_BININT2
    mov [rax + 1], r12w
    add qword [rbx + PyPickler.out_len], 3
    jmp .done
.four:
    mov byte [rax], OP_BININT
    mov [rax + 1], r12d
    add qword [rbx + PyPickler.out_len], 5
.done:
    xor eax, eax
    pop r12
    leave
    ret
.text:
    mov edi, OP_INT
    mov rsi, r12
    call pk_text_op
    jmp .done
END_FUNC pk_save_i32

;; ============================================================================
;; pk_save_int(rbx = the pickler, rdi = an int Value) -> rax = 0
;; Fails: -1
;; ============================================================================
PSI_VAL   equ 8
PSI_NEG   equ 16
PSI_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_save_int, PSI_FRAME
    push r12
    push r13
    mov [rbp - PSI_VAL], rdi
    call int_fits_i64
    test eax, eax
    jz .wide
    mov rdi, [rbp - PSI_VAL]
    call int_to_i64
    movsxd rcx, eax
    cmp rcx, rax
    jne .wide
    mov rdi, rax
    call pk_save_i32
    jmp .done

.wide:
    cmp dword [rbx + PyPickler.proto], 2
    jl .text
    lea rdi, [rbp - PSI_VAL]
    mov esi, 1
    call int_method_bit_length  ; err: an int
    mov rdi, rax
    call int_to_i64
    shr rax, 3
    lea r13, [rax + 1]          ; how many bytes, with room for the sign
    cmp r13, 0x7fffffff
    ja .too_large
    mov rdi, [rbp - PSI_VAL]
    mov rsi, r13
    mov rdx, -1
    mov ecx, 1
    call int_to_bytes_native
    ERR_NULL .fail
    mov r12, rax
    ; A negative number may not need the last byte.
    cmp r13, 1
    je .sized
    cmp byte [r12 + PyBytesObject.data + r13 - 1], 0xff
    jne .sized
    test byte [r12 + PyBytesObject.data + r13 - 2], 0x80
    jz .sized
    dec r13
.sized:
    PK_ROOM 5
    cmp r13, 256
    jae .long4
    mov byte [rax], OP_LONG1
    mov [rax + 1], r13b
    add qword [rbx + PyPickler.out_len], 2
    jmp .digits
.long4:
    mov byte [rax], OP_LONG4
    mov [rax + 1], r13d
    add qword [rbx + PyPickler.out_len], 5
.digits:
    lea rsi, [r12 + PyBytesObject.data]
    mov rdx, r13
    call pk_write
    jmp .release

.text:
    mov rdi, [rbp - PSI_VAL]
    call int_repr
    ERR_NULL .fail
    mov r12, rax
    PK_OP OP_LONG
    mov rdi, r12
    call pk_write_str
    PK_OP 'L'
    PK_OP 10
.release:
    mov rdi, r12
    call obj_decref
.done:
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
.too_large:
    SET_EXC exc_OverflowError_type, "int too large to pickle"
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC pk_save_int

;; ============================================================================
;; pk_save_float(rbx = the pickler, rdi = a float Value) -> rax = 0
;; ============================================================================
DEF_FUNC_LOCAL pk_save_float, 8 ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    cmp dword [rbx + PyPickler.bin], 0
    je .text
    call float_to_f64
    movq r12, xmm0
    bswap r12
    PK_ROOM 9
    mov byte [rax], OP_BINFLOAT
    mov [rax + 1], r12
    add qword [rbx + PyPickler.out_len], 9
.done:
    xor eax, eax
    pop r12
    leave
    ret
.text:
    PK_OP OP_FLOAT
    mov rdi, r12
    call float_repr
    mov r12, rax
    mov rdi, rax
    call pk_write_str
    PK_OP 10
    mov rdi, r12
    call obj_decref
    jmp .done
END_FUNC pk_save_float

;; ============================================================================
;; pk_size_head(rdi = a length, esi = the opcode with a one-byte length or 0,
;;              edx = the one with four, ecx = the one with eight)
;;   -> rax = the header as an integer, edx = how many bytes it is
;; ABI: leaf
;; The eight-byte form does not fit and is answered as edx = 0.
;; ============================================================================
DEF_FUNC_BARE_LOCAL pk_size_head
    test esi, esi
    jz .four
    cmp rdi, 256
    jae .four
    mov eax, edi
    shl eax, 8
    or eax, esi
    mov edx, 2
    ret
.four:
    mov rax, rdi
    shr rax, 32
    jnz .eight
    mov rax, rdi
    shl rax, 8
    mov edx, edx
    or rax, rdx
    mov edx, 5
    ret
.eight:
    xor edx, edx
    ret
END_FUNC pk_size_head

;; ============================================================================
;; pk_save_bytes_data(rbx = the pickler, rdi = the object, rsi = its data,
;;                    rdx = how much) -> rax = 0
;; Fails: -1
;; ============================================================================
PSB_OBJ   equ 8
PSB_DATA  equ 16
PSB_LEN   equ 24
PSB_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_save_bytes_data, PSB_FRAME
    mov [rbp - PSB_OBJ], rdi
    mov [rbp - PSB_DATA], rsi
    mov [rbp - PSB_LEN], rdx
    mov rdi, rdx
    mov esi, OP_SHORT_BINBYTES
    mov edx, OP_BINBYTES
    call pk_size_head
    test edx, edx
    jz .eight
.write:
    mov rdi, rax
    mov esi, edx
    mov rdx, [rbp - PSB_DATA]
    mov rcx, [rbp - PSB_LEN]
    mov r8, [rbp - PSB_OBJ]
    call pk_write_bytes
    ERR_M1 .fail
    mov rdi, [rbp - PSB_OBJ]
    call pk_memoize
    xor eax, eax
    leave
    ret
.eight:
    cmp dword [rbx + PyPickler.proto], 4
    jl .too_large
    call pk_commit
    mov rdi, OP_BINBYTES8
    mov rsi, [rbp - PSB_LEN]
    call pk_head8
    xor eax, eax
    xor edx, edx
    jmp .write
.too_large:
    SET_EXC exc_OverflowError_type, \
            "serializing a bytes object larger than 4 GiB requires pickle protocol 4 or higher"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC pk_save_bytes_data

;; pk_head8(rbx = the pickler, edi = an opcode, rsi = a length) -> nothing
;; The opcode and its eight-byte length, outside a frame when what follows
;; will be: pk_write_bytes then has no header to write.
PH8_LEN   equ 8
PH8_FRAMING equ 16
PH8_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_head8, PH8_FRAME
    mov [rbp - PH8_LEN], rsi
    mov eax, [rbx + PyPickler.framing]
    mov [rbp - PH8_FRAMING], rax
    cmp rsi, PK_FRAME_TARGET
    jb .write
    mov dword [rbx + PyPickler.framing], 0
.write:
    call pk_op
    PK_ROOM 8
    mov rcx, [rbp - PH8_LEN]
    mov [rax], rcx
    add qword [rbx + PyPickler.out_len], 8
    mov rax, [rbp - PH8_FRAMING]
    cmp eax, [rbx + PyPickler.framing]
    je .done
    mov [rbx + PyPickler.framing], eax
    mov qword [rbx + PyPickler.out_lim], 0
.done:
    leave
    ret
END_FUNC pk_head8

;; ============================================================================
;; pk_save_as_call(rbx = the pickler, rdi = the object being saved, rsi = a
;;                 callable, rdx = the only argument, owned, or 0 for none,
;;                 rcx = a second one, borrowed, or 0) -> rax = 0
;; Fails: -1
;;
;; For an object whose own opcodes the protocol does not have: it is saved as
;; the call that makes it.
;; ============================================================================
PSC_OBJ   equ 8
PSC_FN    equ 16
PSC_ARG   equ 24
PSC_ARG2  equ 32
PSC_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL pk_save_as_call, PSC_FRAME
    push r12
    mov [rbp - PSC_OBJ], rdi
    mov [rbp - PSC_FN], rsi
    mov [rbp - PSC_ARG], rdx
    mov [rbp - PSC_ARG2], rcx
    xor edi, edi
    test rdx, rdx
    setnz dil
    cmp rcx, 1
    sbb edi, -1
    call tuple_new
    mov r12, rax
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - PSC_ARG]
    test rcx, rcx
    jz .args
    mov [rdx], rcx
    mov rcx, [rbp - PSC_ARG2]
    test rcx, rcx
    jz .args
    INCREF_V rcx, rax
    mov [rdx + 8], rcx
.args:
    mov rdi, [rbp - PSC_FN]
    mov rsi, r12
    call pk_pair                ; (callable, args)
    xchg r12, rax
    mov rdi, rax
    call obj_decref
    mov rdi, [rbp - PSC_OBJ]
    mov rsi, r12
    call pk_save_reduce         ; err: returned once the pair is released
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rax, r12
    pop r12
    leave
    ret
END_FUNC pk_save_as_call

;; pk_save_bytes(rbx = the pickler, rdi = a bytes) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL pk_save_bytes, 8 ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    cmp dword [rbx + PyPickler.proto], 3
    jl .old
    lea rsi, [r12 + PyBytesObject.data]
    mov rdx, [r12 + PyBytesObject.ob_size]
    call pk_save_bytes_data     ; err: passed on
    pop r12
    leave
    ret
.old:
    ; Protocols of Python 2 have no bytes.  codecs.encode(text, 'latin1') makes
    ; a str there and a bytes here.
    xor edx, edx
    xor ecx, ecx
    lea rsi, [rel bytes_type]
    cmp qword [r12 + PyBytesObject.ob_size], 0
    je .call
    lea rdi, [r12 + PyBytesObject.data]
    mov rsi, [r12 + PyBytesObject.ob_size]
    call bytes_latin1_to_str
    mov rdx, rax
    mov rsi, [rel PKS(encode)]
    mov rcx, [rel PKN(latin1)]
.call:
    mov rdi, r12
    call pk_save_as_call        ; err: passed on
    pop r12
    leave
    ret
END_FUNC pk_save_bytes

;; pk_save_bytearray_data(rbx = the pickler, rdi = the object, rsi = its data,
;;                        rdx = how much) -> rax = 0
;; Fails: -1
PSD_OBJ   equ 8
PSD_DATA  equ 16
PSD_LEN   equ 24
PSD_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_save_bytearray_data, PSD_FRAME
    mov [rbp - PSD_OBJ], rdi
    mov [rbp - PSD_DATA], rsi
    mov [rbp - PSD_LEN], rdx
    cmp rdx, PK_FRAME_TARGET
    jb .head
    call pk_commit
.head:
    mov edi, OP_BYTEARRAY8
    mov rsi, [rbp - PSD_LEN]
    call pk_head8
    xor edi, edi
    xor esi, esi
    mov rdx, [rbp - PSD_DATA]
    mov rcx, [rbp - PSD_LEN]
    mov r8, [rbp - PSD_OBJ]
    call pk_write_bytes
    ERR_M1 .fail
    mov rdi, [rbp - PSD_OBJ]
    call pk_memoize
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC pk_save_bytearray_data

;; ============================================================================
;; pk_save_bytearray(rbx = the pickler, rdi = a bytearray) -> rax = 0
;; Fails: -1
;;
;; Its bytes are copied first: write() could resize it, and so could another
;; thread.
;; ============================================================================
PBA_COPY  equ 8
PBA_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL pk_save_bytearray, PBA_FRAME
    push r12
    mov r12, rdi
    OBJ_LOCK r12
    mov rdi, [r12 + PyByteArrayObject.ob_bytes]
    mov rsi, [r12 + PyByteArrayObject.ob_size]
    call bytes_from_data
    OBJ_UNLOCK r12
    mov [rbp - PBA_COPY], rax
    cmp dword [rbx + PyPickler.proto], 5
    jl .old
    mov rdi, r12
    lea rsi, [rax + PyBytesObject.data]
    mov rdx, [rax + PyBytesObject.ob_size]
    call pk_save_bytearray_data ; err: returned once the copy is released
    mov r12, rax
    mov rdi, [rbp - PBA_COPY]
    call obj_decref
    mov rax, r12
    pop r12
    leave
    ret
.old:
    mov rdx, rax
    xor ecx, ecx
    cmp qword [rax + PyBytesObject.ob_size], 0
    jne .call
    mov rdi, rax
    call obj_decref
    xor edx, edx
    xor ecx, ecx
.call:
    mov rdi, r12
    lea rsi, [rel bytearray_type]
    call pk_save_as_call        ; err: passed on
    pop r12
    leave
    ret
END_FUNC pk_save_bytearray

;; pk_save_picklebuf(rbx = the pickler, rdi = a PickleBuffer) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL pk_save_picklebuf, 8     ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    cmp dword [rbx + PyPickler.proto], 5
    jl .old
    cmp qword [r12 + PyPickleBufferObject.pb_view + Py_buffer.obj], 0
    je .released
    cmp qword [r12 + PyPickleBufferObject.pb_view + Py_buffer.suboffsets], 0
    jne .scattered
    lea rdi, [r12 + PyPickleBufferObject.pb_view]
    mov esi, 'A'
    call PyBuffer_IsContiguous
    test eax, eax
    jz .scattered
    mov rdi, [rbx + PyPickler.buffer_callback]
    test rdi, rdi
    jz .in_band
    mov rsi, r12
    call pk_call1
    ERR_NULL .fail
    mov rdi, rax
    push rax
    push rax
    call obj_is_true            ; err: -1, seen below
    pop rdi
    pop rcx
    push rax
    push rax
    DECREF_V rdi, rcx
    pop rax
    pop rcx
    test eax, eax
    js .fail
    jnz .in_band

    PK_OP OP_NEXT_BUFFER
    cmp dword [r12 + PyPickleBufferObject.pb_view + Py_buffer.readonly], 0
    je .done
    PK_OP OP_READONLY_BUFFER
.done:
    xor eax, eax
    pop r12
    leave
    ret

.in_band:
    mov rdi, r12
    mov rsi, [r12 + PyPickleBufferObject.pb_view + Py_buffer.buf]
    mov rdx, [r12 + PyPickleBufferObject.pb_view + Py_buffer.len]
    cmp dword [r12 + PyPickleBufferObject.pb_view + Py_buffer.readonly], 0
    je .writable
    call pk_save_bytes_data     ; err: passed on
    pop r12
    leave
    ret
.writable:
    call pk_save_bytearray_data ; err: passed on
    pop r12
    leave
    ret

.old:
    mov rdi, [rel pickling_err_type]
    CSTRING rsi, "PickleBuffer can only be pickled with protocol >= 5"
    jmp .raise
.released:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "operation forbidden on released PickleBuffer object"
    jmp .raise
.scattered:
    mov rdi, [rel pickling_err_type]
    CSTRING rsi, "PickleBuffer can not be pickled when pointing to a non-contiguous buffer"
.raise:
    call set_exception
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_save_picklebuf

;; ============================================================================
;; pk_save_str(rbx = the pickler, rdi = a str) -> rax = 0
;; Fails: -1
;;
;; The bytes of a str here are UTF-8 with a lone surrogate encoded as if it
;; were not one, which is what CPython's "surrogatepass" writes.
;; ============================================================================
DEF_FUNC_LOCAL pk_save_str, 8   ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    cmp dword [rbx + PyPickler.bin], 0
    je .text
    mov rdi, [r12 + PyStrObject.ob_size]
    xor esi, esi
    mov eax, OP_SHORT_BINUNICODE
    cmp dword [rbx + PyPickler.proto], 4
    cmovge esi, eax
    mov edx, OP_BINUNICODE
    call pk_size_head
    test edx, edx
    jz .eight
.write:
    mov rdi, rax
    mov esi, edx
    lea rdx, [r12 + PyStrObject.data]
    mov rcx, [r12 + PyStrObject.ob_size]
    xor r8d, r8d
    call pk_write_bytes
    ERR_M1 .fail
.memoize:
    mov rdi, r12
    call pk_memoize
    xor eax, eax
    pop r12
    leave
    ret
.eight:
    cmp dword [rbx + PyPickler.proto], 4
    jl .too_large
    call pk_commit
    mov edi, OP_BINUNICODE8
    mov rsi, [r12 + PyStrObject.ob_size]
    call pk_head8
    xor eax, eax
    xor edx, edx
    jmp .write
.text:
    mov rdi, r12
    call pk_write_escaped
    jmp .memoize
.too_large:
    SET_EXC exc_OverflowError_type, \
            "serializing a string larger than 4 GiB requires pickle protocol 4 or higher"
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_save_str

;; ============================================================================
;; pk_write_escaped(rbx = the pickler, rdi = a str) -> nothing
;;
;; UNICODE, the text as raw-unicode-escape with a backslash, a NUL, a newline,
;; a carriage return and a ^Z escaped too, and a newline.
;; ============================================================================
DEF_FUNC_LOCAL pk_write_escaped, 8      ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    ; A byte becomes at most six: \u000a.
    mov rdi, [r12 + PyStrObject.ob_size]
    lea rdi, [rdi + rdi*2]
    lea rdi, [rdi*2 + 16]
    call pk_grow
    mov rdi, [rbx + PyPickler.out]
    add rdi, [rbx + PyPickler.out_len]
    mov byte [rdi], OP_UNICODE
    inc rdi
    lea rsi, [r12 + PyStrObject.data]
    mov rdx, rsi
    add rdx, [r12 + PyStrObject.ob_size]
    lea r8, [rel pk_hex]
.next:
    cmp rsi, rdx
    jae .ended
    movzx eax, byte [rsi]
    inc rsi
    test al, al
    js .multibyte
    cmp al, '\'
    je .four
    cmp al, 0x1a
    ja .plain
    mov ecx, (1 << 0) | (1 << 10) | (1 << 13) | (1 << 26)
    bt ecx, eax
    jc .four
.plain:
    mov [rdi], al
    inc rdi
    jmp .next

.multibyte:
    movzx ecx, byte [rsi]
    inc rsi
    and ecx, 0x3f
    cmp al, 0xe0
    jae .three
    and eax, 0x1f
    shl eax, 6
    or eax, ecx
    cmp eax, 256
    jae .four
    jmp .plain
.three:
    cmp al, 0xf0
    jae .astral
    and eax, 0x0f
    shl eax, 6
    or eax, ecx
    movzx ecx, byte [rsi]
    inc rsi
    and ecx, 0x3f
    shl eax, 6
    or eax, ecx
.four:
    mov word [rdi], '\u'
    mov r9d, 12
    add rdi, 2
    jmp .digit
.astral:
    and eax, 0x07
    shl eax, 6
    or eax, ecx
    movzx ecx, byte [rsi]
    and ecx, 0x3f
    shl eax, 6
    or eax, ecx
    movzx ecx, byte [rsi + 1]
    add rsi, 2
    and ecx, 0x3f
    shl eax, 6
    or eax, ecx
    mov word [rdi], '\U'
    mov r9d, 28
    add rdi, 2
.digit:
    mov r10d, eax
    mov ecx, r9d
    shr r10d, cl
    and r10d, 15
    mov r10b, [r8 + r10]
    mov [rdi], r10b
    inc rdi
    sub r9d, 4
    jns .digit
    jmp .next
.ended:
    mov byte [rdi], 10
    inc rdi
    sub rdi, [rbx + PyPickler.out]
    mov [rbx + PyPickler.out_len], rdi
    pop r12
    leave
    ret
END_FUNC pk_write_escaped

;; ############################################################################
;;                       CONTAINERS
;; ############################################################################

;; PK_DEEPER label / PK_SHALLOWER -- CPython's recursion check, counted in the
;; pickler.  The label is reached with the count already up.
%macro PK_DEEPER 1
    inc qword [rbx + PyPickler.depth]
    cmp qword [rbx + PyPickler.depth], PK_DEPTH_MAX
    ja %1
%endmacro
%macro PK_SHALLOWER 0
    dec qword [rbx + PyPickler.depth]
%endmacro

;; pk_too_deep(rbx = the pickler) -> rax = -1, always, with RecursionError
DEF_FUNC_LOCAL pk_too_deep
    PK_SHALLOWER
    SET_EXC exc_RecursionError_type, "maximum recursion depth exceeded while pickling an object"
    mov rax, -1
    leave
    ret
END_FUNC pk_too_deep

;; ============================================================================
;; pk_save_tuple(rbx = the pickler, rdi = a tuple) -> rax = 0
;; Fails: -1
;;
;; A tuple can be reached from itself, through something in it.  Saving the
;; elements then saved the tuple, and what they left on the stack is dropped
;; in favour of the memo's.
;; ============================================================================
PST_I     equ 8
PST_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_save_tuple, PST_FRAME
    push r12
    push r13
    mov r12, rdi
    mov r13, [r12 + PyTupleObject.ob_size]
    test r13, r13
    jz .empty
    cmp r13, 3
    ja .marked
    cmp dword [rbx + PyPickler.proto], 2
    jge .elements
.marked:
    PK_OP OP_MARK
.elements:
    mov qword [rbp - PST_I], 0
.element:
    mov rcx, [rbp - PST_I]
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + rcx*8]
    call pk_save
    ERR_M1 .fail
    inc qword [rbp - PST_I]
    cmp [rbp - PST_I], r13
    jb .element

    mov rdi, r12
    call pk_memo_find
    cmp rax, -1
    jne .recursive
    mov edi, OP_TUPLE
    cmp r13, 3
    ja .op
    cmp dword [rbx + PyPickler.proto], 2
    jl .op
    lea edi, [r13 + OP_TUPLE1 - 1]
.op:
    call pk_op
    mov rdi, r12
    call pk_memoize
.ok:
    xor eax, eax
    pop r13
    pop r12
    leave
    ret

.empty:
    cmp dword [rbx + PyPickler.proto], 0
    je .empty_text
    PK_OP OP_EMPTY_TUPLE
    jmp .ok
.empty_text:
    PK_OP OP_MARK
    PK_OP OP_TUPLE
    jmp .ok

.recursive:
    mov [rbp - PST_I], rax
    cmp r13, 3
    ja .drop_marked
    cmp dword [rbx + PyPickler.proto], 2
    jge .drop
.drop_marked:
    inc r13                     ; the MARK as well
    cmp dword [rbx + PyPickler.bin], 0
    je .drop
    PK_OP OP_POP_MARK
    jmp .fetch
.drop:
    PK_OP OP_POP
    dec r13
    jnz .drop
.fetch:
    mov rdi, [rbp - PST_I]
    call pk_memo_get
    jmp .ok
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC pk_save_tuple

;; ============================================================================
;; pk_list_item(rdi = a list, rsi = an index) -> rax = the item, owned, or 0
;;   when the list is not that long
;; ============================================================================
DEF_FUNC_LOCAL pk_list_item
    xor eax, eax
    OBJ_LOCK rdi
    cmp rsi, [rdi + PyListObject.ob_size]
    jae .unlock
    mov rax, [rdi + PyListObject.ob_item]
    mov rax, [rax + rsi*8]
    INCREF_V rax, rcx
.unlock:
    OBJ_UNLOCK rdi
    leave
    ret
END_FUNC pk_list_item

;; pk_save_steal(rbx = the pickler, rdi = an owned Value) -> rax = 0
;; Fails: -1
;; pk_save, and the reference is released.
DEF_FUNC_LOCAL pk_save_steal, 8 ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    call pk_save                ; err: returned once the reference is released
    xchg r12, rax
    DECREF_V rax, rcx
    mov rax, r12
    pop r12
    leave
    ret
END_FUNC pk_save_steal

;; ============================================================================
;; pk_save_list(rbx = the pickler, rdi = a list) -> rax = 0
;; Fails: -1
;; ============================================================================
PSL_BATCH equ 8
PSL_ITER  equ 16
PSL_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_save_list, PSL_FRAME
    push r12
    push r13
    mov r12, rdi
    call pk_fast_enter
    ERR_M1 .fail_fast
    cmp dword [rbx + PyPickler.bin], 0
    je .text
    PK_OP OP_EMPTY_LIST
    jmp .made
.text:
    PK_OP OP_MARK
    PK_OP OP_LIST
.made:
    mov r13, [r12 + PyListObject.ob_size]
    mov rdi, r12
    call pk_memoize
    test r13, r13
    jz .ok
    cmp dword [rbx + PyPickler.proto], 0
    je .iterate
    PK_DEEPER .too_deep
    cmp qword [r12 + PyListObject.ob_size], 1
    jne .batches
    mov rdi, r12
    xor esi, esi
    call pk_list_item
    test rax, rax
    jz .batches                 ; gone since
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail_deep
    PK_OP OP_APPEND
    jmp .shallower

.batches:
    xor r13d, r13d
.batch:
    PK_OP OP_MARK
    mov qword [rbp - PSL_BATCH], PK_BATCH
.item:
    mov rdi, r12
    mov rsi, r13
    call pk_list_item
    test rax, rax
    jz .batched
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail_deep
    inc r13
    dec qword [rbp - PSL_BATCH]
    jnz .item
.batched:
    PK_OP OP_APPENDS
    cmp r13, [r12 + PyListObject.ob_size]
    jl .batch
.shallower:
    PK_SHALLOWER
.ok:
    xor esi, esi
.leave:
    mov rdi, r12
    call pk_fast_leave
    pop r13
    pop r12
    leave
    ret

.iterate:
    mov rdi, r12
    call get_iterator
    ERR_NULL .fail_fast
    mov [rbp - PSL_ITER], rax
    PK_DEEPER .iter_too_deep
    mov rdi, rax
    call pk_batch_list          ; err: seen once the iterator is released
    PK_SHALLOWER
.iterated:
    mov r13, rax
    mov rdi, [rbp - PSL_ITER]
    DECREF_V rdi, rcx
    mov rsi, r13
    jmp .leave
.iter_too_deep:
    call pk_too_deep
    jmp .iterated
.too_deep:
    call pk_too_deep
    jmp .fail_fast
.fail_deep:
    PK_SHALLOWER
.fail_fast:
    mov rsi, -1
    jmp .leave
END_FUNC pk_save_list

;; ============================================================================
;; pk_batch_list(rbx = the pickler, rdi = an iterator) -> rax = 0
;; Fails: -1
;;
;; What an iterator gives, appended to the object on the stack: one at a time
;; in protocol 0, and then in batches of PK_BATCH.
;; ============================================================================
PBL_FIRST equ 8
PBL_COUNT equ 16
PBL_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_batch_list, PBL_FRAME
    push r12
    push r13
    mov r12, rdi
    cmp dword [rbx + PyPickler.proto], 0
    jne .batch
.single:
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail
    test rax, rax
    jz .ok
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail
    PK_OP OP_APPEND
    jmp .single

.batch:
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail
    test rax, rax
    jz .ok
    mov [rbp - PBL_FIRST], rax
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail_first
    test rax, rax
    jz .only
    mov r13, rax                ; the second
    PK_OP OP_MARK
    mov rdi, [rbp - PBL_FIRST]
    call pk_save_steal
    ERR_M1 .fail_second
    mov qword [rbp - PBL_COUNT], PK_BATCH - 1
.item:
    mov rdi, r13
    call pk_save_steal
    ERR_M1 .fail
    dec qword [rbp - PBL_COUNT]
    jz .batched
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail
    mov r13, rax
    test rax, rax
    jnz .item
.batched:
    PK_OP OP_APPENDS
    cmp qword [rbp - PBL_COUNT], 0
    je .batch
.ok:
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
.only:
    mov rdi, [rbp - PBL_FIRST]
    call pk_save_steal
    ERR_M1 .fail
    PK_OP OP_APPEND
    jmp .ok
.fail_second:
    DECREF_V r13, rcx
    jmp .fail
.fail_first:
    mov rdi, [rbp - PBL_FIRST]
    DECREF_V rdi, rcx
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC pk_batch_list

;; ============================================================================
;; pk_save_item(rbx = the pickler, rdi = an owned Value) -> rax = 0
;; Fails: -1
;; What a dict's items iterator gave: a pair, saved and released.
;; ============================================================================
DEF_FUNC_LOCAL pk_save_item, 8  ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    V_TEST_PTR r12, rax
    ja .not_pair
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .not_pair
    cmp qword [r12 + PyTupleObject.ob_size], 2
    jne .not_pair
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax]
    call pk_save
    ERR_M1 .fail
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax + 8]
    call pk_save
    ERR_M1 .fail
    mov rdi, r12
    call obj_decref
    xor eax, eax
    pop r12
    leave
    ret
.not_pair:
    SET_EXC exc_TypeError_type, "dict items iterator must return 2-tuples"
.fail:
    DECREF_V r12, rcx
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_save_item

;; ============================================================================
;; pk_batch_dict(rbx = the pickler, rdi = an iterator of pairs) -> rax = 0
;; Fails: -1
;; ============================================================================
PBD_FIRST equ 8
PBD_COUNT equ 16
PBD_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_batch_dict, PBD_FRAME
    push r12
    push r13
    mov r12, rdi
    cmp dword [rbx + PyPickler.proto], 0
    jne .batch
.single:
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail
    test rax, rax
    jz .ok
    mov rdi, rax
    call pk_save_item
    ERR_M1 .fail
    PK_OP OP_SETITEM
    jmp .single

.batch:
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail
    test rax, rax
    jz .ok
    mov [rbp - PBD_FIRST], rax
    ; What is not a pair is refused before the next is asked for.
    V_TEST_PTR rax, rcx
    ja .bad_first
    mov rdx, [rax + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rdx, rcx, .bad_first
    cmp qword [rax + PyTupleObject.ob_size], 2
    jne .bad_first
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail_first
    test rax, rax
    jz .only
    mov r13, rax                ; the second
    PK_OP OP_MARK
    mov rdi, [rbp - PBD_FIRST]
    call pk_save_item
    ERR_M1 .fail_second
    mov qword [rbp - PBD_COUNT], PK_BATCH - 1
.item:
    mov rdi, r13
    call pk_save_item
    ERR_M1 .fail
    dec qword [rbp - PBD_COUNT]
    jz .batched
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail
    mov r13, rax
    test rax, rax
    jnz .item
.batched:
    PK_OP OP_SETITEMS
    cmp qword [rbp - PBD_COUNT], 0
    je .batch
.ok:
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
.only:
.bad_first:
    mov rdi, [rbp - PBD_FIRST]
    call pk_save_item           ; which says what is wrong with a bad one
    ERR_M1 .fail
    PK_OP OP_SETITEM
    jmp .ok
.fail_second:
    DECREF_V r13, rcx
    jmp .fail
.fail_first:
    mov rdi, [rbp - PBD_FIRST]
    DECREF_V rdi, rcx
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC pk_batch_dict

;; ============================================================================
;; pk_dict_next(rdi = a dict, rsi = a position) -> rax = the key at the next
;;   live entry, owned, or 0 at the end; rdx = its value, owned; rcx = the
;;   position after it
;; ============================================================================
DEF_FUNC pk_dict_next
    xor eax, eax
    OBJ_LOCK rdi
.entry:
    cmp rsi, [rdi + PyDictObject.dk_nentries]
    jae .unlock
    lea rcx, [rsi + rsi*2]
    shl rcx, 3
    add rcx, [rdi + PyDictObject.entries]
    inc rsi
    mov rax, [rcx + DictEntry.key]
    test rax, rax
    jz .entry
    mov rdx, [rcx + DictEntry.value]
    test rdx, rdx
    jz .hole
    INCREF_V rax, rcx
    INCREF_V rdx, rcx
.unlock:
    OBJ_UNLOCK rdi
    mov rcx, rsi
    leave
    ret
.hole:
    xor eax, eax
    jmp .entry
END_FUNC pk_dict_next
%if DictEntry_size != 24
  %error pk_dict_next multiplies by 24
%endif

;; ============================================================================
;; pk_save_dict(rbx = the pickler, rdi = a dict) -> rax = 0
;; Fails: -1
;; ============================================================================
PSX_POS   equ 8
PSX_LEFT  equ 16
PSX_SIZE  equ 24
PSX_VAL   equ 32
PSX_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL pk_save_dict, PSX_FRAME
    push r12
    mov r12, rdi
    call pk_fast_enter
    ERR_M1 .fail_fast
    cmp dword [rbx + PyPickler.bin], 0
    je .text
    PK_OP OP_EMPTY_DICT
    jmp .made
.text:
    PK_OP OP_MARK
    PK_OP OP_DICT
.made:
    mov rdi, r12
    call pk_memoize
    mov rax, [r12 + PyDictObject.ob_size]
    mov [rbp - PSX_SIZE], rax
    test rax, rax
    jz .ok
    cmp dword [rbx + PyPickler.proto], 0
    je .iterate
    PK_DEEPER .too_deep
    mov qword [rbp - PSX_POS], 0
    cmp qword [rbp - PSX_SIZE], 1
    jne .batch
    mov qword [rbp - PSX_LEFT], -1
    jmp .entry
.batch:
    PK_OP OP_MARK
    mov qword [rbp - PSX_LEFT], PK_BATCH
.entry:
    mov rdi, r12
    mov rsi, [rbp - PSX_POS]
    call pk_dict_next
    mov [rbp - PSX_POS], rcx
    test rax, rax
    jz .batched
    mov [rbp - PSX_VAL], rdx
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail_value
    mov rdi, [rbp - PSX_VAL]
    call pk_save_steal
    ERR_M1 .fail_deep
    cmp qword [rbp - PSX_LEFT], -1
    je .only
    dec qword [rbp - PSX_LEFT]
    jnz .entry
.batched:
    cmp qword [rbp - PSX_LEFT], -1
    je .shallower               ; a dict of one, emptied since
    PK_OP OP_SETITEMS
    mov rax, [rbp - PSX_SIZE]
    cmp [r12 + PyDictObject.ob_size], rax
    jne .resized
    cmp qword [rbp - PSX_LEFT], 0
    je .batch
    jmp .shallower
.only:
    PK_OP OP_SETITEM
.shallower:
    PK_SHALLOWER
.ok:
    xor esi, esi
.leave:
    mov rdi, r12
    call pk_fast_leave
    pop r12
    leave
    ret

.iterate:
    mov rdi, r12
    mov rsi, [rel PKN(items)]
    call pk_call_method0
    ERR_NULL .fail_fast
    mov [rbp - PSX_VAL], rax
    mov rdi, rax
    call get_iterator           ; err: seen once the items are released
    mov rdi, [rbp - PSX_VAL]
    mov [rbp - PSX_VAL], rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - PSX_VAL]
    test rdi, rdi
    jz .fail_fast
    PK_DEEPER .iter_too_deep
    call pk_batch_dict          ; err: seen once the iterator is released
    PK_SHALLOWER
.iterated:
    mov rdi, [rbp - PSX_VAL]
    mov [rbp - PSX_VAL], rax
    DECREF_V rdi, rcx
    mov rsi, [rbp - PSX_VAL]
    jmp .leave
.iter_too_deep:
    call pk_too_deep
    jmp .iterated

.resized:
    SET_EXC exc_RuntimeError_type, "dictionary changed size during iteration"
    jmp .fail_deep
.too_deep:
    call pk_too_deep
    jmp .fail_fast
.fail_value:
    mov rdi, [rbp - PSX_VAL]
    DECREF_V rdi, rcx
.fail_deep:
    PK_SHALLOWER
.fail_fast:
    mov rsi, -1
    jmp .leave
END_FUNC pk_save_dict

;; pk_call_method0(rdi = an object, rsi = a name) -> rax = obj.name(), owned
;; Fails: 0
PCM_FN    equ 8
PCM_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_call_method0, PCM_FRAME
    call pk_getattr
    ERR_NULL .done
    mov [rbp - PCM_FN], rax
    mov rdi, rax
    call pk_call0               ; err: returned once the method is released
    mov rdi, [rbp - PCM_FN]
    mov [rbp - PCM_FN], rax
    DECREF_V rdi, rcx
    mov rax, [rbp - PCM_FN]
.done:
    leave
    ret
END_FUNC pk_call_method0

;; ============================================================================
;; pk_set_next(rdi = a set, rsi = a position) -> rax = the next element, owned,
;;   or 0 at the end; rcx = the position after it
;; ============================================================================
DEF_FUNC_LOCAL pk_set_next
    xor eax, eax
    OBJ_LOCK rdi
.entry:
    cmp rsi, [rdi + PySetObject.capacity]
    jae .unlock
    mov rcx, rsi
    shl rcx, 4
    add rcx, [rdi + PySetObject.entries]
    inc rsi
    mov rax, [rcx + SET_ENTRY_KEY]
    test rax, rax
    jz .entry
    INCREF_V rax, rcx
.unlock:
    OBJ_UNLOCK rdi
    mov rcx, rsi
    leave
    ret
END_FUNC pk_set_next
%if SET_ENTRY_SIZE != 16
  %error pk_set_next multiplies by 16
%endif

;; pk_set_as_call(rbx = the pickler, rdi = a set or a frozenset, rsi = the
;;                type) -> rax = 0
;; Fails: -1
;; type([elements]), for the protocols with no opcode of their own.
PSS_TYPE  equ 8
PSS_LIST  equ 16
PSS_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL pk_set_as_call, PSS_FRAME
    push r12
    mov r12, rdi
    mov [rbp - PSS_TYPE], rsi
    xor edi, edi
    call list_new
    mov [rbp - PSS_LIST], rax
    mov rdi, rax
    mov rsi, r12
    extern list_extend_from_set
    call list_extend_from_set   ; err: nobody else has the list
    mov rdi, r12
    mov rsi, [rbp - PSS_TYPE]
    mov rdx, [rbp - PSS_LIST]
    xor ecx, ecx
    call pk_save_as_call        ; err: passed on
    pop r12
    leave
    ret
END_FUNC pk_set_as_call

;; ============================================================================
;; pk_save_set(rbx = the pickler, rdi = a set) -> rax = 0
;; Fails: -1
;; ============================================================================
PSE_POS   equ 8
PSE_LEFT  equ 16
PSE_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_save_set, PSE_FRAME
    push r12
    push r13
    mov r12, rdi
    cmp dword [rbx + PyPickler.proto], 4
    jl .old
    PK_OP OP_EMPTY_SET
    mov rdi, r12
    call pk_memoize
    mov r13, [r12 + PySetObject.ob_size]
    test r13, r13
    jz .ok
    mov qword [rbp - PSE_POS], 0
.batch:
    PK_OP OP_MARK
    mov qword [rbp - PSE_LEFT], PK_BATCH
.element:
    mov rdi, r12
    mov rsi, [rbp - PSE_POS]
    call pk_set_next
    mov [rbp - PSE_POS], rcx
    test rax, rax
    jz .batched
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail
    dec qword [rbp - PSE_LEFT]
    jnz .element
.batched:
    PK_OP OP_ADDITEMS
    cmp [r12 + PySetObject.ob_size], r13
    jne .resized
    cmp qword [rbp - PSE_LEFT], 0
    je .batch
.ok:
    xor eax, eax
    pop r13
    pop r12
    leave
    ret
.old:
    lea rsi, [rel set_type]
    call pk_set_as_call         ; err: passed on
    pop r13
    pop r12
    leave
    ret
.resized:
    SET_EXC exc_RuntimeError_type, "set changed size during iteration"
.fail:
    mov rax, -1
    pop r13
    pop r12
    leave
    ret
END_FUNC pk_save_set

;; ============================================================================
;; pk_save_frozenset(rbx = the pickler, rdi = a frozenset) -> rax = 0
;; Fails: -1
;; ============================================================================
PSF_POS   equ 8
PSF_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL pk_save_frozenset, PSF_FRAME
    push r12
    mov r12, rdi
    call pk_fast_enter
    ERR_M1 .fail
    cmp dword [rbx + PyPickler.proto], 4
    jl .old
    PK_OP OP_MARK
    mov qword [rbp - PSF_POS], 0
.element:
    mov rdi, r12
    mov rsi, [rbp - PSF_POS]
    call pk_set_next
    mov [rbp - PSF_POS], rcx
    test rax, rax
    jz .elements
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail
    jmp .element
.elements:
    ; As with a tuple: an element may have led back to this frozenset.
    mov rdi, r12
    call pk_memo_find
    cmp rax, -1
    jne .recursive
    PK_OP OP_FROZENSET
    mov rdi, r12
    call pk_memoize
.ok:
    xor eax, eax
    pop r12
    leave
    ret
.recursive:
    mov [rbp - PSF_POS], rax
    PK_OP OP_POP_MARK
    mov rdi, [rbp - PSF_POS]
    call pk_memo_get
    jmp .ok
.old:
    mov rdi, r12
    lea rsi, [rel frozenset_type]
    call pk_set_as_call         ; err: passed on
    pop r12
    leave
    ret
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_save_frozenset

;; ############################################################################
;;                       GLOBALS
;; ############################################################################

;; ============================================================================
;; pk_module_has(rdi = a module's name, rsi = the module, rdx = an object,
;;               rcx = the path to it) -> eax = whether that path leads to it
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL pk_module_has, 8 ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdx
    IS_NONE rsi
    je .no
    V_TEST_PTR rdi, rax
    ja .look
    IS_OBJ_TYPE rdi, str_type
    jne .look
    cmp qword [rdi + PyStrObject.ob_size], 8
    jne .look
    mov rax, "__main__"
    cmp [rdi + PyStrObject.data], rax
    je .no
.look:
    mov rdi, rsi
    mov rsi, rcx
    call pk_deep_attribute
    ERR_PENDING .fail
    test rax, rax
    jz .no
    push rax
    push rax
    XDECREF_V rdx, rcx
    pop rdi
    pop rax
    cmp rax, r12
    sete al
    movzx r12d, al
    DECREF_V rdi, rcx
    mov eax, r12d
    pop r12
    leave
    ret
.no:
    xor eax, eax
    pop r12
    leave
    ret
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_module_has

;; ============================================================================
;; pk_which_module(rdi = an object, rsi = its path, a list) -> rax = the name of
;;   the module it is in, owned
;; Fails: 0
;; ============================================================================
PWM_OBJ   equ 8
PWM_PATH  equ 16
PWM_KEY   equ 24
PWM_VAL   equ 32
PWM_POS   equ 40
PWM_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL pk_which_module, PWM_FRAME
    mov [rbp - PWM_OBJ], rdi
    mov [rbp - PWM_PATH], rsi
    mov rsi, [rel PKN(module)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .search
    IS_NONE rax
    je .search                  ; None is immortal
    leave
    ret
.search:
    mov qword [rbp - PWM_POS], 0
.next:
    mov rdi, [rel sys_modules_dict]
    mov rsi, [rbp - PWM_POS]
    call pk_dict_next
    mov [rbp - PWM_POS], rcx
    test rax, rax
    jz .nowhere
    mov [rbp - PWM_KEY], rax
    mov [rbp - PWM_VAL], rdx
    mov rdi, rax
    mov rsi, rdx
    mov rdx, [rbp - PWM_OBJ]
    mov rcx, [rbp - PWM_PATH]
    call pk_module_has          ; err: seen once the module is released
    mov rdi, [rbp - PWM_VAL]
    mov [rbp - PWM_VAL], rax
    DECREF_V rdi, rcx
    cmp qword [rbp - PWM_VAL], 0
    jg .found
    mov rdi, [rbp - PWM_KEY]
    DECREF_V rdi, rcx
    cmp qword [rbp - PWM_VAL], 0
    je .next
.fail:
    RET_NULL
    leave
    ret
.found:
    mov rax, [rbp - PWM_KEY]
    leave
    ret
.nowhere:
    mov rax, [rel PKN(main)]
    INCREF rax
    leave
    ret
END_FUNC pk_which_module

;; ============================================================================
;; pk_fix_imports(rdi = the module's name slot, rsi = the global's name slot)
;;   -> rax = 0; both hold what Python 2 called them
;; Fails: -1
;; ============================================================================
PFI_MOD   equ 8
PFI_NAME  equ 16
PFI_KEY   equ 24
PFI_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL pk_fix_imports, PFI_FRAME
    push r12
    mov [rbp - PFI_MOD], rdi
    mov [rbp - PFI_NAME], rsi
    mov rdi, [rdi]
    mov rsi, [rsi]
    call pk_pair
    mov [rbp - PFI_KEY], rax
    mov rdi, [rel PKS(name_3to2)]
    mov rsi, rax
    call dict_get               ; err: seen once the key is released
    mov r12, rax
    mov rdi, [rbp - PFI_KEY]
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
    mov rax, [rbp - PFI_MOD]
    mov rdi, [rax]
    mov [rax], rdx
    mov rax, [rbp - PFI_NAME]
    mov rdx, [rax]
    mov [rax], rcx
    mov [rbp - PFI_KEY], rdx
    DECREF_V rdi, rcx
    mov rdi, [rbp - PFI_KEY]
    DECREF_V rdi, rcx
    jmp .ok

.by_module:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov rdi, [rel PKS(import_3to2)]
    mov rsi, [rbp - PFI_MOD]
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
    mov rax, [rbp - PFI_MOD]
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
    CSTRING rsi, "_compat_pickle.REVERSE_NAME_MAPPING values should be 2-tuples, not %T"
    mov rdx, r12
    jmp .raise
.not_strs:
    CSTRING rsi, "_compat_pickle.REVERSE_NAME_MAPPING values should be pairs of str, not (%T, %T)"
    jmp .raise
.not_str:
    CSTRING rsi, "_compat_pickle.REVERSE_IMPORT_MAPPING values should be strings, not %T"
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
END_FUNC pk_fix_imports

;; ============================================================================
;; pk_write_ident(rbx = the pickler, rdi = a module's or a global's name,
;;                rsi = the message when it cannot be written) -> rax = 0
;; Fails: -1
;; A line of UTF-8 in protocol 3 and of ASCII below it.
;; ============================================================================
PWI_NAME  equ 8
PWI_MSG   equ 16
PWI_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_write_ident, PWI_FRAME
    mov [rbp - PWI_NAME], rdi
    mov [rbp - PWI_MSG], rsi
    V_TEST_PTR rdi, rax
    ja .not_str
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .not_str
    mov rax, [rdi + PyStrObject.ob_size]
    cmp rax, [rdi + PyStrObject.ob_length]
    je .write                   ; ASCII
    cmp dword [rbx + PyPickler.proto], 3
    jne .refuse
    lea rdi, [rdi + PyStrObject.data]
    mov rsi, rax
    call bytes_utf8_check       ; a lone surrogate is refused
    cmp rax, -1
    jne .refuse
.write:
    mov rdi, [rbp - PWI_NAME]
    call pk_write_str
    PK_OP 10
    xor eax, eax
    leave
    ret
.refuse:
    mov rdi, [rel pickling_err_type]
    mov rsi, [rbp - PWI_MSG]
    mov rdx, [rbp - PWI_NAME]
    mov ecx, [rbx + PyPickler.proto]
    call exc_format
    jmp .fail
.not_str:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "bad argument type for built-in operation"
    call set_exception
.fail:
    mov rax, -1
    leave
    ret
END_FUNC pk_write_ident

;; ============================================================================
;; pk_save_global(rbx = the pickler, rdi = an object, rsi = its name, or 0 to
;;                ask it) -> rax = 0
;; Fails: -1
;;
;; Saved by name: the module it is in and the path to it there, once that path
;; has been seen to lead back to this very object.
;; ============================================================================
PSG_NAME  equ 8
PSG_MNAME equ 16
PSG_MOD   equ 24
PSG_PARENT equ 32
PSG_PATH  equ 40
PSG_CLS   equ 48
PSG_I     equ 56
PSG_OWNED equ 48                ; the six above, to release
PSG_FRAME equ 64                ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL pk_save_global, PSG_FRAME
    push r12
    push r13
    mov r12, rdi
    xor eax, eax
    mov [rbp - PSG_MNAME], rax
    mov [rbp - PSG_MOD], rax
    mov [rbp - PSG_PARENT], rax
    mov [rbp - PSG_PATH], rax
    mov [rbp - PSG_CLS], rax
    mov [rbp - PSG_NAME], rsi
    test rsi, rsi
    jz .ask
    INCREF_V rsi, rcx
    jmp .named
.ask:
    mov rsi, [rel PKN(qualname)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jnz .have_name
    mov rdi, r12
    mov rsi, [rel PKN(name)]
    call pk_getattr
    ERR_NULL .fail
.have_name:
    mov [rbp - PSG_NAME], rax
.named:
    xor edi, edi
    mov rsi, [rbp - PSG_NAME]
    call pk_split_path
    ERR_NULL .fail
    mov [rbp - PSG_PATH], rax
    mov rdi, r12
    mov rsi, rax
    call pk_which_module
    ERR_NULL .fail
    mov [rbp - PSG_MNAME], rax
    mov rdi, rax
    call pk_import
    ERR_NULL .no_module
    mov [rbp - PSG_MOD], rax
    mov rdi, rax
    mov rsi, [rbp - PSG_PATH]
    call pk_deep_attribute      ; err: whatever it raised is replaced
    mov [rbp - PSG_PARENT], rdx
    test rax, rax
    jz .no_attribute
    mov [rbp - PSG_CLS], rax
    cmp rax, r12
    jne .not_it

    cmp dword [rbx + PyPickler.proto], 2
    jl .by_name
    mov rdi, [rbp - PSG_MNAME]
    mov rsi, [rbp - PSG_NAME]
    call pk_pair
    mov r13, rax
    mov rdi, [rel PKS(ext_registry)]
    mov rsi, rax
    call dict_get               ; err: seen once the key is released
    xchg r13, rax
    mov rdi, rax
    call obj_decref
    test r13, r13
    jnz .extension
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
.by_name:
    mov rax, [rbp - PSG_PARENT]
    cmp rax, [rbp - PSG_MOD]
    jne .spelled
    ; One name: no path to spell out.  r13 = 0 says so.
    mov rdi, [rbp - PSG_PATH]
    mov rsi, [rdi + PyListObject.ob_size]
    dec rsi
    call pk_list_item
    mov rdi, [rbp - PSG_NAME]
    mov [rbp - PSG_NAME], rax
    DECREF_V rdi, rcx
    xor r13d, r13d
    jmp .path_known
.spelled:
    mov rax, [rbp - PSG_PATH]
    mov r13, [rax + PyListObject.ob_size]
    dec r13                     ; how many getattr() calls it takes
.path_known:
    cmp dword [rbx + PyPickler.proto], 4
    jl .old
    mov rdi, [rbp - PSG_MNAME]
    call pk_save
    ERR_M1 .fail
    mov rdi, [rbp - PSG_NAME]
    call pk_save
    ERR_M1 .fail
    PK_OP OP_STACK_GLOBAL
.memoize:
    mov rdi, r12
    call pk_memoize
.ok:
    xor r12d, r12d
.release:
    lea r13, [rbp - PSG_OWNED]
.release_next:
    mov rdi, [r13]
    XDECREF_V rdi, rcx
    add r13, 8
    cmp r13, rbp
    jb .release_next
    mov rax, r12
    pop r13
    pop r12
    leave
    ret

.old:
    ; a.b.c is getattr(getattr(a, 'b'), 'c').
    test r13, r13
    jz .global_op
    mov rdi, [rbp - PSG_PATH]
    xor esi, esi
    call pk_list_item
    mov rdi, [rbp - PSG_NAME]
    mov [rbp - PSG_NAME], rax
    DECREF_V rdi, rcx
    mov [rbp - PSG_I], r13
.getattr:
    mov rdi, [rel PKS(getattr)]
    call pk_save
    ERR_M1 .fail
    cmp dword [rbx + PyPickler.proto], 2
    jge .getattr_next
    PK_OP OP_MARK
.getattr_next:
    dec qword [rbp - PSG_I]
    jnz .getattr
.global_op:
    PK_OP OP_GLOBAL
    cmp dword [rbx + PyPickler.proto], 3
    jge .idents
    cmp dword [rbx + PyPickler.fix_imports], 0
    je .idents
    lea rdi, [rbp - PSG_MNAME]
    lea rsi, [rbp - PSG_NAME]
    call pk_fix_imports
    ERR_M1 .fail
.idents:
    mov rdi, [rbp - PSG_MNAME]
    CSTRING rsi, "can't pickle module identifier '%S' using pickle protocol %d"
    call pk_write_ident
    ERR_M1 .fail
    mov rdi, [rbp - PSG_NAME]
    CSTRING rsi, "can't pickle global identifier '%S' using pickle protocol %d"
    call pk_write_ident
    ERR_M1 .fail
    mov qword [rbp - PSG_I], 1
.attribute:
    cmp [rbp - PSG_I], r13
    ja .memoize
    mov rax, [rbp - PSG_PATH]
    mov rax, [rax + PyListObject.ob_item]
    mov rcx, [rbp - PSG_I]
    mov rdi, [rax + rcx*8]
    call pk_save
    ERR_M1 .fail
    mov edi, OP_TUPLE
    mov eax, OP_TUPLE2
    cmp dword [rbx + PyPickler.proto], 2
    cmovge edi, eax
    call pk_op
    PK_OP OP_REDUCE
    inc qword [rbp - PSG_I]
    jmp .attribute

.extension:
    mov rdi, r13
    call obj_as_c_long          ; err: seen once the number is released
    mov [rbp - PSG_I], rax
    DECREF_V r13, rcx
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    mov r13, [rbp - PSG_I]
    lea rax, [r13 - 1]
    cmp rax, 0x7fffffff
    jae .bad_code
    PK_ROOM 5
    cmp r13, 0xff
    ja .ext2
    mov byte [rax], OP_EXT1
    mov [rax + 1], r13b
    add qword [rbx + PyPickler.out_len], 2
    jmp .ok                     ; and an extension is not memoized
.ext2:
    cmp r13, 0xffff
    ja .ext4
    mov byte [rax], OP_EXT2
    mov [rax + 1], r13w
    add qword [rbx + PyPickler.out_len], 3
    jmp .ok
.ext4:
    mov byte [rax], OP_EXT4
    mov [rax + 1], r13d
    add qword [rbx + PyPickler.out_len], 5
    jmp .ok

.no_module:
    call pk_drop_exc
    CSTRING rsi, "Can't pickle %R: import of module %R failed"
    mov rcx, [rbp - PSG_MNAME]
    jmp .raise
.no_attribute:
    call pk_drop_exc
    CSTRING rsi, "Can't pickle %R: attribute lookup %S on %S failed"
    mov rcx, [rbp - PSG_NAME]
    mov r8, [rbp - PSG_MNAME]
    jmp .raise
.not_it:
    CSTRING rsi, "Can't pickle %R: it's not the same object as %S.%S"
    mov rcx, [rbp - PSG_MNAME]
    mov r8, [rbp - PSG_NAME]
.raise:
    mov rdi, [rel pickling_err_type]
    mov rdx, r12
    call exc_format
    jmp .fail
.bad_code:
    lea rdi, [rel exc_RuntimeError_type]
    CSTRING rsi, "extension code %d is out of range"
    mov rdx, r13
    call exc_format
.fail:
    mov r12, -1
    jmp .release
END_FUNC pk_save_global

;; pk_save_type(rbx = the pickler, rdi = a class) -> rax = 0
;; Fails: -1
;; The types of None, ... and NotImplemented have no name to be found by.
DEF_FUNC_LOCAL pk_save_type
    LOAD_NONE rdx
    CMP_SYM rdi, none_type
    je .singleton
    lea rdx, [rel ellipsis_singleton]
    CMP_SYM rdi, ellipsis_type
    je .singleton
    lea rdx, [rel notimpl_singleton]
    CMP_SYM rdi, notimpl_type
    je .singleton
    xor esi, esi
    leave
    jmp pk_save_global
.singleton:
    lea rsi, [rel type_type]
    xor ecx, ecx
    leave
    jmp pk_save_as_call
END_FUNC pk_save_type

;; ############################################################################
;;                       REDUCTION
;; ############################################################################

PKC_VAL   equ 8
PKC_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
;; pk_callable(rdi = Value) -> eax = whether it can be called
DEF_FUNC_LOCAL pk_callable, PKC_FRAME
    mov [rbp - PKC_VAL], rdi
    lea rdi, [rbp - PKC_VAL]
    mov esi, 1
    call builtin_callable       ; err: one argument
    CMP_SYM rax, bool_true
    sete al
    movzx eax, al
    leave
    ret
END_FUNC pk_callable

;; ============================================================================
;; pk_save_reduce(rbx = the pickler, rdi = the object being saved, rsi = what
;;                its __reduce_ex__ gave, a tuple) -> rax = 0
;; Fails: -1
;; ============================================================================
PSR_OBJ   equ 8
PSR_FN    equ 16
PSR_ARGS  equ 24
PSR_STATE equ 32                ; this and the three below are 0 for None
PSR_LIST  equ 40
PSR_DICT  equ 48
PSR_SETTER equ 56
PSR_KIND  equ 64                ; 0, 1 for __newobj__, 2 for __newobj_ex__
PSR_TMP   equ 72
PSR_SAME  equ 80
PSR_FRAME equ 88                ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL pk_save_reduce, PSR_FRAME
    push r12
    mov [rbp - PSR_OBJ], rdi
    mov rax, [rsi + PyTupleObject.ob_size]
    lea rcx, [rax - 2]
    cmp rcx, 4
    ja .bad_size
    mov rsi, [rsi + PyTupleObject.ob_item]
    ; All six, with None for what is missing, and then None as 0.
    xor ecx, ecx
.unpack:
    xor edx, edx
    cmp rcx, rax
    jae .unpacked
    mov rdx, [rsi + rcx*8]
    cmp ecx, 2
    jb .unpacked
    xor edi, edi
    IS_NONE rdx
    cmove rdx, rdi
.unpacked:
    mov r8, rcx
    neg r8
    mov [rbp + r8*8 - PSR_FN], rdx
    inc ecx
    cmp ecx, 6
    jb .unpack

    mov rdi, [rbp - PSR_FN]
    call pk_callable
    test eax, eax
    jz .bad_callable
    mov r12, [rbp - PSR_ARGS]
    V_TEST_PTR r12, rax
    ja .bad_args
    mov rax, [r12 + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .bad_args
    mov rdi, [rbp - PSR_LIST]
    test rdi, rdi
    jz .list_ok
    call pk_is_iterator
    test eax, eax
    jz .bad_list
.list_ok:
    mov rdi, [rbp - PSR_DICT]
    test rdi, rdi
    jz .dict_ok
    call pk_is_iterator
    test eax, eax
    jz .bad_dict
.dict_ok:
    mov rdi, [rbp - PSR_SETTER]
    test rdi, rdi
    jz .setter_ok
    call pk_callable
    test eax, eax
    jz .bad_setter
.setter_ok:

    ; copyreg.__newobj__ and __newobj_ex__ have opcodes, found by their names.
    mov qword [rbp - PSR_KIND], 0
    cmp dword [rbx + PyPickler.proto], 2
    jl .plain
    mov rdi, [rbp - PSR_FN]
    mov rsi, [rel PKN(name)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .plain
    V_TEST_PTR rax, rcx
    ja .name_done
    mov rcx, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rcx, rdx, .name_done
    mov rdx, [rax + PyStrObject.ob_size]
    cmp rdx, 10
    je .maybe_newobj
    cmp rdx, 13
    jne .name_done
    mov rcx, "__newobj"
    cmp [rax + PyStrObject.data], rcx
    jne .name_done
    mov rcx, "bj_ex__"          ; and its NUL
    cmp [rax + PyStrObject.data + 6], rcx
    jne .name_done
    mov qword [rbp - PSR_KIND], 2
    jmp .name_done
.maybe_newobj:
    mov rcx, "__newobj"
    cmp [rax + PyStrObject.data], rcx
    jne .name_done
    cmp word [rax + PyStrObject.data + 8], "__"
    jne .name_done
    mov qword [rbp - PSR_KIND], 1
.name_done:
    DECREF_V rax, rcx
    cmp qword [rbp - PSR_KIND], 1
    je .newobj
    ja .newobj_ex

.plain:
    mov rdi, [rbp - PSR_FN]
    call pk_save
    ERR_M1 .fail
    mov rdi, r12
    call pk_save
    ERR_M1 .fail
    PK_OP OP_REDUCE
    jmp .made

.newobj:
    mov rcx, [r12 + PyTupleObject.ob_size]
    test rcx, rcx
    jz .newobj_empty
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdi, [rax]
    mov [rbp - PSR_TMP], rdi
    V_TEST_PTR rdi, rax
    ja .newobj_not_type
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .newobj_not_type
    ; The class it says it is, which is __class__ and not always its type.
    mov rdi, [rbp - PSR_OBJ]
    mov rsi, [rel PKN(class)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .newobj_by_type
    xor edx, edx
    cmp rax, [rbp - PSR_TMP]
    sete dl
    mov [rbp - PSR_SAME], rdx
    DECREF_V rax, rcx
    cmp qword [rbp - PSR_SAME], 0
    je .newobj_wrong
    jmp .newobj_save
.newobj_by_type:
    mov rax, [rbp - PSR_OBJ]
    mov rax, [rax + PyObject.ob_type]
    cmp rax, [rbp - PSR_TMP]
    jne .newobj_wrong
.newobj_save:
    mov rdi, [rbp - PSR_TMP]
    call pk_save
    ERR_M1 .fail
    ; The arguments after the class.
    mov rdi, [r12 + PyTupleObject.ob_size]
    dec rdi
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_size]
    mov rdi, [rax + PyTupleObject.ob_item]
    mov rsi, [r12 + PyTupleObject.ob_item]
.newobj_copy:
    dec rcx
    js .newobj_args
    mov rdx, [rsi + rcx*8 + 8]
    INCREF_V rdx, r8
    mov [rdi + rcx*8], rdx
    jmp .newobj_copy
.newobj_args:
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail
    PK_OP OP_NEWOBJ
    jmp .made

.newobj_ex:
    mov rdx, [r12 + PyTupleObject.ob_size]
    cmp rdx, 3
    jne .ex_not_three
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rdx, [rax]
    V_TEST_PTR rdx, rcx
    ja .ex_not_type
    mov rcx, [rdx + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .ex_not_type
    mov rdx, [rax + 8]
    V_TEST_PTR rdx, rcx
    ja .ex_not_tuple
    mov rcx, [rdx + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rcx, rsi, .ex_not_tuple
    mov rdx, [rax + 16]
    V_TEST_PTR rdx, rcx
    ja .ex_not_dict
    mov rcx, [rdx + PyObject.ob_type]
    REQUIRE_DICT_TYPE rcx, rsi, .ex_not_dict
    cmp dword [rbx + PyPickler.proto], 4
    jl .ex_partial
    mov qword [rbp - PSR_TMP], 0
.ex_save:
    mov rax, [r12 + PyTupleObject.ob_item]
    mov rcx, [rbp - PSR_TMP]
    mov rdi, [rax + rcx*8]
    call pk_save
    ERR_M1 .fail
    inc qword [rbp - PSR_TMP]
    cmp qword [rbp - PSR_TMP], 3
    jb .ex_save
    PK_OP OP_NEWOBJ_EX
    jmp .made

.ex_partial:
    ; functools.partial(cls.__new__, cls, *args, **kwargs), called with nothing.
    mov rdi, r12
    call pk_new_partial
    ERR_NULL .fail
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail
    xor edi, edi
    call tuple_new
    mov rdi, rax
    call pk_save_steal
    ERR_M1 .fail
    PK_OP OP_REDUCE

.made:
    ; The object may have been saved on the way to its own arguments.
    mov rdi, [rbp - PSR_OBJ]
    call pk_memo_find
    cmp rax, -1
    je .memoize
    mov r12, rax
    PK_OP OP_POP
    mov rdi, r12
    call pk_memo_get
    jmp .ok
.memoize:
    mov rdi, [rbp - PSR_OBJ]
    call pk_memoize
    mov rdi, [rbp - PSR_LIST]
    test rdi, rdi
    jz .listed
    call pk_batch_list
    ERR_M1 .fail
.listed:
    mov rdi, [rbp - PSR_DICT]
    test rdi, rdi
    jz .dicted
    call pk_batch_dict
    ERR_M1 .fail
.dicted:
    mov rdi, [rbp - PSR_STATE]
    test rdi, rdi
    jz .ok
    cmp qword [rbp - PSR_SETTER], 0
    jne .set_state
    call pk_save
    ERR_M1 .fail
    PK_OP OP_BUILD
.ok:
    xor eax, eax
    pop r12
    leave
    ret

.set_state:
    ; setter(obj, state), and its answer dropped.
    mov rdi, [rbp - PSR_SETTER]
    call pk_save
    ERR_M1 .fail
    mov rdi, [rbp - PSR_OBJ]
    call pk_save
    ERR_M1 .fail
    mov rdi, [rbp - PSR_STATE]
    call pk_save
    ERR_M1 .fail
    PK_OP OP_TUPLE2
    PK_OP OP_REDUCE
    PK_OP OP_POP
    jmp .ok

%macro PSR_SAYS 2               ; %1 = label, %2 = message
%1:
    CSTRING rsi, %2
    jmp .raise
%endmacro
    PSR_SAYS .bad_size, "tuple returned by __reduce__ must contain 2 through 6 elements"
    PSR_SAYS .bad_callable, "first item of the tuple returned by __reduce__ must be callable"
    PSR_SAYS .bad_args, "second item of the tuple returned by __reduce__ must be a tuple"
    PSR_SAYS .newobj_empty, "__newobj__ arglist is empty"
    PSR_SAYS .newobj_not_type, "args[0] from __newobj__ args is not a type"
    PSR_SAYS .newobj_wrong, "args[0] from __newobj__ args has the wrong class"
    PSR_SAYS .ex_not_three, "length of the NEWOBJ_EX argument tuple must be exactly 3, not %d"
    PSR_SAYS .ex_not_type, "first item from NEWOBJ_EX argument tuple must be a class, not %T"
    PSR_SAYS .ex_not_tuple, "second item from NEWOBJ_EX argument tuple must be a tuple, not %T"
    PSR_SAYS .ex_not_dict, "third item from NEWOBJ_EX argument tuple must be a dict, not %T"
.bad_list:
    CSTRING rsi, "fourth element of the tuple returned by __reduce__ must be an iterator, not %T"
    mov rdx, [rbp - PSR_LIST]
    jmp .raise
.bad_dict:
    CSTRING rsi, "fifth element of the tuple returned by __reduce__ must be an iterator, not %T"
    mov rdx, [rbp - PSR_DICT]
    jmp .raise
.bad_setter:
    CSTRING rsi, "sixth element of the tuple returned by __reduce__ must be a function, not %T"
    mov rdx, [rbp - PSR_SETTER]
.raise:
    mov rdi, [rel pickling_err_type]
    call exc_format
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_save_reduce

;; ============================================================================
;; pk_new_partial(rdi = (cls, args, kwargs)) -> rax = functools.partial(
;;   cls.__new__, cls, *args, **kwargs), owned
;; Fails: 0
;; ============================================================================
PNP_NEW   equ 8
PNP_ARGS  equ 16
PNP_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL pk_new_partial, PNP_FRAME
    push r12
    mov r12, [rdi + PyTupleObject.ob_item]
    mov rdi, [r12]
    mov rsi, [rel PKN(new)]
    call pk_getattr
    ERR_NULL .done
    mov [rbp - PNP_NEW], rax
    mov rdi, [r12 + 8]
    mov rdi, [rdi + PyTupleObject.ob_size]
    add rdi, 2
    call tuple_new
    mov [rbp - PNP_ARGS], rax
    mov rdi, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - PNP_NEW]
    mov [rdi], rcx
    mov rcx, [r12]
    INCREF rcx
    mov [rdi + 8], rcx
    mov rsi, [r12 + 8]
    mov rcx, [rsi + PyTupleObject.ob_size]
    mov rsi, [rsi + PyTupleObject.ob_item]
.copy:
    dec rcx
    js .call
    mov rdx, [rsi + rcx*8]
    INCREF_V rdx, r8
    mov [rdi + rcx*8 + 16], rdx
    jmp .copy
.call:
    mov rdi, [rel PKS(partial)]
    mov rsi, rax
    mov rdx, [r12 + 16]
    call pk_call_kw             ; err: returned once the arguments are released
    mov rdi, [rbp - PNP_ARGS]
    mov [rbp - PNP_ARGS], rax
    call obj_decref
    mov rax, [rbp - PNP_ARGS]
.done:
    pop r12
    leave
    ret
END_FUNC pk_new_partial

;; ############################################################################
;;                       SAVE
;; ############################################################################

;; ============================================================================
;; pk_save_pers(rbx = the pickler, rdi = an object) -> rax = 1 when it has a
;;   persistent id, which is saved, and 0 when it has none
;; Fails: -1
;; ============================================================================
PSP_ARGS  equ 16                ; the pickler, when it is a method, and obj
PSP_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL pk_save_pers, PSP_FRAME
    push r12
    mov [rbp - PSP_ARGS + 8], rdi
    mov rax, [rbx + PyPickler.pers_self]
    mov [rbp - PSP_ARGS], rax
    lea rsi, [rbp - PSP_ARGS + 8]
    mov edx, 1
    test rax, rax
    jz .call
    sub rsi, 8
    inc edx
.call:
    ; Held: it can give the pickler another one.
    mov rdi, [rbx + PyPickler.pers_func]
    mov r12, rdi
    INCREF_V r12, rax
    call obj_call_n             ; err: seen once the function is released
    xchg r12, rax
    DECREF_V rax, rcx
    test r12, r12
    jz .fail
    IS_NONE r12
    je .none
    cmp dword [rbx + PyPickler.bin], 0
    je .text
    ; The id itself is not asked for an id.
    call pk_boundary
    ERR_M1 .fail_id
    mov rdi, r12
    call pk_save_object
    ERR_M1 .fail_id
    PK_OP OP_BINPERSID
    DECREF_V r12, rcx
.saved:
    mov eax, 1
    pop r12
    leave
    ret
.none:
    xor eax, eax                ; None is immortal
    pop r12
    leave
    ret
.text:
    mov rdi, r12
    call obj_str                ; err: seen once the id is released
    xchg r12, rax
    DECREF_V rax, rcx
    test r12, r12
    jz .fail
    mov rax, [r12 + PyStrObject.ob_size]
    cmp rax, [r12 + PyStrObject.ob_length]
    jne .not_ascii
    PK_OP OP_PERSID
    mov rdi, r12
    call pk_write_str
    PK_OP 10
    mov rdi, r12
    call obj_decref
    jmp .saved
.not_ascii:
    mov rdi, [rel pickling_err_type]
    CSTRING rsi, "persistent IDs in protocol 0 must be ASCII strings"
    call set_exception
.fail_id:
    DECREF_V r12, rcx
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_save_pers

;; ============================================================================
;; pk_boundary(rbx = the pickler) -> rax = 0; a full frame is closed, and sent
;;   to the file when there is one
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL pk_boundary
    mov rax, [rbx + PyPickler.out_len]
    cmp rax, [rbx + PyPickler.frame_lim]
    jb .ok
    call pk_commit
    cmp qword [rbx + PyPickler.write], 0
    je .ok
    call pk_flush               ; err: passed on
    leave
    ret
.ok:
    xor eax, eax
    leave
    ret
END_FUNC pk_boundary

;; ============================================================================
;; pk_save(rbx = the pickler, rdi = a Value the caller holds) -> rax = 0
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL pk_save, 8       ; + 1 push = 16, 16-aligned
    push r12
    mov rax, [rbx + PyPickler.out_len]
    cmp rax, [rbx + PyPickler.frame_lim]
    jae .boundary
    cmp qword [rbx + PyPickler.pers_func], 0
    jne .persistent
.save:
    pop r12
    leave
    jmp pk_save_object
.boundary:
    mov r12, rdi
    call pk_boundary
    ERR_M1 .fail
    mov rdi, r12
    cmp qword [rbx + PyPickler.pers_func], 0
    je .save
.persistent:
    mov r12, rdi
    call pk_save_pers           ; err: passed on
    test rax, rax
    mov rdi, r12
    jz .save
    js .fail
    xor eax, eax
    pop r12
    leave
    ret
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_save

;; ============================================================================
;; pk_save_object(rbx = the pickler, rdi = a Value the caller holds) -> rax = 0
;; Fails: -1
;;
;; pk_save once there is no persistent id.
;; ============================================================================
PSO_VALUE equ 8                 ; what reduction gave, owned or 0
PSO_FN    equ 16
PSO_ARG   equ 24
PSO_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL pk_save_object, PSO_FRAME
    push r12
    V_IS_INT rdi, rax
    jae .small_int
    V_TEST_PTR rdi, rax
    ja .float
    mov rax, [rdi + PyObject.ob_type]
    CMP_SYM rax, none_type
    je .none
    CMP_SYM rdi, bool_true
    je .true
    CMP_SYM rdi, bool_false
    je .false
    CMP_SYM rax, int_type
    je .int
    CMP_SYM rax, float_type
    je .float

    mov r12, rdi
    call pk_memo_find
    cmp rax, -1
    jne .seen
    mov rax, [r12 + PyObject.ob_type]
    mov rdi, r12
    CMP_SYM rax, str_type
    je .str
    CMP_SYM rax, bytes_type
    je .bytes

    PK_DEEPER .too_deep
    CMP_SYM rax, dict_type
    je .dict
    CMP_SYM rax, tuple_type
    je .tuple
    CMP_SYM rax, list_type
    je .list
    CMP_SYM rax, set_type
    je .set
    CMP_SYM rax, frozenset_type
    je .frozenset
    CMP_SYM rax, bytearray_type
    je .bytearray
    CMP_SYM rax, picklebuf_type
    je .picklebuf

    mov qword [rbp - PSO_VALUE], 0
    cmp qword [rbx + PyPickler.reducer_override], 0
    jne .override
.not_overridden:
    mov rax, [r12 + PyObject.ob_type]
    CMP_SYM rax, type_type
    je .type
    CMP_SYM rax, func_type
    je .function
    call pk_reducer
    ERR_PENDING .fail
    test rax, rax
    jnz .call_reducer
    mov rdi, [r12 + PyObject.ob_type]
    lea rsi, [rel type_type]
    call type_is_subtype
    test eax, eax
    jnz .function

    mov rdi, r12
    mov rsi, [rel PKN(reduce_ex)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .reduce_method
    mov [rbp - PSO_FN], rax
    mov edi, [rbx + PyPickler.proto]
    call val_from_i64
    mov [rbp - PSO_ARG], rax
    mov edx, 1
    jmp .call
.reduce_method:
    mov rdi, r12
    mov rsi, [rel PKN(reduce)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .no_way
    mov [rbp - PSO_FN], rax
    xor edx, edx
    jmp .call
.call_reducer:
    mov [rbp - PSO_FN], rax
    mov [rbp - PSO_ARG], r12
    mov edx, 1
.call:
    mov rdi, [rbp - PSO_FN]
    lea rsi, [rbp - PSO_ARG]
    call obj_call_n             ; err: seen once the function is released
    mov [rbp - PSO_VALUE], rax
    mov rdi, [rbp - PSO_FN]
    DECREF_V rdi, rcx
    cmp qword [rbp - PSO_VALUE], 0
    je .fail

.reduced:
    mov rsi, [rbp - PSO_VALUE]
    V_TEST_PTR rsi, rax
    ja .not_tuple
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .not_a_name
    mov rdi, r12
    call pk_save_global         ; err: returned once the name is released
    jmp .reduction_done
.not_a_name:
    REQUIRE_TUPLE_TYPE rax, rcx, .not_tuple
    mov rdi, r12
    call pk_save_reduce         ; err: returned once the tuple is released
.reduction_done:
    mov r12, rax
    mov rdi, [rbp - PSO_VALUE]
    DECREF_V rdi, rcx
    mov rax, r12
.shallower:
    PK_SHALLOWER
    pop r12
    leave
    ret

.override:
    mov rdi, [rbx + PyPickler.reducer_override]
    mov rsi, r12
    call pk_call1
    ERR_NULL .fail
    mov [rbp - PSO_VALUE], rax
    CMP_SYM rax, notimpl_singleton
    jne .reduced
    mov qword [rbp - PSO_VALUE], 0
    jmp .not_overridden

.not_tuple:
    mov rdi, [rel pickling_err_type]
    CSTRING rsi, "__reduce__ must return a string or tuple"
    call set_exception
    mov rdi, [rbp - PSO_VALUE]
    DECREF_V rdi, rcx
    jmp .fail
.no_way:
    mov rdi, [rel pickling_err_type]
    CSTRING rsi, "can't pickle '%T' object: %R"
    mov rdx, r12
    mov rcx, r12
    call exc_format
.fail:
    mov rax, -1
    jmp .shallower

.small_int:
    mov rax, rdi
    V_TO_I64 rax
    movsxd rcx, eax
    cmp rcx, rax
    jne .int
    mov rdi, rax
    pop r12
    leave
    jmp pk_save_i32
.int:
    pop r12
    leave
    jmp pk_save_int
.float:
    pop r12
    leave
    jmp pk_save_float
.none:
    mov edi, OP_NONE
    jmp .one_op
.true:
    mov edi, OP_NEWTRUE
    CSTRING rsi, `I01\n`
    jmp .bool
.false:
    mov edi, OP_NEWFALSE
    CSTRING rsi, `I00\n`
.bool:
    cmp dword [rbx + PyPickler.proto], 2
    jge .one_op
    mov edx, 4
    call pk_write
    xor eax, eax
    pop r12
    leave
    ret
.one_op:
    call pk_op
    xor eax, eax
    pop r12
    leave
    ret

.seen:
    mov rdi, rax
    call pk_memo_get
    xor eax, eax
    pop r12
    leave
    ret
.str:
    pop r12
    leave
    jmp pk_save_str
.bytes:
    pop r12
    leave
    jmp pk_save_bytes
%macro PSO_KIND 2               ; %1 = label, %2 = function
%1:
    call %2                     ; err: returned as it is
    jmp .shallower
%endmacro
    PSO_KIND .dict, pk_save_dict
    PSO_KIND .tuple, pk_save_tuple
    PSO_KIND .list, pk_save_list
    PSO_KIND .set, pk_save_set
    PSO_KIND .frozenset, pk_save_frozenset
    PSO_KIND .bytearray, pk_save_bytearray
    PSO_KIND .picklebuf, pk_save_picklebuf
.type:
    mov rdi, r12
    call pk_save_type           ; err: returned as it is
    jmp .shallower
.function:
    mov rdi, r12
    xor esi, esi
    call pk_save_global         ; err: returned as it is
    jmp .shallower
.too_deep:
    call pk_too_deep
    pop r12
    leave
    ret
END_FUNC pk_save_object

;; pk_reducer(rbx = the pickler, r12 = an object) -> rax = the function the
;;   dispatch table has for its type, owned, or 0
;; Fails: 0?
DEF_FUNC_LOCAL pk_reducer
    mov rdi, [rbx + PyPickler.dispatch_table]
    mov rsi, [r12 + PyObject.ob_type]
    test rdi, rdi
    jz .copyreg
    leave
    jmp pk_get_item_absent_ok
.copyreg:
    mov rdi, [rel PKS(dispatch_table)]
    leave
    jmp dict_get
END_FUNC pk_reducer

;; ============================================================================
;; pk_dump(rbx = the pickler, rdi = an object) -> rax = 0; its pickle is in the
;;   output, and nothing has been sent to the file that did not have to be
;; Fails: -1
;; ============================================================================
PKD_OBJ   equ 8
PKD_RET   equ 16
PKD_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC pk_dump, PKD_FRAME
    mov [rbp - PKD_OBJ], rdi
    ; Asked for at each dump, because a subclass sets it on the instance.
    extern pickler_type
    xor eax, eax
    IS_OBJ_TYPE rbx, pickler_type
    je .override
    mov rdi, rbx
    mov rsi, [rel PKN(reducer_override)]
    call obj_getattr_opt
    ERR_PENDING .fail
.override:
    xchg rax, [rbx + PyPickler.reducer_override]
    XDECREF_V rax, rcx
    cmp dword [rbx + PyPickler.proto], 2
    jl .save
    PK_OP OP_PROTO
    mov edi, [rbx + PyPickler.proto]
    call pk_op
    cmp dword [rbx + PyPickler.proto], 4
    jl .save
    mov dword [rbx + PyPickler.framing], 1
    mov qword [rbx + PyPickler.out_lim], 0
.save:
    mov rdi, [rbp - PKD_OBJ]
    call pk_save
    ERR_M1 .fail
    PK_OP OP_STOP
    call pk_commit
    xor eax, eax
    jmp .done
.fail:
    mov rax, -1
.done:
    mov [rbp - PKD_RET], rax
    mov dword [rbx + PyPickler.framing], 0
    ; A method of the pickler itself, whose memo holds everything it saved.
    xor eax, eax
    xchg rax, [rbx + PyPickler.reducer_override]
    XDECREF_V rax, rcx
    mov rax, [rbp - PKD_RET]
    leave
    ret
END_FUNC pk_dump

section .rodata
pk_hex: db "0123456789abcdef"
