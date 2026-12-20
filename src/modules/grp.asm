; grp.asm - native `grp` module over libc NSS (<grp.h>).
;
; Implements CPython 3.12's `grp` extension:
;   - `grp.struct_group` (4-element structseq)
;   - `grp.getgrgid(id)` -> struct_group (via getgrgid_r)
;   - `grp.getgrnam(name)` -> struct_group (via getgrnam_r)
;   - `grp.getgrall()` -> list[struct_group] (via setgrent/getgrent/endgrent)

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"
%include "errno.inc"


extern ap_free
extern ap_realloc
extern str_data_cmp
extern ap_strlen
extern builtin_func_new_checked
extern builtin_func_new_kw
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

; --- libc <grp.h> & <unistd.h> ---
extern endgrent
extern getgrent
extern getgrgid_r
extern getgrnam_r
extern setgrent
extern sysconf

; Linux x86-64 `struct group` field offsets (verified against <grp.h>)
GR_NAME   equ 0
GR_PASSWD equ 8
GR_GID    equ 16
GR_MEM    equ 24
GR_SIZE   equ 32

SC_GETGR_R_SIZE_MAX equ 69
GRP_DEFAULT_BUFSIZE equ 1024
GRP_MAX_BUFSIZE     equ (1 << 28)


section .bss
alignb 64
grp_lock:       resd 1
alignb 4
grp_inited:     resd 1

section .text

;; ============================================================================
;; grp_cstr_or_none(rdi = const char * or 0) -> rax = owned PyObject* or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL grp_cstr_or_none, 8      ; + 1 push = 16, 16-aligned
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
END_FUNC grp_cstr_or_none

;; ============================================================================
;; grp_gid_to_val(edi = uint32_t gid) -> rax = Value
;; ============================================================================
DEF_FUNC_LOCAL grp_gid_to_val, 0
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
END_FUNC grp_gid_to_val

;; ============================================================================
;; grp_parse_one_arg(rdi = args, rsi = nargs, rdx = expected_kw_cstr)
;;   -> rax = arg Value, or 0 on TypeError
;; Fails: 0
;; ============================================================================
POA_ARGS  equ 8
POA_KW    equ 16
POA_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL grp_parse_one_arg, POA_FRAME
    mov [rbp - POA_ARGS], rdi
    mov [rbp - POA_KW], rdx
    mov r8, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0

    test r8, r8
    jz .pos_only
    mov rcx, [r8 + PyTupleObject.ob_size]
    test rcx, rcx
    jz .pos_only

    ; Must have exactly 1 arg total and 1 keyword arg matching expected name.
    cmp rcx, 1
    jne .bad_kw
    cmp rsi, 1
    jne .bad_arity
    mov rax, [r8 + PyTupleObject.ob_item]
    mov rax, [rax]                      ; kw_names[0] (PyStrObject*)
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rbp - POA_KW]
    call str_data_cmp
    test eax, eax
    jnz .bad_kw
    mov rax, [rbp - POA_ARGS]
    mov rax, [rax]
    leave
    ret

.pos_only:
    cmp rsi, 1
    jne .bad_arity
    mov rax, [rdi]
    leave
    ret

.bad_kw:
    FAIL exc_TypeError_type, "unexpected keyword argument", .fail
.bad_arity:
    FAIL exc_TypeError_type, "takes exactly one argument", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC grp_parse_one_arg

;; ============================================================================
;; grp_mkgrent(rdi = const struct group *) -> rax = struct_group or 0
;; Fails: 0
;; ============================================================================
MKG_PTR   equ 8
MKG_OBJ   equ 16
MKG_MEM   equ 24
MKG_ITEM  equ 32
MKG_FRAME equ 32                        ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL grp_mkgrent, MKG_FRAME
    push rbx
    push r12
    mov [rbp - MKG_PTR], rdi

    lea rdi, [rel struct_group_type]
    call structseq_new
    test rax, rax
    jz .fail
    mov [rbp - MKG_OBJ], rax
    mov rbx, rax

    xor edi, edi
    call list_new
    test rax, rax
    jz .fail_obj
    mov [rbp - MKG_MEM], rax

    ; Populate gr_mem list from char **gr_mem
    mov rax, [rbp - MKG_PTR]
    mov r12, [rax + GR_MEM]
    test r12, r12
    jz .mem_done
