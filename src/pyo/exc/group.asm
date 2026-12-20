; exc_group.asm - ExceptionGroup type implementation (PEP 654)
;
; Provides:
;   - exc_BaseExceptionGroup_type, exc_ExceptionGroup_type
;   - eg_new(type, msg_str, exc_tuple) -> PyExceptionGroupObject*
;   - eg_type_call(type, args, nargs) -> PyObject*  (constructor)
;   - eg_dealloc(eg)
;   - eg_str(eg) -> str
;   - eg_getattr(eg, name) -> PyObject* or NULL
;   - eg_split(eg, match_type) -> rax=match, rdx=rest
;   - eg_is_base_exception_group(obj) -> 0/1
;   - prep_reraise_star(orig, excs_list) -> PyObject*

%include "macros.inc"
%include "object.inc"
extern ap_free
extern object_type
extern ap_malloc
extern gc_alloc
extern gc_dealloc
extern gc_track
extern exc_traverse
extern exc_clear_gc
extern str_data_cmp
extern exc_BaseException_type
extern exc_Exception_type
extern exc_getattr
extern exc_isinstance
extern exc_metatype
extern exc_repr
extern exc_setattr
extern exc_AttributeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern list_append
extern list_new
extern list_type
extern obj_decref
extern obj_incref
extern set_exception
extern tuple_new
extern str_type
extern tuple_type
extern type_type
extern dict_new
extern dict_set
extern str_from_cstr_heap
extern builtin_func_new
extern type_stamp_methods
extern obj_getattr_opt
extern obj_call_n
extern set_type_error_counted
extern set_type_error_with_name

;; ============================================================================
;; eg_new(PyTypeObject *type, PyObject *msg_str, PyObject *exc_tuple)
;;   -> PyExceptionGroupObject*
;; Allocate and initialize an ExceptionGroup.
;; msg_str and exc_tuple are INCREFed. type is immortal.
;; ============================================================================
EGN_EG    equ 8
EGN_FRAME equ 8             ; + 3 pushes = 32
DEF_FUNC eg_new, EGN_FRAME
    push rbx
    push r12
    push r13

    mov rbx, rdi            ; type
    mov r12, rsi            ; msg_str
    mov r13, rdx            ; exc_tuple

    ; Allocate through the collector.  It has to be gc_alloc rather than
    ; ap_malloc because the TYPE decides how the block is freed, and the type
    ; here is whatever the caller passed: `except*` splits a group by calling
    ; this with the group's own type, and a SUBCLASS of any exception type is
    ; given exc_dealloc, which frees through gc_dealloc at obj - GC_HEAD_SIZE.
    ; A plain ap_malloc block handed back sixteen bytes low corrupts the heap.
    mov edi, PyExceptionGroupObject_size
    mov rsi, rbx
    call gc_alloc
    ; gc_alloc initializes ob_ref_local = 1, ob_tid, and ob_type, but does not
    ; incref the type -- and a group's type may be a heap subclass.  See exc_new.
    INCREF rbx
    mov [rax + PyExceptionGroupObject.exc_type], rbx
    mov [rax + PyExceptionGroupObject.exc_value], r12
    mov qword [rax + PyExceptionGroupObject.exc_tb], 0
    mov qword [rax + PyExceptionGroupObject.exc_context], 0
    mov qword [rax + PyExceptionGroupObject.exc_cause], 0
    ; ap_malloc does not zero, and exc_getattr reads exc_dict on every
    ; attribute miss -- so leaving it uninitialised made `eg.anything` branch
    ; on a garbage pointer.  exc_suppress is read the same way by a bare
    ; `raise`.  exc_args is filled in below, once the args tuple exists.
    mov qword [rax + PyExceptionGroupObject.exc_dict], 0
    mov qword [rax + PyExceptionGroupObject.exc_suppress], 0
    mov qword [rax + PyExceptionGroupObject.exc_args], 0
    mov [rax + PyExceptionGroupObject.eg_exceptions], r13

    ; INCREF msg_str
    test r12, r12
    jz .no_msg
    INCREF r12
.no_msg:

    ; INCREF exc_tuple
    test r13, r13
    jz .no_tup
    INCREF r13
.no_tup:

    ; Build args tuple: (msg, excs)
    mov [rbp - EGN_EG], rax
    mov edi, 2
    call tuple_new
    mov rcx, [rbp - EGN_EG]

    mov r8, [rax + PyTupleObject.ob_item]       ; payloads

    ; args[0] = msg_str
    test r12, r12
    jz .args_no_msg
    INCREF r12
    mov [r8], r12
    jmp .args_set_excs
.args_no_msg:
    ; Push None for msg if NULL
    LOAD_NONE rdx
    INCREF rdx
    mov [r8], rdx
.args_set_excs:
    ; args[1] = exc_tuple (Value slot 1 at offset +8)
    test r13, r13
    jz .args_no_excs
    INCREF r13
    mov [r8 + 8], r13
    jmp .args_done
.args_no_excs:
    LOAD_NONE rdx
    INCREF rdx
    mov [r8 + 8], rdx
.args_done:
    mov [rcx + PyExceptionGroupObject.exc_args], rax

    ; Track only now: every field the traverse reads is set.
    mov rdi, rcx
    call gc_track

    ; From the frame slot, not from rcx: gc_track is where a collection
    ; actually runs, and rcx is caller-saved.  The 1-in-N allocation that
    ; triggered one came back with a clobbered rcx and returned it as the new
    ; group -- usually harmless rubbish, and NULL often enough that building
    ; ~150 nested ExceptionGroups reliably died on `[NULL + exc_args]`.
    mov rax, [rbp - EGN_EG]

    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC eg_new

;; ============================================================================
;; eg_type_call(PyTypeObject *type, PyObject **args, int64_t nargs)
;;   -> PyObject*
;; Fails: 0
;; A tp_new, so a refusal is rax = 0 and edx = 0 with the exception pending.
;; Constructor: ExceptionGroup(msg, excs)
;; rdi = type, rsi = args array, rdx = nargs
;; ============================================================================
EGC_TYPE  equ 8
EGC_ARGS  equ 16
EGC_NARGS equ 24
EGC_ORIG  equ 32            ; the sequence as it was passed, for .args
EGC_SEQV  equ 40            ; scratch Value, so &it can be an args array
EGC_TMP   equ 48            ; the new group, across the decref
EGC_FRAME equ 56            ; + 3 pushes = 80, 16-aligned
DEF_FUNC eg_type_call, EGC_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - EGC_TYPE], rdi
    mov [rbp - EGC_ARGS], rsi
    mov [rbp - EGC_NARGS], rdx

    ; Require exactly 2 args
    cmp rdx, 2
    jne .bad_nargs

    ; args[0] = msg (must be str), args[1] = excs (list or tuple)
    mov rbx, [rsi]          ; msg
    mov r12, [rsi + ARG1]     ; excs
    mov [rbp - EGC_ORIG], r12

    ; The message has to BE a str, and CPython says which argument and what
    ; it got.  Nothing checked, so eg_new stored whatever it was handed.
    V_TEST_PTR rbx, rax
    ja .bad_msg
    mov rax, [rbx + PyObject.ob_type]
    lea rcx, [rel str_type]
    cmp rax, rcx
    je .msg_ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_msg
.msg_ok:

    ; ...and the sequence has to be a POINTER before its type can be read.
    ; `BaseExceptionGroup("x", 0)` read a small integer's Value as one.
    V_TEST_PTR r12, rax
    ja .bad_excs

    ; Check if excs is a tuple already
    mov rax, [r12 + PyObject.ob_type]
    IS_TYPE rax, tuple_type
    je .have_tuple

    ; Check if excs is a list — convert to tuple
    IS_TYPE rax, list_type
    jne .other_sequence

    ; Convert list to tuple
    mov rcx, [r12 + PyListObject.ob_size]
    test rcx, rcx
    jz .empty_excs

    mov rdi, rcx
    call tuple_new          ; rbx (msg) survives it
    mov r13, rax            ; r13 = new tuple

    ; Copy list items to tuple
    mov rcx, [r12 + PyListObject.ob_size]
    mov r8, [r12 + PyListObject.ob_item]       ; list payloads
    xor edx, edx
.copy_list:
    mov rcx, [r12 + PyListObject.ob_size]  ; reload loop limit (clobbered below)
    cmp rdx, rcx
    jge .list_done
    mov rdi, [r8 + rdx*8]      ; list item Value
    INCREF_V rdi, r11
    mov r10, [r13 + PyTupleObject.ob_item]       ; tuple Values
    mov [r10 + rdx * 8], rdi
    inc rdx
    jmp .copy_list
.list_done:
    mov r12, r13            ; r12 = exc_tuple (owned, refcnt=1)
    jmp .check_nonempty

