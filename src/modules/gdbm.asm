; gdbm.asm - the native `_gdbm` module over libgdbm.
;
; Implements CPython's Modules/_gdbmmodule.c directly in x86-64 assembly:
;   - `_gdbm.open(filename, flags='r', mode=0o666)` -> `_gdbm.gdbm`
;   - `_gdbm.error` (subclass of OSError)
;   - `_gdbm.open_flags` ("rwcnfsu")
;   - `_gdbm._GDBM_VERSION` (3-tuple read from libgdbm's gdbm_version_number)
;   - `_gdbm.gdbm` type (disallows direct instantiation; mapping, contains,
;     bool, len, close, keys, firstkey, nextkey, reorganize, sync, get,
;     setdefault, __enter__, __exit__)
;
; SysV AMD64 ABI note for libgdbm's `datum`:
;   typedef struct { char *dptr; int dsize; } datum;  // 16 bytes
; Passed in two GP registers (ptr, len); returned in (rax=dptr, edx=dsize).
; The upper 32 bits of rdx on return are struct padding and must be masked
; (`mov edx, edx`).  Results from gdbm_fetch / gdbm_firstkey / gdbm_nextkey
; are malloc'd by libgdbm and must be released with libc `free()`.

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
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern bytes_from_data
extern bytes_type
extern dict_new
extern dict_set_str
extern exc_KeyError_type
extern exc_OSError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_install
extern exc_isinstance
extern exc_new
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
extern obj_incref
extern oserror_new
extern posix_path_arg
extern set_exception
extern set_key_error
extern str_from_cstr_heap
extern str_intern_cstr
extern str_type
extern tuple_new
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern add_method_to_dict_checked

; --- libc / libgdbm ---
extern __errno_location
extern free
extern strerror
extern gdbm_open
extern gdbm_close
extern gdbm_store
extern gdbm_fetch
extern gdbm_delete
extern gdbm_exists
extern gdbm_firstkey
extern gdbm_nextkey
extern gdbm_reorganize
extern gdbm_sync
extern gdbm_count
extern gdbm_errno_location
extern gdbm_strerror
extern gdbm_version_number

; GDBM constants from <gdbm.h>
GDBM_READER         equ 0
GDBM_WRITER         equ 1
GDBM_WRCREAT        equ 2
GDBM_NEWDB          equ 3
GDBM_FAST           equ 0x0010
GDBM_SYNC           equ 0x0020
GDBM_NOLOCK         equ 0x0040
GDBM_REPLACE        equ 1
GDBM_ITEM_NOT_FOUND equ 15
GDBM_INT_MAX        equ 0x7FFFFFFF

; PyGdbmObject layout (40 bytes, non-GC: holds no Python object references)
struc PyGdbmObject
    .ob_ref_local:  resd 1  ; +0
    .ob_ref_shared: resd 1  ; +4
    .ob_tid:        resd 1  ; +8
    .ob_mutex:      resd 1  ; +12
    .ob_type:       resq 1  ; +16
    .di_size:       resq 1  ; +24  cached entry count, -1 = unknown
    .di_dbm:        resq 1  ; +32  GDBM_FILE handle, 0 = closed
endstruc

section .bss
alignb 8
gdbm_error_type: resq 1

section .text

;; ============================================================================
;; gdbm_str_from_locale(rdi = const char *) -> rax = owned PyStrObject*, or 0
;; Decodes a C string into str: fast path for pure ASCII, UTF-8 +
;; surrogateescape for non-ASCII so localized messages never fail to decode.
;; Fails: 0
;; ============================================================================
GSL_CSTR  equ 8
GSL_LEN   equ 16
GSL_A0    equ 24
GSL_A1    equ 32
GSL_A2    equ 40
GSL_RES   equ 48
GSL_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL gdbm_str_from_locale, GSL_FRAME
    mov [rbp - GSL_CSTR], rdi
    xor ecx, ecx
    xor edx, edx                        ; edx != 0 if any byte >= 0x80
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
    mov [rbp - GSL_LEN], rcx
    mov rsi, rcx
    call bytes_from_data
    test rax, rax
    jz .fail
    mov [rbp - GSL_A0], rax

    lea rdi, [rel gd_s_utf8]
    call str_from_cstr_heap
    mov [rbp - GSL_A1], rax

    lea rdi, [rel gd_s_surrogateescape]
    call str_from_cstr_heap
    mov [rbp - GSL_A2], rax

    ; Build contiguous arg array on stack: [a0, a1, a2]
    ; Note: stack slots descend from rbp, so GSL_A2 < GSL_A1 < GSL_A0;
    ; copy into ascending order via GSL_A2..GSL_A0? Easier: swap A0/A2.
    mov rax, [rbp - GSL_A0]
    mov rcx, [rbp - GSL_A2]
    mov [rbp - GSL_A2], rax             ; arr[0] = bytes
    mov [rbp - GSL_A0], rcx             ; arr[2] = "surrogateescape"
    lea rdi, [rbp - GSL_A2]             ; arr[0] at lowest addr, arr[1] at +8, arr[2] at +16
    mov esi, 3
    call _bytes_decode_impl             ; err: returned to caller after releasing temp args
    mov [rbp - GSL_RES], rax

    mov rdi, [rbp - GSL_A2]
    call obj_decref
    mov rdi, [rbp - GSL_A1]
    call obj_decref
    mov rdi, [rbp - GSL_A0]
    call obj_decref

    mov rax, [rbp - GSL_RES]
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_str_from_locale

;; ============================================================================
;; gdbm_set_closed() -> rax = 0, _gdbm.error pending
;; ============================================================================
DEF_FUNC_LOCAL gdbm_set_closed
    mov rdi, [rel gdbm_error_type]
    lea rsi, [rel gd_err_closed]
    call set_exception
    leave
    ret
END_FUNC gdbm_set_closed

;; ============================================================================
;; gdbm_set_error_msg(rdi = gdbm_errno, rsi = fallback cstr) -> rax = 0
;; Raises _gdbm.error with gdbm_strerror(gdbm_errno) decoded safely.
;; ============================================================================
GSM_FB    equ 8
GSM_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL gdbm_set_error_msg, GSM_FRAME
    mov [rbp - GSM_FB], rsi
    ; edi = gdbm_errno
    call gdbm_strerror wrt ..plt
    test rax, rax
    jnz .have_msg
    mov rax, [rbp - GSM_FB]
.have_msg:
    mov rdi, rax
    call gdbm_str_from_locale
    ERR_NULL .fail
    push rax
    sub rsp, 8
    mov rdi, [rel gdbm_error_type]
    mov rsi, rax
    xor edx, edx
    call exc_new
    mov rdi, rax
    call exc_install
    add rsp, 8
    pop rdi
    call obj_decref
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_set_error_msg

;; ============================================================================
;; gdbm_set_from_errno(edi = errno_val, rsi = filename_str or 0) -> rax = 0
;; Raises _gdbm.error(errno, strerror(errno)[, filename]) via oserror_new.
;; ============================================================================
GSE_A0    equ 32                        ; arr[0] = errno (at rbp - 32)
GSE_A1    equ 24                        ; arr[1] = strerror (at rbp - 24)
GSE_A2    equ 16                        ; arr[2] = filename (at rbp - 16)
GSE_NARGS equ 40
GSE_ERRNO equ 48
GSE_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL gdbm_set_from_errno, GSE_FRAME
    mov [rbp - GSE_ERRNO], rdi
    mov [rbp - GSE_A2], rsi
    mov qword [rbp - GSE_NARGS], 2
    test rsi, rsi
    jz .no_fn
    mov qword [rbp - GSE_NARGS], 3
.no_fn:
    movsxd rdi, dword [rbp - GSE_ERRNO]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - GSE_A0], rax

    mov edi, dword [rbp - GSE_ERRNO]
    call strerror wrt ..plt
    mov rdi, rax
    call gdbm_str_from_locale
    ERR_NULL .cleanup_a0
    mov [rbp - GSE_A1], rax

    mov rdi, [rel gdbm_error_type]
    lea rsi, [rbp - GSE_A0]
    mov rdx, [rbp - GSE_NARGS]
    call oserror_new
    test rax, rax
    jz .cleanup_both
    mov rdi, rax
    call exc_install

