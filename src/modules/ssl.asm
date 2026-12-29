; ssl.asm - the _sslcore module: OpenSSL's libssl, and nothing else.
;
; The same split _zlibcore/lib/zlib.py and _hashlibcore/lib/_hashlib.py use.
; What is genuinely C lives here -- the calls into libssl and libcrypto, the
; handle table that stands between a Python program and their pointers, and
; the four callbacks OpenSSL insists on calling back into -- and everything a
; Python program sees is lib/_ssl.py: _SSLContext, _SSLSocket, MemoryBIO,
; SSLSession, the exception hierarchy, the constants, the certificate decoder
; and every error message.
;
; What is peculiar to this library is its WIDTH.  zlib is five calls; the
; part of libssl CPython's _ssl.c touches is closer to a hundred, nearly all
; of them a pointer and an int or two in and an int, a string or another
; pointer out.  Writing a hundred wrappers by hand would be a hundred chances
; to misalign a stack, so each one here is a single row -- the C symbol, what
; it returns and what it takes, spelled as letters -- and ONE engine,
; ssl_call, converts the arguments the row names, makes the call and converts
; the answer.  The rows are at the bottom of the file; the letters are:
;
;   argument (one Python argument unless noted)
;     H  a handle -> the pointer it stands for
;     P  a context handle -> SSL_CTX_get0_param(ctx)
;     R  a connection handle -> SSL_get0_param(ssl)
;     T  a context handle -> SSL_CTX_get_cert_store(ctx)
;     M  an index into ssl_methods, CALLED: TLS_method(), BIO_s_mem() ...
;     F  an index into ssl_callbacks, passed as a function pointer; -1 is NULL
;     i  an int
;     s  a str or bytes -> its NUL-terminated data
;     z  the same, or None -> NULL
;     b  a bytes or bytearray -> two C arguments, the data and the length
;     o  an int n -> two C arguments, an n-byte output buffer and n
;     r  a bytes -> two C arguments, a pointer to a pointer to its data (the
;        d2i_* convention, which advances it) and the length
;     q  no Python argument -> a pointer to a zeroed pointer-sized out slot
;     n  no Python argument -> a pointer to a zeroed length out slot
;
;   result
;     i  int (C int)          l  int (C long)         v  None
;     s  const char* -> str, or None for NULL
;     n  the output buffer, as bytes of the length the call returned when it
;        returned more than zero, else that return value as an int
;     f  the whole output buffer when the call returned 1, else the int
;     z  the output buffer read as a NUL-terminated str
;     L  bytes of (returned pointer, the n slot), or None for NULL
;     Q  bytes of (the q slot, the n slot), or None when the q slot is NULL
;     N  the n slot, as an int: what the call wrote through its out pointer
;     A  bytes of (the q slot, the returned length), and the q slot is then
;        OPENSSL_free'd -- the i2d_* convention
;     C S B X E  a new handle owning an SSL_CTX, SSL, BIO, X509, SSL_SESSION
;     H  a new handle BORROWING whatever came back; freeing it frees nothing
;
; A handle is an INDEX into ssl_handles, not a pointer.  A pointer would be an
; integer a Python program could forge and this module would dereference; an
; index is bounds-checked and a freed slot reads back as 0.

%include "macros.inc"
%include "object.inc"
%include "attach.inc"


extern dict_set_str
extern dict_new
extern module_new
extern str_from_cstr_heap
extern obj_decref
extern builtin_func_new
extern bytes_new
extern bytes_from_data
extern bytes_type
extern bytearray_type
extern str_type
extern ap_malloc
extern ap_realloc
extern ap_free
extern ap_memcpy
extern ap_memset
extern ap_strlen
extern obj_as_index
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_MemoryError_type

extern __errno_location
extern malloc
extern realloc
extern free
extern pthread_mutex_lock
extern pthread_mutex_unlock
extern CRYPTO_free
extern TLS_method
extern TLS_client_method
extern TLS_server_method
extern BIO_s_mem
extern TLSv1_method
extern TLSv1_1_method
extern TLSv1_2_method
extern SSL_CTX_get0_param
extern SSL_get0_param
extern SSL_CTX_get_cert_store
extern SSL_CTX_free
extern SSL_free
extern BIO_free
extern X509_free
extern SSL_SESSION_free
extern SSL_CTX_set_alpn_select_cb
extern SSL_select_next_proto
extern SSL_get_ex_data
extern X509_STORE_CTX_get_current_cert
extern X509_get_X509_PUBKEY
extern i2d_X509_PUBKEY
extern SHA256
extern X509_STORE_CTX_set_error
extern ap_memcmp

; --- the descriptor every row assembles to --------------------------------
struc SslFn
    .fn:    resq 1      ; the C function
    .tramp: resq 1      ; the builtin's entry, which loads this row
    .name:  resq 1      ; NUL-terminated Python name
    .spec:  resb 8      ; result letter, argument letters, NUL padding
endstruc

; --- one slot of the handle table ----------------------------------------
struc SslHandle
    .ptr:   resq 1      ; the OpenSSL object, 0 when the slot is free
    .kind:  resq 1      ; HK_*: which free function owns it
    .extra: resq 1      ; an ap_malloc block owned with it (ALPN), or 0
endstruc

HK_BORROWED equ 0
HK_CTX      equ 1
HK_SSL      equ 2
HK_BIO      equ 3
HK_X509     equ 4
HK_SESSION  equ 5

SSL_MAX_CARGS equ 6

; libssl's own numbers for the two callbacks that answer with them.
OPENSSL_NPN_NEGOTIATED   equ 1
SSL_TLSEXT_ERR_OK        equ 0
SSL_TLSEXT_ERR_NOACK     equ 3
SSL_CLIENT_HELLO_RETRY   equ -1

SSL_PW_MAX  equ 1024    ; PEM_BUFSIZE: OpenSSL never asks for more

section .data
align 8
align 64
ssl_handle_lock: dd 0
align 8
ssl_handles:     dq 0       ; SslHandle[], grown by doubling
ssl_handle_cap:  dq 0
ssl_handle_n:    dq 0
ssl_keylog:      dq 0       ; lines the keylog callback has queued (libc buf)
ssl_keylog_len:  dq 0
ssl_keylog_cap:  dq 0
ssl_msg_buf:     dq 0       ; TLS message records queued by ssl_msg_cb (libc buf)
ssl_msg_len:     dq 0
ssl_msg_cap:     dq 0

; ssl_call's 'M' letter: functions CALLED to produce the argument.  The index
; is lib/_ssl.py's to choose, so the order is part of its contract.
ssl_methods:
    dq TLS_method, TLS_client_method, TLS_server_method, BIO_s_mem
    dq TLSv1_method, TLSv1_1_method, TLSv1_2_method
SSL_N_METHODS equ 7

; ssl_call's 'F' letter: functions passed BY ADDRESS, for OpenSSL to call.
ssl_callbacks:
    dq ssl_pw_cb, ssl_alpn_cb, ssl_hello_cb, ssl_keylog_cb, ssl_msg_cb, ssl_verify_cb
SSL_N_CALLBACKS equ 6

; What frees each handle kind, indexed by HK_*.  A borrowed handle has none.
ssl_free_fns:
    dq 0, SSL_CTX_free, SSL_free, BIO_free, X509_free, SSL_SESSION_free

section .bss
alignb 64
ssl_keylog_mutex: resb 64   ; pthread_mutex_t guarding ssl_keylog* across threads
ssl_msg_mutex:    resb 64   ; pthread_mutex_t guarding ssl_msg_* across threads

section .rodata
ssl_modname:     db "_sslcore", 0
sn_errno:        db "errno", 0
sn_free:         db "free", 0
sn_set_password: db "set_password", 0
sn_set_alpn:     db "set_alpn_server", 0
sn_keylog_drain: db "keylog_drain", 0
sn_msg_drain:    db "msg_drain", 0

section .text

;; ============================================================================
;; ssl_handle_at(rdi = handle index) -> rax = SslHandle*, or 0
;;
;; Bounds-checked, because the index came from Python.  A freed slot has a
;; zero pointer and reads as no handle at all.
;; ============================================================================
DEF_FUNC_BARE_LOCAL ssl_handle_at
    xor eax, eax
    test rdi, rdi
    js .sh_no
    RT_LOCK_GATED ssl_handle_lock
    cmp rdi, [rel ssl_handle_n]
    jae .sh_unlock_no
    imul rax, rdi, SslHandle_size
    add rax, [rel ssl_handles]
    cmp qword [rax + SslHandle.ptr], 0
    jne .sh_unlock_ok
    xor eax, eax
.sh_unlock_ok:
    RT_UNLOCK_GATED ssl_handle_lock
    ret
.sh_unlock_no:
    xor eax, eax
    RT_UNLOCK_GATED ssl_handle_lock
.sh_no:
    ret
END_FUNC ssl_handle_at

;; ============================================================================
;; ssl_handle_alloc(rdi = pointer, rsi = HK_* kind) -> rax = its index, or -1
;;
;; Reuses the first free slot, so a program that opens and closes a thousand
;; connections keeps a table the size of the most it ever had open at once.
;; ============================================================================
SA_PTR   equ 8
SA_KIND  equ 16
SA_CAP   equ 24
SA_FRAME equ 40             ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ssl_handle_alloc, SA_FRAME
    push rbx
    mov [rbp - SA_PTR], rdi
    mov [rbp - SA_KIND], rsi
    RT_LOCK_GATED ssl_handle_lock
    xor ebx, ebx
