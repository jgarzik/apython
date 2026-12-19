; reduce.asm - object.__reduce_ex__, object.__reduce__ and object.__getstate__
;
; What copy.copy() and pickle make of an ordinary instance: the function that
; rebuilds it, that function's arguments, and the state to restore.  Protocols 0
; and 1 are copyreg._reduce_ex's, as in CPython; 2 and up are here.

%include "macros.inc"
%include "object.inc"

extern dict_get
extern dict_materialize_private
extern dict_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_format
extern get_iterator
extern import_module
extern list_type
extern builtin_func_type
extern val_from_i64
extern method_type
extern none_type
extern obj_as_c_long
extern obj_decref
extern obj_getattr_opt
extern object_collect_slotnames
extern object_type
extern pk_call0
extern pk_call1
extern pk_call2
extern pk_getattr
extern code_type
extern dunder_bind
extern memoryview_type
extern method_descriptor_type
extern set_exception
extern str_intern_cstr
extern sys_modules_dict
extern tuple_new
extern tuple_type
extern type_lookup_cached
extern value_type

; Names this file looks things up by, interned on first use.
RDN_REDUCE      equ 0
RDN_GETSTATE    equ 1
RDN_NEWARGS     equ 2
RDN_NEWARGS_EX  equ 3
RDN_ITEMS       equ 4
RDN_COPYREG     equ 5
RDN_NEWOBJ      equ 6
RDN_NEWOBJ_EX   equ 7
RDN_REDUCE_EX   equ 8
RDN_SLOTNAMES   equ 9
RDN_MODULE      equ 10
RDN_COUNT       equ 11

%define RDN(i) rd_names + RDN_%+i * 8

section .text

;; rd_names_init() -> nothing; the names above are interned
;; Two threads may both do it: each stores the same strings.
DEF_FUNC_LOCAL rd_names_init, 8         ; + 1 push = 16, 16-aligned
    push rbx
    xor ebx, ebx
.next:
    lea rdi, [rel rd_texts]
    mov rdi, [rdi + rbx*8]
    call str_intern_cstr
    lea rcx, [rel rd_names]
    mov [rcx + rbx*8], rax
    inc ebx
    cmp ebx, RDN_COUNT
    jb .next
    mov byte [rel rd_ready], 1
    pop rbx
    leave
    ret
END_FUNC rd_names_init

;; rd_copyreg(rdi = an interned name) -> rax = copyreg's attribute, owned
;; Fails: 0
RDC_NAME  equ 8
RDC_MOD   equ 16
RDC_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL rd_copyreg, RDC_FRAME
    mov [rbp - RDC_NAME], rdi
    mov rdi, [rel sys_modules_dict]
    mov rsi, [rel RDN(COPYREG)]
    call dict_get
    ERR_PENDING .fail
    test rax, rax
    jnz .have
    mov rdi, [rel RDN(COPYREG)]
    xor esi, esi
    xor edx, edx
    call import_module
    ERR_NULL .fail
.have:
    mov [rbp - RDC_MOD], rax
    mov rdi, rax
    mov rsi, [rbp - RDC_NAME]
    call pk_getattr                     ; err: 0 is passed on, once the module is released
    mov [rbp - RDC_NAME], rax
    mov rdi, [rbp - RDC_MOD]
    DECREF_V rdi, rcx
    mov rax, [rbp - RDC_NAME]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC rd_copyreg

;; reduce_slotnames(rdi = a type) -> rax = copyreg._slotnames(type), owned
;; Fails: 0
;; It files its answer in the class as __slotnames__, so a class asks once.
RSN_TYPE  equ 8
RSN_FN    equ 16
RSN_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC reduce_slotnames, RSN_FRAME
    mov [rbp - RSN_TYPE], rdi
    cmp byte [rel rd_ready], 0
    jne .ready
    call rd_names_init
