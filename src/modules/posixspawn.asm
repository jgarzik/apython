;; ============================================================================
;; posixspawn.asm -- posix.posix_spawn / posix.posix_spawnp and constants.
;;
;; Wraps libc posix_spawn(3) and posix_spawnp(3) with full support for
;; file_actions (OPEN/CLOSE/DUP2), setpgroup, resetids, setsid, setsigmask,
;; setsigdef, and scheduler=(policy, sched_param).
;; ============================================================================

%include "src/include/object.inc"
%include "src/include/macros.inc"
%include "attach.inc"
%include "src/include/threadstate.inc"
%include "src/include/value.inc"
%include "audit.inc"

extern audit_emit_typed
extern audit_posix_path_val

extern dict_set_str
extern str_from_cstr_heap
extern builtin_func_new
extern obj_decref
extern obj_as_index
extern obj_is_true
extern set_oserror
extern set_exception
extern exc_TypeError_type
extern str_data_cmp
extern posix_path_arg
extern get_iterator
extern call_iternext
extern tuple_type
extern xv_args_env
extern xv_free
extern sig_iterable_to_sigset
extern sched_param_type
extern posix_spawn
extern posix_spawnp
extern posix_spawn_file_actions_init
extern posix_spawn_file_actions_addopen
extern posix_spawn_file_actions_addclose
extern posix_spawn_file_actions_adddup2
extern posix_spawn_file_actions_destroy
extern posix_spawnattr_init
extern posix_spawnattr_setflags
extern posix_spawnattr_setpgroup
extern posix_spawnattr_setsigmask
extern posix_spawnattr_setsigdefault
extern posix_spawnattr_setschedparam
extern posix_spawnattr_setschedpolicy
extern posix_spawnattr_destroy

; Python os.POSIX_SPAWN_* action selectors
PY_SPAWN_OPEN         equ 0
PY_SPAWN_CLOSE        equ 1
PY_SPAWN_DUP2         equ 2

; Linux glibc POSIX_SPAWN_* attr flags
C_SPAWN_RESETIDS      equ 1
C_SPAWN_SETPGROUP     equ 2
C_SPAWN_SETSIGDEF     equ 4
C_SPAWN_SETSIGMASK    equ 8
C_SPAWN_SETSCHEDPARAM equ 16
C_SPAWN_SETSCHEDULER  equ 32
C_SPAWN_SETSID        equ 128

section .text

;; ============================================================================
;; psp_parse_file_actions(rdi = iterable Value, rsi = posix_spawn_file_actions_t*)
;;   -> 0 / -1
;; Fails: -1
;; ============================================================================
PFA_FA    equ 8
PFA_ITER  equ 16
PFA_ITEM  equ 24
PFA_FD1   equ 32
PFA_FD2   equ 40
PFA_FLAG  equ 48
PFA_MODE  equ 56
PFA_POWN  equ 64
PFA_PSTR  equ 72
PFA_FRAME equ 80            ; + 2 pushes = 96
DEF_FUNC_LOCAL psp_parse_file_actions, PFA_FRAME
    push rbx
    push r12
    mov [rbp - PFA_FA], rsi

    call get_iterator
    ERR_NULL .pfa_fail
    mov [rbp - PFA_ITER], rax
    mov r12, rax

.pfa_loop:
    mov rdi, r12
    call call_iternext          ; err: checked at .pfa_end
    test rax, rax
    jz .pfa_end
    mov [rbp - PFA_ITEM], rax
    V_TEST_PTR rax, rcx
    ja .pfa_bad_type
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, tuple_type
    jne .pfa_bad_type
    mov rbx, [rax + PyTupleObject.ob_size]
    test rbx, rbx
    jz .pfa_bad_type

    ; Action code = tuple[0]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdi, [rdx]
    call obj_as_index
    ERR_M1 .pfa_item_fail

    cmp rax, PY_SPAWN_OPEN
    je .pfa_open
    cmp rax, PY_SPAWN_CLOSE
    je .pfa_close
    cmp rax, PY_SPAWN_DUP2
    je .pfa_dup2
    jmp .pfa_bad_type

