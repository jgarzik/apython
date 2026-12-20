; iomod.asm - the _io built-in module
;
; CPython implements _io in C and ships Lib/_pyio.py as a Python replica of
; it.  This is the split the same way round: what needs the machine -- the
; type objects the rest of the stack subclasses, and the exception the whole
; module raises -- lives here, and the buffering and text layers live in
; lib/_pyio.py, which is CPython's own code with the parts this interpreter
; does not need removed.
;
; The four base types are near-empty on purpose.  They exist because
; Lib/io.py writes
;
;     class IOBase(_io._IOBase, metaclass=abc.ABCMeta): ...
;
; for each of them, and because _compression, tarfile and gzip subclass the
; public names in turn.  Making them heaptypes with type_from_parts rather
; than hand-written static tables is what lets a metaclass, a __dict__ and
; abc.register all work without four more tables to keep in step.

%include "macros.inc"
%include "object.inc"
%include "posix.inc"
%include "io.inc"
%include "attach.inc"
%include "posixpath.inc"
%include "errno.inc"


; --- from io_bytesio.asm / io_stringio.asm ---
extern mem_fits
extern dict_set
extern dict_set_str
extern bytesio_check
extern io_make_bytesio
extern im_n_BytesIO
extern im_n_flush
extern io_make_stringio
extern im_n_StringIO
extern io_make_buffered_types
extern io_make_text_types

extern dict_new
extern str_from_cstr_heap
extern module_new
extern builtin_func_new
extern obj_decref
extern obj_incref
extern tuple_new
extern type_from_parts
extern set_exception
extern posix_path_arg
extern exc_TypeError_type
extern exc_OSError_type
extern exc_ValueError_type
extern exc_BlockingIOError_type
extern exc_BufferError_type
extern str_type

; The buffer size Lib/io.py exports and _pyio's open() defaults to.  CPython
; picks it from the file's st_blksize when that is larger; this is its floor
; and the value every caller sees when it is not.
IO_DEFAULT_BUFFER_SIZE equ 8192

; EAGAIN, the one read/write error that is not an error: on a non-blocking
; descriptor it means "nothing yet", and CPython answers None rather than
; raising so the caller can tell it apart from EOF.
S_IFMT  equ 0o170000
S_IFDIR equ 0o040000

section .rodata

; The module the assembly registers is _iocore, not _io.  _io is the whole
; surface CPython's Lib/io.py imports -- TextIOWrapper, the buffered classes,
; open -- and half of that is Python; lib/_io.py is where the two halves are
; put together.  The types still say _io in their __module__ and their repr,
; because that is where a program finds them and what CPython prints.
im_name:            db "_iocore", 0
global im_modattr
im_modattr:         db "_io", 0
im_n_IOBase:        db "_IOBase", 0
im_n_RawIOBase:     db "_RawIOBase", 0
im_n_BufferedIOBase: db "_BufferedIOBase", 0
im_n_TextIOBase:    db "_TextIOBase", 0
im_n_Unsupported:   db "UnsupportedOperation", 0
im_n_BlockingIO:    db "BlockingIOError", 0
im_n_BytesIOBuf:    db "_BytesIOBuffer", 0
im_n_freeze_type:   db "_freeze_type", 0
im_n_opaque_type:   db "_opaque_type", 0
im_n_opaque_base:   db "_opaque_base_type", 0
im_n_none_if_unset: db "_none_if_unset", 0
im_n_final_type:    db "_final_type", 0
global im_n_reduce
im_n_reduce:        db "__reduce__", 0
global im_n_reduce_ex
im_n_reduce_ex:     db "__reduce_ex__", 0
im_n_defbufsize:    db "DEFAULT_BUFFER_SIZE", 0
im_n_text_encoding: db "text_encoding", 0
global im_n_module
im_n_module:        db "__module__", 0
im_n_qualname:      db "__qualname__", 0
im_v_locale:        db "locale", 0

section .text

;; ============================================================================
;; io_new_class(rdi = name cstr, rsi = bases tuple or NULL) -> rax = type
;;
;; A class with an empty body, built the way `class X(B): pass` is.  __module__
;; is set to "_io" in the namespace rather than patched afterwards, because
;; that is where type_from_parts reads it and where repr() looks.
;; ============================================================================
INT_NAME  equ 8
INT_BASES equ 16
INT_NS    equ 24
INT_S1    equ 32            ; S1/S2: key and value strings, then the result
INT_S2    equ 40
INT_FRAME equ 48            ; + 0 pushes = 48, 16-aligned

DEF_FUNC_LOCAL io_new_class, INT_FRAME
    mov [rbp - INT_BASES], rsi
    call str_from_cstr_heap
    mov [rbp - INT_NAME], rax

    call dict_new
    test rax, rax
    jz .int_fail
    mov [rbp - INT_NS], rax

    ; namespace["__module__"] = "_io"
    lea rdi, [rel im_n_module]
    call str_from_cstr_heap
    mov [rbp - INT_S1], rax
    lea rdi, [rel im_modattr]
    call str_from_cstr_heap
    mov [rbp - INT_S2], rax
    mov rdi, [rbp - INT_NS]
    mov rsi, [rbp - INT_S1]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - INT_S2]
    call obj_decref
    mov rdi, [rbp - INT_S1]
    call obj_decref

    ; namespace["__qualname__"] = the name itself
    lea rdi, [rel im_n_qualname]
    call str_from_cstr_heap
    mov [rbp - INT_S1], rax
    mov rdi, [rbp - INT_NS]
    mov rsi, rax
    mov rdx, [rbp - INT_NAME]
    call dict_set_str
    mov rdi, [rbp - INT_S1]
    call obj_decref

    mov rdi, [rbp - INT_NAME]
    mov rsi, [rbp - INT_BASES]
    mov rdx, [rbp - INT_NS]
    call type_from_parts
    ; The namespace is NOT released here: type_from_parts takes it over as
    ; tp_dict without an incref, so a decref frees the type's own dict out
    ; from under it and the next dict allocated lands on top of it.
    mov [rbp - INT_S1], rax
    mov rdi, [rbp - INT_NAME]
    call obj_decref
    mov rax, [rbp - INT_S1]
    leave
    ret
.int_fail:
    xor eax, eax
    leave
    ret
END_FUNC io_new_class

;; ============================================================================
;; io_new_type(rdi = name cstr, rsi = bases tuple or NULL) -> rax = type
;;
;; The same for what CPython has as a type in C.
;; ============================================================================
DEF_FUNC_LOCAL io_new_type
    call io_new_class
    push rax
    push rax
    mov rdi, rax
    extern type_name_module
    call type_name_module
    pop rax
    pop rcx
    leave
    ret
END_FUNC io_new_type

;; ============================================================================
;; io_bases1(rdi = a type) -> rax = a one-element tuple holding it
;; io_bases2(rdi, rsi = two types) -> rax = a two-element tuple
;;
;; type_from_parts takes ownership of nothing, but the tuple holds strong
;; references, so each base is increfed on the way in.
;; ============================================================================
global io_bases1
DEF_FUNC io_bases1
    push rbx
    push r12
    mov rbx, rdi
    mov edi, 1
    call tuple_new
    mov r12, rax
    mov rdi, rbx
    call obj_incref
    mov rax, [r12 + PyTupleObject.ob_item]
    mov [rax], rbx
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC io_bases1

;; io_bases2(rdi = type1, rsi = type2) -> rax = two-element bases tuple
DEF_FUNC_LOCAL io_bases2
    push rbx
    push r12
    push r13
    sub rsp, 8                  ; 3 pushes + 8 = 32, and rsp stays aligned
    mov rbx, rdi
    mov r13, rsi
    mov edi, 2
    call tuple_new
    mov r12, rax
    mov rdi, rbx
    call obj_incref
    mov rdi, r13
    call obj_incref
    mov rax, [r12 + PyTupleObject.ob_item]
    mov [rax], rbx
    mov [rax + 8], r13
    mov rax, r12
    add rsp, 8
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC io_bases2

;; ============================================================================
;; _io.text_encoding(encoding, stacklevel=2) -> str
;;
;; CPython's helper for "the caller did not say": it hands back the encoding
;; it was given, and "locale" when that was None.  Every open() in the stdlib
;; that takes an encoding= routes through it, which is why it is here and not
;; in the Python layer.
;; ============================================================================
DEF_FUNC_LOCAL io_text_encoding_fn
    test rsi, rsi
    jz .te_argerr
    mov rax, [rdi]
    test rax, rax
    jz .te_default
    LOAD_NONE rcx
    cmp rax, rcx
    je .te_default
    mov rdi, rax
    call obj_incref
    leave
    ret
.te_default:
    extern main_sysflags
    lea rdi, [rel im_v_locale]
    cmp byte [rel main_sysflags + SF_UTF8_MODE], 0
    je .te_ret_cstr
    CSTRING rdi, "utf-8"
.te_ret_cstr:
    call str_from_cstr_heap
    leave
    ret
.te_argerr:
    SET_EXC exc_TypeError_type, "text_encoding expected at least 1 argument, got 0"
    leave
    ret
END_FUNC io_text_encoding_fn

;; ============================================================================
;; io_module_create() -> rax = the _io module object
;; ============================================================================
IMC_ENT   equ 8
IMC_KEY   equ 16
IMC_BASE  equ 24
IMC_S1    equ 32            ; the old r13 type, across an IO_ADD_OBJ
IMC_FRAME equ 40            ; + 3 pushes = 64, 16-aligned

%macro IO_ADD_OBJ 2         ; %1 = name symbol, %2 = an owned object in a reg
    mov [rbp - IMC_ENT], %2
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - IMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - IMC_ENT]
    call dict_set
    mov rdi, [rbp - IMC_ENT]
    call obj_decref
    mov rdi, [rbp - IMC_KEY]
    call obj_decref
%endmacro

%macro IO_ADD_INT 2         ; %1 = name symbol, %2 = the value
    mov rdi, %2
    V_PACK_I64 rdi, rcx
    mov [rbp - IMC_ENT], rdi
    lea rdi, [rel %1]
    call str_from_cstr_heap
    mov [rbp - IMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - IMC_ENT]
    call dict_set
    mov rax, [rbp - IMC_ENT]
    DECREF_V rax, rcx           ; V_PACK_I64 may have boxed it
    mov rdi, [rbp - IMC_KEY]
    call obj_decref
%endmacro

