; bisect.asm - native `_bisect` module (CPython Modules/_bisectmodule.c).
;
; Implements all 4 bisection functions in x86-64 assembly:
;   - bisect_left(a, x, lo=0, hi=None, *, key=None) -> int
;   - bisect_right(a, x, lo=0, hi=None, *, key=None) -> int
;   - insort_left(a, x, lo=0, hi=None, *, key=None) -> None
;   - insort_right(a, x, lo=0, hi=None, *, key=None) -> None

%include "macros.inc"
%include "object.inc"
%include "threadstate.inc"

ASM_INIT

extern builtin_func_new
extern builtin_len
extern dict_new
extern dict_set_str
extern dict_type
extern exc_AttributeError_type
extern exc_IndexError_type
extern exc_OverflowError_type
extern exc_TypeError_type
extern exc_ValueError_type
extern int_fits_i64
extern int_to_i64
extern list_type
extern math_bind_kw_named
extern module_new
extern none_singleton
extern obj_as_index
extern obj_call_n
extern obj_decref
extern obj_getattr_opt
extern obj_richcompare_bool
extern set_exception
extern str_from_cstr_heap
extern tuple_type

section .text

;; ============================================================================
;; bs_as_ssize(rdi = Value) -> rax = i64, edx = 1 on ok / 0 on error
;; Converts an index-like object to signed 64-bit integer (Py_ssize_t).
;; ============================================================================
DEF_FUNC_LOCAL bs_as_ssize
    call obj_as_index                   ; err: checked via current_exception below
    cmp rax, -1
    jne .ok
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
.ok:
    mov edx, 1
    leave
    ret
.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC bs_as_ssize

;; ============================================================================
;; bs_get_len(rdi = seq Value) -> rax = i64, edx = 1 on ok / 0 on error
;; Computes len(seq) via builtin_len.
;; ============================================================================
BGL_ARG   equ 8
BGL_RES   equ 16
BGL_FRAME equ 16                        ; + 0 pushes = 16, 16-aligned
DEF_FUNC_LOCAL bs_get_len, BGL_FRAME
    mov [rbp - BGL_ARG], rdi
    lea rdi, [rbp - BGL_ARG]
    mov esi, 1
    call builtin_len
    ERR_NULL .fail
    mov [rbp - BGL_RES], rax
    mov rdi, rax
    call int_fits_i64
    test eax, eax
    jz .ovf
    mov rdi, [rbp - BGL_RES]
    call int_to_i64
    push rax
    sub rsp, 8
    mov rax, [rbp - BGL_RES]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    mov edx, 1
    leave
    ret
.ovf:
    mov rax, [rbp - BGL_RES]
    DECREF_V rax, rcx
    FAIL exc_OverflowError_type, "cannot fit 'int' into an index-sized integer", .fail
.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC bs_get_len

;; ============================================================================
;; bs_getitem(rdi = seq Value, rsi = mid i64) -> rax = owned Value or 0
;; Reads seq[mid], rejecting dict and non-indexable types.
;; Fails: 0
;; ============================================================================
BGI_SEQ   equ 8
BGI_MID   equ 16
BGI_IDX   equ 24
BGI_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL bs_getitem, BGI_FRAME
    mov [rbp - BGI_SEQ], rdi
    mov [rbp - BGI_MID], rsi

    V_TEST_PTR rdi, rax
    ja .not_indexable
    test rdi, rdi
    jz .not_indexable
    mov rcx, [rdi + PyObject.ob_type]

    ; Fast path: exact list
    lea rdx, [rel list_type]
    cmp rcx, rdx
    jne .chk_tuple
    cmp rsi, [rdi + PyListObject.ob_size]
    jae .oob
    mov rax, [rdi + PyListObject.ob_item]
    mov rax, [rax + rsi*8]
    INCREF_V rax, rdx
    leave
    ret

.chk_tuple:
    lea rdx, [rel tuple_type]
    cmp rcx, rdx
    jne .chk_general
    cmp rsi, [rdi + PyTupleObject.ob_size]
    jae .oob
    mov rax, [rdi + PyTupleObject.ob_item]
    mov rax, [rax + rsi*8]
    INCREF_V rax, rdx
    leave
    ret

