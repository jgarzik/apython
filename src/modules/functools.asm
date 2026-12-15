; functools.asm - native `_functools` module (`reduce`, `cmp_to_key`, `partial`).
;
; Implements CPython's Modules/_functoolsmodule.c alongside functools_lru.asm:
;   - `_functools.reduce(function, iterable[, initial])`
;   - `_functools.cmp_to_key(mycmp)` + non-instantiable `functools.KeyWrapper`
;   - `_functools.partial(func, /, *args, **keywords)` (GC-tracked basetype)
;   - `_functools._lru_cache_wrapper` (from functools_lru.asm)

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "sync.inc"


extern add_class_getitem
extern add_method_to_dict_checked
extern ap_free
extern ap_malloc
extern ap_memcpy
extern ap_realloc
extern bool_false
extern bool_true
extern builtin_func_new_checked
extern call_iternext
extern dict_copy_shallow
extern dict_new
extern dict_set
extern dict_set_str
extern dict_type
extern exc_TypeError_type
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern get_iterator
extern getset_descr_new
extern instance_getattr
extern instance_setattr
extern lru_cache_type
extern lru_init_type
extern math_bind_kw_named
extern module_new
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_repr
extern obj_richcompare_bool
extern obj_str
extern repr_check_active
extern repr_pop
extern repr_push
extern set_exception
extern str_from_cstr_heap
extern str_new_heap
extern str_type
extern tuple_new
extern tuple_type
extern type_is_subtype
extern type_stamp_methods
extern type_type

; PyKeyWrapperObject (40 bytes, GC-tracked)
struc PyKeyWrapperObject
    OB_HEAD
    .kw_cmp:        resq 1  ; +24  owned Value
    .kw_obj:        resq 1  ; +32  owned Value or 0
endstruc

; PyPartialObject (56 bytes, GC-tracked basetype)
struc PyPartialObject
    OB_HEAD
    .p_func:        resq 1  ; +24  owned Value
    .p_args:        resq 1  ; +32  owned PyTupleObject*
    .p_kw:          resq 1  ; +40  owned PyDictObject*
    .p_dict:        resq 1  ; +48  owned PyDictObject* or 0 (tp_dictoffset)
endstruc

section .text

;; ============================================================================
;; ft_is_callable(rdi = Value) -> eax = 1 if callable, else 0
;; ============================================================================
DEF_FUNC_LOCAL ft_is_callable
    V_TEST_PTR rdi, rax
    ja .no
    mov rax, [rdi + PyObject.ob_type]
    cmp qword [rax + PyTypeObject.tp_call], 0
    je .no
    mov eax, 1
    leave
    ret
.no:
    xor eax, eax
    leave
    ret
END_FUNC ft_is_callable

;; ============================================================================
;; ft_reduce_fn(rdi = args, rsi = nargs) -> Value or 0
;; _functools.reduce(function, iterable[, initial])
;; ============================================================================
FR_FUNC  equ 8
FR_ITER  equ 16
FR_ACC   equ 24
FR_ITEM  equ 32
FR_CALL0 equ 48                         ; call_args[0] at rbp-48, call_args[1] at rbp-40
FR_CALL1 equ 40
FR_FRAME equ 48                         ; + 1 push = 56? Wait: 48+8=56 -> use 56 (+8=64)
FR_FRSZ  equ 56                         ; + 1 push = 64, 16-aligned
DEF_FUNC_LOCAL ft_reduce_fn, FR_FRSZ
    push rbx
    NO_KEYWORDS_RET "reduce() takes no keyword arguments", .fail
    mov rbx, rdi
    mov rax, [rbx]
    mov [rbp - FR_FUNC], rax
    mov qword [rbp - FR_ACC], 0
    mov qword [rbp - FR_ITER], 0

    ; Save initial if nargs == 3
    cmp rsi, 3
    jl .no_init
    mov rax, [rbx + ARG2]
    INCREF_V rax, rcx
    mov [rbp - FR_ACC], rax
.no_init:

    ; iter = get_iterator(iterable)
    mov rdi, [rbx + ARG1]
    call get_iterator
    ERR_NULL .fail_acc
    mov [rbp - FR_ITER], rax

    ; If no initial value, take first item from iterator
    cmp qword [rbp - FR_ACC], 0
    jne .loop
    mov rdi, rax
    call call_iternext
    ERR_PENDING .fail_iter
    test rax, rax
    jz .empty_err
    mov [rbp - FR_ACC], rax

.loop:
    mov rdi, [rbp - FR_ITER]
    call call_iternext
    ERR_PENDING .fail_iter
    test rax, rax
    jz .done
    mov [rbp - FR_ITEM], rax

    mov rcx, [rbp - FR_ACC]
    mov [rbp - FR_CALL0], rcx
    mov [rbp - FR_CALL1], rax
    mov rdi, [rbp - FR_FUNC]
    lea rsi, [rbp - FR_CALL0]
    mov edx, 2
    call obj_call_n                     ; err: checked after releasing old acc and item
    push rax
    sub rsp, 8
    mov rax, [rbp - FR_ACC]
    DECREF_V rax, rcx
    mov rax, [rbp - FR_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    test rax, rax
    jz .fail_iter_no_acc
    mov [rbp - FR_ACC], rax
    jmp .loop

.done:
    mov rdi, [rbp - FR_ITER]
    call obj_decref
    mov rax, [rbp - FR_ACC]
    pop rbx
    leave
    ret

.empty_err:
    SET_EXC exc_TypeError_type, "reduce() of empty iterable with no initial value"
.fail_iter:
    mov rax, [rbp - FR_ACC]
    XDECREF_V rax, rcx
.fail_iter_no_acc:
    mov rdi, [rbp - FR_ITER]
    call obj_decref
    jmp .fail
.fail_acc:
    mov rax, [rbp - FR_ACC]
    XDECREF_V rax, rcx
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ft_reduce_fn

;; ============================================================================
;; KeyWrapper (functools.KeyWrapper) for cmp_to_key
;; ============================================================================

;; keywrapper_clear(rdi = PyKeyWrapperObject*) -> int (0)
DEF_FUNC_LOCAL keywrapper_clear, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyKeyWrapperObject.kw_cmp]
    mov qword [rbx + PyKeyWrapperObject.kw_cmp], 0
    XDECREF_V rax, rcx
    mov rax, [rbx + PyKeyWrapperObject.kw_obj]
    mov qword [rbx + PyKeyWrapperObject.kw_obj], 0
    XDECREF_V rax, rcx
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC keywrapper_clear

;; keywrapper_dealloc(rdi = PyKeyWrapperObject*) -> void
DEF_FUNC_LOCAL keywrapper_dealloc, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    call gc_untrack
    mov rdi, rbx
    call keywrapper_clear
    mov rdi, rbx
    call gc_dealloc
    pop rbx
    leave
    ret
END_FUNC keywrapper_dealloc

;; keywrapper_traverse(rdi = self) -> void
;; tp_traverse slot (apython GC ABI: visitor callback in r14).
DEF_FUNC_LOCAL keywrapper_traverse, 8   ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyKeyWrapperObject.kw_cmp]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyKeyWrapperObject.kw_obj]
    VISIT_V rdi, rax

    pop rbx
    leave
    ret
END_FUNC keywrapper_traverse

;; keywrapper_alloc(rdi = cmp Value, rsi = obj Value or 0) -> PyKeyWrapperObject*
KWA_CMP   equ 8
KWA_OBJ   equ 16
KWA_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL keywrapper_alloc, KWA_FRAME
    mov [rbp - KWA_CMP], rdi
    mov [rbp - KWA_OBJ], rsi
    mov edi, PyKeyWrapperObject_size
    lea rsi, [rel keywrapper_type]
    call gc_alloc
    test rax, rax
    jz .fail
    mov rcx, [rbp - KWA_CMP]
    INCREF_V rcx, rdx
    mov [rax + PyKeyWrapperObject.kw_cmp], rcx
    mov rcx, [rbp - KWA_OBJ]
    test rcx, rcx
    jz .no_obj
    INCREF_V rcx, rdx
