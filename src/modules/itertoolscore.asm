; modules/itertoolscore.asm - Native itertools.islice (_itertoolscore)
;
; Implements CPython's itertools.islice natively in x86-64 assembly so
; islice.__next__ executes without pushing a Python frame (required by
; traceback.StackSummary.extract / walk_stack(None) frame depth).

%include "macros.inc"
%include "object.inc"
%include "value.inc"

extern call_iternext
extern deprecation_warn
extern dict_add_builtin_func
extern dict_new
extern dict_set_str
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_isinstance
extern gc_alloc
extern gc_dealloc
extern gc_track
extern gc_untrack
extern get_iterator
extern ir_reduce_tuple
extern list_new
extern module_new
extern obj_as_index
extern obj_decref
extern set_exception
extern set_type_error_counted
extern str_from_cstr_heap
extern tuple_new
extern type_stamp_methods
extern type_type

struc PyISliceObject
    OB_HEAD
    .is_it:         resq 1  ; +24: owned iterator object, or 0 when exhausted
    .is_next:       resq 1  ; +32: next index to yield
    .is_stop:       resq 1  ; +40: stop index, or -1 for None
    .is_step:       resq 1  ; +48: step (>= 1)
    .is_cnt:        resq 1  ; +56: current count consumed from is_it
endstruc                    ; 64 bytes

section .text

;; ============================================================================
;; islice_parse_index(rdi = Value) -> rax = i64, rdx = 0 ok / 1 invalid / -1 exc
;; Converts an islice index via __index__. Converts TypeError/OverflowError into
;; rdx = 1 (caller raises the context-specific ValueError); propagates any other
;; exception from __index__ with rdx = -1.
;; ============================================================================
DEF_FUNC_LOCAL islice_parse_index
    call obj_as_index
    ERR_PENDING .ipi_exc
    xor edx, edx
    leave
    ret
.ipi_exc:
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .ipi_bad
    lea rsi, [rel exc_TypeError_type]
    call exc_isinstance             ; err: static type
    test eax, eax
    jnz .ipi_clear_bad
    mov rdi, [gs:ThreadState.current_exception]
    lea rsi, [rel exc_OverflowError_type]
    call exc_isinstance             ; err: static type
    test eax, eax
    jnz .ipi_clear_bad
    mov rax, -1
    mov rdx, -1
    leave
    ret
.ipi_clear_bad:
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.ipi_bad:
    mov rax, -1
    mov edx, 1
    leave
    ret
END_FUNC islice_parse_index

;; ============================================================================
;; islice_tp_new(rdi = cls, rsi = args, rdx = nargs) -> PyISliceObject* or 0
;; Fails: 0
;; ============================================================================
ISN_CLS   equ 8
ISN_ARGS  equ 16
ISN_NARGS equ 24
ISN_START equ 32
ISN_STOP  equ 40
ISN_STEP  equ 48
ISN_IT    equ 56
ISN_SIZE  equ 64
ISN_FRAME equ 72            ; + 1 push (rbx) = 80, 16-aligned
DEF_FUNC_LOCAL islice_tp_new, ISN_FRAME
    push rbx
    mov [rbp - ISN_CLS], rdi
    mov [rbp - ISN_ARGS], rsi
    mov [rbp - ISN_NARGS], rdx

    ; Reject kwargs unless a subclass overrides __init__
    mov rax, rdi
    NO_KEYWORDS_TP_INIT_RET islice_type, "islice() takes no keyword arguments", .isn_fail
    mov rax, [gs:ThreadState.kw_names_pending]
    test rax, rax
    jz .isn_arity
    mov rdx, [rbp - ISN_NARGS]
    sub rdx, [rax + PyTupleObject.ob_size]
    mov [rbp - ISN_NARGS], rdx
    mov qword [gs:ThreadState.kw_names_pending], 0

