;; ============================================================================
;; posixdir.asm -- posix.scandir() and posix.DirEntry
;;
;; os.py reaches for scandir and nothing else: walk(), and through it shutil,
;; glob, pathlib and tempfile's cleanup, all end on "name 'scandir' is not
;; defined" without it.
;;
;; What makes scandir worth having over listdir + stat is that getdents64
;; already told us the entry's TYPE, so is_dir() and is_file() usually answer
;; without a syscall.  A DirEntry keeps that d_type and falls back to stat only
;; where the filesystem said DT_UNKNOWN or the question is about the target of
;; a symlink.
;;
;; The directory is read in one pass and the entries handed over as a list the
;; iterator walks, where CPython reads it lazily.  A caller cannot tell the
;; difference except in how long the descriptor is held, and holding it for the
;; length of one getdents64 loop rather than for the length of the caller's
;; body is the safer of the two.
;; ============================================================================

%include "src/include/object.inc"
%include "posixpath.inc"
%include "posix.inc"
%include "src/include/macros.inc"
%include "src/include/value.inc"
%include "attach.inc"
%include "audit.inc"

extern audit_emit_typed
extern audit_posix_path_val
%include "syscall.inc"
%include "errno.inc"

; Local copy of posix_path_arg's kind constant and release macro.
POSIX_PATH_KIND_PLAIN equ 0

%macro PD_PATH_DONE 1           ; %1 = a frame slot holding what rdx returned
    push rax
    push rdx
    mov rdi, %1
    test rdi, rdi
    jz %%none
    mov qword %1, 0
    call obj_decref
%%none:
    pop rdx
    pop rax
%endmacro

section .text

extern dict_set_str
extern ap_malloc
extern ap_free
extern builtin_func_new
extern dict_new
extern dict_add_builtin_func
extern exc_TypeError_type
extern list_append
extern list_new
extern obj_decref
extern obj_is_true
extern posix_path_arg
extern posix_stat_result
extern set_exception
extern set_oserror
extern str_concat
extern str_type
extern str_from_cstr_heap
extern posix_name_object
extern bytes_concat
extern bytes_repr
extern sys_close
extern sys_getdents64
extern sys_lstat
extern sys_open
extern sys_stat
extern ap_strcmp
extern bool_false
extern obj_as_index
extern sys_dup
extern sys_lseek

PD_AT_FDCWD           equ -100
PD_AT_SYMLINK_NOFOLLOW equ 0x100

global direntry_type
global scandir_iter_type
global posixdir_register

;; ============================================================================
;; direntry_new(rdi = name str, rsi = path str, rdx = d_type, rcx = d_ino)
;;   -> rax = PyDirEntryObject*, owned, or 0 with an exception pending
;;
;; Takes references of its own on both strings; the caller keeps its.
;; ============================================================================
DEN_NAME  equ 8
DEN_PATH  equ 16
DEN_TYPE  equ 24
DEN_INO   equ 32
DEN_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL direntry_new, DEN_FRAME
    mov [rbp - DEN_NAME], rdi
    mov [rbp - DEN_PATH], rsi
    mov [rbp - DEN_TYPE], rdx
    mov [rbp - DEN_INO], rcx

    mov edi, PyDirEntryObject_size
    call ap_malloc
    test rax, rax
    jz .den_out

    INIT_OBJ_RC rax
    lea rcx, [rel direntry_type]
    mov [rax + PyDirEntryObject.ob_type], rcx
    mov rcx, [rbp - DEN_NAME]
    mov [rax + PyDirEntryObject.de_name], rcx
    INCREF rcx
    mov rcx, [rbp - DEN_PATH]
    mov [rax + PyDirEntryObject.de_path], rcx
    INCREF rcx
    mov rcx, [rbp - DEN_TYPE]
    mov [rax + PyDirEntryObject.de_type], rcx
    mov rcx, [rbp - DEN_INO]
    mov [rax + PyDirEntryObject.de_ino], rcx
    mov qword [rax + PyDirEntryObject.de_dirfd], PD_AT_FDCWD

.den_out:
    leave
    ret
END_FUNC direntry_new

;; ============================================================================
;; direntry_dealloc(rdi = self) -> void
;; ============================================================================
DEF_FUNC_LOCAL direntry_dealloc, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyDirEntryObject.de_name]
    test rdi, rdi
    jz .dd_no_name
    call obj_decref
.dd_no_name:
    mov rdi, [rbx + PyDirEntryObject.de_path]
    test rdi, rdi
    jz .dd_no_path
    call obj_decref
.dd_no_path:
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC direntry_dealloc

;; ============================================================================
;; direntry_repr(rdi = self) -> rax = PyStrObject*, owned, or 0
;; CPython prints <DirEntry 'name'>, with the name repr'd.
;; ============================================================================
DER_SELF  equ 8
DER_PART  equ 16
DER_S1    equ 40            ; spill slots, by nesting depth
DER_FRAME equ 48            ; 32 + 8 slots + 8 pad, + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL direntry_repr, DER_FRAME
    mov [rbp - DER_SELF], rdi

    CSTRING rdi, "<DirEntry "
    call str_from_cstr_heap
    test rax, rax
    jz .drp_out
    mov [rbp - DER_PART], rax

    ; The name's repr, which is its own type's: a bytes entry shows b'x' where
    ; a str entry shows 'x', exactly as CPython's DirEntry repr does.  str_repr
    ; over a bytes would read its header at the wrong offsets.
    mov rdi, [rbp - DER_SELF]
    mov rdi, [rdi + PyDirEntryObject.de_name]
    mov rcx, [rdi + PyObject.ob_type]
    IS_TYPE rcx, str_type
    jne .drp_bytes_name
    extern str_repr
    call str_repr
    jmp .drp_have_name
