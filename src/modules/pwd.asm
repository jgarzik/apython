; pwd.asm - native `pwd` module over libc NSS (<pwd.h>).
;
; Implements CPython 3.12's `pwd` extension:
;   - `pwd.struct_passwd` (7-element structseq)
;   - `pwd.getpwuid(uid)` -> struct_passwd (via getpwuid_r)
;   - `pwd.getpwnam(name)` -> struct_passwd (via getpwnam_r)
;   - `pwd.getpwall()` -> list[struct_passwd] (via setpwent/getpwent/endpwent)

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"
%include "errno.inc"


extern ap_free
extern ap_realloc
extern ap_strlen
extern builtin_func_new_checked
extern dict_new
extern dict_set_str
extern exc_KeyError_type
extern exc_MemoryError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_format
extern value_type
extern list_append
extern list_new
extern module_new
extern obj_as_index
extern obj_decref
extern posix_fs_decode_bytes
extern posix_path_arg
extern set_exception
extern str_from_cstr_heap
extern str_type
extern structseq_dealloc
extern structseq_getattr
extern structseq_init_type
extern structseq_new
extern structseq_repr
extern structseq_set
extern type_type

; --- libc <pwd.h> & <unistd.h> ---
extern endpwent
extern getpwent
extern getpwnam_r
extern getpwuid_r
extern setpwent
extern sysconf

; Linux x86-64 `struct passwd` field offsets (verified against <pwd.h>)
PW_NAME   equ 0
PW_PASSWD equ 8
PW_UID    equ 16
PW_GID    equ 20
PW_GECOS  equ 24
PW_DIR    equ 32
PW_SHELL  equ 40
PW_SIZE   equ 48

SC_GETPW_R_SIZE_MAX equ 70
PWD_DEFAULT_BUFSIZE equ 1024
PWD_MAX_BUFSIZE     equ (1 << 28)


section .bss
alignb 64
pwd_lock:       resd 1
alignb 4
pwd_inited:     resd 1

section .text

;; ============================================================================
;; pwd_cstr_or_none(rdi = const char * or 0) -> rax = owned PyObject* or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL pwd_cstr_or_none, 8      ; + 1 push = 16, 16-aligned
    push rbx
    test rdi, rdi
    jz .none
    mov rbx, rdi
    call ap_strlen
    mov rdi, rbx
    mov rsi, rax
    call posix_fs_decode_bytes          ; err: returned directly to caller
    pop rbx
    leave
    ret
.none:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
END_FUNC pwd_cstr_or_none

;; ============================================================================
;; pwd_id_to_val(edi = uint32_t uid/gid) -> rax = Value
;; Matches CPython _PyLong_FromUid / _PyLong_FromGid: (uid_t)-1 -> -1, else u32
;; ============================================================================
DEF_FUNC_LOCAL pwd_id_to_val, 0
    cmp edi, -1
    je .neg1
    mov eax, edi                        ; zero-extend u32 -> u64
    mov rdi, rax
    call val_from_i64
    leave
    ret
.neg1:
    mov rdi, -1
    call val_from_i64
    leave
    ret
END_FUNC pwd_id_to_val

;; ============================================================================
;; pwd_mkpwent(rdi = const struct passwd *) -> rax = struct_passwd or 0
;; Fails: 0
;; ============================================================================
MKE_PTR   equ 8
MKE_OBJ   equ 16
MKE_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pwd_mkpwent, MKE_FRAME
    push rbx
    push r12
    mov [rbp - MKE_PTR], rdi

    lea rdi, [rel struct_passwd_type]
    call structseq_new
    test rax, rax
    jz .fail
    mov [rbp - MKE_OBJ], rax
    mov rbx, rax
    mov r12, [rbp - MKE_PTR]

    ; 0: pw_name
    mov rdi, [r12 + PW_NAME]
    call pwd_cstr_or_none
    ERR_NULL .fail_obj
    mov rdi, rbx
    xor esi, esi
    mov rdx, rax
    call structseq_set

    ; 1: pw_passwd
    mov rdi, [r12 + PW_PASSWD]
    call pwd_cstr_or_none
    ERR_NULL .fail_obj
    mov rdi, rbx
    mov esi, 1
    mov rdx, rax
    call structseq_set

    ; 2: pw_uid
    mov edi, dword [r12 + PW_UID]
    call pwd_id_to_val
    mov rdi, rbx
    mov esi, 2
    mov rdx, rax
    call structseq_set

    ; 3: pw_gid
    mov edi, dword [r12 + PW_GID]
    call pwd_id_to_val
    mov rdi, rbx
    mov esi, 3
    mov rdx, rax
    call structseq_set

    ; 4: pw_gecos
    mov rdi, [r12 + PW_GECOS]
    call pwd_cstr_or_none
    ERR_NULL .fail_obj
    mov rdi, rbx
    mov esi, 4
    mov rdx, rax
    call structseq_set

    ; 5: pw_dir
    mov rdi, [r12 + PW_DIR]
    call pwd_cstr_or_none
    ERR_NULL .fail_obj
    mov rdi, rbx
    mov esi, 5
    mov rdx, rax
    call structseq_set

    ; 6: pw_shell
    mov rdi, [r12 + PW_SHELL]
    call pwd_cstr_or_none
    ERR_NULL .fail_obj
    mov rdi, rbx
    mov esi, 6
    mov rdx, rax
    call structseq_set

    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail_obj:
    mov rdi, rbx
    call obj_decref
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pwd_mkpwent

