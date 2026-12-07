; pathconfig.asm - where the interpreter finds itself, and its library
;
; CPython's getpath: before the first import, work out which installation this
; binary belongs to, and from that the prefix, the standard library, the
; directory beside it that holds what stands in for C modules, and what
; sys.executable should say.  Everything here is computed once, into fixed
; buffers, and read by import_init (sys.path) and sys_module_init (sys.prefix
; and friends).  No object is built and nothing can raise: this runs before
; there is anything to raise into.
;
; Two layouts are recognised, by a landmark each, and the first that answers
; wins:
;
;   build tree    <dir of binary>/stdlib/os.py
;                 stdlib  = <dir>/stdlib      CPython's Lib/, unmodified
;                 dynload = <dir>/lib         the stand-ins for C modules
;                 extra   = <dir>/tests/cpython
;                 prefix  = <dir>
;
;   installed     <prefix>/lib/python3.12/os.py, <prefix> = the binary's
;                 directory's parent -- CPython's own layout, names and all,
;                 because site.py, sysconfig, venv and pip each build paths
;                 from those names and none of them would find anything else
;                 stdlib  = <prefix>/lib/python3.12
;                 dynload = <prefix>/lib/python3.12/lib-dynload
;
; The binary is located through /proc/self/exe, which resolves symlinks: a
; venv's bin/python is a symlink to the real interpreter, so the library is
; found from the real one while sys.executable keeps the venv's path, and
; site.py takes the venv from there exactly as it does under CPython.
;
; sys.executable is NOT the resolved path, for that reason.  It is argv[0]
; made absolute when it has a slash in it, and otherwise the first PATH entry
; holding an executable of that name -- which is what CPython does, and what
; puts a venv's bin/ directory in it.

%include "macros.inc"

extern ap_free
extern ap_malloc
extern exe_path
extern getenv
extern list_append
extern main_orig_argv
extern main_sysflags
extern obj_decref
extern str_from_cstr_heap
extern sys_access
extern sys_close
extern sys_getcwd
extern sys_open
extern sys_read
extern sys_stat

PC_MAX   equ 4096               ; every buffer here, NUL included
F_OK     equ 0
X_OK     equ 1
O_RDONLY equ 0
S_IFMT   equ 0o170000
S_IFREG  equ 0o100000
ST_MODE  equ 24                 ; struct stat.st_mode on x86-64
ST_SIZE  equ 48                 ; struct stat.st_size on x86-64

section .bss
global pc_executable, pc_prefix, pc_zippath, pc_stdlib, pc_dynload, pc_extra, pc_has_pth
pc_executable: resb PC_MAX      ; sys.executable
pc_prefix:     resb PC_MAX      ; sys.prefix, and the base_ and exec_ ones
pc_zippath:    resb PC_MAX      ; <prefix>/lib/python312.zip
pc_stdlib:     resb PC_MAX      ; CPython's Lib/
pc_dynload:      resb PC_MAX      ; lib/, the stand-ins for C modules
pc_dynload_real: resb PC_MAX      ; realpath(pc_dynload), for symlinked lib/
pc_extra:      resb PC_MAX      ; tests/cpython in a build tree, else empty
pc_tmp:        resb PC_MAX      ; scratch for the probes
pc_script:     resb PC_MAX      ; the main script, made absolute
pc_pth_dir:    resb PC_MAX      ; directory holding <exe>._pth
pc_pth_buf:    resq 1           ; heap buffer with <exe>._pth contents
pc_pth_len:    resq 1           ; byte length of pc_pth_buf
pc_has_pth:    resb 1           ; 1 if <exe>._pth was found

section .text

;; ============================================================================
;; pc_append(rdi = NUL-terminated buffer of PC_MAX bytes,
;;           rsi = C string) -> rax = the new length
;;
;; Appends as much of the string as fits, always leaving the buffer
;; terminated.  A path that does not fit is truncated rather than overrun; it
;; then fails whatever probe it is for, which is the right answer for a path
;; longer than PATH_MAX anyway.
;; ============================================================================
DEF_FUNC_BARE_LOCAL pc_append
    xor eax, eax
.pa_end:
    cmp byte [rdi + rax], 0
    je .pa_copy
    inc rax
    jmp .pa_end
.pa_copy:
    movzx ecx, byte [rsi]
    test cl, cl
    jz .pa_done
    cmp rax, PC_MAX - 1
    jae .pa_done
    mov [rdi + rax], cl
    inc rax
    inc rsi
    jmp .pa_copy
.pa_done:
    mov byte [rdi + rax], 0
    ret
END_FUNC pc_append

;; ============================================================================
;; pc_set(rdi = buffer of PC_MAX bytes, rsi = C string) -> rax = the length
;;
;; The buffer becomes a copy of the string.
;; ============================================================================
DEF_FUNC_BARE_LOCAL pc_set
    mov byte [rdi], 0
    jmp pc_append
END_FUNC pc_set

