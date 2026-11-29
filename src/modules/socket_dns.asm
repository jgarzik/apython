; socket_dns.asm - DNS/resolver, inet_pton/ntop, interface, and Linux constant
;                  extensions for `_socketcore` (`src/modules/socket.asm`).
;
; All potentially blocking libc resolver calls release the GIL around the call
; via ALLOW_THREADS_BEGIN / ALLOW_THREADS_END and use reentrant `_r` variants
; where glibc provides them.

%include "macros.inc"
%include "object.inc"
%include "gil.inc"
%include "value.inc"

ASM_INIT

extern dict_set_str
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern bytes_type
extern bytes_from_data
extern bytes_like_ptr_len
extern builtin_func_new
extern obj_decref
extern int_from_i64
extern int_is_integer
extern int_fits_i64
extern obj_as_index
extern list_new
extern list_append
extern tuple_new
extern set_oserror
extern set_exception
extern exc_OSError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_OverflowError_type
extern ap_malloc
extern ap_free
extern ap_memset
extern ap_strlen
extern none_singleton

; --- libc resolver / network / interface functions ---
extern __errno_location
extern getaddrinfo
extern freeaddrinfo
extern gai_strerror
extern getnameinfo
extern gethostbyname_r
extern gethostbyaddr_r
extern hstrerror
extern getservbyname_r
extern getservbyport_r
extern getprotobyname_r
extern inet_pton
extern inet_ntop
extern if_nameindex
extern if_freenameindex
extern if_nametoindex
extern if_indextoname
extern sethostname

; --- Linux x86-64 glibc ABI constants ---
AF_INET_VAL      equ 2
AF_INET6_VAL     equ 10
EAI_SYSTEM_VAL   equ -11
ERANGE_VAL       equ 34
EAFNOSUPPORT_VAL equ 97
NI_MAXHOST_VAL   equ 1025
NI_MAXSERV_VAL   equ 32
INET6_ADDRSTRLEN equ 46

; struct addrinfo offsets (48 bytes)
AI_FLAGS     equ 0
AI_FAMILY    equ 4
AI_SOCKTYPE  equ 8
AI_PROTOCOL  equ 12
AI_ADDRLEN   equ 16
AI_ADDR      equ 24
AI_CANONNAME equ 32
AI_NEXT      equ 40
AI_SIZE      equ 48

; struct hostent offsets (32 bytes)
HE_NAME      equ 0
HE_ALIASES   equ 8
HE_ADDRTYPE  equ 16
HE_LENGTH    equ 20
HE_ADDR_LIST equ 24
HE_SIZE      equ 32

; struct servent offsets (32 bytes)
SE_NAME      equ 0
SE_ALIASES   equ 8
SE_PORT      equ 16
SE_PROTO     equ 24
SE_SIZE      equ 32

; struct protoent offsets (24 bytes)
PE_NAME      equ 0
PE_ALIASES   equ 8
PE_PROTO     equ 16
PE_SIZE      equ 24

; struct if_nameindex offsets (16 bytes)
IFN_INDEX    equ 0
IFN_NAME     equ 8
IFN_SIZE     equ 16

section .text

;; ============================================================================
;; sd_int_arg(rdi = Value) -> rax = i64 (Fails: -1)
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL sd_int_arg, 8
    push rbx
    mov rbx, rdi
    V_UNPACK rdi, rdx
    call int_is_integer
    test eax, eax
    jz .bad_type
    mov rdi, rbx
    V_UNPACK rdi, rdx
    call obj_as_index
    ERR_M1 .fail
    push rax
    sub rsp, 8
    mov rdi, rbx
    V_UNPACK rdi, rdx
    call int_fits_i64
    mov ecx, eax
    add rsp, 8
    pop rax
    test ecx, ecx
    jz .overflow
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "an integer is required", .fail
.overflow:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .fail
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC sd_int_arg

;; ============================================================================
;; sd_opt_cstr(rdi = Value) -> rax = const char* (or 0 for None), edx = 0 ok / 1 err
;; Accepts None, str, or bytes (rejects embedded NUL).
;; ============================================================================
DEF_FUNC_LOCAL sd_opt_cstr, 8
    push rbx
    mov rbx, rdi
    lea rax, [rel none_singleton]
    cmp rbx, rax
    je .is_none
    V_TEST_PTR rbx, rax
    ja .bad_type
    test rbx, rbx
    jz .bad_type
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .is_str
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .is_str
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .is_bytes
    jmp .bad_type
.is_none:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
.is_str:
    lea rdi, [rbx + PyStrObject.data]
    call ap_strlen
    cmp rax, [rbx + PyStrObject.ob_size]
    jne .bad_nul
    lea rax, [rbx + PyStrObject.data]
    xor edx, edx
    pop rbx
    leave
    ret
.is_bytes:
    lea rdi, [rbx + PyBytesObject.data]
    call ap_strlen
    cmp rax, [rbx + PyBytesObject.ob_size]
    jne .bad_nul
    lea rax, [rbx + PyBytesObject.data]
    xor edx, edx
    pop rbx
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "expecting str, bytes, or None", .fail
.bad_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.fail:
    xor eax, eax
    mov edx, 1
    pop rbx
    leave
    ret
END_FUNC sd_opt_cstr

;; ============================================================================
;; sd_req_cstr(rdi = Value) -> rax = const char* (Fails: 0)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL sd_req_cstr, 0
    lea rax, [rel none_singleton]
    cmp rdi, rax
    je .bad_type
    call sd_opt_cstr
    test edx, edx
    jnz .fail
    leave
    ret
.bad_type:
    FAIL exc_TypeError_type, "expecting str or bytes", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sd_req_cstr

;; ============================================================================
;; sd_make_pair(rdi = owned Val0, rsi = owned Val1) -> tuple Value or 0
;; Consumes references to rdi and rsi (decrefs on error).
;; Fails: 0
;; ============================================================================
SMP_V0    equ 8
SMP_V1    equ 16
SMP_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sd_make_pair, SMP_FRAME
    push rbx
    mov [rbp - SMP_V0], rdi
    mov [rbp - SMP_V1], rsi
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .fail
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - SMP_V0]
    mov [rbx], rcx
    mov rcx, [rbp - SMP_V1]
    mov [rbx + 8], rcx
    pop rbx
    leave
    ret
.fail:
    mov rax, [rbp - SMP_V0]
    DECREF_V rax, rcx
    mov rax, [rbp - SMP_V1]
    DECREF_V rax, rcx
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sd_make_pair

;; ============================================================================
;; sd_gai_err_pair(edi = rc, esi = saved_errno) -> (rc, msg) tuple or 0
;; Raises OSError directly when rc == EAI_SYSTEM.
;; Fails: 0
;; ============================================================================
SGE_RC    equ 8
SGE_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL sd_gai_err_pair, SGE_FRAME
    cmp edi, EAI_SYSTEM_VAL
    jne .non_sys
    mov edi, esi
    xor esi, esi
    call set_oserror
    xor eax, eax
    leave
    ret
.non_sys:
    movsxd rdi, edi
    mov [rbp - SGE_RC], rdi
    call gai_strerror wrt ..plt
    test rax, rax
    jnz .have_msg
    CSTRING rax, "unknown getaddrinfo error"
.have_msg:
    mov rdi, rax
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    push rax
    sub rsp, 8
    mov rdi, [rbp - SGE_RC]
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rax
    add rsp, 8
    pop rsi
    call sd_make_pair                   ; err: returned directly
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sd_gai_err_pair