;; io_module_create() -> rax = the _iocore module object
global io_module_create
DEF_FUNC io_module_create, IMC_FRAME
    push rbx
    push r12
    push r13

    call dict_new
    mov r12, rax                ; r12 = module dict

    ; _IOBase(object), then the three that derive from it.
    lea rdi, [rel im_n_IOBase]
    xor esi, esi
    call io_new_type
    mov rbx, rax                ; rbx = _IOBase, one reference kept here
    ; The context-manager pair goes on _IOBase itself: see iobase_enter_fn.
    mov rdi, [rbx + PyTypeObject.tp_dict]
    lea rsi, [rel im_n_enter]
    lea rdx, [rel iobase_enter_fn]
    call io_add_method
    mov rdi, [rbx + PyTypeObject.tp_dict]
    lea rsi, [rel im_n_exit]
    lea rdx, [rel iobase_exit_fn]
    call io_add_method
    mov rdi, [rbx + PyTypeObject.tp_dict]
    lea rsi, [rel im_n_del]
    lea rdx, [rel iobase_del_fn]
    call io_add_method
    ; Stamp the owner and the kind on everything the dict holds, as every type
    ; built in src/methods/init.asm is stamped.  Without it a method here is
    ; indistinguishable from a module-level function: same type, same
    ; func_kind, no owner -- so nothing could tell that `FileIO.read` is a
    ; descriptor and `len` is not.  It is also what installs the receiver
    ; check builtin_func_call makes, and what makes the repr read as a
    ; method's.
    mov rdi, rbx
    extern type_stamp_methods
    call type_stamp_methods
    ; Propagate TYPE_FLAG_HAS_DEL before any subclass (_RawIOBase, FileIO,
    ; _BufferedIOBase, _TextIOBase, io.IOBase) is constructed.
    mov rdi, rbx
    extern type_refresh_attr_flags
    call type_refresh_attr_flags
    mov rdi, rbx
    call obj_incref
    IO_ADD_OBJ im_n_IOBase, rbx

    mov rdi, rbx
    call io_bases1
    mov [rbp - IMC_BASE], rax
    lea rdi, [rel im_n_RawIOBase]
    mov rsi, rax
    call io_new_type
    mov r13, rax
    mov rdi, [rbp - IMC_BASE]
    call obj_decref
    mov rdi, r13
    call obj_incref             ; IO_ADD_OBJ consumes a reference; FileIO
    IO_ADD_OBJ im_n_RawIOBase, r13   ; still needs the type as its base

    ; FileIO is built here, while _RawIOBase is still in r13 and has not been
    ; handed to the module dict yet.
    mov rdi, r13
    call io_make_fileio
    mov [rbp - IMC_S1], r13 ; _RawIOBase, the extra reference above
    mov r13, rax
    IO_ADD_OBJ im_n_FileIO, r13
    mov rdi, [rbp - IMC_S1]
    call obj_decref

    mov rdi, rbx
    call io_bases1
    mov [rbp - IMC_BASE], rax
    lea rdi, [rel im_n_BufferedIOBase]
    mov rsi, rax
    call io_new_type
    mov r13, rax
    mov rdi, [rbp - IMC_BASE]
    call obj_decref
    mov rdi, r13
    call obj_incref             ; BytesIO needs it as a base after the add
    IO_ADD_OBJ im_n_BufferedIOBase, r13

    mov rdi, r13
    call io_make_bytesio
    mov [rbp - IMC_S1], r13
    mov r13, rax
    IO_ADD_OBJ im_n_BytesIO, r13

    ; Build BufferedReader, BufferedWriter, BufferedRandom over _BufferedIOBase
    mov rdi, [rbp - IMC_S1]
    mov rsi, r12
    call io_make_buffered_types
    mov rdi, [rbp - IMC_S1]
    call obj_decref

    mov rdi, rbx
    call io_bases1
    mov [rbp - IMC_BASE], rax
    lea rdi, [rel im_n_TextIOBase]
    mov rsi, rax
    call io_new_type
    mov r13, rax
    mov rdi, [rbp - IMC_BASE]
    call obj_decref
    mov rdi, r13
    call obj_incref             ; StringIO needs _TextIOBase as its base
    IO_ADD_OBJ im_n_TextIOBase, r13

    mov rdi, r13
    call io_make_stringio
    mov [rbp - IMC_S1], r13
    mov r13, rax
    IO_ADD_OBJ im_n_StringIO, r13

    ; Build IncrementalNewlineDecoder and TextIOWrapper over _TextIOBase
    mov rdi, [rbp - IMC_S1]
    mov rsi, r12
    call io_make_text_types
    mov rdi, [rbp - IMC_S1]
    call obj_decref

    mov rdi, rbx
    call obj_decref             ; the reference io_new_type handed back

    ; UnsupportedOperation derives from BOTH OSError and ValueError, which is
    ; not decoration: code that has never heard of io catches one or the other
    ; -- a seek on a pipe must look like an OSError, and a bad argument like a
    ; ValueError.
    lea rdi, [rel exc_OSError_type]
    lea rsi, [rel exc_ValueError_type]
    call io_bases2
    mov [rbp - IMC_BASE], rax
    lea rdi, [rel im_n_Unsupported]
    mov rsi, rax
    call io_new_class
    mov r13, rax
    mov [rel io_unsupported_type], rax   ; the raise sites in FileIO need it
    mov rdi, [rbp - IMC_BASE]
    call obj_decref
    mov rdi, r13
    call obj_incref             ; one reference stays in the global, immortal
    IO_ADD_OBJ im_n_Unsupported, r13

    ; BlockingIOError is an ordinary builtin exception; _io re-exports it so
    ; that `from _io import BlockingIOError` works as it does in CPython.
    lea rax, [rel exc_BlockingIOError_type]
    INCREF rax
    IO_ADD_OBJ im_n_BlockingIO, rax

    extern bytesiobuf_type
    lea rax, [rel bytesiobuf_type]
    INCREF rax
    IO_ADD_OBJ im_n_BytesIOBuf, rax

    IO_ADD_INT im_n_defbufsize, IO_DEFAULT_BUFFER_SIZE

    MODULE_ADD_FUNC io_text_encoding_fn, im_n_text_encoding
    MODULE_ADD_FUNC io_freeze_type_fn, im_n_freeze_type
    MODULE_ADD_FUNC io_opaque_type_fn, im_n_opaque_type
    MODULE_ADD_FUNC io_opaque_base_type_fn, im_n_opaque_base
    MODULE_ADD_FUNC io_final_type_fn, im_n_final_type
    MODULE_ADD_FUNC io_none_if_unset_fn, im_n_none_if_unset

    lea rdi, [rel im_name]
    call str_from_cstr_heap
    mov [rbp - IMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov r13, rax
    mov rdi, [rbp - IMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref             ; module_new took its own reference

    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC io_module_create

;; ============================================================================
;; _io.FileIO -- the raw layer.  One syscall per call, no buffering, bytes
;; only; everything above it is built out of read/readinto/write/seek.
;;
;; FileIO is a heaptype over _RawIOBase with a patched tp_basicsize, not a
;; static table: type_call allocates tp_basicsize and zero-fills it, so the
;; fields past PyInstanceObject's layout cost one patched number and the type
;; still behaves like a class -- subclassable, with a __dict__, and reachable
;; from a metaclass.
;;
;; name, mode and closed live in that __dict__ rather than behind properties.
;; Reading them is identical; writing one is possible where CPython refuses.
;; ============================================================================

extern sys_open
extern sys_close
extern sys_lseek
extern sys_fstat
extern sys_ftruncate
extern sys_ioctl
extern ap_malloc
extern ap_free
extern ap_realloc
extern bytes_from_data
extern obj_as_index
extern int_is_integer
extern bool_true
extern bool_false
extern obj_is_true
extern obj_getattr_opt
extern str_data_cmp
extern obj_repr
extern str_concat
extern dict_get
extern property_type
extern property_construct

section .rodata

im_n_FileIO:     db "FileIO", 0
global im_n_init
im_n_init:       db "__init__", 0
im_n_repr:       db "__repr__", 0
global im_n_enter
im_n_enter:      db "__enter__", 0
global im_n_exit
im_n_exit:       db "__exit__", 0
im_n_del:        db "__del__", 0
im_n_dealloc_warn: db "_dealloc_warn", 0
global im_n_read
im_n_read:       db "read", 0
im_n_readall:    db "readall", 0
global im_n_readinto
im_n_readinto:   db "readinto", 0
global im_n_write
im_n_write:      db "write", 0
global im_n_seek
im_n_seek:       db "seek", 0
global im_n_tell
im_n_tell:       db "tell", 0
global im_n_truncate
im_n_truncate:   db "truncate", 0
global im_n_close
im_n_close:      db "close", 0
im_n_fileno:     db "fileno", 0
im_n_isatty:     db "isatty", 0
global im_n_readable
im_n_readable:   db "readable", 0
global im_n_writable
im_n_writable:   db "writable", 0
global im_n_seekable
im_n_seekable:   db "seekable", 0
im_a_name:       db "name", 0
im_a_mode:       db "mode", 0
global im_a_closed
im_a_closed:     db "closed", 0
im_a_closefd:    db "closefd", 0
im_a_blksize:    db "_blksize", 0
im_rw_prefix:    db "unclosed file ", 0
im_repr_open:    db "<_io.FileIO name=", 0
im_repr_fd:      db "<_io.FileIO fd=", 0
im_repr_mid:     db " mode='", 0
im_repr_end:     db "' closefd=True>", 0
im_repr_end_f:   db "' closefd=False>", 0
im_repr_closed:  db "<_io.FileIO [closed]>", 0
im_default_mode: db "rb", 0
im_mode_rbp:     db "rb+", 0
im_mode_wb:      db "wb", 0
im_mode_ab:      db "ab", 0
im_mode_abp:     db "ab+", 0
im_mode_xb:      db "xb", 0
im_mode_xbp:     db "xb+", 0
io_msg_not:      db ", not ", 0
io_msg_int:      db "int", 0
global io_msg_readinto
io_msg_readinto: db "readinto() argument 1 must be read-write bytes-like object", 0
io_msg_modetype: db "FileIO() argument 'mode' must be str", 0
io_msg_filetype: db "expected str, bytes or os.PathLike object", 0
io_msg_badmode:  db "invalid mode: ", 0
io_msg_onemode:  db "Must have exactly one of create/read/write/append mode and at most one plus", 0
global io_msg_binto
io_msg_binto:    db "readinto() argument must be read-write bytes-like object", 0
global io_msg_negseek
io_msg_negseek:  db "negative seek value ", 0
global io_msg_negsize
io_msg_negsize:  db "negative size value ", 0
global io_msg_whence
io_msg_whence:   db "invalid whence (", 0
global io_msg_whence2
io_msg_whence2:  db ", should be 0, 1 or 2)", 0

section .bss

section .rodata

section .text

;; ============================================================================
;; fileio_check(rdi = self) -> rax = the fd
;; Fails: -1
;;
;; Every operation on a closed file is a ValueError, which is what the
;; buffered layer above relies on to notice a double close.  An open file
;; costs one test and keeps every register but rax, which is what lets its
;; callers hold their arguments across it.
;; ============================================================================
DEF_FUNC_BARE_LOCAL fileio_check
    test qword [rdi + PyFileIOObject.fio_flags], FIO_OPEN
    jz .closed
    mov rax, [rdi + PyFileIOObject.fio_fd]
    ret
.closed:
    push rbp
    mov rbp, rsp
    and rsp, -16                ; some callers arrive with a push outstanding
    SET_EXC exc_ValueError_type, "I/O operation on closed file"
    mov rax, -1
    leave
    ret
END_FUNC fileio_check


;; ============================================================================
;; io_set_typename(rdi = exception type, rsi = prefix cstr, rdx = an object)
;;   -> rax = 0, with the exception pending
;;
;; Builds "<prefix>, not <typename>" and makes it the pending exception.
;; CPython names the type it was handed in every one of these messages, and
;; the name is the useful half: "must be read-write bytes-like object" leaves
;; the caller guessing what was wrong with what they passed.
;;
;; ============================================================================
section .text

;; io_set_typename(rdi = exc type, rsi = prefix cstr, rdx = Value) -> rax = 0
DEF_FUNC_LOCAL io_set_typename, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi                ; the exception type
    mov r12, rdx                ; the object
    xor r13d, r13d              ; plain
    jmp io_set_typename_common
END_FUNC io_set_typename

;; The same, with the name in quotes.  CPython is not consistent about it --
;; "must be str, not int" but "a bytes-like object is required, not 'str'" --
;; and the wording is what a caller sees, so both forms are here.
;; io_set_typename_q(the same three) -> rax = 0, with the exception pending
DEF_FUNC_LOCAL io_set_typename_q, 8            ; 3 pushes, so rsp is 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rdx
    mov r13d, 1
io_set_typename_common:

    TS_LEA rdi, ts_errbuf
    mov edx, 200
    call io_copy_bounded        ; rax = one past the prefix

    lea rsi, [rel io_msg_not]
    mov rdi, rax
    mov edx, 24
    call io_copy_bounded

    ; The type name, from the type itself: an int subclass reports its own
    ; name, which is what CPython prints too.
    mov rsi, r12
    V_TEST_PTR rsi, rcx
    ja .irt_unknown
    mov rsi, [rsi + PyObject.ob_type]
    mov rsi, [rsi + PyTypeObject.tp_name]
    jmp .irt_have_name
.irt_unknown:
    lea rsi, [rel io_msg_int]
.irt_have_name:
    push rsi
    test r13d, r13d
    jz .irt_no_quote
    mov byte [rax], 0x27        ; an apostrophe
    inc rax
.irt_no_quote:
    pop rsi
    mov rdi, rax
    mov edx, 30
    call io_copy_bounded
    test r13d, r13d
    jz .irt_no_quote2
    mov byte [rax], 0x27
    inc rax
.irt_no_quote2:
    mov byte [rax], 0

    mov rdi, rbx
    TS_LEA rsi, ts_errbuf
    call set_exception
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC io_set_typename_q

;; io_copy_bounded(rdi = dest, rsi = src cstr, rdx = max) -> rax = the NUL
global io_copy_bounded
DEF_FUNC io_copy_bounded
    xor ecx, ecx
.icb_loop:
    cmp rcx, rdx
    jge .icb_done
    mov al, [rsi + rcx]
    test al, al
    jz .icb_done
    mov [rdi + rcx], al
    inc rcx
    jmp .icb_loop
.icb_done:
    lea rax, [rdi + rcx]
    mov byte [rax], 0
    leave
    ret
END_FUNC io_copy_bounded


;; ============================================================================
;; io_set_number(rdi = exception type, rsi = prefix cstr, rdx = the value)
;;   -> rax = 0, with the exception pending
;;
;; "negative seek value -1" -- the number is the useful half, and CPython
;; prints it in every one of these.
;; ============================================================================
global io_set_number
DEF_FUNC io_set_number
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rdx
    TS_LEA rdi, ts_errbuf
    mov edx, 200
    call io_copy_bounded
    mov rdi, rax
    mov rsi, r12
    call io_append_i64
    mov rdi, rbx
    TS_LEA rsi, ts_errbuf
    call set_exception
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC io_set_number

;; io_append_i64(rdi = dest, rsi = value) -> writes the decimal and a NUL
global io_append_i64
DEF_FUNC io_append_i64
    mov rax, rsi
    test rax, rax
    jns .iai_positive
    mov byte [rdi], '-'
    inc rdi
    neg rax
.iai_positive:
    ; Digits come out backwards, so they go into a scratch run and get
    ; reversed on the way to the destination.
    TS_LEA r8, ts_numbuf
    add r8, 24
    mov byte [r8], 0
    mov r9d, 10
.iai_loop:
    xor edx, edx
    div r9
    dec r8
    add dl, '0'
    mov [r8], dl
    test rax, rax
    jnz .iai_loop
.iai_copy:
    mov al, [r8]
    mov [rdi], al
    test al, al
    jz .iai_done
    inc r8
    inc rdi
    jmp .iai_copy
.iai_done:
    leave
    ret
END_FUNC io_append_i64

;; The wrong mode is UnsupportedOperation, not ValueError -- it is a ValueError
;; as well, since UnsupportedOperation derives from both, but code that tests
;; the type by name expects the io one.
;; fileio_set_not_readable / fileio_set_not_writable()
;;   -> rax = 0, with the UnsupportedOperation pending
DEF_FUNC_LOCAL fileio_set_not_readable
    mov rdi, [rel io_unsupported_type]
    CSTRING rsi, "File not open for reading"
    call set_exception
    leave
    ret
END_FUNC fileio_set_not_readable

;; fileio_set_not_writable() -> rax = 0 (UnsupportedOperation pending)
DEF_FUNC_LOCAL fileio_set_not_writable
    mov rdi, [rel io_unsupported_type]
    CSTRING rsi, "File not open for writing"
    call set_exception
    leave
    ret
END_FUNC fileio_set_not_writable

;; ============================================================================
;; fileio_mode_flags(rdi = mode str) -> rax = open() flags, edx = FIO_ flags
;;                                      or rax = -1 on a bad mode
;;
;; CPython's rules: exactly one of r/w/x/a, an optional +, and a b that is
;; required here because a raw file has no other mode.  'U' is gone in 3.12.
;; ============================================================================
DEF_FUNC_LOCAL fileio_mode_flags
    lea rsi, [rdi + PyStrObject.data]
    xor r8d, r8d                ; how many of r/w/x/a seen
    xor r9d, r9d                ; the FIO_ bits
    xor r10d, r10d              ; the O_ bits
    xor r11d, r11d              ; saw '+'
.fmf_loop:
    movzx eax, byte [rsi]
    test al, al
    jz .fmf_done
    inc rsi
    cmp al, 'b'
    je .fmf_loop
    cmp al, 'r'
    je .fmf_r
    cmp al, 'w'
    je .fmf_w
    cmp al, 'x'
    je .fmf_x
    cmp al, 'a'
    je .fmf_a
    cmp al, '+'
    je .fmf_plus
    movzx edx, al               ; return bad mode letter in dl
    mov rax, -2                 ; an unknown letter, which the message names
    leave
    ret
.fmf_r:
    inc r8d
    or r9d, FIO_READABLE
    jmp .fmf_loop
.fmf_w:
    inc r8d
    or r9d, FIO_WRITABLE
    or r10d, O_CREAT | O_TRUNC
    jmp .fmf_loop
.fmf_x:
    inc r8d
    or r9d, FIO_WRITABLE | FIO_CREATED
    or r10d, O_CREAT | O_EXCL
    jmp .fmf_loop
.fmf_a:
    inc r8d
    or r9d, FIO_WRITABLE | FIO_APPENDING
    or r10d, O_CREAT | O_APPEND
    jmp .fmf_loop
.fmf_plus:
    mov r11d, 1
    jmp .fmf_loop
.fmf_done:
    cmp r8d, 1
    jne .fmf_bad
    test r11d, r11d
    jz .fmf_no_plus
    or r9d, FIO_READABLE | FIO_WRITABLE
.fmf_no_plus:
    ; The access mode is decided by what the file can do, not by the letter.
    mov eax, r9d
    and eax, FIO_READABLE | FIO_WRITABLE
    cmp eax, FIO_READABLE | FIO_WRITABLE
    je .fmf_rdwr
    cmp eax, FIO_WRITABLE
    je .fmf_wronly
    or r10d, O_RDONLY
    jmp .fmf_flags
.fmf_rdwr:
    or r10d, O_RDWR
    jmp .fmf_flags
.fmf_wronly:
    or r10d, O_WRONLY
.fmf_flags:
    or r10d, O_CLOEXEC          ; CPython opens non-inheritable and so do we
    mov eax, r10d
    mov edx, r9d
    leave
    ret
.fmf_bad:
    mov rax, -1
    leave
    ret
END_FUNC fileio_mode_flags

;; ============================================================================
;; FileIO.__init__(self, file, mode='r', closefd=True, opener=None)
;;
;; `file` is a path or an already-open descriptor.  An int means adopt it,
;; which is how the buffered layer wraps stdin and stdout.
;;
;; -> rax = None, or 0 with the exception pending.  It is reached through
;; type_call, which releases the instance it was building when this answers 0;
;; while these refusals jumped into the unwinder instead, every refused
;; FileIO() leaked the object.
;; Fails: 0
;; ============================================================================
FI_SELF   equ 8
FI_FILE   equ 16
FI_MODE   equ 24
FI_FLAGS  equ 32
FI_OFLAGS equ 40
FI_ARGS   equ 48
FI_NARGS  equ 56
; Derived, not guessed: a hand-picked offset for a 144-byte struct overlaps
; the scalars above it the first time the struct grows.
FI_NPOS   equ 64            ; positional count, once the keywords are split off
FI_CLOSEFD equ 72           ; the closefd argument, defaulting to 1
FI_PATHOBJ equ 80           ; what posix_path_arg wants released, or 0
FI_STAT   equ 88 + StatBuf_size
FI_S1     equ FI_STAT + 8   ; S1..S3: temporaries spilled across calls
FI_S2     equ FI_STAT + 16  ;   (keyword-loop state, the result in flight)
FI_S3     equ FI_STAT + 24
FI_OWN_FD equ FI_STAT + 32  ; 1 if sys_open opened fio_fd, 0 if caller passed int fd
FI_FRAME  equ FI_OWN_FD + 8 ; 88 + 144 + 40 = 272, + 0 pushes, 16-aligned

; Every error exit below but one owns the mode string -- allocated for the
; default, or INCREF'd from the argument -- and drops it before it sets the
; exception and leaves through .fi_fail.
%macro FI_DROP_MODE 0
    mov rdi, [rbp - FI_MODE]
    test rdi, rdi
    jz %%no_mode
    mov qword [rbp - FI_MODE], 0
    call obj_decref
%%no_mode:
%endmacro

;; fileio_init_fn(rdi = args, rsi = nargs) -> rax = None (rdx = heap ptr) or 0
DEF_FUNC_LOCAL fileio_init_fn, FI_FRAME
    cmp rsi, 2
    jl .fi_argerr
    mov [rbp - FI_ARGS], rdi
    mov [rbp - FI_NARGS], rsi
    mov [rbp - FI_NPOS], rsi
    mov qword [rbp - FI_CLOSEFD], 1
    mov qword [rbp - FI_OWN_FD], 0
    mov rax, [rdi]
    mov [rbp - FI_SELF], rax

    ; Keyword arguments sit after the positional ones, named in order by
    ; kw_names_pending.  Nothing here consulted it, so `FileIO(path,
    ; closefd=False)` read False as the MODE, and any keyword at all shifted
    ; the positional count.  Consume it: a builtin that leaves it set hands
    ; its caller's keywords to whatever call runs next.
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .fi_no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rcx, [rax + PyTupleObject.ob_size]
    mov rdx, [rbp - FI_NPOS]
    sub rdx, rcx
    mov [rbp - FI_NPOS], rdx        ; rdx = n_pos
    mov r9, [rax + PyTupleObject.ob_item]
    xor r8d, r8d                    ; keyword index
.fi_kw_loop:
    cmp r8, rcx
    jge .fi_no_kw
    mov [rbp - FI_S1], rcx
    mov [rbp - FI_S2], r8
    mov [rbp - FI_S3], r9
    mov r10, [r9 + r8*8]            ; the name
    lea rdi, [r10 + PyStrObject.data]
    CSTRING rsi, "closefd"
    call str_data_cmp
    mov r9, [rbp - FI_S3]
    mov r8, [rbp - FI_S2]
    mov rcx, [rbp - FI_S1]
    test eax, eax
    jnz .fi_kw_next
    ; Its value is at n_pos + index.
    mov rdi, [rbp - FI_ARGS]
    mov r11, [rbp - FI_NPOS]
    add r11, r8
    mov rdi, [rdi + r11*8]
    mov [rbp - FI_S1], rcx
    mov [rbp - FI_S2], r8
    mov [rbp - FI_S3], r9
    call obj_is_true
    ERR_M1 .fi_fail             ; `leave` drops what is parked; nothing is owned yet
    mov r9, [rbp - FI_S3]
    mov r8, [rbp - FI_S2]
    mov rcx, [rbp - FI_S1]
    mov [rbp - FI_CLOSEFD], rax
.fi_kw_next:
    inc r8
    jmp .fi_kw_loop
.fi_no_kw:

    ; And the fourth positional, which says the same thing.
    cmp qword [rbp - FI_NPOS], 4
    jl .fi_closefd_parsed
    mov rdi, [rbp - FI_ARGS]
    mov rdi, [rdi + ARG3]
    call obj_is_true
    ERR_M1 .fi_fail
    mov [rbp - FI_CLOSEFD], rax
.fi_closefd_parsed:
    mov rax, [rbp - FI_SELF]        ; reload: the parsing above returns in rax

    ; __init__ can be called again on a live object -- CPython's FileIO
    ; reopens rather than leaking -- so whatever the last one left has to go
    ; first: the descriptor, the mode string and the name.  nargs and the
    ; argument array are already parked in the frame above; the block below
    ; calls obj_decref, which clobbers every caller-saved register, so
    ; nothing may be left live in one.
    test qword [rax + PyFileIOObject.fio_flags], FIO_OPEN
    jz .fi_no_previous
    mov rcx, [rax + PyFileIOObject.fio_flags]
    and rcx, ~FIO_OPEN
    mov [rax + PyFileIOObject.fio_flags], rcx
    test rcx, FIO_CLOSEFD
    jz .fi_no_previous
    mov rdi, [rax + PyFileIOObject.fio_fd]
    call sys_close
.fi_no_previous:
    mov rax, [rbp - FI_SELF]
    mov rdi, [rax + PyFileIOObject.fio_mode]
    test rdi, rdi
    jz .fi_no_old_mode
    mov qword [rax + PyFileIOObject.fio_mode], 0
    call obj_decref
.fi_no_old_mode:
    mov rax, [rbp - FI_SELF]
    mov rcx, [rax + PyFileIOObject.fio_name]
    test rcx, rcx
    jz .fi_no_old_name
    mov qword [rax + PyFileIOObject.fio_name], 0
    mov [rbp - FI_S1], rax
    mov rax, rcx
    DECREF_V rax, rcx
    mov rax, [rbp - FI_S1]
.fi_no_old_name:
    mov rdi, [rbp - FI_ARGS]
    mov rax, [rdi + ARG1]
    mov [rbp - FI_FILE], rax
    mov qword [rbp - FI_MODE], 0
    mov rsi, [rbp - FI_NPOS]    ; reload: the releases above went through
    mov rdi, [rbp - FI_ARGS]    ; obj_decref, which clobbers both
    cmp rsi, 3
    jl .fi_have_mode
    mov rax, [rdi + ARG2]
    mov [rbp - FI_MODE], rax
.fi_have_mode:

    ; The mode string, defaulting to "rb".
    mov rdi, [rbp - FI_MODE]
    test rdi, rdi
    jz .fi_default_mode
    LOAD_NONE rax
    cmp rdi, rax
    je .fi_default_mode
    ; Classify before dereferencing: FileIO(path, 5) put an int immediate here,
    ; and reading ob_type off one uses the number as an address.
    V_TEST_PTR rdi, rax
    ja .fi_mode_type
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .fi_mode_type
    call obj_incref
    mov rdi, [rbp - FI_MODE]
    jmp .fi_parse_mode
.fi_default_mode:
    lea rdi, [rel im_default_mode]
    call str_from_cstr_heap
    mov [rbp - FI_MODE], rax
    mov rdi, rax
.fi_parse_mode:
    call fileio_mode_flags
    cmp rax, -1
    je .fi_mode_bad
    cmp rax, -2
    je .fi_mode_letter
    mov [rbp - FI_OFLAGS], rax
    mov rax, rdx
    or rax, FIO_OPEN | FIO_CLOSEFD
    mov [rbp - FI_FLAGS], rax

    ; Emit CPython 3.12 "open"(path_or_fd, mode, flags) audit event once the
    ; OS flags are known and before opening the file or adopting the fd.
    mov rax, [rbp - FI_OFLAGS]
    V_PACK_I64 rax, rcx
    extern audit_emit_cstr3
    CSTRING rdi, "open"
    mov rsi, [rbp - FI_FILE]
    mov rdx, [rbp - FI_MODE]
    mov rcx, rax
    call audit_emit_cstr3
    ERR_M1 .fi_path_refused

    ; An int for `file` adopts the descriptor; closefd then defaults to False
    ; the way CPython's does not -- CPython keeps it True and demands the
    ; caller say otherwise, so match that and only honour an explicit False.
    mov rdi, [rbp - FI_FILE]
    call int_is_integer
    test eax, eax
    jz .fi_open_path

    mov rdi, [rbp - FI_FILE]
    call obj_as_index           ; err: checked via current_exception (-1 is valid)
    mov rcx, [gs:ThreadState.current_exception]
    test rcx, rcx
    jz .fi_fd_range
    ; Overflowing ints fall back to path error wording in CPython's FileIO
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, rcx
    call obj_decref
    jmp .fi_fd_overflow
.fi_fd_range:
    cmp rax, 0x7FFFFFFF
    jg .fi_fd_overflow
    mov rcx, -0x80000000
    cmp rax, rcx
    jl .fi_fd_overflow
    test rax, rax
    jl .fi_fd_bad
    mov rdi, [rbp - FI_SELF]
    mov [rdi + PyFileIOObject.fio_fd], rax
    jmp .fi_opened
.fi_fd_overflow:
    SET_EXC exc_TypeError_type, "expected str, bytes or os.PathLike object, not int"
    jmp .fi_path_refused

.fi_open_path:
    mov rdi, [rbp - FI_FILE]
    test rdi, rdi
    jz .fi_file_type
    ; A path this object opens itself must be closed by it: CPython raises
    ; rather than accepting closefd=False, and accepting it silently cleared
    ; the bit and leaked one descriptor per open.  Checked before sys_open,
    ; so there is no descriptor to leak on the way out either.
    cmp qword [rbp - FI_CLOSEFD], 0
    je .fi_closefd_path
    ; Convert via posix_path_arg so str, str subclasses, bytes, bytes
    ; subclasses, and os.PathLike are all accepted with the converter's wording
    ; and embedded-NUL rejection (a C path stops at its first NUL).
    xor esi, esi
    xor edx, edx
    call posix_path_arg
    ERR_NULL .fi_path_refused   ; 0 with the exception already pending
    mov [rbp - FI_PATHOBJ], rdx
    mov [rbp - FI_S2], rax
.fi_open_retry:
    mov rdi, [rbp - FI_S2]
    mov rsi, [rbp - FI_OFLAGS]
    mov edx, 0o666
    BLOCKING_CALL sys_open
    cmp rax, -EINTR
    jne .fi_open_done
    test qword [rel eval_breaker], EB_SIGNAL
    jz .fi_open_retry
    call signal_run_pending
    test eax, eax
    jz .fi_open_retry
    mov rdi, [rbp - FI_PATHOBJ]
    test rdi, rdi
    jz .fi_open_sig_err
    mov qword [rbp - FI_PATHOBJ], 0
    call obj_decref
.fi_open_sig_err:
    FI_DROP_MODE
    jmp .fi_fail
.fi_open_done:
    mov [rbp - FI_S1], rax
    mov rdi, [rbp - FI_PATHOBJ]
    test rdi, rdi
    jz .fi_path_released
    mov qword [rbp - FI_PATHOBJ], 0
    call obj_decref
.fi_path_released:
    mov rax, [rbp - FI_S1]
    test rax, rax
    js .fi_open_failed
    mov qword [rbp - FI_OWN_FD], 1
    mov rdi, [rbp - FI_SELF]
    mov [rdi + PyFileIOObject.fio_fd], rax

.fi_opened:
    mov rdi, [rbp - FI_SELF]
    mov rax, [rbp - FI_FLAGS]
    mov [rdi + PyFileIOObject.fio_flags], rax

    ; FIO_APPENDING was set by fileio_mode_flags and then read by nothing at
    ; all.  O_APPEND positions the WRITES, not the offset, so without an
    ; explicit seek open(p, "a").tell() was 0 where CPython's is the file's
    ; size, and open(p, "a+").read() returned the whole file instead of ''.
    ; CPython's fileio_init does exactly this lseek for exactly this reason.
    test rax, FIO_APPENDING
    jz .fi_not_appending
    mov rdi, [rbp - FI_SELF]
    mov rdi, [rdi + PyFileIOObject.fio_fd]
    xor esi, esi
    mov edx, SEEK_END
    call sys_lseek              ; a pipe answers ESPIPE; nothing to do then
.fi_not_appending:

    ; closefd=False.  It only ever turns the bit off, and only an adopted
    ; descriptor gets here with it false -- the path case raised above.
    cmp qword [rbp - FI_CLOSEFD], 0
    jne .fi_closefd_done
    mov rax, [rbp - FI_SELF]
    and qword [rbp - FI_FLAGS], ~FIO_CLOSEFD
    mov rcx, [rbp - FI_FLAGS]
    mov [rax + PyFileIOObject.fio_flags], rcx
.fi_closefd_done:
    mov rax, [rbp - FI_SELF]

    ; st_blksize gives readall() something better than a fixed guess.
    mov qword [rbp - FI_STAT], 0
    mov rdi, [rax + PyFileIOObject.fio_fd]
    lea rsi, [rbp - FI_STAT]
    call sys_fstat
    mov rcx, IO_DEFAULT_BUFFER_SIZE
    test rax, rax
    jns .fi_fstat_ok
    cmp rax, -EBADF
    je .fi_ebadf
    jmp .fi_blk_default
.fi_fstat_ok:

    ; Opening a directory succeeds on Linux and every read then fails with
    ; EISDIR, so the error arrives far from its cause.  CPython checks here
    ; and closes again; the one fstat is already being made for st_blksize.
    mov eax, [rbp - FI_STAT + StatBuf.st_mode]
    and eax, S_IFMT
    cmp eax, S_IFDIR
    je .fi_is_dir
    mov rcx, [rbp - FI_STAT + StatBuf.st_blksize]
    cmp rcx, 1
    jge .fi_blk_have
    mov rcx, IO_DEFAULT_BUFFER_SIZE
.fi_blk_have:
.fi_blk_default:
    mov rax, [rbp - FI_SELF]
    mov [rax + PyFileIOObject.fio_blksize], rcx

    ; name, mode and closed, as ordinary attributes.  fio_name holds a VALUE,
    ; not a pointer: FileIO(3, "rb") adopts a descriptor and the name is then
    ; the number 3, which obj_incref would treat as an address.
    mov rax, [rbp - FI_FILE]
    INCREF_V rax, rcx
    mov rax, [rbp - FI_SELF]
    mov rdi, [rbp - FI_FILE]
    mov [rax + PyFileIOObject.fio_name], rdi
    ; Set 'name' via setattr so subclasses overriding __setattr__ see it
    ; (and if __setattr__ raises, do not close a caller-supplied fd).
    lea rdi, [rel im_a_name]
    call str_from_cstr_heap
    mov [rbp - FI_S1], rax
    sub rsp, 32
    mov rcx, [rbp - FI_SELF]
    mov [rsp], rcx
    mov [rsp + 8], rax
    mov rcx, [rbp - FI_FILE]
    mov [rsp + 16], rcx
    mov rdi, rsp
    mov esi, 3
    extern builtin_setattr
    call builtin_setattr        ; err: 0 checked below after releasing key
    add rsp, 32
    mov [rbp - FI_S2], rax
    mov rdi, [rbp - FI_S1]
    call obj_decref
    mov rdi, [rbp - FI_S2]
    test rdi, rdi
    jz .fi_setattr_fail
    DECREF_V rdi, rcx

    ; mode and closed are properties, so neither is an instance attribute:
    ; CPython's FileIO keeps only `name` in its instance dict, and code that
    ; copies a file object's __dict__ would otherwise carry a stale `closed`.
    mov rax, [rbp - FI_SELF]
    mov rcx, [rbp - FI_MODE]
    mov [rax + PyFileIOObject.fio_mode], rcx   ; the reference moves here

    LOAD_NONE rax
    mov rdi, rax
    call obj_incref
    LOAD_NONE rax
    leave
    ret

.fi_ebadf:
    mov rax, [rbp - FI_SELF]
    and qword [rax + PyFileIOObject.fio_flags], ~FIO_OPEN
    FI_DROP_MODE
    mov edi, EBADF
    mov rsi, [rbp - FI_FILE]
    extern set_oserror
    call set_oserror
    jmp .fi_fail
.fi_setattr_fail:
    mov rax, [rbp - FI_SELF]
    and qword [rax + PyFileIOObject.fio_flags], ~FIO_OPEN
    cmp qword [rbp - FI_OWN_FD], 0
    je .fi_path_refused
    mov rdi, [rax + PyFileIOObject.fio_fd]
    call sys_close
    jmp .fi_path_refused
.fi_is_dir:
    ; Only close the descriptor if FileIO opened it itself; a caller-supplied
    ; int fd remains the caller's to close.
    mov rax, [rbp - FI_SELF]
    and qword [rax + PyFileIOObject.fio_flags], ~FIO_OPEN
    cmp qword [rbp - FI_OWN_FD], 0
    je .fi_is_dir_err
    mov rdi, [rax + PyFileIOObject.fio_fd]
    call sys_close
.fi_is_dir_err:
    FI_DROP_MODE
    mov edi, EISDIR
    mov rsi, [rbp - FI_FILE]
    call set_oserror
    jmp .fi_fail
.fi_closefd_path:
    FI_DROP_MODE
    FAIL exc_ValueError_type, "Cannot use closefd=False with file name", .fi_fail
.fi_path_refused:
    FI_DROP_MODE
.fi_fail:
    ; The exception is pending, and nothing this frame owned is still held.
    xor eax, eax
    xor edx, edx
    leave
    ret
.fi_open_failed:
    neg rax
    mov [rbp - FI_S1], rax
    FI_DROP_MODE
    mov rax, [rbp - FI_S1]
    mov rdi, rax
    mov rsi, [rbp - FI_FILE]
    call set_oserror
    jmp .fi_fail
.fi_mode_bad:
    FI_DROP_MODE
    lea rdi, [rel exc_ValueError_type]
    lea rsi, [rel io_msg_onemode]
    call set_exception
    jmp .fi_fail
.fi_mode_letter:
    TS_LEA rdi, ts_errbuf
    lea rsi, [rel io_msg_badmode]
    mov edx, 40
    call io_copy_bounded
    mov rdi, rax
    mov rsi, [rbp - FI_MODE]
    lea rsi, [rsi + PyStrObject.data]
    mov edx, 120
    call io_copy_bounded
    FI_DROP_MODE
    lea rdi, [rel exc_ValueError_type]
    TS_LEA rsi, ts_errbuf
    call set_exception
    jmp .fi_fail
.fi_fd_bad:
    FI_DROP_MODE
    FAIL exc_ValueError_type, "negative file descriptor", .fi_fail
.fi_file_type:
    FI_DROP_MODE
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel io_msg_filetype]
    mov rdx, [rbp - FI_FILE]
    call io_set_typename
    jmp .fi_fail
.fi_mode_type:
    ; The mode is still the caller's here -- it is INCREF'd only once it is
    ; known to be a str -- so there is nothing to drop.
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rel io_msg_modetype]
    mov rdx, [rbp - FI_MODE]
    call io_set_typename
    jmp .fi_fail
