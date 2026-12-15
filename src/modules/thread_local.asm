; thread_local.asm - native `_thread._local` and `_thread._localdummy`
;
; Implements CPython's thread-local storage types natively so `_thread._local`
; is an immutable, subclassable, GC-tracked, weakrefable builtin type with
; per-thread dict isolation, lazy subclass __init__ re-invocation, data
; descriptor / __slots__ precedence, read-only __dict__, and deterministic
; cleanup on both thread exit and _local deletion/collection.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"

extern ap_malloc
extern ap_free
extern ap_strcmp
extern snprintf
extern obj_decref
extern obj_incref
extern obj_call_n
extern obj_richcompare_bool
extern obj_is_true
extern dict_new
extern dict_get
extern dict_set
extern dict_del
extern dict_del_opt
extern dict_set_str
extern tuple_new
extern str_type
extern str_intern_cstr
extern str_from_cstr_heap
extern type_type
extern type_call
extern type_is_subtype
extern type_stamp_methods
extern type_lookup_cached
extern type_defines_dunder
extern dunder_lookup
extern descr_alloc
extern gc_track
extern gc_untrack
extern gc_dealloc
extern gc_visit_child
extern gc_visit_inst_dict
extern weakref_type
extern weakref_clear_for
extern ref_deref
extern getset_descr_type
extern builtin_func_new
extern add_new_staticmethod
extern add_method_to_dict_checked
extern set_no_attribute
extern set_exception
extern exc_TypeError_type
extern exc_AttributeError_type
extern init_dunder_cstr
extern tstate_list_head
extern tstate_list_lock
extern rt_mutex_lock
extern rt_mutex_unlock

struc PyThreadLocalObject
    OB_HEAD                         ; 24 bytes
    .args:          resq 1          ; +24: PyTupleObject* (all passed pos+kw vals)
    .kwnames:       resq 1          ; +32: PyTupleObject* (kw names) or 0
    .key:           resq 1          ; +40: PyStrObject* ("thread.local.%lu")
    .dummies:       resq 1          ; +48: PyDictObject* (weakref(dummy) -> ldict)
    .wr_callback:   resq 1          ; +56: bound PyBuiltinObject* (_localdummy_destroyed)
endstruc                            ; 64 bytes

struc PyLocalDummyObject
    OB_HEAD                         ; 24 bytes
    .localdict:     resq 1          ; +24: PyDictObject*
endstruc                            ; 32 bytes

section .data
align 8
tl_key_seq: dq 0

section .text

;; ============================================================================
;; tloc_clear_exc() -> void (clears ThreadState.current_exception)
;; ============================================================================
DEF_FUNC_LOCAL tloc_clear_exc
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    XDECREF_V rdi, rcx
    leave
    ret
END_FUNC tloc_clear_exc

;; ============================================================================
;; tloc_is_dict_key(rdi = name Value) -> rax = 1 if == "__dict__", 0 no, -1 err
;; Fast-paths exact str; falls back to PyObject_RichCompareBool matching CPython.
;; Fails: -1
;; ============================================================================
DEF_FUNC_LOCAL tloc_is_dict_key, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    V_TEST_PTR rbx, rax
    ja .slow
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, str_type
    jne .slow
    lea rdi, [rbx + PyStrObject.data]
    lea rsi, [rel tloc_s_dunder_dict]
    call ap_strcmp
    test eax, eax
    setz al
    movzx eax, al
    pop rbx
    leave
    ret
.slow:
    lea rdi, [rel tloc_s_dunder_dict]
    call str_intern_cstr
    mov rdi, rbx
    mov rsi, rax
    mov edx, PY_EQ
    call obj_richcompare_bool       ; err: -1 propagated directly
    pop rbx
    leave
    ret
END_FUNC tloc_is_dict_key

;; ============================================================================
;; tloc_check_str_name(rdi = name Value) -> eax = 1 if str/subclass, 0 (TypeError)
;; Fails: 0
;; ============================================================================
DEF_FUNC_LOCAL tloc_check_str_name
    V_TEST_PTR rdi, rax
    ja .bad
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .ok
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jnz .ok
.bad:
    SET_EXC exc_TypeError_type, "attribute name must be string"
    RET_NULL
    leave
    ret
.ok:
    mov eax, 1
    leave
    ret
END_FUNC tloc_check_str_name

;; ============================================================================
;; local_get_tdict() -> rax = borrowed PyDictObject* (never NULL)
;; Lazily creates current thread's ThreadState.ts_dict under tstate_list_lock
;; so local_clear() can safely snapshot every live thread's ts_dict.
;; ============================================================================
DEF_FUNC_LOCAL local_get_tdict, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rax, [gs:ThreadState.ts_dict]
    test rax, rax
    jnz .have
    call dict_new
    mov rbx, rax
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov [gs:ThreadState.ts_dict], rbx
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock
    mov rax, rbx
