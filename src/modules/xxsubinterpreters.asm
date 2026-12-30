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
%include "clinic.inc"
%include "attach.inc"
%include "syscall.inc"

extern ap_malloc
extern ap_realloc
extern aligned_alloc
extern free
extern interp_new
extern interp_unregister
extern interp_free
extern interp_main_ptr
extern tstate_install
extern tstate_link_started
extern rt_begin_thread_start
extern rt_cancel_thread_start
extern rt_attach
extern rt_detach
extern rt_tid_alloc
extern rt_tstate_key
extern brc_register_thread
extern faulthandler_install_altstack
extern thread_worker_exit
extern sys_module_clone_subinterp
extern subinterp_clear_state
extern dict_new
extern frame_new
extern frame_free
extern eval_frame
extern compile_source
extern obj_decref
extern obj_incref
extern str_from_cstr_heap
extern val_from_i64
extern clinic_bind
extern obj_is_true
extern dict_set
extern type_stamp_methods
extern str_concat
extern exc_RuntimeError_type
extern exc_from_cstr
extern obj_str
extern type_from_parts
extern tuple_new
extern core_publish_str
extern set_exception
extern exc_ValueError_type
extern exc_TypeError_type
extern pthread_create
extern pthread_join
extern pthread_self
extern pthread_setspecific
extern pthread_sigmask
extern sigfillset
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern pthread_cond_wait
extern pthread_cond_signal
extern builtin_func_new
extern gc_alloc
extern gc_track
extern gc_untrack
extern gc_dealloc
extern ap_strlen
extern ap_memcpy
extern ap_memmove
extern ap_free
extern math_to_double
extern obj_hash
extern float_type
extern instance_setattr
extern type_type
extern int_base_str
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

XX_TSTATE_ALLOC equ (ThreadState_size + 63) & ~63
XX_SIG_SETMASK  equ 2

section .bss
alignb 64
xx_list_lock: resd 1
alignb 8
xx_list: resq 1
xx_list_n: resq 1
xx_list_cap: resq 1
xx_run_failed_type: resq 1

section .rodata
xx_e_nargs:    db "_xxsubinterpreters: wrong number of arguments", 0
xx_e_id:       db "unrecognized interpreter ID", 0
xx_e_running:  db "interpreter already running", 0
xx_e_main_del: db "cannot destroy the main interpreter", 0
xx_e_cur_del:  db "cannot destroy the current interpreter", 0
xx_e_busy_del: db "cannot destroy interpreter while it is running", 0
xx_e_spawn:    db "interpreter creation failed", 0
xx_boot_src:   db "import _importlib_bootstrap", 0
xx_boot_len    equ $ - xx_boot_src - 1

section .text

;; ============================================================================
;; xx_find_locked(rdi = id) -> rax = InterpState* or 0
;; Caller must hold xx_list_lock (for id != 0).
;; ============================================================================
DEF_FUNC_LOCAL xx_find_locked
    push rbx
    xor eax, eax
    test rdi, rdi
    jnz .scan
    mov rax, [rel interp_main_ptr]
    jmp .done
.scan:
    cmp qword [rel xx_list_n], 0
    je .done
    mov rbx, [rel xx_list]
    xor ecx, ecx
.loop:
    cmp rcx, [rel xx_list_n]
    jae .miss
    mov rax, [rbx + rcx*8]
    cmp [rax + InterpState.id], rdi
    je .done
    inc rcx
    jmp .loop
.miss:
    xor eax, eax
.done:
    pop rbx
    leave
    ret
END_FUNC xx_find_locked

;; ============================================================================
;; xx_find(rdi = id) -> rax = InterpState* or 0
;; ============================================================================
DEF_FUNC_LOCAL xx_find, 8       ; + 1 push = 16, 16-aligned
    push rbx
    RT_LOCK_GATED xx_list_lock
    call xx_find_locked
    mov rbx, rax
    RT_UNLOCK_GATED xx_list_lock
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC xx_find

;; ============================================================================
;; xx_remove_locked(rdi = InterpState*) -> nothing
;; Caller must hold xx_list_lock.
;; ============================================================================
DEF_FUNC_LOCAL xx_remove_locked, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rel xx_list]
    xor ecx, ecx
.loop:
    cmp rcx, [rel xx_list_n]
    jae .done
    cmp qword [rbx + rcx*8], rdi
    je .found
    inc rcx
    jmp .loop
.found:
    mov rax, [rel xx_list_n]
    lea rdx, [rax - 1]
    sub rdx, rcx
    shl rdx, 3
    jz .shrink
    lea rsi, [rbx + rcx*8 + 8]
    lea rdi, [rbx + rcx*8]
    call ap_memmove
.shrink:
    dec qword [rel xx_list_n]
.done:
    pop rbx
    leave
    ret
END_FUNC xx_remove_locked

;; ============================================================================
;; xx_run_bootstrap() -> eax = 0 on success, -1 on error
;; Runs "import _importlib_bootstrap" in a temporary dict inside the newly
;; created subinterpreter so importlib installs its finders and __main__.__loader__.
;; ============================================================================
XRB_FN   equ 8
XRB_FR   equ 16
XRB_FRAME equ 16                ; + 3 pushes = 40 -> wait: pad to 24 (+ 3 = 48)
DEF_FUNC_LOCAL xx_run_bootstrap, 24 ; + 3 pushes = 48, 16-aligned
    push rbx
    push r12
    push r13

    CSTRING rdi, "<subinterp-bootstrap>"
    call str_from_cstr_heap
    mov [rbp - XRB_FN], rax
    lea rdi, [rel xx_boot_src]
    mov rsi, xx_boot_len
    mov rdx, rax
    mov ecx, CMODE_EXEC
    call compile_source
    mov r12, rax                ; code
    mov rdi, [rbp - XRB_FN]
    call obj_decref
    test r12, r12
    jz .err

    call dict_new
    mov r13, rax                ; temporary globals dict
    INTERP_GET rax, builtins
    mov rdx, [rax + PyModuleObject.mod_dict]
    mov rdi, r12
    mov rsi, r13
    mov rcx, r13
    call frame_new
    mov [rbp - XRB_FR], rax
    mov rdi, rax
    call eval_frame
    mov rbx, rax
    mov rdi, [rbp - XRB_FR]
    call frame_free
    mov rdi, rbx
    XDECREF_V rdi, rcx
    mov rdi, r13
    call obj_decref
    mov rdi, r12
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .err
    xor eax, eax
    jmp .done