.isn_arity:
    mov rdx, [rbp - ISN_NARGS]
    cmp rdx, 2
    jb .isn_too_few
    cmp rdx, 4
    ja .isn_too_many

    mov qword [rbp - ISN_START], 0
    mov qword [rbp - ISN_STOP], -1
    mov qword [rbp - ISN_STEP], 1

    mov rsi, [rbp - ISN_ARGS]
    cmp rdx, 2
    jne .isn_34

    ; 2-arg form: islice(iterable, stop)
    mov rdi, [rsi + ARG1]
    IS_NONE rdi
    je .isn_check_indices
    call islice_parse_index
    test rdx, rdx
    js .isn_fail
    jnz .isn_bad_stop
    cmp rax, -1
    je .isn_bad_stop
    mov [rbp - ISN_STOP], rax
    jmp .isn_check_indices

.isn_34:
    ; 3/4-arg form: islice(iterable, start, stop[, step])
    mov rdi, [rsi + ARG1]
    IS_NONE rdi
    je .isn_parse_stop34
    call islice_parse_index
    test rdx, rdx
    js .isn_fail
    mov [rbp - ISN_START], rax

.isn_parse_stop34:
    mov rsi, [rbp - ISN_ARGS]
    mov rdi, [rsi + ARG2]
    IS_NONE rdi
    je .isn_check_indices
    call islice_parse_index
    test rdx, rdx
    js .isn_fail
    jnz .isn_bad_stop
    cmp rax, -1
    je .isn_bad_stop
    mov [rbp - ISN_STOP], rax

.isn_check_indices:
    cmp qword [rbp - ISN_START], 0
    jl .isn_bad_idx
    cmp qword [rbp - ISN_STOP], -1
    jl .isn_bad_idx

.isn_parse_step:
    cmp qword [rbp - ISN_NARGS], 4
    jb .isn_have_args
    mov rsi, [rbp - ISN_ARGS]
    mov rdi, [rsi + ARG3]
    IS_NONE rdi
    je .isn_have_args
    call islice_parse_index
    test rdx, rdx
    js .isn_fail
    jnz .isn_bad_step
    cmp rax, 1
    jl .isn_bad_step
    mov [rbp - ISN_STEP], rax

.isn_have_args:
    mov rsi, [rbp - ISN_ARGS]
    mov rdi, [rsi]
    call get_iterator               ; err: checked below after releasing list
    ERR_NULL .isn_fail
    mov [rbp - ISN_IT], rax

    mov rsi, [rbp - ISN_CLS]
    mov rdi, [rsi + PyTypeObject.tp_basicsize]
    cmp rdi, PyISliceObject_size
    jae .isn_sz_ok
    mov rdi, PyISliceObject_size
.isn_sz_ok:
    mov [rbp - ISN_SIZE], rdi
    call gc_alloc
    test rax, rax
    jz .isn_fail_it
    mov rbx, rax

    ; Zero fields and any subclass tail slots
    mov ecx, 24
    mov rdx, [rbp - ISN_SIZE]
.isn_zero:
    cmp rcx, rdx
    jae .isn_init
    mov qword [rbx + rcx], 0
    add rcx, 8
    jmp .isn_zero