.ready:
    mov rdi, [rel RDN(SLOTNAMES)]
    call rd_copyreg
    ERR_NULL .fail
    mov [rbp - RSN_FN], rax
    mov rdi, rax
    mov rsi, [rbp - RSN_TYPE]
    call pk_call1                       ; err: 0 is passed on, once the function is released
    mov [rbp - RSN_TYPE], rax
    mov rdi, [rbp - RSN_FN]
    DECREF_V rdi, rcx
    mov rax, [rbp - RSN_TYPE]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC reduce_slotnames

;; object_method_getstate(rdi = args, rsi = nargs) -> rax = the state
;; Fails: 0
;; object.__getstate__(self): its __dict__, or (its __dict__ or None, {slot:
;; value}), or None when it has nothing to say.
DEF_FUNC object_method_getstate
    mov rdi, [rdi]
    xor esi, esi
    leave
    jmp rd_getstate_default
END_FUNC object_method_getstate

;; ============================================================================
;; type_mark_opaque(rdi = a class made here in place of a type CPython has in C,
;;   which cannot be copied or pickled by its fields) -> nothing
;; ============================================================================
DEF_FUNC_BARE type_mark_opaque
    mov rax, TYPE_FLAG_OPAQUE
    lock or [rdi + PyTypeObject.tp_flags], rax
    jmp type_name_module
END_FUNC type_mark_opaque

;; ============================================================================
;; type_name_module(rdi = a class) -> nothing; what is said of it now names its
;;   module: 'zlib.Compress', where its __name__ is still 'Compress'
;; ============================================================================
TMO_TYPE  equ 8
TMO_KEY   equ 16
TMO_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC type_name_module, TMO_FRAME
    mov [rbp - TMO_TYPE], rdi
    extern type_short_name
    call type_short_name
    mov rdi, [rbp - TMO_TYPE]
    cmp rax, [rdi + PyTypeObject.tp_name]
    jne .done                   ; it has one already
    lea rdi, [rel rd_t_module]
    call str_intern_cstr
    mov [rbp - TMO_KEY], rax
    mov rsi, rax
    mov rdi, [rbp - TMO_TYPE]
    mov rdi, [rdi + PyTypeObject.tp_dict]
    extern dict_get_str
    call dict_get_str
    mov rdi, [rbp - TMO_KEY]
    mov [rbp - TMO_KEY], rax    ; the module's name
    call obj_decref
    mov rax, [rbp - TMO_KEY]
    test rax, rax               ; err: a str key; 0 is that it has none
    jz .done
    TS_LEA rdi, ts_errbuf
    lea rsi, [rax + PyStrObject.data]
    extern rbt_append_cstr
    call rbt_append_cstr
    mov word [rax], '.'
    lea rdi, [rax + 1]
    mov rsi, [rbp - TMO_TYPE]
    mov rsi, [rsi + PyTypeObject.tp_name]
    call rbt_append_cstr
    TS_LEA rdi, ts_errbuf
    extern str_from_cstr_heap
    call str_from_cstr_heap
    add rax, PyStrObject.data
    mov rdi, [rbp - TMO_TYPE]
    mov rcx, TYPE_FLAG_MODULE_IN_NAME
    lock or [rdi + PyTypeObject.tp_flags], rcx
    xchg [rdi + PyTypeObject.tp_name], rax
    lea rdi, [rax - PyStrObject.data]
    call obj_decref
    mov rdi, [rbp - TMO_KEY]
    call obj_decref
.done:
    leave
    ret
END_FUNC type_name_module

;; rd_opaque(rdi = a type) -> ZF clear when it, or a class it derives from, is
;;   marked TYPE_FLAG_OPAQUE
;; ABI: leaf
;; Clobbers rax, rcx, rdx and rsi.
DEF_FUNC_BARE_LOCAL rd_opaque
    mov rsi, TYPE_FLAG_OPAQUE
    mov rax, [rdi + PyTypeObject.tp_mro]
    test rax, rax
    jz .own
    mov rcx, [rax + PyTupleObject.ob_size]
    mov rax, [rax + PyTupleObject.ob_item]