.err:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .err_ret
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.err_ret:
    mov eax, -1
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_run_bootstrap

;; ============================================================================
;; xx_thread_main(rdi = InterpState*) -> rax = NULL
;;
;; Dedicated pthread for a subinterpreter.  Follows the exact runtime thread
;; registration and teardown protocol as thread_entry in src/modules/thread.asm
;; so BRC, biased locks, STW GC, and allocators treat it identically to any
;; other Python thread.
;; ============================================================================
XT_FR    equ 8
XT_FN    equ 16
XT_RES   equ 24
XT_FRAME equ 32                 ; + 4 pushes = 64, 16-aligned
DEF_FUNC_LOCAL xx_thread_main, XT_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi                ; rbx = InterpState*

    ; Register this pthread with the free-threaded runtime (mirrors thread_entry).
    mov rdi, [rbx + InterpState.tstate_init]
    mov qword [rbx + InterpState.tstate_init], 0
    call tstate_install
    mov [gs:ThreadState.interp], rbx
    call faulthandler_install_altstack
    mov edi, [rel rt_tstate_key]
    mov rsi, [gs:ThreadState.ts_self]
    call pthread_setspecific wrt ..plt
    call rt_tid_alloc
    mov [gs:ThreadState.ts_tid], eax
    mov dword [gs:ThreadState.ts_state], TS_STATE_DETACHED
    mov rdi, [gs:ThreadState.ts_self]
    call brc_register_thread
    call pthread_self wrt ..plt
    mov [gs:ThreadState.ts_ident], rax
    mov eax, SYS_gettid
    syscall
    mov [gs:ThreadState.ts_native_id], rax
    call tstate_link_started
    call rt_attach

    ; Restore parent's signal mask now that gs, altstack, and ThreadState are live.
    mov edi, XX_SIG_SETMASK
    lea rsi, [rbx + InterpState.sigmask]
    xor edx, edx
    call pthread_sigmask wrt ..plt

    ; Initialize per-interpreter sys, builtins, __main__, and importlib.
    call sys_module_clone_subinterp
    test eax, eax
    jnz .init_fail
    call xx_run_bootstrap
    test eax, eax
    jnz .init_fail

    ; Signal xx_create that startup succeeded, and enter the wait loop while detached.
    call rt_detach
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
    mov dword [rbx + InterpState.ready], 1
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
    jmp .wait_locked

.init_fail:
    call rt_detach
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
    mov dword [rbx + InterpState.ready], -1
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    call rt_attach
    jmp .teardown

.wait_locked:
    ; Caller holds join_lock and is DETACHED.
    cmp qword [rbx + InterpState.job], 0
    jne .have_job
    cmp dword [rbx + InterpState.shutdown], 0
    jne .exit_locked
    lea rdi, [rbx + InterpState.join_cond]
    lea rsi, [rbx + InterpState.join_lock]
    call pthread_cond_wait wrt ..plt
    jmp .wait_locked

.have_job:
    mov r12, [rbx + InterpState.job]
    mov r14, [rbx + InterpState.job_shared]
    mov qword [rbx + InterpState.job], 0
    mov qword [rbx + InterpState.job_shared], 0
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    call rt_attach

    ; Compile script: compile_source(job, "<string>", CMODE_EXEC)
    CSTRING rdi, "<string>"
    call str_from_cstr_heap
    mov [rbp - XT_FN], rax
    lea rdi, [r12 + PyStrObject.data]
    mov rsi, [r12 + PyStrObject.ob_size]
    mov rdx, rax
    mov ecx, CMODE_EXEC
    call compile_source
    mov r13, rax                ; code or 0
    mov rdi, [rbp - XT_FN]
    call obj_decref
    mov rdi, r12
    call obj_decref             ; drop job's owned ref to script
    test r13, r13
    jz .job_compile_err

    ; Apply shared entries into persistent __main__.__dict__ (InterpState.globals).
    test r14, r14
    jz .no_shared
    mov rdi, r14
    mov rsi, [rbx + InterpState.globals]
    call xx_apply_shared
    mov rdi, r14
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .job_shared_err
.no_shared:
    mov rax, [rbx + InterpState.builtins]
    mov rdx, [rax + PyModuleObject.mod_dict]
    mov rsi, [rbx + InterpState.globals]
    mov rdi, r13
    mov rcx, rsi
    call frame_new
    mov [rbp - XT_FR], rax
    mov rdi, rax
    call eval_frame
    mov [rbp - XT_RES], rax
    mov rdi, [rbp - XT_FR]
    call frame_free
    mov rdi, [rbp - XT_RES]
    XDECREF_V rdi, rcx
    mov rdi, r13
    call obj_decref
    jmp .job_finish

.job_shared_err:
    mov rdi, r13
    call obj_decref
    jmp .job_finish

.job_compile_err:
    test r14, r14
    jz .job_finish
    mov rdi, r14
    call obj_decref

.job_finish:
    mov rax, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbx + InterpState.job_exc], rax

    call rt_detach
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
    mov dword [rbx + InterpState.job_done], 1
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
    jmp .wait_locked

.exit_locked:
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    call rt_attach

.teardown:
    call subinterp_clear_state
    xor edi, edi
    call thread_worker_exit
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_thread_main

;; ============================================================================
;; _xxsubinterpreters.create(*, isolated=True) -> InterpreterID
;; Fails: 0
;; ============================================================================
XXC_OUT    equ 8
XXC_RC     equ 16
XXC_NEWSET equ 144              ; sigset_t (128 bytes)
XXC_OLDSET equ 272              ; sigset_t (128 bytes)
XXC_FRAME  equ 272              ; + 2 pushes = 288, 16-aligned
DEF_FUNC_LOCAL xx_create, XXC_FRAME
    push rbx
    push r12
    mov qword [rbp - XXC_OUT], 0
    lea rdx, [rel xxc_spec]
    lea rcx, [rbp - XXC_OUT]
    call clinic_bind
    ERR_M1 .fail
    ; isolated kwarg: default True
    mov rdi, [rbp - XXC_OUT]
    test rdi, rdi
    jz .isolated_default
    call obj_is_true
    ERR_M1 .fail
    test eax, eax
    jz .not_isolated
