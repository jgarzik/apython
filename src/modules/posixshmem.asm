; posixshmem.asm - the native `_posixshmem` module (shm_open, shm_unlink).
;
; Implements CPython's Modules/_multiprocessing/posixshmem.c over glibc's
; shm_open(3) and shm_unlink(3), detaching from STW safepoints during the
; blocking calls and retrying on EINTR with signal delivery.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"

ASM_INIT

extern ap_strlen
extern builtin_func_new
extern dict_new
extern dict_set_str
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern rt_detach
extern rt_attach
extern int_fits_i64
extern int_is_integer
extern math_bind_kw_named
extern module_new
extern none_singleton
extern obj_as_index
extern obj_dealloc
extern obj_decref
extern set_exception
extern set_oserror
extern signal_run_pending
extern str_from_cstr_heap
extern str_type

extern shm_open
extern shm_unlink
extern __errno_location

EINTR_ERRNO equ 4

section .text

;; ============================================================================
;; psh_str_arg(rdi = Value) -> rax = borrowed PyStrObject*, or 0 on error
;; Validates str (or subclass) and rejects embedded NUL bytes.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL psh_str_arg, 8           ; + 1 push = 16-aligned
    push rbx
    V_TEST_PTR rdi, rax
    ja .bad_type
    test rdi, rdi
    jz .bad_type
    mov rbx, rdi
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .check_nul
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_type
.check_nul:
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul
    mov rax, rbx
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "shm path must be str", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC psh_str_arg

;; ============================================================================
;; psh_int_arg(rdi = Value) -> rax = int64
;; Fails: -1
;; ============================================================================
PIA_S1    equ 16            ; spill slots, by nesting depth
PIA_FRAME equ 32            ; 8 + 16 slots + 8 pad, + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL psh_int_arg, PIA_FRAME
    mov [rbp - PIA_S1], rdi
    call int_is_integer
    test eax, eax
    jz .bad
    mov rdi, [rbp - PIA_S1]
    mov [rbp - PIA_S1], rdi
    call obj_as_index
    ERR_M1 .fail
    mov rdi, [rbp - PIA_S1]
    mov [rbp - PIA_S1], rax
    call int_fits_i64
    test eax, eax
    jz .range
    mov rax, [rbp - PIA_S1]
    leave
    ret
.range:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .fail
.bad:
    SET_EXC exc_TypeError_type, "an integer is required"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC psh_int_arg

;; ============================================================================
;; psh_shm_open(rdi = args, rsi = nargs) -> rax = fd Value, or 0 on error
;; _posixshmem.shm_open(path, flags, mode=0o777) -> int
;; ============================================================================
PSO_ARGS  equ 8
PSO_NPOS  equ 16
PSO_KW0   equ 24                        ; kw[0] = path
PSO_KW1   equ 32                        ; kw[1] = flags
PSO_KW2   equ 40                        ; kw[2] = mode
PSO_PATH  equ 48
PSO_FLAGS equ 56
PSO_MODE  equ 64
PSO_ERR   equ 72
PSO_FD    equ 80
PSO_FRAME equ 88                        ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL psh_shm_open, PSO_FRAME
    push rbx
    mov [rbp - PSO_ARGS], rdi
    xor eax, eax
    mov [rbp - PSO_KW0], rax
    mov [rbp - PSO_KW1], rax
    mov [rbp - PSO_KW2], rax

    lea rdx, [rel psh_open_kwnames]
    lea rcx, [rbp - PSO_KW2]            ; base of 3-slot array: [rcx+0]=path, +8=flags, +16=mode?
    ; Wait: stack grows down, so pass lowest address [rbp - PSO_KW2]:
    ; slot 0 (path) at [rbp - PSO_KW2], slot 1 (flags) at [rbp - PSO_KW1], slot 2 (mode) at [rbp - PSO_KW0]
    lea r8, [rel psh_n_shm_open]
    call math_bind_kw_named
    ERR_M1 .fail
    mov [rbp - PSO_NPOS], rax
    cmp rax, 3
    ja .too_many

    ; Merge positional args 0..npos-1 into slots [rbp - PSO_KW2 + i*8]
    mov rbx, [rbp - PSO_ARGS]
    xor ecx, ecx
.merge:
    cmp rcx, [rbp - PSO_NPOS]
    jae .merge_done
    lea rdx, [rbp - PSO_KW2]
    cmp qword [rdx + rcx*8], 0
    jne .dup_arg
    mov rax, [rbx + rcx*8]
    mov [rdx + rcx*8], rax
    inc rcx
    jmp .merge
.merge_done:

    ; path (required, slot 0)
    mov rdi, [rbp - PSO_KW2]
    test rdi, rdi
    jz .missing
    call psh_str_arg
    ERR_NULL .fail
    mov [rbp - PSO_PATH], rax

    ; flags (required, slot 1)
    mov rdi, [rbp - PSO_KW1]
    test rdi, rdi
    jz .missing
    call psh_int_arg
    ERR_M1 .fail
    mov [rbp - PSO_FLAGS], rax

    ; mode (optional, slot 2, default 0o777)
    mov rdi, [rbp - PSO_KW0]
    test rdi, rdi
    jz .default_mode
    call psh_int_arg
    ERR_M1 .fail
    mov [rbp - PSO_MODE], rax
    jmp .do_open
.default_mode:
    mov qword [rbp - PSO_MODE], 0o777

