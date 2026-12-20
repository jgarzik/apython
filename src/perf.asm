; perf.asm - support for the Linux `perf` profiler: -X perf, PYTHONPERFSUPPORT
; and sys.activate_stack_trampoline("perf")
;
; perf names a machine frame by the address it returns to, and every Python
; frame returns into the same eval loop.  So while this is on, each code object
; gets a few bytes of machine code of its own that do nothing but call
; eval_frame, and /tmp/perf-PID.map says which address belongs to which
; function.  A Python call is then a real call, entered through those bytes:
; eval_frame_inline hands its frame to eval_frame instead of keeping it.
;
; The test that finds this on is ThreadState.systrace_any, whose bit 1 says so
; on every thread; with it off an inline call costs nothing more.

%include "macros.inc"
%include "object.inc"

extern ap_malloc
extern ap_free
extern rt_mutex_lock
extern rt_mutex_unlock
extern set_oserror
extern tstate_list_head
extern tstate_list_lock
extern eval_frame_plain
extern mmap
extern mprotect
extern munmap
extern open
extern write
extern close
extern getpid
extern snprintf
extern strlen
extern __errno_location

; One trampoline, and one mapping of them.
PERF_TRAMPOLINE_SIZE equ 16
PERF_ARENA_SIZE      equ 65536

; What PyCodeObject.co_perf holds: the trampoline's address, and above it the
; generation that made it.  An address has 47 bits.
PERF_GEN_SHIFT equ 48

PROT_READ_WRITE equ 3
PROT_READ_EXEC  equ 5
MAP_PRIVATE_ANON equ 0x22
PERF_MAP_FLAGS  equ 0x1 | 0x40 | 0x400 | 0x20000 | 0x80000 ; O_WRONLY, O_CREAT,
                                ; O_APPEND, O_NOFOLLOW (in /tmp), O_CLOEXEC

section .data
global perf_active
align 4
perf_lock:        dd 0          ; everything below, but for perf_active
perf_map_fd:      dd -1
perf_generation:  dq 0          ; of 16 bits; another start begins another
perf_next:        dq 0          ; the unused part of the newest mapping
perf_end:         dq 0
perf_active:      db 0          ; 0, or SYSTRACE_ANY_PERF

section .rodata
align 16
perf_trampoline:                ; rax = eval_frame_plain, rdi = the frame
    push rbp
    mov rbp, rsp
    call rax
    pop rbp
    ret
    times PERF_TRAMPOLINE_SIZE - ($ - perf_trampoline) int3

section .text

;; ============================================================================
;; perf_arena_new() -> eax = 0
;; Fails: -1 with errno set, no exception
;; Map and fill one more block of trampolines.  perf_lock is held.
;; ============================================================================
DEF_FUNC_LOCAL perf_arena_new, 8        ; + 1 push = 16, 16-aligned
    push rbx
    xor edi, edi
    mov esi, PERF_ARENA_SIZE
    mov edx, PROT_READ_WRITE
    mov ecx, MAP_PRIVATE_ANON
    mov r8d, -1
    xor r9d, r9d
    call mmap wrt ..plt
    cmp rax, -1
    je .fail
    mov rbx, rax
    movaps xmm0, [rel perf_trampoline]
    xor ecx, ecx
.fill:
    movaps [rbx + rcx], xmm0
    add ecx, PERF_TRAMPOLINE_SIZE
    cmp ecx, PERF_ARENA_SIZE
    jb .fill
    mov rdi, rbx
    mov esi, PERF_ARENA_SIZE
    mov edx, PROT_READ_EXEC
    call mprotect wrt ..plt
    test eax, eax
    js .unmap
    mov [rel perf_next], rbx
    add rbx, PERF_ARENA_SIZE
    mov [rel perf_end], rbx
    xor eax, eax
    pop rbx
    leave
    ret
.unmap:
    call __errno_location wrt ..plt
    push qword [rax]
    push rax
    mov rdi, rbx
    mov esi, PERF_ARENA_SIZE
    call munmap wrt ..plt
    pop rax
    pop rcx
    mov [rax], ecx