.no_obj:
    mov [rax + PyKeyWrapperObject.kw_obj], rcx
    push rax
    sub rsp, 8
    mov rdi, rax
    call gc_track
    add rsp, 8
    pop rax
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC keywrapper_alloc

;; keywrapper_call(rdi = self, rsi = args, rdx = nargs) -> PyKeyWrapperObject*
KWC_SELF  equ 8
KWC_ARGS  equ 16
KWC_KW0   equ 24
KWC_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL keywrapper_call, KWC_FRAME
    push rbx
    mov [rbp - KWC_SELF], rdi
    mov [rbp - KWC_ARGS], rsi
    mov qword [rbp - KWC_KW0], 0

    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel kw_call_kwnames]
    lea rcx, [rbp - KWC_KW0]
    lea r8, [rel kw_n_keywrapper]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 1
    ja .too_many
    test rax, rax
    jz .have_obj
    cmp qword [rbp - KWC_KW0], 0
    jne .dup
    mov rbx, [rbp - KWC_ARGS]
    mov rax, [rbx]
    mov [rbp - KWC_KW0], rax
.have_obj:
    mov rsi, [rbp - KWC_KW0]
    test rsi, rsi
    jz .missing
    mov rax, [rbp - KWC_SELF]
    mov rdi, [rax + PyKeyWrapperObject.kw_cmp]
    call keywrapper_alloc
    pop rbx
    leave
    ret
.too_many:
    FAIL exc_TypeError_type, "KeyWrapper() takes at most 1 argument", .fail
.dup:
    FAIL exc_TypeError_type, "KeyWrapper() got multiple values for argument 'obj'", .fail
.missing:
    FAIL exc_TypeError_type, "KeyWrapper() missing required argument 'obj'", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC keywrapper_call

;; keywrapper_richcompare(rdi = self, rsi = other, rdx = op) -> Value or 0
KWR_OP    equ 8
KWR_A1    equ 16
KWR_A0    equ 24                        ; [rbp-24]=self.obj, [rbp-16]=other.obj
KWR_CMP   equ 32
KWR_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL keywrapper_richcompare, KWR_FRAME
    mov [rbp - KWR_OP], rdx
    V_TEST_PTR rsi, rax
    ja .decline
    IS_OBJ_TYPE rsi, keywrapper_type
    jne .decline

    mov rax, [rdi + PyKeyWrapperObject.kw_obj]
    test rax, rax
    jz .no_obj
    mov [rbp - KWR_A0], rax
    mov rax, [rsi + PyKeyWrapperObject.kw_obj]
    test rax, rax
    jz .no_obj
    mov [rbp - KWR_A1], rax

    mov rdi, [rdi + PyKeyWrapperObject.kw_cmp]
    lea rsi, [rbp - KWR_A0]
    mov edx, 2
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - KWR_CMP], rax

    mov rdi, rax
    xor esi, esi
    V_PACK_I64 rsi, rcx                 ; 0 immediate
    mov rdx, [rbp - KWR_OP]
    call obj_richcompare_bool           ; err: checked after releasing cmp result
    push rax
    sub rsp, 8
    mov rax, [rbp - KWR_CMP]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    cmp rax, -1
    je .fail
    test eax, eax
    jnz .ret_true
    lea rax, [rel bool_false]
    INCREF rax
    leave
    ret
.ret_true:
    lea rax, [rel bool_true]
    INCREF rax
    leave
    ret
.decline:
    xor eax, eax                        ; NULL with no exception = NotImplemented
    leave
    ret
.no_obj:
    FAIL exc_TypeError_type, "other argument must be K instance", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC keywrapper_richcompare

;; keywrapper_get_obj(rdi = self) -> Value
DEF_FUNC_LOCAL keywrapper_get_obj
    mov rax, [rdi + PyKeyWrapperObject.kw_obj]
    test rax, rax
    jnz .have
    LOAD_NONE rax
.have:
    INCREF_V rax, rcx
    leave
    ret
END_FUNC keywrapper_get_obj

;; keywrapper_set_obj(rdi = self, rsi = val or 0) -> int (0)
DEF_FUNC_LOCAL keywrapper_set_obj, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyKeyWrapperObject.kw_obj]
    test rsi, rsi
    jz .clear
    INCREF_V rsi, rcx
.clear:
    mov [rbx + PyKeyWrapperObject.kw_obj], rsi
    XDECREF_V rax, rcx
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC keywrapper_set_obj

;; ft_cmp_to_key_fn(rdi = args, rsi = nargs) -> PyKeyWrapperObject* or 0
;; _functools.cmp_to_key(mycmp)
CTK_ARGS  equ 8
CTK_KW0   equ 16
CTK_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL ft_cmp_to_key_fn, CTK_FRAME
    mov [rbp - CTK_ARGS], rdi
    mov qword [rbp - CTK_KW0], 0
    lea rdx, [rel ctk_kwnames]
    lea rcx, [rbp - CTK_KW0]
    lea r8, [rel ft_n_cmp_to_key]
    call math_bind_kw_named
    ERR_M1 .fail
    cmp rax, 1
    ja .too_many
    test rax, rax
    jz .have
    cmp qword [rbp - CTK_KW0], 0
    jne .dup
    mov rcx, [rbp - CTK_ARGS]
    mov rax, [rcx]
    mov [rbp - CTK_KW0], rax
.have:
    mov rdi, [rbp - CTK_KW0]
    test rdi, rdi
    jz .missing
    xor esi, esi
    call keywrapper_alloc
    leave
    ret
.too_many:
    FAIL exc_TypeError_type, "cmp_to_key() takes at most 1 argument", .fail
.dup:
    FAIL exc_TypeError_type, "cmp_to_key() got multiple values for argument 'mycmp'", .fail
.missing:
    FAIL exc_TypeError_type, "cmp_to_key() missing required argument 'mycmp'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC ft_cmp_to_key_fn

;; ============================================================================
;; partial (functools.partial)
;; ============================================================================

;; partial_clear_fields(rdi = PyPartialObject*) -> void
PCF_SELF  equ 8
PCF_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL partial_clear_fields, PCF_FRAME
    mov [rbp - PCF_SELF], rdi
    mov rax, [rdi + PyPartialObject.p_func]
    mov qword [rdi + PyPartialObject.p_func], 0
    XDECREF_V rax, rcx

    mov rdi, [rbp - PCF_SELF]
    mov rax, [rdi + PyPartialObject.p_args]
    mov qword [rdi + PyPartialObject.p_args], 0
    test rax, rax
    jz .no_args
    mov rdi, rax
    call obj_decref
.no_args:
    mov rdi, [rbp - PCF_SELF]
    mov rax, [rdi + PyPartialObject.p_kw]
    mov qword [rdi + PyPartialObject.p_kw], 0
    test rax, rax
    jz .no_kw
    mov rdi, rax
    call obj_decref
.no_kw:
    mov rdi, [rbp - PCF_SELF]
    mov rax, [rdi + PyPartialObject.p_dict]
    mov qword [rdi + PyPartialObject.p_dict], 0
    test rax, rax
    jz .tail
    mov rdi, rax
    call obj_decref

.tail:
    ; Release any subclass __slots__ past PyPartialObject_size
    mov rdi, [rbp - PCF_SELF]
    mov rcx, [rdi + PyObject.ob_type]
    mov rdx, [rcx + PyTypeObject.tp_basicsize]
    mov r8, PyPartialObject_size
