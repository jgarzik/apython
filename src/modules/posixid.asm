;; ============================================================================
;; posixid.asm -- who the process is, what it may do, and the numbers it is
;; described by.
;;
;; The credential and process-group calls, the resource queries
;; (sched_getaffinity, cpu_count, sysconf, times), additional descriptor and
;; filesystem calls (pread, pwrite, sendfile, fchdir, statvfs,
;; get_terminal_size, pipe2, getrandom, mkfifo), and the constant blocks
;; -- O_*, EX_*, ST_*, SCHED_*, PRIO_*, SEEK_*, GRND_*, RTLD_*, RWF_*,
;; POSIX_FADV_*, CLD_*, P_* -- registered into posix alongside posixdir.asm.
;;
;; lib/os.py is CPython's verbatim file, so nearly all of this surfaces under
;; its own name the moment it is here: os.cpu_count, os.get_terminal_size,
;; os.times and the rest are thin wrappers or plain re-exports.
;;
;; The constants are a TABLE rather than a run of MODULE_ADD_INT calls, the
;; way socket.asm's SKCONST table is: one line per constant, the name derived
;; from the symbol, and no chance of a name and a value drifting apart.
;; ============================================================================

%include "src/include/object.inc"
%include "src/include/macros.inc"
%include "src/include/value.inc"
%include "attach.inc"

extern dict_set_str
extern posix_int_arg
extern set_oserror
extern posix_set_missing
extern list_new
extern list_append
extern tuple_new
extern str_from_cstr_heap
extern none_singleton
extern obj_decref
extern obj_dealloc
extern dict_set
extern dict_new
extern ap_malloc
extern ap_free
extern exc_TypeError_type
extern exc_ValueError_type
extern set_exception
extern builtin_type_new
extern structseq_new
extern terminal_size_type
extern structseq_init_type
extern structseq_dealloc
extern structseq_repr
extern structseq_getattr
extern type_type
extern sys_ioctl
extern sys_getrandom
extern sys_pipe2
extern str_type
extern ap_strcmp
extern sysconf
extern __errno_location
extern obj_as_index
extern exc_OverflowError_type
extern set_type_error_counted
extern get_iterator
extern call_iternext
extern structseq_set
extern tuple_type
extern list_type
extern getpgid
extern getsid
extern setreuid
extern setregid
extern seteuid
extern setegid
extern getresuid
extern getresgid
extern setresuid
extern setresgid
extern setgroups
extern initgroups
extern getgrouplist
extern sched_yield
extern sched_get_priority_min
extern sched_get_priority_max
extern sched_getscheduler
extern sched_setscheduler
extern sched_getparam
extern sched_setparam
extern sched_rr_get_interval
extern sched_setaffinity

;; The syscalls this file is the only user of.  runtime.asm holds the ones
;; more than one module wants; these are spelled here, beside the functions
;; that make them, rather than at a distance from their only caller.
SYS_getpid          equ 39
SYS_times           equ 100
SYS_getuid          equ 102
SYS_getgid          equ 104
SYS_setuid          equ 105
SYS_setgid          equ 106
SYS_geteuid         equ 107
SYS_getegid         equ 108
SYS_setpgid         equ 109
SYS_getppid         equ 110
SYS_getpgrp         equ 111
SYS_getgroups       equ 115
SYS_getpriority     equ 140
SYS_setpriority     equ 141
SYS_sched_getaffinity equ 204
SYS_pread64         equ 17
SYS_pwrite64        equ 18
SYS_sendfile        equ 40
SYS_fchdir          equ 81
SYS_mknod           equ 133
SYS_statfs          equ 137

section .text

;; ============================================================================
;; POSIXID_NOARG name, syscall_number, clinic_name
;;   -> the int the kernel answers with
;;
;; getuid and its eight siblings: no arguments, and a result that cannot
;; fail.  POSIX says so for every one of them, which is why there is no
;; POSIX_CHECK here -- getuid(2) has no error return at all, and a check
;; against -4095 would turn a uid of 4294963201 into an exception.
;; ============================================================================
%macro POSIXID_NOARG 3          ; %1 = function, %2 = syscall, %3 = its name
DEF_FUNC %1, 16
    test rsi, rsi
    jnz %%bad_arity
    mov rax, %2
    syscall
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
%%bad_arity:
    SET_EXC exc_TypeError_type, "function takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC %1
%endmacro

POSIXID_NOARG posixid_getuid,  SYS_getuid,  "getuid"
POSIXID_NOARG posixid_geteuid, SYS_geteuid, "geteuid"
POSIXID_NOARG posixid_getgid,  SYS_getgid,  "getgid"
POSIXID_NOARG posixid_getegid, SYS_getegid, "getegid"
POSIXID_NOARG posixid_getppid, SYS_getppid, "getppid"
POSIXID_NOARG posixid_getpgrp, SYS_getpgrp, "getpgrp"

;; ============================================================================
;; POSIXID_INT1 name, syscall_number, clinic_name
;;   -> None; the one-integer setters, which DO fail
;; Fails: 0
;; ============================================================================
%macro POSIXID_INT1 3
DEF_FUNC %1, 16
    test rsi, rsi
    jz %%argerr
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 %%fail
    mov rdi, rax
    mov rax, %2
    syscall
    cmp rax, -4095
    jb %%ok
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
%%fail:
    xor eax, eax
    leave
    ret
%%ok:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
%%argerr:
    PM_MISSING %3, "id", 1, %%fail
END_FUNC %1
%endmacro

%macro PM_MISSING 4             ; %4 = the caller's error exit
    CSTRING rdi, %1
    CSTRING rsi, %2
    mov edx, %3
    call posix_set_missing      ; err: it always fails; %4 is where that goes
    jmp %4
%endmacro

;; posixid_setuid(uid) -> None
;; Fails: 0
DEF_FUNC posixid_setuid, 16
    cmp rsi, 1
    jne .su_argerr
    mov rdi, [rdi]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .su_fail
    mov rdi, rax
    mov eax, SYS_setuid
    syscall
    cmp rax, -4095
    jb .su_ok
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
.su_fail:
    xor eax, eax
    leave
    ret
.su_ok:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.su_argerr:
    PM_MISSING "setuid", "uid", 1, .su_fail
END_FUNC posixid_setuid

;; posixid_setgid(gid) -> None
;; Fails: 0
DEF_FUNC posixid_setgid, 16
    cmp rsi, 1
    jne .sg_argerr
    mov rdi, [rdi]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .sg_fail
    mov rdi, rax
    mov eax, SYS_setgid
    syscall
    cmp rax, -4095
    jb .sg_ok
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
.sg_fail:
    xor eax, eax
    leave
    ret
.sg_ok:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.sg_argerr:
    PM_MISSING "setgid", "gid", 1, .sg_fail
END_FUNC posixid_setgid

;; ============================================================================
;; posixid_setpgid(pid, pgrp) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC posixid_setpgid, 24
    push rbx
    cmp rsi, 2
    jne .spg_args
    mov rbx, rdi
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .spg_fail
    push rax
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .spg_fail_pop
    pop rsi
    mov rdi, rax
    mov rax, SYS_setpgid
    syscall
    cmp rax, -4095
    jb .spg_ok
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .spg_fail
.spg_ok:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.spg_args:
    FAIL exc_TypeError_type, "setpgid expected 2 arguments", .spg_fail
.spg_fail_pop:
    pop rcx                         ; the pgrp parked across the conversion
.spg_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC posixid_setpgid

;; ============================================================================
;; posixid_getgroups() -> the supplementary group list
;;
;; getgroups(2) twice: once with a zero size to learn the count, once to
;; fetch them.  NGROUPS_MAX is 65536 on Linux, so the buffer is allocated
;; rather than put on the stack.
;; Fails: 0
;; ============================================================================
GG_N    equ 8
GG_BUF  equ 16
GG_OUT  equ 24
GG_I    equ 32
GG_FRAME equ 40             ; + 1 push = 48, 16-aligned
DEF_FUNC posixid_getgroups, GG_FRAME
    push rbx
    test rsi, rsi
    jnz .gg_arity
    xor edi, edi
    xor esi, esi
    mov rax, SYS_getgroups
    syscall
    cmp rax, -4095
    jb .gg_have_n
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .gg_fail
.gg_have_n:
    mov [rbp - GG_N], rax
    lea rdi, [rax*4 + 8]
    call ap_malloc
    test rax, rax
    jz .gg_fail
    mov [rbp - GG_BUF], rax
    mov rdi, [rbp - GG_N]
    mov rsi, rax
    mov rax, SYS_getgroups
    syscall
    cmp rax, -4095
    jb .gg_got
    push rax
    push rax
    mov rdi, [rbp - GG_BUF]
    call ap_free
    pop rdi
    pop rdi
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .gg_fail
.gg_got:
    mov [rbp - GG_N], rax
    mov rdi, rax
    call list_new
    test rax, rax
    jz .gg_freefail
    mov [rbp - GG_OUT], rax
    mov qword [rbp - GG_I], 0
.gg_loop:
    mov rcx, [rbp - GG_I]
    cmp rcx, [rbp - GG_N]
    jae .gg_done
    mov rdx, [rbp - GG_BUF]
    mov edi, [rdx + rcx*4]
    call val_from_i64
    mov rdi, [rbp - GG_OUT]
    mov rsi, rax
    call list_append          ; err: a list built here is not being sorted
    inc qword [rbp - GG_I]
    jmp .gg_loop
.gg_done:
    mov rdi, [rbp - GG_BUF]
    call ap_free
    mov rax, [rbp - GG_OUT]
    pop rbx
    leave
    ret
.gg_freefail:
    mov rdi, [rbp - GG_BUF]
    call ap_free
.gg_fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.gg_arity:
    SET_EXC exc_TypeError_type, "getgroups() takes no arguments"
    jmp .gg_fail
END_FUNC posixid_getgroups

