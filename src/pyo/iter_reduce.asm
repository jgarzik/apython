; iter_reduce.asm - what the builtin iterators answer to pickle.
;
; CPython gives every one of its iterators a __reduce__, and pickle, copy and
; deepcopy all go through it: an object with none of its own falls back to
; copyreg's, which refuses anything it cannot rebuild from a class and a state
; dict.  So `pickle.dumps(iter([1,2,3]))` was "cannot pickle 'list_iterator'
; object" here, and so was every range, slice, Ellipsis and NotImplemented --
; 2,106 error lines over 28 of CPython's test modules, the largest single
; cluster in the sweep, and test_range was 192 of it against 28 tests.
;
; The shapes are CPython's, taken from the running interpreter rather than
; transcribed:
;
;   a sequence iterator   (iter, (seq,), index)   -- and (iter, (empty,)) once
;                                                     it_seq has been dropped
;   a range iterator      (iter, (range(current, stop, step),), None)
;   range                 (range, (start, stop, step))
;   slice                 (slice, (start, stop, step))
;   Ellipsis              'Ellipsis'
;   NotImplemented        'NotImplemented'
;
; The empty is the sequence's OWN empty -- '' for a str iterator, [] for a
; list's -- because CPython has a reduce per iterator type and each builds its
; own.  A str iterator's index is a CODE POINT index there and a byte index
; here, so that one is converted; for ASCII, which is the common case, the two
; are equal and the conversion is a compare.
;
; __setstate__ is the other half: pickle applies it after rebuilding, and a
; program can call it directly.  CPython clamps rather than refusing -- a
; negative index means the start and one past the end means exhausted -- and
; so does this.

%include "macros.inc"
%include "object.inc"
%include "opcodes.inc"
%include "value.inc"

extern builtin_len
extern dict_get
extern tuple_new
extern list_new
extern str_new_heap
extern obj_incref
extern obj_decref
extern obj_as_index
extern str_from_cstr_heap
extern builtins_dict_global
extern str_byte_to_cp
extern str_cp_offset
extern str_iter_type
extern exc_TypeError_type
extern set_exception
extern range_new
extern range_new_v
extern range_obj_type
extern slice_type

section .text

;; ============================================================================
;; ir_iter_builtin() -> rax = the `iter` builtin Value (OWNED), or 0 (exc set)
;; ============================================================================
IIB_DICT  equ 8
IIB_NAME  equ 16
IIB_FRAME equ 16            ; 0 pushes, 16-aligned
DEF_FUNC ir_iter_builtin, IIB_FRAME
    ; Check if the current frame runs with a custom builtins mapping
    ; (e.g. exec/eval with a restricted __builtins__).
    mov rax, [gs:ThreadState.eval_saved_r12]
    test rax, rax
    jz .iib_default
    mov rdi, [rax + PyFrame.builtins]
    test rdi, rdi
    jz .iib_default
    cmp rdi, [rel builtins_dict_global]
    je .iib_default
    mov [rbp - IIB_DICT], rdi
    CSTRING rdi, "iter"
    call str_from_cstr_heap
    mov [rbp - IIB_NAME], rax
    mov rdi, [rbp - IIB_DICT]
    mov rsi, rax
    extern ns_mapping_get
    call ns_mapping_get         ; err: 0 checked below
    mov [rbp - IIB_DICT], rax
    mov rdi, [rbp - IIB_NAME]
    call obj_decref
    mov rax, [rbp - IIB_DICT]
    test rax, rax
    jnz .iib_done               ; owned Value from ns_mapping_get
    jmp .iib_missing
.iib_default:
    mov rdi, [rel builtins_dict_global]
    test rdi, rdi
    jz .iib_missing
    mov [rbp - IIB_DICT], rdi
    CSTRING rdi, "iter"
    call str_from_cstr_heap
    mov [rbp - IIB_NAME], rax
    mov rdi, [rbp - IIB_DICT]
    mov rsi, rax
    call dict_get       ; err: 0 checked below (returns owned Value)
    mov [rbp - IIB_DICT], rax
    mov rdi, [rbp - IIB_NAME]
    call obj_decref             ; the name
    mov rax, [rbp - IIB_DICT]
    test rax, rax
    jnz .iib_done               ; owned Value from dict_get
.iib_missing:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .iib_none
    extern exc_AttributeError_type
    SET_EXC exc_AttributeError_type, "iter"
.iib_none:
    xor eax, eax
.iib_done:
    leave
    ret
END_FUNC ir_iter_builtin

;; ============================================================================
;; ir_reduce_tuple(rdi = callable, rsi = args tuple (reference taken),
;;                 rdx = state Value, rcx = 1 when there IS a state)
;;   -> rax = the reduce tuple as a Value, or 0
;;
;; A two-tuple when there is no state and a three-tuple when there is, which is
;; exactly the difference pickle reads: a state is passed to __setstate__ and
;; an absent one is not.  None is a real state for a range iterator, so the
;; presence flag is separate from the value.
;; ============================================================================
IRT_CALL  equ 8
IRT_ARGS  equ 16
IRT_STATE equ 24
IRT_HAVE  equ 32
IRT_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC ir_reduce_tuple, IRT_FRAME
    push rbx
    mov [rbp - IRT_CALL], rdi
    mov [rbp - IRT_ARGS], rsi
    mov [rbp - IRT_STATE], rdx
    mov [rbp - IRT_HAVE], rcx

    mov edi, 2
    cmp qword [rbp - IRT_HAVE], 0
    je .irt_have_size
    mov edi, 3
.irt_have_size:
    call tuple_new
    test rax, rax
    jz .irt_fail
    mov rbx, rax

    mov rax, [rbp - IRT_CALL]
    INCREF_V rax, rdx
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov [rcx], rax
    mov rax, [rbp - IRT_ARGS]   ; the args tuple's reference is taken
    mov [rcx + 8], rax

    cmp qword [rbp - IRT_HAVE], 0
    je .irt_done
    mov rdi, [rbp - IRT_STATE]
    INCREF_V rdi, rdx
    mov rcx, [rbx + PyTupleObject.ob_item]
    mov rax, [rbp - IRT_STATE]
    mov [rcx + 16], rax
.irt_done:
    mov rax, rbx
    pop rbx
    leave
    ret
.irt_fail:
    ; The args tuple's reference was taken on the way in, so failing to build
    ; the outer tuple has to release it -- a caller that reads 0 as "it raised"
    ; has already handed ownership over and will not free it.
    mov rdi, [rbp - IRT_ARGS]
    call obj_decref             ; NULL-safe, and always a real tuple
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ir_reduce_tuple

;; ============================================================================
;; ir_one_tuple(rdi = a Value; the reference is TAKEN) -> rax = (value,), or 0
;; ============================================================================
IO1_VAL   equ 8
IO1_FRAME equ 16            ; 0 pushes, 16-aligned
DEF_FUNC ir_one_tuple, IO1_FRAME
    mov [rbp - IO1_VAL], rdi
    mov edi, 1
    call tuple_new
    test rax, rax
    jz .io1_done
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - IO1_VAL]
    mov [rcx], rdx
.io1_done:
    leave
    ret
END_FUNC ir_one_tuple

;; ============================================================================
;; seqiter_reduce_core(rdi = the iterator, rsi = a maker for this sequence's
;;                     own empty, edx = 1 when it_index counts BYTES)
;;   -> rax = the reduce tuple Value, or 0
;;
;; The shared body of every sequence iterator's __reduce__.  Once it_seq has
;; been dropped -- which next() does at exhaustion, as CPython's does -- there
;; is no sequence left to name, and CPython answers with the type's own empty
;; and no state at all.
;; ============================================================================
SRC_SELF  equ 8
SRC_EMPTY equ 16
SRC_BYTES equ 24
SRC_ARGS  equ 32
SRC_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL seqiter_reduce_core, SRC_FRAME
    push rbx
    mov [rbp - SRC_SELF], rdi
    mov [rbp - SRC_EMPTY], rsi
    mov [rbp - SRC_BYTES], rdx

    call ir_iter_builtin
    test rax, rax
    jz .src_fail_no_iter
    mov rbx, rax                ; rbx = the `iter` builtin Value, owned

    mov rdi, [rbp - SRC_SELF]
    mov rdi, [rdi + PyListIterObject.it_seq]
    test rdi, rdi
    jz .src_exhausted

    ; (iter, (seq,), index)
    call obj_incref
    mov rdi, [rbp - SRC_SELF]
    mov rdi, [rdi + PyListIterObject.it_seq]
    call ir_one_tuple
    test rax, rax
    jz .src_fail
    mov [rbp - SRC_ARGS], rax

    mov rdi, [rbp - SRC_SELF]
    mov rdx, [rdi + PyListIterObject.it_index]
    cmp qword [rbp - SRC_BYTES], 0
    je .src_have_index
    ; A str iterator counts bytes and CPython counts code points.  They are
    ; equal for an ASCII string, which str_byte_to_cp settles with a compare.
    mov rdi, [rdi + PyListIterObject.it_seq]
    mov rsi, rdx
    call str_byte_to_cp
    mov rdx, rax
