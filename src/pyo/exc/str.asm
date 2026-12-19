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

extern dict_new
extern dict_del_opt
extern dict_set_str
extern ap_free
extern ap_malloc
extern ap_memcpy
extern bytes_type
extern dict_copy_shallow
extern dict_del
extern dict_get
extern exc_AttributeError_type
extern exc_KeyError_type
extern exc_OSError_type
extern exc_SyntaxError_type
extern exc_UnicodeDecodeError_type
extern exc_UnicodeEncodeError_type
extern exc_UnicodeTranslateError_type
extern exc_isinstance
extern int_is_integer
extern int_to_i64
extern int_type
extern obj_decref
extern obj_repr
extern obj_str
extern oserror_str
extern str_from_cstr
extern str_from_cstr_heap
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
DEF_FUNC_LOCAL exc_syntax_str, SS_FRAME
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
    LOAD_NONE rax    ; borrowed; str(None) is "None"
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
    ERR_NULL .es_raised
    pop rbx
    leave
    ret
.es_not_syntax:
    ; exc_isinstance is a call, so the args pointer and the count it left in
    ; rax and rcx are gone; both have to come back before the ordinary paths
    ; use them.
    mov rax, [rbx + PyExceptionObject.exc_args]
    mov rcx, [rax + PyTupleObject.ob_size]

    ; Unicode{Encode,Decode}Error carry 5 args; UnicodeTranslateError carries 4.
    cmp rcx, 4
    jb .es_not_unicode
    cmp rcx, 5
    ja .es_not_unicode
    mov rdi, rbx
    call unicode_error_str
    test rax, rax
    jnz .es_ret_unicode
    cmp qword [gs:ThreadState.current_exception], 0
    je .es_not_unicode
    xor eax, eax
    pop rbx
    leave
    ret
.es_ret_unicode:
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
;; exc_base_str(rdi = PyExceptionObject* exc) -> rax = PyStrObject* or 0
;; Fails: 0
;; BaseException.__str__: "" for 0 args, str(args[0]) for 1, repr(args) for >1.
;; ============================================================================
global exc_base_str
DEF_FUNC exc_base_str, 8            ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .ebs_empty
    mov rcx, [rax + PyTupleObject.ob_size]
    test rcx, rcx
    jz .ebs_empty
    cmp rcx, 1
    jne .ebs_tuple
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdi, [rcx]
    call obj_str                    ; err: 0 propagated directly
    pop rbx
    leave
    ret
.ebs_tuple:
    mov rdi, rax
    call obj_repr                   ; err: 0 propagated directly
    pop rbx
    leave
    ret
.ebs_empty:
    CSTRING rdi, ""
    call str_from_cstr
    pop rbx
    leave
    ret
END_FUNC exc_base_str

;; ============================================================================
;; ues_get_field(rdi = exc, rsi = cstr name, rdx = fallback arg index)
;; -> rax = borrowed Value, or 0 if absent
;; Checks exc_dict first (explicit attribute assignments win), then exc_args.
;; ============================================================================
UGF_EXC   equ 8
UGF_IDX   equ 16
UGF_KEY   equ 24
UGF_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ues_get_field, UGF_FRAME
    mov [rbp - UGF_EXC], rdi
    mov [rbp - UGF_IDX], rdx
    mov rax, [rdi + PyExceptionObject.exc_dict]
    test rax, rax
    jz .ugf_args
    mov rdi, rsi
    call str_from_cstr_heap
    test rax, rax
    jz .ugf_args
    mov [rbp - UGF_KEY], rax
    mov rdi, [rbp - UGF_EXC]
    mov rdi, [rdi + PyExceptionObject.exc_dict]
    mov rsi, rax
    call dict_get               ; err: str key lookup never raises
    push rax
    sub rsp, 8
    mov rdi, [rbp - UGF_KEY]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jnz .ugf_ret