;; ============================================================================
;; posixid_sched_getaffinity(pid) -> the set of CPUs the process may run on
;;
;; A set, as CPython's is.  The mask is a bit per CPU in a fixed-size buffer;
;; 128 bytes covers 1024 processors, which is what CPython's own default
;; cpu_set_t does before it starts doubling.
;; Fails: 0
;; ============================================================================
SGA_MASK  equ 128
SGA_SET   equ SGA_MASK + 8
SGA_I     equ SGA_MASK + 16
SGA_BITS  equ SGA_MASK + 24     ; how many bits the kernel actually wrote
SGA_FRAME equ SGA_MASK + 32     ; + 1 push = 168... 160 + 8 = 168, 8 mod 16
extern set_new
extern set_add
DEF_FUNC posixid_sched_getaffinity, SGA_FRAME
    push rbx
    xor ebx, ebx
    test rsi, rsi
    jz .sga_have_pid
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .sga_fail
    mov rbx, rax
.sga_have_pid:
    mov rdi, rbx
    mov esi, SGA_MASK
    lea rdx, [rbp - SGA_MASK]
    mov rax, SYS_sched_getaffinity
    syscall
    cmp rax, -4095
    jb .sga_got
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .sga_fail
.sga_got:
    ; The kernel answers how many BYTES it wrote, and leaves the rest of the
    ; buffer alone -- so scanning the whole 128 counted whatever was on the
    ; stack.  This machine reported 267 processors.
    shl rax, 3
    mov [rbp - SGA_BITS], rax
    xor edi, edi
    call set_new
    test rax, rax
    jz .sga_fail
    mov [rbp - SGA_SET], rax
    mov qword [rbp - SGA_I], 0
.sga_loop:
    mov rcx, [rbp - SGA_I]
    cmp rcx, [rbp - SGA_BITS]
    jae .sga_done
    mov rdx, rcx
    shr rdx, 6                      ; which 64-bit word
    mov rax, rcx
    and rax, 63                     ; which bit in it
    lea rsi, [rbp - SGA_MASK]
    mov rsi, [rsi + rdx*8]
    bt rsi, rax
    jnc .sga_next
    mov rdi, rcx
    call val_from_i64
    mov rdi, [rbp - SGA_SET]
    mov rsi, rax
    push rsi
    push rsi
    call set_add              ; err: the key is an int built just above
    pop rdi
    pop rdi
    DECREF_V rdi, rdx
.sga_next:
    inc qword [rbp - SGA_I]
    jmp .sga_loop
.sga_done:
    mov rax, [rbp - SGA_SET]
    pop rbx
    leave
    ret
.sga_fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC posixid_sched_getaffinity

;; ============================================================================
;; posixid_cpu_count() -> how many processors there are, or None
;;
;; CPython counts what sched_getaffinity answers -- the processors this
;; process may actually run on, not the ones the machine has -- and answers
;; None when it cannot tell.  A container with a cpuset sees the cpuset.
;; ============================================================================
CC_MASK  equ 128
CC_WORDS equ CC_MASK + 8        ; how many 64-bit words the kernel wrote
CC_FRAME equ CC_MASK + 16       ; + 1 push = 152, 8 mod 16
DEF_FUNC posixid_cpu_count, CC_FRAME
    push rbx
    xor edi, edi
    mov esi, CC_MASK
    lea rdx, [rbp - CC_MASK]
    mov rax, SYS_sched_getaffinity
    syscall
    cmp rax, -4095
    jae .cc_unknown
    ; Only the bytes the kernel reports are ours to read; see
    ; posixid_sched_getaffinity.
    shr rax, 3
    mov [rbp - CC_WORDS], rax
    xor ebx, ebx
    xor ecx, ecx
.cc_loop:
    cmp rcx, [rbp - CC_WORDS]
    jae .cc_counted
    lea rdx, [rbp - CC_MASK]
    mov rax, [rdx + rcx*8]
    popcnt rax, rax
    add rbx, rax
    inc rcx
    jmp .cc_loop
.cc_counted:
    test rbx, rbx
    jz .cc_unknown
    mov rdi, rbx
    call val_from_i64
    pop rbx
    leave
    ret
.cc_unknown:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
END_FUNC posixid_cpu_count

;; ============================================================================
;; posixid_times() -> os.times_result: user, system, children_user,
;;   children_system, elapsed
;;
;; times(2) counts in clock ticks; CPython divides by sysconf(_SC_CLK_TCK),
;; which is 100 on every Linux this runs on and is a constant of the ABI
;; rather than of the kernel build.
;;
;; A structseq rather than a tuple, because os.py does NOT wrap this one --
;; `os.times` IS `posix.times`, and `os.times().elapsed` is how every caller
;; reads it.
;; Fails: 0
;; ============================================================================
TMS_BUF   equ 32            ; struct tms: four longs
TMS_TUPLE equ 40
TMS_FRAME equ 56            ; + 1 push = 64, 16-aligned
CLK_TCK   equ 100
DEF_FUNC posixid_times, TMS_FRAME
    push rbx
    test rsi, rsi
    jnz .tms_arity
    lea rdi, [rbp - TMS_BUF]
    mov rax, SYS_times
    syscall
    cmp rax, -4095
    jb .tms_ok
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .tms_fail
.tms_ok:
    mov rbx, rax                    ; the elapsed real time, in ticks
    lea rdi, [rel times_result_type]
    call structseq_new
    test rax, rax
    jz .tms_fail
    mov [rbp - TMS_TUPLE], rax
    xor ecx, ecx
.tms_loop:
    cmp rcx, 4
    jae .tms_elapsed
    push rcx
    push rcx
    lea rdx, [rbp - TMS_BUF]
    mov rdi, [rdx + rcx*8]
    call posixid_ticks_to_seconds
    pop rcx
    pop rcx
    mov rdx, [rbp - TMS_TUPLE]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [rdx + rcx*8], rax
    inc rcx
    jmp .tms_loop
.tms_elapsed:
    mov rdi, rbx
    call posixid_ticks_to_seconds
    mov rdx, [rbp - TMS_TUPLE]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [rdx + 32], rax
    mov rax, [rbp - TMS_TUPLE]
    pop rbx
    leave
    ret
.tms_fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.tms_arity:
    SET_EXC exc_TypeError_type, "times() takes no arguments"
    jmp .tms_fail
END_FUNC posixid_times

;; ============================================================================
;; posixid_ticks_to_seconds(rdi = clock ticks) -> rax = a float Value
;; ============================================================================
DEF_FUNC_LOCAL posixid_ticks_to_seconds
    cvtsi2sd xmm0, rdi
    mov eax, CLK_TCK
    cvtsi2sd xmm1, eax
    divsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rcx
    leave
    ret
END_FUNC posixid_ticks_to_seconds

;; ============================================================================
;; posixid_pread(fd, length, offset) -> bytes
;;
;; A read or a write at an explicit offset, leaving the descriptor's own
;; position where it was.  That is the whole point of them, and it is what
;; makes a file readable from two places without a seek between.
;; Fails: 0
;; ============================================================================
extern bytes_new
extern bytes_type
extern bytearray_type
PR_BUF    equ 8
PR_LEN    equ 16
PR_OFF    equ 24
PR_FD     equ 32
PR_FRAME  equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC posixid_pread, PR_FRAME
    push rbx
    cmp rsi, 3
    jne .pr_args
    mov rbx, rdi
    mov rdi, [rbx + 8]
    call posix_int_arg
    ERR_M1 .pr_fail
    test rax, rax
    js .pr_negative
    mov [rbp - PR_LEN], rax
    mov rdi, rax
    call bytes_new
    test rax, rax
    jz .pr_fail
    mov [rbp - PR_BUF], rax
    mov rdi, [rbx + 16]
    call posix_int_arg
    ERR_M1 .pr_fail_buf
    mov [rbp - PR_OFF], rax
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pr_fail_buf
    mov [rbp - PR_FD], rax
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - PR_FD]
    mov rsi, [rbp - PR_BUF]
    add rsi, PyBytesObject.data
    mov rdx, [rbp - PR_LEN]
    mov r10, [rbp - PR_OFF]
    mov eax, SYS_pread64
    syscall
    ALLOW_THREADS_END
    cmp rax, -4095
    jb .pr_read
    push rax
    push rax
    mov rdi, [rbp - PR_BUF]
    call obj_decref
    pop rdi
    pop rdi
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .pr_fail
.pr_read:
    ; Shorter than asked for is ordinary; the object is truncated in place,
    ; which is safe because nothing else has seen it yet.
    mov rdi, [rbp - PR_BUF]
    mov [rdi + PyBytesObject.ob_size], rax
    mov byte [rdi + PyBytesObject.data + rax], 0
    mov rax, rdi
    pop rbx
    leave
    ret
.pr_negative:
    ; CPython answers OSError(EINVAL) here, not ValueError: its clinic takes
    ; the length as a Py_ssize_t and the refusal comes from the call.
    mov edi, 22                     ; EINVAL
    xor esi, esi
    call set_oserror
.pr_fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.pr_args:
    FAIL exc_TypeError_type, "pread expected 3 arguments", .pr_fail
.pr_fail_buf:
    mov rdi, [rbp - PR_BUF]
    call obj_decref
    jmp .pr_fail
END_FUNC posixid_pread

;; ============================================================================
;; posixid_pwrite(fd, data, offset) -> how many bytes went
;; Fails: 0
;; ============================================================================
PW_DATA  equ 8              ; the bytes to write
PW_LEN   equ 16             ; and how many
PW_OFF   equ 24
PW_FD    equ 32
PW_FRAME equ 40             ; + 1 push = 48, 16-aligned
DEF_FUNC posixid_pwrite, PW_FRAME
    push rbx
    cmp rsi, 3
    jne .pw_args
    mov rbx, rdi
    mov rdi, [rbx + 8]
    call posixid_buffer_arg
    ERR_PENDING .pw_fail
    mov [rbp - PW_DATA], rax
    mov [rbp - PW_LEN], rdx
    mov rdi, [rbx + 16]
    call posix_int_arg
    ERR_M1 .pw_fail
    mov [rbp - PW_OFF], rax
    mov rdi, [rbx]
    call posix_int_arg
    ERR_M1 .pw_fail
    mov [rbp - PW_FD], rax
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - PW_FD]
    mov rsi, [rbp - PW_DATA]
    mov rdx, [rbp - PW_LEN]
    mov r10, [rbp - PW_OFF]
    mov eax, SYS_pwrite64
    syscall
    ALLOW_THREADS_END
    cmp rax, -4095
    jb .pw_ok
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .pw_fail
.pw_ok:
    mov rdi, rax
    call val_from_i64
    pop rbx
    leave
    ret
