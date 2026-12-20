; posix.asm - the `posix` module
;
; The platform module os.py imports.  It gates on
; `if 'posix' in sys.builtin_module_names`, so the name has to be in
; builtin_module_table (src/modules/table.asm) as well as in sys.modules; without
; that, os.py raises "no os specific module found" whatever else exists here.
;
; The surface is the one measured to make every stdlib module that currently
; fails on the missing platform module import: the file and directory calls
; os.py and os.path reach for, `environ`, `error`, `stat_result`, the O_*/S_*
; constants, and the wait/status family subprocess needs.
;
; Every syscall wrapper returns the kernel's own value -- the result, or
; -errno.  POSIX_CHECK turns the second into an OSError of the right subclass
; with the right filename, which is what makes `except FileNotFoundError`
; work rather than a bare OSError.
;
; Refcount discipline, which is where the bugs are:
;   - str_from_cstr_heap, str_new_heap, bytes_new, tuple_new, list_new and
;     dict_new return a heap pointer (which is itself a pointer Value);
;     val_from_i64 returns a NaN-boxed Value; list_append, dict_set and
;     dict_get take Values.
;   - Anything out of V_PACK is released with DECREF_V, never obj_decref:
;     V_PACK boxes an int outside +-2^50 and hands back an owned reference,
;     while an immediate owns nothing.  Every st_size and st_mtime_ns hits
;     that under INT_STRESS=1.
;   - MODULE_ADD_FUNC requires the module dict in r12.

%include "macros.inc"
%include "object.inc"
%include "posix.inc"
%include "attach.inc"
extern mem_fits
extern dict_set_str
extern posix_path_arg
%include "posixpath.inc"
%include "errno.inc"


extern ap_malloc
extern ap_free
extern ap_memcpy
extern ap_strlen
extern obj_decref
extern set_exception
extern set_oserror
extern set_oserror_owned
extern exc_TypeError_type
extern posix_path_type_err
extern exc_ValueError_type
extern exc_OSError_type
extern str_from_cstr_heap
extern str_type
extern bytes_from_data
extern bytes_type
extern bytearray_type
extern float_from_f64
extern exc_OverflowError_type
extern list_new
extern list_append
extern dict_new
extern dict_set
extern tuple_new
extern module_new
extern builtin_func_new
extern bool_true
extern bool_false
extern type_type
extern structseq_new
extern structseq_set
extern structseq_init_type
extern structseq_repr
extern structseq_getattr
extern structseq_dealloc
extern dunder_call_1
extern strerror
extern posix_statvfs
extern posix_fstatvfs
extern statvfs_result_type

extern sys_fstat
extern sys_open
extern sys_close
extern sys_lseek
extern posix_dup
extern posix_dup2
extern sys_getpid
extern sys_getcwd
extern sys_umask
extern sys_pipe2
extern sys_getdents64
extern sys_getrandom
extern obj_as_index
extern sys_uname
extern sys_ftruncate
extern sys_fchmod
extern sys_fsync
extern posix_fork
; waitpid and the W* status readers live in posixproc.asm, with the rest of
; the process family.
extern posix_wait
extern posix_waitpid
extern posix_waitstatus_to_exitcode
extern posix_wifexited
extern posix_wexitstatus
extern posix_wifsignaled
extern posix_wtermsig
extern posix_wifstopped
extern posix_wstopsig
extern posix_wifcontinued
extern posix_wcoredump
extern posix_execv
extern posix_execve
extern posix_close_range
extern posix_pidfd_open
extern posix_exit_now
extern posix_abort
extern posix_kill
extern posix_setsid
extern posix_register_at_fork
extern pm_atfork_before
extern pm_atfork_parent
extern pm_atfork_child
extern sys_fcntl
extern sys_ioctl

extern environ

section .text




;; ============================================================================
;; posix_name_object(rdi = a NUL-terminated C string, esi = 1 for bytes)
;;   -> rax = a str or a bytes holding it, or 0
;;
;; A directory entry's name, matching the kind of the path argument: bytes
;; paths yield bytes names and str paths yield str names (matching CPython).
;;
;; Shared with posixdir.asm, which needs the same decision three times.
;; ============================================================================
PNO_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
extern posix_fs_decode_bytes
global posix_name_object
DEF_FUNC posix_name_object, PNO_FRAME
    push rdi
    push rsi
    call ap_strlen
    pop rsi
    pop rdi
    test esi, esi
    jnz .pno_bytes
    mov rsi, rax
    call posix_fs_decode_bytes  ; err: returns 0 directly to caller
    leave
    ret
.pno_bytes:
    mov rsi, rax
    call bytes_from_data
    leave
    ret
END_FUNC posix_name_object

;; ============================================================================
;; posix_sized_object(rdi = data, rsi = length, rdx = 1 for bytes)
;;   -> (rax, edx) = a str or a bytes holding it
;;
;; The same decision for a run of bytes that is NOT NUL-terminated, which is
;; what readlink(2) writes.
;; ============================================================================
PSO_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL posix_sized_object, PSO_FRAME
    test rdx, rdx
    jnz .pso_bytes
    call posix_fs_decode_bytes  ; err: returns 0 directly to caller
    leave
    ret
.pso_bytes:
    call bytes_from_data
    leave
    ret
END_FUNC posix_sized_object

;; ============================================================================
;; posix_stat_result(rdi = struct stat *) -> rax = a stat_result, or 0
;;
;; The ten sequence fields in CPython's order, then the six named-only ones.
;; st_mode, st_uid and st_gid are 32-bit fields: read as 64 bits each would
;; OR in its neighbour.
;;
;; The times come in three forms, as CPython's do: st_atime and friends are
;; FLOATS carrying the fractional seconds, the _ns fields carry the exact
;; whole nanoseconds, and the sequence entries 7..9 are the whole seconds as
;; ints.  os.path.getmtime hands its answer straight to arithmetic that
;; expects a float, and shutil.copystat and tarfile compare mtimes to
;; sub-second precision.
;; ============================================================================
PSR_BUF   equ 8
PSR_OBJ   equ 16
PSR_FRAME equ 32            ; + 1 push = 40... see below

; A whole-nanosecond timestamp: seconds * 1e9 + the nanosecond remainder.
%macro STAT_FIELD_NS 3          ; %1 = field index, %2 = tv_sec, %3 = tv_nsec
    mov rdi, %2
    mov rsi, %3
    call posix_ns_value
    mov rdx, rax
    mov rdi, [rbp - PSR_OBJ]
    mov esi, %1
    call structseq_set          ; takes over the reference
%endmacro

; A timestamp as a float: seconds + nanoseconds/1e9, which is what CPython
; publishes for st_atime, st_mtime and st_ctime.  They were whole-second ints
; here, so anything comparing two mtimes within the same second saw them as
; equal.
%macro STAT_FIELD_F 3           ; %1 = field index, %2 = tv_sec, %3 = tv_nsec
    cvtsi2sd xmm0, qword %2
    cvtsi2sd xmm1, qword %3
    divsd xmm1, [rel psr_1e9]
    addsd xmm0, xmm1
    call float_from_f64
    mov rdx, rax
    mov rdi, [rbp - PSR_OBJ]
    mov esi, %1
    call structseq_set          ; takes over the reference
%endmacro

%macro STAT_FIELD_I 2           ; %1 = field index, %2 = the i64 to store
    mov rdi, %2
    call val_from_i64
    mov rdx, rax
    mov rdi, [rbp - PSR_OBJ]
    mov esi, %1
    call structseq_set          ; takes over the reference
%endmacro

;; posix_ns_value(rdi = seconds, rsi = nanoseconds) -> rax = their sum in
;;   nanoseconds, a Value; past the year 2262 it is wider than an int64
DEF_FUNC_BARE_LOCAL posix_ns_value
    mov eax, 1000000000
    imul rdi
    add rax, rsi
    adc rdx, 0                  ; the kernel's nanoseconds are never negative
    mov rcx, rdx
    sar rcx, 63
    xor rax, rcx
    xor rdx, rcx
    sub rax, rcx
    sbb rdx, rcx
    mov rdi, rax
    mov rsi, rdx
    mov rdx, rcx
    extern int_from_sm2
    jmp int_from_sm2
END_FUNC posix_ns_value

;; posix_stat_result(rdi=StatBuf*) -> rax=stat_result object (0 on error)
DEF_FUNC posix_stat_result, 40
    push rbx
    mov [rbp - PSR_BUF], rdi

    lea rdi, [rel stat_result_type]
    call structseq_new
    test rax, rax
    jz .psr_out
    mov [rbp - PSR_OBJ], rax
    mov rbx, [rbp - PSR_BUF]

    mov eax, [rbx + StatBuf.st_mode]        ; 32-bit, zero-extended
    STAT_FIELD_I 0, rax
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 1, [rbx + StatBuf.st_ino]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 2, [rbx + StatBuf.st_dev]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 3, [rbx + StatBuf.st_nlink]
    mov rbx, [rbp - PSR_BUF]
    mov eax, [rbx + StatBuf.st_uid]
    STAT_FIELD_I 4, rax
    mov rbx, [rbp - PSR_BUF]
    mov eax, [rbx + StatBuf.st_gid]
    STAT_FIELD_I 5, rax
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 6, [rbx + StatBuf.st_size]
    ; The sequence keeps the whole seconds; the names point at the floats
    ; below.  CPython does the same, and os.stat(p)[8] is an int there too.
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 7, [rbx + StatBuf.st_atime]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 8, [rbx + StatBuf.st_mtime]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 9, [rbx + StatBuf.st_ctime]

    ; The named-only tail.
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_NS 10, [rbx + StatBuf.st_atime], [rbx + StatBuf.st_atime_ns]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_NS 11, [rbx + StatBuf.st_mtime], [rbx + StatBuf.st_mtime_ns]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_NS 12, [rbx + StatBuf.st_ctime], [rbx + StatBuf.st_ctime_ns]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 13, [rbx + StatBuf.st_blksize]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 14, [rbx + StatBuf.st_blocks]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_I 15, [rbx + StatBuf.st_rdev]

    ; The float timestamps, which st_atime, st_mtime and st_ctime name.
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_F 16, [rbx + StatBuf.st_atime], [rbx + StatBuf.st_atime_ns]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_F 17, [rbx + StatBuf.st_mtime], [rbx + StatBuf.st_mtime_ns]
    mov rbx, [rbp - PSR_BUF]
    STAT_FIELD_F 18, [rbx + StatBuf.st_ctime], [rbx + StatBuf.st_ctime_ns]

    mov rax, [rbp - PSR_OBJ]
