; opt_fold.asm - AST constant folding and peephole AST rewrites
;
; Runs once on the parsed AST right after sym_finalize() and before codegen.
; Because compile_ast_raw() returns before this point, ast.parse() still sees
; the unmodified source tree, matching CPython 3.12's ast_opt.c.
;
; Bottom-up walk:
;   - Unary ops (+, -, ~, not) on constants, plus `not (a is/is not/in/not in b)`
;     inversion into the opposite comparison operator.
;   - Binary ops (+, -, *, /, //, %, **, <<, >>, &, |, ^) on numeric constants,
;     plus +, * on str/bytes/tuple with CPython's size caps (<=4096 sequence
;     length, <=128-bit shift/power).
;   - Subscript on const str/bytes/tuple with const int index (in-bounds only).
;   - Tuple displays (CTX_LOAD) of all constants -> single PyTupleObject const.
;   - Literal list in `in`/`not in`, sync `for`, or sync comprehension iter ->
;     tuple (folded to const tuple if all consts, else BUILD_TUPLE).
;   - Literal set of all constants in `in`/`not in` -> PyFrozenSetObject const.
;
; Cardinal rule of src/compiler/: NEVER call raise_exception.  Every runtime
; helper invoked here returns 0/-1 with current_exception set on error; on any
; failure we clear & decref current_exception and leave the AST node unfolded.

%include "macros.inc"
%include "object.inc"
%include "value.inc"
%include "opcodes.inc"
%include "compiler.inc"

extern ast_at
extern ast_child
extern ast_obj
extern ast_obj_at
extern obj_decref
extern tuple_new
extern tuple_concat
extern tuple_repeat
extern tuple_subscript
extern str_concat
extern str_repeat
extern str_getitem
extern bytes_concat
extern bytes_repeat
extern bytes_subscript
extern set_new_of_type
extern set_add
extern int_fits_i64

extern int_type
extern bool_type
extern complex_type
extern str_type
extern bytes_type
extern tuple_type
extern frozenset_type
extern none_type
extern ellipsis_type
extern bool_true
extern bool_false
extern notimpl_singleton
extern int_number_methods
extern float_number_methods
extern complex_number_methods

; Caps matching CPython 3.12 Python/ast_opt.c
OPT_MAX_STR_SIZE equ 4096
OPT_MAX_INT_BITS equ 128

section .rodata

; Map NB_* (0..12) to PyNumberMethods byte offset, or -1 if unsupported.
align 8
opt_nb_off_table:
    dq PyNumberMethods.nb_add           ; 0  NB_ADD
    dq PyNumberMethods.nb_and           ; 1  NB_AND
    dq PyNumberMethods.nb_floor_divide  ; 2  NB_FLOOR_DIVIDE
    dq PyNumberMethods.nb_lshift        ; 3  NB_LSHIFT
    dq -1                               ; 4  NB_MATRIX_MULTIPLY
    dq PyNumberMethods.nb_multiply      ; 5  NB_MULTIPLY
    dq PyNumberMethods.nb_remainder     ; 6  NB_REMAINDER
    dq PyNumberMethods.nb_or            ; 7  NB_OR
    dq PyNumberMethods.nb_power         ; 8  NB_POWER
    dq PyNumberMethods.nb_rshift        ; 9  NB_RSHIFT
    dq PyNumberMethods.nb_subtract      ; 10 NB_SUBTRACT
    dq PyNumberMethods.nb_true_divide   ; 11 NB_TRUE_DIVIDE
    dq PyNumberMethods.nb_xor           ; 12 NB_XOR

section .text

;; ============================================================================
;; opt_clear_exc() -> nothing
;; Clear and release any pending runtime exception left by a failed fold.
;; ============================================================================
DEF_FUNC_LOCAL opt_clear_exc, 16
    mov rdi, [gs:ThreadState.current_exception]
    test rdi, rdi
    jz .done
    mov qword [gs:ThreadState.current_exception], 0
    call obj_decref
.done:
    leave
    ret
END_FUNC opt_clear_exc

;; ============================================================================
;; opt_num_methods(rdi = Value v) -> rax = PyNumberMethods* or 0
;; Returns the numeric method table only for built-in numeric literal types
;; (int, bool, float, complex).
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_num_methods
    V_IS_INT rdi, rcx
    jae .is_int
    V_IS_FLOAT rdi, rcx
    jbe .is_float
    test rdi, rdi
    jz .none
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, int_type
    je .is_int
    IS_TYPE rax, bool_type
    je .is_bool
    IS_TYPE rax, complex_type
    je .is_complex
    extern float_type
    IS_TYPE rax, float_type             ; a folded NaN
    je .is_float
.none:
    xor eax, eax
    ret
.is_int:
    lea rax, [rel int_number_methods]
    ret
.is_bool:
    mov rax, [rel bool_type + PyTypeObject.tp_as_number]
    ret
.is_float:
    lea rax, [rel float_number_methods]
    ret
.is_complex:
    lea rax, [rel complex_number_methods]
    ret
END_FUNC opt_num_methods

;; ============================================================================
;; opt_is_int_like(rdi = Value v) -> eax = 1 if int or bool, else 0
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_is_int_like
    V_IS_INT rdi, rcx
    jae .yes
    V_TEST_PTR rdi, rcx
    ja .no
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, int_type
    je .yes
    IS_TYPE rax, bool_type
    je .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret
END_FUNC opt_is_int_like

;; ============================================================================
;; opt_val_to_i64(rdi = Value v) -> rax = int64, edx = 1 ok / 0 fail
;; Extracts an int64 from a SmallInt, bool, or compact heap PyIntObject.
;; ============================================================================
DEF_FUNC_LOCAL opt_val_to_i64, 16
    V_IS_INT rdi, rcx
    jae .small
    V_TEST_PTR rdi, rcx
    ja .fail
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, bool_type
    je .is_bool
    IS_TYPE rax, int_type
    jne .fail
    ; int_fits_i64(rdi = PyIntObject*) -> rax = value, edx = 1 if fits
    call int_fits_i64
    leave
    ret
