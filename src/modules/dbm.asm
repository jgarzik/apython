; dbm.asm - the native `_dbm` (ndbm) module over libgdbm_compat.
;
; Implements CPython's Modules/_dbmmodule.c directly in x86-64 assembly:
;   - `_dbm.open(filename, flags='r', mode=0o666)` -> `_dbm.dbm`
;   - `_dbm.error` (subclass of OSError)
;   - `_dbm.library` ("GNU gdbm")
;   - `_dbm.dbm` type (disallows direct instantiation; mapping, contains,
;     bool, len, close, keys, get, setdefault, __enter__, __exit__)
;
; Memory ownership note for libgdbm_compat's ndbm API:
; Unlike libgdbm's gdbm_fetch/gdbm_firstkey/gdbm_nextkey, dbm_fetch and
; dbm_firstkey/dbm_nextkey return pointers into buffers owned by the DBM*
; struct (`_dbm_fetch_val` / `_dbm_memory`).  Callers MUST NOT free() them,
; and must copy their contents into Python bytes while holding OBJ_LOCK so
; another thread cannot overwrite the buffer before the copy completes.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "gil.inc"
%include "sync.inc"
%include "posixpath.inc"

ASM_INIT

; --- runtime / allocator / objects ---
extern ap_free
extern ap_malloc
extern ap_strlen
extern _bytes_decode_impl
extern add_method_to_dict_checked
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern bytes_from_data
extern bytes_type
extern dict_new
extern dict_set_str
extern exc_OSError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_install
extern gil_drop
extern gil_take
extern gil_threaded
extern int_fits_i64
extern int_from_i64
extern int_is_integer
extern list_append
extern list_new
extern module_new
extern none_singleton
extern obj_as_index
extern obj_dealloc
extern obj_decref
extern oserror_new
extern posix_path_arg
extern set_exception
extern set_key_error
extern str_from_cstr_heap
extern str_type
extern tuple_new
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type

; --- libc / libgdbm_compat ---
extern __errno_location
extern strerror
extern dbm_open
extern dbm_close
extern dbm_fetch
extern dbm_store
extern dbm_delete
extern dbm_firstkey
extern dbm_nextkey
extern dbm_error
extern dbm_clearerr

; NDBM constants from <gdbm-ndbm.h>
DBM_INSERT  equ 0
DBM_REPLACE equ 1
DBM_INT_MAX equ 0x7FFFFFFF

; PyDbmObject layout (48 bytes, non-GC)
struc PyDbmObject
    .ob_ref_local:  resd 1  ; +0
    .ob_ref_shared: resd 1  ; +4
    .ob_tid:        resd 1  ; +8
    .ob_mutex:      resd 1  ; +12
    .ob_type:       resq 1  ; +16
    .di_flags:      resq 1  ; +24  O_* flags passed to dbm_open
    .di_size:       resq 1  ; +32  cached entry count, -1 = unknown
    .di_dbm:        resq 1  ; +40  DBM* handle, 0 = closed
endstruc

section .bss
alignb 8
dbm_error_type: resq 1

section .text

;; ============================================================================
;; dbm_str_from_locale(rdi = const char *) -> rax = owned PyStrObject*, or 0
;; Decodes a C string into str (fast ASCII path; UTF-8 + surrogateescape for
;; non-ASCII).
;; Fails: 0
;; ============================================================================
DSL_CSTR  equ 8
DSL_A0    equ 16
DSL_A1    equ 24
DSL_A2    equ 32
DSL_RES   equ 40
DSL_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dbm_str_from_locale, DSL_FRAME
    mov [rbp - DSL_CSTR], rdi
    xor ecx, ecx
    xor edx, edx
.scan:
    movzx eax, byte [rdi + rcx]
    test al, al
    jz .scan_done
    or edx, eax
    inc rcx
    jmp .scan
.scan_done:
    test edx, 0x80
    jnz .non_ascii
    call str_from_cstr_heap
    leave
    ret

.non_ascii:
    mov rsi, rcx
    call bytes_from_data
    test rax, rax
    jz .fail
    mov [rbp - DSL_A2], rax             ; arr[0] at lowest addr

    lea rdi, [rel db_s_utf8]
    call str_from_cstr_heap
    mov [rbp - DSL_A1], rax             ; arr[1]

    lea rdi, [rel db_s_surrogateescape]
    call str_from_cstr_heap
    mov [rbp - DSL_A0], rax             ; arr[2]

    lea rdi, [rbp - DSL_A2]
    mov esi, 3
    call _bytes_decode_impl             ; err: returned after releasing temp args
    mov [rbp - DSL_RES], rax

    mov rdi, [rbp - DSL_A2]
    call obj_decref
    mov rdi, [rbp - DSL_A1]
    call obj_decref
    mov rdi, [rbp - DSL_A0]
    call obj_decref

    mov rax, [rbp - DSL_RES]
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_str_from_locale

;; ============================================================================
;; dbm_set_closed() -> rax = 0, _dbm.error pending
;; ============================================================================
DEF_FUNC_LOCAL dbm_set_closed
    mov rdi, [rel dbm_error_type]
    lea rsi, [rel db_err_closed]
    call set_exception
    leave
    ret
END_FUNC dbm_set_closed