;; ============================================================================
;; sd_hostent_to_tuple(rdi = struct hostent*) -> (name, [aliases], [raw_addrs])
;; Fails: 0
;; ============================================================================
SHT_HE    equ 8
SHT_NAME  equ 16
SHT_ALIAS equ 24
SHT_ADDRS equ 32
SHT_TUP   equ 40
SHT_FRAME equ 48                        ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL sd_hostent_to_tuple, SHT_FRAME
    push rbx
    push r12
    mov [rbp - SHT_HE], rdi
    mov qword [rbp - SHT_NAME], 0
    mov qword [rbp - SHT_ALIAS], 0
    mov qword [rbp - SHT_ADDRS], 0

    mov rdi, [rdi + HE_NAME]
    test rdi, rdi
    jnz .mk_name
    CSTRING rdi, ""
.mk_name:
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    mov [rbp - SHT_NAME], rax

    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - SHT_ALIAS], rax

    mov rax, [rbp - SHT_HE]
    mov rbx, [rax + HE_ALIASES]
    test rbx, rbx
    jz .done_aliases
.alias_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .done_aliases
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    mov r12, rax
    mov rdi, [rbp - SHT_ALIAS]
    mov rsi, r12
    call list_append                    ; err: ap_malloc is fatal; list_append never fails on fresh list
    mov rdi, r12
    call obj_decref
    add rbx, 8
    jmp .alias_loop

.done_aliases:
    xor edi, edi
    call list_new
    test rax, rax
    jz .fail
    mov [rbp - SHT_ADDRS], rax

    mov rax, [rbp - SHT_HE]
    mov rbx, [rax + HE_ADDR_LIST]
    test rbx, rbx
    jz .done_addrs
    movsxd r12, dword [rax + HE_LENGTH]
.addr_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .done_addrs
    mov rsi, r12
    call bytes_from_data
    test rax, rax
    jz .fail
    push rax
    sub rsp, 8
    mov rdi, [rbp - SHT_ADDRS]
    mov rsi, rax
    call list_append                    ; err: ap_malloc is fatal; list_append never fails on fresh list
    add rsp, 8
    pop rdi
    call obj_decref
    add rbx, 8
    jmp .addr_loop

.done_addrs:
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .fail
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - SHT_NAME]
    mov [rbx], rcx
    mov rcx, [rbp - SHT_ALIAS]
    mov [rbx + 8], rcx
    mov rcx, [rbp - SHT_ADDRS]
    mov [rbx + 16], rcx
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rdi, [rbp - SHT_NAME]
    test rdi, rdi
    jz .f1
    call obj_decref
.f1:
    mov rdi, [rbp - SHT_ALIAS]
    test rdi, rdi
    jz .f2
    call obj_decref
.f2:
    mov rdi, [rbp - SHT_ADDRS]
    test rdi, rdi
    jz .f3
    call obj_decref
.f3:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sd_hostent_to_tuple

;; ============================================================================
;; _socketcore.getaddrinfo(host, service, family, socktype, proto, flags)
;; -> (0, [(family, socktype, proto, canonname, raw_sockaddr), ...])
;;    or (rc, msg) on gai error, or raises OSError on EAI_SYSTEM.
;; ============================================================================
GAI_HOST   equ 8
GAI_SERV   equ 16
GAI_RES    equ 24
GAI_LIST   equ 32
GAI_RC     equ 40
GAI_ERRNO  equ 48
GAI_TUP    equ 56
GAI_HINTS  equ 112                      ; 48 bytes at [rbp-112 .. rbp-65]
GAI_FRAME  equ 112                      ; + 2 pushes = 128, 16-aligned
DEF_FUNC_LOCAL sock_getaddrinfo_fn, GAI_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "getaddrinfo() takes no keyword arguments", .fail
    cmp rsi, 6
    jne .bad_arity
    mov rbx, rdi

    mov qword [rbp - GAI_RES], 0
    mov qword [rbp - GAI_LIST], 0

    ; Zero hints struct (48 bytes)
    lea rdi, [rbp - GAI_HINTS]
    xor esi, esi
    mov edx, AI_SIZE
    call ap_memset

    mov rdi, [rbx]
    call sd_opt_cstr
    test edx, edx
    jnz .fail
    mov [rbp - GAI_HOST], rax

    mov rdi, [rbx + 8]
    call sd_opt_cstr
    test edx, edx
    jnz .fail
    mov [rbp - GAI_SERV], rax

    mov rdi, [rbx + 16]
    call sd_int_arg
    ERR_M1 .fail
    mov dword [rbp - GAI_HINTS + AI_FAMILY], eax

    mov rdi, [rbx + 24]
    call sd_int_arg
    ERR_M1 .fail
    mov dword [rbp - GAI_HINTS + AI_SOCKTYPE], eax

    mov rdi, [rbx + 32]
    call sd_int_arg
    ERR_M1 .fail
    mov dword [rbp - GAI_HINTS + AI_PROTOCOL], eax

    mov rdi, [rbx + 40]
    call sd_int_arg
    ERR_M1 .fail
    mov dword [rbp - GAI_HINTS + AI_FLAGS], eax

    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - GAI_HOST]
    mov rsi, [rbp - GAI_SERV]
    lea rdx, [rbp - GAI_HINTS]
    lea rcx, [rbp - GAI_RES]
    call getaddrinfo wrt ..plt
    mov [rbp - GAI_RC], rax
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov [rbp - GAI_ERRNO], rax
    ALLOW_THREADS_END

    mov edi, dword [rbp - GAI_RC]
    test edi, edi
    jz .gai_ok
    mov esi, dword [rbp - GAI_ERRNO]
    call sd_gai_err_pair                ; err: returned directly
    pop r12
    pop rbx
    leave
    ret

.gai_ok:
    xor edi, edi
    call list_new
    test rax, rax
    jz .free_fail
    mov [rbp - GAI_LIST], rax

    mov r12, [rbp - GAI_RES]
.res_loop:
    test r12, r12
    jz .res_done
    mov edi, 5
    call tuple_new
    test rax, rax
    jz .free_fail
    mov [rbp - GAI_TUP], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    ; Zero tuple slots so decref on partial failure is safe
    mov qword [rbx], 0
    mov qword [rbx + 8], 0
    mov qword [rbx + 16], 0
    mov qword [rbx + 24], 0
    mov qword [rbx + 32], 0

    movsxd rdi, dword [r12 + AI_FAMILY]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbx], rax

    movsxd rdi, dword [r12 + AI_SOCKTYPE]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbx + 8], rax

    movsxd rdi, dword [r12 + AI_PROTOCOL]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbx + 16], rax

    mov rdi, [r12 + AI_CANONNAME]
    test rdi, rdi
    jnz .mk_canon
    CSTRING rdi, ""
.mk_canon:
    call str_from_cstr_heap
    test rax, rax
    jz .drop_tup
    mov [rbx + 24], rax

    mov rdi, [r12 + AI_ADDR]
    mov esi, dword [r12 + AI_ADDRLEN]
    test rdi, rdi
    jnz .mk_sa
    CSTRING rdi, ""
    xor esi, esi
.mk_sa:
    call bytes_from_data
    test rax, rax
    jz .drop_tup
    mov [rbx + 32], rax

    mov rdi, [rbp - GAI_LIST]
    mov rsi, [rbp - GAI_TUP]
    call list_append                    ; err: ap_malloc is fatal; list_append never fails on fresh list
    mov rdi, [rbp - GAI_TUP]
    call obj_decref

    mov r12, [r12 + AI_NEXT]
    jmp .res_loop

