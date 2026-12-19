; csv.asm - the native _csv module: the dialect, the reader, the writer and the
; dialect registry.  stdlib/csv.py is the layer above it.
;
; Text is UTF-8 here, so a dialect carries a table of 256 bytes saying which
; ones can begin a character it treats specially.  A run of other bytes is
; copied whole, and only a marked byte is decoded and compared.
;
; The reader and the writer each keep one growing buffer.  A call takes it out
; of the object for as long as it runs and puts it back at the end, so a second
; thread, or an input iterator that calls back into the same reader, finds no
; buffer and starts its own.

%include "macros.inc"
%include "object.inc"
%include "methodinit.inc"
%include "clinic.inc"

extern add_new_staticmethod
extern ap_free
extern ap_memcpy
extern ap_realloc
extern ba_add_fn
extern builtin_sub_alloc
extern call_iternext
extern clinic_bind
extern core_publish
extern core_publish_str
extern dict_add_getset
extern dict_get
extern dict_new
extern dict_pop_key
extern dict_set
extern dict_set_str
extern exc_AttributeError_type
extern exc_Exception_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_format
extern float_type_call
extern gc_dealloc
extern gc_untrack
extern gc_visit_subclass
extern get_iterator
extern instance_setattr
extern int_fits_i64
extern int_to_i64
extern int_type
extern iter_self
extern list_append_steal
extern list_from_iterable
extern list_new
extern member_descr_new
extern module_new
extern new_check_class
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern obj_str
extern oserror_is_number
extern str_from_cstr_heap
extern str_intern_cstr
extern str_new
extern str_new_heap
extern str_type
extern tuple_new
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern val_from_i64

QUOTE_MINIMAL    equ 0
QUOTE_ALL        equ 1
QUOTE_NONNUMERIC equ 2
QUOTE_NONE       equ 3
QUOTE_STRINGS    equ 4
QUOTE_NOTNULL    equ 5

;; One character of a dialect.  Unset is the code point CSV_NOT_SET, which no
;; text holds, and no bytes.
CSV_NOT_SET equ 0xFFFFFFFF
struc CsvChar
    .cp:    resd 1
    .len:   resd 1              ; bytes of .utf8 in use
    .utf8:  resq 1
endstruc

CSV_READ  equ 1                 ; .special: the reader must look at this byte
CSV_WRITE equ 2                 ;           the writer must

struc PyCsvDialect
    OB_HEAD
    .lineterminator:   resq 1   ; +24: str, owned
    .delimiter:        resb CsvChar_size
    .quotechar:        resb CsvChar_size
    .escapechar:       resb CsvChar_size
    .quoting:          resq 1
    .doublequote:      resb 1
    .skipinitialspace: resb 1
    .strict:           resb 1
    .pad:              resb 5
    .special:          resb 256
endstruc

struc PyCsvReader
    OB_HEAD
    .input_iter:       resq 1   ; +24: owned
    .dialect:          resq 1   ; +32: owned
    .block:            resq 1   ; +40: the idle CsvBuf block, or 0
    .line_num:         resq 1
endstruc

struc PyCsvWriter
    OB_HEAD
    .write:            resq 1   ; +24: a callable Value, owned
    .dialect:          resq 1   ; +32: owned
    .block:            resq 1   ; +40: the idle CsvBuf block, or 0
endstruc

;; A growing buffer, in the frame that uses it.  The block starts with its own
;; capacity, so that a pointer is all an object has to keep.
struc CsvBuf
    .len:   resq 1
    .block: resq 1              ; { dq capacity, bytes... }, or 0
endstruc

section .text

;; ############################################################################
;;                       CHARACTERS AND BUFFERS
;; ############################################################################

;; csv_char(rsi = the first byte of a character) -> ecx = its code point,
;;   edx = its length in bytes
;; ABI: leaf
DEF_FUNC_BARE_LOCAL csv_char
    movzx ecx, byte [rsi]
    mov edx, 1
    cmp cl, 0x80
    jae .multi
    ret
.multi:
    movzx eax, byte [rsi + 1]
    and eax, 0x3F
    cmp cl, 0xE0
    jae .three
    and ecx, 0x1F
    shl ecx, 6
    or ecx, eax
    mov edx, 2
    ret
.three:
    cmp cl, 0xF0
    jae .four
    and ecx, 0x0F
    shl ecx, 6
    or ecx, eax
    movzx eax, byte [rsi + 2]
    and eax, 0x3F
    shl ecx, 6
    or ecx, eax
    mov edx, 3
    ret
.four:
    and ecx, 0x07
    shl ecx, 6
    or ecx, eax
    movzx eax, byte [rsi + 2]
    and eax, 0x3F
    shl ecx, 6
    or ecx, eax
    movzx eax, byte [rsi + 3]
    and eax, 0x3F
    shl ecx, 6
    or ecx, eax
    mov edx, 4
    ret
END_FUNC csv_char

;; csv_count(rdi = text, rsi = its bytes) -> rax = its characters
;; ABI: leaf
DEF_FUNC_BARE_LOCAL csv_count
    xor eax, eax
    add rsi, rdi
.loop:
    cmp rdi, rsi
    jae .done
    xor ecx, ecx
    cmp byte [rdi], -64         ; signed: a continuation byte is below it
    setge cl
    add rax, rcx
    inc rdi
    jmp .loop
.done:
    ret
END_FUNC csv_count

;; csv_buf_room(rdi = a CsvBuf, rsi = bytes wanted) -> rax = where to put them
DEF_FUNC_LOCAL csv_buf_room
    push rbx
    push r12
    mov rbx, rdi
    add rsi, [rbx + CsvBuf.len]
    mov rax, [rbx + CsvBuf.block]
    test rax, rax
    jz .grow
    cmp rsi, [rax]
    ja .grow
.have:
    mov rcx, [rbx + CsvBuf.len]
    lea rax, [rax + rcx + 8]
    pop r12
    pop rbx
    leave
    ret
.grow:
    lea r12, [rsi*2 + 1024]
    mov rdi, rax
    lea rsi, [r12 + 8]
    call ap_realloc
    mov [rax], r12
    mov [rbx + CsvBuf.block], rax
    jmp .have
END_FUNC csv_buf_room

;; csv_buf_add(rdi = a CsvBuf, rsi = bytes, rdx = how many) -> nothing
DEF_FUNC_LOCAL csv_buf_add, 8           ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rsi, rdx
    call csv_buf_room
    mov rdi, rax
    mov rsi, r12
    mov rdx, r13
    call ap_memcpy
    add [rbx + CsvBuf.len], r13
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC csv_buf_add

;; csv_buf_give(rdi = the object's .block field, rsi = a block or 0) -> nothing
;; Puts a buffer back, and frees one another call put there meanwhile.
DEF_FUNC_LOCAL csv_buf_give
    xchg rsi, [rdi]
    test rsi, rsi
    jz .done
    mov rdi, rsi
    call ap_free
.done:
    leave
    ret
END_FUNC csv_buf_give

;; csv_is_str(rdi = Value) -> eax = 1 for a str or a subclass's instance
;; ABI: leaf
DEF_FUNC_BARE_LOCAL csv_is_str
    V_TEST_PTR rdi, rax
    ja .no
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC csv_is_str

;; csv_drop_exc() -> nothing; whatever exception is pending is forgotten
DEF_FUNC_LOCAL csv_drop_exc
    xor edi, edi
    xchg rdi, [gs:ThreadState.current_exception]
    XDECREF_V rdi, rcx
    leave
    ret
END_FUNC csv_drop_exc

;; ############################################################################
;;                       DIALECT
;; ############################################################################

;; csv_set_ascii(rdi = a CsvChar, esi = an ASCII character) -> nothing
;; ABI: leaf
DEF_FUNC_BARE_LOCAL csv_set_ascii
    mov [rdi + CsvChar.cp], esi
    mov dword [rdi + CsvChar.len], 1
    mov [rdi + CsvChar.utf8], rsi
    ret
END_FUNC csv_set_ascii

;; csv_set_char(rdi = a CsvChar, rsi = Value, rdx = the option's name,
;;              ecx = whether None unsets it) -> rax = 0
;; Fails: -1
CSC_NAME  equ 8
CSC_FRAME equ 8             ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL csv_set_char, CSC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov [rbp - CSC_NAME], rdx
    mov r13d, ecx
    test ecx, ecx
    jz .must_be_str
    IS_NONE rsi
    je .unset
.must_be_str:
    mov rdi, rsi
    call csv_is_str
    test eax, eax
    jz .not_str
    cmp qword [r12 + PyStrObject.ob_length], 1
    jne .not_one
    lea rsi, [r12 + PyStrObject.data]
    call csv_char
    mov [rbx + CsvChar.cp], ecx
    mov [rbx + CsvChar.len], edx
    mov rax, [rsi]
    mov [rbx + CsvChar.utf8], rax
    jmp .ok
.unset:
    mov dword [rbx + CsvChar.cp], CSV_NOT_SET
    mov dword [rbx + CsvChar.len], 0
.ok:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_str:
    CSTRING rsi, `"%s" must be string, not %T`
    CSTRING rax, `"%s" must be string or None, not %T`
    test r13d, r13d
    cmovnz rsi, rax
    mov rcx, r12
    jmp .raise
.not_one:
    CSTRING rsi, `"%s" must be a 1-character string`
.raise:
    lea rdi, [rel exc_TypeError_type]
    mov rdx, [rbp - CSC_NAME]
    call exc_format
    mov rax, -1
    jmp .out
END_FUNC csv_set_char

;; csv_set_flag(rdi = a byte, rsi = Value or 0, edx = what 0 stands for)
;;   -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL csv_set_flag, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov eax, edx
    test rsi, rsi
    jz .store
    mov rdi, rsi
    call obj_is_true
    ERR_M1 .out
.store:
    mov [rbx], al
    xor eax, eax
.out:
    pop rbx
    leave
    ret
END_FUNC csv_set_flag

;; csv_mark(rdi = a dialect, rsi = a CsvChar of it) -> nothing
;; ABI: leaf
DEF_FUNC_BARE_LOCAL csv_mark
    cmp dword [rsi + CsvChar.len], 0
    je .done
    movzx eax, byte [rsi + CsvChar.utf8]
    mov byte [rdi + PyCsvDialect.special + rax], CSV_READ | CSV_WRITE
.done:
    ret
END_FUNC csv_mark

;; csv_lookup(rdi = a dialect's name, a Value) -> rax = the dialect, owned
;; Fails: 0
DEF_FUNC_LOCAL csv_lookup
    mov rsi, rdi
    mov rdi, [rel csv_dialects]
    call dict_get
    ERR_PENDING .out
    test rax, rax
    jnz .out
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "unknown dialect"
    extern set_exception
    call set_exception
    RET_NULL
.out:
    leave
    ret
END_FUNC csv_lookup

;; ============================================================================
;; csv_dialect_new(rdi = type, rsi = args, rdx = nargs) -> rax = a dialect
;; Fails: 0
;;
;; Every argument is held while the rest are fetched from the dialect given,
;; whose attributes may be properties that run anything.
;; ============================================================================
CDN_SLOTS equ 72            ; nine owned Values, or 0
CDN_TYPE  equ 80
CDN_FRAME equ 80            ; + 2 pushes = 96, 16-aligned
CDN_DIALECT      equ CDN_SLOTS
CDN_DELIMITER    equ CDN_SLOTS - 8
CDN_DOUBLEQUOTE  equ CDN_SLOTS - 16
CDN_ESCAPECHAR   equ CDN_SLOTS - 24
CDN_TERMINATOR   equ CDN_SLOTS - 32
CDN_QUOTECHAR    equ CDN_SLOTS - 40
CDN_QUOTING      equ CDN_SLOTS - 48
CDN_SKIPSPACE    equ CDN_SLOTS - 56
CDN_STRICT       equ CDN_SLOTS - 64
DEF_FUNC_LOCAL csv_dialect_new, CDN_FRAME
    push rbx
    push r12
    mov [rbp - CDN_TYPE], rdi
    xor ebx, ebx                ; the new dialect
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel csv_spec_dialect]
    lea rcx, [rbp - CDN_SLOTS]
    call clinic_bind
    ERR_M1 .refused
    xor r12d, r12d
.hold:
    mov rdi, [rbp - CDN_SLOTS + r12*8]
    INCREF_V rdi, rcx
    inc r12d
    cmp r12d, 9
    jb .hold

    mov rdi, [rbp - CDN_DIALECT]
    test rdi, rdi
    jz .allocate
    call csv_is_str
    test eax, eax
    jz .not_a_name
    mov rdi, [rbp - CDN_DIALECT]
    call csv_lookup
    ERR_NULL .fail
    mov rdi, [rbp - CDN_DIALECT]
    mov [rbp - CDN_DIALECT], rax
    DECREF_V rdi, rcx
.not_a_name:
    ; A dialect with nothing to change is the answer itself.
    mov rdi, [rbp - CDN_DIALECT]
    V_TEST_PTR rdi, rax
    ja .fetch
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel csv_dialect_type]
    call type_is_subtype
    test eax, eax
    jz .fetch
    mov ecx, 1