.have:
    pop rbx
    leave
    ret
END_FUNC local_get_tdict

;; ============================================================================
;; localdummy_dealloc(rdi = PyLocalDummyObject*) -> void
;; localdict is a BORROWED reference owned solely by local->dummies (matching
;; CPython's localdummyobject) so reference cycles through a _local collect.
;; ============================================================================
DEF_FUNC_LOCAL localdummy_dealloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call weakref_clear_for
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC localdummy_dealloc

;; ============================================================================
;; localdummy_destroyed(rdi = args, rsi = nargs) -> rax = None
;; Weakref callback bound to weakref(local): removes dead dummy's entry from
;; local->dummies so exited threads never leak dict entries.
;; args[0] = weakref(local), args[1] = dead weakref(dummy)
;; Fails: 0
;; ============================================================================
LDD_WR    equ 8
LDD_FRAME equ 16                    ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL localdummy_destroyed, LDD_FRAME
    push rbx
    push r12
    mov rax, [rdi + ARG1]           ; dead weakref(dummy)
    mov [rbp - LDD_WR], rax
    mov rdi, [rdi + ARG0]           ; weakref(local)
    call ref_deref                  ; returns owned local or None
    mov rbx, rax
    IS_NONE rbx
    je .done_none
    mov r12, [rbx + PyThreadLocalObject.dummies]
    test r12, r12
    jz .drop_self
    INCREF r12
    mov rdi, r12
    mov rsi, [rbp - LDD_WR]
    call dict_del_opt               ; err: checked below (clears exception)
    test rax, rax
    jns .drop_dummies
    call tloc_clear_exc
.drop_dummies:
    mov rdi, r12
    call obj_decref
.drop_self:
    mov rdi, rbx
    call obj_decref
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
.done_none:
    DECREF_V rbx, rcx
    RET_NONE
    pop r12
    pop rbx
    leave
    ret
END_FUNC localdummy_destroyed

;; ============================================================================
;; local_create_dummy(rdi = PyThreadLocalObject*) -> rax = owned ldict or 0
;; Creates a new per-thread dict + _localdummy, links weakref into self->dummies
;; and inserts dummy into current thread's ts_dict under self->key.
;; Fails: 0
;; ============================================================================
LCD_LDICT equ 8
LCD_DUMMY equ 16
LCD_WR    equ 24
LCD_ARGV  equ 40                    ; 2-element argv at -40..-24
LCD_FRAME equ 48                    ; + 2 pushes = 64, 16-aligned
DEF_FUNC_LOCAL local_create_dummy, LCD_FRAME
    push rbx
    push r12
    mov rbx, rdi                    ; self
    mov qword [rbp - LCD_LDICT], 0
    mov qword [rbp - LCD_DUMMY], 0
    mov qword [rbp - LCD_WR], 0

    call local_get_tdict
    mov r12, rax                    ; tdict (borrowed)

    call dict_new
    mov [rbp - LCD_LDICT], rax

    mov edi, PyLocalDummyObject_size
    call ap_malloc
    INIT_OBJ_RC rax
    lea rcx, [rel thread_localdummy_type]
    mov [rax + PyObject.ob_type], rcx
    mov [rbp - LCD_DUMMY], rax
    mov rcx, [rbp - LCD_LDICT]
    mov [rax + PyLocalDummyObject.localdict], rcx   ; borrowed ref!

    ; wr = weakref.ref(dummy, self->wr_callback)
    mov rax, [rbp - LCD_DUMMY]
    mov [rbp - LCD_ARGV], rax
    mov rax, [rbx + PyThreadLocalObject.wr_callback]
    mov [rbp - LCD_ARGV + 8], rax
    lea rdi, [rel weakref_type]
    lea rsi, [rbp - LCD_ARGV]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - LCD_WR], rax

    ; self->dummies[wr] = ldict
    mov rdi, [rbx + PyThreadLocalObject.dummies]
    mov rsi, rax
    mov rdx, [rbp - LCD_LDICT]
    call dict_set
    ERR_M1 .fail

    ; Release our wr reference (self->dummies holds it now)
    mov rdi, [rbp - LCD_WR]
    mov qword [rbp - LCD_WR], 0
    call obj_decref

    ; tdict[self->key] = dummy
    mov rdi, r12
    mov rsi, [rbx + PyThreadLocalObject.key]
    mov rdx, [rbp - LCD_DUMMY]
    call dict_set
    ERR_M1 .fail

    ; Release our dummy reference (tdict holds it now); return owned ldict
    mov rdi, [rbp - LCD_DUMMY]
    mov qword [rbp - LCD_DUMMY], 0
    call obj_decref

    mov rax, [rbp - LCD_LDICT]
    pop r12
    pop rbx
    leave
    ret