.pfa_open:
    cmp rbx, 5
    jne .pfa_bad_type
    mov rax, [rbp - PFA_ITEM]
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rdi, [rbx + 8]          ; fd
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov [rbp - PFA_FD1], rax
    mov rdi, [rbx + 24]         ; oflag
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov [rbp - PFA_FLAG], rax
    mov rdi, [rbx + 32]         ; mode
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov [rbp - PFA_MODE], rax
    mov qword [rbp - PFA_POWN], 0
    mov rdi, [rbx + 16]         ; path
    xor esi, esi
    mov edx, -1
    call posix_path_arg
    ERR_NULL .pfa_item_fail
    mov [rbp - PFA_PSTR], rax
    mov [rbp - PFA_POWN], rdx
    mov rdi, [rbp - PFA_FA]
    mov esi, [rbp - PFA_FD1]
    mov rdx, [rbp - PFA_PSTR]
    mov ecx, [rbp - PFA_FLAG]
    mov r8d, [rbp - PFA_MODE]
    call posix_spawn_file_actions_addopen
    mov ebx, eax
    mov rdi, [rbp - PFA_POWN]
    test rdi, rdi
    jz .pfa_open_no_own
    call obj_decref
.pfa_open_no_own:
    test ebx, ebx
    jnz .pfa_oserr
    jmp .pfa_next

.pfa_close:
    cmp rbx, 2
    jne .pfa_bad_type
    mov rax, [rbp - PFA_ITEM]
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rdi, [rbx + 8]
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov rdi, [rbp - PFA_FA]
    mov esi, eax
    call posix_spawn_file_actions_addclose
    test eax, eax
    jnz .pfa_oserr_eax
    jmp .pfa_next

.pfa_dup2:
    cmp rbx, 3
    jne .pfa_bad_type
    mov rax, [rbp - PFA_ITEM]
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rdi, [rbx + 8]
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov [rbp - PFA_FD1], rax
    mov rdi, [rbx + 16]
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov rdi, [rbp - PFA_FA]
    mov esi, [rbp - PFA_FD1]
    mov edx, eax
    call posix_spawn_file_actions_adddup2
    test eax, eax
    jnz .pfa_oserr_eax

.pfa_next:
    mov rdi, [rbp - PFA_ITEM]
    DECREF_V rdi, rcx
    jmp .pfa_loop

.pfa_end:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pfa_fail_iter
    mov rdi, r12
    call obj_decref
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.pfa_oserr_eax:
    mov ebx, eax
.pfa_oserr:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    jmp .pfa_item_fail
.pfa_bad_type:
    SET_EXC exc_TypeError_type, "Each file_actions element must be a valid action tuple"
.pfa_item_fail:
    mov rdi, [rbp - PFA_ITEM]
    DECREF_V rdi, rcx
.pfa_fail_iter:
    mov rdi, r12
    call obj_decref
.pfa_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC psp_parse_file_actions

