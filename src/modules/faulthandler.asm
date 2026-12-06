; Native signal handling for faulthandler. Signal handlers use only the
; fixed snapshots in faultdump.asm, never the live Python runtime.

%include "macros.inc"
%include "object.inc"
%include "attach.inc"

ASM_INIT

extern faultdump_dump, faultdump_refresh, faultdump_write
extern eval_hooks_set, eval_hook_mask
extern sigaction, __errno_location, sigfillset, pthread_sigmask
extern pthread_create, pthread_join, sys_exit_now, ap_memcpy
extern bytes_type, obj_as_index
extern posix_int32_arg, obj_is_true, set_oserror, set_exception
extern bool_true, bool_false, none_singleton
extern exc_TypeError_type, exc_ValueError_type, exc_RuntimeError_type
extern sys_mmap
extern dict_new, builtin_func_new, str_from_cstr_heap, module_new, obj_decref

FH_SA_SIZE equ 152             ; glibc struct sigaction on Linux x86-64
FH_SA_FLAGS equ 136
FH_SA_RESTART equ 0x10000000
FH_SA_ONSTACK equ 0x08000000
FH_SA_NODEFER equ 0x40000000
FH_SA_SIGINFO equ 4
FH_NSIG equ 65
FH_FUTEX equ 202
FH_FUTEX_WAKE_PRIVATE equ 129
FH_FUTEX_WAIT_BITSET_PRIVATE equ 137
FH_CLOCK_GETTIME equ 228
FH_CLOCK_MONOTONIC equ 1
FH_ETIMEDOUT equ 110
FH_WATCH_TEXT_MAX equ 96
FH_SIGILL equ 4
FH_SIGABRT equ 6
FH_SIGBUS equ 7
FH_SIGFPE equ 8
FH_SIGSEGV equ 11
FH_GETPID equ 39
FH_GETTID equ 186
FH_TGKILL equ 234
FH_MUNMAP equ 11
FH_SIGALTSTACK equ 131
FH_SS_DISABLE equ 2
FH_ALTSTACK_SIZE equ 65536     ; 64 KiB alternate signal stack per thread

struc FatalSignal
    .number: resq 1
    .message: resq 1
    .length: resq 1
endstruc

struc UserSignal
    .config: resq 1             ; fd, all_threads, chain, generation, enabled
    .file: resq 1
    .action: resb FH_SA_SIZE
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
fh_stack_overflow_name: db "_stack_overflow", 0
fh_register_name: db "register", 0
fh_unregister_name: db "unregister", 0
fh_watch_name: db "dump_traceback_later", 0
fh_cancel_name: db "cancel_dump_traceback_later", 0

align 8
fh_user_action:
    dq fh_user_signal
    times 128 db 0
    dd FH_SA_RESTART | FH_SA_ONSTACK | FH_SA_NODEFER | FH_SA_SIGINFO
    dd 0
    dq 0
fh_default_action: times FH_SA_SIZE db 0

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
fh_user_count: resd 1
fh_user_generation: resd 1
alignb 8
fh_user_slots: resb FH_NSIG * UserSignal_size
fh_watch_thread_id: resq 1
fh_watch_file: resq 1
fh_watch_sec: resq 1
fh_watch_nsec: resq 1
fh_watch_fd: resd 1
fh_watch_repeat: resd 1
fh_watch_exit: resd 1
fh_watch_cancel: resd 1
fh_watch_length: resd 1
fh_watch_text: resb FH_WATCH_TEXT_MAX

section .text

;; fh_update_hooks_locked() -> nothing
DEF_FUNC_LOCAL fh_update_hooks_locked
    mov edi, 2                 ; eval_hook_mask bit for published stacks
    mov eax, [rel fh_enabled]
    or eax, [rel fh_user_count]
    xor esi, esi
    test eax, eax
    setne sil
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

;; faulthandler_install_altstack() -> nothing
;; Install a per-thread 64 KiB alternate signal stack so SIGSEGV from native
;; stack exhaustion can run fh_fatal_signal and dump a traceback.
FHAS_SS    equ 24
FHAS_FRAME equ 24               ; + 1 push = 32, 16-aligned
global faulthandler_install_altstack
DEF_FUNC faulthandler_install_altstack, FHAS_FRAME
    push rbx
    cmp qword [gs:ThreadState.ts_altstack], 0
    jne .fhas_done
    xor edi, edi
    mov esi, FH_ALTSTACK_SIZE
    mov edx, 3                  ; PROT_READ | PROT_WRITE
    mov ecx, 0x22               ; MAP_PRIVATE | MAP_ANONYMOUS
    mov r8, -1
    xor r9d, r9d
    call sys_mmap
    test rax, rax
    js .fhas_done
    mov rbx, rax
    mov [rbp - FHAS_SS], rbx            ; ss_sp
    mov qword [rbp - FHAS_SS + 8], 0    ; ss_flags = 0
    mov qword [rbp - FHAS_SS + 16], FH_ALTSTACK_SIZE ; ss_size
    mov eax, FH_SIGALTSTACK
    lea rdi, [rbp - FHAS_SS]
    xor esi, esi
    syscall
    test eax, eax
    js .fhas_unmap
    mov [gs:ThreadState.ts_altstack], rbx
    jmp .fhas_done