.cleanup_both:
    mov rdi, [rbp - GSE_A1]
    call obj_decref
.cleanup_a0:
    mov rax, [rbp - GSE_A0]
    DECREF_V rax, rcx
    xor eax, eax
    leave
    ret
END_FUNC gdbm_set_from_errno

;; ============================================================================
;; gdbm_parse_datum(rdi = Value, rsi = failmsg cstr or 0)
;;   -> rax = non-NULL data ptr, rdx = length (int32 range), or rax = 0 on err
;; Accepts str (UTF-8) or any read-only bytes-like object (bytes_like_ptr_len).
;; Fails: 0
;; ============================================================================
GPD_MSG   equ 8
GPD_FRAME equ 8                         ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL gdbm_parse_datum, GPD_FRAME
    push rbx
    mov [rbp - GPD_MSG], rsi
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
    cmp rdx, GDBM_INT_MAX
    ja .overflow
    ; Guarantee non-NULL dptr even for empty bytearray with NULL ob_bytes
    test rax, rax
    jnz .ok
    lea rax, [rel gd_empty_cstr]
.ok:
    pop rbx
    leave
    ret

.overflow:
    FAIL exc_OverflowError_type, "size does not fit in an int", .fail
.bad_type:
    mov rsi, [rbp - GPD_MSG]
    test rsi, rsi
    jnz .custom_msg
    lea rsi, [rel gd_err_datum_default]
.custom_msg:
    lea rdi, [rel exc_TypeError_type]
    call set_exception
.fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC gdbm_parse_datum

;; ============================================================================
;; gdbm_dealloc(rdi = PyGdbmObject*) -> void
;; ============================================================================
GDA_SELF  equ 8
GDA_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL gdbm_dealloc, GDA_FRAME
    mov [rbp - GDA_SELF], rdi
    mov rdi, [rdi + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .free_obj
    call gdbm_close wrt ..plt
.free_obj:
    mov rdi, [rbp - GDA_SELF]
    call ap_free
    leave
    ret
END_FUNC gdbm_dealloc

;; ============================================================================
;; gdbm_length(rdi = PyGdbmObject*) -> rax = count, or -1 on error
;; mp_length slot.
;; Fails: -1
;; ============================================================================
GLEN_CNT   equ 8
GLEN_ERRNO equ 16
GLEN_GERR  equ 24
GLEN_FRAME equ 24                       ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL gdbm_length, GLEN_FRAME
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rax, [rbx + PyGdbmObject.di_size]
    test rax, rax
    jns .have_size

    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    lea rsi, [rbp - GLEN_CNT]
    call gdbm_count wrt ..plt
    cmp eax, -1
    je .count_err

    mov rax, [rbp - GLEN_CNT]
    test rax, rax
    js .count_overflow
    mov [rbx + PyGdbmObject.di_size], rax
.have_size:
    OBJ_UNLOCK rbx
    pop rbx
    leave
    ret

.count_err:
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GLEN_ERRNO], eax
    call gdbm_errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GLEN_GERR], eax
    OBJ_UNLOCK rbx
    mov edi, dword [rbp - GLEN_ERRNO]
    test edi, edi
    jz .count_gerr
    xor esi, esi
    call gdbm_set_from_errno
    jmp .fail
.count_gerr:
    mov edi, dword [rbp - GLEN_GERR]
    lea rsi, [rel gd_err_count]
    call gdbm_set_error_msg
    jmp .fail

.count_overflow:
    OBJ_UNLOCK rbx
    FAIL exc_OverflowError_type, "count exceeds PY_SSIZE_T_MAX", .fail

.closed:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC gdbm_length

;; ============================================================================
;; gdbm_bool(rdi = PyGdbmObject*) -> eax = 0/1, or -1 on error
;; nb_bool slot.
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL gdbm_bool, 8             ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rax, [rbx + PyGdbmObject.di_size]
    test rax, rax
    jg .ret_true
    je .ret_false

    call gdbm_firstkey wrt ..plt        ; rax = dptr, edx = dsize
    test rax, rax
    jz .is_empty
    push rax
    sub rsp, 8
    OBJ_UNLOCK rbx
    add rsp, 8
    pop rdi
    call free wrt ..plt
    mov eax, 1
    pop rbx
    leave
    ret