.pw_args:
    FAIL exc_TypeError_type, "pwrite expected 3 arguments", .pw_fail
.pw_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC posixid_pwrite

;; ============================================================================
;; posixid_buffer_arg(rdi = a Value) -> rax = the bytes, rdx = how many
;; bytes and bytearray only, which is what pwrite and sendfile take here.
;; An empty bytearray's storage may be NULL, so 0 alone is not the refusal.
;; Fails: 0?
;; ============================================================================
DEF_FUNC_LOCAL posixid_buffer_arg, 16
    V_TEST_PTR rdi, rcx
    ja .pba_bad
    test rdi, rdi
    jz .pba_bad
    mov rcx, [rdi + PyObject.ob_type]
    lea rax, [rel bytes_type]
    cmp rcx, rax
    je .pba_bytes
    lea rax, [rel bytearray_type]
    cmp rcx, rax
    jne .pba_bad
    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    leave
    ret
.pba_bytes:
    lea rax, [rdi + PyBytesObject.data]
    mov rdx, [rdi + PyBytesObject.ob_size]
    leave
    ret
.pba_bad:
    SET_EXC exc_TypeError_type, "a bytes-like object is required"
    leave                           ; rax = 0
    ret
END_FUNC posixid_buffer_arg

;; posixid_fchdir(fd) -> None -- chdir to an open directory descriptor.
POSIXID_INT1 posixid_fchdir, SYS_fchdir, "fchdir"

;; ============================================================================
;; posixid_sendfile(out_fd, in_fd, offset, count) -> how many bytes moved
;; Supports positional and keyword arguments (out_fd, in_fd, offset, count).
;; Fails: 0
;; ============================================================================
SF_COUNT equ 8
SF_OFFV  equ 16             ; the offset itself, which the kernel updates
SF_OFFP  equ 24             ; a pointer to it, or 0 for "the file position"
SF_IN    equ 32
SF_OUT   equ 40
SF_VOUT  equ 48             ; slot 0: out_fd Value (0 = unset)
SF_VIN   equ 56             ; slot 1: in_fd Value (0 = unset)
SF_VOFF  equ 64             ; slot 2: offset Value (0 = unset)
SF_VCNT  equ 72             ; slot 3: count Value (0 = unset)
SF_ARGS  equ 80
SF_NPOS  equ 88
SF_KWN   equ 96
SF_FRAME equ 104            ; + 3 pushes = 128, 16-aligned
DEF_FUNC posixid_sendfile, SF_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - SF_ARGS], rdi
    mov qword [rbp - SF_VOUT], 0
    mov qword [rbp - SF_VIN], 0
    mov qword [rbp - SF_VOFF], 0
    mov qword [rbp - SF_VCNT], 0

    mov r12, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov r13, rsi                        ; total args
    test r12, r12
    jz .sf_no_kw
    mov rcx, [r12 + PyTupleObject.ob_size]
    sub r13, rcx                        ; r13 = npos
.sf_no_kw:
    mov [rbp - SF_NPOS], r13
    mov [rbp - SF_KWN], r12
    cmp r13, 4
    jg .sf_args
    ; Fill positional slots 0..npos-1
    mov rbx, [rbp - SF_ARGS]
    test r13, r13
    jz .sf_kw_parse
    mov rax, [rbx]
    mov [rbp - SF_VOUT], rax
    cmp r13, 1
    jle .sf_kw_parse
    mov rax, [rbx + 8]
    mov [rbp - SF_VIN], rax
    cmp r13, 2
    jle .sf_kw_parse
    mov rax, [rbx + 16]
    mov [rbp - SF_VOFF], rax
    cmp r13, 3
    jle .sf_kw_parse
    mov rax, [rbx + 24]
    mov [rbp - SF_VCNT], rax

.sf_kw_parse:
    test r12, r12
    jz .sf_check_slots
    xor ebx, ebx                        ; kw index
.sf_kw_loop:
    cmp rbx, [r12 + PyTupleObject.ob_size]
    jge .sf_check_slots
    mov rax, [r12 + PyTupleObject.ob_item]
    mov r13, [rax + rbx*8]              ; kw name str
    mov rcx, [rbp - SF_NPOS]
    add rcx, rbx
    mov rax, [rbp - SF_ARGS]
    mov rdx, [rax + rcx*8]              ; kw value
    push rdx
    sub rsp, 8
    lea rdi, [r13 + PyStrObject.data]
    CSTRING rsi, "out_fd"
    call ap_strcmp
    test eax, eax
    jz .sf_kw_out
    lea rdi, [r13 + PyStrObject.data]
    CSTRING rsi, "in_fd"
    call ap_strcmp
    test eax, eax
    jz .sf_kw_in
    lea rdi, [r13 + PyStrObject.data]
    CSTRING rsi, "offset"
    call ap_strcmp
    test eax, eax
    jz .sf_kw_off
    lea rdi, [r13 + PyStrObject.data]
    CSTRING rsi, "count"
    call ap_strcmp
    test eax, eax
    jz .sf_kw_cnt
    add rsp, 16
    FAIL exc_TypeError_type, "sendfile() got an unexpected keyword argument", .sf_fail
.sf_kw_out:
    add rsp, 8
    pop rdx
    cmp qword [rbp - SF_VOUT], 0
    jne .sf_dup_kw
    mov [rbp - SF_VOUT], rdx
    jmp .sf_kw_next
.sf_kw_in:
    add rsp, 8
    pop rdx
    cmp qword [rbp - SF_VIN], 0
    jne .sf_dup_kw
    mov [rbp - SF_VIN], rdx
    jmp .sf_kw_next
.sf_kw_off:
    add rsp, 8
    pop rdx
    cmp qword [rbp - SF_VOFF], 0
    jne .sf_dup_kw
    mov [rbp - SF_VOFF], rdx
    jmp .sf_kw_next
.sf_kw_cnt:
    add rsp, 8
    pop rdx
    cmp qword [rbp - SF_VCNT], 0
    jne .sf_dup_kw
    mov [rbp - SF_VCNT], rdx
.sf_kw_next:
    inc rbx
    jmp .sf_kw_loop

.sf_check_slots:
    cmp qword [rbp - SF_VOUT], 0
    je .sf_args
    cmp qword [rbp - SF_VIN], 0
    je .sf_args
    cmp qword [rbp - SF_VOFF], 0
    je .sf_args
    cmp qword [rbp - SF_VCNT], 0
    je .sf_args

    mov rdi, [rbp - SF_VCNT]
    call posix_int_arg
    ERR_M1 .sf_fail
    mov [rbp - SF_COUNT], rax
    mov rdi, [rbp - SF_VOFF]
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .sf_no_offset
    call posix_int_arg
    ERR_M1 .sf_fail
    mov [rbp - SF_OFFV], rax
    lea rax, [rbp - SF_OFFV]
    mov [rbp - SF_OFFP], rax
    jmp .sf_have_offset
.sf_no_offset:
    mov qword [rbp - SF_OFFP], 0
.sf_have_offset:
    mov rdi, [rbp - SF_VIN]
    call posix_int_arg
    ERR_M1 .sf_fail
    mov [rbp - SF_IN], rax
    mov rdi, [rbp - SF_VOUT]
    call posix_int_arg
    ERR_M1 .sf_fail
    mov [rbp - SF_OUT], rax
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - SF_OUT]         ; out_fd
    mov rsi, [rbp - SF_IN]          ; in_fd
    mov rdx, [rbp - SF_OFFP]
    mov r10, [rbp - SF_COUNT]
    mov eax, SYS_sendfile
    syscall
    ALLOW_THREADS_END
    cmp rax, -4095
    jb .sf_ok
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .sf_fail
.sf_ok:
    mov rdi, rax
    call val_from_i64
    pop r13
    pop r12
    pop rbx
    leave
    ret
.sf_dup_kw:
    FAIL exc_TypeError_type, "sendfile() got multiple values for argument", .sf_fail
.sf_args:
    FAIL exc_TypeError_type, "sendfile expected 4 arguments", .sf_fail
.sf_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_sendfile

;; ============================================================================
;; posixid_get_terminal_size(fd=1) -> (columns, lines)
;;
;; TIOCGWINSZ, which answers a struct of four u16 -- rows first, then
;; columns.  CPython's os.terminal_size is (columns, lines), the other way
;; round, and getting that backwards is the whole bug this could have.
;;
;; The structseq type is posix.asm's, already built and registered; only the
;; function was missing.
;; Fails: 0
;; ============================================================================
TIOCGWINSZ equ 0x5413
GTS_WS    equ 8             ; struct winsize: four u16
GTS_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC posixid_get_terminal_size, GTS_FRAME
    push rbx
    mov ebx, 1                      ; stdout, as CPython's default is
    test rsi, rsi
    jz .gts_have_fd
    mov rdi, [rdi]
    call posix_int_arg
    ERR_M1 .gts_fail
    mov rbx, rax
.gts_have_fd:
    mov rdi, rbx
    mov esi, TIOCGWINSZ
    lea rdx, [rbp - GTS_WS]
    call sys_ioctl
    cmp rax, -4095
    jb .gts_ok
    mov rdi, rax
    neg rdi
    xor esi, esi
    call set_oserror
    jmp .gts_fail
.gts_ok:
    lea rdi, [rel terminal_size_type]
    call structseq_new
    test rax, rax
    jz .gts_fail
    mov rbx, rax
    lea rcx, [rbp - GTS_WS]
    movzx edi, word [rcx + 2]       ; ws_col
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx], rax
    lea rcx, [rbp - GTS_WS]
    movzx edi, word [rcx]           ; ws_row
    call val_from_i64
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov rax, rbx
    pop rbx
    leave
    ret
