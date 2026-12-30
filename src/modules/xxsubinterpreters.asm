; xxsubinterpreters.asm - the _xxsubinterpreters module.
;
; Each subinterpreter is an InterpState with its own thread (no GIL).
; create() spawns the thread, which waits on the interpreter's join_cond
; for a job (a code string), compiles and runs it, and reports the
; exception back through job_exc.  run_string blocks the caller until
; the job finishes; destroy sets shutdown and joins.

%include "interpstate.inc"
%include "macros.inc"
%include "object.inc"
%include "compiler.inc"

extern ap_malloc
extern aligned_alloc
extern interp_new
extern tstate_install
extern dict_new
extern frame_new
extern frame_free
extern eval_frame
extern compile_source
extern obj_decref
extern obj_incref
extern str_from_cstr_heap
extern val_from_i64
extern set_exception
extern exc_ValueError_type
extern exc_TypeError_type
extern pthread_create
extern pthread_join
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern pthread_cond_wait
extern pthread_cond_signal
extern gc_enabled
extern builtin_func_new
extern dict_set_str
extern str_intern_cstr
extern obj_as_index
extern list_new
extern list_append
extern bool_true
extern bool_false
extern str_type
extern bytes_type
extern tuple_type

section .bss
alignb 64
alignb 8
xx_list: resq 1
xx_list_n: resq 1
xx_list_cap: resq 1

section .rodata
xx_e_nargs:    db "_xxsubinterpreters: wrong number of arguments", 0
xx_e_id:       db "no such interpreter", 0

section .text

;; xx_find(rdi = id) -> rax = InterpState* or 0
DEF_FUNC_LOCAL xx_find
    push rbx
    xor eax, eax
    cmp qword [rel xx_list_n], 0
    je .done
    mov rbx, [rel xx_list]
    xor ecx, ecx
.loop:
    cmp rcx, [rel xx_list_n]
    jae .done
    mov rax, [rbx + rcx*8]
    cmp [rax + InterpState.id], rdi
    je .done
    inc rcx
    jmp .loop
.done:
    pop rbx
    leave
    ret
END_FUNC xx_find

;; xx_thread_main(rdi = InterpState*) -> void
XT_IP equ 8
XT_TS equ 16
XT_FRAME equ 48             ; + 3 pushes = 48, 16-aligned
XT_FR equ 24
XT_FN equ 32
DEF_FUNC_LOCAL xx_thread_main, XT_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - XT_IP], rdi
    ; own ThreadState, inheriting this interpreter
    mov edi, 64
    mov esi, (ThreadState_size + 63) & ~63
    call aligned_alloc
    test rax, rax
    jz .exit
    mov [rbp - XT_TS], rax
    mov rdi, rax
    mov ecx, (ThreadState_size + 63) & ~63
    shr ecx, 3
    xor eax, eax
    rep stosq
    mov rdi, [rbp - XT_TS]
    call tstate_install
    mov rax, [rbp - XT_IP]
    mov [gs:ThreadState.interp], rax
    mov rbx, [rbp - XT_IP]
.loop:
    ; wait for a job or shutdown
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
.wait:
    cmp qword [rbx + InterpState.job], 0
    jne .have_job
    cmp dword [rbx + InterpState.shutdown], 0
    jne .exit_locked
    lea rdi, [rbx + InterpState.join_cond]
    lea rsi, [rbx + InterpState.join_lock]
    call pthread_cond_wait wrt ..plt
    jmp .wait
.have_job:
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    ; run the job: compile_source(job, "<string>", CMODE_EXEC)
    mov r12, [rbx + InterpState.job]
    CSTRING rsi, "<string>"
    call str_from_cstr_heap
    mov [rbp - XT_FN], rax
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, [r12 + PyStrObject.ob_size]
    mov rdx, [rbp - XT_FN]
    mov ecx, CMODE_EXEC
    call compile_source
    mov r13, rax
    mov rdi, [rbp - XT_FN]
    call obj_decref
    test r13, r13
    jz .job_exc
    ; fresh globals dict; builtins dict is process-global and shared
    xor edi, edi
    call dict_new
    mov r14, rax
    mov rdi, r13
    mov rsi, r14
    extern builtins_dict_global
    mov rdx, [rel builtins_dict_global]
    mov rcx, r14
    call frame_new
    mov [rbp - XT_FR], rax
    mov rdi, rax
    call eval_frame
    mov rdi, [rbp - XT_FR]
    call frame_free
    mov rdi, r13
    call obj_decref
    mov rdi, r14
    call obj_decref
    mov rax, [gs:ThreadState.current_exception]
    mov [rbx + InterpState.job_exc], rax
    mov qword [gs:ThreadState.current_exception], 0
    jmp .job_done