.is_empty:
    mov qword [rbx + PyGdbmObject.di_size], 0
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
    call gdbm_set_closed
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC gdbm_bool

;; ============================================================================
;; gdbm_subscript(rdi = PyGdbmObject*, rsi = key Value) -> rax = bytes, or 0
;; mp_subscript slot.
;; Fails: 0
;; ============================================================================
GSUB_KEY   equ 8
GSUB_DPTR  equ 16
GSUB_DSIZE equ 24
GSUB_RES   equ 32
GSUB_FRAME equ 40                       ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL gdbm_subscript, GSUB_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - GSUB_KEY], rsi

    mov rdi, rsi
    xor esi, esi
    call gdbm_parse_datum               ; rax = kptr, rdx = klen
    ERR_NULL .fail
    mov rsi, rax
    ; save kptr, klen across OBJ_LOCK (OBJ_LOCK may clobber rax/rcx/rdx/rsi/rdi)
    mov [rbp - GSUB_DPTR], rsi
    mov [rbp - GSUB_DSIZE], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rsi, [rbp - GSUB_DPTR]
    mov edx, dword [rbp - GSUB_DSIZE]
    call gdbm_fetch wrt ..plt           ; rax = dptr, edx = dsize
    mov [rbp - GSUB_DPTR], rax
    mov edx, edx                        ; zero-extend 32-bit dsize
    mov [rbp - GSUB_DSIZE], rdx
    OBJ_UNLOCK rbx

    mov rdi, [rbp - GSUB_DPTR]
    test rdi, rdi
    jz .not_found
    mov rsi, [rbp - GSUB_DSIZE]
    call bytes_from_data
    mov [rbp - GSUB_RES], rax
    mov rdi, [rbp - GSUB_DPTR]
    call free wrt ..plt
    mov rax, [rbp - GSUB_RES]
    pop rbx
    leave
    ret

.not_found:
    mov rdi, [rbp - GSUB_KEY]
    call set_key_error
    jmp .fail

.closed:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gdbm_subscript

;; ============================================================================
;; gdbm_ass_sub(rdi = PyGdbmObject*, rsi = key Value, rdx = val Value or 0)
;;   -> eax = 0 on success, -1 on error
;; mp_ass_subscript slot.
;; Fails: -1
;; ============================================================================
GAS_KEY   equ 8
GAS_VAL   equ 16
GAS_KPTR  equ 24
GAS_KLEN  equ 32
GAS_VPTR  equ 40
GAS_VLEN  equ 48
GAS_ERRNO equ 56
GAS_GERR  equ 64
GAS_FRAME equ 72                        ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL gdbm_ass_sub, GAS_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - GAS_KEY], rsi
    mov [rbp - GAS_VAL], rdx

    mov rdi, rsi
    lea rsi, [rel gd_err_datum_assign]
    call gdbm_parse_datum
    ERR_NULL .fail
    mov [rbp - GAS_KPTR], rax
    mov [rbp - GAS_KLEN], rdx

    ; Check closed before parsing value (matches _gdbmmodule.c)
    OBJ_LOCK rbx
    cmp qword [rbx + PyGdbmObject.di_dbm], 0
    jz .closed
    mov qword [rbx + PyGdbmObject.di_size], -1

    cmp qword [rbp - GAS_VAL], 0
    jz .do_delete

    ; Unlock briefly to parse value (may raise TypeError/OverflowError)
    OBJ_UNLOCK rbx
    mov rdi, [rbp - GAS_VAL]
    lea rsi, [rel gd_err_datum_assign]
    call gdbm_parse_datum
    ERR_NULL .fail
    mov [rbp - GAS_VPTR], rax
    mov [rbp - GAS_VLEN], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov qword [rbx + PyGdbmObject.di_size], -1

    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    mov rsi, [rbp - GAS_KPTR]
    mov edx, dword [rbp - GAS_KLEN]
    mov rcx, [rbp - GAS_VPTR]
    mov r8d, dword [rbp - GAS_VLEN]
    mov r9d, GDBM_REPLACE
    call gdbm_store wrt ..plt
    test eax, eax
    js .store_err
    OBJ_UNLOCK rbx
    xor eax, eax
    pop rbx
    leave
    ret

.store_err:
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GAS_ERRNO], eax
    call gdbm_errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GAS_GERR], eax
    OBJ_UNLOCK rbx
    mov edi, dword [rbp - GAS_ERRNO]
    test edi, edi
    jz .store_gerr
    xor esi, esi
    call gdbm_set_from_errno
    jmp .fail
.store_gerr:
    mov edi, dword [rbp - GAS_GERR]
    lea rsi, [rel gd_err_store]
    call gdbm_set_error_msg
    jmp .fail

.do_delete:
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    mov rsi, [rbp - GAS_KPTR]
    mov edx, dword [rbp - GAS_KLEN]
    call gdbm_delete wrt ..plt
    test eax, eax
    js .del_err
    OBJ_UNLOCK rbx
    xor eax, eax
    pop rbx
    leave
    ret

.del_err:
    call gdbm_errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GAS_GERR], eax
    OBJ_UNLOCK rbx
    cmp dword [rbp - GAS_GERR], GDBM_ITEM_NOT_FOUND
    je .del_keyerr
    mov edi, dword [rbp - GAS_GERR]
    lea rsi, [rel gd_err_delete]
    call gdbm_set_error_msg
    jmp .fail
.del_keyerr:
    mov rdi, [rbp - GAS_KEY]
    call set_key_error
    jmp .fail

.closed:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC gdbm_ass_sub

;; ============================================================================
;; gdbm_contains(rdi = PyGdbmObject*, rsi = key Value) -> eax = 0/1, or -1
;; sq_contains slot.  Accepts str or bytes (or subclasses) only, matching
;; CPython's gdbm_contains().
;; Fails: -1
;; ============================================================================
GCON_KPTR  equ 8
GCON_KLEN  equ 16
GCON_FRAME equ 24                       ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL gdbm_contains, GCON_FRAME
    push rbx
    mov rbx, rdi

    ; Check closed first (matches _gdbmmodule.c)
    cmp qword [rbx + PyGdbmObject.di_dbm], 0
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
    ; Check bytes subclass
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
    jmp .do_exists

