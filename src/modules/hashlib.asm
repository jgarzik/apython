; hashlib.asm - the _hashlib module: OpenSSL's digests, HMAC, PBKDF2 and scrypt.
;
; CPython's Modules/_hashopenssl.c.  The HASH, HASHXOF and HMAC objects each
; hold one OpenSSL context and nothing else that OpenSSL can answer: the name,
; the sizes and the kind are asked of the EVP_MD in it.  hashlib.py and
; hmac.py use this module for everything it has, and fall back to lib/_md5.py
; and its neighbours.
;
; A context is not safe to use from two threads, so each object has a lock.
; It is a futex word of its own rather than OBJ_LOCK: a large update detaches
; from the interpreter while it holds the lock, and whoever waits for it waits
; detached too (hc_lock).

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "attach.inc"
%include "sync.inc"
%include "methodinit.inc"
%include "clinic.inc"

extern ap_free
extern ap_malloc
extern ap_strcmp
extern bool_false
extern bool_true
extern bytes_from_data
extern bytes_method_hex
extern bytes_new
extern bytes_type
extern clinic_bind
extern core_publish
extern core_publish_str
extern dict_add_builtin_func
extern dict_add_getset
extern dict_get
extern dict_new
extern dict_set
extern exc_BufferError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern frozenset_type
extern mappingproxy_new
extern mem_fits
extern module_new
extern none_singleton
extern obj_as_c_long
extern obj_as_index
extern obj_decref
extern obj_is_true
extern operator_compare_digest
extern PyBuffer_Release
extern PyObject_CheckBuffer
extern PyObject_GetBuffer
extern rt_mutex_lock
extern rt_mutex_unlock
extern set_add
extern set_new_of_type
extern str_from_cstr_heap
extern str_vformat
extern tuple_new
extern type_from_parts
extern type_stamp_methods
extern type_type
extern value_type

extern ERR_clear_error
extern ERR_lib_error_string
extern ERR_peek_last_error
extern ERR_reason_error_string
extern EVP_DigestFinalXOF
extern EVP_DigestFinal_ex
extern EVP_DigestInit_ex
extern EVP_DigestUpdate
extern EVP_MD_CTX_copy_ex
extern EVP_MD_CTX_free
extern EVP_MD_CTX_get0_md
extern EVP_MD_CTX_new
extern EVP_MD_do_all_provided
extern EVP_MD_fetch
extern EVP_MD_free
extern EVP_MD_get_block_size
extern EVP_MD_get_flags
extern EVP_MD_get_size
extern EVP_MD_get_type
extern EVP_MD_up_ref
extern EVP_PBE_scrypt
extern EVP_default_properties_is_fips_enabled
extern HMAC
extern HMAC_CTX_copy
extern HMAC_CTX_free
extern HMAC_CTX_get_md
extern HMAC_CTX_new
extern HMAC_Final
extern HMAC_Init_ex
extern HMAC_Update
extern OBJ_nid2ln
extern OBJ_nid2sn
extern PKCS5_PBKDF2_HMAC

EVP_MD_FLAG_XOF equ 0x0002      ; openssl/evp.h: shake, not a fixed width
EVP_MAX_MD_SIZE equ 64
INT_MAX         equ 0x7fffffff
HC_DETACH_FROM  equ 2048        ; hashing this much is worth letting others run

struc PyHashObject              ; HASH, HASHXOF and HMAC
    OB_HEAD
    .ctx:   resq 1              ; EVP_MD_CTX*, or an HMAC's HMAC_CTX*
    .lock:  resq 1              ; the futex word hc_lock takes
endstruc

; A digest hashlib has a name of its own for.  Any other is OpenSSL's to name.
struc HcDigest
    .name:  resq 1              ; hashlib's name, C string
    .alias: resq 1              ; another name it answers to, or 0
    .ossl:  resq 1              ; what EVP_MD_fetch knows it as
    .nid:   resq 1
    .md:    resq 1              ; the fetched EVP_MD*, kept for good, or 0
endstruc

%macro HC_DIGEST 5              ; label, name, alias or 0, OpenSSL name, NID
hc_d_%1:
    dq %%name
%ifidn %3, 0
    dq 0
%else
    dq %%alias
%endif
    dq %%ossl, %5, 0
[section .rodata]
%%name: db %2, 0
%ifnidn %3, 0
%%alias: db %3, 0
%endif
%%ossl: db %4, 0
__?SECT?__
%endmacro

section .data
align 8
hc_digests:
    HC_DIGEST md5,        "md5",        "MD5",        "MD5",         4
    HC_DIGEST sha1,       "sha1",       "SHA1",       "SHA1",        64
    HC_DIGEST sha224,     "sha224",     "SHA224",     "SHA2-224",    675
    HC_DIGEST sha256,     "sha256",     "SHA256",     "SHA2-256",    672
    HC_DIGEST sha384,     "sha384",     "SHA384",     "SHA2-384",    673
    HC_DIGEST sha512,     "sha512",     "SHA512",     "SHA2-512",    674
    HC_DIGEST sha512_224, "sha512_224", "SHA512_224", "SHA2-512/224", 1094
    HC_DIGEST sha512_256, "sha512_256", "SHA512_256", "SHA2-512/256", 1095
    HC_DIGEST sha3_224,   "sha3_224",   0,            "SHA3-224",    1096
    HC_DIGEST sha3_256,   "sha3_256",   0,            "SHA3-256",    1097
    HC_DIGEST sha3_384,   "sha3_384",   0,            "SHA3-384",    1098
    HC_DIGEST sha3_512,   "sha3_512",   0,            "SHA3-512",    1099
    HC_DIGEST shake_128,  "shake_128",  0,            "SHAKE-128",   1100
    HC_DIGEST shake_256,  "shake_256",  0,            "SHAKE-256",   1101
    HC_DIGEST blake2b,    "blake2b",    "blake2b512", "BLAKE2B-512", 1056
    HC_DIGEST blake2s,    "blake2s",    "blake2s256", "BLAKE2S-256", 1057
hc_digests_end:

section .bss
alignb 8
hc_unsupported_type: resq 1     ; UnsupportedDigestmodError
hc_constructors:     resq 1     ; dict: openssl_<name> -> name

section .rodata
CLINIC_SPEC hc_spec_new, "new", 0, 1, 2, 2, "name", "string", "usedforsecurity"
CLINIC_SPEC hc_spec_xof_digest, "digest", 0, 1, 1, 1, "length"
CLINIC_SPEC hc_spec_xof_hexdigest, "hexdigest", 0, 1, 1, 1, "length"
CLINIC_SPEC hc_spec_hmac_update, "update", 0, 1, 1, 1, "msg"
CLINIC_SPEC hc_spec_hmac_new, "hmac_new", 0, 1, 3, 3, "key", "msg", "digestmod"
CLINIC_SPEC hc_spec_hmac_digest, "hmac_digest", 0, 3, 3, 3, "key", "msg", "digest"
CLINIC_SPEC hc_spec_pbkdf2, "pbkdf2_hmac", 0, 4, 5, 5, "hash_name", "password", "salt", "iterations", "dklen"
CLINIC_SPEC hc_spec_scrypt, "scrypt", 0, 1, 1, 1, "password", "salt", "n", "r", "p", "maxmem", "dklen"

section .text

; Register-relative libcrypto calls read better with one name for the form.
%macro SSL_CALL 1
    call %1 wrt ..plt
%endmacro

;; ============================================================================
;; hc_ssl_error(rdi = exception type, rsi = fallback format, rdx = its
;;   argument) -> rax = 0, with what OpenSSL last complained of raised as that
;;   type, or the fallback when it did not say
;; ============================================================================
HSE_TYPE  equ 8
HSE_FMT   equ 16
HSE_ARG   equ 24
HSE_CODE  equ 32
HSE_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL hc_ssl_error, HSE_FRAME
    push rbx
    mov [rbp - HSE_TYPE], rdi
    mov [rbp - HSE_FMT], rsi
    mov [rbp - HSE_ARG], rdx
    SSL_CALL ERR_peek_last_error
    test rax, rax
    jz .fallback
    mov [rbp - HSE_CODE], rax
    SSL_CALL ERR_clear_error
    mov rdi, [rbp - HSE_CODE]
    SSL_CALL ERR_lib_error_string
    mov rbx, rax
    mov rdi, [rbp - HSE_CODE]
    SSL_CALL ERR_reason_error_string
    mov rdi, [rbp - HSE_TYPE]
    test rbx, rbx
    jz .no_library
    CSTRING rsi, "[%s] %s"
    mov rdx, rbx
    mov rcx, rax
    jmp .raise