.sa_scan:
    cmp rbx, [rel ssl_handle_n]
    jae .sa_append
    imul rax, rbx, SslHandle_size
    add rax, [rel ssl_handles]
    cmp qword [rax + SslHandle.ptr], 0
    je .sa_take
    inc rbx
    jmp .sa_scan

.sa_append:
    mov rax, [rel ssl_handle_n]
    cmp rax, [rel ssl_handle_cap]
    jb .sa_have_room
    mov rax, [rel ssl_handle_cap]
    test rax, rax
    jnz .sa_double
    mov eax, 1024
    jmp .sa_grow
.sa_double:
    add rax, rax
.sa_grow:
    mov [rbp - SA_CAP], rax
    mov rdi, [rel ssl_handles]
    imul rsi, rax, SslHandle_size
    call ap_realloc
    test rax, rax
    jz .sa_unlock_fail
    mov [rel ssl_handles], rax
    mov rcx, [rbp - SA_CAP]
    mov [rel ssl_handle_cap], rcx
.sa_have_room:
    mov rbx, [rel ssl_handle_n]
    inc qword [rel ssl_handle_n]
    imul rax, rbx, SslHandle_size
    add rax, [rel ssl_handles]
.sa_take:
    mov rcx, [rbp - SA_PTR]
    mov [rax + SslHandle.ptr], rcx
    mov rcx, [rbp - SA_KIND]
    mov [rax + SslHandle.kind], rcx
    mov qword [rax + SslHandle.extra], 0
    RT_UNLOCK_GATED ssl_handle_lock
    mov rax, rbx
    pop rbx
    leave
    ret
.sa_unlock_fail:
    RT_UNLOCK_GATED ssl_handle_lock
.sa_fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC ssl_handle_alloc

;; ============================================================================
;; ssl_val_int(rdi = a Value) -> rax = int64; TypeError for a non-index
;; Fails: -1
;; ============================================================================
DEF_FUNC_BARE_LOCAL ssl_val_int
    sub rsp, 8                  ; a call, so the refusal can be seen
    call obj_as_index           ; err: its -1 and its exception are this one's
    add rsp, 8
    ret
END_FUNC ssl_val_int

;; ============================================================================
;; ssl_val_handle(rdi = a Value) -> rax = SslHandle*; ValueError for an
;;   index that is not a live handle
;; Fails: 0
;; ============================================================================
VH_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ssl_val_handle, VH_FRAME
    call ssl_val_int
    ERR_M1 .vh_fail
    mov rdi, rax
    call ssl_handle_at
    test rax, rax
    jz .vh_bad
    leave
    ret
.vh_bad:
    SET_EXC exc_ValueError_type, "_sslcore: invalid handle"
.vh_fail:
    RET_NULL
    leave
    ret
END_FUNC ssl_val_handle

;; ============================================================================
;; ssl_val_data(rdi = a Value) -> rax = data pointer, rdx = length; rax = 0 if
;;   it is none of str, bytes or bytearray
;;
;; A str gives its UTF-8, which is NUL-terminated; so is a bytes.  A
;; bytearray's buffer is not promised a terminator, which is why lib/_ssl.py
;; hands only bytes and str to a letter that wants a C string.
;; ============================================================================
DEF_FUNC_BARE_LOCAL ssl_val_data
    V_TEST_PTR rdi, rax
    ja .vd_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bytes_type
    je .vd_bytes
    IS_TYPE rax, str_type
    je .vd_str
    IS_TYPE rax, bytearray_type
    jne .vd_no
    mov rdx, [rdi + PyByteArrayObject.ob_size]
    mov rax, [rdi + PyByteArrayObject.ob_bytes]
    test rax, rax
    jnz .vd_ret
    lea rax, [rel ssl_modname]      ; an empty bytearray: any valid pointer
.vd_ret:
    ret
.vd_bytes:
    mov rdx, [rdi + PyBytesObject.ob_size]
    lea rax, [rdi + PyBytesObject.data]
    ret
.vd_str:
    mov rdx, [rdi + PyStrObject.ob_size]
    lea rax, [rdi + PyStrObject.data]
    ret
.vd_no:
    xor eax, eax
    xor edx, edx
    ret
END_FUNC ssl_val_data

;; ============================================================================
;; ssl_call(rdi = args, rsi = nargs, rax = the SslFn row) -> rax = a Value
;; Fails: 0
;;
;; The engine every row's builtin jumps to.  Converts each argument the row's
;; letters name, calls the C function with errno cleared, records errno, and
;; converts the result.  Every conversion that can fail runs BEFORE anything
;; is allocated, so a TypeError has nothing to release; the one allocation,
;; the 'o' buffer, is freed on the way out.
;; ============================================================================
SC_DESC  equ 8
SC_NARGS equ 16
SC_OBUF  equ 24             ; the 'o' output buffer, or 0
SC_OLEN  equ 32
SC_OIDX  equ 40             ; which C argument the buffer pointer goes in
SC_SQ    equ 48             ; the 'q' out slot
SC_SN    equ 56             ; the 'n' out slot
SC_SR    equ 64             ; the 'r' in/out slot
SC_RET   equ 72             ; what the C function returned
SC_VAL   equ 80             ; the result Value, while the buffer is freed
SC_BLOCK equ 88             ; non-zero: the call may block; GIL given up
SC_ERRNO equ 96             ; errno, read before the GIL is taken back
SC_CARG  equ 144            ; C arguments 0..5 at rbp-144 .. rbp-104
SC_FRAME equ 144            ; + 4 pushes = 176, 16-aligned
DEF_FUNC_LOCAL ssl_call, SC_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - SC_DESC], rax
    mov [rbp - SC_NARGS], rsi
    mov rbx, rdi
    xor eax, eax
    mov [rbp - SC_OBUF], rax
    mov [rbp - SC_OLEN], rax
    mov [rbp - SC_SQ], rax
    mov [rbp - SC_SN], rax
    mov [rbp - SC_SR], rax
    mov qword [rbp - SC_OIDX], -1
%assign i 0
%rep SSL_MAX_CARGS
    mov [rbp - SC_CARG + i*8], rax
%assign i i+1
%endrep

    ; How many Python arguments the letters consume: all but 'q' and 'n'.
    mov rcx, [rbp - SC_DESC]
    lea r12, [rcx + SslFn.spec + 1]
    xor edx, edx
    mov rcx, r12
.sc_count:
    movzx eax, byte [rcx]
    test al, al
    jz .sc_counted
    inc rcx
    cmp al, 'q'
    je .sc_count
    cmp al, 'n'
    je .sc_count
    inc rdx
    jmp .sc_count
.sc_counted:
    cmp rdx, [rbp - SC_NARGS]
    jne .sc_nargs

    xor r13d, r13d              ; Python argument index
    xor r14d, r14d              ; C argument index
.sc_arg:
    movzx eax, byte [r12]
    test al, al
    jz .sc_args_done
    inc r12
    cmp al, 'q'
    je .sc_q
    cmp al, 'n'
    je .sc_n
    mov rdi, [rbx + r13*8]
    inc r13
    cmp al, 'i'
    je .sc_i
    cmp al, 'H'
    je .sc_h
    cmp al, 'P'
    je .sc_p
    cmp al, 'R'
    je .sc_r_param
    cmp al, 'T'
    je .sc_t
    cmp al, 's'
    je .sc_s
    cmp al, 'z'
    je .sc_z
    cmp al, 'b'
    je .sc_b
    cmp al, 'o'
    je .sc_o
    cmp al, 'r'
    je .sc_r
    cmp al, 'M'
    je .sc_m
    cmp al, 'F'
    je .sc_f
    FAIL exc_TypeError_type, "_sslcore: bad argument letter", .sc_fail

.sc_q:
    lea rax, [rbp - SC_SQ]
    jmp .sc_put
.sc_n:
    lea rax, [rbp - SC_SN]
    jmp .sc_put
.sc_i:
    call ssl_val_int
    ERR_M1 .sc_fail
    jmp .sc_put
.sc_h:
    call ssl_val_handle
    ERR_NULL .sc_fail
    mov rax, [rax + SslHandle.ptr]
    jmp .sc_put
.sc_p:
    call ssl_val_handle
    ERR_NULL .sc_fail
    mov rdi, [rax + SslHandle.ptr]
    call SSL_CTX_get0_param wrt ..plt
    jmp .sc_put
.sc_r_param:
    call ssl_val_handle
    ERR_NULL .sc_fail
    mov rdi, [rax + SslHandle.ptr]
    call SSL_get0_param wrt ..plt
    jmp .sc_put
.sc_t:
    call ssl_val_handle
    ERR_NULL .sc_fail
    mov rdi, [rax + SslHandle.ptr]
    call SSL_CTX_get_cert_store wrt ..plt
    jmp .sc_put
.sc_z:
    LOAD_NONE rax
    cmp rdi, rax
    je .sc_put_zero
.sc_s:
    call ssl_val_data
    test rax, rax
    jz .sc_type
    jmp .sc_put
.sc_put_zero:
    xor eax, eax
    jmp .sc_put
.sc_b:
    call ssl_val_data
    test rax, rax
    jz .sc_type
    mov [rbp - SC_CARG + r14*8], rax
    inc r14
    mov rax, rdx
    jmp .sc_put
