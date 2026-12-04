; exc_str.asm - how an exception renders itself
;
; repr() and str() for every exception, and the two that are not the general
; case: SyntaxError, which shows the file, the line and a caret before it says
; what was wrong, and UnicodeError, whose str() is assembled from five named
; attributes rather than from .args.
;
; Companion to exception.asm (which owns exception type tables, construction,
; teardown, attribute access, and methods); this file owns exception formatting.

%include "macros.inc"
%include "object.inc"

extern ap_memcpy
extern exc_KeyError_type
extern exc_OSError_type
extern exc_SyntaxError_type
extern exc_UnicodeDecodeError_type
extern exc_UnicodeEncodeError_type
extern exc_isinstance
extern int_to_i64
extern int_type
extern obj_decref
extern obj_repr
extern obj_str
extern oserror_str
extern str_from_cstr
extern str_new_heap
extern str_type
extern tuple_type
extern ues_byte
extern ues_bytes_pl
extern ues_char
extern ues_chars_pl
extern ues_codec
extern ues_colon
extern ues_dash
extern ues_decode_w
extern ues_encode_w
extern ues_in_pos
extern ues_quote

;; ============================================================================
;; exc_repr(PyExceptionObject *exc) -> PyObject* (string)
;; Returns "TypeName(msg)" or just "TypeName()" if no message.
;; ============================================================================
ER_EXC   equ 8
ER_POS   equ 16
ER_BUF   equ 528         ; 512 bytes, [rbp-528, rbp-16)
ER_FRAME equ 552            ; + 3 pushes = 576, 16-aligned
global exc_repr
DEF_FUNC exc_repr, ER_FRAME
    push rbx
    push r12
    push r13

    mov rbx, rdi
    mov [rbp - ER_EXC], rdi

    ; repr(exc) is TypeName(arg_reprs...).  This printed the stored value
    ; unquoted and only ever one of them, so repr(ValueError('a','b')) was
    ; "ValueError(a)".
    lea rdi, [rbp - ER_BUF]
    xor r13d, r13d                  ; output length
    mov rax, [rbx + PyExceptionObject.ob_type]
    mov rsi, [rax + PyTypeObject.tp_name]
.er_copy_name:
    movzx eax, byte [rsi]
    test al, al
    jz .er_name_done
    cmp r13, 480
    jge .er_name_done
    mov [rdi + r13], al
    inc r13
    inc rsi
    jmp .er_copy_name
.er_name_done:
    mov byte [rdi + r13], '('
    inc r13

    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .er_close
    mov r12, [rax + PyTupleObject.ob_size]
    xor ecx, ecx
    mov [rbp - ER_POS], rcx
.er_arg_loop:
    mov rcx, [rbp - ER_POS]
    cmp rcx, r12
    jge .er_close
    test rcx, rcx
    jz .er_no_comma
    lea rdi, [rbp - ER_BUF]
    mov byte [rdi + r13], ','
    mov byte [rdi + r13 + 1], ' '
    add r13, 2
.er_no_comma:
    mov rax, [rbx + PyExceptionObject.exc_args]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rdi, [rax + rcx * 8]
    call obj_repr
    ERR_NULL .er_fail
    push rax
    mov r8, [rax + PyStrObject.ob_size]
    lea rsi, [rax + PyStrObject.data]
    lea rdi, [rbp - ER_BUF]
    xor ecx, ecx
.er_copy_arg:
    cmp rcx, r8
    jge .er_arg_copied
    cmp r13, 500
    jge .er_arg_copied
    movzx eax, byte [rsi + rcx]
    mov [rdi + r13], al
    inc r13
    inc rcx
    jmp .er_copy_arg
.er_arg_copied:
    pop rdi
    call obj_decref
.er_next:
    inc qword [rbp - ER_POS]
    jmp .er_arg_loop

.er_close:
    lea rdi, [rbp - ER_BUF]
    mov byte [rdi + r13], ')'
    inc r13
    mov rsi, r13
    call str_new_heap
    pop r13
    pop r12
    pop rbx
    leave
    ret
.er_fail:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC exc_repr