.no_library:
    CSTRING rsi, "%s"
    mov rdx, rax
    jmp .raise
.fallback:
    mov rdi, [rbp - HSE_TYPE]
    mov rsi, [rbp - HSE_FMT]
    mov rdx, [rbp - HSE_ARG]
.raise:
    call exc_format
    pop rbx
    leave
    ret
END_FUNC hc_ssl_error

;; ============================================================================
;; hc_failed() -> rax = 0, with a ValueError for what OpenSSL refused
;; ============================================================================
DEF_FUNC_BARE_LOCAL hc_failed
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "no reason supplied"
    xor edx, edx
    jmp hc_ssl_error
END_FUNC hc_failed

;; ============================================================================
;; hc_view(rdi = a Value, rsi = Py_buffer*) -> rax = 0, with the view filled
;; Fails: -1
;;
;; What goes into a digest.  hc_view_release undoes it.
;; ============================================================================
HCV_OBJ   equ 8
HCV_VIEW  equ 16
HCV_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hc_view, HCV_FRAME
    mov [rbp - HCV_OBJ], rdi
    mov [rbp - HCV_VIEW], rsi
    call value_type
    IS_TYPE rax, bytes_type
    jne .other
    mov rdi, [rbp - HCV_OBJ]
    mov rsi, [rbp - HCV_VIEW]
    mov qword [rsi + Py_buffer.obj], 0      ; the argument array holds it
    mov rax, [rdi + PyBytesObject.ob_size]
    mov [rsi + Py_buffer.len], rax
    lea rax, [rdi + PyBytesObject.data]
    mov [rsi + Py_buffer.buf], rax
    xor eax, eax
    leave
    ret
.other:
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .is_str
    mov rdi, [rbp - HCV_OBJ]
    call PyObject_CheckBuffer
    test eax, eax
    jz .no_buffer
    mov rdi, [rbp - HCV_OBJ]
    mov rsi, [rbp - HCV_VIEW]
    mov edx, PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: its -1 is looked at below
    test eax, eax
    js .fail
    mov rdi, [rbp - HCV_VIEW]
    cmp dword [rdi + Py_buffer.ndim], 1
    ja .many_dimensions
    xor eax, eax
    leave
    ret
.many_dimensions:
    call PyBuffer_Release
    FAIL exc_BufferError_type, "Buffer must be single dimension", .fail
.is_str:
    FAIL exc_TypeError_type, "Strings must be encoded before hashing", .fail
.no_buffer:
    FAIL exc_TypeError_type, "object supporting the buffer API required", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC hc_view

;; ============================================================================
;; hc_view_arg(rdi = a Value, rsi = Py_buffer*, rdx = what to call it when it
;;   does not fit an int, C string) -> rax = 0, with the view filled
;; Fails: -1
;;
;; A Py_buffer parameter: the message is the buffer protocol's own.
;; ============================================================================
HVA_VIEW  equ 8
HVA_NAME  equ 16
HVA_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hc_view_arg, HVA_FRAME
    mov [rbp - HVA_VIEW], rsi
    mov [rbp - HVA_NAME], rdx
    mov edx, PyBUF_SIMPLE
    call PyObject_GetBuffer     ; err: its -1 is looked at below
    test eax, eax
    js .fail
    mov rdi, [rbp - HVA_VIEW]
    cmp qword [rdi + Py_buffer.len], INT_MAX
    ja .too_long
    xor eax, eax
    leave
    ret
.too_long:
    call PyBuffer_Release
    lea rdi, [rel exc_OverflowError_type]
    CSTRING rsi, "%s is too long."
    mov rdx, [rbp - HVA_NAME]
    call exc_format
.fail:
    mov rax, -1
    leave
    ret
END_FUNC hc_view_arg

;; ============================================================================
;; hc_view_release(rdi = Py_buffer*) -> nothing; one with no exporter is nothing
;;   to release
;; ============================================================================
DEF_FUNC_BARE_LOCAL hc_view_release
    cmp qword [rdi + Py_buffer.obj], 0
    jne PyBuffer_Release
    ret
END_FUNC hc_view_release

;; ============================================================================
;; hc_lock(rdi = PyHashObject*) -> nothing
;;
;; Whoever holds it may be detached and hashing for a long time, so a thread
;; that has to wait detaches first.
;; ============================================================================
HCL_OBJ   equ 8
HCL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hc_lock, HCL_FRAME
%ifndef HELGRIND
    xor eax, eax
    mov edx, 1
    lock cmpxchg [rdi + PyHashObject.lock], edx
    jnz .wait
    leave
    ret
.wait:
%endif
    mov [rbp - HCL_OBJ], rdi
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - HCL_OBJ]
    add rdi, PyHashObject.lock
    call rt_mutex_lock
    ALLOW_THREADS_END
    leave
    ret
END_FUNC hc_lock

;; ============================================================================
;; hc_unlock(rdi = PyHashObject*) -> nothing
;; ============================================================================
DEF_FUNC_BARE_LOCAL hc_unlock
    add rdi, PyHashObject.lock
    jmp rt_mutex_unlock
END_FUNC hc_unlock

;; ============================================================================
;; hc_digest_row(rdi = a digest's name, C string) -> rax = HcDigest*, or 0
;; ============================================================================
DEF_FUNC_LOCAL hc_digest_row
    push rbx
    push r12
    mov r12, rdi
    lea rbx, [rel hc_digests]
.row:
    CMP_SYM rbx, hc_digests_end
    jae .none
    mov rdi, r12
    mov rsi, [rbx + HcDigest.name]
    call ap_strcmp
    test eax, eax
    jz .found
    mov rsi, [rbx + HcDigest.alias]
    test rsi, rsi
    jz .next
    mov rdi, r12
    call ap_strcmp
    test eax, eax
    jz .found
.next:
    add rbx, HcDigest_size
    jmp .row
.none:
    xor ebx, ebx
.found:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_digest_row

;; ============================================================================
;; hc_fetch(rdi = HcDigest*, or 0, rsi = the name asked for) -> rax = EVP_MD*,
;;   a reference of the caller's
;; Fails: 0, with UnsupportedDigestmodError
;; ============================================================================
HCF_NAME  equ 8
HCF_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL hc_fetch, HCF_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - HCF_NAME], rsi
    test rdi, rdi
    jz .by_name
    mov rax, [rbx + HcDigest.md]
    test rax, rax
    jnz .share
    mov rsi, [rbx + HcDigest.ossl]
.by_name:
    xor edi, edi
    xor edx, edx
    SSL_CALL EVP_MD_fetch
    test rax, rax
    jz .unsupported
    test rbx, rbx
    jz .out
    ; Keep it.  Another thread may have done so first: use that one then.
    mov rcx, rax
    xor eax, eax
    lock cmpxchg [rbx + HcDigest.md], rcx
    jz .kept
    mov rdi, rcx
    SSL_CALL EVP_MD_free
.kept:
    mov rax, [rbx + HcDigest.md]
.share:
    mov rbx, rax
    mov rdi, rax
    SSL_CALL EVP_MD_up_ref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.unsupported:
    mov rdi, [rel hc_unsupported_type]
    CSTRING rsi, "unsupported hash type %s"
    mov rdx, [rbp - HCF_NAME]
    call hc_ssl_error
    pop rbx
    leave
    ret
END_FUNC hc_fetch

;; ============================================================================
;; hc_name_chars(rdi = a Value that should be a str, rsi = the format of the
;;   refusal, with one %T) -> rax = its characters, C string
;; Fails: 0
;; ============================================================================
HNC_VAL   equ 8
HNC_MSG   equ 16
HNC_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hc_name_chars, HNC_FRAME
    mov [rbp - HNC_VAL], rdi
    mov [rbp - HNC_MSG], rsi
    call value_type
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .not_str
    mov rdi, [rbp - HNC_VAL]
    mov rcx, [rdi + PyStrObject.ob_size]
    lea rax, [rdi + PyStrObject.data]
    xor edx, edx
.scan:
    cmp rdx, rcx
    jae .out
    cmp byte [rax + rdx], 0
    je .has_nul
    inc rdx
    jmp .scan
.has_nul:
    FAIL exc_ValueError_type, "embedded null character", .fail
.not_str:
    lea rdi, [rel exc_TypeError_type]
    mov rsi, [rbp - HNC_MSG]
    mov rdx, [rbp - HNC_VAL]
    call exc_format
.fail:
    xor eax, eax
.out:
    leave
    ret
