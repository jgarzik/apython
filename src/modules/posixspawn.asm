;; ============================================================================
;; posixspawn.asm -- posix.posix_spawn / posix.posix_spawnp and constants.
;;
;; Wraps libc posix_spawn(3) and posix_spawnp(3) with full support for
;; file_actions (OPEN/CLOSE/DUP2), setpgroup, resetids, setsid, setsigmask,
;; setsigdef, and scheduler=(policy, sched_param).
;; ============================================================================

%include "src/include/object.inc"
%include "src/include/macros.inc"
%include "src/include/gil.inc"
%include "src/include/threadstate.inc"
%include "src/include/value.inc"

extern dict_set_str
extern str_from_cstr_heap
extern builtin_func_new
extern obj_decref
extern obj_as_index
extern obj_is_true
extern int_from_i64
extern none_singleton
extern set_oserror
extern set_exception
extern set_type_error_counted
extern exc_TypeError_type
extern exc_ValueError_type
extern ap_strcmp
extern ap_malloc
extern ap_free
extern posix_path_arg
extern get_iterator
extern call_iternext
extern obj_getattr_raw
extern obj_call_n
extern tuple_type
extern list_type
extern str_type
extern bytes_type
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
;; psp_strdup(rdi = const char *) -> rax = ap_malloc'd NUL-terminated copy or 0
;; ============================================================================
DEF_FUNC_LOCAL psp_strdup, 16
    push rbx
    push r12
    mov rbx, rdi
    xor ecx, ecx
.ps_len:
    cmp byte [rbx + rcx], 0
    je .ps_alloc
    inc rcx
    jmp .ps_len
.ps_alloc:
    lea r12, [rcx + 1]
    mov rdi, r12
    call ap_malloc
    test rax, rax
    jz .ps_done
    mov rdi, rax
    mov rsi, rbx
    mov rcx, r12
    rep movsb
.ps_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC psp_strdup

;; ============================================================================
;; psp_free_strvec(rdi = char **vec) -> void (NULL-safe)
;; ============================================================================
global psp_free_strvec
DEF_FUNC psp_free_strvec, 16
    push rbx
    push r12
    test rdi, rdi
    jz .pfv_done
    mov rbx, rdi
    xor r12d, r12d
.pfv_loop:
    mov rdi, [rbx + r12*8]
    test rdi, rdi
    jz .pfv_free_arr
    call ap_free
    inc r12
    jmp .pfv_loop
.pfv_free_arr:
    mov rdi, rbx
    call ap_free
.pfv_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC psp_free_strvec

;; ============================================================================
;; psp_vec_push(rdi = char ***vec_ptr, rsi = cnt_ptr, rdx = cap_ptr,
;;              rcx = char *item) -> 0 / -1
;; Fails: -1
;; ============================================================================
PVP_VPTR  equ 8
PVP_CPTR  equ 16
PVP_CAP   equ 24
PVP_ITEM  equ 32
PVP_FRAME equ 48            ; + 2 pushes = 64
DEF_FUNC_LOCAL psp_vec_push, PVP_FRAME
    push rbx
    push r12
    mov [rbp - PVP_VPTR], rdi
    mov [rbp - PVP_CPTR], rsi
    mov [rbp - PVP_CAP], rdx
    mov [rbp - PVP_ITEM], rcx

    mov rbx, [rsi]              ; cnt
    mov r12, [rdx]              ; cap
    lea rax, [rbx + 2]          ; need room for item + NULL sentinel
    cmp rax, r12
    jle .pvp_store

    shl r12, 1
    mov rdi, r12
    shl rdi, 3
    call ap_malloc
    test rax, rax
    jz .pvp_fail
    mov rdi, rax
    mov rcx, [rbp - PVP_VPTR]
    mov rsi, [rcx]
    mov rcx, rbx
    rep movsq
    push rax
    push rax
    mov rcx, [rbp - PVP_VPTR]
    mov rdi, [rcx]
    call ap_free
    pop rax
    pop rax
    mov rcx, [rbp - PVP_VPTR]
    mov [rcx], rax
    mov rdx, [rbp - PVP_CAP]
    mov [rdx], r12
.pvp_store:
    mov rcx, [rbp - PVP_VPTR]
    mov rax, [rcx]
    mov rdx, [rbp - PVP_ITEM]
    mov [rax + rbx*8], rdx
    mov qword [rax + rbx*8 + 8], 0
    inc rbx
    mov rsi, [rbp - PVP_CPTR]
    mov [rsi], rbx
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.pvp_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC psp_vec_push