.tail_loop:
    cmp r8, rdx
    jae .done
    mov rax, [rdi + r8]
    mov qword [rdi + r8], 0
    push rdi
    push rdx
    push r8
    sub rsp, 8
    XDECREF_V rax, rcx
    add rsp, 8
    pop r8
    pop rdx
    pop rdi
    add r8, 8
    jmp .tail_loop
.done:
    leave
    ret
END_FUNC partial_clear_fields

;; partial_clear_slot(rdi = PyPartialObject*) -> int (0)
DEF_FUNC_LOCAL partial_clear_slot
    call partial_clear_fields
    xor eax, eax
    leave
    ret
END_FUNC partial_clear_slot

;; partial_dealloc(rdi = PyPartialObject*) -> void
DEF_FUNC_LOCAL partial_dealloc, 0       ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call partial_clear_fields
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .done
    mov rdi, r12
    call obj_decref
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC partial_dealloc

;; partial_traverse(rdi = self) -> void
;; tp_traverse slot (apython GC ABI: visitor callback in r14).
DEF_FUNC_LOCAL partial_traverse, 8      ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi

    mov rdi, [rbx + PyPartialObject.p_func]
    VISIT_V rdi, rax
    mov rdi, [rbx + PyPartialObject.p_args]
    VISIT_PTR rdi
    mov rdi, [rbx + PyPartialObject.p_kw]
    VISIT_PTR rdi
    mov rdi, [rbx + PyPartialObject.p_dict]
    extern gc_visit_inst_dict
    call gc_visit_inst_dict

    ; Visit heap subclass type and any subclass __slots__ past PyPartialObject_size
    mov rax, [rbx + PyObject.ob_type]
    test dword [rax + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .v_tail
    VISIT_PTR rax
.v_tail:
    mov rcx, [rbx + PyObject.ob_type]
    mov r12, [rcx + PyTypeObject.tp_basicsize]
    mov r13, PyPartialObject_size
.vt_loop:
    cmp r13, r12
    jae .done
    mov rdi, [rbx + r13]
    VISIT_V rdi, rax
    add r13, 8
    jmp .vt_loop
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC partial_traverse

;; ============================================================================
;; partial_type_new(rdi = cls, rsi = args, rdx = nargs)
;;   -> (PyPartialObject*, heap ptr) or (0, 0)
;; tp_new slot: partial(func, /, *args, **keywords)
;; ============================================================================
PTN_CLS    equ 8
PTN_ARGS   equ 16
PTN_NPOS   equ 24
PTN_KW     equ 32
PTN_NKW    equ 40
PTN_FUNC   equ 48
PTN_TUP    equ 56
PTN_DICT   equ 64
PTN_BASEA  equ 72                       ; flattened base p_args or 0
PTN_BASEK  equ 80                       ; flattened base p_kw or 0
PTN_FRAME  equ 88                       ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL partial_type_new, PTN_FRAME
    push rbx
    mov [rbp - PTN_CLS], rdi
    mov [rbp - PTN_ARGS], rsi
    mov qword [rbp - PTN_BASEA], 0
    mov qword [rbp - PTN_BASEK], 0

    ; Capture and clear kw_names_pending immediately
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - PTN_KW], rax

    xor ecx, ecx
    test rax, rax
    jz .no_kw
    mov rcx, [rax + PyTupleObject.ob_size]