END_FUNC hc_name_chars

;; ============================================================================
;; hc_md_chars(rdi = EVP_MD*) -> rax = hashlib's name for it, C string, or 0
;;   for one OpenSSL has no name for either
;; ============================================================================
DEF_FUNC_LOCAL hc_md_chars, 8   ; + 1 push = 16, 16-aligned
    push rbx
    SSL_CALL EVP_MD_get_type
    movsxd rbx, eax
    lea rcx, [rel hc_digests]
.row:
    CMP_SYM rcx, hc_digests_end
    jae .openssl
    cmp [rcx + HcDigest.nid], rbx
    je .found
    add rcx, HcDigest_size
    jmp .row
.found:
    mov rax, [rcx + HcDigest.name]
    jmp .out
.openssl:
    xor eax, eax
    test ebx, ebx
    jz .out                     ; NID_undef
    mov edi, ebx
    SSL_CALL OBJ_nid2ln
    test rax, rax
    jnz .out
    mov edi, ebx
    SSL_CALL OBJ_nid2sn
.out:
    pop rbx
    leave
    ret
END_FUNC hc_md_chars

;; ============================================================================
;; hc_object_new(rdi = HASH, HASHXOF or HMAC) -> rax = one with a new context
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL hc_object_new, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov edi, PyHashObject_size
    call ap_malloc
    xchg rbx, rax
    INIT_OBJ_RC rbx
    mov [rbx + PyObject.ob_type], rax
    mov qword [rbx + PyHashObject.lock], 0
    CMP_SYM rax, hc_hmac_type
    je .hmac
    SSL_CALL EVP_MD_CTX_new
    jmp .have
.hmac:
    SSL_CALL HMAC_CTX_new
.have:
    mov [rbx + PyHashObject.ctx], rax
    test rax, rax
    jz .none
    mov rax, rbx
    pop rbx
    leave
    ret
.none:
    mov rdi, rbx
    call obj_decref
    call hc_failed
    pop rbx
    leave
    ret
END_FUNC hc_object_new

;; ============================================================================
;; hc_dealloc(rdi = a HASH or HASHXOF) -> nothing
;; ============================================================================
DEF_FUNC_LOCAL hc_dealloc, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rdi + PyHashObject.ctx]
    SSL_CALL EVP_MD_CTX_free    ; takes a null, and so does HMAC_CTX_free
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC hc_dealloc

;; ============================================================================
;; hc_hmac_dealloc(rdi = an HMAC) -> nothing
;; ============================================================================
DEF_FUNC_LOCAL hc_hmac_dealloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rdi + PyHashObject.ctx]
    SSL_CALL HMAC_CTX_free
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC hc_hmac_dealloc

;; ============================================================================
;; hc_feed(rdi = PyHashObject*, rsi = data Value) -> rax = 0
;; Fails: -1
;; ============================================================================
HFD_VIEW  equ Py_buffer_size
HFD_FRAME equ Py_buffer_size + 16   ; + 2 pushes = 128, 16-aligned
DEF_FUNC_LOCAL hc_feed, HFD_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov rdi, rsi
    lea rsi, [rbp - HFD_VIEW]
    call hc_view
    ERR_M1 .fail
    mov rdi, rbx
    call hc_lock
    cmp qword [rbp - HFD_VIEW + Py_buffer.len], HC_DETACH_FROM
    jb .hash
    ALLOW_THREADS_BEGIN
.hash:
    mov rdi, [rbx + PyHashObject.ctx]
    mov rsi, [rbp - HFD_VIEW + Py_buffer.buf]
    mov rdx, [rbp - HFD_VIEW + Py_buffer.len]
    mov rax, [rbx + PyObject.ob_type]
    CMP_SYM rax, hc_hmac_type
    je .hmac
    mov eax, 1
    test rdx, rdx
    jz .hashed
    SSL_CALL EVP_DigestUpdate
    jmp .hashed
.hmac:
    SSL_CALL HMAC_Update
.hashed:
    mov r12d, eax
    cmp qword [rbp - HFD_VIEW + Py_buffer.len], HC_DETACH_FROM
    jb .attached
    ALLOW_THREADS_END
.attached:
    mov rdi, rbx
    call hc_unlock
    lea rdi, [rbp - HFD_VIEW]
    call hc_view_release
    test r12d, r12d
    jz .refused
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.refused:
    call hc_failed
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_feed

;; ============================================================================
;; hc_from_md(rdi = HcDigest*, or 0, rsi = the name asked for, rdx = data
;;   Value, or 0 for none) -> rax = a HASH or HASHXOF
;; Fails: 0
;; ============================================================================
HFM_ROW   equ 8
HFM_NAME  equ 16
HFM_MD    equ 24
HFM_VIEW  equ 24 + Py_buffer_size
HFM_FRAME equ 24 + Py_buffer_size   ; + 1 push = 128, 16-aligned
DEF_FUNC_LOCAL hc_from_md, HFM_FRAME
    push rbx
    mov [rbp - HFM_ROW], rdi
    mov [rbp - HFM_NAME], rsi
    mov qword [rbp - HFM_VIEW + Py_buffer.obj], 0
    mov qword [rbp - HFM_VIEW + Py_buffer.len], 0
    test rdx, rdx
    jz .no_data
    mov rdi, rdx
    lea rsi, [rbp - HFM_VIEW]
    call hc_view
    ERR_M1 .refused
.no_data:
    mov rdi, [rbp - HFM_ROW]
    mov rsi, [rbp - HFM_NAME]
    call hc_fetch
    ERR_NULL .no_digest
    mov [rbp - HFM_MD], rax

    mov rdi, rax
    SSL_CALL EVP_MD_get_flags
    lea rdi, [rel hc_hash_type]
    lea rcx, [rel hc_xof_type]
    test eax, EVP_MD_FLAG_XOF
    cmovnz rdi, rcx
    call hc_object_new
    mov rbx, rax
    ERR_NULL .release
    mov rdi, [rbx + PyHashObject.ctx]
    mov rsi, [rbp - HFM_MD]
    xor edx, edx
    SSL_CALL EVP_DigestInit_ex
    test eax, eax
    jz .failed

    ; Nobody else has the object yet, so there is nothing to lock.
    mov rcx, [rbp - HFM_VIEW + Py_buffer.len]
    test rcx, rcx
    jz .release
    cmp rcx, HC_DETACH_FROM
    jb .hash
    ALLOW_THREADS_BEGIN
.hash:
    mov rdi, [rbx + PyHashObject.ctx]
    mov rsi, [rbp - HFM_VIEW + Py_buffer.buf]
    mov rdx, [rbp - HFM_VIEW + Py_buffer.len]
    SSL_CALL EVP_DigestUpdate
    cmp qword [rbp - HFM_VIEW + Py_buffer.len], HC_DETACH_FROM
    jb .attached
    ALLOW_THREADS_END
.attached:
    test eax, eax
    jnz .release
.failed:
    mov rdi, rbx
    call obj_decref
    xor ebx, ebx
    call hc_failed
.release:
    mov rdi, [rbp - HFM_MD]
    SSL_CALL EVP_MD_free
    jmp .release_view
.no_digest:
    xor ebx, ebx
.release_view:
    lea rdi, [rbp - HFM_VIEW]
    call hc_view_release
    mov rax, rbx
    pop rbx
    leave
    ret
.refused:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC hc_from_md

;; ============================================================================
;; hc_new(rdi = args, rsi = nargs) -> rax = new(name, string=b'', *,
;;   usedforsecurity=True)
;; Fails: 0
;; ============================================================================
HCN_NAME   equ 24               ; three slots, in the spec's order
HCN_STRING equ 16
HCN_SECURE equ 8
HCN_CHARS  equ 32
HCN_FRAME  equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hc_new, HCN_FRAME
    lea rdx, [rel hc_spec_new]
    lea rcx, [rbp - HCN_NAME]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - HCN_SECURE]
    call hc_secure_arg
    ERR_M1 .fail
    ; Any way of not being a C string is this one refusal.
    mov rdi, [rbp - HCN_NAME]
    CSTRING rsi, "name must be a string"
    call hc_name_chars
    ERR_NULL .not_name
    mov [rbp - HCN_CHARS], rax
    mov rdi, rax
    call hc_digest_row
    mov rdi, rax
    mov rsi, [rbp - HCN_CHARS]
    mov rdx, [rbp - HCN_STRING]
    call hc_from_md             ; err: its 0 is this one's too
    leave
    ret
.not_name:
    SET_EXC exc_TypeError_type, "name must be a string"