.other_sequence:
    ; CPython checks PySequence_Check (not a dict, and has sq_item or a
    ; heaptype __getitem__) before building the tuple with PySequence_Tuple,
    ; so sets/dicts/generators are rejected as non-sequences while str/range/
    ; custom Sequence subclasses are accepted and checked element-by-element.
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jnz .bad_excs
    mov rcx, [rax + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .egc_check_heap_seq
    cmp qword [rcx + PySequenceMethods.sq_item], 0
    jne .egc_seq_ok
.egc_check_heap_seq:
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .bad_excs
    mov rdi, rax
    CSTRING rsi, "__getitem__"
    extern dunder_exists
    call dunder_exists
    test eax, eax
    jz .bad_excs
.egc_seq_ok:
    mov [rbp - EGC_SEQV], r12
    lea rsi, [rbp - EGC_SEQV]
    lea rdi, [rel tuple_type]
    mov edx, 1
    extern tuple_type_call
    call tuple_type_call      ; err: the 0 is tested just below
    ERR_NULL .egc_propagate
    mov r12, rax
    jmp .check_nonempty

.egc_propagate:
    xor eax, eax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.have_tuple:
    ; Tuple — INCREF since eg_new will INCREF again, we need our own ref
    INCREF r12

.check_nonempty:
    ; Validate: len(excs) > 0
    mov rcx, [r12 + PyTupleObject.ob_size]
    test rcx, rcx
    jz .empty_excs_decref

    ; Every member has to be an exception, and CPython says which one is not.
    ; And the CLASS depends on them: BaseExceptionGroup narrows to
    ; ExceptionGroup when they all derive from Exception, and ExceptionGroup
    ; refuses one that does not.
    mov r13, [r12 + PyTupleObject.ob_item]
    mov rcx, [r12 + PyTupleObject.ob_size]
    xor edx, edx
    mov r8d, 1                  ; all of them are Exceptions, so far
.egc_member_loop:
    cmp rdx, rcx
    jge .egc_members_ok
    mov rdi, [r13 + rdx*8]
    V_TEST_PTR rdi, rax
    ja .egc_bad_member
    mov rax, [rdi + PyObject.ob_type]
    push rcx
    push rdx
    push r8
    push rdi
    mov rdi, rax
    lea rsi, [rel exc_BaseException_type]
    extern type_is_subtype
    call type_is_subtype
    pop rdi
    pop r8
    pop rdx
    pop rcx
    test eax, eax
    jz .egc_bad_member
    mov rax, [rdi + PyObject.ob_type]
    push rcx
    push rdx
    push r8
    push r8
    mov rdi, rax
    lea rsi, [rel exc_Exception_type]
    call type_is_subtype
    pop r8
    pop r8
    pop rdx
    pop rcx
    test eax, eax
    jnz .egc_member_next
    xor r8d, r8d                ; one of them is a bare BaseException
.egc_member_next:
    inc rdx
    jmp .egc_member_loop

.egc_bad_member:
    push rdx                    ; the index; obj_decref keeps nothing
    push rdx
    mov rdi, r12
    call obj_decref
    pop rsi
    pop rsi
    CSTRING rdi, "Item "
    CSTRING rdx, " of second argument (exceptions) is not an exception"
    extern set_value_error_counted
    call set_value_error_counted
    jmp .egc_propagate

.egc_members_ok:
    mov rdi, [rbp - EGC_TYPE]
    IS_TYPE rdi, exc_BaseExceptionGroup_type
    jne .egc_check_exc_sub
    test r8d, r8d
    jz .egc_have_type
    lea rdi, [rel exc_ExceptionGroup_type]   ; all Exceptions: narrow to it
    jmp .egc_have_type
.egc_check_exc_sub:
    ; Any Exception subclass (ExceptionGroup, MyEG(ExceptionGroup), or
    ; MyEG(BaseExceptionGroup, ValueError)) refuses bare BaseExceptions.
    test r8d, r8d
    jnz .egc_have_type
    lea rsi, [rel exc_Exception_type]
    call type_is_subtype
    test eax, eax
    mov rdi, [rbp - EGC_TYPE]
    jz .egc_have_type
    mov rdi, r12
    call obj_decref
    mov rsi, [rbp - EGC_TYPE]
    IS_TYPE rsi, exc_ExceptionGroup_type
    je .egc_cannot_nest_eg
    CSTRING rdi, `Cannot nest BaseExceptions in '\x01'`
    extern set_type_error_with_typename
    call set_type_error_with_typename
    jmp .egc_propagate
.egc_cannot_nest_eg:
    FAIL exc_TypeError_type, \
          "Cannot nest BaseExceptions in an ExceptionGroup", .egc_propagate
.egc_have_type:
    mov [rbp - EGC_TYPE], rdi

    ; Call eg_new(type, msg, exc_tuple)
    mov rdi, [rbp - EGC_TYPE]
    mov rsi, rbx            ; msg
    mov rdx, r12            ; exc_tuple
    call eg_new
    ; rax = new EG object

    ; DECREF our ref to exc_tuple (eg_new INCREFed it).  Two pushes, not one:
    ; this frame leaves rsp 16-aligned, so a lone save puts the callee 8 out.
    push rax
    push rax
    mov rdi, r12
    call obj_decref
    pop rax
    pop rax

    ; .args holds the sequence AS PASSED, not the tuple this made of it:
    ; `BaseExceptionGroup("x", [e]).args` is ('x', [e]) in CPython, and
    ; .exceptions is the tuple.
    mov rcx, [rax + PyExceptionGroupObject.exc_args]
    test rcx, rcx
    jz .egc_no_args
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov rdx, [rcx + 8]
    mov r8, [rbp - EGC_ORIG]
    mov [rcx + 8], r8
    mov [rbp - EGC_TMP], rax
    mov rdi, r8
    call obj_incref             ; ABI: preserve -- rdx survives it
    mov rdi, rdx
    call obj_decref
    mov rax, [rbp - EGC_TMP]
.egc_no_args:

    pop r13
    pop r12
    pop rbx
    leave
    ret

.bad_nargs:
    ; CPython's wording, with the count it was given.
    mov rsi, [rbp - EGC_NARGS]
    CSTRING rdi, "BaseExceptionGroup.__new__() takes exactly 2 arguments ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    jmp .egc_propagate

.bad_msg:
    mov rsi, rbx
    CSTRING rdi, \
        `BaseExceptionGroup.__new__() argument 1 must be str, not \x02`
    call set_type_error_with_name
    jmp .egc_propagate

.bad_excs:
    FAIL exc_TypeError_type, "second argument (exceptions) must be a sequence", .egc_propagate

.empty_excs:
    FAIL exc_ValueError_type, "second argument (exceptions) must be a non-empty sequence", .egc_propagate

.empty_excs_decref:
    ; DECREF exc_tuple before raising
    mov rdi, r12
    call obj_decref
    jmp .empty_excs

END_FUNC eg_type_call

;; ============================================================================
;; eg_dealloc(rdi=PyExceptionGroupObject *eg) -> void
;; Free exception group and DECREF all fields.
;; ============================================================================
EGD_TYPE  equ 8
EGD_FRAME equ 24                  ; + 1 push = 32, so rsp is 16-aligned
DEF_FUNC eg_dealloc, EGD_FRAME
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyExceptionGroupObject.exc_value]
    XDECREF_V rdi, rsi
.no_val:

    ; XDECREF exc_tb
    mov rdi, [rbx + PyExceptionGroupObject.exc_tb]
    test rdi, rdi
    jz .no_tb
    call obj_decref
.no_tb:

    ; XDECREF exc_context
    mov rdi, [rbx + PyExceptionGroupObject.exc_context]
    test rdi, rdi
    jz .no_ctx
    call obj_decref
.no_ctx:

    ; XDECREF exc_cause
    mov rdi, [rbx + PyExceptionGroupObject.exc_cause]
    test rdi, rdi
    jz .no_cause
    call obj_decref
.no_cause:

    ; XDECREF exc_args
    mov rdi, [rbx + PyExceptionGroupObject.exc_args]
    test rdi, rdi
    jz .no_args
    call obj_decref
.no_args:

    ; XDECREF eg_exceptions
    mov rdi, [rbx + PyExceptionGroupObject.eg_exceptions]
    test rdi, rdi
    jz .no_excs
    call obj_decref
.no_excs:

    ; Save ob_type before freeing: gc_dealloc reads it, then frees.  A frame
    ; slot rather than a push, so both calls below stay 16-aligned.
    mov rax, [rbx + PyObject.ob_type]
    mov [rbp - EGD_TYPE], rax

    ; Free the object (GC-aware), matching eg_new's gc_alloc
    mov rdi, rbx
    call gc_dealloc

    ; Release the class AFTER the instance, matching eg_new's count.
    mov rdi, [rbp - EGD_TYPE]
    call obj_decref

    pop rbx
    leave
    ret
END_FUNC eg_dealloc

;; ============================================================================
;; eg_traverse(PyExceptionGroupObject *eg) -> visits every reference it owns
;;
;; A group is an exception plus one more reference -- the tuple of the
;; exceptions it holds -- so it visits that and hands the rest to
;; exc_traverse.  Without it a group's instances are tracked and report no
;; outgoing references, and no cycle through one is ever collectable.
;; ============================================================================
DEF_FUNC eg_traverse, 8         ; + 1 push = 16, so `call r14` is aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyExceptionGroupObject.eg_exceptions]
    VISIT_PTR rdi

    mov rdi, rbx
    call exc_traverse

    pop rbx
    leave
    ret
END_FUNC eg_traverse

;; ============================================================================
;; eg_clear(PyExceptionGroupObject *eg) -> drops every reference it owns
;; The collector's half of eg_traverse.
;; ============================================================================
DEF_FUNC eg_clear, 8            ; 1 push, so rsp is 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyExceptionGroupObject.eg_exceptions]
    mov qword [rbx + PyExceptionGroupObject.eg_exceptions], 0
    test rdi, rdi
    jz .egc_no_excs
    call obj_decref
.egc_no_excs:

    mov rdi, rbx
    call exc_clear_gc

    pop rbx
    leave
    ret
END_FUNC eg_clear