;; ============================================================================
;; psp_build_argv(rdi = iterable Value) -> rax = char **vec or 0
;; Fails: 0
;; ============================================================================
PBA_SRC   equ 8
PBA_ITER  equ 16
PBA_VEC   equ 24
PBA_CNT   equ 32
PBA_CAP   equ 40
PBA_ITEM  equ 48
PBA_OWNED equ 56
PBA_FRAME equ 64            ; + 2 pushes = 80
DEF_FUNC_LOCAL psp_build_argv, PBA_FRAME
    push rbx
    push r12
    mov [rbp - PBA_SRC], rdi
    mov qword [rbp - PBA_VEC], 0
    mov qword [rbp - PBA_CNT], 0
    mov qword [rbp - PBA_CAP], 32

    mov edi, 32 * 8
    call ap_malloc
    test rax, rax
    jz .pba_fail
    mov qword [rax], 0
    mov [rbp - PBA_VEC], rax

    mov rdi, [rbp - PBA_SRC]
    V_UNPACK rdi, rsi
    call get_iterator
    ERR_NULL .pba_fail
    mov [rbp - PBA_ITER], rax
    mov r12, rax

.pba_loop:
    mov rdi, r12
    call call_iternext          ; err: checked at .pba_end
    test rax, rax
    jz .pba_end
    mov [rbp - PBA_ITEM], rax
    mov qword [rbp - PBA_OWNED], 0
    mov rdi, rax
    xor esi, esi
    mov edx, -1                 ; accept str, bytes, PathLike
    call posix_path_arg
    ERR_NULL .pba_item_err
    mov [rbp - PBA_OWNED], rdx
    mov rdi, rax
    call psp_strdup
    mov rbx, rax
    ; Release owned path and item regardless of strdup result
    mov rdi, [rbp - PBA_OWNED]
    test rdi, rdi
    jz .pba_no_own
    call obj_decref
.pba_no_own:
    mov rdi, [rbp - PBA_ITEM]
    DECREF_V rdi, rcx
    test rbx, rbx
    jz .pba_fail_iter
    lea rdi, [rbp - PBA_VEC]
    lea rsi, [rbp - PBA_CNT]
    lea rdx, [rbp - PBA_CAP]
    mov rcx, rbx
    call psp_vec_push
    ERR_M1 .pba_push_err
    jmp .pba_loop

.pba_push_err:
    mov rdi, rbx
    call ap_free
    jmp .pba_fail_iter
.pba_item_err:
    mov rdi, [rbp - PBA_ITEM]
    DECREF_V rdi, rcx
    jmp .pba_fail_iter

.pba_end:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pba_fail_iter
    mov rdi, r12
    call obj_decref
    cmp qword [rbp - PBA_CNT], 0
    je .pba_empty
    mov rax, [rbp - PBA_VEC]
    pop r12
    pop rbx
    leave
    ret
.pba_empty:
    SET_EXC exc_ValueError_type, "argv must not be empty"
    jmp .pba_fail
.pba_fail_iter:
    mov rdi, r12
    call obj_decref
.pba_fail:
    mov rdi, [rbp - PBA_VEC]
    call psp_free_strvec
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC psp_build_argv

;; ============================================================================
;; psp_build_env(rdi = mapping Value) -> rax = char **envp or 0
;; Calls env.items(), iterates (k, v) pairs, builds "K=V" C strings.
;; Fails: 0
;; ============================================================================
PBE_SRC   equ 8
PBE_ITEMS equ 16
PBE_ITER  equ 24
PBE_VEC   equ 32
PBE_CNT   equ 40
PBE_CAP   equ 48
PBE_PAIR  equ 56
PBE_KOWN  equ 64
PBE_VOWN  equ 72
PBE_KSTR  equ 80
PBE_VSTR  equ 88
PBE_KLEN  equ 96
PBE_VLEN  equ 104
PBE_NAME  equ 112
PBE_FRAME equ 128           ; + 2 pushes = 144
global psp_build_env
DEF_FUNC psp_build_env, PBE_FRAME
    push rbx
    push r12
    mov [rbp - PBE_SRC], rdi
    mov qword [rbp - PBE_VEC], 0
    mov qword [rbp - PBE_CNT], 0
    mov qword [rbp - PBE_CAP], 64
    mov qword [rbp - PBE_ITEMS], 0
    mov qword [rbp - PBE_ITER], 0

    mov edi, 64 * 8
    call ap_malloc
    test rax, rax
    jz .pbe_fail
    mov qword [rax], 0
    mov [rbp - PBE_VEC], rax

    ; Call env.items()
    CSTRING rdi, "items"
    call str_from_cstr_heap
    test rax, rax
    jz .pbe_fail
    mov [rbp - PBE_NAME], rax
    mov rdi, [rbp - PBE_SRC]
    mov rsi, rax
    call obj_getattr_raw        ; err: 0 checked below
    push rax
    push rax
    mov rdi, [rbp - PBE_NAME]
    call obj_decref
    pop rax
    pop rax
    test rax, rax
    jz .pbe_not_map
    mov rbx, rax
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: 0 checked below after decref
    push rax
    push rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    pop rax
    pop rax
    test rax, rax
    jz .pbe_fail
    mov [rbp - PBE_ITEMS], rax

    V_UNPACK rax, rsi
    mov rdi, rax
    call get_iterator
    ERR_NULL .pbe_fail
    mov [rbp - PBE_ITER], rax
    mov r12, rax

