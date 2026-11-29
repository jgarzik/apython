; spwd.asm - native `spwd` module over libc <shadow.h>.
;
; Implements CPython 3.12's `spwd` extension:
;   - `spwd.struct_spwd` (9-element structseq + backward-compat `sp_nam`/`sp_pwd`)
;   - `spwd.getspnam(name)` -> struct_spwd
;   - `spwd.getspall()` -> list[struct_spwd]

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"

ASM_INIT

extern ap_strlen
extern builtin_func_new_checked
extern dict_new
extern dict_set_str
extern exc_KeyError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern int_from_i64
extern list_append
extern list_new
extern module_new
extern none_singleton
extern obj_decref
extern set_exception
extern set_oserror
extern str_from_cstr_heap
extern str_type
extern structseq_dealloc
extern structseq_getattr
extern structseq_init_type
extern structseq_new
extern structseq_repr
extern structseq_set
extern type_type

; --- libc <shadow.h> ---
extern __errno_location
extern endspent
extern getspent
extern getspnam
extern setspent

; Linux x86-64 `struct spwd` field offsets (verified against <shadow.h>)
SPWD_NAMP   equ 0
SPWD_PWDP   equ 8
SPWD_LSTCHG equ 16
SPWD_MIN    equ 24
SPWD_MAX    equ 32
SPWD_WARN   equ 40
SPWD_INACT  equ 48
SPWD_EXPIRE equ 56
SPWD_FLAG   equ 64

EACCES_VAL  equ 13

section .bss
alignb 64
spwd_lock:      resd 1
alignb 4
spwd_inited:    resd 1

section .text

;; ============================================================================
;; spwd_mkspent(rdi = const struct spwd *) -> rax = struct_spwd or 0
;; Fails: 0
;; ============================================================================
MKS_PTR   equ 8
MKS_OBJ   equ 16
MKS_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL spwd_mkspent, MKS_FRAME
    push rbx
    push r12
    mov [rbp - MKS_PTR], rdi

    lea rdi, [rel struct_spwd_type]
    call structseq_new
    test rax, rax
    jz .fail
    mov [rbp - MKS_OBJ], rax
    mov rbx, rax
    mov r12, [rbp - MKS_PTR]

    ; field 0: sp_namp (str or None)
    mov rdi, [r12 + SPWD_NAMP]
    call spwd_cstr_or_none
    test rax, rax
    jz .fail_obj
    mov rdi, rbx
    xor esi, esi
    mov rdx, rax
    call structseq_set

    ; field 1: sp_pwdp (str or None)
    mov rdi, [r12 + SPWD_PWDP]
    call spwd_cstr_or_none
    test rax, rax
    jz .fail_obj
    mov rdi, rbx
    mov esi, 1
    mov rdx, rax
    call structseq_set

    ; fields 2..8: sp_lstchg, sp_min, sp_max, sp_warn, sp_inact, sp_expire, sp_flag
    mov rdi, [r12 + SPWD_LSTCHG]
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rbx
    mov esi, 2
    mov rdx, rax
    call structseq_set

    mov rdi, [r12 + SPWD_MIN]
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rbx
    mov esi, 3
    mov rdx, rax
    call structseq_set

    mov rdi, [r12 + SPWD_MAX]
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rbx
    mov esi, 4
    mov rdx, rax
    call structseq_set

    mov rdi, [r12 + SPWD_WARN]
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rbx
    mov esi, 5
    mov rdx, rax
    call structseq_set

    mov rdi, [r12 + SPWD_INACT]
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rbx
    mov esi, 6
    mov rdx, rax
    call structseq_set

    mov rdi, [r12 + SPWD_EXPIRE]
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rbx
    mov esi, 7
    mov rdx, rax
    call structseq_set

    mov rdi, [r12 + SPWD_FLAG]
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rbx
    mov esi, 8
    mov rdx, rax
    call structseq_set

    ; fields 9..10: backward-compat named-only aliases sp_nam, sp_pwd
    mov rdi, [r12 + SPWD_NAMP]
    call spwd_cstr_or_none
    test rax, rax
    jz .fail_obj
    mov rdi, rbx
    mov esi, 9
    mov rdx, rax
    call structseq_set

    mov rdi, [r12 + SPWD_PWDP]
    call spwd_cstr_or_none
    test rax, rax
    jz .fail_obj
    mov rdi, rbx
    mov esi, 10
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
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC spwd_mkspent