;; ============================================================================
;; exc_syntax_str(PyObject *exc) -> PyStrObject* (owned), or 0 with an
;; exception pending
;; Fails: 0
;;
;; CPython's SyntaxError_str: the message, then " (basename, line N)", each
;; half present only when its field is.  The fields are the exception's
;; ATTRIBUTES -- an assigned `e.filename = "f.py"` counts -- which exc_getattr
;; answers from the instance dict first and the args tuple after.  The
;; filename counts only when it is a str and is cut to its basename (possibly
;; empty: "/" gives "m ()"); the line counts only when it is exactly an int,
;; not a bool, and one too wide for a C long prints as -1 the way
;; PyLong_AsLongAndOverflow leaves it.  With neither, it is str(msg), and a
;; missing msg is None.
;; ============================================================================
SS_EXC   equ 8
SS_MSG   equ 16             ; str(msg), owned
SS_FILE  equ 24             ; the filename attribute, owned, or 0
SS_LINE  equ 32             ; the lineno attribute, owned, or 0
SS_LNUM  equ 40             ; the line number, when SS_HAVEL
SS_HAVEL equ 48
SS_BASE  equ 56             ; the basename's first byte, or 0 for no filename
SS_BLEN  equ 64
SS_BUF   equ 72             ; the assembly buffer, ap_malloc'd
SS_FRAME equ 80             ; + 0 pushes = 80, 16-aligned
extern obj_getattr_opt
extern ap_malloc
extern ap_free
extern none_singleton
global exc_syntax_str
DEF_FUNC exc_syntax_str, SS_FRAME
    mov [rbp - SS_EXC], rdi
    mov qword [rbp - SS_MSG], 0
    mov qword [rbp - SS_FILE], 0
    mov qword [rbp - SS_LINE], 0
    mov qword [rbp - SS_HAVEL], 0
    mov qword [rbp - SS_BASE], 0
    mov qword [rbp - SS_BLEN], 0

    CSTRING rsi, "msg"
    call ss_attr
    test rax, rax
    jnz .ss_have_msg
    lea rax, [rel none_singleton]   ; borrowed; str(None) is "None"
    mov rdi, rax
    call obj_str                ; err: 0 propagates
    jmp .ss_msg_str
.ss_have_msg:
    push rax
    sub rsp, 8
    mov rdi, rax
    call obj_str                ; err: 0 propagates once msg is released
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    DECREF_V rdi, rcx
    add rsp, 8
    pop rax
.ss_msg_str:
    test rax, rax
    jz .ss_fail
    mov [rbp - SS_MSG], rax

    ; The basename: what follows the last '/' (CPython's my_basename).
    mov rdi, [rbp - SS_EXC]
    CSTRING rsi, "filename"
    call ss_attr
    mov [rbp - SS_FILE], rax
    test rax, rax
    jz .ss_line
    V_TEST_PTR rax, rcx
    ja .ss_line
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .ss_line
    lea rsi, [rax + PyStrObject.data]
    mov rcx, [rax + PyStrObject.ob_size]
    add rcx, rsi                        ; one past the end
    mov r8, rsi
.ss_base:
    cmp r8, rcx
    jae .ss_base_done
    cmp byte [r8], '/'
    jne .ss_base_next
    lea rsi, [r8 + 1]
.ss_base_next:
    inc r8
    jmp .ss_base
.ss_base_done:
    mov [rbp - SS_BASE], rsi
    sub rcx, rsi
    mov [rbp - SS_BLEN], rcx

.ss_line:
    mov rdi, [rbp - SS_EXC]
    CSTRING rsi, "lineno"
    call ss_attr
    mov [rbp - SS_LINE], rax
    test rax, rax
    jz .ss_assemble
    V_IS_INT rax, rcx
    jae .ss_line_imm
    V_TEST_PTR rax, rcx
    ja .ss_assemble
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel int_type]
    cmp rcx, rdx                        ; exactly int: a bool is not a line
    jne .ss_assemble
    mov rdi, rax
    extern int_fits_i64
    call int_fits_i64
    mov qword [rbp - SS_LNUM], -1
    test eax, eax
    jz .ss_line_have
    mov rdi, [rbp - SS_LINE]
    call int_to_i64
    mov [rbp - SS_LNUM], rax
    jmp .ss_line_have
.ss_line_imm:
    V_TO_I64 rax
    mov [rbp - SS_LNUM], rax
.ss_line_have:
    mov qword [rbp - SS_HAVEL], 1

.ss_assemble:
    cmp qword [rbp - SS_BASE], 0
    jne .ss_suffix
    cmp qword [rbp - SS_HAVEL], 0
    je .ss_bare
