; modules/pickle.asm - the native _pickle module: its types, its functions and
; what pickle_save.asm and pickle_load.asm both need.
;
; A Pickler or an Unpickler can be shared, and its buffers are not safe for two
; threads at once, so every entry from Python goes through pk_enter: one thread
; has the object until it leaves, and may come back into it from a callback.
; dump(), dumps(), load() and loads() make one of their own and need no turn.

%include "macros.inc"
%include "interpstate.inc"
%include "object.inc"
%include "value.inc"
%include "methodinit.inc"
%include "clinic.inc"
%include "attach.inc"
%include "syscall.inc"
%define PICKLE_INC_NO_EXTERN
%include "pickle.inc"

extern dict_add_new
extern ap_free
extern ap_malloc
extern ba_add_fn
extern bool_true
extern builtin_callable
extern builtin_getattr
extern builtin_id
extern builtin_sub_alloc
extern clinic_bind
extern core_publish
extern core_publish_str
extern dict_add_getset
extern dict_add_member
extern dict_get
extern dict_new
extern dict_set
extern dict_type
extern dunder_lookup
extern exc_AttributeError_type
extern exc_Exception_type
extern exc_KeyError_type
extern exc_OverflowError_type
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern gc_visit_subclass
extern get_iterator
extern hash_not_implemented
extern import_module
extern instance_setattr
extern int_fits_i64
extern int_to_i64
extern int_type
extern list_new
extern method_new
extern method_type
extern module_new
extern obj_as_c_long
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_is_true
extern picklebuf_init_type
extern picklebuf_type
extern pk_dict_next
extern pk_dump
extern pk_flush
extern pk_memo_clear
extern pk_memo_set
extern pk_take_bytes
extern PyBuffer_Release
extern rt_fork_gen
extern set_exception
extern signal_run_pending
extern str_from_cstr_heap
extern str_intern_cstr
extern str_method_split
extern str_type
extern tuple_new
extern tuple_type
extern type_call
extern type_from_parts
extern type_is_subtype
extern type_stamp_methods
extern type_type
extern ul_clear_to
extern ul_find_class
extern ul_load
extern ul_memo_put
extern ul_set_input
extern val_from_i64

; What .memo answers: an object standing for the memo of another.
struc PkProxy
    OB_HEAD
    .owner:     resq 1          ; the Pickler or the Unpickler, owned
endstruc

section .text

;; ############################################################################
;;                       CALLS AND ATTRIBUTES
;; ############################################################################

;; ============================================================================
;; pk_call_n(rdi = a callable, rsi = arguments, rdx = how many) -> rax = what it
;;   gives, owned
;; Fails: 0
;;
;; The callable is held for the call: it is often a field of the pickler, which
;; the call can set again.  Calling __init__ from inside one leaves 0 there.
;; ============================================================================
DEF_FUNC_LOCAL pk_call_n, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test rdi, rdi
    jz .gone
    INCREF_V rbx, rax
    call obj_call_n             ; err: returned once the callable is released
    xchg rbx, rax
    DECREF_V rax, rcx
    mov rax, rbx
    pop rbx
    leave
    ret
.gone:
    SET_EXC exc_RuntimeError_type, "__init__() was called while the object was in use"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_call_n

;; pk_call0(rdi = a callable) -> rax = what it gives, owned
;; Fails: 0
DEF_FUNC pk_call0
    xor edx, edx
    xor esi, esi
    leave
    jmp pk_call_n
END_FUNC pk_call0

PC_ARG1   equ 16                ; a pair of arguments
PC_FRAME  equ 16                ; + 0 pushes = 16, 16-aligned
;; pk_call1(rdi = a callable, rsi = its argument) -> rax = what it gives, owned
;; Fails: 0
DEF_FUNC pk_call1, PC_FRAME
    mov [rbp - PC_ARG1], rsi
    lea rsi, [rbp - PC_ARG1]
    mov edx, 1
    call pk_call_n              ; err: 0 is the answer then
    leave
    ret
END_FUNC pk_call1

;; pk_call2(rdi = a callable, rsi, rdx = its arguments) -> rax = what it gives,
;;   owned
;; Fails: 0
DEF_FUNC pk_call2, PC_FRAME
    mov [rbp - PC_ARG1], rsi
    mov [rbp - PC_ARG1 + 8], rdx
    lea rsi, [rbp - PC_ARG1]
    mov edx, 2
    call pk_call_n              ; err: 0 is the answer then
    leave
    ret
END_FUNC pk_call2

;; pk_call_tuple(rdi = a callable, rsi = a tuple of its arguments) -> rax = what
;;   it gives, owned
;; Fails: 0
DEF_FUNC pk_call_tuple
    mov rdx, [rsi + PyTupleObject.ob_size]
    mov rsi, [rsi + PyTupleObject.ob_item]
    leave
    jmp pk_call_n
END_FUNC pk_call_tuple

;; ============================================================================
;; pk_call_kw(rdi = a callable, rsi = a tuple, rdx = a dict of keyword
;;            arguments, or 0) -> rax = what it gives, owned
;; Fails: 0
;; ============================================================================
PCK_FN    equ 8
PCK_ARGS  equ 16
PCK_KW    equ 24
PCK_NPOS  equ 32
PCK_NKW   equ 40
PCK_BUF   equ 48
PCK_NAMES equ 56
PCK_FRAME equ 64                ; + 2 pushes = 80, 16-aligned
DEF_FUNC pk_call_kw, PCK_FRAME
    push rbx
    push r12
    test rdx, rdx
    jz .plain
    mov rax, [rdx + PyDictObject.ob_size]
    test rax, rax
    jz .plain
    mov [rbp - PCK_FN], rdi
    mov [rbp - PCK_ARGS], rsi
    mov [rbp - PCK_KW], rdx
    mov [rbp - PCK_NKW], rax
    mov rcx, [rsi + PyTupleObject.ob_size]
    mov [rbp - PCK_NPOS], rcx
    lea rdi, [rax + rcx]
    shl rdi, 3
    call ap_malloc
    mov [rbp - PCK_BUF], rax
    mov rdi, [rbp - PCK_NKW]
    call tuple_new
    mov [rbp - PCK_NAMES], rax
    mov rdi, [rbp - PCK_BUF]
    mov rax, [rbp - PCK_ARGS]
    mov rsi, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - PCK_NPOS]
    rep movsq
    xor ebx, ebx                ; how many keywords are in place
    xor r12d, r12d              ; where in the dict