.drp_bytes_name:
    call bytes_repr
.drp_have_name:
    test rax, rax
    jz .drp_fail_part
    mov [rbp - DER_S1], rax
    mov rdi, [rbp - DER_PART]
    mov rsi, rax
    call str_concat           ; err: str_repr / bytes_repr answered a str
    mov [rbp - DER_PART], rax
    mov rdi, [rbp - DER_S1]
    mov [rbp - DER_S1], rax
    call obj_decref             ; the quoted name
    mov rax, [rbp - DER_S1]
    test rax, rax
    jz .drp_out

    CSTRING rdi, ">"
    call str_from_cstr_heap
    test rax, rax
    jz .drp_fail_part
    mov [rbp - DER_S1], rax
    mov rdi, [rbp - DER_PART]
    mov rsi, rax
    call str_concat           ; err: both strs were built from C strings just above
    mov [rbp - DER_PART], rax
    mov rdi, [rbp - DER_S1]
    mov [rbp - DER_S1], rax
    call obj_decref
    mov rax, [rbp - DER_S1]
    mov rax, [rbp - DER_PART]

.drp_out:
    ; The TAG, which this function never set.  obj_repr TAIL-CALLS tp_repr, so
    ; whatever (rax, edx) this leaves IS obj_repr's answer -- and edx was
    ; whatever the last call happened to leave, which under the pool allocator
    ; was usable and under APYTHON_MALLOC=libc was not: repr(entry) came back
    ; as an int holding the string's ADDRESS.  bytes_repr_impl carries a
    ; comment about the identical trap.
    leave
    ret

.drp_fail_part:
    mov rdi, [rbp - DER_PART]
    test rdi, rdi
    jz .drp_zero
    call obj_decref
.drp_zero:
    RET_NULL
    leave
    ret
END_FUNC direntry_repr

;; ============================================================================
;; posixdir_follow_arg(rdi = args, rsi = nargs) -> rax = 1 to follow symlinks, 0 not to
;; Fails: -1
;;   -- the keyword's __bool__ raised.
;;
;; follow_symlinks is keyword-only on every DirEntry method and defaults to
;; True.  The keyword names arrive in kw_names_pending, which has to be taken
;; down whether or not the name being looked for is among them.
;; ============================================================================
PFA_ARGS  equ 8
PFA_NARGS equ 16
PFA_NPOS  equ 24
PFA_RES   equ 32
PFA_FRAME equ 48            ; + 1 push = 56 ... see the push below
DEF_FUNC_LOCAL posixdir_follow_arg, PFA_FRAME
    push rbx
    sub rsp, 8                  ; pad: 48 + 8 + 8 = 64, so the calls are aligned
    mov [rbp - PFA_ARGS], rdi
    mov [rbp - PFA_NARGS], rsi
    mov dword [rbp - PFA_RES], 1

    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .pfa_out
    mov qword [gs:ThreadState.kw_names_pending], 0

    mov rcx, [rax + PyTupleObject.ob_size]
    mov rdx, rsi
    sub rdx, rcx
    mov [rbp - PFA_NPOS], rdx
    mov rbx, [rax + PyTupleObject.ob_item]
    xor r8d, r8d

.pfa_loop:
    cmp r8, rcx
    jge .pfa_out
    push rcx
    push r8
    mov r10, [rbx + r8*8]
    lea rdi, [r10 + PyStrObject.data]
    CSTRING rsi, "follow_symlinks"
    call ap_strcmp
    mov r11d, eax
    pop r8
    pop rcx
    test r11d, r11d
    jnz .pfa_next

    push rcx
    push r8
    mov r10, [rbp - PFA_NPOS]
    add r10, r8
    mov rdi, [rbp - PFA_ARGS]
    mov rdi, [rdi + r10*8]
    call obj_is_true            ; err: the -1 is this function's own answer
    pop r8
    pop rcx
    mov [rbp - PFA_RES], eax
    jmp .pfa_out

.pfa_next:
    inc r8
    jmp .pfa_loop

.pfa_out:
    movsxd rax, dword [rbp - PFA_RES]
    add rsp, 8
    pop rbx
    leave
    ret
END_FUNC posixdir_follow_arg

;; ============================================================================
;; psd_join(rdi = the prefix, rsi = the name) -> rax = the two joined, or 0
;;
;; Both are the argument's own kind, so the concatenation is chosen from the
;; prefix's type rather than threaded through another argument.  str_concat and
;; bytes_concat both take Values and answer one; a pointer is its own Value.
;; ============================================================================
PJ_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL psd_join, PJ_FRAME
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .pj_bytes
    call str_concat           ; err: the 0 is this function's own answer
    leave
    ret
.pj_bytes:
    call bytes_concat         ; err: the 0 is this function's own answer
    leave
    ret
END_FUNC psd_join