.fail:
    mov rdi, [rbp - LCD_WR]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - LCD_DUMMY]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - LCD_LDICT]
    XDECREF_V rdi, rcx
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC local_create_dummy

;; ============================================================================
;; local_ldict(rdi = PyThreadLocalObject*) -> rax = owned ldict or 0
;; Returns current thread's dict for self, creating it (and calling subclass
;; __init__ if overridden) on first access in this thread.
;; Fails: 0
;; ============================================================================
LLD_TDICT equ 8
LLD_LDICT equ 16
LLD_INIT  equ 24
LLD_FRAME equ 32                    ; + 2 pushes = 48, 16-aligned
DEF_FUNC_LOCAL local_ldict, LLD_FRAME
    push rbx
    push r12
    mov rbx, rdi                    ; self

    call local_get_tdict
    mov [rbp - LLD_TDICT], rax

    mov rdi, rax
    mov rsi, [rbx + PyThreadLocalObject.key]
    call dict_get
    ERR_PENDING .fail
    test rax, rax
    jz .create
    ; rax = owned dummy
    mov r12, [rax + PyLocalDummyObject.localdict]
    INCREF r12
    mov rdi, rax
    call obj_decref
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.create:
    mov rdi, rbx
    call local_create_dummy
    ERR_NULL .fail
    mov [rbp - LLD_LDICT], rax

    ; If type(self) overrides __init__, invoke it with saved (args, kwnames).
    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel init_dunder_cstr]
    mov edx, PyTypeObject.tp_init
    call type_defines_dunder
    test eax, eax
    jz .ret_ldict

    mov rdi, [rbx + PyObject.ob_type]
    lea rsi, [rel init_dunder_cstr]
    call dunder_lookup
    V_TEST_PTR rax, rcx
    ja .ret_ldict
    mov [rbp - LLD_INIT], rax

    ; Bind descriptor if it has tp_descr_get (normal Python def __init__)
    mov rcx, [rax + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_descr_get]
    test r12, r12
    jz .call_init
    mov rdi, rax
    mov rsi, rbx
    mov rdx, [rbx + PyObject.ob_type]
    call r12
    push rax
    sub rsp, 8
    mov rdi, [rbp - LLD_INIT]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .init_failed
    mov [rbp - LLD_INIT], rax

.call_init:
    mov r12, [rbx + PyThreadLocalObject.args]
    mov rax, [rbx + PyThreadLocalObject.kwnames]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, [rbp - LLD_INIT]
    mov rsi, [r12 + PyTupleObject.ob_item]
    mov rdx, [r12 + PyTupleObject.ob_size]
    call obj_call_n                 ; err: ERR_NULL right after releasing init
    mov qword [gs:ThreadState.kw_names_pending], 0
    push rax
    sub rsp, 8
    mov rdi, [rbp - LLD_INIT]
    call obj_decref
    add rsp, 8
    pop rax
    ERR_NULL .init_failed
    DECREF_V rax, rcx

.ret_ldict:
    mov rax, [rbp - LLD_LDICT]
    pop r12
    pop rbx
    leave
    ret

.init_failed:
    ; Drop key from tdict so the next attribute access retries __init__.
    ; Preserve the active exception while deleting the key.
    mov r12, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    mov rdi, [rbp - LLD_TDICT]
    mov rsi, [rbx + PyThreadLocalObject.key]
    call dict_del_opt               ; err: checked below (clears exception)
    test rax, rax
    jns .restore_exc
    call tloc_clear_exc
.restore_exc:
    mov [gs:ThreadState.current_exception], r12
    mov rdi, [rbp - LLD_LDICT]
    call obj_decref
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC local_ldict