.isn_init:
    mov rsi, [rbp - ISN_CLS]
    test dword [rsi + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .isn_set_fields
    INCREF rsi
.isn_set_fields:
    mov rax, [rbp - ISN_IT]
    mov [rbx + PyISliceObject.is_it], rax
    mov rax, [rbp - ISN_START]
    mov [rbx + PyISliceObject.is_next], rax
    mov rax, [rbp - ISN_STOP]
    mov [rbx + PyISliceObject.is_stop], rax
    mov rax, [rbp - ISN_STEP]
    mov [rbx + PyISliceObject.is_step], rax
    mov qword [rbx + PyISliceObject.is_cnt], 0

    mov rdi, rbx
    call gc_track
    mov rax, rbx
    pop rbx
    leave
    ret

.isn_fail_it:
    mov rdi, [rbp - ISN_IT]
    call obj_decref
    jmp .isn_fail
.isn_too_few:
    CSTRING rdi, "islice expected at least 2 arguments, got "
    mov rsi, [rbp - ISN_NARGS]
    xor edx, edx
    call set_type_error_counted
    jmp .isn_fail
.isn_too_many:
    CSTRING rdi, "islice expected at most 4 arguments, got "
    mov rsi, [rbp - ISN_NARGS]
    xor edx, edx
    call set_type_error_counted
    jmp .isn_fail
.isn_bad_stop:
    SET_EXC exc_ValueError_type, "Stop argument for islice() must be None or an integer: 0 <= x <= sys.maxsize."
    jmp .isn_fail
.isn_bad_idx:
    SET_EXC exc_ValueError_type, "Indices for islice() must be None or an integer: 0 <= x <= sys.maxsize."
    jmp .isn_fail
.isn_bad_step:
    SET_EXC exc_ValueError_type, "Step for islice() must be a positive integer or None."
.isn_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC islice_tp_new

;; ============================================================================
;; islice_iter_self(rdi = self) -> self (INCREFed)
;; ============================================================================
DEF_FUNC_BARE_LOCAL islice_iter_self
    INCREF rdi
    mov rax, rdi
    ret
END_FUNC islice_iter_self

;; ============================================================================
;; islice_iternext(rdi = PyISliceObject*) -> rax = Value, or 0 on exhaustion/err
;; Fails: 0?
;; ============================================================================
DEF_FUNC_LOCAL islice_iternext, 8       ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi

    mov rdi, [rbx + PyISliceObject.is_it]
    test rdi, rdi
    jz .ii_done

    ; Fast path: cnt == next && step == 1
    mov rax, [rbx + PyISliceObject.is_cnt]
    cmp rax, [rbx + PyISliceObject.is_next]
    jne .ii_general
    cmp qword [rbx + PyISliceObject.is_step], 1
    jne .ii_general

    cmp rax, [rbx + PyISliceObject.is_stop]
    je .ii_exhaust

    call call_iternext              ; err: 0 on exhaustion or exception
    test rax, rax
    jz .ii_exhaust

    mov rcx, [rbx + PyISliceObject.is_cnt]
    inc rcx
    mov [rbx + PyISliceObject.is_cnt], rcx
    mov [rbx + PyISliceObject.is_next], rcx
    pop rbx
    leave
    ret

.ii_general:
    ; Skip items while cnt < next
.ii_skip_loop:
    mov rax, [rbx + PyISliceObject.is_cnt]
    cmp rax, [rbx + PyISliceObject.is_next]
    jge .ii_check_stop
    mov rdi, [rbx + PyISliceObject.is_it]
    test rdi, rdi
    jz .ii_done
    call call_iternext              ; err: 0 on exhaustion or exception
    test rax, rax
    jz .ii_exhaust
    mov rdi, rax
    DECREF_V rdi, rcx
    inc qword [rbx + PyISliceObject.is_cnt]
    jmp .ii_skip_loop

.ii_check_stop:
    mov rcx, [rbx + PyISliceObject.is_stop]
    cmp rcx, -1
    je .ii_pull
    cmp rax, rcx
    jge .ii_exhaust

.ii_pull:
    mov rdi, [rbx + PyISliceObject.is_it]
    test rdi, rdi
    jz .ii_done
    call call_iternext              ; err: 0 on exhaustion or exception
    test rax, rax
    jz .ii_exhaust

    inc qword [rbx + PyISliceObject.is_cnt]
    mov rdx, [rbx + PyISliceObject.is_next]
    add rdx, [rbx + PyISliceObject.is_step]
    jo .ii_clamp_ovf
    mov rcx, [rbx + PyISliceObject.is_stop]
    cmp rcx, -1
    je .ii_store_next
    cmp rdx, rcx
    jle .ii_store_next
    mov rdx, rcx
    jmp .ii_store_next
.ii_clamp_ovf:
    mov rdx, [rbx + PyISliceObject.is_stop]
    cmp rdx, -1
    jne .ii_store_next
    mov rdx, 0x7fffffffffffffff
.ii_store_next:
    mov [rbx + PyISliceObject.is_next], rdx
    pop rbx
    leave
    ret

.ii_exhaust:
    mov rdi, [rbx + PyISliceObject.is_it]
    mov qword [rbx + PyISliceObject.is_it], 0
    test rdi, rdi
    jz .ii_done
    call obj_decref
.ii_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC islice_iternext

;; ============================================================================
;; islice_clear(rdi = PyISliceObject*) -> 0
;; ============================================================================
DEF_FUNC_LOCAL islice_clear, 8          ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyISliceObject.is_it]
    mov qword [rbx + PyISliceObject.is_it], 0
    test rdi, rdi
    jz .ic_done
    call obj_decref