.no_kw:
    mov [rbp - PTN_NKW], rcx
    sub rdx, rcx                        ; npos = nargs - nkw
    mov [rbp - PTN_NPOS], rdx

    cmp rdx, 1
    jl .no_func

    mov rdi, [rsi]
    mov [rbp - PTN_FUNC], rdi
    call ft_is_callable
    test eax, eax
    jz .not_callable

    ; Flatten if exact functools.partial (matches CPython's partial_new)
    mov rax, [rbp - PTN_FUNC]
    IS_OBJ_TYPE rax, partial_type
    jne .build_args
    ; Only flatten when inner partial has no custom __dict__ or empty __dict__
    mov rdx, [rax + PyPartialObject.p_dict]
    test rdx, rdx
    jz .do_flatten
    cmp qword [rdx + PyDictObject.ob_size], 0
    jne .build_args
.do_flatten:
    mov rcx, [rax + PyPartialObject.p_func]
    mov [rbp - PTN_FUNC], rcx
    mov rcx, [rax + PyPartialObject.p_args]
    mov [rbp - PTN_BASEA], rcx
    mov rcx, [rax + PyPartialObject.p_kw]
    mov [rbp - PTN_BASEK], rcx

.build_args:
    ; total_args = len(base_args) + (npos - 1)
    mov rdi, [rbp - PTN_NPOS]
    dec rdi
    mov rax, [rbp - PTN_BASEA]
    test rax, rax
    jz .alloc_tup
    add rdi, [rax + PyTupleObject.ob_size]
.alloc_tup:
    call tuple_new
    mov [rbp - PTN_TUP], rax
    mov rbx, [rax + PyTupleObject.ob_item]
    xor ecx, ecx

    ; Copy base_args if flattened
    mov r8, [rbp - PTN_BASEA]
    test r8, r8
    jz .copy_new_args
    mov r9, [r8 + PyTupleObject.ob_size]
    mov r8, [r8 + PyTupleObject.ob_item]
.cp_base:
    cmp rcx, r9
    jae .copy_new_args
    mov rax, [r8 + rcx*8]
    INCREF_V rax, rdx
    mov [rbx + rcx*8], rax
    inc rcx
    jmp .cp_base

.copy_new_args:
    mov r8, [rbp - PTN_ARGS]
    mov r9d, 1
.cp_new:
    cmp r9, [rbp - PTN_NPOS]
    jae .build_kw
    mov rax, [r8 + r9*8]
    INCREF_V rax, rdx
    mov [rbx + rcx*8], rax
    inc rcx
    inc r9
    jmp .cp_new

.build_kw:
    mov rdi, [rbp - PTN_BASEK]
    test rdi, rdi
    jz .new_dict
    call dict_copy_shallow
    jmp .have_dict
.new_dict:
    call dict_new
.have_dict:
    test rax, rax
    jz .fail_tup
    mov [rbp - PTN_DICT], rax

    ; Insert call kwargs into p_kw
    mov rbx, [rbp - PTN_NKW]
    test rbx, rbx
    jz .alloc_obj
    xor rcx, rcx
.kw_loop:
    cmp rcx, rbx
    jae .alloc_obj
    push rcx
    push rbx
    mov r8, [rbp - PTN_KW]
    mov r8, [r8 + PyTupleObject.ob_item]
    mov rsi, [r8 + rcx*8]               ; kw name str
    mov r9, [rbp - PTN_ARGS]
    mov rax, [rbp - PTN_NPOS]
    add rax, rcx
    mov rdx, [r9 + rax*8]               ; kw val
    mov rdi, [rbp - PTN_DICT]
    call dict_set
    pop rbx
    pop rcx
    ERR_M1 .fail_dict
    inc rcx
    jmp .kw_loop

.alloc_obj:
    mov rsi, [rbp - PTN_CLS]
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    cmp rdi, PyPartialObject_size
    jae .sz_ok
    mov rdi, PyPartialObject_size
.sz_ok:
    push rdi
    sub rsp, 8
    call gc_alloc
    add rsp, 8
    pop r8
    test rax, rax
    jz .fail_dict

    ; Zero any subclass tail slots
    mov rdx, PyPartialObject_size
.z_tail:
    cmp rdx, r8
    jae .z_done
    mov qword [rax + rdx], 0
    add rdx, 8
    jmp .z_tail
.z_done:
    mov rcx, [rbp - PTN_FUNC]
    INCREF_V rcx, rdx
    mov [rax + PyPartialObject.p_func], rcx
    mov rcx, [rbp - PTN_TUP]
    mov [rax + PyPartialObject.p_args], rcx
    mov rcx, [rbp - PTN_DICT]
    mov [rax + PyPartialObject.p_kw], rcx
    mov qword [rax + PyPartialObject.p_dict], 0

    mov rbx, rax
    mov rdi, [rbp - PTN_CLS]
    test dword [rdi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .track
    INCREF rdi
.track:
    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret

.fail_dict:
    mov rdi, [rbp - PTN_DICT]
    call obj_decref
.fail_tup:
    mov rdi, [rbp - PTN_TUP]
    call obj_decref
    jmp .fail
.no_func:
    FAIL exc_TypeError_type, "type 'partial' takes at least one argument", .fail
.not_callable:
    FAIL exc_TypeError_type, "the first argument must be callable", .fail
.fail:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC partial_type_new

;; ============================================================================
;; partial_call(rdi = PyPartialObject*, rsi = args, rdx = nargs) -> Value or 0
;; tp_call slot.
;; Fails: 0
;; ============================================================================
PCL_SELF   equ 8
PCL_ARGS   equ 16
PCL_NPOS   equ 24
PCL_CKW    equ 32                       ; caller kw_names tuple or 0
PCL_CNKW   equ 40
PCL_MERGED equ 48                       ; merged kwargs dict (when kwargs present)
PCL_KWTUP  equ 56                       ; outgoing kwnames tuple or 0
PCL_BUF    equ 64                       ; outgoing Value[] buffer (malloc'd)
PCL_TOTAL  equ 72                       ; total outgoing args count
PCL_RES    equ 80
PCL_FRAME  equ 88                       ; + 1 push = 96, 16-aligned
DEF_FUNC_LOCAL partial_call, PCL_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PCL_SELF], rdi
    mov [rbp - PCL_ARGS], rsi
    mov qword [rbp - PCL_MERGED], 0
    mov qword [rbp - PCL_KWTUP], 0
    mov qword [rbp - PCL_BUF], 0

    ; Capture and clear kw_names_pending
    mov rax, [gs:ThreadState.kw_names_pending]
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - PCL_CKW], rax

    xor ecx, ecx
    test rax, rax
    jz .no_ckw
    mov rcx, [rax + PyTupleObject.ob_size]
.no_ckw:
    mov [rbp - PCL_CNKW], rcx
    sub rdx, rcx
    mov [rbp - PCL_NPOS], rdx

    ; Check if either p_kw or caller has kwargs
    mov rax, [rbx + PyPartialObject.p_kw]
    mov r8, [rax + PyDictObject.ob_size]
    or r8, rcx
    jz .pos_only

    ; Merge p_kw + caller kwargs into a fresh dict
    mov rdi, rax
    call dict_copy_shallow
    test rax, rax
    jz .fail
    mov [rbp - PCL_MERGED], rax

    ; Validate all keys from p_kw are str (or subclass)
    mov r9, [rax + PyDictObject.dk_nentries]
    mov r10, [rax + PyDictObject.entries]
    xor ecx, ecx
.chk_keys:
    cmp rcx, r9
    jae .add_call_kw
    imul rdx, rcx, DictEntry_size
    mov rdi, [r10 + rdx + DictEntry.key]
    test rdi, rdi
    jz .chk_next
    V_TEST_PTR rdi, rax
    ja .bad_kw_key
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .chk_next
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_STR_SUBCLASS
    jz .bad_kw_key
.chk_next:
    inc rcx
    jmp .chk_keys

.add_call_kw:
    xor ecx, ecx
.ac_loop:
    cmp rcx, [rbp - PCL_CNKW]
    jae .build_out_kw
    push rcx
    sub rsp, 8
    mov r8, [rbp - PCL_CKW]
    mov r8, [r8 + PyTupleObject.ob_item]
    mov rsi, [r8 + rcx*8]
    mov r9, [rbp - PCL_ARGS]
    mov rax, [rbp - PCL_NPOS]
    add rax, rcx
    mov rdx, [r9 + rax*8]
    mov rdi, [rbp - PCL_MERGED]
    call dict_set
    add rsp, 8
    pop rcx
    ERR_M1 .fail_merged
    inc rcx
    jmp .ac_loop

.build_out_kw:
    mov rax, [rbp - PCL_MERGED]
    mov rdi, [rax + PyDictObject.ob_size]
    call tuple_new
    mov [rbp - PCL_KWTUP], rax

    ; Allocate flat buffer: len(p_args) + npos + len(merged)
    mov rcx, [rbx + PyPartialObject.p_args]
    mov rdi, [rcx + PyTupleObject.ob_size]
    add rdi, [rbp - PCL_NPOS]
    mov rax, [rbp - PCL_MERGED]
    add rdi, [rax + PyDictObject.ob_size]
    mov [rbp - PCL_TOTAL], rdi
    shl rdi, 3
    test rdi, rdi
    jnz .alloc_kw_buf
    mov edi, 8
.alloc_kw_buf:
    call ap_malloc
    mov [rbp - PCL_BUF], rax

    ; Fill positional args: p_args then call_pos
    xor ecx, ecx
    mov r8, [rbx + PyPartialObject.p_args]
    mov r9, [r8 + PyTupleObject.ob_size]
    mov r8, [r8 + PyTupleObject.ob_item]
.k_cp_p:
    cmp rcx, r9
    jae .k_cp_c_init
    mov rdx, [r8 + rcx*8]
    mov [rax + rcx*8], rdx
    inc rcx
    jmp .k_cp_p
.k_cp_c_init:
    mov r8, [rbp - PCL_ARGS]
    xor r9d, r9d
.k_cp_c:
    cmp r9, [rbp - PCL_NPOS]
    jae .k_cp_kw
    mov rdx, [r8 + r9*8]
    mov [rax + rcx*8], rdx
    inc rcx
    inc r9
    jmp .k_cp_c

.k_cp_kw:
    ; Fill kwnames tuple and trailing kw values from merged dict
    mov r10, [rbp - PCL_MERGED]
    mov r11, [r10 + PyDictObject.dk_nentries]
    mov r10, [r10 + PyDictObject.entries]
    mov r8, [rbp - PCL_KWTUP]
    mov r8, [r8 + PyTupleObject.ob_item]
    xor r9d, r9d                        ; entry index
    xor esi, esi                        ; kw write index
.k_kw_loop:
    cmp r9, r11
    jae .k_do_call
    imul rdx, r9, DictEntry_size
    mov rdi, [r10 + rdx + DictEntry.key]
    test rdi, rdi
    jz .k_kw_next
    INCREF rdi
    mov [r8 + rsi*8], rdi
    mov rdi, [r10 + rdx + DictEntry.value]
    mov [rax + rcx*8], rdi
    inc rsi
    inc rcx
.k_kw_next:
    inc r9
    jmp .k_kw_loop

.k_do_call:
    mov rax, [rbp - PCL_KWTUP]
    mov [gs:ThreadState.kw_names_pending], rax
    mov rdi, [rbx + PyPartialObject.p_func]
    mov rsi, [rbp - PCL_BUF]
    mov rdx, [rbp - PCL_TOTAL]
    call obj_call_n                     ; err: checked after cleanup
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov [rbp - PCL_RES], rax

    mov rdi, [rbp - PCL_BUF]
    call ap_free
    mov rdi, [rbp - PCL_KWTUP]
    call obj_decref
    mov rdi, [rbp - PCL_MERGED]
    call obj_decref
    mov rax, [rbp - PCL_RES]
    pop rbx
    leave
    ret

.pos_only:
    mov rcx, [rbx + PyPartialObject.p_args]
    mov rdi, [rcx + PyTupleObject.ob_size]
    add rdi, [rbp - PCL_NPOS]
    mov [rbp - PCL_TOTAL], rdi
    shl rdi, 3
    test rdi, rdi
    jnz .alloc_pos_buf
    mov edi, 8
.alloc_pos_buf:
    call ap_malloc
    mov [rbp - PCL_BUF], rax

    xor ecx, ecx
    mov r8, [rbx + PyPartialObject.p_args]
    mov r9, [r8 + PyTupleObject.ob_size]
    mov r8, [r8 + PyTupleObject.ob_item]
.p_cp_p:
    cmp rcx, r9
    jae .p_cp_c_init
    mov rdx, [r8 + rcx*8]
    mov [rax + rcx*8], rdx
    inc rcx
    jmp .p_cp_p
.p_cp_c_init:
    mov r8, [rbp - PCL_ARGS]
    xor r9d, r9d
.p_cp_c:
    cmp r9, [rbp - PCL_NPOS]
    jae .p_do_call
    mov rdx, [r8 + r9*8]
    mov [rax + rcx*8], rdx
    inc rcx
    inc r9
    jmp .p_cp_c

.p_do_call:
    mov rdi, [rbx + PyPartialObject.p_func]
    mov rsi, [rbp - PCL_BUF]
    mov rdx, [rbp - PCL_TOTAL]
    call obj_call_n                     ; err: returned after freeing temp buf
    mov [rbp - PCL_RES], rax
    mov rdi, [rbp - PCL_BUF]
    call ap_free
    mov rax, [rbp - PCL_RES]
    pop rbx
    leave
    ret

.bad_kw_key:
    SET_EXC exc_TypeError_type, "keywords must be strings"
.fail_merged:
    mov rdi, [rbp - PCL_MERGED]
    call obj_decref
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC partial_call

;; ============================================================================
;; partial_repr_buf_append(rdi = &buf_ptr, rsi = &used, rdx = &cap,
;;                         rcx = src, r8 = len) -> void
;; Growable UTF-8 byte buffer helper for partial_repr.
;; ============================================================================
PRB_BP    equ 8
PRB_UP    equ 16
PRB_CP    equ 24
PRB_SRC   equ 32
PRB_LEN   equ 40
PRB_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL partial_buf_append, PRB_FRAME
    mov [rbp - PRB_BP], rdi
    mov [rbp - PRB_UP], rsi
    mov [rbp - PRB_CP], rdx
    mov [rbp - PRB_SRC], rcx
    mov [rbp - PRB_LEN], r8

    mov rax, [rsi]
    add rax, r8
    inc rax                             ; +1 for NUL
    mov r9, [rdx]
    cmp rax, r9
    jbe .copy
.grow:
    shl r9, 1
    cmp rax, r9
    ja .grow
    mov [rdx], r9
    mov rdi, [rdi]
    mov rsi, r9
    call ap_realloc
    mov rdi, [rbp - PRB_BP]
    mov [rdi], rax
.copy:
    mov rdi, [rbp - PRB_BP]
    mov rdi, [rdi]
    mov rsi, [rbp - PRB_UP]
    add rdi, [rsi]
    mov rsi, [rbp - PRB_SRC]
    mov rdx, [rbp - PRB_LEN]
    call ap_memcpy
    mov rsi, [rbp - PRB_UP]
    mov rdx, [rbp - PRB_LEN]
    add [rsi], rdx
    leave
    ret
END_FUNC partial_buf_append

;; ============================================================================
;; partial_repr(rdi = PyPartialObject*) -> PyStrObject* or 0
;; tp_repr slot.  Handles cycles via repr_push/pop and snapshots p_kw entries
;; before stringifying keys so mutating p.keywords in key.__str__() is safe.
;; Fails: 0
;; ============================================================================
PR_SELF   equ 8
PR_BUF    equ 16
PR_USED   equ 24
PR_CAP    equ 32
PR_TMP    equ 40
PR_TMP2   equ 48
PR_SNAP   equ 56                        ; PyTupleObject* snapshot [k0, v0, ...]
PR_IDX    equ 64
PR_LEN    equ 72
PR_FRAME  equ 72                        ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL partial_repr, PR_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - PR_SELF], rdi
    mov qword [rbp - PR_BUF], 0
    mov qword [rbp - PR_SNAP], 0

    call repr_check_active
    test eax, eax
    jnz .recursive

    mov rdi, rbx
    call repr_push
    ERR_M1 .fail

    mov qword [rbp - PR_USED], 0
    mov qword [rbp - PR_CAP], 128
    mov edi, 128
    call ap_malloc
    mov [rbp - PR_BUF], rax

    ; Type name prefix: "functools.partial" for exact partial, else "<mod>.<qualname>"
    mov rax, [rbx + PyObject.ob_type]
    IS_TYPE rax, partial_type
    je .exact_name
    ; Heaptype subclass: read __module__ and __qualname__ (or tp_name)
    push rax
    sub rsp, 8
    mov rdi, rax
    lea rsi, [rel ft_n_dunder_mod]
    call str_from_cstr_heap
    mov [rbp - PR_TMP], rax
    pop rcx                             ; pad
    pop rdi                             ; cls
    push rdi
    sub rsp, 8
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    mov [rbp - PR_TMP2], rax
    mov rdi, [rbp - PR_TMP]
    call obj_decref
    mov rax, [rbp - PR_TMP2]
    test rax, rax
    jz .use_tp_name
    V_TEST_PTR rax, rcx
    ja .dec_mod_use_tp
    IS_OBJ_TYPE rax, str_type
    jne .dec_mod_use_tp
    ; Append "<module>."
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rax + PyStrObject.data]
    mov r8, [rax + PyStrObject.ob_size]
    call partial_buf_append
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rel ft_s_dot]
    mov r8d, 1
    call partial_buf_append
