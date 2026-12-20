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
%include "clinic.inc"
%include "posix.inc"
%include "posixpath.inc"

extern audit_emit_typed
extern clinic_bind
extern exc_SystemError_type
extern int_unwrap
extern list_from_iterable
extern obj_as_c_int
extern obj_as_c_long
extern pid_extract_sched_param
extern posix_int_arg
extern ps_replace_exc
extern audit_posix_path_val

extern dict_set_str
extern str_from_cstr_heap
extern builtin_func_new
extern obj_decref
extern obj_is_true
extern set_oserror
extern exc_TypeError_type
extern posix_path_arg
extern tuple_type
extern xv_args_env
extern xv_free
extern sig_iterable_to_sigset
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

PSP_NARGS             equ 10        ; path, argv, env and the keywords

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
;; psp_file_action(rdi = one action, rsi = posix_spawn_file_actions_t*)
;;   -> rax = 0, with it added
;; Fails: -1
;; ============================================================================
PFA_FA    equ 8
PFA_FD    equ 16
PFA_FLAG  equ 24
PFA_OWNED equ 32
PFA_PATH  equ 40
PFA_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL psp_file_action, PFA_FRAME
    push rbx
    mov [rbp - PFA_FA], rsi
    V_TEST_PTR rdi, rax
    ja .not_tuple
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    je .tuple
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jz .not_tuple
.tuple:
    cmp qword [rdi + PyTupleObject.ob_size], 0
    je .not_tuple
    mov rbx, rdi
    mov rdi, [rbx + PyTupleObject.ob_item]
    mov rdi, [rdi]
    call obj_as_c_long          ; err: rdx is negative then
    test rdx, rdx
    js .fail
    cmp rax, PY_SPAWN_OPEN
    je .open
    cmp rax, PY_SPAWN_CLOSE
    je .close
    cmp rax, PY_SPAWN_DUP2
    je .dup2
    FAIL exc_TypeError_type, "Unknown file_actions identifier", .fail

.open:
    cmp qword [rbx + PyTupleObject.ob_size], 5
    jne .bad_open
    mov edi, 1
    call .int_item
    js .fail
    mov [rbp - PFA_FD], rax
    mov rdi, [rbx + PyTupleObject.ob_item]
    mov rdi, [rdi + 2*8]
    xor esi, esi
    mov edx, -1
    call posix_path_arg
    ERR_NULL .fail
    mov [rbp - PFA_PATH], rax
    mov [rbp - PFA_OWNED], rdx
    mov edi, 3
    call .int_item
    js .open_release
    mov [rbp - PFA_FLAG], rax
    ; The mode keeps its low bits, and has to be an int and not just index.
    mov rdi, [rbx + PyTupleObject.ob_item]
    mov rdi, [rdi + 4*8]
    call int_unwrap
    cmp edx, INT_KIND_NONE
    je .bad_mode
    mov eax, edi
    cmp edx, INT_KIND_I64
    je .have_mode
    mov rcx, [rdi + PyIntObject.d]
    mov eax, [rcx]
    mov ecx, eax
    neg ecx
    cmp dword [rdi + PyIntObject.size], 0
    cmovl eax, ecx
.have_mode:
    mov rdi, [rbp - PFA_FA]
    mov esi, [rbp - PFA_FD]
    mov rdx, [rbp - PFA_PATH]
    mov ecx, [rbp - PFA_FLAG]
    mov r8d, eax
    call posix_spawn_file_actions_addopen
    mov ebx, eax
    POSIX_PATH_DONE [rbp - PFA_OWNED]
    mov eax, ebx
    jmp .added
.bad_mode:
    SET_EXC exc_TypeError_type, "A open file_action tuple must have 5 elements"
.open_release:
    POSIX_PATH_DONE [rbp - PFA_OWNED]
    jmp .fail

.close:
    cmp qword [rbx + PyTupleObject.ob_size], 2
    jne .bad_close
    mov edi, 1
    call .int_item
    js .fail
    mov rdi, [rbp - PFA_FA]
    mov esi, eax
    call posix_spawn_file_actions_addclose
    jmp .added