.ss_suffix:
    ; msg, " (" + basename, ", line " or " (line " + digits, ")".
    mov rax, [rbp - SS_MSG]
    mov rdi, [rax + PyStrObject.ob_size]
    add rdi, [rbp - SS_BLEN]
    add rdi, 48
    call ap_malloc
    test rax, rax
    jz .ss_bare                         ; no room: the bare message
    mov [rbp - SS_BUF], rax
    mov rcx, [rbp - SS_MSG]
    mov rdi, rax
    lea rsi, [rcx + PyStrObject.data]
    mov rdx, [rcx + PyStrObject.ob_size]
    push rdi
    push rdx
    call ap_memcpy
    pop rdx
    pop rdi
    add rdi, rdx                        ; where the suffix starts
    mov word [rdi], ' ('                ; ' ' then '(' -- little-endian
    add rdi, 2
    cmp qword [rbp - SS_BASE], 0
    je .ss_only_line
    mov rsi, [rbp - SS_BASE]
    mov rdx, [rbp - SS_BLEN]
    push rdi
    push rdx
    call ap_memcpy
    pop rdx
    pop rdi
    add rdi, rdx
    cmp qword [rbp - SS_HAVEL], 0
    je .ss_close
    mov word [rdi], ', '
    add rdi, 2
.ss_only_line:
    mov dword [rdi], 'line'
    mov byte [rdi + 4], ' '
    add rdi, 5
    mov byte [rdi], 0
    mov rsi, [rbp - SS_LNUM]
    extern msg_append_i64
    call msg_append_i64                 ; -> rax = the NUL it wrote
    mov rdi, rax
.ss_close:
    mov byte [rdi], ')'
    inc rdi
    mov rsi, rdi
    mov rdi, [rbp - SS_BUF]
    sub rsi, rdi                        ; the length written
    call str_new_heap
    push rax
    sub rsp, 8
    mov rdi, [rbp - SS_BUF]
    call ap_free
    add rsp, 8
    pop rax
    test rax, rax
    jz .ss_fail
    mov rdi, [rbp - SS_MSG]
    mov [rbp - SS_MSG], rax
    call obj_decref
.ss_bare:
    mov rax, [rbp - SS_MSG]
    mov qword [rbp - SS_MSG], 0
    jmp .ss_out
.ss_fail:
    xor eax, eax
.ss_out:
    push rax
    sub rsp, 8
    mov rdi, [rbp - SS_MSG]
    test rdi, rdi
    jz .ss_no_msg
    call obj_decref
.ss_no_msg:
    mov rdi, [rbp - SS_FILE]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - SS_LINE]
    XDECREF_V rdi, rcx
    add rsp, 8
    pop rax
    leave
    ret

;; ss_attr(rdi = the exception, rsi = attribute name C string) -> rax = the
;; attribute, owned, or 0 when it is absent or reading it raised (the error
;; is dropped: a field that cannot be read is a field that is not there).
;; A local subroutine reached by `call` from exc_syntax_str's frame.
ss_attr:
    push rdi
    mov rdi, rsi
    call str_from_cstr
    pop rdi
    push rax                            ; the name, owned
    mov rsi, rax
    call obj_getattr_opt        ; err: dropped below
    pop rdi
    push rax
    call obj_decref
    pop rax
    test rax, rax
    jnz .sa_out
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .sa_out
    mov qword [gs:ThreadState.current_exception], 0
    sub rsp, 8
    call obj_decref
    add rsp, 8
    xor eax, eax
.sa_out:
    ret
END_FUNC exc_syntax_str


;; ============================================================================
;; exc_str(PyExceptionObject *exc) -> PyObject* (string)
;; Returns the message string, or type name if no message.
;; ============================================================================
ES_EXC   equ 8
ES_FRAME equ 24            ; + 1 push = 32, 16-aligned
global exc_str
DEF_FUNC exc_str, ES_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - ES_EXC], rdi

    ; str(exc) is defined by args, not by a single stored value: '' for none,
    ; str(args[0]) for one, and the tuple's repr for more.  This returned the
    ; stored value when it happened to be a string and the *type name*
    ; otherwise, so str(ValueError()) was "ValueError" and
    ; str(ValueError("a","b")) was "a".
    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .es_empty
    mov rcx, [rax + PyTupleObject.ob_size]
    test rcx, rcx
    jz .es_empty
    ; An OSError renders as "[Errno N] strerror: 'file' -> 'file2'".  The test
    ; is exc_isinstance, not the exact-pointer compare the KeyError arm below
    ; uses, or every subclass -- which is what os actually raises -- would miss
    ; it.  Fixing this fixes the uncaught-OSError traceback line too, since
    ; traceback.asm renders tp_name + ": " + obj_str(exc).
    mov rdi, rbx
    lea rsi, [rel exc_OSError_type]
    call exc_isinstance     ; err: a static type is never refused
    test eax, eax
    jz .es_check_syntax
    mov rdi, rbx
    call oserror_str
    cmp rax, -1
    je .es_raised
    test rax, rax
    jz .es_check_syntax
    pop rbx
    leave
    ret

