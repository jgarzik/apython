; decimal_ctx.asm - native `_decimal`: Context, its SignalDicts, the manager
; localcontext() answers with, and the module.
;
; A context's methods are Decimal's with the context first, so most of them are
; stubs over the workers of decimal_num.asm.

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"
%include "clinic.inc"
%include "methodinit.inc"
%include "statictype.inc"
%include "decimal.inc"

extern add_method_to_dict_checked
extern dict_add_new
extern ap_free
extern bool_true
extern builtin_sub_alloc
extern clinic_bind
extern contextvar_store
extern contextvar_type
extern core_publish
extern core_publish_str
extern ctx_alloc
extern ctx_clear
extern ctx_copy_of
extern ctx_dealloc
extern ctx_is
extern ctx_traverse
extern dec_apply
extern dec_bool_any
extern dec_condition_types
extern dec_context
extern dec_context_var
extern dec_create
extern dec_default_context
extern dec_divmod
extern dec_eng_text
extern dec_from_float
extern dec_getattr
extern dec_import
extern dec_init_type
extern dec_is_subtype
extern dec_op1_any
extern dec_op2_any
extern dec_op3_any
extern dec_operand_needed
extern dec_rational
extern dec_rounding
extern dec_rounding_names
extern dec_same_quantum
extern dec_signal_bits
extern dec_signal_types
extern dec_small
extern dec_ssize
extern dec_text
extern dec_tuple_type
extern decimal_type
extern dict_add_getset
extern dict_get
extern dict_new
extern dict_set
extern dict_type
extern exc_ArithmeticError_type
extern exc_AttributeError_type
extern exc_KeyError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern exc_ZeroDivisionError_type
extern gc_dealloc
extern gc_visit_subclass
extern hash_not_implemented
extern instance_setattr
extern instance_getattr
extern list_append
extern list_new
extern list_type
extern module_new
extern new_check_class
extern notimpl_singleton
extern obj_call_n
extern obj_decref
extern obj_is_true
extern set_exception
extern str_from_cstr_heap
extern str_intern_cstr
extern str_vformat
extern tuple_new
extern tuple_type
extern type_stamp_methods
extern type_type
extern val_from_i64
extern mn___repr__
extern mn___len__
extern mn___iter__
extern mn___getitem__
extern mn___reduce__
extern mn___getattribute__
extern object_method_getattribute
extern object_method_setattr
extern dec_copy_abs_op
extern dec_copy_negate_op
extern dec_copy_sign_op
extern mpd_class
extern mpd_compare_total
extern mpd_compare_total_mag
extern mpd_isfinite
extern mpd_isinfinite
extern mpd_isnan
extern mpd_isnormal
extern mpd_isqnan
extern mpd_issigned
extern mpd_issnan
extern mpd_issubnormal
extern mpd_iszero
extern mpd_lsnprint_signals
extern mpd_qabs
extern mpd_qadd
extern mpd_qand
extern mpd_qcompare
extern mpd_qcompare_signal
extern mpd_qdiv
extern mpd_qdivint
extern mpd_qexp
extern mpd_qfma
extern mpd_qinvert
extern mpd_qln
extern mpd_qlog10
extern mpd_qlogb
extern mpd_qmax
extern mpd_qmax_mag
extern mpd_qmin
extern mpd_qmin_mag
extern mpd_qminus
extern mpd_qmul
extern mpd_qnext_minus
extern mpd_qnext_plus
extern mpd_qnext_toward
extern mpd_qor
extern mpd_qplus
extern mpd_qpow
extern mpd_qpowmod
extern mpd_qquantize
extern mpd_qreduce
extern mpd_qrem
extern mpd_qrem_near
extern mpd_qrotate
extern mpd_qround_to_int
extern mpd_qround_to_intx
extern mpd_qscaleb
extern mpd_qshift
extern mpd_qsqrt
extern mpd_qsub
extern mpd_qxor
extern mpd_round_string
extern mpd_setminalloc

section .text

;; ############################################################################
;;                       SIGNALS
;; ############################################################################

;; signal_bits(rdi = a Value) -> eax = the conditions that exception stands for
;; Fails: -1
DEF_FUNC_LOCAL signal_bits
    lea rcx, [rel dec_signal_types]
    xor eax, eax
.next:
    cmp rdi, [rcx + rax*8]
    je .found
    inc eax
    cmp eax, SIGNAL_COUNT
    jb .next
    lea rdi, [rel exc_KeyError_type]
    lea rsi, [rel sd_bad_signal]
    call set_exception
    mov rax, -1
    leave
    ret
.found:
    lea rcx, [rel dec_signal_bits]
    mov eax, [rcx + rax*4]
    leave
    ret
END_FUNC signal_bits

;; signals_of(rdi = a Value) -> rax = the conditions that SignalDict or dict has
;;   turned on
;; Fails: -1, with edx = 1 when it is not a dict of signals, or 0 when looking
;;   raised
SOF_FRAME equ 16                ; + 4 pushes = 48, 16-aligned
SOF_VALUE equ 8
DEF_FUNC_LOCAL signals_of, SOF_FRAME
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    V_TEST_PTR rdi, rax
    ja .not_dict
    mov rax, [rdi + PyObject.ob_type]
    cmp rax, [rel dec_sigdict_type]
    je .own
    REQUIRE_DICT_TYPE rax, rcx, .not_dict
    cmp qword [rbx + PyDictObject.ob_size], SIGNAL_COUNT
    jne .not_signals
    xor r12d, r12d
    xor r13d, r13d
.signal:
    lea rax, [rel dec_signal_types]
    mov rdi, rbx
    mov rsi, [rax + r12*8]
    call dict_get               ; err: looked at below
    test rax, rax
    jz .absent
    mov r14, rax
    mov rdi, rax
    call obj_is_true            ; err: looked at once its value is released
    mov rdi, r14
    mov r14, rax
    DECREF_V rdi, rax
    mov rax, r14
    ERR_M1 .raised
    neg eax
    lea rcx, [rel dec_signal_bits]
    and eax, [rcx + r12*4]
    or r13d, eax
    inc r12d
    cmp r12d, SIGNAL_COUNT
    jb .signal
    mov eax, r13d
    jmp .out
.own:
    mov rax, [rbx + PySignalDict.word]
    test rax, rax
    jz .gone
    mov eax, [rax]
    jmp .out
.absent:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .raised
.not_signals:
    SET_EXC exc_KeyError_type, "invalid signal dict"
    jmp .refused
.gone:
    SET_EXC exc_ValueError_type, "invalid signal dict"
    jmp .raised
.not_dict:
    SET_EXC exc_TypeError_type, "argument must be a signal dict"
.refused:
    mov rax, -1
    mov edx, 1
    jmp .out
.raised:
    mov rax, -1
    xor edx, edx
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC signals_of

;; signals_listed(rdi = a list of signals) -> rax = their conditions
;; Fails: -1
DEF_FUNC_LOCAL signals_listed
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    xor r12d, r12d
    xor r13d, r13d
.next:
    cmp r12, [rbx + PyListObject.ob_size]
    jae .done
    mov rax, [rbx + PyListObject.ob_item]
    mov rdi, [rax + r12*8]
    call signal_bits
    ERR_M1 .out
    or r13d, eax
    inc r12
    jmp .next
.done:
    mov eax, r13d
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC signals_listed

;; signals_to_list(edi = conditions) -> rax = a list of their signals
DEF_FUNC_LOCAL signals_to_list, 8 ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov ebx, edi
    xor edi, edi
    call list_new
    mov r12, rax
    xor r13d, r13d
.next:
    lea rcx, [rel dec_signal_bits]
    test [rcx + r13*4], ebx
    jz .skip
    lea rcx, [rel dec_signal_types]
    mov rdi, r12
    mov rsi, [rcx + r13*8]
    call list_append            ; err: a list that can only grow
.skip:
    inc r13d
    cmp r13d, SIGNAL_COUNT
    jb .next
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC signals_to_list

;; ############################################################################
;;                       SIGNALDICT
;; ############################################################################

%macro SD_WORD 2                ; %1 = its word's address, from self in rdi; %2 = label
    mov %1, [rdi + PySignalDict.word]
    test %1, %1
    jz %2
%endmacro

;; sd_gone() -> rax = 0, with the ValueError a SignalDict without a context gives
DEF_FUNC_LOCAL sd_gone
    SET_EXC exc_ValueError_type, "invalid signal dict"
    xor eax, eax
    leave
    ret
END_FUNC sd_gone

;; sd_new(rdi = a context's word of conditions) -> rax = a SignalDict over it
DEF_FUNC_LOCAL sd_new, 8        ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rel dec_sigdict_type]
    call builtin_sub_alloc
    mov [rax + PySignalDict.word], rbx
    pop rbx
    leave
    ret
END_FUNC sd_new

;; sd_len(rdi = a SignalDict) -> rax = how many signals there are
;; Fails: -1
DEF_FUNC_LOCAL sd_len
    SD_WORD rax, .gone
    mov eax, SIGNAL_COUNT
    leave
    ret
.gone:
    call sd_gone
    mov rax, -1
    leave
    ret
END_FUNC sd_len

;; sd_method_len(rdi = args) -> rax = how many signals there are, an int
;; Fails: 0
DEF_FUNC_LOCAL sd_method_len
    mov rdi, [rdi]
    call sd_len
    ERR_M1 .fail
    mov rdi, rax
    leave
    jmp val_from_i64
.fail:
    RET_NULL
    leave
    ret
END_FUNC sd_method_len

;; sd_iter(rdi = a SignalDict) -> rax = an iterator over the signals
;; Fails: 0
DEF_FUNC_LOCAL sd_iter
    SD_WORD rax, .gone
    mov rdi, [rel sd_signals]
    lea rax, [rel tuple_type]
    call [rax + PyTypeObject.tp_iter]
    leave
    ret
.gone:
    leave
    jmp sd_gone
END_FUNC sd_iter

;; sd_method_iter(rdi = args) -> rax = an iterator over the signals
;; Fails: 0
DEF_FUNC_BARE_LOCAL sd_method_iter
    mov rdi, [rdi]
    jmp sd_iter
END_FUNC sd_method_iter

;; sd_subscript(rdi = a SignalDict, rsi = a signal) -> rax = a bool
;; Fails: 0
DEF_FUNC_LOCAL sd_subscript, 8  ; + 1 push = 16, 16-aligned
    push rbx
    SD_WORD rbx, .gone
    mov rdi, rsi
    call signal_bits
    ERR_M1 .fail
    test [rbx], eax
    setnz al
    movzx eax, al
    RET_BOOL_RAX
.out:
    pop rbx
    leave
    ret
.gone:
    call sd_gone
.fail:
    RET_NULL
    jmp .out