.dec_mod_use_tp:
    mov rax, [rbp - PR_TMP2]
    DECREF_V rax, rcx
.use_tp_name:
    add rsp, 8
    pop rax                             ; cls
    mov rcx, [rax + PyTypeObject.tp_name]
    mov rdi, rcx
    extern ap_strlen
    push rcx
    sub rsp, 8
    call ap_strlen
    add rsp, 8
    pop rcx
    mov r8, rax
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    call partial_buf_append
    jmp .open_paren

.exact_name:
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rel ft_partial_tp_name]
    mov r8d, 17                         ; len("functools.partial")
    call partial_buf_append

.open_paren:
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rel ft_s_lparen]
    mov r8d, 1
    call partial_buf_append

    ; repr(p_func)
    mov rdi, [rbx + PyPartialObject.p_func]
    call obj_repr
    ERR_NULL .fail_pop
    mov [rbp - PR_TMP], rax
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rax + PyStrObject.data]
    mov r8, [rax + PyStrObject.ob_size]
    call partial_buf_append
    mov rdi, [rbp - PR_TMP]
    call obj_decref

    ; Positional args
    mov qword [rbp - PR_IDX], 0
    mov rax, [rbx + PyPartialObject.p_args]
    mov rax, [rax + PyTupleObject.ob_size]
    mov [rbp - PR_LEN], rax
.arg_loop:
    mov rcx, [rbp - PR_IDX]
    cmp rcx, [rbp - PR_LEN]
    jae .kw_part
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rel ft_s_comma]
    mov r8d, 2
    call partial_buf_append

    mov rax, [rbx + PyPartialObject.p_args]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - PR_IDX]
    mov rdi, [rax + rcx*8]
    call obj_repr
    ERR_NULL .fail_pop
    mov [rbp - PR_TMP], rax
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rax + PyStrObject.data]
    mov r8, [rax + PyStrObject.ob_size]
    call partial_buf_append
    mov rdi, [rbp - PR_TMP]
    call obj_decref

    inc qword [rbp - PR_IDX]
    jmp .arg_loop

