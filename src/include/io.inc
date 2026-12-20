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
FIO_FINALIZING equ 0x100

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
BUF_FINALIZING  equ 0x20

; _io.IncrementalNewlineDecoder.  Heaptype over object with patched tp_basicsize.
struc PyNLDecoderObject
    OB_HEAD
    .inst_dict:     resq 1  ; +24
    .nld_decoder:   resq 1  ; +32: owned wrapped decoder, or 0 (None)
    .nld_errors:    resq 1  ; +40: owned errors str ("strict" default)
    .nld_translate: resd 1  ; +48: 0 or 1
    .nld_seennl:    resd 1  ; +52: 0..7 (1=\n, 2=\r, 4=\r\n)
    .nld_pendingcr: resd 1  ; +56: 0 or 1
    .nld_inited:    resd 1  ; +60: 0 until __init__ runs
endstruc

; _io.TextIOWrapper.  Heaptype over _TextIOBase with patched tp_basicsize.
struc PyTextIOWrapperObject
    OB_HEAD
    .inst_dict:      resq 1  ; +24
    .t_buffer:       resq 1  ; +32: owned underlying binary buffer (0 if uninit/detached)
    .t_encoding:     resq 1  ; +40: owned encoding str
    .t_errors:       resq 1  ; +48: owned errors str
    .t_encoder:      resq 1  ; +56: owned incremental encoder (or 0)
    .t_decoder:      resq 1  ; +64: owned incremental decoder (or 0)
    .t_dec_str:      resq 1  ; +72: owned PyStrObject* of decoded chars (or 0)
    .t_dec_pos:      resq 1  ; +80: consumed codepoint offset in t_dec_str
    .t_dec_bpos:     resq 1  ; +88: consumed byte offset in t_dec_str
    .t_snapshot_b:   resq 1  ; +96: owned PyBytesObject* snapshot input (or 0)
    .t_snapshot_flg: resq 1  ; +104: snapshot decoder flags
    .t_pending_buf:  resq 1  ; +112: malloc'd pending encoded write bytes (or 0)
    .t_pending_len:  resq 1  ; +120: live bytes in t_pending_buf
    .t_pending_cap:  resq 1  ; +128: capacity of t_pending_buf
    .t_chunk_size:   resq 1  ; +136: _CHUNK_SIZE (default 8192)
    .t_buf_dict_ver: resq 1  ; +144: buffer.inst_dict dk_version snapshot
    .t_flags:        resd 1  ; +152: TW_* flags
    .t_nl_mode:      resd 1  ; +156: TW_NL_* (0=None, 1="", 2="\n", 3="\r", 4="\r\n")
    .t_fast_enc:     resd 1  ; +160: TW_ENC_* (0=custom, 1=utf8, 2=ascii, 3=latin1)
    .t_seennl:       resd 1  ; +164: inline decoder seennl bitmask (0..7)
    .t_utf8_carry:   resb 4  ; +168: 0..3 incomplete trailing UTF-8 bytes
    .t_utf8_clen:    resb 1  ; +172: carry byte count (0..3)
    .t_pending_cr:   resb 1  ; +173: pending '\r' for inline universal decoder
    .t_pad:          resb 2  ; +174
    .t_write_ver:    resq 1  ; +176: inst_dict dk_version snapshot (no "write" key)
endstruc

TW_OK            equ 0x0001
TW_SEEKABLE      equ 0x0002
TW_TELLING       equ 0x0004
TW_HAS_READ1     equ 0x0008
TW_LINE_BUF      equ 0x0010
TW_WRITE_THROUGH equ 0x0020
TW_HAS_READ      equ 0x0040  ; at least one read performed (blocks reconfigure)
TW_FAST_BUF      equ 0x0080  ; t_buffer is exact BufferedReader/Writer/Random
TW_WRITABLE      equ 0x1000  ; what the buffer said when the wrapper was made
TW_HAS_SNAPSHOT  equ 0x0100  ; t_snapshot is active (t_snapshot_b may be empty)
TW_STRICT_ERR    equ 0x0200  ; t_errors == "strict"
TW_WRITE_VER_OK  equ 0x0400  ; t_write_ver holds verified unshadowed dk_version
TW_FINALIZING    equ 0x0800

; Change bits of a live wrapper's t_flags.  Threads may share the wrapper, so
; the change is atomic; a bit that is already right is not written at all.
; %1 = PyTextIOWrapperObject* reg, %2 = one TW_* bit.  Clobbers flags.
%macro TW_SET 2
    HG_TW_FLAGS %1
    test dword [%1 + PyTextIOWrapperObject.t_flags], %2
    jnz %%done
    lock or dword [%1 + PyTextIOWrapperObject.t_flags], %2
%%done:
%endmacro

%macro TW_CLEAR 2
    HG_TW_FLAGS %1
    test dword [%1 + PyTextIOWrapperObject.t_flags], %2
    jz %%done
    lock and dword [%1 + PyTextIOWrapperObject.t_flags], ~(%2)
%%done:
%endmacro

%macro HG_TW_FLAGS 1            ; the word is atomic: no races to report
%ifdef HELGRIND
    add %1, PyTextIOWrapperObject.t_flags
    HG_DISABLE_CHECKING %1, 4
    sub %1, PyTextIOWrapperObject.t_flags
%endif
%endmacro

; Newline modes for TextIOWrapper
TW_NL_NONE       equ 0       ; newline=None (universal, translate to '\n')
TW_NL_EMPTY      equ 1       ; newline=""   (universal, no translate, no write translate)
TW_NL_LF         equ 2       ; newline="\n" (split '\n', write '\n')
TW_NL_CR         equ 3       ; newline="\r" (split '\r', write '\n'->'\r')
TW_NL_CRLF       equ 4       ; newline="\r\n" (split '\r\n', write '\n'->'\r\n')

; Fast encoding kinds
TW_ENC_CUSTOM    equ 0
TW_ENC_UTF8      equ 1
TW_ENC_ASCII     equ 2
TW_ENC_LATIN1    equ 3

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