;; ============================================================================
;; direntry_statbuf(rdi = self, esi = follow, rdx = StatBuf*) -> eax
;;   0 = filled in, else the errno
;; ============================================================================
DSB_DIRFD  equ 8
DSB_FOLLOW equ 16
DSB_BUF    equ 24
DSB_OWNED  equ 32
DSB_FRAME  equ 48               ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL direntry_statbuf, DSB_FRAME
    mov rax, [rdi + PyDirEntryObject.de_dirfd]
    mov [rbp - DSB_DIRFD], rax
    mov [rbp - DSB_FOLLOW], rsi
    mov [rbp - DSB_BUF], rdx
    mov qword [rbp - DSB_OWNED], 0

    cmp rax, PD_AT_FDCWD
    jne .dsb_at
    mov rdi, [rdi + PyDirEntryObject.de_path]
    xor esi, esi
    xor edx, edx
    call posix_path_arg         ; err: 0 -> ENOENT fallback (de_path is always str/bytes)
    ERR_NULL .dsb_einval
    mov [rbp - DSB_OWNED], rdx
    mov rdi, rax
    mov rsi, [rbp - DSB_BUF]
    cmp qword [rbp - DSB_FOLLOW], 0
    jz .dsb_lstat
    call sys_stat
    jmp .dsb_check
.dsb_lstat:
    call sys_lstat
    jmp .dsb_check

.dsb_at:
    mov rdi, [rdi + PyDirEntryObject.de_name]
    xor esi, esi
    xor edx, edx
    call posix_path_arg         ; err: 0 -> EINVAL fallback
    ERR_NULL .dsb_einval
    mov [rbp - DSB_OWNED], rdx
    mov rdi, [rbp - DSB_DIRFD]
    mov rsi, rax
    mov rdx, [rbp - DSB_BUF]
    xor r10d, r10d
    cmp qword [rbp - DSB_FOLLOW], 0
    jnz .dsb_at_sys
    mov r10d, PD_AT_SYMLINK_NOFOLLOW
.dsb_at_sys:
    mov eax, SYS_newfstatat
    syscall

.dsb_check:
    push rax
    sub rsp, 8
    mov rdi, [rbp - DSB_OWNED]
    test rdi, rdi
    jz .dsb_no_own
    call obj_decref
.dsb_no_own:
    add rsp, 8
    pop rax
    test rax, rax
    jz .dsb_ok
    neg rax
    leave
    ret
.dsb_einval:
    mov eax, EINVAL
    leave
    ret
.dsb_ok:
    xor eax, eax
    leave
    ret
END_FUNC direntry_statbuf

;; ============================================================================
;; direntry_kind(rdi = self, esi = follow, edx = the S_IF* wanted)
;;   -> eax = 1 / 0
;;
;; The one body behind is_dir(), is_file() and is_symlink().  d_type answers
;; outright unless the filesystem said DT_UNKNOWN or the entry is a symlink
;; whose target is what was asked about; a stat that fails is False, as
;; CPython's is -- a dangling link is not a file and not a directory.
;; ============================================================================
DK_SELF   equ 8
DK_FOLLOW equ 16
DK_WANT   equ 24
DK_BUF    equ 32 + StatBuf_size
DK_FRAME  equ 32 + StatBuf_size      ; derived, so the buffer cannot overlap
DEF_FUNC_LOCAL direntry_kind, DK_FRAME
    mov [rbp - DK_SELF], rdi
    mov [rbp - DK_FOLLOW], esi
    mov [rbp - DK_WANT], edx

    mov rcx, [rdi + PyDirEntryObject.de_type]

    ; A symlink is a symlink whatever it points at, and it is nothing else
    ; unless the question is about the target.
    cmp rcx, DT_LNK
    jne .dk_not_link
    cmp edx, S_IFLNK
    je .dk_yes
    test esi, esi
    jz .dk_no                       ; not following: it is a link, not a dir
    jmp .dk_stat
.dk_not_link:
    cmp edx, S_IFLNK
    je .dk_maybe_link

    cmp rcx, DT_UNKNOWN
    je .dk_stat
    cmp rcx, DT_DIR
    jne .dk_not_dir
    cmp edx, S_IFDIR
    je .dk_yes
    jmp .dk_no
.dk_not_dir:
    cmp rcx, DT_REG
    jne .dk_no
    cmp edx, S_IFREG
    je .dk_yes
    jmp .dk_no

.dk_maybe_link:
    ; is_symlink() on an entry the filesystem did not classify: only an lstat
    ; can say, and is_symlink() never follows.
    cmp rcx, DT_UNKNOWN
    jne .dk_no
    mov dword [rbp - DK_FOLLOW], 0

.dk_stat:
    mov rdi, [rbp - DK_SELF]
    mov esi, [rbp - DK_FOLLOW]
    lea rdx, [rbp - DK_BUF]
    call direntry_statbuf
    test eax, eax
    jnz .dk_no                      ; a link with no target is neither
    mov eax, [rbp - DK_BUF + StatBuf.st_mode]
    and eax, S_IFMT
    cmp eax, [rbp - DK_WANT]
    jne .dk_no

.dk_yes:
    mov eax, 1
    leave
    ret
.dk_no:
    xor eax, eax
    leave
    ret
END_FUNC direntry_kind

;; ============================================================================
;; The methods.  Each is a builtin bound to the entry, so args[0] is self.
;; ============================================================================

;; direntry_method_is_dir(rdi = args, rsi = nargs) -> rax = Value, True or False
DEF_FUNC_LOCAL direntry_method_is_dir, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    call posixdir_follow_arg
    ERR_M1 .raised
    mov rdi, rbx
    mov esi, eax
    mov edx, S_IFDIR
    call direntry_kind
    RET_BOOL_RAX
    pop rbx
    leave
    ret
.raised:
    xor eax, eax                ; follow_symlinks= could not be asked
    pop rbx
    leave
    ret
END_FUNC direntry_method_is_dir

