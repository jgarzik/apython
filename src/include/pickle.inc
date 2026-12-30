; pickle.inc - what the three _pickle files share: modules/pickle.asm (the
; types and the module), pickle_save.asm and pickle_load.asm.
%ifndef PICKLE_INC
%define PICKLE_INC

PK_HIGHEST      equ 5
PK_DEFAULT      equ 4
PK_BATCH        equ 1000
PK_FRAME_MIN    equ 4
PK_FRAME_TARGET equ 64 * 1024
PK_FRAME_HEAD   equ 9
PK_FAST_LIMIT   equ 50          ; nesting at which fast mode looks for cycles
PK_DEPTH_MAX    equ 10000       ; CPython's Py_C_RECURSION_LIMIT

; One entry of the pickler's memo: an object, by identity, and its number.
struc PkMemo
    .key: resq 1                ; an owned Value, 0 when the entry is empty
    .idx: resq 1
endstruc

; Both objects begin with what pk_enter keeps.
struc PkHead
    OB_HEAD
    .user:      resq 1          ; the thread using the object, or 0
    .uses:      resq 1          ; how deep that thread is in it
endstruc

struc PyPickler
    OB_HEAD
    .user:      resq 1
    .uses:      resq 1
    .memo:      resq 1          ; PkMemo[1 << (64 - memo_shift)], or 0
    .memo_shift: resq 1
    .memo_used: resq 1
    .memo_max:  resq 1          ; how many entries fit before it grows
    .out:       resq 1          ; the pickle so far, or what is not yet written
    .out_len:   resq 1
    .out_cap:   resq 1
    .out_lim:   resq 1          ; out_cap; 0 when the next byte opens a frame
    .frame_start: resq 1        ; -1 outside a frame
    .frame_lim: resq 1          ; out_len at which the frame is full
    .depth:     resq 1
    .fast_nesting: resq 1
    .proto:     resd 1
    .bin:       resd 1          ; T_INT, as CPython has it
    .fast:      resd 1
    .framing:   resd 1
    .fix_imports: resd 1
    .spare:     resd 1
    ; Owned Values or 0, PK_REFS of them, for traverse and clear to walk.
    .refs:
    .write:     resq 1
    .pers_func: resq 1
    .dispatch_table: resq 1
    .reducer_override: resq 1
    .buffer_callback: resq 1
    .fast_memo: resq 1
    .refs_end:
    .pers_self: resq 1          ; borrowed: the pickler, when pers_func is its own
endstruc
PK_REFS equ (PyPickler.refs_end - PyPickler.refs) / 8

struc PyUnpickler
    OB_HEAD
    .user:      resq 1
    .uses:      resq 1
    .in:        resq 1          ; the input, which .view holds
    .in_len:    resq 1
    .in_pos:    resq 1
    .prefetched: resq 1         ; how much of it the file has also passed
    .stack:     resq 1          ; Value[]
    .sp:        resq 1
    .cap:       resq 1
    .fence:     resq 1          ; the stack below this is behind a MARK
    .marks:     resq 1          ; int64[]
    .nmarks:    resq 1
    .marks_cap: resq 1
    .memo:      resq 1          ; Value[]
    .memo_cap:  resq 1
    .memo_len:  resq 1
    .line:      resq 1          ; the last line read, NUL-terminated
    .line_cap:  resq 1
    .mark_set:  resd 1
    .proto:     resd 1
    .fix_imports: resd 1
    .spare:     resd 1
    .refs:
    .read:      resq 1
    .readinto:  resq 1
    .readline:  resq 1
    .peek:      resq 1
    .buffers:   resq 1
    .pers_func: resq 1
    .encoding:  resq 1          ; str
    .errors:    resq 1          ; str
    .refs_end:
    .pers_self: resq 1          ; borrowed
    .view:      resb Py_buffer_size
endstruc
UP_REFS equ (PyUnpickler.refs_end - PyUnpickler.refs) / 8

; The interned names, in pk_names; pickle.asm's pk_name_cstrs has the order.
PKN_write            equ 0
PKN_read             equ 1
PKN_readinto         equ 2
PKN_readline         equ 3
PKN_peek             equ 4
PKN_persistent_id    equ 5
PKN_persistent_load  equ 6
PKN_reducer_override equ 7
PKN_dispatch_table   equ 8
PKN_module           equ 9
PKN_qualname         equ 10
PKN_name             equ 11
PKN_main             equ 12
PKN_class            equ 13
PKN_new              equ 14
PKN_newobj           equ 15
PKN_newobj_ex        equ 16
PKN_reduce           equ 17
PKN_reduce_ex        equ 18
PKN_items            equ 19
PKN_append           equ 20
PKN_extend           equ 21
PKN_add              equ 22
PKN_setstate         equ 23
PKN_dict             equ 24
PKN_find_class       equ 25
PKN_latin1           equ 26
PKN_dot              equ 27
PKN_getinitargs      equ 28
PKN_COUNT            equ 29