.res_done:
    mov rdi, [rbp - GAI_RES]
    test rdi, rdi
    jz .pack_ok
    call freeaddrinfo wrt ..plt
    mov qword [rbp - GAI_RES], 0
.pack_ok:
    xor edi, edi
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rax
    mov rsi, [rbp - GAI_LIST]
    call sd_make_pair                   ; err: returned directly
    pop r12
    pop rbx
    leave
    ret

.drop_tup:
    mov rdi, [rbp - GAI_TUP]
    call obj_decref
.free_fail:
    mov rdi, [rbp - GAI_RES]
    test rdi, rdi
    jz .f_list
    call freeaddrinfo wrt ..plt
.f_list:
    mov rdi, [rbp - GAI_LIST]
    test rdi, rdi
    jz .fail
    call obj_decref
    jmp .fail
.bad_arity:
    FAIL exc_TypeError_type, "getaddrinfo() requires 6 arguments", .fail
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sock_getaddrinfo_fn

;; ============================================================================
;; _socketcore.getnameinfo(raw_sockaddr, flags)
;; -> (0, (host_str, serv_str)) or (rc, msg)
;; ============================================================================
GNI_SA    equ 8
GNI_SALEN equ 16
GNI_FLAGS equ 24
GNI_RC    equ 32
GNI_ERRNO equ 40
GNI_HOST  equ 1088                      ; 1040 bytes at [rbp-1088 .. rbp-49]
GNI_SERV  equ 1136                      ; 48 bytes at [rbp-1136 .. rbp-1089]
GNI_FRAME equ 1136                      ; + 2 pushes = 1152, 16-aligned
DEF_FUNC_LOCAL sock_getnameinfo_fn, GNI_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "getnameinfo() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad_arity
    mov rbx, rdi

    mov rdi, [rbx]
    call bytes_like_ptr_len
    test ecx, ecx
    jz .bad_bytes
    mov [rbp - GNI_SA], rax
    mov [rbp - GNI_SALEN], r10

    mov rdi, [rbx + 8]
    call sd_int_arg
    ERR_M1 .fail
    mov [rbp - GNI_FLAGS], rax

    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - GNI_SA]
    mov esi, dword [rbp - GNI_SALEN]
    lea rdx, [rbp - GNI_HOST]
    mov ecx, NI_MAXHOST_VAL
    lea r8, [rbp - GNI_SERV]
    mov r9d, NI_MAXSERV_VAL
    sub rsp, 16
    mov eax, dword [rbp - GNI_FLAGS]
    mov [rsp], eax
    call getnameinfo wrt ..plt
    add rsp, 16
    mov [rbp - GNI_RC], rax
    call __errno_location wrt ..plt
    mov eax, [rax]
    mov [rbp - GNI_ERRNO], rax
    ALLOW_THREADS_END

    mov edi, dword [rbp - GNI_RC]
    test edi, edi
    jz .ok
    mov esi, dword [rbp - GNI_ERRNO]
    call sd_gai_err_pair                ; err: returned directly
    pop r12
    pop rbx
    leave
    ret
.ok:
    lea rdi, [rbp - GNI_HOST]
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    mov r12, rax
    lea rdi, [rbp - GNI_SERV]
    call str_from_cstr_heap
    test rax, rax
    jz .drop_h
    mov rdi, r12
    mov rsi, rax
    call sd_make_pair                   ; err: checked via test rax, rax below
    test rax, rax
    jz .fail
    mov r12, rax
    xor edi, edi
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rax
    mov rsi, r12
    call sd_make_pair                   ; err: returned directly
    pop r12
    pop rbx
    leave
    ret
.drop_h:
    mov rdi, r12
    call obj_decref
    jmp .fail
.bad_bytes:
    FAIL exc_TypeError_type, "a bytes-like object is required", .fail
.bad_arity:
    FAIL exc_TypeError_type, "getnameinfo() requires 2 arguments", .fail
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sock_getnameinfo_fn

;; ============================================================================
;; _socketcore.gethostbyname_ex(name) -> (0, (name, aliases, raw_addrs)) or (herr, msg)
;; Uses gethostbyname_r with dynamically growing buffer on ERANGE.
;; ============================================================================
GHN_NAME  equ 8
GHN_BUF   equ 16
GHN_BLEN  equ 24
GHN_RES   equ 32
GHN_HERR  equ 40
GHN_RC    equ 48
GHN_HE    equ 80                        ; 32 bytes struct hostent
GHN_FRAME equ 80                        ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL sock_gethostbyname_ex_fn, GHN_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "gethostbyname_ex() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi]
    call sd_req_cstr
    ERR_NULL .fail
    mov [rbp - GHN_NAME], rax

    mov qword [rbp - GHN_BLEN], 4096
.retry:
    mov rdi, [rbp - GHN_BLEN]
    call ap_malloc
    test rax, rax
    jz .fail
    mov [rbp - GHN_BUF], rax
    mov qword [rbp - GHN_RES], 0
    mov dword [rbp - GHN_HERR], 0

    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - GHN_NAME]
    lea rsi, [rbp - GHN_HE]
    mov rdx, [rbp - GHN_BUF]
    mov rcx, [rbp - GHN_BLEN]
    lea r8, [rbp - GHN_RES]
    lea r9, [rbp - GHN_HERR]
    call gethostbyname_r wrt ..plt
    mov [rbp - GHN_RC], rax
    ALLOW_THREADS_END

    cmp dword [rbp - GHN_RC], ERANGE_VAL
    jne .done_call
    mov rdi, [rbp - GHN_BUF]
    call ap_free
    mov rax, [rbp - GHN_BLEN]
    shl rax, 1
    cmp rax, 131072
    ja .err_out
    mov [rbp - GHN_BLEN], rax
    jmp .retry

.done_call:
    cmp dword [rbp - GHN_RC], 0
    jne .err_free
    cmp qword [rbp - GHN_RES], 0
    je .err_free
    mov rdi, [rbp - GHN_RES]
    call sd_hostent_to_tuple            ; err: checked via test r12, r12 after freeing buffer
    mov r12, rax
    mov rdi, [rbp - GHN_BUF]
    call ap_free
    test r12, r12
    jz .fail
    xor edi, edi
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rax
    mov rsi, r12
    call sd_make_pair                   ; err: returned directly
    pop r12
    pop rbx
    leave
    ret
.err_free:
    mov rdi, [rbp - GHN_BUF]
    call ap_free
.err_out:
    movsxd rbx, dword [rbp - GHN_HERR]
    test rbx, rbx
    jnz .have_herr
    mov ebx, 1                          ; HOST_NOT_FOUND
.have_herr:
    mov edi, ebx
    call hstrerror wrt ..plt
    test rax, rax
    jnz .have_hmsg
    CSTRING rax, "Unknown host"
.have_hmsg:
    mov rdi, rax
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    mov r12, rax
    mov rdi, rbx
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rax
    mov rsi, r12
    call sd_make_pair                   ; err: returned directly
    pop r12
    pop rbx
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "gethostbyname_ex() requires 1 argument", .fail
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sock_gethostbyname_ex_fn