;; ============================================================================
;; eg_str(PyExceptionGroupObject *eg) -> rax = str, or (0, 0)
;;
;; CPython's BaseExceptionGroup_str: "%S (%zd sub-exception%s)".  This was
;; `jmp exc_str`, which printed the args tuple -- "('m', [ValueError(1)])"
;; where CPython says "m (1 sub-exception)".
;; ============================================================================
EST_MSG   equ 8
EST_BUF   equ 16
EST_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL eg_str, EST_FRAME
    push rbx
    mov rbx, rdi

    ; The message, as a string.  The constructor requires a str, but str() of
    ; it costs nothing and is what CPython's %S does.
    mov rdi, [rbx + PyExceptionGroupObject.exc_value]
    extern obj_str
    call obj_str                ; err: 0 checked below
    ERR_NULL .est_failed
    mov [rbp - EST_MSG], rax

    ; The message, then at most " (18446744073709551615 sub-exceptions)".
    mov rdi, [rax + PyVarObject.ob_size]
    add rdi, 64
    call ap_malloc
    mov [rbp - EST_BUF], rax

    mov rdi, rax
    mov rsi, [rbp - EST_MSG]
    mov rdx, [rsi + PyVarObject.ob_size]
    lea rsi, [rsi + PyStrObject.data]
    extern ap_memcpy
    call ap_memcpy
    mov rax, [rbp - EST_BUF]
    mov rcx, [rbp - EST_MSG]
    add rax, [rcx + PyVarObject.ob_size]

    mov rdi, rax
    CSTRING rsi, " ("
    extern rbt_append_cstr
    call rbt_append_cstr

    mov rdi, rax
    mov rsi, [rbx + PyExceptionGroupObject.eg_exceptions]
    mov rsi, [rsi + PyVarObject.ob_size]
    extern msg_append_i64
    call msg_append_i64

    mov rdi, rax
    CSTRING rsi, " sub-exception"
    call rbt_append_cstr

    mov rcx, [rbx + PyExceptionGroupObject.eg_exceptions]
    cmp qword [rcx + PyVarObject.ob_size], 1
    jle .est_singular
    mov rdi, rax
    CSTRING rsi, "s"
    call rbt_append_cstr
.est_singular:
    mov rdi, rax
    CSTRING rsi, ")"
    call rbt_append_cstr

    mov rdi, [rbp - EST_BUF]
    call str_from_cstr_heap
    push rax
    push rax                    ; and a pad, for the alignment
    mov rdi, [rbp - EST_BUF]
    call ap_free
    mov rdi, [rbp - EST_MSG]
    call obj_decref
    pop rax
    pop rax
    pop rbx
    leave
    ret

.est_failed:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC eg_str

;; ============================================================================
;; eg_setattr(rdi = the group, rsi = the name, rdx = the value Value,
;;            rcx = its tag) -> rax = 0, or does not return
;;
;; The two names eg_getattr answers out of the object's FIELDS are read-only,
;; as CPython's member table has them.  exc_setattr would have put them in the
;; instance dict, where nothing ever reads them again: `g.message = "x"` was
;; accepted and then invisible.  Everything else is an ordinary exception
;; attribute and goes to exc_setattr.
;; ============================================================================
EST2_NAME  equ 8
EST2_SELF  equ 16
EST2_VAL   equ 24
EST2_TAG   equ 32
EST2_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL eg_setattr, EST2_FRAME
    mov [rbp - EST2_SELF], rdi
    mov [rbp - EST2_NAME], rsi
    mov [rbp - EST2_VAL], rdx
    mov [rbp - EST2_TAG], rcx

    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "message"
    call str_data_cmp
    test eax, eax
    jz .egs_readonly

    mov rdi, [rbp - EST2_NAME]
    lea rdi, [rdi + PyStrObject.data]
    CSTRING rsi, "exceptions"
    call str_data_cmp
    test eax, eax
    jz .egs_readonly

    mov rdi, [rbp - EST2_SELF]
    mov rsi, [rbp - EST2_NAME]
    mov rdx, [rbp - EST2_VAL]
    mov rcx, [rbp - EST2_TAG]
    leave
    jmp exc_setattr

.egs_readonly:
    SET_EXC exc_AttributeError_type, "readonly attribute"
    mov rax, -1                 ; tp_setattr: -1 with the exception pending
    leave
    ret
END_FUNC eg_setattr

;; ============================================================================
;; eg_getattr(PyExceptionGroupObject *eg, PyStrObject *name) -> rax = Value or NULL
;; Handle: message, exceptions, args, __context__, __cause__, __traceback__
;; ============================================================================
DEF_FUNC eg_getattr
    push rbx
    push r12

    mov rbx, rdi            ; eg
    mov r12, rsi            ; name

    ; Check "message"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "message"
    call str_data_cmp
    test eax, eax
    jz .get_message

    ; Check "exceptions"
    lea rdi, [r12 + PyStrObject.data]
    CSTRING rsi, "exceptions"
    call str_data_cmp
    test eax, eax
    jz .get_exceptions

    ; Fall through to exc_getattr for args, __context__, __cause__, __traceback__
    mov rdi, rbx
    mov rsi, r12
    pop r12
    pop rbx
    leave
    jmp exc_getattr

.get_message:
    ; Return exc_value (message string)
    mov rax, [rbx + PyExceptionGroupObject.exc_value]
    test rax, rax
    jz .return_none
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.get_exceptions:
    ; Return eg_exceptions tuple
    mov rax, [rbx + PyExceptionGroupObject.eg_exceptions]
    test rax, rax
    jz .return_none
    INCREF rax
    pop r12
    pop rbx
    leave
    ret

.return_none:
    LOAD_NONE rax
    INCREF rax
    pop r12
    pop rbx
    leave
    ret
END_FUNC eg_getattr

;; ============================================================================
;; eg_is_exc_type(rdi = Value) -> eax = 1 if BaseException subclass, 0 else
;; ============================================================================
DEF_FUNC_LOCAL eg_is_exc_type
    V_TEST_PTR rdi, rax
    ja .eiet_no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, exc_metatype
    je .eiet_cls
    IS_TYPE rax, type_type
    je .eiet_cls
    extern user_type_metatype
    IS_TYPE rax, user_type_metatype
    je .eiet_cls
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .eiet_no
.eiet_cls:
    lea rsi, [rel exc_BaseException_type]
    call type_is_subtype
    leave
    ret
.eiet_no:
    xor eax, eax
    leave
    ret
END_FUNC eg_is_exc_type

;; ============================================================================
;; eg_check_condition(rdi = Value) -> eax = 0 (type/tuple), 1 (callable), -1 (err)
;; Fails: -1
;; Validates BaseExceptionGroup.split()/subgroup() condition argument:
;; a BaseException subclass, a tuple of BaseException subclasses, or a callable.
;; ============================================================================
DEF_FUNC_LOCAL eg_check_condition, 8
    push rbx
    push r12
    push r13
    V_TEST_PTR rdi, rax
    ja .ecc_bad
    mov rbx, rdi
    mov rax, [rbx + PyObject.ob_type]
    ; 1. Tuple (or tuple subclass): every element must be a BaseException type.
    IS_TYPE rax, tuple_type
    je .ecc_tuple
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_TUPLE_SUBCLASS
    jnz .ecc_tuple
    ; 2. Type object: must be a BaseException subclass (never treated as callable).
    IS_TYPE rax, exc_metatype
    je .ecc_type
    IS_TYPE rax, type_type
    je .ecc_type
    lea rcx, [rel user_type_metatype]
    cmp rax, rcx
    je .ecc_type
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jnz .ecc_type
    ; 3. Any other callable: predicate function.
    cmp qword [rax + PyTypeObject.tp_call], 0
    jne .ecc_pred
    jmp .ecc_bad
.ecc_type:
    mov rdi, rbx
    lea rsi, [rel exc_BaseException_type]
    call type_is_subtype
    test eax, eax
    jz .ecc_bad
    xor eax, eax
    jmp .ecc_out
.ecc_tuple:
    mov r12, [rbx + PyTupleObject.ob_item]
    mov r13, [rbx + PyTupleObject.ob_size]
    xor ebx, ebx
.ecc_tloop:
    cmp rbx, r13
    jge .ecc_type_ok
    mov rdi, [r12 + rbx*8]
    call eg_is_exc_type
    test eax, eax
    jz .ecc_bad
    inc rbx
    jmp .ecc_tloop
.ecc_type_ok:
    xor eax, eax
    jmp .ecc_out
.ecc_pred:
    mov eax, 1
    jmp .ecc_out
.ecc_bad:
    SET_EXC exc_TypeError_type, \
        "expected a function, exception type or tuple of exception types"
    mov rax, -1
.ecc_out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC eg_check_condition

;; ============================================================================
;; eg_match_one(rdi = exc, rsi = cond, edx = is_pred) -> eax = 0/1, or -1 on err
;; Fails: -1
;; ============================================================================
EMO_ARG   equ 8
EMO_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL eg_match_one, EMO_FRAME
    test edx, edx
    jnz .emo_pred
    leave
    jmp exc_isinstance
.emo_pred:
    mov [rbp - EMO_ARG], rdi
    mov rdi, rsi
    lea rsi, [rbp - EMO_ARG]
    mov edx, 1
    call obj_call_n             ; err: 0 checked below
    ERR_NULL .emo_err
    push rax
    push rax
    mov rdi, rax
    extern obj_is_true
    call obj_is_true            ; err: -1 forwarded below
    pop rdi
    pop rcx
    push rax
    push rax
    DECREF_V rdi, rcx
    pop rax
    pop rcx
    leave
    ret
.emo_err:
    mov rax, -1
    leave
    ret
END_FUNC eg_match_one