.psr_out:
    pop rbx
    leave
    ret
END_FUNC posix_stat_result

PST_BUF   equ StatBuf_size
PST_FRAME equ ((StatBuf_size + 15) / 16) * 16  ; + 0 pushes, 16-aligned

;; posix_fstat(rdi=args, rsi=nargs) -> rax=stat_result (0 on error)
DEF_FUNC_LOCAL posix_fstat, PST_FRAME
    test rsi, rsi
    jz .pfst_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pfst_fail
    lea rsi, [rbp - PST_BUF]
    mov rdi, rax
    call sys_fstat
    POSIX_CHECK_RET rax, 0, .pfst_fail
    lea rdi, [rbp - PST_BUF]
    call posix_stat_result
    leave
    ret
.pfst_argerr:
    FAIL exc_TypeError_type, "fstat() takes exactly 1 argument", .pfst_fail
.pfst_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_fstat

;; ============================================================================
;; posix.listdir(path='.') -> list[str]
;;
;; getdents64 over a buffer of linux_dirent64 records, refilled until it
;; returns 0.  d_reclen is the stride and it is a TWO-byte field: a 64-bit
;; read ORs in d_type and five bytes of the name, and the resulting stride
;; walks off the end.  `movzx eax, word` is the whole of the fix.
;;
;; "." and ".." are filtered, as every listdir does.
;; ============================================================================
PLD_BUFSZ equ 32768

PLD_PATH  equ 8
PLD_FD    equ 16
PLD_LIST  equ 24
PLD_BUF   equ 32
PLD_N     equ 40            ; bytes getdents64 wrote this round
PLD_OFF   equ 48            ; the cursor into the buffer
PLD_OWNED equ 56            ; what posix_path_arg asked us to release
PLD_ISBYTES equ 72          ; the argument's kind, so the names are built of it
PLD_ERR   equ 64            ; the errno of a failed getdents64, held across
                            ; the cleanup that has to happen before it raises
PLD_FRAME equ 80            ; + 2 pushes = 96, 16-byte aligned

global posix_listdir
DEF_FUNC posix_listdir, PLD_FRAME
    push rbx
    push r12
    mov qword [rbp - PLD_BUF], 0
    mov qword [rbp - PLD_LIST], 0
    mov qword [rbp - PLD_FD], -1
    mov qword [rbp - PLD_OWNED], 0

    ; The default is ".", as os.listdir()'s is.
    test rsi, rsi
    jz .pld_dot
    mov rdi, [rdi]
    IS_NONE rdi
    je .pld_dot
    mov [rbp - PLD_PATH], rdi
    CSTRING rsi, "listdir: path"
    mov edx, POSIX_PATH_KIND_FD_NONE
    call posix_path_arg
    ERR_NULL .pld_fail
    mov rbx, rax
    mov [rbp - PLD_OWNED], rdx
    mov [rbp - PLD_ISBYTES], rcx    ; a bytes path gets bytes names
    jmp .pld_open
.pld_dot:
    mov qword [rbp - PLD_PATH], 0
    mov qword [rbp - PLD_ISBYTES], 0
    CSTRING rbx, "."

.pld_open:
    extern audit_emit_typed
    extern audit_posix_path_val
    mov rdi, [rbp - PLD_PATH]
    test rdi, rdi
    jz .pld_aud_none
    mov rsi, [rbp - PLD_OWNED]
    call audit_posix_path_val
    mov rdx, rax
    jmp .pld_aud_call
.pld_aud_none:
    LOAD_NONE rdx
.pld_aud_call:
    CSTRING rdi, "os.listdir"
    mov esi, (1 << 8) | 0       ; AUDIT_D1(AUDIT_T_OBJ)
    call audit_emit_typed
    ERR_M1 .pld_fail
    mov rdi, rbx
    mov esi, O_RDONLY | O_DIRECTORY | O_CLOEXEC
    xor edx, edx
    BLOCKING_CALL sys_open
    POSIX_PATH_CHECK_RET rax, [rbp - PLD_PATH], [rbp - PLD_OWNED], .pld_fail
    mov [rbp - PLD_FD], rax

    mov edi, PLD_BUFSZ
    call ap_malloc
    test rax, rax
    jz .pld_fail
    mov [rbp - PLD_BUF], rax

    xor edi, edi                    ; the default capacity
    call list_new
    test rax, rax
    jz .pld_fail
    mov [rbp - PLD_LIST], rax

.pld_refill:
    mov rdi, [rbp - PLD_FD]
    mov rsi, [rbp - PLD_BUF]
    mov edx, PLD_BUFSZ
    call sys_getdents64
    ; The descriptor, the buffer and the half-built list are .pld_fail's.
    POSIX_CHECK_RET rax, [rbp - PLD_PATH], .pld_fail
    test rax, rax
    jz .pld_done                    ; 0 = the directory is exhausted
    mov [rbp - PLD_N], rax
    mov qword [rbp - PLD_OFF], 0

.pld_record:
    mov rax, [rbp - PLD_OFF]
    cmp rax, [rbp - PLD_N]
    jge .pld_refill
    mov rbx, [rbp - PLD_BUF]
    add rbx, rax                    ; rbx = this record
    ; The stride, read as the 16-bit field it is.
    movzx r12d, word [rbx + LinuxDirent64.d_reclen]

    lea rdi, [rbx + LinuxDirent64.d_name]
    ; Skip "." and ".."
    cmp byte [rdi], '.'
    jne .pld_keep
    cmp byte [rdi + 1], 0
    je .pld_next
    cmp byte [rdi + 1], '.'
    jne .pld_keep
    cmp byte [rdi + 2], 0
    je .pld_next

.pld_keep:
    ; Of the argument's own kind: os.listdir(b'.') is a list of bytes in
    ; CPython and was a list of str here -- the same defect as scandir's,
    ; in the same function, and not recorded beside it.
    mov esi, [rbp - PLD_ISBYTES]
    call posix_name_object
    test rax, rax
    jz .pld_fail
    mov rbx, rax
    mov rdi, [rbp - PLD_LIST]
    mov rsi, rbx
    call list_append          ; err: a list built here is not being sorted
    mov rdi, rbx
    call obj_decref                 ; list_append took its own

.pld_next:
    mov rax, [rbp - PLD_OFF]
    add rax, r12
    mov [rbp - PLD_OFF], rax
    jmp .pld_record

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

.pld_fail:
    POSIX_PATH_DONE [rbp - PLD_OWNED]
    mov rdi, [rbp - PLD_FD]
    test rdi, rdi
    jl .pld_fail_buf
    call sys_close
.pld_fail_buf:
    mov rdi, [rbp - PLD_BUF]
    test rdi, rdi
    jz .pld_fail_list
    call ap_free
.pld_fail_list:
    mov rdi, [rbp - PLD_LIST]
    test rdi, rdi
    jz .pld_fail_out
    call obj_decref
.pld_fail_out:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_listdir

;; ============================================================================
;; posix.getcwd() -> str   /   posix.getcwdb() -> bytes
;;
;; The buffer doubles until getcwd stops answering -ERANGE, so a deep path is
;; not a truncation.
;; ============================================================================
PCW_BUF   equ 8
PCW_SIZE  equ 16
PCW_FRAME equ 32            ; + 1 push = 40, padded to keep rsp aligned

DEF_FUNC_LOCAL posix_getcwd_impl, 40
    push rbx
    test rsi, rsi
    jnz .pcw_arity
    mov ebx, edi                ; 0 = str, 1 = bytes
    mov qword [rbp - PCW_SIZE], 512
.pcw_try:
    mov rdi, [rbp - PCW_SIZE]
    call ap_malloc
    test rax, rax
    jz .pcw_oom
    mov [rbp - PCW_BUF], rax
    mov rdi, rax
    mov rsi, [rbp - PCW_SIZE]
    call sys_getcwd
    cmp rax, -ERANGE            ; the buffer was too small
    jne .pcw_have
    mov rdi, [rbp - PCW_BUF]
    call ap_free
    shl qword [rbp - PCW_SIZE], 1
    cmp qword [rbp - PCW_SIZE], 1 << 20
    jb .pcw_try
    mov edi, ENAMETOOLONG
    xor esi, esi
    call set_oserror
    jmp .pcw_fail

.pcw_have:
    ; A failure that is not ERANGE -- the working directory unlinked, say --
    ; still owns the buffer.
    cmp rax, -4095
    jb .pcw_ok
    push rax
    sub rsp, 8
    mov rdi, [rbp - PCW_BUF]
    call ap_free
    add rsp, 8
    pop rax
    POSIX_CHECK_RET rax, 0, .pcw_fail