.next:
    dec rcx
    js .none
    mov rdx, [rax + rcx*8]
    test [rdx + PyTypeObject.tp_flags], rsi
    jz .next
    ret
.none:
    xor eax, eax                        ; ZF set
    ret
.own:
    test [rdi + PyTypeObject.tp_flags], rsi
    ret
END_FUNC rd_opaque

;; rd_hides_state(rdi = a type) -> eax = 1 when an object of it keeps more than
;;   a dict and slots show
;; A class statement adds nothing hidden, so the answer is that of the first
;; type of its line that no class statement made, unless a class says so.
DEF_FUNC_LOCAL rd_hides_state
    call rd_opaque
    jnz .hides
.base:
    test qword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .static
    mov rdi, [rdi + PyTypeObject.tp_base]
    test rdi, rdi
    jnz .base
.shows:
    xor eax, eax
    leave
    ret
.static:
    IS_TYPE rdi, object_type
    je .shows
    IS_TYPE rdi, none_type
    je .shows
.hides:
    mov eax, 1
    leave
    ret
END_FUNC rd_hides_state

;; rd_getstate_default(rdi = a Value, esi = whether nothing else carries what is
;;   in it) -> rax = the state, owned
;; Fails: 0
;;
;; With esi set an object whose type keeps more than a dict and slots cannot be
;; rebuilt from them, and is refused.  CPython compares sizes; rd_hides_state
;; answers the same question.
GSD_SELF  equ 8
GSD_DICT  equ 16                        ; borrowed from the object
GSD_SLOTS equ 24
GSD_REQ   equ 32
GSD_TYPE  equ 40
GSD_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL rd_getstate_default, GSD_FRAME
    mov [rbp - GSD_SELF], rdi
    mov [rbp - GSD_REQ], esi
    mov qword [rbp - GSD_DICT], 0
    call value_type
    mov [rbp - GSD_TYPE], rax

    cmp dword [rbp - GSD_REQ], 0
    je .allowed
    ; These two are refused in other words: their size varies.
    IS_TYPE rax, code_type
    je .sized
    IS_TYPE rax, memoryview_type
    je .sized
    mov rdi, rax
    call rd_hides_state
    test eax, eax
    jnz .refused
.allowed:

    mov rdi, [rbp - GSD_SELF]
    V_TEST_PTR rdi, rax
    ja .none
    LOAD_INST_DICT rax, rdi, .no_dict
    test rax, rax
    jz .no_dict
    cmp qword [rax + PyDictObject.ob_size], 0
    je .no_dict
    INCREF rax
    mov [rbp - GSD_DICT], rax
    mov rdi, rax
    call dict_materialize_private
.no_dict:
    mov rdi, [rbp - GSD_SELF]
    call object_collect_slotnames
    ERR_M1 .fail
    test rax, rax
    jnz .pair
    mov rax, [rbp - GSD_DICT]
    test rax, rax
    jz .none
    leave
    ret
.pair:
    mov [rbp - GSD_SLOTS], rax
    mov edi, 2
    call tuple_new
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - GSD_DICT]
    test rcx, rcx
    jnz .pair_dict
    LOAD_NONE rcx
    INCREF rcx
.pair_dict:
    mov [rdx], rcx
    mov rcx, [rbp - GSD_SLOTS]
    mov [rdx + 8], rcx
    leave
    ret
.none:
    LOAD_NONE rax
    INCREF rax
    leave
    ret
.sized:
    CSTRING rsi, "cannot pickle %N objects"
    jmp .raise
.refused:
    CSTRING rsi, "cannot pickle '%N' object"
.raise:
    lea rdi, [rel exc_TypeError_type]
    mov rdx, [rbp - GSD_TYPE]
    call exc_format
    jmp .return_null