.chk_general:
    ; Reject exact dict (not a sequence)
    lea rdx, [rel dict_type]
    cmp rcx, rdx
    je .not_seq

    ; Prefer mp_subscript (covers custom __getitem__, str, bytes, range, array, UserList, etc.)
    mov r8, [rcx + PyTypeObject.tp_as_mapping]
    test r8, r8
    jz .not_indexable
    mov r8, [r8 + PyMappingMethods.mp_subscript]
    test r8, r8
    jz .not_indexable

    push r8
    sub rsp, 8
    mov rdi, [rbp - BGI_MID]
    call val_from_i64
    mov [rbp - BGI_IDX], rax
    add rsp, 8
    pop r8

    mov rdi, [rbp - BGI_SEQ]
    mov rsi, [rbp - BGI_IDX]
    call r8                             ; err: returned directly after decref of idx
    push rax
    sub rsp, 8
    mov rax, [rbp - BGI_IDX]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    leave
    ret

.oob:
    FAIL exc_IndexError_type, "list index out of range", .fail
.not_seq:
    FAIL exc_TypeError_type, "dict is not a sequence", .fail
.not_indexable:
    FAIL exc_TypeError_type, "object does not support indexing", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC bs_getitem

;; ============================================================================
;; bs_check_seq(rdi = seq Value) -> eax = 1 if indexable sequence, 0 with TypeError
;; Validates sequence support up front (even when lo >= hi), matching CPython's
;; get_sq_item check in internal_bisect_left/right.
;; ============================================================================
DEF_FUNC_LOCAL bs_check_seq
    V_TEST_PTR rdi, rax
    ja .bad
    test rdi, rdi
    jz .bad
    mov rcx, [rdi + PyObject.ob_type]
    lea rdx, [rel dict_type]
    cmp rcx, rdx
    je .not_seq
    mov rax, [rcx + PyTypeObject.tp_as_mapping]
    test rax, rax
    jz .bad
    cmp qword [rax + PyMappingMethods.mp_subscript], 0
    je .bad
    mov eax, 1
    leave
    ret
.not_seq:
    FAIL exc_TypeError_type, "dict is not a sequence", .fail
.bad:
    FAIL exc_TypeError_type, "object does not support indexing", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC bs_check_seq

;; ============================================================================
;; bs_parse_args(rdi = args, rsi = nargs, rdx = out[5] ptr, rcx = fn_name cstr)
;;   -> eax = 1 on success, 0 on error (TypeError/ValueError/OverflowError set)
;; Parses (a, x, lo=0, hi=None, *, key=None):
;;   out[0]=a, out[1]=x, out[2]=lo(i64), out[3]=hi(i64 or -1), out[4]=key(Value)
;; ============================================================================
BPA_ARGS  equ 8
BPA_OUT   equ 16
BPA_NAME  equ 24
BPA_KW4   equ 32                        ; key (out_kw[4])
BPA_KW3   equ 40                        ; hi  (out_kw[3])
BPA_KW2   equ 48                        ; lo  (out_kw[2])
BPA_KW1   equ 56                        ; x   (out_kw[1])
BPA_KW0   equ 64                        ; a   (out_kw[0], lowest addr)
BPA_FRAME equ 64                        ; + 0 pushes = 64, 16-aligned
DEF_FUNC_LOCAL bs_parse_args, BPA_FRAME
    mov [rbp - BPA_ARGS], rdi
    mov [rbp - BPA_OUT], rdx
    mov [rbp - BPA_NAME], rcx

    mov qword [rbp - BPA_KW0], 0
    mov qword [rbp - BPA_KW1], 0
    mov qword [rbp - BPA_KW2], 0
    mov qword [rbp - BPA_KW3], 0
    mov qword [rbp - BPA_KW4], 0

    lea rdx, [rel bs_kwnames]
    lea rcx, [rbp - BPA_KW0]
    mov r8, [rbp - BPA_NAME]
    call math_bind_kw_named
    ERR_M1 .fail
    ; key is keyword-only, so at most 4 positional arguments are allowed
    cmp rax, 4
    ja .too_many

    mov r8, [rbp - BPA_ARGS]
    xor ecx, ecx