.ugf_args:
    mov rdi, [rbp - UGF_EXC]
    mov rax, [rdi + PyExceptionObject.exc_args]
    test rax, rax
    jz .ugf_miss
    mov rcx, [rbp - UGF_IDX]
    cmp rcx, [rax + PyTupleObject.ob_size]
    jae .ugf_miss
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax + rcx * 8]
    leave
    ret
.ugf_miss:
    xor eax, eax
.ugf_ret:
    leave
    ret
END_FUNC ues_get_field

;; ============================================================================
;; unicode_error_str(rdi = the exception) -> rax = PyStrObject*, or 0
;;
;; Formats UnicodeEncodeError, UnicodeDecodeError, and UnicodeTranslateError
;; from their attributes (exc_dict overrides take precedence over exc_args).
;; ============================================================================
UES_EXC     equ 8
UES_KIND    equ 16          ; 0 = encode, 1 = decode, 2 = translate
UES_OBJ     equ 24          ; borrowed str/bytes object
UES_START   equ 32
UES_END     equ 40
UES_ENC_STR equ 48          ; owned PyStrObject* (or 0 for translate)
UES_RSN_STR equ 56          ; owned PyStrObject*
UES_BUF     equ 64          ; heap buffer pointer
UES_FRAME   equ 72          ; + 1 push = 80, 16-aligned

extern rbt_append_cstr
extern msg_append_hex2
extern msg_append_escaped_cp
global unicode_error_str
DEF_FUNC unicode_error_str, UES_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - UES_EXC], rdi
    mov qword [rbp - UES_ENC_STR], 0
    mov qword [rbp - UES_RSN_STR], 0
    mov qword [rbp - UES_BUF], 0

    mov rdi, rbx
    lea rsi, [rel exc_UnicodeDecodeError_type]
    call exc_isinstance         ; err: static type
    test eax, eax
    jnz .ues_decode
    mov rdi, rbx
    lea rsi, [rel exc_UnicodeEncodeError_type]
    call exc_isinstance         ; err: static type
    test eax, eax
    jnz .ues_encode
    mov rdi, rbx
    lea rsi, [rel exc_UnicodeTranslateError_type]
    call exc_isinstance         ; err: static type
    test eax, eax
    jz .ues_no
    mov qword [rbp - UES_KIND], 2
    jmp .ues_fetch
.ues_encode:
    mov qword [rbp - UES_KIND], 0
    jmp .ues_fetch
.ues_decode:
    mov qword [rbp - UES_KIND], 1

.ues_fetch:
    ; encoding (encode/decode only)
    cmp qword [rbp - UES_KIND], 2
    je .ues_get_obj
    mov rdi, rbx
    CSTRING rsi, "encoding"
    xor edx, edx
    call ues_get_field
    test rax, rax
    jz .ues_no
    mov rdi, rax
    call obj_str                ; err: checked below
    ERR_NULL .ues_no
    mov [rbp - UES_ENC_STR], rax

.ues_get_obj:
    ; object: slot 1 for encode/decode, slot 0 for translate
    mov rdi, rbx
    CSTRING rsi, "object"
    mov edx, 1
    cmp qword [rbp - UES_KIND], 2
    jne .ues_obj_idx_ok
    xor edx, edx
.ues_obj_idx_ok:
    call ues_get_field
    test rax, rax
    jz .ues_no
    V_TEST_PTR rax, rcx
    ja .ues_no
    mov rcx, [rax + PyObject.ob_type]
    cmp qword [rbp - UES_KIND], 1
    je .ues_chk_bytes
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .ues_no
    jmp .ues_obj_ok
.ues_chk_bytes:
    lea rdx, [rel bytes_type]
    cmp rcx, rdx
    jne .ues_no
.ues_obj_ok:
    mov [rbp - UES_OBJ], rax

    ; start: slot 2 (or 1 for translate)
    mov rdi, rbx
    CSTRING rsi, "start"
    mov edx, 2
    cmp qword [rbp - UES_KIND], 2
    jne .ues_st_idx_ok
    mov edx, 1