;; ============================================================================
;; pwd_getpwuid_fn(rdi = args, rsi = nargs) -> rax = struct_passwd or 0
;; pwd.getpwuid(uid, /)
;; ============================================================================
GPU_UID   equ 8
GPU_BUF   equ 16
GPU_BSZ   equ 24
GPU_RES   equ 32
GPU_PW    equ 80                        ; struct passwd (48 bytes: [rbp-80 .. rbp-32))
GPU_FRAME equ 80                        ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL pwd_getpwuid_fn, GPU_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "getpwuid() takes no keyword arguments", .fail

    mov rdi, [rdi]
    call obj_as_index                   ; err: checked via current_exception below (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .index_err

    ; Valid uid range: [-1, 0xFFFFFFFF]
    cmp rax, -1
    jl .key_not_found
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    jg .key_not_found
    mov [rbp - GPU_UID], rax

    mov edi, SC_GETPW_R_SIZE_MAX
    call sysconf wrt ..plt
    test rax, rax
    jg .have_sz
    mov rax, PWD_DEFAULT_BUFSIZE
.have_sz:
    mov [rbp - GPU_BSZ], rax
    mov qword [rbp - GPU_BUF], 0
    mov qword [rbp - GPU_RES], 0

.retry:
    mov rdi, [rbp - GPU_BUF]
    mov rsi, [rbp - GPU_BSZ]
    call ap_realloc
    test rax, rax
    jz .oom
    mov [rbp - GPU_BUF], rax

    mov edi, dword [rbp - GPU_UID]
    lea rsi, [rbp - GPU_PW]
    mov rdx, rax
    mov rcx, [rbp - GPU_BSZ]
    lea r8, [rbp - GPU_RES]
    call getpwuid_r wrt ..plt
    test eax, eax
    jz .got_status
    mov qword [rbp - GPU_RES], 0
    cmp eax, ERANGE
    jne .got_status
    mov rcx, [rbp - GPU_BSZ]
    cmp rcx, PWD_MAX_BUFSIZE
    jae .oom
    shl rcx, 1
    mov [rbp - GPU_BSZ], rcx
    jmp .retry

.got_status:
    mov rbx, [rbp - GPU_RES]
    test rbx, rbx
    jz .not_found_free
    mov rdi, rbx
    call pwd_mkpwent                    ; err: returned after freeing buffer
    mov r12, rax
    mov rdi, [rbp - GPU_BUF]
    call ap_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.not_found_free:
    mov rdi, [rbp - GPU_BUF]
    call ap_free
    jmp .key_not_found

.oom:
    mov rdi, [rbp - GPU_BUF]
    test rdi, rdi
    jz .oom_raise
    call ap_free
.oom_raise:
    FAIL exc_MemoryError_type, "out of memory", .fail

.index_err:
    ; CPython converts OverflowError from _Py_Uid_Converter to KeyError
    mov rax, [gs:ThreadState.current_exception]
    IS_OBJ_TYPE rax, exc_OverflowError_type
    jne .fail
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rax
    call obj_decref
.key_not_found:
    FAIL exc_KeyError_type, "getpwuid(): uid not found", .fail
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pwd_getpwuid_fn

;; ============================================================================
;; pwd_getpwnam_fn(rdi = args, rsi = nargs) -> rax = struct_passwd or 0
;; pwd.getpwnam(name, /)
;; ============================================================================
GPN_CSTR  equ 8
GPN_OWNED equ 16
GPN_BUF   equ 24
GPN_BSZ   equ 32
GPN_RES   equ 40
GPN_PW    equ 96                        ; struct passwd (48 bytes: [rbp-96 .. rbp-48))
GPN_FRAME equ 96                        ; + 2 pushes = 112, 16-aligned
DEF_FUNC_LOCAL pwd_getpwnam_fn, GPN_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "getpwnam() takes no keyword arguments", .fail

    mov rbx, [rdi]
    V_TEST_PTR rbx, rax
    ja .bad_type
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_type
.is_str:
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .fail
    mov [rbp - GPN_CSTR], rax
    mov [rbp - GPN_OWNED], rdx

    mov edi, SC_GETPW_R_SIZE_MAX
    call sysconf wrt ..plt
    test rax, rax
    jg .have_sz
    mov rax, PWD_DEFAULT_BUFSIZE
.have_sz:
    mov [rbp - GPN_BSZ], rax
    mov qword [rbp - GPN_BUF], 0
    mov qword [rbp - GPN_RES], 0

.retry:
    mov rdi, [rbp - GPN_BUF]
    mov rsi, [rbp - GPN_BSZ]
    call ap_realloc
    test rax, rax
    jz .oom
    mov [rbp - GPN_BUF], rax

    mov rdi, [rbp - GPN_CSTR]
    lea rsi, [rbp - GPN_PW]
    mov rdx, rax
    mov rcx, [rbp - GPN_BSZ]
    lea r8, [rbp - GPN_RES]
    call getpwnam_r wrt ..plt
    test eax, eax
    jz .got_status
    mov qword [rbp - GPN_RES], 0
    cmp eax, ERANGE
    jne .got_status
    mov rcx, [rbp - GPN_BSZ]
    cmp rcx, PWD_MAX_BUFSIZE
    jae .oom
    shl rcx, 1
    mov [rbp - GPN_BSZ], rcx
    jmp .retry

.got_status:
    mov rbx, [rbp - GPN_RES]
    test rbx, rbx
    jz .not_found_free
    mov rdi, rbx
    call pwd_mkpwent                    ; err: returned after cleanup
    mov r12, rax
    mov rdi, [rbp - GPN_BUF]
    call ap_free
    mov rdi, [rbp - GPN_OWNED]
    test rdi, rdi
    jz .ret_ok
    call obj_decref
.ret_ok:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.not_found_free:
    mov rdi, [rbp - GPN_BUF]
    call ap_free
    mov rdi, [rbp - GPN_OWNED]
    test rdi, rdi
    jz .key_err
    call obj_decref
.key_err:
    FAIL exc_KeyError_type, "getpwnam(): name not found", .fail

.oom:
    mov rdi, [rbp - GPN_BUF]
    test rdi, rdi
    jz .oom_owned
    call ap_free
.oom_owned:
    mov rdi, [rbp - GPN_OWNED]
    test rdi, rdi
    jz .oom_raise
    call obj_decref
.oom_raise:
    FAIL exc_MemoryError_type, "out of memory", .fail

.bad_type:
    mov rdi, rbx
    call value_type
    mov rdx, rax
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "getpwnam() argument must be str, not %A"
    call exc_format
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pwd_getpwnam_fn

;; ============================================================================
;; pwd_getpwall_fn(rdi = args, rsi = nargs) -> rax = list[struct_passwd] or 0
;; pwd.getpwall()
;; ============================================================================
GPA_LIST  equ 8
GPA_ITEM  equ 16
GPA_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pwd_getpwall_fn, GPA_FRAME
    NO_KEYWORDS_RET "getpwall() takes no keyword arguments", .fail
    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - GPA_LIST], rax

    RT_LOCK_GATED pwd_lock
    call setpwent wrt ..plt