.small:
    mov rax, rdi
    V_TO_I64 rax
    mov edx, 1
    leave
    ret
.is_bool:
    xor eax, eax
    CMP_SYM rdi, bool_true
    sete al
    mov edx, 1
    leave
    ret
.fail:
    xor eax, eax
    xor edx, edx
    leave
    ret
END_FUNC opt_val_to_i64

;; ============================================================================
;; opt_i64_bitlen(rdi = int64_t x) -> eax = bit_length(|x|) (0..64)
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_i64_bitlen
    mov rax, rdi
    test rax, rax
    jz .zero
    jns .pos
    neg rax
    js .min_i64                         ; INT64_MIN -> 64 bits
.pos:
    bsr rcx, rax
    lea eax, [rcx + 1]
    ret
.min_i64:
    mov eax, 64
    ret
.zero:
    xor eax, eax
    ret
END_FUNC opt_i64_bitlen

;; ============================================================================
;; opt_int_within_cap(rdi = Value v) -> eax = 1 if non-int or <=128-bit int
;; Prevents compile-time blowup on huge integer literals.
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_int_within_cap
    V_IS_INT rdi, rcx
    jae .ok
    V_TEST_PTR rdi, rcx
    ja .ok
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, int_type
    jne .ok
    ; Heap PyIntObject: check signed limb count at PyIntObject.size (<= 2 limbs = 128 bits).
    mov eax, [rdi + PyIntObject.size]
    test eax, eax
    jns .pos
    neg eax
.pos:
    cmp eax, 2                          ; <= 2 limbs = 128 bits
    jle .ok
    xor eax, eax
    ret
.ok:
    mov eax, 1
    ret
END_FUNC opt_int_within_cap

;; ============================================================================
;; opt_const_truthy(rdi = Value v) -> eax = 0 (false), 1 (true), -1 (unknown)
;; Pure truthiness test for immutable literal constants; never calls Python.
;; Also exported for opt_ir.asm.
;; ============================================================================
global opt_const_truthy
DEF_FUNC_BARE opt_const_truthy
    V_IS_INT rdi, rcx
    jae .small_int
    V_IS_FLOAT rdi, rcx
    jbe .is_float
    test rdi, rdi
    jz .unknown
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, none_type
    je .ret_false
    IS_TYPE rax, bool_type
    je .is_bool
    IS_TYPE rax, ellipsis_type
    je .ret_true
    IS_TYPE rax, int_type
    je .heap_int
    IS_TYPE rax, str_type
    je .check_ob_size
    IS_TYPE rax, bytes_type
    je .check_ob_size
    IS_TYPE rax, tuple_type
    je .check_ob_size
    IS_TYPE rax, frozenset_type
    je .check_ob_size
    IS_TYPE rax, complex_type
    je .is_complex
    IS_TYPE rax, float_type
    je .heap_float
.unknown:
    mov eax, -1
    ret
.small_int:
    mov rax, rdi
    V_TO_I64 rax
    test rax, rax
    setnz al
    movzx eax, al
    ret
.heap_float:
    mov rdi, [rdi + PyFloatObject.value]
    jmp .float_bits
.is_float:
    V_TO_F64 rdi
.float_bits:
    movq xmm0, rdi
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp .ret_true                        ; NaN is truthy
    jne .ret_true
    jmp .ret_false
.is_bool:
    CMP_SYM rdi, bool_true
    sete al
    movzx eax, al
    ret
.heap_int:
    mov eax, [rdi + PyIntObject.mpz + 4]
    test eax, eax
    setnz al
    movzx eax, al
    ret
.check_ob_size:
    ; PyStrObject, PyBytesObject, PyTupleObject, PyDictObject(frozenset) all
    ; place ob_size at offset 24 (PyVarObject.ob_size).
    cmp qword [rdi + PyVarObject.ob_size], 0
    setnz al
    movzx eax, al
    ret
.is_complex:
    movsd xmm0, [rdi + PyComplexObject.cval_real]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp .ret_true
    jne .ret_true
    movsd xmm0, [rdi + PyComplexObject.cval_imag]
    ucomisd xmm0, xmm1
    jp .ret_true
    jne .ret_true
.ret_false:
    xor eax, eax
    ret
.ret_true:
    mov eax, 1
    ret
END_FUNC opt_const_truthy

;; ============================================================================
;; opt_set_const(rdi = Comp *c, esi = uint32_t node, rdx = Value owned_val)
;;   -> nothing
;; Stores owned_val in comp.objs and rewrites `node` in-place to AST_CONST
;; with AF_FOLDED set.
;; ============================================================================
OSC_NODE  equ 16
OSC_IDX   equ 24
OSC_VAL   equ 32
OSC_FRAME equ 40                        ; + 1 push = 48, 16-aligned
DEF_FUNC_LOCAL opt_set_const, OSC_FRAME
    push rbx
    mov rbx, rdi
    mov [rbp - OSC_NODE], rsi
    ; A folded string is interned on comp_intern's rule, as a literal is.
    V_TEST_PTR rdx, rax
    ja .osc_store
    IS_OBJ_TYPE rdx, str_type
    jne .osc_store
    mov [rbp - OSC_VAL], rdx
    lea rdi, [rdx + PyStrObject.data]
    mov rsi, [rdx + PyStrObject.ob_size]
    extern str_all_name_chars
    call str_all_name_chars
    mov rdx, [rbp - OSC_VAL]
    test eax, eax
    jz .osc_store
    mov rdi, rdx
    extern str_intern_steal
    call str_intern_steal
    mov rdx, rax