.kw_part:
    ; Snapshot p_kw into a tuple of [k0, v0, k1, v1, ...] with owned refs
    ; so mutating p.keywords during key.__str__() cannot free values!
    mov rax, [rbx + PyPartialObject.p_kw]
    mov rdi, [rax + PyDictObject.ob_size]
    test rdi, rdi
    jz .close_paren
    shl rdi, 1
    call tuple_new
    mov [rbp - PR_SNAP], rax

    mov r8, [rax + PyTupleObject.ob_item]
    mov r9, [rbx + PyPartialObject.p_kw]
    mov r10, [r9 + PyDictObject.dk_nentries]
    mov r9, [r9 + PyDictObject.entries]
    xor ecx, ecx
    xor esi, esi
.snap_loop:
    cmp rcx, r10
    jae .snap_done
    imul rdx, rcx, DictEntry_size
    mov rdi, [r9 + rdx + DictEntry.key]
    test rdi, rdi
    jz .snap_next
    INCREF_V rdi, rax
    mov [r8 + rsi*8], rdi
    inc rsi
    mov rdi, [r9 + rdx + DictEntry.value]
    INCREF_V rdi, rax
    mov [r8 + rsi*8], rdi
    inc rsi
.snap_next:
    inc rcx
    jmp .snap_loop
.snap_done:
    mov [rbp - PR_LEN], rsi
    mov qword [rbp - PR_IDX], 0

.kw_loop:
    mov rcx, [rbp - PR_IDX]
    cmp rcx, [rbp - PR_LEN]
    jae .close_paren

    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rel ft_s_comma]
    mov r8d, 2
    call partial_buf_append

    ; str(k)
    mov rax, [rbp - PR_SNAP]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - PR_IDX]
    mov rdi, [rax + rcx*8]
    call obj_str
    ERR_NULL .fail_pop
    mov [rbp - PR_TMP], rax
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rax + PyStrObject.data]
    mov r8, [rax + PyStrObject.ob_size]
    call partial_buf_append
    mov rdi, [rbp - PR_TMP]
    call obj_decref

    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rel ft_s_eq]
    mov r8d, 1
    call partial_buf_append

    ; repr(v)
    mov rax, [rbp - PR_SNAP]
    mov rax, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - PR_IDX]
    mov rdi, [rax + rcx*8 + 8]
    call obj_repr
    ERR_NULL .fail_pop
    mov [rbp - PR_TMP], rax
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rax + PyStrObject.data]
    mov r8, [rax + PyStrObject.ob_size]
    call partial_buf_append
    mov rdi, [rbp - PR_TMP]
    call obj_decref

    add qword [rbp - PR_IDX], 2
    jmp .kw_loop

.close_paren:
    lea rdi, [rbp - PR_BUF]
    lea rsi, [rbp - PR_USED]
    lea rdx, [rbp - PR_CAP]
    lea rcx, [rel ft_s_rparen]
    mov r8d, 1
    call partial_buf_append

    mov rdi, [rbp - PR_BUF]
    mov rsi, [rbp - PR_USED]
    call str_new_heap
    mov [rbp - PR_TMP], rax
    mov rdi, [rbp - PR_SNAP]
    test rdi, rdi
    jz .no_snap_free
    call obj_decref
.no_snap_free:
    mov rdi, [rbp - PR_BUF]
    call ap_free
    call repr_pop
    mov rax, [rbp - PR_TMP]
    pop rbx
    leave
    ret

.recursive:
    lea rdi, [rel ft_s_ellipsis]
    call str_from_cstr_heap
    pop rbx
    leave
    ret

.fail_pop:
    mov rdi, [rbp - PR_SNAP]
    test rdi, rdi
    jz .no_snap_err
    call obj_decref
.no_snap_err:
    mov rdi, [rbp - PR_BUF]
    test rdi, rdi
    jz .no_buf_err
    call ap_free
.no_buf_err:
    call repr_pop
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC partial_repr

;; ============================================================================
;; partial getsets: func, args, keywords, __dict__
;; ============================================================================

;; partial_get_func(rdi = PyPartialObject*) -> Value
DEF_FUNC_LOCAL partial_get_func
    mov rax, [rdi + PyPartialObject.p_func]
    INCREF_V rax, rcx
    leave
    ret
END_FUNC partial_get_func

;; partial_get_args(rdi = PyPartialObject*) -> PyTupleObject*
DEF_FUNC_LOCAL partial_get_args
    mov rax, [rdi + PyPartialObject.p_args]
    INCREF rax
    leave
    ret
END_FUNC partial_get_args

;; partial_get_keywords(rdi = PyPartialObject*) -> PyDictObject*
DEF_FUNC_LOCAL partial_get_keywords
    mov rax, [rdi + PyPartialObject.p_kw]
    INCREF rax
    leave
    ret
END_FUNC partial_get_keywords

;; partial_get_dict(rdi = PyPartialObject*) -> PyDictObject* or 0
DEF_FUNC_LOCAL partial_get_dict, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rbx + PyPartialObject.p_dict]
    test rax, rax
    jnz .have
    call dict_new
    test rax, rax
    jz .fail
    mov [rbx + PyPartialObject.p_dict], rax
.have:
    INCREF rax
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC partial_get_dict

