; crypt.asm - native `_crypt` module over libcrypt (`crypt_r`).
;
; Implements CPython 3.12's `_crypt` extension:
;   - `_crypt.crypt(word, salt)` -> str

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"

ASM_INIT

extern ap_free
extern ap_malloc
extern ap_memset
extern ap_strlen
extern builtin_func_new_checked
extern dict_new
extern dict_set_str
extern exc_TypeError_type
extern exc_ValueError_type
extern module_new
extern obj_decref
extern set_exception
extern set_oserror
extern str_from_cstr_heap
extern str_type
extern __errno_location
extern crypt_r

; Linux x86-64 <crypt.h>: sizeof(struct crypt_data) == 32768
CRYPT_DATA_SIZE equ 32768

section .text

;; ============================================================================
;; crypt_check_str(rdi = Value) -> rax = PyStrObject* or 0
;; Validates str (or subclass) with no embedded NUL bytes.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL crypt_check_str, 8
    push rbx
    V_TEST_PTR rdi, rax
    ja .bad_type
    test rdi, rdi
    jz .bad_type
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_type
.is_str:
    mov rbx, rdi
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul
    mov rax, rbx
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "crypt() argument must be str", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC crypt_check_str

;; ============================================================================
;; crypt_crypt_fn(rdi = args, rsi = nargs) -> rax = PyStrObject* or 0
;; _crypt.crypt(word, salt) -> str
;; ============================================================================
CR_WORD  equ 8
CR_SALT  equ 16
CR_DATA  equ 24
CR_RES   equ 32
CR_ERR   equ 40
CR_FRAME equ 48                         ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL crypt_crypt_fn, CR_FRAME
    NO_KEYWORDS_RET "crypt() takes no keyword arguments", .fail
    push rdi
    sub rsp, 8
    mov rdi, [rdi]
    call crypt_check_str                ; err: checked via test rcx, rcx below
    mov rcx, rax
    add rsp, 8
    pop rdi
    test rcx, rcx
    jz .fail
    lea rax, [rcx + PyStrObject.data]
    mov [rbp - CR_WORD], rax

    mov rdi, [rdi + 8]
    call crypt_check_str                ; err: checked via test rcx, rcx below
    ERR_NULL .fail
    lea rax, [rax + PyStrObject.data]
    mov [rbp - CR_SALT], rax

    mov edi, CRYPT_DATA_SIZE
    call ap_malloc
    test rax, rax
    jz .fail
    mov [rbp - CR_DATA], rax
    mov rdi, rax
    xor esi, esi
    mov edx, CRYPT_DATA_SIZE
    call ap_memset

    ALLOW_THREADS_BEGIN
    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbp - CR_WORD]
    mov rsi, [rbp - CR_SALT]
    mov rdx, [rbp - CR_DATA]
    call crypt_r wrt ..plt
    mov [rbp - CR_RES], rax
    call __errno_location wrt ..plt
    mov eax, dword [rax]
    mov [rbp - CR_ERR], rax
    ALLOW_THREADS_END

    mov rdi, [rbp - CR_RES]
    test rdi, rdi
    jz .os_err
    call str_from_cstr_heap
    mov [rbp - CR_RES], rax
    mov rdi, [rbp - CR_DATA]
    call ap_free
    mov rax, [rbp - CR_RES]
    leave
    ret

.os_err:
    mov rdi, [rbp - CR_DATA]
    call ap_free
    mov edi, dword [rbp - CR_ERR]
    xor esi, esi
    call set_oserror
.fail:
    xor eax, eax
    leave
    ret
END_FUNC crypt_crypt_fn

;; ============================================================================
;; crypt_module_create() -> rax = PyModuleObject* or 0
;; ============================================================================
CMC_KEY   equ 8
CMC_VAL   equ 16
CMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global crypt_module_create
DEF_FUNC crypt_module_create, CMC_FRAME
    push rbx
    push r12

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    lea rdi, [rel crypt_crypt_fn]
    lea rsi, [rel cr_n_crypt]
    mov edx, 2
    mov ecx, 2
    call builtin_func_new_checked
    mov [rbp - CMC_VAL], rax
    lea rdi, [rel cr_n_crypt]
    call str_from_cstr_heap
    mov [rbp - CMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - CMC_VAL]
    call dict_set_str
    mov rdi, [rbp - CMC_KEY]
    call obj_decref
    mov rdi, [rbp - CMC_VAL]
    call obj_decref

    lea rdi, [rel cr_n_module]
    call str_from_cstr_heap
    mov [rbp - CMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - CMC_KEY]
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
END_FUNC crypt_module_create

section .rodata
cr_n_module: db "_crypt", 0
cr_n_crypt:  db "crypt", 0