.fi_argerr:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "FileIO() missing required argument 'file' (pos 1)"
    call set_exception
    jmp .fi_fail
END_FUNC fileio_init_fn

;; ============================================================================
;; FileIO.read(size=-1) -> bytes or None
;;
;; One read().  A short read is not an error and not EOF: the buffered layer
;; loops.  None means EAGAIN on a non-blocking descriptor, which is the one
;; case CPython distinguishes from b"".
;; ============================================================================
FR_SELF   equ 8
FR_BUF    equ 16
FR_SIZE   equ 24
FR_S1     equ 32            ; a value held across one call
FR_FRAME  equ 32            ; + 0 pushes = 32, 16-aligned

DEF_FUNC_LOCAL fileio_read_fn, FR_FRAME
    test rsi, rsi
    jz .fr_argerr
    mov rax, [rdi]
    mov [rbp - FR_SELF], rax
    mov r8, -1
    cmp rsi, 2
    jl .fr_have_size
    mov rcx, [rdi + 8]
    LOAD_NONE rax
    cmp rcx, rax
    je .fr_have_size
    mov [rbp - FR_S1], rsi
    mov rdi, rcx
    call obj_as_index
    ERR_M1 .fail
    mov rsi, [rbp - FR_S1]
    mov r8, rax
.fr_have_size:
    mov [rbp - FR_SIZE], r8
    mov rdi, [rbp - FR_SELF]
    call fileio_check
    ERR_M1 .fail
    test qword [rdi + PyFileIOObject.fio_flags], FIO_READABLE
    jz .fr_not_readable
    cmp qword [rbp - FR_SIZE], 0
    jl .fr_readall
    je .fr_empty

    mov rdi, [rbp - FR_SIZE]
    call mem_fits
    ERR_NULL .fail
    call ap_malloc
    mov [rbp - FR_BUF], rax
    mov rdi, [rbp - FR_SELF]
    mov rdi, [rdi + PyFileIOObject.fio_fd]
    mov rsi, rax
    mov rdx, [rbp - FR_SIZE]
    call io_read_retry
    test rax, rax
    js .fr_failed
    mov rdi, [rbp - FR_BUF]
    mov rsi, rax
    call bytes_from_data
    mov [rbp - FR_S1], rax
    mov rdi, [rbp - FR_BUF]
    call ap_free
    mov rax, [rbp - FR_S1]
    leave
    ret