.ic_done:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC islice_clear

;; ============================================================================
;; islice_traverse(rdi = PyISliceObject*) -> void
;; GC visitor callback in r14.
;; ============================================================================
DEF_FUNC_LOCAL islice_traverse, 8       ; + 1 push (rbx) = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyISliceObject.is_it]
    test rdi, rdi
    jz .it_done
    VISIT_PTR rdi
.it_done:
    mov rdi, rbx
    mov esi, PyISliceObject_size
    extern gc_visit_subclass
    call gc_visit_subclass
    pop rbx
    leave
    ret
END_FUNC islice_traverse

;; ============================================================================
;; islice_dealloc(rdi = PyISliceObject*) -> void
;; ============================================================================
DEF_FUNC_LOCAL islice_dealloc, 0        ; + 2 pushes = 16, 16-aligned
    push rbx
    push r12
    mov rbx, rdi
    mov r12, [rbx + PyObject.ob_type]
    call gc_untrack
    mov rdi, rbx
    call islice_clear
    ; Release subclass __dict__ / tail slots if any
    mov rcx, [r12 + PyTypeObject.tp_dictoffset]
    test rcx, rcx
    jle .id_free
    mov rdi, [rbx + rcx]
    mov qword [rbx + rcx], 0
    test rdi, rdi
    jz .id_free
    call obj_decref
.id_free:
    mov rdi, rbx
    call gc_dealloc
    test dword [r12 + PyTypeObject.tp_flags], TYPE_FLAG_HEAPTYPE
    jz .id_done
    mov rdi, r12
    call obj_decref
.id_done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC islice_dealloc

;; ============================================================================
;; islice_reduce(rdi = args, rsi = nargs) -> tuple Value or 0
;; Fails: 0
;; ============================================================================
IR_SELF  equ 8
IR_ARGS  equ 16
IR_FRAME equ 16             ; + 2 pushes (rbx, r12) = 32, 16-aligned
DEF_FUNC_LOCAL islice_reduce, IR_FRAME
    push rbx
    push r12
    NO_KEYWORDS_RET "__reduce__() takes no keyword arguments", .ir_fail
    cmp rsi, 1
    jne .ir_arity
    mov rbx, [rdi]
    mov [rbp - IR_SELF], rbx

    lea rdi, [rel is_pickle_warn_msg]
    call deprecation_warn
    test eax, eax
    jz .ir_fail

    mov rdi, [rbx + PyISliceObject.is_it]
    test rdi, rdi
    jz .ir_exhausted

    ; (type(self), (it, next, stop_or_None, step), cnt)
    mov edi, 4
    call tuple_new
    test rax, rax
    jz .ir_fail
    mov [rbp - IR_ARGS], rax

    mov rdi, [rbx + PyISliceObject.is_it]
    INCREF rdi
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rdi

    mov rdi, [rbx + PyISliceObject.is_next]
    V_PACK_I64 rdi, rcx
    mov rax, [rbp - IR_ARGS]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx + 8], rdi

    mov rdi, [rbx + PyISliceObject.is_stop]
    cmp rdi, -1
    jne .ir_stop_int
    LOAD_NONE rdi
    jmp .ir_store_stop
.ir_stop_int:
    V_PACK_I64 rdi, rcx