.pcw_ok:
    ; getcwd returns the length INCLUDING the NUL.
    dec rax
    mov rdi, [rbp - PCW_BUF]
    mov rsi, rax
    test ebx, ebx
    jnz .pcw_bytes
    call posix_fs_decode_bytes  ; err: returns 0 directly after freeing PCW_BUF
    jmp .pcw_wrap
.pcw_bytes:
    call bytes_from_data
.pcw_wrap:
    push rax
    push rdx
    mov rdi, [rbp - PCW_BUF]
    call ap_free
    pop rdx
    pop rax
    pop rbx
    leave
    ret

.pcw_oom:
    FAIL exc_OSError_type, "cannot allocate a path buffer", .pcw_fail
.pcw_arity:
    SET_EXC exc_TypeError_type, "getcwd() takes no arguments"
.pcw_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC posix_getcwd_impl

;; posix_getcwd() -> rax=str Value (0 on error)
DEF_FUNC_BARE_LOCAL posix_getcwd
    xor edi, edi
    jmp posix_getcwd_impl
END_FUNC posix_getcwd

;; posix_getcwdb() -> rax=bytes Value (0 on error)
DEF_FUNC_BARE_LOCAL posix_getcwdb
    mov edi, 1
    jmp posix_getcwd_impl
END_FUNC posix_getcwdb

;; ============================================================================
;; The one-path calls: unlink, rmdir, and the two-path rename.
;;
;; Each returns None, and each names the offending path in its OSError -- which
;; is the whole reason posix_path_arg hands the Value back rather than only
;; the pointer.
;; ============================================================================

;; ============================================================================
;; posix_set_missing(rdi = the function's name, rsi = the parameter's name,
;;                   rdx = its 1-based position) -> rax = 0, the TypeError pending
;; Fails: 0
;;
;; CPython's argument clinic: "chdir() missing required argument 'path'
;; (pos 1)".  Every one of these said "takes exactly N arguments", which does
;; not say WHICH one is missing -- the only thing the caller needs.
;; ============================================================================
PRM_FUNC  equ 8
PRM_ARG   equ 16
PRM_POS   equ 24
PRM_BUF   equ 208
PRM_FRAME equ 208           ; + 0 pushes = 208, 16-aligned
global posix_set_missing
DEF_FUNC posix_set_missing, PRM_FRAME
    mov [rbp - PRM_FUNC], rdi
    mov [rbp - PRM_ARG], rsi
    mov [rbp - PRM_POS], rdx
    lea rdi, [rbp - PRM_BUF]
    mov rsi, [rbp - PRM_FUNC]
    extern rbt_append_cstr
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "() missing required argument '"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - PRM_ARG]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' (pos "
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - PRM_POS]
    extern msg_append_i64
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, ")"
    call rbt_append_cstr
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - PRM_BUF]
    call set_exception          ; rax = 0
    leave
    ret
END_FUNC posix_set_missing

;; ============================================================================
;; What the functions of this module take as integers.  Each is one of
;; CPython's converters: it accepts __index__, refuses what does not fit the C
;; type, as os.close(2**32 + 3) would otherwise close 3, and has its own words.
;; They answer -1 with an exception pending, for ERR_M1.
;; ============================================================================

;; posix_int_arg(rdi = a Value) -> rax = it as a C int
;; Fails: -1
DEF_FUNC posix_int_arg
    extern obj_as_clinic_int
    call obj_as_clinic_int      ; err: its exception is ours
    or rax, rdx                 ; rdx is 0, or -1 for a refusal
    leave
    ret
END_FUNC posix_int_arg

;; posix_pid_arg(rdi = a Value) -> rax = it as a pid_t, in the "i" format's words
;; Fails: -1
DEF_FUNC posix_pid_arg
    extern obj_as_c_int
    call obj_as_c_int           ; err: its exception is ours
    or rax, rdx
    leave
    ret
END_FUNC posix_pid_arg

;; posix_off_arg(rdi = a Value) -> rax = it as an off_t
;; Fails: -1
DEF_FUNC posix_off_arg
    extern obj_as_c_long
    call obj_as_c_long          ; err: its exception is ours
    or rax, rdx
    leave
    ret
END_FUNC posix_off_arg

;; posix_path_fd_arg(rdi = a Value) -> rax = the descriptor given for a path, or
;;   for a dir_fd
;; Fails: -1
DEF_FUNC posix_path_fd_arg
    extern obj_as_index_clamped
    call obj_as_index_clamped
    ERR_M1 .fail
    movsxd rcx, eax
    cmp rcx, rax
    jne .range
    leave
    ret
.range:
    test rax, rax
    js .small
    FAIL exc_OverflowError_type, "fd is greater than maximum", .fail
.small:
    SET_EXC exc_OverflowError_type, "fd is less than minimum"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC posix_path_fd_arg

;; posix_u64_arg(rdi = a Value) -> rax = it as an unsigned 64-bit integer, rdx = 0
;; Fails: rdx = 1 when it is negative, 2 when it is too big, and -1 when it is
;;   no int, which alone is reported here; it may not be just an index
DEF_FUNC_LOCAL posix_u64_arg
    extern int_unwrap
    call int_unwrap
    cmp edx, INT_KIND_NONE
    je .not_int
    cmp edx, INT_KIND_I64
    je .small
    mov eax, 1
    mov edx, 2
    mov ecx, [rdi + PyIntObject.size]
    test ecx, ecx
    cmovs edx, eax
    cmp ecx, 1
    jne .out
    mov rax, [rdi + PyIntObject.d]
    mov rax, [rax]
    xor edx, edx
.out:
    leave
    ret
.small:
    mov rax, rdi
    xor edx, edx
    test rax, rax
    sets dl
    leave
    ret
.not_int:
    SET_EXC exc_TypeError_type, "an integer is required"
    mov rdx, -1
    leave
    ret
END_FUNC posix_u64_arg

;; posix_uint_arg(rdi = a Value) -> rax = it as a C unsigned int
;; Fails: -1
DEF_FUNC posix_uint_arg
    call posix_u64_arg          ; err: told apart by rdx
    cmp rdx, 1
    je .negative
    ja .wide                    ; -1 too
    mov ecx, eax
    cmp rcx, rax
    jne .range
    leave
    ret
.negative:
    FAIL exc_ValueError_type, "value must be positive", .fail
.wide:
    test rdx, rdx
    js .fail
    FAIL exc_OverflowError_type, "Python int too large to convert to C unsigned long", .fail
.range:
    SET_EXC exc_OverflowError_type, "Python int too large for C unsigned int"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC posix_uint_arg

;; posix_dev_arg(rdi = a Value) -> rax = it as a dev_t; -1 is NODEV
;; Fails: -1
DEF_FUNC posix_dev_arg
    call posix_u64_arg          ; err: told apart by rdx
    test rdx, rdx
    js .fail
    jz .out
    cmp rdx, 1
    jne .wide
    cmp rax, -1
    je .out
    FAIL exc_OverflowError_type, "can't convert negative int to unsigned", .fail
.wide:
    SET_EXC exc_OverflowError_type, "int too big to convert"
.fail:
    mov rax, -1
.out:
    leave
    ret
END_FUNC posix_dev_arg

;; posix_close(rdi=args, rsi=nargs) -> rax=None (0 on error)
DEF_FUNC_LOCAL posix_close, 16
    test rsi, rsi
    jz .pcl_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pcl_fail
    mov rdi, rax
    call sys_close
    POSIX_CHECK_RET rax, 0, .pcl_fail
    LOAD_NONE rax
    leave
    ret
.pcl_argerr:
    FAIL exc_TypeError_type, "close() takes exactly 1 argument", .pcl_fail
.pcl_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_close

;; posix.read(fd, n) -> bytes
PRD_BUF   equ 8
PRD_FRAME equ 16            ; + 2 pushes = 32

DEF_FUNC_LOCAL posix_read, PRD_FRAME
    cmp rsi, 2
    jl .prd_argerr
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .prd_fail
    mov r12, rax                    ; fd
    mov rdi, [rbx + 8]
    call obj_as_index
    ERR_M1 .prd_fail
    mov rbx, rax                    ; n
    test rbx, rbx
    js .prd_negative
    mov rdi, rbx
    test rdi, rdi
    jnz .prd_alloc
    mov edi, 1                      ; read(fd, buf, 0) still wants a buffer
.prd_alloc:
    call mem_fits
    ERR_NULL .prd_fail
    call ap_malloc
    mov [rbp - PRD_BUF], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    ; io_read_retry, not sys_read: os.read blocks, and a Python signal
    ; handler has to run while it is blocked.  _pyio's FileIO is built on
    ; os.read, so CPython's test_io hangs on this one too.
    extern io_read_retry
    call io_read_retry
    cmp rax, -EINTR
    je .prd_handler_raised
    cmp rax, -4095
    jb .prd_ok
    push rax
    push rax
    mov rdi, [rbp - PRD_BUF]
    call ap_free
    pop rax
    pop rax
    POSIX_CHECK_RET rax, 0, .prd_fail
.prd_handler_raised:
    ; A Python signal handler raised while the read was interrupted; its
    ; exception is the caller's, and the buffer is this frame's.
    mov rdi, [rbp - PRD_BUF]
    call ap_free
    jmp .prd_fail

.prd_ok:
    mov rdi, [rbp - PRD_BUF]
    mov rsi, rax
    call bytes_from_data
    push rax
    push rax
    mov rdi, [rbp - PRD_BUF]
    call ap_free
    pop rax
    pop rax
    pop r12
    pop rbx
    leave
    ret
.prd_negative:
    mov edi, EINVAL
    xor esi, esi
    call set_oserror