.fail:
    RET_NULL
    leave
    ret
END_FUNC hc_new

;; ============================================================================
;; hc_secure_arg(rdi = usedforsecurity, or 0 when not given) -> rax = 0
;; Fails: -1
;;
;; It chooses between two providers in a FIPS build of OpenSSL and means
;; nothing otherwise, but a __bool__ that raises still has to.
;; ============================================================================
DEF_FUNC_LOCAL hc_secure_arg
    test rdi, rdi
    jz .fine
    call obj_is_true
    ERR_M1 .fail
.fine:
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC hc_secure_arg

;; ============================================================================
;; hc_construct(rdi = args, rsi = nargs, rdx = the function's ClinicSpec,
;;   rcx = its HcDigest) -> rax = openssl_<name>(string=b'', *,
;;   usedforsecurity=True)
;; Fails: 0
;; ============================================================================
HCC_ROW    equ 8
HCC_STRING equ 24               ; two slots
HCC_SECURE equ 16
HCC_FRAME  equ 32               ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hc_construct, HCC_FRAME
    mov [rbp - HCC_ROW], rcx
    lea rcx, [rbp - HCC_STRING]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - HCC_SECURE]
    call hc_secure_arg
    ERR_M1 .fail
    mov rdi, [rbp - HCC_ROW]
    mov rsi, [rdi + HcDigest.name]
    mov rdx, [rbp - HCC_STRING]
    call hc_from_md             ; err: its 0 is this one's too
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC hc_construct

; HC_CONSTRUCTOR name: openssl_<name>(), over the digest of that name.
%macro HC_CONSTRUCTOR 1
section .rodata
CLINIC_SPEC hc_spec_%1, %strcat("openssl_", %str(%1)), 0, 0, 1, 1, "string", "usedforsecurity"
hc_n_%1: db "openssl_", %str(%1), 0
section .text
DEF_FUNC_BARE_LOCAL hc_openssl_%1
    lea rdx, [rel hc_spec_%1]
    lea rcx, [rel hc_d_%1]
    jmp hc_construct
END_FUNC hc_openssl_%1
%endmacro
%macro HC_EACH_CONSTRUCTOR 1    ; %1 = a macro taking one name
    %1 md5
    %1 sha1
    %1 sha224
    %1 sha256
    %1 sha384
    %1 sha512
    %1 sha3_224
    %1 sha3_256
    %1 sha3_384
    %1 sha3_512
    %1 shake_128
    %1 shake_256
%endmacro
HC_EACH_CONSTRUCTOR HC_CONSTRUCTOR

;; ============================================================================
;; hc_method_update(rdi = args) -> rax = None; HASH.update(obj)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL hc_method_update
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call hc_feed
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC hc_method_update

;; ============================================================================
;; hc_ctx_copy(rdi = an object, rsi = the context to copy its own to) -> eax =
;;   0 when OpenSSL refused
;; ============================================================================
HCX_TO    equ 8
HCX_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL hc_ctx_copy, HCX_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - HCX_TO], rsi
    call hc_lock
    mov rdi, [rbp - HCX_TO]
    mov rsi, [rbx + PyHashObject.ctx]
    mov rax, [rbx + PyObject.ob_type]
    CMP_SYM rax, hc_hmac_type
    je .hmac
    SSL_CALL EVP_MD_CTX_copy_ex
    jmp .copied
.hmac:
    SSL_CALL HMAC_CTX_copy
.copied:
    mov [rbp - HCX_TO], rax
    mov rdi, rbx
    call hc_unlock
    mov eax, [rbp - HCX_TO]
    pop rbx
    leave
    ret
END_FUNC hc_ctx_copy

;; ============================================================================
;; hc_method_copy(rdi = args) -> rax = another object with the same state
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL hc_method_copy
    push rbx
    push r12
    mov rbx, [rdi]
    mov rdi, [rbx + PyObject.ob_type]
    call hc_object_new
    ERR_NULL .fail
    mov r12, rax
    mov rdi, rbx
    mov rsi, [rax + PyHashObject.ctx]
    call hc_ctx_copy
    test eax, eax
    jz .refused
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.refused:
    mov rdi, r12
    call obj_decref
    call hc_failed
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_method_copy

;; ============================================================================
;; hc_final(rdi = a HASH or HASHXOF, rsi = how many bytes, or -1 for the
;;   digest's own size) -> rax = a bytes
;; Fails: 0
;;
;; The object goes on: a copy of its context is what gets finished.
;; ============================================================================
HFN_LEN   equ 8
HFN_CTX   equ 16
HFN_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hc_final, HFN_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - HFN_LEN], rsi
    xor r12d, r12d
    SSL_CALL EVP_MD_CTX_new
    mov [rbp - HFN_CTX], rax
    test rax, rax
    jz .refused
    mov rdi, rbx
    mov rsi, rax
    call hc_ctx_copy
    test eax, eax
    jz .refused
    mov rdi, [rbp - HFN_LEN]
    test rdi, rdi
    jns .have_length
    mov rdi, [rbx + PyHashObject.ctx]
    SSL_CALL EVP_MD_CTX_get0_md
    mov rdi, rax
    SSL_CALL EVP_MD_get_size
    movsxd rdi, eax
.have_length:
    call bytes_new
    mov r12, rax
    mov rdi, [rbp - HFN_CTX]
    lea rsi, [rax + PyBytesObject.data]
    mov rdx, [rbp - HFN_LEN]
    test rdx, rdx
    js .fixed
    SSL_CALL EVP_DigestFinalXOF
    jmp .finished
.fixed:
    xor edx, edx
    SSL_CALL EVP_DigestFinal_ex
.finished:
    test eax, eax
    jnz .out
.refused:
    mov rdi, r12
    test rdi, rdi
    jz .no_bytes
    call obj_decref
    xor r12d, r12d
.no_bytes:
    call hc_failed
.out:
    mov rdi, [rbp - HFN_CTX]
    SSL_CALL EVP_MD_CTX_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_final

;; ============================================================================
;; hc_hex(rdi = a bytes, or 0; the reference is taken) -> rax = its hex
;;   digits, a str, or 0 for 0
;; Fails: 0
;; ============================================================================
HHX_ARG   equ 8
HHX_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL hc_hex, HHX_FRAME
    push rbx
    xor eax, eax
    test rdi, rdi
    jz .out
    mov [rbp - HHX_ARG], rdi
    lea rdi, [rbp - HHX_ARG]    ; an argument array of one
    mov esi, 1
    call bytes_method_hex       ; err: its 0 is this one's, after the release
    mov rbx, rax
    mov rdi, [rbp - HHX_ARG]
    call obj_decref
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
END_FUNC hc_hex

;; ============================================================================
;; hc_method_digest(rdi = args) -> rax = the digest so far, a bytes
;; Fails: 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL hc_method_digest
    mov rdi, [rdi]
    mov rsi, -1
    jmp hc_final
END_FUNC hc_method_digest

;; ============================================================================
;; hc_method_hexdigest(rdi = args) -> rax = the digest so far in hex, a str
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL hc_method_hexdigest
    mov rdi, [rdi]
    mov rsi, -1
    call hc_final               ; err: hc_hex passes a 0 on
    mov rdi, rax
    call hc_hex                 ; err: its 0 is this one's too
    leave
    ret
END_FUNC hc_method_hexdigest