;; ============================================================================
;; spwd_cstr_or_none(rdi = const char * or 0) -> rax = owned PyObject* or 0
;; ============================================================================
DEF_FUNC_LOCAL spwd_cstr_or_none, 0
    test rdi, rdi
    jz .none
    call str_from_cstr_heap
    leave
    ret
.none:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
END_FUNC spwd_cstr_or_none

;; ============================================================================
;; spwd_getspnam_fn(rdi = args, rsi = nargs) -> rax = struct_spwd or 0
;; spwd.getspnam(name)
;; ============================================================================
GSN_NAME  equ 8
GSN_RES   equ 16
GSN_ERR   equ 24
GSN_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL spwd_getspnam_fn, GSN_FRAME
    push rbx
    NO_KEYWORDS_RET "getspnam() takes no keyword arguments", .fail
    mov rbx, [rdi]
    V_TEST_PTR rbx, rax
    ja .bad_type
    test rbx, rbx
    jz .bad_type
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_type
.is_str:
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul
    lea rax, [rbx + PyStrObject.data]
    mov [rbp - GSN_NAME], rax

    RT_LOCK_GATED spwd_lock
    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbp - GSN_NAME]
    call getspnam wrt ..plt
    test rax, rax
    jz .not_found
    mov rdi, rax
    call spwd_mkspent                   ; err: returned directly to caller after unlock
    mov [rbp - GSN_RES], rax
    RT_UNLOCK_GATED spwd_lock
    mov rax, [rbp - GSN_RES]
    pop rbx
    leave
    ret

.not_found:
    call __errno_location wrt ..plt
    mov eax, dword [rax]
    mov [rbp - GSN_ERR], rax
    RT_UNLOCK_GATED spwd_lock
    mov edi, dword [rbp - GSN_ERR]
    cmp edi, EACCES_VAL
    jne .key_err
    xor esi, esi
    call set_oserror
    jmp .fail
.key_err:
    FAIL exc_KeyError_type, "getspnam(): name not found", .fail
.bad_type:
    FAIL exc_TypeError_type, "getspnam() argument must be str", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC spwd_getspnam_fn

;; ============================================================================
;; spwd_getspall_fn(rdi = args, rsi = nargs) -> rax = list[struct_spwd] or 0
;; spwd.getspall()
;; ============================================================================
GSA_LIST  equ 8
GSA_ITEM  equ 16
GSA_ERR   equ 24
GSA_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL spwd_getspall_fn, GSA_FRAME
    NO_KEYWORDS_RET "getspall() takes no keyword arguments", .fail
    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - GSA_LIST], rax

    RT_LOCK_GATED spwd_lock
    call __errno_location wrt ..plt
    mov dword [rax], 0
    call setspent wrt ..plt
.loop:
    call __errno_location wrt ..plt
    mov dword [rax], 0
    call getspent wrt ..plt
    test rax, rax
    jz .done_read
    mov rdi, rax
    call spwd_mkspent
    ERR_NULL .fail_locked
    mov [rbp - GSA_ITEM], rax
    mov rdi, [rbp - GSA_LIST]
    mov rsi, rax
    call list_append
    ERR_M1 .fail_item_locked
    mov rdi, [rbp - GSA_ITEM]
    call obj_decref
    jmp .loop