;; ============================================================================
;; dbm_set_from_errno(edi = errno_val, rsi = filename_str or 0) -> rax = 0
;; Raises _dbm.error(errno, strerror(errno)[, filename]) via oserror_new.
;; ============================================================================
DSE_A0    equ 32                        ; arr[0] = errno (at rbp - 32)
DSE_A1    equ 24                        ; arr[1] = strerror (at rbp - 24)
DSE_A2    equ 16                        ; arr[2] = filename (at rbp - 16)
DSE_NARGS equ 40
DSE_ERRNO equ 48
DSE_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dbm_set_from_errno, DSE_FRAME
    mov [rbp - DSE_ERRNO], rdi
    mov [rbp - DSE_A2], rsi
    mov qword [rbp - DSE_NARGS], 2
    test rsi, rsi
    jz .no_fn
    mov qword [rbp - DSE_NARGS], 3
.no_fn:
    movsxd rdi, dword [rbp - DSE_ERRNO]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - DSE_A0], rax

    mov edi, dword [rbp - DSE_ERRNO]
    call strerror wrt ..plt
    mov rdi, rax
    call dbm_str_from_locale
    ERR_NULL .cleanup_a0
    mov [rbp - DSE_A1], rax

    mov rdi, [rel dbm_error_type]
    lea rsi, [rbp - DSE_A0]
    mov rdx, [rbp - DSE_NARGS]
    call oserror_new
    test rax, rax
    jz .cleanup_both
    mov rdi, rax
    call exc_install

.cleanup_both:
    mov rdi, [rbp - DSE_A1]
    call obj_decref
.cleanup_a0:
    mov rax, [rbp - DSE_A0]
    DECREF_V rax, rcx
    xor eax, eax
    leave
    ret
END_FUNC dbm_set_from_errno

;; ============================================================================
;; dbm_parse_datum(rdi = Value, rsi = failmsg cstr or 0)
;;   -> rax = non-NULL data ptr, rdx = length (int32 range), or rax = 0 on err
;; Fails: 0
;; ============================================================================
DPD_MSG   equ 8
DPD_FRAME equ 8                         ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL dbm_parse_datum, DPD_FRAME
    push rbx
    mov [rbp - DPD_MSG], rsi
    V_TEST_PTR rdi, rax
    ja .bad_type
    test rdi, rdi
    jz .bad_type

    mov rbx, rdi
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .is_str

    ; Accept bytes and bytes subclasses only (matches CPython's s# / robuffer)
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .is_bytes
    mov rdi, rax
    lea rsi, [rel bytes_type]
    call type_is_subtype
    test eax, eax
    jz .bad_type
.is_bytes:
    lea rax, [rbx + PyBytesObject.data]
    mov rdx, [rbx + PyBytesObject.ob_size]
    jmp .check_len

.is_str:
    lea rax, [rbx + PyStrObject.data]
    mov rdx, [rbx + PyStrObject.ob_size]

.check_len:
    cmp rdx, DBM_INT_MAX
    ja .overflow
    test rax, rax
    jnz .ok
    lea rax, [rel db_empty_cstr]
.ok:
    pop rbx
    leave
    ret

.overflow:
    FAIL exc_OverflowError_type, "size does not fit in an int", .fail
.bad_type:
    mov rsi, [rbp - DPD_MSG]
    test rsi, rsi
    jnz .custom_msg
    lea rsi, [rel db_err_datum_default]
.custom_msg:
    lea rdi, [rel exc_TypeError_type]
    call set_exception
.fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC dbm_parse_datum

;; ============================================================================
;; dbm_dealloc(rdi = PyDbmObject*) -> void
;; ============================================================================
DDA_SELF  equ 8
DDA_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL dbm_dealloc, DDA_FRAME
    mov [rbp - DDA_SELF], rdi
    mov rdi, [rdi + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .free_obj
    call dbm_close wrt ..plt
.free_obj:
    mov rdi, [rbp - DDA_SELF]
    call ap_free
    leave
    ret
END_FUNC dbm_dealloc

;; ============================================================================
;; dbm_length(rdi = PyDbmObject*) -> rax = count, or -1 on error
;; mp_length slot.
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL dbm_length               ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rax, [rbx + PyDbmObject.di_size]
    test rax, rax
    jns .have_size

    xor r12d, r12d
    call dbm_firstkey wrt ..plt         ; rax = dptr, edx = dsize (owned by DBM)
.count_loop:
    test rax, rax
    jz .count_done
    inc r12
    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_nextkey wrt ..plt
    jmp .count_loop

.count_done:
    mov [rbx + PyDbmObject.di_size], r12
    mov rax, r12
.have_size:
    OBJ_UNLOCK rbx
    pop r12
    pop rbx
    leave
    ret

.closed:
    OBJ_UNLOCK rbx
    call dbm_set_closed
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC dbm_length

;; ============================================================================
;; dbm_bool(rdi = PyDbmObject*) -> eax = 0/1, or -1 on error
;; nb_bool slot.
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL dbm_bool, 8              ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rax, [rbx + PyDbmObject.di_size]
    test rax, rax
    jg .ret_true
    je .ret_false

    call dbm_firstkey wrt ..plt
    test rax, rax
    jz .is_empty
    OBJ_UNLOCK rbx
    mov eax, 1
    pop rbx
    leave
    ret

.is_empty:
    mov qword [rbx + PyDbmObject.di_size], 0
.ret_false:
    OBJ_UNLOCK rbx
    xor eax, eax
    pop rbx
    leave
    ret

.ret_true:
    OBJ_UNLOCK rbx
    mov eax, 1
    pop rbx
    leave
    ret

.closed:
    OBJ_UNLOCK rbx
    call dbm_set_closed
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dbm_bool

;; ============================================================================
;; dbm_subscript(rdi = PyDbmObject*, rsi = key Value) -> rax = bytes, or 0
;; mp_subscript slot.
;; Fails: 0
;; ============================================================================
DSUB_KEY   equ 8
DSUB_KPTR  equ 16
DSUB_KLEN  equ 24
DSUB_DPTR  equ 32
DSUB_DSIZE equ 40
DSUB_RES   equ 48
DSUB_FRAME equ 56                       ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL dbm_subscript, DSUB_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DSUB_KEY], rsi

    mov rdi, rsi
    xor esi, esi
    call dbm_parse_datum
    ERR_NULL .fail
    mov [rbp - DSUB_KPTR], rax
    mov [rbp - DSUB_KLEN], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rsi, [rbp - DSUB_KPTR]
    mov edx, dword [rbp - DSUB_KLEN]
    call dbm_fetch wrt ..plt            ; rax = dptr (owned by DBM), edx = dsize
    mov [rbp - DSUB_DPTR], rax
    mov edx, edx
    mov [rbp - DSUB_DSIZE], rdx
    test rax, rax
    jz .not_found_locked

    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_error wrt ..plt
    test eax, eax
    jnz .dbm_err_locked

    ; Copy into Python bytes BEFORE releasing OBJ_LOCK
    mov rdi, [rbp - DSUB_DPTR]
    mov rsi, [rbp - DSUB_DSIZE]
    call bytes_from_data
    mov [rbp - DSUB_RES], rax
    OBJ_UNLOCK rbx
    mov rax, [rbp - DSUB_RES]
    pop rbx
    leave
    ret

.not_found_locked:
    OBJ_UNLOCK rbx
    mov rdi, [rbp - DSUB_KEY]
    call set_key_error
    jmp .fail

.dbm_err_locked:
    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_clearerr wrt ..plt
    OBJ_UNLOCK rbx
    mov rdi, [rel dbm_error_type]
    lea rsi, [rel db_empty_cstr]
    call set_exception
    jmp .fail

.closed:
    OBJ_UNLOCK rbx
    call dbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dbm_subscript

;; ============================================================================
;; dbm_ass_sub(rdi = PyDbmObject*, rsi = key Value, rdx = val Value or 0)
;;   -> eax = 0 on success, -1 on error
;; mp_ass_subscript slot.
;; Fails: -1
;; ============================================================================
DAS_KEY   equ 8
DAS_VAL   equ 16
DAS_KPTR  equ 24
DAS_KLEN  equ 32
DAS_VPTR  equ 40
DAS_VLEN  equ 48
DAS_FRAME equ 56                        ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL dbm_ass_sub, DAS_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DAS_KEY], rsi
    mov [rbp - DAS_VAL], rdx

    mov rdi, rsi
    lea rsi, [rel db_err_keys_only]
    call dbm_parse_datum
    ERR_NULL .fail
    mov [rbp - DAS_KPTR], rax
    mov [rbp - DAS_KLEN], rdx

    OBJ_LOCK rbx
    cmp qword [rbx + PyDbmObject.di_dbm], 0
    jz .closed
    mov qword [rbx + PyDbmObject.di_size], -1

    cmp qword [rbp - DAS_VAL], 0
    jz .do_delete

    OBJ_UNLOCK rbx
    mov rdi, [rbp - DAS_VAL]
    lea rsi, [rel db_err_vals_only]
    call dbm_parse_datum
    ERR_NULL .fail
    mov [rbp - DAS_VPTR], rax
    mov [rbp - DAS_VLEN], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov qword [rbx + PyDbmObject.di_size], -1

    mov rsi, [rbp - DAS_KPTR]
    mov edx, dword [rbp - DAS_KLEN]
    mov rcx, [rbp - DAS_VPTR]
    mov r8d, dword [rbp - DAS_VLEN]
    mov r9d, DBM_REPLACE
    call dbm_store wrt ..plt
    test eax, eax
    js .store_err
    jmp .check_err

