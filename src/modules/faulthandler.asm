; Native signal handling for faulthandler. Signal handlers use only the
; fixed snapshots in faultdump.asm, never the live Python runtime.

%include "macros.inc"
%include "object.inc"

ASM_INIT

extern faultdump_dump, faultdump_refresh, faultdump_write
extern eval_hooks_set
extern sigaction, __errno_location
extern posix_int32_arg, obj_is_true, set_oserror, set_exception
extern bool_true, bool_false, none_singleton
extern exc_TypeError_type, exc_ValueError_type
extern dict_new, builtin_func_new, str_from_cstr_heap, module_new, obj_decref

FH_SA_SIZE equ 152             ; glibc struct sigaction on Linux x86-64
FH_SA_FLAGS equ 136
FH_SA_RESTART equ 0x10000000
FH_SA_ONSTACK equ 0x08000000
FH_SIGILL equ 4
FH_SIGABRT equ 6
FH_SIGBUS equ 7
FH_SIGFPE equ 8
FH_SIGSEGV equ 11
FH_GETPID equ 39
FH_GETTID equ 186
FH_TGKILL equ 234

struc FatalSignal
    .number: resq 1
    .message: resq 1
    .length: resq 1
endstruc

section .rodata
fh_module: db "_faulthandler", 0
fh_enable_name: db "enable", 0
fh_disable_name: db "disable", 0
fh_is_enabled_name: db "is_enabled", 0
fh_dump_name: db "dump_traceback", 0
fh_read_null_name: db "_read_null", 0
fh_sigsegv_name: db "_sigsegv", 0
fh_sigabrt_name: db "_sigabrt", 0
fh_sigfpe_name: db "_sigfpe", 0

%macro FH_MESSAGE 2
%1: db "Fatal Python error: ", %2, 10, 10
%1 %+ _len equ $ - %1
%endmacro
FH_MESSAGE fh_ill, "Illegal instruction"
FH_MESSAGE fh_abrt, "Aborted"
FH_MESSAGE fh_bus, "Bus error"
FH_MESSAGE fh_fpe, "Floating-point exception"
FH_MESSAGE fh_segv, "Segmentation fault"

align 8
fh_fatals:
    dq FH_SIGILL, fh_ill, fh_ill_len
    dq FH_SIGABRT, fh_abrt, fh_abrt_len
    dq FH_SIGBUS, fh_bus, fh_bus_len
    dq FH_SIGFPE, fh_fpe, fh_fpe_len
    dq FH_SIGSEGV, fh_segv, fh_segv_len
FH_FATAL_COUNT equ ($ - fh_fatals) / FatalSignal_size

section .bss
alignb 8
fh_fatal_action: resb FH_FATAL_COUNT * FH_SA_SIZE
fh_fatal_file: resq 1
fh_fatal_config: resq 1         ; fd low word, all_threads high word
fh_lock: resd 1
fh_enabled: resd 1
fh_reporting: resd 1

section .text

;; fh_update_hooks_locked() -> nothing
DEF_FUNC_LOCAL fh_update_hooks_locked
    mov edi, 2                 ; eval_hook_mask bit for published stacks
    mov esi, [rel fh_enabled]
    call eval_hooks_set
    leave
    ret
END_FUNC fh_update_hooks_locked

;; fh_reraise(edi = signal) -> nothing, signal-safe
DEF_FUNC_BARE fh_reraise
    mov edx, edi
    mov eax, FH_GETPID
    syscall
    mov edi, eax
    mov eax, FH_GETTID
    syscall
    mov esi, eax
    mov eax, FH_TGKILL
    syscall
    ret
END_FUNC fh_reraise

;; fh_fatal_signal(edi = signal) -> nothing, then kernel delivers the signal
;; again with its former disposition. The handler can run inside native code.
DEF_FUNC_LOCAL fh_fatal_signal
    push rbx
    push r12
    push r13
    push r14
    mov ebx, edi
    lea r12, [rel fh_fatals]
    lea r13, [rel fh_fatal_action]
.find:
    cmp [r12 + FatalSignal.number], rbx
    je .found
    add r12, FatalSignal_size
    add r13, FH_SA_SIZE
    jmp .find