.osc_store:
    mov rdi, rbx
    mov rsi, rdx
    call ast_obj                        ; rax = obj index
    mov [rbp - OSC_IDX], rax
    mov rdi, rbx
    mov rsi, [rbp - OSC_NODE]
    call ast_at
    mov rcx, [rbp - OSC_IDX]
    mov byte [rax + AstNode.kind], AST_CONST
    mov byte [rax + AstNode.subkind], 0
    mov word [rax + AstNode.flags], AF_FOLDED
    mov [rax + AstNode.a], ecx
    mov dword [rax + AstNode.b], 0
    mov dword [rax + AstNode.c], 0
    mov dword [rax + AstNode.clist], 0
    mov dword [rax + AstNode.nchild], 0
    pop rbx
    leave
    ret
END_FUNC opt_set_const

;; ============================================================================
;; opt_node_const_val(rdi = Comp *c, esi = uint32_t node)
;;   -> rax = Value, edx = 1 if node is AST_CONST, else 0
;; ============================================================================
DEF_FUNC_LOCAL opt_node_const_val, 8
    push rbx
    mov rbx, rdi
    call ast_at
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .no
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov edx, 1
    pop rbx
    leave
    ret
.no:
    xor eax, eax
    xor edx, edx
    pop rbx
    leave
    ret
END_FUNC opt_node_const_val

;; ============================================================================
;; opt_fold_unaryop(rdi = Comp *c, esi = uint32_t node) -> nothing
;; ============================================================================
OFU_NODE  equ 24
OFU_OP    equ 32
OFU_CHILD equ 40
OFU_VAL   equ 48
OFU_FRAME equ 56                        ; + 2 pushes = 72 -> pad to 80
DEF_FUNC_LOCAL opt_fold_unaryop, 64     ; + 2 pushes = 80
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - OFU_NODE], rsi

    call ast_at
    movzx ecx, byte [rax + AstNode.subkind]
    mov [rbp - OFU_OP], rcx
    mov ecx, [rax + AstNode.a]
    mov [rbp - OFU_CHILD], rcx

    cmp qword [rbp - OFU_OP], UOP_NOT
    jne .numeric

    ; Check `not (a is/is not/in/not in b)` with a single comparison.
    mov rdi, rbx
    mov rsi, [rbp - OFU_CHILD]
    call ast_at
    cmp byte [rax + AstNode.kind], AST_COMPARE
    jne .not_const
    cmp dword [rax + AstNode.nchild], 1
    jne .not_const
    ; Read op from child-list index 0.
    mov ecx, [rax + AstNode.clist]
    mov rdx, [rbx + Comp.children + Buf.data]
    mov r8d, [rdx + rcx*4]              ; CMPOP_*
    cmp r8d, CMPOP_IN
    jb .done                            ; <, <=, ==, !=, >, >= cannot be inverted
    cmp r8d, CMPOP_ISNOT
    ja .done
    ; Flip bit 0: IN<->NOTIN (6<->7), IS<->ISNOT (8<->9).
    xor r8d, 1
    mov [rdx + rcx*4], r8d
    ; Replace the AST_UNARYOP node in-place with the AST_COMPARE node (preserving
    ; the outer node's lineno/col).
    mov r12, rax                        ; ptr to AST_COMPARE
    mov rdi, rbx
    mov rsi, [rbp - OFU_NODE]
    call ast_at                         ; ptr to AST_UNARYOP
    mov byte [rax + AstNode.kind], AST_COMPARE
    mov cl, [r12 + AstNode.subkind]
    mov [rax + AstNode.subkind], cl
    mov cx, [r12 + AstNode.flags]
    mov [rax + AstNode.flags], cx
    mov ecx, [r12 + AstNode.a]
    mov [rax + AstNode.a], ecx
    mov ecx, [r12 + AstNode.b]
    mov [rax + AstNode.b], ecx
    mov ecx, [r12 + AstNode.c]
    mov [rax + AstNode.c], ecx
    mov ecx, [r12 + AstNode.clist]
    mov [rax + AstNode.clist], ecx
    mov ecx, [r12 + AstNode.nchild]
    mov [rax + AstNode.nchild], ecx
    jmp .done

.not_const:
    mov rdi, rbx
    mov rsi, [rbp - OFU_CHILD]
    call opt_node_const_val
    test edx, edx
    jz .done
    mov rdi, rax
    call opt_const_truthy
    cmp eax, -1
    je .done
    ; Invert truthiness -> bool_true or bool_false
    lea rdx, [rel bool_true]
    test eax, eax
    jz .store
    lea rdx, [rel bool_false]
    jmp .store

.numeric:
    mov rdi, rbx
    mov rsi, [rbp - OFU_CHILD]
    call opt_node_const_val
    test edx, edx
    jz .done
    mov [rbp - OFU_VAL], rax
    mov rdi, rax
    call opt_int_within_cap
    test eax, eax
    jz .done
    mov rdi, [rbp - OFU_VAL]
    call opt_num_methods
    test rax, rax
    jz .done

    mov rcx, [rbp - OFU_OP]
    cmp rcx, UOP_POS
    je .uop_pos
    cmp rcx, UOP_NEG
    je .uop_neg
    cmp rcx, UOP_INVERT
    je .uop_invert
    jmp .done
.uop_pos:
    mov rax, [rax + PyNumberMethods.nb_positive]
    jmp .call_uop
.uop_neg:
    mov rax, [rax + PyNumberMethods.nb_negative]
    jmp .call_uop
.uop_invert:
    mov rax, [rax + PyNumberMethods.nb_invert]
.call_uop:
    test rax, rax
    jz .done
    mov rdi, [rbp - OFU_VAL]
    call rax
    test rax, rax
    jz .clear_fail
    lea rcx, [rel notimpl_singleton]
    cmp rax, rcx
    je .clear_fail
    cmp qword [gs:ThreadState.current_exception], 0
    jne .clear_dec
    mov rdx, rax
.store:
    mov rdi, rbx
    mov rsi, [rbp - OFU_NODE]
    call opt_set_const
    jmp .done

.clear_dec:
    mov rdi, rax
    DECREF_V rdi, rcx
.clear_fail:
    call opt_clear_exc
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_fold_unaryop

;; ============================================================================
;; opt_seq_kind(rdi = Value v) -> eax = 1 str, 2 bytes, 3 tuple, 0 other
;; ============================================================================
DEF_FUNC_BARE_LOCAL opt_seq_kind
    V_TEST_PTR rdi, rcx
    ja .none
    mov rax, [rdi + PyObject.ob_type]
    IS_TYPE rax, str_type
    je .str
    IS_TYPE rax, bytes_type
    je .bytes
    IS_TYPE rax, tuple_type
    je .tuple
.none:
    xor eax, eax
    ret
.str:
    mov eax, 1
    ret
.bytes:
    mov eax, 2
    ret
.tuple:
    mov eax, 3
    ret
END_FUNC opt_seq_kind

;; ============================================================================
;; opt_fold_binop(rdi = Comp *c, esi = uint32_t node) -> nothing
;; ============================================================================
OFB_NODE  equ 24
OFB_OP    equ 32
OFB_LV    equ 40
OFB_RV    equ 48
OFB_LNB   equ 56
OFB_RNB   equ 64
OFB_OFF   equ 72
OFB_FRAME equ 88                        ; + 2 pushes = 104 -> pad: 88+16=104? Wait:
; 2 pushes = 16 bytes, + 88 = 104 (not 16-aligned!). Use 80: 80 + 16 = 96!
DEF_FUNC_LOCAL opt_fold_binop, 80
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - OFB_NODE], rsi

    call ast_at
    movzx ecx, byte [rax + AstNode.subkind]
    cmp ecx, 13                         ; only NB_ADD..NB_XOR (0..12)
    jae .done
    mov [rbp - OFB_OP], rcx
    mov r12d, [rax + AstNode.b]         ; save right node idx
    mov esi, [rax + AstNode.a]          ; left node idx
    mov rdi, rbx
    call opt_node_const_val
    test edx, edx
    jz .done
    mov [rbp - OFB_LV], rax

    mov rdi, rbx
    mov esi, r12d
    call opt_node_const_val
    test edx, edx
    jz .done
    mov [rbp - OFB_RV], rax

    ; --- Sequence concatenation (str+str, bytes+bytes, tuple+tuple) ---
    cmp qword [rbp - OFB_OP], NB_ADD
    jne .check_seq_mul
    mov rdi, [rbp - OFB_LV]
    call opt_seq_kind
    test eax, eax
    jz .try_numeric
    mov r12d, eax
    mov rdi, [rbp - OFB_RV]
    call opt_seq_kind
    cmp eax, r12d
    jne .done                           ; mismatched sequence types
    ; Length cap: len(a) + len(b) <= OPT_MAX_STR_SIZE
    mov rdi, [rbp - OFB_LV]
    mov rsi, [rbp - OFB_RV]
    mov rcx, [rdi + PyVarObject.ob_size]
    add rcx, [rsi + PyVarObject.ob_size]
    cmp rcx, OPT_MAX_STR_SIZE
    ja .done
    cmp r12d, 1
    je .cat_str
    cmp r12d, 2
    je .cat_bytes
    call tuple_concat                   ; err: checked at .have_res
    jmp .have_res