.pbe_loop:
    mov rdi, r12
    call call_iternext          ; err: checked at .pbe_end
    test rax, rax
    jz .pbe_end
    mov [rbp - PBE_PAIR], rax
    mov qword [rbp - PBE_KOWN], 0
    mov qword [rbp - PBE_VOWN], 0

    V_TEST_PTR rax, rcx
    ja .pbe_pair_bad
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .pbe_pair_bad
    cmp qword [rax + PyTupleObject.ob_size], 2
    jne .pbe_pair_bad

    mov rbx, [rax + PyTupleObject.ob_item]
    mov rdi, [rbx]              ; key
    xor esi, esi
    mov edx, -1
    call posix_path_arg
    ERR_NULL .pbe_pair_err
    mov [rbp - PBE_KSTR], rax
    mov [rbp - PBE_KOWN], rdx

    mov rax, [rbp - PBE_PAIR]
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rdi, [rbx + 8]          ; value
    xor esi, esi
    mov edx, -1
    call posix_path_arg
    ERR_NULL .pbe_pair_err
    mov [rbp - PBE_VSTR], rax
    mov [rbp - PBE_VOWN], rdx

    ; Scan key length and reject '=' in key
    mov rsi, [rbp - PBE_KSTR]
    xor ecx, ecx
.pbe_kscan:
    mov al, [rsi + rcx]
    test al, al
    jz .pbe_kdone
    cmp al, '='
    je .pbe_key_eq
    inc rcx
    jmp .pbe_kscan
.pbe_kdone:
    mov [rbp - PBE_KLEN], rcx

    ; Scan value length
    mov rsi, [rbp - PBE_VSTR]
    xor ecx, ecx
.pbe_vscan:
    cmp byte [rsi + rcx], 0
    je .pbe_vdone
    inc rcx
    jmp .pbe_vscan
.pbe_vdone:
    mov [rbp - PBE_VLEN], rcx

    ; Allocate klen + 1 + vlen + 1
    mov rdi, [rbp - PBE_KLEN]
    add rdi, rcx
    add rdi, 2
    call ap_malloc
    test rax, rax
    jz .pbe_pair_err
    mov rbx, rax

    ; Copy key, '=', value, '\0'
    mov rdi, rbx
    mov rsi, [rbp - PBE_KSTR]
    mov rcx, [rbp - PBE_KLEN]
    rep movsb
    mov byte [rdi], '='
    inc rdi
    mov rsi, [rbp - PBE_VSTR]
    mov rcx, [rbp - PBE_VLEN]
    rep movsb
    mov byte [rdi], 0

    ; Release temporary Python refs
    mov rdi, [rbp - PBE_KOWN]
    test rdi, rdi
    jz .pbe_no_kown
    call obj_decref
.pbe_no_kown:
    mov rdi, [rbp - PBE_VOWN]
    test rdi, rdi
    jz .pbe_no_vown
    call obj_decref
.pbe_no_vown:
    mov rdi, [rbp - PBE_PAIR]
    DECREF_V rdi, rcx

    lea rdi, [rbp - PBE_VEC]
    lea rsi, [rbp - PBE_CNT]
    lea rdx, [rbp - PBE_CAP]
    mov rcx, rbx
    call psp_vec_push
    ERR_M1 .pbe_push_err
    jmp .pbe_loop

.pbe_push_err:
    mov rdi, rbx
    call ap_free
    jmp .pbe_fail
.pbe_key_eq:
    SET_EXC exc_ValueError_type, "illegal environment variable name"
    jmp .pbe_pair_err