.found:
    mov rsi, r13
    xor edx, edx
    call sigaction              ; POSIX async-signal-safe
    xor eax, eax
    mov ecx, 1
    lock cmpxchg [rel fh_reporting], ecx
    jne .raise
    mov r14, [rel fh_fatal_config]
    mov edi, r14d
    mov rsi, [r12 + FatalSignal.message]
    mov rdx, [r12 + FatalSignal.length]
    call faultdump_write
    mov eax, FH_GETTID
    syscall
    mov edx, eax
    mov edi, r14d
    shr r14, 32
    mov esi, r14d
    mov ecx, 1
    call faultdump_dump
    mov dword [rel fh_reporting], 0
.raise:
    mov edi, ebx
    call fh_reraise
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_fatal_signal

;; fh_restore_fatal(edi = installed signal count) -> nothing
DEF_FUNC_LOCAL fh_restore_fatal, 8
    push rbx
    push r12
    push r13
    mov ebx, edi
    lea r12, [rel fh_fatals]
    lea r13, [rel fh_fatal_action]
.next:
    test ebx, ebx
    jz .done
    mov edi, [r12 + FatalSignal.number]
    mov rsi, r13
    xor edx, edx
    call sigaction
    add r12, FatalSignal_size
    add r13, FH_SA_SIZE
    dec ebx
    jmp .next
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_restore_fatal

;; faulthandler_enable_fd(edi = fd, esi = all_threads, rdx = file or 0)
;; -> eax = 0 or -errno. Retain an owned file reference while enabled.
FHE_ACTION equ 152
FHE_ERROR equ 160
FHE_FRAME equ 168
DEF_FUNC faulthandler_enable_fd, FHE_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi
    mov r12d, esi
    shl r12, 32
    or r12, rbx
    mov r13, rdx
    INCREF_V r13, rax
    RT_LOCK fh_lock
    mov [rel fh_fatal_config], r12
    cmp dword [rel fh_enabled], 0
    jne .publish
    lea rdi, [rbp - FHE_ACTION]
    xor eax, eax
    mov ecx, FH_SA_SIZE / 8
    rep stosq
    lea rax, [rel fh_fatal_signal]
    mov [rbp - FHE_ACTION], rax
    mov dword [rbp - FHE_ACTION + FH_SA_FLAGS], FH_SA_ONSTACK
    xor ebx, ebx
    lea r14, [rel fh_fatals]
    lea r15, [rel fh_fatal_action]
.install:
    mov edi, [r14 + FatalSignal.number]
    lea rsi, [rbp - FHE_ACTION]
    mov rdx, r15
    call sigaction
    test eax, eax
    js .rollback
    add r14, FatalSignal_size
    add r15, FH_SA_SIZE
    inc ebx
    cmp ebx, FH_FATAL_COUNT
    jb .install
    mov dword [rel fh_enabled], 1
    call fh_update_hooks_locked
.publish:
    xchg [rel fh_fatal_file], r13
    xor ebx, ebx
    jmp .release
.rollback:
    call __errno_location
    mov eax, [rax]
    neg eax
    mov [rbp - FHE_ERROR], eax
    mov edi, ebx
    call fh_restore_fatal
    mov ebx, [rbp - FHE_ERROR]
.release:
    RT_UNLOCK fh_lock
    XDECREF_V r13, rax
    mov eax, ebx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC faulthandler_enable_fd

;; faulthandler_after_fork() -> nothing
DEF_FUNC_BARE faulthandler_after_fork
    mov dword [rel fh_lock], 0
    mov dword [rel fh_reporting], 0
    ret
END_FUNC faulthandler_after_fork

%macro FH_ARITY 2
    NO_KEYWORDS_RET "faulthandler function takes no keyword arguments", %2
    cmp rsi, %1
    je %%ok
    FAIL exc_TypeError_type, "faulthandler function: wrong number of arguments", %2
%%ok:
%endmacro

;; fh_enable(args, nargs) -> None or 0 on error
DEF_FUNC_LOCAL fh_enable
    push rbx
    push r12
    FH_ARITY 3, .fail
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int32_arg
    ERR_M1 .fail
    mov r12d, eax
    test eax, eax
    js .invalid_fd
    mov rdi, [rbx + 8]
    call obj_is_true
    ERR_M1 .fail
    mov esi, eax
    mov edi, r12d
    mov rdx, [rbx + 16]
    call faulthandler_enable_fd
    test eax, eax
    js .oserror
    ; A thread may already be blocked inside a native call when enabled.
    mov edi, 1
    mov esi, 1
    call faultdump_refresh
    LOAD_NONE rax
    jmp .done