;; direntry_method_is_file(rdi = args, rsi = nargs) -> Value (True / False)
DEF_FUNC_LOCAL direntry_method_is_file, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    call posixdir_follow_arg
    ERR_M1 .raised
    mov rdi, rbx
    mov esi, eax
    mov edx, S_IFREG
    call direntry_kind
    RET_BOOL_RAX
    pop rbx
    leave
    ret
.raised:
    xor eax, eax                ; follow_symlinks= could not be asked
    pop rbx
    leave
    ret
END_FUNC direntry_method_is_file

;; direntry_method_is_symlink(rdi = args, rsi = nargs) -> Value (True / False)
DEF_FUNC_LOCAL direntry_method_is_symlink, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov rdi, rbx
    xor esi, esi                    ; is_symlink() never follows
    mov edx, S_IFLNK
    call direntry_kind
    RET_BOOL_RAX
    pop rbx
    leave
    ret
END_FUNC direntry_method_is_symlink

;; direntry_method_is_junction(rdi = args, rsi = nargs) -> rax = Value, always False
;; A junction is an NTFS reparse point.  CPython gives DirEntry the method on
;; every platform and answers False off Windows, and os.walk calls it beside
;; is_dir() on every entry it sees.
DEF_FUNC_LOCAL direntry_method_is_junction
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
END_FUNC direntry_method_is_junction

;; direntry_method_inode(rdi = args, rsi = nargs) -> Value (int)
DEF_FUNC_LOCAL direntry_method_inode
    mov rdi, [rdi]
    mov rdi, [rdi + PyDirEntryObject.de_ino]
    call val_from_i64
    leave
    ret
END_FUNC direntry_method_inode

;; direntry_method_fspath(rdi = args, rsi = nargs) -> Value (the path str)
DEF_FUNC_LOCAL direntry_method_fspath
    mov rdi, [rdi]
    mov rax, [rdi + PyDirEntryObject.de_path]
    INCREF rax
    leave
    ret
END_FUNC direntry_method_fspath

;; direntry_method_reduce(rdi = args, rsi = nargs) -> 0 (TypeError: cannot pickle)
DEF_FUNC_LOCAL direntry_method_reduce
    SET_EXC exc_TypeError_type, "cannot pickle 'posix.DirEntry' object"
    xor eax, eax
    leave
    ret
END_FUNC direntry_method_reduce

;; direntry_method_stat(rdi = args, rsi = nargs) -> Value (os.stat_result)
;; Fails: 0
;; OSError, as os.stat's is, when the path cannot be stat'd -- which is what a
;; dangling symlink is, and what tells it apart from is_file()'s False.
DMS_SELF  equ 8
DMS_BUF   equ 16 + StatBuf_size
DMS_FRAME equ 16 + StatBuf_size
DEF_FUNC_LOCAL direntry_method_stat, DMS_FRAME
    mov rax, [rdi]                  ; self -- rdi is still the argument array,
    mov [rbp - DMS_SELF], rax       ; which is what reads the keyword below
    call posixdir_follow_arg
    ERR_M1 .dms_raised
    mov rdi, [rbp - DMS_SELF]
    mov esi, eax
    lea rdx, [rbp - DMS_BUF]
    call direntry_statbuf
    test eax, eax
    jnz .dms_err
    lea rdi, [rbp - DMS_BUF]
    call posix_stat_result
    leave
    ret
.dms_err:
    mov rdi, rax
    mov rsi, [rbp - DMS_SELF]
    mov rsi, [rsi + PyDirEntryObject.de_path]
    call set_oserror                ; rax = 0, the OSError pending
    leave
    ret
.dms_raised:
    RET_NULL
    leave
    ret
END_FUNC direntry_method_stat

;; ============================================================================
;; direntry_getattr(rdi = self, rsi = name str) -> rax = Value, or 0
;; ============================================================================

DEF_FUNC_LOCAL direntry_getattr, 16           ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel de_n_name]
    call ap_strcmp
    test eax, eax
    jnz .dga_try_path
    mov rax, [rbx + PyDirEntryObject.de_name]
    INCREF rax
    jmp .dga_out

.dga_try_path:
    lea rdi, [r12 + PyStrObject.data]
    lea rsi, [rel de_n_path]
    call ap_strcmp
    test eax, eax
    jnz .dga_methods
    mov rax, [rbx + PyDirEntryObject.de_path]
    INCREF rax
    jmp .dga_out

.dga_methods:
    ; Nothing of ours: let the generic path answer, so __class__ and the rest
    ; still work and a genuinely missing name gets the ordinary message.
    xor eax, eax

.dga_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC direntry_getattr

;; ============================================================================
;; direntry_new_refused(rdi = type, rsi = args, rdx = nargs) -> rax = 0
;; Fails: 0
;; A DirEntry only ever comes from scandir(), as CPython's does.
;; ============================================================================
DEF_FUNC_LOCAL direntry_new_refused
    SET_EXC exc_TypeError_type, "cannot create 'posix.DirEntry' instances"
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC direntry_new_refused