.cat_str:
    call str_concat                     ; err: checked at .have_res
    jmp .have_res
.cat_bytes:
    call bytes_concat                   ; err: checked at .have_res
    jmp .have_res

    ; --- Sequence repetition (seq * int or int * seq) ---
.check_seq_mul:
    cmp qword [rbp - OFB_OP], NB_MULTIPLY
    jne .try_numeric
    mov rdi, [rbp - OFB_LV]
    call opt_seq_kind
    test eax, eax
    jz .check_int_seq_mul
    ; left is seq (eax), check right is int-like
    mov r12d, eax
    mov rdi, [rbp - OFB_RV]
    call opt_val_to_i64
    test edx, edx
    jz .done
    ; r12d = seq kind, rax = count, LV = seq, RV = int val
    mov rdi, [rbp - OFB_LV]
    mov rsi, [rbp - OFB_RV]
    jmp .do_seq_mul

.check_int_seq_mul:
    mov rdi, [rbp - OFB_RV]
    call opt_seq_kind
    test eax, eax
    jz .try_numeric
    mov r12d, eax
    mov rdi, [rbp - OFB_LV]
    call opt_val_to_i64
    test edx, edx
    jz .done
    mov rdi, [rbp - OFB_RV]
    mov rsi, [rbp - OFB_LV]

.do_seq_mul:
    ; rdi = seq, rsi = count Value, rax = count i64, r12d = seq kind (1/2/3)
    test rax, rax
    jle .seq_mul_ok                     ; <= 0 gives empty seq
    mov rcx, [rdi + PyVarObject.ob_size]
    test rcx, rcx
    jz .seq_mul_ok                      ; empty * N is empty
    cmp rax, OPT_MAX_STR_SIZE
    ja .done
    imul rcx, rax
    cmp rcx, OPT_MAX_STR_SIZE
    ja .done
.seq_mul_ok:
    cmp r12d, 1
    je .rep_str
    cmp r12d, 2
    je .rep_bytes
    call tuple_repeat                   ; err: checked at .have_res
    jmp .have_res
.rep_str:
    call str_repeat                     ; err: checked at .have_res
    jmp .have_res
.rep_bytes:
    call bytes_repeat                   ; err: checked at .have_res
    jmp .have_res

    ; --- Numeric binary ops (int / bool / float / complex) ---
