; posixexec.asm - the string vectors execve() takes, and os.execv/os.execve.
;
; CPython's parse_arglist and parse_envlist (Modules/posixmodule.c) and
; _PySequence_BytesToCharpArray.  Each vector is its own allocation and so is
; each string in it, so nothing Python does to the arguments while they are
; converted, or on another thread while execve() reads them, can move one.
; posix_spawn (posixspawn.asm) and _posixsubprocess (posixsubprocess.asm) use
; the same vectors.

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "posix.inc"
%include "posixpath.inc"
%include "syscall.inc"
%include "errno.inc"
%include "audit.inc"
%include "clinic.inc"

extern posix_path_fd_arg
extern ap_free
extern ap_malloc
extern ap_memcpy
extern ap_strlen
extern audit_emit_typed
extern audit_posix_path_val
extern builtin_len
extern bytes_type
extern clinic_bind
extern environ
extern exc_IndexError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern list_append
extern list_from_iterable
extern list_new
extern list_type
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_getattr_raw
extern obj_getitem
extern posix_embedded_nul
extern posix_path_arg
extern set_attribute_error
extern set_exception
extern set_oserror
extern str_from_cstr_heap
extern sys_execve
extern tuple_type
extern v_int_bias

global posix_execv
global posix_execve
global xv_args
global xv_args_env
global xv_bytes
global xv_free

section .text

;; ============================================================================
;; xv_free(rdi = a vector, or 0) -> nothing
;; ============================================================================
DEF_FUNC xv_free
    push rbx
    push r12
    test rdi, rdi
    jz .done
    mov rbx, rdi
    xor r12d, r12d
.each:
    mov rdi, [rbx + r12*8]
    test rdi, rdi
    jz .vector
    call ap_free
    inc r12
    jmp .each
.vector:
    mov rdi, rbx
    call ap_free
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC xv_free

;; ============================================================================
;; xv_new(rdi = how many strings) -> rax = a vector of that many, all NULL
;; ============================================================================
DEF_FUNC_LOCAL xv_new
    push rbx
    push r12
    lea rbx, [rdi + 1]
    lea rdi, [rbx*8]
    call ap_malloc
    mov r12, rax
    mov rdi, rax
    mov rcx, rbx
    xor eax, eax
    rep stosq
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC xv_new

;; ============================================================================
;; xv_strdup(rdi = a C string) -> rax = a copy for ap_free
;; ============================================================================
XSD_LEN   equ 8
XSD_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL xv_strdup, XSD_FRAME
    push rbx
    mov rbx, rdi
    call ap_strlen
    inc rax
    mov [rbp - XSD_LEN], rax
    mov rdi, rax
    call ap_malloc
    mov rdi, rax
    mov rsi, rbx
    mov rdx, [rbp - XSD_LEN]
    mov rbx, rax
    call ap_memcpy
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC xv_strdup

;; ============================================================================
;; xv_from_list(rdi = a list nothing else holds, esi = 0 to convert each item
;;              as a path, 1 to take bytes alone) -> rax = the vector
;; Fails: 0
;; ============================================================================
XFL_VEC   equ 8
XFL_OWNED equ 16            ; what posix_path_arg asked us to release
XFL_KIND  equ 24
XFL_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL xv_from_list, XFL_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - XFL_KIND], rsi
    mov rdi, [rbx + PyListObject.ob_size]
    call xv_new
    mov [rbp - XFL_VEC], rax
    xor r12d, r12d
.each:
    cmp r12, [rbx + PyListObject.ob_size]
    jae .done
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r12*8]
    cmp qword [rbp - XFL_KIND], 0
    jne .bytes
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .fail
    mov [rbp - XFL_OWNED], rdx
    mov rdi, rax
    call xv_strdup
    mov rcx, [rbp - XFL_VEC]
    mov [rcx + r12*8], rax
    POSIX_PATH_DONE [rbp - XFL_OWNED]
    jmp .next
