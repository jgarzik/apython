; stat.asm - native `_stat` module (CPython Modules/_stat.c).
;
; Implements all POSIX/Linux stat constants (ST_*, S_IF*, S_I*, UF_*, SF_*)
; and all 13 functions (S_ISDIR, S_ISCHR, S_ISBLK, S_ISREG, S_ISFIFO, S_ISLNK,
; S_ISSOCK, S_ISDOOR, S_ISPORT, S_ISWHT, S_IMODE, S_IFMT, filemode) in pure
; x86-64 assembly.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern bool_false
extern bool_true
extern builtin_func_new_checked
extern dict_new
extern dict_set_str
extern exc_OverflowError_type
extern exc_TypeError_type
extern int_fits_i64
extern int_from_i64
extern int_to_i64
extern module_new
extern obj_as_index
extern obj_decref
extern set_exception
extern str_from_cstr_heap

; POSIX / Linux stat mode bit constants
S_IFMT_MASK equ 0o170000
S_IMODE_MSK equ 0o7777
S_IFIFO_V   equ 0o010000
S_IFCHR_V   equ 0o020000
S_IFDIR_V   equ 0o040000
S_IFBLK_V   equ 0o060000
S_IFREG_V   equ 0o100000
S_IFLNK_V   equ 0o120000
S_IFSOCK_V  equ 0o140000

S_ISUID_V   equ 0o4000
S_ISGID_V   equ 0o2000
S_ISVTX_V   equ 0o1000
S_IRUSR_V   equ 0o0400
S_IWUSR_V   equ 0o0200
S_IXUSR_V   equ 0o0100
S_IRGRP_V   equ 0o0040
S_IWGRP_V   equ 0o0020
S_IXGRP_V   equ 0o0010
S_IROTH_V   equ 0o0004
S_IWOTH_V   equ 0o0002
S_IXOTH_V   equ 0o0001

section .text

;; ============================================================================
;; st_as_mode(rdi = Value) -> rax = mode (0..0xFFFFFFFF), edx = 1 ok / 0 err
;; Matches CPython's _PyLong_AsMode_t (uint32_t on Linux x86-64).
;; ============================================================================
DEF_FUNC_LOCAL st_as_mode
    V_UNPACK rdi, rdx
    call obj_as_index                   ; err: checked via current_exception below
    cmp rax, -1
    jne .chk_range
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
.chk_range:
    test rax, rax
    js .neg
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    ja .range
    mov edx, 1
    leave
    ret
.range:
    FAIL exc_OverflowError_type, "mode out of range", .fail
.neg:
    FAIL exc_OverflowError_type, "can't convert negative int to unsigned", .fail
.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC st_as_mode

;; ============================================================================
;; st_check_ifmt(rdi = args, esi = expected S_IF* value) -> bool or 0
;; Shared helper for S_ISDIR/CHR/BLK/REG/FIFO/LNK/SOCK.
;; ============================================================================
SCI_EXP   equ 8
SCI_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL st_check_ifmt, SCI_FRAME
    mov [rbp - SCI_EXP], rsi
    NO_KEYWORDS_RET "stat predicate takes no keyword arguments", .fail
    mov rdi, [rdi]
    call st_as_mode
    test edx, edx
    jz .fail
    and eax, S_IFMT_MASK
    cmp rax, [rbp - SCI_EXP]
    je .is_true
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.is_true:
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC st_check_ifmt

;; st_always_false(rdi = args, rsi = nargs) -> False or 0 (S_ISDOOR/PORT/WHT)
DEF_FUNC_LOCAL st_always_false
    NO_KEYWORDS_RET "stat predicate takes no keyword arguments", .fail
    mov rdi, [rdi]
    call st_as_mode
    test edx, edx
    jz .fail
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC st_always_false