;; ============================================================================
;; scandir_iter_dealloc(rdi = self) -> void
;; ============================================================================
SID_SAVED equ 8
SID_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL scandir_iter_dealloc, SID_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyScandirIterObject.sd_list]
    test rdi, rdi
    jz .sid_no_list
    ; Emit ResourceWarning when an unclosed, unexhausted scandir iterator is
    ; finalized (skip during interpreter teardown).
    extern rt_finalizing
    cmp qword [rel rt_finalizing], 0
    jne .sid_drop_list
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - SID_SAVED], rax
    mov qword [gs:ThreadState.current_exception], 0
    CSTRING rdi, "unclosed scandir iterator"
    extern exc_ResourceWarning_type
    lea rsi, [rel exc_ResourceWarning_type]
    extern sys_emit_warning
    call sys_emit_warning       ; err: reported via traceback_print_unraisable below
    test eax, eax
    jnz .sid_restore_exc
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .sid_restore_exc
    mov qword [gs:ThreadState.current_exception], 0
    push rdi
    sub rsp, 8
    xor esi, esi
    extern traceback_print_unraisable
    call traceback_print_unraisable
    add rsp, 8
    pop rdi
    call obj_decref
.sid_restore_exc:
    mov rax, [rbp - SID_SAVED]
    mov [gs:ThreadState.current_exception], rax
.sid_drop_list:
    mov rdi, [rbx + PyScandirIterObject.sd_list]
    test rdi, rdi
    jz .sid_no_list
    mov qword [rbx + PyScandirIterObject.sd_list], 0
    call obj_decref
.sid_no_list:
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC scandir_iter_dealloc

;; ============================================================================
;; scandir_iter_next(rdi = self) -> rax = the next DirEntry, or 0 when done
;; ============================================================================
DEF_FUNC_LOCAL scandir_iter_next
    mov rax, [rdi + PyScandirIterObject.sd_list]
    test rax, rax
    jz .sin_done                    ; closed, or already exhausted
    mov rcx, [rdi + PyScandirIterObject.sd_index]
    cmp rcx, [rax + PyListObject.ob_size]
    jge .sin_exhaust
    mov rdx, [rax + PyListObject.ob_item]
    mov rax, [rdx + rcx*8]
    INCREF rax
    inc qword [rdi + PyScandirIterObject.sd_index]
    leave
    ret
.sin_exhaust:
    mov qword [rdi + PyScandirIterObject.sd_list], 0
    mov rdi, rax
    call obj_decref
.sin_done:
    RET_NULL
    leave
    ret
END_FUNC scandir_iter_next

;; scandir_iter_method_close(rdi = args, rsi = nargs) -> Value (None)
;; Drops the entries.  Closing twice, and closing an exhausted iterator, are
;; both fine -- shutil and pathlib do both.
DEF_FUNC_LOCAL scandir_iter_method_close, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov rdi, [rbx + PyScandirIterObject.sd_list]
    test rdi, rdi
    jz .sic_out
    mov qword [rbx + PyScandirIterObject.sd_list], 0
    call obj_decref
.sic_out:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
END_FUNC scandir_iter_method_close

;; scandir_iter_method_enter(rdi = args, rsi = nargs) -> Value (self)
DEF_FUNC_LOCAL scandir_iter_method_enter
    mov rax, [rdi]
    INCREF rax
    leave
    ret
END_FUNC scandir_iter_method_enter

;; scandir_iter_method_exit(rdi = args, rsi = nargs) -> Value (None)
DEF_FUNC_LOCAL scandir_iter_method_exit, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov esi, 1
    call scandir_iter_method_close
    pop rbx
    leave
    ret
END_FUNC scandir_iter_method_exit

;; ============================================================================
;; scandir_iter_getattr(rdi = self, rsi = name str) -> rax = Value, or 0
;; ============================================================================

DEF_FUNC_LOCAL scandir_iter_getattr, 16       ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi

    xor eax, eax
.sga_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC scandir_iter_getattr

;; ============================================================================
;; posix.scandir(path='.') -> an iterator of DirEntry
;; Fails: 0
;;
;; The getdents64 loop is listdir's, with the entry's d_type and d_ino kept
;; instead of thrown away, and the path built once per entry from a prefix
;; computed once.  "." and ".." are filtered, as they are there.
;; ============================================================================
PSD_BUFSZ equ 32768

PSD_PATH   equ 8            ; the argument, for the error message
PSD_FD     equ 16
PSD_LIST   equ 24
PSD_BUF    equ 32
PSD_N      equ 40           ; bytes getdents64 wrote this round
PSD_OFF    equ 48           ; the cursor into the buffer
PSD_OWNED  equ 56           ; what posix_path_arg asked us to release
PSD_ERR    equ 64           ; (unused: the errno goes straight to set_oserror)
PSD_PREFIX equ 72           ; the directory, with a separator, as a str
PSD_ITER   equ 80
; Whether the path argument is BYTES: CPython gives a bytes path bytes .name
; and .path, which os.walk(b'.') and the bytes half of glob propagate.
PSD_ISBYTES equ 88
PSD_DIRFD  equ 96
PSD_S1    equ 120           ; spill slots, by nesting depth
PSD_S2    equ 128
PSD_FRAME equ 128           ; 112 + 16 slots, + 2 pushes = 144, 16-aligned

