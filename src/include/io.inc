; io.inc - _io module object layouts (FileIO, BytesIO, _BytesIOBuffer)

%ifndef IO_INC
%define IO_INC

%include "object.inc"

; BytesIO.getbuffer() exporter proxy (_io._BytesIOBuffer)
struc PyBytesIOBufObject
    OB_HEAD
    .biob_bio:      resq 1      ; +24: owned PyBytesIOObject*
endstruc

; _io.FileIO.  Begins with PyInstanceObject's layout (PyObject + inst_dict),
; because FileIO is a heaptype built with type_from_parts over _RawIOBase:
; instance_new allocates tp_basicsize and zero-fills, so the fields below start
; where the base's layout ends and cost nothing but a patched tp_basicsize.
struc PyFileIOObject
    OB_HEAD
    .inst_dict:   resq 1  ; +24: the tp_dictoffset _RawIOBase hands down
    .fio_fd:      resq 1  ; +32: the descriptor, meaningless unless FIO_OPEN
    .fio_flags:   resq 1  ; +40
    .fio_name:    resq 1  ; +48: the name as given, a Value -- an adopted
                          ;      descriptor makes it an int, not a str
    .fio_blksize: resq 1  ; +56: st_blksize, what readall() grows by
    .fio_mode:    resq 1  ; +64: the mode string, strong
endstruc

FIO_OPEN       equ 0x01
FIO_READABLE   equ 0x02
FIO_WRITABLE   equ 0x04
FIO_APPENDING  equ 0x08
FIO_CREATED    equ 0x10
FIO_CLOSEFD    equ 0x20
; Whether seekability has been asked yet, and the answer.  One lseek settles
; it, and a pipe must answer False rather than raising every time.
FIO_SEEK_KNOWN equ 0x40
FIO_SEEKABLE   equ 0x80

; _io.BytesIO.  Laid out like PyFileIOObject and for the same reason: a
; heaptype over _BufferedIOBase whose tp_basicsize is patched, so the fields
; below sit past the instance header the base hands down.
struc PyBytesIOObject
    OB_HEAD
    .inst_dict:   resq 1  ; +24
    .bio_buf:     resq 1  ; +32: the storage, or 0 once closed
    .bio_size:    resq 1  ; +40: bytes written, which is what getvalue returns
    .bio_cap:     resq 1  ; +48: bytes allocated
    .bio_pos:     resq 1  ; +56: the read/write cursor
    .bio_exports: resq 1  ; +64: live getbuffer() views, which block a resize
endstruc

; _io.StringIO.  Heaptype over _TextIOBase with patched tp_basicsize.
; Contiguous UTF-8 buffer with cached byte/codepoint cursor and ASCII flag.
struc PyStringIOObject
    OB_HEAD
    .inst_dict:    resq 1  ; +24
    .sio_buf:      resq 1  ; +32: UTF-8 byte buffer (ap_malloc), 0 when closed/uninit
    .sio_bytes:    resq 1  ; +40: live UTF-8 byte count
    .sio_cap:      resq 1  ; +48: allocated byte capacity
    .sio_chars:    resq 1  ; +56: live codepoint count (== sio_bytes iff ASCII)
    .sio_pos:      resq 1  ; +64: cursor in codepoints (>= 0, may exceed sio_chars)
    .sio_byte_pos: resq 1  ; +72: cursor in bytes (exact if sio_pos <= sio_chars)
    .sio_flags:    resq 1  ; +80: state flags, newline mode, and seennl bitmask
endstruc

SIO_OK          equ 0x0001
SIO_CLOSED      equ 0x0002
SIO_NONASCII    equ 0x0004
; Newline mode (bits 4..6)
SIO_NL_LF       equ 0x0000  ; newline="\n" (default)
SIO_NL_NONE     equ 0x0010  ; newline=None (universal, translate to \n)
SIO_NL_EMPTY    equ 0x0020  ; newline=""   (universal, no translate)
SIO_NL_CR       equ 0x0030  ; newline="\r" (translate \n -> \r on write)
SIO_NL_CRLF     equ 0x0040  ; newline="\r\n" (translate \n -> \r\n on write)
SIO_NL_MASK     equ 0x0070
; Seen newlines bitmask (bits 8..10, matches CPython: 1=\n, 2=\r, 4=\r\n)
SIO_SEEN_LF     equ 0x0100
SIO_SEEN_CR     equ 0x0200
SIO_SEEN_CRLF   equ 0x0400
SIO_SEEN_SHIFT  equ 8

; _io.BufferedReader / BufferedWriter / BufferedRandom.
; All three share this layout over _BufferedIOBase with patched tp_basicsize.
; Read window:  b_buf[b_pos .. b_read_end)      when b_read_end >= 0
; Write window: b_buf[b_write_pos .. b_write_end) when b_write_pos >= 0
; Invariant: read window and write window are never simultaneously non-empty.
struc PyBufferedObject
    OB_HEAD
    .inst_dict:      resq 1  ; +24
    .b_raw:          resq 1  ; +32: owned underlying raw stream (0 if uninit/detached)
    .b_buf:          resq 1  ; +40: malloc'd I/O buffer (b_size bytes)
    .b_size:         resq 1  ; +48: buffer_size (> 0 once initialized)
    .b_pos:          resq 1  ; +56: read cursor within b_buf
    .b_read_end:     resq 1  ; +64: end of valid read bytes (-1 if none)
    .b_write_pos:    resq 1  ; +72: start of dirty write bytes (-1 if none)
    .b_write_end:    resq 1  ; +80: end of dirty write bytes
    .b_owner:        resq 1  ; +88: ThreadState* owning stream lock, or 0
    .b_fork_gen:     resq 1  ; +96: rt_fork_gen for post-fork lock reset
    .b_raw_dict_ver: resq 1  ; +104: FileIO inst_dict dk_version snapshot
    .b_flags:        resd 1  ; +112: BUF_* flags
    .b_lock_word:    resd 1  ; +116: futex word (0=free, 1=locked, 2=waiters)
endstruc

BUF_OK          equ 0x01
BUF_READABLE    equ 0x02
BUF_WRITABLE    equ 0x04
BUF_DETACHED    equ 0x08
BUF_FAST_FILEIO equ 0x10

; Registration into a type namespace held in rbx (io.asm, io_bytesio.asm).
; IO_METHOD_KW name, impl -- a method that takes keywords
%macro IO_METHOD_KW 2
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    extern dict_add_builtin_func_kw
    call dict_add_builtin_func_kw
%endmacro

; IO_METHOD name, impl / IO_PROPERTY name, getter
%macro IO_METHOD 2              ; %1 = name symbol, %2 = implementation
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    call io_add_method
%endmacro

%macro IO_PROPERTY 2            ; %1 = name symbol, %2 = the getter
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    call io_add_property
%endmacro

%endif ; IO_INC