.isolated_default:
    mov qword [rbp - XXC_OUT], ISF_ISOLATED
    jmp .have_isolated
.not_isolated:
    mov qword [rbp - XXC_OUT], 0
.have_isolated:
    call interp_new
    test rax, rax
    jz .fail_oom
    mov rbx, rax
    mov rax, [rbp - XXC_OUT]
    mov [rbx + InterpState.flags], rax

    ; Pre-allocate zeroed ThreadState for the worker thread.
    mov edi, 64
    mov esi, XX_TSTATE_ALLOC
    call aligned_alloc wrt ..plt
    test rax, rax
    jz .fail_interp
    mov [rbx + InterpState.tstate_init], rax
    mov rdi, rax
    mov ecx, XX_TSTATE_ALLOC / 8
    xor eax, eax
    rep stosq

    ; Enable concurrent runtime BEFORE spawning worker pthread.
    call rt_begin_thread_start

    lea rdi, [rbp - XXC_NEWSET]
    call sigfillset wrt ..plt
    mov edi, XX_SIG_SETMASK
    lea rsi, [rbp - XXC_NEWSET]
    lea rdx, [rbp - XXC_OLDSET]
    call pthread_sigmask wrt ..plt

    lea rsi, [rbp - XXC_OLDSET]
    lea rdi, [rbx + InterpState.sigmask]
    mov ecx, 16
    rep movsq

    lea rdi, [rbx + InterpState.thread]
    xor esi, esi
    lea rdx, [rel xx_thread_main]
    mov rcx, rbx
    call pthread_create wrt ..plt
    mov [rbp - XXC_RC], eax

    mov edi, XX_SIG_SETMASK
    lea rsi, [rbp - XXC_OLDSET]
    xor edx, edx
    call pthread_sigmask wrt ..plt

    cmp dword [rbp - XXC_RC], 0
    jne .fail_spawn
    mov dword [rbx + InterpState.thread_running], 1

    ; Wait for worker startup to complete (while detached for STW GC safety).
    call rt_detach
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
.wait_ready:
    cmp dword [rbx + InterpState.ready], 0
    jne .ready_done
    lea rdi, [rbx + InterpState.join_cond]
    lea rsi, [rbx + InterpState.join_lock]
    call pthread_cond_wait wrt ..plt
    jmp .wait_ready
.ready_done:
    mov r12d, [rbx + InterpState.ready]
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    call rt_attach

    cmp r12d, 1
    jne .fail_join

    ; Register in xx_list under xx_list_lock.
    RT_LOCK_GATED xx_list_lock
    mov rax, [rel xx_list_n]
    cmp rax, [rel xx_list_cap]
    jb .have_room
    mov r12, [rel xx_list_cap]
    shl r12, 1
    cmp r12, 8
    jae .grow
    mov r12d, 8
.grow:
    mov rdi, [rel xx_list]
    mov rsi, r12
    shl rsi, 3
    call ap_realloc
    test rax, rax
    jz .fail_list_unlock
    mov [rel xx_list], rax
    mov [rel xx_list_cap], r12
.have_room:
    mov rax, [rel xx_list_n]
    mov rcx, [rel xx_list]
    mov [rcx + rax*8], rbx
    inc qword [rel xx_list_n]
    RT_UNLOCK_GATED xx_list_lock

    mov rdi, [rbx + InterpState.id]
    mov esi, [rbx + InterpState.flags]
    call xx_id_make
    pop r12
    pop rbx
    leave
    ret

.fail_list_unlock:
    RT_UNLOCK_GATED xx_list_lock
    call rt_detach
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
    mov dword [rbx + InterpState.shutdown], 1
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    jmp .fail_join_detached
.fail_join:
    call rt_detach
.fail_join_detached:
    mov rdi, [rbx + InterpState.thread]
    xor esi, esi
    call pthread_join wrt ..plt
    call rt_attach
    jmp .fail_interp_only
.fail_spawn:
    call rt_cancel_thread_start
    mov rdi, [rbx + InterpState.tstate_init]
    test rdi, rdi
    jz .fail_interp_only
    call free wrt ..plt
.fail_interp_only:
    mov rdi, rbx
    call interp_unregister
    mov rdi, rbx
    call interp_free
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_spawn]
    call set_exception
    jmp .fail
.fail_interp:
    mov rdi, rbx
    call interp_unregister
    mov rdi, rbx
    call interp_free
.fail_oom:
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_spawn]
    call set_exception
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_create

;; ============================================================================
;; _xxsubinterpreters.run_string(id, script, shared=None) -> None or raises
;; Fails: 0
;; ============================================================================
XXR_ARGS   equ 24               ; 3 clinic slots at -24, -16, -8
XXR_JOB    equ 32
XXR_SHARED equ 40
XXR_FRAME  equ 48               ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL xx_run_string, XXR_FRAME
    push rbx
    push r12
    xor eax, eax
    mov [rbp - XXR_ARGS], rax
    mov [rbp - XXR_ARGS + 8], rax
    mov [rbp - XXR_ARGS + 16], rax
    lea rdx, [rel xxr_spec]
    lea rcx, [rbp - XXR_ARGS]
    call clinic_bind
    ERR_M1 .fail

    mov rdi, [rbp - XXR_ARGS]
    call obj_as_index           ; err: checked by js .oai_err
    test rax, rax
    js .oai_err
    mov r12, rax                ; r12 = interpreter id

    ; Validate script is exact str (or str subclass).
    mov rdi, [rbp - XXR_ARGS + 8]
    V_TEST_PTR rdi, rax
    ja .bad_script
    IS_OBJ_TYPE rdi, str_type
    jne .bad_script

    ; Validate shared is None or dict (refined with XID validation in Phase 3).
    mov rdi, [rbp - XXR_ARGS + 16]
    test rdi, rdi
    jz .shared_none
    IS_NONE rdi
    je .shared_none
    mov [rbp - XXR_SHARED], rdi
    jmp .shared_checked