.any_given:
    cmp qword [rbp - CDN_SLOTS + rcx*8], 0
    jne .fetch
    inc ecx
    cmp ecx, 9
    jb .any_given
    mov rax, [rbp - CDN_DIALECT]
    jmp .out

.fetch:
    mov r12d, 1
.fetch_loop:
    cmp qword [rbp - CDN_SLOTS + r12*8], 0
    jne .fetched
    mov rdi, [rbp - CDN_DIALECT]
    lea rsi, [rel csv_attr_names]
    mov rsi, [rsi + r12*8 - 8]
    call obj_getattr_opt        ; err: any failure leaves the default
    mov [rbp - CDN_SLOTS + r12*8], rax
    test rax, rax
    jnz .fetched
    call csv_drop_exc
.fetched:
    inc r12d
    cmp r12d, 9
    jb .fetch_loop

.allocate:
    mov rdi, [rbp - CDN_TYPE]
    call builtin_sub_alloc
    mov rbx, rax

    lea rdi, [rbx + PyCsvDialect.delimiter]
    mov esi, ','
    call csv_set_ascii
    mov rsi, [rbp - CDN_DELIMITER]
    test rsi, rsi
    jz .doublequote
    lea rdi, [rbx + PyCsvDialect.delimiter]
    lea rdx, [rel csv_n_delimiter]
    xor ecx, ecx
    call csv_set_char
    ERR_M1 .fail
.doublequote:
    lea rdi, [rbx + PyCsvDialect.doublequote]
    mov rsi, [rbp - CDN_DOUBLEQUOTE]
    mov edx, 1
    call csv_set_flag
    ERR_M1 .fail

    mov dword [rbx + PyCsvDialect.escapechar + CsvChar.cp], CSV_NOT_SET
    mov rsi, [rbp - CDN_ESCAPECHAR]
    test rsi, rsi
    jz .terminator
    lea rdi, [rbx + PyCsvDialect.escapechar]
    lea rdx, [rel csv_n_escapechar]
    mov ecx, 1
    call csv_set_char
    ERR_M1 .fail

.terminator:
    mov rdi, [rbp - CDN_TERMINATOR]
    test rdi, rdi
    jz .terminator_default
    IS_NONE rdi
    je .quotechar               ; refused below, after the other options
    call csv_is_str
    test eax, eax
    jz .bad_terminator
    mov rax, [rbp - CDN_TERMINATOR]
    INCREF_OBJ rax, rcx
    jmp .have_terminator
.terminator_default:
    CSTRING rdi, `\r\n`
    mov esi, 2
    call str_new
.have_terminator:
    mov [rbx + PyCsvDialect.lineterminator], rax

.quotechar:
    lea rdi, [rbx + PyCsvDialect.quotechar]
    mov esi, '"'
    call csv_set_ascii
    mov rsi, [rbp - CDN_QUOTECHAR]
    test rsi, rsi
    jz .quoting
    lea rdi, [rbx + PyCsvDialect.quotechar]
    lea rdx, [rel csv_n_quotechar]
    mov ecx, 1
    call csv_set_char
    ERR_M1 .fail

.quoting:
    mov rdi, [rbp - CDN_QUOTING]
    xor eax, eax
    test rdi, rdi
    jz .have_quoting
    V_EXACT_INT_OR rdi, rax, .bad_quoting
    call int_fits_i64
    test eax, eax
    jz .quoting_too_large
    mov rdi, [rbp - CDN_QUOTING]
    call int_to_i64
    movsxd rcx, eax
    cmp rcx, rax
    jne .quoting_too_large
.have_quoting:
    mov [rbx + PyCsvDialect.quoting], rax

    lea rdi, [rbx + PyCsvDialect.skipinitialspace]
    mov rsi, [rbp - CDN_SKIPSPACE]
    xor edx, edx
    call csv_set_flag
    ERR_M1 .fail
    lea rdi, [rbx + PyCsvDialect.strict]
    mov rsi, [rbp - CDN_STRICT]
    xor edx, edx
    call csv_set_flag
    ERR_M1 .fail

    cmp qword [rbx + PyCsvDialect.quoting], QUOTE_NOTNULL
    ja .bad_style
    cmp qword [rbp - CDN_QUOTING], 0
    jne .quoting_given
    mov rax, [rbp - CDN_QUOTECHAR]
    IS_NONE rax
    jne .quoting_given
    mov qword [rbx + PyCsvDialect.quoting], QUOTE_NONE
.quoting_given:
    cmp qword [rbx + PyCsvDialect.quoting], QUOTE_NONE
    je .quoting_ok
    cmp dword [rbx + PyCsvDialect.quotechar + CsvChar.len], 0
    je .no_quotechar
.quoting_ok:
    cmp qword [rbx + PyCsvDialect.lineterminator], 0
    je .no_terminator

    mov byte [rbx + PyCsvDialect.special + 10], CSV_READ | CSV_WRITE
    mov byte [rbx + PyCsvDialect.special + 13], CSV_READ | CSV_WRITE
    mov rdx, [rbx + PyCsvDialect.lineterminator]
    mov rcx, [rdx + PyStrObject.ob_size]
.mark_terminator:
    dec rcx
    js .terminator_marked
    movzx eax, byte [rdx + PyStrObject.data + rcx]
    cmp al, -64                 ; signed: a continuation byte is below it
    jl .mark_terminator
    or byte [rbx + PyCsvDialect.special + rax], CSV_WRITE
    jmp .mark_terminator
.terminator_marked:
    mov rdi, rbx
    lea rsi, [rbx + PyCsvDialect.delimiter]
    call csv_mark
    lea rsi, [rbx + PyCsvDialect.quotechar]
    call csv_mark
    lea rsi, [rbx + PyCsvDialect.escapechar]
    call csv_mark

.release:
    xor r12d, r12d
.release_loop:
    mov rdi, [rbp - CDN_SLOTS + r12*8]
    XDECREF_V rdi, rcx
    inc r12d
    cmp r12d, 9
    jb .release_loop
    mov rax, rbx
.out:
    pop r12
    pop rbx
    leave
    ret
.refused:
    RET_NULL
    jmp .out

.bad_terminator:
    FAIL exc_TypeError_type, `"lineterminator" must be a string`, .fail
.bad_quoting:
    FAIL exc_TypeError_type, `"quoting" must be an integer`, .fail
.quoting_too_large:
    FAIL exc_OverflowError_type, "Python int too large to convert to C int", .fail
.bad_style:
    FAIL exc_TypeError_type, `bad "quoting" value`, .fail
.no_quotechar:
    FAIL exc_TypeError_type, "quotechar must be set if quoting enabled", .fail
.no_terminator:
    SET_EXC exc_TypeError_type, "lineterminator must be set"
.fail:
    mov rdi, rbx
    xor ebx, ebx
    test rdi, rdi
    jz .release
    call obj_decref
    jmp .release
END_FUNC csv_dialect_new

;; csv_dialect_method_new(args = (cls, ...), nargs) -> rax = a dialect
;; Fails: 0
DEF_FUNC_LOCAL csv_dialect_method_new
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel csv_dialect_type]
    call new_check_class
    ERR_NULL .out
    mov rdi, rax
    lea rsi, [rbx + ARG1]
    lea rdx, [r12 - 1]
    call csv_dialect_new        ; err: its 0 is this function's own
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC csv_dialect_method_new

;; csv_char_or_none(rdi = a CsvChar) -> rax = its str, or None when unset
DEF_FUNC_LOCAL csv_char_or_none
    mov esi, [rdi + CsvChar.len]
    test esi, esi
    jz .none
    lea rdi, [rdi + CsvChar.utf8]
    call str_new
    leave
    ret
.none:
    RET_NONE
    leave
    ret
END_FUNC csv_char_or_none