END_FUNC sd_subscript

;; sd_method_getitem(rdi = args) -> rax = a bool
;; Fails: 0
DEF_FUNC_BARE_LOCAL sd_method_getitem
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    jmp sd_subscript
END_FUNC sd_method_getitem

;; sd_ass_subscript(rdi = a SignalDict, rsi = a signal, rdx = a Value, or 0 to
;;   delete it) -> eax = 0
;; Fails: -1
SAS_VALUE equ 8
SAS_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL sd_ass_subscript, SAS_FRAME
    push rbx
    push r12
    SD_WORD rbx, .gone
    test rdx, rdx
    jz .delete
    mov [rbp - SAS_VALUE], rdx
    mov rdi, rsi
    call signal_bits
    ERR_M1 .out
    mov r12d, eax
    mov rdi, [rbp - SAS_VALUE]
    call obj_is_true
    ERR_M1 .out
    test eax, eax
    jz .off
    lock or [rbx], r12d
    xor eax, eax
    jmp .out
.off:
    not r12d
    lock and [rbx], r12d
    xor eax, eax
.out:
    pop r12
    pop rbx
    leave
    ret
.gone:
    call sd_gone
    jmp .fail
.delete:
    SET_EXC exc_ValueError_type, "signal keys cannot be deleted"
.fail:
    mov rax, -1
    jmp .out
END_FUNC sd_ass_subscript

;; sd_method_setitem(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL sd_method_setitem
    mov rsi, [rdi + ARG1]
    mov rdx, [rdi + ARG2]
    mov rdi, [rdi]
    call sd_ass_subscript
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC sd_method_setitem

;; sd_method_delitem(rdi = args) -> rax = 0: none can be deleted
;; Fails: 0
DEF_FUNC_LOCAL sd_method_delitem
    mov rsi, [rdi + ARG1]
    xor edx, edx
    mov rdi, [rdi]
    call sd_ass_subscript       ; err: that is all it can do
    RET_NULL
    leave
    ret
END_FUNC sd_method_delitem

;; sd_repr(rdi = a SignalDict) -> rax = str
;; Fails: 0
SDR_VEC   equ 16*SIGNAL_COUNT   ; a name and "True" or "False" for each
SDR_FRAME equ 16*SIGNAL_COUNT
DEF_FUNC_LOCAL sd_repr, SDR_FRAME
    SD_WORD rax, .gone
    mov eax, [rax]
    xor ecx, ecx
    lea r8, [rbp - SDR_VEC]
    lea r9, [rel dec_signal_types]
    lea r10, [rel dec_signal_bits]
.next:
    mov rdx, [r9 + rcx*8]
    mov rdx, [rdx + PyTypeObject.tp_name]
    mov [r8], rdx
    CSTRING rdx, "False"
    CSTRING rsi, "True"
    test [r10 + rcx*4], eax
    cmovnz rdx, rsi
    mov [r8 + 8], rdx
    add r8, 16
    inc ecx
    cmp ecx, SIGNAL_COUNT
    jb .next
    lea rdi, [rel sd_repr_format]
    lea rsi, [rbp - SDR_VEC]
    call str_vformat            ; err: 0 is the answer then
    leave
    ret
.gone:
    leave
    jmp sd_gone
END_FUNC sd_repr

;; sd_method_repr(rdi = args) -> rax = str
;; Fails: 0
DEF_FUNC_BARE_LOCAL sd_method_repr
    mov rdi, [rdi]
    jmp sd_repr
END_FUNC sd_method_repr

;; sd_richcompare(rdi = a SignalDict, rsi = a Value, edx = PY_*) -> rax = a bool
;; Fails: 0?
SRC_OP    equ 8
SRC_FRAME equ 8                 ; + 1 push = 16, 16-aligned
DEF_FUNC_LOCAL sd_richcompare, SRC_FRAME
    push rbx
    mov [rbp - SRC_OP], rdx
    SD_WORD rbx, .gone
    cmp edx, PY_EQ
    je .compare
    cmp edx, PY_NE
    jne .declined
.compare:
    mov rdi, rsi
    call signals_of             ; err: told apart below
    cmp rax, -1
    je .refused
    cmp [rbx], eax
    sete al
    movzx eax, al
    cmp dword [rbp - SRC_OP], PY_EQ
    je .answer
    xor eax, 1
.answer:
    RET_BOOL_RAX
    jmp .out
.refused:
    test edx, edx
    jz .fail
    ; Anything but a dict of signals is not comparable, and no error.
    mov rdi, [gs:ThreadState.current_exception]
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.declined:
    xor eax, eax
    jmp .out
.gone:
    call sd_gone
.fail:
    RET_NULL
.out:
    pop rbx
    leave
    ret
END_FUNC sd_richcompare

%macro SD_COMPARE 2             ; %1 = suffix, %2 = PY_*
;; sd_method_<op>(rdi = args) -> rax = a bool, or NotImplemented
;; Fails: 0
DEF_FUNC_LOCAL sd_method_%1
    mov rsi, [rdi + ARG1]
    mov rdi, [rdi]
    mov edx, %2
    call sd_richcompare
    ERR_PENDING .out
    test rax, rax
    jnz .out
    lea rax, [rel notimpl_singleton]
    INCREF rax
.out:
    leave
    ret
END_FUNC sd_method_%1
%endmacro
SD_COMPARE eq, PY_EQ
SD_COMPARE ne, PY_NE

;; sd_method_copy(rdi = args) -> rax = a dict of the signals
;; Fails: 0
DEF_FUNC_LOCAL sd_method_copy, 8     ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rdi, [rdi]
    SD_WORD rbx, .gone
    mov ebx, [rbx]
    call dict_new
    mov r12, rax
    xor r13d, r13d
.next:
    lea rcx, [rel dec_signal_bits]
    xor eax, eax
    test [rcx + r13*4], ebx
    setnz al
    RET_BOOL_RAX
    mov rdx, rax
    lea rcx, [rel dec_signal_types]
    mov rdi, r12
    mov rsi, [rcx + r13*8]
    call dict_set               ; err: a type always hashes
    inc r13d
    cmp r13d, SIGNAL_COUNT
    jb .next
    mov rax, r12
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.gone:
    call sd_gone
    jmp .out
END_FUNC sd_method_copy

;; sd_method_new(rdi = args, the class first, rsi = nargs) -> rax = a SignalDict of
;;   that class, over nothing
;; Fails: 0
DEF_FUNC_LOCAL sd_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel dec_sigmixin_type]
    call new_check_class
    ERR_NULL .out
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, rax
    call builtin_sub_alloc
.out:
    leave
    ret
END_FUNC sd_method_new

;; sd_construct(rdi = the type, rsi = args, rdx = nargs) -> rax = an instance
DEF_FUNC_LOCAL sd_construct
    mov qword [gs:ThreadState.kw_names_pending], 0
    call builtin_sub_alloc
    leave
    ret
END_FUNC sd_construct

;; sd_method_init(rdi = args) -> rax = None; it takes anything, and lets go of the
;;   context
DEF_FUNC_LOCAL sd_method_init
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, [rdi]
    mov qword [rdi + PySignalDict.word], 0
    RET_NONE
    leave
    ret
END_FUNC sd_method_init

;; sd_traverse(rdi = a SignalDict, r14 = visit) -> eax = 0
DEF_FUNC_LOCAL sd_traverse
    mov esi, PySignalDict_size
    call gc_visit_subclass
    xor eax, eax
    leave
    ret
END_FUNC sd_traverse

;; sd_clear(rdi = a SignalDict) -> eax = 0; there is nothing to let go of
;; ABI: leaf
DEF_FUNC_BARE_LOCAL sd_clear
    xor eax, eax
    ret
END_FUNC sd_clear

;; ############################################################################
;;                       A CONTEXT'S ATTRIBUTES
;; ############################################################################

%macro CTX_GETTER 2             ; %1 = name, %2 = the field
;; ctx_get_<name>(rdi = a Context) -> rax = an int
DEF_FUNC_BARE_LOCAL ctx_get_%1
    mov rdi, [rdi + PyDecContext.ctx + MpdCtx.%2]
    jmp val_from_i64
END_FUNC ctx_get_%1
%endmacro
CTX_GETTER prec, prec
CTX_GETTER emax, emax
CTX_GETTER emin, emin

;; ctx_get_clamp(rdi = a Context) -> rax = 0 or 1
DEF_FUNC_BARE_LOCAL ctx_get_clamp
    movsxd rdi, dword [rdi + PyDecContext.ctx + MpdCtx.clamp]
    jmp val_from_i64
END_FUNC ctx_get_clamp

;; ctx_get_capitals(rdi = a Context) -> rax = 0 or 1
DEF_FUNC_BARE_LOCAL ctx_get_capitals
    mov rdi, [rdi + PyDecContext.capitals]
    jmp val_from_i64
END_FUNC ctx_get_capitals

;; ctx_get_rounding(rdi = a Context) -> rax = the rounding's name
;; ABI: leaf
DEF_FUNC_BARE_LOCAL ctx_get_rounding
    mov eax, [rdi + PyDecContext.ctx + MpdCtx.round]
    lea rcx, [rel dec_rounding_names]
    mov rax, [rcx + rax*8]
    INCREF rax
    ret
END_FUNC ctx_get_rounding

%macro CTX_SIGNALS 2            ; %1 = name, %2 = the field
;; ctx_get_<name>(rdi = a Context) -> rax = its SignalDict, made the first time
DEF_FUNC_LOCAL ctx_get_%1, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rax, [rdi + PyDecContext.%1]
    test rax, rax
    jnz .have
    lea rdi, [rdi + PyDecContext.ctx + MpdCtx.%2]
    call sd_new
    mov rcx, rax
    xor eax, eax
    lock cmpxchg [rbx + PyDecContext.%1], rcx
    mov rax, rcx
    je .have
    mov rdi, rcx                ; another thread was first
    call obj_decref
    mov rax, [rbx + PyDecContext.%1]
.have:
    INCREF rax
    pop rbx
    leave
    ret
END_FUNC ctx_get_%1

;; ctx_set_<name>(rdi = a Context, rsi = a dict of signals) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ctx_set_%1, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    call signals_of
    cmp rax, -1
    je .out
    mov [rbx + PyDecContext.ctx + MpdCtx.%2], eax
    xor eax, eax
.out:
    pop rbx
    leave
    ret
END_FUNC ctx_set_%1
%endmacro
CTX_SIGNALS traps, traps
CTX_SIGNALS flags, status