.ir_store_stop:
    mov rax, [rbp - IR_ARGS]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx + 16], rdi

    mov rdi, [rbx + PyISliceObject.is_step]
    V_PACK_I64 rdi, rcx
    mov rax, [rbp - IR_ARGS]
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx + 24], rdi

    mov rdx, [rbx + PyISliceObject.is_cnt]
    V_PACK_I64 rdx, rcx
    mov r12, rdx
    mov rdi, [rbx + PyObject.ob_type]
    mov rsi, [rbp - IR_ARGS]
    mov ecx, 1
    call ir_reduce_tuple
    mov rbx, rax
    DECREF_V r12, rcx
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret

.ir_exhausted:
    ; (type(self), (iter([]), 0), 0)
    xor edi, edi
    call list_new
    test rax, rax
    jz .ir_fail
    push rax
    sub rsp, 8
    mov rdi, rax
    call get_iterator               ; err: checked below after releasing list
    add rsp, 8
    pop rdi
    push rax
    sub rsp, 8
    call obj_decref
    add rsp, 8
    pop rdi                         ; rdi = iter([])
    test rdi, rdi
    jz .ir_fail
    push rdi
    sub rsp, 8
    mov edi, 2
    call tuple_new
    add rsp, 8
    pop rdi
    test rax, rax
    jz .ir_exh_drop
    mov rdx, [rax + PyTupleObject.ob_item]
    mov [rdx], rdi                  ; takes ref to iter([])
    mov rcx, V_INT(0)
    mov [rdx + 8], rcx
    mov rsi, rax
    mov rdi, [rbx + PyObject.ob_type]
    mov rdx, V_INT(0)
    mov ecx, 1
    call ir_reduce_tuple
    pop r12
    pop rbx
    leave
    ret
.ir_exh_drop:
    call obj_decref
    jmp .ir_fail
.ir_arity:
    SET_EXC exc_TypeError_type, "__reduce__() takes no arguments"
.ir_fail:
    RET_NULL
    pop r12
    pop rbx
    leave
    ret
END_FUNC islice_reduce

;; ============================================================================
;; islice_setstate(rdi = args, rsi = nargs) -> None or 0
;; Fails: 0
;; ============================================================================
ISS_SELF  equ 8
ISS_STATE equ 16
ISS_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL islice_setstate, ISS_FRAME
    NO_KEYWORDS_RET "__setstate__() takes no keyword arguments", .iss_fail
    cmp rsi, 2
    jne .iss_arity
    mov rax, [rdi]
    mov [rbp - ISS_SELF], rax
    mov rax, [rdi + ARG1]
    mov [rbp - ISS_STATE], rax

    lea rdi, [rel is_pickle_warn_msg]
    call deprecation_warn
    test eax, eax
    jz .iss_fail

    mov rdi, [rbp - ISS_STATE]
    call obj_as_index
    ERR_PENDING .iss_fail
    mov rcx, [rbp - ISS_SELF]
    mov [rcx + PyISliceObject.is_cnt], rax
    RET_NONE
    leave
    ret
.iss_arity:
    SET_EXC exc_TypeError_type, "__setstate__() takes exactly one argument"
.iss_fail:
    RET_NULL
    leave
    ret
END_FUNC islice_setstate

;; ============================================================================
;; itertoolscore_module_create() -> PyModuleObject*
;; ============================================================================
ITC_MOD   equ 8
ITC_DICT  equ 16
ITC_FRAME equ 24            ; + 1 push (rbx) = 32, 16-aligned
global itertoolscore_module_create
DEF_FUNC itertoolscore_module_create, ITC_FRAME
    push rbx

    ; Build islice_type tp_dict once
    cmp qword [rel islice_type + PyTypeObject.tp_dict], 0
    jne .itc_mod
    call dict_new
    mov rbx, rax

    mov rdi, rbx
    CSTRING rsi, "__reduce__"
    lea rdx, [rel islice_reduce]
    call dict_add_builtin_func

    mov rdi, rbx
    CSTRING rsi, "__setstate__"
    lea rdx, [rel islice_setstate]
    call dict_add_builtin_func

    mov rdi, rbx
    lea rsi, [rel islice_method_new]
    extern add_new_staticmethod
    call add_new_staticmethod

    lea rdi, [rel is_doc_str]
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    CSTRING rdi, "__doc__"
    call str_from_cstr_heap
    mov [rsp], rax
    mov rdi, rbx
    mov rsi, rax
    mov rdx, [rsp + 8]
    call dict_set_str
    mov rdi, [rsp]
    call obj_decref
    mov rdi, [rsp + 8]
    add rsp, 16
    call obj_decref

    mov [rel islice_type + PyTypeObject.tp_dict], rbx
    lea rdi, [rel islice_type]
    call type_stamp_methods