.is_bytes:
    lea rax, [rdi + PyBytesObject.data]
    mov rdx, [rdi + PyBytesObject.ob_size]

.do_exists:
    cmp rdx, GDBM_INT_MAX
    ja .overflow
    mov [rbp - GCON_KPTR], rax
    mov [rbp - GCON_KLEN], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rsi, [rbp - GCON_KPTR]
    mov edx, dword [rbp - GCON_KLEN]
    call gdbm_exists wrt ..plt
    push rax
    sub rsp, 8
    OBJ_UNLOCK rbx
    add rsp, 8
    pop rax
    test eax, eax
    setnz al
    movzx eax, al
    pop rbx
    leave
    ret

.overflow:
    FAIL exc_OverflowError_type, "size does not fit in an int", .fail
.bad_key:
    FAIL exc_TypeError_type, "gdbm key must be bytes or string", .fail
.closed:
    OBJ_UNLOCK rbx
.closed_unlocked:
    call gdbm_set_closed
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC gdbm_contains

;; ============================================================================
;; gdbm_m_close(rdi = args, rsi = nargs) -> None
;; ============================================================================
GCL_DBM   equ 8
GCL_FRAME equ 8                         ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL gdbm_m_close, GCL_FRAME
    push rbx
    NO_KEYWORDS_RET "close() takes no keyword arguments", .fail
    mov rbx, [rdi]
    OBJ_LOCK rbx
    mov rax, [rbx + PyGdbmObject.di_dbm]
    mov qword [rbx + PyGdbmObject.di_dbm], 0
    mov [rbp - GCL_DBM], rax
    OBJ_UNLOCK rbx

    mov rdi, [rbp - GCL_DBM]
    test rdi, rdi
    jz .done
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - GCL_DBM]
    call gdbm_close wrt ..plt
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
END_FUNC gdbm_m_close

;; ============================================================================
;; gdbm_m_keys(rdi = args, rsi = nargs) -> list[bytes]
;; ============================================================================
GK_LIST   equ 8
GK_KPTR   equ 16
GK_KLEN   equ 24
GK_NPTR   equ 32
GK_NLEN   equ 40
GK_ITEM   equ 48
GK_FRAME  equ 56                        ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL gdbm_m_keys, GK_FRAME
    push rbx
    NO_KEYWORDS_RET "keys() takes no keyword arguments", .fail
    mov rbx, [rdi]

    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    call gdbm_firstkey wrt ..plt        ; rax = dptr, edx = dsize
    mov [rbp - GK_KPTR], rax
    mov edx, edx
    mov [rbp - GK_KLEN], rdx
    OBJ_UNLOCK rbx

    xor edi, edi
    call list_new
    test rax, rax
    jz .fail_free_cur
    mov [rbp - GK_LIST], rax

.loop:
    mov rdi, [rbp - GK_KPTR]
    test rdi, rdi
    jz .done
    mov rsi, [rbp - GK_KLEN]
    call bytes_from_data
    test rax, rax
    jz .fail_free_list
    mov [rbp - GK_ITEM], rax

    mov rdi, [rbp - GK_LIST]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_free_item
    mov rdi, [rbp - GK_ITEM]
    call obj_decref

    ; Fetch next key under lock, then free previous key outside lock
    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed_mid
    mov rsi, [rbp - GK_KPTR]
    mov edx, dword [rbp - GK_KLEN]
    call gdbm_nextkey wrt ..plt
    mov [rbp - GK_NPTR], rax
    mov edx, edx
    mov [rbp - GK_NLEN], rdx
    OBJ_UNLOCK rbx

    mov rdi, [rbp - GK_KPTR]
    call free wrt ..plt
    mov rax, [rbp - GK_NPTR]
    mov rdx, [rbp - GK_NLEN]
    mov [rbp - GK_KPTR], rax
    mov [rbp - GK_KLEN], rdx
    jmp .loop

.done:
    mov rax, [rbp - GK_LIST]
    pop rbx
    leave
    ret

.closed_mid:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
    jmp .fail_free_list

.fail_free_item:
    mov rdi, [rbp - GK_ITEM]
    call obj_decref
.fail_free_list:
    mov rdi, [rbp - GK_LIST]
    call obj_decref
.fail_free_cur:
    mov rdi, [rbp - GK_KPTR]
    test rdi, rdi
    jz .fail
    call free wrt ..plt
    jmp .fail

.closed:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gdbm_m_keys

;; ============================================================================
;; gdbm_m_firstkey(rdi = args, rsi = nargs) -> bytes | None
;; ============================================================================
GFK_DPTR  equ 8
GFK_DSIZE equ 16
GFK_RES   equ 24
GFK_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL gdbm_m_firstkey, GFK_FRAME
    push rbx
    NO_KEYWORDS_RET "firstkey() takes no keyword arguments", .fail
    mov rbx, [rdi]
    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    call gdbm_firstkey wrt ..plt
    mov [rbp - GFK_DPTR], rax
    mov edx, edx
    mov [rbp - GFK_DSIZE], rdx
    OBJ_UNLOCK rbx

    mov rdi, [rbp - GFK_DPTR]
    test rdi, rdi
    jz .ret_none
    mov rsi, [rbp - GFK_DSIZE]
    call bytes_from_data
    mov [rbp - GFK_RES], rax
    mov rdi, [rbp - GFK_DPTR]
    call free wrt ..plt
    mov rax, [rbp - GFK_RES]
    pop rbx
    leave
    ret

.ret_none:
    LOAD_NONE rax
    pop rbx
    leave
    ret

.closed:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gdbm_m_firstkey