;; ============================================================================
;; eg_split(PyExceptionGroupObject *eg, PyObject *condition)
;;   -> rax = match_eg (or NULL if none matched)
;;   -> rdx = rest_eg  (or NULL if all matched)
;; Fails: 0?
;; Validates condition (BaseException type, tuple of them, or callable predicate)
;; and delegates to eg_split_rec.
;; ============================================================================
DEF_FUNC eg_split, 16           ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rsi
    call eg_check_condition
    ERR_M1 .egs_bad_cond
    mov rdi, rbx
    mov rsi, r12
    mov edx, eax                ; is_pred (0 or 1)
    call eg_split_rec           ; err: forwarded to caller
    pop r12
    pop rbx
    leave
    ret
.egs_bad_cond:
    xor eax, eax
    xor edx, edx
    pop r12
    pop rbx
    leave
    ret
END_FUNC eg_split

;; ============================================================================
;; eg_split_rec(rdi = eg, rsi = cond, edx = is_pred) -> rax = match, rdx = rest
;; Fails: 0?
;; Bounds C recursion depth before entering eg_split_inner.
;; ============================================================================
extern recursion_limit
extern exc_RecursionError_type
DEF_FUNC_LOCAL eg_split_rec
    C_RECURSION_ENTER .egsr_too_deep
    call eg_split_inner         ; err: forwarded to caller
    C_RECURSION_LEAVE
    leave
    ret
.egsr_too_deep:
    C_RECURSION_LEAVE
    SET_EXC exc_RecursionError_type, "maximum recursion depth exceeded"
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC eg_split_rec

;; ============================================================================
;; eg_split_inner(rdi = eg, rsi = cond, edx = is_pred) -> rax = match, rdx = rest
;; Fails: 0?
;; ============================================================================
EGS_EG       equ 8
EGS_MTYPE    equ 16
EGS_MLIST    equ 24
EGS_RLIST    equ 32
EGS_IDX      equ 40
EGS_COUNT    equ 48
EGS_SUBM     equ 56            ; a recursive call's two halves, held across the
EGS_SUBR     equ 64            ; appends that take them
EGS_ISPRED   equ 72            ; 0 = type/tuple, 1 = callable predicate
EGS_FRAME    equ 88            ; + 3 pushes = 112, 16-aligned
DEF_FUNC_LOCAL eg_split_inner, EGS_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - EGS_EG], rdi
    mov [rbp - EGS_MTYPE], rsi
    mov [rbp - EGS_ISPRED], rdx

    ; Check the group itself first (PEP 654): if it matches, return (self, None)
    ; without recursing into its sub-exceptions or calling derive().
    call eg_match_one
    ERR_M1 .split_nomem_out
    test eax, eax
    jz .split_check_children
    mov rax, [rbp - EGS_EG]
    INCREF rax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret

.split_check_children:
    ; Get exceptions tuple
    mov rdi, [rbp - EGS_EG]
    mov rax, [rdi + PyExceptionGroupObject.eg_exceptions]
    test rax, rax
    jz .split_no_excs
    mov rax, [rax + PyTupleObject.ob_size]
    mov [rbp - EGS_COUNT], rax
    jmp .split_lists
.split_no_excs:
    mov qword [rbp - EGS_COUNT], 0
.split_lists:
    ; list_new takes a CAPACITY, so rdi has to be cleared: left holding the
    ; group pointer it asked the allocator for a list of 2^46 slots.
    xor edi, edi
    call list_new
    mov [rbp - EGS_MLIST], rax
    test rax, rax
    jz .split_nomem
    xor edi, edi
    call list_new
    mov [rbp - EGS_RLIST], rax
    test rax, rax
    jz .split_nomem

    ; Iterate sub-exceptions
    mov qword [rbp - EGS_IDX], 0
.split_loop:
    mov rcx, [rbp - EGS_IDX]
    cmp rcx, [rbp - EGS_COUNT]
    jge .split_done

    ; Get exc = eg.eg_exceptions[i]
    mov rax, [rbp - EGS_EG]
    mov rax, [rax + PyExceptionGroupObject.eg_exceptions]
    mov r8, [rax + PyTupleObject.ob_item]
    mov rdi, [r8 + rcx*8]

    ; A sub-exception that is itself a GROUP is split in turn (which checks
    ; the sub-group itself before its children).
    call eg_is_base_exception_group
    test eax, eax
    jnz .split_nested

    mov rcx, [rbp - EGS_IDX]
    mov rax, [rbp - EGS_EG]
    mov rax, [rax + PyExceptionGroupObject.eg_exceptions]
    mov r8, [rax + PyTupleObject.ob_item]
    mov rdi, [r8 + rcx*8]

    ; eg_match_one(exc, cond, is_pred)
    mov rsi, [rbp - EGS_MTYPE]
    mov rdx, [rbp - EGS_ISPRED]
    call eg_match_one
    ERR_M1 .split_fail
    test eax, eax
    jz .split_rest

    ; Match: append to match_list
    mov rcx, [rbp - EGS_IDX]
    mov rax, [rbp - EGS_EG]
    mov rax, [rax + PyExceptionGroupObject.eg_exceptions]
    mov r8, [rax + PyTupleObject.ob_item]
    mov rsi, [r8 + rcx*8]
    mov rdi, [rbp - EGS_MLIST]
    call list_append          ; err: a list built here is not being sorted
    jmp .split_next

.split_rest:
    ; No match: append to rest_list
    mov rcx, [rbp - EGS_IDX]
    mov rax, [rbp - EGS_EG]
    mov rax, [rax + PyExceptionGroupObject.eg_exceptions]
    mov r8, [rax + PyTupleObject.ob_item]
    mov rsi, [r8 + rcx*8]
    mov rdi, [rbp - EGS_RLIST]
    call list_append          ; err: a list built here is not being sorted
    jmp .split_next

.split_nested:
    ; Recurse.  Each half that came back is a NEW group this frame owns, where
    ; the flat path above appends a borrowed element -- so each append is
    ; followed by a release of our own reference.
    mov rcx, [rbp - EGS_IDX]
    mov rax, [rbp - EGS_EG]
    mov rax, [rax + PyExceptionGroupObject.eg_exceptions]
    mov r8, [rax + PyTupleObject.ob_item]
    mov rdi, [r8 + rcx*8]
    mov rsi, [rbp - EGS_MTYPE]
    mov rdx, [rbp - EGS_ISPRED]
    call eg_split_rec           ; err: forwarded to caller
    ERR_PENDING .split_fail
    mov [rbp - EGS_SUBM], rax
    mov [rbp - EGS_SUBR], rdx

    cmp qword [rbp - EGS_SUBM], 0
    je .split_nested_rest
    mov rdi, [rbp - EGS_MLIST]
    mov rsi, [rbp - EGS_SUBM]
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - EGS_SUBM]
    call obj_decref
.split_nested_rest:
    cmp qword [rbp - EGS_SUBR], 0
    je .split_next
    mov rdi, [rbp - EGS_RLIST]
    mov rsi, [rbp - EGS_SUBR]
    call list_append          ; err: a list built here is not being sorted
    mov rdi, [rbp - EGS_SUBR]
    call obj_decref

.split_next:
    inc qword [rbp - EGS_IDX]
    jmp .split_loop

.split_done:
    mov rdi, [rbp - EGS_EG]
    mov rsi, [rbp - EGS_MLIST]
    call eg_half
    ERR_PENDING .split_fail
    mov r12, rax                    ; r12 = match_eg, or 0

    mov rdi, [rbp - EGS_EG]
    mov rsi, [rbp - EGS_RLIST]
    call eg_half
    ERR_PENDING .split_fail_match
    mov r13, rax                    ; r13 = rest_eg, or 0

    ; DECREF the two temp lists.  eg_half gave each new group a reference of
    ; its own, through args[1].
    push r12
    push r13
    mov rdi, [rbp - EGS_MLIST]
    call obj_decref
    mov rdi, [rbp - EGS_RLIST]
    call obj_decref
    pop r13
    pop r12

    ; Return: rax = match_eg, rdx = rest_eg
    mov rax, r12
    mov rdx, r13

    pop r13
    pop r12
    pop rbx
    leave
    ret

.split_fail_match:
    test r12, r12                   ; the match half was built, and is ours
    jz .split_fail
    mov rdi, r12
    call obj_decref
.split_fail:
    ; The exception is pending; both work lists go, and with them every half
    ; already appended.
    mov rdi, [rbp - EGS_MLIST]
    call obj_decref
    mov rdi, [rbp - EGS_RLIST]
    call obj_decref
    jmp .split_nomem_out
.split_nomem:
    mov rdi, [rbp - EGS_MLIST]
    test rdi, rdi
    jz .split_nomem_out
    call obj_decref
.split_nomem_out:
    xor eax, eax
    xor edx, edx
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC eg_split_inner

