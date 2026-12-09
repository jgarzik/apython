; errno.asm - the errno module
;
; Name-to-number for every errno the platform defines, plus errno.errorcode,
; the inverse mapping.  These are frozen Linux x86-64 kernel ABI constants, so
; the table is written out rather than generated at build time -- and
; tests/test_errno.py prints every pair, which run_tests.sh diffs against the
; system CPython, so a typo here cannot survive a test run.

%include "macros.inc"
%include "object.inc"
%include "errno.inc"

extern dict_set_str
extern dict_new
extern module_new
extern str_from_cstr_heap
extern obj_decref

section .text

;; ============================================================================
;; errno_module_create() -> PyObject*
;;
;; Builds the module dict: one int per name, plus errorcode mapping each
;; number back to its canonical name.  Where two names share a number
;; (EWOULDBLOCK and EAGAIN, EDEADLOCK and EDEADLK) errorcode keeps the one
;; CPython keeps, which is whichever its own errorcode dict ended up with.
;; ============================================================================
EM_DICT  equ 8
EM_CODES equ 16
EM_ENT   equ 24
EM_S1     equ 40            ; spill slots, by nesting depth
EM_FRAME  equ 48            ; 32 + 8 slots + 8 pad, + 2 pushes = 64, 16-aligned
DEF_FUNC errno_module_create, EM_FRAME
    push rbx
    push r12

    call dict_new
    mov [rbp - EM_DICT], rax
    call dict_new
    mov [rbp - EM_CODES], rax

    ; --- every name -> its number ---
    lea rbx, [rel errno_names]
.em_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .em_codes
    call str_from_cstr_heap
    mov r12, rax                    ; the name str
    mov rdi, [rbx + 8]
    call val_from_i64               ; returns a NaN-boxed Value
    mov [rbp - EM_ENT], rax         ; the call below clobbers rdx and rcx
    mov rdi, [rbp - EM_DICT]
    mov rsi, r12
    mov rdx, rax
    call dict_set_str
    ; DECREF_V, not obj_decref: V_PACK boxes an int outside the immediate
    ; range -- every one of these under INT_STRESS=1 -- and hands back an owned
    ; reference, while an immediate owns nothing.  DECREF_V tells them apart.
    mov rax, [rbp - EM_ENT]
    DECREF_V rax, rcx
    mov rdi, r12
    call obj_decref
    add rbx, 16
    jmp .em_loop

    ; --- errorcode: number -> canonical name ---
.em_codes:
    lea rbx, [rel errno_codes]
.em_codes_loop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .em_finish
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rbx + 8]
    call val_from_i64
    mov [rbp - EM_ENT], rax
    mov rdi, [rbp - EM_CODES]
    mov rsi, rax                    ; the number is the key here
    mov rdx, r12
    call dict_set_str
    mov rax, [rbp - EM_ENT]
    DECREF_V rax, rcx               ; see the note in the loop above
    mov rdi, r12
    call obj_decref
    add rbx, 16
    jmp .em_codes_loop

.em_finish:
    lea rdi, [rel errno_s_errorcode]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, [rbp - EM_DICT]
    mov rsi, r12
    mov rdx, [rbp - EM_CODES]
    call dict_set_str
    mov rdi, r12
    call obj_decref
    mov rdi, [rbp - EM_CODES]
    call obj_decref

    lea rdi, [rel errno_s_name]
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, r12
    mov rsi, [rbp - EM_DICT]
    call module_new
    mov [rbp - EM_S1], rax
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - EM_S1]
    pop r12
    pop rbx
    leave
    ret
END_FUNC errno_module_create

section .rodata
errno_s_errorcode: db "errorcode", 0
errno_s_name:      db "errno", 0

