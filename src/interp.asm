; interp.asm - InterpState: one per interpreter, reached through gs.
;
; interp_new allocates and zero-fills an InterpState, takes the next id
; from the process counter, and registers it in the interpreter list.
; interp_unregister removes an interpreter from the list, and interp_free
; releases its synchronization primitives and memory.

%include "interpstate.inc"
%include "macros.inc"
%include "sync.inc"

extern ap_malloc
extern ap_realloc
extern ap_free
extern ap_memset
extern ap_memmove
extern pthread_mutex_init
extern pthread_mutex_destroy
extern pthread_cond_init
extern pthread_cond_destroy

section .data
alignb 8
interp_next_id:   dq -1       ; main interpreter gets id 0

section .bss
alignb 64
interp_list_lock: resd 1
alignb 8
global interp_main_ptr
interp_main_ptr:  resq 1       ; main InterpState* (id 0)
global interp_list
interp_list:      resq 1       ; InterpState*[cap]
global interp_list_n
interp_list_n:    resq 1
interp_list_cap:  resq 1

section .text

;; ============================================================================
;; interp_new() -> rax = InterpState* (0 on OOM)
;; ============================================================================
DEF_FUNC interp_new
    push rbx
    push r12
    mov edi, InterpState_size
    call ap_malloc
    test rax, rax
    jz .fail
    mov r12, rax
    mov rdi, rax
    xor esi, esi
    mov edx, InterpState_size
    call ap_memset

    ; Initialize per-interpreter defaults.
    mov qword [r12 + InterpState.recursion_limit], 1000
    extern sys_int_max_str_digits
    mov rax, [rel sys_int_max_str_digits]
    mov [r12 + InterpState.int_max_str_digits], rax

    ; id: next from the process counter (main gets 0)
    RT_LOCK_GATED interp_list_lock
    inc qword [rel interp_next_id]
    mov rax, [rel interp_next_id]
    RT_UNLOCK_GATED interp_list_lock
    mov [r12 + InterpState.id], rax
    test rax, rax
    jnz .not_main
    mov [rel interp_main_ptr], r12
.not_main:

    ; mutexes and condvar, zeroed by ap_memset but init is explicit
    lea rdi, [r12 + InterpState.lock]
    xor esi, esi
    call pthread_mutex_init wrt ..plt
    lea rdi, [r12 + InterpState.join_lock]
    xor esi, esi
    call pthread_mutex_init wrt ..plt
    lea rdi, [r12 + InterpState.join_cond]
    xor esi, esi
    call pthread_cond_init wrt ..plt

    ; register
    RT_LOCK_GATED interp_list_lock
    mov rax, [rel interp_list_n]
    cmp rax, [rel interp_list_cap]
    jb .have_room
    mov rbx, [rel interp_list_cap]
    shl rbx, 1
    cmp rbx, 8
    jae .grow
    mov ebx, 8
.grow:
    mov rdi, [rel interp_list]
    mov rsi, rbx
    shl rsi, 3
    call ap_realloc
    test rax, rax
    jz .fail_unlock
    mov [rel interp_list], rax
    mov [rel interp_list_cap], rbx
.have_room:
    mov rax, [rel interp_list_n]
    mov rcx, [rel interp_list]
    mov [rcx + rax*8], r12
    inc qword [rel interp_list_n]
    RT_UNLOCK_GATED interp_list_lock
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.fail_unlock:
    RT_UNLOCK_GATED interp_list_lock
    mov rdi, r12
    call interp_free
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC interp_new

;; ============================================================================
;; interp_unregister(rdi = InterpState*) -> void
;; Removes an InterpState* from interp_list under interp_list_lock.
;; ============================================================================
DEF_FUNC interp_unregister, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    RT_LOCK_GATED interp_list_lock
    mov rcx, [rel interp_list]
    test rcx, rcx
    jz .done
    mov rdx, [rel interp_list_n]
    xor eax, eax
.loop:
    cmp rax, rdx
    jae .done
    cmp [rcx + rax*8], rbx
    je .found
    inc rax
    jmp .loop
.found:
    lea r8, [rdx - 1]
    sub r8, rax
    shl r8, 3
    jz .shrink
    lea rdi, [rcx + rax*8]
    lea rsi, [rdi + 8]
    mov rdx, r8
    call ap_memmove
.shrink:
    dec qword [rel interp_list_n]
.done:
    RT_UNLOCK_GATED interp_list_lock
    pop rbx
    leave
    ret
END_FUNC interp_unregister

;; ============================================================================
;; interp_free(rdi = InterpState*) -> void
;; Destroys synchronization primitives and frees the InterpState allocation.
;; ============================================================================
DEF_FUNC interp_free, 8         ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test rbx, rbx
    jz .done
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_destroy wrt ..plt
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_destroy wrt ..plt
    lea rdi, [rbx + InterpState.lock]
    call pthread_mutex_destroy wrt ..plt
    mov rdi, rbx
    call ap_free
.done:
    pop rbx
    leave
    ret
END_FUNC interp_free

;; ============================================================================
;; interp_reset_after_fork() -> void
;; Reset interp_list_lock and drop non-surviving interpreters in a forked child.
;; ============================================================================
global interp_reset_after_fork
DEF_FUNC_BARE interp_reset_after_fork
    mov dword [rel interp_list_lock], 0
    mov rax, [rel interp_list]
    test rax, rax
    jz .done
    mov rcx, [gs:ThreadState.interp]
    test rcx, rcx
    jz .empty
    mov [rax], rcx
    mov qword [rel interp_list_n], 1
    ret
.empty:
    mov qword [rel interp_list_n], 0
.done:
    ret
END_FUNC interp_reset_after_fork