.shared_none:
    mov qword [rbp - XXR_SHARED], 0
.shared_checked:

    ; Look up interpreter and atomically claim running=1 under xx_list_lock.
    RT_LOCK_GATED xx_list_lock
    mov rdi, r12
    call xx_find_locked
    test rax, rax
    jz .not_found_unlock
    mov rbx, rax
    cmp qword [rbx + InterpState.id], 0
    je .already_running_unlock
    cmp dword [rbx + InterpState.shutdown], 0
    jne .not_found_unlock
    cmp dword [rbx + InterpState.running], 0
    jne .already_running_unlock
    mov dword [rbx + InterpState.running], 1
    RT_UNLOCK_GATED xx_list_lock

    ; Take owned references for the worker thread.
    mov rdi, [rbp - XXR_ARGS + 8]
    call obj_incref
    mov [rbp - XXR_JOB], rdi
    mov rdi, [rbp - XXR_SHARED]
    test rdi, rdi
    jz .dispatch
    call obj_incref
.dispatch:
    call rt_detach
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
    mov rax, [rbp - XXR_JOB]
    mov [rbx + InterpState.job], rax
    mov rax, [rbp - XXR_SHARED]
    mov [rbx + InterpState.job_shared], rax
    mov dword [rbx + InterpState.job_done], 0
    mov qword [rbx + InterpState.job_exc], 0
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
.wait:
    cmp dword [rbx + InterpState.job_done], 0
    jne .done_wait
    lea rdi, [rbx + InterpState.join_cond]
    lea rsi, [rbx + InterpState.join_lock]
    call pthread_cond_wait wrt ..plt
    jmp .wait
.done_wait:
    mov r12, [rbx + InterpState.job_exc]
    mov qword [rbx + InterpState.job_exc], 0
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    call rt_attach

    RT_LOCK_GATED xx_list_lock
    mov dword [rbx + InterpState.running], 0
    RT_UNLOCK_GATED xx_list_lock

    test r12, r12
    jz .ok
    mov rdi, r12
    call xx_wrap_run_failed
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    mov qword [gs:ThreadState.current_exception], rbx
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.ok:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.oai_err:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    jmp .fail
.bad_script:
    SET_EXC exc_TypeError_type, "a string is required"
    jmp .fail
.not_found_unlock:
    RT_UNLOCK_GATED xx_list_lock
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    jmp .fail
.already_running_unlock:
    RT_UNLOCK_GATED xx_list_lock
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_running]
    call set_exception
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_run_string

;; ============================================================================
;; xx_stop_and_join(rdi = InterpState*) -> void
;; Signals shutdown, joins the worker pthread while detached, unregisters and
;; frees the InterpState.  Caller has already removed it from xx_list and set
;; shutdown = 1.
;; ============================================================================
DEF_FUNC_LOCAL xx_stop_and_join, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call rt_detach
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_lock wrt ..plt
    mov dword [rbx + InterpState.shutdown], 1
    lea rdi, [rbx + InterpState.join_cond]
    call pthread_cond_signal wrt ..plt
    lea rdi, [rbx + InterpState.join_lock]
    call pthread_mutex_unlock wrt ..plt
    cmp dword [rbx + InterpState.thread_running], 0
    je .no_join
    mov rdi, [rbx + InterpState.thread]
    xor esi, esi
    call pthread_join wrt ..plt
    mov dword [rbx + InterpState.thread_running], 0
.no_join:
    call rt_attach
    mov rdi, rbx
    call interp_unregister
    mov rdi, rbx
    call interp_free
    pop rbx
    leave
    ret
END_FUNC xx_stop_and_join

;; ============================================================================
;; xx_shutdown_all() -> void
;; Called from interp_shutdown during process exit to cleanly stop and join any
;; idle un-destroyed subinterpreters before finalization begins.
;; ============================================================================
DEF_FUNC xx_shutdown_all, 8     ; + 1 push = 16, 16-aligned
    push rbx
.loop:
    RT_LOCK_GATED xx_list_lock
    mov rax, [rel xx_list_n]
    test rax, rax
    jz .done_unlock
    dec rax
    mov rcx, [rel xx_list]
    mov rbx, [rcx + rax*8]
    mov [rel xx_list_n], rax
    mov dword [rbx + InterpState.shutdown], 1
    mov edx, [rbx + InterpState.running]
    RT_UNLOCK_GATED xx_list_lock
    test edx, edx
    jnz .loop
    mov rdi, rbx
    call xx_stop_and_join
    jmp .loop
.done_unlock:
    RT_UNLOCK_GATED xx_list_lock
    pop rbx
    leave
    ret
END_FUNC xx_shutdown_all

;; ============================================================================
;; _xxsubinterpreters.destroy(id) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL xx_destroy, 8    ; + 1 push = 16, 16-aligned
    push rbx
    cmp rsi, 1
    jne .nargs
    mov rdi, [rdi]
    call obj_as_index           ; err: checked by js .oai_err
    test rax, rax
    js .oai_err
    test rax, rax
    jz .main_id
    mov rbx, rax
    INTERP_GET rax, id
    cmp rax, rbx
    je .cur_id

    RT_LOCK_GATED xx_list_lock
    mov rdi, rbx
    call xx_find_locked
    test rax, rax
    jz .not_found_unlock
    mov rbx, rax
    cmp dword [rbx + InterpState.running], 0
    jne .running_unlock
    cmp dword [rbx + InterpState.shutdown], 0
    jne .not_found_unlock
    mov dword [rbx + InterpState.shutdown], 1
    mov rdi, rbx
    call xx_remove_locked
    RT_UNLOCK_GATED xx_list_lock

    mov rdi, rbx
    call xx_stop_and_join
    RET_NONE
    pop rbx
    leave
    ret
.oai_err:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    jmp .fail
.main_id:
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_main_del]
    call set_exception
    jmp .fail