.bytes:
    V_TEST_PTR rdi, rax
    ja .not_bytes
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    je .is_bytes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jz .not_bytes
.is_bytes:
    mov rsi, [rdi + PyBytesObject.ob_size]
    add rdi, PyBytesObject.data
    call posix_embedded_nul
    test eax, eax
    jnz .nul
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r12*8]
    add rdi, PyBytesObject.data
    call xv_strdup
    mov rcx, [rbp - XFL_VEC]
    mov [rcx + r12*8], rax
.next:
    inc r12
    jmp .each
.done:
    mov rax, [rbp - XFL_VEC]
.out:
    pop r12
    pop rbx
    leave
    ret
.not_bytes:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "expected bytes, %T found"
    call exc_format
    jmp .fail
.nul:
    SET_EXC exc_ValueError_type, "embedded null byte"
.fail:
    mov rdi, [rbp - XFL_VEC]
    call xv_free
    xor eax, eax
    jmp .out
END_FUNC xv_from_list

;; ============================================================================
;; xv_args(rdi = an iterable of str, bytes and os.PathLike) -> rax = the vector
;; Fails: 0
;; ============================================================================
DEF_FUNC xv_args
    push rbx
    push r12
    call list_from_iterable
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    xor esi, esi
    call xv_from_list           ; err: its 0 is ours
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC xv_args

;; ============================================================================
;; xv_bytes(rdi = a sequence of bytes) -> rax = the vector
;; Fails: 0
;;
;; _PySequence_BytesToCharpArray: the sequence is asked for its length and for
;; each item by index.
;; ============================================================================
XVB_SEQ   equ 8
XVB_LIST  equ 16
XVB_N     equ 24
XVB_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC xv_bytes, XVB_FRAME
    push rbx
    push r12
    mov [rbp - XVB_SEQ], rdi
    mov qword [rbp - XVB_LIST], 0
    V_TEST_PTR rdi, rax
    ja .length
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jnz .dict
.length:
    lea rdi, [rbp - XVB_SEQ]
    mov esi, 1
    call builtin_len
    ERR_NULL .fail
    mov rdi, rax
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - XVB_N], rax
    xor edi, edi
    call list_new
    mov [rbp - XVB_LIST], rax
    xor ebx, ebx
.each:
    cmp rbx, [rbp - XVB_N]
    jge .have
    mov rdi, [rbp - XVB_SEQ]
    mov rsi, rbx
    add rsi, [rel v_int_bias]
    call obj_getitem
    ERR_NULL .fail
    mov r12, rax
    mov rdi, [rbp - XVB_LIST]
    mov rsi, rax
    call list_append            ; err: a list of our own
    DECREF_V r12, rcx
    inc rbx
    jmp .each
.have:
    mov rdi, [rbp - XVB_LIST]
    mov esi, 1
    call xv_from_list           ; err: its 0 is ours
    mov rbx, rax
    jmp .out
.dict:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%T is not a sequence"
    mov rdx, [rbp - XVB_SEQ]
    call exc_format
.fail:
    xor ebx, ebx
.out:
    mov rdi, [rbp - XVB_LIST]
    test rdi, rdi
    jz .no_list
    call obj_decref
.no_list:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC xv_bytes