;; ============================================================================
;; eg_half(rdi = the group being split, rsi = a LIST of exceptions)
;;   -> rax = a new group carrying them, or 0 when the list is empty
;; Fails: 0?
;;
;; One of the two halves.  eg_exceptions is a TUPLE, so the list is copied into
;; one -- but `.args` holds the sequence as PASSED, which for CPython's split is
;; the list `derive` was handed: `eg.split(T)[0].args` is ('msg', [...]) there
;; and was ('msg', (...)) here, because eg_new stores what it is given in both
;; places and only the constructor corrected it.
;;
;; The new group comes from the source's own derive(), as CPython's split does,
;; so a subclass decides what its halves are: the default derive builds a plain
;; BaseExceptionGroup -- whose constructor picks ExceptionGroup when every
;; member is an Exception -- and an override builds whatever it likes.  Building
;; from the group's own ob_type instead, which is what this did, made a subclass
;; of ExceptionGroup split into more of itself.
;; ============================================================================
EGH_EG    equ 8
EGH_LIST  equ 16
EGH_TUPLE equ 24
EGH_NEW   equ 32
EGH_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL eg_half, EGH_FRAME
    push rbx
    mov [rbp - EGH_EG], rdi
    mov [rbp - EGH_LIST], rsi

    mov rcx, [rsi + PyListObject.ob_size]
    test rcx, rcx
    jz .egh_empty

    mov rdi, rcx
    call tuple_new
    test rax, rax
    jz .egh_empty
    mov [rbp - EGH_TUPLE], rax

    mov rbx, rax                    ; rbx = the tuple
    mov rax, [rbp - EGH_LIST]
    mov rcx, [rax + PyListObject.ob_size]
    mov r8, [rax + PyListObject.ob_item]
    xor edx, edx
.egh_copy:
    cmp rdx, rcx
    jge .egh_copied
    push rcx
    push r8
    mov rdi, [r8 + rdx*8]
    INCREF_V rdi, r11
    mov r10, [rbx + PyTupleObject.ob_item]
    mov [r10 + rdx*8], rdi
    pop r8
    pop rcx
    inc rdx
    jmp .egh_copy
.egh_copied:
    ; The tuple is not what the new group is built FROM any more -- derive is
    ; handed the list, as CPython hands it -- but it is what eg_exceptions has
    ; to end up holding, and the derived group's constructor makes its own.  So
    ; the tuple is only the thing this frame must not leak.
    mov rdi, [rbp - EGH_TUPLE]
    call obj_decref
    mov qword [rbp - EGH_TUPLE], 0

    mov rdi, [rbp - EGH_EG]
    mov rsi, [rbp - EGH_LIST]
    call eg_derive              ; err: its 0, with the exception, is this one's
    pop rbx
    leave
    ret

.egh_empty:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC eg_half

;; ============================================================================
;; eg_derive(rdi = the source group, rsi = a LIST of exceptions)
;;   -> rax = a new group
;; Fails: 0
;;
;; CPython's split and subgroup both build their halves through the group's own
;; derive(), and then copy the metadata the original carried.  Looking the name
;; up rather than calling the default directly is the whole point: a subclass
;; that defines derive decides what its halves are.
;; ============================================================================
EGDV_EG    equ 8
EGDV_LIST  equ 16
EGDV_NEW   equ 24
EGDV_NOTES equ 32            ; __notes__ as obj_getattr_opt answered it: a Value
EGDV_COPY  equ 40            ; list(__notes__), the copy that is stored
EGDV_FRAME equ 56            ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL eg_derive, EGDV_FRAME
    push rbx
    mov [rbp - EGDV_EG], rdi
    mov [rbp - EGDV_LIST], rsi

    CSTRING rdi, "derive"
    call str_from_cstr_heap
    test rax, rax
    jz .egd_fail
    mov rbx, rax
    mov rdi, [rbp - EGDV_EG]
    mov rsi, rbx
    call obj_getattr_opt            ; err: 0 checked below (absent or pending error) (bound, through the MRO)
    push rax
    push rax
    mov rdi, rbx
    call obj_decref                 ; the name
    pop rax
    pop rax
    test rax, rax
    jz .egd_fail                    ; no derive at all: cannot happen once
                                    ; eg_install_methods has run, and a pending
                                    ; exception is the honest answer if it does
    mov rbx, rax                    ; rbx = the bound derive
    sub rsp, 16
    mov rax, [rbp - EGDV_LIST]
    mov [rsp], rax
    mov rdi, rbx
    mov rsi, rsp
    mov edx, 1
    call obj_call_n             ; err: .egd_fail, once derive is released
    add rsp, 16
    mov [rbp - EGDV_NEW], rax
    push rax
    push rax
    mov rdi, rbx
    call obj_decref                 ; the bound method
    pop rax
    pop rax
    test rax, rax
    jz .egd_fail

    ; derive() may answer anything; CPython requires a BaseExceptionGroup.
    V_TEST_PTR rax, rcx
    ja .egd_bad
    mov rdi, rax
    call eg_is_base_exception_group
    test eax, eax
    jz .egd_bad_ref

    ; The metadata CPython copies onto each half: the traceback, the cause, the
    ; context, the suppress flag and __notes__.  Without them a split loses the
    ; traceback of the group it came from.
    mov rbx, [rbp - EGDV_NEW]
    mov rax, [rbp - EGDV_EG]
    mov rcx, [rax + PyExceptionGroupObject.exc_tb]
    test rcx, rcx
    jz .egd_no_tb
    mov rdi, rcx
    call obj_incref
    mov rbx, [rbp - EGDV_NEW]
    mov rax, [rbp - EGDV_EG]
    mov rcx, [rax + PyExceptionGroupObject.exc_tb]
    mov rdx, [rbx + PyExceptionGroupObject.exc_tb]
    mov [rbx + PyExceptionGroupObject.exc_tb], rcx
    test rdx, rdx
    jz .egd_no_tb
    mov rdi, rdx
    call obj_decref
.egd_no_tb:
    mov rbx, [rbp - EGDV_NEW]
    mov rax, [rbp - EGDV_EG]
    mov rcx, [rax + PyExceptionGroupObject.exc_cause]
    test rcx, rcx
    jz .egd_no_cause
    mov rdi, rcx
    call obj_incref
    mov rbx, [rbp - EGDV_NEW]
    mov rax, [rbp - EGDV_EG]
    mov rcx, [rax + PyExceptionGroupObject.exc_cause]
    mov [rbx + PyExceptionGroupObject.exc_cause], rcx
.egd_no_cause:
    mov rbx, [rbp - EGDV_NEW]
    mov rax, [rbp - EGDV_EG]
    mov rcx, [rax + PyExceptionGroupObject.exc_context]
    test rcx, rcx
    jz .egd_no_context
    mov rdi, rcx
    call obj_incref
    mov rbx, [rbp - EGDV_NEW]
    mov rax, [rbp - EGDV_EG]
    mov rcx, [rax + PyExceptionGroupObject.exc_context]
    mov [rbx + PyExceptionGroupObject.exc_context], rcx
.egd_no_context:
    mov rbx, [rbp - EGDV_NEW]
    mov rax, [rbp - EGDV_EG]
    mov rcx, [rax + PyExceptionGroupObject.exc_suppress]
    mov [rbx + PyExceptionGroupObject.exc_suppress], rcx

    ; __notes__, which lives in the instance dict.  CPython copies it onto the
    ; derived group only when it is a SEQUENCE, and copies it as a LIST --
    ; PySequence_List -- so a str arrives as a list of its characters and a
    ; tuple as a list.  Anything else is left alone rather than reported:
    ; split() is not a good place to tell a program it put a number there.
    ;
    ; obj_getattr_opt answers a VALUE.  This released it with obj_decref, which
    ; dereferences whatever it is handed, so `eg.__notes__ = 5` decremented a
    ; refcount at address 5 -- which is exactly what CPython's own
    ; test_split_does_not_copy_non_sequence_notes does.  DECREF_V is the
    ; release that admits an immediate.  The block above copies exc_tb,
    ; exc_cause and exc_context with a plain obj_incref/obj_decref and is right
    ; to: those are genuine PyObject* fields on the group.  This one borrowed
    ; that idiom across the boundary where it stops being true.
    CSTRING rdi, "__notes__"
    call str_from_cstr_heap
    test rax, rax
    jz .egd_done
    mov rbx, rax                    ; rbx = the name, for the rest of the block
    mov rdi, [rbp - EGDV_EG]
    mov rsi, rbx
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - EGDV_NOTES], rax
    test rax, rax
    jz .egd_notes_absent

    ; PySequence_Check: not a dict, and the type answers sq_item.  An immediate
    ; is not a pointer, so it is never a sequence and never gets this far.
    V_TEST_PTR rax, rcx
    ja .egd_notes_release
    mov rcx, [rax + PyObject.ob_type]
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jnz .egd_notes_release
    mov rcx, [rcx + PyTypeObject.tp_as_sequence]
    test rcx, rcx
    jz .egd_notes_release
    cmp qword [rcx + PySequenceMethods.sq_item], 0
    je .egd_notes_release

    ; list(notes): the shallow copy, so each half carries a notes list of its
    ; own and appending to one does not reach the other.
    lea rdi, [rel list_type]
    lea rsi, [rbp - EGDV_NOTES]     ; the one-Value argument array
    mov edx, 1
    call obj_call_n
    mov [rbp - EGDV_COPY], rax
    ERR_NULL .egd_notes_raised
    mov rdi, [rbp - EGDV_NEW]
    mov rsi, rbx
    mov rdx, rax
    call exc_setattr            ; err: __notes__ is no field name
    mov rdi, [rbp - EGDV_COPY]
    call obj_decref                 ; exc_setattr took a reference of its own

.egd_notes_release:
    mov rdi, [rbp - EGDV_NOTES]
    DECREF_V rdi, rcx               ; obj_getattr_opt's reference, a Value
.egd_notes_absent:
    ; A missing __notes__ leaves an AttributeError pending, which is the
    ; ordinary answer to a lookup and not this function's failure.
    cmp qword [gs:ThreadState.current_exception], 0
    je .egd_notes_clean
    cmp qword [gs:ThreadState.attr_error_pending], 0
    je .egd_notes_clean
    mov qword [gs:ThreadState.current_exception], 0