.cur_id:
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_cur_del]
    call set_exception
    jmp .fail
.not_found_unlock:
    RT_UNLOCK_GATED xx_list_lock
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    jmp .fail
.running_unlock:
    RT_UNLOCK_GATED xx_list_lock
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_busy_del]
    call set_exception
    jmp .fail
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xx_e_nargs]
    call set_exception
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC xx_destroy

;; _xxsubinterpreters.is_shareable(rdi = obj) -> bool
DEF_FUNC_BARE_LOCAL xx_is_shareable_w
    mov rdi, [rdi]
    jmp xx_is_shareable
END_FUNC xx_is_shareable_w

;; xx_is_shareable(rdi = obj) -> rax = owned bool
DEF_FUNC xx_is_shareable
    ; shareable: None, int, str, bytes (refined in Phase 3)
    IS_NONE rdi
    je .yes
    V_IS_INT rdi, rax
    jae .yes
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

;; ============================================================================
;; _xxsubinterpreters.list_all() -> list of InterpreterID
;; Fails: 0
;; ============================================================================
XXL_SNAP equ 8
XXL_N    equ 16
XXL_OBJ  equ 24
XXL_FRAME equ 24                ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xx_list_all, XXL_FRAME
    push rbx
    push r12
    push r13
    test rsi, rsi
    jnz .nargs

    mov qword [rbp - XXL_SNAP], 0
    mov qword [rbp - XXL_N], 0

    ; Snapshot (id, flags) pairs under xx_list_lock so allocations run unlocked.
    RT_LOCK_GATED xx_list_lock
    mov r12, [rel xx_list_n]
    mov [rbp - XXL_N], r12
    test r12, r12
    jz .snap_done
    mov rdi, r12
    shl rdi, 4                  ; 16 bytes per entry (id, flags)
    call ap_malloc
    test rax, rax
    jz .snap_oom
    mov [rbp - XXL_SNAP], rax
    mov rcx, [rel xx_list]
    xor edx, edx
.snap_loop:
    cmp rdx, r12
    jae .snap_done
    mov r8, [rcx + rdx*8]
    mov r9, [r8 + InterpState.id]
    mov r10, [r8 + InterpState.flags]
    mov r11, rdx
    shl r11, 4
    mov [rax + r11], r9
    mov [rax + r11 + 8], r10
    inc rdx
    jmp .snap_loop
.snap_done:
    RT_UNLOCK_GATED xx_list_lock

    lea rdi, [r12 + 1]
    call list_new
    test rax, rax
    jz .fail_free
    mov rbx, rax

    ; Main interpreter (id 0) is always listed first.
    xor edi, edi
    xor esi, esi
    call xx_id_make
    test rax, rax
    jz .fail_list
    mov [rbp - XXL_OBJ], rax
    mov rdi, rbx
    mov rsi, rax
    call list_append            ; err: fresh list
    mov rdi, [rbp - XXL_OBJ]
    call obj_decref

    xor r13d, r13d
.loop:
    cmp r13, [rbp - XXL_N]
    jae .done
    mov rax, [rbp - XXL_SNAP]
    mov rcx, r13
    shl rcx, 4
    mov rdi, [rax + rcx]
    mov esi, [rax + rcx + 8]
    call xx_id_make
    test rax, rax
    jz .fail_list
    mov [rbp - XXL_OBJ], rax
    mov rdi, rbx
    mov rsi, rax
    call list_append            ; err: fresh list
    mov rdi, [rbp - XXL_OBJ]
    call obj_decref
    inc r13
    jmp .loop
.done:
    mov rdi, [rbp - XXL_SNAP]
    test rdi, rdi
    jz .ret_ok
    call ap_free
.ret_ok:
    mov rax, rbx
    pop r13
    pop r12
    pop rbx
    leave
    ret
.snap_oom:
    RT_UNLOCK_GATED xx_list_lock
    jmp .fail
.fail_list:
    mov rdi, rbx
    call obj_decref
.fail_free:
    mov rdi, [rbp - XXL_SNAP]
    test rdi, rdi
    jz .fail
    call ap_free
    jmp .fail
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xx_e_nargs]
    call set_exception
.fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_list_all

;; _xxsubinterpreters.get_main() -> InterpreterID of main interpreter
DEF_FUNC_LOCAL xx_get_main
    test rsi, rsi
    jnz .nargs
    xor edi, edi
    xor esi, esi
    leave
    jmp xx_id_make
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xx_e_nargs]
    call set_exception
    xor eax, eax
    leave
    ret
END_FUNC xx_get_main

;; _xxsubinterpreters.get_current() -> InterpreterID of the current interpreter
DEF_FUNC_LOCAL xx_get_current
    test rsi, rsi
    jnz .nargs
    mov rax, [gs:ThreadState.interp]
    mov rdi, [rax + InterpState.id]
    mov esi, [rax + InterpState.flags]
    leave
    jmp xx_id_make
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xx_e_nargs]
    call set_exception
    xor eax, eax
    leave
    ret
END_FUNC xx_get_current

;; ============================================================================
;; _xxsubinterpreters.is_running(id) -> bool
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL xx_is_running, 8 ; + 1 push = 16, 16-aligned
    push rbx
    cmp rsi, 1
    jne .nargs
    mov rdi, [rdi]
    call obj_as_index           ; err: checked by js .oai_err
    test rax, rax
    js .oai_err
    mov rbx, rax
    test rbx, rbx
    jz .yes
    RT_LOCK_GATED xx_list_lock
    mov rdi, rbx
    call xx_find_locked
    test rax, rax
    jz .notfound_unlock
    mov ebx, [rax + InterpState.running]
    RT_UNLOCK_GATED xx_list_lock
    test ebx, ebx
    jnz .yes
    RET_FALSE
    pop rbx
    leave
    ret
.yes:
    RET_TRUE
    pop rbx
    leave
    ret
.notfound_unlock:
    RT_UNLOCK_GATED xx_list_lock
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    jmp .fail
.oai_err:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    jmp .fail
.nargs:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel xx_e_nargs]
    call set_exception
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC xx_is_running