;; ============================================================================
;; local_traverse(rdi = PyThreadLocalObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL local_traverse, 8    ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov rdi, [rbx + PyThreadLocalObject.args]
    VISIT_PTR rdi
    mov rdi, [rbx + PyThreadLocalObject.kwnames]
    VISIT_PTR rdi
    mov rdi, [rbx + PyThreadLocalObject.dummies]
    VISIT_PTR rdi

    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    VISIT_PTR rax
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PyThreadLocalObject_size
.vt_loop:
    cmp r13, r12
    jae .done
    mov rcx, [rbx + PyObject.ob_type]
    cmp r13, [rcx + PyTypeObject.tp_dictoffset]
    je .vt_dict
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    jmp .vt_next
.vt_dict:
    mov rdi, [rbx + r13]
    call gc_visit_inst_dict
.vt_next:
    add r13, 8
    jmp .vt_loop
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC local_traverse

;; local_clear(rdi = PyThreadLocalObject*) -> eax = 0
;; Idempotent: called by GC, local_dealloc, and descr_sub_dealloc.
LC_CAP   equ 8
LC_LEN   equ 16
LC_BUF   equ 24
LC_SBUF  equ 536                    ; 64-entry inline stack buffer (512 bytes)
LC_FRAME equ 536                    ; + 3 pushes = 560, 16-aligned
DEF_FUNC_LOCAL local_clear, LC_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov rax, [rbx + PyThreadLocalObject.args]
    mov qword [rbx + PyThreadLocalObject.args], 0
    XDECREF_V rax, rcx

    mov rax, [rbx + PyThreadLocalObject.kwnames]
    mov qword [rbx + PyThreadLocalObject.kwnames], 0
    XDECREF_V rax, rcx

    mov rax, [rbx + PyThreadLocalObject.dummies]
    mov qword [rbx + PyThreadLocalObject.dummies], 0
    XDECREF_V rax, rcx

    mov rax, [rbx + PyThreadLocalObject.wr_callback]
    mov qword [rbx + PyThreadLocalObject.wr_callback], 0
    XDECREF_V rax, rcx

    ; Snapshot all live threads' ts_dict pointers under tstate_list_lock, then
    ; unlock BEFORE mutating/decref'ing dicts (avoids lock-order deadlocks if
    ; freeing a dummy runs Python __del__ that spawns/exits threads).
    mov r12, [rbx + PyThreadLocalObject.key]
    test r12, r12
    jz .clear_tail
    INCREF r12

    lea rax, [rbp - LC_SBUF]
    mov [rbp - LC_BUF], rax
    mov qword [rbp - LC_CAP], 64
    mov qword [rbp - LC_LEN], 0

    lea rdi, [rel tstate_list_lock]
    call rt_mutex_lock
    mov r13, [rel tstate_list_head]
.snap_loop:
    test r13, r13
    jz .snap_done
    mov rax, [r13 + ThreadState.ts_dict]
    test rax, rax
    jz .snap_next
    mov rcx, [rbp - LC_LEN]
    cmp rcx, [rbp - LC_CAP]
    jae .snap_next                  ; guard against >64 simultaneous threads
    INCREF rax
    mov rdx, [rbp - LC_BUF]
    mov [rdx + rcx*8], rax
    inc qword [rbp - LC_LEN]
.snap_next:
    mov r13, [r13 + ThreadState.ts_next]
    jmp .snap_loop
.snap_done:
    lea rdi, [rel tstate_list_lock]
    call rt_mutex_unlock

    xor r13d, r13d
.pop_loop:
    cmp r13, [rbp - LC_LEN]
    jae .pop_done
    mov rdx, [rbp - LC_BUF]
    mov rdi, [rdx + r13*8]
    push rdi
    sub rsp, 8
    mov rsi, r12
    call dict_del_opt               ; err: checked below (clears exception)
    test rax, rax
    jns .pop_ok
    call tloc_clear_exc
.pop_ok:
    add rsp, 8
    pop rdi
    call obj_decref
    inc r13
    jmp .pop_loop
.pop_done:
    mov rdi, r12
    call obj_decref

.clear_tail:
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PyThreadLocalObject_size
.tail_loop:
    cmp r13, r12
    jae .done
    mov rax, [rbx + r13]
    mov qword [rbx + r13], 0
    XDECREF_V rax, rcx
    add r13, 8
    jmp .tail_loop
.done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC local_clear

;; local_dealloc(rdi = PyThreadLocalObject*) -> void
DEF_FUNC_LOCAL local_dealloc, 8     ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call weakref_clear_for
    mov rdi, rbx
    call gc_untrack
    mov rdi, rbx
    call local_clear
    mov rax, [rbx + PyThreadLocalObject.key]
    mov qword [rbx + PyThreadLocalObject.key], 0
    XDECREF_V rax, rcx
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC local_dealloc