.fail:
    mov eax, -1
    pop rbx
    leave
    ret
END_FUNC perf_arena_new

;; ============================================================================
;; perf_map_open() -> nothing; perf_map_fd is the map file, or -1
;; A map that cannot be opened leaves the program running, as in CPython.
;; perf_lock is held.
;; ============================================================================
PMO_NAME  equ 64
PMO_FRAME equ 64                ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL perf_map_open, PMO_FRAME
    call getpid wrt ..plt
    mov ecx, eax
    lea rdi, [rbp - PMO_NAME]
    mov esi, PMO_NAME
    CSTRING rdx, "/tmp/perf-%d.map"
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - PMO_NAME]
    mov esi, PERF_MAP_FLAGS
    mov edx, 0o600
    xor eax, eax
    call open wrt ..plt
    mov [rel perf_map_fd], eax
    leave
    ret
END_FUNC perf_map_open

;; ============================================================================
;; perf_map_write(rdi = PyCodeObject*, rsi = its trampoline) -> nothing
;; One line of the map, in one write.  perf_lock is held.
;; ============================================================================
PMW_ADDR  equ 8
PMW_QUAL  equ 16
PMW_FILE  equ 24
PMW_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL perf_map_write, PMW_FRAME
    push rbx
    push r12
    mov [rbp - PMW_ADDR], rsi
    mov rax, [rdi + PyCodeObject.co_qualname]
    add rax, PyStrObject.data
    mov [rbp - PMW_QUAL], rax
    mov rcx, [rdi + PyCodeObject.co_filename]
    add rcx, PyStrObject.data
    mov [rbp - PMW_FILE], rcx
    cmp dword [rel perf_map_fd], 0
    jge .have_fd
    call perf_map_open
    cmp dword [rel perf_map_fd], 0
    jl .out
.have_fd:
    mov rdi, [rbp - PMW_QUAL]
    call strlen wrt ..plt
    mov r12, rax
    mov rdi, [rbp - PMW_FILE]
    call strlen wrt ..plt
    lea r12, [r12 + rax + 48]   ; room for the rest of the line
    mov rdi, r12
    call ap_malloc
    mov rbx, rax
    mov rdi, rbx
    mov rsi, r12
    CSTRING rdx, `%lx %x py::%s:%s\n`
    mov rcx, [rbp - PMW_ADDR]
    mov r8d, PERF_TRAMPOLINE_SIZE
    mov r9, [rbp - PMW_QUAL]
    push rax                    ; for the alignment
    push qword [rbp - PMW_FILE]
    xor eax, eax
    call snprintf wrt ..plt
    add rsp, 16
    mov edi, [rel perf_map_fd]
    mov rsi, rbx
    movsxd rdx, eax
    call write wrt ..plt
    mov rdi, rbx
    call ap_free
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC perf_map_write

;; ============================================================================
;; perf_eval_frame(rdi = PyFrame*) -> rax = Value, as eval_frame's
;; Fails: 0
;; eval_frame while perf is on: enter it through the code object's trampoline.
;; ============================================================================
global perf_eval_frame
DEF_FUNC perf_eval_frame
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rdi + PyFrame.code]
    mov rax, [r12 + PyCodeObject.co_perf]
    mov rcx, rax
    shr rcx, PERF_GEN_SHIFT
    cmp rcx, [rel perf_generation]
    jne .make
.have:
    shl rax, 64 - PERF_GEN_SHIFT
    shr rax, 64 - PERF_GEN_SHIFT
    mov rcx, rax
    lea rax, [rel eval_frame_plain]
    mov rdi, rbx
    pop r12
    pop rbx
    leave
    jmp rcx

.make:
    lea rdi, [rel perf_lock]
    call rt_mutex_lock
    mov rax, [r12 + PyCodeObject.co_perf]   ; another thread may have made it
    mov rcx, rax
    shr rcx, PERF_GEN_SHIFT
    cmp rcx, [rel perf_generation]
    je .made
    mov rax, [rel perf_next]
    cmp rax, [rel perf_end]
    jb .have_room
    call perf_arena_new         ; err: eax, below
    test eax, eax
    js .without
