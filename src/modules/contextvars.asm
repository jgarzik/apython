; contextvars.asm - native `_contextvars`: PEP 567's Context, ContextVar, Token.
;
; CPython keeps a context's variables in an immutable hash trie, so that a copy
; is one reference and an iterator never sees a change.  A dict with a "shared"
; mark gives both: copying a context or iterating it marks the dict, and the
; next store into a marked one first replaces it with a private copy.
;
; Only the thread a context is entered in stores into it.  Another thread may
; read it, so ctx.vars is read and replaced under the context's lock.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"
%include "statictype.inc"
%include "methodinit.inc"
%include "clinic.inc"

extern add_class_getitem
extern core_publish
extern core_publish_str
extern dict_add_getset
extern dict_add_member
extern dict_add_none
extern type_add_slots
extern dict_copy_shallow
extern dict_get
extern dict_new
extern dict_pop_key
extern dict_set
extern dict_tp_iter
extern dict_iter_dealloc
extern dict_iter_next
extern iter_self
extern iter_traverse_one
extern iter_clear_one
extern dict_type
extern exc_format
extern exc_install
extern exc_LookupError_type
extern exc_new
extern exc_RuntimeError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern generic_method_contains
extern hash_not_implemented
extern module_new
extern obj_call_n
extern obj_decref
extern obj_hash
extern set_exception
extern set_key_error
extern str_from_cstr
extern str_from_cstr_heap
extern str_type
extern str_vformat
extern type_stamp_methods
extern type_type
extern clinic_bind
extern mn___contains__
extern mn___eq__
extern mn___ge__
extern mn___getitem__
extern mn___gt__
extern mn___hash__
extern mn___iter__
extern mn___le__
extern mn___len__
extern mn___lt__
extern mn___ne__
extern mn___repr__

struc PyContext
    OB_HEAD
    .vars:      resq 1          ; a dict, ContextVar -> value
    .shared:    resq 1          ; 1 when somebody else may hold .vars
    .entered:   resq 1
endstruc

struc PyContextVar
    OB_HEAD
    .name:      resq 1
    .default:   resq 1          ; a Value, or 0
    .hash:      resq 1
endstruc

struc PyContextToken
    OB_HEAD
    .ctx:       resq 1
    .var:       resq 1
    .old:       resq 1          ; a Value, or 0 when the variable was unset
    .used:      resq 1
endstruc

section .text

;; ============================================================================
;; The contexts themselves
;; ============================================================================

;; ctx_wrap(rdi = a dict, the reference taken, rsi = its "shared" mark)
;;   -> rax = a new context over it
DEF_FUNC_LOCAL ctx_wrap
    push rdi
    push rsi
    mov edi, PyContext_size
    lea rsi, [rel pycontext_type]
    call gc_alloc
    pop rsi
    pop rdi
    mov [rax + PyContext.vars], rdi
    mov [rax + PyContext.shared], rsi
    mov qword [rax + PyContext.entered], 0
    push rax
    push rax
    mov rdi, rax
    call gc_track
    pop rax
    pop rax
    leave
    ret
END_FUNC ctx_wrap

;; ctx_current() -> rax = this thread's context, borrowed, made on first use
DEF_FUNC_LOCAL ctx_current
    mov rax, [gs:ThreadState.ts_context]
    test rax, rax
    jnz .done
    call dict_new
    mov rdi, rax
    xor esi, esi
    call ctx_wrap
    mov [gs:ThreadState.ts_context], rax
.done:
    leave
    ret
END_FUNC ctx_current

;; ctx_snapshot(rdi = a context) -> rax = its variables as a dict that no
;;   store will change, owned
DEF_FUNC_LOCAL ctx_snapshot
    OBJ_LOCK rdi
    mov rax, [rdi + PyContext.vars]
    INCREF rax
    cmp qword [rdi + PyContext.entered], 0
    je .share
    cmp rdi, [gs:ThreadState.ts_context]
    jne .copy                   ; its own thread may be storing into it
.share:
    mov qword [rdi + PyContext.shared], 1
    OBJ_UNLOCK rdi
    leave
    ret
.copy:
    OBJ_UNLOCK rdi
    push rax
    push rax
    mov rdi, rax
    call dict_copy_shallow
    mov rdi, [rsp]
    mov [rsp], rax
    call obj_decref
    pop rax
    pop rcx
    leave
    ret
END_FUNC ctx_snapshot