.fr_empty:
    xor edi, edi
    xor esi, esi
    call bytes_from_data
    leave
    ret

.fr_readall:
    mov rdi, [rbp - FR_SELF]
    call fileio_readall_impl    ; err: its 0 is this method's own
    leave
    ret

.fr_failed:
    cmp rax, -EINTR
    je .fr_handler_raised
    neg rax
    cmp rax, EAGAIN
    je .fr_would_block
    mov rdi, [rbp - FR_BUF]
    mov [rbp - FR_S1], rax
    call ap_free
    mov rdi, [rbp - FR_S1]
    xor esi, esi
    call set_oserror
    jmp .fail
.fr_handler_raised:
    ; A Python signal handler raised; its exception is the caller's, and the
    ; buffer this frame allocated is not.
    mov rdi, [rbp - FR_BUF]
    call ap_free
    jmp .fail

.fr_would_block:
    mov rdi, [rbp - FR_BUF]
    call ap_free
    LOAD_NONE rax
    mov rdi, rax
    call obj_incref
    LOAD_NONE rax
    leave
    ret
.fr_not_readable:
    call fileio_set_not_readable
    jmp .fail
.fr_argerr:
    SET_EXC exc_TypeError_type, "read() missing self"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_read_fn

;; ============================================================================
;; io_read_retry(rdi = fd, rsi = buf, rdx = len)  -> rax = ssize_t or -errno
;; io_write_retry(rdi = fd, rsi = buf, rdx = len) -> rax = ssize_t or -errno
;;
;; What PEP 475 asks for, and what SA_RESTART cannot do: the syscall RETURNS
;; on EINTR, the Python signal handler runs, and only then is the call retried.
;; A handler that unblocks the read -- `signal.alarm(1)` whose handler writes
;; the rest of the data, which is CPython's own test_io case -- can only work
;; this way round.
;;
;; -EINTR comes back only when a handler RAISED: the exception is pending and
;; the caller propagates it instead of turning an errno into an OSError.
;; Every other EINTR is consumed here.
;;
;; The raw sys_read/sys_write retry EINTR themselves with nothing in between,
;; which is right for their fifty-odd callers that have no frame to run a
;; handler on; these two are the versions that do.
;; ============================================================================
IRR_FD    equ 8
IRR_BUF   equ 16
IRR_LEN   equ 24
IRR_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
extern sys_read_intr
extern sys_write_intr
extern eval_breaker
extern signal_run_pending

%macro DEF_IO_RETRY 2           ; %1 = name suffix, %2 = the raw syscall
DEF_FUNC io_%1_retry, IRR_FRAME
    mov [rbp - IRR_FD], rdi
    mov [rbp - IRR_BUF], rsi
    mov [rbp - IRR_LEN], rdx
%%again:
    mov rdi, [rbp - IRR_FD]
    mov rsi, [rbp - IRR_BUF]
    mov rdx, [rbp - IRR_LEN]
    BLOCKING_CALL %2
    cmp rax, -EINTR
    jne %%out
    test qword [rel eval_breaker], EB_SIGNAL
    jz %%again                  ; interrupted by something with no handler
    call signal_run_pending
    test eax, eax
    jnz %%raised
    jmp %%again
%%out:
    leave
    ret
%%raised:
    mov rax, -EINTR
    leave
    ret
END_FUNC io_%1_retry
%endmacro

DEF_IO_RETRY read, sys_read_intr
DEF_IO_RETRY write, sys_write_intr

;; ============================================================================
;; fileio_readall_impl(rdi = self) -> rax = bytes
;; Fails: 0
;;
;; Reads to EOF, growing by st_blksize and doubling once the file turns out to
;; be bigger than its own block size -- which is how a 10 MB file costs a
;; handful of reallocs rather than ten thousand.
;; ============================================================================
FRA_SELF  equ 8
FRA_BUF   equ 16
FRA_CAP   equ 24
FRA_LEN   equ 32
FRA_S1    equ 40            ; the result or errno, across ap_free
FRA_FRAME equ 48            ; + 0 pushes = 48, 16-aligned

DEF_FUNC_LOCAL fileio_readall_impl, FRA_FRAME
    mov [rbp - FRA_SELF], rdi
    mov rax, [rdi + PyFileIOObject.fio_blksize]
    cmp rax, 1
    jge .fra_cap_ok
    mov rax, IO_DEFAULT_BUFFER_SIZE
.fra_cap_ok:
    mov [rbp - FRA_CAP], rax
    mov qword [rbp - FRA_LEN], 0
    mov rdi, rax
    call ap_malloc
    mov [rbp - FRA_BUF], rax

.fra_loop:
    mov rax, [rbp - FRA_LEN]
    cmp rax, [rbp - FRA_CAP]
    jl .fra_room
    ; Full: double, so the total copying stays linear in the file's size.
    mov rax, [rbp - FRA_CAP]
    add rax, rax
    mov rdi, rax
    mov [rbp - FRA_CAP], rax
    call mem_fits
    ERR_NULL .fra_nomem_free
    mov rax, [rbp - FRA_CAP]
    mov rdi, [rbp - FRA_BUF]
    mov rsi, rax
    call ap_realloc
    mov [rbp - FRA_BUF], rax
.fra_room:
    mov rdi, [rbp - FRA_SELF]
    mov rdi, [rdi + PyFileIOObject.fio_fd]
    mov rsi, [rbp - FRA_BUF]
    add rsi, [rbp - FRA_LEN]
    mov rdx, [rbp - FRA_CAP]
    sub rdx, [rbp - FRA_LEN]
    call io_read_retry
    test rax, rax
    js .fra_failed
    jz .fra_eof
    add [rbp - FRA_LEN], rax
    jmp .fra_loop

.fra_eof:
    mov rdi, [rbp - FRA_BUF]
    mov rsi, [rbp - FRA_LEN]
    call bytes_from_data
    mov [rbp - FRA_S1], rax
    mov rdi, [rbp - FRA_BUF]
    call ap_free
    mov rax, [rbp - FRA_S1]
    leave
    ret

.fra_failed:
    cmp rax, -EINTR
    je .fra_handler_raised
    neg rax
    cmp rax, EAGAIN
    je .fra_eagain
    mov [rbp - FRA_S1], rax
    mov rdi, [rbp - FRA_BUF]
    call ap_free
    mov rdi, [rbp - FRA_S1]
    xor esi, esi
    call set_oserror
    jmp .fail
.fra_eagain:
    ; If bytes were already read, return them; if nothing was read yet on a
    ; non-blocking descriptor, return None (distinguishing EAGAIN from EOF).
    cmp qword [rbp - FRA_LEN], 0
    jne .fra_eof
    mov rdi, [rbp - FRA_BUF]
    call ap_free
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.fra_handler_raised:
    mov rdi, [rbp - FRA_BUF]
    call ap_free
    jmp .fail

.fra_nomem_free:
    mov rdi, [rbp - FRA_BUF]
    call ap_free
.fail:
    RET_NULL
    leave
    ret
END_FUNC fileio_readall_impl

;; fileio_readall_fn(rdi = args, rsi = nargs) -> rax = bytes (rdx = heap ptr) or 0
DEF_FUNC_LOCAL fileio_readall_fn
    test rsi, rsi
    jz .fral_argerr
    mov rdi, [rdi]
    call fileio_check
    ERR_M1 .fail
    call fileio_readall_impl    ; err: its 0 is this method's own
    leave
    ret
.fral_argerr:
    SET_EXC exc_TypeError_type, "readall() missing self"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_readall_fn

;; ============================================================================
;; FileIO.readinto(b) -> int or None
;;
;; The whole reason the buffered layer takes a memoryview: it reads straight
;; into the caller's buffer with no bytes object in between.
;; ============================================================================
FRI_SELF   equ 8
FRI_BUFFER equ 16
FRI_RET    equ 24
FRI_VIEW   equ 120          ; Py_buffer (96 bytes) at [rbp-120..rbp-24]
FRI_FRAME  equ 128          ; + 0 pushes = 128, 16-aligned

DEF_FUNC_LOCAL fileio_readinto_fn, FRI_FRAME
    cmp rsi, 2
    jl .fri_argerr
    mov rax, [rdi]
    mov [rbp - FRI_SELF], rax
    mov rsi, [rdi + 8]
    mov [rbp - FRI_BUFFER], rsi
    mov rdi, rax
    call fileio_check
    ERR_M1 .fail
    test qword [rdi + PyFileIOObject.fio_flags], FIO_READABLE
    jz .fri_not_readable

    mov rdi, [rbp - FRI_BUFFER]
    lea rsi, [rbp - FRI_VIEW]
    call fileio_writable_buffer
    ERR_M1 .fail
    mov rsi, [rbp - FRI_VIEW + Py_buffer.buf]
    mov rdx, [rbp - FRI_VIEW + Py_buffer.len]
    mov rdi, [rbp - FRI_SELF]
    mov rdi, [rdi + PyFileIOObject.fio_fd]
    call io_read_retry
    mov [rbp - FRI_RET], rax
    lea rdi, [rbp - FRI_VIEW]
    extern PyBuffer_Release
    call PyBuffer_Release
    mov rax, [rbp - FRI_RET]
    test rax, rax
    js .fri_failed
    mov rdx, rax
    V_PACK_I64 rdx, rcx
    mov rax, rdx
    leave
    ret