;; ============================================================================
;; local_new(rdi = args, rsi = nargs) -> rax = PyThreadLocalObject* or 0
;; _thread._local.__new__(cls, *args, **kwargs)
;; Fails: 0
;; ============================================================================
LN_ARGS   equ 8
LN_NARGS  equ 16
LN_CLS    equ 24
LN_KWN    equ 32
LN_TUP    equ 40
LN_ARGV   equ 56                    ; 1-element argv at -56
LN_BUF    equ 120                   ; 64-byte key buffer at -120..-56
LN_FRAME  equ 128                   ; + 2 pushes = 144, 16-aligned
DEF_FUNC_LOCAL local_new, LN_FRAME
    push rbx
    push r12
    mov [rbp - LN_ARGS], rdi
    mov [rbp - LN_NARGS], rsi
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - LN_KWN], rax

    cmp rsi, 1
    jl .no_cls
    mov rbx, [rdi + ARG0]
    V_TEST_PTR rbx, rax
    ja .bad_cls
    mov rax, [rbx + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_METATYPE
    jz .bad_cls
    mov rdi, rbx
    lea rsi, [rel thread_local_type]
    call type_is_subtype
    test eax, eax
    jz .not_sub
    mov [rbp - LN_CLS], rbx

    ; If cls does not override __init__, reject any positional or keyword args.
    cmp qword [rbp - LN_NARGS], 1
    jbe .args_ok
    mov rdi, rbx
    lea rsi, [rel init_dunder_cstr]
    mov edx, PyTypeObject.tp_init
    call type_defines_dunder
    test eax, eax
    jz .no_init_args

.args_ok:
    mov rdi, rbx
    lea rsi, [rel thread_local_type]
    mov edx, PyThreadLocalObject_size
    call descr_alloc
    mov r12, rax
    xor eax, eax
    mov [r12 + PyThreadLocalObject.args], rax
    mov [r12 + PyThreadLocalObject.kwnames], rax
    mov [r12 + PyThreadLocalObject.key], rax
    mov [r12 + PyThreadLocalObject.dummies], rax
    mov [r12 + PyThreadLocalObject.wr_callback], rax

    ; Save args[1..nargs-1] as a tuple
    mov rdi, [rbp - LN_NARGS]
    dec rdi
    call tuple_new
    mov [r12 + PyThreadLocalObject.args], rax
    mov rcx, [rbp - LN_NARGS]
    dec rcx
    test rcx, rcx
    jz .save_kw
    mov rdx, [rax + PyTupleObject.ob_item]
    mov rsi, [rbp - LN_ARGS]
    add rsi, 8                      ; skip cls
    xor ebx, ebx
.copy_args:
    mov rax, [rsi + rbx*8]
    INCREF_V rax, r8
    mov [rdx + rbx*8], rax
    inc rbx
    cmp rbx, rcx
    jb .copy_args

.save_kw:
    mov rax, [rbp - LN_KWN]
    test rax, rax
    jz .make_key
    INCREF rax
    mov [r12 + PyThreadLocalObject.kwnames], rax

.make_key:
    mov eax, 1
    lock xadd [rel tl_key_seq], rax
    inc rax
    lea rdi, [rbp - LN_BUF]
    mov esi, 64
    lea rdx, [rel tloc_key_fmt]
    mov rcx, rax
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rbp - LN_BUF]
    call str_from_cstr_heap
    mov [r12 + PyThreadLocalObject.key], rax

    call dict_new
    mov [r12 + PyThreadLocalObject.dummies], rax

    ; Create weakref(self) and bind it to localdummy_destroyed callback
    mov [rbp - LN_ARGV], r12
    lea rdi, [rel weakref_type]
    lea rsi, [rbp - LN_ARGV]
    mov edx, 1
    call obj_call_n
    ERR_NULL .err_self
    mov rbx, rax                    ; owned wr(self)

    lea rdi, [rel localdummy_destroyed]
    lea rsi, [rel tloc_n_destroyed]
    call builtin_func_new
    mov [rax + PyBuiltinObject.func_self], rbx  ; transfers wr ref
    mov qword [rax + PyBuiltinObject.min_args], 2
    mov qword [rax + PyBuiltinObject.max_args], 2
    mov [r12 + PyThreadLocalObject.wr_callback], rax

    ; Pre-create dummy for the creating thread so type_call -> __init__
    ; does not re-trigger __init__ on its own first attribute access.
    mov rdi, r12
    call local_create_dummy
    ERR_NULL .err_self
    mov rdi, rax
    call obj_decref

    CMP_SYM qword [rbp - LN_CLS], thread_local_type
    jne .done
    mov rdi, r12
    call gc_track
.done:
    mov rax, r12
    pop r12
    pop rbx
    leave
    ret

.err_self:
    mov rdi, r12
    call obj_decref
    jmp .fail
.no_init_args:
    SET_EXC exc_TypeError_type, "Initialization arguments are not supported"
    jmp .fail
.no_cls:
    SET_EXC exc_TypeError_type, "_thread._local.__new__(): not enough arguments"
    jmp .fail
.bad_cls:
    SET_EXC exc_TypeError_type, "_thread._local.__new__(X): X is not a type object"
    jmp .fail
.not_sub:
    SET_EXC exc_TypeError_type, "_thread._local.__new__(X): X is not a subtype of _thread._local"
.fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC local_new

