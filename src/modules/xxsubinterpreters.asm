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

extern ap_malloc
extern aligned_alloc
extern interp_new
extern interp_list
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
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern pthread_cond_wait
extern pthread_cond_signal
extern gc_enabled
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

section .bss
alignb 64
alignb 8
xx_list: resq 1
xx_list_n: resq 1
xx_list_cap: resq 1
xx_run_failed_type: resq 1

section .rodata
xx_e_nargs:    db "_xxsubinterpreters: wrong number of arguments", 0
xx_e_id:       db "no such interpreter", 0

section .text

;; xx_find(rdi = id) -> rax = InterpState* or 0
DEF_FUNC_LOCAL xx_find
    push rbx
    xor eax, eax
    test rdi, rdi
    jnz .scan
    ; main (id 0) is interp_list[0]
    mov rax, [rel interp_list]
    test rax, rax
    jz .done
    mov rax, [rax]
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
END_FUNC xx_find

;; xx_remove(rdi = InterpState*) -> nothing: drop it from xx_list
DEF_FUNC_LOCAL xx_remove, 8     ; + 1 push = 16, 16-aligned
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
    lea rsi, [rbx + rcx*8]
    add rsi, 8
    lea rdi, [rbx + rcx*8]
    call ap_memmove
    dec qword [rel xx_list_n]
.done:
    pop rbx
    leave
    ret
END_FUNC xx_remove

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
    mov qword [rbp - XT_TS], 0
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
    ; glibc's condvar resets gs to the thread descriptor; reinstall ours
    mov rdi, [rbp - XT_TS]
    call tstate_install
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
    ; apply shared dict entries into the globals
    mov rdi, [rbx + InterpState.job_shared]
    test rdi, rdi
    jz .no_shared
    mov rsi, r14
    call xx_apply_shared
    mov qword [rbx + InterpState.job_shared], 0
.no_shared:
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
    cmp qword [rbp - XT_TS], 0
    je .exit_bare
    ; Unlink this thread's gen0 list: objects it created were decref'd by
    ; frame_free, but any node still linked here would be visited by the
    ; main thread's collector after its ThreadState is gone.  (gs is the
    ; glibc descriptor by now -- pthread_* calls reset it -- so use the
    ; saved ThreadState pointer.)
    mov rbx, [rbp - XT_TS]
    lea rbx, [rbx + ThreadState.ts_gen0]
    mov rdx, [rbx + PyGC_Head.gc_next]
    and rdx, ~7
.drain:
    cmp rdx, rbx
    je .drained
    mov rcx, [rdx + PyGC_Head.gc_next]
    and rcx, ~7
    mov qword [rdx + PyGC_Head.gc_next], 0
    mov rdx, rcx
    jmp .drain
.drained:
    lea rcx, [rbx + 7]
    mov [rbx + PyGC_Head.gc_next], rcx
    mov [rbx + PyGC_Head.gc_prev], rbx
.exit_bare:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC xx_thread_main

;; _xxsubinterpreters.create(*, isolated=True) -> InterpreterID
XXC_FRAME equ 32
XXC_OUT equ 8
DEF_FUNC_LOCAL xx_create, XXC_FRAME
    push rbx
    push r12
    lea rdx, [rel xxc_spec]
    lea rcx, [rbp - XXC_OUT]
    call clinic_bind
    ERR_M1 .fail
    ; isolated kwarg: default True
    mov rdi, [rbp - XXC_OUT]
    test rdi, rdi
    jz .isolated_default
    call obj_is_true ; err: checked below
    test eax, eax
    jz .not_isolated
.isolated_default:
    mov qword [rbp - XXC_OUT], 1
    jmp .have_isolated
.not_isolated:
    mov qword [rbp - XXC_OUT], 0
.have_isolated:
    call interp_new
    test rax, rax
    jz .fail
    mov rbx, rax
    mov rax, [rbp - XXC_OUT]
    mov [rbx + InterpState.flags], rax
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
    mov esi, [rbx + InterpState.flags]
    call xx_id_make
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

;; _xxsubinterpreters.run_string(id, script, *, shared=None) -> None or raises
XXR_FRAME equ 32
XXR_ARGS equ 24
XXR_JOB equ 16
XXR_SHARED equ 8
DEF_FUNC_LOCAL xx_run_string, XXR_FRAME
    push rbx
    push r12
    lea rdx, [rel xxr_spec]
    lea rcx, [rbp - XXR_ARGS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - XXR_ARGS]
    call obj_as_index ; err: checked by js below
    test rax, rax
    js .fail
    mov rdi, rax
    call xx_find
    test rax, rax
    jz .bad_id
    mov rbx, rax
    ; job = script, keep a reference
    mov rdi, [rbp - XXR_ARGS + 8]
    call obj_incref
    mov [rbp - XXR_JOB], rdi
    ; shared dict, keep a reference
    mov rdi, [rbp - XXR_ARGS + 16]
    test rdi, rdi
    jz .no_shared
    call obj_incref
.no_shared:
    mov [rbp - XXR_SHARED], rdi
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
    mov rdi, rax
    call xx_wrap_run_failed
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
    ; remove from xx_list so list_all() and xx_find() stop seeing it
    mov rdi, rbx
    call xx_remove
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
    ; main interpreter (id 0) is always listed first
    xor edi, edi
    xor esi, esi
    call xx_id_make
    mov [rbp - XXL_I], rax
    mov rdi, rbx
    mov rsi, rax
    call list_append ; err: Fails only on OOM; ignored
    mov rdi, [rbp - XXL_I]
    call obj_decref
    xor ecx, ecx
.loop:
    cmp rcx, [rel xx_list_n]
    jae .done
    mov [rbp - XXL_I], rcx
    mov rax, [rel xx_list]
    mov rax, [rax + rcx*8]
    mov rdi, [rax + InterpState.id]
    mov esi, [rax + InterpState.flags]
    call xx_id_make
    mov rdi, rbx
    mov rsi, rax
    call list_append ; err: Fails only on OOM; ignored
    mov rcx, [rbp - XXL_I]
    inc rcx
    jmp .loop
.done:
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC xx_list_all

;; _xxsubinterpreters.get_main() -> InterpreterID of main interpreter
DEF_FUNC_LOCAL xx_get_main
    xor edi, edi
    xor esi, esi
    leave
    jmp xx_id_make
END_FUNC xx_get_main

;; _xxsubinterpreters.get_current() -> InterpreterID of the current interpreter
DEF_FUNC_LOCAL xx_get_current
    mov rax, [gs:ThreadState.interp]
    mov rdi, [rax + InterpState.id]
    mov esi, [rax + InterpState.flags]
    leave
    jmp xx_id_make
END_FUNC xx_get_current

;; _xxsubinterpreters.is_running(id) -> bool
DEF_FUNC_LOCAL xx_is_running
    mov rdi, [rdi]
    call obj_as_index ; err: checked by js below
    test rax, rax
    js .oai_err
    mov rdi, rax
    call xx_find
    test rax, rax
    jz .notfound
    ; main is always running; a subinterpreter only while a job pends
    cmp qword [rax + InterpState.id], 0
    je .yes
    cmp qword [rax + InterpState.job], 0
    jne .yes
    RET_FALSE
    leave
    ret
.yes:
    RET_TRUE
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