.fri_failed:
    cmp rax, -EINTR
    je .fri_handler_raised
    neg rax
    cmp rax, EAGAIN
    je .fri_would_block
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .fail
.fri_handler_raised:
    jmp .fail

.fri_would_block:
    LOAD_NONE rax
    mov rdi, rax
    call obj_incref
    LOAD_NONE rax
    leave
    ret
.fri_not_readable:
    call fileio_set_not_readable
    jmp .fail
.fri_argerr:
    SET_EXC exc_TypeError_type, "readinto() takes exactly one argument"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_readinto_fn

;; ============================================================================
;; fileio_writable_buffer(rdi = obj Value, rsi = Py_buffer*) -> eax = 0 / -1
;; Fails: -1
;; Acquires a writable contiguous buffer via PyObject_GetBuffer(PyBUF_WRITABLE).
;; Converts non-buffer TypeError / read-only BufferError to io's readinto
;; TypeError wording.
;; ============================================================================
global fileio_writable_buffer
DEF_FUNC fileio_writable_buffer, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov edx, PyBUF_WRITABLE
    extern PyObject_GetBuffer
    call PyObject_GetBuffer     ; err: checked via test eax, eax below
    test eax, eax
    jns .fwb_ok
    ; Preserve non-TypeError / non-BufferError exceptions (e.g. ValueError on
    ; released memoryview or RuntimeError from custom __buffer__).
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .fwb_bad
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, exc_TypeError_type
    je .fwb_replace
    IS_TYPE rax, exc_BufferError_type
    jne .fwb_err
.fwb_replace:
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.fwb_bad:
    lea rdi, [rel exc_TypeError_type]
    mov rsi, [gs:ThreadState.ts_io_readinto_msg]
    test rsi, rsi
    jnz .io_ri_have
    lea rsi, [rel io_msg_readinto]
.io_ri_have:
    mov rdx, rbx
    call io_set_typename
.fwb_err:
    mov rax, -1
    pop rbx
    leave
    ret
.fwb_ok:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC fileio_writable_buffer

;; ============================================================================
;; FileIO.write(b) -> int or None
;; ============================================================================
FW_SELF   equ 8
FW_ARG    equ 16
FW_RET    equ 24
FW_VIEW   equ 120           ; Py_buffer (96 bytes) at [rbp-120..rbp-24]
FW_FRAME  equ 128           ; + 0 pushes = 128, 16-aligned

DEF_FUNC_LOCAL fileio_write_fn, FW_FRAME
    cmp rsi, 2
    jl .fw_argerr
    mov rax, [rdi]
    mov [rbp - FW_SELF], rax
    mov rsi, [rdi + 8]
    mov [rbp - FW_ARG], rsi
    mov rdi, rax
    call fileio_check
    ERR_M1 .fail
    test qword [rdi + PyFileIOObject.fio_flags], FIO_WRITABLE
    jz .fw_not_writable

    mov rdi, [rbp - FW_ARG]
    lea rsi, [rbp - FW_VIEW]
    xor edx, edx            ; PyBUF_SIMPLE
    call PyObject_GetBuffer
    ERR_M1 .fail
    mov rsi, [rbp - FW_VIEW + Py_buffer.buf]
    mov rdx, [rbp - FW_VIEW + Py_buffer.len]
    mov rdi, [rbp - FW_SELF]
    mov rdi, [rdi + PyFileIOObject.fio_fd]
    call io_write_retry
    mov [rbp - FW_RET], rax
    lea rdi, [rbp - FW_VIEW]
    call PyBuffer_Release
    mov rax, [rbp - FW_RET]
    test rax, rax
    js .fw_failed
    mov rdx, rax
    V_PACK_I64 rdx, rcx
    mov rax, rdx
    leave
    ret
.fw_failed:
    cmp rax, -EINTR
    je .fw_handler_raised
    neg rax
    cmp rax, EAGAIN
    je .fw_would_block
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .fail
.fw_handler_raised:
    jmp .fail

.fw_would_block:
    LOAD_NONE rax
    mov rdi, rax
    call obj_incref
    LOAD_NONE rax
    leave
    ret
.fw_not_writable:
    call fileio_set_not_writable
    jmp .fail
.fw_argerr:
    SET_EXC exc_TypeError_type, "write() takes exactly one argument"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_write_fn

;; ============================================================================
;; FileIO.seek(pos, whence=SEEK_SET) -> int   /   FileIO.tell() -> int
;; ============================================================================
FS_SELF   equ 8
FS_POS    equ 16
FS_S1     equ 24            ; S1/S2: arguments held across a call
FS_S2     equ 32
FS_FRAME  equ 32            ; + 0 pushes = 32, 16-aligned

DEF_FUNC_LOCAL fileio_seek_fn, FS_FRAME
    cmp rsi, 2
    jl .fs_argerr
    mov rax, [rdi]
    mov [rbp - FS_SELF], rax
    mov [rbp - FS_S1], rdi
    mov [rbp - FS_S2], rsi
    mov rdi, [rdi + 8]
    call obj_as_index
    ERR_M1 .fail
    mov [rbp - FS_POS], rax
    mov rsi, [rbp - FS_S2]
    mov rdi, [rbp - FS_S1]
    xor r8d, r8d
    cmp rsi, 3
    jl .fs_have_whence
    mov rdi, [rdi + 16]
    call obj_as_index
    ERR_M1 .fail
    mov r8, rax
.fs_have_whence:
    mov [rbp - FS_S1], r8
    mov rdi, [rbp - FS_SELF]
    call fileio_check
    ERR_M1 .fail
    mov rdx, [rbp - FS_S1]
    mov rdi, rax
    mov rsi, [rbp - FS_POS]
    call sys_lseek
    test rax, rax
    js .fs_failed
    mov rdx, rax
    V_PACK_I64 rdx, rcx
    mov rax, rdx
    leave
    ret
.fs_failed:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .fail
.fs_argerr:
    SET_EXC exc_TypeError_type, "seek() takes at least one argument"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_seek_fn

;; fileio_tell_fn(rdi = args, rsi = nargs) -> rax = int Value or 0
DEF_FUNC_LOCAL fileio_tell_fn
    test rsi, rsi
    jz .ft_argerr
    mov rdi, [rdi]
    call fileio_check
    ERR_M1 .fail
    mov rdi, rax
    xor esi, esi
    mov edx, SEEK_CUR
    call sys_lseek
    test rax, rax
    js .ft_failed
    mov rdx, rax
    V_PACK_I64 rdx, rcx
    mov rax, rdx
    leave
    ret
.ft_failed:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .fail
.ft_argerr:
    SET_EXC exc_TypeError_type, "tell() takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_tell_fn

;; ============================================================================
;; FileIO.truncate(size=None) -> int
;;
;; A size of None means "here", which is the current position -- and CPython
;; leaves the position alone either way.
;; ============================================================================
FT_SELF   equ 8
FT_SIZE   equ 16
FT_GIVEN  equ 24            ; whether a size was passed at all
FT_FRAME  equ 32            ; + 0 pushes = 32

DEF_FUNC_LOCAL fileio_truncate_fn, FT_FRAME
    test rsi, rsi
    jz .ftr_argerr
    mov rax, [rdi]
    mov [rbp - FT_SELF], rax
    mov qword [rbp - FT_SIZE], -1
    mov qword [rbp - FT_GIVEN], 0   ; -1 is a real size, not "not given"
    cmp rsi, 2
    jl .ftr_have_size
    mov rcx, [rdi + 8]
    LOAD_NONE rax
    cmp rcx, rax
    je .ftr_have_size
    mov rdi, rcx
    call obj_as_index
    ERR_M1 .idx_fail
    mov [rbp - FT_SIZE], rax
    mov qword [rbp - FT_GIVEN], 1
.ftr_have_size:
    mov rdi, [rbp - FT_SELF]
    call fileio_check
    ERR_M1 .fail
    test qword [rdi + PyFileIOObject.fio_flags], FIO_WRITABLE
    jz .ftr_not_writable
    ; A caller-supplied negative size is an error, not the sentinel: sharing
    ; -1 between them meant f.truncate(-1) silently truncated at the current
    ; position where CPython raises EINVAL and leaves the file alone.
    cmp qword [rbp - FT_GIVEN], 0
    je .ftr_no_size
    cmp qword [rbp - FT_SIZE], 0
    jl .ftr_negative
    jmp .ftr_do
.ftr_no_size:
    ; None: truncate at the current position.
    mov rdi, [rbp - FT_SELF]
    mov rdi, [rdi + PyFileIOObject.fio_fd]
    xor esi, esi
    mov edx, SEEK_CUR
    call sys_lseek
    test rax, rax
    js .ftr_failed
    mov [rbp - FT_SIZE], rax
.ftr_do:
    mov rdi, [rbp - FT_SELF]
    mov rdi, [rdi + PyFileIOObject.fio_fd]
    mov rsi, [rbp - FT_SIZE]
    call sys_ftruncate
    test rax, rax
    js .ftr_failed
    mov rdx, [rbp - FT_SIZE]
    V_PACK_I64 rdx, rcx
    mov rax, rdx
    leave
    ret
.ftr_failed:
    neg rax
    mov rdi, rax
    xor esi, esi
    call set_oserror
    jmp .fail
.ftr_negative:
    mov edi, EINVAL
    xor esi, esi
    call set_oserror
    jmp .fail
.ftr_not_writable:
    call fileio_set_not_writable
    jmp .fail
.ftr_argerr:
    FAIL exc_TypeError_type, "truncate() missing self", .fail
.idx_fail:                      ; not an index: the exception is pending
    xor eax, eax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_truncate_fn

;; ============================================================================
;; fileio_dealloc_warn_impl(rdi = PyFileIOObject*, rsi = source PyObject*) -> void
;;
;; Emit ResourceWarning("unclosed file <repr(source)>", source=source) when
;; this FileIO still owns an open descriptor (FIO_OPEN | FIO_CLOSEFD).
;; Matches CPython's fileio_dealloc_warn: preserves any outer pending
;; exception, forwards Warning subclasses (e.g. -Werror::ResourceWarning) to
;; sys.unraisablehook, and silences spurious shutdown errors.
;; ============================================================================
FDW_SELF   equ 8
FDW_SRC    equ 16
FDW_EXC    equ 24
FDW_REPR   equ 32
FDW_PREF   equ 40
FDW_MSG    equ 48
FDW_FRAME  equ 48           ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL fileio_dealloc_warn_impl, FDW_FRAME
    mov rax, [rdi + PyFileIOObject.fio_flags]
    test rax, FIO_OPEN
    jz .fdw_done
    test rax, FIO_CLOSEFD
    jz .fdw_done

    mov [rbp - FDW_SELF], rdi
    mov [rbp - FDW_SRC], rsi

    ; Save any outer pending exception.
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - FDW_EXC], rax
    test rax, rax
    jz .fdw_no_saved
    mov qword [gs:ThreadState.current_exception], 0