;; ctx_own_vars(rdi = this thread's context) -> rax = its dict, borrowed, for
;;   storing into
DEF_FUNC_LOCAL ctx_own_vars, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rdi + PyContext.vars]
    cmp qword [rdi + PyContext.shared], 0
    je .done
    mov rdi, rax
    call dict_copy_shallow
    OBJ_LOCK rbx
    mov rdi, rax
    xchg rdi, [rbx + PyContext.vars]
    mov qword [rbx + PyContext.shared], 0
    OBJ_UNLOCK rbx
    call obj_decref
    mov rax, [rbx + PyContext.vars]
.done:
    pop rbx
    leave
    ret
END_FUNC ctx_own_vars

;; ctx_find(rdi = a context, rsi = a ContextVar) -> rax = what it maps to,
;;   owned, or 0
DEF_FUNC_LOCAL ctx_find, 8      ; + 1 push = 16, 16-aligned
    push rbx
    OBJ_LOCK rdi
    mov rbx, [rdi + PyContext.vars]
    INCREF rbx
    OBJ_UNLOCK rdi
    mov rdi, rbx
    call dict_get               ; err: a ContextVar hashes and compares natively
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC ctx_find

;; contextvar_current(rdi = a ContextVar) -> rax = its value in this thread's
;;   context, owned, or 0 when it is unset there
DEF_FUNC contextvar_current
    mov rax, [gs:ThreadState.ts_context]
    test rax, rax
    jz .unset
    mov rsi, rdi
    mov rdi, [rax + PyContext.vars]
    call dict_get               ; err: a ContextVar hashes and compares natively
    leave
    ret
.unset:
    xor eax, eax
    leave
    ret
END_FUNC contextvar_current

;; contextvar_store(rdi = a ContextVar, rsi = a Value) -> nothing
;; Sets it in this thread's context, with no token.
DEF_FUNC contextvar_store
    push rdi
    push rsi
    call ctx_current
    mov rdi, rax
    call ctx_own_vars
    mov rdi, rax
    pop rdx
    pop rsi
    inc qword [gs:ThreadState.ts_context_ver]
    call dict_set               ; err: a ContextVar hashes and compares natively
    leave
    ret
END_FUNC contextvar_store

;; ctx_type_new(rdi = the type, rsi = args, rdx = nargs) -> rax = an empty
;;   context
;; Fails: 0
DEF_FUNC_LOCAL ctx_type_new
    NO_KEYWORDS_RET "Context() does not accept any arguments", .fail
    test rdx, rdx
    jnz .args
    call dict_new
    mov rdi, rax
    xor esi, esi
    call ctx_wrap
    leave
    ret
.args:
    FAIL exc_TypeError_type, "Context() does not accept any arguments", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC ctx_type_new

;; ctx_copy(rdi = a context) -> rax = a copy of it
DEF_FUNC_LOCAL ctx_copy
    call ctx_snapshot
    mov rdi, rax
    mov esi, 1
    call ctx_wrap
    leave
    ret
END_FUNC ctx_copy

;; ctx_need_key(rdi = a Value) -> eax = 1 when it is a ContextVar
;; Fails: 0
DEF_FUNC_LOCAL ctx_need_key
    V_TEST_PTR rdi, rax
    ja .bad
    IS_OBJ_TYPE rdi, contextvar_type
    jne .bad
    mov eax, 1
    leave
    ret
.bad:
    mov rdx, rdi
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "a ContextVar key was expected, got %R"
    call exc_format
    RET_NULL
    leave
    ret
END_FUNC ctx_need_key

;; ctx_len(rdi = a context) -> rax = how many variables it maps
DEF_FUNC_LOCAL ctx_len, 8       ; + 1 push = 16, 16-aligned
    push rbx
    call ctx_snapshot
    mov rbx, [rax + PyDictObject.ob_size]
    mov rdi, rax
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC ctx_len

;; context_subscript(rdi = a context, rsi = a key Value) -> rax = its value, owned
;; Fails: 0
CSB_CTX   equ 8
CSB_KEY   equ 16
CSB_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC context_subscript, CSB_FRAME
    mov [rbp - CSB_CTX], rdi
    mov [rbp - CSB_KEY], rsi
    mov rdi, rsi
    call ctx_need_key
    ERR_NULL .fail
    mov rdi, [rbp - CSB_CTX]
    mov rsi, [rbp - CSB_KEY]
    call ctx_find
    test rax, rax
    jz .missing
    leave
    ret
.missing:
    mov rdi, [rbp - CSB_KEY]
    call set_key_error
.fail:
    RET_NULL
    leave
    ret
END_FUNC context_subscript

;; ctx_contains(rdi = a context, rsi = a key Value) -> eax = 1 when it maps it
;; Fails: -1
DEF_FUNC_LOCAL ctx_contains
    push rdi
    push rsi
    mov rdi, rsi
    call ctx_need_key
    ERR_NULL .fail
    pop rsi
    pop rdi
    call ctx_find
    test rax, rax
    jz .done
    mov rdi, rax
    DECREF_V rdi, rax
    mov eax, 1