;; ============================================================================
;; posix_spawn_common(rdi = args, rsi = nargs, edx = is_spawnp) -> pid or 0
;; Fails: 0
;; ============================================================================
PSC_IS_P    equ 8
PSC_ARGS    equ 16
PSC_NPOS    equ 24
PSC_KW      equ 32
PSC_PATH    equ 40
PSC_POWN    equ 48
PSC_ARGV    equ 56
PSC_ENVP    equ 64
PSC_FLAGS   equ 72          ; short flags accumulated for spawnattr
PSC_HAS_FA  equ 80
PSC_HAS_AT  equ 88
PSC_PID     equ 96
PSC_SPARM   equ 104         ; struct sched_param (4 bytes)
PSC_KW_FA   equ 112
PSC_KW_PG   equ 120
PSC_KW_RST  equ 128
PSC_KW_SID  equ 136
PSC_KW_SMK  equ 144
PSC_KW_SDF  equ 152
PSC_KW_SCH  equ 160
PSC_FA      equ 240         ; posix_spawn_file_actions_t (80 bytes)
PSC_ATTR    equ 576         ; posix_spawnattr_t (336 bytes)
PSC_SIGSET  equ 704         ; sigset_t (128 bytes)
PSC_FRAME   equ 720         ; + 2 pushes = 736, 16-aligned
DEF_FUNC_LOCAL posix_spawn_common, PSC_FRAME
    push rbx
    push r12

    mov [rbp - PSC_IS_P], rdx
    mov [rbp - PSC_ARGS], rdi
    mov qword [rbp - PSC_POWN], 0
    mov qword [rbp - PSC_ARGV], 0
    mov qword [rbp - PSC_ENVP], 0
    mov qword [rbp - PSC_FLAGS], 0
    mov qword [rbp - PSC_HAS_FA], 0
    mov qword [rbp - PSC_HAS_AT], 0
    mov qword [rbp - PSC_KW_FA], 0
    mov qword [rbp - PSC_KW_PG], 0
    mov qword [rbp - PSC_KW_RST], 0
    mov qword [rbp - PSC_KW_SID], 0
    mov qword [rbp - PSC_KW_SMK], 0
    mov qword [rbp - PSC_KW_SDF], 0
    mov qword [rbp - PSC_KW_SCH], 0

    ; Extract pending keyword names
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - PSC_KW], rax
    mov rdx, rsi
    test rax, rax
    jz .psc_check_pos
    sub rdx, [rax + PyTupleObject.ob_size]
.psc_check_pos:
    mov [rbp - PSC_NPOS], rdx
    cmp rdx, 3
    jne .psc_argerr

    ; Parse keyword arguments if present
    mov rax, [rbp - PSC_KW]
    test rax, rax
    jz .psc_kw_done
    mov r12, [rax + PyTupleObject.ob_size]
    xor ebx, ebx
.psc_kw_loop:
    cmp rbx, r12
    jge .psc_kw_done
    mov rax, [rbp - PSC_KW]
    mov rcx, [rax + PyTupleObject.ob_item]
    mov r8, [rcx + rbx*8]
    ; Value at args[npos + rbx]
    mov r9, [rbp - PSC_NPOS]
    add r9, rbx
    mov rax, [rbp - PSC_ARGS]
    mov r9, [rax + r9*8]

    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "file_actions"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .psc_k1
    mov [rbp - PSC_KW_FA], r9
    jmp .psc_kw_next
.psc_k1:
    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "setpgroup"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .psc_k2
    mov [rbp - PSC_KW_PG], r9
    jmp .psc_kw_next
.psc_k2:
    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "resetids"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .psc_k3
    mov [rbp - PSC_KW_RST], r9
    jmp .psc_kw_next
.psc_k3:
    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "setsid"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .psc_k4
    mov [rbp - PSC_KW_SID], r9
    jmp .psc_kw_next
.psc_k4:
    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "setsigmask"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .psc_k5
    mov [rbp - PSC_KW_SMK], r9
    jmp .psc_kw_next
.psc_k5:
    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "setsigdef"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .psc_k6
    mov [rbp - PSC_KW_SDF], r9
    jmp .psc_kw_next
.psc_k6:
    push r9
    push r8
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "scheduler"
    call str_data_cmp
    pop r8
    pop r9
    test eax, eax
    jnz .psc_badkw
    mov [rbp - PSC_KW_SCH], r9
.psc_kw_next:
    inc rbx
    jmp .psc_kw_loop