.sc_r:
    call ssl_val_data
    test rax, rax
    jz .sc_type
    mov [rbp - SC_SR], rax
    lea rax, [rbp - SC_SR]
    mov [rbp - SC_CARG + r14*8], rax
    inc r14
    mov rax, rdx
    jmp .sc_put
.sc_o:
    call ssl_val_int
    ERR_M1 .sc_fail
    test rax, rax
    js .sc_neg
    mov [rbp - SC_OLEN], rax
    mov [rbp - SC_OIDX], r14
    inc r14                     ; the pointer is filled in once allocated
    jmp .sc_put
.sc_m:
    call ssl_val_int
    ERR_M1 .sc_fail
    cmp rax, SSL_N_METHODS
    jae .sc_bad_index
    lea rcx, [rel ssl_methods]
    call [rcx + rax*8]
    jmp .sc_put
.sc_f:
    call ssl_val_int
    ERR_M1 .sc_fail
    cmp rax, -1
    je .sc_put_zero
    cmp rax, SSL_N_CALLBACKS
    jae .sc_bad_index
    lea rcx, [rel ssl_callbacks]
    mov rax, [rcx + rax*8]
.sc_put:
    mov [rbp - SC_CARG + r14*8], rax
    inc r14
    jmp .sc_arg

.sc_args_done:
    ; The output buffer, one byte longer than asked for and that byte a NUL,
    ; so a result read as a C string ends inside it whatever was written.
    mov rcx, [rbp - SC_OIDX]
    test rcx, rcx
    js .sc_call
    mov rdi, [rbp - SC_OLEN]
    inc rdi
    call ap_malloc
    test rax, rax
    jz .sc_nomem
    mov [rbp - SC_OBUF], rax
    mov byte [rax], 0
    mov rcx, [rbp - SC_OLEN]
    mov byte [rax + rcx], 0
    mov rcx, [rbp - SC_OIDX]
    mov [rbp - SC_CARG + rcx*8], rax

.sc_call:
    ; The four calls that do I/O on a socket give the GIL up: a handshake or
    ; a read on a blocking socket waits on the peer, and a server thread
    ; that could not run meanwhile would never answer.  Everything else is
    ; computation over memory and keeps it.  Between the two macros nothing
    ; touches an object: the arguments are already C values in this frame,
    ; and errno goes to the frame, not to the shared word.
    mov qword [rbp - SC_BLOCK], 0
    mov r10, [rbp - SC_DESC]
    mov r10, [r10 + SslFn.fn]
    mov rax, SSL_do_handshake                 ; the address the table row holds
    cmp r10, rax
    je .sc_blocks
    mov rax, SSL_read                 ; the address the table row holds
    cmp r10, rax
    je .sc_blocks
    mov rax, SSL_write                 ; the address the table row holds
    cmp r10, rax
    je .sc_blocks
    mov rax, SSL_shutdown                 ; the address the table row holds
    cmp r10, rax
    jne .sc_go
.sc_blocks:
    mov qword [rbp - SC_BLOCK], 1
    ALLOW_THREADS_BEGIN
.sc_go:
    call __errno_location wrt ..plt
    mov dword [rax], 0
    mov rdi, [rbp - SC_CARG]
    mov rsi, [rbp - SC_CARG + 8]
    mov rdx, [rbp - SC_CARG + 16]
    mov rcx, [rbp - SC_CARG + 24]
    mov r8,  [rbp - SC_CARG + 32]
    mov r9,  [rbp - SC_CARG + 40]
    mov r10, [rbp - SC_DESC]
    mov r10, [r10 + SslFn.fn]
    xor eax, eax                ; no vector arguments, should it be variadic
    call r10
    mov [rbp - SC_RET], rax
    call __errno_location wrt ..plt
    movsxd rax, dword [rax]
    mov [rbp - SC_ERRNO], rax
    cmp qword [rbp - SC_BLOCK], 0
    je .sc_called
    ALLOW_THREADS_END
.sc_called:
    mov rax, [rbp - SC_ERRNO]
    mov [gs:ThreadState.ssl_last_errno], rax

    mov rcx, [rbp - SC_DESC]
    movzx eax, byte [rcx + SslFn.spec]
    cmp al, 'i'
    je .sc_ret_i
    cmp al, 'l'
    je .sc_ret_l
    cmp al, 'v'
    je .sc_ret_none
    cmp al, 's'
    je .sc_ret_s
    cmp al, 'n'
    je .sc_ret_n
    cmp al, 'f'
    je .sc_ret_f
    cmp al, 'z'
    je .sc_ret_z
    cmp al, 'L'
    je .sc_ret_L
    cmp al, 'Q'
    je .sc_ret_Q
    cmp al, 'A'
    je .sc_ret_A
    cmp al, 'N'
    je .sc_ret_N
    mov esi, HK_CTX
    cmp al, 'C'
    je .sc_ret_handle
    mov esi, HK_SSL
    cmp al, 'S'
    je .sc_ret_handle
    mov esi, HK_BIO
    cmp al, 'B'
    je .sc_ret_handle
    mov esi, HK_X509
    cmp al, 'X'
    je .sc_ret_handle
    mov esi, HK_SESSION
    cmp al, 'E'
    je .sc_ret_handle
    mov esi, HK_BORROWED
    jmp .sc_ret_handle

.sc_ret_i:
    movsxd rdi, dword [rbp - SC_RET]
    jmp .sc_ret_int
.sc_ret_N:
    movsxd rdi, dword [rbp - SC_SN]
    jmp .sc_ret_int
.sc_ret_l:
    mov rdi, [rbp - SC_RET]
.sc_ret_int:
    call val_from_i64
    jmp .sc_finish
.sc_ret_none:
    LOAD_NONE rax
    jmp .sc_finish
.sc_ret_s:
    mov rdi, [rbp - SC_RET]
    test rdi, rdi
    jz .sc_ret_none
    call str_from_cstr_heap
    jmp .sc_finish
.sc_ret_n:
    movsxd rsi, dword [rbp - SC_RET]
    test rsi, rsi
    jle .sc_ret_i
    cmp rsi, [rbp - SC_OLEN]
    jbe .sc_ret_n_len
    mov rsi, [rbp - SC_OLEN]
.sc_ret_n_len:
    mov rdi, [rbp - SC_OBUF]
    call bytes_from_data
    jmp .sc_finish
.sc_ret_f:
    cmp dword [rbp - SC_RET], 1
    jne .sc_ret_i
    mov rdi, [rbp - SC_OBUF]
    mov rsi, [rbp - SC_OLEN]
    call bytes_from_data
    jmp .sc_finish
.sc_ret_z:
    mov rdi, [rbp - SC_OBUF]
    call str_from_cstr_heap
    jmp .sc_finish
.sc_ret_L:
    mov rdi, [rbp - SC_RET]
    test rdi, rdi
    jz .sc_ret_none
    mov rsi, [rbp - SC_SN]
    call bytes_from_data
    jmp .sc_finish
.sc_ret_Q:
    mov rdi, [rbp - SC_SQ]
    test rdi, rdi
    jz .sc_ret_none
    mov rsi, [rbp - SC_SN]
    call bytes_from_data
    jmp .sc_finish
.sc_ret_A:
    movsxd rsi, dword [rbp - SC_RET]
    test rsi, rsi
    jle .sc_ret_none
    mov rdi, [rbp - SC_SQ]
    test rdi, rdi
    jz .sc_ret_none
    call bytes_from_data
    mov [rbp - SC_VAL], rax
    mov rdi, [rbp - SC_SQ]
    xor esi, esi
    xor edx, edx
    call CRYPTO_free wrt ..plt
    mov rax, [rbp - SC_VAL]
    jmp .sc_finish
.sc_ret_handle:
    mov rdi, [rbp - SC_RET]
    test rdi, rdi
    jz .sc_ret_none
    call ssl_handle_alloc
    test rax, rax
    js .sc_nomem_after
    mov rdi, rax
    jmp .sc_ret_int

.sc_finish:
    mov [rbp - SC_VAL], rax
    mov rdi, [rbp - SC_OBUF]
    test rdi, rdi
    jz .sc_done
    call ap_free
.sc_done:
    mov rax, [rbp - SC_VAL]
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sc_nomem_after:
    ; The object is OpenSSL's and owned by no handle: drop it rather than
    ; leak it, then fail the way an allocation failure fails.
    mov rcx, [rbp - SC_DESC]
    movzx eax, byte [rcx + SslFn.spec]
    mov rdi, [rbp - SC_RET]
    cmp al, 'H'
    je .sc_nomem_free_buf
    ; Every owning letter maps onto ssl_free_fns through the same order.
    lea rcx, [rel ssl_free_fns]
    mov edx, HK_CTX
    cmp al, 'C'
    je .sc_nomem_drop
    mov edx, HK_SSL
    cmp al, 'S'
    je .sc_nomem_drop
    mov edx, HK_BIO
    cmp al, 'B'
    je .sc_nomem_drop
    mov edx, HK_X509
    cmp al, 'X'
    je .sc_nomem_drop
    mov edx, HK_SESSION
.sc_nomem_drop:
    call [rcx + rdx*8]
.sc_nomem_free_buf:
    mov rdi, [rbp - SC_OBUF]
    test rdi, rdi
    jz .sc_nomem
    call ap_free
.sc_nomem:
    FAIL exc_MemoryError_type, "_sslcore: out of memory", .sc_fail
.sc_nargs:
    FAIL exc_TypeError_type, "_sslcore: wrong number of arguments", .sc_fail