.fdw_no_saved:

    ; Build "unclosed file " + repr(source).
    mov rdi, [rbp - FDW_SRC]
    call obj_repr               ; err: 0 goes to .fdw_clear_and_restore
    ERR_NULL .fdw_clear_and_restore
    mov [rbp - FDW_REPR], rax

    lea rdi, [rel im_rw_prefix]
    call str_from_cstr_heap
    test rax, rax
    jz .fdw_drop_repr_clear
    mov [rbp - FDW_PREF], rax

    mov rdi, rax
    mov rsi, [rbp - FDW_REPR]
    call str_concat             ; err: tested below after releasing pieces
    mov [rbp - FDW_MSG], rax
    mov rdi, [rbp - FDW_PREF]
    call obj_decref
    mov rdi, [rbp - FDW_REPR]
    call obj_decref
    mov rdi, [rbp - FDW_MSG]
    test rdi, rdi
    jz .fdw_clear_and_restore

    mov rsi, [rbp - FDW_SRC]
    extern resource_warn_source
    call resource_warn_source
    push rax
    sub rsp, 8
    mov rdi, [rbp - FDW_MSG]
    call obj_decref
    add rsp, 8
    pop rax
    test eax, eax
    jnz .fdw_restore

    ; warn() raised: if it is a Warning subclass (e.g. filter == "error"),
    ; report it via sys.unraisablehook; otherwise drop spurious shutdown errors.
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .fdw_restore
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbp - FDW_MSG], rax
    mov rdi, [rax + PyObject.ob_type]
    extern exc_Warning_type
    lea rsi, [rel exc_Warning_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .fdw_drop_err
    mov rdi, [rbp - FDW_MSG]
    mov rsi, [rbp - FDW_SELF]
    extern traceback_print_unraisable
    call traceback_print_unraisable
.fdw_drop_err:
    mov rdi, [rbp - FDW_MSG]
    call obj_decref
    jmp .fdw_restore

.fdw_drop_repr_clear:
    mov rdi, [rbp - FDW_REPR]
    call obj_decref
.fdw_clear_and_restore:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .fdw_restore
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.fdw_restore:
    mov rax, [rbp - FDW_EXC]
    test rax, rax
    jz .fdw_done
    mov [gs:ThreadState.current_exception], rax
.fdw_done:
    leave
    ret
END_FUNC fileio_dealloc_warn_impl

;; ============================================================================
;; fileio_dealloc_warn_fn(rdi = args, rsi = nargs) -> rax = None or 0
;; FileIO._dealloc_warn(self, source) -> None
;; ============================================================================
DEF_FUNC_LOCAL fileio_dealloc_warn_fn
    cmp rsi, 2
    jne .fdwf_argerr
    mov rcx, [rdi]
    mov rsi, [rdi + ARG1]
    mov rdi, rcx
    call fileio_dealloc_warn_impl
    LOAD_NONE rax
    leave
    ret
.fdwf_argerr:
    SET_EXC exc_TypeError_type, "_dealloc_warn() takes exactly one argument"
    xor eax, eax
    leave
    ret
END_FUNC fileio_dealloc_warn_fn

;; ============================================================================
;; FileIO.close(), and the predicates
;; fileio_close_fn(rdi = args, rsi = nargs) -> rax = None or 0
;;
;; close() is idempotent, flushes via self.flush() first (preserving any flush
;; exception while still closing the descriptor and chaining close errors onto
;; it), emits ResourceWarning via _dealloc_warn when called during
;; finalization (_finalizing is true), and raises OSError if sys_close fails.
;; ============================================================================
FC_SELF   equ 8
FC_EXC    equ 16
FC_NEWEXC equ 24
FC_FRAME  equ 32            ; + 0 pushes = 32, 16-aligned

DEF_FUNC_LOCAL fileio_close_fn, FC_FRAME
    cmp rsi, 1
    jne .fc_argerr
    mov rdi, [rdi]
    mov [rbp - FC_SELF], rdi
    mov qword [rbp - FC_EXC], 0
    test qword [rdi + PyFileIOObject.fio_flags], FIO_OPEN
    jz .fc_done

    ; Call self.flush() via attribute lookup so both instance attributes
    ; (f.flush = ...) and subclass overrides run (test_flush_error_on_close,
    ; test_destructor).
    call iob_flush_name
    test rax, rax
    jz .fc_after_flush
    mov rdi, [rbp - FC_SELF]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 with pending exc parked in FC_EXC below
    test rax, rax
    jz .fc_flush_maybe_exc
    mov rdi, rax
    push rdi
    sub rsp, 8
    xor esi, esi
    xor edx, edx
    extern obj_call_n
    call obj_call_n             ; err: 0 parked in FC_EXC below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .fc_flush_maybe_exc
    DECREF_V rax, rcx
    jmp .fc_after_flush
.fc_flush_maybe_exc:
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .fc_after_flush
    mov qword [gs:ThreadState.current_exception], 0
    mov [rbp - FC_EXC], rax

.fc_after_flush:
    ; If closing during finalization (_finalizing is truthy) and still open,
    ; emit the unclosed-file ResourceWarning before closing the fd.
    mov rdi, [rbp - FC_SELF]
    test qword [rdi + PyFileIOObject.fio_flags], FIO_OPEN
    jz .fc_finish_exc
    call iob_finalizing_name
    test rax, rax
    jz .fc_do_close
    mov rdi, [rbp - FC_SELF]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below if absent or raised
    test rax, rax
    jz .fc_clear_fin_err
    mov rdi, rax
    push rdi
    sub rsp, 8
    call obj_is_true            ; err: <= 0 treated as false, cleared below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdx
    cmp rdx, 1
    jne .fc_clear_fin_err
    mov rdi, [rbp - FC_SELF]
    mov rsi, rdi
    call fileio_dealloc_warn_impl
    jmp .fc_do_close
.fc_clear_fin_err:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .fc_do_close
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.fc_do_close:
    mov rdi, [rbp - FC_SELF]
    test qword [rdi + PyFileIOObject.fio_flags], FIO_OPEN
    jz .fc_finish_exc
    mov rax, [rdi + PyFileIOObject.fio_flags]
    and rax, ~FIO_OPEN
    mov [rdi + PyFileIOObject.fio_flags], rax
    test rax, FIO_CLOSEFD
    jz .fc_finish_exc
    mov rdi, [rdi + PyFileIOObject.fio_fd]
    call sys_close
    test rax, rax
    jns .fc_finish_exc

    ; sys_close failed: build OSError(-rax) and chain any saved flush error.
    neg rax
    mov rdi, rax
    xor esi, esi
    xor edx, edx
    extern oserror_build
    call oserror_build          ; err: NULL leaves pending OOM/error -> .fc_build_fail
    test rax, rax
    jz .fc_build_fail
    mov [rbp - FC_NEWEXC], rax
    mov rsi, [rbp - FC_EXC]
    test rsi, rsi
    jz .fc_set_close_exc
    mov rdi, rax
    extern exc_set_context
    call exc_set_context
    mov rdi, [rbp - FC_EXC]
    mov qword [rbp - FC_EXC], 0
    call obj_decref
.fc_set_close_exc:
    mov rax, [rbp - FC_NEWEXC]
    mov [gs:ThreadState.current_exception], rax
    jmp .fail
.fc_build_fail:
    mov rdi, [rbp - FC_EXC]
    test rdi, rdi
    jz .fc_build_fail_ret
    mov qword [rbp - FC_EXC], 0
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .fc_restore_flush_exc
    push rdi
    sub rsp, 8
    mov rsi, rdi
    mov rdi, rax
    call exc_set_context
    add rsp, 8
    pop rdi
    call obj_decref
    jmp .fail
.fc_restore_flush_exc:
    mov [gs:ThreadState.current_exception], rdi
.fc_build_fail_ret:
    jmp .fail

.fc_finish_exc:
    mov rax, [rbp - FC_EXC]
    test rax, rax
    jz .fc_done
    mov [gs:ThreadState.current_exception], rax
    jmp .fail

.fc_done:
    LOAD_NONE rax
    leave
    ret
.fc_argerr:
    SET_EXC exc_TypeError_type, "close() takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_close_fn


;; fileio_flush_fn(rdi = args, rsi = nargs) -> rax = None (rdx = heap ptr) or 0
;; flush() on a raw file has nothing to flush -- there is no buffer -- but it
;; still has to exist and still has to refuse a closed file: every buffered
;; layer above calls it on the way down.
DEF_FUNC_LOCAL fileio_flush_fn
    test rsi, rsi
    jz .ffl_argerr
    mov rdi, [rdi]
    call fileio_check
    ERR_M1 .fail
    LOAD_NONE rax
    mov rdi, rax
    call obj_incref
    LOAD_NONE rax
    leave
    ret
.ffl_argerr:
    SET_EXC exc_TypeError_type, "flush() takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_flush_fn

;; bytesio_flush_fn(rdi = args, rsi = nargs) -> rax = None (rdx = heap ptr) or 0
DEF_FUNC bytesio_flush_fn
    test rsi, rsi
    jz .bfl_argerr
    mov rdi, [rdi]
    call bytesio_check
    ERR_M1 .fail
    LOAD_NONE rax
    mov rdi, rax
    call obj_incref
    LOAD_NONE rax
    leave
    ret
.bfl_argerr:
    SET_EXC exc_TypeError_type, "flush() takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC bytesio_flush_fn

;; fileio_fileno_fn(rdi = args, rsi = nargs) -> rax = fd int Value or 0
DEF_FUNC_LOCAL fileio_fileno_fn
    test rsi, rsi
    jz .ffn_argerr
    mov rdi, [rdi]
    call fileio_check
    ERR_M1 .fail
    mov rdx, rax
    V_PACK_I64 rdx, rcx
    mov rax, rdx
    leave
    ret
.ffn_argerr:
    SET_EXC exc_TypeError_type, "fileno() takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_fileno_fn

;; fileio_isatty_fn(rdi = args, rsi = nargs) -> rax = bool (rdx = heap ptr) or 0
FIT_BUF   equ 80            ; struct termios is 60 bytes
FIT_FRAME equ 80            ; + 0 pushes = 80

DEF_FUNC_LOCAL fileio_isatty_fn, FIT_FRAME
    test rsi, rsi
    jz .fit_argerr
    mov rdi, [rdi]
    call fileio_check
    ERR_M1 .fail
    mov rdi, rax
    mov esi, TCGETS
    lea rdx, [rbp - FIT_BUF]
    call sys_ioctl
    test rax, rax
    js .fit_false
    lea rax, [rel bool_true]
    jmp .fit_out
.fit_false:
    lea rax, [rel bool_false]
.fit_out:
    INCREF rax
    leave
    ret
.fit_argerr:
    SET_EXC exc_TypeError_type, "isatty() takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_isatty_fn

;; A predicate answers about the mode the file was opened in, and raises on a
;; closed file rather than answering about one.
%macro FIO_PREDICATE 3          ; %1 = name, %2 = the flag, %3 = error label
DEF_FUNC %1
    test rsi, rsi
    jz %%argerr
    mov rdi, [rdi]
    call fileio_check
    ERR_M1 %%fail
    test qword [rdi + PyFileIOObject.fio_flags], %2
    jz %%false
    lea rax, [rel bool_true]
    jmp %%out
%%false:
    lea rax, [rel bool_false]
%%out:
    INCREF rax
    leave
    ret
%%argerr:
    SET_EXC exc_TypeError_type, %3
%%fail:
    xor eax, eax
    leave
    ret
END_FUNC %1
%endmacro

FIO_PREDICATE fileio_readable_fn, FIO_READABLE, "readable() takes no arguments"
FIO_PREDICATE fileio_writable_fn, FIO_WRITABLE, "writable() takes no arguments"

;; fileio_seekable_fn(rdi = args, rsi = nargs) -> rax = bool (rdx = heap ptr) or 0
;; seekable() costs one lseek, and the answer is remembered: a pipe is asked
;; on every buffered read otherwise, and each ask is a failing syscall.
FSK_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL fileio_seekable_fn, FSK_FRAME
    push rbx
    test rsi, rsi
    jz .fsk_argerr
    mov rdi, [rdi]
    mov rbx, rdi
    call fileio_check
    ERR_M1 .fail
    test qword [rbx + PyFileIOObject.fio_flags], FIO_SEEK_KNOWN
    jnz .fsk_known
    mov rdi, rax
    xor esi, esi
    mov edx, SEEK_CUR
    call sys_lseek
    mov rcx, [rbx + PyFileIOObject.fio_flags]
    or rcx, FIO_SEEK_KNOWN
    test rax, rax
    js .fsk_store
    or rcx, FIO_SEEKABLE
.fsk_store:
    mov [rbx + PyFileIOObject.fio_flags], rcx
.fsk_known:
    test qword [rbx + PyFileIOObject.fio_flags], FIO_SEEKABLE
    jz .fsk_false
    lea rax, [rel bool_true]
    jmp .fsk_out
.fsk_false:
    lea rax, [rel bool_false]
.fsk_out:
    INCREF rax
    pop rbx
    leave
    ret
.fsk_argerr:
    SET_EXC exc_TypeError_type, "seekable() takes no arguments"
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC fileio_seekable_fn

;; ============================================================================
;; fileio_enter_fn(rdi = args, rsi = nargs) -> rax = self (rdx = heap ptr) or 0
;; The context manager, which is how nearly every open() in real code is
;; written.  __exit__ closes and swallows nothing.
;; ============================================================================
DEF_FUNC_LOCAL fileio_enter_fn
    test rsi, rsi
    jz .fen_argerr
    mov rdi, [rdi]
    call fileio_check
    ERR_M1 .fail
    call obj_incref
    mov rax, rdi
    leave
    ret
.fen_argerr:
    SET_EXC exc_TypeError_type, "__enter__() takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_enter_fn

;; fileio_exit_fn(rdi = args, rsi = nargs) -> rax = None (rdx = heap ptr) or 0
DEF_FUNC_LOCAL fileio_exit_fn
    test rsi, rsi
    jz .fex_argerr
    mov esi, 1
    call fileio_close_fn
    leave
    ret
.fex_argerr:
    SET_EXC exc_TypeError_type, "__exit__() missing self"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_exit_fn

;; ============================================================================
;; fileio_repr_fn(rdi = args, rsi = nargs) -> rax = str (rdx = heap ptr) or 0
;; repr(FileIO), which CPython prints with the name as given -- a path stays
;; quoted, an adopted descriptor stays a number.
;; ============================================================================
FRP_SELF  equ 8
FRP_PARTS equ 16
FRP_NAME  equ 24
FRP_TMP   equ 32
FRP_FRAME equ 48            ; + 0 pushes = 48, 16-aligned

DEF_FUNC_LOCAL fileio_repr_fn, FRP_FRAME
    test rsi, rsi
    jz .frp_argerr
    mov rdi, [rdi]
    mov [rbp - FRP_SELF], rdi
    test qword [rdi + PyFileIOObject.fio_flags], FIO_OPEN
    jz .frp_closed

    ; Look up 'name' dynamically: if deleted, format 'fd=<fileno>'; if present,
    ; guard against recursive repr (raising RuntimeError as CPython does).
    lea rdi, [rel im_a_name]
    call str_from_cstr_heap
    mov [rbp - FRP_TMP], rax
    mov rdi, [rbp - FRP_SELF]
    mov rsi, rax
    call obj_getattr_opt        ; err: checked below after releasing key
    mov [rbp - FRP_NAME], rax
    mov rdi, [rbp - FRP_TMP]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail

    mov rdi, [rbp - FRP_NAME]
    test rdi, rdi
    jz .frp_use_fd

    mov rdi, [rbp - FRP_SELF]
    extern repr_check_active
    call repr_check_active
    test eax, eax
    jnz .frp_reentrant

    mov rdi, [rbp - FRP_SELF]
    extern repr_push
    call repr_push
    ERR_M1 .frp_drop_name_fail

    mov rdi, [rbp - FRP_NAME]
    call obj_repr               ; err: checked below after repr_pop
    mov [rbp - FRP_TMP], rax

    mov rdi, [rbp - FRP_SELF]
    extern repr_pop
    call repr_pop

    mov rdi, [rbp - FRP_NAME]
    DECREF_V rdi, rcx

    cmp qword [rbp - FRP_TMP], 0
    je .fail

    lea rdi, [rel im_repr_open]
    call str_from_cstr_heap
    mov [rbp - FRP_PARTS], rax

    mov rsi, [rbp - FRP_TMP]
    lea rdi, [rbp - FRP_PARTS]
    call fileio_str_append
    ERR_NULL .fail
    jmp .frp_mid

.frp_use_fd:
    lea rdi, [rel im_repr_fd]
    call str_from_cstr_heap
    mov [rbp - FRP_PARTS], rax

    mov rax, [rbp - FRP_SELF]
    mov rcx, [rax + PyFileIOObject.fio_fd]
    sub rsp, 32
    mov rdi, rsp
    mov esi, 32
    CSTRING rdx, "%ld"
    xor eax, eax
    extern snprintf
    call snprintf
    mov rdi, rsp
    call str_from_cstr_heap
    add rsp, 32
    mov rsi, rax
    lea rdi, [rbp - FRP_PARTS]
    call fileio_str_append
    ERR_NULL .fail

.frp_mid:
    lea rdi, [rel im_repr_mid]
    call str_from_cstr_heap
    mov rsi, rax
    lea rdi, [rbp - FRP_PARTS]
    call fileio_str_append
    ERR_NULL .fail

    mov rdi, [rbp - FRP_SELF]
    call fileio_mode_str
    mov rsi, rax
    lea rdi, [rbp - FRP_PARTS]
    call fileio_str_append
    ERR_NULL .fail

    mov rax, [rbp - FRP_SELF]
    lea rdi, [rel im_repr_end]
    test qword [rax + PyFileIOObject.fio_flags], FIO_CLOSEFD
    jnz .frp_end_ok
    lea rdi, [rel im_repr_end_f]
.frp_end_ok:
    call str_from_cstr_heap
    mov rsi, rax
    lea rdi, [rbp - FRP_PARTS]
    call fileio_str_append
    ERR_NULL .fail

    mov rax, [rbp - FRP_PARTS]
    leave
    ret
.frp_reentrant:
    mov rdi, [rbp - FRP_NAME]
    DECREF_V rdi, rcx
    extern exc_RuntimeError_type
    SET_EXC exc_RuntimeError_type, "reentrant call inside <_io.FileIO>.__repr__"
    jmp .fail
.frp_drop_name_fail:
    mov rdi, [rbp - FRP_NAME]
    DECREF_V rdi, rcx
    jmp .fail
.frp_closed:
    lea rdi, [rel im_repr_closed]
    call str_from_cstr_heap
    leave
    ret
.frp_argerr:
    SET_EXC exc_TypeError_type, "__repr__() takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_repr_fn

;; fileio_str_append(rdi = slot address holding a str, rsi = an owned str, or 0)
;;   -> rax = the concatenation, which the slot now holds; both inputs released
;; Fails: 0
;; when the second is 0 -- an obj_repr that raised, handed straight on -- with
;; that exception still pending and the slot emptied.
DEF_FUNC_LOCAL fileio_str_append
    push rbx
    push r12
    sub rsp, 16
    mov rbx, rdi
    mov r12, rsi
    test rsi, rsi
    jz .fsa_fail
    mov rdi, [rbx]
    call str_concat
    ERR_NULL .fsa_fail
    mov [rsp], rax
    mov rdi, [rbx]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, [rsp]
    mov [rbx], rax
    add rsp, 16
    pop r12
    pop rbx
    leave
    ret
.fsa_fail:
    mov rdi, [rbx]
    mov qword [rbx], 0
    call obj_decref
    test r12, r12
    jz .fsa_fail_out
    mov rdi, r12
    call obj_decref
.fsa_fail_out:
    xor eax, eax
    add rsp, 16
    pop r12
    pop rbx
    leave
    ret
END_FUNC fileio_str_append

;; fileio_mode_str(rdi = self) -> rax = the canonical binary mode, one new ref
;; Matches CPython's fileio.c mode_string(): FileIO is always binary, so mode
;; is derived from the opened flags and always includes 'b' (e.g. 'rb', 'wb',
;; 'ab', 'xb', 'rb+', 'ab+', 'xb+').
DEF_FUNC_LOCAL fileio_mode_str
    mov rax, [rdi + PyFileIOObject.fio_flags]
    test rax, FIO_CREATED
    jz .fms_not_created
    test rax, FIO_READABLE
    jz .fms_xb
    lea rdi, [rel im_mode_xbp]
    jmp .fms_make
.fms_xb:
    lea rdi, [rel im_mode_xb]
    jmp .fms_make
.fms_not_created:
    test rax, FIO_APPENDING
    jz .fms_not_appending
    test rax, FIO_READABLE
    jz .fms_ab
    lea rdi, [rel im_mode_abp]
    jmp .fms_make
.fms_ab:
    lea rdi, [rel im_mode_ab]
    jmp .fms_make
.fms_not_appending:
    test rax, FIO_READABLE
    jz .fms_wb
    test rax, FIO_WRITABLE
    jz .fms_rb
    lea rdi, [rel im_mode_rbp]
    jmp .fms_make
.fms_rb:
    lea rdi, [rel im_default_mode]
    jmp .fms_make
.fms_wb:
    test rax, FIO_WRITABLE
    jz .fms_rb
    lea rdi, [rel im_mode_wb]
.fms_make:
    call str_from_cstr_heap
    leave
    ret
END_FUNC fileio_mode_str

;; ============================================================================
;; fileio_dealloc(rdi = self)
;;
;; A file that goes out of scope still holds a descriptor, and the process has
;; a few thousand.  CPython closes here too (with a ResourceWarning this
;; interpreter has no warnings machinery for).  The heaptype's own dealloc
;; still runs afterwards -- it is the one that releases the instance dict and
;; untracks the object -- so this is a prologue to it, not a replacement.
;; ============================================================================
section .data
align 8
fileio_base_dealloc: dq 0
; UnsupportedOperation is built at module init, so the raise sites cannot name
; it the way RAISE names a static type.
global io_unsupported_type
io_unsupported_type: dq 0
; BytesIO.getbuffer() hands out a view over the storage itself, so a resize
; while one is alive would move the memory out from under it.  The count lives
; on the BytesIO and the memoryview tells it when to go down.
global io_bytesio_type
io_bytesio_type: dq 0
global io_fileio_type
io_fileio_type: dq 0

section .text

;; fileio_mode_get_fn(rdi = args, rsi = nargs) -> rax = str (rdx = heap ptr) or 0
;; mode and closed are read-only attributes in CPython, so they are properties
;; here too rather than dict entries -- see io_add_property.
DEF_FUNC_LOCAL fileio_mode_get_fn
    test rsi, rsi
    jz .fmg_argerr
    mov rdi, [rdi]
    call fileio_mode_str
    leave
    ret
.fmg_argerr:
    SET_EXC exc_TypeError_type, "mode getter takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_mode_get_fn

;; fileio_closed_get_fn(rdi = args, rsi = nargs) -> rax = bool (rdx = heap ptr) or 0
DEF_FUNC_LOCAL fileio_closed_get_fn
    test rsi, rsi
    jz .fcg_argerr
    mov rdi, [rdi]
    test qword [rdi + PyFileIOObject.fio_flags], FIO_OPEN
    jz .fcg_true
    lea rax, [rel bool_false]
    jmp .fcg_out
.fcg_true:
    lea rax, [rel bool_true]
.fcg_out:
    INCREF rax
    leave
    ret
.fcg_argerr:
    SET_EXC exc_TypeError_type, "closed getter takes no arguments"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC fileio_closed_get_fn

;; fileio_closefd_get_fn(rdi = args, rsi = nargs) -> rax = bool or 0
DEF_FUNC_LOCAL fileio_closefd_get_fn
    test rsi, rsi
    jz .fcf_argerr
    mov rdi, [rdi]
    test qword [rdi + PyFileIOObject.fio_flags], FIO_CLOSEFD
    jz .fcf_false
    lea rax, [rel bool_true]
    jmp .fcf_out
.fcf_false:
    lea rax, [rel bool_false]
.fcf_out:
    INCREF rax
    leave
    ret
.fcf_argerr:
    SET_EXC exc_TypeError_type, "closefd getter takes no arguments"
    xor eax, eax
    leave
    ret
END_FUNC fileio_closefd_get_fn

;; fileio_blksize_get_fn(rdi = args, rsi = nargs) -> rax = int Value or 0
DEF_FUNC_LOCAL fileio_blksize_get_fn
    test rsi, rsi
    jz .fbg_argerr
    mov rdi, [rdi]
    mov rax, [rdi + PyFileIOObject.fio_blksize]
    test rax, rax
    jg .fbg_pack
    mov eax, IO_DEFAULT_BUFFER_SIZE
.fbg_pack:
    V_PACK_I64 rax, rcx
    leave
    ret
.fbg_argerr:
    FAIL exc_TypeError_type, "_blksize getter takes 1 argument", .fbg_fail
.fbg_fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC fileio_blksize_get_fn


;; ============================================================================
;; fileio_traverse(rdi = self, r14 = visitor) -> rax = 0
;; fileio_traverse / fileio_clear -- and the same pair for BytesIO below.
;;
;; The generic instance_traverse walks every word from the dict slot to
;; tp_basicsize and visits it, because that is where a subclass's __slots__
;; live.  Patching tp_basicsize put the descriptor and the flags in that
;; range, and the collector followed a file descriptor of 3 as an object
;; pointer.  These visit the two things that really are objects and nothing
;; else, which is also cheaper than the generic walk.
;; ============================================================================
DEF_FUNC_LOCAL fileio_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyFileIOObject.inst_dict]
    extern gc_visit_inst_dict
    call gc_visit_inst_dict
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .fit_no_type
    VISIT_PTR rax