.egd_notes_clean:
    mov rdi, rbx
    call obj_decref                 ; the name

.egd_done:
    mov rax, [rbp - EGDV_NEW]
    pop rbx
    leave
    ret

.egd_notes_raised:
    ; list(__notes__) raised.  The notes Value and the name are still ours, and
    ; the half that was built has to go: eg_derive answers 0 only with an
    ; exception pending, so returning the group here would hand the caller both
    ; a result and a pending raise.
    mov rdi, [rbp - EGDV_NOTES]
    DECREF_V rdi, rcx
    mov rdi, rbx
    call obj_decref                 ; the name
    mov rdi, [rbp - EGDV_NEW]
    call obj_decref
    RET_NULL
    pop rbx
    leave
    ret

.egd_bad_ref:
.egd_bad:
    ; Named first and released after: the message reads the type off it.
    mov rsi, [rbp - EGDV_NEW]
    CSTRING rdi, `derive must return an instance of BaseExceptionGroup, not '\x01'`
    call set_type_error_with_name
    mov rdi, [rbp - EGDV_NEW]
    DECREF_V rdi, rcx
.egd_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC eg_derive

;; ============================================================================
;; eg_method_derive(rdi = args Value*, rsi = nargs)
;;   -> rax = BaseExceptionGroup(self.message, excs), or 0
;;
;; BaseExceptionGroup.derive(self, excs).  The default, which is why a subclass
;; of ExceptionGroup splits into ExceptionGroup and not into more of itself: the
;; constructor picks the class from the contents, as BaseExceptionGroup.__new__
;; does.
;; ============================================================================
; The two constructor arguments, adjacent and in order, because eg_type_call
; reads them as an args array.
EMD_EXCS  equ 8
EMD_MSG   equ 16
EMD_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL eg_method_derive, EMD_FRAME
    cmp rsi, 2
    jne .emd_arity
    mov rax, [rdi]                  ; self
    mov rcx, [rdi + ARG1]              ; excs
    mov [rbp - EMD_EXCS], rcx
    mov rax, [rax + PyExceptionGroupObject.exc_value]
    mov [rbp - EMD_MSG], rax
    lea rdi, [rel exc_BaseExceptionGroup_type]
    lea rsi, [rbp - EMD_MSG]
    mov edx, 2
    call eg_type_call           ; err: its 0 is this method's own
    leave
    ret
.emd_arity:
    dec rsi
    CSTRING rdi, "BaseExceptionGroup.derive() takes exactly one argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    leave
    ret
END_FUNC eg_method_derive

;; ============================================================================
;; eg_method_split(rdi = args Value*, rsi = nargs)
;;   -> rax = a (match, rest) tuple, each half a group or None, or 0
;;
;; BaseExceptionGroup.split(self, condition).  The splitting existed only as the
;; thing `except*` calls, so a program could not do it itself.  The condition is
;; a type or a tuple of them -- the callable form CPython also takes is not
;; here, and `except*` does not need it.
;; ============================================================================
EMS_SELF  equ 8
EMS_MATCH equ 16
EMS_REST  equ 24
EMS_FRAME equ 48            ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL eg_method_split, EMS_FRAME
    cmp rsi, 2
    jne .ems_arity
    mov rax, [rdi]
    mov [rbp - EMS_SELF], rax
    mov rsi, [rdi + ARG1]              ; the condition
    mov rdi, rax
    call eg_split
    ERR_PENDING .ems_out
    mov [rbp - EMS_MATCH], rax
    mov [rbp - EMS_REST], rdx

    mov edi, 2
    call tuple_new
    test rax, rax
    jz .ems_fail
    mov r8, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - EMS_MATCH]
    test rcx, rcx
    jnz .ems_have_match
    LOAD_NONE rcx
    INCREF rcx
.ems_have_match:
    mov [r8], rcx
    mov rcx, [rbp - EMS_REST]
    test rcx, rcx
    jnz .ems_have_rest
    LOAD_NONE rcx
    INCREF rcx
.ems_have_rest:
    mov [r8 + 8], rcx
    leave
    ret
.ems_fail:
    ; tuple_new failed, which ap_malloc's contract says cannot happen -- but
    ; both halves eg_split handed over are OURS, and dropping them here would
    ; leak two fresh groups.
    mov rdi, [rbp - EMS_MATCH]
    test rdi, rdi
    jz .ems_drop_rest
    call obj_decref
.ems_drop_rest:
    mov rdi, [rbp - EMS_REST]
    test rdi, rdi
    jz .ems_out
    call obj_decref
.ems_out:
    xor eax, eax
    xor edx, edx
    leave
    ret
.ems_arity:
    dec rsi
    CSTRING rdi, "BaseExceptionGroup.split() takes exactly one argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    leave
    ret
END_FUNC eg_method_split

;; ============================================================================
;; eg_method_subgroup(rdi = args Value*, rsi = nargs)
;;   -> rax = the match half, or None, or 0
;;
;; BaseExceptionGroup.subgroup(self, condition): split's first half, with the
;; second released.
;; ============================================================================
ESG_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL eg_method_subgroup, ESG_FRAME
    cmp rsi, 2
    jne .esg_arity
    mov rax, [rdi]
    mov rsi, [rdi + ARG1]
    mov rdi, rax
    call eg_split
    ERR_PENDING .esg_fail
    ; The rest half is not this caller's; only the match is.
    test rdx, rdx
    jz .esg_have
    push rax
    push rax
    mov rdi, rdx
    call obj_decref
    pop rax
    pop rax
.esg_have:
    test rax, rax
    jnz .esg_out
    LOAD_NONE rax
    INCREF rax
.esg_out:
    leave
    ret
.esg_fail:
    xor eax, eax
    leave
    ret
.esg_arity:
    dec rsi
    CSTRING rdi, "BaseExceptionGroup.subgroup() takes exactly one argument ("
    CSTRING rdx, " given)"
    call set_type_error_counted
    leave
    ret
END_FUNC eg_method_subgroup

; EGI_ADD impl, "name" -- one method into BaseExceptionGroup's tp_dict.
; rbx holds the dict.  Above the docblock rather than below it, because
; lint walks back from the DEF_FUNC over the layout constants and stops
; at a %endmacro -- a docblock behind one reads as absent.
%macro EGI_ADD 2
    CSTRING rdi, %2
    call str_from_cstr_heap
    mov [rbp - EGI_KEY], rax
    lea rdi, [rel %1]
    CSTRING rsi, %2
    call builtin_func_new
    mov [rbp - EGI_FN], rax
    mov rdi, rbx
    mov rsi, [rbp - EGI_KEY]
    mov rdx, rax
    call dict_set
    mov rdi, [rbp - EGI_KEY]
    call obj_decref
    mov rdi, [rbp - EGI_FN]
    call obj_decref
%endmacro

;; ============================================================================
;; eg_install_methods() -> nothing; BaseExceptionGroup.tp_dict is left holding
;;   split, subgroup and derive, or left at 0 if the dict could not be made.
;;
;; One dict on BaseExceptionGroup serves ExceptionGroup too: eg_getattr walks
;; the type MRO's tp_dicts, so both builtins and every user subclass reach it.
;; Modelled on exc_install_methods, stamp included -- that is what makes
;; `g.split(T)` check its receiver.
;; ============================================================================
EGI_KEY   equ 8
EGI_FN    equ 16
EGI_FRAME equ 40            ; + 1 push = 48, 16-aligned
;; ============================================================================
;; eg_method_str(args, nargs) -> PyStrObject* or 0 (BaseExceptionGroup.__str__)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL eg_method_str
    NO_KEYWORDS_RET "__str__() takes no keyword arguments", .egms_fail
    cmp rsi, 1
    jne .egms_arity
    mov rdi, [rdi]
    call eg_str                     ; err: 0 propagated directly
    leave
    ret
.egms_arity:
    SET_EXC exc_TypeError_type, "expected 0 arguments"
.egms_fail:
    RET_NULL
    leave
    ret
END_FUNC eg_method_str

;; ============================================================================
;; eg_install_methods() -> void
;; ============================================================================
DEF_FUNC eg_install_methods, EGI_FRAME
    push rbx
    call dict_new
    test rax, rax
    jz .egi_out
    mov rbx, rax
    mov [rel exc_BaseExceptionGroup_type + PyTypeObject.tp_dict], rbx

    extern exc_method_init
    mov rdi, rbx
    CSTRING rsi, "__init__"
    lea rdx, [rel exc_method_init]
    extern dict_add_builtin_func_kw
    call dict_add_builtin_func_kw
    EGI_ADD eg_method_str, "__str__"
    EGI_ADD eg_method_split, "split"
    EGI_ADD eg_method_subgroup, "subgroup"
    EGI_ADD eg_method_derive, "derive"
    ; PEP 585, as CPython's: BaseExceptionGroup[E] is a GenericAlias, and
    ; pytest subclasses `AbstractRaises[BaseExceptionGroup[...]]` at import.
    mov rdi, rbx
    extern add_class_getitem
    call add_class_getitem

    mov rdi, rbx
    extern exc_method_new
    lea rsi, [rel exc_method_new]
    extern dict_add_new
    call dict_add_new
    lea rdi, [rel exc_BaseExceptionGroup_type]
    call type_stamp_methods
.egi_out:
    pop rbx
    leave
    ret
END_FUNC eg_install_methods