.sc_type:
    FAIL exc_TypeError_type, "_sslcore: a str or bytes-like object is required", .sc_fail
.sc_neg:
    FAIL exc_ValueError_type, "_sslcore: negative buffer size", .sc_fail
.sc_bad_index:
    SET_EXC exc_ValueError_type, "_sslcore: index out of range"
.sc_fail:
    ; Nothing is held here: the buffer does not exist until every argument
    ; has converted, and .sc_nomem_after has already freed it.
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ssl_call

;; ============================================================================
;; _sslcore.errno() -> int
;;
;; errno as the last engine call left it.  An SSL_ERROR_SYSCALL is only
;; meaningful with the errno beside it, and anything Python runs in between
;; -- an allocation, a dict lookup -- may change the live one.
;; ============================================================================
DEF_FUNC_LOCAL ssl_errno
    mov rdi, [gs:ThreadState.ssl_last_errno]
    call val_from_i64
    leave
    ret
END_FUNC ssl_errno

;; ============================================================================
;; _sslcore.free(handle) -> None
;;
;; Frees what the handle owns -- the OpenSSL object through its own free
;; function, and any block kept beside it -- and gives the slot back.  Freeing
;; a borrowed handle frees nothing; freeing twice is not an error, because
;; lib/_ssl.py frees from __del__ and a close() may have got there first.
;; ============================================================================
SF_H     equ 8
SF_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ssl_free, SF_FRAME
    cmp rsi, 1
    jne .sf_nargs
    mov rdi, [rdi]
    call ssl_val_int
    ERR_M1 .sf_fail
    mov rdi, rax
    call ssl_handle_at
    test rax, rax
    jz .sf_none
    mov [rbp - SF_H], rax
    mov rcx, [rax + SslHandle.kind]
    cmp rcx, HK_SSL
    jne .sf_not_ssl
    cmp qword [rel ssl_msg_len], 0
    je .sf_not_ssl
    mov rdi, [rax + SslHandle.ptr]
    call ssl_msg_drop_ptr
    mov rax, [rbp - SF_H]
    mov rcx, [rax + SslHandle.kind]
.sf_not_ssl:
    lea rdx, [rel ssl_free_fns]
    mov rcx, [rdx + rcx*8]
    test rcx, rcx
    jz .sf_extra
    mov rdi, [rax + SslHandle.ptr]
    call rcx
.sf_extra:
    mov rax, [rbp - SF_H]
    mov rdi, [rax + SslHandle.extra]
    test rdi, rdi
    jz .sf_clear
    call ap_free
.sf_clear:
    mov rax, [rbp - SF_H]
    xor ecx, ecx
    mov [rax + SslHandle.ptr], rcx
    mov [rax + SslHandle.kind], rcx
    mov [rax + SslHandle.extra], rcx
.sf_none:
    RET_NONE
    leave
    ret
.sf_nargs:
    SET_EXC exc_TypeError_type, "_sslcore: wrong number of arguments"
.sf_fail:
    xor eax, eax
    leave
    ret
END_FUNC ssl_free

;; ============================================================================
;; _sslcore.set_password(bytes or None) -> None
;;
;; What ssl_pw_cb hands OpenSSL the next time a PEM key asks for one.  The
;; callback cannot call Python, so lib/_ssl.py evaluates a password callable
;; first and parks the answer here for the length of one load.  None means no
;; password, and the callback then refuses rather than letting OpenSSL fall
;; back to prompting on the terminal.
;; ============================================================================
SP_DATA  equ 8
SP_LEN   equ 16
SP_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ssl_set_password, SP_FRAME
    cmp rsi, 1
    jne .sp_nargs
    mov rdi, [rdi]
    LOAD_NONE rax
    cmp rdi, rax
    je .sp_clear
    call ssl_val_data
    test rax, rax
    jz .sp_type
    cmp rdx, SSL_PW_MAX
    jae .sp_long
    mov [rbp - SP_DATA], rax
    mov [rbp - SP_LEN], rdx
    mov rdi, [gs:ThreadState.ssl_pw_buf]
    test rdi, rdi
    jnz .sp_have_buf
    mov edi, SSL_PW_MAX
    call malloc wrt ..plt
    test rax, rax
    jz .sp_nomem
    mov [gs:ThreadState.ssl_pw_buf], rax
    mov rdi, rax
.sp_have_buf:
    mov rdx, [rbp - SP_LEN]
    lea rcx, [rdx + 1]
    mov [gs:ThreadState.ssl_pw_len_plus1], rcx
    mov rsi, [rbp - SP_DATA]
    call ap_memcpy
    jmp .sp_done
.sp_clear:
    ; Wipe what was there: a key's password should not outlive its load.
    mov rdi, [gs:ThreadState.ssl_pw_buf]
    test rdi, rdi
    jz .sp_clear_len
    xor esi, esi
    mov edx, SSL_PW_MAX
    call ap_memset
.sp_clear_len:
    mov qword [gs:ThreadState.ssl_pw_len_plus1], 0
.sp_done:
    RET_NONE
    leave
    ret
.sp_nargs:
    FAIL exc_TypeError_type, "_sslcore: wrong number of arguments", .sp_fail
.sp_type:
    FAIL exc_TypeError_type, "password should be a string or bytes", .sp_fail
.sp_nomem:
    FAIL exc_MemoryError_type, "_sslcore: out of memory", .sp_fail
.sp_long:
    SET_EXC exc_ValueError_type, "password cannot be longer than 1023 bytes"
.sp_fail:
    xor eax, eax
    leave
    ret
END_FUNC ssl_set_password

;; ============================================================================
;; ssl_pw_cb(rdi = buf, esi = size, edx = rwflag, rcx = userdata) -> eax = the
;;   password's length, or -1 when there is none
;;
;; OpenSSL's pem_password_cb.  Called from inside a PEM read, with whatever
;; set_password parked in this thread's ThreadState.
;; ============================================================================
DEF_FUNC_LOCAL ssl_pw_cb
    mov rax, [gs:ThreadState.ssl_pw_len_plus1]
    test rax, rax
    jz .pw_none
    dec rax
    movsxd rdx, esi
    cmp rax, rdx
    jbe .pw_fits
    mov rax, rdx
.pw_fits:
    push rax
    sub rsp, 8
    mov rdx, rax
    mov rsi, [gs:ThreadState.ssl_pw_buf]
    call ap_memcpy
    add rsp, 8
    pop rax
    leave
    ret
.pw_none:
    mov eax, -1
    leave
    ret
END_FUNC ssl_pw_cb

;; ============================================================================
;; _sslcore.set_alpn_server(ctx handle, wire-format protocols) -> None
;;
;; The server half of ALPN: OpenSSL asks a callback to choose, and the
;; callback chooses from this list.  The list is copied into a block the
;; context's handle owns -- [length, bytes] -- because the protocol the
;; callback picks is returned as a pointer INTO it and must outlive the
;; handshake.
;; ============================================================================
SL_H     equ 8
SL_DATA  equ 16
SL_LEN   equ 24
SL_BLK   equ 32
SL_FRAME equ 48             ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL ssl_set_alpn_server, SL_FRAME
    cmp rsi, 2
    jne .sl_nargs
    push rdi
    sub rsp, 8
    mov rdi, [rdi + 8]
    call ssl_val_data
    add rsp, 8
    pop rdi
    test rax, rax
    jz .sl_type
    mov [rbp - SL_DATA], rax
    mov [rbp - SL_LEN], rdx
    mov rdi, [rdi]
    call ssl_val_handle
    ERR_NULL .sl_fail
    mov [rbp - SL_H], rax

    mov rdi, [rbp - SL_LEN]
    add rdi, 8
    call ap_malloc
    test rax, rax
    jz .sl_nomem
    mov [rbp - SL_BLK], rax
    mov rcx, [rbp - SL_LEN]
    mov [rax], rcx
    lea rdi, [rax + 8]
    mov rsi, [rbp - SL_DATA]
    mov rdx, rcx
    call ap_memcpy

    mov rax, [rbp - SL_H]
    mov rdi, [rax + SslHandle.extra]
    test rdi, rdi
    jz .sl_install
    call ap_free
.sl_install:
    mov rax, [rbp - SL_H]
    mov rdx, [rbp - SL_BLK]
    mov [rax + SslHandle.extra], rdx
    mov rdi, [rax + SslHandle.ptr]
    lea rsi, [rel ssl_alpn_cb]
    call SSL_CTX_set_alpn_select_cb wrt ..plt
    RET_NONE
    leave
    ret
.sl_nargs:
    FAIL exc_TypeError_type, "_sslcore: wrong number of arguments", .sl_fail
.sl_type:
    FAIL exc_TypeError_type, "_sslcore: a bytes-like object is required", .sl_fail
.sl_nomem:
    SET_EXC exc_MemoryError_type, "_sslcore: out of memory"
.sl_fail:
    xor eax, eax
    leave
    ret
END_FUNC ssl_set_alpn_server