.fill:
    cmp rcx, rax
    jae .chk_req
    cmp qword [rbp - BPA_KW0 + rcx*8], 0
    jne .dup
    mov rdx, [r8 + rcx*8]
    mov [rbp - BPA_KW0 + rcx*8], rdx
    inc rcx
    jmp .fill

.chk_req:
    cmp qword [rbp - BPA_KW0], 0
    je .missing_a
    cmp qword [rbp - BPA_KW1], 0
    je .missing_x

    mov r8, [rbp - BPA_OUT]
    mov rax, [rbp - BPA_KW0]
    mov [r8], rax                       ; out[0] = a
    mov rax, [rbp - BPA_KW1]
    mov [r8 + 8], rax                   ; out[1] = x

    ; lo (default 0)
    mov qword [r8 + 16], 0
    mov rdi, [rbp - BPA_KW2]
    test rdi, rdi
    jz .parse_hi
    call bs_as_ssize
    test edx, edx
    jz .fail
    mov r8, [rbp - BPA_OUT]
    mov [r8 + 16], rax

.parse_hi:
    ; hi (default -1 meaning None -> len(a))
    mov r8, [rbp - BPA_OUT]
    mov qword [r8 + 24], -1
    mov rdi, [rbp - BPA_KW3]
    test rdi, rdi
    jz .parse_key
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .parse_key
    call bs_as_ssize
    test edx, edx
    jz .fail
    mov r8, [rbp - BPA_OUT]
    mov [r8 + 24], rax

.parse_key:
    mov r8, [rbp - BPA_OUT]
    mov rax, [rbp - BPA_KW4]
    test rax, rax
    jnz .have_key
    lea rax, [rel none_singleton]
.have_key:
    mov [r8 + 32], rax
    mov eax, 1
    leave
    ret

.too_many:
    FAIL exc_TypeError_type, "bisect takes at most 4 positional arguments", .fail
.dup:
    FAIL exc_TypeError_type, "got multiple values for argument", .fail
.missing_a:
    FAIL exc_TypeError_type, "missing required argument 'a'", .fail
.missing_x:
    FAIL exc_TypeError_type, "missing required argument 'x'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC bs_parse_args

;; ============================================================================
;; bs_search(rdi = a, rsi = x, rdx = lo, rcx = hi (-1=None), r8 = key, r9d = is_left)
;;   -> rax = index (>= 0) or -1 on error
;; Shared binary search for bisect_left (is_left=1) and bisect_right (is_left=0).
;; Fails: -1
;; ============================================================================
BS_A      equ 8
BS_X      equ 16
BS_LO     equ 24
BS_HI     equ 32
BS_KEY    equ 40
BS_LEFT   equ 48
BS_MID    equ 56
BS_ITEM   equ 64
BS_CALLA  equ 72
BS_FRAME  equ 80                        ; + 0 pushes = 80, 16-aligned
DEF_FUNC_LOCAL bs_search, BS_FRAME
    mov [rbp - BS_A], rdi
    mov [rbp - BS_X], rsi
    mov [rbp - BS_LO], rdx
    mov [rbp - BS_HI], rcx
    mov [rbp - BS_KEY], r8
    mov [rbp - BS_LEFT], r9

    test rdx, rdx
    js .neg_lo

    cmp rcx, -1
    jne .chk_seq
    mov rdi, [rbp - BS_A]
    call bs_get_len
    test edx, edx
    jz .fail
    mov [rbp - BS_HI], rax

.chk_seq:
    mov rdi, [rbp - BS_A]
    call bs_check_seq
    test eax, eax
    jz .fail