.psc_kw_done:
    ; 1. Convert path (args[0])
    mov rax, [rbp - PSC_ARGS]
    mov rdi, [rax]
    CSTRING rsi, "posix_spawn: path"
    CSTRING rcx, "posix_spawnp: path"
    cmp qword [rbp - PSC_IS_P], 0
    cmovne rsi, rcx
    xor edx, edx
    call posix_path_arg
    ERR_NULL .psc_cleanup_fail
    mov [rbp - PSC_PATH], rax
    mov [rbp - PSC_POWN], rdx

    ; 2. argv and the environment (args[1], args[2])
    mov rax, [rbp - PSC_ARGS]
    mov rdi, [rax + ARG1]
    mov rsi, [rax + ARG2]
    CSTRING rdx, "posix_spawn"
    CSTRING rcx, "posix_spawnp"
    cmp qword [rbp - PSC_IS_P], 0
    cmovne rdx, rcx
    lea rcx, [rbp - PSC_ENVP]
    call xv_args_env
    ERR_NULL .psc_cleanup_fail
    mov [rbp - PSC_ARGV], rax

    ; Emit PEP 578 os.posix_spawn(path, argv, env)
    mov rax, [rbp - PSC_ARGS]
    mov rdi, [rax]
    mov rsi, [rbp - PSC_POWN]
    call audit_posix_path_val
    mov rdx, rax
    mov rax, [rbp - PSC_ARGS]
    mov rcx, [rax + ARG1]
    mov r8, [rax + ARG2]
    CSTRING rdi, "os.posix_spawn"
    mov esi, AUDIT_D3(AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_OBJ)
    call audit_emit_typed
    ERR_M1 .psc_cleanup_fail

    ; 3. file_actions
    mov rdi, [rbp - PSC_KW_FA]
    test rdi, rdi
    jz .psc_no_fa
    LOAD_NONE rax
    cmp rdi, rax
    je .psc_no_fa
    lea rdi, [rbp - PSC_FA]
    call posix_spawn_file_actions_init
    test eax, eax
    jnz .psc_oserr_eax
    mov qword [rbp - PSC_HAS_FA], 1
    mov rdi, [rbp - PSC_KW_FA]
    lea rsi, [rbp - PSC_FA]
    call psp_parse_file_actions
    ERR_M1 .psc_cleanup_fail
.psc_no_fa:

    ; 4. Initialize spawnattr (always safe & cheap to init)
    lea rdi, [rbp - PSC_ATTR]
    call posix_spawnattr_init
    test eax, eax
    jnz .psc_oserr_eax
    mov qword [rbp - PSC_HAS_AT], 1

    ; resetids
    mov rdi, [rbp - PSC_KW_RST]
    test rdi, rdi
    jz .psc_no_rst
    call obj_is_true
    ERR_M1 .psc_cleanup_fail
    test eax, eax
    jz .psc_no_rst
    or qword [rbp - PSC_FLAGS], C_SPAWN_RESETIDS
.psc_no_rst:

    ; setsid
    mov rdi, [rbp - PSC_KW_SID]
    test rdi, rdi
    jz .psc_no_sid
    call obj_is_true
    ERR_M1 .psc_cleanup_fail
    test eax, eax
    jz .psc_no_sid
    or qword [rbp - PSC_FLAGS], C_SPAWN_SETSID
.psc_no_sid:

    ; setpgroup
    mov rdi, [rbp - PSC_KW_PG]
    test rdi, rdi
    jz .psc_no_pg
    LOAD_NONE rax
    cmp rdi, rax
    je .psc_no_pg
    call obj_as_index
    ERR_M1 .psc_cleanup_fail
    lea rdi, [rbp - PSC_ATTR]
    mov esi, eax
    call posix_spawnattr_setpgroup
    test eax, eax
    jnz .psc_oserr_eax
    or qword [rbp - PSC_FLAGS], C_SPAWN_SETPGROUP
.psc_no_pg:

    ; setsigmask
    mov rdi, [rbp - PSC_KW_SMK]
    test rdi, rdi
    jz .psc_no_smk
    lea rsi, [rbp - PSC_SIGSET]
    call sig_iterable_to_sigset
    ERR_M1 .psc_cleanup_fail
    lea rdi, [rbp - PSC_ATTR]
    lea rsi, [rbp - PSC_SIGSET]
    call posix_spawnattr_setsigmask
    test eax, eax
    jnz .psc_oserr_eax
    or qword [rbp - PSC_FLAGS], C_SPAWN_SETSIGMASK