errno_s_E2BIG: db "E2BIG", 0
errno_s_EACCES: db "EACCES", 0
errno_s_EADDRINUSE: db "EADDRINUSE", 0
errno_s_EADDRNOTAVAIL: db "EADDRNOTAVAIL", 0
errno_s_EADV: db "EADV", 0
errno_s_EAFNOSUPPORT: db "EAFNOSUPPORT", 0
errno_s_EAGAIN: db "EAGAIN", 0
errno_s_EALREADY: db "EALREADY", 0
errno_s_EBADE: db "EBADE", 0
errno_s_EBADF: db "EBADF", 0
errno_s_EBADFD: db "EBADFD", 0
errno_s_EBADMSG: db "EBADMSG", 0
errno_s_EBADR: db "EBADR", 0
errno_s_EBADRQC: db "EBADRQC", 0
errno_s_EBADSLT: db "EBADSLT", 0
errno_s_EBFONT: db "EBFONT", 0
errno_s_EBUSY: db "EBUSY", 0
errno_s_ECANCELED: db "ECANCELED", 0
errno_s_ECHILD: db "ECHILD", 0
errno_s_ECHRNG: db "ECHRNG", 0
errno_s_ECOMM: db "ECOMM", 0
errno_s_ECONNABORTED: db "ECONNABORTED", 0
errno_s_ECONNREFUSED: db "ECONNREFUSED", 0
errno_s_ECONNRESET: db "ECONNRESET", 0
errno_s_EDEADLK: db "EDEADLK", 0
errno_s_EDEADLOCK: db "EDEADLOCK", 0
errno_s_EDESTADDRREQ: db "EDESTADDRREQ", 0
errno_s_EDOM: db "EDOM", 0
errno_s_EDOTDOT: db "EDOTDOT", 0
errno_s_EDQUOT: db "EDQUOT", 0
errno_s_EEXIST: db "EEXIST", 0
errno_s_EFAULT: db "EFAULT", 0
errno_s_EFBIG: db "EFBIG", 0
errno_s_EHOSTDOWN: db "EHOSTDOWN", 0
errno_s_EHOSTUNREACH: db "EHOSTUNREACH", 0
errno_s_EIDRM: db "EIDRM", 0
errno_s_EILSEQ: db "EILSEQ", 0
errno_s_EINPROGRESS: db "EINPROGRESS", 0
errno_s_EINTR: db "EINTR", 0
errno_s_EINVAL: db "EINVAL", 0
errno_s_EIO: db "EIO", 0
errno_s_EISCONN: db "EISCONN", 0
errno_s_EISDIR: db "EISDIR", 0
errno_s_EISNAM: db "EISNAM", 0
errno_s_EKEYEXPIRED: db "EKEYEXPIRED", 0
errno_s_EKEYREJECTED: db "EKEYREJECTED", 0
errno_s_EKEYREVOKED: db "EKEYREVOKED", 0
errno_s_EL2HLT: db "EL2HLT", 0
errno_s_EL2NSYNC: db "EL2NSYNC", 0
errno_s_EL3HLT: db "EL3HLT", 0
errno_s_EL3RST: db "EL3RST", 0
errno_s_ELIBACC: db "ELIBACC", 0
errno_s_ELIBBAD: db "ELIBBAD", 0
errno_s_ELIBEXEC: db "ELIBEXEC", 0
errno_s_ELIBMAX: db "ELIBMAX", 0
errno_s_ELIBSCN: db "ELIBSCN", 0
errno_s_ELNRNG: db "ELNRNG", 0
errno_s_ELOOP: db "ELOOP", 0
errno_s_EMEDIUMTYPE: db "EMEDIUMTYPE", 0
errno_s_EMFILE: db "EMFILE", 0
errno_s_EMLINK: db "EMLINK", 0
errno_s_EMSGSIZE: db "EMSGSIZE", 0
errno_s_EMULTIHOP: db "EMULTIHOP", 0
errno_s_ENAMETOOLONG: db "ENAMETOOLONG", 0
errno_s_ENAVAIL: db "ENAVAIL", 0
errno_s_ENETDOWN: db "ENETDOWN", 0
errno_s_ENETRESET: db "ENETRESET", 0
errno_s_ENETUNREACH: db "ENETUNREACH", 0
errno_s_ENFILE: db "ENFILE", 0
errno_s_ENOANO: db "ENOANO", 0
errno_s_ENOBUFS: db "ENOBUFS", 0
errno_s_ENOCSI: db "ENOCSI", 0
errno_s_ENODATA: db "ENODATA", 0
errno_s_ENODEV: db "ENODEV", 0
errno_s_ENOENT: db "ENOENT", 0
errno_s_ENOEXEC: db "ENOEXEC", 0
errno_s_ENOKEY: db "ENOKEY", 0
errno_s_ENOLCK: db "ENOLCK", 0
errno_s_ENOLINK: db "ENOLINK", 0
errno_s_ENOMEDIUM: db "ENOMEDIUM", 0
errno_s_ENOMEM: db "ENOMEM", 0
errno_s_ENOMSG: db "ENOMSG", 0
errno_s_ENONET: db "ENONET", 0
errno_s_ENOPKG: db "ENOPKG", 0
errno_s_ENOPROTOOPT: db "ENOPROTOOPT", 0
errno_s_ENOSPC: db "ENOSPC", 0
errno_s_ENOSR: db "ENOSR", 0
errno_s_ENOSTR: db "ENOSTR", 0
errno_s_ENOSYS: db "ENOSYS", 0
errno_s_ENOTBLK: db "ENOTBLK", 0
errno_s_ENOTCONN: db "ENOTCONN", 0
errno_s_ENOTDIR: db "ENOTDIR", 0
errno_s_ENOTEMPTY: db "ENOTEMPTY", 0
errno_s_ENOTNAM: db "ENOTNAM", 0
errno_s_ENOTRECOVERABLE: db "ENOTRECOVERABLE", 0
errno_s_ENOTSOCK: db "ENOTSOCK", 0
errno_s_ENOTSUP: db "ENOTSUP", 0
errno_s_ENOTTY: db "ENOTTY", 0
errno_s_ENOTUNIQ: db "ENOTUNIQ", 0
errno_s_ENXIO: db "ENXIO", 0
errno_s_EOPNOTSUPP: db "EOPNOTSUPP", 0
errno_s_EOVERFLOW: db "EOVERFLOW", 0
errno_s_EOWNERDEAD: db "EOWNERDEAD", 0
errno_s_EPERM: db "EPERM", 0
errno_s_EPFNOSUPPORT: db "EPFNOSUPPORT", 0
errno_s_EPIPE: db "EPIPE", 0
errno_s_EPROTO: db "EPROTO", 0
errno_s_EPROTONOSUPPORT: db "EPROTONOSUPPORT", 0
errno_s_EPROTOTYPE: db "EPROTOTYPE", 0
errno_s_ERANGE: db "ERANGE", 0
errno_s_EREMCHG: db "EREMCHG", 0
errno_s_EREMOTE: db "EREMOTE", 0
errno_s_EREMOTEIO: db "EREMOTEIO", 0
errno_s_ERESTART: db "ERESTART", 0
errno_s_ERFKILL: db "ERFKILL", 0
errno_s_EROFS: db "EROFS", 0
errno_s_ESHUTDOWN: db "ESHUTDOWN", 0
errno_s_ESOCKTNOSUPPORT: db "ESOCKTNOSUPPORT", 0
errno_s_ESPIPE: db "ESPIPE", 0
errno_s_ESRCH: db "ESRCH", 0
errno_s_ESRMNT: db "ESRMNT", 0
errno_s_ESTALE: db "ESTALE", 0
errno_s_ESTRPIPE: db "ESTRPIPE", 0
errno_s_ETIME: db "ETIME", 0
errno_s_ETIMEDOUT: db "ETIMEDOUT", 0
errno_s_ETOOMANYREFS: db "ETOOMANYREFS", 0
errno_s_ETXTBSY: db "ETXTBSY", 0
errno_s_EUCLEAN: db "EUCLEAN", 0
errno_s_EUNATCH: db "EUNATCH", 0
errno_s_EUSERS: db "EUSERS", 0
errno_s_EWOULDBLOCK: db "EWOULDBLOCK", 0
errno_s_EXDEV: db "EXDEV", 0
errno_s_EXFULL: db "EXFULL", 0