.prd_fail:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
.prd_argerr:
    SET_EXC exc_TypeError_type, "read() takes exactly 2 arguments"
    leave
    ret
END_FUNC posix_read

;; posix.write(fd, data) -> int
;;
;; 24, not 16: the `push rbx` below comes after a branch, so `push rbp` plus
;; the frame plus that push left rsp eight out for the whole body.  That was
;; harmless while the only call was a leaf syscall; io_write_retry reaches
;; signal_run_pending and from there arbitrary Python.
DEF_FUNC_LOCAL posix_write, 24
    ; The push comes BEFORE the arity branch: after it, lint's push counter --
    ; which stops at the first non-push instruction -- could not see it, and
    ; the frame that satisfies the real parity looked wrong to the gate.
    push rbx
    cmp rsi, 2
    jl .pwr_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pwr_fail
    mov rdi, rax                    ; fd... but the buffer comes next
    push rdi
    push rdi
    ; Anything bytes-LIKE, which is what CPython's Py_buffer means here.  This
    ; took bytes and bytearray only, so a MEMORYVIEW was refused -- and
    ; subprocess's _communicate writes one: `os.write(key.fd, chunk)` where
    ; chunk is a slice of memoryview(input).  Every communicate() with input
    ; died there, and with the pipe still open the child never saw EOF and
    ; nobody ever exited.
    mov rdi, [rbx + 8]
    extern bytes_like_ptr_len
    call bytes_like_ptr_len         ; rax = data, r10 = length, ecx = ok
    test ecx, ecx
    jz .pwr_badbuf
    mov rsi, rax
    mov rdx, r10
    pop rdi
    pop rdi
    extern io_write_retry
    call io_write_retry
    cmp rax, -EINTR
    je .pwr_handler_raised
    POSIX_CHECK_RET rax, 0, .pwr_fail
    mov rdi, rax
    call val_from_i64
    pop rbx
    leave
    ret
.pwr_handler_raised:
    ; A Python signal handler raised while the write was interrupted; its
    ; exception is the caller's.
    jmp .pwr_fail

.pwr_badbuf:
    pop rdi
    pop rdi
    FAIL exc_TypeError_type, "a bytes-like object is required", .pwr_fail
.pwr_argerr:
    FAIL exc_TypeError_type, "write() takes exactly 2 arguments", .pwr_fail
.pwr_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC posix_write

;; posix.lseek(fd, pos, whence) -> int
DEF_FUNC_LOCAL posix_lseek, 16
    cmp rsi, 3
    jl .pls_argerr
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pls_fail
    mov r12, rax
    mov rdi, [rbx + 8]
    call posix_off_arg
    ERR_M1 .pls_fail
    push rax
    push rax
    mov rdi, [rbx + 16]
    call posix_int_arg
    ERR_M1 .pls_fail2
    mov rdx, rax
    pop rsi
    pop rsi
    mov rdi, r12
    call sys_lseek
    POSIX_CHECK_RET rax, 0, .pls_fail
    mov rdi, rax
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.pls_argerr:
    SET_EXC exc_TypeError_type, "lseek() takes exactly 3 arguments"
    leave
    ret
.pls_fail2:
    add rsp, 16
.pls_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_lseek

;; posix.pipe() -> (r, w)
PPI_FDS   equ 8             ; two ints
PPI_TUP   equ 16
PPI_FRAME equ 32            ; + 0 pushes = 32