.psc_no_smk:

    ; setsigdef
    mov rdi, [rbp - PSC_KW_SDF]
    test rdi, rdi
    jz .psc_no_sdf
    lea rsi, [rbp - PSC_SIGSET]
    call sig_iterable_to_sigset
    ERR_M1 .psc_cleanup_fail
    lea rdi, [rbp - PSC_ATTR]
    lea rsi, [rbp - PSC_SIGSET]
    call posix_spawnattr_setsigdefault
    test eax, eax
    jnz .psc_oserr_eax
    or qword [rbp - PSC_FLAGS], C_SPAWN_SETSIGDEF
.psc_no_sdf:

    ; scheduler = (policy_or_None, sched_param)
    mov rdi, [rbp - PSC_KW_SCH]
    test rdi, rdi
    jz .psc_no_sch
    LOAD_NONE rax
    cmp rdi, rax
    je .psc_no_sch
    V_TEST_PTR rdi, rcx
    ja .psc_bad_sch
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .psc_bad_sch
    cmp qword [rdi + PyTupleObject.ob_size], 2
    jne .psc_bad_sch
    mov rbx, [rdi + PyTupleObject.ob_item]
    ; param = rbx[1] must be sched_param
    mov rdi, [rbx + 8]
    V_TEST_PTR rdi, rcx
    ja .psc_bad_sch
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel sched_param_type]
    cmp rcx, rdx
    jne .psc_bad_sch
    mov rcx, [rdi + PyTupleObject.ob_item]
    mov rdi, [rcx]
    call obj_as_index
    ERR_M1 .psc_cleanup_fail
    mov [rbp - PSC_SPARM], eax
    lea rdi, [rbp - PSC_ATTR]
    lea rsi, [rbp - PSC_SPARM]
    call posix_spawnattr_setschedparam
    test eax, eax
    jnz .psc_oserr_eax
    or qword [rbp - PSC_FLAGS], C_SPAWN_SETSCHEDPARAM
    ; policy = rbx[0]
    mov rdi, [rbx]
    LOAD_NONE rax
    cmp rdi, rax
    je .psc_no_sch
    call obj_as_index
    ERR_M1 .psc_cleanup_fail
    lea rdi, [rbp - PSC_ATTR]
    mov esi, eax
    call posix_spawnattr_setschedpolicy
    test eax, eax
    jnz .psc_oserr_eax
    or qword [rbp - PSC_FLAGS], C_SPAWN_SETSCHEDULER
.psc_no_sch:

    ; Apply flags to spawnattr
    mov rsi, [rbp - PSC_FLAGS]
    test rsi, rsi
    jz .psc_do_spawn
    lea rdi, [rbp - PSC_ATTR]
    call posix_spawnattr_setflags
    test eax, eax
    jnz .psc_oserr_eax

.psc_do_spawn:
    ALLOW_THREADS_BEGIN
    lea rdi, [rbp - PSC_PID]
    mov rsi, [rbp - PSC_PATH]
    xor edx, edx
    cmp qword [rbp - PSC_HAS_FA], 0
    je .psc_fa_null
    lea rdx, [rbp - PSC_FA]
.psc_fa_null:
    lea rcx, [rbp - PSC_ATTR]
    mov r8, [rbp - PSC_ARGV]
    mov r9, [rbp - PSC_ENVP]
    cmp qword [rbp - PSC_IS_P], 0
    jne .psc_call_p
    call posix_spawn
    jmp .psc_spawned
.psc_call_p:
    call posix_spawnp
.psc_spawned:
    mov ebx, eax
    ALLOW_THREADS_END

    test ebx, ebx
    jnz .psc_spawn_err

    ; Success: cleanup and return pid
    call .psc_cleanup_res
    movsxd rdi, dword [rbp - PSC_PID]
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret

.psc_spawn_err:
    mov edi, ebx
    mov rax, [rbp - PSC_ARGS]
    mov rsi, [rax]
    call set_oserror
    jmp .psc_cleanup_fail

.psc_oserr_eax:
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .psc_cleanup_fail
.psc_bad_sch:
    SET_EXC exc_TypeError_type, "scheduler must be a (policy, sched_param) 2-tuple"
    jmp .psc_cleanup_fail
.psc_badkw:
    SET_EXC exc_TypeError_type, "posix_spawn() got an unexpected keyword argument"
    jmp .psc_cleanup_fail