;; csv_get_delimiter(rdi = a dialect) -> rax = Value
DEF_FUNC_LOCAL csv_get_delimiter
    lea rdi, [rdi + PyCsvDialect.delimiter]
    leave
    jmp csv_char_or_none
END_FUNC csv_get_delimiter

;; csv_get_quotechar(rdi = a dialect) -> rax = Value
DEF_FUNC_LOCAL csv_get_quotechar
    lea rdi, [rdi + PyCsvDialect.quotechar]
    leave
    jmp csv_char_or_none
END_FUNC csv_get_quotechar

;; csv_get_escapechar(rdi = a dialect) -> rax = Value
DEF_FUNC_LOCAL csv_get_escapechar
    lea rdi, [rdi + PyCsvDialect.escapechar]
    leave
    jmp csv_char_or_none
END_FUNC csv_get_escapechar

;; csv_get_lineterminator(rdi = a dialect) -> rax = Value
DEF_FUNC_LOCAL csv_get_lineterminator
    mov rax, [rdi + PyCsvDialect.lineterminator]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC csv_get_lineterminator

;; csv_get_quoting(rdi = a dialect) -> rax = Value
DEF_FUNC_LOCAL csv_get_quoting
    mov rdi, [rdi + PyCsvDialect.quoting]
    leave
    jmp val_from_i64
END_FUNC csv_get_quoting

;; csv_dialect_reduce(args = (self, ...), nargs) -> rax = 0, always
;; Fails: 0
DEF_FUNC_LOCAL csv_dialect_reduce
    mov rdx, [rdi]
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "cannot pickle '%T' instances"
    ; The name without its module, which a static type's tp_name carries.
    mov rax, [rdx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jnz .raise
    CSTRING rsi, "cannot pickle 'Dialect' instances"
.raise:
    call exc_format
    RET_NULL
    leave
    ret
END_FUNC csv_dialect_reduce

;; csv_dialect_traverse(rdi = a dialect, r14 = visit callback) -> nothing
DEF_FUNC_LOCAL csv_dialect_traverse, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyCsvDialect.lineterminator]
    VISIT_V rdi, rax
    mov rdi, rbx
    mov esi, PyCsvDialect_size
    call gc_visit_subclass
    pop rbx
    leave
    ret
END_FUNC csv_dialect_traverse

;; csv_dialect_clear(rdi = a dialect) -> nothing
DEF_FUNC_LOCAL csv_dialect_clear
    xor eax, eax
    xchg rax, [rdi + PyCsvDialect.lineterminator]
    XDECREF_V rax, rcx
    leave
    ret
END_FUNC csv_dialect_clear

;; csv_dealloc(rdi = a dialect, a reader or a writer) -> nothing
DEF_FUNC_LOCAL csv_dealloc, 8           ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    mov rax, [rbx + PyObject.ob_type]
    call [rax + PyTypeObject.tp_clear]
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC csv_dealloc

;; ############################################################################
;;                       ARGUMENTS
;; ############################################################################

;; ============================================================================
;; csv_take_args(rdi = nargs, keyword values included) -> rax = the keyword
;;   names, or 0; rdx = 0
;; Fails: rdx = -1
;;
;; The names are taken out of the thread state, because the first argument is
;; looked at before the dialect is made and may run Python.
;; ============================================================================
DEF_FUNC_LOCAL csv_take_args
    xor eax, eax
    xchg rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .counted
    sub rdi, [rax + PyTupleObject.ob_size]
.counted:
    xor edx, edx
    cmp rdi, 1
    jl .too_few
    cmp rdi, 2
    jg .too_many
    leave
    ret
.too_few:
    CSTRING rsi, " expected at least 1 argument, got %d"
    jmp .raise
.too_many:
    CSTRING rsi, " expected at most 2 arguments, got %d"
.raise:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    call exc_format
    mov rdx, -1
    leave
    ret
END_FUNC csv_take_args

;; csv_args_dialect(rdi = args, rsi = nargs, rdx = the keyword names)
;;   -> rax = the dialect the arguments after the first describe, owned
;; Fails: 0
DEF_FUNC_LOCAL csv_args_dialect
    mov [gs:ThreadState.kw_names_pending], rdx
    lea rdx, [rsi - 1]
    lea rsi, [rdi + ARG1]
    lea rdi, [rel csv_dialect_type]
    leave
    jmp csv_dialect_new
END_FUNC csv_args_dialect

;; ############################################################################
;;                       READER
;; ############################################################################

;; ============================================================================
;; csv_reader_fn(args = (iterable[, dialect], ...), nargs) -> rax = a reader
;; Fails: 0
;; ============================================================================
CRF_ARGS  equ 8
CRF_NARGS equ 16
CRF_KW    equ 24
CRF_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL csv_reader_fn, CRF_FRAME
    push rbx
    mov [rbp - CRF_ARGS], rdi
    mov [rbp - CRF_NARGS], rsi
    mov rdi, rsi
    call csv_take_args          ; err: rdx says
    test rdx, rdx
    jnz .refused
    mov [rbp - CRF_KW], rax
    lea rdi, [rel csv_reader_type]
    call builtin_sub_alloc
    mov rbx, rax
    mov rdi, [rbp - CRF_ARGS]
    mov rdi, [rdi]
    call get_iterator
    ERR_NULL .fail
    mov [rbx + PyCsvReader.input_iter], rax
    mov rdi, [rbp - CRF_ARGS]
    mov rsi, [rbp - CRF_NARGS]
    mov rdx, [rbp - CRF_KW]
    call csv_args_dialect
    ERR_NULL .fail
    mov [rbx + PyCsvReader.dialect], rax
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    mov rdi, rbx
    call obj_decref
.refused:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC csv_reader_fn

;; csv_save_field(rdi = the fields, a list, rsi = bytes, rdx = how many,
;;                ecx = whether to make a float of it) -> rax = 0
;; Fails: -1
CSF_FIELD equ 8
CSF_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL csv_save_field, CSF_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    test ecx, ecx
    jnz .number
    call str_new
.append:
    mov rdi, rbx
    mov rsi, rax
    call list_append_steal      ; err: the list is the reader's own
    xor eax, eax
    pop rbx
    leave
    ret
.number:
    call str_new
    mov [rbp - CSF_FIELD], rax
    extern float_type
    lea rdi, [rel float_type]
    lea rsi, [rbp - CSF_FIELD]
    mov edx, 1
    call float_type_call        ; err: checked once the text is dropped
    mov rdi, [rbp - CSF_FIELD]
    mov [rbp - CSF_FIELD], rax
    call obj_decref
    mov rax, [rbp - CSF_FIELD]
    test rax, rax
    jnz .append
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC csv_save_field

ST_START_RECORD  equ 0
ST_START_FIELD   equ 1
ST_ESCAPED       equ 2
ST_IN_FIELD      equ 3
ST_IN_QUOTED     equ 4
ST_ESC_IN_QUOTED equ 5
ST_QUOTE_QUOTED  equ 6
ST_EAT_CRNL      equ 7
ST_AFTER_ESC     equ 8          ; after an escaped line break

;; rax more characters must fit in the field; CRN_CHARS is brought up to date
%macro CRN_GROW 0
    add rax, [rbp - CRN_CHARS]
    cmp rax, [rel csv_field_limit]
    jg .too_long
    mov [rbp - CRN_CHARS], rax
%endmacro

;; the state of the parse changes to %1 and the next character is looked at
%macro CRN_GO 1
    mov r15d, %1
    jmp .next_char
%endmacro

;; ============================================================================
;; csv_reader_next(rdi = a reader) -> rax = the next record, a list, owned
;; Fails: 0?
;;
;; The states and what each does with a character are parse_process_char's in
;; CPython's _csv.c.  They are kept in this frame: a record is always begun
;; afresh, so nothing has to outlive the call.
;; ============================================================================
CRN_LINE  equ 8             ; the line being parsed, owned, or 0
CRN_LIST  equ 16            ; the fields so far, owned
CRN_BLOCK equ 24            ; a CsvBuf: the field so far
CRN_BUF   equ 32
CRN_CHARS equ 40            ; characters in it
CRN_NUM   equ 48            ; whether the field is to be a float
CRN_ASCII equ 56            ; whether the line is all ASCII
CRN_STOP  equ 64            ; where the run being added ends
CRN_NEXT  equ 72
CRN_FRAME equ 72            ; + 5 pushes = 112, 16-aligned

DEF_FUNC_LOCAL csv_reader_next, CRN_FRAME
    push rbx
    push r12                    ; the next character
    push r13                    ; the end of the line
    push r14                    ; the dialect
    push r15                    ; the state
    mov rbx, rdi
    mov r14, [rbx + PyCsvReader.dialect]
    test r14, r14
    jz .cleared
    mov qword [rbp - CRN_LINE], 0
    mov qword [rbp - CRN_BUF + CsvBuf.len], 0
    mov qword [rbp - CRN_CHARS], 0
    mov qword [rbp - CRN_NUM], 0
    xor eax, eax
    xchg rax, [rbx + PyCsvReader.block]
    mov [rbp - CRN_BLOCK], rax
    xor edi, edi
    call list_new
    mov [rbp - CRN_LIST], rax
    xor r15d, r15d

.next_line:
    mov rdi, [rbx + PyCsvReader.input_iter]
    call call_iternext          ; err: told from the end at .no_line
    test rax, rax
    jz .no_line
    mov [rbp - CRN_LINE], rax
    mov rdi, rax
    call csv_is_str
    test eax, eax
    jz .not_text
    inc qword [rbx + PyCsvReader.line_num]
    mov rdi, [rbp - CRN_LINE]
    lea r12, [rdi + PyStrObject.data]
    mov rcx, [rdi + PyStrObject.ob_size]
    lea r13, [r12 + rcx]
    xor eax, eax
    cmp rcx, [rdi + PyStrObject.ob_length]
    sete al
    mov [rbp - CRN_ASCII], rax

.next_char:
    cmp r12, r13
    jae .end_of_line
    lea rax, [rel csv_states]
    jmp [rax + r15*8]

.start_record:
    movzx eax, byte [r12]
    cmp al, 10
    je .blank
    cmp al, 13
    je .blank
    mov r15d, ST_START_FIELD
.start_field:
    movzx eax, byte [r12]
    lea r9, [r14 + PyCsvDialect.special]
    test byte [r9 + rax], CSV_READ
    jnz .start_special
    cmp al, ' '
    jne .start_plain
    cmp byte [r14 + PyCsvDialect.skipinitialspace], 0
    je .start_plain
    inc r12
    jmp .next_char
