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