;; ============================================================================
;; ssl_alpn_cb(rdi = ssl, rsi = out**, rdx = outlen*, rcx = client list,
;;   r8d = its length, r9 = the [length, bytes] block) -> eax = TLSEXT code
;;
;; SSL_select_next_proto does the choosing, in the server's order of
;; preference, as CPython's _selectALPN_cb does.  No overlap is NOACK: the
;; handshake goes on without a protocol rather than failing.
;; ============================================================================
DEF_FUNC_LOCAL ssl_alpn_cb
    mov rax, rsi                ; out
    mov r10, rdx                ; outlen
    mov rdi, rax
    mov rsi, r10
    ; client list and its length move up two places; the server list comes
    ; from the block.
    mov r10, rcx
    mov r11d, r8d
    lea rdx, [r9 + 8]
    mov ecx, [r9]
    mov r8, r10
    mov r9d, r11d
    call SSL_select_next_proto wrt ..plt
    cmp eax, OPENSSL_NPN_NEGOTIATED
    jne .ac_noack
    mov eax, SSL_TLSEXT_ERR_OK
    leave
    ret
.ac_noack:
    mov eax, SSL_TLSEXT_ERR_NOACK
    leave
    ret
END_FUNC ssl_alpn_cb

;; ============================================================================
;; ssl_hello_cb(rdi = ssl, rsi = alert*, rdx = arg) -> eax = 1, 0 or -1
;;
;; The client-hello callback, and the way an SNI callback written in Python
;; runs without OpenSSL ever calling Python.  The connection's ex_data slot 0
;; is lib/_ssl.py's verdict: 0 means not yet asked, so the handshake is PAUSED
;; (SSL_CLIENT_HELLO_RETRY, which SSL_do_handshake reports as
;; SSL_ERROR_WANT_CLIENT_HELLO_CB); Python then reads the name, runs the
;; callback, records 1 to go on or (alert << 8) | 2 to fail with that alert,
;; and calls SSL_do_handshake again.
;; ============================================================================
HC_ALERT equ 8
HC_FRAME equ 16             ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ssl_hello_cb, HC_FRAME
    mov [rbp - HC_ALERT], rsi
    xor esi, esi
    call SSL_get_ex_data wrt ..plt
    test rax, rax
    jz .hc_retry
    cmp rax, 1
    je .hc_go
    shr rax, 8
    mov rcx, [rbp - HC_ALERT]
    mov [rcx], eax
    xor eax, eax
    leave
    ret
.hc_go:
    mov eax, 1
    leave
    ret
.hc_retry:
    mov eax, SSL_CLIENT_HELLO_RETRY
    leave
    ret
END_FUNC ssl_hello_cb

;; ============================================================================
;; ssl_verify_cb(rdi = preverify_ok, rsi = X509_STORE_CTX*) -> eax
;;
;; CPython's _ssl_verify_callback (gh-160040): reject any certificate whose
;; SubjectPublicKeyInfo SHA-256 is on the distrusted list, with
;; X509_V_ERR_CERT_REJECTED.  Pure OpenSSL, no Python state, so it can run
;; under OpenSSL's verify call with the GIL dropped.
;; ============================================================================
SV_CTX    equ 8
SV_SPKI   equ 16
SV_TABLE  equ 24
SV_INDEX  equ 32
SV_DIGEST equ 96             ; 32 bytes at [rbp-96, rbp-64): below the slots
SV_FRAME  equ 96             ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL ssl_verify_cb, SV_FRAME
    test edi, edi
    jz .sv_no
    mov [rbp - SV_CTX], rsi
    mov rdi, rsi
    call X509_STORE_CTX_get_current_cert wrt ..plt
    test rax, rax
    jz .sv_ok
    mov rdi, rax
    call X509_get_X509_PUBKEY wrt ..plt
    mov rdi, rax
    mov qword [rbp - SV_SPKI], 0
    lea rsi, [rbp - SV_SPKI]
    call i2d_X509_PUBKEY wrt ..plt
    test eax, eax
    jle .sv_bad
    cmp qword [rbp - SV_SPKI], 0
    je .sv_bad
    mov rdi, [rbp - SV_SPKI]
    mov esi, eax
    lea rdx, [rbp - SV_DIGEST]
    call SHA256 wrt ..plt
    mov rdi, [rbp - SV_SPKI]
    call CRYPTO_free wrt ..plt
    lea rax, [rel ssl_distrusted_spki]
    mov [rbp - SV_TABLE], rax
    mov qword [rbp - SV_INDEX], 0
.sv_loop:
    mov rcx, [rbp - SV_INDEX]
    cmp rcx, 8
    jae .sv_ok
    lea rdi, [rbp - SV_DIGEST]
    mov rsi, [rbp - SV_TABLE]
    shl rcx, 5
    add rsi, rcx
    mov edx, 32
    call ap_memcmp
    test eax, eax
    jz .sv_reject
    inc qword [rbp - SV_INDEX]
    jmp .sv_loop
.sv_reject:
    mov rdi, [rbp - SV_CTX]
    mov esi, 28              ; X509_V_ERR_CERT_REJECTED
    call X509_STORE_CTX_set_error wrt ..plt
    xor eax, eax
    leave
    ret
.sv_bad:
    mov rdi, [rbp - SV_CTX]
    xor esi, esi             ; X509_V_ERR_UNSPECIFIED
    call X509_STORE_CTX_set_error wrt ..plt
    xor eax, eax
    leave
    ret
.sv_ok:
    mov eax, 1
    leave
    ret
.sv_no:
    xor eax, eax
    leave
    ret
END_FUNC ssl_verify_cb

section .rodata
align 32
ssl_distrusted_spki:
    db 0x43, 0xbf, 0xfa, 0x19, 0xd6, 0xef, 0x65, 0x14, 0x51, 0xf6, 0x84, 0x1e, 0x01, 0x99, 0x31, 0xe9, 0x6f, 0x6f, 0x2e, 0xae, 0xff, 0x28, 0xab, 0x4b, 0x6f, 0x1c, 0xe4, 0x57, 0x6d, 0xe2, 0x71, 0x7b
    db 0x49, 0xdd, 0x35, 0x3d, 0xc2, 0xb9, 0x19, 0xa3, 0x77, 0x06, 0x45, 0x11, 0x7d, 0x0e, 0x60, 0xc1, 0x61, 0x15, 0xe7, 0xd1, 0xbc, 0x25, 0x9e, 0xef, 0xe7, 0x34, 0xb0, 0x0e, 0xa4, 0x34, 0xfe, 0x5f
    db 0x5c, 0x06, 0x60, 0xa2, 0xb1, 0x64, 0x91, 0x0d, 0x8f, 0xf5, 0x89, 0xc1, 0x8e, 0x14, 0x55, 0x2e, 0x9e, 0x0e, 0xc2, 0x37, 0xdc, 0xef, 0xe2, 0xcb, 0x73, 0x6d, 0x41, 0xa4, 0x81, 0x1f, 0x81, 0xa0
    db 0x63, 0xec, 0xef, 0xee, 0x43, 0x1d, 0x49, 0x52, 0x3b, 0xc1, 0x13, 0x6c, 0x4e, 0x72, 0xd0, 0x20, 0x6a, 0x47, 0x70, 0x86, 0xca, 0xf6, 0x06, 0xcd, 0x5c, 0xf0, 0x25, 0x68, 0x6c, 0x10, 0x9c, 0xf8
    db 0x92, 0xc0, 0x63, 0xd6, 0x7e, 0x8f, 0x14, 0xdb, 0x71, 0xd2, 0x88, 0xe1, 0x12, 0x66, 0xff, 0xda, 0xf6, 0x9c, 0xbf, 0x11, 0x5f, 0x7b, 0xab, 0x14, 0xf3, 0xbc, 0x2f, 0x68, 0xd2, 0x5e, 0x0e, 0x30
    db 0xe0, 0x25, 0x4c, 0x7f, 0xcd, 0xc2, 0x65, 0xe2, 0xf0, 0xf8, 0xa4, 0x28, 0xda, 0xbb, 0x75, 0xab, 0x4a, 0xe0, 0x39, 0xb4, 0x87, 0x2d, 0x62, 0xf5, 0xee, 0x57, 0xf0, 0x87, 0x7d, 0x5a, 0x8a, 0x41
    db 0xeb, 0xed, 0x64, 0x75, 0xc2, 0xc2, 0xd8, 0x0f, 0xcb, 0x19, 0x9f, 0x3f, 0xe8, 0xdd, 0x6e, 0x6b, 0x3c, 0xe6, 0x0b, 0x77, 0xeb, 0x15, 0xd4, 0xe4, 0x2c, 0x3d, 0xec, 0x0c, 0x6f, 0x5b, 0x51, 0x05
    db 0xec, 0x4f, 0xfa, 0x1a, 0xd0, 0xac, 0x88, 0x08, 0x13, 0x14, 0xb7, 0xaa, 0xff, 0xef, 0x6a, 0x91, 0xf9, 0x7c, 0xd5, 0x72, 0x91, 0xbb, 0x5b, 0xa6, 0x86, 0xc5, 0x41, 0x5f, 0x5e, 0xb4, 0xf6, 0xb6

section .text

;; ============================================================================
;; ssl_keylog_cb(rdi = ssl, rsi = line) -> void
;;
;; The keylog callback.  Runs from OpenSSL while the calling thread has
;; released the GIL, so it MUST NOT call ap_realloc or touch Python state.
;; Guarded by ssl_keylog_mutex and backed by libc realloc/free.
;; ============================================================================
KL_LINE  equ 8
KL_LEN   equ 16
KL_NEWC  equ 24
KL_FRAME equ 32             ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ssl_keylog_cb, KL_FRAME
    mov [rbp - KL_LINE], rsi
    mov rdi, rsi
    call ap_strlen
    mov [rbp - KL_LEN], rax

    lea rdi, [rel ssl_keylog_mutex]
    call pthread_mutex_lock wrt ..plt

    ; Room for the line and its newline.
    mov rax, [rbp - KL_LEN]
    mov rcx, [rel ssl_keylog_len]
    lea rcx, [rcx + rax + 1]
    cmp rcx, [rel ssl_keylog_cap]
    jbe .kl_room
    add rcx, rcx
    mov [rbp - KL_NEWC], rcx
    mov rdi, [rel ssl_keylog]
    mov rsi, rcx
    call realloc wrt ..plt
    test rax, rax
    jz .kl_unlock
    mov [rel ssl_keylog], rax
    mov rcx, [rbp - KL_NEWC]
    mov [rel ssl_keylog_cap], rcx