DEF_FUNC_LOCAL posix_scandir, PSD_FRAME
    push rbx
    push r12
    mov qword [rbp - PSD_BUF], 0
    mov qword [rbp - PSD_LIST], 0
    mov qword [rbp - PSD_PREFIX], 0
    mov qword [rbp - PSD_ITER], 0
    mov qword [rbp - PSD_FD], -1
    mov qword [rbp - PSD_OWNED], 0
    mov qword [rbp - PSD_DIRFD], PD_AT_FDCWD

    ; The default is ".", as os.scandir()'s is.
    test rsi, rsi
    jz .psd_dot
    mov rdi, [rdi]
    IS_NONE rdi
    je .psd_dot
    mov [rbp - PSD_PATH], rdi
    ; Check for integer fd (scandir(dir_fd))
    V_IS_INT rdi, rax
    jae .psd_int_fd
    V_TEST_PTR rdi, rax
    ja .psd_path_arg
    mov rax, [rdi + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jnz .psd_int_fd
.psd_path_arg:
    CSTRING rsi, "scandir: path"
    mov edx, POSIX_PATH_KIND_FD_NONE
    call posix_path_arg
    ERR_NULL .psd_fail
    mov rbx, rax
    mov [rbp - PSD_OWNED], rdx
    mov [rbp - PSD_ISBYTES], rcx    ; a bytes path gets bytes names and paths
    jmp .psd_prefix
.psd_int_fd:
    call obj_as_index
    ERR_M1 .psd_fail
    mov [rbp - PSD_DIRFD], rax
    CSTRING rdi, "os.scandir"
    mov esi, AUDIT_D1(AUDIT_T_INT)
    mov rdx, rax
    call audit_emit_typed
    ERR_M1 .psd_fail
    mov qword [rbp - PSD_ISBYTES], 0
    mov rdi, [rbp - PSD_DIRFD]
    call sys_dup
    cmp rax, -4095
    jae .psd_fd_err
    mov [rbp - PSD_FD], rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx                ; SEEK_SET = 0 (rewind directory)
    call sys_lseek
    ; Empty prefix so entry.path == entry.name for scandir(fd)
    CSTRING rdi, ""
    xor esi, esi
    call posix_name_object
    test rax, rax
    jz .psd_fail
    mov [rbp - PSD_PREFIX], rax
    mov rax, [rbp - PSD_FD]
    jmp .psd_opened
.psd_fd_err:
    neg rax
    mov rdi, rax
    mov rsi, [rbp - PSD_PATH]
    call set_oserror
    jmp .psd_fail
.psd_dot:
    mov qword [rbp - PSD_PATH], 0
    mov qword [rbp - PSD_ISBYTES], 0
    CSTRING rbx, "."

.psd_prefix:
    mov rdi, [rbp - PSD_PATH]
    test rdi, rdi
    jz .psd_aud_none
    mov rsi, [rbp - PSD_OWNED]
    call audit_posix_path_val
    mov rdx, rax
    jmp .psd_aud_call
.psd_aud_none:
    LOAD_NONE rdx
.psd_aud_call:
    CSTRING rdi, "os.scandir"
    mov esi, AUDIT_D1(AUDIT_T_OBJ)
    call audit_emit_typed
    ERR_M1 .psd_fail
    ; .path is the argument joined to the name, so build "<arg>/" once.  An
    ; argument that already ends in a separator does not get a second one, and
    ; an empty one gets none at all -- which is what os.path.join does and
    ; what makes scandir('') behave like scandir('.') with bare names.
    ; ob_size is the length in bytes for both kinds, and .data is at a
    ; different offset for each -- so the separator test branches too.
    mov rdi, rbx
    mov esi, [rbp - PSD_ISBYTES]
    call posix_name_object
    test rax, rax
    jz .psd_fail
    mov [rbp - PSD_PREFIX], rax
    mov rcx, [rax + PyStrObject.ob_size]    ; ob_size is +16 for both
    test rcx, rcx
    jz .psd_open                    ; empty: no separator
    cmp qword [rbp - PSD_ISBYTES], 0
    jne .psd_prefix_sep_bytes
    cmp byte [rax + PyStrObject.data + rcx - 1], '/'
    je .psd_open
    jmp .psd_prefix_add_sep
.psd_prefix_sep_bytes:
    cmp byte [rax + PyBytesObject.data + rcx - 1], '/'
    je .psd_open
.psd_prefix_add_sep:
    mov [rbp - PSD_S1], rax
    CSTRING rdi, "/"
    mov esi, [rbp - PSD_ISBYTES]
    call posix_name_object
    test rax, rax
    jz .psd_fail_pop
    mov rsi, rax
    mov rdi, [rbp - PSD_PREFIX]
    mov [rbp - PSD_S2], rsi
    call psd_join
    mov rsi, [rbp - PSD_S2]
    mov r12, rax
    mov rdi, rsi
    call obj_decref                 ; the separator
    mov rdi, [rbp - PSD_S1]
    call obj_decref                 ; the old prefix
    mov [rbp - PSD_PREFIX], r12
    test r12, r12
    jz .psd_fail

.psd_open:
    mov rdi, rbx
    mov esi, O_RDONLY | O_DIRECTORY | O_CLOEXEC
    xor edx, edx
    BLOCKING_CALL sys_open
    cmp rax, -4095
    jb .psd_opened
    neg rax
    mov rdi, rax
    mov rsi, [rbp - PSD_PATH]
    call set_oserror
    jmp .psd_fail
.psd_opened:
    mov [rbp - PSD_FD], rax

    mov edi, PSD_BUFSZ
    call ap_malloc
    test rax, rax
    jz .psd_fail
    mov [rbp - PSD_BUF], rax

    xor edi, edi
    call list_new
    test rax, rax
    jz .psd_fail
    mov [rbp - PSD_LIST], rax

.psd_refill:
    mov rdi, [rbp - PSD_FD]
    mov rsi, [rbp - PSD_BUF]
    mov edx, PSD_BUFSZ
    call sys_getdents64
    cmp rax, -4095
    jb .psd_read_ok
    neg rax
    mov rdi, rax
    mov rsi, [rbp - PSD_PATH]
    call set_oserror
    jmp .psd_fail
.psd_read_ok:
    test rax, rax
    jz .psd_done
    mov [rbp - PSD_N], rax
    mov qword [rbp - PSD_OFF], 0

.psd_record:
    mov rax, [rbp - PSD_OFF]
    cmp rax, [rbp - PSD_N]
    jge .psd_refill
    mov rbx, [rbp - PSD_BUF]
    add rbx, rax                    ; rbx = this record
    ; The stride, read as the 16-bit field it is: a 64-bit read ORs in d_type
    ; and five bytes of the name, and the stride walks off the end.
    movzx r12d, word [rbx + LinuxDirent64.d_reclen]

    lea rdi, [rbx + LinuxDirent64.d_name]
    cmp byte [rdi], '.'
    jne .psd_keep
    cmp byte [rdi + 1], 0
    je .psd_next
    cmp byte [rdi + 1], '.'
    jne .psd_keep
    cmp byte [rdi + 2], 0
    je .psd_next

.psd_keep:
    mov esi, [rbp - PSD_ISBYTES]
    call posix_name_object
    test rax, rax
    jz .psd_fail
    mov [rbp - PSD_S1], rax ; the name
    mov rdi, [rbp - PSD_PREFIX]
    mov rsi, rax
    call psd_join
    test rax, rax
    jz .psd_fail_pop
    mov [rbp - PSD_S2], rax ; the path
    mov rdi, [rbp - PSD_S1]              ; name
    mov rsi, rax                    ; path
    movzx edx, byte [rbx + LinuxDirent64.d_type]
    mov rcx, [rbx + LinuxDirent64.d_ino]
    call direntry_new
    mov rcx, rax
    mov rdi, [rbp - PSD_S2]
    mov [rbp - PSD_S2], rcx
    call obj_decref                 ; the path; direntry_new took its own
    mov rcx, [rbp - PSD_S2]
    mov rdi, [rbp - PSD_S1]
    mov [rbp - PSD_S1], rcx
    call obj_decref                 ; the name, likewise
    mov rcx, [rbp - PSD_S1]
    test rcx, rcx
    jz .psd_fail
    mov rdx, [rbp - PSD_DIRFD]
    mov [rcx + PyDirEntryObject.de_dirfd], rdx
    mov rdi, [rbp - PSD_LIST]
    mov rsi, rcx
    mov [rbp - PSD_S1], rcx
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - PSD_S1]
    call obj_decref                 ; the list took its own