.dup2:
    cmp qword [rbx + PyTupleObject.ob_size], 3
    jne .bad_dup2
    mov edi, 1
    call .int_item
    js .fail
    mov [rbp - PFA_FD], rax
    mov edi, 2
    call .int_item
    js .fail
    mov rdi, [rbp - PFA_FA]
    mov esi, [rbp - PFA_FD]
    mov edx, eax
    call posix_spawn_file_actions_adddup2

.added:                         ; eax = 0 or an errno
    test eax, eax
    jz .out
    mov edi, eax
    xor esi, esi
    call set_oserror
    jmp .fail
.bad_open:
    FAIL exc_TypeError_type, "A open file_action tuple must have 5 elements", .fail
.bad_close:
    FAIL exc_TypeError_type, "A close file_action tuple must have 2 elements", .fail
.bad_dup2:
    FAIL exc_TypeError_type, "A dup2 file_action tuple must have 3 elements", .fail
.not_tuple:
    SET_EXC exc_TypeError_type, "Each file_actions element must be a non-empty tuple"
.fail:
    mov rax, -1
.out:
    pop rbx
    leave
    ret

; edi = an index into the tuple -> rax = that item as a C int; SF set when it
; is none, with the error pending.
.int_item:
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + rdi*8]
    sub rsp, 8
    call obj_as_c_int           ; err: the flags say
    add rsp, 8
    test rdx, rdx
    ret
END_FUNC psp_file_action

;; ============================================================================
;; psp_file_actions(rdi = the argument, rsi = posix_spawn_file_actions_t*)
;;   -> rax = 0, with every action in it added
;; Fails: -1
;; ============================================================================
PFS_FA    equ 8
PFS_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL psp_file_actions, PFS_FRAME
    push rbx
    push r12
    mov [rbp - PFS_FA], rsi
    call list_from_iterable
    ERR_NULL .not_iterable
    mov rbx, rax
    xor r12d, r12d
.each:
    cmp r12, [rbx + PyListObject.ob_size]
    jae .done
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r12*8]
    mov rsi, [rbp - PFS_FA]
    call psp_file_action
    ERR_M1 .release
    inc r12
    jmp .each
.done:
    xor eax, eax
.release:
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    jmp .out
.not_iterable:
    ; A TypeError is reworded; anything else is the iterator's own.
    mov rax, [gs:ThreadState.current_exception]
    lea rdi, [rel exc_TypeError_type]
    cmp [rax + PyObject.ob_type], rdi
    jne .fail
    CSTRING rsi, "file_actions must be a sequence or None"
    call ps_replace_exc
.fail:
    mov rax, -1
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC psp_file_actions

;; ============================================================================
;; posix_spawn_common(rdi = args, rsi = nargs, edx = is_spawnp) -> pid or 0
;; Fails: 0
;; ============================================================================
PSC_IS_P    equ 8
PSC_ARGS    equ 16
PSC_PATH    equ 40
PSC_POWN    equ 48
PSC_ARGV    equ 56
PSC_ENVP    equ 64
PSC_FLAGS   equ 72          ; short flags accumulated for spawnattr
PSC_HAS_FA  equ 80
PSC_HAS_AT  equ 88
PSC_PID     equ 96
PSC_SPARM   equ 104         ; struct sched_param (4 bytes)
PSC_KW_FA   equ 112         ; the keyword arguments, 0 when not given
PSC_KW_PG   equ 120
PSC_KW_RST  equ 128
PSC_KW_SID  equ 136
PSC_KW_SMK  equ 144
PSC_KW_SDF  equ 152
PSC_KW_SCH  equ 160
PSC_FA      equ 240         ; posix_spawn_file_actions_t (80 bytes)
PSC_ATTR    equ 576         ; posix_spawnattr_t (336 bytes)
PSC_SIGSET  equ 704         ; sigset_t (128 bytes)
PSC_SLOTS   equ PSC_SIGSET + PSP_NARGS*8    ; what clinic_bind fills in
PSC_FRAME   equ ((PSC_SLOTS + 15) / 16) * 16 ; + 2 pushes = 16-aligned
DEF_FUNC_LOCAL posix_spawn_common, PSC_FRAME
    push rbx
    push r12

    mov [rbp - PSC_IS_P], rdx
    mov qword [rbp - PSC_POWN], 0
    mov qword [rbp - PSC_ARGV], 0
    mov qword [rbp - PSC_ENVP], 0
    mov qword [rbp - PSC_FLAGS], 0
    mov qword [rbp - PSC_HAS_FA], 0
    mov qword [rbp - PSC_HAS_AT], 0
    test edx, edx
    lea rdx, [rel psp_spec]
    lea rax, [rel psp_spec_p]
    cmovnz rdx, rax
    lea rcx, [rbp - PSC_SLOTS]
    call clinic_bind
    ERR_M1 .psc_cleanup_fail
    lea rax, [rbp - PSC_SLOTS]
    mov [rbp - PSC_ARGS], rax
    mov rcx, [rax + 3*8]
    mov [rbp - PSC_KW_FA], rcx
    mov rcx, [rax + 4*8]
    mov [rbp - PSC_KW_PG], rcx
    mov rcx, [rax + 5*8]
    mov [rbp - PSC_KW_RST], rcx
    mov rcx, [rax + 6*8]
    mov [rbp - PSC_KW_SID], rcx
    mov rcx, [rax + 7*8]
    mov [rbp - PSC_KW_SMK], rcx
    mov rcx, [rax + 8*8]
    mov [rbp - PSC_KW_SDF], rcx
    mov rcx, [rax + 9*8]
    mov [rbp - PSC_KW_SCH], rcx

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
    call psp_file_actions
    ERR_M1 .psc_cleanup_fail