;; _xxsubinterpreters.is_isolated(id) -> bool
DEF_FUNC_LOCAL xx_is_isolated
    mov rdi, [rdi]
    call obj_as_index ; err: checked by js below
    test rax, rax
    js .oai_err
    mov rdi, rax
    call xx_find
    test rax, rax
    jz .notfound
    test qword [rax + InterpState.flags], 1
    jz .no
    RET_TRUE
    leave
    ret
.no:
    RET_FALSE
    leave
    ret
.oai_err:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    test rax, rax
    jns .fail
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
.fail:
    xor eax, eax
    leave
    ret
.notfound:
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    xor eax, eax
    leave
    ret
END_FUNC xx_is_isolated


;; xx_id_make(rdi = id, rsi = isolated flag) -> rax = InterpreterID Value
XXI_ID equ 8
XXI_FLAG equ 16
DEF_FUNC_LOCAL xx_id_make, 24
    push rbx
    mov [rbp - XXI_ID], rdi
    mov [rbp - XXI_FLAG], rsi
    mov edi, 40
    lea rsi, [rel xx_interpid_type]
    call gc_alloc
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rax, [rbp - XXI_ID]
    mov [rbx + 24], rax
    mov rax, [rbp - XXI_FLAG]
    mov [rbx + 32], rax
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC xx_id_make

;; xx_wrap_run_failed(rdi = exception instance) -> rax = RunFailedError instance
XXW_EXC equ 8
XXW_NAMELEN equ 16
XXW_NLEN equ 24
DEF_FUNC_LOCAL xx_wrap_run_failed, 24
    push rbx
    push r12
    push r13
    mov [rbp - XXW_EXC], rdi
    ; type name (last component of tp_name)
    mov rax, [rdi + PyObject.ob_type]
    mov rsi, [rax + PyTypeObject.tp_name]
    mov rdi, rsi
    call ap_strlen
    lea rcx, [rsi + rax]
    mov r12, rcx
.loop:
    cmp r12, rsi
    jbe .have_name
    dec r12
    cmp byte [r12], '.'
    jne .loop
    inc r12
.have_name:
    mov [rbp - XXW_NAMELEN], r12
    ; str(exc)
    mov rdi, [rbp - XXW_EXC]
    call obj_str ; err: Fails only on OOM; ignored
    mov r13, rax
    ; build "Name: msg" C string
    mov rdi, [rbp - XXW_NAMELEN]
    call ap_strlen
    mov [rbp - XXW_NLEN], rax
    mov rdi, [r13 + PyStrObject.ob_size]
    add rdi, [rbp - XXW_NLEN]
    add rdi, 3
    call ap_malloc
    mov rbx, rax
    mov rsi, [rbp - XXW_NAMELEN]
    mov rdx, [rbp - XXW_NLEN]
    mov rdi, rax
    call ap_memcpy
    mov rcx, [rbp - XXW_NLEN]
    lea rdi, [rbx + rcx]
    mov word [rdi], ': '
    lea rsi, [r13 + PyStrObject.data]
    mov rdx, [r13 + PyStrObject.ob_size]
    mov [rbp - XXW_NAMELEN], rdx
    lea rdi, [rbx + rcx]
    add rdi, 2
    call ap_memcpy
    mov rcx, [rbp - XXW_NLEN]
    lea rax, [rbx + rcx]
    add rax, 2
    add rax, [rbp - XXW_NAMELEN]
    mov byte [rax], 0
    mov rdi, [rel xx_run_failed_type]
    mov rsi, rbx
    call exc_from_cstr
    mov r12, rax
    mov rdi, rbx
    call ap_free
    mov rdi, r13
    call obj_decref
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_wrap_run_failed

;; xx_apply_shared(rdi = shared dict, rsi = globals dict) -> nothing
XXA_SRC equ 8
XXA_DST equ 16
DEF_FUNC_LOCAL xx_apply_shared, 24
    push rbx
    push r12
    push r13
    mov [rbp - XXA_SRC], rdi
    mov [rbp - XXA_DST], rsi
    mov rbx, rdi
    mov r12, [rbx + PyDictObject.entries]
    mov r13, [rbx + PyDictObject.dk_nentries]
    xor ecx, ecx
.loop:
    cmp rcx, r13
    jae .done
    lea rax, [r12 + rcx*8]
    lea rax, [rax + rcx*8]
    lea rax, [rax + rcx*8]
    cmp qword [rax + DictEntry.key], 0
    je .next
    cmp qword [rax + DictEntry.hash], -1
    je .next
    mov rdi, [rbp - XXA_DST]
    mov rsi, [rax + DictEntry.key]
    mov rdx, [rax + DictEntry.value]
    call dict_set ; err: a dict we own; ignored
.next:
    inc rcx
    jmp .loop
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_apply_shared

;; interpid_dealloc(rdi = InterpreterID) -> nothing
DEF_FUNC_LOCAL interpid_dealloc, 8
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC interpid_dealloc

;; interpid_digits(rdi = InterpreterID) -> rax = digit C string
DEF_FUNC_LOCAL interpid_digits, 8
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + 24]
    call val_from_i64
    mov rdi, rax
    mov esi, 10
    xor edx, edx
    call int_base_str
    pop rbx
    leave
    ret
END_FUNC interpid_digits

;; interpid_str(rdi = InterpreterID) -> rax = decimal string
DEF_FUNC_LOCAL interpid_str, 8
    push rbx
    mov rbx, rdi
    call interpid_digits
    mov rdi, rax
    call str_from_cstr_heap
    pop rbx
    leave
    ret
END_FUNC interpid_str

;; interpid_repr(rdi = InterpreterID) -> rax = "InterpreterID(<id>)"
XXR_SELF equ 8
XXR_PREFIX equ 16
DEF_FUNC_LOCAL interpid_repr, 16
    push rbx
    push r12
    mov [rbp - XXR_SELF], rdi
    call interpid_digits
    mov r12, rax
    CSTRING rdi, "InterpreterID("
    call str_from_cstr_heap
    mov [rbp - XXR_PREFIX], rax
    mov rdi, r12
    call str_from_cstr_heap
    mov rdi, [rbp - XXR_PREFIX]
    mov rsi, rax
    call str_concat ; err: Fails only on OOM; ignored
    mov r12, rax
    mov rdi, [rbp - XXR_PREFIX]
    call obj_decref
    CSTRING rdi, ")"
    call str_from_cstr_heap
    mov rdi, r12
    mov rsi, rax
    call str_concat ; err: Fails only on OOM; ignored
    mov [rbp - XXR_PREFIX], rax
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - XXR_PREFIX]
    pop r12
    pop rbx
    leave
    ret