.kl_room:
    mov rdi, [rel ssl_keylog]
    add rdi, [rel ssl_keylog_len]
    mov rsi, [rbp - KL_LINE]
    mov rdx, [rbp - KL_LEN]
    call ap_memcpy
    mov rcx, [rbp - KL_LEN]
    mov rdx, [rel ssl_keylog]
    add rdx, [rel ssl_keylog_len]
    mov byte [rdx + rcx], 10
    inc rcx
    add [rel ssl_keylog_len], rcx
.kl_unlock:
    lea rdi, [rel ssl_keylog_mutex]
    call pthread_mutex_unlock wrt ..plt
    leave
    ret
END_FUNC ssl_keylog_cb

;; ============================================================================
;; _sslcore.keylog_drain() -> bytes
;;
;; Every line the keylog callback queued since the last drain, and the queue
;; emptied.  Swaps out the libc buffer under ssl_keylog_mutex so bytes_from_data
;; runs without holding the lock.
;; ============================================================================
KD_BUF   equ 8
KD_LEN   equ 16
KD_OBJ   equ 24
KD_FRAME equ 32             ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ssl_keylog_drain, KD_FRAME
    lea rdi, [rel ssl_keylog_mutex]
    call pthread_mutex_lock wrt ..plt
    mov rax, [rel ssl_keylog]
    mov rcx, [rel ssl_keylog_len]
    mov [rbp - KD_BUF], rax
    mov [rbp - KD_LEN], rcx
    test rcx, rcx
    jz .kd_unlock_empty
    mov qword [rel ssl_keylog], 0
    mov qword [rel ssl_keylog_len], 0
    mov qword [rel ssl_keylog_cap], 0
    lea rdi, [rel ssl_keylog_mutex]
    call pthread_mutex_unlock wrt ..plt

    mov rdi, [rbp - KD_BUF]
    mov rsi, [rbp - KD_LEN]
    call bytes_from_data
    mov [rbp - KD_OBJ], rax
    mov rdi, [rbp - KD_BUF]
    call free wrt ..plt
    mov rax, [rbp - KD_OBJ]
    leave
    ret
.kd_unlock_empty:
    lea rdi, [rel ssl_keylog_mutex]
    call pthread_mutex_unlock wrt ..plt
    xor edi, edi
    call bytes_new
    leave
    ret
END_FUNC ssl_keylog_drain

;; ============================================================================
;; ssl_msg_cb(edi = write_p, esi = version, edx = content_type,
;;            rcx = buf, r8 = len, r9 = ssl, [rbp+16] = arg) -> void
;;
;; OpenSSL TLS message callback (runs with GIL released).  Appends a packed
;; record [ssl(8), write_p(4), version(4), content_type(4), len(4), data(len)]
;; to the libc-allocated queue under ssl_msg_mutex.
;; ============================================================================
MC_WP    equ 8
MC_VER   equ 16
MC_CT    equ 24
MC_BUF   equ 32
MC_LEN   equ 40
MC_SSL   equ 48
MC_NEWC  equ 56
MC_FRAME equ 64             ; + 0 pushes = 64, 16-aligned
SSL_MSG_HDR_SIZE equ 24
DEF_FUNC_LOCAL ssl_msg_cb, MC_FRAME
    mov [rbp - MC_WP], rdi
    mov [rbp - MC_VER], rsi
    mov [rbp - MC_CT], rdx
    mov [rbp - MC_BUF], rcx
    mov [rbp - MC_LEN], r8
    mov [rbp - MC_SSL], r9

    ; Clamp huge lengths (TLS records are <= 64 KiB, guard against overflow).
    cmp r8, 0x01000000
    ja .mc_done

    lea rdi, [rel ssl_msg_mutex]
    call pthread_mutex_lock wrt ..plt

    mov rax, [rbp - MC_LEN]
    mov rcx, [rel ssl_msg_len]
    lea rcx, [rcx + rax + SSL_MSG_HDR_SIZE]
    cmp rcx, [rel ssl_msg_cap]
    jbe .mc_room
    add rcx, rcx
    mov [rbp - MC_NEWC], rcx
    mov rdi, [rel ssl_msg_buf]
    mov rsi, rcx
    call realloc wrt ..plt
    test rax, rax
    jz .mc_unlock
    mov [rel ssl_msg_buf], rax
    mov rcx, [rbp - MC_NEWC]
    mov [rel ssl_msg_cap], rcx
.mc_room:
    mov rdi, [rel ssl_msg_buf]
    add rdi, [rel ssl_msg_len]
    mov rax, [rbp - MC_SSL]
    mov [rdi], rax
    mov eax, [rbp - MC_WP]
    mov [rdi + 8], eax
    mov eax, [rbp - MC_VER]
    mov [rdi + 12], eax
    mov eax, [rbp - MC_CT]
    mov [rdi + 16], eax
    mov eax, [rbp - MC_LEN]
    mov [rdi + 20], eax
    mov rdx, [rbp - MC_LEN]
    test rdx, rdx
    jz .mc_adv
    add rdi, SSL_MSG_HDR_SIZE
    mov rsi, [rbp - MC_BUF]
    call ap_memcpy
.mc_adv:
    mov rax, [rbp - MC_LEN]
    add rax, SSL_MSG_HDR_SIZE
    add [rel ssl_msg_len], rax
.mc_unlock:
    lea rdi, [rel ssl_msg_mutex]
    call pthread_mutex_unlock wrt ..plt
.mc_done:
    leave
    ret
END_FUNC ssl_msg_cb

;; ============================================================================
;; ssl_msg_drop_ptr(rdi = SSL* ptr) -> void
;; Remove any queued message records belonging to a connection being freed.
;; ============================================================================
MDP_SSL   equ 8
MDP_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL ssl_msg_drop_ptr, MDP_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - MDP_SSL], rdi
    lea rdi, [rel ssl_msg_mutex]
    call pthread_mutex_lock wrt ..plt
    mov r12, [rel ssl_msg_buf]
    mov r13, [rel ssl_msg_len]
    test r13, r13
    jz .mdp_unlock
    xor ebx, ebx                ; read offset
    xor ecx, ecx                ; write offset
.mdp_loop:
    cmp rbx, r13
    jae .mdp_finish
    lea rsi, [r12 + rbx]
    mov eax, [rsi + 20]         ; data len
    add rax, SSL_MSG_HDR_SIZE   ; total record size
    mov rdx, [rbp - MDP_SSL]
    cmp [rsi], rdx
    je .mdp_skip
    cmp rcx, rbx
    je .mdp_keep_inplace
    push rax
    push rcx
    lea rdi, [r12 + rcx]
    mov rdx, rax
    extern ap_memmove
    call ap_memmove
    pop rcx
    pop rax
.mdp_keep_inplace:
    add rcx, rax
.mdp_skip:
    add rbx, rax
    jmp .mdp_loop
.mdp_finish:
    mov [rel ssl_msg_len], rcx
.mdp_unlock:
    lea rdi, [rel ssl_msg_mutex]
    call pthread_mutex_unlock wrt ..plt
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ssl_msg_drop_ptr

;; ============================================================================
;; _sslcore.msg_drain(ssl_handle) -> bytes
;; Drain all queued TLS message records for ssl_handle as packed bytes:
;; repeated [u32 write_p, u32 version, u32 content_type, u32 len, data[len]].
;; ============================================================================
MD_SSL   equ 8
MD_OUT   equ 16
MD_OLEN  equ 24
MD_OCAP  equ 32
MD_WOFF  equ 40
MD_OBJ   equ 48
MD_FRAME equ 56             ; + 3 pushes = 80, 16-aligned
DEF_FUNC_LOCAL ssl_msg_drain, MD_FRAME
    push rbx
    push r12
    push r13
    cmp rsi, 1
    jne .md_nargs
    mov rdi, [rdi]
    call ssl_val_handle
    ERR_NULL .md_fail
    mov rax, [rax + SslHandle.ptr]
    mov [rbp - MD_SSL], rax
    mov qword [rbp - MD_OUT], 0
    mov qword [rbp - MD_OLEN], 0
    mov qword [rbp - MD_OCAP], 0
    mov qword [rbp - MD_WOFF], 0

    lea rdi, [rel ssl_msg_mutex]
    call pthread_mutex_lock wrt ..plt
    mov r12, [rel ssl_msg_buf]
    mov r13, [rel ssl_msg_len]
    test r13, r13
    jz .md_unlock_empty

    xor ebx, ebx                ; read offset