.try_numeric:
    mov rdi, [rbp - OFB_LV]
    call opt_num_methods
    test rax, rax
    jz .done
    mov [rbp - OFB_LNB], rax
    mov rdi, [rbp - OFB_RV]
    call opt_num_methods
    test rax, rax
    jz .done
    mov [rbp - OFB_RNB], rax

    ; Cap existing heap int operands at 128 bits.
    mov rdi, [rbp - OFB_LV]
    call opt_int_within_cap
    test eax, eax
    jz .done
    mov rdi, [rbp - OFB_RV]
    call opt_int_within_cap
    test eax, eax
    jz .done

    ; Extra shift / power caps when both operands are int/bool.
    mov rax, [rbp - OFB_OP]
    cmp rax, NB_LSHIFT
    je .cap_lshift
    cmp rax, NB_POWER
    je .cap_power
    jmp .dispatch_nb

.cap_lshift:
    mov rdi, [rbp - OFB_LV]
    call opt_is_int_like
    test eax, eax
    jz .dispatch_nb
    mov rdi, [rbp - OFB_RV]
    call opt_is_int_like
    test eax, eax
    jz .dispatch_nb
    mov rdi, [rbp - OFB_RV]
    call opt_val_to_i64
    test edx, edx
    jz .done
    test rax, rax
    js .done                            ; negative shift raises ValueError
    cmp rax, OPT_MAX_INT_BITS
    ja .done
    mov r12, rax                        ; shift amount
    mov rdi, [rbp - OFB_LV]
    call opt_val_to_i64
    test edx, edx
    jz .done
    mov rdi, rax
    call opt_i64_bitlen
    add rax, r12
    cmp rax, OPT_MAX_INT_BITS
    ja .done
    jmp .dispatch_nb

.cap_power:
    mov rdi, [rbp - OFB_LV]
    call opt_is_int_like
    test eax, eax
    jz .dispatch_nb
    mov rdi, [rbp - OFB_RV]
    call opt_is_int_like
    test eax, eax
    jz .dispatch_nb
    mov rdi, [rbp - OFB_RV]
    call opt_val_to_i64
    test edx, edx
    jz .done
    test rax, rax
    js .cap_pow_neg                     ; negative exp -> float (if small)
    cmp rax, OPT_MAX_INT_BITS
    ja .done
    mov r12, rax                        ; exp >= 0
    mov rdi, [rbp - OFB_LV]
    call opt_val_to_i64
    test edx, edx
    jz .done
    mov rdi, rax
    call opt_i64_bitlen
    cmp eax, 1
    jbe .dispatch_nb                    ; 0, 1, -1 always tiny
    imul rax, r12
    cmp rax, OPT_MAX_INT_BITS
    ja .done
    jmp .dispatch_nb
.cap_pow_neg:
    cmp rax, -1000
    jl .done

.dispatch_nb:
    mov rax, [rbp - OFB_OP]
    lea rcx, [rel opt_nb_off_table]
    mov rdx, [rcx + rax*8]
    test rdx, rdx
    js .done
    mov [rbp - OFB_OFF], rdx

    ; Try left->nb_slot(left, right)
    mov rax, [rbp - OFB_LNB]
    mov rax, [rax + rdx]
    test rax, rax
    jz .try_right_nb
    mov rdi, [rbp - OFB_LV]
    mov rsi, [rbp - OFB_RV]
    call rax
    test rax, rax
    jnz .check_ni
    cmp qword [gs:ThreadState.current_exception], 0
    jne .clear_fail
    jmp .try_right_nb
.check_ni:
    lea rcx, [rel notimpl_singleton]
    cmp rax, rcx
    jne .have_res

.try_right_nb:
    mov rax, [rbp - OFB_RNB]
    cmp rax, [rbp - OFB_LNB]
    je .done                            ; same table already declined
    mov rdx, [rbp - OFB_OFF]
    mov rax, [rax + rdx]
    test rax, rax
    jz .done
    mov rdi, [rbp - OFB_LV]
    mov rsi, [rbp - OFB_RV]
    call rax

.have_res:
    test rax, rax
    jz .clear_fail
    lea rcx, [rel notimpl_singleton]
    cmp rax, rcx
    je .clear_fail
    cmp qword [gs:ThreadState.current_exception], 0
    jne .clear_dec
    mov rdx, rax
    mov rdi, rbx
    mov rsi, [rbp - OFB_NODE]
    call opt_set_const
    jmp .done

.clear_dec:
    mov rdi, rax
    DECREF_V rdi, rcx
.clear_fail:
    call opt_clear_exc
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_fold_binop

;; ============================================================================
;; opt_fold_subscript(rdi = Comp *c, esi = uint32_t node) -> nothing
;; Folds const str/bytes/tuple indexed by an in-bounds const int.
;; ============================================================================
OFS_NODE  equ 24
OFS_OBJ   equ 32
OFS_KEY   equ 40
DEF_FUNC_LOCAL opt_fold_subscript, 48   ; + 2 pushes = 64
    push rbx
    push r12
    mov rbx, rdi
    mov [rbp - OFS_NODE], rsi

    call ast_at
    cmp byte [rax + AstNode.subkind], CTX_LOAD
    jne .done
    mov r12d, [rax + AstNode.b]
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call opt_node_const_val
    test edx, edx
    jz .done
    mov [rbp - OFS_OBJ], rax

    mov rdi, rax
    call opt_seq_kind
    test eax, eax
    jz .done
    push rax                            ; seq kind (1=str, 2=bytes, 3=tuple)
    push rax                            ; keep 16-byte alignment

    mov rdi, rbx
    mov esi, r12d
    call opt_node_const_val
    pop rcx
    pop r12                             ; r12 = seq kind
    test edx, edx
    jz .done
    mov [rbp - OFS_KEY], rax

    ; Require int/bool key fitting in int64.
    mov rdi, rax
    call opt_val_to_i64
    test edx, edx
    jz .done

    cmp r12d, 1
    je .sub_str
    cmp r12d, 2
    je .sub_bytes
    mov rdi, [rbp - OFS_OBJ]
    mov rsi, [rbp - OFS_KEY]
    call tuple_subscript                ; err: checked at .check_res
    jmp .check_res