;; ============================================================================
;; xv_method_list(rdi = an object, rsi = a method's name)
;;   -> rax = list(object.name())
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL xv_method_list
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_raw        ; err: tested next
    test rax, rax
    jnz .found
    mov rdi, rbx
    mov rsi, r12
    xor edx, edx
    call set_attribute_error
    xor eax, eax
.found:
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    test rbx, rbx
    jz .fail
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: tested once the method is released
    mov r12, rax
    DECREF_V rbx, rcx
    test r12, r12
    jz .fail
    mov rdi, r12
    call list_from_iterable     ; err: its 0 is ours
    mov rbx, rax
    DECREF_V r12, rcx
    mov rax, rbx
    jmp .out
.fail:
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC xv_method_list

;; ============================================================================
;; xv_env(rdi = a mapping) -> rax = the vector of its "KEY=value" strings
;; Fails: 0
;; ============================================================================
XVE_MAP   equ 8
XVE_KEYS  equ 16
XVE_VALS  equ 24
XVE_N     equ 32
XVE_VEC   equ 40
XVE_KEY   equ 48            ; the C strings, and what each asks us to release
XVE_KOWN  equ 56
XVE_VAL   equ 64
XVE_VOWN  equ 72
XVE_KLEN  equ 80
XVE_VLEN  equ 88
XVE_FRAME equ 96            ; + 2 pushes = 112, 16-aligned
DEF_FUNC_LOCAL xv_env, XVE_FRAME
    push rbx
    push r12
    mov [rbp - XVE_MAP], rdi
    xor eax, eax
    mov [rbp - XVE_KEYS], rax
    mov [rbp - XVE_VALS], rax
    mov [rbp - XVE_VEC], rax
    mov [rbp - XVE_KOWN], rax
    mov [rbp - XVE_VOWN], rax
    lea rdi, [rbp - XVE_MAP]
    mov esi, 1
    call builtin_len
    ERR_NULL .fail
    mov rdi, rax
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - XVE_N], rax
    mov rdi, [rbp - XVE_MAP]
    CSTRING rsi, "keys"
    call xv_method_list
    ERR_NULL .fail
    mov [rbp - XVE_KEYS], rax
    mov rdi, [rbp - XVE_MAP]
    CSTRING rsi, "values"
    call xv_method_list
    ERR_NULL .fail
    mov [rbp - XVE_VALS], rax
    mov rdi, [rbp - XVE_N]
    call xv_new
    mov [rbp - XVE_VEC], rax
    xor ebx, ebx
.each:
    cmp rbx, [rbp - XVE_N]
    jge .done
    ; The mapping may have changed since it was asked for its length.
    mov rax, [rbp - XVE_KEYS]
    cmp rbx, [rax + PyListObject.ob_size]
    jae .short
    mov rcx, [rbp - XVE_VALS]
    cmp rbx, [rcx + PyListObject.ob_size]
    jae .short
    mov rax, [rax + PyListObject.ob_item]
    mov rdi, [rax + rbx*8]
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .fail
    mov [rbp - XVE_KEY], rax
    mov [rbp - XVE_KOWN], rdx
    mov rax, [rbp - XVE_VALS]
    mov rax, [rax + PyListObject.ob_item]
    mov rdi, [rax + rbx*8]
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .fail
    mov [rbp - XVE_VAL], rax
    mov [rbp - XVE_VOWN], rdx
    ; A name may begin with '=', but not be empty or have one further on.
    mov rcx, [rbp - XVE_KEY]
    cmp byte [rcx], 0
    je .bad_name
.name:
    inc rcx
    mov al, [rcx]
    cmp al, '='
    je .bad_name
    test al, al
    jnz .name
    sub rcx, [rbp - XVE_KEY]
    mov [rbp - XVE_KLEN], rcx
    mov rdi, [rbp - XVE_VAL]
    call ap_strlen
    inc rax                     ; its NUL goes along
    mov [rbp - XVE_VLEN], rax
    mov rdi, [rbp - XVE_KLEN]
    lea rdi, [rdi + rax + 1]
    call ap_malloc
    mov r12, rax
    mov rcx, [rbp - XVE_VEC]
    mov [rcx + rbx*8], rax
    mov rdi, rax
    mov rsi, [rbp - XVE_KEY]
    mov rdx, [rbp - XVE_KLEN]
    call ap_memcpy
    add r12, [rbp - XVE_KLEN]
    mov byte [r12], '='
    lea rdi, [r12 + 1]
    mov rsi, [rbp - XVE_VAL]
    mov rdx, [rbp - XVE_VLEN]
    call ap_memcpy
    POSIX_PATH_DONE [rbp - XVE_KOWN]
    POSIX_PATH_DONE [rbp - XVE_VOWN]
    inc rbx
    jmp .each
.short:
    SET_EXC exc_IndexError_type, "list index out of range"
    jmp .fail
.bad_name:
    SET_EXC exc_ValueError_type, "illegal environment variable name"
.fail:
    POSIX_PATH_DONE [rbp - XVE_KOWN]
    POSIX_PATH_DONE [rbp - XVE_VOWN]
    mov rdi, [rbp - XVE_VEC]
    call xv_free
    mov qword [rbp - XVE_VEC], 0
