; uuid.asm - the native `_uuid` module over libuuid.
;
; Implements CPython's Modules/_uuidmodule.c:
;   - `_uuid.generate_time_safe()` -> `(bytes(16), int)` via libuuid's
;     `uuid_generate_time_safe(uuid_t out)`
;   - `_uuid.has_uuid_generate_time_safe` -> 1

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "gil.inc"
%include "sync.inc"

ASM_INIT

extern builtin_func_new_checked
extern bytes_from_data
extern dict_new
extern dict_set_str
extern exc_TypeError_type
extern gil_drop
extern gil_take
extern gil_threaded
extern int_from_i64
extern module_new
extern obj_dealloc
extern obj_decref
extern set_exception
extern str_from_cstr_heap
extern tuple_new

extern uuid_generate_time_safe

section .text

;; ============================================================================
;; uuid_generate_time_safe_fn(rdi = args, rsi = nargs) -> (bytes, int) or 0
;; _uuid.generate_time_safe()
;; ============================================================================
UGT_BUF   equ 16                        ; 16-byte uuid_t at [rbp - 16 .. rbp - 1]
UGT_RES   equ 24                        ; int return code from libuuid
UGT_BYTES equ 32
UGT_INT   equ 40
UGT_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL uuid_generate_time_safe_fn, UGT_FRAME
    NO_KEYWORDS_RET "generate_time_safe() takes no keyword arguments", .fail

    ALLOW_THREADS_BEGIN
    lea rdi, [rbp - UGT_BUF]
    call uuid_generate_time_safe wrt ..plt
    mov dword [rbp - UGT_RES], eax
    ALLOW_THREADS_END

    lea rdi, [rbp - UGT_BUF]
    mov esi, 16
    call bytes_from_data
    test rax, rax
    jz .fail
    mov [rbp - UGT_BYTES], rax

    movsxd rdi, dword [rbp - UGT_RES]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - UGT_INT], rax

    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - UGT_BYTES]
    mov [rcx], rdx                      ; transfers ownership of bytes
    mov rdx, [rbp - UGT_INT]
    mov [rcx + 8], rdx                  ; transfers ownership of int Value
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC uuid_generate_time_safe_fn

;; ============================================================================
;; uuid_module_create() -> rax = PyModuleObject*, or 0 on error
;; ============================================================================
UMC_KEY   equ 8
UMC_VAL   equ 16
UMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global uuid_module_create
DEF_FUNC uuid_module_create, UMC_FRAME
    push rbx
    push r12

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; generate_time_safe()
    lea rdi, [rel uu_n_gen_time_safe]
    call str_from_cstr_heap
    mov [rbp - UMC_KEY], rax
    lea rdi, [rel uuid_generate_time_safe_fn]
    lea rsi, [rel uu_n_gen_time_safe]
    xor edx, edx
    xor ecx, ecx
    call builtin_func_new_checked
    mov [rbp - UMC_VAL], rax
    mov rdi, r12
    mov rsi, [rbp - UMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - UMC_KEY]
    call obj_decref
    mov rdi, [rbp - UMC_VAL]
    call obj_decref

    ; has_uuid_generate_time_safe = 1
    lea rdi, [rel uu_n_has_safe]
    call str_from_cstr_heap
    mov [rbp - UMC_KEY], rax
    mov edi, 1
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - UMC_VAL], rax
    mov rdi, r12
    mov rsi, [rbp - UMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - UMC_KEY]
    call obj_decref
    mov rax, [rbp - UMC_VAL]
    DECREF_V rax, rcx

    ; Wrap dict in PyModuleObject
    lea rdi, [rel uu_n_module]
    call str_from_cstr_heap
    mov [rbp - UMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - UMC_KEY]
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
END_FUNC uuid_module_create

section .rodata
uu_n_module:        db "_uuid", 0
uu_n_gen_time_safe: db "generate_time_safe", 0
uu_n_has_safe:      db "has_uuid_generate_time_safe", 0