;; ============================================================================
;; pc_dirname(rdi = NUL-terminated path) -> nothing; truncated in place
;;
;; "/a/b/c" becomes "/a/b", "/c" becomes "/", and a path with no slash at all
;; becomes empty.
;; ============================================================================
DEF_FUNC_BARE_LOCAL pc_dirname
    xor eax, eax
    mov rcx, -1                 ; index of the last '/'
.pd_scan:
    movzx edx, byte [rdi + rax]
    test dl, dl
    jz .pd_cut
    cmp dl, '/'
    jne .pd_next
    mov rcx, rax
.pd_next:
    inc rax
    jmp .pd_scan
.pd_cut:
    test rcx, rcx
    js .pd_empty
    jnz .pd_at
    mov byte [rdi + 1], 0       ; the slash is the root: keep it
    ret
.pd_at:
    mov byte [rdi + rcx], 0
    ret
.pd_empty:
    mov byte [rdi], 0
    ret
END_FUNC pc_dirname

;; ============================================================================
;; pc_is_file(rdi = path) -> eax = 1 when it names a regular file, else 0
;; ============================================================================
PIF_STAT  equ 144               ; struct stat
PIF_FRAME equ 144
DEF_FUNC_LOCAL pc_is_file, PIF_FRAME
    lea rsi, [rbp - PIF_STAT]
    call sys_stat
    test rax, rax
    jnz .pif_no
    mov eax, [rbp - PIF_STAT + ST_MODE]
    and eax, S_IFMT
    cmp eax, S_IFREG
    jne .pif_no
    mov eax, 1
    leave
    ret
.pif_no:
    xor eax, eax
    leave
    ret
END_FUNC pc_is_file

;; ============================================================================
;; pc_normalize(rdi = NUL-terminated absolute path) -> nothing; in place
;;
;; os.path.normpath for a path that starts with '/': empty and "." components
;; are dropped, ".." removes the one before it and never climbs past the
;; root.  Symlinks are left alone, as abspath leaves them.  The result is never
;; longer than the input, so it is built over it.
;; ============================================================================
DEF_FUNC_BARE_LOCAL pc_normalize
    mov rsi, rdi                ; read cursor
    mov rdx, rdi                ; write cursor; [rdi] stays the root '/'
.pn_component:
    ; Skip slashes.
    cmp byte [rsi], '/'
    jne .pn_have
    inc rsi
    jmp .pn_component
.pn_have:
    cmp byte [rsi], 0
    je .pn_finish
    ; Measure the component.
    xor ecx, ecx
.pn_len:
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .pn_measured
    cmp al, '/'
    je .pn_measured
    inc rcx
    jmp .pn_len
.pn_measured:
    cmp rcx, 1
    jne .pn_not_dot
    cmp byte [rsi], '.'
    jne .pn_copy
    add rsi, rcx                ; "."
    jmp .pn_component
.pn_not_dot:
    cmp rcx, 2
    jne .pn_copy
    cmp word [rsi], '..'
    jne .pn_copy
    ; "..": back the write cursor up to the previous slash, not past the root.
    add rsi, rcx
.pn_up:
    cmp rdx, rdi
    je .pn_component
    dec rdx
    cmp byte [rdx], '/'
    jne .pn_up
    jmp .pn_component
.pn_copy:
    mov byte [rdx], '/'
    inc rdx
.pn_copy_byte:
    test rcx, rcx
    jz .pn_component
    mov al, [rsi]
    mov [rdx], al
    inc rsi
    inc rdx
    dec rcx
    jmp .pn_copy_byte
.pn_finish:
    cmp rdx, rdi
    jne .pn_term
    mov byte [rdx], '/'         ; everything collapsed: the root
    inc rdx
.pn_term:
    mov byte [rdx], 0
    ret
END_FUNC pc_normalize

;; ============================================================================
;; pc_abspath(rdi = buffer of PC_MAX bytes, rsi = path) -> nothing
;;
;; os.path.abspath: the working directory joined to a relative path, and
;; either kind normalised.  The buffer must not be the path.
;; ============================================================================
PAB_DST   equ 8
PAB_SRC   equ 16
PAB_FRAME equ 16
DEF_FUNC_LOCAL pc_abspath, PAB_FRAME
    mov [rbp - PAB_DST], rdi
    mov [rbp - PAB_SRC], rsi
    cmp byte [rsi], '/'
    jne .pab_relative
    call pc_set
    jmp .pab_norm
.pab_relative:
    mov esi, PC_MAX - 2
    call sys_getcwd
    test rax, rax
    js .pab_no_cwd
    mov rdi, [rbp - PAB_DST]
    CSTRING rsi, "/"
    call pc_append
    mov rdi, [rbp - PAB_DST]
    mov rsi, [rbp - PAB_SRC]
    call pc_append
    jmp .pab_norm
.pab_no_cwd:
    ; No working directory to resolve against: the path as given is the best
    ; there is, and normalising a relative one would make it wrong.
    mov rdi, [rbp - PAB_DST]
    mov rsi, [rbp - PAB_SRC]
    call pc_set
    leave
    ret
