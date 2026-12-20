; objerr.asm - the arity and receiver error messages.
;
; Composes arity, receiver, and AttributeError messages into stack buffers and
; records the exception, reporting the actual argument count and receiver type
; (matching CPython).
;
; Every one RETURNS: set_<name> composes the message, records the exception
; and answers 0.  The handful an opcode handler raises with have a jumping
; twin, raise_<name>, in src/opcodes/raise.asm -- nothing here jumps.
;
; The remaining set_* helpers stay in object.asm: they are interleaved with
; value_type, dunder_require_self and the msg_append_* primitives they are
; built on, and cutting between them would mean moving those too.

%include "macros.inc"
%include "object.inc"
%include "clinic.inc"
%include "builtindoc.inc"

; --- the message primitives, which stay in object.asm ---
extern msg_append_i64
extern rbt_append_cstr
extern rbt_typename

; --- what the messages describe ---
extern value_type
extern type_is_subtype
extern builtin_arity_of
extern str_data_cmp

; --- recording ---
extern set_exception
extern exc_TypeError_type
extern exc_ValueError_type

section .text


;; ============================================================================
;; set_type_error_counted(rdi = the text before the number, rsi = the count,
;;                          rdx = the text after it, or 0)
;;   -> rax = 0, always, with the exception pending:
;;      the composed message, as a TypeError
;;
;; "str() takes at most 3 arguments (4 given)".  CPython reports the count in
;; every arity message and this tree reported it in almost none, so a caller
;; was told the rule but not what it had actually passed.
;; ============================================================================
global set_type_error_counted
DEF_FUNC set_type_error_counted
    mov r8, rdx                     ; tail (or 0)
    mov rcx, rsi                    ; count
    mov rdx, rdi                    ; prefix
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s%d%s"
    extern exc_format
    call exc_format
    leave
    ret
END_FUNC set_type_error_counted

;; set_value_error_counted(rdi = prefix, rsi = count, rdx = tail or 0) -> 0
global set_value_error_counted
DEF_FUNC set_value_error_counted
    mov r8, rdx                     ; tail (or 0)
    mov rcx, rsi                    ; count
    mov rdx, rdi                    ; prefix
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "%s%d%s"
    call exc_format
    leave
    ret
END_FUNC set_value_error_counted

;; set_typed_message(rdi = Value, rsi = prefix, rdx = suffix or 0) -> 0
global set_typed_message
DEF_FUNC set_typed_message
    mov r8, rdx                     ; suffix (or 0)
    mov rcx, rdi                    ; Value
    mov rdx, rsi                    ; prefix
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s%T%s"
    call exc_format
    leave
    ret
END_FUNC set_typed_message

;; ============================================================================
;; set_final_base(rdi = the type) -> rax = 0, always, with the TypeError pending
;;
;; "type 'bool' is not an acceptable base type", for a type CPython gives no
;; Py_TPFLAGS_BASETYPE.
;; ============================================================================
DEF_FUNC set_final_base
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "type '%N' is not an acceptable base type"
    call exc_format
    RET_NULL
    leave
    ret
END_FUNC set_final_base

;; ============================================================================
;; set_descriptor_receiver(rdi = the PyBuiltinObject, rsi = the receiver
;;                         Value, edx = 1 when it was to be bound to it, 0
;;                         when it was called with it)
;;   -> rax = 0, always, with the TypeError pending
;;
;; CPython has two wordings for a call, and which one you get says what kind of
;; descriptor you reached:
;;   descriptor 'append' for 'list' objects doesn't apply to a 'tuple' object
;;   descriptor '__neg__' requires a 'int' object but received a 'float'
;; The first is a method descriptor, the second a slot wrapper.  func_kind
;; already records which, for the repr; this is the second reader of it.
;; ============================================================================
RDR_DESC  equ 8
RDR_RECV  equ 16
RDR_BIND  equ 24
RDR_BUF   equ 240
RDR_FRAME equ 240           ; + 0 pushes = 240, 16-aligned
global set_descriptor_receiver
DEF_FUNC set_descriptor_receiver, RDR_FRAME
    mov [rbp - RDR_DESC], rdi
    mov [rbp - RDR_RECV], rsi
    mov [rbp - RDR_BIND], rdx
    lea rdi, [rbp - RDR_BUF]
    CSTRING rsi, "descriptor '"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RDR_DESC]
    mov rsi, [rsi + PyBuiltinObject.func_name]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax

    cmp dword [rbp - RDR_BIND], 0
    jne .rdr_method             ; binding has the one wording for both
    mov rcx, [rbp - RDR_DESC]
    cmp qword [rcx + PyBuiltinObject.func_kind], BUILTIN_KIND_WRAPPER
    je .rdr_wrapper
.rdr_method:

    CSTRING rsi, "' for '"
    call rbt_append_cstr
    mov rdi, rax
    call .rdr_owner_name
    mov rdi, rax
    CSTRING rsi, "' objects doesn't apply to a '"
    call rbt_append_cstr
    mov rdi, rax
    call .rdr_recv_name
    mov rdi, rax
    CSTRING rsi, "' object"
    call rbt_append_cstr
    jmp .rdr_raise

.rdr_wrapper:
    CSTRING rsi, "' requires a '"
    call rbt_append_cstr
    mov rdi, rax
    call .rdr_owner_name
    mov rdi, rax
    CSTRING rsi, "' object but received a '"
    call rbt_append_cstr
    mov rdi, rax
    call .rdr_recv_name
    mov rdi, rax
    CSTRING rsi, "'"
    call rbt_append_cstr

.rdr_raise:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RDR_BUF]
    call set_exception
    leave
    ret

;; The two names, appended at the cursor in rdi.
.rdr_owner_name:
    mov rcx, [rbp - RDR_DESC]
    mov rcx, [rcx + PyBuiltinObject.func_owner]
    mov rsi, [rcx + PyTypeObject.tp_name]
    jmp rbt_append_cstr
.rdr_recv_name:
    push rdi
    mov rdi, [rbp - RDR_RECV]
    call value_type
    test rax, rax
    jz .rdr_recv_unknown
    mov rsi, [rax + PyTypeObject.tp_name]
    jmp .rdr_recv_go
.rdr_recv_unknown:
    CSTRING rsi, "object"
.rdr_recv_go:
    pop rdi
    jmp rbt_append_cstr
END_FUNC set_descriptor_receiver

;; ============================================================================
;; set_missing_receiver(rdi = the PyBuiltinObject)
;;   -> rax = 0, always, with the TypeError pending
;;
;; A method descriptor or a slot wrapper reached UNBOUND and called with no
;; arguments at all.  There is no receiver to check, so raise_descriptor_
;; receiver above cannot word it; CPython has a separate pair for this, and
;; the same split by kind:
;;   unbound method generator.close() needs an argument
;;   descriptor '__get__' of 'classmethod' object needs an argument
;;
;; The shape reaching here is `type(g()).close(*())` -- an unbound method and
;; an empty argument sequence.  It cannot arrive through a bound method,
;; which always prepends its receiver, which is why tests/arity_probe.sh
;; could not see it: the probe calls every method through an instance, so
;; nargs is never 0 there.
;; ============================================================================
RMR_DESC  equ 8
RMR_BUF   equ 240
RMR_FRAME equ 240           ; + 0 pushes = 240, 16-aligned
global set_missing_receiver
DEF_FUNC set_missing_receiver, RMR_FRAME
    mov [rbp - RMR_DESC], rdi
    lea rdi, [rbp - RMR_BUF]
    mov rcx, [rbp - RMR_DESC]
    cmp qword [rcx + PyBuiltinObject.func_kind], BUILTIN_KIND_WRAPPER
    je .rmr_wrapper

    ; unbound method <owner>.<name>() needs an argument
    CSTRING rsi, "unbound method "
    call rbt_append_cstr
    push rax
    push rax
    mov rcx, [rbp - RMR_DESC]
    mov rdi, [rcx + PyBuiltinObject.func_owner]
    extern type_short_name
    call type_short_name
    mov rsi, rax
    pop rdi
    pop rdi
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "."
    call rbt_append_cstr
    mov rdi, rax
    call .rmr_func_name
    mov rdi, rax
    CSTRING rsi, "() needs an argument"
    call rbt_append_cstr
    jmp .rmr_raise

.rmr_wrapper:
    ; descriptor '<name>' of '<owner>' object needs an argument
    CSTRING rsi, "descriptor '"
    call rbt_append_cstr
    mov rdi, rax
    call .rmr_func_name
    mov rdi, rax
    CSTRING rsi, "' of '"
    call rbt_append_cstr
    mov rdi, rax
    call .rmr_owner_name
    mov rdi, rax
    CSTRING rsi, "' object needs an argument"
    call rbt_append_cstr

.rmr_raise:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RMR_BUF]
    call set_exception
    leave
    ret

.rmr_owner_name:
    mov rcx, [rbp - RMR_DESC]
    mov rcx, [rcx + PyBuiltinObject.func_owner]
    mov rsi, [rcx + PyTypeObject.tp_name]
    jmp rbt_append_cstr
.rmr_func_name:
    mov rcx, [rbp - RMR_DESC]
    mov rsi, [rcx + PyBuiltinObject.func_name]
    lea rsi, [rsi + PyStrObject.data]
    jmp rbt_append_cstr
END_FUNC set_missing_receiver

;; ============================================================================
;; set_wrapper_arity(rdi = the number of arguments wanted, not counting
;;                     self; rsi = the number given, likewise)
;;   -> rax = 0, always, with the exception pending:
;;      the message, as a TypeError
;;
;; "expected 0 arguments, got 1" -- CPython's wording for a slot wrapper.
;; Every one of these said "expected exactly one argument", which is neither
;; the count nor, for the nullary ones, even the right number.
;; ============================================================================
RWA_WANT  equ 8
RWA_GOT   equ 16
RWA_BUF   equ 192
RWA_FRAME equ 192           ; + 0 pushes = 192, 16-aligned
global set_wrapper_arity
DEF_FUNC set_wrapper_arity, RWA_FRAME
    mov [rbp - RWA_WANT], rdi
    mov [rbp - RWA_GOT], rsi
    lea rdi, [rbp - RWA_BUF]
    ; CPython has two helpers here and they differ by one space.  Most
    ; wrappers use check_num_args -- "expected 1 argument, got 0" -- while
    ; the __setitem__/__delitem__ shape goes through PyArg_UnpackTuple with
    ; an EMPTY function name, and that format leaves the gap where the name
    ; would have been.
    test edx, edx
    jz .rwa_no_gap
    CSTRING rsi, " expected "
    jmp .rwa_opened
.rwa_no_gap:
    CSTRING rsi, "expected "
.rwa_opened:
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RWA_WANT]
    call msg_append_i64
    mov rdi, rax
    cmp qword [rbp - RWA_WANT], 1
    je .rwa_singular
    CSTRING rsi, " arguments, got "
    jmp .rwa_join
.rwa_singular:
    CSTRING rsi, " argument, got "
.rwa_join:
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RWA_GOT]
    call msg_append_i64
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RWA_BUF]
    call set_exception
    leave
    ret