.do_delete:
    mov rdi, [rbx + PyDbmObject.di_dbm]
    mov rsi, [rbp - DAS_KPTR]
    mov edx, dword [rbp - DAS_KLEN]
    call dbm_delete wrt ..plt
    test eax, eax
    js .del_err

.check_err:
    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_error wrt ..plt
    test eax, eax
    jnz .dbm_err_locked
    OBJ_UNLOCK rbx
    xor eax, eax
    pop rbx
    leave
    ret

.store_err:
    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_clearerr wrt ..plt
    OBJ_UNLOCK rbx
    mov rdi, [rel dbm_error_type]
    lea rsi, [rel db_err_cannot_add]
    call set_exception
    jmp .fail

.del_err:
    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_clearerr wrt ..plt
    mov rax, [rbx + PyDbmObject.di_flags]
    OBJ_UNLOCK rbx
    test rax, O_RDWR
    jz .del_ro
    mov rdi, [rbp - DAS_KEY]
    call set_key_error
    jmp .fail
.del_ro:
    mov rdi, [rel dbm_error_type]
    lea rsi, [rel db_err_cannot_del]
    call set_exception
    jmp .fail

.dbm_err_locked:
    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_clearerr wrt ..plt
    OBJ_UNLOCK rbx
    mov rdi, [rel dbm_error_type]
    lea rsi, [rel db_empty_cstr]
    call set_exception
    jmp .fail

.closed:
    OBJ_UNLOCK rbx
    call dbm_set_closed
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dbm_ass_sub