;; ============================================================================
;; hc_xof_length(rdi = args, rsi = nargs, rdx = the method's ClinicSpec) ->
;;   rax = its one argument, a length
;; Fails: -1
;; ============================================================================
HXL_LEN   equ 8
HXL_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hc_xof_length, HXL_FRAME
    add rdi, ARG1
    dec rsi
    lea rcx, [rbp - HXL_LEN]
    call clinic_bind
    ERR_M1 .out
    mov rdi, [rbp - HXL_LEN]
    call obj_as_index           ; err: its -1 is this one's too
.out:
    leave
    ret
END_FUNC hc_xof_length

;; ============================================================================
;; hc_xof_digest(rdi = args, rsi = nargs) -> rax = HASHXOF.digest(length)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL hc_xof_digest
    push rbx
    push r12
    mov rbx, [rdi]
    lea rdx, [rel hc_spec_xof_digest]
    call hc_xof_length
    ERR_M1 .fail
    test rax, rax
    js .negative
    mov r12, rax
    mov rdi, rax
    call mem_fits
    ERR_NULL .fail
    mov rdi, rbx
    mov rsi, r12
    call hc_final               ; err: its 0 is this one's too
    pop r12
    pop rbx
    leave
    ret
.negative:
    extern exc_SystemError_type
    FAIL exc_SystemError_type, "Negative size passed to PyBytes_FromStringAndSize", .fail
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_xof_digest

;; ============================================================================
;; hc_xof_hexdigest(rdi = args, rsi = nargs) -> rax = HASHXOF.hexdigest(length)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL hc_xof_hexdigest
    push rbx
    push r12
    mov rbx, [rdi]
    lea rdx, [rel hc_spec_xof_hexdigest]
    call hc_xof_length
    ERR_M1 .fail
    mov r12, rax
    ; The bytes and twice as many digits.  A length that is negative or too
    ; large to multiply is one no memory can be had for.
    mov rdi, -1
    mov rcx, rax
    shr rcx, 60
    jnz .ask
    lea rdi, [rax + rax*2]
.ask:
    call mem_fits
    ERR_NULL .fail
    mov rdi, rbx
    mov rsi, r12
    call hc_final               ; err: hc_hex passes a 0 on
    mov rdi, rax
    call hc_hex                 ; err: its 0 is this one's too
    pop r12
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_xof_hexdigest

;; ============================================================================
;; hc_md_of(rdi = an object) -> rax = the EVP_MD* in its context
;; ============================================================================
DEF_FUNC_LOCAL hc_md_of
    mov rax, [rdi + PyObject.ob_type]
    mov rdi, [rdi + PyHashObject.ctx]
    CMP_SYM rax, hc_hmac_type
    je .hmac
    SSL_CALL EVP_MD_CTX_get0_md
    leave
    ret
.hmac:
    SSL_CALL HMAC_CTX_get_md
    leave
    ret
END_FUNC hc_md_of

;; ============================================================================
;; hc_get_digest_size(rdi = self) -> rax = an int Value
;; ============================================================================
DEF_FUNC_LOCAL hc_get_digest_size
    call hc_md_of
    mov rdi, rax
    SSL_CALL EVP_MD_get_size
    movsxd rax, eax
    add rax, [rel v_int_bias]   ; an int32
    leave
    ret
END_FUNC hc_get_digest_size

;; ============================================================================
;; hc_get_block_size(rdi = self) -> rax = an int Value
;; ============================================================================
DEF_FUNC_LOCAL hc_get_block_size
    call hc_md_of
    mov rdi, rax
    SSL_CALL EVP_MD_get_block_size
    movsxd rax, eax
    add rax, [rel v_int_bias]   ; an int32
    leave
    ret
END_FUNC hc_get_block_size

;; ============================================================================
;; hc_xof_get_digest_size(rdi = self) -> rax = 0, an int Value: the caller says
;; ============================================================================
DEF_FUNC_BARE_LOCAL hc_xof_get_digest_size
    xor eax, eax
    add rax, [rel v_int_bias]   ; an int32
    ret
END_FUNC hc_xof_get_digest_size

;; ============================================================================
;; hc_get_name(rdi = self) -> rax = the digest's name, a str; an HMAC's has
;;   "hmac-" before it
;; ============================================================================
HGN_NAME  equ 8
HGN_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL hc_get_name, HGN_FRAME
    push rbx
    mov rbx, rdi
    call hc_md_of
    mov rdi, rax
    call hc_md_chars
    mov [rbp - HGN_NAME], rax
    CSTRING rdi, "%s"
    mov rcx, [rbx + PyObject.ob_type]
    CMP_SYM rcx, hc_hmac_type
    jne .format
    CSTRING rdi, "hmac-%s"
.format:
    lea rsi, [rbp - HGN_NAME]
    call str_vformat            ; err: no object in it, so nothing can fail
    pop rbx
    leave
    ret
END_FUNC hc_get_name

;; ============================================================================
;; hc_repr(rdi = self) -> rax = "<md5 _hashlib.HASH object @ 0x...>"
;; ============================================================================
HRP_NAME  equ 24                ; str_vformat's arguments, ascending
HRP_TYPE  equ 16
HRP_SELF  equ 8
HRP_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL hc_repr, HRP_FRAME
    mov [rbp - HRP_SELF], rdi
    call hc_md_of
    mov rdi, rax
    call hc_md_chars
    mov [rbp - HRP_NAME], rax
    mov rax, [rbp - HRP_SELF]
    mov rax, [rax + PyObject.ob_type]
    CSTRING rcx, "HMAC"
    CMP_SYM rax, hc_hmac_type
    je .typed
    mov rcx, [rax + PyTypeObject.tp_name]
.typed:
    mov [rbp - HRP_TYPE], rcx
    CSTRING rdi, "<%s %s object @ %p>"
    lea rsi, [rbp - HRP_NAME]
    call str_vformat            ; err: no object in it, so nothing can fail
    leave
    ret
END_FUNC hc_repr

;; ============================================================================
;; hc_method_repr(rdi = args) -> rax = hc_repr's str; __repr__ by name
;; ============================================================================
DEF_FUNC_BARE_LOCAL hc_method_repr
    mov rdi, [rdi]
    jmp hc_repr
END_FUNC hc_method_repr

;; ============================================================================
;; hc_digestmod(rdi = a digestmod: a str or an openssl_<name>) -> rax =
;;   EVP_MD*, a reference of the caller's
;; Fails: 0
;; ============================================================================
HDM_MOD   equ 8
HDM_CHARS equ 16
HDM_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hc_digestmod, HDM_FRAME
    mov [rbp - HDM_MOD], rdi
    call value_type
    mov rdi, [rbp - HDM_MOD]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .name
    mov rsi, rdi
    mov rdi, [rel hc_constructors]
    call dict_get
    ERR_DICT_GET .fail
    test rax, rax
    jz .unsupported
    mov [rbp - HDM_MOD], rax
    mov rdi, rax
    call obj_decref             ; the dict keeps it for good
    mov rdi, [rbp - HDM_MOD]
.name:
    lea rdi, [rdi + PyStrObject.data]
    mov [rbp - HDM_CHARS], rdi
    call hc_digest_row
    mov rdi, rax
    mov rsi, [rbp - HDM_CHARS]
    call hc_fetch               ; err: its 0 is this one's too
    leave
    ret
.unsupported:
    mov rdi, [rel hc_unsupported_type]
    CSTRING rsi, "Unsupported digestmod %R"
    mov rdx, [rbp - HDM_MOD]
    call exc_format
.fail:
    RET_NULL
    leave
    ret
END_FUNC hc_digestmod

;; ============================================================================
;; hc_hmac_new(rdi = args, rsi = nargs) -> rax = hmac_new(key, msg=b'',
;;   digestmod=None)
;; Fails: 0
;; ============================================================================
HMN_KEY   equ 24                ; three slots
HMN_MSG   equ 16
HMN_MOD   equ 8
HMN_VIEW  equ 24 + Py_buffer_size
HMN_FRAME equ 24 + Py_buffer_size + 8  ; + 2 pushes = 144, 16-aligned
DEF_FUNC_LOCAL hc_hmac_new, HMN_FRAME
    push rbx
    push r12
    xor ebx, ebx                ; the object
    xor r12d, r12d              ; the digest
    lea rdx, [rel hc_spec_hmac_new]
    lea rcx, [rbp - HMN_KEY]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - HMN_KEY]
    lea rsi, [rbp - HMN_VIEW]
    CSTRING rdx, "key"
    call hc_view_arg
    ERR_M1 .fail
    mov rdi, [rbp - HMN_MOD]
    test rdi, rdi
    jz .no_digestmod
    call hc_digestmod
    ERR_NULL .release
    mov r12, rax

    lea rdi, [rel hc_hmac_type]
    call hc_object_new
    ERR_NULL .release
    mov rbx, rax
    mov rdi, [rbx + PyHashObject.ctx]
    mov rsi, [rbp - HMN_VIEW + Py_buffer.buf]
    mov edx, [rbp - HMN_VIEW + Py_buffer.len]
    mov rcx, r12
    xor r8d, r8d
    test rsi, rsi
    jnz .init
    lea rsi, [rel hc_empty]     ; a null key is "the one set before"
.init:
    SSL_CALL HMAC_Init_ex
    test eax, eax
    jz .refused
    mov rsi, [rbp - HMN_MSG]
    test rsi, rsi
    jz .release
    CMP_SYM rsi, none_singleton
    je .release                 ; no message, which hmac.py asks for
    mov rdi, rbx
    call hc_feed
    ERR_M1 .drop
    jmp .release

.no_digestmod:
    SET_EXC exc_TypeError_type, "Missing required parameter 'digestmod'."
    jmp .release
.refused:
    call hc_failed