.gts_fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC posixid_get_terminal_size

;; ============================================================================
;; PIDCONST value_symbol, value -- one row of the constants table.
;;
;; The name is derived from the symbol, the way socket.asm's SKCONST derives
;; it, so a name and a value cannot drift apart.  The name string goes in a
;; section of its own: emitted here it would land in the middle of the table,
;; where a pointer belongs.
;; ============================================================================
%macro PIDCONST 2
    %defstr %%s %1
    [section .rodata.pidnames]
    %%name: db %%s, 0
    __?SECT?__
    dq %%name, %2
%endmacro

section .rodata
; --- os.times_result ---
tmr_name: db "os.times_result", 0
tmr_f0:   db "user", 0
tmr_f1:   db "system", 0
tmr_f2:   db "children_user", 0
tmr_f3:   db "children_system", 0
tmr_f4:   db "elapsed", 0

align 8
tmr_fields:
    dq tmr_f0, 0
    dq tmr_f1, 1
    dq tmr_f2, 2
    dq tmr_f3, 3
    dq tmr_f4, 4

align 8
tmr_desc:
    dq 5
    dq 5
    dq tmr_fields

section .data
align 8
global times_result_type
times_result_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type
    dq tmr_name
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
    dq TYPE_FLAG_TUPLE_SUBCLASS
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq tmr_desc                 ; STRUCTSEQ_DESC, one qword past the type

section .rodata

align 8
pid_consts:
    ; The open flags posix.asm has no room for.  O_RDONLY and its neighbours
    ; are already there; these are the ones a program asks for by name and
    ; got AttributeError from.
    PIDCONST O_DIRECT, 0o40000
    PIDCONST O_DIRECTORY, 0o200000
    PIDCONST O_NOFOLLOW, 0o400000
    PIDCONST O_NOATIME, 0o1000000
    PIDCONST O_PATH, 0o10000000
    PIDCONST O_TMPFILE, 0o20200000
    PIDCONST O_SYNC, 0o4010000
    PIDCONST O_DSYNC, 0o10000
    PIDCONST O_RSYNC, 0o4010000
    PIDCONST O_ASYNC, 0o20000
    PIDCONST O_NDELAY, 0o4000
    ; 0 on x86-64: off_t is already 64-bit there, so glibc defines it away
    ; and CPython exposes glibc's value rather than the kernel's 0o100000.
    PIDCONST O_LARGEFILE, 0

    ; sysexits.h, which os.py re-exports and which a program uses to exit
    ; with something a shell can read.
    PIDCONST EX_OK, 0
    PIDCONST EX_USAGE, 64
    PIDCONST EX_DATAERR, 65
    PIDCONST EX_NOINPUT, 66
    PIDCONST EX_NOUSER, 67
    PIDCONST EX_NOHOST, 68
    PIDCONST EX_UNAVAILABLE, 69
    PIDCONST EX_SOFTWARE, 70
    PIDCONST EX_OSERR, 71
    PIDCONST EX_OSFILE, 72
    PIDCONST EX_CANTCREAT, 73
    PIDCONST EX_IOERR, 74
    PIDCONST EX_TEMPFAIL, 75
    PIDCONST EX_PROTOCOL, 76
    PIDCONST EX_NOPERM, 77
    PIDCONST EX_CONFIG, 78

    ; statvfs's flag word.  ST_IMMUTABLE is deliberately not here: CPython
    ; does not export it either, and a name this module has and CPython's
    ; does not is as much a divergence as one it lacks.
    PIDCONST ST_RDONLY, 1
    PIDCONST ST_NOSUID, 2
    PIDCONST ST_NODEV, 4
    PIDCONST ST_NOEXEC, 8
    PIDCONST ST_SYNCHRONOUS, 16
    PIDCONST ST_MANDLOCK, 64
    PIDCONST ST_WRITE, 128
    PIDCONST ST_APPEND, 256
    PIDCONST ST_NOATIME, 1024
    PIDCONST ST_NODIRATIME, 2048
    PIDCONST ST_RELATIME, 4096

    PIDCONST SCHED_OTHER, 0
    PIDCONST SCHED_FIFO, 1
    PIDCONST SCHED_RR, 2
    PIDCONST SCHED_BATCH, 3
    PIDCONST SCHED_IDLE, 5
    PIDCONST SCHED_RESET_ON_FORK, 0x40000000

    PIDCONST PRIO_PROCESS, 0
    PIDCONST PRIO_PGRP, 1
    PIDCONST PRIO_USER, 2

    ; The two lseek whences that are not SEEK_SET/CUR/END; a filesystem that
    ; does not support them answers ENXIO, which is the answer and not an
    ; excuse to leave the names out.
    PIDCONST SEEK_DATA, 3
    PIDCONST SEEK_HOLE, 4

    PIDCONST GRND_RANDOM, 2
    PIDCONST GRND_NONBLOCK, 1

    PIDCONST RTLD_LAZY, 1
    PIDCONST RTLD_NOW, 2
    PIDCONST RTLD_GLOBAL, 0x100
    PIDCONST RTLD_LOCAL, 0
    PIDCONST RTLD_NODELETE, 0x1000
    PIDCONST RTLD_NOLOAD, 4
    PIDCONST RTLD_DEEPBIND, 8

    PIDCONST POSIX_FADV_NORMAL, 0
    PIDCONST POSIX_FADV_RANDOM, 1
    PIDCONST POSIX_FADV_SEQUENTIAL, 2
    PIDCONST POSIX_FADV_WILLNEED, 3
    PIDCONST POSIX_FADV_DONTNEED, 4
    PIDCONST POSIX_FADV_NOREUSE, 5

    PIDCONST RWF_DSYNC, 2
    PIDCONST RWF_HIPRI, 1
    PIDCONST RWF_SYNC, 4
    PIDCONST RWF_NOWAIT, 8
    PIDCONST RWF_APPEND, 16

    ; waitid's, and the si_code values it answers with.
    PIDCONST P_ALL, 0
    PIDCONST P_PID, 1
    PIDCONST P_PGID, 2
    PIDCONST P_PIDFD, 3
    PIDCONST WEXITED, 4
    PIDCONST WSTOPPED, 2
    PIDCONST WCONTINUED, 8
    PIDCONST WNOWAIT, 0x01000000
    PIDCONST CLD_EXITED, 1
    PIDCONST CLD_KILLED, 2
    PIDCONST CLD_DUMPED, 3
    PIDCONST CLD_TRAPPED, 4
    PIDCONST CLD_STOPPED, 5
    PIDCONST CLD_CONTINUED, 6

    PIDCONST NGROUPS_MAX, 65536
    PIDCONST TMP_MAX, 238328
    PIDCONST PRIO_PROCESS, 0
    PIDCONST PRIO_PGRP, 1
    PIDCONST PRIO_USER, 2
    PIDCONST CLONE_NEWTIME, 0x00000080
    PIDCONST CLONE_VM, 0x00000100
    PIDCONST CLONE_FS, 0x00000200
    PIDCONST CLONE_FILES, 0x00000400
    PIDCONST CLONE_SIGHAND, 0x00000800
    PIDCONST CLONE_THREAD, 0x00010000
    PIDCONST CLONE_NEWNS, 0x00020000
    PIDCONST CLONE_SYSVSEM, 0x00040000
    PIDCONST CLONE_NEWCGROUP, 0x02000000
    PIDCONST CLONE_NEWUTS, 0x04000000
    PIDCONST CLONE_NEWIPC, 0x08000000
    PIDCONST CLONE_NEWUSER, 0x10000000
    PIDCONST CLONE_NEWPID, 0x20000000
    PIDCONST CLONE_NEWNET, 0x40000000
    dq 0, 0

align 8
pid_sysconf_table:
    PIDCONST SC_ARG_MAX, 0
    PIDCONST SC_CHILD_MAX, 1
    PIDCONST SC_CLK_TCK, 2
    PIDCONST SC_NGROUPS_MAX, 3
    PIDCONST SC_OPEN_MAX, 4
    PIDCONST SC_PAGESIZE, 30
    PIDCONST SC_PAGE_SIZE, 30
    PIDCONST SC_LINE_MAX, 43
    PIDCONST SC_IOV_MAX, 60
    PIDCONST SC_GETGR_R_SIZE_MAX, 69
    PIDCONST SC_GETPW_R_SIZE_MAX, 70
    PIDCONST SC_LOGIN_NAME_MAX, 71
    PIDCONST SC_TTY_NAME_MAX, 72
    PIDCONST SC_THREAD_STACK_MIN, 75
    PIDCONST SC_NPROCESSORS_CONF, 83
    PIDCONST SC_NPROCESSORS_ONLN, 84
    PIDCONST SC_PHYS_PAGES, 85
    PIDCONST SC_AVPHYS_PAGES, 86
    PIDCONST SC_PASS_MAX, 88
    dq 0, 0

section .text

;; ============================================================================
;; posixid_sysconf(name) -> int
;;
;; Accepts a sysconf name str (looked up in pid_sysconf_table) or an integer
;; _SC_* code, and delegates to glibc's sysconf(3).
;; ============================================================================
DEF_FUNC posixid_sysconf, 16
    push rbx
    push r12
    cmp rsi, 1
    jne .psc_args
    mov rbx, [rdi]
    V_TEST_PTR rbx, rax
    ja .psc_int
    test rbx, rbx
    jz .psc_int
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .psc_int
    ; Look up str in pid_sysconf_table
    lea r12, [rel pid_sysconf_table]
.psc_find:
    mov rsi, [r12]
    test rsi, rsi
    jz .psc_unknown
    lea rdi, [rbx + PyStrObject.data]
    call ap_strcmp
    test eax, eax
    jz .psc_found
    add r12, 16
    jmp .psc_find
.psc_found:
    mov rbx, [r12 + 8]
    jmp .psc_call