.ues_st_idx_ok:
    call ues_get_field
    test rax, rax
    jz .ues_no
    push rax
    sub rsp, 8
    mov rdi, rax
    call int_is_integer
    add rsp, 8
    pop rdi
    test eax, eax
    jz .ues_no
    call int_to_i64
    mov [rbp - UES_START], rax

    ; end: slot 3 (or 2 for translate)
    mov rdi, rbx
    CSTRING rsi, "end"
    mov edx, 3
    cmp qword [rbp - UES_KIND], 2
    jne .ues_en_idx_ok
    mov edx, 2
.ues_en_idx_ok:
    call ues_get_field
    test rax, rax
    jz .ues_no
    push rax
    sub rsp, 8
    mov rdi, rax
    call int_is_integer
    add rsp, 8
    pop rdi
    test eax, eax
    jz .ues_no
    call int_to_i64
    mov [rbp - UES_END], rax

    ; reason: slot 4 (or 3 for translate)
    mov rdi, rbx
    CSTRING rsi, "reason"
    mov edx, 4
    cmp qword [rbp - UES_KIND], 2
    jne .ues_rsn_idx_ok
    mov edx, 3
.ues_rsn_idx_ok:
    call ues_get_field
    test rax, rax
    jz .ues_no
    mov rdi, rax
    call obj_str                ; err: checked below
    ERR_NULL .ues_no
    mov [rbp - UES_RSN_STR], rax

    ; Allocate heap buffer: enc_len + rsn_len + 160
    mov rdi, [rax + PyStrObject.ob_size]
    add rdi, 160
    mov rax, [rbp - UES_ENC_STR]
    test rax, rax
    jz .ues_alloc
    add rdi, [rax + PyStrObject.ob_size]
.ues_alloc:
    call ap_malloc
    test rax, rax
    jz .ues_no
    mov [rbp - UES_BUF], rax
    mov rdi, rax

    ; Prefix
    cmp qword [rbp - UES_KIND], 2
    je .ues_pfx_translate
    lea rsi, [rel ues_quote]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - UES_ENC_STR]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    lea rsi, [rel ues_codec]
    call rbt_append_cstr
    mov rdi, rax
    cmp qword [rbp - UES_KIND], 1
    je .ues_verb_decode
    lea rsi, [rel ues_encode_w]
    call rbt_append_cstr
    jmp .ues_span_check
.ues_verb_decode:
    lea rsi, [rel ues_decode_w]
    call rbt_append_cstr
    jmp .ues_span_check
.ues_pfx_translate:
    lea rsi, [rel ues_translate_w]
    call rbt_append_cstr

.ues_span_check:
    ; Singular iff start >= 0 && start < obj_len && end == start + 1
    mov rcx, [rbp - UES_START]
    test rcx, rcx
    js .ues_span
    mov rdx, [rbp - UES_OBJ]
    cmp qword [rbp - UES_KIND], 1
    je .ues_len_bytes
    cmp rcx, [rdx + PyStrObject.ob_length]
    jae .ues_span
    jmp .ues_chk_one
.ues_len_bytes:
    cmp rcx, [rdx + PyBytesObject.ob_size]
    jae .ues_span
.ues_chk_one:
    inc rcx
    cmp rcx, [rbp - UES_END]
    jne .ues_span

    ; Singular: "byte 0xNN " or "character 'X' "
    mov rdi, rax
    cmp qword [rbp - UES_KIND], 1
    jne .ues_one_char
    lea rsi, [rel ues_byte]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - UES_OBJ]
    mov rcx, [rbp - UES_START]
    movzx esi, byte [rsi + PyBytesObject.data + rcx]
    call msg_append_hex2
    jmp .ues_position