.drop:
    mov rdi, rbx
    call obj_decref
    xor ebx, ebx
.release:
    lea rdi, [rbp - HMN_VIEW]
    call hc_view_release
    mov rdi, r12
    SSL_CALL EVP_MD_free        ; takes a null
.fail:
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_hmac_new

;; ============================================================================
;; hc_hmac_update(rdi = args, rsi = nargs) -> rax = None; HMAC.update(msg)
;; Fails: 0
;; ============================================================================
HMU_MSG   equ 8
HMU_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL hc_hmac_update, HMU_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, ARG1
    dec rsi
    lea rdx, [rel hc_spec_hmac_update]
    lea rcx, [rbp - HMU_MSG]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, rbx
    mov rsi, [rbp - HMU_MSG]
    call hc_feed
    ERR_M1 .fail
    RET_NONE
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC hc_hmac_update

;; ============================================================================
;; hc_hmac_digest(rdi = args) -> rax = the HMAC so far, a bytes
;; Fails: 0
;; ============================================================================
HMD_CTX   equ 8
HMD_LEN   equ 16
HMD_OUT   equ 16 + EVP_MAX_MD_SIZE
HMD_FRAME equ 16 + EVP_MAX_MD_SIZE + 8  ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL hc_hmac_digest, HMD_FRAME
    push rbx
    mov rbx, [rdi]
    SSL_CALL HMAC_CTX_new
    mov [rbp - HMD_CTX], rax
    test rax, rax
    jz .refused
    mov rdi, rbx
    mov rsi, rax
    call hc_ctx_copy
    test eax, eax
    jz .refused
    mov rdi, [rbp - HMD_CTX]
    lea rsi, [rbp - HMD_OUT]
    lea rdx, [rbp - HMD_LEN]
    SSL_CALL HMAC_Final
    test eax, eax
    jz .refused
    lea rdi, [rbp - HMD_OUT]
    mov esi, [rbp - HMD_LEN]
    call bytes_from_data
    mov rbx, rax
    jmp .free
.refused:
    call hc_failed
    xor ebx, ebx
.free:
    mov rdi, [rbp - HMD_CTX]
    SSL_CALL HMAC_CTX_free
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC hc_hmac_digest

;; ============================================================================
;; hc_hmac_hexdigest(rdi = args) -> rax = the HMAC so far in hex, a str
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL hc_hmac_hexdigest
    call hc_hmac_digest         ; err: hc_hex passes a 0 on
    mov rdi, rax
    call hc_hex                 ; err: its 0 is this one's too
    leave
    ret
END_FUNC hc_hmac_hexdigest

;; ============================================================================
;; hc_hmac_once(rdi = args, rsi = nargs) -> rax = hmac_digest(key, msg,
;;   digest), a bytes
;; Fails: 0
;; ============================================================================
HMO_KEY   equ 24                ; three slots
HMO_MSG   equ 16
HMO_MOD   equ 8
HMO_LEN   equ 32
HMO_OUT   equ 32 + EVP_MAX_MD_SIZE
HMO_KVIEW equ HMO_OUT + Py_buffer_size
HMO_MVIEW equ HMO_KVIEW + Py_buffer_size
HMO_FRAME equ HMO_MVIEW         ; + 2 pushes = 304, 16-aligned
DEF_FUNC_LOCAL hc_hmac_once, HMO_FRAME
    push rbx
    push r12
    xor r12d, r12d              ; the answer
    lea rdx, [rel hc_spec_hmac_digest]
    lea rcx, [rbp - HMO_KEY]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - HMO_KEY]
    lea rsi, [rbp - HMO_KVIEW]
    CSTRING rdx, "key"
    call hc_view_arg
    ERR_M1 .fail
    mov rdi, [rbp - HMO_MSG]
    lea rsi, [rbp - HMO_MVIEW]
    CSTRING rdx, "msg"
    call hc_view_arg
    ERR_M1 .release_key
    mov rdi, [rbp - HMO_MOD]
    call hc_digestmod
    ERR_NULL .release
    mov rbx, rax
    ALLOW_THREADS_BEGIN
    mov rdi, rbx
    mov rsi, [rbp - HMO_KVIEW + Py_buffer.buf]
    mov edx, [rbp - HMO_KVIEW + Py_buffer.len]
    mov rcx, [rbp - HMO_MVIEW + Py_buffer.buf]
    mov r8, [rbp - HMO_MVIEW + Py_buffer.len]
    lea r9, [rbp - HMO_OUT]
    lea rax, [rbp - HMO_LEN]
    push rax
    push rax                    ; the seventh argument, and 16 bytes
    SSL_CALL HMAC
    add rsp, 16
    ALLOW_THREADS_END
    mov r12, rax
    mov rdi, rbx
    SSL_CALL EVP_MD_free
    test r12, r12
    jz .refused
    lea rdi, [rbp - HMO_OUT]
    mov esi, [rbp - HMO_LEN]
    call bytes_from_data
    mov r12, rax
    jmp .release
.refused:
    call hc_failed
.release:
    lea rdi, [rbp - HMO_MVIEW]
    call hc_view_release
.release_key:
    lea rdi, [rbp - HMO_KVIEW]
    call hc_view_release
.fail:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_hmac_once

;; ============================================================================
;; hc_pbkdf2(rdi = args, rsi = nargs) -> rax = pbkdf2_hmac(hash_name,
;;   password, salt, iterations, dklen=None), a bytes
;; Fails: 0
;; ============================================================================
PBK_NAME  equ 40                ; five slots
PBK_PASS  equ 32
PBK_SALT  equ 24
PBK_ITER  equ 16
PBK_DKLEN equ 8
PBK_CHARS equ 48
PBK_PVIEW equ 48 + Py_buffer_size
PBK_SVIEW equ PBK_PVIEW + Py_buffer_size
PBK_FRAME equ PBK_SVIEW         ; + 2 pushes = 256, 16-aligned
DEF_FUNC_LOCAL hc_pbkdf2, PBK_FRAME
    push rbx
    push r12
    xor ebx, ebx                ; the digest
    xor r12d, r12d              ; the answer
    lea rdx, [rel hc_spec_pbkdf2]
    lea rcx, [rbp - PBK_NAME]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - PBK_NAME]
    CSTRING rsi, "pbkdf2_hmac() argument 'hash_name' must be str, not %T"
    call hc_name_chars
    ERR_NULL .fail
    mov [rbp - PBK_CHARS], rax
    mov rdi, [rbp - PBK_PASS]
    lea rsi, [rbp - PBK_PVIEW]
    CSTRING rdx, "password"
    call hc_view_arg
    ERR_M1 .fail
    mov rdi, [rbp - PBK_SALT]
    lea rsi, [rbp - PBK_SVIEW]
    CSTRING rdx, "salt"
    call hc_view_arg
    ERR_M1 .release_password
    mov rdi, [rbp - PBK_ITER]
    call obj_as_c_long          ; err: rdx says
    test rdx, rdx
    jnz .release
    mov [rbp - PBK_ITER], rax
    mov rdi, [rbp - PBK_CHARS]
    call hc_digest_row
    mov rdi, rax
    mov rsi, [rbp - PBK_CHARS]
    call hc_fetch
    ERR_NULL .release
    mov rbx, rax

    mov rax, [rbp - PBK_ITER]
    cmp rax, 1
    jl .few_iterations
    cmp rax, INT_MAX
    jg .many_iterations
    mov rdi, [rbp - PBK_DKLEN]
    test rdi, rdi
    jz .own_size
    CMP_SYM rdi, none_singleton
    je .own_size
    call obj_as_c_long          ; err: rdx says
    test rdx, rdx
    jnz .release
    jmp .have_size
.own_size:
    mov rdi, rbx
    SSL_CALL EVP_MD_get_size
    movsxd rax, eax
.have_size:
    mov [rbp - PBK_DKLEN], rax
    cmp rax, 1
    jl .short_key
    cmp rax, INT_MAX
    jg .long_key
    mov rdi, rax
    call mem_fits
    ERR_NULL .release
    mov rdi, [rbp - PBK_DKLEN]
    call bytes_new
    mov r12, rax
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - PBK_PVIEW + Py_buffer.buf]
    mov esi, [rbp - PBK_PVIEW + Py_buffer.len]
    mov rdx, [rbp - PBK_SVIEW + Py_buffer.buf]
    mov ecx, [rbp - PBK_SVIEW + Py_buffer.len]
    mov r8d, [rbp - PBK_ITER]
    mov r9, rbx
    lea rax, [r12 + PyBytesObject.data]
    push rax
    push qword [rbp - PBK_DKLEN]
    SSL_CALL PKCS5_PBKDF2_HMAC
    add rsp, 16
    ALLOW_THREADS_END
    test eax, eax
    jnz .release
    mov rdi, r12
    call obj_decref
    xor r12d, r12d
    call hc_failed
    jmp .release