.loop:
    mov rax, [rbp - BS_LO]
    mov rcx, [rbp - BS_HI]
    cmp rax, rcx
    jge .done

    ; mid = ((size_t)lo + (size_t)hi) >> 1 (overflow-free)
    add rax, rcx
    shr rax, 1
    mov [rbp - BS_MID], rax

    mov rdi, [rbp - BS_A]
    mov rsi, rax
    call bs_getitem
    ERR_NULL .fail
    mov [rbp - BS_ITEM], rax

    ; Apply key(litem) if key is not None
    mov rdi, [rbp - BS_KEY]
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .do_cmp
    mov [rbp - BS_CALLA], rax
    lea rsi, [rbp - BS_CALLA]
    mov edx, 1
    call obj_call_n
    ERR_NULL .fail_item
    mov rcx, [rbp - BS_ITEM]
    mov [rbp - BS_ITEM], rax
    DECREF_V rcx, rdx

.do_cmp:
    ; is_left=1: litem < x ? lo=mid+1 : hi=mid
    ; is_left=0: x < litem ? hi=mid   : lo=mid+1
    cmp qword [rbp - BS_LEFT], 0
    jne .cmp_left
    mov rdi, [rbp - BS_X]
    mov rsi, [rbp - BS_ITEM]
    jmp .run_cmp
.cmp_left:
    mov rdi, [rbp - BS_ITEM]
    mov rsi, [rbp - BS_X]
.run_cmp:
    mov edx, PY_LT
    call obj_richcompare_bool           ; err: checked via eax < 0 after decref
    push rax
    sub rsp, 8
    mov rax, [rbp - BS_ITEM]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax

    test eax, eax
    js .fail
    mov rcx, [rbp - BS_MID]
    cmp qword [rbp - BS_LEFT], 0
    jne .upd_left
    ; right: if (x < litem) hi = mid else lo = mid + 1
    test eax, eax
    jnz .set_hi
    inc rcx
    mov [rbp - BS_LO], rcx
    jmp .loop
.upd_left:
    ; left: if (litem < x) lo = mid + 1 else hi = mid
    test eax, eax
    jz .set_hi
    inc rcx
    mov [rbp - BS_LO], rcx
    jmp .loop
.set_hi:
    mov [rbp - BS_HI], rcx
    jmp .loop

.done:
    mov rax, [rbp - BS_LO]
    leave
    ret
.fail_item:
    mov rax, [rbp - BS_ITEM]
    DECREF_V rax, rcx
    jmp .fail
.neg_lo:
    FAIL exc_ValueError_type, "lo must be non-negative", .fail
.fail:
    mov rax, -1
    leave
    ret
END_FUNC bs_search

;; ============================================================================
;; bs_bisect_common(rdi = args, rsi = nargs, edx = is_left, rcx = fn_name)
;;   -> int Value or 0
;; ============================================================================
BBC_LEFT  equ 8
BBC_OUT4  equ 16
BBC_OUT3  equ 24
BBC_OUT2  equ 32
BBC_OUT1  equ 40
BBC_OUT0  equ 48                        ; out[0..4] = a, x, lo, hi, key (ascending!)
BBC_FRAME equ 48                        ; + 0 pushes = 48, 16-aligned
DEF_FUNC_LOCAL bs_bisect_common, BBC_FRAME
    mov [rbp - BBC_LEFT], rdx
    lea rdx, [rbp - BBC_OUT0]
    call bs_parse_args
    test eax, eax
    jz .fail
    mov rdi, [rbp - BBC_OUT0]
    mov rsi, [rbp - BBC_OUT1]
    mov rdx, [rbp - BBC_OUT2]
    mov rcx, [rbp - BBC_OUT3]
    mov r8, [rbp - BBC_OUT4]
    mov r9, [rbp - BBC_LEFT]
    call bs_search
    ERR_M1 .fail
    mov rdi, rax
    call val_from_i64
    leave
    ret
.fail:
    xor eax, eax
    leave
    ret
END_FUNC bs_bisect_common