;; ============================================================================
;; gdbm_m_nextkey(rdi = args, rsi = nargs) -> bytes | None
;; ============================================================================
GNK_KPTR  equ 8
GNK_KLEN  equ 16
GNK_DPTR  equ 24
GNK_DSIZE equ 32
GNK_RES   equ 40
GNK_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL gdbm_m_nextkey, GNK_FRAME
    push rbx
    NO_KEYWORDS_RET "nextkey() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rdi, [rdi + 8]
    xor esi, esi
    call gdbm_parse_datum
    ERR_NULL .fail
    mov [rbp - GNK_KPTR], rax
    mov [rbp - GNK_KLEN], rdx

    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    mov rsi, [rbp - GNK_KPTR]
    mov edx, dword [rbp - GNK_KLEN]
    call gdbm_nextkey wrt ..plt
    mov [rbp - GNK_DPTR], rax
    mov edx, edx
    mov [rbp - GNK_DSIZE], rdx
    OBJ_UNLOCK rbx

    mov rdi, [rbp - GNK_DPTR]
    test rdi, rdi
    jz .ret_none
    mov rsi, [rbp - GNK_DSIZE]
    call bytes_from_data
    mov [rbp - GNK_RES], rax
    mov rdi, [rbp - GNK_DPTR]
    call free wrt ..plt
    mov rax, [rbp - GNK_RES]
    pop rbx
    leave
    ret

.ret_none:
    LOAD_NONE rax
    pop rbx
    leave
    ret

.closed:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gdbm_m_nextkey

;; ============================================================================
;; gdbm_m_reorganize(rdi = args, rsi = nargs) -> None
;; ============================================================================
GRG_ERRNO equ 8
GRG_GERR  equ 16
GRG_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL gdbm_m_reorganize, GRG_FRAME
    push rbx
    NO_KEYWORDS_RET "reorganize() takes no keyword arguments", .fail
    mov rbx, [rdi]
    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    call gdbm_reorganize wrt ..plt
    test eax, eax
    js .reorg_err
    OBJ_UNLOCK rbx
    LOAD_NONE rax
    pop rbx
    leave
    ret

.reorg_err:
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GRG_ERRNO], eax
    call gdbm_errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GRG_GERR], eax
    OBJ_UNLOCK rbx
    mov edi, dword [rbp - GRG_ERRNO]
    test edi, edi
    jz .reorg_gerr
    xor esi, esi
    call gdbm_set_from_errno
    jmp .fail
.reorg_gerr:
    mov edi, dword [rbp - GRG_GERR]
    lea rsi, [rel gd_err_reorg]
    call gdbm_set_error_msg
    jmp .fail

.closed:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gdbm_m_reorganize

;; ============================================================================
;; gdbm_m_sync(rdi = args, rsi = nargs) -> None
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_sync, 8           ; + 1 push = 16, 16-aligned
    push rbx
    NO_KEYWORDS_RET "sync() takes no keyword arguments", .fail
    mov rbx, [rdi]
    OBJ_LOCK rbx
    mov rdi, [rbx + PyGdbmObject.di_dbm]
    test rdi, rdi
    jz .closed
    call gdbm_sync wrt ..plt
    OBJ_UNLOCK rbx
    LOAD_NONE rax
    pop rbx
    leave
    ret

.closed:
    OBJ_UNLOCK rbx
    call gdbm_set_closed
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC gdbm_m_sync

;; ============================================================================
;; gdbm_m_get(rdi = args, rsi = nargs) -> bytes | default
;; get(key, default=None)
;; ============================================================================
GGET_DEF   equ 8
GGET_FRAME equ 16                       ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL gdbm_m_get, GGET_FRAME
    NO_KEYWORDS_RET "get() takes no keyword arguments", .fail
    lea rax, [rel none_singleton]
    cmp rsi, 3
    jl .have_def
    mov rax, [rdi + 16]
.have_def:
    mov [rbp - GGET_DEF], rax

    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call gdbm_subscript                 ; err: KeyError is caught below
    test rax, rax
    jnz .out

    ; Check if pending exception is KeyError
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .fail
    lea rsi, [rel exc_KeyError_type]
    call exc_isinstance                 ; err: static exception type never fails
    test eax, eax
    jz .fail

    ; Clear KeyError and return default
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    mov rax, [rbp - GGET_DEF]
    INCREF_V rax, rcx
.out:
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_m_get

;; ============================================================================
;; gdbm_m_setdefault(rdi = args, rsi = nargs) -> bytes
;; setdefault(key, default=None)
;; ============================================================================
GSD_SELF  equ 8
GSD_KEY   equ 16
GSD_DEF   equ 24
GSD_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL gdbm_m_setdefault, GSD_FRAME
    NO_KEYWORDS_RET "setdefault() takes no keyword arguments", .fail
    mov rax, [rdi]
    mov [rbp - GSD_SELF], rax
    mov rax, [rdi + 8]
    mov [rbp - GSD_KEY], rax
    lea rax, [rel none_singleton]
    cmp rsi, 3
    jl .have_def
    mov rax, [rdi + 16]
.have_def:
    mov [rbp - GSD_DEF], rax

    mov rdi, [rbp - GSD_SELF]
    mov rsi, [rbp - GSD_KEY]
    call gdbm_subscript                 ; err: KeyError is caught below
    test rax, rax
    jnz .out

    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .fail
    lea rsi, [rel exc_KeyError_type]
    call exc_isinstance                 ; err: static exception type never fails
    test eax, eax
    jz .fail

    ; Clear KeyError, store default, then re-fetch as bytes
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

    mov rdi, [rbp - GSD_SELF]
    mov rsi, [rbp - GSD_KEY]
    mov rdx, [rbp - GSD_DEF]
    call gdbm_ass_sub
    ERR_M1 .fail

    mov rdi, [rbp - GSD_SELF]
    mov rsi, [rbp - GSD_KEY]
    call gdbm_subscript
    ERR_NULL .fail
.out:
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_m_setdefault

;; ============================================================================
;; gdbm_m_enter(rdi = args, rsi = nargs) -> self
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_enter
    NO_KEYWORDS_RET "__enter__() takes no keyword arguments", .fail
    mov rax, [rdi]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_m_enter

;; ============================================================================
;; gdbm_m_exit(rdi = args, rsi = nargs) -> None
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_exit
    NO_KEYWORDS_RET "__exit__() takes no keyword arguments", .fail
    mov esi, 1
    call gdbm_m_close                   ; err: propagated directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_m_exit