.pab_norm:
    mov rdi, [rbp - PAB_DST]
    call pc_normalize
    leave
    ret
END_FUNC pc_abspath

;; ============================================================================
;; pc_try_layout(rdi = candidate prefix, rsi = stdlib suffix,
;;               rdx = dynload suffix, rcx = extra suffix or 0)
;;   -> eax = 1 when the layout's landmark exists, and the four buffers set
;;
;; The landmark is os.py in the candidate stdlib directory, CPython's own.
;; ============================================================================
PTL_PREFIX equ 8
PTL_STDLIB equ 16
PTL_DYN    equ 24
PTL_EXTRA  equ 32
PTL_FRAME  equ 32
DEF_FUNC_LOCAL pc_try_layout, PTL_FRAME
    mov [rbp - PTL_PREFIX], rdi
    mov [rbp - PTL_STDLIB], rsi
    mov [rbp - PTL_DYN], rdx
    mov [rbp - PTL_EXTRA], rcx

    mov rsi, rdi
    lea rdi, [rel pc_tmp]
    call pc_set
    lea rdi, [rel pc_tmp]
    mov rsi, [rbp - PTL_STDLIB]
    call pc_append
    lea rdi, [rel pc_tmp]
    CSTRING rsi, "/os.py"
    call pc_append
    lea rdi, [rel pc_tmp]
    call pc_is_file
    test eax, eax
    jz .ptl_out

    lea rdi, [rel pc_stdlib]
    mov rsi, [rbp - PTL_PREFIX]
    call pc_set
    lea rdi, [rel pc_stdlib]
    mov rsi, [rbp - PTL_STDLIB]
    call pc_append

    lea rdi, [rel pc_dynload]
    mov rsi, [rbp - PTL_PREFIX]
    call pc_set
    lea rdi, [rel pc_dynload]
    mov rsi, [rbp - PTL_DYN]
    call pc_append

    mov byte [rel pc_extra], 0
    cmp qword [rbp - PTL_EXTRA], 0
    je .ptl_prefix
    lea rdi, [rel pc_extra]
    mov rsi, [rbp - PTL_PREFIX]
    call pc_set
    lea rdi, [rel pc_extra]
    mov rsi, [rbp - PTL_EXTRA]
    call pc_append

.ptl_prefix:
    ; Last, because the candidate may BE pc_prefix's own contents.
    lea rdi, [rel pc_tmp]
    mov rsi, [rbp - PTL_PREFIX]
    call pc_set
    lea rdi, [rel pc_prefix]
    lea rsi, [rel pc_tmp]
    call pc_set
    mov eax, 1
.ptl_out:
    leave
    ret
END_FUNC pc_try_layout

;; ============================================================================
;; pc_find_executable(rdi = argv[0]) -> nothing; pc_executable set
;;
;; A name with a slash in it is a path, made absolute.  A bare name is looked
;; up on PATH, the first entry holding an executable regular file of that name
;; winning; an empty entry is the working directory.  When neither answers --
;; no PATH, or a name that is not on it -- the resolved binary is the answer,
;; which is still a path that runs this interpreter.
;; ============================================================================
PFE_NAME  equ 8
PFE_CUR   equ 16                ; cursor into PATH
PFE_FRAME equ 16
DEF_FUNC_LOCAL pc_find_executable, PFE_FRAME
    mov [rbp - PFE_NAME], rdi
    test rdi, rdi
    jz .pfe_fallback
    cmp byte [rdi], 0
    je .pfe_fallback
    mov rsi, rdi
.pfe_slash:
    movzx eax, byte [rsi]
    test al, al
    jz .pfe_search
    cmp al, '/'
    je .pfe_path
    inc rsi
    jmp .pfe_slash

.pfe_path:
    lea rdi, [rel pc_executable]
    mov rsi, [rbp - PFE_NAME]
    call pc_abspath
    leave
    ret

.pfe_search:
    CSTRING rdi, "PATH"
    call getenv
    test rax, rax
    jz .pfe_fallback
    mov [rbp - PFE_CUR], rax
.pfe_entry:
    ; pc_tmp = the entry, or "." for an empty one; then "/" and the name.
    mov rsi, [rbp - PFE_CUR]
    lea rdi, [rel pc_tmp]
    xor ecx, ecx
.pfe_copy:
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .pfe_copied
    cmp al, ':'
    je .pfe_copied
    cmp rcx, PC_MAX - 2
    jae .pfe_skip
    mov [rdi + rcx], al
    inc rcx
    jmp .pfe_copy
.pfe_copied:
    test rcx, rcx
    jnz .pfe_have_dir
    mov byte [rdi], '.'
    inc rcx
.pfe_have_dir:
    mov byte [rdi + rcx], 0
    add [rbp - PFE_CUR], rcx    ; past the entry ...
    cmp byte [rel pc_tmp], '.'  ; ... which "." was not a character of
    jne .pfe_join
    cmp byte [rel pc_tmp + 1], 0
    jne .pfe_join
    mov rax, [rbp - PFE_CUR]
    cmp byte [rax - 1], '.'
    je .pfe_join
    dec qword [rbp - PFE_CUR]   ; the empty entry consumed nothing
