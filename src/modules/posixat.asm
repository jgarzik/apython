;; ============================================================================
;; posixat.asm -- *at / dir_fd= / fd / follow_symlinks= / effective_ids=
;; implementations for posix filesystem operations, plus posix._have_functions.
;;
;; Unlocks os.supports_dir_fd, os.supports_fd, os.supports_follow_symlinks,
;; os.supports_effective_ids, and os.fwalk (os.py:442).
;; ============================================================================

%include "src/include/object.inc"
%include "posix.inc"
%include "src/include/macros.inc"
%include "attach.inc"
%include "posixpath.inc"
%include "src/include/threadstate.inc"
%include "src/include/value.inc"
%include "audit.inc"

extern exc_format
extern exc_OverflowError_type
extern obj_binary_op
extern int_is_integer
extern tm_seconds_int
extern posix_path_fd_arg
extern posix_off_arg
extern posix_int_arg
extern audit_emit_typed
extern audit_posix_path_val

extern dict_set_str
extern list_new
extern list_append
extern str_from_cstr_heap
extern bytes_new
extern builtin_func_new
extern obj_decref
extern obj_is_true
extern float_binop_accepts
extern float_to_f64
extern bool_true
extern bool_false
extern set_oserror
extern set_oserror_owned
extern set_oserror_owned2
extern posix_set_missing
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_NotImplementedError_type
extern str_data_cmp
extern ap_malloc
extern ap_free
extern posix_path_arg
extern posix_stat_result
extern posix_name_object
extern posix_listdir
extern tuple_type
extern sys_dup
extern sys_lseek
extern sys_close
extern sys_getdents64
extern __errno_location

extern openat
extern fstat
extern fstatat
extern unlinkat
extern mkdirat
extern renameat
extern linkat
extern symlinkat
extern readlinkat
extern fchmod
extern fchmodat
extern fchown
extern fchownat
extern faccessat
extern utimensat
extern futimens
extern chdir
extern fchdir
extern truncate
extern ftruncate

PAT_AT_FDCWD            equ -100
PAT_AT_SYMLINK_NOFOLLOW equ 0x100
PAT_AT_REMOVEDIR        equ 0x200
PAT_AT_SYMLINK_FOLLOW   equ 0x400
PAT_AT_EACCESS          equ 0x200
PAT_O_CLOEXEC           equ 0o2000000
PAT_BUFSZ               equ 32768
PAT_KIND_PLAIN          equ 0
PAT_KIND_FD             equ 1

section .text

;; pat_ret_errno_owned(rdi = path_val, rsi = owned_or_0) -> 0
PREO_PATH  equ 8
PREO_OWN   equ 16
PREO_FRAME equ 16
DEF_FUNC_LOCAL pat_ret_errno_owned, PREO_FRAME
    mov [rbp - PREO_PATH], rdi
    mov [rbp - PREO_OWN], rsi
    call __errno_location
    mov edi, [rax]
    mov rsi, [rbp - PREO_PATH]
    mov rdx, [rbp - PREO_OWN]
    call set_oserror_owned
    xor eax, eax
    leave
    ret
END_FUNC pat_ret_errno_owned

;; pat_ret_errno_owned2(rdi = s, rsi = sown, rdx = d, rcx = down) -> 0
PREO2_S    equ 8
PREO2_SO   equ 16
PREO2_D    equ 24
PREO2_DO   equ 32
PREO2_FRAME equ 32
DEF_FUNC_LOCAL pat_ret_errno_owned2, PREO2_FRAME
    mov [rbp - PREO2_S], rdi
    mov [rbp - PREO2_SO], rsi
    mov [rbp - PREO2_D], rdx
    mov [rbp - PREO2_DO], rcx
    call __errno_location
    mov edi, [rax]
    mov rsi, [rbp - PREO2_S]
    mov rdx, [rbp - PREO2_SO]
    mov rcx, [rbp - PREO2_D]
    mov r8, [rbp - PREO2_DO]
    call set_oserror_owned2
    xor eax, eax
    leave
    ret
END_FUNC pat_ret_errno_owned2