.psc_no_fa:

    ; 4. Initialize spawnattr (always safe & cheap to init)
    lea rdi, [rbp - PSC_ATTR]
    call posix_spawnattr_init
    test eax, eax
    jnz .psc_oserr_eax
    mov qword [rbp - PSC_HAS_AT], 1

    ; setpgroup
    mov rdi, [rbp - PSC_KW_PG]
    test rdi, rdi
    jz .psc_no_pg
    call posix_int_arg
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

    ; scheduler = (policy or None, sched_param)
    mov rdi, [rbp - PSC_KW_SCH]
    test rdi, rdi
    jz .psc_no_sch
    V_TEST_PTR rdi, rcx
    ja .psc_sch_type
    mov rcx, [rdi + PyObject.ob_type]
    IS_TYPE rcx, tuple_type
    je .psc_sch_tuple
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jz .psc_sch_type
.psc_sch_tuple:
    cmp qword [rdi + PyTupleObject.ob_size], 2
    jne .psc_bad_sch
    mov rbx, [rdi + PyTupleObject.ob_item]
    mov rdi, [rbx + 8]
    call pid_extract_sched_param    ; err: edx == -1 checked below
    cmp edx, -1
    je .psc_cleanup_fail
    mov [rbp - PSC_SPARM], eax
    mov rdi, [rbx]
    LOAD_NONE rax
    cmp rdi, rax
    je .psc_sch_param
    call posix_int_arg
    ERR_M1 .psc_cleanup_fail
    lea rdi, [rbp - PSC_ATTR]
    mov esi, eax
    call posix_spawnattr_setschedpolicy
    test eax, eax
    jnz .psc_oserr_eax
    or qword [rbp - PSC_FLAGS], C_SPAWN_SETSCHEDULER
.psc_sch_param:
    lea rdi, [rbp - PSC_ATTR]
    lea rsi, [rbp - PSC_SPARM]
    call posix_spawnattr_setschedparam
    test eax, eax
    jnz .psc_oserr_eax
    or qword [rbp - PSC_FLAGS], C_SPAWN_SETSCHEDPARAM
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
.psc_sch_type:
    FAIL exc_SystemError_type, "new style getargs format but argument is not a tuple", .psc_cleanup_fail
.psc_bad_sch:
    SET_EXC exc_TypeError_type, "A scheduler tuple must have two elements"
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

CLINIC_SPEC psp_spec, "posix_spawn", 3, 3, 3, 3, "file_actions", "setpgroup", "resetids", "setsid", "setsigmask", \
    "setsigdef", "scheduler"
CLINIC_SPEC psp_spec_p, "posix_spawnp", 3, 3, 3, 3, "file_actions", "setpgroup", "resetids", "setsid", "setsigmask", \
    "setsigdef", "scheduler"

align 8
psp_consts:
    dq psp_c_OPEN,  PY_SPAWN_OPEN
    dq psp_c_CLOSE, PY_SPAWN_CLOSE
    dq psp_c_DUP2,  PY_SPAWN_DUP2
    dq 0, 0