.md_loop:
    cmp rbx, r13
    jae .md_done_scan
    lea rsi, [r12 + rbx]
    mov eax, [rsi + 20]         ; data len
    add rax, SSL_MSG_HDR_SIZE   ; full record size (24 + data_len)
    mov rdx, [rbp - MD_SSL]
    cmp [rsi], rdx
    jne .md_keep_other

    ; Match: append (rec_size - 8) bytes starting at rsi + 8 to MD_OUT
    mov rdx, rax
    sub rdx, 8                  ; 16 + data_len
    push rax
    push rdx
    mov rcx, [rbp - MD_OLEN]
    add rcx, rdx
    cmp rcx, [rbp - MD_OCAP]
    jbe .md_out_room
    add rcx, rcx
    cmp rcx, 256
    jae .md_grow
    mov ecx, 256
.md_grow:
    push rcx
    sub rsp, 8
    mov rdi, [rbp - MD_OUT]
    mov rsi, rcx
    call realloc wrt ..plt
    add rsp, 8
    pop rcx
    test rax, rax
    jz .md_oom_pop
    mov [rbp - MD_OUT], rax
    mov [rbp - MD_OCAP], rcx
.md_out_room:
    mov rdi, [rbp - MD_OUT]
    add rdi, [rbp - MD_OLEN]
    lea rsi, [r12 + rbx + 8]
    mov rdx, [rsp]              ; out chunk len
    call ap_memcpy
    pop rdx
    pop rax
    add [rbp - MD_OLEN], rdx
    add rbx, rax
    jmp .md_loop

.md_keep_other:
    mov rcx, [rbp - MD_WOFF]
    cmp rcx, rbx
    je .md_keep_inplace
    push rax
    sub rsp, 8
    lea rdi, [r12 + rcx]
    lea rsi, [r12 + rbx]
    mov rdx, rax
    call ap_memmove
    add rsp, 8
    pop rax
.md_keep_inplace:
    add [rbp - MD_WOFF], rax
    add rbx, rax
    jmp .md_loop

.md_oom_pop:
    add rsp, 16
.md_done_scan:
    mov rax, [rbp - MD_WOFF]
    mov [rel ssl_msg_len], rax
.md_unlock_empty:
    lea rdi, [rel ssl_msg_mutex]
    call pthread_mutex_unlock wrt ..plt

    mov rsi, [rbp - MD_OLEN]
    test rsi, rsi
    jz .md_empty
    mov rdi, [rbp - MD_OUT]
    call bytes_from_data
    mov [rbp - MD_OBJ], rax
    mov rdi, [rbp - MD_OUT]
    call free wrt ..plt
    mov rax, [rbp - MD_OBJ]
    pop r13
    pop r12
    pop rbx
    leave
    ret
.md_empty:
    mov rdi, [rbp - MD_OUT]
    test rdi, rdi
    jz .md_ret_empty
    call free wrt ..plt
.md_ret_empty:
    xor edi, edi
    call bytes_new
    pop r13
    pop r12
    pop rbx
    leave
    ret
.md_nargs:
    SET_EXC exc_TypeError_type, "_sslcore: wrong number of arguments"
.md_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ssl_msg_drain

;; ============================================================================
;; SSLFN pyname, csym, "result", "arguments" -- one row of the engine's table
;;
;; Assembles the SslFn descriptor into .data (contiguous, so the module
;; builder walks them as an array), its name into .rodata, and a two-line
;; trampoline into .text that loads the row and jumps to ssl_call.  The spec
;; is padded to eight bytes; a row with more than seven letters fails to
;; assemble, by the negative `times`.
;; ============================================================================
%macro SSLFN 4
    extern %2
    %defstr SSLFN_NAME %1
section .rodata
%%name: db SSLFN_NAME, 0
section .data
%%desc: dq %2, %%tramp, %%name
%%spec: db %3, %4
    times 8 - ($ - %%spec) db 0
section .text
%%tramp:
    lea rax, [rel %%desc]
    jmp ssl_call
%endmacro

section .data
align 8
ssl_fn_table:
section .text

; --- the library, its errors, its object names ----------------------------
SSLFN OpenSSL_version,          OpenSSL_version,          "s", "i"
SSLFN OpenSSL_version_num,      OpenSSL_version_num,      "l", ""
SSLFN RAND_bytes,               RAND_bytes,               "f", "o"
SSLFN RAND_status,              RAND_status,              "i", ""
SSLFN RAND_seed,                RAND_seed,                "v", "b"
SSLFN ERR_get_error,            ERR_get_error,            "l", ""
SSLFN ERR_peek_last_error,      ERR_peek_last_error,      "l", ""
SSLFN ERR_clear_error,          ERR_clear_error,          "v", ""
SSLFN ERR_reason_error_string,  ERR_reason_error_string,  "s", "i"
SSLFN ERR_lib_error_string,     ERR_lib_error_string,     "s", "i"
SSLFN X509_verify_cert_error_string, X509_verify_cert_error_string, "s", "i"
SSLFN OBJ_txt2nid,              OBJ_txt2nid,              "i", "s"
SSLFN OBJ_sn2nid,               OBJ_sn2nid,               "i", "s"
SSLFN OBJ_nid2sn,               OBJ_nid2sn,               "s", "i"
SSLFN OBJ_nid2ln,               OBJ_nid2ln,               "s", "i"
SSLFN OBJ_nid2obj,              OBJ_nid2obj,              "H", "i"
SSLFN OBJ_obj2txt,              OBJ_obj2txt,              "n", "oHi"
SSLFN OBJ_txt2obj,              OBJ_txt2obj,              "H", "si"
SSLFN OBJ_obj2nid,              OBJ_obj2nid,              "i", "H"
SSLFN ASN1_OBJECT_free,         ASN1_OBJECT_free,         "v", "H"
SSLFN X509_get_default_cert_file_env, X509_get_default_cert_file_env, "s", ""
SSLFN X509_get_default_cert_file, X509_get_default_cert_file, "s", ""
SSLFN X509_get_default_cert_dir_env, X509_get_default_cert_dir_env, "s", ""
SSLFN X509_get_default_cert_dir, X509_get_default_cert_dir, "s", ""

; --- the context ----------------------------------------------------------
SSLFN SSL_CTX_new,              SSL_CTX_new,              "C", "M"
SSLFN SSL_CTX_get_options,      SSL_CTX_get_options,      "l", "H"
SSLFN SSL_CTX_set_options,      SSL_CTX_set_options,      "l", "Hi"
SSLFN SSL_CTX_clear_options,    SSL_CTX_clear_options,    "l", "Hi"
SSLFN SSL_CTX_ctrl,             SSL_CTX_ctrl,             "l", "Hiiz"
SSLFN SSL_CTX_ctrl_ptr,         SSL_CTX_ctrl,             "l", "HiiH"
SSLFN SSL_CTX_set_verify,       SSL_CTX_set_verify,       "v", "HiF"
SSLFN SSL_CTX_get_verify_mode,  SSL_CTX_get_verify_mode,  "i", "H"
SSLFN SSL_CTX_set_cipher_list,  SSL_CTX_set_cipher_list,  "i", "Hs"
SSLFN SSL_CTX_set_ciphersuites, SSL_CTX_set_ciphersuites, "i", "Hs"
SSLFN SSL_CTX_get_ciphers,      SSL_CTX_get_ciphers,      "H", "H"
SSLFN SSL_CTX_load_verify_locations, SSL_CTX_load_verify_locations, "i", "Hzz"
SSLFN SSL_CTX_set_default_verify_paths, SSL_CTX_set_default_verify_paths, "i", "H"
SSLFN SSL_CTX_use_certificate_chain_file, SSL_CTX_use_certificate_chain_file, "i", "Hs"
SSLFN SSL_CTX_use_PrivateKey_file, SSL_CTX_use_PrivateKey_file, "i", "Hsi"
SSLFN SSL_CTX_check_private_key, SSL_CTX_check_private_key, "i", "H"
SSLFN SSL_CTX_set_default_passwd_cb, SSL_CTX_set_default_passwd_cb, "v", "HF"
SSLFN SSL_CTX_set_alpn_protos,  SSL_CTX_set_alpn_protos,  "i", "Hb"
SSLFN SSL_CTX_set_client_hello_cb, SSL_CTX_set_client_hello_cb, "v", "HFz"
SSLFN SSL_CTX_set_keylog_callback, SSL_CTX_set_keylog_callback, "v", "HF"
SSLFN SSL_CTX_set_msg_callback, SSL_CTX_set_msg_callback, "v", "HF"
SSLFN SSL_set_msg_callback,     SSL_set_msg_callback,     "v", "HF"
SSLFN SSL_CTX_set_num_tickets,  SSL_CTX_set_num_tickets,  "i", "Hi"
SSLFN SSL_CTX_get_num_tickets,  SSL_CTX_get_num_tickets,  "l", "H"
SSLFN SSL_CTX_get_security_level, SSL_CTX_get_security_level, "i", "H"
SSLFN SSL_CTX_set_post_handshake_auth, SSL_CTX_set_post_handshake_auth, "v", "Hi"
SSLFN SSL_CTX_set_session_id_context, SSL_CTX_set_session_id_context, "i", "Hb"
SSLFN X509_VERIFY_PARAM_get_flags, X509_VERIFY_PARAM_get_flags, "l", "P"
SSLFN X509_VERIFY_PARAM_set_flags, X509_VERIFY_PARAM_set_flags, "i", "Pi"
SSLFN X509_VERIFY_PARAM_clear_flags, X509_VERIFY_PARAM_clear_flags, "i", "Pi"
SSLFN X509_VERIFY_PARAM_set_hostflags, X509_VERIFY_PARAM_set_hostflags, "v", "Pi"
SSLFN X509_STORE_add_cert,      X509_STORE_add_cert,      "i", "TH"
SSLFN X509_STORE_get0_objects,  X509_STORE_get0_objects,  "H", "T"
SSLFN X509_OBJECT_get_type,     X509_OBJECT_get_type,     "i", "H"
SSLFN X509_OBJECT_get0_X509,    X509_OBJECT_get0_X509,    "H", "H"
SSLFN OPENSSL_sk_num,           OPENSSL_sk_num,           "i", "H"
SSLFN OPENSSL_sk_value,         OPENSSL_sk_value,         "H", "Hi"
SSLFN d2i_X509,                 d2i_X509,                 "X", "zr"
SSLFN BIO_new_mem_buf,          BIO_new_mem_buf,          "B", "b"
SSLFN PEM_read_bio_X509,        PEM_read_bio_X509,        "X", "HzFz"
SSLFN d2i_X509_bio,             d2i_X509_bio,             "X", "Hz"
SSLFN X509_check_ca,            X509_check_ca,            "i", "H"
SSLFN i2d_X509,                 i2d_X509,                 "A", "Hq"
SSLFN BIO_new_file,             BIO_new_file,             "B", "ss"
SSLFN PEM_read_bio_DHparams,    PEM_read_bio_DHparams,    "H", "Hzzz"
SSLFN DH_free,                  DH_free,                  "v", "H"