.psc_int:
    mov rdi, rbx
    call posix_int_arg
    ERR_M1 .psc_fail
    mov rbx, rax
.psc_call:
    call __errno_location
    mov dword [rax], 0
    mov rdi, rbx
    call sysconf
    cmp rax, -1
    jne .psc_ret
    call __errno_location
    mov edi, [rax]
    test edi, edi
    jz .psc_ret_m1
    xor esi, esi
    call set_oserror
    jmp .psc_fail
.psc_ret_m1:
    mov rax, -1
.psc_ret:
    mov rdi, rax
    call val_from_i64
    pop r12
    pop rbx
    leave
    ret
.psc_unknown:
    FAIL exc_ValueError_type, "unrecognized configuration name", .psc_fail
.psc_args:
    FAIL exc_TypeError_type, "sysconf() takes exactly 1 argument", .psc_fail
.psc_fail:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_sysconf

;; ============================================================================
;; posixid_register(rdi = the module dict) -> nothing
;;
;; Everything this file adds to `posix`, called from posix_module_init the
;; way posixdir_register is.  r12 is the dict throughout, because
;; MODULE_ADD_FUNC wants it there.
;; ============================================================================
PIR_ENT   equ 8
PIR_KEY   equ 16
PIR_ROW   equ 24
PIR_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
global posixid_register
extern builtin_func_new
DEF_FUNC posixid_register, PIR_FRAME
    push r12
    push rbx
    mov r12, rdi

    MODULE_ADD_FUNC posixid_getuid,    pid_n_getuid
    MODULE_ADD_FUNC posixid_geteuid,   pid_n_geteuid
    MODULE_ADD_FUNC posixid_getgid,    pid_n_getgid
    MODULE_ADD_FUNC posixid_getegid,   pid_n_getegid
    MODULE_ADD_FUNC posixid_getppid,   pid_n_getppid
    MODULE_ADD_FUNC posixid_getpgrp,   pid_n_getpgrp
    MODULE_ADD_FUNC posixid_setuid,    pid_n_setuid
    MODULE_ADD_FUNC posixid_setgid,    pid_n_setgid
    MODULE_ADD_FUNC posixid_setpgid,   pid_n_setpgid
    MODULE_ADD_FUNC posixid_getgroups, pid_n_getgroups
    MODULE_ADD_FUNC posixid_sched_getaffinity, pid_n_sched_getaffinity
    MODULE_ADD_FUNC posixid_cpu_count, pid_n_cpu_count
    MODULE_ADD_FUNC posixid_times,     pid_n_times
    MODULE_ADD_FUNC posixid_pread,     pid_n_pread
    MODULE_ADD_FUNC posixid_pwrite,    pid_n_pwrite
    MODULE_ADD_FUNC posixid_fchdir,    pid_n_fchdir
    MODULE_ADD_FUNC_KW posixid_sendfile,  pid_n_sendfile
    MODULE_ADD_FUNC posixid_get_terminal_size, pid_n_get_terminal_size
    MODULE_ADD_FUNC posixid_sysconf,   pid_n_sysconf
    MODULE_ADD_FUNC posixid_getpgid,   pid_n_getpgid
    MODULE_ADD_FUNC posixid_getsid,    pid_n_getsid
    MODULE_ADD_FUNC posixid_setpgrp,   pid_n_setpgrp
    MODULE_ADD_FUNC posixid_setreuid,  pid_n_setreuid
    MODULE_ADD_FUNC posixid_setregid,  pid_n_setregid
    MODULE_ADD_FUNC posixid_seteuid,   pid_n_seteuid
    MODULE_ADD_FUNC posixid_setegid,   pid_n_setegid
    MODULE_ADD_FUNC posixid_getresuid, pid_n_getresuid
    MODULE_ADD_FUNC posixid_getresgid, pid_n_getresgid
    MODULE_ADD_FUNC posixid_setresuid, pid_n_setresuid
    MODULE_ADD_FUNC posixid_setresgid, pid_n_setresgid
    MODULE_ADD_FUNC posixid_setgroups, pid_n_setgroups
    MODULE_ADD_FUNC posixid_initgroups, pid_n_initgroups
    MODULE_ADD_FUNC posixid_getgrouplist, pid_n_getgrouplist
    MODULE_ADD_FUNC posixid_sched_yield, pid_n_sched_yield
    MODULE_ADD_FUNC posixid_sched_get_priority_min, pid_n_sched_get_priority_min
    MODULE_ADD_FUNC posixid_sched_get_priority_max, pid_n_sched_get_priority_max
    MODULE_ADD_FUNC posixid_sched_getscheduler, pid_n_sched_getscheduler
    MODULE_ADD_FUNC posixid_sched_setscheduler, pid_n_sched_setscheduler
    MODULE_ADD_FUNC posixid_sched_getparam, pid_n_sched_getparam
    MODULE_ADD_FUNC posixid_sched_setparam, pid_n_sched_setparam
    MODULE_ADD_FUNC posixid_sched_rr_get_interval, pid_n_sched_rr_get_interval
    MODULE_ADD_FUNC posixid_sched_setaffinity, pid_n_sched_setaffinity

    ; Build posix.sysconf_names dict from pid_sysconf_table.
    call dict_new
    test rax, rax
    jz .pir_no_sc
    mov [rbp - PIR_ROW], rax
    lea rbx, [rel pid_sysconf_table]
.pir_sc_loop:
    mov rax, [rbx]
    test rax, rax
    jz .pir_sc_done
    mov rdi, [rbx + 8]
    V_PACK_I64 rdi, rcx
    mov [rbp - PIR_ENT], rdi
    mov rdi, [rbx]
    call str_from_cstr_heap
    test rax, rax
    jz .pir_sc_next
    mov [rbp - PIR_KEY], rax
    mov rdi, [rbp - PIR_ROW]
    mov rsi, rax
    mov rdx, [rbp - PIR_ENT]
    call dict_set_str
    mov rax, [rbp - PIR_ENT]
    DECREF_V rax, rcx
    mov rdi, [rbp - PIR_KEY]
    call obj_decref
.pir_sc_next:
    add rbx, 16
    jmp .pir_sc_loop
.pir_sc_done:
    lea rdi, [rel pid_n_sysconf_names]
    call str_from_cstr_heap
    mov [rbp - PIR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PIR_ROW]
    call dict_set_str
    mov rdi, [rbp - PIR_ROW]
    call obj_decref
    mov rdi, [rbp - PIR_KEY]
    call obj_decref
.pir_no_sc:

    ; os.times returns os.times_result, and `os.times` IS `posix.times` --
    ; nothing in os.py wraps it, so the named fields have to come from here.
    lea rdi, [rel times_result_type]
    call structseq_init_type
    lea rax, [rel times_result_type]
    INCREF rax
    mov [rbp - PIR_ENT], rax
    lea rdi, [rel pid_n_times_result]
    call str_from_cstr_heap
    mov [rbp - PIR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PIR_ENT]
    call dict_set_str
    mov rdi, [rbp - PIR_ENT]
    call obj_decref
    mov rdi, [rbp - PIR_KEY]
    call obj_decref

    ; posix.sched_param structseq (custom tp_call accepts int or 1-seq or kw)
    lea rdi, [rel sched_param_type]
    call structseq_init_type
    lea rax, [rel sched_param_new]
    mov [rel sched_param_type + PyTypeObject.tp_new], rax
    lea rax, [rel sched_param_type]
    INCREF rax
    mov [rbp - PIR_ENT], rax
    lea rdi, [rel pid_n_sched_param]
    call str_from_cstr_heap
    mov [rbp - PIR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PIR_ENT]
    call dict_set_str
    mov rdi, [rbp - PIR_ENT]
    call obj_decref
    mov rdi, [rbp - PIR_KEY]
    call obj_decref

    ; The constants, one table row at a time.
    lea rbx, [rel pid_consts]
.pir_loop:
    mov rax, [rbx]
    test rax, rax
    jz .pir_done
    mov rdi, [rbx + 8]
    V_PACK_I64 rdi, rcx
    mov [rbp - PIR_ENT], rdi
    mov rdi, [rbx]
    call str_from_cstr_heap
    test rax, rax
    jz .pir_next
    mov [rbp - PIR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PIR_ENT]
    call dict_set_str
    mov rax, [rbp - PIR_ENT]
    DECREF_V rax, rcx
    mov rdi, [rbp - PIR_KEY]
    call obj_decref
.pir_next:
    add rbx, 16
    jmp .pir_loop
.pir_done:
    pop rbx
    pop r12
    leave
    ret
END_FUNC posixid_register

section .rodata
pid_n_getuid:    db "getuid", 0
pid_n_geteuid:   db "geteuid", 0
pid_n_getgid:    db "getgid", 0
pid_n_getegid:   db "getegid", 0
pid_n_getppid:   db "getppid", 0
pid_n_getpgrp:   db "getpgrp", 0
pid_n_setuid:    db "setuid", 0
pid_n_setgid:    db "setgid", 0
pid_n_setpgid:   db "setpgid", 0
pid_n_getgroups: db "getgroups", 0
pid_n_sched_getaffinity: db "sched_getaffinity", 0
pid_n_cpu_count: db "cpu_count", 0
pid_n_times:     db "times", 0
pid_n_pread:     db "pread", 0
pid_n_pwrite:    db "pwrite", 0
pid_n_fchdir:    db "fchdir", 0
pid_n_sendfile:  db "sendfile", 0
pid_n_get_terminal_size: db "get_terminal_size", 0
pid_n_sysconf:   db "sysconf", 0
pid_n_sysconf_names: db "sysconf_names", 0
pid_n_times_result: db "times_result", 0
pid_n_getpgid:      db "getpgid", 0
pid_n_getsid:       db "getsid", 0
pid_n_setpgrp:      db "setpgrp", 0
pid_n_setreuid:     db "setreuid", 0
pid_n_setregid:     db "setregid", 0
pid_n_seteuid:      db "seteuid", 0
pid_n_setegid:      db "setegid", 0
pid_n_getresuid:    db "getresuid", 0
pid_n_getresgid:    db "getresgid", 0
pid_n_setresuid:    db "setresuid", 0
pid_n_setresgid:    db "setresgid", 0
pid_n_setgroups:    db "setgroups", 0
pid_n_initgroups:   db "initgroups", 0
pid_n_getgrouplist: db "getgrouplist", 0
pid_n_sched_param:  db "sched_param", 0
pid_n_sched_yield:  db "sched_yield", 0
pid_n_sched_get_priority_min: db "sched_get_priority_min", 0
pid_n_sched_get_priority_max: db "sched_get_priority_max", 0
pid_n_sched_getscheduler: db "sched_getscheduler", 0
pid_n_sched_setscheduler: db "sched_setscheduler", 0
pid_n_sched_getparam: db "sched_getparam", 0
pid_n_sched_setparam: db "sched_setparam", 0
pid_n_sched_rr_get_interval: db "sched_rr_get_interval", 0
pid_n_sched_setaffinity: db "sched_setaffinity", 0
align 8
pid_1e9: dq 1000000000.0