END_FUNC interpid_repr

;; interpid_hash(rdi = InterpreterID) -> rax = hash
DEF_FUNC_LOCAL interpid_hash
    mov rdi, [rdi + 24]
    call val_from_i64
    mov rdi, rax
    call obj_hash ; err: Fails only on OOM; ignored
    leave
    ret
END_FUNC interpid_hash

;; interpid_int(rdi = InterpreterID) -> rax = int Value of id
DEF_FUNC_BARE_LOCAL interpid_int
    mov rdi, [rdi + 24]
    jmp val_from_i64
END_FUNC interpid_int

;; interpid_dunder_int(rdi = args, rsi = nargs, rdx = builtin) -> rax = int
DEF_FUNC_BARE_LOCAL interpid_dunder_int ; lint: not-a-method
    test rsi, rsi
    jz .bound
    mov rdi, [rdi]
    jmp .have
.bound:
    mov rdi, [rdx + PyBuiltinObject.func_self]
.have:
    jmp interpid_int
END_FUNC interpid_dunder_int

;; interpid_richcompare(rdi = self, rsi = other, rdx = op) -> rax
XXC_SELF equ 8
XXC_OTHER equ 16
XXC_OP   equ 24
DEF_FUNC_LOCAL interpid_richcompare, 24
    push rbx
    push r12
    push r13
    mov [rbp - XXC_SELF], rdi
    mov [rbp - XXC_OTHER], rsi
    mov [rbp - XXC_OP], edx
    mov rbx, [rdi + 24]
    mov rdi, rsi
    V_TEST_PTR rdi, rax
    ja .int
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, xx_interpid_type
    je .cid
    IS_TYPE rax, float_type
    je .float
.int:
    V_IS_FLOAT rsi, rax
    jb .float
    mov rdi, rsi
    call obj_as_index ; err: not an int -> NotImplemented
    test rax, rax
    js .notimpl
    cmp rax, rbx
    jmp .cmp_done
.cid:
    mov rax, [rdi + 24]
    cmp rax, rbx
    jmp .cmp_done
.float:
    mov [rbp - XXC_OP], edx
    mov rdi, rsi
    call math_to_double ; err: checked by test eax below
    test eax, eax
    jz .notimpl
    movsd xmm1, xmm0            ; other as double
    cvtsi2sd xmm0, rbx          ; id as double
    ucomisd xmm0, xmm1          ; id vs other
    jp .notimpl
    setb r12b
    seta r13b
    movzx r12d, r12b
    movzx r13d, r13b
    sub r12d, r13d
    ; r12d: 1 if id < other, -1 if id > other, 0 if equal
    mov edx, [rbp - XXC_OP]
    cmp edx, PY_EQ
    je .f_eq
    cmp edx, PY_NE
    je .f_ne
    cmp edx, PY_LT
    je .f_lt
    cmp edx, PY_LE
    je .f_le
    cmp edx, PY_GT
    je .f_gt
    cmp edx, PY_GE
    je .f_ge
    jmp .notimpl
.f_eq:
    test r12d, r12d
    jz .yes
    jmp .no
.f_ne:
    test r12d, r12d
    jnz .yes
    jmp .no
.f_lt:
    cmp r12d, 1
    je .yes
    jmp .no
.f_le:
    cmp r12d, 1
    je .yes
    test r12d, r12d
    jz .yes
    jmp .no
.f_gt:
    cmp r12d, -1
    je .yes
    jmp .no
.f_ge:
    cmp r12d, -1
    je .yes
    test r12d, r12d
    jz .yes
    jmp .no
.cmp_done:
    cmp rax, rbx
    setl r12b
    setg r13b
    movzx r12d, r12b
    movzx r13d, r13b
    sub r12d, r13d
    cmp edx, PY_EQ
    je .eq
    cmp edx, PY_NE
    je .ne
    cmp edx, PY_LT
    je .lt
    cmp edx, PY_LE
    je .le
    cmp edx, PY_GT
    je .gt
    cmp edx, PY_GE
    je .ge
    jmp .notimpl
.eq:
    test r12d, r12d
    jz .yes
    jmp .no
.ne:
    test r12d, r12d
    jnz .yes
    jmp .no
.lt:
    cmp r12d, -1
    je .yes
    jmp .no
.le:
    cmp r12d, -1
    je .yes
    test r12d, r12d
    jz .yes
    jmp .no
.gt:
    cmp r12d, 1
    je .yes
    jmp .no
.ge:
    cmp r12d, 1
    je .yes
    test r12d, r12d
    jz .yes
    jmp .no
.yes:
    lea rax, [rel bool_true]
    INCREF rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.no:
    lea rax, [rel bool_false]
    INCREF rax
    pop r13
    pop r12
    pop rbx
    leave
    ret
.notimpl:
    mov qword [gs:ThreadState.current_exception], 0
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC interpid_richcompare

;; interpid_new(rdi = type, rsi = args, rdx = nargs) -> rax = InterpreterID
XXN_OUT equ 16
XXN_FORCE equ 8
DEF_FUNC_LOCAL interpid_new, 32
    push rbx
    push r12
    mov qword [rbp - XXN_FORCE], 0
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel xxid_spec]
    lea rcx, [rbp - XXN_OUT]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - XXN_OUT]
    call obj_as_index ; err: checked by js below
    test rax, rax
    js .oai_err
    mov r12, rax
    mov rdi, [rbp - XXN_FORCE]
    test rdi, rdi
    jz .check_exist
    call obj_is_true ; err: checked by test below
    test eax, eax
    jnz .have_id