.es_raised:
    xor eax, eax                    ; a NULL Value, with the exception pending
    xor edx, edx
    pop rbx
    leave
    ret

.es_check_syntax:
    mov rax, [rbx + PyExceptionObject.exc_args]
    mov rcx, [rax + PyTupleObject.ob_size]

    ; A SyntaxError has its own str(): the msg attribute plus the filename
    ; and line attributes, whatever its args were (SyntaxError_str).
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .es_not_syntax
    mov rdi, rbx
    call exc_syntax_str          ; err: 0 with the error pending, to .es_raised
    test rax, rax
    jz .es_raised
    pop rbx
    leave
    ret
.es_not_syntax:
    ; exc_isinstance is a call, so the args pointer and the count it left in
    ; rax and rcx are gone; both have to come back before the ordinary paths
    ; use them.
    mov rax, [rbx + PyExceptionObject.exc_args]
    mov rcx, [rax + PyTupleObject.ob_size]

    ; A Unicode{Decode,Encode}Error carries five arguments -- encoding,
    ; object, start, end, reason -- and CPython renders them into a sentence.
    ; Falling through to .es_tuple printed the tuple instead, so str() of one
    ; raised from lib/_codecs.py was "('ascii', b'abc', 1, 2, 'ordinal not in
    ; range(128)')".  The asm sites that raise these build the sentence
    ; themselves for exactly that reason; now they need not.
    cmp rcx, 5
    jne .es_not_unicode
    mov rdi, rbx
    call unicode_error_str
    test rax, rax
    jz .es_not_unicode
    pop rbx
    leave
    ret

.es_not_unicode:
    mov rax, [rbx + PyExceptionObject.exc_args]
    mov rcx, [rax + PyTupleObject.ob_size]

    cmp rcx, 1
    jne .es_tuple

    ; KeyError is the one that shows its single argument's repr, so that a
    ; missing key prints with its quotes -- and so does a SUBCLASS of it.
    ; CPython gives KeyError its own tp_str and subclasses inherit it; this
    ; was an exact-pointer compare, so `class K(KeyError)` lost the quotes.
    push rax
    push rax                        ; exc_args, and a pad for the alignment
    mov rdi, [rbx + PyExceptionObject.ob_type]
    lea rsi, [rel exc_KeyError_type]
    extern type_is_subtype
    call type_is_subtype
    pop rcx
    pop rcx                         ; exc_args back
    test eax, eax
    mov rax, rcx
    jnz .es_one_repr

    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdi, [rcx]
    call obj_str                ; err: 0 returned directly to caller
    pop rbx
    leave
    ret

.es_one_repr:
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdi, [rcx]
    call obj_repr               ; err: 0 returned directly to caller
    pop rbx
    leave
    ret

.es_tuple:
    mov rdi, rax
    call obj_repr               ; err: 0 returned directly to caller
    pop rbx
    leave
    ret

.es_empty:
    ; A SyntaxError renders its msg, and with no args at all the msg is None:
    ; CPython's str(SyntaxError()) is "None", not the empty string every other
    ; argument-less exception gives.
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    call exc_isinstance     ; err: a static type is never refused
    test eax, eax
    jz .es_empty_str
    CSTRING rdi, "None"
    call str_from_cstr
    pop rbx
    leave
    ret
.es_empty_str:
    CSTRING rdi, ""
    call str_from_cstr
    pop rbx
    leave
    ret
END_FUNC exc_str

;; ============================================================================
;; unicode_error_str(rdi = the exception) -> rax = PyStrObject*, or 0
;;
;; CPython's wording for a UnicodeDecodeError or UnicodeEncodeError, out of the
;; five arguments the exception carries:
;;
;;   'ascii' codec can't decode byte 0xc3 in position 1: ordinal not in range(128)
;;   'ascii' codec can't encode character '\u1234' in position 1: <reason>
;;
;; and the plural forms when the span is wider than one.  Answers 0 for
;; anything that is not one of the two types, or whose arguments are not the
;; shapes below, so exc_str falls back to the tuple repr.
;; ============================================================================
UES_EXC   equ 8
UES_ARGS  equ 16
UES_START equ 24
UES_END   equ 32
UES_BUF   equ 288           ; the sentence, built in place
UES_FRAME equ 296            ; + 1 push = 304, 16-aligned