.psd_next:
    mov rax, [rbp - PSD_OFF]
    add rax, r12
    mov [rbp - PSD_OFF], rax
    jmp .psd_record

.psd_done:
    mov rdi, [rbp - PSD_FD]
    call sys_close
    mov qword [rbp - PSD_FD], -1
    mov rdi, [rbp - PSD_BUF]
    call ap_free
    mov qword [rbp - PSD_BUF], 0
    PD_PATH_DONE [rbp - PSD_OWNED]
    mov rdi, [rbp - PSD_PREFIX]
    test rdi, rdi
    jz .psd_wrap
    mov qword [rbp - PSD_PREFIX], 0
    call obj_decref

.psd_wrap:
    mov edi, PyScandirIterObject_size
    call ap_malloc
    test rax, rax
    jz .psd_fail
    INIT_OBJ_RC rax
    lea rcx, [rel scandir_iter_type]
    mov [rax + PyScandirIterObject.ob_type], rcx
    mov rcx, [rbp - PSD_LIST]
    mov [rax + PyScandirIterObject.sd_list], rcx    ; takes over the reference
    mov qword [rbp - PSD_LIST], 0
    mov qword [rax + PyScandirIterObject.sd_index], 0
    pop r12
    pop rbx
    leave
    ret

.psd_fail_pop:
    mov rdi, [rbp - PSD_S1]
    test rdi, rdi
    jz .psd_fail
    call obj_decref
.psd_fail:
    call posixdir_cleanup
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC posix_scandir

;; ============================================================================
;; posixdir_cleanup() -> void
;;
;; Everything posix_scandir may be holding, released in one place, for its
;; error exit.  It reads the caller's frame through rbp, which is why it
;; carves none of its own.
;; ============================================================================
DEF_FUNC_LOCAL posixdir_cleanup, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rbp                ; this frame's rbp
    mov rbx, [rbx]              ; the caller's

    PD_PATH_DONE [rbx - PSD_OWNED]
    mov rdi, [rbx - PSD_FD]
    test rdi, rdi
    jl .pdc_buf
    call sys_close
    mov qword [rbx - PSD_FD], -1
.pdc_buf:
    mov rdi, [rbx - PSD_BUF]
    test rdi, rdi
    jz .pdc_list
    mov qword [rbx - PSD_BUF], 0
    call ap_free
.pdc_list:
    mov rdi, [rbx - PSD_LIST]
    test rdi, rdi
    jz .pdc_prefix
    mov qword [rbx - PSD_LIST], 0
    call obj_decref
.pdc_prefix:
    mov rdi, [rbx - PSD_PREFIX]
    test rdi, rdi
    jz .pdc_out
    mov qword [rbx - PSD_PREFIX], 0
    call obj_decref
.pdc_out:
    pop rbx
    leave
    ret
END_FUNC posixdir_cleanup

%macro PD_ADD_FN_KW 2
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    extern dict_add_builtin_func_kw
    call dict_add_builtin_func_kw
%endmacro