.start_plain:
    cmp qword [r14 + PyCsvDialect.quoting], QUOTE_NONNUMERIC
    jne .start_run
    mov qword [rbp - CRN_NUM], 1
.start_run:
    ; A field that is one run and then ends is made straight from the line.
    mov r15d, ST_IN_FIELD
    mov r8, r12
.start_scan:
    inc r8
    cmp r8, r13
    jae .in_field
    movzx eax, byte [r8]
    test byte [r9 + rax], CSV_READ
    jz .start_scan
    mov ecx, ST_EAT_CRNL
    cmp al, 10
    je .whole_field
    cmp al, 13
    je .whole_field
    test al, al
    js .in_field
    cmp eax, [r14 + PyCsvDialect.escapechar + CsvChar.cp]
    je .in_field
    mov ecx, ST_START_FIELD
    cmp eax, [r14 + PyCsvDialect.delimiter + CsvChar.cp]
    jne .in_field
.whole_field:
    mov [rbp - CRN_NEXT], rcx
    mov [rbp - CRN_STOP], r8
    mov rax, r8
    sub rax, r12
    cmp qword [rbp - CRN_ASCII], 0
    jne .whole_counted
    mov rdi, r12
    mov rsi, rax
    call csv_count
.whole_counted:
    cmp rax, [rel csv_field_limit]
    jg .too_long
    mov rdi, [rbp - CRN_LIST]
    mov rsi, r12
    mov rdx, [rbp - CRN_STOP]
    sub rdx, r12
    mov ecx, [rbp - CRN_NUM]
    mov qword [rbp - CRN_NUM], 0
    call csv_save_field
    ERR_M1 .fail
    mov r12, [rbp - CRN_STOP]
    inc r12
    mov r15d, [rbp - CRN_NEXT]
    jmp .next_char

.start_special:
    mov rsi, r12
    call csv_char
    cmp ecx, 10
    je .blank_field
    cmp ecx, 13
    je .blank_field
    cmp ecx, [r14 + PyCsvDialect.quotechar + CsvChar.cp]
    jne .start_not_quote
    cmp qword [r14 + PyCsvDialect.quoting], QUOTE_NONE
    je .start_not_quote
    add r12, rdx
    CRN_GO ST_IN_QUOTED
.start_not_quote:
    cmp ecx, [r14 + PyCsvDialect.escapechar + CsvChar.cp]
    jne .start_not_escape
    call .maybe_number
    add r12, rdx
    CRN_GO ST_ESCAPED
.start_not_escape:
    cmp ecx, ' '
    jne .start_not_space
    cmp byte [r14 + PyCsvDialect.skipinitialspace], 0
    je .start_not_space
    inc r12
    jmp .next_char
.start_not_space:
    cmp ecx, [r14 + PyCsvDialect.delimiter + CsvChar.cp]
    je .delimiter
    call .maybe_number
    mov r15d, ST_IN_FIELD
    jmp .add_one

.maybe_number:
    cmp qword [r14 + PyCsvDialect.quoting], QUOTE_NONNUMERIC
    jne .not_number
    mov qword [rbp - CRN_NUM], 1
.not_number:
    ret

.in_field:
    call .scan
    jc .add_run
    cmp ecx, 10
    je .line_break
    cmp ecx, 13
    je .line_break
    cmp ecx, [r14 + PyCsvDialect.escapechar + CsvChar.cp]
    jne .in_not_escape
    add r12, rdx
    CRN_GO ST_ESCAPED
.in_not_escape:
    cmp ecx, [r14 + PyCsvDialect.delimiter + CsvChar.cp]
    je .delimiter
    jmp .add_one

.in_quoted:
    call .scan
    jc .add_run
    cmp ecx, [r14 + PyCsvDialect.escapechar + CsvChar.cp]
    jne .quoted_not_escape
    add r12, rdx
    CRN_GO ST_ESC_IN_QUOTED
.quoted_not_escape:
    cmp ecx, [r14 + PyCsvDialect.quotechar + CsvChar.cp]
    jne .add_one
    cmp qword [r14 + PyCsvDialect.quoting], QUOTE_NONE
    je .add_one
    add r12, rdx
    mov r15d, ST_IN_FIELD
    cmp byte [r14 + PyCsvDialect.doublequote], 0
    je .next_char
    CRN_GO ST_QUOTE_QUOTED

.escaped:
    mov rsi, r12
    call csv_char
    mov r15d, ST_AFTER_ESC
    cmp ecx, 10
    je .add_one
    cmp ecx, 13
    je .add_one
    mov r15d, ST_IN_FIELD
    jmp .add_one

.escaped_in_quoted:
    mov rsi, r12
    call csv_char
    mov r15d, ST_IN_QUOTED
    jmp .add_one

.quote_in_quoted:
    mov rsi, r12
    call csv_char
    cmp ecx, [r14 + PyCsvDialect.quotechar + CsvChar.cp]
    jne .quote_ends
    mov r15d, ST_IN_QUOTED
    jmp .add_one
.quote_ends:
    cmp ecx, [r14 + PyCsvDialect.delimiter + CsvChar.cp]
    je .delimiter
    cmp ecx, 10
    je .line_break
    cmp ecx, 13
    je .line_break
    mov r15d, ST_IN_FIELD
    cmp byte [r14 + PyCsvDialect.strict], 0
    je .add_one
    lea rdx, [r14 + PyCsvDialect.delimiter + CsvChar.utf8]
    lea rcx, [r14 + PyCsvDialect.quotechar + CsvChar.utf8]
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "'%s' expected after '%s'"
    call exc_format
    jmp .fail

.eat_crnl:
    movzx eax, byte [r12]
    inc r12
    cmp al, 10
    je .next_char
    cmp al, 13
    je .next_char
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "new-line character seen in unquoted field - do you need to open the file with newline=''?"
    call set_exception
    jmp .fail

.blank:
    inc r12
    CRN_GO ST_EAT_CRNL
.blank_field:
.line_break:
    mov edx, 1
    mov r15d, ST_EAT_CRNL
    jmp .save
.delimiter:
    mov r15d, ST_START_FIELD
.save:
    add r12, rdx
    call .save_field
    jmp .next_char

    ; The character at r12, edx bytes long, goes into the field.
.add_one:
    mov [rbp - CRN_STOP], rdx
    mov eax, 1
    CRN_GROW
    lea rdi, [rbp - CRN_BUF]
    mov rsi, r12
    mov rdx, [rbp - CRN_STOP]
    add r12, rdx
    call csv_buf_add
    jmp .next_char

    ; So does everything from r12 to r8.
.add_run:
    mov [rbp - CRN_STOP], r8
    mov rax, r8
    sub rax, r12
    cmp qword [rbp - CRN_ASCII], 0
    jne .run_counted
    mov rdi, r12
    mov rsi, rax
    call csv_count
.run_counted:
    CRN_GROW
    lea rdi, [rbp - CRN_BUF]
    mov rsi, r12
    mov rdx, [rbp - CRN_STOP]
    sub rdx, r12
    mov r12, [rbp - CRN_STOP]
    call csv_buf_add
    jmp .next_char

    ; CF = 1 with r8 = where a run of unmarked bytes at r12 ends, or CF = 0
    ; with the marked character at r12 decoded into ecx and edx.
.scan:
    lea r9, [r14 + PyCsvDialect.special]
    mov r8, r12
.scan_loop:
    movzx eax, byte [r8]
    test byte [r9 + rax], CSV_READ
    jnz .scan_stop
    inc r8
    cmp r8, r13
    jb .scan_loop
.scan_run:
    stc
    ret
.scan_stop:
    cmp r8, r12
    jne .scan_run
    mov rsi, r12
    sub rsp, 8
    call csv_char
    add rsp, 8
    clc
    ret

.end_of_line:
    mov rdi, [rbp - CRN_LINE]
    mov qword [rbp - CRN_LINE], 0
    call obj_decref
    cmp r15d, ST_IN_QUOTED
    je .next_line
    cmp r15d, ST_AFTER_ESC
    je .next_line
    cmp r15d, ST_START_RECORD
    je .done
    cmp r15d, ST_EAT_CRNL
    je .done
    cmp r15d, ST_ESCAPED
    je .escaped_end
    cmp r15d, ST_ESC_IN_QUOTED
    je .escaped_quoted_end
    call .save_field
    jmp .done
.escaped_end:
    mov r15d, ST_IN_FIELD
    jmp .add_newline
.escaped_quoted_end:
    mov r15d, ST_IN_QUOTED
.add_newline:
    mov eax, 1
    CRN_GROW
    lea rdi, [rbp - CRN_BUF]
    CSTRING rsi, 10
    mov edx, 1
    call csv_buf_add
    jmp .next_line

.no_line:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    cmp qword [rbp - CRN_CHARS], 0
    jne .unfinished
    cmp r15d, ST_IN_QUOTED
    jne .fail                   ; the end: 0 with nothing pending
.unfinished:
    cmp byte [r14 + PyCsvDialect.strict], 0
    jne .unexpected_end
    call .save_field

.done:
    lea rdi, [rbx + PyCsvReader.block]
    mov rsi, [rbp - CRN_BLOCK]
    call csv_buf_give
    mov rax, [rbp - CRN_LIST]
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.cleared:
    RET_NULL
    jmp .out

    ; The field in the buffer joins the record.  A failure does not return.
.save_field:
    mov rdi, [rbp - CRN_LIST]
    xor esi, esi
    xor edx, edx
    xchg rdx, [rbp - CRN_BUF + CsvBuf.len]
    mov rax, [rbp - CRN_BLOCK]
    lea rsi, [rax + 8]
    mov ecx, [rbp - CRN_NUM]
    mov qword [rbp - CRN_NUM], 0
    mov qword [rbp - CRN_CHARS], 0
    sub rsp, 8
    call csv_save_field
    add rsp, 8
    ERR_M1 .save_failed
    ret
.save_failed:
    add rsp, 8                  ; its return address
    jmp .fail

.not_text:
    mov rdx, [rbp - CRN_LINE]
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "iterator should return strings, not %T (the file should be opened in text mode)"
    call exc_format
    jmp .fail
.unexpected_end:
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "unexpected end of data"
    call set_exception
    jmp .fail
.too_long:
    mov rdx, [rel csv_field_limit]
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "field larger than field limit (%d)"
    call exc_format