.fail:
    mov rdi, [rbp - GSD_DICT]
    test rdi, rdi
    jz .return_null
    call obj_decref
.return_null:
    RET_NULL
    leave
    ret
END_FUNC rd_getstate_default

;; rd_getstate(rdi = a Value, esi = as rd_getstate_default's) -> rax = the state
;; Fails: 0
;; Its own __getstate__ is asked; object's is told what is required of it.
RGS_SELF  equ 8
RGS_REQ   equ 16
RGS_FN    equ 24
RGS_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rd_getstate, RGS_FRAME
    mov [rbp - RGS_SELF], rdi
    mov [rbp - RGS_REQ], esi
    mov rsi, [rel RDN(GETSTATE)]
    call pk_getattr
    ERR_NULL .fail
    mov [rbp - RGS_FN], rax
    V_TEST_PTR rax, rcx
    ja .call

    ; A bound method of this object, over object's own function.
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, method_type
    jne .maybe_builtin
    mov rdx, [rax + PyMethodObject.im_self]
    cmp rdx, [rbp - RGS_SELF]
    jne .call
    mov rax, [rax + PyMethodObject.im_func]
    jmp .check_fn
.maybe_builtin:
    IS_TYPE rcx, builtin_func_type
    jne .call
    mov rdx, [rax + PyBuiltinObject.func_self]
    cmp rdx, [rbp - RGS_SELF]
    jne .call
.check_fn:
    mov rcx, [rax + PyObject.ob_type]
    IS_TYPE rcx, method_descriptor_type
    je .check_ptr
    IS_TYPE rcx, builtin_func_type
    jne .call
.check_ptr:
    CMP_SYM qword [rax + PyBuiltinObject.func_ptr], object_method_getstate
    jne .call
    mov rdi, [rbp - RGS_SELF]
    mov esi, [rbp - RGS_REQ]
    call rd_getstate_default            ; err: 0 is passed on, once the method is released
    jmp .done
.call:
    mov rdi, [rbp - RGS_FN]
    call pk_call0                       ; err: 0 is passed on, once the method is released
.done:
    mov [rbp - RGS_SELF], rax
    mov rdi, [rbp - RGS_FN]
    DECREF_V rdi, rcx
    mov rax, [rbp - RGS_SELF]
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC rd_getstate

;; rd_call_special(rdi = a Value, rsi = an interned name) -> rax = what its
;;   type's method of that name answered, owned, or 0 when it has none
;; Fails: 0?
RCS_SELF  equ 8
RCS_FN    equ 16
RCS_BOUND equ 24
RCS_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rd_call_special, RCS_FRAME
    mov [rbp - RCS_SELF], rdi
    mov [rbp - RCS_FN], rsi
    call value_type
    mov rdi, rax
    mov rsi, [rbp - RCS_FN]
    call type_lookup_cached
    test rax, rax
    jz .absent
    V_TEST_PTR rax, rcx
    ja .unbindable
    mov rdi, rax
    mov rsi, [rbp - RCS_SELF]
    call dunder_bind                    ; err: edx = 2 says so
    cmp edx, 2
    je .absent
    mov [rbp - RCS_FN], rax
    mov rdi, rax
    test edx, edx
    jnz .bound
    mov rsi, [rbp - RCS_SELF]
    call pk_call1                       ; err: 0 is passed on, once the function is released
    jmp .done
.unbindable:
    mov [rbp - RCS_FN], rax
    mov rdi, rax
.bound:
    call pk_call0                       ; err: 0 is passed on, once the function is released
.done:
    mov [rbp - RCS_BOUND], rax
    mov rdi, [rbp - RCS_FN]
    DECREF_V rdi, rcx
    mov rax, [rbp - RCS_BOUND]
    leave
    ret
.absent:
    xor eax, eax
    leave
    ret
END_FUNC rd_call_special

; RD_NEED_* Value, scratch, label: go to label unless it is one.
%macro RD_NEED_TUPLE 3
    V_TEST_PTR %1, %2
    ja %3
    mov %2, [%1 + PyObject.ob_type]
    REQUIRE_TUPLE_TYPE %2, r8, %3
%endmacro
%macro RD_NEED_DICT 3
    V_TEST_PTR %1, %2
    ja %3
    mov %2, [%1 + PyObject.ob_type]
    REQUIRE_DICT_TYPE %2, r8, %3
%endmacro

;; rd_new_arguments(rdi = a Value, rsi = where two Values go) -> rax = 0;
;;   the arguments for __new__, owned: a tuple or 0, and a dict or 0
;; Fails: -1
RNA_SELF  equ 8
RNA_OUT   equ 16
RNA_PAIR  equ 24
RNA_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rd_new_arguments, RNA_FRAME
    mov [rbp - RNA_SELF], rdi
    mov [rbp - RNA_OUT], rsi
    mov qword [rsi], 0
    mov qword [rsi + 8], 0
    mov rsi, [rel RDN(NEWARGS_EX)]
    call rd_call_special
    ERR_PENDING .fail
    test rax, rax
    jz .plain

    mov [rbp - RNA_PAIR], rax
    RD_NEED_TUPLE rax, rcx, .ex_not_tuple
    cmp qword [rax + PyTupleObject.ob_size], 2
    jne .ex_not_pair
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rsi, [rbp - RNA_OUT]
    mov rdi, [rdx]
    mov rdx, [rdx + 8]
    INCREF_V rdi, rcx
    INCREF_V rdx, rcx
    mov [rsi], rdi
    mov [rsi + 8], rdx
    mov rdi, rax
    call obj_decref
    mov rsi, [rbp - RNA_OUT]
    mov rdx, [rsi]
    RD_NEED_TUPLE rdx, rcx, .ex_first
    mov rdx, [rsi + 8]
    RD_NEED_DICT rdx, rcx, .ex_second
    xor eax, eax
    leave
    ret

.plain:
    mov rdi, [rbp - RNA_SELF]
    mov rsi, [rel RDN(NEWARGS)]
    call rd_call_special
    ERR_PENDING .fail
    mov rsi, [rbp - RNA_OUT]
    mov [rsi], rax
    test rax, rax
    jz .done
    RD_NEED_TUPLE rax, rcx, .not_tuple
.done:
    xor eax, eax
    leave
    ret

.not_tuple:
    mov rdx, rax
    CSTRING rsi, "__getnewargs__ should return a tuple, not '%T'"
    jmp .raise
.ex_first:
    CSTRING rsi, "first item of the tuple returned by __getnewargs_ex__ must be a tuple, not '%T'"
    jmp .raise
.ex_second:
    CSTRING rsi, "second item of the tuple returned by __getnewargs_ex__ must be a dict, not '%T'"
.raise:
    lea rdi, [rel exc_TypeError_type]
    call exc_format
    jmp .fail
.ex_not_tuple:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "__getnewargs_ex__ should return a tuple, not '%T'"
    mov rdx, rax
    call exc_format
    jmp .drop_pair
.ex_not_pair:
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "__getnewargs_ex__ should return a tuple of length 2, not %d"
    mov rdx, [rax + PyTupleObject.ob_size]
    call exc_format
.drop_pair:
    mov rdi, [rbp - RNA_PAIR]
    DECREF_V rdi, rcx
.fail:
    mov rax, -1
    leave
    ret
END_FUNC rd_new_arguments

;; rd_reduce_newobj(rdi = a Value) -> rax = (copyreg.__newobj__, (type, *args),
;;   state, list items or None, dict items or None), or the same over
;;   __newobj_ex__ and (type, args, kwargs)
;; Fails: 0
RNO_SELF    equ 8
RNO_HASARGS equ 16
RNO_KWARGS  equ 24
RNO_ARGS    equ 32                      ; with KWARGS after it
RNO_DICTS   equ 40                      ; the answer's five, upwards from FN
RNO_LISTS   equ 48
RNO_STATE   equ 56
RNO_NEWARGS equ 64
RNO_FN      equ 72
RNO_FRAME   equ 80                      ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL rd_reduce_newobj, RNO_FRAME
    push rbx
    push r12
    mov [rbp - RNO_SELF], rdi
    xor eax, eax
    mov [rbp - RNO_DICTS], rax
    mov [rbp - RNO_LISTS], rax
    mov [rbp - RNO_STATE], rax
    mov [rbp - RNO_NEWARGS], rax
    mov [rbp - RNO_FN], rax
    lea rsi, [rbp - RNO_ARGS]
    call rd_new_arguments
    ERR_M1 .fail
    xor ecx, ecx
    cmp qword [rbp - RNO_ARGS], 0
    setne cl
    mov [rbp - RNO_HASARGS], rcx

    mov rax, [rbp - RNO_KWARGS]
    test rax, rax
    jz .newobj
    cmp qword [rax + PyDictObject.ob_size], 0
    je .newobj

    mov rdi, [rel RDN(NEWOBJ_EX)]
    call rd_copyreg
    ERR_NULL .fail
    mov [rbp - RNO_FN], rax
    mov edi, 3
    call tuple_new
    mov [rbp - RNO_NEWARGS], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rax, [rbp - RNO_ARGS]
    mov [rbx + 8], rax
    mov rax, [rbp - RNO_KWARGS]
    mov [rbx + 16], rax
    mov qword [rbp - RNO_ARGS], 0       ; both the tuple's now
    mov qword [rbp - RNO_KWARGS], 0
    jmp .class

.newobj:
    mov rdi, [rel RDN(NEWOBJ)]
    call rd_copyreg
    ERR_NULL .fail
    mov [rbp - RNO_FN], rax
    mov edi, 1
    mov rax, [rbp - RNO_ARGS]
    test rax, rax
    jz .newobj_size
    add rdi, [rax + PyTupleObject.ob_size]
.newobj_size:
    call tuple_new
    mov [rbp - RNO_NEWARGS], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    mov rax, [rbp - RNO_ARGS]
    test rax, rax
    jz .class
    mov rcx, [rax + PyTupleObject.ob_size]
    mov rsi, [rax + PyTupleObject.ob_item]
.copy:
    dec rcx
    js .class
    mov rdx, [rsi + rcx*8]
    INCREF_V rdx, r8
    mov [rbx + rcx*8 + 8], rdx
    jmp .copy

.class:
    mov rdi, [rbp - RNO_SELF]
    call value_type
    INCREF rax
    mov [rbx], rax
    mov rbx, rax                        ; its type, which the tuple holds

    ; Whether the arguments, or its items, carry what is in it already.  They
    ; never do for a stand-in, whose slots hold a handle no copy may share.
    mov rdi, rbx
    call rd_opaque
    mov esi, 1
    jnz .state
    mov rax, [rbp - RNO_HASARGS]
    test rax, rax
    jnz .carried
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS | TYPE_FLAG_DICT_SUBCLASS
    jnz .carried
    IS_TYPE rbx, list_type
    je .carried
    IS_TYPE rbx, dict_type
    jne .state
.carried:
    xor esi, esi
.state:
    mov rdi, [rbp - RNO_SELF]
    call rd_getstate
    ERR_NULL .fail
    mov [rbp - RNO_STATE], rax

    ; The items, for a list to be extended by or a dict updated with.
    LOAD_NONE rax
    INCREF rax
    mov [rbp - RNO_LISTS], rax
    INCREF rax
    mov [rbp - RNO_DICTS], rax
    IS_TYPE rbx, list_type
    je .list
    IS_TYPE rbx, dict_type
    je .dict
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS
    jnz .list
    test qword [rbx + PyTypeObject.tp_flags], TYPE_FLAG_DICT_SUBCLASS
    jnz .dict

.answer:
    mov edi, 5
    call tuple_new
    mov rdx, [rax + PyTupleObject.ob_item]
%assign RNO_I 0
%rep 5
    mov rcx, [rbp - RNO_FN + RNO_I * 8]
    mov [rdx + RNO_I * 8], rcx
    mov qword [rbp - RNO_FN + RNO_I * 8], 0
%assign RNO_I RNO_I + 1
%endrep
    mov r12, rax
    jmp .cleanup

.list:
    mov rdi, [rbp - RNO_SELF]
    call get_iterator
    ERR_NULL .fail
    xchg rax, [rbp - RNO_LISTS]
    mov rdi, rax
    call obj_decref
    jmp .answer

.dict:
    mov rdi, [rbp - RNO_SELF]
    mov rsi, [rel RDN(ITEMS)]
    call pk_getattr
    ERR_NULL .fail
    mov r12, rax
    mov rdi, rax
    call pk_call0                       ; err: tested once the method is released
    xchg r12, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    test r12, r12
    jz .fail
    mov rdi, r12
    call get_iterator                   ; err: tested once the items are released
    xchg r12, rax
    mov rdi, rax
    DECREF_V rdi, rcx
    test r12, r12
    jz .fail
    xchg r12, [rbp - RNO_DICTS]
    mov rdi, r12
    call obj_decref
    jmp .answer

.fail:
    xor r12d, r12d
.cleanup:
    lea rbx, [rbp - RNO_FN]
.drop:
    mov rdi, [rbx]
    test rdi, rdi
    jz .drop_next
    DECREF_V rdi, rcx
.drop_next:
    add rbx, 8
    lea rcx, [rbp - RNO_KWARGS]
    cmp rbx, rcx
    ja .dropped
    jmp .drop
.dropped:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret
END_FUNC rd_reduce_newobj

;; rd_common(rdi = a Value, rsi = the protocol) -> rax = its reduction
;; Fails: 0
RCM_SELF  equ 8
RCM_PROTO equ 16
RCM_FN    equ 24
RCM_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL rd_common, RCM_FRAME
    cmp rsi, 2
    jl .old
    leave
    jmp rd_reduce_newobj
.old:
    mov [rbp - RCM_SELF], rdi
    mov [rbp - RCM_PROTO], rsi
    ; copyreg tells a C type by its flags, and cannot tell its stand-in.
    call value_type
    mov [rbp - RCM_FN], rax
    mov rdi, rax
    call rd_opaque
    jnz .refused
    mov rdi, [rel RDN(REDUCE_EX)]
    call rd_copyreg
    ERR_NULL .fail
    mov [rbp - RCM_FN], rax
    mov rdi, [rbp - RCM_PROTO]
    call val_from_i64                   ; a C int, so an immediate
    mov rdx, rax
    mov rdi, [rbp - RCM_FN]
    mov rsi, [rbp - RCM_SELF]
    call pk_call2                       ; err: 0 is passed on, once the function is released
    mov [rbp - RCM_SELF], rax
    mov rdi, [rbp - RCM_FN]
    DECREF_V rdi, rcx
    mov rax, [rbp - RCM_SELF]
    leave
    ret
.refused:
    ; copyreg says it, of the class's __name__.
    mov rdi, [rbp - RCM_FN]
    call type_short_name
    mov rdx, rax
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "cannot pickle '%s' object"
    call exc_format
.fail:
    RET_NULL
    leave
    ret
END_FUNC rd_common

;; object_method_reduce(rdi = args, rsi = nargs) -> rax = the reduction
;; Fails: 0
;; object.__reduce__(self): protocol 0's, and no override is looked for, so one
;; may end in this.
ORD_SELF  equ 8
ORD_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC object_method_reduce, ORD_FRAME
    mov rdi, [rdi]
    mov [rbp - ORD_SELF], rdi
    cmp byte [rel rd_ready], 0
    jne .ready
    call rd_names_init
.ready:
    mov rdi, [rbp - ORD_SELF]
    xor esi, esi
    leave
    jmp rd_common
END_FUNC object_method_reduce

;; object_method_reduce_ex(rdi = args, rsi = nargs) -> rax = the reduction
;; Fails: 0
;; object.__reduce_ex__(self, protocol): a type with a __reduce__ of its own is
;; asked that, and its answer is the whole answer.
ORX_SELF  equ 8
ORX_PROTO equ 16
ORX_FOUND equ 24
ORX_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC object_method_reduce_ex, ORX_FRAME
    mov rax, [rdi]
    mov [rbp - ORX_SELF], rax
    mov rdi, [rdi + ARG1]
    call obj_as_c_long                  ; err: rdx says
    test rdx, rdx
    jnz .not_long
    movsxd rcx, eax
    cmp rcx, rax
    jne .overflow
    mov [rbp - ORX_PROTO], rax
    cmp byte [rel rd_ready], 0
    jne .ready
    call rd_names_init
.ready:
    mov rdi, [rbp - ORX_SELF]
    call value_type
    mov rdi, rax
    mov rsi, [rel RDN(REDUCE)]
    call type_lookup_cached
    test rax, rax
    jz .own
    V_TEST_PTR rax, rcx
    ja .override
    IS_OBJ_TYPE rax, method_descriptor_type
    jne .override
    CMP_SYM qword [rax + PyBuiltinObject.func_ptr], object_method_reduce
    jne .override
    mov rdi, rax
    call obj_decref
.own:
    mov rdi, [rbp - ORX_SELF]
    mov rsi, [rbp - ORX_PROTO]
    leave
    jmp rd_common

.override:
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rdi, [rbp - ORX_SELF]
    mov rsi, [rel RDN(REDUCE)]
    call pk_getattr
    ERR_NULL .fail
    mov [rbp - ORX_FOUND], rax
    mov rdi, rax
    call pk_call0                       ; err: 0 is passed on, once the method is released
    mov [rbp - ORX_SELF], rax
    mov rdi, [rbp - ORX_FOUND]
    DECREF_V rdi, rcx
    mov rax, [rbp - ORX_SELF]
    leave
    ret
.not_long:
    ; Too large for either C type is told as too large for this one.
    mov rdi, [gs:ThreadState.current_exception]
    IS_OBJ_TYPE rdi, exc_OverflowError_type
    jne .fail
.overflow:
    SET_EXC exc_OverflowError_type, "Python int too large to convert to C int"
.fail:
    RET_NULL
    leave
    ret
END_FUNC object_method_reduce_ex

section .rodata
rd_t_reduce:     db "__reduce__", 0
rd_t_getstate:   db "__getstate__", 0
rd_t_newargs:    db "__getnewargs__", 0
rd_t_newargs_ex: db "__getnewargs_ex__", 0
rd_t_items:      db "items", 0
rd_t_copyreg:    db "copyreg", 0
rd_t_newobj:     db "__newobj__", 0
rd_t_newobj_ex:  db "__newobj_ex__", 0
rd_t_reduce_ex:  db "_reduce_ex", 0
rd_t_slotnames:  db "_slotnames", 0
rd_t_module:     db "__module__", 0

section .data
align 8
rd_texts:                               ; in the order of RDN_*
    dq rd_t_reduce, rd_t_getstate, rd_t_newargs, rd_t_newargs_ex, rd_t_items
    dq rd_t_copyreg, rd_t_newobj, rd_t_newobj_ex, rd_t_reduce_ex, rd_t_slotnames
    dq rd_t_module

section .bss
alignb 8
rd_names: resq RDN_COUNT
rd_ready: resb 1