.job_exc:
    mov rax, [gs:ThreadState.current_exception]
    mov [rbx + InterpState.job_exc], rax
    mov qword [gs:ThreadState.current_exception], 0
.job_done:
    mov qword [rbx + InterpState.job], 0
    mov dword [rbx + InterpState.job_done], 1
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
    jmp .loop
.exit_locked:
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
.exit:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_thread_main

;; _xxsubinterpreters.create(config=None) -> int id
XXC_FRAME equ 32
DEF_FUNC_LOCAL xx_create, XXC_FRAME
    push rbx
    push r12
    call interp_new
    test rax, rax
    jz .fail
    mov rbx, rax
    ; share the main interpreter's builtins module (read-mostly)
    mov rax, [gs:ThreadState.interp]
    mov rax, [rax + InterpState.builtins]
    mov [rbx + InterpState.builtins], rax
    ; seed sys.modules from a shallow copy of the main interpreter's, so
    ; LOAD_GLOBAL fallbacks find the already-loaded modules
    mov rax, [gs:ThreadState.interp]
    mov rdi, [rax + InterpState.sys_modules]
    extern dict_copy_shallow
    call dict_copy_shallow
    mov [rbx + InterpState.sys_modules], rax
    ; register in xx_list
    mov rax, [rel xx_list_n]
    cmp rax, [rel xx_list_cap]
    jb .have_room
    mov edi, 8
    call ap_malloc
    mov [rel xx_list], rax
    mov qword [rel xx_list_cap], 8
.have_room:
    mov rax, [rel xx_list_n]
    mov rcx, [rel xx_list]
    mov [rcx + rax*8], rbx
    inc qword [rel xx_list_n]
    ; (index reloaded: the grow path overwrote rax with the new list)
    ; spawn thread: pthread_create(thread, attr, start, arg)
    lea rdi, [rbx + InterpState.thread]
    xor esi, esi
    lea rdx, [rel xx_thread_main]
    mov rcx, rbx
    call pthread_create wrt ..plt
    test eax, eax
    jnz .fail
    mov rdi, [rbx + InterpState.id]
    call val_from_i64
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
END_FUNC xx_create

;; _xxsubinterpreters.run_string(id, script) -> None or raises
XXR_FRAME equ 32
XXR_ARGS equ 8
XXR_JOB equ 16
DEF_FUNC_LOCAL xx_run_string, XXR_FRAME
    push rbx
    push r12
    mov [rbp - XXR_ARGS], rdi
    cmp rsi, 2
    jne .nargs
    mov rdi, [rdi]
    call obj_as_index ; err: checked by js below
    test rax, rax
    js .fail
    mov rdi, rax
    call xx_find
    test rax, rax
    jz .bad_id
    mov rbx, rax
    ; job = script (args[1]), keep a reference
    mov rdi, [rbp - XXR_ARGS]
    mov rdi, [rdi + 8]
    call obj_incref
    mov [rbp - XXR_JOB], rdi
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
    mov rax, [rbp - XXR_JOB]
    mov [rbx + InterpState.job], rax
    mov dword [rbx + InterpState.job_done], 0
    mov qword [rbx + InterpState.job_exc], 0
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
    ; GC stop-the-world waits for every thread at a safepoint; a thread
    ; parked in cond_wait never parks, so defer collections for the whole
    ; wait, not just the cond_wait call.
    mov qword [rel gc_enabled], 0
.wait:
    cmp dword [rbx + InterpState.job_done], 0
    jne .done
    lea rdi, [rbx + InterpState.join_cond]
    lea rsi, [rbx + InterpState.join_lock]
    call pthread_cond_wait wrt ..plt
    jmp .wait
.done:
    mov qword [rel gc_enabled], 1
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    mov rax, [rbx + InterpState.job_exc]
    test rax, rax
    jz .ok
    mov qword [gs:ThreadState.current_exception], rax
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xx_e_nargs]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.bad_id:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    jmp .fail
END_FUNC xx_run_string

