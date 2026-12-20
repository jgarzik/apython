; exception.asm - Exception type objects and exception object creation
;
; Provides:
;   - PyTypeObject singletons for all standard Python exception types
;   - exc_new(type, msg_str) -> PyExceptionObject*
;   - exc_from_cstr(type, msg_cstr) -> PyExceptionObject*
;   - exc_isinstance(exc, type) -> bool (walks tp_base chain)
;   - exception_type_table[] for EXC_* ID -> PyTypeObject* lookup
;
; Exception hierarchy (simplified):
;   BaseException
;     Exception
;       TypeError, ValueError, RuntimeError, NotImplementedError,
;       LookupError (KeyError, IndexError),
;       ArithmeticError (ZeroDivisionError, OverflowError),
;       AttributeError, NameError, StopIteration,
;       AssertionError, OSError, RecursionError, UnicodeError

%include "macros.inc"
%include "object.inc"

extern set_type_error_with_name
extern dict_get_mro
extern dict_get
extern dict_set
extern dict_del_opt
extern type_lookup_cached
extern set_exception
extern type_is_subtype
extern exc_repr
extern exc_str
extern traceback_type
extern type_number_methods

extern gc_alloc
extern gc_track
extern gc_dealloc
extern str_from_cstr_heap
extern obj_decref
extern obj_incref
extern str_type
extern type_getattr
extern type_repr
extern type_type
extern tuple_new
extern tuple_type
extern str_data_cmp
extern dict_new
extern eg_dealloc
extern exc_BaseExceptionGroup_type

;; ============================================================================
;; exc_new(PyTypeObject *type, PyObject *msg_str, int msg_tag) -> PyExceptionObject*
;; Creates a new exception with given type and message string.
;; msg_str and type are both INCREFed.
;; rdx = msg_tag (heap ptr for heap objs, int immediate for ints, 0 for NULL).
;; ============================================================================
EN_EXC equ 8
EN_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC exc_new, EN_FRAME
    push rbx
    push r12
    push r13

    mov rbx, rdi            ; type
    mov r12, rsi            ; msg Value (0 = no message)

    ; Allocate exception object (GC-tracked), at the TYPE's size rather than
    ; at the base layout's.
    ;
    ; A fixed PyExceptionObject_size is right for the sixty-nine builtins and
    ; wrong for anything wider.  BaseExceptionGroup carries eg_exceptions past
    ; the end of that layout, so a group reaching here -- which is what
    ; `super().__new__(cls, msg, excs)` in an ExceptionGroup subclass does,
    ; through BaseException.__new__ -- was allocated eight bytes short and
    ; eg_split read the field off the end of the block.  A subclass with
    ; __slots__ is the same shape: type_from_parts puts them after
    ; tp_basicsize, which this was not consulting.
    ;
    ; Floored at the base size, because a type whose tp_basicsize is somehow
    ; smaller must still have room for the fields zeroed below.
    mov edi, PyExceptionObject_size
    mov rax, [rbx + PyTypeObject.tp_basicsize]
    cmp rax, rdi
    cmovg rdi, rax
    mov rsi, rbx               ; type
    call gc_alloc
    ; gc_alloc initializes ob_ref_local=1, ob_tid, and ob_type, but does not
    ; incref the type.  Builtin exception types are immortal, whereas user
    ; exception subclasses are heap types that must be kept alive by their
    ; instances so GC cannot collect the class out from under them.
    INCREF rbx
    mov [rax + PyExceptionObject.exc_type], rbx
    mov [rax + PyExceptionObject.exc_value], r12
    mov qword [rax + PyExceptionObject.exc_tb], 0
    mov qword [rax + PyExceptionObject.exc_context], 0
    mov qword [rax + PyExceptionObject.exc_cause], 0
    mov qword [rax + PyExceptionObject.exc_args], 0
    mov qword [rax + PyExceptionObject.exc_dict], 0
    mov qword [rax + PyExceptionObject.exc_suppress], 0
    mov qword [rax + PyExceptionObject.exc_fields], 0
    mov r13, rax
    mov rdi, rax
    extern exc_tail_zero
    call exc_tail_zero
    mov rax, r13

    ; INCREF the message
    INCREF_V r12, r13

    ; Create args tuple: (msg,) if msg present, else ()
    mov [rbp - EN_EXC], rax   ; save exc
    test r12, r12             ; a NULL Value is 0 and no real Value is
    jz .empty_args
    mov edi, 1
    call tuple_new
    INCREF_V r12, r13
    mov r8, [rax + PyTupleObject.ob_item]
    mov [r8], r12
    jmp .set_args
.empty_args:
    xor edi, edi
    call tuple_new
.set_args:
    mov rcx, [rbp - EN_EXC]
    mov [rcx + PyExceptionObject.exc_args], rax

    ; Track in GC
    mov rdi, rcx
    call gc_track

    mov rax, [rbp - EN_EXC]

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC exc_new

;; ============================================================================
;; exc_is_exception(rdi = object) -> eax 0/1
;; True when the object is an instance of BaseException, i.e. when reading
;; PyExceptionObject.exc_context off it is defined.
;; ============================================================================
DEF_FUNC_BARE_LOCAL exc_is_exception
    V_TEST_PTR rdi, rax
    ja .nope
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel exc_BaseException_type]
    jmp type_is_subtype
.nope:
    xor eax, eax
    ret
END_FUNC exc_is_exception

;; ============================================================================
;; exc_set_context(rdi = new exception, rsi = exception being handled) -> void
;; Implements CPython's implicit chaining: the exception raised while another
;; is being handled gets that one as its __context__.  The chain is first
;; scanned for `new` so a re-raise cannot make it point at itself.
;; ============================================================================
ESC_NEW equ 8
ESC_OLD equ 16
ESC_FRAME equ 16            ; + 0 pushes = 16
DEF_FUNC exc_set_context, ESC_FRAME
    cmp rdi, rsi
    je .esc_done
    mov [rbp - ESC_NEW], rdi
    mov [rbp - ESC_OLD], rsi
    call exc_is_exception
    test eax, eax
    jz .esc_done
    mov rdi, [rbp - ESC_OLD]
    call exc_is_exception
    test eax, eax
    jz .esc_done

    mov rdi, [rbp - ESC_NEW]
    mov rsi, [rbp - ESC_OLD]
    ; Break an existing link back to `new` so the chain stays acyclic -- and
    ; do not HANG on a cycle that is already there.  `ex.__context__ = ex` is
    ; a legal assignment, and this walked the resulting chain for ever;
    ; CPython's test_exceptions has two tests named for not hanging on exactly
    ; that (issue 25782).  Floyd's tortoise and hare, as _PyErr_SetObject
    ; does it: the tortoise moves every other step, and meeting it means the
    ; whole path has been visited and checked.
    mov rax, rsi                ; the hare
    mov r8, rsi                 ; the tortoise
    xor r9d, r9d                ; ...which moves on every other turn
.esc_scan:
    mov rcx, [rax + PyExceptionObject.exc_context]
    test rcx, rcx
    jz .esc_link
    cmp rcx, rdi
    je .esc_unlink
    mov rax, rcx
    cmp rax, r8
    je .esc_link                ; a cycle that was already there
    test r9d, r9d
    jz .esc_next
    mov r8, [r8 + PyExceptionObject.exc_context]
.esc_next:
    xor r9d, 1
    jmp .esc_scan

.esc_unlink:
    mov qword [rax + PyExceptionObject.exc_context], 0
    push rdi
    push rsi
    mov rdi, rcx
    call obj_decref
    pop rsi
    pop rdi

.esc_link:
    ; Drop whatever context `new` already had, then take a reference to `old`.
    mov rax, [rdi + PyExceptionObject.exc_context]
    test rax, rax
    jz .esc_store
    push rdi
    push rsi
    mov rdi, rax
    call obj_decref
    pop rsi
    pop rdi
.esc_store:
    INCREF rsi
    mov [rdi + PyExceptionObject.exc_context], rsi
.esc_done:
    leave
    ret
END_FUNC exc_set_context

;; ============================================================================
;; set_key_error(rdi = key Value) -> rax = 0, always, with it pending
;; CPython reports the missing key itself as the exception's single argument,
;; so that KeyError('k') and str(e) == "'k'" carry which key was absent.
;; ============================================================================
global set_key_error
DEF_FUNC set_key_error
    mov rsi, rdi                ; exc_new takes the message as a Value
    lea rdi, [rel exc_KeyError_type]
    xor edx, edx
    call exc_new
    mov rdi, rax
    extern exc_install
    call exc_install
    xor eax, eax
    leave
    ret
END_FUNC set_key_error

;; ============================================================================
;; exc_from_cstr(PyTypeObject *type, const char *msg) -> PyExceptionObject*
;; Creates exception with a C string message (converted to PyStrObject).
;; ============================================================================
EFC_RES   equ 8             ; the new exception, across the decref
EFC_FRAME equ 8             ; + 1 push = 16, 16-aligned
DEF_FUNC exc_from_cstr, EFC_FRAME
    push rbx

    mov rbx, rdi            ; save type

    ; Convert C string to PyStrObject (heap — stored in exception struct)
    mov rdi, rsi
    call str_from_cstr_heap
    ; rax = str obj (refcnt=1)

    ; Now create exception: exc_new(type, str, heap ptr)
    mov rdi, rbx
    mov rsi, rax
    call exc_new
    ; rax = exception obj
    ; exc_new INCREFs the str, so we need to DECREF our copy
    mov [rbp - EFC_RES], rax
    mov rdi, [rax + PyExceptionObject.exc_value]
    DECREF_V rdi, rsi
    mov rax, [rbp - EFC_RES]

    pop rbx
    leave
    ret
END_FUNC exc_from_cstr

;; ============================================================================
;; exc_dealloc(rdi = PyExceptionObject*) -> void
;; Free exception and DECREF its fields.
;; ============================================================================
ED_TYPE  equ 8
ED_FRAME equ 24                    ; + 1 push = 32, so rsp is 16-aligned
DEF_FUNC exc_dealloc, ED_FRAME
    push rbx

    mov rbx, rdi

    ; UNTRACK FIRST, which is the first line of CPython's
    ; BaseException_dealloc and was the last thing here.  Everything below
    ; releases a field, and a release runs arbitrary code -- a __del__, a
    ; container teardown, an allocation that trips a collection -- with this
    ; object at refcount 0 and still on a generation list.  The collector
    ; then sees it as garbage, clears and frees it, and gc_dealloc below
    ; untracks a block that is no longer ours: a SIGSEGV in gc_list_remove
    ; with nothing on the stack to connect it to the exception.  It surfaced
    ; when AttributeError started carrying `.obj`, because that is what first
    ; put an arbitrary object in an exception's dict.
    extern gc_untrack
    call gc_untrack

    ; XDECREF exc_value (tag-aware: may be SmallInt)
    mov rdi, [rbx + PyExceptionObject.exc_value]
    XDECREF_V rdi, rsi
.no_value:

    ; XDECREF exc_tb
    mov rdi, [rbx + PyExceptionObject.exc_tb]
    test rdi, rdi
    jz .no_tb
    call obj_decref
.no_tb:

    ; XDECREF exc_context
    mov rdi, [rbx + PyExceptionObject.exc_context]
    test rdi, rdi
    jz .no_context
    call obj_decref
.no_context:

    ; XDECREF exc_cause
    mov rdi, [rbx + PyExceptionObject.exc_cause]
    test rdi, rdi
    jz .no_cause
    call obj_decref
.no_cause:

    ; XDECREF exc_args
    mov rdi, [rbx + PyExceptionObject.exc_args]
    test rdi, rdi
    jz .no_args
    call obj_decref
.no_args:

    ; XDECREF exc_dict
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    test rdi, rdi
    jz .no_dict
    call obj_decref
.no_dict:
    mov rdi, [rbx + PyExceptionObject.exc_fields]
    test rdi, rdi
    jz .no_fields
    call obj_decref
.no_fields:
    mov rdi, rbx
    extern exc_tail_clear
    call exc_tail_clear

    ; Save ob_type before freeing: gc_dealloc reads it, then frees.  A frame
    ; slot rather than a push, so both calls below stay 16-aligned.
    mov rax, [rbx + PyObject.ob_type]
    mov [rbp - ED_TYPE], rax

    ; Free the object (GC-aware)
    mov rdi, rbx
    call gc_dealloc

    ; Release the class AFTER the instance, the order instance_dealloc uses.
    mov rdi, [rbp - ED_TYPE]
    call obj_decref

    pop rbx
    leave
    ret
END_FUNC exc_dealloc

;; ============================================================================
;; exc_getattr(PyExceptionObject *exc, PyStrObject *name) -> PyObject* or NULL
;; Handle attribute access on exception objects: args, __context__, __cause__, etc.
;; ============================================================================
DEF_FUNC_BARE exc_getattr
    xor edx, edx
    xor ecx, ecx
    jmp exc_getattr_where
END_FUNC exc_getattr

;; exc_getattr_where(rdi = exception, rsi = name, rdx = origin out or 0,
;;                   rcx = allow unbound methods) -> Value, or 0
EGW_ORIGIN equ 8
EGW_UNBND  equ 16
EGW_FRAME  equ 16               ; + 4 pushes = 48, 16-aligned
DEF_FUNC exc_getattr_where, EGW_FRAME
    push rbx
    push r12
    push r13
    push r14

    mov [rbp - EGW_ORIGIN], rdx ; save origin-out ptr for .found_in_dict
    mov [rbp - EGW_UNBND], rcx
    test rdx, rdx
    jz .egw_no_origin
    mov qword [rdx], 0