;; pat_is_int(rdi = Value) -> eax = 1 if int/int-subclass, else 0
DEF_FUNC_BARE_LOCAL pat_is_int
    V_IS_INT rdi, rax
    jae .pii_yes
    V_TEST_PTR rdi, rax
    ja .pii_no
    mov rax, [rdi + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .pii_yes
.pii_no:
    xor eax, eax
    ret
.pii_yes:
    mov eax, 1
    ret
END_FUNC pat_is_int

;; pat_dirfd_arg(rdi = Value) -> rax = fd (or AT_FDCWD for None), rdx = 0 / -1
;; Fails: -1 (via rdx=-1)
DEF_FUNC_LOCAL pat_dirfd_arg, 16
    test rdi, rdi
    jz .pda_none
    LOAD_NONE rax
    cmp rdi, rax
    je .pda_none
    push rdi
    sub rsp, 8
    call posix_path_fd_arg           ; err: replaced below with dir_fd-specific message
    mov rcx, rax
    add rsp, 8
    pop rsi
    cmp rcx, -1
    jne .pda_ok
    cmp qword [gs:ThreadState.current_exception], 0
    je .pda_ok
    ; Replace TypeError with CPython's "dir_fd should be integer or None, not <type>"
    mov rax, [gs:ThreadState.current_exception]
    IS_OBJ_TYPE rax, exc_TypeError_type
    jne .pda_err
    mov qword [gs:ThreadState.current_exception], 0
    push rsi
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop rsi
    CSTRING rdi, `dir_fd should be integer or None, not \x01`
    extern set_type_error_with_name
    call set_type_error_with_name
    jmp .pda_err
.pda_ok:
    mov rax, rcx
    xor edx, edx
    leave
    ret
.pda_none:
    mov rax, PAT_AT_FDCWD
    xor edx, edx
    leave
    ret
.pda_err:
    mov rdx, -1
    leave
    ret
END_FUNC pat_dirfd_arg

;; pat_find_kw(rdi = args, rsi = npos, rdx = kw_tuple_or_0, rcx = cstr_name) -> rax = Value or 0
PFK_ARGS  equ 8
PFK_NPOS  equ 16
PFK_KWT   equ 24
PFK_NAME  equ 32
PFK_FRAME equ 48            ; + 2 pushes = 64
DEF_FUNC_LOCAL pat_find_kw, PFK_FRAME
    push rbx
    push r12
    test rdx, rdx
    jz .pfkw_miss
    mov [rbp - PFK_ARGS], rdi
    mov [rbp - PFK_NPOS], rsi
    mov [rbp - PFK_KWT], rdx
    mov [rbp - PFK_NAME], rcx
    mov r12, [rdx + PyTupleObject.ob_size]
    xor ebx, ebx
.pfkw_loop:
    cmp rbx, r12
    jge .pfkw_miss
    mov rax, [rbp - PFK_KWT]
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rax, [rcx + rbx*8]
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [rbp - PFK_NAME]
    call str_data_cmp
    test eax, eax
    jz .pfkw_hit
    inc rbx
    jmp .pfkw_loop
.pfkw_hit:
    mov rax, [rbp - PFK_NPOS]
    add rax, rbx
    mov rcx, [rbp - PFK_ARGS]
    mov rax, [rcx + rax*8]
    pop r12
    pop rbx
    leave
    ret
.pfkw_miss:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_find_kw

;; pat_take_kw(rdi = nargs) -> rax = npos, rdx = kw_tuple_or_0
DEF_FUNC_BARE_LOCAL pat_take_kw
    mov rdx, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rax, rdi
    test rdx, rdx
    jz .ptk_done
    sub rax, [rdx + PyTupleObject.ob_size]
.ptk_done:
    ret
END_FUNC pat_take_kw

;; ============================================================================
;; pat_open(path, flags, mode=0o777, *, dir_fd=None) -> fd
;; Fails: 0
;; ============================================================================
PO_ARGS  equ 8
PO_NPOS  equ 16
PO_KW    equ 24
PO_PVAL  equ 32
PO_PATH  equ 40
PO_POWN  equ 48
PO_FLAGS equ 56
PO_MODE  equ 64
PO_DFD   equ 72
PO_FRAME equ 80             ; + 2 pushes = 96
DEF_FUNC_LOCAL pat_open, PO_FRAME
    push rbx
    push r12
    mov [rbp - PO_ARGS], rdi
    mov qword [rbp - PO_POWN], 0
    mov qword [rbp - PO_MODE], 0o777
    mov qword [rbp - PO_DFD], PAT_AT_FDCWD
    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PO_NPOS], rax
    mov [rbp - PO_KW], rdx

    ; dir_fd=
    mov rdi, [rbp - PO_ARGS]
    mov rsi, [rbp - PO_NPOS]
    mov rdx, [rbp - PO_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .po_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .po_fail
    mov [rbp - PO_DFD], rax
.po_no_dfd:

    ; mode= (keyword or pos 2)
    mov rdi, [rbp - PO_ARGS]
    mov rsi, [rbp - PO_NPOS]
    mov rdx, [rbp - PO_KW]
    CSTRING rcx, "mode"
    call pat_find_kw
    test rax, rax
    jnz .po_have_modev
    cmp qword [rbp - PO_NPOS], 3
    jl .po_no_mode
    mov rcx, [rbp - PO_ARGS]
    mov rax, [rcx + 16]
.po_have_modev:
    mov rdi, rax
    call posix_int_arg
    ERR_M1 .po_fail
    mov [rbp - PO_MODE], rax
.po_no_mode:

    ; flags (pos 1 or kw "flags")
    mov rdi, [rbp - PO_ARGS]
    mov rsi, [rbp - PO_NPOS]
    mov rdx, [rbp - PO_KW]
    CSTRING rcx, "flags"
    call pat_find_kw
    test rax, rax
    jnz .po_have_flgv
    cmp qword [rbp - PO_NPOS], 2
    jl .po_argerr
    mov rcx, [rbp - PO_ARGS]
    mov rax, [rcx + 8]
.po_have_flgv:
    mov rdi, rax
    call posix_int_arg
    ERR_M1 .po_fail
    mov [rbp - PO_FLAGS], rax

    ; path (pos 0 or kw "path")
    mov rdi, [rbp - PO_ARGS]
    mov rsi, [rbp - PO_NPOS]
    mov rdx, [rbp - PO_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .po_have_pv
    cmp qword [rbp - PO_NPOS], 1
    jl .po_argerr
    mov rcx, [rbp - PO_ARGS]
    mov rax, [rcx]
.po_have_pv:
    mov [rbp - PO_PVAL], rax
    mov rdi, rax
    CSTRING rsi, "open: path"
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .po_fail
    mov [rbp - PO_PATH], rax
    mov [rbp - PO_POWN], rdx

    mov rdi, [rbp - PO_PVAL]
    mov rsi, rdx
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "open"
    mov esi, AUDIT_D3(AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_INT)
    LOAD_NONE rcx
    movsxd r8, dword [rbp - PO_FLAGS]
    or r8, PAT_O_CLOEXEC
    call audit_emit_typed       ; err: tested below after releasing POWN
    test rax, rax
    jns .po_open_retry
    mov rdi, [rbp - PO_POWN]
    test rdi, rdi
    jz .po_fail
    call obj_decref
    jmp .po_fail

    ; PEP 446: always open non-inheritable (O_CLOEXEC)
    ; Detach for STW safepoints: opening a FIFO blocks until the peer opens.
    ; PEP 475: retry on EINTR after delivering pending Python signals.
.po_open_retry:
    ALLOW_THREADS_BEGIN
    mov edi, [rbp - PO_DFD]
    mov rsi, [rbp - PO_PATH]
    mov edx, [rbp - PO_FLAGS]
    or edx, PAT_O_CLOEXEC
    mov ecx, [rbp - PO_MODE]
    xor eax, eax
    call openat
    mov ebx, eax
    test ebx, ebx
    jns .po_open_ok
    call __errno_location
    mov r12d, [rax]
.po_open_ok:
    ALLOW_THREADS_END
    test ebx, ebx
    jns .po_opened
    cmp r12d, 4                 ; EINTR
    jne .po_err_saved
    extern eval_breaker, signal_run_pending
    test qword [rel eval_breaker], EB_SIGNAL
    jz .po_open_retry
    call signal_run_pending
    test eax, eax
    jz .po_open_retry
    mov rdi, [rbp - PO_POWN]
    test rdi, rdi
    jz .po_fail
    call obj_decref
    jmp .po_fail
.po_err_saved:
    call __errno_location
    mov [rax], r12d
    jmp .po_err
.po_opened:
    mov rdi, [rbp - PO_POWN]
    test rdi, rdi
    jz .po_no_own
    call obj_decref
.po_no_own:
    movsxd rdi, ebx
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.po_err:
    mov rdi, [rbp - PO_PVAL]
    mov rsi, [rbp - PO_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.po_argerr:
    SET_EXC exc_TypeError_type, "open() missing required arguments"
.po_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_open

;; ============================================================================
;; pat_stat(path, *, dir_fd=None, follow_symlinks=True) -> stat_result
;; pat_lstat(path, *, dir_fd=None) -> stat_result
;; Fails: 0
;; ============================================================================
PS_ARGS  equ 8
PS_NPOS  equ 16
PS_KW    equ 24
PS_PVAL  equ 32
PS_POWN  equ 40
PS_DFD   equ 48
PS_FLW   equ 56
PS_ISL   equ 64
PS_ST    equ 64 + StatBuf_size
PS_FRAME equ 80 + StatBuf_size  ; 16-aligned with 2 pushes
DEF_FUNC_LOCAL pat_stat_common, PS_FRAME
    push rbx
    push r12
    mov [rbp - PS_ARGS], rdi
    mov [rbp - PS_ISL], rdx
    mov qword [rbp - PS_POWN], 0
    mov qword [rbp - PS_DFD], PAT_AT_FDCWD
    mov eax, 1
    test edx, edx
    jz .ps_flw_init
    xor eax, eax
.ps_flw_init:
    mov [rbp - PS_FLW], rax

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PS_NPOS], rax
    mov [rbp - PS_KW], rdx

    ; dir_fd=
    mov rdi, [rbp - PS_ARGS]
    mov rsi, [rbp - PS_NPOS]
    mov rdx, [rbp - PS_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .ps_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .ps_fail
    mov [rbp - PS_DFD], rax
.ps_no_dfd:

    ; follow_symlinks= (only for stat, not lstat)
    cmp qword [rbp - PS_ISL], 0
    jne .ps_get_path
    mov rdi, [rbp - PS_ARGS]
    mov rsi, [rbp - PS_NPOS]
    mov rdx, [rbp - PS_KW]
    CSTRING rcx, "follow_symlinks"
    call pat_find_kw
    test rax, rax
    jz .ps_get_path
    mov rdi, rax
    call obj_is_true
    ERR_M1 .ps_fail
    mov [rbp - PS_FLW], rax

.ps_get_path:
    mov rdi, [rbp - PS_ARGS]
    mov rsi, [rbp - PS_NPOS]
    mov rdx, [rbp - PS_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .ps_have_pv
    cmp qword [rbp - PS_NPOS], 1
    jne .ps_argerr
    mov rcx, [rbp - PS_ARGS]
    mov rax, [rcx]
.ps_have_pv:
    mov [rbp - PS_PVAL], rax
    ; Integer fd supported by stat (not lstat)
    cmp qword [rbp - PS_ISL], 0
    jne .ps_path
    mov rdi, rax
    call pat_is_int
    test eax, eax
    jz .ps_path
    ; Reject dir_fd or follow_symlinks=False with fd
    cmp qword [rbp - PS_DFD], PAT_AT_FDCWD
    jne .ps_fd_cant
    cmp qword [rbp - PS_FLW], 0
    je .ps_fd_cant
    mov rdi, [rbp - PS_PVAL]
    call posix_path_fd_arg
    ERR_M1 .ps_fail
    mov edi, eax
    lea rsi, [rbp - PS_ST]
    call fstat
    test eax, eax
    js .ps_err
    jmp .ps_build

.ps_path:
    mov rdi, [rbp - PS_PVAL]
    cmp qword [rbp - PS_ISL], 0
    jne .ps_lstat_lbl
    CSTRING rsi, "stat: path"
    mov edx, PAT_KIND_FD
    jmp .ps_path_call
.ps_lstat_lbl:
    CSTRING rsi, "lstat: path"
    mov edx, PAT_KIND_PLAIN
.ps_path_call:
    call posix_path_arg
    ERR_NULL .ps_fail
    mov [rbp - PS_POWN], rdx
    mov rsi, rax
    mov edi, [rbp - PS_DFD]
    lea rdx, [rbp - PS_ST]
    xor ecx, ecx
    cmp qword [rbp - PS_FLW], 0
    jne .ps_call_at
    mov ecx, PAT_AT_SYMLINK_NOFOLLOW
.ps_call_at:
    call fstatat
    mov ebx, eax
    test ebx, ebx
    js .ps_err
    mov rdi, [rbp - PS_POWN]
    test rdi, rdi
    jz .ps_build
    call obj_decref

.ps_build:
    lea rdi, [rbp - PS_ST]
    call posix_stat_result
    pop r12
    pop rbx
    leave
    ret
.ps_err:
    mov rdi, [rbp - PS_PVAL]
    mov rsi, [rbp - PS_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.ps_fd_cant:
    SET_EXC exc_ValueError_type, "stat: cannot specify dir_fd or follow_symlinks=False with fd"
    jmp .ps_fail
.ps_argerr:
    SET_EXC exc_TypeError_type, "stat() takes 1 positional argument"
.ps_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_stat_common

;; pat_stat(rdi = args, rsi = nargs) -> stat_result
DEF_FUNC_BARE_LOCAL pat_stat
    xor edx, edx
    jmp pat_stat_common
END_FUNC pat_stat

;; pat_lstat(rdi = args, rsi = nargs) -> stat_result
DEF_FUNC_BARE_LOCAL pat_lstat
    mov edx, 1
    jmp pat_stat_common
END_FUNC pat_lstat

;; ============================================================================
;; pat_unlink(path, *, dir_fd=None) / pat_rmdir(path, *, dir_fd=None) -> None
;; Fails: 0
;; ============================================================================
PU_ARGS  equ 8
PU_NPOS  equ 16
PU_KW    equ 24
PU_PVAL  equ 32
PU_POWN  equ 40
PU_DFD   equ 48
PU_FLAG  equ 56
PU_WHO   equ 64
PU_FRAME equ 64             ; + 2 pushes = 80, 16-aligned
DEF_FUNC_LOCAL pat_unlink_common, PU_FRAME
    push rbx
    push r12
    mov [rbp - PU_ARGS], rdi
    mov [rbp - PU_FLAG], rdx
    mov [rbp - PU_WHO], rcx
    mov qword [rbp - PU_POWN], 0
    mov qword [rbp - PU_DFD], PAT_AT_FDCWD

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PU_NPOS], rax
    mov [rbp - PU_KW], rdx

    mov rdi, [rbp - PU_ARGS]
    mov rsi, [rbp - PU_NPOS]
    mov rdx, [rbp - PU_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .pu_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .pu_fail
    mov [rbp - PU_DFD], rax
.pu_no_dfd:
    mov rdi, [rbp - PU_ARGS]
    mov rsi, [rbp - PU_NPOS]
    mov rdx, [rbp - PU_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .pu_have_pv
    cmp qword [rbp - PU_NPOS], 1
    jne .pu_argerr
    mov rcx, [rbp - PU_ARGS]
    mov rax, [rcx]
.pu_have_pv:
    mov [rbp - PU_PVAL], rax
    mov rdi, rax
    mov rsi, [rbp - PU_WHO]
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .pu_fail
    mov [rbp - PU_POWN], rdx
    push rax
    sub rsp, 8
    mov rdi, [rbp - PU_PVAL]
    mov rsi, rdx
    call audit_posix_path_val
    mov rdx, rax
    cmp qword [rbp - PU_FLAG], 0
    jne .pu_aud_rmdir
    CSTRING rdi, "os.remove"
    jmp .pu_aud_go
.pu_aud_rmdir:
    CSTRING rdi, "os.rmdir"
.pu_aud_go:
    mov esi, AUDIT_D2(AUDIT_T_OBJ, AUDIT_T_DIRFD)
    movsxd rcx, dword [rbp - PU_DFD]
    call audit_emit_typed       ; err: tested below after pop/cleanup
    mov rbx, rax
    add rsp, 8
    pop rax
    test rbx, rbx
    jns .pu_do_unlink
    mov rdi, [rbp - PU_POWN]
    test rdi, rdi
    jz .pu_fail
    call obj_decref
    jmp .pu_fail
.pu_do_unlink:
    mov edi, [rbp - PU_DFD]
    mov rsi, rax
    mov edx, [rbp - PU_FLAG]
    call unlinkat
    mov ebx, eax
    test ebx, ebx
    js .pu_err
    mov rdi, [rbp - PU_POWN]
    test rdi, rdi
    jz .pu_no_own
    call obj_decref
.pu_no_own:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pu_err:
    mov rdi, [rbp - PU_PVAL]
    mov rsi, [rbp - PU_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.pu_argerr:
    SET_EXC exc_TypeError_type, "unlink/rmdir() takes 1 positional argument"
.pu_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_unlink_common

;; pat_unlink(rdi = args, rsi = nargs) -> None
DEF_FUNC_BARE_LOCAL pat_unlink
    CSTRING rcx, "unlink: path"
    xor edx, edx
    jmp pat_unlink_common
END_FUNC pat_unlink

;; pat_remove(rdi = args, rsi = nargs) -> None
DEF_FUNC_BARE_LOCAL pat_remove
    CSTRING rcx, "remove: path"
    xor edx, edx
    jmp pat_unlink_common
END_FUNC pat_remove

;; pat_rmdir(rdi = args, rsi = nargs) -> None
DEF_FUNC_BARE_LOCAL pat_rmdir
    CSTRING rcx, "rmdir: path"
    mov edx, PAT_AT_REMOVEDIR
    jmp pat_unlink_common
END_FUNC pat_rmdir

;; ============================================================================
;; pat_mkdir(path, mode=0o777, *, dir_fd=None) -> None
;; Fails: 0
;; ============================================================================
PM_ARGS  equ 8
PM_NPOS  equ 16
PM_KW    equ 24
PM_PVAL  equ 32
PM_POWN  equ 40
PM_DFD   equ 48
PM_MODE  equ 56
PM_FRAME equ 64             ; + 2 pushes = 80
DEF_FUNC_LOCAL pat_mkdir, PM_FRAME
    push rbx
    push r12
    mov [rbp - PM_ARGS], rdi
    mov qword [rbp - PM_POWN], 0
    mov qword [rbp - PM_DFD], PAT_AT_FDCWD
    mov qword [rbp - PM_MODE], 0o777

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PM_NPOS], rax
    mov [rbp - PM_KW], rdx

    mov rdi, [rbp - PM_ARGS]
    mov rsi, [rbp - PM_NPOS]
    mov rdx, [rbp - PM_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .pm_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .pm_fail
    mov [rbp - PM_DFD], rax
.pm_no_dfd:
    mov rdi, [rbp - PM_ARGS]
    mov rsi, [rbp - PM_NPOS]
    mov rdx, [rbp - PM_KW]
    CSTRING rcx, "mode"
    call pat_find_kw
    test rax, rax
    jnz .pm_have_mv
    cmp qword [rbp - PM_NPOS], 2
    jl .pm_no_mode
    mov rcx, [rbp - PM_ARGS]
    mov rax, [rcx + 8]
.pm_have_mv:
    mov rdi, rax
    call posix_int_arg
    ERR_M1 .pm_fail
    mov [rbp - PM_MODE], rax
.pm_no_mode:
    mov rdi, [rbp - PM_ARGS]
    mov rsi, [rbp - PM_NPOS]
    mov rdx, [rbp - PM_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .pm_have_pv
    cmp qword [rbp - PM_NPOS], 1
    jl .pm_argerr
    mov rcx, [rbp - PM_ARGS]
    mov rax, [rcx]
.pm_have_pv:
    mov [rbp - PM_PVAL], rax
    mov rdi, rax
    CSTRING rsi, "mkdir: path"
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .pm_fail
    mov [rbp - PM_POWN], rdx
    push rax
    sub rsp, 8
    mov rdi, [rbp - PM_PVAL]
    mov rsi, rdx
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "os.mkdir"
    mov esi, AUDIT_D3(AUDIT_T_OBJ, AUDIT_T_INT, AUDIT_T_DIRFD)
    movsxd rcx, dword [rbp - PM_MODE]
    movsxd r8, dword [rbp - PM_DFD]
    call audit_emit_typed       ; err: tested below after pop/cleanup
    mov rbx, rax
    add rsp, 8
    pop rax
    test rbx, rbx
    jns .pm_do_mkdir
    mov rdi, [rbp - PM_POWN]
    test rdi, rdi
    jz .pm_fail
    call obj_decref
    jmp .pm_fail
.pm_do_mkdir:
    mov edi, [rbp - PM_DFD]
    mov rsi, rax
    mov edx, [rbp - PM_MODE]
    call mkdirat
    mov ebx, eax
    test ebx, ebx
    js .pm_err
    mov rdi, [rbp - PM_POWN]
    test rdi, rdi
    jz .pm_no_own
    call obj_decref
.pm_no_own:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pm_err:
    mov rdi, [rbp - PM_PVAL]
    mov rsi, [rbp - PM_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.pm_argerr:
    SET_EXC exc_TypeError_type, "mkdir() takes 1 or 2 positional arguments"
.pm_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_mkdir

;; ============================================================================
;; pat_rename(src, dst, *, src_dir_fd=None, dst_dir_fd=None) -> None
;; pat_link(src, dst, *, src_dir_fd=None, dst_dir_fd=None, follow_symlinks=True)
;; Fails: 0
;; ============================================================================
PRN_ARGS  equ 8
PRN_NPOS  equ 16
PRN_KW    equ 24
PRN_ISLK  equ 32
PRN_SVAL  equ 40
PRN_DVAL  equ 48
PRN_SPTR  equ 56
PRN_SOWN  equ 64
PRN_DPTR  equ 72
PRN_DOWN  equ 80
PRN_SDFD  equ 88
PRN_DDFD  equ 96
PRN_FLW   equ 104
PRN_SWHO  equ 112
PRN_DWHO  equ 120
PRN_FRAME equ 128           ; + 2 pushes = 144, 16-aligned
DEF_FUNC_LOCAL pat_two_path_common, PRN_FRAME
    push rbx
    push r12
    mov [rbp - PRN_ARGS], rdi
    mov [rbp - PRN_ISLK], rdx
    mov [rbp - PRN_SWHO], rcx
    mov [rbp - PRN_DWHO], r8
    mov qword [rbp - PRN_SOWN], 0
    mov qword [rbp - PRN_DOWN], 0
    mov qword [rbp - PRN_SDFD], PAT_AT_FDCWD
    mov qword [rbp - PRN_DDFD], PAT_AT_FDCWD
    mov qword [rbp - PRN_FLW], 1

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PRN_NPOS], rax
    mov [rbp - PRN_KW], rdx

    ; src_dir_fd=
    mov rdi, [rbp - PRN_ARGS]
    mov rsi, [rbp - PRN_NPOS]
    mov rdx, [rbp - PRN_KW]
    CSTRING rcx, "src_dir_fd"
    call pat_find_kw
    test rax, rax
    jz .prn_no_sdfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .prn_fail
    mov [rbp - PRN_SDFD], rax
.prn_no_sdfd:
    ; dst_dir_fd=
    mov rdi, [rbp - PRN_ARGS]
    mov rsi, [rbp - PRN_NPOS]
    mov rdx, [rbp - PRN_KW]
    CSTRING rcx, "dst_dir_fd"
    call pat_find_kw
    test rax, rax
    jz .prn_no_ddfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .prn_fail
    mov [rbp - PRN_DDFD], rax
.prn_no_ddfd:
    ; follow_symlinks= (link only)
    cmp qword [rbp - PRN_ISLK], 0
    je .prn_paths
    mov rdi, [rbp - PRN_ARGS]
    mov rsi, [rbp - PRN_NPOS]
    mov rdx, [rbp - PRN_KW]
    CSTRING rcx, "follow_symlinks"
    call pat_find_kw
    test rax, rax
    jz .prn_paths
    mov rdi, rax
    call obj_is_true
    ERR_M1 .prn_fail
    mov [rbp - PRN_FLW], rax

.prn_paths:
    ; src (pos 0 or kw "src")
    mov rdi, [rbp - PRN_ARGS]
    mov rsi, [rbp - PRN_NPOS]
    mov rdx, [rbp - PRN_KW]
    CSTRING rcx, "src"
    call pat_find_kw
    test rax, rax
    jnz .prn_have_sv
    cmp qword [rbp - PRN_NPOS], 1
    jl .prn_argerr
    mov rcx, [rbp - PRN_ARGS]
    mov rax, [rcx]
.prn_have_sv:
    mov [rbp - PRN_SVAL], rax

    ; dst (pos 1 or kw "dst")
    mov rdi, [rbp - PRN_ARGS]
    mov rsi, [rbp - PRN_NPOS]
    mov rdx, [rbp - PRN_KW]
    CSTRING rcx, "dst"
    call pat_find_kw
    test rax, rax
    jnz .prn_have_dv
    cmp qword [rbp - PRN_NPOS], 2
    jl .prn_argerr
    mov rcx, [rbp - PRN_ARGS]
    mov rax, [rcx + 8]
.prn_have_dv:
    mov [rbp - PRN_DVAL], rax

    mov rdi, [rbp - PRN_SVAL]
    mov rsi, [rbp - PRN_SWHO]
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .prn_fail
    mov [rbp - PRN_SPTR], rax
    mov [rbp - PRN_SOWN], rdx

    mov rdi, [rbp - PRN_DVAL]
    mov rsi, [rbp - PRN_DWHO]
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .prn_fail_s
    mov [rbp - PRN_DPTR], rax
    mov [rbp - PRN_DOWN], rdx

    mov rdi, [rbp - PRN_SVAL]
    mov rsi, [rbp - PRN_SOWN]
    call audit_posix_path_val
    mov rbx, rax
    mov rdi, [rbp - PRN_DVAL]
    mov rsi, [rbp - PRN_DOWN]
    call audit_posix_path_val
    mov rcx, rax
    mov rdx, rbx
    cmp qword [rbp - PRN_ISLK], 0
    jne .prn_aud_link
    CSTRING rdi, "os.rename"
    jmp .prn_aud_go
.prn_aud_link:
    CSTRING rdi, "os.link"
.prn_aud_go:
    mov esi, AUDIT_D4(AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_DIRFD, AUDIT_T_DIRFD)
    movsxd r8, dword [rbp - PRN_SDFD]
    movsxd r9, dword [rbp - PRN_DDFD]
    call audit_emit_typed       ; err: tested below after cleanup
    test rax, rax
    jns .prn_do_sys
    mov rdi, [rbp - PRN_DOWN]
    test rdi, rdi
    jz .prn_fail_s
    call obj_decref
    jmp .prn_fail_s
.prn_do_sys:
    mov edi, [rbp - PRN_SDFD]
    mov rsi, [rbp - PRN_SPTR]
    mov edx, [rbp - PRN_DDFD]
    mov rcx, [rbp - PRN_DPTR]
    cmp qword [rbp - PRN_ISLK], 0
    jne .prn_do_link
    call renameat
    jmp .prn_done_sys
.prn_do_link:
    xor r8d, r8d
    cmp qword [rbp - PRN_FLW], 0
    je .prn_link_call
    mov r8d, PAT_AT_SYMLINK_FOLLOW
.prn_link_call:
    call linkat
.prn_done_sys:
    mov ebx, eax
    test ebx, ebx
    js .prn_err
    mov rdi, [rbp - PRN_DOWN]
    test rdi, rdi
    jz .prn_no_do
    call obj_decref
.prn_no_do:
    mov rdi, [rbp - PRN_SOWN]
    test rdi, rdi
    jz .prn_no_so
    call obj_decref
.prn_no_so:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.prn_err:
    mov rdi, [rbp - PRN_SVAL]
    mov rsi, [rbp - PRN_SOWN]
    mov rdx, [rbp - PRN_DVAL]
    mov rcx, [rbp - PRN_DOWN]
    call pat_ret_errno_owned2
    pop r12
    pop rbx
    leave
    ret
.prn_fail_s:
    mov rdi, [rbp - PRN_SOWN]
    test rdi, rdi
    jz .prn_fail
    call obj_decref
    jmp .prn_fail
.prn_argerr:
    cmp qword [rbp - PRN_ISLK], 0
    jne .prn_lk_miss
    CSTRING rdi, "rename"
    jmp .prn_miss_pos
.prn_lk_miss:
    CSTRING rdi, "link"
.prn_miss_pos:
    cmp qword [rbp - PRN_NPOS], 0
    je .prn_miss1
    CSTRING rsi, "dst"
    mov edx, 2
    call posix_set_missing      ; err: returns 0 with exc pending
    jmp .prn_fail
.prn_miss1:
    CSTRING rsi, "src"
    mov edx, 1
    call posix_set_missing      ; err: returns 0 with exc pending
.prn_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_two_path_common

;; pat_rename(rdi = args, rsi = nargs) -> None
DEF_FUNC_BARE_LOCAL pat_rename
    CSTRING rcx, "rename: src"
    CSTRING r8, "rename: dst"
    xor edx, edx
    jmp pat_two_path_common
END_FUNC pat_rename

;; pat_replace(rdi = args, rsi = nargs) -> None; rename(2) already replaces
DEF_FUNC_BARE_LOCAL pat_replace
    CSTRING rcx, "replace: src"
    CSTRING r8, "replace: dst"
    xor edx, edx
    jmp pat_two_path_common
END_FUNC pat_replace

;; pat_link(rdi = args, rsi = nargs) -> None
DEF_FUNC_BARE_LOCAL pat_link
    CSTRING rcx, "link: src"
    CSTRING r8, "link: dst"
    mov edx, 1
    jmp pat_two_path_common
END_FUNC pat_link

;; ============================================================================
;; pat_symlink(src, dst, target_is_directory=False, *, dir_fd=None) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL pat_symlink, PRN_FRAME
    push rbx
    push r12
    mov [rbp - PRN_ARGS], rdi
    mov qword [rbp - PRN_SOWN], 0
    mov qword [rbp - PRN_DOWN], 0
    mov qword [rbp - PRN_DDFD], PAT_AT_FDCWD

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PRN_NPOS], rax
    mov [rbp - PRN_KW], rdx

    mov rdi, [rbp - PRN_ARGS]
    mov rsi, [rbp - PRN_NPOS]
    mov rdx, [rbp - PRN_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .psym_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .psym_fail
    mov [rbp - PRN_DDFD], rax
.psym_no_dfd:
    mov rdi, [rbp - PRN_ARGS]
    mov rsi, [rbp - PRN_NPOS]
    mov rdx, [rbp - PRN_KW]
    CSTRING rcx, "src"
    call pat_find_kw
    test rax, rax
    jnz .psym_have_sv
    cmp qword [rbp - PRN_NPOS], 1
    jl .psym_argerr
    mov rcx, [rbp - PRN_ARGS]
    mov rax, [rcx]
.psym_have_sv:
    mov [rbp - PRN_SVAL], rax
    mov rdi, [rbp - PRN_ARGS]
    mov rsi, [rbp - PRN_NPOS]
    mov rdx, [rbp - PRN_KW]
    CSTRING rcx, "dst"
    call pat_find_kw
    test rax, rax
    jnz .psym_have_dv
    cmp qword [rbp - PRN_NPOS], 2
    jl .psym_argerr
    mov rcx, [rbp - PRN_ARGS]
    mov rax, [rcx + 8]
.psym_have_dv:
    mov [rbp - PRN_DVAL], rax

    mov rdi, [rbp - PRN_SVAL]
    CSTRING rsi, "symlink: src"
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .psym_fail
    mov [rbp - PRN_SPTR], rax
    mov [rbp - PRN_SOWN], rdx

    mov rdi, [rbp - PRN_DVAL]
    CSTRING rsi, "symlink: dst"
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .psym_fail_s
    mov [rbp - PRN_DPTR], rax
    mov [rbp - PRN_DOWN], rdx

    mov rdi, [rbp - PRN_SVAL]
    mov rsi, [rbp - PRN_SOWN]
    call audit_posix_path_val
    mov rbx, rax
    mov rdi, [rbp - PRN_DVAL]
    mov rsi, [rbp - PRN_DOWN]
    call audit_posix_path_val
    mov rcx, rax
    mov rdx, rbx
    CSTRING rdi, "os.symlink"
    mov esi, AUDIT_D3(AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_DIRFD)
    movsxd r8, dword [rbp - PRN_DDFD]
    call audit_emit_typed       ; err: tested below after cleanup
    test rax, rax
    jns .psym_do_sys
    mov rdi, [rbp - PRN_DOWN]
    test rdi, rdi
    jz .psym_fail_s
    call obj_decref
    jmp .psym_fail_s
.psym_do_sys:
    mov rdi, [rbp - PRN_SPTR]
    mov esi, [rbp - PRN_DDFD]
    mov rdx, [rbp - PRN_DPTR]
    call symlinkat
    mov ebx, eax
    test ebx, ebx
    js .psym_err
    mov rdi, [rbp - PRN_DOWN]
    test rdi, rdi
    jz .psym_no_do
    call obj_decref
.psym_no_do:
    mov rdi, [rbp - PRN_SOWN]
    test rdi, rdi
    jz .psym_no_so
    call obj_decref
.psym_no_so:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.psym_err:
    mov rdi, [rbp - PRN_SVAL]
    mov rsi, [rbp - PRN_SOWN]
    mov rdx, [rbp - PRN_DVAL]
    mov rcx, [rbp - PRN_DOWN]
    call pat_ret_errno_owned2
    pop r12
    pop rbx
    leave
    ret
.psym_fail_s:
    mov rdi, [rbp - PRN_SOWN]
    test rdi, rdi
    jz .psym_fail
    call obj_decref
    jmp .psym_fail
.psym_argerr:
    SET_EXC exc_TypeError_type, "symlink() takes at least 2 arguments"
.psym_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_symlink

;; ============================================================================
;; pat_readlink(path, *, dir_fd=None) -> str or bytes
;; Fails: 0
;; ============================================================================
PRL_ARGS  equ 8
PRL_NPOS  equ 16
PRL_KW    equ 24
PRL_PVAL  equ 32
PRL_PPTR  equ 40
PRL_POWN  equ 48
PRL_ISBY  equ 56
PRL_DFD   equ 64
PRL_BUF   equ 72
PRL_CAP   equ 80
PRL_FRAME equ 96            ; + 2 pushes = 112
DEF_FUNC_LOCAL pat_readlink, PRL_FRAME
    push rbx
    push r12
    mov [rbp - PRL_ARGS], rdi
    mov qword [rbp - PRL_POWN], 0
    mov qword [rbp - PRL_BUF], 0
    mov qword [rbp - PRL_DFD], PAT_AT_FDCWD

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PRL_NPOS], rax
    mov [rbp - PRL_KW], rdx

    mov rdi, [rbp - PRL_ARGS]
    mov rsi, [rbp - PRL_NPOS]
    mov rdx, [rbp - PRL_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .prl_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .prl_fail
    mov [rbp - PRL_DFD], rax
.prl_no_dfd:
    mov rdi, [rbp - PRL_ARGS]
    mov rsi, [rbp - PRL_NPOS]
    mov rdx, [rbp - PRL_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .prl_have_pv
    cmp qword [rbp - PRL_NPOS], 1
    jne .prl_argerr
    mov rcx, [rbp - PRL_ARGS]
    mov rax, [rcx]
.prl_have_pv:
    mov [rbp - PRL_PVAL], rax
    mov rdi, rax
    CSTRING rsi, "readlink: path"
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .prl_fail
    mov [rbp - PRL_PPTR], rax
    mov [rbp - PRL_POWN], rdx
    mov [rbp - PRL_ISBY], rcx

    mov qword [rbp - PRL_CAP], 1024
.prl_grow:
    mov rdi, [rbp - PRL_CAP]
    inc rdi                     ; room for NUL
    call ap_malloc
    test rax, rax
    jz .prl_fail_own
    mov [rbp - PRL_BUF], rax
    mov edi, [rbp - PRL_DFD]
    mov rsi, [rbp - PRL_PPTR]
    mov rdx, rax
    mov rcx, [rbp - PRL_CAP]
    call readlinkat
    test rax, rax
    js .prl_err
    cmp rax, [rbp - PRL_CAP]
    jl .prl_have
    ; Buffer full: double and retry
    mov rdi, [rbp - PRL_BUF]
    call ap_free
    mov qword [rbp - PRL_BUF], 0
    shl qword [rbp - PRL_CAP], 1
    jmp .prl_grow

.prl_have:
    mov r12, rax                ; length
    mov rcx, [rbp - PRL_BUF]
    mov byte [rcx + r12], 0
    cmp qword [rbp - PRL_ISBY], 0
    jne .prl_ret_bytes
    mov rdi, rcx
    xor esi, esi
    call posix_name_object
    mov rbx, rax
    jmp .prl_done
.prl_ret_bytes:
    mov rdi, r12
    call bytes_new
    mov rbx, rax
    test rbx, rbx
    jz .prl_done
    lea rdi, [rbx + PyBytesObject.data]
    mov rsi, [rbp - PRL_BUF]
    mov rcx, r12
    rep movsb
.prl_done:
    mov rdi, [rbp - PRL_BUF]
    call ap_free
    mov rdi, [rbp - PRL_POWN]
    test rdi, rdi
    jz .prl_no_own
    call obj_decref
.prl_no_own:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.prl_err:
    mov rdi, [rbp - PRL_BUF]
    call ap_free
    mov rdi, [rbp - PRL_PVAL]
    mov rsi, [rbp - PRL_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.prl_fail_own:
    mov rdi, [rbp - PRL_POWN]
    test rdi, rdi
    jz .prl_fail
    call obj_decref
    jmp .prl_fail
.prl_argerr:
    SET_EXC exc_TypeError_type, "readlink() takes 1 positional argument"
.prl_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_readlink

;; ============================================================================
;; pat_chmod(path, mode, *, dir_fd=None, follow_symlinks=True) -> None
;; Fails: 0
;; ============================================================================
PCH_ARGS  equ 8
PCH_NPOS  equ 16
PCH_KW    equ 24
PCH_PVAL  equ 32
PCH_POWN  equ 40
PCH_DFD   equ 48
PCH_FLW   equ 56
PCH_MODE  equ 64
PCH_UID   equ 72
PCH_GID   equ 80
PCH_EFF   equ 88
PCH_FRAME equ 96            ; + 2 pushes = 112
DEF_FUNC_LOCAL pat_chmod, PCH_FRAME
    push rbx
    push r12
    mov [rbp - PCH_ARGS], rdi
    mov qword [rbp - PCH_POWN], 0
    mov qword [rbp - PCH_DFD], PAT_AT_FDCWD
    mov qword [rbp - PCH_FLW], 1

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PCH_NPOS], rax
    mov [rbp - PCH_KW], rdx

    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .pch_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .pch_fail
    mov [rbp - PCH_DFD], rax
.pch_no_dfd:
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "follow_symlinks"
    call pat_find_kw
    test rax, rax
    jz .pch_no_flw
    mov rdi, rax
    call obj_is_true
    ERR_M1 .pch_fail
    mov [rbp - PCH_FLW], rax
.pch_no_flw:
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "mode"
    call pat_find_kw
    test rax, rax
    jnz .pch_have_mv
    cmp qword [rbp - PCH_NPOS], 2
    jl .pch_argerr
    mov rcx, [rbp - PCH_ARGS]
    mov rax, [rcx + 8]
.pch_have_mv:
    mov rdi, rax
    call posix_int_arg
    ERR_M1 .pch_fail
    mov [rbp - PCH_MODE], rax

    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .pch_have_pv
    cmp qword [rbp - PCH_NPOS], 1
    jl .pch_argerr
    mov rcx, [rbp - PCH_ARGS]
    mov rax, [rcx]
.pch_have_pv:
    mov [rbp - PCH_PVAL], rax
    mov rdi, rax
    call pat_is_int
    test eax, eax
    jz .pch_path
    cmp qword [rbp - PCH_DFD], PAT_AT_FDCWD
    jne .pch_fd_cant
    cmp qword [rbp - PCH_FLW], 0
    je .pch_fd_cant
    mov rdi, [rbp - PCH_PVAL]
    call posix_path_fd_arg
    ERR_M1 .pch_fail
    mov rbx, rax
    CSTRING rdi, "os.chmod"
    mov esi, AUDIT_D3(AUDIT_T_INT, AUDIT_T_INT, AUDIT_T_INT)
    movsxd rdx, ebx
    movsxd rcx, dword [rbp - PCH_MODE]
    mov r8, -1
    call audit_emit_typed
    ERR_M1 .pch_fail
    mov edi, ebx
    mov esi, [rbp - PCH_MODE]
    call fchmod
    test eax, eax
    js .pch_err
    jmp .pch_ok

.pch_path:
    cmp qword [rbp - PCH_FLW], 0
    je .pch_nofollow
    mov rdi, [rbp - PCH_PVAL]
    CSTRING rsi, "chmod: path"
    mov edx, PAT_KIND_FD
    call posix_path_arg
    ERR_NULL .pch_fail
    mov [rbp - PCH_POWN], rdx
    push rax
    sub rsp, 8
    mov rdi, [rbp - PCH_PVAL]
    mov rsi, rdx
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "os.chmod"
    mov esi, AUDIT_D3(AUDIT_T_OBJ, AUDIT_T_INT, AUDIT_T_DIRFD)
    movsxd rcx, dword [rbp - PCH_MODE]
    movsxd r8, dword [rbp - PCH_DFD]
    call audit_emit_typed       ; err: tested below after pop/cleanup
    mov rbx, rax
    add rsp, 8
    pop rax
    test rbx, rbx
    jns .pch_do_at
    mov rdi, [rbp - PCH_POWN]
    test rdi, rdi
    jz .pch_fail
    call obj_decref
    jmp .pch_fail
.pch_do_at:
    mov edi, [rbp - PCH_DFD]
    mov rsi, rax
    mov edx, [rbp - PCH_MODE]
    xor ecx, ecx
    call fchmodat
    mov ebx, eax
    test ebx, ebx
    js .pch_err
    mov rdi, [rbp - PCH_POWN]
    test rdi, rdi
    jz .pch_ok
    call obj_decref
.pch_ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pch_err:
    mov rdi, [rbp - PCH_PVAL]
    mov rsi, [rbp - PCH_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.pch_nofollow:
    SET_EXC exc_NotImplementedError_type, "chmod: follow_symlinks unavailable on this platform"
    jmp .pch_fail
.pch_fd_cant:
    SET_EXC exc_ValueError_type, "chmod: cannot specify dir_fd or follow_symlinks=False with fd"
    jmp .pch_fail
.pch_argerr:
    SET_EXC exc_TypeError_type, "chmod() takes 2 positional arguments"
.pch_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_chmod

;; ============================================================================
;; pat_chown(path, uid, gid, *, dir_fd=None, follow_symlinks=True) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL pat_chown, PCH_FRAME
    push rbx
    push r12
    mov [rbp - PCH_ARGS], rdi
    mov qword [rbp - PCH_POWN], 0
    mov qword [rbp - PCH_DFD], PAT_AT_FDCWD
    mov qword [rbp - PCH_FLW], 1

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PCH_NPOS], rax
    mov [rbp - PCH_KW], rdx

    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .pcw_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .pcw_fail
    mov [rbp - PCH_DFD], rax
.pcw_no_dfd:
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "follow_symlinks"
    call pat_find_kw
    test rax, rax
    jz .pcw_no_flw
    mov rdi, rax
    call obj_is_true
    ERR_M1 .pcw_fail
    mov [rbp - PCH_FLW], rax
.pcw_no_flw:
    ; uid (pos 1 or kw "uid")
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "uid"
    call pat_find_kw
    test rax, rax
    jnz .pcw_have_u
    cmp qword [rbp - PCH_NPOS], 2
    jl .pcw_argerr
    mov rcx, [rbp - PCH_ARGS]
    mov rax, [rcx + 8]
.pcw_have_u:
    mov rdi, rax
    ID_ARG "uid", .pcw_fail
    mov [rbp - PCH_UID], rax

    ; gid (pos 2 or kw "gid")
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "gid"
    call pat_find_kw
    test rax, rax
    jnz .pcw_have_g
    cmp qword [rbp - PCH_NPOS], 3
    jl .pcw_argerr
    mov rcx, [rbp - PCH_ARGS]
    mov rax, [rcx + 16]
.pcw_have_g:
    mov rdi, rax
    ID_ARG "gid", .pcw_fail
    mov [rbp - PCH_GID], rax

    ; path (pos 0 or kw "path")
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .pcw_have_p
    cmp qword [rbp - PCH_NPOS], 1
    jl .pcw_argerr
    mov rcx, [rbp - PCH_ARGS]
    mov rax, [rcx]
.pcw_have_p:
    mov [rbp - PCH_PVAL], rax
    mov rdi, rax
    call pat_is_int
    test eax, eax
    jz .pcw_path
    cmp qword [rbp - PCH_DFD], PAT_AT_FDCWD
    jne .pcw_fd_cant
    cmp qword [rbp - PCH_FLW], 0
    je .pcw_fd_cant
    mov rdi, [rbp - PCH_PVAL]
    call posix_path_fd_arg
    ERR_M1 .pcw_fail
    mov rbx, rax
    CSTRING rdi, "os.chown"
    mov esi, AUDIT_D4(AUDIT_T_INT, AUDIT_T_INT, AUDIT_T_INT, AUDIT_T_INT)
    movsxd rdx, ebx
    mov ecx, [rbp - PCH_UID]    ; zero-extend uint32 ("I")
    mov r8d, [rbp - PCH_GID]    ; zero-extend uint32 ("I")
    mov r9, -1
    call audit_emit_typed
    ERR_M1 .pcw_fail
    mov edi, ebx
    mov esi, [rbp - PCH_UID]
    mov edx, [rbp - PCH_GID]
    call fchown
    test eax, eax
    js .pcw_err
    jmp .pcw_ok

.pcw_path:
    mov rdi, [rbp - PCH_PVAL]
    CSTRING rsi, "chown: path"
    mov edx, PAT_KIND_FD
    call posix_path_arg
    ERR_NULL .pcw_fail
    mov [rbp - PCH_POWN], rdx
    push rax
    sub rsp, 8
    mov rdi, [rbp - PCH_PVAL]
    mov rsi, rdx
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "os.chown"
    mov esi, AUDIT_D4(AUDIT_T_OBJ, AUDIT_T_INT, AUDIT_T_INT, AUDIT_T_DIRFD)
    mov ecx, [rbp - PCH_UID]    ; zero-extend uint32 ("I")
    mov r8d, [rbp - PCH_GID]    ; zero-extend uint32 ("I")
    movsxd r9, dword [rbp - PCH_DFD]
    call audit_emit_typed       ; err: tested below after pop/cleanup
    mov rbx, rax
    add rsp, 8
    pop rax
    test rbx, rbx
    jns .pcw_do_at
    mov rdi, [rbp - PCH_POWN]
    test rdi, rdi
    jz .pcw_fail
    call obj_decref
    jmp .pcw_fail
.pcw_do_at:
    mov edi, [rbp - PCH_DFD]
    mov rsi, rax
    mov edx, [rbp - PCH_UID]
    mov ecx, [rbp - PCH_GID]
    xor r8d, r8d
    cmp qword [rbp - PCH_FLW], 0
    jne .pcw_at
    mov r8d, PAT_AT_SYMLINK_NOFOLLOW
.pcw_at:
    call fchownat
    mov ebx, eax
    test ebx, ebx
    js .pcw_err
    mov rdi, [rbp - PCH_POWN]
    test rdi, rdi
    jz .pcw_ok
    call obj_decref
.pcw_ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pcw_err:
    mov rdi, [rbp - PCH_PVAL]
    mov rsi, [rbp - PCH_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.pcw_fd_cant:
    SET_EXC exc_ValueError_type, "chown: cannot specify dir_fd or follow_symlinks=False with fd"
    jmp .pcw_fail
.pcw_argerr:
    CSTRING rdi, "chown"
    cmp qword [rbp - PCH_NPOS], 0
    je .pcw_m1
    cmp qword [rbp - PCH_NPOS], 1
    je .pcw_m2
    CSTRING rsi, "gid"
    mov edx, 3
    call posix_set_missing      ; err: returns 0 with exc pending
    jmp .pcw_fail
.pcw_m2:
    CSTRING rsi, "uid"
    mov edx, 2
    call posix_set_missing      ; err: returns 0 with exc pending
    jmp .pcw_fail
.pcw_m1:
    CSTRING rsi, "path"
    mov edx, 1
    call posix_set_missing      ; err: returns 0 with exc pending
.pcw_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_chown

;; ============================================================================
;; pat_access(path, mode, *, dir_fd=None, effective_ids=False, follow_symlinks=True) -> bool
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL pat_access, PCH_FRAME
    push rbx
    push r12
    mov [rbp - PCH_ARGS], rdi
    mov qword [rbp - PCH_POWN], 0
    mov qword [rbp - PCH_DFD], PAT_AT_FDCWD
    mov qword [rbp - PCH_FLW], 1
    mov qword [rbp - PCH_EFF], 0

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PCH_NPOS], rax
    mov [rbp - PCH_KW], rdx

    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .pac_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .pac_fail
    mov [rbp - PCH_DFD], rax
.pac_no_dfd:
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "effective_ids"
    call pat_find_kw
    test rax, rax
    jz .pac_no_eff
    mov rdi, rax
    call obj_is_true
    ERR_M1 .pac_fail
    mov [rbp - PCH_EFF], rax
.pac_no_eff:
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "follow_symlinks"
    call pat_find_kw
    test rax, rax
    jz .pac_no_flw
    mov rdi, rax
    call obj_is_true
    ERR_M1 .pac_fail
    mov [rbp - PCH_FLW], rax
.pac_no_flw:
    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "mode"
    call pat_find_kw
    test rax, rax
    jnz .pac_have_m
    cmp qword [rbp - PCH_NPOS], 2
    jl .pac_argerr
    mov rcx, [rbp - PCH_ARGS]
    mov rax, [rcx + 8]
.pac_have_m:
    mov rdi, rax
    call posix_int_arg
    ERR_M1 .pac_fail
    mov [rbp - PCH_MODE], rax

    mov rdi, [rbp - PCH_ARGS]
    mov rsi, [rbp - PCH_NPOS]
    mov rdx, [rbp - PCH_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .pac_have_p
    cmp qword [rbp - PCH_NPOS], 1
    jl .pac_argerr
    mov rcx, [rbp - PCH_ARGS]
    mov rax, [rcx]
.pac_have_p:
    mov rdi, rax
    CSTRING rsi, "access: path"
    mov edx, PAT_KIND_PLAIN
    call posix_path_arg
    ERR_NULL .pac_fail
    mov [rbp - PCH_POWN], rdx
    mov edi, [rbp - PCH_DFD]
    mov rsi, rax
    mov edx, [rbp - PCH_MODE]
    xor ecx, ecx
    cmp qword [rbp - PCH_EFF], 0
    je .pac_chk_flw
    or ecx, PAT_AT_EACCESS
.pac_chk_flw:
    cmp qword [rbp - PCH_FLW], 0
    jne .pac_call
    or ecx, PAT_AT_SYMLINK_NOFOLLOW
.pac_call:
    call faccessat
    mov ebx, eax
    mov rdi, [rbp - PCH_POWN]
    test rdi, rdi
    jz .pac_no_own
    call obj_decref
.pac_no_own:
    test ebx, ebx
    jnz .pac_false
    lea rax, [rel bool_true]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pac_false:
    lea rax, [rel bool_false]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pac_argerr:
    SET_EXC exc_TypeError_type, "access() takes 2 positional arguments"
.pac_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_access

;; ============================================================================
;; pat_utime(path, times=None, *, ns=None, dir_fd=None, follow_symlinks=True) -> None
;; Fails: 0
;; ============================================================================
;; Helper: pat_parse_ts_pair(rdi = 2-tuple/list Value, esi = is_ns, rdx = timespec[2]*) -> 0/-1
;; Fails: -1
PTP_ISNS  equ 8
PTP_OUT   equ 16
PTP_SEQ   equ 24
PTP_IDX   equ 32
PTP_SEC   equ 56
PTP_NSEC  equ 64
PTP_FRAME equ 64            ; + 2 pushes
DEF_FUNC_LOCAL pat_parse_ts_pair, PTP_FRAME
    push rbx
    push r12
    mov [rbp - PTP_ISNS], rsi
    mov [rbp - PTP_OUT], rdx
    V_TEST_PTR rdi, rax
    ja .ptp_bad
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    jne .ptp_bad
.ptp_seq_ok:
    cmp qword [rdi + PyTupleObject.ob_size], 2
    jne .ptp_bad
    mov [rbp - PTP_SEQ], rdi
    mov qword [rbp - PTP_IDX], 0
.ptp_loop:
    mov r12, [rbp - PTP_IDX]
    cmp r12, 2
    jge .ptp_ok
    mov rax, [rbp - PTP_SEQ]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rbx, [rax + r12*8]
    cmp qword [rbp - PTP_ISNS], 0
    je .ptp_sec
    ; divmod(ns, 10**9), whatever ns is
    mov rdi, rbx
    mov rsi, V_INT(1000000000)
    mov edx, NB_DIVMOD
    call obj_binary_op
    ERR_NULL .ptp_fail
    mov rbx, rax                ; owned
    V_TEST_PTR rax, rcx
    ja .ptp_bad_pair
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, tuple_type
    jne .ptp_bad_pair
    cmp qword [rax + PyTupleObject.ob_size], 2
    jne .ptp_bad_pair
    mov rdi, [rax + PyTupleObject.ob_item]
    mov rdi, [rdi]
    CSTRING rsi, "timestamp out of range for platform time_t"
    call tm_seconds_int
    ERR_M1 .ptp_drop_pair
    mov [rbp - PTP_SEC], rax
    mov rdi, [rbx + PyTupleObject.ob_item]
    mov rdi, [rdi + 8]
    call posix_off_arg
    ERR_M1 .ptp_drop_pair
    mov [rbp - PTP_NSEC], rax
    mov rdi, rbx
    call obj_decref
    mov rax, [rbp - PTP_SEC]
    mov rdx, [rbp - PTP_NSEC]
    jmp .ptp_store
.ptp_bad_pair:
    mov rax, [rbp - PTP_SEQ]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdx, [rax + r12*8]
    mov rcx, rbx
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%T.__divmod__() must return a 2-tuple, not %T"
    call exc_format
.ptp_drop_pair:
    DECREF_V rbx, rax
    jmp .ptp_fail
.ptp_sec:
    ; A float goes down to the nanosecond; anything else is whole seconds.
    mov rdi, rbx
    call int_is_integer
    test eax, eax
    jnz .ptp_whole
    mov rdi, rbx
    call float_binop_accepts
    test eax, eax
    jz .ptp_whole
    mov rdi, rbx
    call float_to_f64
    ucomisd xmm0, xmm0
    jp .ptp_nan
    roundsd xmm1, xmm0, 3       ; toward zero
    cvttsd2si rax, xmm1         ; tv_sec
    mov rcx, 0x8000000000000000
    cmp rax, rcx
    je .ptp_range
    subsd xmm0, xmm1
    mulsd xmm0, [rel pat_1e9]
    roundsd xmm0, xmm0, 1       ; down
    cvttsd2si rdx, xmm0         ; tv_nsec
    test rdx, rdx
    jns .ptp_not_before
    dec rax
    add rdx, 1000000000
.ptp_not_before:
    cmp rdx, 1000000000
    jl .ptp_store
    inc rax
    sub rdx, 1000000000
    jmp .ptp_store
.ptp_whole:
    mov rdi, rbx
    CSTRING rsi, "timestamp out of range for platform time_t"
    call tm_seconds_int
    ERR_M1 .ptp_fail
    xor edx, edx
.ptp_store:
    mov rcx, [rbp - PTP_OUT]
    shl r12, 4                  ; * 16
    mov [rcx + r12], rax
    mov [rcx + r12 + 8], rdx
    inc qword [rbp - PTP_IDX]
    jmp .ptp_loop
.ptp_ok:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.ptp_nan:
    SET_EXC exc_ValueError_type, "Invalid value NaN (not a number)"
    jmp .ptp_fail
.ptp_range:
    SET_EXC exc_OverflowError_type, "timestamp out of range for platform time_t"
    jmp .ptp_fail
.ptp_bad:
    cmp qword [rbp - PTP_ISNS], 0
    jne .ptp_bad_ns
    FAIL exc_TypeError_type, "utime: 'times' must be either a tuple of two ints or None", .ptp_fail
.ptp_bad_ns:
    SET_EXC exc_TypeError_type, "utime: 'ns' must be a tuple of two ints"
.ptp_fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_parse_ts_pair

;; pat_utime(path, times=None, *, ns=None, dir_fd=None, follow_symlinks=True) -> None
;; Fails: 0
PUT_ARGS  equ 8
PUT_NPOS  equ 16
PUT_KW    equ 24
PUT_PVAL  equ 32
PUT_POWN  equ 40
PUT_DFD   equ 48
PUT_FLW   equ 56
PUT_TV    equ 64            ; times Value or 0
PUT_NSV   equ 72            ; ns Value or 0
PUT_TSP   equ 80            ; timespec* or NULL
PUT_TS    equ 112           ; struct timespec[2] (32 bytes)
PUT_FRAME equ 128           ; + 2 pushes = 144
DEF_FUNC_LOCAL pat_utime, PUT_FRAME
    push rbx
    push r12
    mov [rbp - PUT_ARGS], rdi
    mov qword [rbp - PUT_POWN], 0
    mov qword [rbp - PUT_DFD], PAT_AT_FDCWD
    mov qword [rbp - PUT_FLW], 1
    mov qword [rbp - PUT_TV], 0
    mov qword [rbp - PUT_NSV], 0
    mov qword [rbp - PUT_TSP], 0

    mov rdi, rsi
    call pat_take_kw
    mov [rbp - PUT_NPOS], rax
    mov [rbp - PUT_KW], rdx

    ; dir_fd=
    mov rdi, [rbp - PUT_ARGS]
    mov rsi, [rbp - PUT_NPOS]
    mov rdx, [rbp - PUT_KW]
    CSTRING rcx, "dir_fd"
    call pat_find_kw
    test rax, rax
    jz .put_no_dfd
    mov rdi, rax
    call pat_dirfd_arg          ; err: rdx == -1 checked below
    test rdx, rdx
    jnz .put_fail
    mov [rbp - PUT_DFD], rax
.put_no_dfd:
    ; follow_symlinks=
    mov rdi, [rbp - PUT_ARGS]
    mov rsi, [rbp - PUT_NPOS]
    mov rdx, [rbp - PUT_KW]
    CSTRING rcx, "follow_symlinks"
    call pat_find_kw
    test rax, rax
    jz .put_no_flw
    mov rdi, rax
    call obj_is_true
    ERR_M1 .put_fail
    mov [rbp - PUT_FLW], rax
.put_no_flw:
    ; ns=
    mov rdi, [rbp - PUT_ARGS]
    mov rsi, [rbp - PUT_NPOS]
    mov rdx, [rbp - PUT_KW]
    CSTRING rcx, "ns"
    call pat_find_kw
    test rax, rax
    jz .put_no_ns
    mov [rbp - PUT_NSV], rax
.put_no_ns:
    ; times (pos 1 or kw "times")
    mov rdi, [rbp - PUT_ARGS]
    mov rsi, [rbp - PUT_NPOS]
    mov rdx, [rbp - PUT_KW]
    CSTRING rcx, "times"
    call pat_find_kw
    test rax, rax
    jnz .put_chk_tv
    cmp qword [rbp - PUT_NPOS], 2
    jl .put_no_tv
    mov rcx, [rbp - PUT_ARGS]
    mov rax, [rcx + 8]
.put_chk_tv:
    LOAD_NONE rcx
    cmp rax, rcx
    je .put_no_tv
    mov [rbp - PUT_TV], rax
.put_no_tv:

    ; Cannot specify both times and ns
    cmp qword [rbp - PUT_TV], 0
    je .put_only_ns
    cmp qword [rbp - PUT_NSV], 0
    jne .put_both_err
    mov rdi, [rbp - PUT_TV]
    xor esi, esi
    lea rdx, [rbp - PUT_TS]
    call pat_parse_ts_pair
    ERR_M1 .put_fail
    lea rax, [rbp - PUT_TS]
    mov [rbp - PUT_TSP], rax
    jmp .put_get_path
.put_only_ns:
    cmp qword [rbp - PUT_NSV], 0
    je .put_get_path
    mov rdi, [rbp - PUT_NSV]
    mov esi, 1
    lea rdx, [rbp - PUT_TS]
    call pat_parse_ts_pair
    ERR_M1 .put_fail
    lea rax, [rbp - PUT_TS]
    mov [rbp - PUT_TSP], rax

.put_get_path:
    mov rdi, [rbp - PUT_ARGS]
    mov rsi, [rbp - PUT_NPOS]
    mov rdx, [rbp - PUT_KW]
    CSTRING rcx, "path"
    call pat_find_kw
    test rax, rax
    jnz .put_have_p
    cmp qword [rbp - PUT_NPOS], 1
    jl .put_argerr
    mov rcx, [rbp - PUT_ARGS]
    mov rax, [rcx]
.put_have_p:
    mov [rbp - PUT_PVAL], rax
    mov rdi, rax
    call pat_is_int
    test eax, eax
    jz .put_path
    cmp qword [rbp - PUT_DFD], PAT_AT_FDCWD
    jne .put_fd_cant
    cmp qword [rbp - PUT_FLW], 0
    je .put_fd_cant
    mov rdi, [rbp - PUT_PVAL]
    call posix_path_fd_arg
    ERR_M1 .put_fail
    mov rbx, rax
    CSTRING rdi, "os.utime"
    mov esi, AUDIT_D4(AUDIT_T_INT, AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_INT)
    movsxd rdx, ebx
    mov rcx, [rbp - PUT_TV]
    test rcx, rcx
    jnz .put_fa_tv
    LOAD_NONE rcx
.put_fa_tv:
    mov r8, [rbp - PUT_NSV]
    test r8, r8
    jnz .put_fa_ns
    LOAD_NONE r8
.put_fa_ns:
    mov r9, -1
    call audit_emit_typed
    ERR_M1 .put_fail
    mov edi, ebx
    mov rsi, [rbp - PUT_TSP]
    call futimens
    test eax, eax
    js .put_err
    jmp .put_ok

.put_path:
    mov rdi, [rbp - PUT_PVAL]
    CSTRING rsi, "utime: path"
    mov edx, PAT_KIND_FD
    call posix_path_arg
    ERR_NULL .put_fail
    mov [rbp - PUT_POWN], rdx
    push rax
    sub rsp, 8
    mov rdi, [rbp - PUT_PVAL]
    mov rsi, rdx
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "os.utime"
    mov esi, AUDIT_D4(AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_DIRFD)
    mov rcx, [rbp - PUT_TV]
    test rcx, rcx
    jnz .put_pa_tv
    LOAD_NONE rcx
.put_pa_tv:
    mov r8, [rbp - PUT_NSV]
    test r8, r8
    jnz .put_pa_ns
    LOAD_NONE r8
.put_pa_ns:
    movsxd r9, dword [rbp - PUT_DFD]
    call audit_emit_typed       ; err: tested below after pop/cleanup
    mov rbx, rax
    add rsp, 8
    pop rax
    test rbx, rbx
    jns .put_do_at
    mov rdi, [rbp - PUT_POWN]
    test rdi, rdi
    jz .put_fail
    call obj_decref
    jmp .put_fail
.put_do_at:
    mov edi, [rbp - PUT_DFD]
    mov rsi, rax
    mov rdx, [rbp - PUT_TSP]
    xor ecx, ecx
    cmp qword [rbp - PUT_FLW], 0
    jne .put_at
    mov ecx, PAT_AT_SYMLINK_NOFOLLOW
.put_at:
    call utimensat
    mov ebx, eax
    test ebx, ebx
    js .put_err
    mov rdi, [rbp - PUT_POWN]
    test rdi, rdi
    jz .put_ok
    call obj_decref
.put_ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.put_err:
    call __errno_location
    mov ebx, [rax]
    mov rdi, [rbp - PUT_POWN]
    test rdi, rdi
    jz .put_err_set
    call obj_decref
.put_err_set:
    mov edi, ebx
    xor esi, esi
    call set_oserror
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.put_both_err:
    SET_EXC exc_ValueError_type, "utime: you may specify either 'times' or 'ns' but not both"
    jmp .put_fail
.put_fd_cant:
    SET_EXC exc_ValueError_type, "utime: cannot specify dir_fd or follow_symlinks=False with fd"
    jmp .put_fail
.put_argerr:
    SET_EXC exc_TypeError_type, "utime() missing required argument 'path'"
.put_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_utime

;; ============================================================================
;; pat_listdir(path='.') -> list of str/bytes
;; Handles int fd via dup + lseek(0) + getdents64; delegates path to posix_listdir.
;; Fails: 0
;; ============================================================================
PLD_FD    equ 8
PLD_BUF   equ 16
PLD_LIST  equ 24
PLD_N     equ 32
PLD_OFF   equ 40
PLD_PVAL  equ 48
PLD_FRAME equ 64            ; + 2 pushes = 80
DEF_FUNC_LOCAL pat_listdir, PLD_FRAME
    push rbx
    push r12
    test rsi, rsi
    jz .pld_delegate
    mov rax, [rdi]
    push rdi
    push rsi
    mov rdi, rax
    call pat_is_int
    pop rsi
    pop rdi
    test eax, eax
    jz .pld_delegate

    ; Integer fd path
    mov qword [rbp - PLD_FD], -1
    mov qword [rbp - PLD_BUF], 0
    mov qword [rbp - PLD_LIST], 0
    mov rax, [rdi]
    mov [rbp - PLD_PVAL], rax
    mov rdi, rax
    call posix_path_fd_arg
    ERR_M1 .pld_fail
    mov rbx, rax
    CSTRING rdi, "os.listdir"
    mov esi, AUDIT_D1(AUDIT_T_INT)
    mov rdx, rbx
    call audit_emit_typed
    ERR_M1 .pld_fail
    mov rdi, rbx
    call sys_dup
    cmp rax, -4095
    jae .pld_syserr
    mov [rbp - PLD_FD], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx                ; SEEK_SET = 0
    call sys_lseek

    mov edi, PAT_BUFSZ
    call ap_malloc
    test rax, rax
    jz .pld_fail
    mov [rbp - PLD_BUF], rax

    xor edi, edi
    call list_new
    test rax, rax
    jz .pld_fail
    mov [rbp - PLD_LIST], rax

.pld_refill:
    mov rdi, [rbp - PLD_FD]
    mov rsi, [rbp - PLD_BUF]
    mov edx, PAT_BUFSZ
    call sys_getdents64
    cmp rax, -4095
    jae .pld_syserr
    test rax, rax
    jz .pld_done
    mov [rbp - PLD_N], rax
    mov qword [rbp - PLD_OFF], 0
.pld_rec:
    mov rax, [rbp - PLD_OFF]
    cmp rax, [rbp - PLD_N]
    jge .pld_refill
    mov rbx, [rbp - PLD_BUF]
    add rbx, rax
    movzx r12d, word [rbx + LinuxDirent64.d_reclen]
    lea rdi, [rbx + LinuxDirent64.d_name]
    cmp byte [rdi], '.'
    jne .pld_keep
    cmp byte [rdi + 1], 0
    je .pld_next
    cmp byte [rdi + 1], '.'
    jne .pld_keep
    cmp byte [rdi + 2], 0
    je .pld_next
.pld_keep:
    xor esi, esi
    call posix_name_object
    test rax, rax
    jz .pld_fail
    push rax
    push rax
    mov rdi, [rbp - PLD_LIST]
    mov rsi, rax
    call list_append            ; err: OOM-only on plain list
    pop rdi
    pop rax
    call obj_decref
.pld_next:
    add [rbp - PLD_OFF], r12
    jmp .pld_rec

.pld_done:
    mov rdi, [rbp - PLD_FD]
    call sys_close
    mov rdi, [rbp - PLD_BUF]
    call ap_free
    mov rax, [rbp - PLD_LIST]
    pop r12
    pop rbx
    leave
    ret
.pld_syserr:
    neg rax
    mov rdi, rax
    mov rsi, [rbp - PLD_PVAL]
    call set_oserror
.pld_fail:
    mov rdi, [rbp - PLD_FD]
    cmp rdi, -1
    je .pld_f1
    call sys_close
.pld_f1:
    mov rdi, [rbp - PLD_BUF]
    test rdi, rdi
    jz .pld_f2
    call ap_free
.pld_f2:
    mov rdi, [rbp - PLD_LIST]
    test rdi, rdi
    jz .pld_f3
    call obj_decref
.pld_f3:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
.pld_delegate:
    pop r12
    pop rbx
    leave
    jmp posix_listdir
END_FUNC pat_listdir

;; ============================================================================
;; pat_chdir(path) -> None (supports int fd via fchdir)
;; Fails: 0
;; ============================================================================
PCD_PVAL  equ 8
PCD_POWN  equ 16
PCD_FRAME equ 32
DEF_FUNC_LOCAL pat_chdir, PCD_FRAME
    push rbx
    push r12
    mov qword [rbp - PCD_POWN], 0
    cmp rsi, 1
    jne .pcd_argerr
    mov rax, [rdi]
    mov [rbp - PCD_PVAL], rax
    mov rdi, rax
    call pat_is_int
    test eax, eax
    jz .pcd_path
    mov rdi, [rbp - PCD_PVAL]
    call posix_path_fd_arg
    ERR_M1 .pcd_fail
    mov rbx, rax
    CSTRING rdi, "os.chdir"
    mov esi, AUDIT_D1(AUDIT_T_INT)
    movsxd rdx, ebx
    call audit_emit_typed
    ERR_M1 .pcd_fail
    mov edi, ebx
    call fchdir
    test eax, eax
    js .pcd_err
    jmp .pcd_ok
.pcd_path:
    mov rdi, [rbp - PCD_PVAL]
    CSTRING rsi, "chdir: path"
    mov edx, PAT_KIND_FD
    call posix_path_arg
    ERR_NULL .pcd_fail
    mov [rbp - PCD_POWN], rdx
    push rax
    sub rsp, 8
    mov rdi, [rbp - PCD_PVAL]
    mov rsi, rdx
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "os.chdir"
    mov esi, AUDIT_D1(AUDIT_T_OBJ)
    call audit_emit_typed       ; err: tested below after pop/cleanup
    mov rbx, rax
    add rsp, 8
    pop rax
    test rbx, rbx
    jns .pcd_do_chdir
    mov rdi, [rbp - PCD_POWN]
    test rdi, rdi
    jz .pcd_fail
    call obj_decref
    jmp .pcd_fail
.pcd_do_chdir:
    mov rdi, rax
    call chdir
    mov ebx, eax
    test ebx, ebx
    js .pcd_err
    mov rdi, [rbp - PCD_POWN]
    test rdi, rdi
    jz .pcd_ok
    call obj_decref
.pcd_ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.pcd_err:
    mov rdi, [rbp - PCD_PVAL]
    mov rsi, [rbp - PCD_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.pcd_argerr:
    CSTRING rdi, "chdir"
    CSTRING rsi, "path"
    mov edx, 1
    call posix_set_missing      ; err: returns 0 with exc pending
.pcd_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_chdir

;; ============================================================================
;; pat_truncate(path, length) -> None (supports int fd via ftruncate)
;; Fails: 0
;; ============================================================================
PTR_PVAL  equ 8
PTR_POWN  equ 16
PTR_LEN   equ 24
PTR_FRAME equ 32
DEF_FUNC_LOCAL pat_truncate, PTR_FRAME
    push rbx
    push r12
    mov qword [rbp - PTR_POWN], 0
    cmp rsi, 2
    jne .ptr_argerr
    mov rbx, rdi
    mov rax, [rbx]
    mov [rbp - PTR_PVAL], rax
    mov rdi, [rbx + 8]
    call posix_off_arg
    ERR_M1 .ptr_fail
    mov [rbp - PTR_LEN], rax
    mov rdi, [rbp - PTR_PVAL]
    call pat_is_int
    test eax, eax
    jz .ptr_path
    mov rdi, [rbp - PTR_PVAL]
    call posix_path_fd_arg
    ERR_M1 .ptr_fail
    mov rbx, rax
    CSTRING rdi, "os.truncate"
    mov esi, AUDIT_D2(AUDIT_T_INT, AUDIT_T_INT)
    movsxd rdx, ebx
    mov rcx, [rbp - PTR_LEN]
    call audit_emit_typed
    ERR_M1 .ptr_fail
    mov edi, ebx
    mov rsi, [rbp - PTR_LEN]
    call ftruncate
    test eax, eax
    js .ptr_err
    jmp .ptr_ok
.ptr_path:
    mov rdi, [rbp - PTR_PVAL]
    CSTRING rsi, "truncate: path"
    mov edx, PAT_KIND_FD
    call posix_path_arg
    ERR_NULL .ptr_fail
    mov [rbp - PTR_POWN], rdx
    push rax
    sub rsp, 8
    mov rdi, [rbp - PTR_PVAL]
    mov rsi, rdx
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "os.truncate"
    mov esi, AUDIT_D2(AUDIT_T_OBJ, AUDIT_T_INT)
    mov rcx, [rbp - PTR_LEN]
    call audit_emit_typed       ; err: tested below after pop/cleanup
    mov rbx, rax
    add rsp, 8
    pop rax
    test rbx, rbx
    jns .ptr_do_trunc
    mov rdi, [rbp - PTR_POWN]
    test rdi, rdi
    jz .ptr_fail
    call obj_decref
    jmp .ptr_fail
.ptr_do_trunc:
    mov rdi, rax
    mov rsi, [rbp - PTR_LEN]
    call truncate
    mov ebx, eax
    test ebx, ebx
    js .ptr_err
    mov rdi, [rbp - PTR_POWN]
    test rdi, rdi
    jz .ptr_ok
    call obj_decref
.ptr_ok:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.ptr_err:
    mov rdi, [rbp - PTR_PVAL]
    mov rsi, [rbp - PTR_POWN]
    call pat_ret_errno_owned
    pop r12
    pop rbx
    leave
    ret
.ptr_argerr:
    CSTRING rdi, "truncate"
    test rsi, rsi
    jz .ptr_m1
    CSTRING rsi, "length"
    mov edx, 2
    call posix_set_missing      ; err: returns 0 with exc pending
    jmp .ptr_fail
.ptr_m1:
    CSTRING rsi, "path"
    mov edx, 1
    call posix_set_missing      ; err: returns 0 with exc pending
.ptr_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pat_truncate

;; ============================================================================
;; posixat_register(rdi = posix module dict) -> void
;; Overwrites the non-dir_fd registrations with full *at implementations and
;; populates posix._have_functions so os.py builds supports_* and os.fwalk.
;; ============================================================================
PAR_LIST  equ 8
PAR_KEY   equ 16
PAR_FRAME equ 16            ; + 2 pushes = 32
global posixat_register
DEF_FUNC posixat_register, PAR_FRAME
    push r12
    push rbx
    mov r12, rdi

    MODULE_ADD_FUNC_KW pat_open,     pat_n_open
    MODULE_ADD_FUNC_KW pat_stat,     pat_n_stat
    MODULE_ADD_FUNC_KW pat_lstat,    pat_n_lstat
    MODULE_ADD_FUNC_KW pat_unlink,   pat_n_unlink
    MODULE_ADD_FUNC_KW pat_remove,   pat_n_remove
    MODULE_ADD_FUNC_KW pat_rmdir,    pat_n_rmdir
    MODULE_ADD_FUNC_KW pat_mkdir,    pat_n_mkdir
    MODULE_ADD_FUNC_KW pat_rename,   pat_n_rename
    MODULE_ADD_FUNC_KW pat_replace,  pat_n_replace
    MODULE_ADD_FUNC_KW pat_link,     pat_n_link
    MODULE_ADD_FUNC_KW pat_symlink,  pat_n_symlink
    MODULE_ADD_FUNC_KW pat_readlink, pat_n_readlink
    MODULE_ADD_FUNC_KW pat_chmod,    pat_n_chmod
    MODULE_ADD_FUNC_KW pat_chown,    pat_n_chown
    MODULE_ADD_FUNC_KW pat_access,   pat_n_access
    MODULE_ADD_FUNC_KW pat_utime,    pat_n_utime
    MODULE_ADD_FUNC pat_listdir,  pat_n_listdir
    MODULE_ADD_FUNC pat_chdir,    pat_n_chdir
    MODULE_ADD_FUNC pat_truncate, pat_n_truncate

    ; Build posix._have_functions list
    xor edi, edi
    call list_new
    test rax, rax
    jz .par_done
    mov [rbp - PAR_LIST], rax
    lea rbx, [rel pat_have_table]
.par_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .par_store
    call str_from_cstr_heap
    test rax, rax
    jz .par_next
    push rax
    push rax
    mov rdi, [rbp - PAR_LIST]
    mov rsi, rax
    call list_append            ; err: OOM-only on plain list
    pop rdi
    pop rax
    call obj_decref
.par_next:
    add rbx, 8
    jmp .par_loop
.par_store:
    lea rdi, [rel pat_n_have_functions]
    call str_from_cstr_heap
    mov [rbp - PAR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PAR_LIST]
    call dict_set_str
    mov rdi, [rbp - PAR_LIST]
    call obj_decref
    mov rdi, [rbp - PAR_KEY]
    call obj_decref
.par_done:
    pop rbx
    pop r12
    leave
    ret
END_FUNC posixat_register

section .rodata
align 8
pat_1e9: dq 1000000000.0

pat_n_open:           db "open", 0
pat_n_stat:           db "stat", 0
pat_n_lstat:          db "lstat", 0
pat_n_unlink:         db "unlink", 0
pat_n_remove:         db "remove", 0
pat_n_rmdir:          db "rmdir", 0
pat_n_mkdir:          db "mkdir", 0
pat_n_rename:         db "rename", 0
pat_n_replace:        db "replace", 0
pat_n_link:           db "link", 0
pat_n_symlink:        db "symlink", 0
pat_n_readlink:       db "readlink", 0
pat_n_chmod:          db "chmod", 0
pat_n_chown:          db "chown", 0
pat_n_access:         db "access", 0
pat_n_utime:          db "utime", 0
pat_n_listdir:        db "listdir", 0
pat_n_chdir:          db "chdir", 0
pat_n_truncate:       db "truncate", 0
pat_n_have_functions: db "_have_functions", 0

hf_FACCESSAT:  db "HAVE_FACCESSAT", 0
hf_FCHMODAT:   db "HAVE_FCHMODAT", 0
hf_FCHOWNAT:   db "HAVE_FCHOWNAT", 0
hf_FSTATAT:    db "HAVE_FSTATAT", 0
hf_LINKAT:     db "HAVE_LINKAT", 0
hf_MKDIRAT:    db "HAVE_MKDIRAT", 0
hf_MKFIFOAT:   db "HAVE_MKFIFOAT", 0
hf_MKNODAT:    db "HAVE_MKNODAT", 0
hf_OPENAT:     db "HAVE_OPENAT", 0
hf_READLINKAT: db "HAVE_READLINKAT", 0
hf_RENAMEAT:   db "HAVE_RENAMEAT", 0
hf_SYMLINKAT:  db "HAVE_SYMLINKAT", 0
hf_UNLINKAT:   db "HAVE_UNLINKAT", 0
hf_UTIMENSAT:  db "HAVE_UTIMENSAT", 0
hf_FCHDIR:     db "HAVE_FCHDIR", 0
hf_FCHMOD:     db "HAVE_FCHMOD", 0
hf_FCHOWN:     db "HAVE_FCHOWN", 0
hf_FDOPENDIR:  db "HAVE_FDOPENDIR", 0
hf_FTRUNCATE:  db "HAVE_FTRUNCATE", 0
hf_FUTIMENS:   db "HAVE_FUTIMENS", 0
hf_FSTATVFS:   db "HAVE_FSTATVFS", 0
hf_FPATHCONF:  db "HAVE_FPATHCONF", 0
hf_LCHOWN:     db "HAVE_LCHOWN", 0
hf_LSTAT:      db "HAVE_LSTAT", 0
hf_LUTIMES:    db "HAVE_LUTIMES", 0
hf_FEXECVE:    db "HAVE_FEXECVE", 0

align 8
pat_have_table:
    dq hf_FACCESSAT, hf_FCHMODAT, hf_FCHOWNAT, hf_FSTATAT, hf_LINKAT
    dq hf_MKDIRAT, hf_MKFIFOAT, hf_MKNODAT, hf_OPENAT, hf_READLINKAT
    dq hf_RENAMEAT, hf_SYMLINKAT, hf_UNLINKAT, hf_UTIMENSAT
    dq hf_FCHDIR, hf_FCHMOD, hf_FCHOWN, hf_FDOPENDIR, hf_FTRUNCATE
    dq hf_FUTIMENS, hf_FSTATVFS, hf_FPATHCONF, hf_LCHOWN, hf_LSTAT
    dq hf_LUTIMES, hf_FEXECVE
    dq 0