section .data
align 8
errno_names:
    dq errno_s_E2BIG, E2BIG
    dq errno_s_EACCES, EACCES
    dq errno_s_EADDRINUSE, EADDRINUSE
    dq errno_s_EADDRNOTAVAIL, EADDRNOTAVAIL
    dq errno_s_EADV, EADV
    dq errno_s_EAFNOSUPPORT, EAFNOSUPPORT
    dq errno_s_EAGAIN, EAGAIN
    dq errno_s_EALREADY, EALREADY
    dq errno_s_EBADE, EBADE
    dq errno_s_EBADF, EBADF
    dq errno_s_EBADFD, EBADFD
    dq errno_s_EBADMSG, EBADMSG
    dq errno_s_EBADR, EBADR
    dq errno_s_EBADRQC, EBADRQC
    dq errno_s_EBADSLT, EBADSLT
    dq errno_s_EBFONT, EBFONT
    dq errno_s_EBUSY, EBUSY
    dq errno_s_ECANCELED, ECANCELED
    dq errno_s_ECHILD, ECHILD
    dq errno_s_ECHRNG, ECHRNG
    dq errno_s_ECOMM, ECOMM
    dq errno_s_ECONNABORTED, ECONNABORTED
    dq errno_s_ECONNREFUSED, ECONNREFUSED
    dq errno_s_ECONNRESET, ECONNRESET
    dq errno_s_EDEADLK, EDEADLK
    dq errno_s_EDEADLOCK, EDEADLOCK
    dq errno_s_EDESTADDRREQ, EDESTADDRREQ
    dq errno_s_EDOM, EDOM
    dq errno_s_EDOTDOT, EDOTDOT
    dq errno_s_EDQUOT, EDQUOT
    dq errno_s_EEXIST, EEXIST
    dq errno_s_EFAULT, EFAULT
    dq errno_s_EFBIG, EFBIG
    dq errno_s_EHOSTDOWN, EHOSTDOWN
    dq errno_s_EHOSTUNREACH, EHOSTUNREACH
    dq errno_s_EIDRM, EIDRM
    dq errno_s_EILSEQ, EILSEQ
    dq errno_s_EINPROGRESS, EINPROGRESS
    dq errno_s_EINTR, EINTR
    dq errno_s_EINVAL, EINVAL
    dq errno_s_EIO, EIO
    dq errno_s_EISCONN, EISCONN
    dq errno_s_EISDIR, EISDIR
    dq errno_s_EISNAM, EISNAM
    dq errno_s_EKEYEXPIRED, EKEYEXPIRED
    dq errno_s_EKEYREJECTED, EKEYREJECTED
    dq errno_s_EKEYREVOKED, EKEYREVOKED
    dq errno_s_EL2HLT, EL2HLT
    dq errno_s_EL2NSYNC, EL2NSYNC
    dq errno_s_EL3HLT, EL3HLT
    dq errno_s_EL3RST, EL3RST
    dq errno_s_ELIBACC, ELIBACC
    dq errno_s_ELIBBAD, ELIBBAD
    dq errno_s_ELIBEXEC, ELIBEXEC
    dq errno_s_ELIBMAX, ELIBMAX
    dq errno_s_ELIBSCN, ELIBSCN
    dq errno_s_ELNRNG, ELNRNG
    dq errno_s_ELOOP, ELOOP
    dq errno_s_EMEDIUMTYPE, EMEDIUMTYPE
    dq errno_s_EMFILE, EMFILE
    dq errno_s_EMLINK, EMLINK
    dq errno_s_EMSGSIZE, EMSGSIZE
    dq errno_s_EMULTIHOP, EMULTIHOP
    dq errno_s_ENAMETOOLONG, ENAMETOOLONG
    dq errno_s_ENAVAIL, ENAVAIL
    dq errno_s_ENETDOWN, ENETDOWN
    dq errno_s_ENETRESET, ENETRESET
    dq errno_s_ENETUNREACH, ENETUNREACH
    dq errno_s_ENFILE, ENFILE
    dq errno_s_ENOANO, ENOANO
    dq errno_s_ENOBUFS, ENOBUFS
    dq errno_s_ENOCSI, ENOCSI
    dq errno_s_ENODATA, ENODATA
    dq errno_s_ENODEV, ENODEV
    dq errno_s_ENOENT, ENOENT
    dq errno_s_ENOEXEC, ENOEXEC
    dq errno_s_ENOKEY, ENOKEY
    dq errno_s_ENOLCK, ENOLCK
    dq errno_s_ENOLINK, ENOLINK
    dq errno_s_ENOMEDIUM, ENOMEDIUM
    dq errno_s_ENOMEM, ENOMEM
    dq errno_s_ENOMSG, ENOMSG
    dq errno_s_ENONET, ENONET
    dq errno_s_ENOPKG, ENOPKG
    dq errno_s_ENOPROTOOPT, ENOPROTOOPT
    dq errno_s_ENOSPC, ENOSPC
    dq errno_s_ENOSR, ENOSR
    dq errno_s_ENOSTR, ENOSTR
    dq errno_s_ENOSYS, ENOSYS
    dq errno_s_ENOTBLK, ENOTBLK
    dq errno_s_ENOTCONN, ENOTCONN
    dq errno_s_ENOTDIR, ENOTDIR
    dq errno_s_ENOTEMPTY, ENOTEMPTY
    dq errno_s_ENOTNAM, ENOTNAM
    dq errno_s_ENOTRECOVERABLE, ENOTRECOVERABLE
    dq errno_s_ENOTSOCK, ENOTSOCK
    dq errno_s_ENOTSUP, ENOTSUP
    dq errno_s_ENOTTY, ENOTTY
    dq errno_s_ENOTUNIQ, ENOTUNIQ
    dq errno_s_ENXIO, ENXIO
    dq errno_s_EOPNOTSUPP, EOPNOTSUPP
    dq errno_s_EOVERFLOW, EOVERFLOW
    dq errno_s_EOWNERDEAD, EOWNERDEAD
    dq errno_s_EPERM, EPERM
    dq errno_s_EPFNOSUPPORT, EPFNOSUPPORT
    dq errno_s_EPIPE, EPIPE
    dq errno_s_EPROTO, EPROTO
    dq errno_s_EPROTONOSUPPORT, EPROTONOSUPPORT
    dq errno_s_EPROTOTYPE, EPROTOTYPE
    dq errno_s_ERANGE, ERANGE
    dq errno_s_EREMCHG, EREMCHG
    dq errno_s_EREMOTE, EREMOTE
    dq errno_s_EREMOTEIO, EREMOTEIO
    dq errno_s_ERESTART, ERESTART
    dq errno_s_ERFKILL, ERFKILL
    dq errno_s_EROFS, EROFS
    dq errno_s_ESHUTDOWN, ESHUTDOWN
    dq errno_s_ESOCKTNOSUPPORT, ESOCKTNOSUPPORT
    dq errno_s_ESPIPE, ESPIPE
    dq errno_s_ESRCH, ESRCH
    dq errno_s_ESRMNT, ESRMNT
    dq errno_s_ESTALE, ESTALE
    dq errno_s_ESTRPIPE, ESTRPIPE
    dq errno_s_ETIME, ETIME
    dq errno_s_ETIMEDOUT, ETIMEDOUT
    dq errno_s_ETOOMANYREFS, ETOOMANYREFS
    dq errno_s_ETXTBSY, ETXTBSY
    dq errno_s_EUCLEAN, EUCLEAN
    dq errno_s_EUNATCH, EUNATCH
    dq errno_s_EUSERS, EUSERS
    dq errno_s_EWOULDBLOCK, EWOULDBLOCK
    dq errno_s_EXDEV, EXDEV
    dq errno_s_EXFULL, EXFULL
    dq 0, 0