;; ============================================================================
;; dbm_contains(rdi = PyDbmObject*, rsi = key Value) -> eax = 0/1, or -1
;; sq_contains slot.  Accepts str or bytes (or subclasses) only.
;; Fails: -1
;; ============================================================================
DCON_KPTR  equ 8
DCON_KLEN  equ 16
DCON_FRAME equ 24                       ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dbm_contains, DCON_FRAME
    push rbx
    mov rbx, rdi

    cmp qword [rbx + PyDbmObject.di_dbm], 0
    jz .closed_unlocked

    V_TEST_PTR rsi, rax
    ja .bad_key
    test rsi, rsi
    jz .bad_key

    mov rdi, rsi
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .is_str
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .is_bytes
    push rdi
    sub rsp, 8
    mov rdi, rax
    lea rsi, [rel bytes_type]
    call type_is_subtype
    add rsp, 8
    pop rdi
    test eax, eax
    jnz .is_bytes
    jmp .bad_key

.is_str:
    lea rax, [rdi + PyStrObject.data]
    mov rdx, [rdi + PyStrObject.ob_size]
    jmp .do_fetch

.is_bytes:
    lea rax, [rdi + PyBytesObject.data]
    mov rdx, [rdi + PyBytesObject.ob_size]

.do_fetch:
    cmp rdx, DBM_INT_MAX
    ja .overflow
    mov [rbp - DCON_KPTR], rax
    mov [rbp - DCON_KLEN], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rsi, [rbp - DCON_KPTR]
    mov edx, dword [rbp - DCON_KLEN]
    call dbm_fetch wrt ..plt
    test rax, rax
    setnz al
    movzx eax, al
    push rax
    sub rsp, 8
    OBJ_UNLOCK rbx
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret

.overflow:
    FAIL exc_OverflowError_type, "size does not fit in an int", .fail
.bad_key:
    FAIL exc_TypeError_type, "dbm key must be bytes or string", .fail
.closed:
    OBJ_UNLOCK rbx
.closed_unlocked:
    call dbm_set_closed
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dbm_contains

;; ============================================================================
;; dbm_m_close(rdi = args, rsi = nargs) -> None
;; ============================================================================
DCL_DBM   equ 8
DCL_FRAME equ 8                         ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL dbm_m_close, DCL_FRAME
    push rbx
    NO_KEYWORDS_RET "close() takes no keyword arguments", .fail
    mov rbx, [rdi]
    OBJ_LOCK rbx
    mov rax, [rbx + PyDbmObject.di_dbm]
    mov qword [rbx + PyDbmObject.di_dbm], 0
    mov [rbp - DCL_DBM], rax
    OBJ_UNLOCK rbx

    mov rdi, [rbp - DCL_DBM]
    test rdi, rdi
    jz .done
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - DCL_DBM]
    call dbm_close wrt ..plt
    ALLOW_THREADS_END
.done:
    LOAD_NONE rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dbm_m_close

;; ============================================================================
;; dbm_m_keys(rdi = args, rsi = nargs) -> list[bytes]
;; ============================================================================
DK_LIST   equ 8
DK_ITEM   equ 16
DK_FRAME  equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dbm_m_keys, DK_FRAME
    push rbx
    NO_KEYWORDS_RET "keys() takes no keyword arguments", .fail
    mov rbx, [rdi]

    ; Check closed before allocating list
    OBJ_LOCK rbx
    cmp qword [rbx + PyDbmObject.di_dbm], 0
    jz .closed
    OBJ_UNLOCK rbx

    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - DK_LIST], rax

    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed_with_list

    call dbm_firstkey wrt ..plt
.loop:
    test rax, rax
    jz .done
    mov rdi, rax
    mov esi, edx                        ; zero-extend 32-bit dsize
    call bytes_from_data
    test rax, rax
    jz .fail_locked
    mov [rbp - DK_ITEM], rax

    mov rdi, [rbp - DK_LIST]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_item_locked
    ; Safe: list_append INCREF'd item so refcnt >= 2, DECREF won't hit 0
    mov rdi, [rbp - DK_ITEM]
    call obj_decref

    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_nextkey wrt ..plt
    jmp .loop

.done:
    OBJ_UNLOCK rbx
    mov rax, [rbp - DK_LIST]
    pop rbx
    leave
    ret

.fail_item_locked:
    OBJ_UNLOCK rbx
    mov rdi, [rbp - DK_ITEM]
    call obj_decref
    mov rdi, [rbp - DK_LIST]
    call obj_decref
    jmp .fail

.fail_locked:
    OBJ_UNLOCK rbx
    mov rdi, [rbp - DK_LIST]
    call obj_decref
    jmp .fail

.closed_with_list:
    OBJ_UNLOCK rbx
    mov rdi, [rbp - DK_LIST]
    call obj_decref
    call dbm_set_closed
    jmp .fail

.closed:
    OBJ_UNLOCK rbx
    call dbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dbm_m_keys

;; ============================================================================
;; dbm_m_get(rdi = args, rsi = nargs) -> bytes | default
;; get(key, default=None)
;; ============================================================================
DGET_DEF   equ 8
DGET_KPTR  equ 16
DGET_KLEN  equ 24
DGET_RES   equ 32
DGET_FRAME equ 40                       ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL dbm_m_get, DGET_FRAME
    push rbx
    NO_KEYWORDS_RET "get() takes no keyword arguments", .fail
    mov rbx, [rdi]
    lea rax, [rel none_singleton]
    cmp rsi, 3
    jl .have_def
    mov rax, [rdi + 16]