END_FUNC set_wrapper_arity

;; ============================================================================
;; msg_append_owner(rdi = a message cursor, rsi = the PyBuiltinObject)
;;   -> rax = the cursor, past what goes before the function's name
;;
;; "dict." for a method, "_struct." for a module's function, nothing for one
;; of the builtins module's.  A bound method goes by its receiver's type, which
;; may be a subclass of the one it was found on.
;; ============================================================================
MAO_CUR   equ 8
MAO_FUNC  equ 16
MAO_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL msg_append_owner, MAO_FRAME
    mov [rbp - MAO_CUR], rdi
    mov [rbp - MAO_FUNC], rsi
    mov rax, [rsi + PyBuiltinObject.func_owner]
    test rax, rax
    jz .module
    cmp qword [rsi + PyBuiltinObject.func_self], 0
    je .have_type
    mov rdi, [rsi + PyBuiltinObject.func_self]
    mov rax, rdi                ; a class method's receiver is the type
    cmp qword [rsi + PyBuiltinObject.func_kind], BUILTIN_KIND_ON_TYPE
    je .have_type
    call value_type
.have_type:
    mov rsi, [rax + PyTypeObject.tp_name]
    extern arp_short_name
    call arp_short_name         ; "collections.deque" is just "deque" here
.append:
    mov rdi, [rbp - MAO_CUR]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "."
    call rbt_append_cstr
    leave
    ret
.module:
    mov rsi, [rsi + PyBuiltinObject.func_module]
    test rsi, rsi
    jz .nothing
    lea rsi, [rsi + PyStrObject.data]
    cmp dword [rsi], 'buil'
    jne .append
.nothing:
    mov rax, [rbp - MAO_CUR]
    leave
    ret
END_FUNC msg_append_owner

;; ============================================================================
;; set_builtin_arity(rdi = the PyBuiltinObject, rsi = the count given,
;;                     rdx = the count wanted, ecx = 0 too few / 1 too many,
;;                     r8 = how many keywords were given as well)
;;   -- neither count includes self
;;   -> rax = 0, always, with the exception pending:
;;      the message, as a TypeError
;;
;; CPython's shapes go by how the function parses its arguments, which the
;; table behind builtin_arity_of has for those that are CPython's too:
;;   cbreak expected at most 1 argument, got 2
;;   split() takes at most 2 arguments (3 given)
;;   unpack expected 2 arguments, got 3
;; For the rest, by whether the method takes a fixed number:
;;   list.append() takes exactly one argument (2 given)
;;   str.upper() takes no arguments (1 given)
;;   hex() takes at most 2 arguments (3 given)
;;   endswith() takes at least 1 argument (0 given)
;;   expected 0 arguments, got 1            <- a slot wrapper
;;
;; A method with a range says "at most" when it was given too many and "at
;; least" when too few; reading the direction off min != max alone reported
;; "at most 1 arguments (0 given)", which is both wrong and self-contradictory.
;; ============================================================================
RBA_DESC  equ 8
RBA_GOT   equ 16
RBA_WANT  equ 24
RBA_OVER  equ 32            ; 1 = too many, 0 = too few
RBA_BUF   equ 240
RBA_TMP   equ 248           ; a temporary held across a call
RBA_NKW   equ 256
RBA_ARITY equ 264           ; what builtin_arity_of answered
RBA_CLS   equ 272           ; the class a class method was called on, or 0
RBA_FRAME equ 272           ; + 0 pushes = 272, 16-aligned
global set_builtin_arity
DEF_FUNC set_builtin_arity, RBA_FRAME
    mov [rbp - RBA_DESC], rdi
    mov [rbp - RBA_GOT], rsi
    mov [rbp - RBA_WANT], rdx
    mov [rbp - RBA_OVER], rcx
    mov [rbp - RBA_NKW], r8
    mov [rbp - RBA_CLS], r9

    ; A slot wrapper has its own wording, and never names itself.
    cmp qword [rdi + PyBuiltinObject.func_kind], BUILTIN_KIND_WRAPPER
    jne .rba_method
    ; ...except that the two-argument item wrappers go through CPython's
    ; OTHER helper, whose format leaves a gap for the name it was given
    ; empty.  __setitem__ and __delitem__ are the pair.
    mov rsi, [rdi + PyBuiltinObject.func_name]
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__setitem__"
    mov [rbp - RBA_TMP], rdx
    call str_data_cmp
    mov rdx, [rbp - RBA_TMP]
    test eax, eax
    jz .rba_wrapper_gap
    mov rcx, [rbp - RBA_DESC]
    mov rsi, [rcx + PyBuiltinObject.func_name]
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "__delitem__"
    mov [rbp - RBA_TMP], rdx
    call str_data_cmp
    mov rdx, [rbp - RBA_TMP]
    test eax, eax
    jz .rba_wrapper_gap
    xor edx, edx
    jmp .rba_wrapper
.rba_wrapper_gap:
    mov edx, 1
.rba_wrapper:
    mov rdi, [rbp - RBA_WANT]
    mov rsi, [rbp - RBA_GOT]
    leave
    jmp set_wrapper_arity

.rba_method:
    mov rdi, [rbp - RBA_DESC]
    call builtin_arity_of
    mov [rbp - RBA_ARITY], rax
    cmp qword [rbp - RBA_OVER], 0
    jne .rba_style
    mov rcx, rax
    shr rcx, BAR_MIN_SHIFT + 8
    movzx ecx, cl
    CSTRING rsi, "%s() takes at least %d positional argument%s (%d given)"
    cmp ecx, BAR_AT_LEAST_POS
    je .rba_positional
    CSTRING rsi, "%s() takes exactly %d positional argument%s (%d given)"
    cmp ecx, BAR_EXACTLY_POS
    je .rba_positional
.rba_style:
    mov ecx, eax
    and ecx, BAR_STYLE
    shr rax, BAR_LIMIT_SHIFT
    and eax, 0xffffff
    cmp ecx, BAR_EXPECTED
    je .rba_expected
    cmp ecx, BAR_AT_MOST
    je .rba_at_most
    cmp ecx, BAR_EXPECTED_N
    je .rba_expected_n
    cmp ecx, BAR_EXACTLY
    je .rba_exactly

    lea rdi, [rbp - RBA_BUF]
    mov rcx, [rbp - RBA_DESC]
    cmp qword [rcx + PyBuiltinObject.func_owner], 0
    je .rba_module
    ; str slice-search methods (find, rfind, index, rindex, count, startswith,
    ; endswith) omit the "str." prefix in CPython's arity TypeErrors.
    CMP_SYM qword [rcx + PyBuiltinObject.func_owner], str_type
    jne .rba_with_owner
    cmp qword [rcx + PyBuiltinObject.min_args], 2
    jne .rba_with_owner
    cmp qword [rcx + PyBuiltinObject.max_args], 4
    je .rba_bare_name
    jmp .rba_with_owner
.rba_module:
    ; A module's function of no arguments, or of exactly one, goes by its
    ; module's name too: "_csv.list_dialects() takes no arguments (1 given)".
    mov rax, [rcx + PyBuiltinObject.min_args]
    cmp rax, [rcx + PyBuiltinObject.max_args]
    jne .rba_bare_name
    cmp rax, 1
    ja .rba_bare_name
.rba_with_owner:
    mov rax, [rbp - RBA_CLS]
    test rax, rax
    jnz .rba_class_method
    mov rsi, rcx
    call msg_append_owner
    mov rdi, rax
.rba_bare_name:
    mov rcx, [rbp - RBA_DESC]
    mov rsi, [rcx + PyBuiltinObject.func_name]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
.rba_named:

    ; A fixed arity names the number; a range says "at most".
    ; Decode negative max_args <= -2 as (-raw) - 2 (kwargs-enabled bounded max).
    mov rcx, [rbp - RBA_DESC]
    mov rax, [rcx + PyBuiltinObject.min_args]
    mov rdx, [rcx + PyBuiltinObject.max_args]
    cmp rdx, -2
    jg .rba_max_raw
    neg rdx
    sub rdx, 2
.rba_max_raw:
    cmp rax, rdx
    jne .rba_range
    cmp qword [rbp - RBA_WANT], 0
    je .rba_none
    cmp qword [rbp - RBA_WANT], 1
    je .rba_one
    CSTRING rsi, "() takes exactly "
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RBA_WANT]
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, " arguments ("
    jmp .rba_tail
.rba_one:
    CSTRING rsi, "() takes exactly one argument ("
    jmp .rba_tail
.rba_none:
    CSTRING rsi, "() takes no arguments ("
    jmp .rba_tail
.rba_range:
    cmp qword [rbp - RBA_OVER], 0
    jne .rba_range_over
    CSTRING rsi, "() takes at least "
    jmp .rba_range_count
.rba_range_over:
    CSTRING rsi, "() takes at most "
.rba_range_count:
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RBA_WANT]
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, " arguments ("
    cmp qword [rbp - RBA_WANT], 1
    jne .rba_tail
    CSTRING rsi, " argument ("
.rba_tail:
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RBA_GOT]
    call msg_append_i64
    mov rdi, rax
    CSTRING rsi, " given)"
    call rbt_append_cstr
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RBA_BUF]
    call set_exception
    leave
    ret

.rba_class_method:
    mov rsi, [rcx + PyBuiltinObject.func_name]
    mov rdi, rax
    extern receiver_qualname
    call receiver_qualname
    ERR_NULL .rba_out
    mov [rbp - RBA_CLS], rax
    lea rdi, [rbp - RBA_BUF]
    lea rsi, [rax + PyStrObject.data]
    cmp qword [rax + PyStrObject.ob_size], 128
    jb .rba_class_fits
    CSTRING rsi, "?"
.rba_class_fits:
    call rbt_append_cstr
    xchg rax, [rbp - RBA_CLS]
    mov rdi, rax
    call obj_decref
    mov rdi, [rbp - RBA_CLS]
    jmp .rba_named
.rba_out:
    leave
    ret

.rba_expected:
    CSTRING rsi, "%s expected at most %d argument%s, got %d"
    cmp qword [rbp - RBA_OVER], 0
    jne .rba_compose
    CSTRING rsi, "%s expected at least %d argument%s, got %d"
    mov rax, [rbp - RBA_WANT]
    jmp .rba_compose
.rba_expected_n:
    CSTRING rsi, "%s expected %d argument%s, got %d"
    jmp .rba_compose
.rba_exactly:
    CSTRING rsi, "%s() takes exactly %d argument%s (%d given)"
    test byte [rbp - RBA_ARITY], BAR_UNNAMED
    jz .rba_compose
    CSTRING rsi, "%s takes exactly %d argument%s (%d given)"
    jmp .rba_compose
.rba_at_most:
    mov rcx, [rbp - RBA_NKW]
    add [rbp - RBA_GOT], rcx    ; it counts the keywords too
    CSTRING rsi, "%s() takes at most %d argument%s (%d given)"
    cmp qword [rbp - RBA_OVER], 0
    jne .rba_at_most_named
    CSTRING rsi, "%s() takes at least %d argument%s (%d given)"
    mov rax, [rbp - RBA_WANT]