.fhas_unmap:
    mov eax, FH_MUNMAP
    mov rdi, rbx
    mov esi, FH_ALTSTACK_SIZE
    syscall
.fhas_done:
    pop rbx
    leave
    ret
END_FUNC faulthandler_install_altstack

;; faulthandler_free_altstack(rdi = ThreadState*) -> nothing
;; Disable and unmap the thread's alternate signal stack before thread exit.
FHAF_SS    equ 24
FHAF_FRAME equ 24               ; + 1 push = 32, 16-aligned
global faulthandler_free_altstack
DEF_FUNC faulthandler_free_altstack, FHAF_FRAME
    push rbx
    mov rbx, [rdi + ThreadState.ts_altstack]
    test rbx, rbx
    jz .fhaf_done
    mov qword [rdi + ThreadState.ts_altstack], 0
    mov qword [rbp - FHAF_SS], 0
    mov qword [rbp - FHAF_SS + 8], FH_SS_DISABLE
    mov qword [rbp - FHAF_SS + 16], 0
    mov eax, FH_SIGALTSTACK
    lea rdi, [rbp - FHAF_SS]
    xor esi, esi
    syscall
    mov eax, FH_MUNMAP
    mov rdi, rbx
    mov esi, FH_ALTSTACK_SIZE
    syscall
.fhaf_done:
    pop rbx
    leave
    ret
END_FUNC faulthandler_free_altstack

;; faulthandler_after_fork() -> nothing
DEF_FUNC faulthandler_after_fork
    mov dword [rel fh_lock], 0
    mov dword [rel fh_reporting], 0
    ; A pthread_t from the parent cannot be joined. Release its kept file
    ; on the next cancellation, replacement, or interpreter shutdown.
    mov qword [rel fh_watch_thread_id], 0
    mov edi, 3
    xor esi, esi
    call eval_hooks_set
    leave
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
    mov ebx, eax
    call faulthandler_enable_fd
    test eax, eax
    js .oserror
    ; A thread may already be blocked inside a native call when enabled.
    mov edi, ebx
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
    BLOCKING_CALL faultdump_dump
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

;; fh_stack_overflow_rec(rdi = remaining depth) -> eax = 0 (or SIGSEGV)
FHSO_BUF equ 4096
DEF_FUNC_LOCAL fh_stack_overflow_rec, FHSO_BUF
    mov byte [rbp - FHSO_BUF], 1
    test rdi, rdi
    jz .done
    dec rdi
    call fh_stack_overflow_rec
.done:
    xor eax, eax
    leave
    ret
END_FUNC fh_stack_overflow_rec

;; fh_stack_overflow(args, nargs) -> triggers stack overflow SIGSEGV or RuntimeError
DEF_FUNC_LOCAL fh_stack_overflow
    FH_ARITY 0, .fail
    mov edi, 100000
    call fh_stack_overflow_rec
    FAIL exc_RuntimeError_type, "unable to raise a stack overflow", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fh_stack_overflow

;; fh_user_signal(edi = signal, rsi = siginfo, rdx = context) -> nothing
;; Skip a concurrently replaced registration. For a native callable, forward
;; the original siginfo and context; the Python signal trampoline takes just
;; the first argument and schedules the Python callback at its usual checkpoint.
FUS_INFO equ 8
FUS_CONTEXT equ 16
FUS_PREVIOUS equ 24
DEF_FUNC_LOCAL fh_user_signal, 24
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov ebx, edi
    mov [rbp - FUS_INFO], rsi
    mov [rbp - FUS_CONTEXT], rdx
    lea r12, [rel fh_user_slots]
    imul rax, rbx, UserSignal_size
    add r12, rax
    mov r13, [r12 + UserSignal.config]
    test r13, r13
    jns .done
    mov rax, [r12 + UserSignal.action]
    mov [rbp - FUS_PREVIOUS], rax
    cmp r13, [r12 + UserSignal.config]
    jne .done
    mov eax, FH_GETTID
    syscall
    mov edx, eax
    mov edi, r13d
    mov r14, r13
    shr r14, 32
    mov esi, r14d
    and esi, 1
    xor ecx, ecx
    call faultdump_dump
    test r14b, 2
    jz .done
    cmp r13, [r12 + UserSignal.config]
    jne .done
    mov rax, [rbp - FUS_PREVIOUS]
    cmp rax, 1
    je .done                     ; SIG_IGN
    test rax, rax
    jz .default
    mov edi, ebx
    mov rsi, [rbp - FUS_INFO]
    mov rdx, [rbp - FUS_CONTEXT]
    call rax
    jmp .done