; --- the connection -------------------------------------------------------
SSLFN SSL_new,                  SSL_new,                  "S", "H"
SSLFN SSL_set_fd,               SSL_set_fd,               "i", "Hi"
SSLFN SSL_set_bio,              SSL_set_bio,              "v", "HHH"
SSLFN BIO_up_ref,               BIO_up_ref,               "i", "H"
SSLFN SSL_set_connect_state,    SSL_set_connect_state,    "v", "H"
SSLFN SSL_set_accept_state,     SSL_set_accept_state,     "v", "H"
SSLFN SSL_ctrl,                 SSL_ctrl,                 "l", "Hiiz"
SSLFN X509_VERIFY_PARAM_set1_host, X509_VERIFY_PARAM_set1_host, "i", "Rb"
SSLFN X509_VERIFY_PARAM_set1_ip, X509_VERIFY_PARAM_set1_ip, "i", "Rb"
SSLFN SSL_do_handshake,         SSL_do_handshake,         "i", "H"
SSLFN SSL_read,                 SSL_read,                 "n", "Ho"
SSLFN SSL_write,                SSL_write,                "i", "Hb"
SSLFN SSL_pending,              SSL_pending,              "i", "H"
SSLFN SSL_shutdown,             SSL_shutdown,             "i", "H"
SSLFN SSL_get_shutdown,         SSL_get_shutdown,         "i", "H"
SSLFN SSL_set_shutdown,         SSL_set_shutdown,         "v", "Hi"
SSLFN SSL_get_error,            SSL_get_error,            "i", "Hi"
SSLFN SSL_get_verify_result,    SSL_get_verify_result,    "l", "H"
SSLFN SSL_get_version,          SSL_get_version,          "s", "H"
SSLFN SSL_get_current_cipher,   SSL_get_current_cipher,   "H", "H"
SSLFN SSL_get_ciphers,          SSL_get_ciphers,          "H", "H"
SSLFN SSL_get_client_ciphers,   SSL_get_client_ciphers,   "H", "H"
SSLFN SSL_get0_alpn_selected,   SSL_get0_alpn_selected,   "Q", "Hqn"
SSLFN SSL_get_finished,         SSL_get_finished,         "n", "Ho"
SSLFN SSL_get_peer_finished,    SSL_get_peer_finished,    "n", "Ho"
SSLFN SSL_session_reused,       SSL_session_reused,       "i", "H"
SSLFN SSL_get1_session,         SSL_get1_session,         "E", "H"
SSLFN SSL_set_session,          SSL_set_session,          "i", "HH"
SSLFN SSL_get1_peer_certificate, SSL_get1_peer_certificate, "X", "H"
SSLFN SSL_get_peer_cert_chain,  SSL_get_peer_cert_chain,  "H", "H"
SSLFN SSL_get0_verified_chain,  SSL_get0_verified_chain,  "H", "H"
SSLFN SSL_verify_client_post_handshake, SSL_verify_client_post_handshake, "i", "H"
SSLFN SSL_get_verify_mode,      SSL_get_verify_mode,      "i", "H"
SSLFN SSL_set_verify,           SSL_set_verify,           "v", "HiF"
SSLFN SSL_set_post_handshake_auth, SSL_set_post_handshake_auth, "v", "Hi"
SSLFN SSL_set_SSL_CTX,          SSL_set_SSL_CTX,          "H", "HH"
SSLFN SSL_set_ex_data,          SSL_set_ex_data,          "i", "Hii"
SSLFN SSL_client_hello_get0_ext, SSL_client_hello_get0_ext, "Q", "Hiqn"
SSLFN SSL_get_servername,       SSL_get_servername,       "s", "Hi"
SSLFN SSL_is_init_finished,     SSL_is_init_finished,     "i", "H"
SSLFN SSL_get_current_compression, SSL_get_current_compression, "H", "H"
SSLFN SSL_COMP_get_name,        SSL_COMP_get_name,        "s", "H"

; --- ciphers and sessions -------------------------------------------------
SSLFN SSL_CIPHER_get_name,      SSL_CIPHER_get_name,      "s", "H"
SSLFN SSL_CIPHER_get_version,   SSL_CIPHER_get_version,   "s", "H"
SSLFN SSL_CIPHER_get_bits,      SSL_CIPHER_get_bits,      "i", "Hz"
SSLFN SSL_CIPHER_get_alg_bits,  SSL_CIPHER_get_bits,      "N", "Hn"
SSLFN SSL_CIPHER_get_id,        SSL_CIPHER_get_id,        "l", "H"
SSLFN SSL_CIPHER_is_aead,       SSL_CIPHER_is_aead,       "i", "H"
SSLFN SSL_CIPHER_get_cipher_nid, SSL_CIPHER_get_cipher_nid, "i", "H"
SSLFN SSL_CIPHER_get_digest_nid, SSL_CIPHER_get_digest_nid, "i", "H"
SSLFN SSL_CIPHER_get_kx_nid,    SSL_CIPHER_get_kx_nid,    "i", "H"
SSLFN SSL_CIPHER_get_auth_nid,  SSL_CIPHER_get_auth_nid,  "i", "H"
SSLFN SSL_CIPHER_description,   SSL_CIPHER_description,   "z", "Ho"
SSLFN SSL_SESSION_get_id,       SSL_SESSION_get_id,       "L", "Hn"
SSLFN SSL_SESSION_get_time,     SSL_SESSION_get_time,     "l", "H"
SSLFN SSL_SESSION_get_timeout,  SSL_SESSION_get_timeout,  "l", "H"
SSLFN SSL_SESSION_get_ticket_lifetime_hint, SSL_SESSION_get_ticket_lifetime_hint, "l", "H"
SSLFN SSL_SESSION_has_ticket,   SSL_SESSION_has_ticket,   "i", "H"

; --- memory BIOs ----------------------------------------------------------
SSLFN BIO_new,                  BIO_new,                  "B", "M"
SSLFN BIO_write,                BIO_write,                "i", "Hb"
SSLFN BIO_read,                 BIO_read,                 "n", "Ho"
SSLFN BIO_ctrl_pending,         BIO_ctrl_pending,         "l", "H"
SSLFN BIO_ctrl,                 BIO_ctrl,                 "l", "Hiiz"
SSLFN BIO_clear_flags,          BIO_clear_flags,          "v", "Hi"

section .data
ssl_fn_table_end:
section .text

;; ============================================================================
;; ssl_module_create() -> PyObject*
;;
;; Every row of the table, then the five functions that are not rows.
;; ============================================================================
SM_FRAME equ 8              ; + 3 pushes = 32, 16-aligned
DEF_FUNC ssl_module_create, SM_FRAME
    push rbx
    push r12
    push r13

    call dict_new
    mov r12, rax                ; MODULE_ADD_FUNC reads the dict from r12

    lea rbx, [rel ssl_fn_table]
.sm_row:
    lea rax, [rel ssl_fn_table_end]
    cmp rbx, rax
    jae .sm_rows_done
    mov rdi, [rbx + SslFn.tramp]
    mov rsi, [rbx + SslFn.name]
    call builtin_func_new
    mov r13, rax
    mov rdi, [rbx + SslFn.name]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, r12
    mov rsi, rax
    mov rdx, r13
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, r13
    call obj_decref
    add rbx, SslFn_size
    jmp .sm_row
.sm_rows_done:

    MODULE_ADD_FUNC ssl_errno,           sn_errno
    MODULE_ADD_FUNC ssl_free,            sn_free
    MODULE_ADD_FUNC ssl_set_password,    sn_set_password
    MODULE_ADD_FUNC ssl_set_alpn_server, sn_set_alpn
    MODULE_ADD_FUNC ssl_keylog_drain,    sn_keylog_drain
    MODULE_ADD_FUNC ssl_msg_drain,       sn_msg_drain

    lea rdi, [rel ssl_modname]
    call str_from_cstr_heap
    mov rbx, rax
    mov rdi, rbx
    mov rsi, r12
    call module_new
    mov r13, rax
    mov rdi, rbx
    call obj_decref             ; module_new took its own
    mov rdi, r12
    call obj_decref
    mov rax, r13

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ssl_module_create