.fail:
    mov rdi, [rbp - CRN_LINE]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - CRN_LIST]
    call obj_decref
    lea rdi, [rbx + PyCsvReader.block]
    mov rsi, [rbp - CRN_BLOCK]
    call csv_buf_give
    RET_NULL
    jmp .out
END_FUNC csv_reader_next

;; csv_io_traverse(rdi = a reader or a writer, r14 = visit callback) -> nothing
;; The two owned fields are at the same offsets in both.
DEF_FUNC_LOCAL csv_io_traverse, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyCsvReader.input_iter]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyCsvReader.dialect]
    VISIT_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC csv_io_traverse

;; csv_io_clear(rdi = a reader or a writer) -> nothing
DEF_FUNC_LOCAL csv_io_clear, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    xor eax, eax
    xchg rax, [rbx + PyCsvReader.input_iter]
    XDECREF_V rax, rcx
    xor eax, eax
    xchg rax, [rbx + PyCsvReader.dialect]
    XDECREF_V rax, rcx
    lea rdi, [rbx + PyCsvReader.block]
    xor esi, esi
    call csv_buf_give
    pop rbx
    leave
    ret
END_FUNC csv_io_clear

;; ############################################################################
;;                       WRITER
;; ############################################################################

;; ============================================================================
;; csv_writer_fn(args = (file[, dialect], ...), nargs) -> rax = a writer
;; Fails: 0
;; ============================================================================
CWF_ARGS  equ 8
CWF_NARGS equ 16
CWF_KW    equ 24
CWF_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL csv_writer_fn, CWF_FRAME
    push rbx
    mov [rbp - CWF_ARGS], rdi
    mov [rbp - CWF_NARGS], rsi
    mov rdi, rsi
    call csv_take_args          ; err: rdx says
    test rdx, rdx
    jnz .refused
    mov [rbp - CWF_KW], rax
    lea rdi, [rel csv_writer_type]
    call builtin_sub_alloc
    mov rbx, rax
    mov rdi, [rbp - CWF_ARGS]
    mov rdi, [rdi]
    mov rsi, [rel csv_str_write]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .no_write
    mov [rbx + PyCsvWriter.write], rax
    V_TEST_PTR rax, rcx
    ja .no_write
    mov rax, [rax + PyObject.ob_type]
    cmp qword [rax + PyTypeObject.tp_call], 0
    je .no_write
    mov rdi, [rbp - CWF_ARGS]
    mov rsi, [rbp - CWF_NARGS]
    mov rdx, [rbp - CWF_KW]
    call csv_args_dialect
    ERR_NULL .fail
    mov [rbx + PyCsvWriter.dialect], rax
    mov rax, rbx
    pop rbx
    leave
    ret
.no_write:
    SET_EXC exc_TypeError_type, `argument 1 must have a "write" method`
.fail:
    mov rdi, rbx
    call obj_decref
.refused:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC csv_writer_fn

;; csv_needs_care(ecx = a code point, rsi = its bytes, edx = how many,
;;                r12 = a dialect) -> eax = 1 if the writer may not just copy it
;; ABI: leaf
;; Keeps rsi, ecx and edx.
DEF_FUNC_BARE_LOCAL csv_needs_care
    mov eax, 1
    cmp ecx, 10
    je .out
    cmp ecx, 13
    je .out
    cmp ecx, [r12 + PyCsvDialect.delimiter + CsvChar.cp]
    je .out
    cmp ecx, [r12 + PyCsvDialect.quotechar + CsvChar.cp]
    je .out
    cmp ecx, [r12 + PyCsvDialect.escapechar + CsvChar.cp]
    je .out
    ; In the line terminator?  Equal bytes are equal characters in UTF-8.
    mov r8, [r12 + PyCsvDialect.lineterminator]
    mov r9, [r8 + PyStrObject.ob_size]
    lea r8, [r8 + PyStrObject.data]
    sub r9, rdx                 ; the last place it could start
.place:
    js .no
    xor r10d, r10d
.byte:
    lea r11, [r8 + r9]
    movzx eax, byte [r11 + r10]
    cmp al, [rsi + r10]
    jne .next
    inc r10d
    cmp r10d, edx
    jb .byte
    mov eax, 1
    ret
.next:
    dec r9
    jmp .place
.no:
    xor eax, eax
.out:
    ret
END_FUNC csv_needs_care

;; CSV_PUT reg, field -- the dialect's character goes to [reg], which moves on.
;; Writes eight bytes.
%macro CSV_PUT 2
    mov rax, [r12 + PyCsvDialect.%2 + CsvChar.utf8]
    mov [%1], rax
    mov eax, [r12 + PyCsvDialect.%2 + CsvChar.len]
    add %1, rax
%endmacro

;; ============================================================================
;; csv_join(rdi = a CsvBuf, rsi = a dialect, rdx = the field's text, a str, or
;;          0 for None, ecx = whether to quote it, r8 = the fields before it)
;;   -> rax = 0
;; Fails: -1
;; ============================================================================
CJ_BUF   equ 8
CJ_NTH   equ 16
CJ_LEN   equ 24
CJ_FRAME equ 24             ; + 5 pushes = 64, 16-aligned
DEF_FUNC_LOCAL csv_join, CJ_FRAME
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov [rbp - CJ_BUF], rdi
    mov [rbp - CJ_NTH], r8
    mov r12, rsi                ; the dialect
    mov r15d, ecx               ; quoted
    xor r13d, r13d              ; the text
    xor r14d, r14d              ; its end
    mov rax, rdx
    test rdx, rdx
    jz .have_text
    lea r13, [rdx + PyStrObject.data]
    mov r14, [rdx + PyStrObject.ob_size]
.have_text:
    mov [rbp - CJ_LEN], r14
    add r14, r13
    cmp r13, r14
    jne .not_empty
    cmp dword [r12 + PyCsvDialect.delimiter + CsvChar.cp], ' '
    jne .not_empty
    cmp byte [r12 + PyCsvDialect.skipinitialspace], 0
    je .not_empty
    mov rcx, [r12 + PyCsvDialect.quoting]
    cmp rcx, QUOTE_NONE
    je .empty_unquoted
    test rax, rax
    jnz .quote_empty
    cmp rcx, QUOTE_STRINGS
    jae .empty_unquoted         ; or QUOTE_NOTNULL
.quote_empty:
    mov r15d, 1
.not_empty:

    ; First whether the field needs quotes, which go before it.
    xor ebx, ebx                ; whether any character needs care
    lea rdi, [r12 + PyCsvDialect.special]
    mov rsi, r13
.look:
    cmp rsi, r14
    jae .looked
    movzx eax, byte [rsi]
    test byte [rdi + rax], CSV_WRITE
    jnz .look_closer
    inc rsi
    jmp .look
.look_closer:
    call csv_char
    call csv_needs_care
    add rsi, rdx
    test eax, eax
    jz .look
    mov ebx, 1
    cmp qword [r12 + PyCsvDialect.quoting], QUOTE_NONE
    je .must_escape
    cmp ecx, [r12 + PyCsvDialect.quotechar + CsvChar.cp]
    jne .look_not_quote
    cmp byte [r12 + PyCsvDialect.doublequote], 0
    je .must_escape
    mov r15d, 1
    jmp .look
.look_not_quote:
    cmp ecx, [r12 + PyCsvDialect.escapechar + CsvChar.cp]
    je .must_escape
    mov r15d, 1
    jmp .look
.must_escape:
    cmp dword [r12 + PyCsvDialect.escapechar + CsvChar.len], 0
    jne .look
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "need to escape, but no escapechar set"
    jmp .raise

.looked:
    ; A separator, two quotes, and the eight bytes CSV_PUT writes; and at most
    ; four bytes more for each character that is doubled or escaped.
    mov rsi, [rbp - CJ_LEN]
    lea rcx, [rsi + rsi*4]
    test ebx, ebx
    cmovnz rsi, rcx
    add rsi, 24
    mov rdi, [rbp - CJ_BUF]
    call csv_buf_room
    mov rdi, rax
    push rax
    push rax                    ; where it starts
    cmp qword [rbp - CJ_NTH], 0
    je .no_separator
    CSV_PUT rdi, delimiter
.no_separator:
    test r15d, r15d
    jz .opened
    CSV_PUT rdi, quotechar
.opened:
    test ebx, ebx
    jnz .careful
    mov rbx, rdi
    mov rsi, r13
    mov rdx, [rbp - CJ_LEN]
    call ap_memcpy
    mov rdi, rbx
    add rdi, [rbp - CJ_LEN]
    jmp .copied

.careful:
    mov rsi, r13
.copy:
    cmp rsi, r14
    jae .copied
    movzx eax, byte [rsi]
    test byte [r12 + PyCsvDialect.special + rax], CSV_WRITE
    jnz .copy_special
.copy_byte:
    movzx eax, byte [rsi]
    mov [rdi], al
    inc rsi
    inc rdi
    jmp .copy
.copy_special:
    call csv_char
    call csv_needs_care
    test eax, eax
    jz .copy_byte
    cmp qword [r12 + PyCsvDialect.quoting], QUOTE_NONE
    je .put_escape
    cmp ecx, [r12 + PyCsvDialect.quotechar + CsvChar.cp]
    jne .copy_not_quote
    cmp byte [r12 + PyCsvDialect.doublequote], 0
    je .put_escape
    CSV_PUT rdi, quotechar
    jmp .copy_byte
.copy_not_quote:
    cmp ecx, [r12 + PyCsvDialect.escapechar + CsvChar.cp]
    jne .copy_byte
.put_escape:
    CSV_PUT rdi, escapechar
    jmp .copy_byte

.copied:
    test r15d, r15d
    jz .closed
    CSV_PUT rdi, quotechar
.closed:
    pop rax
    pop rax
    sub rdi, rax
    mov rcx, [rbp - CJ_BUF]
    add [rcx + CsvBuf.len], rdi
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.empty_unquoted:
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "empty field must be quoted if delimiter is a space and skipinitialspace is true"
.raise:
    call set_exception
    mov rax, -1
    jmp .out
END_FUNC csv_join