.done:
    leave
    ret
.fail:
    mov rax, -1
    leave
    ret
END_FUNC ctx_contains

;; ctx_richcompare(rdi = left, rsi = right, edx = op) -> rax = bool, or 0 to
;;   decline
DEF_FUNC_LOCAL ctx_richcompare, 8 ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    lea eax, [rdx - PY_EQ]
    cmp eax, PY_NE - PY_EQ
    ja .decline
    V_TEST_PTR rdi, rax
    ja .decline
    V_TEST_PTR rsi, rax
    ja .decline
    IS_OBJ_TYPE rdi, pycontext_type
    jne .decline
    IS_OBJ_TYPE rsi, pycontext_type
    jne .decline
    mov rbx, rsi
    mov r13d, edx
    call ctx_snapshot
    mov r12, rax
    mov rdi, rbx
    call ctx_snapshot
    mov rbx, rax
    mov rdi, r12
    mov rsi, rbx
    mov edx, r13d
    lea rax, [rel dict_type]
    call [rax + PyTypeObject.tp_richcompare]
    mov r13, rax
    mov rdi, r12
    call obj_decref
    mov rdi, rbx
    call obj_decref
    mov rax, r13
    jmp .done
.decline:
    xor eax, eax
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctx_richcompare

;; ctx_iter_of(rdi = a context, esi = what to give of each variable: 0 for it,
;;   1 for its value, 2 for both) -> rax = an iterator
DEF_FUNC_LOCAL ctx_iter_of
    push rbx
    push r12
    mov r12d, esi
    call ctx_snapshot
    mov rbx, rax
    mov rdi, rax
    call dict_tp_iter
    mov [rax + PyDictIterObject.it_kind], r12
    lea rcx, [rel ctx_iter_types]
    mov rcx, [rcx + r12*8]
    mov [rax + PyObject.ob_type], rcx
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctx_iter_of

;; ctx_iter(rdi = a context) -> rax = an iterator over its variables
DEF_FUNC_BARE_LOCAL ctx_iter
    xor esi, esi
    jmp ctx_iter_of
END_FUNC ctx_iter

;; ctx_method_keys(rdi = args, rsi = nargs) -> rax = an iterator
DEF_FUNC_BARE_LOCAL ctx_method_keys
    mov rdi, [rdi]
    jmp ctx_iter
END_FUNC ctx_method_keys

;; ctx_method_values(rdi = args, rsi = nargs) -> rax = an iterator
DEF_FUNC_BARE_LOCAL ctx_method_values
    mov rdi, [rdi]
    mov esi, 1
    jmp ctx_iter_of
END_FUNC ctx_method_values

;; ctx_method_items(rdi = args, rsi = nargs) -> rax = an iterator
DEF_FUNC_BARE_LOCAL ctx_method_items
    mov rdi, [rdi]
    mov esi, 2
    jmp ctx_iter_of
END_FUNC ctx_method_items

;; ctx_iter_len(rdi = one of the iterators) -> rax = how many variables its
;;   context has, until it runs out
DEF_FUNC_BARE_LOCAL ctx_iter_len
    xor eax, eax
    mov rdi, [rdi + PyDictIterObject.it_dict]
    test rdi, rdi
    jz .none
    mov rax, [rdi + PyDictObject.ob_size]
.none:
    ret
END_FUNC ctx_iter_len

;; ctx_method_copy(rdi = args, rsi = nargs) -> rax = a copy
DEF_FUNC_BARE_LOCAL ctx_method_copy
    mov rdi, [rdi]
    jmp ctx_copy
END_FUNC ctx_method_copy

;; ctx_method_get(rdi = args, rsi = nargs) -> rax = the value, the default, or
;;   None
;; Fails: 0
DEF_FUNC_LOCAL ctx_method_get
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, [rbx + ARG1]
    call ctx_need_key
    ERR_NULL .done
    mov rdi, [rbx]
    mov rsi, [rbx + ARG1]
    call ctx_find
    test rax, rax
    jnz .done
    LOAD_NONE rax
    cmp r12, 3
    jb .have
    mov rax, [rbx + ARG2]
.have:
    INCREF_V rax, rcx
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctx_method_get