.pfe_join:
    lea rdi, [rel pc_tmp]
    CSTRING rsi, "/"
    call pc_append
    lea rdi, [rel pc_tmp]
    mov rsi, [rbp - PFE_NAME]
    call pc_append
    lea rdi, [rel pc_tmp]
    call pc_is_file
    test eax, eax
    jz .pfe_next
    lea rdi, [rel pc_tmp]
    mov esi, X_OK
    call sys_access
    test rax, rax
    jnz .pfe_next
    lea rdi, [rel pc_executable]
    lea rsi, [rel pc_tmp]
    call pc_abspath
    leave
    ret
.pfe_skip:
    ; An entry longer than a path can be: step over it whole.
    mov rsi, [rbp - PFE_CUR]
.pfe_skip_byte:
    movzx eax, byte [rsi]
    test al, al
    jz .pfe_fallback
    cmp al, ':'
    je .pfe_skipped
    inc rsi
    jmp .pfe_skip_byte
.pfe_skipped:
    mov [rbp - PFE_CUR], rsi
.pfe_next:
    mov rax, [rbp - PFE_CUR]
    cmp byte [rax], 0
    je .pfe_fallback
    inc qword [rbp - PFE_CUR]   ; the ':'
    jmp .pfe_entry

.pfe_fallback:
    lea rdi, [rel pc_executable]
    mov esi, PC_MAX - 1
    call exe_path
    lea rcx, [rel pc_executable]
    mov byte [rcx + rax], 0
    leave
    ret
END_FUNC pc_find_executable

;; ============================================================================
;; pc_try_dir(rdi = the directory a binary sits in) -> eax = 1 when a build
;;   tree or an installation is found from it, and the buffers set
;; ============================================================================
PTD_DIR   equ PC_MAX
PTD_FRAME equ PC_MAX
DEF_FUNC_LOCAL pc_try_dir, PTD_FRAME
    mov rsi, rdi
    lea rdi, [rbp - PTD_DIR]
    call pc_set
    ; The build tree.
    lea rdi, [rbp - PTD_DIR]
    CSTRING rsi, "/stdlib"
    CSTRING rdx, "/lib"
    CSTRING rcx, "/tests/cpython"
    call pc_try_layout
    test eax, eax
    jnz .ptd_out
    ; An installation: the library is under the parent of bin/.
    lea rdi, [rbp - PTD_DIR]
    call pc_dirname
    lea rdi, [rbp - PTD_DIR]
    CSTRING rsi, "/lib/python3.12"
    CSTRING rdx, "/lib/python3.12/lib-dynload"
    xor ecx, ecx
    call pc_try_layout
.ptd_out:
    leave
    ret
END_FUNC pc_try_dir