.check_exist:
    mov rdi, r12
    call xx_find
    test rax, rax
    jz .notfound
.have_id:
    mov rdi, r12
    xor esi, esi
    call xx_id_make
    pop r12
    pop rbx
    leave
    ret
.oai_err:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    test rax, rax
    jns .fail
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.notfound:
    lea rdi, [rel exc_RuntimeError_type]
    lea rsi, [rel xx_e_id]
    call set_exception
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC interpid_new

section .data
align 8
xx_number_methods:
    times 16 dq 0
    dq interpid_int                 ; nb_int
    dq 0                           ; nb_float
    times 2 dq 0
    dq interpid_int                ; nb_index
    times 12 dq 0

align 8
global xx_interpid_type
xx_interpid_type:
    dq 0x00000000FFFFFFFF
    dq 0
    dq type_type
    dq xx_tp_interpid
    dq 40
    dq interpid_dealloc
    dq interpid_repr
    dq interpid_str
    dq interpid_hash
    dq 0
    dq 0
    dq instance_setattr
    dq interpid_richcompare
    dq 0
    dq 0
    dq 0
    dq interpid_new
    dq xx_number_methods
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0

section .text
;; xx_exc_make(rdi = name_cstr, rsi = base_type) -> rax = exception type
XXE_NAME equ 8
XXE_BASE equ 16
XXE_VAL equ 24
DEF_FUNC_LOCAL xx_exc_make, 32
    push rbx
    push r12
    mov [rbp - XXE_NAME], rdi
    mov [rbp - XXE_BASE], rsi
    mov edi, 1
    call tuple_new
    mov rbx, rax
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rbp - XXE_BASE]
    call obj_incref
    mov [rax], rdi
    call dict_new
    mov r12, rax
    lea rdi, [rel xx_n_dunder_module]
    lea rsi, [rel xx_n_module]
    mov rdx, r12
    call core_publish_str
    mov rdi, [rbp - XXE_NAME]
    call str_from_cstr_heap
    mov [rbp - XXE_VAL], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, r12
    call type_from_parts
    mov rdi, [rbp - XXE_VAL]
    call obj_decref
    mov rdi, rbx
    call obj_decref
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_exc_make

section .rodata
xx_tp_interpid: db "_xxsubinterpreters.InterpreterID", 0
CLINIC_SPEC xxc_spec, "create", 0, 0, 0, 0, "isolated"
CLINIC_SPEC xxr_spec, "run_string", 0, 2, 3, 2, "id", "script", "shared"
CLINIC_SPEC xxid_spec, "InterpreterID", 0, 1, 1, 1, "id", "force"
align 8

section .rodata
xx_n_create:      db "create", 0
xx_n_destroy:     db "destroy", 0
xx_n_run_string:  db "run_string", 0
xx_n_is_shareable: db "is_shareable", 0
xx_n_list_all:    db "list_all", 0
xx_n_get_main:    db "get_main", 0
xx_n_get_current: db "get_current", 0
xx_n_is_running:  db "is_running", 0
xx_n_is_isolated: db "is_isolated", 0
xx_n_RunFailedError: db "RunFailedError", 0
xx_n_InterpreterID: db "InterpreterID", 0
xx_n_dunder_int:  db "__int__", 0
xx_n_dunder_module: db "__module__", 0
xx_n_module:      db "_xxsubinterpreters", 0

section .text
;; ============================================================================
;; xxsubinterpreters_module_create() -> rax = owned module
;; ============================================================================
XXM_NAME equ 8
XXM_8 equ 8
XXM_16 equ 16
DEF_FUNC xxsubinterpreters_module_create, 32
    push rbx
    push r12
    call dict_new
    mov r12, rax
    ; RunFailedError exception type
    lea rdi, [rel xx_n_RunFailedError]
    lea rsi, [rel exc_RuntimeError_type]
    call xx_exc_make
    mov [rel xx_run_failed_type], rax
    lea rdi, [rel xx_n_RunFailedError]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    mov rdx, [rel xx_run_failed_type]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    ; InterpreterID type into the module dict
    lea rdi, [rel xx_interpid_type]
    xor edi, edi
    call dict_new
    mov rbx, rax
    lea rdi, [rel xx_interpid_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    lea rdi, [rel interpid_dunder_int]
    lea rsi, [rel xx_n_dunder_int]
    call builtin_func_new
    mov [rbp - XXM_8], rax
    lea rdi, [rel xx_n_dunder_int]
    call str_intern_cstr
    mov [rbp - XXM_16], rax
    mov rdi, rbx
    mov rsi, [rbp - XXM_16]
    mov rdx, [rbp - XXM_8]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_16]
    call obj_decref
    lea rdi, [rel xx_interpid_type]
    call type_stamp_methods
    lea rdi, [rel xx_n_InterpreterID]
    call str_intern_cstr
    mov [rbp - XXM_8], rax
    mov rdi, r12
    mov rsi, [rbp - XXM_8]
    lea rdx, [rel xx_interpid_type]
    call dict_set_str ; err: a fresh dict, cannot fail
    mov rdi, [rbp - XXM_8]
    call obj_decref
    MODULE_ADD_FUNC_KW xx_create, xx_n_create
    MODULE_ADD_FUNC xx_destroy, xx_n_destroy
    MODULE_ADD_FUNC_KW xx_run_string, xx_n_run_string
    MODULE_ADD_FUNC xx_is_shareable_w, xx_n_is_shareable
    MODULE_ADD_FUNC xx_list_all, xx_n_list_all
    MODULE_ADD_FUNC xx_get_main, xx_n_get_main
    MODULE_ADD_FUNC xx_get_current, xx_n_get_current
    MODULE_ADD_FUNC xx_is_running, xx_n_is_running
    MODULE_ADD_FUNC xx_is_isolated, xx_n_is_isolated
    CSTRING rdi, "_xxsubinterpreters"
    call str_from_cstr_heap
    mov [rbp - XXM_NAME], rax
    mov rdi, rax
    mov rsi, r12
    extern module_new
    call module_new
    mov rbx, rax
    mov rdi, [rbp - XXM_NAME]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC xxsubinterpreters_module_create