.ues_one_char:
    lea rsi, [rel ues_char]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - UES_OBJ]
    mov rdx, [rbp - UES_START]
    call msg_append_escaped_cp
    jmp .ues_position

.ues_span:
    mov rdi, rax
    cmp qword [rbp - UES_KIND], 1
    je .ues_span_bytes
    lea rsi, [rel ues_chars_pl]
    jmp .ues_span_emit
.ues_span_bytes:
    lea rsi, [rel ues_bytes_pl]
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
    mov rsi, [rbp - UES_RSN_STR]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr

    mov rdi, [rbp - UES_BUF]
    call str_from_cstr
    push rax
    sub rsp, 8
    mov rdi, [rbp - UES_BUF]
    call ap_free
    mov rdi, [rbp - UES_ENC_STR]
    test rdi, rdi
    jz .ues_done_rsn
    call obj_decref
.ues_done_rsn:
    mov rdi, [rbp - UES_RSN_STR]
    call obj_decref
    add rsp, 8
    pop rax
    pop rbx
    leave
    ret

.ues_no:
    mov rdi, [rbp - UES_BUF]
    test rdi, rdi
    jz .ues_no_enc
    call ap_free
.ues_no_enc:
    mov rdi, [rbp - UES_ENC_STR]
    test rdi, rdi
    jz .ues_no_rsn
    call obj_decref
.ues_no_rsn:
    mov rdi, [rbp - UES_RSN_STR]
    test rdi, rdi
    jz .ues_ret0
    call obj_decref
.ues_ret0:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC unicode_error_str

;; ============================================================================
;; exc_reduce_state(rdi = an exception) -> rax = what a pickle keeps besides its
;;   arguments, a dict that the caller owns; 0 for nothing, or when it raised
;; Fails: 0
;;
;; AttributeError's has the arguments too, and leaves `obj` out, which is often
;; something no pickle could hold (GH-103352).
;; ============================================================================
ERS_SELF  equ 8
ERS_DICT  equ 16
ERS_KEY   equ 24
ERS_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC exc_reduce_state, ERS_FRAME
    mov [rbp - ERS_SELF], rdi
    lea rsi, [rel exc_AttributeError_type]
    call exc_isinstance         ; err: static type
    mov rdi, [rbp - ERS_SELF]
    mov rdi, [rdi + PyExceptionObject.exc_dict]
    test eax, eax
    jnz .attribute_error
    xor eax, eax
    test rdi, rdi
    jz .out
    cmp qword [rdi + PyDictObject.ob_size], 0
    je .out
    mov rax, rdi
    INCREF rax
.out:
    leave
    ret

.attribute_error:
    test rdi, rdi
    jz .fresh
    call dict_copy_shallow
    ERR_NULL .out
    jmp .have_copy
.fresh:
    call dict_new
.have_copy:
    mov [rbp - ERS_DICT], rax
    CSTRING rdi, "obj"
    call str_from_cstr_heap
    mov [rbp - ERS_KEY], rax
    mov rdi, [rbp - ERS_DICT]
    mov rsi, rax
    call dict_del_opt           ; err: a str key; -1 is that it was not there
    mov rdi, [rbp - ERS_KEY]
    call obj_decref
    mov rdx, [rbp - ERS_SELF]
    mov rdx, [rdx + PyExceptionObject.exc_args]
    test rdx, rdx
    jz .no_args
    CSTRING rdi, "args"
    call str_from_cstr_heap
    mov [rbp - ERS_KEY], rax
    mov rdi, [rbp - ERS_DICT]
    mov rsi, rax
    mov rdx, [rbp - ERS_SELF]
    mov rdx, [rdx + PyExceptionObject.exc_args]
    call dict_set_str
    mov rdi, [rbp - ERS_KEY]
    call obj_decref
.no_args:
    mov rax, [rbp - ERS_DICT]
    leave
    ret
END_FUNC exc_reduce_state

