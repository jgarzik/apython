; structmod.inc - shared layouts and opcode tags for native `_struct` module.
;
; Shared between src/modules/structmod.asm (format parser, types, cache,
; module API) and src/modules/struct_ops.asm (pack/unpack inner engines).

%ifndef STRUCTMOD_INC
%define STRUCTMOD_INC

%include "object.inc"

; Compiled format item opcodes
SC_PAD    equ 0         ; 'x' pad bytes (repeat = byte count)
SC_BOOL   equ 1         ; '?' bool (1 byte)
SC_I8     equ 2         ; 'b' int8
SC_U8     equ 3         ; 'B' uint8
SC_I16    equ 4         ; 'h' int16
SC_U16    equ 5         ; 'H' uint16
SC_I32    equ 6         ; 'i', std 'l' int32
SC_U32    equ 7         ; 'I', std 'L' uint32
SC_I64    equ 8         ; 'q', native 'l', 'n' int64
SC_U64    equ 9         ; 'Q', native 'L', 'N', 'P' uint64
SC_F16    equ 10        ; 'e' IEEE-754 binary16
SC_F32    equ 11        ; 'f' IEEE-754 binary32
SC_F64    equ 12        ; 'd' IEEE-754 binary64
SC_CHAR   equ 13        ; 'c' 1-byte bytes object
SC_BYTES  equ 14        ; 's' bytes of width repeat (1 arg)
SC_PASCAL equ 15        ; 'p' pascal bytes of width repeat (1 arg)

; Single compiled format entry (24 bytes)
struc StructCode
    .op:      resb 1    ; +0   SC_* opcode
    .big:     resb 1    ; +1   1 if big-endian ('>'/'!'), 0 if little-endian
    .letter:  resb 1    ; +2   original format char (for range error messages)
    .native:  resb 1    ; +3   1 for "@", the machine's own sizes
    .pad0:    resb 4    ; +4..7
    .offset:  resq 1    ; +8   byte offset in packed buffer
    .repeat:  resq 1    ; +16  repeat count (or width for 'x'/'s'/'p')
endstruc

; _struct.Struct instance (64 bytes, GC-tracked, weakrefable, basetype)
struc PyStructObject
    OB_HEAD
    .s_size:   resq 1   ; +24  packed byte size (-1 if uninitialized)
    .s_nargs:  resq 1   ; +32  packed item count (-1 if uninitialized)
    .s_fmt:    resq 1   ; +40  owned PyStrObject* (or 0 if uninitialized)
    .s_codes:  resq 1   ; +48  ap_malloc'd StructCode[] (or 0)
    .s_ncodes: resq 1   ; +56  number of StructCode entries
endstruc

; _struct.unpack_iterator instance (144 bytes, GC-tracked)
struc PyUnpackIterObject
    OB_HEAD
    .ui_struct: resq 1          ; +24  owned PyStructObject* (0 once exhausted)
    .ui_pos:    resq 1          ; +32  current byte offset
    .ui_end:    resq 1          ; +40  total buffer byte length
    .ui_view:   resb Py_buffer_size ; +48..+143  96-byte Py_buffer
endstruc

%endif ; STRUCTMOD_INC