.do_open:
    mov rax, [rbp - PSO_PATH]
    lea rbx, [rax + PyStrObject.data]
    ALLOW_THREADS_BEGIN
    mov rdi, rbx
    mov esi, dword [rbp - PSO_FLAGS]
    mov edx, dword [rbp - PSO_MODE]
    call shm_open wrt ..plt
    mov dword [rbp - PSO_FD], eax
    mov dword [rbp - PSO_ERR], 0
    test eax, eax
    jns .open_back
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - PSO_ERR], eax
.open_back:
    ALLOW_THREADS_END
    mov eax, dword [rbp - PSO_FD]
    test eax, eax
    jns .open_ok
    cmp dword [rbp - PSO_ERR], EINTR_ERRNO
    jne .open_oserr
    call signal_run_pending
    test eax, eax
    jz .do_open
    jmp .fail                           ; signal handler raised

.open_oserr:
    mov edi, dword [rbp - PSO_ERR]
    mov rsi, [rbp - PSO_PATH]
    call set_oserror
    jmp .fail

.open_ok:
    movsxd rdi, dword [rbp - PSO_FD]
    call val_from_i64
    pop rbx
    leave
    ret

.too_many:
    FAIL exc_TypeError_type, "shm_open() takes at most 3 arguments", .fail
.dup_arg:
    FAIL exc_TypeError_type, "shm_open() got multiple values for argument", .fail
.missing:
    FAIL exc_TypeError_type, "shm_open() missing required argument", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC psh_shm_open

;; ============================================================================
;; psh_shm_unlink(rdi = args, rsi = nargs) -> rax = None, or 0 on error
;; _posixshmem.shm_unlink(path) -> None
;; ============================================================================
PSU_ARGS  equ 8
PSU_NPOS  equ 16
PSU_KW0   equ 24                        ; kw[0] = path
PSU_PATH  equ 32
PSU_RV    equ 40
PSU_ERR   equ 48
PSU_FRAME equ 56                        ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL psh_shm_unlink, PSU_FRAME
    push rbx
    mov [rbp - PSU_ARGS], rdi
    mov qword [rbp - PSU_KW0], 0

    lea rdx, [rel psh_unlink_kwnames]
    lea rcx, [rbp - PSU_KW0]
    lea r8, [rel psh_n_shm_unlink]
    call math_bind_kw_named
    ERR_M1 .fail
    mov [rbp - PSU_NPOS], rax
    cmp rax, 1
    ja .too_many
    test rax, rax
    jz .have_path
    cmp qword [rbp - PSU_KW0], 0
    jne .dup_arg
    mov rbx, [rbp - PSU_ARGS]
    mov rax, [rbx]
    mov [rbp - PSU_KW0], rax
.have_path:
    mov rdi, [rbp - PSU_KW0]
    test rdi, rdi
    jz .missing
    call psh_str_arg
    ERR_NULL .fail
    mov [rbp - PSU_PATH], rax

.do_unlink:
    mov rax, [rbp - PSU_PATH]
    lea rbx, [rax + PyStrObject.data]
    ALLOW_THREADS_BEGIN
    mov rdi, rbx
    call shm_unlink wrt ..plt
    mov dword [rbp - PSU_RV], eax
    mov dword [rbp - PSU_ERR], 0
    test eax, eax
    jns .unlink_back
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov dword [rbp - PSU_ERR], eax
.unlink_back:
    ALLOW_THREADS_END
    mov eax, dword [rbp - PSU_RV]
    test eax, eax
    jns .unlink_ok
    cmp dword [rbp - PSU_ERR], EINTR_ERRNO
    jne .unlink_oserr
    call signal_run_pending
    test eax, eax
    jz .do_unlink
    jmp .fail

.unlink_oserr:
    mov edi, dword [rbp - PSU_ERR]
    mov rsi, [rbp - PSU_PATH]
    call set_oserror
    jmp .fail

.unlink_ok:
    LOAD_NONE rax
    pop rbx
    leave
    ret

.too_many:
    FAIL exc_TypeError_type, "shm_unlink() takes at most 1 argument", .fail
.dup_arg:
    FAIL exc_TypeError_type, "shm_unlink() got multiple values for argument 'path'", .fail
.missing:
    FAIL exc_TypeError_type, "shm_unlink() missing required argument 'path'", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC psh_shm_unlink

;; ============================================================================
;; posixshmem_module_create() -> rax = PyModuleObject*, or 0 on error
;; ============================================================================
PSM_NAME  equ 8
PSM_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global posixshmem_module_create
DEF_FUNC posixshmem_module_create, PSM_FRAME
    push rbx
    push r12

    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    MODULE_ADD_FUNC_KW psh_shm_open,   psh_n_shm_open
    MODULE_ADD_FUNC_KW psh_shm_unlink, psh_n_shm_unlink

    lea rdi, [rel psh_n_module]
    call str_from_cstr_heap
    test rax, rax
    jz .fail_dict
    mov [rbp - PSM_NAME], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - PSM_NAME]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail_dict:
    mov rdi, r12
    call obj_decref
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixshmem_module_create

section .rodata

psh_n_module:     db "_posixshmem", 0
psh_n_shm_open:   db "shm_open", 0
psh_n_shm_unlink: db "shm_unlink", 0
psh_kw_path:      db "path", 0
psh_kw_flags:     db "flags", 0
psh_kw_mode:      db "mode", 0

align 8
psh_open_kwnames:
    dq psh_kw_path, psh_kw_flags, psh_kw_mode, 0

psh_unlink_kwnames:
    dq psh_kw_path, 0