.have_def:
    mov [rbp - DGET_DEF], rax

    mov rdi, [rdi + 8]
    xor esi, esi
    call dbm_parse_datum
    ERR_NULL .fail
    mov [rbp - DGET_KPTR], rax
    mov [rbp - DGET_KLEN], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rsi, [rbp - DGET_KPTR]
    mov edx, dword [rbp - DGET_KLEN]
    call dbm_fetch wrt ..plt
    test rax, rax
    jz .miss
    mov rdi, rax
    mov esi, edx
    call bytes_from_data
    mov [rbp - DGET_RES], rax
    OBJ_UNLOCK rbx
    mov rax, [rbp - DGET_RES]
    pop rbx
    leave
    ret

.miss:
    OBJ_UNLOCK rbx
    mov rax, [rbp - DGET_DEF]
    INCREF_V rax, rcx
    pop rbx
    leave
    ret

.closed:
    OBJ_UNLOCK rbx
    call dbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dbm_m_get

;; ============================================================================
;; dbm_m_setdefault(rdi = args, rsi = nargs) -> bytes | default
;; setdefault(key, default=b'')
;; ============================================================================
DSD_NARGS equ 8
DSD_DEF   equ 16
DSD_KPTR  equ 24
DSD_KLEN  equ 32
DSD_VPTR  equ 40
DSD_VLEN  equ 48
DSD_RES   equ 56
DSD_FRAME equ 56                        ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL dbm_m_setdefault, DSD_FRAME
    push rbx
    NO_KEYWORDS_RET "setdefault() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov [rbp - DSD_NARGS], rsi
    xor eax, eax
    cmp rsi, 3
    jl .no_def_arg
    mov rax, [rdi + 16]
.no_def_arg:
    mov [rbp - DSD_DEF], rax

    mov rdi, [rdi + 8]
    xor esi, esi
    call dbm_parse_datum
    ERR_NULL .fail
    mov [rbp - DSD_KPTR], rax
    mov [rbp - DSD_KLEN], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rsi, [rbp - DSD_KPTR]
    mov edx, dword [rbp - DSD_KLEN]
    call dbm_fetch wrt ..plt
    test rax, rax
    jz .insert_default
    mov rdi, rax
    mov esi, edx
    call bytes_from_data
    mov [rbp - DSD_RES], rax
    OBJ_UNLOCK rbx
    mov rax, [rbp - DSD_RES]
    pop rbx
    leave
    ret

.insert_default:
    OBJ_UNLOCK rbx
    mov rdi, [rbp - DSD_DEF]
    test rdi, rdi
    jnz .parse_user_def
    ; Default omitted -> allocate b''
    lea rdi, [rel db_empty_cstr]
    xor esi, esi
    call bytes_from_data
    test rax, rax
    jz .fail
    mov [rbp - DSD_RES], rax
    lea rax, [rel db_empty_cstr]
    mov [rbp - DSD_VPTR], rax
    mov qword [rbp - DSD_VLEN], 0
    jmp .do_store

.parse_user_def:
    lea rsi, [rel db_err_vals_only]
    call dbm_parse_datum
    ERR_NULL .fail
    mov [rbp - DSD_VPTR], rax
    mov [rbp - DSD_VLEN], rdx
    mov rax, [rbp - DSD_DEF]
    INCREF_V rax, rcx
    mov [rbp - DSD_RES], rax

.do_store:
    OBJ_LOCK rbx
    mov rdi, [rbx + PyDbmObject.di_dbm]
    test rdi, rdi
    jz .closed_with_res
    mov qword [rbx + PyDbmObject.di_size], -1
    mov rsi, [rbp - DSD_KPTR]
    mov edx, dword [rbp - DSD_KLEN]
    mov rcx, [rbp - DSD_VPTR]
    mov r8d, dword [rbp - DSD_VLEN]
    mov r9d, DBM_INSERT
    call dbm_store wrt ..plt
    test eax, eax
    js .store_err
    OBJ_UNLOCK rbx
    mov rax, [rbp - DSD_RES]
    pop rbx
    leave
    ret

.store_err:
    mov rdi, [rbx + PyDbmObject.di_dbm]
    call dbm_clearerr wrt ..plt
    OBJ_UNLOCK rbx
    mov rax, [rbp - DSD_RES]
    DECREF_V rax, rcx
    mov rdi, [rel dbm_error_type]
    lea rsi, [rel db_err_cannot_add]
    call set_exception
    jmp .fail

.closed_with_res:
    OBJ_UNLOCK rbx
    mov rax, [rbp - DSD_RES]
    DECREF_V rax, rcx
    call dbm_set_closed
    jmp .fail

.closed:
    OBJ_UNLOCK rbx
    call dbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dbm_m_setdefault

;; ============================================================================
;; dbm_m_enter(rdi = args, rsi = nargs) -> self
;; ============================================================================
DEF_FUNC_LOCAL dbm_m_enter
    NO_KEYWORDS_RET "__enter__() takes no keyword arguments", .fail
    mov rax, [rdi]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_m_enter

;; ============================================================================
;; dbm_m_exit(rdi = args, rsi = nargs) -> None
;; ============================================================================
DEF_FUNC_LOCAL dbm_m_exit
    NO_KEYWORDS_RET "__exit__() takes no keyword arguments", .fail
    mov esi, 1
    call dbm_m_close                    ; err: propagated directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_m_exit