;; ============================================================================
;; attribute_error_getstate(rdi = args, rsi = nargs) -> rax = the state, or 0
;; Fails: 0
;; ============================================================================
DEF_FUNC attribute_error_getstate
    mov rdi, [rdi]
    leave
    jmp exc_reduce_state
END_FUNC attribute_error_getstate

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
    mov rbx, [rdi + ARG1]
    LOAD_NONE rcx
    cmp rbx, rcx
    je .ess_none
    V_TEST_PTR rbx, rax
    ja .ess_not_dict
    mov rax, [rbx + PyObject.ob_type]
    extern dict_type
    REQUIRE_DICT_TYPE rax, rcx, .ess_not_dict
    ; Snapshot entries into a dict copy so setattr cannot mutate the table under us.
    mov rdi, rbx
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
;; evca_is_str(rdi = Value) -> eax 1 if str or str subclass, else 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL evca_is_str
    V_TEST_PTR rdi, rax
    ja .eis_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .eis_yes
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .eis_yes
.eis_no:
    xor eax, eax
    ret
.eis_yes:
    mov eax, 1
    ret
END_FUNC evca_is_str

;; ============================================================================
;; exc_validate_ctor_args(rdi = PyTypeObject*, rsi = args, rdx = nargs)
;;   -> rax = 0 (ok), -1 (an exception pending), or an owned object to replace
;;      args[1]: the bytes of UnicodeDecodeError(encoding, bytearray, ...), or
;;      the tuple of SyntaxError(msg, iterable)
;; Fails: -1
;; ============================================================================
EVCA_TYPE  equ 8
EVCA_ARGS  equ 16
EVCA_NARGS equ 24
EVCA_OWNED equ 32           ; a tuple made of args[1], or 0
EVCA_FRAME equ 40           ; + 1 push = 48, 16-aligned
global exc_validate_ctor_args
DEF_FUNC exc_validate_ctor_args, EVCA_FRAME
    push rbx
    mov [rbp - EVCA_TYPE], rdi
    mov [rbp - EVCA_ARGS], rsi
    mov [rbp - EVCA_NARGS], rdx
    mov qword [rbp - EVCA_OWNED], 0

    cmp rdx, 2
    jne .evca_chk_uni
    lea rsi, [rel exc_SyntaxError_type]
    call type_is_subtype
    test eax, eax
    jz .evca_chk_uni
    mov rax, [rbp - EVCA_ARGS]
    mov rbx, [rax + ARG1]                  ; args[1] = info sequence
    V_TEST_PTR rbx, rcx
    ja .evca_to_tuple
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    je .evca_chk_len
    extern list_type
    IS_TYPE rax, list_type
    je .evca_chk_len
.evca_to_tuple:
    ; Any other iterable: the location attributes are read back out of args,
    ; so the tuple made of it has to stay there.
    mov rdi, rbx
    extern tuple_from_iterable
    call tuple_from_iterable
    ERR_NULL .evca_err
    mov rbx, rax
    mov [rbp - EVCA_OWNED], rax
.evca_chk_len:
    ; PyTupleObject and PyListObject both have ob_size at +24.
    mov rsi, [rbx + PyTupleObject.ob_size]
    cmp rsi, 4
    je .evca_loc_ok
    cmp rsi, 6
    je .evca_loc_ok
    cmp rsi, 5
    je .evca_need_end_off
    CSTRING rdi, "function takes at least 4 arguments ("
    jb .evca_loc_count
    CSTRING rdi, "function takes at most 6 arguments ("
.evca_loc_count:
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
    jmp .evca_loc_err
.evca_loc_ok:
    mov rax, [rbp - EVCA_OWNED]
    pop rbx
    leave
    ret
.evca_need_end_off:
    SET_EXC exc_TypeError_type, "end_offset must be provided when end_lineno is provided"
.evca_loc_err:
    mov rdi, [rbp - EVCA_OWNED]
    test rdi, rdi
    jz .evca_err
    call obj_decref