;; ============================================================================
;; bs_insort_common(rdi = args, rsi = nargs, edx = is_left, rcx = fn_name)
;;   -> None or 0
;; ============================================================================
BIC_LEFT  equ 8
BIC_OUT4  equ 16                        ; key
BIC_OUT3  equ 24                        ; hi
BIC_OUT2  equ 32                        ; lo
BIC_OUT1  equ 40                        ; x
BIC_OUT0  equ 48                        ; a (lowest addr of out[0..4])
BIC_KEYX  equ 56
BIC_IDX   equ 64
BIC_METH  equ 72
BIC_STR   equ 80
BIC_ARG1  equ 88                        ; x (call args[1])
BIC_ARG0  equ 96                        ; idx_obj (call args[0])
BIC_FRAME equ 96                        ; + 0 pushes = 96, 16-aligned
DEF_FUNC_LOCAL bs_insort_common, BIC_FRAME
    mov [rbp - BIC_LEFT], rdx
    lea rdx, [rbp - BIC_OUT0]
    call bs_parse_args
    test eax, eax
    jz .fail

    mov qword [rbp - BIC_KEYX], 0
    mov rdi, [rbp - BIC_OUT4]
    lea rcx, [rel none_singleton]
    cmp rdi, rcx
    je .search_plain

    ; key_x = key(x)
    mov rax, [rbp - BIC_OUT1]
    mov [rbp - BIC_ARG0], rax
    lea rsi, [rbp - BIC_ARG0]
    mov edx, 1
    call obj_call_n
    ERR_NULL .fail
    mov [rbp - BIC_KEYX], rax
    mov rsi, rax
    jmp .do_search

.search_plain:
    mov rsi, [rbp - BIC_OUT1]
.do_search:
    mov rdi, [rbp - BIC_OUT0]
    mov rdx, [rbp - BIC_OUT2]
    mov rcx, [rbp - BIC_OUT3]
    mov r8, [rbp - BIC_OUT4]
    mov r9, [rbp - BIC_LEFT]
    call bs_search                      ; err: checked via rax < 0 after decref of key_x
    mov [rbp - BIC_IDX], rax
    mov rax, [rbp - BIC_KEYX]
    test rax, rax
    jz .chk_idx
    DECREF_V rax, rcx
.chk_idx:
    cmp qword [rbp - BIC_IDX], 0
    js .fail

    ; Call a.insert(index, x)
    lea rdi, [rel bs_n_insert]
    call str_from_cstr_heap
    mov [rbp - BIC_STR], rax
    mov rdi, [rbp - BIC_OUT0]
    mov rsi, rax
    call obj_getattr_opt        ; err: 0 checked below (absent or pending error)
    push rax
    sub rsp, 8
    mov rdi, [rbp - BIC_STR]
    call obj_decref
    add rsp, 8
    pop rax
    test rax, rax
    jz .no_insert
    mov [rbp - BIC_METH], rax

    mov rdi, [rbp - BIC_IDX]
    call val_from_i64
    mov [rbp - BIC_ARG0], rax
    mov rax, [rbp - BIC_OUT1]
    mov [rbp - BIC_ARG1], rax

    mov rdi, [rbp - BIC_METH]
    lea rsi, [rbp - BIC_ARG0]
    mov edx, 2
    call obj_call_n                     ; err: checked via ERR_NULL after decrefs
    push rax
    sub rsp, 8
    mov rax, [rbp - BIC_ARG0]
    DECREF_V rax, rcx
    mov rax, [rbp - BIC_METH]
    DECREF_V rax, rcx
    add rsp, 8
    pop rax
    ERR_NULL .fail
    DECREF_V rax, rcx

    lea rax, [rel none_singleton]
    INCREF rax
    leave
    ret

.no_insert:
    cmp qword [gs:ThreadState.current_exception], 0
    jne .fail
    FAIL exc_AttributeError_type, "object has no attribute 'insert'", .fail
.fail:
    xor eax, eax
    leave
    ret
END_FUNC bs_insort_common