;; ctx_method_run(rdi = args, rsi = nargs) -> rax = what the call answers
;; Context.run(callable, *args, **kwargs)
;; Fails: 0
CR_NAMES  equ 8                 ; the keyword names, borrowed, or 0
CR_PREV   equ 16                ; the context to go back to, owned, or 0
CR_FRAME  equ 24                ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL ctx_method_run, CR_FRAME
    push rbx
    push r12
    push r13
    mov rbx, [rdi]
    mov r12, rdi
    mov r13, rsi
    xor eax, eax
    xchg rax, [gs:ThreadState.kw_names_pending]
    mov [rbp - CR_NAMES], rax
    test rax, rax
    jz .count
    sub rsi, [rax + PyTupleObject.ob_size]
.count:
    cmp rsi, 2
    jb .no_callable
    mov eax, 1
    xchg [rbx + PyContext.entered], rax
    test rax, rax
    jnz .entered
    INCREF rbx
    mov rax, rbx
    xchg rax, [gs:ThreadState.ts_context]
    mov [rbp - CR_PREV], rax
    inc qword [gs:ThreadState.ts_context_ver]
    mov rax, [rbp - CR_NAMES]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, [r12 + ARG1]
    lea rsi, [r12 + ARG2]
    lea rdx, [r13 - 2]
    call obj_call_n             ; err: its 0 is this function's own
    mov r12, rax
    mov rax, [rbp - CR_PREV]
    mov [gs:ThreadState.ts_context], rax
    inc qword [gs:ThreadState.ts_context_ver]
    mov qword [rbx + PyContext.entered], 0
    mov rdi, rbx
    call obj_decref
    mov rax, r12
    jmp .done
.entered:
    lea rdi, [rel exc_RuntimeError_type]
    CSTRING rsi, "cannot enter context: %R is already entered"
    mov rdx, rbx
    call exc_format
    jmp .fail
.no_callable:
    FAIL exc_TypeError_type, "run() missing 1 required positional argument", .fail
.fail:
    RET_NULL
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctx_method_run

;; ctx_clear(rdi = a context) -> eax = 0
DEF_FUNC_LOCAL ctx_clear
    xor eax, eax
    xchg rax, [rdi + PyContext.vars]
    test rax, rax
    jz .done
    mov rdi, rax
    call obj_decref
.done:
    xor eax, eax
    leave
    ret
END_FUNC ctx_clear

;; ctx_clear_gc(rdi = a context) -> eax = 0
;; What the collector calls: a finalizer may still use the context, so it is
;; left with an empty dict and not without one.
DEF_FUNC_LOCAL ctx_clear_gc, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call dict_new
    OBJ_LOCK rbx
    mov rdi, rax
    xchg rdi, [rbx + PyContext.vars]
    OBJ_UNLOCK rbx
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ctx_clear_gc

;; ctx_dealloc(rdi = a context) -> nothing
DEF_FUNC_LOCAL ctx_dealloc, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call ctx_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC ctx_dealloc

;; ctx_traverse(rdi = a context, r14 = the visitor) -> nothing
DEF_FUNC_LOCAL ctx_traverse
    mov rdi, [rdi + PyContext.vars]
    VISIT_V rdi, rax
    leave
    ret
END_FUNC ctx_traverse

;; ============================================================================
;; ContextVar
;; ============================================================================

;; cvar_type_new(rdi = the type, rsi = args, rdx = nargs) -> rax = a ContextVar
;; Fails: 0
CVN_HASH  equ 8
CVN_SLOTS equ 32
CVN_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL cvar_type_new, CVN_FRAME
    mov rdi, rsi
    mov rsi, rdx
    ; The one difference from the binder's wording: "at most", not "exactly".
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .counted
    sub rdx, [rax + PyTupleObject.ob_size]