.mem_loop:
    mov rdi, [r12]
    test rdi, rdi
    jz .mem_done
    call grp_cstr_or_none
    ERR_NULL .fail_mem
    mov [rbp - MKG_ITEM], rax
    mov rdi, [rbp - MKG_MEM]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_mem_item
    mov rdi, [rbp - MKG_ITEM]
    call obj_decref
    add r12, 8
    jmp .mem_loop

.mem_done:
    mov r12, [rbp - MKG_PTR]

    ; 0: gr_name
    mov rdi, [r12 + GR_NAME]
    call grp_cstr_or_none
    ERR_NULL .fail_mem
    mov rdi, rbx
    xor esi, esi
    mov rdx, rax
    call structseq_set

    ; 1: gr_passwd
    mov rdi, [r12 + GR_PASSWD]
    call grp_cstr_or_none
    ERR_NULL .fail_mem
    mov rdi, rbx
    mov esi, 1
    mov rdx, rax
    call structseq_set

    ; 2: gr_gid
    mov edi, dword [r12 + GR_GID]
    call grp_gid_to_val
    mov rdi, rbx
    mov esi, 2
    mov rdx, rax
    call structseq_set

    ; 3: gr_mem (transfers ownership of MKG_MEM to structseq)
    mov rdi, rbx
    mov esi, 3
    mov rdx, [rbp - MKG_MEM]
    call structseq_set

    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.fail_mem_item:
    mov rdi, [rbp - MKG_ITEM]
    call obj_decref
.fail_mem:
    mov rdi, [rbp - MKG_MEM]
    call obj_decref
.fail_obj:
    mov rdi, rbx
    call obj_decref
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC grp_mkgrent

;; ============================================================================
;; grp_getgrgid_fn(rdi = args, rsi = nargs) -> rax = struct_group or 0
;; grp.getgrgid(id)
;; ============================================================================
GGG_GID   equ 8
GGG_BUF   equ 16
GGG_BSZ   equ 24
GGG_RES   equ 32
GGG_GR    equ 64                        ; struct group (32 bytes: [rbp-64 .. rbp-32))
GGG_FRAME equ 64                        ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL grp_getgrgid_fn, GGG_FRAME
    push rbx
    push r12

    lea rdx, [rel gr_kw_id]
    call grp_parse_one_arg
    ERR_NULL .fail

    mov rdi, rax
    call obj_as_index                   ; err: checked via current_exception below (-1 is valid)
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail

    ; Valid gid range: [-1, 0xFFFFFFFF]; out-of-range raises OverflowError
    cmp rax, -1
    jl .overflow
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    jg .overflow
    mov [rbp - GGG_GID], rax

    mov edi, SC_GETGR_R_SIZE_MAX
    call sysconf wrt ..plt
    test rax, rax
    jg .have_sz
    mov rax, GRP_DEFAULT_BUFSIZE
.have_sz:
    mov [rbp - GGG_BSZ], rax
    mov qword [rbp - GGG_BUF], 0
    mov qword [rbp - GGG_RES], 0

.retry:
    mov rdi, [rbp - GGG_BUF]
    mov rsi, [rbp - GGG_BSZ]
    call ap_realloc
    test rax, rax
    jz .oom
    mov [rbp - GGG_BUF], rax

    mov edi, dword [rbp - GGG_GID]
    lea rsi, [rbp - GGG_GR]
    mov rdx, rax
    mov rcx, [rbp - GGG_BSZ]
    lea r8, [rbp - GGG_RES]
    call getgrgid_r wrt ..plt
    test eax, eax
    jz .got_status
    mov qword [rbp - GGG_RES], 0
    cmp eax, ERANGE
    jne .got_status
    mov rcx, [rbp - GGG_BSZ]
    cmp rcx, GRP_MAX_BUFSIZE
    jae .oom
    shl rcx, 1
    mov [rbp - GGG_BSZ], rcx
    jmp .retry

