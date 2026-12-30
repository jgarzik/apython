; interp.asm - InterpState: one per interpreter, reached through gs.
;
; interp_new allocates and zero-fills an InterpState, takes the next id
; from the process counter, and registers it in the interpreter list.
; interp_current answers the current thread's interpreter through gs.

%include "interpstate.inc"
%include "macros.inc"
%include "sync.inc"

extern ap_malloc
extern ap_realloc
extern ap_memset
extern pthread_mutex_init
extern pthread_cond_init

section .data
alignb 8
interp_next_id:   dq -1       ; main interpreter gets id 0

section .bss
alignb 64
interp_list_lock: resd 1
alignb 8
interp_list:      resq 1       ; InterpState*[cap]
interp_list_n:    resq 1
interp_list_cap:  resq 1

section .text

;; interp_new() -> rax = InterpState* (0 on OOM)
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

    ; id: next from the process counter (main gets 1)
    RT_LOCK_GATED interp_list_lock
    inc qword [rel interp_next_id]
    mov rax, [rel interp_next_id]
    RT_UNLOCK_GATED interp_list_lock
    mov [r12 + InterpState.id], rax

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
    mov rax, [rel interp_list_cap]
    shl rax, 1
    cmp rax, 8
    jae .grow
    mov eax, 8
.grow:
    mov rdi, [rel interp_list]
    mov rsi, rax
    call ap_realloc
    test rax, rax
    jz .fail_unlock
    mov [rel interp_list], rax
    mov [rel interp_list_cap], rsi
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
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC interp_new

;; interp_current() -> rax = the current thread's InterpState*
DEF_FUNC_BARE interp_current
    mov rax, [gs:ThreadState.interp]
    ret
END_FUNC interp_current