.loop:
    call getpwent wrt ..plt
    test rax, rax
    jz .done_read
    mov rdi, rax
    call pwd_mkpwent
    ERR_NULL .fail_locked
    mov [rbp - GPA_ITEM], rax
    mov rdi, [rbp - GPA_LIST]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_item_locked
    mov rdi, [rbp - GPA_ITEM]
    call obj_decref
    jmp .loop

.done_read:
    call endpwent wrt ..plt
    RT_UNLOCK_GATED pwd_lock
    mov rax, [rbp - GPA_LIST]
    leave
    ret

.fail_item_locked:
    mov rdi, [rbp - GPA_ITEM]
    call obj_decref
.fail_locked:
    call endpwent wrt ..plt
    RT_UNLOCK_GATED pwd_lock
    mov rdi, [rbp - GPA_LIST]
    call obj_decref
.fail:
    RET_NULL
    leave
    ret
END_FUNC pwd_getpwall_fn

;; ============================================================================
;; pwd_module_create() -> rax = PyModuleObject* or 0
;; ============================================================================
PMC_KEY   equ 8
PMC_VAL   equ 16
PMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global pwd_module_create
DEF_FUNC pwd_module_create, PMC_FRAME
    push rbx
    push r12

    RT_LOCK_GATED pwd_lock
    cmp dword [rel pwd_inited], 0
    jne .type_ready
    lea rdi, [rel struct_passwd_type]
    call structseq_init_type
    mov dword [rel pwd_inited], 1