.src_have_index:
    V_PACK_I64 rdx, rcx
    mov rdi, rbx
    mov rsi, [rbp - SRC_ARGS]
    mov ecx, 1
    call ir_reduce_tuple
    mov [rbp - SRC_ARGS], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - SRC_ARGS]
    pop rbx
    leave
    ret

.src_exhausted:
    ; (iter, (empty,)) -- no state, and the sequence's own empty.
    mov rax, [rbp - SRC_EMPTY]
    call rax
    test rax, rax
    jz .src_fail
    mov rdi, rax
    call ir_one_tuple
    test rax, rax
    jz .src_fail
    mov rdi, rbx
    mov rsi, rax
    xor edx, edx
    xor ecx, ecx
    call ir_reduce_tuple
    mov [rbp - SRC_ARGS], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - SRC_ARGS]
    pop rbx
    leave
    ret

.src_fail:
    mov rdi, rbx
    DECREF_V rdi, rcx
.src_fail_no_iter:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC seqiter_reduce_core

;; ============================================================================
;; The per-type empties.  Each answers a NEW object where the type is mutable
;; and may answer a shared one where it is not; tuple_new(0), list_new(0),
;; and str_new_heap("", 0) all do the right thing for their own type.
;;
;; ir_empty_list() -> rax = []
;; ============================================================================
DEF_FUNC_LOCAL ir_empty_list
    xor edi, edi
    call list_new
    leave
    ret
END_FUNC ir_empty_list

;; ir_empty_tuple() -> rax = ()
DEF_FUNC_LOCAL ir_empty_tuple
    xor edi, edi
    call tuple_new
    leave
    ret
END_FUNC ir_empty_tuple

;; ir_empty_str() -> rax = ''
DEF_FUNC_LOCAL ir_empty_str
    CSTRING rdi, ""
    xor esi, esi
    call str_new_heap
    leave
    ret
END_FUNC ir_empty_str

;; ============================================================================
;; The five sequence iterators' __reduce__, as builtin methods: each takes
;; (args Value[], nargs) and answers one Value.
;; ============================================================================
%macro DEF_SEQITER_REDUCE 3     ; %1 = name prefix, %2 = empty maker, %3 = bytes?
global %1_reduce
DEF_FUNC %1_reduce
    test rsi, rsi
    jz %%noarg
    mov rdi, [rdi]
    lea rsi, [rel %2]
    mov edx, %3
    call seqiter_reduce_core
    leave
    ret
%%noarg:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    leave
    ret
END_FUNC %1_reduce
%endmacro

DEF_SEQITER_REDUCE list_iter,      ir_empty_list,      0
DEF_SEQITER_REDUCE tuple_iter,     ir_empty_tuple,     0
DEF_SEQITER_REDUCE str_iter,       ir_empty_str,       1
DEF_SEQITER_REDUCE str_ascii_iter, ir_empty_str,       0
DEF_SEQITER_REDUCE bytes_iter,     ir_empty_tuple,     0
DEF_SEQITER_REDUCE bytearray_iter, ir_empty_tuple,     0
DEF_SEQITER_REDUCE seq_iter,       ir_empty_tuple,     0
DEF_SEQITER_REDUCE array_iter,     ir_empty_tuple,     0

;; ============================================================================
;; seqiter_setstate(rdi = args Value[], rsi = nargs) -> rax = None
;; Fails: 0
;;
;; Shared by all five.  CPython clamps rather than refusing: below zero is the
;; start, past the end is exhausted.  The index is left in the iterator's own
;; units, which for a str iterator means converting a code-point index back to
;; a byte one -- and since the state a __reduce__ hands out is a code-point
;; index, the two have to agree.
;; ============================================================================
SSS_SELF  equ 8
SSS_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC seqiter_setstate, SSS_FRAME
    push rbx
    cmp rsi, 2
    jl .sss_args
    mov rbx, [rdi]              ; the iterator
    mov rdi, [rdi + ARG1]          ; the state
    call obj_as_index
    ERR_M1 .sss_fail
    ; obj_as_index raises for anything that is not an index, so rax is one.
    test rax, rax
    jns .sss_clamp_low
    xor eax, eax
.sss_clamp_low:
    mov rdi, [rbx + PyListIterObject.it_seq]
    test rdi, rdi
    jz .sss_done                ; already exhausted: nothing to point into
    mov rdx, [rbx + PyObject.ob_type]
    IS_TYPE rdx, str_iter_type
    jne .sss_store
    ; A str iterator: the state counts code points and it_index counts bytes.
    mov rsi, rax
    call str_cp_offset
.sss_store:
    mov [rbx + PyListIterObject.it_index], rax
.sss_done:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.sss_args:
    SET_EXC exc_TypeError_type, "__setstate__() takes exactly one argument"
.sss_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC seqiter_setstate

;; ============================================================================
;; seqiter_length_hint(rdi = args Value[], rsi = nargs) -> rax = an int Value
;; Fails: 0
;;
;; How many are left, which is what operator.length_hint asks for and what
;; list() uses to size itself.  Never negative: an index past the end is an
;; exhausted iterator, and CPython answers 0 for one.
;; ============================================================================
SLH_SELF  equ 8
SLH_FRAME equ 16            ; 0 pushes, 16-aligned
DEF_FUNC seqiter_length_hint, SLH_FRAME
    test rsi, rsi
    jz .slh_args
    mov rdi, [rdi]
    mov [rbp - SLH_SELF], rdi
    mov rcx, [rdi + PyListIterObject.it_seq]
    test rcx, rcx
    jz .slh_zero

    ; A str counts CODE POINTS and its iterator counts bytes, so both halves
    ; of the subtraction have to be in the same units.  Every other sequence
    ; here keeps its length in ob_size and indexes it directly.
    mov rdx, [rdi + PyObject.ob_type]
    IS_TYPE rdx, str_iter_type
    je .slh_str
    mov rax, [rcx + PyListObject.ob_size]
    sub rax, [rdi + PyListIterObject.it_index]
    jmp .slh_check

.slh_str:
    mov rsi, [rdi + PyListIterObject.it_index]
    mov rdi, rcx
    push rcx
    push rcx
    call str_byte_to_cp
    pop rcx
    pop rcx
    mov rdx, [rcx + PyStrObject.ob_length]
    sub rdx, rax
    mov rax, rdx

.slh_check:
    test rax, rax
    jns .slh_have
.slh_zero:
    xor eax, eax
.slh_have:
    V_PACK_I64 rax, rcx
    leave
    ret
.slh_args:
    SET_EXC exc_TypeError_type, "__length_hint__() takes exactly one argument"
    leave
    ret
END_FUNC seqiter_length_hint


;; ============================================================================
;; seq_iter_length_hint(rdi = args, rsi = nargs) -> rax = how many are left, an
;;   int; NotImplemented when the sequence has no length; or 0
;; Fails: 0
;; ============================================================================
SQH_SELF  equ 8
SQH_SEQ   equ 16
SQH_LEN   equ 24
SQH_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC seq_iter_length_hint, SQH_FRAME
    mov rdi, [rdi]
    mov [rbp - SQH_SELF], rdi
    mov rax, [rdi + PyListIterObject.it_seq]
    test rax, rax
    jz .none_left
    mov [rbp - SQH_SEQ], rax
    mov rdi, [rax + PyObject.ob_type]
    lea rsi, [rel slh_dunder_len]
    extern dunder_exists
    call dunder_exists
    test eax, eax
    jz .no_length
    lea rdi, [rbp - SQH_SEQ]
    mov esi, 1
    call builtin_len
    ERR_NULL .out
    mov [rbp - SQH_LEN], rax
    mov rdi, rax
    call int_to_i64
    xchg rax, [rbp - SQH_LEN]
    mov rdi, rax
    DECREF_V rdi, rcx
    mov rax, [rbp - SQH_LEN]
    mov rcx, [rbp - SQH_SELF]
    cmp qword [rcx + PyListIterObject.it_seq], 0
    je .none_left               ; __len__ ran it to its end
    sub rax, [rcx + PyListIterObject.it_index]
    js .none_left
    V_PACK_I64 rax, rcx
.out:
    leave
    ret
.none_left:
    xor eax, eax
    V_PACK_I64 rax, rcx
    leave
    ret
.no_length:
    extern notimpl_singleton
    lea rax, [rel notimpl_singleton]
    INCREF rax
    leave
    ret
END_FUNC seq_iter_length_hint

section .rodata
slh_dunder_len: db "__len__", 0
section .text