;; ============================================================================
;; csv_write_row(rdi = a writer, rsi = the row, a Value) -> rax = what write()
;;   returned, owned
;; Fails: 0
;; ============================================================================
CWR_ITER  equ 8             ; owned
CWR_LINE  equ 16
CWR_BLOCK equ 24            ; a CsvBuf: the record so far
CWR_BUF   equ 32
CWR_NULL  equ 40            ; whether the last field was None
CWR_ROW   equ 48
CWR_FRAME equ 48            ; + 4 pushes = 80, 16-aligned
DEF_FUNC_LOCAL csv_write_row, CWR_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov [rbp - CWR_ROW], rsi
    mov r12, [rbx + PyCsvWriter.dialect]
    xor r13d, r13d              ; the fields so far
    mov [rbp - CWR_NULL], r13
    mov [rbp - CWR_BUF + CsvBuf.len], r13
    mov [rbp - CWR_BLOCK], r13
    mov rdi, rsi
    call get_iterator
    ERR_NULL .not_iterable
    mov [rbp - CWR_ITER], rax
    xor eax, eax
    xchg rax, [rbx + PyCsvWriter.block]
    mov [rbp - CWR_BLOCK], rax

.field:
    mov rdi, [rbp - CWR_ITER]
    call call_iternext
    ERR_PENDING .fail
    test rax, rax
    jz .no_more
    mov r14, rax                ; the field, owned
    xor eax, eax
    IS_NONE r14
    sete al
    mov [rbp - CWR_NULL], rax
    mov rdi, r14
    call csv_is_str
    mov ecx, eax                ; QUOTE_STRINGS' own question
    mov rdx, [r12 + PyCsvDialect.quoting]
    cmp edx, QUOTE_STRINGS
    je .have_quoted
    xor ecx, ecx
    cmp edx, QUOTE_MINIMAL
    je .have_quoted
    cmp edx, QUOTE_NONE
    je .have_quoted
    mov ecx, 1
    cmp edx, QUOTE_ALL
    je .have_quoted
    cmp edx, QUOTE_NOTNULL
    je .not_null
    test eax, eax
    jnz .have_quoted            ; QUOTE_NONNUMERIC, and a str is no number
    push rax
    push rcx
    mov rdi, r14
    call oserror_is_number
    pop rcx
    mov ecx, eax
    pop rax
    xor ecx, 1
    jmp .have_quoted
.not_null:
    mov rcx, [rbp - CWR_NULL]
    xor ecx, 1
.have_quoted:
    test eax, eax
    jnz .have_text
    cmp qword [rbp - CWR_NULL], 0
    jne .null_text
    push rcx
    push rcx
    mov rdi, r14
    call obj_str                ; err: checked once the field is dropped
    mov rdi, r14
    mov r14, rax
    DECREF_V rdi, rcx
    pop rcx
    pop rcx
    test r14, r14
    jz .fail
    jmp .have_text
.null_text:
    xor r14d, r14d              ; None is immortal
.have_text:
    lea rdi, [rbp - CWR_BUF]
    mov rsi, r12
    mov rdx, r14
    mov r8, r13
    call csv_join               ; err: checked once the text is dropped
    mov [rbp - CWR_LINE], rax
    XDECREF_V r14, rcx
    cmp qword [rbp - CWR_LINE], 0
    jne .fail
    inc r13
    jmp .field

.no_more:
    test r13, r13
    jz .terminate
    cmp qword [rbp - CWR_BUF + CsvBuf.len], 0
    jne .terminate
    ; One empty field, which would read back as no fields at all.
    mov rcx, [r12 + PyCsvDialect.quoting]
    cmp rcx, QUOTE_NONE
    je .unquotable
    cmp qword [rbp - CWR_NULL], 0
    je .quote_it
    cmp rcx, QUOTE_STRINGS
    jae .unquotable             ; or QUOTE_NOTNULL
.quote_it:
    lea rdi, [rbp - CWR_BUF]
    mov rsi, r12
    xor edx, edx
    mov ecx, 1
    lea r8, [r13 - 1]
    call csv_join
    ERR_M1 .fail

.terminate:
    mov rax, [r12 + PyCsvDialect.lineterminator]
    lea rdi, [rbp - CWR_BUF]
    lea rsi, [rax + PyStrObject.data]
    mov rdx, [rax + PyStrObject.ob_size]
    call csv_buf_add
    mov rdi, [rbp - CWR_BLOCK]
    add rdi, 8
    mov rsi, [rbp - CWR_BUF + CsvBuf.len]
    call str_new
    mov [rbp - CWR_LINE], rax
    call .let_go
    mov rdi, [rbx + PyCsvWriter.write]
    lea rsi, [rbp - CWR_LINE]
    mov edx, 1
    call obj_call_n             ; err: its 0 is this function's own
    mov rdi, [rbp - CWR_LINE]
    mov [rbp - CWR_LINE], rax
    call obj_decref
    mov rax, [rbp - CWR_LINE]
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

    ; The iterator is dropped and the buffer goes back.
.let_go:
    sub rsp, 8
    mov rdi, [rbp - CWR_ITER]
    call obj_decref
    lea rdi, [rbx + PyCsvWriter.block]
    mov rsi, [rbp - CWR_BLOCK]
    call csv_buf_give
    add rsp, 8
    ret

.unquotable:
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "single empty field record must be quoted"
    call set_exception
.fail:
    call .let_go
    RET_NULL
    jmp .out

.not_iterable:
    mov rax, [gs:ThreadState.current_exception]
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel exc_TypeError_type]
    call type_is_subtype
    test eax, eax
    jz .other_error
    call csv_drop_exc
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "iterable expected, not %T"
    mov rdx, [rbp - CWR_ROW]
    call exc_format
.other_error:
    RET_NULL
    jmp .out
END_FUNC csv_write_row

;; csv_writer_writerow(args = (self, row), nargs) -> what write() returned
;; Fails: 0
DEF_FUNC_LOCAL csv_writer_writerow
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    leave
    jmp csv_write_row
END_FUNC csv_writer_writerow

;; csv_writer_writerows(args = (self, rows), nargs) -> None
;; Fails: 0
CWS_ROW   equ 8
CWS_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL csv_writer_writerows, CWS_FRAME
    push rbx
    push r12
    mov rbx, [rdi]
    mov rdi, [rdi + ARG1]
    call get_iterator
    ERR_NULL .out
    mov r12, rax
.row:
    mov rdi, r12
    call call_iternext
    ERR_PENDING .fail
    test rax, rax
    jz .done
    mov [rbp - CWS_ROW], rax
    mov rdi, rbx
    mov rsi, rax
    call csv_write_row          ; err: checked once the row is dropped
    mov rdi, [rbp - CWS_ROW]
    mov [rbp - CWS_ROW], rax
    DECREF_V rdi, rcx
    mov rax, [rbp - CWS_ROW]
    ERR_NULL .fail
    DECREF_V rax, rcx
    jmp .row
.done:
    mov rdi, r12
    call obj_decref
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rdi, r12
    call obj_decref
    RET_NULL
    jmp .out
END_FUNC csv_writer_writerows

;; ############################################################################
;;                       THE MODULE'S FUNCTIONS
;; ############################################################################

;; csv_register_dialect(args = (name[, dialect], ...), nargs) -> None
;; Fails: 0
CRD_KW    equ 8
CRD_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL csv_register_dialect, CRD_FRAME
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call csv_take_args          ; err: rdx says
    test rdx, rdx
    jnz .fail
    mov [rbp - CRD_KW], rax
    mov rdi, [rbx]
    call csv_is_str
    test eax, eax
    jz .not_str
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - CRD_KW]
    call csv_args_dialect
    ERR_NULL .fail
    mov r12, rax
    mov rdi, [rel csv_dialects]
    mov rsi, [rbx]
    mov rdx, rax
    call dict_set               ; err: checked once the dialect is dropped
    mov rbx, rax
    mov rdi, r12
    call obj_decref
    test rbx, rbx
    js .fail
    RET_NONE
.out:
    pop r12
    pop rbx
    leave
    ret
.not_str:
    SET_EXC exc_TypeError_type, "dialect name must be a string"
.fail:
    RET_NULL
    jmp .out
END_FUNC csv_register_dialect

;; csv_unregister_dialect(args = (name,), nargs) -> None
;; Fails: 0
CUD_NAME  equ 8
CUD_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL csv_unregister_dialect, CUD_FRAME
    lea rdx, [rel csv_spec_unregister]
    lea rcx, [rbp - CUD_NAME]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rel csv_dialects]
    mov rsi, [rbp - CUD_NAME]
    call dict_pop_key           ; err: rdx tells the two failures apart
    test rax, rax
    jz .absent
    DECREF_V rax, rcx
    RET_NONE
    leave
    ret
.absent:
    cmp rdx, -2
    je .fail
    mov rdi, [rel csv_error_type]
    CSTRING rsi, "unknown dialect"
    call set_exception
.fail:
    RET_NULL
    leave
    ret
END_FUNC csv_unregister_dialect

;; csv_get_dialect(args = (name,), nargs) -> the dialect
;; Fails: 0
CGD_NAME  equ 8
CGD_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL csv_get_dialect, CGD_FRAME
    lea rdx, [rel csv_spec_get]
    lea rcx, [rbp - CGD_NAME]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - CGD_NAME]
    call csv_lookup             ; err: its 0 is this function's own
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC csv_get_dialect

;; csv_list_dialects(args = (), nargs) -> the names, a list
;; Fails: 0
DEF_FUNC_LOCAL csv_list_dialects
    mov rdi, [rel csv_dialects]
    call list_from_iterable     ; err: its 0 is this function's own
    leave
    ret
END_FUNC csv_list_dialects

;; csv_field_size_limit(args = ([new_limit],), nargs) -> the limit before
;; Fails: 0
CFL_NEW   equ 8
CFL_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL csv_field_size_limit, CFL_FRAME
    lea rdx, [rel csv_spec_limit]
    lea rcx, [rbp - CFL_NEW]
    call clinic_bind
    ERR_M1 .fail
    mov rax, [rel csv_field_limit]
    mov rdi, [rbp - CFL_NEW]
    test rdi, rdi
    jz .answer
    V_EXACT_INT_OR rdi, rax, .not_int
    call int_fits_i64
    test eax, eax
    jz .too_large
    mov rdi, [rbp - CFL_NEW]
    call int_to_i64
    xchg rax, [rel csv_field_limit]
.answer:
    mov rdi, rax
    leave
    jmp val_from_i64
.not_int:
    FAIL exc_TypeError_type, "limit must be an integer", .fail
.too_large:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C long"
.fail:
    RET_NULL
    leave
    ret
END_FUNC csv_field_size_limit

;; ############################################################################
;;                       THE MODULE
;; ############################################################################