;; ============================================================================
;; local_getattr(rdi = self, rsi = name Value) -> rax = owned Value or 0
;; Fails: 0
;; ============================================================================
LGA_DESCR equ 8
LGA_LDICT equ 16
LGA_FRAME equ 24                    ; + 3 pushes = 48, 16-aligned
DEF_FUNC_LOCAL local_getattr, LGA_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi                    ; self
    mov r12, rsi                    ; name
    mov qword [rbp - LGA_DESCR], 0

    mov rdi, rbx
    call local_ldict
    ERR_NULL .fail
    mov [rbp - LGA_LDICT], rax

    ; Special case: name == "__dict__" returns this thread's ldict
    mov rdi, r12
    call tloc_is_dict_key
    ERR_M1 .fail_drop
    test eax, eax
    jz .check_name_str
    mov rax, [rbp - LGA_LDICT]      ; transfer owned ldict ref
    pop r13
    pop r12
    pop rbx
    leave
    ret
.check_name_str:
    mov rdi, r12
    call tloc_check_str_name
    ERR_NULL .fail_drop

.lookup_mro:
    ; Step 1: check class MRO for a data descriptor (takes priority over ldict)
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, r12
    call type_lookup_cached
    V_TEST_PTR rax, rdx
    ja .check_ldict
    mov [rbp - LGA_DESCR], rax
    mov r13, rax
    mov rcx, [r13 + PyObject.ob_type]
    cmp qword [rcx + PyTypeObject.tp_descr_set], 0
    je .check_ldict
    IS_TYPE rcx, getset_descr_type
    jne .call_data_descr
    test qword [r13 + PyGetSetDescrObject.gs_flags], GS_LAYOUT
    jnz .check_ldict
.call_data_descr:
    mov rax, [rcx + PyTypeObject.tp_descr_get]
    test rax, rax
    jz .ret_descr
    mov rdi, r13
    mov rsi, rbx
    mov rdx, [rbx + PyObject.ob_type]
    call rax                        ; err: returned after cleanup
    push rax
    sub rsp, 8
    mov rdi, [rbp - LGA_DESCR]
    call obj_decref
    mov rdi, [rbp - LGA_LDICT]
    call obj_decref
    add rsp, 8
    pop rax
    pop r13
    pop r12
    pop rbx
    leave
    ret

.check_ldict:
    ; Step 2: check thread-local dict
    mov rdi, [rbp - LGA_LDICT]
    mov rsi, r12
    call dict_get
    ERR_PENDING .fail_drop
    test rax, rax
    jz .fallback_descr
    ; Found in ldict
    push rax
    sub rsp, 8
    mov rdi, [rbp - LGA_DESCR]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - LGA_LDICT]
    call obj_decref
    add rsp, 8
    pop rax
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fallback_descr:
    ; Step 3: non-data descriptor or plain class attribute from MRO
    mov r13, [rbp - LGA_DESCR]
    test r13, r13
    jz .not_found
    mov rcx, [r13 + PyObject.ob_type]
    mov rax, [rcx + PyTypeObject.tp_descr_get]
    test rax, rax
    jz .ret_descr
    mov rdi, r13
    mov rsi, rbx
    mov rdx, [rbx + PyObject.ob_type]
    call rax                        ; err: returned after cleanup
    push rax
    sub rsp, 8
    mov rdi, r13
    call obj_decref
    mov rdi, [rbp - LGA_LDICT]
    call obj_decref
    add rsp, 8
    pop rax
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ret_descr:
    mov rdi, [rbp - LGA_LDICT]
    call obj_decref
    mov rax, r13
    pop r13
    pop r12
    pop rbx
    leave
    ret

.not_found:
    mov rdi, [rbp - LGA_LDICT]
    call obj_decref
    mov rdi, rbx
    mov rsi, r12
    call set_no_attribute
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fail_drop:
    mov rdi, [rbp - LGA_DESCR]
    XDECREF_V rdi, rcx
    mov rdi, [rbp - LGA_LDICT]
    call obj_decref
.fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC local_getattr

;; ============================================================================
;; local_setattr(rdi = self, rsi = name Value, rdx = val Value or 0) -> rax = 0 or -1
;; Fails: -1
;; ============================================================================
LSA_LDICT equ 8
LSA_BUF   equ 200                   ; 192-byte error buffer at -200..-8
LSA_FRAME equ 208                   ; + 4 pushes = 240, 16-aligned
DEF_FUNC_LOCAL local_setattr, LSA_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi                    ; self
    mov r12, rsi                    ; name
    mov r13, rdx                    ; value (0 = delete)

    mov rdi, rbx
    call local_ldict
    ERR_NULL .fail
    mov [rbp - LSA_LDICT], rax

    ; __dict__ is read-only (both set and delete raise AttributeError)
    mov rdi, r12
    call tloc_is_dict_key
    ERR_M1 .fail_drop_ldict
    test eax, eax
    jz .sa_check_str
    mov rdi, [rbp - LSA_LDICT]
    call obj_decref
    mov rax, [rbx + PyObject.ob_type]
    mov rcx, [rax + PyTypeObject.tp_name]
    lea rdi, [rbp - LSA_BUF]
    mov esi, 192
    lea rdx, [rel tloc_err_ro_dict]
    xor eax, eax
    call snprintf wrt ..plt
    lea rdi, [rel exc_AttributeError_type]
    lea rsi, [rbp - LSA_BUF]
    call set_exception
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.sa_check_str:
    mov rdi, r12
    call tloc_check_str_name
    ERR_NULL .fail_drop_ldict