align 8
errno_codes:
    dq errno_s_EPERM, EPERM
    dq errno_s_ENOENT, ENOENT
    dq errno_s_ESRCH, ESRCH
    dq errno_s_EINTR, EINTR
    dq errno_s_EIO, EIO
    dq errno_s_ENXIO, ENXIO
    dq errno_s_E2BIG, E2BIG
    dq errno_s_ENOEXEC, ENOEXEC
    dq errno_s_EBADF, EBADF
    dq errno_s_ECHILD, ECHILD
    dq errno_s_EAGAIN, EAGAIN
    dq errno_s_ENOMEM, ENOMEM
    dq errno_s_EACCES, EACCES
    dq errno_s_EFAULT, EFAULT
    dq errno_s_ENOTBLK, ENOTBLK
    dq errno_s_EBUSY, EBUSY
    dq errno_s_EEXIST, EEXIST
    dq errno_s_EXDEV, EXDEV
    dq errno_s_ENODEV, ENODEV
    dq errno_s_ENOTDIR, ENOTDIR
    dq errno_s_EISDIR, EISDIR
    dq errno_s_EINVAL, EINVAL
    dq errno_s_ENFILE, ENFILE
    dq errno_s_EMFILE, EMFILE
    dq errno_s_ENOTTY, ENOTTY
    dq errno_s_ETXTBSY, ETXTBSY
    dq errno_s_EFBIG, EFBIG
    dq errno_s_ENOSPC, ENOSPC
    dq errno_s_ESPIPE, ESPIPE
    dq errno_s_EROFS, EROFS
    dq errno_s_EMLINK, EMLINK
    dq errno_s_EPIPE, EPIPE
    dq errno_s_EDOM, EDOM
    dq errno_s_ERANGE, ERANGE
    dq errno_s_EDEADLOCK, EDEADLOCK
    dq errno_s_ENAMETOOLONG, ENAMETOOLONG
    dq errno_s_ENOLCK, ENOLCK
    dq errno_s_ENOSYS, ENOSYS
    dq errno_s_ENOTEMPTY, ENOTEMPTY
    dq errno_s_ELOOP, ELOOP
    dq errno_s_ENOMSG, ENOMSG
    dq errno_s_EIDRM, EIDRM
    dq errno_s_ECHRNG, ECHRNG
    dq errno_s_EL2NSYNC, EL2NSYNC
    dq errno_s_EL3HLT, EL3HLT
    dq errno_s_EL3RST, EL3RST
    dq errno_s_ELNRNG, ELNRNG
    dq errno_s_EUNATCH, EUNATCH
    dq errno_s_ENOCSI, ENOCSI
    dq errno_s_EL2HLT, EL2HLT
    dq errno_s_EBADE, EBADE
    dq errno_s_EBADR, EBADR
    dq errno_s_EXFULL, EXFULL
    dq errno_s_ENOANO, ENOANO
    dq errno_s_EBADRQC, EBADRQC
    dq errno_s_EBADSLT, EBADSLT
    dq errno_s_EBFONT, EBFONT
    dq errno_s_ENOSTR, ENOSTR
    dq errno_s_ENODATA, ENODATA
    dq errno_s_ETIME, ETIME
    dq errno_s_ENOSR, ENOSR
    dq errno_s_ENONET, ENONET
    dq errno_s_ENOPKG, ENOPKG
    dq errno_s_EREMOTE, EREMOTE
    dq errno_s_ENOLINK, ENOLINK
    dq errno_s_EADV, EADV
    dq errno_s_ESRMNT, ESRMNT
    dq errno_s_ECOMM, ECOMM
    dq errno_s_EPROTO, EPROTO
    dq errno_s_EMULTIHOP, EMULTIHOP
    dq errno_s_EDOTDOT, EDOTDOT
    dq errno_s_EBADMSG, EBADMSG
    dq errno_s_EOVERFLOW, EOVERFLOW
    dq errno_s_ENOTUNIQ, ENOTUNIQ
    dq errno_s_EBADFD, EBADFD
    dq errno_s_EREMCHG, EREMCHG
    dq errno_s_ELIBACC, ELIBACC
    dq errno_s_ELIBBAD, ELIBBAD
    dq errno_s_ELIBSCN, ELIBSCN
    dq errno_s_ELIBMAX, ELIBMAX
    dq errno_s_ELIBEXEC, ELIBEXEC
    dq errno_s_EILSEQ, EILSEQ
    dq errno_s_ERESTART, ERESTART
    dq errno_s_ESTRPIPE, ESTRPIPE
    dq errno_s_EUSERS, EUSERS
    dq errno_s_ENOTSOCK, ENOTSOCK
    dq errno_s_EDESTADDRREQ, EDESTADDRREQ
    dq errno_s_EMSGSIZE, EMSGSIZE
    dq errno_s_EPROTOTYPE, EPROTOTYPE
    dq errno_s_ENOPROTOOPT, ENOPROTOOPT
    dq errno_s_EPROTONOSUPPORT, EPROTONOSUPPORT
    dq errno_s_ESOCKTNOSUPPORT, ESOCKTNOSUPPORT
    dq errno_s_ENOTSUP, ENOTSUP
    dq errno_s_EPFNOSUPPORT, EPFNOSUPPORT
    dq errno_s_EAFNOSUPPORT, EAFNOSUPPORT
    dq errno_s_EADDRINUSE, EADDRINUSE
    dq errno_s_EADDRNOTAVAIL, EADDRNOTAVAIL
    dq errno_s_ENETDOWN, ENETDOWN
    dq errno_s_ENETUNREACH, ENETUNREACH
    dq errno_s_ENETRESET, ENETRESET
    dq errno_s_ECONNABORTED, ECONNABORTED
    dq errno_s_ECONNRESET, ECONNRESET
    dq errno_s_ENOBUFS, ENOBUFS
    dq errno_s_EISCONN, EISCONN
    dq errno_s_ENOTCONN, ENOTCONN
    dq errno_s_ESHUTDOWN, ESHUTDOWN
    dq errno_s_ETOOMANYREFS, ETOOMANYREFS
    dq errno_s_ETIMEDOUT, ETIMEDOUT
    dq errno_s_ECONNREFUSED, ECONNREFUSED
    dq errno_s_EHOSTDOWN, EHOSTDOWN
    dq errno_s_EHOSTUNREACH, EHOSTUNREACH
    dq errno_s_EALREADY, EALREADY
    dq errno_s_EINPROGRESS, EINPROGRESS
    dq errno_s_ESTALE, ESTALE
    dq errno_s_EUCLEAN, EUCLEAN
    dq errno_s_ENOTNAM, ENOTNAM
    dq errno_s_ENAVAIL, ENAVAIL
    dq errno_s_EISNAM, EISNAM
    dq errno_s_EREMOTEIO, EREMOTEIO
    dq errno_s_EDQUOT, EDQUOT
    dq errno_s_ENOMEDIUM, ENOMEDIUM
    dq errno_s_EMEDIUMTYPE, EMEDIUMTYPE
    dq errno_s_ECANCELED, ECANCELED
    dq errno_s_ENOKEY, ENOKEY
    dq errno_s_EKEYEXPIRED, EKEYEXPIRED
    dq errno_s_EKEYREVOKED, EKEYREVOKED
    dq errno_s_EKEYREJECTED, EKEYREJECTED
    dq errno_s_EOWNERDEAD, EOWNERDEAD
    dq errno_s_ENOTRECOVERABLE, ENOTRECOVERABLE
    dq errno_s_ERFKILL, ERFKILL
    dq 0, 0