;; _xxsubinterpreters.destroy(id) -> None
XXD_FRAME equ 40
DEF_FUNC_LOCAL xx_destroy, XXD_FRAME
    push rbx
    cmp rsi, 1
    jne .nargs
    mov rdi, [rdi]
    call obj_as_index ; err: checked by js below
    test rax, rax
    js .fail
    mov rdi, rax
    call xx_find
    test rax, rax
    jz .bad_id
    mov rbx, rax
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
    mov dword [rbx + InterpState.shutdown], 1
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    mov rdi, [rbx + InterpState.thread]
    xor esi, esi
    call pthread_join wrt ..plt
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xx_e_nargs]
    call set_exception
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
.bad_id:
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    jmp .fail
END_FUNC xx_destroy

;; _xxsubinterpreters.is_shareable(rdi = obj) -> bool
DEF_FUNC xx_is_shareable
    ; shareable: None, bool, int, float, str, bytes, tuple of shareable
    extern none_singleton
    cmp rdi, [rel none_singleton]
    je .yes
    cmp rdi, [rel bool_true]
    je .yes
    cmp rdi, [rel bool_false]
    je .yes
    V_IS_INT rdi, rax
    jae .yes
    V_IS_FLOAT rdi, rax
    jb .yes
    ; pointer types: check str/bytes/tuple
    V_TEST_PTR rdi, rax
    ja .no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .yes
    IS_TYPE rax, bytes_type
    je .yes
    IS_TYPE rax, tuple_type
    jne .no
    ; tuple: every item shareable (recursive, no cycles possible)
    mov rcx, [rdi + PyTupleObject.ob_size]
    xor edx, edx
.tup_loop:
    cmp rdx, rcx
    jae .yes
    mov rdi, [rdi + PyTupleObject.ob_item + rdx*8]
    push rcx
    push rdx
    call xx_is_shareable
    pop rdx
    pop rcx
    test eax, eax
    jz .no
    inc rdx
    jmp .tup_loop
.yes:
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.no:
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
END_FUNC xx_is_shareable

;; _xxsubinterpreters.list_all() -> list of int ids
XXL_I equ 8
DEF_FUNC_LOCAL xx_list_all, 24
    push rbx
    mov edi, [rel xx_list_n]
    movsxd rdi, edi
    call list_new
    test rax, rax
    jz .fail
    mov rbx, rax
    xor ecx, ecx
.loop:
    cmp rcx, [rel xx_list_n]
    jae .done
    mov rax, [rel xx_list]
    mov rax, [rax + rcx*8]
    mov rdi, [rax + InterpState.id]
    call val_from_i64
    mov [rbp - XXL_I], rcx
    mov rdi, rbx
    mov rsi, rax
    call list_append ; err: Fails only on OOM; ignored
    mov rcx, [rbp - XXL_I]
    inc rcx
    jmp .loop
.done:
    mov rax, rbx
    pop rbx
    ret
.fail:
    xor eax, eax
    pop rbx
    ret
END_FUNC xx_list_all

;; _xxsubinterpreters.get_main() -> int id of main interpreter (1)
DEF_FUNC_LOCAL xx_get_main
    mov eax, 1
    call val_from_i64
    ret
END_FUNC xx_get_main

section .rodata
xx_n_create:      db "create", 0
xx_n_destroy:     db "destroy", 0
xx_n_run_string:  db "run_string", 0
xx_n_is_shareable: db "is_shareable", 0
xx_n_list_all:    db "list_all", 0
xx_n_get_main:    db "get_main", 0

section .text
;; xxsubinterpreters_module_create(rdi = module dict) -> rax = module
XXM_NAME equ 8
DEF_FUNC xxsubinterpreters_module_create, 16
    push rbx
    push r12
    mov r12, rdi
    MODULE_ADD_FUNC xx_create, xx_n_create
    MODULE_ADD_FUNC xx_destroy, xx_n_destroy
    MODULE_ADD_FUNC xx_run_string, xx_n_run_string
    MODULE_ADD_FUNC xx_is_shareable, xx_n_is_shareable
    MODULE_ADD_FUNC xx_list_all, xx_n_list_all
    MODULE_ADD_FUNC xx_get_main, xx_n_get_main
    CSTRING rdi, "_xxsubinterpreters"
    call str_from_cstr_heap
    mov [rbp - XXM_NAME], rax
    mov rdi, rax
    mov rsi, r12
    extern module_new
    call module_new
    mov rdi, [rbp - XXM_NAME]
    call obj_decref
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxsubinterpreters_module_create