extern rbt_append_cstr
extern msg_append_i64
extern msg_append_hex2
extern msg_append_escaped_cp
extern str_cp_at
global unicode_error_str
DEF_FUNC unicode_error_str, UES_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - UES_EXC], rdi

    ; Which of the two, and therefore which verb?
    mov rdi, rbx
    lea rsi, [rel exc_UnicodeDecodeError_type]
    call exc_isinstance     ; err: a static type is never refused
    test eax, eax
    jnz .ues_decode
    mov rdi, rbx
    lea rsi, [rel exc_UnicodeEncodeError_type]
    call exc_isinstance     ; err: a static type is never refused
    test eax, eax
    jz .ues_no
    xor r9d, r9d                ; encode
    jmp .ues_have_kind
.ues_decode:
    mov r9d, 1                  ; decode
.ues_have_kind:
    mov [rbp - UES_START], r9   ; borrow the slot until the args are read

    mov rax, [rbx + PyExceptionObject.exc_args]
    mov rax, [rax + PyTupleObject.ob_item]
    mov [rbp - UES_ARGS], rax

    ; args[0] must be a str, args[2] and args[3] ints, args[4] a str.
    mov rdi, [rax]
    V_TEST_PTR rdi, rcx
    ja .ues_no
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .ues_no
    mov rdi, [rax + 32]
    V_TEST_PTR rdi, rcx
    ja .ues_no
    mov rcx, [rdi + PyObject.ob_type]
    cmp rcx, rdx
    jne .ues_no

    mov r9, [rbp - UES_START]   ; the kind, before the slot is reused
    mov rdi, [rax + 16]
    V_IS_INT rdi, rcx
    jb .ues_no
    V_TO_I64 rdi
    mov [rbp - UES_START], rdi
    mov rax, [rbp - UES_ARGS]
    mov rdi, [rax + 24]
    V_IS_INT rdi, rcx
    jb .ues_no
    V_TO_I64 rdi
    mov [rbp - UES_END], rdi

    ; "'<encoding>' codec can't "
    lea rdi, [rbp - UES_BUF]
    lea rsi, [rel ues_quote]
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - UES_ARGS]
    mov rsi, [rcx]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel ues_codec]
    call rbt_append_cstr
    mov rdi, rax
    test r9d, r9d
    jz .ues_verb_encode
    lea rsi, [rel ues_decode_w]
    jmp .ues_verb_done
.ues_verb_encode:
    lea rsi, [rel ues_encode_w]
.ues_verb_done:
    push r9
    call rbt_append_cstr
    pop r9

    ; One position, or a span?
    mov rcx, [rbp - UES_START]
    inc rcx
    cmp rcx, [rbp - UES_END]
    jne .ues_span

    ; "byte 0xNN " or "character 'X' "
    mov rdi, rax
    test r9d, r9d
    jz .ues_one_char
    lea rsi, [rel ues_byte]
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - UES_ARGS]
    mov rsi, [rcx + 8]          ; the bytes
    V_TEST_PTR rsi, rcx
    ja .ues_no
    mov rcx, [rbp - UES_START]
    cmp rcx, [rsi + PyBytesObject.ob_size]
    jae .ues_no
    movzx esi, byte [rsi + PyBytesObject.data + rcx]
    call msg_append_hex2
    jmp .ues_position
.ues_one_char:
    lea rsi, [rel ues_char]
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - UES_ARGS]
    mov rsi, [rcx + 8]          ; the str
    mov rdx, [rbp - UES_START]
    call msg_append_escaped_cp
    jmp .ues_position

.ues_span:
    mov rdi, rax
    test r9d, r9d
    jz .ues_span_chars
    lea rsi, [rel ues_bytes_pl]
    jmp .ues_span_emit
.ues_span_chars:
    lea rsi, [rel ues_chars_pl]
.ues_span_emit:
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel ues_in_pos]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - UES_START]
    call msg_append_i64
    mov rdi, rax
    lea rsi, [rel ues_dash]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - UES_END]
    dec rsi
    call msg_append_i64
    jmp .ues_reason

.ues_position:
    mov rdi, rax
    lea rsi, [rel ues_in_pos]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - UES_START]
    call msg_append_i64

.ues_reason:
    mov rdi, rax
    lea rsi, [rel ues_colon]
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - UES_ARGS]
    mov rsi, [rcx + 32]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr

    lea rdi, [rbp - UES_BUF]
    call str_from_cstr
    pop rbx
    leave
    ret

.ues_no:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC unicode_error_str