.fit_no_type:
    mov rdi, [rbx + PyFileIOObject.fio_name]
    V_TEST_PTR rdi, rax         ; the name is a Value: an adopted descriptor
    ja .fit_no_name             ; leaves an int there, not a pointer
    VISIT_PTR rdi
.fit_no_name:
    mov rdi, [rbx + PyFileIOObject.fio_mode]
    VISIT_PTR rdi
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC fileio_traverse

;; fileio_clear(rdi = self) -> rax = 0
DEF_FUNC_LOCAL fileio_clear, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyFileIOObject.inst_dict]
    test rdi, rdi
    jz .fic_no_dict
    mov qword [rbx + PyFileIOObject.inst_dict], 0
    call obj_decref
.fic_no_dict:
    mov rax, [rbx + PyFileIOObject.fio_name]
    test rax, rax
    jz .fic_no_name
    mov qword [rbx + PyFileIOObject.fio_name], 0
    DECREF_V rax, rcx
.fic_no_name:
    mov rdi, [rbx + PyFileIOObject.fio_mode]
    test rdi, rdi
    jz .fic_done
    mov qword [rbx + PyFileIOObject.fio_mode], 0
    call obj_decref
.fic_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC fileio_clear

;; fileio_dealloc(rdi = self) -> void (closes fd, clears fields, tail-calls base)
DEF_FUNC_LOCAL fileio_dealloc, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    test qword [rbx + PyFileIOObject.fio_flags], FIO_OPEN
    jz .fd_no_fd
    mov rax, [rbx + PyFileIOObject.fio_flags]
    and rax, ~FIO_OPEN
    mov [rbx + PyFileIOObject.fio_flags], rax
    test rax, FIO_CLOSEFD
    jz .fd_no_fd
    mov rdi, [rbx + PyFileIOObject.fio_fd]
    call sys_close
.fd_no_fd:
    mov rax, [rbx + PyFileIOObject.fio_name]
    test rax, rax
    jz .fd_no_name
    mov qword [rbx + PyFileIOObject.fio_name], 0
    DECREF_V rax, rcx
.fd_no_name:
    ; instance_dealloc walks every word from the dict slot to tp_basicsize and
    ; DECREF_VALs it, because that is where a subclass's __slots__ live.  The
    ; four fields below are raw numbers, and a descriptor of 3 read as a Value
    ; is a pointer to address 3.  Zeroing them first makes each a NULL Value,
    ; which the walk skips.
    mov rdi, [rbx + PyFileIOObject.fio_mode]
    test rdi, rdi
    jz .fd_no_mode
    mov qword [rbx + PyFileIOObject.fio_mode], 0
    call obj_decref
.fd_no_mode:
    mov qword [rbx + PyFileIOObject.fio_fd], 0
    mov qword [rbx + PyFileIOObject.fio_flags], 0
    mov qword [rbx + PyFileIOObject.fio_blksize], 0
    mov rdi, rbx
    pop rbx
    leave
    jmp [rel fileio_base_dealloc]
END_FUNC fileio_dealloc

;; ============================================================================
;; io_add_method(rdi = namespace dict, rsi = name cstr, rdx = fn) -> void
;; ============================================================================
IAM_NS    equ 8
IAM_KEY   equ 16
IAM_FN    equ 24
IAM_NAME  equ 32
IAM_FRAME equ 32            ; + 0 pushes = 32

global io_add_method
DEF_FUNC io_add_method, IAM_FRAME
    mov [rbp - IAM_NS], rdi
    mov [rbp - IAM_NAME], rsi   ; parked: builtin_func_new clobbers it, and
                                ; the name is needed again as the dict key
    mov rdi, rdx
    call builtin_func_new
    mov [rbp - IAM_FN], rax
    mov rdi, [rbp - IAM_NAME]
    call str_from_cstr_heap
    mov [rbp - IAM_KEY], rax
    mov rdi, [rbp - IAM_NS]
    mov rsi, rax
    mov rdx, [rbp - IAM_FN]
    call dict_set_str
    mov rdi, [rbp - IAM_FN]
    call obj_decref
    mov rdi, [rbp - IAM_KEY]
    call obj_decref
    leave
    ret
END_FUNC io_add_method

;; ============================================================================
;; iobase_enter_fn(rdi = args, rsi = nargs) -> rax = self, as a Value
;; iobase_exit_fn(rdi = args, rsi = nargs)  -> rax = None, after self.close()
;;
;; _IOBase.__enter__ and _IOBase.__exit__.
;;
;; On _IOBase and not only on the concrete types, because CPython's own
;; Lib/io.py does not build on lib/_io.py's Python IOBase -- it derives a
;; fresh `class IOBase(_io._IOBase, metaclass=abc.ABCMeta)` and everything
;; behind it, so a method that exists only on the Python half is invisible to
;; anything written against `io.IOBase`.  gzip.GzipFile is written against
;; io.BufferedIOBase, and `with gzip.open(...)` was a TypeError saying the
;; object does not support the context manager protocol.
;;
;; __exit__ calls close() by NAME, so a subclass that overrides it -- which
;; every stream in the compression stack does -- gets its own.
;; ============================================================================
IBE_SELF  equ 8
IBE_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL iobase_enter_fn, IBE_FRAME
    test rsi, rsi
    jz .ibe_argerr
    mov rax, [rdi]              ; self, already a Value
    mov [rbp - IBE_SELF], rax

    ; CPython's __enter__ refuses a closed file, and it asks by NAME: every
    ; stream in the compression stack overrides `closed` with a property of
    ; its own, so reading a flag out of the core object would answer for the
    ; wrong half.  bz2.BZ2File is the case -- `with f:` on a closed one has to
    ; raise, and did not.
    mov rdi, rax
    call iob_closed_name
    test rax, rax
    jz .ibe_ok                  ; no memory for the name: treat as not closed
    mov rsi, rax
    mov rdi, [rbp - IBE_SELF]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .ibe_ok                  ; no `closed` attribute at all
    mov rdi, rax
    push rax
    sub rsp, 8
    call obj_is_true            ; err: tested below, once `closed` is released
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    ERR_M1 .fail                ; its __bool__ raised
    test rax, rax
    jnz .ibe_closed

.ibe_ok:
    mov rax, [rbp - IBE_SELF]
    INCREF_V rax, rcx
    leave
    ret
.ibe_closed:
    FAIL exc_ValueError_type, "I/O operation on closed file.", .fail
.ibe_argerr:
    SET_EXC exc_TypeError_type, "__enter__() missing self"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC iobase_enter_fn

;; ============================================================================
;; iob_closed_name() -> rax = the str "closed", borrowed, or 0
;;
;; Built once and kept, the way src/pyo/module.asm keeps PEP 562's hook name:
;; __enter__ asks for it on every `with`.
;; ============================================================================
DEF_FUNC_LOCAL iob_closed_name
    mov rax, [rel iob_closed_cached]
    test rax, rax
    jnz .icn_done
    CSTRING rdi, "closed"
    call str_from_cstr_heap
    test rax, rax
    jz .icn_done
    mov [rel iob_closed_cached], rax
.icn_done:
    leave
    ret
END_FUNC iob_closed_name

section .bss
iob_closed_cached:     resq 1
iob_finalizing_cached: resq 1
iob_flush_cached:      resq 1
iob_close_cached:      resq 1
section .text

;; ============================================================================
;; iob_flush_name() -> rax = the str "flush", borrowed, or 0
;; ============================================================================
DEF_FUNC_LOCAL iob_flush_name
    mov rax, [rel iob_flush_cached]
    test rax, rax
    jnz .ifln_done
    CSTRING rdi, "flush"
    call str_from_cstr_heap
    test rax, rax
    jz .ifln_done
    mov [rel iob_flush_cached], rax
.ifln_done:
    leave
    ret
END_FUNC iob_flush_name

;; ============================================================================
;; iob_close_name() -> rax = the str "close", borrowed, or 0
;; ============================================================================
DEF_FUNC_LOCAL iob_close_name
    mov rax, [rel iob_close_cached]
    test rax, rax
    jnz .icln_done
    CSTRING rdi, "close"
    call str_from_cstr_heap
    test rax, rax
    jz .icln_done
    mov [rel iob_close_cached], rax
.icln_done:
    leave
    ret
END_FUNC iob_close_name

;; ============================================================================
;; iob_finalizing_name() -> rax = the str "_finalizing", borrowed, or 0
;; ============================================================================
DEF_FUNC_LOCAL iob_finalizing_name
    mov rax, [rel iob_finalizing_cached]
    test rax, rax
    jnz .ifn_done
    CSTRING rdi, "_finalizing"
    call str_from_cstr_heap
    test rax, rax
    jz .ifn_done
    mov [rel iob_finalizing_cached], rax
.ifn_done:
    leave
    ret
END_FUNC iob_finalizing_name