section .data
sp_f0: db "sched_priority", 0
align 8
sp_fields:
    dq sp_f0, 0
    dq 0, 0
sp_desc:
    dq 1
    dq 1
    dq sp_fields
sp_type_name: db "posix.sched_param", 0

align 8
global sched_param_type
sched_param_type:
    dq 0x00000000FFFFFFFF
    dq 0
    dq type_type
    dq sp_type_name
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
    dq TYPE_FLAG_TUPLE_SUBCLASS
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
    dq sp_desc                  ; STRUCTSEQ_DESC, one qword past the type

section .text

;; ============================================================================
;; pid_parse_uid(rdi = Value) -> rax = uid/gid (0xFFFFFFFF for -1), or -2 on err
;; Validates -1 <= val <= 0xFFFFFFFF (OverflowError otherwise).
;; Fails: -2
;; ============================================================================
DEF_FUNC_LOCAL pid_parse_uid, 16
    call obj_as_index
    ERR_M1 .ppu_fail
    cmp rax, -1
    je .ppu_neg1
    jl .ppu_ovf
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    ja .ppu_ovf
    leave
    ret
.ppu_neg1:
    mov eax, 0xFFFFFFFF
    leave
    ret
.ppu_ovf:
    SET_EXC exc_OverflowError_type, "uid/gid out of range"
.ppu_fail:
    mov rax, -2
    leave
    ret
END_FUNC pid_parse_uid

;; pid_ret_errno() -> 0 (sets OSError from errno)
DEF_FUNC_LOCAL pid_ret_errno, 16
    call __errno_location
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    xor eax, eax
    leave
    ret
END_FUNC pid_ret_errno

;; ============================================================================
;; posixid_getpgid(pid) -> int
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL posixid_getpgid, 16
    cmp rsi, 1
    jne .gpi_argerr
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .gpi_fail
    mov edi, eax
    call getpgid
    cmp eax, -1
    je .gpi_err
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.gpi_err:
    call pid_ret_errno
    leave
    ret
.gpi_argerr:
    CSTRING rdi, "getpgid() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.gpi_fail:
    xor eax, eax
    leave
    ret
END_FUNC posixid_getpgid

;; posixid_getsid(pid) -> int
;; Fails: 0
DEF_FUNC_LOCAL posixid_getsid, 16
    cmp rsi, 1
    jne .gsi_argerr
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .gsi_fail
    mov edi, eax
    call getsid
    cmp eax, -1
    je .gsi_err
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.gsi_err:
    call pid_ret_errno
    leave
    ret
.gsi_argerr:
    CSTRING rdi, "getsid() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.gsi_fail:
    xor eax, eax
    leave
    ret
END_FUNC posixid_getsid

;; ============================================================================
;; posixid_setpgrp() -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL posixid_setpgrp, 16
    test rsi, rsi
    jnz .spg_argerr
    mov eax, SYS_setpgid
    xor edi, edi
    xor esi, esi
    syscall
    test rax, rax
    js .spg_oserr
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.spg_oserr:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    xor eax, eax
    leave
    ret
.spg_argerr:
    CSTRING rdi, "setpgrp() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    xor eax, eax
    leave
    ret
END_FUNC posixid_setpgrp

;; ============================================================================
;; posixid_seteuid(euid) / posixid_setegid(egid) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL posixid_seteuid, 16
    cmp rsi, 1
    jne .seu_argerr
    mov rdi, [rdi]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .seu_fail
    mov edi, eax
    call seteuid
    test eax, eax
    js .seu_err
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.seu_err:
    call pid_ret_errno
    leave
    ret
.seu_argerr:
    CSTRING rdi, "seteuid() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.seu_fail:
    xor eax, eax
    leave
    ret
END_FUNC posixid_seteuid

;; posixid_setegid(egid) -> None
;; Fails: 0
DEF_FUNC_LOCAL posixid_setegid, 16
    cmp rsi, 1
    jne .seg_argerr
    mov rdi, [rdi]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .seg_fail
    mov edi, eax
    call setegid
    test eax, eax
    js .seg_err
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.seg_err:
    call pid_ret_errno
    leave
    ret
.seg_argerr:
    CSTRING rdi, "setegid() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.seg_fail:
    xor eax, eax
    leave
    ret
END_FUNC posixid_setegid

;; ============================================================================
;; posixid_setreuid(ruid, euid) / posixid_setregid(rgid, egid) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL posixid_setreuid, 16
    push rbx
    push r12
    cmp rsi, 2
    jne .sru_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .sru_fail
    mov r12, rax
    mov rdi, [rbx + 8]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .sru_fail
    mov edi, r12d
    mov esi, eax
    call setreuid
    test eax, eax
    js .sru_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.sru_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.sru_argerr:
    CSTRING rdi, "setreuid() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.sru_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_setreuid

;; posixid_setregid(rgid, egid) -> None
;; Fails: 0
DEF_FUNC_LOCAL posixid_setregid, 16
    push rbx
    push r12
    cmp rsi, 2
    jne .srg_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .srg_fail
    mov r12, rax
    mov rdi, [rbx + 8]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .srg_fail
    mov edi, r12d
    mov esi, eax
    call setregid
    test eax, eax
    js .srg_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.srg_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.srg_argerr:
    CSTRING rdi, "setregid() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.srg_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_setregid

;; ============================================================================
;; posixid_getresuid() / posixid_getresgid() -> (real, effective, saved)
;; Fails: 0
;; ============================================================================
GRU_R     equ 4
GRU_E     equ 8
GRU_S     equ 12
GRU_TUP   equ 24
GRU_FRAME equ 32            ; + 0 pushes = 32
DEF_FUNC_LOCAL posixid_getresuid, GRU_FRAME
    test rsi, rsi
    jnz .gru_argerr
    lea rdi, [rbp - GRU_R]
    lea rsi, [rbp - GRU_E]
    lea rdx, [rbp - GRU_S]
    call getresuid
    test eax, eax
    js .gru_err
    jmp pid_build_res_tuple
.gru_err:
    call pid_ret_errno
    leave
    ret
.gru_argerr:
    CSTRING rdi, "getresuid() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    xor eax, eax
    leave
    ret
END_FUNC posixid_getresuid

;; posixid_getresgid() -> (real, effective, saved)
;; Fails: 0
DEF_FUNC_LOCAL posixid_getresgid, GRU_FRAME
    test rsi, rsi
    jnz .grg_argerr
    lea rdi, [rbp - GRU_R]
    lea rsi, [rbp - GRU_E]
    lea rdx, [rbp - GRU_S]
    call getresgid
    test eax, eax
    js .grg_err
    jmp pid_build_res_tuple
.grg_err:
    call pid_ret_errno
    leave
    ret
.grg_argerr:
    CSTRING rdi, "getresgid() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    xor eax, eax
    leave
    ret
END_FUNC posixid_getresgid

; Shared tail for getresuid / getresgid (shares GRU_* frame layout)
pid_build_res_tuple:
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .pbrt_fail
    mov [rbp - GRU_TUP], rax
    mov edi, [rbp - GRU_R]
    call val_from_i64
    mov rcx, [rbp - GRU_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov edi, [rbp - GRU_E]
    call val_from_i64
    mov rcx, [rbp - GRU_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 8], rax
    mov edi, [rbp - GRU_S]
    call val_from_i64
    mov rcx, [rbp - GRU_TUP]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + 16], rax
    mov rax, [rbp - GRU_TUP]
    leave
    ret
.pbrt_fail:
    xor eax, eax
    leave
    ret

;; ============================================================================
;; posixid_setresuid(r, e, s) / posixid_setresgid(r, e, s) -> None
;; Fails: 0
;; ============================================================================
SRES_R     equ 8
SRES_E     equ 16
SRES_FRAME equ 16           ; + 2 pushes = 32
DEF_FUNC_LOCAL posixid_setresuid, SRES_FRAME
    push rbx
    push r12
    cmp rsi, 3
    jne .srsu_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .srsu_fail
    mov [rbp - SRES_R], rax
    mov rdi, [rbx + 8]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .srsu_fail
    mov [rbp - SRES_E], rax
    mov rdi, [rbx + 16]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .srsu_fail
    mov edi, [rbp - SRES_R]
    mov esi, [rbp - SRES_E]
    mov edx, eax
    call setresuid
    test eax, eax
    js .srsu_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.srsu_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.srsu_argerr:
    CSTRING rdi, "setresuid() takes exactly 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.srsu_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_setresuid

;; posixid_setresgid(r, e, s) -> None
;; Fails: 0
DEF_FUNC_LOCAL posixid_setresgid, SRES_FRAME
    push rbx
    push r12
    cmp rsi, 3
    jne .srsg_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .srsg_fail
    mov [rbp - SRES_R], rax
    mov rdi, [rbx + 8]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .srsg_fail
    mov [rbp - SRES_E], rax
    mov rdi, [rbx + 16]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .srsg_fail
    mov edi, [rbp - SRES_R]
    mov esi, [rbp - SRES_E]
    mov edx, eax
    call setresgid
    test eax, eax
    js .srsg_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.srsg_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.srsg_argerr:
    CSTRING rdi, "setresgid() takes exactly 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.srsg_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_setresgid