;; ============================================================================
;; ir_getattr_builtin() -> rax = the `getattr` builtin, borrowed, or 0
;;
;; A BOUND callable reduces to (getattr, (receiver, name)) -- that is how
;; CPython pickles both a bound method and a bound builtin, and it is the only
;; reduction that can name something reachable only through an object.
;; ============================================================================
IGB_DICT  equ 8
IGB_NAME  equ 16
IGB_FRAME equ 16            ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL ir_getattr_builtin, IGB_FRAME
    mov rax, [rel ir_getattr_cached]
    test rax, rax
    jnz .igb_done
    mov rdi, [rel builtins_dict_global]
    test rdi, rdi
    jz .igb_none
    mov [rbp - IGB_DICT], rdi   ; slots, not pushes: see ir_iter_builtin
    CSTRING rdi, "getattr"
    call str_from_cstr_heap
    mov [rbp - IGB_NAME], rax
    mov rdi, [rbp - IGB_DICT]
    mov rsi, rax
    call dict_get       ; err: a 0 goes to .igb_none either way, with whatever is pending
    mov [rbp - IGB_DICT], rax
    mov rdi, [rbp - IGB_NAME]
    call obj_decref
    mov rax, [rbp - IGB_DICT]
    test rax, rax
    jz .igb_none
    mov [rel ir_getattr_cached], rax
.igb_done:
    leave
    ret
.igb_none:
    xor eax, eax
    leave
    ret
END_FUNC ir_getattr_builtin

;; ============================================================================
;; ir_bound_reduce(rdi = the receiver Value, rsi = the name str (borrowed))
;;   -> rax = (getattr, (receiver, name)), or 0
;; ============================================================================
IBR_SELF  equ 8
IBR_NAME  equ 16
IBR_ARGS  equ 24
IBR_FRAME equ 40            ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL ir_bound_reduce, IBR_FRAME
    push rbx
    mov [rbp - IBR_SELF], rdi
    mov [rbp - IBR_NAME], rsi

    call ir_getattr_builtin
    test rax, rax
    jz .ibr_fail
    mov rbx, rax

    mov edi, 2
    call tuple_new
    test rax, rax
    jz .ibr_fail
    mov [rbp - IBR_ARGS], rax
    mov rdi, [rbp - IBR_SELF]
    INCREF_V rdi, rdx
    mov rdi, [rbp - IBR_NAME]
    call obj_incref
    mov rax, [rbp - IBR_ARGS]
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - IBR_SELF]
    mov [rcx], rdx
    mov rdx, [rbp - IBR_NAME]
    mov [rcx + 8], rdx

    mov rdi, rbx
    mov rsi, [rbp - IBR_ARGS]
    xor edx, edx
    xor ecx, ecx
    call ir_reduce_tuple
    pop rbx
    leave
    ret
.ibr_fail:
    xor eax, eax
    pop rbx
    leave
    ret
END_FUNC ir_bound_reduce

;; ============================================================================
;; builtin_func_reduce(rdi = args Value[], rsi = nargs) -> rax = a Value
;; Fails: 0
;;
;; CPython's meth_reduce: an UNBOUND builtin reduces to its own name, which
;; pickle then saves as a global lookup, and a bound one to
;; (getattr, (receiver, name)).  Without it, pickling anything that reached a
;; builtin -- including the `iter` every iterator's own reduce names -- was
;; "Can't pickle <class 'builtin_function_or_method'>".
;; ============================================================================
DEF_FUNC builtin_func_reduce
    test rsi, rsi
    jz .bfr_args
    mov rdi, [rdi]
    ; A bound builtin method (e.g. "".upper, int.from_bytes) reduces as
    ; (getattr, (self, name)), matching CPython's meth_reduce.
    mov rcx, [rdi + PyBuiltinObject.func_kind]
    cmp rcx, BUILTIN_KIND_PYWRAP
    je .bfr_plain
    mov rax, [rdi + PyBuiltinObject.func_self]
    test rax, rax
    jz .bfr_not_bound
    mov rsi, [rdi + PyBuiltinObject.func_name]
    mov rdi, rax
    call ir_bound_reduce
    test rax, rax
    jz .bfr_failed
    leave
    ret
.bfr_not_bound:
    ; A DESCRIPTOR reduces through the class it was found on.  CPython has a
    ; separate descr_reduce for method_descriptor and wrapper_descriptor --
    ; (getattr, (__objclass__, __name__)) -- and meth_reduce, the bare name,
    ; is for a MODULE-level builtin.  One function answered the bare name for
    ; every kind here, so pickle went looking for str.count under __main__
    ; and said "it's not found as __main__.count"; test_pickle, test_descr
    ; and test_functools carried about a hundred and eighty of those.
    mov rcx, [rdi + PyBuiltinObject.func_kind]
    cmp rcx, BUILTIN_KIND_METHOD
    je .bfr_descr
    cmp rcx, BUILTIN_KIND_WRAPPER
    je .bfr_descr
    cmp rcx, BUILTIN_KIND_ON_TYPE
    je .bfr_descr               ; int.__new__: its owner is its __self__ too
    mov rax, [rdi + PyBuiltinObject.func_name]
    mov rdi, rax
    call obj_incref
    leave
    ret
.bfr_descr:
    mov rax, [rdi + PyBuiltinObject.func_owner]
    test rax, rax
    jz .bfr_plain               ; unstamped: nothing to name it by
    mov rsi, [rdi + PyBuiltinObject.func_name]
    mov rdi, rax
    call ir_bound_reduce
    test rax, rax
    jz .bfr_failed
    leave
    ret
.bfr_plain:
    mov rax, [rdi + PyBuiltinObject.func_name]
    mov rdi, rax
    call obj_incref
    leave
    ret
.bfr_failed:
    xor eax, eax
    xor edx, edx
    leave
    ret
.bfr_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    leave
    ret
END_FUNC builtin_func_reduce

;; ============================================================================
;; member_descr_reduce(rdi = args Value[], rsi = nargs, 1) -> rax = a Value
;; Fails: 0
;;
;; (getattr, (__objclass__, __name__)), as every descriptor reduces.
;; ============================================================================
DEF_FUNC member_descr_reduce
    mov rax, [rdi]
    mov rdi, [rax + PyMemberDescrObject.md_owner]
    mov rsi, [rax + PyMemberDescrObject.md_name]
    call ir_bound_reduce
    leave
    ret
END_FUNC member_descr_reduce

;; ============================================================================
;; method_reduce(rdi = args Value[], rsi = nargs) -> rax = a Value
;; Fails: 0
;;
;; A bound method (including a bound builtin, which shares the method type
;; here) reduces to (getattr, (self, name)), matching CPython's method_reduce.
;; ============================================================================
MTR_SELF  equ 8
MTR_FRAME equ 16            ; 0 pushes, 16-aligned
DEF_FUNC method_reduce, MTR_FRAME
    test rsi, rsi
    jz .mtr_args
    mov rdi, [rdi]
    mov [rbp - MTR_SELF], rdi
    mov rax, [rdi + PyMethodObject.im_func]
    V_TEST_PTR rax, rcx
    ja .mtr_unnamed
    ; The name is the function's own __name__: a PyFuncObject keeps it in
    ; func_name and a builtin in func_name too, at different offsets, so the
    ; type decides which.
    extern func_type
    mov rcx, [rax + PyObject.ob_type]
    lea rdx, [rel func_type]
    cmp rcx, rdx
    jne .mtr_builtin
    mov rsi, [rax + PyFuncObject.func_name]
    jmp .mtr_have_name
.mtr_builtin:
    test qword [rcx + PyTypeObject.tp_flags], TYPE_FLAG_BUILTIN_FUNC
    jz .mtr_unnamed
    mov rsi, [rax + PyBuiltinObject.func_name]
.mtr_have_name:
    test rsi, rsi
    jz .mtr_unnamed
    mov rdi, [rbp - MTR_SELF]
    mov rdi, [rdi + PyMethodObject.im_self]
    call ir_bound_reduce
    leave
    ret
.mtr_unnamed:
    ; Nothing to name it by; let the generic reduction refuse it, as CPython's
    ; does for a method whose function has no __name__.
    SET_EXC exc_TypeError_type, "cannot pickle this method"
    leave
    ret
.mtr_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    leave
    ret
END_FUNC method_reduce


;; ============================================================================
;; ir_three_tuple(rdi = a, rsi = b, rdx = c -- three Values, references taken)
;;   -> rax = (a, b, c), or 0
;; ============================================================================
IT3_A     equ 8
IT3_B     equ 16
IT3_C     equ 24
IT3_FRAME equ 32            ; 0 pushes, 16-aligned
DEF_FUNC_LOCAL ir_three_tuple, IT3_FRAME
    mov [rbp - IT3_A], rdi
    mov [rbp - IT3_B], rsi
    mov [rbp - IT3_C], rdx
    mov edi, 3
    call tuple_new
    test rax, rax
    jz .it3_done
    mov rcx, [rax + PyTupleObject.ob_item]
    mov rdx, [rbp - IT3_A]
    mov [rcx], rdx
    mov rdx, [rbp - IT3_B]
    mov [rcx + 8], rdx
    mov rdx, [rbp - IT3_C]
    mov [rcx + 16], rdx