%macro CTX_SETTER 5             ; %1 = name, %2 = field, %3 = least, %4 = most, %5 = message
;; ctx_set_<name>(rdi = a Context, rsi = a Value) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ctx_set_%1, 8          ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    call dec_ssize
    test edx, edx
    jnz .fail
    mov rcx, %3
    cmp rax, rcx
    jl .range
    mov rcx, %4
    cmp rax, rcx
    jg .range
    mov [rbx + %2], rax
    xor eax, eax
    pop rbx
    leave
    ret
.range:
    SET_EXC exc_ValueError_type, %5
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC ctx_set_%1
%endmacro
CTX_SETTER prec, PyDecContext.ctx + MpdCtx.prec, 1, MPD_MAX_PREC, "valid range for prec is [1, MAX_PREC]"
CTX_SETTER emin, PyDecContext.ctx + MpdCtx.emin, -MPD_MAX_PREC, 0, "valid range for Emin is [MIN_EMIN, 0]"
CTX_SETTER emax, PyDecContext.ctx + MpdCtx.emax, 0, MPD_MAX_PREC, "valid range for Emax is [0, MAX_EMAX]"
CTX_SETTER capitals, PyDecContext.capitals, 0, 1, "valid values for capitals are 0 or 1"

;; ctx_set_clamp(rdi = a Context, rsi = a Value) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ctx_set_clamp, 8       ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    call dec_ssize              ; err: told by edx
    test edx, edx
    jnz .fail
    cmp rax, 1
    ja .range
    mov [rbx + PyDecContext.ctx + MpdCtx.clamp], eax
    xor eax, eax
    pop rbx
    leave
    ret
.range:
    SET_EXC exc_ValueError_type, "valid values for clamp are 0 or 1"
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC ctx_set_clamp

;; ctx_set_rounding(rdi = a Context, rsi = a Value) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ctx_set_rounding, 8    ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    call dec_rounding
    ERR_M1 .out
    mov [rbx + PyDecContext.ctx + MpdCtx.round], eax
    xor eax, eax
.out:
    pop rbx
    leave
    ret
END_FUNC ctx_set_rounding

;; ctx_setattr(rdi = a Context, rsi = a name, rdx = a Value, or 0 to delete it)
;;   -> rax = 0
;; Fails: -1
CXA_NAME  equ 8
CXA_VAL   equ 16
DEF_FUNC_LOCAL ctx_setattr, 24            ; + 1 push = 32, 16-aligned
    push rbx
    mov rbx, rdi
    mov [rbp - CXA_NAME], rsi
    mov [rbp - CXA_VAL], rdx
    test rdx, rdx
    jz .delete
    ; flags and traps are instance attributes, not type getsets.
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "flags"
    extern str_data_cmp
    call str_data_cmp
    test eax, eax
    jz .set_flags
    mov rsi, [rbp - CXA_NAME]
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "traps"
    call str_data_cmp
    test eax, eax
    jz .set_traps
    mov rdi, rbx
    mov rsi, [rbp - CXA_NAME]
    mov rdx, [rbp - CXA_VAL]
    pop rbx
    leave
    jmp instance_setattr
.set_flags:
    mov rdi, rbx
    mov rsi, [rbp - CXA_VAL]
    call ctx_set_flags
    pop rbx
    leave
    ret
.set_traps:
    mov rdi, rbx
    mov rsi, [rbp - CXA_VAL]
    call ctx_set_traps
    pop rbx
    leave
    ret
.delete:
    SET_EXC exc_AttributeError_type, "context attributes cannot be deleted"
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC ctx_setattr

;; ctx_getattr(rdi = a Context, rsi = a name str) -> rax = a Value, or 0
DEF_FUNC_LOCAL ctx_getattr, 24            ; + 1 push = 32, 16-aligned
    push rbx
    mov rbx, rdi
    mov [rbp - CXA_NAME], rsi
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "flags"
    call str_data_cmp
    test eax, eax
    jz .get_flags
    mov rsi, [rbp - CXA_NAME]
    lea rdi, [rsi + PyStrObject.data]
    CSTRING rsi, "traps"
    call str_data_cmp
    test eax, eax
    jz .get_traps
    mov rdi, rbx
    mov rsi, [rbp - CXA_NAME]
    pop rbx
    leave
    jmp instance_getattr
.get_flags:
    mov rdi, rbx
    call ctx_get_flags
    pop rbx
    leave
    ret
.get_traps:
    mov rdi, rbx
    call ctx_get_traps
    pop rbx
    leave
    ret
END_FUNC ctx_getattr

;; ctx_method_delattr(rdi = args) -> rax = 0: no attribute of one can be deleted
;; Fails: 0
DEF_FUNC_LOCAL ctx_method_delattr
    SET_EXC exc_AttributeError_type, "context attributes cannot be deleted"
    RET_NULL
    leave
    ret
END_FUNC ctx_method_delattr

;; ctx_set_all(rdi = a Context, rsi = eight Values in the order of its
;;   constructor's parameters, 0 or None for one not given) -> rax = 0
;; Fails: -1
DEF_FUNC_LOCAL ctx_set_all, 8   ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    xor r13d, r13d
.next:
    lea rax, [rel ctx_set_order]
    movzx ecx, byte [rax + r13]
    mov rsi, [r12 + rcx*8]
    test rsi, rsi
    jz .skip
    IS_NONE rsi
    je .skip
    cmp ecx, CTX_SET_FLAGS
    jb .plain
    V_TEST_PTR rsi, rax
    ja .plain
    IS_OBJ_TYPE rsi, list_type
    je .list
    mov rax, [rsi + PyObject.ob_type]
    test qword [rax + PyTypeObject.tp_flags], TYPE_FLAG_LIST_SUBCLASS
    jnz .list
.plain:
    mov rdi, rbx
    lea rax, [rel ctx_setters]
    call [rax + rcx*8]
    ERR_M1 .out
.skip:
    inc r13d
    cmp r13d, 8
    jb .next
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
.list:
    mov rdi, rsi
    call signals_listed
    ERR_M1 .out
    lea rcx, [rel ctx_set_order]
    cmp byte [rcx + r13], CTX_SET_FLAGS
    je .list_flags
    mov [rbx + PyDecContext.ctx + MpdCtx.traps], eax
    jmp .skip
.list_flags:
    mov [rbx + PyDecContext.ctx + MpdCtx.status], eax
    jmp .skip
END_FUNC ctx_set_all

;; ############################################################################
;;                       CONTEXT
;; ############################################################################

;; ctx_init(rdi = a Context, rsi = args, without self, rdx = nargs) -> rax = 0
;; Fails: -1
CIN_SLOTS equ 64
CIN_FRAME equ 72                ; + 1 push = 80, 16-aligned
DEF_FUNC_LOCAL ctx_init, CIN_FRAME
    push rbx
    mov rbx, rdi
    mov rdi, rsi
    mov rsi, rdx
    lea rdx, [rel ctx_spec]
    lea rcx, [rbp - CIN_SLOTS]
    call clinic_bind
    ERR_M1 .out
    mov rdi, rbx
    lea rsi, [rbp - CIN_SLOTS]
    call ctx_set_all            ; err: -1 is the answer then
.out:
    pop rbx
    leave
    ret
END_FUNC ctx_init

;; ctx_construct(rdi = Context, rsi = args, rdx = nargs) -> rax = a Context
;; Fails: 0
CCN_ARGS  equ 8
CCN_NARGS equ 16
CCN_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ctx_construct, CCN_FRAME
    push rbx
    mov [rbp - CCN_ARGS], rsi
    mov [rbp - CCN_NARGS], rdx
    call ctx_alloc
    mov rbx, rax
    mov rdi, rax
    mov rsi, [rbp - CCN_ARGS]
    mov rdx, [rbp - CCN_NARGS]
    call ctx_init
    ERR_M1 .drop
    mov rax, rbx
.out:
    pop rbx
    leave
    ret
.drop:
    mov rdi, rbx
    call obj_decref
    RET_NULL
    jmp .out
END_FUNC ctx_construct

;; ctx_method_new(rdi = args, the class first, rsi = nargs) -> rax = a Context with
;;   the default settings; __init__ reads the arguments
;; Fails: 0
DEF_FUNC_LOCAL ctx_method_new
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [rel dec_context_type]
    call new_check_class
    ERR_NULL .out
    mov qword [gs:ThreadState.kw_names_pending], 0
    mov rdi, rax
    call ctx_alloc
.out:
    leave
    ret
END_FUNC ctx_method_new

;; ctx_method_init(rdi = args, rsi = nargs) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL ctx_method_init
    lea rdx, [rsi - 1]
    lea rsi, [rdi + ARG1]
    mov rdi, [rdi]
    call ctx_init
    ERR_M1 .fail
    RET_NONE
    leave
    ret
.fail:
    RET_NULL
    leave
    ret
END_FUNC ctx_method_init

;; ctx_repr(rdi = a Context) -> rax = str
;; Fails: 0
CRP_VEC     equ 64
CRP_LIST    equ 128             ; room for every signal's name, MPD_MAX_SIGNAL_LIST
CRP_FLAGS   equ CRP_VEC + CRP_LIST
CRP_TRAPS   equ CRP_FLAGS + CRP_LIST
CRP_FRAME   equ CRP_TRAPS + 8   ; + 1 push = 336, 16-aligned
DEF_FUNC_LOCAL ctx_repr, CRP_FRAME
    push rbx
    mov rbx, rdi
    lea rdi, [rbp - CRP_FLAGS]
    mov esi, CRP_LIST
    mov edx, [rbx + PyDecContext.ctx + MpdCtx.status]
    lea rcx, [rel ctx_signal_names]
    call mpd_lsnprint_signals
    lea rdi, [rbp - CRP_TRAPS]
    mov esi, CRP_LIST
    mov edx, [rbx + PyDecContext.ctx + MpdCtx.traps]
    lea rcx, [rel ctx_signal_names]
    call mpd_lsnprint_signals
    mov rax, [rbx + PyDecContext.ctx + MpdCtx.prec]
    mov [rbp - CRP_VEC], rax
    mov eax, [rbx + PyDecContext.ctx + MpdCtx.round]
    lea rcx, [rel mpd_round_string]
    mov rax, [rcx + rax*8]
    mov [rbp - CRP_VEC + 8], rax
    mov rax, [rbx + PyDecContext.ctx + MpdCtx.emin]
    mov [rbp - CRP_VEC + 16], rax
    mov rax, [rbx + PyDecContext.ctx + MpdCtx.emax]
    mov [rbp - CRP_VEC + 24], rax
    mov rax, [rbx + PyDecContext.capitals]
    mov [rbp - CRP_VEC + 32], rax
    movsxd rax, dword [rbx + PyDecContext.ctx + MpdCtx.clamp]
    mov [rbp - CRP_VEC + 40], rax
    lea rax, [rbp - CRP_FLAGS]
    mov [rbp - CRP_VEC + 48], rax
    lea rax, [rbp - CRP_TRAPS]
    mov [rbp - CRP_VEC + 56], rax
    CSTRING rdi, "Context(prec=%d, rounding=%s, Emin=%d, Emax=%d, capitals=%d, clamp=%d, flags=%s, traps=%s)"
    lea rsi, [rbp - CRP_VEC]
    call str_vformat            ; err: 0 is the answer then
    pop rbx
    leave
    ret
END_FUNC ctx_repr

;; ctx_method_repr(rdi = args) -> rax = str
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_method_repr
    mov rdi, [rdi]
    jmp ctx_repr
END_FUNC ctx_method_repr

;; ctx_method_reduce(rdi = args) -> rax = (type, (prec, rounding, Emin, Emax,
;;   capitals, clamp, flags, traps))
DEF_FUNC_LOCAL ctx_method_reduce, 8  ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, [rdi]
    mov edi, 8
    call tuple_new
    mov r12, rax
    mov r13, [rax + PyTupleObject.ob_item]
%macro CTX_ITEM 2
    mov rdi, rbx
    call ctx_get_%2
    mov [r13 + %1*8], rax
%endmacro
    CTX_ITEM 0, prec
    CTX_ITEM 1, rounding
    CTX_ITEM 2, emin
    CTX_ITEM 3, emax
    CTX_ITEM 4, capitals
    CTX_ITEM 5, clamp
    mov edi, [rbx + PyDecContext.ctx + MpdCtx.status]
    call signals_to_list
    mov [r13 + 48], rax
    mov edi, [rbx + PyDecContext.ctx + MpdCtx.traps]
    call signals_to_list
    mov [r13 + 56], rax
    mov edi, 2
    call tuple_new
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbx + PyObject.ob_type]
    INCREF_OBJ rdx, rsi
    mov [rcx], rdx
    mov [rcx + 8], r12
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctx_method_reduce