;; ============================================================================
;; _socketcore.gethostbyaddr(raw_addr_bytes, family)
;; -> (0, (name, aliases, raw_addrs)) or (herr, msg)
;; ============================================================================
GHA_ADDR  equ 8
GHA_ALEN  equ 16
GHA_FAM   equ 24
GHA_BUF   equ 32
GHA_BLEN  equ 40
GHA_RES   equ 48
GHA_HERR  equ 56
GHA_RC    equ 64
GHA_HE    equ 96                        ; 32 bytes struct hostent
GHA_FRAME equ 96                        ; + 2 pushes = 112, 16-aligned
DEF_FUNC_LOCAL sock_gethostbyaddr_fn, GHA_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "gethostbyaddr() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad_arity
    mov rbx, rdi

    mov rdi, [rbx]
    call bytes_like_ptr_len
    test ecx, ecx
    jz .bad_bytes
    mov [rbp - GHA_ADDR], rax
    mov [rbp - GHA_ALEN], r10

    mov rdi, [rbx + 8]
    call sd_int_arg
    ERR_M1 .fail
    mov [rbp - GHA_FAM], rax

    mov qword [rbp - GHA_BLEN], 4096
.retry:
    mov rdi, [rbp - GHA_BLEN]
    call ap_malloc
    test rax, rax
    jz .fail
    mov [rbp - GHA_BUF], rax
    mov qword [rbp - GHA_RES], 0
    mov dword [rbp - GHA_HERR], 0

    ALLOW_THREADS_BEGIN
    ; gethostbyaddr_r(addr, len, type, &ret, buf, buflen, &result, &h_errnop)
    ; 6 register args + 2 stack args
    sub rsp, 16
    lea rax, [rbp - GHA_RES]
    mov [rsp], rax
    lea rax, [rbp - GHA_HERR]
    mov [rsp + 8], rax
    mov rdi, [rbp - GHA_ADDR]
    mov esi, dword [rbp - GHA_ALEN]
    mov edx, dword [rbp - GHA_FAM]
    lea rcx, [rbp - GHA_HE]
    mov r8, [rbp - GHA_BUF]
    mov r9, [rbp - GHA_BLEN]
    call gethostbyaddr_r wrt ..plt
    add rsp, 16
    mov [rbp - GHA_RC], rax
    ALLOW_THREADS_END

    cmp dword [rbp - GHA_RC], ERANGE_VAL
    jne .done_call
    mov rdi, [rbp - GHA_BUF]
    call ap_free
    mov rax, [rbp - GHA_BLEN]
    shl rax, 1
    cmp rax, 131072
    ja .err_out
    mov [rbp - GHA_BLEN], rax
    jmp .retry

.done_call:
    cmp dword [rbp - GHA_RC], 0
    jne .err_free
    cmp qword [rbp - GHA_RES], 0
    je .err_free
    mov rdi, [rbp - GHA_RES]
    call sd_hostent_to_tuple            ; err: checked via test r12, r12 after freeing buffer
    mov r12, rax
    mov rdi, [rbp - GHA_BUF]
    call ap_free
    test r12, r12
    jz .fail
    xor edi, edi
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rax
    mov rsi, r12
    call sd_make_pair                   ; err: returned directly
    pop r12
    pop rbx
    leave
    ret
.err_free:
    mov rdi, [rbp - GHA_BUF]
    call ap_free
.err_out:
    movsxd rbx, dword [rbp - GHA_HERR]
    test rbx, rbx
    jnz .have_herr
    mov ebx, 1                          ; HOST_NOT_FOUND
.have_herr:
    mov edi, ebx
    call hstrerror wrt ..plt
    test rax, rax
    jnz .have_hmsg
    CSTRING rax, "Unknown host"
.have_hmsg:
    mov rdi, rax
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    mov r12, rax
    mov rdi, rbx
    call int_from_i64
    V_PACK rax, rdx
    mov rdi, rax
    mov rsi, r12
    call sd_make_pair                   ; err: returned directly
    pop r12
    pop rbx
    leave
    ret
.bad_bytes:
    FAIL exc_TypeError_type, "a bytes-like object is required", .fail
.bad_arity:
    FAIL exc_TypeError_type, "gethostbyaddr() requires 2 arguments", .fail
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sock_gethostbyaddr_fn

;; ============================================================================
;; _socketcore.getservbyname(name, proto_or_none) -> int port or None
;; ============================================================================
GSN_NAME  equ 8
GSN_PROTO equ 16
GSN_RES   equ 24
GSN_SE    equ 56                        ; 32 bytes struct servent
GSN_BUF   equ 1080                      ; 1024 bytes scratch buffer
GSN_FRAME equ 1080                      ; + 1 push = 1088, 16-aligned
DEF_FUNC_LOCAL sock_getservbyname_fn, GSN_FRAME
    push rbx
    NO_KEYWORDS_RET "getservbyname() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad_arity
    mov rbx, rdi

    mov rdi, [rbx]
    call sd_req_cstr
    ERR_NULL .fail
    mov [rbp - GSN_NAME], rax

    mov rdi, [rbx + 8]
    call sd_opt_cstr
    test edx, edx
    jnz .fail
    mov [rbp - GSN_PROTO], rax

    mov qword [rbp - GSN_RES], 0
    mov rdi, [rbp - GSN_NAME]
    mov rsi, [rbp - GSN_PROTO]
    lea rdx, [rbp - GSN_SE]
    lea rcx, [rbp - GSN_BUF]
    mov r8d, 1024
    lea r9, [rbp - GSN_RES]
    call getservbyname_r wrt ..plt
    test eax, eax
    jnz .not_found
    mov rax, [rbp - GSN_RES]
    test rax, rax
    jz .not_found
    mov eax, dword [rax + SE_PORT]
    xchg al, ah                         ; ntohs(s_port)
    movzx edi, ax
    call int_from_i64
    V_PACK rax, rdx
    pop rbx
    leave
    ret
.not_found:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "getservbyname() requires 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sock_getservbyname_fn

;; ============================================================================
;; _socketcore.getservbyport(port, proto_or_none) -> str or None
;; ============================================================================
GSP_PORT  equ 8
GSP_PROTO equ 16
GSP_RES   equ 24
GSP_SE    equ 56
GSP_BUF   equ 1080
GSP_FRAME equ 1080                      ; + 1 push = 1088, 16-aligned
DEF_FUNC_LOCAL sock_getservbyport_fn, GSP_FRAME
    push rbx
    NO_KEYWORDS_RET "getservbyport() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad_arity
    mov rbx, rdi

    mov rdi, [rbx]
    call sd_int_arg
    ERR_M1 .fail
    test rax, rax
    js .bad_port
    cmp rax, 65535
    jg .bad_port
    xchg al, ah                         ; htons(port)
    movzx eax, ax
    mov [rbp - GSP_PORT], rax

    mov rdi, [rbx + 8]
    call sd_opt_cstr
    test edx, edx
    jnz .fail
    mov [rbp - GSP_PROTO], rax

    mov qword [rbp - GSP_RES], 0
    mov edi, dword [rbp - GSP_PORT]
    mov rsi, [rbp - GSP_PROTO]
    lea rdx, [rbp - GSP_SE]
    lea rcx, [rbp - GSP_BUF]
    mov r8d, 1024
    lea r9, [rbp - GSP_RES]
    call getservbyport_r wrt ..plt
    test eax, eax
    jnz .not_found
    mov rax, [rbp - GSP_RES]
    test rax, rax
    jz .not_found
    mov rdi, [rax + SE_NAME]
    test rdi, rdi
    jz .not_found
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.not_found:
    lea rax, [rel none_singleton]
    INCREF rax
    pop rbx
    leave
    ret