;; st_s_isdir(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL st_s_isdir
    mov esi, S_IFDIR_V
    call st_check_ifmt
    leave
    ret
END_FUNC st_s_isdir

;; st_s_ischr(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL st_s_ischr
    mov esi, S_IFCHR_V
    call st_check_ifmt
    leave
    ret
END_FUNC st_s_ischr

;; st_s_isblk(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL st_s_isblk
    mov esi, S_IFBLK_V
    call st_check_ifmt
    leave
    ret
END_FUNC st_s_isblk

;; st_s_isreg(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL st_s_isreg
    mov esi, S_IFREG_V
    call st_check_ifmt
    leave
    ret
END_FUNC st_s_isreg

;; st_s_isfifo(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL st_s_isfifo
    mov esi, S_IFIFO_V
    call st_check_ifmt
    leave
    ret
END_FUNC st_s_isfifo

;; st_s_islnk(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL st_s_islnk
    mov esi, S_IFLNK_V
    call st_check_ifmt
    leave
    ret
END_FUNC st_s_islnk

;; st_s_issock(rdi = args, rsi = nargs) -> bool or 0
DEF_FUNC_LOCAL st_s_issock
    mov esi, S_IFSOCK_V
    call st_check_ifmt
    leave
    ret
END_FUNC st_s_issock

;; st_s_imode(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL st_s_imode
    NO_KEYWORDS_RET "S_IMODE() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call st_as_mode
    test edx, edx
    jz .fail
    and eax, S_IMODE_MSK
    mov rdi, rax
    call int_from_i64
    V_PACK rax, rdx
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC st_s_imode

;; st_s_ifmt(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL st_s_ifmt
    NO_KEYWORDS_RET "S_IFMT() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call st_as_mode
    test edx, edx
    jz .fail
    and eax, S_IFMT_MASK
    mov rdi, rax
    call int_from_i64
    V_PACK rax, rdx
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC st_s_ifmt

;; ============================================================================
;; st_filemode(rdi = args, rsi = nargs) -> str (10 chars) or 0
;; ============================================================================
SFM_BUF   equ 16                        ; 11 bytes at [rbp-16..rbp-6]
SFM_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL st_filemode, SFM_FRAME
    NO_KEYWORDS_RET "filemode() takes no keyword arguments", .fail
    mov rdi, [rdi]
    call st_as_mode
    test edx, edx
    jz .fail

    ; buf[0] = file type char
    mov ecx, eax
    and ecx, S_IFMT_MASK
    mov dl, '-'
    cmp ecx, S_IFREG_V
    je .ft_set
    mov dl, 'd'
    cmp ecx, S_IFDIR_V
    je .ft_set
    mov dl, 'l'
    cmp ecx, S_IFLNK_V
    je .ft_set
    mov dl, 'b'
    cmp ecx, S_IFBLK_V
    je .ft_set
    mov dl, 'c'
    cmp ecx, S_IFCHR_V
    je .ft_set
    mov dl, 'p'
    cmp ecx, S_IFIFO_V
    je .ft_set
    mov dl, 's'
    cmp ecx, S_IFSOCK_V
    je .ft_set
    mov dl, '?'
.ft_set:
    mov byte [rbp - SFM_BUF], dl

    ; Owner rwx / sS
    mov dl, '-'
    test eax, S_IRUSR_V
    jz .o_w
    mov dl, 'r'
.o_w:
    mov byte [rbp - SFM_BUF + 1], dl
    mov dl, '-'
    test eax, S_IWUSR_V
    jz .o_x
    mov dl, 'w'
.o_x:
    mov byte [rbp - SFM_BUF + 2], dl
    test eax, S_ISUID_V
    jnz .o_suid
    mov dl, '-'
    test eax, S_IXUSR_V
    jz .o_x_set
    mov dl, 'x'
    jmp .o_x_set
.o_suid:
    mov dl, 'S'
    test eax, S_IXUSR_V
    jz .o_x_set
    mov dl, 's'
.o_x_set:
    mov byte [rbp - SFM_BUF + 3], dl

    ; Group rwx / sS
    mov dl, '-'
    test eax, S_IRGRP_V
    jz .g_w
    mov dl, 'r'
.g_w:
    mov byte [rbp - SFM_BUF + 4], dl
    mov dl, '-'
    test eax, S_IWGRP_V
    jz .g_x
    mov dl, 'w'
.g_x:
    mov byte [rbp - SFM_BUF + 5], dl
    test eax, S_ISGID_V
    jnz .g_sgid
    mov dl, '-'
    test eax, S_IXGRP_V
    jz .g_x_set
    mov dl, 'x'
    jmp .g_x_set
.g_sgid:
    mov dl, 'S'
    test eax, S_IXGRP_V
    jz .g_x_set
    mov dl, 's'
.g_x_set:
    mov byte [rbp - SFM_BUF + 6], dl

    ; Other rwx / tT
    mov dl, '-'
    test eax, S_IROTH_V
    jz .t_w
    mov dl, 'r'
.t_w:
    mov byte [rbp - SFM_BUF + 7], dl
    mov dl, '-'
    test eax, S_IWOTH_V
    jz .t_x
    mov dl, 'w'
.t_x:
    mov byte [rbp - SFM_BUF + 8], dl
    test eax, S_ISVTX_V
    jnz .t_vtx
    mov dl, '-'
    test eax, S_IXOTH_V
    jz .t_x_set
    mov dl, 'x'
    jmp .t_x_set
.t_vtx:
    mov dl, 'T'
    test eax, S_IXOTH_V
    jz .t_x_set
    mov dl, 't'
.t_x_set:
    mov byte [rbp - SFM_BUF + 9], dl
    mov byte [rbp - SFM_BUF + 10], 0

    lea rdi, [rbp - SFM_BUF]
    call str_from_cstr_heap
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC st_filemode

;; ============================================================================
;; stat_module_create() -> PyModuleObject* (_stat)
;; ============================================================================
SMC_KEY   equ 8
SMC_VAL   equ 16
SMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global stat_module_create
DEF_FUNC stat_module_create, SMC_FRAME
    push rbx
    push r12

    call dict_new
    mov r12, rax

    ; 1. Populate all 13 functions from st_fn_table
    lea rbx, [rel st_fn_table]
.fn_loop:
    mov rax, [rbx]
    test rax, rax
    jz .consts
    mov rdi, [rbx + 8]
    mov rsi, rax
    mov edx, 1
    mov ecx, 1
    call builtin_func_new_checked
    mov [rbp - SMC_VAL], rax
    mov rdi, [rbx]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - SMC_VAL]
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rdi, [rbp - SMC_VAL]
    call obj_decref
    add rbx, 16
    jmp .fn_loop

.consts:
    ; 2. Populate all integer constants from st_const_table
    lea rbx, [rel st_const_table]
.c_loop:
    mov rax, [rbx]
    test rax, rax
    jz .wrap
    mov rdi, rax
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, [rbx + 8]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - SMC_VAL], rax
    mov rdi, r12
    mov rsi, [rbp - SMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rax, [rbp - SMC_VAL]
    DECREF_V rax, rcx
    add rbx, 16
    jmp .c_loop

.wrap:
    lea rdi, [rel st_n_module]
    call str_from_cstr_heap
    mov [rbp - SMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - SMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC stat_module_create

section .rodata
st_n_module:   db "_stat", 0

st_fn_isdir:   db "S_ISDIR", 0
st_fn_ischr:   db "S_ISCHR", 0
st_fn_isblk:   db "S_ISBLK", 0
st_fn_isreg:   db "S_ISREG", 0
st_fn_isfifo:  db "S_ISFIFO", 0
st_fn_islnk:   db "S_ISLNK", 0
st_fn_issock:  db "S_ISSOCK", 0
st_fn_isdoor:  db "S_ISDOOR", 0
st_fn_isport:  db "S_ISPORT", 0
st_fn_iswht:   db "S_ISWHT", 0
st_fn_imode:   db "S_IMODE", 0
st_fn_ifmt:    db "S_IFMT", 0
st_fn_fmode:   db "filemode", 0

align 8
st_fn_table:
    dq st_fn_isdir,  st_s_isdir
    dq st_fn_ischr,  st_s_ischr
    dq st_fn_isblk,  st_s_isblk
    dq st_fn_isreg,  st_s_isreg
    dq st_fn_isfifo, st_s_isfifo
    dq st_fn_islnk,  st_s_islnk
    dq st_fn_issock, st_s_issock
    dq st_fn_isdoor, st_always_false
    dq st_fn_isport, st_always_false
    dq st_fn_iswht,  st_always_false
    dq st_fn_imode,  st_s_imode
    dq st_fn_ifmt,   st_s_ifmt
    dq st_fn_fmode,  st_filemode
    dq 0, 0

st_c_S_IFDIR:   db "S_IFDIR", 0
st_c_S_IFCHR:   db "S_IFCHR", 0
st_c_S_IFBLK:   db "S_IFBLK", 0
st_c_S_IFREG:   db "S_IFREG", 0
st_c_S_IFIFO:   db "S_IFIFO", 0
st_c_S_IFLNK:   db "S_IFLNK", 0
st_c_S_IFSOCK:  db "S_IFSOCK", 0
st_c_S_IFDOOR:  db "S_IFDOOR", 0
st_c_S_IFPORT:  db "S_IFPORT", 0
st_c_S_IFWHT:   db "S_IFWHT", 0
st_c_S_ISUID:   db "S_ISUID", 0
st_c_S_ISGID:   db "S_ISGID", 0
st_c_S_ISVTX:   db "S_ISVTX", 0
st_c_S_ENFMT:   db "S_ENFMT", 0
st_c_S_IREAD:   db "S_IREAD", 0
st_c_S_IWRITE:  db "S_IWRITE", 0
st_c_S_IEXEC:   db "S_IEXEC", 0
st_c_S_IRWXU:   db "S_IRWXU", 0
st_c_S_IRUSR:   db "S_IRUSR", 0
st_c_S_IWUSR:   db "S_IWUSR", 0
st_c_S_IXUSR:   db "S_IXUSR", 0
st_c_S_IRWXG:   db "S_IRWXG", 0
st_c_S_IRGRP:   db "S_IRGRP", 0
st_c_S_IWGRP:   db "S_IWGRP", 0
st_c_S_IXGRP:   db "S_IXGRP", 0
st_c_S_IRWXO:   db "S_IRWXO", 0
st_c_S_IROTH:   db "S_IROTH", 0
st_c_S_IWOTH:   db "S_IWOTH", 0
st_c_S_IXOTH:   db "S_IXOTH", 0
st_c_UF_NODUMP:     db "UF_NODUMP", 0
st_c_UF_IMMUTABLE:  db "UF_IMMUTABLE", 0
st_c_UF_APPEND:     db "UF_APPEND", 0
st_c_UF_OPAQUE:     db "UF_OPAQUE", 0
st_c_UF_NOUNLINK:   db "UF_NOUNLINK", 0
st_c_UF_COMPRESSED: db "UF_COMPRESSED", 0
st_c_UF_HIDDEN:     db "UF_HIDDEN", 0
st_c_SF_ARCHIVED:   db "SF_ARCHIVED", 0
st_c_SF_IMMUTABLE:  db "SF_IMMUTABLE", 0
st_c_SF_APPEND:     db "SF_APPEND", 0
st_c_SF_NOUNLINK:   db "SF_NOUNLINK", 0
st_c_SF_SNAPSHOT:   db "SF_SNAPSHOT", 0
st_c_ST_MODE:   db "ST_MODE", 0
st_c_ST_INO:    db "ST_INO", 0
st_c_ST_DEV:    db "ST_DEV", 0
st_c_ST_NLINK:  db "ST_NLINK", 0
st_c_ST_UID:    db "ST_UID", 0
st_c_ST_GID:    db "ST_GID", 0
st_c_ST_SIZE:   db "ST_SIZE", 0
st_c_ST_ATIME:  db "ST_ATIME", 0
st_c_ST_MTIME:  db "ST_MTIME", 0
st_c_ST_CTIME:  db "ST_CTIME", 0

align 8
st_const_table:
    dq st_c_S_IFDIR,        0o040000
    dq st_c_S_IFCHR,        0o020000
    dq st_c_S_IFBLK,        0o060000
    dq st_c_S_IFREG,        0o100000
    dq st_c_S_IFIFO,        0o010000
    dq st_c_S_IFLNK,        0o120000
    dq st_c_S_IFSOCK,       0o140000
    dq st_c_S_IFDOOR,       0
    dq st_c_S_IFPORT,       0
    dq st_c_S_IFWHT,        0
    dq st_c_S_ISUID,        0o4000
    dq st_c_S_ISGID,        0o2000
    dq st_c_S_ISVTX,        0o1000
    dq st_c_S_ENFMT,        0o2000
    dq st_c_S_IREAD,        0o0400
    dq st_c_S_IWRITE,       0o0200
    dq st_c_S_IEXEC,        0o0100
    dq st_c_S_IRWXU,        0o0700
    dq st_c_S_IRUSR,        0o0400
    dq st_c_S_IWUSR,        0o0200
    dq st_c_S_IXUSR,        0o0100
    dq st_c_S_IRWXG,        0o0070
    dq st_c_S_IRGRP,        0o0040
    dq st_c_S_IWGRP,        0o0020
    dq st_c_S_IXGRP,        0o0010
    dq st_c_S_IRWXO,        0o0007
    dq st_c_S_IROTH,        0o0004
    dq st_c_S_IWOTH,        0o0002
    dq st_c_S_IXOTH,        0o0001
    dq st_c_UF_NODUMP,      0x00000001
    dq st_c_UF_IMMUTABLE,   0x00000002
    dq st_c_UF_APPEND,      0x00000004
    dq st_c_UF_OPAQUE,      0x00000008
    dq st_c_UF_NOUNLINK,    0x00000010
    dq st_c_UF_COMPRESSED,  0x00000020
    dq st_c_UF_HIDDEN,      0x00008000
    dq st_c_SF_ARCHIVED,    0x00010000
    dq st_c_SF_IMMUTABLE,   0x00020000
    dq st_c_SF_APPEND,      0x00040000
    dq st_c_SF_NOUNLINK,    0x00100000
    dq st_c_SF_SNAPSHOT,    0x00200000
    dq st_c_ST_MODE,        0
    dq st_c_ST_INO,         1
    dq st_c_ST_DEV,         2
    dq st_c_ST_NLINK,       3
    dq st_c_ST_UID,         4
    dq st_c_ST_GID,         5
    dq st_c_ST_SIZE,        6
    dq st_c_ST_ATIME,       7
    dq st_c_ST_MTIME,       8
    dq st_c_ST_CTIME,       9
    dq 0, 0