;; ctx_method_copy(rdi = args) -> rax = a Context with the same settings
DEF_FUNC_BARE_LOCAL ctx_method_copy
    mov rdi, [rdi]
    jmp ctx_copy_of
END_FUNC ctx_method_copy

;; ctx_unary(rdi = args: the context and a number, rdx = the function) -> rax =
;;   the result
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_unary
    mov rsi, [rdi + ARG1]
    mov rax, [rdi]
    mov rdi, rdx
    mov rdx, rax
    jmp dec_op1_any
END_FUNC ctx_unary

;; ctx_binary(rdi = args: the context and two numbers, rdx = the function)
;;   -> rax = the result
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_binary
    mov rcx, [rdi]
    mov rsi, [rdi + ARG1]
    mov rax, [rdi + ARG2]
    mov rdi, rdx
    mov rdx, rax
    jmp dec_op2_any
END_FUNC ctx_binary

;; ctx_bool(rdi = args: the context and a number, rdx = the function) -> rax = a
;;   bool
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_bool
    mov rsi, [rdi + ARG1]
    mov rax, [rdi]
    mov rdi, rdx
    mov rdx, rax
    jmp dec_bool_any
END_FUNC ctx_bool

%macro CTX_METHOD 3             ; %1 = name, %2 = function, %3 = worker
;; ctx_method_<name>(rdi = args) -> rax = the worker's answer
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_method_%1
    lea rdx, [rel %2]
    jmp %3
END_FUNC ctx_method_%1
%endmacro
CTX_METHOD abs, mpd_qabs, ctx_unary
CTX_METHOD exp, mpd_qexp, ctx_unary
CTX_METHOD ln, mpd_qln, ctx_unary
CTX_METHOD log10, mpd_qlog10, ctx_unary
CTX_METHOD minus, mpd_qminus, ctx_unary
CTX_METHOD next_minus, mpd_qnext_minus, ctx_unary
CTX_METHOD next_plus, mpd_qnext_plus, ctx_unary
CTX_METHOD normalize, mpd_qreduce, ctx_unary
CTX_METHOD plus, mpd_qplus, ctx_unary
CTX_METHOD to_integral_value, mpd_qround_to_int, ctx_unary
CTX_METHOD to_integral_exact, mpd_qround_to_intx, ctx_unary
CTX_METHOD sqrt, mpd_qsqrt, ctx_unary
CTX_METHOD logb, mpd_qlogb, ctx_unary
CTX_METHOD logical_invert, mpd_qinvert, ctx_unary
CTX_METHOD copy_abs, dec_copy_abs_op, ctx_unary
CTX_METHOD copy_negate, dec_copy_negate_op, ctx_unary
CTX_METHOD add, mpd_qadd, ctx_binary
CTX_METHOD compare, mpd_qcompare, ctx_binary
CTX_METHOD compare_signal, mpd_qcompare_signal, ctx_binary
CTX_METHOD divide, mpd_qdiv, ctx_binary
CTX_METHOD divide_int, mpd_qdivint, ctx_binary
CTX_METHOD max, mpd_qmax, ctx_binary
CTX_METHOD max_mag, mpd_qmax_mag, ctx_binary
CTX_METHOD min, mpd_qmin, ctx_binary
CTX_METHOD min_mag, mpd_qmin_mag, ctx_binary
CTX_METHOD multiply, mpd_qmul, ctx_binary
CTX_METHOD next_toward, mpd_qnext_toward, ctx_binary
CTX_METHOD quantize, mpd_qquantize, ctx_binary
CTX_METHOD remainder, mpd_qrem, ctx_binary
CTX_METHOD remainder_near, mpd_qrem_near, ctx_binary
CTX_METHOD subtract, mpd_qsub, ctx_binary
CTX_METHOD compare_total, mpd_compare_total, ctx_binary
CTX_METHOD compare_total_mag, mpd_compare_total_mag, ctx_binary
CTX_METHOD copy_sign, dec_copy_sign_op, ctx_binary
CTX_METHOD logical_and, mpd_qand, ctx_binary
CTX_METHOD logical_or, mpd_qor, ctx_binary
CTX_METHOD logical_xor, mpd_qxor, ctx_binary
CTX_METHOD rotate, mpd_qrotate, ctx_binary
CTX_METHOD scaleb, mpd_qscaleb, ctx_binary
CTX_METHOD shift, mpd_qshift, ctx_binary
CTX_METHOD is_finite, mpd_isfinite, ctx_bool
CTX_METHOD is_infinite, mpd_isinfinite, ctx_bool
CTX_METHOD is_nan, mpd_isnan, ctx_bool
CTX_METHOD is_normal, mpd_isnormal, ctx_bool
CTX_METHOD is_qnan, mpd_isqnan, ctx_bool
CTX_METHOD is_signed, mpd_issigned, ctx_bool
CTX_METHOD is_snan, mpd_issnan, ctx_bool
CTX_METHOD is_subnormal, mpd_issubnormal, ctx_bool
CTX_METHOD is_zero, mpd_iszero, ctx_bool

;; ctx_method_divmod(rdi = args: the context and two numbers) -> rax = (quotient,
;;   remainder)
;; Fails: 0
DEF_FUNC_LOCAL ctx_method_divmod, 8  ; + 3 pushes = 32, 16-aligned
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov rsi, [rdi]
    mov rdi, [rdi + ARG1]
    call dec_operand_needed
    ERR_NULL .out
    mov r12, rax
    mov rsi, [rbx]
    mov rdi, [rbx + ARG2]
    call dec_operand_needed
    ERR_NULL .release
    mov r13, rax
    mov rdi, r12
    mov rsi, rax
    mov rdx, [rbx]
    call dec_divmod             ; err: 0 is the answer then
    mov rdi, r13
    mov r13, rax
    call obj_decref
    mov rax, r13
.release:
    mov r13, rax
    mov rdi, r12
    call obj_decref
    mov rax, r13
.out:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctx_method_divmod

;; ctx_method_same_quantum(rdi = args: the context and two numbers) -> rax = a bool
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_method_same_quantum
    mov rdx, [rdi]
    mov rsi, [rdi + ARG2]
    mov rdi, [rdi + ARG1]
    jmp dec_same_quantum
END_FUNC ctx_method_same_quantum

;; ctx_method_power(rdi = args: the context, a, b and an optional modulo, rsi =
;;   nargs) -> rax = the power
;; Fails: 0
CPW_MOD   equ 8                 ; out[2]
CPW_B     equ 16                ; out[1]
CPW_A     equ 24                ; out[0], the lowest address
CPW_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL ctx_method_power, CPW_FRAME
    push rbx
    mov rbx, [rdi]
    add rdi, 8
    dec rsi
    lea rdx, [rel ctx_power_spec]
    lea rcx, [rbp - CPW_A]
    call clinic_bind
    ERR_M1 .fail
    mov rax, [rbp - CPW_MOD]
    test rax, rax
    jz .two
    IS_NONE rax
    je .two
    lea rdi, [rel mpd_qpowmod]
    lea rsi, [rbp - CPW_A]
    mov rdx, rbx
    call dec_op3_any            ; err: 0 is the answer then
    pop rbx
    leave
    ret
.two:
    lea rdi, [rel mpd_qpow]
    mov rsi, [rbp - CPW_A]
    mov rdx, [rbp - CPW_B]
    mov rcx, rbx
    pop rbx
    leave
    jmp dec_op2_any
.fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ctx_method_power

;; ctx_method_fma(rdi = args: the context and three numbers) -> rax = a * b + c
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_method_fma
    mov rdx, [rdi]
    lea rsi, [rdi + ARG1]
    lea rdi, [rel mpd_qfma]
    jmp dec_op3_any
END_FUNC ctx_method_fma

%macro CTX_EDGE 2               ; %1 = name, %2 = the field it starts from
;; ctx_method_<name>(rdi = args) -> rax = the exponent there is that many digits below
DEF_FUNC_BARE_LOCAL ctx_method_%1
    mov rax, [rdi]
    mov rdi, [rax + PyDecContext.ctx + MpdCtx.%2]
    sub rdi, [rax + PyDecContext.ctx + MpdCtx.prec]
    inc rdi
    jmp val_from_i64
END_FUNC ctx_method_%1
%endmacro
CTX_EDGE etiny, emin
CTX_EDGE etop, emax

;; ctx_method_radix(rdi = args) -> rax = Decimal(10)
DEF_FUNC_BARE_LOCAL ctx_method_radix
    mov edi, 10
    jmp dec_small
END_FUNC ctx_method_radix

;; ctx_decimal_arg(rdi = args: the context and a number) -> rax = the number,
;;   borrowed, when it is a Decimal
;; Fails: 0
DEF_FUNC_LOCAL ctx_decimal_arg, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi + ARG1]
    DEC_CHECK rbx, .bad
    mov rax, rbx
    pop rbx
    leave
    ret