;; ============================================================================
;; dbm_m_len(rdi = args, rsi = nargs) -> int Value or 0
;; ============================================================================
DEF_FUNC_LOCAL dbm_m_len
    NO_KEYWORDS_RET "__len__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call dbm_length
    ERR_M1 .fail
    mov rdi, rax
    call int_from_i64
    V_PACK rax, rdx
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_m_len

;; ============================================================================
;; dbm_m_bool(rdi = args, rsi = nargs) -> bool or 0
;; ============================================================================
DEF_FUNC_LOCAL dbm_m_bool
    NO_KEYWORDS_RET "__bool__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call dbm_bool
    ERR_M1 .fail
    test eax, eax
    jnz .ret_true
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.ret_true:
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_m_bool

;; ============================================================================
;; dbm_m_contains(rdi = args, rsi = nargs) -> bool or 0
;; ============================================================================
DEF_FUNC_LOCAL dbm_m_contains
    NO_KEYWORDS_RET "__contains__() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call dbm_contains
    ERR_M1 .fail
    test eax, eax
    jnz .ret_true
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.ret_true:
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_m_contains

;; ============================================================================
;; dbm_m_getitem(rdi = args, rsi = nargs) -> bytes or 0
;; ============================================================================
DEF_FUNC_LOCAL dbm_m_getitem
    NO_KEYWORDS_RET "__getitem__() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call dbm_subscript
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_m_getitem

;; ============================================================================
;; dbm_m_setitem(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
DEF_FUNC_LOCAL dbm_m_setitem
    NO_KEYWORDS_RET "__setitem__() takes no keyword arguments", .fail
    mov rdx, [rdi + 16]
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call dbm_ass_sub
    ERR_M1 .fail
    LOAD_NONE rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_m_setitem

;; ============================================================================
;; dbm_m_delitem(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
DEF_FUNC_LOCAL dbm_m_delitem
    NO_KEYWORDS_RET "__delitem__() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    xor edx, edx
    call dbm_ass_sub
    ERR_M1 .fail
    LOAD_NONE rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC dbm_m_delitem

;; ============================================================================
;; dbm_open_fn(rdi = args, rsi = nargs) -> PyDbmObject* or 0
;; _dbm.open(filename, flags='r', mode=0o666)
;; ============================================================================
DOP_ARGS   equ 8
DOP_NARGS  equ 16
DOP_IFLAGS equ 24
DOP_MODE   equ 32
DOP_PATH   equ 40
DOP_POWN   equ 48
DOP_DBM    equ 56
DOP_ERRNO  equ 64
DOP_FSTR   equ 72
DOP_FRAME  equ 72                       ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL dbm_open_fn, DOP_FRAME
    push rbx
    NO_KEYWORDS_RET "open() takes no keyword arguments", .fail
    mov [rbp - DOP_ARGS], rdi
    mov [rbp - DOP_NARGS], rsi
    mov qword [rbp - DOP_POWN], 0
    mov qword [rbp - DOP_IFLAGS], O_RDONLY
    mov qword [rbp - DOP_MODE], 0o666

    ; Optional arg 2: flags ('r', 'w', 'rw', 'c', 'n')
    cmp rsi, 2
    jl .parse_path
    mov rbx, [rdi + 8]
    V_TEST_PTR rbx, rax
    ja .bad_flags_type
    test rbx, rbx
    jz .bad_flags_type
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .flags_is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_flags_type
.flags_is_str:
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul

    mov rcx, [rbx + PyStrObject.ob_size]
    lea rsi, [rbx + PyStrObject.data]
    cmp rcx, 1
    je .fl_len1
    cmp rcx, 2
    jne .bad_flag_val
    cmp byte [rsi], 'r'
    jne .bad_flag_val
    cmp byte [rsi + 1], 'w'
    jne .bad_flag_val
    mov qword [rbp - DOP_IFLAGS], O_RDWR | O_CREAT
    jmp .parse_mode

.fl_len1:
    movzx eax, byte [rsi]
    cmp al, 'r'
    je .fl_r
    cmp al, 'w'
    je .fl_w
    cmp al, 'c'
    je .fl_c
    cmp al, 'n'
    je .fl_n
    jmp .bad_flag_val
.fl_r:
    mov qword [rbp - DOP_IFLAGS], O_RDONLY
    jmp .parse_mode
.fl_w:
    mov qword [rbp - DOP_IFLAGS], O_RDWR
    jmp .parse_mode
.fl_c:
    mov qword [rbp - DOP_IFLAGS], O_RDWR | O_CREAT
    jmp .parse_mode
.fl_n:
    mov qword [rbp - DOP_IFLAGS], O_RDWR | O_CREAT | O_TRUNC
    jmp .parse_mode

.bad_flag_val:
    mov rdi, [rel dbm_error_type]
    lea rsi, [rel db_err_bad_flag]
    call set_exception
    jmp .fail

.parse_mode:
    cmp qword [rbp - DOP_NARGS], 3
    jl .parse_path
    mov rbx, [rbp - DOP_ARGS]
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
    call int_is_integer
    test eax, eax
    jz .bad_mode_type
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - DOP_MODE], rax
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
    call int_fits_i64
    test eax, eax
    jz .mode_overflow

.parse_path:
    mov rbx, [rbp - DOP_ARGS]
    mov rdi, [rbx]
    xor esi, esi
    mov edx, POSIX_PATH_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .fail
    mov [rbp - DOP_PATH], rax
    mov [rbp - DOP_POWN], rdx

    ALLOW_THREADS_BEGIN
    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbp - DOP_PATH]
    mov esi, dword [rbp - DOP_IFLAGS]
    mov edx, dword [rbp - DOP_MODE]
    call dbm_open wrt ..plt
    mov [rbp - DOP_DBM], rax
    mov dword [rbp - DOP_ERRNO], 0
    test rax, rax
    jnz .open_back
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - DOP_ERRNO], eax
.open_back:
    ALLOW_THREADS_END

    cmp qword [rbp - DOP_DBM], 0
    jz .open_failed

    mov edi, PyDbmObject_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel dbm_type]
    mov [rax + PyObject.ob_type], rcx
    mov rcx, [rbp - DOP_IFLAGS]
    mov [rax + PyDbmObject.di_flags], rcx
    mov qword [rax + PyDbmObject.di_size], -1
    mov rcx, [rbp - DOP_DBM]
    mov [rax + PyDbmObject.di_dbm], rcx

    POSIX_PATH_DONE [rbp - DOP_POWN]
    pop rbx
    leave
    ret