.have_room:
    mov rdi, r12
    mov rsi, [rel perf_next]
    call perf_map_write
    mov rax, [rel perf_generation]
    shl rax, PERF_GEN_SHIFT
    or rax, [rel perf_next]
    add qword [rel perf_next], PERF_TRAMPOLINE_SIZE
    mov [r12 + PyCodeObject.co_perf], rax
.made:
    push rax
    push rax
    lea rdi, [rel perf_lock]
    call rt_mutex_unlock
    pop rax
    pop rax
    jmp .have

.without:
    ; No memory for one: the frame runs without a name.
    lea rdi, [rel perf_lock]
    call rt_mutex_unlock
    mov rdi, rbx
    pop r12
    pop rbx
    leave
    jmp eval_frame_plain
END_FUNC perf_eval_frame

;; ============================================================================
;; perf_activate() -> eax = 0
;; Fails: -1
;; Every frame entered from here on, in any thread, has its trampoline.
;; ============================================================================
global perf_activate
DEF_FUNC perf_activate, 8               ; + 1 push = 16, 16-aligned
    push rbx
    lea rdi, [rel perf_lock]
    call rt_mutex_lock
    mov rax, [rel perf_next]
    cmp rax, [rel perf_end]
    jb .have_room
    call perf_arena_new         ; err: eax, below
    test eax, eax
    js .fail
.have_room:
    cmp dword [rel perf_map_fd], 0
    jge .have_map
    call perf_map_open
.have_map:
    call perf_next_generation
    lea rdi, [rel perf_lock]
    call rt_mutex_unlock

    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov byte [rel perf_active], SYSTRACE_ANY_PERF
    mov rax, [rel tstate_list_head]
.threads:
    test rax, rax
    jz .linked
    lock or qword [rax + ThreadState.systrace_any], SYSTRACE_ANY_PERF
    mov rax, [rax + ThreadState.ts_next]
    jmp .threads
.linked:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    xor eax, eax
    pop rbx
    leave
    ret
.fail:
    lea rdi, [rel perf_lock]
    call rt_mutex_unlock
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    mov eax, -1
    pop rbx
    leave
    ret
END_FUNC perf_activate

;; perf_next_generation() -> nothing; the trampolines there are go out of use
DEF_FUNC_BARE_LOCAL perf_next_generation
    mov rax, [rel perf_generation]
    inc rax
    movzx eax, ax
    test eax, eax
    jnz .store
    inc eax                     ; 0 is a code object that has had none
.store:
    mov [rel perf_generation], rax
    ret
END_FUNC perf_next_generation

;; ============================================================================
;; perf_deactivate() -> nothing
;; Frames already entered keep their trampolines until they return.
;; ============================================================================
global perf_deactivate
DEF_FUNC perf_deactivate
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov byte [rel perf_active], 0
    mov rax, [rel tstate_list_head]
.threads:
    test rax, rax
    jz .unlinked
    lock and qword [rax + ThreadState.systrace_any], ~SYSTRACE_ANY_PERF
    mov rax, [rax + ThreadState.ts_next]
    jmp .threads
.unlinked:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    leave
    ret
END_FUNC perf_deactivate

;; ============================================================================
;; perf_after_fork_child() -> nothing
;; The child is another process to perf: its own map, and new trampolines that
;; are in it.
;; ============================================================================
global perf_after_fork_child
DEF_FUNC perf_after_fork_child
    mov dword [rel perf_lock], 0
    mov edi, [rel perf_map_fd]
    test edi, edi
    js .closed
    call close wrt ..plt
    mov dword [rel perf_map_fd], -1
.closed:
    cmp byte [rel perf_active], 0
    je .out
    call perf_next_generation
    call perf_map_open
.out:
    leave
    ret
END_FUNC perf_after_fork_child