;; csv_add_member(rdi = name, rsi = offset, rdx = an MD_* kind, rcx = the type,
;;                rbx = its dict) -> nothing
CAM_KIND  equ 8
CAM_NAME  equ 16
CAM_DESCR equ 24
CAM_OFF   equ 32
CAM_TYPE  equ 40
CAM_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL csv_add_member, CAM_FRAME
    mov [rbp - CAM_OFF], rsi
    mov [rbp - CAM_KIND], rdx
    mov [rbp - CAM_TYPE], rcx
    call str_intern_cstr
    mov [rbp - CAM_NAME], rax
    mov rdi, [rbp - CAM_OFF]
    mov rsi, rax
    mov rdx, [rbp - CAM_TYPE]
    call member_descr_new       ; which takes the name
    mov [rbp - CAM_DESCR], rax
    mov rcx, [rbp - CAM_KIND]
    mov [rax + PyMemberDescrObject.md_nullable], rcx
    mov rdi, rbx
    mov rsi, [rbp - CAM_NAME]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - CAM_DESCR]
    call obj_decref
    leave
    ret
END_FUNC csv_add_member

%macro CSV_MEMBER 4             ; %1 = name, %2 = field, %3 = kind, %4 = type
    lea rdi, [rel %1]
    mov esi, %2
    mov edx, %3
    lea rcx, [rel %4]
    call csv_add_member
%endmacro

%macro CSV_GETSET 2             ; %1 = name, %2 = getter
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    xor ecx, ecx
    call dict_add_getset
%endmacro

;; CSV_TYPE type, name, doc -- the type gets the dict in rbx and the module,
;; whose dict is in r12, gets the type
%macro CSV_TYPE 3
    lea rdi, [rel csv_n_dunder_module]
    lea rsi, [rel csv_n_module]
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel csv_n_doc]
    lea rsi, [rel %3]
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel %1]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    lea rdi, [rel %2]
    lea rsi, [rel %1]
    mov rdx, r12
    call core_publish
%endmacro

%macro CSV_FN 4                 ; %1 = name, %2 = function, %3 = least, %4 = most
    mov rdi, r12
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    mov rcx, rbx
    mov r8, %3
    mov r9, %4
    call ba_add_fn
%endmacro

;; csv_state_init() -> nothing; the exception, the registry and the names
;;
;; They last as long as the process: a module object dropped and imported
;; again finds the same ones.
CSI_BASES equ 8
CSI_NAME  equ 16
CSI_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL csv_state_init, CSI_FRAME
    push rbx
    push r12
    cmp qword [rel csv_error_type], 0
    jne .done
    call dict_new
    mov [rel csv_dialects], rax
    lea rdi, [rel csv_n_write]
    call str_intern_cstr
    mov [rel csv_str_write], rax
    xor ebx, ebx
.name:
    lea rax, [rel csv_attr_cstrs]
    mov rdi, [rax + rbx*8]
    call str_intern_cstr
    lea rcx, [rel csv_attr_names]
    mov [rcx + rbx*8], rax
    inc ebx
    cmp ebx, 8
    jb .name

    mov edi, 1
    call tuple_new
    mov [rbp - CSI_BASES], rax
    mov rax, [rax + PyTupleObject.ob_item]
    lea rcx, [rel exc_Exception_type]
    INCREF rcx
    mov [rax], rcx
    call dict_new
    mov r12, rax
    lea rdi, [rel csv_n_dunder_module]
    lea rsi, [rel csv_n_module]
    mov rdx, r12
    call core_publish_str
    lea rdi, [rel csv_n_Error]
    call str_from_cstr_heap
    mov [rbp - CSI_NAME], rax
    mov rdi, rax
    mov rsi, [rbp - CSI_BASES]
    mov rdx, r12                ; which the type keeps
    call type_from_parts        ; err: a plain subclass of Exception
    mov [rel csv_error_type], rax
    ; CPython makes this one from a spec, which gives it no weakref slot.
    lock or qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DECLARED_SLOTS
    mov r12, [rax + PyTypeObject.tp_dict]
    lea rdi, [rel csv_n_weakref]
    call str_intern_cstr
    mov rbx, rax
    mov rdi, r12
    mov rsi, rax
    call dict_pop_key           ; err: a str key, and it is there
    DECREF_V rax, rcx
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - CSI_NAME]
    call obj_decref
    mov rdi, [rbp - CSI_BASES]
    call obj_decref

    call dict_new
    mov rbx, rax
    ADD_FN_NK csv_n_reduce, csv_dialect_reduce, 1, -1
    ADD_FN_NK csv_n_reduce_ex, csv_dialect_reduce, 1, -1
    CSV_GETSET csv_n_delimiter, csv_get_delimiter
    CSV_GETSET csv_n_escapechar, csv_get_escapechar
    CSV_GETSET csv_n_lineterminator, csv_get_lineterminator
    CSV_GETSET csv_n_quotechar, csv_get_quotechar
    CSV_GETSET csv_n_quoting, csv_get_quoting
    CSV_MEMBER csv_n_doublequote, PyCsvDialect.doublequote, MD_BOOL_RO, csv_dialect_type
    CSV_MEMBER csv_n_skipinitialspace, PyCsvDialect.skipinitialspace, MD_BOOL_RO, csv_dialect_type
    CSV_MEMBER csv_n_strict, PyCsvDialect.strict, MD_BOOL_RO, csv_dialect_type
    mov rdi, rbx
    lea rsi, [rel csv_dialect_method_new]
    call add_new_staticmethod
    mov [rel csv_dialect_type + PyTypeObject.tp_dict], rbx

    call dict_new
    mov rbx, rax
    ADD_DUNDER csv_n_iter, csv_reader_method_iter, 1
    ADD_DUNDER csv_n_next, csv_reader_method_next, 1
    CSV_MEMBER csv_n_dialect, PyCsvReader.dialect, MD_OBJECT_RO, csv_reader_type
    CSV_MEMBER csv_n_line_num, PyCsvReader.line_num, MD_I64_RO, csv_reader_type
    mov [rel csv_reader_type + PyTypeObject.tp_dict], rbx

    call dict_new
    mov rbx, rax
    ADD_FN_N csv_n_writerow, csv_writer_writerow, 2, 2
    ADD_FN_N csv_n_writerows, csv_writer_writerows, 2, 2
    CSV_MEMBER csv_n_dialect, PyCsvWriter.dialect, MD_OBJECT_RO, csv_writer_type
    mov [rel csv_writer_type + PyTypeObject.tp_dict], rbx
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC csv_state_init

;; ============================================================================
;; csv_module_create() -> rax = the module
;; ============================================================================
CMC_I     equ 8
CMC_FRAME equ 16            ; + 2 pushes = 32, 16-aligned
DEF_FUNC csv_module_create, CMC_FRAME
    push rbx
    push r12
    call csv_state_init
    call dict_new
    mov r12, rax
    mov rbx, [rel csv_dialect_type + PyTypeObject.tp_dict]
    CSV_TYPE csv_dialect_type, csv_n_Dialect, csv_doc_dialect
    mov rbx, [rel csv_reader_type + PyTypeObject.tp_dict]
    CSV_TYPE csv_reader_type, csv_n_Reader, csv_doc_reader
    mov rbx, [rel csv_writer_type + PyTypeObject.tp_dict]
    CSV_TYPE csv_writer_type, csv_n_Writer, csv_doc_writer

    lea rdi, [rel csv_n_Error]
    mov rsi, [rel csv_error_type]
    mov rdx, r12
    call core_publish
    lea rdi, [rel csv_n_dialects]
    mov rsi, [rel csv_dialects]
    mov rdx, r12
    call core_publish
    lea rdi, [rel csv_n_version]
    CSTRING rsi, "1.0"
    mov rdx, r12
    call core_publish_str
    lea rdi, [rel csv_n_doc]
    lea rsi, [rel csv_doc_module]
    mov rdx, r12
    call core_publish_str
    xor ebx, ebx
.style:
    lea rax, [rel csv_style_names]
    mov rdi, [rax + rbx*8]
    mov rsi, V_INT(0)
    add rsi, rbx
    mov rdx, r12
    call core_publish
    inc ebx
    cmp ebx, QUOTE_NOTNULL
    jbe .style

    lea rdi, [rel csv_n_module]
    call str_from_cstr_heap
    mov rbx, rax
    CSV_FN csv_n_reader, csv_reader_fn, -1, -1
    CSV_FN csv_n_writer, csv_writer_fn, -1, -1
    CSV_FN csv_n_register_dialect, csv_register_dialect, -1, -1
    CSV_FN csv_n_unregister_dialect, csv_unregister_dialect, -1, -1
    CSV_FN csv_n_get_dialect, csv_get_dialect, -1, -1
    CSV_FN csv_n_field_size_limit, csv_field_size_limit, -1, -1
    CSV_FN csv_n_list_dialects, csv_list_dialects, 0, 0
    mov rdi, rbx
    mov rsi, r12
    call module_new
    mov [rbp - CMC_I], rax
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - CMC_I]
    pop r12
    pop rbx
    leave
    ret
END_FUNC csv_module_create

section .data
align 8
csv_field_limit:      dq 128 * 1024
csv_error_type:       dq 0
csv_dialects:         dq 0
csv_str_write:        dq 0
csv_attr_names:       times 8 dq 0      ; the options in csv_attr_cstrs, interned

csv_states:
    dq csv_reader_next.start_record
    dq csv_reader_next.start_field
    dq csv_reader_next.escaped
    dq csv_reader_next.in_field
    dq csv_reader_next.in_quoted
    dq csv_reader_next.escaped_in_quoted
    dq csv_reader_next.quote_in_quoted
    dq csv_reader_next.eat_crnl
    dq csv_reader_next.in_field         ; ST_AFTER_ESC

align 8
global csv_dialect_type
csv_dialect_type:
    dq 0x00000000FFFFFFFF                  ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                   ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                           ; ob_type
    dq csv_tp_dialect                      ; tp_name
    dq PyCsvDialect_size                   ; tp_basicsize
    dq csv_dealloc                         ; tp_dealloc
    dq 0                                   ; tp_repr
    dq 0                                   ; tp_str
    dq 0                                   ; tp_hash
    dq 0                                   ; tp_call
    dq 0                                   ; tp_getattr
    dq instance_setattr                    ; tp_setattr
    dq 0                                   ; tp_richcompare
    dq 0                                   ; tp_iter
    dq 0                                   ; tp_iternext
    dq 0                                   ; tp_init
    dq csv_dialect_new                     ; tp_new
    dq 0                                   ; tp_as_number
    dq 0                                   ; tp_as_sequence
    dq 0                                   ; tp_as_mapping
    dq 0                                   ; tp_base
    dq 0                                   ; tp_dict
    dq 0                                   ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                                   ; tp_bases
    dq csv_dialect_traverse                ; tp_traverse
    dq csv_dialect_clear                   ; tp_clear
    dq 0                                   ; tp_dictoffset
    dq 0                                   ; tp_tailslots
    dq 0                                   ; tp_as_buffer
    dq 0                                   ; tp_version
    dq 0                                   ; tp_descr_get
    dq 0                                   ; tp_descr_set