; What _pickle keeps of other modules, in pk_state; pk_state_rows in pickle.asm
; has the order.
PKS_dispatch_table   equ 0
PKS_ext_registry     equ 1
PKS_inverted         equ 2
PKS_ext_cache        equ 3
PKS_name_2to3        equ 4
PKS_import_2to3      equ 5
PKS_name_3to2        equ 6
PKS_import_3to2      equ 7
PKS_encode           equ 8
PKS_getattr          equ 9
PKS_partial          equ 10
PKS_COUNT            equ 11

%ifndef PICKLE_INC_NO_EXTERN
extern pk_names
extern pk_ensure_state
extern pickling_err_type
extern unpickling_err_type
%endif

%define PKN(n) pk_names + PKN_ %+ n * 8

; Load a per-interpreter pickle state slot into %1.
%macro LOAD_PKS 2
    mov %1, [gs:ThreadState.interp]
    mov %1, [%1 + InterpState.pk_state]
    mov %1, [%1 + PKS_ %+ %2 * 8]
%endmacro

; The opcodes.
OP_MARK            equ '('
OP_STOP            equ '.'
OP_POP             equ '0'
OP_POP_MARK        equ '1'
OP_DUP             equ '2'
OP_FLOAT           equ 'F'
OP_INT             equ 'I'
OP_BININT          equ 'J'
OP_BININT1         equ 'K'
OP_LONG            equ 'L'
OP_BININT2         equ 'M'
OP_NONE            equ 'N'
OP_PERSID          equ 'P'
OP_BINPERSID       equ 'Q'
OP_REDUCE          equ 'R'
OP_STRING          equ 'S'
OP_BINSTRING       equ 'T'
OP_SHORT_BINSTRING equ 'U'
OP_UNICODE         equ 'V'
OP_BINUNICODE      equ 'X'
OP_APPEND          equ 'a'
OP_BUILD           equ 'b'
OP_GLOBAL          equ 'c'
OP_DICT            equ 'd'
OP_EMPTY_DICT      equ '}'
OP_APPENDS         equ 'e'
OP_GET             equ 'g'
OP_BINGET          equ 'h'
OP_INST            equ 'i'
OP_LONG_BINGET     equ 'j'
OP_LIST            equ 'l'
OP_EMPTY_LIST      equ ']'
OP_OBJ             equ 'o'
OP_PUT             equ 'p'
OP_BINPUT          equ 'q'
OP_LONG_BINPUT     equ 'r'
OP_SETITEM         equ 's'
OP_TUPLE           equ 't'
OP_EMPTY_TUPLE     equ ')'
OP_SETITEMS        equ 'u'
OP_BINFLOAT        equ 'G'
OP_PROTO           equ 0x80
OP_NEWOBJ          equ 0x81
OP_EXT1            equ 0x82
OP_EXT2            equ 0x83
OP_EXT4            equ 0x84
OP_TUPLE1          equ 0x85
OP_TUPLE2          equ 0x86
OP_TUPLE3          equ 0x87
OP_NEWTRUE         equ 0x88
OP_NEWFALSE        equ 0x89
OP_LONG1           equ 0x8a
OP_LONG4           equ 0x8b
OP_BINBYTES        equ 'B'
OP_SHORT_BINBYTES  equ 'C'
OP_SHORT_BINUNICODE equ 0x8c
OP_BINUNICODE8     equ 0x8d
OP_BINBYTES8       equ 0x8e
OP_EMPTY_SET       equ 0x8f
OP_ADDITEMS        equ 0x90
OP_FROZENSET       equ 0x91
OP_NEWOBJ_EX       equ 0x92
OP_STACK_GLOBAL    equ 0x93
OP_MEMOIZE         equ 0x94
OP_FRAME           equ 0x95
OP_BYTEARRAY8      equ 0x96
OP_NEXT_BUFFER     equ 0x97
OP_READONLY_BUFFER equ 0x98

%endif ; PICKLE_INC