.it3_done:
    leave
    ret
END_FUNC ir_three_tuple

;; ============================================================================
;; range_reduce(rdi = args Value[], rsi = nargs) -> rax = (range, (a, b, c))
;; Fails: 0
;;
;; CPython's range_reduce.  The three bounds are the Values a range already
;; keeps beside its int64s, so a wide range reduces as exactly as a narrow one.
;; ============================================================================
RGR_ARGS  equ 8
RGR_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC range_reduce, RGR_FRAME
    push rbx
    test rsi, rsi
    jz .rgr_args
    mov rbx, [rdi]              ; the range

    mov rdi, [rbx + PyRangeObject.vstart]
    INCREF_V rdi, rdx
    mov rsi, [rbx + PyRangeObject.vstop]
    INCREF_V rsi, rdx
    mov rdx, [rbx + PyRangeObject.vstep]
    INCREF_V rdx, rcx
    mov rdi, [rbx + PyRangeObject.vstart]
    mov rsi, [rbx + PyRangeObject.vstop]
    mov rdx, [rbx + PyRangeObject.vstep]
    call ir_three_tuple
    test rax, rax
    jz .rgr_fail
    mov rsi, rax
    lea rdi, [rel range_obj_type]
    xor edx, edx
    xor ecx, ecx
    call ir_reduce_tuple
    pop rbx
    leave
    ret
.rgr_fail:
    RET_NULL
    pop rbx
    leave
    ret
.rgr_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    pop rbx
    leave
    ret
END_FUNC range_reduce

;; ============================================================================
;; slice_reduce(rdi = args Value[], rsi = nargs) -> rax = (slice, (a, b, c))
;; Fails: 0
;; ============================================================================
SLR_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC slice_reduce, SLR_FRAME
    push rbx
    test rsi, rsi
    jz .slr_args
    mov rbx, [rdi]

    mov rdi, [rbx + PySliceObject.start]
    INCREF_V rdi, rdx
    mov rsi, [rbx + PySliceObject.stop]
    INCREF_V rsi, rdx
    mov rdx, [rbx + PySliceObject.step]
    INCREF_V rdx, rcx
    mov rdi, [rbx + PySliceObject.start]
    mov rsi, [rbx + PySliceObject.stop]
    mov rdx, [rbx + PySliceObject.step]
    call ir_three_tuple
    test rax, rax
    jz .slr_fail
    mov rsi, rax
    lea rdi, [rel slice_type]
    xor edx, edx
    xor ecx, ecx
    call ir_reduce_tuple
    pop rbx
    leave
    ret
.slr_fail:
    RET_NULL
    pop rbx
    leave
    ret
.slr_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    pop rbx
    leave
    ret
END_FUNC slice_reduce

;; ============================================================================
;; ir_name_reduce(rdi = a C string) -> rax = that string as a str Value
;;
;; What a singleton reduces to: pickle reads a bare string as "look this name
;; up in the module the object came from", which for Ellipsis and
;; NotImplemented is builtins.
;; ============================================================================
DEF_FUNC_LOCAL ir_name_reduce
    call str_from_cstr_heap
    leave
    ret
END_FUNC ir_name_reduce

;; ellipsis_reduce(rdi = args Value[], rsi = nargs) -> rax = 'Ellipsis'
;; Fails: 0
DEF_FUNC ellipsis_reduce
    test rsi, rsi
    jz .elr_args
    CSTRING rdi, "Ellipsis"
    call ir_name_reduce
    leave
    ret
.elr_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    leave
    ret
END_FUNC ellipsis_reduce

;; notimpl_reduce(rdi = args Value[], rsi = nargs) -> rax = 'NotImplemented'
;; Fails: 0
DEF_FUNC notimpl_reduce
    test rsi, rsi
    jz .nir_args
    CSTRING rdi, "NotImplemented"
    call ir_name_reduce
    leave
    ret
.nir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    leave
    ret
END_FUNC notimpl_reduce

;; ============================================================================
;; range_iter_reduce(rdi = args Value[], rsi = nargs)
;;   -> rax = (iter, (range(current, stop, step),), None)
;; Fails: 0
;;
;; CPython hands back the REMAINING range rather than the original plus an
;; index, so an iterator half way through pickles as a fresh iterator over
;; what is left.  The state is None, which pickle skips -- __setstate__ is
;; there for a program that calls it, not for the round trip.
;; ============================================================================
RIR_ITER  equ 8
RIR_RES   equ 16
RIR_FRAME equ 24            ; + 1 push = 32, 16-aligned
DEF_FUNC range_iter_reduce, RIR_FRAME
    push rbx
    test rsi, rsi
    jz .rir_args
    mov rbx, [rdi]

    call ir_iter_builtin
    test rax, rax
    jz .rir_fail_no_iter
    mov [rbp - RIR_ITER], rax   ; owned Value

    mov rdi, [rbx + PyRangeIterObject.it_current]
    mov rsi, [rbx + PyRangeIterObject.it_stop]
    mov rdx, [rbx + PyRangeIterObject.it_step]
    call range_new
    test rax, rax
    jz .rir_fail
    mov rdi, rax
    call ir_one_tuple
    test rax, rax
    jz .rir_fail

    mov rdi, [rbp - RIR_ITER]   ; the `iter` builtin Value
    mov rsi, rax                ; (range,)
    LOAD_NONE rdx
    mov ecx, 1                  ; there IS a state, and it is None
    call ir_reduce_tuple
    mov [rbp - RIR_RES], rax
    mov rdi, [rbp - RIR_ITER]
    DECREF_V rdi, rcx
    mov rax, [rbp - RIR_RES]
    pop rbx
    leave
    ret
.rir_fail:
    mov rdi, [rbp - RIR_ITER]
    DECREF_V rdi, rcx
.rir_fail_no_iter:
    RET_NULL
    pop rbx
    leave
    ret
.rir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    pop rbx
    leave
    ret
END_FUNC range_iter_reduce

;; ============================================================================
;; range_iter_length_hint(rdi = args Value[], rsi = nargs) -> rax = an int
;; Fails: 0
;;
;; How many are left: (stop - current + step -+ 1) / step, floored at zero.
;; ============================================================================
DEF_FUNC range_iter_length_hint
    test rsi, rsi
    jz .rlh_args
    mov rdi, [rdi]
    mov rax, [rdi + PyRangeIterObject.it_stop]
    sub rax, [rdi + PyRangeIterObject.it_current]
    mov rcx, [rdi + PyRangeIterObject.it_step]
    test rcx, rcx
    js .rlh_negative
    ; ceil((stop - current) / step) for a positive step
    add rax, rcx
    dec rax
    cqo
    idiv rcx
    jmp .rlh_check
.rlh_negative:
    ; and for a negative one, with both signs flipped
    add rax, rcx
    inc rax
    cqo
    idiv rcx
.rlh_check:
    test rax, rax
    jns .rlh_have
    xor eax, eax
.rlh_have:
    V_PACK_I64 rax, rcx
    leave
    ret
.rlh_args:
    SET_EXC exc_TypeError_type, "__length_hint__() takes exactly one argument"
    leave
    ret
END_FUNC range_iter_length_hint

;; ============================================================================
;; range_iter_setstate(rdi = args Value[], rsi = nargs) -> None
;; Fails: 0
;; Advances a narrow range_iterator by state (clamped to [0, remaining]).
;; ============================================================================
RIS_SELF  equ 8
RIS_REM   equ 16
RIS_FRAME equ 24            ; + 3 pushes = 48, 16-aligned
DEF_FUNC range_iter_setstate, RIS_FRAME
    push rbx
    push r12
    push r13
    cmp rsi, 2
    jne .ris_args
    mov rbx, [rdi]
    mov [rbp - RIS_SELF], rbx

    mov rdi, [rdi + ARG1]
    extern obj_as_index_object
    call obj_as_index_object
    ERR_NULL .ris_fail
    mov r12, rax                ; owned exact int Value

    ; Compute remaining count (int64 >= 0)
    mov rax, [rbx + PyRangeIterObject.it_stop]
    sub rax, [rbx + PyRangeIterObject.it_current]
    mov rcx, [rbx + PyRangeIterObject.it_step]
    test rcx, rcx
    js .ris_neg_step
    add rax, rcx
    dec rax
    cqo
    idiv rcx
    jmp .ris_rem_clamp
.ris_neg_step:
    add rax, rcx
    inc rax
    cqo
    idiv rcx
.ris_rem_clamp:
    test rax, rax
    jns .ris_rem_ok
    xor eax, eax