DEF_FUNC_LOCAL posix_pipe, PPI_FRAME
    lea rdi, [rbp - PPI_FDS]
    mov esi, O_CLOEXEC
    call sys_pipe2
    POSIX_CHECK_RET rax, 0, .ppi_fail
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .ppi_fail
    mov [rbp - PPI_TUP], rax
    mov edi, [rbp - PPI_FDS]
    movsxd rdi, edi
    call val_from_i64
    mov rcx, [rbp - PPI_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]      ; reload: the call moved it
    mov [rcx], rax
    mov edi, [rbp - PPI_FDS + 4]
    movsxd rdi, edi
    call val_from_i64
    mov rcx, [rbp - PPI_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, [rbp - PPI_TUP]
    leave
    ret
.ppi_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC posix_pipe

;; posix.getpid() -> int
DEF_FUNC_LOCAL posix_getpid, 16
    test rsi, rsi
    jnz .pgpid_arity
    call sys_getpid
    mov rdi, rax
    call val_from_i64
    leave
    ret
.pgpid_arity:
    SET_EXC exc_TypeError_type, "getpid() takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC posix_getpid

;; posix.umask(mask) -> int
DEF_FUNC_LOCAL posix_umask, 16
    test rsi, rsi
    jz .pum_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pum_fail
    mov rdi, rax
    call sys_umask
    POSIX_CHECK_RET rax, 0, .pum_fail
    mov rdi, rax
    call val_from_i64
    leave
    ret
.pum_argerr:
    FAIL exc_TypeError_type, "umask() takes exactly 1 argument", .pum_fail
.pum_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_umask

;; ============================================================================
;; posix.ioctl(fd, request, arg=0) -> bytes, or the call's own result
;;
;; The one syscall a terminal is configured through.  CPython puts it in
;; fcntl and termios is written against it in C; here termios is Python, the
;; way _socket and select are, so the raw call is what has to exist.
;;
;; A bytes-like arg is copied into a writable buffer, handed to the kernel
;; and given back -- which is how TCGETS answers, since ioctl writes through
;; the pointer.  An integer arg is passed by value and the call's own return
;; value comes back.
;; ============================================================================
PIO_BUF   equ 1032          ; the 1024-byte buffer, ending here
PIO_FD    equ 1040          ; below it, so neither can grow into the other
PIO_LEN   equ 1048
PIO_REQ   equ 1056
PIO_PTR   equ 1064          ; where the argument is: that buffer, or a heap block
PIO_FRAME equ 1072          ; + 2 pushes = 1088, 16-aligned
PIO_MAX   equ 1024

DEF_FUNC_LOCAL posix_ioctl, PIO_FRAME
    cmp rsi, 2
    jb .pio_argerr
    cmp rsi, 3
    ja .pio_argerr
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pio_fail
    mov [rbp - PIO_FD], rax         ; the fd, across the next conversion
    mov rdi, [rbx + 8]
    call obj_as_index
    ERR_M1 .pio_fail
    mov [rbp - PIO_REQ], rax        ; the request (preserved across calls)

    cmp r12, 3
    jb .pio_int_arg
    mov rdi, [rbx + 16]
    V_TEST_PTR rdi, rax
    ja .pio_int_arg                 ; an immediate: an integer argument
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    je .pio_bytes
    IS_TYPE rax, bytearray_type
    jne .pio_int_arg
    mov rsi, [rdi + PyByteArrayObject.ob_bytes]
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    jmp .pio_have_buf
.pio_bytes:
    lea rsi, [rdi + PyBytesObject.data]
    mov rdx, [rdi + PyBytesObject.ob_size]
.pio_have_buf:
    ; The kernel may write as much as the caller's buffer holds, so a longer
    ; one is copied whole, to the heap.
    mov [rbp - PIO_LEN], rdx
    mov rbx, rsi                    ; the argument's bytes; args is done with
    lea rax, [rbp - PIO_BUF]
    cmp rdx, PIO_MAX
    jbe .pio_copy
    mov rdi, rdx
    call ap_malloc
.pio_copy:
    mov [rbp - PIO_PTR], rax
    mov rdi, rax
    mov rsi, rbx
    mov rdx, [rbp - PIO_LEN]
    call ap_memcpy

    mov rdi, [rbp - PIO_FD]
    mov rsi, [rbp - PIO_REQ]
    mov rdx, [rbp - PIO_PTR]
    call sys_ioctl
    mov rbx, rax
    test rax, rax
    js .pio_copied
    mov rdi, [rbp - PIO_PTR]
    mov rsi, [rbp - PIO_LEN]
    call bytes_from_data
    mov r12, rax
.pio_copied:
    cmp qword [rbp - PIO_LEN], PIO_MAX
    jbe .pio_released
    mov rdi, [rbp - PIO_PTR]
    call ap_free
.pio_released:
    mov rax, rbx
    test rax, rax
    js .pio_failed
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.pio_int_arg:
    xor edx, edx
    cmp r12, 3
    jb .pio_call
    mov rdi, [rbx + 16]
    call posix_pid_arg
    ERR_M1 .pio_fail
    mov rdx, rax
.pio_call:
    mov rdi, [rbp - PIO_FD]
    mov rsi, [rbp - PIO_REQ]
    call sys_ioctl
    test rax, rax
    js .pio_failed
    V_PACK_I64 rax, rdx
    pop r12
    pop rbx
    leave
    ret

.pio_failed:
    neg eax
    mov edi, eax
    xor esi, esi
    call set_oserror
.pio_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.pio_argerr:
    SET_EXC exc_TypeError_type, "ioctl() takes 2 or 3 arguments"
    leave
    ret
END_FUNC posix_ioctl

;; ============================================================================
;; posix.isatty(fd) -> bool
;;
;; Asks the kernel with TCGETS.  Assuming fd <= 2 is a terminal answers True
;; for a redirected stdout, which is exactly when a program checks.  Errors
;; are not raised: CPython's isatty answers False for a closed or invalid
;; descriptor rather than raising.
;; ============================================================================
PIT_BUF   equ 80            ; struct termios is 60 bytes
PIT_FRAME equ 80            ; + 0 pushes = 80

DEF_FUNC_LOCAL posix_isatty, PIT_FRAME
    test rsi, rsi
    jz .pit_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pit_fail
    mov rdi, rax
    mov esi, TCGETS
    lea rdx, [rbp - PIT_BUF]
    call sys_ioctl
    test rax, rax
    js .pit_false
    lea rax, [rel bool_true]
    jmp .pit_out
.pit_false:
    lea rax, [rel bool_false]
.pit_out:
    INCREF rax
    leave
    ret
.pit_argerr:
    FAIL exc_TypeError_type, "isatty() takes exactly 1 argument", .pit_fail
.pit_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_isatty

;; ============================================================================
;; posix_ftruncate(rdi=args, rsi=nargs) -> rax=None (0 on error); ftruncate(fd, length)
;; ============================================================================
PFT_ARG   equ 8             ; the first argument, across the second's conversion
PFT_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL posix_ftruncate, PFT_FRAME
    push rbx
    cmp rsi, 2
    jl .pft_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pft_fail
    mov [rbp - PFT_ARG], rax
    mov rdi, [rbx + ARG1]
    call posix_off_arg
    ERR_M1 .pft_fail
    mov rbx, rax
    CSTRING rdi, "os.truncate"
    mov esi, (2 << 8) | 1 | (1 << 2)    ; AUDIT_D2(AUDIT_T_INT, AUDIT_T_INT)
    mov rdx, [rbp - PFT_ARG]
    mov rcx, rbx
    call audit_emit_typed
    ERR_M1 .pft_fail
    mov rsi, rbx
    mov rdi, [rbp - PFT_ARG]
    call sys_ftruncate
    POSIX_CHECK_RET rax, 0, .pft_fail
    LOAD_NONE rax
    pop rbx
    leave
    ret
.pft_argerr:
    FAIL exc_TypeError_type, "ftruncate() takes exactly 2 arguments", .pft_fail
.pft_fail:
    pop rbx
    xor eax, eax
    leave
    ret
END_FUNC posix_ftruncate

;; The three that take descriptors and no path.
%macro POSIX_FD_ONLY 5          ; %1 = name, %2 = the syscall,
                                ; %3/%4/%5 = the clinic message's three parts
DEF_FUNC %1, 16
    test rsi, rsi
    jz %%argerr
    mov rdi, [rdi]
    extern posix_fildes_arg
    call posix_fildes_arg
    ERR_M1 %%fail
    mov rdi, rax
    BLOCKING_CALL %2
    POSIX_CHECK_RET rax, 0, %%fail
    LOAD_NONE rax
    leave
    ret
%%argerr:
    PM_MISSING %3, %4, %5, %%fail
%%fail:
    xor eax, eax
    leave
    ret
END_FUNC %1
%endmacro
POSIX_FD_ONLY posix_fsync, sys_fsync, "fsync", "fd", 1

;; The two that take a descriptor and one more integer.
PFI_FD    equ 8             ; the descriptor, across the second conversion
PFI_FRAME equ 8             ; + 1 push = 16, 16-aligned
%macro POSIX_FD_INT 5           ; %1 = name, %2 = the syscall,
                                ; %3/%4/%5 = the clinic message's three parts
DEF_FUNC %1, PFI_FRAME
    push rbx
    cmp rsi, 2
    jl %%argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 %%fail
    mov [rbp - PFI_FD], rax
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 %%fail
    mov rbx, rax
    CSTRING rdi, "os.chmod"
    mov esi, (3 << 8) | 1 | (1 << 2) | (1 << 4)  ; AUDIT_D3(INT, INT, INT)
    mov rdx, [rbp - PFI_FD]
    mov rcx, rbx
    mov r8, -1
    call audit_emit_typed
    ERR_M1 %%fail
    mov rsi, rbx
    mov rdi, [rbp - PFI_FD]
    call %2
    POSIX_CHECK_RET rax, 0, %%fail
    LOAD_NONE rax
    pop rbx
    leave
    ret
%%argerr:
    PM_MISSING %3, %4, %5, %%fail
%%fail:
    pop rbx
    xor eax, eax
    leave
    ret
END_FUNC %1
%endmacro

POSIX_FD_INT posix_fchmod, sys_fchmod, "fchmod", "mode", 2

;; ============================================================================
;; posix.get_inheritable(fd) -> bool   /   posix.set_inheritable(fd, bool)
;;
;; Inheritance across exec is the INVERSE of the close-on-exec flag, which is
;; where the negation below comes from.  FileIO's constructor calls
;; set_inheritable(fd, False) on every descriptor it opens.
;; ============================================================================
DEF_FUNC_LOCAL posix_get_inheritable, 16
    test rsi, rsi
    jz .pgi_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pgi_fail
    mov rdi, rax
    mov esi, F_GETFD
    xor edx, edx
    call sys_fcntl
    POSIX_CHECK_RET rax, 0, .pgi_fail
    test eax, FD_CLOEXEC
    jnz .pgi_false              ; close-on-exec set => NOT inheritable
    lea rax, [rel bool_true]
    jmp .pgi_out
.pgi_false:
    lea rax, [rel bool_false]
.pgi_out:
    INCREF rax
    leave
    ret
.pgi_argerr:
    FAIL exc_TypeError_type, "get_inheritable() takes exactly 1 argument", .pgi_fail
.pgi_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_get_inheritable

;; posix_set_inheritable(rdi=args, rsi=nargs) -> rax=None (0 on error)
PSI_FD    equ 8
PSI_WANT  equ 16
PSI_FRAME equ 32            ; + 0 pushes = 32

DEF_FUNC_LOCAL posix_set_inheritable, PSI_FRAME
    cmp rsi, 2
    jl .psi_argerr
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    mov [rbp - PSI_WANT], rsi
    call posix_int_arg
    ERR_M1 .psi_fail
    mov [rbp - PSI_FD], rax
    mov rdi, [rbp - PSI_WANT]
    call posix_int_arg
    ERR_M1 .psi_fail
    mov [rbp - PSI_WANT], rax

    ; Read the current flags, then set or clear FD_CLOEXEC without disturbing
    ; anything else in the word.
    mov rdi, [rbp - PSI_FD]
    mov esi, F_GETFD
    xor edx, edx
    call sys_fcntl
    POSIX_CHECK_RET rax, 0, .psi_fail
    mov rdx, rax
    cmp qword [rbp - PSI_WANT], 0
    je .psi_clear_inherit
    and edx, ~FD_CLOEXEC        ; inheritable: clear close-on-exec
    jmp .psi_apply
.psi_clear_inherit:
    or edx, FD_CLOEXEC
.psi_apply:
    mov rdi, [rbp - PSI_FD]
    mov esi, F_SETFD
    call sys_fcntl
    POSIX_CHECK_RET rax, 0, .psi_fail
    LOAD_NONE rax
    leave
    ret
.psi_argerr:
    FAIL exc_TypeError_type, "set_inheritable() takes exactly 2 arguments", .psi_fail
.psi_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_set_inheritable

;; ============================================================================
;; posix.device_encoding(fd) -> str or None
;;
;; Returns nl_langinfo(CODESET) if fd refers to a terminal, else None.
;; ============================================================================
extern isatty
extern nl_langinfo
DEF_FUNC_LOCAL posix_device_encoding, 16
    cmp rsi, 1
    jne .pde_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pde_fail
    mov edi, eax
    call isatty
    test eax, eax
    jz .pde_none
    mov edi, 14                 ; CODESET on Linux
    call nl_langinfo
    test rax, rax
    jz .pde_none
    cmp byte [rax], 0
    je .pde_none
    mov rdi, rax
    call str_from_cstr_heap
    leave
    ret
.pde_none:
    LOAD_NONE rax
    leave
    ret
.pde_argerr:
    SET_EXC exc_TypeError_type, "device_encoding() takes exactly 1 argument"
.pde_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_device_encoding

;; ============================================================================
;; posix.uname() -> uname_result
;;
;; Five of struct utsname's six fixed 65-byte fields; the sixth, domainname,
;; is a GNU extension CPython does not report.  platform.system() reads
;; sysname, which is why platform reported "linux" from sys.platform instead
;; of "Linux" without this.
;; ============================================================================
PUN_BUF   equ UTSNAME_SIZE + 16
PUN_OBJ   equ UTSNAME_SIZE + 24
; Rounded up to a multiple of 16 as well as derived: UTSNAME_SIZE is 390, so
; UTSNAME_SIZE + 32 left rsp two bytes off any alignment at all across the
; five calls below, and glibc's SSE paths want sixteen.
PUN_FRAME equ ((UTSNAME_SIZE + 32 + 15) / 16) * 16 + 8  ; + 1 push = 16-aligned
DEF_FUNC_LOCAL posix_uname, PUN_FRAME
    push rbx
    test rsi, rsi
    jnz .pun_arity
    lea rdi, [rbp - PUN_BUF]
    call sys_uname
    POSIX_CHECK_RET rax, 0, .pun_fail

    lea rdi, [rel uname_result_type]
    call structseq_init_type
    lea rdi, [rel uname_result_type]
    call structseq_new
    test rax, rax
    jz .pun_fail
    mov [rbp - PUN_OBJ], rax

    xor ebx, ebx
.pun_loop:
    cmp rbx, 5
    jge .pun_done
    mov rax, rbx
    imul rax, UTSNAME_FIELD
    lea rdi, [rbp - PUN_BUF]
    add rdi, rax
    call str_from_cstr_heap
    mov rdx, rax
    mov rdi, [rbp - PUN_OBJ]
    mov esi, ebx
    call structseq_set          ; takes over the reference
    inc rbx
    jmp .pun_loop
.pun_done:
    mov rax, [rbp - PUN_OBJ]
    pop rbx
    leave
    ret
.pun_fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.pun_arity:
    SET_EXC exc_TypeError_type, "uname() takes no arguments"
    jmp .pun_fail
END_FUNC posix_uname

;; posix.strerror(errno) -> str
DEF_FUNC_LOCAL posix_strerror, 16
    test rsi, rsi
    jz .pse_argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .pse_fail
    mov edi, eax
    call strerror wrt ..plt
    mov rdi, rax
    call str_from_cstr_heap
    leave
    ret
.pse_argerr:
    FAIL exc_TypeError_type, "strerror() takes exactly 1 argument", .pse_fail
.pse_fail:
    xor eax, eax
    leave
    ret
END_FUNC posix_strerror

;; posix.urandom(n) -> bytes
PUR_BUF   equ 8
PUR_N     equ 16
PUR_FRAME equ 32            ; + 0 pushes = 32

DEF_FUNC_LOCAL posix_urandom, PUR_FRAME
    test rsi, rsi
    jz .pur_argerr
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .pur_fail
    test rax, rax
    js .pur_negative
    mov [rbp - PUR_N], rax
    mov rdi, rax
    test rdi, rdi
    jnz .pur_alloc
    mov edi, 1
.pur_alloc:
    call mem_fits
    ERR_NULL .pur_fail
    call ap_malloc
    mov [rbp - PUR_BUF], rax
    ; getrandom can return short; loop until the whole buffer is filled.
    xor ecx, ecx
.pur_loop:
    mov rax, [rbp - PUR_N]
    cmp rcx, rax
    jge .pur_wrap
    push rcx
    push rcx
    mov rdi, [rbp - PUR_BUF]
    add rdi, rcx
    mov rsi, [rbp - PUR_N]
    sub rsi, rcx
    xor edx, edx
    BLOCKING_CALL sys_getrandom
    pop rcx
    pop rcx
    cmp rax, -4095
    jb .pur_advance
    push rax
    push rax
    mov rdi, [rbp - PUR_BUF]
    call ap_free
    pop rax
    pop rax
    POSIX_CHECK_RET rax, 0, .pur_fail
.pur_advance:
    add rcx, rax
    jmp .pur_loop
.pur_wrap:
    mov rdi, [rbp - PUR_BUF]
    mov rsi, [rbp - PUR_N]
    call bytes_from_data
    push rax
    push rax
    mov rdi, [rbp - PUR_BUF]
    call ap_free
    pop rax
    pop rax
    leave
    ret
.pur_negative:
    FAIL exc_ValueError_type, "negative argument not allowed", .pur_fail
.pur_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
.pur_argerr:
    FAIL exc_TypeError_type, "urandom() takes exactly 1 argument", .pur_fail
END_FUNC posix_urandom

;; posix.fspath(path) -> the path itself, or what __fspath__ gives
PFS_OBJ   equ 8             ; the argument, kept for the message
PFS_EXC   equ 16            ; current_exception before __fspath__ ran
PFS_RES   equ 24            ; what __fspath__ answered
PFS_FRAME equ 32            ; + 0 pushes = 32, 16-aligned

DEF_FUNC_LOCAL posix_fspath, PFS_FRAME
    test rsi, rsi
    jz .pfs_argerr
    mov rdi, [rdi]
    ; Saved because dunder_call_1 below clobbers rdi and .pfs_bad needs the
    ; original argument for its error message.
    mov [rbp - PFS_OBJ], rdi
    mov qword [rbp - PFS_EXC], 0
    V_TEST_PTR rdi, rax
    ja .pfs_bad
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .pfs_self
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .pfs_self
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .pfs_self
    CSTRING rsi, "__fspath__"
    DUNDER_EXC_SAVE [rbp - PFS_EXC]
    call dunder_call_1          ; err: 0, absent or raised, goes to .pfs_no_result
    test rax, rax               ; dunder_call_1 answers with a Value; 0 is absent-or-raised
    jz .pfs_no_result

    ; What __fspath__ answered has to be a path itself; CPython checks, and
    ; without it `__fspath__` returning an int handed the int straight back.
    V_TEST_PTR rax, rcx
    ja .pfs_bad_result
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    je .pfs_result_ok
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .pfs_result_ok
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    jne .pfs_bad_result
.pfs_result_ok:
    leave
    ret
.pfs_self:
    mov rax, rdi
    INCREF rax
    leave
    ret

.pfs_no_result:
    ; NULL means either "no __fspath__" or "__fspath__ raised", and reporting
    ; the second as a bad path type buries the real exception.
    DUNDER_RAISED [rbp - PFS_EXC], .pfs_propagate
    jmp .pfs_bad
.pfs_propagate:
    xor eax, eax
    xor edx, edx
    leave
    ret

.pfs_bad_result:
    mov [rbp - PFS_RES], rax
    mov rcx, rax
    call .pfs_refuse
    mov rdi, [rbp - PFS_RES]
    DECREF_V rdi, rcx           ; a Value: __fspath__ may answer an immediate
    jmp .pfs_propagate
.pfs_bad:
    mov rcx, [rbp - PFS_OBJ]
    call .pfs_refuse
    jmp .pfs_propagate
.pfs_refuse:                    ; rcx = what is not a path
    sub rsp, 8
    xor edi, edi
    mov rdx, [rbp - PFS_OBJ]
    call posix_path_type_err
    add rsp, 8
    ret
.pfs_argerr:
    FAIL exc_TypeError_type, "fspath() takes exactly 1 argument", .pfs_propagate
END_FUNC posix_fspath

;; ============================================================================
;; posix_environ_new() -> rax=dict[bytes, bytes] (0 on error)
;; posix.environ, a dict[bytes, bytes] built from glibc's `environ`.
;;
;; os._createenviron decodes it with sys.getfilesystemencoding() and
;; surrogateescape.  bytes keys are the reason bytes needed a tp_hash first:
;; without one, obj_hash falls through to the object address and every lookup
;; in this dict misses.
;; ============================================================================
PEN_DICT  equ 8
PEN_CUR   equ 16
PEN_KEY   equ 24
PEN_VAL   equ 32
PEN_FRAME equ 32            ; + 1 push = 40

DEF_FUNC_LOCAL posix_environ_new, 40
    push rbx
    call dict_new
    test rax, rax
    jz .pen_out
    mov [rbp - PEN_DICT], rax

    mov rax, [rel environ]
    test rax, rax
    jz .pen_done
    mov [rbp - PEN_CUR], rax

.pen_loop:
    mov rax, [rbp - PEN_CUR]
    mov rbx, [rax]              ; "KEY=VALUE", or NULL at the end
    test rbx, rbx
    jz .pen_done
    add qword [rbp - PEN_CUR], 8

    ; Split at the FIRST '=': a value may contain more of them.
    mov rcx, rbx
.pen_scan:
    movzx eax, byte [rcx]
    test al, al
    jz .pen_loop                ; no '=' at all: not an assignment, skip it
    cmp al, '='
    je .pen_split
    inc rcx
    jmp .pen_scan

.pen_split:
    mov rdi, rbx
    mov rsi, rcx
    sub rsi, rbx                ; the key's length
    push rcx
    push rcx
    call bytes_from_data
    pop rcx
    pop rcx
    test rax, rax
    jz .pen_done
    mov [rbp - PEN_KEY], rax

    lea rdi, [rcx + 1]          ; past the '='
    push rdi
    push rdi
    call ap_strlen
    pop rdi
    pop rdi
    mov rsi, rax
    call bytes_from_data
    test rax, rax
    jz .pen_drop_key
    mov [rbp - PEN_VAL], rax

    mov rdi, [rbp - PEN_DICT]
    mov rsi, [rbp - PEN_KEY]
    mov rdx, [rbp - PEN_VAL]
    call dict_set_str
    mov rdi, [rbp - PEN_VAL]
    call obj_decref             ; dict_set took its own
.pen_drop_key:
    mov rdi, [rbp - PEN_KEY]
    call obj_decref
    jmp .pen_loop

.pen_done:
    mov rax, [rbp - PEN_DICT]
.pen_out:
    pop rbx
    leave
    ret
END_FUNC posix_environ_new

;; ============================================================================
;; posix_module_create() -> the module
;; ============================================================================
%macro POSIX_ADD_INT 2          ; %1 = name symbol, %2 = the value
    mov rdi, %2
    V_PACK_I64 rdi, rcx
    mov [rbp - PMC_ENT], rdi
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - PMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PMC_ENT]
    call dict_set               ; clobbers rdx and rcx, so both were parked
    mov rax, [rbp - PMC_ENT]
    DECREF_V rax, rcx           ; not obj_decref: V_PACK may have boxed it
    mov rdi, [rbp - PMC_KEY]
    call obj_decref