.bad_port:
    FAIL exc_OverflowError_type, "getservbyport: port must be 0-65535.", .fail
.bad_arity:
    FAIL exc_TypeError_type, "getservbyport() requires 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sock_getservbyport_fn

;; ============================================================================
;; _socketcore.getprotobyname(name) -> int or None
;; ============================================================================
GPB_RES   equ 8
GPB_PE    equ 32                        ; 24 bytes struct protoent
GPB_BUF   equ 1056                      ; 1024 bytes scratch buffer
GPB_FRAME equ 1056                      ; + 0 pushes = 1056, 16-aligned
DEF_FUNC_LOCAL sock_getprotobyname_fn, GPB_FRAME
    NO_KEYWORDS_RET "getprotobyname() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi]
    call sd_req_cstr
    ERR_NULL .fail

    mov qword [rbp - GPB_RES], 0
    mov rdi, rax
    lea rsi, [rbp - GPB_PE]
    lea rdx, [rbp - GPB_BUF]
    mov ecx, 1024
    lea r8, [rbp - GPB_RES]
    call getprotobyname_r wrt ..plt
    test eax, eax
    jnz .not_found
    mov rax, [rbp - GPB_RES]
    test rax, rax
    jz .not_found
    movsxd rdi, dword [rax + PE_PROTO]
    call int_from_i64
    V_PACK rax, rdx
    leave
    ret
.not_found:
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.bad_arity:
    FAIL exc_TypeError_type, "getprotobyname() requires 1 argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sock_getprotobyname_fn

;; ============================================================================
;; _socketcore.inet_pton(family, ip_str) -> bytes (4 or 16 bytes)
;; ============================================================================
IPT_FAM   equ 8
IPT_DST   equ 24                        ; 16 bytes for IPv4 or IPv6
IPT_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sock_inet_pton_fn, IPT_FRAME
    push rbx
    NO_KEYWORDS_RET "inet_pton() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad_arity
    mov rbx, rdi

    mov rdi, [rbx]
    call sd_int_arg
    ERR_M1 .fail
    mov [rbp - IPT_FAM], rax

    mov rdi, [rbx + 8]
    call sd_req_cstr
    ERR_NULL .fail

    mov edi, dword [rbp - IPT_FAM]
    mov rsi, rax
    lea rdx, [rbp - IPT_DST]
    call inet_pton wrt ..plt
    cmp eax, 1
    je .ok
    test eax, eax
    jz .illegal
    ; eax < 0 -> errno (EAFNOSUPPORT)
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail
.ok:
    lea rdi, [rbp - IPT_DST]
    mov esi, 4
    cmp dword [rbp - IPT_FAM], AF_INET_VAL
    je .mk_bytes
    mov esi, 16
.mk_bytes:
    call bytes_from_data
    pop rbx
    leave
    ret
.illegal:
    FAIL exc_OSError_type, "illegal IP address string passed to inet_pton", .fail
.bad_arity:
    FAIL exc_TypeError_type, "inet_pton() requires 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sock_inet_pton_fn

;; ============================================================================
;; _socketcore.inet_ntop(family, packed_bytes) -> str
;; ============================================================================
INT_FAM   equ 8
INT_DST   equ 72                        ; 64 bytes (>= INET6_ADDRSTRLEN=46)
INT_FRAME equ 72                        ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL sock_inet_ntop_fn, INT_FRAME
    push rbx
    NO_KEYWORDS_RET "inet_ntop() takes no keyword arguments", .fail
    cmp rsi, 2
    jne .bad_arity
    mov rbx, rdi

    mov rdi, [rbx]
    call sd_int_arg
    ERR_M1 .fail
    mov [rbp - INT_FAM], rax

    mov rdi, [rbx + 8]
    call bytes_like_ptr_len
    test ecx, ecx
    jz .bad_bytes

    mov rcx, [rbp - INT_FAM]
    cmp rcx, AF_INET_VAL
    je .chk_v4
    cmp rcx, AF_INET6_VAL
    je .chk_v6
    FAIL exc_ValueError_type, "unknown address family", .fail
.chk_v4:
    cmp r10, 4
    jne .bad_len
    jmp .do_ntop
.chk_v6:
    cmp r10, 16
    jne .bad_len
.do_ntop:
    mov edi, dword [rbp - INT_FAM]
    mov rsi, rax
    lea rdx, [rbp - INT_DST]
    mov ecx, 64
    call inet_ntop wrt ..plt
    test rax, rax
    jz .os_err
    mov rdi, rax
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.os_err:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail
.bad_len:
    FAIL exc_ValueError_type, "invalid length of packed IP address string", .fail
.bad_bytes:
    FAIL exc_TypeError_type, "a bytes-like object is required", .fail
.bad_arity:
    FAIL exc_TypeError_type, "inet_ntop() requires 2 arguments", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sock_inet_ntop_fn

;; ============================================================================
;; _socketcore.if_nameindex() -> [(index, name), ...]
;; ============================================================================
IFNI_ARR   equ 8
IFNI_LIST  equ 16
IFNI_FRAME equ 16                       ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sock_if_nameindex_fn, IFNI_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "if_nameindex() takes no keyword arguments", .fail
    test rsi, rsi
    jnz .bad_arity

    call if_nameindex wrt ..plt
    test rax, rax
    jz .os_err
    mov [rbp - IFNI_ARR], rax

    xor edi, edi
    call list_new
    test rax, rax
    jz .free_fail
    mov [rbp - IFNI_LIST], rax

    mov rbx, [rbp - IFNI_ARR]
.loop:
    mov eax, dword [rbx + IFN_INDEX]
    test eax, eax
    jnz .add
    cmp qword [rbx + IFN_NAME], 0
    je .done
.add:
    mov edi, dword [rbx + IFN_INDEX]    ; unsigned 32-bit -> zero-extended to rdi
    call int_from_i64
    V_PACK rax, rdx
    mov r12, rax
    mov rdi, [rbx + IFN_NAME]
    test rdi, rdi
    jnz .mk_str
    CSTRING rdi, ""
.mk_str:
    call str_from_cstr_heap
    test rax, rax
    jz .drop_idx
    mov rdi, r12
    mov rsi, rax
    call sd_make_pair                   ; err: checked via test rax, rax below
    test rax, rax
    jz .free_fail
    mov r12, rax
    mov rdi, [rbp - IFNI_LIST]
    mov rsi, r12
    call list_append                    ; err: ap_malloc is fatal; list_append never fails on fresh list
    mov rdi, r12
    call obj_decref
    add rbx, IFN_SIZE
    jmp .loop

.done:
    mov rdi, [rbp - IFNI_ARR]
    call if_freenameindex wrt ..plt
    mov rax, [rbp - IFNI_LIST]
    pop r12
    pop rbx
    leave
    ret
.drop_idx:
    DECREF_V r12, rcx
.free_fail:
    mov rdi, [rbp - IFNI_ARR]
    call if_freenameindex wrt ..plt
    mov rdi, [rbp - IFNI_LIST]
    test rdi, rdi
    jz .fail
    call obj_decref
    jmp .fail
.os_err:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail
.bad_arity:
    FAIL exc_TypeError_type, "if_nameindex() takes no arguments", .fail
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC sock_if_nameindex_fn