.rba_at_most_named:
    test byte [rbp - RBA_ARITY], BAR_UNNAMED
    jz .rba_compose
    CSTRING rsi, "%s takes at most %d argument%s (%d given)"
    cmp qword [rbp - RBA_OVER], 0
    jne .rba_compose
    CSTRING rsi, "%s takes at least %d argument%s (%d given)"
.rba_positional:
    mov rax, [rbp - RBA_WANT]
.rba_compose:
    ; rsi = the format, rax = the count in it
    CSTRING rdx, "function"
    test byte [rbp - RBA_ARITY], BAR_UNNAMED
    jnz .rba_subject
    mov rdx, [rbp - RBA_DESC]
    mov rdx, [rdx + PyBuiltinObject.func_name]
    add rdx, PyStrObject.data
.rba_subject:
    mov rcx, rax
    CSTRING r8, "s"
    cmp rax, 1
    jne .rba_plural
    CSTRING r8, ""
.rba_plural:
    mov r9, [rbp - RBA_GOT]
    lea rdi, [rel exc_TypeError_type]
    call exc_format
    leave
    ret
END_FUNC set_builtin_arity

;; ============================================================================
;; set_builtin_no_kwargs(rdi = PyBuiltinObject*, esi = 1 if it was called
;;   bound to its object) -> rax = 0
;;
;; Clears kw_names_pending and raises TypeError matching CPython 3.12:
;;   wrapper <name>() takes no keyword arguments    (BUILTIN_KIND_WRAPPER)
;;   <owner>.<name>() takes no keyword arguments    (method descriptor / bound)
;;   <name>() takes no keyword arguments            (plain builtin function)
;; ============================================================================
RNK_DESC  equ 8
RNK_BUF   equ 240
RNK_CUR   equ 248
RNK_BOUND equ 256
RNK_FRAME equ 256           ; + 0 pushes = 256, 16-aligned
global set_builtin_no_kwargs
DEF_FUNC set_builtin_no_kwargs, RNK_FRAME
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - RNK_DESC], rdi
    lea rdi, [rbp - RNK_BUF]
    mov rcx, [rbp - RNK_DESC]
    cmp qword [rcx + PyBuiltinObject.func_kind], BUILTIN_KIND_WRAPPER
    jne .rnk_not_wrapper
    CSTRING rsi, "wrapper "
    call rbt_append_cstr
    mov rdi, rax
    jmp .rnk_bare_name
.rnk_not_wrapper:
    mov [rbp - RNK_CUR], rdi
    mov rdi, rcx
    mov [rbp - RNK_BOUND], esi
    call builtin_arity_of
    mov rdi, [rbp - RNK_CUR]
    mov rsi, [rbp - RNK_DESC]
    cmp qword [rsi + PyBuiltinObject.func_owner], 0
    je .rnk_may_be_bare
    cmp dword [rbp - RNK_BOUND], 0
    je .rnk_owner               ; a descriptor always says whose it is
.rnk_may_be_bare:
    test eax, BAR_BARE
    jnz .rnk_bare_name
.rnk_owner:
    call msg_append_owner
    mov rdi, rax
.rnk_bare_name:
    mov rcx, [rbp - RNK_DESC]
    mov rsi, [rcx + PyBuiltinObject.func_name]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "() takes no keyword arguments"
    call rbt_append_cstr
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RNK_BUF]
    call set_exception
    leave
    ret
END_FUNC set_builtin_no_kwargs

;; ============================================================================
;; set_new_bad_class(rdi = the type whose __new__ this is, rsi = the class
;;                   argument as a Value, edx = 0 no argument / 1 not a type
;;                   / 2 not a subtype / 3 not safe)
;;   -> rax = 0, always, with the composed TypeError pending
;;
;; The three ways `T.__new__(cls, ...)` can be called wrongly, worded as
;; CPython words them:
;;   list.__new__(): not enough arguments
;;   list.__new__(X): X is not a type object (int)
;;   list.__new__(dict): dict is not a subtype of list
;;   int.__new__(bool) is not safe, use bool.__new__()
;;
;; The first name is the type the __new__ was found on, not the argument's:
;; that is what says which constructor was reached, and it is the whole point
;; of the message.  `X` is CPython's literal placeholder, not the argument.
;; ============================================================================
RNB_OWNER equ 8
RNB_ARG   equ 16
RNB_WHY   equ 24
RNB_BUF   equ 400
RNB_FRAME equ 400           ; + 0 pushes = 400, 16-aligned
global set_new_bad_class
DEF_FUNC set_new_bad_class, RNB_FRAME
    mov [rbp - RNB_OWNER], rdi
    mov [rbp - RNB_ARG], rsi
    mov [rbp - RNB_WHY], rdx

    lea rdi, [rbp - RNB_BUF]
    call .rnb_owner_name
    mov rdi, rax

    cmp qword [rbp - RNB_WHY], 0
    je .rnb_no_arg
    cmp qword [rbp - RNB_WHY], 1
    je .rnb_not_type
    cmp qword [rbp - RNB_WHY], 3
    je .rnb_not_safe

    ; "T.__new__(cls): cls is not a subtype of T"
    CSTRING rsi, ".__new__("
    call rbt_append_cstr
    mov rdi, rax
    call .rnb_arg_name
    mov rdi, rax
    CSTRING rsi, "): "
    call rbt_append_cstr
    mov rdi, rax
    call .rnb_arg_name
    mov rdi, rax
    CSTRING rsi, " is not a subtype of "
    call rbt_append_cstr
    mov rdi, rax
    call .rnb_owner_name
    jmp .rnb_raise

.rnb_no_arg:
    CSTRING rsi, ".__new__(): not enough arguments"
    call rbt_append_cstr
    jmp .rnb_raise

.rnb_not_safe:
    ; "T.__new__(cls) is not safe, use cls.__new__()" -- cls is a subtype, but
    ; the constructor that would actually run for it is not T's.
    CSTRING rsi, ".__new__("
    call rbt_append_cstr
    mov rdi, rax
    call .rnb_arg_name
    mov rdi, rax
    CSTRING rsi, ") is not safe, use "
    call rbt_append_cstr
    mov rdi, rax
    call .rnb_arg_name
    mov rdi, rax
    CSTRING rsi, ".__new__()"
    call rbt_append_cstr
    jmp .rnb_raise

.rnb_not_type:
    CSTRING rsi, ".__new__(X): X is not a type object ("
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RNB_ARG]
    call rbt_typename
    mov rdi, rax
    CSTRING rsi, ")"
    call rbt_append_cstr

.rnb_raise:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RNB_BUF]
    call set_exception
    xor eax, eax
    leave
    ret

;; The two names, appended at the cursor in rdi.  The argument is a class here
;; -- reason 2 is the only caller -- so its own tp_name is what to print, not
;; the metatype's, which is what rbt_typename would give.
.rnb_owner_name:
    mov rcx, [rbp - RNB_OWNER]
    mov rsi, [rcx + PyTypeObject.tp_name]
    jmp rbt_append_cstr
.rnb_arg_name:
    mov rcx, [rbp - RNB_ARG]
    mov rsi, [rcx + PyTypeObject.tp_name]
    jmp rbt_append_cstr
END_FUNC set_new_bad_class

;; ============================================================================
;; obj_getattr_str_opt(rdi = an object, rsi = an attribute name as a C string)
;;   -> rax = the attribute when it is a str, a NEW reference; else 0
;;
;; getattr with no exception and no surprises: anything that is not a str is
;; treated as absent, which is what CPython's fallback amounts to.  Shared
;; with method_repr, which asks the same question of a method's im_func --
;; CPython's method_repr asks for __qualname__ and then __name__ exactly this
;; way, and falls back to "?".
;; ============================================================================
RAC_STR   equ 8
RAC_VAL   equ 16
RAC_FRAME equ 24            ; + 1 push = 32, 16-aligned
extern obj_getattr_opt
extern str_from_cstr_heap
extern obj_decref
extern str_type
DEF_FUNC_LOCAL obj_getattr_str_opt, RAC_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - RAC_STR], rax
    mov rdi, rbx
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - RAC_VAL], rax
    mov rdi, [rbp - RAC_STR]
    call obj_decref
    mov rax, [rbp - RAC_VAL]
    test rax, rax
    jz .rac_none
    V_TEST_PTR rax, rcx
    ja .rac_release
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .rac_release
    pop rbx
    leave
    ret
.rac_release:
    mov rdi, rax
    DECREF_V rdi, rcx
.rac_none:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC obj_getattr_str_opt

;; ============================================================================
;; set_callable_arg(rdi = the callable, rsi = a C string to append,
;;                    rdx = the text between them, rcx = a suffix or 0)
;;   -> rax = 0, always, with the exception pending:
;;      the composed message, as a TypeError
;;
;; "__main__.f() argument after ** must be a mapping, not int", and
;; "__main__.f() got multiple values for keyword argument 'a'".  CPython names
;; the callable in every refusal CALL_FUNCTION_EX makes, through
;; _PyObject_FunctionStr: the qualified name, prefixed by the module unless
;; that is builtins or missing, and then "()".  A callable that answers
;; neither name is printed as its type, which is CPython's own fallback.
;;
;; Every attribute is APPENDED before it is released.  Reading a str's data
;; after giving its reference back is the shape half of today's bugs had.
;; ============================================================================
RCA_FUNC  equ 8
RCA_ARG   equ 16
RCA_MID   equ 24
RCA_CUR   equ 32
RCA_HELD  equ 40
RCA_SUF   equ 48            ; a trailing quote, or 0
RCA_NAME  equ 56            ; owned __qualname__ or __name__ str, or 0
RCA_BUF   equ 464
RCA_FRAME equ 464           ; + 0 pushes = 464, 16-aligned
global set_callable_arg
DEF_FUNC set_callable_arg, RCA_FRAME
    mov [rbp - RCA_FUNC], rdi
    mov [rbp - RCA_ARG], rsi
    mov [rbp - RCA_MID], rdx
    mov [rbp - RCA_SUF], rcx
    lea rax, [rbp - RCA_BUF]
    mov [rbp - RCA_CUR], rax

    ; Match CPython _PyObject_FunctionStr: check __qualname__ (then __name__)
    ; before __module__. Objects without a function name (e.g. None, 42, plain
    ; instances) render as str(obj) with no "()" suffix.
    mov rdi, [rbp - RCA_FUNC]
    CSTRING rsi, "__qualname__"
    call obj_getattr_str_opt
    test rax, rax
    jnz .rca_have_name
    mov rdi, [rbp - RCA_FUNC]
    CSTRING rsi, "__name__"
    call obj_getattr_str_opt
    test rax, rax
    jz .rca_use_str
.rca_have_name:
    mov [rbp - RCA_NAME], rax

    mov rdi, [rbp - RCA_FUNC]
    CSTRING rsi, "__module__"
    call obj_getattr_str_opt
    test rax, rax
    jz .rca_no_module
    mov [rbp - RCA_HELD], rax
    lea rdi, [rax + PyStrObject.data]
    CSTRING rsi, "builtins"
    call str_data_cmp
    test eax, eax
    jz .rca_drop_module
    mov rdi, [rbp - RCA_CUR]
    mov rsi, [rbp - RCA_HELD]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "."
    call rbt_append_cstr
    mov [rbp - RCA_CUR], rax