.check_descr:
    ; Check MRO for a data descriptor (excluding GS_LAYOUT __dict__/__weakref__)
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, r12
    call type_lookup_cached
    V_TEST_PTR rax, rdx
    ja .use_ldict
    mov r14, rax
    mov rcx, [r14 + PyObject.ob_type]
    mov rax, [rcx + PyTypeObject.tp_descr_set]
    test rax, rax
    jz .drop_descr
    IS_TYPE rcx, getset_descr_type
    jne .call_descr_set
    test qword [r14 + PyGetSetDescrObject.gs_flags], GS_LAYOUT
    jnz .drop_descr
.call_descr_set:
    mov rdi, r14
    mov rsi, rbx
    mov rdx, r13
    call rax                        ; err: status returned after cleanup
    push rax
    sub rsp, 8
    mov rdi, r14
    call obj_decref
    mov rdi, [rbp - LSA_LDICT]
    call obj_decref
    add rsp, 8
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.drop_descr:
    mov rdi, r14
    call obj_decref

.use_ldict:
    test r13, r13
    jz .do_del
    mov rdi, [rbp - LSA_LDICT]
    mov rsi, r12
    mov rdx, r13
    call dict_set                   ; err: status returned after decref
    push rax
    sub rsp, 8
    mov rdi, [rbp - LSA_LDICT]
    call obj_decref
    add rsp, 8
    pop rax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.do_del:
    mov rdi, [rbp - LSA_LDICT]
    mov rsi, r12
    call dict_del                   ; err: checked below (KeyError -> AttributeError)
    test rax, rax
    jns .del_ok
    ; Convert KeyError to AttributeError
    call tloc_clear_exc
    mov rdi, [rbp - LSA_LDICT]
    call obj_decref
    mov rdi, rbx
    mov rsi, r12
    call set_no_attribute
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
.del_ok:
    mov rdi, [rbp - LSA_LDICT]
    call obj_decref
    xor eax, eax
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret

.fail_drop_ldict:
    mov rdi, [rbp - LSA_LDICT]
    call obj_decref
.fail:
    mov rax, -1
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC local_setattr

;; ============================================================================
;; Slot wrappers exposed in _thread._local.__dict__ so subclasses inherit them
;; and super().__getattribute__ / __setattr__ / __delattr__ work.
;; ============================================================================

;; local_method_getattribute(rdi = args, rsi = nargs) -> rax = Value or 0
;; Fails: 0
DEF_FUNC_LOCAL local_method_getattribute
    NO_KEYWORDS_RET "__getattribute__() takes no keyword arguments", .fail
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    call local_getattr              ; err: 0 propagated directly
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC local_method_getattribute