.few_iterations:
    FAIL exc_ValueError_type, "iteration value must be greater than 0.", .release
.many_iterations:
    FAIL exc_OverflowError_type, "iteration value is too great.", .release
.short_key:
    FAIL exc_ValueError_type, "key length must be greater than 0.", .release
.long_key:
    FAIL exc_OverflowError_type, "key length is too great.", .release

.release:
    mov rdi, rbx
    SSL_CALL EVP_MD_free        ; takes a null
    lea rdi, [rbp - PBK_SVIEW]
    call hc_view_release
.release_password:
    lea rdi, [rbp - PBK_PVIEW]
    call hc_view_release
.fail:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_pbkdf2

;; ============================================================================
;; hc_scrypt_cost(rdi = n, r or p, or 0 when not given, rsi = its name, C
;;   string) -> rax = it
;; Fails: -1
;; ============================================================================
HSC_VAL   equ 8
HSC_NAME  equ 16
HSC_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL hc_scrypt_cost, HSC_FRAME
    mov [rbp - HSC_NAME], rsi
    test rdi, rdi
    jz .required
    mov [rbp - HSC_VAL], rdi
    call value_type
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_INT_SUBCLASS
    jz .not_int
    mov rdi, [rbp - HSC_VAL]
    call obj_as_index
    ERR_M1 .too_wide
    test rax, rax
    js .required
    leave
    ret
.too_wide:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.required:
    CSTRING rsi, "%s is required and must be an unsigned int"
    mov rdx, [rbp - HSC_NAME]
    jmp .raise
.not_int:
    CSTRING rsi, "scrypt() argument '%s' must be int, not %A"
    mov rdx, [rbp - HSC_NAME]
    mov rcx, rax
.raise:
    lea rdi, [rel exc_TypeError_type]
    call exc_format
    mov rax, -1
    leave
    ret
END_FUNC hc_scrypt_cost

;; ============================================================================
;; hc_scrypt(rdi = args, rsi = nargs) -> rax = scrypt(password, *, salt, n, r,
;;   p, maxmem=0, dklen=64), a bytes
;; Fails: 0
;; ============================================================================
SCR_PASS   equ 56               ; seven slots
SCR_SALT   equ 48
SCR_N      equ 40
SCR_R      equ 32
SCR_P      equ 24
SCR_MAXMEM equ 16
SCR_DKLEN  equ 8
SCR_PVIEW  equ 56 + Py_buffer_size
SCR_SVIEW  equ SCR_PVIEW + Py_buffer_size
SCR_FRAME  equ SCR_SVIEW        ; + 1 push = 256, 16-aligned
DEF_FUNC_LOCAL hc_scrypt, SCR_FRAME
    push rbx
    xor ebx, ebx                ; the answer
    lea rdx, [rel hc_spec_scrypt]
    lea rcx, [rbp - SCR_PASS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - SCR_PASS]
    lea rsi, [rbp - SCR_PVIEW]
    CSTRING rdx, "password"
    call hc_view_arg
    ERR_M1 .fail
    mov qword [rbp - SCR_SVIEW + Py_buffer.obj], 0
    mov rdi, [rbp - SCR_SALT]
    test rdi, rdi
    jz .no_salt
    lea rsi, [rbp - SCR_SVIEW]
    CSTRING rdx, "salt"
    call hc_view_arg
    ERR_M1 .release_password
.no_salt:
    mov rax, [rbp - SCR_MAXMEM]
    test rax, rax
    jz .have_maxmem
    mov rdi, rax
    call obj_as_c_long          ; err: rdx says
    test rdx, rdx
    jnz .release
.have_maxmem:
    mov [rbp - SCR_MAXMEM], rax
    mov eax, 64
    mov rdi, [rbp - SCR_DKLEN]
    test rdi, rdi
    jz .have_dklen
    call obj_as_c_long          ; err: rdx says
    test rdx, rdx
    jnz .release
.have_dklen:
    mov [rbp - SCR_DKLEN], rax

    cmp qword [rbp - SCR_SALT], 0
    je .salt_required
%macro SCRYPT_COST 2            ; slot, name
    mov rdi, [rbp - %1]
    CSTRING rsi, %2
    call hc_scrypt_cost
    ERR_M1 .release
    mov [rbp - %1], rax
%endmacro
    SCRYPT_COST SCR_N, "n"
    cmp rax, 2
    jb .not_power
    lea rcx, [rax - 1]
    test rax, rcx
    jnz .not_power
    SCRYPT_COST SCR_R, "r"
    SCRYPT_COST SCR_P, "p"
    cmp qword [rbp - SCR_MAXMEM], INT_MAX
    ja .bad_maxmem
    mov rax, [rbp - SCR_DKLEN]
    dec rax
    cmp rax, INT_MAX - 1
    ja .bad_dklen

    ; With nowhere to write, it only says whether the parameters will do.
    xor edi, edi
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    mov r8, [rbp - SCR_N]
    mov r9, [rbp - SCR_R]
    push 0
    push 0
    push qword [rbp - SCR_MAXMEM]
    push qword [rbp - SCR_P]
    SSL_CALL EVP_PBE_scrypt
    add rsp, 32
    test eax, eax
    jz .bad_parameters
    mov rdi, [rbp - SCR_DKLEN]
    call mem_fits
    ERR_NULL .release
    mov rdi, [rbp - SCR_DKLEN]
    call bytes_new
    mov rbx, rax
    ALLOW_THREADS_BEGIN
    mov rdi, [rbp - SCR_PVIEW + Py_buffer.buf]
    mov rsi, [rbp - SCR_PVIEW + Py_buffer.len]
    mov rdx, [rbp - SCR_SVIEW + Py_buffer.buf]
    mov rcx, [rbp - SCR_SVIEW + Py_buffer.len]
    mov r8, [rbp - SCR_N]
    mov r9, [rbp - SCR_R]
    push qword [rbp - SCR_DKLEN]
    lea rax, [rbx + PyBytesObject.data]
    push rax
    push qword [rbp - SCR_MAXMEM]
    push qword [rbp - SCR_P]
    SSL_CALL EVP_PBE_scrypt
    add rsp, 32
    ALLOW_THREADS_END
    test eax, eax
    jnz .release
    mov rdi, rbx
    call obj_decref
    xor ebx, ebx
    call hc_failed
    jmp .release
.bad_parameters:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "Invalid parameter combination for n, r, p, maxmem."
    xor edx, edx
    call hc_ssl_error
    jmp .release
.salt_required:
    FAIL exc_TypeError_type, "salt is required", .release
.not_power:
    FAIL exc_ValueError_type, "n must be a power of 2.", .release
.bad_maxmem:
    FAIL exc_ValueError_type, "maxmem must be positive and smaller than 2147483647", .release
.bad_dklen:
    FAIL exc_ValueError_type, "dklen must be greater than 0 and smaller than 2147483647", .release
.release:
    lea rdi, [rbp - SCR_SVIEW]
    call hc_view_release
.release_password:
    lea rdi, [rbp - SCR_PVIEW]
    call hc_view_release
.fail:
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC hc_scrypt

;; ============================================================================
;; hc_get_fips_mode() -> rax = an int Value: is OpenSSL's default FIPS?
;; ============================================================================
DEF_FUNC_LOCAL hc_get_fips_mode
    xor edi, edi
    SSL_CALL EVP_default_properties_is_fips_enabled
    movsxd rax, eax
    add rax, [rel v_int_bias]   ; an int32
    leave
    ret
END_FUNC hc_get_fips_mode

;; ============================================================================
;; hc_collect_name(rdi = EVP_MD*, rsi = a set) -> nothing, with the digest's
;;   name in the set.  EVP_MD_do_all_provided calls it.
;; ============================================================================
DEF_FUNC_LOCAL hc_collect_name
    push rbx
    push r12
    mov rbx, rsi
    call hc_md_chars
    test rax, rax
    jz .out
    mov rdi, rax
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rbx
    mov rsi, rax
    call set_add                ; err: a new set of plain strs
    mov rdi, r12
    call obj_decref
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC hc_collect_name