.default:
    ; SA_NODEFER permits immediate delivery with the default disposition.
    ; Default-ignored/stopping signals may return, so restore our handler
    ; if the same registration is still current.
    mov edi, ebx
    lea rsi, [rel fh_default_action]
    xor edx, edx
    call sigaction
    mov edi, ebx
    call fh_reraise
    cmp r13, [r12 + UserSignal.config]
    jne .done
    mov edi, ebx
    lea rsi, [rel fh_user_action]
    xor edx, edx
    call sigaction
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_user_signal

;; fh_register(args, nargs) -> None or 0 on error
DEF_FUNC_LOCAL fh_register, 8
    push rbx
    push r12
    push r13
    push r14
    push r15
    FH_ARITY 5, .fail
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int32_arg
    ERR_M1 .fail
    lea ecx, [eax - 1]
    cmp ecx, FH_NSIG - 2
    ja .range
    mov r12d, eax
    mov rdi, [rbx + 8]
    call posix_int32_arg
    ERR_M1 .fail
    test eax, eax
    js .fd
    mov r14d, eax
    mov rdi, [rbx + 16]
    call obj_is_true
    ERR_M1 .fail
    mov r15d, eax
    mov rdi, [rbx + 24]
    call obj_is_true
    ERR_M1 .fail
    lea eax, [r15d + eax * 2]
    shl rax, 32
    or r14, rax
    bts r14, 63
    mov r13, [rbx + 32]
    INCREF_V r13, rax
    imul rax, r12, UserSignal_size
    lea rbx, [rel fh_user_slots]
    add rbx, rax
    RT_LOCK fh_lock
    cmp qword [rbx + UserSignal.config], 0
    js .publish
    mov edi, r12d
    lea rsi, [rel fh_user_action]
    lea rdx, [rbx + UserSignal.action]
    call sigaction
    test eax, eax
    js .locked_error
    inc dword [rel fh_user_count]
.publish:
    ; Distinguish a pending handler for the old settings even if a caller
    ; installs the same descriptor and flags again.
    inc dword [rel fh_user_generation]
    mov eax, [rel fh_user_generation]
    and eax, 0x1fffffff
    shl rax, 34
    or r14, rax
    mov [rbx + UserSignal.config], r14
    xchg [rbx + UserSignal.file], r13
    call fh_update_hooks_locked
    RT_UNLOCK fh_lock
    XDECREF_V r13, rax
    mov edi, 1
    mov esi, 1
    call faultdump_refresh
    LOAD_NONE rax
    jmp .done
.locked_error:
    call __errno_location
    mov r12d, [rax]
    RT_UNLOCK fh_lock
    XDECREF_V r13, rax
    mov edi, r12d
    xor esi, esi
    call set_oserror
    jmp .fail
.range:
    FAIL exc_ValueError_type, "signal number out of range", .fail
.fd:
    FAIL exc_ValueError_type, "file is not a valid file descriptor", .fail
.fail:
    xor eax, eax
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_register

;; fh_unregister(args, nargs) -> bool, or 0 with an exception
DEF_FUNC_LOCAL fh_unregister, 8
    push rbx
    push r12
    push r13
    FH_ARITY 1, .fail
    mov rdi, [rdi]
    call posix_int32_arg
    ERR_M1 .fail
    lea ecx, [eax - 1]
    cmp ecx, FH_NSIG - 2
    ja .range
    mov r12d, eax
    imul rax, rax, UserSignal_size
    lea rbx, [rel fh_user_slots]
    add rbx, rax
    xor r13d, r13d
    RT_LOCK fh_lock
    lea rax, [rel bool_false]
    cmp qword [rbx + UserSignal.config], 0
    jns .unlock
    mov qword [rbx + UserSignal.config], 0
    mov edi, r12d
    lea rsi, [rbx + UserSignal.action]
    xor edx, edx
    call sigaction
    xchg [rbx + UserSignal.file], r13
    dec dword [rel fh_user_count]
    call fh_update_hooks_locked
    lea rax, [rel bool_true]