.oserror:
    mov edi, eax
    neg edi
    xor esi, esi
    call set_oserror
    jmp .fail
.invalid_fd:
    FAIL exc_ValueError_type, "file is not a valid file descriptor", .fail
.fail:
    xor eax, eax
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_enable

;; fh_disable(args, nargs) -> whether the fatal handlers had been enabled
DEF_FUNC_LOCAL fh_disable
    push rbx
    push r12
    FH_ARITY 0, .fail
    RT_LOCK fh_lock
    lea rbx, [rel bool_false]
    xor r12d, r12d
    cmp dword [rel fh_enabled], 0
    je .release
    mov edi, FH_FATAL_COUNT
    call fh_restore_fatal
    mov dword [rel fh_enabled], 0
    call fh_update_hooks_locked
    xchg [rel fh_fatal_file], r12
    lea rbx, [rel bool_true]
.release:
    RT_UNLOCK fh_lock
    XDECREF_V r12, rax
    mov rax, rbx
    jmp .done
.fail:
    xor eax, eax
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_disable

;; fh_is_enabled(args, nargs) -> bool
DEF_FUNC_LOCAL fh_is_enabled
    FH_ARITY 0, .fail
    lea rax, [rel bool_false]
    lea rcx, [rel bool_true]
    cmp dword [rel fh_enabled], 0
    cmovne rax, rcx
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fh_is_enabled

;; fh_dump(args, nargs) -> None, after dumping the synchronous stack snapshot
DEF_FUNC_LOCAL fh_dump
    push rbx
    push r12
    FH_ARITY 2, .fail
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int32_arg
    ERR_M1 .fail
    mov r12d, eax
    mov rdi, [rbx + 8]
    call obj_is_true
    ERR_M1 .fail
    mov ebx, eax
    mov edi, ebx
    mov esi, 1
    call faultdump_refresh
    mov edi, r12d
    mov esi, ebx
    mov edx, [gs:ThreadState.ts_native_id]
    xor ecx, ecx
    call faultdump_dump
    LOAD_NONE rax
    jmp .done
.fail:
    xor eax, eax
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_dump

;; fh_read_null(args, nargs) -> fatal hardware signal
DEF_FUNC_LOCAL fh_read_null
    FH_ARITY 0, .fail
    xor eax, eax
    mov al, byte [rax]
    ud2
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fh_read_null

;; fh_sigsegv(args, nargs) -> SIGSEGV delivered to the calling thread
DEF_FUNC_LOCAL fh_sigsegv
    NO_KEYWORDS_RET "_sigsegv() takes no keyword arguments", .fail
    cmp rsi, 1                  ; optional CPython release_gil argument
    ja .arity
    mov edi, FH_SIGSEGV
    call fh_reraise
    LOAD_NONE rax
    leave
    ret
.arity:
    FAIL exc_TypeError_type, "_sigsegv() takes at most 1 argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fh_sigsegv

;; fh_sigabrt(args, nargs) -> SIGABRT delivered to the calling thread
DEF_FUNC_LOCAL fh_sigabrt
    FH_ARITY 0, .fail
    mov edi, FH_SIGABRT
    call fh_reraise
    LOAD_NONE rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fh_sigabrt

;; fh_sigfpe(args, nargs) -> hardware divide-by-zero signal
DEF_FUNC_LOCAL fh_sigfpe
    FH_ARITY 0, .fail
    xor ecx, ecx
    xor edx, edx
    mov eax, 1
    div ecx
    ud2
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fh_sigfpe

;; faulthandler_module_create() -> _faulthandler module
DEF_FUNC faulthandler_module_create, 8
    push rbx
    push r12
    push r13
    call dict_new
    mov r12, rax
    MODULE_ADD_FUNC fh_enable, fh_enable_name
    MODULE_ADD_FUNC fh_disable, fh_disable_name
    MODULE_ADD_FUNC fh_is_enabled, fh_is_enabled_name
    MODULE_ADD_FUNC fh_dump, fh_dump_name
    MODULE_ADD_FUNC fh_read_null, fh_read_null_name
    MODULE_ADD_FUNC fh_sigsegv, fh_sigsegv_name
    MODULE_ADD_FUNC fh_sigabrt, fh_sigabrt_name
    MODULE_ADD_FUNC fh_sigfpe, fh_sigfpe_name
    lea rdi, [rel fh_module]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rbx
    mov rsi, r12
    call module_new
    mov r13, rax
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC faulthandler_module_create