.got_status:
    mov rbx, [rbp - GGG_RES]
    test rbx, rbx
    jz .not_found_free
    mov rdi, rbx
    call grp_mkgrent                    ; err: returned after freeing buffer
    mov r12, rax
    mov rdi, [rbp - GGG_BUF]
    call ap_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.not_found_free:
    mov rdi, [rbp - GGG_BUF]
    call ap_free
    FAIL exc_KeyError_type, "getgrgid(): gid not found", .fail

.oom:
    mov rdi, [rbp - GGG_BUF]
    test rdi, rdi
    jz .oom_raise
    call ap_free
.oom_raise:
    FAIL exc_MemoryError_type, "out of memory", .fail

.overflow:
    FAIL exc_OverflowError_type, "gid is out of range", .fail
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC grp_getgrgid_fn

;; ============================================================================
;; grp_getgrnam_fn(rdi = args, rsi = nargs) -> rax = struct_group or 0
;; grp.getgrnam(name)
;; ============================================================================
GGN_CSTR  equ 8
GGN_OWNED equ 16
GGN_BUF   equ 24
GGN_BSZ   equ 32
GGN_RES   equ 40
GGN_GR    equ 80                        ; struct group (32 bytes: [rbp-80 .. rbp-48))
GGN_FRAME equ 80                        ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL grp_getgrnam_fn, GGN_FRAME
    push rbx
    push r12

    lea rdx, [rel gr_kw_name]
    call grp_parse_one_arg
    ERR_NULL .fail

    mov rbx, rax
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
    mov [rbp - GGN_CSTR], rax
    mov [rbp - GGN_OWNED], rdx

    mov edi, SC_GETGR_R_SIZE_MAX
    call sysconf wrt ..plt
    test rax, rax
    jg .have_sz
    mov rax, GRP_DEFAULT_BUFSIZE
.have_sz:
    mov [rbp - GGN_BSZ], rax
    mov qword [rbp - GGN_BUF], 0
    mov qword [rbp - GGN_RES], 0

.retry:
    mov rdi, [rbp - GGN_BUF]
    mov rsi, [rbp - GGN_BSZ]
    call ap_realloc
    test rax, rax
    jz .oom
    mov [rbp - GGN_BUF], rax

    mov rdi, [rbp - GGN_CSTR]
    lea rsi, [rbp - GGN_GR]
    mov rdx, rax
    mov rcx, [rbp - GGN_BSZ]
    lea r8, [rbp - GGN_RES]
    call getgrnam_r wrt ..plt
    test eax, eax
    jz .got_status
    mov qword [rbp - GGN_RES], 0
    cmp eax, ERANGE
    jne .got_status
    mov rcx, [rbp - GGN_BSZ]
    cmp rcx, GRP_MAX_BUFSIZE
    jae .oom
    shl rcx, 1
    mov [rbp - GGN_BSZ], rcx
    jmp .retry

.got_status:
    mov rbx, [rbp - GGN_RES]
    test rbx, rbx
    jz .not_found_free
    mov rdi, rbx
    call grp_mkgrent                    ; err: returned after cleanup
    mov r12, rax
    mov rdi, [rbp - GGN_BUF]
    call ap_free
    mov rdi, [rbp - GGN_OWNED]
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
    mov rdi, [rbp - GGN_BUF]
    call ap_free
    mov rdi, [rbp - GGN_OWNED]
    test rdi, rdi
    jz .key_err
    call obj_decref
.key_err:
    FAIL exc_KeyError_type, "getgrnam(): name not found", .fail

.oom:
    mov rdi, [rbp - GGN_BUF]
    test rdi, rdi
    jz .oom_owned
    call ap_free
.oom_owned:
    mov rdi, [rbp - GGN_OWNED]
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
    CSTRING rsi, "getgrnam() argument 'name' must be str, not %A"
    call exc_format
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC grp_getgrnam_fn