;; ============================================================================
;; exc_method_setstate(rdi = args Value[], rsi = nargs) -> None or 0
;; BaseException.__setstate__(self, state):
;;   None -> no-op; dict -> setattr(self, k, v) for each item; else TypeError.
;; Fails: 0
;; ============================================================================
ESS_SELF  equ 8
ESS_DICT  equ 16
ESS_IDX   equ 24
ESS_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
global exc_method_setstate
extern set_exception
DEF_FUNC exc_method_setstate, ESS_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "__setstate__() takes no keyword arguments", .ess_fail
    cmp rsi, 2
    jne .ess_arity
    mov rax, [rdi]
    mov [rbp - ESS_SELF], rax
    mov rbx, [rdi + 8]
    extern none_singleton
    lea rcx, [rel none_singleton]
    cmp rbx, rcx
    je .ess_none
    V_TEST_PTR rbx, rax
    ja .ess_not_dict
    test rbx, rbx
    jz .ess_not_dict
    mov rax, [rbx + PyObject.ob_type]
    extern dict_type
    REQUIRE_DICT_TYPE rax, rcx, .ess_not_dict
    ; Snapshot entries into a dict copy so setattr cannot mutate the table under us.
    mov rdi, rbx
    extern dict_copy_shallow
    call dict_copy_shallow      ; err: checked via test rax, rax below
    test rax, rax
    jz .ess_fail
    mov [rbp - ESS_DICT], rax
    mov qword [rbp - ESS_IDX], 0