;; local_method_setattr(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL local_method_setattr
    NO_KEYWORDS_RET "__setattr__() takes no keyword arguments", .fail
    mov rdx, [rdi + ARG2]
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    call local_setattr
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC local_method_setattr

;; local_method_delattr(rdi = args, rsi = nargs) -> rax = None or 0
;; Fails: 0
DEF_FUNC_LOCAL local_method_delattr
    NO_KEYWORDS_RET "__delattr__() takes no keyword arguments", .fail
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    xor edx, edx
    call local_setattr
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC local_method_delattr

;; ============================================================================
;; thread_local_init_type() -> void
;; Initializes thread_local_type.tp_dict once (called from thread_module_create).
;; ============================================================================
global thread_local_init_type
DEF_FUNC thread_local_init_type, 8  ; + 1 push = 16, 16-aligned
    push rbx
    lea rax, [rel thread_local_type]
    cmp qword [rax + PyTypeObject.tp_dict], 0
    jne .done

    call dict_new
    mov rbx, rax

    mov rdi, rbx
    lea rsi, [rel local_new]
    call add_new_staticmethod

    mov rdi, rbx
    lea rsi, [rel tloc_n_getattribute]
    lea rdx, [rel local_method_getattribute]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel tloc_n_setattr]
    lea rdx, [rel local_method_setattr]
    mov ecx, 3
    mov r8d, 3
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel tloc_n_delattr]
    lea rdx, [rel local_method_delattr]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    lea rdi, [rel tloc_n_module]
    call str_intern_cstr
    push rax
    sub rsp, 8
    lea rdi, [rel tloc_s_thread]
    call str_from_cstr_heap
    mov rdx, rax
    add rsp, 8
    pop rsi
    mov rdi, rbx
    push rdx
    sub rsp, 8
    call dict_set_str               ; err: new type dict
    add rsp, 8
    pop rdi
    call obj_decref

    lea rdi, [rel tloc_n_doc]
    call str_intern_cstr
    push rax
    sub rsp, 8
    lea rdi, [rel tloc_s_doc]
    call str_from_cstr_heap
    mov rdx, rax
    add rsp, 8
    pop rsi
    mov rdi, rbx
    push rdx
    sub rsp, 8
    call dict_set_str               ; err: new type dict
    add rsp, 8
    pop rdi
    call obj_decref

    lea rax, [rel thread_local_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods
.done:
    pop rbx
    leave
    ret
END_FUNC thread_local_init_type

section .data
global thread_local_type
align 8
thread_local_type:
    dq 0x00000000FFFFFFFF           ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                            ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                    ; ob_type
    dq tloc_tp_name                 ; tp_name
    dq PyThreadLocalObject_size     ; tp_basicsize
    dq local_dealloc                ; tp_dealloc
    dq 0                            ; tp_repr
    dq 0                            ; tp_str
    dq 0                            ; tp_hash
    dq 0                            ; tp_call
    dq local_getattr                ; tp_getattr
    dq local_setattr                ; tp_setattr
    dq 0                            ; tp_richcompare
    dq 0                            ; tp_iter
    dq 0                            ; tp_iternext
    dq 0                            ; tp_init
    dq type_call                    ; tp_new
    dq 0                            ; tp_as_number
    dq 0                            ; tp_as_sequence
    dq 0                            ; tp_as_mapping
    dq 0                            ; tp_base
    dq 0                            ; tp_dict
    dq 0                            ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_WEAKREF | TYPE_FLAG_IMMUTABLETYPE | TYPE_FLAG_GETATTRIBUTE_OVERRIDDEN ; tp_flags
    dq 0                            ; tp_bases
    dq local_traverse               ; tp_traverse
    dq local_clear                  ; tp_clear
    dq 0                            ; tp_dictoffset
    dq 0                            ; tp_tailslots
    dq 0                            ; tp_as_buffer
    dq 0                            ; tp_version
    dq 0                            ; tp_descr_get
    dq 0                            ; tp_descr_set

global thread_localdummy_type
align 8
thread_localdummy_type:
    dq 0x00000000FFFFFFFF           ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                            ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                    ; ob_type
    dq tloc_dummy_tp_name           ; tp_name
    dq PyLocalDummyObject_size      ; tp_basicsize
    dq localdummy_dealloc           ; tp_dealloc
    dq 0                            ; tp_repr
    dq 0                            ; tp_str
    dq 0                            ; tp_hash
    dq 0                            ; tp_call
    dq 0                            ; tp_getattr
    dq 0                            ; tp_setattr
    dq 0                            ; tp_richcompare
    dq 0                            ; tp_iter
    dq 0                            ; tp_iternext
    dq 0                            ; tp_init
    dq 0                            ; tp_new
    dq 0                            ; tp_as_number
    dq 0                            ; tp_as_sequence
    dq 0                            ; tp_as_mapping
    dq 0                            ; tp_base
    dq 0                            ; tp_dict
    dq 0                            ; tp_mro
    dq TYPE_FLAG_WEAKREF | TYPE_FLAG_IMMUTABLETYPE ; tp_flags
    dq 0                            ; tp_bases
    dq 0                            ; tp_traverse
    dq 0                            ; tp_clear
    dq 0                            ; tp_dictoffset
    dq 0                            ; tp_tailslots
    dq 0                            ; tp_as_buffer
    dq 0                            ; tp_version
    dq 0                            ; tp_descr_get
    dq 0                            ; tp_descr_set

section .rodata
tloc_tp_name:        db "_thread._local", 0
tloc_dummy_tp_name:  db "_thread._localdummy", 0
tloc_n_destroyed:    db "_localdummy_destroyed", 0
tloc_key_fmt:        db "thread.local.%lu", 0
tloc_s_dunder_dict:  db "__dict__", 0
tloc_n_getattribute: db "__getattribute__", 0
tloc_n_setattr:      db "__setattr__", 0
tloc_n_delattr:      db "__delattr__", 0
tloc_n_module:       db "__module__", 0
tloc_n_doc:          db "__doc__", 0
tloc_s_thread:       db "_thread", 0
tloc_s_doc:          db "Thread-local data", 0
tloc_err_ro_dict:    db "'%.100s' object attribute '__dict__' is read-only", 0