;; ============================================================================
;; posixid_setgroups(groups) -> None
;; Fails: 0
;; ============================================================================
SGR_ITER  equ 8
SGR_BUF   equ 16
SGR_CAP   equ 24
SGR_CNT   equ 32
SGR_FRAME equ 48            ; + 2 pushes = 64
DEF_FUNC_LOCAL posixid_setgroups, SGR_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .sgr_argerr
    mov rbx, rdi                ; save args pointer before ap_malloc!
    mov qword [rbp - SGR_BUF], 0
    mov qword [rbp - SGR_CNT], 0
    mov qword [rbp - SGR_CAP], 64
    mov edi, 64 * 4
    call ap_malloc
    test rax, rax
    jz .sgr_fail
    mov [rbp - SGR_BUF], rax

    mov rdi, [rbx]
    call get_iterator
    ERR_NULL .sgr_fail_buf
    mov [rbp - SGR_ITER], rax
    mov r12, rax
.sgr_loop:
    mov rdi, r12
    call call_iternext          ; err: pending exc checked at .sgr_done_iter
    test rax, rax
    jz .sgr_done_iter
    mov rbx, rax
    mov rdi, rax
    call pid_parse_uid          ; err: -2 checked after decref
    push rax
    push rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    pop rax
    pop rax
    cmp rax, -2
    je .sgr_fail_iter
    mov rcx, [rbp - SGR_CNT]
    cmp rcx, [rbp - SGR_CAP]
    jl .sgr_store
    ; Grow buffer x2
    mov rdx, [rbp - SGR_CAP]
    shl rdx, 1
    cmp rdx, 65536
    jg .sgr_ovf
    push rax
    push rdx
    mov rdi, rdx
    shl rdi, 2
    call ap_malloc
    pop rdx
    pop r8
    test rax, rax
    jz .sgr_fail_iter
    ; copy old
    mov rsi, [rbp - SGR_BUF]
    mov rdi, rax
    mov rcx, [rbp - SGR_CNT]
    rep movsd
    push rax
    push r8
    mov rdi, [rbp - SGR_BUF]
    call ap_free
    pop rax
    pop r9
    mov [rbp - SGR_BUF], r9
    mov [rbp - SGR_CAP], rdx
    mov rcx, [rbp - SGR_CNT]
.sgr_store:
    mov rdx, [rbp - SGR_BUF]
    mov [rdx + rcx*4], eax
    inc qword [rbp - SGR_CNT]
    jmp .sgr_loop
.sgr_done_iter:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .sgr_fail_iter
    mov rdi, r12
    call obj_decref
    mov rdi, [rbp - SGR_CNT]
    mov rsi, [rbp - SGR_BUF]
    call setgroups
    push rax
    push rax
    mov rdi, [rbp - SGR_BUF]
    call ap_free
    pop rax
    pop rax
    test eax, eax
    js .sgr_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.sgr_ovf:
    SET_EXC exc_ValueError_type, "too many groups"
.sgr_fail_iter:
    mov rdi, r12
    call obj_decref
.sgr_fail_buf:
    mov rdi, [rbp - SGR_BUF]
    test rdi, rdi
    jz .sgr_fail
    call ap_free
    jmp .sgr_fail
.sgr_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.sgr_argerr:
    CSTRING rdi, "setgroups() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.sgr_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_setgroups