;; ============================================================================
;; _socketcore.if_nametoindex(name) -> int
;; ============================================================================
DEF_FUNC_LOCAL sock_if_nametoindex_fn, 0
    NO_KEYWORDS_RET "if_nametoindex() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi]
    call sd_req_cstr
    ERR_NULL .fail
    mov rdi, rax
    call if_nametoindex wrt ..plt
    test eax, eax
    jz .not_found
    mov edi, eax                        ; unsigned 32-bit zero-extended
    call int_from_i64
    V_PACK rax, rdx
    leave
    ret
.not_found:
    FAIL exc_OSError_type, "no interface with this name", .fail
.bad_arity:
    FAIL exc_TypeError_type, "if_nametoindex() requires 1 argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sock_if_nametoindex_fn

;; ============================================================================
;; _socketcore.if_indextoname(index) -> str
;; ============================================================================
IFITN_BUF   equ 24                      ; 24 bytes (>= IF_NAMESIZE=16)
IFITN_FRAME equ 24                      ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL sock_if_indextoname_fn, IFITN_FRAME
    push rbx
    NO_KEYWORDS_RET "if_indextoname() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi]
    call sd_int_arg
    ERR_M1 .fail
    test rax, rax
    js .bad_range
    mov rcx, 0xFFFFFFFF
    cmp rax, rcx
    ja .bad_range
    mov edi, eax
    lea rsi, [rbp - IFITN_BUF]
    call if_indextoname wrt ..plt
    test rax, rax
    jz .os_err
    mov rdi, rax
    call str_from_cstr_heap
    pop rbx
    leave
    ret
.os_err:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail
.bad_range:
    FAIL exc_OverflowError_type, "if_indextoname() index out of range", .fail
.bad_arity:
    FAIL exc_TypeError_type, "if_indextoname() requires 1 argument", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC sock_if_indextoname_fn

;; ============================================================================
;; _socketcore.sethostname(name_bytes) -> None
;; ============================================================================
DEF_FUNC_LOCAL sock_sethostname_fn, 0
    NO_KEYWORDS_RET "sethostname() takes no keyword arguments", .fail
    cmp rsi, 1
    jne .bad_arity
    mov rdi, [rdi]
    call bytes_like_ptr_len
    test ecx, ecx
    jz .bad_bytes
    mov rdi, rax
    mov rsi, r10
    call sethostname wrt ..plt
    test eax, eax
    jnz .os_err
    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret
.os_err:
    call __errno_location wrt ..plt
    mov edi, [rax]
    xor esi, esi
    call set_oserror
    jmp .fail
.bad_bytes:
    FAIL exc_TypeError_type, "a bytes-like object is required", .fail
.bad_arity:
    FAIL exc_TypeError_type, "sethostname() requires 1 argument", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC sock_sethostname_fn

;; ============================================================================
;; socket_dns_register(rdi = _socketcore.__dict__) -> eax = 1 ok, 0 fail
;; Registers DNS/inet/interface functions and extended Linux socket constants.
;; ============================================================================
SDR_DICT  equ 8
SDR_NAME  equ 16
SDR_ENT   equ 24
SDR_FRAME equ 32                        ; + 2 pushes = 48, 16-aligned
global socket_dns_register
DEF_FUNC socket_dns_register, SDR_FRAME
    push rbx
    push r12
    mov [rbp - SDR_DICT], rdi
    mov r12, rdi                        ; MODULE_ADD_FUNC writes through r12

    MODULE_ADD_FUNC sock_getaddrinfo_fn,      sd_n_getaddrinfo
    MODULE_ADD_FUNC sock_getnameinfo_fn,      sd_n_getnameinfo
    MODULE_ADD_FUNC sock_gethostbyname_ex_fn, sd_n_gethostbyname_ex
    MODULE_ADD_FUNC sock_gethostbyaddr_fn,    sd_n_gethostbyaddr
    MODULE_ADD_FUNC sock_getservbyname_fn,    sd_n_getservbyname
    MODULE_ADD_FUNC sock_getservbyport_fn,    sd_n_getservbyport
    MODULE_ADD_FUNC sock_getprotobyname_fn,   sd_n_getprotobyname
    MODULE_ADD_FUNC sock_inet_pton_fn,        sd_n_inet_pton
    MODULE_ADD_FUNC sock_inet_ntop_fn,        sd_n_inet_ntop
    MODULE_ADD_FUNC sock_if_nameindex_fn,     sd_n_if_nameindex
    MODULE_ADD_FUNC sock_if_nametoindex_fn,   sd_n_if_nametoindex
    MODULE_ADD_FUNC sock_if_indextoname_fn,   sd_n_if_indextoname
    MODULE_ADD_FUNC sock_sethostname_fn,      sd_n_sethostname

    lea rbx, [rel sk_dns_consts]
.const_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .done
    call str_from_cstr_heap
    test rax, rax
    jz .fail
    mov [rbp - SDR_NAME], rax
    mov rdi, [rbx + 8]
    call int_from_i64
    V_PACK rax, rdx
    mov [rbp - SDR_ENT], rax
    mov rdi, [rbp - SDR_DICT]
    mov rsi, [rbp - SDR_NAME]
    mov rdx, rax
    call dict_set_str
    mov rax, [rbp - SDR_ENT]
    DECREF_V rax, rcx
    mov rdi, [rbp - SDR_NAME]
    call obj_decref
    add rbx, 16
    jmp .const_loop

.done:
    mov eax, 1
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC socket_dns_register

section .rodata

sd_n_getaddrinfo:      db "getaddrinfo", 0
sd_n_getnameinfo:      db "getnameinfo", 0
sd_n_gethostbyname_ex: db "gethostbyname_ex", 0
sd_n_gethostbyaddr:    db "gethostbyaddr", 0
sd_n_getservbyname:    db "getservbyname", 0
sd_n_getservbyport:    db "getservbyport", 0
sd_n_getprotobyname:   db "getprotobyname", 0
sd_n_inet_pton:        db "inet_pton", 0
sd_n_inet_ntop:        db "inet_ntop", 0
sd_n_if_nameindex:     db "if_nameindex", 0
sd_n_if_nametoindex:   db "if_nametoindex", 0
sd_n_if_indextoname:   db "if_indextoname", 0
sd_n_sethostname:      db "sethostname", 0

%macro SKDCONST 2
    %defstr %%s %1
    [section .rodata.skdnames]
    %%name: db %%s, 0
    __?SECT?__
    dq %%name, %2
%endmacro