.evca_err:
    mov rax, -1
    pop rbx
    leave
    ret

.evca_chk_uni:
    ; Check UnicodeEncodeError / UnicodeDecodeError / UnicodeTranslateError.
    mov rdi, [rbp - EVCA_TYPE]
    lea rsi, [rel exc_UnicodeDecodeError_type]
    call type_is_subtype
    test eax, eax
    jnz .evca_ude
    mov rdi, [rbp - EVCA_TYPE]
    lea rsi, [rel exc_UnicodeEncodeError_type]
    call type_is_subtype
    test eax, eax
    jnz .evca_uee
    mov rdi, [rbp - EVCA_TYPE]
    lea rsi, [rel exc_UnicodeTranslateError_type]
    call type_is_subtype
    test eax, eax
    jnz .evca_ute
    jmp .evca_ok

.evca_uee:
    mov rdi, [rbp - EVCA_TYPE]
    extern exc_user_init
    call exc_user_init
    test rax, rax
    jz .evca_uee_chk
    mov rdi, rax
    call obj_decref
    jmp .evca_ok
.evca_uee_chk:
    cmp qword [rbp - EVCA_NARGS], 5
    jne .evca_uni_arity
    mov rbx, [rbp - EVCA_ARGS]
    mov rdi, [rbx]
    call evca_is_str
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG1]
    call evca_is_str
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG2]
    call int_is_integer
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG3]
    call int_is_integer
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG4]
    call evca_is_str
    test eax, eax
    jz .evca_uni_type
    jmp .evca_ok

.evca_ute:
    mov rdi, [rbp - EVCA_TYPE]
    call exc_user_init
    test rax, rax
    jz .evca_ute_chk
    mov rdi, rax
    call obj_decref
    jmp .evca_ok
.evca_ute_chk:
    cmp qword [rbp - EVCA_NARGS], 4
    jne .evca_uni_arity
    mov rbx, [rbp - EVCA_ARGS]
    mov rdi, [rbx]
    call evca_is_str
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG1]
    call int_is_integer
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG2]
    call int_is_integer
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG3]
    call evca_is_str
    test eax, eax
    jz .evca_uni_type
    jmp .evca_ok

.evca_ude:
    mov rdi, [rbp - EVCA_TYPE]
    call exc_user_init
    test rax, rax
    jz .evca_ude_chk
    mov rdi, rax
    call obj_decref
    jmp .evca_ok
.evca_ude_chk:
    cmp qword [rbp - EVCA_NARGS], 5
    jne .evca_uni_arity
    mov rbx, [rbp - EVCA_ARGS]
    mov rdi, [rbx]
    call evca_is_str
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG2]
    call int_is_integer
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG3]
    call int_is_integer
    test eax, eax
    jz .evca_uni_type
    mov rdi, [rbx + ARG4]
    call evca_is_str
    test eax, eax
    jz .evca_uni_type
    mov rbx, [rbx + ARG1]                  ; args[1] = object
    V_TEST_PTR rbx, rcx
    ja .evca_ude_bad
    mov rax, [rbx + PyObject.ob_type]
    extern bytes_like_ptr_len, bytes_from_data
    IS_TYPE rax, bytes_type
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
.evca_uni_arity:
    SET_EXC exc_TypeError_type, "function takes exactly 5 arguments"
    jmp .evca_err
.evca_uni_type:
    SET_EXC exc_TypeError_type, "invalid argument type for UnicodeError"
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
    lea rax, [rdi + ARG1]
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
    RET_NULL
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
ues_translate_w: db "can't translate ", 0
ues_byte:     db "byte 0x", 0
ues_char:     db "character ", 0
ues_bytes_pl: db "bytes", 0
ues_chars_pl: db "characters", 0
ues_in_pos:   db " in position ", 0
ues_dash:     db "-", 0
ues_colon:    db ": ", 0