%endmacro

%macro POSIX_ADD_OBJ 2          ; %1 = name symbol, %2 = an owned object in rax
    mov [rbp - PMC_ENT], %2
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - PMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PMC_ENT]
    call dict_set
    mov rdi, [rbp - PMC_ENT]
    call obj_decref
    mov rdi, [rbp - PMC_KEY]
    call obj_decref
%endmacro

;; posix_module_create() -> rax=PyModuleObject* (0 on error)
PMC_ENT   equ 8
PMC_KEY   equ 16
PMC_MOD   equ 24
PMC_FRAME equ 32            ; + 1 push = 40

DEF_FUNC posix_module_create, 40
    push r12
    call dict_new
    test rax, rax
    jz .pmc_fail
    mov r12, rax                ; MODULE_ADD_FUNC wants the dict here

    MODULE_ADD_FUNC posix_fstat, pm_n_fstat
    extern posixproc_register_env
    mov rdi, r12
    call posixproc_register_env ; putenv and unsetenv, from posixproc.asm
    extern posixdir_register
    mov rdi, r12
    call posixdir_register      ; scandir and DirEntry, from posixdir.asm
    extern posixid_register
    mov rdi, r12
    call posixid_register       ; the credentials and the constants, from
                                ; posixid.asm
    extern posixspawn_register
    mov rdi, r12
    call posixspawn_register    ; posix_spawn / posix_spawnp
    extern posixsys_register
    mov rdi, r12
    call posixsys_register      ; PTY, wait3/4/id, getrandom, eventfd, etc.
    extern posixio_register
    mov rdi, r12
    call posixio_register       ; readv/writev/splice/copy_file_range/xattr
    MODULE_ADD_FUNC posix_getcwd, pm_n_getcwd
    MODULE_ADD_FUNC posix_getcwdb, pm_n_getcwdb
    MODULE_ADD_FUNC posix_close, pm_n_close
    MODULE_ADD_FUNC posix_read, pm_n_read
    MODULE_ADD_FUNC posix_write, pm_n_write
    MODULE_ADD_FUNC posix_lseek, pm_n_lseek
    MODULE_ADD_FUNC posix_dup, pm_n_dup
    MODULE_ADD_FUNC posix_fspath, pm_n_fspath
    MODULE_ADD_FUNC posix_pipe, pm_n_pipe
    MODULE_ADD_FUNC posix_getpid, pm_n_getpid
    MODULE_ADD_FUNC posix_umask, pm_n_umask
    MODULE_ADD_FUNC posix_isatty, pm_n_isatty
    MODULE_ADD_FUNC posix_ioctl, pm_n_ioctl
    extern posix_fcntl
    MODULE_ADD_FUNC posix_fcntl, pm_n_fcntl
    extern posix_set_blocking
    MODULE_ADD_FUNC posix_set_blocking, pm_n_set_blocking
    extern posix_get_blocking
    MODULE_ADD_FUNC posix_get_blocking, pm_n_get_blocking
    extern posix_flock
    MODULE_ADD_FUNC posix_flock, pm_n_flock
    extern posix_prlimit
    MODULE_ADD_FUNC posix_prlimit, pm_n_prlimit
    extern posix_getrusage
    MODULE_ADD_FUNC posix_getrusage, pm_n_getrusage
    extern posix_path_normpath
    MODULE_ADD_FUNC posix_path_normpath, pm_n_path_normpath
    MODULE_ADD_FUNC posix_ftruncate, pm_n_ftruncate
    MODULE_ADD_FUNC posix_fchmod, pm_n_fchmod
    MODULE_ADD_FUNC posix_fsync, pm_n_fsync
    MODULE_ADD_FUNC_KW posix_dup2, pm_n_dup2
    ; The three fork-hook lists.  Built here rather than lazily so that
    ; register_at_fork and fork can both assume they exist.
    xor edi, edi
    call list_new
    mov [rel pm_atfork_before], rax
    xor edi, edi
    call list_new
    mov [rel pm_atfork_parent], rax
    xor edi, edi
    call list_new
    mov [rel pm_atfork_child], rax

    MODULE_ADD_FUNC posix_fork, pm_n_fork
    MODULE_ADD_FUNC_KW posix_register_at_fork, pm_n_reg_at_fork
    extern posix_getpriority, posix_setpriority, posix_unshare, posix_tcsetpgrp, posix_setns
    MODULE_ADD_FUNC posix_getpriority, pm_n_getpriority
    MODULE_ADD_FUNC posix_setpriority, pm_n_setpriority
    MODULE_ADD_FUNC posix_unshare, pm_n_unshare
    MODULE_ADD_FUNC posix_tcsetpgrp, pm_n_tcsetpgrp
    MODULE_ADD_FUNC posix_setns, pm_n_setns
    MODULE_ADD_FUNC_KW posix_execv, pm_n_execv
    MODULE_ADD_FUNC_KW posix_execve, pm_n_execve
    MODULE_ADD_FUNC posix_close_range, pm_n_close_range
    MODULE_ADD_FUNC_KW posix_pidfd_open, pm_n_pidfd_open
    MODULE_ADD_FUNC posix_exit_now, pm_n_exit_now
    MODULE_ADD_FUNC posix_abort, pm_n_abort
    MODULE_ADD_FUNC posix_kill, pm_n_kill
    MODULE_ADD_FUNC posix_setsid, pm_n_setsid
    MODULE_ADD_FUNC posix_get_inheritable, pm_n_get_inheritable
    MODULE_ADD_FUNC posix_set_inheritable, pm_n_set_inheritable
    MODULE_ADD_FUNC posix_device_encoding, pm_n_device_encoding
    MODULE_ADD_FUNC posix_uname, pm_n_uname
    MODULE_ADD_FUNC posix_statvfs, pm_n_statvfs
    MODULE_ADD_FUNC posix_fstatvfs, pm_n_fstatvfs
    MODULE_ADD_FUNC posix_strerror, pm_n_strerror
    MODULE_ADD_FUNC posix_urandom, pm_n_urandom
    MODULE_ADD_FUNC posix_wait, pm_n_wait
    MODULE_ADD_FUNC posix_waitpid, pm_n_waitpid
    MODULE_ADD_FUNC posix_waitstatus_to_exitcode, pm_n_waitstatus
    MODULE_ADD_FUNC posix_wexitstatus, pm_n_wexitstatus
    MODULE_ADD_FUNC posix_wtermsig, pm_n_wtermsig
    MODULE_ADD_FUNC posix_wstopsig, pm_n_wstopsig
    MODULE_ADD_FUNC posix_wifexited, pm_n_wifexited
    MODULE_ADD_FUNC posix_wifstopped, pm_n_wifstopped
    MODULE_ADD_FUNC posix_wifsignaled, pm_n_wifsignaled
    MODULE_ADD_FUNC posix_wifcontinued, pm_n_wifcontinued
    MODULE_ADD_FUNC posix_wcoredump, pm_n_wcoredump

    ; --- the constants ---
    POSIX_ADD_INT pm_n_O_RDONLY,    O_RDONLY
    POSIX_ADD_INT pm_n_O_WRONLY,    O_WRONLY
    POSIX_ADD_INT pm_n_O_RDWR,      O_RDWR
    POSIX_ADD_INT pm_n_O_ACCMODE,   O_ACCMODE
    POSIX_ADD_INT pm_n_O_CREAT,     O_CREAT
    POSIX_ADD_INT pm_n_O_EXCL,      O_EXCL
    POSIX_ADD_INT pm_n_O_NOCTTY,    O_NOCTTY
    POSIX_ADD_INT pm_n_O_TRUNC,     O_TRUNC
    POSIX_ADD_INT pm_n_O_APPEND,    O_APPEND
    POSIX_ADD_INT pm_n_O_NONBLOCK,  O_NONBLOCK
    POSIX_ADD_INT pm_n_O_DIRECTORY, O_DIRECTORY
    POSIX_ADD_INT pm_n_O_NOFOLLOW,  O_NOFOLLOW
    POSIX_ADD_INT pm_n_O_CLOEXEC,   O_CLOEXEC
    POSIX_ADD_INT pm_n_O_TMPFILE,   O_TMPFILE
    POSIX_ADD_INT pm_n_F_OK,        F_OK
    POSIX_ADD_INT pm_n_R_OK,        R_OK
    POSIX_ADD_INT pm_n_W_OK,        W_OK
    POSIX_ADD_INT pm_n_X_OK,        X_OK
    ; SEEK_SET/SEEK_CUR/SEEK_END are defined by os.py (not posix) in CPython;
    ; exporting them from posix caused duplicate entries in os.__all__.
    POSIX_ADD_INT pm_n_WNOHANG,     WNOHANG
    POSIX_ADD_INT pm_n_WUNTRACED,   WUNTRACED
    POSIX_ADD_INT pm_n_WCONTINUED,  WCONTINUED

    ; --- stat_result, and posix.error, which IS OSError ---
    lea rdi, [rel stat_result_type]
    call structseq_init_type
    lea rdi, [rel terminal_size_type]
    call structseq_init_type

    lea rax, [rel stat_result_type]
    INCREF rax
    POSIX_ADD_OBJ pm_n_stat_result, rax
    lea rdi, [rel statvfs_result_type]
    call structseq_init_type
    lea rax, [rel statvfs_result_type]
    INCREF rax
    POSIX_ADD_OBJ pm_n_statvfs_result, rax
    lea rax, [rel terminal_size_type]
    INCREF rax
    POSIX_ADD_OBJ pm_n_terminal_size, rax
    lea rdi, [rel uname_result_type]
    call structseq_init_type
    lea rax, [rel uname_result_type]
    INCREF rax
    POSIX_ADD_OBJ pm_n_uname_result, rax
    lea rax, [rel exc_OSError_type]
    INCREF rax
    POSIX_ADD_OBJ pm_n_error, rax

    ; --- environ ---
    call posix_environ_new
    test rax, rax
    jz .pmc_no_environ
    POSIX_ADD_OBJ pm_n_environ, rax