align 8
global csv_reader_type
csv_reader_type:
    dq 0x00000000FFFFFFFF                  ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                   ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                           ; ob_type
    dq csv_tp_reader                       ; tp_name
    dq PyCsvReader_size                    ; tp_basicsize
    dq csv_dealloc                         ; tp_dealloc
    dq 0                                   ; tp_repr
    dq 0                                   ; tp_str
    dq 0                                   ; tp_hash
    dq 0                                   ; tp_call
    dq 0                                   ; tp_getattr
    dq instance_setattr                    ; tp_setattr
    dq 0                                   ; tp_richcompare
    dq iter_self                           ; tp_iter
    dq csv_reader_next                     ; tp_iternext
    dq 0                                   ; tp_init
    dq 0                                   ; tp_new
    dq 0                                   ; tp_as_number
    dq 0                                   ; tp_as_sequence
    dq 0                                   ; tp_as_mapping
    dq 0                                   ; tp_base
    dq 0                                   ; tp_dict
    dq 0                                   ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                                   ; tp_bases
    dq csv_io_traverse                     ; tp_traverse
    dq csv_io_clear                        ; tp_clear
    dq 0                                   ; tp_dictoffset
    dq 0                                   ; tp_tailslots
    dq 0                                   ; tp_as_buffer
    dq 0                                   ; tp_version
    dq 0                                   ; tp_descr_get
    dq 0                                   ; tp_descr_set

align 8
global csv_writer_type
csv_writer_type:
    dq 0x00000000FFFFFFFF                  ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                   ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                           ; ob_type
    dq csv_tp_writer                       ; tp_name
    dq PyCsvWriter_size                    ; tp_basicsize
    dq csv_dealloc                         ; tp_dealloc
    dq 0                                   ; tp_repr
    dq 0                                   ; tp_str
    dq 0                                   ; tp_hash
    dq 0                                   ; tp_call
    dq 0                                   ; tp_getattr
    dq instance_setattr                    ; tp_setattr
    dq 0                                   ; tp_richcompare
    dq 0                                   ; tp_iter
    dq 0                                   ; tp_iternext
    dq 0                                   ; tp_init
    dq 0                                   ; tp_new
    dq 0                                   ; tp_as_number
    dq 0                                   ; tp_as_sequence
    dq 0                                   ; tp_as_mapping
    dq 0                                   ; tp_base
    dq 0                                   ; tp_dict
    dq 0                                   ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                                   ; tp_bases
    dq csv_io_traverse                     ; tp_traverse
    dq csv_io_clear                        ; tp_clear
    dq 0                                   ; tp_dictoffset
    dq 0                                   ; tp_tailslots
    dq 0                                   ; tp_as_buffer
    dq 0                                   ; tp_version
    dq 0                                   ; tp_descr_get
    dq 0                                   ; tp_descr_set

section .rodata
align 8
csv_attr_cstrs:
    dq csv_n_delimiter
    dq csv_n_doublequote
    dq csv_n_escapechar
    dq csv_n_lineterminator
    dq csv_n_quotechar
    dq csv_n_quoting
    dq csv_n_skipinitialspace
    dq csv_n_strict
csv_style_names:
    dq csv_n_MINIMAL
    dq csv_n_ALL
    dq csv_n_NONNUMERIC
    dq csv_n_NONE
    dq csv_n_STRINGS
    dq csv_n_NOTNULL

CLINIC_SPEC csv_spec_dialect, "", 0, 0, 9, 9, "dialect", "delimiter", "doublequote", "escapechar", "lineterminator", "quotechar", "quoting", "skipinitialspace", "strict"
CLINIC_SPEC csv_spec_unregister, "unregister_dialect", 0, 1, 1, 1, "name"
CLINIC_SPEC csv_spec_get, "get_dialect", 0, 1, 1, 1, "name"
CLINIC_SPEC csv_spec_limit, "field_size_limit", 0, 0, 1, 1, "new_limit"

csv_tp_dialect:            db "_csv.Dialect", 0
csv_tp_reader:             db "_csv.reader", 0
csv_tp_writer:             db "_csv.writer", 0
csv_n_dialect:             db "dialect", 0
csv_n_line_num:            db "line_num", 0
csv_n_write:               db "write", 0
csv_n_writerow:            db "writerow", 0
csv_n_writerows:           db "writerows", 0
csv_n_reduce:              db "__reduce__", 0
csv_n_reduce_ex:           db "__reduce_ex__", 0
csv_n_iter:                db "__iter__", 0
csv_n_next:                db "__next__", 0
csv_n_doc:                 db "__doc__", 0
csv_n_dunder_module:       db "__module__", 0
csv_n_weakref:             db "__weakref__", 0
csv_n_module:              db "_csv", 0
csv_n_Error:               db "Error", 0
csv_n_Dialect:             db "Dialect", 0
csv_n_Reader:              db "Reader", 0
csv_n_Writer:              db "Writer", 0
csv_n_dialects:            db "_dialects", 0
csv_n_version:             db "__version__", 0
csv_n_reader:              db "reader", 0
csv_n_writer:              db "writer", 0
csv_n_register_dialect:    db "register_dialect", 0
csv_n_unregister_dialect:  db "unregister_dialect", 0
csv_n_get_dialect:         db "get_dialect", 0
csv_n_field_size_limit:    db "field_size_limit", 0
csv_n_list_dialects:       db "list_dialects", 0
csv_n_delimiter:           db "delimiter", 0
csv_n_doublequote:         db "doublequote", 0
csv_n_escapechar:          db "escapechar", 0
csv_n_lineterminator:      db "lineterminator", 0
csv_n_quotechar:           db "quotechar", 0
csv_n_quoting:             db "quoting", 0
csv_n_skipinitialspace:    db "skipinitialspace", 0
csv_n_strict:              db "strict", 0
csv_n_MINIMAL:             db "QUOTE_MINIMAL", 0
csv_n_ALL:                 db "QUOTE_ALL", 0
csv_n_NONNUMERIC:          db "QUOTE_NONNUMERIC", 0
csv_n_NONE:                db "QUOTE_NONE", 0
csv_n_STRINGS:             db "QUOTE_STRINGS", 0
csv_n_NOTNULL:             db "QUOTE_NOTNULL", 0
csv_doc_dialect:
    db `CSV dialect`, 10
    db 10
    db `The Dialect type records CSV parsing and generation options.`, 10
    db 0
csv_doc_reader:
    db `CSV reader`, 10
    db 10
    db `Reader objects are responsible for reading and parsing tabular data`, 10
    db `in CSV format.`, 10
    db 0
csv_doc_writer:
    db `CSV writer`, 10
    db 10
    db `Writer objects are responsible for generating tabular data`, 10
    db `in CSV format from sequence input.`, 10
    db 0
csv_doc_module:
    db `CSV parsing and writing.`, 10
    db 10
    db `This module provides classes that assist in the reading and writing`, 10
    db `of Comma Separated Value (CSV) files, and implements the interface`, 10
    db `described by PEP 305.  Although many CSV files are simple to parse,`, 10
    db `the format is not formally defined by a stable specification and`, 10
    db `is subtle enough that parsing lines of a CSV file with something`, 10
    db `like line.split(",") is bound to fail.  The module supports three`, 10
    db `basic APIs: reading, writing, and registration of dialects.`, 10
    db 10
    db 10
    db `DIALECT REGISTRATION:`, 10
    db 10
    db `Readers and writers support a dialect argument, which is a convenient`, 10
    db `handle on a group of settings.  When the dialect argument is a string,`, 10
    db `it identifies one of the dialects previously registered with the module.`, 10
    db `If it is a class or instance, the attributes of the argument are used as`, 10
    db `the settings for the reader or writer:`, 10
    db 10
    db `    class excel:`, 10
    db `        delimiter = ','`, 10
    db `        quotechar = '"'`, 10
    db `        escapechar = None`, 10
    db `        doublequote = True`, 10
    db `        skipinitialspace = False`, 10
    db `        lineterminator = '\\r\\n'`, 10
    db `        quoting = QUOTE_MINIMAL`, 10
    db 10
    db `SETTINGS:`, 10
    db 10
    db `    * quotechar - specifies a one-character string to use as the`, 10
    db `        quoting character.  It defaults to '"'.`, 10
    db `    * delimiter - specifies a one-character string to use as the`, 10
    db `        field separator.  It defaults to ','.`, 10
    db `    * skipinitialspace - specifies how to interpret spaces which`, 10
    db `        immediately follow a delimiter.  It defaults to False, which`, 10
    db `        means that spaces immediately following a delimiter is part`, 10
    db `        of the following field.`, 10
    db `    * lineterminator -  specifies the character sequence which should`, 10
    db `        terminate rows.`, 10
    db `    * quoting - controls when quotes should be generated by the writer.`, 10
    db `        It can take on any of the following module constants:`, 10
    db 10
    db `        csv.QUOTE_MINIMAL means only when required, for example, when a`, 10
    db `            field contains either the quotechar or the delimiter`, 10
    db `        csv.QUOTE_ALL means that quotes are always placed around fields.`, 10
    db `        csv.QUOTE_NONNUMERIC means that quotes are always placed around`, 10
    db `            fields which do not parse as integers or floating point`, 10
    db `            numbers.`, 10
    db `        csv.QUOTE_STRINGS means that quotes are always placed around`, 10
    db `            fields which are strings.  Note that the Python value None`, 10
    db `            is not a string.`, 10
    db `        csv.QUOTE_NOTNULL means that quotes are only placed around fields`, 10
    db `            that are not the Python value None.`, 10
    db `        csv.QUOTE_NONE means that quotes are never placed around fields.`, 10
    db `    * escapechar - specifies a one-character string used to escape`, 10
    db `        the delimiter when quoting is set to QUOTE_NONE.`, 10
    db `    * doublequote - controls the handling of quotes inside fields.  When`, 10
    db `        True, two consecutive quotes are interpreted as one during read,`, 10
    db `        and when writing, each quote character embedded in the data is`, 10
    db `        written as two quotes`, 10
    db 0