.pbe_pair_bad:
    SET_EXC exc_TypeError_type, "env mapping items must be 2-tuples"
.pbe_pair_err:
    mov rdi, [rbp - PBE_KOWN]
    test rdi, rdi
    jz .pbe_pe_no_k
    call obj_decref
.pbe_pe_no_k:
    mov rdi, [rbp - PBE_VOWN]
    test rdi, rdi
    jz .pbe_pe_no_v
    call obj_decref
.pbe_pe_no_v:
    mov rdi, [rbp - PBE_PAIR]
    DECREF_V rdi, rcx
    jmp .pbe_fail

.pbe_end:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pbe_fail
    mov rdi, [rbp - PBE_ITER]
    call obj_decref
    mov rdi, [rbp - PBE_ITEMS]
    DECREF_V rdi, rcx
    mov rax, [rbp - PBE_VEC]
    pop r12
    pop rbx
    leave
    ret

.pbe_not_map:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .pbe_fail
    SET_EXC exc_TypeError_type, "env must be a mapping"
.pbe_fail:
    mov rdi, [rbp - PBE_ITER]
    test rdi, rdi
    jz .pbe_f_no_it
    call obj_decref
.pbe_f_no_it:
    mov rdi, [rbp - PBE_ITEMS]
    test rdi, rdi
    jz .pbe_f_no_items
    DECREF_V rdi, rcx
.pbe_f_no_items:
    mov rdi, [rbp - PBE_VEC]
    call psp_free_strvec
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC psp_build_env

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

    V_UNPACK rdi, rsi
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
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .pfa_bad_type
    mov rbx, [rax + PyTupleObject.ob_size]
    test rbx, rbx
    jz .pfa_bad_type

    ; Action code = tuple[0]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdi, [rdx]
    V_UNPACK rdi, rdx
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
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov [rbp - PFA_FD1], rax
    mov rdi, [rbx + 24]         ; oflag
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov [rbp - PFA_FLAG], rax
    mov rdi, [rbx + 32]         ; mode
    V_UNPACK rdi, rdx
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
    V_UNPACK rdi, rdx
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
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .pfa_item_fail
    mov [rbp - PFA_FD1], rax
    mov rdi, [rbx + 16]
    V_UNPACK rdi, rdx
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
    call ap_strcmp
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
    call ap_strcmp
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
    call ap_strcmp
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
    call ap_strcmp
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
    call ap_strcmp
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
    call ap_strcmp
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
    call ap_strcmp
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
    xor esi, esi
    mov edx, -1
    call posix_path_arg
    ERR_NULL .psc_cleanup_fail
    mov [rbp - PSC_PATH], rax
    mov [rbp - PSC_POWN], rdx

    ; 2. Build argv (args[1])
    mov rax, [rbp - PSC_ARGS]
    mov rdi, [rax + 8]
    call psp_build_argv
    ERR_NULL .psc_cleanup_fail
    mov [rbp - PSC_ARGV], rax

    ; 3. Build envp (args[2])
    mov rax, [rbp - PSC_ARGS]
    mov rdi, [rax + 16]
    call psp_build_env
    ERR_NULL .psc_cleanup_fail
    mov [rbp - PSC_ENVP], rax

    ; 4. file_actions
    mov rdi, [rbp - PSC_KW_FA]
    test rdi, rdi
    jz .psc_no_fa
    lea rax, [rel none_singleton]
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

    ; 5. Initialize spawnattr (always safe & cheap to init)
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
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .psc_no_pg
    V_UNPACK rdi, rdx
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
    lea rax, [rel none_singleton]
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
    V_UNPACK rdi, rdx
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
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .psc_no_sch
    V_UNPACK rdi, rdx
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
    call int_from_i64
    V_PACK rax, rdx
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
    xor eax, eax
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
    call psp_free_strvec
    mov qword [rbp - PSC_ARGV], 0
    mov rdi, [rbp - PSC_ENVP]
    call psp_free_strvec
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
DEF_FUNC_BARE posix_spawn_fn
    xor edx, edx
    jmp posix_spawn_common
END_FUNC posix_spawn_fn

;; posix_spawnp_fn(rdi = args, rsi = nargs) -> pid Value or 0
DEF_FUNC_BARE posix_spawnp_fn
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

    MODULE_ADD_FUNC posix_spawn_fn,  psp_n_spawn
    MODULE_ADD_FUNC posix_spawnp_fn, psp_n_spawnp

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