.rca_drop_module:
    mov rdi, [rbp - RCA_HELD]
    call obj_decref
.rca_no_module:

    mov rdi, [rbp - RCA_CUR]
    mov rsi, [rbp - RCA_NAME]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "()"
    call rbt_append_cstr
    mov [rbp - RCA_CUR], rax
    mov rdi, [rbp - RCA_NAME]
    call obj_decref
    jmp .rca_tail

.rca_use_str:
    mov rdi, [rbp - RCA_FUNC]
    extern obj_str
    call obj_str
    ERR_NULL .rca_str_fallback
    mov [rbp - RCA_HELD], rax
    mov rdi, [rbp - RCA_CUR]
    lea rsi, [rax + PyStrObject.data]
    call rbt_append_cstr
    mov [rbp - RCA_CUR], rax
    mov rdi, [rbp - RCA_HELD]
    call obj_decref
    jmp .rca_tail

.rca_str_fallback:
    xor edi, edi
    extern exc_restore
    call exc_restore
    mov rsi, [rbp - RCA_FUNC]
    V_TEST_PTR rsi, rax
    ja .rca_imm_fallback
    mov rsi, [rsi + PyObject.ob_type]
    mov rsi, [rsi + PyTypeObject.tp_name]
    jmp .rca_append_fb
.rca_imm_fallback:
    CSTRING rsi, "int"
    V_IS_FLOAT [rbp - RCA_FUNC], rax
    ja .rca_append_fb
    CSTRING rsi, "float"
.rca_append_fb:
    mov rdi, [rbp - RCA_CUR]
    call rbt_append_cstr
    mov [rbp - RCA_CUR], rax

.rca_tail:
    mov rdi, [rbp - RCA_CUR]
    mov rsi, [rbp - RCA_MID]
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RCA_ARG]
    call rbt_append_cstr
    mov rsi, [rbp - RCA_SUF]
    test rsi, rsi
    jz .rca_raise
    mov rdi, rax
    call rbt_append_cstr
.rca_raise:
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RCA_BUF]
    call set_exception
    leave
    ret
END_FUNC set_callable_arg

;; ============================================================================
;; set_missing_arguments(rdi = the PyFuncObject, rsi = its half-filled frame)
;;   -> rax = 0, always, with the exception pending:
;;      the composed message, as a TypeError.  The frame is freed.
;;
;;   f() missing 1 required positional argument: 'b'
;;   f() missing 2 required positional arguments: 'a' and 'b'
;;   f() missing 3 required positional arguments: 'a', 'b', and 'c'
;;   g() missing 1 required keyword-only argument: 'k'
;;
;; What this replaced was the one string "function missing required argument",
;; for every shape of wrong call: it named neither the function, nor the
;; arguments, nor how many were wanted.  It is the most-seen error message in
;; Python -- a typo in a call produces it -- and a test that asserts on a
;; TypeError almost always asserts on this one.
;;
;; A missing POSITIONAL wins.  CPython reports the positionals when any are
;; missing and the keyword-only ones only once the positionals are all
;; filled, so the two never appear in one message; which family it is also
;; decides the middle word and is not derivable from the slot range, because
;; a function with no positional parameters has its keyword-only ones at slot
;; zero.
;;
;; The name list is CPython's and is not a plain join: one name stands bare,
;; two are joined with " and ", and three or more are comma-separated with an
;; Oxford comma before the last.
;;
;; The frame is freed here, because the caller cannot free it first -- the
;; empty slots are what says which arguments are missing.
;; ============================================================================
RMA_FUNC    equ 8
RMA_FRAME_P equ 16
RMA_NAMES   equ 24
RMA_DEST    equ 32
RMA_FIRST   equ 40
RMA_LAST    equ 48
RMA_KWONLY  equ 56
RMA_WRITTEN equ 64
RMA_IDX     equ 72
RMA_SLOTS   equ 80
; The names are user identifiers of any length, so the buffer is derived
; rather than hand-picked and every name is written under a bound: an
; append helper has none of its own, and six long parameter names would
; otherwise run off the end of the frame.
RMA_BUFLEN  equ 512
RMA_ROOM    equ 128            ; kept free, so a name never lands half-written
RMA_BUF     equ RMA_SLOTS + RMA_BUFLEN
RMA_FRAME   equ RMA_BUF        ; + 4 pushes = 640, 16-aligned

extern frame_free

global set_missing_arguments
DEF_FUNC set_missing_arguments, RMA_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi                        ; the function
    mov r12, rsi                        ; its frame
    mov r13, [r12 + PyFrame.code]
    mov rcx, [r13 + PyCodeObject.co_localsplusnames]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rbp - RMA_NAMES], rcx

    ; --- the positional range first: slots [0, co_argcount)
    mov qword [rbp - RMA_FIRST], 0
    mov qword [rbp - RMA_KWONLY], 0
    xor esi, esi
    mov edx, [r13 + PyCodeObject.co_argcount]
    movsxd rax, edx
    mov [rbp - RMA_LAST], rax
    mov rdi, r12
    call .rma_count
    test eax, eax
    jnz .rma_have_range

    ; --- else the keyword-only range: [co_argcount, + co_kwonlyargcount)
    mov qword [rbp - RMA_KWONLY], 1
    mov esi, [r13 + PyCodeObject.co_argcount]
    movsxd rax, esi
    mov [rbp - RMA_FIRST], rax
    mov edx, esi
    add edx, [r13 + PyCodeObject.co_kwonlyargcount]
    movsxd rax, edx
    mov [rbp - RMA_LAST], rax
    mov rdi, r12
    call .rma_count
    test eax, eax
    jz .rma_nothing_missing

.rma_have_range:
    mov r14d, eax                       ; how many are missing, at least 1

    ; --- "<qualname>() missing <n> required "
    mov rdi, [rbx + PyFuncObject.func_qualname]
    test rdi, rdi
    jnz .rma_have_qualname
    mov rdi, [r13 + PyCodeObject.co_qualname]
    test rdi, rdi
    jnz .rma_have_qualname
    mov rdi, [rbx + PyFuncObject.func_name]
    test rdi, rdi
    jz .rma_nothing_missing
.rma_have_qualname:
    lea rsi, [rdi + PyStrObject.data]
    lea rdi, [rbp - RMA_BUF]
    mov edx, 220
    call append_cstr_lim
    mov rdi, rax
    CSTRING rsi, "() missing "
    call rbt_append_cstr
    mov rdi, rax
    mov esi, r14d
    call msg_append_i64
    mov rdi, rax

    cmp qword [rbp - RMA_KWONLY], 0
    jne .rma_word_kwonly
    CSTRING rsi, " required positional argument"
    jmp .rma_word_chosen
.rma_word_kwonly:
    CSTRING rsi, " required keyword-only argument"
.rma_word_chosen:
    call rbt_append_cstr
    mov rdi, rax
    cmp r14d, 1
    je .rma_singular
    CSTRING rsi, "s"
    call rbt_append_cstr
    mov rdi, rax
.rma_singular:
    CSTRING rsi, ": "
    call rbt_append_cstr
    mov [rbp - RMA_DEST], rax
    mov qword [rbp - RMA_WRITTEN], 0

    ; --- the names, each from co_localsplusnames at its own slot
    mov rax, [rbp - RMA_FIRST]
    mov [rbp - RMA_IDX], rax
.rma_name_loop:
    mov rcx, [rbp - RMA_IDX]
    cmp rcx, [rbp - RMA_LAST]
    jge .rma_names_done
    cmp qword [r12 + PyFrame.localsplus + rcx*8], 0
    jne .rma_name_next
    ; Stop rather than overrun: the room left has to hold a name, its quotes
    ; and a separator.
    mov rax, [rbp - RMA_DEST]
    lea rdx, [rbp - RMA_BUF]
    sub rax, rdx
    cmp rax, RMA_BUFLEN - RMA_ROOM
    jge .rma_names_done

    ; A separator, unless this is the first name.  The last of several takes
    ; ", and " -- or " and " when there are exactly two.
    cmp qword [rbp - RMA_WRITTEN], 0
    je .rma_no_separator
    mov rax, [rbp - RMA_WRITTEN]
    inc rax
    cmp eax, r14d
    jne .rma_plain_separator
    cmp r14d, 2
    jne .rma_oxford
    CSTRING rsi, " and "
    jmp .rma_write_separator
.rma_oxford:
    CSTRING rsi, ", and "
    jmp .rma_write_separator
.rma_plain_separator:
    CSTRING rsi, ", "
.rma_write_separator:
    mov rdi, [rbp - RMA_DEST]
    call rbt_append_cstr
    mov [rbp - RMA_DEST], rax
.rma_no_separator:
    mov rdi, [rbp - RMA_DEST]
    CSTRING rsi, "'"
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - RMA_IDX]
    mov rsi, [rbp - RMA_NAMES]
    mov rsi, [rsi + rcx*8]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "'"
    call rbt_append_cstr
    mov [rbp - RMA_DEST], rax
    inc qword [rbp - RMA_WRITTEN]
.rma_name_next:
    inc qword [rbp - RMA_IDX]
    jmp .rma_name_loop

.rma_names_done:
    mov rdi, r12
    call frame_free
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RMA_BUF]
    call set_exception
.rma_ret:
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.rma_nothing_missing:
    ; Unreachable from func_call, which only comes here having found an empty
    ; slot.  Kept so that a future caller with a different notion of "filled"
    ; gets a message rather than "missing 0 required arguments".
    mov rdi, r12
    call frame_free
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "function missing required argument"
    call set_exception
    jmp .rma_ret

;; rdi = frame, esi = first slot, edx = one past the last
;;   -> eax = how many of those slots are empty
.rma_count:
    xor eax, eax
    mov ecx, esi
.rma_count_loop:
    cmp ecx, edx
    jge .rma_count_done
    movsxd r9, ecx
    cmp qword [rdi + PyFrame.localsplus + r9*8], 0
    jne .rma_count_next
    inc eax
.rma_count_next:
    inc ecx
    jmp .rma_count_loop
.rma_count_done:
    ret
END_FUNC set_missing_arguments