;; ============================================================================
;; hc_make_unsupported() -> rax = UnsupportedDigestmodError, a ValueError
;; Fails: 0
;; ============================================================================
HMX_NAME  equ 8
HMX_BASES equ 16
HMX_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL hc_make_unsupported, HMX_FRAME
    push rbx
    CSTRING rdi, "UnsupportedDigestmodError"
    call str_from_cstr_heap
    mov [rbp - HMX_NAME], rax
    mov edi, 1
    call tuple_new
    mov [rbp - HMX_BASES], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    lea rcx, [rel exc_ValueError_type]
    mov [rdx], rcx              ; immortal
    call dict_new
    mov rbx, rax
    CSTRING rdi, "__module__"
    CSTRING rsi, "_hashlib"
    mov rdx, rbx
    call core_publish_str
    mov rdi, [rbp - HMX_NAME]
    mov rsi, [rbp - HMX_BASES]
    mov rdx, rbx
    call type_from_parts        ; err: it takes the dict, and its 0 is this one's
    mov rbx, rax
    mov rdi, [rbp - HMX_NAME]
    call obj_decref
    mov rdi, [rbp - HMX_BASES]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC hc_make_unsupported

%macro HC_METHOD 4              ; name, function, least, most; self counts
    ADD_FN_N %%name, %2, %3, %4
section .rodata
%%name: db %1, 0
section .text
%endmacro
%macro HC_METHOD_KW 2           ; name, function that binds its own arguments
    ADD_FN_KW %%name, %2
section .rodata
%%name: db %1, 0
section .text
%endmacro
%macro HC_GETSET 2
    mov rdi, rbx
    CSTRING rsi, %1
    lea rdx, [rel %2]
    xor ecx, ecx
    call dict_add_getset
%endmacro
%macro HC_REPR 0
    mov rdi, rbx
    CSTRING rsi, "__repr__"
    lea rdx, [rel hc_method_repr]
    call dict_add_builtin_func
%endmacro
%macro HC_TYPE 1
    CSTRING rdi, "__module__"
    CSTRING rsi, "_hashlib"
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel %1]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
%endmacro

;; ============================================================================
;; hc_types_init() -> nothing; fills the three type dictionaries
;; ============================================================================
DEF_FUNC_LOCAL hc_types_init, 8 ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax
    HC_METHOD "update", hc_method_update, 2, 2
    HC_METHOD "digest", hc_method_digest, 1, 1
    HC_METHOD "hexdigest", hc_method_hexdigest, 1, 1
    HC_METHOD "copy", hc_method_copy, 1, 1
    HC_GETSET "digest_size", hc_get_digest_size
    HC_GETSET "block_size", hc_get_block_size
    HC_GETSET "name", hc_get_name
    HC_REPR
    HC_TYPE hc_hash_type

    call dict_new
    mov rbx, rax
    HC_METHOD_KW "digest", hc_xof_digest
    HC_METHOD_KW "hexdigest", hc_xof_hexdigest
    HC_GETSET "digest_size", hc_xof_get_digest_size
    HC_TYPE hc_xof_type

    call dict_new
    mov rbx, rax
    HC_METHOD_KW "update", hc_hmac_update
    HC_METHOD "digest", hc_hmac_digest, 1, 1
    HC_METHOD "hexdigest", hc_hmac_hexdigest, 1, 1
    HC_METHOD "copy", hc_method_copy, 1, 1
    HC_GETSET "digest_size", hc_get_digest_size
    HC_GETSET "block_size", hc_get_block_size
    HC_GETSET "name", hc_get_name
    HC_REPR
    HC_TYPE hc_hmac_type
    pop rbx
    leave
    ret
END_FUNC hc_types_init

;; ============================================================================
;; hc_add_constructor(rdi = the module's dict, rsi = openssl_<name>, C string,
;;   rdx = its HcDigest) -> nothing, with it in hc_constructors
;; ============================================================================
HAC_FUNC  equ 8
HAC_NAME  equ 16
HAC_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL hc_add_constructor, HAC_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - HAC_FUNC], rsi
    mov rdi, [rdx + HcDigest.name]
    call str_from_cstr_heap
    mov [rbp - HAC_NAME], rax
    mov rdi, [rbp - HAC_FUNC]
    call str_from_cstr_heap
    mov [rbp - HAC_FUNC], rax
    mov rdi, rbx
    mov rsi, rax
    call dict_get               ; err: a plain str, just put there
    mov rbx, rax
    mov rdi, [rbp - HAC_FUNC]
    call obj_decref
    mov rdi, [rel hc_constructors]
    mov rsi, rbx
    mov rdx, [rbp - HAC_NAME]
    call dict_set               ; err: a builtin function hashes by address
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - HAC_NAME]
    call obj_decref
    pop rbx
    leave
    ret
END_FUNC hc_add_constructor

;; ============================================================================
;; hashlib_module_create() -> rax = the _hashlib module
;; Fails: 0
;; ============================================================================
DEF_FUNC hashlib_module_create
    push rbx
    push r12
    cmp qword [rel hc_unsupported_type], 0
    jne .types_ready
    call hc_types_init
    call hc_make_unsupported
    ERR_NULL .fail
    mov [rel hc_unsupported_type], rax
.types_ready:
    call dict_new
    mov rbx, rax
%macro HC_PUBLISH 2             ; name, what
    CSTRING rdi, %1
    mov rsi, %2
    mov rdx, rbx
    call core_publish
%endmacro
    HC_PUBLISH "HASH", hc_hash_type
    HC_PUBLISH "HASHXOF", hc_xof_type
    HC_PUBLISH "HMAC", hc_hmac_type
    HC_PUBLISH "UnsupportedDigestmodError", [rel hc_unsupported_type]
    HC_METHOD_KW "new", hc_new
    HC_METHOD_KW "pbkdf2_hmac", hc_pbkdf2
    HC_METHOD_KW "scrypt", hc_scrypt
    HC_METHOD_KW "hmac_digest", hc_hmac_once
    HC_METHOD_KW "hmac_new", hc_hmac_new
    HC_METHOD "get_fips_mode", hc_get_fips_mode, 0, 0
    HC_METHOD "compare_digest", operator_compare_digest, 2, 2

    ; A dict for each module made: an earlier one's may be in use still.
    call dict_new
    mov [rel hc_constructors], rax
%macro HC_ADD_CONSTRUCTOR 1
    ADD_FN_KW hc_n_%1, hc_openssl_%1
    mov rdi, rbx
    lea rsi, [rel hc_n_%1]
    lea rdx, [rel hc_d_%1]
    call hc_add_constructor
%endmacro
    HC_EACH_CONSTRUCTOR HC_ADD_CONSTRUCTOR
    mov rdi, [rel hc_constructors]
    call mappingproxy_new
    mov r12, rax
    HC_PUBLISH "_constructors", r12
    mov rdi, r12
    call obj_decref

    lea rdi, [rel frozenset_type]
    call set_new_of_type
    mov r12, rax
    xor edi, edi
    lea rsi, [rel hc_collect_name]
    mov rdx, r12
    SSL_CALL EVP_MD_do_all_provided
    HC_PUBLISH "openssl_md_meth_names", r12
    mov rdi, r12
    call obj_decref

    CSTRING rdi, "__doc__"
    CSTRING rsi, "OpenSSL interface for hashlib module"
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "_hashlib"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call module_new
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC hashlib_module_create

section .data
%macro HC_TYPE_OBJECT 5         ; label, name, dealloc, base, flags
align 8
%1:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                ; ob_type
    dq %%name                   ; tp_name
    dq PyHashObject_size        ; tp_basicsize
    dq %3                       ; tp_dealloc
    dq hc_repr                  ; tp_repr
    dq 0                        ; tp_str
    dq 0                        ; tp_hash
    dq 0                        ; tp_call
    dq 0                        ; tp_getattr
    dq 0                        ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq 0                        ; tp_new: none can be made by calling it
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq %4                       ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq %5                       ; tp_flags
    dq 0                        ; tp_bases
    dq 0                        ; tp_traverse
    dq 0                        ; tp_clear
    dq 0                        ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
[section .rodata]
%%name: db "_hashlib.", %2, 0
__?SECT?__
%endmacro
HC_TYPE_OBJECT hc_hash_type, "HASH", hc_dealloc, 0, TYPE_FLAG_BASETYPE
HC_TYPE_OBJECT hc_xof_type, "HASHXOF", hc_dealloc, hc_hash_type, TYPE_FLAG_BASETYPE
HC_TYPE_OBJECT hc_hmac_type, "HMAC", hc_hmac_dealloc, 0, TYPE_FLAG_FINAL

section .rodata
hc_empty: db 0