.ris_rem_ok:
    mov r13, rax                ; r13 = remaining >= 0

    ; If index <= 0: no-op
    xor eax, eax
    V_PACK_I64 rax, rcx
    mov rdi, r12
    mov rsi, rax
    mov edx, PY_LE
    extern obj_richcompare_bool
    call obj_richcompare_bool
    ERR_M1 .ris_fail_idx
    test eax, eax
    jnz .ris_done

    ; If index >= remaining: exhaust (it_current = it_stop)
    mov rax, r13
    V_PACK_I64 rax, rcx
    mov rdi, r12
    mov rsi, rax
    mov edx, PY_GE
    call obj_richcompare_bool
    ERR_M1 .ris_fail_idx
    test eax, eax
    jz .ris_advance
    mov rax, [rbx + PyRangeIterObject.it_stop]
    mov [rbx + PyRangeIterObject.it_current], rax
    jmp .ris_done

.ris_advance:
    ; 0 < index < remaining < 2^61, so index fits in int64
    V_IS_INT r12, rcx
    jae .ris_advance_small
    mov rdi, r12
    extern int_to_i64
    call int_to_i64
    jmp .ris_advance_apply
.ris_advance_small:
    mov rax, r12
    V_TO_I64 rax
.ris_advance_apply:
    imul rax, [rbx + PyRangeIterObject.it_step]
    add [rbx + PyRangeIterObject.it_current], rax

.ris_done:
    mov rdi, r12
    DECREF_V rdi, rcx
    RET_NONE
    pop r13
    pop r12
    pop rbx
    leave
    ret

.ris_fail_idx:
    mov rdi, r12
    DECREF_V rdi, rcx
    jmp .ris_fail
.ris_args:
    SET_EXC exc_TypeError_type, "__setstate__() takes exactly one argument"
.ris_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC range_iter_setstate

;; ============================================================================
;; longrange_iter_reduce(rdi = args Value[], rsi = nargs)
;;   -> (iter, (range(cur, cur + len*step, step),), None)
;; Fails: 0
;; ============================================================================
LRIR_ITER  equ 8
LRIR_STOP  equ 16
LRIR_FRAME equ 24           ; + 3 pushes = 48, 16-aligned
DEF_FUNC longrange_iter_reduce, LRIR_FRAME
    push rbx
    push r12
    push r13
    test rsi, rsi
    jz .lrir_args
    mov rbx, [rdi]

    mov qword [rbp - LRIR_ITER], 0
    call ir_iter_builtin
    test rax, rax
    jz .lrir_fail
    mov [rbp - LRIR_ITER], rax

    ; prod = it_len * it_step
    mov rdi, [rbx + PyLongRangeIterObject.it_len]
    mov rsi, [rbx + PyLongRangeIterObject.it_step]
    mov edx, NB_MULTIPLY
    extern obj_binary_op
    call obj_binary_op
    ERR_NULL .lrir_fail
    mov r12, rax

    ; stop = it_current + prod
    mov rdi, [rbx + PyLongRangeIterObject.it_current]
    mov rsi, r12
    mov edx, NB_ADD
    call obj_binary_op          ; err: tested via r13 after DECREF(prod)
    mov r13, rax
    mov rdi, r12
    DECREF_V rdi, rcx
    test r13, r13
    jz .lrir_fail
    mov [rbp - LRIR_STOP], r13

    ; range_new_v takes ownership of (start, stop, step): INCREF it_current and
    ; it_step, and transfer our owned ref to stop (r13).
    mov rdi, [rbx + PyLongRangeIterObject.it_current]
    INCREF_V rdi, rcx
    mov rsi, r13
    mov rdx, [rbx + PyLongRangeIterObject.it_step]
    INCREF_V rdx, rcx
    call range_new_v
    mov r12, rax
    test r12, r12
    jz .lrir_fail

    mov rdi, r12
    call ir_one_tuple
    test rax, rax
    jz .lrir_fail_range

    mov rdi, [rbp - LRIR_ITER]
    mov rsi, rax
    LOAD_NONE rdx
    mov ecx, 1
    call ir_reduce_tuple
    mov r12, rax
    mov rdi, [rbp - LRIR_ITER]
    DECREF_V rdi, rcx
    mov rax, r12
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lrir_fail_range:
    mov rdi, r12
    call obj_decref
    jmp .lrir_fail
.lrir_args:
    mov qword [rbp - LRIR_ITER], 0
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
.lrir_fail:
    mov rdi, [rbp - LRIR_ITER]
    XDECREF_V rdi, rcx
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC longrange_iter_reduce

;; ============================================================================
;; longrange_iter_setstate(rdi = args Value[], rsi = nargs) -> None
;; Fails: 0
;; Advances a wide longrange_iterator by arbitrary-precision index clamped to
;; [0, it_len].
;; ============================================================================
LRIS_NLEN  equ 8
LRIS_DELTA equ 16
LRIS_FRAME equ 24           ; + 3 pushes = 48, 16-aligned
DEF_FUNC longrange_iter_setstate, LRIS_FRAME
    push rbx
    push r12
    push r13
    cmp rsi, 2
    jne .lris_args
    mov rbx, [rdi]

    mov rdi, [rdi + ARG1]
    call obj_as_index_object
    ERR_NULL .lris_fail
    mov r12, rax                ; owned exact int index

    ; If index <= 0: no-op
    xor eax, eax
    V_PACK_I64 rax, rcx
    mov rdi, r12
    mov rsi, rax
    mov edx, PY_LE
    call obj_richcompare_bool
    ERR_M1 .lris_fail_idx
    test eax, eax
    jnz .lris_done

    ; If index > it_len: clamp index = it_len
    mov rdi, r12
    mov rsi, [rbx + PyLongRangeIterObject.it_len]
    mov edx, PY_GT
    call obj_richcompare_bool
    ERR_M1 .lris_fail_idx
    test eax, eax
    jz .lris_apply
    mov rdi, r12
    DECREF_V rdi, rcx
    mov r12, [rbx + PyLongRangeIterObject.it_len]
    INCREF_V r12, rcx

.lris_apply:
    ; new_len = it_len - index
    mov rdi, [rbx + PyLongRangeIterObject.it_len]
    mov rsi, r12
    mov edx, NB_SUBTRACT
    call obj_binary_op
    ERR_NULL .lris_fail_idx
    mov [rbp - LRIS_NLEN], rax

    ; delta = index * it_step
    mov rdi, r12
    mov rsi, [rbx + PyLongRangeIterObject.it_step]
    mov edx, NB_MULTIPLY
    call obj_binary_op
    ERR_NULL .lris_fail_nlen
    mov [rbp - LRIS_DELTA], rax

    ; new_cur = it_current + delta
    mov rdi, [rbx + PyLongRangeIterObject.it_current]
    mov rsi, rax
    mov edx, NB_ADD
    call obj_binary_op          ; err: tested via r13 after DECREF(delta)
    mov r13, rax
    mov rdi, [rbp - LRIS_DELTA]
    DECREF_V rdi, rcx
    test r13, r13
    jz .lris_fail_nlen

    ; Commit new_cur and new_len
    mov rdi, [rbx + PyLongRangeIterObject.it_current]
    mov [rbx + PyLongRangeIterObject.it_current], r13
    DECREF_V rdi, rcx
    mov rdi, [rbx + PyLongRangeIterObject.it_len]
    mov rax, [rbp - LRIS_NLEN]
    mov [rbx + PyLongRangeIterObject.it_len], rax
    DECREF_V rdi, rcx

.lris_done:
    mov rdi, r12
    DECREF_V rdi, rcx
    RET_NONE
    pop r13
    pop r12
    pop rbx
    leave
    ret

.lris_fail_nlen:
    mov rdi, [rbp - LRIS_NLEN]
    DECREF_V rdi, rcx
.lris_fail_idx:
    mov rdi, r12
    DECREF_V rdi, rcx
    jmp .lris_fail
.lris_args:
    SET_EXC exc_TypeError_type, "__setstate__() takes exactly one argument"
.lris_fail:
    RET_NULL
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC longrange_iter_setstate

;; ============================================================================
;; longrange_iter_length_hint(rdi = args Value[], rsi = nargs) -> int
;; Fails: 0
;; ============================================================================
DEF_FUNC longrange_iter_length_hint
    test rsi, rsi
    jz .lrlh_args
    mov rdi, [rdi]
    mov rax, [rdi + PyLongRangeIterObject.it_len]
    INCREF_V rax, rcx
    leave
    ret
.lrlh_args:
    SET_EXC exc_TypeError_type, "__length_hint__() takes exactly one argument"
    leave
    ret
END_FUNC longrange_iter_length_hint

section .bss
ir_getattr_cached: resq 1

section .text