;; ============================================================================
;; Composes and records the AttributeError for failed attribute access,
;; attaching CPython's `name` and `obj` attributes.
;; ============================================================================
extern module_type
extern exc_AttributeError_type
extern exc_isinstance
extern exc_from_cstr
extern exc_setattr
extern str_intern_cstr
extern dict_get
extern obj_is_true
;; ============================================================================
;; rna_module_circular_kind(rdi = module mod_dict, rsi = attr_name PyStrObject*)
;;   -> eax = 0 (normal), 1 (spec._initializing is true),
;;            2 (attr_name in spec._uninitialized_submodules)
;;
;; Mirrors CPython's _PyModuleSpec_IsInitializing /
;; _PyModuleSpec_IsUninitializedSubmodule in module_getattro.  Any error raised
;; while inspecting __spec__ is cleared so the caller still reports the
;; original AttributeError.
;; ============================================================================
RMC_DICT  equ 8
RMC_NAME  equ 16
RMC_SPEC  equ 24
RMC_KEY   equ 32
RMC_VAL   equ 40
RMC_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL rna_module_circular_kind, RMC_FRAME
    mov [rbp - RMC_DICT], rdi
    mov [rbp - RMC_NAME], rsi
    mov qword [rbp - RMC_SPEC], 0
    mov qword [rbp - RMC_KEY], 0
    mov qword [rbp - RMC_VAL], 0

    ; Look up "__spec__" in mod_dict
    CSTRING rdi, "__spec__"
    call str_intern_cstr        ; err: cleared on failure
    test rax, rax
    jz .rmc_clear_0
    mov [rbp - RMC_KEY], rax
    mov rdi, [rbp - RMC_DICT]
    mov rsi, rax
    call dict_get               ; err: cleared on failure
    mov [rbp - RMC_SPEC], rax
    mov rdi, [rbp - RMC_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rmc_clear_0
    mov rdi, [rbp - RMC_SPEC]
    test rdi, rdi
    jz .rmc_ret_0
    V_TEST_PTR rdi, rax
    ja .rmc_ret_0               ; immediate: not a spec

    ; 1. Check bool(getattr(spec, "_initializing"))
    CSTRING rdi, "_initializing"
    call str_intern_cstr        ; err: cleared on failure
    test rax, rax
    jz .rmc_clear_spec_0
    mov [rbp - RMC_KEY], rax
    mov rdi, [rbp - RMC_SPEC]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below if pending
    mov [rbp - RMC_VAL], rax
    mov rdi, [rbp - RMC_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rmc_clear_try_sub
    mov rdi, [rbp - RMC_VAL]
    test rdi, rdi
    jz .rmc_try_sub
    call obj_is_true            ; err: negative clears and falls through
    mov [rbp - RMC_KEY], rax
    mov rdi, [rbp - RMC_VAL]
    DECREF_V rdi, rcx
    mov rax, [rbp - RMC_KEY]
    test eax, eax
    js .rmc_clear_try_sub
    jnz .rmc_ret_init

.rmc_try_sub:
    ; 2. Check (attr_name in getattr(spec, "_uninitialized_submodules"))
    CSTRING rdi, "_uninitialized_submodules"
    call str_intern_cstr        ; err: cleared on failure
    test rax, rax
    jz .rmc_clear_spec_0
    mov [rbp - RMC_KEY], rax
    mov rdi, [rbp - RMC_SPEC]
    mov rsi, rax
    call obj_getattr_opt        ; err: cleared below if pending
    mov [rbp - RMC_VAL], rax
    mov rdi, [rbp - RMC_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rmc_clear_spec_0
    mov rdi, [rbp - RMC_VAL]
    test rdi, rdi
    jz .rmc_drop_spec_0
    V_TEST_PTR rdi, rax
    ja .rmc_drop_spec_0         ; immediate: not a sequence
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_sequence]
    test rax, rax
    jz .rmc_drop_val_spec_0
    mov rax, [rax + PySequenceMethods.sq_contains]
    test rax, rax
    jz .rmc_drop_val_spec_0
    mov rsi, [rbp - RMC_NAME]
    call rax                    ; err: negative clears and returns 0
    mov [rbp - RMC_KEY], rax
    mov rdi, [rbp - RMC_VAL]
    call obj_decref
    mov rax, [rbp - RMC_KEY]
    test eax, eax
    js .rmc_clear_spec_0
    jz .rmc_drop_spec_0
    mov rdi, [rbp - RMC_SPEC]
    call obj_decref
    mov eax, 2
    leave
    ret

.rmc_ret_init:
    mov rdi, [rbp - RMC_SPEC]
    call obj_decref
    mov eax, 1
    leave
    ret

.rmc_clear_try_sub:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .rmc_try_sub
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
    jmp .rmc_try_sub

.rmc_drop_val_spec_0:
    mov rdi, [rbp - RMC_VAL]
    call obj_decref
    jmp .rmc_drop_spec_0

.rmc_clear_spec_0:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .rmc_drop_spec_0
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.rmc_drop_spec_0:
    mov rdi, [rbp - RMC_SPEC]
    call obj_decref
    xor eax, eax
    leave
    ret

.rmc_clear_0:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .rmc_ret_0
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.rmc_ret_0:
    xor eax, eax
    leave
    ret
END_FUNC rna_module_circular_kind

;; ============================================================================
;; set_attribute_error(rdi = the object as a Value, rsi = the attribute name,
;;                     edx = 1 for a store or a delete, 0 for a read)
;;   -> rax = 0, always, with the AttributeError CPython raises pending
;;
;; What LOAD_ATTR ends in when nothing answered.  If a __getattr__ hook has
;; already raised an AttributeError of its own (attr_error_pending), that one
;; is kept and only completed; otherwise a fresh one is composed.
;;
;; The message names both nouns -- a module and a class name THEMSELVES rather
;; than their type, because "'module' object has no attribute 'zzz'" tells a
;; reader nothing about which module was asked.  A read also fills in the two
;; attributes CPython hangs on the exception, `.name` and `.obj`; a store or a
;; delete does not, which is CPython's own split.
;; ============================================================================
RNA_OBJ   equ 8
RNA_NAME  equ 16
RNA_ISSET equ 24            ; 1 for a store or a delete, 0 for a read
; The message is built in the frame rather than in object.asm's shared
; rtn_buf, which stayed behind.
RNA_BUFSZ equ 512
RNA_BUF   equ 32 + RNA_BUFSZ
RNA_TMP   equ 32            ; a temporary held across a call
RNA_FRAME equ RNA_BUF       ; + 2 pushes, 16-aligned

; .rna_set_attr's own frame, which is its own rbp and not set_attribute_error's.
RSA_VAL   equ 8
RSA_NAME  equ 16
RSA_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
global set_attribute_error
DEF_FUNC set_attribute_error, RNA_FRAME
    push rbx
    push r12
    ; A __getattr__ that raised AttributeError already said what it wanted
    ; said.  Replacing it here with a generic message threw that away, so
    ; instance_getattr hands it over with this flag.
    mov [rbp - RNA_NAME], rsi
    mov [rbp - RNA_OBJ], rdi
    mov [rbp - RNA_ISSET], rdx
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .rna_fresh
    mov qword [gs:ThreadState.attr_error_pending], 0
    cmp qword [gs:ThreadState.current_exception], 0
    je .rna_fresh

    ; CPython's set_attribute_error_context runs after the hook as well, so a
    ; __getattr__ that raised an AttributeError of its own still comes back
    ; carrying the name that was asked for -- unless the hook named one
    ; itself, which is what the probe below leaves alone.
    cmp qword [rbp - RNA_ISSET], 0
    jne .rna_pending_raise
    mov rbx, [gs:ThreadState.current_exception]
    mov rdi, rbx
    lea rsi, [rel exc_AttributeError_type]
    call exc_isinstance     ; err: a static type is never refused
    test eax, eax
    jz .rna_pending_raise
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    test rdi, rdi
    jz .rna_pending_fill
    CSTRING rdi, "name"
    call str_intern_cstr
    test rax, rax
    jz .rna_pending_raise
    mov r12, rax
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    mov rsi, r12
    call dict_get
    ERR_DICT_GET .rna_name_raised   ; from the register: an exception IS pending here
    push rax
    push rax                    ; twice: rsp stays 16-byte aligned
    mov rdi, r12
    call obj_decref
    pop rax
    pop rax
    test rax, rax               ; a Value; 0 is the miss
    jz .rna_pending_fill
    DECREF_V rax, rcx
    jmp .rna_pending_raise
.rna_pending_fill:
    CSTRING rdi, "name"
    mov rsi, [rbp - RNA_NAME]
    call .rna_set_attr
    CSTRING rdi, "obj"
    mov rsi, [rbp - RNA_OBJ]
    call .rna_set_attr

.rna_pending_raise:
    ; Return with the hook's own AttributeError pending (do not jump directly
    ; to the unwinder, so the caller can release its receiver cleanly).
    jmp .rna_return
.rna_name_raised:
    ; The pending AttributeError's own dict could not be searched, and what
    ; that raised has taken its place: it is what goes out.
    mov rdi, r12
    call obj_decref
    jmp .rna_pending_raise
.rna_fresh:
    mov [rbp - RNA_TMP], rdi
    call value_type
    mov rdi, [rbp - RNA_TMP]
    mov r12, rax

    ; A module names itself rather than its type: CPython says
    ; "module 'sys' has no attribute 'zzz'", not "'module' object has ...".
    ; The name is the one thing that tells you WHICH module was asked.
    test r12, r12
    jz .rna_plain
    mov rdi, r12
    lea rsi, [rel module_type]
    call type_is_subtype
    test eax, eax
    mov rdi, [rbp - RNA_TMP]
    jnz .rna_module

    ; And a class names itself, for the same reason: CPython says
    ; "type object 'C' has no attribute 'x'" where this said
    ; "'type' object has no attribute 'x'" -- which names the metatype and so
    ; tells you nothing about which class was asked.  The object here IS the
    ; type, so its own tp_name is the one to print, and TYPE_FLAG_METATYPE on
    ; its type is what says so: it is set on `type`, on both metatypes here,
    ; and on any class deriving from type.
    mov rax, [r12 + PyTypeObject.tp_flags]
    test rax, TYPE_FLAG_METATYPE
    jnz .rna_class

.rna_plain:
    xor eax, eax
    test r12, r12
    jz .rna_plain_go
    mov rax, [r12 + PyTypeObject.tp_name]
.rna_plain_go:
    CSTRING rdi, "'%s' object has no attribute '%S'"
    jmp .rna_format_msg

.rna_module:
    ; CPython module_getattro reads __name__ from mod_dict (not mod_name) so
    ; an uninitialized module (ModuleType.__new__(ModuleType)) or one whose
    ; __name__ was deleted raises "module has no attribute '...'", not "''".
    mov rax, [rdi + PyModuleObject.mod_dict]
    test rax, rax
    jz .rna_module_unnamed
    push rax
    sub rsp, 8
    CSTRING rdi, "__name__"
    call str_intern_cstr
    mov rsi, rax
    add rsp, 8
    pop rdi                     ; mod_dict
    test rsi, rsi
    jz .rna_module_unnamed_clr
    push rsi
    sub rsp, 8
    call dict_get               ; err: cleared if pending
    mov rdx, rax
    add rsp, 8
    pop rdi                     ; "__name__" key
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    cmp qword [gs:ThreadState.current_exception], 0
    jne .rna_module_unnamed_clr
    test rax, rax
    jz .rna_module_unnamed
    V_TEST_PTR rax, rcx
    ja .rna_module_unnamed
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .rna_module_named
    mov rdi, rax
    call obj_decref
    jmp .rna_module_unnamed
.rna_module_named:
    ; Format module AttributeError (with circular-import diagnostics on reads)
    ; and release owned __name__.
    push rax
    sub rsp, 8
    mov rdx, [rbp - RNA_NAME]
    test rdx, rdx
    jz .rna_mn_arg1_ok
    mov rcx, [rdx + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .rna_mn_arg1_ok
    xor edx, edx
.rna_mn_arg1_ok:
    mov rcx, [rsp + 8]          ; owned __name__
    sub rsp, 16
    mov [rsp], rcx              ; arg0 = __name__
    mov [rsp + 8], rdx          ; arg1 = attr name
    CSTRING rdi, "module '%S' has no attribute '%S'"
    cmp qword [rbp - RNA_ISSET], 0
    jne .rna_mn_format
    test rdx, rdx
    jz .rna_mn_format
    mov rdi, [rbp - RNA_OBJ]
    mov rdi, [rdi + PyModuleObject.mod_dict]
    mov rsi, rdx
    call rna_module_circular_kind
    cmp eax, 1
    je .rna_mn_init
    cmp eax, 2
    je .rna_mn_uninit_sub
    CSTRING rdi, "module '%S' has no attribute '%S'"
    jmp .rna_mn_format
.rna_mn_init:
    CSTRING rdi, "partially initialized module '%S' has no attribute '%S' (most likely due to a circular import)"
    jmp .rna_mn_format
.rna_mn_uninit_sub:
    ; Swap args: format takes (submodule name, parent module name).
    mov rax, [rsp]
    mov rdx, [rsp + 8]
    mov [rsp], rdx
    mov [rsp + 8], rax
    CSTRING rdi, "cannot access submodule '%S' of module '%S' (most likely due to a circular import)"
.rna_mn_format:
    mov rsi, rsp
    extern str_vformat
    call str_vformat            ; err: no %R specifier, cannot fail
    add rsp, 16
    mov rdx, rax                ; formatted message
    add rsp, 8
    pop rdi                     ; owned __name__
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    jmp .rna_have_msg
.rna_module_unnamed_clr:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .rna_module_unnamed
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.rna_module_unnamed:
    CSTRING rdi, "module has no attribute '%S'"
    mov rax, [rbp - RNA_NAME]
    test rax, rax
    jz .rna_mu_ok
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .rna_mu_ok
    xor eax, eax
.rna_mu_ok:
    sub rsp, 16
    mov [rsp], rax
    mov rsi, rsp
    call str_vformat            ; err: no %R specifier, cannot fail
    add rsp, 16
    jmp .rna_have_msg

.rna_class:
    mov rax, [rdi + PyTypeObject.tp_name]
    CSTRING rdi, "type object '%s' has no attribute '%S'"

.rna_format_msg:
    ; rdi = fmt, rax = arg0, [rbp - RNA_NAME] = arg1 (if str_type, else 0)
    mov rdx, [rbp - RNA_NAME]
    test rdx, rdx
    jz .rna_arg1_ok
    mov rcx, [rdx + PyObject.ob_type]
    IS_TYPE rcx, str_type
    je .rna_arg1_ok
    xor edx, edx
.rna_arg1_ok:
    sub rsp, 16
    mov [rsp], rax
    mov [rsp + 8], rdx
    mov rsi, rsp
    call str_vformat            ; err: no %R specifier, cannot fail
    add rsp, 16

.rna_have_msg:
    ; rax = owned PyStrObject* message (never truncated, always valid UTF-8).
    mov rbx, rax
    extern exc_new
    extern exc_install
    lea rdi, [rel exc_AttributeError_type]
    mov rsi, rbx
    call exc_new
    mov r12, rax
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call exc_install
    cmp qword [rbp - RNA_ISSET], 0
    jne .rna_return
    mov rbx, [gs:ThreadState.current_exception]
    test rbx, rbx
    jz .rna_return

    CSTRING rdi, "name"
    mov rsi, [rbp - RNA_NAME]
    call .rna_set_attr
    CSTRING rdi, "obj"
    mov rsi, [rbp - RNA_OBJ]
    call .rna_set_attr
    jmp .rna_return

;; A local helper, not a DEF_FUNC: rbx is the exception and rdi/rsi are the
;; name and the value.  A NULL value is None, which is what CPython stores
;; when the raise site has nothing to name.
.rna_set_attr:
    push rbp
    mov rbp, rsp
    sub rsp, RSA_FRAME
    mov [rbp - RSA_VAL], rsi
    call str_intern_cstr
    test rax, rax
    jz .rsa_done
    mov [rbp - RSA_NAME], rax
    mov rdx, [rbp - RSA_VAL]
    test rdx, rdx
    jnz .rsa_have
    LOAD_NONE rdx
.rsa_have:
    mov rdi, rbx
    mov rsi, rax
    call exc_setattr        ; err: no field name, so no refusal
    mov rdi, [rbp - RSA_NAME]
    call obj_decref                     ; str_intern_cstr's; dict_set took one
.rsa_done:
    leave
    ret

.rna_return:
    ; The one exit: the exception is installed and pending.
    lea rsp, [rbp - RNA_FRAME - 16]
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_attribute_error

;; ============================================================================
;; set_no_attribute(rdi = the object as a Value, rsi = the attribute name)
;;   -> rax = 0, always, with that same AttributeError pending
;;
;; set_attribute_error's read form with nothing consulted first: always a
;; fresh AttributeError, whatever a hook left pending.  A __slots__ slot never
;; assigned is one caller.  The prologue is set_attribute_error's, so its body
;; can be shared.
;; ============================================================================
DEF_FUNC set_no_attribute, RNA_FRAME
    push rbx
    push r12
    mov [rbp - RNA_NAME], rsi
    mov [rbp - RNA_OBJ], rdi
    mov qword [rbp - RNA_ISSET], 0
    xor edx, edx
    jmp set_attribute_error.rna_fresh
END_FUNC set_no_attribute

;; set_no_attribute_store(rdi = the object as a Value, rsi = the name)
;;   -> rax = 0, always, with the AttributeError pending
;;
;; The store-or-delete form: the same sentence, and neither `.name` nor
;; `.obj` filled in, which is CPython's split.  setattr(5, "x", 1) and
;; delattr(5, "x") are its callers.
global set_no_attribute_store
DEF_FUNC set_no_attribute_store, RNA_FRAME
    push rbx
    push r12
    mov [rbp - RNA_NAME], rsi
    mov [rbp - RNA_OBJ], rdi
    mov qword [rbp - RNA_ISSET], 1
    jmp set_attribute_error.rna_fresh
END_FUNC set_no_attribute_store

;; ============================================================================
;; set_store_refused(rdi = the object as a Value, rsi = the name, interned)
;;   -> rax = 0, always, with the AttributeError pending
;;
;; A store or a delete on an object that keeps no such attribute.  What it says
;; depends on what the type has under the name: a getset without a setter names
;; its owner, anything else there is "read-only", and only a name the type does
;; not have at all is "no attribute".
;; ============================================================================
SSR_OBJ   equ 8
SSR_NAME  equ 16
SSR_DESC  equ 24
SSR_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC set_store_refused, SSR_FRAME
    mov [rbp - SSR_OBJ], rdi
    mov [rbp - SSR_NAME], rsi
    call value_type
    test rax, rax
    jz .absent
    mov rdi, rax
    mov rsi, [rbp - SSR_NAME]
    extern type_lookup_cached
    call type_lookup_cached
    test rax, rax
    jz .absent
    V_TEST_PTR rax, rcx
    ja .readonly
    extern member_descr_type
    IS_OBJ_TYPE rax, member_descr_type
    je .member
    extern getset_descr_type
    IS_OBJ_TYPE rax, getset_descr_type
    jne .release
    cmp qword [rax + PyGetSetDescrObject.gs_set], 0
    jne .release
    mov [rbp - SSR_DESC], rax
    mov rdi, rax
    mov rsi, [rbp - SSR_OBJ]
    xor edx, edx
    extern getset_descr_set
    call getset_descr_set       ; err: refusing is what it is called for
    mov rdi, [rbp - SSR_DESC]
    call obj_decref
    jmp .out
.release:
    DECREF_V rax, rcx
.readonly:
    mov rdi, [rbp - SSR_OBJ]
    call value_type
    mov rdx, [rax + PyTypeObject.tp_name]
    mov rcx, [rbp - SSR_NAME]
    lea rcx, [rcx + PyStrObject.data]
    lea rdi, [rel exc_AttributeError_type]
    CSTRING rsi, "'%s' object attribute '%s' is read-only"
    call exc_format
.out:
    xor eax, eax
    leave
    ret
.member:
    DECREF_V rax, rcx
    SET_EXC exc_AttributeError_type, "readonly attribute"
    leave
    ret
.absent:
    mov rdi, [rbp - SSR_OBJ]
    mov rsi, [rbp - SSR_NAME]
    call set_no_attribute_store
    leave
    ret
END_FUNC set_store_refused

;; ============================================================================
;; set_class_store_refused(rdi = the Value assigned to __class__, or 0 for a
;;                         delete) -> rax = 0, always, with TypeError pending
;;
;; What a __class__ that cannot be changed says: the value is judged first, so
;; `o.__class__ = 5` names the int whatever o is.
;; ============================================================================
DEF_FUNC set_class_store_refused
    test rdi, rdi
    jz .delete
    V_TEST_PTR rdi, rax
    ja .not_class
    mov rax, [rdi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .not_class
    SET_EXC exc_TypeError_type, "__class__ assignment only supported for mutable types or ModuleType subclasses"
    leave
    ret
.delete:
    SET_EXC exc_TypeError_type, "can't delete __class__ attribute"
    leave
    ret
.not_class:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "__class__ must be set to a class, not '%T' object"
    call exc_format
    xor eax, eax
    leave
    ret
END_FUNC set_class_store_refused

;; ============================================================================
;; method_one_arg_check(rsi = nargs, self included, rdx = the no-keywords
;;                      sentence, rcx = the arity sentence up to its count)
;;   -> rax = 1 when the call is self and exactly one positional argument
;; Fails: 0
;;
;; CPython's METH_O, for a method written here as (args, nargs): "property.
;; getter() takes no keyword arguments", "property.getter() takes exactly one
;; argument (2 given)".  kw_names_pending is consumed either way.  A method
;; that only counted its arguments took a keyword's VALUE for the argument
;; and left the name pending for whatever it called next.
;; ============================================================================
MOA_N     equ 8
MOA_ARITY equ 16
MOA_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
global method_one_arg_check
DEF_FUNC method_one_arg_check, MOA_FRAME
    mov [rbp - MOA_N], rsi
    mov [rbp - MOA_ARITY], rcx
    cmp qword [gs:ThreadState.kw_names_pending], 0
    je .moa_no_kw
    mov qword [gs:ThreadState.kw_names_pending], 0
    lea rdi, [rel exc_TypeError_type]
    mov rsi, rdx
    call set_exception          ; rax = 0
    leave
    ret
.moa_no_kw:
    mov eax, 1
    cmp qword [rbp - MOA_N], 2
    je .moa_out
    mov rdi, [rbp - MOA_ARITY]
    mov rsi, [rbp - MOA_N]
    dec rsi                     ; self does not count
    CSTRING rdx, " given)"
    call set_type_error_counted ; rax = 0
.moa_out:
    leave
    ret
END_FUNC method_one_arg_check

;; ============================================================================
;; append_cstr_lim(rdi = dst, rsi = src, edx = max_bytes) -> rax = new dst
;; Copies at most edx non-NUL bytes from src to dst and NUL-terminates.
;; ============================================================================
DEF_FUNC_LOCAL append_cstr_lim
    xor ecx, ecx
.acl_loop:
    cmp ecx, edx
    jge .acl_done
    movzx eax, byte [rsi + rcx]
    test al, al
    jz .acl_done
    mov [rdi + rcx], al
    inc ecx
    jmp .acl_loop
.acl_done:
    mov byte [rdi + rcx], 0
    lea rax, [rdi + rcx]
    leave
    ret
END_FUNC append_cstr_lim

;; ============================================================================
;; set_unexpected_keyword(rdi = the function, rsi = its frame,
;;                        rdx = the keyword's name, rcx = kw_names tuple or 0)
;;   -> rax = 0, always, with the TypeError pending:
;;      "h() got some positional-only arguments passed as keyword arguments: 'a, b'"
;;      or "h() got an unexpected keyword argument 'nosuch'"
;;
;; Positional-only keyword errors take precedence over unknown keywords and
;; report matched positional-only parameters in declaration order, matching
;; CPython. Frees the half-filled frame.
;; ============================================================================
RUK_FUNC    equ 8
RUK_FRAME_P equ 16
RUK_NAME    equ 24
RUK_KWNAMES equ 32
RUK_SLOTS   equ 40
RUK_BUFLEN  equ 512
RUK_BUF     equ RUK_SLOTS + RUK_BUFLEN
RUK_FRAME   equ RUK_BUF + 8             ; 560 + 4 pushes (32) = 592, 16-aligned

global set_unexpected_keyword
DEF_FUNC set_unexpected_keyword, RUK_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - RUK_FUNC], rdi
    mov [rbp - RUK_FRAME_P], rsi
    mov [rbp - RUK_NAME], rdx
    mov [rbp - RUK_KWNAMES], rcx

    lea rdi, [rbp - RUK_BUF]
    mov byte [rdi], 0
    mov rax, [rbp - RUK_FUNC]
    mov rsi, [rax + PyFuncObject.func_qualname]
    test rsi, rsi
    jnz .ruk_have_qualname
    mov rcx, [rbp - RUK_FRAME_P]
    mov rcx, [rcx + PyFrame.code]
    mov rsi, [rcx + PyCodeObject.co_qualname]
    test rsi, rsi
    jnz .ruk_have_qualname
    mov rsi, [rax + PyFuncObject.func_name]
    test rsi, rsi
    jz .ruk_no_name
.ruk_have_qualname:
    lea rsi, [rsi + PyStrObject.data]
    mov edx, 220
    call append_cstr_lim
    mov rdi, rax
    CSTRING rsi, "() "
    call rbt_append_cstr
    mov rdi, rax
.ruk_no_name:
    mov rbx, rdi                        ; rbx = current write cursor

    ; Check if any passed keyword matches a positional-only parameter
    mov r12, [rbp - RUK_KWNAMES]
    test r12, r12
    jz .ruk_plain_unexpected
    mov rax, [rbp - RUK_FRAME_P]
    mov rax, [rax + PyFrame.code]
    mov r13d, [rax + PyCodeObject.co_posonlyargcount]
    test r13d, r13d
    jz .ruk_plain_unexpected

    ; Scan co_localsplusnames[0 .. co_posonlyargcount) in declaration order
    mov r14, [rax + PyCodeObject.co_localsplusnames]
    mov r14, [r14 + PyTupleObject.ob_item]
    xor ecx, ecx                        ; param idx
    xor edx, edx                        ; matched count
.ruk_pos_loop:
    cmp ecx, r13d
    jge .ruk_pos_done
    mov rax, [r14 + rcx*8]              ; param name PyStrObject*
    ; Search kw_names tuple for a matching string
    push rcx
    push rdx
    mov r8, [r12 + PyTupleObject.ob_size]
    mov r9, [r12 + PyTupleObject.ob_item]
    xor r10d, r10d
.ruk_kw_scan:
    cmp r10, r8
    jge .ruk_kw_not_matched
    push rax
    push r8
    push r9
    push r10
    lea rdi, [rax + PyStrObject.data]
    mov rsi, [r9 + r10*8]
    lea rsi, [rsi + PyStrObject.data]
    call str_data_cmp
    mov r11d, eax
    pop r10
    pop r9
    pop r8
    pop rax
    test r11d, r11d
    jz .ruk_kw_matched
    inc r10
    jmp .ruk_kw_scan
.ruk_kw_matched:
    pop rdx
    pop rcx
    push rcx
    push rdx
    test edx, edx
    jnz .ruk_pos_sep
    mov rdi, rbx
    CSTRING rsi, "got some positional-only arguments passed as keyword arguments: '"
    call rbt_append_cstr
    mov rbx, rax
    jmp .ruk_pos_write
.ruk_pos_sep:
    mov rdi, rbx
    CSTRING rsi, ", "
    call rbt_append_cstr
    mov rbx, rax
.ruk_pos_write:
    pop rdx
    pop rcx
    inc edx
    push rcx
    push rdx
    mov rax, [r14 + rcx*8]
    mov rdi, rbx
    lea rsi, [rax + PyStrObject.data]
    ; Cap total output well inside RUK_BUFLEN (512)
    lea r8, [rbp - RUK_SLOTS - 8]
    sub r8, rbx
    cmp r8, 1
    jle .ruk_pos_skip_write
    cmp r8, 80
    jle .ruk_pos_lim_ok
    mov r8d, 80
.ruk_pos_lim_ok:
    mov edx, r8d
    call append_cstr_lim
    mov rbx, rax
.ruk_pos_skip_write:
    pop rdx
    pop rcx
    inc ecx
    jmp .ruk_pos_loop
.ruk_kw_not_matched:
    pop rdx
    pop rcx
    inc ecx
    jmp .ruk_pos_loop

.ruk_pos_done:
    test edx, edx
    jz .ruk_plain_unexpected
    mov rdi, rbx
    CSTRING rsi, "'"
    call rbt_append_cstr
    jmp .ruk_raise

.ruk_plain_unexpected:
    mov rdi, rbx
    CSTRING rsi, "got an unexpected keyword argument '"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RUK_NAME]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "'"
    call rbt_append_cstr

.ruk_raise:
    mov rdi, [rbp - RUK_FRAME_P]
    call frame_free
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RUK_BUF]
    call set_exception
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_unexpected_keyword

;; ============================================================================
;; set_multiple_values(rdi = the function, rsi = its frame,
;;                     rdx = the parameter's name, a str)
;;   -> rax = 0, always, with TypeError pending:
;;      "h() got multiple values for argument 'x'"
;; Frees the half-filled frame.
;; ============================================================================
global set_multiple_values
DEF_FUNC set_multiple_values, RUK_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov [rbp - RUK_FUNC], rdi
    mov [rbp - RUK_FRAME_P], rsi
    mov [rbp - RUK_NAME], rdx

    lea rdi, [rbp - RUK_BUF]
    mov byte [rdi], 0
    mov rax, [rbp - RUK_FUNC]
    mov rsi, [rax + PyFuncObject.func_qualname]
    test rsi, rsi
    jnz .rmv_have_qualname
    mov rcx, [rbp - RUK_FRAME_P]
    mov rcx, [rcx + PyFrame.code]
    mov rsi, [rcx + PyCodeObject.co_qualname]
    test rsi, rsi
    jnz .rmv_have_qualname
    mov rsi, [rax + PyFuncObject.func_name]
    test rsi, rsi
    jz .rmv_no_name
.rmv_have_qualname:
    lea rsi, [rsi + PyStrObject.data]
    mov edx, 220
    call append_cstr_lim
    mov rdi, rax
    CSTRING rsi, "() "
    call rbt_append_cstr
    mov rdi, rax
.rmv_no_name:
    CSTRING rsi, "got multiple values for argument '"
    call rbt_append_cstr
    mov rdi, rax
    mov rsi, [rbp - RUK_NAME]
    lea rsi, [rsi + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "'"
    call rbt_append_cstr

    mov rdi, [rbp - RUK_FRAME_P]
    call frame_free
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - RUK_BUF]
    call set_exception
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_multiple_values

;; ============================================================================
;; exc_kw_family(rdi = exception type) -> rax = 0 none, 1 AttributeError,
;;                                              2 ImportError, 3 NameError
;; ============================================================================
global exc_kw_family
DEF_FUNC exc_kw_family, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    lea rsi, [rel exc_AttributeError_type]
    call type_is_subtype
    test eax, eax
    jnz .ekf_attr
    mov rdi, rbx
    extern exc_ImportError_type
    lea rsi, [rel exc_ImportError_type]
    call type_is_subtype
    test eax, eax
    jnz .ekf_import
    mov rdi, rbx
    extern exc_NameError_type
    lea rsi, [rel exc_NameError_type]
    call type_is_subtype
    test eax, eax
    jnz .ekf_name
    xor eax, eax
    pop rbx
    leave
    ret
.ekf_attr:
    mov eax, 1
    pop rbx
    leave
    ret
.ekf_import:
    mov eax, 2
    pop rbx
    leave
    ret
.ekf_name:
    mov eax, 3
    pop rbx
    leave
    ret
END_FUNC exc_kw_family

extern clinic_bind
CLINIC_SPEC ekb_attribute, "AttributeError", 0, 0, 0, 0, "name", "obj"
CLINIC_SPEC ekb_import, "ImportError", 0, 0, 0, 0, "name", "path", "name_from"
CLINIC_SPEC ekb_name, "NameError", 0, 0, 0, 0, "name"

;; ============================================================================
;; exc_bind_keywords(rdi = the family exc_kw_family answers, rsi = args,
;;                   rdx = nargs, keyword values included, rcx = three slots,
;;                   r8 = the exception type) -> rax = how many are positional
;; Fails: -1
;;
;; Consumes kw_names_pending.  The slots take the family's keywords, borrowed,
;; in the order its spec below names them; one not given stays 0.
;; ============================================================================
EKB_NPOS  equ 8
EKB_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC exc_bind_keywords, EKB_FRAME
    mov [rbp - EKB_NPOS], rdx
    xor r9d, r9d
    mov [rcx], r9
    mov [rcx + 8], r9
    mov [rcx + 16], r9
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .bound
    mov r9, [rax + PyTupleObject.ob_size]
    sub rdx, r9
    mov [rbp - EKB_NPOS], rdx
    test rdi, rdi
    jz .none_taken
    lea rsi, [rsi + rdx*8]
    lea rdx, [rel ekb_attribute]
    cmp edi, 2
    jb .bind
    lea rdx, [rel ekb_import]
    je .bind
    lea rdx, [rel ekb_name]
.bind:
    mov rdi, rsi                ; the keyword values alone
    mov rsi, r9
    call clinic_bind
    ERR_M1 .failed
.bound:
    mov rax, [rbp - EKB_NPOS]
    leave
    ret
.none_taken:
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rsi, [r8 + PyTypeObject.tp_name]
    call exc_set_no_keywords
.failed:
    mov rax, -1
    leave
    ret
END_FUNC exc_bind_keywords

;; ============================================================================
;; exc_set_no_keywords(rsi = type name C str) -> 0
;; ============================================================================
ERB_BUF   equ 192
ERB_FRAME equ 192           ; + 0 pushes = 192, 16-aligned
DEF_FUNC exc_set_no_keywords, ERB_FRAME
    lea rdi, [rbp - ERB_BUF]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "() takes no keyword arguments"
    call rbt_append_cstr
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - ERB_BUF]
    call set_exception
    leave
    ret
END_FUNC exc_set_no_keywords

;; ============================================================================
;; exc_store_named(rdi = exc, rsi = family (1=Attr, 2=Import, 3=Name),
;;                 rdx = v1 ('name') or 0, rcx = v2 ('obj'/'path') or 0,
;;                 r8 = v3 ('name_from') or 0) -> void
;;
;; One that is 0 is left out, and reads as None.
;; ============================================================================
ESN_EXC   equ 8
ESN_FAM   equ 16
ESN_V1    equ 24
ESN_V2    equ 32
ESN_V3    equ 40
ESN_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
global exc_store_named
DEF_FUNC exc_store_named, ESN_FRAME
    mov [rbp - ESN_EXC], rdi
    mov [rbp - ESN_FAM], rsi
    mov [rbp - ESN_V1], rdx
    mov [rbp - ESN_V2], rcx
    mov [rbp - ESN_V3], r8

    CSTRING rsi, "name"
    call exc_store_field
    cmp qword [rbp - ESN_FAM], 3
    je .done
    CSTRING rsi, "path"
    CSTRING rcx, "obj"
    cmp qword [rbp - ESN_FAM], 1
    cmove rsi, rcx
    mov rdi, [rbp - ESN_EXC]
    mov rdx, [rbp - ESN_V2]
    call exc_store_field
    cmp qword [rbp - ESN_FAM], 2
    jne .done
    CSTRING rsi, "name_from"
    mov rdi, [rbp - ESN_EXC]
    mov rdx, [rbp - ESN_V3]
    call exc_store_field
.done:
    leave
    ret
END_FUNC exc_store_named

;; ============================================================================
;; exc_store_field(rdi = exc, rsi = a name, a C string, rdx = a Value, or 0 to
;;                 have none) -> nothing
;; ============================================================================
ESF_EXC   equ 8
ESF_VAL   equ 16
ESF_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL exc_store_field, ESF_FRAME
    push rbx
    mov [rbp - ESF_EXC], rdi
    mov [rbp - ESF_VAL], rdx
    mov rdi, rsi
    call str_intern_cstr
    mov rbx, rax
    mov rsi, rax
    mov rdi, [rbp - ESF_EXC]
    mov rdx, [rbp - ESF_VAL]
    test rdx, rdx
    jz .absent
    xor ecx, ecx
    call exc_setattr            ; err: none of them is a checked field
    jmp .stored
.absent:
    mov rdi, [rdi + PyExceptionObject.exc_dict]
    test rdi, rdi
    jz .stored
    extern dict_del_opt
    call dict_del_opt           ; err: a str key; -1 is that it was not there
.stored:
    mov rdi, rbx
    call obj_decref
    pop rbx
    leave
    ret
END_FUNC exc_store_field

;; ============================================================================
;; exc_set_import(rdi = type, rsi = msg C str, rdx = name or 0,
;;                rcx = path or 0, r8 = own_name_path) -> 0
;; ============================================================================
global exc_set_import
DEF_FUNC exc_set_import
    mov r9, r8                  ; own_name_path
    xor r8d, r8d                ; name_from = 0 (None)
    leave
    jmp exc_set_import_from
END_FUNC exc_set_import

;; ============================================================================
;; exc_set_import_from(rdi = type, rsi = msg C str, rdx = name or 0,
;;                     rcx = path or 0, r8 = name_from or 0,
;;                     r9 = own_name_path) -> 0
;; ============================================================================
ERI_NAME  equ 8
ERI_PATH  equ 16
ERI_FROM  equ 24
ERI_OWN   equ 32
ERI_FRAME equ 48                ; + 0 pushes = 48, 16-aligned
global exc_set_import_from
DEF_FUNC exc_set_import_from, ERI_FRAME
    mov [rbp - ERI_NAME], rdx
    mov [rbp - ERI_PATH], rcx
    mov [rbp - ERI_FROM], r8
    mov [rbp - ERI_OWN], r9
    call exc_from_cstr
    test rax, rax
    jz .eri_oom
    mov rdi, rax
    push rax
    sub rsp, 8
    mov esi, 2                  ; ImportError family: name, path, name_from
    mov rdx, [rbp - ERI_NAME]
    mov rcx, [rbp - ERI_PATH]
    mov r8, [rbp - ERI_FROM]
    call exc_store_named
    add rsp, 8
    pop rdi
    cmp qword [rbp - ERI_OWN], 0
    je .eri_raise
    push rdi
    sub rsp, 8
    mov rdi, [rbp - ERI_NAME]
    test rdi, rdi
    jz .eri_drop_path
    call obj_decref
.eri_drop_path:
    mov rdi, [rbp - ERI_PATH]
    test rdi, rdi
    jz .eri_dropped
    call obj_decref
.eri_dropped:
    add rsp, 8
    pop rdi
.eri_raise:
    call exc_install
    xor eax, eax
    leave
    ret
.eri_oom:
    xor edi, edi
    jmp .eri_raise
END_FUNC exc_set_import_from

;; ============================================================================
;; exc_set_name_error(rdi = type, rsi = msg C str, rdx = name str or 0) -> 0
;; Creates a NameError/UnboundLocalError and stores .name (borrowed, or None).
;; ============================================================================
ENE_NAME  equ 8
ENE_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
global exc_set_name_error
DEF_FUNC exc_set_name_error, ENE_FRAME
    mov [rbp - ENE_NAME], rdx
    call exc_from_cstr
    test rax, rax
    jz .ene_oom
    mov rdi, rax
    push rax
    sub rsp, 8
    mov esi, 3                  ; NameError family: name
    mov rdx, [rbp - ENE_NAME]
    xor ecx, ecx
    xor r8d, r8d
    call exc_store_named
    add rsp, 8
    pop rdi
    call exc_install
    xor eax, eax
    leave
    ret
.ene_oom:
    xor edi, edi
    call exc_install
    xor eax, eax
    leave
    ret
END_FUNC exc_set_name_error

;; ============================================================================
;; set_not_callable_error(rdi = Value) -> void
;; Installs TypeError: "'<type>' object is not callable", adding
;; ". Did you mean: '<name>.<name>(...)'?" when calling a module whose
;; attribute with the same name as __name__ is callable.
;; ============================================================================
SNC_VAL   equ 8
SNC_KEY   equ 16
SNC_NAME  equ 24
SNC_ATTR  equ 32
SNC_BUF   equ 320
SNC_FRAME equ 320               ; + 2 pushes = 336, 16-aligned
global set_not_callable_error
DEF_FUNC set_not_callable_error, SNC_FRAME
    push rbx
    push r12
    mov [rbp - SNC_VAL], rdi
    mov qword [rbp - SNC_NAME], 0
    mov qword [rbp - SNC_ATTR], 0

    V_TEST_PTR rdi, rax
    ja .snc_plain
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel module_type]
    cmp rax, rcx
    je .snc_is_mod
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jz .snc_plain
.snc_is_mod:
    mov rbx, [rbp - SNC_VAL]
    mov r12, [rbx + PyModuleObject.mod_dict]
    test r12, r12
    jz .snc_plain
    CSTRING rdi, "__name__"
    call str_from_cstr_heap
    test rax, rax
    jz .snc_plain
    mov [rbp - SNC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    call dict_get               ; err: cleared below if lookup raised
    mov [rbp - SNC_NAME], rax
    mov rdi, [rbp - SNC_KEY]
    call obj_decref
    cmp qword [gs:ThreadState.current_exception], 0
    jne .snc_clear_and_plain
    mov rax, [rbp - SNC_NAME]
    test rax, rax
    jz .snc_plain
    V_TEST_PTR rax, rcx
    ja .snc_drop_plain
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel str_type]
    cmp rcx, rdx
    jne .snc_drop_plain
    mov rcx, [rax + PyStrObject.ob_size]
    test rcx, rcx
    jz .snc_drop_plain
    cmp rcx, 80
    ja .snc_drop_plain
    ; Look up module.<__name__> in mod_dict.
    mov rdi, r12
    mov rsi, rax
    call dict_get               ; err: cleared below if lookup raised
    mov [rbp - SNC_ATTR], rax
    cmp qword [gs:ThreadState.current_exception], 0
    jne .snc_clear_and_plain
    mov rax, [rbp - SNC_ATTR]
    test rax, rax
    jz .snc_drop_plain
    V_TEST_PTR rax, rcx
    ja .snc_drop_plain
    mov rcx, [rax + PyObject.ob_type]
    cmp qword [rcx + PyTypeObject.tp_call], 0
    je .snc_drop_plain

    ; Guard stack buffer size against long ModuleType subclass names.
    mov rcx, [rbx + PyObject.ob_type]
    mov rdi, [rcx + PyTypeObject.tp_name]
    extern ap_strlen
    call ap_strlen
    cmp rax, 80
    ja .snc_drop_plain

    ; Build "'<tp_name>' object is not callable. Did you mean: '<n>.<n>(...)'?"
    lea rdi, [rbp - SNC_BUF]
    CSTRING rsi, "'"
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbx + PyObject.ob_type]
    mov rsi, [rcx + PyTypeObject.tp_name]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "' object is not callable. Did you mean: '"
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - SNC_NAME]
    lea rsi, [rcx + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "."
    call rbt_append_cstr
    mov rdi, rax
    mov rcx, [rbp - SNC_NAME]
    lea rsi, [rcx + PyStrObject.data]
    call rbt_append_cstr
    mov rdi, rax
    CSTRING rsi, "(...)'?"
    call rbt_append_cstr
    lea rdi, [rel exc_TypeError_type]
    lea rsi, [rbp - SNC_BUF]
    call set_exception
    mov rdi, [rbp - SNC_ATTR]
    DECREF_V rdi, rcx
    mov rdi, [rbp - SNC_NAME]
    call obj_decref
    pop r12
    pop rbx
    leave
    ret

.snc_clear_and_plain:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    test rdi, rdi
    jz .snc_drop_plain
    call obj_decref
.snc_drop_plain:
    mov rdi, [rbp - SNC_ATTR]
    test rdi, rdi
    jz .snc_drop_name
    DECREF_V rdi, rcx
.snc_drop_name:
    mov rdi, [rbp - SNC_NAME]
    test rdi, rdi
    jz .snc_plain
    DECREF_V rdi, rcx
.snc_plain:
    CSTRING rdi, `'\x01' object is not callable`
    mov rsi, [rbp - SNC_VAL]
    extern set_type_error_with_name
    call set_type_error_with_name
    pop r12
    pop rbx
    leave
    ret
END_FUNC set_not_callable_error