.sub_str:
    mov rdi, [rbp - OFS_OBJ]
    mov rsi, rax                        ; int64 index
    call str_getitem                    ; err: checked at .check_res
    jmp .check_res
.sub_bytes:
    mov rdi, [rbp - OFS_OBJ]
    mov rsi, [rbp - OFS_KEY]
    call bytes_subscript                ; err: checked at .check_res

.check_res:
    test rax, rax
    jz .clear_fail
    cmp qword [gs:ThreadState.current_exception], 0
    jne .clear_dec
    mov rdx, rax
    mov rdi, rbx
    mov rsi, [rbp - OFS_NODE]
    call opt_set_const
    jmp .done

.clear_dec:
    mov rdi, rax
    DECREF_V rdi, rcx
.clear_fail:
    call opt_clear_exc
.done:
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_fold_subscript

;; ============================================================================
;; opt_fold_tuple(rdi = Comp *c, esi = uint32_t node) -> nothing
;; If `node` is AST_TUPLE (CTX_LOAD) and every child is AST_CONST, builds a
;; PyTupleObject and rewrites `node` to AST_CONST.
;; ============================================================================
OFT_NODE  equ 32
OFT_N     equ 40
OFT_TUP   equ 48
DEF_FUNC_LOCAL opt_fold_tuple, 56       ; + 3 pushes = 80
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - OFT_NODE], rsi

    call ast_at
    cmp byte [rax + AstNode.kind], AST_TUPLE
    jne .done
    cmp byte [rax + AstNode.subkind], CTX_LOAD
    jne .done
    mov r12d, [rax + AstNode.nchild]
    mov [rbp - OFT_N], r12

    ; First pass: verify every child is AST_CONST.
    xor r13d, r13d