;; ============================================================================
;; grp_getgrall_fn(rdi = args, rsi = nargs) -> rax = list[struct_group] or 0
;; grp.getgrall()
;; ============================================================================
GGA_LIST  equ 8
GGA_ITEM  equ 16
GGA_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL grp_getgrall_fn, GGA_FRAME
    NO_KEYWORDS_RET "getgrall() takes no keyword arguments", .fail
    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - GGA_LIST], rax

    RT_LOCK_GATED grp_lock
    call setgrent wrt ..plt
.loop:
    call getgrent wrt ..plt
    test rax, rax
    jz .done_read
    mov rdi, rax
    call grp_mkgrent
    ERR_NULL .fail_locked
    mov [rbp - GGA_ITEM], rax
    mov rdi, [rbp - GGA_LIST]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_item_locked
    mov rdi, [rbp - GGA_ITEM]
    call obj_decref
    jmp .loop

.done_read:
    call endgrent wrt ..plt
    RT_UNLOCK_GATED grp_lock
    mov rax, [rbp - GGA_LIST]
    leave
    ret

.fail_item_locked:
    mov rdi, [rbp - GGA_ITEM]
    call obj_decref
.fail_locked:
    call endgrent wrt ..plt
    RT_UNLOCK_GATED grp_lock
    mov rdi, [rbp - GGA_LIST]
    call obj_decref
.fail:
    RET_NULL
    leave
    ret
END_FUNC grp_getgrall_fn

;; ============================================================================
;; grp_module_create() -> rax = PyModuleObject* or 0
;; ============================================================================
GMC_KEY   equ 8
GMC_VAL   equ 16
GMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global grp_module_create
DEF_FUNC grp_module_create, GMC_FRAME
    push rbx
    push r12

    RT_LOCK_GATED grp_lock
    cmp dword [rel grp_inited], 0
    jne .type_ready
    lea rdi, [rel struct_group_type]
    call structseq_init_type
    mov dword [rel grp_inited], 1
.type_ready:
    RT_UNLOCK_GATED grp_lock

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; struct_group
    lea rdi, [rel gr_n_struct_group]
    call str_from_cstr_heap
    mov [rbp - GMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel struct_group_type]
    call dict_set_str
    mov rdi, [rbp - GMC_KEY]
    call obj_decref

    ; getgrgid(id)
    lea rdi, [rel grp_getgrgid_fn]
    lea rsi, [rel gr_n_getgrgid]
    call builtin_func_new_kw
    mov [rbp - GMC_VAL], rax
    lea rdi, [rel gr_n_getgrgid]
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

    ; getgrnam(name)
    lea rdi, [rel grp_getgrnam_fn]
    lea rsi, [rel gr_n_getgrnam]
    call builtin_func_new_kw
    mov [rbp - GMC_VAL], rax
    lea rdi, [rel gr_n_getgrnam]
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

    ; getgrall()
    lea rdi, [rel grp_getgrall_fn]
    lea rsi, [rel gr_n_getgrall]
    xor edx, edx
    xor ecx, ecx
    call builtin_func_new_checked
    mov [rbp - GMC_VAL], rax
    lea rdi, [rel gr_n_getgrall]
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

    ; Wrap dict in module
    lea rdi, [rel gr_n_module]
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
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC grp_module_create

section .rodata
gr_n_module:       db "grp", 0
gr_n_struct_group: db "struct_group", 0
gr_n_getgrgid:     db "getgrgid", 0
gr_n_getgrnam:     db "getgrnam", 0
gr_n_getgrall:     db "getgrall", 0
gr_tname:          db "grp.struct_group", 0
gr_kw_id:          db "id", 0
gr_kw_name:        db "name", 0

gr_f0: db "gr_name", 0
gr_f1: db "gr_passwd", 0
gr_f2: db "gr_gid", 0
gr_f3: db "gr_mem", 0

align 8
grp_fields:
    dq gr_f0, 0
    dq gr_f1, 1
    dq gr_f2, 2
    dq gr_f3, 3

align 8
grp_desc:
    dq 4                                ; n_in_sequence
    dq 4                                ; n_fields
    dq grp_fields

section .data
align 8
global struct_group_type
struct_group_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq gr_tname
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
    dq grp_desc                         ; STRUCTSEQ_DESC