.unlock:
    mov rbx, rax
    RT_UNLOCK fh_lock
    XDECREF_V r13, rax
    mov rax, rbx
    jmp .done
.range:
    FAIL exc_ValueError_type, "signal number out of range", .fail
.fail:
    xor eax, eax
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_unregister

;; fh_watch_thread(ignored) -> 0. No Python thread state or Python calls.
;; Use absolute monotonic futex deadlines so a signal cannot extend a timeout.
FWT_DEADLINE equ 16
DEF_FUNC_LOCAL fh_watch_thread, 16
.next_deadline:
    mov eax, FH_CLOCK_GETTIME
    mov edi, FH_CLOCK_MONOTONIC
    lea rsi, [rbp - FWT_DEADLINE]
    syscall
    test eax, eax
    js .finish
    mov rax, [rel fh_watch_sec]
    add [rbp - FWT_DEADLINE], rax
    mov rax, [rel fh_watch_nsec]
    add [rbp - FWT_DEADLINE + 8], rax
    cmp qword [rbp - FWT_DEADLINE + 8], 1000000000
    jb .wait
    sub qword [rbp - FWT_DEADLINE + 8], 1000000000
    inc qword [rbp - FWT_DEADLINE]
.wait:
    cmp dword [rel fh_watch_cancel], 0
    jne .finish
    lea rdi, [rel fh_watch_cancel]
    mov esi, FH_FUTEX_WAIT_BITSET_PRIVATE
    xor edx, edx
    lea r10, [rbp - FWT_DEADLINE]
    xor r8d, r8d
    mov r9d, -1
    mov eax, FH_FUTEX
    syscall
    cmp eax, -4                 ; EINTR
    je .wait
    cmp eax, -11                ; EAGAIN from the cancelling thread
    je .wait
    cmp eax, -FH_ETIMEDOUT
    jne .finish
    cmp dword [rel fh_watch_cancel], 0
    jne .finish
    mov edi, [rel fh_watch_fd]
    lea rsi, [rel fh_watch_text]
    mov edx, [rel fh_watch_length]
    call faultdump_write
    mov edi, [rel fh_watch_fd]
    mov esi, 1
    xor edx, edx
    xor ecx, ecx
    call faultdump_dump
    cmp dword [rel fh_watch_exit], 0
    jne .exit
    cmp dword [rel fh_watch_repeat], 0
    jne .next_deadline
.finish:
    mov edi, 3
    xor esi, esi
    call eval_hooks_set
    xor eax, eax
    leave
    ret
.exit:
    mov edi, 1
    leave
    jmp sys_exit_now
END_FUNC fh_watch_thread

;; fh_cancel_locked() -> old file (owned, or 0)
;; Join the native worker before replacing any of its C-only arguments.
DEF_FUNC_LOCAL fh_cancel_locked
    mov rdi, [rel fh_watch_thread_id]
    test rdi, rdi
    jz .file
    mov dword [rel fh_watch_cancel], 1
    lea rdi, [rel fh_watch_cancel]
    mov esi, FH_FUTEX_WAKE_PRIVATE
    mov edx, 1
    mov eax, FH_FUTEX
    syscall
    mov rdi, [rel fh_watch_thread_id]
    xor esi, esi
    call pthread_join
    mov qword [rel fh_watch_thread_id], 0
.file:
    xor eax, eax
    xchg [rel fh_watch_file], rax
    leave
    ret
END_FUNC fh_cancel_locked

;; faulthandler_shutdown() -> nothing; cancel and release any watchdog
DEF_FUNC faulthandler_shutdown, 8
    push rbx
    RT_LOCK fh_lock
    call fh_cancel_locked
    mov rbx, rax
    RT_UNLOCK fh_lock
    XDECREF_V rbx, rax
    pop rbx
    leave
    ret
END_FUNC faulthandler_shutdown

;; fh_cancel(args, nargs) -> None
DEF_FUNC_LOCAL fh_cancel
    FH_ARITY 0, .fail
    call faulthandler_shutdown
    LOAD_NONE rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fh_cancel