.bad:
    SET_EXC exc_TypeError_type, "argument must be a Decimal"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC ctx_decimal_arg

;; ctx_method_is_canonical(rdi = args) -> rax = True
;; Fails: 0
DEF_FUNC_LOCAL ctx_method_is_canonical
    call ctx_decimal_arg
    ERR_NULL .out
    RET_TRUE
.out:
    leave
    ret
END_FUNC ctx_method_is_canonical

;; ctx_method_canonical(rdi = args) -> rax = the Decimal it was given
;; Fails: 0
DEF_FUNC_LOCAL ctx_method_canonical
    call ctx_decimal_arg
    ERR_NULL .out
    INCREF rax
.out:
    leave
    ret
END_FUNC ctx_method_canonical

;; ctx_method_copy_decimal(rdi = args) -> rax = the number as a Decimal
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_method_copy_decimal
    mov rsi, [rdi]
    mov rdi, [rdi + ARG1]
    jmp dec_operand_needed
END_FUNC ctx_method_copy_decimal

;; ctx_over(rdi = args: the context and a number, rdx = f(a Decimal, the
;;   Context)) -> rax = its answer
;; Fails: 0
COV_FN    equ 8
COV_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL ctx_over, COV_FRAME
    push rbx
    push r12
    mov rbx, [rdi]
    mov [rbp - COV_FN], rdx
    mov rsi, rbx
    mov rdi, [rdi + ARG1]
    call dec_operand_needed
    ERR_NULL .out
    mov r12, rax
    mov rdi, rax
    mov rsi, rbx
    call [rbp - COV_FN]
    mov rdi, r12
    mov r12, rax
    call obj_decref
    mov rax, r12
.out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctx_over

;; ctx_class_of(rdi = a Decimal, rsi = the Context) -> rax = str, its class
DEF_FUNC_LOCAL ctx_class_of
    add rdi, PyDecimal.mpd
    add rsi, PyDecContext.ctx
    call mpd_class
    mov rdi, rax
    leave
    jmp str_from_cstr_heap
END_FUNC ctx_class_of
CTX_METHOD apply, dec_apply, ctx_over
CTX_METHOD to_sci_string, dec_text, ctx_over
CTX_METHOD to_eng_string, dec_eng_text, ctx_over
CTX_METHOD number_class, ctx_class_of, ctx_over

;; ctx_method_clear_flags(rdi = args) -> rax = None
DEF_FUNC_LOCAL ctx_method_clear_flags
    mov rdi, [rdi]
    mov dword [rdi + PyDecContext.ctx + MpdCtx.status], 0
    RET_NONE
    leave
    ret
END_FUNC ctx_method_clear_flags

;; ctx_method_clear_traps(rdi = args) -> rax = None
DEF_FUNC_LOCAL ctx_method_clear_traps
    mov rdi, [rdi]
    mov dword [rdi + PyDecContext.ctx + MpdCtx.traps], 0
    RET_NONE
    leave
    ret
END_FUNC ctx_method_clear_traps

;; ctx_method_create_decimal(rdi = args: the context and an optional number, rsi =
;;   nargs) -> rax = a Decimal
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_method_create_decimal
    xor eax, eax
    cmp rsi, 2
    jb .have
    mov rax, [rdi + ARG1]
.have:
    mov rsi, [rdi]
    mov rdi, rax
    jmp dec_create
END_FUNC ctx_method_create_decimal

;; ctx_method_from_float(rdi = args: the context and a number) -> rax = a Decimal
;; Fails: 0
DEF_FUNC_BARE_LOCAL ctx_method_from_float
    mov rsi, [rdi]
    mov rdi, [rdi + ARG1]
    jmp dec_from_float
END_FUNC ctx_method_from_float

;; ############################################################################
;;                       THE CURRENT CONTEXT
;; ############################################################################

;; dm_getcontext(rdi = args) -> rax = this thread's current context
DEF_FUNC_LOCAL dm_getcontext
    call dec_context
    INCREF rax
    leave
    ret
END_FUNC dm_getcontext

;; ctx_make_current(rdi = a Context) -> nothing
;; Setting one of the three templates sets a copy of it, with no flags.
DEF_FUNC_LOCAL ctx_make_current, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    cmp rdi, [rel dec_default_context]
    je .template
    cmp rdi, [rel dec_basic_context]
    je .template
    cmp rdi, [rel dec_extended_context]
    je .template
    mov rsi, rdi
    mov rdi, [rel dec_context_var]
    call contextvar_store
    pop rbx
    leave
    ret
.template:
    call ctx_copy_of
    mov dword [rax + PyDecContext.ctx + MpdCtx.status], 0
    mov rbx, rax
    mov rdi, [rel dec_context_var]
    mov rsi, rax
    call contextvar_store
    mov rdi, rbx
    call obj_decref
    pop rbx
    leave
    ret
END_FUNC ctx_make_current

;; dm_setcontext(rdi = args) -> rax = None
;; Fails: 0
DEF_FUNC_LOCAL dm_setcontext, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov rdi, rbx
    call ctx_is
    test eax, eax
    jz .bad
    mov rdi, rbx
    call ctx_make_current
    RET_NONE
    pop rbx
    leave
    ret
.bad:
    SET_EXC exc_TypeError_type, "argument must be a context"
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC dm_setcontext

;; dm_localcontext(rdi = args, rsi = nargs) -> rax = a context manager
;; Fails: 0
DLC_SLOTS  equ 72               ; the context, then what ctx_set_all takes
DLC_GLOBAL equ 80
DLC_FRAME  equ 80               ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL dm_localcontext, DLC_FRAME
    push rbx
    push r12
    lea rdx, [rel dm_local_spec]
    lea rcx, [rbp - DLC_SLOTS]
    call clinic_bind
    ERR_M1 .fail
    call dec_context
    mov [rbp - DLC_GLOBAL], rax
    mov rbx, rax
    mov rdi, [rbp - DLC_SLOTS]
    test rdi, rdi
    jz .have
    IS_NONE rdi
    je .have
    mov rbx, rdi
    call ctx_is
    test eax, eax
    jz .bad
.have:
    INCREF rbx                  ; the conversions below may be Python code
    mov rax, [rbp - DLC_GLOBAL]
    INCREF rax
    mov rdi, rbx
    call ctx_copy_of
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, rbx
    lea rsi, [rbp - DLC_SLOTS + 8]
    call ctx_set_all
    ERR_M1 .drop
    lea rdi, [rel dec_manager_type]
    call builtin_sub_alloc
    mov [rax + PyDecManager.local], rbx
    mov rcx, [rbp - DLC_GLOBAL]
    mov [rax + PyDecManager.global], rcx
.out:
    pop r12
    pop rbx
    leave
    ret
.drop:
    mov rdi, rbx
    call obj_decref
    mov rdi, [rbp - DLC_GLOBAL]
    call obj_decref
    jmp .fail
.bad:
    SET_EXC exc_TypeError_type, "optional argument must be a context"
.fail:
    RET_NULL
    jmp .out
END_FUNC dm_localcontext

;; manager_dealloc(rdi = a context manager) -> nothing
DEF_FUNC_LOCAL manager_dealloc, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + PyDecManager.local]
    call obj_decref
    mov rdi, [rbx + PyDecManager.global]
    call obj_decref
    mov rdi, rbx
    call ap_free
    pop rbx
    leave
    ret
END_FUNC manager_dealloc

;; manager_enter(rdi = args) -> rax = the local context, which is now current
DEF_FUNC_LOCAL manager_enter, 8 ; + 1 push = 16, 16-aligned
    push rbx
    mov rbx, [rdi]
    mov rdi, [rbx + PyDecManager.local]
    call ctx_make_current
    mov rax, [rbx + PyDecManager.local]
    INCREF rax
    pop rbx
    leave
    ret
END_FUNC manager_enter

;; manager_exit(rdi = args) -> rax = None, the context before being current again
DEF_FUNC_LOCAL manager_exit
    mov rdi, [rdi]
    mov rdi, [rdi + PyDecManager.global]
    call ctx_make_current
    RET_NONE
    leave
    ret
END_FUNC manager_exit

;; ############################################################################
;;                       THE MODULE
;; ############################################################################

;; ctx_init_types() -> nothing; fills in the dicts of the three static types
DEF_FUNC_LOCAL ctx_init_types
    push rbx
    push r12
    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel ctx_method_new]
    call dict_add_new
    xor r12d, r12d
.method:
    lea rax, [rel ctx_methods]
    mov rdi, rbx
    mov rsi, [rax + r12]
    mov rdx, [rax + r12 + 8]
    mov rcx, [rax + r12 + 16]
    mov r8, [rax + r12 + 24]
    call add_method_to_dict_checked
    add r12d, 32
    cmp r12d, ctx_methods_end - ctx_methods
    jb .method
    DEC_GETSET ctx_n_prec, ctx_get_prec, ctx_set_prec
    DEC_GETSET ctx_n_emax, ctx_get_emax, ctx_set_emax
    DEC_GETSET ctx_n_emin, ctx_get_emin, ctx_set_emin
    DEC_GETSET ctx_n_rounding, ctx_get_rounding, ctx_set_rounding
    DEC_GETSET ctx_n_capitals, ctx_get_capitals, ctx_set_capitals
    DEC_GETSET ctx_n_clamp, ctx_get_clamp, ctx_set_clamp
    CSTRING rdi, "__module__"
    CSTRING rsi, "decimal"
    mov rdx, rbx
    call core_publish_str
    lea rdi, [rel dec_context_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods

    call dict_new
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel sd_method_new]
    call dict_add_new
    xor r12d, r12d
.signal_method:
    lea rax, [rel sd_methods]
    mov rdi, rbx
    mov rsi, [rax + r12]
    mov rdx, [rax + r12 + 8]
    mov rcx, [rax + r12 + 16]
    mov r8, [rax + r12 + 24]
    call add_method_to_dict_checked
    add r12d, 32
    cmp r12d, sd_methods_end - sd_methods
    jb .signal_method
    lea rdi, [rel dec_sigmixin_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    mov esi, SL_COMPARE | SL_NO_HASH
    extern type_add_slots
    call type_add_slots

    call dict_new
    mov rbx, rax
    ADD_FN_N ctx_d_enter, manager_enter, 1, 1
    ADD_FN_N ctx_d_exit, manager_exit, 1, -1
    lea rdi, [rel dec_manager_type]
    mov [rdi + PyTypeObject.tp_dict], rbx
    call type_stamp_methods
    pop r12
    pop rbx
    leave
    ret
END_FUNC ctx_init_types

;; dm_class(rdi = the metaclass to call, rsi = a name, a C string, rdx = a tuple
;;   of bases, the reference taken) -> rax = a new class of module "decimal"
;; Fails: 0
DCL_DICT  equ 8                 ; type()'s three arguments, an upward array
DCL_BASES equ 16
DCL_NAME  equ 24
DCL_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dm_class, DCL_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - DCL_BASES], rdx
    mov rdi, rsi
    call str_from_cstr_heap
    mov [rbp - DCL_NAME], rax
    call dict_new
    mov [rbp - DCL_DICT], rax
    CSTRING rdi, "__module__"
    CSTRING rsi, "decimal"
    mov rdx, rax
    call core_publish_str
    mov rdi, rbx
    lea rsi, [rbp - DCL_NAME]
    mov edx, 3
    call obj_call_n             ; err: 0 is the answer then
    mov rbx, rax
    mov rdi, [rbp - DCL_NAME]
    call obj_decref
    mov rdi, [rbp - DCL_BASES]
    call obj_decref
    mov rdi, [rbp - DCL_DICT]
    call obj_decref
    mov rax, rbx
    pop rbx
    leave
    ret