.chk:
    cmp r13, r12
    jae .all_const
    mov rdi, rbx
    mov rsi, [rbp - OFT_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, r13
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .done
    inc r13
    jmp .chk

.all_const:
    mov rdi, r12
    call tuple_new
    test rax, rax
    jz .done
    mov [rbp - OFT_TUP], rax

    xor r13d, r13d
.fill:
    cmp r13, r12
    jae .commit
    mov rdi, rbx
    mov rsi, [rbp - OFT_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, r13
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    INCREF_V rax, rcx
    mov rdx, [rbp - OFT_TUP]
    mov rdx, [rdx + PyTupleObject.ob_item]
    mov [rdx + r13*8], rax
    inc r13
    jmp .fill

.commit:
    mov rdi, rbx
    mov rsi, [rbp - OFT_NODE]
    mov rdx, [rbp - OFT_TUP]
    call opt_set_const
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_fold_tuple

;; ============================================================================
;; opt_list_to_tuple(rdi = Comp *c, esi = uint32_t node) -> nothing
;; If `node` is AST_LIST with no AST_STARRED child, converts it in-place to
;; AST_TUPLE (CTX_LOAD) and folds it to a constant tuple if all elements are
;; constants.
;; ============================================================================
OLT_NODE  equ 32
OLT_N     equ 40
DEF_FUNC_LOCAL opt_list_to_tuple, 40    ; + 3 pushes = 64
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - OLT_NODE], rsi

    call ast_at
    cmp byte [rax + AstNode.kind], AST_LIST
    jne .done
    mov r12d, [rax + AstNode.nchild]
    mov [rbp - OLT_N], r12

    xor r13d, r13d
.chk:
    cmp r13, r12
    jae .convert
    mov rdi, rbx
    mov rsi, [rbp - OLT_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, r13
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_STARRED
    je .done
    inc r13
    jmp .chk

.convert:
    mov rdi, rbx
    mov rsi, [rbp - OLT_NODE]
    call ast_at
    mov byte [rax + AstNode.kind], AST_TUPLE
    mov byte [rax + AstNode.subkind], CTX_LOAD
    mov rdi, rbx
    mov rsi, [rbp - OLT_NODE]
    call opt_fold_tuple
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_list_to_tuple

;; ============================================================================
;; opt_set_to_frozenset(rdi = Comp *c, esi = uint32_t node) -> nothing
;; If `node` is AST_SET and every child is AST_CONST (and hashable), folds it
;; into a PyFrozenSetObject AST_CONST.
;; ============================================================================
OSF_NODE  equ 32
OSF_N     equ 40
OSF_SET   equ 48
DEF_FUNC_LOCAL opt_set_to_frozenset, 56 ; + 3 pushes = 80
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbp - OSF_NODE], rsi

    call ast_at
    cmp byte [rax + AstNode.kind], AST_SET
    jne .done
    mov r12d, [rax + AstNode.nchild]
    mov [rbp - OSF_N], r12

    xor r13d, r13d
.chk:
    cmp r13, r12
    jae .build
    mov rdi, rbx
    mov rsi, [rbp - OSF_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, r13
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    cmp byte [rax + AstNode.kind], AST_CONST
    jne .done
    inc r13
    jmp .chk

.build:
    lea rdi, [rel frozenset_type]
    call set_new_of_type
    test rax, rax
    jz .done
    mov [rbp - OSF_SET], rax

    xor r13d, r13d
.add:
    cmp r13, r12
    jae .commit
    mov rdi, rbx
    mov rsi, [rbp - OSF_NODE]
    call ast_at
    mov rsi, rax
    mov rdx, r13
    mov rdi, rbx
    call ast_child
    mov rdi, rbx
    mov rsi, rax
    call ast_at
    mov esi, [rax + AstNode.a]
    mov rdi, rbx
    call ast_obj_at
    mov rdi, rbx
    mov rsi, rax
    extern comp_merge_const
    call comp_merge_const
    mov rdi, [rbp - OSF_SET]
    mov rsi, rax
    call set_add                        ; err: nonzero -> .abort clears exc
    test rax, rax
    jnz .abort
    inc r13
    jmp .add

.commit:
    mov rdi, rbx
    mov rsi, [rbp - OSF_NODE]
    mov rdx, [rbp - OSF_SET]
    call opt_set_const
    jmp .done

.abort:
    call opt_clear_exc
    mov rdi, [rbp - OSF_SET]
    call obj_decref
.done:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC opt_set_to_frozenset

;; ============================================================================
;; ast_fold(rdi = Comp *c, esi = uint32_t node) -> nothing
;; Bottom-up recursive constant folder over the full AST.
;; ============================================================================
AF_NODE   equ 32
AF_KIND   equ 40
AF_I      equ 48
AF_N      equ 56
AF_FRAME  equ 56                        ; + 3 pushes = 80
global ast_fold
DEF_FUNC ast_fold, AF_FRAME
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    test r12d, r12d
    jz .ret
    mov [rbp - AF_NODE], r12

    mov rdi, rbx
    mov esi, r12d
    call ast_at
    movzx eax, byte [rax + AstNode.kind]
    mov [rbp - AF_KIND], rax

    ; Leaf nodes and raw-payload nodes have nothing to fold.
    cmp eax, AST_CONST
    je .ret
    cmp eax, AST_NAME
    je .ret
    cmp eax, AST_PASS
    je .ret
    cmp eax, AST_BREAK
    je .ret
    cmp eax, AST_CONTINUE
    je .ret
    cmp eax, AST_GLOBAL
    je .ret
    cmp eax, AST_NONLOCAL
    je .ret
    cmp eax, AST_IMPORT
    je .ret
    cmp eax, AST_IMPORTFROM
    je .ret
    cmp eax, AST_ALIAS
    je .ret
    cmp eax, AST_EXTRA
    je .ret
    cmp eax, AST_PAT_CAPTURE
    je .ret
    cmp eax, AST_PARAMSPEC
    je .ret
    cmp eax, AST_TYPEVARTUPLE
    je .ret

    ; --- Special traversal: AST_COMPARE (interleaved op, rhs pairs) ---
    cmp eax, AST_COMPARE
    je .fold_compare

    ; --- Special traversal: AST_FUNCTIONDEF / AST_CLASSDEF / AST_TYPEALIAS ---
    ; Also check PEP 695 Comp.typeparams[node].
    cmp eax, AST_FUNCTIONDEF
    je .fold_funcdef
    cmp eax, AST_CLASSDEF
    je .fold_classdef
    cmp eax, AST_TYPEALIAS
    je .fold_typealias
    cmp eax, AST_ARGUMENTS
    je .fold_clist_only
    cmp eax, AST_ARG
    je .fold_arg
    cmp eax, AST_ANNASSIGN
    je .fold_annassign
    cmp eax, AST_HANDLER
    je .fold_a_and_clist
    cmp eax, AST_ATTRIBUTE
    je .fold_a_only
    cmp eax, AST_KEYWORD
    je .fold_b_only
    cmp eax, AST_TYPEVAR
    je .fold_b_only
    cmp eax, AST_PAT_KEYWORD
    je .fold_b_only
    cmp eax, AST_PAT_AS
    je .fold_a_only
    cmp eax, AST_PAT_SEQUENCE
    je .fold_clist_only
    cmp eax, AST_PAT_MAPPING
    je .fold_clist_only
    cmp eax, AST_PAT_CLASS
    je .fold_a_and_clist
    cmp eax, AST_FOR
    je .fold_for
    cmp eax, AST_COMPREHENSION
    je .fold_comp_clause

    ; --- Generic node: fold .a, .b, .c, and clist[0..nchild-1] ---
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .gen_b
    mov rdi, rbx
    call ast_fold
.gen_b:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .gen_c
    mov rdi, rbx
    call ast_fold
.gen_c:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.c]
    test esi, esi
    jz .gen_clist
    mov rdi, rbx
    call ast_fold
.gen_clist:
    call .walk_clist

    ; --- Post-order folds for expression kinds ---
    mov rax, [rbp - AF_KIND]
    cmp eax, AST_UNARYOP
    je .do_unary
    cmp eax, AST_BINOP
    je .do_binop
    cmp eax, AST_SUBSCRIPT
    je .do_subscr
    cmp eax, AST_TUPLE
    je .do_tuple
    jmp .ret

.do_unary:
    mov rdi, rbx
    mov esi, r12d
    call opt_fold_unaryop
    jmp .ret
.do_binop:
    mov rdi, rbx
    mov esi, r12d
    call opt_fold_binop
    jmp .ret
.do_subscr:
    mov rdi, rbx
    mov esi, r12d
    call opt_fold_subscript
    jmp .ret
.do_tuple:
    mov rdi, rbx
    mov esi, r12d
    call opt_fold_tuple
    jmp .ret

; --- Specialized node walkers ---
.fold_a_only:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .ret
    mov rdi, rbx
    call ast_fold
    jmp .ret

.fold_b_only:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .ret
    mov rdi, rbx
    call ast_fold
    jmp .ret

.fold_arg:
    cmp dword [rbx + Comp.future_anno], 0
    jne .fbc_c                          ; PEP 563: do not constant-fold param annotations
.fold_bc:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .fbc_c
    mov rdi, rbx
    call ast_fold
.fbc_c:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.c]
    test esi, esi
    jz .ret
    mov rdi, rbx
    call ast_fold
    jmp .ret

