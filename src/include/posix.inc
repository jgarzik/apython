; posix.inc - POSIX stat/dirent/scandir/utsname structs and constants

%ifndef POSIX_INC
%define POSIX_INC

%include "object.inc"

; Linux x86-64 `struct stat`, as filled by stat/lstat/fstat syscalls.
;
; st_mode, st_uid, and st_gid are 32-bit -- always read them with 32-bit loads
; so the neighbouring field is not ORed in.
struc StatBuf
    .st_dev:        resq 1  ; +0
    .st_ino:        resq 1  ; +8
    .st_nlink:      resq 1  ; +16
    .st_mode:       resd 1  ; +24  (32-bit)
    .st_uid:        resd 1  ; +28  (32-bit)
    .st_gid:        resd 1  ; +32  (32-bit)
    .st_pad0:       resd 1  ; +36
    .st_rdev:       resq 1  ; +40
    .st_size:       resq 1  ; +48
    .st_blksize:    resq 1  ; +56
    .st_blocks:     resq 1  ; +64
    .st_atime:      resq 1  ; +72
    .st_atime_ns:   resq 1  ; +80
    .st_mtime:      resq 1  ; +88
    .st_mtime_ns:   resq 1  ; +96
    .st_ctime:      resq 1  ; +104
    .st_ctime_ns:   resq 1  ; +112
    .st_unused:     resq 3  ; +120
endstruc                    ; 144 bytes

; linux_dirent64, the record getdents64 writes.  d_reclen is the stride to the
; next record and is TWO bytes: a 64-bit read of it ORs in d_type and five
; bytes of the name.  lint.py derives widths from `resd` and so does not catch
; a `resw`.
; posix.DirEntry -- one directory entry, as scandir() hands it back.  It keeps
; what getdents64 already told us (the name and d_type) so the ordinary
; is_dir()/is_file() questions cost no syscall at all, which is the whole point
; of scandir over listdir + stat.
struc PyDirEntryObject
    OB_HEAD
    .de_name:   resq 1      ; +24: PyStrObject*, owned
    .de_path:   resq 1      ; +32: PyStrObject*, owned -- the scandir argument
                            ;      joined to the name, which is what .path is
    .de_type:   resq 1      ; +40: d_type from the dirent, DT_UNKNOWN if the
                            ;      filesystem did not say
    .de_ino:    resq 1      ; +48: d_ino, what .inode() answers
    .de_dirfd:  resq 1      ; +56: dir_fd from scandir(fd), or -100 (AT_FDCWD)
endstruc

; The iterator scandir() returns.  It holds the entries it has already built --
; the directory is read in one pass, where CPython reads it lazily -- and a
; context manager's close() drops them.
struc PyScandirIterObject
    OB_HEAD
    .sd_list:   resq 1      ; +24: PyListObject* of DirEntry, owned; 0 = closed
    .sd_index:  resq 1      ; +32
endstruc

struc LinuxDirent64
    .d_ino:    resq 1   ; +0
    .d_off:    resq 1   ; +8
    .d_reclen: resw 1   ; +16  (16-bit -- the stride)
    .d_type:   resb 1   ; +18
    .d_name:            ; +19, NUL-terminated
endstruc

; Linux's `struct utsname`: six fixed 65-byte NUL-terminated fields.  os.uname()
; exposes the first five; the sixth, domainname, is a GNU extension CPython
; does not report.
UTSNAME_FIELD equ 65
UTSNAME_SIZE  equ 65 * 6

; d_type values
DT_UNKNOWN equ 0
DT_FIFO    equ 1
DT_CHR     equ 2
DT_DIR     equ 4
DT_BLK     equ 6
DT_REG     equ 8
DT_LNK     equ 10
DT_SOCK    equ 12

; POSIX_CHECK_RET reg, filename_value, exit
;
; The kernel returns -errno in [-4095, -1] and the result otherwise.  As an
; unsigned compare that is "at or above -4095", which is the standard test
; and needs no sign handling.  A negative errno becomes a pending OSError
; (set_oserror) and control goes to the caller's error exit.
%macro POSIX_CHECK_RET 3        ; %1 = the result register, %2 = filename Value,
                                ; %3 = the caller's error exit
    cmp %1, -4095
    jb %%ok
    mov rdi, %1
    neg rdi
    mov rsi, %2
    call set_oserror
    jmp %3
%%ok:
%endmacro

; PM_MISSING func, arg, pos, exit -- the three-argument form of the arity
; error (posix_set_missing).
%macro PM_MISSING 4             ; %4 = the caller's error exit
    CSTRING rdi, %1
    CSTRING rsi, %2
    mov edx, %3
    call posix_set_missing      ; err: it always fails; %4 is where that goes
    jmp %4
%endmacro

%endif ; POSIX_INC