.type_ready:
    RT_UNLOCK_GATED pwd_lock

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; struct_passwd
    lea rdi, [rel pw_n_struct_passwd]
    call str_from_cstr_heap
    mov [rbp - PMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel struct_passwd_type]
    call dict_set_str
    mov rdi, [rbp - PMC_KEY]
    call obj_decref

    ; getpwuid(uid, /)
    lea rdi, [rel pwd_getpwuid_fn]
    lea rsi, [rel pw_n_getpwuid]
    mov edx, 1
    mov ecx, 1
    call builtin_func_new_checked
    mov [rbp - PMC_VAL], rax
    lea rdi, [rel pw_n_getpwuid]
    call str_from_cstr_heap
    mov [rbp - PMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PMC_VAL]
    call dict_set_str
    mov rdi, [rbp - PMC_KEY]
    call obj_decref
    mov rdi, [rbp - PMC_VAL]
    call obj_decref

    ; getpwnam(name, /)
    lea rdi, [rel pwd_getpwnam_fn]
    lea rsi, [rel pw_n_getpwnam]
    mov edx, 1
    mov ecx, 1
    call builtin_func_new_checked
    mov [rbp - PMC_VAL], rax
    lea rdi, [rel pw_n_getpwnam]
    call str_from_cstr_heap
    mov [rbp - PMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PMC_VAL]
    call dict_set_str
    mov rdi, [rbp - PMC_KEY]
    call obj_decref
    mov rdi, [rbp - PMC_VAL]
    call obj_decref

    ; getpwall()
    lea rdi, [rel pwd_getpwall_fn]
    lea rsi, [rel pw_n_getpwall]
    xor edx, edx
    xor ecx, ecx
    call builtin_func_new_checked
    mov [rbp - PMC_VAL], rax
    lea rdi, [rel pw_n_getpwall]
    call str_from_cstr_heap
    mov [rbp - PMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PMC_VAL]
    call dict_set_str
    mov rdi, [rbp - PMC_KEY]
    call obj_decref
    mov rdi, [rbp - PMC_VAL]
    call obj_decref

    ; Wrap dict in module
    lea rdi, [rel pw_n_module]
    call str_from_cstr_heap
    mov [rbp - PMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - PMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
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
END_FUNC pwd_module_create

section .rodata
pw_n_module:        db "pwd", 0
pw_n_struct_passwd: db "struct_passwd", 0
pw_n_getpwuid:      db "getpwuid", 0
pw_n_getpwnam:      db "getpwnam", 0
pw_n_getpwall:      db "getpwall", 0
pw_tname:           db "pwd.struct_passwd", 0

pw_f0: db "pw_name", 0
pw_f1: db "pw_passwd", 0
pw_f2: db "pw_uid", 0
pw_f3: db "pw_gid", 0
pw_f4: db "pw_gecos", 0
pw_f5: db "pw_dir", 0
pw_f6: db "pw_shell", 0

align 8
pwd_fields:
    dq pw_f0, 0
    dq pw_f1, 1
    dq pw_f2, 2
    dq pw_f3, 3
    dq pw_f4, 4
    dq pw_f5, 5
    dq pw_f6, 6

align 8
pwd_desc:
    dq 7                                ; n_in_sequence
    dq 7                                ; n_fields
    dq pwd_fields

section .data
align 8
global struct_passwd_type
struct_passwd_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq pw_tname
    dq PyTupleObject_size               ; no tail slots
    dq structseq_dealloc
    dq structseq_repr
    dq structseq_repr
    dq 0
    dq 0
    dq structseq_getattr
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_TUPLE_SUBCLASS
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                                ; tp_version
    dq 0                                ; tp_descr_get
    dq 0                                ; tp_descr_set
    dq pwd_desc                         ; STRUCTSEQ_DESC