.done_read:
    call __errno_location wrt ..plt
    mov eax, dword [rax]
    mov [rbp - GSA_ERR], rax
    call endspent wrt ..plt
    RT_UNLOCK_GATED spwd_lock
    mov edi, dword [rbp - GSA_ERR]
    cmp edi, EACCES_VAL
    je .perm_err
    mov rax, [rbp - GSA_LIST]
    leave
    ret

.perm_err:
    mov rdi, [rbp - GSA_LIST]
    call obj_decref
    mov edi, EACCES_VAL
    xor esi, esi
    call set_oserror
    jmp .fail
.fail_item_locked:
    mov rdi, [rbp - GSA_ITEM]
    call obj_decref
.fail_locked:
    call endspent wrt ..plt
    RT_UNLOCK_GATED spwd_lock
    mov rdi, [rbp - GSA_LIST]
    call obj_decref
.fail:
    xor eax, eax
    leave
    ret
END_FUNC spwd_getspall_fn

;; ============================================================================
;; spwd_module_create() -> rax = PyModuleObject* or 0
;; ============================================================================
SMC_KEY   equ 8
SMC_VAL   equ 16
SMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global spwd_module_create
DEF_FUNC spwd_module_create, SMC_FRAME
    push rbx
    push r12

    cmp dword [rel spwd_inited], 0
    jne .type_ready
    lea rdi, [rel struct_spwd_type]
    call structseq_init_type
    mov dword [rel spwd_inited], 1
.type_ready:

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; struct_spwd
    lea rdi, [rel sp_n_struct_spwd]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel struct_spwd_type]
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref

    ; getspnam(name)
    lea rdi, [rel spwd_getspnam_fn]
    lea rsi, [rel sp_n_getspnam]
    mov edx, 1
    mov ecx, 1
    call builtin_func_new_checked
    mov [rbp - SMC_VAL], rax
    lea rdi, [rel sp_n_getspnam]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rdi, [rbp - SMC_VAL]
    call obj_decref

    ; getspall()
    lea rdi, [rel spwd_getspall_fn]
    lea rsi, [rel sp_n_getspall]
    xor edx, edx
    xor ecx, ecx
    call builtin_func_new_checked
    mov [rbp - SMC_VAL], rax
    lea rdi, [rel sp_n_getspall]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rdi, [rbp - SMC_VAL]
    call obj_decref

    ; Wrap dict in module
    lea rdi, [rel sp_n_module]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - SMC_KEY]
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
END_FUNC spwd_module_create

section .rodata
sp_n_module:      db "spwd", 0
sp_n_struct_spwd: db "struct_spwd", 0
sp_n_getspnam:    db "getspnam", 0
sp_n_getspall:    db "getspall", 0
sp_tname:         db "spwd.struct_spwd", 0

sp_f0:  db "sp_namp", 0
sp_f1:  db "sp_pwdp", 0
sp_f2:  db "sp_lstchg", 0
sp_f3:  db "sp_min", 0
sp_f4:  db "sp_max", 0
sp_f5:  db "sp_warn", 0
sp_f6:  db "sp_inact", 0
sp_f7:  db "sp_expire", 0
sp_f8:  db "sp_flag", 0
sp_f9:  db "sp_nam", 0
sp_f10: db "sp_pwd", 0

align 8
spwd_fields:
    dq sp_f0,  0
    dq sp_f1,  1
    dq sp_f2,  2
    dq sp_f3,  3
    dq sp_f4,  4
    dq sp_f5,  5
    dq sp_f6,  6
    dq sp_f7,  7
    dq sp_f8,  8
    dq sp_f9,  9                        ; backward-compatible named-only sp_nam
    dq sp_f10, 10                       ; backward-compatible named-only sp_pwd

align 8
spwd_desc:
    dq 9                                ; n_in_sequence
    dq 11                               ; n_fields
    dq spwd_fields

section .data
align 8
global struct_spwd_type
struct_spwd_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq sp_tname
    dq PyTupleObject_size + 16          ; 2 extra tail slots (unused; aliases point to 0/1)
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
    dq spwd_desc                        ; STRUCTSEQ_DESC