;; ============================================================================
;; eg_is_base_exception_group(PyObject *obj) -> int (0/1)
;; Check if obj's type (or base chain) has tp_dealloc == eg_dealloc.
;; ============================================================================
DEF_FUNC_BARE eg_is_base_exception_group
    mov rax, [rdi + PyObject.ob_type]
    mov r10, rax                    ; origin of the walk
    lea rdx, [rel eg_dealloc]
.walk:
    test rax, rax
    jz .no
    cmp [rax + PyTypeObject.tp_dealloc], rdx
    je .yes
    push r10
    push rdx
    sub rsp, 8                  ; no frame: 2 pushes + 8 keeps the call aligned
    mov rdi, r10
    mov rsi, rax
    extern type_mro_next
    call type_mro_next
    add rsp, 8
    pop rdx
    pop r10
    jmp .walk
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
END_FUNC eg_is_base_exception_group

;; ============================================================================
;; prep_reraise_star(orig, excs_list) -> PyObject*
;; Filter Nones from excs_list, merge remaining into new EG if needed.
;; ============================================================================
;; eg_collect_leaves(rdi = exc PyObject*, rsi = leaf_list PyListObject*) -> void
;; Recursively appends all non-BaseExceptionGroup leaf exception pointers from
;; exc into leaf_list.
;; ============================================================================
ECL_EXC   equ 8
ECL_LIST  equ 16
ECL_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL eg_collect_leaves, ECL_FRAME
    push rbx
    push r12
    mov [rbp - ECL_EXC], rdi
    mov [rbp - ECL_LIST], rsi
    LOAD_NONE rax
    cmp rdi, rax
    je .ecl_done
    call eg_is_base_exception_group
    test eax, eax
    jnz .ecl_group
    mov rdi, [rbp - ECL_LIST]
    mov rsi, [rbp - ECL_EXC]
    call list_append            ; err: internal scratch list
    jmp .ecl_done
.ecl_group:
    mov rax, [rbp - ECL_EXC]
    mov rbx, [rax + PyExceptionGroupObject.eg_exceptions]
    xor r12d, r12d
.ecl_loop:
    cmp r12, [rbx + PyTupleObject.ob_size]
    jge .ecl_done
    mov rax, [rbx + PyTupleObject.ob_item]
    mov rdi, [rax + r12*8]
    mov rsi, [rbp - ECL_LIST]
    call eg_collect_leaves
    inc r12
    jmp .ecl_loop
.ecl_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC eg_collect_leaves