;; fh_watch(args, nargs) -> None, or 0 with an exception
;; Inputs: fd, timeout in whole microseconds, repeat, exit, formatted header,
;; and a file object to keep alive until cancellation.
FHW_REPEAT equ 8
FHW_EXIT equ 16
FHW_HEADER equ 24
FHW_OLD_FILE equ 32
FHW_SIGMASK equ 160
FHW_OLD_SIGMASK equ 288
DEF_FUNC_LOCAL fh_watch, 296
    push rbx
    push r12
    push r13
    push r14
    push r15
    FH_ARITY 6, .fail
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int32_arg
    ERR_M1 .fail
    mov r12d, eax
    test eax, eax
    js .bad_args
    mov rdi, [rbx + 8]
    call obj_as_index
    ERR_M1 .fail
    test rax, rax
    jle .bad_args
    mov rcx, 9223372036854775    ; INT64_MAX in nanoseconds, converted to us
    cmp rax, rcx
    ja .bad_args
    mov r14, rax
    mov rdi, [rbx + 16]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - FHW_REPEAT], eax
    mov rdi, [rbx + 24]
    call obj_is_true
    ERR_M1 .fail
    mov [rbp - FHW_EXIT], eax
    mov rax, [rbx + 32]
    V_TEST_PTR rax, rcx
    ja .bad_args
    lea rcx, [rel bytes_type]
    cmp [rax + PyObject.ob_type], rcx
    jne .bad_args
    cmp qword [rax + PyBytesObject.ob_size], FH_WATCH_TEXT_MAX
    ja .bad_args
    mov [rbp - FHW_HEADER], rax
    mov r13, [rbx + 40]
    INCREF_V r13, rax
    ; Active hooks already publish other threads before blocking calls.
    ; Refresh the whole world only when arming diagnostics for the first
    ; time, including threads that blocked before any hook was installed.
    xor edi, edi
    test qword [rel eval_hook_mask], 12
    setz dil
    mov esi, 1
    call faultdump_refresh
    RT_LOCK fh_lock
    call fh_cancel_locked
    mov [rbp - FHW_OLD_FILE], rax
    mov [rel fh_watch_fd], r12d
    mov eax, [rbp - FHW_REPEAT]
    mov [rel fh_watch_repeat], eax
    mov eax, [rbp - FHW_EXIT]
    mov [rel fh_watch_exit], eax
    mov rax, r14
    xor edx, edx
    mov ecx, 1000000
    div rcx
    mov [rel fh_watch_sec], rax
    imul rdx, 1000
    mov [rel fh_watch_nsec], rdx
    mov rdx, [rbp - FHW_HEADER]
    lea rsi, [rdx + PyBytesObject.data]
    mov rdx, [rdx + PyBytesObject.ob_size]
    mov [rel fh_watch_length], edx
    lea rdi, [rel fh_watch_text]
    call ap_memcpy
    mov dword [rel fh_watch_cancel], 0
    mov edi, 3
    mov esi, 1
    call eval_hooks_set
    ; The watchdog must never become the recipient of a process signal.
    lea rdi, [rbp - FHW_SIGMASK]
    call sigfillset
    xor edi, edi                 ; SIG_BLOCK
    lea rsi, [rbp - FHW_SIGMASK]
    lea rdx, [rbp - FHW_OLD_SIGMASK]
    call pthread_sigmask
    mov r15d, eax
    test eax, eax
    jnz .failed_start
    lea rdi, [rel fh_watch_thread_id]
    xor esi, esi
    lea rdx, [rel fh_watch_thread]
    xor ecx, ecx
    call pthread_create
    mov r15d, eax
    mov edi, 2                   ; SIG_SETMASK
    lea rsi, [rbp - FHW_OLD_SIGMASK]
    xor edx, edx
    call pthread_sigmask
    test r15d, r15d
    jnz .failed_start
    mov [rel fh_watch_file], r13
    xor r13d, r13d
    jmp .unlock
.failed_start:
    mov qword [rel fh_watch_thread_id], 0
    mov edi, 3
    xor esi, esi
    call eval_hooks_set
.unlock:
    RT_UNLOCK fh_lock
    mov rbx, [rbp - FHW_OLD_FILE]
    XDECREF_V rbx, rax
    XDECREF_V r13, rax
    test r15d, r15d
    jnz .oserror
    LOAD_NONE rax
    jmp .done
.oserror:
    mov edi, r15d
    xor esi, esi
    call set_oserror
    jmp .fail
.bad_args:
    FAIL exc_ValueError_type, "invalid watchdog configuration", .fail
.fail:
    xor eax, eax
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC fh_watch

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
    MODULE_ADD_FUNC fh_stack_overflow, fh_stack_overflow_name
    MODULE_ADD_FUNC fh_register, fh_register_name
    MODULE_ADD_FUNC fh_unregister, fh_unregister_name
    MODULE_ADD_FUNC fh_watch, fh_watch_name
    MODULE_ADD_FUNC fh_cancel, fh_cancel_name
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