;; ============================================================================
;; dictiter_length_hint(rdi = args Value[], rsi = nargs) -> rax = an int Value
;; Fails: 0
;; setiter_length_hint -- the same, over a set's narrower entries
;; dictrev_length_hint -- the same, counting DOWN
;;
;; How many entries the iterator has left.  CPython keeps a counter it
;; decrements per next(); these index a SPARSE entry table, so the answer is
;; the occupied slots between the index and the end -- O(n) where CPython's
;; is O(1), and called once, by a caller about to walk all n anyway.
;;
;; Three entry points rather than one, because the walk differs in two ways
;; that cannot be read off the object.  A set shares PyDictObject's HEADER
;; and not its entries: SET_ENTRY_SIZE is sixteen bytes where DictEntry_size
;; is twenty-four, and using the wrong stride reports a plausible wrong
;; number -- a ten-element set read as a dict answered 47.  And the
;; reversed-dict iterator starts at the end and counts DOWN, so its remaining
;; entries are the ones BELOW its index.
;; ============================================================================
DLH_FRAME equ 16            ; + 0 pushes = 16, 16-aligned
DEF_FUNC dictiter_length_hint, DLH_FRAME
    test rsi, rsi
    jz .dlh_args
    mov rdi, [rdi]
    mov r8d, DictEntry_size
    xor r9d, r9d                        ; forward
    call dlh_count
    leave
    ret
.dlh_args:
    SET_EXC exc_TypeError_type, "__length_hint__() takes exactly one argument"
    leave
    ret
END_FUNC dictiter_length_hint

;; ============================================================================
;; setiter_length_hint(rdi = args Value[], rsi = nargs) -> rax = an int Value
;; Fails: 0
;; ============================================================================
DEF_FUNC setiter_length_hint, DLH_FRAME
    test rsi, rsi
    jz .slhx_args
    mov rdi, [rdi]
    mov r8d, SET_ENTRY_SIZE
    xor r9d, r9d
    call dlh_count
    leave
    ret
.slhx_args:
    SET_EXC exc_TypeError_type, "__length_hint__() takes exactly one argument"
    leave
    ret
END_FUNC setiter_length_hint

;; ============================================================================
;; dictrev_length_hint(rdi = args Value[], rsi = nargs) -> rax = an int Value
;; Fails: 0
;; ============================================================================
DEF_FUNC dictrev_length_hint, DLH_FRAME
    test rsi, rsi
    jz .drlh_args
    mov rdi, [rdi]
    mov r8d, DictEntry_size
    mov r9d, 1                          ; backward
    call dlh_count
    leave
    ret
.drlh_args:
    SET_EXC exc_TypeError_type, "__length_hint__() takes exactly one argument"
    leave
    ret
END_FUNC dictrev_length_hint

;; ============================================================================
;; dlh_count(rdi = the iterator, r8 = the entry stride, r9 = 1 to count
;;           downward) -> rax = int Value
;;
;; An entry is occupied when its key is non-zero; a tombstone leaves the hash
;; set and the key clear, so one test covers both kinds of hole.
;; ============================================================================
DEF_FUNC_LOCAL dlh_count, 16
    mov r11, [rdi + PyDictIterObject.it_dict]
    test r11, r11
    jz .dlc_zero                    ; dropped, or cleared by the collector
    OBJ_LOCK r11
    mov rax, [r11 + PyDictObject.ob_size]
    cmp rax, [rdi + PyDictIterObject.it_version]
    jne .dlc_unlock_zero
    mov rcx, [rdi + PyDictIterObject.it_index]
    mov rsi, [r11 + PyDictObject.entries]
    test r9, r9
    jnz .dlc_back
    mov rdx, [r11 + PyDictObject.capacity]
    xor r10d, r10d
.dlc_fwd:
    cmp rcx, rdx
    jge .dlc_unlock_done
    mov rax, rcx
    imul rax, r8
    add rax, rsi
    cmp qword [rax + SET_ENTRY_KEY], 0
    je .dlc_fwd_next
    inc r10
.dlc_fwd_next:
    inc rcx
    jmp .dlc_fwd

.dlc_back:
    ; The index is the next slot to VISIT, so it counts itself; an index
    ; below zero is exhaustion.
    xor r10d, r10d
.dlc_bck:
    test rcx, rcx
    js .dlc_unlock_done
    mov rax, rcx
    imul rax, r8
    add rax, rsi
    cmp qword [rax + SET_ENTRY_KEY], 0
    je .dlc_bck_next
    inc r10
.dlc_bck_next:
    dec rcx
    jmp .dlc_bck
.dlc_unlock_done:
    OBJ_UNLOCK r11

.dlc_done:
    mov rdi, r10
    call val_from_i64
    leave
    ret
.dlc_unlock_zero:
    OBJ_UNLOCK r11
.dlc_zero:
    xor edi, edi
    call val_from_i64
    leave
    ret
END_FUNC dlh_count

;; ============================================================================
;; ir_reversed_builtin() -> rax = the `reversed` builtin Value (OWNED), or 0
;; ============================================================================
DEF_FUNC_LOCAL ir_reversed_builtin, IIB_FRAME
    mov rax, [gs:ThreadState.eval_saved_r12]
    test rax, rax
    jz .irb_default
    mov rdi, [rax + PyFrame.builtins]
    test rdi, rdi
    jz .irb_default
    cmp rdi, [rel builtins_dict_global]
    je .irb_default
    mov [rbp - IIB_DICT], rdi
    CSTRING rdi, "reversed"
    call str_from_cstr_heap
    mov [rbp - IIB_NAME], rax
    mov rdi, [rbp - IIB_DICT]
    mov rsi, rax
    call ns_mapping_get         ; err: 0 checked below
    mov [rbp - IIB_DICT], rax
    mov rdi, [rbp - IIB_NAME]
    call obj_decref
    mov rax, [rbp - IIB_DICT]
    test rax, rax
    jnz .irb_done               ; owned Value from ns_mapping_get
    jmp .irb_missing
.irb_default:
    mov rdi, [rel builtins_dict_global]
    test rdi, rdi
    jz .irb_missing
    mov [rbp - IIB_DICT], rdi
    CSTRING rdi, "reversed"
    call str_from_cstr_heap
    mov [rbp - IIB_NAME], rax
    mov rdi, [rbp - IIB_DICT]
    mov rsi, rax
    call dict_get       ; err: 0 checked below (returns owned Value)
    mov [rbp - IIB_DICT], rax
    mov rdi, [rbp - IIB_NAME]
    call obj_decref
    mov rax, [rbp - IIB_DICT]
    test rax, rax
    jnz .irb_done               ; owned Value from dict_get
.irb_missing:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .irb_none
    SET_EXC exc_AttributeError_type, "reversed"
.irb_none:
    xor eax, eax
.irb_done:
    leave
    ret
END_FUNC ir_reversed_builtin

;; ============================================================================
;; reversed_iter_reduce(rdi = args Value[], rsi = nargs)
;;   -> rax = (reversed, (seq,), index) or (reversed, ((),))
;; Fails: 0
;; ============================================================================
REVR_SELF  equ 8
REVR_ARGS  equ 16
REVR_STATE equ 24
REVR_FRAME equ 40               ; + 1 push (rbx) = 48, 16-aligned
global reversed_iter_reduce
DEF_FUNC reversed_iter_reduce, REVR_FRAME
    push rbx
    xor ebx, ebx
    test rsi, rsi
    jz .revr_args
    mov rax, [rdi]
    mov [rbp - REVR_SELF], rax

    call ir_reversed_builtin
    test rax, rax
    jz .revr_fail
    mov rbx, rax                ; rbx = reversed builtin Value (owned)

    mov rdi, [rbp - REVR_SELF]
    mov rdi, [rdi + PyListIterObject.it_seq]
    test rdi, rdi
    jz .revr_exhausted

    call obj_incref
    mov rdi, [rbp - REVR_SELF]
    mov rdi, [rdi + PyListIterObject.it_seq]
    call ir_one_tuple
    test rax, rax
    jz .revr_fail
    mov [rbp - REVR_ARGS], rax

    mov rdi, [rbp - REVR_SELF]
    mov rdi, [rdi + PyListIterObject.it_index]
    call val_from_i64
    mov [rbp - REVR_STATE], rax

    mov rdi, rbx
    mov rsi, [rbp - REVR_ARGS]
    mov rdx, rax
    mov ecx, 1
    call ir_reduce_tuple
    mov [rbp - REVR_ARGS], rax
    mov rdi, [rbp - REVR_STATE]
    DECREF_V rdi, rcx
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - REVR_ARGS]
    pop rbx
    leave
    ret

.revr_exhausted:
    ; list_reverseiterator reduces to (reversed, ([],)) when exhausted; generic
    ; reversed reduces to (reversed, ((),)).
    mov rax, [rbp - REVR_SELF]
    mov rcx, [rax + PyObject.ob_type]
    extern list_rev_iter_type
    IS_TYPE rcx, list_rev_iter_type
    jne .revr_empty_tuple
    call ir_empty_list
    jmp .revr_have_empty
.revr_empty_tuple:
    call ir_empty_tuple
.revr_have_empty:
    test rax, rax
    jz .revr_fail
    mov rdi, rax
    call ir_one_tuple
    test rax, rax
    jz .revr_fail
    mov rdi, rbx
    mov rsi, rax
    xor edx, edx
    xor ecx, ecx
    call ir_reduce_tuple
    mov [rbp - REVR_ARGS], rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, [rbp - REVR_ARGS]
    pop rbx
    leave
    ret