;; ============================================================================
;; eg_project_rec(rdi = eg PyExceptionGroupObject*, rsi = leaf_list PyListObject*)
;;   -> rax = projected EG (new ref), or 0 (either no leaves matched or error)
;; Fails: 0?
;;
;; Builds the sub-ExceptionGroup of eg containing every leaf whose pointer
;; appears in leaf_list, preserving eg's nesting structure, subclass type, and
;; metadata via eg_derive (mirrors CPython's exception_group_projection).
;; ============================================================================
EPR_EG    equ 8
EPR_LEAF  equ 16
EPR_KEPT  equ 24
EPR_TUP   equ 32
EPR_IDX   equ 40
EPR_FRAME equ 40                ; + 3 pushes = 64, 16-aligned
DEF_FUNC_LOCAL eg_project_rec, EPR_FRAME
    push rbx
    push r12
    push r13
    mov [rbp - EPR_EG], rdi
    mov [rbp - EPR_LEAF], rsi
    xor edi, edi
    call list_new
    mov [rbp - EPR_KEPT], rax
    mov rax, [rbp - EPR_EG]
    mov rbx, [rax + PyExceptionGroupObject.eg_exceptions]
    mov [rbp - EPR_TUP], rbx
    mov qword [rbp - EPR_IDX], 0
.epr_loop:
    mov r12, [rbp - EPR_IDX]
    mov rbx, [rbp - EPR_TUP]
    cmp r12, [rbx + PyTupleObject.ob_size]
    jge .epr_finish
    mov rax, [rbx + PyTupleObject.ob_item]
    mov r13, [rax + r12*8]      ; child exception
    mov rdi, r13
    call eg_is_base_exception_group
    test eax, eax
    jnz .epr_sub_group
    ; Leaf: linear scan leaf_list for pointer identity match
    mov rax, [rbp - EPR_LEAF]
    mov rcx, [rax + PyListObject.ob_size]
    mov rdx, [rax + PyListObject.ob_item]
    xor r8d, r8d
.epr_scan:
    cmp r8, rcx
    jge .epr_next
    cmp [rdx + r8*8], r13
    je .epr_keep_leaf
    inc r8
    jmp .epr_scan
.epr_keep_leaf:
    mov rdi, [rbp - EPR_KEPT]
    mov rsi, r13
    call list_append            ; err: internal scratch list
    jmp .epr_next
.epr_sub_group:
    mov rdi, r13
    mov rsi, [rbp - EPR_LEAF]
    call eg_project_rec         ; err: checked via ERR_PENDING below
    ERR_PENDING .epr_err
    test rax, rax
    jz .epr_next
    mov r13, rax
    mov rdi, [rbp - EPR_KEPT]
    mov rsi, r13
    call list_append            ; err: internal scratch list
    mov rdi, r13
    call obj_decref
.epr_next:
    inc qword [rbp - EPR_IDX]
    jmp .epr_loop
.epr_finish:
    mov rax, [rbp - EPR_KEPT]
    cmp qword [rax + PyListObject.ob_size], 0
    je .epr_empty
    mov rdi, [rbp - EPR_EG]
    mov rsi, rax
    call eg_derive              ; err: propagated directly (0 + exc pending)
    mov rbx, rax
    mov rdi, [rbp - EPR_KEPT]
    call obj_decref
    mov rax, rbx
    jmp .epr_ret
.epr_empty:
.epr_err:
    mov rdi, [rbp - EPR_KEPT]
    call obj_decref
    xor eax, eax
.epr_ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC eg_project_rec

;; ============================================================================
;; prep_reraise_star(orig, excs_list) -> PyObject* or 0
;; Fails: 0
;;
;; PEP 654 / CPython _PyExc_PrepReraiseStar:
;; rdi = orig exception (owned ref), rsi = list of rest/raised values (owned ref)
;; Returns: owned (None if all handled, exception to re-raise, or 0 on error)
;; Consumes references to both orig and excs_list.
;; ============================================================================
PRS_ORIG     equ 8
PRS_LIST     equ 16
PRS_RAISED   equ 24
PRS_RERAISED equ 32
PRS_LEAVES   equ 40
PRS_RERAEG   equ 48
PRS_RES      equ 56
PRS_I        equ 64             ; copy-loop index, across exc_isinstance
PRS_FRAME    equ 72             ; + 3 pushes = 96, 16-aligned
DEF_FUNC prep_reraise_star, PRS_FRAME
    push rbx
    push r12
    push r13

    mov [rbp - PRS_ORIG], rdi
    mov [rbp - PRS_LIST], rsi
    mov qword [rbp - PRS_RAISED], 0
    mov qword [rbp - PRS_RERAISED], 0
    mov qword [rbp - PRS_LEAVES], 0
    mov qword [rbp - PRS_RERAEG], 0
    mov qword [rbp - PRS_RES], 0

    mov rcx, [rsi + PyListObject.ob_size]
    test rcx, rcx
    jz .prs_all_none

    ; Non-EG orig: naked exception was caught and wrapped; at most one
    ; non-None entry exists in excs_list.
    mov rdi, [rbp - PRS_ORIG]
    call eg_is_base_exception_group
    test eax, eax
    jnz .prs_orig_is_eg

    mov rax, [rbp - PRS_LIST]
    mov rcx, [rax + PyListObject.ob_size]
    mov rsi, [rax + PyListObject.ob_item]
    xor edx, edx
    LOAD_NONE r8
.prs_naked_scan:
    cmp rdx, rcx
    jge .prs_all_none
    mov rax, [rsi + rdx*8]
    cmp rax, r8
    jne .prs_return_borrowed
    inc rdx
    jmp .prs_naked_scan

.prs_orig_is_eg:
    xor edi, edi
    call list_new
    mov [rbp - PRS_RAISED], rax
    xor edi, edi
    call list_new
    mov [rbp - PRS_RERAISED], rax

    ; Split non-None excs into reraised_list (same metadata as orig) vs raised_list.
    mov rbx, [rbp - PRS_ORIG]
    xor r12d, r12d
.prs_split_loop:
    mov rax, [rbp - PRS_LIST]
    cmp r12, [rax + PyListObject.ob_size]
    jge .prs_split_done
    mov rsi, [rax + PyListObject.ob_item]
    mov r13, [rsi + r12*8]
    LOAD_NONE r8
    cmp r13, r8
    je .prs_split_next

    ; is_same_exception_metadata(e, orig) && eg_is_base_exception_group(e)
    mov rdi, r13
    call eg_is_base_exception_group
    test eax, eax
    jz .prs_is_raised
    mov rax, [r13 + PyExceptionGroupObject.exc_tb]
    cmp rax, [rbx + PyExceptionGroupObject.exc_tb]
    jne .prs_is_raised
    mov rax, [r13 + PyExceptionGroupObject.exc_cause]
    cmp rax, [rbx + PyExceptionGroupObject.exc_cause]
    jne .prs_is_raised
    mov rax, [r13 + PyExceptionGroupObject.exc_context]
    cmp rax, [rbx + PyExceptionGroupObject.exc_context]
    jne .prs_is_raised

    mov rdi, [rbp - PRS_RERAISED]
    mov rsi, r13
    call list_append            ; err: internal scratch list
    jmp .prs_split_next

.prs_is_raised:
    mov rdi, [rbp - PRS_RAISED]
    mov rsi, r13
    call list_append            ; err: internal scratch list

.prs_split_next:
    inc r12
    jmp .prs_split_loop

.prs_split_done:
    ; Project orig onto leaves of reraised_list (if any).
    mov rax, [rbp - PRS_RERAISED]
    cmp qword [rax + PyListObject.ob_size], 0
    je .prs_combine

    xor edi, edi
    call list_new
    mov [rbp - PRS_LEAVES], rax
    xor r12d, r12d
.prs_collect_loop:
    mov rax, [rbp - PRS_RERAISED]
    cmp r12, [rax + PyListObject.ob_size]
    jge .prs_collect_done
    mov rsi, [rax + PyListObject.ob_item]
    mov rdi, [rsi + r12*8]
    mov rsi, [rbp - PRS_LEAVES]
    call eg_collect_leaves
    inc r12
    jmp .prs_collect_loop
.prs_collect_done:
    mov rdi, [rbp - PRS_ORIG]
    mov rsi, [rbp - PRS_LEAVES]
    call eg_project_rec         ; err: checked via ERR_PENDING below
    ERR_PENDING .prs_cleanup
    mov [rbp - PRS_RERAEG], rax

.prs_combine:
    mov rax, [rbp - PRS_RAISED]
    cmp qword [rax + PyListObject.ob_size], 0
    jne .prs_have_raised

    ; No newly raised exceptions: return reraised_eg (or None if NULL)
    mov rax, [rbp - PRS_RERAEG]
    test rax, rax
    jz .prs_all_none
    mov qword [rbp - PRS_RERAEG], 0
    mov [rbp - PRS_RES], rax
    jmp .prs_cleanup

.prs_have_raised:
    ; Append reraised_eg (if any) to raised_list
    mov rsi, [rbp - PRS_RERAEG]
    test rsi, rsi
    jz .prs_check_raised_len
    mov rdi, [rbp - PRS_RAISED]
    call list_append            ; err: internal scratch list
    mov rdi, [rbp - PRS_RERAEG]
    mov qword [rbp - PRS_RERAEG], 0
    call obj_decref

.prs_check_raised_len:
    mov rax, [rbp - PRS_RAISED]
    mov rcx, [rax + PyListObject.ob_size]
    cmp rcx, 1
    jne .prs_wrap_raised
    mov rax, [rax + PyListObject.ob_item]
    mov rax, [rax]
    jmp .prs_return_borrowed

.prs_wrap_raised:
    ; Build tuple from raised_list and determine ExceptionGroup vs BaseExceptionGroup
    mov rdi, rcx
    call tuple_new
    mov rbx, rax                ; rbx = tuple
    mov rax, [rbp - PRS_RAISED]
    mov r12, [rax + PyListObject.ob_size]
    xor r13d, r13d              ; 0 = all Exception, 1 = has BaseException
    xor ecx, ecx
.prs_copy_raised:
    cmp rcx, r12
    jge .prs_copy_raised_done
    mov [rbp - PRS_I], rcx
    mov rax, [rbp - PRS_RAISED]
    mov r8, [rax + PyListObject.ob_item]
    mov rdi, [r8 + rcx*8]
    push rdi
    INCREF rdi
    mov r9, [rbx + PyTupleObject.ob_item]
    mov [r9 + rcx*8], rdi
    pop rdi
    lea rsi, [rel exc_Exception_type]
    call exc_isinstance         ; err: exc_Exception_type is always valid
    test eax, eax
    jnz .prs_copy_raised_next
    mov r13d, 1
.prs_copy_raised_next:
    mov rcx, [rbp - PRS_I]
    inc rcx
    jmp .prs_copy_raised
.prs_copy_raised_done:
    CSTRING rdi, ""
    call str_from_cstr_heap
    mov r12, rax                ; empty message str
    lea rdi, [rel exc_ExceptionGroup_type]
    test r13d, r13d
    jz .prs_make_eg
    lea rdi, [rel exc_BaseExceptionGroup_type]
.prs_make_eg:
    mov rsi, r12
    mov rdx, rbx
    call eg_new
    mov [rbp - PRS_RES], rax
    mov rdi, r12
    call obj_decref
    mov rdi, rbx
    call obj_decref
    jmp .prs_cleanup

.prs_return_borrowed:
    INCREF rax
    mov [rbp - PRS_RES], rax
    jmp .prs_cleanup

.prs_all_none:
    LOAD_NONE rax
    INCREF rax
    mov [rbp - PRS_RES], rax

.prs_cleanup:
    mov rdi, [rbp - PRS_RERAEG]
    test rdi, rdi
    jz .prs_c1
    call obj_decref
.prs_c1:
    mov rdi, [rbp - PRS_LEAVES]
    test rdi, rdi
    jz .prs_c2
    call obj_decref
.prs_c2:
    mov rdi, [rbp - PRS_RERAISED]
    test rdi, rdi
    jz .prs_c3
    call obj_decref
.prs_c3:
    mov rdi, [rbp - PRS_RAISED]
    test rdi, rdi
    jz .prs_c4
    call obj_decref
.prs_c4:
    mov rdi, [rbp - PRS_LIST]
    call obj_decref
    mov rdi, [rbp - PRS_ORIG]
    call obj_decref
    mov rax, [rbp - PRS_RES]
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC prep_reraise_star

;; ============================================================================
;; Data section - ExceptionGroup type objects
;; ============================================================================
section .rodata

exc_name_BaseExceptionGroup: db "BaseExceptionGroup", 0
exc_name_ExceptionGroup:     db "ExceptionGroup", 0

section .data
; BaseExceptionGroup type — base = BaseException
align 8
global eg_install_methods
global exc_BaseExceptionGroup_type
exc_BaseExceptionGroup_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq exc_metatype             ; ob_type
    dq exc_name_BaseExceptionGroup ; tp_name
    dq PyExceptionGroupObject_size ; tp_basicsize
    dq eg_dealloc               ; tp_dealloc
    dq exc_repr                 ; tp_repr
    dq eg_str                   ; tp_str
    dq 0                        ; tp_hash
    dq 0                ; tp_call  (instances are not callable)
    dq eg_getattr               ; tp_getattr
    ; A setter at all.  There was none, so `e.__traceback__ = tb` on a group
    ; was "AttributeError: cannot set attribute" -- which is what unittest's
    ; _clean_tracebacks does to every error it reports, so CPython's
    ; test_exception_group could not even print its first failure.
    dq eg_setattr               ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq eg_type_call         ; tp_new  (constructor)
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq exc_BaseException_type   ; tp_base
    dq 0                        ; tp_dict
    dq 0                        ; tp_mro
    dq TYPE_FLAG_HAVE_GC        ; tp_flags
    dq 0                        ; tp_bases
    dq eg_traverse              ; tp_traverse
    dq eg_clear                 ; tp_clear
    dq PyExceptionObject.exc_dict ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

; ExceptionGroup type — base = BaseExceptionGroup (also inherits from Exception)
align 8
global exc_ExceptionGroup_type
exc_ExceptionGroup_type:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq exc_metatype             ; ob_type
    dq exc_name_ExceptionGroup  ; tp_name
    dq PyExceptionGroupObject_size ; tp_basicsize
    dq eg_dealloc               ; tp_dealloc
    dq exc_repr                 ; tp_repr
    dq eg_str                   ; tp_str
    dq 0                        ; tp_hash
    dq 0                ; tp_call  (instances are not callable)
    dq eg_getattr               ; tp_getattr
    ; A setter at all.  There was none, so `e.__traceback__ = tb` on a group
    ; was "AttributeError: cannot set attribute" -- which is what unittest's
    ; _clean_tracebacks does to every error it reports, so CPython's
    ; test_exception_group could not even print its first failure.
    dq eg_setattr               ; tp_setattr
    dq 0                        ; tp_richcompare
    dq 0                        ; tp_iter
    dq 0                        ; tp_iternext
    dq 0                        ; tp_init
    dq eg_type_call         ; tp_new  (constructor)
    dq 0                        ; tp_as_number
    dq 0                        ; tp_as_sequence
    dq 0                        ; tp_as_mapping
    dq exc_BaseExceptionGroup_type ; tp_base
    dq 0                        ; tp_dict
    dq eg_mro_tuple             ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_MUTABLE_TYPE ; tp_flags
    dq eg_bases_tuple           ; tp_bases
    dq eg_traverse              ; tp_traverse
    dq eg_clear                 ; tp_clear
    dq PyExceptionObject.exc_dict ; tp_dictoffset
    dq 0                        ; tp_tailslots
    dq 0                        ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

;; ExceptionGroup is the one builtin with two bases: BaseExceptionGroup for
;; the group machinery and Exception so that `except Exception` catches it.
;; A tp_base chain cannot say that, so it carries a real MRO.
align 8
eg_mro_items:
    dq exc_ExceptionGroup_type
    dq exc_BaseExceptionGroup_type
    dq exc_Exception_type
    dq exc_BaseException_type
    dq object_type
align 8
eg_mro_tuple:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq tuple_type               ; ob_type
    dq 5                        ; ob_size
    dq -1                       ; ob_hash
    dq eg_mro_items             ; ob_item

align 8
eg_bases_items:
    dq exc_BaseExceptionGroup_type
    dq exc_Exception_type
align 8
eg_bases_tuple:
    dq 0x00000000FFFFFFFF       ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                        ; ob_tid=0 (immortal), ob_mutex=0
    dq tuple_type               ; ob_type
    dq 2                        ; ob_size
    dq -1                       ; ob_hash
    dq eg_bases_items           ; ob_item