.pmc_no_environ:

    ; --- *at / dir_fd / fd / follow_symlinks functions & _have_functions ---
    extern posixat_register
    mov rdi, r12
    call posixat_register

    ; --- wrap the dict in the module ---
    lea rdi, [rel pm_n_posix]
    call str_from_cstr_heap
    mov [rbp - PMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov [rbp - PMC_MOD], rax
    mov rdi, [rbp - PMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref             ; module_new took its own reference to the dict
    mov rax, [rbp - PMC_MOD]
    pop r12
    leave
    ret

.pmc_fail:
    xor eax, eax
    pop r12
    leave
    ret
END_FUNC posix_module_create

;; ============================================================================
;; The two struct-sequence types.
;; ============================================================================
section .rodata

pm_n_posix:      db "posix", 0
pm_n_fstat:      db "fstat", 0
pm_n_getcwd:     db "getcwd", 0
pm_n_getcwdb:    db "getcwdb", 0
pm_n_close:      db "close", 0
pm_n_read:       db "read", 0
pm_n_write:      db "write", 0
pm_n_lseek:      db "lseek", 0
pm_n_dup:        db "dup", 0
pm_n_fspath:     db "fspath", 0
pm_n_pipe:       db "pipe", 0
pm_n_getpid:     db "getpid", 0

pm_n_umask:      db "umask", 0
pm_n_isatty:     db "isatty", 0
pm_n_ioctl:      db "_ioctl", 0
pm_n_fcntl:      db "_fcntl", 0
pm_n_set_blocking: db "set_blocking", 0
pm_n_get_blocking: db "get_blocking", 0
pm_n_flock:      db "_flock", 0
pm_n_prlimit:    db "_prlimit", 0
pm_n_getrusage:  db "_getrusage", 0
pm_n_path_normpath: db "_path_normpath", 0
pm_n_ftruncate:  db "ftruncate", 0
pm_n_fchmod:     db "fchmod", 0
pm_n_fsync:      db "fsync", 0
pm_n_dup2:       db "dup2", 0
pm_n_fork:       db "fork", 0
pm_n_reg_at_fork: db "register_at_fork", 0
pm_n_getpriority: db "getpriority", 0
pm_n_setpriority: db "setpriority", 0
pm_n_unshare:     db "unshare", 0
pm_n_tcsetpgrp:   db "tcsetpgrp", 0
pm_n_setns:       db "setns", 0
pm_n_execv:      db "execv", 0
pm_n_execve:     db "execve", 0
pm_n_close_range: db "closerange", 0
pm_n_pidfd_open:  db "pidfd_open", 0
pm_n_exit_now:   db "_exit", 0
pm_n_abort:      db "abort", 0
pm_n_kill:       db "kill", 0
pm_n_setsid:     db "setsid", 0
pm_n_get_inheritable: db "get_inheritable", 0
pm_n_set_inheritable: db "set_inheritable", 0
pm_n_device_encoding: db "device_encoding", 0
pm_n_uname:      db "uname", 0
pm_n_statvfs:    db "statvfs", 0
pm_n_fstatvfs:   db "fstatvfs", 0
pm_n_statvfs_result: db "statvfs_result", 0
pm_n_uname_result: db "uname_result", 0
pm_n_strerror:   db "strerror", 0
pm_n_urandom:    db "urandom", 0
pm_n_wait:       db "wait", 0
pm_n_waitpid:    db "waitpid", 0
pm_n_waitstatus: db "waitstatus_to_exitcode", 0
pm_n_wexitstatus: db "WEXITSTATUS", 0
pm_n_wtermsig:   db "WTERMSIG", 0
pm_n_wstopsig:   db "WSTOPSIG", 0
pm_n_wifexited:  db "WIFEXITED", 0
pm_n_wifstopped: db "WIFSTOPPED", 0
pm_n_wifsignaled: db "WIFSIGNALED", 0
pm_n_wifcontinued: db "WIFCONTINUED", 0
pm_n_wcoredump:  db "WCOREDUMP", 0
pm_n_environ:    db "environ", 0
pm_n_error:      db "error", 0
pm_n_stat_result: db "stat_result", 0
pm_n_terminal_size: db "terminal_size", 0

pm_n_O_RDONLY:    db "O_RDONLY", 0
pm_n_O_WRONLY:    db "O_WRONLY", 0
pm_n_O_RDWR:      db "O_RDWR", 0
pm_n_O_ACCMODE:   db "O_ACCMODE", 0
pm_n_O_CREAT:     db "O_CREAT", 0
pm_n_O_EXCL:      db "O_EXCL", 0
pm_n_O_NOCTTY:    db "O_NOCTTY", 0
pm_n_O_TRUNC:     db "O_TRUNC", 0
pm_n_O_APPEND:    db "O_APPEND", 0
pm_n_O_NONBLOCK:  db "O_NONBLOCK", 0
pm_n_O_DIRECTORY: db "O_DIRECTORY", 0
pm_n_O_NOFOLLOW:  db "O_NOFOLLOW", 0
pm_n_O_CLOEXEC:   db "O_CLOEXEC", 0
pm_n_O_TMPFILE:   db "O_TMPFILE", 0
pm_n_F_OK:        db "F_OK", 0
pm_n_R_OK:        db "R_OK", 0
pm_n_W_OK:        db "W_OK", 0
pm_n_X_OK:        db "X_OK", 0
pm_n_WNOHANG:     db "WNOHANG", 0
pm_n_WUNTRACED:   db "WUNTRACED", 0
pm_n_WCONTINUED:  db "WCONTINUED", 0

; --- stat_result ---
sr_name:   db "os.stat_result", 0
sr_f0:  db "st_mode", 0
sr_f1:  db "st_ino", 0
sr_f2:  db "st_dev", 0
sr_f3:  db "st_nlink", 0
sr_f4:  db "st_uid", 0
sr_f5:  db "st_gid", 0
sr_f6:  db "st_size", 0
sr_f7:  db "st_atime", 0
sr_f8:  db "st_mtime", 0
sr_f9:  db "st_ctime", 0
sr_f10: db "st_atime_ns", 0
sr_f11: db "st_mtime_ns", 0
sr_f12: db "st_ctime_ns", 0
sr_f13: db "st_blksize", 0
sr_f14: db "st_blocks", 0
sr_f15: db "st_rdev", 0

align 8
; The three timestamps have TWO storages, as CPython's do: slots 7..9 hold the
; whole seconds and are what the SEQUENCE shows, and slots 16..18 hold the
; float with the fractional part and are what the NAMES resolve to.
; os.stat(p)[8] is an int and os.stat(p).st_mtime is a float, and in CPython
; too they are different objects for the same field.
;
; That is why st_atime, st_mtime and st_ctime appear twice, and why the float
; rows come FIRST: structseq_getattr matches by name and takes the first row
; it finds, while structseq_repr matches by index and finds whichever row
; carries the index it is printing.  So a name resolves to the float and the
; repr prints the whole second, which is what CPython shows.
sr_fields:
    dq sr_f7, 16
    dq sr_f8, 17
    dq sr_f9, 18
    dq sr_f0, 0
    dq sr_f1, 1
    dq sr_f2, 2
    dq sr_f3, 3
    dq sr_f4, 4
    dq sr_f5, 5
    dq sr_f6, 6
    dq sr_f7, 7
    dq sr_f8, 8
    dq sr_f9, 9
    dq sr_f10, 10
    dq sr_f11, 11
    dq sr_f12, 12
    dq sr_f13, 13
    dq sr_f14, 14
    dq sr_f15, 15

align 8
sr_desc:
    dq 10                   ; n_in_sequence: the ten os.stat() shows
    dq 19                   ; n_fields: plus nine reachable by name only
    dq sr_fields

; --- uname_result ---
un_name: db "posix.uname_result", 0
un_f0:   db "sysname", 0
un_f1:   db "nodename", 0
un_f2:   db "release", 0
un_f3:   db "version", 0
un_f4:   db "machine", 0

align 8
un_fields:
    dq un_f0, 0
    dq un_f1, 1
    dq un_f2, 2
    dq un_f3, 3
    dq un_f4, 4

align 8
un_desc:
    dq 5
    dq 5
    dq un_fields

; --- terminal_size ---
ts_name: db "os.terminal_size", 0
ts_f0:   db "columns", 0
ts_f1:   db "lines", 0

align 8
ts_fields:
    dq ts_f0, 0
    dq ts_f1, 1

align 8
ts_desc:
    dq 2
    dq 2
    dq ts_fields

section .data
align 8
global stat_result_type
stat_result_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq sr_name                  ; tp_name
    ; tp_basicsize: the header plus the named-only tail.  Nine now, not six:
    ; the three timestamps have a second storage for their float form, so
    ; os.stat(p)[8] can stay the int CPython puts there.  This has to move
    ; with sr_desc's n_fields, or the last fields are written past the end --
    ; which shows up as a neighbouring field reading as the wrong type, and
    ; then as a double free.
    dq PyTupleObject_size + 9*8 ; tp_basicsize
    dq structseq_dealloc        ; tp_dealloc
    dq structseq_repr           ; tp_repr
    dq structseq_repr           ; tp_str
    dq 0                        ; tp_hash          } copied from tuple_type by
    dq 0                        ; tp_call          } structseq_init_type
    dq structseq_getattr        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_TUPLE_SUBCLASS | TYPE_FLAG_MUTABLE_TYPE ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq sr_desc                  ; STRUCTSEQ_DESC

align 8
global uname_result_type
uname_result_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq un_name
    dq PyTupleObject_size
    dq structseq_dealloc
    dq structseq_repr
    dq structseq_repr
    dq 0
    dq 0
    dq structseq_getattr
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_TUPLE_SUBCLASS | TYPE_FLAG_MUTABLE_TYPE
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq un_desc                  ; STRUCTSEQ_DESC, one qword past the type

align 8
global terminal_size_type
terminal_size_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq ts_name
    dq PyTupleObject_size
    dq structseq_dealloc
    dq structseq_repr
    dq structseq_repr
    dq 0
    dq 0
    dq structseq_getattr
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq TYPE_FLAG_TUPLE_SUBCLASS | TYPE_FLAG_MUTABLE_TYPE
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq ts_desc                  ; STRUCTSEQ_DESC, one qword past the type

section .rodata
align 8
psr_1e9: dq 0x41cdcd6500000000     ; 1e9 as IEEE 754 double