;; ============================================================================
;; posixid_initgroups(username, gid) -> None
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL posixid_initgroups, 16
    push rbx
    push r12
    cmp rsi, 2
    jne .ig_argerr
    mov rbx, rdi
    mov r12, [rbx]
    V_TEST_PTR r12, rax
    ja .ig_type
    mov rax, [r12 + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .ig_type
    mov rdi, [rbx + 8]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .ig_fail
    lea rdi, [r12 + PyStrObject.data]
    mov esi, eax
    call initgroups
    test eax, eax
    js .ig_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.ig_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.ig_type:
    SET_EXC exc_TypeError_type, "initgroups() argument 1 must be str"
    jmp .ig_fail
.ig_argerr:
    CSTRING rdi, "initgroups() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.ig_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_initgroups

;; ============================================================================
;; posixid_getgrouplist(user, group) -> list of gids
;; Fails: 0
;; ============================================================================
GGL_USER  equ 8
GGL_GID   equ 16
GGL_NG    equ 24
GGL_BUF   equ 32
GGL_LIST  equ 40
GGL_FRAME equ 48            ; + 2 pushes = 64
DEF_FUNC_LOCAL posixid_getgrouplist, GGL_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .ggl_argerr
    mov rbx, rdi
    mov r12, [rbx]
    V_TEST_PTR r12, rax
    ja .ggl_type
    mov rax, [r12 + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .ggl_type
    mov [rbp - GGL_USER], r12
    mov rdi, [rbx + 8]
    call pid_parse_uid          ; err: -2 checked below
    cmp rax, -2
    je .ggl_fail
    mov [rbp - GGL_GID], rax

    mov dword [rbp - GGL_NG], 64
    mov edi, 64 * 4
    call ap_malloc
    test rax, rax
    jz .ggl_fail
    mov [rbp - GGL_BUF], rax

.ggl_try:
    mov rdi, [rbp - GGL_USER]
    lea rdi, [rdi + PyStrObject.data]
    mov esi, [rbp - GGL_GID]
    mov rdx, [rbp - GGL_BUF]
    lea rcx, [rbp - GGL_NG]
    call getgrouplist
    cmp eax, -1
    jne .ggl_have
    ; Buffer too small: GGL_NG now holds required count
    mov rdi, [rbp - GGL_BUF]
    call ap_free
    mov eax, [rbp - GGL_NG]
    test eax, eax
    jle .ggl_err
    movsxd rdi, eax
    shl rdi, 2
    call ap_malloc
    test rax, rax
    jz .ggl_fail
    mov [rbp - GGL_BUF], rax
    jmp .ggl_try

.ggl_have:
    mov r12d, [rbp - GGL_NG]
    xor edi, edi
    call list_new
    test rax, rax
    jz .ggl_free_fail
    mov [rbp - GGL_LIST], rax
    xor ebx, ebx
.ggl_loop:
    cmp ebx, r12d
    jge .ggl_done
    mov rax, [rbp - GGL_BUF]
    mov edi, [rax + rbx*4]
    call val_from_i64
    push rax
    push rax
    mov rdi, [rbp - GGL_LIST]
    mov rsi, rax
    call list_append            ; err: OOM-only on plain list
    pop rdi
    pop rax
    DECREF_V rdi, rcx
    inc ebx
    jmp .ggl_loop
.ggl_done:
    mov rdi, [rbp - GGL_BUF]
    call ap_free
    mov rax, [rbp - GGL_LIST]
    pop r12
    pop rbx
    leave
    ret
.ggl_free_fail:
    mov rdi, [rbp - GGL_BUF]
    call ap_free
    jmp .ggl_fail
.ggl_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.ggl_type:
    SET_EXC exc_TypeError_type, "getgrouplist() argument 1 must be str"
    jmp .ggl_fail
.ggl_argerr:
    CSTRING rdi, "getgrouplist() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.ggl_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_getgrouplist

;; ============================================================================
;; sched_param_new(rdi = self_type, rsi = args, rdx = nargs) -> sched_param
;; Accepts sched_param(prio), sched_param(sched_priority=prio), or 1-sequence.
;; Fails: 0
;; ============================================================================
SPN_VAL   equ 8
SPN_FRAME equ 16            ; + 2 pushes = 32
DEF_FUNC_LOCAL sched_param_new, SPN_FRAME
    push rbx
    push r12
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    cmp rdx, 1
    je .spn_arity_ok
    cmp rdx, 2
    jne .spn_argerr
    ; 2-arg form (sequence, dict) used by structseq.__reduce__ / pickle
    test rax, rax
    jnz .spn_argerr
.spn_arity_ok:
    test rax, rax
    jz .spn_pos
    ; 1 keyword arg: must be "sched_priority"
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdi, [rcx]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING r8, "sched_priority"
    push rsi
    push rsi
    mov rsi, r8
    call ap_strcmp
    pop rsi
    pop rsi
    test eax, eax
    jnz .spn_badkw
    mov rdi, [rsi]
    jmp .spn_store
.spn_pos:
    mov rdi, [rsi]
    ; Also accept a 1-element tuple/list (for copy/pickle/structseq parity)
    V_TEST_PTR rdi, rcx
    ja .spn_store
    mov rcx, [rdi + PyObject.ob_type]
    lea r8, [rel tuple_type]
    cmp rcx, r8
    je .spn_seq
    lea r8, [rel list_type]
    cmp rcx, r8
    jne .spn_store
.spn_seq:
    cmp qword [rdi + PyTupleObject.ob_size], 1
    jne .spn_seqlen
    mov rcx, [rdi + PyTupleObject.ob_item]
    mov rdi, [rcx]
.spn_store:
    ; CPython's sched_param stores any Python value (e.g. None, int) verbatim
    mov [rbp - SPN_VAL], rdi
    lea rdi, [rel sched_param_type]
    call structseq_new
    test rax, rax
    jz .spn_fail
    mov rbx, rax
    mov rdx, [rbp - SPN_VAL]
    INCREF_V rdx, rcx
    mov rdi, rbx
    xor esi, esi
    call structseq_set
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.spn_seqlen:
    SET_EXC exc_TypeError_type, "sched_param() takes a 1-sequence"
    jmp .spn_fail
.spn_badkw:
    SET_EXC exc_TypeError_type, "sched_param() got an unexpected keyword argument"
    jmp .spn_fail
.spn_ovf:
    SET_EXC exc_OverflowError_type, "sched_priority out of range"
    jmp .spn_fail
.spn_argerr:
    SET_EXC exc_TypeError_type, "sched_param() takes exactly 1 argument"
.spn_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sched_param_new

;; pid_extract_sched_param(rdi = Value) -> eax = priority, edx = 0 / -1
;; Fails: 0
DEF_FUNC_LOCAL pid_extract_sched_param, 16
    V_TEST_PTR rdi, rax
    ja .pesp_type
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel sched_param_type]
    cmp rax, rcx
    jne .pesp_type
    mov rcx, [rdi + PyTupleObject.ob_item]
    mov rdi, [rcx]
    call obj_as_index
    ERR_M1 .pesp_fail
    movsxd rcx, eax
    cmp rax, rcx
    jne .pesp_ovf
    xor edx, edx
    leave
    ret
.pesp_ovf:
    SET_EXC exc_OverflowError_type, "signed integer is greater than maximum"
    jmp .pesp_fail
.pesp_type:
    SET_EXC exc_TypeError_type, "param must be a sched_param object"
.pesp_fail:
    mov edx, -1
    leave
    ret
END_FUNC pid_extract_sched_param

;; posixid_sched_yield() -> None
;; Fails: 0
DEF_FUNC_LOCAL posixid_sched_yield, 16
    test rsi, rsi
    jnz .sy_argerr
    call sched_yield
    test eax, eax
    js .sy_err
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.sy_err:
    call pid_ret_errno
    leave
    ret
.sy_argerr:
    CSTRING rdi, "sched_yield() takes no arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    xor eax, eax
    leave
    ret
END_FUNC posixid_sched_yield

;; posixid_sched_get_priority_min(policy) -> int
;; Fails: 0
DEF_FUNC_LOCAL posixid_sched_get_priority_min, 16
    cmp rsi, 1
    jne .spmin_argerr
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .spmin_fail
    mov edi, eax
    call sched_get_priority_min
    cmp eax, -1
    je .spmin_err
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.spmin_err:
    call pid_ret_errno
    leave
    ret
.spmin_argerr:
    CSTRING rdi, "sched_get_priority_min() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.spmin_fail:
    xor eax, eax
    leave
    ret
END_FUNC posixid_sched_get_priority_min

;; posixid_sched_get_priority_max(policy) -> int
;; Fails: 0
DEF_FUNC_LOCAL posixid_sched_get_priority_max, 16
    cmp rsi, 1
    jne .spmax_argerr
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .spmax_fail
    mov edi, eax
    call sched_get_priority_max
    cmp eax, -1
    je .spmax_err
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.spmax_err:
    call pid_ret_errno
    leave
    ret
.spmax_argerr:
    CSTRING rdi, "sched_get_priority_max() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.spmax_fail:
    xor eax, eax
    leave
    ret
END_FUNC posixid_sched_get_priority_max

;; posixid_sched_getscheduler(pid) -> int
;; Fails: 0
DEF_FUNC_LOCAL posixid_sched_getscheduler, 16
    cmp rsi, 1
    jne .sgs_argerr
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .sgs_fail
    mov edi, eax
    call sched_getscheduler
    cmp eax, -1
    je .sgs_err
    movsxd rdi, eax
    call val_from_i64
    leave
    ret
.sgs_err:
    call pid_ret_errno
    leave
    ret
.sgs_argerr:
    CSTRING rdi, "sched_getscheduler() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.sgs_fail:
    xor eax, eax
    leave
    ret
END_FUNC posixid_sched_getscheduler

;; posixid_sched_setscheduler(pid, policy, param) -> None
;; Fails: 0
SSS_PID   equ 4
SSS_POL   equ 8
SSS_PAR   equ 12
SSS_FRAME equ 16            ; + 2 pushes = 32
DEF_FUNC_LOCAL posixid_sched_setscheduler, SSS_FRAME
    push rbx
    push r12
    cmp rsi, 3
    jne .sss_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call obj_as_index
    ERR_M1 .sss_fail
    mov [rbp - SSS_PID], eax
    mov rdi, [rbx + 8]
    call obj_as_index
    ERR_M1 .sss_fail
    mov [rbp - SSS_POL], eax
    mov rdi, [rbx + 16]
    call pid_extract_sched_param    ; err: edx == -1 checked below
    test edx, edx
    jnz .sss_fail
    mov [rbp - SSS_PAR], eax
    mov edi, [rbp - SSS_PID]
    mov esi, [rbp - SSS_POL]
    lea rdx, [rbp - SSS_PAR]
    call sched_setscheduler
    test eax, eax
    js .sss_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.sss_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.sss_argerr:
    CSTRING rdi, "sched_setscheduler() takes exactly 3 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.sss_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_sched_setscheduler

;; posixid_sched_getparam(pid) -> sched_param
;; Fails: 0
SGP_PAR   equ 8
SGP_FRAME equ 16
DEF_FUNC_LOCAL posixid_sched_getparam, SGP_FRAME
    push rbx
    push r12
    cmp rsi, 1
    jne .sgp_argerr
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .sgp_fail
    mov edi, eax
    lea rsi, [rbp - SGP_PAR]
    call sched_getparam
    test eax, eax
    js .sgp_err
    lea rdi, [rel sched_param_type]
    call structseq_new
    test rax, rax
    jz .sgp_fail
    mov rbx, rax
    movsxd rdi, dword [rbp - SGP_PAR]
    call val_from_i64
    mov rdi, rbx
    xor esi, esi
    mov rdx, rax
    call structseq_set
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.sgp_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.sgp_argerr:
    CSTRING rdi, "sched_getparam() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.sgp_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_sched_getparam

;; posixid_sched_setparam(pid, param) -> None
;; Fails: 0
SSP_PAR   equ 8
SSP_FRAME equ 16
DEF_FUNC_LOCAL posixid_sched_setparam, SSP_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .ssp_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call obj_as_index
    ERR_M1 .ssp_fail
    mov r12d, eax
    mov rdi, [rbx + 8]
    call pid_extract_sched_param    ; err: edx == -1 checked below
    test edx, edx
    jnz .ssp_fail
    mov [rbp - SSP_PAR], eax
    mov edi, r12d
    lea rsi, [rbp - SSP_PAR]
    call sched_setparam
    test eax, eax
    js .ssp_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.ssp_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.ssp_argerr:
    CSTRING rdi, "sched_setparam() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.ssp_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_sched_setparam

;; posixid_sched_rr_get_interval(pid) -> float
;; Fails: 0
SRRI_SEC   equ 16
SRRI_NSEC  equ 8
SRRI_FRAME equ 32
DEF_FUNC_LOCAL posixid_sched_rr_get_interval, SRRI_FRAME
    cmp rsi, 1
    jne .srri_argerr
    mov rdi, [rdi]
    call obj_as_index
    ERR_M1 .srri_fail
    mov edi, eax
    lea rsi, [rbp - SRRI_SEC]   ; struct timespec (16 bytes)
    call sched_rr_get_interval
    test eax, eax
    js .srri_err
    cvtsi2sd xmm0, qword [rbp - SRRI_SEC]
    cvtsi2sd xmm1, qword [rbp - SRRI_NSEC]
    divsd xmm1, [rel pid_1e9]
    addsd xmm0, xmm1
    movq rax, xmm0
    V_FROM_F64 rax, rcx
    leave
    ret
.srri_err:
    call pid_ret_errno
    leave
    ret
.srri_argerr:
    CSTRING rdi, "sched_rr_get_interval() takes exactly 1 argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.srri_fail:
    xor eax, eax
    leave
    ret
END_FUNC posixid_sched_rr_get_interval

;; posixid_sched_setaffinity(pid, mask) -> None
;; Fails: 0
SSA_PID   equ 8
SSA_ITER  equ 16
SSA_MASK  equ 144           ; 128-byte cpu_set_t
SSA_FRAME equ 160           ; + 2 pushes = 176, 16-aligned
DEF_FUNC_LOCAL posixid_sched_setaffinity, SSA_FRAME
    push rbx
    push r12
    cmp rsi, 2
    jne .ssa_argerr
    mov rbx, rdi
    mov rdi, [rbx]
    call obj_as_index
    ERR_M1 .ssa_fail
    mov [rbp - SSA_PID], rax

    ; Zero 128-byte cpu_set_t
    xor eax, eax
    mov ecx, 16
    lea rdx, [rbp - SSA_MASK]
.ssa_zero:
    mov [rdx], rax
    add rdx, 8
    dec ecx
    jnz .ssa_zero

    mov rdi, [rbx + 8]
    call get_iterator
    ERR_NULL .ssa_fail
    mov [rbp - SSA_ITER], rax
    mov r12, rax
.ssa_loop:
    mov rdi, r12
    call call_iternext          ; err: pending exc checked at .ssa_done_iter
    test rax, rax
    jz .ssa_done_iter
    mov rbx, rax
    mov rdi, rax
    call obj_as_index           ; err: checked via ERR_M1 after decref
    push rax
    push rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    pop rax
    pop rax
    ERR_M1 .ssa_fail_iter
    test rax, rax
    jl .ssa_neg
    cmp rax, 1024
    jge .ssa_ovf
    lea rcx, [rbp - SSA_MASK]
    bts [rcx], rax
    jmp .ssa_loop
.ssa_done_iter:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .ssa_fail_iter
    mov rdi, r12
    call obj_decref
    mov edi, [rbp - SSA_PID]
    mov esi, 128
    lea rdx, [rbp - SSA_MASK]
    call sched_setaffinity
    test eax, eax
    js .ssa_err
    lea rax, [rel none_singleton]
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
.ssa_neg:
    SET_EXC exc_ValueError_type, "CPU number must be non-negative"
    jmp .ssa_fail_iter
.ssa_ovf:
    SET_EXC exc_OverflowError_type, "CPU number out of range"
.ssa_fail_iter:
    mov rdi, r12
    call obj_decref
    jmp .ssa_fail
.ssa_err:
    call pid_ret_errno
    pop r12
    pop rbx
    leave
    ret
.ssa_argerr:
    CSTRING rdi, "sched_setaffinity() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
.ssa_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC posixid_sched_setaffinity