.fold_annassign:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .faa_b
    mov rdi, rbx
    call ast_fold
.faa_b:
    cmp dword [rbx + Comp.future_anno], 0
    jne .fbc_c                          ; PEP 563: do not constant-fold AnnAssign annotation
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .fbc_c
    mov rdi, rbx
    call ast_fold
    jmp .fbc_c

.fold_a_and_clist:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .fold_clist_only
    mov rdi, rbx
    call ast_fold
.fold_clist_only:
    call .walk_clist
    jmp .ret

.fold_funcdef:
    call .walk_typeparams
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]          ; args
    test esi, esi
    jz .ffd_c
    mov rdi, rbx
    call ast_fold
.ffd_c:
    cmp dword [rbx + Comp.future_anno], 0
    jne .ffd_body                       ; PEP 563: do not constant-fold return annotation
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.c]          ; return annotation
    test esi, esi
    jz .ffd_body
    mov rdi, rbx
    call ast_fold
.ffd_body:
    call .walk_clist
    jmp .ret

.fold_classdef:
    call .walk_typeparams
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]          ; bases call
    test esi, esi
    jz .fcd_body
    mov rdi, rbx
    call ast_fold
.fcd_body:
    call .walk_clist
    jmp .ret

.fold_typealias:
    call .walk_typeparams
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]          ; value
    test esi, esi
    jz .ret
    mov rdi, rbx
    call ast_fold
    jmp .ret

.fold_for:
    ; .a = target, .b = iter, .c = body, .clist = orelse block (nchild == 0)
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .ff_b
    mov rdi, rbx
    call ast_fold
.ff_b:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .ff_c
    mov rdi, rbx
    call ast_fold
    ; Sync `for x in [...]` -> convert literal list to tuple (and fold consts).
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    cmp byte [rax + AstNode.subkind], 0
    jne .ff_c
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call opt_list_to_tuple
.ff_c:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.c]
    test esi, esi
    jz .ff_else
    mov rdi, rbx
    call ast_fold
.ff_else:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.clist]
    test esi, esi
    jz .ret
    mov rdi, rbx
    call ast_fold
    jmp .ret

.fold_comp_clause:
    ; .a = target, .b = iter, clist = conditions, subkind = is_async
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .fcc_b
    mov rdi, rbx
    call ast_fold
.fcc_b:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.b]
    test esi, esi
    jz .fcc_conds
    mov rdi, rbx
    call ast_fold
    ; Sync comprehension clause: literal list -> tuple (except leave 1-element
    ; list or tuple alone? opt_list_to_tuple converts `[a, b]` to `(a, b)` and
    ; `[1, 2]` to const `(1, 2)`; codegen_comp handles both 1-elem list/tuple
    ; and 1-elem const tuple for the assignment idiom!).
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    cmp byte [rax + AstNode.subkind], 0
    jne .fcc_conds
    mov esi, [rax + AstNode.b]
    mov rdi, rbx
    call opt_list_to_tuple
.fcc_conds:
    call .walk_clist
    jmp .ret

.fold_compare:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov esi, [rax + AstNode.a]
    test esi, esi
    jz .fc_pairs
    mov rdi, rbx
    call ast_fold
.fc_pairs:
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - AF_N], rcx
    mov qword [rbp - AF_I], 0
.fc_loop:
    mov rax, [rbp - AF_I]
    cmp rax, [rbp - AF_N]
    jae .ret
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - AF_I]
    shl rdx, 1
    inc rdx                             ; rhs node at 2*i + 1
    mov rdi, rbx
    call ast_child
    mov r13d, eax
    mov rdi, rbx
    mov esi, r13d
    call ast_fold

    ; Check op at 2*i: for `in` / `not in`, fold literal list/set rhs.
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - AF_I]
    shl rdx, 1
    mov rdi, rbx
    call ast_child
    cmp eax, CMPOP_IN
    je .fc_in
    cmp eax, CMPOP_NOTIN
    jne .fc_next
.fc_in:
    mov rdi, rbx
    mov esi, r13d
    call ast_at
    cmp byte [rax + AstNode.kind], AST_LIST
    je .fc_in_list
    cmp byte [rax + AstNode.kind], AST_SET
    jne .fc_next
    mov rdi, rbx
    mov esi, r13d
    call opt_set_to_frozenset
    jmp .fc_next
.fc_in_list:
    mov rdi, rbx
    mov esi, r13d
    call opt_list_to_tuple
.fc_next:
    inc qword [rbp - AF_I]
    jmp .fc_loop

; Local helper: walk Comp.typeparams[r12d] if present.
.walk_typeparams:
    sub rsp, 8
    mov rax, [rbx + Comp.typeparams + Buf.len]
    cmp r12, rax
    jae .wtp_done
    mov rax, [rbx + Comp.typeparams + Buf.data]
    mov esi, [rax + r12*4]
    test esi, esi
    jz .wtp_done
    mov rdi, rbx
    call ast_fold
.wtp_done:
    add rsp, 8
    ret

; Local helper: walk clist[0..nchild-1] of node r12d.
.walk_clist:
    sub rsp, 8
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov ecx, [rax + AstNode.nchild]
    mov [rbp - AF_N], rcx
    mov qword [rbp - AF_I], 0
.wc_loop:
    mov rax, [rbp - AF_I]
    cmp rax, [rbp - AF_N]
    jae .wc_done
    mov rdi, rbx
    mov esi, r12d
    call ast_at
    mov rsi, rax
    mov rdx, [rbp - AF_I]
    mov rdi, rbx
    call ast_child
    mov esi, eax
    mov rdi, rbx
    call ast_fold
    inc qword [rbp - AF_I]
    jmp .wc_loop
.wc_done:
    add rsp, 8
    ret

.ret:
    pop r13
    pop r12
    pop rbx
    leave
    ret
END_FUNC ast_fold