.done:
    mov rdi, [rbp - XVE_KEYS]
    test rdi, rdi
    jz .no_keys
    call obj_decref
.no_keys:
    mov rdi, [rbp - XVE_VALS]
    test rdi, rdi
    jz .no_vals
    call obj_decref
.no_vals:
    mov rax, [rbp - XVE_VEC]
    pop r12
    pop rbx
    leave
    ret
END_FUNC xv_env

;; ============================================================================
;; xv_args_env(rdi = argv, rsi = env, or 0 for execv(), rdx = the function's
;;             name, rcx = where the environment's vector goes)
;;   -> rax = argv's vector
;; Fails: 0
;; ============================================================================
XAE_ENV   equ 8
XAE_NAME  equ 16
XAE_OUT   equ 24
XAE_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC xv_args_env, XAE_FRAME
    push rbx
    push r12
    mov rbx, rdi
    xor r12d, r12d
    mov [rbp - XAE_ENV], rsi
    mov [rbp - XAE_NAME], rdx
    mov [rbp - XAE_OUT], rcx
    V_TEST_PTR rbx, rax
    ja .not_list
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS | TYPE_FLAG_TUPLE_SUBCLASS
    jnz .is_list
    IS_TYPE rax, list_type
    je .is_list
    IS_TYPE rax, tuple_type
    jne .not_list
.is_list:
    cmp qword [rbx + PyListObject.ob_size], 0   ; where a tuple has it too
    je .empty
    mov rax, [rbp - XAE_ENV]
    test rax, rax
    jz .convert
    V_TEST_PTR rax, rcx
    ja .not_mapping
    mov rax, [rax + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .not_mapping
    cmp qword [rax + PyMappingMethods.mp_subscript], 0
    je .not_mapping
.convert:
    mov rdi, rbx
    call xv_args
    ERR_NULL .fail
    mov r12, rax
    mov rax, [rax]
    test rax, rax
    jz .empty
    cmp byte [rax], 0
    je .empty_first
    mov rdi, [rbp - XAE_ENV]
    test rdi, rdi
    jz .out
    call xv_env
    ERR_NULL .fail
    mov rcx, [rbp - XAE_OUT]
    mov [rcx], rax
.out:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.not_list:
    CSTRING rsi, "%s: argv must be a tuple or list"
    CSTRING rcx, "execv() arg 2 must be a tuple or list"
    lea rdi, [rel exc_TypeError_type]
    jmp .refuse
.empty:
    CSTRING rsi, "%s: argv must not be empty"
    CSTRING rcx, "execv() arg 2 must not be empty"
    lea rdi, [rel exc_ValueError_type]
    jmp .refuse
.empty_first:
    CSTRING rsi, "%s: argv first element cannot be empty"
    CSTRING rcx, "execv() arg 2 first element cannot be empty"
    lea rdi, [rel exc_ValueError_type]
    jmp .refuse
.not_mapping:
    CSTRING rsi, "%s: environment must be a mapping object"
    lea rdi, [rel exc_TypeError_type]
.refuse:
    cmp qword [rbp - XAE_ENV], 0
    cmove rsi, rcx
    mov rdx, [rbp - XAE_NAME]
    call exc_format
.fail:
    mov rdi, r12
    call xv_free
    xor r12d, r12d
    jmp .out
END_FUNC xv_args_env

;; ============================================================================
;; posix_execv(rdi = args, rsi = nargs) -> rax = 0; execv(path, argv, /)
;; Fails: 0
;;
;; Neither returns unless it fails.  execve() takes a descriptor for the path.
;; ============================================================================
PXV_SLOTS equ 24            ; path, argv, env
PXV_PTR   equ 32            ; the path, or a descriptor
PXV_ISFD  equ 40
PXV_OWNED equ 48            ; what posix_path_arg asked us to release
PXV_ENVP  equ 56
PXV_ARGV  equ 64
PXV_FRAME equ 72            ; + 1 push = 80, 16-aligned
DEF_FUNC posix_execv, PXV_FRAME
    push rbx
    lea rdx, [rel pxv_spec_execv]
    xor ebx, ebx
    jmp posix_execve.common
END_FUNC posix_execv

;; posix_execve(rdi = args, rsi = nargs) -> rax = 0; execve(path, argv, env)
;; Fails: 0
DEF_FUNC posix_execve, PXV_FRAME
    push rbx
    lea rdx, [rel pxv_spec_execve]
    mov ebx, 1
.common:                        ; rdx = the ClinicSpec, ebx = 1 for execve()
    xor eax, eax
    mov [rbp - PXV_SLOTS + 16], rax
    mov [rbp - PXV_ISFD], rax
    mov [rbp - PXV_OWNED], rax
    mov [rbp - PXV_ENVP], rax
    mov [rbp - PXV_ARGV], rax
    INTERP_GET rax, flags
    test rax, ISF_ISOLATED
    jnz .isolated
    lea rcx, [rbp - PXV_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - PXV_SLOTS]
    CSTRING rsi, "execv: path"
    xor edx, edx
    test ebx, ebx
    jz .path
    V_IS_INT rdi, rax
    jae .descriptor
    V_TEST_PTR rdi, rax
    ja .path_or_fd
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz .path_or_fd
.descriptor:
    call posix_path_fd_arg
    ERR_M1 .fail
    mov [rbp - PXV_PTR], rax
    mov qword [rbp - PXV_ISFD], 1
    jmp .vectors
.path_or_fd:
    CSTRING rsi, "execve: path"
    mov edx, POSIX_PATH_KIND_FD
.path:
    call posix_path_arg
    ERR_NULL .fail
    mov [rbp - PXV_PTR], rax
    mov [rbp - PXV_OWNED], rdx
.vectors:
    mov rdi, [rbp - PXV_SLOTS + 8]
    mov rsi, [rbp - PXV_SLOTS + 16]
    CSTRING rdx, "execve"
    lea rcx, [rbp - PXV_ENVP]
    call xv_args_env
    ERR_NULL .fail
    mov [rbp - PXV_ARGV], rax

    mov rdi, [rbp - PXV_SLOTS]
    mov rsi, [rbp - PXV_OWNED]
    call audit_posix_path_val
    mov rdx, rax
    CSTRING rdi, "os.exec"
    mov esi, AUDIT_D3(AUDIT_T_OBJ, AUDIT_T_OBJ, AUDIT_T_OBJ)
    mov rcx, [rbp - PXV_SLOTS + 8]
    LOAD_NONE r8
    test ebx, ebx
    cmovnz r8, [rbp - PXV_SLOTS + 16]
    call audit_emit_typed
    ERR_M1 .fail

    mov rdi, [rbp - PXV_PTR]
    mov rsi, [rbp - PXV_ARGV]
    mov rdx, [rel environ]
    test ebx, ebx
    cmovnz rdx, [rbp - PXV_ENVP]
    cmp qword [rbp - PXV_ISFD], 0
    jne .by_descriptor
    call sys_execve
    jmp .failed
.by_descriptor:
    mov r10, rdx
    mov rdx, rsi
    CSTRING rsi, ""
    mov r8d, 0x1000             ; AT_EMPTY_PATH
    mov eax, SYS_execveat
    syscall
.failed:
    neg rax
    mov rdi, rax
    xor esi, esi                ; execv() does not name the file
    test ebx, ebx
    cmovnz rsi, [rbp - PXV_SLOTS]
    call set_oserror
    jmp .fail
.isolated:
    SET_EXC exc_RuntimeError_type, "exec not supported for isolated subinterpreters"
.fail:
    POSIX_PATH_DONE [rbp - PXV_OWNED]
    mov rdi, [rbp - PXV_ARGV]
    call xv_free
    mov rdi, [rbp - PXV_ENVP]
    call xv_free
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC posix_execve

section .rodata
CLINIC_SPEC pxv_spec_execv, "execv", 2, 2, 2, 2
CLINIC_SPEC pxv_spec_execve, "execve", 0, 3, 3, 3, "path", "argv", "env"