.keyword:
    mov rdi, [rbp - PCK_KW]
    mov rsi, r12
    call pk_dict_next
    mov r12, rcx
    test rax, rax
    jz .collected
    cmp rbx, [rbp - PCK_NKW]
    jae .extra
    mov rcx, [rbp - PCK_NAMES]
    mov rcx, [rcx + PyTupleObject.ob_item]
    mov [rcx + rbx*8], rax
    mov rcx, [rbp - PCK_NPOS]
    add rcx, rbx
    mov rsi, [rbp - PCK_BUF]
    mov [rsi + rcx*8], rdx
    inc rbx
    V_TEST_PTR rax, rcx
    ja .not_str
    mov rax, [rax + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .not_str
    jmp .keyword
.extra:
    mov rbx, rdx
    DECREF_V rax, rcx
    DECREF_V rbx, rcx
    mov rbx, [rbp - PCK_NKW]
    jmp .resized
.collected:
    cmp rbx, [rbp - PCK_NKW]
    jne .resized
    mov rdi, [rbp - PCK_FN]
    mov rsi, [rbp - PCK_BUF]
    mov rdx, [rbp - PCK_NPOS]
    add rdx, rbx
    mov rax, [rbp - PCK_NAMES]
    mov [gs:ThreadState.kw_names_pending], rax
    call pk_call_n              ; err: returned once the arguments are released
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov r12, rax
    jmp .release
.not_str:
    SET_EXC exc_TypeError_type, "keywords must be strings"
    jmp .failed
.resized:
    SET_EXC exc_RuntimeError_type, "dictionary changed size during iteration"
.failed:
    xor r12d, r12d
.release:
    dec rbx
    js .released
    mov rcx, [rbp - PCK_NPOS]
    add rcx, rbx
    mov rsi, [rbp - PCK_BUF]
    mov rdi, [rsi + rcx*8]
    DECREF_V rdi, rcx
    jmp .release
.released:
    mov rdi, [rbp - PCK_NAMES]
    call obj_decref
    mov rdi, [rbp - PCK_BUF]
    call ap_free
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
.plain:
    pop r12
    pop rbx
    leave
    jmp pk_call_tuple
END_FUNC pk_call_kw

;; pk_drop_exc() -> nothing; the pending exception is gone
DEF_FUNC pk_drop_exc
    xor edi, edi
    xchg rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    leave
    ret
END_FUNC pk_drop_exc

;; pk_drop_exc_if(rdi = an exception type) -> nothing; the pending exception is
;;   gone when it is one of those
DEF_FUNC_LOCAL pk_drop_exc_if
    mov rsi, rdi
    mov rax, [gs:ThreadState.current_exception]
    test rax, rax
    jz .keep
    mov rdi, [rax + PyObject.ob_type]
    call type_is_subtype
    test eax, eax
    jz .keep
    leave
    jmp pk_drop_exc
.keep:
    leave
    ret
END_FUNC pk_drop_exc_if

;; pk_getattr(rdi = a Value, rsi = a name) -> rax = the attribute, owned
;; Fails: 0
DEF_FUNC pk_getattr, PC_FRAME
    mov [rbp - PC_ARG1], rdi
    mov [rbp - PC_ARG1 + 8], rsi
    lea rdi, [rbp - PC_ARG1]
    mov esi, 2
    call builtin_getattr        ; err: 0 is the answer then
    leave
    ret
END_FUNC pk_getattr

;; ============================================================================
;; pk_get_item_absent_ok(rdi = a mapping, rsi = a key) -> rax = mapping[key],
;;   owned, or 0 when it raised KeyError
;; Fails: 0?
;; ============================================================================
DEF_FUNC pk_get_item_absent_ok
    V_TEST_PTR rdi, rax
    ja .refuse
    mov rax, [rdi + PyObject.ob_type]
    CMP_SYM rax, dict_type
    je .dict
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .refuse
    mov rax, [rax + PyMappingMethods.mp_subscript]
    test rax, rax
    jz .refuse
    call rax
    test rax, rax
    jnz .done
    lea rdi, [rel exc_KeyError_type]
    call pk_drop_exc_if
    xor eax, eax
.done:
    leave
    ret
.dict:
    leave
    jmp dict_get
.refuse:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "'%T' object is not subscriptable"
    call exc_format
    RET_NULL
    leave
    ret
END_FUNC pk_get_item_absent_ok

;; pk_set_item(rdi = a Value, rsi = a key, rdx = a value) -> rax = 0
;; Fails: -1
DEF_FUNC pk_set_item
    V_TEST_PTR rdi, rax
    ja .refuse
    mov rax, [rdi + PyObject.ob_type]
    mov rax, [rax + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .refuse
    mov rax, [rax + PyMappingMethods.mp_ass_subscript]
    test rax, rax
    jz .refuse
    call rax
    movsxd rax, eax
    leave
    ret
.refuse:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "'%T' object does not support item assignment"
    call exc_format
    mov rax, -1
    leave
    ret
END_FUNC pk_set_item

;; pk_pair(rdi, rsi = two Values) -> rax = a tuple of them
DEF_FUNC pk_pair, PC_FRAME
    mov [rbp - PC_ARG1], rdi
    mov [rbp - PC_ARG1 + 8], rsi
    mov edi, 2
    call tuple_new
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rdi, [rbp - PC_ARG1]
    INCREF_V rdi, rcx
    mov [rdx], rdi
    mov rsi, [rbp - PC_ARG1 + 8]
    INCREF_V rsi, rcx
    mov [rdx + 8], rsi
    leave
    ret
END_FUNC pk_pair

;; pk_is_iterator(rdi = a Value) -> eax = whether it has a __next__
DEF_FUNC pk_is_iterator
    V_TEST_PTR rdi, rax
    ja .no
    mov rdi, [rdi + PyObject.ob_type]
    cmp qword [rdi + PyTypeObject.tp_iternext], 0
    jne .yes
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .no
    CSTRING rsi, "__next__"
    call dunder_lookup
    test rax, rax
    jz .no
    DECREF_V rax, rcx
.yes:
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC pk_is_iterator

;; ============================================================================
;; pk_import(rdi = a name) -> rax = the module of that name, owned
;; Fails: 0
;; The module itself for a dotted name, as PyImport_Import.
;; ============================================================================
PIM_NAME  equ 8
PIM_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC pk_import, PIM_FRAME
    mov [rbp - PIM_NAME], rdi
    V_TEST_PTR rdi, rax
    ja .not_str
    mov rax, [rdi + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rcx, .not_str
    xor esi, esi
    xor edx, edx
    call import_module
    ERR_NULL .fail
    DECREF_V rax, rcx
    INTERP_GET rdi, sys_modules
    mov rsi, [rbp - PIM_NAME]
    call pk_get_item_absent_ok  ; err: passed on
    test rax, rax
    jnz .done
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    lea rdi, [rel exc_KeyError_type]
    CSTRING rsi, "%S"
    mov rdx, [rbp - PIM_NAME]
    call exc_format
    jmp .fail
.not_str:
    SET_EXC exc_TypeError_type, "module name must be a string"
.fail:
    RET_NULL
.done:
    leave
    ret
END_FUNC pk_import

;; ============================================================================
;; pk_split_path(rdi = what the path is in, or 0, rsi = a str, dotted) -> rax =
;;   a list of its parts
;; Fails: 0
;;
;; What a function holds in its own namespace cannot be reached by a path.
;; ============================================================================
PSP_ARGS  equ 16                ; the str and "."
PSP_OBJ   equ 24
PSP_LIST  equ 32
PSP_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC pk_split_path, PSP_FRAME
    mov [rbp - PSP_OBJ], rdi
    mov [rbp - PSP_ARGS], rsi
    mov rcx, [rsi + PyStrObject.ob_size]
    lea rdi, [rsi + PyStrObject.data]
.scan:
    dec rcx
    js .one
    cmp byte [rdi + rcx], '.'
    jne .scan
    mov rax, [rel PKN(dot)]
    mov [rbp - PSP_ARGS + 8], rax
    lea rdi, [rbp - PSP_ARGS]
    mov esi, 2
    call str_method_split
    ERR_NULL .done
    mov [rbp - PSP_LIST], rax
    jmp .check
.one:
    mov edi, 1
    call list_new
    mov [rbp - PSP_LIST], rax
    mov rsi, [rbp - PSP_ARGS]
    INCREF rsi
    mov rdx, [rax + PyListObject.ob_item]
    mov [rdx], rsi
    mov qword [rax + PyListObject.ob_size], 1
.check:
    mov rax, [rbp - PSP_LIST]
    mov rcx, [rax + PyListObject.ob_size]
    mov rdx, [rax + PyListObject.ob_item]
    mov rsi, "<locals>"
.part:
    dec rcx
    js .done
    mov rdi, [rdx + rcx*8]
    cmp qword [rdi + PyStrObject.ob_size], 8
    jne .part
    cmp [rdi + PyStrObject.data], rsi
    jne .part
    mov rdi, rax
    call obj_decref
    lea rdi, [rel exc_AttributeError_type]
    mov rdx, [rbp - PSP_ARGS]
    mov rcx, [rbp - PSP_OBJ]
    CSTRING rsi, "Can't get local object %R"
    CSTRING rax, "Can't get local attribute %R on %R"
    test rcx, rcx
    cmovnz rsi, rax
    call exc_format
    RET_NULL
.done:
    leave
    ret
END_FUNC pk_split_path

;; ============================================================================
;; pk_deep_attribute(rdi = a Value, rsi = a list of names, at least one)
;;   -> rax = what that path leads to, owned, rdx = what has it, owned;
;;   both 0 when there is no such attribute
;; Fails: 0?
;; ============================================================================
PDA_LIST  equ 8
PDA_PARENT equ 16
PDA_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC pk_deep_attribute, PDA_FRAME
    push rbx
    push r12
    mov [rbp - PDA_LIST], rsi
    mov rbx, rdi                ; where the path has led
    INCREF_V rbx, rax
    mov qword [rbp - PDA_PARENT], 0
    xor r12d, r12d
.next:
    mov rax, [rbp - PDA_LIST]
    cmp r12, [rax + PyListObject.ob_size]
    jae .done
    mov rax, [rax + PyListObject.ob_item]
    mov rsi, [rax + r12*8]
    inc r12
    mov rdi, rbx
    call obj_getattr_opt        ; err: 0 and what is pending go to the caller
    mov rdi, [rbp - PDA_PARENT]
    mov [rbp - PDA_PARENT], rbx
    mov rbx, rax
    XDECREF_V rdi, rcx
    test rbx, rbx
    jnz .next
    mov rdi, [rbp - PDA_PARENT]
    mov [rbp - PDA_PARENT], rbx
    DECREF_V rdi, rcx
.done:
    mov rax, rbx
    mov rdx, [rbp - PDA_PARENT]
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_deep_attribute

;; ############################################################################
;;                       WHOSE TURN
;; ############################################################################

;; ============================================================================
;; pk_enter(rbx = a Pickler or an Unpickler) -> rax = 0; it is this thread's
;;   until pk_leave
;; Fails: -1
;;
;; .user holds the thread's state, and above bit 48 how many times the process
;; has forked: a thread that had the object in the parent is not in the child.
;; ============================================================================
PKE_TIME  equ 16                ; a timespec
PKE_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL pk_enter, PKE_FRAME
    push r12
    mov r12, [rel rt_fork_gen]
    shl r12, 48
    or r12, [gs:ThreadState.ts_self]
    cmp [rbx + PkHead.user], r12
    je .again
.try:
    xor eax, eax
    lock cmpxchg [rbx + PkHead.user], r12
    jz .ours
    mov rcx, rax
    xor rcx, r12
    shr rcx, 48
    jz .wait
    ; Left from before a fork, by this thread or by one that is gone.
    mov rcx, rax
    lock cmpxchg [rbx + PkHead.user], r12
    jnz .try
    xor rcx, r12
    shl rcx, 16
    jz .again
.ours:
    mov qword [rbx + PkHead.uses], 0
.again:
    inc qword [rbx + PkHead.uses]
    xor eax, eax
    pop r12
    leave
    ret
.wait:
    mov qword [rbp - PKE_TIME], 0
    mov qword [rbp - PKE_TIME + 8], 50000
    ALLOW_THREADS_BEGIN
    lea rdi, [rbp - PKE_TIME]
    xor esi, esi
    mov eax, SYS_nanosleep
    syscall
    ALLOW_THREADS_END
    call signal_run_pending
    test eax, eax
    jz .try
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC pk_enter

;; pk_leave(rbx = what pk_enter was given) -> nothing; rax and rdx are kept
;; ABI: leaf
DEF_FUNC_BARE_LOCAL pk_leave
    dec qword [rbx + PkHead.uses]
    jg .done
    mov qword [rbx + PkHead.user], 0
.done:
    ret
END_FUNC pk_leave

;; ############################################################################
;;                       THE PICKLER
;; ############################################################################

;; pk_new(rdi = pickler_type or a subclass) -> rax = an empty one
DEF_FUNC_LOCAL pk_new
    call builtin_sub_alloc
    mov qword [rax + PyPickler.frame_start], -1
    mov qword [rax + PyPickler.frame_lim], -1
    leave
    ret
END_FUNC pk_new

;; pk_traverse(rdi = a Pickler, r14 = visit callback) -> nothing
DEF_FUNC_LOCAL pk_traverse, 8   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    xor r12d, r12d
.ref:
    mov rdi, [rbx + PyPickler.refs + r12*8]
    VISIT_V rdi, rax
    inc r12d
    cmp r12d, PK_REFS
    jb .ref
    mov r12, [rbx + PyPickler.memo]
    mov r13, [rbx + PyPickler.memo_max]
    test r12, r12
    jz .visited
    add r13, r13
.entry:
    mov rdi, [r12 + PkMemo.key]
    VISIT_V rdi, rax
    add r12, PkMemo_size
    dec r13
    jnz .entry
.visited:
    mov rdi, rbx
    mov esi, PyPickler_size
    call gc_visit_subclass
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_traverse

;; pk_clear(rdi = a Pickler) -> nothing
DEF_FUNC_LOCAL pk_clear, 0      ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    xor r12d, r12d
    mov [rbx + PyPickler.pers_self], r12
.ref:
    xor edi, edi
    xchg rdi, [rbx + PyPickler.refs + r12*8]
    XDECREF_V rdi, rcx
    inc r12d
    cmp r12d, PK_REFS
    jb .ref
    call pk_memo_clear
    xor eax, eax
    mov [rbx + PyPickler.out_len], rax
    mov [rbx + PyPickler.out_cap], rax
    mov [rbx + PyPickler.out_lim], rax
    mov qword [rbx + PyPickler.frame_start], -1
    mov qword [rbx + PyPickler.frame_lim], -1
    xor edi, edi
    xchg rdi, [rbx + PyPickler.out]
    test rdi, rdi
    jz .done
    call ap_free
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_clear

;; pk_dealloc(rdi = an object of any type here) -> nothing
DEF_FUNC_LOCAL pk_dealloc, 8    ; + 1 push = 16, 16-aligned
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
END_FUNC pk_dealloc

;; pk_truth(rdi = an argument, or 0 for True) -> rax = 0 or 1
;; Fails: -1
DEF_FUNC_LOCAL pk_truth
    test rdi, rdi
    jz .yes
    call obj_is_true            ; err: -1 is passed on
    movsxd rax, eax
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
END_FUNC pk_truth

;; ============================================================================
;; pk_set_options(rbx = the pickler, rdi = [protocol, fix_imports,
;;                buffer_callback], each 0 when not given, rsi = the file, or 0
;;                when the pickle is not for one) -> rax = 0
;; Fails: -1
;; ============================================================================
PSO_OPTS  equ 8
PSO_FILE  equ 16
PSO_FIX   equ 24
PSO_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_set_options, PSO_FRAME
    mov [rbp - PSO_OPTS], rdi
    mov [rbp - PSO_FILE], rsi
    mov rdi, [rdi + 8]
    call pk_truth
    ERR_M1 .fail
    mov [rbp - PSO_FIX], rax
    mov rcx, [rbp - PSO_OPTS]
    mov rdi, [rcx]
    mov eax, PK_DEFAULT
    test rdi, rdi
    jz .protocol
    IS_NONE rdi
    je .protocol
    call obj_as_c_long          ; err: rdx says
    test rdx, rdx
    js .fail
    mov ecx, PK_HIGHEST
    test rax, rax
    cmovs eax, ecx
    js .protocol
    cmp rax, rcx
    jg .too_high
.protocol:
    mov [rbx + PyPickler.proto], eax
    xor ecx, ecx
    test eax, eax
    setnz cl
    mov [rbx + PyPickler.bin], ecx
    xor ecx, ecx
    cmp eax, 3
    cmovb ecx, [rbp - PSO_FIX]
    mov [rbx + PyPickler.fix_imports], ecx

    mov rdi, [rbp - PSO_FILE]
    test rdi, rdi
    jz .callback
    mov rsi, [rel PKN(write)]
    call obj_getattr_opt
    ERR_PENDING .fail
    test rax, rax
    jz .no_write
    xchg rax, [rbx + PyPickler.write]
    XDECREF_V rax, rcx
.callback:
    mov rcx, [rbp - PSO_OPTS]
    mov rax, [rcx + 16]
    test rax, rax
    jz .ok
    IS_NONE rax
    je .ok
    cmp dword [rbx + PyPickler.proto], 5
    jl .no_callback
    INCREF_V rax, rcx
    xchg rax, [rbx + PyPickler.buffer_callback]
    XDECREF_V rax, rcx
.ok:
    xor eax, eax
    leave
    ret
.too_high:
    SET_EXC exc_ValueError_type, "pickle protocol must be <= 5"
    jmp .fail
.no_write:
    SET_EXC exc_TypeError_type, "file must have a 'write' attribute"
    jmp .fail
.no_callback:
    SET_EXC exc_ValueError_type, "buffer_callback needs protocol >= 5"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC pk_set_options

;; ============================================================================
;; pk_method_ref(rbx = a Pickler or an Unpickler, rdi = a method's name,
;;               rsi = where the function goes, rdx = where its self does)
;;   -> rax = 0
;; Fails: -1
;;
;; A bound method of the object itself is taken apart, so that the object does
;; not hold itself.
;; ============================================================================
PMR_FN    equ 8
PMR_SELF  equ 16
PMR_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL pk_method_ref, PMR_FRAME
    mov [rbp - PMR_FN], rsi
    mov [rbp - PMR_SELF], rdx
    mov rsi, rdi
    mov rdi, rbx
    call obj_getattr_opt
    ERR_PENDING .fail
    xor edx, edx
    test rax, rax
    jz .store
    V_TEST_PTR rax, rcx
    ja .store
    IS_OBJ_TYPE rax, method_type
    jne .store
    cmp [rax + PyMethodObject.im_self], rbx
    jne .store
    mov rdi, rax
    mov rax, [rax + PyMethodObject.im_func]
    INCREF_V rax, rcx
    push rax
    push rax
    call obj_decref
    pop rax
    pop rax
    mov rdx, rbx
.store:
    mov rcx, [rbp - PMR_SELF]
    mov [rcx], rdx
    mov rcx, [rbp - PMR_FN]
    xchg rax, [rcx]
    XDECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC pk_method_ref

;; ============================================================================
;; pk_method_init(args = (self, file[, protocol[, fix_imports[,
;;                buffer_callback]]]), nargs) -> rax = None
;; Fails: 0
;; ============================================================================
PMI_SLOTS equ 32                ; the four
PMI_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL pk_method_init, PMI_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel pk_spec_pickler]
    lea rcx, [rbp - PMI_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    call pk_enter
    ERR_M1 .fail
    cmp qword [rbx + PyPickler.write], 0
    je .fresh
    mov rdi, rbx
    call pk_clear
.fresh:
    lea rdi, [rbp - PMI_SLOTS + 8]
    mov rsi, [rbp - PMI_SLOTS]
    call pk_set_options
    ERR_M1 .fail_leave
    xor eax, eax
    mov [rbx + PyPickler.fast], eax
    mov [rbx + PyPickler.fast_nesting], rax
    ; The type itself has neither: what is set there is set already.
    IS_OBJ_TYPE rbx, pickler_type
    je .ok
    mov rdi, [rel PKN(persistent_id)]
    lea rsi, [rbx + PyPickler.pers_func]
    lea rdx, [rbx + PyPickler.pers_self]
    call pk_method_ref
    ERR_M1 .fail_leave
    cmp qword [rbx + PyPickler.dispatch_table], 0
    jne .ok
    mov rdi, rbx
    mov rsi, [rel PKN(dispatch_table)]
    call obj_getattr_opt
    ERR_PENDING .fail_leave
    xchg rax, [rbx + PyPickler.dispatch_table]
    XDECREF_V rax, rcx
.ok:
    call pk_leave
    LOAD_NONE rax
    pop rbx
    leave
    ret
.fail_leave:
    call pk_leave
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_method_init

;; pk_method_dump(args = (self, obj), nargs) -> rax = None
;; Fails: 0
PMD_OBJ   equ 8
PMD_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL pk_method_dump, PMD_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel pk_spec_method_dump]
    lea rcx, [rbp - PMD_OBJ]
    call clinic_bind
    ERR_M1 .fail
    call pk_enter
    ERR_M1 .fail
    cmp qword [rbx + PyPickler.write], 0
    je .not_init
    xor eax, eax
    mov [rbx + PyPickler.out_len], rax
    mov [rbx + PyPickler.out_lim], rax
    mov qword [rbx + PyPickler.frame_start], -1
    mov qword [rbx + PyPickler.frame_lim], -1
    mov rdi, [rbp - PMD_OBJ]
    call pk_dump
    ERR_M1 .fail_leave
    call pk_flush
    ERR_M1 .fail_leave
    call pk_leave
    LOAD_NONE rax
    pop rbx
    leave
    ret
.not_init:
    mov rdi, [rel pickling_err_type]
    CSTRING rsi, "Pickler.__init__() was not called by %T.__init__()"
    mov rdx, rbx
    call exc_format
.fail_leave:
    call pk_leave
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_method_dump

;; pk_method_clear_memo(args = (self,), nargs) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL pk_method_clear_memo, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    call pk_enter
    ERR_M1 .fail
    call pk_memo_clear
    call pk_leave
    LOAD_NONE rax
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_method_clear_memo

;; pk_method_sizeof(args = (self,), nargs) -> rax = how many bytes it is
DEF_FUNC_LOCAL pk_method_sizeof
    mov rdx, [rdi]
    mov rax, [rdx + PyObject.ob_type]
    mov rdi, [rax + PyTypeObject.tp_basicsize]
    cmp qword [rdx + PyPickler.memo], 0
    je .output
    mov rcx, [rdx + PyPickler.memo_max]
    shl rcx, 5                  ; twice that many entries, of 16 bytes
    add rdi, rcx
.output:
    add rdi, [rdx + PyPickler.out_cap]
    leave
    jmp val_from_i64
END_FUNC pk_method_sizeof

;; pk_method_ref_get(rdi = a function, or 0, rsi = its self, or 0, rdx = the
;;                   name it is asked for by) -> rax = the function or the bound
;;                   method, owned
;; Fails: 0
DEF_FUNC_LOCAL pk_method_ref_get
    test rdi, rdi
    jz .unset
    test rsi, rsi
    jnz .bound
    mov rax, rdi
    INCREF_V rax, rcx
    leave
    ret
.bound:
    leave
    jmp method_new
.unset:
    lea rdi, [rel exc_AttributeError_type]
    lea rsi, [rdx + PyStrObject.data]
    call set_exception
    RET_NULL
    leave
    ret
END_FUNC pk_method_ref_get

;; ============================================================================
;; pk_method_ref_set(rdi = a Value, or 0 to delete, rsi = where the function
;;                   goes, rdx = where its self does, rcx = the message when it
;;                   cannot be called) -> rax = 0
;; Fails: -1
;; ============================================================================
PRS_VAL   equ 8
PRS_FN    equ 16
PRS_SELF  equ 24
PRS_MSG   equ 32
PRS_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_method_ref_set, PRS_FRAME
    mov [rbp - PRS_VAL], rdi
    mov [rbp - PRS_FN], rsi
    mov [rbp - PRS_SELF], rdx
    mov [rbp - PRS_MSG], rcx
    test rdi, rdi
    jz .delete
    lea rdi, [rbp - PRS_VAL]
    mov esi, 1
    call builtin_callable       ; err: one argument
    CMP_SYM rax, bool_true
    jne .not_callable
    mov rax, [rbp - PRS_VAL]
    INCREF_V rax, rcx
    mov rcx, [rbp - PRS_SELF]
    mov qword [rcx], 0
    mov rcx, [rbp - PRS_FN]
    xchg rax, [rcx]
    XDECREF_V rax, rcx
    xor eax, eax
    leave
    ret
.delete:
    call pk_no_delete
    leave
    ret
.not_callable:
    lea rdi, [rel exc_TypeError_type]
    mov rsi, [rbp - PRS_MSG]
    call set_exception
    mov rax, -1
    leave
    ret
END_FUNC pk_method_ref_set

;; pk_no_delete() -> rax = -1, always
DEF_FUNC_LOCAL pk_no_delete
    SET_EXC exc_TypeError_type, "attribute deletion is not supported"
    mov rax, -1
    leave
    ret
END_FUNC pk_no_delete

;; pk_get_persistent_id(rdi = a Pickler) -> rax = Value, owned
;; Fails: 0
DEF_FUNC_LOCAL pk_get_persistent_id
    mov rsi, [rdi + PyPickler.pers_self]
    mov rdi, [rdi + PyPickler.pers_func]
    mov rdx, [rel PKN(persistent_id)]
    leave
    jmp pk_method_ref_get
END_FUNC pk_get_persistent_id

;; pk_set_persistent_id(rdi = a Pickler, rsi = a Value or 0) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL pk_set_persistent_id
    mov rax, rdi
    mov rdi, rsi
    lea rsi, [rax + PyPickler.pers_func]
    lea rdx, [rax + PyPickler.pers_self]
    CSTRING rcx, "persistent_id must be a callable taking one argument"
    leave
    jmp pk_method_ref_set
END_FUNC pk_set_persistent_id

;; ############################################################################
;;                       THE PICKLER'S MEMO, FROM OUTSIDE
;; ############################################################################

;; pk_proxy_new(rdi = whose memo, rsi = the proxy's type) -> rax = the proxy
DEF_FUNC_LOCAL pk_proxy_new, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov edi, PkProxy_size
    call gc_alloc
    INCREF rbx
    mov [rax + PkProxy.owner], rbx
    mov rbx, rax
    mov rdi, rax
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC pk_proxy_new

;; pk_proxy_traverse(rdi = a proxy, r14 = visit callback) -> nothing
DEF_FUNC_LOCAL pk_proxy_traverse
    mov rdi, [rdi + PkProxy.owner]
    VISIT_V rdi, rax
    leave
    ret
END_FUNC pk_proxy_traverse

;; pk_proxy_clear(rdi = a proxy) -> nothing
DEF_FUNC_LOCAL pk_proxy_clear
    xor eax, eax
    xchg rax, [rdi + PkProxy.owner]
    XDECREF_V rax, rcx
    leave
    ret
END_FUNC pk_proxy_clear

;; pk_proxy_reduce(rdi = a dict, owned, or 0) -> rax = (dict, (it,)), owned
;; Fails: 0
DEF_FUNC_LOCAL pk_proxy_reduce, 8       ; + 1 push = 16, 16-aligned
    push rbx
    test rdi, rdi
    jz .fail
    mov rbx, rdi
    mov edi, 1
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov [rcx], rbx
    mov rbx, rax
    lea rdi, [rel dict_type]
    mov rsi, rax
    call pk_pair
    xchg rbx, rax
    mov rdi, rax
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_proxy_reduce

;; pk_get_memo(rdi = a Pickler) -> rax = a proxy, owned
DEF_FUNC_LOCAL pk_get_memo
    lea rsi, [rel pk_proxy_type]
    leave
    jmp pk_proxy_new
END_FUNC pk_get_memo

;; pk_proxy_method_clear(args = (self,), nargs) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL pk_proxy_method_clear
    ; The field itself is an array of one argument.
    mov rax, [rdi]
    lea rdi, [rax + PkProxy.owner]
    mov esi, 1
    call pk_method_clear_memo   ; err: 0 is the answer then
    leave
    ret
END_FUNC pk_proxy_method_clear

;; ============================================================================
;; pk_proxy_method_copy(args = (self,), nargs) -> rax = {id(obj): (number, obj)}
;; Fails: 0
;; ============================================================================
PPC_DICT  equ 8
PPC_I     equ 16
PPC_OBJ   equ 24
PPC_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL pk_proxy_method_copy, PPC_FRAME
    push rbx
    mov rax, [rdi]
    mov rbx, [rax + PkProxy.owner]
    call pk_enter
    ERR_M1 .fail
    call dict_new
    mov [rbp - PPC_DICT], rax
    mov qword [rbp - PPC_I], 0
.entry:
    ; Read again each time: making a tuple can start a collection, and what
    ; that finds can run Python.
    mov rcx, [rbp - PPC_I]
    mov rax, [rbx + PyPickler.memo_max]
    add rax, rax
    cmp rcx, rax
    jae .done
    inc qword [rbp - PPC_I]
    shl rcx, 4
    add rcx, [rbx + PyPickler.memo]
    mov rsi, [rcx + PkMemo.key]
    test rsi, rsi
    jz .entry
    mov [rbp - PPC_OBJ], rsi
    mov rdi, [rcx + PkMemo.idx]
    call val_from_i64
    mov rdi, rax
    mov rsi, [rbp - PPC_OBJ]
    call pk_pair
    push rax
    push rax
    lea rdi, [rbp - PPC_OBJ]
    mov esi, 1
    call builtin_id             ; err: every object has one
    mov rsi, rax
    mov [rbp - PPC_OBJ], rax
    mov rdx, [rsp]
    mov rdi, [rbp - PPC_DICT]
    call dict_set               ; err: an int key
    mov rdi, [rbp - PPC_OBJ]
    DECREF_V rdi, rcx
    pop rdi
    pop rcx
    call obj_decref
    jmp .entry
.done:
    call pk_leave
    mov rax, [rbp - PPC_DICT]
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_proxy_method_copy

;; pk_proxy_method_reduce(args = (self,), nargs) -> rax = (dict, (contents,))
;; Fails: 0
DEF_FUNC_LOCAL pk_proxy_method_reduce
    call pk_proxy_method_copy   ; err: passed on
    mov rdi, rax
    leave
    jmp pk_proxy_reduce
END_FUNC pk_proxy_method_reduce

;; ============================================================================
;; pk_set_memo(rdi = a Pickler, rsi = a proxy, a dict as copy() gives, or 0)
;;   -> rax = 0
;; Fails: -1
;;
;; The new memo is built in a pickler that is only a memo, in this frame, and
;; then changes places with the old one.
;; ============================================================================
PSM_SELF  equ 8
PSM_SRC   equ 16
PSM_I     equ 24
PSM_KEY   equ 32
PSM_VAL   equ 40
PSM_NEW   equ 48 + PyPickler_size
PSM_FRAME equ ((PSM_NEW + 15) / 16) * 16        ; + 2 pushes, 16-aligned
DEF_FUNC_LOCAL pk_set_memo, PSM_FRAME
    push rbx
    push r12
    mov [rbp - PSM_SELF], rdi
    mov [rbp - PSM_SRC], rsi
    test rsi, rsi
    jz .delete
    lea rdi, [rbp - PSM_NEW]
    mov ecx, PyPickler_size / 8
    xor eax, eax
    rep stosq
    mov [rbp - PSM_I], rax
    mov rax, rsi
    V_TEST_PTR rsi, rcx
    ja .bad_type
    IS_OBJ_TYPE rsi, pk_proxy_type
    je .proxy
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .bad_type

    lea rbx, [rbp - PSM_NEW]
.item:
    mov rdi, [rbp - PSM_SRC]
    mov rsi, [rbp - PSM_I]
    call pk_dict_next
    mov [rbp - PSM_I], rcx
    test rax, rax
    jz .swap
    mov [rbp - PSM_VAL], rdx
    DECREF_V rax, rcx
    mov rdx, [rbp - PSM_VAL]
    V_TEST_PTR rdx, rax
    ja .bad_value
    mov rax, [rdx + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE rax, rcx, .bad_value
    cmp qword [rdx + PyTupleObject.ob_size], 2
    jne .bad_value
    mov rax, [rdx + PyTupleObject.ob_item]
    mov rcx, [rax + 8]
    mov [rbp - PSM_KEY], rcx
    mov rdi, [rax]
    call pk_as_number           ; err: rdx says
    test rdx, rdx
    js .fail_value
    mov rdi, [rbp - PSM_KEY]
    mov rsi, rax
    call pk_memo_set
    mov rdi, [rbp - PSM_VAL]
    DECREF_V rdi, rcx
    jmp .item

.proxy:
    mov rbx, [rsi + PkProxy.owner]
    mov r12, rbx
    call pk_enter
    ERR_M1 .fail
    mov rcx, [r12 + PyPickler.memo_max]
    add rcx, rcx
    mov [rbp - PSM_I], rcx
    mov r12, [r12 + PyPickler.memo]
    lea rbx, [rbp - PSM_NEW]
.entry:
    dec qword [rbp - PSM_I]
    js .copied
    mov rdi, [r12 + PkMemo.key]
    mov rsi, [r12 + PkMemo.idx]
    add r12, PkMemo_size
    test rdi, rdi
    jz .entry
    call pk_memo_set
    jmp .entry
.copied:
    mov rax, [rbp - PSM_SRC]
    mov rbx, [rax + PkProxy.owner]
    call pk_leave

.swap:
    mov rbx, [rbp - PSM_SELF]
    call pk_enter
    ERR_M1 .fail_memo
    lea r12, [rbp - PSM_NEW]
%macro PSM_SWAP 1
    mov rax, [r12 + PyPickler.%1]
    xchg rax, [rbx + PyPickler.%1]
    mov [r12 + PyPickler.%1], rax
%endmacro
    PSM_SWAP memo
    PSM_SWAP memo_shift
    PSM_SWAP memo_used
    PSM_SWAP memo_max
    call pk_leave
    mov rbx, r12
    call pk_memo_clear
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.delete:
    call pk_no_delete
    jmp .fail
.bad_type:
    lea rdi, [rel exc_TypeError_type]
    mov rdx, rax
    mov rdx, [rbp - PSM_SRC]
    CSTRING rsi, "'memo' attribute must be a PicklerMemoProxy object or dict, not %T"
    call exc_format
    jmp .fail
.bad_value:
    SET_EXC exc_TypeError_type, "'memo' values must be 2-item tuples"
.fail_value:
    mov rdi, [rbp - PSM_VAL]
    DECREF_V rdi, rcx
.fail_memo:
    lea rbx, [rbp - PSM_NEW]
    call pk_memo_clear
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_set_memo

;; pk_as_number(rdi = Value) -> rax = it, as PyLong_AsSsize_t; rdx = 0
;; Fails: rdx = -1
DEF_FUNC pk_as_number, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call pk_is_int
    test eax, eax
    jz .not_int
    mov rdi, rbx
    call int_fits_i64
    test eax, eax
    jz .too_large
    mov rdi, rbx
    call int_to_i64
    xor edx, edx
    pop rbx
    leave
    ret
.not_int:
    SET_EXC exc_TypeError_type, "an integer is required"
    jmp .fail
.too_large:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C ssize_t"
.fail:
    mov rdx, -1
    pop rbx
    leave
    ret
END_FUNC pk_as_number

;; pk_is_int(rdi = Value) -> eax = whether it is an int, a bool included
DEF_FUNC pk_is_int
    V_IS_INT rdi, rax
    jae .yes
    xor eax, eax
    V_TEST_PTR rdi, rcx
    ja .done
    mov rdi, [rdi + PyObject.ob_type]
    lea rsi, [rel int_type]
    call type_is_subtype
.done:
    leave
    ret
.yes:
    mov eax, 1
    leave
    ret
END_FUNC pk_is_int

;; ############################################################################
;;                       THE UNPICKLER
;; ############################################################################

;; ul_traverse(rdi = an Unpickler, r14 = visit callback) -> nothing
DEF_FUNC_LOCAL ul_traverse, 0   ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, UP_REFS
.ref:
    mov rdi, [rbx + PyUnpickler.refs + r12*8 - 8]
    VISIT_V rdi, rax
    dec r12d
    jnz .ref
    mov r12, [rbx + PyUnpickler.sp]
.value:
    dec r12
    js .stacked
    mov rax, [rbx + PyUnpickler.stack]
    mov rdi, [rax + r12*8]
    VISIT_V rdi, rax
    jmp .value
.stacked:
    mov r12, [rbx + PyUnpickler.memo_cap]
.memo:
    dec r12
    js .visited
    mov rax, [rbx + PyUnpickler.memo]
    mov rdi, [rax + r12*8]
    VISIT_V rdi, rax
    jmp .memo
.visited:
    mov rdi, rbx
    mov esi, PyUnpickler_size
    call gc_visit_subclass
    pop r12
    pop rbx
    leave
    ret
END_FUNC ul_traverse

;; ul_memo_clear(rbx = the unpickler) -> nothing; the memo is empty
DEF_FUNC_LOCAL ul_memo_clear, 8 ; + 3 pushes = 32, 16-aligned
    push r12
    push r13
    push r14
    xor eax, eax
    xor r12d, r12d
    xchg r12, [rbx + PyUnpickler.memo]
    xor r13d, r13d
    xchg r13, [rbx + PyUnpickler.memo_cap]
    mov [rbx + PyUnpickler.memo_len], rax
    mov r14, r12
    test r12, r12
    jz .done
.entry:
    dec r13
    js .free
    mov rdi, [r12]
    add r12, 8
    XDECREF_V rdi, rcx
    jmp .entry
.free:
    mov rdi, r14
    call ap_free
.done:
    pop r14
    pop r13
    pop r12
    leave
    ret
END_FUNC ul_memo_clear

;; ul_clear(rdi = an Unpickler) -> nothing
DEF_FUNC_LOCAL ul_clear, 0      ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    xor r12d, r12d
    mov [rbx + PyUnpickler.pers_self], r12
.ref:
    xor edi, edi
    xchg rdi, [rbx + PyUnpickler.refs + r12*8]
    XDECREF_V rdi, rcx
    inc r12d
    cmp r12d, UP_REFS
    jb .ref
    xor edi, edi
    mov [rbx + PyUnpickler.nmarks], rdi
    mov [rbx + PyUnpickler.mark_set], edi
    mov [rbx + PyUnpickler.fence], rdi
    mov [rbx + PyUnpickler.in], rdi
    mov [rbx + PyUnpickler.in_len], rdi
    mov [rbx + PyUnpickler.in_pos], rdi
    mov [rbx + PyUnpickler.prefetched], rdi
    call ul_clear_to
    call ul_memo_clear
    lea rdi, [rbx + PyUnpickler.view]
    call PyBuffer_Release
%macro UL_FREE 2                ; %1 = the block, %2 = its capacity
    mov qword [rbx + PyUnpickler.%2], 0
    xor edi, edi
    xchg rdi, [rbx + PyUnpickler.%1]
    test rdi, rdi
    jz %%none
    call ap_free
%%none:
%endmacro
    UL_FREE stack, cap
    UL_FREE marks, marks_cap
    UL_FREE line, line_cap
    pop r12
    pop rbx
    leave
    ret
END_FUNC ul_clear

; The four keyword options of every load, in the order of the specs.
ULO_FIX       equ 0
ULO_ENCODING  equ 8
ULO_ERRORS    equ 16
ULO_BUFFERS   equ 24

;; ============================================================================
;; ul_check_options(rdi = the four options, each 0 when not given, rsi = the
;;                  function they are for, a C string) -> rax = 0; ULO_FIX is
;;                  0 or 1
;; Fails: -1
;; ============================================================================
ULC_OPTS  equ 8
ULC_NAME  equ 16
ULC_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ul_check_options, ULC_FRAME
    mov [rbp - ULC_OPTS], rdi
    mov [rbp - ULC_NAME], rsi
    mov rdi, [rdi + ULO_FIX]
    call pk_truth
    ERR_M1 .fail
    mov rcx, [rbp - ULC_OPTS]
    mov [rcx + ULO_FIX], rax
%macro ULC_STR 2                ; %1 = which, %2 = its name
    mov r8, [rcx + %1]
    test r8, r8
    jz %%ok
    CSTRING r9, %2
    V_TEST_PTR r8, rax
    ja .not_str
    mov rax, [r8 + PyObject.ob_type]
    REQUIRE_STR_TYPE rax, rdx, .not_str
    mov rdx, [r8 + PyStrObject.ob_size]
%%scan:
    dec rdx
    js %%ok
    cmp byte [r8 + PyStrObject.data + rdx], 0
    je .has_nul
    jmp %%scan
%%ok:
%endmacro
    ULC_STR ULO_ENCODING, "encoding"
    ULC_STR ULO_ERRORS, "errors"
    xor eax, eax
    leave
    ret
.not_str:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "%s() argument '%s' must be str, not %T"
    mov rdx, [rbp - ULC_NAME]
    mov rcx, r9
    ; None is named, and not its type.
    IS_NONE r8
    jne .raise
    CSTRING rsi, "%s() argument '%s' must be str, not None"
.raise:
    call exc_format
    jmp .fail
.has_nul:
    SET_EXC exc_ValueError_type, "embedded null character"
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ul_check_options

;; ============================================================================
;; ul_set_file(rbx = the unpickler, rdi = a file) -> rax = 0
;; Fails: -1
;; ============================================================================
USF_FILE  equ 8
USF_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL ul_set_file, USF_FRAME
    push r12
    mov [rbp - USF_FILE], rdi
    xor r12d, r12d
.method:
    lea rax, [rel ul_file_methods]
    movzx ecx, byte [rax + r12*2]
    lea rax, [rel pk_names]
    mov rsi, [rax + rcx*8]
    mov rdi, [rbp - USF_FILE]
    call obj_getattr_opt
    ERR_PENDING .fail
    lea rdx, [rel ul_file_methods]
    movzx ecx, byte [rdx + r12*2 + 1]
    xchg rax, [rbx + PyUnpickler.refs + rcx*8]
    XDECREF_V rax, rcx
    inc r12d
    cmp r12d, 4
    jb .method
    cmp qword [rbx + PyUnpickler.read], 0
    je .refuse
    cmp qword [rbx + PyUnpickler.readline], 0
    je .refuse
    xor eax, eax
    pop r12
    leave
    ret
.refuse:
    SET_EXC exc_TypeError_type, "file must have 'read' and 'readline' attributes"
.fail:
    ; An unpickler without read() is one that was not initialized.
    xor r12d, r12d
.forget:
    xor eax, eax
    xchg rax, [rbx + PyUnpickler.refs + r12*8]
    XDECREF_V rax, rcx
    inc r12d
    cmp r12d, 4
    jb .forget
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_set_file

;; ul_set_options(rbx = the unpickler, rdi = the four options, checked)
;;   -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_set_options, 8        ; + 1 push = 16, 16-aligned
    push r12
    mov r12, rdi
    mov rax, [r12 + ULO_FIX]
    mov [rbx + PyUnpickler.fix_imports], eax
%macro USO_STR 2
    mov rax, [r12 + %1]
    test rax, rax
    jz %%none
    INCREF rax
%%none:
    xchg rax, [rbx + PyUnpickler.%2]
    XDECREF_V rax, rcx
%endmacro
    USO_STR ULO_ENCODING, encoding
    USO_STR ULO_ERRORS, errors
    mov rdi, [r12 + ULO_BUFFERS]
    xor eax, eax
    test rdi, rdi
    jz .buffers
    IS_NONE rdi
    je .buffers
    call get_iterator
    ERR_NULL .fail
.buffers:
    xchg rax, [rbx + PyUnpickler.buffers]
    XDECREF_V rax, rcx
    xor eax, eax
    pop r12
    leave
    ret
.fail:
    mov rax, -1
    pop r12
    leave
    ret
END_FUNC ul_set_options

;; ============================================================================
;; ul_method_init(args = (self, file, *, fix_imports, encoding, errors,
;;                buffers), nargs) -> rax = None
;; Fails: 0
;; ============================================================================
UMI_SLOTS equ 40                ; the file and the four options
UMI_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ul_method_init, UMI_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel pk_spec_unpickler]
    lea rcx, [rbp - UMI_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    lea rdi, [rbp - UMI_SLOTS + 8]
    CSTRING rsi, "Unpickler"
    call ul_check_options
    ERR_M1 .fail
    call pk_enter
    ERR_M1 .fail
    cmp qword [rbx + PyUnpickler.read], 0
    je .fresh
    mov rdi, rbx
    call ul_clear
.fresh:
    mov rdi, [rbp - UMI_SLOTS]
    call ul_set_file
    ERR_M1 .fail_leave
    lea rdi, [rbp - UMI_SLOTS + 8]
    call ul_set_options
    ERR_M1 .fail_leave
    mov dword [rbx + PyUnpickler.proto], 0
    IS_OBJ_TYPE rbx, unpickler_type
    je .ok                      ; the type itself has no persistent_load
    mov rdi, [rel PKN(persistent_load)]
    lea rsi, [rbx + PyUnpickler.pers_func]
    lea rdx, [rbx + PyUnpickler.pers_self]
    call pk_method_ref
    ERR_M1 .fail_leave
.ok:
    call pk_leave
    LOAD_NONE rax
    pop rbx
    leave
    ret
.fail_leave:
    call pk_leave
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ul_method_init

;; ul_method_load(args = (self,), nargs) -> rax = the object
;; Fails: 0
DEF_FUNC_LOCAL ul_method_load, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    xor eax, eax
    xchg rax, [gs:ThreadState.kw_names_pending]
    cmp rsi, 1
    jne .arity
    call pk_enter
    ERR_M1 .fail
    cmp qword [rbx + PyUnpickler.read], 0
    je .not_init
    call ul_load                ; err: 0 is the answer then
    call pk_leave
    pop rbx
    leave
    ret
.arity:
    SET_EXC exc_TypeError_type, "load() takes no arguments"
    jmp .fail
.not_init:
    mov rdi, [rel unpickling_err_type]
    CSTRING rsi, "Unpickler.__init__() was not called by %T.__init__()"
    mov rdx, rbx
    call exc_format
    call pk_leave
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ul_method_load

;; ul_method_find_class(args = (self, module_name, global_name), nargs)
;;   -> rax = the object
;; Fails: 0
UMC_SLOTS equ 16
UMC_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ul_method_find_class, UMC_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel pk_spec_find_class]
    lea rcx, [rbp - UMC_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - UMC_SLOTS]
    mov rsi, [rbp - UMC_SLOTS + 8]
    call ul_find_class          ; err: 0 is the answer then
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ul_method_find_class

;; ul_method_sizeof(args = (self,), nargs) -> rax = how many bytes it is
DEF_FUNC_LOCAL ul_method_sizeof
    mov rdx, [rdi]
    mov rax, [rdx + PyObject.ob_type]
    mov rcx, [rdx + PyUnpickler.memo_cap]
    add rcx, [rdx + PyUnpickler.marks_cap]
    shl rcx, 3
    add rcx, [rdx + PyUnpickler.line_cap]
    add rcx, [rax + PyTypeObject.tp_basicsize]
    mov rdi, rcx
    leave
    jmp val_from_i64
END_FUNC ul_method_sizeof

;; ul_get_persistent_load(rdi = an Unpickler) -> rax = Value, owned
;; Fails: 0
DEF_FUNC_LOCAL ul_get_persistent_load
    mov rsi, [rdi + PyUnpickler.pers_self]
    mov rdi, [rdi + PyUnpickler.pers_func]
    mov rdx, [rel PKN(persistent_load)]
    leave
    jmp pk_method_ref_get
END_FUNC ul_get_persistent_load

;; ul_set_persistent_load(rdi = an Unpickler, rsi = a Value or 0) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ul_set_persistent_load
    mov rax, rdi
    mov rdi, rsi
    lea rsi, [rax + PyUnpickler.pers_func]
    lea rdx, [rax + PyUnpickler.pers_self]
    CSTRING rcx, "persistent_load must be a callable taking one argument"
    leave
    jmp pk_method_ref_set
END_FUNC ul_set_persistent_load

;; ul_get_memo(rdi = an Unpickler) -> rax = a proxy, owned
DEF_FUNC_LOCAL ul_get_memo
    lea rsi, [rel ul_proxy_type]
    leave
    jmp pk_proxy_new
END_FUNC ul_get_memo

;; ul_proxy_method_clear(args = (self,), nargs) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL ul_proxy_method_clear, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rax, [rdi]
    mov rbx, [rax + PkProxy.owner]
    call pk_enter
    ERR_M1 .fail
    call ul_memo_clear
    call pk_leave
    LOAD_NONE rax
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ul_proxy_method_clear

;; ul_proxy_method_copy(args = (self,), nargs) -> rax = {number: obj}
;; Fails: 0
UPC_DICT  equ 8
UPC_I     equ 16
UPC_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ul_proxy_method_copy, UPC_FRAME
    push rbx
    mov rax, [rdi]
    mov rbx, [rax + PkProxy.owner]
    call pk_enter
    ERR_M1 .fail
    call dict_new
    mov [rbp - UPC_DICT], rax
    mov qword [rbp - UPC_I], 0
.entry:
    mov rdi, [rbp - UPC_I]
    cmp rdi, [rbx + PyUnpickler.memo_cap]
    jae .done
    inc qword [rbp - UPC_I]
    mov rax, [rbx + PyUnpickler.memo]
    cmp qword [rax + rdi*8], 0
    je .entry
    call val_from_i64           ; an immediate
    mov rsi, rax
    mov rcx, [rbp - UPC_I]
    mov rax, [rbx + PyUnpickler.memo]
    mov rdx, [rax + rcx*8 - 8]
    mov rdi, [rbp - UPC_DICT]
    call dict_set               ; err: an int key
    jmp .entry
.done:
    call pk_leave
    mov rax, [rbp - UPC_DICT]
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ul_proxy_method_copy

;; ul_proxy_method_reduce(args = (self,), nargs) -> rax = (dict, (contents,))
;; Fails: 0
DEF_FUNC_LOCAL ul_proxy_method_reduce
    call ul_proxy_method_copy   ; err: passed on
    mov rdi, rax
    leave
    jmp pk_proxy_reduce
END_FUNC ul_proxy_method_reduce

;; ============================================================================
;; ul_set_memo(rdi = an Unpickler, rsi = a proxy, a dict as copy() gives, or 0)
;;   -> rax = 0
;; Fails: -1
;; Built as pk_set_memo builds its own.
;; ============================================================================
USM_SELF  equ 8
USM_SRC   equ 16
USM_I     equ 24
USM_VAL   equ 32
USM_KEY   equ 40
USM_NEW   equ 48 + PyUnpickler_size
USM_FRAME equ ((USM_NEW + 15) / 16) * 16        ; + 2 pushes, 16-aligned
DEF_FUNC_LOCAL ul_set_memo, USM_FRAME
    push rbx
    push r12
    mov [rbp - USM_SELF], rdi
    mov [rbp - USM_SRC], rsi
    test rsi, rsi
    jz .delete
    lea rdi, [rbp - USM_NEW]
    mov ecx, PyUnpickler_size / 8
    xor eax, eax
    rep stosq
    mov [rbp - USM_I], rax
    V_TEST_PTR rsi, rcx
    ja .bad_type
    IS_OBJ_TYPE rsi, ul_proxy_type
    je .proxy
    mov rax, [rsi + PyObject.ob_type]
    REQUIRE_DICT_TYPE rax, rcx, .bad_type

    lea rbx, [rbp - USM_NEW]
.item:
    mov rdi, [rbp - USM_SRC]
    mov rsi, [rbp - USM_I]
    call pk_dict_next
    mov [rbp - USM_I], rcx
    test rax, rax
    jz .swap
    mov [rbp - USM_VAL], rdx
    mov [rbp - USM_KEY], rax
    mov rdi, rax
    call pk_is_int
    test eax, eax
    jz .bad_key
    mov rdi, [rbp - USM_KEY]
    call pk_as_number           ; err: rdx says
    test rdx, rdx
    js .fail_item
    test rax, rax
    js .negative
    mov rdi, rax
    mov rsi, [rbp - USM_VAL]
    call ul_memo_put
    ERR_M1 .fail_item
    mov rdi, [rbp - USM_KEY]
    DECREF_V rdi, rcx
    mov rdi, [rbp - USM_VAL]
    DECREF_V rdi, rcx
    jmp .item

.proxy:
    mov rbx, [rsi + PkProxy.owner]
    mov r12, rbx
    call pk_enter
    ERR_M1 .fail
    mov rcx, [r12 + PyUnpickler.memo_cap]
    mov [rbp - USM_I], rcx
    mov r12, [r12 + PyUnpickler.memo]
    lea rbx, [rbp - USM_NEW]
.entry:
    dec qword [rbp - USM_I]
    js .copied
    mov rdi, [rbp - USM_I]
    mov rsi, [r12 + rdi*8]
    test rsi, rsi
    jz .entry
    call ul_memo_put            ; err: an index another memo has
    jmp .entry
.copied:
    mov rax, [rbp - USM_SRC]
    mov rbx, [rax + PkProxy.owner]
    call pk_leave

.swap:
    mov rbx, [rbp - USM_SELF]
    call pk_enter
    ERR_M1 .fail_memo
    lea r12, [rbp - USM_NEW]
%macro USM_SWAP 1
    mov rax, [r12 + PyUnpickler.%1]
    xchg rax, [rbx + PyUnpickler.%1]
    mov [r12 + PyUnpickler.%1], rax
%endmacro
    USM_SWAP memo
    USM_SWAP memo_cap
    USM_SWAP memo_len
    call pk_leave
    mov rbx, r12
    call ul_memo_clear
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret

.delete:
    call pk_no_delete
    jmp .fail
.bad_type:
    lea rdi, [rel exc_TypeError_type]
    mov rdx, [rbp - USM_SRC]
    CSTRING rsi, "'memo' attribute must be an UnpicklerMemoProxy object or dict, not %T"
    call exc_format
    jmp .fail
.bad_key:
    SET_EXC exc_TypeError_type, "memo key must be integers"
    jmp .fail_item
.negative:
    SET_EXC exc_ValueError_type, "memo key must be positive integers."
.fail_item:
    mov rdi, [rbp - USM_KEY]
    DECREF_V rdi, rcx
    mov rdi, [rbp - USM_VAL]
    DECREF_V rdi, rcx
.fail_memo:
    lea rbx, [rbp - USM_NEW]
    call ul_memo_clear
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC ul_set_memo

;; ############################################################################
;;                       THE FUNCTIONS
;; ############################################################################

;; pk_fn_dump(args = (obj, file[, protocol], *, fix_imports, buffer_callback),
;;            nargs) -> rax = None
;; Fails: 0
PFD_SLOTS equ 40
PFD_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL pk_fn_dump, PFD_FRAME
    push rbx
    lea rdx, [rel pk_spec_dump]
    lea rcx, [rbp - PFD_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    lea rdi, [rel pickler_type]
    call pk_new
    mov rbx, rax
    lea rdi, [rbp - PFD_SLOTS + 16]
    mov rsi, [rbp - PFD_SLOTS + 8]
    call pk_set_options
    ERR_M1 .fail_pickler
    mov rdi, [rbp - PFD_SLOTS]
    call pk_dump
    ERR_M1 .fail_pickler
    call pk_flush
    ERR_M1 .fail_pickler
    mov rdi, rbx
    call obj_decref
    LOAD_NONE rax
    pop rbx
    leave
    ret
.fail_pickler:
    mov rdi, rbx
    call obj_decref
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_fn_dump

;; pk_fn_dumps(args = (obj[, protocol], *, fix_imports, buffer_callback), nargs)
;;   -> rax = bytes
;; Fails: 0
PFS_SLOTS equ 32
PFS_FRAME equ 40                ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL pk_fn_dumps, PFS_FRAME
    push rbx
    lea rdx, [rel pk_spec_dumps]
    lea rcx, [rbp - PFS_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    lea rdi, [rel pickler_type]
    call pk_new
    mov rbx, rax
    lea rdi, [rbp - PFS_SLOTS + 8]
    xor esi, esi
    call pk_set_options
    ERR_M1 .fail_pickler
    mov rdi, [rbp - PFS_SLOTS]
    call pk_dump
    ERR_M1 .fail_pickler
    call pk_take_bytes
    xchg rbx, rax
    mov rdi, rax
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
.fail_pickler:
    mov rdi, rbx
    call obj_decref
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC pk_fn_dumps

;; ============================================================================
;; ul_fn(rdi = args, rsi = nargs, rdx = the spec, rcx = the function's name,
;;       r8 = ul_set_file or ul_set_input) -> rax = the object
;; Fails: 0
;; ============================================================================
ULN_SLOTS equ 40                ; the source and the four options
ULN_NAME  equ 48
ULN_SET   equ 56
ULN_FRAME equ 56                ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL ul_fn, ULN_FRAME
    push rbx
    mov [rbp - ULN_NAME], rcx
    mov [rbp - ULN_SET], r8
    lea rcx, [rbp - ULN_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    lea rdi, [rbp - ULN_SLOTS + 8]
    mov rsi, [rbp - ULN_NAME]
    call ul_check_options
    ERR_M1 .fail
    lea rdi, [rel unpickler_type]
    call builtin_sub_alloc
    mov rbx, rax
    mov rdi, [rbp - ULN_SLOTS]
    call [rbp - ULN_SET]
    ERR_M1 .fail_unpickler
    lea rdi, [rbp - ULN_SLOTS + 8]
    call ul_set_options
    ERR_M1 .fail_unpickler
    call ul_load                ; err: returned once the unpickler is released
    xchg rbx, rax
    mov rdi, rax
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
.fail_unpickler:
    mov rdi, rbx
    call obj_decref
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ul_fn

;; ul_fn_load(args = (file, *, fix_imports, encoding, errors, buffers), nargs)
;;   -> rax = the object
;; Fails: 0
DEF_FUNC_LOCAL ul_fn_load
    lea rdx, [rel pk_spec_load]
    CSTRING rcx, "load"
    lea r8, [rel ul_set_file]
    leave
    jmp ul_fn
END_FUNC ul_fn_load

;; ul_fn_loads(args = (data, /, *, fix_imports, encoding, errors, buffers),
;;             nargs) -> rax = the object
;; Fails: 0
DEF_FUNC_LOCAL ul_fn_loads
    lea rdx, [rel pk_spec_loads]
    CSTRING rcx, "loads"
    lea r8, [rel ul_set_input]
    leave
    jmp ul_fn
END_FUNC ul_fn_loads

;; ############################################################################
;;                       THE MODULE
;; ############################################################################

;; ============================================================================
;; pk_state_init(rdi = int64[PKS_COUNT] *state) -> rax = 0
;; Populates state with what copyreg, _compat_pickle, codecs and functools give
;; in the current interpreter.
;; Fails: -1
;; ============================================================================
PSI_NAME  equ 8
PSI_OBJ   equ 16
PSI_STATE equ 24
PSI_FRAME equ 32                ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL pk_state_init, PSI_FRAME
    push rbx
    push r12
    mov [rbp - PSI_STATE], rdi
    xor ebx, ebx
.row:
    imul r12, rbx, 24
    lea rax, [rel pk_state_rows]
    add r12, rax
    mov rdi, [r12]
    call str_intern_cstr
    mov [rbp - PSI_NAME], rax
    mov rdi, rax
    call pk_import              ; err: seen once the name is released
    mov rdi, [rbp - PSI_NAME]
    mov [rbp - PSI_OBJ], rax
    call obj_decref
    cmp qword [rbp - PSI_OBJ], 0
    je .fail
    mov rdi, [r12 + 8]
    call str_intern_cstr
    mov [rbp - PSI_NAME], rax
    mov rdi, [rbp - PSI_OBJ]
    mov rsi, rax
    call pk_getattr             ; err: seen once the module is released
    mov rdi, [rbp - PSI_OBJ]
    mov [rbp - PSI_OBJ], rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - PSI_NAME]
    call obj_decref
    mov rax, [rbp - PSI_OBJ]
    test rax, rax
    jz .fail
    cmp qword [r12 + 16], 0
    je .store
    V_TEST_PTR rax, rcx
    ja .bad
    IS_OBJ_TYPE rax, dict_type
    jne .bad
.store:
    mov rcx, [rbp - PSI_STATE]
    xchg rax, [rcx + rbx*8]
    XDECREF_V rax, rcx
    inc ebx
    cmp ebx, PKS_COUNT
    jb .row
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.bad:
    lea rdi, [rel exc_RuntimeError_type]
    CSTRING rsi, "%s.%s should be a dict, not %T"
    mov rdx, [r12]
    mov rcx, [r12 + 8]
    mov r8, rax
    call exc_format
    mov rdi, [rbp - PSI_OBJ]
    DECREF_V rdi, rcx
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_state_init

;; ============================================================================
;; pk_ensure_state() -> rax = 0 on success, -1 on failure
;; Lazily allocates and populates InterpState.pk_state for the current
;; interpreter so copyreg/codecs/functools tables stay strictly per-interpreter.
;; Fails: -1
;; ============================================================================
global pk_ensure_state
DEF_FUNC pk_ensure_state, 8     ; + 1 push = 16, 16-aligned
    push rbx
    INTERP_GET rax, pk_state
    test rax, rax
    jnz .ok
    mov edi, PKS_COUNT * 8
    call ap_malloc
    test rax, rax
    jz .oom
    mov rbx, rax
    mov rdi, rax
    xor esi, esi
    mov edx, PKS_COUNT * 8
    extern ap_memset
    call ap_memset
    mov rdi, rbx
    call pk_state_init          ; err: checked via test/js .fail_free
    test rax, rax
    js .fail_free
    ; Publish (handle concurrent init within same interpreter cleanly).
    mov rcx, [gs:ThreadState.interp]
    xor eax, eax
    lock cmpxchg [rcx + InterpState.pk_state], rbx
    jnz .fail_free_ok
.ok:
    xor eax, eax
    pop rbx
    leave
    ret
.fail_free_ok:
    xor ecx, ecx
.drop_dup:
    cmp ecx, PKS_COUNT
    jae .free_dup
    mov rdi, [rbx + rcx*8]
    push rcx
    sub rsp, 8
    XDECREF_V rdi, rdx
    add rsp, 8
    pop rcx
    inc ecx
    jmp .drop_dup
.free_dup:
    mov rdi, rbx
    call ap_free
    xor eax, eax
    pop rbx
    leave
    ret
.fail_free:
    xor ecx, ecx
.drop_err:
    cmp ecx, PKS_COUNT
    jae .free_err
    mov rdi, [rbx + rcx*8]
    push rcx
    sub rsp, 8
    XDECREF_V rdi, rdx
    add rsp, 8
    pop rcx
    inc ecx
    jmp .drop_err
.free_err:
    mov rdi, rbx
    call ap_free
    mov rax, -1
    pop rbx
    leave
    ret
.oom:
    SET_EXC exc_RuntimeError_type, "out of memory initializing pickle state"
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC pk_ensure_state

;; ============================================================================
;; pk_clear_interp() -> void
;; Release the current subinterpreter's InterpState.pk_state array.
;; ============================================================================
global pk_clear_interp
DEF_FUNC pk_clear_interp, 16    ; + 2 pushes = 32, 16-aligned
    push rbx
    push r12
    mov rax, [gs:ThreadState.interp]
    test rax, rax
    jz .done
    xor ebx, ebx
    xchg rbx, [rax + InterpState.pk_state]
    test rbx, rbx
    jz .done
    xor r12d, r12d
.loop:
    cmp r12d, PKS_COUNT
    jae .free
    mov rdi, [rbx + r12*8]
    XDECREF_V rdi, rdx
    inc r12d
    jmp .loop
.free:
    mov rdi, rbx
    call ap_free
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_clear_interp

;; ============================================================================
;; pk_make_exc(rdi = a name, rsi = the base) -> rax = the exception class
;; ============================================================================
PME_BASES equ 8
PME_NAME  equ 16
PME_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL pk_make_exc, PME_FRAME
    push rbx
    push r12
    mov r12, rsi
    call str_from_cstr_heap
    mov [rbp - PME_NAME], rax
    mov edi, 1
    call tuple_new
    mov [rbp - PME_BASES], rax
    mov rax, [rax + PyTupleObject.ob_item]
    INCREF r12
    mov [rax], r12
    call dict_new
    mov rbx, rax
    lea rdi, [rel pk_n_dunder_module]
    lea rsi, [rel pk_n_module]
    mov rdx, rbx
    call core_publish_str
    mov rdi, [rbp - PME_NAME]
    mov rsi, [rbp - PME_BASES]
    mov rdx, rbx                ; which the type keeps
    call type_from_parts        ; err: a plain subclass of an exception
    mov rbx, rax
    mov rdi, [rbp - PME_NAME]
    call obj_decref
    mov rdi, [rbp - PME_BASES]
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC pk_make_exc

%macro PK_GETSET 3              ; %1 = name, %2 = getter, %3 = setter
    mov rdi, rbx
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    lea rcx, [rel %3]
    call dict_add_getset
%endmacro

%macro PK_MEMBER 4              ; %1 = name, %2 = field, %3 = kind, %4 = type
    mov rdi, rbx
    lea rsi, [rel %1]
    mov edx, %2
    lea rcx, [rel %4]
    mov r8d, %3
    call dict_add_member
%endmacro

;; PK_TYPE type -- the type gets the dict in rbx
%macro PK_TYPE 1
    lea rdi, [rel pk_n_dunder_module]
    lea rsi, [rel pk_n_module]
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel %1]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
%endmacro

;; pk_types_init() -> nothing; the names, the exceptions and the types
;;
;; They last as long as the process: a module object dropped and imported
;; again finds the same ones.
DEF_FUNC_LOCAL pk_types_init, 8 ; + 1 push = 16, 16-aligned
    push rbx
    cmp qword [rel pickle_err_type], 0
    jne .done
    xor ebx, ebx
.name:
    lea rax, [rel pk_name_cstrs]
    mov rdi, [rax + rbx*8]
    call str_intern_cstr
    lea rcx, [rel pk_names]
    mov [rcx + rbx*8], rax
    inc ebx
    cmp ebx, PKN_COUNT
    jb .name
    call picklebuf_init_type
    lea rdi, [rel pk_n_PickleError]
    lea rsi, [rel exc_Exception_type]
    call pk_make_exc
    mov [rel pickle_err_type], rax
    lea rdi, [rel pk_n_PicklingError]
    mov rsi, rax
    call pk_make_exc
    mov [rel pickling_err_type], rax
    lea rdi, [rel pk_n_UnpicklingError]
    mov rsi, [rel pickle_err_type]
    call pk_make_exc
    mov [rel unpickling_err_type], rax

    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel pk_method_new]
    call dict_add_new
    ADD_FN_NK pk_n_init, pk_method_init, 1, -1
    ADD_FN_NK pk_n_dump, pk_method_dump, 1, -1
    ADD_FN_N pk_n_clear_memo, pk_method_clear_memo, 1, 1
    ADD_FN_N pk_n_sizeof, pk_method_sizeof, 1, 1
    PK_MEMBER pk_n_bin, PyPickler.bin, MD_INT, pickler_type
    PK_MEMBER pk_n_fast, PyPickler.fast, MD_INT, pickler_type
    PK_MEMBER pk_n_dispatch_table, PyPickler.dispatch_table, MD_OBJECT_EX, pickler_type
    PK_GETSET pk_n_memo, pk_get_memo, pk_set_memo
    PK_GETSET pk_n_persistent_id, pk_get_persistent_id, pk_set_persistent_id
    PK_TYPE pickler_type

    call dict_new
    mov rbx, rax
    mov rdi, rbx
    lea rsi, [rel ul_method_new]
    call dict_add_new
    ADD_FN_NK pk_n_init, ul_method_init, 1, -1
    ADD_FN_NK pk_n_load, ul_method_load, 1, -1
    ADD_FN_NK pk_n_find_class, ul_method_find_class, 1, -1
    ADD_FN_N pk_n_sizeof, ul_method_sizeof, 1, 1
    PK_GETSET pk_n_memo, ul_get_memo, ul_set_memo
    PK_GETSET pk_n_persistent_load, ul_get_persistent_load, ul_set_persistent_load
    PK_TYPE unpickler_type

    call dict_new
    mov rbx, rax
    ADD_FN_N pk_n_clear, pk_proxy_method_clear, 1, 1
    ADD_FN_N pk_n_copy, pk_proxy_method_copy, 1, 1
    ADD_FN_N pk_n_reduce, pk_proxy_method_reduce, 1, 1
    lea rdi, [rel pk_n_hash]
    LOAD_NONE rsi
    mov rdx, rbx
    call core_publish
    PK_TYPE pk_proxy_type

    call dict_new
    mov rbx, rax
    ADD_FN_N pk_n_clear, ul_proxy_method_clear, 1, 1
    ADD_FN_N pk_n_copy, ul_proxy_method_copy, 1, 1
    ADD_FN_N pk_n_reduce, ul_proxy_method_reduce, 1, 1
    lea rdi, [rel pk_n_hash]
    LOAD_NONE rsi
    mov rdx, rbx
    call core_publish
    PK_TYPE ul_proxy_type
.done:
    pop rbx
    leave
    ret
END_FUNC pk_types_init

;; pk_method_new(args = (cls, ...), nargs) -> rax = an empty Pickler
;; Fails: 0
DEF_FUNC_LOCAL pk_method_new
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel pickler_type]
    extern new_check_class
    call new_check_class
    ERR_NULL .fail
    mov rdi, rax
    leave
    jmp pk_new
.fail:
    RET_NULL
    leave
    ret
END_FUNC pk_method_new

;; ul_method_new(args = (cls, ...), nargs) -> rax = an empty Unpickler
;; Fails: 0
DEF_FUNC_LOCAL ul_method_new
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel unpickler_type]
    call new_check_class
    ERR_NULL .fail
    mov rdi, rax
    leave
    jmp builtin_sub_alloc
.fail:
    RET_NULL
    leave
    ret
END_FUNC ul_method_new

;; ============================================================================
;; pickle_module_create() -> rax = the module
;; Fails: 0
;; ============================================================================
PMC_MOD   equ 8
PMC_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC pickle_module_create, PMC_FRAME
    push rbx
    push r12
    call pk_types_init
    call dict_new
    mov r12, rax
    xor ebx, ebx
.object:
    lea rax, [rel pk_objects]
    mov rdi, rbx
    shl rdi, 4
    add rax, rdi
    mov rdi, [rax]
    mov rsi, [rax + 8]
    cmp ebx, PK_STATIC_OBJECTS
    jb .publish
    mov rsi, [rsi]              ; a class made at run time
.publish:
    mov rdx, r12
    call core_publish
    inc ebx
    cmp ebx, PK_OBJECTS
    jb .object

    lea rdi, [rel pk_n_module]
    call str_from_cstr_heap
    mov rbx, rax
%macro PK_FN 2                  ; %1 = name, %2 = function
    mov rdi, r12
    lea rsi, [rel %1]
    lea rdx, [rel %2]
    mov rcx, rbx
    mov r8, -1
    mov r9, -1
    call ba_add_fn
%endmacro
    PK_FN pk_n_dump, pk_fn_dump
    PK_FN pk_n_dumps, pk_fn_dumps
    PK_FN pk_n_load, ul_fn_load
    PK_FN pk_n_loads, ul_fn_loads
    mov rdi, rbx
    mov rsi, r12
    call module_new
    mov [rbp - PMC_MOD], rax
    mov rdi, rbx
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, [rbp - PMC_MOD]
    pop r12
    pop rbx
    leave
    ret
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC pickle_module_create

section .bss
alignb 8
global pk_names
global pickling_err_type
global unpickling_err_type
pk_names:            resq PKN_COUNT
pickle_err_type:     resq 1
pickling_err_type:   resq 1
unpickling_err_type: resq 1

section .rodata
align 8
pk_name_cstrs:
    dq pk_n_write
    dq pk_n_read
    dq pk_n_readinto
    dq pk_n_readline
    dq pk_n_peek
    dq pk_n_persistent_id
    dq pk_n_persistent_load
    dq pk_n_reducer_override
    dq pk_n_dispatch_table
    dq pk_n_dunder_module
    dq pk_n_qualname
    dq pk_n_name
    dq pk_n_main
    dq pk_n_class
    dq pk_n_new
    dq pk_n_newobj
    dq pk_n_newobj_ex
    dq pk_n_reduce
    dq pk_n_reduce_ex
    dq pk_n_items
    dq pk_n_append
    dq pk_n_extend
    dq pk_n_add
    dq pk_n_setstate
    dq pk_n_dict
    dq pk_n_find_class
    dq pk_n_latin1
    dq pk_n_dot
    dq pk_n_getinitargs
%if ($ - pk_name_cstrs) / 8 != PKN_COUNT
  %error pk_name_cstrs and the PKN_ indices differ in length
%endif

; A module, an attribute, and whether it has to be a dict; as the PKS_ indices.
pk_state_rows:
    dq pk_n_copyreg, pk_n_dispatch_table, 1
    dq pk_n_copyreg, pk_n_extension_registry, 1
    dq pk_n_copyreg, pk_n_inverted_registry, 1
    dq pk_n_copyreg, pk_n_extension_cache, 1
    dq pk_n_compat, pk_n_NAME_MAPPING, 1
    dq pk_n_compat, pk_n_IMPORT_MAPPING, 1
    dq pk_n_compat, pk_n_REVERSE_NAME_MAPPING, 1
    dq pk_n_compat, pk_n_REVERSE_IMPORT_MAPPING, 1
    dq pk_n_codecs, pk_n_encode, 0
    dq pk_n_builtins, pk_n_getattr, 0
    dq pk_n_functools, pk_n_partial, 0
%if ($ - pk_state_rows) / 24 != PKS_COUNT
  %error pk_state_rows and the PKS_ indices differ in length
%endif

PK_STATIC_OBJECTS equ 3
PK_OBJECTS        equ 6
pk_objects:
    dq pk_n_PickleBuffer, picklebuf_type
    dq pk_n_Pickler, pickler_type
    dq pk_n_Unpickler, unpickler_type
    dq pk_n_PickleError, pickle_err_type
    dq pk_n_PicklingError, pickling_err_type
    dq pk_n_UnpicklingError, unpickling_err_type

; What ul_set_file asks the file for, in CPython's order: a PKN_ index, and
; which of the unpickler's references it goes to.
ul_file_methods:
    db PKN_peek, (PyUnpickler.peek - PyUnpickler.refs) / 8
    db PKN_readinto, (PyUnpickler.readinto - PyUnpickler.refs) / 8
    db PKN_read, (PyUnpickler.read - PyUnpickler.refs) / 8
    db PKN_readline, (PyUnpickler.readline - PyUnpickler.refs) / 8
%if (PyUnpickler.peek - PyUnpickler.refs) / 8 != 3
  %error ul_set_file forgets the first four references
%endif

CLINIC_SPEC pk_spec_pickler, "Pickler", 0, 1, 4, 4, "file", "protocol", "fix_imports", "buffer_callback"
CLINIC_SPEC pk_spec_unpickler, "Unpickler", 0, 1, 1, 1, "file", "fix_imports", "encoding", "errors", "buffers"
CLINIC_SPEC pk_spec_dump, "dump", 0, 2, 3, 3, "obj", "file", "protocol", "fix_imports", "buffer_callback"
CLINIC_SPEC pk_spec_dumps, "dumps", 0, 1, 2, 2, "obj", "protocol", "fix_imports", "buffer_callback"
CLINIC_SPEC pk_spec_load, "load", 0, 1, 1, 1, "file", "fix_imports", "encoding", "errors", "buffers"
CLINIC_SPEC pk_spec_loads, "loads", 1, 1, 1, 1, "fix_imports", "encoding", "errors", "buffers"
CLINIC_SPEC pk_spec_method_dump, "dump", 1, 1, 1, 1
CLINIC_SPEC pk_spec_find_class, "find_class", 2, 2, 2, 2

pk_tp_pickler:     db "_pickle.Pickler", 0
pk_tp_unpickler:   db "_pickle.Unpickler", 0
pk_tp_pk_proxy:    db "_pickle.PicklerMemoProxy", 0
pk_tp_ul_proxy:    db "_pickle.UnpicklerMemoProxy", 0

pk_n_module:            db "_pickle", 0
pk_n_copyreg:           db "copyreg", 0
pk_n_compat:            db "_compat_pickle", 0
pk_n_codecs:            db "codecs", 0
pk_n_builtins:          db "builtins", 0
pk_n_functools:         db "functools", 0
pk_n_extension_registry: db "_extension_registry", 0
pk_n_inverted_registry: db "_inverted_registry", 0
pk_n_extension_cache:   db "_extension_cache", 0
pk_n_NAME_MAPPING:      db "NAME_MAPPING", 0
pk_n_IMPORT_MAPPING:    db "IMPORT_MAPPING", 0
pk_n_REVERSE_NAME_MAPPING:   db "REVERSE_NAME_MAPPING", 0
pk_n_REVERSE_IMPORT_MAPPING: db "REVERSE_IMPORT_MAPPING", 0
pk_n_encode:            db "encode", 0
pk_n_getattr:           db "getattr", 0
pk_n_partial:           db "partial", 0
pk_n_PickleBuffer:      db "PickleBuffer", 0
pk_n_PickleError:       db "PickleError", 0
pk_n_PicklingError:     db "PicklingError", 0
pk_n_UnpicklingError:   db "UnpicklingError", 0
pk_n_Pickler:           db "Pickler", 0
pk_n_Unpickler:         db "Unpickler", 0
pk_n_init:              db "__init__", 0
pk_n_hash:              db "__hash__", 0
pk_n_sizeof:            db "__sizeof__", 0
pk_n_dump:              db "dump", 0
pk_n_dumps:             db "dumps", 0
pk_n_load:              db "load", 0
pk_n_loads:             db "loads", 0
pk_n_clear_memo:        db "clear_memo", 0
pk_n_memo:              db "memo", 0
pk_n_bin:               db "bin", 0
pk_n_fast:              db "fast", 0
pk_n_clear:             db "clear", 0
pk_n_copy:              db "copy", 0
pk_n_write:             db "write", 0
pk_n_read:              db "read", 0
pk_n_readinto:          db "readinto", 0
pk_n_readline:          db "readline", 0
pk_n_peek:              db "peek", 0
pk_n_persistent_id:     db "persistent_id", 0
pk_n_persistent_load:   db "persistent_load", 0
pk_n_reducer_override:  db "reducer_override", 0
pk_n_dispatch_table:    db "dispatch_table", 0
pk_n_dunder_module:     db "__module__", 0
pk_n_qualname:          db "__qualname__", 0
pk_n_name:              db "__name__", 0
pk_n_main:              db "__main__", 0
pk_n_class:             db "__class__", 0
pk_n_new:               db "__new__", 0
pk_n_newobj:            db "__newobj__", 0
pk_n_newobj_ex:         db "__newobj_ex__", 0
pk_n_reduce:            db "__reduce__", 0
pk_n_reduce_ex:         db "__reduce_ex__", 0
pk_n_items:             db "items", 0
pk_n_append:            db "append", 0
pk_n_extend:            db "extend", 0
pk_n_add:               db "add", 0
pk_n_setstate:          db "__setstate__", 0
pk_n_dict:              db "__dict__", 0
pk_n_find_class:        db "find_class", 0
pk_n_latin1:            db "latin1", 0
pk_n_dot:               db ".", 0
pk_n_getinitargs:       db "__getinitargs__", 0

section .data
;; PK_TYPE_OBJECT label, name, size, hash, new, traverse, clear
%macro PK_TYPE_OBJECT 7
align 8
global %1
%1:
    dq 0x00000000FFFFFFFF                  ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                   ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                           ; ob_type
    dq %2                                  ; tp_name
    dq %3                                  ; tp_basicsize
    dq pk_dealloc                          ; tp_dealloc
    dq 0                                   ; tp_repr
    dq 0                                   ; tp_str
    dq %4                                  ; tp_hash
    dq 0                                   ; tp_call
    dq 0                                   ; tp_getattr
    dq instance_setattr                    ; tp_setattr
    dq 0                                   ; tp_richcompare
    dq 0                                   ; tp_iter
    dq 0                                   ; tp_iternext
    dq 0                                   ; tp_init
    dq %5                                  ; tp_new
    dq 0                                   ; tp_as_number
    dq 0                                   ; tp_as_sequence
    dq 0                                   ; tp_as_mapping
    dq 0                                   ; tp_base
    dq 0                                   ; tp_dict
    dq 0                                   ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                                   ; tp_bases
    dq %6                                  ; tp_traverse
    dq %7                                  ; tp_clear
    dq 0                                   ; tp_dictoffset
    dq 0                                   ; tp_tailslots
    dq 0                                   ; tp_as_buffer
    dq 0                                   ; tp_version
    dq 0                                   ; tp_descr_get
    dq 0                                   ; tp_descr_set
%endmacro
PK_TYPE_OBJECT pickler_type, pk_tp_pickler, PyPickler_size, 0, type_call, pk_traverse, pk_clear
PK_TYPE_OBJECT unpickler_type, pk_tp_unpickler, PyUnpickler_size, 0, type_call, ul_traverse, ul_clear
PK_TYPE_OBJECT pk_proxy_type, pk_tp_pk_proxy, PkProxy_size, hash_not_implemented, 0, pk_proxy_traverse, pk_proxy_clear
PK_TYPE_OBJECT ul_proxy_type, pk_tp_ul_proxy, PkProxy_size, hash_not_implemented, 0, pk_proxy_traverse, pk_proxy_clear