%macro PD_ADD_FN 2              ; %1 = the name symbol, %2 = the implementation
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    call dict_add_builtin_func
%endmacro

;; ============================================================================
;; posixdir_register(rdi = the posix module dict) -> void
;; Puts scandir and DirEntry in it.
;; ============================================================================
PDR_ENT   equ 8
PDR_KEY   equ 16
PDR_FRAME equ 32            ; + 1 push = 40 ... padded below
DEF_FUNC posixdir_register, PDR_FRAME
    push r12
    push rbx                    ; 32 + 16 = 48, so the calls below are aligned
    mov r12, rdi

    MODULE_ADD_FUNC posix_scandir, pd_n_scandir

    ; The methods go in each type's tp_dict, not just behind tp_getattr.  The
    ; stdlib asks by name -- os.fspath looks up __fspath__ on the TYPE, and a
    ; slot with no matching entry answers that question wrong.
    call dict_new
    test rax, rax
    jz .pdr_no_dict
    mov rbx, rax
    lea rcx, [rel direntry_type]
    mov [rcx + PyTypeObject.tp_dict], rax
    PD_ADD_FN_KW de_n_is_dir,     direntry_method_is_dir
    PD_ADD_FN_KW de_n_is_file,    direntry_method_is_file
    PD_ADD_FN de_n_is_symlink, direntry_method_is_symlink
    PD_ADD_FN_KW de_n_stat,       direntry_method_stat
    PD_ADD_FN de_n_inode,      direntry_method_inode
    PD_ADD_FN_KW de_n_is_junction, direntry_method_is_junction
    PD_ADD_FN de_n_fspath,     direntry_method_fspath
    PD_ADD_FN de_n_reduce,     direntry_method_reduce
    PD_ADD_FN de_n_reduce_ex,  direntry_method_reduce
    mov rdi, rbx
    extern add_class_getitem
    call add_class_getitem

    call dict_new
    test rax, rax
    jz .pdr_no_dict
    mov rbx, rax
    lea rcx, [rel scandir_iter_type]
    mov [rcx + PyTypeObject.tp_dict], rax
    PD_ADD_FN sd_n_close, scandir_iter_method_close
    PD_ADD_FN sd_n_enter, scandir_iter_method_enter
    PD_ADD_FN sd_n_exit,  scandir_iter_method_exit
    ; ...and the two the iterator protocol is asked for BY NAME.  init_iter's
    ; table leaves this type out because it already has a tp_dict, and its
    ; header says the two entries are added "in the block that built it" --
    ; which is this one, and they were not: hasattr(os.scandir('.'),
    ; '__next__') was False and both thunks were dead code.
    extern scandir_iter_method_next
    extern scandir_iter_method_iter
    PD_ADD_FN sd_n_next, scandir_iter_method_next
    PD_ADD_FN sd_n_iter, scandir_iter_method_iter

    ; Stamp both, as every type built in src/methods/init.asm is stamped.
    ; Without it a method here is indistinguishable from a module-level
    ; function -- same type, same func_kind, no owner -- so nothing can tell
    ; that DirEntry.is_dir is a descriptor and os.unlink is not.  It also
    ; installs the receiver check and gives the repr a method's wording.
    extern type_stamp_methods
    lea rdi, [rel direntry_type]
    call type_stamp_methods
    lea rdi, [rel scandir_iter_type]
    call type_stamp_methods
.pdr_no_dict:

    lea rax, [rel direntry_type]
    INCREF rax
    mov [rbp - PDR_ENT], rax
    lea rdi, [rel pd_n_DirEntry]
    call str_from_cstr_heap
    mov [rbp - PDR_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - PDR_ENT]
    call dict_set_str
    mov rdi, [rbp - PDR_ENT]
    call obj_decref
    mov rdi, [rbp - PDR_KEY]
    call obj_decref

    pop rbx
    pop r12
    leave
    ret
END_FUNC posixdir_register

section .rodata

de_name_str:  db "posix.DirEntry", 0
sd_name_str:  db "posix.ScandirIterator", 0

de_n_name:       db "name", 0
de_n_path:       db "path", 0
de_n_is_dir:     db "is_dir", 0
de_n_is_file:    db "is_file", 0
de_n_is_symlink: db "is_symlink", 0
de_n_stat:       db "stat", 0
de_n_inode:      db "inode", 0
de_n_is_junction: db "is_junction", 0
de_n_fspath:     db "__fspath__", 0
de_n_reduce:     db "__reduce__", 0
de_n_reduce_ex:  db "__reduce_ex__", 0

sd_n_close:  db "close", 0
sd_n_next:   db "__next__", 0
sd_n_iter:   db "__iter__", 0
sd_n_enter:  db "__enter__", 0
sd_n_exit:   db "__exit__", 0

pd_n_scandir:  db "scandir", 0
pd_n_DirEntry: db "DirEntry", 0

section .data

extern type_type
extern iter_self

align 8
direntry_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq de_name_str              ; tp_name
    dq PyDirEntryObject_size    ; tp_basicsize
    dq direntry_dealloc         ; tp_dealloc
    dq direntry_repr            ; tp_repr
    dq direntry_repr            ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq direntry_getattr         ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq direntry_new_refused     ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq 0                        ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
scandir_iter_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq sd_name_str              ; tp_name
    dq PyScandirIterObject_size ; tp_basicsize
    dq scandir_iter_dealloc     ; tp_dealloc
    dq 0                        ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq scandir_iter_getattr     ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq iter_self                ; tp_iter
    dq scandir_iter_next        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq 0                        ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq 0                        ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