.ess_loop:
    mov r12, [rbp - ESS_DICT]
    mov rax, [rbp - ESS_IDX]
    cmp rax, [r12 + PyDictObject.capacity]
    jae .ess_done_dict
    inc qword [rbp - ESS_IDX]
    mov rcx, [r12 + PyDictObject.entries]
    imul rax, rax, DICT_ENTRY_SIZE
    mov rdx, [rcx + rax + DictEntry.key]
    test rdx, rdx
    jz .ess_loop
    cmp qword [rcx + rax + DictEntry.hash], ENTRY_TOMBSTONE_HASH
    je .ess_loop
    mov rbx, [rcx + rax + DictEntry.value]
    ; Key must be str for setattr
    V_TEST_PTR rdx, r8
    ja .ess_bad_key
    mov r8, [rdx + PyObject.ob_type]
    extern str_type
    lea r9, [rel str_type]
    cmp r8, r9
    je .ess_set
    test qword [r8 + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .ess_bad_key
.ess_set:
    sub rsp, 32
    mov rax, [rbp - ESS_SELF]
    mov [rsp], rax
    mov [rsp + 8], rdx
    mov [rsp + 16], rbx
    mov rdi, rsp
    mov esi, 3
    extern builtin_setattr
    call builtin_setattr        ; err: 0 checked below
    add rsp, 32
    test rax, rax
    jz .ess_drop_fail
    DECREF_V rax, rcx
    jmp .ess_loop
.ess_bad_key:
    extern exc_TypeError_type
    SET_EXC exc_TypeError_type, "attribute name must be string"
.ess_drop_fail:
    mov rdi, [rbp - ESS_DICT]
    extern obj_decref
    call obj_decref
    jmp .ess_fail
.ess_done_dict:
    mov rdi, [rbp - ESS_DICT]
    call obj_decref
.ess_none:
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.ess_not_dict:
    SET_EXC exc_TypeError_type, "state is not a dictionary"
    jmp .ess_fail
.ess_arity:
    SET_EXC exc_TypeError_type, "__setstate__() takes exactly one argument"
.ess_fail:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
END_FUNC exc_method_setstate

;; ============================================================================
;; exc_validate_ctor_args(rdi = PyTypeObject*, rsi = args, rdx = nargs)
;;   -> rax = 0 (ok), -1 (TypeError pending), or owned PyBytesObject* to replace
;;      args[1] for UnicodeDecodeError(encoding, bytearray, ...)
;; Fails: -1
;; ============================================================================
EVCA_TYPE  equ 8
EVCA_ARGS  equ 16
EVCA_NARGS equ 24
EVCA_FRAME equ 40           ; + 1 push = 48, 16-aligned
global exc_validate_ctor_args
DEF_FUNC exc_validate_ctor_args, EVCA_FRAME
    push rbx
    mov [rbp - EVCA_TYPE], rdi
    mov [rbp - EVCA_ARGS], rsi
    mov [rbp - EVCA_NARGS], rdx

    cmp rdx, 2
    jne .evca_chk_ude
    lea rsi, [rel exc_SyntaxError_type]
    extern type_is_subtype
    call type_is_subtype
    test eax, eax
    jz .evca_ok
    mov rax, [rbp - EVCA_ARGS]
    mov rbx, [rax + 8]                  ; args[1] = info sequence
    V_TEST_PTR rbx, rcx
    ja .evca_ok
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    je .evca_chk_len
    extern list_type
    lea rcx, [rel list_type]
    cmp rax, rcx
    je .evca_chk_len
    lea rcx, [rel str_type]
    cmp rax, rcx
    jne .evca_ok
.evca_chk_len:
    ; PyTupleObject, PyListObject, PyStrObject all have ob_size at +24.
    mov rcx, [rbx + PyTupleObject.ob_size]
    cmp rcx, 4
    je .evca_ok
    cmp rcx, 6
    je .evca_ok
    cmp rcx, 5
    je .evca_need_end_off
    cmp rcx, 4
    jl .evca_too_few
    SET_EXC exc_TypeError_type, "function takes at most 6 arguments"
    jmp .evca_err
.evca_too_few:
    SET_EXC exc_TypeError_type, "function takes at least 4 arguments"
    jmp .evca_err
.evca_need_end_off:
    SET_EXC exc_TypeError_type, "end_offset must be provided when end_lineno is provided"
.evca_err:
    mov rax, -1
    pop rbx
    leave
    ret

.evca_chk_ude:
    cmp rdx, 5
    jne .evca_ok
    lea rsi, [rel exc_UnicodeDecodeError_type]
    call type_is_subtype
    test eax, eax
    jz .evca_ok
    mov rax, [rbp - EVCA_ARGS]
    mov rbx, [rax + 8]                  ; args[1] = object
    V_TEST_PTR rbx, rcx
    ja .evca_ude_bad
    mov rax, [rbx + PyObject.ob_type]
    extern bytes_type, bytes_like_ptr_len, bytes_from_data
    lea rcx, [rel bytes_type]
    cmp rax, rcx
    je .evca_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_BYTES_SUBCLASS
    jnz .evca_ok
    mov rdi, rbx
    call bytes_like_ptr_len
    test ecx, ecx
    jz .evca_ude_bad
    mov rdi, rax
    test rdi, rdi
    jnz .evca_ude_copy
    CSTRING rdi, ""
.evca_ude_copy:
    mov rsi, r10
    call bytes_from_data
    pop rbx
    leave
    ret
.evca_ude_bad:
    SET_EXC exc_TypeError_type, "a bytes-like object is required"
    jmp .evca_err

.evca_ok:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC exc_validate_ctor_args

;; ============================================================================
;; exc_kw_method_init(rdi = args, rsi = nargs) -> None or 0
;; __init__ for ImportError, AttributeError, and NameError: parses family
;; keyword arguments (name/path/name_from, name/obj, name), replaces exc_args
;; with positional arguments after self, and updates/resets named attributes.
;; Fails: 0
;; ============================================================================
EKI_SELF  equ 8
EKI_ARGS  equ 16
EKI_NPOS  equ 24
EKI_FAM   equ 32
EKI_KW1   equ 40
EKI_KW2   equ 48
EKI_KW3   equ 56
EKI_FRAME equ 64            ; + 2 pushes = 80, 16-aligned
global exc_kw_method_init
DEF_FUNC exc_kw_method_init, EKI_FRAME
    push rbx
    push r12
    test rsi, rsi
    jz .eki_none
    mov rbx, [rdi]
    mov [rbp - EKI_SELF], rbx
    lea rax, [rdi + 8]
    mov [rbp - EKI_ARGS], rax
    dec rsi
    mov [rbp - EKI_NPOS], rsi
    mov qword [rbp - EKI_KW1], 0
    mov qword [rbp - EKI_KW2], 0
    mov qword [rbp - EKI_KW3], 0

    mov rdi, [rbx + PyObject.ob_type]
    extern exc_kw_family
    call exc_kw_family
    mov [rbp - EKI_FAM], rax

    mov r12, [gs:ThreadState.kw_names_pending]
    test r12, r12
    jz .eki_kw_done
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rcx, [r12 + PyTupleObject.ob_size]
    sub [rbp - EKI_NPOS], rcx
    cmp qword [rbp - EKI_FAM], 0
    je .eki_no_kw
    cmp qword [rbp - EKI_FAM], 2
    jne .eki_kw_start
    cmp rcx, 3
    jle .eki_kw_start
    mov rsi, rcx
    CSTRING rdi, "ImportError() takes at most 3 keyword arguments ("
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
    jmp .eki_fail

.eki_kw_start:
    xor edx, edx
.eki_kw_loop:
    cmp rdx, [r12 + PyTupleObject.ob_size]
    jge .eki_kw_done
    mov rax, [r12 + PyTupleObject.ob_item]
    mov r8, [rax + rdx*8]
    mov rax, [rbp - EKI_NPOS]
    add rax, rdx
    mov rcx, [rbp - EKI_ARGS]
    mov r9, [rcx + rax*8]

    push rdx
    push r8
    push r9
    sub rsp, 8
    cmp qword [r8 + PyStrObject.ob_size], 4
    jne .eki_chk_2
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "name"
    extern ap_strcmp
    call ap_strcmp
    test eax, eax
    jz .eki_kw_name
.eki_chk_2:
    mov r8, [rsp + 16]
    cmp qword [rbp - EKI_FAM], 3
    je .eki_kw_bad
    cmp qword [rbp - EKI_FAM], 1
    je .eki_chk_obj
    cmp qword [r8 + PyStrObject.ob_size], 4
    jne .eki_chk_nf
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "path"
    call ap_strcmp
    test eax, eax
    jz .eki_kw_second
.eki_chk_nf:
    mov r8, [rsp + 16]
    cmp qword [r8 + PyStrObject.ob_size], 9
    jne .eki_kw_bad
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "name_from"
    call ap_strcmp
    test eax, eax
    jz .eki_kw_third
    jmp .eki_kw_bad
.eki_chk_obj:
    cmp qword [r8 + PyStrObject.ob_size], 3
    jne .eki_kw_bad
    lea rdi, [r8 + PyStrObject.data]
    CSTRING rsi, "obj"
    call ap_strcmp
    test eax, eax
    jz .eki_kw_second
.eki_kw_bad:
    add rsp, 8
    pop r9
    pop r8
    pop rdx
    lea rdi, [r8 + PyStrObject.data]
    mov rax, [rbx + PyObject.ob_type]
    mov rsi, [rax + PyTypeObject.tp_name]
    extern exc_set_bad_keyword
    call exc_set_bad_keyword
    jmp .eki_fail
.eki_kw_name:
    add rsp, 8
    pop r9
    pop r8
    pop rdx
    mov [rbp - EKI_KW1], r9
    jmp .eki_kw_next
.eki_kw_second:
    add rsp, 8
    pop r9
    pop r8
    pop rdx
    mov [rbp - EKI_KW2], r9
    jmp .eki_kw_next
.eki_kw_third:
    add rsp, 8
    pop r9
    pop r8
    pop rdx
    mov [rbp - EKI_KW3], r9
.eki_kw_next:
    inc rdx
    jmp .eki_kw_loop

.eki_no_kw:
    xor edi, edi
    mov rax, [rbx + PyObject.ob_type]
    mov rsi, [rax + PyTypeObject.tp_name]
    call exc_set_bad_keyword
.eki_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.eki_kw_done:
    mov rdi, [rbp - EKI_NPOS]
    extern tuple_new
    call tuple_new
    test rax, rax
    jz .eki_fail
    mov r12, rax
    mov r8, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - EKI_ARGS]
    xor edx, edx