;; ============================================================================
;; iobase_del_fn(rdi = args, rsi = nargs) -> rax = None
;;
;; _IOBase.__del__, matching CPython's iobase_finalize:
;; If self.closed is false, sets self._finalizing = True (ignoring attribute
;; errors on slotted subclasses) and calls self.close(), silencing I/O errors
;; during finalization.
;; ============================================================================
IBD_SELF  equ 8
IBD_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL iobase_del_fn, IBD_FRAME
    test rsi, rsi
    jz .ibd_done
    mov rax, [rdi]
    mov [rbp - IBD_SELF], rax
    V_TEST_PTR rax, rcx
    ja .ibd_done

    call iob_closed_name
    test rax, rax
    jz .ibd_clear_done
    mov rdi, [rbp - IBD_SELF]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below (detached/half-built stream)
    test rax, rax
    jz .ibd_clear_done
    mov rdi, rax
    push rdi
    sub rsp, 8
    call obj_is_true            ; err: -1 or 1 both skip close
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rdx
    test rdx, rdx
    jnz .ibd_clear_done         ; closed (1) or __bool__ raised (-1)

    ; Signal close() that it was called from finalization.
    call iob_finalizing_name
    test rax, rax
    jz .ibd_call_close
    mov rdi, [rbp - IBD_SELF]
    mov rcx, [rdi + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_setattr]
    test rcx, rcx
    jz .ibd_call_close
    mov rsi, rax
    lea rdx, [rel bool_true]
    call rcx                    ; err: tp_setattr signals via current_exception, not rax
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ibd_call_close
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref

.ibd_call_close:
    call iob_close_name
    test rax, rax
    jz .ibd_clear_done
    mov rdi, [rbp - IBD_SELF]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below
    test rax, rax
    jz .ibd_clear_done
    mov rdi, rax
    push rdi
    sub rsp, 8
    xor esi, esi
    xor edx, edx
    call obj_call_n             ; err: 0 or exception silenced below
    mov rdx, rax
    add rsp, 8
    pop rdi
    push rdx
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .ibd_clear_done
    DECREF_V rax, rcx

.ibd_clear_done:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ibd_done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ibd_done:
    LOAD_NONE rax
    leave
    ret
END_FUNC iobase_del_fn

;; ============================================================================
;; iobase_exit_fn(rdi = args, rsi = nargs) -> rax = None, or 0 with the
;;   exception close() raised still pending
;; ============================================================================
DEF_FUNC iobase_exit_fn
    test rsi, rsi
    jz .ibx_argerr
    mov rdi, [rdi]
    V_TEST_PTR rdi, rax
    ja .ibx_none
    lea rsi, [rel im_n_close]
    extern dunder_call_1
    call dunder_call_1          ; err: 0, absent or raised, goes to .ibx_maybe_raised
    test rax, rax               ; dunder_call_1 answers with a Value; 0 is absent-or-raised
    jz .ibx_maybe_raised
    ; Already a Value; packing it again read rdx as a tag and handed
    ; DECREF_V a word that was not the object close() returned.
    mov rdi, rax
    DECREF_V rdi, rcx           ; whatever close() answered is discarded
.ibx_none:
    LOAD_NONE rax
    leave
    ret
.ibx_maybe_raised:
    cmp qword [gs:ThreadState.current_exception], 0
    je .ibx_none
    xor eax, eax                ; a NULL Value, with the exception pending
    xor edx, edx
    leave
    ret
.ibx_argerr:
    SET_EXC exc_TypeError_type, "__exit__() missing self"
.fail:
    xor eax, eax
    leave
    ret
END_FUNC iobase_exit_fn

;; ============================================================================
;; io_add_property(rdi = namespace, rsi = name cstr, rdx = getter) -> void
;;
;; A read-only attribute has to be a descriptor, not a dict entry: `closed`
;; is computed from the flags, and an entry would let a caller assign to it
;; and would show up in every instance's __dict__.
;; ============================================================================
IAP_NS    equ 8
IAP_NAME  equ 16
IAP_KEY   equ 24
IAP_PROP  equ 32
IAP_ARG   equ 40
IAP_FRAME equ 48            ; + 0 pushes = 48

global io_add_property
DEF_FUNC io_add_property, IAP_FRAME
    mov [rbp - IAP_NS], rdi
    mov [rbp - IAP_NAME], rsi
    mov rdi, rdx
    call builtin_func_new
    mov [rbp - IAP_ARG], rax

    ; property(fget) -- property_construct is property_type's tp_call, and it
    ; takes the argument array directly.
    lea rdi, [rel property_type]
    lea rsi, [rbp - IAP_ARG]
    mov edx, 1
    call property_construct     ; err: one positional and no keywords, which it never refuses
    mov [rbp - IAP_PROP], rax

    mov rdi, [rbp - IAP_ARG]
    call obj_decref

    mov rdi, [rbp - IAP_NAME]
    call str_from_cstr_heap
    mov [rbp - IAP_KEY], rax
    mov rdi, [rbp - IAP_NS]
    mov rsi, rax
    mov rdx, [rbp - IAP_PROP]
    call dict_set_str
    mov rdi, [rbp - IAP_PROP]
    call obj_decref
    mov rdi, [rbp - IAP_KEY]
    call obj_decref
    leave
    ret
END_FUNC io_add_property

;; ============================================================================
;; io_make_fileio(rdi = _RawIOBase) -> rax = the FileIO type
;; ============================================================================
MFI_BASES equ 8
MFI_NS    equ 16
MFI_NAME  equ 24
MFI_S1    equ 32            ; S1..S3: keys, values and results in flight
MFI_S2    equ 40
MFI_S3    equ 48
MFI_FRAME equ 56            ; 48 + 8 pad, + 1 push = 64, 16-aligned

DEF_FUNC_LOCAL io_make_fileio, MFI_FRAME
    push rbx
    call io_bases1
    mov [rbp - MFI_BASES], rax

    call dict_new
    mov rbx, rax
    mov [rbp - MFI_NS], rax

    IO_METHOD_KW im_n_init,  fileio_init_fn
    IO_METHOD im_n_read,     fileio_read_fn
    IO_METHOD im_n_readall,  fileio_readall_fn
    IO_METHOD im_n_readinto, fileio_readinto_fn
    IO_METHOD im_n_write,    fileio_write_fn
    IO_METHOD im_n_seek,     fileio_seek_fn
    IO_METHOD im_n_tell,     fileio_tell_fn
    IO_METHOD im_n_truncate, fileio_truncate_fn
    IO_METHOD im_n_close,    fileio_close_fn
    IO_METHOD im_n_flush,    fileio_flush_fn
    IO_METHOD im_n_fileno,   fileio_fileno_fn
    IO_METHOD im_n_isatty,   fileio_isatty_fn
    IO_METHOD im_n_reduce,   io_cannot_pickle_fn
    IO_METHOD im_n_reduce_ex, io_cannot_pickle_fn
    IO_METHOD im_n_readable, fileio_readable_fn
    IO_METHOD im_n_writable, fileio_writable_fn
    IO_METHOD im_n_seekable, fileio_seekable_fn
    IO_METHOD im_n_enter,        fileio_enter_fn
    IO_METHOD im_n_exit,         fileio_exit_fn
    IO_METHOD im_n_repr,         fileio_repr_fn
    IO_METHOD im_n_dealloc_warn, fileio_dealloc_warn_fn

    IO_PROPERTY im_a_mode,    fileio_mode_get_fn
    IO_PROPERTY im_a_closed,  fileio_closed_get_fn
    ; Attach FileIO.closed.__doc__ to match CPython's getset docstring.
    lea rdi, [rel im_a_closed]
    call str_from_cstr_heap
    mov [rbp - MFI_S1], rax
    mov rdi, rbx
    mov rsi, rax
    call dict_get               ; err: key was just inserted by IO_PROPERTY
    test rax, rax
    jz .mfi_closed_doc_done
    mov [rbp - MFI_S3], rax
    CSTRING rdi, "True if the file is closed"
    call str_from_cstr_heap
    mov rcx, [rbp - MFI_S3]
    mov [rcx + PyPropertyObject.prop_doc], rax
    mov qword [rcx + PyPropertyObject.prop_getter_doc], 0
    mov rdi, rcx
    call obj_decref
.mfi_closed_doc_done:
    mov rdi, [rbp - MFI_S1]
    call obj_decref
    IO_PROPERTY im_a_closefd, fileio_closefd_get_fn
    IO_PROPERTY im_a_blksize, fileio_blksize_get_fn

    ; __module__ so the repr reads _io.FileIO, as CPython's does.
    lea rdi, [rel im_n_module]
    call str_from_cstr_heap
    mov [rbp - MFI_S1], rax
    lea rdi, [rel im_modattr]
    call str_from_cstr_heap
    mov [rbp - MFI_S2], rax
    mov rdi, rbx
    mov rsi, [rbp - MFI_S1]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - MFI_S2]
    call obj_decref
    mov rdi, [rbp - MFI_S1]
    call obj_decref

    extern dict_add_getset
    mov rdi, rbx
    CSTRING rsi, "_finalizing"
    lea rdx, [rel fileio_get_finalizing]
    lea rcx, [rel fileio_set_finalizing]
    call dict_add_getset

    lea rdi, [rel im_n_FileIO]
    call str_from_cstr_heap
    mov [rbp - MFI_NAME], rax
    mov rdi, rax
    mov rsi, [rbp - MFI_BASES]
    mov rdx, [rbp - MFI_NS]
    call type_from_parts        ; takes over the namespace
    mov rbx, rax
    mov rdi, rbx
    call type_stamp_methods     ; see _IOBase above

    mov rdi, [rbp - MFI_NAME]
    call obj_decref
    mov rdi, [rbp - MFI_BASES]
    call obj_decref

    ; The two patches that make this a C-level type rather than a plain class:
    ; room for the fields past PyInstanceObject's layout, and a dealloc that
    ; closes the descriptor before the generic one releases the dict.
    mov qword [rbx + PyTypeObject.tp_basicsize], PyFileIOObject_size
    mov rdi, rbx
    extern type_mark_opaque
    call type_mark_opaque
    mov [rel io_fileio_type], rbx
    mov rax, [rbx + PyTypeObject.tp_dealloc]
    mov [rel fileio_base_dealloc], rax
    lea rax, [rel fileio_dealloc]
    mov [rbx + PyTypeObject.tp_dealloc], rax
    lea rax, [rel fileio_traverse]
    mov [rbx + PyTypeObject.tp_traverse], rax
    lea rax, [rel fileio_clear]
    mov [rbx + PyTypeObject.tp_clear], rax

    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC io_make_fileio

;; fileio_get_finalizing(rdi = PyFileIOObject*) -> rax = bool
DEF_FUNC_LOCAL fileio_get_finalizing
    lea rax, [rel bool_true]
    test qword [rdi + PyFileIOObject.fio_flags], FIO_FINALIZING
    jnz .ret_bool
    lea rax, [rel bool_false]
.ret_bool:
    INCREF rax
    leave
    ret
END_FUNC fileio_get_finalizing

;; fileio_set_finalizing(rdi = PyFileIOObject*, rsi = val or 0) -> rax = 0 or -1
;; Fails: -1
DEF_FUNC_LOCAL fileio_set_finalizing
    test rsi, rsi
    jz .no_del
    CMP_SYM rsi, bool_true
    je .set_true
    CMP_SYM rsi, bool_false
    je .set_false
    SET_EXC exc_TypeError_type, "attribute value type must be bool"
    mov rax, -1
    leave
    ret
.set_true:
    or qword [rdi + PyFileIOObject.fio_flags], FIO_FINALIZING
    xor eax, eax
    leave
    ret
.set_false:
    and qword [rdi + PyFileIOObject.fio_flags], ~FIO_FINALIZING
    xor eax, eax
    leave
    ret
.no_del:
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "cannot delete attribute"
    mov rax, -1
    leave
    ret
END_FUNC fileio_set_finalizing

;; ============================================================================
;; io_freeze_type_fn(rdi = args, rsi = nargs) -> None or 0
;; Marks a heaptype immutable (TYPE_FLAG_IMMUTABLETYPE) after module init.
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL io_freeze_type_fn
    cmp rsi, 1
    jne .ift_bad
    mov rdi, [rdi + ARG0]
    V_TEST_PTR rdi, rax
    ja .ift_bad
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .ift_bad
    mov rax, TYPE_FLAG_IMMUTABLETYPE
    lock or [rdi + PyTypeObject.tp_flags], rax
    RET_NONE
    leave
    ret
.ift_bad:
    SET_EXC exc_TypeError_type, "_freeze_type() expects a type object"
    RET_NULL
    leave
    ret
END_FUNC io_freeze_type_fn

;; ============================================================================
;; The decorators for lib/'s stand-ins for C types.
;;
;; io_opaque_type_fn(rdi = args, rsi = nargs) -> rax = args[0], its type marked
;;   TYPE_FLAG_OPAQUE and TYPE_FLAG_FINAL
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL io_opaque_type_fn
    mov rdx, TYPE_FLAG_OPAQUE | TYPE_FLAG_FINAL
    leave
    jmp io_mark_type
END_FUNC io_opaque_type_fn

;; io_opaque_base_type_fn(rdi = args, rsi = nargs) -> rax = args[0], its type
;;   marked TYPE_FLAG_OPAQUE alone: it may have subclasses
;; Fails: 0
DEF_FUNC_LOCAL io_opaque_base_type_fn
    mov rdx, TYPE_FLAG_OPAQUE
    leave
    jmp io_mark_type
END_FUNC io_opaque_base_type_fn

;; io_final_type_fn(rdi = args, rsi = nargs) -> rax = args[0], its type marked
;;   TYPE_FLAG_FINAL alone
;; Fails: 0
DEF_FUNC_LOCAL io_final_type_fn
    mov edx, TYPE_FLAG_FINAL
    leave
    jmp io_mark_type
END_FUNC io_final_type_fn

;; io_none_if_unset_fn(rdi = args, rsi = nargs) -> rax = None
;; _none_if_unset(slot): a slot of a stand-in that CPython has as a T_OBJECT
;; member, which reads as None while nothing is in it.
;; Fails: 0
DEF_FUNC_LOCAL io_none_if_unset_fn
    cmp rsi, 1
    jne .bad
    mov rax, [rdi + ARG0]
    V_TEST_PTR rax, rcx
    ja .bad
    extern member_descr_type
    IS_OBJ_TYPE rax, member_descr_type
    jne .bad
    mov qword [rax + PyMemberDescrObject.md_nullable], MD_OBJECT
    RET_NONE
    leave
    ret
.bad:
    SET_EXC exc_TypeError_type, "a slot is expected"
    RET_NULL
    leave
    ret
END_FUNC io_none_if_unset_fn

;; io_mark_type(rdi = args, rsi = nargs, rdx = flags) -> rax = args[0], a type
;;   that now has those flags
;; Fails: 0
DEF_FUNC_LOCAL io_mark_type
    cmp rsi, 1
    jne .bad
    mov rax, [rdi + ARG0]
    V_TEST_PTR rax, rcx
    ja .bad
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .bad
    lock or [rax + PyTypeObject.tp_flags], rdx
    push rax
    push rax
    mov rdi, rax
    call type_name_module
    pop rax
    pop rcx
    INCREF rax
    leave
    ret
.bad:
    SET_EXC exc_TypeError_type, "a type object is expected"
    RET_NULL
    leave
    ret
END_FUNC io_mark_type

;; ============================================================================
;; io_cannot_pickle_fn(rdi = args, rsi = nargs) -> 0 (TypeError)
;; Fails: 0
;; FileIO's, the buffered types' and TextIOWrapper's __reduce__ and
;; __reduce_ex__, for every protocol.
;; ============================================================================
DEF_FUNC io_cannot_pickle_fn
    mov rdi, [rdi]
    extern value_type
    call value_type
    mov rdi, rax
    extern type_short_name
    call type_short_name
    mov rdx, rax
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "cannot pickle '%s' instances"
    extern exc_format
    call exc_format
    RET_NULL
    leave
    ret
END_FUNC io_cannot_pickle_fn