;; ============================================================================
;; pc_venv_home(rdi = the binary's directory, rsi = an out buffer of PC_MAX)
;;   -> eax = 1 with the buffer holding pyvenv.cfg's `home`, else 0
;;
;; pyvenv.cfg is looked for beside the binary and one directory up, where
;; venv puts it.  Lines are `key = value`; only `home` is read, spaces
;; around either side stripped, as site.py strips them.
;; ============================================================================
PVH_OUT   equ 8
PVH_FD    equ 16
PVH_N     equ 24
PVH_TRY   equ 32                ; 0 beside the binary, 1 one directory up
PVH_PATH  equ 48 + PC_MAX       ; the file's path
PVH_BUF   equ 48 + 2 * PC_MAX   ; its contents
PVH_FRAME equ 48 + 2 * PC_MAX
DEF_FUNC_LOCAL pc_venv_home, PVH_FRAME
    mov [rbp - PVH_OUT], rsi
    mov rsi, rdi
    lea rdi, [rbp - PVH_PATH]
    call pc_set
    mov qword [rbp - PVH_TRY], 0
.pvh_try:
    lea rdi, [rbp - PVH_PATH]
    CSTRING rsi, "/pyvenv.cfg"
    call pc_append
    lea rdi, [rbp - PVH_PATH]
    xor esi, esi
    xor edx, edx
    call sys_open
    test rax, rax
    jns .pvh_read
    ; Not here: one directory up, once.
    cmp qword [rbp - PVH_TRY], 0
    jne .pvh_no
    inc qword [rbp - PVH_TRY]
    lea rdi, [rbp - PVH_PATH]
    call pc_dirname                 ; drop /pyvenv.cfg
    lea rdi, [rbp - PVH_PATH]
    call pc_dirname                 ; and the binary's directory
    jmp .pvh_try
.pvh_read:
    mov [rbp - PVH_FD], rax
    mov rdi, rax
    lea rsi, [rbp - PVH_BUF]
    mov edx, PC_MAX - 1
    call sys_read
    test rax, rax
    jns .pvh_have
    xor eax, eax
.pvh_have:
    mov [rbp - PVH_N], rax
    mov rdi, [rbp - PVH_FD]
    call sys_close
    lea rsi, [rbp - PVH_BUF]
    mov rax, [rbp - PVH_N]
    mov byte [rsi + rax], 0
    ; Scan line by line for "home".
.pvh_line:
    cmp byte [rsi], 0
    je .pvh_no
.pvh_lead:
    cmp byte [rsi], ' '
    je .pvh_lead_skip
    cmp byte [rsi], 9
    jne .pvh_key
.pvh_lead_skip:
    inc rsi
    jmp .pvh_lead
.pvh_key:
    cmp dword [rsi], 'home'
    jne .pvh_next
    lea rdx, [rsi + 4]
.pvh_eq_sp:
    cmp byte [rdx], ' '
    je .pvh_eq_skip
    cmp byte [rdx], 9
    jne .pvh_eq
.pvh_eq_skip:
    inc rdx
    jmp .pvh_eq_sp
.pvh_eq:
    cmp byte [rdx], '='
    jne .pvh_next
    inc rdx
.pvh_val_sp:
    cmp byte [rdx], ' '
    je .pvh_val_skip
    cmp byte [rdx], 9
    jne .pvh_val
.pvh_val_skip:
    inc rdx
    jmp .pvh_val_sp
.pvh_val:
    ; Copy to the end of the line, then strip trailing space and CR.
    mov rdi, [rbp - PVH_OUT]
    xor ecx, ecx
.pvh_copy:
    movzx eax, byte [rdx + rcx]
    test al, al
    jz .pvh_copied
    cmp al, 10
    je .pvh_copied
    cmp rcx, PC_MAX - 2
    jae .pvh_copied
    mov [rdi + rcx], al
    inc rcx
    jmp .pvh_copy
.pvh_copied:
    test rcx, rcx
    jz .pvh_term
    movzx eax, byte [rdi + rcx - 1]
    cmp al, ' '
    je .pvh_trim
    cmp al, 13
    je .pvh_trim
    cmp al, 9
    jne .pvh_term
.pvh_trim:
    dec rcx
    jmp .pvh_copied
.pvh_term:
    mov byte [rdi + rcx], 0
    test rcx, rcx
    jz .pvh_no
    mov eax, 1
    leave
    ret
.pvh_next:
    cmp byte [rsi], 0
    je .pvh_no
    cmp byte [rsi], 10
    je .pvh_next_line
    inc rsi
    jmp .pvh_next
.pvh_next_line:
    inc rsi
    jmp .pvh_line
.pvh_no:
    xor eax, eax
    leave
    ret
END_FUNC pc_venv_home

;; ============================================================================
;; pathconfig_init() -> nothing; the five pc_ buffers set
;;
;; Called once, from import_init, before sys or sys.path exists.
;; ============================================================================
PCI_DIR   equ PC_MAX            ; the binary's directory
PCI_FRAME equ PC_MAX
DEF_FUNC pathconfig_init, PCI_FRAME
    lea rdi, [rbp - PCI_DIR]
    mov esi, PC_MAX - 1
    call exe_path
    lea rdi, [rbp - PCI_DIR]
    mov byte [rdi + rax], 0
    call pc_dirname

    lea rdi, [rbp - PCI_DIR]
    call pc_try_dir
    test eax, eax
    jnz .pci_exe

    ; A venv made with copies rather than symlinks: the binary is the venv's
    ; own, and its pyvenv.cfg names the installation it came from (`home`,
    ; that installation's bin/).  CPython's getpath reads the same key.
    lea rdi, [rbp - PCI_DIR]
    lea rsi, [rel pc_tmp]
    call pc_venv_home
    test eax, eax
    jz .pci_neither
    lea rdi, [rbp - PCI_DIR]
    lea rsi, [rel pc_tmp]
    call pc_set
    lea rdi, [rbp - PCI_DIR]
    call pc_try_dir
    test eax, eax
    jnz .pci_exe

.pci_neither:
    ; Fallback: use the binary's own directory as a build-tree layout.  Imports
    ; beyond builtins will fail naming the missing module.
    lea rdi, [rbp - PCI_DIR]
    mov esi, PC_MAX - 1
    call exe_path
    lea rdi, [rbp - PCI_DIR]
    mov byte [rdi + rax], 0
    call pc_dirname
    lea rdi, [rel pc_prefix]
    lea rsi, [rbp - PCI_DIR]
    call pc_set
    lea rdi, [rel pc_stdlib]
    lea rsi, [rbp - PCI_DIR]
    call pc_set
    lea rdi, [rel pc_stdlib]
    CSTRING rsi, "/stdlib"
    call pc_append
    lea rdi, [rel pc_dynload]
    lea rsi, [rbp - PCI_DIR]
    call pc_set
    lea rdi, [rel pc_dynload]
    CSTRING rsi, "/lib"
    call pc_append
    mov byte [rel pc_extra], 0

.pci_exe:
    ; Populate <pc_prefix>/lib/python312.zip on sys.path (CPython getpath zippath).
    lea rdi, [rel pc_zippath]
    lea rsi, [rel pc_prefix]
    call pc_set
    lea rdi, [rel pc_zippath]
    CSTRING rsi, "/lib/python312.zip"
    call pc_append

    ; Canonicalize pc_stdlib when it traverses a symlink so sys._stdlib_dir,
    ; FrozenImporter.__file__, and site.removeduppaths() agree with os.__file__.
    extern realpath
    cmp byte [rel pc_stdlib], 0
    je .pci_std_real_done
    lea rdi, [rel pc_stdlib]
    lea rsi, [rel pc_tmp]
    call realpath
    test rax, rax
    jz .pci_std_real_done
    lea rdi, [rel pc_stdlib]
    lea rsi, [rel pc_tmp]
    call pc_set
.pci_std_real_done:
    ; Resolve symlinks on pc_dynload once so pc_is_dynload_path recognizes
    ; stand-in co_filenames baked at compile time when lib/ is a symlink.
    mov byte [rel pc_dynload_real], 0
    cmp byte [rel pc_dynload], 0
    je .pci_real_done
    lea rdi, [rel pc_dynload]
    lea rsi, [rel pc_dynload_real]
    call realpath
    test rax, rax
    jnz .pci_real_done
    mov byte [rel pc_dynload_real], 0
.pci_real_done:
    xor edi, edi
    mov rax, [rel main_orig_argv]
    test rax, rax
    jz .pci_have_argv0
    mov rdi, [rax]
.pci_have_argv0:
    call pc_find_executable
    call pc_check_pth
    leave
    ret
END_FUNC pathconfig_init

;; ============================================================================
;; pc_check_pth() -> nothing
;; Look for <pc_executable>._pth.  If present as a regular file, read it into
;; pc_pth_buf, record pc_pth_dir, set pc_has_pth = 1, and set SF_NO_SITE = 1
;; unless an "import site" line appears.
;; ============================================================================
PCP_STAT  equ 144
PCP_FD    equ 152
PCP_FRAME equ 160               ; + 2 pushes = 176, 16-aligned
DEF_FUNC_LOCAL pc_check_pth, PCP_FRAME
    push rbx
    push r12

    lea rdi, [rel pc_tmp]
    lea rsi, [rel pc_executable]
    call pc_set
    lea rdi, [rel pc_tmp]
    CSTRING rsi, "._pth"
    call pc_append

    lea rdi, [rel pc_tmp]
    lea rsi, [rbp - PCP_STAT]
    call sys_stat
    test rax, rax
    jnz .pcp_done
    mov eax, [rbp - PCP_STAT + ST_MODE]
    and eax, S_IFMT
    cmp eax, S_IFREG
    jne .pcp_done

    lea rdi, [rel pc_tmp]
    mov esi, O_RDONLY
    xor edx, edx
    call sys_open
    test rax, rax
    js .pcp_done
    mov [rbp - PCP_FD], rax

    ; Record dirname(pth_file) before pc_tmp is reused.
    lea rdi, [rel pc_pth_dir]
    lea rsi, [rel pc_tmp]
    call pc_set
    lea rdi, [rel pc_pth_dir]
    call pc_dirname

    mov rbx, [rbp - PCP_STAT + ST_SIZE]
    test rbx, rbx
    jns .pcp_alloc
    xor ebx, ebx
.pcp_alloc:
    lea rdi, [rbx + 1]
    call ap_malloc
    mov r12, rax                ; buf
    xor ecx, ecx                ; total read
.pcp_read:
    cmp rcx, rbx
    jae .pcp_read_done
    push rcx
    sub rsp, 8
    mov rdi, [rbp - PCP_FD]
    lea rsi, [r12 + rcx]
    mov rdx, rbx
    sub rdx, rcx
    call sys_read
    add rsp, 8
    pop rcx
    test rax, rax
    jle .pcp_read_done
    add rcx, rax
    jmp .pcp_read
.pcp_read_done:
    mov byte [r12 + rcx], 0
    mov [rel pc_pth_buf], r12
    mov [rel pc_pth_len], rcx
    mov byte [rel pc_has_pth], 1
    push rcx
    sub rsp, 8
    mov rdi, [rbp - PCP_FD]
    call sys_close
    add rsp, 8
    pop rcx

    ; Scan lines for "import site" (after stripping trailing \r).
    ; If absent, suppress site import (SF_NO_SITE = 1).
    xor edx, edx                ; 1 if "import site" found
    mov rsi, r12                ; cursor
    lea r8, [r12 + rcx]         ; end
.pcp_line:
    cmp rsi, r8
    jae .pcp_scan_done
    mov rdi, rsi                ; line start
.pcp_eol:
    cmp rsi, r8
    jae .pcp_have_line
    cmp byte [rsi], 10
    je .pcp_have_line
    inc rsi
    jmp .pcp_eol
.pcp_have_line:
    mov r9, rsi                 ; line end
    cmp rsi, r8
    jae .pcp_trim_cr
    inc rsi                     ; advance past '\n'
.pcp_trim_cr:
    cmp r9, rdi
    jbe .pcp_line
    cmp byte [r9 - 1], 13
    jne .pcp_cmp_site
    dec r9
.pcp_cmp_site:
    mov rax, r9
    sub rax, rdi
    cmp rax, 11                 ; len("import site")
    jne .pcp_line
    mov r10, 'import s'
    cmp [rdi], r10
    jne .pcp_line
    cmp word [rdi + 8], 'it'
    jne .pcp_line
    cmp byte [rdi + 10], 'e'
    jne .pcp_line
    mov edx, 1
.pcp_scan_done:
    test edx, edx
    jnz .pcp_done
    mov byte [rel main_sysflags + SF_NO_SITE], 1
.pcp_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC pc_check_pth

;; ============================================================================
;; pathconfig_fill_pth(rdi = sys.path PyListObject*) -> nothing
;; Populate sys.path from pc_pth_buf, resolving relative entries against
;; pc_pth_dir, and free pc_pth_buf.
;; ============================================================================
PFP_LIST  equ 8
PFP_CUR   equ 16
PFP_END   equ 24
PFP_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
global pathconfig_fill_pth
DEF_FUNC pathconfig_fill_pth, PFP_FRAME
    push rbx
    push r12
    mov [rbp - PFP_LIST], rdi
    mov rbx, [rel pc_pth_buf]
    test rbx, rbx
    jz .pfp_done
    mov rax, [rel pc_pth_len]
    lea r12, [rbx + rax]
    mov [rbp - PFP_CUR], rbx
    mov [rbp - PFP_END], r12

.pfp_line:
    mov rsi, [rbp - PFP_CUR]
    cmp rsi, [rbp - PFP_END]
    jae .pfp_free
    mov rdi, rsi                ; line start
.pfp_eol:
    cmp rsi, [rbp - PFP_END]
    jae .pfp_got_eol
    cmp byte [rsi], 10
    je .pfp_got_eol
    inc rsi
    jmp .pfp_eol
.pfp_got_eol:
    mov r8, rsi                 ; line end
    cmp rsi, [rbp - PFP_END]
    jae .pfp_save_next
    inc rsi                     ; step over '\n'
.pfp_save_next:
    mov [rbp - PFP_CUR], rsi
    cmp r8, rdi
    jbe .pfp_line
    cmp byte [r8 - 1], 13
    jne .pfp_chk_empty
    dec r8
.pfp_chk_empty:
    mov rcx, r8
    sub rcx, rdi                ; line len
    jle .pfp_line
    cmp byte [rdi], '#'
    je .pfp_line
    ; Skip "import ..." lines
    cmp rcx, 7
    jb .pfp_build_path
    cmp dword [rdi], 'impo'
    jne .pfp_build_path
    cmp word [rdi + 4], 'rt'
    jne .pfp_build_path
    cmp byte [rdi + 6], ' '
    je .pfp_line

.pfp_build_path:
    ; Temporarily NUL-terminate line in pc_pth_buf (we own it and already saved next).
    mov byte [r8], 0
    cmp byte [rdi], '/'
    je .pfp_abs
    push rdi
    sub rsp, 8
    lea rdi, [rel pc_tmp]
    lea rsi, [rel pc_pth_dir]
    call pc_set
    lea rdi, [rel pc_tmp]
    CSTRING rsi, "/"
    call pc_append
    add rsp, 8
    pop rsi
    lea rdi, [rel pc_tmp]
    call pc_append
    jmp .pfp_norm
.pfp_abs:
    mov rsi, rdi
    lea rdi, [rel pc_tmp]
    call pc_set
.pfp_norm:
    lea rdi, [rel pc_tmp]
    call pc_normalize
    lea rdi, [rel pc_tmp]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - PFP_LIST]
    mov rsi, rax
    call list_append            ; err: startup, before anything can be sorting sys.path
    add rsp, 8
    pop rdi
    call obj_decref
    jmp .pfp_line

.pfp_free:
    mov rdi, [rel pc_pth_buf]
    mov qword [rel pc_pth_buf], 0
    mov qword [rel pc_pth_len], 0
    call ap_free
.pfp_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC pathconfig_fill_pth

;; ============================================================================
;; pathconfig_script(rdi = the script path as given) -> rax = C string
;;
;; The main script's path, made absolute, as CPython has done since 3.9: it
;; is __file__, the co_filename every traceback prints, and what sys.path[0]
;; is the directory of.  The buffer is static and lives as long as the
;; process.
;; ============================================================================
DEF_FUNC pathconfig_script
    mov rsi, rdi
    lea rdi, [rel pc_script]
    call pc_abspath
    lea rax, [rel pc_script]
    leave
    ret
END_FUNC pathconfig_script

;; ============================================================================
;; pathconfig_cwd_dir() -> rax = C string: the working directory, then "/"
;;
;; What -m puts at sys.path[0] is the working directory itself.  Handed to
;; sys_path_add_script_dir, which keeps everything before the last slash,
;; the trailing slash is what makes that the whole directory.
;; ============================================================================
DEF_FUNC pathconfig_cwd_dir
    lea rdi, [rel pc_script]
    CSTRING rsi, "."
    call pc_abspath
    lea rdi, [rel pc_script]
    CSTRING rsi, "/"
    call pc_append
    lea rax, [rel pc_script]
    leave
    ret
END_FUNC pathconfig_cwd_dir

section .bss
pc_path0: resb PC_MAX           ; what sys.path[0] is the directory of
section .text

;; ============================================================================
;; pathconfig_path0(rdi = the absolute script path) -> rax = C string
;;
;; The path sys.path[0] is the directory of.  A script that is a .pyc in a
;; __pycache__ directory -- `apython pkg/__pycache__/m.cpython-312.pyc` -- is
;; treated as the source beside it would be: the modules it imports live in
;; pkg/, and importlib, like CPython's, never imports from __pycache__ by a
;; bare name.  Anything else is the path unchanged.
;; ============================================================================
PP0_SRC   equ 8
PP0_FRAME equ 16
DEF_FUNC pathconfig_path0, PP0_FRAME
    mov [rbp - PP0_SRC], rdi
    mov rsi, rdi
    lea rdi, [rel pc_path0]
    call pc_set
    lea rdi, [rel pc_path0]
    call pc_dirname                 ; .../__pycache__, or not
    lea rdi, [rel pc_path0]
    xor eax, eax
.pp0_end:
    cmp byte [rdi + rax], 0
    je .pp0_have_len
    inc rax
    jmp .pp0_end
.pp0_have_len:
    cmp rax, 12
    jb .pp0_unchanged
    lea rsi, [rdi + rax - 12]
    cmp byte [rsi], '/'
    jne .pp0_unchanged
    mov rcx, '__pycach'
    cmp [rsi + 1], rcx
    jne .pp0_unchanged
    cmp word [rsi + 9], 'e_'
    jne .pp0_unchanged
    cmp byte [rsi + 11], '_'
    jne .pp0_unchanged
    ; Drop "/__pycache__", keep a trailing "/x" so the caller's last-slash
    ; cut leaves the parent directory.
    mov byte [rsi], 0
    lea rdi, [rel pc_path0]
    CSTRING rsi, "/x"
    call pc_append
    lea rax, [rel pc_path0]
    leave
    ret
.pp0_unchanged:
    mov rax, [rbp - PP0_SRC]
    leave
    ret
END_FUNC pathconfig_path0

;; ============================================================================
;; pc_is_dynload_path(rdi = const char *path, rsi = int64_t path_len,
;;                    rdx = const char *name) -> eax = 1 if path == pc_dynload/name
;; ABI: leaf
;; Pure read-only match against pc_dynload and its resolved realpath.
;; ============================================================================
DEF_FUNC_BARE pc_is_dynload_path
    xor r9d, r9d
.nlen:
    cmp byte [rdx + r9], 0
    je .have_nlen
    inc r9
    jmp .nlen
.have_nlen:
    lea r8, [rel pc_dynload]
    cmp byte [r8], 0
    je .try_real
    xor ecx, ecx
.dlen1:
    cmp byte [r8 + rcx], 0
    je .chk1
    inc rcx
    jmp .dlen1
.chk1:
    lea r10, [rcx + r9 + 1]
    cmp rsi, r10
    jne .try_real
    cmp byte [rdi + rcx], '/'
    jne .try_real
    xor r10d, r10d
.cmp_dir1:
    cmp r10, rcx
    jae .cmp_name1_start
    mov al, [rdi + r10]
    cmp al, [r8 + r10]
    jne .try_real
    inc r10
    jmp .cmp_dir1
.cmp_name1_start:
    lea r11, [rdi + rcx + 1]
    xor r10d, r10d
.cmp_name1:
    cmp r10, r9
    jae .yes
    mov al, [r11 + r10]
    cmp al, [rdx + r10]
    jne .try_real
    inc r10
    jmp .cmp_name1
.try_real:
    lea r8, [rel pc_dynload_real]
    cmp byte [r8], 0
    je .no
    xor ecx, ecx
.dlen2:
    cmp byte [r8 + rcx], 0
    je .chk2
    inc rcx
    jmp .dlen2
.chk2:
    lea r10, [rcx + r9 + 1]
    cmp rsi, r10
    jne .no
    cmp byte [rdi + rcx], '/'
    jne .no
    xor r10d, r10d
.cmp_dir2:
    cmp r10, rcx
    jae .cmp_name2_start
    mov al, [rdi + r10]
    cmp al, [r8 + r10]
    jne .no
    inc r10
    jmp .cmp_dir2
.cmp_name2_start:
    lea r11, [rdi + rcx + 1]
    xor r10d, r10d
.cmp_name2:
    cmp r10, r9
    jae .yes
    mov al, [r11 + r10]
    cmp al, [rdx + r10]
    jne .no
    inc r10
    jmp .cmp_name2
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC pc_is_dynload_path