;; partial_set_dict(rdi = PyPartialObject*, rsi = dict or 0) -> int (0 or -1)
DEF_FUNC_LOCAL partial_set_dict, 8      ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    test rsi, rsi
    jz .no_del
    V_TEST_PTR rsi, rax
    ja .bad_type
    mov rax, [rsi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .ok
    push rsi
    sub rsp, 8
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    add rsp, 8
    pop rsi
    test eax, eax
    jz .bad_type
.ok:
    INCREF rsi
    mov rdi, [rbx + PyPartialObject.p_dict]
    mov [rbx + PyPartialObject.p_dict], rsi
    test rdi, rdi
    jz .done
    call obj_decref
.done:
    xor eax, eax
    pop rbx
    leave
    ret
.no_del:
    FAIL exc_TypeError_type, "cannot delete __dict__", .fail
.bad_type:
    FAIL exc_TypeError_type, "setting partial object's dictionary to a non-dict", .fail
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC partial_set_dict

;; ============================================================================
;; partial_method_reduce(rdi = args, rsi = nargs) -> 3-tuple
;; (type(self), (func,), (func, args, kw_or_None, dict_or_None))
;; ============================================================================
PRD_T1    equ 8
PRD_STATE equ 16
PRD_FRAME equ 24                        ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL partial_method_reduce, PRD_FRAME
    push rbx
    NO_KEYWORDS_RET "__reduce__() takes no keyword arguments", .fail
    mov rbx, [rdi]

    ; (func,)
    mov edi, 1
    call tuple_new
    mov [rbp - PRD_T1], rax
    mov rcx, [rbx + PyPartialObject.p_func]
    INCREF_V rcx, rdx
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rcx

    ; state = (func, args, kw or None, dict or None)
    mov edi, 4
    call tuple_new
    mov [rbp - PRD_STATE], rax
    mov r8, [rax + PyTupleObject.ob_item]

    mov rcx, [rbx + PyPartialObject.p_func]
    INCREF_V rcx, rdx
    mov [r8], rcx

    mov rcx, [rbx + PyPartialObject.p_args]
    INCREF rcx
    mov [r8 + 8], rcx

    mov rcx, [rbx + PyPartialObject.p_kw]
    cmp qword [rcx + PyDictObject.ob_size], 0
    jne .have_kw
    LOAD_NONE rcx
.have_kw:
    INCREF rcx
    mov [r8 + 16], rcx

    mov rcx, [rbx + PyPartialObject.p_dict]
    test rcx, rcx
    jz .no_dict
    cmp qword [rcx + PyDictObject.ob_size], 0
    jne .have_dict
.no_dict:
    LOAD_NONE rcx
.have_dict:
    INCREF rcx
    mov [r8 + 24], rcx

    ; Outer 3-tuple
    mov edi, 3
    call tuple_new
    mov r8, [rax + PyTupleObject.ob_item]
    mov rcx, [rbx + PyObject.ob_type]
    INCREF rcx
    mov [r8], rcx
    mov rcx, [rbp - PRD_T1]
    mov [r8 + 8], rcx
    mov rcx, [rbp - PRD_STATE]
    mov [r8 + 16], rcx
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC partial_method_reduce

;; ============================================================================
;; partial_method_setstate(rdi = args, rsi = nargs) -> None or 0
;; ============================================================================
PST_FUNC  equ 8
PST_ARGS  equ 16
PST_KW    equ 24
PST_DICT  equ 32
PST_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL partial_method_setstate, PST_FRAME
    push rbx
    NO_KEYWORDS_RET "__setstate__() takes no keyword arguments", .fail
    mov rbx, [rdi]
    mov rsi, [rdi + ARG1]                  ; state

    V_TEST_PTR rsi, rax
    ja .bad_state
    IS_OBJ_TYPE rsi, tuple_type
    jne .bad_state
    cmp qword [rsi + PyTupleObject.ob_size], 4
    jne .bad_state

    mov r8, [rsi + PyTupleObject.ob_item]
    mov rax, [r8]
    mov [rbp - PST_FUNC], rax
    mov rax, [r8 + 8]
    mov [rbp - PST_ARGS], rax
    mov rax, [r8 + 16]
    mov [rbp - PST_KW], rax
    mov rax, [r8 + 24]
    mov [rbp - PST_DICT], rax

    ; Validate func is callable
    mov rdi, [rbp - PST_FUNC]
    call ft_is_callable
    test eax, eax
    jz .bad_state_obj

    ; Validate args is tuple (or subclass) -> normalize to exact tuple
    mov rdi, [rbp - PST_ARGS]
    V_TEST_PTR rdi, rax
    ja .bad_state_obj
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel tuple_type]
    cmp rax, rcx
    je .args_exact
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jz .bad_state_obj
    ; Copy subclass tuple to exact tuple
    mov r8, [rbp - PST_ARGS]
    mov rdi, [r8 + PyTupleObject.ob_size]
    call tuple_new
    mov r9, [rax + PyTupleObject.ob_item]
    mov r8, [rbp - PST_ARGS]
    mov r10, [r8 + PyTupleObject.ob_size]
    mov r8, [r8 + PyTupleObject.ob_item]
    xor ecx, ecx
.cp_t:
    cmp rcx, r10
    jae .args_copied
    mov rdx, [r8 + rcx*8]
    INCREF_V rdx, rsi
    mov [r9 + rcx*8], rdx
    inc rcx
    jmp .cp_t
.args_copied:
    mov [rbp - PST_ARGS], rax
    jmp .chk_kw
.args_exact:
    INCREF rdi

.chk_kw:
    ; Validate kwds is None or dict (or subclass) -> copy to exact dict
    mov rdi, [rbp - PST_KW]
    LOAD_NONE rcx
    cmp rdi, rcx
    je .kw_empty
    V_TEST_PTR rdi, rax
    ja .bad_kw_free_args
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .kw_exact
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jz .bad_kw_free_args
    mov rdi, [rbp - PST_KW]
    call dict_copy_shallow
    jmp .have_kw
.kw_exact:
    mov rax, [rbp - PST_KW]
    INCREF rax
    jmp .have_kw
.kw_empty:
    call dict_new
.have_kw:
    test rax, rax
    jz .fail_args
    mov [rbp - PST_KW], rax

    ; Validate namespace is None or dict (or subclass)
    mov rdi, [rbp - PST_DICT]
    LOAD_NONE rcx
    cmp rdi, rcx
    je .dict_none
    V_TEST_PTR rdi, rax
    ja .bad_dict_free
    mov rax, [rdi + PyObject.ob_type]
    lea rcx, [rel dict_type]
    cmp rax, rcx
    je .dict_copy
    mov rdi, rax
    mov rsi, rcx
    call type_is_subtype
    test eax, eax
    jz .bad_dict_free
.dict_copy:
    mov rdi, [rbp - PST_DICT]
    call dict_copy_shallow
    test rax, rax
    jz .fail_kw
    mov [rbp - PST_DICT], rax
    jmp .commit
.dict_none:
    mov qword [rbp - PST_DICT], 0

.commit:
    ; Swap all 4 fields atomically then release old values
    mov rcx, [rbp - PST_FUNC]
    INCREF_V rcx, rdx
    mov rax, [rbx + PyPartialObject.p_func]
    mov [rbx + PyPartialObject.p_func], rcx
    XDECREF_V rax, rdx

    mov rax, [rbx + PyPartialObject.p_args]
    mov rcx, [rbp - PST_ARGS]
    mov [rbx + PyPartialObject.p_args], rcx
    test rax, rax
    jz .sw_kw
    mov rdi, rax
    call obj_decref
.sw_kw:
    mov rax, [rbx + PyPartialObject.p_kw]
    mov rcx, [rbp - PST_KW]
    mov [rbx + PyPartialObject.p_kw], rcx
    test rax, rax
    jz .sw_dict
    mov rdi, rax
    call obj_decref
.sw_dict:
    mov rax, [rbx + PyPartialObject.p_dict]
    mov rcx, [rbp - PST_DICT]
    mov [rbx + PyPartialObject.p_dict], rcx
    test rax, rax
    jz .ret_none
    mov rdi, rax
    call obj_decref
.ret_none:
    LOAD_NONE rax
    pop rbx
    leave
    ret

.bad_dict_free:
    SET_EXC exc_TypeError_type, "invalid partial state"
.fail_kw:
    mov rdi, [rbp - PST_KW]
    call obj_decref
    jmp .fail_args
.bad_kw_free_args:
    SET_EXC exc_TypeError_type, "invalid partial state"
.fail_args:
    mov rdi, [rbp - PST_ARGS]
    call obj_decref
    jmp .fail
.bad_state:
    FAIL exc_TypeError_type, "argument to __setstate__ must be a tuple", .fail
.bad_state_obj:
    FAIL exc_TypeError_type, "invalid partial state", .fail
.fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC partial_method_setstate

;; partial_method_call(rdi = args, rsi = nargs) -> rax = Value or 0
;; functools.partial.__call__(self, *args, **kwargs)
;; Fails: 0
DEF_FUNC_LOCAL partial_method_call
    mov rdx, rsi
    dec rdx
    lea rsi, [rdi + ARG1]
    mov rdi, [rdi + ARG0]
    call partial_call           ; err: 0 propagated directly
    leave
    ret
END_FUNC partial_method_call