.egw_no_origin:
    mov rbx, rdi            ; exc
    mov r12, rsi            ; name str
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_OSERROR_SUBCLASS
    jz .exc_attr
    mov r13, rcx
    mov r14, rdx
    lea rdi, [r12 + PyStrObject.data]
    extern oserror_is_field
    call oserror_is_field
    test eax, eax
    jz .exc_attr
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r14
    mov rcx, r13
    extern instance_getattr_default
    call instance_getattr_default ; err: forward the result
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.exc_attr:
    ; Compare attribute name
    lea rdi, [r12 + PyStrObject.data]

    ; Check "args"
    CSTRING rsi, "args"
    call str_data_cmp
    test eax, eax
    jz .get_args

    ; Check "__context__"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__context__"
    call str_data_cmp
    test eax, eax
    jz .get_context

    ; Check "__cause__"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__cause__"
    call str_data_cmp
    test eax, eax
    jz .get_cause

    ; Check "__suppress_context__"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__suppress_context__"
    call str_data_cmp
    test eax, eax
    jz .get_suppress

    ; Check "__traceback__"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__traceback__"
    call str_data_cmp
    test eax, eax
    jz .get_tb

    ; Check "value" (for StopIteration.value).  Only StopIteration has it; on
    ; any other exception (such as pickle._Stop) `value` is an ordinary
    ; instance attribute in exc_dict.
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "value"
    call str_data_cmp
    test eax, eax
    jnz .not_value
    mov rdi, rbx
    lea rsi, [rel exc_StopIteration_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .not_value
    mov rdi, rbx
    mov rsi, r12
    call exc_has_member
    test eax, eax
    jnz .get_value
.not_value:

    ; UnicodeEncodeError's and UnicodeDecodeError's five, which are their
    ; whole point: an error handler is given the exception and reads the span
    ; it has to replace out of it.  They are not fields either -- args is
    ; (encoding, object, start, end, reason), which is the shape both the
    ; message builder and lib/_codecs already assume -- so reading them back
    ; out keeps one source of truth and needs no five-argument constructor.
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "encoding"
    xor r14d, r14d
    call str_data_cmp
    test eax, eax
    jz .uni_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "object"
    mov r14d, 1
    call str_data_cmp
    test eax, eax
    jz .uni_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "start"
    mov r14d, 2
    call str_data_cmp
    test eax, eax
    jz .uni_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "end"
    mov r14d, 3
    call str_data_cmp
    test eax, eax
    jz .uni_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "reason"
    mov r14d, 4
    call str_data_cmp
    test eax, eax
    jz .uni_attr
    jmp .not_unicode_attr

.uni_attr:
    mov rdi, rbx

    lea rsi, [rel exc_UnicodeError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .not_unicode_attr
    mov rdi, rbx
    mov rsi, r12
    call exc_has_member         ; UnicodeError itself has none of them
    test eax, eax
    jz .not_syntax_attr
    ; An explicit assignment wins, as it does for SyntaxError's.
    mov rdi, rbx
    mov rsi, r12
    call exc_field
    test rax, rax
    jnz .found_in_dict
.uni_from_args:
    ; A TRANSLATE error has four arguments, not five: there is no codec, so
    ; args is (object, start, end, reason).  Reading it at the five-argument
    ; offsets made UnicodeTranslateError("ab", 0, 1, "r").object answer 0 and
    ; .end answer "r" -- which is what every error handler reads to find the
    ; span it must replace, so a translate error's handler got nonsense.
    mov rdi, rbx
    lea rsi, [rel exc_UnicodeTranslateError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .uni_have_index
    test r14d, r14d
    jz .return_none             ; no `encoding` on a translate error
    dec r14d
.uni_have_index:
    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .return_none
    movsxd rcx, r14d
    cmp [rax + PyTupleObject.ob_size], rcx
    jle .return_none
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rax, [rdx + rcx*8]
    INCREF_V rax, rdx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_unicode_attr:

    ; SyntaxError's seven attributes.  They are not fields: they live in the
    ; args tuple CPython puts them in -- args = (msg, (filename, lineno,
    ; offset, text, end_lineno, end_offset)) -- so reading them back out of it
    ; keeps one source of truth, and an exception built by hand with the same
    ; args answers the same way.  r14d carries which one: 0 is the message and
    ; 1..6 index the location tuple.
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "msg"
    xor r14d, r14d
    call str_data_cmp
    test eax, eax
    jz .syn_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "filename"
    mov r14d, 1
    call str_data_cmp
    test eax, eax
    jz .syn_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "lineno"
    mov r14d, 2
    call str_data_cmp
    test eax, eax
    jz .syn_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "offset"
    mov r14d, 3
    call str_data_cmp
    test eax, eax
    jz .syn_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "text"
    mov r14d, 4
    call str_data_cmp
    test eax, eax
    jz .syn_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "end_lineno"
    mov r14d, 5
    call str_data_cmp
    test eax, eax
    jz .syn_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "end_offset"
    mov r14d, 6
    call str_data_cmp
    test eax, eax
    jz .syn_attr
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "print_file_and_line"
    mov r14d, 7
    call str_data_cmp
    test eax, eax
    jz .syn_attr
    jmp .not_syntax_attr

.syn_attr:
    mov rdi, rbx
    lea rsi, [rel exc_SyntaxError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .not_syntax_attr
    mov rdi, rbx
    mov rsi, r12
    call exc_has_member         ; a subclass may say otherwise
    test eax, eax
    jz .not_syntax_attr
    ; An explicit `e.lineno = 3` wins, the way .get_code lets one win.
    mov rdi, rbx
    mov rsi, r12
    call exc_field
    test rax, rax
    jnz .found_in_dict
    cmp r14d, 7
    je .return_none
    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .return_none
    test r14d, r14d
    jnz .syn_loc
    cmp qword [rax + PyTupleObject.ob_size], 1
    jl .return_none
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rax, [rcx]
    jmp .syn_have
.syn_loc:
    ; Anything short of a tuple or list in args[1] means the attribute is absent,
    ; which is None -- `SyntaxError('boom')` has a msg and no location.
    cmp qword [rax + PyTupleObject.ob_size], 2
    jl .return_none
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rax, [rcx + 8]
    V_TEST_PTR rax, rcx
    ja .return_none
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    je .syn_loc_seq
    extern list_type
    IS_TYPE rcx, list_type
    jne .return_none
.syn_loc_seq:                   ; the two keep ob_size and ob_item alike
    movsxd rcx, r14d
    cmp [rax + PyTupleObject.ob_size], rcx
    jl .return_none
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rax, [rdx + rcx*8 - 8]
.syn_have:
    INCREF_V rax, rdx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.not_syntax_attr:
    ; Walk the full MRO first (matching PyObject_GenericGetAttr): data
    ; descriptors win immediately; non-data class attrs yield to exc_dict;
    ; class mutations during an exc_dict probe cannot alter what MRO saw.
    mov r13, [rbx + PyObject.ob_type]   ; origin
    mov r14, r13                        ; walker
.eg_type_walk:
    test r14, r14
    jz .check_exc_dict
    mov rdi, [r14 + PyTypeObject.tp_dict]
    test rdi, rdi
    jz .eg_type_next
    mov rsi, r12
    call dict_get_mro
    test rax, rax
    jz .eg_type_next
    ; A descriptor whose getter is exc_getattr is one of the members, which is
    ; what was assigned or a default of .not_found's.
    V_TEST_PTR rax, rdx
    ja .eg_type_found
    mov rcx, rax
    GETSET_OF rcx, .eg_type_found
    CMP_SYM qword [rcx + PyGetSetDescrObject.gs_get], exc_getattr
    jne .eg_type_found
    mov rdi, rax
    call obj_decref
    mov rdi, rbx
    mov rsi, r12
    call exc_field
    test rax, rax
    jnz .found_in_dict
    jmp .not_found
.eg_type_next:
    MRO_NEXT r14, r13
    jmp .eg_type_walk

.eg_type_found:
    mov r13, rax
    V_TEST_PTR r13, rdx
    ja .eg_try_dict_over_type
    mov rdi, r13
    extern attr_is_data_descr
    call attr_is_data_descr
    test eax, eax
    mov rax, r13
    jnz .found_in_type
.eg_try_dict_over_type:
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    test rdi, rdi
    jz .eg_use_type
    mov rsi, r12
    call dict_get
    ERR_PENDING .eg_drop_r13_miss
    test rax, rax
    jz .eg_use_type
    mov r14, rax
    mov rdi, r13
    DECREF_V rdi, rcx
    mov rax, r14
    jmp .found_in_dict
.eg_drop_r13_miss:
    mov rdi, r13
    DECREF_V rdi, rcx
    jmp .eg_really_not_found
.eg_use_type:
    mov rax, r13
    jmp .found_in_type

.check_exc_dict:
    ; Check exc_dict for custom instance attributes
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    test rdi, rdi
    jz .not_found
    mov rsi, r12
    call dict_get
    ERR_PENDING .eg_really_not_found
    test rax, rax
    jnz .found_in_dict

.not_found:
    ; AttributeError's .name and .obj, and ImportError's .name and .path, are
    ; C members in CPython: unset they read as None, not as a miss.  Only the
    ; DEFAULT is answered here -- a raise site that fills one puts it in
    ; exc_fields, which the walk above has already consulted.
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "name"
    call str_data_cmp
    test eax, eax
    jz .eg_name_default
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "obj"
    call str_data_cmp
    test eax, eax
    jz .eg_attr_default
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "path"
    call str_data_cmp
    test eax, eax
    jz .eg_import_default
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "name_from"
    call str_data_cmp
    test eax, eax
    jz .eg_import_default
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "msg"
    call str_data_cmp
    test eax, eax
    jz .eg_import_msg
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "code"
    call str_data_cmp
    test eax, eax
    jz .eg_system_exit_code
    jmp .eg_miss

.eg_system_exit_code:
    ; SystemExit.code default when neither the MRO nor exc_fields overrides it:
    ; args[0] when len(args) == 1, the whole args tuple when len(args) > 1,
    ; and None when args is empty.
    mov rdi, rbx
    lea rsi, [rel exc_SystemExit_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .eg_miss
    jmp .code_from_args

.eg_import_msg:
    ; ImportError.msg, a C member in CPython: args[0] when there is exactly
    ; one argument, else None.  An assigned msg is in exc_fields, found above.
    ; numpy's import-time fallback reads it off the ImportError it catches.
    mov rdi, rbx
    lea rsi, [rel exc_ImportError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jz .eg_miss
    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .return_none
    cmp qword [rax + PyTupleObject.ob_size], 1
    jne .return_none
    mov rax, [rax + PyTupleObject.ob_item]
    mov rax, [rax]
    INCREF_V rax, rcx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.eg_name_default:
    ; `name` belongs to AttributeError, NameError, and ImportError.
    mov rdi, rbx
    lea rsi, [rel exc_AttributeError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jnz .return_none
    mov rdi, rbx
    lea rsi, [rel exc_NameError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jnz .return_none
.eg_import_default:
    mov rdi, rbx
    lea rsi, [rel exc_ImportError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jnz .return_none
    jmp .eg_miss

.eg_attr_default:
    mov rdi, rbx
    lea rsi, [rel exc_AttributeError_type]
    call exc_isinstance         ; err: a static type is never refused
    test eax, eax
    jnz .return_none

.eg_miss:
    mov rdi, rbx
    mov rsi, r12
    extern obj_generic_attr
    call obj_generic_attr
    test rax, rax
    jnz .found_in_dict
    ; Nothing anywhere: a class's __getattr__ is asked last, as on any
    ; other class.  Its answer is used as it is, never bound.
    mov rdi, rbx
    mov rsi, r12
    extern attr_ask_getattr
    call attr_ask_getattr       ; err: 0 with the hook's exception pending, returned as is
    test rax, rax
    jnz .found_in_dict
    cmp qword [gs:ThreadState.current_exception], 0
    jne .eg_really_not_found
    mov rcx, [rbp - EGW_ORIGIN]
    test rcx, rcx
    jz .eg_really_not_found
    mov qword [rcx], -1         ; exhaustive miss: do not re-walk MRO

.eg_really_not_found:
    RET_NULL
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.found_in_dict:
    ; Already owned from dict_get; mark as instance attribute so op_load_attr
    ; does not invoke the descriptor protocol on values held in exc_dict.
    mov rcx, [rbp - EGW_ORIGIN]
    test rcx, rcx
    jz .fid_ret
    mov qword [rcx], 1
.fid_ret:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.found_in_type:
    ; A plain function found on the class is a method and has to be bound;
    ; returning it raw made exc.method() call it with no self.  Descriptors
    ; are returned as they are, for LOAD_ATTR to unwrap -- except a getset
    ; descriptor, which nothing downstream calls: a Python mixin base hands
    ; its __dict__ and __weakref__ getsets down to the exception class, and
    ; `self.__dict__` came back as the descriptor object.  (The exception
    ; types' own getsets, whose getter is exc_getattr, were skipped by the
    ; walk above and never get here.)
    V_TEST_PTR rax, rdx
    ja .fit_raw
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, getset_descr_type
    je .fit_getset
    extern func_type
    lea rdx, [rel func_type]
    cmp rcx, rdx
    je .fit_bind
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jnz .fit_bind
.fit_raw:
    ; Already owned from dict_get_mro
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fit_getset:
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rsi, rbx
    extern getset_descr_get
    call getset_descr_get       ; err: 0 with the exception pending, passed on
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref             ; drop owned descriptor from dict_get_mro
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fit_bind:
    cmp qword [rbp - EGW_UNBND], 0
    je .fit_bind_it
    mov rcx, [rbp - EGW_ORIGIN]
    mov qword [rcx], 2          ; the caller pushes the two separately
    jmp .fit_raw
.fit_bind_it:
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rsi, rbx
    extern method_new
    call method_new
    mov rbx, rax
    add rsp, 8
    pop rdi
    call obj_decref             ; drop owned func from dict_get_mro
    mov rax, rbx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.get_args:
    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .return_empty_tuple
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.return_empty_tuple:
    xor edi, edi
    call tuple_new
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.code_from_args:
    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .return_none
    mov rcx, [rax + PyTupleObject.ob_size]
    test rcx, rcx
    jz .return_none
    cmp rcx, 1
    jne .code_tuple
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rax, [rcx]
    INCREF_V rax, rdx
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.code_tuple:
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.get_context:
    mov rax, [rbx + PyExceptionObject.exc_context]
    test rax, rax
    jz .return_none
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.get_suppress:
    mov rax, [rbx + PyExceptionObject.exc_suppress]
    test rax, rax
    jz .suppress_false
    extern bool_true
    lea rax, [rel bool_true]
    jmp .suppress_ret
.suppress_false:
    extern bool_false
    lea rax, [rel bool_false]
.suppress_ret:
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.get_cause:
    mov rax, [rbx + PyExceptionObject.exc_cause]
    test rax, rax
    jz .return_none
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.get_tb:
    mov rax, [rbx + PyExceptionObject.exc_tb]
    test rax, rax
    jz .return_none
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.get_value:
    ; `e.value = ...` overrides exc_args[0].
    mov rdi, rbx
    mov rsi, r12
    call exc_field
    test rax, rax
    jnz .found_in_dict
    ; Return exc_args[0] if args is non-empty, else None
    mov rax, [rbx + PyExceptionObject.exc_args]
    test rax, rax
    jz .return_none
    ; Check if tuple has at least 1 element
    cmp qword [rax + PyTupleObject.ob_size], 0
    je .return_none
    ; Return args[0] (as an instance value, never a class descriptor)
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rax, [rcx]
    INCREF_V rax, rdx
    jmp .found_in_dict

.return_none:
    LOAD_NONE rax
    INCREF rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC exc_getattr_where

;; exc_has_member(rdi = exception, rsi = an interned name) -> eax = 1 when its
;;   type has a member of that name that no subclass hides
DEF_FUNC_LOCAL exc_has_member
    mov rdi, [rdi + PyObject.ob_type]
    call type_lookup_cached
    V_TEST_PTR rax, rcx
    ja .none
    mov rdi, rax
    xor edx, edx
    GETSET_OF rax, .drop
    CMP_SYM qword [rax + PyGetSetDescrObject.gs_get], exc_getattr
    sete dl
.drop:
    push rdx
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rax
    leave
    ret
.none:
    xor eax, eax
    leave
    ret
END_FUNC exc_has_member

;; exc_field(rdi = exception, rsi = name) -> rax = what was assigned to that
;;   member, an owned Value, or 0
DEF_FUNC exc_field
    mov rdi, [rdi + PyExceptionObject.exc_fields]
    xor eax, eax
    test rdi, rdi
    jz .out
    call dict_get               ; err: a str key; 0 is that it was not there
.out:
    leave
    ret
END_FUNC exc_field

;; exc_set_field(rdi = exception, rsi = a member's name, rdx = a Value, or 0 to
;;               have none) -> nothing
ESF_NAME  equ 8
ESF_VAL   equ 16
ESF_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC exc_set_field, ESF_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - ESF_NAME], rsi
    mov [rbp - ESF_VAL], rdx
    mov rdi, [rbx + PyExceptionObject.exc_fields]
    test rdx, rdx
    jz .absent
    test rdi, rdi
    jnz .store
    call dict_new
    mov [rbx + PyExceptionObject.exc_fields], rax
    mov rdi, rax
.store:
    mov rsi, [rbp - ESF_NAME]
    mov rdx, [rbp - ESF_VAL]
    call dict_set               ; err: a str key compares and hashes itself
    jmp .out
.absent:
    test rdi, rdi
    jz .out
    call dict_del_opt           ; err: a str key; -1 is that it was not there
.out:
    pop rbx
    leave
    ret
END_FUNC exc_set_field

;; exc_set_member(rdi = exception, rsi = a member's name, rdx = a Value, or 0 to
;;                delete) -> rax = 0
;; Fails: -1
;; One deleted reads as None.  UnicodeError's start and end are C integers.
ESM_EXC   equ 8
ESM_NAME  equ 16
ESM_VAL   equ 24
ESM_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL exc_set_member, ESM_FRAME
    mov [rbp - ESM_EXC], rdi
    mov [rbp - ESM_NAME], rsi
    mov [rbp - ESM_VAL], rdx
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "start"
    call str_data_cmp
    test eax, eax
    jz .number
    mov rdi, [rbp - ESM_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "end"
    call str_data_cmp
    test eax, eax
    jz .number
    cmp qword [rbp - ESM_VAL], 0
    jne .store
    ; Deleted is None.  One that __reduce__ lists, and leaves out when it is
    ; unset, has no other default to hide.
    CSTRING rsi, "name"
    call .is_named
    jz .store
    CSTRING rsi, "path"
    call .is_named
    jz .store
    CSTRING rsi, "name_from"
    call .is_named
    jz .store
    LOAD_NONE rax
    mov [rbp - ESM_VAL], rax
.store:
    mov rdi, [rbp - ESM_EXC]
    mov rsi, [rbp - ESM_NAME]
    mov rdx, [rbp - ESM_VAL]
    call exc_set_field
    xor eax, eax
    leave
    ret
.number:
    mov rdi, [rbp - ESM_VAL]
    test rdi, rdi
    jz .no_delete
    extern dec_ssize
    call dec_ssize              ; err: edx says
    test edx, edx
    js .fail
    mov rdi, rax
    call val_from_i64
    mov [rbp - ESM_VAL], rax
    mov rdi, [rbp - ESM_EXC]
    mov rsi, [rbp - ESM_NAME]
    mov rdx, rax
    call exc_set_field
    mov rdi, [rbp - ESM_VAL]
    DECREF_V rdi, rcx
    xor eax, eax
    leave
    ret
.no_delete:
    SET_EXC exc_TypeError_type, "can't delete numeric/char attribute"
.fail:
    mov rax, -1
    leave
    ret

; .is_named(rsi = a C string) -> ZF when ESM_NAME is that
.is_named:
    sub rsp, 8
    mov rdi, [rbp - ESM_NAME]
    lea rdi, [rdi + PyStrObject.data]
    call str_data_cmp
    add rsp, 8
    test eax, eax
    ret
END_FUNC exc_set_member

;; ============================================================================
;; exc_setattr(PyExceptionObject *exc, PyStrObject *name, PyObject *value, int value_tag)
;; Store a custom attribute on an exception object using exc_dict.
;; rdi = exc, rsi = name, rdx = value, ecx = value_tag  -> rax = 0
;; Fails: -1
;; Only a field name (args, __cause__, __context__, __traceback__,
;; __suppress_context__, __dict__) or a delete can be refused; a store under
;; any other name cannot fail.
;; ============================================================================
ESA_VAL   equ 8
ESA_TAG   equ 16
ESA_ISTB  equ 24            ; the field takes a traceback, not an exception
ESA_NAME  equ 32            ; the name, across dict_new
ESA_FRAME equ 32            ; + 2 pushes = 48, 16-aligned
DEF_FUNC exc_setattr, ESA_FRAME
    push rbx
    push r12
    mov rbx, rdi            ; exc
    mov r12, rsi            ; the name
    mov [rbp - ESA_VAL], rdx
    mov [rbp - ESA_TAG], rcx
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_OSERROR_SUBCLASS
    jz .esa_exception
    lea rdi, [r12 + PyStrObject.data]
    call oserror_is_field
    test eax, eax
    jz .esa_exception
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - ESA_VAL]
    extern instance_setattr
    call instance_setattr      ; err: forward the result
    pop r12
    pop rbx
    leave
    ret
.esa_exception:
    ; __class__ assignment/deletion delegates to instance_set_class (matching
    ; object.__class__.__set__ on compatible exception subclasses).
    cmp qword [r12 + PyStrObject.ob_size], 9
    jne .esa_not_class
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__class__"
    call str_data_cmp
    test eax, eax
    jnz .esa_not_class
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - ESA_VAL]
    extern instance_set_class
    call instance_set_class     ; err: status returned directly
    pop r12
    pop rbx
    leave
    ret
.esa_not_class:

    ; A NULL value is a DELETE: op_delete_attr calls tp_setattr(obj, name,
    ; NULL).  Writing that straight into the dict left an entry whose key was
    ; set and whose value was 0, which every later read of that dict trips
    ; over -- `del e.attr` then `e.__dict__` reported "object has no repr".
    cmp qword [rbp - ESA_VAL], 0
    je .esa_delete

    ; Four names are fields of the object, not entries in its dict, and
    ; exc_getattr reads __cause__/__context__/args directly from struct fields
    ; (not exc_dict), so handle assignments to these names here to keep the
    ; fields in sync.
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "args"
    call str_data_cmp
    test eax, eax
    jz .esa_args
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__cause__"
    call str_data_cmp
    test eax, eax
    jz .esa_cause
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__context__"
    call str_data_cmp
    test eax, eax
    jz .esa_context
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__traceback__"
    call str_data_cmp
    test eax, eax
    jz .esa_tb
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__suppress_context__"
    call str_data_cmp
    test eax, eax
    jz .esa_suppress
    ; And `e.__dict__ = {...}` REPLACES the dict rather than putting an entry
    ; called "__dict__" inside it, which is what exc_getattr answers with and
    ; what every other object does.
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__dict__"
    call str_data_cmp
    test eax, eax
    jz .esa_dict

.esa_by_type:
    ; What the class says about the name: a member of this type, then a
    ; __slots__ name, property or other data descriptor, then the dict.
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, r12
    call type_lookup_cached
    V_TEST_PTR rax, rcx
    ja .esa_in_dict
    mov [rbp - ESA_NAME], rax
    mov rcx, rax
    GETSET_OF rcx, .esa_descriptor
    CMP_SYM qword [rcx + PyGetSetDescrObject.gs_get], exc_getattr
    jne .esa_descriptor
    mov rdi, rax
    call obj_decref
    mov rdi, rbx
    mov rsi, r12
    mov rdx, [rbp - ESA_VAL]
    call exc_set_member         ; err: handed on
    pop r12
    pop rbx
    leave
    ret
.esa_descriptor:
    mov rcx, [rax + PyObject.ob_type]
    mov rcx, [rcx + PyTypeObject.tp_descr_set]
    test rcx, rcx
    jz .esa_not_data
    mov rdi, rax
    mov rsi, rbx
    mov rdx, [rbp - ESA_VAL]
    call rcx                    ; err: handed on, once the descriptor is released
    mov rdi, [rbp - ESA_NAME]
    mov [rbp - ESA_NAME], rax
    call obj_decref
    mov rax, [rbp - ESA_NAME]
    movsxd rax, eax
    pop r12
    pop rbx
    leave
    ret
.esa_not_data:
    mov rdi, rax
    call obj_decref
.esa_in_dict:
    cmp qword [rbp - ESA_VAL], 0
    je .esa_delete_dict
    mov rsi, r12
    mov rdx, [rbp - ESA_VAL]
    mov rcx, [rbp - ESA_TAG]

    ; Create exc_dict if needed
    mov rax, [rbx + PyExceptionObject.exc_dict]
    test rax, rax
    jnz .esa_have_dict
    mov [rbp - ESA_NAME], rsi
    call dict_new
    mov [rbx + PyExceptionObject.exc_dict], rax
    mov rsi, [rbp - ESA_NAME]
    mov rdx, [rbp - ESA_VAL]
    mov rcx, [rbp - ESA_TAG]
.esa_have_dict:
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    ; rsi = name and rdx = value are both already Values
    call dict_set       ; err: returned to the caller as is

    ; rax is dict_set's own 0 or -1
    xor edx, edx

    pop r12
    pop rbx
    leave
    ret

.esa_dict:
    extern dict_type
    ; Only a dict, as CPython's __dict__ setter insists.
    mov rdx, [rbp - ESA_VAL]
    V_TEST_PTR rdx, rax
    ja .esa_dict_bad
    mov rax, [rdx + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .esa_dict_bad
    INCREF rdx
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    mov [rbx + PyExceptionObject.exc_dict], rdx
    test rdi, rdi
    jz .esa_dict_done
    call obj_decref
.esa_dict_done:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
.esa_dict_bad:
    FAIL exc_TypeError_type, "__dict__ must be set to a dictionary", .esa_fail

.esa_delete:
    ; `del e.args` and the core exception slots raise TypeError, not AttributeError.
    ; Check ob_size before ap_strcmp so names with embedded NUL do not match.
    cmp qword [r12 + PyStrObject.ob_size], 4
    jne .esa_del_chk_tb
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "args"
    call str_data_cmp
    test eax, eax
    jz .esa_del_args
.esa_del_chk_tb:
    cmp qword [r12 + PyStrObject.ob_size], 13
    jne .esa_del_chk_cause
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__traceback__"
    call str_data_cmp
    test eax, eax
    jz .esa_del_slot
.esa_del_chk_cause:
    cmp qword [r12 + PyStrObject.ob_size], 9
    jne .esa_del_chk_ctx
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__cause__"
    call str_data_cmp
    test eax, eax
    jz .esa_del_slot
.esa_del_chk_ctx:
    cmp qword [r12 + PyStrObject.ob_size], 11
    jne .esa_del_chk_supp
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__context__"
    call str_data_cmp
    test eax, eax
    jz .esa_del_slot
.esa_del_chk_supp:
    cmp qword [r12 + PyStrObject.ob_size], 20
    jne .esa_del_chk_dict
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__suppress_context__"
    call str_data_cmp
    test eax, eax
    jz .esa_del_slot
.esa_del_chk_dict:
    cmp qword [r12 + PyStrObject.ob_size], 8
    jne .esa_by_type
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "__dict__"
    call str_data_cmp
    test eax, eax
    jnz .esa_by_type
.esa_del_slot:
    FAIL exc_TypeError_type, "attribute may not be deleted", .esa_fail
.esa_del_args:
    FAIL exc_TypeError_type, "args may not be deleted", .esa_fail
.esa_delete_dict:
    mov rax, [rbx + PyExceptionObject.exc_dict]
    test rax, rax
    jz .esa_del_missing
    mov rdi, rax
    mov rsi, r12
    call dict_del_opt         ; err: the key is an attribute name, a str
    test eax, eax
    jnz .esa_del_missing
    xor eax, eax            ; return 0 (success)
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
.esa_del_missing:
    mov rdi, rbx
    mov rsi, r12
    extern set_no_attribute
    call set_no_attribute       ; the read form, .name and .obj filled in
.esa_fail:
    mov rax, -1                 ; tp_setattr: -1 with the exception pending
    pop r12
    pop rbx
    leave
    ret

.esa_args:
    ; CPython's BaseException_set_args is PySequence_Tuple(val) then
    ; Py_XSETREF, and tuple_type_call IS PySequence_Tuple: an exact tuple is
    ; handed straight back (so `e.args = t; e.args is t` holds, as it does
    ; there), anything else iterable is drained into a new one, and a
    ; non-iterable raises "'int' object is not iterable" from get_iterator --
    ; which is the wording CPython's own arrives at by the same route.
    extern tuple_type_call
    lea rdi, [rel tuple_type]
    lea rsi, [rbp - ESA_VAL]        ; a one-Value argument array
    mov edx, 1
    call tuple_type_call      ; err: the 0 is tested just below
    ERR_NULL .esa_fail    ; an iterable that raised part way
    mov rdi, [rbx + PyExceptionObject.exc_args]
    mov [rbx + PyExceptionObject.exc_args], rax     ; the new tuple is owned
    test rdi, rdi
    jz .esa_args_out
    call obj_decref
.esa_args_out:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret

    ; Each field holds a strong reference, and None means "none of it": the
    ; report walks a NULL field, not a None one.
.esa_cause:
    mov esi, PyExceptionObject.exc_cause
    ; `raise x from y` also sets __suppress_context__, and so does assigning
    ; to __cause__ -- CPython's cause setter does both.
    mov qword [rbx + PyExceptionObject.exc_suppress], 1
    jmp .esa_field
.esa_context:
    mov esi, PyExceptionObject.exc_context
    jmp .esa_field
.esa_tb:
    mov esi, PyExceptionObject.exc_tb
    mov qword [rbp - ESA_ISTB], 1
    jmp .esa_field_typed
.esa_field:
    mov qword [rbp - ESA_ISTB], 0
.esa_field_typed:
    mov rdx, [rbp - ESA_VAL]
    LOAD_NONE rcx
    cmp rdx, rcx
    jne .esa_field_check
    xor edx, edx            ; None clears it
    jmp .esa_field_store
.esa_field_check:
    ; All three take None or one particular kind of object, and nothing else.
    ; Only None was being tested for, so the INCREF below dereferenced an
    ; int -- `e.__cause__ = 5` was a segfault where CPython raises TypeError.
    mov rdi, rdx
    V_TEST_PTR rdi, rax
    ja .esa_field_bad
    mov rax, [rdi + PyObject.ob_type]
    cmp qword [rbp - ESA_ISTB], 0
    jne .esa_field_tb_check
    push rsi
    push rdx
    mov rdi, rax
    lea rsi, [rel exc_BaseException_type]
    call type_is_subtype
    pop rdx
    pop rsi
    test eax, eax
    jz .esa_field_bad
    jmp .esa_field_store
.esa_field_tb_check:
    IS_TYPE rax, traceback_type
    jne .esa_field_bad
.esa_field_store:
    mov r12, rdx
    test r12, r12
    jz .esa_field_swap
    mov rdi, r12
    push rsi
    call obj_incref
    pop rsi
.esa_field_swap:
    mov rdi, [rbx + rsi]
    mov [rbx + rsi], r12
    test rdi, rdi
    jz .esa_field_done
    call obj_decref
.esa_field_done:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret

.esa_field_bad:
    cmp qword [rbp - ESA_ISTB], 0
    jne .esa_field_bad_tb
    cmp esi, PyExceptionObject.exc_cause
    jne .esa_field_bad_context
    FAIL exc_TypeError_type, \
        "exception cause must be None or derive from BaseException", .esa_fail
.esa_field_bad_context:
    FAIL exc_TypeError_type, \
        "exception context must be None or derive from BaseException", .esa_fail
.esa_field_bad_tb:
    FAIL exc_TypeError_type, "__traceback__ must be a traceback or None", .esa_fail

.esa_suppress:
    ; CPython's setter takes a bool and nothing else, down to the wording.
    mov rdi, [rbp - ESA_VAL]
    CMP_SYM rdi, bool_true
    je .esa_suppress_true
    CMP_SYM rdi, bool_false
    jne .esa_suppress_bad
    xor eax, eax
    jmp .esa_suppress_store
.esa_suppress_true:
    mov eax, 1
.esa_suppress_store:
    mov [rbx + PyExceptionObject.exc_suppress], rax
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
.esa_suppress_bad:
    FAIL exc_TypeError_type, "attribute value type must be bool", .esa_fail
END_FUNC exc_setattr

;; ============================================================================
;; exc_isinstance(PyExceptionObject *exc, PyTypeObject *type) -> int (0/1)
;; Fails: -1
;; Check if exception is an instance of type, walking tp_base chain.
;; If type is a flat tuple, checks each element (nested tuples and classes not
;; inheriting from BaseException raise TypeError, matching CPython 3.12).
;; ============================================================================
DEF_FUNC_BARE exc_isinstance
    ; rdi = exc, rsi = target type (or flat tuple of exception types)
    V_TEST_PTR rsi, rax
    ja exc_isinstance_one.not_a_class
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    je .tuple_match
    jmp exc_isinstance_one

.tuple_match:
    ; rsi = flat tuple of exception types. Validate ALL elements (matching
    ; CPython's `except (ValueError, 42):` raising TypeError even when
    ; ValueError matched). Nested tuples are rejected by exc_isinstance_one.
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi               ; save exc
    mov r12, [rsi + PyTupleObject.ob_item]       ; type payloads
    mov r13, [rsi + PyTupleObject.ob_size]        ; count
    xor r14d, r14d             ; matched flag
    xor ecx, ecx
.tuple_loop:
    cmp rcx, r13
    jge .tuple_done
    push rcx                   ; 4 pushes + 1 push + ret = 48 (16-byte aligned)
    mov rdi, rbx               ; exc
    mov rsi, [r12 + rcx*8]     ; type element
    call exc_isinstance_one    ; err: -1 aborts loop and returns -1 below
    pop rcx
    cmp eax, -1
    je .tuple_raised
    test eax, eax
    jz .tuple_next
    mov r14d, 1
.tuple_next:
    inc rcx
    jmp .tuple_loop
.tuple_done:
    mov eax, r14d
.tuple_raised:
    movsx rax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
END_FUNC exc_isinstance

;; ============================================================================
;; exc_isinstance_one(rdi = PyExceptionObject *exc, rsi = target) -> int (0/1)
;; Fails: -1
;; Single non-tuple exception target check: must be a class inheriting from
;; BaseException.
;; ============================================================================
DEF_FUNC_BARE_LOCAL exc_isinstance_one
    V_TEST_PTR rsi, rax
    ja .not_a_class
    mov rax, [rsi + PyObject.ob_type]

    ; Fast path: builtin exception types carry exc_metatype and always inherit
    ; from BaseException.
    lea rcx, [rel exc_metatype]
    cmp rax, rcx
    je .is_exc_class
    IS_TYPE rax, type_type
    je .verify_base_exc
    extern user_type_metatype
    IS_TYPE rax, user_type_metatype
    je .verify_base_exc
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .not_a_class

.verify_base_exc:
    ; Any other class must inherit from BaseException (`except int:` raises).
    push rbp
    mov rbp, rsp
    and rsp, -16
    push rdi
    push rsi
    mov rdi, rsi
    lea rsi, [rel exc_BaseException_type]
    call type_is_subtype
    pop rsi
    pop rdi
    leave
    test eax, eax
    jz .not_a_class

.is_exc_class:
    mov rdi, [rdi + PyExceptionObject.ob_type]
    jmp type_is_subtype
.not_a_class:
    push rbp                    ; bare, and reached at either stack parity
    mov rbp, rsp
    and rsp, -16
    SET_EXC exc_TypeError_type, "catching classes that do not inherit from BaseException is not allowed"
    mov rax, -1
    leave
    ret
END_FUNC exc_isinstance_one

;; ============================================================================
;; type_is_exc_subclass(PyTypeObject *type) -> int (0/1)
;; Walk tp_base chain checking for a type with tp_dealloc == exc_dealloc.
;; Detects user-defined exception classes (e.g., class MyError(Exception): pass)
;; ============================================================================
DEF_FUNC_BARE type_is_exc_subclass
    lea rdx, [rel exc_dealloc]
    lea rcx, [rel eg_dealloc]
    mov r10, rdi                    ; origin of the walk
.tie_walk:
    test rdi, rdi
    jz .tie_no
    mov rax, [rdi + PyTypeObject.tp_dealloc]
    cmp rax, rdx
    je .tie_yes
    cmp rax, rcx
    je .tie_yes
    push r10
    mov rsi, rdi
    mov rdi, r10
    extern type_mro_next
    call type_mro_next
    pop r10
    mov rdi, rax
    jmp .tie_walk
.tie_yes:
    mov eax, 1
    ret
.tie_no:
    xor eax, eax
    ret
END_FUNC type_is_exc_subclass


; exc_type_call(PyTypeObject *type, PyObject **args, int64_t nargs) -> rax = Value
; tp_call for exception metatype. Creates an exception instance.
; rdi = exception type (the class being called, e.g. ValueError)
; rsi = args array
; rdx = nargs
ETC_EXC   equ 8
ETC_ARGS  equ 16
ETC_NARGS equ 24
ETC_KWFAM equ 32            ; 0 none, 1 AttributeError, 2 ImportError, 3 NameError
ETC_KW1   equ 56            ; the 'name' keyword's value, or 0
ETC_KW2   equ 48            ; 'obj' for AttributeError, 'path' for ImportError
ETC_KW3   equ 40            ; 'name_from' for ImportError
ETC_FRAME equ 64            ; + 2 pushes = 80, 16-byte aligned
;; ============================================================================
;; exc_method_init(args, nargs) -> None -- BaseException.__init__
;;
;; `class E(Exception)` whose __init__ calls super().__init__(msg) has to end
;; up with args == (msg,), which is what str(e) and repr(e) are built from.
;; BaseException had no __init__ of its own, so the super() call walked past
;; every exception type in the MRO and reached object.__init__, which takes
;; its arguments and ignores them: re.error's message came out as the whole
;; three-item constructor tuple, and so did every other exception that
;; composes its own message.
;; ============================================================================
EMI_SELF  equ 8
EMI_TUP   equ 16
EMI_REPL  equ 24            ; what exc_validate_ctor_args put for args[1], or 0
EMI_FRAME equ 40            ; + 1 push = 48, 16-aligned

global exc_method_init
DEF_FUNC exc_method_init, EMI_FRAME
    push rbx
    test rsi, rsi
    jz .emi_none
    mov rax, [rdi]
    V_TEST_PTR rax, rcx
    ja .emi_none
    mov [rbp - EMI_SELF], rax
    mov rcx, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    test rcx, rcx
    jz .emi_args
    cmp qword [rcx + PyTupleObject.ob_size], 0
    jne .emi_keywords

.emi_args:
    ; args = the tuple of everything after self
    lea rbx, [rdi + ARG1]
    dec rsi
    mov [rbp - EMI_TUP], rsi
    mov rdx, rsi
    mov rsi, rbx
    mov rdi, [rbp - EMI_SELF]
    mov rdi, [rdi + PyObject.ob_type]
    extern exc_validate_ctor_args
    call exc_validate_ctor_args
    ERR_M1 .emi_fail
    mov [rbp - EMI_REPL], rax
    mov rdi, [rbp - EMI_TUP]
    call tuple_new
    test rax, rax
    jz .emi_none
    mov rcx, rax
    mov r8, [rax + PyTupleObject.ob_item]
    xor edx, edx
.emi_copy:
    cmp rdx, [rbp - EMI_TUP]
    jge .emi_copied
    mov r9, [rbx + rdx*8]
    INCREF_V r9, r10
    mov [r8 + rdx*8], r9
    inc rdx
    jmp .emi_copy
.emi_copied:
    mov rax, [rbp - EMI_REPL]
    test rax, rax
    jz .emi_store
    mov rdi, [r8 + ARG1]
    mov [r8 + ARG1], rax        ; whose reference the tuple takes
    mov [rbp - EMI_REPL], rcx
    DECREF_V rdi, rax
    mov rcx, [rbp - EMI_REPL]
.emi_store:
    mov rdi, [rbp - EMI_SELF]
    mov rsi, [rdi + PyExceptionObject.exc_args]
    mov [rdi + PyExceptionObject.exc_args], rcx
    test rsi, rsi
    jz .emi_none
    mov rdi, rsi
    call obj_decref

.emi_none:
    LOAD_NONE rax
    pop rbx
    leave
    ret
.emi_keywords:
    mov rax, [rax + PyObject.ob_type]
    mov rsi, [rax + PyTypeObject.tp_name]
    extern exc_set_no_keywords
    call exc_set_no_keywords
.emi_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC exc_method_init

;; ============================================================================
;; exc_method_with_traceback(rdi = args, rsi = nargs) -> rax = Value, self
;;
;; `exc.with_traceback(tb)` sets __traceback__ and hands the exception back, so
;; that `raise e.with_traceback(tb)` is one expression.  unittest's
;; assertRaises does `self.exception = exc_value.with_traceback(None)` in its
;; __exit__, so without this every assertRaises raised AttributeError from
;; inside a __exit__ that was already handling an exception.
;;
;; args[0] is the exception: builtin_func_call has already checked the receiver
;; against the owner type_stamp_methods stamped on this dict.
;; ============================================================================
EWT_SELF  equ 8
EWT_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL exc_method_with_traceback, EWT_FRAME
    cmp rsi, 2
    jne .ewt_arity
    mov rax, [rdi]
    mov [rbp - EWT_SELF], rax
    mov rdx, [rdi + ARG1]              ; the traceback, as a Value

    LOAD_NONE rcx
    cmp rdx, rcx
    je .ewt_clear
    ; Only a traceback or None.  An immediate is neither, and reading ob_type
    ; off one is a dereference of the number.
    V_TEST_PTR rdx, rcx
    ja .ewt_bad
    mov rcx, [rdx + PyObject.ob_type]
    IS_TYPE rcx, traceback_type
    jne .ewt_bad
    INCREF rdx
    jmp .ewt_store
.ewt_clear:
    xor edx, edx                    ; None clears it, as the setter does
.ewt_store:
    mov rax, [rbp - EWT_SELF]
    mov rcx, [rax + PyExceptionObject.exc_tb]
    mov [rax + PyExceptionObject.exc_tb], rdx
    test rcx, rcx
    jz .ewt_ret
    push rax
    push rax                        ; pad: the call below needs an even list
    mov rdi, rcx
    call obj_decref
    pop rax
    pop rax
.ewt_ret:
    INCREF rax
    leave
    ret
.ewt_bad:
    SET_EXC exc_TypeError_type, "__traceback__ must be a traceback or None"
    leave
    ret
.ewt_arity:
    dec rsi                         ; the count CPython reports excludes self
    CSTRING rdi, "BaseException.with_traceback() takes exactly one argument ("
    CSTRING rdx, " given)"
    extern set_type_error_counted
    call set_type_error_counted
    leave
    ret
END_FUNC exc_method_with_traceback

;; ============================================================================
;; exc_method_new(args, nargs, rdx = the builtin) -> a bare exception of
;;   args[0]'s type, or 0
;; Fails: 0
;;
;; The __new__ of BaseException and of the exceptions in exc_new_types.
;;
;; The remaining arguments become `.args`, as CPython's does -- `__init__` is
;; what interprets them, and `__new__` only has to record them.
;; ============================================================================
EMN_TYPE  equ 8
EMN_EXC   equ 16
EMN_ARGS  equ 24
EMN_NARGS equ 32
EMN_TUP   equ 40
EMN_I     equ 48
EMN_OWNER equ 56            ; the type whose __new__ this is
EMN_FRAME equ 72            ; + 1 push = 80, 16-aligned
DEF_FUNC exc_method_new, EMN_FRAME
    push rbx
    mov [rbp - EMN_NARGS], rsi
    mov [rbp - EMN_ARGS], rdi
    mov rax, [rdx + PyBuiltinObject.func_owner]
    mov [rbp - EMN_OWNER], rax
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, rax
    extern new_check_class
    call new_check_class        ; a type, and a subtype of the owner
    ERR_NULL .emn_fail
    mov rbx, rax                ; the class
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_OSERROR_SUBCLASS
    jnz .emn_oserror

    ; An exception group needs its exceptions, which its own __new__ takes.
    mov rdi, rbx
    lea rsi, [rel exc_BaseExceptionGroup_type]
    call type_is_subtype
    test eax, eax
    jnz .emn_group

    mov [rbp - EMN_TYPE], rbx

    ; __init__ reads the keywords; here they are only not positional.
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .emn_positional
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rcx, [rax + PyTupleObject.ob_size]
    sub [rbp - EMN_NARGS], rcx
.emn_positional:

    ; A bare instance: no message, so exc_new builds an empty args tuple.
    mov rdi, rbx
    xor esi, esi
    xor edx, edx
    call exc_new
    test rax, rax
    jz .emn_fail
    mov [rbp - EMN_EXC], rax

    ; Anything after the class becomes .args.
    mov rcx, [rbp - EMN_NARGS]
    dec rcx
    jz .emn_done
    mov rdi, rcx
    call tuple_new
    test rax, rax
    jz .emn_fail
    mov [rbp - EMN_TUP], rax
    mov qword [rbp - EMN_I], 0
.emn_copy:
    mov rdx, [rbp - EMN_I]
    mov rcx, [rbp - EMN_NARGS]
    dec rcx
    cmp rdx, rcx
    jge .emn_install
    mov rsi, [rbp - EMN_ARGS]
    lea rcx, [rdx + 1]          ; skip the class
    mov rdi, [rsi + rcx * 8]
    INCREF_V rdi, r8
    mov rax, [rbp - EMN_TUP]
    mov r9, [rax + PyTupleObject.ob_item]
    mov [r9 + rdx * 8], rdi
    inc qword [rbp - EMN_I]
    jmp .emn_copy
.emn_install:
    mov rdi, [rbp - EMN_EXC]
    mov rax, [rdi + PyExceptionObject.exc_args]
    test rax, rax
    jz .emn_set
    mov rdi, rax
    call obj_decref
.emn_set:
    mov rdi, [rbp - EMN_EXC]
    mov rax, [rbp - EMN_TUP]
    mov [rdi + PyExceptionObject.exc_args], rax
.emn_done:
    mov rax, [rbp - EMN_EXC]
    pop rbx
    leave
    ret
.emn_fail:
    RET_NULL
    pop rbx
    leave
    ret
.emn_group:
    lea rsi, [rel exc_BaseExceptionGroup_type]
    cmp [rbp - EMN_OWNER], rsi
    jne .emn_not_safe
    ; Hand the whole call on, minus the class, which eg_type_call takes as its
    ; first argument in the tp_new shape rather than in the args array.
    mov rdi, rbx
    mov rsi, [rbp - EMN_ARGS]
    add rsi, 8
    mov rdx, [rbp - EMN_NARGS]
    dec rdx
    pop rbx
    leave
    extern eg_type_call
    jmp eg_type_call

.emn_oserror:
    lea rsi, [rel exc_OSError_type]
.emn_not_safe:
    mov rdi, [rbp - EMN_OWNER]
    mov edx, 3
    extern set_new_bad_class
    call set_new_bad_class
    jmp .emn_fail
END_FUNC exc_method_new

;; ============================================================================
;; exc_method_add_note(args, nargs) -> Value: None
;;
;; PEP 678.  It needs no field on the exception and CPython's does not have
;; one either: __notes__ is an ordinary instance attribute, created on the
;; first call and appended to afterwards.  That is why a program can replace
;; it, delete it, and see it in vars(e) -- all of which CPython's does too,
;; and all of which a field would have taken away.
;;
;; The lookup goes straight to the instance dict rather than through
;; exc_getattr.  A __notes__ that a CLASS happens to define is not this
;; exception's, and a getattr walk could run Python on the way -- neither of
;; which belongs on the path a traceback printer also takes.
;; ============================================================================
EAN_SELF  equ 8
EAN_NOTE  equ 16
EAN_LIST  equ 24
EAN_NAME  equ 32
EAN_FRAME equ 48            ; + 0 pushes = 48, 16-aligned

extern list_new
extern list_append

DEF_FUNC_LOCAL exc_method_add_note, EAN_FRAME
    cmp rsi, 2
    jne .ean_arity
    mov rax, [rdi]
    mov [rbp - EAN_SELF], rax
    mov rax, [rdi + ARG1]
    mov [rbp - EAN_NOTE], rax
    mov qword [rbp - EAN_NAME], 0

    ; A str or a subclass of one, which is what PyUnicode_Check takes.
    V_TEST_PTR rax, rcx
    ja .ean_not_str
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel str_type]
    call type_is_subtype
    test eax, eax
    jz .ean_not_str

    CSTRING rdi, "__notes__"
    call str_from_cstr_heap
    test rax, rax
    jz .ean_out
    mov [rbp - EAN_NAME], rax

    mov rdi, [rbp - EAN_SELF]
    mov rdi, [rdi + PyExceptionObject.exc_dict]
    test rdi, rdi
    jz .ean_make
    mov rsi, [rbp - EAN_NAME]
    call dict_get
    ERR_PENDING .ean_raised
    test rax, rax
    jz .ean_make

    ; Present, so it has to be a list -- CPython refuses anything else rather
    ; than replacing it, because a program that put something there meant it.
    ; A SUBCLASS of list is one: the check is PyList_Check, and PyList_Append
    ; goes to the underlying list rather than to an overridden append, which
    ; is what list_append does too.
    V_TEST_PTR rax, rcx
    ja .ean_not_list
    mov [rbp - EAN_LIST], rax           ; owned from dict_get
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel list_type]
    call type_is_subtype
    test eax, eax
    jz .ean_not_list_drop
    jmp .ean_append

.ean_make:
    xor edi, edi
    call list_new
    test rax, rax
    jz .ean_out
    mov [rbp - EAN_LIST], rax           ; owned until .ean_out
    mov rdi, [rbp - EAN_SELF]
    mov rsi, [rbp - EAN_NAME]
    mov rdx, rax
    xor ecx, ecx
    call exc_setattr                    ; err: __notes__ is no field name

.ean_append:
    mov rdi, [rbp - EAN_LIST]
    mov rsi, [rbp - EAN_NOTE]
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - EAN_LIST]
    call obj_decref

.ean_out:
    mov rdi, [rbp - EAN_NAME]
    test rdi, rdi
    jz .ean_none
    call obj_decref
.ean_none:
    RET_NONE
    leave
    ret

.ean_not_list_drop:
    mov rdi, [rbp - EAN_LIST]
    call obj_decref
.ean_not_list:
    mov rdi, [rbp - EAN_NAME]
    call obj_decref
    SET_EXC exc_TypeError_type, "Cannot add note: __notes__ is not a list"
    leave
    ret

.ean_not_str:
    mov rsi, [rbp - EAN_NOTE]
    CSTRING rdi, `note must be a str, not '\x01'`
    call set_type_error_with_name
    leave
    ret

.ean_arity:
    dec rsi                             ; the count CPython reports excludes self
    CSTRING rdi, "BaseException.add_note() takes exactly one argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    leave
    ret
.ean_raised:                    ; the exception's dict could not be searched
    mov rdi, [rbp - EAN_NAME]
    call obj_decref
    xor eax, eax
    leave
    ret
END_FUNC exc_method_add_note

;; ============================================================================
;; exc_add_note_cstr(rdi = PyExceptionObject*, rsi = C string) -> void
;; Attaches a PEP 678 note to an exception while preserving any pending
;; exception in ThreadState.current_exception.
;; ============================================================================
EANC_EXC  equ 8
EANC_STR  equ 16
EANC_SAVE equ 24
EANC_ARGS equ 40                ; 2-element args array at [rbp - 40 .. rbp - 24)
EANC_FRAME equ 48               ; + 0 pushes = 48, 16-aligned
global exc_add_note_cstr
DEF_FUNC exc_add_note_cstr, EANC_FRAME
    mov [rbp - EANC_EXC], rdi
    mov rax, [gs:ThreadState.current_exception]
    mov [rbp - EANC_SAVE], rax
    mov qword [gs:ThreadState.current_exception], 0

    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - EANC_STR], rax
    test rax, rax
    jz .eanc_restore

    mov rcx, [rbp - EANC_EXC]
    mov [rbp - EANC_ARGS], rcx
    mov [rbp - EANC_ARGS + 8], rax
    lea rdi, [rbp - EANC_ARGS]
    mov esi, 2
    call exc_method_add_note    ; err: best-effort note attachment; restore saved exc below
    test rax, rax
    jz .eanc_drop_str
    mov rdi, rax
    DECREF_V rdi, rcx
.eanc_drop_str:
    mov rdi, [rbp - EANC_STR]
    call obj_decref
.eanc_restore:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .eanc_put
    call obj_decref
.eanc_put:
    mov rax, [rbp - EANC_SAVE]
    mov [gs:ThreadState.current_exception], rax
    leave
    ret
END_FUNC exc_add_note_cstr

;; ============================================================================
;; exc_install_methods() -- give BaseException a tp_dict with __init__ in it
;;
;; One dict on the root of the exception hierarchy is enough: every other
;; exception type reaches it through the MRO, which is what a super() call
;; walks.
;; ============================================================================
EIM_KEY   equ 8
EIM_FN    equ 16
EIM_FRAME equ 40            ; + 1 push = 48, 16-aligned

;; EXC_ADD_METHOD impl, "name" -- register a method entry in BaseException's
;; tp_dict (rbx holds the dict).
%macro EXC_ADD_METHOD_KW 2
    CSTRING rdi, %2
    call str_from_cstr_heap
    mov [rbp - EIM_KEY], rax
    lea rdi, [rel %1]
    CSTRING rsi, %2
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov [rbp - EIM_FN], rax
    mov rdi, rbx
    mov rsi, [rbp - EIM_KEY]
    mov rdx, rax
    call dict_set
    mov rdi, [rbp - EIM_FN]
    call obj_decref
    mov rdi, [rbp - EIM_KEY]
    call obj_decref
%endmacro

%macro EXC_ADD_METHOD 2
    CSTRING rdi, %2
    call str_from_cstr_heap
    mov [rbp - EIM_KEY], rax
    lea rdi, [rel %1]
    CSTRING rsi, %2
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov [rbp - EIM_FN], rax
    mov rdi, rbx
    mov rsi, [rbp - EIM_KEY]
    mov rdx, rax
    call dict_set
    mov rdi, [rbp - EIM_KEY]
    call obj_decref
    mov rdi, [rbp - EIM_FN]
    call obj_decref
%endmacro

;; ============================================================================
;; BaseException.__reduce__(self) -> (type(self), self.args)
;;   or (type(self), self.args, self.__dict__) when the dict is not empty
;;
;; One body serves every exception type: only exc_BaseException_type carries a
;; tp_dict and all ~100 others inherit along tp_base, which is how CPython
;; arranges it too.
;;
;; Without it, copy.deepcopy(ValueError('x')) was ValueError() and a pickle
;; round trip lost .args -- lib/_reduce.py falls through to _reduce_newobj,
;; which names the class and stops.  The args tuple is exactly what the
;; constructor takes back, so this is the whole reduction.
;;
;; ============================================================================
ERD_SELF  equ 8
ERD_ARGS  equ 16
ERD_STATE equ 24
ERD_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL exc_method_reduce, ERD_FRAME
    mov rdi, [rdi]                      ; args[0] = self, always a pointer
    mov [rbp - ERD_SELF], rdi

    ; .args, which is always a real tuple once the constructor has run -- but
    ; a subclass that never calls it can leave the field NULL, and an empty
    ; tuple is the honest answer there rather than a NULL in a reduction.
    mov rax, [rdi + PyExceptionObject.exc_args]
    test rax, rax
    jnz .erd_have_args
    xor edi, edi
    call tuple_new
    test rax, rax
    jz .erd_failed
    jmp .erd_args_ready
.erd_have_args:
    mov rdi, rax
    call obj_incref
    mov rax, [rbp - ERD_SELF]
    mov rax, [rax + PyExceptionObject.exc_args]
.erd_args_ready:
    mov [rbp - ERD_ARGS], rax           ; owned; ir_reduce_tuple takes it

    mov rdi, [rbp - ERD_SELF]
    extern exc_reduce_state
    call exc_reduce_state       ; err: asked below; 0 is mostly "nothing"
    mov [rbp - ERD_STATE], rax
    ERR_PENDING .erd_drop_args
    mov rdx, [rbp - ERD_STATE]
    xor ecx, ecx
    test rdx, rdx
    setnz cl
    mov rsi, [rbp - ERD_ARGS]
    mov rdi, [rbp - ERD_SELF]
    mov rdi, [rdi + PyObject.ob_type]   ; type(self), borrowed
    extern ir_reduce_tuple
    call ir_reduce_tuple
    mov [rbp - ERD_ARGS], rax
    mov rdi, [rbp - ERD_STATE]
    test rdi, rdi
    jz .erd_no_state
    call obj_decref
.erd_no_state:
    mov rax, [rbp - ERD_ARGS]
.erd_ret_check:
    test rax, rax
    jz .erd_failed
    leave
    ret

.erd_drop_args:
    mov rdi, [rbp - ERD_ARGS]
    call obj_decref
.erd_failed:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC exc_method_reduce

;; ============================================================================
;; exc_method_base_str(rdi = args, rsi = nargs) -> rax = PyStrObject* or 0
;; Fails: 0
;; Builtin slot wrapper for BaseException.__str__.
;; ============================================================================
DEF_FUNC_LOCAL exc_method_base_str
    NO_KEYWORDS_RET "__str__() takes no keyword arguments", .embs_fail
    cmp rsi, 1
    jne .embs_arity
    mov rdi, [rdi]
    extern exc_base_str
    call exc_base_str               ; err: 0 propagated directly
    leave
    ret
.embs_arity:
    SET_EXC exc_TypeError_type, "expected 0 arguments"
.embs_fail:
    RET_NULL
    leave
    ret
END_FUNC exc_method_base_str

;; ============================================================================
;; exc_method_str(rdi = args, rsi = nargs) -> rax = PyStrObject* or 0
;; Fails: 0
;; Builtin slot wrapper for exception subclass __str__.
;; ============================================================================
DEF_FUNC_LOCAL exc_method_str
    NO_KEYWORDS_RET "__str__() takes no keyword arguments", .ems_fail
    cmp rsi, 1
    jne .ems_arity
    mov rdi, [rdi]
    call exc_str                    ; err: 0 propagated directly
    leave
    ret
.ems_arity:
    SET_EXC exc_TypeError_type, "expected 0 arguments"
.ems_fail:
    RET_NULL
    leave
    ret
END_FUNC exc_method_str

;; ============================================================================
;; exc_method_repr(rdi = args, rsi = nargs) -> rax = PyStrObject* or 0
;; Fails: 0
;; Builtin slot wrapper for BaseException.__repr__.
;; ============================================================================
DEF_FUNC_LOCAL exc_method_repr
    NO_KEYWORDS_RET "__repr__() takes no keyword arguments", .emr_fail
    cmp rsi, 1
    jne .emr_arity
    mov rdi, [rdi]
    call exc_repr                   ; err: 0 propagated directly
    leave
    ret
.emr_arity:
    SET_EXC exc_TypeError_type, "expected 0 arguments"
.emr_fail:
    RET_NULL
    leave
    ret
END_FUNC exc_method_repr

;; exc_install_methods() -> void
global exc_install_methods
DEF_FUNC exc_install_methods, EIM_FRAME
    push rbx
    push r12
    push r13
    call dict_new
    test rax, rax
    jz .eim_out
    mov rbx, rax
    mov [rel exc_BaseException_type + PyTypeObject.tp_dict], rbx

    EXC_ADD_METHOD_KW exc_method_init, "__init__"
    EXC_ADD_METHOD exc_method_base_str, "__str__"
    EXC_ADD_METHOD exc_method_repr, "__repr__"
    extern object_method_getattribute
    EXC_ADD_METHOD object_method_getattribute, "__getattribute__"
    EXC_ADD_METHOD exc_method_with_traceback, "with_traceback"
    EXC_ADD_METHOD exc_method_add_note, "add_note"
    EXC_ADD_METHOD exc_method_reduce, "__reduce__"
    extern exc_method_setstate
    EXC_ADD_METHOD exc_method_setstate, "__setstate__"
    extern dict_add_new
    mov rdi, rbx
    lea rsi, [rel exc_method_new]
    call dict_add_new
    ; Stamp the owner on it, which is what makes builtin_func_call check the
    ; receiver.  Without it `BaseException.__init__([], 'a')` wrote a tuple
    ; into a list's 57th byte -- exc_args' offset -- and released whatever
    ; word was there.
    lea rdi, [rel exc_BaseException_type]
    extern type_stamp_methods
    call type_stamp_methods

    call dict_new
    test rax, rax
    jz .eim_out
    mov rbx, rax
    mov [rel exc_OSError_type + PyTypeObject.tp_dict], rbx
    extern oserror_reduce
    extern oserror_method_init, oserror_method_new
    EXC_ADD_METHOD oserror_reduce, "__reduce__"
    EXC_ADD_METHOD_KW oserror_method_init, "__init__"
    EXC_ADD_METHOD exc_method_str, "__str__"
    mov rdi, rbx
    lea rsi, [rel oserror_method_new]
    call dict_add_new
    lea rdi, [rel exc_OSError_type]
    call type_stamp_methods
    mov rdi, rbx
    extern oserror_install_members
    call oserror_install_members

    ; Install keyword-aware __init__ and __str__ on ImportError, AttributeError,
    ; and NameError so re-calling __init__ parses/resets their named attributes.
    extern exc_kw_method_init
    call dict_new
    test rax, rax
    jz .eim_out
    mov rbx, rax
    mov [rel exc_ImportError_type + PyTypeObject.tp_dict], rbx
    EXC_ADD_METHOD_KW exc_kw_method_init, "__init__"
    EXC_ADD_METHOD exc_method_str, "__str__"
    EXC_ADD_METHOD exc_method_reduce, "__reduce__"
    lea rdi, [rel exc_ImportError_type]
    call type_stamp_methods

    call dict_new
    test rax, rax
    jz .eim_out
    mov rbx, rax
    mov [rel exc_AttributeError_type + PyTypeObject.tp_dict], rbx
    EXC_ADD_METHOD_KW exc_kw_method_init, "__init__"
    EXC_ADD_METHOD exc_method_str, "__str__"
    EXC_ADD_METHOD exc_method_reduce, "__reduce__"
    extern attribute_error_getstate
    EXC_ADD_METHOD attribute_error_getstate, "__getstate__"
    lea rdi, [rel exc_AttributeError_type]
    call type_stamp_methods

    call dict_new
    test rax, rax
    jz .eim_out
    mov rbx, rax
    mov [rel exc_NameError_type + PyTypeObject.tp_dict], rbx
    EXC_ADD_METHOD_KW exc_kw_method_init, "__init__"
    EXC_ADD_METHOD exc_method_str, "__str__"
    lea rdi, [rel exc_NameError_type]
    call type_stamp_methods

    call dict_new
    test rax, rax
    jz .eim_out
    mov rbx, rax
    mov [rel exc_ModuleNotFoundError_type + PyTypeObject.tp_dict], rbx
    EXC_ADD_METHOD_KW exc_kw_method_init, "__init__"
    lea rdi, [rel exc_ModuleNotFoundError_type]
    call type_stamp_methods

    call dict_new
    test rax, rax
    jz .eim_out
    mov rbx, rax
    mov [rel exc_UnboundLocalError_type + PyTypeObject.tp_dict], rbx
    EXC_ADD_METHOD_KW exc_kw_method_init, "__init__"
    lea rdi, [rel exc_UnboundLocalError_type]
    call type_stamp_methods

    ; Install subclass __str__ wrappers on exception types with custom tp_str.
    %macro EXC_INSTALL_STR_TYPE 1
        call dict_new
        test rax, rax
        jz .eim_out
        mov rbx, rax
        mov [rel %1 + PyTypeObject.tp_dict], rbx
        EXC_ADD_METHOD exc_method_str, "__str__"
        lea rdi, [rel %1]
        call type_stamp_methods
    %endmacro
    EXC_INSTALL_STR_TYPE exc_KeyError_type
    EXC_INSTALL_STR_TYPE exc_SyntaxError_type
    EXC_INSTALL_STR_TYPE exc_UnicodeDecodeError_type
    EXC_INSTALL_STR_TYPE exc_UnicodeEncodeError_type
    EXC_INSTALL_STR_TYPE exc_UnicodeTranslateError_type

    ; Install class-level descriptors for UnicodeError subclasses
    extern dict_add_getattr_rw
    %macro EXC_INSTALL_UNI_ATTRS 1
        mov rbx, [rel %1 + PyTypeObject.tp_dict]
        mov rdi, rbx
        CSTRING rsi, "encoding"
        lea rdx, [rel exc_getattr]
        lea rcx, [rel exc_setattr]
        call dict_add_getattr_rw
        mov rdi, rbx
        CSTRING rsi, "object"
        lea rdx, [rel exc_getattr]
        lea rcx, [rel exc_setattr]
        call dict_add_getattr_rw
        mov rdi, rbx
        CSTRING rsi, "start"
        lea rdx, [rel exc_getattr]
        lea rcx, [rel exc_setattr]
        call dict_add_getattr_rw
        mov rdi, rbx
        CSTRING rsi, "end"
        lea rdx, [rel exc_getattr]
        lea rcx, [rel exc_setattr]
        call dict_add_getattr_rw
        mov rdi, rbx
        CSTRING rsi, "reason"
        lea rdx, [rel exc_getattr]
        lea rcx, [rel exc_setattr]
        call dict_add_getattr_rw
        lea rdi, [rel %1]
        call type_stamp_methods
    %endmacro
    EXC_INSTALL_UNI_ATTRS exc_UnicodeDecodeError_type
    EXC_INSTALL_UNI_ATTRS exc_UnicodeEncodeError_type
    EXC_INSTALL_UNI_ATTRS exc_UnicodeTranslateError_type

    ; Install __init__ wrappers on all remaining builtin exception subclasses
    ; (oserror_method_init for OSError subclasses, exc_method_init otherwise).
    xor r12d, r12d
.eim_sub_loop:
    cmp r12, EXC_INIT_SUB_COUNT
    jge .eim_new
    lea rax, [rel exc_init_subtypes]
    mov r13, [rax + r12 * 8]
    mov rbx, [r13 + PyTypeObject.tp_dict]
    test rbx, rbx
    jnz .eim_sub_have_dict
    call dict_new
    test rax, rax
    jz .eim_out
    mov rbx, rax
    mov [r13 + PyTypeObject.tp_dict], rbx
.eim_sub_have_dict:
    test qword [r13 + PyTypeObject.tp_flags], TYPE_FLAG_OSERROR_SUBCLASS
    jnz .eim_sub_oserr
    EXC_ADD_METHOD_KW exc_method_init, "__init__"
    jmp .eim_sub_stamp
.eim_sub_oserr:
    EXC_ADD_METHOD_KW oserror_method_init, "__init__"
.eim_sub_stamp:
    mov rdi, r13
    call type_stamp_methods
    inc r12
    jmp .eim_sub_loop
.eim_new:
    lea r12, [rel exc_new_types]
.eim_new_loop:
    mov r13, [r12]
    test r13, r13
    jz .eim_out
    mov rdi, [r13 + PyTypeObject.tp_dict]
    lea rsi, [rel exc_method_new]
    call dict_add_new
    mov rdi, r13
    call type_stamp_methods
    add r12, 8
    jmp .eim_new_loop
.eim_out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC exc_install_methods

section .rodata
align 8
; The exceptions with a __new__ of their own; the rest inherit one.
exc_new_types:
    dq exc_ArithmeticError_type
    dq exc_AssertionError_type
    dq exc_BufferError_type
    dq exc_BytesWarning_type
    dq exc_DeprecationWarning_type
    dq exc_EOFError_type
    dq exc_EncodingWarning_type
    dq exc_Exception_type
    dq exc_FloatingPointError_type
    dq exc_FutureWarning_type
    dq exc_GeneratorExit_type
    dq exc_ImportWarning_type
    dq exc_IndexError_type
    dq exc_KeyboardInterrupt_type
    dq exc_LookupError_type
    dq exc_MemoryError_type
    dq exc_NotImplementedError_type
    dq exc_OverflowError_type
    dq exc_PendingDeprecationWarning_type
    dq exc_RecursionError_type
    dq exc_ReferenceError_type
    dq exc_ResourceWarning_type
    dq exc_RuntimeError_type
    dq exc_RuntimeWarning_type
    dq exc_StopAsyncIteration_type
    dq exc_SyntaxWarning_type
    dq exc_SystemError_type
    dq exc_TypeError_type
    dq exc_UnicodeDecodeError_type
    dq exc_UnicodeEncodeError_type
    dq exc_UnicodeError_type
    dq exc_UnicodeTranslateError_type
    dq exc_UnicodeWarning_type
    dq exc_UserWarning_type
    dq exc_ValueError_type
    dq exc_Warning_type
    dq exc_ZeroDivisionError_type
    dq 0

align 8
exc_init_subtypes:
    dq exc_Exception_type
    dq exc_TypeError_type
    dq exc_ValueError_type
    dq exc_KeyError_type
    dq exc_IndexError_type
    dq exc_RuntimeError_type
    dq exc_StopIteration_type
    dq exc_ZeroDivisionError_type
    dq exc_NotImplementedError_type
    dq exc_FileNotFoundError_type
    dq exc_FileExistsError_type
    dq exc_UnicodeTranslateError_type
    dq exc_OverflowError_type
    dq exc_AssertionError_type
    dq exc_KeyboardInterrupt_type
    dq exc_MemoryError_type
    dq exc_RecursionError_type
    dq exc_SystemExit_type
    dq exc_LookupError_type
    dq exc_ArithmeticError_type
    dq exc_UnicodeError_type
    dq exc_Warning_type
    dq exc_DeprecationWarning_type
    dq exc_UserWarning_type
    dq exc_CancelledError_type
    dq exc_StopAsyncIteration_type
    dq exc_TimeoutError_type
    dq exc_GeneratorExit_type
    dq exc_SyntaxError_type
    dq exc_IndentationError_type
    dq exc_TabError_type
    dq exc_EOFError_type
    dq exc_UnicodeDecodeError_type
    dq exc_UnicodeEncodeError_type
    dq exc_ConnectionError_type
    dq exc_ConnectionResetError_type
    dq exc_ConnectionRefusedError_type
    dq exc_ConnectionAbortedError_type
    dq exc_BrokenPipeError_type
    dq exc_PermissionError_type
    dq exc_IsADirectoryError_type
    dq exc_NotADirectoryError_type
    dq exc_ProcessLookupError_type
    dq exc_ChildProcessError_type
    dq exc_BlockingIOError_type
    dq exc_InterruptedError_type
    dq exc_FloatingPointError_type
    dq exc_BufferError_type
    dq exc_ReferenceError_type
    dq exc_SystemError_type
    dq exc_RuntimeWarning_type
    dq exc_FutureWarning_type
    dq exc_ImportWarning_type
    dq exc_UnicodeWarning_type
    dq exc_ResourceWarning_type
    dq exc_BytesWarning_type
    dq exc_PendingDeprecationWarning_type
    dq exc_SyntaxWarning_type
    dq exc_EncodingWarning_type
EXC_INIT_SUB_COUNT equ ($ - exc_init_subtypes) / 8

section .text

;; ============================================================================
;; exc_user_init(rdi = an exception type) -> rax = its own __init__, or 0
;;
;; The Python `__init__` a class in the exception hierarchy defines, found
;; along the MRO because it is inherited: `class F(E): pass` runs E's.  A
;; builtin's is the default and does not count -- BaseException's is what
;; stores .args, and it is what refuses keywords.
;; ============================================================================
global exc_user_init

;; ============================================================================
;; exc_user_new(rdi = the class) -> rax = its Python __new__, borrowed, or 0
;;
;; The same question exc_user_init asks about __init__, about __new__: is
;; there one defined in PYTHON anywhere along this class's MRO?  A builtin
;; answer is the default -- object's or BaseException's -- and means "no", so
;; that a class with no constructor of its own keeps the fast path.
;;
;; type_call's exception arm went straight to exc_type_call, which finds a
;; BUILTIN tp_new along tp_base, and never asked this: a __new__ written in
;; Python was skipped for `E()` as much as for `raise E`.
;;
;; A __new__ in a class body is implicitly a staticmethod, so what comes back
;; is usually a staticmethod object.  It is callable as it stands, and the
;; class has to be passed explicitly either way, so it is handed back as it
;; is rather than unwrapped.
;; ============================================================================
global exc_user_new
DEF_FUNC exc_user_new, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    test rdi, rdi
    jz .eun_none
    lea rsi, [rel exc_new_name]
    call dunder_lookup
    V_TEST_PTR rax, rdx
    ja .eun_none
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jnz .eun_drop_none          ; a builtin: the default, not a definition
    extern staticmethod_type
    lea rdx, [rel staticmethod_type]
    cmp rcx, rdx
    jne .eun_out
    mov rcx, [rax + PyStaticMethodObject.sm_callable]
    test rcx, rcx
    jz .eun_drop_none
    V_TEST_PTR rcx, rdx
    ja .eun_out
    mov rcx, [rcx + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jnz .eun_drop_none
.eun_out:
    pop rbx
    leave
    ret
.eun_drop_none:
    mov rdi, rax
    call obj_decref
.eun_none:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC exc_user_new

;; exc_user_init(rdi = PyTypeObject*) -> rax = Python __init__ (owned) or 0
DEF_FUNC exc_user_init, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi
    test rdi, rdi
    jz .eui_none
    lea rsi, [rel exc_init_name]
    extern dunder_lookup
    call dunder_lookup
    V_TEST_PTR rax, rdx
    ja .eui_none
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jz .eui_found
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_OSERROR_SUBCLASS
    jz .eui_drop_none
    lea rdx, [rel oserror_method_init]
    cmp [rax + PyBuiltinObject.func_ptr], rdx
    je .eui_drop_none
.eui_found:
    pop rbx
    leave
    ret
.eui_drop_none:
    mov rdi, rax
    call obj_decref
.eui_none:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC exc_user_init

;; exc_init_after_new(rdi = PyTypeObject*) -> rax = the __init__ (owned) to run
;;   on what a Python __new__ answered, or 0
;;
;; exc_type_call sets .args itself, so only a Python __init__ follows it.  A
;; __new__ of the class's own has done none of that: the inherited __init__
;; does.  OSError's then does nothing, as CPython's oserror_use_init has it.
DEF_FUNC exc_init_after_new
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_OSERROR_SUBCLASS
    jz .any
    call exc_user_init
    jmp .out
.any:
    lea rsi, [rel exc_init_name]
    call dunder_lookup
    V_TEST_PTR rax, rdx
    jbe .out
    xor eax, eax
.out:
    leave
    ret
END_FUNC exc_init_after_new

;; exc_type_call(rdi = PyTypeObject*, rsi = args, rdx = nargs) -> rax = Value or 0
DEF_FUNC exc_type_call, ETC_FRAME
    push rbx
    push r12

    mov rbx, rdi            ; rbx = type
    mov [rbp - ETC_ARGS], rsi
    mov [rbp - ETC_NARGS], rdx
    mov qword [rbp - ETC_KW1], 0
    mov qword [rbp - ETC_KW2], 0
    mov qword [rbp - ETC_KW3], 0
    ; The family is read again at .done, and the user-__init__ path below
    ; reaches it without going through exc_kw_family.
    mov qword [rbp - ETC_KWFAM], 0

    ; ------------------------------------------------------------------
    ; Keyword arguments.  AttributeError and ImportError each carry two
    ; named attributes -- `AttributeError("x", name=n, obj=o)` and
    ; `ImportError("x", name=n, path=p)` -- and the stdlib reads both back:
    ; importlib sets ModuleNotFoundError.name, and the "did you mean"
    ; machinery reads AttributeError.name and .obj.  Neither existed here.
    ; The keywords were folded into .args, so `.args` came out one item too
    ; long and `.name` was an AttributeError of its own.
    ;
    ; They are the only builtin exceptions that take keywords; every other
    ; one answers "takes no keyword arguments", as CPython's does.
    ; ------------------------------------------------------------------
    ; A class that defines its own __init__ takes whatever keywords that
    ; __init__ takes, and type_call runs it after this returns.  Consuming
    ; kw_names_pending here, and refusing the keywords before that runs, made
    ; every user exception with a keyword parameter unconstructible.  Only
    ; the count comes off, so .args holds the positionals; the names stay
    ; pending for the __init__ call.
    mov rdi, rbx
    call exc_user_init
    test rax, rax
    jz .etc_no_user_init
    mov rdi, rax
    call obj_decref
    mov r12, [gs:ThreadState.kw_names_pending]
    test r12, r12
    jz .etc_kw_done
    mov rcx, [r12 + PyTupleObject.ob_size]
    sub [rbp - ETC_NARGS], rcx
    jmp .etc_kw_done
.etc_no_user_init:

    mov rdi, rbx
    extern exc_kw_family
    call exc_kw_family
    mov [rbp - ETC_KWFAM], rax

    mov rdi, rax
    mov rsi, [rbp - ETC_ARGS]
    mov rdx, [rbp - ETC_NARGS]
    lea rcx, [rbp - ETC_KW1]
    mov r8, rbx
    extern exc_bind_keywords
    call exc_bind_keywords
    ERR_M1 .etc_fail
    mov [rbp - ETC_NARGS], rax      ; .args gets the positionals only
    jmp .etc_kw_done
.etc_fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.etc_kw_done:
    mov rdx, [rbp - ETC_NARGS]
    mov rsi, [rbp - ETC_ARGS]

    ; Check for a constructor (ExceptionGroup's, or OSError's).  It lives in
    ; tp_new; tp_call would make instances callable.
    ;
    ; The search follows the base chain, because a constructor is inherited:
    ; CPython's FileNotFoundError(2, "x", "/f") runs OSError.__new__ and comes
    ; out with .errno and .filename set.  DEF_EXC_TYPE leaves tp_new 0 on every
    ; subclass, so looking only at the exact type found nothing for them.  The
    ; remapping OSError's constructor does is separately gated on the type
    ; being exactly OSError, which is what CPython gates it on too.
    ; The walk stops at object: BaseException's tp_base IS object_type, and
    ; add_builtin_type puts object_type_call in object's tp_new -- so running
    ; past it made every exception build a bare object instead, and `raise
    ; ValueError("x")` became "exceptions must derive from BaseException".
    mov rax, rbx
.etc_find_new:
    IS_TYPE rax, object_type
    je .default_exc_create
    mov rcx, [rax + PyTypeObject.tp_new]
    test rcx, rcx
    jnz .etc_have_new
    mov rax, [rax + PyTypeObject.tp_base]
    test rax, rax
    jnz .etc_find_new
    jmp .default_exc_create
.etc_have_new:
    mov rax, rcx
    ; Delegate to the type's own constructor, which returns a Value
    mov rdi, rbx
    mov rsi, [rbp - ETC_ARGS]
    mov rdx, [rbp - ETC_NARGS]
    call rax
    pop r12
    pop rbx
    leave
    ret

.default_exc_create:
    ; Validate SyntaxError(msg, info) tuple length and normalize
    ; UnicodeDecodeError(enc, bytearray, ...) object to bytes.
    mov rdi, rbx
    mov rsi, [rbp - ETC_ARGS]
    mov rdx, [rbp - ETC_NARGS]
    call exc_validate_ctor_args
    ERR_M1 .etc_fail
    push rax                            ; optional owned replacement for args[1]
    sub rsp, 8

    ; Get message from args[0] if nargs >= 1
    mov rdx, [rbp - ETC_NARGS]
    mov rsi, [rbp - ETC_ARGS]
    test edx, edx
    jz .no_args
    mov rsi, [rsi]           ; args[0] is already the message Value
    jmp .create
.no_args:
    xor esi, esi             ; msg = NULL (no message)
    xor edx, edx             ; no tag
.create:
    ; Create exception: exc_new(type, msg, msg_tag)
    mov rdi, rbx
    call exc_new
    mov [rbp - ETC_EXC], rax

    ; Build args tuple from all arguments (not just the first one)
    ; exc_new already created a 0-or-1 element args tuple, replace if nargs > 1
    mov rcx, [rbp - ETC_NARGS]
    cmp rcx, 2
    jl .drop_repl

    ; Need to build a proper args tuple with all nargs items
    mov rdi, rcx
    call tuple_new
    mov r12, rax             ; r12 = new args tuple
    mov rcx, [rbp - ETC_NARGS]
    mov rsi, [rbp - ETC_ARGS]
    xor edx, edx
.copy_args:
    mov rcx, [rbp - ETC_NARGS]   ; reload loop limit (clobbered below)
    cmp rdx, rcx
    jge .replace_args
    mov rcx, rdx
    shl rcx, 3                    ; one Value per arg slot
    mov rdi, [rsi + rcx]          ; the argument Value
    INCREF_V rdi, r8
    mov r9, [r12 + PyTupleObject.ob_item]
    mov [r9 + rdx * 8], rdi
    inc rdx
    jmp .copy_args
.replace_args:
    ; DECREF old args tuple
    mov rdi, [rbp - ETC_EXC]
    mov rax, [rdi + PyExceptionObject.exc_args]
    test rax, rax
    jz .set_new_args
    push r12
    sub rsp, 8
    mov rdi, rax
    call obj_decref
    add rsp, 8
    pop r12
.set_new_args:
    mov rdi, [rbp - ETC_EXC]
    mov [rdi + PyExceptionObject.exc_args], r12
.drop_repl:
    add rsp, 8
    pop rdi
    test rdi, rdi
    jz .done
    IS_OBJ_TYPE rdi, tuple_type
    jne .repl_object
    ; SyntaxError's location: its attributes are read out of args[1].
    mov rax, [rbp - ETC_EXC]
    mov rax, [rax + PyExceptionObject.exc_args]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rcx, [rax + 8]
    mov [rax + 8], rdi
    DECREF_V rcx, rdx
    jmp .done
.repl_object:
    ; Store converted bytes as .object while preserving original .args[1].
    push rdi
    sub rsp, 8
    CSTRING rdi, "object"
    call str_from_cstr_heap
    mov [rsp], rax
    mov rdi, [rbp - ETC_EXC]
    mov rsi, rax
    mov rdx, [rsp + 8]
    xor ecx, ecx
    call exc_setattr            ; err: storing 'object' on UnicodeDecodeError
    mov rdi, [rsp]              ; the "object" name; its slot stays until the
    call obj_decref             ; call is made, so rsp is still aligned
    add rsp, 8
    pop rdi                     ; the converted bytes
    call obj_decref

.done:
    cmp qword [rbp - ETC_KWFAM], 0
    je .etc_finish
    mov rdi, [rbp - ETC_EXC]
    mov rsi, [rbp - ETC_KWFAM]
    mov rdx, [rbp - ETC_KW1]
    mov rcx, [rbp - ETC_KW2]
    mov r8, [rbp - ETC_KW3]
    extern exc_store_named
    call exc_store_named
.etc_finish:
    mov rax, [rbp - ETC_EXC]
    pop r12
    pop rbx
    leave
    ret
END_FUNC exc_type_call

;; ============================================================================
;; Data section - Exception type objects and name strings
;; ============================================================================
section .rodata

; Exception type name strings
exc_name_BaseException:     db "BaseException", 0
exc_name_Exception:         db "Exception", 0
exc_name_TypeError:         db "TypeError", 0
exc_name_ValueError:        db "ValueError", 0

exc_name_KeyError:          db "KeyError", 0
exc_name_IndexError:        db "IndexError", 0
exc_name_AttributeError:    db "AttributeError", 0
exc_name_NameError:         db "NameError", 0
exc_name_UnboundLocalError: db "UnboundLocalError", 0
exc_name_RuntimeError:      db "RuntimeError", 0
exc_name_StopIteration:     db "StopIteration", 0
exc_name_ZeroDivisionError: db "ZeroDivisionError", 0
exc_name_ImportError:       db "ImportError", 0
exc_name_NotImplementedError: db "NotImplementedError", 0
exc_name_FileNotFoundError: db "FileNotFoundError", 0
exc_name_FileExistsError:   db "FileExistsError", 0
exc_name_UnicodeTranslateError: db "UnicodeTranslateError", 0
exc_name_OverflowError:     db "OverflowError", 0
exc_name_AssertionError:    db "AssertionError", 0
exc_name_KeyboardInterrupt: db "KeyboardInterrupt", 0
exc_name_MemoryError:       db "MemoryError", 0
exc_name_RecursionError:    db "RecursionError", 0
exc_name_SystemExit:        db "SystemExit", 0
exc_name_OSError:           db "OSError", 0
exc_name_LookupError:       db "LookupError", 0
exc_name_ArithmeticError:   db "ArithmeticError", 0
exc_name_UnicodeError:      db "UnicodeError", 0
exc_name_Warning:           db "Warning", 0
exc_name_DeprecationWarning: db "DeprecationWarning", 0
exc_name_UserWarning:       db "UserWarning", 0
exc_name_CancelledError:    db "CancelledError", 0
exc_name_StopAsyncIteration: db "StopAsyncIteration", 0
exc_name_TimeoutError:      db "TimeoutError", 0
exc_name_GeneratorExit:     db "GeneratorExit", 0
exc_name_ModuleNotFoundError: db "ModuleNotFoundError", 0
exc_name_SyntaxError:       db "SyntaxError", 0
exc_name_IndentationError:  db "IndentationError", 0
exc_name_TabError:          db "TabError", 0
exc_name_EOFError:          db "EOFError", 0
exc_name_UnicodeDecodeError: db "UnicodeDecodeError", 0
exc_name_UnicodeEncodeError: db "UnicodeEncodeError", 0
exc_name_ConnectionError:   db "ConnectionError", 0
exc_name_ConnectionResetError: db "ConnectionResetError", 0
exc_name_ConnectionRefusedError: db "ConnectionRefusedError", 0
exc_name_ConnectionAbortedError: db "ConnectionAbortedError", 0
exc_name_BrokenPipeError:   db "BrokenPipeError", 0
exc_name_PermissionError:   db "PermissionError", 0
exc_name_IsADirectoryError: db "IsADirectoryError", 0
exc_name_NotADirectoryError: db "NotADirectoryError", 0
exc_name_ProcessLookupError: db "ProcessLookupError", 0
exc_name_ChildProcessError: db "ChildProcessError", 0
exc_name_BlockingIOError:   db "BlockingIOError", 0
exc_name_InterruptedError:  db "InterruptedError", 0
exc_name_FloatingPointError: db "FloatingPointError", 0
exc_name_BufferError:       db "BufferError", 0
exc_name_ReferenceError:    db "ReferenceError", 0
exc_name_SystemError:       db "SystemError", 0
exc_name_RuntimeWarning:    db "RuntimeWarning", 0
exc_name_FutureWarning:     db "FutureWarning", 0
exc_name_ImportWarning:     db "ImportWarning", 0
exc_name_UnicodeWarning:    db "UnicodeWarning", 0
exc_name_ResourceWarning:   db "ResourceWarning", 0
exc_name_BytesWarning:      db "BytesWarning", 0
exc_name_PendingDeprecationWarning: db "PendingDeprecationWarning", 0
exc_name_SyntaxWarning:     db "SyntaxWarning", 0
exc_name_EncodingWarning:   db "EncodingWarning", 0

section .data
; Exception metatype - provides tp_call so exception types can be called
; e.g., ValueError("msg") works via CALL opcode
align 8
global exc_metatype
exc_metatype:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type            ; ob_type
    dq exc_meta_name        ; tp_name
    dq TYPE_OBJECT_SIZE     ; tp_basicsize (PyTypeObject size)
    dq 0                    ; tp_dealloc (types are immortal)
    dq type_repr            ; tp_repr — <class 'ExcName'>
    dq type_repr            ; tp_str — same as repr
    dq 0                    ; tp_hash
    dq exc_type_call        ; tp_call  <-- enables CALL on exception types
    dq type_getattr         ; tp_getattr — enables __name__ etc.
    ; type_setattr, as on every other metatype: it refuses a static type with
    ; CPython's TypeError ("cannot set 'x' attribute of immutable type
    ; 'ValueError'") and would store into a heaptype.  With 0 here the
    ; refusal was op_store_attr's generic AttributeError instead.
    extern type_setattr
    dq type_setattr         ; tp_setattr
    dq 0                    ; tp_richcompare
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq 0                    ; tp_new
    dq type_number_methods      ; tp_as_number -- `C | None` builds a
                                ; union, and a class's `|` is its
                                ; METATYPE's slot, not its own
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    ; tp_base — `type`, because this IS a metatype and a metatype is a kind of
    ; type.  With 0 here, type_is_subtype's walk (which for a static type is
    ; the tp_base chain) stopped at exc_metatype itself, so every builtin
    ; exception class answered False to isinstance(cls, type) -- and CPython's
    ; warnings.py opens by asserting exactly that, which is why importing it,
    ; and pathlib, tempfile, shutil, random, argparse and tarfile behind it,
    ; failed.  user_type_metatype has said type_type here all along.
    dq type_type            ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    dq TYPE_FLAG_METATYPE   ; tp_flags (no HAVE_GC — exc types are static, not gc_alloc'd)
    dq 0                    ; tp_bases
    dq 0                    ; tp_traverse
    dq 0                    ; tp_clear
    dq 0 ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; The metatype is implementation detail -- it exists so an exception class can
; carry a tp_call of its own -- and it says `type`, as user_type_metatype
; already did.  Naming itself made `type(ValueError)` print
; <class 'exception_metatype'> where CPython prints <class 'type'>.
section .rodata
exc_meta_name: db "type", 0
exc_init_name: db "__init__", 0
exc_new_name:  db "__new__", 0


section .data
; Macro to define an exception type singleton
; %1 = label, %2 = name string, %3 = tp_base (or 0)
%macro DEF_EXC_TYPE 3-4 0
align 8
global %1
%1:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq exc_metatype         ; ob_type (metatype with tp_call)
    dq %2                   ; tp_name
    %if %4
    dq PyOSErrorObject_size
    %else
    dq PyExceptionObject_size
    %endif
    dq exc_dealloc          ; tp_dealloc
    dq exc_repr             ; tp_repr
    dq exc_str              ; tp_str
    dq 0                    ; tp_hash
    dq 0                    ; tp_call
    dq exc_getattr          ; tp_getattr
    dq exc_setattr          ; tp_setattr
    dq 0                    ; tp_richcompare
    dq 0                    ; tp_iter
    dq 0                    ; tp_iternext
    dq 0                    ; tp_init
    dq 0                    ; tp_new
    dq 0                    ; tp_as_number
    dq 0                    ; tp_as_sequence
    dq 0                    ; tp_as_mapping
    dq %3                   ; tp_base
    dq 0                    ; tp_dict
    dq 0                    ; tp_mro
    %if %4
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_OSERROR_SUBCLASS | TYPE_FLAG_MRO_HAS_DATA_DESCR
    %else
    dq TYPE_FLAG_HAVE_GC
    %endif
    dq 0                    ; tp_bases
    dq exc_traverse         ; tp_traverse
    dq exc_clear_gc         ; tp_clear
    ; An exception's instance dict is exc_dict, and saying so is what lets
    ; the GENERIC machinery find it: obj_generic_attr and
    ; object.__getstate__ both go through tp_dictoffset, and with a zero
    ; there `Exception('x').__getstate__()` was None however many attributes
    ; had been set.  It is also what type_from_parts inherits, so a subclass
    ; stops putting a SECOND dict one word past the end of an object whose
    ; constructor allocates exactly PyExceptionObject_size.
    dq PyExceptionObject.exc_dict ; tp_dictoffset
    dq 0                        ; tp_tailslots
    ; Exceptions export no buffer protocol (must match PyTypeObject slot count).
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
%endmacro

; Define all exception types
extern object_type
DEF_EXC_TYPE exc_BaseException_type, exc_name_BaseException, object_type
DEF_EXC_TYPE exc_Exception_type, exc_name_Exception, exc_BaseException_type
DEF_EXC_TYPE exc_TypeError_type, exc_name_TypeError, exc_Exception_type
DEF_EXC_TYPE exc_ValueError_type, exc_name_ValueError, exc_Exception_type
DEF_EXC_TYPE exc_KeyError_type, exc_name_KeyError, exc_LookupError_type
DEF_EXC_TYPE exc_IndexError_type, exc_name_IndexError, exc_LookupError_type
DEF_EXC_TYPE exc_AttributeError_type, exc_name_AttributeError, exc_Exception_type
DEF_EXC_TYPE exc_NameError_type, exc_name_NameError, exc_Exception_type
DEF_EXC_TYPE exc_UnboundLocalError_type, exc_name_UnboundLocalError, exc_NameError_type
DEF_EXC_TYPE exc_RuntimeError_type, exc_name_RuntimeError, exc_Exception_type
DEF_EXC_TYPE exc_StopIteration_type, exc_name_StopIteration, exc_Exception_type
DEF_EXC_TYPE exc_ZeroDivisionError_type, exc_name_ZeroDivisionError, exc_ArithmeticError_type
DEF_EXC_TYPE exc_ImportError_type, exc_name_ImportError, exc_Exception_type
DEF_EXC_TYPE exc_NotImplementedError_type, exc_name_NotImplementedError, exc_RuntimeError_type
DEF_EXC_TYPE exc_FileNotFoundError_type, exc_name_FileNotFoundError, exc_OSError_type, 1
DEF_EXC_TYPE exc_FileExistsError_type, exc_name_FileExistsError, exc_OSError_type, 1
DEF_EXC_TYPE exc_UnicodeTranslateError_type, exc_name_UnicodeTranslateError, exc_UnicodeError_type
DEF_EXC_TYPE exc_OverflowError_type, exc_name_OverflowError, exc_ArithmeticError_type
DEF_EXC_TYPE exc_AssertionError_type, exc_name_AssertionError, exc_Exception_type
DEF_EXC_TYPE exc_KeyboardInterrupt_type, exc_name_KeyboardInterrupt, exc_BaseException_type
DEF_EXC_TYPE exc_MemoryError_type, exc_name_MemoryError, exc_Exception_type
DEF_EXC_TYPE exc_RecursionError_type, exc_name_RecursionError, exc_RuntimeError_type
DEF_EXC_TYPE exc_SystemExit_type, exc_name_SystemExit, exc_BaseException_type
DEF_EXC_TYPE exc_OSError_type, exc_name_OSError, exc_Exception_type, 1
DEF_EXC_TYPE exc_LookupError_type, exc_name_LookupError, exc_Exception_type
DEF_EXC_TYPE exc_ArithmeticError_type, exc_name_ArithmeticError, exc_Exception_type
DEF_EXC_TYPE exc_UnicodeError_type, exc_name_UnicodeError, exc_ValueError_type
DEF_EXC_TYPE exc_Warning_type, exc_name_Warning, exc_Exception_type
DEF_EXC_TYPE exc_DeprecationWarning_type, exc_name_DeprecationWarning, exc_Warning_type
DEF_EXC_TYPE exc_UserWarning_type, exc_name_UserWarning, exc_Warning_type
DEF_EXC_TYPE exc_CancelledError_type, exc_name_CancelledError, exc_BaseException_type
DEF_EXC_TYPE exc_StopAsyncIteration_type, exc_name_StopAsyncIteration, exc_Exception_type
; CPython 3.12: TimeoutError is an OSError, and the errno map sends ETIMEDOUT
; here.  It was parented on Exception, so `except OSError` missed it.
DEF_EXC_TYPE exc_TimeoutError_type, exc_name_TimeoutError, exc_OSError_type, 1
DEF_EXC_TYPE exc_GeneratorExit_type, exc_name_GeneratorExit, exc_BaseException_type
DEF_EXC_TYPE exc_ModuleNotFoundError_type, exc_name_ModuleNotFoundError, exc_ImportError_type
DEF_EXC_TYPE exc_SyntaxError_type, exc_name_SyntaxError, exc_Exception_type
DEF_EXC_TYPE exc_IndentationError_type, exc_name_IndentationError, exc_SyntaxError_type
DEF_EXC_TYPE exc_TabError_type, exc_name_TabError, exc_IndentationError_type
DEF_EXC_TYPE exc_EOFError_type, exc_name_EOFError, exc_Exception_type
DEF_EXC_TYPE exc_UnicodeDecodeError_type, exc_name_UnicodeDecodeError, exc_UnicodeError_type
DEF_EXC_TYPE exc_UnicodeEncodeError_type, exc_name_UnicodeEncodeError, exc_UnicodeError_type
DEF_EXC_TYPE exc_ConnectionError_type, exc_name_ConnectionError, exc_OSError_type, 1
DEF_EXC_TYPE exc_ConnectionResetError_type, exc_name_ConnectionResetError, exc_ConnectionError_type, 1
DEF_EXC_TYPE exc_ConnectionRefusedError_type, exc_name_ConnectionRefusedError, exc_ConnectionError_type, 1
DEF_EXC_TYPE exc_ConnectionAbortedError_type, exc_name_ConnectionAbortedError, exc_ConnectionError_type, 1
DEF_EXC_TYPE exc_BrokenPipeError_type, exc_name_BrokenPipeError, exc_ConnectionError_type, 1
DEF_EXC_TYPE exc_PermissionError_type, exc_name_PermissionError, exc_OSError_type, 1
DEF_EXC_TYPE exc_IsADirectoryError_type, exc_name_IsADirectoryError, exc_OSError_type, 1
DEF_EXC_TYPE exc_NotADirectoryError_type, exc_name_NotADirectoryError, exc_OSError_type, 1
DEF_EXC_TYPE exc_ProcessLookupError_type, exc_name_ProcessLookupError, exc_OSError_type, 1
DEF_EXC_TYPE exc_ChildProcessError_type, exc_name_ChildProcessError, exc_OSError_type, 1
DEF_EXC_TYPE exc_BlockingIOError_type, exc_name_BlockingIOError, exc_OSError_type, 1
DEF_EXC_TYPE exc_InterruptedError_type, exc_name_InterruptedError, exc_OSError_type, 1
DEF_EXC_TYPE exc_FloatingPointError_type, exc_name_FloatingPointError, exc_ArithmeticError_type
DEF_EXC_TYPE exc_BufferError_type, exc_name_BufferError, exc_Exception_type
DEF_EXC_TYPE exc_ReferenceError_type, exc_name_ReferenceError, exc_Exception_type
DEF_EXC_TYPE exc_SystemError_type, exc_name_SystemError, exc_Exception_type
DEF_EXC_TYPE exc_RuntimeWarning_type, exc_name_RuntimeWarning, exc_Warning_type
DEF_EXC_TYPE exc_FutureWarning_type, exc_name_FutureWarning, exc_Warning_type
DEF_EXC_TYPE exc_ImportWarning_type, exc_name_ImportWarning, exc_Warning_type
DEF_EXC_TYPE exc_UnicodeWarning_type, exc_name_UnicodeWarning, exc_Warning_type
DEF_EXC_TYPE exc_ResourceWarning_type, exc_name_ResourceWarning, exc_Warning_type
DEF_EXC_TYPE exc_BytesWarning_type, exc_name_BytesWarning, exc_Warning_type
DEF_EXC_TYPE exc_PendingDeprecationWarning_type, exc_name_PendingDeprecationWarning, exc_Warning_type
DEF_EXC_TYPE exc_SyntaxWarning_type, exc_name_SyntaxWarning, exc_Warning_type
DEF_EXC_TYPE exc_EncodingWarning_type, exc_name_EncodingWarning, exc_Warning_type

section .text

;; ============================================================================
;; GC traverse and clear.  These lived in gc.asm, which left the collector
;; holding the reference graph of every type in the system; a type's own
;; file is the only place that knows which of its fields are owned.
;; ============================================================================

;; ============================================================================
;; exc_traverse(rdi = PyExceptionObject*, r14 = visitproc) -> void
;; ============================================================================
DEF_FUNC exc_traverse, 8        ; rsp 16-aligned at the call the macros below expand to
    push rbx
    mov rbx, rdi

    ; Visit exc_value (fat)
    mov rdi, [rbx + PyExceptionObject.exc_value]
    VISIT_V rdi, rsi

    ; Visit heap ptrs
    mov rdi, [rbx + PyExceptionObject.exc_tb]
    VISIT_PTR rdi
    mov rdi, [rbx + PyExceptionObject.exc_context]
    VISIT_PTR rdi
    mov rdi, [rbx + PyExceptionObject.exc_cause]
    VISIT_PTR rdi
    mov rdi, [rbx + PyExceptionObject.exc_args]
    VISIT_PTR rdi
    ; The instance dict, which CPython's BaseException_traverse visits first
    ; and this did not.  Leaving an edge out does not merely leak: the
    ; collector counts the references it is SHOWN, so an exception whose only
    ; referrer is reached through its own dict looked unreferenced and was
    ; collected while that referrer still held it.  Nothing put an arbitrary
    ; object in an exception's dict until AttributeError started carrying
    ; `.obj`, and then it was a SIGSEGV in gc_list_remove at an unrelated
    ; POP_EXCEPT.
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    extern gc_visit_inst_dict
    call gc_visit_inst_dict
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .et_no_type
    VISIT_PTR rax
.et_no_type:
    mov rdi, [rbx + PyExceptionObject.exc_fields]
    call gc_visit_inst_dict
    mov rdi, rbx
    extern exc_tail_traverse
    call exc_tail_traverse

    pop rbx
    leave
    ret
END_FUNC exc_traverse

;; exc_clear_gc(rdi = PyExceptionObject*) -> void
DEF_FUNC exc_clear_gc, 8            ; 1 pushes, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    ; DECREF_VAL exc_value
    mov rdi, [rbx + PyExceptionObject.exc_value]
    mov qword [rbx + PyExceptionObject.exc_value], 0
    DECREF_V rdi, rsi

    ; XDECREF + NULL heap ptrs
    mov rdi, [rbx + PyExceptionObject.exc_tb]
    mov qword [rbx + PyExceptionObject.exc_tb], 0
    test rdi, rdi
    jz .no_tb
    call obj_decref
.no_tb:
    mov rdi, [rbx + PyExceptionObject.exc_context]
    mov qword [rbx + PyExceptionObject.exc_context], 0
    test rdi, rdi
    jz .no_ctx
    call obj_decref
.no_ctx:
    mov rdi, [rbx + PyExceptionObject.exc_cause]
    mov qword [rbx + PyExceptionObject.exc_cause], 0
    test rdi, rdi
    jz .no_cause
    call obj_decref
.no_cause:
    mov rdi, [rbx + PyExceptionObject.exc_args]
    mov qword [rbx + PyExceptionObject.exc_args], 0
    test rdi, rdi
    jz .no_args
    call obj_decref
.no_args:
    ; The dict, for the reason exc_traverse gives: an edge the collector is
    ; shown has to be an edge it can also break, or the cycle survives the
    ; sweep that found it.
    mov rdi, [rbx + PyExceptionObject.exc_dict]
    mov qword [rbx + PyExceptionObject.exc_dict], 0
    test rdi, rdi
    jz .no_dict_gc
    call obj_decref
.no_dict_gc:
    mov rdi, [rbx + PyExceptionObject.exc_fields]
    mov qword [rbx + PyExceptionObject.exc_fields], 0
    test rdi, rdi
    jz .no_fields_gc
    call obj_decref
.no_fields_gc:
    mov rdi, rbx
    call exc_tail_clear

    pop rbx
    leave
    ret
END_FUNC exc_clear_gc