.open_failed:
    mov rdi, [rbp - DOP_PATH]
    call dbm_str_from_locale
    ERR_NULL .open_fail_done
    mov [rbp - DOP_FSTR], rax
    mov edi, dword [rbp - DOP_ERRNO]
    mov rsi, rax
    call dbm_set_from_errno
    mov rdi, [rbp - DOP_FSTR]
    call obj_decref
.open_fail_done:
    POSIX_PATH_DONE [rbp - DOP_POWN]
    jmp .fail

.bad_flags_type:
    FAIL exc_TypeError_type, "open() argument 2 must be str", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.bad_mode_type:
    FAIL exc_TypeError_type, "an integer is required", .fail
.mode_overflow:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC dbm_open_fn

;; ============================================================================
;; dbm_make_error_type() -> rax = heap exception class _dbm.error(OSError)
;; ============================================================================
DME_NAME  equ 8
DME_BASES equ 16
DME_NS    equ 24
DME_KEY   equ 32
DME_VAL   equ 40
DME_RES   equ 48
DME_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL dbm_make_error_type, DME_FRAME
    lea rdi, [rel db_n_error]
    call str_from_cstr_heap
    mov [rbp - DME_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - DME_BASES], rax
    lea rcx, [rel exc_OSError_type]
    INCREF rcx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    call dict_new
    mov [rbp - DME_NS], rax

    ; __module__ = "_dbm"
    lea rdi, [rel db_n_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - DME_KEY], rax
    lea rdi, [rel db_n_module]
    call str_from_cstr_heap
    mov [rbp - DME_VAL], rax
    mov rdi, [rbp - DME_NS]
    mov rsi, [rbp - DME_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - DME_KEY]
    call obj_decref
    mov rdi, [rbp - DME_VAL]
    call obj_decref

    ; __qualname__ = "error"
    lea rdi, [rel db_n_dunder_qname]
    call str_from_cstr_heap
    mov [rbp - DME_KEY], rax
    mov rdi, [rbp - DME_NS]
    mov rsi, rax
    mov rdx, [rbp - DME_NAME]
    call dict_set_str
    mov rdi, [rbp - DME_KEY]
    call obj_decref

    mov rdi, [rbp - DME_NAME]
    mov rsi, [rbp - DME_BASES]
    mov rdx, [rbp - DME_NS]
    call type_from_parts
    mov [rbp - DME_RES], rax

    mov rdi, [rbp - DME_NAME]
    call obj_decref
    mov rdi, [rbp - DME_BASES]
    call obj_decref
    mov rdi, [rbp - DME_NS]
    call obj_decref

    mov rax, [rbp - DME_RES]
    leave
    ret
END_FUNC dbm_make_error_type