;; ============================================================================
;; functools_module_create() -> rax = PyModuleObject*, or 0 on error
;; ============================================================================
FMC_KEY   equ 8
FMC_VAL   equ 16
FMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global functools_module_create
DEF_FUNC functools_module_create, FMC_FRAME
    push rbx
    push r12

    ; 1. Initialize _lru_cache_wrapper type
    call lru_init_type

    ; 2. Populate keywrapper_type.tp_dict
    call dict_new
    mov rbx, rax

    ; obj getset (read/write)
    lea rdi, [rel kw_n_obj]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    lea rdi, [rel keywrapper_get_obj]
    lea rsi, [rel keywrapper_set_obj]
    mov rdx, rax
    call getset_descr_new
    mov [rbp - FMC_VAL], rax
    lea rcx, [rel keywrapper_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, rbx
    mov rsi, [rbp - FMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, [rbp - FMC_VAL]
    call obj_decref

    ; __hash__ = None (marks KeyWrapper as unhashable)
    lea rdi, [rel ft_n_dunder_hash]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    mov rdi, rbx
    mov rsi, rax
    LOAD_NONE rdx
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref

    lea rax, [rel keywrapper_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 3. Populate partial_type.tp_dict
    call dict_new
    mov rbx, rax

    ; Read-only getsets: func, args, keywords
    lea rdi, [rel ft_n_func]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    lea rdi, [rel partial_get_func]
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov [rbp - FMC_VAL], rax
    lea rcx, [rel partial_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, rbx
    mov rsi, [rbp - FMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, [rbp - FMC_VAL]
    call obj_decref

    lea rdi, [rel ft_n_args]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    lea rdi, [rel partial_get_args]
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov [rbp - FMC_VAL], rax
    lea rcx, [rel partial_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, rbx
    mov rsi, [rbp - FMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, [rbp - FMC_VAL]
    call obj_decref

    lea rdi, [rel ft_n_keywords]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    lea rdi, [rel partial_get_keywords]
    xor esi, esi
    mov rdx, rax
    call getset_descr_new
    mov [rbp - FMC_VAL], rax
    lea rcx, [rel partial_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, rbx
    mov rsi, [rbp - FMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, [rbp - FMC_VAL]
    call obj_decref

    ; __dict__ getset (rejects delete with TypeError)
    lea rdi, [rel ft_n_dunder_dict]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    lea rdi, [rel partial_get_dict]
    lea rsi, [rel partial_set_dict]
    mov rdx, rax
    call getset_descr_new
    mov [rbp - FMC_VAL], rax
    lea rcx, [rel partial_type]
    mov [rax + PyGetSetDescrObject.gs_owner], rcx
    mov rdi, rbx
    mov rsi, [rbp - FMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, [rbp - FMC_VAL]
    call obj_decref

    ; Methods: __reduce__, __setstate__, __class_getitem__
    mov rdi, rbx
    lea rsi, [rel ft_n_reduce_m]
    lea rdx, [rel partial_method_reduce]
    mov ecx, 1
    mov r8d, 1
    call add_method_to_dict_checked

    mov rdi, rbx
    lea rsi, [rel ft_n_setstate]
    lea rdx, [rel partial_method_setstate]
    mov ecx, 2
    mov r8d, 2
    call add_method_to_dict_checked

    mov rdi, rbx
    call add_class_getitem

    extern add_method_to_dict_checked_kw
    mov rdi, rbx
    CSTRING rsi, "__call__"
    lea rdx, [rel partial_method_call]
    mov ecx, 1
    mov r8, -1
    call add_method_to_dict_checked_kw

    CSTRING rdi, "__module__"
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    CSTRING rdi, "functools"
    call str_from_cstr_heap
    mov [rbp - FMC_VAL], rax
    mov rdi, rbx
    mov rsi, [rbp - FMC_KEY]
    mov rdx, rax
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, [rbp - FMC_VAL]
    call obj_decref

    lea rax, [rel partial_type]
    mov [rax + PyTypeObject.tp_dict], rbx
    mov rdi, rax
    call type_stamp_methods

    ; 4. Build _functools module dict
    call dict_new
    test rax, rax
    jz .fail
    mov r12, rax

    ; reduce
    lea rdi, [rel ft_reduce_fn]
    lea rsi, [rel ft_n_reduce]
    mov edx, 2
    mov ecx, 3
    call builtin_func_new_checked
    mov [rbp - FMC_VAL], rax
    lea rdi, [rel ft_n_reduce]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - FMC_VAL]
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, [rbp - FMC_VAL]
    call obj_decref

    ; cmp_to_key
    lea rdi, [rel ft_cmp_to_key_fn]
    lea rsi, [rel ft_n_cmp_to_key]
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov [rbp - FMC_VAL], rax
    lea rdi, [rel ft_n_cmp_to_key]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbp - FMC_VAL]
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, [rbp - FMC_VAL]
    call obj_decref

    ; partial
    lea rdi, [rel ft_n_partial]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel partial_type]
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref

    ; _lru_cache_wrapper
    lea rdi, [rel ft_n_lru]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    mov rdi, r12
    mov rsi, rax
    lea rdx, [rel lru_cache_type]
    call dict_set_str
    mov rdi, [rbp - FMC_KEY]
    call obj_decref

    ; Wrap dict in PyModuleObject
    lea rdi, [rel ft_n_module]
    call str_from_cstr_heap
    mov [rbp - FMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - FMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
.fail:
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
END_FUNC functools_module_create

section .data
align 8
keywrapper_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq kw_tp_name                       ; tp_name
    dq PyKeyWrapperObject_size          ; tp_basicsize
    dq keywrapper_dealloc               ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    extern hash_not_implemented
    dq hash_not_implemented             ; tp_hash (unhashable via __hash__=None)
    dq keywrapper_call                  ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq keywrapper_richcompare           ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq 0                                ; tp_new (disallows instantiation)
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                                ; tp_bases
    dq keywrapper_traverse              ; tp_traverse
    dq keywrapper_clear                 ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

align 8
global partial_type
partial_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq ft_partial_tp_name               ; tp_name
    dq PyPartialObject_size             ; tp_basicsize
    dq partial_dealloc                  ; tp_dealloc
    dq partial_repr                     ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq partial_call                     ; tp_call
    dq instance_getattr                 ; tp_getattr
    dq instance_setattr                 ; tp_setattr
    dq 0                                ; tp_richcompare
    dq 0                                ; tp_iter
    dq 0                                ; tp_iternext
    dq 0                                ; tp_init
    dq partial_type_new                 ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC | TYPE_FLAG_MRO_HAS_DATA_DESCR ; tp_flags
    dq 0                                ; tp_bases
    dq partial_traverse                 ; tp_traverse
    dq partial_clear_slot               ; tp_clear
    dq PyPartialObject.p_dict           ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set

section .rodata
ft_n_module:        db "_functools", 0
ft_partial_tp_name: db "functools.partial", 0
kw_tp_name:         db "functools.KeyWrapper", 0
kw_n_keywrapper:    db "KeyWrapper", 0
kw_n_obj:           db "obj", 0
ft_n_reduce:        db "reduce", 0
ft_n_cmp_to_key:    db "cmp_to_key", 0
ft_n_partial:       db "partial", 0
ft_n_lru:           db "_lru_cache_wrapper", 0
ft_n_func:          db "func", 0
ft_n_args:          db "args", 0
ft_n_keywords:      db "keywords", 0
ft_n_reduce_m:      db "__reduce__", 0
ft_n_setstate:      db "__setstate__", 0
ft_n_dunder_dict:   db "__dict__", 0
ft_n_dunder_hash:   db "__hash__", 0
ft_n_dunder_mod:    db "__module__", 0
ft_kw_mycmp:        db "mycmp", 0

ft_s_dot:           db ".", 0
ft_s_lparen:        db "(", 0
ft_s_rparen:        db ")", 0
ft_s_comma:         db ", ", 0
ft_s_eq:            db "=", 0
ft_s_ellipsis:      db "...", 0

align 8
ctk_kwnames:
    dq ft_kw_mycmp, 0

kw_call_kwnames:
    dq kw_n_obj, 0