.counted:
    cmp rdx, 1
    ja .too_many
    lea rdx, [rel cvar_spec]
    lea rcx, [rbp - CVN_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    mov rdi, [rbp - CVN_SLOTS]
    V_TEST_PTR rdi, rax
    ja .not_str
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .str
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .not_str
.str:
    call obj_hash
    ERR_M1 .fail
    mov [rbp - CVN_HASH], rax
    mov edi, PyContextVar_size
    lea rsi, [rel contextvar_type]
    call gc_alloc
    mov rdx, [rbp - CVN_SLOTS]
    INCREF rdx
    mov [rax + PyContextVar.name], rdx
    mov rdx, [rbp - CVN_SLOTS + 8]
    mov [rax + PyContextVar.default], rdx
    test rdx, rdx
    jz .no_default
    INCREF_V rdx, rcx
.no_default:
    mov rdx, rax
    ror rdx, 4
    xor rdx, [rbp - CVN_HASH]
    cmp rdx, -1
    jne .hashed
    mov rdx, -2
.hashed:
    mov [rax + PyContextVar.hash], rdx
    mov [rbp - CVN_HASH], rax
    mov rdi, rax
    call gc_track
    mov rax, [rbp - CVN_HASH]
    leave
    ret
.too_many:
    mov qword [gs:ThreadState.kw_names_pending], 0
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "ContextVar() takes at most 1 positional argument (%d given)"
    call exc_format
    jmp .fail
.not_str:
    FAIL exc_TypeError_type, "context variable name must be a str", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC cvar_type_new

;; cvar_hash(rdi = a ContextVar) -> rax = its hash
DEF_FUNC_BARE_LOCAL cvar_hash
    mov rax, [rdi + PyContextVar.hash]
    ret
END_FUNC cvar_hash

;; cvar_repr(rdi = a ContextVar) -> rax = a str
;; Fails: 0
CVR_ARGS  equ 32
CVR_FRAME equ 32                ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL cvar_repr, CVR_FRAME
    mov rax, [rdi + PyContextVar.name]
    mov [rbp - CVR_ARGS], rax
    mov rdx, [rdi + PyContextVar.default]
    test rdx, rdx
    jz .no_default
    mov [rbp - CVR_ARGS + 8], rdx
    mov [rbp - CVR_ARGS + 16], rdi
    CSTRING rdi, "<ContextVar name=%R default=%R at %p>"
    jmp .format
.no_default:
    mov [rbp - CVR_ARGS + 8], rdi
    CSTRING rdi, "<ContextVar name=%R at %p>"
.format:
    lea rsi, [rbp - CVR_ARGS]
    call str_vformat            ; err: its 0 is this function's own
    leave
    ret
END_FUNC cvar_repr

;; cvar_method_get(rdi = args, rsi = nargs) -> rax = the value, the argument,
;;   or the variable's own default
;; Fails: 0
DEF_FUNC_LOCAL cvar_method_get
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov rdi, [rdi]
    call contextvar_current
    test rax, rax
    jnz .done
    cmp r12, 2
    jb .own_default
    mov rax, [rbx + ARG1]
    INCREF_V rax, rcx
    jmp .done
.own_default:
    mov rax, [rbx]
    mov rax, [rax + PyContextVar.default]
    test rax, rax
    jz .unset
    INCREF_V rax, rcx
.done:
    pop r12
    pop rbx
    leave
    ret
.unset:
    lea rdi, [rel exc_LookupError_type]
    mov rsi, [rbx]
    call exc_new
    mov rdi, rax
    call exc_install
    RET_NULL
    jmp .done
END_FUNC cvar_method_get

;; cvar_method_set(rdi = args, rsi = nargs) -> rax = a Token
CVS_CTX   equ 8
CVS_TOKEN equ 16
CVS_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL cvar_method_set, CVS_FRAME
    push rbx
    mov rbx, rdi
    call ctx_current
    mov [rbp - CVS_CTX], rax
    mov edi, PyContextToken_size
    lea rsi, [rel contexttoken_type]
    call gc_alloc
    mov [rbp - CVS_TOKEN], rax
    mov rcx, [rbp - CVS_CTX]
    INCREF rcx
    mov [rax + PyContextToken.ctx], rcx
    mov rcx, [rbx]
    INCREF rcx
    mov [rax + PyContextToken.var], rcx
    mov qword [rax + PyContextToken.used], 0
    mov rdi, [rbx]
    call contextvar_current
    mov rdi, [rbp - CVS_TOKEN]
    mov [rdi + PyContextToken.old], rax
    call gc_track
    mov rdi, [rbx]
    mov rsi, [rbx + ARG1]
    call contextvar_store
    mov rax, [rbp - CVS_TOKEN]
    pop rbx
    leave
    ret
END_FUNC cvar_method_set

;; cvar_method_reset(rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL cvar_method_reset
    push rbx
    push r12
    mov rbx, [rdi]
    mov r12, [rdi + ARG1]
    V_TEST_PTR r12, rax
    ja .not_token
    IS_OBJ_TYPE r12, contexttoken_type
    jne .not_token
    lea rdi, [rel exc_RuntimeError_type]
    CSTRING rsi, "%R has already been used once"
    cmp qword [r12 + PyContextToken.used], 0
    jne .refuse
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "%R was created by a different ContextVar"
    cmp [r12 + PyContextToken.var], rbx
    jne .refuse
    call ctx_current
    lea rdi, [rel exc_ValueError_type]
    CSTRING rsi, "%R was created in a different Context"
    cmp [r12 + PyContextToken.ctx], rax
    jne .refuse
    mov qword [r12 + PyContextToken.used], 1
    mov rdi, rbx
    mov rsi, [r12 + PyContextToken.old]
    test rsi, rsi
    jz .remove
    call contextvar_store
    jmp .none
.remove:
    mov rdi, rax
    call ctx_own_vars
    inc qword [gs:ThreadState.ts_context_ver]
    mov rdi, rax
    mov rsi, rbx
    call dict_pop_key
    test rax, rax
    jz .absent
    DECREF_V rax, rcx
.none:
    LOAD_NONE rax
.done:
    pop r12
    pop rbx
    leave
    ret
.absent:
    lea rdi, [rel exc_LookupError_type]
    mov rsi, rbx
    call exc_new
    mov rdi, rax
    call exc_install
    jmp .fail
.not_token:
    lea rdi, [rel exc_TypeError_type]
    CSTRING rsi, "expected an instance of Token, got %R"
.refuse:
    mov rdx, r12
    call exc_format
.fail:
    RET_NULL
    jmp .done
END_FUNC cvar_method_reset

;; cvar_clear(rdi = a ContextVar) -> eax = 0
;; The name stays: it is a str, and no cycle runs through it.
DEF_FUNC_LOCAL cvar_clear
    xor eax, eax
    xchg rax, [rdi + PyContextVar.default]
    XDECREF_V rax, rcx
    xor eax, eax
    leave
    ret
END_FUNC cvar_clear

;; cvar_dealloc(rdi = a ContextVar) -> nothing
DEF_FUNC_LOCAL cvar_dealloc, 8  ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call cvar_clear
    mov rdi, [rbx + PyContextVar.name]
    call obj_decref
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC cvar_dealloc

;; cvar_traverse(rdi = a ContextVar, r14 = the visitor) -> nothing
DEF_FUNC_LOCAL cvar_traverse, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyContextVar.name]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyContextVar.default]
    VISIT_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC cvar_traverse