.revr_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
.revr_fail:
    mov rdi, rbx
    XDECREF_V rdi, rcx
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC reversed_iter_reduce

;; ============================================================================
;; reversed_iter_setstate(rdi = args Value[], rsi = nargs) -> rax = None
;; Fails: 0
;; Clamps below -1 to -1 (matching CPython Objects/enumobject.c).
;; ============================================================================
global reversed_iter_setstate
DEF_FUNC reversed_iter_setstate, SSS_FRAME
    push rbx
    cmp rsi, 2
    jl .riss_args
    mov rbx, [rdi]
    mov rdi, [rdi + ARG1]
    call obj_as_index
    ERR_M1 .riss_fail
    cmp qword [rbx + PyListIterObject.it_seq], 0
    je .riss_done
    cmp rax, -1
    jge .riss_store
    mov rax, -1
.riss_store:
    mov [rbx + PyListIterObject.it_index], rax
.riss_done:
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.riss_args:
    SET_EXC exc_TypeError_type, "__setstate__() takes exactly one argument"
.riss_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC reversed_iter_setstate

;; ============================================================================
;; reversed_length_hint(rdi = args Value[], rsi = nargs) -> rax = an int Value
;; Fails: 0
;;
;; Matches CPython's reversed_len: calls len(seq) dynamically (propagating any
;; exception from __len__), and answers index + 1 when 0 <= index < len, else 0.
;; ============================================================================
RLH_SELF  equ 8
RLH_SEQ   equ 16
RLH_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
DEF_FUNC reversed_length_hint, RLH_FRAME
    test rsi, rsi
    jz .rlh_args
    mov rax, [rdi]
    mov [rbp - RLH_SELF], rax
    mov rcx, [rax + PyDictIterObject.it_dict]
    test rcx, rcx
    jz .rlh_zero
    mov [rbp - RLH_SEQ], rcx
    lea rdi, [rbp - RLH_SEQ]
    mov esi, 1
    call builtin_len            ; err: 0 propagates __len__ exceptions
    ERR_NULL .rlh_fail
    push rax
    push rax
    mov rdi, rax
    call int_to_i64
    pop rdi
    pop rcx
    push rax
    push rax
    DECREF_V rdi, rcx
    pop rdx                     ; rdx = len(seq)
    pop rcx
    mov rdi, [rbp - RLH_SELF]
    mov rax, [rdi + PyDictIterObject.it_index]
    test rax, rax
    js .rlh_zero
    cmp rax, rdx
    jge .rlh_zero
    inc rax
    jmp .rlh_have
.rlh_zero:
    xor eax, eax
.rlh_have:
    mov rdi, rax
    call val_from_i64
    leave
    ret
.rlh_args:
    SET_EXC exc_TypeError_type, "__length_hint__() takes exactly one argument"
.rlh_fail:
    RET_NULL
    leave
    ret
END_FUNC reversed_length_hint

;; ============================================================================
;; enumerate_iter_reduce(rdi = args Value[], rsi = nargs) -> (type(self), (iter, count))
;; Fails: 0
;; ============================================================================
EIR_SELF  equ 8
EIR_TUP   equ 16
EIR_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global enumerate_iter_reduce
DEF_FUNC enumerate_iter_reduce, EIR_FRAME
    cmp rsi, 1
    jne .eir_args
    mov rax, [rdi]
    mov [rbp - EIR_SELF], rax
    mov edi, 2
    call tuple_new
    mov [rbp - EIR_TUP], rax
    mov r11, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - EIR_SELF]
    mov rdx, [rcx + PyObject_size]          ; it_iter
    test rdx, rdx
    jnz .eir_have_it
    LOAD_NONE rdx
.eir_have_it:
    INCREF rdx
    mov [r11], rdx
    mov rax, [rcx + PyObject_size + 8]      ; it_count (owned int Value)
    test rax, rax
    jnz .eir_have_cnt
    mov rax, V_INT(0)
.eir_have_cnt:
    INCREF_V rax, rdx
    mov [r11 + 8], rax
    mov edi, 2
    call tuple_new
    mov r11, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - EIR_SELF]
    mov rdx, [rcx + PyObject.ob_type]
    INCREF rdx
    mov [r11], rdx
    mov rdx, [rbp - EIR_TUP]
    mov [r11 + 8], rdx
    leave
    ret
.eir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC enumerate_iter_reduce

;; ============================================================================
;; filter_iter_reduce(rdi = args Value[], rsi = nargs) -> (type(self), (func, iter))
;; Fails: 0
;; ============================================================================
FIR_SELF  equ 8
FIR_TUP   equ 16
FIR_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global filter_iter_reduce
DEF_FUNC filter_iter_reduce, FIR_FRAME
    cmp rsi, 1
    jne .fir_args
    mov rax, [rdi]
    mov [rbp - FIR_SELF], rax
    mov edi, 2
    call tuple_new
    mov [rbp - FIR_TUP], rax
    mov r11, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - FIR_SELF]
    mov rdx, [rcx + PyObject_size]          ; it_func (Value or 0 -> None)
    test rdx, rdx
    jnz .fir_have_fn
    LOAD_NONE rdx
.fir_have_fn:
    INCREF_V rdx, r8
    mov [r11], rdx
    mov rdx, [rcx + PyObject_size + 8]      ; it_iter
    test rdx, rdx
    jnz .fir_have_it
    LOAD_NONE rdx
.fir_have_it:
    INCREF rdx
    mov [r11 + 8], rdx
    mov edi, 2
    call tuple_new
    mov r11, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - FIR_SELF]
    mov rdx, [rcx + PyObject.ob_type]
    INCREF rdx
    mov [r11], rdx
    mov rdx, [rbp - FIR_TUP]
    mov [r11 + 8], rdx
    leave
    ret
.fir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC filter_iter_reduce

;; ============================================================================
;; map_iter_reduce(rdi = args Value[], rsi = nargs) -> (type(self), (func, *iters))
;; Fails: 0
;; ============================================================================
MIR_SELF  equ 8
MIR_TUP   equ 16
MIR_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global map_iter_reduce
DEF_FUNC map_iter_reduce, MIR_FRAME
    cmp rsi, 1
    jne .mir_args
    mov rcx, [rdi]
    mov [rbp - MIR_SELF], rcx
    mov rdi, [rcx + PyObject_size + 16]     ; MAP_COUNT
    inc rdi                                 ; 1 (func) + count
    call tuple_new
    mov [rbp - MIR_TUP], rax
    mov r11, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - MIR_SELF]
    mov rdx, [rcx + PyObject_size]          ; MAP_FUNC (Value)
    INCREF_V rdx, r8
    mov [r11], rdx
    mov r8, [rcx + PyObject_size + 8]       ; MAP_ITERS (PyObject**)
    mov r9, [rcx + PyObject_size + 16]      ; MAP_COUNT
    xor r10d, r10d
.mir_loop:
    cmp r10, r9
    jge .mir_done_args
    mov rdx, [r8 + r10*8]
    INCREF rdx
    mov [r11 + 8 + r10*8], rdx
    inc r10
    jmp .mir_loop
.mir_done_args:
    mov edi, 2
    call tuple_new
    mov r11, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - MIR_SELF]
    mov rdx, [rcx + PyObject.ob_type]
    INCREF rdx
    mov [r11], rdx
    mov rdx, [rbp - MIR_TUP]
    mov [r11 + 8], rdx
    leave
    ret
.mir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC map_iter_reduce

;; ============================================================================
;; zip_iter_reduce(rdi = args Value[], rsi = nargs) -> (type(self), (*iters,)) or 3-tuple if strict
;; Fails: 0
;; ============================================================================
ZIR_SELF  equ 8
ZIR_TUP   equ 16
ZIR_FRAME equ 32            ; + 0 pushes = 32, 16-aligned
global zip_iter_reduce
DEF_FUNC zip_iter_reduce, ZIR_FRAME
    cmp rsi, 1
    jne .zir_args
    mov rcx, [rdi]
    mov [rbp - ZIR_SELF], rcx
    mov rdi, [rcx + PyObject_size + 8]      ; it_count
    call tuple_new
    mov [rbp - ZIR_TUP], rax
    mov r11, [rax + PyTupleObject.ob_item]
    mov rcx, [rbp - ZIR_SELF]
    mov r8, [rcx + PyObject_size]           ; it_iters (PyObject**)
    mov r9, [rcx + PyObject_size + 8]       ; it_count
    xor r10d, r10d
.zir_loop:
    cmp r10, r9
    jge .zir_done_args
    mov rdx, [r8 + r10*8]
    INCREF rdx
    mov [r11 + r10*8], rdx
    inc r10
    jmp .zir_loop
.zir_done_args:
    mov rcx, [rbp - ZIR_SELF]
    cmp qword [rcx + PyObject_size + 16], 0 ; ZIP_STRICT
    jne .zir_strict
    mov edi, 2
    call tuple_new
    mov r11, [rax + PyTupleObject.ob_item]
    jmp .zir_fill