;; ============================================================================
;; gdbm_m_len(rdi = args, rsi = nargs) -> int Value or 0
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_len
    NO_KEYWORDS_RET "__len__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call gdbm_length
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
END_FUNC gdbm_m_len

;; ============================================================================
;; gdbm_m_bool(rdi = args, rsi = nargs) -> bool or 0
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_bool
    NO_KEYWORDS_RET "__bool__() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call gdbm_bool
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
END_FUNC gdbm_m_bool

;; ============================================================================
;; gdbm_m_contains(rdi = args, rsi = nargs) -> bool or 0
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_contains
    NO_KEYWORDS_RET "__contains__() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call gdbm_contains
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
END_FUNC gdbm_m_contains

;; ============================================================================
;; gdbm_m_getitem(rdi = args, rsi = nargs) -> bytes or 0
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_getitem
    NO_KEYWORDS_RET "__getitem__() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call gdbm_subscript
    ERR_NULL .fail
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_m_getitem

;; ============================================================================
;; gdbm_m_setitem(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_setitem
    NO_KEYWORDS_RET "__setitem__() takes no keyword arguments", .fail
    mov rdx, [rdi + 16]
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    call gdbm_ass_sub
    ERR_M1 .fail
    LOAD_NONE rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_m_setitem

;; ============================================================================
;; gdbm_m_delitem(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
DEF_FUNC_LOCAL gdbm_m_delitem
    NO_KEYWORDS_RET "__delitem__() takes no keyword arguments", .fail
    mov rsi, [rdi + 8]
    mov rdi, [rdi]
    xor edx, edx
    call gdbm_ass_sub
    ERR_M1 .fail
    LOAD_NONE rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC gdbm_m_delitem

;; ============================================================================
;; gdbm_open_fn(rdi = args, rsi = nargs) -> PyGdbmObject* or 0
;; _gdbm.open(filename, flags='r', mode=0o666)
;; ============================================================================
GOP_ARGS   equ 8
GOP_NARGS  equ 16
GOP_IFLAGS equ 24
GOP_MODE   equ 32
GOP_PATH   equ 40
GOP_POWN   equ 48
GOP_DBM    equ 56
GOP_ERRNO  equ 64
GOP_GERR   equ 72
GOP_FSTR   equ 80
GOP_MSG    equ 128                      ; 40-byte stack msg buffer (rbp-128..rbp-88)
GOP_FRAME  equ 136                      ; + 1 push = 144, 16-aligned
DEF_FUNC_LOCAL gdbm_open_fn, GOP_FRAME
    push rbx
    NO_KEYWORDS_RET "open() takes no keyword arguments", .fail
    mov [rbp - GOP_ARGS], rdi
    mov [rbp - GOP_NARGS], rsi
    mov qword [rbp - GOP_POWN], 0
    mov qword [rbp - GOP_IFLAGS], GDBM_READER
    mov qword [rbp - GOP_MODE], 0o666

    ; Optional arg 2: flags (default 'r')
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
    ; Reject embedded NUL in flags
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul

    lea rsi, [rbx + PyStrObject.data]
    movzx eax, byte [rsi]
    cmp al, 'r'
    je .fl_r
    cmp al, 'w'
    je .fl_w
    cmp al, 'c'
    je .fl_c
    cmp al, 'n'
    je .fl_n
    mov rdi, [rel gdbm_error_type]
    lea rsi, [rel gd_err_first_flag]
    call set_exception
    jmp .fail
.fl_r:
    mov edx, GDBM_READER
    jmp .fl_rest
.fl_w:
    mov edx, GDBM_WRITER
    jmp .fl_rest
.fl_c:
    mov edx, GDBM_WRCREAT
    jmp .fl_rest
.fl_n:
    mov edx, GDBM_NEWDB
.fl_rest:
    inc rsi
.fl_loop:
    movzx eax, byte [rsi]
    test al, al
    jz .fl_done
    cmp al, 'f'
    je .fl_f
    cmp al, 's'
    je .fl_s
    cmp al, 'u'
    je .fl_u
    ; Format "Flag '<c>' is not supported." into stack buffer
    lea rdi, [rbp - GOP_MSG]
    mov dword [rdi], 'Flag'
    mov word [rdi + 4], " '"
    mov byte [rdi + 6], al
    mov dword [rdi + 7], "' is"
    mov dword [rdi + 11], " not"
    mov dword [rdi + 15], " sup"
    mov dword [rdi + 19], "port"
    mov dword [rdi + 23], "ed."
    mov byte [rdi + 26], 0
    mov rdi, [rel gdbm_error_type]
    lea rsi, [rbp - GOP_MSG]
    call set_exception
    jmp .fail
.fl_f:
    or edx, GDBM_FAST
    inc rsi
    jmp .fl_loop
.fl_s:
    or edx, GDBM_SYNC
    inc rsi
    jmp .fl_loop
.fl_u:
    or edx, GDBM_NOLOCK
    inc rsi
    jmp .fl_loop
.fl_done:
    mov [rbp - GOP_IFLAGS], rdx

    ; Optional arg 3: mode (default 0o666)
    cmp qword [rbp - GOP_NARGS], 3
    jl .parse_path
    mov rbx, [rbp - GOP_ARGS]
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
    call int_is_integer
    test eax, eax
    jz .bad_mode_type
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - GOP_MODE], rax
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
    call int_fits_i64
    test eax, eax
    jz .mode_overflow

.parse_path:
    mov rbx, [rbp - GOP_ARGS]
    mov rdi, [rbx]
    xor esi, esi
    mov edx, POSIX_PATH_KIND_PLAIN
    call posix_path_arg                 ; rax = cstr, rdx = owned obj or 0
    ERR_NULL .fail
    mov [rbp - GOP_PATH], rax
    mov [rbp - GOP_POWN], rdx

    ; Open database detached from STW safepoints
    ALLOW_THREADS_BEGIN
    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbp - GOP_PATH]
    xor esi, esi                        ; block_size = 0
    mov edx, dword [rbp - GOP_IFLAGS]
    mov ecx, dword [rbp - GOP_MODE]
    xor r8d, r8d                        ; fatal_func = NULL
    call gdbm_open wrt ..plt
    mov [rbp - GOP_DBM], rax
    mov dword [rbp - GOP_ERRNO], 0
    mov dword [rbp - GOP_GERR], 0
    test rax, rax
    jnz .open_back
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GOP_ERRNO], eax
    call gdbm_errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - GOP_GERR], eax