;; ============================================================================
;; Token
;; ============================================================================

;; token_type_new(...) -> rax = 0, always
;; Fails: 0
DEF_FUNC_LOCAL token_type_new
    mov qword [gs:ThreadState.kw_names_pending], 0
    FAIL exc_RuntimeError_type, "Tokens can only be created by ContextVars", .fail
.fail:
    RET_NULL
    leave
    ret
END_FUNC token_type_new

;; token_repr(rdi = a Token) -> rax = a str
;; Fails: 0
TKR_ARGS  equ 16
TKR_FRAME equ 16                ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL token_repr, TKR_FRAME
    mov rax, [rdi + PyContextToken.var]
    mov [rbp - TKR_ARGS], rax
    mov [rbp - TKR_ARGS + 8], rdi
    cmp qword [rdi + PyContextToken.used], 0
    CSTRING rdi, "<Token var=%R at %p>"
    je .format
    CSTRING rdi, "<Token used var=%R at %p>"
.format:
    lea rsi, [rbp - TKR_ARGS]
    call str_vformat            ; err: its 0 is this function's own
    leave
    ret
END_FUNC token_repr

;; token_get_var(rdi = a Token) -> rax = its ContextVar
DEF_FUNC_BARE_LOCAL token_get_var
    mov rax, [rdi + PyContextToken.var]
    INCREF rax
    ret
END_FUNC token_get_var

;; token_get_old_value(rdi = a Token) -> rax = what the variable held, or
;;   Token.MISSING
DEF_FUNC_BARE_LOCAL token_get_old_value
    mov rax, [rdi + PyContextToken.old]
    test rax, rax
    jz .missing
    INCREF_V rax, rcx
    ret
.missing:
    lea rax, [rel token_missing]
    ret
END_FUNC token_get_old_value

;; token_clear(rdi = a Token) -> eax = 0
DEF_FUNC_LOCAL token_clear, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    xor eax, eax
    xchg rax, [rbx + PyContextToken.old]
    XDECREF_V rax, rcx
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC token_clear

;; token_dealloc(rdi = a Token) -> nothing
DEF_FUNC_LOCAL token_dealloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call token_clear
    mov rdi, [rbx + PyContextToken.var]
    call obj_decref
    mov rdi, [rbx + PyContextToken.ctx]
    call obj_decref
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC token_dealloc

;; token_traverse(rdi = a Token, r14 = the visitor) -> nothing
DEF_FUNC_LOCAL token_traverse, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyContextToken.ctx]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyContextToken.var]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyContextToken.old]
    VISIT_V rdi, rax
    pop rbx
    leave
    ret
END_FUNC token_traverse

;; missing_repr(rdi = Token.MISSING) -> rax = a str
DEF_FUNC_LOCAL missing_repr
    CSTRING rdi, "<Token.MISSING>"
    call str_from_cstr
    leave
    ret
END_FUNC missing_repr

;; ============================================================================
;; The module
;; ============================================================================