.eki_copy:
    cmp rdx, [rbp - EKI_NPOS]
    jge .eki_copied
    mov r9, [rcx + rdx*8]
    INCREF_V r9, r10
    mov [r8 + rdx*8], r9
    inc rdx
    jmp .eki_copy
.eki_copied:
    mov rsi, [rbx + PyExceptionObject.exc_args]
    mov [rbx + PyExceptionObject.exc_args], r12
    test rsi, rsi
    jz .eki_store
    mov rdi, rsi
    call obj_decref
.eki_store:
    mov rsi, [rbp - EKI_FAM]
    test rsi, rsi
    jz .eki_none
    mov rdi, rbx
    mov rdx, [rbp - EKI_KW1]
    mov rcx, [rbp - EKI_KW2]
    mov r8, [rbp - EKI_KW3]
    extern exc_store_named
    call exc_store_named
.eki_none:
    LOAD_NONE rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC exc_kw_method_init



section .rodata
; The pieces unicode_error_str assembles its message from -- "'utf-8' codec
; can't decode byte 0xff in position 3: invalid start byte" and the four
; other shapes of it.  They came over with the function that is their only
; reader.
ues_quote:    db "'", 0
ues_codec:    db "' codec can't ", 0
ues_decode_w: db "decode ", 0
ues_encode_w: db "encode ", 0
ues_byte:     db "byte 0x", 0
ues_char:     db "character ", 0
ues_bytes_pl: db "bytes", 0
ues_chars_pl: db "characters", 0
ues_in_pos:   db " in position ", 0
ues_dash:     db "-", 0
ues_colon:    db ": ", 0