.open_back:
    ALLOW_THREADS_END

    cmp qword [rbp - GOP_DBM], 0
    jz .open_failed

    ; Allocate PyGdbmObject
    mov edi, PyGdbmObject_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel gdbm_type]
    mov [rax + PyObject.ob_type], rcx
    mov qword [rax + PyGdbmObject.di_size], -1
    mov rcx, [rbp - GOP_DBM]
    mov [rax + PyGdbmObject.di_dbm], rcx

    POSIX_PATH_DONE [rbp - GOP_POWN]
    pop rbx
    leave
    ret

.open_failed:
    mov edi, dword [rbp - GOP_ERRNO]
    test edi, edi
    jz .open_gerr
    ; Decode path C-string to str for .filename attribute (matches CPython)
    mov rdi, [rbp - GOP_PATH]
    call gdbm_str_from_locale
    ERR_NULL .open_fail_done
    mov [rbp - GOP_FSTR], rax
    mov edi, dword [rbp - GOP_ERRNO]
    mov rsi, rax
    call gdbm_set_from_errno
    mov rdi, [rbp - GOP_FSTR]
    test rdi, rdi
    jz .open_fail_done
    call obj_decref
    jmp .open_fail_done
.open_gerr:
    mov edi, dword [rbp - GOP_GERR]
    lea rsi, [rel gd_err_open]
    call gdbm_set_error_msg
.open_fail_done:
    POSIX_PATH_DONE [rbp - GOP_POWN]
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
END_FUNC gdbm_open_fn

;; ============================================================================
;; gdbm_make_error_type() -> rax = heap exception class _gdbm.error(OSError)
;; ============================================================================
GME_NAME  equ 8
GME_BASES equ 16
GME_NS    equ 24
GME_KEY   equ 32
GME_VAL   equ 40
GME_RES   equ 48
GME_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL gdbm_make_error_type, GME_FRAME
    lea rdi, [rel gd_n_error]
    call str_from_cstr_heap
    mov [rbp - GME_NAME], rax

    mov edi, 1
    call tuple_new
    mov [rbp - GME_BASES], rax
    lea rcx, [rel exc_OSError_type]
    INCREF rcx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    call dict_new
    mov [rbp - GME_NS], rax

    ; __module__ = "_gdbm"
    lea rdi, [rel gd_n_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - GME_KEY], rax
    lea rdi, [rel gd_n_module]
    call str_from_cstr_heap
    mov [rbp - GME_VAL], rax
    mov rdi, [rbp - GME_NS]
    mov rsi, [rbp - GME_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - GME_KEY]
    call obj_decref
    mov rdi, [rbp - GME_VAL]
    call obj_decref

    ; __qualname__ = "error"
    lea rdi, [rel gd_n_dunder_qname]
    call str_from_cstr_heap
    mov [rbp - GME_KEY], rax
    mov rdi, [rbp - GME_NS]
    mov rsi, rax
    mov rdx, [rbp - GME_NAME]
    call dict_set_str
    mov rdi, [rbp - GME_KEY]
    call obj_decref

    mov rdi, [rbp - GME_NAME]
    mov rsi, [rbp - GME_BASES]
    mov rdx, [rbp - GME_NS]
    call type_from_parts
    mov [rbp - GME_RES], rax

    mov rdi, [rbp - GME_NAME]
    call obj_decref
    mov rdi, [rbp - GME_BASES]
    call obj_decref
    mov rdi, [rbp - GME_NS]
    call obj_decref

    mov rax, [rbp - GME_RES]
    leave
    ret
END_FUNC gdbm_make_error_type