;; cv_copy_context(rdi = args, rsi = nargs) -> rax = a copy of the current one
DEF_FUNC_LOCAL cv_copy_context
    call ctx_current
    mov rdi, rax
    call ctx_copy
    leave
    ret
END_FUNC cv_copy_context

;; cv_ready() -> nothing
;; Fill in the three types' dicts.
DEF_FUNC_LOCAL cv_ready, 8      ; + 1 push = 16, 16-aligned
    push rbx
    call dict_new
    mov rbx, rax
    ADD_DUNDER mn___getitem__, pycontext_method_getitem, 2
    ADD_FN_N mn___contains__, generic_method_contains, 2, 2
    ADD_DUNDER mn___len__, pycontext_method_len, 1
    ADD_DUNDER mn___iter__, pycontext_method_iter, 1
    ADD_DUNDER mn___lt__, pycontext_method_lt, 2
    ADD_DUNDER mn___le__, pycontext_method_le, 2
    ADD_DUNDER mn___eq__, pycontext_method_eq, 2
    ADD_DUNDER mn___ne__, pycontext_method_ne, 2
    ADD_DUNDER mn___gt__, pycontext_method_gt, 2
    ADD_DUNDER mn___ge__, pycontext_method_ge, 2
    ADD_FN_N cv_n_get, ctx_method_get, 2, 3
    ADD_FN_N cv_n_items, ctx_method_items, 1, 1
    ADD_FN_N cv_n_keys, ctx_method_keys, 1, 1
    ADD_FN_N cv_n_values, ctx_method_values, 1, 1
    ADD_FN_N cv_n_copy, ctx_method_copy, 1, 1
    ADD_FN_NK cv_n_run, ctx_method_run, 1, -1
    mov rdi, rbx
    lea rsi, [rel mn___hash__]
    call dict_add_none
    lea rdi, [rel pycontext_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    mov esi, SL_NEW
    call type_add_slots

    call dict_new
    mov rbx, rax
    ADD_DUNDER mn___repr__, contextvar_method_repr, 1
    ADD_DUNDER mn___hash__, contextvar_method_hash, 1
    ADD_FN_N cv_n_get, cvar_method_get, 1, 2
    ADD_FN_N cv_n_set, cvar_method_set, 2, 2
    ADD_FN_N cv_n_reset, cvar_method_reset, 2, 2
    mov rdi, rbx
    call add_class_getitem
    mov rdi, rbx
    lea rsi, [rel cv_n_name]
    mov edx, PyContextVar.name
    lea rcx, [rel contextvar_type]
    mov r8d, MD_OBJECT_RO
    call dict_add_member
    lea rdi, [rel contextvar_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    mov esi, SL_NEW
    call type_add_slots

    call dict_new
    mov rbx, rax
    ADD_DUNDER mn___repr__, contexttoken_method_repr, 1
    mov rdi, rbx
    lea rsi, [rel mn___hash__]
    call dict_add_none
    mov rdi, rbx
    call add_class_getitem
    mov rdi, rbx
    lea rsi, [rel cv_n_var]
    lea rdx, [rel token_get_var]
    xor ecx, ecx
    call dict_add_getset
    mov rdi, rbx
    lea rsi, [rel cv_n_old_value]
    lea rdx, [rel token_get_old_value]
    xor ecx, ecx
    call dict_add_getset
    lea rdi, [rel cv_n_MISSING]
    lea rsi, [rel token_missing]
    mov rdx, rbx
    call core_publish
    lea rdi, [rel contexttoken_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    mov esi, SL_NEW
    call type_add_slots

    call dict_new
    mov rbx, rax
    ADD_DUNDER mn___repr__, tokenmissing_method_repr, 1
    lea rdi, [rel tokenmissing_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop rbx
    leave
    ret
END_FUNC cv_ready

;; contextvars_module_create() -> rax = the _contextvars module
DEF_FUNC contextvars_module_create
    push rbx
    push r12
    call cv_ready
    call dict_new
    mov rbx, rax
    ADD_FN_N cv_n_copy_context, cv_copy_context, 0, 0
    CSTRING rdi, "Context"
    lea rsi, [rel pycontext_type]
    mov rdx, rbx
    call core_publish
    CSTRING rdi, "ContextVar"
    lea rsi, [rel contextvar_type]
    mov rdx, rbx
    call core_publish
    CSTRING rdi, "Token"
    lea rsi, [rel contexttoken_type]
    mov rdx, rbx
    call core_publish
    CSTRING rdi, "__doc__"
    CSTRING rsi, "Context Variables"
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "_contextvars"
    call str_from_cstr_heap
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call module_new
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC contextvars_module_create

section .data
align 8
ctx_iter_types: dq ctx_keys_iter_type, ctx_values_iter_type, ctx_items_iter_type
ctx_iter_sequence:
    dq ctx_iter_len             ; sq_length
    times PySequenceMethods_size / 8 - 1 dq 0

%macro CTX_ITER_TYPE 2          ; type, its name
TYPE_BEGIN %1, %2, PyDictIterObject_size
    TYPE_SLOT tp_dealloc, dict_iter_dealloc
    TYPE_SLOT tp_iter, iter_self
    TYPE_SLOT tp_iternext, dict_iter_next
    TYPE_SLOT tp_as_sequence, ctx_iter_sequence
    TYPE_SLOT tp_flags, TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL
    TYPE_SLOT tp_traverse, iter_traverse_one
    TYPE_SLOT tp_clear, iter_clear_one
TYPE_END
%endmacro
CTX_ITER_TYPE ctx_keys_iter_type, cv_tn_keys
CTX_ITER_TYPE ctx_values_iter_type, cv_tn_values
CTX_ITER_TYPE ctx_items_iter_type, cv_tn_items

TYPE_BEGIN pycontext_type, cv_tn_context, PyContext_size
    TYPE_SLOT tp_dealloc, ctx_dealloc
    TYPE_SLOT tp_hash, hash_not_implemented
    TYPE_SLOT tp_richcompare, ctx_richcompare
    TYPE_SLOT tp_iter, ctx_iter
    TYPE_SLOT tp_new, ctx_type_new
    TYPE_SLOT tp_as_sequence, ctx_sequence
    TYPE_SLOT tp_as_mapping, ctx_mapping
    TYPE_SLOT tp_flags, TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL
    TYPE_SLOT tp_traverse, ctx_traverse
    TYPE_SLOT tp_clear, ctx_clear_gc
TYPE_END

TYPE_BEGIN contextvar_type, cv_tn_var, PyContextVar_size
    TYPE_SLOT tp_dealloc, cvar_dealloc
    TYPE_SLOT tp_repr, cvar_repr
    TYPE_SLOT tp_hash, cvar_hash
    TYPE_SLOT tp_new, cvar_type_new
    TYPE_SLOT tp_flags, TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL
    TYPE_SLOT tp_traverse, cvar_traverse
    TYPE_SLOT tp_clear, cvar_clear
TYPE_END

TYPE_BEGIN contexttoken_type, cv_tn_token, PyContextToken_size
    TYPE_SLOT tp_dealloc, token_dealloc
    TYPE_SLOT tp_repr, token_repr
    TYPE_SLOT tp_hash, hash_not_implemented
    TYPE_SLOT tp_new, token_type_new
    TYPE_SLOT tp_flags, TYPE_FLAG_HAVE_GC | TYPE_FLAG_FINAL
    TYPE_SLOT tp_traverse, token_traverse
    TYPE_SLOT tp_clear, token_clear
TYPE_END

TYPE_BEGIN tokenmissing_type, cv_tn_missing, PyObject_size
    TYPE_SLOT tp_repr, missing_repr
    TYPE_SLOT tp_flags, TYPE_FLAG_FINAL
TYPE_END

align 8
token_missing:
istruc PyObject
    at PyObject.ob_ref_local, dq 0x00000000FFFFFFFF ; immortal
    at PyObject.ob_type, dq tokenmissing_type
iend

align 8
ctx_sequence:
istruc PySequenceMethods
    at PySequenceMethods.sq_contains, dq ctx_contains
iend
ctx_mapping:
istruc PyMappingMethods
    at PyMappingMethods.mp_length, dq ctx_len
    at PyMappingMethods.mp_subscript, dq context_subscript
iend

section .rodata
CLINIC_SPEC cvar_spec, "ContextVar", 1, 1, 1, 1, "default"

cv_tn_context:     db "_contextvars.Context", 0
cv_tn_keys:   db "keys", 0
cv_tn_values: db "values", 0
cv_tn_items:  db "items", 0
cv_tn_var:         db "_contextvars.ContextVar", 0
cv_tn_token:       db "_contextvars.Token", 0
cv_tn_missing:     db "Token.MISSING", 0
cv_n_get:          db "get", 0
cv_n_items:        db "items", 0
cv_n_keys:         db "keys", 0
cv_n_values:       db "values", 0
cv_n_copy:         db "copy", 0
cv_n_run:          db "run", 0
cv_n_set:          db "set", 0
cv_n_reset:        db "reset", 0
cv_n_name:         db "name", 0
cv_n_var:          db "var", 0
cv_n_old_value:    db "old_value", 0
cv_n_MISSING:      db "MISSING", 0
cv_n_copy_context: db "copy_context", 0