;; bs_bisect_left_fn(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL bs_bisect_left_fn
    mov edx, 1
    lea rcx, [rel bs_n_bisect_left]
    call bs_bisect_common
    leave
    ret
END_FUNC bs_bisect_left_fn

;; bs_bisect_right_fn(rdi = args, rsi = nargs) -> int or 0
DEF_FUNC_LOCAL bs_bisect_right_fn
    xor edx, edx
    lea rcx, [rel bs_n_bisect_right]
    call bs_bisect_common
    leave
    ret
END_FUNC bs_bisect_right_fn

;; bs_insort_left_fn(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL bs_insort_left_fn
    mov edx, 1
    lea rcx, [rel bs_n_insort_left]
    call bs_insort_common
    leave
    ret
END_FUNC bs_insort_left_fn

;; bs_insort_right_fn(rdi = args, rsi = nargs) -> None or 0
DEF_FUNC_LOCAL bs_insort_right_fn
    xor edx, edx
    lea rcx, [rel bs_n_insort_right]
    call bs_insort_common
    leave
    ret
END_FUNC bs_insort_right_fn

;; bs_add_fn(rdi = dict, rsi = name cstr, rdx = fn) -> void
BAF_DICT  equ 8
BAF_NAME  equ 16
BAF_KEY   equ 24
BAF_VAL   equ 32
BAF_FRAME equ 32                        ; + 0 pushes = 32, 16-aligned
DEF_FUNC_LOCAL bs_add_fn, BAF_FRAME
    mov [rbp - BAF_DICT], rdi
    mov [rbp - BAF_NAME], rsi
    mov rdi, rdx
    extern builtin_func_new_kw
    call builtin_func_new_kw
    mov dword [rax + PyObject.ob_ref_local], REF_IMMORTAL_LOCAL
    mov dword [rax + PyObject.ob_ref_shared], 0
    mov dword [rax + PyObject.ob_tid], REF_TID_IMMORTAL
    mov [rbp - BAF_VAL], rax
    mov rdi, [rbp - BAF_NAME]
    call str_from_cstr_heap
    mov [rbp - BAF_KEY], rax
    mov rdi, [rbp - BAF_DICT]
    mov rsi, rax
    mov rdx, [rbp - BAF_VAL]
    call dict_set_str
    mov rdi, [rbp - BAF_KEY]
    call obj_decref
    mov rdi, [rbp - BAF_VAL]
    call obj_decref
    leave
    ret
END_FUNC bs_add_fn

;; ============================================================================
;; bisect_module_create() -> PyModuleObject* (_bisect)
;; ============================================================================
BMC_KEY   equ 8
BMC_FRAME equ 16                        ; + 2 pushes = 32, 16-aligned
global bisect_module_create
DEF_FUNC bisect_module_create, BMC_FRAME
    push rbx
    push r12

    call dict_new
    mov r12, rax

    mov rdi, r12
    lea rsi, [rel bs_n_bisect_left]
    lea rdx, [rel bs_bisect_left_fn]
    call bs_add_fn

    mov rdi, r12
    lea rsi, [rel bs_n_bisect_right]
    lea rdx, [rel bs_bisect_right_fn]
    call bs_add_fn

    mov rdi, r12
    lea rsi, [rel bs_n_insort_left]
    lea rdx, [rel bs_insort_left_fn]
    call bs_add_fn

    mov rdi, r12
    lea rsi, [rel bs_n_insort_right]
    lea rdx, [rel bs_insort_right_fn]
    call bs_add_fn

    lea rdi, [rel bs_n_module]
    call str_from_cstr_heap
    mov [rbp - BMC_KEY], rax
    mov rdi, rax
    mov rsi, r12
    call module_new
    mov rbx, rax
    mov rdi, [rbp - BMC_KEY]
    call obj_decref
    mov rdi, r12
    call obj_decref
    mov rax, rbx
    pop r12
    pop rbx
    leave
    ret
END_FUNC bisect_module_create

section .rodata
bs_n_module:       db "_bisect", 0
bs_n_bisect_left:  db "bisect_left", 0
bs_n_bisect_right: db "bisect_right", 0
bs_n_insort_left:  db "insort_left", 0
bs_n_insort_right: db "insort_right", 0
bs_n_insert:       db "insert", 0

bs_kw_a:           db "a", 0
bs_kw_x:           db "x", 0
bs_kw_lo:          db "lo", 0
bs_kw_hi:          db "hi", 0
bs_kw_key:         db "key", 0

align 8
bs_kwnames:
    dq bs_kw_a, bs_kw_x, bs_kw_lo, bs_kw_hi, bs_kw_key, 0