END_FUNC dm_class

;; dm_bases(rdi, rsi, rdx = types, or 0 for fewer) -> rax = a tuple of them
DMB_COUNT equ 8
DMB_FRAME equ 8                 ; + 3 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dm_bases, DMB_FRAME
    push rdx
    push rsi
    push rdi
    mov eax, 3
    test rdx, rdx
    jnz .count
    mov eax, 2
    mov ecx, 1
    test rsi, rsi
    cmovz eax, ecx
.count:
    mov edi, eax
    mov [rbp - DMB_COUNT], rdi
    call tuple_new
    mov rcx, [rbp - DMB_COUNT]
    mov r8, [rax + PyTupleObject.ob_item]
.next:
    mov rdx, [rsp + rcx*8 - 8]
    INCREF_OBJ rdx, rsi
    mov [r8 + rcx*8 - 8], rdx
    dec ecx
    jnz .next
    leave
    ret
END_FUNC dm_bases

;; dm_exceptions(rdi = the module's dict) -> rax = 0; makes and publishes the
;;   exceptions, and fills dec_signal_types and dec_condition_types
;; Fails: -1
DEX_ROOT  equ 8
DEX_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC_LOCAL dm_exceptions, DEX_FRAME
    push rbx
    push r12
    mov r12, rdi
    lea rdi, [rel exc_ArithmeticError_type]
    xor esi, esi
    xor edx, edx
    call dm_bases
    lea rdi, [rel type_type]
    lea rsi, [rel dm_n_DecimalException]
    mov rdx, rax
    call dm_class
    ERR_NULL .fail
    mov [rbp - DEX_ROOT], rax
    lea rdi, [rel dm_n_DecimalException]
    mov rsi, rax
    mov rdx, r12
    call core_publish
    xor ebx, ebx
.next:
    ; A base is an index into those already made, or an address.
    lea rax, [rel dm_exception_table]
    add rax, rbx
    mov rdi, [rax + 16]
    mov rsi, [rax + 24]
    mov rdx, [rax + 32]
    lea rcx, [rel dec_signal_types]
%macro DEX_BASE 1
    cmp %1, DX_ROOT
    ja %%address                ; a type's address
    jb %%made
    mov %1, [rbp - DEX_ROOT]
    jmp %%address
%%made:
    test %1, %1
    jz %%address                ; none
    mov %1, [rcx + %1*8 - 8]
%%address:
%endmacro
    DEX_BASE rdi
    DEX_BASE rsi
    DEX_BASE rdx
    call dm_bases
    lea rcx, [rel dm_exception_table]
    lea rdi, [rel type_type]
    mov rsi, [rcx + rbx]
    mov rdx, rax
    call dm_class
    ERR_NULL .fail
    lea rcx, [rel dm_exception_table]
    mov rdx, [rcx + rbx + 8]
    mov [rdx], rax              ; held for good
    mov rdi, [rcx + rbx]
    mov rsi, rax
    mov rdx, r12
    call core_publish
    add ebx, 40
    cmp ebx, dm_exception_table_end - dm_exception_table
    jb .next
    ; The list a trapped condition carries has InvalidOperation first, its own
    ; conditions, and then the other signals.
    lea rsi, [rel dec_signal_types]
    lea rdi, [rel dec_condition_types]
    mov rax, [rsi]
    mov [rdi], rax
    mov ecx, 1
.signal:
    mov rax, [rsi + rcx*8]
    mov [rdi + (CONDITION_COUNT - 1)*8 + rcx*8], rax
    inc ecx
    cmp ecx, SIGNAL_COUNT
    jb .signal
    xor eax, eax
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rax, -1
    pop r12
    pop rbx
    leave
    ret
END_FUNC dm_exceptions

;; dm_fetch(rdi = a module's name, rsi = an attribute's, C strings) -> rax = the
;;   attribute
;; Fails: 0
DEF_FUNC_LOCAL dm_fetch
    push rbx
    push rsi
    call dec_import
    pop rsi
    push rsi
    ERR_NULL .out
    mov rbx, rax
    mov rdi, rax
    call dec_getattr            ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rax, rbx
.out:
    pop rsi
    pop rbx
    leave
    ret
END_FUNC dm_fetch

;; dm_fetch_all() -> rax = 0; registers Decimal as a Number, and makes
;;   DecimalTuple and SignalDict
;; Fails: -1
DFE_ARGS  equ 16                ; two arguments of a call, an upward array
DFE_FRAME equ 24                ; + 1 push = 32, 16-aligned
DEF_FUNC_LOCAL dm_fetch_all, DFE_FRAME
    push rbx
    lea rdi, [rel dm_n_numbers]
    lea rsi, [rel dm_n_Rational]
    call dm_fetch
    ERR_NULL .fail
    mov [rel dec_rational], rax
    lea rdi, [rel dm_n_numbers]
    lea rsi, [rel dm_n_Number]
    call dm_fetch
    ERR_NULL .fail
    mov rbx, rax
    mov rdi, rax
    lea rsi, [rel dm_n_register]
    call dec_getattr            ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    test rbx, rbx
    jz .fail
    lea rax, [rel decimal_type]
    mov [rbp - DFE_ARGS], rax
    mov rdi, rbx
    lea rsi, [rbp - DFE_ARGS]
    mov edx, 1
    call obj_call_n             ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    test rbx, rbx
    jz .fail
    mov rdi, rbx
    DECREF_V rdi, rax

    lea rdi, [rel dm_n_collections]
    lea rsi, [rel dm_n_namedtuple]
    call dm_fetch
    ERR_NULL .fail
    mov rbx, rax
    lea rdi, [rel dm_n_DecimalTuple]
    call str_from_cstr_heap
    mov [rbp - DFE_ARGS], rax
    CSTRING rdi, "sign digits exponent"
    call str_from_cstr_heap
    mov [rbp - DFE_ARGS + 8], rax
    mov rdi, rbx
    lea rsi, [rbp - DFE_ARGS]
    mov edx, 2
    call obj_call_n             ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    mov rdi, [rbp - DFE_ARGS]
    call obj_decref
    mov rdi, [rbp - DFE_ARGS + 8]
    call obj_decref
    test rbx, rbx
    jz .fail
    mov [rel dec_tuple_type], rbx
    CSTRING rdi, "__module__"
    CSTRING rsi, "decimal"
    mov rdx, [rbx + PyTypeObject.tp_dict]
    call core_publish_str

    lea rdi, [rel dm_n_abc]
    lea rsi, [rel dm_n_MutableMapping]
    call dm_fetch
    ERR_NULL .fail
    mov rbx, rax
    lea rdi, [rel dec_sigmixin_type]
    mov rsi, rax
    xor edx, edx
    call dm_bases
    lea rdi, [rel type_type]
    CSTRING rsi, "SignalDict"
    mov rdx, rax
    call dm_class               ; err: 0 is the answer then
    mov rdi, rbx
    mov rbx, rax
    call obj_decref
    test rbx, rbx
    jz .fail
    mov [rel dec_sigdict_type], rbx
    xor eax, eax
    pop rbx
    leave
    ret
.fail:
    mov rax, -1
    pop rbx
    leave
    ret
END_FUNC dm_fetch_all

;; decimal_module_create() -> rax = the _decimal module
;; Fails: 0
DMC_NAME  equ 8
DMC_FRAME equ 16                ; + 2 pushes = 32, 16-aligned
DEF_FUNC decimal_module_create, DMC_FRAME
    push rbx
    push r12
    mov edi, DEC_INLINE_WORDS
    call mpd_setminalloc
    call dec_init_type
    call ctx_init_types
    xor ebx, ebx
    call dm_fetch_all
    ERR_M1 .fail
    call dict_new
    mov rbx, rax
    mov rdi, rax
    call dm_exceptions
    ERR_M1 .fail
    mov edi, SIGNAL_COUNT
    call tuple_new
    mov [rel sd_signals], rax
    mov rdx, [rax + PyTupleObject.ob_item]
    lea rsi, [rel dec_signal_types]
    xor ecx, ecx
.signal:
    mov rax, [rsi + rcx*8]
    INCREF rax
    mov [rdx + rcx*8], rax
    inc ecx
    cmp ecx, SIGNAL_COUNT
    jb .signal

    xor r12d, r12d
.rounding:
    lea rax, [rel mpd_round_string]
    mov rdi, [rax + r12*8]
    call str_intern_cstr
    lea rcx, [rel dec_rounding_names]
    mov [rcx + r12*8], rax
    lea rcx, [rel mpd_round_string]
    mov rdi, [rcx + r12*8]
    mov rsi, rax
    mov rdx, rbx
    call core_publish
    inc r12d
    cmp r12d, RND_COUNT
    jb .rounding

    ; The contexts everyone else's settings come from
    lea rdi, [rel dec_context_type]
    call ctx_alloc
    mov [rel dec_default_context], rax
    lea rdi, [rel dec_context_type]
    call ctx_alloc
    mov qword [rax + PyDecContext.ctx + MpdCtx.prec], 9
    or dword [rax + PyDecContext.ctx + MpdCtx.traps], DC_UNDERFLOW | DC_CLAMPED
    mov dword [rax + PyDecContext.ctx + MpdCtx.round], RND_HALF_UP
    mov [rel dec_basic_context], rax
    lea rdi, [rel dec_context_type]
    call ctx_alloc
    mov qword [rax + PyDecContext.ctx + MpdCtx.prec], 9
    mov dword [rax + PyDecContext.ctx + MpdCtx.traps], 0
    mov [rel dec_extended_context], rax
    CSTRING rdi, "decimal_context"
    call str_from_cstr_heap
    mov [rbp - DMC_NAME], rax
    lea rdi, [rel contextvar_type]
    lea rsi, [rbp - DMC_NAME]
    mov edx, 1
    call obj_call_n
    ERR_NULL .fail
    mov [rel dec_context_var], rax
    mov rdi, [rbp - DMC_NAME]
    call obj_decref

    xor r12d, r12d
.entry:
    lea rax, [rel dm_entries]
    mov rdi, [rax + r12]
    mov rsi, [rax + r12 + 8]
    cmp dword [rax + r12 + 16], 0
    je .direct
    mov rsi, [rsi]
.direct:
    mov rdx, rbx
    call core_publish
    add r12d, 24
    cmp r12d, dm_entries_end - dm_entries
    jb .entry

    xor r12d, r12d
.constant:
    lea rax, [rel dm_constants]
    mov rdi, [rax + r12 + 8]
    call val_from_i64
    push rax
    push rax
    lea rcx, [rel dm_constants]
    mov rdi, [rcx + r12]
    mov rsi, rax
    mov rdx, rbx
    call core_publish
    pop rdi
    pop rdi
    DECREF_V rdi, rax
    add r12d, 16
    cmp r12d, dm_constants_end - dm_constants
    jb .constant

    ADD_FN_N dm_n_getcontext, dm_getcontext, 0, 0
    ADD_FN_N dm_n_setcontext, dm_setcontext, 1, 1
    ADD_FN_NK dm_n_localcontext, dm_localcontext, 0, 9
    CSTRING rdi, "__version__"
    CSTRING rsi, "1.70"
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "__libmpdec_version__"
    CSTRING rsi, "2.5.1"
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "__doc__"
    CSTRING rsi, "C decimal arithmetic module"
    mov rdx, rbx
    call core_publish_str
    CSTRING rdi, "decimal"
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
.out:
    pop r12
    pop rbx
    leave
    ret
.fail:
    mov rdi, rbx
    XDECREF_V rdi, rax
    RET_NULL
    jmp .out
END_FUNC decimal_module_create

section .rodata
CLINIC_SPEC ctx_spec, "", 0, 0, 8, 8, "prec", "rounding", "Emin", "Emax", "capitals", "clamp", "flags", "traps"
CLINIC_SPEC dm_local_spec, "", 0, 0, 9, 9, "ctx", "prec", "rounding", "Emin", "Emax", "capitals", "clamp", "flags", "traps"
CLINIC_SPEC ctx_power_spec, "", 0, 2, 3, 3, "a", "b", "modulo"

;; By the position of each parameter, and the order they take effect in
CTX_SET_FLAGS equ 6
align 8
ctx_setters:
    dq ctx_set_prec, ctx_set_rounding, ctx_set_emin, ctx_set_emax
    dq ctx_set_capitals, ctx_set_clamp, ctx_set_flags, ctx_set_traps
ctx_set_order: db 0, 1, 2, 3, 4, 5, 7, CTX_SET_FLAGS

;; What each bit of a status word is called in a Context's repr
align 8
ctx_signal_names:
    dq dm_n_Clamped, dm_n_InvalidOperation, dm_n_DivisionByZero
    dq dm_n_InvalidOperation, dm_n_InvalidOperation, dm_n_InvalidOperation
    dq dm_n_Inexact, dm_n_InvalidOperation, dm_n_InvalidOperation
    dq dm_n_InvalidOperation, dm_n_FloatOperation, dm_n_Overflow
    dq dm_n_Rounded, dm_n_Subnormal, dm_n_Underflow

;; name, function, least arguments, most
ctx_methods:
    dq ctx_s_abs, ctx_method_abs, 2, 2
    dq ctx_s_exp, ctx_method_exp, 2, 2
    dq ctx_s_ln, ctx_method_ln, 2, 2
    dq ctx_s_log10, ctx_method_log10, 2, 2
    dq ctx_s_minus, ctx_method_minus, 2, 2
    dq ctx_s_next_minus, ctx_method_next_minus, 2, 2
    dq ctx_s_next_plus, ctx_method_next_plus, 2, 2
    dq ctx_s_normalize, ctx_method_normalize, 2, 2
    dq ctx_s_plus, ctx_method_plus, 2, 2
    dq ctx_s_to_integral_value, ctx_method_to_integral_value, 2, 2
    dq ctx_s_to_integral_exact, ctx_method_to_integral_exact, 2, 2
    dq ctx_s_sqrt, ctx_method_sqrt, 2, 2
    dq ctx_s_logb, ctx_method_logb, 2, 2
    dq ctx_s_logical_invert, ctx_method_logical_invert, 2, 2
    dq ctx_s_copy_abs, ctx_method_copy_abs, 2, 2
    dq ctx_s_copy_negate, ctx_method_copy_negate, 2, 2
    dq ctx_s_to_integral, ctx_method_to_integral_value, 2, 2
    dq ctx_s_add, ctx_method_add, 3, 3
    dq ctx_s_compare, ctx_method_compare, 3, 3
    dq ctx_s_compare_signal, ctx_method_compare_signal, 3, 3
    dq ctx_s_divide, ctx_method_divide, 3, 3
    dq ctx_s_divide_int, ctx_method_divide_int, 3, 3
    dq ctx_s_max, ctx_method_max, 3, 3
    dq ctx_s_max_mag, ctx_method_max_mag, 3, 3
    dq ctx_s_min, ctx_method_min, 3, 3
    dq ctx_s_min_mag, ctx_method_min_mag, 3, 3
    dq ctx_s_multiply, ctx_method_multiply, 3, 3
    dq ctx_s_next_toward, ctx_method_next_toward, 3, 3
    dq ctx_s_quantize, ctx_method_quantize, 3, 3
    dq ctx_s_remainder, ctx_method_remainder, 3, 3
    dq ctx_s_remainder_near, ctx_method_remainder_near, 3, 3
    dq ctx_s_subtract, ctx_method_subtract, 3, 3
    dq ctx_s_compare_total, ctx_method_compare_total, 3, 3
    dq ctx_s_compare_total_mag, ctx_method_compare_total_mag, 3, 3
    dq ctx_s_copy_sign, ctx_method_copy_sign, 3, 3
    dq ctx_s_logical_and, ctx_method_logical_and, 3, 3
    dq ctx_s_logical_or, ctx_method_logical_or, 3, 3
    dq ctx_s_logical_xor, ctx_method_logical_xor, 3, 3
    dq ctx_s_rotate, ctx_method_rotate, 3, 3
    dq ctx_s_scaleb, ctx_method_scaleb, 3, 3
    dq ctx_s_shift, ctx_method_shift, 3, 3
    dq ctx_s_is_finite, ctx_method_is_finite, 2, 2
    dq ctx_s_is_infinite, ctx_method_is_infinite, 2, 2
    dq ctx_s_is_nan, ctx_method_is_nan, 2, 2
    dq ctx_s_is_normal, ctx_method_is_normal, 2, 2
    dq ctx_s_is_qnan, ctx_method_is_qnan, 2, 2
    dq ctx_s_is_signed, ctx_method_is_signed, 2, 2
    dq ctx_s_is_snan, ctx_method_is_snan, 2, 2
    dq ctx_s_is_subnormal, ctx_method_is_subnormal, 2, 2
    dq ctx_s_is_zero, ctx_method_is_zero, 2, 2
    dq ctx_s_divmod, ctx_method_divmod, 3, 3
    dq ctx_s_same_quantum, ctx_method_same_quantum, 3, 3
    dq ctx_s_power, ctx_method_power, 1, BUILTIN_MAX_KW(4)
    dq ctx_s_fma, ctx_method_fma, 4, 4
    dq ctx_s_Etiny, ctx_method_etiny, 1, 1
    dq ctx_s_Etop, ctx_method_etop, 1, 1
    dq ctx_s_radix, ctx_method_radix, 1, 1
    dq ctx_s_is_canonical, ctx_method_is_canonical, 2, 2
    dq ctx_s__apply, ctx_method_apply, 2, 2
    dq ctx_s_canonical, ctx_method_canonical, 2, 2
    dq ctx_s_copy_decimal, ctx_method_copy_decimal, 2, 2
    dq ctx_s_number_class, ctx_method_number_class, 2, 2
    dq ctx_s_to_sci_string, ctx_method_to_sci_string, 2, 2
    dq ctx_s_to_eng_string, ctx_method_to_eng_string, 2, 2
    dq ctx_s_clear_flags, ctx_method_clear_flags, 1, 1
    dq ctx_s_clear_traps, ctx_method_clear_traps, 1, 1
    dq ctx_s_copy, ctx_method_copy, 1, 1
    dq ctx_s_create_decimal, ctx_method_create_decimal, 1, 2
    dq ctx_s_create_decimal_from_float, ctx_method_from_float, 2, 2
    dq ctx_d_init, ctx_method_init, 1, -2 - 9
    dq mn___repr__, ctx_method_repr, 1, 1
    dq mn___reduce__, ctx_method_reduce, 1, 1
    dq ctx_s___copy__, ctx_method_copy, 1, 1
    dq mn___getattribute__, object_method_getattribute, 2, 2
    dq ctx_s___setattr__, object_method_setattr, 3, 3
    dq ctx_s___delattr__, ctx_method_delattr, 2, 2
ctx_methods_end:
sd_methods:
    dq ctx_d_init, sd_method_init, 1, -1
    dq mn___repr__, sd_method_repr, 1, 1
    dq mn___len__, sd_method_len, 1, 1
    dq mn___iter__, sd_method_iter, 1, 1
    dq mn___getitem__, sd_method_getitem, 2, 2
    dq ctx_d_setitem, sd_method_setitem, 3, 3
    dq ctx_d_delitem, sd_method_delitem, 2, 2
    dq mn___getattribute__, object_method_getattribute, 2, 2
    dq ctx_s_copy, sd_method_copy, 1, 1
sd_methods_end:

;; name, where the class goes, and up to three bases: DX_ROOT, the number of one
;; made before, from 1 in the order of dec_signal_types, or an address
DX_ROOT equ 100
%define SIG(n) dec_signal_types + (n)*8
%define COND(n) dec_condition_types + (n)*8
dm_exception_table:
    dq dm_n_Clamped, SIG(8), DX_ROOT, 0, 0
    dq dm_n_Rounded, SIG(7), DX_ROOT, 0, 0
    dq dm_n_Inexact, SIG(6), DX_ROOT, 0, 0
    dq dm_n_Subnormal, SIG(5), DX_ROOT, 0, 0
    dq dm_n_Underflow, SIG(4), 7, 8, 6
    dq dm_n_Overflow, SIG(3), 7, 8, 0
    dq dm_n_DivisionByZero, SIG(2), DX_ROOT, exc_ZeroDivisionError_type, 0
    dq dm_n_FloatOperation, SIG(1), DX_ROOT, exc_TypeError_type, 0
    dq dm_n_InvalidOperation, SIG(0), DX_ROOT, 0, 0
    dq dm_n_ConversionSyntax, COND(1), 1, 0, 0
    dq dm_n_DivisionImpossible, COND(2), 1, 0, 0
    dq dm_n_DivisionUndefined, COND(3), 1, exc_ZeroDivisionError_type, 0
    dq dm_n_InvalidContext, COND(4), 1, 0, 0
dm_exception_table_end:

;; name, object, 1 when that is where the object's address is kept
dm_entries:
    dq dm_n_Decimal, decimal_type, 0
    dq dm_n_Context, dec_context_type, 0
    dq dm_n_DecimalTuple, dec_tuple_type, 1
    dq dm_n_DefaultContext, dec_default_context, 1
    dq dm_n_BasicContext, dec_basic_context, 1
    dq dm_n_ExtendedContext, dec_extended_context, 1
    dq dm_n_HAVE_THREADS, bool_true, 0
    dq dm_n_HAVE_CONTEXTVAR, bool_true, 0
dm_entries_end:
dm_constants:
    dq dm_n_MAX_PREC, MPD_MAX_PREC
    dq dm_n_MAX_EMAX, MPD_MAX_PREC
    dq dm_n_MIN_EMIN, -MPD_MAX_PREC
    dq dm_n_MIN_ETINY, MPD_MIN_ETINY
dm_constants_end:

ctx_s_abs: db "abs", 0
ctx_s_exp: db "exp", 0
ctx_s_ln: db "ln", 0
ctx_s_log10: db "log10", 0
ctx_s_minus: db "minus", 0
ctx_s_next_minus: db "next_minus", 0
ctx_s_next_plus: db "next_plus", 0
ctx_s_normalize: db "normalize", 0
ctx_s_plus: db "plus", 0
ctx_s_to_integral_value: db "to_integral_value", 0
ctx_s_to_integral_exact: db "to_integral_exact", 0
ctx_s_sqrt: db "sqrt", 0
ctx_s_logb: db "logb", 0
ctx_s_logical_invert: db "logical_invert", 0
ctx_s_copy_abs: db "copy_abs", 0
ctx_s_copy_negate: db "copy_negate", 0
ctx_s_to_integral: db "to_integral", 0
ctx_s_add: db "add", 0
ctx_s_compare: db "compare", 0
ctx_s_compare_signal: db "compare_signal", 0
ctx_s_divide: db "divide", 0
ctx_s_divide_int: db "divide_int", 0
ctx_s_max: db "max", 0
ctx_s_max_mag: db "max_mag", 0
ctx_s_min: db "min", 0
ctx_s_min_mag: db "min_mag", 0
ctx_s_multiply: db "multiply", 0
ctx_s_next_toward: db "next_toward", 0
ctx_s_quantize: db "quantize", 0
ctx_s_remainder: db "remainder", 0
ctx_s_remainder_near: db "remainder_near", 0
ctx_s_subtract: db "subtract", 0
ctx_s_compare_total: db "compare_total", 0
ctx_s_compare_total_mag: db "compare_total_mag", 0
ctx_s_copy_sign: db "copy_sign", 0
ctx_s_logical_and: db "logical_and", 0
ctx_s_logical_or: db "logical_or", 0
ctx_s_logical_xor: db "logical_xor", 0
ctx_s_rotate: db "rotate", 0
ctx_s_scaleb: db "scaleb", 0
ctx_s_shift: db "shift", 0
ctx_s_is_finite: db "is_finite", 0
ctx_s_is_infinite: db "is_infinite", 0
ctx_s_is_nan: db "is_nan", 0
ctx_s_is_normal: db "is_normal", 0
ctx_s_is_qnan: db "is_qnan", 0
ctx_s_is_signed: db "is_signed", 0
ctx_s_is_snan: db "is_snan", 0
ctx_s_is_subnormal: db "is_subnormal", 0
ctx_s_is_zero: db "is_zero", 0
ctx_s_divmod: db "divmod", 0
ctx_s_same_quantum: db "same_quantum", 0
ctx_s_power: db "power", 0
ctx_s_fma: db "fma", 0
ctx_s_Etiny: db "Etiny", 0
ctx_s_Etop: db "Etop", 0
ctx_s_radix: db "radix", 0
ctx_s_is_canonical: db "is_canonical", 0
ctx_s__apply: db "_apply", 0
ctx_s_canonical: db "canonical", 0
ctx_s_copy_decimal: db "copy_decimal", 0
ctx_s_number_class: db "number_class", 0
ctx_s_to_sci_string: db "to_sci_string", 0
ctx_s_to_eng_string: db "to_eng_string", 0
ctx_s_clear_flags: db "clear_flags", 0
ctx_s_clear_traps: db "clear_traps", 0
ctx_s_copy: db "copy", 0
ctx_s_create_decimal: db "create_decimal", 0
ctx_s_create_decimal_from_float: db "create_decimal_from_float", 0
ctx_s___copy__: db "__copy__", 0
ctx_s___setattr__: db "__setattr__", 0
ctx_s___delattr__: db "__delattr__", 0
ctx_d_delitem: db "__delitem__", 0
ctx_d_enter: db "__enter__", 0
ctx_d_exit: db "__exit__", 0
ctx_d_init: db "__init__", 0
ctx_d_setitem: db "__setitem__", 0
ctx_n_prec:     db "prec", 0
ctx_n_emax:     db "Emax", 0
ctx_n_emin:     db "Emin", 0
ctx_n_rounding: db "rounding", 0
ctx_n_capitals: db "capitals", 0
ctx_n_clamp:    db "clamp", 0
dm_n_DecimalException: db "DecimalException", 0
dm_n_Clamped: db "Clamped", 0
dm_n_Rounded: db "Rounded", 0
dm_n_Inexact: db "Inexact", 0
dm_n_Subnormal: db "Subnormal", 0
dm_n_Underflow: db "Underflow", 0
dm_n_Overflow: db "Overflow", 0
dm_n_DivisionByZero: db "DivisionByZero", 0
dm_n_FloatOperation: db "FloatOperation", 0
dm_n_InvalidOperation: db "InvalidOperation", 0
dm_n_ConversionSyntax: db "ConversionSyntax", 0
dm_n_DivisionImpossible: db "DivisionImpossible", 0
dm_n_DivisionUndefined: db "DivisionUndefined", 0
dm_n_InvalidContext: db "InvalidContext", 0
dm_n_Decimal: db "Decimal", 0
dm_n_Context: db "Context", 0
dm_n_DecimalTuple: db "DecimalTuple", 0
dm_n_DefaultContext: db "DefaultContext", 0
dm_n_BasicContext: db "BasicContext", 0
dm_n_ExtendedContext: db "ExtendedContext", 0
dm_n_HAVE_THREADS: db "HAVE_THREADS", 0
dm_n_HAVE_CONTEXTVAR: db "HAVE_CONTEXTVAR", 0
dm_n_MAX_PREC: db "MAX_PREC", 0
dm_n_MAX_EMAX: db "MAX_EMAX", 0
dm_n_MIN_EMIN: db "MIN_EMIN", 0
dm_n_MIN_ETINY: db "MIN_ETINY", 0
dm_n_getcontext: db "getcontext", 0
dm_n_setcontext: db "setcontext", 0
dm_n_localcontext: db "localcontext", 0
dm_n_numbers: db "numbers", 0
dm_n_Rational: db "Rational", 0
dm_n_Number: db "Number", 0
dm_n_register: db "register", 0
dm_n_collections: db "collections", 0
dm_n_namedtuple: db "namedtuple", 0
dm_n_MutableMapping: db "MutableMapping", 0
dm_n_abc: db "_collections_abc", 0
sd_bad_signal:
    db "valid values for signals are:", 10
    db "  [InvalidOperation, FloatOperation, DivisionByZero,", 10
    db "   Overflow, Underflow, Subnormal, Inexact, Rounded,", 10
    db "   Clamped]", 0
sd_repr_format:
    db "{<class 'decimal.%s'>:%s, <class 'decimal.%s'>:%s, <class 'decimal.%s'>:%s, "
    db "<class 'decimal.%s'>:%s, <class 'decimal.%s'>:%s, <class 'decimal.%s'>:%s, "
    db "<class 'decimal.%s'>:%s, <class 'decimal.%s'>:%s, <class 'decimal.%s'>:%s}", 0
ctx_tp_name:     db "decimal.Context", 0
sd_tp_name:      db "decimal.SignalDictMixin", 0
manager_tp_name: db "decimal.ContextManager", 0

section .data
TYPE_BEGIN dec_context_type, ctx_tp_name, PyDecContext_size
TYPE_SLOT tp_dealloc, ctx_dealloc
TYPE_SLOT tp_repr, ctx_repr
TYPE_SLOT tp_getattr, ctx_getattr
TYPE_SLOT tp_setattr, ctx_setattr
TYPE_SLOT tp_new, ctx_construct
TYPE_SLOT tp_flags, TYPE_FLAG_BASETYPE | TYPE_FLAG_MRO_HAS_DATA_DESCR
TYPE_SLOT tp_traverse, ctx_traverse
TYPE_SLOT tp_clear, ctx_clear
TYPE_END

TYPE_BEGIN dec_sigmixin_type, sd_tp_name, PySignalDict_size
TYPE_SLOT tp_dealloc, gc_dealloc
TYPE_SLOT tp_repr, sd_repr
TYPE_SLOT tp_hash, hash_not_implemented
TYPE_SLOT tp_setattr, instance_setattr
TYPE_SLOT tp_richcompare, sd_richcompare
TYPE_SLOT tp_iter, sd_iter
TYPE_SLOT tp_new, sd_construct
TYPE_SLOT tp_as_mapping, sd_mapping
TYPE_SLOT tp_flags, TYPE_FLAG_BASETYPE
TYPE_SLOT tp_traverse, sd_traverse
TYPE_SLOT tp_clear, sd_clear
TYPE_END

TYPE_BEGIN dec_manager_type, manager_tp_name, PyDecManager_size
TYPE_SLOT tp_dealloc, manager_dealloc
TYPE_SLOT tp_flags, TYPE_FLAG_FINAL
TYPE_END

align 8
sd_mapping:
istruc PyMappingMethods
    at PyMappingMethods.mp_length, dq sd_len
    at PyMappingMethods.mp_subscript, dq sd_subscript
    at PyMappingMethods.mp_ass_subscript, dq sd_ass_subscript
iend

section .bss
alignb 8
dec_sigdict_type:     resq 1    ; SignalDict, made from the mixin
sd_signals:           resq 1    ; a tuple of the signals
dec_basic_context:    resq 1
dec_extended_context: resq 1