.zir_strict:
    mov edi, 3
    call tuple_new
    mov r11, [rax + PyTupleObject.ob_item]
    extern bool_true
    lea rdx, [rel bool_true]
    INCREF rdx
    mov [r11 + 16], rdx
.zir_fill:
    mov rcx, [rbp - ZIR_SELF]
    mov rdx, [rcx + PyObject.ob_type]
    INCREF rdx
    mov [r11], rdx
    mov rdx, [rbp - ZIR_TUP]
    mov [r11 + 8], rdx
    leave
    ret
.zir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC zip_iter_reduce

;; ============================================================================
;; zip_iter_setstate(rdi = args Value[], rsi = nargs) -> None
;; Fails: 0
;; ============================================================================
global zip_iter_setstate
DEF_FUNC zip_iter_setstate, 8
    push rbx
    cmp rsi, 2
    jl .ziss_args
    mov rbx, [rdi]
    mov rdi, [rdi + ARG1]
    extern obj_is_true
    call obj_is_true
    ERR_M1 .ziss_fail
    mov [rbx + PyObject_size + 16], rax     ; ZIP_STRICT
    LOAD_NONE rax
    INCREF rax
    pop rbx
    leave
    ret
.ziss_args:
    SET_EXC exc_TypeError_type, "__setstate__() takes exactly one argument"
.ziss_fail:
    RET_NULL
    pop rbx
    leave
    ret
END_FUNC zip_iter_setstate

;; ============================================================================
;; tableiter_reduce_core(rdi = PyDictIterObject*, esi = stride (SET_ENTRY_SIZE
;;                       or DictEntry_size), edx = is_rev (0 or 1))
;;   -> rax = (iter, (list_of_remaining,)) tuple Value, or 0
;;
;; Non-destructively snapshots remaining entries from it_index into a fresh
;; list so set_iterator and dict_*iterator objects pickle without exhausting
;; the live iterator, matching CPython's setiter_reduce / dictiter_reduce.
;; Fails: 0
;; ============================================================================
TIR_ITER   equ 8
TIR_STRIDE equ 16
TIR_REV    equ 24
TIR_LIST   equ 32
TIR_IDX    equ 40
TIR_KIND   equ 48
TIR_KEY    equ 56
TIR_VAL    equ 64
TIR_FRAME  equ 80           ; + 2 pushes = 96, 16-aligned
DEF_FUNC_LOCAL tableiter_reduce_core, TIR_FRAME
    push rbx
    push r12
    mov [rbp - TIR_ITER], rdi
    mov [rbp - TIR_STRIDE], rsi
    mov [rbp - TIR_REV], rdx

    mov rbx, [rdi + PyDictIterObject.it_dict]
    mov rax, [rdi + PyDictIterObject.it_index]
    mov [rbp - TIR_IDX], rax
    xor eax, eax
    cmp rsi, DictEntry_size
    jne .tir_kind_set
    mov rax, [rdi + PyDictIterObject.it_kind]
.tir_kind_set:
    mov [rbp - TIR_KIND], rax

    xor edi, edi
    call list_new
    test rax, rax
    jz .tir_fail
    mov [rbp - TIR_LIST], rax
    test rbx, rbx
    jz .tir_build_tuple         ; exhausted/cleared iterator -> iter([])

.tir_loop:
    OBJ_LOCK rbx
    mov rcx, [rbp - TIR_IDX]
    mov rsi, [rbx + PyDictObject.entries]
    cmp qword [rbp - TIR_REV], 0
    jne .tir_check_rev
    cmp rcx, [rbx + PyDictObject.capacity]
    jge .tir_unlock_done
    mov rax, rcx
    inc rcx
    mov [rbp - TIR_IDX], rcx
    jmp .tir_read_entry
.tir_check_rev:
    test rcx, rcx
    js .tir_unlock_done
    mov rax, rcx
    dec rcx
    mov [rbp - TIR_IDX], rcx
.tir_read_entry:
    imul rax, [rbp - TIR_STRIDE]
    add rax, rsi
    mov r8, [rax + SET_ENTRY_KEY]
    test r8, r8
    jz .tir_unlock_skip
    mov r12, [rbp - TIR_KIND]
    cmp r12, 1
    je .tir_grab_val
    ja .tir_grab_item
    ; kind 0: key (also used for set_iter)
    INCREF_V r8, rdx
    mov [rbp - TIR_KEY], r8
    OBJ_UNLOCK rbx
    mov rdi, [rbp - TIR_LIST]
    mov rsi, [rbp - TIR_KEY]
    extern list_append_own
    call list_append_own
    ERR_M1 .tir_drop_list
    jmp .tir_loop
.tir_grab_val:
    mov r8, [rax + DictEntry.value]
    INCREF_V r8, rdx
    mov [rbp - TIR_KEY], r8
    OBJ_UNLOCK rbx
    mov rdi, [rbp - TIR_LIST]
    mov rsi, [rbp - TIR_KEY]
    call list_append_own
    ERR_M1 .tir_drop_list
    jmp .tir_loop
.tir_grab_item:
    mov r9, [rax + DictEntry.value]
    INCREF_V r8, rdx
    INCREF_V r9, rdx
    mov [rbp - TIR_KEY], r8
    mov [rbp - TIR_VAL], r9
    OBJ_UNLOCK rbx
    mov edi, 2
    call tuple_new
    test rax, rax
    jz .tir_item_oom
    mov rdx, [rax + PyTupleObject.ob_item]
    mov r8, [rbp - TIR_KEY]
    mov r9, [rbp - TIR_VAL]
    mov [rdx], r8               ; steals key ref
    mov [rdx + 8], r9           ; steals val ref
    mov rdi, [rbp - TIR_LIST]
    mov rsi, rax
    call list_append_own
    ERR_M1 .tir_drop_list
    jmp .tir_loop
.tir_item_oom:
    mov rdi, [rbp - TIR_KEY]
    DECREF_V rdi, rdx
    mov rdi, [rbp - TIR_VAL]
    DECREF_V rdi, rdx
    jmp .tir_drop_list
.tir_unlock_skip:
    OBJ_UNLOCK rbx
    jmp .tir_loop
.tir_unlock_done:
    OBJ_UNLOCK rbx

.tir_build_tuple:
    mov rdi, [rbp - TIR_LIST]
    call ir_one_tuple           ; steals list ref
    test rax, rax
    jz .tir_drop_list
    mov r12, rax                ; args = (list,)
    call ir_iter_builtin        ; err: tested below
    test rax, rax
    jz .tir_drop_args
    mov rbx, rax                ; iter builtin Value (owned)
    mov rdi, rax
    mov rsi, r12                ; args tuple (stolen by ir_reduce_tuple)
    xor edx, edx
    xor ecx, ecx                ; 2-tuple (iter, (list,))
    call ir_reduce_tuple
    mov r12, rax
    mov rdi, rbx
    DECREF_V rdi, rcx
    mov rax, r12
    jmp .tir_out
.tir_drop_args:
    mov rdi, r12
    call obj_decref
    jmp .tir_fail
.tir_drop_list:
    mov rdi, [rbp - TIR_LIST]
    call obj_decref
.tir_fail:
    xor eax, eax
.tir_out:
    pop r12
    pop rbx
    leave
    ret
END_FUNC tableiter_reduce_core

;; ============================================================================
;; setiter_reduce(rdi = args Value[], rsi = nargs) -> (iter, (list,))
;; Fails: 0
;; ============================================================================
global setiter_reduce
DEF_FUNC setiter_reduce
    cmp rsi, 1
    jne .sir_args
    mov rdi, [rdi]
    mov esi, SET_ENTRY_SIZE
    xor edx, edx
    call tableiter_reduce_core  ; err: 0 propagates directly
    leave
    ret
.sir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC setiter_reduce

;; ============================================================================
;; dictiter_reduce(rdi = args Value[], rsi = nargs) -> (iter, (list,))
;; Fails: 0
;; ============================================================================
global dictiter_reduce
DEF_FUNC dictiter_reduce
    cmp rsi, 1
    jne .dir_args
    mov rdi, [rdi]
    mov esi, DictEntry_size
    xor edx, edx
    call tableiter_reduce_core  ; err: 0 propagates directly
    leave
    ret
.dir_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC dictiter_reduce

;; ============================================================================
;; dictrev_reduce(rdi = args Value[], rsi = nargs) -> (iter, (list,))
;; Fails: 0
;; ============================================================================
global dictrev_reduce
DEF_FUNC dictrev_reduce
    cmp rsi, 1
    jne .drr_args
    mov rdi, [rdi]
    mov esi, DictEntry_size
    mov edx, 1
    call tableiter_reduce_core  ; err: 0 propagates directly
    leave
    ret
.drr_args:
    SET_EXC exc_TypeError_type, "__reduce__() takes exactly one argument"
    RET_NULL
    leave
    ret
END_FUNC dictrev_reduce