.psc_argerr:
    SET_EXC exc_TypeError_type, "posix_spawn() takes 3 positional arguments"
.psc_cleanup_fail:
    call .psc_cleanup_res
    RET_NULL
    pop r12
    pop rbx
    leave
    ret

; Internal cleanup helper (preserves current_exception; called with 16-aligned rsp)
.psc_cleanup_res:
    sub rsp, 8
    cmp qword [rbp - PSC_HAS_FA], 0
    je .pcr_no_fa
    lea rdi, [rbp - PSC_FA]
    call posix_spawn_file_actions_destroy
    mov qword [rbp - PSC_HAS_FA], 0
.pcr_no_fa:
    cmp qword [rbp - PSC_HAS_AT], 0
    je .pcr_no_at
    lea rdi, [rbp - PSC_ATTR]
    call posix_spawnattr_destroy
    mov qword [rbp - PSC_HAS_AT], 0
.pcr_no_at:
    mov rdi, [rbp - PSC_ARGV]
    call xv_free
    mov qword [rbp - PSC_ARGV], 0
    mov rdi, [rbp - PSC_ENVP]
    call xv_free
    mov qword [rbp - PSC_ENVP], 0
    mov rdi, [rbp - PSC_POWN]
    test rdi, rdi
    jz .pcr_no_pown
    call obj_decref
    mov qword [rbp - PSC_POWN], 0
.pcr_no_pown:
    add rsp, 8
    ret
END_FUNC posix_spawn_common

;; posix_spawn_fn(rdi = args, rsi = nargs) -> pid Value or 0
DEF_FUNC_BARE_LOCAL posix_spawn_fn
    xor edx, edx
    jmp posix_spawn_common
END_FUNC posix_spawn_fn

;; posix_spawnp_fn(rdi = args, rsi = nargs) -> pid Value or 0
DEF_FUNC_BARE_LOCAL posix_spawnp_fn
    mov edx, 1
    jmp posix_spawn_common
END_FUNC posix_spawnp_fn

;; ============================================================================
;; posixspawn_register(rdi = posix module dict) -> void
;; ============================================================================
PSR_ENT   equ 8
PSR_KEY   equ 16
PSR_FRAME equ 16            ; + 2 pushes = 32
global posixspawn_register
DEF_FUNC posixspawn_register, PSR_FRAME
    push r12
    push rbx
    mov r12, rdi

    MODULE_ADD_FUNC_KW posix_spawn_fn,  psp_n_spawn
    MODULE_ADD_FUNC_KW posix_spawnp_fn, psp_n_spawnp

    lea rbx, [rel psp_consts]
.psr_loop:
    mov rax, [rbx]
    test rax, rax
    jz .psr_done
    mov rdi, [rbx + 8]
    V_PACK_I64 rdi, rcx
    mov [rbp - PSR_ENT], rdi
    mov rdi, [rbx]
    call str_from_cstr_heap
    test rax, rax
    jz .psr_next
    mov [rbp - PSR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PSR_ENT]
    call dict_set_str
    mov rax, [rbp - PSR_ENT]
    DECREF_V rax, rcx
    mov rdi, [rbp - PSR_KEY]
    call obj_decref
.psr_next:
    add rbx, 16
    jmp .psr_loop
.psr_done:
    pop rbx
    pop r12
    leave
    ret
END_FUNC posixspawn_register

section .rodata
psp_n_spawn:       db "posix_spawn", 0
psp_n_spawnp:      db "posix_spawnp", 0
psp_c_OPEN:        db "POSIX_SPAWN_OPEN", 0
psp_c_CLOSE:       db "POSIX_SPAWN_CLOSE", 0
psp_c_DUP2:        db "POSIX_SPAWN_DUP2", 0

align 8
psp_consts:
    dq psp_c_OPEN,  PY_SPAWN_OPEN
    dq psp_c_CLOSE, PY_SPAWN_CLOSE
    dq psp_c_DUP2,  PY_SPAWN_DUP2
    dq 0, 0