.itc_mod:
    call dict_new
    mov [rbp - ITC_DICT], rax
    mov rbx, rax

    CSTRING rdi, "islice"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rbx
    mov rsi, rax
    lea rdx, [rel islice_type]
    call dict_set_str
    add rsp, 8
    pop rdi
    call obj_decref

    CSTRING rdi, "_itertoolscore"
    call str_from_cstr_heap
    push rax
    sub rsp, 8
    mov rdi, rax
    mov rsi, [rbp - ITC_DICT]
    call module_new
    mov [rbp - ITC_MOD], rax
    add rsp, 8
    pop rdi
    call obj_decref
    mov rdi, [rbp - ITC_DICT]
    call obj_decref

    mov rax, [rbp - ITC_MOD]
    pop rbx
    leave
    ret
END_FUNC itertoolscore_module_create

;; ============================================================================
;; islice_method_new(rdi = args, rsi = nargs) -> Value or 0
;; ============================================================================
extern new_from_slot
DEF_FUNC_LOCAL islice_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel islice_type]
    call new_from_slot          ; err: 0 returned directly to caller
    leave
    ret
END_FUNC islice_method_new

section .rodata
is_tp_name: db "itertools.islice", 0
is_pickle_warn_msg: db "Pickle, copy, and deepcopy support will be removed from itertools in Python 3.14.", 0
is_doc_str:
    db "islice(iterable, stop) --> islice object", 10
    db "islice(iterable, start, stop[, step]) --> islice object", 10, 10
    db "Return an iterator whose next() method returns selected values from an", 10
    db "iterable.  If start is specified, will skip all preceding elements;", 10
    db "otherwise, start defaults to zero.  Step defaults to one.  If", 10
    db "specified as another value, step determines how many values are", 10
    db "skipped between successive calls.  Works like a slice() on a list", 10
    db "but returns an iterator.", 0

section .data
align 8
global islice_type
islice_type:
    dq 0x00000000FFFFFFFF               ; ob_ref_local=IMMORTAL, ob_ref_shared=0
    dq 0                                ; ob_tid=0 (immortal), ob_mutex=0
    dq type_type                        ; ob_type
    dq is_tp_name                       ; tp_name
    dq PyISliceObject_size              ; tp_basicsize
    dq islice_dealloc                   ; tp_dealloc
    dq 0                                ; tp_repr
    dq 0                                ; tp_str
    dq 0                                ; tp_hash
    dq 0                                ; tp_call
    dq 0                                ; tp_getattr
    dq 0                                ; tp_setattr
    dq 0                                ; tp_richcompare
    dq islice_iter_self                 ; tp_iter
    dq islice_iternext                  ; tp_iternext
    dq 0                                ; tp_init
    dq islice_tp_new                    ; tp_new
    dq 0                                ; tp_as_number
    dq 0                                ; tp_as_sequence
    dq 0                                ; tp_as_mapping
    dq 0                                ; tp_base
    dq 0                                ; tp_dict
    dq 0                                ; tp_mro
    dq TYPE_FLAG_BASETYPE | TYPE_FLAG_HAVE_GC ; tp_flags
    dq 0                                ; tp_bases
    dq islice_traverse                  ; tp_traverse
    dq islice_clear                     ; tp_clear
    dq 0                                ; tp_dictoffset
    dq 0                                ; tp_tailslots
    dq 0                                ; tp_as_buffer
    dq 0                        ; tp_version
    dq 0                        ; tp_descr_get
    dq 0                        ; tp_descr_set