align 8
sk_dns_consts:
    SKDCONST AF_ALG, 38
    SKDCONST AF_APPLETALK, 5
    SKDCONST AF_ASH, 18
    SKDCONST AF_ATMPVC, 8
    SKDCONST AF_ATMSVC, 20
    SKDCONST AF_AX25, 3
    SKDCONST AF_BLUETOOTH, 31
    SKDCONST AF_BRIDGE, 7
    SKDCONST AF_CAN, 29
    SKDCONST AF_ECONET, 19
    SKDCONST AF_IPX, 4
    SKDCONST AF_IRDA, 23
    SKDCONST AF_KEY, 15
    SKDCONST AF_LLC, 26
    SKDCONST AF_NETBEUI, 13
    SKDCONST AF_NETROM, 6
    SKDCONST AF_PPPOX, 24
    SKDCONST AF_QIPCRTR, 42
    SKDCONST AF_RDS, 21
    SKDCONST AF_ROSE, 11
    SKDCONST AF_ROUTE, 16
    SKDCONST AF_SECURITY, 14
    SKDCONST AF_SNA, 22
    SKDCONST AF_TIPC, 30
    SKDCONST AF_VSOCK, 40
    SKDCONST AF_WANPIPE, 25
    SKDCONST AF_X25, 9
    SKDCONST ALG_OP_DECRYPT, 0
    SKDCONST ALG_OP_ENCRYPT, 1
    SKDCONST ALG_OP_SIGN, 2
    SKDCONST ALG_OP_VERIFY, 3
    SKDCONST ALG_SET_AEAD_ASSOCLEN, 4
    SKDCONST ALG_SET_AEAD_AUTHSIZE, 5
    SKDCONST ALG_SET_IV, 2
    SKDCONST ALG_SET_KEY, 1
    SKDCONST ALG_SET_OP, 3
    SKDCONST ALG_SET_PUBKEY, 6
    SKDCONST BTPROTO_HCI, 1
    SKDCONST BTPROTO_L2CAP, 0
    SKDCONST BTPROTO_RFCOMM, 3
    SKDCONST BTPROTO_SCO, 2
    SKDCONST CAN_BCM, 2
    SKDCONST CAN_BCM_CAN_FD_FRAME, 2048
    SKDCONST CAN_BCM_RX_ANNOUNCE_RESUME, 256
    SKDCONST CAN_BCM_RX_CHANGED, 12
    SKDCONST CAN_BCM_RX_CHECK_DLC, 64
    SKDCONST CAN_BCM_RX_DELETE, 6
    SKDCONST CAN_BCM_RX_FILTER_ID, 32
    SKDCONST CAN_BCM_RX_NO_AUTOTIMER, 128
    SKDCONST CAN_BCM_RX_READ, 7
    SKDCONST CAN_BCM_RX_RTR_FRAME, 1024
    SKDCONST CAN_BCM_RX_SETUP, 5
    SKDCONST CAN_BCM_RX_STATUS, 10
    SKDCONST CAN_BCM_RX_TIMEOUT, 11
    SKDCONST CAN_BCM_SETTIMER, 1
    SKDCONST CAN_BCM_STARTTIMER, 2
    SKDCONST CAN_BCM_TX_ANNOUNCE, 8
    SKDCONST CAN_BCM_TX_COUNTEVT, 4
    SKDCONST CAN_BCM_TX_CP_CAN_ID, 16
    SKDCONST CAN_BCM_TX_DELETE, 2
    SKDCONST CAN_BCM_TX_EXPIRED, 9
    SKDCONST CAN_BCM_TX_READ, 3
    SKDCONST CAN_BCM_TX_RESET_MULTI_IDX, 512
    SKDCONST CAN_BCM_TX_SEND, 4
    SKDCONST CAN_BCM_TX_SETUP, 1
    SKDCONST CAN_BCM_TX_STATUS, 8
    SKDCONST CAN_EFF_FLAG, 2147483648
    SKDCONST CAN_EFF_MASK, 536870911
    SKDCONST CAN_ERR_FLAG, 536870912
    SKDCONST CAN_ERR_MASK, 536870911
    SKDCONST CAN_ISOTP, 6
    SKDCONST CAN_J1939, 7
    SKDCONST CAN_RAW, 1
    SKDCONST CAN_RAW_FD_FRAMES, 5
    SKDCONST CAN_RAW_FILTER, 1
    SKDCONST CAN_RAW_JOIN_FILTERS, 6
    SKDCONST CAN_RAW_LOOPBACK, 3
    SKDCONST CAN_RAW_RECV_OWN_MSGS, 4
    SKDCONST CAN_RTR_FLAG, 1073741824
    SKDCONST CAN_SFF_MASK, 2047
    SKDCONST EAI_OVERFLOW, -12
    SKDCONST ETHERTYPE_ARP, 2054
    SKDCONST ETHERTYPE_IP, 2048
    SKDCONST ETHERTYPE_IPV6, 34525
    SKDCONST ETHERTYPE_VLAN, 33024
    SKDCONST ETH_P_ALL, 3
    SKDCONST HCI_DATA_DIR, 1
    SKDCONST HCI_FILTER, 2
    SKDCONST HCI_TIME_STAMP, 3
    SKDCONST INADDR_ALLHOSTS_GROUP, 3758096385
    SKDCONST INADDR_MAX_LOCAL_GROUP, 3758096639
    SKDCONST INADDR_UNSPEC_GROUP, 3758096384
    SKDCONST IOCTL_VM_SOCKETS_GET_LOCAL_CID, 1977
    SKDCONST IPPORT_RESERVED, 1024
    SKDCONST IPPORT_USERRESERVED, 5000
    SKDCONST IPPROTO_AH, 51
    SKDCONST IPPROTO_DSTOPTS, 60
    SKDCONST IPPROTO_EGP, 8
    SKDCONST IPPROTO_ESP, 50
    SKDCONST IPPROTO_FRAGMENT, 44
    SKDCONST IPPROTO_GRE, 47
    SKDCONST IPPROTO_HOPOPTS, 0
    SKDCONST IPPROTO_ICMPV6, 58
    SKDCONST IPPROTO_IDP, 22
    SKDCONST IPPROTO_IPIP, 4
    SKDCONST IPPROTO_MPTCP, 262
    SKDCONST IPPROTO_NONE, 59
    SKDCONST IPPROTO_PIM, 103
    SKDCONST IPPROTO_PUP, 12
    SKDCONST IPPROTO_ROUTING, 43
    SKDCONST IPPROTO_RSVP, 46
    SKDCONST IPPROTO_SCTP, 132
    SKDCONST IPPROTO_TP, 29
    SKDCONST IPPROTO_UDPLITE, 136
    SKDCONST IPV6_CHECKSUM, 7
    SKDCONST IPV6_DONTFRAG, 62
    SKDCONST IPV6_DSTOPTS, 59
    SKDCONST IPV6_HOPLIMIT, 52
    SKDCONST IPV6_HOPOPTS, 54
    SKDCONST IPV6_JOIN_GROUP, 20
    SKDCONST IPV6_LEAVE_GROUP, 21
    SKDCONST IPV6_MULTICAST_HOPS, 18
    SKDCONST IPV6_MULTICAST_IF, 17
    SKDCONST IPV6_MULTICAST_LOOP, 19
    SKDCONST IPV6_NEXTHOP, 9
    SKDCONST IPV6_PATHMTU, 61
    SKDCONST IPV6_PKTINFO, 50
    SKDCONST IPV6_RECVDSTOPTS, 58
    SKDCONST IPV6_RECVHOPLIMIT, 51
    SKDCONST IPV6_RECVHOPOPTS, 53
    SKDCONST IPV6_RECVPATHMTU, 60
    SKDCONST IPV6_RECVPKTINFO, 49
    SKDCONST IPV6_RECVRTHDR, 56
    SKDCONST IPV6_RECVTCLASS, 66
    SKDCONST IPV6_RTHDR, 57
    SKDCONST IPV6_RTHDRDSTOPTS, 55
    SKDCONST IPV6_RTHDR_TYPE_0, 0
    SKDCONST IPV6_TCLASS, 67
    SKDCONST IPV6_UNICAST_HOPS, 16
    SKDCONST IP_ADD_SOURCE_MEMBERSHIP, 39
    SKDCONST IP_BIND_ADDRESS_NO_PORT, 24
    SKDCONST IP_BLOCK_SOURCE, 38
    SKDCONST IP_DEFAULT_MULTICAST_LOOP, 1
    SKDCONST IP_DEFAULT_MULTICAST_TTL, 1
    SKDCONST IP_DROP_SOURCE_MEMBERSHIP, 40
    SKDCONST IP_MAX_MEMBERSHIPS, 20
    SKDCONST IP_PKTINFO, 8
    SKDCONST IP_RECVOPTS, 6
    SKDCONST IP_RECVRETOPTS, 7
    SKDCONST IP_RECVTOS, 13
    SKDCONST IP_RETOPTS, 7
    SKDCONST IP_TRANSPARENT, 19
    SKDCONST IP_UNBLOCK_SOURCE, 37
    SKDCONST J1939_EE_INFO_NONE, 0
    SKDCONST J1939_EE_INFO_TX_ABORT, 1
    SKDCONST J1939_FILTER_MAX, 512
    SKDCONST J1939_IDLE_ADDR, 254
    SKDCONST J1939_MAX_UNICAST_ADDR, 253
    SKDCONST J1939_NLA_BYTES_ACKED, 1
    SKDCONST J1939_NLA_PAD, 0
    SKDCONST J1939_NO_ADDR, 255
    SKDCONST J1939_NO_NAME, 0
    SKDCONST J1939_NO_PGN, 262144
    SKDCONST J1939_PGN_ADDRESS_CLAIMED, 60928
    SKDCONST J1939_PGN_ADDRESS_COMMANDED, 65240
    SKDCONST J1939_PGN_MAX, 262143
    SKDCONST J1939_PGN_PDU1_MAX, 261888
    SKDCONST J1939_PGN_REQUEST, 59904
    SKDCONST NETLINK_CRYPTO, 21
    SKDCONST NETLINK_DNRTMSG, 14
    SKDCONST NETLINK_FIREWALL, 3
    SKDCONST NETLINK_IP6_FW, 13
    SKDCONST NETLINK_NFLOG, 5
    SKDCONST NETLINK_ROUTE, 0
    SKDCONST NETLINK_USERSOCK, 2
    SKDCONST NETLINK_XFRM, 6
    SKDCONST PACKET_BROADCAST, 1
    SKDCONST PACKET_FASTROUTE, 6
    SKDCONST PACKET_HOST, 0
    SKDCONST PACKET_LOOPBACK, 5
    SKDCONST PACKET_MULTICAST, 2
    SKDCONST PACKET_OTHERHOST, 3
    SKDCONST PACKET_OUTGOING, 4
    SKDCONST PF_CAN, 29
    SKDCONST PF_PACKET, 17
    SKDCONST PF_RDS, 21
    SKDCONST SCM_J1939_DEST_ADDR, 1
    SKDCONST SCM_J1939_DEST_NAME, 2
    SKDCONST SCM_J1939_ERRQUEUE, 4
    SKDCONST SCM_J1939_PRIO, 3
    SKDCONST SOL_ALG, 279
    SKDCONST SOL_CAN_BASE, 100
    SKDCONST SOL_CAN_RAW, 101
    SKDCONST SOL_HCI, 0
    SKDCONST SOL_RDS, 276
    SKDCONST SOL_TIPC, 271
    SKDCONST SO_INCOMING_CPU, 49
    SKDCONST SO_J1939_ERRQUEUE, 4
    SKDCONST SO_J1939_FILTER, 1
    SKDCONST SO_J1939_PROMISC, 2
    SKDCONST SO_J1939_SEND_PRIO, 3
    SKDCONST SO_MARK, 36
    SKDCONST SO_PASSSEC, 34
    SKDCONST SO_PEERSEC, 31
    SKDCONST SO_PRIORITY, 12
    SKDCONST SO_VM_SOCKETS_BUFFER_MAX_SIZE, 2
    SKDCONST SO_VM_SOCKETS_BUFFER_MIN_SIZE, 1
    SKDCONST SO_VM_SOCKETS_BUFFER_SIZE, 0
    SKDCONST TCP_CC_INFO, 26
    SKDCONST TCP_CONGESTION, 13
    SKDCONST TCP_DEFER_ACCEPT, 9
    SKDCONST TCP_FASTOPEN, 23
    SKDCONST TCP_FASTOPEN_CONNECT, 30
    SKDCONST TCP_FASTOPEN_KEY, 33
    SKDCONST TCP_FASTOPEN_NO_COOKIE, 34
    SKDCONST TCP_INFO, 11
    SKDCONST TCP_INQ, 36
    SKDCONST TCP_LINGER2, 8
    SKDCONST TCP_MD5SIG, 14
    SKDCONST TCP_MD5SIG_EXT, 32
    SKDCONST TCP_NOTSENT_LOWAT, 25
    SKDCONST TCP_QUEUE_SEQ, 21
    SKDCONST TCP_REPAIR, 19
    SKDCONST TCP_REPAIR_OPTIONS, 22
    SKDCONST TCP_REPAIR_QUEUE, 20
    SKDCONST TCP_REPAIR_WINDOW, 29
    SKDCONST TCP_SAVED_SYN, 28
    SKDCONST TCP_SAVE_SYN, 27
    SKDCONST TCP_SYNCNT, 7
    SKDCONST TCP_THIN_DUPACK, 17
    SKDCONST TCP_THIN_LINEAR_TIMEOUTS, 16
    SKDCONST TCP_TIMESTAMP, 24
    SKDCONST TCP_TX_DELAY, 37
    SKDCONST TCP_ULP, 31
    SKDCONST TCP_WINDOW_CLAMP, 10
    SKDCONST TCP_ZEROCOPY_RECEIVE, 35
    SKDCONST TIPC_ADDR_ID, 3
    SKDCONST TIPC_ADDR_NAME, 2
    SKDCONST TIPC_ADDR_NAMESEQ, 1
    SKDCONST TIPC_CFG_SRV, 0
    SKDCONST TIPC_CLUSTER_SCOPE, 2
    SKDCONST TIPC_CONN_TIMEOUT, 130
    SKDCONST TIPC_CRITICAL_IMPORTANCE, 3
    SKDCONST TIPC_DEST_DROPPABLE, 129
    SKDCONST TIPC_HIGH_IMPORTANCE, 2
    SKDCONST TIPC_IMPORTANCE, 127
    SKDCONST TIPC_LOW_IMPORTANCE, 0
    SKDCONST TIPC_MEDIUM_IMPORTANCE, 1
    SKDCONST TIPC_NODE_SCOPE, 3
    SKDCONST TIPC_PUBLISHED, 1
    SKDCONST TIPC_SRC_DROPPABLE, 128
    SKDCONST TIPC_SUBSCR_TIMEOUT, 3
    SKDCONST TIPC_SUB_CANCEL, 4
    SKDCONST TIPC_SUB_PORTS, 1
    SKDCONST TIPC_SUB_SERVICE, 2
    SKDCONST TIPC_TOP_SRV, 1
    SKDCONST TIPC_WAIT_FOREVER, -1
    SKDCONST TIPC_WITHDRAWN, 2
    SKDCONST TIPC_ZONE_SCOPE, 1
    SKDCONST UDPLITE_RECV_CSCOV, 11
    SKDCONST UDPLITE_SEND_CSCOV, 10
    SKDCONST VMADDR_CID_ANY, 4294967295
    SKDCONST VMADDR_CID_HOST, 2
    SKDCONST VMADDR_PORT_ANY, 4294967295
    SKDCONST VM_SOCKETS_INVALID_VERSION, 4294967295
    dq 0, 0