;; ============================================================================
;; dbm_module_create() -> rax = PyModuleObject*, or 0 on error
;; ============================================================================
DMC_KEY   equ 8
DMC_VAL   equ 16
DMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global dbm_module_create
DEF_FUNC dbm_module_create, DMC_FRAME
    push rbx
    push r12

    ; 1. Populate dbm_type.tp_dict
    call dict_new
    test rax, rax
    jz .fail
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel db_n_close]
    lea rdx, [rel dbm_m_close]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_keys]
    lea rdx, [rel dbm_m_keys]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_get]
    lea rdx, [rel dbm_m_get]
    mov ecx, 2
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_setdefault]
    lea rdx, [rel dbm_m_setdefault]
    mov ecx, 2
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_enter]
    lea rdx, [rel dbm_m_enter]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_exit]
    lea rdx, [rel dbm_m_exit]
    mov ecx, 1
    mov r8d, 4
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_len]
    lea rdx, [rel dbm_m_len]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_bool]
    lea rdx, [rel dbm_m_bool]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_contains]
    lea rdx, [rel dbm_m_contains]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_getitem]
    lea rdx, [rel dbm_m_getitem]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_setitem]
    lea rdx, [rel dbm_m_setitem]
    mov ecx, 3
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel db_n_delitem]
    lea rdx, [rel dbm_m_delitem]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    lea rax, [rel dbm_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 2. Create _dbm.error(OSError)
    call dbm_make_error_type
    test rax, rax
    jz .fail
    mov [rel dbm_error_type], rax
    INCREF rax

    ; 3. Build _dbm module dict
    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; error
    lea rdi, [rel db_n_error]
    call str_from_cstr_heap
    mov [rbp - DMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rel dbm_error_type]
    call dict_set_str
    mov rdi, [rbp - DMC_KEY]
    call obj_decref
    mov rdi, [rel dbm_error_type]
    call obj_decref

    ; open(filename, flags='r', mode=0o666)
    lea rdi, [rel dbm_open_fn]
    lea rsi, [rel db_n_open]
    mov edx, 1
    mov ecx, 3
    call builtin_func_new_checked
    mov [rbp - DMC_VAL], rax
    lea rdi, [rel db_n_open]
    call str_from_cstr_heap
    mov [rbp - DMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - DMC_VAL]
    call dict_set_str
    mov rdi, [rbp - DMC_KEY]
    call obj_decref
    mov rdi, [rbp - DMC_VAL]
    call obj_decref

    ; library = "GNU gdbm"
    lea rdi, [rel db_v_library]
    call str_from_cstr_heap
    mov [rbp - DMC_VAL], rax
    lea rdi, [rel db_n_library]
    call str_from_cstr_heap
    mov [rbp - DMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - DMC_VAL]
    call dict_set_str
    mov rdi, [rbp - DMC_KEY]
    call obj_decref
    mov rdi, [rbp - DMC_VAL]
    call obj_decref

    ; 4. Wrap dict in PyModuleObject
    lea rdi, [rel db_n_module]
    call str_from_cstr_heap
    mov [rbp - DMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - DMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC dbm_module_create

section .data
align 8
dbm_number_methods:
    dq 0                                ; nb_add
    dq 0                                ; nb_subtract
    dq 0                                ; nb_multiply
    dq 0                                ; nb_remainder
    dq 0                                ; nb_divmod
    dq 0                                ; nb_power
    dq 0                                ; nb_negative
    dq 0                                ; nb_positive
    dq 0                                ; nb_absolute
    dq dbm_bool                         ; nb_bool
    dq 0                                ; nb_invert
    dq 0                                ; nb_lshift
    dq 0                                ; nb_rshift
    dq 0                                ; nb_and
    dq 0                                ; nb_xor
    dq 0                                ; nb_or
    dq 0                                ; nb_int
    dq 0                                ; nb_float
    dq 0                                ; nb_floor_divide
    dq 0                                ; nb_true_divide
    dq 0                                ; nb_index
    dq 0                                ; nb_iadd
    dq 0                                ; nb_isub
    dq 0                                ; nb_imul
    dq 0                                ; nb_irem
    dq 0                                ; nb_ipow
    dq 0                                ; nb_ilshift
    dq 0                                ; nb_irshift
    dq 0                                ; nb_iand
    dq 0                                ; nb_ixor
    dq 0                                ; nb_ior
    dq 0                                ; nb_ifloor_divide
    dq 0                                ; nb_itrue_divide
    dq 0                                ; nb_matmul
    dq 0                                ; nb_imatmul

align 8
dbm_sequence_methods:
    dq 0                                ; sq_length
    dq 0                                ; sq_concat
    dq 0                                ; sq_repeat
    dq 0                                ; sq_item
    dq 0                                ; sq_ass_item
    dq dbm_contains                     ; sq_contains
    dq 0                                ; sq_inplace_concat
    dq 0                                ; sq_inplace_repeat

align 8
dbm_mapping_methods:
    dq dbm_length                       ; mp_length
    dq dbm_subscript                    ; mp_subscript
    dq dbm_ass_sub                      ; mp_ass_subscript

align 8
global dbm_type
dbm_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq db_tp_name                       ; tp_name
    dq PyDbmObject_size                 ; tp_basicsize
    dq dbm_dealloc                      ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new (disallows instantiation)
    dq dbm_number_methods               ; tp_as_number
    dq dbm_sequence_methods             ; tp_as_sequence
    dq dbm_mapping_methods              ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in dbm_module_create)
    dq 0                                ; tp_mro
    dq 0                                ; tp_flags (non-basetype, non-GC)
    dq 0                                ; tp_bases
    dq 0                                ; tp_traverse
    dq 0                                ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer

section .rodata
db_empty_cstr:        db 0
db_n_module:          db "_dbm", 0
db_tp_name:           db "_dbm.dbm", 0
db_n_error:           db "error", 0
db_n_open:            db "open", 0
db_n_library:         db "library", 0
db_v_library:         db "GNU gdbm", 0
db_n_close:           db "close", 0
db_n_keys:            db "keys", 0
db_n_get:             db "get", 0
db_n_setdefault:      db "setdefault", 0
db_n_enter:           db "__enter__", 0
db_n_exit:            db "__exit__", 0
db_n_len:             db "__len__", 0
db_n_bool:            db "__bool__", 0
db_n_contains:        db "__contains__", 0
db_n_getitem:         db "__getitem__", 0
db_n_setitem:         db "__setitem__", 0
db_n_delitem:         db "__delitem__", 0
db_n_dunder_mod:      db "__module__", 0
db_n_dunder_qname:    db "__qualname__", 0
db_s_utf8:            db "utf-8", 0
db_s_surrogateescape: db "surrogateescape", 0

db_err_closed:        db "DBM object has already been closed", 0
db_err_bad_flag:      db "arg 2 to open should be 'r', 'w', 'c', or 'n'", 0
db_err_datum_default: db "a bytes-like object or str is required", 0
db_err_keys_only:     db "dbm mappings have bytes or string keys only", 0
db_err_vals_only:     db "dbm mappings have bytes or string elements only", 0
db_err_cannot_add:    db "cannot add item to database", 0
db_err_cannot_del:    db "cannot delete item from database", 0