;; ============================================================================
;; gdbm_module_create() -> rax = PyModuleObject*, or 0 on error
;; ============================================================================
GMC_KEY   equ 8
GMC_VAL   equ 16
GMC_VER   equ 24
GMC_FRAME equ 32                        ; + 2 pushes = 48, 16-aligned
global gdbm_module_create
DEF_FUNC gdbm_module_create, GMC_FRAME
    push rbx
    push r12

    ; 1. Populate gdbm_type.tp_dict
    call dict_new
    test rax, rax
    jz .fail
    mov rbx, rax

    ; add_method_to_dict_checked(dict, name, fn, min_args, max_args)
    mov rdi, rbx
    lea rsi, [rel gd_n_close]
    lea rdx, [rel gdbm_m_close]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_keys]
    lea rdx, [rel gdbm_m_keys]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_firstkey]
    lea rdx, [rel gdbm_m_firstkey]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_nextkey]
    lea rdx, [rel gdbm_m_nextkey]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_reorganize]
    lea rdx, [rel gdbm_m_reorganize]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_sync]
    lea rdx, [rel gdbm_m_sync]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_get]
    lea rdx, [rel gdbm_m_get]
    mov ecx, 2
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_setdefault]
    lea rdx, [rel gdbm_m_setdefault]
    mov ecx, 2
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_enter]
    lea rdx, [rel gdbm_m_enter]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_exit]
    lea rdx, [rel gdbm_m_exit]
    mov ecx, 1
    mov r8d, 4
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_len]
    lea rdx, [rel gdbm_m_len]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_bool]
    lea rdx, [rel gdbm_m_bool]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_contains]
    lea rdx, [rel gdbm_m_contains]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_getitem]
    lea rdx, [rel gdbm_m_getitem]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_setitem]
    lea rdx, [rel gdbm_m_setitem]
    mov ecx, 3
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel gd_n_delitem]
    lea rdx, [rel gdbm_m_delitem]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    lea rax, [rel gdbm_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 2. Create _gdbm.error(OSError)
    call gdbm_make_error_type
    test rax, rax
    jz .fail
    mov [rel gdbm_error_type], rax
    INCREF rax                          ; one immortal ref stays in global

    ; 3. Build _gdbm module dict
    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; error
    lea rdi, [rel gd_n_error]
    call str_from_cstr_heap
    mov [rbp - GMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rel gdbm_error_type]
    call dict_set_str
    mov rdi, [rbp - GMC_KEY]
    call obj_decref
    mov rdi, [rel gdbm_error_type]
    call obj_decref                     ; release creator's extra ref

    ; open(filename, flags='r', mode=0o666)
    lea rdi, [rel gdbm_open_fn]
    lea rsi, [rel gd_n_open]
    mov edx, 1
    mov ecx, 3
    call builtin_func_new_checked
    mov [rbp - GMC_VAL], rax
    lea rdi, [rel gd_n_open]
    call str_from_cstr_heap
    mov [rbp - GMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - GMC_VAL]
    call dict_set_str
    mov rdi, [rbp - GMC_KEY]
    call obj_decref
    mov rdi, [rbp - GMC_VAL]
    call obj_decref

    ; open_flags = "rwcnfsu"
    lea rdi, [rel gd_v_open_flags]
    call str_from_cstr_heap
    mov [rbp - GMC_VAL], rax
    lea rdi, [rel gd_n_open_flags]
    call str_from_cstr_heap
    mov [rbp - GMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - GMC_VAL]
    call dict_set_str
    mov rdi, [rbp - GMC_KEY]
    call obj_decref
    mov rdi, [rbp - GMC_VAL]
    call obj_decref

    ; _GDBM_VERSION = (major, minor, patch)
    mov edi, 3
    call tuple_new
    mov [rbp - GMC_VER], rax
    lea rbx, [rel gdbm_version_number]
    movsxd rdi, dword [rbx]
    call int_from_i64
    V_PACK rax, rdx
    mov rcx, [rbp - GMC_VER]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax

    movsxd rdi, dword [rbx + 4]
    call int_from_i64
    V_PACK rax, rdx
    mov rcx, [rbp - GMC_VER]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax

    movsxd rdi, dword [rbx + 8]
    call int_from_i64
    V_PACK rax, rdx
    mov rcx, [rbp - GMC_VER]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 16], rax

    lea rdi, [rel gd_n_version]
    call str_from_cstr_heap
    mov [rbp - GMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - GMC_VER]
    call dict_set_str
    mov rdi, [rbp - GMC_KEY]
    call obj_decref
    mov rdi, [rbp - GMC_VER]
    call obj_decref

    ; 4. Wrap dict in PyModuleObject
    lea rdi, [rel gd_n_module]
    call str_from_cstr_heap
    mov [rbp - GMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - GMC_KEY]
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
END_FUNC gdbm_module_create

section .data
align 8
gdbm_number_methods:
    dq 0                                ; nb_add
    dq 0                                ; nb_subtract
    dq 0                                ; nb_multiply
    dq 0                                ; nb_remainder
    dq 0                                ; nb_divmod
    dq 0                                ; nb_power
    dq 0                                ; nb_negative
    dq 0                                ; nb_positive
    dq 0                                ; nb_absolute
    dq gdbm_bool                        ; nb_bool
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
gdbm_sequence_methods:
    dq 0                                ; sq_length
    dq 0                                ; sq_concat
    dq 0                                ; sq_repeat
    dq 0                                ; sq_item
    dq 0                                ; sq_ass_item
    dq gdbm_contains                    ; sq_contains
    dq 0                                ; sq_inplace_concat
    dq 0                                ; sq_inplace_repeat

align 8
gdbm_mapping_methods:
    dq gdbm_length                      ; mp_length
    dq gdbm_subscript                   ; mp_subscript
    dq gdbm_ass_sub                     ; mp_ass_subscript

align 8
global gdbm_type
gdbm_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq gd_tp_name                       ; tp_name
    dq PyGdbmObject_size                ; tp_basicsize
    dq gdbm_dealloc                     ; tp_dealloc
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
    dq gdbm_number_methods              ; tp_as_number
    dq gdbm_sequence_methods            ; tp_as_sequence
    dq gdbm_mapping_methods             ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict (set in gdbm_module_create)
    dq 0                                ; tp_mro
    dq 0                                ; tp_flags (non-basetype, non-GC)
    dq 0                                ; tp_bases
    dq 0                                ; tp_traverse
    dq 0                                ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer

section .rodata
gd_empty_cstr:        db 0
gd_n_module:          db "_gdbm", 0
gd_tp_name:           db "_gdbm.gdbm", 0
gd_n_error:           db "error", 0
gd_n_open:            db "open", 0
gd_n_open_flags:      db "open_flags", 0
gd_v_open_flags:      db "rwcnfsu", 0
gd_n_version:         db "_GDBM_VERSION", 0
gd_n_close:           db "close", 0
gd_n_keys:            db "keys", 0
gd_n_firstkey:        db "firstkey", 0
gd_n_nextkey:         db "nextkey", 0
gd_n_reorganize:      db "reorganize", 0
gd_n_sync:            db "sync", 0
gd_n_get:             db "get", 0
gd_n_setdefault:      db "setdefault", 0
gd_n_enter:           db "__enter__", 0
gd_n_exit:            db "__exit__", 0
gd_n_len:             db "__len__", 0
gd_n_bool:            db "__bool__", 0
gd_n_contains:        db "__contains__", 0
gd_n_getitem:         db "__getitem__", 0
gd_n_setitem:         db "__setitem__", 0
gd_n_delitem:         db "__delitem__", 0
gd_n_dunder_mod:      db "__module__", 0
gd_n_dunder_qname:    db "__qualname__", 0
gd_s_utf8:            db "utf-8", 0
gd_s_surrogateescape: db "surrogateescape", 0

gd_err_closed:        db "GDBM object has already been closed", 0
gd_err_first_flag:    db "First flag must be one of 'r', 'w', 'c' or 'n'", 0
gd_err_datum_default: db "a bytes-like object or str is required", 0
gd_err_datum_assign:  db "gdbm mappings have bytes or string indices only", 0
gd_err_open:          db "gdbm_open() error", 0
gd_err_store:         db "gdbm_store() error", 0
gd_err_delete:        db "gdbm_delete() error", 0
gd_err_reorg:         db "gdbm_reorganize() error", 0
gd_err_count:         db "gdbm_count() error", 0
