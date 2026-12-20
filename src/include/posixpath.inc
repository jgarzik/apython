; include/posixpath.inc - the private ABI between posix.asm, posixpath.asm and
; the other callers of posix_path_arg
;
; posixpath.asm turns one argument into a NUL-terminated C string; posix.asm,
; posixdir.asm and modules/io.asm consume what it hands back.  The release
; macro and the accepted-kind constants are what the two halves have to agree
; on, so they live here rather than in either of them -- the same arrangement
; sre.inc, eventloop.inc and listsort.inc already use.

%ifndef POSIXPATH_INC
%define POSIXPATH_INC

; Which kinds a caller takes, for the refusal's wording.  CPython lists the
; kinds THAT function accepts, and they differ.
POSIX_PATH_KIND_PLAIN   equ 0
POSIX_PATH_KIND_FD      equ 1
POSIX_PATH_KIND_FD_NONE equ 2

;; ============================================================================
;; posix_path_arg(rdi = Value) -> rax = const char *, rdx = an object the
;;   caller must release, or 0
;;
;; str, bytes, and anything with __fspath__.  Every PyStrObject and
;; PyBytesObject here is NUL-terminated, so for those two the pointer is the
;; caller's own path with no copy and rdx comes back 0.
;;
;; __fspath__ allocates a new str or bytes; the returned pointer points into
;; it, and rdx returns that owned object so the caller keeps it alive until
;; done and releases it with POSIX_PATH_DONE / POSIX_PATH_CHECK_RET.
;;
;; POSIX_PATH_DONE is the release, and it belongs immediately after the
;; syscall: by then the kernel has copied the path out.  A caller whose error
;; names the path uses POSIX_PATH_CHECK_RET instead, which releases it on both
;; arms.
;;
;; An embedded NUL is refused: the syscall would silently see a shorter path,
;; and CPython raises ValueError for exactly this.
;;
;; EVERY refusal answers rax = 0 with the exception already pending, and none
;; of them raises: not a bad type, not an embedded NUL, not a __fspath__ that
;; raised, not a __fspath__ that handed back something that is not a path.
;; Its docblock carries `Fails: 0`, so every caller writes `ERR_NULL .fail`,
;; and .fail still has to clean up and return 0 itself.
;;
;; Returns 0 rather than raising so two-path callers (rename, symlink, link,
;; putenv) can release the first resolved path on error instead of leaking it
;; when the second conversion fails.
;; ============================================================================
%macro POSIX_PATH_DONE 1        ; %1 = a frame slot holding what rdx returned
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

;; The check and the release, in the order they have to happen: the errno
;; check names the RESOLVED path, so the release cannot come first -- CPython
;; reports "No such file or directory: '/tmp/x'", not the PathLike object that
;; produced it.  The OSError is recorded through set_oserror_owned, which
;; releases the resolved path as it does so, and control goes to the caller's
;; error exit.  On success it falls through with the path released.
%macro POSIX_PATH_CHECK_RET 4   ; %1 = result, %2 = the original Value,
                                ; %3 = the slot holding the resolved path,
                                ; %4 = the error exit
    cmp %1, -4095
    jb %%ok
    mov rdi, %1
    neg rdi
    mov rsi, %2
    mov rdx, %3
    call set_oserror_owned
    mov qword %3, 0             ; released there; the exit must not again
    jmp %4
%%ok:
    POSIX_PATH_DONE %3
%endmacro

; ID_ARG "uid", .fail -- the Value in rdi as a uid or a gid, in rax.
%macro ID_ARG 2                 ; %1 = the name for the messages, %2 = the
                                ; caller's error exit
    extern posix_id_arg
    CSTRING rsi, %1
    call posix_id_arg           ; err: -2 checked below
    cmp rax, -2
    je %2
%endmacro

%endif ; POSIXPATH_INC
